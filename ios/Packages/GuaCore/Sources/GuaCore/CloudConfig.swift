import Foundation

public struct CloudConfig: Sendable, Equatable {
    public let artcAppId: String
    public let artcAppKey: String
    public let livePushDomain: String
    public let livePlayDomain: String
    public let liveAppName: String
    public let liveAuthKey: String
    public let ossEndpoint: String
    public let ossBucket: String
    public let ossAccessKeyId: String
    public let ossAccessKeySecret: String
    public let ossPublicBaseUrl: String

    public init(
        artcAppId: String = "",
        artcAppKey: String = "",
        livePushDomain: String = "",
        livePlayDomain: String = "",
        liveAppName: String = "gua",
        liveAuthKey: String = "",
        ossEndpoint: String = "",
        ossBucket: String = "",
        ossAccessKeyId: String = "",
        ossAccessKeySecret: String = "",
        ossPublicBaseUrl: String = ""
    ) {
        self.artcAppId = artcAppId
        self.artcAppKey = artcAppKey
        self.livePushDomain = livePushDomain
        self.livePlayDomain = livePlayDomain
        let trimmedApp = liveAppName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.liveAppName = trimmedApp.isEmpty ? "gua" : trimmedApp
        self.liveAuthKey = liveAuthKey
        self.ossEndpoint = ossEndpoint
        self.ossBucket = ossBucket
        self.ossAccessKeyId = ossAccessKeyId
        self.ossAccessKeySecret = ossAccessKeySecret
        self.ossPublicBaseUrl = ossPublicBaseUrl
    }

    public var isArtcConfigured: Bool {
        !artcAppId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !artcAppKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var isLiveConfigured: Bool {
        !livePushDomain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !livePlayDomain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !liveAuthKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var isOssConfigured: Bool {
        !ossEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !ossBucket.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !ossAccessKeyId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !ossAccessKeySecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
