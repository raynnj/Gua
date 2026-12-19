import Foundation

public enum TextSegment: Sendable, Equatable, Hashable {
    case plain(String)
    case emoji(String)
}

/// Unicode / UTF-8 字节长度校验、行内 ::emoji:: 解析与弹幕类型过滤器。
public enum MessageValidator {
    public static let maxTextUtf8Bytes = 680
    public static let maxPacketBytes = 900
    public static let syncBatchMaxBytes = 880

    private static let emojiPattern = #"::([a-zA-Z0-9_-]{1,24})::"#
    private static let singleEmojiPattern = #"^::([a-zA-Z0-9_-]{1,24})::$"#

    private static let emojiRegex = try! NSRegularExpression(pattern: emojiPattern)
    private static let singleEmojiRegex = try! NSRegularExpression(pattern: singleEmojiPattern)

    public static func utf8ByteLength(_ text: String) -> Int {
        text.utf8.count
    }

    public static func isTextWithinLimit(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && utf8ByteLength(trimmed) <= maxTextUtf8Bytes
    }

    /// 安全按 UTF-8 字节上限截断，绝不劈裂多字节 Unicode 码点或表情符号。
    public static func trimToUtf8Limit(_ text: String, maxBytes: Int = maxTextUtf8Bytes) -> String {
        guard utf8ByteLength(text) > maxBytes else { return text }
        var result = ""
        result.reserveCapacity(min(text.count, maxBytes))
        var used = 0
        for scalar in text.unicodeScalars {
            let scalarBytes = scalar.utf8.count
            if used + scalarBytes > maxBytes {
                break
            }
            result.unicodeScalars.append(scalar)
            used += scalarBytes
        }
        return result
    }

    public static func extractSingleEmojiCode(
        _ text: String,
        knownCodes: Set<String>? = nil
    ) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let nsRange = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        guard let match = singleEmojiRegex.firstMatch(in: trimmed, range: nsRange),
              match.numberOfRanges >= 2,
              let codeRange = Range(match.range(at: 1), in: trimmed) else {
            return nil
        }
        let code = String(trimmed[codeRange])
        if let knownCodes, !knownCodes.contains(code) {
            return nil
        }
        return code
    }

    public static func parseTextSegments(
        _ text: String,
        knownCodes: Set<String>? = nil
    ) -> [TextSegment] {
        guard !text.isEmpty else { return [] }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = emojiRegex.matches(in: text, range: nsRange)
        var result: [TextSegment] = []
        var cursor = text.startIndex

        for match in matches {
            guard match.numberOfRanges >= 2,
                  let fullRange = Range(match.range(at: 0), in: text),
                  let codeRange = Range(match.range(at: 1), in: text) else {
                continue
            }
            let code = String(text[codeRange])
            if let knownCodes, !knownCodes.contains(code) {
                continue
            }
            if fullRange.lowerBound > cursor {
                result.append(.plain(String(text[cursor..<fullRange.lowerBound])))
            }
            result.append(.emoji(code))
            cursor = fullRange.upperBound
        }

        if cursor < text.endIndex {
            result.append(.plain(String(text[cursor..<text.endIndex])))
        }
        return result
    }

    /// 横屏弹幕严格过滤非文字消息（仅消费 text，忽略 file）。
    public static func isDanmakuEligible(_ item: ChatItem) -> Bool {
        item.type == ChatTypes.text
    }
}
