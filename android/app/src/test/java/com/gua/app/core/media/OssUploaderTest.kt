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
}
