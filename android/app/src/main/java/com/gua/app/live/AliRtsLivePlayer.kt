package com.gua.app.live

import android.content.Context
import android.util.Log
import android.view.Surface
import com.aliyun.player.AliPlayer
import com.aliyun.player.AliPlayerFactory
import com.aliyun.player.IPlayer
import com.aliyun.player.source.UrlSource

/**
 * 阿里云 RTS 超低延时播放器封装：
 * - 低缓冲配置支持 artc:// 亚秒级拉流
 * - 不主动申请独占 AUDIOFOCUS_GAIN，与 ARTC 同走 STREAM_MUSIC 通道混音
 * - 独立软件音量 setVolume，互不干扰队友语音音量
 */
class AliRtsLivePlayer(
    context: Context
) : LiveStreamPlayer {

    private var attachedSurface: Surface? = null
    @Volatile private var listener: LiveStreamListener? = null

    private val player: AliPlayer = AliPlayerFactory.createAliPlayer(context.applicationContext).apply {
        val config = config
        config.mMaxDelayTime = 1000
        config.mHighBufferDuration = 10
        config.mStartBufferDuration = 10
        this.config = config
        scaleMode = IPlayer.ScaleMode.SCALE_ASPECT_FIT
        isAutoPlay = true

        setOnPreparedListener {
            Log.i(TAG, "onPrepared -> start()")
            start()
        }
        setOnRenderingStartListener {
            Log.i(TAG, "onRenderingStart")
            listener?.onPlaybackStarted()
        }
        setOnVideoSizeChangedListener { width, height ->
            Log.i(TAG, "onVideoSizeChanged ${width}x${height}")
        }
        setOnErrorListener { errorInfo ->
            Log.e(TAG, "onError code=${errorInfo.code} msg=${errorInfo.msg}")
            listener?.onPlaybackError()
        }
    }

    override fun setListener(listener: LiveStreamListener?) {
        this.listener = listener
    }

    override fun attachSurface(surface: Surface?) {
        attachedSurface = surface
        player.setSurface(surface)
        if (surface != null) {
            player.surfaceChanged()
        }
    }

    override fun onSurfaceChanged() {
        if (attachedSurface != null) {
            player.surfaceChanged()
        }
    }

    override fun start(url: String, volume: Float, muted: Boolean) {
        Log.i(TAG, "start url=${sanitizeUrl(url)} vol=$volume muted=$muted hasSurface=${attachedSurface != null}")
        player.stop()
        player.volume = volume.coerceIn(0f, 1.5f)
        player.isMute = muted
        attachedSurface?.let { player.setSurface(it) }
        val source = UrlSource().apply { uri = url }
        player.setDataSource(source)
        player.prepare()
    }

    override fun stop() {
        player.stop()
    }

    override fun setVolume(volume: Float) {
        player.volume = volume.coerceIn(0f, 1.5f)
    }

    override fun setMuted(muted: Boolean) {
        player.isMute = muted
    }

    override fun release() {
        listener = null
        attachedSurface = null
        player.setOnPreparedListener(null)
        player.setOnRenderingStartListener(null)
        player.setOnVideoSizeChangedListener(null)
        player.setOnErrorListener(null)
        player.stop()
        player.setSurface(null)
        player.release()
    }

    private companion object {
        const val TAG = "GuaLivePlayer"

        fun sanitizeUrl(raw: String): String {
            val idx = raw.indexOf('?')
            return if (idx >= 0) raw.substring(0, idx) + "?<redacted>" else raw
        }
    }
}
