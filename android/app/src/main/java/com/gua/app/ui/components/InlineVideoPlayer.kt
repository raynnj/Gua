package com.gua.app.ui.components

import android.graphics.Bitmap
import android.graphics.SurfaceTexture
import android.media.AudioAttributes
import android.media.MediaMetadataRetriever
import android.media.MediaPlayer
import android.net.Uri
import android.util.LruCache
import android.view.Surface
import android.view.TextureView
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.OpenInNew
import androidx.compose.material.icons.automirrored.rounded.VolumeOff
import androidx.compose.material.icons.automirrored.rounded.VolumeUp
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.Fullscreen
import androidx.compose.material.icons.rounded.Pause
import androidx.compose.material.icons.rounded.PlayArrow
import androidx.compose.material.icons.rounded.Replay
import androidx.compose.material.icons.rounded.Videocam
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.gua.app.core.protocol.FileBody
import com.gua.app.ui.theme.GuaColors
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.withContext
import java.util.Locale

private object VideoThumbnailCache {
    private val cache = object : LruCache<String, Bitmap>(24) {}

    fun get(key: String): Bitmap? = synchronized(cache) { cache.get(key) }

    fun put(key: String, bitmap: Bitmap) {
        synchronized(cache) { cache.put(key, bitmap) }
    }
}

private suspend fun loadRemoteVideoThumbnail(cacheKey: String, signedUrl: String): Bitmap? {
    VideoThumbnailCache.get(cacheKey)?.let { return it }
    return withContext(Dispatchers.IO) {
        val retriever = MediaMetadataRetriever()
        try {
            retriever.setDataSource(signedUrl, emptyMap())
            val frame = retriever.getFrameAtTime(0L, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
                ?: retriever.frameAtTime
            if (frame != null) {
                val maxEdge = 640
                val scaled = if (frame.width > maxEdge || frame.height > maxEdge) {
                    val scale = maxEdge.toFloat() / maxOf(frame.width, frame.height).toFloat()
                    val targetW = (frame.width * scale).toInt().coerceAtLeast(1)
                    val targetH = (frame.height * scale).toInt().coerceAtLeast(1)
                    Bitmap.createScaledBitmap(frame, targetW, targetH, true).also {
                        if (it !== frame) frame.recycle()
                    }
                } else {
                    frame
                }
                VideoThumbnailCache.put(cacheKey, scaled)
                scaled
            } else {
                null
            }
        } catch (_: Throwable) {
            null
        } finally {
            runCatching { retriever.release() }
        }
    }
}

private fun formatVideoDuration(ms: Long): String {
    val totalSec = (ms / 1000L).coerceAtLeast(0L)
    val hours = totalSec / 3600L
    val mins = (totalSec % 3600L) / 60L
    val secs = totalSec % 60L
    return if (hours > 0L) {
        String.format(Locale.US, "%d:%02d:%02d", hours, mins, secs)
    } else {
        String.format(Locale.US, "%02d:%02d", mins, secs)
    }
}

private fun formatVideoSize(bytes: Long): String = when {
    bytes < 1024L -> "$bytes B"
    bytes < 1024L * 1024L -> String.format(Locale.US, "%.1f KB", bytes / 1024.0)
    bytes < 1024L * 1024L * 1024L -> String.format(Locale.US, "%.1f MB", bytes / (1024.0 * 1024.0))
    else -> String.format(Locale.US, "%.2f GB", bytes / (1024.0 * 1024.0 * 1024.0))
}

/**
 * 聊天消息区视频内嵌卡片：
 * - 默认展示首帧预览、时长与播放按钮；
 * - 点击直接在消息流内播放（使用 MediaPlayer + TextureView，绝不申请 AUDIOFOCUS_GAIN，避免压低 ARTC 语音）；
 * - 支持静音、拖拽进度、全屏放大；若遇不支持的编码格式自动降级为可点击的外部打开卡片。
 */
@Composable
fun InlineVideoAttachment(
    file: FileBody,
    resolveMediaUrl: (String) -> String,
    onOpenFullscreen: (FileBody) -> Unit,
    onOpenExternally: () -> Unit
) {
    val initialAspect = remember(file.w, file.h) {
        if ((file.w ?: 0) > 0 && (file.h ?: 0) > 0) {
            (file.w!!.toFloat() / file.h!!.toFloat()).coerceIn(0.6f, 2.2f)
        } else {
            16f / 9f
        }
    }

    var aspect by remember(file.url, initialAspect) { mutableFloatStateOf(initialAspect) }
    var isInlineActive by remember(file.url) { mutableStateOf(false) }
    var playbackFailed by remember(file.url) { mutableStateOf(false) }
    var activeSignedUrl by remember(file.url) { mutableStateOf<String?>(null) }
    var thumbnail by remember(file.url) { mutableStateOf(VideoThumbnailCache.get(file.url)) }

    LaunchedEffect(file.url) {
        if (thumbnail == null) {
            val signed = resolveMediaUrl(file.url)
            thumbnail = loadRemoteVideoThumbnail(file.url, signed)
        }
    }

    if (playbackFailed) {
        Row(
            modifier = Modifier
                .padding(top = 4.dp)
                .widthIn(max = 240.dp)
                .clip(RoundedCornerShape(14.dp))
                .background(GuaColors.Surface)
                .border(1.dp, GuaColors.Border, RoundedCornerShape(14.dp))
                .clickable(onClick = onOpenExternally)
                .padding(horizontal = 12.dp, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            Box(
                modifier = Modifier
                    .size(36.dp)
                    .clip(RoundedCornerShape(10.dp))
                    .background(GuaColors.Accent.copy(alpha = 0.16f)),
                contentAlignment = Alignment.Center
            ) {
                Icon(
                    imageVector = Icons.Rounded.Videocam,
                    contentDescription = null,
                    tint = Color(0xFF38BDF8),
                    modifier = Modifier.size(18.dp)
                )
            }
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    text = file.fileName,
                    color = GuaColors.TextPrimary,
                    fontSize = 13.sp,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis
                )
                Text(
                    text = "${formatVideoSize(file.size)} · 当前格式需外部打开",
                    color = GuaColors.TextSecondary,
                    fontSize = 11.sp
                )
            }
        }
        return
    }

    Box(
        modifier = Modifier
            .padding(top = 4.dp)
            .widthIn(max = 250.dp)
            .fillMaxWidth()
            .aspectRatio(aspect)
            .clip(RoundedCornerShape(14.dp))
            .background(Color.Black)
            .border(1.dp, GuaColors.Border, RoundedCornerShape(14.dp))
    ) {
        if (!isInlineActive) {
            val thumb = thumbnail
            if (thumb != null) {
                Image(
                    bitmap = thumb.asImageBitmap(),
                    contentDescription = file.fileName,
                    contentScale = ContentScale.Crop,
                    modifier = Modifier.fillMaxSize()
                )
            } else {
                Box(
                    modifier = Modifier
                        .fillMaxSize()
                        .background(
                            Brush.verticalGradient(listOf(Color(0xFF1A2033), Color(0xFF0E111B)))
                        ),
                    contentAlignment = Alignment.Center
                ) {
                    Icon(
                        imageVector = Icons.Rounded.Videocam,
                        contentDescription = null,
                        tint = Color.White.copy(alpha = 0.16f),
                        modifier = Modifier.size(48.dp)
                    )
                }
            }

            // 点击整个卡片即可开始内嵌播放
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .clickable {
                        activeSignedUrl = resolveMediaUrl(file.url)
                        isInlineActive = true
                    },
                contentAlignment = Alignment.Center
            ) {
                Box(
                    modifier = Modifier
                        .size(46.dp)
                        .clip(CircleShape)
                        .background(Color(0xB8000000))
                        .border(1.dp, Color.White.copy(alpha = 0.28f), CircleShape),
                    contentAlignment = Alignment.Center
                ) {
                    Icon(
                        imageVector = Icons.Rounded.PlayArrow,
                        contentDescription = "播放视频",
                        tint = Color.White,
                        modifier = Modifier.size(28.dp)
                    )
                }
            }

            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .align(Alignment.BottomCenter)
                    .background(
                        Brush.verticalGradient(listOf(Color.Transparent, Color(0xBD000000)))
                    )
                    .padding(horizontal = 10.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween
            ) {
                Text(
                    text = if ((file.dur ?: 0L) > 0L) formatVideoDuration(file.dur!!) else file.fileName,
                    color = Color.White.copy(alpha = 0.92f),
                    fontSize = 11.sp,
                    fontFamily = if ((file.dur ?: 0L) > 0L) FontFamily.Monospace else FontFamily.Default,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f, fill = false)
                )
                Text(
                    text = formatVideoSize(file.size),
                    color = Color.White.copy(alpha = 0.72f),
                    fontSize = 10.sp,
                    fontFamily = FontFamily.Monospace,
                    modifier = Modifier.padding(start = 8.dp)
                )
            }
        } else {
            val playUrl = activeSignedUrl ?: resolveMediaUrl(file.url)
            EmbeddedMediaPlayerBox(
                videoUrl = playUrl,
                compact = true,
                onVideoAspectRatio = { ratio ->
                    aspect = ratio.coerceIn(0.6f, 2.2f)
                },
                onExpandFullscreen = {
                    isInlineActive = false
                    onOpenFullscreen(file)
                },
                onPlaybackError = {
                    isInlineActive = false
                    playbackFailed = true
                }
            )
        }
    }
}

@Composable
fun VideoFullscreenDialog(
    file: FileBody,
    resolveMediaUrl: (String) -> String,
    onOpenExternally: (FileBody) -> Unit,
    onDismiss: () -> Unit
) {
    val initialAspect = remember(file.w, file.h) {
        if ((file.w ?: 0) > 0 && (file.h ?: 0) > 0) {
            (file.w!!.toFloat() / file.h!!.toFloat()).coerceIn(0.4f, 2.5f)
        } else {
            16f / 9f
        }
    }
    var videoAspect by remember(file.url, initialAspect) { mutableFloatStateOf(initialAspect) }
    var playbackFailed by remember(file.url) { mutableStateOf(false) }
    val signedUrl = remember(file.url) { resolveMediaUrl(file.url) }

    Dialog(
        onDismissRequest = onDismiss,
        properties = DialogProperties(
            usePlatformDefaultWidth = false,
            dismissOnBackPress = true,
            dismissOnClickOutside = false
        )
    ) {
        Box(
            modifier = Modifier
                .fillMaxSize()
                .background(Color.Black)
        ) {
            if (playbackFailed) {
                Column(
                    modifier = Modifier
                        .align(Alignment.Center)
                        .padding(24.dp),
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(12.dp)
                ) {
                    Text(
                        text = "当前视频格式暂不支持直接播放",
                        color = GuaColors.TextPrimary,
                        fontSize = 14.sp
                    )
                    Row(
                        modifier = Modifier
                            .clip(RoundedCornerShape(10.dp))
                            .background(GuaColors.Accent)
                            .clickable {
                                onDismiss()
                                onOpenExternally(file)
                            }
                            .padding(horizontal = 16.dp, vertical = 9.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp)
                    ) {
                        Icon(
                            imageVector = Icons.AutoMirrored.Rounded.OpenInNew,
                            contentDescription = null,
                            tint = Color.White,
                            modifier = Modifier.size(16.dp)
                        )
                        Text(text = "使用外部应用打开", color = Color.White, fontSize = 13.sp)
                    }
                }
            } else {
                BoxWithConstraints(
                    modifier = Modifier
                        .fillMaxSize()
                        .align(Alignment.Center),
                    contentAlignment = Alignment.Center
                ) {
                    val containerRatio = if (maxHeight.value > 0f) maxWidth.value / maxHeight.value else 16f / 9f
                    val playerModifier = if (videoAspect >= containerRatio) {
                        Modifier
                            .fillMaxWidth()
                            .aspectRatio(videoAspect)
                    } else {
                        Modifier
                            .height(maxHeight)
                            .width(maxHeight * videoAspect)
                    }
                    Box(modifier = playerModifier) {
                        EmbeddedMediaPlayerBox(
                            videoUrl = signedUrl,
                            compact = false,
                            onVideoAspectRatio = { ratio ->
                                videoAspect = ratio.coerceIn(0.4f, 2.5f)
                            },
                            onExpandFullscreen = null,
                            onPlaybackError = { playbackFailed = true }
                        )
                    }
                }
            }

            // 顶部标题与关闭栏
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .align(Alignment.TopCenter)
                    .background(
                        Brush.verticalGradient(listOf(Color(0xC2000000), Color.Transparent))
                    )
                    .padding(horizontal = 14.dp, vertical = 12.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween
            ) {
                Text(
                    text = file.fileName,
                    color = Color.White,
                    fontSize = 14.sp,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier
                        .weight(1f)
                        .padding(end = 10.dp)
                )
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Box(
                        modifier = Modifier
                            .size(34.dp)
                            .clip(CircleShape)
                            .background(Color(0x88000000))
                            .clickable { onOpenExternally(file) },
                        contentAlignment = Alignment.Center
                    ) {
                        Icon(
                            imageVector = Icons.AutoMirrored.Rounded.OpenInNew,
                            contentDescription = "外部打开",
                            tint = Color.White,
                            modifier = Modifier.size(18.dp)
                        )
                    }
                    Box(
                        modifier = Modifier
                            .size(34.dp)
                            .clip(CircleShape)
                            .background(Color(0x88000000))
                            .clickable(onClick = onDismiss),
                        contentAlignment = Alignment.Center
                    ) {
                        Icon(
                            imageVector = Icons.Rounded.Close,
                            contentDescription = "关闭",
                            tint = Color.White,
                            modifier = Modifier.size(19.dp)
                        )
                    }
                }
            }
        }
    }
}

/**
 * 基于 TextureView + MediaPlayer 的轻量视频播放器：
 * 固定输出至 USAGE_MEDIA（STREAM_MUSIC），且不申请音频焦点，避免打断或压低房内语音。
 */
@Composable
private fun EmbeddedMediaPlayerBox(
    videoUrl: String,
    compact: Boolean,
    onVideoAspectRatio: (Float) -> Unit,
    onExpandFullscreen: (() -> Unit)?,
    onPlaybackError: () -> Unit
) {
    val context = LocalContext.current

    var mediaPlayer by remember(videoUrl) { mutableStateOf<MediaPlayer?>(null) }
    var isPrepared by remember(videoUrl) { mutableStateOf(false) }
    var isPlaying by remember(videoUrl) { mutableStateOf(false) }
    var isCompleted by remember(videoUrl) { mutableStateOf(false) }
    var isBuffering by remember(videoUrl) { mutableStateOf(true) }
    var isMuted by remember(videoUrl) { mutableStateOf(false) }
    var durationMs by remember(videoUrl) { mutableIntStateOf(0) }
    var positionMs by remember(videoUrl) { mutableIntStateOf(0) }
    var showControls by remember(videoUrl) { mutableStateOf(true) }
    var isSeeking by remember(videoUrl) { mutableStateOf(false) }
    var seekDraftMs by remember(videoUrl) { mutableFloatStateOf(0f) }

    val currentOnVideoAspectRatio by rememberUpdatedState(onVideoAspectRatio)
    val currentOnPlaybackError by rememberUpdatedState(onPlaybackError)

    val holder = remember(videoUrl) {
        object {
            var player: MediaPlayer? = null
            var surface: Surface? = null
            var released: Boolean = false

            fun releaseSurface() {
                val surf = surface
                surface = null
                runCatching { player?.setSurface(null) }
                runCatching { surf?.release() }
            }

            fun releaseAll() {
                released = true
                val mp = player
                val surf = surface
                player = null
                surface = null
                runCatching { mp?.setVolume(0f, 0f) }
                runCatching { mp?.setSurface(null) }
                runCatching { mp?.stop() }
                runCatching { mp?.release() }
                runCatching { surf?.release() }
            }
        }
    }

    val lifecycleOwner = LocalLifecycleOwner.current
    DisposableEffect(lifecycleOwner, videoUrl) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_STOP) {
                val mp = holder.player
                if (mp != null) {
                    runCatching {
                        if (mp.isPlaying) {
                            mp.pause()
                            isPlaying = false
                            showControls = true
                        }
                    }
                }
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose {
            lifecycleOwner.lifecycle.removeObserver(observer)
        }
    }

    DisposableEffect(videoUrl) {
        onDispose {
            mediaPlayer = null
            holder.releaseAll()
        }
    }

    LaunchedEffect(isPrepared, isPlaying, isSeeking) {
        while (isPrepared && isPlaying) {
            val mp = holder.player
            if (mp != null && !isSeeking) {
                runCatching {
                    positionMs = mp.currentPosition.coerceAtLeast(0)
                    if (durationMs <= 0) {
                        durationMs = mp.duration.coerceAtLeast(0)
                    }
                }
            }
            delay(250L)
        }
    }

    LaunchedEffect(showControls, isPlaying, isBuffering, isCompleted) {
        if (showControls && isPlaying && !isBuffering && !isCompleted) {
            delay(3000L)
            showControls = false
        }
    }

    val togglePlayPause = {
        val mp = mediaPlayer
        if (mp != null && isPrepared) {
            runCatching {
                if (mp.isPlaying) {
                    mp.pause()
                    isPlaying = false
                    showControls = true
                } else {
                    if (isCompleted) {
                        mp.seekTo(0)
                        positionMs = 0
                        isCompleted = false
                    }
                    mp.start()
                    isPlaying = true
                }
            }
        }
    }

    val toggleMute = {
        val next = !isMuted
        isMuted = next
        val vol = if (next) 0f else 1f
        runCatching { mediaPlayer?.setVolume(vol, vol) }
        Unit
    }

    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(Color.Black)
            .clickable(
                interactionSource = remember { MutableInteractionSource() },
                indication = null
            ) {
                showControls = !showControls
            }
    ) {
        key(videoUrl) {
            AndroidView(
                modifier = Modifier.fillMaxSize(),
                factory = { ctx ->
                    TextureView(ctx).apply {
                        isOpaque = false
                        surfaceTextureListener = object : TextureView.SurfaceTextureListener {
                            override fun onSurfaceTextureAvailable(st: SurfaceTexture, width: Int, height: Int) {
                                if (holder.released) return
                                holder.releaseSurface()
                                val surface = Surface(st)
                                holder.surface = surface
                                val existing = holder.player
                                if (existing != null) {
                                    runCatching { existing.setSurface(surface) }
                                    return
                                }
                                val mp = MediaPlayer()
                                holder.player = mp
                                mediaPlayer = mp
                                try {
                                    mp.setAudioAttributes(
                                        AudioAttributes.Builder()
                                            .setUsage(AudioAttributes.USAGE_MEDIA)
                                            .setContentType(AudioAttributes.CONTENT_TYPE_MOVIE)
                                            .build()
                                    )
                                    mp.setSurface(surface)
                                    mp.setDataSource(context, Uri.parse(videoUrl))
                                    mp.setOnVideoSizeChangedListener { _, w, h ->
                                        if (!holder.released && w > 0 && h > 0) {
                                            currentOnVideoAspectRatio(w.toFloat() / h.toFloat())
                                        }
                                    }
                                    mp.setOnInfoListener { _, what, _ ->
                                        if (!holder.released) {
                                            when (what) {
                                                MediaPlayer.MEDIA_INFO_BUFFERING_START -> isBuffering = true
                                                MediaPlayer.MEDIA_INFO_BUFFERING_END,
                                                MediaPlayer.MEDIA_INFO_VIDEO_RENDERING_START -> isBuffering = false
                                            }
                                        }
                                        false
                                    }
                                    mp.setOnPreparedListener { prepared ->
                                        if (holder.released) return@setOnPreparedListener
                                        isPrepared = true
                                        isBuffering = false
                                        durationMs = prepared.duration.coerceAtLeast(0)
                                        val vol = if (isMuted) 0f else 1f
                                        prepared.setVolume(vol, vol)
                                        if (lifecycleOwner.lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)) {
                                            prepared.start()
                                            isPlaying = true
                                        } else {
                                            isPlaying = false
                                            showControls = true
                                        }
                                        isCompleted = false
                                    }
                                    mp.setOnCompletionListener {
                                        if (holder.released) return@setOnCompletionListener
                                        isPlaying = false
                                        isCompleted = true
                                        showControls = true
                                        if (durationMs > 0) positionMs = durationMs
                                    }
                                    mp.setOnErrorListener { _, _, _ ->
                                        if (!holder.released) {
                                            isBuffering = false
                                            isPlaying = false
                                            currentOnPlaybackError()
                                        }
                                        true
                                    }
                                    mp.prepareAsync()
                                } catch (_: Throwable) {
                                    holder.player = null
                                    mediaPlayer = null
                                    runCatching { mp.setSurface(null) }
                                    runCatching { mp.release() }
                                    if (!holder.released) {
                                        isBuffering = false
                                        currentOnPlaybackError()
                                    }
                                }
                            }

                            override fun onSurfaceTextureSizeChanged(st: SurfaceTexture, width: Int, height: Int) = Unit

                            override fun onSurfaceTextureDestroyed(st: SurfaceTexture): Boolean {
                                holder.releaseSurface()
                                return true
                            }

                            override fun onSurfaceTextureUpdated(st: SurfaceTexture) = Unit
                        }
                    }
                }
            )
        }

        if (isBuffering) {
            CircularProgressIndicator(
                color = Color.White,
                strokeWidth = 2.5.dp,
                modifier = Modifier
                    .size(if (compact) 28.dp else 38.dp)
                    .align(Alignment.Center)
            )
        } else if (showControls || !isPlaying) {
            Box(
                modifier = Modifier
                    .size(if (compact) 42.dp else 54.dp)
                    .align(Alignment.Center)
                    .clip(CircleShape)
                    .background(Color(0x9E000000))
                    .clickable(onClick = togglePlayPause),
                contentAlignment = Alignment.Center
            ) {
                Icon(
                    imageVector = when {
                        isCompleted -> Icons.Rounded.Replay
                        isPlaying -> Icons.Rounded.Pause
                        else -> Icons.Rounded.PlayArrow
                    },
                    contentDescription = if (isPlaying) "暂停" else "播放",
                    tint = Color.White,
                    modifier = Modifier.size(if (compact) 24.dp else 30.dp)
                )
            }
        }

        if (compact && (showControls || !isPlaying)) {
            Row(
                modifier = Modifier
                    .align(Alignment.TopEnd)
                    .padding(6.dp),
                horizontalArrangement = Arrangement.spacedBy(6.dp)
            ) {
                Box(
                    modifier = Modifier
                        .size(28.dp)
                        .clip(CircleShape)
                        .background(Color(0x94000000))
                        .clickable(onClick = toggleMute),
                    contentAlignment = Alignment.Center
                ) {
                    Icon(
                        imageVector = if (isMuted) {
                            Icons.AutoMirrored.Rounded.VolumeOff
                        } else {
                            Icons.AutoMirrored.Rounded.VolumeUp
                        },
                        contentDescription = if (isMuted) "取消静音" else "静音",
                        tint = Color.White,
                        modifier = Modifier.size(15.dp)
                    )
                }
                if (onExpandFullscreen != null) {
                    Box(
                        modifier = Modifier
                            .size(28.dp)
                            .clip(CircleShape)
                            .background(Color(0x94000000))
                            .clickable(onClick = onExpandFullscreen),
                        contentAlignment = Alignment.Center
                    ) {
                        Icon(
                            imageVector = Icons.Rounded.Fullscreen,
                            contentDescription = "全屏播放",
                            tint = Color.White,
                            modifier = Modifier.size(16.dp)
                        )
                    }
                }
            }
        }

        if (showControls || !isPlaying) {
            val safeDuration = durationMs.coerceAtLeast(1)
            val sliderValue = if (isSeeking) {
                seekDraftMs
            } else {
                positionMs.coerceIn(0, safeDuration).toFloat()
            }
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .align(Alignment.BottomCenter)
                    .background(
                        Brush.verticalGradient(listOf(Color.Transparent, Color(0xCC000000)))
                    )
                    .padding(horizontal = if (compact) 8.dp else 14.dp, vertical = if (compact) 4.dp else 10.dp)
            ) {
                if (durationMs > 0) {
                    Slider(
                        value = sliderValue,
                        onValueChange = { value ->
                            isSeeking = true
                            seekDraftMs = value
                        },
                        onValueChangeFinished = {
                            val target = seekDraftMs.toInt().coerceIn(0, durationMs)
                            runCatching { mediaPlayer?.seekTo(target) }
                            positionMs = target
                            isCompleted = false
                            isSeeking = false
                        },
                        valueRange = 0f..safeDuration.toFloat(),
                        colors = SliderDefaults.colors(
                            thumbColor = Color.White,
                            activeTrackColor = GuaColors.Accent,
                            inactiveTrackColor = Color.White.copy(alpha = 0.30f)
                        ),
                        modifier = Modifier
                            .fillMaxWidth()
                            .height(if (compact) 22.dp else 28.dp)
                    )
                }
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween
                ) {
                    Text(
                        text = if (durationMs > 0) {
                            "${formatVideoDuration(sliderValue.toLong())} / ${formatVideoDuration(durationMs.toLong())}"
                        } else {
                            formatVideoDuration(positionMs.toLong())
                        },
                        color = Color.White.copy(alpha = 0.9f),
                        fontSize = if (compact) 10.sp else 12.sp,
                        fontFamily = FontFamily.Monospace
                    )
                    if (!compact) {
                        Box(
                            modifier = Modifier
                                .size(30.dp)
                                .clip(CircleShape)
                                .background(Color(0x66000000))
                                .clickable(onClick = toggleMute),
                            contentAlignment = Alignment.Center
                        ) {
                            Icon(
                                imageVector = if (isMuted) {
                                    Icons.AutoMirrored.Rounded.VolumeOff
                                } else {
                                    Icons.AutoMirrored.Rounded.VolumeUp
                                },
                                contentDescription = if (isMuted) "取消静音" else "静音",
                                tint = Color.White,
                                modifier = Modifier.size(17.dp)
                            )
                        }
                    }
                }
            }
        }
    }
}
