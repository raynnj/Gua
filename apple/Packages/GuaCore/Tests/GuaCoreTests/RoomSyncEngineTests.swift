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

    func testSelectSyncTargetPicksOldestJoinedAtExcludingSelfAndTried() {
        let peers = [
            PeerState(uid: "u_b", name: "B", avatar: 1, joinedAt: 2000, liveStream: nil, lastSeenAt: 5000),
            PeerState(uid: "u_a", name: "A", avatar: 0, joinedAt: 1000, liveStream: "streamA", lastSeenAt: 5000),
            PeerState(uid: "u_c", name: "C", avatar: 2, joinedAt: 1000, liveStream: nil, lastSeenAt: 5000),
            PeerState(uid: "u_self", name: "Me", avatar: 3, joinedAt: 500, liveStream: nil, lastSeenAt: 5000)
        ]

        let first = selectSyncTarget(peers: peers, selfUid: "u_self")
        XCTAssertEqual(first?.uid, "u_a")

        let second = selectSyncTarget(peers: peers, selfUid: "u_self", excludedUids: ["u_a"])
        XCTAssertEqual(second?.uid, "u_c")

        let none = selectSyncTarget(peers: peers, selfUid: "u_self", excludedUids: ["u_a", "u_b", "u_c"])
        XCTAssertNil(none)
    }

    func testSyncResponderBatches100MessagesWithin880BytesAndIgnoresNonTarget() async throws {
        let now: Int64 = 1_765_800_600_000
        let sent = MutableBox<[Data]>([])
        let sender = DataChannelSender(codec: codec, clockMs: { now }) { data in
            sent.withLock { $0.append(data) }
        }
        await sender.start()

        let history: [ChatItem] = try (1...100).map { idx in
            ChatItem(
                id: "msg_\(idx)",
                uid: "u_host",
                ts: now - Int64(100 - idx) * 1000,
                name: "老王",
                avatar: 0,
                type: ChatTypes.text,
                body: try ProtocolJSON.toJSONObject(TextBody(text: "第 \(idx) 条测试消息 ::heart::"))
            )
        }

        let engine = RoomSyncEngine(
            myUid: "u_host",
            sender: sender,
            codec: codec,
            clockMs: { now },
            selfPresenceProvider: { PresenceData(name: "老王", avatar: 0, joinedAt: now - 60_000) },
            queryLocalHistory: { _, limit in Array(history.suffix(limit)) },
            getLatestLocalTs: { history.last?.ts },
            onChatMessageReceived: { _ in }
        )

        let batches = await engine.packSyncBatches(reqId: "req_1", toUid: "u_new", items: history, ts: now)
        XCTAssertTrue((5...30).contains(batches.count), "Expected 5..30 batches, got \(batches.count)")

        var unpackedCount = 0
        for (index, packet) in batches.enumerated() {
            let encoded = try codec.encode(packet)
            XCTAssertLessThanOrEqual(
                encoded.count,
                MessageValidator.syncBatchMaxBytes,
                "Each sync_res packet must be <= 880B, got \(encoded.count)"
            )
            let res = try ProtocolJSON.decode(SyncResData.self, from: packet.d)
            XCTAssertEqual(res.idx, index + 1)
            XCTAssertEqual(res.tot, batches.count)
            XCTAssertEqual(res.toUid, "u_new")
            unpackedCount += res.items.count
        }
        XCTAssertEqual(unpackedCount, 100)

        // 发给其他人的 sync_req 应当完全忽略
        let reqForSomeoneElse = DcPacket(
            v: 1,
            k: PacketKinds.syncReq,
            uid: "u_new",
            ts: now,
            d: try ProtocolJSON.toJSONObject(SyncReqData(reqId: "req_other", targetUid: "u_other", sinceTs: now - 60_000))
        )
        await engine.handleIncomingData(try codec.encode(reqForSomeoneElse))
        try? await Task.sleep(for: .milliseconds(30))
        let sentCount = sent.withLock { $0.count }
        XCTAssertEqual(sentCount, 0)
        await sender.stop()
    }

    func testPresenceExpiresAfter10SecondsOrOnOfflineCallback() async throws {
        let clock = MutableBox<Int64>(10_000)
        let sender = DataChannelSender(codec: codec, clockMs: { clock.withLock { $0 } }) { _ in }
        let engine = RoomSyncEngine(
            myUid: "u_me",
            sender: sender,
            codec: codec,
            clockMs: { clock.withLock { $0 } },
            selfPresenceProvider: { PresenceData(name: "阿瓜", avatar: 3, joinedAt: 5_000) },
            queryLocalHistory: { _, _ in [] },
            getLatestLocalTs: { nil },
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

    func testSyncEngineFiltersUnsupportedVersionSeparatesSyncCallbackAndGuardsOversizedBatchItem() async throws {
        let now: Int64 = 1_765_800_600_000
        let sender = DataChannelSender(codec: codec, clockMs: { now }) { _ in }
        let liveChats = MutableBox<[ChatItem]>([])
        let syncedBatches = MutableBox<[[ChatItem]]>([])

        let engine = RoomSyncEngine(
            myUid: "u_me",
            sender: sender,
            codec: codec,
            clockMs: { now },
            selfPresenceProvider: { PresenceData(name: "阿瓜", avatar: 3, joinedAt: 5_000) },
            queryLocalHistory: { _, _ in [] },
            getLatestLocalTs: { nil },
            onChatMessageReceived: { item in liveChats.withLock { $0.append(item) } },
            onSyncedMessagesReceived: { items in syncedBatches.withLock { $0.append(items) } }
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
        let peers = await engine.currentPeers()
        XCTAssertTrue(peers.isEmpty)

        // 2) sync_res 只走 onSyncedMessagesReceived，不混入实时弹幕回调
        let syncedItem = ChatItem(
            id: "m_hist",
            uid: "u_host",
            ts: now - 1000,
            name: "老王",
            avatar: 0,
            type: ChatTypes.text,
            body: try ProtocolJSON.toJSONObject(TextBody(text: "旧消息"))
        )
        let syncRes = DcPacket(
            v: 1,
            k: PacketKinds.syncRes,
            uid: "u_host",
            ts: now,
            d: try ProtocolJSON.toJSONObject(SyncResData(reqId: "req_1", toUid: "u_me", idx: 1, tot: 1, items: [syncedItem]))
        )
        await engine.handleIncomingData(try codec.encode(syncRes))
        XCTAssertEqual(liveChats.withLock { $0.count }, 0)
        XCTAssertEqual(syncedBatches.withLock { $0.count }, 1)
        XCTAssertEqual(syncedBatches.withLock { $0.first?.first?.id }, "m_hist")

        // 3) 正常消息后紧跟超 900B 的极端条目时，packSyncBatches 不得产出超限包
        let normalItem = ChatItem(
            id: "m_ok",
            uid: "u_host",
            ts: now - 1000,
            name: "老王",
            avatar: 0,
            type: ChatTypes.text,
            body: try ProtocolJSON.toJSONObject(TextBody(text: "旧消息"))
        )
        let hugeItem = ChatItem(
            id: "m_huge",
            uid: "u_host",
            ts: now - 1000,
            name: "老王",
            avatar: 0,
            type: ChatTypes.text,
            body: try ProtocolJSON.toJSONObject(TextBody(text: String(repeating: "x", count: 950)))
        )
        let batches = await engine.packSyncBatches(reqId: "req_2", toUid: "u_new", items: [normalItem, hugeItem], ts: now)
        XCTAssertEqual(batches.count, 1)
        XCTAssertLessThanOrEqual(try codec.encode(batches[0]).count, MessageValidator.syncBatchMaxBytes)
        let unpacked = try ProtocolJSON.decode(SyncResData.self, from: batches[0].d).items
        XCTAssertEqual(unpacked.map(\.id), ["m_ok"])

        // 4) 若历史条目全部超 900B 被跳过，也必须返回 1 个空 ACK 防止请求端白等超时
        let emptyAck = await engine.packSyncBatches(reqId: "req_3", toUid: "u_new", items: [hugeItem], ts: now)
        XCTAssertEqual(emptyAck.count, 1)
        let ackRes = try ProtocolJSON.decode(SyncResData.self, from: emptyAck[0].d)
        XCTAssertEqual(ackRes.idx, 1)
        XCTAssertEqual(ackRes.tot, 1)
        XCTAssertTrue(ackRes.items.isEmpty)
    }

    func testAutoSyncUsesInitialBaselineSnapshotUnaffectedByLiveMessagesDuringWait() async throws {
        let now: Int64 = 1_765_800_600_000
        let baselineTs: Int64 = now - 300_000
        let liveLatestTs = MutableBox<Int64?>(baselineTs)
        let sentReqs = MutableBox<[SyncReqData]>([])

        let sender = DataChannelSender(codec: codec, clockMs: { now }) { data in
            if let pkt = try? JsonPacketCodec().decode(data),
               pkt.k == PacketKinds.syncReq,
               let req = try? ProtocolJSON.decode(SyncReqData.self, from: pkt.d) {
                sentReqs.withLock { $0.append(req) }
            }
        }
        await sender.start()

        let engine = RoomSyncEngine(
            myUid: "u_me",
            sender: sender,
            codec: codec,
            clockMs: { now },
            syncInitialWaitMs: 60,
            syncRetryTimeoutMs: 80,
            selfPresenceProvider: { PresenceData(name: "阿瓜", avatar: 1, joinedAt: now) },
            queryLocalHistory: { _, _ in [] },
            getLatestLocalTs: { liveLatestTs.withLock { $0 } },
            onChatMessageReceived: { _ in }
        )

        await engine.start(initialBaselineTs: baselineTs)

        // Peer heartbeat arrives during initial wait
        let peerPresence = DcPacket(
            v: 1,
            k: PacketKinds.presence,
            uid: "u_host",
            ts: now,
            d: try ProtocolJSON.toJSONObject(PresenceData(name: "老王", avatar: 0, joinedAt: now - 60_000))
        )
        await engine.handleIncomingData(try codec.encode(peerPresence))

        // Simulate a live chat arriving during the 3.5s wait window that advances live DB latestTs to `now`
        liveLatestTs.withLock { $0 = now }

        try? await Task.sleep(for: .milliseconds(130))
        await engine.stop(notifyPeers: false)
        await sender.stop()

        let reqs = sentReqs.withLock { $0 }
        XCTAssertFalse(reqs.isEmpty, "Expected auto sync_req to be sent")
        XCTAssertEqual(reqs.first?.targetUid, "u_host")
        XCTAssertEqual(
            reqs.first?.sinceTs,
            baselineTs,
            "sync_req.sinceTs must use snapshotted initialBaselineTs, not live DB timestamp"
        )
    }

    func testAutoSyncRetriesTwiceOnTimeoutAndStopsImmediatelyOnEmptyAck() async throws {
        let now: Int64 = 1_765_800_600_000

        // 1) No response from peers -> tries u_a, then retries u_b, then u_c (initial + 2 retries = 3)
        let retryTargets = MutableBox<[String]>([])
        let sender1 = DataChannelSender(codec: codec, clockMs: { now }) { data in
            if let pkt = try? JsonPacketCodec().decode(data),
               pkt.k == PacketKinds.syncReq,
               let req = try? ProtocolJSON.decode(SyncReqData.self, from: pkt.d) {
                retryTargets.withLock { $0.append(req.targetUid) }
            }
        }
        await sender1.start()

        let engine1 = RoomSyncEngine(
            myUid: "u_me",
            sender: sender1,
            codec: codec,
            clockMs: { now },
            syncInitialWaitMs: 25,
            syncRetryTimeoutMs: 60,
            selfPresenceProvider: { PresenceData(name: "阿瓜", avatar: 1, joinedAt: now) },
            queryLocalHistory: { _, _ in [] },
            getLatestLocalTs: { nil },
            onChatMessageReceived: { _ in }
        )
        await engine1.start(initialBaselineTs: nil)

        for (uid, joinedAt) in [("u_c", now - 10_000), ("u_a", now - 30_000), ("u_b", now - 20_000)] {
            let p = DcPacket(
                v: 1,
                k: PacketKinds.presence,
                uid: uid,
                ts: now,
                d: try ProtocolJSON.toJSONObject(PresenceData(name: uid, avatar: 0, joinedAt: joinedAt))
            )
            await engine1.handleIncomingData(try codec.encode(p))
        }

        try? await Task.sleep(for: .milliseconds(320))
        await engine1.stop(notifyPeers: false)
        await sender1.stop()

        XCTAssertEqual(retryTargets.withLock { $0 }, ["u_a", "u_b", "u_c"])

        // 2) Empty ACK stops retries after first peer
        let ackTargets = MutableBox<[String]>([])
        let engineBox = MutableBox<RoomSyncEngine?>(nil)
        let sender2 = DataChannelSender(codec: codec, clockMs: { now }) { data in
            if let pkt = try? JsonPacketCodec().decode(data),
               pkt.k == PacketKinds.syncReq,
               let req = try? ProtocolJSON.decode(SyncReqData.self, from: pkt.d) {
                ackTargets.withLock { $0.append(req.targetUid) }
                let reqId = req.reqId
                let responderUid = req.targetUid
                Task {
                    guard let eng = engineBox.withLock({ $0 }),
                          let payload = try? ProtocolJSON.toJSONObject(
                              SyncResData(reqId: reqId, toUid: "u_me", idx: 1, tot: 1, items: [])
                          ) else { return }
                    let ack = DcPacket(v: 1, k: PacketKinds.syncRes, uid: responderUid, ts: now, d: payload)
                    if let raw = try? JsonPacketCodec().encode(ack) {
                        await eng.handleIncomingData(raw)
                    }
                }
            }
        }
        await sender2.start()

        let engine2 = RoomSyncEngine(
            myUid: "u_me",
            sender: sender2,
            codec: codec,
            clockMs: { now },
            syncInitialWaitMs: 25,
            syncRetryTimeoutMs: 60,
            selfPresenceProvider: { PresenceData(name: "阿瓜", avatar: 1, joinedAt: now) },
            queryLocalHistory: { _, _ in [] },
            getLatestLocalTs: { nil },
            onChatMessageReceived: { _ in }
        )
        engineBox.withLock { $0 = engine2 }
        await engine2.start(initialBaselineTs: nil)

        for (uid, joinedAt) in [("u_a", now - 30_000), ("u_b", now - 20_000)] {
            let p = DcPacket(
                v: 1,
                k: PacketKinds.presence,
                uid: uid,
                ts: now,
                d: try ProtocolJSON.toJSONObject(PresenceData(name: uid, avatar: 0, joinedAt: joinedAt))
            )
            await engine2.handleIncomingData(try codec.encode(p))
        }

        try? await Task.sleep(for: .milliseconds(180))
        await engine2.stop(notifyPeers: false)
        await sender2.stop()

        XCTAssertEqual(ackTargets.withLock { $0 }, ["u_a"])
    }

    func testPackSyncBatchesIncludesSingleItemIn881To900ByteFallbackRange() async throws {
        let now: Int64 = 1_765_800_600_000
        let sender = DataChannelSender(codec: codec, clockMs: { now }) { _ in }
        let engine = RoomSyncEngine(
            myUid: "u_host",
            sender: sender,
            codec: codec,
            clockMs: { now },
            selfPresenceProvider: { PresenceData(name: "老王", avatar: 0, joinedAt: now - 60_000) },
            queryLocalHistory: { _, _ in [] },
            getLatestLocalTs: { nil },
            onChatMessageReceived: { _ in }
        )

        // Probe exact text length so SyncResData(idx: 100, tot: 100, items: [item]) lands strictly in 881...900B
        var chosenItem: ChatItem?
        for textLen in 650...780 {
            let candidate = ChatItem(
                id: "m_edge",
                uid: "u_host",
                ts: now - 1000,
                name: "老王",
                avatar: 1,
                type: ChatTypes.text,
                body: try ProtocolJSON.toJSONObject(TextBody(text: String(repeating: "a", count: textLen)))
            )
            let probeRes = SyncResData(reqId: "req_edge", toUid: "u_new", idx: 100, tot: 100, items: [candidate])
            let probePkt = DcPacket(
                v: 1,
                k: PacketKinds.syncRes,
                uid: "u_host",
                ts: now,
                d: try ProtocolJSON.toJSONObject(probeRes)
            )
            let size = try codec.encode(probePkt).count
            if (881...900).contains(size) {
                chosenItem = candidate
                break
            }
        }
        let edgeItem = try XCTUnwrap(chosenItem, "Failed to construct 881...900B test item")

        let batches = await engine.packSyncBatches(reqId: "req_edge", toUid: "u_new", items: [edgeItem], ts: now)
        XCTAssertEqual(batches.count, 1)
        let encodedBytes = try codec.encode(batches[0]).count
        XCTAssertLessThanOrEqual(encodedBytes, MessageValidator.maxPacketBytes)
        let unpacked = try ProtocolJSON.decode(SyncResData.self, from: batches[0].d).items
        XCTAssertEqual(unpacked.map(\.id), ["m_edge"])
    }

    func testHandleSyncResClampsAvatarAndHandlePresenceTrimsLiveStream() async throws {
        let now: Int64 = 1_765_800_600_000
        let sender = DataChannelSender(codec: codec, clockMs: { now }) { _ in }
        let synced = MutableBox<[ChatItem]>([])

        let engine = RoomSyncEngine(
            myUid: "u_me",
            sender: sender,
            codec: codec,
            clockMs: { now },
            selfPresenceProvider: { PresenceData(name: "阿瓜", avatar: 0, joinedAt: now) },
            queryLocalHistory: { _, _ in [] },
            getLatestLocalTs: { nil },
            onChatMessageReceived: { _ in },
            onSyncedMessagesReceived: { items in synced.withLock { $0.append(contentsOf: items) } }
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

        let lowAvatarItem = ChatItem(
            id: "m_low",
            uid: "u_live",
            ts: now - 2000,
            name: "主播",
            avatar: -10,
            type: ChatTypes.text,
            body: try ProtocolJSON.toJSONObject(TextBody(text: "a"))
        )
        let highAvatarItem = ChatItem(
            id: "m_high",
            uid: "u_live",
            ts: now - 1000,
            name: "主播",
            avatar: 999,
            type: ChatTypes.text,
            body: try ProtocolJSON.toJSONObject(TextBody(text: "b"))
        )
        let syncRes = DcPacket(
            v: 1,
            k: PacketKinds.syncRes,
            uid: "u_live",
            ts: now,
            d: try ProtocolJSON.toJSONObject(
                SyncResData(reqId: "r_clamp", toUid: "u_me", idx: 1, tot: 1, items: [lowAvatarItem, highAvatarItem])
            )
        )
        await engine.handleIncomingData(try codec.encode(syncRes))
        let received = synced.withLock { $0 }
        XCTAssertEqual(received.count, 2)
        XCTAssertEqual(received[0].avatar, 0)
        XCTAssertEqual(received[1].avatar, AvatarSpec.maxAvatarId)
    }
}
