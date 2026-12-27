import GuaCore
import SwiftUI

/// 房间顶部圆形语音控制按钮（麦克风 / 闭耳）。
public struct HeaderVoiceButton: View {
    public let systemName: String
    public var showSlash: Bool = false
    public let activeAlert: Bool
    public let alertColor: Color
    public let onClick: () -> Void

    public init(
        systemName: String,
        showSlash: Bool = false,
        activeAlert: Bool,
        alertColor: Color,
        onClick: @escaping () -> Void
    ) {
        self.systemName = systemName
        self.showSlash = showSlash
        self.activeAlert = activeAlert
        self.alertColor = alertColor
        self.onClick = onClick
    }

    public var body: some View {
        Button(action: onClick) {
            ZStack {
                Image(systemName: systemName)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(activeAlert ? alertColor : GuaColors.textPrimary)
                if showSlash {
                    Capsule()
                        .fill(alertColor)
                        .frame(width: 20, height: 1.8)
                        .rotationEffect(.degrees(-45))
                }
            }
            .frame(width: 36, height: 36)
            .glassEffect(
                activeAlert
                    ? .regular.tint(alertColor.opacity(0.32)).interactive()
                    : .regular.interactive(),
                in: .circle
            )
        }
        .buttonStyle(.plain)
    }
}

/// 顶栏下方紧凑断线提示条（仅在语音连接彻底断开后显示，提供手动重连入口）。
public struct VoiceDisconnectedBannerView: View {
    public let hint: String?
    public let onReconnect: () -> Void

    public init(hint: String? = nil, onReconnect: @escaping () -> Void) {
        self.hint = hint
        self.onReconnect = onReconnect
    }

    public var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(GuaColors.liveRed)
                .frame(width: 7, height: 7)

            Text(hint ?? "语音连接已断开")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(GuaColors.textPrimary)
                .lineLimit(1)

            Spacer(minLength: 8)

            Button(action: onReconnect) {
                Text("重新连接")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(GuaColors.accent)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(GuaColors.liveRed.opacity(0.14))
        .overlay(alignment: .bottom) {
            Rectangle().fill(GuaColors.liveRed.opacity(0.28)).frame(height: 0.5)
        }
    }
}

/// 附件上传进度条（支持续传徽标与取消按钮）。
public struct UploadProgressBannerView: View {
    public let progress: UploadProgress
    public let onCancel: () -> Void

    public init(progress: UploadProgress, onCancel: @escaping () -> Void) {
        self.progress = progress
        self.onCancel = onCancel
    }

    public var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Text(progress.fileName)
                        .font(.system(size: 12))
                        .foregroundStyle(GuaColors.textPrimary)
                        .lineLimit(1)
                    if progress.resumed {
                        Text("续传中")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(GuaColors.speaking)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(GuaColors.speaking.opacity(0.16))
                            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text("\(GuaFormatters.fileSize(progress.uploadedBytes)) / \(GuaFormatters.fileSize(progress.totalBytes)) · \(progress.percent)%")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(GuaColors.textSecondary)

                Button(action: onCancel) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(GuaColors.textSecondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("取消上传")
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color.white.opacity(0.10))
                    RoundedRectangle(cornerRadius: 2)
                        .fill(GuaColors.accentGradient)
                        .frame(width: geo.size.width * CGFloat(min(max(progress.percent, 0), 100)) / 100.0)
                }
            }
            .frame(height: 4)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(GuaColors.surface)
        .overlay(alignment: .top) {
            Rectangle().fill(GuaColors.border).frame(height: 0.5)
        }
    }
}

/// 所有消息（含自己）统一左对齐渲染。
public struct LeftAlignedMessageRowView: View {
    public let item: ChatItem
    public let isSelf: Bool
    public let resolveMediaUrl: (String) -> String
    public let onOpenImage: (FileBody) -> Void
    public let onOpenFullscreenVideo: (FileBody) -> Void
    public let onOpenExternally: (FileBody) -> Void

    public init(
        item: ChatItem,
        isSelf: Bool,
        resolveMediaUrl: @escaping (String) -> String,
        onOpenImage: @escaping (FileBody) -> Void,
        onOpenFullscreenVideo: @escaping (FileBody) -> Void,
        onOpenExternally: @escaping (FileBody) -> Void
    ) {
        self.item = item
        self.isSelf = isSelf
        self.resolveMediaUrl = resolveMediaUrl
        self.onOpenImage = onOpenImage
        self.onOpenFullscreenVideo = onOpenFullscreenVideo
        self.onOpenExternally = onOpenExternally
    }

    public var body: some View {
        HStack(alignment: .top, spacing: 10) {
            PresetAvatarView(avatarId: item.avatar, size: 32)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(isSelf ? GuaColors.selfName : GuaColors.textPrimary)

                    Text(GuaFormatters.timeHHmm(tsMs: item.ts))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(GuaColors.textSecondary)
                }

                switch item.type {
                case ChatTypes.text:
                    if let body = item.decodeTextBody() {
                        EmojiRichTextView(text: body.text)
                    }
                case ChatTypes.file:
                    if let file = item.decodeFileBody() {
                        FileAttachmentCardView(
                            file: file,
                            resolveMediaUrl: resolveMediaUrl,
                            onOpenImage: onOpenImage,
                            onOpenFullscreenVideo: onOpenFullscreenVideo,
                            onOpenExternally: onOpenExternally
                        )
                    }
                default:
                    Text("[当前版本暂不支持此消息]")
                        .font(.system(size: 13))
                        .foregroundStyle(GuaColors.textSecondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

public struct FileAttachmentCardView: View {
    public let file: FileBody
    public let resolveMediaUrl: (String) -> String
    public let onOpenImage: (FileBody) -> Void
    public let onOpenFullscreenVideo: (FileBody) -> Void
    public let onOpenExternally: (FileBody) -> Void

    public var body: some View {
        let effectiveKind: String = {
            if file.kind == FileKinds.file {
                return OssUploader.resolveFileKind(
                    mime: file.mime ?? "",
                    ext: OssUploader.sanitizeFileExtension(file.fileName)
                )
            }
            return file.kind
        }()

        if effectiveKind == FileKinds.image || effectiveKind == FileKinds.gif {
            let aspect: CGFloat = {
                if let w = file.w, let h = file.h, w > 0, h > 0 {
                    return min(max(CGFloat(w) / CGFloat(h), 0.6), 2.2)
                }
                return 16.0 / 9.0
            }()
            Button {
                onOpenImage(file)
            } label: {
                RemoteMediaImageView(
                    cacheKey: file.url,
                    signedUrlString: resolveMediaUrl(file.url),
                    fillMode: .fill
                )
                .frame(maxWidth: 220)
                .aspectRatio(aspect, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(GuaColors.border, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .padding(.top, 4)
        } else if effectiveKind == FileKinds.video {
            InlineVideoAttachmentView(
                file: file,
                resolveMediaUrl: resolveMediaUrl,
                onOpenFullscreen: onOpenFullscreenVideo,
                onOpenExternally: onOpenExternally
            )
        } else {
            Button {
                onOpenExternally(file)
            } label: {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(GuaColors.accent.opacity(0.16))
                        Image(systemName: "doc.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(Color(hex: 0x818CF8))
                    }
                    .frame(width: 36, height: 36)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(file.fileName)
                            .font(.system(size: 13))
                            .foregroundStyle(GuaColors.textPrimary)
                            .lineLimit(1)
                        Text(GuaFormatters.fileSize(file.size))
                            .font(.system(size: 11, design: .monospaced))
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
        }
    }
}

public struct ImageFullscreenPreviewModal: View {
    public let file: FileBody
    public let signedUrl: String
    public let onOpenExternally: () -> Void
    public let onDismiss: () -> Void

    public init(
        file: FileBody,
        signedUrl: String,
        onOpenExternally: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.file = file
        self.signedUrl = signedUrl
        self.onOpenExternally = onOpenExternally
        self.onDismiss = onDismiss
    }

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            RemoteMediaImageView(
                cacheKey: file.url,
                signedUrlString: signedUrl,
                fillMode: .fit
            )
            .ignoresSafeArea()

            VStack {
                HStack {
                    Text(file.fileName)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer()
                    GlassEffectContainer(spacing: 8) {
                        HStack(spacing: 8) {
                            Button(action: onOpenExternally) {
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
                    LinearGradient(colors: [Color.black.opacity(0.72), .clear], startPoint: .top, endPoint: .bottom)
                )
                Spacer()
            }
        }
    }
}

/// 全局轻提示胶囊。
public struct ToastOverlayView: View {
    public let message: String?
    public let onConsume: () -> Void

    public init(message: String?, onConsume: @escaping () -> Void) {
        self.message = message
        self.onConsume = onConsume
    }

    public var body: some View {
        if let toast = message {
            Text(toast)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(GuaColors.textPrimary)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .glassEffect(.regular, in: .capsule)
                .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
                .padding(.bottom, 84)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .task(id: toast) {
                    try? await Task.sleep(for: .seconds(2.6))
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeOut(duration: 0.2)) {
                        onConsume()
                    }
                }
        }
    }
}

/// 退房清理期间的半透明轻遮罩与转圈提示（锁定交互，防止重入）。
public struct LeavingRoomOverlayView: View {
    public init() {}

    public var body: some View {
        ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
            HStack(spacing: 10) {
                ProgressView()
                    .tint(.white)
                Text("正在退出…")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(GuaColors.textPrimary)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .glassEffect(.regular, in: .capsule)
            .shadow(color: .black.opacity(0.35), radius: 14, y: 4)
        }
        .contentShape(Rectangle())
        .transition(.opacity)
    }
}
