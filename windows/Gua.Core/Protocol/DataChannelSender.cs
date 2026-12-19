namespace Gua.Core.Protocol;

public enum SendPriority
{
    High = 0,   // chat
    Normal = 1, // presence, sync_req
    Low = 2,    // sync_res
}

/// <summary>
/// 单一优先级限速发送队列（遵守 specs/protocol.md）：
/// - 限速上限：20 KB/s、30 包/秒
/// - 优先级：chat (High) > presence / sync_req (Normal) > sync_res (Low)
/// - presence 在队列中仅保留最新一条，旧心跳自动覆盖丢弃
/// - Low 优先级支持最小间隔（50ms）防止 sync_res 突发拥塞
/// </summary>
public sealed class DataChannelSender : IDisposable
{
    public const int MaxBytesPerSecond = 20 * 1024;
    public const int MaxPacketsPerSecond = 30;

    private sealed record QueuedItem(string Kind, SendPriority Priority, byte[] Bytes, int MinIntervalMs);
    private readonly record struct SentRecord(long TimestampMs, int Bytes);

    private readonly IPacketCodec _codec;
    private readonly Func<byte[], bool> _transportSend;
    private readonly Func<long> _nowProvider;
    private readonly object _gate = new();
    private readonly List<QueuedItem>[] _queues = [[], [], []];
    private readonly Queue<SentRecord> _sentHistory = new();

    private Timer? _timer;
    private bool _running;
    private bool _disposed;
    private long _lastLowSendTs;

    public DataChannelSender(
        IPacketCodec codec,
        Func<byte[], bool> transportSend,
        Func<long>? nowProvider = null)
    {
        _codec = codec;
        _transportSend = transportSend;
        _nowProvider = nowProvider ?? (() => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
    }

    public void Start()
    {
        lock (_gate)
        {
            if (_disposed) return;
            _running = true;
            ScheduleLocked(0);
        }
    }

    public void Stop()
    {
        lock (_gate)
        {
            _running = false;
            _timer?.Dispose();
            _timer = null;
            foreach (var q in _queues) q.Clear();
            _sentHistory.Clear();
            _lastLowSendTs = 0;
        }
    }

    public bool Enqueue<TPayload>(
        int version,
        string kind,
        string uid,
        long ts,
        TPayload payload,
        SendPriority priority,
        int minIntervalMs = 0)
    {
        var bytes = _codec.Encode(version, kind, uid, ts, payload);
        return EnqueueEncoded(kind, bytes, priority, minIntervalMs);
    }

    public bool EnqueuePacket(DcPacket packet, SendPriority priority, int minIntervalMs = 0)
    {
        var bytes = _codec.EncodePacket(packet);
        return EnqueueEncoded(packet.K, bytes, priority, minIntervalMs);
    }

    public bool EnqueueEncoded(string kind, byte[] bytes, SendPriority priority, int minIntervalMs = 0)
    {
        if (bytes.Length == 0 || bytes.Length > MessageValidator.MaxPacketUtf8Bytes)
        {
            return false;
        }

        lock (_gate)
        {
            if (_disposed) return false;
            var q = _queues[(int)priority];
            if (string.Equals(kind, PacketKinds.Presence, StringComparison.Ordinal))
            {
                for (var i = q.Count - 1; i >= 0; i--)
                {
                    if (string.Equals(q[i].Kind, PacketKinds.Presence, StringComparison.Ordinal))
                    {
                        q.RemoveAt(i);
                    }
                }
            }

            q.Add(new QueuedItem(kind, priority, bytes, minIntervalMs));
            if (_running)
            {
                ScheduleLocked(0);
            }
            return true;
        }
    }

    /// <summary>
    /// 同步排空当前可发送的包（供单测与定时器循环共用）。
    /// </summary>
    public int DrainOnce()
    {
        var sentCount = 0;
        while (true)
        {
            QueuedItem? next;
            long now;
            lock (_gate)
            {
                now = _nowProvider();
                PruneWindowLocked(now);
                next = PeekNextLocked(now);
                if (next is null) break;

                var windowPackets = _sentHistory.Count;
                var windowBytes = 0;
                foreach (var rec in _sentHistory) windowBytes += rec.Bytes;
                if (windowPackets + 1 > MaxPacketsPerSecond || windowBytes + next.Bytes.Length > MaxBytesPerSecond)
                {
                    break;
                }

                _queues[(int)next.Priority].RemoveAt(0);
            }

            var ok = false;
            try
            {
                ok = _transportSend(next.Bytes);
            }
            catch
            {
                ok = false;
            }

            lock (_gate)
            {
                if (ok)
                {
                    _sentHistory.Enqueue(new SentRecord(now, next.Bytes.Length));
                    if (next.Priority == SendPriority.Low)
                    {
                        _lastLowSendTs = now;
                    }
                    sentCount++;
                }
                else
                {
                    _queues[(int)next.Priority].Insert(0, next);
                    break;
                }
            }
        }
        return sentCount;
    }

    public int PendingCount
    {
        get
        {
            lock (_gate)
            {
                return _queues[0].Count + _queues[1].Count + _queues[2].Count;
            }
        }
    }

    private QueuedItem? PeekNextLocked(long now)
    {
        if (_queues[(int)SendPriority.High].Count > 0) return _queues[(int)SendPriority.High][0];
        if (_queues[(int)SendPriority.Normal].Count > 0) return _queues[(int)SendPriority.Normal][0];
        if (_queues[(int)SendPriority.Low].Count > 0)
        {
            var lowItem = _queues[(int)SendPriority.Low][0];
            if (lowItem.MinIntervalMs > 0 && _lastLowSendTs > 0 && now - _lastLowSendTs < lowItem.MinIntervalMs)
            {
                return null;
            }
            return lowItem;
        }
        return null;
    }

    private void PruneWindowLocked(long now)
    {
        var cutoff = now - 1000;
        while (_sentHistory.Count > 0 && _sentHistory.Peek().TimestampMs < cutoff)
        {
            _sentHistory.Dequeue();
        }
    }

    private bool HasPendingLocked() =>
        _queues[0].Count > 0 || _queues[1].Count > 0 || _queues[2].Count > 0;

    private void ScheduleLocked(int delayMs)
    {
        if (!_running || _disposed || _timer is not null) return;
        _timer = new Timer(OnTimerTick, null, delayMs, Timeout.Infinite);
    }

    private void OnTimerTick(object? state)
    {
        lock (_gate)
        {
            _timer?.Dispose();
            _timer = null;
            if (!_running || _disposed) return;
        }

        DrainOnce();

        lock (_gate)
        {
            if (_running && !_disposed && HasPendingLocked())
            {
                ScheduleLocked(40);
            }
        }
    }

    public void Dispose()
    {
        lock (_gate)
        {
            if (_disposed) return;
            _disposed = true;
            _running = false;
            _timer?.Dispose();
            _timer = null;
            foreach (var q in _queues) q.Clear();
            _sentHistory.Clear();
        }
    }
}
