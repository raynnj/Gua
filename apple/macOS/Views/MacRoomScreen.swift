import AppKit
import GuaCore
import SwiftUI
import UniformTypeIdentifiers

private enum MacImportMode {
    case media
    case file
}

/// macOS 桌面端房间主屏：
/// - 观看直播时默认采用桌面左右分栏（左侧大画布 + 右侧 360pt 聊天栏），支持一键切换剧场全屏与纯文字弹幕
/// - 顶栏提供音频输入/输出设备选择与双轨混音 Popover、麦克风与闭耳控制
/// - 聊天区支持文件拖放直传、回车发送、原生 Popover 表情与 `+` 菜单
public struct MacRoomScreen: View {
    @Bindable public var viewModel: RoomViewModel

    @State private var inputText: String = ""
    @State private var railCollapsed: Bool = false
    @State private var showAudioPopover: Bool = false
    @State private var showPlusPopover: Bool = false
    @State private var showEmojiPopover: Bool = false
    @State private var showObsSheet: Bool = false
    @State private var showGamePicker: Bool = false
    @State private var activeImportMode: MacImportMode?
    @State private var isDropTargeted: Bool = false
    @State private var fullscreenVideo: FileBody?
    @State private var previewImageFile: FileBody?

    public var body: some View {
        let isLeaving = viewModel.lifecycleState == .leaving
        ZStack {
            Group {
                if let subRoom = viewModel.activeSubRoom {
                    GameSubRoomView(viewModel: viewModel, subRoom: subRoom) {
                        Button {
                            showAudioPopover.toggle()
                        } label: {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 13))
                                .foregroundStyle(showAudioPopover ? Color(hex: 0xC7D2FE) : GuaColors.textPrimary)
                                .frame(width: 32, height: 32)
                                .background(GuaColors.elevated)
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help("音频设备与音量")
                        .popover(isPresented: $showAudioPopover, arrowEdge: .bottom) {
                            MacAudioDevicePopover(viewModel: viewModel)
                        }
                    }
                } else if viewModel.isLandscapeFullscreen && viewModel.watchingStream != nil {
                    MacTheaterLiveOverlay(viewModel: viewModel)
                } else {
                    standardDesktopBody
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
            .frame(width: 500)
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
            .frame(width: 440, height: 460)
        }
        .fileImporter(
            isPresented: Binding(
                get: { activeImportMode != nil },
                set: { if !$0 { activeImportMode = nil } }
            ),
            allowedContentTypes: activeImportMode == .media ? [.image, .movie] : [.item],
            allowsMultipleSelection: false
        ) { result in
            activeImportMode = nil
            if case .success(let urls) = result, let url = urls.first {
                handleImportedDocument(url)
            }
        }
        .sheet(item: $fullscreenVideo) { file in
            VideoFullscreenModalView(
                file: file,
                resolveMediaUrl: { viewModel.resolveMediaUrl($0) },
                onOpenExternally: { openExternally($0) },
                onDismiss: { fullscreenVideo = nil }
            )
            .frame(minWidth: 740, minHeight: 480)
        }
        .onChange(of: viewModel.lifecycleState) { _, newState in
            if newState == .leaving {
                showObsSheet = false
                showGamePicker = false
            }
        }
        .sheet(item: $previewImageFile) { file in
            ImageFullscreenPreviewModal(
                file: file,
                signedUrl: viewModel.resolveMediaUrl(file.url),
                onOpenExternally: { openExternally(file) },
                onDismiss: { previewImageFile = nil }
            )
            .frame(minWidth: 740, minHeight: 500)
        }
    }

    private var standardDesktopBody: some View {
        VStack(spacing: 0) {
            topHeaderBar

            if viewModel.voiceConnectionState == .failed {
                VoiceDisconnectedBannerView(
                    hint: viewModel.voiceErrorHint,
                    onReconnect: { viewModel.reconnectVoice() }
                )
            }

            if viewModel.watchingStream != nil {
                HStack(spacing: 0) {
                    MacLiveStageView(
                        hostName: viewModel.watchingHostName,
                        liveVolume: viewModel.profile.liveVolume,
                        voiceVolume: viewModel.profile.voiceVolume,
                        liveMuted: viewModel.liveMuted,
                        onAttachView: { viewModel.attachLiveView($0) },
                        onDetachView: { viewModel.detachLiveView($0) },
                        onLiveVolumeChange: { viewModel.setLiveVolume($0) },
                        onVoiceVolumeChange: { viewModel.setVoiceVolume($0) },
                        onToggleLiveMute: { viewModel.toggleLiveMute() },
                        onEnterTheater: { viewModel.setLandscapeFullscreen(true) },
                        onClose: { viewModel.stopWatchingLive() }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    Rectangle()
                        .fill(GuaColors.border)
                        .frame(width: 1)

                    chatPane
                        .frame(width: 360)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                chatPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(GuaColors.background)
    }

    private var topHeaderBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Button {
                    viewModel.leaveRoom()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(GuaColors.textPrimary)
                        .frame(width: 32, height: 32)
                        .background(Color.white.opacity(0.04))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .help("离开房间")

                Text(viewModel.currentRoomCode ?? "")
                    .font(.system(size: 15, weight: .semibold, design: .monospaced))
                    .foregroundStyle(GuaColors.textPrimary)
                    .lineLimit(1)

                HStack(spacing: 5) {
                    Circle()
                        .fill(GuaColors.speaking)
                        .frame(width: 7, height: 7)
                    Text("\(max(viewModel.members.count, 1))")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(GuaColors.textSecondary)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .glassEffect(.regular, in: .capsule)

                if case .reconnecting = viewModel.voiceConnectionState {
                    Text("正在重连…")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(GuaColors.deafenAmber)
                        .lineLimit(1)
                }
            }

            Spacer()

            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    Button {
                        showAudioPopover.toggle()
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(showAudioPopover ? Color(hex: 0xC7D2FE) : GuaColors.textPrimary)
                            .frame(width: 36, height: 36)
                            .glassEffect(
                                showAudioPopover
                                    ? .regular.tint(GuaColors.accent.opacity(0.32)).interactive()
                                    : .regular.interactive(),
                                in: .circle
                            )
                    }
                    .buttonStyle(.plain)
                    .help("音频设备与音量")
                    .popover(isPresented: $showAudioPopover, arrowEdge: .bottom) {
                        MacAudioDevicePopover(viewModel: viewModel)
                    }

                    HeaderVoiceButton(
                        systemName: viewModel.micEnabled ? "mic.fill" : "mic.slash.fill",
                        activeAlert: !viewModel.micEnabled,
                        alertColor: GuaColors.liveRed,
                        onClick: { viewModel.toggleMic() }
                    )
                    .help(viewModel.micEnabled ? "关闭麦克风 (⌘⇧M)" : "开启麦克风 (⌘⇧M)")

                    HeaderVoiceButton(
                        systemName: "headphones",
                        showSlash: viewModel.deafened,
                        activeAlert: viewModel.deafened,
                        alertColor: GuaColors.deafenAmber,
                        onClick: { viewModel.toggleDeafen() }
                    )
                    .help(viewModel.deafened ? "恢复语音收听 (⌘⇧D)" : "闭耳 (⌘⇧D)")
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(GuaColors.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(GuaColors.border).frame(height: 0.5)
        }
    }

    private var chatPane: some View {
        VStack(spacing: 0) {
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
                        .padding(.leading, 16)
                        .padding(.trailing, railCollapsed ? 48 : 56)
                        .padding(.vertical, 14)
                    }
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
                .padding(.trailing, 10)
                .padding(.bottom, 10)

                if isDropTargeted {
                    ZStack {
                        GuaColors.accent.opacity(0.14)
                        VStack(spacing: 8) {
                            Image(systemName: "arrow.up.doc.fill")
                                .font(.system(size: 28))
                                .foregroundStyle(Color(hex: 0xC7D2FE))
                            Text("松开即可发送文件到房间")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(GuaColors.textPrimary)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(GuaColors.accent, style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                    )
                    .padding(12)
                    .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
                handleDroppedProviders(providers)
            }

            if let progress = viewModel.uploadProgress {
                UploadProgressBannerView(progress: progress, onCancel: { viewModel.cancelUpload() })
            }

            desktopInputBar
        }
    }

    private var desktopInputBar: some View {
        let trimmedInput = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        let byteCount = MessageValidator.utf8ByteLength(trimmedInput)
        let overLimit = byteCount > MessageValidator.maxTextUtf8Bytes

        return VStack(spacing: 4) {
            if byteCount >= 500 {
                HStack {
                    Spacer()
                    Text("\(byteCount) / \(MessageValidator.maxTextUtf8Bytes) B")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(overLimit ? GuaColors.liveRed : GuaColors.textSecondary)
                }
                .padding(.horizontal, 14)
            }

            HStack(spacing: 8) {
                Button {
                    showPlusPopover.toggle()
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "plus")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(showPlusPopover ? Color(hex: 0xC7D2FE) : GuaColors.textSecondary)
                            .frame(width: 34, height: 34)
                            .background(showPlusPopover ? GuaColors.accent.opacity(0.24) : GuaColors.elevated)
                            .clipShape(Circle())
                        if viewModel.isBroadcastingLive {
                            Circle()
                                .fill(GuaColors.liveRed)
                                .frame(width: 7, height: 7)
                                .padding(3)
                        } else if !viewModel.activeGameTables.isEmpty {
                            Circle()
                                .fill(GuaColors.accentEnd)
                                .frame(width: 7, height: 7)
                                .padding(3)
                        }
                    }
                }
                .buttonStyle(.plain)
                .help("更多功能")
                .popover(isPresented: $showPlusPopover, arrowEdge: .top) {
                    desktopPlusPopover
                }

                HStack(spacing: 6) {
                    TextField(
                        "",
                        text: $inputText,
                        prompt: Text("说点什么…").foregroundStyle(GuaColors.textSecondary)
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 13.5))
                    .foregroundStyle(GuaColors.textPrimary)
                    .padding(.leading, 10)
                    .padding(.vertical, 7)
                    .onSubmit {
                        submitTextMessage()
                    }

                    Button {
                        showEmojiPopover.toggle()
                    } label: {
                        Image(systemName: "face.smiling")
                            .font(.system(size: 17))
                            .foregroundStyle(showEmojiPopover ? Color(hex: 0xA5B4FC) : GuaColors.textSecondary)
                            .frame(width: 30, height: 30)
                    }
                    .buttonStyle(.plain)
                    .help("表情")
                    .popover(isPresented: $showEmojiPopover, arrowEdge: .top) {
                        desktopEmojiPopover
                    }

                    Button(action: submitTextMessage) {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 30, height: 30)
                            .background(GuaColors.accentGradient)
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(overLimit || inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .opacity((overLimit || inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) ? 0.5 : 1)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(GuaColors.inputBg)
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .stroke(overLimit ? GuaColors.liveRed.opacity(0.75) : GuaColors.border, lineWidth: 1)
                )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .background(GuaColors.surface)
        .overlay(alignment: .top) {
            Rectangle().fill(GuaColors.border).frame(height: 0.5)
        }
    }

    private var desktopPlusPopover: some View {
        VStack(spacing: 4) {
            desktopMenuRow(icon: "photo.on.rectangle", tint: Color(hex: 0x38BDF8), title: "图片 / 视频", badgeLive: false) {
                showPlusPopover = false
                activeImportMode = .media
            }
            desktopMenuRow(icon: "doc.fill", tint: Color(hex: 0xA78BFA), title: "文件", badgeLive: false) {
                showPlusPopover = false
                activeImportMode = .file
            }
            desktopMenuRow(
                icon: "video.fill",
                tint: Color(hex: 0xFB7185),
                title: viewModel.isBroadcastingLive ? "直播中" : "开播",
                badgeLive: viewModel.isBroadcastingLive
            ) {
                showPlusPopover = false
                showObsSheet = true
            }
            desktopMenuRow(
                icon: "gamecontroller.fill",
                tint: GuaColors.accentEnd,
                title: "小游戏",
                badgeLive: !viewModel.activeGameTables.isEmpty
            ) {
                showPlusPopover = false
                showGamePicker = true
            }
        }
        .padding(8)
        .frame(width: 176)
        .background(GuaColors.surface)
    }

    private func desktopMenuRow(
        icon: String,
        tint: Color,
        title: String,
        badgeLive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 14))
                    .foregroundStyle(tint)
                    .frame(width: 22)
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(GuaColors.textPrimary)
                Spacer()
                if badgeLive {
                    Circle()
                        .fill(GuaColors.liveRed)
                        .frame(width: 7, height: 7)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var desktopEmojiPopover: some View {
        let columns = Array(repeating: GridItem(.fixed(42), spacing: 4), count: 8)
        return ScrollView(.vertical, showsIndicators: true) {
            LazyVGrid(columns: columns, spacing: 4) {
                ForEach(CustomEmojis.allCodes, id: \.self) { code in
                    Button {
                        if !inputText.isEmpty && !inputText.hasSuffix(" ") { inputText += " " }
                        inputText += "::\(code)::"
                    } label: {
                        CustomEmojiIconView(code: code, size: 32)
                            .frame(width: 42, height: 42)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(10)
        }
        .frame(width: 384, height: 248)
        .background(GuaColors.surface)
    }

    private func submitTextMessage() {
        let candidate = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return }
        if viewModel.sendTextMessage(candidate) {
            inputText = ""
        }
    }

    private func handleDroppedProviders(_ providers: [NSItemProvider]) -> Bool {
        guard viewModel.lifecycleState == .inRoom else { return false }
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else {
            return false
        }
        let vm = viewModel
        let originSessionSeq = vm.roomSessionSeq
        provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
            guard let data,
                  let url = URL(dataRepresentation: data, relativeTo: nil) else {
                return
            }
            Task { @MainActor in
                guard vm.roomSessionSeq == originSessionSeq, vm.lifecycleState == .inRoom else { return }
                MacRoomScreen.importDocument(url, into: vm, expectedSessionSeq: originSessionSeq)
            }
        }
        return true
    }

    private func handleImportedDocument(_ sourceUrl: URL) {
        MacRoomScreen.importDocument(sourceUrl, into: viewModel, expectedSessionSeq: viewModel.roomSessionSeq)
    }

    @MainActor
    private static func importDocument(_ sourceUrl: URL, into viewModel: RoomViewModel, expectedSessionSeq: Int) {
        viewModel.runRoomImportTask(expectedSessionSeq: expectedSessionSeq) { sessionSeq in
            let copyWork = Task.detached(priority: .userInitiated) { () -> Result<(url: URL, fileName: String, mime: String?), Error> in
                guard !Task.isCancelled else { return .failure(CancellationError()) }
                let accessed = sourceUrl.startAccessingSecurityScopedResource()
                defer { if accessed { sourceUrl.stopAccessingSecurityScopedResource() } }
                let resolvedUrl = sourceUrl.resolvingSymlinksInPath()
                let values = try? resolvedUrl.resourceValues(forKeys: [.isRegularFileKey, .isPackageKey])
                guard values?.isRegularFile == true, values?.isPackage != true else {
                    return .failure(CocoaError(.fileReadNoSuchFile))
                }
                let fileName = sourceUrl.lastPathComponent.isEmpty
                    ? "file_\(Int(Date().timeIntervalSince1970))"
                    : sourceUrl.lastPathComponent
                let destDir = FileManager.default.temporaryDirectory.appendingPathComponent("gua_uploads", isDirectory: true)
                do {
                    try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
                    let dest = destDir.appendingPathComponent("\(UUID().uuidString)_\(fileName)")
                    try FileManager.default.copyItem(at: sourceUrl, to: dest)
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

            if Task.isCancelled || viewModel.roomSessionSeq != sessionSeq || viewModel.lifecycleState != .inRoom {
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
                viewModel.sendLocalFile(
                    fileUrl: copied.url,
                    fileName: copied.fileName,
                    mimeType: copied.mime,
                    deleteAfterUpload: true,
                    expectedSessionSeq: sessionSeq
                )
            case .failure(let err as CocoaError) where err.code == .fileReadNoSuchFile:
                viewModel.toastMessage = "暂不支持上传文件夹或应用包"
            case .failure:
                viewModel.toastMessage = "无法读取所选文件"
            }
        }
    }

    private func openExternally(_ file: FileBody) {
        let freshUrl = viewModel.resolveMediaUrl(file.url)
        guard let url = URL(string: freshUrl) else { return }
        PlatformUtils.openExternalURL(url)
    }
}

private struct MacLiveVideoHostView: NSViewRepresentable {
    let onAttach: (NSView?) -> Void
    let onDetach: (NSView) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onDetach: onDetach) }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.cgColor
        onAttach(view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.onDetach(nsView)
    }

    @MainActor
    final class Coordinator {
        let onDetach: (NSView) -> Void
        init(onDetach: @escaping (NSView) -> Void) { self.onDetach = onDetach }
    }
}

private struct MacLiveStageView: View {
    let hostName: String
    let liveVolume: Float
    let voiceVolume: Int
    let liveMuted: Bool
    let onAttachView: (NSView?) -> Void
    let onDetachView: (NSView) -> Void
    let onLiveVolumeChange: (Float) -> Void
    let onVoiceVolumeChange: (Int) -> Void
    let onToggleLiveMute: () -> Void
    let onEnterTheater: () -> Void
    let onClose: () -> Void

    @State private var showMixerPopover = false

    var body: some View {
        ZStack {
            Color.black

            MacLiveVideoHostView(
                onAttach: onAttachView,
                onDetach: onDetachView
            )

            VStack {
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Text("LIVE")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(GuaColors.liveRed)
                            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        Text(hostName.isEmpty ? "正在观看直播" : "\(hostName) 正在直播")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .glassEffect(.clear, in: .capsule)

                    Spacer()

                    GlassEffectContainer(spacing: 8) {
                        HStack(spacing: 8) {
                            Button {
                                showMixerPopover.toggle()
                            } label: {
                                Image(systemName: "slider.horizontal.3")
                                    .font(.system(size: 13))
                                    .foregroundStyle(.white)
                                    .frame(width: 30, height: 30)
                                    .glassEffect(.clear.interactive(), in: .circle)
                            }
                            .buttonStyle(.plain)
                            .help("音量混音")
                            .popover(isPresented: $showMixerPopover, arrowEdge: .bottom) {
                                VStack(spacing: 10) {
                                    HStack(spacing: 8) {
                                        Text("直播")
                                            .font(.system(size: 12))
                                            .foregroundStyle(Color(hex: 0xCBD5E1))
                                            .frame(width: 36, alignment: .leading)
                                        Slider(
                                            value: Binding(
                                                get: { Double(liveMuted ? 0 : liveVolume) },
                                                set: { onLiveVolumeChange(Float($0)) }
                                            ),
                                            in: 0...1
                                        )
                                        .tint(GuaColors.accent)
                                        Text("\(Int(((liveMuted ? 0 : liveVolume) * 100).rounded()))%")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(GuaColors.textSecondary)
                                            .frame(width: 36, alignment: .trailing)
                                    }

                                    HStack(spacing: 8) {
                                        Text("语音")
                                            .font(.system(size: 12))
                                            .foregroundStyle(Color(hex: 0xCBD5E1))
                                            .frame(width: 36, alignment: .leading)
                                        Slider(
                                            value: Binding(
                                                get: { Double(voiceVolume) },
                                                set: { onVoiceVolumeChange(Int($0.rounded())) }
                                            ),
                                            in: 0...200
                                        )
                                        .tint(GuaColors.speaking)
                                        Text("\(voiceVolume)%")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(GuaColors.textSecondary)
                                            .frame(width: 36, alignment: .trailing)
                                    }
                                }
                                .padding(14)
                                .frame(width: 260)
                                .background(GuaColors.surface)
                            }

                            Button(action: onToggleLiveMute) {
                                Image(systemName: liveMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(liveMuted ? GuaColors.liveRed : .white)
                                    .frame(width: 30, height: 30)
                                    .glassEffect(
                                        liveMuted
                                            ? .clear.tint(GuaColors.liveRed.opacity(0.32)).interactive()
                                            : .clear.interactive(),
                                        in: .circle
                                    )
                            }
                            .buttonStyle(.plain)
                            .help(liveMuted ? "取消静音" : "静音直播")

                            Button(action: onEnterTheater) {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.white)
                                    .frame(width: 30, height: 30)
                                    .glassEffect(.regular.tint(GuaColors.accent.opacity(0.65)).interactive(), in: .circle)
                            }
                            .buttonStyle(.plain)
                            .help("剧场弹幕模式")

                            Button(action: onClose) {
                                Image(systemName: "xmark")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 30, height: 30)
                                    .glassEffect(.clear.interactive(), in: .circle)
                            }
                            .buttonStyle(.plain)
                            .help("退出观看")
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(
                    LinearGradient(
                        colors: [Color.black.opacity(0.62), .clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

                Spacer()
            }
        }
    }
}

/// 桌面端剧场全屏看播 + 纯文字弹幕层（严格过滤所有非文字文件消息）。
private struct MacTheaterLiveOverlay: View {
    @Bindable var viewModel: RoomViewModel
    @State private var quickText: String = ""

    var body: some View {
        ZStack {
            Color.black

            MacLiveVideoHostView(
                onAttach: { viewModel.attachLiveView($0) },
                onDetach: { viewModel.detachLiveView($0) }
            )

            if viewModel.danmakuEnabled {
                MacDanmakuLayer(
                    items: viewModel.danmakuQueue.filter { MessageValidator.isDanmakuEligible($0) }
                )
                .allowsHitTesting(false)
            }

            VStack {
                GlassEffectContainer(spacing: 10) {
                    HStack(spacing: 10) {
                        Button {
                            viewModel.setLandscapeFullscreen(false)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "arrow.down.right.and.arrow.up.left")
                                    .font(.system(size: 12, weight: .semibold))
                                Text("退出剧场")
                                    .font(.system(size: 12.5, weight: .medium))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .glassEffect(.clear.interactive(), in: .capsule)
                        }
                        .buttonStyle(.plain)

                        HStack(spacing: 6) {
                            Circle()
                                .fill(GuaColors.liveRed)
                                .frame(width: 7, height: 7)
                            Text(viewModel.watchingHostName)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .glassEffect(.clear, in: .capsule)

                        Spacer()

                        Button {
                            viewModel.stopWatchingLive()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 32, height: 32)
                                .glassEffect(.clear.interactive(), in: .circle)
                        }
                        .buttonStyle(.plain)
                        .help("退出观看")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(
                    LinearGradient(
                        colors: [Color.black.opacity(0.68), .clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

                Spacer()

                GlassEffectContainer(spacing: 10) {
                    HStack(spacing: 10) {
                        Button {
                            viewModel.toggleDanmaku()
                        } label: {
                            Text(viewModel.danmakuEnabled ? "弹幕开" : "弹幕关")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(viewModel.danmakuEnabled ? Color(hex: 0xC7D2FE) : GuaColors.textSecondary)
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

                        HStack(spacing: 6) {
                            TextField(
                                "",
                                text: $quickText,
                                prompt: Text("发条弹幕…").foregroundStyle(Color.white.opacity(0.55))
                            )
                            .textFieldStyle(.plain)
                            .font(.system(size: 13))
                            .foregroundStyle(.white)
                            .onSubmit { sendQuickDanmaku() }

                            Button(action: sendQuickDanmaku) {
                                Image(systemName: "arrow.up")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 24, height: 24)
                                    .background(GuaColors.accentGradient)
                                    .clipShape(Circle())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .frame(maxWidth: 320)
                        .glassEffect(.clear, in: .capsule)

                        Spacer()

                        HStack(spacing: 6) {
                            Button {
                                viewModel.toggleLiveMute()
                            } label: {
                                Image(systemName: viewModel.liveMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(viewModel.liveMuted ? GuaColors.liveRed : .white)
                            }
                            .buttonStyle(.plain)

                            Slider(
                                value: Binding(
                                    get: { Double(viewModel.liveMuted ? 0 : viewModel.profile.liveVolume) },
                                    set: { viewModel.setLiveVolume(Float($0)) }
                                ),
                                in: 0...1
                            )
                            .frame(width: 96)
                            .tint(GuaColors.accent)
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .glassEffect(.clear, in: .capsule)

                        HeaderVoiceButton(
                            systemName: viewModel.micEnabled ? "mic.fill" : "mic.slash.fill",
                            activeAlert: !viewModel.micEnabled,
                            alertColor: GuaColors.liveRed,
                            onClick: { viewModel.toggleMic() }
                        )
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(
                    LinearGradient(
                        colors: [.clear, Color.black.opacity(0.72)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            }

            // 右侧迷你浮动头像列，供快速切换主播视角
            FloatingVoiceRailView(
                members: viewModel.members,
                activeLiveStream: viewModel.watchingStream,
                collapsed: false,
                showCollapseButton: false,
                onToggleCollapse: {},
                onMemberClick: { member in
                    if member.liveStream != nil {
                        viewModel.watchStreamer(member)
                    }
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
            .padding(.trailing, 14)
        }
    }

    private func sendQuickDanmaku() {
        let trimmed = quickText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if viewModel.sendTextMessage(trimmed) {
            quickText = ""
        }
    }
}

private struct MacDanmakuLayer: View {
    let items: [ChatItem]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(items.suffix(6)) { item in
                if let textBody = item.decodeTextBody() {
                    HStack(spacing: 6) {
                        Text("\(item.name):")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color(hex: 0xC7D2FE))
                        EmojiRichTextView(
                            text: textBody.text,
                            textColor: .white,
                            fontSize: 13,
                            allowLargeSingleEmoji: false
                        )
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.black.opacity(0.52))
                    .clipShape(Capsule())
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.top, 56)
        .padding(.leading, 18)
        .padding(.trailing, 80)
        .animation(.easeOut(duration: 0.25), value: items.map(\.id))
    }
}
