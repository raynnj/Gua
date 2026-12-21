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

/// 确定性单主选择：挑出在线最久（joinedAt 最小，相同则 uid 字典序最小）且未尝试过的唯一好友。
public func selectSyncTarget(
    peers: some Sequence<PeerState>,
    selfUid: String,
    excludedUids: Set<String> = []
) -> PeerState? {
    peers
        .filter { $0.uid != selfUid && !excludedUids.contains($0.uid) }
        .sorted { lhs, rhs in
            if lhs.joinedAt != rhs.joinedAt {
                return lhs.joinedAt < rhs.joinedAt
            }
            return lhs.uid < rhs.uid
        }
        .first
}

/// 房间级无后端协议引擎：
/// - 单一 3 秒定时 presence 心跳广播（不做额外事件补发）
/// - 超过 10 秒未收到心跳或远端离房自动清理
/// - 进房端对端最近 10 分钟 ∩ 上限 100 条历史同步（单主应答防风暴 + 最多 2 次顺延重试）
public actor RoomSyncEngine {
    public static let protocolVersion = 1
    public static let presenceIntervalMs: Int64 = 3_000
    public static let peerTimeoutMs: Int64 = 10_000
    public static let syncWindowMs: Int64 = 10 * 60 * 1000
    public static let syncClockSkewMs: Int64 = 30 * 1000
    public static let syncLimit = 100
    public static let syncInitialWaitMs: Int64 = 3_500
    public static let syncRetryTimeoutMs: Int64 = 3_000
    public static let syncMaxRetries = 2

    private let myUid: String
    private let sender: DataChannelSender
    private let codec: any PacketCodec
    private let clockMs: @Sendable () -> Int64
    private let selfPresenceProvider: @Sendable () async -> PresenceData
    private let queryLocalHistory: @Sendable (_ sinceTs: Int64, _ limit: Int) async -> [ChatItem]
    private let getLatestLocalTs: @Sendable () async -> Int64?
    private let onChatMessageReceived: @Sendable (ChatItem) async -> Void
    private let onSyncedMessagesReceived: @Sendable ([ChatItem]) async -> Void
    private let onPeersChanged: @Sendable ([String: PeerState]) async -> Void

    private let syncInitialWaitMs: Int64
    private let syncRetryTimeoutMs: Int64

    private var peers: [String: PeerState] = [:]
    private var heartbeatTask: Task<Void, Never>?
    private var syncTask: Task<Void, Never>?
    private var activeSyncReqId: String?
    private var receivedSyncResponseForActiveReq = false
    private var syncBaselineTs: Int64?

    public init(
        myUid: String,
        sender: DataChannelSender,
        codec: any PacketCodec = JsonPacketCodec(),
        clockMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        syncInitialWaitMs: Int64 = RoomSyncEngine.syncInitialWaitMs,
        syncRetryTimeoutMs: Int64 = RoomSyncEngine.syncRetryTimeoutMs,
        selfPresenceProvider: @escaping @Sendable () async -> PresenceData,
        queryLocalHistory: @escaping @Sendable (_ sinceTs: Int64, _ limit: Int) async -> [ChatItem],
        getLatestLocalTs: @escaping @Sendable () async -> Int64?,
        onChatMessageReceived: @escaping @Sendable (ChatItem) async -> Void,
        onSyncedMessagesReceived: (@Sendable ([ChatItem]) async -> Void)? = nil,
        onPeersChanged: @escaping @Sendable ([String: PeerState]) async -> Void = { _ in }
    ) {
        self.myUid = myUid
        self.sender = sender
        self.codec = codec
        self.clockMs = clockMs
        self.syncInitialWaitMs = syncInitialWaitMs
        self.syncRetryTimeoutMs = syncRetryTimeoutMs
        self.selfPresenceProvider = selfPresenceProvider
        self.queryLocalHistory = queryLocalHistory
        self.getLatestLocalTs = getLatestLocalTs
        self.onChatMessageReceived = onChatMessageReceived
        self.onSyncedMessagesReceived = onSyncedMessagesReceived ?? { items in
            for item in items {
                await onChatMessageReceived(item)
            }
        }
        self.onPeersChanged = onPeersChanged
    }

    public func currentPeers() -> [String: PeerState] {
        peers
    }

    public func start() {
        startInternal(hasExplicitBaseline: false, initialBaselineTs: nil)
    }

    public func start(initialBaselineTs: Int64?) {
        startInternal(hasExplicitBaseline: true, initialBaselineTs: initialBaselineTs)
    }

    private func startInternal(hasExplicitBaseline: Bool, initialBaselineTs: Int64?) {
        stop(notifyPeers: false)
        syncBaselineTs = initialBaselineTs
        // 单一 3 秒定时心跳 + 超时清理
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.sendPresenceBeacon()
                await self.pruneExpiredPeers()
                try? await Task.sleep(for: .milliseconds(Self.presenceIntervalMs))
            }
        }
        // 进房后等待收集心跳并自动发起最近 10 分钟 / 100 条历史同步
        let initialWait = self.syncInitialWaitMs
        syncTask = Task { [weak self] in
            guard let self else { return }
            if !hasExplicitBaseline {
                await self.snapshotBaselineIfNeeded()
            }
            try? await Task.sleep(for: .milliseconds(initialWait))
            guard !Task.isCancelled else { return }
            await self.performAutoSync()
        }
    }

    private func snapshotBaselineIfNeeded() async {
        syncBaselineTs = await getLatestLocalTs()
    }

    public func stop(notifyPeers: Bool = true) {
        heartbeatTask?.cancel()
        heartbeatTask = nil
        syncTask?.cancel()
        syncTask = nil
        activeSyncReqId = nil
        receivedSyncResponseForActiveReq = false
        syncBaselineTs = nil
        peers.removeAll()
        if notifyPeers {
            let snapshot = peers
            let callback = onPeersChanged
            Task { await callback(snapshot) }
        }
    }

    public func sendPresenceBeacon() async {
        let now = clockMs()
        let presence = await selfPresenceProvider()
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

    public func onRemoteUserOffline(_ uid: String) async {
        guard peers.removeValue(forKey: uid) != nil else { return }
        await onPeersChanged(peers)
    }

    public func updateSpeakingStates(_ speakingUids: Set<String>) async {
        var changed = false
        for (uid, state) in peers {
            let speaking = speakingUids.contains(uid)
            if state.speaking != speaking {
                peers[uid] = state.withSpeaking(speaking)
                changed = true
            }
        }
        if changed {
            await onPeersChanged(peers)
        }
    }

    public func handleIncomingData(_ raw: Data) async {
        guard let packet = try? codec.decode(raw) else { return }
        guard packet.v == Self.protocolVersion, packet.uid != myUid else { return }

        switch packet.k {
        case PacketKinds.presence:
            await handlePresence(packet)
        case PacketKinds.chat:
            await handleChat(packet)
        case PacketKinds.syncReq:
            await handleSyncReq(packet)
        case PacketKinds.syncRes:
            await handleSyncRes(packet)
        default:
            break
        }
    }

    public func pruneExpiredPeers() async {
        let now = clockMs()
        let beforeCount = peers.count
        peers = peers.filter { _, state in
            now - state.lastSeenAt <= Self.peerTimeoutMs
        }
        if peers.count != beforeCount {
            await onPeersChanged(peers)
        }
    }

    /// 将历史消息按每包 <= 880 B 装箱为若干 sync_res 包。
    public func packSyncBatches(
        reqId: String,
        toUid: String,
        items: [ChatItem],
        ts: Int64
    ) -> [DcPacket] {
        if items.isEmpty {
            let emptyData = SyncResData(reqId: reqId, toUid: toUid, idx: 1, tot: 1, items: [])
            guard let payload = try? ProtocolJSON.toJSONObject(emptyData) else { return [] }
            return [
                DcPacket(
                    v: Self.protocolVersion,
                    k: PacketKinds.syncRes,
                    uid: myUid,
                    ts: ts,
                    d: payload
                )
            ]
        }

        func probeSize(_ batch: [ChatItem]) -> Int {
            let probeRes = SyncResData(reqId: reqId, toUid: toUid, idx: 100, tot: 100, items: batch)
            guard let payload = try? ProtocolJSON.toJSONObject(probeRes) else {
                return Int.max
            }
            let probe = DcPacket(
                v: Self.protocolVersion,
                k: PacketKinds.syncRes,
                uid: myUid,
                ts: ts,
                d: payload
            )
            return (try? codec.encode(probe).count) ?? Int.max
        }

        var grouped: [[ChatItem]] = []
        var currentBatch: [ChatItem] = []

        for item in items {
            let candidate = currentBatch + [item]
            if probeSize(candidate) <= MessageValidator.syncBatchMaxBytes {
                currentBatch.append(item)
            } else {
                if !currentBatch.isEmpty {
                    grouped.append(currentBatch)
                    currentBatch = []
                }
                let singleSize = probeSize([item])
                if singleSize <= MessageValidator.syncBatchMaxBytes {
                    currentBatch.append(item)
                } else if singleSize <= MessageValidator.maxPacketBytes {
                    grouped.append([item])
                }
            }
        }
        if !currentBatch.isEmpty {
            grouped.append(currentBatch)
        }
        if grouped.isEmpty {
            let empty = SyncResData(reqId: reqId, toUid: toUid, idx: 1, tot: 1, items: [])
            guard let payload = try? ProtocolJSON.toJSONObject(empty) else { return [] }
            return [
                DcPacket(
                    v: Self.protocolVersion,
                    k: PacketKinds.syncRes,
                    uid: myUid,
                    ts: ts,
                    d: payload
                )
            ]
        }

        let total = grouped.count
        return grouped.enumerated().compactMap { index, batchItems in
            let res = SyncResData(
                reqId: reqId,
                toUid: toUid,
                idx: index + 1,
                tot: total,
                items: batchItems
            )
            guard let payload = try? ProtocolJSON.toJSONObject(res) else { return nil }
            return DcPacket(
                v: Self.protocolVersion,
                k: PacketKinds.syncRes,
                uid: myUid,
                ts: ts,
                d: payload
            )
        }
    }

    private func handlePresence(_ packet: DcPacket) async {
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
        await onPeersChanged(peers)
    }

    private func handleChat(_ packet: DcPacket) async {
        guard let item = try? ProtocolJSON.decode(ChatItem.self, from: packet.d) else { return }
        let normalizedUid = item.uid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? packet.uid
            : item.uid
        let normalizedTs = item.ts > 0 ? item.ts : packet.ts
        let normalized = item.withNormalized(uid: normalizedUid, ts: normalizedTs)
        await onChatMessageReceived(normalized)
    }

    private func handleSyncReq(_ packet: DcPacket) async {
        guard let req = try? ProtocolJSON.decode(SyncReqData.self, from: packet.d) else { return }
        // 单主应答防风暴：只有被选中的唯一 targetUid 才回复
        guard req.targetUid == myUid else { return }

        let now = clockMs()
        let floorTs = now - Self.syncWindowMs - Self.syncClockSkewMs
        let effectiveSince = max(req.sinceTs, floorTs)
        let effectiveLimit = min(max(req.limit, 1), Self.syncLimit)

        let items = await queryLocalHistory(effectiveSince, effectiveLimit)
        let batches = packSyncBatches(
            reqId: req.reqId,
            toUid: packet.uid,
            items: items,
            ts: now
        )
        for batch in batches {
            await sender.enqueue(batch, priority: .low)
        }
    }

    private func handleSyncRes(_ packet: DcPacket) async {
        guard let res = try? ProtocolJSON.decode(SyncResData.self, from: packet.d) else { return }
        guard res.toUid == myUid else { return }
        if res.reqId == activeSyncReqId {
            receivedSyncResponseForActiveReq = true
        }
        let sanitizedItems = res.items.compactMap { item -> ChatItem? in
            let cleanId = item.id.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanType = item.type.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanId.isEmpty, !cleanType.isEmpty else { return nil }
            let clampedAvatar = min(max(item.avatar, 0), AvatarSpec.maxAvatarId)
            return ChatItem(
                id: item.id,
                uid: item.uid,
                ts: item.ts,
                name: item.name,
                avatar: clampedAvatar,
                type: item.type,
                body: item.body
            )
        }
        if !sanitizedItems.isEmpty {
            await onSyncedMessagesReceived(sanitizedItems)
        }
    }

    private func performAutoSync() async {
        var tried: Set<String> = []
        var attempts = 0
        while attempts <= Self.syncMaxRetries && !Task.isCancelled {
            await pruneExpiredPeers()
            guard let candidate = selectSyncTarget(
                peers: peers.values,
                selfUid: myUid,
                excludedUids: tried
            ) else {
                return
            }
            tried.insert(candidate.uid)

            let reqId = "s_\(UUID().uuidString.prefix(8).lowercased())"
            activeSyncReqId = reqId
            receivedSyncResponseForActiveReq = false

            let now = clockMs()
            let windowFloor = now - Self.syncWindowMs - Self.syncClockSkewMs
            let sinceTs = max(syncBaselineTs ?? 0, windowFloor)

            let reqData = SyncReqData(
                reqId: reqId,
                targetUid: candidate.uid,
                sinceTs: sinceTs,
                limit: Self.syncLimit
            )
            if let payload = try? ProtocolJSON.toJSONObject(reqData) {
                let reqPacket = DcPacket(
                    v: Self.protocolVersion,
                    k: PacketKinds.syncReq,
                    uid: myUid,
                    ts: now,
                    d: payload
                )
                await sender.enqueue(reqPacket, priority: .normal)
            }

            try? await Task.sleep(for: .milliseconds(syncRetryTimeoutMs))
            if receivedSyncResponseForActiveReq {
                return
            }
            attempts += 1
        }
    }
}
