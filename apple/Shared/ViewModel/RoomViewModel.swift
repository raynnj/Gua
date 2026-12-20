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

@MainActor
@Observable
public final class RoomViewModel {
    // MARK: - Published UI state
    public var profile: UserProfile
    public var currentRoomCode: String?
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

    // MARK: - Internal dependencies
    private let config: CloudConfig
    private let prefs: UserPrefsStore
    private let messageStore: MessageStore
    private let ossUploader: OssUploader
    private let codec = JsonPacketCodec()

    private var rtcEngine: (any RtcVoiceEngine)?
    private var livePlayer: (any LiveStreamPlayer)?
    private var sender: DataChannelSender?
    private var syncEngine: RoomSyncEngine?
    private var rtcListenerBridge: RtcListenerBridge?

    private var peersSnapshot: [String: PeerState] = [:]
    private var uploadTask: Task<Void, Never>?
    private var joinedAtMs: Int64 = 0
    private weak var currentLiveView: PlatformView?
    private var roomSessionSeq: Int = 0
    private var lastNonZeroLiveVolume: Float = 0.65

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
        self.lastNonZeroLiveVolume = loaded.liveVolume > 0 ? loaded.liveVolume : 0.65
    }

    public func updateNickname(_ name: String) {
        let clean = String(name.prefix(16))
        profile.nickname = clean
        prefs.updateNickname(clean)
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
        let cleanRoom = roomCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanRoom.isEmpty else { return }

        if currentRoomCode != nil || rtcEngine != nil || syncEngine != nil {
            leaveRoom()
        }
        roomSessionSeq += 1
        let sessionSeq = roomSessionSeq

        Task {
            let micGranted = await PlatformUtils.requestMicrophonePermission()
            guard roomSessionSeq == sessionSeq else { return }
            if !micGranted && profile.joinMicEnabled {
                toastMessage = "未获得麦克风权限，已自动静音进房"
            }

            let uid = prefs.ensureUid()
            profile.uid = uid
            let initialMic = profile.joinMicEnabled && micGranted
            joinedAtMs = Int64(Date().timeIntervalSince1970 * 1000)

            let engine: any RtcVoiceEngine = config.isArtcConfigured
                ? AliRtcVoiceEngine()
                : NoOpRtcVoiceEngine()
            rtcEngine = engine

            let dcSender = DataChannelSender(codec: codec) { [weak engine] data in
                _ = engine?.sendDataChannelMessage(data)
            }
            await dcSender.start()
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
                    await messageStore.queryRecent(roomCode: cleanRoom, sinceTs: sinceTs, limit: limit)
                },
                getLatestLocalTs: { [messageStore] in
                    await messageStore.latestTimestamp(roomCode: cleanRoom)
                },
                onChatMessageReceived: { [weak self, messageStore] item in
                    _ = await messageStore.insert(roomCode: cleanRoom, item: item)
                    await MainActor.run {
                        guard let self, self.roomSessionSeq == sessionSeq else { return }
                        self.reloadRoomMessages(roomCode: cleanRoom, sessionSeq: sessionSeq)
                        self.pushDanmakuIfEligible(item)
                    }
                },
                onSyncedMessagesReceived: { [weak self, messageStore] items in
                    _ = await messageStore.insertAll(roomCode: cleanRoom, items: items)
                    await MainActor.run {
                        guard let self, self.roomSessionSeq == sessionSeq else { return }
                        self.reloadRoomMessages(roomCode: cleanRoom, sessionSeq: sessionSeq)
                    }
                },
                onPeersChanged: { [weak self] updatedPeers in
                    await MainActor.run {
                        guard let self, self.roomSessionSeq == sessionSeq else { return }
                        self.peersSnapshot = updatedPeers
                        self.reconcileWatchingHost()
                        self.refreshMembersUi()
                    }
                }
            )
            syncEngine = sync

            currentRoomCode = cleanRoom
            micEnabled = initialMic
            deafened = false
            localSpeaking = false
            isBroadcastingLive = false
            watchingStream = nil
            watchingHostName = ""
            isLandscapeFullscreen = false
            danmakuQueue = []
            peersSnapshot = [:]

            reloadRoomMessages(roomCode: cleanRoom, sessionSeq: sessionSeq)

            let base64Token: String = config.isArtcConfigured
                ? AliyunSigner.createArtcBase64Token(
                    appId: config.artcAppId,
                    appKey: config.artcAppKey,
                    channelId: cleanRoom,
                    userId: uid
                )
                : ""

            let bridge = RtcListenerBridge(
                onJoin: { [weak self] success, errorMsg in
                    Task { @MainActor in
                        guard let self, self.roomSessionSeq == sessionSeq else { return }
                        if success {
                            await sync.start()
                        } else if let errorMsg {
                            self.toastMessage = errorMsg
                        }
                    }
                },
                onData: { [weak self] _, data in
                    Task {
                        let valid = await MainActor.run { self?.roomSessionSeq == sessionSeq }
                        guard valid else { return }
                        await sync.handleIncomingData(data)
                    }
                },
                onOffline: { [weak self] remoteUid in
                    Task {
                        let valid = await MainActor.run { self?.roomSessionSeq == sessionSeq }
                        guard valid else { return }
                        await sync.onRemoteUserOffline(remoteUid)
                    }
                },
                onSpeaking: { [weak self] speakingUids, localSpeak in
                    Task {
                        let valid = await MainActor.run { self?.roomSessionSeq == sessionSeq }
                        guard valid else { return }
                        await sync.updateSpeakingStates(speakingUids)
                        await MainActor.run {
                            guard let self, self.roomSessionSeq == sessionSeq else { return }
                            self.localSpeaking = localSpeak
                            self.refreshMembersUi()
                        }
                    }
                }
            )
            rtcListenerBridge = bridge

            engine.joinRoom(
                base64Token: base64Token,
                displayName: profile.nickname,
                initialMicEnabled: initialMic,
                initialVoiceVolume: profile.voiceVolume,
                listener: bridge
            )
            refreshMembersUi()
        }
    }

    public func leaveRoom() {
        roomSessionSeq += 1
        stopWatchingLive()
        OrientationManager.shared.setLandscape(false)

        let oldSync = syncEngine
        syncEngine = nil
        let oldSender = sender
        sender = nil
        Task {
            await oldSync?.stop()
            await oldSender?.stop()
        }

        rtcEngine?.releaseEngine()
        rtcEngine = nil
        rtcListenerBridge = nil

        livePlayer?.releasePlayer()
        livePlayer = nil

        uploadTask?.cancel()
        uploadTask = nil

        currentRoomCode = nil
        isBroadcastingLive = false
        watchingStream = nil
        watchingHostName = ""
        isLandscapeFullscreen = false
        uploadingFile = false
        uploadProgress = nil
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
        if clamped > 0 {
            lastNonZeroLiveVolume = clamped
        }
        profile.liveVolume = clamped
        liveMuted = clamped == 0
        livePlayer?.setVolume(clamped)
        livePlayer?.setMuted(liveMuted)
        prefs.updateLiveVolume(clamped)
    }

    public func toggleLiveMute() {
        if liveMuted {
            let restored = profile.liveVolume > 0 ? profile.liveVolume : lastNonZeroLiveVolume
            profile.liveVolume = restored
            liveMuted = false
            livePlayer?.setVolume(restored)
            livePlayer?.setMuted(false)
            prefs.updateLiveVolume(restored)
        } else {
            if profile.liveVolume > 0 {
                lastNonZeroLiveVolume = profile.liveVolume
            }
            liveMuted = true
            livePlayer?.setMuted(true)
        }
    }

    public func setVoiceVolume(_ volume: Int) {
        let clamped = min(max(volume, 0), 200)
        profile.voiceVolume = clamped
        rtcEngine?.setPlayoutVolume(clamped)
        prefs.updateVoiceVolume(clamped)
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
        Task {
            let queued = await currentSender?.enqueue(packet, priority: .high) ?? false
            guard queued else {
                await MainActor.run { self.toastMessage = "消息过长，请精简后再发送" }
                return
            }
            _ = await messageStore.insert(roomCode: roomCode, item: item)
            await MainActor.run {
                guard self.roomSessionSeq == sessionSeq else { return }
                self.reloadRoomMessages(roomCode: roomCode, sessionSeq: sessionSeq)
                self.pushDanmakuIfEligible(item)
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
                    try? FileManager.default.removeItem(at: fileUrl)
                }
                Task { @MainActor in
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
            } catch is CancellationError {
                if roomSessionSeq == sessionSeq {
                    toastMessage = "已取消上传"
                }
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
                    toastMessage = "上传失败，请检查网络后重试"
                }
            }
        }
    }

    // MARK: - Private helpers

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

    private func reloadRoomMessages(roomCode: String, sessionSeq: Int) {
        Task {
            let fetched = await messageStore.fetchAll(roomCode: roomCode)
            await MainActor.run {
                guard self.roomSessionSeq == sessionSeq, self.currentRoomCode == roomCode else { return }
                self.messages = fetched
            }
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

    private func fitFileBodyToPacketLimit(
        _ fileBody: FileBody,
        id: String,
        ts: Int64
    ) -> FileBody {
        func encodedSize(_ body: FileBody) -> Int {
            guard let bodyObj = try? ProtocolJSON.toJSONObject(body) else { return Int.max }
            let chatData = ChatData(
                id: id,
                name: profile.nickname,
                avatar: profile.avatarId,
                type: ChatTypes.file,
                body: bodyObj
            )
            guard let chatDataObj = try? ProtocolJSON.toJSONObject(chatData) else { return Int.max }
            let packet = DcPacket(v: 1, k: PacketKinds.chat, uid: profile.uid, ts: ts, d: chatDataObj)
            return (try? codec.encode(packet).count) ?? Int.max
        }

        if encodedSize(fileBody) <= MessageValidator.maxPacketBytes {
            return fileBody
        }

        let name = fileBody.fileName
        let ext: String
        let stem: String
        if let dotIdx = name.lastIndex(of: "."), dotIdx > name.startIndex {
            let suffix = String(name[dotIdx...])
            if suffix.count <= 12 {
                ext = suffix
                stem = String(name[..<dotIdx])
            } else {
                ext = ""
                stem = name
            }
        } else {
            ext = ""
            stem = name
        }

        let baseSize = encodedSize(fileBody.withFileName(ext))
        let avail = max(0, MessageValidator.maxPacketBytes - baseSize - 3)
        let shortened: String = avail > 0
            ? MessageValidator.trimToUtf8Limit(stem, maxBytes: avail) + ext
            : MessageValidator.trimToUtf8Limit(name, maxBytes: 48)
        let finalName = shortened.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "file" : shortened
        return fileBody.withFileName(finalName)
    }

    private func broadcastFileMessage(roomCode: String, fileBody: FileBody, sessionSeq: Int) async {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let id = UUID().uuidString.lowercased()
        let fitted = fitFileBodyToPacketLimit(fileBody, id: id, ts: now)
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
        _ = await messageStore.insert(roomCode: roomCode, item: item)
        reloadRoomMessages(roomCode: roomCode, sessionSeq: sessionSeq)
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

    init(
        onJoin: @escaping @Sendable (Bool, String?) -> Void,
        onData: @escaping @Sendable (String, Data) -> Void,
        onOffline: @escaping @Sendable (String) -> Void,
        onSpeaking: @escaping @Sendable (Set<String>, Bool) -> Void
    ) {
        self.onJoin = onJoin
        self.onData = onData
        self.onOffline = onOffline
        self.onSpeaking = onSpeaking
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
