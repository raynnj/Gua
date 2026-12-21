import AVFoundation
import CoreGraphics
import GuaCore
import SwiftUI

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

private final class CachedCGImage: @unchecked Sendable {
    let image: CGImage
    init(_ image: CGImage) { self.image = image }
}

private final class VideoThumbnailCache: @unchecked Sendable {
    static let shared = VideoThumbnailCache()
    private let cache = NSCache<NSString, CachedCGImage>()

    private init() {
        cache.countLimit = 24
    }

    func get(_ key: String) -> CGImage? {
        cache.object(forKey: key as NSString)?.image
    }

    func set(_ image: CGImage, forKey key: String) {
        cache.setObject(CachedCGImage(image), forKey: key as NSString)
    }
}

#if os(iOS)
private struct AVPlayerLayerView: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> PlayerHostView {
        let view = PlayerHostView()
        view.playerLayer.videoGravity = .resizeAspect
        view.playerLayer.player = player
        return view
    }

    func updateUIView(_ uiView: PlayerHostView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
    }

    final class PlayerHostView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}
#elseif os(macOS)
private struct AVPlayerLayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> PlayerHostView {
        let view = PlayerHostView()
        view.playerLayer.videoGravity = .resizeAspect
        view.playerLayer.player = player
        return view
    }

    func updateNSView(_ nsView: PlayerHostView, context: Context) {
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
    }

    final class PlayerHostView: NSView {
        let playerLayer = AVPlayerLayer()

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer = playerLayer
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }
    }
}
#endif

/// 聊天消息区视频内嵌卡片（iOS + macOS 通用）：
/// - 默认展示首帧预览、时长与播放按钮
/// - 点击直接在消息流内播放（使用 AVPlayerLayer，不修改全局音频会话，避免压低房内语音）
/// - 支持静音、拖拽进度、全屏放大及外部打开降级
public struct InlineVideoAttachmentView: View {
    public let file: FileBody
    public let resolveMediaUrl: (String) -> String
    public let onOpenFullscreen: (FileBody) -> Void
    public let onOpenExternally: (FileBody) -> Void

    @State private var aspect: CGFloat
    @State private var isInlineActive = false
    @State private var playbackFailed = false
    @State private var activeSignedUrl: String?
    @State private var thumbnail: CGImage?

    public init(
        file: FileBody,
        resolveMediaUrl: @escaping (String) -> String,
        onOpenFullscreen: @escaping (FileBody) -> Void,
        onOpenExternally: @escaping (FileBody) -> Void
    ) {
        self.file = file
        self.resolveMediaUrl = resolveMediaUrl
        self.onOpenFullscreen = onOpenFullscreen
        self.onOpenExternally = onOpenExternally
        let initialAspect: CGFloat = {
            if let w = file.w, let h = file.h, w > 0, h > 0 {
                return min(max(CGFloat(w) / CGFloat(h), 0.6), 2.2)
            }
            return 16.0 / 9.0
        }()
        _aspect = State(initialValue: initialAspect)
        _thumbnail = State(initialValue: VideoThumbnailCache.shared.get(file.url))
    }

    public var body: some View {
        if playbackFailed {
            Button {
                onOpenExternally(file)
            } label: {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(GuaColors.accent.opacity(0.16))
                        Image(systemName: "video.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(Color(hex: 0x38BDF8))
                    }
                    .frame(width: 36, height: 36)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(file.fileName)
                            .font(.system(size: 13))
                            .foregroundStyle(GuaColors.textPrimary)
                            .lineLimit(1)
                        Text("\(GuaFormatters.fileSize(file.size)) · 当前格式需外部打开")
                            .font(.system(size: 11))
                            .foregroundStyle(GuaColors.textSecondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: 240, alignment: .leading)
                .background(GuaColors.surface)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(GuaColors.border, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
        } else {
            ZStack {
                Color.black
                if !isInlineActive {
                    previewLayer
                } else if let urlStr = activeSignedUrl ?? Optional(resolveMediaUrl(file.url)),
                          let url = URL(string: urlStr) {
                    EmbeddedAVPlayerBox(
                        videoURL: url,
                        compact: true,
                        onVideoAspectRatio: { ratio in
                            aspect = min(max(ratio, 0.6), 2.2)
                        },
                        onExpandFullscreen: {
                            isInlineActive = false
                            onOpenFullscreen(file)
                        },
                        onPlaybackError: {
                            isInlineActive = false
                            playbackFailed = true
                        }
                    )
                }
            }
            .frame(maxWidth: 250)
            .aspectRatio(aspect, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(GuaColors.border, lineWidth: 1)
            )
            .padding(.top, 4)
            .task(id: file.url) {
                isInlineActive = false
                playbackFailed = false
                activeSignedUrl = nil
                if let cached = VideoThumbnailCache.shared.get(file.url) {
                    thumbnail = cached
                    return
                }
                thumbnail = nil
                let signed = resolveMediaUrl(file.url)
                if let url = URL(string: signed) {
                    let loaded = await loadThumbnail(cacheKey: file.url, url: url)
                    guard !Task.isCancelled else { return }
                    thumbnail = loaded
                }
            }
        }
    }

    private var previewLayer: some View {
        ZStack {
            if let thumbnail {
                Image(decorative: thumbnail, scale: 1.0)
                    .resizable()
                    .scaledToFill()
            } else {
                LinearGradient(
                    colors: [Color(hex: 0x1A2033), Color(hex: 0x0E111B)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                Image(systemName: "video.fill")
                    .font(.system(size: 36))
                    .foregroundStyle(.white.opacity(0.16))
            }

            Button {
                activeSignedUrl = resolveMediaUrl(file.url)
                isInlineActive = true
            } label: {
                ZStack {
                    Circle()
                        .fill(Color.black.opacity(0.72))
                        .frame(width: 46, height: 46)
                        .overlay(Circle().stroke(Color.white.opacity(0.28), lineWidth: 1))
                    Image(systemName: "play.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(.white)
                        .offset(x: 1.5)
                }
            }
            .buttonStyle(.plain)

            VStack {
                Spacer()
                HStack(spacing: 8) {
                    Text((file.dur ?? 0) > 0 ? GuaFormatters.durationMs(file.dur ?? 0) : file.fileName)
                        .font((file.dur ?? 0) > 0 ? .system(size: 11, design: .monospaced) : .system(size: 11))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(GuaFormatters.fileSize(file.size))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.72))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    LinearGradient(
                        colors: [.clear, Color.black.opacity(0.74)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            }
        }
    }

    private func loadThumbnail(cacheKey: String, url: URL) async -> CGImage? {
        if let cached = VideoThumbnailCache.shared.get(cacheKey) {
            return cached
        }
        let work = Task.detached(priority: .utility) { () -> CGImage? in
            guard !Task.isCancelled else { return nil }
            let asset = AVURLAsset(url: url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 640, height: 640)
            do {
                let (cgImage, _) = try await generator.image(at: .zero)
                guard !Task.isCancelled else { return nil }
                VideoThumbnailCache.shared.set(cgImage, forKey: cacheKey)
                return cgImage
            } catch {
                return nil
            }
        }
        return await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
    }
}

public struct VideoFullscreenModalView: View {
    public let file: FileBody
    public let resolveMediaUrl: (String) -> String
    public let onOpenExternally: (FileBody) -> Void
    public let onDismiss: () -> Void

    @State private var playbackFailed = false
    @State private var cachedSignedUrl: String

    public init(
        file: FileBody,
        resolveMediaUrl: @escaping (String) -> String,
        onOpenExternally: @escaping (FileBody) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.file = file
        self.resolveMediaUrl = resolveMediaUrl
        self.onOpenExternally = onOpenExternally
        self.onDismiss = onDismiss
        self._cachedSignedUrl = State(initialValue: resolveMediaUrl(file.url))
    }

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if playbackFailed {
                VStack(spacing: 14) {
                    Text("当前视频格式暂不支持直接播放")
                        .font(.system(size: 14))
                        .foregroundStyle(GuaColors.textPrimary)

                    Button {
                        onDismiss()
                        onOpenExternally(file)
                    } label: {
                        Label("使用外部应用打开", systemImage: "arrow.up.right.square")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(GuaColors.accent)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            } else if let url = URL(string: cachedSignedUrl) {
                EmbeddedAVPlayerBox(
                    videoURL: url,
                    compact: false,
                    onVideoAspectRatio: { _ in },
                    onExpandFullscreen: nil,
                    onPlaybackError: { playbackFailed = true }
                )
            }

            VStack {
                HStack(spacing: 10) {
                    Text(file.fileName)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer()
                    GlassEffectContainer(spacing: 8) {
                        HStack(spacing: 8) {
                            Button {
                                onOpenExternally(file)
                            } label: {
                                Image(systemName: "arrow.up.right.square")
                                    .font(.system(size: 16))
                                    .foregroundStyle(.white)
                                    .frame(width: 34, height: 34)
                                    .glassEffect(.clear.interactive(), in: .circle)
                            }
                            .buttonStyle(.plain)

                            Button(action: onDismiss) {
                                Image(systemName: "xmark")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 34, height: 34)
                                    .glassEffect(.clear.interactive(), in: .circle)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(
                    LinearGradient(
                        colors: [Color.black.opacity(0.75), .clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                Spacer()
            }
        }
        #if os(macOS)
        .frame(minWidth: 720, minHeight: 460)
        #endif
    }
}

private struct EmbeddedAVPlayerBox: View {
    let videoURL: URL
    let compact: Bool
    let onVideoAspectRatio: (CGFloat) -> Void
    let onExpandFullscreen: (() -> Void)?
    let onPlaybackError: () -> Void

    @State private var player: AVPlayer?
    @State private var isPlaying = false
    @State private var isBuffering = true
    @State private var isMuted = false
    @State private var showControls = true
    @State private var durationSec: Double = 0
    @State private var positionSec: Double = 0
    @State private var isSeeking = false

    var body: some View {
        ZStack {
            if let player {
                AVPlayerLayerView(player: player)
            }

            Color.clear
                .contentShape(Rectangle())
                .onTapGesture {
                    showControls.toggle()
                }

            if isBuffering {
                ProgressView()
                    .tint(.white)
            } else if showControls || !isPlaying {
                Button(action: togglePlayPause) {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: compact ? 18 : 24))
                        .foregroundStyle(.white)
                        .frame(width: compact ? 42 : 54, height: compact ? 42 : 54)
                        .glassEffect(.clear.interactive(), in: .circle)
                }
                .buttonStyle(.plain)
            }

            if compact && (showControls || !isPlaying) {
                VStack {
                    HStack {
                        Spacer()
                        GlassEffectContainer(spacing: 6) {
                            HStack(spacing: 6) {
                                Button(action: toggleMute) {
                                    Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                        .font(.system(size: 13))
                                        .foregroundStyle(.white)
                                        .frame(width: 28, height: 28)
                                        .glassEffect(.clear.interactive(), in: .circle)
                                }
                                .buttonStyle(.plain)

                                if let onExpandFullscreen {
                                    Button(action: onExpandFullscreen) {
                                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                                            .font(.system(size: 12))
                                            .foregroundStyle(.white)
                                            .frame(width: 28, height: 28)
                                            .glassEffect(.clear.interactive(), in: .circle)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(6)
                    }
                    Spacer()
                }
            }

            if (showControls || !isPlaying) && durationSec > 0 {
                VStack {
                    Spacer()
                    VStack(spacing: 2) {
                        Slider(
                            value: Binding(
                                get: { min(max(positionSec, 0), durationSec) },
                                set: { newVal in
                                    isSeeking = true
                                    positionSec = newVal
                                }
                            ),
                            in: 0...max(durationSec, 0.1),
                            onEditingChanged: { editing in
                                if !editing {
                                    let target = CMTime(seconds: positionSec, preferredTimescale: 600)
                                    Task {
                                        _ = await player?.seek(to: target)
                                        isSeeking = false
                                    }
                                }
                            }
                        )
                        .tint(GuaColors.accent)

                        HStack {
                            Text(GuaFormatters.durationMs(Int64(positionSec * 1000)))
                            Spacer()
                            Text(GuaFormatters.durationMs(Int64(durationSec * 1000)))
                        }
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.85))
                    }
                    .padding(.horizontal, compact ? 8 : 14)
                    .padding(.vertical, compact ? 4 : 10)
                    .background(
                        LinearGradient(
                            colors: [.clear, Color.black.opacity(0.78)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                }
            }
        }
        .task(id: videoURL) {
            await setupAndMonitorPlayer()
        }
        .onDisappear {
            player?.pause()
            player = nil
            isPlaying = false
        }
    }

    private func togglePlayPause() {
        guard let player else { return }
        if isPlaying {
            player.pause()
            isPlaying = false
            showControls = true
        } else {
            if durationSec > 0 && positionSec >= durationSec - 0.25 {
                player.seek(to: .zero)
                positionSec = 0
            }
            player.play()
            isPlaying = true
        }
    }

    private func toggleMute() {
        isMuted.toggle()
        player?.isMuted = isMuted
    }

    private func setupAndMonitorPlayer() async {
        self.player?.pause()
        isPlaying = false
        isBuffering = true
        durationSec = 0
        positionSec = 0
        isSeeking = false

        let item = AVPlayerItem(url: videoURL)
        let avPlayer = AVPlayer(playerItem: item)
        avPlayer.isMuted = isMuted
        self.player = avPlayer

        defer {
            avPlayer.pause()
            if self.player === avPlayer {
                self.player = nil
            }
            isPlaying = false
        }

        if let tracks = try? await item.asset.loadTracks(withMediaType: .video),
           let videoTrack = tracks.first,
           let naturalSize = try? await videoTrack.load(.naturalSize),
           let transform = try? await videoTrack.load(.preferredTransform) {
            guard !Task.isCancelled else { return }
            let transformed = naturalSize.applying(transform)
            let w = abs(transformed.width)
            let h = abs(transformed.height)
            if w > 0, h > 0 {
                onVideoAspectRatio(w / h)
            }
        }

        if let cmDuration = try? await item.asset.load(.duration), cmDuration.seconds.isFinite && cmDuration.seconds > 0 {
            guard !Task.isCancelled else { return }
            durationSec = cmDuration.seconds
        }

        guard !Task.isCancelled else { return }

        avPlayer.play()
        isPlaying = true
        isBuffering = false

        while !Task.isCancelled {
            if item.status == .failed {
                onPlaybackError()
                return
            }
            if !isSeeking {
                let current = avPlayer.currentTime().seconds
                if current.isFinite && current >= 0 {
                    positionSec = current
                }
                if durationSec <= 0 {
                    let dur = item.duration.seconds
                    if dur.isFinite && dur > 0 {
                        durationSec = dur
                    }
                }
            }
            if durationSec > 0 && positionSec >= durationSec - 0.15 && avPlayer.timeControlStatus == .paused {
                isPlaying = false
                showControls = true
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }
}
