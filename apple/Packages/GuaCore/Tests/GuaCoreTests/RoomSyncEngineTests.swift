import Foundation
import XCTest
@testable import GuaCore

private final class MutableBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    var value: T
    init(_ value: T) { self.value = value }
    func withLock<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

final class RoomSyncEngineTests: XCTestCase {
    private let codec = JsonPacketCodec()

    func testPresenceExpiresAfter10SecondsOrOnOfflineCallback() async throws {
        let clock = MutableBox<Int64>(10_000)
        let sender = DataChannelSender(codec: codec, clockMs: { clock.withLock { $0 } }) { _ in }
        let engine = RoomSyncEngine(
            myUid: "u_me",
            sender: sender,
            codec: codec,
            clockMs: { clock.withLock { $0 } },
            selfPresenceProvider: { PresenceData(name: "阿瓜", avatar: 3, joinedAt: 5_000) },
            onChatMessageReceived: { _ in }
        )

        let p1 = DcPacket(
            v: 1,
            k: PacketKinds.presence,
            uid: "u_wang",
            ts: 10_000,
            d: try ProtocolJSON.toJSONObject(PresenceData(name: "老王", avatar: 0, joinedAt: 1_000, liveStream: "laowang"))
        )
        await engine.handleIncomingData(try codec.encode(p1))
        let peers1 = await engine.currentPeers()
        XCTAssertEqual(peers1["u_wang"]?.liveStream, "laowang")

        clock.withLock { $0 += 11_000 }
        await engine.pruneExpiredPeers()
        let peers2 = await engine.currentPeers()
        XCTAssertTrue(peers2.isEmpty)

        await engine.handleIncomingData(try codec.encode(p1))
        let peers3 = await engine.currentPeers()
        XCTAssertEqual(peers3.count, 1)
        await engine.onRemoteUserOffline("u_wang")
        let peers4 = await engine.currentPeers()
        XCTAssertTrue(peers4.isEmpty)
    }

    func testEngineFiltersUnsupportedVersionSelfUidAndUnknownPacketKinds() async throws {
        let now: Int64 = 1_765_800_600_000
        let sender = DataChannelSender(codec: codec, clockMs: { now }) { _ in }
        let liveChats = MutableBox<[ChatItem]>([])

        let engine = RoomSyncEngine(
            myUid: "u_me",
            sender: sender,
            codec: codec,
            clockMs: { now },
            selfPresenceProvider: { PresenceData(name: "阿瓜", avatar: 3, joinedAt: 5_000) },
            onChatMessageReceived: { item in liveChats.withLock { $0.append(item) } }
        )

        // 1) 非 v1 版本报文必须忽略
        let badVer = DcPacket(
            v: 2,
            k: PacketKinds.presence,
            uid: "u_future",
            ts: now,
            d: try ProtocolJSON.toJSONObject(PresenceData(name: "未来人", avatar: 0, joinedAt: 100))
        )
        await engine.handleIncomingData(try codec.encode(badVer))
        let peersAfterBadVer = await engine.currentPeers()
        XCTAssertTrue(peersAfterBadVer.isEmpty)

        // 2) 自身 uid 回环报文忽略
        let selfEcho = DcPacket(
            v: 1,
            k: PacketKinds.presence,
            uid: "u_me",
            ts: now,
            d: try ProtocolJSON.toJSONObject(PresenceData(name: "阿瓜", avatar: 3, joinedAt: 100))
        )
        await engine.handleIncomingData(try codec.encode(selfEcho))
        let peersAfterSelf = await engine.currentPeers()
        XCTAssertTrue(peersAfterSelf.isEmpty)

        // 3) 未知报文类型（含历史遗留 sync_req / sync_res）静默忽略，不影响前向兼容
        let legacySyncReq = DcPacket(v: 1, k: "sync_req", uid: "u_peer", ts: now, d: ["reqId": .string("r1")])
        let legacySyncRes = DcPacket(v: 1, k: "sync_res", uid: "u_peer", ts: now, d: ["reqId": .string("r1")])
        let futureKind = DcPacket(v: 1, k: "reaction_v2", uid: "u_peer", ts: now, d: ["emoji": .string("gg")])
        await engine.handleIncomingData(try codec.encode(legacySyncReq))
        await engine.handleIncomingData(try codec.encode(legacySyncRes))
        await engine.handleIncomingData(try codec.encode(futureKind))

        let peersAfterUnknown = await engine.currentPeers()
        XCTAssertTrue(peersAfterUnknown.isEmpty)
        XCTAssertTrue(liveChats.withLock { $0.isEmpty })
    }

    func testHandlePresenceTrimsLiveStreamClampsAvatarAndNormalizesChat() async throws {
        let now: Int64 = 1_765_800_600_000
        let sender = DataChannelSender(codec: codec, clockMs: { now }) { _ in }
        let receivedChats = MutableBox<[ChatItem]>([])

        let engine = RoomSyncEngine(
            myUid: "u_me",
            sender: sender,
            codec: codec,
            clockMs: { now },
            selfPresenceProvider: { PresenceData(name: "阿瓜", avatar: 0, joinedAt: now) },
            onChatMessageReceived: { item in receivedChats.withLock { $0.append(item) } }
        )

        let pTrim = DcPacket(
            v: 1,
            k: PacketKinds.presence,
            uid: "u_live",
            ts: now,
            d: try ProtocolJSON.toJSONObject(PresenceData(name: "主播", avatar: 99, joinedAt: 100, liveStream: "  stream_42  "))
        )
        await engine.handleIncomingData(try codec.encode(pTrim))
        let peers1 = await engine.currentPeers()
        XCTAssertEqual(peers1["u_live"]?.liveStream, "stream_42")
        XCTAssertEqual(peers1["u_live"]?.avatar, AvatarSpec.maxAvatarId)

        let pBlank = DcPacket(
            v: 1,
            k: PacketKinds.presence,
            uid: "u_live",
            ts: now + 1,
            d: try ProtocolJSON.toJSONObject(PresenceData(name: "主播", avatar: -3, joinedAt: 100, liveStream: "   "))
        )
        await engine.handleIncomingData(try codec.encode(pBlank))
        let peers2 = await engine.currentPeers()
        XCTAssertNil(peers2["u_live"]?.liveStream)
        XCTAssertEqual(peers2["u_live"]?.avatar, 0)

        // ChatData 不包含 uid/ts，由外层信封补齐，同时裁剪越界头像
        let chatData = ChatData(
            id: "m_1",
            name: "主播",
            avatar: 999,
            type: ChatTypes.text,
            body: try ProtocolJSON.toJSONObject(TextBody(text: "hello ::heart::"))
        )
        let chatPkt = DcPacket(
            v: 1,
            k: PacketKinds.chat,
            uid: "u_live",
            ts: now + 50,
            d: try ProtocolJSON.toJSONObject(chatData)
        )
        await engine.handleIncomingData(try codec.encode(chatPkt))

        let chats = receivedChats.withLock { $0 }
        XCTAssertEqual(chats.count, 1)
        XCTAssertEqual(chats[0].id, "m_1")
        XCTAssertEqual(chats[0].uid, "u_live")
        XCTAssertEqual(chats[0].ts, now + 50)
        XCTAssertEqual(chats[0].avatar, AvatarSpec.maxAvatarId)
        XCTAssertEqual(chats[0].decodeTextBody()?.text, "hello ::heart::")
    }

    func testPeersRevisionIsStrictlyMonotonicAcrossUpdates() async throws {
        let clock = MutableBox<Int64>(10_000)
        let revisions = MutableBox<[(count: Int, speaking: Bool, rev: UInt64)]>([])
        let sender = DataChannelSender(codec: codec, clockMs: { clock.withLock { $0 } }) { _ in }

        let engine = RoomSyncEngine(
            myUid: "u_me",
            sender: sender,
            codec: codec,
            clockMs: { clock.withLock { $0 } },
            selfPresenceProvider: { PresenceData(name: "阿瓜", avatar: 0, joinedAt: 100) },
            onChatMessageReceived: { _ in },
            onPeersChanged: { peers, rev in
                revisions.withLock {
                    $0.append((count: peers.count, speaking: peers["u_a"]?.speaking ?? false, rev: rev))
                }
            }
        )

        let p = DcPacket(
            v: 1,
            k: PacketKinds.presence,
            uid: "u_a",
            ts: 10_000,
            d: try ProtocolJSON.toJSONObject(PresenceData(name: "老王", avatar: 1, joinedAt: 100))
        )
        await engine.handleIncomingData(try codec.encode(p))
        await engine.updateSpeakingStates(["u_a"])
        await engine.updateSpeakingStates([])
        await engine.onRemoteUserOffline("u_a")

        let recorded = revisions.withLock { $0 }
        XCTAssertEqual(recorded.count, 4)
        XCTAssertEqual(recorded.map(\.rev), [1, 2, 3, 4])
        XCTAssertEqual(recorded[0].count, 1)
        XCTAssertTrue(recorded[1].speaking)
        XCTAssertFalse(recorded[2].speaking)
        XCTAssertEqual(recorded[3].count, 0)
    }

    func testStopPreventsStalePresenceEnqueueAndLateCallbacks() async throws {
        let now: Int64 = 50_000
        let sent = MutableBox<[Data]>([])
        let receivedChats = MutableBox<[ChatItem]>([])
        let peerUpdates = MutableBox<Int>(0)

        let sender = DataChannelSender(codec: codec, clockMs: { now }) { data in
            sent.withLock { $0.append(data) }
        }
        await sender.start()

        let engine = RoomSyncEngine(
            myUid: "u_me",
            sender: sender,
            codec: codec,
            clockMs: { now },
            selfPresenceProvider: {
                // 模拟挂起期间外部调用 stop()
                try? await Task.sleep(for: .milliseconds(80))
                return PresenceData(name: "阿瓜", avatar: 2, joinedAt: 100)
            },
            onChatMessageReceived: { item in receivedChats.withLock { $0.append(item) } },
            onPeersChanged: { _, _ in peerUpdates.withLock { $0 += 1 } }
        )

        await engine.start()
        try? await Task.sleep(for: .milliseconds(20))
        await engine.stop(notifyPeers: false)
        // 等待原本挂起的 selfPresenceProvider 唤醒，确认不会向仍在运行的 sender 塞入过期心跳
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertTrue(sent.withLock { $0.isEmpty }, "Stopped RoomSyncEngine must not enqueue stale presence after await")

        // stop() 后到达的报文不应再触发任何回调
        let chatPkt = DcPacket(
            v: 1,
            k: PacketKinds.chat,
            uid: "u_peer",
            ts: now,
            d: try ProtocolJSON.toJSONObject(
                ChatData(id: "m_late", name: "B", avatar: 0, type: ChatTypes.text, body: try ProtocolJSON.toJSONObject(TextBody(text: "late")))
            )
        )
        await engine.handleIncomingData(try codec.encode(chatPkt))
        XCTAssertTrue(receivedChats.withLock { $0.isEmpty })
        XCTAssertEqual(peerUpdates.withLock { $0 }, 0)

        await sender.stop()
    }

    func testHeartbeatLoopDoesNotRetainEngineAcrossSleep() async {
        let sender = DataChannelSender(codec: codec, clockMs: { 10_000 }) { _ in }
        await sender.start()

        weak var weakEngine: RoomSyncEngine?
        do {
            let engine = RoomSyncEngine(
                myUid: "u_me",
                sender: sender,
                codec: codec,
                clockMs: { 10_000 },
                selfPresenceProvider: { PresenceData(name: "阿瓜", avatar: 0, joinedAt: 100) },
                onChatMessageReceived: { _ in }
            )
            weakEngine = engine
            await engine.start()
            // 让首轮心跳执行完并进入 3 秒 Task.sleep
            try? await Task.sleep(for: .milliseconds(40))
        }

        for _ in 0..<20 {
            if weakEngine == nil { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        await sender.stop()
        XCTAssertNil(weakEngine, "RoomSyncEngine must not be strongly retained across heartbeat Task.sleep")
    }
}
