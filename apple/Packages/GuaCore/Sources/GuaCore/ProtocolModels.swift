import Foundation

public enum AvatarSpec {
    public static let avatarCount = 36
    public static let maxAvatarId = avatarCount - 1
}

public enum PacketKinds {
    public static let presence = "presence"
    public static let chat = "chat"
    public static let game = "game"
}

public enum GameSubTypes {
    public static let open = "open"
    public static let join = "join"
    public static let leave = "leave"
    public static let ready = "ready"
    public static let start = "start"
    public static let close = "close"
    public static let chat = "chat"
    public static let act = "act"
    public static let state = "state"
    public static let priv = "priv"
    public static let evt = "evt"
    public static let syncReq = "sync_req"
    public static let stream = "stream"
}

public enum GameRoles {
    public static let host = "host"
    public static let player = "player"
    public static let spec = "spec"
}

public enum GamePhases {
    public static let lobby = "lobby"
    public static let playing = "playing"
    public static let ended = "ended"
}

public enum ChatTypes {
    public static let text = "text"
    public static let file = "file"
}

public enum FileKinds {
    public static let image = "image"
    public static let gif = "gif"
    public static let video = "video"
    public static let file = "file"
}

public enum JSONValue: Codable, Sendable, Equatable, Hashable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolValue = try? container.decode(Bool.self) {
            self = .bool(boolValue)
        } else if let intValue = try? container.decode(Int64.self) {
            self = .int(intValue)
        } else if let doubleValue = try? container.decode(Double.self) {
            self = .double(doubleValue)
        } else if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else if let arrayValue = try? container.decode([JSONValue].self) {
            self = .array(arrayValue)
        } else if let objectValue = try? container.decode([String: JSONValue].self) {
            self = .object(objectValue)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let dict) = self { return dict }
        return nil
    }
}

public typealias JSONObject = [String: JSONValue]

public struct DcPacket: Codable, Sendable, Equatable {
    public let v: Int
    public let k: String
    public let uid: String
    public let ts: Int64
    public let d: JSONObject

    public init(v: Int = 1, k: String, uid: String, ts: Int64, d: JSONObject) {
        self.v = v
        self.k = k
        self.uid = uid
        self.ts = ts
        self.d = d
    }

    private enum CodingKeys: String, CodingKey {
        case v, k, uid, ts, d
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.v = try container.decodeIfPresent(Int.self, forKey: .v) ?? 1
        self.k = try container.decode(String.self, forKey: .k)
        self.uid = try container.decode(String.self, forKey: .uid)
        self.ts = try container.decode(Int64.self, forKey: .ts)
        self.d = try container.decode(JSONObject.self, forKey: .d)
    }
}

public struct PresenceGameData: Codable, Sendable, Equatable, Hashable {
    public let sid: String
    public let gid: String
    public let role: String
    public let phase: String
    public let rev: Int?

    public init(
        sid: String,
        gid: String,
        role: String = GameRoles.player,
        phase: String = GamePhases.lobby,
        rev: Int? = nil
    ) {
        self.sid = sid
        self.gid = gid
        self.role = role
        self.phase = phase
        self.rev = rev
    }

    private enum CodingKeys: String, CodingKey {
        case sid, gid, role, phase, rev
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.sid = try container.decode(String.self, forKey: .sid)
        self.gid = try container.decode(String.self, forKey: .gid)
        self.role = try container.decodeIfPresent(String.self, forKey: .role) ?? GameRoles.player
        self.phase = try container.decodeIfPresent(String.self, forKey: .phase) ?? GamePhases.lobby
        self.rev = try container.decodeIfPresent(Int.self, forKey: .rev)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sid, forKey: .sid)
        try container.encode(gid, forKey: .gid)
        try container.encode(role, forKey: .role)
        try container.encode(phase, forKey: .phase)
        try container.encodeIfPresent(rev, forKey: .rev)
    }
}

public struct PresenceData: Codable, Sendable, Equatable {
    public let name: String
    public let avatar: Int
    public let joinedAt: Int64
    public let liveStream: String?
    public let game: PresenceGameData?

    public init(
        name: String,
        avatar: Int = 0,
        joinedAt: Int64,
        liveStream: String? = nil,
        game: PresenceGameData? = nil
    ) {
        self.name = name
        self.avatar = avatar
        self.joinedAt = joinedAt
        self.liveStream = liveStream
        self.game = game
    }

    private enum CodingKeys: String, CodingKey {
        case name, avatar, joinedAt, liveStream, game
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try container.decode(String.self, forKey: .name)
        self.avatar = try container.decodeIfPresent(Int.self, forKey: .avatar) ?? 0
        self.joinedAt = try container.decode(Int64.self, forKey: .joinedAt)
        self.liveStream = try container.decodeIfPresent(String.self, forKey: .liveStream)
        self.game = try container.decodeIfPresent(PresenceGameData.self, forKey: .game)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(avatar, forKey: .avatar)
        try container.encode(joinedAt, forKey: .joinedAt)
        try container.encode(liveStream, forKey: .liveStream)
        try container.encodeIfPresent(game, forKey: .game)
    }
}

public struct GameData: Codable, Sendable, Equatable {
    public let sid: String
    public let gid: String
    public let t: String
    public let to: String?
    public let rev: Int?
    public let aid: String?
    public let p: JSONObject?

    public init(
        sid: String,
        gid: String,
        t: String,
        to: String? = nil,
        rev: Int? = nil,
        aid: String? = nil,
        p: JSONObject? = nil
    ) {
        self.sid = sid
        self.gid = gid
        self.t = t
        self.to = to
        self.rev = rev
        self.aid = aid
        self.p = p
    }

    private enum CodingKeys: String, CodingKey {
        case sid, gid, t, to, rev, aid, p
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sid, forKey: .sid)
        try container.encode(gid, forKey: .gid)
        try container.encode(t, forKey: .t)
        try container.encodeIfPresent(to, forKey: .to)
        try container.encodeIfPresent(rev, forKey: .rev)
        try container.encodeIfPresent(aid, forKey: .aid)
        try container.encodeIfPresent(p, forKey: .p)
    }
}

public struct GameChatPayload: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let avatar: Int
    public let text: String

    public init(id: String, name: String, avatar: Int = 0, text: String) {
        self.id = id
        self.name = name
        self.avatar = avatar
        self.text = text
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, avatar, text
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        self.avatar = try container.decodeIfPresent(Int.self, forKey: .avatar) ?? 0
        self.text = try container.decode(String.self, forKey: .text)
    }
}

public struct GameChatItem: Sendable, Equatable, Identifiable {
    public let id: String
    public let uid: String
    public let ts: Int64
    public let name: String
    public let avatar: Int
    public let text: String

    public init(id: String, uid: String, ts: Int64, name: String, avatar: Int, text: String) {
        self.id = id
        self.uid = uid
        self.ts = ts
        self.name = name
        self.avatar = avatar
        self.text = text
    }
}

public struct TextBody: Codable, Sendable, Equatable {
    public let text: String

    public init(text: String) {
        self.text = text
    }
}

public struct FileBody: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String { "\(url)#\(fileName)#\(size)" }
    public let kind: String
    public let url: String
    public let fileName: String
    public let mime: String?
    public let size: Int64
    public let w: Int?
    public let h: Int?
    public let dur: Int64?

    public init(
        kind: String,
        url: String,
        fileName: String,
        mime: String? = nil,
        size: Int64,
        w: Int? = nil,
        h: Int? = nil,
        dur: Int64? = nil
    ) {
        self.kind = kind
        self.url = url
        self.fileName = fileName
        self.mime = mime
        self.size = size
        self.w = w
        self.h = h
        self.dur = dur
    }

    public func withFileName(_ newName: String) -> FileBody {
        FileBody(
            kind: kind,
            url: url,
            fileName: newName,
            mime: mime,
            size: size,
            w: w,
            h: h,
            dur: dur
        )
    }
}

/// `k = "chat"` 在线报文 `d` 的精简载荷（不含信封已有 `uid` / `ts`）。
public struct ChatData: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let avatar: Int
    public let type: String
    public let body: JSONObject

    public init(
        id: String,
        name: String,
        avatar: Int = 0,
        type: String,
        body: JSONObject
    ) {
        self.id = id
        self.name = name
        self.avatar = avatar
        self.type = type
        self.body = body
    }
}

public struct ChatItem: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let uid: String
    public let ts: Int64
    public let name: String
    public let avatar: Int
    public let type: String
    public let body: JSONObject

    public init(
        id: String,
        uid: String = "",
        ts: Int64 = 0,
        name: String,
        avatar: Int = 0,
        type: String,
        body: JSONObject
    ) {
        self.id = id
        self.uid = uid
        self.ts = ts
        self.name = name
        self.avatar = avatar
        self.type = type
        self.body = body
    }

    private enum CodingKeys: String, CodingKey {
        case id, uid, ts, name, avatar, type, body
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.uid = try container.decodeIfPresent(String.self, forKey: .uid) ?? ""
        self.ts = try container.decodeIfPresent(Int64.self, forKey: .ts) ?? 0
        self.name = try container.decode(String.self, forKey: .name)
        self.avatar = try container.decodeIfPresent(Int.self, forKey: .avatar) ?? 0
        self.type = try container.decode(String.self, forKey: .type)
        self.body = try container.decode(JSONObject.self, forKey: .body)
    }

    public func toChatData() -> ChatData {
        ChatData(
            id: id,
            name: name,
            avatar: avatar,
            type: type,
            body: body
        )
    }

    public func withNormalized(uid: String, ts: Int64) -> ChatItem {
        ChatItem(
            id: id,
            uid: uid,
            ts: ts,
            name: name,
            avatar: min(max(avatar, 0), AvatarSpec.maxAvatarId),
            type: type,
            body: body
        )
    }

    public func decodeTextBody() -> TextBody? {
        if case .string(let text) = body["text"] {
            return TextBody(text: text)
        }
        return nil
    }

    public func decodeFileBody() -> FileBody? {
        guard case .string(let kind) = body["kind"],
              case .string(let url) = body["url"],
              case .string(let fileName) = body["fileName"] else {
            return nil
        }
        let size: Int64
        switch body["size"] {
        case .int(let v):
            size = v
        case .double(let d) where d.isFinite:
            size = Int64(d)
        default:
            return nil
        }
        let mime: String? = switch body["mime"] {
        case .string(let m): m
        default: nil
        }
        let w: Int? = switch body["w"] {
        case .int(let v): Int(v)
        case .double(let d) where d.isFinite: Int(d)
        default: nil
        }
        let h: Int? = switch body["h"] {
        case .int(let v): Int(v)
        case .double(let d) where d.isFinite: Int(d)
        default: nil
        }
        let dur: Int64? = switch body["dur"] {
        case .int(let v): v
        case .double(let d) where d.isFinite: Int64(d)
        default: nil
        }
        return FileBody(
            kind: kind,
            url: url,
            fileName: fileName,
            mime: mime,
            size: size,
            w: w,
            h: h,
            dur: dur
        )
    }
}

public protocol PacketCodec: Sendable {
    func encode(_ packet: DcPacket) throws -> Data
    func decode(_ data: Data) throws -> DcPacket
}

public enum ProtocolJSON {
    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        JSONDecoder()
    }

    public static func toJSONObject<T: Encodable>(_ value: T) throws -> JSONObject {
        let data = try makeEncoder().encode(value)
        return try makeDecoder().decode(JSONObject.self, from: data)
    }

    public static func decode<T: Decodable>(_ type: T.Type, from object: JSONObject) throws -> T {
        let data = try makeEncoder().encode(object)
        return try makeDecoder().decode(type, from: data)
    }
}

public struct JsonPacketCodec: PacketCodec {
    public init() {}

    public func encode(_ packet: DcPacket) throws -> Data {
        try ProtocolJSON.makeEncoder().encode(packet)
    }

    public func decode(_ data: Data) throws -> DcPacket {
        try ProtocolJSON.makeDecoder().decode(DcPacket.self, from: data)
    }
}
