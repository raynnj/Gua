package com.gua.app.core.media

import com.gua.app.config.CloudConfig
import kotlinx.coroutines.launch
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.charset.StandardCharsets

class OssUploaderTest {

    @Test
    fun `computeChunkSize uses 5MB up to 50GB and scales up beyond 50GB`() {
        assertEquals(
            OssUploader.DEFAULT_CHUNK_SIZE_BYTES,
            OssUploader.computeChunkSize(20L * 1024L * 1024L)
        )
        assertEquals(
            OssUploader.DEFAULT_CHUNK_SIZE_BYTES,
            OssUploader.computeChunkSize(45L * 1024L * 1024L * 1024L)
        )
        val size80Gb = 80L * 1024L * 1024L * 1024L
        val chunk = OssUploader.computeChunkSize(size80Gb)
        assertTrue(chunk > OssUploader.DEFAULT_CHUNK_SIZE_BYTES)
        val partCount = (size80Gb + chunk - 1) / chunk
        assertTrue(partCount <= 10_000L)
    }

    @Test
    fun `extractUploadIdFromXml and buildCompleteMultipartXml sort parts cleanly`() {
        val xml =
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?><InitiateMultipartUploadResult><UploadId>0004B9894A22E5B1</UploadId></InitiateMultipartUploadResult>"
        assertEquals("0004B9894A22E5B1", OssUploader.extractUploadIdFromXml(xml))

        val completeXml = OssUploader.buildCompleteMultipartXml(
            mapOf(
                3 to "CCC",
                1 to "\"AAA\"",
                2 to "BBB"
            )
        )
        assertEquals(
            "<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>\"AAA\"</ETag></Part><Part><PartNumber>2</PartNumber><ETag>\"BBB\"</ETag></Part><Part><PartNumber>3</PartNumber><ETag>\"CCC\"</ETag></Part></CompleteMultipartUpload>",
            completeXml
        )
    }

    @Test
    fun `resolveSignedGetUrl signs ESA storage URLs with 30-min quantized expiry and ignores external URLs`() {
        val cfg = CloudConfig(
            apiBaseUrl = "https://app.example.com/gua",
            appToken = "test-app-token"
        )
        val uploader = OssUploader(cfg)
        val rawUrl = "https://app.example.com/gua/storage/20261226/a1b2c3d4e5f6.webp"
        val signed = uploader.resolveSignedGetUrl(rawUrl, nowSec = 1766705400L)
        assertEquals(
            "$rawUrl?exp=1766709000&sig=a7a99eb36e81a4308403d1bb974c9fe698b4deca392cc3633153c61abda01670",
            signed
        )
        assertEquals(signed, uploader.resolveSignedGetUrl(signed, nowSec = 1766705400L))
        assertEquals(
            "https://example.com/other.png",
            uploader.resolveSignedGetUrl("https://example.com/other.png", nowSec = 1766705400L)
        )
    }

    @Test
    fun `sanitizeFileExtension strips invalid chars and XML escapes ETag`() {
        assertEquals("webp", OssUploader.sanitizeFileExtension("boss.WEBP"))
        assertEquals("", OssUploader.sanitizeFileExtension("weird.a?b=1"))
        assertEquals("", OssUploader.sanitizeFileExtension("space.a b"))
        assertEquals("", OssUploader.sanitizeFileExtension("cjk.图片"))
        assertEquals("", OssUploader.sanitizeFileExtension("noext"))

        val xml = OssUploader.buildCompleteMultipartXml(mapOf(1 to "a&b<c>"))
        assertEquals(
            "<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>\"a&amp;b&lt;c&gt;\"</ETag></Part></CompleteMultipartUpload>",
            xml
        )
    }

    @Test
    fun `resolveFileKind and inferMimeType support video and image extension fallbacks`() {
        assertEquals("gif", OssUploader.resolveFileKind("image/gif", "gif"))
        assertEquals("image", OssUploader.resolveFileKind("image/webp", "webp"))
        assertEquals("video", OssUploader.resolveFileKind("video/mp4", "mp4"))
        assertEquals("video", OssUploader.resolveFileKind("", "MOV"))
        assertEquals("video", OssUploader.resolveFileKind("application/octet-stream", "mkv"))
        assertEquals("image", OssUploader.resolveFileKind("application/octet-stream", "png"))
        assertEquals("file", OssUploader.resolveFileKind("application/zip", "zip"))
        assertEquals("file", OssUploader.resolveFileKind("", "ts"))

        assertEquals("video/mp4", OssUploader.inferMimeType(null, "clip.mp4"))
        assertEquals("video/quicktime", OssUploader.inferMimeType("application/octet-stream", "clip.MOV"))
        assertEquals("video/webm", OssUploader.inferMimeType("video/webm", "clip.mp4"))
        assertEquals("image/webp", OssUploader.inferMimeType("", "shot.webp"))
        assertEquals("application/octet-stream", OssUploader.inferMimeType("", "readme.pdf"))
    }

    @Test
    fun `completeMultipart sends exact application-xml Content-Type and X-Gua-Token to storage proxy`() =
        kotlinx.coroutines.test.runTest {
            var capturedRequestLine: String? = null
            val capturedHeaders = mutableMapOf<String, String>()
            var capturedBody: String? = null

            val serverSocket = java.net.ServerSocket(0, 1, java.net.InetAddress.getByName("127.0.0.1"))
            val serverThread = Thread {
                runCatching {
                    serverSocket.accept().use { socket ->
                        val input = socket.getInputStream()
                        val headerBuf = java.io.ByteArrayOutputStream()
                        var prev3 = 0
                        var prev2 = 0
                        var prev1 = 0
                        while (true) {
                            val b = input.read()
                            if (b < 0) break
                            headerBuf.write(b)
                            if (prev3 == '\r'.code && prev2 == '\n'.code && prev1 == '\r'.code && b == '\n'.code) {
                                break
                            }
                            prev3 = prev2
                            prev2 = prev1
                            prev1 = b
                        }
                        val headerText = headerBuf.toString(StandardCharsets.UTF_8.name())
                        val lines = headerText.split("\r\n").filter { it.isNotEmpty() }
                        capturedRequestLine = lines.firstOrNull()
                        for (line in lines.drop(1)) {
                            val colon = line.indexOf(':')
                            if (colon > 0) {
                                val k = line.substring(0, colon).trim().lowercase(java.util.Locale.US)
                                val v = line.substring(colon + 1).trim()
                                capturedHeaders[k] = v
                            }
                        }
                        val contentLen = capturedHeaders["content-length"]?.toIntOrNull() ?: 0
                        val bodyBytes = ByteArray(contentLen)
                        var offset = 0
                        while (offset < contentLen) {
                            val r = input.read(bodyBytes, offset, contentLen - offset)
                            if (r <= 0) break
                            offset += r
                        }
                        capturedBody = String(bodyBytes, 0, offset, StandardCharsets.UTF_8)

                        val respXml = "<CompleteMultipartUploadResult/>"
                        val respBytes = respXml.toByteArray(StandardCharsets.UTF_8)
                        val resp = buildString {
                            append("HTTP/1.1 200 OK\r\n")
                            append("Content-Type: application/xml\r\n")
                            append("Content-Length: ${respBytes.size}\r\n")
                            append("Connection: close\r\n\r\n")
                        }
                        socket.getOutputStream().apply {
                            write(resp.toByteArray(StandardCharsets.US_ASCII))
                            write(respBytes)
                            flush()
                        }
                    }
                }
            }.apply { start() }

            try {
                val cfg = CloudConfig(
                    apiBaseUrl = "  https://app.example.com/gua/  ",
                    appToken = "token-mock-123"
                )
                val uploader = OssUploader(
                    config = cfg,
                    baseUrlOverride = "http://127.0.0.1:${serverSocket.localPort}/gua"
                )

                val storagePath = "20261221/video.mp4"
                val uploadId = "UP_12345"
                uploader.completeMultipart(
                    storagePath = storagePath,
                    uploadId = uploadId,
                    completedParts = mapOf(2 to "ETAG2", 1 to "\"ETAG1\"")
                )
                serverThread.join(3_000L)

                assertEquals("POST /gua/storage/$storagePath?uploadId=$uploadId HTTP/1.1", capturedRequestLine)
                // 关键断言：OkHttp 4 不得自动追加 "; charset=utf-8"
                assertEquals("application/xml", capturedHeaders["content-type"])
                assertEquals("token-mock-123", capturedHeaders["x-gua-token"])
                assertEquals(
                    "<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>\"ETAG1\"</ETag></Part><Part><PartNumber>2</PartNumber><ETag>\"ETAG2\"</ETag></Part></CompleteMultipartUpload>",
                    capturedBody
                )
            } finally {
                runCatching { serverSocket.close() }
                serverThread.join(1_000L)
            }
        }

    @Test
    fun `executeCancellable propagates CancellationException rather than IOException when job is cancelled`() =
        kotlinx.coroutines.runBlocking {
            val accepted = java.util.concurrent.CountDownLatch(1)
            val releaseServer = java.util.concurrent.CountDownLatch(1)
            val serverSocket = java.net.ServerSocket(0, 1, java.net.InetAddress.getByName("127.0.0.1"))
            val serverThread = Thread {
                runCatching {
                    serverSocket.accept().use { _ ->
                        accepted.countDown()
                        releaseServer.await(5, java.util.concurrent.TimeUnit.SECONDS)
                    }
                }
            }.apply { start() }

            try {
                val cfg = CloudConfig(
                    apiBaseUrl = "https://app.example.com/gua",
                    appToken = "token-mock-123"
                )
                val uploader = OssUploader(
                    config = cfg,
                    baseUrlOverride = "http://127.0.0.1:${serverSocket.localPort}/gua"
                )

                var caughtError: Throwable? = null
                val job = launch(kotlinx.coroutines.Dispatchers.IO) {
                    try {
                        uploader.initiateMultipart("20261221/cancel.bin", "application/octet-stream")
                    } catch (t: Throwable) {
                        caughtError = t
                        throw t
                    }
                }

                assertTrue("Server should accept connection", accepted.await(3, java.util.concurrent.TimeUnit.SECONDS))
                job.cancel()
                job.join()

                assertTrue(
                    "Cancelled HTTP request must propagate CancellationException, got $caughtError",
                    caughtError is kotlinx.coroutines.CancellationException
                )
            } finally {
                releaseServer.countDown()
                runCatching { serverSocket.close() }
                serverThread.join(1_000L)
            }
        }
}
