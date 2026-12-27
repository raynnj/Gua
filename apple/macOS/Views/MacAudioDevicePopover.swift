import SwiftUI

/// macOS 桌面端音频设备选择与双轨音量混音 Popover。
public struct MacAudioDevicePopover: View {
    @Bindable public var viewModel: RoomViewModel

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("音频设备与音量")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(GuaColors.textPrimary)
                Spacer()
                Button {
                    viewModel.refreshAudioDevices()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(GuaColors.textSecondary)
                        .frame(width: 24, height: 24)
                        .background(Color.white.opacity(0.06))
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("刷新音频设备")
            }

            deviceSection(
                title: "麦克风",
                icon: "mic.fill",
                devices: viewModel.audioInputDevices,
                selectedId: viewModel.selectedAudioInputId,
                emptyText: "使用系统默认麦克风",
                onSelect: { viewModel.selectAudioInput(id: $0) }
            )

            deviceSection(
                title: "扬声器 / 耳机",
                icon: "headphones",
                devices: viewModel.audioOutputDevices,
                selectedId: viewModel.selectedAudioOutputId,
                emptyText: "使用系统默认输出",
                onSelect: { viewModel.selectAudioOutput(id: $0) }
            )

            Divider()
                .overlay(GuaColors.border)

            VStack(spacing: 10) {
                HStack(spacing: 10) {
                    Text("语音音量")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(hex: 0xCBD5E1))
                        .frame(width: 54, alignment: .leading)
                    Slider(
                        value: Binding(
                            get: { Double(viewModel.profile.voiceVolume) },
                            set: { viewModel.setVoiceVolume(Int($0.rounded())) }
                        ),
                        in: 0...200
                    )
                    .tint(GuaColors.speaking)
                    Text("\(viewModel.profile.voiceVolume)%")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(GuaColors.textSecondary)
                        .frame(width: 38, alignment: .trailing)
                }

                HStack(spacing: 10) {
                    Text("直播音量")
                        .font(.system(size: 12))
                        .foregroundStyle(Color(hex: 0xCBD5E1))
                        .frame(width: 54, alignment: .leading)
                    Slider(
                        value: Binding(
                            get: { Double(viewModel.liveMuted ? 0 : viewModel.profile.liveVolume) },
                            set: { viewModel.setLiveVolume(Float($0)) }
                        ),
                        in: 0...1
                    )
                    .tint(GuaColors.accent)
                    Text("\(Int(((viewModel.liveMuted ? 0 : viewModel.profile.liveVolume) * 100).rounded()))%")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(GuaColors.textSecondary)
                        .frame(width: 38, alignment: .trailing)
                }
            }
        }
        .padding(14)
        .frame(width: 312)
        .background(GuaColors.surface)
        .onAppear {
            viewModel.refreshAudioDevices()
        }
    }

    private func deviceSection(
        title: String,
        icon: String,
        devices: [AudioDeviceOption],
        selectedId: String?,
        emptyText: String,
        onSelect: @escaping (String) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11))
                    .foregroundStyle(GuaColors.textSecondary)
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(GuaColors.textSecondary)
            }

            if devices.isEmpty {
                Text(emptyText)
                    .font(.system(size: 12))
                    .foregroundStyle(GuaColors.textSecondary.opacity(0.8))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(GuaColors.inputBg)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else {
                let listContent = VStack(spacing: 4) {
                    ForEach(devices) { device in
                        let isSelected = device.id == selectedId
                        Button {
                            onSelect(device.id)
                        } label: {
                            HStack(spacing: 8) {
                                Text(device.name)
                                    .font(.system(size: 12))
                                    .foregroundStyle(isSelected ? GuaColors.textPrimary : Color(hex: 0xCBD5E1))
                                    .lineLimit(1)
                                Spacer()
                                if isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(GuaColors.accent)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(isSelected ? GuaColors.accent.opacity(0.18) : GuaColors.inputBg)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(isSelected ? GuaColors.accent.opacity(0.45) : GuaColors.border, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                if devices.count > 4 {
                    ScrollView(.vertical, showsIndicators: true) {
                        listContent
                    }
                    .frame(height: 156)
                } else {
                    listContent
                }
            }
        }
    }
}
