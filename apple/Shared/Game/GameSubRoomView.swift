import GuaCore
import SwiftUI

/// 小游戏独立子房间三段式容器（iOS 26 / macOS 26 共享）：
/// 1. 顶栏：退出子房间（带防误触确认）、游戏名与同桌人数、本桌语音头像与麦/闭耳/音效控制
/// 2. 中部：本地离线小游戏画布（GuaGameWebView）
/// 3. 底部：宿主原生可折叠紧凑桌内聊天框（支持 68 套动图表情，与外层聊天完全隔离）
public struct GameSubRoomView<TrailingControls: View>: View {
    @Bindable public var viewModel: RoomViewModel
    public let subRoom: ActiveSubRoomUi
    private let trailingControls: TrailingControls

    @State private var chatCollapsed: Bool = false
    @State private var showEmojiPanel: Bool = false
    @State private var chatInput: String = ""
    @State private var showExitConfirm: Bool = false

    public init(
        viewModel: RoomViewModel,
        subRoom: ActiveSubRoomUi,
        @ViewBuilder trailingControls: () -> TrailingControls
    ) {
        self.viewModel = viewModel
        self.subRoom = subRoom
        self.trailingControls = trailingControls()
    }

    public var body: some View {
        VStack(spacing: 0) {
            subRoomTopBar

            GuaGameWebView(
                viewModel: viewModel,
                sid: subRoom.sid,
                entryPath: subRoom.entryPath
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(GuaColors.background)

            compactBottomChatBox
        }
        .background(GuaColors.background.ignoresSafeArea())
        .alert("退出游戏？", isPresented: $showExitConfirm) {
            Button("继续游玩", role: .cancel) {}
            Button("退出游戏", role: .destructive) {
                viewModel.leaveGameSubRoom()
            }
        } message: {
            Text(
                subRoom.role == GameRoles.host
                    ? "你是当前房主，退出将结束本桌对局并返回房间语音。"
                    : "当前对局正在进行中，确定退出并返回房间语音吗？"
            )
        }
    }

    private var subRoomTopBar: some View {
        HStack(spacing: 8) {
            Button {
                let needConfirm = subRoom.role == GameRoles.host ||
                    (subRoom.role == GameRoles.player && subRoom.phase == GamePhases.playing)
                if needConfirm {
                    showExitConfirm = true
                } else {
                    viewModel.leaveGameSubRoom()
                }
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(GuaColors.textPrimary)
                    .frame(width: 32, height: 32)
                    .background(Color.white.opacity(0.06))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 1) {
                Text(subRoom.gameName)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(GuaColors.textPrimary)
                    .lineLimit(1)
                Text("\(max(viewModel.subRoomMembers.count, 1)) 人在桌")
                    .font(.system(size: 11))
                    .foregroundStyle(GuaColors.textSecondary)
            }

            Spacer(minLength: 4)

            HStack(spacing: 4) {
                ForEach(viewModel.subRoomMembers.prefix(5)) { member in
                    let isSpeaking = member.isSpeaking && !member.isMuted
                    PresetAvatarView(avatarId: member.avatarId, size: 24)
                        .overlay(
                            Circle()
                                .stroke(
                                    isSpeaking ? GuaColors.speaking : Color.white.opacity(0.18),
                                    lineWidth: isSpeaking ? 2 : 1
                                )
                        )
                }
            }

            trailingControls

            Button {
                viewModel.toggleGameSfxMuted()
            } label: {
                Image(systemName: subRoom.sfxMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(subRoom.sfxMuted ? GuaColors.textSecondary : GuaColors.textPrimary)
                    .frame(width: 32, height: 32)
                    .background(GuaColors.elevated)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)

            Button {
                viewModel.toggleMic()
            } label: {
                Image(systemName: viewModel.micEnabled ? "mic.fill" : "mic.slash.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(viewModel.micEnabled ? GuaColors.speaking : GuaColors.liveRed)
                    .frame(width: 32, height: 32)
                    .background(
                        (viewModel.micEnabled ? GuaColors.speaking : GuaColors.liveRed).opacity(0.18)
                    )
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)

            Button {
                viewModel.toggleDeafen()
            } label: {
                Image(systemName: viewModel.deafened ? "headphones.circle.fill" : "headphones")
                    .font(.system(size: 13))
                    .foregroundStyle(viewModel.deafened ? GuaColors.deafenAmber : GuaColors.textPrimary)
                    .frame(width: 32, height: 32)
                    .background(
                        viewModel.deafened ? GuaColors.deafenAmber.opacity(0.2) : GuaColors.elevated
                    )
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(GuaColors.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(GuaColors.border).frame(height: 0.5)
        }
    }

    private var compactBottomChatBox: some View {
        let trimmed = chatInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let overLimit = MessageValidator.utf8ByteLength(trimmed) > MessageValidator.maxGameChatUtf8Bytes

        return VStack(spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    chatCollapsed.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "bubble.left.and.bubble.right.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(Color(hex: 0xA78BFA))
                    if chatCollapsed, let last = viewModel.subRoomChatMessages.last {
                        Text("\(last.name): \(last.text)")
                            .font(.system(size: 11))
                            .foregroundStyle(GuaColors.textSecondary)
                            .lineLimit(1)
                    } else {
                        Text("桌内聊天")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(GuaColors.textSecondary)
                    }
                    Spacer()
                    Image(systemName: chatCollapsed ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(GuaColors.textSecondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if !chatCollapsed {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: 5) {
                            if viewModel.subRoomChatMessages.isEmpty {
                                Text("仅本桌可见的语音与文字聊天")
                                    .font(.system(size: 11))
                                    .foregroundStyle(GuaColors.textSecondary)
                            } else {
                                ForEach(viewModel.subRoomChatMessages) { msg in
                                    HStack(alignment: .top, spacing: 6) {
                                        PresetAvatarView(avatarId: msg.avatar, size: 18)
                                        Text("\(msg.name):")
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(Color(hex: 0xA78BFA))
                                            .lineLimit(1)
                                        EmojiRichTextView(
                                            text: msg.text,
                                            textColor: GuaColors.textPrimary,
                                            fontSize: 12,
                                            allowLargeSingleEmoji: false
                                        )
                                    }
                                    .id(msg.id)
                                }
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                    }
                    .frame(height: 82)
                    .onChange(of: viewModel.subRoomChatMessages.count) { _, _ in
                        if let lastId = viewModel.subRoomChatMessages.last?.id {
                            proxy.scrollTo(lastId, anchor: .bottom)
                        }
                    }
                }
            }

            if showEmojiPanel {
                ScrollView(.vertical, showsIndicators: false) {
                    let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 8)
                    LazyVGrid(columns: columns, spacing: 6) {
                        ForEach(CustomEmojis.allCodes, id: \.self) { code in
                            Button {
                                chatInput += "::\(code)::"
                            } label: {
                                CustomEmojiIconView(code: code, size: 28)
                                    .frame(width: 34, height: 34)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
                .frame(height: 124)
                .background(GuaColors.background)
            }

            HStack(spacing: 6) {
                Button {
                    showEmojiPanel.toggle()
                } label: {
                    Image(systemName: "face.smiling")
                        .font(.system(size: 16))
                        .foregroundStyle(showEmojiPanel ? Color(hex: 0xA78BFA) : GuaColors.textSecondary)
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(.plain)

                TextField(
                    "",
                    text: $chatInput,
                    prompt: Text("桌内发句消息…").foregroundStyle(GuaColors.textSecondary)
                )
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(GuaColors.textPrimary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(GuaColors.inputBg)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(overLimit ? GuaColors.liveRed.opacity(0.75) : GuaColors.border, lineWidth: 1)
                )
                .onSubmit {
                    submitSubChat()
                }

                Button(action: submitSubChat) {
                    Image(systemName: "paperplane.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(GuaColors.accentGradient)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(trimmed.isEmpty || overLimit)
                .opacity((trimmed.isEmpty || overLimit) ? 0.5 : 1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .background(GuaColors.surface)
        .overlay(alignment: .top) {
            Rectangle().fill(GuaColors.border).frame(height: 0.5)
        }
    }

    private func submitSubChat() {
        let trimmed = chatInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if viewModel.sendSubRoomChat(trimmed) {
            chatInput = ""
            showEmojiPanel = false
        }
    }
}

public extension GameSubRoomView where TrailingControls == EmptyView {
    init(viewModel: RoomViewModel, subRoom: ActiveSubRoomUi) {
        self.init(viewModel: viewModel, subRoom: subRoom) {
            EmptyView()
        }
    }
}
