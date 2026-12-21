package com.gua.app.live

import android.view.Surface

interface LiveStreamListener {
    fun onPlaybackStarted() {}
    fun onPlaybackError() {}
}

interface LiveStreamPlayer {
    fun setListener(listener: LiveStreamListener?) {}
    fun attachSurface(surface: Surface?)
    fun onSurfaceChanged() {}
    fun start(url: String, volume: Float, muted: Boolean)
    fun stop()
    fun setVolume(volume: Float)
    fun setMuted(muted: Boolean)
    suspend fun release()
}
