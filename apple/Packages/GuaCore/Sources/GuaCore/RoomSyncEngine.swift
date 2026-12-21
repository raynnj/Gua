import Foundation

public struct PeerState: Sendable, Equatable, Hashable {
    public let uid: String
    public let name: String
    public let avatar: Int
    public let joinedAt: Int64
    public let liveStream: String?
    public let lastSeenAt: Int64
    public let speaking: Bool

    public init(
        uid: String,
        name: String,
        avatar: Int,
        joinedAt: Int64,
        liveStream: String?,
        lastSeenAt: Int64,
        speaking: Bool = false
    ) {
        self.uid = uid
        self.name = name
        self.avatar = avatar
        self.joinedAt = joinedAt
        self.liveStream = liveStream
        self.lastSeenAt = lastSeenAt
        self.speaking = speaking
    }

    public func withSpeaking(_ speaking: Bool) -> PeerState {
        PeerState(
            uid: uid,
            name: name,
            avatar: avatar,
            joinedAt: joinedAt,
            liveStream: liveStream,
            lastSeenAt: lastSeenAt,
            speaking: speaking
        )
    }
}

/// 房间级无后端协议引擎：
/// - 单一 3 秒定时 presence 心跳广播（不做额外事件补发）
/// - 超过 10 秒未收到心跳或远端离房自动清理
/// - 纯内存实时 chat 报文分发，未知报文类型静默忽略
/// - 附带单调递增 peersRevision，防止 Actor 重入导致的旧快照覆盖新状态
public actor RoomSyncEngine {
    public static let protocolVersion = 1
    public static let presenceIntervalMs: Int64 = 3_000
    public static let peerTimeoutMs: Int64 = 10_000

    private let myUid: String
    private let sender: DataChannelSender
    private let codec: any PacketCodec
    private let clockMs: @Sendable () -> Int64
    private let selfPresenceProvider: @Sendable () async -> PresenceData
    private let onChatMessageReceived: @Sendable (ChatItem) async -> Void
    private let onPeersChanged: @Sendable ([String: PeerState], UInt64) async -> Void

    private var peers: [String: PeerState] = [:]
    private var peersRevision: UInt64 = 0
    private var isRunning: Bool = false
    private var isStopped: Bool = false
    private var generation: UInt64 = 0
    private var heartbeatTask: Task<Void, Never>?

    public init(
        myUid: String,
        sender: DataChannelSender,
        codec: any PacketCodec = JsonPacketCodec(),
        clockMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        selfPresenceProvider: @escaping @Sendable () async -> PresenceData,
        onChatMessageReceived: @escaping @Sendable (ChatItem) async -> Void,
        onPeersChanged: @escaping @Sendable ([String: PeerState], UInt64) async -> Void = { _, _ in }
    ) {
        self.myUid = myUid
        self.sender = sender
        self.codec = codec
        self.clockMs = clockMs
        self.selfPresenceProvider = selfPresenceProvider
        self.onChatMessageReceived = onChatMessageReceived
        self.onPeersChanged = onPeersChanged
    }

    deinit {
        heartbeatTask?.cancel()
    }

    public func currentPeers() -> [String: PeerState] {
        peers
    }

    public func currentPeersRevision() -> UInt64 {
        peersRevision
    }

    public func start() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        isStopped = false
        isRunning = true
        generation &+= 1
        let activeGen = generation

        // 单一 3 秒定时心跳 + 超时清理；严禁在 Task.sleep 期间强持有 self
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                let keepGoing: Bool
                if let engine = self {
                    keepGoing = await engine.performHeartbeatTick(expectedGeneration: activeGen)
                } else {
                    return
                }
                guard keepGoing, !Task.isCancelled else { return }
                try? await Task.sleep(for: .milliseconds(Self.presenceIntervalMs))
            }
        }
    }

    public func stop(notifyPeers: Bool = true) async {
        isRunning = false
        isStopped = true
        generation &+= 1
        let task = heartbeatTask
        heartbeatTask = nil
        task?.cancel()
        peers.removeAll()
        if notifyPeers {
            peersRevision &+= 1
            let snapshot = peers
            let rev = peersRevision
            await onPeersChanged(snapshot, rev)
        }
    }

    public func sendPresenceBeacon() async {
        await sendPresenceBeaconInternal(expectedGeneration: nil)
    }

    public func onRemoteUserOffline(_ uid: String) async {
        guard !isStopped else { return }
        guard peers.removeValue(forKey: uid) != nil else { return }
        await emitPeersChanged()
    }

    public func updateSpeakingStates(_ speakingUids: Set<String>) async {
        guard !isStopped else { return }
        var changed = false
        for (uid, state) in peers {
            let speaking = speakingUids.contains(uid)
            if state.speaking != speaking {
                peers[uid] = state.withSpeaking(speaking)
                changed = true
            }
        }
        if changed {
            await emitPeersChanged()
        }
    }

    public func handleIncomingData(_ raw: Data) async {
        guard !isStopped else { return }
        guard let packet = try? codec.decode(raw) else { return }
        guard packet.v == Self.protocolVersion, packet.uid != myUid else { return }

        switch packet.k {
        case PacketKinds.presence:
            await handlePresence(packet)
        case PacketKinds.chat:
            await handleChat(packet)
        default:
            break
        }
    }

    public func pruneExpiredPeers() async {
        guard !isStopped else { return }
        let now = clockMs()
        let beforeCount = peers.count
        peers = peers.filter { _, state in
            now - state.lastSeenAt <= Self.peerTimeoutMs
        }
        if peers.count != beforeCount {
            await emitPeersChanged()
        }
    }

    // MARK: - Private helpers

    private func performHeartbeatTick(expectedGeneration: UInt64) async -> Bool {
        guard isRunning, !isStopped, generation == expectedGeneration else { return false }
        await sendPresenceBeaconInternal(expectedGeneration: expectedGeneration)
        guard isRunning, !isStopped, generation == expectedGeneration else { return false }
        await pruneExpiredPeers()
        return isRunning && !isStopped && generation == expectedGeneration
    }

    private func sendPresenceBeaconInternal(expectedGeneration: UInt64?) async {
        guard !isStopped else { return }
        if let expectedGeneration {
            guard isRunning, generation == expectedGeneration else { return }
        }
        let now = clockMs()
        let presence = await selfPresenceProvider()
        // 挂起恢复后重新检查运行态，防止 stop() 后继续向发送器入队过期心跳
        guard !isStopped else { return }
        if let expectedGeneration {
            guard isRunning, generation == expectedGeneration else { return }
        }
        guard let payload = try? ProtocolJSON.toJSONObject(presence) else { return }
        let packet = DcPacket(
            v: Self.protocolVersion,
            k: PacketKinds.presence,
            uid: myUid,
            ts: now,
            d: payload
        )
        await sender.enqueue(packet, priority: .normal)
    }

    private func emitPeersChanged() async {
        guard !isStopped else { return }
        peersRevision &+= 1
        let snapshot = peers
        let rev = peersRevision
        await onPeersChanged(snapshot, rev)
    }

    private func handlePresence(_ packet: DcPacket) async {
        guard !isStopped else { return }
        guard let data = try? ProtocolJSON.decode(PresenceData.self, from: packet.d) else { return }
        let now = clockMs()
        let existing = peers[packet.uid]
        let clampedAvatar = min(max(data.avatar, 0), AvatarSpec.maxAvatarId)
        let cleanLiveStream: String? = {
            guard let stream = data.liveStream else { return nil }
            let trimmed = stream.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }()
        peers[packet.uid] = PeerState(
            uid: packet.uid,
            name: data.name,
            avatar: clampedAvatar,
            joinedAt: data.joinedAt,
            liveStream: cleanLiveStream,
            lastSeenAt: now,
            speaking: existing?.speaking ?? false
        )
        await emitPeersChanged()
    }

    private func handleChat(_ packet: DcPacket) async {
        guard !isStopped else { return }
        guard let item = try? ProtocolJSON.decode(ChatItem.self, from: packet.d) else { return }
        let normalizedUid = item.uid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? packet.uid
            : item.uid
        let normalizedTs = item.ts > 0 ? item.ts : packet.ts
        let normalized = item.withNormalized(uid: normalizedUid, ts: normalizedTs)
        await onChatMessageReceived(normalized)
    }
}
