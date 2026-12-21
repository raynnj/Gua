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

    func testCancelledMultipartUploadStillFiresAbortDeleteAndClearsCheckpoint() async throws {
        let tempFile = try createTempFile(sizeBytes: Int(OssUploader.multipartThresholdBytes) + 512 * 1024)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let state = OssTestState()
        MockOssURLProtocol.setHandler { request, complete in
            let method = request.httpMethod ?? "GET"
            let query = request.url?.query ?? ""
            if method == "POST" && query == "uploads" {
                let xml = "<InitiateMultipartUploadResult><UploadId>UP_CANCEL_TEST</UploadId></InitiateMultipartUploadResult>"
                complete(.success((statusCode: 200, headers: [:], data: Data(xml.utf8))))
                return nil
            }
            if method == "PUT" && query.contains("partNumber=") {
                state.markPartStarted()
                // Hold the in-flight request open until cancelled by URLSession
                let work = CancellableWork {
                    complete(.success((statusCode: 200, headers: ["ETag": "\"ETAG_SLOW\""], data: Data())))
                }
                work.schedule(after: 5)
                return work
            }
            if method == "DELETE" && query == "uploadId=UP_CANCEL_TEST" {
                state.markAbortDeleteCalled()
                complete(.success((statusCode: 204, headers: [:], data: Data())))
                return nil
            }
            complete(.success((statusCode: 500, headers: [:], data: Data())))
            return nil
        }
        defer { MockOssURLProtocol.setHandler(nil) }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [MockOssURLProtocol.self]
        let session = URLSession(configuration: sessionConfig)
        let checkpointStore = InMemoryCheckpointStore()
        let uploader = OssUploader(
            config: makeTestCloudConfig(),
            session: session,
            checkpointStore: checkpointStore
        )

        let uploadTask = Task {
            try await uploader.uploadFile(
                fileUrl: tempFile,
                fileName: "big_clip.mp4",
                mimeType: "video/mp4",
                fingerprintToken: "fp_cancel_1"
            )
        }

        // Wait until at least one part PUT is in flight
        for _ in 0..<100 {
            if state.hasPartStarted { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(state.hasPartStarted, "Expected multipart part PUT to start before cancellation")

        uploadTask.cancel()
        do {
            _ = try await uploadTask.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        for _ in 0..<50 {
            if state.abortDeleteCalled { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(state.abortDeleteCalled, "AbortMultipartUpload HTTP DELETE must fire even when parent task is cancelled")
        let fingerprint = "test-bucket|big_clip.mp4|\(Int(OssUploader.multipartThresholdBytes) + 512 * 1024)|fp_cancel_1"
        XCTAssertNil(checkpointStore.get(fingerprint), "Checkpoint must be removed on upload cancellation")
    }

    func testUrlErrorCancelledSkipsRetryLoopAndAbortsMultipartCleanly() async throws {
        let tempFile = try createTempFile(sizeBytes: Int(OssUploader.multipartThresholdBytes) + 512 * 1024)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let state = OssTestState()
        MockOssURLProtocol.setHandler { request, complete in
            let method = request.httpMethod ?? "GET"
            let query = request.url?.query ?? ""
            if method == "POST" && query == "uploads" {
                let xml = "<InitiateMultipartUploadResult><UploadId>UP_URLERR_TEST</UploadId></InitiateMultipartUploadResult>"
                complete(.success((statusCode: 200, headers: [:], data: Data(xml.utf8))))
                return nil
            }
            if method == "PUT" && query.contains("partNumber=") {
                state.recordPartAttempt(query: query)
                complete(.failure(URLError(.cancelled)))
                return nil
            }
            if method == "DELETE" && query == "uploadId=UP_URLERR_TEST" {
                state.markAbortDeleteCalled()
                complete(.success((statusCode: 204, headers: [:], data: Data())))
                return nil
            }
            complete(.success((statusCode: 500, headers: [:], data: Data())))
            return nil
        }
        defer { MockOssURLProtocol.setHandler(nil) }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [MockOssURLProtocol.self]
        let session = URLSession(configuration: sessionConfig)
        let checkpointStore = InMemoryCheckpointStore()
        let uploader = OssUploader(
            config: makeTestCloudConfig(),
            session: session,
            checkpointStore: checkpointStore
        )

        do {
            _ = try await uploader.uploadFile(
                fileUrl: tempFile,
                fileName: "cancel_err.mp4",
                mimeType: "video/mp4",
                fingerprintToken: "fp_urlerr_1"
            )
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        for _ in 0..<50 {
            if state.abortDeleteCalled { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(state.abortDeleteCalled, "URLError(.cancelled) should trigger AbortMultipartUpload DELETE")
        let maxAttemptsPerPart = state.partAttemptCounts.values.max() ?? 0
        XCTAssertLessThanOrEqual(maxAttemptsPerPart, 1, "URLError(.cancelled) must not trigger retry loops")
    }

    private func makeTestCloudConfig() -> CloudConfig {
        CloudConfig(
            liveAppName: "gua",
            ossEndpoint: "https://oss-cn-shanghai.aliyuncs.com",
            ossBucket: "test-bucket",
            ossAccessKeyId: "AK_TEST",
            ossAccessKeySecret: "SK_SECRET_123",
            ossPublicBaseUrl: ""
        )
    }

    private func createTempFile(sizeBytes: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("gua_oss_test_\(UUID().uuidString).bin")
        let chunk = Data(repeating: 0x41, count: 1024 * 1024)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        var remaining = sizeBytes
        while remaining > 0 {
            let toWrite = min(remaining, chunk.count)
            try handle.write(contentsOf: toWrite == chunk.count ? chunk : chunk.prefix(toWrite))
            remaining -= toWrite
        }
        return url
    }
}

private final class CancellableWork: @unchecked Sendable {
    private let item: DispatchWorkItem

    init(_ block: @escaping @Sendable () -> Void) {
        self.item = DispatchWorkItem(block: block)
    }

    func schedule(after seconds: TimeInterval) {
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: item)
    }

    func cancel() {
        item.cancel()
    }
}

private final class OssTestState: @unchecked Sendable {
    private let lock = NSLock()
    private var _partStarted = false
    private var _abortDeleteCalled = false
    private var _partAttempts: [String: Int] = [:]

    var hasPartStarted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _partStarted
    }

    var abortDeleteCalled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _abortDeleteCalled
    }

    var partAttemptCounts: [String: Int] {
        lock.lock()
        defer { lock.unlock() }
        return _partAttempts
    }

    func markPartStarted() {
        lock.lock()
        _partStarted = true
        lock.unlock()
    }

    func markAbortDeleteCalled() {
        lock.lock()
        _abortDeleteCalled = true
        lock.unlock()
    }

    func recordPartAttempt(query: String) {
        lock.lock()
        _partAttempts[query, default: 0] += 1
        lock.unlock()
    }
}

private final class MockOssURLProtocol: URLProtocol, @unchecked Sendable {
    typealias MockResponse = (statusCode: Int, headers: [String: String], data: Data)
    typealias Handler = @Sendable (
        URLRequest,
        @escaping @Sendable (Result<MockResponse, Error>) -> Void
    ) -> CancellableWork?

    private static let lock = NSLock()
    nonisolated(unsafe) private static var activeHandler: Handler?

    static func setHandler(_ handler: Handler?) {
        lock.lock()
        activeHandler = handler
        lock.unlock()
    }

    private static func currentHandler() -> Handler? {
        lock.lock()
        defer { lock.unlock() }
        return activeHandler
    }

    private let stateLock = NSLock()
    private var cancelled = false
    private var pendingWork: CancellableWork?

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let handler = Self.currentHandler() else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let reqUrl = request.url ?? URL(string: "https://example.com")!
        let work = handler(request) { [weak self] result in
            guard let self else { return }
            self.stateLock.lock()
            let wasCancelled = self.cancelled
            self.stateLock.unlock()
            guard !wasCancelled else { return }

            switch result {
            case .success(let mock):
                let response = HTTPURLResponse(
                    url: reqUrl,
                    statusCode: mock.statusCode,
                    httpVersion: nil,
                    headerFields: mock.headers.isEmpty ? nil : mock.headers
                )!
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                if !mock.data.isEmpty {
                    self.client?.urlProtocol(self, didLoad: mock.data)
                }
                self.client?.urlProtocolDidFinishLoading(self)
            case .failure(let error):
                self.client?.urlProtocol(self, didFailWithError: error)
            }
        }
        stateLock.lock()
        if cancelled {
            work?.cancel()
        } else {
            pendingWork = work
        }
        stateLock.unlock()
    }

    override func stopLoading() {
        stateLock.lock()
        cancelled = true
        let work = pendingWork
        pendingWork = nil
        stateLock.unlock()
        work?.cancel()
    }
}
