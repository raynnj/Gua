package com.gua.app.ui.room

import android.app.Application
import android.content.ContentResolver
import android.graphics.BitmapFactory
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.provider.OpenableColumns
import android.view.Surface
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.gua.app.GuaApplication
import com.gua.app.core.media.OssUploader
import com.gua.app.core.media.UploadProgress
import com.gua.app.core.protocol.ChatData
import com.gua.app.core.protocol.ChatItem
import com.gua.app.core.protocol.ChatTypes
import com.gua.app.core.protocol.DataChannelSender
import com.gua.app.core.protocol.DcPacket
import com.gua.app.core.protocol.FileBody
import com.gua.app.core.protocol.FileKinds
import com.gua.app.core.protocol.JsonPacketCodec
import com.gua.app.core.protocol.MessageValidator
import com.gua.app.core.protocol.PacketKinds
import com.gua.app.core.protocol.PresenceData
import com.gua.app.core.protocol.RoomSyncEngine
import com.gua.app.core.protocol.SendPriority
import com.gua.app.core.protocol.TextBody
import com.gua.app.core.protocol.toJsonObject
import com.gua.app.core.signing.AliyunSigner
import com.gua.app.core.signing.ErtmpPushTarget
import com.gua.app.core.storage.LocalMessageEntity
import com.gua.app.core.storage.UserProfile
import com.gua.app.live.AliRtsLivePlayer
import com.gua.app.live.LiveStreamListener
import com.gua.app.live.LiveStreamPlayer
import com.gua.app.rtc.AliRtcVoiceEngine
import com.gua.app.rtc.NoOpRtcVoiceEngine
import com.gua.app.rtc.RtcVoiceEngine
import com.gua.app.rtc.RtcVoiceListener
import com.gua.app.service.VoiceKeepAliveService
import com.gua.app.ui.components.VoiceMemberUi
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.util.UUID

enum class VoiceConnectionState {
    CONNECTING,
    RECONNECTING,
    CONNECTED,
    FAILED
}

data class BroadcastCredentials(
    val ertmp: ErtmpPushTarget,
    val whipUrl: String
)

data class GuaUiState(
    val profile: UserProfile = UserProfile(
        uid = "",
        nickname = "好友",
        avatarId = 3,
        joinMicEnabled = true,
        liveVolume = 0.65f,
        voiceVolume = 100
    ),
    val currentRoomCode: String? = null,
    val voiceConnectionState: VoiceConnectionState = VoiceConnectionState.CONNECTING,
    val micEnabled: Boolean = true,
    val deafened: Boolean = false,
    val localSpeaking: Boolean = false,
    val isBroadcastingLive: Boolean = false,
    val watchingStream: String? = null,
    val watchingHostName: String = "",
    val livePlaybackError: Boolean = false,
    val liveMuted: Boolean = false,
    val isLandscapeFullscreen: Boolean = false,
    val danmakuEnabled: Boolean = true,
    val members: List<VoiceMemberUi> = emptyList(),
    val messages: List<ChatItem> = emptyList(),
    val danmakuQueue: List<ChatItem> = emptyList(),
    val uploadingFile: Boolean = false,
    val uploadProgress: UploadProgress? = null,
    val toastMessage: String? = null
)

/**
 * 增量合并聊天消息：按 id 去重并按 (ts ASC, id ASC) 稳定排序。
 */
internal fun mergeMessagesInOrder(
    existing: List<ChatItem>,
    incoming: List<ChatItem>
): List<ChatItem> {
    if (incoming.isEmpty()) return existing
    val seenIds = HashSet<String>(existing.size + incoming.size)
    val merged = ArrayList<ChatItem>(existing.size + incoming.size)
    for (item in existing) {
        if (seenIds.add(item.id)) {
            merged.add(item)
        }
    }
    var addedAny = false
    for (item in incoming) {
        if (seenIds.add(item.id)) {
            merged.add(item)
            addedAny = true
        }
    }
    if (!addedAny) return existing
    merged.sortWith(compareBy<ChatItem>({ it.ts }, { it.id }))
    return merged
}

private fun Char.isAsciiRoomChar(): Boolean =
    this in 'a'..'z' || this in 'A'..'Z' || this in '0'..'9' || this == '-' || this == '_'

class RoomViewModel(application: Application) : AndroidViewModel(application) {

    private val app = application as GuaApplication
    private val config = app.cloudConfig
    private val prefs = app.userPrefs
    private val messageDao = app.database.messageDao()
    private val ossUploader = app.ossUploader
    private val codec = JsonPacketCodec()
    private val ioCleanupScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    private val _uiState = MutableStateFlow(GuaUiState())
    val uiState: StateFlow<GuaUiState> = _uiState.asStateFlow()

    private var rtcEngine: RtcVoiceEngine? = null
    private var livePlayer: LiveStreamPlayer? = null
    private var sender: DataChannelSender? = null
    private var syncEngine: RoomSyncEngine? = null

    private var peersJob: Job? = null
    private var uploadJob: Job? = null
    private var voiceRetryJob: Job? = null
    private var nicknamePersistJob: Job? = null
    private var liveVolumePersistJob: Job? = null
    private var voiceVolumePersistJob: Job? = null

    private var pendingNickname: String? = null
    private var pendingLiveVolume: Float? = null
    private var pendingVoiceVolume: Int? = null
    private var pendingRoomToJoin: String? = null

    private var joinedAtMs: Long = 0L
    private var initialSyncBaselineTs: Long? = null
    private var voiceRetryAttempt: Int = 0
    private var currentSurface: Surface? = null
    @Volatile private var roomSessionSeq: Int = 0

    init {
        viewModelScope.launch {
            prefs.ensureUid()
            prefs.profileFlow.collect { stored ->
                val effectiveNickname = if (nicknamePersistJob?.isActive == true) {
                    pendingNickname ?: stored.nickname
                } else {
                    stored.nickname
                }
                val effectiveLiveVol = if (liveVolumePersistJob?.isActive == true) {
                    pendingLiveVolume ?: stored.liveVolume
                } else {
                    stored.liveVolume
                }
                val effectiveVoiceVol = if (voiceVolumePersistJob?.isActive == true) {
                    pendingVoiceVolume ?: stored.voiceVolume
                } else {
                    stored.voiceVolume
                }
                val mergedProfile = stored.copy(
                    nickname = effectiveNickname,
                    liveVolume = effectiveLiveVol,
                    voiceVolume = effectiveVoiceVol
                )
                _uiState.update { it.copy(profile = mergedProfile) }
                refreshMembersUi()
            }
        }
        VoiceKeepAliveService.onToggleMicAction = {
            viewModelScope.launch { toggleMic() }
        }
        VoiceKeepAliveService.onLeaveRoomAction = {
            viewModelScope.launch { leaveRoom() }
        }
    }

    fun setPendingRoomToJoin(roomCode: String?) {
        pendingRoomToJoin = roomCode
    }

    fun consumePendingRoomToJoin(): String? = pendingRoomToJoin.also { pendingRoomToJoin = null }

    fun updateNickname(name: String) {
        val clean = name.trim().take(16)
        pendingNickname = clean.ifEmpty { null }
        if (clean.isNotEmpty()) {
            _uiState.update { it.copy(profile = it.profile.copy(nickname = clean)) }
        }
        nicknamePersistJob?.cancel()
        nicknamePersistJob = viewModelScope.launch {
            delay(PREF_PERSIST_DEBOUNCE_MS)
            val target = pendingNickname ?: return@launch
            prefs.updateNickname(target)
        }
    }

    private suspend fun flushPendingNicknameSave() {
        nicknamePersistJob?.cancel()
        nicknamePersistJob = null
        val target = pendingNickname?.trim()?.take(16)
        pendingNickname = null
        if (!target.isNullOrEmpty()) {
            prefs.updateNickname(target)
            _uiState.update { it.copy(profile = it.profile.copy(nickname = target)) }
        }
    }

    fun updateAvatarId(avatarId: Int) {
        viewModelScope.launch { prefs.updateAvatarId(avatarId) }
    }

    fun updateJoinMicEnabled(enabled: Boolean) {
        viewModelScope.launch { prefs.updateJoinMicEnabled(enabled) }
    }

    fun consumeToast() {
        _uiState.update { it.copy(toastMessage = null) }
    }

    fun buildFreshBroadcastCredentials(): BroadcastCredentials? {
        val uid = _uiState.value.profile.uid
        if (!config.isLiveConfigured || uid.isBlank()) return null
        val expireAt = (System.currentTimeMillis() / 1000L) + 3600L
        val ertmp = AliyunSigner.buildErtmpPushTarget(
            pushDomain = config.livePushDomain,
            appName = config.liveAppName,
            streamName = uid,
            authKey = config.liveAuthKey,
            expireAtSeconds = expireAt
        )
        val whip = AliyunSigner.buildWhipPushUrl(
            pushDomain = config.livePushDomain,
            appName = config.liveAppName,
            streamName = uid,
            authKey = config.liveAuthKey,
            expireAtSeconds = expireAt
        )
        return BroadcastCredentials(ertmp = ertmp, whipUrl = whip)
    }

    fun enterRoom(roomCode: String) {
        val cleanRoom = roomCode.trim().filter { it.isAsciiRoomChar() }.take(32)
        if (cleanRoom.isEmpty()) return

        if (_uiState.value.currentRoomCode != null || rtcEngine != null || syncEngine != null) {
            leaveRoom()
        }
        val sessionSeq = ++roomSessionSeq
        initialSyncBaselineTs = null
        voiceRetryAttempt = 0

        _uiState.update {
            it.copy(
                currentRoomCode = cleanRoom,
                voiceConnectionState = VoiceConnectionState.CONNECTING,
                micEnabled = it.profile.joinMicEnabled,
                deafened = false,
                localSpeaking = false,
                isBroadcastingLive = false,
                watchingStream = null,
                watchingHostName = "",
                livePlaybackError = false,
                isLandscapeFullscreen = false,
                messages = emptyList(),
                danmakuQueue = emptyList()
            )
        }

        viewModelScope.launch {
            flushPendingNicknameSave()
            val uid = prefs.ensureUid()
            if (roomSessionSeq != sessionSeq) return@launch

            val safeNickname = _uiState.value.profile.nickname.trim().ifBlank { "好友" }
            val profile = _uiState.value.profile.copy(uid = uid, nickname = safeNickname)

            // 进房时在 IO 线程一次性加载本地历史并快照基线时间戳（早于任何实时消息入列）
            val (loadedMessages, baselineTs) = withContext(Dispatchers.IO) {
                val entities = runCatching { messageDao.loadRoomMessages(cleanRoom) }.getOrDefault(emptyList())
                val decoded = entities.mapNotNull { entity ->
                    runCatching { entity.toChatItem() }.getOrNull()
                }
                val latestTs = runCatching { messageDao.getLatestTimestamp(cleanRoom) }.getOrNull()
                decoded to latestTs
            }
            if (roomSessionSeq != sessionSeq) return@launch

            initialSyncBaselineTs = baselineTs
            joinedAtMs = System.currentTimeMillis()
            _uiState.update { cur ->
                cur.copy(
                    profile = profile,
                    messages = mergeMessagesInOrder(cur.messages, loadedMessages)
                )
            }
            refreshMembersUi()

            startVoiceSession(cleanRoom, sessionSeq, resetRetryCount = true)
        }
    }

    fun reconnectVoice() {
        val roomCode = _uiState.value.currentRoomCode ?: return
        val sessionSeq = roomSessionSeq
        // 断线期间可能错过新消息，以当前内存最新时间戳作为重连同步基线
        val latestInMemoryTs = _uiState.value.messages.maxOfOrNull { it.ts }
        if (latestInMemoryTs != null) {
            initialSyncBaselineTs = latestInMemoryTs
        }
        startVoiceSession(roomCode, sessionSeq, resetRetryCount = true)
    }

    private fun startVoiceSession(roomCode: String, sessionSeq: Int, resetRetryCount: Boolean) {
        if (roomSessionSeq != sessionSeq) return
        if (resetRetryCount) {
            voiceRetryAttempt = 0
        }
        voiceRetryJob?.cancel()
        voiceRetryJob = null
        teardownVoiceResourcesOnly()

        val stateSnapshot = _uiState.value
        val profile = stateSnapshot.profile
        val uid = profile.uid
        if (uid.isBlank()) return

        _uiState.update {
            it.copy(
                voiceConnectionState = if (voiceRetryAttempt == 0) {
                    VoiceConnectionState.CONNECTING
                } else {
                    VoiceConnectionState.RECONNECTING
                }
            )
        }

        val engine: RtcVoiceEngine = if (config.isArtcConfigured) {
            AliRtcVoiceEngine(app)
        } else {
            NoOpRtcVoiceEngine()
        }
        rtcEngine = engine

        val dcSender = DataChannelSender(codec = codec) { bytes ->
            engine.sendDataChannelMessage(bytes)
        }
        dcSender.start(viewModelScope)
        sender = dcSender

        val sync = RoomSyncEngine(
            myUid = uid,
            sender = dcSender,
            codec = codec,
            selfPresenceProvider = {
                val cur = _uiState.value
                PresenceData(
                    name = cur.profile.nickname,
                    avatar = cur.profile.avatarId,
                    joinedAt = joinedAtMs,
                    liveStream = if (cur.isBroadcastingLive) uid else null
                )
            },
            queryLocalHistory = { sinceTs, limit ->
                withContext(Dispatchers.IO) {
                    runCatching {
                        messageDao.queryRecent(roomCode, sinceTs, limit)
                            .mapNotNull { entity -> runCatching { entity.toChatItem() }.getOrNull() }
                    }.getOrDefault(emptyList())
                }
            },
            getLatestLocalTs = { initialSyncBaselineTs },
            onChatMessageReceived = { item ->
                if (roomSessionSeq != sessionSeq) return@RoomSyncEngine
                _uiState.update { cur ->
                    cur.copy(messages = mergeMessagesInOrder(cur.messages, listOf(item)))
                }
                pushDanmakuIfEligible(item)
                viewModelScope.launch(Dispatchers.IO) {
                    runCatching { messageDao.insert(LocalMessageEntity.fromChatItem(roomCode, item)) }
                }
            },
            onSyncedMessagesReceived = { items ->
                if (roomSessionSeq != sessionSeq) return@RoomSyncEngine
                _uiState.update { cur ->
                    cur.copy(messages = mergeMessagesInOrder(cur.messages, items))
                }
                viewModelScope.launch(Dispatchers.IO) {
                    runCatching {
                        messageDao.insertAll(items.map { LocalMessageEntity.fromChatItem(roomCode, it) })
                    }
                }
            }
        )
        syncEngine = sync
        observePeers(sync)

        val base64Token = if (config.isArtcConfigured) {
            AliyunSigner.createArtcBase64Token(
                appId = config.artcAppId,
                appKey = config.artcAppKey,
                channelId = roomCode,
                userId = uid
            )
        } else {
            ""
        }

        engine.joinRoom(
            base64Token = base64Token,
            displayName = profile.nickname,
            initialMicEnabled = stateSnapshot.micEnabled,
            initialVoiceVolume = profile.voiceVolume,
            listener = object : RtcVoiceListener {
                override fun onJoinResult(success: Boolean, errorMessage: String?) {
                    viewModelScope.launch {
                        if (roomSessionSeq != sessionSeq) return@launch
                        if (success) {
                            voiceRetryAttempt = 0
                            _uiState.update { it.copy(voiceConnectionState = VoiceConnectionState.CONNECTED) }
                            val cur = _uiState.value
                            if (cur.deafened) {
                                engine.setDeafened(true)
                            }
                            VoiceKeepAliveService.startOrUpdate(
                                context = app,
                                roomCode = roomCode,
                                micMuted = !cur.micEnabled
                            )
                            sync.start(viewModelScope, initialSyncBaselineTs)
                            refreshMembersUi()
                        } else {
                            handleVoiceJoinFailure(roomCode, sessionSeq)
                        }
                    }
                }

                override fun onDataChannelMessage(uid: String, data: ByteArray) {
                    viewModelScope.launch {
                        if (roomSessionSeq != sessionSeq) return@launch
                        sync.handleIncomingBytes(data)
                    }
                }

                override fun onRemoteUserOffline(uid: String) {
                    viewModelScope.launch {
                        if (roomSessionSeq != sessionSeq) return@launch
                        sync.onRemoteUserOffline(uid)
                    }
                }

                override fun onSpeakingUsersChanged(speakingUids: Set<String>, localSpeaking: Boolean) {
                    viewModelScope.launch {
                        if (roomSessionSeq != sessionSeq) return@launch
                        sync.updateSpeakingStates(speakingUids)
                        _uiState.update { it.copy(localSpeaking = localSpeaking) }
                        refreshMembersUi()
                    }
                }

                override fun onConnectionReconnecting() {
                    viewModelScope.launch {
                        if (roomSessionSeq != sessionSeq) return@launch
                        if (_uiState.value.voiceConnectionState == VoiceConnectionState.CONNECTED) {
                            _uiState.update { it.copy(voiceConnectionState = VoiceConnectionState.RECONNECTING) }
                        }
                    }
                }

                override fun onConnectionRecovered() {
                    viewModelScope.launch {
                        if (roomSessionSeq != sessionSeq) return@launch
                        if (_uiState.value.voiceConnectionState == VoiceConnectionState.RECONNECTING) {
                            _uiState.update { it.copy(voiceConnectionState = VoiceConnectionState.CONNECTED) }
                        }
                    }
                }

                override fun onConnectionLost() {
                    viewModelScope.launch {
                        if (roomSessionSeq != sessionSeq) return@launch
                        teardownVoiceSessionToFailed()
                    }
                }
            }
        )
        refreshMembersUi()
    }

    private fun handleVoiceJoinFailure(roomCode: String, sessionSeq: Int) {
        if (roomSessionSeq != sessionSeq) return
        teardownVoiceResourcesOnly()
        if (voiceRetryAttempt < VOICE_RETRY_DELAYS_MS.size) {
            val delayMs = VOICE_RETRY_DELAYS_MS[voiceRetryAttempt]
            voiceRetryAttempt++
            _uiState.update {
                it.copy(
                    voiceConnectionState = VoiceConnectionState.RECONNECTING,
                    localSpeaking = false
                )
            }
            refreshMembersUi()
            voiceRetryJob = viewModelScope.launch {
                delay(delayMs)
                if (roomSessionSeq != sessionSeq) return@launch
                startVoiceSession(roomCode, sessionSeq, resetRetryCount = false)
            }
        } else {
            teardownVoiceSessionToFailed()
        }
    }

    private fun teardownVoiceResourcesOnly() {
        peersJob?.cancel()
        peersJob = null
        syncEngine?.stop()
        syncEngine = null
        sender?.stop()
        sender = null
        val oldRtc = rtcEngine
        rtcEngine = null
        VoiceKeepAliveService.stop(app)
        if (oldRtc != null) {
            ioCleanupScope.launch {
                runCatching { oldRtc.release() }
            }
        }
    }

    private fun teardownVoiceSessionToFailed() {
        voiceRetryJob?.cancel()
        voiceRetryJob = null
        teardownVoiceResourcesOnly()
        _uiState.update {
            it.copy(
                voiceConnectionState = VoiceConnectionState.FAILED,
                localSpeaking = false
            )
        }
        refreshMembersUi()
    }

    fun leaveRoom() {
        roomSessionSeq++
        voiceRetryJob?.cancel()
        voiceRetryJob = null
        peersJob?.cancel()
        peersJob = null
        uploadJob?.cancel()
        uploadJob = null

        syncEngine?.stop()
        syncEngine = null
        sender?.stop()
        sender = null

        val oldRtc = rtcEngine
        rtcEngine = null

        currentSurface = null
        val oldLive = livePlayer
        livePlayer = null
        oldLive?.setListener(null)

        VoiceKeepAliveService.stop(app)

        _uiState.update {
            it.copy(
                currentRoomCode = null,
                voiceConnectionState = VoiceConnectionState.CONNECTING,
                localSpeaking = false,
                isBroadcastingLive = false,
                watchingStream = null,
                watchingHostName = "",
                livePlaybackError = false,
                isLandscapeFullscreen = false,
                uploadingFile = false,
                uploadProgress = null,
                members = emptyList(),
                messages = emptyList(),
                danmakuQueue = emptyList()
            )
        }

        if (oldRtc != null || oldLive != null) {
            ioCleanupScope.launch {
                runCatching { oldRtc?.release() }
                runCatching { oldLive?.release() }
            }
        }
    }

    fun toggleMic() {
        val nextEnabled = !_uiState.value.micEnabled
        _uiState.update { it.copy(micEnabled = nextEnabled) }
        rtcEngine?.setMicMuted(!nextEnabled)
        val cur = _uiState.value
        if (cur.voiceConnectionState == VoiceConnectionState.CONNECTED) {
            cur.currentRoomCode?.let { room ->
                VoiceKeepAliveService.startOrUpdate(app, room, micMuted = !nextEnabled)
            }
        }
        refreshMembersUi()
    }

    fun toggleDeafen() {
        val nextDeafened = !_uiState.value.deafened
        _uiState.update { it.copy(deafened = nextDeafened) }
        rtcEngine?.setDeafened(nextDeafened)
    }

    fun toggleMyLiveBroadcast() {
        val next = !_uiState.value.isBroadcastingLive
        _uiState.update {
            it.copy(isBroadcastingLive = next)
        }
        reconcileWatchingHost()
        refreshMembersUi()
    }

    fun watchStreamer(member: VoiceMemberUi) {
        val stream = member.liveStream ?: return
        _uiState.update {
            it.copy(
                watchingStream = stream,
                watchingHostName = member.name,
                livePlaybackError = false
            )
        }
        startLivePlayback(stream)
    }

    fun retryLivePlayback() {
        val stream = _uiState.value.watchingStream ?: return
        _uiState.update { it.copy(livePlaybackError = false) }
        startLivePlayback(stream)
    }

    fun stopWatchingLive() {
        livePlayer?.stop()
        _uiState.update {
            it.copy(
                watchingStream = null,
                watchingHostName = "",
                livePlaybackError = false,
                isLandscapeFullscreen = false,
                danmakuQueue = emptyList()
            )
        }
    }

    fun attachVideoSurface(surface: Surface?) {
        currentSurface = surface
        livePlayer?.attachSurface(surface)
    }

    fun onVideoSurfaceChanged() {
        livePlayer?.onSurfaceChanged()
    }

    fun detachVideoSurface(surface: Surface) {
        if (currentSurface === surface) {
            currentSurface = null
            livePlayer?.attachSurface(null)
        }
    }

    fun setLandscapeFullscreen(fullscreen: Boolean) {
        _uiState.update {
            it.copy(
                isLandscapeFullscreen = fullscreen,
                danmakuQueue = emptyList()
            )
        }
    }

    fun toggleDanmaku() {
        _uiState.update {
            val next = !it.danmakuEnabled
            it.copy(
                danmakuEnabled = next,
                danmakuQueue = if (next) it.danmakuQueue else emptyList()
            )
        }
    }

    fun setLiveVolume(volume: Float) {
        val clamped = volume.coerceIn(0f, 1f)
        pendingLiveVolume = clamped
        _uiState.update {
            it.copy(
                profile = it.profile.copy(liveVolume = clamped),
                liveMuted = clamped == 0f
            )
        }
        livePlayer?.setVolume(clamped)
        livePlayer?.setMuted(clamped == 0f)
        liveVolumePersistJob?.cancel()
        liveVolumePersistJob = viewModelScope.launch {
            delay(PREF_PERSIST_DEBOUNCE_MS)
            val target = pendingLiveVolume ?: return@launch
            prefs.updateLiveVolume(target)
        }
    }

    fun toggleLiveMute() {
        val cur = _uiState.value
        val nextMuted = !cur.liveMuted
        if (!nextMuted && cur.profile.liveVolume <= 0f) {
            val restored = DEFAULT_UNMUTE_LIVE_VOLUME
            pendingLiveVolume = restored
            _uiState.update {
                it.copy(
                    profile = it.profile.copy(liveVolume = restored),
                    liveMuted = false
                )
            }
            livePlayer?.setVolume(restored)
            livePlayer?.setMuted(false)
            liveVolumePersistJob?.cancel()
            liveVolumePersistJob = viewModelScope.launch {
                delay(PREF_PERSIST_DEBOUNCE_MS)
                val target = pendingLiveVolume ?: return@launch
                prefs.updateLiveVolume(target)
            }
            return
        }
        _uiState.update { it.copy(liveMuted = nextMuted) }
        livePlayer?.setMuted(nextMuted)
    }

    fun setVoiceVolume(volume: Int) {
        val clamped = volume.coerceIn(0, 200)
        pendingVoiceVolume = clamped
        _uiState.update { it.copy(profile = it.profile.copy(voiceVolume = clamped)) }
        rtcEngine?.setPlayoutVolume(clamped)
        voiceVolumePersistJob?.cancel()
        voiceVolumePersistJob = viewModelScope.launch {
            delay(PREF_PERSIST_DEBOUNCE_MS)
            val target = pendingVoiceVolume ?: return@launch
            prefs.updateVoiceVolume(target)
        }
    }

    fun sendTextMessage(rawText: String): Boolean {
        val roomCode = _uiState.value.currentRoomCode ?: return false
        val trimmed = rawText.trim()
        if (!MessageValidator.isTextWithinLimit(trimmed)) {
            _uiState.update { it.copy(toastMessage = "消息过长，请精简后再发送") }
            return false
        }

        val profile = _uiState.value.profile
        val now = System.currentTimeMillis()
        val bodyObj = codec.json.toJsonObject(TextBody(trimmed))
        val item = ChatItem(
            id = UUID.randomUUID().toString(),
            uid = profile.uid,
            ts = now,
            name = profile.nickname,
            avatar = profile.avatarId,
            type = ChatTypes.TEXT,
            body = bodyObj
        )

        val packet = DcPacket(
            v = 1,
            k = PacketKinds.CHAT,
            uid = profile.uid,
            ts = now,
            d = codec.json.toJsonObject(item.toChatData())
        )
        val queued = sender?.enqueue(packet, SendPriority.HIGH) ?: false
        if (!queued) {
            _uiState.update {
                it.copy(
                    toastMessage = if (_uiState.value.voiceConnectionState == VoiceConnectionState.FAILED) {
                        "语音连接已断开，请先重新连接"
                    } else {
                        "消息过长，请精简后再发送"
                    }
                )
            }
            return false
        }

        _uiState.update { cur ->
            cur.copy(messages = mergeMessagesInOrder(cur.messages, listOf(item)))
        }
        pushDanmakuIfEligible(item)
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { messageDao.insert(LocalMessageEntity.fromChatItem(roomCode, item)) }
        }
        return true
    }

    fun resolveMediaUrl(rawUrl: String): String = ossUploader.resolveSignedGetUrl(rawUrl)

    fun cancelUpload() {
        uploadJob?.cancel()
    }

    fun sendFileFromUri(uri: Uri) {
        val roomCode = _uiState.value.currentRoomCode ?: return
        if (!config.isOssConfigured) {
            _uiState.update { it.copy(toastMessage = "暂未启用图片与文件上传") }
            return
        }
        if (uploadJob?.isActive == true) {
            _uiState.update { it.copy(toastMessage = "当前有文件正在上传，请稍候或先取消") }
            return
        }

        val sessionSeq = roomSessionSeq
        val job = viewModelScope.launch(start = CoroutineStart.LAZY) {
            val selfJob = coroutineContext[Job]
            _uiState.update { it.copy(uploadingFile = true) }
            try {
                val fileBody = withContext(Dispatchers.IO) {
                    val cr = app.contentResolver
                    val mime = cr.getType(uri)
                    val (fileName, fileSize) = queryFileMeta(cr, uri)
                    val effectiveMime = OssUploader.inferMimeType(mime, fileName)
                    val kind = OssUploader.resolveFileKind(
                        effectiveMime,
                        OssUploader.sanitizeFileExtension(fileName)
                    )
                    val (mediaW, mediaH, mediaDur) = extractLocalMediaMeta(cr, uri, kind)
                    ossUploader.uploadUri(
                        contentResolver = cr,
                        uri = uri,
                        fileName = fileName,
                        mimeType = effectiveMime,
                        fileSize = fileSize,
                        fingerprintToken = uri.toString(),
                        width = mediaW,
                        height = mediaH,
                        durationMs = mediaDur,
                        onProgress = { progress ->
                            _uiState.update { it.copy(uploadProgress = progress) }
                        }
                    ).getOrThrow()
                }
                if (roomSessionSeq != sessionSeq || _uiState.value.currentRoomCode != roomCode) {
                    return@launch
                }
                broadcastFileMessage(roomCode, fileBody)
            } catch (_: CancellationException) {
                if (roomSessionSeq == sessionSeq) {
                    _uiState.update { it.copy(toastMessage = "已取消上传") }
                }
            } catch (err: Throwable) {
                if (roomSessionSeq == sessionSeq) {
                    val safeMsg = when {
                        err is IllegalStateException && err.message in setOf(
                            "暂未启用文件上传功能",
                            "无法读取所选文件",
                            "仅支持上传最大 200MB 的文件"
                        ) -> err.message!!
                        else -> "上传失败，请检查网络后重试"
                    }
                    _uiState.update { it.copy(toastMessage = safeMsg) }
                }
            } finally {
                if (roomSessionSeq == sessionSeq && uploadJob === selfJob) {
                    _uiState.update { it.copy(uploadingFile = false, uploadProgress = null) }
                    uploadJob = null
                }
            }
        }
        uploadJob = job
        job.start()
    }

    private fun fitFileBodyToPacketLimit(
        fileBody: FileBody,
        id: String,
        profile: UserProfile,
        ts: Long
    ): FileBody = MessageValidator.fitFileBodyToPacketLimit(fileBody) { candidate ->
        val chatData = ChatData(
            id = id,
            name = profile.nickname,
            avatar = profile.avatarId,
            type = ChatTypes.FILE,
            body = codec.json.toJsonObject(candidate)
        )
        val packet = DcPacket(
            v = 1,
            k = PacketKinds.CHAT,
            uid = profile.uid,
            ts = ts,
            d = codec.json.toJsonObject(chatData)
        )
        codec.encode(packet).size
    }

    private fun broadcastFileMessage(roomCode: String, fileBody: FileBody) {
        val profile = _uiState.value.profile
        val now = System.currentTimeMillis()
        val id = UUID.randomUUID().toString()
        val fittedBody = fitFileBodyToPacketLimit(fileBody, id, profile, now)
        val item = ChatItem(
            id = id,
            uid = profile.uid,
            ts = now,
            name = profile.nickname,
            avatar = profile.avatarId,
            type = ChatTypes.FILE,
            body = codec.json.toJsonObject(fittedBody)
        )
        val packet = DcPacket(
            v = 1,
            k = PacketKinds.CHAT,
            uid = profile.uid,
            ts = now,
            d = codec.json.toJsonObject(item.toChatData())
        )
        val queued = sender?.enqueue(packet, SendPriority.HIGH) ?: false
        if (!queued) {
            _uiState.update { it.copy(toastMessage = "文件信息过长，未能发送到房间") }
            return
        }
        _uiState.update { cur ->
            cur.copy(messages = mergeMessagesInOrder(cur.messages, listOf(item)))
        }
        viewModelScope.launch(Dispatchers.IO) {
            runCatching { messageDao.insert(LocalMessageEntity.fromChatItem(roomCode, item)) }
        }
    }

    private fun startLivePlayback(streamName: String) {
        if (!config.isLiveConfigured) {
            _uiState.update { it.copy(toastMessage = "暂未启用直播观看功能") }
            return
        }
        val sessionSeq = roomSessionSeq
        val player = livePlayer ?: AliRtsLivePlayer(app).also {
            livePlayer = it
            it.attachSurface(currentSurface)
        }
        player.setListener(object : LiveStreamListener {
            override fun onPlaybackStarted() {
                viewModelScope.launch {
                    if (roomSessionSeq != sessionSeq) return@launch
                    if (_uiState.value.watchingStream == streamName) {
                        _uiState.update { it.copy(livePlaybackError = false) }
                    }
                }
            }

            override fun onPlaybackError() {
                viewModelScope.launch {
                    if (roomSessionSeq != sessionSeq) return@launch
                    if (_uiState.value.watchingStream == streamName) {
                        _uiState.update { it.copy(livePlaybackError = true) }
                    }
                }
            }
        })
        val playUrl = AliyunSigner.buildRtsPlayUrl(
            playDomain = config.livePlayDomain,
            appName = config.liveAppName,
            streamName = streamName,
            authKey = config.liveAuthKey
        )
        player.start(
            url = playUrl,
            volume = _uiState.value.profile.liveVolume,
            muted = _uiState.value.liveMuted
        )
    }

    private fun observePeers(sync: RoomSyncEngine) {
        peersJob?.cancel()
        peersJob = viewModelScope.launch {
            sync.peers.collect {
                reconcileWatchingHost()
                refreshMembersUi()
            }
        }
    }

    private fun reconcileWatchingHost() {
        val state = _uiState.value
        val watching = state.watchingStream ?: return
        if (watching == state.profile.uid) {
            if (!state.isBroadcastingLive) {
                stopWatchingLive()
            }
            return
        }
        val host = syncEngine?.peers?.value?.values?.firstOrNull { it.liveStream == watching }
        if (host == null) {
            stopWatchingLive()
            _uiState.update { it.copy(toastMessage = "主播已结束直播") }
        } else if (host.name != state.watchingHostName) {
            _uiState.update { it.copy(watchingHostName = host.name) }
        }
    }

    private fun refreshMembersUi() {
        val state = _uiState.value
        if (state.currentRoomCode == null) return
        val self = VoiceMemberUi(
            uid = state.profile.uid,
            name = state.profile.nickname,
            avatarId = state.profile.avatarId,
            isSelf = true,
            isSpeaking = state.localSpeaking,
            isMuted = !state.micEnabled,
            liveStream = if (state.isBroadcastingLive) state.profile.uid else null
        )
        val remotes = syncEngine?.peers?.value?.values
            ?.sortedWith(compareBy({ it.joinedAt }, { it.uid }))
            ?.map { peer ->
                VoiceMemberUi(
                    uid = peer.uid,
                    name = peer.name,
                    avatarId = peer.avatar,
                    isSelf = false,
                    isSpeaking = peer.speaking,
                    isMuted = false,
                    liveStream = peer.liveStream
                )
            }.orEmpty()
        _uiState.update { it.copy(members = listOf(self) + remotes) }
    }

    private fun pushDanmakuIfEligible(item: ChatItem) {
        val snapshot = _uiState.value
        if (!snapshot.isLandscapeFullscreen || !snapshot.danmakuEnabled) return
        if (!MessageValidator.isDanmakuEligible(item)) return
        _uiState.update { cur ->
            val updated = (cur.danmakuQueue + item).takeLast(12)
            cur.copy(danmakuQueue = updated)
        }
        viewModelScope.launch {
            delay(7_000L)
            _uiState.update { cur ->
                cur.copy(danmakuQueue = cur.danmakuQueue.filterNot { it.id == item.id })
            }
        }
    }

    private fun queryFileMeta(cr: ContentResolver, uri: Uri): Pair<String, Long> {
        var name: String? = null
        var size = -1L
        cr.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) {
                val nameIdx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (nameIdx >= 0) name = cursor.getString(nameIdx)
                val sizeIdx = cursor.getColumnIndex(OpenableColumns.SIZE)
                if (sizeIdx >= 0 && !cursor.isNull(sizeIdx)) size = cursor.getLong(sizeIdx)
            }
        }
        if (size <= 0L) {
            size = runCatching {
                cr.openFileDescriptor(uri, "r")?.use { it.statSize } ?: -1L
            }.getOrDefault(-1L)
        }
        return (name?.takeIf { it.isNotBlank() } ?: "file_${System.currentTimeMillis()}") to size
    }

    private fun extractLocalMediaMeta(
        cr: ContentResolver,
        uri: Uri,
        kind: String
    ): Triple<Int?, Int?, Long?> {
        return when (kind) {
            FileKinds.IMAGE, FileKinds.GIF -> {
                val bounds = runCatching {
                    val opts = BitmapFactory.Options().apply { inJustDecodeBounds = true }
                    cr.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, opts) }
                    if (opts.outWidth > 0 && opts.outHeight > 0) opts.outWidth to opts.outHeight else null
                }.getOrNull()
                Triple(bounds?.first, bounds?.second, null)
            }
            FileKinds.VIDEO -> {
                val retriever = MediaMetadataRetriever()
                try {
                    retriever.setDataSource(app, uri)
                    val rawW = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)?.toIntOrNull()
                    val rawH = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)?.toIntOrNull()
                    val rot = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION)?.toIntOrNull() ?: 0
                    val dur = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull()
                    val swapped = rot == 90 || rot == 270
                    val finalW = if (swapped) rawH else rawW
                    val finalH = if (swapped) rawW else rawH
                    Triple(
                        finalW?.takeIf { it > 0 },
                        finalH?.takeIf { it > 0 },
                        dur?.takeIf { it > 0L }
                    )
                } catch (_: Throwable) {
                    Triple(null, null, null)
                } finally {
                    runCatching { retriever.release() }
                }
            }
            else -> Triple(null, null, null)
        }
    }

    override fun onCleared() {
        VoiceKeepAliveService.onToggleMicAction = null
        VoiceKeepAliveService.onLeaveRoomAction = null
        leaveRoom()
        super.onCleared()
    }

    private companion object {
        val VOICE_RETRY_DELAYS_MS = longArrayOf(1_000L, 2_000L, 4_000L)
        const val PREF_PERSIST_DEBOUNCE_MS = 300L
        const val DEFAULT_UNMUTE_LIVE_VOLUME = 0.05f
    }
}
