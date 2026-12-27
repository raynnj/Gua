package com.gua.app.live

import android.content.Context
import android.util.Log
import android.view.Surface
import com.aliyun.player.AliPlayer
import com.aliyun.player.AliPlayerFactory
import com.aliyun.player.IPlayer
import com.aliyun.player.source.UrlSource
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * 阿里云 RTS 超低延时播放器封装：
 * - 所有原生 AliPlayer 创建、起播、停播与销毁均在单线程后台调度器上串行执行（绝不阻塞主线程）
 * - 低缓冲配置支持 artc:// 亚秒级拉流，依赖 isAutoPlay = true 自动起播，避免 onPrepared 与 stop() 竞态
 * - 不主动申请独占 AUDIOFOCUS_GAIN，与 ARTC 同走 STREAM_MUSIC 通道混音
 * - 独立软件音量 setVolume，互不干扰队友语音音量
 */
@OptIn(ExperimentalCoroutinesApi::class)
class AliRtsLivePlayer(
    context: Context
) : LiveStreamPlayer {

    private val appContext: Context = context.applicationContext
    private val playerDispatcher = Dispatchers.IO.limitedParallelism(1)
    private val controlScope = CoroutineScope(SupervisorJob() + playerDispatcher)

    private var player: AliPlayer? = null
    @Volatile private var attachedSurface: Surface? = null
    @Volatile private var listener: LiveStreamListener? = null
    @Volatile private var released: Boolean = false
    private val playGenCounter = java.util.concurrent.atomic.AtomicLong(0L)
    @Volatile private var activePlayGeneration: Long = 0L

    private fun ensurePlayer(): AliPlayer {
        player?.let { return it }
        val created = AliPlayerFactory.createAliPlayer(appContext).apply {
            val cfg = config
            cfg.mMaxDelayTime = 1000
            cfg.mHighBufferDuration = 10
            cfg.mStartBufferDuration = 10
            config = cfg
            scaleMode = IPlayer.ScaleMode.SCALE_ASPECT_FIT
            isAutoPlay = true
        }
        player = created
        return created
    }

    override fun setListener(listener: LiveStreamListener?) {
        this.listener = listener
    }

    override fun attachSurface(surface: Surface?) {
        attachedSurface = surface
        controlScope.launch {
            if (released) return@launch
            val p = player ?: return@launch
            runCatching {
                p.setSurface(surface)
                if (surface != null) {
                    p.surfaceChanged()
                }
            }
        }
    }

    override fun onSurfaceChanged() {
        controlScope.launch {
            if (released || attachedSurface == null) return@launch
            runCatching { player?.surfaceChanged() }
        }
    }

    override fun start(url: String, volume: Float, muted: Boolean) {
        val clampedVol = volume.coerceIn(0f, 1f)
        val gen = playGenCounter.incrementAndGet()
        activePlayGeneration = gen
        controlScope.launch {
            if (released || activePlayGeneration != gen) return@launch
            val surface = attachedSurface
            Log.i(TAG, "start gen=$gen url=${sanitizeUrl(url)} vol=$clampedVol muted=$muted hasSurface=${surface != null}")
            runCatching {
                val p = ensurePlayer()
                p.setOnRenderingStartListener(null)
                p.setOnErrorListener(null)
                p.stop()
                p.reset()
                if (released || activePlayGeneration != gen) return@launch
                p.setOnRenderingStartListener {
                    if (released || activePlayGeneration != gen) return@setOnRenderingStartListener
                    Log.i(TAG, "onRenderingStart gen=$gen")
                    listener?.onPlaybackStarted()
                }
                p.setOnVideoSizeChangedListener { width, height ->
                    if (released || activePlayGeneration != gen) return@setOnVideoSizeChangedListener
                    Log.i(TAG, "onVideoSizeChanged ${width}x${height}")
                }
                p.setOnErrorListener { errorInfo ->
                    if (released || activePlayGeneration != gen) return@setOnErrorListener
                    Log.e(TAG, "onError gen=$gen code=${errorInfo.code} msg=${errorInfo.msg}")
                    listener?.onPlaybackError()
                }
                p.volume = clampedVol
                p.isMute = muted
                surface?.let { p.setSurface(it) }
                val source = UrlSource().apply { uri = url }
                p.setDataSource(source)
                p.prepare()
            }.onFailure { err ->
                Log.e(TAG, "start failed gen=$gen", err)
                if (!released && activePlayGeneration == gen) {
                    listener?.onPlaybackError()
                }
            }
        }
    }

    override fun stop() {
        val gen = playGenCounter.incrementAndGet()
        activePlayGeneration = gen
        controlScope.launch {
            if (released) return@launch
            runCatching {
                player?.setOnRenderingStartListener(null)
                player?.setOnErrorListener(null)
                player?.stop()
            }
        }
    }

    override fun setVolume(volume: Float) {
        val clampedVol = volume.coerceIn(0f, 1f)
        controlScope.launch {
            if (released) return@launch
            runCatching { player?.volume = clampedVol }
        }
    }

    override fun setMuted(muted: Boolean) {
        controlScope.launch {
            if (released) return@launch
            runCatching { player?.isMute = muted }
        }
    }

    override suspend fun release() {
        released = true
        activePlayGeneration = playGenCounter.incrementAndGet()
        listener = null
        attachedSurface = null
        withContext(NonCancellable + playerDispatcher) {
            val p = player
            player = null
            p?.apply {
                runCatching { isMute = true }
                runCatching { setOnRenderingStartListener(null) }
                runCatching { setOnVideoSizeChangedListener(null) }
                runCatching { setOnErrorListener(null) }
                runCatching { stop() }
                runCatching { setSurface(null) }
                runCatching { release() }
            }
        }
        controlScope.cancel()
    }

    private companion object {
        const val TAG = "GuaLivePlayer"

        fun sanitizeUrl(raw: String): String {
            val idx = raw.indexOf('?')
            return if (idx >= 0) raw.substring(0, idx) + "?<redacted>" else raw
        }
    }
}
