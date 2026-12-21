package com.gua.app.core.protocol

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class RoomSyncEngineTest {

    private val codec = JsonPacketCodec()
    private val json = JsonPacketCodec.DefaultProtocolJson

    @Test
    fun selectSyncTarget_picksOldestJoinedAtExcludingSelfAndTried() {
        val peers = listOf(
            PeerState("u_b", "B", 1, joinedAt = 2000L, liveStream = null, lastSeenAt = 5000L),
            PeerState("u_a", "A", 0, joinedAt = 1000L, liveStream = "streamA", lastSeenAt = 5000L),
            PeerState("u_c", "C", 2, joinedAt = 1000L, liveStream = null, lastSeenAt = 5000L),
            PeerState("u_self", "Me", 3, joinedAt = 500L, liveStream = null, lastSeenAt = 5000L)
        )

        val first = selectSyncTarget(peers, selfUid = "u_self")
        assertEquals("u_a", first?.uid)

        val second = selectSyncTarget(peers, selfUid = "u_self", excludedUids = setOf("u_a"))
        assertEquals("u_c", second?.uid)

        val none = selectSyncTarget(peers, selfUid = "u_self", excludedUids = setOf("u_a", "u_b", "u_c"))
        assertNull(none)
    }

    @Test
    fun syncResponder_batches100MessagesWithin880BytesAndIgnoresNonTarget() = runTest {
        var now = 1_765_800_600_000L
        val sent = mutableListOf<ByteArray>()
        val sender = DataChannelSender(codec = codec, clockMs = { now }) { sent += it }
        sender.start(backgroundScope)

        val history = (1..100).map { idx ->
            ChatItem(
                id = "msg_$idx",
                uid = "u_host",
                ts = now - (100 - idx) * 1000L,
                name = "老王",
                avatar = 0,
                type = ChatTypes.TEXT,
                body = json.toJsonObject(TextBody("第 $idx 条测试消息 ::heart::"))
            )
        }

        val engine = RoomSyncEngine(
            myUid = "u_host",
            sender = sender,
            codec = codec,
            clockMs = { now },
            selfPresenceProvider = { PresenceData("老王", 0, joinedAt = now - 60_000L) },
            queryLocalHistory = { _, limit -> history.takeLast(limit) },
            getLatestLocalTs = { history.last().ts },
            onChatMessageReceived = {}
        )

        val batches = engine.packSyncBatches("req_1", "u_new", history, now)
        assertTrue("100 messages should pack into multiple batches", batches.size in 5..30)
        var unpackedCount = 0
        for ((index, packet) in batches.withIndex()) {
            val encoded = codec.encode(packet)
            assertTrue("Each sync_res packet must be <= 880B, got ${encoded.size}", encoded.size <= MessageValidator.SYNC_BATCH_MAX_BYTES)
            val res = json.fromJsonObject<SyncResData>(packet.d)
            assertEquals(index + 1, res.idx)
            assertEquals(batches.size, res.tot)
            assertEquals("u_new", res.toUid)
            unpackedCount += res.items.size
        }
        assertEquals(100, unpackedCount)

        // 发给其他人的 sync_req 应当完全忽略
        val reqForSomeoneElse = DcPacket(
            v = 1,
            k = PacketKinds.SYNC_REQ,
            uid = "u_new",
            ts = now,
            d = json.toJsonObject(SyncReqData("req_other", targetUid = "u_other", sinceTs = now - 60_000L))
        )
        engine.handleIncomingBytes(codec.encode(reqForSomeoneElse))
        assertEquals(0, sent.size)
        sender.stop()
    }

    @Test
    fun presence_expiresAfter10SecondsOrOnOfflineCallback() = runTest {
        var now = 10_000L
        val sender = DataChannelSender(codec = codec, clockMs = { now }) {}
        val engine = RoomSyncEngine(
            myUid = "u_me",
            sender = sender,
            codec = codec,
            clockMs = { now },
            selfPresenceProvider = { PresenceData("阿瓜", 3, joinedAt = 5_000L) },
            queryLocalHistory = { _, _ -> emptyList() },
            getLatestLocalTs = { null },
            onChatMessageReceived = {}
        )

        val p1 = DcPacket(
            v = 1,
            k = PacketKinds.PRESENCE,
            uid = "u_wang",
            ts = now,
            d = json.toJsonObject(PresenceData("老王", 0, joinedAt = 1_000L, liveStream = "laowang"))
        )
        engine.handleIncomingBytes(codec.encode(p1))
        assertEquals("laowang", engine.peers.value["u_wang"]?.liveStream)

        now += 11_000L
        engine.pruneExpiredPeers()
        assertTrue(engine.peers.value.isEmpty())

        // 再次上线后由 ARTC 离房回调立即清理
        engine.handleIncomingBytes(codec.encode(p1))
        assertEquals(1, engine.peers.value.size)
        engine.onRemoteUserOffline("u_wang")
        assertTrue(engine.peers.value.isEmpty())
    }

    @Test
    fun syncEngine_filtersUnsupportedVersion_separatesSyncCallback_andGuardsOversizedBatchItem() = runTest {
        val now = 1_765_800_600_000L
        val sender = DataChannelSender(codec = codec, clockMs = { now }) {}
        val liveChats = mutableListOf<ChatItem>()
        val syncedBatches = mutableListOf<List<ChatItem>>()
        val engine = RoomSyncEngine(
            myUid = "u_me",
            sender = sender,
            codec = codec,
            clockMs = { now },
            selfPresenceProvider = { PresenceData("阿瓜", 3, joinedAt = 5_000L) },
            queryLocalHistory = { _, _ -> emptyList() },
            getLatestLocalTs = { null },
            onChatMessageReceived = { liveChats += it },
            onSyncedMessagesReceived = { syncedBatches += it }
        )

        // 1) 非 v1 版本报文必须忽略
        val badVer = DcPacket(
            v = 2,
            k = PacketKinds.PRESENCE,
            uid = "u_future",
            ts = now,
            d = json.toJsonObject(PresenceData("未来人", 0, joinedAt = 100L))
        )
        engine.handleIncomingBytes(codec.encode(badVer))
        assertTrue(engine.peers.value.isEmpty())

        // 2) sync_res 只走 onSyncedMessagesReceived，不混入实时弹幕回调
        val syncedItem = ChatItem(
            id = "m_hist",
            uid = "u_host",
            ts = now - 1000L,
            name = "老王",
            avatar = 0,
            type = ChatTypes.TEXT,
            body = json.toJsonObject(TextBody("旧消息"))
        )
        val syncRes = DcPacket(
            v = 1,
            k = PacketKinds.SYNC_RES,
            uid = "u_host",
            ts = now,
            d = json.toJsonObject(SyncResData("req_1", toUid = "u_me", idx = 1, tot = 1, items = listOf(syncedItem)))
        )
        engine.handleIncomingBytes(codec.encode(syncRes))
        assertEquals(0, liveChats.size)
        assertEquals(1, syncedBatches.size)
        assertEquals("m_hist", syncedBatches[0][0].id)

        // 3) 正常消息后紧跟超 900B 的极端条目时，packSyncBatches 不得产出超限包
        val normalItem = syncedItem.copy(id = "m_ok")
        val hugeItem = syncedItem.copy(
            id = "m_huge",
            body = json.toJsonObject(TextBody("x".repeat(950)))
        )
        val batches = engine.packSyncBatches("req_2", "u_new", listOf(normalItem, hugeItem), now)
        assertEquals(1, batches.size)
        assertTrue(codec.encode(batches[0]).size <= MessageValidator.SYNC_BATCH_MAX_BYTES)
        val unpacked = json.fromJsonObject<SyncResData>(batches[0].d).items
        assertEquals(listOf("m_ok"), unpacked.map { it.id })

        // 4) 若历史条目全部超 900B 被跳过，也必须返回 1 个空 ACK 防止请求端白等超时
        val emptyAck = engine.packSyncBatches("req_3", "u_new", listOf(hugeItem), now)
        assertEquals(1, emptyAck.size)
        val ackRes = json.fromJsonObject<SyncResData>(emptyAck[0].d)
        assertEquals(1, ackRes.idx)
        assertEquals(1, ackRes.tot)
        assertTrue(ackRes.items.isEmpty())
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test
    fun autoSync_snapshotsBaselineBeforeWait_retriesTwiceOnTimeout_andStopsOnEmptyAck() = runTest {
        val baseWallMs = 1_765_801_000_000L
        var latestDbTs: Long? = baseWallMs - 120_000L // 2 分钟前的本地最新记录
        val sentSyncReqs = mutableListOf<SyncReqData>()
        val sender = DataChannelSender(
            codec = codec,
            clockMs = { testScheduler.currentTime }
        ) { raw ->
            val pkt = codec.decode(raw)
            if (pkt.k == PacketKinds.SYNC_REQ) {
                sentSyncReqs += json.fromJsonObject<SyncReqData>(pkt.d)
            }
        }
        sender.start(backgroundScope)

        val engine = RoomSyncEngine(
            myUid = "u_me",
            sender = sender,
            codec = codec,
            clockMs = { baseWallMs + testScheduler.currentTime },
            selfPresenceProvider = { PresenceData("Me", 3, joinedAt = baseWallMs) },
            queryLocalHistory = { _, _ -> emptyList() },
            getLatestLocalTs = { latestDbTs },
            onChatMessageReceived = {}
        )

        // 传入 2 分钟前作为进房基线快照
        engine.start(backgroundScope, initialBaselineTs = baseWallMs - 120_000L)
        runCurrent()

        // 模拟 3 位在线好友在 3.5s 等待期内广播 presence（p1 最久、p2 次之、p3 第三）
        suspend fun receivePeer(uid: String, joinedAt: Long) {
            val pkt = DcPacket(
                v = 1,
                k = PacketKinds.PRESENCE,
                uid = uid,
                ts = baseWallMs + testScheduler.currentTime,
                d = json.toJsonObject(PresenceData(uid, 1, joinedAt = joinedAt))
            )
            engine.handleIncomingBytes(codec.encode(pkt))
        }
        receivePeer("u_p1", baseWallMs - 300_000L)
        receivePeer("u_p2", baseWallMs - 200_000L)
        receivePeer("u_p3", baseWallMs - 100_000L)

        // 在 3.5s 等待期内收到实时消息并写入本地库（若未快照基线，sinceTs 会被污染为 now！）
        advanceTimeBy(1_000L)
        latestDbTs = baseWallMs + 1_000L

        // 到达 3.5s：向 u_p1 发出第 1 次 sync_req，sinceTs 必须保持进房基线，不被期间实时消息污染
        advanceTimeBy(2_500L)
        runCurrent()
        assertEquals(1, sentSyncReqs.size)
        assertEquals("u_p1", sentSyncReqs[0].targetUid)
        assertEquals(baseWallMs - 120_000L, sentSyncReqs[0].sinceTs)

        // 刷新心跳避免 peer 在 10s 后过期
        receivePeer("u_p2", baseWallMs - 200_000L)
        receivePeer("u_p3", baseWallMs - 100_000L)

        // 超时 3s 无响应 -> 重试 #1 顺延给 u_p2
        advanceTimeBy(3_000L)
        runCurrent()
        assertEquals(2, sentSyncReqs.size)
        assertEquals("u_p2", sentSyncReqs[1].targetUid)
        assertEquals(baseWallMs - 120_000L, sentSyncReqs[1].sinceTs)

        // 超时 3s 无响应 -> 重试 #2 顺延给 u_p3
        receivePeer("u_p3", baseWallMs - 100_000L)
        advanceTimeBy(3_000L)
        runCurrent()
        assertEquals(3, sentSyncReqs.size)
        assertEquals("u_p3", sentSyncReqs[2].targetUid)

        // 超过最多 2 次重试后不再继续发请求
        advanceTimeBy(4_000L)
        runCurrent()
        assertEquals(3, sentSyncReqs.size)

        // 第二场景：收到空 ACK 后必须立刻终止后续重试
        sentSyncReqs.clear()
        engine.stop()
        engine.start(backgroundScope, initialBaselineTs = null)
        runCurrent()
        receivePeer("u_p1", baseWallMs - 300_000L)
        receivePeer("u_p2", baseWallMs - 200_000L)

        advanceTimeBy(3_500L)
        runCurrent()
        assertEquals(1, sentSyncReqs.size)
        val activeReqId = sentSyncReqs[0].reqId
        // baseline == null 时应使用 now - 630_000L
        val expectedWindowFloor = (baseWallMs + testScheduler.currentTime) - 630_000L
        assertEquals(expectedWindowFloor, sentSyncReqs[0].sinceTs)

        // 回发空 ACK
        val emptyAck = DcPacket(
            v = 1,
            k = PacketKinds.SYNC_RES,
            uid = "u_p1",
            ts = baseWallMs + testScheduler.currentTime,
            d = json.toJsonObject(SyncResData(reqId = activeReqId, toUid = "u_me", idx = 1, tot = 1, items = emptyList()))
        )
        engine.handleIncomingBytes(codec.encode(emptyAck))
        advanceTimeBy(6_000L)
        runCurrent()
        assertEquals("Empty ACK must stop retries", 1, sentSyncReqs.size)

        engine.stop()
        sender.stop()
    }

    @Test
    fun syncEngine_allowsSingleItemIn881To900ByteFallback_andClampsAvatarInSyncRes() = runTest {
        val now = 1_765_800_600_000L
        val sender = DataChannelSender(codec = codec, clockMs = { now }) {}
        val synced = mutableListOf<ChatItem>()
        val engine = RoomSyncEngine(
            myUid = "u_me",
            sender = sender,
            codec = codec,
            clockMs = { now },
            selfPresenceProvider = { PresenceData("Me", 0, joinedAt = now) },
            queryLocalHistory = { _, _ -> emptyList() },
            onChatMessageReceived = {},
            onSyncedMessagesReceived = { synced += it }
        )

        // 构造单条 sync_res 恰好落在 881..900B 的极限消息
        var targetItem: ChatItem? = null
        var targetSize = 0
        for (len in 650..760) {
            val candidate = ChatItem(
                id = "m_edge",
                uid = "u_host",
                ts = now,
                name = "Host",
                avatar = 1,
                type = ChatTypes.TEXT,
                body = json.toJsonObject(TextBody("a".repeat(len)))
            )
            val probe = DcPacket(
                v = 1,
                k = PacketKinds.SYNC_RES,
                uid = "u_me",
                ts = now,
                d = json.toJsonObject(SyncResData("req_edge", "u_new", idx = 100, tot = 100, items = listOf(candidate)))
            )
            val size = codec.encode(probe).size
            if (size in 881..900) {
                targetItem = candidate
                targetSize = size
                break
            }
        }
        assertTrue("Should find a single item in 881..900B range, got $targetSize", targetItem != null)

        val batches = engine.packSyncBatches("req_edge", "u_new", listOf(targetItem!!), now)
        assertEquals(1, batches.size)
        val actualEncodedSize = codec.encode(batches[0]).size
        assertTrue("Fallback batch must be <= 900B, got $actualEncodedSize", actualEncodedSize <= MessageValidator.MAX_PACKET_BYTES)
        val unpacked = json.fromJsonObject<SyncResData>(batches[0].d).items
        assertEquals(listOf("m_edge"), unpacked.map { it.id })

        // 验证 handleSyncRes 对越界 avatar 钳位至 0..35
        val outOfRangeItems = listOf(
            targetItem.copy(id = "m_neg", avatar = -10, body = json.toJsonObject(TextBody("a"))),
            targetItem.copy(id = "m_hi", avatar = 999, body = json.toJsonObject(TextBody("b")))
        )
        val syncRes = DcPacket(
            v = 1,
            k = PacketKinds.SYNC_RES,
            uid = "u_host",
            ts = now,
            d = json.toJsonObject(SyncResData("req_clamp", toUid = "u_me", idx = 1, tot = 1, items = outOfRangeItems))
        )
        engine.handleIncomingBytes(codec.encode(syncRes))
        assertEquals(2, synced.size)
        assertEquals(0, synced[0].avatar)
        assertEquals(AvatarSpec.MAX_AVATAR_ID, synced[1].avatar)
    }
}
