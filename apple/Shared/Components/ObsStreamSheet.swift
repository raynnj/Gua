import SwiftUI

/// 房内开播弹窗（无直播标题输入，提供 eRTMP 推荐推流参数与 WHIP 备选地址复制及开播状态切换）。
public struct ObsStreamSheetView: View {
    public let getFreshCredentials: () -> BroadcastCredentials?
    public let isBroadcasting: Bool
    public let onToggleBroadcast: () -> Void
    public let onDismiss: () -> Void

    @State private var credentials: BroadcastCredentials?
    @State private var copiedField: String?

    public init(
        getFreshCredentials: @escaping () -> BroadcastCredentials?,
        isBroadcasting: Bool,
        onToggleBroadcast: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.getFreshCredentials = getFreshCredentials
        self.isBroadcasting = isBroadcasting
        self.onToggleBroadcast = onToggleBroadcast
        self.onDismiss = onDismiss
    }

    public var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                Text("OBS 推流")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(GuaColors.textPrimary)

                if let creds = credentials {
                    copyRow(
                        label: "推荐：OBS 自定义推流 — 服务器",
                        value: creds.ertmp.server,
                        fieldId: "ertmp_server"
                    )
                    copyRow(
                        label: "推流码（1 小时内有效）",
                        value: creds.ertmp.streamKey,
                        fieldId: "ertmp_key"
                    )
                    copyRow(
                        label: "备选：OBS WHIP 地址",
                        value: creds.whipUrl,
                        fieldId: "whip"
                    )
                } else {
                    Text("当前版本暂未开启直播功能")
                        .font(.system(size: 13))
                        .foregroundStyle(GuaColors.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 12)
                        .background(GuaColors.inputBg)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(GuaColors.border, lineWidth: 1)
                        )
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
                .disabled(credentials == nil && !isBroadcasting)
                .opacity((credentials == nil && !isBroadcasting) ? 0.5 : 1)
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 28)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(GuaColors.surface)
        .onAppear {
            credentials = getFreshCredentials()
            copiedField = nil
        }
    }

    private func copyRow(label: String, value: String, fieldId: String) -> some View {
        let isCopied = copiedField == fieldId
        return VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(GuaColors.textSecondary)

            HStack(spacing: 8) {
                Text(value)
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
                    let fresh = getFreshCredentials() ?? credentials
                    credentials = fresh
                    let toCopy: String?
                    switch fieldId {
                    case "ertmp_server": toCopy = fresh?.ertmp.server
                    case "ertmp_key": toCopy = fresh?.ertmp.streamKey
                    default: toCopy = fresh?.whipUrl
                    }
                    if let target = toCopy {
                        PlatformUtils.copyToClipboard(target)
                        copiedField = fieldId
                    }
                } label: {
                    Text(isCopied ? "已复制" : "复制")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(GuaColors.textPrimary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(GuaColors.elevated)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }
}
