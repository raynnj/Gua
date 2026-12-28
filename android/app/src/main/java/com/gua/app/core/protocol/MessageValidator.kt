package com.gua.app.core.protocol

import java.nio.charset.StandardCharsets

sealed interface TextSegment {
    data class Plain(val text: String) : TextSegment
    data class Emoji(val code: String) : TextSegment
}

/**
 * Unicode / UTF-8 字节长度校验、行内 ::emoji:: 解析与弹幕类型过滤器。
 */
object MessageValidator {
    const val MAX_TEXT_UTF8_BYTES = 680
    const val MAX_GAME_CHAT_UTF8_BYTES = 500
    const val MAX_PACKET_BYTES = 900

    val EMOJI_REGEX = Regex("::([a-zA-Z0-9_-]{1,24})::")
    private val SINGLE_EMOJI_REGEX = Regex("^::([a-zA-Z0-9_-]{1,24})::$")

    fun utf8ByteLength(text: String): Int =
        text.toByteArray(StandardCharsets.UTF_8).size

    fun isTextWithinLimit(text: String): Boolean {
        val trimmed = text.trim()
        return trimmed.isNotEmpty() && utf8ByteLength(trimmed) <= MAX_TEXT_UTF8_BYTES
    }

    fun isGameChatWithinLimit(text: String): Boolean {
        val trimmed = text.trim()
        return trimmed.isNotEmpty() && utf8ByteLength(trimmed) <= MAX_GAME_CHAT_UTF8_BYTES
    }

    /**
     * 安全按 UTF-8 字节上限截断，绝不劈裂多字节 Unicode 码点或代理对。
     */
    fun trimToUtf8Limit(text: String, maxBytes: Int = MAX_TEXT_UTF8_BYTES): String {
        if (utf8ByteLength(text) <= maxBytes) return text
        val sb = StringBuilder()
        var used = 0
        var i = 0
        while (i < text.length) {
            val cp = text.codePointAt(i)
            val charCount = Character.charCount(cp)
            val cpBytes = when {
                cp <= 0x7F -> 1
                cp <= 0x7FF -> 2
                cp <= 0xFFFF -> 3
                else -> 4
            }
            if (used + cpBytes > maxBytes) break
            sb.appendCodePoint(cp)
            used += cpBytes
            i += charCount
        }
        return sb.toString()
    }

    fun extractSingleEmojiCode(text: String, knownCodes: Set<String>? = null): String? {
        val match = SINGLE_EMOJI_REGEX.matchEntire(text.trim()) ?: return null
        val code = match.groupValues[1]
        return if (knownCodes == null || code in knownCodes) code else null
    }

    fun parseTextSegments(text: String, knownCodes: Set<String>? = null): List<TextSegment> {
        if (text.isEmpty()) return emptyList()
        val result = mutableListOf<TextSegment>()
        var cursor = 0
        for (match in EMOJI_REGEX.findAll(text)) {
            val code = match.groupValues[1]
            if (knownCodes != null && code !in knownCodes) continue
            if (match.range.first > cursor) {
                result += TextSegment.Plain(text.substring(cursor, match.range.first))
            }
            result += TextSegment.Emoji(code)
            cursor = match.range.last + 1
        }
        if (cursor < text.length) {
            result += TextSegment.Plain(text.substring(cursor))
        }
        return result
    }

    /**
     * 按实际序列化后的报文体积（<= MAX_PACKET_BYTES）安全截断附件文件名：
     * - 后缀原始 UTF-8 字节限制 <= 16 B
     * - 按 Unicode 码点边界收缩主文件名，每次用实测序列化字节数校验（覆盖 JSON 转义膨胀）
     * - 若主文件名缩空后仍超限，回退 "file" + ext -> "file"，绝不反向放大
     */
    fun fitFileBodyToPacketLimit(
        fileBody: FileBody,
        measurePacketBytes: (FileBody) -> Int
    ): FileBody {
        if (measurePacketBytes(fileBody) <= MAX_PACKET_BYTES) return fileBody

        val rawName = fileBody.fileName
        val dotIdx = rawName.lastIndexOf('.')
        val rawExt = if (dotIdx > 0 && dotIdx < rawName.lastIndex) {
            rawName.substring(dotIdx)
        } else {
            ""
        }
        val ext = if (rawExt.isNotEmpty() && utf8ByteLength(rawExt) <= 16) rawExt else ""
        val stem = if (ext.isNotEmpty()) rawName.substring(0, dotIdx) else rawName

        val boundaries = buildList {
            add(0)
            var idx = 0
            while (idx < stem.length) {
                idx += Character.charCount(stem.codePointAt(idx))
                add(idx)
            }
        }

        var lo = 1
        var hi = boundaries.lastIndex
        var bestBoundaryIdx = 0
        while (lo <= hi) {
            val mid = (lo + hi) ushr 1
            val candidateName = stem.substring(0, boundaries[mid]) + ext
            val candidate = fileBody.copy(fileName = candidateName)
            if (measurePacketBytes(candidate) <= MAX_PACKET_BYTES) {
                bestBoundaryIdx = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }

        if (bestBoundaryIdx > 0) {
            val fittedName = stem.substring(0, boundaries[bestBoundaryIdx]) + ext
            if (fittedName.isNotBlank()) {
                return fileBody.copy(fileName = fittedName)
            }
        }

        if (ext.isNotEmpty()) {
            val fallbackWithExt = fileBody.copy(fileName = "file$ext")
            if (measurePacketBytes(fallbackWithExt) <= MAX_PACKET_BYTES) {
                return fallbackWithExt
            }
        }

        return fileBody.copy(fileName = "file")
    }

    /**
     * 横屏弹幕严格过滤非文字消息（仅消费 text，忽略 file）。
     */
    fun isDanmakuEligible(item: ChatItem): Boolean = item.type == ChatTypes.TEXT
}
