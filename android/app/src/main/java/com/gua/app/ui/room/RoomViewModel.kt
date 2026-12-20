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
import com.gua.app.live.LiveStreamPlayer
import com.gua.app.rtc.AliRtcVoiceEngine
import com.gua.app.rtc.NoOpRtcVoiceEngine
import com.gua.app.rtc.RtcVoiceEngine
import com.gua.app.rtc.RtcVoiceListener
import com.gua.app.service.VoiceKeepAliveService
import com.gua.app.ui.components.VoiceMemberUi
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.util.UUID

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
    val micEnabled: Boolean = true,
    val deafened: Boolean = false,
    val localSpeaking: Boolean = false,
    val isBroadcastingLive: Boolean = false,
    val watchingStream: String? = null,
    val watchingHostName: String = "",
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

class RoomViewModel(application: Application) : AndroidViewModel(application) {

    private val app = application as GuaApplication
    private val config = app.cloudConfig
    private val prefs = app.userPrefs
    private val messageDao = app.database.messageDao()
    private val ossUploader = app.ossUploader
    private val codec = JsonPacketCodec()

    private val _uiState = MutableStateFlow(GuaUiState())
    val uiState: StateFlow<GuaUiState> = _uiState.asStateFlow()

    private var rtcEngine: RtcVoiceEngine? = null
    private var livePlayer: LiveStreamPlayer? = null
    private var sender: DataChannelSender? = null
    private var syncEngine: RoomSyncEngine? = null

    private var messagesJob: Job? = null
    private var peersJob: Job? = null
    private var uploadJob: Job? = null
    private var joinedAtMs: Long = 0L
    private var currentSurface: Surface? = null
    private var lastNonZeroLiveVolume: Float = 0.65f
    @Volatile private var roomSessionSeq: Int = 0

    init {
        viewModelScope.launch {
            prefs.ensureUid()
            prefs.profileFlow.collect { profile ->
                if (profile.liveVolume > 0f) {
                    lastNonZeroLiveVolume = profile.liveVolume
                }
                _uiState.update { it.copy(profile = profile) }
                refreshMembersUi()
            }
        }
        VoiceKeepAliveService.onToggleMicAction = { toggleMic() }
        VoiceKeepAliveService.onLeaveRoomAction = { leaveRoom() }
    }

    fun updateNickname(name: String) {
        viewModelScope.launch { prefs.updateNickname(name) }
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
        val cleanRoom = roomCode.trim()
        if (cleanRoom.isEmpty()) return

        if (_uiState.value.currentRoomCode != null || rtcEngine != null || syncEngine != null) {
            leaveRoom()
        }
        val sessionSeq = ++roomSessionSeq

        viewModelScope.launch {
            val uid = prefs.ensureUid()
            if (roomSessionSeq != sessionSeq) return@launch
            val profile = _uiState.value.profile.copy(uid = uid)
            joinedAtMs = System.currentTimeMillis()

            val engine = if (config.isArtcConfigured) {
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
                    messageDao.queryRecent(cleanRoom, sinceTs, limit).map { it.toChatItem() }
                },
                getLatestLocalTs = { messageDao.getLatestTimestamp(cleanRoom) },
                onChatMessageReceived = { item ->
                    if (roomSessionSeq != sessionSeq) return@RoomSyncEngine
                    messageDao.insert(LocalMessageEntity.fromChatItem(cleanRoom, item))
                    pushDanmakuIfEligible(item)
                },
                onSyncedMessagesReceived = { items ->
                    if (roomSessionSeq != sessionSeq) return@RoomSyncEngine
                    messageDao.insertAll(items.map { LocalMessageEntity.fromChatItem(cleanRoom, it) })
                }
            )
            syncEngine = sync

            _uiState.update {
                it.copy(
                    profile = profile,
                    currentRoomCode = cleanRoom,
                    micEnabled = profile.joinMicEnabled,
                    deafened = false,
                    localSpeaking = false,
                    isBroadcastingLive = false,
                    watchingStream = null,
                    watchingHostName = "",
                    isLandscapeFullscreen = false,
                    danmakuQueue = emptyList()
                )
            }

            observeRoomMessages(cleanRoom)
            observePeers(sync)

            val base64Token = if (config.isArtcConfigured) {
                AliyunSigner.createArtcBase64Token(
                    appId = config.artcAppId,
                    appKey = config.artcAppKey,
                    channelId = cleanRoom,
                    userId = uid
                )
            } else {
                ""
            }

            engine.joinRoom(
                base64Token = base64Token,
                displayName = profile.nickname,
                initialMicEnabled = profile.joinMicEnabled,
                initialVoiceVolume = profile.voiceVolume,
                listener = object : RtcVoiceListener {
                    override fun onJoinResult(success: Boolean, errorMessage: String?) {
                        if (roomSessionSeq != sessionSeq) return
                        if (success) {
                            VoiceKeepAliveService.startOrUpdate(
                                context = app,
                                roomCode = cleanRoom,
                                micMuted = !_uiState.value.micEnabled
                            )
                            sync.start(viewModelScope)
                        } else {
                            VoiceKeepAliveService.stop(app)
                            if (errorMessage != null) {
                                _uiState.update { it.copy(toastMessage = errorMessage) }
                            }
                        }
                    }

                    override fun onDataChannelMessage(uid: String, data: ByteArray) {
                        if (roomSessionSeq != sessionSeq) return
                        viewModelScope.launch {
                            if (roomSessionSeq != sessionSeq) return@launch
                            sync.handleIncomingBytes(data)
                        }
                    }

                    override fun onRemoteUserOffline(uid: String) {
                        if (roomSessionSeq != sessionSeq) return
                        sync.onRemoteUserOffline(uid)
                    }

                    override fun onSpeakingUsersChanged(speakingUids: Set<String>, localSpeaking: Boolean) {
                        if (roomSessionSeq != sessionSeq) return
                        sync.updateSpeakingStates(speakingUids)
                        _uiState.update { it.copy(localSpeaking = localSpeaking) }
                        refreshMembersUi()
                    }
                }
            )
            refreshMembersUi()
        }
    }

    fun leaveRoom() {
        roomSessionSeq++
        stopWatchingLive()
        syncEngine?.stop()
        syncEngine = null
        sender?.stop()
        sender = null
        rtcEngine?.release()
        rtcEngine = null
        livePlayer?.release()
        livePlayer = null
        messagesJob?.cancel()
        peersJob?.cancel()
        uploadJob?.cancel()
        uploadJob = null
        VoiceKeepAliveService.stop(app)

        _uiState.update {
            it.copy(
                currentRoomCode = null,
                isBroadcastingLive = false,
                watchingStream = null,
                watchingHostName = "",
                isLandscapeFullscreen = false,
                uploadingFile = false,
                uploadProgress = null,
                members = emptyList(),
                messages = emptyList(),
                danmakuQueue = emptyList()
            )
        }
    }

    fun toggleMic() {
        val nextEnabled = !_uiState.value.micEnabled
        _uiState.update { it.copy(micEnabled = nextEnabled) }
        rtcEngine?.setMicMuted(!nextEnabled)
        _uiState.value.currentRoomCode?.let { room ->
            VoiceKeepAliveService.startOrUpdate(app, room, micMuted = !nextEnabled)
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
                watchingHostName = member.name
            )
        }
        startLivePlayback(stream)
    }

    fun stopWatchingLive() {
        livePlayer?.stop()
        _uiState.update {
            it.copy(
                watchingStream = null,
                watchingHostName = "",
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
        if (clamped > 0f) {
            lastNonZeroLiveVolume = clamped
        }
        _uiState.update {
            it.copy(
                profile = it.profile.copy(liveVolume = clamped),
                liveMuted = clamped == 0f
            )
        }
        livePlayer?.setVolume(clamped)
        livePlayer?.setMuted(clamped == 0f)
        viewModelScope.launch { prefs.updateLiveVolume(clamped) }
    }

    fun toggleLiveMute() {
        val cur = _uiState.value
        val nextMuted = !cur.liveMuted
        if (!nextMuted && cur.profile.liveVolume <= 0f) {
            val restored = lastNonZeroLiveVolume.coerceIn(0.05f, 1f)
            _uiState.update {
                it.copy(
                    profile = it.profile.copy(liveVolume = restored),
                    liveMuted = false
                )
            }
            livePlayer?.setVolume(restored)
            livePlayer?.setMuted(false)
            viewModelScope.launch { prefs.updateLiveVolume(restored) }
            return
        }
        _uiState.update { it.copy(liveMuted = nextMuted) }
        livePlayer?.setMuted(nextMuted)
    }

    fun setVoiceVolume(volume: Int) {
        val clamped = volume.coerceIn(0, 200)
        _uiState.update { it.copy(profile = it.profile.copy(voiceVolume = clamped)) }
        rtcEngine?.setPlayoutVolume(clamped)
        viewModelScope.launch { prefs.updateVoiceVolume(clamped) }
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
            _uiState.update { it.copy(toastMessage = "消息过长，请精简后再发送") }
            return false
        }

        viewModelScope.launch {
            messageDao.insert(LocalMessageEntity.fromChatItem(roomCode, item))
            pushDanmakuIfEligible(item)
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
        uploadJob = viewModelScope.launch {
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
                _uiState.update { it.copy(uploadingFile = false, uploadProgress = null) }
                uploadJob = null
            }
        }
    }

    private fun fitFileBodyToPacketLimit(
        fileBody: FileBody,
        id: String,
        profile: UserProfile,
        ts: Long
    ): FileBody {
        fun encodedSize(body: FileBody): Int {
            val chatData = ChatData(
                id = id,
                name = profile.nickname,
                avatar = profile.avatarId,
                type = ChatTypes.FILE,
                body = codec.json.toJsonObject(body)
            )
            val packet = DcPacket(
                v = 1,
                k = PacketKinds.CHAT,
                uid = profile.uid,
                ts = ts,
                d = codec.json.toJsonObject(chatData)
            )
            return codec.encode(packet).size
        }
        if (encodedSize(fileBody) <= MessageValidator.MAX_PACKET_BYTES) return fileBody

        val dotIdx = fileBody.fileName.lastIndexOf('.')
        val ext = if (dotIdx > 0 && fileBody.fileName.length - dotIdx <= 12) {
            fileBody.fileName.substring(dotIdx)
        } else {
            ""
        }
        val baseSize = encodedSize(fileBody.copy(fileName = ext))
        val avail = (MessageValidator.MAX_PACKET_BYTES - baseSize - 3).coerceAtLeast(0)
        val stem = if (dotIdx > 0 && ext.isNotEmpty()) fileBody.fileName.substring(0, dotIdx) else fileBody.fileName
        val shortened = if (avail > 0) {
            MessageValidator.trimToUtf8Limit(stem, avail) + ext
        } else {
            MessageValidator.trimToUtf8Limit(fileBody.fileName, 48)
        }
        return fileBody.copy(fileName = shortened.ifBlank { "file" })
    }

    private suspend fun broadcastFileMessage(roomCode: String, fileBody: FileBody) {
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
        messageDao.insert(LocalMessageEntity.fromChatItem(roomCode, item))
    }

    private fun startLivePlayback(streamName: String) {
        if (!config.isLiveConfigured) {
            _uiState.update { it.copy(toastMessage = "暂未启用直播观看功能") }
            return
        }
        val player = livePlayer ?: AliRtsLivePlayer(app).also {
            livePlayer = it
            it.attachSurface(currentSurface)
        }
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

    private fun observeRoomMessages(roomCode: String) {
        messagesJob?.cancel()
        messagesJob = viewModelScope.launch {
            messageDao.observeMessages(roomCode).collect { entities ->
                val items = entities.map { it.toChatItem() }
                _uiState.update { it.copy(messages = items) }
            }
        }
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
}
