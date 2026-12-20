import CryptoKit
import Foundation

public struct ArtcTokenPayload: Codable, Sendable, Equatable {
    public let appid: String
    public let channelid: String
    public let userid: String
    public let nonce: String
    public let timestamp: Int64
    public let token: String

    public init(
        appid: String,
        channelid: String,
        userid: String,
        nonce: String = "",
        timestamp: Int64,
        token: String
    ) {
        self.appid = appid
        self.channelid = channelid
        self.userid = userid
        self.nonce = nonce
        self.timestamp = timestamp
        self.token = token
    }
}

public struct ErtmpPushTarget: Sendable, Equatable {
    public let server: String
    public let streamKey: String
    public let fullUrl: String

    public init(server: String, streamKey: String, fullUrl: String) {
        self.server = server
        self.streamKey = streamKey
        self.fullUrl = fullUrl
    }
}

/// 阿里云 ARTC Token 与视频直播 A 类 URL 鉴权签名器。
/// 算法与测试向量定义见仓库根目录 specs/signing.md。
public enum AliyunSigner {
    public static func computeArtcTokenHash(
        appId: String,
        appKey: String,
        channelId: String,
        userId: String,
        timestampSeconds: Int64,
        nonce: String = ""
    ) -> String {
        let raw = "\(appId)\(appKey)\(channelId)\(userId)\(nonce)\(timestampSeconds)"
        return sha256Hex(raw)
    }

    public static func createArtcBase64Token(
        appId: String,
        appKey: String,
        channelId: String,
        userId: String,
        expireAtSeconds: Int64 = Int64(Date().timeIntervalSince1970) + 24 * 3600,
        nonce: String = ""
    ) -> String {
        let token = computeArtcTokenHash(
            appId: appId,
            appKey: appKey,
            channelId: channelId,
            userId: userId,
            timestampSeconds: expireAtSeconds,
            nonce: nonce
        )
        let payload = ArtcTokenPayload(
            appid: appId,
            channelid: channelId,
            userid: userId,
            nonce: nonce,
            timestamp: expireAtSeconds,
            token: token
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let jsonData = try? encoder.encode(payload) else {
            return ""
        }
        return jsonData.base64EncodedString()
    }

    public static func computeLiveTypeAAuthKey(
        uri: String,
        authKey: String,
        expireAtSeconds: Int64,
        rand: String = "0",
        uid: String = "0"
    ) -> String {
        let normalizedUri = uri.hasPrefix("/") ? uri : "/\(uri)"
        let sstring = "\(normalizedUri)-\(expireAtSeconds)-\(rand)-\(uid)-\(authKey)"
        let hash = md5Hex(sstring)
        return "\(expireAtSeconds)-\(rand)-\(uid)-\(hash)"
    }

    /// 生成 PC OBS 30+ 自定义 eRTMP 推流地址（支持 H.264 / HEVC / AV1）。
    public static func buildErtmpPushTarget(
        pushDomain: String,
        appName: String,
        streamName: String,
        authKey: String,
        expireAtSeconds: Int64 = Int64(Date().timeIntervalSince1970) + 3600,
        rand: String = "0"
    ) -> ErtmpPushTarget {
        let domain = normalizeDomain(pushDomain, prefixes: ["rtmps://", "rtmp://", "https://", "http://"])
        let uri = "/\(appName)/\(streamName)"
        let signedKey = computeLiveTypeAAuthKey(
            uri: uri,
            authKey: authKey,
            expireAtSeconds: expireAtSeconds,
            rand: rand
        )
        let server = "rtmp://\(domain)/\(appName)"
        let streamKey = "\(streamName)?auth_key=\(signedKey)"
        return ErtmpPushTarget(
            server: server,
            streamKey: streamKey,
            fullUrl: "\(server)/\(streamKey)"
        )
    }

    /// 生成 PC OBS 30+ 原生 WHIP 推流地址（https://<pushDomain>/<appName>/<streamName>?auth_key=...）。
    public static func buildWhipPushUrl(
        pushDomain: String,
        appName: String,
        streamName: String,
        authKey: String,
        expireAtSeconds: Int64 = Int64(Date().timeIntervalSince1970) + 3600,
        rand: String = "0"
    ) -> String {
        let domain = normalizeDomain(pushDomain, prefixes: ["rtmps://", "rtmp://", "https://", "http://"])
        let uri = "/\(appName)/\(streamName)"
        let signedKey = computeLiveTypeAAuthKey(
            uri: uri,
            authKey: authKey,
            expireAtSeconds: expireAtSeconds,
            rand: rand
        )
        return "https://\(domain)\(uri)?auth_key=\(signedKey)"
    }

    /// 生成阿里云 RTS 2.0 超低延时拉流地址（artc://<playDomain>/<appName>/<streamName>?auth_key=...）。
    public static func buildRtsPlayUrl(
        playDomain: String,
        appName: String,
        streamName: String,
        authKey: String,
        expireAtSeconds: Int64 = Int64(Date().timeIntervalSince1970) + 3600,
        rand: String = "0"
    ) -> String {
        let domain = normalizeDomain(playDomain, prefixes: ["artc://", "https://", "http://"])
        let uri = "/\(appName)/\(streamName)"
        let signedKey = computeLiveTypeAAuthKey(
            uri: uri,
            authKey: authKey,
            expireAtSeconds: expireAtSeconds,
            rand: rand
        )
        return "artc://\(domain)\(uri)?auth_key=\(signedKey)"
    }

    public static func sha256Hex(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func md5Hex(_ input: String) -> String {
        let digest = Insecure.MD5.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func normalizeDomain(_ raw: String, prefixes: [String]) -> String {
        var result = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = result.lowercased()
        for prefix in prefixes where lower.hasPrefix(prefix) {
            result = String(result.dropFirst(prefix.count))
            break
        }
        while result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }
}
