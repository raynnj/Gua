package com.gua.app.core.game

import com.gua.app.core.protocol.DataChannelSender
import com.gua.app.core.protocol.DcPacket
import com.gua.app.core.protocol.GameChatPayload
import com.gua.app.core.protocol.GameData
import com.gua.app.core.protocol.GamePhases
import com.gua.app.core.protocol.GameRoles
import com.gua.app.core.protocol.GameSubTypes
import com.gua.app.core.protocol.JsonPacketCodec
import com.gua.app.core.protocol.MessageValidator
import com.gua.app.core.protocol.PacketKinds
import com.gua.app.core.protocol.PeerGameUi
import com.gua.app.core.protocol.PeerState
import com.gua.app.core.protocol.PresenceData
import com.gua.app.core.protocol.PresenceGameData
import com.gua.app.core.protocol.RoomSyncEngine
import com.gua.app.core.protocol.toJsonObject
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class GameProtocolAndIsolationTest {

    private val codec = JsonPacketCodec()

    @Test
    fun presenceRevChangeDoesNotAlterPeerStateUiEqualityAndForwardsRevCallback() = runTest {
        val sender = DataChannelSender(codec = codec) { true }
        val revEvents = mutableListOf<Triple<String, String, Int>>()
        val engine = RoomSyncEngine(
            myUid = "u_me",
            sender = sender,
            codec = codec,
            selfPresenceProvider = { PresenceData(name = "我", avatar = 0, joinedAt = 1L) },
            onChatMessageReceived = {},
            onGamePresenceRev = { hostUid, sid, rev -> revEvents += Triple(hostUid, sid, rev) }
        )

        val p1 = DcPacket(
            v = 1,
            k = PacketKinds.PRESENCE,
            uid = "u_host",
            ts = 1000L,
            d = codec.json.toJsonObject(
                PresenceData(
                    name = "老王",
                    avatar = 1,
                    joinedAt = 100L,
                    game = PresenceGameData(
                        sid = "g_111",
                        gid = "liars_dice",
                        role = GameRoles.HOST,
                        phase = GamePhases.PLAYING,
                        rev = 3
                    )
                )
            )
        )
        engine.handleIncomingBytes(codec.encode(p1))
        val firstPeer = engine.peers.value["u_host"]
        assertEquals(PeerGameUi("g_111", "liars_dice", GameRoles.HOST, GamePhases.PLAYING), firstPeer?.game)

        val p2 = p1.copy(
            ts = 4000L,
            d = codec.json.toJsonObject(
                PresenceData(
                    name = "老王",
                    avatar = 1,
                    joinedAt = 100L,
                    game = PresenceGameData(
                        sid = "g_111",
                        gid = "liars_dice",
                        role = GameRoles.HOST,
                        phase = GamePhases.PLAYING,
                        rev = 4
                    )
                )
            )
        )
        engine.handleIncomingBytes(codec.encode(p2))
        assertEquals(firstPeer, engine.peers.value["u_host"])
        assertEquals(listOf(Triple("u_host", "g_111", 3), Triple("u_host", "g_111", 4)), revEvents)
    }

    @Test
    fun gameOpenAndCloseImmediatelyUpdatePeerGameStateAndForwardPacket() = runTest {
        val sender = DataChannelSender(codec = codec) { true }
        val received = mutableListOf<GameData>()
        val engine = RoomSyncEngine(
            myUid = "u_me",
            sender = sender,
            codec = codec,
            selfPresenceProvider = { PresenceData(name = "我", avatar = 0, joinedAt = 1L) },
            onChatMessageReceived = {},
            onGamePacketReceived = { _, _, data -> received += data }
        )

        val basePresence = DcPacket(
            v = 1,
            k = PacketKinds.PRESENCE,
            uid = "u_host",
            ts = 1000L,
            d = codec.json.toJsonObject(PresenceData(name = "老王", avatar = 0, joinedAt = 100L))
        )
        engine.handleIncomingBytes(codec.encode(basePresence))
        assertNull(engine.peers.value["u_host"]?.game)

        val openPacket = DcPacket(
            v = 1,
            k = PacketKinds.GAME,
            uid = "u_host",
            ts = 1200L,
            d = codec.json.toJsonObject(
                GameData(
                    sid = "g_aaa",
                    gid = "liars_dice",
                    t = GameSubTypes.OPEN,
                    rev = 1,
                    p = buildJsonObject { put("diceCount", 5) }
                )
            )
        )
        engine.handleIncomingBytes(codec.encode(openPacket))
        assertEquals("g_aaa", engine.peers.value["u_host"]?.game?.sid)
        assertEquals(1, received.size)

        val closePacket = DcPacket(
            v = 1,
            k = PacketKinds.GAME,
            uid = "u_host",
            ts = 2000L,
            d = codec.json.toJsonObject(
                GameData(sid = "g_aaa", gid = "liars_dice", t = GameSubTypes.CLOSE)
            )
        )
        engine.handleIncomingBytes(codec.encode(closePacket))
        assertNull(engine.peers.value["u_host"]?.game)
        assertEquals(2, received.size)
    }

    @Test
    fun aggregatesMultipleConcurrentTablesAndComputesSubRoomVoiceIsolation() {
        val catalog = listOf(
            GameManifestEntry(id = "liars_dice", name = "大话骰", minPlayers = 2, maxPlayers = 5, entry = "liars_dice/index.html"),
            GameManifestEntry(id = "gomoku", name = "五子棋", minPlayers = 2, maxPlayers = 2, entry = "gomoku/index.html")
        )
        val peers = listOf(
            PeerState("u_1", "老王", 0, 1L, null, PeerGameUi("g_a", "liars_dice", GameRoles.HOST, GamePhases.LOBBY)),
            PeerState("u_2", "阿瓜", 1, 2L, null, PeerGameUi("g_a", "liars_dice", GameRoles.PLAYER, GamePhases.LOBBY)),
            PeerState("u_3", "小明", 2, 3L, null, PeerGameUi("g_b", "gomoku", GameRoles.HOST, GamePhases.PLAYING)),
            PeerState("u_4", "小红", 3, 4L, null, PeerGameUi("g_b", "gomoku", GameRoles.PLAYER, GamePhases.PLAYING)),
            PeerState("u_5", "阿强", 4, 5L, null, null)
        )

        val tables = GameCatalog.aggregateActiveTables(
            selfUid = "u_me",
            selfName = "我",
            selfAvatar = 5,
            selfGame = null,
            peers = peers,
            catalog = catalog
        )
        assertEquals(2, tables.size)
        assertEquals("g_a", tables[0].sid)
        assertTrue(tables[0].canJoinAsPlayer)
        assertEquals("g_b", tables[1].sid)
        assertFalse(tables[1].canJoinAsPlayer)

        // Outer room: only mute players in any game sub-room
        val outerPolicy = GameCatalog.computeVoiceIsolation(activeSid = null, peers = peers)
        assertNull(outerPolicy.allowedUids)
        assertEquals(setOf("u_1", "u_2", "u_3", "u_4"), outerPolicy.mutedUids)

        // Inside g_a sub-room: only allow u_1 and u_2
        val subRoomPolicy = GameCatalog.computeVoiceIsolation(activeSid = "g_a", peers = peers)
        assertEquals(setOf("u_1", "u_2"), subRoomPolicy.allowedUids)
    }

    @Test
    fun gameChatTextValidationAndPacketSizeWithin900Bytes() {
        val okText = "这把肯定吹牛::doge::"
        assertTrue(MessageValidator.isGameChatWithinLimit(okText))
        assertFalse(MessageValidator.isGameChatWithinLimit("你".repeat(200))) // 600B > 500B

        val pkt = DcPacket(
            v = 1,
            k = PacketKinds.GAME,
            uid = "u_8f3a",
            ts = 1765800040000L,
            d = codec.json.toJsonObject(
                GameData(
                    sid = "g_a1b2c3",
                    gid = "liars_dice",
                    t = GameSubTypes.CHAT,
                    p = codec.json.toJsonObject(GameChatPayload("gc_1", "阿瓜", 3, okText))
                )
            )
        )
        assertTrue(codec.encode(pkt).size <= MessageValidator.MAX_PACKET_BYTES)
    }
}
