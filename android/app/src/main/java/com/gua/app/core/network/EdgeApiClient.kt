package com.gua.app.core.network

import com.gua.app.config.CloudConfig
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import java.io.IOException
import java.nio.charset.StandardCharsets
import java.util.concurrent.TimeUnit
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec
import kotlin.coroutines.coroutineContext

@Serializable
data class ErtmpPushTarget(
    val server: String,
    val streamKey: String,
    val fullUrl: String
)

@Serializable
data class LivePushCredentialsResponse(
    val ertmp: ErtmpPushTarget,
    val whipUrl: String,
    val expireAt: Long = 0L
)

@Serializable
private data class ArtcTokenRequest(
    val channelId: String,
    val userId: String
)

@Serializable
private data class ArtcTokenResponse(
    val token: String,
    val expireAt: Long = 0L
)

@Serializable
private data class LiveStreamRequest(
    val streamName: String
)

@Serializable
private data class LivePlayResponse(
    val playUrl: String,
    val expireAt: Long = 0L
)

/**
 * 边缘存储读链接同步 HMAC-SHA256 签名工具（对齐 specs/signing.md §3 与 specs/edge-api.md §3.3）。
 */
object EdgeMediaSigner {
    private const val SIGNED_GET_WINDOW_SEC: Long = 1800L
    private val STORAGE_PATH_REGEX = Regex("^[0-9]{8}/[a-zA-Z0-9._-]{1,64}$")

    fun computeMediaSignature(
        appToken: String,
        storagePath: String,
        expSec: Long
    ): String {
        val payload = "storage/$storagePath:$expSec"
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(appToken.toByteArray(StandardCharsets.UTF_8), "HmacSHA256"))
        val digest = mac.doFinal(payload.toByteArray(StandardCharsets.UTF_8))
        val sb = StringBuilder(digest.size * 2)
        for (b in digest) {
            val v = b.toInt() and 0xff
            if (v < 0x10) sb.append('0')
            sb.append(v.toString(16))
        }
        return sb.toString()
    }

    /**
     * 为属于本端 ESA 存储前缀的链接同步附加 30 分钟窗口对齐的 `?exp=&sig=` 签名。
     * 已签名链接或外部链接原样返回。
     */
    fun resolveSignedMediaUrl(
        config: CloudConfig,
        rawUrl: String,
        nowSec: Long = System.currentTimeMillis() / 1000L
    ): String {
        if (rawUrl.isBlank() || !config.isConfigured || rawUrl.contains("sig=")) {
            return rawUrl
        }
        val storagePrefix = "${config.normalizedBaseUrl}/storage/"
        if (!rawUrl.startsWith(storagePrefix)) {
            return rawUrl
        }
        val storagePath = rawUrl.removePrefix(storagePrefix)
            .substringBefore('?')
            .substringBefore('#')
        if (!STORAGE_PATH_REGEX.matches(storagePath) || storagePath.contains("..")) {
            return rawUrl
        }
        val expSec = ((nowSec / SIGNED_GET_WINDOW_SEC) + 2L) * SIGNED_GET_WINDOW_SEC
        val sig = computeMediaSignature(config.normalizedAppToken, storagePath, expSec)
        return "$storagePrefix$storagePath?exp=$expSec&sig=$sig"
    }
}

/**
 * 阿里云 ESA 边缘函数 API 客户端（仅负责短期凭证请求，不持有任何阿里云永久密钥）。
 */
class EdgeApiClient(
    private val config: CloudConfig,
    private val httpClient: OkHttpClient = OkHttpClient.Builder()
        .connectTimeout(10, TimeUnit.SECONDS)
        .readTimeout(10, TimeUnit.SECONDS)
        .writeTimeout(10, TimeUnit.SECONDS)
        .build()
) {
    private val json = Json { ignoreUnknownKeys = true }
    private val jsonMediaType = "application/json; charset=utf-8".toMediaType()

    suspend fun fetchArtcToken(channelId: String, userId: String): Result<String> =
        postJson<ArtcTokenRequest, ArtcTokenResponse>(
            path = "/api/artc/token",
            body = ArtcTokenRequest(channelId = channelId, userId = userId)
        ).mapCatching { resp ->
            resp.token.trim().ifEmpty { throw IOException("语音连接凭证为空") }
        }

    suspend fun fetchLivePushCredentials(streamName: String): Result<LivePushCredentialsResponse> =
        postJson<LiveStreamRequest, LivePushCredentialsResponse>(
            path = "/api/live/push",
            body = LiveStreamRequest(streamName = streamName)
        ).mapCatching { resp ->
            if (resp.ertmp.server.isBlank() ||
                resp.ertmp.streamKey.isBlank() ||
                resp.ertmp.fullUrl.isBlank() ||
                resp.whipUrl.isBlank()
            ) {
                throw IOException("推流地址返回不完整")
            }
            resp
        }

    suspend fun fetchLivePlayUrl(streamName: String): Result<String> =
        postJson<LiveStreamRequest, LivePlayResponse>(
            path = "/api/live/play",
            body = LiveStreamRequest(streamName = streamName)
        ).mapCatching { resp ->
            resp.playUrl.trim().ifEmpty { throw IOException("直播拉流地址为空") }
        }

    private suspend inline fun <reified Req, reified Resp> postJson(
        path: String,
        body: Req
    ): Result<Resp> = withContext(Dispatchers.IO) {
        if (!config.isConfigured) {
            return@withContext Result.failure(IllegalStateException("服务暂未配置"))
        }
        val url = "${config.normalizedBaseUrl}$path"
        val payloadBytes = json.encodeToString(body).toByteArray(StandardCharsets.UTF_8)
        val request = Request.Builder()
            .url(url)
            .post(payloadBytes.toRequestBody(jsonMediaType))
            .header("X-Gua-Token", config.normalizedAppToken)
            .build()

        try {
            val raw = executeCancellable(request)
            Result.success(json.decodeFromString<Resp>(raw))
        } catch (ce: CancellationException) {
            throw ce
        } catch (t: Throwable) {
            Result.failure(t)
        }
    }

    private suspend fun executeCancellable(request: Request): String {
        coroutineContext.ensureActive()
        val call = httpClient.newCall(request)
        val job = coroutineContext[Job]
        val disposable = job?.invokeOnCompletion { cause ->
            if (cause != null) call.cancel()
        }
        try {
            call.execute().use { resp ->
                val text = resp.body?.string().orEmpty()
                if (!resp.isSuccessful) {
                    throw IOException("请求失败 (${resp.code})")
                }
                return text
            }
        } catch (ioe: IOException) {
            coroutineContext.ensureActive()
            throw ioe
        } finally {
            disposable?.dispose()
        }
    }
}
