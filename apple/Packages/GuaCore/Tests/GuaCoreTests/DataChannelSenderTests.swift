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

    private func makeSyncResPacket(reqId: String, idx: Int, ts: Int64 = 1000) throws -> DcPacket {
        DcPacket(
            v: 1,
            k: PacketKinds.syncRes,
            uid: "u_me",
            ts: ts,
            d: try ProtocolJSON.toJSONObject(SyncResData(reqId: reqId, toUid: "u_peer", idx: idx, tot: 2, items: []))
        )
    }

    func testPriorityOrderingHighBeforeNormalBeforeLow() async throws {
        let sent = SenderTestBox<[DcPacket]>([])
        let sender = DataChannelSender(
            codec: codec,
            lowPrioritySpacingMs: 0,
            clockMs: { 10_000 }
        ) { data in
            if let pkt = try? JsonPacketCodec().decode(data) {
                sent.withLock { $0.append(pkt) }
            }
        }

        // Enqueue before start so all 3 priorities sit ready in queues
        let lowOk = await sender.enqueue(try makeSyncResPacket(reqId: "r1", idx: 1), priority: .low)
        let normalOk = await sender.enqueue(try makePresencePacket(ts: 1001), priority: .normal)
        let highOk = await sender.enqueue(try makeChatPacket(id: "c1", text: "hi"), priority: .high)
        XCTAssertTrue(lowOk)
        XCTAssertTrue(normalOk)
        XCTAssertTrue(highOk)

        await sender.start()
        try? await Task.sleep(for: .milliseconds(80))
        await sender.stop()

        let kinds = sent.withLock { $0.map(\.k) }
        XCTAssertEqual(kinds, [PacketKinds.chat, PacketKinds.presence, PacketKinds.syncRes])
    }

    func testHighChatPreemptsQueuedLowPacketsDuringLowSpacingWait() async throws {
        let clock = SenderTestBox<Int64>(10_000)
        let sent = SenderTestBox<[DcPacket]>([])
        let sender = DataChannelSender(
            codec: codec,
            lowPrioritySpacingMs: 80,
            clockMs: { clock.withLock { $0 } }
        ) { data in
            if let pkt = try? JsonPacketCodec().decode(data) {
                sent.withLock { $0.append(pkt) }
            }
        }

        await sender.start()
        // First LOW sends immediately; second LOW must wait 80ms due to lowPrioritySpacingMs
        _ = await sender.enqueue(try makeSyncResPacket(reqId: "r1", idx: 1), priority: .low)
        _ = await sender.enqueue(try makeSyncResPacket(reqId: "r1", idx: 2), priority: .low)

        // Let first LOW transmit and worker enter sleep waiting for second LOW
        try? await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(sent.withLock { $0.count }, 1)

        // Enqueue HIGH chat while worker is waiting on LOW spacing
        _ = await sender.enqueue(try makeChatPacket(id: "c_urgent", text: "now"), priority: .high)

        // Advance clock past LOW spacing so worker wakes up and re-peeks HIGH > NORMAL > LOW
        clock.withLock { $0 += 100 }
        try? await Task.sleep(for: .milliseconds(120))
        await sender.stop()

        let kinds = sent.withLock { $0.map(\.k) }
        XCTAssertEqual(kinds, [PacketKinds.syncRes, PacketKinds.chat, PacketKinds.syncRes])
    }

    func testPresenceCoalescingReplacesStalePresenceInQueue() async throws {
        let sent = SenderTestBox<[DcPacket]>([])
        let sender = DataChannelSender(
            codec: codec,
            clockMs: { 10_000 }
        ) { data in
            if let pkt = try? JsonPacketCodec().decode(data) {
                sent.withLock { $0.append(pkt) }
            }
        }

        _ = await sender.enqueue(try makePresencePacket(ts: 1001), priority: .normal)
        _ = await sender.enqueue(try makePresencePacket(ts: 1002), priority: .normal)
        _ = await sender.enqueue(try makePresencePacket(ts: 1003), priority: .normal)

        await sender.start()
        try? await Task.sleep(for: .milliseconds(60))
        await sender.stop()

        let packets = sent.withLock { $0 }
        XCTAssertEqual(packets.count, 1)
        XCTAssertEqual(packets.first?.ts, 1003)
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
}
