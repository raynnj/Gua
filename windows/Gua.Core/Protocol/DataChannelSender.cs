namespace Gua.Core.Protocol;

public enum SendPriority
{
    High = 0,   // chat
    Normal = 1, // presence
}

/// <summary>
/// 单一优先级限速发送队列（遵守 specs/protocol.md）：
/// - 限速上限：20 KB/s、30 包/秒
/// - 优先级：chat (High) > presence (Normal)
/// - presence 在队列中仅保留最新一条，旧心跳自动覆盖丢弃
/// - 任意时刻至多一个排空循环在执行（_draining 互斥 + _generation 代际号），严格保证发包有序与限速准确
/// - Stop() / Dispose() 后 Enqueue 立即返回 false
/// </summary>
public sealed class DataChannelSender : IDisposable
{
    public const int MaxBytesPerSecond = 20 * 1024;
    public const int MaxPacketsPerSecond = 30;
    public const int MaxQueueDepthPerPriority = 256;
    public const int FailureBackoffMs = 200;
    public const int MaxSendRetries = 3;
    private const int NormalDrainIntervalMs = 40;
    private const int MinRateLimitRetryMs = 10;

    private sealed record QueuedItem(string Kind, SendPriority Priority, byte[] Bytes, int Attempts = 0);
    private readonly record struct SentRecord(long TimestampMs, int Bytes);

    private readonly IPacketCodec _codec;
    private readonly Func<byte[], bool> _transportSend;
    private readonly Func<long> _nowProvider;
    private readonly object _gate = new();
    private readonly List<QueuedItem>[] _queues = [[], []];
    private readonly Queue<SentRecord> _sentHistory = new();

    private Timer? _timer;
    private bool _running;
    private bool _stopped;
    private bool _disposed;
    private bool _draining;
    private bool _drainRequestedWhileBusy;
    private int _generation;

    public DataChannelSender(
        IPacketCodec codec,
        Func<byte[], bool> transportSend,
        Func<long>? nowProvider = null)
    {
        _codec = codec;
        _transportSend = transportSend;
        _nowProvider = nowProvider ?? (() => Environment.TickCount64);
    }

    public void Start()
    {
        lock (_gate)
        {
            if (_disposed) return;
            if (_running) return;
            _stopped = false;
            _running = true;
            _generation++;
            if (HasPendingLocked())
            {
                if (_draining)
                {
                    _drainRequestedWhileBusy = true;
                }
                else
                {
                    ScheduleLocked(0);
                }
            }
        }
    }

    public void Stop()
    {
        lock (_gate)
        {
            _running = false;
            _stopped = true;
            _generation++;
            _drainRequestedWhileBusy = false;
            _timer?.Dispose();
            _timer = null;
            foreach (var q in _queues) q.Clear();
            _sentHistory.Clear();
        }
    }

    public bool Enqueue<TPayload>(
        int version,
        string kind,
        string uid,
        long ts,
        TPayload payload,
        SendPriority priority)
    {
        var bytes = _codec.Encode(version, kind, uid, ts, payload);
        return EnqueueEncoded(kind, bytes, priority);
    }

    public bool EnqueuePacket(DcPacket packet, SendPriority priority)
    {
        var bytes = _codec.EncodePacket(packet);
        return EnqueueEncoded(packet.K, bytes, priority);
    }

    public bool EnqueueEncoded(string kind, byte[] bytes, SendPriority priority)
    {
        if (bytes.Length == 0 || bytes.Length > MessageValidator.MaxPacketUtf8Bytes)
        {
            return false;
        }
        if (priority is not (SendPriority.High or SendPriority.Normal))
        {
            return false;
        }

        lock (_gate)
        {
            if (_disposed || _stopped) return false;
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

            if (q.Count >= MaxQueueDepthPerPriority)
            {
                return false;
            }

            q.Add(new QueuedItem(kind, priority, bytes));
            if (_running)
            {
                if (_draining)
                {
                    _drainRequestedWhileBusy = true;
                }
                else
                {
                    ScheduleLocked(0);
                }
            }
            return true;
        }
    }

    /// <summary>
    /// 同步排空当前可发送的包（供单测与定时器循环共用；若已有排空正在执行则直接返回 0 保证单消费者有序）。
    /// </summary>
    public int DrainOnce()
    {
        lock (_gate)
        {
            if (_disposed || _stopped || _draining)
            {
                return 0;
            }
            _draining = true;
            _drainRequestedWhileBusy = false;
        }

        return DrainWhileLockAcquired().SentCount;
    }

    private (int SentCount, bool TransportFailed) DrainWhileLockAcquired()
    {
        var sentCount = 0;
        var transportFailed = false;
        var nextDelayMs = 0;

        try
        {
            while (true)
            {
                QueuedItem? next;
                long now;
                int generation;
                bool wasRunning;
                lock (_gate)
                {
                    if (_disposed || _stopped) break;
                    now = _nowProvider();
                    PruneWindowLocked(now);
                    next = PeekNextLocked();
                    if (next is null) break;

                    var windowPackets = _sentHistory.Count;
                    var windowBytes = 0;
                    foreach (var rec in _sentHistory) windowBytes += rec.Bytes;
                    if (windowPackets + 1 > MaxPacketsPerSecond || windowBytes + next.Bytes.Length > MaxBytesPerSecond)
                    {
                        if (_sentHistory.Count > 0)
                        {
                            var oldest = _sentHistory.Peek().TimestampMs;
                            nextDelayMs = (int)Math.Clamp((oldest + 1001) - now, MinRateLimitRetryMs, NormalDrainIntervalMs);
                        }
                        else
                        {
                            nextDelayMs = NormalDrainIntervalMs;
                        }
                        break;
                    }

                    generation = _generation;
                    wasRunning = _running;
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
                        if (!_disposed && !_stopped && _generation == generation)
                        {
                            _sentHistory.Enqueue(new SentRecord(now, next.Bytes.Length));
                            sentCount++;
                        }
                    }
                    else
                    {
                        transportFailed = true;
                        nextDelayMs = FailureBackoffMs;
                        // presence 失败直接丢弃（3 秒后自动发最新心跳，避免旧心跳反超新心跳）；
                        // chat 仅在未达重试上限且会话代际匹配时放回队首，避免单包异常永久卡死队头
                        var isPresence = string.Equals(next.Kind, PacketKinds.Presence, StringComparison.Ordinal);
                        var nextAttempts = next.Attempts + 1;
                        if (!isPresence &&
                            nextAttempts < MaxSendRetries &&
                            !_disposed &&
                            !_stopped &&
                            _generation == generation &&
                            (!wasRunning || _running))
                        {
                            var q = _queues[(int)next.Priority];
                            if (q.Count < MaxQueueDepthPerPriority)
                            {
                                q.Insert(0, next with { Attempts = nextAttempts });
                            }
                        }
                        break;
                    }
                }
            }
        }
        finally
        {
            lock (_gate)
            {
                _draining = false;
                var requested = _drainRequestedWhileBusy;
                _drainRequestedWhileBusy = false;

                if (_running && !_disposed && !_stopped && HasPendingLocked())
                {
                    var delay = transportFailed
                        ? FailureBackoffMs
                        : (nextDelayMs > 0 ? nextDelayMs : (requested ? 0 : NormalDrainIntervalMs));
                    ScheduleLocked(delay);
                }
            }
        }

        return (sentCount, transportFailed);
    }

    public int PendingCount
    {
        get
        {
            lock (_gate)
            {
                return _queues[0].Count + _queues[1].Count;
            }
        }
    }

    private QueuedItem? PeekNextLocked()
    {
        if (_queues[(int)SendPriority.High].Count > 0) return _queues[(int)SendPriority.High][0];
        if (_queues[(int)SendPriority.Normal].Count > 0) return _queues[(int)SendPriority.Normal][0];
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

    private bool HasPendingLocked() => _queues[0].Count > 0 || _queues[1].Count > 0;

    private void ScheduleLocked(int delayMs)
    {
        if (!_running || _disposed || _stopped || _draining || _timer is not null) return;
        var gen = _generation;
        _timer = new Timer(OnTimerTick, gen, delayMs, Timeout.Infinite);
    }

    private void OnTimerTick(object? state)
    {
        var tickGen = state is int g ? g : -1;
        lock (_gate)
        {
            if (!_running || _disposed || _stopped || tickGen != _generation)
            {
                return;
            }
            _timer?.Dispose();
            _timer = null;
            if (_draining)
            {
                _drainRequestedWhileBusy = true;
                return;
            }
            _draining = true;
            _drainRequestedWhileBusy = false;
        }

        DrainWhileLockAcquired();
    }

    public void Dispose()
    {
        lock (_gate)
        {
            if (_disposed) return;
            _disposed = true;
            _running = false;
            _stopped = true;
            _generation++;
            _drainRequestedWhileBusy = false;
            _timer?.Dispose();
            _timer = null;
            foreach (var q in _queues) q.Clear();
            _sentHistory.Clear();
        }
    }
}
