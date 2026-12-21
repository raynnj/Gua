import Dispatch
import Foundation

public enum SendPriority: Sendable {
    case high   // 实时 chat
    case normal // presence 心跳
}

/// 单一优先级限速发包队列。
/// 保守限制在 20 KB/s、30 包/秒以内，单包硬上限 900 B，不进行消息分片。
public actor DataChannelSender {
    private struct QueuedPacket: Sendable {
        let kind: String
        let data: Data
        let priority: SendPriority
    }

    private enum WorkerStep: Sendable {
        case stop
        case waitForItem
        case sleep(Int64)
        case send(Data, @Sendable (Data) -> Void)
    }

    private let codec: any PacketCodec
    private let maxBytesPerSec: Int
    private let maxPacketsPerSec: Int
    private let clockMs: @Sendable () -> Int64
    private let transmit: @Sendable (Data) -> Void

    private var isRunning: Bool = false
    private var generation: UInt64 = 0
    private var highQueue: [QueuedPacket] = []
    private var normalQueue: [QueuedPacket] = []
    private var recentWindow: [(tsMs: Int64, size: Int)] = []

    private var workerTask: Task<Void, Never>?
    private var wakeupContinuation: AsyncStream<Void>.Continuation?

    public init(
        codec: any PacketCodec = JsonPacketCodec(),
        maxBytesPerSec: Int = 20 * 1024,
        maxPacketsPerSec: Int = 30,
        clockMs: @escaping @Sendable () -> Int64 = { Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000) },
        transmit: @escaping @Sendable (Data) -> Void
    ) {
        self.codec = codec
        self.maxBytesPerSec = maxBytesPerSec
        self.maxPacketsPerSec = maxPacketsPerSec
        self.clockMs = clockMs
        self.transmit = transmit
    }

    deinit {
        workerTask?.cancel()
        wakeupContinuation?.finish()
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        generation &+= 1
        let activeGen = generation

        let (stream, continuation) = AsyncStream<Void>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        wakeupContinuation = continuation

        // workerTask 仅在每次短步调用 pollNextStep 时短暂强引用 self，
        // 挂起在 iterator.next() 或 Task.sleep 时不强持有 self，避免未调用 stop() 导致 Actor 泄漏。
        workerTask = Task { [weak self] in
            var iterator = stream.makeAsyncIterator()
            while !Task.isCancelled {
                let step: WorkerStep
                if let sender = self {
                    step = await sender.pollNextStep(expectedGeneration: activeGen)
                } else {
                    return
                }
                switch step {
                case .stop:
                    return
                case .waitForItem:
                    guard await iterator.next() != nil else { return }
                case .sleep(let waitMs):
                    try? await Task.sleep(for: .milliseconds(waitMs))
                case .send(let data, let transmitFn):
                    guard !Task.isCancelled else { return }
                    transmitFn(data)
                }
            }
        }
    }

    public func stop() async {
        isRunning = false
        generation &+= 1
        let task = workerTask
        workerTask = nil
        let continuation = wakeupContinuation
        wakeupContinuation = nil
        highQueue.removeAll()
        normalQueue.removeAll()
        recentWindow.removeAll()
        continuation?.finish()
        task?.cancel()
        // 等待 workerTask 退出（保证在途 transmit 完成，避免与底层引擎 leaveRoom/destroy 竞态）
        await task?.value
    }

    /// 入队发包；未启动、已停止或单包超过 900 B 直接拒绝返回 false。
    @discardableResult
    public func enqueue(_ packet: DcPacket, priority: SendPriority) -> Bool {
        guard isRunning else { return false }
        guard let data = try? codec.encode(packet),
              data.count <= MessageValidator.maxPacketBytes else {
            return false
        }

        let item = QueuedPacket(kind: packet.k, data: data, priority: priority)
        switch priority {
        case .high:
            highQueue.append(item)
        case .normal:
            // 队列中若已有旧 presence 心跳，直接替换为最新一条防止堆积
            if packet.k == PacketKinds.presence {
                normalQueue.removeAll { $0.kind == PacketKinds.presence }
            }
            normalQueue.append(item)
        }

        wakeupContinuation?.yield()
        return true
    }

    private func pollNextStep(expectedGeneration: UInt64) -> WorkerStep {
        guard isRunning, generation == expectedGeneration else {
            return .stop
        }
        guard let candidate = peekNext() else {
            return .waitForItem
        }
        let waitMs = computeWaitMs(for: candidate)
        if waitMs > 0 {
            return .sleep(waitMs)
        }
        guard let next = popNext(priority: candidate.priority) else {
            return .waitForItem
        }
        let now = clockMs()
        recentWindow.append((tsMs: now, size: next.data.count))
        return .send(next.data, transmit)
    }

    private func peekNext() -> QueuedPacket? {
        if let first = highQueue.first {
            return first
        }
        if let first = normalQueue.first {
            return first
        }
        return nil
    }

    private func popNext(priority: SendPriority) -> QueuedPacket? {
        switch priority {
        case .high:
            return highQueue.isEmpty ? nil : highQueue.removeFirst()
        case .normal:
            return normalQueue.isEmpty ? nil : normalQueue.removeFirst()
        }
    }

    private func computeWaitMs(for item: QueuedPacket) -> Int64 {
        let now = clockMs()
        while let first = recentWindow.first, now - first.tsMs >= 1000 || first.tsMs > now {
            recentWindow.removeFirst()
        }
        let usedBytes = recentWindow.reduce(0) { $0 + $1.size }
        let usedPackets = recentWindow.count
        let overBytes = usedBytes + item.data.count > maxBytesPerSec
        let overCount = usedPackets + 1 > maxPacketsPerSec
        if !overBytes && !overCount {
            return 0
        }
        if let first = recentWindow.first {
            return max(10, 1000 - max(0, now - first.tsMs))
        }
        return 10
    }
}
