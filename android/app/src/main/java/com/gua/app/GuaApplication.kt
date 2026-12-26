package com.gua.app

import android.app.Application
import coil.ImageLoader
import coil.ImageLoaderFactory
import coil.decode.ImageDecoderDecoder
import coil.decode.SvgDecoder
import com.gua.app.config.CloudConfig
import com.gua.app.core.media.OssUploader
import com.gua.app.core.media.SharedPrefsCheckpointStore
import com.gua.app.core.network.EdgeApiClient
import com.gua.app.core.storage.UserPrefsRepository
import com.gua.app.rtc.AliRtcVoiceEngine
import com.gua.app.rtc.NoOpRtcVoiceEngine
import com.gua.app.rtc.RtcVoiceEngine
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob

class GuaApplication : Application(), ImageLoaderFactory {
    val cloudConfig: CloudConfig by lazy { CloudConfig() }
    val userPrefs: UserPrefsRepository by lazy { UserPrefsRepository(this) }
    /**
     * 进程级兜底清理作用域（L1）：承载退房/划掉卡片时必须执行完的 leaveChannel/release 清理，
     * 不受 Activity / ViewModel 销毁影响。
     */
    val appCleanupScope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    val edgeApiClient: EdgeApiClient by lazy { EdgeApiClient(cloudConfig) }

    /**
     * 进程级 ARTC 语音引擎单例（L1）：由 GuaApplication 持有整个进程期生命周期，
     * 房间会话仅通过 joinRoom/leaveRoom 借用，绝不由 ViewModel.onCleared 销毁。
     */
    val rtcVoiceEngine: RtcVoiceEngine by lazy {
        if (cloudConfig.isConfigured) {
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
            add(ImageDecoderDecoder.Factory())
        }
        .build()
}
