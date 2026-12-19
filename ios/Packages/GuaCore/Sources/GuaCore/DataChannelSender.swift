import Foundation

public enum SendPriority: Sendable {
    case high   // 实时 chat
    case normal // presence 心跳 & sync_req
    case low    // sync_res 历史补发批次
}

/// 单一优先级限速发包队列。
/// 保守限制在 20 KB/s、30 包/秒以内，单包硬上限 900 B，不进行消息分片。
public actor DataChannelSender {
    private struct QueuedPacket: Sendable {
        let kind: String
        let data: Data
        let priority: SendPriority
    }

    private let codec: any PacketCodec
    private let maxBytesPerSec: Int
    private let maxPacketsPerSec: Int
    private let lowPrioritySpacingMs: Int64
    private let clockMs: @Sendable () -> Int64
    private let transmit: @Sendable (Data) -> Void

    private var highQueue: [QueuedPacket] = []
    private var normalQueue: [QueuedPacket] = []
    private var lowQueue: [QueuedPacket] = []
    private var recentWindow: [(tsMs: Int64, size: Int)] = []
    private var lastLowSendMs: Int64 = 0

    private var workerTask: Task<Void, Never>?
    private var wakeupContinuation: CheckedContinuation<Void, Never>?

    public init(
        codec: any PacketCodec = JsonPacketCodec(),
        maxBytesPerSec: Int = 20 * 1024,
        maxPacketsPerSec: Int = 30,
        lowPrioritySpacingMs: Int64 = 50,
        clockMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        transmit: @escaping @Sendable (Data) -> Void
    ) {
        self.codec = codec
        self.maxBytesPerSec = maxBytesPerSec
        self.maxPacketsPerSec = maxPacketsPerSec
        self.lowPrioritySpacingMs = lowPrioritySpacingMs
        self.clockMs = clockMs
        self.transmit = transmit
    }

    public func start() {
        guard workerTask == nil else { return }
        workerTask = Task { [weak self] in
            await self?.runLoop()
        }
    }

    public func stop() {
        workerTask?.cancel()
        workerTask = nil
        highQueue.removeAll()
        normalQueue.removeAll()
        lowQueue.removeAll()
        recentWindow.removeAll()
        lastLowSendMs = 0
        if let continuation = wakeupContinuation {
            wakeupContinuation = nil
            continuation.resume()
        }
    }

    /// 入队发包；若单包超过 900 B 直接拒绝返回 false。
    @discardableResult
    public func enqueue(_ packet: DcPacket, priority: SendPriority) -> Bool {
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
        case .low:
            lowQueue.append(item)
        }

        if let continuation = wakeupContinuation {
            wakeupContinuation = nil
            continuation.resume()
        }
        return true
    }

    private func pollNext() -> QueuedPacket? {
        if !highQueue.isEmpty {
            return highQueue.removeFirst()
        }
        if !normalQueue.isEmpty {
            return normalQueue.removeFirst()
        }
        if !lowQueue.isEmpty {
            return lowQueue.removeFirst()
        }
        return nil
    }

    private func runLoop() async {
        while !Task.isCancelled {
            guard let next = pollNext() else {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    if Task.isCancelled || !highQueue.isEmpty || !normalQueue.isEmpty || !lowQueue.isEmpty {
                        continuation.resume()
                    } else {
                        wakeupContinuation = continuation
                    }
                }
                continue
            }

            await waitForRateBudget(next)
            if Task.isCancelled { break }
            transmit(next.data)
            let now = clockMs()
            recentWindow.append((tsMs: now, size: next.data.count))
            if next.priority == .low {
                lastLowSendMs = now
            }
        }
    }

    private func waitForRateBudget(_ item: QueuedPacket) async {
        while !Task.isCancelled {
            let now = clockMs()
            while let first = recentWindow.first, now - first.tsMs >= 1000 {
                recentWindow.removeFirst()
            }
            let usedBytes = recentWindow.reduce(0) { $0 + $1.size }
            let usedPackets = recentWindow.count
            let lowDelay: Int64 = item.priority == .low
                ? max(0, lowPrioritySpacingMs - (now - lastLowSendMs))
                : 0
            let overBytes = usedBytes + item.data.count > maxBytesPerSec
            let overCount = usedPackets + 1 > maxPacketsPerSec
            if !overBytes && !overCount && lowDelay == 0 {
                return
            }
            let windowWait: Int64 = if (overBytes || overCount), let first = recentWindow.first {
                max(10, 1000 - (now - first.tsMs))
            } else {
                0
            }
            let waitMs = max(10, max(windowWait, lowDelay))
            try? await Task.sleep(for: .milliseconds(waitMs))
        }
    }
}
