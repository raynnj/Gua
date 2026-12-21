import SwiftUI
import UIKit

@MainActor
final class GuaIOSAppDelegate: NSObject, UIApplicationDelegate {
    var onWillTerminate: (@MainActor () -> Void)?

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        OrientationManager.shared.orientationLock
    }

    func applicationWillTerminate(_ application: UIApplication) {
        onWillTerminate?()
    }
}

@main
struct GuaIOSApp: App {
    @UIApplicationDelegateAdaptor(GuaIOSAppDelegate.self) private var appDelegate
    @State private var viewModel = RoomViewModel()

    var body: some Scene {
        WindowGroup {
            ZStack(alignment: .bottom) {
                if viewModel.lifecycleState == .idle || viewModel.lifecycleState == .entering {
                    IOSJoinScreen(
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
                    IOSRoomScreen(viewModel: viewModel)
                }

                ToastOverlayView(
                    message: viewModel.toastMessage,
                    onConsume: { viewModel.consumeToast() }
                )
            }
            .preferredColorScheme(.dark)
            .onAppear {
                appDelegate.onWillTerminate = { [viewModel] in
                    viewModel.leaveRoomOnTerminate()
                }
                PlatformUtils.sweepStaleUploadTempFiles()
            }
            .onChange(of: viewModel.watchingStream) { _, watching in
                UIApplication.shared.isIdleTimerDisabled = (watching != nil)
            }
        }
    }
}
