import Foundation
import XCTest
@testable import GuaCore

final class ProtocolAndValidatorTests: XCTestCase {
    private let codec = JsonPacketCodec()

    func testUtf8ByteLimitHandlesMultiByteChineseAndEmojiSafely() {
        // 每个汉字 3 字节，226 * 3 = 678 <= 680，227 * 3 = 681 > 680
        let okChinese = String(repeating: "中", count: 226)
        let tooLongChinese = String(repeating: "中", count: 227)
        XCTAssertTrue(MessageValidator.isTextWithinLimit(okChinese))
        XCTAssertFalse(MessageValidator.isTextWithinLimit(tooLongChinese))

        // 4 字节 Unicode 表情截断时绝不劈裂码点
        let emojis = String(repeating: "😂", count: 200) // 800 bytes
        let trimmed = MessageValidator.trimToUtf8Limit(emojis, maxBytes: 680)
        XCTAssertEqual(MessageValidator.utf8ByteLength(trimmed), 680)
        XCTAssertEqual(trimmed.unicodeScalars.count, 170)
    }

    func testInlineEmojiParsingAndSingleEmojiEnlargement() {
        let known = CustomEmojis.knownSet

        XCTAssertEqual(MessageValidator.extractSingleEmojiCode("  ::heart:: ", knownCodes: known), "heart")
        XCTAssertEqual(MessageValidator.extractSingleEmojiCode("  ::mind_blown:: ", knownCodes: known), "mind_blown")
        XCTAssertNil(MessageValidator.extractSingleEmojiCode("你好::heart::", knownCodes: known))
        XCTAssertNil(MessageValidator.extractSingleEmojiCode("::unknown::", knownCodes: known))

        let segments = MessageValidator.parseTextSegments("你好::joy:: 世界::unknown::::gg::", knownCodes: known)
        XCTAssertEqual(
            segments,
            [
                .plain("你好"),
                .emoji("joy"),
                .plain(" 世界::unknown::"),
                .emoji("gg")
            ]
        )
    }

    func testDanmakuFilterStrictlyAllowsOnlyTextMessages() throws {
        let textMsg = ChatItem(
            id: "1",
            uid: "u1",
            ts: 1,
            name: "A",
            avatar: 0,
            type: ChatTypes.text,
            body: try ProtocolJSON.toJSONObject(TextBody(text: "hello"))
        )
        let fileMsg = ChatItem(
            id: "2",
            uid: "u1",
            ts: 2,
            name: "A",
            avatar: 0,
            type: ChatTypes.file,
            body: try ProtocolJSON.toJSONObject(
                FileBody(kind: FileKinds.image, url: "https://example.com/a.webp", fileName: "a.webp", size: 100)
            )
        )
        XCTAssertTrue(MessageValidator.isDanmakuEligible(textMsg))
        XCTAssertFalse(MessageValidator.isDanmakuEligible(fileMsg))
    }

    func testSharedFixturesDecodeAndRoundTripCleanly() throws {
        let sharedDir = try resolveSharedDir()
        let fixtureUrl = sharedDir.appendingPathComponent("protocol-fixtures/valid_packets.json")
        let data = try Data(contentsOf: fixtureUrl)
        let root = try JSONDecoder().decode([String: JSONValue].self, from: data)

        XCTAssertFalse(root.isEmpty)
        for (name, element) in root {
            let raw = try ProtocolJSON.makeEncoder().encode(element)
            let decoded = try codec.decode(raw)
            let reEncoded = try codec.encode(decoded)
            XCTAssertLessThanOrEqual(
                reEncoded.count,
                MessageValidator.maxPacketBytes,
                "Fixture \(name) must fit within 900B"
            )
            XCTAssertEqual(decoded.v, 1)
        }
    }

    func testSharedAvatarAndEmojiCatalogsStayInSyncWithSharedManifests() throws {
        let sharedDir = try resolveSharedDir()

        // 1. Validate 36 avatars match manifest and SVG files exist
        struct AvatarManifest: Decodable {
            struct Entry: Decodable {
                let id: Int
                let key: String
                let file: String
            }
            let avatars: [Entry]
        }
        let avatarManifestUrl = sharedDir.appendingPathComponent("avatars/manifest.json")
        let avatarManifest = try JSONDecoder().decode(AvatarManifest.self, from: Data(contentsOf: avatarManifestUrl))
        XCTAssertEqual(avatarManifest.avatars.count, AvatarSpec.avatarCount)
        XCTAssertEqual(avatarManifest.avatars.count, PresetAvatarCatalog.items.count)

        for (idx, entry) in avatarManifest.avatars.enumerated() {
            XCTAssertEqual(entry.id, idx)
            XCTAssertEqual(entry.key, PresetAvatarCatalog.items[idx].key)
            let svgUrl = sharedDir.appendingPathComponent("avatars/\(entry.file)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: svgUrl.path), "Missing \(entry.file)")
        }

        // 2. Validate 68 animated WebP emojis match manifest and files exist
        struct EmojiManifest: Decodable {
            struct Entry: Decodable {
                let code: String
                let file: String
            }
            let emojis: [Entry]
        }
        let emojiManifestUrl = sharedDir.appendingPathComponent("emojis/manifest.json")
        let emojiManifest = try JSONDecoder().decode(EmojiManifest.self, from: Data(contentsOf: emojiManifestUrl))
        XCTAssertEqual(emojiManifest.emojis.map(\.code), CustomEmojis.allCodes)
        for entry in emojiManifest.emojis {
            XCTAssertTrue(entry.file.hasSuffix(".webp"))
            let fileUrl = sharedDir.appendingPathComponent("emojis/\(entry.file)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: fileUrl.path), "Missing \(entry.file)")
        }
    }

    func testChatPacketUsesCleanChatDataAndFitsWorstCase900Bytes() throws {
        let item = ChatItem(
            id: "550e8400-e29b-41d4-a716-446655440000",
            uid: "u_12345678",
            ts: 1_765_800_000_000,
            name: String(repeating: "测", count: 16),
            avatar: AvatarSpec.maxAvatarId,
            type: ChatTypes.text,
            body: try ProtocolJSON.toJSONObject(TextBody(text: String(repeating: "中", count: 226)))
        )
        let dObj = try ProtocolJSON.toJSONObject(item.toChatData())
        XCTAssertNil(dObj["uid"], "ChatData must not duplicate uid")
        XCTAssertNil(dObj["ts"], "ChatData must not duplicate ts")

        let packet = DcPacket(
            v: 1,
            k: PacketKinds.chat,
            uid: item.uid,
            ts: item.ts,
            d: dObj
        )
        let encoded = try codec.encode(packet)
        XCTAssertLessThanOrEqual(
            encoded.count,
            MessageValidator.maxPacketBytes,
            "Worst-case 680B text packet must fit <= 900B, got \(encoded.count)"
        )
    }

    private func resolveSharedDir() throws -> URL {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<8 {
            let candidate = dir.appendingPathComponent("shared")
            let marker = candidate.appendingPathComponent("avatars/manifest.json")
            if FileManager.default.fileExists(atPath: marker.path) {
                return candidate
            }
            dir = dir.deletingLastPathComponent()
        }
        throw NSError(domain: "GuaCoreTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "shared directory not found"])
    }
}
