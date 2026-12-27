package com.gua.app.core.network

import com.gua.app.config.CloudConfig
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.nio.charset.StandardCharsets
import java.util.Locale

class EdgeApiClientTest {

    @Test
    fun `EdgeMediaSigner matches specs signing md section 3 vector`() {
        val sig = EdgeMediaSigner.computeMediaSignature(
            appToken = "test-app-token",
            storagePath = "20261226/a1b2c3d4e5f6.webp",
            expSec = 1766709000L
        )
        assertEquals(
            "a7a99eb36e81a4308403d1bb974c9fe698b4deca392cc3633153c61abda01670",
            sig
        )

        val cfg = CloudConfig(
            apiBaseUrl = "https://app.example.com/gua/",
            appToken = "test-app-token"
        )
        val raw = "https://app.example.com/gua/storage/20261226/a1b2c3d4e5f6.webp"
        // nowSec = 1766705400 -> ((1766705400 / 1800) + 2) * 1800 = 1766709000
        val signed = EdgeMediaSigner.resolveSignedMediaUrl(cfg, raw, nowSec = 1766705400L)
        assertEquals(
            "$raw?exp=1766709000&sig=a7a99eb36e81a4308403d1bb974c9fe698b4deca392cc3633153c61abda01670",
            signed
        )
        // Same 30-min window keeps URL stable for cache hits
        assertEquals(signed, EdgeMediaSigner.resolveSignedMediaUrl(cfg, raw, nowSec = 1766705999L))
        // Already signed or external URLs stay untouched
        assertEquals(signed, EdgeMediaSigner.resolveSignedMediaUrl(cfg, signed, nowSec = 1766705400L))
        assertEquals(
            "https://other.example.com/gua/storage/20261226/a1b2c3d4e5f6.webp",
            EdgeMediaSigner.resolveSignedMediaUrl(
                cfg,
                "https://other.example.com/gua/storage/20261226/a1b2c3d4e5f6.webp",
                nowSec = 1766705400L
            )
        )
    }

    @Test
    fun `EdgeApiClient sends X-Gua-Token and parses artc, live push, and live play responses`() = runTest {
        val capturedPaths = mutableListOf<String>()
        val capturedTokens = mutableListOf<String>()

        val responses = ArrayDeque(
            listOf(
                """{"token":"BASE64_ARTC_TOKEN","expireAt":1766793600}""",
                """{"ertmp":{"server":"rtmp://push.example.com/gua","streamKey":"u1?auth_key=abc","fullUrl":"rtmp://push.example.com/gua/u1?auth_key=abc"},"whipUrl":"https://push.example.com/gua/u1?auth_key=abc","expireAt":1766710800}""",
                """{"playUrl":"artc://play.example.com/gua/u1?auth_key=xyz","expireAt":1766710800}"""
            )
        )

        val server = ServerSocket(0, 4, InetAddress.getByName("127.0.0.1"))
        val thread = Thread {
            repeat(3) {
                runCatching {
                    server.accept().use { socket ->
                        val input = socket.getInputStream()
                        val headerBuf = ByteArrayOutputStream()
                        var p3 = 0
                        var p2 = 0
                        var p1 = 0
                        while (true) {
                            val b = input.read()
                            if (b < 0) break
                            headerBuf.write(b)
                            if (p3 == '\r'.code && p2 == '\n'.code && p1 == '\r'.code && b == '\n'.code) break
                            p3 = p2
                            p2 = p1
                            p1 = b
                        }
                        val lines = headerBuf.toString(StandardCharsets.UTF_8.name())
                            .split("\r\n")
                            .filter { it.isNotEmpty() }
                        capturedPaths += lines.first().split(" ")[1]
                        val headers = mutableMapOf<String, String>()
                        for (line in lines.drop(1)) {
                            val idx = line.indexOf(':')
                            if (idx > 0) {
                                headers[line.substring(0, idx).trim().lowercase(Locale.US)] =
                                    line.substring(idx + 1).trim()
                            }
                        }
                        capturedTokens += headers["x-gua-token"].orEmpty()
                        val len = headers["content-length"]?.toIntOrNull() ?: 0
                        if (len > 0) input.readNBytes(len)

                        val bodyBytes = responses.removeFirst().toByteArray(StandardCharsets.UTF_8)
                        val respHead = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ${bodyBytes.size}\r\nConnection: close\r\n\r\n"
                        socket.getOutputStream().apply {
                            write(respHead.toByteArray(StandardCharsets.US_ASCII))
                            write(bodyBytes)
                            flush()
                        }
                    }
                }
            }
        }.apply { start() }

        try {
            val client = EdgeApiClient(
                CloudConfig(
                    apiBaseUrl = "http://127.0.0.1:${server.localPort}/gua",
                    appToken = "secret-shared-token"
                )
            )
            val artc = client.fetchArtcToken("room_1", "u1").getOrThrow()
            assertEquals("BASE64_ARTC_TOKEN", artc)

            val push = client.fetchLivePushCredentials("u1").getOrThrow()
            assertEquals("rtmp://push.example.com/gua", push.ertmp.server)
            assertEquals("u1?auth_key=abc", push.ertmp.streamKey)
            assertEquals("https://push.example.com/gua/u1?auth_key=abc", push.whipUrl)

            val play = client.fetchLivePlayUrl("u1").getOrThrow()
            assertEquals("artc://play.example.com/gua/u1?auth_key=xyz", play)

            thread.join(3_000L)
            assertEquals(
                listOf("/gua/api/artc/token", "/gua/api/live/push", "/gua/api/live/play"),
                capturedPaths
            )
            assertTrue(capturedTokens.all { it == "secret-shared-token" })
        } finally {
            runCatching { server.close() }
            thread.join(1_000L)
        }
    }

    @Test
    fun `EdgeApiClient rejects blank credentials payloads and nickname truncation preserves surrogate pairs`() = runTest {
        val responses = ArrayDeque(
            listOf(
                """{"token":"   ","expireAt":1766793600}""",
                """{"ertmp":{"server":"","streamKey":"k","fullUrl":"f"},"whipUrl":"https://w"}""",
                """{"playUrl":""}"""
            )
        )
        val server = ServerSocket(0, 4, InetAddress.getByName("127.0.0.1"))
        val thread = Thread {
            repeat(3) {
                runCatching {
                    server.accept().use { socket ->
                        val input = socket.getInputStream()
                        val headerBuf = ByteArrayOutputStream()
                        var p3 = 0; var p2 = 0; var p1 = 0
                        while (true) {
                            val b = input.read()
                            if (b < 0) break
                            headerBuf.write(b)
                            if (p3 == '\r'.code && p2 == '\n'.code && p1 == '\r'.code && b == '\n'.code) break
                            p3 = p2; p2 = p1; p1 = b
                        }
                        val lines = headerBuf.toString(StandardCharsets.UTF_8.name()).split("\r\n")
                        val len = lines.drop(1)
                            .firstOrNull { it.lowercase(Locale.US).startsWith("content-length:") }
                            ?.substringAfter(':')?.trim()?.toIntOrNull() ?: 0
                        if (len > 0) input.readNBytes(len)
                        val bodyBytes = responses.removeFirst().toByteArray(StandardCharsets.UTF_8)
                        val respHead = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: ${bodyBytes.size}\r\nConnection: close\r\n\r\n"
                        socket.getOutputStream().apply {
                            write(respHead.toByteArray(StandardCharsets.US_ASCII))
                            write(bodyBytes)
                            flush()
                        }
                    }
                }
            }
        }.apply { start() }

        try {
            val client = EdgeApiClient(
                CloudConfig(
                    apiBaseUrl = "http://127.0.0.1:${server.localPort}/gua",
                    appToken = "secret-shared-token"
                )
            )
            assertTrue(client.fetchArtcToken("room_1", "u1").isFailure)
            assertTrue(client.fetchLivePushCredentials("u1").isFailure)
            assertTrue(client.fetchLivePlayUrl("u1").isFailure)
            thread.join(3_000L)
        } finally {
            runCatching { server.close() }
            thread.join(1_000L)
        }

        // 15 ASCII chars + 1 supplementary Emoji (2 UTF-16 code units) must stay intact as 16 code points
        val withEmoji = "abcdefghijklmno😀extra"
        val truncated = com.gua.app.core.storage.UserPrefsRepository.truncateNicknameSafely(withEmoji, 16)
        assertEquals("abcdefghijklmno😀", truncated)
        assertTrue(truncated.none { Character.isHighSurrogate(it) && truncated.indexOf(it) == truncated.lastIndex })
    }
}
