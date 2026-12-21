package com.gua.app

import android.app.Application
import android.os.Build
import coil.ImageLoader
import coil.ImageLoaderFactory
import coil.decode.GifDecoder
import coil.decode.ImageDecoderDecoder
import coil.decode.SvgDecoder
import com.gua.app.config.CloudConfig
import com.gua.app.core.media.OssUploader
import com.gua.app.core.media.SharedPrefsCheckpointStore
import com.gua.app.core.storage.UserPrefsRepository
import com.gua.app.rtc.AliRtcVoiceEngine
import com.gua.app.rtc.NoOpRtcVoiceEngine
import com.gua.app.rtc.RtcVoiceEngine

class GuaApplication : Application(), ImageLoaderFactory {
    val cloudConfig: CloudConfig by lazy { CloudConfig() }
    val userPrefs: UserPrefsRepository by lazy { UserPrefsRepository(this) }
    val rtcVoiceEngine: RtcVoiceEngine by lazy {
        if (cloudConfig.isArtcConfigured) {
            AliRtcVoiceEngine(this)
        } else {
            NoOpRtcVoiceEngine()
        }
    }
    val ossUploader: OssUploader by lazy {
        OssUploader(
            config = cloudConfig,
            checkpointStore = SharedPrefsCheckpointStore(this)
        )
    }

    override fun newImageLoader(): ImageLoader = ImageLoader.Builder(this)
        .components {
            add(SvgDecoder.Factory())
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                add(ImageDecoderDecoder.Factory())
            } else {
                add(GifDecoder.Factory())
            }
        }
        .build()
}
