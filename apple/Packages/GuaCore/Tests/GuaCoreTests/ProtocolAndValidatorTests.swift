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

    func testTrimToUtf8LimitPreservesZwjEmojiGraphemeClusters() {
        let family = "👨‍👩‍👧‍👦" // 25 UTF-8 bytes, 1 extended grapheme cluster
        XCTAssertEqual(MessageValidator.utf8ByteLength(family), 25)

        let text = "a\(family)b"
        XCTAssertEqual(MessageValidator.trimToUtf8Limit(text, maxBytes: 0), "")
        XCTAssertEqual(MessageValidator.trimToUtf8Limit(text, maxBytes: 20), "a")
        XCTAssertEqual(MessageValidator.trimToUtf8Limit(text, maxBytes: 26), "a\(family)")
        XCTAssertEqual(MessageValidator.trimToUtf8Limit(text, maxBytes: 27), text)
    }

    func testFitFileBodyToPacketLimitHandlesJsonEscapingAvailZeroAndLongExt() {
        func measure(_ body: FileBody) -> Int {
            guard let bodyObj = try? ProtocolJSON.toJSONObject(body) else { return Int.max }
            let chatData = ChatData(
                id: "550e8400-e29b-41d4-a716-446655440000",
                name: String(repeating: "测", count: 16),
                avatar: AvatarSpec.maxAvatarId,
                type: ChatTypes.file,
                body: bodyObj
            )
            guard let dObj = try? ProtocolJSON.toJSONObject(chatData) else { return Int.max }
            let pkt = DcPacket(v: 1, k: PacketKinds.chat, uid: "u_12345678", ts: 1_765_800_000_000, d: dObj)
            return (try? codec.encode(pkt).count) ?? Int.max
        }

        // 1) Already within limit -> unchanged
        let normal = FileBody(
            kind: FileKinds.image,
            url: "https://files.example.com/gua/20261221/abc.png",
            fileName: "screenshot.png",
            mime: "image/png",
            size: 12345,
            w: 1920,
            h: 1080
        )
        XCTAssertEqual(MessageValidator.fitFileBodyToPacketLimit(normal, measurePacketBytes: measure), normal)

        // 2) Quotes and backslashes expand 2x when JSON-escaped; must still fit <= 900B and keep .png
        let trickyName = String(repeating: "\"\\", count: 250) + ".png"
        let trickyBody = FileBody(
            kind: FileKinds.image,
            url: "https://files.example.com/gua/20261221/tricky.png",
            fileName: trickyName,
            mime: "image/png",
            size: 4096
        )
        let fittedTricky = MessageValidator.fitFileBodyToPacketLimit(trickyBody, measurePacketBytes: measure)
        XCTAssertLessThanOrEqual(measure(fittedTricky), MessageValidator.maxPacketBytes)
        XCTAssertTrue(fittedTricky.fileName.hasSuffix(".png"))

        // 3) Very long URL leaving avail == 0 for stem must fall back to "file" + ext / "file", never enlarge to 48B
        let longUrl = "https://files.example.com/gua/" + String(repeating: "a", count: 620) + "/clip.mp4"
        let tightBody = FileBody(
            kind: FileKinds.video,
            url: longUrl,
            fileName: String(repeating: "中", count: 80) + ".mp4",
            mime: "video/mp4",
            size: 9_999_999,
            w: 1920,
            h: 1080,
            dur: 60_000
        )
        let fittedTight = MessageValidator.fitFileBodyToPacketLimit(tightBody, measurePacketBytes: measure)
        XCTAssertTrue(
            fittedTight.fileName == "file.mp4" || fittedTight.fileName == "file",
            "Expected fallback 'file.mp4' or 'file' when avail == 0, got '\(fittedTight.fileName)'"
        )
        XCTAssertLessThanOrEqual(
            MessageValidator.utf8ByteLength(fittedTight.fileName),
            8,
            "Must never enlarge filename back to 48B when budget is exhausted"
        )

        // 4) Overlong extension (> 16 UTF-8 bytes) is ignored instead of starving stem
        let longExtBody = FileBody(
            kind: FileKinds.file,
            url: "https://files.example.com/gua/20261221/doc",
            fileName: String(repeating: "a", count: 700) + ".superlongextension12345",
            mime: "application/octet-stream",
            size: 100
        )
        let fittedLongExt = MessageValidator.fitFileBodyToPacketLimit(longExtBody, measurePacketBytes: measure)
        XCTAssertLessThanOrEqual(measure(fittedLongExt), MessageValidator.maxPacketBytes)
        XCTAssertFalse(fittedLongExt.fileName.hasSuffix(".superlongextension12345"))
    }

    func testDecodersIgnoreUnknownKeysAndHandleOptionalFileBodyFields() throws {
        // 1) Unknown keys in envelope and payload are ignored cleanly
        let rawPacket = """
        {
          "v": 1,
          "k": "presence",
          "uid": "u_peer",
          "ts": 1765800000000,
          "futureEnvelopeField": "ignored",
          "d": {
            "name": "小李",
            "avatar": 5,
            "joinedAt": 1765799000000,
            "liveStream": null,
            "futurePresenceField": [1, 2, 3]
          }
        }
        """
        let decodedPacket = try codec.decode(Data(rawPacket.utf8))
        XCTAssertEqual(decodedPacket.uid, "u_peer")
        let presence = try ProtocolJSON.decode(PresenceData.self, from: decodedPacket.d)
        XCTAssertEqual(presence.name, "小李")
        XCTAssertEqual(presence.avatar, 5)
        XCTAssertNil(presence.liveStream)

        // 2) FileBody with omitted optional fields
        let omittedJson = """
        {"kind":"file","url":"https://example.com/a.bin","fileName":"a.bin","size":42,"extra":true}
        """
        let omitted = try ProtocolJSON.makeDecoder().decode(FileBody.self, from: Data(omittedJson.utf8))
        XCTAssertNil(omitted.mime)
        XCTAssertNil(omitted.w)
        XCTAssertNil(omitted.h)
        XCTAssertNil(omitted.dur)

        // 3) FileBody with explicit null optional fields
        let nullJson = """
        {"kind":"image","url":"https://example.com/b.png","fileName":"b.png","mime":null,"size":100,"w":null,"h":null,"dur":null}
        """
        let nulled = try ProtocolJSON.makeDecoder().decode(FileBody.self, from: Data(nullJson.utf8))
        XCTAssertNil(nulled.mime)
        XCTAssertNil(nulled.w)
        XCTAssertNil(nulled.h)
        XCTAssertNil(nulled.dur)

        // 4) FileBody with explicit 0 optional fields
        let zeroJson = """
        {"kind":"video","url":"https://example.com/c.mp4","fileName":"c.mp4","mime":"video/mp4","size":0,"w":0,"h":0,"dur":0}
        """
        let zeroed = try ProtocolJSON.makeDecoder().decode(FileBody.self, from: Data(zeroJson.utf8))
        XCTAssertEqual(zeroed.mime, "video/mp4")
        XCTAssertEqual(zeroed.w, 0)
        XCTAssertEqual(zeroed.h, 0)
        XCTAssertEqual(zeroed.dur, 0)

        // 5) ChatItem direct JSONValue decoding for text and file bodies
        let textItem = ChatItem(
            id: "t1",
            uid: "u1",
            ts: 123,
            name: "测试",
            avatar: 2,
            type: ChatTypes.text,
            body: ["text": .string("你好::heart::")]
        )
        XCTAssertEqual(textItem.decodeTextBody(), TextBody(text: "你好::heart::"))

        let fileItem = ChatItem(
            id: "f1",
            uid: "u1",
            ts: 124,
            name: "测试",
            avatar: 2,
            type: ChatTypes.file,
            body: [
                "kind": .string("image"),
                "url": .string("https://example.com/a.webp"),
                "fileName": .string("a.webp"),
                "mime": .null,
                "size": .int(2048),
                "w": .int(1920),
                "h": .int(1080),
                "dur": .null
            ]
        )
        let decodedFile = try XCTUnwrap(fileItem.decodeFileBody())
        XCTAssertEqual(decodedFile.kind, FileKinds.image)
        XCTAssertEqual(decodedFile.url, "https://example.com/a.webp")
        XCTAssertEqual(decodedFile.fileName, "a.webp")
        XCTAssertNil(decodedFile.mime)
        XCTAssertEqual(decodedFile.size, 2048)
        XCTAssertEqual(decodedFile.w, 1920)
        XCTAssertEqual(decodedFile.h, 1080)
        XCTAssertNil(decodedFile.dur)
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
