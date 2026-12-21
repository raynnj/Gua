import GuaCore
import SwiftUI

/// iOS 极简首屏：36 套分类预设头像、昵称、空白临时房间号（不记历史）、进房默认开麦与「进入房间」主按钮。
public struct IOSJoinScreen: View {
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

            VStack(spacing: 0) {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 20) {
                        VStack(spacing: 10) {
                            PresetAvatarView(avatarId: avatarId, size: 84)
                                .overlay(Circle().stroke(GuaColors.accent, lineWidth: 3))

                            Text("Gua")
                                .font(.system(size: 22, weight: .bold))
                                .foregroundStyle(GuaColors.textPrimary)
                        }
                        .padding(.top, 14)

                        // 36 套多元本地预设头像 + 昵称卡片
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

                            ScrollView(.vertical, showsIndicators: false) {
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
                            .frame(height: 174)

                            TextField(
                                "",
                                text: $nicknameInput,
                                prompt: Text("你的昵称").foregroundStyle(GuaColors.textSecondary)
                            )
                            .multilineTextAlignment(.center)
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(GuaColors.textPrimary)
                            .tint(GuaColors.accent)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .background(GuaColors.inputBg)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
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
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .stroke(GuaColors.border, lineWidth: 1)
                        )

                        // 空白临时房间号 + 进房默认开麦
                        VStack(spacing: 14) {
                            HStack(spacing: 8) {
                                TextField(
                                    "",
                                    text: $roomCode,
                                    prompt: Text("输入房间号").foregroundStyle(GuaColors.textSecondary)
                                )
                                .font(.system(size: 16, weight: .semibold, design: .monospaced))
                                .foregroundStyle(GuaColors.textPrimary)
                                .tint(GuaColors.accent)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled(true)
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
                                        .font(.system(size: 16))
                                        .foregroundStyle(Color(hex: 0xA5B4FC))
                                        .frame(width: 34, height: 34)
                                        .background(Color.white.opacity(0.06))
                                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("随机房间号")
                            }
                            .padding(.leading, 14)
                            .padding(.trailing, 8)
                            .padding(.vertical, 8)
                            .background(GuaColors.inputBg)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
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
                            .tint(GuaColors.accent)
                            .padding(.horizontal, 4)
                        }
                        .padding(16)
                        .background(GuaColors.surface)
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .stroke(GuaColors.border, lineWidth: 1)
                        )
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 16)
                }
                .scrollDismissesKeyboard(.interactively)
                .disabled(isEntering)

                Button {
                    guard !isEntering else { return }
                    let trimmed = roomCode.trimmingCharacters(in: .whitespacesAndNewlines)
                    let target = trimmed.isEmpty ? String(Int.random(in: 1000...9999)) : trimmed
                    roomCode = target
                    onEnterRoom(target)
                } label: {
                    HStack(spacing: 8) {
                        if isEntering {
                            ProgressView()
                                .tint(.white)
                        }
                        Text(isEntering ? "正在进入…" : "进入房间")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .background(GuaColors.accentGradient)
                    .opacity(isEntering ? 0.85 : 1.0)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(isEntering)
                .padding(.horizontal, 24)
                .padding(.top, 10)
                .padding(.bottom, 20)
            }
        }
        .onAppear {
            if !nicknameEdited { nicknameInput = nickname }
        }
        .onChange(of: nickname) { _, newVal in
            if !nicknameEdited { nicknameInput = newVal }
        }
    }
}
