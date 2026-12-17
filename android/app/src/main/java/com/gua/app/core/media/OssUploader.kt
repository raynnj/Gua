package com.gua.app.core.media

import android.content.ContentResolver
import android.content.Context
import android.net.Uri
import com.gua.app.config.CloudConfig
import com.gua.app.core.protocol.FileBody
import com.gua.app.core.protocol.FileKinds
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Semaphore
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
import java.security.MessageDigest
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
    private val prefs = context.applicationContext.getSharedPreferences(
        "gua_oss_upload_checkpoints",
        Context.MODE_PRIVATE
    )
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
 * 通用对象存储直传封装（零后端，同时支持阿里云 OSS 与 Cloudflare R2 / S3，兼容阿里云 ESA 透传）：
 * - provider = "aliyun"：阿里云 OSS V1 签名
 * - provider = "r2" / "s3"：AWS S3 SigV4（AWS4-HMAC-SHA256 + UNSIGNED-PAYLOAD），支持 signingHost 配合 ESA 透传改写回源 Host
 * - < 10 MB：单次流式 PUT；>= 10 MB：自动切换 5 MB 分片并发上传 + 24h 断点续传 + 取消清理
 */
class OssUploader(
    private val config: CloudConfig,
    private val httpClient: OkHttpClient = OkHttpClient.Builder()
        .connectTimeout(30, TimeUnit.SECONDS)
        .writeTimeout(120, TimeUnit.SECONDS)
        .readTimeout(60, TimeUnit.SECONDS)
        .build(),
    private val checkpointStore: UploadCheckpointStore = InMemoryCheckpointStore()
) {
    suspend fun uploadBytes(
        bytes: ByteArray,
        fileName: String,
        mimeType: String?,
        width: Int? = null,
        height: Int? = null,
        durationMs: Long? = null
    ): Result<FileBody> = withContext(Dispatchers.IO) {
        if (!config.isOssConfigured) {
            return@withContext Result.failure(IllegalStateException("暂未启用文件上传功能"))
        }

        val resolvedMime = mimeType?.takeIf { it.isNotBlank() } ?: "application/octet-stream"
        val ext = fileName.substringAfterLast('.', "").lowercase(Locale.ROOT)
        val objectKey = generateObjectKey(ext)
        val req = buildSignedRequest(
            method = "PUT",
            objectKey = objectKey,
            contentType = resolvedMime,
            body = bytes.toRequestBody(resolvedMime.toMediaTypeOrNull())
        )

        runCatching {
            httpClient.newCall(req).execute().use { resp ->
                if (!resp.isSuccessful) {
                    throw IOException("上传失败 (${resp.code})")
                }
            }
            FileBody(
                kind = resolveFileKind(resolvedMime, ext),
                url = buildPublicUrl(objectKey),
                fileName = fileName,
                mime = resolvedMime,
                size = bytes.size.toLong(),
                w = width,
                h = height,
                dur = durationMs
            )
        }
    }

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

        val resolvedMime = mimeType?.takeIf { it.isNotBlank() } ?: "application/octet-stream"
        val ext = fileName.substringAfterLast('.', "").lowercase(Locale.ROOT)

        try {
            val finalKey = if (fileSize in 1 until MULTIPART_THRESHOLD_BYTES) {
                uploadSingleStream(
                    contentResolver = contentResolver,
                    uri = uri,
                    fileName = fileName,
                    mime = resolvedMime,
                    ext = ext,
                    fileSize = fileSize,
                    onProgress = onProgress
                )
            } else if (fileSize >= MULTIPART_THRESHOLD_BYTES) {
                uploadMultipartUri(
                    contentResolver = contentResolver,
                    uri = uri,
                    fileName = fileName,
                    mime = resolvedMime,
                    ext = ext,
                    fileSize = fileSize,
                    fingerprint = "${config.ossProvider}|${config.ossBucket}|$fileName|$fileSize|$fingerprintToken",
                    onProgress = onProgress
                )
            } else {
                val bytes = contentResolver.openInputStream(uri)?.use { it.readBytes() }
                    ?: throw IOException("无法读取所选文件")
                return@withContext uploadBytes(bytes, fileName, resolvedMime, width, height, durationMs)
            }

            Result.success(
                FileBody(
                    kind = resolveFileKind(resolvedMime, ext),
                    url = buildPublicUrl(finalKey),
                    fileName = fileName,
                    mime = resolvedMime,
                    size = fileSize,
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

        val req = buildSignedRequest(
            method = "PUT",
            objectKey = objectKey,
            contentType = mime,
            body = body
        )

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

        fun partLength(partNumber: Int): Long {
            val start = (partNumber - 1).toLong() * chunkSize
            return min(chunkSize, fileSize - start)
        }

        fun emitProgress() {
            var uploaded = 0L
            for (partNum in completedParts.keys) {
                uploaded += partLength(partNum)
            }
            for (loaded in inFlightBytes.values) {
                uploaded += loaded
            }
            val clamped = min(fileSize, uploaded)
            val pct = if (fileSize > 0) min(99, ((clamped * 100) / fileSize).toInt()) else 100
            onProgress(UploadProgress(fileName, clamped, fileSize, pct, resumed = resumed))
        }

        emitProgress()

        val pendingParts = (1..totalParts).filter { !completedParts.containsKey(it) }

        try {
            val pfd = runCatching { contentResolver.openFileDescriptor(uri, "r") }.getOrNull()
            if (pfd != null) {
                pfd.use { descriptor ->
                    FileInputStream(descriptor.fileDescriptor).use { fis ->
                        val channel = fis.channel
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
                                        inFlightBytes.remove(partNumber)
                                        completedParts[partNumber] = etag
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
                                        emitProgress()
                                    }
                                }
                            }.awaitAll()
                        }
                    }
                }
            } else {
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
                        inFlightBytes.remove(partNumber)
                        completedParts[partNumber] = etag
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
                        emitProgress()
                    }
                }
            }

            completeMultipart(objectKey, uploadId, completedParts.toMap())
            checkpointStore.remove(fingerprint)
            onProgress(UploadProgress(fileName, fileSize, fileSize, 100, resumed = resumed))
            return objectKey
        } catch (ce: CancellationException) {
            checkpointStore.remove(fingerprint)
            runCatching { abortMultipart(objectKey, uploadId) }
            throw ce
        }
    }

    private suspend fun uploadPartWithRetry(
        objectKey: String,
        uploadId: String,
        partNumber: Int,
        bytes: ByteArray,
        onPartProgress: (Long) -> Unit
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

                val req = buildSignedRequest(
                    method = "PUT",
                    objectKey = objectKey,
                    contentType = contentType,
                    subResource = subResource,
                    body = body
                )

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

    private suspend fun initiateMultipart(objectKey: String, mime: String): String {
        val req = buildSignedRequest(
            method = "POST",
            objectKey = objectKey,
            contentType = mime,
            subResource = "uploads",
            body = ByteArray(0).toRequestBody(mime.toMediaTypeOrNull())
        )
        return executeCancellable(req) { resp ->
            val xml = resp.body?.string().orEmpty()
            if (!resp.isSuccessful) {
                throw IOException("初始化上传失败 (${resp.code})")
            }
            extractUploadIdFromXml(xml) ?: throw IOException("初始化分片上传失败")
        }
    }

    private suspend fun completeMultipart(
        objectKey: String,
        uploadId: String,
        completedParts: Map<Int, String>
    ) {
        val xmlBody = buildCompleteMultipartXml(completedParts)
        val contentType = "application/xml"
        val req = buildSignedRequest(
            method = "POST",
            objectKey = objectKey,
            contentType = contentType,
            subResource = "uploadId=$uploadId",
            body = xmlBody.toRequestBody(contentType.toMediaTypeOrNull())
        )
        executeCancellable(req) { resp ->
            if (!resp.isSuccessful) {
                throw IOException("合并文件失败 (${resp.code})")
            }
        }
    }

    private fun abortMultipart(objectKey: String, uploadId: String) {
        val req = buildSignedRequest(
            method = "DELETE",
            objectKey = objectKey,
            contentType = "",
            subResource = "uploadId=$uploadId",
            body = null
        )
        httpClient.newCall(req).execute().close()
    }

    private fun buildSignedRequest(
        method: String,
        objectKey: String,
        contentType: String,
        subResource: String? = null,
        body: RequestBody? = null
    ): Request {
        if (config.isS3Compatible) {
            val signedUrl = buildS3SigV4PresignedUrl(
                method = method,
                endpoint = config.ossEndpoint,
                bucket = config.ossBucket,
                objectKey = objectKey,
                accessKeyId = config.ossAccessKeyId,
                accessKeySecret = config.ossAccessKeySecret,
                region = config.ossRegion,
                signingHost = config.ossSigningHost,
                subResource = subResource
            )
            val builder = Request.Builder().url(signedUrl)
            if (contentType.isNotBlank()) {
                builder.header("Content-Type", contentType)
            }
            return when (method) {
                "PUT" -> builder.put(body ?: ByteArray(0).toRequestBody(null)).build()
                "POST" -> builder.post(body ?: ByteArray(0).toRequestBody(null)).build()
                "DELETE" -> builder.delete().build()
                else -> builder.method(method, body).build()
            }
        }

        // 阿里云 OSS V1 Header 签名
        val gmtDate = formatRfc1123Date(Date())
        val auth = buildOssV1Authorization(
            accessKeyId = config.ossAccessKeyId,
            accessKeySecret = config.ossAccessKeySecret,
            method = method,
            contentType = contentType,
            gmtDate = gmtDate,
            bucket = config.ossBucket,
            objectKey = objectKey,
            subResource = subResource
        )
        val suffix = if (subResource.isNullOrBlank()) "" else "?$subResource"
        val builder = Request.Builder()
            .url("${buildAliyunObjectUrl(objectKey)}$suffix")
            .header("Date", gmtDate)
            .header("Authorization", auth)
        if (contentType.isNotBlank()) {
            builder.header("Content-Type", contentType)
        }
        return when (method) {
            "PUT" -> builder.put(body ?: ByteArray(0).toRequestBody(null)).build()
            "POST" -> builder.post(body ?: ByteArray(0).toRequestBody(null)).build()
            "DELETE" -> builder.delete().build()
            else -> builder.method(method, body).build()
        }
    }

    private suspend fun <T> executeCancellable(
        request: Request,
        handle: (okhttp3.Response) -> T
    ): T {
        val call = httpClient.newCall(request)
        val job = coroutineContext[kotlinx.coroutines.Job]
        val disposable = job?.invokeOnCompletion { cause ->
            if (cause != null) call.cancel()
        }
        try {
            return call.execute().use(handle)
        } finally {
            disposable?.dispose()
        }
    }

    private fun generateObjectKey(ext: String): String {
        val dayPrefix = SimpleDateFormat("yyyyMMdd", Locale.US).apply {
            timeZone = TimeZone.getTimeZone("UTC")
        }.format(Date())
        return buildString {
            append("gua/")
            append(dayPrefix)
            append("/")
            append(UUID.randomUUID().toString().replace("-", "").take(12))
            if (ext.isNotBlank() && ext.length <= 8) {
                append(".")
                append(ext)
            }
        }
    }

    private fun buildAliyunObjectUrl(objectKey: String): String {
        val endpointHost = stripHost(config.ossEndpoint)
        val requestHost = if (config.ossSigningHost.isNotBlank()) {
            endpointHost
        } else {
            "${config.ossBucket}.$endpointHost"
        }
        return "https://$requestHost/$objectKey"
    }

    private fun buildPublicUrl(objectKey: String): String {
        if (config.ossPublicBaseUrl.isNotBlank()) {
            return "${config.ossPublicBaseUrl.trimEnd('/')}/$objectKey"
        }
        return if (config.isS3Compatible) {
            "https://${stripHost(config.ossEndpoint)}/${config.ossBucket}/$objectKey"
        } else {
            buildAliyunObjectUrl(objectKey)
        }
    }

    private class NoSuchUploadException : IOException("NoSuchUpload")

    companion object {
        const val MULTIPART_THRESHOLD_BYTES: Long = 10L * 1024L * 1024L
        const val DEFAULT_CHUNK_SIZE_BYTES: Long = 5L * 1024L * 1024L
        private const val MAX_OSS_PARTS: Long = 10_000L
        private const val UPLOAD_CONCURRENCY: Int = 3
        private const val PART_MAX_RETRIES: Int = 3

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
                    "<Part><PartNumber>$partNum</PartNumber><ETag>$normalized</ETag></Part>"
                }
            return "<CompleteMultipartUpload>$partsXml</CompleteMultipartUpload>"
        }

        fun resolveFileKind(mime: String, ext: String): String = when {
            mime.equals("image/gif", ignoreCase = true) || ext == "gif" -> FileKinds.GIF
            mime.startsWith("image/", ignoreCase = true) -> FileKinds.IMAGE
            mime.startsWith("video/", ignoreCase = true) -> FileKinds.VIDEO
            else -> FileKinds.FILE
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

        /**
         * 标准 AWS S3 / Cloudflare R2 SigV4 预签名 URL（支持 ESA 透传改写回源 Host）
         */
        internal fun buildS3SigV4PresignedUrl(
            method: String,
            endpoint: String,
            bucket: String,
            objectKey: String,
            accessKeyId: String,
            accessKeySecret: String,
            region: String = "auto",
            signingHost: String = "",
            subResource: String? = null,
            expiresInSec: Long = 3600L,
            now: Date = Date()
        ): String {
            val requestHost = stripHost(endpoint)
            val signHost = stripHost(signingHost.ifBlank { requestHost }).lowercase(Locale.US)
            val resolvedRegion = region.ifBlank { "auto" }

            val dateStamp = SimpleDateFormat("yyyyMMdd", Locale.US).apply {
                timeZone = TimeZone.getTimeZone("UTC")
            }.format(now)
            val amzDate = SimpleDateFormat("yyyyMMdd'T'HHmmss'Z'", Locale.US).apply {
                timeZone = TimeZone.getTimeZone("UTC")
            }.format(now)
            val credentialScope = "$dateStamp/$resolvedRegion/s3/aws4_request"

            val canonicalUri = "/${encodeS3Path(bucket)}/${encodeS3Path(objectKey)}"

            val queryPairs = mutableListOf(
                "X-Amz-Algorithm" to "AWS4-HMAC-SHA256",
                "X-Amz-Credential" to "$accessKeyId/$credentialScope",
                "X-Amz-Date" to amzDate,
                "X-Amz-Expires" to expiresInSec.toString(),
                "X-Amz-SignedHeaders" to "host"
            )
            if (!subResource.isNullOrBlank()) {
                for (part in subResource.split('&')) {
                    if (part.isEmpty()) continue
                    val eqIdx = part.indexOf('=')
                    if (eqIdx == -1) {
                        queryPairs += part to ""
                    } else {
                        queryPairs += part.substring(0, eqIdx) to part.substring(eqIdx + 1)
                    }
                }
            }

            val canonicalQuery = queryPairs
                .map { (k, v) -> encodeRfc3986(k) to encodeRfc3986(v) }
                .sortedWith(compareBy<Pair<String, String>> { it.first }.thenBy { it.second })
                .joinToString("&") { (k, v) -> "$k=$v" }

            val canonicalHeaders = "host:$signHost\n"
            val canonicalRequest = listOf(
                method,
                canonicalUri,
                canonicalQuery,
                canonicalHeaders,
                "host",
                "UNSIGNED-PAYLOAD"
            ).joinToString("\n")

            val hashedRequest = sha256Hex(canonicalRequest)
            val stringToSign = listOf(
                "AWS4-HMAC-SHA256",
                amzDate,
                credentialScope,
                hashedRequest
            ).joinToString("\n")

            val kDate = hmacSha256("AWS4$accessKeySecret".toByteArray(StandardCharsets.UTF_8), dateStamp)
            val kRegion = hmacSha256(kDate, resolvedRegion)
            val kService = hmacSha256(kRegion, "s3")
            val kSigning = hmacSha256(kService, "aws4_request")
            val signature = toHex(hmacSha256(kSigning, stringToSign))

            return "https://$requestHost$canonicalUri?$canonicalQuery&X-Amz-Signature=$signature"
        }

        private fun stripHost(endpoint: String): String =
            endpoint.removePrefix("https://").removePrefix("http://").trimEnd('/')

        private fun encodeRfc3986(value: String): String {
            val bytes = value.toByteArray(StandardCharsets.UTF_8)
            val out = StringBuilder(bytes.size)
            for (b in bytes) {
                val c = b.toInt() and 0xFF
                val isUnreserved = (c in 'A'.code..'Z'.code) ||
                    (c in 'a'.code..'z'.code) ||
                    (c in '0'.code..'9'.code) ||
                    c == '-'.code || c == '_'.code || c == '.'.code || c == '~'.code
                if (isUnreserved) {
                    out.append(c.toChar())
                } else {
                    out.append('%')
                    out.append(String.format(Locale.US, "%02X", c))
                }
            }
            return out.toString()
        }

        private fun encodeS3Path(path: String): String =
            path.split('/').joinToString("/") { encodeRfc3986(it) }

        private fun sha256Hex(input: String): String =
            toHex(MessageDigest.getInstance("SHA-256").digest(input.toByteArray(StandardCharsets.UTF_8)))

        private fun hmacSha256(key: ByteArray, data: String): ByteArray {
            val mac = Mac.getInstance("HmacSHA256")
            mac.init(SecretKeySpec(key, "HmacSHA256"))
            return mac.doFinal(data.toByteArray(StandardCharsets.UTF_8))
        }

        private fun toHex(bytes: ByteArray): String =
            bytes.joinToString("") { String.format(Locale.US, "%02x", it) }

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
    }
}
