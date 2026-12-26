package com.gua.app.core.media

import android.content.ContentResolver
import android.content.Context
import android.net.Uri
import com.gua.app.config.CloudConfig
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
import java.util.Base64
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec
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
 * 阿里云 OSS 直传封装（零后端）：
 * - < 10 MB：单次流式 PUT Object（不整块加载进内存）
 * - >= 10 MB：自动切换 OSS 分片并发上传（默认 5 MB/片、3 并发、单片重试、24h 本地断点续传、支持取消与云端碎片清理）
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
        if (!config.isOssConfigured) {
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
                    fingerprint = "${config.ossBucket.trim()}|$fileName|$fileSize|$fingerprintToken",
                    onProgress = onProgress
                ) to fileSize
            } else {
                // 极少数 ContentProvider 未返回文件大小时按固定 5MB 缓冲区流式分片上传，避免整文件读入内存 OOM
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
            val objectKey = generateObjectKey(ext)
            val firstChunk = readUpTo(stream, chunkLimit)
            if (firstChunk.size < chunkLimit) {
                val totalLen = firstChunk.size.toLong()
                onProgress(UploadProgress(fileName, 0L, totalLen, 0, resumed = false))
                val gmtDate = formatRfc1123Date(Date())
                val authHeader = buildOssV1Authorization(
                    accessKeyId = config.ossAccessKeyId,
                    accessKeySecret = config.ossAccessKeySecret,
                    method = "PUT",
                    contentType = mime,
                    gmtDate = gmtDate,
                    bucket = config.ossBucket,
                    objectKey = objectKey
                )
                val req = Request.Builder()
                    .url(buildObjectUrl(objectKey))
                    .put(firstChunk.toRequestBody(mime.toMediaTypeOrNull()))
                    .header("Date", gmtDate)
                    .header("Content-Type", mime)
                    .header("Authorization", authHeader)
                    .build()
                executeCancellable(req) { resp ->
                    if (!resp.isSuccessful) {
                        throw IOException("上传失败 (${resp.code})")
                    }
                }
                onProgress(UploadProgress(fileName, totalLen, totalLen, 100, resumed = false))
                return objectKey to totalLen
            }

            val uploadId = initiateMultipart(objectKey, mime)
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
                        objectKey = objectKey,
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
                completeMultipart(objectKey, uploadId, completedParts)
                onProgress(UploadProgress(fileName, totalRead, totalRead, 100, resumed = false))
                return objectKey to totalRead
            } catch (ce: CancellationException) {
                abortMultipartInBackground(objectKey, uploadId)
                throw ce
            } catch (t: Throwable) {
                abortMultipartInBackground(objectKey, uploadId)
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
        val objectKey = generateObjectKey(ext)
        val gmtDate = formatRfc1123Date(Date())
        val auth = buildOssV1Authorization(
            accessKeyId = config.ossAccessKeyId,
            accessKeySecret = config.ossAccessKeySecret,
            method = "PUT",
            contentType = mime,
            gmtDate = gmtDate,
            bucket = config.ossBucket,
            objectKey = objectKey
        )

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
            .url(buildObjectUrl(objectKey))
            .put(body)
            .header("Date", gmtDate)
            .header("Content-Type", mime)
            .header("Authorization", auth)
            .build()

        executeCancellable(req) { resp ->
            if (!resp.isSuccessful) {
                throw IOException("上传失败 (${resp.code})")
            }
        }
        onProgress(UploadProgress(fileName, fileSize, fileSize, 100, resumed = false))
        return objectKey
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
            val objectKey = generateObjectKey(ext)
            val chunkSize = computeChunkSize(fileSize)
            val uploadId = initiateMultipart(objectKey, mime)
            UploadCheckpoint(
                objectKey = objectKey,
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
            val freshKey = generateObjectKey(ext)
            val chunkSize = computeChunkSize(fileSize)
            val uploadId = initiateMultipart(freshKey, mime)
            checkpoint = UploadCheckpoint(
                objectKey = freshKey,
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
        val objectKey = initialCheckpoint.objectKey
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
                        objectKey = objectKey,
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
                                                    objectKey = objectKey,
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
                // 回退：顺序流式分片读取（适用于不支持随机定位的 SAF 管道型文档提供方）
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
                            objectKey = objectKey,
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

            completeMultipart(objectKey, uploadId, completedParts.toMap())
            checkpointStore.remove(fingerprint)
            onProgress(UploadProgress(fileName, fileSize, fileSize, 100, resumed = resumed))
            return objectKey
        } catch (ce: CancellationException) {
            // 主动取消上传时清理本地断点并在后台短超时中止云端碎片，绝不阻塞新上传
            checkpointStore.remove(fingerprint)
            abortMultipartInBackground(objectKey, uploadId)
            throw ce
        }
    }

    internal suspend fun uploadPartWithRetry(
        objectKey: String,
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
                val gmtDate = formatRfc1123Date(Date())
                val contentType = "application/octet-stream"
                val auth = buildOssV1Authorization(
                    accessKeyId = config.ossAccessKeyId,
                    accessKeySecret = config.ossAccessKeySecret,
                    method = "PUT",
                    contentType = contentType,
                    gmtDate = gmtDate,
                    bucket = config.ossBucket,
                    objectKey = objectKey,
                    subResource = subResource
                )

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
                    .url("${buildObjectUrl(objectKey)}?$subResource")
                    .put(body)
                    .header("Date", gmtDate)
                    .header("Content-Type", contentType)
                    .header("Authorization", auth)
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

    internal suspend fun initiateMultipart(objectKey: String, mime: String): String {
        val subResource = "uploads"
        val gmtDate = formatRfc1123Date(Date())
        val auth = buildOssV1Authorization(
            accessKeyId = config.ossAccessKeyId,
            accessKeySecret = config.ossAccessKeySecret,
            method = "POST",
            contentType = mime,
            gmtDate = gmtDate,
            bucket = config.ossBucket,
            objectKey = objectKey,
            subResource = subResource
        )
        val req = Request.Builder()
            .url("${buildObjectUrl(objectKey)}?$subResource")
            .post(ByteArray(0).toRequestBody(mime.toMediaTypeOrNull()))
            .header("Date", gmtDate)
            .header("Content-Type", mime)
            .header("Authorization", auth)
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
        objectKey: String,
        uploadId: String,
        completedParts: Map<Int, String>
    ) {
        val subResource = "uploadId=$uploadId"
        val xmlBody = buildCompleteMultipartXml(completedParts)
        val contentType = "application/xml"
        val gmtDate = formatRfc1123Date(Date())
        val auth = buildOssV1Authorization(
            accessKeyId = config.ossAccessKeyId,
            accessKeySecret = config.ossAccessKeySecret,
            method = "POST",
            contentType = contentType,
            gmtDate = gmtDate,
            bucket = config.ossBucket,
            objectKey = objectKey,
            subResource = subResource
        )
        // 使用 ByteArray.toRequestBody 避免 OkHttp 4 自动追加 "; charset=utf-8" 导致 OSS V1 签名 403 不匹配
        val req = Request.Builder()
            .url("${buildObjectUrl(objectKey)}?$subResource")
            .post(xmlBody.toByteArray(StandardCharsets.UTF_8).toRequestBody(contentType.toMediaTypeOrNull()))
            .header("Date", gmtDate)
            .header("Content-Type", contentType)
            .header("Authorization", auth)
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

    private fun abortMultipartInBackground(objectKey: String, uploadId: String) {
        abortCleanupScope.launch {
            runCatching { abortMultipart(objectKey, uploadId) }
        }
    }

    internal fun abortMultipart(objectKey: String, uploadId: String) {
        val subResource = "uploadId=$uploadId"
        val gmtDate = formatRfc1123Date(Date())
        val auth = buildOssV1Authorization(
            accessKeyId = config.ossAccessKeyId,
            accessKeySecret = config.ossAccessKeySecret,
            method = "DELETE",
            contentType = "",
            gmtDate = gmtDate,
            bucket = config.ossBucket,
            objectKey = objectKey,
            subResource = subResource
        )
        val req = Request.Builder()
            .url("${buildObjectUrl(objectKey)}?$subResource")
            .delete()
            .header("Date", gmtDate)
            .header("Authorization", auth)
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

    private fun generateObjectKey(ext: String): String {
        val dayPrefix = SimpleDateFormat("yyyyMMdd", Locale.US).apply {
            timeZone = TimeZone.getTimeZone("UTC")
        }.format(Date())
        val cleanExt = if (EXT_REGEX.matches(ext)) ext else ""
        return buildString {
            append("gua/")
            append(dayPrefix)
            append("/")
            append(UUID.randomUUID().toString().replace("-", "").take(12))
            if (cleanExt.isNotEmpty()) {
                append(".")
                append(cleanExt)
            }
        }
    }

    private fun buildObjectUrl(objectKey: String): String {
        val override = baseUrlOverride?.trim()?.trimEnd('/')
        if (!override.isNullOrEmpty()) {
            return "$override/$objectKey"
        }
        val endpointHost = config.ossEndpoint.trim()
            .removePrefix("https://")
            .removePrefix("http://")
            .trimEnd('/')
        return "https://${config.ossBucket.trim()}.$endpointHost/$objectKey"
    }

    private fun buildPublicUrl(objectKey: String): String {
        val publicBase = config.ossPublicBaseUrl.trim().trimEnd('/')
        return if (publicBase.isNotBlank()) {
            "$publicBase/$objectKey"
        } else {
            buildObjectUrl(objectKey)
        }
    }

    /**
     * 为私有 Bucket 中的 OSS 文件自动生成带时效签名的 GET 链接（30~60 分钟有效，窗口内稳定以命中 Coil 缓存）。
     * 外部非本 Bucket 链接或已带签名的链接原样返回。
     */
    fun resolveSignedGetUrl(
        rawUrl: String,
        nowSec: Long = System.currentTimeMillis() / 1000L
    ): String {
        if (rawUrl.isBlank() || !config.isOssConfigured || rawUrl.contains("Signature=")) {
            return rawUrl
        }
        val target = extractOssObjectTarget(rawUrl) ?: return rawUrl
        val expiresSec = ((nowSec / SIGNED_GET_WINDOW_SEC) + 2L) * SIGNED_GET_WINDOW_SEC
        return buildOssPresignedGetUrl(
            baseUrl = target.first,
            bucket = config.ossBucket.trim(),
            objectKey = target.second,
            accessKeyId = config.ossAccessKeyId,
            accessKeySecret = config.ossAccessKeySecret,
            expiresSec = expiresSec
        )
    }

    private fun extractOssObjectTarget(rawUrl: String): Pair<String, String>? {
        val publicBase = config.ossPublicBaseUrl.trim().trimEnd('/')
        if (publicBase.isNotBlank() && rawUrl.startsWith("$publicBase/")) {
            val key = rawUrl.removePrefix("$publicBase/").substringBefore('?').substringBefore('#')
            if (key.isNotBlank()) return publicBase to key
        }
        val endpointHost = config.ossEndpoint.trim()
            .removePrefix("https://")
            .removePrefix("http://")
            .trimEnd('/')
        val bucketHost = "${config.ossBucket.trim()}.$endpointHost".lowercase(Locale.US)
        val parsed = runCatching { java.net.URI(rawUrl) }.getOrNull() ?: return null
        if (parsed.host?.lowercase(Locale.US) == bucketHost) {
            val key = parsed.rawPath?.trimStart('/').orEmpty()
            if (key.isNotBlank()) {
                val scheme = parsed.scheme ?: "https"
                return "$scheme://${parsed.host}" to key
            }
        }
        return null
    }

    internal class NoSuchUploadException : IOException("NoSuchUpload")

    companion object {
        const val MULTIPART_THRESHOLD_BYTES: Long = 10L * 1024L * 1024L
        const val DEFAULT_CHUNK_SIZE_BYTES: Long = 5L * 1024L * 1024L
        private const val SIGNED_GET_WINDOW_SEC: Long = 1800L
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

        internal fun buildOssV1Authorization(
            accessKeyId: String,
            accessKeySecret: String,
            method: String,
            contentType: String,
            gmtDate: String,
            bucket: String,
            objectKey: String,
            subResource: String? = null
        ): String {
            val suffix = if (subResource.isNullOrBlank()) "" else "?$subResource"
            val stringToSign = "$method\n\n$contentType\n$gmtDate\n/$bucket/$objectKey$suffix"
            val mac = Mac.getInstance("HmacSHA1")
            mac.init(SecretKeySpec(accessKeySecret.toByteArray(StandardCharsets.UTF_8), "HmacSHA1"))
            val signature = Base64.getEncoder()
                .encodeToString(mac.doFinal(stringToSign.toByteArray(StandardCharsets.UTF_8)))
            return "OSS $accessKeyId:$signature"
        }

        internal fun buildOssPresignedGetUrl(
            baseUrl: String,
            bucket: String,
            objectKey: String,
            accessKeyId: String,
            accessKeySecret: String,
            expiresSec: Long
        ): String {
            val stringToSign = "GET\n\n\n$expiresSec\n/$bucket/$objectKey"
            val mac = Mac.getInstance("HmacSHA1")
            mac.init(SecretKeySpec(accessKeySecret.toByteArray(StandardCharsets.UTF_8), "HmacSHA1"))
            val signature = Base64.getEncoder()
                .encodeToString(mac.doFinal(stringToSign.toByteArray(StandardCharsets.UTF_8)))
            val cleanBase = baseUrl.trimEnd('/')
            val encAk = java.net.URLEncoder.encode(accessKeyId, "UTF-8").replace("+", "%20")
            val encSig = java.net.URLEncoder.encode(signature, "UTF-8").replace("+", "%20")
            return "$cleanBase/$objectKey?OSSAccessKeyId=$encAk&Expires=$expiresSec&Signature=$encSig"
        }

        private fun formatRfc1123Date(date: Date): String =
            SimpleDateFormat("EEE, dd MMM yyyy HH:mm:ss 'GMT'", Locale.US).apply {
                timeZone = TimeZone.getTimeZone("GMT")
            }.format(date)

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
