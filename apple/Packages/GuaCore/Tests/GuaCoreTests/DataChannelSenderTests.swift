import Foundation
import XCTest
@testable import GuaCore

private final class SenderTestBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    var value: T
    init(_ value: T) { self.value = value }
    func withLock<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

final class DataChannelSenderTests: XCTestCase {
    private let codec = JsonPacketCodec()

    private func makeChatPacket(id: String, text: String, ts: Int64 = 1000) throws -> DcPacket {
        let chat = ChatData(
            id: id,
            name: "A",
            avatar: 0,
            type: ChatTypes.text,
            body: try ProtocolJSON.toJSONObject(TextBody(text: text))
        )
        return DcPacket(
            v: 1,
            k: PacketKinds.chat,
            uid: "u_me",
            ts: ts,
            d: try ProtocolJSON.toJSONObject(chat)
        )
    }

    private func makePresencePacket(ts: Int64) throws -> DcPacket {
        DcPacket(
            v: 1,
            k: PacketKinds.presence,
            uid: "u_me",
            ts: ts,
            d: try ProtocolJSON.toJSONObject(PresenceData(name: "A", avatar: 0, joinedAt: 100))
        )
    }

    func testEnqueueRejectedBeforeStartAndAfterStop() async throws {
        let sent = SenderTestBox<[Data]>([])
        let sender = DataChannelSender(codec: codec, clockMs: { 10_000 }) { data in
            sent.withLock { $0.append(data) }
        }

        // 未 start() 时拒绝入队
        let beforeStart = await sender.enqueue(try makeChatPacket(id: "c0", text: "early"), priority: .high)
        XCTAssertFalse(beforeStart)

        await sender.start()
        let whileRunning = await sender.enqueue(try makeChatPacket(id: "c1", text: "ok"), priority: .high)
        XCTAssertTrue(whileRunning)
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(sent.withLock { $0.count }, 1)

        // stop() 之后拒绝入队
        await sender.stop()
        let afterStop = await sender.enqueue(try makeChatPacket(id: "c2", text: "late"), priority: .high)
        XCTAssertFalse(afterStop)
        XCTAssertEqual(sent.withLock { $0.count }, 1)
    }

    func testHighPriorityChatPreemptsQueuedNormalPresence() async throws {
        let clock = SenderTestBox<Int64>(10_000)
        let sent = SenderTestBox<[DcPacket]>([])
        let sender = DataChannelSender(
            codec: codec,
            maxBytesPerSec: 100_000,
            maxPacketsPerSec: 1,
            clockMs: { clock.withLock { $0 } }
        ) { data in
            if let pkt = try? JsonPacketCodec().decode(data) {
                sent.withLock { $0.append(pkt) }
            }
        }

        await sender.start()
        // 第一包立即发出，占满本秒 1 包限额
        let seedQueued = await sender.enqueue(try makeChatPacket(id: "c0", text: "seed"), priority: .high)
        XCTAssertTrue(seedQueued)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(sent.withLock { $0.count }, 1)

        // 在限速窗口等待期间先入队 NORMAL presence，再入队 HIGH chat
        let presenceQueued = await sender.enqueue(try makePresencePacket(ts: 1001), priority: .normal)
        let urgentQueued = await sender.enqueue(try makeChatPacket(id: "c1", text: "urgent"), priority: .high)
        XCTAssertTrue(presenceQueued)
        XCTAssertTrue(urgentQueued)

        // 推进窗口后应先发 HIGH chat，再发 NORMAL presence
        clock.withLock { $0 += 1_100 }
        try? await Task.sleep(for: .milliseconds(1_150))
        clock.withLock { $0 += 1_100 }
        try? await Task.sleep(for: .milliseconds(1_150))
        await sender.stop()

        let kinds = sent.withLock { $0.map(\.k) }
        XCTAssertEqual(kinds, [PacketKinds.chat, PacketKinds.chat, PacketKinds.presence])
    }

    func testPresenceCoalescingReplacesStalePresenceInQueue() async throws {
        let clock = SenderTestBox<Int64>(20_000)
        let sent = SenderTestBox<[DcPacket]>([])
        let sender = DataChannelSender(
            codec: codec,
            maxBytesPerSec: 100_000,
            maxPacketsPerSec: 1,
            clockMs: { clock.withLock { $0 } }
        ) { data in
            if let pkt = try? JsonPacketCodec().decode(data) {
                sent.withLock { $0.append(pkt) }
            }
        }

        await sender.start()
        // 先占满本秒配额
        _ = await sender.enqueue(try makeChatPacket(id: "seed", text: "hi"), priority: .high)
        try? await Task.sleep(for: .milliseconds(30))

        // 连续入队多条 presence，队列中应仅保留最新一条 ts = 1003
        _ = await sender.enqueue(try makePresencePacket(ts: 1001), priority: .normal)
        _ = await sender.enqueue(try makePresencePacket(ts: 1002), priority: .normal)
        _ = await sender.enqueue(try makePresencePacket(ts: 1003), priority: .normal)

        clock.withLock { $0 += 1_100 }
        try? await Task.sleep(for: .milliseconds(1_150))
        await sender.stop()

        let presences = sent.withLock { $0.filter { $0.k == PacketKinds.presence } }
        XCTAssertEqual(presences.count, 1)
        XCTAssertEqual(presences.first?.ts, 1003)
    }

    func testRateLimitsEnforceMaxPacketsPerSecAndMaxBytesPerSec() async throws {
        // 1) Packet-count limit (max 2 packets / sec)
        let clock1 = SenderTestBox<Int64>(50_000)
        let sent1 = SenderTestBox<[Data]>([])
        let sender1 = DataChannelSender(
            codec: codec,
            maxBytesPerSec: 100_000,
            maxPacketsPerSec: 2,
            clockMs: { clock1.withLock { $0 } }
        ) { data in
            sent1.withLock { $0.append(data) }
        }
        await sender1.start()
        _ = await sender1.enqueue(try makeChatPacket(id: "p1", text: "1"), priority: .high)
        _ = await sender1.enqueue(try makeChatPacket(id: "p2", text: "2"), priority: .high)
        _ = await sender1.enqueue(try makeChatPacket(id: "p3", text: "3"), priority: .high)

        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(sent1.withLock { $0.count }, 2)

        clock1.withLock { $0 += 1_100 }
        try? await Task.sleep(for: .milliseconds(1_150))
        await sender1.stop()
        XCTAssertEqual(sent1.withLock { $0.count }, 3)

        // 2) Byte-rate limit
        let sample = try makeChatPacket(id: "b1", text: String(repeating: "a", count: 80))
        let sampleLen = try codec.encode(sample).count
        let clock2 = SenderTestBox<Int64>(60_000)
        let sent2 = SenderTestBox<[Data]>([])
        let sender2 = DataChannelSender(
            codec: codec,
            maxBytesPerSec: sampleLen + 10,
            maxPacketsPerSec: 30,
            clockMs: { clock2.withLock { $0 } }
        ) { data in
            sent2.withLock { $0.append(data) }
        }
        await sender2.start()
        _ = await sender2.enqueue(sample, priority: .high)
        _ = await sender2.enqueue(try makeChatPacket(id: "b2", text: String(repeating: "b", count: 80)), priority: .high)

        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(sent2.withLock { $0.count }, 1)

        clock2.withLock { $0 += 1_100 }
        try? await Task.sleep(for: .milliseconds(1_150))
        await sender2.stop()
        XCTAssertEqual(sent2.withLock { $0.count }, 2)
    }

    func testOversizedPacketOver900BytesIsRejected() async throws {
        let sent = SenderTestBox<[Data]>([])
        let sender = DataChannelSender(codec: codec, clockMs: { 10_000 }) { data in
            sent.withLock { $0.append(data) }
        }
        await sender.start()

        let oversized = try makeChatPacket(id: "huge", text: String(repeating: "x", count: 920))
        let ok = await sender.enqueue(oversized, priority: .high)
        XCTAssertFalse(ok)

        try? await Task.sleep(for: .milliseconds(30))
        await sender.stop()
        XCTAssertTrue(sent.withLock { $0.isEmpty })
    }

    func testIdleWorkerDoesNotLeakSenderActorWithoutExplicitStop() async {
        weak var weakSender: DataChannelSender?
        do {
            let sender = DataChannelSender(codec: codec, clockMs: { 10_000 }) { _ in }
            weakSender = sender
            await sender.start()
            try? await Task.sleep(for: .milliseconds(30))
        }
        // 等待 workerTask 在 idle 挂起点释放短引用并由 deinit 唤醒退出
        for _ in 0..<20 {
            if weakSender == nil { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertNil(weakSender, "DataChannelSender must not retain itself indefinitely across idle wakeup")
    }
}
