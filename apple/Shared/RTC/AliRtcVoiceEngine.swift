import AVFoundation
import Dispatch
import Foundation

/// 阿里云 ARTC 原生语音引擎封装（iOS & macOS 通用）：
/// - 所有原生 AliRtcEngine / AVAudioSession / 音频中断观察者操作严格串行在专用后台队列 `com.gua.rtc.serial`，
///   绝不阻塞 MainActor，并彻底消除 sendDataChannelMessage 与 leaveRoom/destroy 的并发 UAF 风险
/// - App 生命周期内复用全局 AliRtcEngine 单例：退房与重连仅执行 leaveChannel + 停用音频会话；
///   仅应用终止（releaseEngine / releaseEngineSync）时才调用 AliRtcEngine.destroy()
/// - iOS：配置 AVAudioSession (.playAndRecord + .defaultToSpeaker + .allowBluetoothA2DP + .mixWithOthers)，
///   蓝牙耳机保持 A2DP 立体声高音质输出，机身麦采集并开启软件 3A，同时与 RTS/内嵌视频无缝混音
/// - 闭麦始终调用 muteLocalMic(true, mode: .allAudioMode) 推静音帧，确保 DataChannel 不断链
#if GUA_ENABLE_ALIYUN_SDK
public final class AliRtcVoiceEngine: NSObject, RtcVoiceEngine, AliRtcEngineDelegate, @unchecked Sendable {
    private let serialQueue = DispatchQueue(label: "com.gua.rtc.serial", qos: .userInitiated)
    private let listenerLock = NSLock()
    private weak var activeListener: (any RtcVoiceListener)?

    // 以下状态仅在 serialQueue 内读写
    private var engine: AliRtcEngine?
    private var isInRoom: Bool = false
    private var joinGeneration: UInt64 = 0
    private var savedVoiceVolume: Int = 100
    private var isDeafened: Bool = false
    private var isolatedAllowedUids: Set<String>?
    private var isolatedMutedUids: Set<String> = []
    private var knownRemoteUids: Set<String> = []
    #if os(iOS)
    private var interruptionObserver: NSObjectProtocol?
    #endif

    public override init() {
        super.init()
    }

    deinit {
        #if os(iOS)
        if let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
            interruptionObserver = nil
        }
        #endif
    }

    public func joinRoom(
        base64Token: String,
        displayName: String,
        initialMicEnabled: Bool,
        initialVoiceVolume: Int,
        initialDeafened: Bool,
        listener: any RtcVoiceListener
    ) async {
        guard !Task.isCancelled else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            serialQueue.async { [weak self] in
                defer { continuation.resume() }
                guard let self else { return }
                self.joinRoomOnQueue(
                    base64Token: base64Token,
                    displayName: displayName,
                    initialMicEnabled: initialMicEnabled,
                    initialVoiceVolume: initialVoiceVolume,
                    initialDeafened: initialDeafened,
                    listener: listener
                )
            }
        }
    }

    public func leaveRoom() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            serialQueue.async { [weak self] in
                defer { continuation.resume() }
                guard let self else { return }
                self.leaveRoomOnQueue()
            }
        }
    }

    public func setMicMuted(_ muted: Bool) {
        serialQueue.async { [weak self] in
            guard let self, self.isInRoom else { return }
            self.engine?.muteLocalMic(muted, mode: .allAudioMode)
        }
    }

    public func setDeafened(_ deafened: Bool) {
        serialQueue.async { [weak self] in
            guard let self else { return }
            self.isDeafened = deafened
            let vol = deafened ? 0 : self.savedVoiceVolume
            if self.isInRoom {
                self.engine?.setPlayoutVolume(vol)
            }
        }
    }

    public func setPlayoutVolume(_ volume: Int) {
        serialQueue.async { [weak self] in
            guard let self else { return }
            self.savedVoiceVolume = min(max(volume, 0), 200)
            let effective = self.isDeafened ? 0 : self.savedVoiceVolume
            if self.isInRoom {
                self.engine?.setPlayoutVolume(effective)
            }
        }
    }

    public func setVoiceIsolation(allowedUids: Set<String>?, mutedUids: Set<String>) {
        serialQueue.async { [weak self] in
            guard let self else { return }
            self.isolatedAllowedUids = allowedUids
            self.isolatedMutedUids = mutedUids
            if let allowedUids {
                self.knownRemoteUids.formUnion(allowedUids)
            }
            self.knownRemoteUids.formUnion(mutedUids)
            guard self.isInRoom, let rtc = self.engine else { return }
            for uid in self.knownRemoteUids {
                let shouldMute = self.shouldMuteRemoteUidOnQueue(uid)
                rtc.muteRemoteAudioPlaying(uid, mute: shouldMute)
            }
        }
    }

    @discardableResult
    public func sendDataChannelMessage(_ data: Data) -> Bool {
        serialQueue.sync {
            guard isInRoom, let rtc = engine else { return false }
            let msg = AliRtcDataChannelMsg()
            msg.type = .custom
            msg.data = data
            return rtc.sendDataChannelMessage(msg) == 0
        }
    }

    public func releaseEngine() {
        serialQueue.async { [weak self] in
            self?.releaseEngineOnQueue()
        }
    }

    public func releaseEngineSync() {
        serialQueue.sync {
            releaseEngineOnQueue()
        }
    }

    // MARK: - Serialized queue operations

    private func shouldMuteRemoteUidOnQueue(_ uid: String) -> Bool {
        if let allowed = isolatedAllowedUids {
            return !allowed.contains(uid)
        }
        return isolatedMutedUids.contains(uid)
    }

    private func joinRoomOnQueue(
        base64Token: String,
        displayName: String,
        initialMicEnabled: Bool,
        initialVoiceVolume: Int,
        initialDeafened: Bool,
        listener: any RtcVoiceListener
    ) {
        // 若此前未正常退房，先在串行队列内安全离开旧频道
        if isInRoom, let existing = engine {
            existing.leaveChannel()
        }

        joinGeneration &+= 1
        let expectedGen = joinGeneration
        isInRoom = true
        savedVoiceVolume = min(max(initialVoiceVolume, 0), 200)
        isDeafened = initialDeafened
        isolatedAllowedUids = nil
        isolatedMutedUids.removeAll()
        knownRemoteUids.removeAll()
        let effectiveVolume = isDeafened ? 0 : savedVoiceVolume
        setListener(listener)

        configureAudioSessionForVoiceAndMediaOnQueue()
        startObservingAudioInterruptionsOnQueue(expectedGen: expectedGen)

        let rtc = ensureEngineOnQueue()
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
        rtc.setPlayoutVolume(effectiveVolume)

        let ret = rtc.joinChannel(base64Token, channelId: nil, userId: nil, name: displayName) { [weak self, weak listener] errCode, _, _, _ in
            guard let self else { return }
            let capturedListener = listener
            self.serialQueue.async {
                guard self.joinGeneration == expectedGen else { return }
                if errCode != 0 {
                    self.isInRoom = false
                    self.setListener(nil)
                    self.stopObservingAudioInterruptionsOnQueue()
                    self.deactivateAudioSessionOnQueue()
                    capturedListener?.onJoinResult(success: false, errorMessage: "进入语音房间失败，请稍后重试")
                } else {
                    capturedListener?.onJoinResult(success: true, errorMessage: nil)
                }
            }
        }

        if ret != 0 {
            joinGeneration &+= 1
            isInRoom = false
            setListener(nil)
            stopObservingAudioInterruptionsOnQueue()
            deactivateAudioSessionOnQueue()
            listener.onJoinResult(success: false, errorMessage: "进入语音房间失败，请稍后重试")
        }
    }

    private func leaveRoomOnQueue() {
        joinGeneration &+= 1
        let wasInRoom = isInRoom
        isInRoom = false
        isolatedAllowedUids = nil
        isolatedMutedUids.removeAll()
        knownRemoteUids.removeAll()
        setListener(nil)
        stopObservingAudioInterruptionsOnQueue()
        if wasInRoom, let rtc = engine {
            rtc.leaveChannel()
        }
        deactivateAudioSessionOnQueue()
    }

    private func releaseEngineOnQueue() {
        joinGeneration &+= 1
        isInRoom = false
        isolatedAllowedUids = nil
        isolatedMutedUids.removeAll()
        knownRemoteUids.removeAll()
        setListener(nil)
        stopObservingAudioInterruptionsOnQueue()
        if let rtc = engine {
            rtc.leaveChannel()
            engine = nil
            AliRtcEngine.destroy()
        }
        deactivateAudioSessionOnQueue()
    }

    private func ensureEngineOnQueue() -> AliRtcEngine {
        if let existing = engine {
            return existing
        }
        let created = AliRtcEngine.sharedInstance(self, extras: nil)
        engine = created
        return created
    }

    private func setListener(_ listener: (any RtcVoiceListener)?) {
        listenerLock.lock()
        activeListener = listener
        listenerLock.unlock()
    }

    private func currentListener() -> (any RtcVoiceListener)? {
        listenerLock.lock()
        defer { listenerLock.unlock() }
        return activeListener
    }

    private func configureAudioSessionForVoiceAndMediaOnQueue() {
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

    private func deactivateAudioSessionOnQueue() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    private func startObservingAudioInterruptionsOnQueue(expectedGen: UInt64) {
        #if os(iOS)
        stopObservingAudioInterruptionsOnQueue()

        let observer = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            guard let self,
                  let userInfo = notification.userInfo,
                  let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeValue),
                  type == .ended else {
                return
            }
            self.serialQueue.async {
                guard self.isInRoom,
                      self.joinGeneration == expectedGen,
                      self.engine != nil else { return }
                self.configureAudioSessionForVoiceAndMediaOnQueue()
            }
        }
        interruptionObserver = observer
        #endif
    }

    private func stopObservingAudioInterruptionsOnQueue() {
        #if os(iOS)
        if let observer = interruptionObserver {
            interruptionObserver = nil
            NotificationCenter.default.removeObserver(observer)
        }
        #endif
    }

    // MARK: - AliRtcEngineDelegate

    public func onRemoteUserOnLineNotify(_ uid: String, elapsed: Int32) {
        guard !uid.isEmpty else { return }
        serialQueue.async { [weak self] in
            guard let self, self.isInRoom else { return }
            self.knownRemoteUids.insert(uid)
            if self.shouldMuteRemoteUidOnQueue(uid) {
                self.engine?.muteRemoteAudioPlaying(uid, mute: true)
            }
        }
    }

    public func onRemoteUserOffLineNotify(_ uid: String, offlineReason reason: AliRtcUserOfflineReason) {
        guard !uid.isEmpty else { return }
        serialQueue.async { [weak self] in
            self?.knownRemoteUids.remove(uid)
        }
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
    public func listAudioInputDevices() async -> [AudioDeviceOption] {
        await withCheckedContinuation { continuation in
            serialQueue.async { [weak self] in
                guard let self, let list = self.engine?.getAudioCaptures() else {
                    continuation.resume(returning: [])
                    return
                }
                let options = list.compactMap { info -> AudioDeviceOption? in
                    guard let id = info.deviceID, !id.isEmpty else { return nil }
                    let name = info.deviceName?.isEmpty == false ? info.deviceName! : id
                    return AudioDeviceOption(id: id, name: name)
                }
                continuation.resume(returning: options)
            }
        }
    }

    public func listAudioOutputDevices() async -> [AudioDeviceOption] {
        await withCheckedContinuation { continuation in
            serialQueue.async { [weak self] in
                guard let self, let list = self.engine?.getAudioRenderers() else {
                    continuation.resume(returning: [])
                    return
                }
                let options = list.compactMap { info -> AudioDeviceOption? in
                    guard let id = info.deviceID, !id.isEmpty else { return nil }
                    let name = info.deviceName?.isEmpty == false ? info.deviceName! : id
                    return AudioDeviceOption(id: id, name: name)
                }
                continuation.resume(returning: options)
            }
        }
    }

    public func currentAudioInputDeviceId() async -> String? {
        await withCheckedContinuation { continuation in
            serialQueue.async { [weak self] in
                continuation.resume(returning: self?.engine?.getCurrentAudioCaptureID())
            }
        }
    }

    public func currentAudioOutputDeviceId() async -> String? {
        await withCheckedContinuation { continuation in
            serialQueue.async { [weak self] in
                continuation.resume(returning: self?.engine?.getCurrentAudioRendererID())
            }
        }
    }

    public func selectAudioInputDevice(id: String) {
        serialQueue.async { [weak self] in
            self?.engine?.setCurrentAudioCaptureWithID(id)
        }
    }

    public func selectAudioOutputDevice(id: String) {
        serialQueue.async { [weak self] in
            self?.engine?.setCurrentAudioRendererWithID(id)
        }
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
#endif
