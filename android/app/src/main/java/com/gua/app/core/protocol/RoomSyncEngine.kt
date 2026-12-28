package com.gua.app.core.protocol

import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.serialization.json.Json

data class PeerGameUi(
    val sid: String,
    val gid: String,
    val role: String,
    val phase: String
)

data class PeerState(
    val uid: String,
    val name: String,
    val avatar: Int,
    val joinedAt: Long,
    val liveStream: String?,
    val game: PeerGameUi? = null,
    val speaking: Boolean = false
)

/**
 * 房间级无后端协议引擎：
 * - 单一 3 秒定时 presence 心跳广播（不做额外事件补发）
 * - 使用单调时钟计算 10 秒心跳超时（抗系统改时/NTP 跳变），或收到远端离房立即清理
 * - 心跳仅续期而成员字段无变化时不触发 StateFlow 无效重建（rev 不参与 UI 判等）
 * - 实时 chat 与 game 收发分发（纯内存会话，不做历史同步）
 */
class RoomSyncEngine(
    private val myUid: String,
    private val sender: DataChannelSender,
    private val codec: PacketCodec = JsonPacketCodec(),
    private val json: Json = JsonPacketCodec.DefaultProtocolJson,
    private val clockMs: () -> Long = { System.currentTimeMillis() },
    private val monotonicClockMs: () -> Long = { MonotonicClock.nowMs() },
    private val dispatcher: CoroutineDispatcher = Dispatchers.Default,
    private val selfPresenceProvider: () -> PresenceData,
    private val onChatMessageReceived: suspend (ChatItem) -> Unit,
    private val onGamePacketReceived: suspend (fromUid: String, ts: Long, data: GameData) -> Unit = { _, _, _ -> },
    private val onGamePresenceRev: (hostUid: String, sid: String, rev: Int) -> Unit = { _, _, _ -> }
) {
    companion object {
        const val PROTOCOL_VERSION = 1
        const val PRESENCE_INTERVAL_MS = 3_000L
        const val PEER_TIMEOUT_MS = 10_000L
    }

    private val peersLock = Any()
    private val peerLastSeenMonotonicMs = mutableMapOf<String, Long>()

    private val _peers = MutableStateFlow<Map<String, PeerState>>(emptyMap())
    val peers: StateFlow<Map<String, PeerState>> = _peers.asStateFlow()

    private var heartbeatJob: Job? = null

    fun start(scope: CoroutineScope) {
        stop()
        // 单一 3 秒定时心跳 + 超时清理
        heartbeatJob = scope.launch(dispatcher) {
            while (isActive) {
                sendPresenceBeacon()
                pruneExpiredPeers()
                delay(PRESENCE_INTERVAL_MS)
            }
        }
    }

    fun stop() {
        heartbeatJob?.cancel()
        heartbeatJob = null
        synchronized(peersLock) {
            peerLastSeenMonotonicMs.clear()
            _peers.value = emptyMap()
        }
    }

    fun sendPresenceBeacon() {
        val now = clockMs()
        val packet = DcPacket(
            v = PROTOCOL_VERSION,
            k = PacketKinds.PRESENCE,
            uid = myUid,
            ts = now,
            d = json.toJsonObject(selfPresenceProvider())
        )
        sender.enqueue(packet, SendPriority.NORMAL)
    }

    fun onRemoteUserOffline(uid: String) {
        synchronized(peersLock) {
            peerLastSeenMonotonicMs.remove(uid)
            _peers.update { current ->
                if (uid in current) current - uid else current
            }
        }
    }

    /**
     * 更新远端成员说话状态；仅在状态真实发生变化时触发 StateFlow 发射，避免每 400ms 无意义重绘。
     */
    fun updateSpeakingStates(speakingUids: Set<String>): Boolean {
        var changed = false
        synchronized(peersLock) {
            _peers.update { current ->
                val anyDiff = current.any { (uid, state) -> state.speaking != (uid in speakingUids) }
                if (!anyDiff) {
                    changed = false
                    current
                } else {
                    changed = true
                    current.mapValues { (uid, state) ->
                        val nextSpeaking = uid in speakingUids
                        if (state.speaking == nextSpeaking) state else state.copy(speaking = nextSpeaking)
                    }
                }
            }
        }
        return changed
    }

    suspend fun handleIncomingBytes(raw: ByteArray) {
        val packet = runCatching { codec.decode(raw) }.getOrNull() ?: return
        if (packet.v != PROTOCOL_VERSION || packet.uid == myUid) return

        when (packet.k) {
            PacketKinds.PRESENCE -> handlePresence(packet)
            PacketKinds.CHAT -> handleChat(packet)
            PacketKinds.GAME -> handleGame(packet)
            // 忽略未知报文类型以保持前向兼容
        }
    }

    private fun handlePresence(packet: DcPacket) {
        val data = runCatching { json.fromJsonObject<PresenceData>(packet.d) }.getOrNull() ?: return
        val monotonicNow = monotonicClockMs()
        val gameUi = data.game?.takeIf { it.sid.isNotBlank() && it.gid.isNotBlank() }?.let { g ->
            PeerGameUi(sid = g.sid, gid = g.gid, role = g.role, phase = g.phase)
        }
        synchronized(peersLock) {
            peerLastSeenMonotonicMs[packet.uid] = monotonicNow
            val current = _peers.value
            val existing = current[packet.uid]
            val next = PeerState(
                uid = packet.uid,
                name = data.name,
                avatar = data.avatar.coerceIn(0, AvatarSpec.MAX_AVATAR_ID),
                joinedAt = data.joinedAt,
                liveStream = data.liveStream?.takeIf { it.isNotBlank() },
                game = gameUi,
                speaking = existing?.speaking ?: false
            )
            // 心跳仅续期而业务字段无变化时，避免触发 StateFlow 无效重建（rev 不参与 UI 判等）
            if (existing != next) {
                _peers.value = current + (packet.uid to next)
            }
        }
        val rev = data.game?.rev
        if (data.game != null && data.game.role == GameRoles.HOST && rev != null && rev > 0) {
            onGamePresenceRev(packet.uid, data.game.sid, rev)
        }
    }

    private suspend fun handleChat(packet: DcPacket) {
        val item = runCatching { json.fromJsonObject<ChatItem>(packet.d) }.getOrNull() ?: return
        if (item.id.isBlank() || item.name.isBlank() || item.type.isBlank()) return
        val normalized = item.copy(
            uid = item.uid.ifBlank { packet.uid },
            ts = if (item.ts > 0L) item.ts else packet.ts,
            avatar = item.avatar.coerceIn(0, AvatarSpec.MAX_AVATAR_ID)
        )
        onChatMessageReceived(normalized)
    }

    private suspend fun handleGame(packet: DcPacket) {
        val data = runCatching { json.fromJsonObject<GameData>(packet.d) }.getOrNull() ?: return
        if (data.sid.isBlank() || data.gid.isBlank() || data.t.isBlank()) return

        // 收到 open / join / leave / close 时立刻更新发送方的子房间标记，使语音分组 < 100ms 瞬切
        if (data.t == GameSubTypes.OPEN ||
            data.t == GameSubTypes.JOIN ||
            data.t == GameSubTypes.LEAVE ||
            data.t == GameSubTypes.CLOSE
        ) {
            synchronized(peersLock) {
                val current = _peers.value
                val existing = current[packet.uid]
                if (existing != null) {
                    val nextGame = when (data.t) {
                        GameSubTypes.OPEN -> PeerGameUi(data.sid, data.gid, GameRoles.HOST, GamePhases.LOBBY)
                        GameSubTypes.JOIN -> PeerGameUi(data.sid, data.gid, GameRoles.PLAYER, existing.game?.phase ?: GamePhases.LOBBY)
                        GameSubTypes.LEAVE, GameSubTypes.CLOSE -> if (existing.game?.sid == data.sid) null else existing.game
                        else -> existing.game
                    }
                    if (existing.game != nextGame) {
                        _peers.value = current + (packet.uid to existing.copy(game = nextGame))
                    }
                }
            }
        }

        onGamePacketReceived(packet.uid, packet.ts, data)
    }

    fun pruneExpiredPeers() {
        val monotonicNow = monotonicClockMs()
        synchronized(peersLock) {
            val expiredUids = peerLastSeenMonotonicMs.entries
                .filter { (_, seenAt) -> monotonicNow - seenAt > PEER_TIMEOUT_MS }
                .map { it.key }
            if (expiredUids.isEmpty()) return
            for (uid in expiredUids) {
                peerLastSeenMonotonicMs.remove(uid)
            }
            _peers.update { current ->
                current - expiredUids.toSet()
            }
        }
    }
}
