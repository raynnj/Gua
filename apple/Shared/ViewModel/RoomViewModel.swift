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

public enum RoomLifecycleState: Equatable, Sendable {
    case idle
    case entering
    case inRoom
    case leaving
}

public enum VoiceConnectionState: Sendable, Equatable {
    case connecting
    case reconnecting(Int)
    case connected
    case failed
}

public struct ActiveSubRoomUi: Sendable, Equatable {
    public let sid: String
    public let gid: String
    public let gameName: String
    public let entryPath: String
    public let hostUid: String
    public let role: String
    public let phase: String
    public let sfxMuted: Bool

    public init(
        sid: String,
        gid: String,
        gameName: String,
        entryPath: String,
        hostUid: String,
        role: String,
        phase: String,
        sfxMuted: Bool = false
    ) {
        self.sid = sid
        self.gid = gid
        self.gameName = gameName
        self.entryPath = entryPath
        self.hostUid = hostUid
        self.role = role
        self.phase = phase
        self.sfxMuted = sfxMuted
    }
}

@MainActor
@Observable
public final class RoomViewModel {
    private static let maxVoiceRetries = 3
    private static let reconnectHostGraceSeconds: TimeInterval = 6.0

    // MARK: - Published UI state
    public var profile: UserProfile
    public var lifecycleState: RoomLifecycleState = .idle
    public var currentRoomCode: String?
    public var voiceConnectionState: VoiceConnectionState = .connecting
    public var voiceErrorHint: String?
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
    public var gameCatalog: [GameManifestEntry] = []
    public var activeGameTables: [ActiveGameTable] = []
    public var activeSubRoom: ActiveSubRoomUi?
    public var subRoomMembers: [VoiceMemberUi] = []
    public var subRoomChatMessages: [GameChatItem] = []

    // MARK: - Internal dependencies & non-UI state
    @ObservationIgnored private let config: CloudConfig
    @ObservationIgnored private let prefs: UserPrefsStore
    @ObservationIgnored private let edgeApiClient: EdgeApiClient
    @ObservationIgnored private let ossUploader: OssUploader
    @ObservationIgnored private let codec = JsonPacketCodec()
    @ObservationIgnored private let rtcEngine: any RtcVoiceEngine

    @ObservationIgnored private var livePlayer: (any LiveStreamPlayer)?
    @ObservationIgnored private var sender: DataChannelSender?
    @ObservationIgnored private var syncEngine: RoomSyncEngine?
    @ObservationIgnored private var rtcListenerBridge: RtcListenerBridge?

    @ObservationIgnored private var peersSnapshot: [String: PeerState] = [:]
    @ObservationIgnored private var lastPeersRevision: UInt64 = 0
    @ObservationIgnored private var suppressHostEndReconcileUntil: Date?
    @ObservationIgnored private var signedUrlCache: [String: (window: Int64, url: String)] = [:]
    @ObservationIgnored private var selfGamePresence: PresenceGameData?
    @ObservationIgnored private var gameSendWindowStartMs: Int64 = 0
    @ObservationIgnored private var gameSendCountInWindow: Int = 0
    @ObservationIgnored private var gameWebOutboundHandlers: [UUID: (String) -> Void] = [:]

    @ObservationIgnored private var enterTask: Task<Void, Never>?
    @ObservationIgnored private var leaveTask: Task<Void, Never>?
    @ObservationIgnored private var livePlayTask: Task<Void, Never>?
    @ObservationIgnored private var connectTask: Task<Void, Never>?
    @ObservationIgnored private var voiceRetryTask: Task<Void, Never>?
    @ObservationIgnored private var reconcileGraceTask: Task<Void, Never>?
    @ObservationIgnored private var rtcEventTask: Task<Void, Never>?
    @ObservationIgnored private var uploadTask: Task<Void, Never>?
    @ObservationIgnored private var importTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var danmakuTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var nicknameSaveTask: Task<Void, Never>?
    @ObservationIgnored private var liveVolumeSaveTask: Task<Void, Never>?
    @ObservationIgnored private var voiceVolumeSaveTask: Task<Void, Never>?

    @ObservationIgnored private var joinedAtMs: Int64 = 0
    @ObservationIgnored private weak var currentLiveView: PlatformView?
    @ObservationIgnored public private(set) var roomSessionSeq: Int = 0
    @ObservationIgnored private var voiceSessionSeq: Int = 0
    @ObservationIgnored private var liveAttemptSeq: Int = 0
    @ObservationIgnored private var uploadSeq: Int = 0

    public init(
        config: CloudConfig = CloudConfigLoader.load(),
        prefs: UserPrefsStore = UserPrefsStore()
    ) {
        self.config = config
        self.prefs = prefs
        self.edgeApiClient = EdgeApiClient(config: config)
        self.ossUploader = OssUploader(
            config: config,
            checkpointStore: UserDefaultsCheckpointStore()
        )
        self.rtcEngine = config.isConfigured
            ? AliRtcVoiceEngine()
            : NoOpRtcVoiceEngine()
        let loaded = prefs.loadProfile()
        self.profile = loaded
        self.liveMuted = loaded.liveVolume <= 0
        if let manifestUrl = Bundle.main.resourceURL?
            .appendingPathComponent("SharedWeb/games/manifest.json") {
            self.gameCatalog = GameCatalog.loadManifest(from: manifestUrl)
        }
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

    public func fetchFreshBroadcastCredentials() async -> BroadcastCredentials? {
        guard config.isConfigured, !profile.uid.isEmpty else { return nil }
        do {
            let resp = try await edgeApiClient.fetchLivePushCredentials(streamName: profile.uid)
            return BroadcastCredentials(ertmp: resp.ertmp, whipUrl: resp.whipUrl)
        } catch {
            return nil
        }
    }

    public func enterRoom(_ roomCode: String) {
        guard lifecycleState == .idle else { return }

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

        lifecycleState = .entering
        roomSessionSeq += 1
        voiceSessionSeq += 1
        uploadSeq += 1
        let sessionSeq = roomSessionSeq

        // 清理残留上传与会话状态
        uploadTask?.cancel()
        uploadTask = nil
        reconcileGraceTask?.cancel()
        reconcileGraceTask = nil
        cancelAllImportTasks()
        cancelAllDanmakuTasks()

        voiceConnectionState = .connecting
        voiceErrorHint = nil
        deafened = false
        localSpeaking = false
        isBroadcastingLive = false
        watchingStream = nil
        watchingHostName = ""
        liveMuted = profile.liveVolume <= 0
        isLandscapeFullscreen = false
        uploadingFile = false
        uploadProgress = nil
        danmakuQueue = []
        peersSnapshot = [:]
        lastPeersRevision = 0
        suppressHostEndReconcileUntil = nil
        signedUrlCache.removeAll(keepingCapacity: true)
        clearGameSubRoomState()
        members = []
        messages = []

        enterTask?.cancel()
        enterTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let micGranted = await PlatformUtils.requestMicrophonePermission()
            guard !Task.isCancelled,
                  self.roomSessionSeq == sessionSeq,
                  self.lifecycleState == .entering else { return }

            if !micGranted && self.profile.joinMicEnabled {
                self.toastMessage = "未获得麦克风权限，已自动静音进房"
            }

            let uid = self.prefs.ensureUid()
            self.profile.uid = uid
            let initialMic = self.profile.joinMicEnabled && micGranted
            self.micEnabled = initialMic
            self.joinedAtMs = Int64(Date().timeIntervalSince1970 * 1000)

            self.currentRoomCode = cleanRoom
            self.voiceConnectionState = .connecting
            self.lifecycleState = .inRoom
            self.enterTask = nil
            self.refreshMembersUi()

            self.startVoiceConnectTask(
                roomCode: cleanRoom,
                sessionSeq: sessionSeq,
                attempt: 0,
                isReconnect: false
            )
        }
    }

    public func reconnectVoice() {
        guard lifecycleState == .inRoom, let roomCode = currentRoomCode else { return }
        switch voiceConnectionState {
        case .connecting, .reconnecting:
            return
        case .connected, .failed:
            break
        }
        let sessionSeq = roomSessionSeq
        joinedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        startVoiceConnectTask(
            roomCode: roomCode,
            sessionSeq: sessionSeq,
            attempt: 0,
            isReconnect: true
        )
    }

    public func leaveRoom() {
        guard lifecycleState == .inRoom else { return }
        if let activeGame = activeSubRoom {
            sendGameLeaveOrClosePacket(activeGame)
            clearGameSubRoomState()
        }
        lifecycleState = .leaving
        roomSessionSeq += 1
        voiceSessionSeq += 1
        uploadSeq += 1

        flushPendingPrefSaves()

        enterTask?.cancel()
        enterTask = nil
        let oldConnectTask = connectTask
        connectTask = nil
        oldConnectTask?.cancel()
        voiceRetryTask?.cancel()
        voiceRetryTask = nil
        reconcileGraceTask?.cancel()
        reconcileGraceTask = nil
        rtcEventTask?.cancel()
        rtcEventTask = nil
        uploadTask?.cancel()
        uploadTask = nil
        cancelAllImportTasks()
        cancelAllDanmakuTasks()

        // 点击退出立即静音并停播直播，防止清理期间残留声音
        livePlayer?.setMuted(true)
        stopWatchingLive()
        OrientationManager.shared.setLandscape(false)

        let oldSync = syncEngine
        syncEngine = nil
        let oldSender = sender
        sender = nil
        let oldBridge = rtcListenerBridge
        rtcListenerBridge = nil
        oldBridge?.finish()

        let oldLivePlayer = livePlayer
        livePlayer = nil

        leaveTask?.cancel()
        leaveTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // 先等待旧建连任务收尾，杜绝取消瞬间 joinRoom 晚于 leaveRoom 落地导致退房后仍留在频道
            await oldConnectTask?.value
            // 严格按序清理：sync.stop -> sender.stop -> rtcEngine.leaveRoom -> livePlayer.releasePlayer
            await oldSync?.stop(notifyPeers: false)
            await oldSender?.stop()
            await self.rtcEngine.leaveRoom()
            oldLivePlayer?.releasePlayer()

            self.currentRoomCode = nil
            self.voiceConnectionState = .connecting
            self.voiceErrorHint = nil
            self.isBroadcastingLive = false
            self.watchingStream = nil
            self.watchingHostName = ""
            self.isLandscapeFullscreen = false
            self.uploadingFile = false
            self.uploadProgress = nil
            self.localSpeaking = false
            self.deafened = false
            self.lastPeersRevision = 0
            self.suppressHostEndReconcileUntil = nil
            self.signedUrlCache.removeAll()
            self.peersSnapshot = [:]
            self.clearGameSubRoomState()
            self.members = []
            self.messages = []
            self.danmakuQueue = []
            self.leaveTask = nil
            self.lifecycleState = .idle
        }
    }

    /// 供 applicationWillTerminate 调用的终态清理：立即停止任务并同步销毁全局 AliRtcEngine 单例。
    public func leaveRoomOnTerminate() {
        clearGameSubRoomState()
        roomSessionSeq += 1
        voiceSessionSeq += 1
        liveAttemptSeq += 1
        uploadSeq += 1
        flushPendingPrefSaves()

        enterTask?.cancel()
        enterTask = nil
        connectTask?.cancel()
        connectTask = nil
        voiceRetryTask?.cancel()
        voiceRetryTask = nil
        reconcileGraceTask?.cancel()
        reconcileGraceTask = nil
        livePlayTask?.cancel()
        livePlayTask = nil
        rtcEventTask?.cancel()
        rtcEventTask = nil
        uploadTask?.cancel()
        uploadTask = nil
        leaveTask?.cancel()
        leaveTask = nil
        cancelAllImportTasks()
        cancelAllDanmakuTasks()

        livePlayer?.setMuted(true)
        livePlayer?.releasePlayer()
        livePlayer = nil

        let oldSync = syncEngine
        syncEngine = nil
        let oldSender = sender
        sender = nil
        let oldBridge = rtcListenerBridge
        rtcListenerBridge = nil
        oldBridge?.finish()

        Task.detached {
            await oldSync?.stop(notifyPeers: false)
            await oldSender?.stop()
        }

        // 在串行队列内同步 leaveChannel + destroy，避免进程退出后空跑计费
        rtcEngine.releaseEngineSync()

        currentRoomCode = nil
        voiceErrorHint = nil
        peersSnapshot = [:]
        members = []
        messages = []
        danmakuQueue = []
        lifecycleState = .idle
    }

    public func toggleMic() {
        guard lifecycleState == .inRoom else { return }
        micEnabled.toggle()
        rtcEngine.setMicMuted(!micEnabled)
        refreshMembersUi()
    }

    public func toggleDeafen() {
        guard lifecycleState == .inRoom else { return }
        deafened.toggle()
        rtcEngine.setDeafened(deafened)
    }

    public func refreshAudioDevices() {
        guard lifecycleState == .inRoom else { return }
        let sessionSeq = roomSessionSeq
        Task { @MainActor [weak self] in
            guard let self else { return }
            let inputs = await self.rtcEngine.listAudioInputDevices()
            let outputs = await self.rtcEngine.listAudioOutputDevices()
            let selectedIn = await self.rtcEngine.currentAudioInputDeviceId()
            let selectedOut = await self.rtcEngine.currentAudioOutputDeviceId()
            guard self.roomSessionSeq == sessionSeq, self.lifecycleState == .inRoom else { return }
            self.audioInputDevices = inputs
            self.audioOutputDevices = outputs
            self.selectedAudioInputId = selectedIn
            self.selectedAudioOutputId = selectedOut
        }
    }

    public func selectAudioInput(id: String) {
        guard lifecycleState == .inRoom else { return }
        rtcEngine.selectAudioInputDevice(id: id)
        selectedAudioInputId = id
    }

    public func selectAudioOutput(id: String) {
        guard lifecycleState == .inRoom else { return }
        rtcEngine.selectAudioOutputDevice(id: id)
        selectedAudioOutputId = id
    }

    public func toggleMyLiveBroadcast() {
        guard lifecycleState == .inRoom else { return }
        isBroadcastingLive.toggle()
        reconcileWatchingHost()
        refreshMembersUi()
    }

    public func watchStreamer(_ member: VoiceMemberUi) {
        guard lifecycleState == .inRoom, let stream = member.liveStream else { return }
        reconcileGraceTask?.cancel()
        reconcileGraceTask = nil
        watchingStream = stream
        watchingHostName = member.name
        suppressHostEndReconcileUntil = nil
        startLivePlayback(streamName: stream)
    }

    public func stopWatchingLive() {
        liveAttemptSeq += 1
        livePlayTask?.cancel()
        livePlayTask = nil
        reconcileGraceTask?.cancel()
        reconcileGraceTask = nil
        livePlayer?.stop()
        watchingStream = nil
        watchingHostName = ""
        suppressHostEndReconcileUntil = nil
        cancelAllDanmakuTasks()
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
            cancelAllDanmakuTasks()
            danmakuQueue = []
        }
        OrientationManager.shared.setLandscape(fullscreen)
    }

    public func toggleDanmaku() {
        danmakuEnabled.toggle()
        if !danmakuEnabled {
            cancelAllDanmakuTasks()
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
        rtcEngine.setPlayoutVolume(clamped)
        scheduleVoiceVolumeSave(clamped)
    }

    @discardableResult
    public func sendTextMessage(_ rawText: String) -> Bool {
        guard lifecycleState == .inRoom, let roomCode = currentRoomCode else { return false }
        guard voiceConnectionState == .connected, let currentSender = sender else {
            toastMessage = "当前语音未连接，暂无法发送"
            return false
        }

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
        let vSeq = voiceSessionSeq
        Task { @MainActor [weak self] in
            let queued = await currentSender.enqueue(packet, priority: .high)
            guard let self else { return }
            guard queued else {
                if self.roomSessionSeq == sessionSeq, self.lifecycleState == .inRoom {
                    self.toastMessage = "当前语音未连接，暂无法发送"
                }
                return
            }
            guard self.roomSessionSeq == sessionSeq,
                  self.voiceSessionSeq == vSeq,
                  self.currentRoomCode == roomCode,
                  self.lifecycleState == .inRoom else { return }
            if self.appendMessagesInMemory([item]) {
                self.pushDanmakuIfEligible(item)
            }
        }
        return true
    }

    public func resolveMediaUrl(_ rawUrl: String) -> String {
        let nowSec = Int64(Date().timeIntervalSince1970)
        let window = nowSec / 1800
        if let cached = signedUrlCache[rawUrl], cached.window == window {
            return cached.url
        }
        let signed = ossUploader.resolveSignedGetUrl(rawUrl, nowSec: nowSec)
        if signedUrlCache.count > 256 {
            signedUrlCache.removeAll(keepingCapacity: true)
        }
        signedUrlCache[rawUrl] = (window: window, url: signed)
        return signed
    }

    public func cancelUpload() {
        uploadTask?.cancel()
    }

    /// 跟踪与当前房间生命周期绑定的媒体/文件导入任务；退房时自动取消，避免跨房错发。
    public func runRoomImportTask(
        expectedSessionSeq: Int? = nil,
        _ operation: @escaping @MainActor (_ sessionSeq: Int) async -> Void
    ) {
        guard lifecycleState == .inRoom else { return }
        let sessionSeq = roomSessionSeq
        if let expectedSessionSeq, expectedSessionSeq != sessionSeq {
            return
        }
        let token = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                self?.importTasks.removeValue(forKey: token)
            }
            await operation(sessionSeq)
        }
        importTasks[token] = task
    }

    public func sendLocalFile(
        fileUrl: URL,
        fileName: String,
        mimeType: String?,
        deleteAfterUpload: Bool = false,
        expectedSessionSeq: Int? = nil
    ) {
        func cleanupTempIfNeeded() {
            if deleteAfterUpload {
                Task.detached(priority: .utility) {
                    try? FileManager.default.removeItem(at: fileUrl)
                }
            }
        }

        if let expectedSessionSeq, expectedSessionSeq != roomSessionSeq {
            cleanupTempIfNeeded()
            return
        }
        guard lifecycleState == .inRoom, let roomCode = currentRoomCode else {
            cleanupTempIfNeeded()
            return
        }
        guard config.isConfigured else {
            toastMessage = "暂未启用图片与文件上传"
            cleanupTempIfNeeded()
            return
        }
        guard voiceConnectionState == .connected, sender != nil else {
            toastMessage = "当前语音未连接，暂无法发送"
            cleanupTempIfNeeded()
            return
        }
        guard uploadTask == nil else {
            toastMessage = "当前有文件正在上传，请稍候或先取消"
            cleanupTempIfNeeded()
            return
        }

        let sessionSeq = roomSessionSeq
        uploadSeq += 1
        let currentUploadSeq = uploadSeq
        uploadingFile = true
        uploadProgress = nil

        uploadTask = Task { @MainActor [weak self] in
            defer {
                cleanupTempIfNeeded()
                if let self,
                   self.roomSessionSeq == sessionSeq,
                   self.uploadSeq == currentUploadSeq {
                    self.uploadingFile = false
                    self.uploadProgress = nil
                    self.uploadTask = nil
                }
            }
            guard let self else { return }
            do {
                let resolvedMime = OssUploader.inferMimeType(rawMime: mimeType, fileName: fileName)
                let kind = OssUploader.resolveFileKind(
                    mime: resolvedMime,
                    ext: OssUploader.sanitizeFileExtension(fileName)
                )
                let meta = await Self.extractLocalMediaMeta(fileUrl: fileUrl, kind: kind)
                try Task.checkCancellation()
                let fingerprint = await Self.computeStableFingerprint(fileUrl: fileUrl, fileName: fileName)
                try Task.checkCancellation()
                let fileBody = try await self.ossUploader.uploadFile(
                    fileUrl: fileUrl,
                    fileName: fileName,
                    mimeType: resolvedMime,
                    fingerprintToken: fingerprint,
                    width: meta.width,
                    height: meta.height,
                    durationMs: meta.durationMs,
                    onProgress: { [weak self] progress in
                        Task { @MainActor in
                            guard let self,
                                  self.roomSessionSeq == sessionSeq,
                                  self.uploadSeq == currentUploadSeq,
                                  self.uploadingFile else { return }
                            self.uploadProgress = progress
                        }
                    }
                )
                guard self.roomSessionSeq == sessionSeq,
                      self.uploadSeq == currentUploadSeq,
                      self.currentRoomCode == roomCode,
                      self.lifecycleState == .inRoom else { return }
                await self.broadcastFileMessage(roomCode: roomCode, fileBody: fileBody, sessionSeq: sessionSeq)
            } catch let uploadErr as OssUploadError {
                if self.roomSessionSeq == sessionSeq, self.uploadSeq == currentUploadSeq {
                    switch uploadErr {
                    case .notConfigured, .unreadableFile:
                        self.toastMessage = uploadErr.errorDescription ?? "上传失败，请检查网络后重试"
                    default:
                        self.toastMessage = "上传失败，请检查网络后重试"
                    }
                }
            } catch {
                if self.roomSessionSeq == sessionSeq, self.uploadSeq == currentUploadSeq {
                    if OssUploader.isCancellationError(error) {
                        self.toastMessage = "已取消上传"
                    } else {
                        self.toastMessage = "上传失败，请检查网络后重试"
                    }
                }
            }
        }
    }

    // MARK: - Voice session lifecycle helpers

    private func startVoiceConnectTask(
        roomCode: String,
        sessionSeq: Int,
        attempt: Int,
        isReconnect: Bool
    ) {
        let previousConnectTask = connectTask
        previousConnectTask?.cancel()
        voiceRetryTask?.cancel()
        voiceRetryTask = nil
        reconcileGraceTask?.cancel()
        reconcileGraceTask = nil
        voiceSessionSeq += 1
        let targetVoiceSeq = voiceSessionSeq
        voiceConnectionState = attempt == 0 ? .connecting : .reconnecting(attempt)
        voiceErrorHint = nil

        connectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.connectVoiceSession(
                roomCode: roomCode,
                sessionSeq: sessionSeq,
                voiceSeq: targetVoiceSeq,
                attempt: attempt,
                isReconnect: isReconnect,
                previousConnectTask: previousConnectTask
            )
        }
    }

    private func connectVoiceSession(
        roomCode: String,
        sessionSeq: Int,
        voiceSeq: Int,
        attempt: Int,
        isReconnect: Bool,
        previousConnectTask: Task<Void, Never>?
    ) async {
        // 先等待上一个建连/清理任务收敛，避免 joinRoom 与 leaveRoom 交叉乱序
        await previousConnectTask?.value
        guard !Task.isCancelled,
              roomSessionSeq == sessionSeq,
              voiceSessionSeq == voiceSeq,
              currentRoomCode == roomCode,
              lifecycleState == .inRoom else { return }

        // 先按序释放旧语音会话（重连期间不误关正在观看的直播）
        await teardownVoiceSessionOnly(
            expectedRoomSeq: sessionSeq,
            expectedVoiceSeq: voiceSeq,
            refreshUi: false,
            reconcileLive: false
        )
        guard !Task.isCancelled,
              roomSessionSeq == sessionSeq,
              voiceSessionSeq == voiceSeq,
              currentRoomCode == roomCode,
              lifecycleState == .inRoom else { return }

        voiceConnectionState = attempt == 0 ? .connecting : .reconnecting(attempt)

        let uid = profile.uid.isEmpty ? prefs.ensureUid() : profile.uid
        profile.uid = uid

        let engine = rtcEngine
        let dcSender = DataChannelSender(codec: codec) { data in
            _ = engine.sendDataChannelMessage(data)
        }
        await dcSender.start()

        guard !Task.isCancelled,
              roomSessionSeq == sessionSeq,
              voiceSessionSeq == voiceSeq,
              currentRoomCode == roomCode,
              lifecycleState == .inRoom else {
            await dcSender.stop()
            return
        }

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
                        liveStream: self.isBroadcastingLive ? uid : nil,
                        game: self.selfGamePresence
                    )
                }
            },
            onChatMessageReceived: { [weak self] item in
                await MainActor.run {
                    guard let self,
                          self.roomSessionSeq == sessionSeq,
                          self.voiceSessionSeq == voiceSeq,
                          self.currentRoomCode == roomCode,
                          self.lifecycleState == .inRoom else { return }
                    if self.appendMessagesInMemory([item]) {
                        self.pushDanmakuIfEligible(item)
                    }
                }
            },
            onPeersChanged: { [weak self] updatedPeers, revision in
                await MainActor.run {
                    guard let self,
                          self.roomSessionSeq == sessionSeq,
                          self.voiceSessionSeq == voiceSeq,
                          self.currentRoomCode == roomCode,
                          self.lifecycleState == .inRoom else { return }
                    guard revision >= self.lastPeersRevision else { return }
                    self.lastPeersRevision = revision
                    self.peersSnapshot = updatedPeers
                    self.reconcileWatchingHost()
                    self.refreshMembersUi()
                }
            },
            onGamePacketReceived: { [weak self] fromUid, ts, gameData in
                await MainActor.run {
                    guard let self,
                          self.roomSessionSeq == sessionSeq,
                          self.voiceSessionSeq == voiceSeq,
                          self.currentRoomCode == roomCode,
                          self.lifecycleState == .inRoom else { return }
                    self.handleIncomingGamePacket(fromUid: fromUid, ts: ts, data: gameData)
                }
            },
            onGamePresenceRev: { [weak self] hostUid, sid, rev in
                await MainActor.run {
                    guard let self,
                          self.roomSessionSeq == sessionSeq,
                          self.voiceSessionSeq == voiceSeq,
                          self.currentRoomCode == roomCode,
                          self.lifecycleState == .inRoom else { return }
                    self.handleGamePresenceRev(hostUid: hostUid, sid: sid, rev: rev)
                }
            }
        )
        syncEngine = sync

        let base64Token: String
        if config.isConfigured {
            do {
                base64Token = try await edgeApiClient.fetchArtcToken(
                    channelId: roomCode,
                    userId: uid
                )
            } catch {
                guard !Task.isCancelled,
                      roomSessionSeq == sessionSeq,
                      voiceSessionSeq == voiceSeq,
                      currentRoomCode == roomCode,
                      lifecycleState == .inRoom else {
                    return
                }
                scheduleVoiceJoinFailure(
                    roomCode: roomCode,
                    sessionSeq: sessionSeq,
                    voiceSeq: voiceSeq,
                    failedAttempt: attempt,
                    errorHint: nil
                )
                return
            }
            guard !Task.isCancelled,
                  roomSessionSeq == sessionSeq,
                  voiceSessionSeq == voiceSeq,
                  currentRoomCode == roomCode,
                  lifecycleState == .inRoom else {
                return
            }
        } else {
            base64Token = ""
        }

        let (eventStream, eventContinuation) = AsyncStream<RtcEvent>.makeStream()
        let bridge = RtcListenerBridge(continuation: eventContinuation)
        rtcListenerBridge = bridge

        rtcEventTask?.cancel()
        rtcEventTask = Task { @MainActor [weak self] in
            for await event in eventStream {
                guard !Task.isCancelled,
                      let self,
                      self.roomSessionSeq == sessionSeq,
                      self.voiceSessionSeq == voiceSeq,
                      self.currentRoomCode == roomCode,
                      self.lifecycleState == .inRoom else {
                    break
                }
                switch event {
                case .joinResult(let success, let errorMessage):
                    if success {
                        self.voiceConnectionState = .connected
                        self.voiceErrorHint = nil
                        // 全量重放当前音频控制状态，避免等待建连期间的操作丢失
                        self.rtcEngine.setMicMuted(!self.micEnabled)
                        self.rtcEngine.setPlayoutVolume(self.profile.voiceVolume)
                        self.rtcEngine.setDeafened(self.deafened)
                        self.applyVoiceIsolation()
                        if isReconnect && self.watchingStream != nil {
                            self.scheduleHostEndReconcileAfterGrace(
                                sessionSeq: sessionSeq,
                                voiceSeq: voiceSeq
                            )
                        }
                        await sync.start()
                    } else {
                        self.scheduleVoiceJoinFailure(
                            roomCode: roomCode,
                            sessionSeq: sessionSeq,
                            voiceSeq: voiceSeq,
                            failedAttempt: attempt,
                            errorHint: errorMessage
                        )
                        return
                    }
                case .data(_, let data):
                    await sync.handleIncomingData(data)
                case .offline(let remoteUid):
                    await sync.onRemoteUserOffline(remoteUid)
                    if self.activeSubRoom != nil {
                        self.emitToGameWeb(type: "host_peer_offline", payload: ["uid": .string(remoteUid)])
                    }
                case .speaking(let speakingUids, let localSpeak):
                    await sync.updateSpeakingStates(speakingUids)
                    guard !Task.isCancelled,
                          self.roomSessionSeq == sessionSeq,
                          self.voiceSessionSeq == voiceSeq else {
                        break
                    }
                    if self.localSpeaking != localSpeak {
                        self.localSpeaking = localSpeak
                        self.refreshMembersUi()
                    }
                case .connectionLost(let reason):
                    self.scheduleVoicePermanentDisconnect(
                        roomCode: roomCode,
                        sessionSeq: sessionSeq,
                        voiceSeq: voiceSeq,
                        reason: reason
                    )
                    return
                }
            }
        }

        await engine.joinRoom(
            base64Token: base64Token,
            displayName: profile.nickname,
            initialMicEnabled: micEnabled,
            initialVoiceVolume: profile.voiceVolume,
            initialDeafened: deafened,
            listener: bridge
        )

        guard !Task.isCancelled,
              roomSessionSeq == sessionSeq,
              voiceSessionSeq == voiceSeq,
              currentRoomCode == roomCode,
              lifecycleState == .inRoom else { return }
        refreshMembersUi()
    }

    private func scheduleVoiceJoinFailure(
        roomCode: String,
        sessionSeq: Int,
        voiceSeq: Int,
        failedAttempt: Int,
        errorHint: String?
    ) {
        guard roomSessionSeq == sessionSeq,
              voiceSessionSeq == voiceSeq,
              currentRoomCode == roomCode,
              lifecycleState == .inRoom else { return }

        let oldConnectTask = connectTask
        oldConnectTask?.cancel()
        voiceRetryTask?.cancel()
        voiceRetryTask = nil
        voiceSessionSeq += 1
        let teardownSeq = voiceSessionSeq

        connectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await oldConnectTask?.value
            guard !Task.isCancelled,
                  self.roomSessionSeq == sessionSeq,
                  self.voiceSessionSeq == teardownSeq,
                  self.currentRoomCode == roomCode,
                  self.lifecycleState == .inRoom else { return }

            // 重连清理期间不误杀正在观看的直播
            await self.teardownVoiceSessionOnly(
                expectedRoomSeq: sessionSeq,
                expectedVoiceSeq: teardownSeq,
                refreshUi: true,
                reconcileLive: false
            )
            guard !Task.isCancelled,
                  self.roomSessionSeq == sessionSeq,
                  self.voiceSessionSeq == teardownSeq,
                  self.currentRoomCode == roomCode,
                  self.lifecycleState == .inRoom else { return }

            let nextAttempt = failedAttempt + 1
            if nextAttempt <= Self.maxVoiceRetries {
                self.voiceConnectionState = .reconnecting(nextAttempt)
                let delaySec = 1 << (nextAttempt - 1) // 1s -> 2s -> 4s
                self.voiceRetryTask?.cancel()
                self.voiceRetryTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(delaySec))
                    guard !Task.isCancelled,
                          let self,
                          self.roomSessionSeq == sessionSeq,
                          self.voiceSessionSeq == teardownSeq,
                          self.currentRoomCode == roomCode,
                          self.lifecycleState == .inRoom else { return }
                    self.startVoiceConnectTask(
                        roomCode: roomCode,
                        sessionSeq: sessionSeq,
                        attempt: nextAttempt,
                        isReconnect: true
                    )
                }
            } else {
                self.clearGameSubRoomState()
                let hint = errorHint ?? "语音连接失败，请检查网络后重试"
                self.voiceConnectionState = .failed
                self.voiceErrorHint = hint
                self.toastMessage = hint
                self.refreshMembersUi()
            }
        }
    }

    private func scheduleVoicePermanentDisconnect(
        roomCode: String,
        sessionSeq: Int,
        voiceSeq: Int,
        reason: String?
    ) {
        guard roomSessionSeq == sessionSeq,
              voiceSessionSeq == voiceSeq,
              currentRoomCode == roomCode,
              lifecycleState == .inRoom else { return }

        let oldConnectTask = connectTask
        oldConnectTask?.cancel()
        voiceRetryTask?.cancel()
        voiceRetryTask = nil
        voiceSessionSeq += 1
        let teardownSeq = voiceSessionSeq

        connectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await oldConnectTask?.value
            guard !Task.isCancelled,
                  self.roomSessionSeq == sessionSeq,
                  self.voiceSessionSeq == teardownSeq,
                  self.currentRoomCode == roomCode,
                  self.lifecycleState == .inRoom else { return }

            self.clearGameSubRoomState()
            // 断线时保留正在观看的直播（由用户点击关闭或重连恢复），仅释放语音会话
            await self.teardownVoiceSessionOnly(
                expectedRoomSeq: sessionSeq,
                expectedVoiceSeq: teardownSeq,
                refreshUi: true,
                reconcileLive: false
            )
            guard !Task.isCancelled,
                  self.roomSessionSeq == sessionSeq,
                  self.voiceSessionSeq == teardownSeq,
                  self.currentRoomCode == roomCode,
                  self.lifecycleState == .inRoom else { return }
            let hint = reason ?? "语音连接已断开"
            self.voiceConnectionState = .failed
            self.voiceErrorHint = hint
            self.toastMessage = hint
        }
    }

    /// 按序释放底层语音与数据通道会话（复用全局 AliRtcEngine 单例，保留当前房间号与聊天记录供房内「重新连接」）。
    private func teardownVoiceSessionOnly(
        expectedRoomSeq: Int,
        expectedVoiceSeq: Int,
        refreshUi: Bool,
        reconcileLive: Bool
    ) async {
        voiceRetryTask?.cancel()
        voiceRetryTask = nil
        reconcileGraceTask?.cancel()
        reconcileGraceTask = nil

        let oldEventTask = rtcEventTask
        rtcEventTask = nil
        let oldBridge = rtcListenerBridge
        rtcListenerBridge = nil
        oldBridge?.finish()
        oldEventTask?.cancel()

        let oldSync = syncEngine
        syncEngine = nil
        let oldSender = sender
        sender = nil

        await oldSync?.stop(notifyPeers: false)
        await oldSender?.stop()
        guard !Task.isCancelled,
              roomSessionSeq == expectedRoomSeq,
              voiceSessionSeq == expectedVoiceSeq else {
            return
        }
        await rtcEngine.leaveRoom()

        guard !Task.isCancelled,
              roomSessionSeq == expectedRoomSeq,
              voiceSessionSeq == expectedVoiceSeq else {
            return
        }
        localSpeaking = false
        lastPeersRevision = 0
        peersSnapshot = [:]
        if refreshUi {
            if reconcileLive {
                reconcileWatchingHost()
            }
            refreshMembersUi()
        }
    }

    // MARK: - Private helpers

    private func cancelAllImportTasks() {
        for task in importTasks.values {
            task.cancel()
        }
        importTasks.removeAll()
    }

    private func cancelAllDanmakuTasks() {
        for task in danmakuTasks.values {
            task.cancel()
        }
        danmakuTasks.removeAll()
    }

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
        guard config.isConfigured else {
            toastMessage = "暂未启用直播观看功能"
            return
        }
        let sessionSeq = roomSessionSeq
        liveAttemptSeq += 1
        let attemptSeq = liveAttemptSeq
        livePlayTask?.cancel()

        let player: any LiveStreamPlayer
        if let existing = livePlayer {
            existing.stop()
            player = existing
        } else {
            let created = makeLiveStreamPlayer()
            created.onPlaybackError = { [weak self] message in
                guard let self, self.watchingStream != nil, self.lifecycleState == .inRoom else { return }
                self.toastMessage = message
            }
            created.attachView(currentLiveView)
            livePlayer = created
            player = created
        }

        livePlayTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let playUrl = try await self.edgeApiClient.fetchLivePlayUrl(streamName: streamName)
                guard !Task.isCancelled,
                      self.roomSessionSeq == sessionSeq,
                      self.liveAttemptSeq == attemptSeq,
                      self.watchingStream == streamName,
                      self.lifecycleState == .inRoom else {
                    return
                }
                player.start(url: playUrl, volume: self.profile.liveVolume, muted: self.liveMuted)
            } catch {
                guard !Task.isCancelled,
                      self.roomSessionSeq == sessionSeq,
                      self.liveAttemptSeq == attemptSeq,
                      self.watchingStream == streamName,
                      self.lifecycleState == .inRoom else {
                    return
                }
                self.toastMessage = "获取直播画面失败，请稍后重试"
            }
        }
    }

    private func scheduleHostEndReconcileAfterGrace(sessionSeq: Int, voiceSeq: Int) {
        reconcileGraceTask?.cancel()
        reconcileGraceTask = nil
        guard watchingStream != nil else {
            suppressHostEndReconcileUntil = nil
            return
        }
        suppressHostEndReconcileUntil = Date().addingTimeInterval(Self.reconnectHostGraceSeconds)
        reconcileGraceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.reconnectHostGraceSeconds))
            guard !Task.isCancelled,
                  let self,
                  self.roomSessionSeq == sessionSeq,
                  self.voiceSessionSeq == voiceSeq,
                  self.lifecycleState == .inRoom else { return }
            self.reconcileGraceTask = nil
            self.reconcileWatchingHost()
        }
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
            reconcileGraceTask?.cancel()
            reconcileGraceTask = nil
            suppressHostEndReconcileUntil = nil
            if host.name != watchingHostName {
                watchingHostName = host.name
            }
        } else {
            // 语音重连后 6 秒宽限期内等待主播心跳到达，不误关正在观看的直播
            if let graceUntil = suppressHostEndReconcileUntil, Date() < graceUntil {
                return
            }
            reconcileGraceTask?.cancel()
            reconcileGraceTask = nil
            suppressHostEndReconcileUntil = nil
            stopWatchingLive()
            toastMessage = "主播已结束直播"
        }
    }

    private func refreshMembersUi() {
        guard currentRoomCode != nil else { return }
        let activeSid = activeSubRoom?.sid
        let peerValues = Array(peersSnapshot.values)

        let selfMember = VoiceMemberUi(
            uid: profile.uid,
            name: profile.nickname,
            avatarId: profile.avatarId,
            isSelf: true,
            isSpeaking: localSpeaking,
            isMuted: !micEnabled,
            liveStream: isBroadcastingLive ? profile.uid : nil,
            inGame: activeSid != nil
        )
        let sortedPeers = peerValues.sorted { lhs, rhs in
            if lhs.joinedAt != rhs.joinedAt { return lhs.joinedAt < rhs.joinedAt }
            return lhs.uid < rhs.uid
        }
        let remotes = sortedPeers.map { peer in
            VoiceMemberUi(
                uid: peer.uid,
                name: peer.name,
                avatarId: peer.avatar,
                isSelf: false,
                isSpeaking: peer.speaking,
                isMuted: false,
                liveStream: peer.liveStream,
                inGame: peer.game != nil
            )
        }
        members = [selfMember] + remotes

        activeGameTables = GameCatalog.aggregateActiveTables(
            selfUid: profile.uid,
            selfName: profile.nickname,
            selfAvatar: profile.avatarId,
            selfGame: selfGamePresence,
            peers: peerValues,
            catalog: gameCatalog
        )

        if let activeSid {
            let sameTablePeers = sortedPeers
                .filter { $0.game?.sid == activeSid }
                .map { peer in
                    VoiceMemberUi(
                        uid: peer.uid,
                        name: peer.name,
                        avatarId: peer.avatar,
                        isSelf: false,
                        isSpeaking: peer.speaking,
                        isMuted: false,
                        liveStream: nil,
                        inGame: true
                    )
                }
            subRoomMembers = [selfMember] + sameTablePeers
        } else {
            subRoomMembers = []
        }

        applyVoiceIsolation()

        if activeSid != nil {
            let subUids: [JSONValue] = subRoomMembers.map { .string($0.uid) }
            emitToGameWeb(
                type: "host_members",
                payload: [
                    "members": .array(buildMembersJSONArray()),
                    "subRoomUids": .array(subUids)
                ]
            )
        }
    }

    // MARK: - Mini-game sub-room & WKWebView bridge

    @discardableResult
    public func addGameWebOutboundHandler(_ handler: @escaping (String) -> Void) -> UUID {
        let token = UUID()
        gameWebOutboundHandlers[token] = handler
        return token
    }

    public func removeGameWebOutboundHandler(_ token: UUID) {
        gameWebOutboundHandlers.removeValue(forKey: token)
    }

    public func createGameSubRoom(_ game: GameManifestEntry) {
        guard lifecycleState == .inRoom, activeSubRoom == nil, !profile.uid.isEmpty else { return }
        if watchingStream != nil {
            stopWatchingLive()
        }
        let sid = "g_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
        selfGamePresence = PresenceGameData(
            sid: sid,
            gid: game.id,
            role: GameRoles.host,
            phase: GamePhases.lobby,
            rev: 1
        )
        activeSubRoom = ActiveSubRoomUi(
            sid: sid,
            gid: game.id,
            gameName: game.name,
            entryPath: game.entry,
            hostUid: profile.uid,
            role: GameRoles.host,
            phase: GamePhases.lobby,
            sfxMuted: false
        )
        subRoomChatMessages = []
        refreshMembersUi()
    }

    public func joinGameSubRoom(_ table: ActiveGameTable) {
        guard lifecycleState == .inRoom, activeSubRoom == nil, !profile.uid.isEmpty else { return }
        guard let meta = gameCatalog.first(where: { $0.id == table.gid }) else { return }
        if watchingStream != nil {
            stopWatchingLive()
        }
        let initialRole = table.canJoinAsPlayer ? GameRoles.player : GameRoles.spec
        selfGamePresence = PresenceGameData(
            sid: table.sid,
            gid: table.gid,
            role: initialRole,
            phase: table.phase,
            rev: nil
        )
        activeSubRoom = ActiveSubRoomUi(
            sid: table.sid,
            gid: table.gid,
            gameName: meta.name,
            entryPath: meta.entry,
            hostUid: table.hostUid,
            role: initialRole,
            phase: table.phase,
            sfxMuted: false
        )
        subRoomChatMessages = []
        refreshMembersUi()
    }

    public func leaveGameSubRoom() {
        guard let active = activeSubRoom else { return }
        sendGameLeaveOrClosePacket(active)
        clearGameSubRoomState()
        refreshMembersUi()
    }

    public func toggleGameSfxMuted() {
        guard let active = activeSubRoom else { return }
        let nextMuted = !active.sfxMuted
        activeSubRoom = ActiveSubRoomUi(
            sid: active.sid,
            gid: active.gid,
            gameName: active.gameName,
            entryPath: active.entryPath,
            hostUid: active.hostUid,
            role: active.role,
            phase: active.phase,
            sfxMuted: nextMuted
        )
        emitToGameWeb(type: "host_sfx_muted", payload: ["muted": .bool(nextMuted)])
    }

    @discardableResult
    public func sendSubRoomChat(_ rawText: String) -> Bool {
        guard let active = activeSubRoom,
              let currentSender = sender,
              !profile.uid.isEmpty else { return false }
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard MessageValidator.isGameChatWithinLimit(trimmed) else { return false }

        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let msgId = "gc_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(10).lowercased()
        let payload = GameChatPayload(
            id: msgId,
            name: profile.nickname,
            avatar: profile.avatarId,
            text: trimmed
        )
        guard let payloadObj = try? ProtocolJSON.toJSONObject(payload) else { return false }
        let gameData = GameData(
            sid: active.sid,
            gid: active.gid,
            t: GameSubTypes.chat,
            p: payloadObj
        )
        guard let dObj = try? ProtocolJSON.toJSONObject(gameData) else { return false }
        let packet = DcPacket(
            v: RoomSyncEngine.protocolVersion,
            k: PacketKinds.game,
            uid: profile.uid,
            ts: now,
            d: dObj
        )
        guard let encoded = try? codec.encode(packet),
              encoded.count <= MessageValidator.maxPacketBytes else {
            toastMessage = "消息过长，发送失败"
            return false
        }

        Task {
            _ = await currentSender.enqueue(packet, priority: .high)
        }
        appendSubRoomChatItem(
            GameChatItem(
                id: msgId,
                uid: profile.uid,
                ts: now,
                name: payload.name,
                avatar: payload.avatar,
                text: payload.text
            )
        )
        return true
    }

    public func handleGameWebMessage(_ rawJson: String) {
        guard let active = activeSubRoom,
              let rawData = rawJson.data(using: .utf8),
              let root = try? ProtocolJSON.makeDecoder().decode(JSONObject.self, from: rawData),
              case .string(let type) = root["type"] else {
            return
        }
        let payload = root["payload"]?.objectValue

        switch type {
        case "game_ready":
            emitToGameWeb(
                type: "host_init",
                payload: [
                    "sid": .string(active.sid),
                    "gid": .string(active.gid),
                    "hostUid": .string(active.hostUid),
                    "myUid": .string(profile.uid),
                    "myName": .string(profile.nickname),
                    "myAvatar": .int(Int64(profile.avatarId)),
                    "initialRole": .string(active.role),
                    "sfxMuted": .bool(active.sfxMuted),
                    "avatarBaseUrl": .string("gua-local://app/avatars"),
                    "members": .array(buildMembersJSONArray())
                ]
            )

        case "game_send":
            guard let payload,
                  case .string(let t) = payload["t"],
                  !t.isEmpty else { return }
            let to: String? = {
                if case .string(let s) = payload["to"], !s.isEmpty { return s }
                return nil
            }()
            let rev: Int? = {
                switch payload["rev"] {
                case .int(let v): return Int(v)
                case .double(let d) where d.isFinite: return Int(d)
                default: return nil
                }
            }()
            let aid: String? = {
                if case .string(let s) = payload["aid"], !s.isEmpty { return s }
                return nil
            }()
            let innerP = payload["p"]?.objectValue

            // 单端防洪软限频（15 包/秒）
            let nowMs = Int64(ProcessInfo.processInfo.systemUptime * 1000)
            if nowMs - gameSendWindowStartMs >= 1_000 {
                gameSendWindowStartMs = nowMs
                gameSendCountInWindow = 0
            }
            if gameSendCountInWindow >= 15 {
                var err: JSONObject = ["code": .string("RATE_LIMITED")]
                if let aid { err["aid"] = .string(aid) }
                emitToGameWeb(type: "host_send_error", payload: err)
                return
            }
            gameSendCountInWindow += 1

            let gameData = GameData(
                sid: active.sid,
                gid: active.gid,
                t: t,
                to: to,
                rev: rev,
                aid: aid,
                p: innerP
            )
            guard let dObj = try? ProtocolJSON.toJSONObject(gameData) else { return }
            let packet = DcPacket(
                v: RoomSyncEngine.protocolVersion,
                k: PacketKinds.game,
                uid: profile.uid,
                ts: Int64(Date().timeIntervalSince1970 * 1000),
                d: dObj
            )
            guard let encoded = try? codec.encode(packet),
                  encoded.count <= MessageValidator.maxPacketBytes,
                  let currentSender = sender else {
                var err: JSONObject = ["code": .string("PACKET_TOO_LARGE")]
                if let aid { err["aid"] = .string(aid) }
                emitToGameWeb(type: "host_send_error", payload: err)
                return
            }
            Task {
                _ = await currentSender.enqueue(packet, priority: .high)
            }

        case "game_meta":
            guard let payload else { return }
            let role: String = {
                if case .string(let s) = payload["role"], !s.isEmpty { return s }
                return active.role
            }()
            let phase: String = {
                if case .string(let s) = payload["phase"], !s.isEmpty { return s }
                return active.phase
            }()
            let rev: Int? = {
                switch payload["rev"] {
                case .int(let v): return Int(v)
                case .double(let d) where d.isFinite: return Int(d)
                default: return nil
                }
            }()
            selfGamePresence = PresenceGameData(
                sid: active.sid,
                gid: active.gid,
                role: role,
                phase: phase,
                rev: rev
            )
            if active.role != role || active.phase != phase {
                activeSubRoom = ActiveSubRoomUi(
                    sid: active.sid,
                    gid: active.gid,
                    gameName: active.gameName,
                    entryPath: active.entryPath,
                    hostUid: active.hostUid,
                    role: role,
                    phase: phase,
                    sfxMuted: active.sfxMuted
                )
            }

        case "game_sfx":
            if let payload, case .string(let name) = payload["name"], !name.isEmpty {
                GameSfxPlayer.shared.play(name, muted: active.sfxMuted)
            }

        case "game_leave_request":
            leaveGameSubRoom()

        default:
            break
        }
    }

    private func handleIncomingGamePacket(fromUid: String, ts: Int64, data: GameData) {
        guard let active = activeSubRoom, data.sid == active.sid else { return }
        if let to = data.to, !to.isEmpty, to != profile.uid {
            return
        }

        if data.t == GameSubTypes.chat {
            guard let pObj = data.p,
                  let payload = try? ProtocolJSON.decode(GameChatPayload.self, from: pObj),
                  !payload.id.isEmpty,
                  !payload.text.isEmpty else {
                return
            }
            appendSubRoomChatItem(
                GameChatItem(
                    id: payload.id,
                    uid: fromUid,
                    ts: ts,
                    name: payload.name.isEmpty ? "好友" : payload.name,
                    avatar: min(max(payload.avatar, 0), AvatarSpec.maxAvatarId),
                    text: payload.text
                )
            )
            return
        }

        guard let dObj = try? ProtocolJSON.toJSONObject(data) else { return }
        emitToGameWeb(
            type: "host_packet",
            payload: [
                "fromUid": .string(fromUid),
                "ts": .int(ts),
                "d": .object(dObj)
            ]
        )
    }

    private func handleGamePresenceRev(hostUid: String, sid: String, rev: Int) {
        guard let active = activeSubRoom, active.sid == sid else { return }
        emitToGameWeb(
            type: "host_presence_rev",
            payload: [
                "hostUid": .string(hostUid),
                "rev": .int(Int64(rev))
            ]
        )
    }

    private func appendSubRoomChatItem(_ item: GameChatItem) {
        guard !subRoomChatMessages.contains(where: { $0.id == item.id }) else { return }
        var updated = subRoomChatMessages
        updated.append(item)
        if updated.count > 50 {
            updated.removeFirst(updated.count - 50)
        }
        subRoomChatMessages = updated
    }

    private func sendGameLeaveOrClosePacket(_ active: ActiveSubRoomUi) {
        guard let currentSender = sender, !profile.uid.isEmpty else { return }
        let isHost = active.role == GameRoles.host || active.hostUid == profile.uid
        let data = GameData(
            sid: active.sid,
            gid: active.gid,
            t: isHost ? GameSubTypes.close : GameSubTypes.leave,
            to: isHost ? nil : active.hostUid
        )
        guard let dObj = try? ProtocolJSON.toJSONObject(data) else { return }
        let packet = DcPacket(
            v: RoomSyncEngine.protocolVersion,
            k: PacketKinds.game,
            uid: profile.uid,
            ts: Int64(Date().timeIntervalSince1970 * 1000),
            d: dObj
        )
        Task {
            _ = await currentSender.enqueue(packet, priority: .high)
        }
    }

    private func clearGameSubRoomState() {
        selfGamePresence = nil
        activeSubRoom = nil
        activeGameTables = []
        subRoomMembers = []
        subRoomChatMessages = []
    }

    private func applyVoiceIsolation() {
        let policy = GameCatalog.computeVoiceIsolation(
            activeSid: activeSubRoom?.sid,
            peers: Array(peersSnapshot.values)
        )
        rtcEngine.setVoiceIsolation(allowedUids: policy.allowedUids, mutedUids: policy.mutedUids)
    }

    private func emitToGameWeb(type: String, payload: JSONObject) {
        let envelope: JSONObject = [
            "type": .string(type),
            "payload": .object(payload)
        ]
        guard let data = try? ProtocolJSON.makeEncoder().encode(envelope),
              let json = String(data: data, encoding: .utf8) else {
            return
        }
        for handler in gameWebOutboundHandlers.values {
            handler(json)
        }
    }

    private func buildMembersJSONArray() -> [JSONValue] {
        members.map { m in
            .object([
                "uid": .string(m.uid),
                "name": .string(m.name),
                "avatar": .int(Int64(m.avatarId)),
                "speaking": .bool(m.isSpeaking && !m.isMuted)
            ])
        }
    }

    private func pushDanmakuIfEligible(_ item: ChatItem) {
        guard isLandscapeFullscreen, danmakuEnabled else { return }
        guard MessageValidator.isDanmakuEligible(item) else { return }
        var updated = danmakuQueue
        updated.append(item)
        if updated.count > 12 {
            let dropped = updated.prefix(updated.count - 12)
            for old in dropped {
                danmakuTasks.removeValue(forKey: old.id)?.cancel()
            }
            updated.removeFirst(updated.count - 12)
        }
        danmakuQueue = updated
        let sessionSeq = roomSessionSeq
        let itemId = item.id
        danmakuTasks[itemId]?.cancel()
        danmakuTasks[itemId] = Task { @MainActor [weak self] in
            defer {
                self?.danmakuTasks.removeValue(forKey: itemId)
            }
            try? await Task.sleep(for: .seconds(7))
            guard !Task.isCancelled, let self, self.roomSessionSeq == sessionSeq else { return }
            self.danmakuQueue.removeAll { $0.id == itemId }
        }
    }

    private func broadcastFileMessage(roomCode: String, fileBody: FileBody, sessionSeq: Int) async {
        guard lifecycleState == .inRoom,
              roomSessionSeq == sessionSeq,
              currentRoomCode == roomCode else { return }
        guard voiceConnectionState == .connected, let currentSender = sender else {
            toastMessage = "当前语音未连接，暂无法发送"
            return
        }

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
        let queued = await currentSender.enqueue(packet, priority: .high)
        guard roomSessionSeq == sessionSeq,
              currentRoomCode == roomCode,
              lifecycleState == .inRoom else { return }
        guard queued else {
            toastMessage = voiceConnectionState == .connected
                ? "文件信息过长，未能发送到房间"
                : "当前语音未连接，暂无法发送"
            return
        }
        _ = appendMessagesInMemory([item])
    }

    /// 基于原始文件名 + 文件大小 + 首尾各 64KB 内容计算稳定指纹，保证临时目录拷贝后依然支持 24 小时断点续传。
    private static func computeStableFingerprint(fileUrl: URL, fileName: String) async -> String {
        let work = Task.detached(priority: .utility) {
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
        }
        return await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
    }

    private static func extractLocalMediaMeta(
        fileUrl: URL,
        kind: String
    ) async -> (width: Int?, height: Int?, durationMs: Int64?) {
        switch kind {
        case FileKinds.image, FileKinds.gif:
            let work = Task.detached(priority: .utility) { () -> (Int?, Int?, Int64?) in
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
            }
            return await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }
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

private enum RtcEvent: Sendable {
    case joinResult(success: Bool, errorMessage: String?)
    case data(uid: String, data: Data)
    case offline(uid: String)
    case speaking(speakingUids: Set<String>, localSpeaking: Bool)
    case connectionLost(reason: String?)
}

private final class RtcListenerBridge: RtcVoiceListener {
    private let continuation: AsyncStream<RtcEvent>.Continuation

    init(continuation: AsyncStream<RtcEvent>.Continuation) {
        self.continuation = continuation
    }

    func finish() {
        continuation.finish()
    }

    func onJoinResult(success: Bool, errorMessage: String?) {
        continuation.yield(.joinResult(success: success, errorMessage: errorMessage))
    }

    func onDataChannelMessage(uid: String, data: Data) {
        continuation.yield(.data(uid: uid, data: data))
    }

    func onRemoteUserOffline(uid: String) {
        continuation.yield(.offline(uid: uid))
    }

    func onSpeakingUsersChanged(speakingUids: Set<String>, localSpeaking: Bool) {
        continuation.yield(.speaking(speakingUids: speakingUids, localSpeaking: localSpeaking))
    }

    func onConnectionLost(reason: String?) {
        continuation.yield(.connectionLost(reason: reason))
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
        for window in windowScene.windows {
            window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
        windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { _ in }
        #endif
    }
}
