import Foundation
import XCTest
@testable import GuaCore

final class EdgeApiClientTests: XCTestCase {
    func testEdgeMediaSignerMatchesSpecsSigningSection3Vector() {
        let sig = EdgeMediaSigner.computeMediaSignature(
            appToken: "test-app-token",
            storagePath: "20261226/a1b2c3d4e5f6.webp",
            expSec: 1766709000
        )
        XCTAssertEqual(
            sig,
            "a7a99eb36e81a4308403d1bb974c9fe698b4deca392cc3633153c61abda01670"
        )

        let cfg = CloudConfig(
            apiBaseUrl: "https://app.example.com/gua/",
            appToken: "test-app-token"
        )
        let raw = "https://app.example.com/gua/storage/20261226/a1b2c3d4e5f6.webp"
        let signed = EdgeMediaSigner.resolveSignedMediaUrl(
            config: cfg,
            rawUrl: raw,
            nowSec: 1766705400
        )
        XCTAssertEqual(
            signed,
            "\(raw)?exp=1766709000&sig=a7a99eb36e81a4308403d1bb974c9fe698b4deca392cc3633153c61abda01670"
        )
        XCTAssertEqual(
            EdgeMediaSigner.resolveSignedMediaUrl(config: cfg, rawUrl: raw, nowSec: 1766705999),
            signed
        )
        XCTAssertEqual(
            EdgeMediaSigner.resolveSignedMediaUrl(config: cfg, rawUrl: signed, nowSec: 1766705400),
            signed
        )
        XCTAssertEqual(
            EdgeMediaSigner.resolveSignedMediaUrl(config: cfg, rawUrl: "https://other.example.com/a.png", nowSec: 1766705400),
            "https://other.example.com/a.png"
        )
    }

    func testEdgeApiClientFetchesArtcLivePushAndLivePlayWithHeaderToken() async throws {
        MockEdgeURLProtocol.setHandler { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Gua-Token"), "shared-secret")
            let path = request.url?.path ?? ""
            let json: String
            switch path {
            case "/gua/api/artc/token":
                json = #"{"token":"ARTC_B64_TOKEN","expireAt":1766793600}"#
            case "/gua/api/live/push":
                json = #"{"ertmp":{"server":"rtmp://push.example.com/gua","streamKey":"u1?auth_key=k","fullUrl":"rtmp://push.example.com/gua/u1?auth_key=k"},"whipUrl":"https://push.example.com/gua/u1?auth_key=k","expireAt":1766710800}"#
            case "/gua/api/live/play":
                json = #"{"playUrl":"artc://play.example.com/gua/u1?auth_key=k","expireAt":1766710800}"#
            default:
                return (404, Data())
            }
            return (200, Data(json.utf8))
        }
        defer { MockEdgeURLProtocol.setHandler(nil) }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [MockEdgeURLProtocol.self]
        let session = URLSession(configuration: sessionConfig)
        let client = EdgeApiClient(
            config: CloudConfig(apiBaseUrl: "https://app.example.com/gua", appToken: "shared-secret"),
            session: session
        )

        let token = try await client.fetchArtcToken(channelId: "room1", userId: "u1")
        XCTAssertEqual(token, "ARTC_B64_TOKEN")

        let push = try await client.fetchLivePushCredentials(streamName: "u1")
        XCTAssertEqual(push.ertmp.server, "rtmp://push.example.com/gua")
        XCTAssertEqual(push.ertmp.streamKey, "u1?auth_key=k")
        XCTAssertEqual(push.whipUrl, "https://push.example.com/gua/u1?auth_key=k")

        let play = try await client.fetchLivePlayUrl(streamName: "u1")
        XCTAssertEqual(play, "artc://play.example.com/gua/u1?auth_key=k")
    }

    func testEdgeApiClientRejectsBlankLivePushFields() async {
        let invalidPayloads = [
            #"{"ertmp":{"server":"   ","streamKey":"k","fullUrl":"rtmp://push/k"},"whipUrl":"https://push/whip","expireAt":1}"#,
            #"{"ertmp":{"server":"rtmp://push","streamKey":"","fullUrl":"rtmp://push/k"},"whipUrl":"https://push/whip","expireAt":1}"#,
            #"{"ertmp":{"server":"rtmp://push","streamKey":"k","fullUrl":""},"whipUrl":"https://push/whip","expireAt":1}"#,
            #"{"ertmp":{"server":"rtmp://push","streamKey":"k","fullUrl":"rtmp://push/k"},"whipUrl":"  ","expireAt":1}"#
        ]
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [MockEdgeURLProtocol.self]
        let session = URLSession(configuration: sessionConfig)
        let client = EdgeApiClient(
            config: CloudConfig(apiBaseUrl: "https://app.example.com/gua", appToken: "shared-secret"),
            session: session
        )
        defer { MockEdgeURLProtocol.setHandler(nil) }

        for payload in invalidPayloads {
            MockEdgeURLProtocol.setHandler { _ in (200, Data(payload.utf8)) }
            do {
                _ = try await client.fetchLivePushCredentials(streamName: "u1")
                XCTFail("Expected emptyPayload error for invalid payload: \(payload)")
            } catch EdgeApiError.emptyPayload {
                // expected
            } catch {
                XCTFail("Unexpected error type: \(error)")
            }
        }
    }
}

private final class MockEdgeURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) -> (Int, Data)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var activeHandler: Handler?

    static func setHandler(_ handler: Handler?) {
        lock.lock()
        activeHandler = handler
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let handler = Self.activeHandler
        Self.lock.unlock()
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (status, data) = handler(request)
        let resp = HTTPURLResponse(
            url: request.url ?? URL(string: "https://app.example.com")!,
            statusCode: status,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
