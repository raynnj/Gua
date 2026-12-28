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
import com.gua.app.core.game.ActiveGameTableUi
import com.gua.app.core.game.GameCatalog
import com.gua.app.core.game.GameManifestEntry
import com.gua.app.core.media.OssUploader
import com.gua.app.core.media.UploadProgress
import com.gua.app.core.protocol.AvatarSpec
import com.gua.app.core.protocol.ChatData
import com.gua.app.core.protocol.ChatItem
import com.gua.app.core.protocol.ChatTypes
import com.gua.app.core.protocol.DataChannelSender
import com.gua.app.core.protocol.DcPacket
import com.gua.app.core.protocol.FileBody
import com.gua.app.core.protocol.FileKinds
import com.gua.app.core.protocol.GameChatItem
import com.gua.app.core.protocol.GameChatPayload
import com.gua.app.core.protocol.GameData
import com.gua.app.core.protocol.GamePhases
import com.gua.app.core.protocol.GameRoles
import com.gua.app.core.protocol.GameSubTypes
import com.gua.app.core.protocol.JsonPacketCodec
import com.gua.app.core.protocol.MessageValidator
import com.gua.app.core.protocol.PacketKinds
import com.gua.app.core.protocol.PresenceData
import com.gua.app.core.protocol.PresenceGameData
import com.gua.app.core.protocol.RoomSyncEngine
import com.gua.app.core.protocol.SendPriority
import com.gua.app.core.protocol.TextBody
import com.gua.app.core.protocol.fromJsonObject
import com.gua.app.core.protocol.toJsonObject
import com.gua.app.core.network.EdgeApiClient
import com.gua.app.core.network.ErtmpPushTarget
import com.gua.app.core.storage.UserProfile
import com.gua.app.live.AliRtsLivePlayer
import com.gua.app.live.LiveStreamListener
import com.gua.app.live.LiveStreamPlayer
import com.gua.app.rtc.RtcVoiceEngine
import com.gua.app.rtc.RtcVoiceListener
import com.gua.app.service.VoiceKeepAliveService
import com.gua.app.ui.components.VoiceMemberUi
import com.gua.app.ui.game.ActiveSubRoomUi
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.job
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.put
import java.io.IOException
import java.util.UUID

enum class RoomLifecycleState {
    IDLE,
    ENTERING,
    IN_ROOM,
    LEAVING
}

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
    val lifecycleState: RoomLifecycleState = RoomLifecycleState.IDLE,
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
    val voiceErrorHint: String? = null,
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
    val gameCatalog: List<GameManifestEntry> = emptyList(),
    val activeGameTables: List<ActiveGameTableUi> = emptyList(),
    val activeSubRoom: ActiveSubRoomUi? = null,
    val subRoomMembers: List<VoiceMemberUi> = emptyList(),
    val subRoomChatMessages: List<GameChatItem> = emptyList(),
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

    private sealed interface IncomingVoiceEvent {
        class DataChannelMessage(val data: ByteArray) : IncomingVoiceEvent
        data class RemoteUserOffline(val uid: String) : IncomingVoiceEvent
    }

    private val app = application as GuaApplication
    private val config = app.cloudConfig
    private val prefs = app.userPrefs
    private val edgeApiClient: EdgeApiClient by lazy { app.edgeApiClient }
    private val ossUploader: OssUploader by lazy { app.ossUploader }
    private val rtcEngine: RtcVoiceEngine by lazy { app.rtcVoiceEngine }
    private val codec = JsonPacketCodec()
    private val loadedGameCatalog: List<GameManifestEntry> = GameCatalog.loadFromAssets(app)

    private val _uiState = MutableStateFlow(GuaUiState(gameCatalog = loadedGameCatalog))
    val uiState: StateFlow<GuaUiState> = _uiState.asStateFlow()

    private val _gameWebOutbound = MutableSharedFlow<String>(extraBufferCapacity = 64)
    val gameWebOutbound: SharedFlow<String> = _gameWebOutbound.asSharedFlow()

    @Volatile private var selfGamePresence: PresenceGameData? = null
    @Volatile private var lastGameSendWindowStartMs: Long = 0L
    @Volatile private var gameSendCountInWindow: Int = 0

    // L3 房间会话作用域（进房建、退房/onCleared 整组取消）与语音子会话作用域（重连整组重建）
    private var roomScope: CoroutineScope? = null
    private var voiceScope: CoroutineScope? = null

    private var livePlayer: LiveStreamPlayer? = null
    private var sender: DataChannelSender? = null
    private var syncEngine: RoomSyncEngine? = null

    private var enterRoomJob: Job? = null
    private var leaveRoomJob: Job? = null
    private var livePlayJob: Job? = null
    private var voiceConnectJob: Job? = null
    private var voiceRetryJob: Job? = null
    private var reconcileGraceJob: Job? = null
    private var uploadJob: Job? = null
    private var incomingEventsChannel: Channel<IncomingVoiceEvent>? = null
    private val danmakuJobs = mutableListOf<Job>()

    private var nicknamePersistJob: Job? = null
    private var avatarPersistJob: Job? = null
    private var joinMicPersistJob: Job? = null
    private var liveVolumePersistJob: Job? = null
    private var voiceVolumePersistJob: Job? = null

    private var pendingNickname: String? = null
    private var pendingAvatarId: Int? = null
    private var pendingJoinMicEnabled: Boolean? = null
    private var pendingLiveVolume: Float? = null
    private var pendingVoiceVolume: Int? = null
    private var pendingRoomToJoin: String? = null

    private var joinedAtMs: Long = 0L
    private var voiceRetryAttempt: Int = 0
    private var voiceConnectedAtMs: Long = 0L
    private var watchingHostConfirmedInSession: Boolean = false
    private var currentSurface: Surface? = null
    private var activeVoiceEngineToken: Long = 0L

    @Volatile private var roomSessionSeq: Int = 0
    @Volatile private var voiceSessionSeq: Int = 0
    @Volatile private var liveAttemptSeq: Int = 0
    @Volatile private var uploadSeq: Int = 0

    private fun newChildScope(parent: CoroutineScope): CoroutineScope =
        CoroutineScope(parent.coroutineContext + SupervisorJob(parent.coroutineContext.job))

    init {
        viewModelScope.launch {
            prefs.ensureUid()
            prefs.profileFlow.collect { stored ->
                val effectiveNickname = if (nicknamePersistJob?.isActive == true) {
                    pendingNickname ?: stored.nickname
                } else {
                    stored.nickname
                }
                val effectiveAvatarId = if (avatarPersistJob?.isActive == true) {
                    pendingAvatarId ?: stored.avatarId
                } else {
                    stored.avatarId
                }
                val effectiveJoinMic = if (joinMicPersistJob?.isActive == true) {
                    pendingJoinMicEnabled ?: stored.joinMicEnabled
                } else {
                    stored.joinMicEnabled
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
                    avatarId = effectiveAvatarId,
                    joinMicEnabled = effectiveJoinMic,
                    liveVolume = effectiveLiveVol,
                    voiceVolume = effectiveVoiceVol
                )
                _uiState.update { cur ->
                    cur.copy(
                        profile = mergedProfile,
                        liveMuted = if (cur.lifecycleState == RoomLifecycleState.IDLE) {
                            mergedProfile.liveVolume <= 0f
                        } else {
                            cur.liveMuted
                        }
                    )
                }
                refreshMembersUi()
            }
        }
        VoiceKeepAliveService.registerCallbacks(
            owner = this,
            onToggleMic = { viewModelScope.launch { toggleMic() } },
            onLeaveRoom = { viewModelScope.launch { leaveRoom() } }
        )
    }

    fun ensureVoiceKeepAliveRunning() {
        val state = _uiState.value
        val roomCode = state.currentRoomCode ?: return
        val token = activeVoiceEngineToken
        if (state.lifecycleState != RoomLifecycleState.IN_ROOM ||
            state.voiceConnectionState != VoiceConnectionState.CONNECTED ||
            token == 0L
        ) {
            return
        }
        if (!VoiceKeepAliveService.isActiveForSession(token)) {
            VoiceKeepAliveService.start(
                context = app,
                roomCode = roomCode,
                micMuted = !state.micEnabled,
                sessionToken = token
            )
        }
    }

    fun setPendingRoomToJoin(roomCode: String?) {
        pendingRoomToJoin = roomCode
    }

    fun consumePendingRoomToJoin(): String? = pendingRoomToJoin.also { pendingRoomToJoin = null }

    fun updateNickname(name: String) {
        val clean = com.gua.app.core.storage.UserPrefsRepository.truncateNicknameSafely(name)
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
        val target = pendingNickname?.let {
            com.gua.app.core.storage.UserPrefsRepository.truncateNicknameSafely(it)
        }
        pendingNickname = null
        if (!target.isNullOrEmpty()) {
            prefs.updateNickname(target)
            _uiState.update { it.copy(profile = it.profile.copy(nickname = target)) }
        }
    }

    fun updateAvatarId(avatarId: Int) {
        val clamped = avatarId.coerceIn(0, AvatarSpec.MAX_AVATAR_ID)
        pendingAvatarId = clamped
        _uiState.update { it.copy(profile = it.profile.copy(avatarId = clamped)) }
        refreshMembersUi()
        avatarPersistJob?.cancel()
        avatarPersistJob = viewModelScope.launch {
            prefs.updateAvatarId(clamped)
        }
    }

    fun updateJoinMicEnabled(enabled: Boolean) {
        pendingJoinMicEnabled = enabled
        _uiState.update { it.copy(profile = it.profile.copy(joinMicEnabled = enabled)) }
        joinMicPersistJob?.cancel()
        joinMicPersistJob = viewModelScope.launch {
            prefs.updateJoinMicEnabled(enabled)
        }
    }

    fun consumeToast() {
        _uiState.update { it.copy(toastMessage = null) }
    }

    suspend fun fetchFreshBroadcastCredentials(): BroadcastCredentials? {
        val uid = _uiState.value.profile.uid
        if (!config.isConfigured || uid.isBlank()) return null
        return edgeApiClient.fetchLivePushCredentials(uid).getOrNull()?.let { resp ->
            BroadcastCredentials(ertmp = resp.ertmp, whipUrl = resp.whipUrl)
        }
    }

    fun enterRoom(roomCode: String) {
        if (_uiState.value.lifecycleState != RoomLifecycleState.IDLE) return
        val cleanRoom = roomCode.trim().filter { it.isAsciiRoomChar() }.take(32)
        if (cleanRoom.isEmpty()) return

        val sessionSeq = ++roomSessionSeq
        voiceSessionSeq++
        uploadSeq++
        voiceRetryAttempt = 0
        watchingHostConfirmedInSession = false

        _uiState.update {
            it.copy(
                lifecycleState = RoomLifecycleState.ENTERING,
                uploadingFile = false,
                uploadProgress = null
            )
        }

        enterRoomJob?.cancel()
        enterRoomJob = viewModelScope.launch {
            try {
                flushPendingNicknameSave()
                val uid = prefs.ensureUid()
                if (roomSessionSeq != sessionSeq) return@launch

                roomScope?.cancel()
                roomScope = newChildScope(viewModelScope)
                voiceScope = null

                joinedAtMs = System.currentTimeMillis()
                _uiState.update { cur ->
                    val safeNickname = cur.profile.nickname.trim().ifBlank { "好友" }
                    val updatedProfile = cur.profile.copy(uid = uid, nickname = safeNickname)
                    cur.copy(
                        lifecycleState = RoomLifecycleState.IN_ROOM,
                        profile = updatedProfile,
                        currentRoomCode = cleanRoom,
                        voiceConnectionState = VoiceConnectionState.CONNECTING,
                        voiceErrorHint = null,
                        micEnabled = updatedProfile.joinMicEnabled,
                        deafened = false,
                        localSpeaking = false,
                        isBroadcastingLive = false,
                        watchingStream = null,
                        watchingHostName = "",
                        livePlaybackError = false,
                        liveMuted = updatedProfile.liveVolume <= 0f,
                        isLandscapeFullscreen = false,
                        uploadingFile = false,
                        uploadProgress = null,
                        members = emptyList(),
                        messages = emptyList(),
                        danmakuQueue = emptyList()
                    )
                }
                refreshMembersUi()
                startVoiceSession(cleanRoom, sessionSeq, resetRetryCount = true)
            } catch (ce: CancellationException) {
                throw ce
            } catch (_: Throwable) {
                if (roomSessionSeq == sessionSeq) {
                    roomScope?.cancel()
                    roomScope = null
                    voiceScope = null
                    _uiState.update {
                        it.copy(
                            lifecycleState = RoomLifecycleState.IDLE,
                            currentRoomCode = null,
                            toastMessage = "进入房间失败，请稍后重试"
                        )
                    }
                }
            }
        }
    }

    fun reconnectVoice() {
        val state = _uiState.value
        if (state.lifecycleState != RoomLifecycleState.IN_ROOM) return
        val roomCode = state.currentRoomCode ?: return
        startVoiceSession(roomCode, roomSessionSeq, resetRetryCount = true)
    }

    private fun startVoiceSession(roomCode: String, sessionSeq: Int, resetRetryCount: Boolean) {
        val activeRoomScope = roomScope ?: return
        if (roomSessionSeq != sessionSeq || _uiState.value.lifecycleState != RoomLifecycleState.IN_ROOM) return
        if (resetRetryCount) {
            voiceRetryAttempt = 0
        }
        voiceRetryJob?.cancel()
        voiceRetryJob = null
        voiceConnectJob?.cancel()
        voiceConnectJob = null
        reconcileGraceJob?.cancel()
        reconcileGraceJob = null

        val voiceSeq = ++voiceSessionSeq
        watchingHostConfirmedInSession = false

        val stateSnapshot = _uiState.value
        val uid = stateSnapshot.profile.uid
        if (uid.isBlank()) return

        _uiState.update {
            it.copy(
                voiceConnectionState = if (voiceRetryAttempt == 0) {
                    VoiceConnectionState.CONNECTING
                } else {
                    VoiceConnectionState.RECONNECTING
                },
                voiceErrorHint = null,
                localSpeaking = false
            )
        }
        refreshMembersUi()

        voiceConnectJob = activeRoomScope.launch {
            teardownVoiceResourcesInternal()
            if (roomSessionSeq != sessionSeq ||
                voiceSessionSeq != voiceSeq ||
                _uiState.value.lifecycleState != RoomLifecycleState.IN_ROOM
            ) {
                return@launch
            }

            val vScope = newChildScope(activeRoomScope)
            voiceScope = vScope

            val latestState = _uiState.value
            val profile = latestState.profile
            val engine = rtcEngine

            val dcSender = DataChannelSender(codec = codec) { bytes ->
                engine.sendDataChannelMessage(bytes)
            }
            dcSender.start(vScope)
            sender = dcSender

            val sync = RoomSyncEngine(
                myUid = profile.uid,
                sender = dcSender,
                codec = codec,
                selfPresenceProvider = {
                    val cur = _uiState.value
                    PresenceData(
                        name = cur.profile.nickname,
                        avatar = cur.profile.avatarId,
                        joinedAt = joinedAtMs,
                        liveStream = if (cur.isBroadcastingLive) profile.uid else null,
                        game = selfGamePresence
                    )
                },
                onChatMessageReceived = { item ->
                    if (roomSessionSeq != sessionSeq || voiceSessionSeq != voiceSeq) return@RoomSyncEngine
                    _uiState.update { cur ->
                        cur.copy(messages = mergeMessagesInOrder(cur.messages, listOf(item)))
                    }
                    pushDanmakuIfEligible(item)
                },
                onGamePacketReceived = { fromUid, ts, data ->
                    if (roomSessionSeq != sessionSeq || voiceSessionSeq != voiceSeq) return@RoomSyncEngine
                    handleIncomingGamePacket(fromUid, ts, data)
                },
                onGamePresenceRev = { hostUid, sid, rev ->
                    if (roomSessionSeq != sessionSeq || voiceSessionSeq != voiceSeq) return@RoomSyncEngine
                    val active = _uiState.value.activeSubRoom
                    if (active != null && active.sid == sid && active.hostUid == hostUid) {
                        emitToGameWeb(
                            "host_presence_rev",
                            buildJsonObject {
                                put("hostUid", hostUid)
                                put("rev", rev)
                            }
                        )
                    }
                }
            )
            syncEngine = sync
            observePeers(vScope, sync, sessionSeq, voiceSeq)

            val eventChannel = Channel<IncomingVoiceEvent>(Channel.UNLIMITED)
            incomingEventsChannel = eventChannel
            vScope.launch {
                for (event in eventChannel) {
                    if (roomSessionSeq != sessionSeq || voiceSessionSeq != voiceSeq) break
                    when (event) {
                        is IncomingVoiceEvent.DataChannelMessage -> {
                            sync.handleIncomingBytes(event.data)
                        }
                        is IncomingVoiceEvent.RemoteUserOffline -> {
                            handleRemoteUserOffline(sync, event.uid)
                        }
                    }
                }
            }

            val base64Token = if (config.isConfigured) {
                val tokenResult = edgeApiClient.fetchArtcToken(
                    channelId = roomCode,
                    userId = profile.uid
                )
                if (roomSessionSeq != sessionSeq ||
                    voiceSessionSeq != voiceSeq ||
                    _uiState.value.lifecycleState != RoomLifecycleState.IN_ROOM
                ) {
                    return@launch
                }
                tokenResult.getOrElse {
                    handleVoiceJoinFailure(roomCode, sessionSeq, voiceSeq, "语音连接失败，请检查网络后重试")
                    return@launch
                }
            } else {
                ""
            }

            // 在 fetchArtcToken 挂起返回后再现读最新 UI 状态，避免覆盖用户在拉 Token 期间的开关麦/闭耳/音量操作
            val joinState = _uiState.value
            val joinProfile = joinState.profile
            var joinedEngineToken = 0L
            val engineToken = engine.joinRoom(
                base64Token = base64Token,
                displayName = joinProfile.nickname,
                initialMicEnabled = joinState.micEnabled,
                initialVoiceVolume = joinProfile.voiceVolume,
                initialDeafened = joinState.deafened,
                listener = object : RtcVoiceListener {
                    override fun onJoinResult(success: Boolean, errorMessage: String?) {
                        vScope.launch {
                            if (roomSessionSeq != sessionSeq || voiceSessionSeq != voiceSeq) return@launch
                            if (success) {
                                voiceRetryAttempt = 0
                                voiceConnectedAtMs = android.os.SystemClock.elapsedRealtime()
                                _uiState.update {
                                    it.copy(
                                        voiceConnectionState = VoiceConnectionState.CONNECTED,
                                        voiceErrorHint = null
                                    )
                                }
                                val cur = _uiState.value
                                // 入会成功后统一重放当前最新麦/闭耳/音量状态，杜绝握手期间操作被旧快照覆盖
                                engine.setMicMuted(!cur.micEnabled)
                                engine.setPlayoutVolume(cur.profile.voiceVolume)
                                engine.setDeafened(cur.deafened)
                                applyVoiceIsolation()
                                val tokenForService = joinedEngineToken.takeIf { it != 0L } ?: activeVoiceEngineToken
                                VoiceKeepAliveService.start(
                                    context = app,
                                    roomCode = roomCode,
                                    micMuted = !cur.micEnabled,
                                    sessionToken = tokenForService
                                )
                                sync.start(vScope)
                                schedulePostConnectLiveReconcile(vScope, sessionSeq, voiceSeq)
                                refreshMembersUi()
                            } else {
                                handleVoiceJoinFailure(roomCode, sessionSeq, voiceSeq, errorMessage)
                            }
                        }
                    }

                    override fun onDataChannelMessage(uid: String, data: ByteArray) {
                        if (roomSessionSeq != sessionSeq || voiceSessionSeq != voiceSeq) return
                        eventChannel.trySend(IncomingVoiceEvent.DataChannelMessage(data.copyOf()))
                    }

                    override fun onRemoteUserOffline(uid: String) {
                        if (roomSessionSeq != sessionSeq || voiceSessionSeq != voiceSeq) return
                        eventChannel.trySend(IncomingVoiceEvent.RemoteUserOffline(uid))
                    }

                    override fun onSpeakingUsersChanged(speakingUids: Set<String>, localSpeaking: Boolean) {
                        vScope.launch {
                            if (roomSessionSeq != sessionSeq || voiceSessionSeq != voiceSeq) return@launch
                            val remotesChanged = sync.updateSpeakingStates(speakingUids)
                            val localChanged = _uiState.value.localSpeaking != localSpeaking
                            if (localChanged) {
                                _uiState.update { it.copy(localSpeaking = localSpeaking) }
                            }
                            // 仅在本地说话状态变化且远端未触发 peers 更新时刷新，避免 400ms 无变化/双次重建
                            if (localChanged && !remotesChanged) {
                                refreshMembersUi()
                            }
                        }
                    }

                    override fun onConnectionReconnecting() {
                        vScope.launch {
                            if (roomSessionSeq != sessionSeq || voiceSessionSeq != voiceSeq) return@launch
                            if (_uiState.value.voiceConnectionState == VoiceConnectionState.CONNECTED) {
                                _uiState.update { it.copy(voiceConnectionState = VoiceConnectionState.RECONNECTING) }
                            }
                        }
                    }

                    override fun onConnectionRecovered() {
                        vScope.launch {
                            if (roomSessionSeq != sessionSeq || voiceSessionSeq != voiceSeq) return@launch
                            if (_uiState.value.voiceConnectionState == VoiceConnectionState.RECONNECTING) {
                                watchingHostConfirmedInSession = false
                                voiceConnectedAtMs = android.os.SystemClock.elapsedRealtime()
                                _uiState.update {
                                    it.copy(
                                        voiceConnectionState = VoiceConnectionState.CONNECTED,
                                        voiceErrorHint = null
                                    )
                                }
                                ensureVoiceKeepAliveRunning()
                                schedulePostConnectLiveReconcile(vScope, sessionSeq, voiceSeq)
                            }
                        }
                    }

                    override fun onConnectionLost() {
                        activeRoomScope.launch {
                            if (roomSessionSeq != sessionSeq || voiceSessionSeq != voiceSeq) return@launch
                            teardownVoiceSessionToFailed(sessionSeq, voiceSeq, "语音连接已断开")
                        }
                    }
                }
            )
            joinedEngineToken = engineToken
            if (roomSessionSeq != sessionSeq ||
                voiceSessionSeq != voiceSeq ||
                _uiState.value.lifecycleState != RoomLifecycleState.IN_ROOM
            ) {
                runCatching { engine.leaveRoom(engineToken) }
                return@launch
            }
            activeVoiceEngineToken = engineToken
            refreshMembersUi()
        }
    }

    private fun schedulePostConnectLiveReconcile(scope: CoroutineScope, sessionSeq: Int, voiceSeq: Int) {
        reconcileGraceJob?.cancel()
        if (_uiState.value.watchingStream == null) return
        reconcileGraceJob = scope.launch {
            delay(PEER_RECONCILE_GRACE_MS)
            if (roomSessionSeq != sessionSeq || voiceSessionSeq != voiceSeq) return@launch
            reconcileWatchingHost(forceAfterGrace = true)
        }
    }

    private fun handleRemoteUserOffline(sync: RoomSyncEngine, uid: String) {
        val state = _uiState.value
        val watching = state.watchingStream
        val peerBeforeRemove = sync.peers.value[uid]
        val wasWatchedHost = watching != null &&
            watching != state.profile.uid &&
            (uid == watching || peerBeforeRemove?.liveStream == watching)
        sync.onRemoteUserOffline(uid)
        if (state.activeSubRoom != null) {
            emitToGameWeb("host_peer_offline", buildJsonObject { put("uid", uid) })
        }
        if (wasWatchedHost) {
            stopWatchingLive()
            _uiState.update { it.copy(toastMessage = "主播已结束直播") }
        }
    }

    private fun handleVoiceJoinFailure(
        roomCode: String,
        sessionSeq: Int,
        voiceSeq: Int,
        errorMessage: String? = null
    ) {
        val activeRoomScope = roomScope ?: return
        if (roomSessionSeq != sessionSeq || voiceSessionSeq != voiceSeq) return
        val hint = errorMessage?.takeIf { it.isNotBlank() } ?: "语音连接失败，请检查网络后重试"
        if (voiceRetryAttempt < VOICE_RETRY_DELAYS_MS.size) {
            val delayMs = VOICE_RETRY_DELAYS_MS[voiceRetryAttempt]
            voiceRetryAttempt++
            val nextRetryVoiceSeq = ++voiceSessionSeq
            _uiState.update {
                it.copy(
                    voiceConnectionState = VoiceConnectionState.RECONNECTING,
                    voiceErrorHint = null,
                    localSpeaking = false
                )
            }
            refreshMembersUi()
            voiceRetryJob?.cancel()
            voiceRetryJob = activeRoomScope.launch {
                teardownVoiceResourcesInternal()
                delay(delayMs)
                if (roomSessionSeq != sessionSeq ||
                    voiceSessionSeq != nextRetryVoiceSeq ||
                    _uiState.value.lifecycleState != RoomLifecycleState.IN_ROOM
                ) {
                    return@launch
                }
                startVoiceSession(roomCode, sessionSeq, resetRetryCount = false)
            }
        } else {
            teardownVoiceSessionToFailed(sessionSeq, voiceSeq, hint)
        }
    }

    private suspend fun teardownVoiceResourcesInternal() {
        reconcileGraceJob?.cancel()
        reconcileGraceJob = null
        incomingEventsChannel?.close()
        incomingEventsChannel = null

        val oldVoiceScope = voiceScope
        voiceScope = null
        val oldSync = syncEngine
        syncEngine = null
        val oldSender = sender
        sender = null
        val oldEngineToken = activeVoiceEngineToken
        activeVoiceEngineToken = 0L

        oldSync?.stop()
        oldSender?.stopAndJoin()
        oldVoiceScope?.cancel()
        if (oldEngineToken != 0L) {
            VoiceKeepAliveService.stop(app, oldEngineToken)
            runCatching { rtcEngine.leaveRoom(oldEngineToken) }
        }
    }

    private fun teardownVoiceSessionToFailed(
        sessionSeq: Int,
        voiceSeq: Int,
        errorHint: String = "语音连接已断开"
    ) {
        val activeRoomScope = roomScope ?: return
        if (roomSessionSeq != sessionSeq || voiceSessionSeq != voiceSeq) return
        voiceRetryJob?.cancel()
        voiceRetryJob = null
        voiceConnectJob?.cancel()
        voiceConnectJob = null
        voiceSessionSeq++
        selfGamePresence = null
        _uiState.update {
            it.copy(
                voiceConnectionState = VoiceConnectionState.FAILED,
                voiceErrorHint = errorHint,
                localSpeaking = false,
                activeGameTables = emptyList(),
                activeSubRoom = null,
                subRoomMembers = emptyList(),
                subRoomChatMessages = emptyList()
            )
        }
        refreshMembersUi()
        voiceConnectJob = activeRoomScope.launch {
            teardownVoiceResourcesInternal()
        }
    }

    fun leaveRoom() {
        if (_uiState.value.lifecycleState != RoomLifecycleState.IN_ROOM) return

        // 退房前先向同桌发 leave/close 通知并清理子房间状态
        val activeGame = _uiState.value.activeSubRoom
        if (activeGame != null) {
            sendGameLeaveOrClosePacket(activeGame)
            selfGamePresence = null
        }

        roomSessionSeq++
        voiceSessionSeq++
        liveAttemptSeq++
        uploadSeq++

        enterRoomJob?.cancel()
        enterRoomJob = null
        livePlayJob?.cancel()
        livePlayJob = null
        voiceConnectJob = null
        voiceRetryJob = null
        reconcileGraceJob = null
        uploadJob = null
        incomingEventsChannel?.close()
        incomingEventsChannel = null
        cancelAllDanmakuJobs()

        val oldRoomScope = roomScope
        roomScope = null
        voiceScope = null
        oldRoomScope?.cancel()

        val oldSync = syncEngine
        syncEngine = null
        val oldSender = sender
        sender = null
        val oldEngineToken = activeVoiceEngineToken
        activeVoiceEngineToken = 0L

        currentSurface = null
        val oldLive = livePlayer
        livePlayer = null
        oldLive?.setListener(null)
        oldLive?.setMuted(true)
        if (oldEngineToken != 0L) {
            VoiceKeepAliveService.stop(app, oldEngineToken)
        }

        _uiState.update {
            it.copy(
                lifecycleState = RoomLifecycleState.LEAVING,
                isLandscapeFullscreen = false,
                uploadingFile = false,
                uploadProgress = null,
                danmakuQueue = emptyList(),
                activeSubRoom = null,
                subRoomMembers = emptyList(),
                subRoomChatMessages = emptyList()
            )
        }

        // 在 L1 进程级 appCleanupScope 上执行底层离房（带会话令牌，绝不误杀超时后新建的房间）
        val cleanupDeferred = app.appCleanupScope.async {
            runCatching { oldSync?.stop() }
            runCatching { oldSender?.stopAndJoin() }
            if (oldEngineToken != 0L) {
                runCatching { rtcEngine.leaveRoom(oldEngineToken) }
            }
            runCatching { oldLive?.release() }
        }

        leaveRoomJob?.cancel()
        leaveRoomJob = viewModelScope.launch {
            withTimeoutOrNull(LEAVE_CLEANUP_TIMEOUT_MS) {
                cleanupDeferred.await()
            }

            _uiState.update {
                it.copy(
                    lifecycleState = RoomLifecycleState.IDLE,
                    currentRoomCode = null,
                    voiceConnectionState = VoiceConnectionState.CONNECTING,
                    voiceErrorHint = null,
                    localSpeaking = false,
                    isBroadcastingLive = false,
                    watchingStream = null,
                    watchingHostName = "",
                    livePlaybackError = false,
                    liveMuted = it.profile.liveVolume <= 0f,
                    isLandscapeFullscreen = false,
                    uploadingFile = false,
                    uploadProgress = null,
                    members = emptyList(),
                    messages = emptyList(),
                    danmakuQueue = emptyList(),
                    activeGameTables = emptyList(),
                    activeSubRoom = null,
                    subRoomMembers = emptyList(),
                    subRoomChatMessages = emptyList()
                )
            }
        }
    }

    fun toggleMic() {
        val state = _uiState.value
        if (state.lifecycleState != RoomLifecycleState.IN_ROOM) return
        val nextEnabled = !state.micEnabled
        _uiState.update { it.copy(micEnabled = nextEnabled) }
        rtcEngine.setMicMuted(!nextEnabled)
        val cur = _uiState.value
        if (cur.voiceConnectionState == VoiceConnectionState.CONNECTED) {
            cur.currentRoomCode?.let { room ->
                VoiceKeepAliveService.updateNotification(
                    app,
                    room,
                    micMuted = !nextEnabled,
                    sessionToken = activeVoiceEngineToken.takeIf { it != 0L }
                )
            }
        }
        refreshMembersUi()
    }

    fun toggleDeafen() {
        if (_uiState.value.lifecycleState != RoomLifecycleState.IN_ROOM) return
        val nextDeafened = !_uiState.value.deafened
        _uiState.update { it.copy(deafened = nextDeafened) }
        rtcEngine.setDeafened(nextDeafened)
    }

    fun toggleMyLiveBroadcast() {
        if (_uiState.value.lifecycleState != RoomLifecycleState.IN_ROOM) return
        val next = !_uiState.value.isBroadcastingLive
        _uiState.update {
            it.copy(isBroadcastingLive = next)
        }
        reconcileWatchingHost(forceAfterGrace = false)
        refreshMembersUi()
    }

    fun watchStreamer(member: VoiceMemberUi) {
        if (_uiState.value.lifecycleState != RoomLifecycleState.IN_ROOM) return
        val stream = member.liveStream ?: return
        watchingHostConfirmedInSession = true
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
        if (_uiState.value.lifecycleState != RoomLifecycleState.IN_ROOM) return
        val stream = _uiState.value.watchingStream ?: return
        _uiState.update { it.copy(livePlaybackError = false) }
        startLivePlayback(stream)
    }

    fun stopWatchingLive() {
        liveAttemptSeq++
        livePlayJob?.cancel()
        livePlayJob = null
        watchingHostConfirmedInSession = false
        reconcileGraceJob?.cancel()
        reconcileGraceJob = null
        cancelAllDanmakuJobs()
        livePlayer?.setListener(null)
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
        if (!fullscreen) {
            cancelAllDanmakuJobs()
        }
        _uiState.update {
            it.copy(
                isLandscapeFullscreen = fullscreen,
                danmakuQueue = emptyList()
            )
        }
    }

    fun toggleDanmaku() {
        val next = !_uiState.value.danmakuEnabled
        if (!next) {
            cancelAllDanmakuJobs()
        }
        _uiState.update {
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
        rtcEngine.setPlayoutVolume(clamped)
        voiceVolumePersistJob?.cancel()
        voiceVolumePersistJob = viewModelScope.launch {
            delay(PREF_PERSIST_DEBOUNCE_MS)
            val target = pendingVoiceVolume ?: return@launch
            prefs.updateVoiceVolume(target)
        }
    }

    fun sendTextMessage(rawText: String): Boolean {
        val state = _uiState.value
        if (state.lifecycleState != RoomLifecycleState.IN_ROOM || state.currentRoomCode == null) {
            return false
        }
        val trimmed = rawText.trim()
        if (trimmed.isEmpty()) return false
        if (!MessageValidator.isTextWithinLimit(trimmed)) {
            _uiState.update { it.copy(toastMessage = "消息过长，请精简后再发送") }
            return false
        }

        val activeSender = sender
        if (state.voiceConnectionState != VoiceConnectionState.CONNECTED || activeSender == null) {
            _uiState.update { it.copy(toastMessage = "当前语音未连接，暂无法发送") }
            return false
        }

        val profile = state.profile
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
        val queued = activeSender.enqueue(packet, SendPriority.HIGH)
        if (!queued) {
            _uiState.update {
                it.copy(
                    toastMessage = if (_uiState.value.voiceConnectionState != VoiceConnectionState.CONNECTED || sender == null) {
                        "当前语音未连接，暂无法发送"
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
        return true
    }

    fun resolveMediaUrl(rawUrl: String): String = ossUploader.resolveSignedGetUrl(rawUrl)

    fun cancelUpload() {
        uploadJob?.cancel()
    }

    fun sendFileFromUri(uri: Uri) {
        val state = _uiState.value
        val activeRoomScope = roomScope ?: return
        if (state.lifecycleState != RoomLifecycleState.IN_ROOM) return
        val roomCode = state.currentRoomCode ?: return
        if (!config.isConfigured) {
            _uiState.update { it.copy(toastMessage = "暂未启用图片与文件上传") }
            return
        }
        if (state.voiceConnectionState != VoiceConnectionState.CONNECTED || sender == null) {
            _uiState.update { it.copy(toastMessage = "当前语音未连接，暂无法发送") }
            return
        }
        if (uploadJob?.isActive == true) {
            _uiState.update { it.copy(toastMessage = "当前有文件正在上传，请稍候或先取消") }
            return
        }

        val sessionSeq = roomSessionSeq
        val currentUploadSeq = ++uploadSeq
        val job = activeRoomScope.launch(start = CoroutineStart.LAZY) {
            val selfJob = coroutineContext[Job]
            _uiState.update { it.copy(uploadingFile = true, uploadProgress = null) }
            try {
                val fileBody = withContext(Dispatchers.IO) {
                    val cr = app.contentResolver
                    val mime = cr.getType(uri)
                    val (fileName, fileSize) = queryFileMeta(cr, uri)
                    if (fileSize == 0L) {
                        throw IOException("无法发送空文件")
                    }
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
                            if (roomSessionSeq == sessionSeq && uploadSeq == currentUploadSeq) {
                                _uiState.update { cur ->
                                    if (cur.uploadingFile) cur.copy(uploadProgress = progress) else cur
                                }
                            }
                        }
                    ).getOrThrow()
                }
                if (roomSessionSeq != sessionSeq ||
                    uploadSeq != currentUploadSeq ||
                    _uiState.value.lifecycleState != RoomLifecycleState.IN_ROOM ||
                    _uiState.value.currentRoomCode != roomCode
                ) {
                    return@launch
                }
                broadcastFileMessage(fileBody)
            } catch (_: CancellationException) {
                if (roomSessionSeq == sessionSeq && _uiState.value.lifecycleState == RoomLifecycleState.IN_ROOM) {
                    _uiState.update { it.copy(toastMessage = "已取消上传") }
                }
            } catch (err: Throwable) {
                if (roomSessionSeq == sessionSeq && _uiState.value.lifecycleState == RoomLifecycleState.IN_ROOM) {
                    val safeMsg = when {
                        err is IllegalStateException && err.message == "暂未启用文件上传功能" -> err.message!!
                        err is IOException && err.message == "无法发送空文件" -> err.message!!
                        err is SecurityException ||
                            err is java.io.FileNotFoundException ||
                            (err is IOException && err.message in setOf("无法读取所选文件", "无法打开文件", "读取文件流失败")) ->
                            "无法读取所选文件"
                        else -> "上传失败，请检查网络后重试"
                    }
                    _uiState.update { it.copy(toastMessage = safeMsg) }
                }
            } finally {
                if (roomSessionSeq == sessionSeq && uploadJob === selfJob) {
                    uploadSeq++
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

    private fun broadcastFileMessage(fileBody: FileBody): Boolean {
        val state = _uiState.value
        val activeSender = sender
        if (state.lifecycleState != RoomLifecycleState.IN_ROOM ||
            state.voiceConnectionState != VoiceConnectionState.CONNECTED ||
            activeSender == null
        ) {
            _uiState.update { it.copy(toastMessage = "当前语音未连接，暂无法发送") }
            return false
        }

        val profile = state.profile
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
        val queued = activeSender.enqueue(packet, SendPriority.HIGH)
        if (!queued) {
            _uiState.update {
                it.copy(
                    toastMessage = if (_uiState.value.voiceConnectionState != VoiceConnectionState.CONNECTED || sender == null) {
                        "当前语音未连接，暂无法发送"
                    } else {
                        "文件信息过长，未能发送到房间"
                    }
                )
            }
            return false
        }
        _uiState.update { cur ->
            cur.copy(messages = mergeMessagesInOrder(cur.messages, listOf(item)))
        }
        return true
    }

    private fun startLivePlayback(streamName: String) {
        val activeRoomScope = roomScope ?: return
        if (!config.isConfigured) {
            _uiState.update { it.copy(toastMessage = "暂未启用直播观看功能") }
            return
        }
        val sessionSeq = roomSessionSeq
        val attemptSeq = ++liveAttemptSeq
        livePlayJob?.cancel()
        val player = livePlayer ?: AliRtsLivePlayer(app).also {
            livePlayer = it
            it.attachSurface(currentSurface)
        }
        player.setListener(null)
        player.stop()
        player.setListener(object : LiveStreamListener {
            override fun onPlaybackStarted() {
                activeRoomScope.launch {
                    if (roomSessionSeq != sessionSeq || liveAttemptSeq != attemptSeq) return@launch
                    if (_uiState.value.watchingStream == streamName) {
                        _uiState.update { it.copy(livePlaybackError = false) }
                    }
                }
            }

            override fun onPlaybackError() {
                activeRoomScope.launch {
                    if (roomSessionSeq != sessionSeq || liveAttemptSeq != attemptSeq) return@launch
                    if (_uiState.value.watchingStream == streamName) {
                        _uiState.update { it.copy(livePlaybackError = true) }
                    }
                }
            }
        })
        livePlayJob = activeRoomScope.launch {
            val playUrl = edgeApiClient.fetchLivePlayUrl(streamName).getOrElse {
                if (roomSessionSeq == sessionSeq &&
                    liveAttemptSeq == attemptSeq &&
                    _uiState.value.watchingStream == streamName
                ) {
                    _uiState.update { it.copy(livePlaybackError = true) }
                }
                return@launch
            }
            if (roomSessionSeq != sessionSeq ||
                liveAttemptSeq != attemptSeq ||
                _uiState.value.watchingStream != streamName
            ) {
                return@launch
            }
            player.start(
                url = playUrl,
                volume = _uiState.value.profile.liveVolume,
                muted = _uiState.value.liveMuted
            )
        }
    }

    private fun observePeers(scope: CoroutineScope, sync: RoomSyncEngine, sessionSeq: Int, voiceSeq: Int) {
        scope.launch {
            sync.peers.collect {
                if (roomSessionSeq != sessionSeq || voiceSessionSeq != voiceSeq) return@collect
                reconcileWatchingHost(forceAfterGrace = false)
                refreshMembersUi()
            }
        }
    }

    private fun reconcileWatchingHost(forceAfterGrace: Boolean) {
        val state = _uiState.value
        val watching = state.watchingStream ?: return
        if (watching == state.profile.uid) {
            if (!state.isBroadcastingLive) {
                stopWatchingLive()
            }
            return
        }
        // 语音重连/连接中期间 peers 可能为空，绝不误关正在观看的直播
        if (state.voiceConnectionState != VoiceConnectionState.CONNECTED) {
            return
        }
        val peers = syncEngine?.peers?.value ?: return
        val host = peers.values.firstOrNull { it.liveStream == watching }
        if (host != null) {
            watchingHostConfirmedInSession = true
            if (host.name != state.watchingHostName) {
                _uiState.update { it.copy(watchingHostName = host.name) }
            }
            return
        }

        // 若该主播明确出现在 peers 中但已关播（liveStream == null），立即停止观看
        val hostPresentButStopped = peers[watching]?.let { it.liveStream == null } == true
        val graceElapsed = forceAfterGrace ||
            (voiceConnectedAtMs > 0L && android.os.SystemClock.elapsedRealtime() - voiceConnectedAtMs >= PEER_RECONCILE_GRACE_MS)
        if (hostPresentButStopped || watchingHostConfirmedInSession || graceElapsed) {
            stopWatchingLive()
            _uiState.update { it.copy(toastMessage = "主播已结束直播") }
        }
    }

    // ---- 小游戏子房间管理（支持单房多桌并行、语音与聊天独立隔离）----

    fun createGameSubRoom(entry: GameManifestEntry) {
        val state = _uiState.value
        if (state.lifecycleState != RoomLifecycleState.IN_ROOM) return
        val uid = state.profile.uid
        if (uid.isBlank()) return

        if (state.activeSubRoom != null) {
            leaveGameSubRoom()
        }
        if (state.watchingStream != null) {
            stopWatchingLive()
        }

        val sid = "g_${UUID.randomUUID().toString().replace("-", "").take(6)}"
        val subRoom = ActiveSubRoomUi(
            sid = sid,
            gid = entry.id,
            gameName = entry.name,
            entryPath = entry.entry,
            hostUid = uid,
            role = GameRoles.HOST,
            phase = GamePhases.LOBBY,
            sfxMuted = false
        )
        selfGamePresence = PresenceGameData(
            sid = sid,
            gid = entry.id,
            role = GameRoles.HOST,
            phase = GamePhases.LOBBY,
            rev = 1
        )
        _uiState.update {
            it.copy(
                activeSubRoom = subRoom,
                subRoomChatMessages = emptyList()
            )
        }
        refreshMembersUi()
    }

    fun joinGameSubRoom(table: ActiveGameTableUi) {
        val state = _uiState.value
        if (state.lifecycleState != RoomLifecycleState.IN_ROOM) return
        val entry = state.gameCatalog.firstOrNull { it.id == table.gid }
        if (entry == null) {
            _uiState.update { it.copy(toastMessage = "当前版本暂不支持该小游戏") }
            return
        }
        if (state.activeSubRoom?.sid == table.sid) return
        if (state.activeSubRoom != null) {
            leaveGameSubRoom()
        }
        if (state.watchingStream != null) {
            stopWatchingLive()
        }

        val initialRole = if (table.canJoinAsPlayer) GameRoles.PLAYER else GameRoles.SPEC
        val subRoom = ActiveSubRoomUi(
            sid = table.sid,
            gid = entry.id,
            gameName = entry.name,
            entryPath = entry.entry,
            hostUid = table.hostUid,
            role = initialRole,
            phase = table.phase,
            sfxMuted = false
        )
        selfGamePresence = PresenceGameData(
            sid = table.sid,
            gid = entry.id,
            role = initialRole,
            phase = table.phase,
            rev = null
        )
        _uiState.update {
            it.copy(
                activeSubRoom = subRoom,
                subRoomChatMessages = emptyList()
            )
        }
        refreshMembersUi()
    }

    fun leaveGameSubRoom() {
        val active = _uiState.value.activeSubRoom ?: return
        sendGameLeaveOrClosePacket(active)
        selfGamePresence = null
        _uiState.update {
            it.copy(
                activeSubRoom = null,
                subRoomMembers = emptyList(),
                subRoomChatMessages = emptyList()
            )
        }
        refreshMembersUi()
    }

    fun toggleGameSfxMuted() {
        val active = _uiState.value.activeSubRoom ?: return
        val nextMuted = !active.sfxMuted
        _uiState.update { it.copy(activeSubRoom = active.copy(sfxMuted = nextMuted)) }
        emitToGameWeb("host_sfx_muted", buildJsonObject { put("muted", nextMuted) })
    }

    fun sendSubRoomChat(rawText: String): Boolean {
        val state = _uiState.value
        val active = state.activeSubRoom ?: return false
        val trimmed = rawText.trim()
        if (!MessageValidator.isGameChatWithinLimit(trimmed)) return false
        val uid = state.profile.uid
        if (uid.isBlank()) return false

        val now = System.currentTimeMillis()
        val msgId = "gc_${UUID.randomUUID().toString().replace("-", "").take(10)}"
        val payload = GameChatPayload(
            id = msgId,
            name = state.profile.nickname,
            avatar = state.profile.avatarId,
            text = trimmed
        )
        val gameData = GameData(
            sid = active.sid,
            gid = active.gid,
            t = GameSubTypes.CHAT,
            p = codec.json.toJsonObject(payload)
        )
        val packet = DcPacket(
            v = RoomSyncEngine.PROTOCOL_VERSION,
            k = PacketKinds.GAME,
            uid = uid,
            ts = now,
            d = codec.json.toJsonObject(gameData)
        )
        val ok = sender?.enqueue(packet, SendPriority.HIGH) ?: false
        if (!ok) {
            _uiState.update { it.copy(toastMessage = "消息过长，发送失败") }
            return false
        }
        appendSubRoomChatItem(
            GameChatItem(
                id = msgId,
                uid = uid,
                ts = now,
                name = payload.name,
                avatar = payload.avatar,
                text = payload.text
            )
        )
        return true
    }

    fun handleGameWebMessage(rawJson: String) {
        val state = _uiState.value
        val active = state.activeSubRoom ?: return
        val root = runCatching { codec.json.parseToJsonElement(rawJson).jsonObject }.getOrNull() ?: return
        val type = (root["type"] as? JsonPrimitive)?.content ?: return
        val payload = root["payload"] as? JsonObject

        when (type) {
            "game_ready" -> {
                val initPayload = buildJsonObject {
                    put("sid", active.sid)
                    put("gid", active.gid)
                    put("hostUid", active.hostUid)
                    put("myUid", state.profile.uid)
                    put("myName", state.profile.nickname)
                    put("myAvatar", state.profile.avatarId)
                    put("initialRole", active.role)
                    put("sfxMuted", active.sfxMuted)
                    put("avatarBaseUrl", "https://games.gua.local/avatars")
                    put("members", buildMembersJsonArray(state))
                }
                emitToGameWeb("host_init", initPayload)
            }
            "game_send" -> {
                if (payload == null) return
                val t = (payload["t"] as? JsonPrimitive)?.content?.takeIf { it.isNotBlank() } ?: return
                val to = (payload["to"] as? JsonPrimitive)?.takeIf { it.isString }?.content?.takeIf { it.isNotBlank() }
                val rev = (payload["rev"] as? JsonPrimitive)?.content?.toIntOrNull()
                val aid = (payload["aid"] as? JsonPrimitive)?.takeIf { it.isString }?.content?.takeIf { it.isNotBlank() }
                val innerP = payload["p"] as? JsonObject

                // 单端防洪软限频（15 包/秒，避免异常小游戏挤占语音心跳）
                val now = android.os.SystemClock.elapsedRealtime()
                if (now - lastGameSendWindowStartMs >= 1_000L) {
                    lastGameSendWindowStartMs = now
                    gameSendCountInWindow = 0
                }
                if (gameSendCountInWindow >= 15) {
                    emitToGameWeb(
                        "host_send_error",
                        buildJsonObject {
                            put("code", "RATE_LIMITED")
                            if (aid != null) put("aid", aid)
                        }
                    )
                    return
                }
                gameSendCountInWindow++

                val gameData = GameData(
                    sid = active.sid,
                    gid = active.gid,
                    t = t,
                    to = to,
                    rev = rev,
                    aid = aid,
                    p = innerP
                )
                val packet = DcPacket(
                    v = RoomSyncEngine.PROTOCOL_VERSION,
                    k = PacketKinds.GAME,
                    uid = state.profile.uid,
                    ts = System.currentTimeMillis(),
                    d = codec.json.toJsonObject(gameData)
                )
                val enqueued = sender?.enqueue(packet, SendPriority.HIGH) ?: false
                if (!enqueued) {
                    emitToGameWeb(
                        "host_send_error",
                        buildJsonObject {
                            put("code", "PACKET_TOO_LARGE")
                            if (aid != null) put("aid", aid)
                        }
                    )
                }
            }
            "game_meta" -> {
                if (payload == null) return
                val role = (payload["role"] as? JsonPrimitive)?.content ?: active.role
                val phase = (payload["phase"] as? JsonPrimitive)?.content ?: active.phase
                val rev = (payload["rev"] as? JsonPrimitive)?.content?.toIntOrNull()
                selfGamePresence = PresenceGameData(
                    sid = active.sid,
                    gid = active.gid,
                    role = role,
                    phase = phase,
                    rev = rev
                )
                if (active.role != role || active.phase != phase) {
                    _uiState.update { it.copy(activeSubRoom = active.copy(role = role, phase = phase)) }
                }
            }
            "game_leave_request" -> {
                leaveGameSubRoom()
            }
        }
    }

    private fun handleIncomingGamePacket(fromUid: String, ts: Long, data: GameData) {
        val active = _uiState.value.activeSubRoom ?: return
        if (data.sid != active.sid) return
        val myUid = _uiState.value.profile.uid
        if (data.to != null && data.to != myUid) return

        if (data.t == GameSubTypes.CHAT) {
            val chatPayload = data.p?.let {
                runCatching { codec.json.fromJsonObject<GameChatPayload>(it) }.getOrNull()
            } ?: return
            if (chatPayload.id.isBlank() || chatPayload.text.isBlank()) return
            appendSubRoomChatItem(
                GameChatItem(
                    id = chatPayload.id,
                    uid = fromUid,
                    ts = ts,
                    name = chatPayload.name.ifBlank { "好友" },
                    avatar = chatPayload.avatar.coerceIn(0, AvatarSpec.MAX_AVATAR_ID),
                    text = chatPayload.text
                )
            )
            return
        }

        emitToGameWeb(
            "host_packet",
            buildJsonObject {
                put("fromUid", fromUid)
                put("ts", ts)
                put("d", codec.json.toJsonObject(data))
            }
        )
    }

    private fun appendSubRoomChatItem(item: GameChatItem) {
        _uiState.update { cur ->
            if (cur.subRoomChatMessages.any { it.id == item.id }) {
                cur
            } else {
                cur.copy(subRoomChatMessages = (cur.subRoomChatMessages + item).takeLast(50))
            }
        }
    }

    private fun sendGameLeaveOrClosePacket(active: ActiveSubRoomUi) {
        val uid = _uiState.value.profile.uid
        if (uid.isBlank()) return
        val isHost = active.role == GameRoles.HOST || active.hostUid == uid
        val data = GameData(
            sid = active.sid,
            gid = active.gid,
            t = if (isHost) GameSubTypes.CLOSE else GameSubTypes.LEAVE,
            to = if (isHost) null else active.hostUid
        )
        val packet = DcPacket(
            v = RoomSyncEngine.PROTOCOL_VERSION,
            k = PacketKinds.GAME,
            uid = uid,
            ts = System.currentTimeMillis(),
            d = codec.json.toJsonObject(data)
        )
        sender?.enqueue(packet, SendPriority.HIGH)
    }

    private fun emitToGameWeb(type: String, payload: JsonObject) {
        val envelope = buildJsonObject {
            put("type", type)
            put("payload", payload)
        }
        _gameWebOutbound.tryEmit(envelope.toString())
    }

    private fun buildMembersJsonArray(state: GuaUiState) = buildJsonArray {
        val selfMember = state.members.firstOrNull { it.isSelf }
        if (selfMember != null) {
            add(
                buildJsonObject {
                    put("uid", selfMember.uid)
                    put("name", selfMember.name)
                    put("avatar", selfMember.avatarId)
                    put("speaking", selfMember.isSpeaking && !selfMember.isMuted)
                }
            )
        }
        for (peer in syncEngine?.peers?.value?.values.orEmpty()) {
            add(
                buildJsonObject {
                    put("uid", peer.uid)
                    put("name", peer.name)
                    put("avatar", peer.avatar)
                    put("speaking", peer.speaking)
                }
            )
        }
    }

    private fun applyVoiceIsolation() {
        val activeSid = _uiState.value.activeSubRoom?.sid
        val peers = syncEngine?.peers?.value?.values.orEmpty()
        val policy = GameCatalog.computeVoiceIsolation(activeSid, peers)
        rtcEngine.setVoiceIsolation(policy.allowedUids, policy.mutedUids)
    }

    private fun refreshMembersUi() {
        val state = _uiState.value
        if (state.lifecycleState != RoomLifecycleState.IN_ROOM || state.currentRoomCode == null) return
        val activeSid = state.activeSubRoom?.sid
        val peerValues = syncEngine?.peers?.value?.values.orEmpty()

        val self = VoiceMemberUi(
            uid = state.profile.uid,
            name = state.profile.nickname,
            avatarId = state.profile.avatarId,
            isSelf = true,
            isSpeaking = state.localSpeaking,
            isMuted = !state.micEnabled,
            liveStream = if (state.isBroadcastingLive) state.profile.uid else null,
            inGame = activeSid != null
        )
        val sortedPeers = peerValues.sortedWith(compareBy({ it.joinedAt }, { it.uid }))
        val remotes = sortedPeers.map { peer ->
            VoiceMemberUi(
                uid = peer.uid,
                name = peer.name,
                avatarId = peer.avatar,
                isSelf = false,
                isSpeaking = peer.speaking,
                isMuted = false,
                liveStream = peer.liveStream,
                inGame = peer.game != null
            )
        }
        val activeTables = GameCatalog.aggregateActiveTables(
            selfUid = state.profile.uid,
            selfName = state.profile.nickname,
            selfAvatar = state.profile.avatarId,
            selfGame = selfGamePresence,
            peers = peerValues,
            catalog = state.gameCatalog
        )
        val subRoomMembers = if (activeSid != null) {
            val peerSameTable = sortedPeers
                .filter { it.game?.sid == activeSid }
                .map { peer ->
                    VoiceMemberUi(
                        uid = peer.uid,
                        name = peer.name,
                        avatarId = peer.avatar,
                        isSelf = false,
                        isSpeaking = peer.speaking,
                        isMuted = false,
                        liveStream = null,
                        inGame = true
                    )
                }
            listOf(self) + peerSameTable
        } else {
            emptyList()
        }

        _uiState.update {
            it.copy(
                members = listOf(self) + remotes,
                activeGameTables = activeTables,
                subRoomMembers = subRoomMembers
            )
        }
        applyVoiceIsolation()

        if (activeSid != null) {
            val updatedState = _uiState.value
            emitToGameWeb(
                "host_members",
                buildJsonObject {
                    put("members", buildMembersJsonArray(updatedState))
                    put(
                        "subRoomUids",
                        buildJsonArray {
                            subRoomMembers.forEach { add(JsonPrimitive(it.uid)) }
                        }
                    )
                }
            )
        }
    }

    private fun pushDanmakuIfEligible(item: ChatItem) {
        val activeRoomScope = roomScope ?: return
        val snapshot = _uiState.value
        if (!snapshot.isLandscapeFullscreen || !snapshot.danmakuEnabled) return
        if (!MessageValidator.isDanmakuEligible(item)) return
        _uiState.update { cur ->
            val updated = (cur.danmakuQueue + item).takeLast(12)
            cur.copy(danmakuQueue = updated)
        }
        val sessionSeq = roomSessionSeq
        val job = activeRoomScope.launch {
            delay(7_000L)
            if (roomSessionSeq != sessionSeq) return@launch
            _uiState.update { cur ->
                cur.copy(danmakuQueue = cur.danmakuQueue.filterNot { it.id == item.id })
            }
        }
        danmakuJobs += job
        job.invokeOnCompletion { danmakuJobs.remove(job) }
    }

    private fun cancelAllDanmakuJobs() {
        for (job in danmakuJobs.toList()) {
            job.cancel()
        }
        danmakuJobs.clear()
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
        VoiceKeepAliveService.unregisterCallbacks(this)
        roomSessionSeq++
        voiceSessionSeq++
        liveAttemptSeq++
        uploadSeq++

        enterRoomJob?.cancel()
        leaveRoomJob?.cancel()
        livePlayJob?.cancel()
        livePlayJob = null
        incomingEventsChannel?.close()
        incomingEventsChannel = null
        cancelAllDanmakuJobs()

        val oldRoomScope = roomScope
        roomScope = null
        voiceScope = null
        oldRoomScope?.cancel()

        val oldSync = syncEngine
        syncEngine = null
        val oldSender = sender
        sender = null
        val oldLive = livePlayer
        livePlayer = null
        currentSurface = null
        val oldEngineToken = activeVoiceEngineToken
        activeVoiceEngineToken = 0L

        oldLive?.setListener(null)
        oldLive?.setMuted(true)
        if (oldEngineToken != 0L) {
            VoiceKeepAliveService.stop(app, oldEngineToken)
        }

        // L1 进程级清理：仅离房当前会话 token，绝不误杀新房也不 destroy() 全局 ARTC 单例
        app.appCleanupScope.launch {
            runCatching { oldSync?.stop() }
            runCatching { oldSender?.stopAndJoin() }
            if (oldEngineToken != 0L) {
                runCatching { rtcEngine.leaveRoom(oldEngineToken) }
            }
            runCatching { oldLive?.release() }
        }
        super.onCleared()
    }

    private companion object {
        val VOICE_RETRY_DELAYS_MS = longArrayOf(1_000L, 2_000L, 4_000L)
        const val PREF_PERSIST_DEBOUNCE_MS = 300L
        const val DEFAULT_UNMUTE_LIVE_VOLUME = 0.05f
        const val LEAVE_CLEANUP_TIMEOUT_MS = 4_000L
        const val PEER_RECONCILE_GRACE_MS = 5_000L
    }
}
