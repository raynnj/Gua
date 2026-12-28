package com.gua.app.rtc

interface RtcVoiceListener {
    fun onJoinResult(success: Boolean, errorMessage: String? = null)
    fun onDataChannelMessage(uid: String, data: ByteArray)
    fun onRemoteUserOffline(uid: String)
    fun onSpeakingUsersChanged(speakingUids: Set<String>, localSpeaking: Boolean)
    fun onConnectionReconnecting() {}
    fun onConnectionRecovered() {}
    fun onConnectionLost() {}
}

interface RtcVoiceEngine {
    suspend fun joinRoom(
        base64Token: String,
        displayName: String,
        initialMicEnabled: Boolean,
        initialVoiceVolume: Int,
        initialDeafened: Boolean = false,
        listener: RtcVoiceListener
    ): Long

    suspend fun leaveRoom(expectedSessionToken: Long? = null)
    fun setMicMuted(muted: Boolean)
    fun setDeafened(deafened: Boolean)
    fun setPlayoutVolume(volume: Int)
    fun setVoiceIsolation(allowedUids: Set<String>? = null, mutedUids: Set<String> = emptySet()) {}
    suspend fun sendDataChannelMessage(bytes: ByteArray): Boolean
    suspend fun release()
}

/**
 * 未填阿里云密钥时的本地离线演示实现，保证工程开箱即可运行 UI 与本地测试。
 */
class NoOpRtcVoiceEngine : RtcVoiceEngine {
    private var nextToken = 0L

    override suspend fun joinRoom(
        base64Token: String,
        displayName: String,
        initialMicEnabled: Boolean,
        initialVoiceVolume: Int,
        initialDeafened: Boolean,
        listener: RtcVoiceListener
    ): Long {
        val token = ++nextToken
        listener.onJoinResult(true, null)
        return token
    }

    override suspend fun leaveRoom(expectedSessionToken: Long?) = Unit
    override fun setMicMuted(muted: Boolean) = Unit
    override fun setDeafened(deafened: Boolean) = Unit
    override fun setPlayoutVolume(volume: Int) = Unit
    override fun setVoiceIsolation(allowedUids: Set<String>?, mutedUids: Set<String>) = Unit
    override suspend fun sendDataChannelMessage(bytes: ByteArray): Boolean = true
    override suspend fun release() = Unit
}
