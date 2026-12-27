import CryptoKit
import Foundation

public struct ErtmpPushTarget: Codable, Sendable, Equatable {
    public let server: String
    public let streamKey: String
    public let fullUrl: String

    public init(server: String, streamKey: String, fullUrl: String) {
        self.server = server
        self.streamKey = streamKey
        self.fullUrl = fullUrl
    }
}

public struct LivePushCredentialsResponse: Codable, Sendable, Equatable {
    public let ertmp: ErtmpPushTarget
    public let whipUrl: String
    public let expireAt: Int64

    public init(ertmp: ErtmpPushTarget, whipUrl: String, expireAt: Int64 = 0) {
        self.ertmp = ertmp
        self.whipUrl = whipUrl
        self.expireAt = expireAt
    }
}

public enum EdgeApiError: LocalizedError, Sendable {
    case notConfigured
    case invalidUrl
    case httpFailure(Int)
    case emptyPayload

    public var errorDescription: String? {
        switch self {
        case .notConfigured: return "服务暂未配置"
        case .invalidUrl: return "服务地址配置异常"
        case .httpFailure(let code): return "服务请求失败 (\(code))"
        case .emptyPayload: return "服务返回为空"
        }
    }
}

/// ESA 边缘存储读链接同步 HMAC-SHA256 签名工具（对齐 specs/signing.md §3 与 specs/edge-api.md §3.3）。
public enum EdgeMediaSigner {
    private static let signedGetWindowSec: Int64 = 1800

    public static func computeMediaSignature(
        appToken: String,
        storagePath: String,
        expSec: Int64
    ) -> String {
        let payload = "storage/\(storagePath):\(expSec)"
        let key = SymmetricKey(data: Data(appToken.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data(payload.utf8), using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    public static func resolveSignedMediaUrl(
        config: CloudConfig,
        rawUrl: String,
        nowSec: Int64 = Int64(Date().timeIntervalSince1970)
    ) -> String {
        if rawUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            !config.isConfigured ||
            rawUrl.contains("sig=") {
            return rawUrl
        }
        let storagePrefix = "\(config.normalizedBaseUrl)/storage/"
        guard rawUrl.hasPrefix(storagePrefix) else {
            return rawUrl
        }
        let afterPrefix = String(rawUrl.dropFirst(storagePrefix.count))
        let storagePath = afterPrefix.split(separator: "?", maxSplits: 1).first
            .flatMap { $0.split(separator: "#", maxSplits: 1).first }
            .map(String.init) ?? ""
        guard isValidStoragePath(storagePath) else {
            return rawUrl
        }
        let expSec = ((nowSec / signedGetWindowSec) + 2) * signedGetWindowSec
        let sig = computeMediaSignature(
            appToken: config.normalizedAppToken,
            storagePath: storagePath,
            expSec: expSec
        )
        return "\(storagePrefix)\(storagePath)?exp=\(expSec)&sig=\(sig)"
    }

    private static func isValidStoragePath(_ path: String) -> Bool {
        guard !path.contains("..") else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let datePart = parts[0]
        let filePart = parts[1]
        guard datePart.count == 8,
              datePart.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 }) else {
            return false
        }
        guard !filePart.isEmpty, filePart.count <= 64 else { return false }
        return filePart.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 48 && v <= 57) ||
                (v >= 65 && v <= 90) ||
                (v >= 97 && v <= 122) ||
                v == 46 || v == 95 || v == 45
        }
    }
}

/// 阿里云 ESA 边缘函数 API 客户端（按需拉取 ARTC Token 与直播推/拉流凭证）。
public final class EdgeApiClient: Sendable {
    private struct ArtcTokenRequest: Encodable {
        let channelId: String
        let userId: String
    }

    private struct ArtcTokenResponse: Decodable {
        let token: String
    }

    private struct LiveStreamRequest: Encodable {
        let streamName: String
    }

    private struct LivePlayResponse: Decodable {
        let playUrl: String
    }

    private let config: CloudConfig
    private let session: URLSession

    public init(config: CloudConfig, session: URLSession = .shared) {
        self.config = config
        self.session = session
    }

    public func fetchArtcToken(channelId: String, userId: String) async throws -> String {
        let resp: ArtcTokenResponse = try await postJson(
            path: "/api/artc/token",
            body: ArtcTokenRequest(channelId: channelId, userId: userId)
        )
        guard !resp.token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw EdgeApiError.emptyPayload
        }
        return resp.token
    }

    public func fetchLivePushCredentials(streamName: String) async throws -> LivePushCredentialsResponse {
        let resp: LivePushCredentialsResponse = try await postJson(
            path: "/api/live/push",
            body: LiveStreamRequest(streamName: streamName)
        )
        guard !resp.ertmp.server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !resp.ertmp.streamKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !resp.ertmp.fullUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !resp.whipUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw EdgeApiError.emptyPayload
        }
        return resp
    }

    public func fetchLivePlayUrl(streamName: String) async throws -> String {
        let resp: LivePlayResponse = try await postJson(
            path: "/api/live/play",
            body: LiveStreamRequest(streamName: streamName)
        )
        guard !resp.playUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw EdgeApiError.emptyPayload
        }
        return resp.playUrl
    }

    private func postJson<Req: Encodable, Resp: Decodable>(
        path: String,
        body: Req
    ) async throws -> Resp {
        guard config.isConfigured else {
            throw EdgeApiError.notConfigured
        }
        guard let url = URL(string: "\(config.normalizedBaseUrl)\(path)") else {
            throw EdgeApiError.invalidUrl
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 10
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue(config.normalizedAppToken, forHTTPHeaderField: "X-Gua-Token")
        request.httpBody = try JSONEncoder().encode(body)

        let (data, response) = try await session.data(for: request)
        guard let httpResp = response as? HTTPURLResponse else {
            throw EdgeApiError.httpFailure(-1)
        }
        guard (200...299).contains(httpResp.statusCode) else {
            throw EdgeApiError.httpFailure(httpResp.statusCode)
        }
        return try JSONDecoder().decode(Resp.self, from: data)
    }
}
