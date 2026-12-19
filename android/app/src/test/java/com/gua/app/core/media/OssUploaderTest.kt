package com.gua.app.core.media

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.charset.StandardCharsets
import java.util.Base64
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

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
    fun `buildOssV1Authorization signs multipart subResource accurately`() {
        val gmtDate = "Thu, 17 Dec 2026 02:30:00 GMT"
        val auth = OssUploader.buildOssV1Authorization(
            accessKeyId = "AK_TEST",
            accessKeySecret = "SK_SECRET_123",
            method = "PUT",
            contentType = "application/octet-stream",
            gmtDate = gmtDate,
            bucket = "my-bucket",
            objectKey = "gua/20261217/clip.mp4",
            subResource = "partNumber=2&uploadId=UID_999"
        )

        val expectedStringToSign =
            "PUT\n\napplication/octet-stream\n$gmtDate\n/my-bucket/gua/20261217/clip.mp4?partNumber=2&uploadId=UID_999"
        val mac = Mac.getInstance("HmacSHA1")
        mac.init(SecretKeySpec("SK_SECRET_123".toByteArray(StandardCharsets.UTF_8), "HmacSHA1"))
        val expectedSig = Base64.getEncoder()
            .encodeToString(mac.doFinal(expectedStringToSign.toByteArray(StandardCharsets.UTF_8)))

        assertEquals("OSS AK_TEST:$expectedSig", auth)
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
    fun `resolveSignedGetUrl signs private bucket URLs with 30-min quantized expiry and ignores external URLs`() {
        val cfg = com.gua.app.config.CloudConfig(
            artcAppId = "",
            artcAppKey = "",
            livePushDomain = "",
            livePlayDomain = "",
            liveAppName = "gua",
            liveAuthKey = "",
            ossEndpoint = "https://oss-cn-shanghai.aliyuncs.com",
            ossBucket = "misc-raynnj",
            ossAccessKeyId = "AK_TEST",
            ossAccessKeySecret = "SK_SECRET_123",
            ossPublicBaseUrl = "https://files.raynnj.top"
        )
        val uploader = OssUploader(cfg)
        val nowSec = 1765980000L
        val expectedExpires = ((nowSec / 1800L) + 2L) * 1800L

        val rawDefault = "https://misc-raynnj.oss-cn-shanghai.aliyuncs.com/gua/20261217/pic.png"
        val signedDefault = uploader.resolveSignedGetUrl(rawDefault, nowSec)
        val mac = Mac.getInstance("HmacSHA1")
        mac.init(SecretKeySpec("SK_SECRET_123".toByteArray(StandardCharsets.UTF_8), "HmacSHA1"))
        val expectedSig = Base64.getEncoder()
            .encodeToString(
                mac.doFinal("GET\n\n\n$expectedExpires\n/misc-raynnj/gua/20261217/pic.png".toByteArray(StandardCharsets.UTF_8))
            )
        val encSig = java.net.URLEncoder.encode(expectedSig, "UTF-8").replace("+", "%20")

        assertEquals(
            "$rawDefault?OSSAccessKeyId=AK_TEST&Expires=$expectedExpires&Signature=$encSig",
            signedDefault
        )
        // Custom public base domain preserves host while signing canonical bucket/objectKey
        val rawCustom = "https://files.raynnj.top/gua/20261217/pic.png"
        val signedCustom = uploader.resolveSignedGetUrl(rawCustom, nowSec)
        assertEquals(
            "$rawCustom?OSSAccessKeyId=AK_TEST&Expires=$expectedExpires&Signature=$encSig",
            signedCustom
        )
        // Already signed or external URLs stay untouched
        assertEquals(signedDefault, uploader.resolveSignedGetUrl(signedDefault, nowSec))
        assertEquals("https://example.com/other.png", uploader.resolveSignedGetUrl("https://example.com/other.png", nowSec))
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
}
