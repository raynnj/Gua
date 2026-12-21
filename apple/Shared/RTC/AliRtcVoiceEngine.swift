import AVFoundation
import Foundation

/// 阿里云 ARTC 原生语音引擎封装（iOS & macOS 通用）：
/// - iOS：配置 AVAudioSession (.playAndRecord + .defaultToSpeaker + .allowBluetoothA2DP + .mixWithOthers)，
///   蓝牙耳机保持 A2DP 立体声高音质输出，机身麦采集并开启软件 3A，同时与 RTS/内嵌视频无缝混音
/// - macOS：直接通过 CoreAudio 使用系统输入/输出设备，与 RTS 直播天然多路混音
/// - 闭麦始终调用 muteLocalMic(true, mode: .allAudioMode) 推静音帧，确保 DataChannel 不断链
/// - 退房时彻底 leaveChannel + destroy，杜绝后台空跑
#if GUA_ENABLE_ALIYUN_SDK
public final class AliRtcVoiceEngine: NSObject, RtcVoiceEngine, AliRtcEngineDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var engine: AliRtcEngine?
    private weak var listener: (any RtcVoiceListener)?
    private var savedVoiceVolume: Int = 100
    private var isDeafened: Bool = false
    #if os(iOS)
    private var interruptionObserver: NSObjectProtocol?
    #endif

    public override init() {
        super.init()
    }

    deinit {
        stopObservingAudioInterruptions()
    }

    public func joinRoom(
        base64Token: String,
        displayName: String,
        initialMicEnabled: Bool,
        initialVoiceVolume: Int,
        listener: any RtcVoiceListener
    ) {
        lock.lock()
        self.listener = listener
        self.savedVoiceVolume = min(max(initialVoiceVolume, 0), 200)
        self.isDeafened = false
        let volume = self.savedVoiceVolume
        lock.unlock()

        configureAudioSessionForVoiceAndMedia()
        startObservingAudioInterruptions()

        let rtc = ensureEngine()
        // 必须在入会前设置音频模式与场景：固定高音质音乐场景 + 通信模式
        rtc.setAudioProfile(.engineHighQualityMode, audio_scene: .sceneMusicMode)
        rtc.setChannelProfile(.communication)

        // 开启双向自定义消息通道（DataChannel）
        rtc.setParameter("{\"data\":{\"enablePubDataChannel\":true,\"enableSubDataChannel\":true}}")

        // 纯语音房间：关闭视频推拉，保留音频流支撑 DataChannel
        rtc.publishLocalVideoStream(false)
        rtc.publishLocalAudioStream(true)
        rtc.setDefaultSubscribeAllRemoteVideoStreams(false)
        rtc.setDefaultSubscribeAllRemoteAudioStreams(true)
        rtc.subscribeAllRemoteAudioStreams(true)

        // 说话音量回调（每 400ms）
        rtc.enableAudioVolumeIndication(400, smooth: 3, reportVad: 1)

        // 按进房开关设置初始开/闭麦与音量
        rtc.muteLocalMic(!initialMicEnabled, mode: .allAudioMode)
        rtc.setPlayoutVolume(volume)

        let ret = rtc.joinChannel(base64Token, channelId: nil, userId: nil, name: displayName) { [weak self] errCode, _, _, _ in
            guard let self else { return }
            if errCode != 0 {
                self.stopObservingAudioInterruptions()
                self.deactivateAudioSession()
            }
            let target = self.currentListener()
            target?.onJoinResult(
                success: errCode == 0,
                errorMessage: errCode == 0 ? nil : "进入语音房间失败，请稍后重试"
            )
        }
        if ret != 0 {
            stopObservingAudioInterruptions()
            deactivateAudioSession()
            listener.onJoinResult(success: false, errorMessage: "进入语音房间失败，请稍后重试")
        }
    }

    public func leaveRoom() {
        lock.lock()
        let rtc = engine
        listener = nil
        lock.unlock()

        stopObservingAudioInterruptions()
        rtc?.leaveChannel()
        deactivateAudioSession()
    }

    public func setMicMuted(_ muted: Bool) {
        currentEngine()?.muteLocalMic(muted, mode: .allAudioMode)
    }

    public func setDeafened(_ deafened: Bool) {
        lock.lock()
        isDeafened = deafened
        let vol = deafened ? 0 : savedVoiceVolume
        let rtc = engine
        lock.unlock()

        rtc?.setPlayoutVolume(vol)
    }

    public func setPlayoutVolume(_ volume: Int) {
        lock.lock()
        savedVoiceVolume = min(max(volume, 0), 200)
        let effective = isDeafened ? 0 : savedVoiceVolume
        let rtc = engine
        lock.unlock()

        rtc?.setPlayoutVolume(effective)
    }

    @discardableResult
    public func sendDataChannelMessage(_ data: Data) -> Bool {
        guard let rtc = currentEngine() else { return false }
        let msg = AliRtcDataChannelMsg()
        msg.type = .custom
        msg.data = data
        return rtc.sendDataChannelMessage(msg) == 0
    }

    public func releaseEngine() {
        lock.lock()
        let rtc = engine
        engine = nil
        listener = nil
        lock.unlock()

        stopObservingAudioInterruptions()
        if rtc != nil {
            rtc?.leaveChannel()
            AliRtcEngine.destroy()
        }
        deactivateAudioSession()
    }

    private func ensureEngine() -> AliRtcEngine {
        lock.lock()
        if let existing = engine {
            lock.unlock()
            return existing
        }
        lock.unlock()

        let created = AliRtcEngine.sharedInstance(self, extras: nil)

        lock.lock()
        engine = created
        lock.unlock()
        return created
    }

    private func currentEngine() -> AliRtcEngine? {
        lock.lock()
        defer { lock.unlock() }
        return engine
    }

    private func currentListener() -> (any RtcVoiceListener)? {
        lock.lock()
        defer { lock.unlock() }
        return listener
    }

    private func configureAudioSessionForVoiceAndMedia() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(
                .playAndRecord,
                mode: .default,
                options: [.defaultToSpeaker, .allowBluetoothA2DP, .mixWithOthers]
            )
            try session.setActive(true)
        } catch {
            // 忽略音频会话配置异常，避免中断进房流程
        }
        #endif
    }

    private func deactivateAudioSession() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    private func startObservingAudioInterruptions() {
        #if os(iOS)
        lock.lock()
        let alreadyObserving = interruptionObserver != nil
        lock.unlock()
        guard !alreadyObserving else { return }

        let observer = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            guard let self,
                  let userInfo = notification.userInfo,
                  let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeValue) else {
                return
            }
            if type == .ended {
                self.handleAudioInterruptionEnded()
            }
        }

        lock.lock()
        if interruptionObserver == nil {
            interruptionObserver = observer
        } else {
            NotificationCenter.default.removeObserver(observer)
        }
        lock.unlock()
        #endif
    }

    private func stopObservingAudioInterruptions() {
        #if os(iOS)
        lock.lock()
        let observer = interruptionObserver
        interruptionObserver = nil
        lock.unlock()
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
        #endif
    }

    private func handleAudioInterruptionEnded() {
        #if os(iOS)
        guard currentEngine() != nil, currentListener() != nil else { return }
        configureAudioSessionForVoiceAndMedia()
        #endif
    }

    // MARK: - AliRtcEngineDelegate

    public func onRemoteUserOffLineNotify(_ uid: String, offlineReason reason: AliRtcUserOfflineReason) {
        guard !uid.isEmpty else { return }
        currentListener()?.onRemoteUserOffline(uid: uid)
    }

    public func onDataChannelMessage(_ uid: String, controlMsg: AliRtcDataChannelMsg) {
        guard !uid.isEmpty, controlMsg.type == .custom else { return }
        let payload = controlMsg.data
        guard !payload.isEmpty else { return }
        currentListener()?.onDataChannelMessage(uid: uid, data: payload)
    }

    public func onAudioVolumeCallback(_ array: [AliRtcUserVolumeInfo]?, totalVolume: Int32) {
        var localSpeaking = false
        var remoteSpeaking: Set<String> = []
        if let speakers = array {
            for item in speakers {
                let active = item.speech_state || item.volume > 20
                guard active else { continue }
                switch item.uid {
                case "0":
                    localSpeaking = true
                case "1", "":
                    break
                default:
                    remoteSpeaking.insert(item.uid)
                }
            }
        }
        currentListener()?.onSpeakingUsersChanged(
            speakingUids: remoteSpeaking,
            localSpeaking: localSpeaking
        )
    }

    public func onConnectionStatusChange(
        _ status: AliRtcConnectionStatus,
        reason: AliRtcConnectionStatusChangeReason
    ) {
        if status == .failed {
            currentListener()?.onConnectionLost(reason: "语音连接已断开")
        }
    }

    public func onBye(_ code: Int32) {
        currentListener()?.onConnectionLost(reason: "语音连接已断开")
    }

    #if os(macOS)
    public func listAudioInputDevices() -> [AudioDeviceOption] {
        guard let list = currentEngine()?.getAudioCaptures() else { return [] }
        return list.compactMap { info in
            guard let id = info.deviceID, !id.isEmpty else { return nil }
            let name = info.deviceName?.isEmpty == false ? info.deviceName! : id
            return AudioDeviceOption(id: id, name: name)
        }
    }

    public func listAudioOutputDevices() -> [AudioDeviceOption] {
        guard let list = currentEngine()?.getAudioRenderers() else { return [] }
        return list.compactMap { info in
            guard let id = info.deviceID, !id.isEmpty else { return nil }
            let name = info.deviceName?.isEmpty == false ? info.deviceName! : id
            return AudioDeviceOption(id: id, name: name)
        }
    }

    public func currentAudioInputDeviceId() -> String? {
        currentEngine()?.getCurrentAudioCaptureID()
    }

    public func currentAudioOutputDeviceId() -> String? {
        currentEngine()?.getCurrentAudioRendererID()
    }

    public func selectAudioInputDevice(id: String) {
        currentEngine()?.setCurrentAudioCaptureWithID(id)
    }

    public func selectAudioOutputDevice(id: String) {
        currentEngine()?.setCurrentAudioRendererWithID(id)
    }
    #endif
}
#else
public final class AliRtcVoiceEngine: RtcVoiceEngine, @unchecked Sendable {
    public init() {}

    public func joinRoom(
        base64Token: String,
        displayName: String,
        initialMicEnabled: Bool,
        initialVoiceVolume: Int,
        listener: any RtcVoiceListener
    ) {
        listener.onJoinResult(success: true, errorMessage: nil)
    }

    public func leaveRoom() {}
    public func setMicMuted(_ muted: Bool) {}
    public func setDeafened(_ deafened: Bool) {}
    public func setPlayoutVolume(_ volume: Int) {}
    public func sendDataChannelMessage(_ data: Data) -> Bool { true }
    public func releaseEngine() {}
}
#endif
