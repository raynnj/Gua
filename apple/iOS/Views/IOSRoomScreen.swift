import GuaCore
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private enum IOSBottomPanel {
    case none
    case plus
    case emoji
}

private struct IOSPickedTempFile: Transferable, Sendable {
    let url: URL
    let fileName: String
    let mimeType: String?

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            try copyToTemp(received.file, defaultName: "video.mp4", mime: "video/mp4")
        }
        FileRepresentation(importedContentType: .gif) { received in
            try copyToTemp(received.file, defaultName: "image.gif", mime: "image/gif")
        }
        FileRepresentation(importedContentType: .webP) { received in
            try copyToTemp(received.file, defaultName: "image.webp", mime: "image/webp")
        }
        FileRepresentation(importedContentType: .png) { received in
            try copyToTemp(received.file, defaultName: "image.png", mime: "image/png")
        }
        FileRepresentation(importedContentType: .jpeg) { received in
            try copyToTemp(received.file, defaultName: "image.jpg", mime: "image/jpeg")
        }
        FileRepresentation(importedContentType: .heic) { received in
            try copyToTemp(received.file, defaultName: "image.heic", mime: "image/heic")
        }
        FileRepresentation(importedContentType: .image) { received in
            try copyToTemp(received.file, defaultName: "image.jpg", mime: "image/jpeg")
        }
    }

    private static func copyToTemp(_ source: URL, defaultName: String, mime: String?) throws -> IOSPickedTempFile {
        let originalName = source.lastPathComponent.isEmpty ? defaultName : source.lastPathComponent
        let destDir = FileManager.default.temporaryDirectory.appendingPathComponent("gua_uploads", isDirectory: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        let dest = destDir.appendingPathComponent("\(UUID().uuidString)_\(originalName)")
        if FileManager.default.fileExists(atPath: dest.path) {
            try FileManager.default.removeItem(at: dest)
        }
        try FileManager.default.copyItem(at: source, to: dest)
        let inferredMime = UTType(filenameExtension: dest.pathExtension)?.preferredMIMEType ?? mime
        return IOSPickedTempFile(url: dest, fileName: originalName, mimeType: inferredMime)
    }
}

/// iOS 房间主屏：竖屏 16:9 直播 + 双轨音量抽屉、横屏全屏纯文字弹幕、底部面板与系统相册/文件选择器。
public struct IOSRoomScreen: View {
    @Bindable public var viewModel: RoomViewModel

    @State private var inputText: String = ""
    @State private var bottomPanel: IOSBottomPanel = .none
    @State private var railCollapsed: Bool = false
    @State private var mixerExpanded: Bool = false
    @State private var showObsSheet: Bool = false
    @State private var showGamePicker: Bool = false
    @State private var showPhotoPicker: Bool = false
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var showFileImporter: Bool = false
    @State private var fullscreenVideo: FileBody?
    @State private var previewImageFile: FileBody?

    public var body: some View {
        let isLeaving = viewModel.lifecycleState == .leaving
        ZStack {
            Group {
                if let subRoom = viewModel.activeSubRoom {
                    GameSubRoomView(viewModel: viewModel, subRoom: subRoom)
                } else if viewModel.isLandscapeFullscreen && viewModel.watchingStream != nil {
                    IOSLandscapeLiveOverlay(viewModel: viewModel)
                } else {
                    portraitBody
                }
            }
            .disabled(isLeaving)

            if isLeaving {
                LeavingRoomOverlayView()
            }
        }
        .sheet(isPresented: $showObsSheet) {
            ObsStreamSheetView(
                getFreshCredentials: { await viewModel.fetchFreshBroadcastCredentials() },
                isBroadcasting: viewModel.isBroadcastingLive,
                onToggleBroadcast: { viewModel.toggleMyLiveBroadcast() },
                onDismiss: { showObsSheet = false }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .presentationBackground(GuaColors.surface)
        }
        .sheet(isPresented: $showGamePicker) {
            GamePickerSheetView(
                activeTables: viewModel.activeGameTables,
                catalog: viewModel.gameCatalog,
                onJoinTable: { table in
                    showGamePicker = false
                    viewModel.joinGameSubRoom(table)
                },
                onCreateGame: { game in
                    showGamePicker = false
                    viewModel.createGameSubRoom(game)
                },
                onDismiss: { showGamePicker = false }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            .presentationBackground(GuaColors.surface)
        }
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $selectedPhotoItem,
            matching: .any(of: [.images, .videos]),
            photoLibrary: .shared()
        )
        .onChange(of: selectedPhotoItem) { _, newItem in
            guard let newItem else { return }
            selectedPhotoItem = nil
            let vm = viewModel
            let originSessionSeq = vm.roomSessionSeq
            vm.runRoomImportTask(expectedSessionSeq: originSessionSeq) { sessionSeq in
                let picked = try? await newItem.loadTransferable(type: IOSPickedTempFile.self)
                if Task.isCancelled || vm.roomSessionSeq != sessionSeq || vm.lifecycleState != .inRoom {
                    if let tempUrl = picked?.url {
                        Task.detached(priority: .utility) {
                            try? FileManager.default.removeItem(at: tempUrl)
                        }
                    }
                    return
                }
                if let picked {
                    vm.sendLocalFile(
                        fileUrl: picked.url,
                        fileName: picked.fileName,
                        mimeType: picked.mimeType,
                        deleteAfterUpload: true,
                        expectedSessionSeq: sessionSeq
                    )
                } else {
                    vm.toastMessage = "无法读取所选媒体"
                }
            }
        }
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                handleImportedDocument(url)
            }
        }
        .fullScreenCover(item: $fullscreenVideo) { file in
            VideoFullscreenModalView(
                file: file,
                resolveMediaUrl: { viewModel.resolveMediaUrl($0) },
                onOpenExternally: { openExternally($0) },
                onDismiss: { fullscreenVideo = nil }
            )
        }
        .onChange(of: viewModel.lifecycleState) { _, newState in
            if newState == .leaving {
                showObsSheet = false
                showGamePicker = false
            }
        }
        .fullScreenCover(item: $previewImageFile) { file in
            ImageFullscreenPreviewModal(
                file: file,
                signedUrl: viewModel.resolveMediaUrl(file.url),
                onOpenExternally: { openExternally(file) },
                onDismiss: { previewImageFile = nil }
            )
        }
    }

    private var portraitBody: some View {
        VStack(spacing: 0) {
            topHeaderBar

            if viewModel.voiceConnectionState == .failed {
                VoiceDisconnectedBannerView(
                    hint: viewModel.voiceErrorHint,
                    onReconnect: { viewModel.reconnectVoice() }
                )
            }

            if viewModel.watchingStream != nil {
                IOSPortraitLiveSection(
                    hostName: viewModel.watchingHostName,
                    liveVolume: viewModel.profile.liveVolume,
                    voiceVolume: viewModel.profile.voiceVolume,
                    liveMuted: viewModel.liveMuted,
                    mixerExpanded: mixerExpanded,
                    onAttachView: { viewModel.attachLiveView($0) },
                    onDetachView: { viewModel.detachLiveView($0) },
                    onToggleMixer: { mixerExpanded.toggle() },
                    onLiveVolumeChange: { viewModel.setLiveVolume($0) },
                    onVoiceVolumeChange: { viewModel.setVoiceVolume($0) },
                    onToggleLiveMute: { viewModel.toggleLiveMute() },
                    onEnterFullscreen: { viewModel.setLandscapeFullscreen(true) },
                    onClose: {
                        mixerExpanded = false
                        viewModel.stopWatchingLive()
                    }
                )
            }

            // 中部消息区：右侧浮动语音列严格限定在此 ZStack 内，绝不遮挡底部输入框
            ZStack(alignment: .topTrailing) {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            ForEach(viewModel.messages) { item in
                                LeftAlignedMessageRowView(
                                    item: item,
                                    isSelf: item.uid == viewModel.profile.uid,
                                    resolveMediaUrl: { viewModel.resolveMediaUrl($0) },
                                    onOpenImage: { previewImageFile = $0 },
                                    onOpenFullscreenVideo: { fullscreenVideo = $0 },
                                    onOpenExternally: { openExternally($0) }
                                )
                                .id(item.id)
                            }
                        }
                        .padding(.leading, 14)
                        .padding(.trailing, railCollapsed ? 44 : 52)
                        .padding(.vertical, 14)
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .onChange(of: viewModel.messages.count) { _, _ in
                        if let lastId = viewModel.messages.last?.id {
                            withAnimation(.easeOut(duration: 0.2)) {
                                proxy.scrollTo(lastId, anchor: .bottom)
                            }
                        }
                    }
                    .onAppear {
                        if let lastId = viewModel.messages.last?.id {
                            proxy.scrollTo(lastId, anchor: .bottom)
                        }
                    }
                }

                VStack(alignment: .trailing, spacing: 8) {
                    FloatingGameCapsuleView(tables: viewModel.activeGameTables) {
                        showGamePicker = true
                    }

                    FloatingVoiceRailView(
                        members: viewModel.members,
                        activeLiveStream: viewModel.watchingStream,
                        collapsed: railCollapsed,
                        onToggleCollapse: { railCollapsed.toggle() },
                        onMemberClick: { member in
                            if member.liveStream != nil {
                                viewModel.watchStreamer(member)
                            }
                        }
                    )
                }
                .padding(.top, 10)
                .padding(.trailing, 8)
                .padding(.bottom, 10)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            if let progress = viewModel.uploadProgress {
                UploadProgressBannerView(progress: progress, onCancel: { viewModel.cancelUpload() })
            }

            inputBar

            if bottomPanel == .plus {
                plusPanel
            } else if bottomPanel == .emoji {
                emojiPanel
            }
        }
        .background(GuaColors.background.ignoresSafeArea())
    }

    private var topHeaderBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Button {
                    viewModel.leaveRoom()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(GuaColors.textPrimary)
                        .frame(width: 36, height: 36)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("退出房间")

                Text(viewModel.currentRoomCode ?? "")
                    .font(.system(size: 16, weight: .semibold, design: .monospaced))
                    .foregroundStyle(GuaColors.textPrimary)
                    .lineLimit(1)

                HStack(spacing: 4) {
                    Circle().fill(GuaColors.speaking).frame(width: 6, height: 6)
                    Text("\(viewModel.members.count)")
                        .font(.system(size: 12))
                        .foregroundStyle(GuaColors.textSecondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .glassEffect(.regular, in: .capsule)

                if case .reconnecting = viewModel.voiceConnectionState {
                    Text("正在重连…")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(GuaColors.deafenAmber)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    HeaderVoiceButton(
                        systemName: viewModel.micEnabled ? "mic.fill" : "mic.slash.fill",
                        activeAlert: !viewModel.micEnabled,
                        alertColor: GuaColors.liveRed,
                        onClick: { viewModel.toggleMic() }
                    )
                    HeaderVoiceButton(
                        systemName: "headphones",
                        showSlash: viewModel.deafened,
                        activeAlert: viewModel.deafened,
                        alertColor: GuaColors.deafenAmber,
                        onClick: { viewModel.toggleDeafen() }
                    )
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .background(GuaColors.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(GuaColors.border).frame(height: 0.5)
        }
    }

    private var inputBar: some View {
        let trimmedInput = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        let byteLen = MessageValidator.utf8ByteLength(trimmedInput)
        let overLimit = byteLen > MessageValidator.maxTextUtf8Bytes

        return HStack {
            HStack(spacing: 4) {
                Button {
                    bottomPanel = (bottomPanel == .plus) ? .none : .plus
                } label: {
                    ZStack {
                        Image(systemName: "plus")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(GuaColors.textSecondary)
                            .rotationEffect(.degrees(bottomPanel == .plus ? 45 : 0))
                            .animation(.easeInOut(duration: 0.15), value: bottomPanel)

                        if viewModel.isBroadcastingLive {
                            Circle()
                                .fill(GuaColors.liveRed)
                                .frame(width: 7, height: 7)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                                .padding(5)
                        } else if !viewModel.activeGameTables.isEmpty {
                            Circle()
                                .fill(GuaColors.accentEnd)
                                .frame(width: 7, height: 7)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                                .padding(5)
                        }
                    }
                    .frame(width: 34, height: 34)
                }
                .buttonStyle(.plain)

                TextField(
                    "",
                    text: $inputText,
                    prompt: Text("说点什么...").foregroundStyle(Color(hex: 0x64748B)),
                    axis: .vertical
                )
                .font(.system(size: 14))
                .foregroundStyle(GuaColors.textPrimary)
                .tint(GuaColors.accent)
                .lineLimit(1...4)
                .padding(.horizontal, 4)

                if byteLen >= 500 {
                    Text("\(byteLen)/\(MessageValidator.maxTextUtf8Bytes)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(overLimit ? GuaColors.liveRed : GuaColors.textSecondary)
                }

                Button {
                    bottomPanel = (bottomPanel == .emoji) ? .none : .emoji
                } label: {
                    Image(systemName: "face.smiling")
                        .font(.system(size: 18))
                        .foregroundStyle(GuaColors.textSecondary)
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.plain)

                Button {
                    let trimmed = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty && !overLimit && viewModel.sendTextMessage(inputText) {
                        inputText = ""
                    }
                } label: {
                    Image(systemName: "paperplane.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(GuaColors.accentGradient)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .background(GuaColors.inputBg)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .stroke(GuaColors.border, lineWidth: 1)
            )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(GuaColors.surface)
        .overlay(alignment: .top) {
            Rectangle().fill(GuaColors.border).frame(height: 0.5)
        }
    }

    private var plusPanel: some View {
        HStack(spacing: 0) {
            Spacer()
            plusTile(icon: "photo.on.rectangle", tint: Color(hex: 0x38BDF8), label: "图片/视频", showDot: false) {
                bottomPanel = .none
                showPhotoPicker = true
            }
            Spacer()
            plusTile(icon: "doc.fill", tint: Color(hex: 0xA78BFA), label: "文件", showDot: false) {
                bottomPanel = .none
                showFileImporter = true
            }
            Spacer()
            plusTile(
                icon: "video.fill",
                tint: Color(hex: 0xFB7185),
                label: viewModel.isBroadcastingLive ? "直播中" : "开播",
                showDot: viewModel.isBroadcastingLive
            ) {
                bottomPanel = .none
                showObsSheet = true
            }
            Spacer()
            plusTile(
                icon: "gamecontroller.fill",
                tint: GuaColors.accentEnd,
                label: "小游戏",
                showDot: !viewModel.activeGameTables.isEmpty
            ) {
                bottomPanel = .none
                showGamePicker = true
            }
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 18)
        .background(GuaColors.surface)
        .overlay(alignment: .top) {
            Rectangle().fill(GuaColors.border).frame(height: 0.5)
        }
    }

    private func plusTile(icon: String, tint: Color, label: String, showDot: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(GuaColors.elevated)
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .stroke(GuaColors.border, lineWidth: 1)
                        )
                    Image(systemName: icon)
                        .font(.system(size: 20))
                        .foregroundStyle(tint)
                    if showDot {
                        Circle()
                            .fill(GuaColors.liveRed)
                            .frame(width: 8, height: 8)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                            .padding(6)
                    }
                }
                .frame(width: 50, height: 50)
                Text(label)
                    .font(.system(size: 12))
                    .foregroundStyle(Color(hex: 0xCBD5E1))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .buttonStyle(.plain)
    }

    private var emojiPanel: some View {
        let columns = [GridItem(.adaptive(minimum: 46), spacing: 4)]
        return ScrollView(.vertical, showsIndicators: false) {
            LazyVGrid(columns: columns, spacing: 4) {
                ForEach(CustomEmojis.allCodes, id: \.self) { code in
                    Button {
                        if !inputText.isEmpty && !inputText.hasSuffix(" ") { inputText += " " }
                        inputText += "::\(code)::"
                    } label: {
                        CustomEmojiIconView(code: code, size: 34)
                            .frame(width: 46, height: 46)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .frame(height: 224)
        .background(GuaColors.surface)
        .overlay(alignment: .top) {
            Rectangle().fill(GuaColors.border).frame(height: 0.5)
        }
    }

    private func handleImportedDocument(_ securityScopedUrl: URL) {
        let vm = viewModel
        let originSessionSeq = vm.roomSessionSeq
        vm.runRoomImportTask(expectedSessionSeq: originSessionSeq) { sessionSeq in
            let copyWork = Task.detached(priority: .userInitiated) { () -> Result<(url: URL, fileName: String, mime: String?), Error> in
                guard !Task.isCancelled else { return .failure(CancellationError()) }
                let accessed = securityScopedUrl.startAccessingSecurityScopedResource()
                defer { if accessed { securityScopedUrl.stopAccessingSecurityScopedResource() } }
                let resolvedUrl = securityScopedUrl.resolvingSymlinksInPath()
                let values = try? resolvedUrl.resourceValues(forKeys: [.isRegularFileKey, .isPackageKey])
                guard values?.isRegularFile == true, values?.isPackage != true else {
                    return .failure(CocoaError(.fileReadNoSuchFile))
                }
                let fileName = securityScopedUrl.lastPathComponent.isEmpty
                    ? "file_\(Int(Date().timeIntervalSince1970))"
                    : securityScopedUrl.lastPathComponent
                let destDir = FileManager.default.temporaryDirectory.appendingPathComponent("gua_uploads", isDirectory: true)
                do {
                    try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
                    let dest = destDir.appendingPathComponent("\(UUID().uuidString)_\(fileName)")
                    try FileManager.default.copyItem(at: securityScopedUrl, to: dest)
                    if Task.isCancelled {
                        try? FileManager.default.removeItem(at: dest)
                        return .failure(CancellationError())
                    }
                    let mime = UTType(filenameExtension: dest.pathExtension)?.preferredMIMEType
                    return .success((dest, fileName, mime))
                } catch {
                    return .failure(error)
                }
            }
            let result = await withTaskCancellationHandler {
                await copyWork.value
            } onCancel: {
                copyWork.cancel()
            }

            if Task.isCancelled || vm.roomSessionSeq != sessionSeq || vm.lifecycleState != .inRoom {
                if case .success(let copied) = result {
                    let tempUrl = copied.url
                    Task.detached(priority: .utility) {
                        try? FileManager.default.removeItem(at: tempUrl)
                    }
                }
                return
            }
            switch result {
            case .success(let copied):
                vm.sendLocalFile(
                    fileUrl: copied.url,
                    fileName: copied.fileName,
                    mimeType: copied.mime,
                    deleteAfterUpload: true,
                    expectedSessionSeq: sessionSeq
                )
            case .failure(let err as CocoaError) where err.code == .fileReadNoSuchFile:
                vm.toastMessage = "暂不支持上传文件夹"
            case .failure:
                vm.toastMessage = "无法读取所选文件"
            }
        }
    }

    private func openExternally(_ file: FileBody) {
        let freshUrl = viewModel.resolveMediaUrl(file.url)
        guard let url = URL(string: freshUrl) else { return }
        PlatformUtils.openExternalURL(url)
    }
}

private struct IOSLiveVideoHostView: UIViewRepresentable {
    let onAttach: (UIView?) -> Void
    let onDetach: (UIView) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onDetach: onDetach) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .black
        onAttach(view)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {}

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.onDetach(uiView)
    }

    @MainActor
    final class Coordinator {
        let onDetach: (UIView) -> Void
        init(onDetach: @escaping (UIView) -> Void) { self.onDetach = onDetach }
    }
}

private struct IOSPortraitLiveSection: View {
    let hostName: String
    let liveVolume: Float
    let voiceVolume: Int
    let liveMuted: Bool
    let mixerExpanded: Bool
    let onAttachView: (UIView?) -> Void
    let onDetachView: (UIView) -> Void
    let onToggleMixer: () -> Void
    let onLiveVolumeChange: (Float) -> Void
    let onVoiceVolumeChange: (Int) -> Void
    let onToggleLiveMute: () -> Void
    let onEnterFullscreen: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                IOSLiveVideoHostView(onAttach: onAttachView, onDetach: onDetachView)

                VStack {
                    HStack {
                        HStack(spacing: 6) {
                            Text("LIVE")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(GuaColors.liveRed)
                                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                            Text(hostName)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .glassEffect(.clear, in: .capsule)

                        Spacer()

                        Button(action: onClose) {
                            Image(systemName: "xmark")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 28, height: 28)
                                .glassEffect(.clear.interactive(), in: .circle)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(LinearGradient(colors: [Color.black.opacity(0.62), .clear], startPoint: .top, endPoint: .bottom))

                    Spacer()

                    GlassEffectContainer(spacing: 8) {
                        HStack {
                            Button(action: onToggleMixer) {
                                Image(systemName: "slider.horizontal.3")
                                    .font(.system(size: 14))
                                    .foregroundStyle(.white)
                                    .frame(width: 32, height: 32)
                                    .glassEffect(.clear.interactive(), in: .circle)
                            }
                            .buttonStyle(.plain)

                            Spacer()

                            HStack(spacing: 8) {
                                Button(action: onToggleLiveMute) {
                                    Image(systemName: liveMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                        .font(.system(size: 14))
                                        .foregroundStyle(liveMuted ? GuaColors.liveRed : .white)
                                        .frame(width: 32, height: 32)
                                        .glassEffect(
                                            liveMuted
                                                ? .clear.tint(GuaColors.liveRed.opacity(0.32)).interactive()
                                                : .clear.interactive(),
                                            in: .circle
                                        )
                                }
                                .buttonStyle(.plain)

                                Button(action: onEnterFullscreen) {
                                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                                        .font(.system(size: 14))
                                        .foregroundStyle(.white)
                                        .frame(width: 32, height: 32)
                                        .glassEffect(.regular.tint(GuaColors.accent.opacity(0.75)).interactive(), in: .circle)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(LinearGradient(colors: [.clear, Color.black.opacity(0.66)], startPoint: .top, endPoint: .bottom))
                }
            }
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .background(Color.black)

            if mixerExpanded {
                let displayLiveVol: Float = liveMuted ? 0 : liveVolume
                VStack(spacing: 8) {
                    HStack(spacing: 10) {
                        Text("直播音量")
                            .font(.system(size: 12))
                            .foregroundStyle(GuaColors.textSecondary)
                            .frame(width: 56, alignment: .leading)
                        Slider(value: Binding(get: { displayLiveVol }, set: { onLiveVolumeChange($0) }), in: 0...1)
                            .tint(GuaColors.accent)
                        Text("\(Int((displayLiveVol * 100).rounded()))%")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(GuaColors.textPrimary)
                            .frame(width: 42, alignment: .trailing)
                    }
                    HStack(spacing: 10) {
                        Text("语音音量")
                            .font(.system(size: 12))
                            .foregroundStyle(GuaColors.textSecondary)
                            .frame(width: 56, alignment: .leading)
                        Slider(value: Binding(get: { Double(voiceVolume) }, set: { onVoiceVolumeChange(Int($0)) }), in: 0...200)
                            .tint(GuaColors.speaking)
                        Text("\(voiceVolume)%")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(GuaColors.textPrimary)
                            .frame(width: 42, alignment: .trailing)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(GuaColors.surface)
            }
        }
    }
}

private struct IOSLandscapeLiveOverlay: View {
    @Bindable var viewModel: RoomViewModel
    @State private var quickInput: String = ""

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            IOSLiveVideoHostView(
                onAttach: { viewModel.attachLiveView($0) },
                onDetach: { viewModel.detachLiveView($0) }
            )
            .ignoresSafeArea()

            // 横屏弹幕层：严格仅消费 text 消息（过滤所有 file）
            if viewModel.danmakuEnabled {
                let textOnly = viewModel.danmakuQueue
                    .filter { MessageValidator.isDanmakuEligible($0) }
                    .suffix(4)
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(textOnly)) { msg in
                        if let body = msg.decodeTextBody() {
                            HStack(spacing: 6) {
                                Text("\(msg.name):")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.80))
                                EmojiRichTextView(
                                    text: body.text,
                                    textColor: .white,
                                    fontSize: 13,
                                    allowLargeSingleEmoji: false
                                )
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color.black.opacity(0.40))
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .transition(.opacity)
                        }
                    }
                }
                .animation(.easeOut(duration: 0.25), value: textOnly.map(\.id))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.top, 56)
                .padding(.leading, 20)
                .padding(.trailing, 72)
                .allowsHitTesting(false)
            }

            FloatingVoiceRailView(
                members: viewModel.members,
                activeLiveStream: viewModel.watchingStream,
                collapsed: false,
                showCollapseButton: false,
                onToggleCollapse: {},
                onMemberClick: { member in
                    if member.liveStream != nil { viewModel.watchStreamer(member) }
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
            .padding(.trailing, 12)

            VStack {
                GlassEffectContainer(spacing: 10) {
                    HStack(spacing: 10) {
                        Button {
                            viewModel.setLandscapeFullscreen(false)
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 34, height: 34)
                                .glassEffect(.clear.interactive(), in: .circle)
                        }
                        .buttonStyle(.plain)

                        HStack(spacing: 6) {
                            Text("LIVE")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(GuaColors.liveRed)
                                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))

                            Text(viewModel.watchingHostName)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .glassEffect(.clear, in: .capsule)

                        Spacer()
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(LinearGradient(colors: [Color.black.opacity(0.65), .clear], startPoint: .top, endPoint: .bottom))

                Spacer()

                GlassEffectContainer(spacing: 10) {
                    HStack(spacing: 10) {
                        Button {
                            viewModel.toggleDanmaku()
                        } label: {
                            Text(viewModel.danmakuEnabled ? "弹幕 开" : "弹幕 关")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .glassEffect(
                                    viewModel.danmakuEnabled
                                        ? .clear.tint(GuaColors.accent.opacity(0.35)).interactive()
                                        : .clear.interactive(),
                                    in: .capsule
                                )
                        }
                        .buttonStyle(.plain)

                        HStack(spacing: 8) {
                            TextField(
                                "",
                                text: $quickInput,
                                prompt: Text("发条弹幕...").foregroundStyle(.white.opacity(0.6))
                            )
                            .font(.system(size: 13))
                            .foregroundStyle(.white)
                            .tint(GuaColors.accent)
                            .submitLabel(.send)
                            .onSubmit { sendQuickDanmaku() }

                            Button(action: sendQuickDanmaku) {
                                Image(systemName: "paperplane.fill")
                                    .font(.system(size: 14))
                                    .foregroundStyle(.white)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .glassEffect(.clear, in: .capsule)

                        Slider(
                            value: Binding(
                                get: { viewModel.liveMuted ? 0 : viewModel.profile.liveVolume },
                                set: { viewModel.setLiveVolume($0) }
                            ),
                            in: 0...1
                        )
                        .tint(GuaColors.accent)
                        .frame(width: 100)

                        HeaderVoiceButton(
                            systemName: viewModel.micEnabled ? "mic.fill" : "mic.slash.fill",
                            activeAlert: !viewModel.micEnabled,
                            alertColor: GuaColors.liveRed,
                            onClick: { viewModel.toggleMic() }
                        )
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(LinearGradient(colors: [.clear, Color.black.opacity(0.75)], startPoint: .top, endPoint: .bottom))
            }
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
    }

    private func sendQuickDanmaku() {
        let trimmed = quickInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty && viewModel.sendTextMessage(quickInput) {
            quickInput = ""
        }
    }
}
