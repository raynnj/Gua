package com.gua.app.core.protocol

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.JsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class RoomSyncEngineTest {

    private val codec = JsonPacketCodec()
    private val json = JsonPacketCodec.DefaultProtocolJson

    @Test
    fun presence_expiresAfter10SecondsOrOnOfflineCallback() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        var now = 10_000L
        val sender = DataChannelSender(codec = codec, clockMs = { now }, dispatcher = dispatcher) {}
        val engine = RoomSyncEngine(
            myUid = "u_me",
            sender = sender,
            codec = codec,
            clockMs = { now },
            monotonicClockMs = { now },
            dispatcher = dispatcher,
            selfPresenceProvider = { PresenceData("阿瓜", 3, joinedAt = 5_000L) },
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
    fun presence_wallClockJumpDoesNotExpirePeer_andUnchangedHeartbeatSkipsRedundantEmit() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        var wallMs = 1_765_800_000_000L
        var monoMs = 1_000L
        val sender = DataChannelSender(codec = codec, clockMs = { monoMs }, dispatcher = dispatcher) {}
        val engine = RoomSyncEngine(
            myUid = "u_me",
            sender = sender,
            codec = codec,
            clockMs = { wallMs },
            monotonicClockMs = { monoMs },
            dispatcher = dispatcher,
            selfPresenceProvider = { PresenceData("阿瓜", 3, joinedAt = 5_000L) },
            onChatMessageReceived = {}
        )

        val emissions = mutableListOf<Map<String, PeerState>>()
        val collector = backgroundScope.launch(dispatcher) {
            engine.peers.collect { emissions += it }
        }
        runCurrent()
        assertEquals(1, emissions.size) // initial emptyMap

        val p1 = DcPacket(
            v = 1,
            k = PacketKinds.PRESENCE,
            uid = "u_wang",
            ts = wallMs,
            d = json.toJsonObject(PresenceData("老王", 0, joinedAt = 1_000L, liveStream = null))
        )
        engine.handleIncomingBytes(codec.encode(p1))
        runCurrent()
        assertEquals(2, emissions.size)

        // 墙钟大幅向前跳变（模拟 NTP 对时），但单调时钟仅过 3 秒：不得误踢在线成员
        wallMs += 3_600_000L
        monoMs += 3_000L
        engine.pruneExpiredPeers()
        assertEquals(1, engine.peers.value.size)

        // 相同字段的 3 秒续期心跳不应触发额外的 StateFlow 发射
        engine.handleIncomingBytes(codec.encode(p1.copy(ts = wallMs)))
        runCurrent()
        assertEquals(2, emissions.size)

        // 当成员开播（liveStream 变更）时立即触发 StateFlow 发射
        val p1Live = p1.copy(
            ts = wallMs + 3_000L,
            d = json.toJsonObject(PresenceData("老王", 0, joinedAt = 1_000L, liveStream = "u_wang"))
        )
        engine.handleIncomingBytes(codec.encode(p1Live))
        runCurrent()
        assertEquals(3, emissions.size)
        assertEquals("u_wang", engine.peers.value["u_wang"]?.liveStream)

        collector.cancel()
    }

    @Test
    fun heartbeat_broadcastsEvery3SecondsAndPrunesExpiredPeers() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val baseWallMs = 1_765_801_000_000L
        val sentBeacons = mutableListOf<PresenceData>()

        val sender = DataChannelSender(
            codec = codec,
            clockMs = { testScheduler.currentTime },
            dispatcher = dispatcher
        ) { raw ->
            val pkt = codec.decode(raw)
            if (pkt.k == PacketKinds.PRESENCE) {
                sentBeacons += json.fromJsonObject<PresenceData>(pkt.d)
            }
        }
        sender.start(backgroundScope)

        var broadcasting = false
        val engine = RoomSyncEngine(
            myUid = "u_me",
            sender = sender,
            codec = codec,
            clockMs = { baseWallMs + testScheduler.currentTime },
            monotonicClockMs = { testScheduler.currentTime },
            dispatcher = dispatcher,
            selfPresenceProvider = {
                PresenceData(
                    name = "Me",
                    avatar = 3,
                    joinedAt = baseWallMs,
                    liveStream = if (broadcasting) "u_me" else null
                )
            },
            onChatMessageReceived = {}
        )

        engine.start(backgroundScope)
        runCurrent()
        assertEquals(1, sentBeacons.size)
        assertEquals(null, sentBeacons[0].liveStream)

        // 收到远端 peer
        val remotePresence = DcPacket(
            v = 1,
            k = PacketKinds.PRESENCE,
            uid = "u_peer",
            ts = baseWallMs,
            d = json.toJsonObject(PresenceData("Peer", 1, joinedAt = baseWallMs - 1_000L))
        )
        engine.handleIncomingBytes(codec.encode(remotePresence))
        assertEquals(1, engine.peers.value.size)

        // 开启直播后，下一次 3 秒心跳自动携带 liveStream
        broadcasting = true
        advanceTimeBy(3_000L)
        runCurrent()
        assertEquals(2, sentBeacons.size)
        assertEquals("u_me", sentBeacons[1].liveStream)
        assertEquals(1, engine.peers.value.size)

        // 超过 10 秒未续期，在 12 秒心跳时被自动清理
        advanceTimeBy(9_000L)
        runCurrent()
        assertTrue(engine.peers.value.isEmpty())

        engine.stop()
        sender.stopAndJoin()
    }

    @Test
    fun handleIncomingBytes_dispatchesChat_clampsAvatar_andIgnoresUnknownKindsOrVersions() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val now = 1_765_800_600_000L
        val sender = DataChannelSender(codec = codec, clockMs = { now }, dispatcher = dispatcher) {}
        val receivedChats = mutableListOf<ChatItem>()

        val engine = RoomSyncEngine(
            myUid = "u_me",
            sender = sender,
            codec = codec,
            clockMs = { now },
            monotonicClockMs = { now },
            dispatcher = dispatcher,
            selfPresenceProvider = { PresenceData("阿瓜", 3, joinedAt = 5_000L) },
            onChatMessageReceived = { receivedChats += it }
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

        // 2) 历史遗留或未知 k 报文（如旧版 sync_req / sync_res / 未来类型）静默忽略，不抛异常
        for (unknownKind in listOf("sync_req", "sync_res", "future_kind")) {
            val unknownPacket = DcPacket(
                v = 1,
                k = unknownKind,
                uid = "u_peer",
                ts = now,
                d = JsonObject(emptyMap())
            )
            engine.handleIncomingBytes(codec.encode(unknownPacket))
        }
        assertTrue(engine.peers.value.isEmpty())
        assertTrue(receivedChats.isEmpty())

        // 3) 自己发出的报文忽略
        val selfChat = DcPacket(
            v = 1,
            k = PacketKinds.CHAT,
            uid = "u_me",
            ts = now,
            d = json.toJsonObject(
                ChatData(
                    id = "m_self",
                    name = "阿瓜",
                    avatar = 3,
                    type = ChatTypes.TEXT,
                    body = json.toJsonObject(TextBody("self"))
                )
            )
        )
        engine.handleIncomingBytes(codec.encode(selfChat))
        assertTrue(receivedChats.isEmpty())

        // 4) 远端 chat 正常消费，并从外层信封补全 uid/ts 且钳位越界 avatar 到 0..35
        val remoteChat = DcPacket(
            v = 1,
            k = PacketKinds.CHAT,
            uid = "u_host",
            ts = now,
            d = json.toJsonObject(
                ChatData(
                    id = "m_1",
                    name = "老王",
                    avatar = 999,
                    type = ChatTypes.TEXT,
                    body = json.toJsonObject(TextBody("hello::heart::"))
                )
            )
        )
        engine.handleIncomingBytes(codec.encode(remoteChat))
        assertEquals(1, receivedChats.size)
        assertEquals("m_1", receivedChats[0].id)
        assertEquals("u_host", receivedChats[0].uid)
        assertEquals(now, receivedChats[0].ts)
        assertEquals(AvatarSpec.MAX_AVATAR_ID, receivedChats[0].avatar)
    }

    @Test
    fun updateSpeakingStates_returnsFalseWhenUnchangedAndTrueWhenChanged() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val now = 10_000L
        val sender = DataChannelSender(codec = codec, clockMs = { now }, dispatcher = dispatcher) {}
        val engine = RoomSyncEngine(
            myUid = "u_me",
            sender = sender,
            codec = codec,
            clockMs = { now },
            monotonicClockMs = { now },
            dispatcher = dispatcher,
            selfPresenceProvider = { PresenceData("Me", 0, joinedAt = now) },
            onChatMessageReceived = {}
        )

        val p1 = DcPacket(
            v = 1,
            k = PacketKinds.PRESENCE,
            uid = "u_wang",
            ts = now,
            d = json.toJsonObject(PresenceData("老王", 0, joinedAt = 1_000L))
        )
        engine.handleIncomingBytes(codec.encode(p1))

        assertFalse(engine.updateSpeakingStates(emptySet()))
        assertTrue(engine.updateSpeakingStates(setOf("u_wang")))
        assertEquals(true, engine.peers.value["u_wang"]?.speaking)
        assertFalse(engine.updateSpeakingStates(setOf("u_wang")))
        assertTrue(engine.updateSpeakingStates(emptySet()))
        assertEquals(false, engine.peers.value["u_wang"]?.speaking)
    }
}
