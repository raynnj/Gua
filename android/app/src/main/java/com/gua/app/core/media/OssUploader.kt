package com.gua.app.core.media

import android.content.ContentResolver
import android.content.Context
import android.net.Uri
import com.gua.app.config.CloudConfig
import com.gua.app.core.network.EdgeMediaSigner
import com.gua.app.core.protocol.FileBody
import com.gua.app.core.protocol.FileKinds
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import okhttp3.MediaType
import okhttp3.MediaType.Companion.toMediaTypeOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody
import okhttp3.RequestBody.Companion.toRequestBody
import okio.BufferedSink
import java.io.FileInputStream
import java.io.IOException
import java.nio.ByteBuffer
import java.nio.charset.StandardCharsets
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import kotlin.coroutines.coroutineContext
import kotlin.math.ceil
import kotlin.math.min

data class UploadProgress(
    val fileName: String,
    val uploadedBytes: Long,
    val totalBytes: Long,
    val percent: Int,
    val resumed: Boolean
)

@Serializable
data class UploadCheckpoint(
    val objectKey: String,
    val uploadId: String,
    val chunkSize: Long,
    val completedParts: Map<Int, String>,
    val updatedAt: Long
)

interface UploadCheckpointStore {
    fun get(key: String): UploadCheckpoint?
    fun put(key: String, checkpoint: UploadCheckpoint)
    fun remove(key: String)
}

class InMemoryCheckpointStore : UploadCheckpointStore {
    private val map = ConcurrentHashMap<String, UploadCheckpoint>()
    override fun get(key: String): UploadCheckpoint? = map[key]
    override fun put(key: String, checkpoint: UploadCheckpoint) {
        map[key] = checkpoint
    }
    override fun remove(key: String) {
        map.remove(key)
    }
}

class SharedPrefsCheckpointStore(context: Context) : UploadCheckpointStore {
    private val appContext = context.applicationContext
    private val prefs by lazy {
        appContext.getSharedPreferences(
            "gua_oss_upload_checkpoints",
            Context.MODE_PRIVATE
        )
    }
    private val json = Json { ignoreUnknownKeys = true }

    override fun get(key: String): UploadCheckpoint? {
        val raw = prefs.getString(key, null) ?: return null
        val cp = runCatching { json.decodeFromString<UploadCheckpoint>(raw) }.getOrNull() ?: return null
        if (System.currentTimeMillis() - cp.updatedAt > CHECKPOINT_TTL_MS) {
            remove(key)
            return null
        }
        return cp
    }

    override fun put(key: String, checkpoint: UploadCheckpoint) {
        prefs.edit().putString(key, json.encodeToString(checkpoint)).apply()
    }

    override fun remove(key: String) {
        prefs.edit().remove(key).apply()
    }

    companion object {
        private const val CHECKPOINT_TTL_MS = 24L * 60L * 60L * 1000L
    }
}

/**
 * 基于阿里云 ESA 边缘代理的流式文件上传封装（客户端零阿里云永久密钥）：
 * - < 10 MB：单次流式 PUT 到 `{apiBaseUrl}/storage/<yyyyMMdd>/<uuid>[.<ext>]`
 * - >= 10 MB：自动切换 5 MB 分片并发上传（3 并发、单片重试、24h 本地断点续传、支持取消与碎片清理）
 * - 读取附件时同步计算 30 分钟窗口稳定的 HMAC-SHA256 边缘签名 URL，命中 ESA 边缘缓存加速
 */
class OssUploader(
    private val config: CloudConfig,
    private val httpClient: OkHttpClient = OkHttpClient.Builder()
        .connectTimeout(30, TimeUnit.SECONDS)
        .writeTimeout(120, TimeUnit.SECONDS)
        .readTimeout(60, TimeUnit.SECONDS)
        .build(),
    private val checkpointStore: UploadCheckpointStore = InMemoryCheckpointStore(),
    private val baseUrlOverride: String? = null
) {
    /**
     * 面向超大文件的流式上传入口（恒定内存占用，支持实时进度、取消与 24 小时断点续传）
     */
    suspend fun uploadUri(
        contentResolver: ContentResolver,
        uri: Uri,
        fileName: String,
        mimeType: String?,
        fileSize: Long,
        fingerprintToken: String,
        width: Int? = null,
        height: Int? = null,
        durationMs: Long? = null,
        onProgress: (UploadProgress) -> Unit = {}
    ): Result<FileBody> = withContext(Dispatchers.IO) {
        if (!config.isConfigured) {
            return@withContext Result.failure(IllegalStateException("暂未启用文件上传功能"))
        }

        val ext = sanitizeFileExtension(fileName)
        val resolvedMime = inferMimeType(mimeType, fileName)

        try {
            val (finalKey, finalSize) = if (fileSize in 1 until MULTIPART_THRESHOLD_BYTES) {
                uploadSingleStream(
                    contentResolver = contentResolver,
                    uri = uri,
                    fileName = fileName,
                    mime = resolvedMime,
                    ext = ext,
                    fileSize = fileSize,
                    onProgress = onProgress
                ) to fileSize
            } else if (fileSize >= MULTIPART_THRESHOLD_BYTES) {
                uploadMultipartUri(
                    contentResolver = contentResolver,
                    uri = uri,
                    fileName = fileName,
                    mime = resolvedMime,
                    ext = ext,
                    fileSize = fileSize,
                    fingerprint = "${config.normalizedBaseUrl}|$fileName|$fileSize|$fingerprintToken",
                    onProgress = onProgress
                ) to fileSize
            } else {
                uploadUnknownSizeStream(
                    contentResolver = contentResolver,
                    uri = uri,
                    fileName = fileName,
                    mime = resolvedMime,
                    ext = ext,
                    onProgress = onProgress
                )
            }

            Result.success(
                FileBody(
                    kind = resolveFileKind(resolvedMime, ext),
                    url = buildPublicUrl(finalKey),
                    fileName = fileName,
                    mime = resolvedMime,
                    size = finalSize,
                    w = width,
                    h = height,
                    dur = durationMs
                )
            )
        } catch (ce: CancellationException) {
            throw ce
        } catch (t: Throwable) {
            Result.failure(t)
        }
    }

    private suspend fun uploadUnknownSizeStream(
        contentResolver: ContentResolver,
        uri: Uri,
        fileName: String,
        mime: String,
        ext: String,
        onProgress: (UploadProgress) -> Unit
    ): Pair<String, Long> {
        val input = contentResolver.openInputStream(uri) ?: throw IOException("无法读取所选文件")
        val chunkLimit = DEFAULT_CHUNK_SIZE_BYTES.toInt()
        input.use { stream ->
            val storagePath = generateStoragePath(ext)
            val firstChunk = readUpTo(stream, chunkLimit)
            if (firstChunk.size < chunkLimit) {
                val totalLen = firstChunk.size.toLong()
                onProgress(UploadProgress(fileName, 0L, totalLen, 0, resumed = false))
                val req = Request.Builder()
                    .url(buildStorageUrl(storagePath))
                    .put(firstChunk.toRequestBody(mime.toMediaTypeOrNull()))
                    .header("Content-Type", mime)
                    .header("X-Gua-Token", config.normalizedAppToken)
                    .build()
                executeCancellable(req) { resp ->
                    if (!resp.isSuccessful) {
                        throw IOException("上传失败 (${resp.code})")
                    }
                }
                onProgress(UploadProgress(fileName, totalLen, totalLen, 100, resumed = false))
                return storagePath to totalLen
            }

            val uploadId = initiateMultipart(storagePath, mime)
            val completedParts = mutableMapOf<Int, String>()
            var partNumber = 1
            var totalRead = 0L
            var maxPct = 0
            try {
                var currentChunk = firstChunk
                while (currentChunk.isNotEmpty()) {
                    coroutineContext.ensureActive()
                    val knownTotal = totalRead + currentChunk.size
                    val etag = uploadPartWithRetry(
                        storagePath = storagePath,
                        uploadId = uploadId,
                        partNumber = partNumber,
                        bytes = currentChunk,
                        onPartProgress = { loaded ->
                            val uploaded = totalRead + loaded
                            val rawPct = if (knownTotal > 0L) min(95, ((uploaded * 95L) / knownTotal).toInt()) else 0
                            maxPct = maxOf(maxPct, rawPct)
                            onProgress(UploadProgress(fileName, uploaded, knownTotal, maxPct, resumed = false))
                        }
                    )
                    completedParts[partNumber] = etag
                    totalRead += currentChunk.size
                    maxPct = maxOf(maxPct, min(99, 50 + partNumber * 5))
                    onProgress(UploadProgress(fileName, totalRead, totalRead, maxPct, resumed = false))
                    partNumber++
                    currentChunk = readUpTo(stream, chunkLimit)
                }
                completeMultipart(storagePath, uploadId, completedParts)
                onProgress(UploadProgress(fileName, totalRead, totalRead, 100, resumed = false))
                return storagePath to totalRead
            } catch (ce: CancellationException) {
                abortMultipartInBackground(storagePath, uploadId)
                throw ce
            } catch (t: Throwable) {
                abortMultipartInBackground(storagePath, uploadId)
                throw t
            }
        }
    }

    private suspend fun uploadSingleStream(
        contentResolver: ContentResolver,
        uri: Uri,
        fileName: String,
        mime: String,
        ext: String,
        fileSize: Long,
        onProgress: (UploadProgress) -> Unit
    ): String {
        val storagePath = generateStoragePath(ext)
        onProgress(UploadProgress(fileName, 0L, fileSize, 0, resumed = false))

        val body = object : RequestBody() {
            override fun contentType(): MediaType? = mime.toMediaTypeOrNull()
            override fun contentLength(): Long = fileSize
            override fun writeTo(sink: BufferedSink) {
                val input = contentResolver.openInputStream(uri)
                    ?: throw IOException("无法打开文件")
                input.use { stream ->
                    val buf = ByteArray(64 * 1024)
                    var uploaded = 0L
                    var lastEmit = 0L
                    while (true) {
                        val read = stream.read(buf)
                        if (read <= 0) break
                        sink.write(buf, 0, read)
                        uploaded += read
                        val now = System.currentTimeMillis()
                        if (now - lastEmit >= 100 || uploaded >= fileSize) {
                            lastEmit = now
                            val pct = if (fileSize > 0) min(99, ((uploaded * 100) / fileSize).toInt()) else 100
                            onProgress(UploadProgress(fileName, uploaded, fileSize, pct, resumed = false))
                        }
                    }
                }
            }
        }

        val req = Request.Builder()
            .url(buildStorageUrl(storagePath))
            .put(body)
            .header("Content-Type", mime)
            .header("X-Gua-Token", config.normalizedAppToken)
            .build()

        executeCancellable(req) { resp ->
            if (!resp.isSuccessful) {
                throw IOException("上传失败 (${resp.code})")
            }
        }
        onProgress(UploadProgress(fileName, fileSize, fileSize, 100, resumed = false))
        return storagePath
    }

    private suspend fun uploadMultipartUri(
        contentResolver: ContentResolver,
        uri: Uri,
        fileName: String,
        mime: String,
        ext: String,
        fileSize: Long,
        fingerprint: String,
        onProgress: (UploadProgress) -> Unit
    ): String {
        val existing = checkpointStore.get(fingerprint)
        var resumed = false
        var checkpoint = if (existing != null && existing.chunkSize > 0) {
            resumed = existing.completedParts.isNotEmpty()
            existing
        } else {
            val storagePath = generateStoragePath(ext)
            val chunkSize = computeChunkSize(fileSize)
            val uploadId = initiateMultipart(storagePath, mime)
            UploadCheckpoint(
                objectKey = storagePath,
                uploadId = uploadId,
                chunkSize = chunkSize,
                completedParts = emptyMap(),
                updatedAt = System.currentTimeMillis()
            ).also { checkpointStore.put(fingerprint, it) }
        }

        return try {
            runMultipartUpload(contentResolver, uri, fileName, fileSize, fingerprint, checkpoint, resumed, onProgress)
        } catch (stale: NoSuchUploadException) {
            checkpointStore.remove(fingerprint)
            val freshPath = generateStoragePath(ext)
            val chunkSize = computeChunkSize(fileSize)
            val uploadId = initiateMultipart(freshPath, mime)
            checkpoint = UploadCheckpoint(
                objectKey = freshPath,
                uploadId = uploadId,
                chunkSize = chunkSize,
                completedParts = emptyMap(),
                updatedAt = System.currentTimeMillis()
            ).also { checkpointStore.put(fingerprint, it) }
            runMultipartUpload(contentResolver, uri, fileName, fileSize, fingerprint, checkpoint, resumed = false, onProgress)
        }
    }

    private suspend fun runMultipartUpload(
        contentResolver: ContentResolver,
        uri: Uri,
        fileName: String,
        fileSize: Long,
        fingerprint: String,
        initialCheckpoint: UploadCheckpoint,
        resumed: Boolean,
        onProgress: (UploadProgress) -> Unit
    ): String {
        val storagePath = initialCheckpoint.objectKey
        val uploadId = initialCheckpoint.uploadId
        val chunkSize = initialCheckpoint.chunkSize
        val totalParts = ceil(fileSize.toDouble() / chunkSize.toDouble()).toInt()
        val completedParts = ConcurrentHashMap(initialCheckpoint.completedParts)
        val inFlightBytes = ConcurrentHashMap<Int, Long>()
        val checkpointMutex = Mutex()

        fun partLength(partNumber: Int): Long {
            val start = (partNumber - 1).toLong() * chunkSize
            return min(chunkSize, fileSize - start)
        }

        fun emitProgress() {
            var uploaded = 0L
            for (partNum in completedParts.keys) {
                uploaded += partLength(partNum)
            }
            for ((partNum, loaded) in inFlightBytes) {
                if (!completedParts.containsKey(partNum)) {
                    uploaded += loaded
                }
            }
            val clamped = min(fileSize, uploaded)
            val pct = if (fileSize > 0) min(99, ((clamped * 100) / fileSize).toInt()) else 100
            onProgress(UploadProgress(fileName, clamped, fileSize, pct, resumed = resumed))
        }

        suspend fun saveCheckpointLocked() {
            checkpointMutex.withLock {
                checkpointStore.put(
                    fingerprint,
                    UploadCheckpoint(
                        objectKey = storagePath,
                        uploadId = uploadId,
                        chunkSize = chunkSize,
                        completedParts = completedParts.toMap(),
                        updatedAt = System.currentTimeMillis()
                    )
                )
            }
        }

        emitProgress()

        val pendingParts = (1..totalParts).filter { !completedParts.containsKey(it) }

        try {
            val pfd = runCatching { contentResolver.openFileDescriptor(uri, "r") }.getOrNull()
            var uploadedViaRandomAccess = false
            if (pfd != null) {
                pfd.use { descriptor ->
                    if (descriptor.statSize >= fileSize && fileSize > 0L) {
                        FileInputStream(descriptor.fileDescriptor).use { fis ->
                            val channel = fis.channel
                            val seekable = runCatching {
                                channel.read(ByteBuffer.allocate(1), 0L) >= 0
                            }.getOrDefault(false)
                            if (seekable) {
                                val semaphore = Semaphore(UPLOAD_CONCURRENCY)
                                coroutineScope {
                                    pendingParts.map { partNumber ->
                                        async(Dispatchers.IO) {
                                            semaphore.withPermit {
                                                coroutineContext.ensureActive()
                                                val offset = (partNumber - 1).toLong() * chunkSize
                                                val len = partLength(partNumber).toInt()
                                                val chunkBytes = ByteArray(len)
                                                readFullyAt(channel, offset, chunkBytes)

                                                val etag = uploadPartWithRetry(
                                                    storagePath = storagePath,
                                                    uploadId = uploadId,
                                                    partNumber = partNumber,
                                                    bytes = chunkBytes,
                                                    onPartProgress = { loaded ->
                                                        inFlightBytes[partNumber] = loaded
                                                        emitProgress()
                                                    }
                                                )
                                                completedParts[partNumber] = etag
                                                inFlightBytes.remove(partNumber)
                                                saveCheckpointLocked()
                                                emitProgress()
                                            }
                                        }
                                    }.awaitAll()
                                }
                                uploadedViaRandomAccess = true
                            }
                        }
                    }
                }
            }

            if (!uploadedViaRandomAccess) {
                val input = contentResolver.openInputStream(uri) ?: throw IOException("无法读取所选文件")
                input.use { stream ->
                    for (partNumber in 1..totalParts) {
                        coroutineContext.ensureActive()
                        val len = partLength(partNumber).toInt()
                        if (completedParts.containsKey(partNumber)) {
                            skipFully(stream, len.toLong())
                            continue
                        }
                        val chunkBytes = readStreamExact(stream, len)
                        val etag = uploadPartWithRetry(
                            storagePath = storagePath,
                            uploadId = uploadId,
                            partNumber = partNumber,
                            bytes = chunkBytes,
                            onPartProgress = { loaded ->
                                inFlightBytes[partNumber] = loaded
                                emitProgress()
                            }
                        )
                        completedParts[partNumber] = etag
                        inFlightBytes.remove(partNumber)
                        saveCheckpointLocked()
                        emitProgress()
                    }
                }
            }

            completeMultipart(storagePath, uploadId, completedParts.toMap())
            checkpointStore.remove(fingerprint)
            onProgress(UploadProgress(fileName, fileSize, fileSize, 100, resumed = resumed))
            return storagePath
        } catch (ce: CancellationException) {
            checkpointStore.remove(fingerprint)
            abortMultipartInBackground(storagePath, uploadId)
            throw ce
        }
    }

    internal suspend fun uploadPartWithRetry(
        storagePath: String,
        uploadId: String,
        partNumber: Int,
        bytes: ByteArray,
        onPartProgress: (Long) -> Unit = {}
    ): String {
        var lastError: Throwable? = null
        for (attempt in 1..PART_MAX_RETRIES) {
            coroutineContext.ensureActive()
            try {
                val subResource = "partNumber=$partNumber&uploadId=$uploadId"
                val contentType = "application/octet-stream"

                val body = object : RequestBody() {
                    override fun contentType(): MediaType? = contentType.toMediaTypeOrNull()
                    override fun contentLength(): Long = bytes.size.toLong()
                    override fun writeTo(sink: BufferedSink) {
                        var offset = 0
                        val step = 64 * 1024
                        var lastEmit = 0L
                        while (offset < bytes.size) {
                            val count = min(step, bytes.size - offset)
                            sink.write(bytes, offset, count)
                            offset += count
                            val now = System.currentTimeMillis()
                            if (now - lastEmit >= 120 || offset >= bytes.size) {
                                lastEmit = now
                                onPartProgress(offset.toLong())
                            }
                        }
                    }
                }

                val req = Request.Builder()
                    .url("${buildStorageUrl(storagePath)}?$subResource")
                    .put(body)
                    .header("Content-Type", contentType)
                    .header("X-Gua-Token", config.normalizedAppToken)
                    .build()

                return executeCancellable(req) { resp ->
                    val respBody = resp.body?.string().orEmpty()
                    if (resp.code == 404 && respBody.contains("NoSuchUpload")) {
                        throw NoSuchUploadException()
                    }
                    if (!resp.isSuccessful) {
                        throw IOException("分片 #$partNumber 上传失败 (${resp.code})")
                    }
                    resp.header("ETag") ?: throw IOException("缺少分片校验信息")
                }
            } catch (ce: CancellationException) {
                throw ce
            } catch (stale: NoSuchUploadException) {
                throw stale
            } catch (t: Throwable) {
                lastError = t
                if (attempt < PART_MAX_RETRIES) {
                    delay(attempt * 1000L)
                }
            }
        }
        throw lastError ?: IOException("分片 #$partNumber 上传失败")
    }

    internal suspend fun initiateMultipart(storagePath: String, mime: String): String {
        val req = Request.Builder()
            .url("${buildStorageUrl(storagePath)}?uploads")
            .post(ByteArray(0).toRequestBody(mime.toMediaTypeOrNull()))
            .header("Content-Type", mime)
            .header("X-Gua-Token", config.normalizedAppToken)
            .build()

        return executeCancellable(req) { resp ->
            val xml = resp.body?.string().orEmpty()
            if (!resp.isSuccessful) {
                throw IOException("初始化上传失败 (${resp.code})")
            }
            extractUploadIdFromXml(xml) ?: throw IOException("初始化分片上传失败")
        }
    }

    internal suspend fun completeMultipart(
        storagePath: String,
        uploadId: String,
        completedParts: Map<Int, String>
    ) {
        val xmlBody = buildCompleteMultipartXml(completedParts)
        val contentType = "application/xml"
        // 使用 ByteArray.toRequestBody 避免 OkHttp 4 自动追加 "; charset=utf-8" 导致上游 OSS V1 签名不匹配
        val req = Request.Builder()
            .url("${buildStorageUrl(storagePath)}?uploadId=$uploadId")
            .post(xmlBody.toByteArray(StandardCharsets.UTF_8).toRequestBody(contentType.toMediaTypeOrNull()))
            .header("Content-Type", contentType)
            .header("X-Gua-Token", config.normalizedAppToken)
            .build()

        executeCancellable(req) { resp ->
            val respBody = resp.body?.string().orEmpty()
            if (resp.code == 404 && respBody.contains("NoSuchUpload")) {
                throw NoSuchUploadException()
            }
            if (!resp.isSuccessful) {
                throw IOException("合并文件失败 (${resp.code})")
            }
        }
    }

    private val abortHttpClient: OkHttpClient by lazy {
        httpClient.newBuilder()
            .connectTimeout(5, TimeUnit.SECONDS)
            .writeTimeout(5, TimeUnit.SECONDS)
            .readTimeout(5, TimeUnit.SECONDS)
            .callTimeout(5, TimeUnit.SECONDS)
            .build()
    }

    private fun abortMultipartInBackground(storagePath: String, uploadId: String) {
        abortCleanupScope.launch {
            runCatching { abortMultipart(storagePath, uploadId) }
        }
    }

    internal fun abortMultipart(storagePath: String, uploadId: String) {
        val req = Request.Builder()
            .url("${buildStorageUrl(storagePath)}?uploadId=$uploadId")
            .delete()
            .header("X-Gua-Token", config.normalizedAppToken)
            .build()
        abortHttpClient.newCall(req).execute().close()
    }

    internal suspend fun <T> executeCancellable(
        request: Request,
        handle: (okhttp3.Response) -> T
    ): T {
        coroutineContext.ensureActive()
        val call = httpClient.newCall(request)
        val job = coroutineContext[kotlinx.coroutines.Job]
        val disposable = job?.invokeOnCompletion { cause ->
            if (cause != null) call.cancel()
        }
        try {
            return call.execute().use(handle)
        } catch (ioe: IOException) {
            coroutineContext.ensureActive()
            throw ioe
        } finally {
            disposable?.dispose()
        }
    }

    internal fun generateStoragePath(ext: String): String {
        val dayPrefix = SimpleDateFormat("yyyyMMdd", Locale.US).apply {
            timeZone = TimeZone.getTimeZone("UTC")
        }.format(Date())
        val cleanExt = if (EXT_REGEX.matches(ext)) ext else ""
        return buildString {
            append(dayPrefix)
            append("/")
            append(UUID.randomUUID().toString().replace("-", "").take(12))
            if (cleanExt.isNotEmpty()) {
                append(".")
                append(cleanExt)
            }
        }
    }

    private fun buildStorageUrl(storagePath: String): String {
        val base = baseUrlOverride?.trim()?.trimEnd('/') ?: config.normalizedBaseUrl
        return "$base/storage/$storagePath"
    }

    private fun buildPublicUrl(storagePath: String): String =
        "${config.normalizedBaseUrl}/storage/$storagePath"

    /**
     * 为经由 ESA 边缘加速的存储链接同步附加 30 分钟窗口稳定的 `?exp=&sig=` 签名。
     * 外部非本端链接或已带签名的链接原样返回。
     */
    fun resolveSignedGetUrl(
        rawUrl: String,
        nowSec: Long = System.currentTimeMillis() / 1000L
    ): String = EdgeMediaSigner.resolveSignedMediaUrl(config, rawUrl, nowSec)

    internal class NoSuchUploadException : IOException("NoSuchUpload")

    companion object {
        const val MULTIPART_THRESHOLD_BYTES: Long = 10L * 1024L * 1024L
        const val DEFAULT_CHUNK_SIZE_BYTES: Long = 5L * 1024L * 1024L
        private const val MAX_OSS_PARTS: Long = 10_000L
        private const val UPLOAD_CONCURRENCY: Int = 3
        private const val PART_MAX_RETRIES: Int = 3
        private val EXT_REGEX = Regex("^[a-z0-9]{1,8}$")

        fun sanitizeFileExtension(fileName: String): String {
            if (!fileName.contains('.')) return ""
            val raw = fileName.substringAfterLast('.', "").lowercase(Locale.ROOT)
            return if (EXT_REGEX.matches(raw)) raw else ""
        }

        private fun escapeXml(value: String): String =
            value.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")

        fun computeChunkSize(totalBytes: Long): Long {
            if (totalBytes <= DEFAULT_CHUNK_SIZE_BYTES * MAX_OSS_PARTS) {
                return DEFAULT_CHUNK_SIZE_BYTES
            }
            val minRequired = (totalBytes + MAX_OSS_PARTS - 1) / MAX_OSS_PARTS
            val mb = 1024L * 1024L
            return ((minRequired + mb - 1) / mb) * mb
        }

        fun extractUploadIdFromXml(xml: String): String? {
            val match = Regex("<UploadId>([^<]+)</UploadId>").find(xml)
            return match?.groupValues?.getOrNull(1)?.trim()
        }

        fun buildCompleteMultipartXml(completedParts: Map<Int, String>): String {
            val partsXml = completedParts.entries
                .sortedBy { it.key }
                .joinToString(separator = "") { (partNum, etag) ->
                    val normalized = if (etag.startsWith("\"")) etag else "\"$etag\""
                    "<Part><PartNumber>$partNum</PartNumber><ETag>${escapeXml(normalized)}</ETag></Part>"
                }
            return "<CompleteMultipartUpload>$partsXml</CompleteMultipartUpload>"
        }

        private val IMAGE_EXTENSION_MIME_MAP = mapOf(
            "gif" to "image/gif",
            "jpg" to "image/jpeg",
            "jpeg" to "image/jpeg",
            "png" to "image/png",
            "webp" to "image/webp",
            "bmp" to "image/bmp",
            "avif" to "image/avif",
            "heic" to "image/heic",
            "heif" to "image/heif"
        )

        private val VIDEO_EXTENSION_MIME_MAP = mapOf(
            "mp4" to "video/mp4",
            "m4v" to "video/x-m4v",
            "webm" to "video/webm",
            "mov" to "video/quicktime",
            "mkv" to "video/x-matroska",
            "ogv" to "video/ogg",
            "3gp" to "video/3gpp",
            "avi" to "video/x-msvideo",
            "flv" to "video/x-flv",
            "mpeg" to "video/mpeg",
            "mpg" to "video/mpeg"
        )

        fun inferMimeType(rawMime: String?, fileName: String): String {
            val trimmed = rawMime?.trim().orEmpty()
            if (trimmed.isNotEmpty() && !trimmed.equals("application/octet-stream", ignoreCase = true)) {
                return trimmed
            }
            val ext = sanitizeFileExtension(fileName)
            if (ext.isNotEmpty()) {
                IMAGE_EXTENSION_MIME_MAP[ext]?.let { return it }
                VIDEO_EXTENSION_MIME_MAP[ext]?.let { return it }
            }
            return "application/octet-stream"
        }

        fun resolveFileKind(mime: String, ext: String): String {
            val cleanMime = mime.trim()
            val cleanExt = ext.trim().lowercase(Locale.ROOT)
            return when {
                cleanMime.equals("image/gif", ignoreCase = true) || cleanExt == "gif" -> FileKinds.GIF
                cleanMime.startsWith("image/", ignoreCase = true) || IMAGE_EXTENSION_MIME_MAP.containsKey(cleanExt) -> FileKinds.IMAGE
                cleanMime.startsWith("video/", ignoreCase = true) || VIDEO_EXTENSION_MIME_MAP.containsKey(cleanExt) -> FileKinds.VIDEO
                else -> FileKinds.FILE
            }
        }

        private fun readFullyAt(
            channel: java.nio.channels.FileChannel,
            offset: Long,
            target: ByteArray
        ) {
            val buf = ByteBuffer.wrap(target)
            var pos = offset
            while (buf.hasRemaining()) {
                val read = channel.read(buf, pos)
                if (read <= 0) throw IOException("读取文件分片失败")
                pos += read
            }
        }

        private fun readStreamExact(stream: java.io.InputStream, len: Int): ByteArray {
            val out = ByteArray(len)
            var pos = 0
            while (pos < len) {
                val read = stream.read(out, pos, len - pos)
                if (read <= 0) throw IOException("读取文件流失败")
                pos += read
            }
            return out
        }

        private fun readUpTo(stream: java.io.InputStream, maxLen: Int): ByteArray {
            val out = ByteArray(maxLen)
            var pos = 0
            while (pos < maxLen) {
                val read = stream.read(out, pos, maxLen - pos)
                if (read <= 0) break
                pos += read
            }
            return if (pos == maxLen) out else out.copyOf(pos)
        }

        private fun skipFully(stream: java.io.InputStream, bytesToSkip: Long) {
            var remaining = bytesToSkip
            val scratch = ByteArray(64 * 1024)
            while (remaining > 0) {
                val skipped = stream.skip(remaining)
                if (skipped > 0) {
                    remaining -= skipped
                } else {
                    val read = stream.read(scratch, 0, min(scratch.size.toLong(), remaining).toInt())
                    if (read <= 0) throw IOException("跳过已传分片失败")
                    remaining -= read
                }
            }
        }
        private val abortCleanupScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    }
}
