import Foundation

public struct CloudConfig: Sendable, Equatable {
    public let apiBaseUrl: String
    public let appToken: String

    public init(
        apiBaseUrl: String = "",
        appToken: String = ""
    ) {
        self.apiBaseUrl = apiBaseUrl
        self.appToken = appToken
    }

    public var normalizedBaseUrl: String {
        var s = apiBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") {
            s.removeLast()
        }
        return s
    }

    public var normalizedAppToken: String {
        appToken.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var isConfigured: Bool {
        !normalizedBaseUrl.isEmpty && !normalizedAppToken.isEmpty
    }
}
