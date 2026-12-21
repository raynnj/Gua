import AVFoundation
import CryptoKit
import Foundation
import GuaCore
import ImageIO
import Observation

#if os(iOS)
import UIKit
#endif

public struct BroadcastCredentials: Sendable, Equatable {
    public let ertmp: ErtmpPushTarget
    public let whipUrl: String

    public init(ertmp: ErtmpPushTarget, whipUrl: String) {
        self.ertmp = ertmp
        self.whipUrl = whipUrl
    }
}

public enum VoiceConnectionState: Sendable, Equatable {
    case connecting
    case reconnecting(Int)
    case connected
    case failed
}

@MainActor
@Observable
public final class RoomViewModel {
    private static let maxVoiceRetries = 3

    // MARK: - Published UI state
    public var profile: UserProfile
    public var currentRoomCode: String?
    public var voiceConnectionState: VoiceConnectionState = .connecting
    public var micEnabled: Bool = true
    public var deafened: Bool = false
    public var localSpeaking: Bool = false
    public var isBroadcastingLive: Bool = false
    public var watchingStream: String?
    public var watchingHostName: String = ""
    public var liveMuted: Bool = false
    public var isLandscapeFullscreen: Bool = false
    public var danmakuEnabled: Bool = true
    public var members: [VoiceMemberUi] = []
    public var messages: [ChatItem] = []
    public var danmakuQueue: [ChatItem] = []
    public var uploadingFile: Bool = false
    public var uploadProgress: UploadProgress?
    public var toastMessage: String?
    public var audioInputDevices: [AudioDeviceOption] = []
    public var audioOutputDevices: [AudioDeviceOption] = []
    public var selectedAudioInputId: String?
    public var selectedAudioOutputId: String?

    // MARK: - Internal dependencies & non-UI state
    @ObservationIgnored private let config: CloudConfig
    @ObservationIgnored private let prefs: UserPrefsStore
    @ObservationIgnored private let messageStore: MessageStore
    @ObservationIgnored private let ossUploader: OssUploader
    @ObservationIgnored private let codec = JsonPacketCodec()

    @ObservationIgnored private var rtcEngine: (any RtcVoiceEngine)?
    @ObservationIgnored private var livePlayer: (any LiveStreamPlayer)?
    @ObservationIgnored private var sender: DataChannelSender?
    @ObservationIgnored private var syncEngine: RoomSyncEngine?
    @ObservationIgnored private var rtcListenerBridge: RtcListenerBridge?

    @ObservationIgnored private var peersSnapshot: [String: PeerState] = [:]
    @ObservationIgnored private var uploadTask: Task<Void, Never>?
    @ObservationIgnored private var voiceRetryTask: Task<Void, Never>?
    @ObservationIgnored private var nicknameSaveTask: Task<Void, Never>?
    @ObservationIgnored private var liveVolumeSaveTask: Task<Void, Never>?
    @ObservationIgnored private var voiceVolumeSaveTask: Task<Void, Never>?
    @ObservationIgnored private var joinedAtMs: Int64 = 0
    @ObservationIgnored private var initialSyncBaselineTs: Int64?
    @ObservationIgnored private weak var currentLiveView: PlatformView?
    @ObservationIgnored private var roomSessionSeq: Int = 0

    public init(
        config: CloudConfig = CloudConfigLoader.load(),
        prefs: UserPrefsStore = UserPrefsStore(),
        messageStore: MessageStore = MessageStore()
    ) {
        self.config = config
        self.prefs = prefs
        self.messageStore = messageStore
        self.ossUploader = OssUploader(
            config: config,
            checkpointStore: UserDefaultsCheckpointStore()
        )
        let loaded = prefs.loadProfile()
        self.profile = loaded
        self.liveMuted = loaded.liveVolume <= 0
    }

    public func updateNickname(_ name: String) {
        let clean = String(name.prefix(16))
        profile.nickname = clean
        scheduleNicknameSave(clean)
        refreshMembersUi()
    }

    public func updateAvatarId(_ avatarId: Int) {
        let clamped = min(max(avatarId, 0), AvatarSpec.maxAvatarId)
        profile.avatarId = clamped
        prefs.updateAvatarId(clamped)
        refreshMembersUi()
    }

    public func updateJoinMicEnabled(_ enabled: Bool) {
        profile.joinMicEnabled = enabled
        prefs.updateJoinMicEnabled(enabled)
    }

    public func consumeToast() {
        toastMessage = nil
    }

    public func buildFreshBroadcastCredentials() -> BroadcastCredentials? {
        guard config.isLiveConfigured, !profile.uid.isEmpty else { return nil }
        let expireAt = Int64(Date().timeIntervalSince1970) + 3600
        let ertmp = AliyunSigner.buildErtmpPushTarget(
            pushDomain: config.livePushDomain,
            appName: config.liveAppName,
            streamName: profile.uid,
            authKey: config.liveAuthKey,
            expireAtSeconds: expireAt
        )
        let whipUrl = AliyunSigner.buildWhipPushUrl(
            pushDomain: config.livePushDomain,
            appName: config.liveAppName,
            streamName: profile.uid,
            authKey: config.liveAuthKey,
            expireAtSeconds: expireAt
        )
        return BroadcastCredentials(ertmp: ertmp, whipUrl: whipUrl)
    }

    public func enterRoom(_ roomCode: String) {
        let cleanRoom = String(
            roomCode
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
                .prefix(32)
        )
        guard !cleanRoom.isEmpty else { return }

        // 进房前兜底规范化并落盘昵称（空白回退「好友」）
        nicknameSaveTask?.cancel()
        nicknameSaveTask = nil
        let trimmedNick = String(profile.nickname.trimmingCharacters(in: .whitespacesAndNewlines).prefix(16))
        let normalizedNick = trimmedNick.isEmpty ? "好友" : trimmedNick
        if profile.nickname != normalizedNick {
            profile.nickname = normalizedNick
        }
        prefs.updateNickname(normalizedNick)

        if currentRoomCode != nil || rtcEngine != nil || syncEngine != nil {
            leaveRoom()
        }
        roomSessionSeq += 1
        let sessionSeq = roomSessionSeq

        currentRoomCode = cleanRoom
        voiceConnectionState = .connecting
        deafened = false
        localSpeaking = false
        isBroadcastingLive = false
        watchingStream = nil
        watchingHostName = ""
        liveMuted = profile.liveVolume <= 0
        isLandscapeFullscreen = false
        danmakuQueue = []
        peersSnapshot = [:]
        messages = []
        initialSyncBaselineTs = nil

        Task { @MainActor in
            let micGranted = await PlatformUtils.requestMicrophonePermission()
            guard roomSessionSeq == sessionSeq, currentRoomCode == cleanRoom else { return }
            if !micGranted && profile.joinMicEnabled {
                toastMessage = "未获得麦克风权限，已自动静音进房"
            }

            let uid = prefs.ensureUid()
            profile.uid = uid
            let initialMic = profile.joinMicEnabled && micGranted
            micEnabled = initialMic
            joinedAtMs = Int64(Date().timeIntervalSince1970 * 1000)

            // 进房时一次性加载本地历史并快照基线时间戳（早于任何实时 chat 到达）
            let initialHistory = await messageStore.fetchAll(roomCode: cleanRoom)
            guard roomSessionSeq == sessionSeq, currentRoomCode == cleanRoom else { return }
            messages = Self.mergeMessagesInOrder(existing: messages, incoming: initialHistory)
            initialSyncBaselineTs = initialHistory.last?.ts

            refreshMembersUi()
            await connectVoiceSession(roomCode: cleanRoom, sessionSeq: sessionSeq, attempt: 0)
        }
    }

    public func reconnectVoice() {
        guard let roomCode = currentRoomCode else { return }
        voiceRetryTask?.cancel()
        voiceRetryTask = nil
        let sessionSeq = roomSessionSeq
        initialSyncBaselineTs = messages.last?.ts
        joinedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        Task { @MainActor [weak self] in
            guard let self, self.roomSessionSeq == sessionSeq, self.currentRoomCode == roomCode else { return }
            await self.connectVoiceSession(roomCode: roomCode, sessionSeq: sessionSeq, attempt: 0)
        }
    }

    public func leaveRoom() {
        roomSessionSeq += 1
        flushPendingPrefSaves()
        stopWatchingLive()
        OrientationManager.shared.setLandscape(false)

        teardownVoiceSessionOnly(refreshUi: false)

        livePlayer?.releasePlayer()
        livePlayer = nil

        uploadTask?.cancel()
        uploadTask = nil

        currentRoomCode = nil
        voiceConnectionState = .connecting
        isBroadcastingLive = false
        watchingStream = nil
        watchingHostName = ""
        isLandscapeFullscreen = false
        uploadingFile = false
        uploadProgress = nil
        initialSyncBaselineTs = nil
        peersSnapshot = [:]
        members = []
        messages = []
        danmakuQueue = []
    }

    public func toggleMic() {
        micEnabled.toggle()
        rtcEngine?.setMicMuted(!micEnabled)
        refreshMembersUi()
    }

    public func toggleDeafen() {
        deafened.toggle()
        rtcEngine?.setDeafened(deafened)
    }

    public func refreshAudioDevices() {
        guard let rtc = rtcEngine else { return }
        audioInputDevices = rtc.listAudioInputDevices()
        audioOutputDevices = rtc.listAudioOutputDevices()
        selectedAudioInputId = rtc.currentAudioInputDeviceId()
        selectedAudioOutputId = rtc.currentAudioOutputDeviceId()
    }

    public func selectAudioInput(id: String) {
        rtcEngine?.selectAudioInputDevice(id: id)
        selectedAudioInputId = id
    }

    public func selectAudioOutput(id: String) {
        rtcEngine?.selectAudioOutputDevice(id: id)
        selectedAudioOutputId = id
    }

    public func toggleMyLiveBroadcast() {
        isBroadcastingLive.toggle()
        reconcileWatchingHost()
        refreshMembersUi()
    }

    public func watchStreamer(_ member: VoiceMemberUi) {
        guard let stream = member.liveStream else { return }
        watchingStream = stream
        watchingHostName = member.name
        startLivePlayback(streamName: stream)
    }

    public func stopWatchingLive() {
        livePlayer?.stop()
        watchingStream = nil
        watchingHostName = ""
        danmakuQueue = []
        if isLandscapeFullscreen {
            isLandscapeFullscreen = false
            OrientationManager.shared.setLandscape(false)
        }
    }

    public func attachLiveView(_ view: PlatformView?) {
        currentLiveView = view
        livePlayer?.attachView(view)
    }

    public func detachLiveView(_ view: PlatformView) {
        if currentLiveView === view {
            currentLiveView = nil
            livePlayer?.attachView(nil)
        }
    }

    public func setLandscapeFullscreen(_ fullscreen: Bool) {
        isLandscapeFullscreen = fullscreen
        if !fullscreen {
            danmakuQueue = []
        }
        OrientationManager.shared.setLandscape(fullscreen)
    }

    public func toggleDanmaku() {
        danmakuEnabled.toggle()
        if !danmakuEnabled {
            danmakuQueue = []
        }
    }

    public func setLiveVolume(_ volume: Float) {
        let clamped = min(max(volume, 0), 1)
        profile.liveVolume = clamped
        liveMuted = clamped <= 0
        livePlayer?.setVolume(clamped)
        livePlayer?.setMuted(liveMuted)
        scheduleLiveVolumeSave(clamped)
    }

    public func toggleLiveMute() {
        if liveMuted {
            let restored: Float = profile.liveVolume > 0 ? profile.liveVolume : 0.05
            profile.liveVolume = restored
            liveMuted = false
            livePlayer?.setVolume(restored)
            livePlayer?.setMuted(false)
            scheduleLiveVolumeSave(restored)
        } else {
            liveMuted = true
            livePlayer?.setMuted(true)
        }
    }

    public func setVoiceVolume(_ volume: Int) {
        let clamped = min(max(volume, 0), 200)
        profile.voiceVolume = clamped
        rtcEngine?.setPlayoutVolume(clamped)
        scheduleVoiceVolumeSave(clamped)
    }

    @discardableResult
    public func sendTextMessage(_ rawText: String) -> Bool {
        guard let roomCode = currentRoomCode else { return false }
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard MessageValidator.isTextWithinLimit(trimmed) else {
            toastMessage = "消息过长，请精简后再发送"
            return false
        }

        let now = Int64(Date().timeIntervalSince1970 * 1000)
        guard let bodyObj = try? ProtocolJSON.toJSONObject(TextBody(text: trimmed)) else {
            return false
        }
        let item = ChatItem(
            id: UUID().uuidString.lowercased(),
            uid: profile.uid,
            ts: now,
            name: profile.nickname,
            avatar: profile.avatarId,
            type: ChatTypes.text,
            body: bodyObj
        )
        guard let chatDataObj = try? ProtocolJSON.toJSONObject(item.toChatData()) else {
            return false
        }
        let packet = DcPacket(
            v: 1,
            k: PacketKinds.chat,
            uid: profile.uid,
            ts: now,
            d: chatDataObj
        )
        guard let encoded = try? codec.encode(packet),
              encoded.count <= MessageValidator.maxPacketBytes else {
            toastMessage = "消息过长，请精简后再发送"
            return false
        }

        let sessionSeq = roomSessionSeq
        let currentSender = sender
        Task { @MainActor in
            let queued = await currentSender?.enqueue(packet, priority: .high) ?? false
            guard queued else {
                if self.roomSessionSeq == sessionSeq {
                    self.toastMessage = "当前语音未连接，暂无法发送"
                }
                return
            }
            guard self.roomSessionSeq == sessionSeq, self.currentRoomCode == roomCode else { return }
            if self.appendMessagesInMemory([item]) {
                self.pushDanmakuIfEligible(item)
            }
            Task(priority: .utility) { [messageStore] in
                _ = await messageStore.insert(roomCode: roomCode, item: item)
            }
        }
        return true
    }

    public func resolveMediaUrl(_ rawUrl: String) -> String {
        ossUploader.resolveSignedGetUrl(rawUrl)
    }

    public func cancelUpload() {
        uploadTask?.cancel()
    }

    public func sendLocalFile(
        fileUrl: URL,
        fileName: String,
        mimeType: String?,
        deleteAfterUpload: Bool = false
    ) {
        guard let roomCode = currentRoomCode else { return }
        guard config.isOssConfigured else {
            toastMessage = "暂未启用图片与文件上传"
            return
        }
        guard uploadTask == nil else {
            toastMessage = "当前有文件正在上传，请稍候或先取消"
            return
        }

        let sessionSeq = roomSessionSeq
        uploadingFile = true
        uploadTask = Task {
            defer {
                if deleteAfterUpload {
                    Task.detached(priority: .utility) {
                        try? FileManager.default.removeItem(at: fileUrl)
                    }
                }
                if self.roomSessionSeq == sessionSeq {
                    self.uploadingFile = false
                    self.uploadProgress = nil
                    self.uploadTask = nil
                }
            }
            do {
                let resolvedMime = OssUploader.inferMimeType(rawMime: mimeType, fileName: fileName)
                let kind = OssUploader.resolveFileKind(
                    mime: resolvedMime,
                    ext: OssUploader.sanitizeFileExtension(fileName)
                )
                let meta = await Self.extractLocalMediaMeta(fileUrl: fileUrl, kind: kind)
                let fingerprint = await Self.computeStableFingerprint(fileUrl: fileUrl, fileName: fileName)
                let fileBody = try await ossUploader.uploadFile(
                    fileUrl: fileUrl,
                    fileName: fileName,
                    mimeType: resolvedMime,
                    fingerprintToken: fingerprint,
                    width: meta.width,
                    height: meta.height,
                    durationMs: meta.durationMs,
                    onProgress: { [weak self] progress in
                        Task { @MainActor in
                            guard let self, self.roomSessionSeq == sessionSeq else { return }
                            self.uploadProgress = progress
                        }
                    }
                )
                guard roomSessionSeq == sessionSeq, currentRoomCode == roomCode else { return }
                await broadcastFileMessage(roomCode: roomCode, fileBody: fileBody, sessionSeq: sessionSeq)
            } catch let uploadErr as OssUploadError {
                if roomSessionSeq == sessionSeq {
                    switch uploadErr {
                    case .notConfigured, .unreadableFile:
                        toastMessage = uploadErr.errorDescription ?? "上传失败，请检查网络后重试"
                    default:
                        toastMessage = "上传失败，请检查网络后重试"
                    }
                }
            } catch {
                if roomSessionSeq == sessionSeq {
                    if OssUploader.isCancellationError(error) {
                        toastMessage = "已取消上传"
                    } else {
                        toastMessage = "上传失败，请检查网络后重试"
                    }
                }
            }
        }
    }

    // MARK: - Voice session lifecycle helpers

    private func connectVoiceSession(roomCode: String, sessionSeq: Int, attempt: Int) async {
        teardownVoiceSessionOnly(refreshUi: false)
        guard roomSessionSeq == sessionSeq, currentRoomCode == roomCode else { return }

        voiceConnectionState = attempt == 0 ? .connecting : .reconnecting(attempt)

        let uid = profile.uid.isEmpty ? prefs.ensureUid() : profile.uid
        profile.uid = uid

        let engine: any RtcVoiceEngine = config.isArtcConfigured
            ? AliRtcVoiceEngine()
            : NoOpRtcVoiceEngine()

        let dcSender = DataChannelSender(codec: codec) { [weak engine] data in
            _ = engine?.sendDataChannelMessage(data)
        }
        await dcSender.start()

        // 异步 start() 后复检会话号，防止退房/切房后悬挂旧引擎
        guard roomSessionSeq == sessionSeq, currentRoomCode == roomCode else {
            await dcSender.stop()
            engine.releaseEngine()
            return
        }

        rtcEngine = engine
        sender = dcSender

        let sync = RoomSyncEngine(
            myUid: uid,
            sender: dcSender,
            codec: codec,
            selfPresenceProvider: { [weak self] in
                await MainActor.run {
                    guard let self else {
                        return PresenceData(name: "好友", avatar: 0, joinedAt: 0, liveStream: nil)
                    }
                    return PresenceData(
                        name: self.profile.nickname,
                        avatar: self.profile.avatarId,
                        joinedAt: self.joinedAtMs,
                        liveStream: self.isBroadcastingLive ? uid : nil
                    )
                }
            },
            queryLocalHistory: { [messageStore] sinceTs, limit in
                await messageStore.queryRecent(roomCode: roomCode, sinceTs: sinceTs, limit: limit)
            },
            getLatestLocalTs: { [messageStore] in
                await messageStore.latestTimestamp(roomCode: roomCode)
            },
            onChatMessageReceived: { [weak self, messageStore] item in
                Task(priority: .utility) {
                    _ = await messageStore.insert(roomCode: roomCode, item: item)
                }
                await MainActor.run {
                    guard let self, self.roomSessionSeq == sessionSeq, self.currentRoomCode == roomCode else { return }
                    if self.appendMessagesInMemory([item]) {
                        self.pushDanmakuIfEligible(item)
                    }
                }
            },
            onSyncedMessagesReceived: { [weak self, messageStore] items in
                Task(priority: .utility) {
                    _ = await messageStore.insertAll(roomCode: roomCode, items: items)
                }
                await MainActor.run {
                    guard let self, self.roomSessionSeq == sessionSeq, self.currentRoomCode == roomCode else { return }
                    _ = self.appendMessagesInMemory(items)
                }
            },
            onPeersChanged: { [weak self] updatedPeers in
                await MainActor.run {
                    guard let self, self.roomSessionSeq == sessionSeq, self.currentRoomCode == roomCode else { return }
                    self.peersSnapshot = updatedPeers
                    self.reconcileWatchingHost()
                    self.refreshMembersUi()
                }
            }
        )
        syncEngine = sync

        let base64Token: String = config.isArtcConfigured
            ? AliyunSigner.createArtcBase64Token(
                appId: config.artcAppId,
                appKey: config.artcAppKey,
                channelId: roomCode,
                userId: uid
            )
            : ""

        let bridge = RtcListenerBridge(
            onJoin: { [weak self, weak engine] success, _ in
                Task { @MainActor in
                    guard let self,
                          let engine,
                          self.roomSessionSeq == sessionSeq,
                          self.currentRoomCode == roomCode,
                          (self.rtcEngine as AnyObject?) === (engine as AnyObject) else { return }
                    if success {
                        self.voiceConnectionState = .connected
                        let baseline = self.initialSyncBaselineTs
                        await sync.start(initialBaselineTs: baseline)
                    } else {
                        self.handleVoiceJoinFailure(
                            roomCode: roomCode,
                            sessionSeq: sessionSeq,
                            failedAttempt: attempt
                        )
                    }
                }
            },
            onData: { [weak self, weak engine] _, data in
                Task {
                    let valid = await MainActor.run {
                        guard let self, let engine else { return false }
                        return self.roomSessionSeq == sessionSeq
                            && (self.rtcEngine as AnyObject?) === (engine as AnyObject)
                    }
                    guard valid else { return }
                    await sync.handleIncomingData(data)
                }
            },
            onOffline: { [weak self, weak engine] remoteUid in
                Task {
                    let valid = await MainActor.run {
                        guard let self, let engine else { return false }
                        return self.roomSessionSeq == sessionSeq
                            && (self.rtcEngine as AnyObject?) === (engine as AnyObject)
                    }
                    guard valid else { return }
                    await sync.onRemoteUserOffline(remoteUid)
                }
            },
            onSpeaking: { [weak self, weak engine] speakingUids, localSpeak in
                Task {
                    let valid = await MainActor.run {
                        guard let self, let engine else { return false }
                        return self.roomSessionSeq == sessionSeq
                            && (self.rtcEngine as AnyObject?) === (engine as AnyObject)
                    }
                    guard valid else { return }
                    await sync.updateSpeakingStates(speakingUids)
                    await MainActor.run {
                        guard let self,
                              let engine,
                              self.roomSessionSeq == sessionSeq,
                              (self.rtcEngine as AnyObject?) === (engine as AnyObject) else { return }
                        self.localSpeaking = localSpeak
                        self.refreshMembersUi()
                    }
                }
            },
            onLost: { [weak self, weak engine] _ in
                Task { @MainActor in
                    guard let self,
                          let engine,
                          self.roomSessionSeq == sessionSeq,
                          self.currentRoomCode == roomCode,
                          (self.rtcEngine as AnyObject?) === (engine as AnyObject) else { return }
                    self.handleVoicePermanentDisconnect()
                }
            }
        )
        rtcListenerBridge = bridge

        engine.joinRoom(
            base64Token: base64Token,
            displayName: profile.nickname,
            initialMicEnabled: micEnabled,
            initialVoiceVolume: profile.voiceVolume,
            listener: bridge
        )
        if deafened {
            engine.setDeafened(true)
        }
        refreshMembersUi()
    }

    private func handleVoiceJoinFailure(roomCode: String, sessionSeq: Int, failedAttempt: Int) {
        teardownVoiceSessionOnly(refreshUi: true)
        guard roomSessionSeq == sessionSeq, currentRoomCode == roomCode else { return }

        let nextAttempt = failedAttempt + 1
        if nextAttempt <= Self.maxVoiceRetries {
            voiceConnectionState = .reconnecting(nextAttempt)
            let delaySec = 1 << (nextAttempt - 1) // 1s -> 2s -> 4s
            voiceRetryTask?.cancel()
            voiceRetryTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(delaySec))
                guard !Task.isCancelled,
                      let self,
                      self.roomSessionSeq == sessionSeq,
                      self.currentRoomCode == roomCode else { return }
                await self.connectVoiceSession(roomCode: roomCode, sessionSeq: sessionSeq, attempt: nextAttempt)
            }
        } else {
            voiceConnectionState = .failed
            toastMessage = "语音连接失败，请检查网络后重试"
        }
    }

    private func handleVoicePermanentDisconnect() {
        teardownVoiceSessionOnly(refreshUi: true)
        voiceConnectionState = .failed
        toastMessage = "语音连接已断开"
    }

    /// 彻底释放底层语音与数据通道资源（保留当前房间号与聊天记录供房内「重新连接」）。
    private func teardownVoiceSessionOnly(refreshUi: Bool) {
        voiceRetryTask?.cancel()
        voiceRetryTask = nil

        let oldSync = syncEngine
        syncEngine = nil
        let oldSender = sender
        sender = nil
        Task {
            await oldSync?.stop(notifyPeers: false)
            await oldSender?.stop()
        }

        rtcEngine?.releaseEngine()
        rtcEngine = nil
        rtcListenerBridge = nil

        localSpeaking = false
        peersSnapshot = [:]
        if refreshUi {
            reconcileWatchingHost()
            refreshMembersUi()
        }
    }

    // MARK: - Private helpers

    private func scheduleNicknameSave(_ name: String) {
        nicknameSaveTask?.cancel()
        nicknameSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }
            self.prefs.updateNickname(name)
        }
    }

    private func scheduleLiveVolumeSave(_ volume: Float) {
        liveVolumeSaveTask?.cancel()
        liveVolumeSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }
            self.prefs.updateLiveVolume(volume)
        }
    }

    private func scheduleVoiceVolumeSave(_ volume: Int) {
        voiceVolumeSaveTask?.cancel()
        voiceVolumeSaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }
            self.prefs.updateVoiceVolume(volume)
        }
    }

    private func flushPendingPrefSaves() {
        if nicknameSaveTask != nil {
            nicknameSaveTask?.cancel()
            nicknameSaveTask = nil
            prefs.updateNickname(profile.nickname)
        }
        if liveVolumeSaveTask != nil {
            liveVolumeSaveTask?.cancel()
            liveVolumeSaveTask = nil
            prefs.updateLiveVolume(profile.liveVolume)
        }
        if voiceVolumeSaveTask != nil {
            voiceVolumeSaveTask?.cancel()
            voiceVolumeSaveTask = nil
            prefs.updateVoiceVolume(profile.voiceVolume)
        }
    }

    @discardableResult
    private func appendMessagesInMemory(_ incoming: [ChatItem]) -> Bool {
        guard !incoming.isEmpty else { return false }
        let beforeCount = messages.count
        let merged = Self.mergeMessagesInOrder(existing: messages, incoming: incoming)
        guard merged.count != beforeCount else { return false }
        messages = merged
        return true
    }

    private static func mergeMessagesInOrder(existing: [ChatItem], incoming: [ChatItem]) -> [ChatItem] {
        guard !incoming.isEmpty else { return existing }
        var seen = Set<String>(minimumCapacity: existing.count + incoming.count)
        for item in existing {
            seen.insert(item.id)
        }
        var additions: [ChatItem] = []
        additions.reserveCapacity(incoming.count)
        for item in incoming where seen.insert(item.id).inserted {
            additions.append(item)
        }
        guard !additions.isEmpty else { return existing }
        var combined = existing
        combined.append(contentsOf: additions)
        combined.sort { lhs, rhs in
            if lhs.ts != rhs.ts { return lhs.ts < rhs.ts }
            return lhs.id < rhs.id
        }
        return combined
    }

    private func startLivePlayback(streamName: String) {
        guard config.isLiveConfigured else {
            toastMessage = "暂未启用直播观看功能"
            return
        }
        let player: any LiveStreamPlayer
        if let existing = livePlayer {
            player = existing
        } else {
            let created = makeLiveStreamPlayer()
            created.onPlaybackError = { [weak self] message in
                guard let self, self.watchingStream != nil else { return }
                self.toastMessage = message
            }
            created.attachView(currentLiveView)
            livePlayer = created
            player = created
        }
        let playUrl = AliyunSigner.buildRtsPlayUrl(
            playDomain: config.livePlayDomain,
            appName: config.liveAppName,
            streamName: streamName,
            authKey: config.liveAuthKey
        )
        player.start(url: playUrl, volume: profile.liveVolume, muted: liveMuted)
    }

    private func reconcileWatchingHost() {
        guard let watching = watchingStream else { return }
        if watching == profile.uid {
            if !isBroadcastingLive {
                stopWatchingLive()
            }
            return
        }
        if let host = peersSnapshot.values.first(where: { $0.liveStream == watching }) {
            if host.name != watchingHostName {
                watchingHostName = host.name
            }
        } else {
            stopWatchingLive()
            toastMessage = "主播已结束直播"
        }
    }

    private func refreshMembersUi() {
        guard currentRoomCode != nil else { return }
        let selfMember = VoiceMemberUi(
            uid: profile.uid,
            name: profile.nickname,
            avatarId: profile.avatarId,
            isSelf: true,
            isSpeaking: localSpeaking,
            isMuted: !micEnabled,
            liveStream: isBroadcastingLive ? profile.uid : nil
        )
        let remotes = peersSnapshot.values
            .sorted { lhs, rhs in
                if lhs.joinedAt != rhs.joinedAt { return lhs.joinedAt < rhs.joinedAt }
                return lhs.uid < rhs.uid
            }
            .map { peer in
                VoiceMemberUi(
                    uid: peer.uid,
                    name: peer.name,
                    avatarId: peer.avatar,
                    isSelf: false,
                    isSpeaking: peer.speaking,
                    isMuted: false,
                    liveStream: peer.liveStream
                )
            }
        members = [selfMember] + remotes
    }

    private func pushDanmakuIfEligible(_ item: ChatItem) {
        guard isLandscapeFullscreen, danmakuEnabled else { return }
        guard MessageValidator.isDanmakuEligible(item) else { return }
        var updated = danmakuQueue
        updated.append(item)
        if updated.count > 12 {
            updated.removeFirst(updated.count - 12)
        }
        danmakuQueue = updated
        let sessionSeq = roomSessionSeq
        let itemId = item.id
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(7))
            guard let self, self.roomSessionSeq == sessionSeq else { return }
            self.danmakuQueue.removeAll { $0.id == itemId }
        }
    }

    private func broadcastFileMessage(roomCode: String, fileBody: FileBody, sessionSeq: Int) async {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let id = UUID().uuidString.lowercased()
        let fitted = MessageValidator.fitFileBodyToPacketLimit(fileBody) { candidate in
            guard let bodyObj = try? ProtocolJSON.toJSONObject(candidate) else { return Int.max }
            let chatData = ChatData(
                id: id,
                name: profile.nickname,
                avatar: profile.avatarId,
                type: ChatTypes.file,
                body: bodyObj
            )
            guard let chatDataObj = try? ProtocolJSON.toJSONObject(chatData) else { return Int.max }
            let packet = DcPacket(v: 1, k: PacketKinds.chat, uid: profile.uid, ts: now, d: chatDataObj)
            return (try? codec.encode(packet).count) ?? Int.max
        }
        guard let bodyObj = try? ProtocolJSON.toJSONObject(fitted) else { return }
        let item = ChatItem(
            id: id,
            uid: profile.uid,
            ts: now,
            name: profile.nickname,
            avatar: profile.avatarId,
            type: ChatTypes.file,
            body: bodyObj
        )
        guard let chatDataObj = try? ProtocolJSON.toJSONObject(item.toChatData()) else { return }
        let packet = DcPacket(v: 1, k: PacketKinds.chat, uid: profile.uid, ts: now, d: chatDataObj)
        let queued = await sender?.enqueue(packet, priority: .high) ?? false
        guard queued else {
            toastMessage = "文件信息过长，未能发送到房间"
            return
        }
        guard roomSessionSeq == sessionSeq, currentRoomCode == roomCode else { return }
        _ = appendMessagesInMemory([item])
        Task(priority: .utility) { [messageStore] in
            _ = await messageStore.insert(roomCode: roomCode, item: item)
        }
    }

    /// 基于原始文件名 + 文件大小 + 首尾各 64KB 内容计算稳定指纹，保证临时目录拷贝后依然支持 24 小时断点续传。
    private static func computeStableFingerprint(fileUrl: URL, fileName: String) async -> String {
        await Task.detached(priority: .utility) {
            let chunk = 65_536
            var hasher = SHA256()
            hasher.update(data: Data(fileName.utf8))
            if let attrs = try? FileManager.default.attributesOfItem(atPath: fileUrl.path),
               let fileSize = (attrs[.size] as? NSNumber)?.int64Value,
               fileSize > 0 {
                hasher.update(data: Data("|\(fileSize)|".utf8))
                if let handle = try? FileHandle(forReadingFrom: fileUrl) {
                    defer { try? handle.close() }
                    if let head = try? handle.read(upToCount: chunk), !head.isEmpty {
                        hasher.update(data: head)
                    }
                    if fileSize > Int64(chunk) {
                        let tailOffset = UInt64(max(Int64(0), fileSize - Int64(chunk)))
                        if (try? handle.seek(toOffset: tailOffset)) != nil,
                           let tail = try? handle.read(upToCount: chunk), !tail.isEmpty {
                            hasher.update(data: tail)
                        }
                    }
                }
            }
            let digest = hasher.finalize()
            return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        }.value
    }

    private static func extractLocalMediaMeta(
        fileUrl: URL,
        kind: String
    ) async -> (width: Int?, height: Int?, durationMs: Int64?) {
        switch kind {
        case FileKinds.image, FileKinds.gif:
            return await Task.detached(priority: .utility) {
                guard let source = CGImageSourceCreateWithURL(fileUrl as CFURL, nil),
                      let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                      let rawW = props[kCGImagePropertyPixelWidth] as? Int,
                      let rawH = props[kCGImagePropertyPixelHeight] as? Int,
                      rawW > 0, rawH > 0 else {
                    return (nil, nil, nil)
                }
                let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
                let swapped = orientation >= 5 && orientation <= 8
                return (swapped ? rawH : rawW, swapped ? rawW : rawH, nil)
            }.value
        case FileKinds.video:
            let asset = AVURLAsset(url: fileUrl)
            var width: Int?
            var height: Int?
            var durMs: Int64?
            if let tracks = try? await asset.loadTracks(withMediaType: .video),
               let track = tracks.first,
               let naturalSize = try? await track.load(.naturalSize),
               let transform = try? await track.load(.preferredTransform) {
                let rect = naturalSize.applying(transform)
                let w = Int(abs(rect.width).rounded())
                let h = Int(abs(rect.height).rounded())
                if w > 0, h > 0 {
                    width = w
                    height = h
                }
            }
            if let duration = try? await asset.load(.duration), duration.seconds.isFinite && duration.seconds > 0 {
                durMs = Int64(duration.seconds * 1000)
            }
            return (width, height, durMs)
        default:
            return (nil, nil, nil)
        }
    }
}

private final class RtcListenerBridge: RtcVoiceListener {
    private let onJoin: @Sendable (Bool, String?) -> Void
    private let onData: @Sendable (String, Data) -> Void
    private let onOffline: @Sendable (String) -> Void
    private let onSpeaking: @Sendable (Set<String>, Bool) -> Void
    private let onLost: @Sendable (String?) -> Void

    init(
        onJoin: @escaping @Sendable (Bool, String?) -> Void,
        onData: @escaping @Sendable (String, Data) -> Void,
        onOffline: @escaping @Sendable (String) -> Void,
        onSpeaking: @escaping @Sendable (Set<String>, Bool) -> Void,
        onLost: @escaping @Sendable (String?) -> Void
    ) {
        self.onJoin = onJoin
        self.onData = onData
        self.onOffline = onOffline
        self.onSpeaking = onSpeaking
        self.onLost = onLost
    }

    func onJoinResult(success: Bool, errorMessage: String?) {
        onJoin(success, errorMessage)
    }

    func onDataChannelMessage(uid: String, data: Data) {
        onData(uid, data)
    }

    func onRemoteUserOffline(uid: String) {
        onOffline(uid)
    }

    func onSpeakingUsersChanged(speakingUids: Set<String>, localSpeaking: Bool) {
        onSpeaking(speakingUids, localSpeaking)
    }

    func onConnectionLost(reason: String?) {
        onLost(reason)
    }
}

@MainActor
public final class OrientationManager {
    public static let shared = OrientationManager()
    #if os(iOS)
    public var orientationLock: UIInterfaceOrientationMask = .portrait
    #endif

    private init() {}

    public func setLandscape(_ landscape: Bool) {
        #if os(iOS)
        orientationLock = landscape ? .landscape : .portrait
        guard let windowScene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first else {
            return
        }
        let target: UIInterfaceOrientationMask = landscape ? .landscapeRight : .portrait
        windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { _ in }
        for window in windowScene.windows {
            window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
        #endif
    }
}
