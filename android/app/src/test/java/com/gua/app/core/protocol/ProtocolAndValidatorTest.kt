package com.gua.app.core.protocol

import com.gua.app.core.storage.LocalMessageEntity
import com.gua.app.ui.components.CustomEmojis
import com.gua.app.ui.components.PresetAvatarCatalog
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class ProtocolAndValidatorTest {

    private val codec = JsonPacketCodec()
    private val json = JsonPacketCodec.DefaultProtocolJson

    @Test
    fun utf8ByteLimit_handlesMultiByteChineseAndEmojiSafely() {
        // 每个汉字 3 字节，226 * 3 = 678 <= 680，227 * 3 = 681 > 680
        val okChinese = "中".repeat(226)
        val tooLongChinese = "中".repeat(227)
        assertTrue(MessageValidator.isTextWithinLimit(okChinese))
        assertFalse(MessageValidator.isTextWithinLimit(tooLongChinese))

        // 4 字节代理对 emoji 截断时绝不破坏代理对
        val emojis = "\uD83D\uDE02".repeat(200) // 800 bytes
        val trimmed = MessageValidator.trimToUtf8Limit(emojis, 680)
        assertEquals(680, MessageValidator.utf8ByteLength(trimmed))
        assertEquals(170, trimmed.codePointCount(0, trimmed.length))
        assertFalse(Character.isHighSurrogate(trimmed.last()))
    }

    @Test
    fun inlineEmojiParsing_andSingleEmojiEnlargement() {
        val known = CustomEmojis.KNOWN_SET

        assertEquals("heart", MessageValidator.extractSingleEmojiCode("  ::heart:: ", known))
        assertEquals("mind_blown", MessageValidator.extractSingleEmojiCode("  ::mind_blown:: ", known))
        assertNull(MessageValidator.extractSingleEmojiCode("你好::heart::", known))
        assertNull(MessageValidator.extractSingleEmojiCode("::unknown::", known))

        val segments = MessageValidator.parseTextSegments("你好::joy:: 世界::unknown::::gg::", known)
        assertEquals(
            listOf(
                TextSegment.Plain("你好"),
                TextSegment.Emoji("joy"),
                TextSegment.Plain(" 世界::unknown::"),
                TextSegment.Emoji("gg")
            ),
            segments
        )
    }

    @Test
    fun danmakuFilter_strictlyAllowsOnlyTextMessages() {
        val textMsg = ChatItem(
            id = "1", uid = "u1", ts = 1L, name = "A", avatar = 0,
            type = ChatTypes.TEXT,
            body = json.toJsonObject(TextBody("hello"))
        )
        val fileMsg = ChatItem(
            id = "2", uid = "u1", ts = 2L, name = "A", avatar = 0,
            type = ChatTypes.FILE,
            body = json.toJsonObject(
                FileBody(kind = FileKinds.IMAGE, url = "https://example.com/a.webp", fileName = "a.webp", size = 100)
            )
        )
        assertTrue(MessageValidator.isDanmakuEligible(textMsg))
        assertFalse(MessageValidator.isDanmakuEligible(fileMsg))
    }

    @Test
    fun sharedFixtures_decodeAndRoundTripCleanly() {
        val sharedRoot = resolveSharedDir()
        val fixtureFile = File(sharedRoot, "protocol-fixtures/valid_packets.json")
        assertTrue("Shared fixture file should exist at ${fixtureFile.path}", fixtureFile.exists())

        val root = Json.decodeFromString<JsonObject>(fixtureFile.readText())
        for ((name, element) in root) {
            val raw = element.toString().toByteArray(Charsets.UTF_8)
            val decoded = codec.decode(raw)
            val reEncoded = codec.encode(decoded)
            assertTrue("Fixture $name must fit within 900B", reEncoded.size <= MessageValidator.MAX_PACKET_BYTES)
            assertEquals(1, decoded.v)
        }
    }

    @Test
    fun sharedAvatarAndEmojiCatalogs_stayInSyncWithSharedManifests() {
        val sharedRoot = resolveSharedDir()

        // 1. Validate 36+ avatars match manifest and SVG files exist
        val avatarManifestFile = File(sharedRoot, "avatars/manifest.json")
        val avatarRoot = Json.decodeFromString<JsonObject>(avatarManifestFile.readText())
        val manifestAvatars: JsonArray = avatarRoot["avatars"]!!.jsonArray
        assertTrue("Must provide at least 32 avatars", manifestAvatars.size >= 32)
        assertEquals(AvatarSpec.AVATAR_COUNT, manifestAvatars.size)
        assertEquals(manifestAvatars.size, PresetAvatarCatalog.ITEMS.size)

        manifestAvatars.forEachIndexed { idx, el ->
            val obj = el.jsonObject
            val id = obj["id"]!!.jsonPrimitive.int
            val key = obj["key"]!!.jsonPrimitive.content
            val fileName = obj["file"]!!.jsonPrimitive.content
            assertEquals(idx, id)
            assertEquals(key, PresetAvatarCatalog.ITEMS[idx].key)
            assertTrue("Avatar SVG $fileName must exist", File(sharedRoot, "avatars/$fileName").exists())
        }

        // Verify LocalMessageEntity preserves avatar IDs up to 35 and clamps out-of-range IDs
        val highAvatarItem = ChatItem(
            id = "m_high", uid = "u1", ts = 10L, name = "Tester", avatar = AvatarSpec.MAX_AVATAR_ID,
            type = ChatTypes.TEXT, body = json.toJsonObject(TextBody("hi"))
        )
        assertEquals(AvatarSpec.MAX_AVATAR_ID, LocalMessageEntity.fromChatItem("r1", highAvatarItem).senderAvatar)
        assertEquals(AvatarSpec.MAX_AVATAR_ID, LocalMessageEntity.fromChatItem("r1", highAvatarItem.copy(avatar = 999)).senderAvatar)
        assertEquals(0, LocalMessageEntity.fromChatItem("r1", highAvatarItem.copy(avatar = -5)).senderAvatar)

        // 2. Validate 50+ animated WebP emojis match manifest and files exist
        val emojiManifestFile = File(sharedRoot, "emojis/manifest.json")
        val emojiRoot = Json.decodeFromString<JsonObject>(emojiManifestFile.readText())
        val manifestEmojis: JsonArray = emojiRoot["emojis"]!!.jsonArray
        assertTrue("Must provide at least 50 emojis", manifestEmojis.size >= 50)
        val manifestCodes = manifestEmojis.map { it.jsonObject["code"]!!.jsonPrimitive.content }
        assertEquals(manifestCodes, CustomEmojis.ALL_CODES)

        for (el in manifestEmojis) {
            val obj = el.jsonObject
            val fileName = obj["file"]!!.jsonPrimitive.content
            assertTrue("Emoji file $fileName must be WebP", fileName.endsWith(".webp"))
            assertTrue("Emoji asset $fileName must exist", File(sharedRoot, "emojis/$fileName").exists())
        }
    }

    @Test
    fun chatPacket_usesCleanChatDataAndFitsWorstCase900Bytes() {
        val item = ChatItem(
            id = "550e8400-e29b-41d4-a716-446655440000",
            uid = "u_12345678",
            ts = 1_765_800_000_000L,
            name = "测".repeat(16),
            avatar = AvatarSpec.MAX_AVATAR_ID,
            type = ChatTypes.TEXT,
            body = json.toJsonObject(TextBody("中".repeat(226)))
        )
        val chatData = item.toChatData()
        val dObj = json.toJsonObject(chatData)
        assertFalse("ChatData should not duplicate uid", dObj.containsKey("uid"))
        assertFalse("ChatData should not duplicate ts", dObj.containsKey("ts"))

        val packet = DcPacket(
            v = 1,
            k = PacketKinds.CHAT,
            uid = item.uid,
            ts = item.ts,
            d = dObj
        )
        val encoded = codec.encode(packet)
        assertTrue("Worst-case 680B text packet must be <= 900B, got ${encoded.size}", encoded.size <= MessageValidator.MAX_PACKET_BYTES)
    }

    @Test
    fun fitFileBodyToPacketLimit_handlesJsonEscapeExpansionLongExtAndZeroAvailFallback() {
        fun measurePacket(body: FileBody): Int {
            val chatData = ChatData(
                id = "550e8400-e29b-41d4-a716-446655440000",
                name = "测试好友",
                avatar = 5,
                type = ChatTypes.FILE,
                body = json.toJsonObject(body)
            )
            val packet = DcPacket(
                v = 1,
                k = PacketKinds.CHAT,
                uid = "u_12345678",
                ts = 1_765_800_000_000L,
                d = json.toJsonObject(chatData)
            )
            return codec.encode(packet).size
        }

        // 1) 包含大量 JSON 转义字符（引号、反斜杠）的长文件名，截断后实际 JSON 字节必须 <= 900B 且保留扩展名
        val trickyName = ("\"\\quote\\slash\"").repeat(45) + ".mp4"
        val trickyBody = FileBody(
            kind = FileKinds.VIDEO,
            url = "https://files.example.com/gua/20261221/abcdef123456.mp4",
            fileName = trickyName,
            mime = "video/mp4",
            size = 12_345_678L,
            w = 1920,
            h = 1080,
            dur = 60_000L
        )
        assertTrue(measurePacket(trickyBody) > MessageValidator.MAX_PACKET_BYTES)
        val fittedTricky = MessageValidator.fitFileBodyToPacketLimit(trickyBody, ::measurePacket)
        assertTrue(
            "Escaped filename packet must fit <= 900B, got ${measurePacket(fittedTricky)}",
            measurePacket(fittedTricky) <= MessageValidator.MAX_PACKET_BYTES
        )
        assertTrue("Short extension .mp4 should be preserved", fittedTricky.fileName.endsWith(".mp4"))

        // 2) 超长扩展名（> 16 UTF-8 bytes）不得挤占截断空间，应按普通文件名截断
        val hugeExtBody = trickyBody.copy(fileName = "clip." + "x".repeat(400))
        val fittedHugeExt = MessageValidator.fitFileBodyToPacketLimit(hugeExtBody, ::measurePacket)
        assertTrue(measurePacket(fittedHugeExt) <= MessageValidator.MAX_PACKET_BYTES)

        // 3) 极长 URL 导致剩余可用空间为 0 时，必须安全回退为 "file"（绝不反向膨胀为 48 字节）
        val hugeUrlBody = FileBody(
            kind = FileKinds.FILE,
            url = "https://files.example.com/" + "a".repeat(720),
            fileName = "verylongfilename_that_must_shrink.bin",
            mime = "application/octet-stream",
            size = 1024L
        )
        val fittedZeroAvail = MessageValidator.fitFileBodyToPacketLimit(hugeUrlBody, ::measurePacket)
        assertTrue(
            "Fallback filename must be 'file' or 'file.bin', got ${fittedZeroAvail.fileName}",
            fittedZeroAvail.fileName == "file" || fittedZeroAvail.fileName == "file.bin"
        )
        assertTrue(fittedZeroAvail.fileName.length <= "file.bin".length)

        // 4) 含 4 字节 emoji 代理对的文件名截断后不得产生孤立代理字符
        val emojiBody = trickyBody.copy(fileName = "\uD83D\uDE80".repeat(200) + ".png")
        val fittedEmoji = MessageValidator.fitFileBodyToPacketLimit(emojiBody, ::measurePacket)
        assertTrue(measurePacket(fittedEmoji) <= MessageValidator.MAX_PACKET_BYTES)
        assertTrue(fittedEmoji.fileName.endsWith(".png"))
        val stemOnly = fittedEmoji.fileName.removeSuffix(".png")
        assertFalse(stemOnly.isNotEmpty() && Character.isHighSurrogate(stemOnly.last()))
    }

    @Test
    fun codec_ignoresUnknownKeys_andHandlesNullableOrOmittedFileBodyFields() {
        val rawEnvelope = """
            {
              "v": 1,
              "k": "chat",
              "uid": "u_peer",
              "ts": 1765800000000,
              "extraTop": "ignored",
              "d": {
                "id": "m_1",
                "name": "Peer",
                "avatar": 2,
                "type": "file",
                "futureField": 123,
                "body": {
                  "kind": "file",
                  "url": "https://example.com/a.bin",
                  "fileName": "a.bin",
                  "size": 42,
                  "unknownBodyKey": true
                }
              }
            }
        """.trimIndent().toByteArray(Charsets.UTF_8)

        val decoded = codec.decode(rawEnvelope)
        assertEquals(PacketKinds.CHAT, decoded.k)
        val item = json.fromJsonObject<ChatItem>(decoded.d)
        val omittedFileBody = json.fromJsonObject<FileBody>(item.body)
        assertNull(omittedFileBody.mime)
        assertNull(omittedFileBody.w)
        assertNull(omittedFileBody.h)
        assertNull(omittedFileBody.dur)
        assertEquals("a.bin", omittedFileBody.fileName)

        // Explicit nulls for optional fields
        val explicitNullJson = """
            {"kind":"image","url":"https://example.com/b.png","fileName":"b.png","mime":null,"size":10,"w":null,"h":null,"dur":null}
        """.trimIndent()
        val parsedNulls = json.decodeFromString<FileBody>(explicitNullJson)
        assertNull(parsedNulls.mime)
        assertNull(parsedNulls.w)
        assertNull(parsedNulls.h)
        assertNull(parsedNulls.dur)
    }

    @Test
    fun mergeMessagesInOrder_deduplicatesByIdAndSortsByTsThenId() {
        fun msg(id: String, ts: Long) = ChatItem(
            id = id,
            uid = "u1",
            ts = ts,
            name = "A",
            avatar = 0,
            type = ChatTypes.TEXT,
            body = json.toJsonObject(TextBody(id))
        )

        val existing = listOf(msg("m2", 200L), msg("m4", 300L))
        val incoming = listOf(msg("m1", 100L), msg("m2", 200L), msg("m3", 200L))
        val merged = com.gua.app.ui.room.mergeMessagesInOrder(existing, incoming)
        assertEquals(listOf("m1", "m2", "m3", "m4"), merged.map { it.id })
    }

    private fun resolveSharedDir(): File =
        File("../shared").takeIf { it.exists() }
            ?: File("../../shared")
}
