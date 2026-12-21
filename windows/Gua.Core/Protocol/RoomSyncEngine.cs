using System.Security.Cryptography;

namespace Gua.Core.Protocol;

public sealed record PeerPresence(
    string Uid,
    string Name,
    int Avatar,
    long JoinedAt,
    string? LiveStream,
    long LastSeenAt);

public interface IRoomSyncCallbacks
{
    PresenceData GetSelfPresence();
    Task<IReadOnlyList<ChatItem>> QueryLocalHistoryAsync(long sinceTs, int limit);
    Task<long?> GetLatestLocalTsAsync();
    Task OnIncomingChatAsync(ChatItem item);
    Task OnSyncedMessagesAsync(IReadOnlyList<ChatItem> items);
    void OnPeersChanged(IReadOnlyList<PeerPresence> peers);
}

/// <summary>
/// 端对端在线状态与历史同步引擎（100% 对齐 specs/protocol.md）：
/// - 单一 3 秒定时心跳（不做额外改名/开播补发）
/// - 超 10 秒无心跳或收到离线回调即清理在线与直播状态
/// - 进房 3.5 秒后选择 joinedAt 最早（相同则 uid 字典序最小）的 1 位好友发送 sync_req
/// - 3 秒无响应顺延次久好友（最多重试 2 次）
/// - 仅 targetUid 分批（<= 880B、>= 50ms、Low 优先级）返回 sync_res
/// </summary>
public sealed class RoomSyncEngine : IDisposable
{
    public const int PresenceIntervalMs = 3_000;
    public const int PeerTimeoutMs = 10_000;
    public const int SyncInitialDelayMs = 3_500;
    public const int SyncTimeoutMs = 3_000;
    public const int SyncMaxRetries = 2;
    public const long SyncWindowMs = 10 * 60 * 1000L;
    public const long SyncClockSkewMs = 30 * 1000L;
    public const int SyncMaxItems = 100;
    public const int SyncLowIntervalMs = 50;

    private readonly string _myUid;
    private readonly DataChannelSender _sender;
    private readonly IPacketCodec _codec;
    private readonly IRoomSyncCallbacks _callbacks;
    private readonly Func<long> _nowProvider;
    private readonly int _syncTimeoutMs;

    private readonly object _gate = new();
    private readonly Dictionary<string, PeerPresence> _peers = new(StringComparer.Ordinal);
    private readonly HashSet<string> _triedTargets = new(StringComparer.Ordinal);

    private Timer? _presenceTimer;
    private Timer? _pruneTimer;
    private Timer? _syncStartTimer;
    private Timer? _syncRetryTimer;

    private string? _activeSyncReqId;
    private long? _initialBaselineTs;
    private bool _syncResponded;
    private int _retryCount;
    private volatile bool _stopped = true;
    private bool _disposed;

    public RoomSyncEngine(
        string myUid,
        DataChannelSender sender,
        IPacketCodec codec,
        IRoomSyncCallbacks callbacks,
        Func<long>? nowProvider = null,
        int syncTimeoutMs = SyncTimeoutMs)
    {
        _myUid = myUid;
        _sender = sender;
        _codec = codec;
        _callbacks = callbacks;
        _nowProvider = nowProvider ?? (() => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
        _syncTimeoutMs = syncTimeoutMs > 0 ? syncTimeoutMs : SyncTimeoutMs;
    }

    public void Start(long? initialBaselineTs = null)
    {
        Stop();
        lock (_gate)
        {
            if (_disposed) return;
            _stopped = false;
            _initialBaselineTs = initialBaselineTs;
            _presenceTimer = new Timer(_ => SendPresenceHeartbeatSafe(), null, 0, PresenceIntervalMs);
            _pruneTimer = new Timer(_ => PruneExpiredPeersSafe(), null, 2000, 2000);
            _syncStartTimer = new Timer(_ => FireAndForgetTriggerSync(), null, SyncInitialDelayMs, Timeout.Infinite);
        }
    }

    public void Stop()
    {
        lock (_gate)
        {
            _stopped = true;
            _presenceTimer?.Dispose();
            _pruneTimer?.Dispose();
            _syncStartTimer?.Dispose();
            _syncRetryTimer?.Dispose();
            _presenceTimer = null;
            _pruneTimer = null;
            _syncStartTimer = null;
            _syncRetryTimer = null;
            _peers.Clear();
            _activeSyncReqId = null;
            _initialBaselineTs = null;
            _syncResponded = false;
            _triedTargets.Clear();
            _retryCount = 0;
        }
    }

    public IReadOnlyList<PeerPresence> GetPeersSnapshot()
    {
        lock (_gate)
        {
            return GetPeersSnapshotLocked();
        }
    }

    public void SendPresenceHeartbeat()
    {
        if (_stopped) return;
        var self = _callbacks.GetSelfPresence();
        _sender.Enqueue(
            ProtocolConstants.Version,
            PacketKinds.Presence,
            _myUid,
            _nowProvider(),
            self,
            SendPriority.Normal);
    }

    public void OnRemoteUserOffline(string uid)
    {
        IReadOnlyList<PeerPresence>? snapshot = null;
        lock (_gate)
        {
            if (_stopped) return;
            if (_peers.Remove(uid))
            {
                snapshot = GetPeersSnapshotLocked();
            }
        }
        if (snapshot is not null)
        {
            _callbacks.OnPeersChanged(snapshot);
        }
    }

    public void PruneExpiredPeers()
    {
        IReadOnlyList<PeerPresence>? snapshot = null;
        lock (_gate)
        {
            if (_stopped) return;
            var now = _nowProvider();
            List<string>? expired = null;
            foreach (var kv in _peers)
            {
                if (now - kv.Value.LastSeenAt > PeerTimeoutMs)
                {
                    expired ??= [];
                    expired.Add(kv.Key);
                }
            }
            if (expired is not null)
            {
                foreach (var uid in expired) _peers.Remove(uid);
                snapshot = GetPeersSnapshotLocked();
            }
        }
        if (snapshot is not null)
        {
            _callbacks.OnPeersChanged(snapshot);
        }
    }

    public async Task OnRawPacketAsync(byte[] bytes)
    {
        if (_stopped) return;
        var packet = _codec.Decode(bytes);
        if (packet is null || packet.V != ProtocolConstants.Version || string.Equals(packet.Uid, _myUid, StringComparison.Ordinal))
        {
            return;
        }

        switch (packet.K)
        {
            case PacketKinds.Presence:
                HandlePresence(packet);
                break;
            case PacketKinds.Chat:
                await HandleChatAsync(packet).ConfigureAwait(false);
                break;
            case PacketKinds.SyncReq:
                await HandleSyncReqAsync(packet).ConfigureAwait(false);
                break;
            case PacketKinds.SyncRes:
                await HandleSyncResAsync(packet).ConfigureAwait(false);
                break;
        }
    }

    public PeerPresence? SelectNextSyncTarget(ISet<string>? excludeUids = null)
    {
        lock (_gate)
        {
            foreach (var peer in GetPeersSnapshotLocked())
            {
                if (excludeUids is null || !excludeUids.Contains(peer.Uid))
                {
                    return peer;
                }
            }
            return null;
        }
    }

    public Task<bool> TriggerHistorySyncAsync()
    {
        if (_stopped) return Task.FromResult(false);

        PeerPresence? target;
        long? baselineTs;
        lock (_gate)
        {
            if (_stopped) return Task.FromResult(false);
            target = SelectNextSyncTargetLocked(_triedTargets);
            baselineTs = _initialBaselineTs;
        }
        if (target is null) return Task.FromResult(false);

        var now = _nowProvider();
        var minWindowTs = now - (SyncWindowMs + SyncClockSkewMs);
        // 使用进房初始化时快照的 initialBaselineTs，防止 3.5s 等待期收到的实时消息跳过前 10 分钟历史
        var sinceTs = baselineTs.HasValue ? Math.Max(baselineTs.Value, minWindowTs) : minWindowTs;
        var reqId = $"s_{Convert.ToHexString(RandomNumberGenerator.GetBytes(3)).ToLowerInvariant()}";

        lock (_gate)
        {
            if (_stopped) return Task.FromResult(false);
            _activeSyncReqId = reqId;
            _syncResponded = false;
            _triedTargets.Add(target.Uid);
        }

        var req = new SyncReqData(reqId, target.Uid, sinceTs, SyncMaxItems);
        _sender.Enqueue(ProtocolConstants.Version, PacketKinds.SyncReq, _myUid, now, req, SendPriority.Normal);

        lock (_gate)
        {
            if (!_stopped)
            {
                _syncRetryTimer?.Dispose();
                _syncRetryTimer = new Timer(_ => OnSyncRetryTimeout(), null, _syncTimeoutMs, Timeout.Infinite);
            }
        }
        return Task.FromResult(true);
    }

    private void SendPresenceHeartbeatSafe()
    {
        try
        {
            SendPresenceHeartbeat();
        }
        catch
        {
            // ignore timer callback exception
        }
    }

    private void PruneExpiredPeersSafe()
    {
        try
        {
            PruneExpiredPeers();
        }
        catch
        {
            // ignore timer callback exception
        }
    }

    private void FireAndForgetTriggerSync()
    {
        _ = RunTriggerSyncSafeAsync();
    }

    private async Task RunTriggerSyncSafeAsync()
    {
        try
        {
            await TriggerHistorySyncAsync().ConfigureAwait(false);
        }
        catch
        {
            // ignore background sync trigger failure
        }
    }

    private void OnSyncRetryTimeout()
    {
        bool shouldRetry;
        lock (_gate)
        {
            shouldRetry = !_stopped && !_syncResponded && _retryCount < SyncMaxRetries;
            if (shouldRetry)
            {
                _retryCount++;
            }
        }
        if (shouldRetry)
        {
            FireAndForgetTriggerSync();
        }
    }

    private void HandlePresence(DcPacket packet)
    {
        var d = _codec.DecodePayload<PresenceData>(packet.D);
        if (d is null || string.IsNullOrEmpty(d.Name)) return;

        var safeAvatar = Math.Clamp(d.Avatar, 0, ProtocolConstants.MaxAvatarId);
        var liveStream = string.IsNullOrWhiteSpace(d.LiveStream) ? null : d.LiveStream;

        IReadOnlyList<PeerPresence> snapshot;
        lock (_gate)
        {
            if (_stopped) return;
            _peers[packet.Uid] = new PeerPresence(
                Uid: packet.Uid,
                Name: d.Name,
                Avatar: safeAvatar,
                JoinedAt: d.JoinedAt,
                LiveStream: liveStream,
                LastSeenAt: _nowProvider());
            snapshot = GetPeersSnapshotLocked();
        }
        _callbacks.OnPeersChanged(snapshot);
    }

    private async Task HandleChatAsync(DcPacket packet)
    {
        var d = _codec.DecodePayload<ChatData>(packet.D);
        if (d is null || string.IsNullOrWhiteSpace(d.Id) || string.IsNullOrWhiteSpace(d.Type))
        {
            return;
        }
        if (d.Body.ValueKind != System.Text.Json.JsonValueKind.Object)
        {
            return;
        }

        var item = new ChatItem(
            Id: d.Id,
            Uid: packet.Uid,
            Ts: packet.Ts,
            Name: string.IsNullOrWhiteSpace(d.Name) ? "好友" : d.Name,
            Avatar: Math.Clamp(d.Avatar, 0, ProtocolConstants.MaxAvatarId),
            Type: d.Type,
            Body: d.Body.Clone());

        await _callbacks.OnIncomingChatAsync(item).ConfigureAwait(false);
    }

    private async Task HandleSyncReqAsync(DcPacket packet)
    {
        var req = _codec.DecodePayload<SyncReqData>(packet.D);
        if (req is null ||
            string.IsNullOrWhiteSpace(req.ReqId) ||
            !string.Equals(req.TargetUid, _myUid, StringComparison.Ordinal))
        {
            return;
        }

        var now = _nowProvider();
        var floorTs = now - (SyncWindowMs + SyncClockSkewMs);
        var effectiveSince = Math.Max(req.SinceTs, floorTs);
        var limit = Math.Clamp(req.Limit <= 0 ? SyncMaxItems : req.Limit, 1, SyncMaxItems);

        var items = await _callbacks.QueryLocalHistoryAsync(effectiveSince, limit).ConfigureAwait(false);
        if (_stopped) return;

        var batches = PackSyncBatches(req.ReqId, packet.Uid, items);
        foreach (var batch in batches)
        {
            _sender.Enqueue(
                ProtocolConstants.Version,
                PacketKinds.SyncRes,
                _myUid,
                now,
                batch,
                SendPriority.Low,
                SyncLowIntervalMs);
        }
    }

    private async Task HandleSyncResAsync(DcPacket packet)
    {
        var res = _codec.DecodePayload<SyncResData>(packet.D);
        if (res is null || !string.Equals(res.ToUid, _myUid, StringComparison.Ordinal))
        {
            return;
        }

        lock (_gate)
        {
            if (_stopped) return;
            if (_activeSyncReqId is not null && string.Equals(res.ReqId, _activeSyncReqId, StringComparison.Ordinal))
            {
                _syncResponded = true;
                _syncRetryTimer?.Dispose();
                _syncRetryTimer = null;
            }
        }

        if (res.Items is { Count: > 0 })
        {
            var sanitized = new List<ChatItem>(res.Items.Count);
            foreach (var raw in res.Items)
            {
                if (raw is null ||
                    string.IsNullOrWhiteSpace(raw.Id) ||
                    string.IsNullOrWhiteSpace(raw.Uid) ||
                    string.IsNullOrWhiteSpace(raw.Type) ||
                    raw.Body.ValueKind != System.Text.Json.JsonValueKind.Object)
                {
                    continue;
                }

                sanitized.Add(new ChatItem(
                    Id: raw.Id,
                    Uid: raw.Uid,
                    Ts: raw.Ts,
                    Name: string.IsNullOrWhiteSpace(raw.Name) ? "好友" : raw.Name,
                    Avatar: Math.Clamp(raw.Avatar, 0, ProtocolConstants.MaxAvatarId),
                    Type: raw.Type,
                    Body: raw.Body.Clone()));
            }

            if (sanitized.Count > 0)
            {
                await _callbacks.OnSyncedMessagesAsync(sanitized).ConfigureAwait(false);
            }
        }
    }

    public IReadOnlyList<SyncResData> PackSyncBatches(string reqId, string toUid, IReadOnlyList<ChatItem> items)
    {
        var now = _nowProvider();
        if (items.Count == 0)
        {
            return [new SyncResData(reqId, toUid, 1, 1, [])];
        }

        var rawBatches = new List<List<ChatItem>>();
        var current = new List<ChatItem>();

        foreach (var item in items)
        {
            var candidate = new List<ChatItem>(current.Count + 1);
            candidate.AddRange(current);
            candidate.Add(item);

            var probe = new SyncResData(reqId, toUid, 100, 100, candidate);
            var encodedLen = _codec.Encode(ProtocolConstants.Version, PacketKinds.SyncRes, _myUid, now, probe).Length;
            if (encodedLen <= MessageValidator.MaxSyncBatchUtf8Bytes)
            {
                current = candidate;
            }
            else
            {
                if (current.Count > 0)
                {
                    rawBatches.Add(current);
                    current = [];
                }

                var singleList = new List<ChatItem> { item };
                var singleProbe = new SyncResData(reqId, toUid, 100, 100, singleList);
                var singleLen = _codec.Encode(ProtocolConstants.Version, PacketKinds.SyncRes, _myUid, now, singleProbe).Length;
                if (singleLen <= MessageValidator.MaxSyncBatchUtf8Bytes)
                {
                    current = singleList;
                }
                else if (singleLen <= MessageValidator.MaxPacketUtf8Bytes)
                {
                    rawBatches.Add(singleList);
                }
            }
        }

        if (current.Count > 0)
        {
            rawBatches.Add(current);
        }

        if (rawBatches.Count == 0)
        {
            return [new SyncResData(reqId, toUid, 1, 1, [])];
        }

        var total = rawBatches.Count;
        var result = new List<SyncResData>(total);
        for (var i = 0; i < total; i++)
        {
            result.Add(new SyncResData(reqId, toUid, i + 1, total, rawBatches[i]));
        }
        return result;
    }

    private IReadOnlyList<PeerPresence> GetPeersSnapshotLocked()
    {
        var list = _peers.Values.ToList();
        list.Sort(static (a, b) =>
        {
            var cmp = a.JoinedAt.CompareTo(b.JoinedAt);
            return cmp != 0 ? cmp : string.CompareOrdinal(a.Uid, b.Uid);
        });
        return list;
    }

    private PeerPresence? SelectNextSyncTargetLocked(ISet<string> excludeUids)
    {
        foreach (var peer in GetPeersSnapshotLocked())
        {
            if (!excludeUids.Contains(peer.Uid))
            {
                return peer;
            }
        }
        return null;
    }

    public void Dispose()
    {
        lock (_gate)
        {
            if (_disposed) return;
            _disposed = true;
        }
        Stop();
    }
}
