import Foundation

public struct AudioDeviceOption: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public protocol RtcVoiceListener: AnyObject, Sendable {
    func onJoinResult(success: Bool, errorMessage: String?)
    func onDataChannelMessage(uid: String, data: Data)
    func onRemoteUserOffline(uid: String)
    func onSpeakingUsersChanged(speakingUids: Set<String>, localSpeaking: Bool)
    func onConnectionLost(reason: String?)
}

public protocol RtcVoiceEngine: AnyObject, Sendable {
    func joinRoom(
        base64Token: String,
        displayName: String,
        initialMicEnabled: Bool,
        initialVoiceVolume: Int,
        initialDeafened: Bool,
        listener: any RtcVoiceListener
    ) async
    func leaveRoom() async
    func setMicMuted(_ muted: Bool)
    func setDeafened(_ deafened: Bool)
    func setPlayoutVolume(_ volume: Int)
    func setVoiceIsolation(allowedUids: Set<String>?, mutedUids: Set<String>)
    @discardableResult
    func sendDataChannelMessage(_ data: Data) -> Bool
    func releaseEngine()
    func releaseEngineSync()

    // 桌面端音频输入/输出设备枚举与切换（iOS 默认返回空）
    func listAudioInputDevices() async -> [AudioDeviceOption]
    func listAudioOutputDevices() async -> [AudioDeviceOption]
    func currentAudioInputDeviceId() async -> String?
    func currentAudioOutputDeviceId() async -> String?
    func selectAudioInputDevice(id: String)
    func selectAudioOutputDevice(id: String)
}

public extension RtcVoiceEngine {
    func setVoiceIsolation(allowedUids: Set<String>?, mutedUids: Set<String>) {}
    func listAudioInputDevices() async -> [AudioDeviceOption] { [] }
    func listAudioOutputDevices() async -> [AudioDeviceOption] { [] }
    func currentAudioInputDeviceId() async -> String? { nil }
    func currentAudioOutputDeviceId() async -> String? { nil }
    func selectAudioInputDevice(id: String) {}
    func selectAudioOutputDevice(id: String) {}
}

/// 当未配置云密钥或离线预览时使用的空实现，保证 UI 与本地消息闭环可正常运行。
public final class NoOpRtcVoiceEngine: RtcVoiceEngine, @unchecked Sendable {
    public init() {}

    public func joinRoom(
        base64Token: String,
        displayName: String,
        initialMicEnabled: Bool,
        initialVoiceVolume: Int,
        initialDeafened: Bool,
        listener: any RtcVoiceListener
    ) async {
        guard !Task.isCancelled else { return }
        listener.onJoinResult(success: true, errorMessage: nil)
    }

    public func leaveRoom() async {}
    public func setMicMuted(_ muted: Bool) {}
    public func setDeafened(_ deafened: Bool) {}
    public func setPlayoutVolume(_ volume: Int) {}
    public func sendDataChannelMessage(_ data: Data) -> Bool { true }
    public func releaseEngine() {}
    public func releaseEngineSync() {}
}
