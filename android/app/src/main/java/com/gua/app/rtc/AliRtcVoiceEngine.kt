package com.gua.app.rtc

import android.content.Context
import com.alivc.rtc.AliRtcEngine
import com.alivc.rtc.AliRtcEngineEventListener
import com.alivc.rtc.AliRtcEngineNotify
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * 阿里云 ARTC 原生封装（L1 进程级单例，归 GuaApplication 所有）：
 * - 整个进程生命周期内复用单例，所有原生调用严格在单线程后台调度器上串行执行（绝不阻塞主线程）
 * - 房间会话仅通过 joinRoom()/leaveRoom() 借用；ViewModel 销毁时仅 leaveRoom()，绝不 destroy() 单例
 * - 通过单调会话 token 在 leaveRoom() 瞬间屏蔽迟到的原生回调，避免串台到新会话
 * - 固定使用 AliRtcSceneMusicMode（STREAM_MUSIC 媒体通道 + 机身麦 + 软件 3A，蓝牙耳机保持 A2DP 高音质）
 * - 闭麦始终使用 muteLocalMic(true) 推静音帧，确保 DataChannel 不断链
 */
@OptIn(ExperimentalCoroutinesApi::class)
class AliRtcVoiceEngine(
    context: Context
) : RtcVoiceEngine {

    private val appContext: Context = context.applicationContext
    private val rtcDispatcher = Dispatchers.IO.limitedParallelism(1)
    private val controlScope = CoroutineScope(SupervisorJob() + rtcDispatcher)

    private var engine: AliRtcEngine? = null
    @Volatile private var listener: RtcVoiceListener? = null
    @Volatile private var activeSessionToken: Long = 0L
    private var nextSessionToken: Long = 0L
    @Volatile private var savedVoiceVolume: Int = 100
    @Volatile private var isDeafened: Boolean = false
    private var isolatedAllowedUids: Set<String>? = null
    private var isolatedMutedUids: Set<String> = emptySet()
    private val knownRemoteUids = mutableSetOf<String>()

    override suspend fun joinRoom(
        base64Token: String,
        displayName: String,
        initialMicEnabled: Boolean,
        initialVoiceVolume: Int,
        initialDeafened: Boolean,
        listener: RtcVoiceListener
    ): Long = withContext(rtcDispatcher) {
        val token = ++nextSessionToken
        this@AliRtcVoiceEngine.listener = listener
        this@AliRtcVoiceEngine.activeSessionToken = token
        this@AliRtcVoiceEngine.savedVoiceVolume = initialVoiceVolume.coerceIn(0, 200)
        this@AliRtcVoiceEngine.isDeafened = initialDeafened
        this@AliRtcVoiceEngine.isolatedAllowedUids = null
        this@AliRtcVoiceEngine.isolatedMutedUids = emptySet()
        this@AliRtcVoiceEngine.knownRemoteUids.clear()

        val rtc = ensureEngine()
        // 必须在入会前设置音频模式与场景：固定媒体通道高音质
        rtc.setAudioProfile(
            AliRtcEngine.AliRtcAudioProfile.AliRtcEngineHighQualityMode,
            AliRtcEngine.AliRtcAudioScenario.AliRtcSceneMusicMode
        )
        rtc.setChannelProfile(AliRtcEngine.AliRTCSdkChannelProfile.AliRTCSdkCommunication)

        // 开启双向自定义消息通道（DataChannel）
        rtc.setParameter("{\"data\":{\"enablePubDataChannel\":true,\"enableSubDataChannel\":true}}")

        // 纯语音房间：关闭视频推拉，保留音频流支撑 DataChannel
        rtc.publishLocalVideoStream(false)
        rtc.publishLocalAudioStream(true)
        rtc.setDefaultSubscribeAllRemoteVideoStreams(false)
        rtc.setDefaultSubscribeAllRemoteAudioStreams(true)

        // 说话音量回调（每 400ms）
        rtc.enableAudioVolumeIndication(400, 3, 1)
        rtc.registerAudioVolumeObserver(volumeObserver)

        // 按进房开关与当前闭耳态设置初始开/闭麦与音量，避免重连瞬间短暂漏声
        rtc.muteLocalMic(
            !initialMicEnabled,
            AliRtcEngine.AliRtcMuteLocalAudioMode.AliRtcMuteAllAudioMode
        )
        rtc.setPlayoutVolume(if (initialDeafened) 0 else savedVoiceVolume)

        val code = rtc.joinChannel(base64Token, null, null, displayName)
        if (code != 0 && activeSessionToken == token) {
            listener.onJoinResult(false, "进入语音房间失败，请稍后重试")
        }
        token
    }

    override suspend fun leaveRoom(expectedSessionToken: Long?) {
        withContext(NonCancellable + rtcDispatcher) {
            if (expectedSessionToken != null && activeSessionToken != expectedSessionToken) {
                return@withContext
            }
            activeSessionToken = 0L
            listener = null
            isolatedAllowedUids = null
            isolatedMutedUids = emptySet()
            knownRemoteUids.clear()
            engine?.apply {
                runCatching { unRegisterAudioVolumeObserver() }
                runCatching { leaveChannel() }
            }
        }
    }

    override fun setMicMuted(muted: Boolean) {
        controlScope.launch {
            runCatching {
                engine?.muteLocalMic(
                    muted,
                    AliRtcEngine.AliRtcMuteLocalAudioMode.AliRtcMuteAllAudioMode
                )
            }
        }
    }

    override fun setDeafened(deafened: Boolean) {
        controlScope.launch {
            isDeafened = deafened
            runCatching {
                engine?.setPlayoutVolume(if (deafened) 0 else savedVoiceVolume)
            }
        }
    }

    override fun setPlayoutVolume(volume: Int) {
        val clamped = volume.coerceIn(0, 200)
        controlScope.launch {
            savedVoiceVolume = clamped
            if (!isDeafened) {
                runCatching { engine?.setPlayoutVolume(clamped) }
            }
        }
    }

    override fun setVoiceIsolation(allowedUids: Set<String>?, mutedUids: Set<String>) {
        val allowedSnap = allowedUids?.toSet()
        val mutedSnap = mutedUids.toSet()
        controlScope.launch {
            isolatedAllowedUids = allowedSnap
            isolatedMutedUids = mutedSnap
            if (allowedSnap != null) knownRemoteUids.addAll(allowedSnap)
            knownRemoteUids.addAll(mutedSnap)
            val rtc = engine ?: return@launch
            if (activeSessionToken == 0L) return@launch
            for (uid in knownRemoteUids) {
                runCatching { rtc.muteRemoteAudioPlaying(uid, shouldMuteRemoteUid(uid)) }
            }
        }
    }

    private fun shouldMuteRemoteUid(uid: String): Boolean {
        val allowed = isolatedAllowedUids
        return if (allowed != null) uid !in allowed else uid in isolatedMutedUids
    }

    override suspend fun sendDataChannelMessage(bytes: ByteArray): Boolean =
        withContext(rtcDispatcher) {
            val rtc = engine ?: return@withContext false
            if (activeSessionToken == 0L || listener == null) return@withContext false
            val msg = AliRtcEngine.AliRtcDataChannelMsg().apply {
                type = AliRtcEngine.AliRtcDataMsgType.AliEngineDataMsgCustom
                data = bytes
            }
            rtc.sendDataChannelMsg(msg) == 0
        }

    override suspend fun release() {
        activeSessionToken = 0L
        listener = null
        withContext(NonCancellable + rtcDispatcher) {
            activeSessionToken = 0L
            listener = null
            val rtc = engine
            engine = null
            rtc?.apply {
                runCatching { setRtcEngineEventListener(null) }
                runCatching { setRtcEngineNotify(null) }
                runCatching { unRegisterAudioVolumeObserver() }
                runCatching { leaveChannel() }
                runCatching { destroy() }
            }
        }
    }

    private fun currentListener(): RtcVoiceListener? =
        if (activeSessionToken != 0L) listener else null

    private fun ensureEngine(): AliRtcEngine {
        engine?.let { return it }
        val created = AliRtcEngine.getInstance(appContext)
        created.setRtcEngineEventListener(eventListener)
        created.setRtcEngineNotify(engineNotify)
        engine = created
        return created
    }

    private val eventListener = object : AliRtcEngineEventListener() {
        override fun onJoinChannelResult(result: Int, channel: String?, userId: String?, elapsed: Int) {
            val cb = currentListener() ?: return
            cb.onJoinResult(result == 0, if (result == 0) null else "进入语音房间失败，请稍后重试")
        }

        override fun onConnectionStatusChange(
            status: AliRtcEngine.AliRtcConnectionStatus?,
            reason: AliRtcEngine.AliRtcConnectionStatusChangeReason?
        ) {
            val cb = currentListener() ?: return
            when (status) {
                AliRtcEngine.AliRtcConnectionStatus.AliRtcConnectionStatusReconnecting -> {
                    cb.onConnectionReconnecting()
                }
                AliRtcEngine.AliRtcConnectionStatus.AliRtcConnectionStatusConnected -> {
                    cb.onConnectionRecovered()
                }
                AliRtcEngine.AliRtcConnectionStatus.AliRtcConnectionStatusFailed -> {
                    cb.onConnectionLost()
                }
                else -> Unit
            }
        }

        override fun onOccurError(error: Int, message: String?) {
            // 留作日志排查，不直接向用户界面泄露错误码术语
        }
    }

    private val engineNotify = object : AliRtcEngineNotify() {
        override fun onRemoteUserOnLineNotify(uid: String?, elapsed: Int) {
            if (uid.isNullOrBlank()) return
            controlScope.launch {
                if (activeSessionToken == 0L) return@launch
                knownRemoteUids += uid
                if (shouldMuteRemoteUid(uid)) {
                    runCatching { engine?.muteRemoteAudioPlaying(uid, true) }
                }
            }
        }

        override fun onRemoteUserOffLineNotify(uid: String?, reason: AliRtcEngine.AliRtcUserOfflineReason?) {
            if (!uid.isNullOrBlank()) {
                controlScope.launch { knownRemoteUids -= uid }
                currentListener()?.onRemoteUserOffline(uid)
            }
        }

        override fun onBye(code: Int) {
            currentListener()?.onConnectionLost()
        }

        override fun onDataChannelMessage(uid: String?, msg: AliRtcEngine.AliRtcDataChannelMsg?) {
            val payload = msg?.data ?: return
            if (!uid.isNullOrBlank()) {
                currentListener()?.onDataChannelMessage(uid, payload)
            }
        }
    }

    private val volumeObserver = object : AliRtcEngine.AliRtcAudioVolumeObserver() {
        override fun onAudioVolume(speakers: MutableList<AliRtcEngine.AliRtcAudioVolume>?, totalVolume: Int) {
            val cb = currentListener() ?: return
            if (speakers.isNullOrEmpty()) {
                cb.onSpeakingUsersChanged(emptySet(), false)
                return
            }
            var localSpeaking = false
            val remoteSpeaking = mutableSetOf<String>()
            for (item in speakers) {
                val active = item.mSpeechstate == 1 || item.mVolume > 20
                if (!active) continue
                when (item.mUserId) {
                    "0" -> localSpeaking = true
                    "1", null, "" -> Unit
                    else -> remoteSpeaking += item.mUserId
                }
            }
            cb.onSpeakingUsersChanged(remoteSpeaking, localSpeaking)
        }
    }
}
