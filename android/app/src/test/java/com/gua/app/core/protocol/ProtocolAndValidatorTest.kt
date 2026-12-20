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

    private fun resolveSharedDir(): File =
        File("../shared").takeIf { it.exists() }
            ?: File("../../shared")
}
