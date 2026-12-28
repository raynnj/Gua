package com.gua.app.ui.game

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlin.math.PI
import kotlin.math.exp
import kotlin.math.sin

/**
 * 极轻量原生小游戏标准音效播放器：
 * - 直接使用 AudioTrack（USAGE_GAME + CONTENT_TYPE_SONIFICATION）播放极短合成音，
 *   永不申请 AUDIOFOCUS_GAIN，直接与 ARTC STREAM_MUSIC 无缝混音，杜绝 Android 13+ 压低语音。
 */
object GameSfxPlayer {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private const val SAMPLE_RATE = 22050

    fun play(name: String) {
        scope.launch {
            runCatching {
                val tones = when (name) {
                    "dice" -> listOf(260.0 to 55, 340.0 to 55, 430.0 to 65)
                    "card" -> listOf(520.0 to 45)
                    "turn" -> listOf(660.0 to 70, 880.0 to 90)
                    "win" -> listOf(523.0 to 80, 659.0 to 80, 784.0 to 140)
                    "lose" -> listOf(340.0 to 100, 240.0 to 160)
                    else -> listOf(480.0 to 40)
                }
                val pcm = synthesizeSequence(tones)
                val attrs = AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_GAME)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                    .build()
                val format = AudioFormat.Builder()
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .setSampleRate(SAMPLE_RATE)
                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                    .build()
                val track = AudioTrack.Builder()
                    .setAudioAttributes(attrs)
                    .setAudioFormat(format)
                    .setBufferSizeInBytes(pcm.size * 2)
                    .setTransferMode(AudioTrack.MODE_STATIC)
                    .build()
                try {
                    track.write(pcm, 0, pcm.size)
                    track.setVolume(0.28f)
                    track.play()
                    val totalMs = tones.sumOf { it.second }.toLong() + 40L
                    Thread.sleep(totalMs)
                } finally {
                    runCatching { track.stop() }
                    runCatching { track.release() }
                }
            }
        }
    }

    private fun synthesizeSequence(tones: List<Pair<Double, Int>>): ShortArray {
        val totalSamples = tones.sumOf { (SAMPLE_RATE * it.second) / 1000 }
        val out = ShortArray(totalSamples)
        var offset = 0
        for ((freq, ms) in tones) {
            val count = (SAMPLE_RATE * ms) / 1000
            for (i in 0 until count) {
                val t = i.toDouble() / SAMPLE_RATE
                val env = exp(-5.0 * i / count.coerceAtLeast(1))
                val sample = sin(2.0 * PI * freq * t) * env * 0.45
                out[offset + i] = (sample * Short.MAX_VALUE).toInt().coerceIn(Short.MIN_VALUE.toInt(), Short.MAX_VALUE.toInt()).toShort()
            }
            offset += count
        }
        return out
    }
}
