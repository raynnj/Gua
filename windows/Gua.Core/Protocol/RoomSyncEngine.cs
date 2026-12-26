namespace Gua.Core.Protocol;

public sealed record PeerPresence(
    string Uid,
    string Name,
    int Avatar,
    long JoinedAt,
    string? LiveStream);

public interface IRoomSyncCallbacks
{
    PresenceData GetSelfPresence();
    Task OnIncomingChatAsync(ChatItem item);
    void OnPeersChanged(IReadOnlyList<PeerPresence> peers, long peersRevision);
}

/// <summary>
/// 端对端在线状态与实时聊天分发引擎（100% 对齐 specs/protocol.md）：
/// - 单一 3 秒定时心跳（不做额外改名/开播补发）
/// - 超 10 秒无心跳（基于单调时钟）或收到离线回调即清理在线与直播状态
/// - 心跳业务字段未变化时仅续期活跃时间，不触发冗余 UI 刷新
/// - 实时 chat 报文直接回调上层纯内存渲染，未知 k 报文静默忽略
/// - 每次在线列表变化附带单调递增 peersRevision，防止 UI 乱序覆盖
/// </summary>
public sealed class RoomSyncEngine : IDisposable
{
    public const int PresenceIntervalMs = 3_000;
    public const int PeerTimeoutMs = 10_000;

    private readonly string _myUid;
    private readonly DataChannelSender _sender;
    private readonly IPacketCodec _codec;
    private readonly IRoomSyncCallbacks _callbacks;
    private readonly Func<long> _nowProvider;
    private readonly Func<long> _monotonicNowProvider;

    private readonly object _gate = new();
    private readonly Dictionary<string, PeerPresence> _peers = new(StringComparer.Ordinal);
    private readonly Dictionary<string, long> _peerLastSeenMonotonicMs = new(StringComparer.Ordinal);

    private Timer? _presenceTimer;
    private Timer? _pruneTimer;
    private long _peersRevision;
    private volatile bool _stopped = true;
    private bool _disposed;

    public RoomSyncEngine(
        string myUid,
        DataChannelSender sender,
        IPacketCodec codec,
        IRoomSyncCallbacks callbacks,
        Func<long>? nowProvider = null,
        Func<long>? monotonicNowProvider = null)
    {
        _myUid = myUid;
        _sender = sender;
        _codec = codec;
        _callbacks = callbacks;
        _nowProvider = nowProvider ?? (() => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
        _monotonicNowProvider = monotonicNowProvider ?? (() => Environment.TickCount64);
    }

    public void Start()
    {
        Stop();
        lock (_gate)
        {
            if (_disposed) return;
            _stopped = false;
            _presenceTimer = new Timer(_ => SendPresenceHeartbeatSafe(), null, 0, PresenceIntervalMs);
            _pruneTimer = new Timer(_ => PruneExpiredPeersSafe(), null, 2000, 2000);
        }
    }

    public void Stop()
    {
        lock (_gate)
        {
            _stopped = true;
            _presenceTimer?.Dispose();
            _pruneTimer?.Dispose();
            _presenceTimer = null;
            _pruneTimer = null;
            _peers.Clear();
            _peerLastSeenMonotonicMs.Clear();
            _peersRevision++;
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
        long revision = 0;
        lock (_gate)
        {
            if (_stopped) return;
            _peerLastSeenMonotonicMs.Remove(uid);
            if (_peers.Remove(uid))
            {
                revision = ++_peersRevision;
                snapshot = GetPeersSnapshotLocked();
            }
        }
        if (snapshot is not null)
        {
            _callbacks.OnPeersChanged(snapshot, revision);
        }
    }

    public void PruneExpiredPeers()
    {
        IReadOnlyList<PeerPresence>? snapshot = null;
        long revision = 0;
        lock (_gate)
        {
            if (_stopped) return;
            var nowMono = _monotonicNowProvider();
            List<string>? expired = null;
            foreach (var kv in _peerLastSeenMonotonicMs)
            {
                if (nowMono - kv.Value > PeerTimeoutMs)
                {
                    expired ??= [];
                    expired.Add(kv.Key);
                }
            }
            if (expired is not null)
            {
                foreach (var uid in expired)
                {
                    _peerLastSeenMonotonicMs.Remove(uid);
                    _peers.Remove(uid);
                }
                revision = ++_peersRevision;
                snapshot = GetPeersSnapshotLocked();
            }
        }
        if (snapshot is not null)
        {
            _callbacks.OnPeersChanged(snapshot, revision);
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
            default:
                // 未知报文类型静默忽略，保持前向兼容
                break;
        }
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

    private void HandlePresence(DcPacket packet)
    {
        var d = _codec.DecodePayload<PresenceData>(packet.D);
        if (d is null || string.IsNullOrEmpty(d.Name)) return;

        var safeAvatar = Math.Clamp(d.Avatar, 0, ProtocolConstants.MaxAvatarId);
        var liveStream = string.IsNullOrWhiteSpace(d.LiveStream) ? null : d.LiveStream;

        var nextPeer = new PeerPresence(
            Uid: packet.Uid,
            Name: d.Name,
            Avatar: safeAvatar,
            JoinedAt: d.JoinedAt,
            LiveStream: liveStream);

        IReadOnlyList<PeerPresence>? snapshot = null;
        long revision = 0;
        lock (_gate)
        {
            if (_stopped) return;
            _peerLastSeenMonotonicMs[packet.Uid] = _monotonicNowProvider();
            if (!_peers.TryGetValue(packet.Uid, out var existing) || existing != nextPeer)
            {
                _peers[packet.Uid] = nextPeer;
                revision = ++_peersRevision;
                snapshot = GetPeersSnapshotLocked();
            }
        }
        if (snapshot is not null)
        {
            _callbacks.OnPeersChanged(snapshot, revision);
        }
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
