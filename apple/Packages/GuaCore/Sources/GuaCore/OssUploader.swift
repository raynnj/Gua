import CryptoKit
import Foundation

public struct UploadProgress: Sendable, Equatable {
    public let fileName: String
    public let uploadedBytes: Int64
    public let totalBytes: Int64
    public let percent: Int
    public let resumed: Bool

    public init(
        fileName: String,
        uploadedBytes: Int64,
        totalBytes: Int64,
        percent: Int,
        resumed: Bool
    ) {
        self.fileName = fileName
        self.uploadedBytes = uploadedBytes
        self.totalBytes = totalBytes
        self.percent = percent
        self.resumed = resumed
    }
}

public struct UploadCheckpoint: Codable, Sendable, Equatable {
    public let objectKey: String
    public let uploadId: String
    public let chunkSize: Int64
    public let completedParts: [Int: String]
    public let updatedAt: Int64

    public init(
        objectKey: String,
        uploadId: String,
        chunkSize: Int64,
        completedParts: [Int: String],
        updatedAt: Int64
    ) {
        self.objectKey = objectKey
        self.uploadId = uploadId
        self.chunkSize = chunkSize
        self.completedParts = completedParts
        self.updatedAt = updatedAt
    }
}

public protocol UploadCheckpointStore: Sendable {
    func get(_ key: String) -> UploadCheckpoint?
    func put(_ key: String, checkpoint: UploadCheckpoint)
    func remove(_ key: String)
}

public final class InMemoryCheckpointStore: UploadCheckpointStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: UploadCheckpoint] = [:]

    public init() {}

    public func get(_ key: String) -> UploadCheckpoint? {
        lock.lock()
        defer { lock.unlock() }
        return storage[key]
    }

    public func put(_ key: String, checkpoint: UploadCheckpoint) {
        lock.lock()
        defer { lock.unlock() }
        storage[key] = checkpoint
    }

    public func remove(_ key: String) {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: key)
    }
}

public final class UserDefaultsCheckpointStore: UploadCheckpointStore, @unchecked Sendable {
    private static let checkpointTtlMs: Int64 = 24 * 60 * 60 * 1000
    private static let keyPrefix = "gua_oss_upload_cp_"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private static func hashKey(_ key: String) -> String {
        let digest = SHA256.hash(data: Data(key.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    public func get(_ key: String) -> UploadCheckpoint? {
        let storageKey = Self.keyPrefix + Self.hashKey(key)
        guard let data = defaults.data(forKey: storageKey),
              let cp = try? JSONDecoder().decode(UploadCheckpoint.self, from: data) else {
            return nil
        }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        if nowMs - cp.updatedAt > Self.checkpointTtlMs {
            remove(key)
            return nil
        }
        return cp
    }

    public func put(_ key: String, checkpoint: UploadCheckpoint) {
        let storageKey = Self.keyPrefix + Self.hashKey(key)
        if let data = try? JSONEncoder().encode(checkpoint) {
            defaults.set(data, forKey: storageKey)
        }
    }

    public func remove(_ key: String) {
        let storageKey = Self.keyPrefix + Self.hashKey(key)
        defaults.removeObject(forKey: storageKey)
    }
}

public enum OssUploadError: LocalizedError, Sendable {
    case notConfigured
    case invalidUrl
    case unreadableFile
    case httpFailure(String)
    case missingUploadId
    case missingETag
    case noSuchUpload

    public var errorDescription: String? {
        switch self {
        case .notConfigured: return "暂未启用文件上传功能"
        case .invalidUrl: return "上传地址配置异常"
        case .unreadableFile: return "无法读取所选文件"
        case .httpFailure(let msg): return msg
        case .missingUploadId: return "初始化分片上传失败"
        case .missingETag: return "缺少分片校验信息"
        case .noSuchUpload: return "上传会话已失效"
        }
    }
}

/// 基于阿里云 ESA 边缘代理的流式文件上传与加速读取封装（客户端零阿里云永久密钥）：
/// - < 10 MB：单次 PUT 到 `{apiBaseUrl}/storage/<yyyyMMdd>/<uuid>[.<ext>]`
/// - >= 10 MB：自动切换 5 MB 分片并发上传（3 并发、单片重试、24h 断点续传、支持取消与碎片清理）
/// - 读取附件时同步计算 30 分钟窗口稳定的 HMAC-SHA256 签名，命中 ESA 边缘缓存加速
public final class OssUploader: Sendable {
    public static let multipartThresholdBytes: Int64 = 10 * 1024 * 1024
    public static let defaultChunkSizeBytes: Int64 = 5 * 1024 * 1024
    private static let maxOssParts: Int64 = 10_000
    private static let uploadConcurrency = 3
    private static let partMaxRetries = 3

    private static let imageExtensionMimeMap: [String: String] = [
        "gif": "image/gif",
        "jpg": "image/jpeg",
        "jpeg": "image/jpeg",
        "png": "image/png",
        "webp": "image/webp",
        "bmp": "image/bmp",
        "avif": "image/avif",
        "heic": "image/heic",
        "heif": "image/heif"
    ]

    private static let videoExtensionMimeMap: [String: String] = [
        "mp4": "video/mp4",
        "m4v": "video/x-m4v",
        "webm": "video/webm",
        "mov": "video/quicktime",
        "mkv": "video/x-matroska",
        "ogv": "video/ogg",
        "3gp": "video/3gpp",
        "avi": "video/x-msvideo",
        "flv": "video/x-flv",
        "mpeg": "video/mpeg",
        "mpg": "video/mpeg"
    ]

    public let config: CloudConfig
    private let session: URLSession
    private let checkpointStore: any UploadCheckpointStore

    public init(
        config: CloudConfig,
        session: URLSession = .shared,
        checkpointStore: any UploadCheckpointStore = InMemoryCheckpointStore()
    ) {
        self.config = config
        self.session = session
        self.checkpointStore = checkpointStore
    }

    public static func isCancellationError(_ error: Error) -> Bool {
        if error is CancellationError {
            return true
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return true
        }
        return Task.isCancelled
    }

    public func uploadData(
        _ data: Data,
        fileName: String,
        mimeType: String?,
        width: Int? = nil,
        height: Int? = nil,
        durationMs: Int64? = nil,
        onProgress: @escaping @Sendable (UploadProgress) -> Void = { _ in }
    ) async throws -> FileBody {
        guard config.isConfigured else {
            throw OssUploadError.notConfigured
        }

        let ext = Self.sanitizeFileExtension(fileName)
        let resolvedMime = Self.inferMimeType(rawMime: mimeType, fileName: fileName)
        let storagePath = generateStoragePath(ext: ext)

        guard let url = URL(string: buildStorageUrl(storagePath)) else {
            throw OssUploadError.invalidUrl
        }

        onProgress(UploadProgress(
            fileName: fileName,
            uploadedBytes: 0,
            totalBytes: Int64(data.count),
            percent: 0,
            resumed: false
        ))

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue(resolvedMime, forHTTPHeaderField: "Content-Type")
        request.setValue(config.normalizedAppToken, forHTTPHeaderField: "X-Gua-Token")

        let (_, response): (Data, URLResponse)
        do {
            (_, response) = try await session.upload(for: request, from: data)
        } catch {
            if Self.isCancellationError(error) {
                throw CancellationError()
            }
            throw error
        }
        guard let httpResp = response as? HTTPURLResponse, (200...299).contains(httpResp.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw OssUploadError.httpFailure("上传失败 (\(code))")
        }

        onProgress(UploadProgress(
            fileName: fileName,
            uploadedBytes: Int64(data.count),
            totalBytes: Int64(data.count),
            percent: 100,
            resumed: false
        ))

        return FileBody(
            kind: Self.resolveFileKind(mime: resolvedMime, ext: ext),
            url: buildStorageUrl(storagePath),
            fileName: fileName,
            mime: resolvedMime,
            size: Int64(data.count),
            w: width,
            h: height,
            dur: durationMs
        )
    }

    /// 面向本地文件 URL 的直传/分片并发上传入口（恒定内存占用，支持进度、取消与 24h 断点续传）。
    public func uploadFile(
        fileUrl: URL,
        fileName: String,
        mimeType: String?,
        fingerprintToken: String,
        width: Int? = nil,
        height: Int? = nil,
        durationMs: Int64? = nil,
        onProgress: @escaping @Sendable (UploadProgress) -> Void = { _ in }
    ) async throws -> FileBody {
        guard config.isConfigured else {
            throw OssUploadError.notConfigured
        }

        let attrs = try FileManager.default.attributesOfItem(atPath: fileUrl.path)
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let ext = Self.sanitizeFileExtension(fileName)
        let resolvedMime = Self.inferMimeType(rawMime: mimeType, fileName: fileName)

        let finalPath: String
        if fileSize < Self.multipartThresholdBytes {
            finalPath = try await uploadSingleFile(
                fileUrl: fileUrl,
                fileName: fileName,
                mime: resolvedMime,
                ext: ext,
                fileSize: fileSize,
                onProgress: onProgress
            )
        } else {
            let fingerprint = "\(config.normalizedBaseUrl)|\(fileName)|\(fileSize)|\(fingerprintToken)"
            finalPath = try await uploadMultipartFile(
                fileUrl: fileUrl,
                fileName: fileName,
                mime: resolvedMime,
                ext: ext,
                fileSize: fileSize,
                fingerprint: fingerprint,
                onProgress: onProgress
            )
        }

        return FileBody(
            kind: Self.resolveFileKind(mime: resolvedMime, ext: ext),
            url: buildStorageUrl(finalPath),
            fileName: fileName,
            mime: resolvedMime,
            size: fileSize,
            w: width,
            h: height,
            dur: durationMs
        )
    }

    /// 为经由 ESA 边缘加速的存储链接同步附加 30 分钟窗口稳定的 `?exp=&sig=` 签名。
    /// 外部非本端链接或已带签名的链接原样返回。
    public func resolveSignedGetUrl(
        _ rawUrl: String,
        nowSec: Int64 = Int64(Date().timeIntervalSince1970)
    ) -> String {
        EdgeMediaSigner.resolveSignedMediaUrl(config: config, rawUrl: rawUrl, nowSec: nowSec)
    }

    // MARK: - Private upload helpers

    private func uploadSingleFile(
        fileUrl: URL,
        fileName: String,
        mime: String,
        ext: String,
        fileSize: Int64,
        onProgress: @escaping @Sendable (UploadProgress) -> Void
    ) async throws -> String {
        let storagePath = generateStoragePath(ext: ext)
        guard let url = URL(string: buildStorageUrl(storagePath)) else {
            throw OssUploadError.invalidUrl
        }

        onProgress(UploadProgress(
            fileName: fileName,
            uploadedBytes: 0,
            totalBytes: fileSize,
            percent: 0,
            resumed: false
        ))

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue(mime, forHTTPHeaderField: "Content-Type")
        request.setValue(config.normalizedAppToken, forHTTPHeaderField: "X-Gua-Token")

        let (_, response): (Data, URLResponse)
        do {
            (_, response) = try await session.upload(for: request, fromFile: fileUrl)
        } catch {
            if Self.isCancellationError(error) {
                throw CancellationError()
            }
            throw error
        }
        guard let httpResp = response as? HTTPURLResponse, (200...299).contains(httpResp.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw OssUploadError.httpFailure("上传失败 (\(code))")
        }

        onProgress(UploadProgress(
            fileName: fileName,
            uploadedBytes: fileSize,
            totalBytes: fileSize,
            percent: 100,
            resumed: false
        ))
        return storagePath
    }

    private func uploadMultipartFile(
        fileUrl: URL,
        fileName: String,
        mime: String,
        ext: String,
        fileSize: Int64,
        fingerprint: String,
        onProgress: @escaping @Sendable (UploadProgress) -> Void
    ) async throws -> String {
        let existing = checkpointStore.get(fingerprint)
        let resumed: Bool
        var checkpoint: UploadCheckpoint
        if let existing, existing.chunkSize > 0 {
            resumed = !existing.completedParts.isEmpty
            checkpoint = existing
        } else {
            resumed = false
            let storagePath = generateStoragePath(ext: ext)
            let chunkSize = Self.computeChunkSize(totalBytes: fileSize)
            let uploadId = try await initiateMultipart(storagePath: storagePath, mime: mime)
            checkpoint = UploadCheckpoint(
                objectKey: storagePath,
                uploadId: uploadId,
                chunkSize: chunkSize,
                completedParts: [:],
                updatedAt: Int64(Date().timeIntervalSince1970 * 1000)
            )
            checkpointStore.put(fingerprint, checkpoint: checkpoint)
        }

        do {
            return try await runMultipartUpload(
                fileUrl: fileUrl,
                fileName: fileName,
                fileSize: fileSize,
                fingerprint: fingerprint,
                checkpoint: checkpoint,
                resumed: resumed,
                onProgress: onProgress
            )
        } catch OssUploadError.noSuchUpload {
            checkpointStore.remove(fingerprint)
            let freshPath = generateStoragePath(ext: ext)
            let chunkSize = Self.computeChunkSize(totalBytes: fileSize)
            let uploadId = try await initiateMultipart(storagePath: freshPath, mime: mime)
            let freshCp = UploadCheckpoint(
                objectKey: freshPath,
                uploadId: uploadId,
                chunkSize: chunkSize,
                completedParts: [:],
                updatedAt: Int64(Date().timeIntervalSince1970 * 1000)
            )
            checkpointStore.put(fingerprint, checkpoint: freshCp)
            return try await runMultipartUpload(
                fileUrl: fileUrl,
                fileName: fileName,
                fileSize: fileSize,
                fingerprint: fingerprint,
                checkpoint: freshCp,
                resumed: false,
                onProgress: onProgress
            )
        }
    }

    private func runMultipartUpload(
        fileUrl: URL,
        fileName: String,
        fileSize: Int64,
        fingerprint: String,
        checkpoint: UploadCheckpoint,
        resumed: Bool,
        onProgress: @escaping @Sendable (UploadProgress) -> Void
    ) async throws -> String {
        let storagePath = checkpoint.objectKey
        let uploadId = checkpoint.uploadId
        let chunkSize = checkpoint.chunkSize
        let totalParts = Int((fileSize + chunkSize - 1) / chunkSize)
        var completedParts = checkpoint.completedParts

        func partLength(_ partNumber: Int) -> Int64 {
            let start = Int64(partNumber - 1) * chunkSize
            return min(chunkSize, fileSize - start)
        }

        func emitProgress(_ parts: [Int: String]) {
            let uploaded = parts.keys.reduce(Int64(0)) { $0 + partLength($1) }
            let clamped = min(fileSize, uploaded)
            let pct = fileSize > 0 ? min(99, Int((clamped * 100) / fileSize)) : 100
            onProgress(UploadProgress(
                fileName: fileName,
                uploadedBytes: clamped,
                totalBytes: fileSize,
                percent: pct,
                resumed: resumed
            ))
        }

        emitProgress(completedParts)
        let pendingParts = (1...totalParts).filter { completedParts[$0] == nil }

        do {
            try await withThrowingTaskGroup(of: (Int, String).self) { group in
                var iterator = pendingParts.makeIterator()
                for _ in 0..<min(Self.uploadConcurrency, pendingParts.count) {
                    if let partNumber = iterator.next() {
                        let offset = UInt64(Int64(partNumber - 1) * chunkSize)
                        let length = Int(partLength(partNumber))
                        group.addTask {
                            try Task.checkCancellation()
                            let chunkData = try Self.readChunk(fileUrl: fileUrl, offset: offset, length: length)
                            let etag = try await self.uploadPartWithRetry(
                                storagePath: storagePath,
                                uploadId: uploadId,
                                partNumber: partNumber,
                                data: chunkData
                            )
                            return (partNumber, etag)
                        }
                    }
                }

                for try await (partNumber, etag) in group {
                    completedParts[partNumber] = etag
                    checkpointStore.put(
                        fingerprint,
                        checkpoint: UploadCheckpoint(
                            objectKey: storagePath,
                            uploadId: uploadId,
                            chunkSize: chunkSize,
                            completedParts: completedParts,
                            updatedAt: Int64(Date().timeIntervalSince1970 * 1000)
                        )
                    )
                    emitProgress(completedParts)

                    if let nextPart = iterator.next() {
                        let offset = UInt64(Int64(nextPart - 1) * chunkSize)
                        let length = Int(partLength(nextPart))
                        group.addTask {
                            try Task.checkCancellation()
                            let chunkData = try Self.readChunk(fileUrl: fileUrl, offset: offset, length: length)
                            let nextEtag = try await self.uploadPartWithRetry(
                                storagePath: storagePath,
                                uploadId: uploadId,
                                partNumber: nextPart,
                                data: chunkData
                            )
                            return (nextPart, nextEtag)
                        }
                    }
                }
            }

            try await completeMultipart(
                storagePath: storagePath,
                uploadId: uploadId,
                completedParts: completedParts
            )
            checkpointStore.remove(fingerprint)
            onProgress(UploadProgress(
                fileName: fileName,
                uploadedBytes: fileSize,
                totalBytes: fileSize,
                percent: 100,
                resumed: resumed
            ))
            return storagePath
        } catch {
            if Self.isCancellationError(error) {
                checkpointStore.remove(fingerprint)
                Task.detached(priority: .utility) { [self] in
                    await self.abortMultipart(storagePath: storagePath, uploadId: uploadId)
                }
                throw CancellationError()
            }
            throw error
        }
    }

    private func uploadPartWithRetry(
        storagePath: String,
        uploadId: String,
        partNumber: Int,
        data: Data
    ) async throws -> String {
        var lastError: Error?
        for attempt in 1...Self.partMaxRetries {
            try Task.checkCancellation()
            do {
                let subResource = "partNumber=\(partNumber)&uploadId=\(uploadId)"
                let contentType = "application/octet-stream"
                guard let url = URL(string: "\(buildStorageUrl(storagePath))?\(subResource)") else {
                    throw OssUploadError.invalidUrl
                }
                var request = URLRequest(url: url)
                request.httpMethod = "PUT"
                request.setValue(contentType, forHTTPHeaderField: "Content-Type")
                request.setValue(config.normalizedAppToken, forHTTPHeaderField: "X-Gua-Token")

                let (respData, response) = try await session.upload(for: request, from: data)
                guard let httpResp = response as? HTTPURLResponse else {
                    throw OssUploadError.httpFailure("分片 #\(partNumber) 上传失败")
                }
                let bodyText = String(data: respData, encoding: .utf8) ?? ""
                if httpResp.statusCode == 404 && bodyText.contains("NoSuchUpload") {
                    throw OssUploadError.noSuchUpload
                }
                guard (200...299).contains(httpResp.statusCode) else {
                    throw OssUploadError.httpFailure("分片 #\(partNumber) 上传失败 (\(httpResp.statusCode))")
                }
                guard let etag = httpResp.value(forHTTPHeaderField: "ETag") else {
                    throw OssUploadError.missingETag
                }
                return etag
            } catch OssUploadError.noSuchUpload {
                throw OssUploadError.noSuchUpload
            } catch {
                if Self.isCancellationError(error) {
                    throw CancellationError()
                }
                lastError = error
                if attempt < Self.partMaxRetries {
                    do {
                        try await Task.sleep(for: .seconds(attempt))
                    } catch {
                        throw CancellationError()
                    }
                }
            }
        }
        throw lastError ?? OssUploadError.httpFailure("分片 #\(partNumber) 上传失败")
    }

    private func initiateMultipart(storagePath: String, mime: String) async throws -> String {
        guard let url = URL(string: "\(buildStorageUrl(storagePath))?uploads") else {
            throw OssUploadError.invalidUrl
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(mime, forHTTPHeaderField: "Content-Type")
        request.setValue(config.normalizedAppToken, forHTTPHeaderField: "X-Gua-Token")

        let (respData, response): (Data, URLResponse)
        do {
            (respData, response) = try await session.data(for: request)
        } catch {
            if Self.isCancellationError(error) {
                throw CancellationError()
            }
            throw error
        }
        guard let httpResp = response as? HTTPURLResponse, (200...299).contains(httpResp.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw OssUploadError.httpFailure("初始化上传失败 (\(code))")
        }
        let xml = String(data: respData, encoding: .utf8) ?? ""
        guard let uploadId = Self.extractUploadIdFromXml(xml) else {
            throw OssUploadError.missingUploadId
        }
        return uploadId
    }

    private func completeMultipart(
        storagePath: String,
        uploadId: String,
        completedParts: [Int: String]
    ) async throws {
        let xmlBody = Self.buildCompleteMultipartXml(completedParts)
        let contentType = "application/xml"
        guard let url = URL(string: "\(buildStorageUrl(storagePath))?uploadId=\(uploadId)") else {
            throw OssUploadError.invalidUrl
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue(config.normalizedAppToken, forHTTPHeaderField: "X-Gua-Token")

        let (respData, response): (Data, URLResponse)
        do {
            (respData, response) = try await session.upload(for: request, from: Data(xmlBody.utf8))
        } catch {
            if Self.isCancellationError(error) {
                throw CancellationError()
            }
            throw error
        }
        guard let httpResp = response as? HTTPURLResponse else {
            throw OssUploadError.httpFailure("合并文件失败")
        }
        let bodyText = String(data: respData, encoding: .utf8) ?? ""
        if httpResp.statusCode == 404 && bodyText.contains("NoSuchUpload") {
            throw OssUploadError.noSuchUpload
        }
        guard (200...299).contains(httpResp.statusCode) else {
            throw OssUploadError.httpFailure("合并文件失败 (\(httpResp.statusCode))")
        }
    }

    private func abortMultipart(storagePath: String, uploadId: String) async {
        guard let url = URL(string: "\(buildStorageUrl(storagePath))?uploadId=\(uploadId)") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.timeoutInterval = 5
        request.setValue(config.normalizedAppToken, forHTTPHeaderField: "X-Gua-Token")
        _ = try? await session.data(for: request)
    }

    private func generateStoragePath(ext: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd"
        let dayPrefix = formatter.string(from: Date())
        let rand = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(12)
        let cleanExt = Self.isValidExtension(ext) ? ext : ""
        if cleanExt.isEmpty {
            return "\(dayPrefix)/\(rand)"
        }
        return "\(dayPrefix)/\(rand).\(cleanExt)"
    }

    private func buildStorageUrl(_ storagePath: String) -> String {
        "\(config.normalizedBaseUrl)/storage/\(storagePath)"
    }

    private static func readChunk(fileUrl: URL, offset: UInt64, length: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: fileUrl)
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        guard let data = try handle.read(upToCount: length), data.count == length else {
            throw OssUploadError.unreadableFile
        }
        return data
    }

    // MARK: - Static pure helpers (unit tested)

    private static func isValidExtension(_ ext: String) -> Bool {
        guard !ext.isEmpty && ext.count <= 8 else { return false }
        return ext.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 97 && scalar.value <= 122) || // a-z
            (scalar.value >= 48 && scalar.value <= 57)     // 0-9
        }
    }

    public static func sanitizeFileExtension(_ fileName: String) -> String {
        guard let dotIndex = fileName.lastIndex(of: ".") else { return "" }
        let raw = String(fileName[fileName.index(after: dotIndex)...]).lowercased()
        return isValidExtension(raw) ? raw : ""
    }

    public static func computeChunkSize(totalBytes: Int64) -> Int64 {
        if totalBytes <= defaultChunkSizeBytes * maxOssParts {
            return defaultChunkSizeBytes
        }
        let minRequired = (totalBytes + maxOssParts - 1) / maxOssParts
        let mb: Int64 = 1024 * 1024
        return ((minRequired + mb - 1) / mb) * mb
    }

    public static func extractUploadIdFromXml(_ xml: String) -> String? {
        guard let startRange = xml.range(of: "<UploadId>"),
              let endRange = xml.range(of: "</UploadId>", range: startRange.upperBound..<xml.endIndex) else {
            return nil
        }
        let id = String(xml[startRange.upperBound..<endRange.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return id.isEmpty ? nil : id
    }

    public static func buildCompleteMultipartXml(_ completedParts: [Int: String]) -> String {
        let partsXml = completedParts
            .sorted { $0.key < $1.key }
            .map { partNum, etag in
                let normalized = etag.hasPrefix("\"") ? etag : "\"\(etag)\""
                let escaped = normalized
                    .replacingOccurrences(of: "&", with: "&amp;")
                    .replacingOccurrences(of: "<", with: "&lt;")
                    .replacingOccurrences(of: ">", with: "&gt;")
                return "<Part><PartNumber>\(partNum)</PartNumber><ETag>\(escaped)</ETag></Part>"
            }
            .joined()
        return "<CompleteMultipartUpload>\(partsXml)</CompleteMultipartUpload>"
    }

    public static func inferMimeType(rawMime: String?, fileName: String) -> String {
        let trimmed = rawMime?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmed.isEmpty && trimmed.lowercased() != "application/octet-stream" {
            return trimmed
        }
        let ext = sanitizeFileExtension(fileName)
        if !ext.isEmpty {
            if let img = imageExtensionMimeMap[ext] { return img }
            if let vid = videoExtensionMimeMap[ext] { return vid }
        }
        return "application/octet-stream"
    }

    public static func resolveFileKind(mime: String, ext: String) -> String {
        let cleanMime = mime.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanExt = ext.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if cleanMime == "image/gif" || cleanExt == "gif" {
            return FileKinds.gif
        }
        if cleanMime.hasPrefix("image/") || imageExtensionMimeMap[cleanExt] != nil {
            return FileKinds.image
        }
        if cleanMime.hasPrefix("video/") || videoExtensionMimeMap[cleanExt] != nil {
            return FileKinds.video
        }
        return FileKinds.file
    }
}
