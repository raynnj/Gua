import GuaCore
import SwiftUI

/// macOS 桌面端极简进房首屏：居中暗色玻璃卡片，包含 36 套本地预设头像、昵称、空白临时房间号、进房默认开麦与回车直进。
public struct MacJoinScreen: View {
    public let nickname: String
    public let avatarId: Int
    public let joinMicEnabled: Bool
    public let isEntering: Bool
    public let onNicknameChange: (String) -> Void
    public let onAvatarSelect: (Int) -> Void
    public let onJoinMicToggle: (Bool) -> Void
    public let onEnterRoom: (String) -> Void

    @State private var roomCode: String = ""
    @State private var nicknameInput: String = ""
    @State private var nicknameEdited: Bool = false
    @State private var activeCategory: String = "all"

    private let gridColumns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 6)

    public var body: some View {
        let filteredAvatars = PresetAvatarCatalog.filterByCategory(activeCategory)

        ZStack {
            GuaColors.background.ignoresSafeArea()

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 18) {
                    VStack(spacing: 10) {
                        PresetAvatarView(avatarId: avatarId, size: 78)
                            .overlay(Circle().stroke(GuaColors.accent, lineWidth: 3))

                        Text("Gua")
                            .font(.system(size: 22, weight: .bold))
                            .foregroundStyle(GuaColors.textPrimary)
                    }
                    .padding(.top, 8)

                    // 36 套多元本地预设头像 + 昵称
                    VStack(spacing: 12) {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(PresetAvatarCatalog.categories) { cat in
                                    let active = cat.id == activeCategory
                                    Button {
                                        activeCategory = cat.id
                                    } label: {
                                        Text(cat.label)
                                            .font(.system(size: 12, weight: active ? .semibold : .regular))
                                            .foregroundStyle(active ? Color(hex: 0xC7D2FE) : GuaColors.textSecondary)
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 5)
                                            .background(active ? GuaColors.accent.opacity(0.25) : Color.clear)
                                            .clipShape(Capsule())
                                            .overlay(
                                                Capsule()
                                                    .stroke(active ? GuaColors.accent.opacity(0.6) : Color.clear, lineWidth: 1)
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 2)
                        }

                        ScrollView(.vertical, showsIndicators: true) {
                            LazyVGrid(columns: gridColumns, spacing: 8) {
                                ForEach(filteredAvatars) { item in
                                    let selected = item.id == avatarId
                                    Button {
                                        onAvatarSelect(item.id)
                                    } label: {
                                        PresetAvatarView(avatarId: item.id, size: 42)
                                            .frame(width: 46, height: 46)
                                            .clipShape(Circle())
                                            .overlay(
                                                Circle()
                                                    .stroke(selected ? Color.white : Color.clear, lineWidth: 2.5)
                                            )
                                            .opacity(selected ? 1.0 : 0.72)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(2)
                        }
                        .frame(height: 170)

                        TextField(
                            "",
                            text: $nicknameInput,
                            prompt: Text("你的昵称").foregroundStyle(GuaColors.textSecondary)
                        )
                        .textFieldStyle(.plain)
                        .multilineTextAlignment(.center)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(GuaColors.textPrimary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(GuaColors.inputBg)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(GuaColors.border, lineWidth: 1)
                        )
                        .onChange(of: nicknameInput) { _, newValue in
                            let limited = String(newValue.prefix(16))
                            if limited != newValue { nicknameInput = limited }
                            nicknameEdited = true
                            onNicknameChange(limited)
                        }
                    }
                    .padding(14)
                    .background(GuaColors.surface)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(GuaColors.border, lineWidth: 1)
                    )

                    // 空白临时房间号（不保存历史）+ 进房默认开麦
                    VStack(spacing: 12) {
                        HStack(spacing: 8) {
                            TextField(
                                "",
                                text: $roomCode,
                                prompt: Text("输入房间号").foregroundStyle(GuaColors.textSecondary)
                            )
                            .textFieldStyle(.plain)
                            .font(.system(size: 15, weight: .semibold, design: .monospaced))
                            .foregroundStyle(GuaColors.textPrimary)
                            .onSubmit { submitEnterRoom() }
                            .onChange(of: roomCode) { _, newValue in
                                let filtered = String(
                                    newValue.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
                                        .prefix(32)
                                )
                                if filtered != newValue { roomCode = filtered }
                            }

                            Button {
                                roomCode = String(Int.random(in: 1000...9999))
                            } label: {
                                Image(systemName: "dice.fill")
                                    .font(.system(size: 15))
                                    .foregroundStyle(Color(hex: 0xA5B4FC))
                                    .frame(width: 32, height: 32)
                                    .background(Color.white.opacity(0.06))
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .help("随机生成房间号")
                        }
                        .padding(.leading, 14)
                        .padding(.trailing, 8)
                        .padding(.vertical, 7)
                        .background(GuaColors.inputBg)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(GuaColors.border, lineWidth: 1)
                        )

                        Toggle(isOn: Binding(
                            get: { joinMicEnabled },
                            set: { onJoinMicToggle($0) }
                        )) {
                            Text("进房开启麦克风")
                                .font(.system(size: 13))
                                .foregroundStyle(Color(hex: 0xCBD5E1))
                        }
                        .toggleStyle(.switch)
                        .tint(GuaColors.accent)
                        .padding(.horizontal, 4)
                    }
                    .padding(14)
                    .background(GuaColors.surface)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(GuaColors.border, lineWidth: 1)
                    )

                    Button(action: submitEnterRoom) {
                        HStack(spacing: 8) {
                            if isEntering {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(.white)
                            }
                            Text(isEntering ? "正在进入…" : "进入房间")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .background(GuaColors.accentGradient)
                        .opacity(isEntering ? 0.85 : 1.0)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(isEntering)
                }
                .frame(maxWidth: 440)
                .padding(.horizontal, 28)
                .padding(.vertical, 28)
                .frame(maxWidth: .infinity)
            }
            .disabled(isEntering)
        }
        .onAppear {
            if !nicknameEdited { nicknameInput = nickname }
        }
        .onChange(of: nickname) { _, newVal in
            if !nicknameEdited { nicknameInput = newVal }
        }
    }

    private func submitEnterRoom() {
        guard !isEntering else { return }
        let trimmed = roomCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = trimmed.isEmpty ? String(Int.random(in: 1000...9999)) : trimmed
        roomCode = target
        onEnterRoom(target)
    }
}
