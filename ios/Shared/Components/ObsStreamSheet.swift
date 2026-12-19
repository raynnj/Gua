import SwiftUI

/// 房内底部开播弹窗（无直播标题输入，直接复制 OBS WHIP 地址与开关直播状态）。
public struct ObsStreamSheetView: View {
    public let getFreshWhipUrl: () -> String?
    public let isBroadcasting: Bool
    public let onToggleBroadcast: () -> Void
    public let onDismiss: () -> Void

    @State private var whipUrl: String?
    @State private var copied = false

    public init(
        getFreshWhipUrl: @escaping () -> String?,
        isBroadcasting: Bool,
        onToggleBroadcast: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.getFreshWhipUrl = getFreshWhipUrl
        self.isBroadcasting = isBroadcasting
        self.onToggleBroadcast = onToggleBroadcast
        self.onDismiss = onDismiss
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("OBS 推流")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(GuaColors.textPrimary)

            VStack(alignment: .leading, spacing: 8) {
                Text("推流地址（OBS 服务选 WHIP）")
                    .font(.system(size: 12))
                    .foregroundStyle(GuaColors.textSecondary)

                HStack(spacing: 8) {
                    Text(whipUrl ?? "暂未启用直播推流功能")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(Color(hex: 0xA5B4FC))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(GuaColors.inputBg)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(GuaColors.border, lineWidth: 1)
                        )

                    Button {
                        if let target = whipUrl ?? getFreshWhipUrl() {
                            whipUrl = target
                            PlatformUtils.copyToClipboard(target)
                            copied = true
                        }
                    } label: {
                        Text(copied ? "已复制" : "复制")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(GuaColors.textPrimary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(GuaColors.elevated)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .disabled(whipUrl == nil)
                    .buttonStyle(.plain)
                }
            }

            Button {
                onToggleBroadcast()
                onDismiss()
            } label: {
                Text(isBroadcasting ? "结束直播" : "开启直播")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(isBroadcasting ? GuaColors.liveRed : GuaColors.accent)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 20)
        .padding(.top, 20)
        .padding(.bottom, 28)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(GuaColors.surface)
        .onAppear {
            whipUrl = getFreshWhipUrl()
        }
    }
}
