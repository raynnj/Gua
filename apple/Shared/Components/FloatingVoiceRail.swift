import SwiftUI

public struct VoiceMemberUi: Identifiable, Equatable, Sendable {
    public var id: String { uid }
    public let uid: String
    public let name: String
    public let avatarId: Int
    public let isSelf: Bool
    public let isSpeaking: Bool
    public let isMuted: Bool
    public let liveStream: String?
    public let inGame: Bool

    public init(
        uid: String,
        name: String,
        avatarId: Int,
        isSelf: Bool,
        isSpeaking: Bool,
        isMuted: Bool,
        liveStream: String?,
        inGame: Bool = false
    ) {
        self.uid = uid
        self.name = name
        self.avatarId = avatarId
        self.isSelf = isSelf
        self.isSpeaking = isSpeaking
        self.isMuted = isMuted
        self.liveStream = liveStream
        self.inGame = inGame
    }
}

/// 右侧紧凑浮动语音成员纵列：
/// - 28pt 小头像，严格限定在消息列表区域内，绝不遮挡底部输入框
/// - 带直播红标头像点击即拉流/切换主播视角
/// - 支持一键折叠/展开
public struct FloatingVoiceRailView: View {
    public let members: [VoiceMemberUi]
    public let activeLiveStream: String?
    public let collapsed: Bool
    public let showCollapseButton: Bool
    public let onToggleCollapse: () -> Void
    public let onMemberClick: (VoiceMemberUi) -> Void

    public init(
        members: [VoiceMemberUi],
        activeLiveStream: String?,
        collapsed: Bool,
        showCollapseButton: Bool = true,
        onToggleCollapse: @escaping () -> Void,
        onMemberClick: @escaping (VoiceMemberUi) -> Void
    ) {
        self.members = members
        self.activeLiveStream = activeLiveStream
        self.collapsed = collapsed
        self.showCollapseButton = showCollapseButton
        self.onToggleCollapse = onToggleCollapse
        self.onMemberClick = onMemberClick
    }

    public var body: some View {
        ViewThatFits(in: .vertical) {
            railContent
            ScrollView(.vertical, showsIndicators: false) {
                railContent
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .glassEffect(
            .regular.interactive(),
            in: RoundedRectangle(cornerRadius: 24, style: .continuous)
        )
        .animation(.spring(duration: 0.28, bounce: 0.15), value: collapsed)
    }

    private var railContent: some View {
        VStack(spacing: 8) {
            if collapsed {
                Text("\(members.count)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(GuaColors.speaking)
                    .padding(.horizontal, 4)
            } else {
                ForEach(members) { member in
                    memberButton(member)
                }
            }

            if showCollapseButton {
                Button(action: onToggleCollapse) {
                    Image(systemName: collapsed ? "chevron.down" : "chevron.up")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(GuaColors.textSecondary)
                        .frame(width: 24, height: 18)
                        .background(Color.white.opacity(0.07))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 7)
    }

    private func memberButton(_ member: VoiceMemberUi) -> some View {
        let isWatching = member.liveStream != nil && member.liveStream == activeLiveStream
        let showSpeaking = member.isSpeaking && !member.isMuted && !member.inGame
        let ringColor: Color = {
            if isWatching { return GuaColors.liveRed }
            if showSpeaking { return GuaColors.speaking }
            return Color.white.opacity(0.15)
        }()
        let ringWidth: CGFloat = (isWatching || showSpeaking) ? 2 : 1

        return Button {
            onMemberClick(member)
        } label: {
            ZStack {
                PresetAvatarView(avatarId: member.avatarId, size: 28)
                    .overlay(
                        Circle()
                            .stroke(ringColor, lineWidth: ringWidth)
                    )

                if member.liveStream != nil {
                    Circle()
                        .fill(GuaColors.liveRed)
                        .frame(width: 9, height: 9)
                        .overlay(
                            Circle()
                                .stroke(GuaColors.surface, lineWidth: 1.5)
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                } else if member.inGame {
                    Circle()
                        .fill(GuaColors.accentEnd)
                        .frame(width: 9, height: 9)
                        .overlay(
                            Circle()
                                .stroke(GuaColors.surface, lineWidth: 1.5)
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                }

                if member.isMuted {
                    ZStack {
                        Circle()
                            .fill(GuaColors.background)
                        Image(systemName: "mic.slash.fill")
                            .font(.system(size: 7))
                            .foregroundStyle(GuaColors.liveRed)
                    }
                    .frame(width: 13, height: 13)
                    .overlay(Circle().stroke(GuaColors.border, lineWidth: 1))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                }
            }
            .frame(width: 32, height: 32)
        }
        .buttonStyle(.plain)
    }
}
