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
    fun `buildS3SigV4PresignedUrl matches Web cross-platform vector with ESA signingHost rewrite`() {
        val fixedUtc = java.util.Calendar.getInstance(java.util.TimeZone.getTimeZone("UTC")).apply {
            clear()
            set(2026, java.util.Calendar.DECEMBER, 17, 3, 0, 0)
        }.time

        val esaPartUrl = OssUploader.buildS3SigV4PresignedUrl(
            method = "PUT",
            endpoint = "https://upload.raynnj.top",
            bucket = "gua-media",
            objectKey = "gua/20261217/abc123.mp4",
            accessKeyId = "R2_AK_TEST",
            accessKeySecret = "R2_SK_SECRET_456",
            region = "auto",
            signingHost = "acc123.r2.cloudflarestorage.com",
            subResource = "partNumber=2&uploadId=UID/999+==",
            expiresInSec = 3600L,
            now = fixedUtc
        )

        assertTrue(esaPartUrl.startsWith("https://upload.raynnj.top/gua-media/gua/20261217/abc123.mp4?"))
        assertTrue(esaPartUrl.contains("X-Amz-SignedHeaders=host"))
        assertTrue(esaPartUrl.contains("uploadId=UID%2F999%2B%3D%3D"))
        assertTrue(
            "Expected exact cross-platform SigV4 signature matching Web",
            esaPartUrl.endsWith("&X-Amz-Signature=382d8c9d145432c3e6f8323943afefff2493b9f9db553f44a0570f7d14e6120a")
        )

        // Direct R2 initiate multipart (no signingHost override)
        val directInitUrl = OssUploader.buildS3SigV4PresignedUrl(
            method = "POST",
            endpoint = "https://acc123.r2.cloudflarestorage.com",
            bucket = "gua-media",
            objectKey = "gua/20261217/abc123.mp4",
            accessKeyId = "R2_AK_TEST",
            accessKeySecret = "R2_SK_SECRET_456",
            region = "auto",
            signingHost = "",
            subResource = "uploads",
            expiresInSec = 3600L,
            now = fixedUtc
        )
        assertTrue(directInitUrl.startsWith("https://acc123.r2.cloudflarestorage.com/gua-media/gua/20261217/abc123.mp4?"))
        assertTrue(directInitUrl.contains("&uploads=&X-Amz-Signature="))
    }
}
