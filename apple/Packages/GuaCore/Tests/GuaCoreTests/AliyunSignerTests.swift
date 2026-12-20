import Foundation
import XCTest
@testable import GuaCore

final class AliyunSignerTests: XCTestCase {
    func testArtcTokenHashMatchesOfficialAlibabaCloudTestVector() {
        let hash = AliyunSigner.computeArtcTokenHash(
            appId: "abc",
            appKey: "abckey",
            channelId: "abcChannel",
            userId: "abcUser",
            timestampSeconds: 1699423634,
            nonce: ""
        )
        XCTAssertEqual(
            hash,
            "3c9ee8d9f8734f0b7560ed8022a0590659113955819724fc9345ab8eedf84f31"
        )
    }

    func testArtcBase64TokenContainsExpectedJsonFields() throws {
        let b64 = AliyunSigner.createArtcBase64Token(
            appId: "abc",
            appKey: "abckey",
            channelId: "abcChannel",
            userId: "abcUser",
            expireAtSeconds: 1699423634
        )
        let decodedData = try XCTUnwrap(Data(base64Encoded: b64))
        let parsed = try JSONDecoder().decode(ArtcTokenPayload.self, from: decodedData)
        XCTAssertEqual(parsed.appid, "abc")
        XCTAssertEqual(parsed.channelid, "abcChannel")
        XCTAssertEqual(parsed.userid, "abcUser")
        XCTAssertEqual(parsed.nonce, "")
        XCTAssertEqual(parsed.timestamp, 1699423634)
        XCTAssertEqual(
            parsed.token,
            "3c9ee8d9f8734f0b7560ed8022a0590659113955819724fc9345ab8eedf84f31"
        )
    }

    func testWhipAndRtsUrlsUseTypeASigningAndExpectedSchemes() {
        let ts: Int64 = 1765803600
        let expectedHash = AliyunSigner.md5Hex("/gua/laowang-1765803600-0-0-testLiveKey123")
        let expectedAuthKey = "\(ts)-0-0-\(expectedHash)"

        let whip = AliyunSigner.buildWhipPushUrl(
            pushDomain: "push.gua.cn",
            appName: "gua",
            streamName: "laowang",
            authKey: "testLiveKey123",
            expireAtSeconds: ts
        )
        let rts = AliyunSigner.buildRtsPlayUrl(
            playDomain: "play.gua.cn",
            appName: "gua",
            streamName: "laowang",
            authKey: "testLiveKey123",
            expireAtSeconds: ts
        )

        XCTAssertEqual(whip, "https://push.gua.cn/gua/laowang?auth_key=\(expectedAuthKey)")
        XCTAssertEqual(rts, "artc://play.gua.cn/gua/laowang?auth_key=\(expectedAuthKey)")
        XCTAssertEqual(expectedHash.count, 32)
    }

    func testWhipAndRtsUrlsNormalizeSchemeAndTrailingSlash() {
        let ts: Int64 = 1765803600
        let expectedHash = AliyunSigner.md5Hex("/gua/laowang-1765803600-0-0-testLiveKey123")
        let expectedAuthKey = "\(ts)-0-0-\(expectedHash)"

        let whip = AliyunSigner.buildWhipPushUrl(
            pushDomain: "https://push.gua.cn/",
            appName: "gua",
            streamName: "laowang",
            authKey: "testLiveKey123",
            expireAtSeconds: ts
        )
        let rts = AliyunSigner.buildRtsPlayUrl(
            playDomain: "artc://play.gua.cn///",
            appName: "gua",
            streamName: "laowang",
            authKey: "testLiveKey123",
            expireAtSeconds: ts
        )

        XCTAssertEqual(whip, "https://push.gua.cn/gua/laowang?auth_key=\(expectedAuthKey)")
        XCTAssertEqual(rts, "artc://play.gua.cn/gua/laowang?auth_key=\(expectedAuthKey)")
    }

    func testErtmpPushTargetSplitsServerAndStreamKeyWithTypeASigning() {
        let ts: Int64 = 1765803600
        let expectedHash = AliyunSigner.md5Hex("/gua/laowang-1765803600-0-0-testLiveKey123")
        let expectedAuthKey = "\(ts)-0-0-\(expectedHash)"

        let target = AliyunSigner.buildErtmpPushTarget(
            pushDomain: "rtmp://push.gua.cn/",
            appName: "gua",
            streamName: "laowang",
            authKey: "testLiveKey123",
            expireAtSeconds: ts
        )

        XCTAssertEqual(target.server, "rtmp://push.gua.cn/gua")
        XCTAssertEqual(target.streamKey, "laowang?auth_key=\(expectedAuthKey)")
        XCTAssertEqual(target.fullUrl, "rtmp://push.gua.cn/gua/laowang?auth_key=\(expectedAuthKey)")
    }
}
