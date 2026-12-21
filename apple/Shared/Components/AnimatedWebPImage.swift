import CoreGraphics
import ImageIO
import SwiftUI

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// 跨平台（iOS + macOS）动图帧容器，由系统 ImageIO 原生解码 WebP / GIF / 静态图，零第三方依赖。
final class DecodedAnimatedFrames: @unchecked Sendable {
    let frames: [CGImage]
    let durations: [Double]
    let totalDuration: Double
    let estimatedCostBytes: Int
    #if os(iOS)
    let uiImage: UIImage?
    #endif

    init(frames: [CGImage], durations: [Double]) {
        self.frames = frames
        self.durations = durations
        self.totalDuration = max(durations.reduce(0, +), 0.1)
        self.estimatedCostBytes = max(
            1,
            frames.reduce(0) { acc, cg in
                acc + cg.bytesPerRow * cg.height
            }
        )
        #if os(iOS)
        if frames.count <= 1 {
            self.uiImage = frames.first.map { UIImage(cgImage: $0) }
        } else {
            let uiFrames = frames.map { UIImage(cgImage: $0) }
            self.uiImage = UIImage.animatedImage(with: uiFrames, duration: self.totalDuration)
        }
        #endif
    }

    func frame(atElapsed elapsed: TimeInterval) -> CGImage? {
        guard !frames.isEmpty else { return nil }
        if frames.count == 1 { return frames[0] }
        let mod = elapsed.truncatingRemainder(dividingBy: totalDuration)
        var acc: Double = 0
        for (idx, dur) in durations.enumerated() {
            acc += dur
            if mod < acc {
                return frames[idx]
            }
        }
        return frames.last
    }
}

final class AnimatedImageCache: @unchecked Sendable {
    static let shared = AnimatedImageCache()
    private static let emojiMaxPixelSize: CGFloat = 128
    private let cache = NSCache<NSString, DecodedAnimatedFrames>()

    private init() {
        cache.countLimit = 128
        cache.totalCostLimit = 64 * 1024 * 1024
    }

    func get(forKey key: String) -> DecodedAnimatedFrames? {
        cache.object(forKey: key as NSString)
    }

    func set(_ value: DecodedAnimatedFrames, forKey key: String) {
        cache.setObject(value, forKey: key as NSString, cost: value.estimatedCostBytes)
    }

    func cachedBundledEmoji(code: String) -> DecodedAnimatedFrames? {
        get(forKey: "emoji:\(code)")
    }

    func loadBundledEmojiAsync(code: String) async -> DecodedAnimatedFrames? {
        let key = "emoji:\(code)"
        if let cached = get(forKey: key) {
            return cached
        }
        let work = Task.detached(priority: .userInitiated) { [weak self] () -> DecodedAnimatedFrames? in
            guard !Task.isCancelled else { return nil }
            let url = Bundle.main.url(forResource: code, withExtension: "webp", subdirectory: "Emojis")
                ?? Bundle.main.url(forResource: code, withExtension: "webp")
            guard let url,
                  !Task.isCancelled,
                  let data = try? Data(contentsOf: url),
                  !Task.isCancelled,
                  let decoded = Self.decodeFrames(from: data, maxPixelSize: Self.emojiMaxPixelSize) else {
                return nil
            }
            self?.set(decoded, forKey: key)
            return decoded
        }
        return await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
    }

    static func decodeFramesAsync(from data: Data, maxPixelSize: CGFloat? = nil) async -> DecodedAnimatedFrames? {
        let work = Task.detached(priority: .userInitiated) { () -> DecodedAnimatedFrames? in
            guard !Task.isCancelled else { return nil }
            return Self.decodeFrames(from: data, maxPixelSize: maxPixelSize)
        }
        return await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
    }

    static func decodeFrames(from data: Data, maxPixelSize: CGFloat? = nil) -> DecodedAnimatedFrames? {
        guard !Task.isCancelled else { return nil }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { return nil }

        var frames: [CGImage] = []
        var durations: [Double] = []
        frames.reserveCapacity(count)
        durations.reserveCapacity(count)

        for idx in 0..<count {
            if Task.isCancelled { return nil }
            guard let cg = createCGImage(from: source, at: idx, maxPixelSize: maxPixelSize) else {
                continue
            }
            frames.append(cg)
            durations.append(count > 1 ? frameDuration(from: source, at: idx) : 1.0)
        }

        guard !Task.isCancelled, !frames.isEmpty else { return nil }
        return DecodedAnimatedFrames(frames: frames, durations: durations)
    }

    private static func createCGImage(
        from source: CGImageSource,
        at index: Int,
        maxPixelSize: CGFloat?
    ) -> CGImage? {
        if let maxPixelSize {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                kCGImageSourceCreateThumbnailWithTransform: true
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary)
        }
        return CGImageSourceCreateImageAtIndex(source, index, nil)
    }

    private static func frameDuration(from source: CGImageSource, at index: Int) -> Double {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] else {
            return 0.1
        }
        if let webp = props[kCGImagePropertyWebPDictionary] as? [CFString: Any] {
            if let unclamped = webp[kCGImagePropertyWebPUnclampedDelayTime] as? Double, unclamped > 0 {
                return max(unclamped, 0.02)
            }
            if let delay = webp[kCGImagePropertyWebPDelayTime] as? Double, delay > 0 {
                return max(delay, 0.02)
            }
        }
        if let gif = props[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
            if let unclamped = gif[kCGImagePropertyGIFUnclampedDelayTime] as? Double, unclamped > 0 {
                return max(unclamped, 0.02)
            }
            if let delay = gif[kCGImagePropertyGIFDelayTime] as? Double, delay > 0 {
                return max(delay, 0.02)
            }
        }
        return 0.1
    }
}

public enum MediaFillMode {
    case fit
    case fill
}

#if os(iOS)
private struct UIAnimatedImageView: UIViewRepresentable {
    let image: UIImage?
    var fillMode: MediaFillMode = .fit

    func makeUIView(context: Context) -> UIImageView {
        let view = UIImageView()
        view.contentMode = fillMode == .fill ? .scaleAspectFill : .scaleAspectFit
        view.clipsToBounds = true
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return view
    }

    func updateUIView(_ uiView: UIImageView, context: Context) {
        uiView.contentMode = fillMode == .fill ? .scaleAspectFill : .scaleAspectFit
        if uiView.image !== image {
            uiView.image = image
        }
    }
}
#endif

private struct CrossPlatformAnimatedImageView: View {
    let decoded: DecodedAnimatedFrames
    let fillMode: MediaFillMode
    @State private var startDate = Date()

    var body: some View {
        #if os(iOS)
        UIAnimatedImageView(image: decoded.uiImage, fillMode: fillMode)
        #elseif os(macOS)
        if decoded.frames.count <= 1, let cg = decoded.frames.first {
            renderCGImage(cg)
        } else {
            TimelineView(.periodic(from: startDate, by: 1.0 / 24.0)) { context in
                let elapsed = max(0, context.date.timeIntervalSince(startDate))
                if let cg = decoded.frame(atElapsed: elapsed) {
                    renderCGImage(cg)
                }
            }
        }
        #endif
    }

    @ViewBuilder
    private func renderCGImage(_ cg: CGImage) -> some View {
        let img = Image(decorative: cg, scale: 1.0)
            .resizable()
        if fillMode == .fill {
            img.scaledToFill()
        } else {
            img.scaledToFit()
        }
    }
}

/// 本地 68 套动图 WebP 表情组件（iOS + macOS 通用，异步后台解码，不阻塞主线程）。
public struct CustomEmojiIconView: View {
    public let code: String
    public let size: CGFloat

    @State private var decoded: DecodedAnimatedFrames?
    @State private var loadFailed = false

    public init(code: String, size: CGFloat) {
        self.code = code
        self.size = size
        self._decoded = State(initialValue: AnimatedImageCache.shared.cachedBundledEmoji(code: code))
    }

    public var body: some View {
        Group {
            if let decoded {
                CrossPlatformAnimatedImageView(decoded: decoded, fillMode: .fit)
            } else if loadFailed {
                Text("::\(code)::")
                    .font(.caption2)
                    .foregroundStyle(GuaColors.textSecondary)
            } else {
                Color.clear
            }
        }
        .frame(width: size, height: size)
        .task(id: code) {
            if let cached = AnimatedImageCache.shared.cachedBundledEmoji(code: code) {
                decoded = cached
                loadFailed = false
                return
            }
            decoded = nil
            loadFailed = false
            let loaded = await AnimatedImageCache.shared.loadBundledEmojiAsync(code: code)
            guard !Task.isCancelled else { return }
            if let loaded {
                decoded = loaded
                loadFailed = false
            } else {
                loadFailed = true
            }
        }
    }
}

/// 远端图片 / GIF / WebP 异步加载视图（支持私桶签名链接与动图播放，iOS + macOS 通用）。
public struct RemoteMediaImageView: View {
    public let cacheKey: String
    public let signedUrlString: String
    public let fillMode: MediaFillMode

    @State private var loadedFrames: DecodedAnimatedFrames?
    @State private var failed = false

    public init(
        cacheKey: String,
        signedUrlString: String,
        fillMode: MediaFillMode = .fill
    ) {
        self.cacheKey = cacheKey
        self.signedUrlString = signedUrlString
        self.fillMode = fillMode
    }

    public var body: some View {
        ZStack {
            GuaColors.surface
            if let loadedFrames {
                CrossPlatformAnimatedImageView(decoded: loadedFrames, fillMode: fillMode)
            } else if failed {
                Image(systemName: "photo")
                    .font(.title3)
                    .foregroundStyle(GuaColors.textSecondary)
            } else {
                ProgressView()
                    .tint(.white.opacity(0.6))
            }
        }
        .task(id: cacheKey) {
            if let cached = AnimatedImageCache.shared.get(forKey: "remote:\(cacheKey)") {
                loadedFrames = cached
                failed = false
                return
            }
            loadedFrames = nil
            failed = false
            guard let url = URL(string: signedUrlString) else {
                failed = true
                return
            }
            do {
                let (data, response) = try await URLSession.shared.data(from: url)
                guard !Task.isCancelled else { return }
                guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    failed = true
                    return
                }
                let decoded = await AnimatedImageCache.decodeFramesAsync(from: data, maxPixelSize: 1080)
                guard !Task.isCancelled else { return }
                if let decoded {
                    AnimatedImageCache.shared.set(decoded, forKey: "remote:\(cacheKey)")
                    loadedFrames = decoded
                    failed = false
                } else {
                    failed = true
                }
            } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled || Task.isCancelled {
                    return
                }
                failed = true
            }
        }
    }
}
