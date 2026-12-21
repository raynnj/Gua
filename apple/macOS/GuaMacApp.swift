import AppKit
import SwiftUI

@MainActor
final class GuaMacAppDelegate: NSObject, NSApplicationDelegate {
    var onWillTerminate: (@MainActor () -> Void)?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        onWillTerminate?()
    }
}

@main
struct GuaMacApp: App {
    @NSApplicationDelegateAdaptor(GuaMacAppDelegate.self) private var appDelegate
    @State private var viewModel = RoomViewModel()

    var body: some Scene {
        WindowGroup {
            ZStack(alignment: .bottom) {
                if viewModel.lifecycleState == .idle || viewModel.lifecycleState == .entering {
                    MacJoinScreen(
                        nickname: viewModel.profile.nickname,
                        avatarId: viewModel.profile.avatarId,
                        joinMicEnabled: viewModel.profile.joinMicEnabled,
                        isEntering: viewModel.lifecycleState == .entering,
                        onNicknameChange: { viewModel.updateNickname($0) },
                        onAvatarSelect: { viewModel.updateAvatarId($0) },
                        onJoinMicToggle: { viewModel.updateJoinMicEnabled($0) },
                        onEnterRoom: { viewModel.enterRoom($0) }
                    )
                } else {
                    MacRoomScreen(viewModel: viewModel)
                }

                ToastOverlayView(
                    message: viewModel.toastMessage,
                    onConsume: { viewModel.consumeToast() }
                )
            }
            .frame(minWidth: 680, minHeight: 520)
            .preferredColorScheme(.dark)
            .navigationTitle(viewModel.currentRoomCode.map { "Gua · \($0)" } ?? "Gua")
            .onAppear {
                appDelegate.onWillTerminate = { [viewModel] in
                    viewModel.leaveRoomOnTerminate()
                }
                PlatformUtils.sweepStaleUploadTempFiles()
            }
        }
        .defaultSize(width: 1080, height: 720)
        .commands {
            CommandMenu("语音") {
                Button(viewModel.micEnabled ? "关闭麦克风" : "开启麦克风") {
                    viewModel.toggleMic()
                }
                .keyboardShortcut("m", modifiers: [.command, .shift])
                .disabled(viewModel.lifecycleState != .inRoom)

                Button(viewModel.deafened ? "恢复收听语音" : "闭耳（静音房内语音）") {
                    viewModel.toggleDeafen()
                }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(viewModel.lifecycleState != .inRoom)

                Divider()

                Button("离开房间") {
                    viewModel.leaveRoom()
                }
                .keyboardShortcut("w", modifiers: [.command, .shift])
                .disabled(viewModel.lifecycleState != .inRoom)
            }
        }
    }
}
