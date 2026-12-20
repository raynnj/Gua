import CryptoKit
import Foundation
import XCTest
@testable import GuaCore

final class OssUploaderTests: XCTestCase {
    func testComputeChunkSizeUses5MBUpTo50GBAndScalesBeyond50GB() {
        XCTAssertEqual(
            OssUploader.computeChunkSize(totalBytes: 20 * 1024 * 1024),
            OssUploader.defaultChunkSizeBytes
        )
        XCTAssertEqual(
            OssUploader.computeChunkSize(totalBytes: 45 * 1024 * 1024 * 1024),
            OssUploader.defaultChunkSizeBytes
        )
        let size80Gb: Int64 = 80 * 1024 * 1024 * 1024
        let chunk = OssUploader.computeChunkSize(totalBytes: size80Gb)
        XCTAssertGreaterThan(chunk, OssUploader.defaultChunkSizeBytes)
        let partCount = (size80Gb + chunk - 1) / chunk
        XCTAssertLessThanOrEqual(partCount, 10_000)
    }

    func testBuildOssV1AuthorizationSignsMultipartSubResourceAccurately() {
        let gmtDate = "Thu, 17 Dec 2026 02:30:00 GMT"
        let auth = OssUploader.buildOssV1Authorization(
            accessKeyId: "AK_TEST",
            accessKeySecret: "SK_SECRET_123",
            method: "PUT",
            contentType: "application/octet-stream",
            gmtDate: gmtDate,
            bucket: "my-bucket",
            objectKey: "gua/20261217/clip.mp4",
            subResource: "partNumber=2&uploadId=UID_999"
        )

        let expectedStringToSign =
            "PUT\n\napplication/octet-stream\n\(gmtDate)\n/my-bucket/gua/20261217/clip.mp4?partNumber=2&uploadId=UID_999"
        let mac = HMAC<Insecure.SHA1>.authenticationCode(
            for: Data(expectedStringToSign.utf8),
            using: SymmetricKey(data: Data("SK_SECRET_123".utf8))
        )
        let expectedSig = Data(mac).base64EncodedString()
        XCTAssertEqual(auth, "OSS AK_TEST:\(expectedSig)")
    }

    func testExtractUploadIdAndBuildCompleteMultipartXmlSortPartsCleanly() {
        let xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><InitiateMultipartUploadResult><UploadId>0004B9894A22E5B1</UploadId></InitiateMultipartUploadResult>"
        XCTAssertEqual(OssUploader.extractUploadIdFromXml(xml), "0004B9894A22E5B1")

        let completeXml = OssUploader.buildCompleteMultipartXml([
            3: "CCC",
            1: "\"AAA\"",
            2: "BBB"
        ])
        XCTAssertEqual(
            completeXml,
            "<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>\"AAA\"</ETag></Part><Part><PartNumber>2</PartNumber><ETag>\"BBB\"</ETag></Part><Part><PartNumber>3</PartNumber><ETag>\"CCC\"</ETag></Part></CompleteMultipartUpload>"
        )
    }

    func testResolveSignedGetUrlSignsPrivateBucketUrlsWithQuantizedExpiryAndIgnoresExternalUrls() {
        let cfg = CloudConfig(
            liveAppName: "gua",
            ossEndpoint: "https://oss-cn-shanghai.aliyuncs.com",
            ossBucket: "misc-raynnj",
            ossAccessKeyId: "AK_TEST",
            ossAccessKeySecret: "SK_SECRET_123",
            ossPublicBaseUrl: "https://files.raynnj.top"
        )
        let uploader = OssUploader(config: cfg)
        let nowSec: Int64 = 1765980000
        let expectedExpires: Int64 = ((nowSec / 1800) + 2) * 1800

        let rawDefault = "https://misc-raynnj.oss-cn-shanghai.aliyuncs.com/gua/20261217/pic.png"
        let signedDefault = uploader.resolveSignedGetUrl(rawDefault, nowSec: nowSec)

        let expectedStringToSign = "GET\n\n\n\(expectedExpires)\n/misc-raynnj/gua/20261217/pic.png"
        let mac = HMAC<Insecure.SHA1>.authenticationCode(
            for: Data(expectedStringToSign.utf8),
            using: SymmetricKey(data: Data("SK_SECRET_123".utf8))
        )
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-_.~")
        let encSig = Data(mac).base64EncodedString().addingPercentEncoding(withAllowedCharacters: allowed)!

        XCTAssertEqual(
            signedDefault,
            "\(rawDefault)?OSSAccessKeyId=AK_TEST&Expires=\(expectedExpires)&Signature=\(encSig)"
        )

        let rawCustom = "https://files.raynnj.top/gua/20261217/pic.png"
        let signedCustom = uploader.resolveSignedGetUrl(rawCustom, nowSec: nowSec)
        XCTAssertEqual(
            signedCustom,
            "\(rawCustom)?OSSAccessKeyId=AK_TEST&Expires=\(expectedExpires)&Signature=\(encSig)"
        )

        XCTAssertEqual(uploader.resolveSignedGetUrl(signedDefault, nowSec: nowSec), signedDefault)
        XCTAssertEqual(uploader.resolveSignedGetUrl("https://example.com/other.png", nowSec: nowSec), "https://example.com/other.png")
    }

    func testSanitizeFileExtensionAndXmlEscaping() {
        XCTAssertEqual(OssUploader.sanitizeFileExtension("boss.WEBP"), "webp")
        XCTAssertEqual(OssUploader.sanitizeFileExtension("weird.a?b=1"), "")
        XCTAssertEqual(OssUploader.sanitizeFileExtension("space.a b"), "")
        XCTAssertEqual(OssUploader.sanitizeFileExtension("cjk.图片"), "")
        XCTAssertEqual(OssUploader.sanitizeFileExtension("noext"), "")

        let xml = OssUploader.buildCompleteMultipartXml([1: "a&b<c>"])
        XCTAssertEqual(
            xml,
            "<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>\"a&amp;b&lt;c&gt;\"</ETag></Part></CompleteMultipartUpload>"
        )
    }

    func testResolveFileKindAndInferMimeType() {
        XCTAssertEqual(OssUploader.resolveFileKind(mime: "image/gif", ext: "gif"), "gif")
        XCTAssertEqual(OssUploader.resolveFileKind(mime: "image/webp", ext: "webp"), "image")
        XCTAssertEqual(OssUploader.resolveFileKind(mime: "video/mp4", ext: "mp4"), "video")
        XCTAssertEqual(OssUploader.resolveFileKind(mime: "", ext: "MOV"), "video")
        XCTAssertEqual(OssUploader.resolveFileKind(mime: "application/octet-stream", ext: "mkv"), "video")
        XCTAssertEqual(OssUploader.resolveFileKind(mime: "application/octet-stream", ext: "png"), "image")
        XCTAssertEqual(OssUploader.resolveFileKind(mime: "application/zip", ext: "zip"), "file")
        XCTAssertEqual(OssUploader.resolveFileKind(mime: "", ext: "ts"), "file")

        XCTAssertEqual(OssUploader.inferMimeType(rawMime: nil, fileName: "clip.mp4"), "video/mp4")
        XCTAssertEqual(OssUploader.inferMimeType(rawMime: "application/octet-stream", fileName: "clip.MOV"), "video/quicktime")
        XCTAssertEqual(OssUploader.inferMimeType(rawMime: "video/webm", fileName: "clip.mp4"), "video/webm")
        XCTAssertEqual(OssUploader.inferMimeType(rawMime: "", fileName: "shot.webp"), "image/webp")
        XCTAssertEqual(OssUploader.inferMimeType(rawMime: "", fileName: "readme.pdf"), "application/octet-stream")
    }
}
