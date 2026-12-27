import SwiftUI

/// 房内开播弹窗（无直播标题输入，提供 eRTMP 推荐推流参数与 WHIP 备选地址复制及开播状态切换）。
public struct ObsStreamSheetView: View {
    public let getFreshCredentials: () async -> BroadcastCredentials?
    public let isBroadcasting: Bool
    public let onToggleBroadcast: () -> Void
    public let onDismiss: () -> Void

    @State private var credentials: BroadcastCredentials?
    @State private var isLoading: Bool = true
    @State private var copiedField: String?

    public init(
        getFreshCredentials: @escaping () async -> BroadcastCredentials?,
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
        #if os(macOS)
        sheetContent
            .fixedSize(horizontal: false, vertical: true)
            .background(GuaColors.surface)
            .task {
                await reloadCredentials()
            }
        #else
        ScrollView(.vertical, showsIndicators: false) {
            sheetContent
        }
        .background(GuaColors.surface)
        .task {
            await reloadCredentials()
        }
        #endif
    }

    @MainActor
    private func reloadCredentials() async {
        isLoading = true
        copiedField = nil
        credentials = await getFreshCredentials()
        isLoading = false
    }

    private var sheetContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("OBS 推流")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(GuaColors.textPrimary)
                Spacer()
                #if os(macOS)
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(GuaColors.textSecondary)
                        .frame(width: 26, height: 26)
                        .background(GuaColors.elevated)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .help("关闭")
                #endif
            }

            if isLoading {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在获取推流地址…")
                        .font(.system(size: 13))
                        .foregroundStyle(GuaColors.textSecondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
                .background(GuaColors.inputBg)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if let creds = credentials {
                VStack(alignment: .leading, spacing: 10) {
                    Text("方式一：OBS 自定义推流（eRTMP 推荐）")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(GuaColors.textPrimary)
                    Text("在 OBS「设置 → 直播」中将服务选为「自定义...」，分别填入下方服务器与推流码。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(GuaColors.textSecondary)
                    copyRow(
                        label: "服务器（eRTMP）",
                        value: creds.ertmp.server,
                        fieldId: "ertmp_server"
                    )
                    copyRow(
                        label: "推流码（1 小时内有效）",
                        value: creds.ertmp.streamKey,
                        fieldId: "ertmp_key"
                    )
                }

                Divider()
                    .overlay(GuaColors.border)

                VStack(alignment: .leading, spacing: 10) {
                    Text("方式二：OBS WHIP 推流（备选）")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(GuaColors.textPrimary)
                    copyRow(
                        label: "WHIP 地址（Bearer Token 留空）",
                        value: creds.whipUrl,
                        fieldId: "whip"
                    )
                }
            } else {
                HStack(spacing: 10) {
                    Text("暂未获取推流地址，请稍后重试")
                        .font(.system(size: 13))
                        .foregroundStyle(GuaColors.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Button {
                        Task {
                            await reloadCredentials()
                        }
                    } label: {
                        Text("重试")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(GuaColors.accent)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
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
                    .padding(.vertical, 12)
                    .background(isBroadcasting ? GuaColors.liveRed : GuaColors.accent)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(credentials == nil && !isBroadcasting)
            .opacity((credentials == nil && !isBroadcasting) ? 0.5 : 1)
        }
        .padding(.horizontal, 20)
        .padding(.top, 20)
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, alignment: .leading)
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
                    let toCopy: String?
                    switch fieldId {
                    case "ertmp_server": toCopy = credentials?.ertmp.server
                    case "ertmp_key": toCopy = credentials?.ertmp.streamKey
                    default: toCopy = credentials?.whipUrl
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
