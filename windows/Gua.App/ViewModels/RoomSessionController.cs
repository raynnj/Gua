using System.Collections.ObjectModel;
using Gua.Core.Assets;
using Gua.Core.Config;
using Gua.Core.Engines;
using Gua.Core.Media;
using Gua.Core.Protocol;
using Gua.Core.Signing;
using Gua.Core.Storage;
using Microsoft.UI.Dispatching;

namespace Gua.App.ViewModels;

public sealed record RoomMemberItem(
    string Uid,
    string Name,
    int AvatarId,
    string? LiveStream,
    bool IsSelf,
    bool IsSpeaking);

public sealed record BroadcastCredentials(
    ErtmpPushTarget Ertmp,
    string WhipUrl);

/// <summary>
/// 房内状态与音视频/消息协调器（供 LobbyView 与 RoomView 共享，所有 UI 回调统一调度至 WinUI DispatcherQueue）。
/// </summary>
public sealed class RoomSessionController : IDisposable
{
    private const int MaxVoiceJoinRetries = 3;
    private static readonly int[] VoiceRetryDelaysMs = [1000, 2000, 4000];
    private const float DefaultUnmuteLiveVolume = 0.05f;
    private const int ProfileSaveDebounceMs = 300;

    private readonly DispatcherQueue _dispatcher;
    private readonly CloudConfig _config;
    private readonly LocalMessageStore _store;
    private readonly IVoiceEngine _voice;
    private readonly ILiveStreamPlayer _livePlayer;
    private readonly OssUploader _oss;
    private readonly JsonPacketCodec _codec = new();

    private readonly object _dbQueueGate = new();
    private Task _dbWriteTail = Task.CompletedTask;
    private readonly object _profileSaveTimerGate = new();
    private Timer? _profileSaveDebounceTimer;

    private readonly object _liveQueueGate = new();
    private Task _liveOpTail = Task.CompletedTask;
    private int _liveSessionSeq;
    private int _runningLiveSeq;

    private DataChannelSender? _sender;
    private RoomSyncEngine? _syncEngine;
    private CancellationTokenSource? _uploadCts;
    private bool _uploadCancelRequested;
    private CancellationTokenSource? _voiceRetryCts;

    private string _roomId = string.Empty;
    private long _joinedAt;
    private long? _initialBaselineTs;
    private int _roomSessionSeq;
    private int _voiceSessionSeq;
    private int _voiceRetryAttempt;
    private bool _voiceTeardownInProgress;
    private bool _syncStarted;
    private bool _micMuted;
    private bool _deafened;
    private bool _isBroadcastingLive;
    private string? _watchingStream;
    private bool _liveMuted;
    private IReadOnlyList<PeerPresence> _peers = [];
    private IReadOnlyDictionary<string, bool> _speaking = new Dictionary<string, bool>();
    private readonly HashSet<string> _messageIds = new(StringComparer.Ordinal);
    private bool _disposed;

    public SharedAssetsCatalog Assets { get; }
    public UserProfile Profile { get; private set; }
    public string RoomId => _roomId;
    public bool IsInRoom => !string.IsNullOrEmpty(_roomId);
    public int CurrentSessionSeq => _roomSessionSeq;
    public bool IsUploadCancelRequested => _uploadCancelRequested;
    public bool MicMuted => _micMuted;
    public bool Deafened => _deafened;
    public bool IsBroadcastingLive => _isBroadcastingLive;
    public string? WatchingStream => _watchingStream;
    public float VoiceVolume => Profile.VoiceVolume;
    public float LiveVolume => Profile.LiveVolume;
    public bool LiveMuted => _liveMuted;
    public bool IsLiveConfigured => _config.IsLiveConfigured;
    public bool IsOssConfigured => _config.IsOssConfigured;
    public VoiceConnectionState ConnectionState { get; private set; } = VoiceConnectionState.Disconnected;
    public LivePlayerState LiveState { get; private set; } = LivePlayerState.Idle;
    public string? LiveErrorMessage { get; private set; }
    public string? StatusHint { get; private set; }

    public ObservableCollection<ChatItem> Messages { get; } = [];
    public ObservableCollection<RoomMemberItem> Members { get; } = [];

    public event Action? StateChanged;
    public event Action<string, string>? DanmakuArrived; // senderName, plainText (strictly type == "text")
    public event Action<UploadProgressInfo?>? UploadProgressChanged;
    public event Action<int, int>? LiveVideoSizeChanged;

    private sealed class SessionSyncCallbacks(RoomSessionController owner, int sessionSeq, string roomId) : IRoomSyncCallbacks
    {
        public PresenceData GetSelfPresence() => owner.GetSelfPresence();

        public Task<IReadOnlyList<ChatItem>> QueryLocalHistoryAsync(long sinceTs, int limit)
        {
            if (Volatile.Read(ref owner._roomSessionSeq) != sessionSeq || string.IsNullOrEmpty(roomId))
            {
                return Task.FromResult<IReadOnlyList<ChatItem>>(Array.Empty<ChatItem>());
            }
            return Task.Run(() =>
            {
                try
                {
                    return owner._store.QueryMessagesSince(roomId, sinceTs, limit);
                }
                catch
                {
                    return (IReadOnlyList<ChatItem>)Array.Empty<ChatItem>();
                }
            });
        }

        public Task<long?> GetLatestLocalTsAsync()
        {
            if (Volatile.Read(ref owner._roomSessionSeq) != sessionSeq || string.IsNullOrEmpty(roomId))
            {
                return Task.FromResult<long?>(null);
            }
            return Task.Run(() =>
            {
                try
                {
                    return owner._store.GetLatestMessageTimestamp(roomId);
                }
                catch
                {
                    return (long?)null;
                }
            });
        }

        public Task OnIncomingChatAsync(ChatItem item)
        {
            owner.RunOnUi(() => owner.PersistAndAppendMessages(sessionSeq, roomId, new[] { item }, emitDanmaku: true));
            return Task.CompletedTask;
        }

        public Task OnSyncedMessagesAsync(IReadOnlyList<ChatItem> items)
        {
            // 历史同步补齐的消息不触发实时弹幕轰炸
            owner.RunOnUi(() => owner.PersistAndAppendMessages(sessionSeq, roomId, items, emitDanmaku: false));
            return Task.CompletedTask;
        }

        public void OnPeersChanged(IReadOnlyList<PeerPresence> peers)
        {
            owner.RunOnUi(() => owner.ApplyPeersChanged(sessionSeq, peers));
        }
    }

    public RoomSessionController(
        DispatcherQueue dispatcher,
        CloudConfig config,
        LocalMessageStore store,
        SharedAssetsCatalog assets,
        IVoiceEngine voice,
        ILiveStreamPlayer livePlayer,
        OssUploader oss)
    {
        _dispatcher = dispatcher;
        _config = config;
        _store = store;
        Assets = assets;
        _voice = voice;
        _livePlayer = livePlayer;
        _oss = oss;
        Profile = _store.LoadOrCreateProfile();
        _liveMuted = Profile.LiveVolume <= 0f;

        _voice.ConnectionStateChanged += OnVoiceConnectionStateChanged;
        _voice.RemoteUserOffline += OnRemoteUserOffline;
        _voice.DataChannelMessageReceived += OnDataChannelReceived;
        _voice.SpeakingStatesChanged += OnSpeakingStatesChanged;

        _livePlayer.StateChanged += (state, msg) =>
        {
            var runningSeq = Volatile.Read(ref _runningLiveSeq);
            RunOnUi(() =>
            {
                if (runningSeq != Volatile.Read(ref _liveSessionSeq) || string.IsNullOrWhiteSpace(_watchingStream))
                {
                    return;
                }
                LiveState = state;
                LiveErrorMessage = state == LivePlayerState.Error ? msg : null;
                StateChanged?.Invoke();
            });
        };
        _livePlayer.VideoSizeChanged += (w, h) =>
        {
            var runningSeq = Volatile.Read(ref _runningLiveSeq);
            if (w > 0 && h > 0)
            {
                RunOnUi(() =>
                {
                    if (runningSeq != Volatile.Read(ref _liveSessionSeq) || string.IsNullOrWhiteSpace(_watchingStream))
                    {
                        return;
                    }
                    LiveVideoSizeChanged?.Invoke(w, h);
                });
            }
        };
    }

    public void UpdateProfile(string nickname, int avatarId, bool defaultMicOn)
    {
        var trimmedNick = nickname.Trim();
        if (trimmedNick.Length > 16) trimmedNick = trimmedNick[..16];
        Profile = Profile with
        {
            Nickname = trimmedNick,
            AvatarId = Math.Clamp(avatarId, 0, ProtocolConstants.MaxAvatarId),
            DefaultMicOn = defaultMicOn,
        };
        var snapshot = Profile;
        EnqueueDbWrite(() => _store.SaveProfile(snapshot));
        RebuildMembers();
        StateChanged?.Invoke();
    }

    public async Task EnterRoomAsync(string roomId, string nickname, int avatarId, bool defaultMicOn)
    {
        var cleanRoom = roomId.Trim();
        var cleanNick = string.IsNullOrWhiteSpace(nickname) ? "神秘好友" : nickname.Trim();
        UpdateProfile(cleanNick, avatarId, defaultMicOn);

        await LeaveRoomAsync();

        var sessionSeq = Interlocked.Increment(ref _roomSessionSeq);
        var voiceSeq = Interlocked.Increment(ref _voiceSessionSeq);
        _voiceRetryAttempt = 0;
        _syncStarted = false;
        _roomId = cleanRoom;
        _joinedAt = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        _initialBaselineTs = null;
        _micMuted = !defaultMicOn;
        _deafened = false;
        _isBroadcastingLive = false;
        _watchingStream = null;
        _peers = [];
        _speaking = new Dictionary<string, bool>();
        StatusHint = null;
        ConnectionState = VoiceConnectionState.Connecting;

        _messageIds.Clear();
        Messages.Clear();
        RebuildMembers();
        StateChanged?.Invoke();

        // 在后台一次性加载历史记录并快照 initialBaselineTs（早于任何实时 chat 到达）
        var (loadedMessages, baselineTs) = await Task.Run(() =>
        {
            try
            {
                var msgs = _store.LoadRoomMessages(cleanRoom);
                var latest = _store.GetLatestMessageTimestamp(cleanRoom);
                return (msgs, latest);
            }
            catch
            {
                return ((IReadOnlyList<ChatItem>)Array.Empty<ChatItem>(), (long?)null);
            }
        });

        if (Volatile.Read(ref _roomSessionSeq) != sessionSeq) return;

        _initialBaselineTs = baselineTs;
        foreach (var item in loadedMessages)
        {
            if (_messageIds.Add(item.Id))
            {
                Messages.Add(item);
            }
        }

        CreateVoiceSyncComponents(sessionSeq, cleanRoom);
        StateChanged?.Invoke();

        await StartVoiceJoinAttemptAsync(sessionSeq, voiceSeq, isRetry: false);
    }

    public async Task ReconnectVoiceAsync()
    {
        if (!IsInRoom) return;
        var sessionSeq = Volatile.Read(ref _roomSessionSeq);
        var targetRoom = _roomId;

        CancelVoiceRetryTimer();
        var voiceSeq = Interlocked.Increment(ref _voiceSessionSeq);
        _voiceRetryAttempt = 0;
        _syncStarted = false;

        // 刷新本地基线时间，重连后可补齐断线期间遗漏的 10 分钟内消息
        var latestTs = await Task.Run(() =>
        {
            try { return _store.GetLatestMessageTimestamp(targetRoom); }
            catch { return (long?)null; }
        });
        if (Volatile.Read(ref _roomSessionSeq) != sessionSeq || Volatile.Read(ref _voiceSessionSeq) != voiceSeq)
        {
            return;
        }
        _initialBaselineTs = latestTs;

        DisposeVoiceSyncComponents();
        CreateVoiceSyncComponents(sessionSeq, targetRoom);

        await StartVoiceJoinAttemptAsync(sessionSeq, voiceSeq, isRetry: false);
    }

    public async Task LeaveRoomAsync()
    {
        Interlocked.Increment(ref _roomSessionSeq);
        Interlocked.Increment(ref _voiceSessionSeq);
        CancelVoiceRetryTimer();
        _voiceRetryAttempt = 0;
        _syncStarted = false;
        CancelUpload();
        StopWatchingLive();

        DisposeVoiceSyncComponents();

        _voiceTeardownInProgress = true;
        try
        {
            await _voice.LeaveRoomAsync();
        }
        finally
        {
            _voiceTeardownInProgress = false;
        }

        _roomId = string.Empty;
        _initialBaselineTs = null;
        _isBroadcastingLive = false;
        _peers = [];
        _speaking = new Dictionary<string, bool>();
        _messageIds.Clear();
        Messages.Clear();
        Members.Clear();
        ConnectionState = VoiceConnectionState.Disconnected;
        StatusHint = null;
        StateChanged?.Invoke();
    }

    private void CreateVoiceSyncComponents(int sessionSeq, string roomId)
    {
        DisposeVoiceSyncComponents();
        _sender = new DataChannelSender(_codec, bytes => _voice.SendDataChannelMessage(bytes));
        _sender.Start();
        // 遵守 specs/protocol.md：等待入房成功回调后再启动心跳与历史同步
        _syncEngine = new RoomSyncEngine(Profile.Uid, _sender, _codec, new SessionSyncCallbacks(this, sessionSeq, roomId));
    }

    private void DisposeVoiceSyncComponents()
    {
        _syncStarted = false;
        _syncEngine?.Dispose();
        _syncEngine = null;
        _sender?.Dispose();
        _sender = null;
    }

    private async Task StartVoiceJoinAttemptAsync(int sessionSeq, int voiceSeq, bool isRetry)
    {
        if (Volatile.Read(ref _roomSessionSeq) != sessionSeq || Volatile.Read(ref _voiceSessionSeq) != voiceSeq || !IsInRoom)
        {
            return;
        }

        if (!_config.IsArtcConfigured)
        {
            await TeardownVoiceSessionOnlyAsync(sessionSeq, voiceSeq, "当前版本暂未开启语音服务");
            return;
        }

        if (!_voice.IsNativeAvailable)
        {
            await TeardownVoiceSessionOnlyAsync(sessionSeq, voiceSeq, "语音服务暂不可用，请稍后重试");
            return;
        }

        ConnectionState = isRetry ? VoiceConnectionState.Reconnecting : VoiceConnectionState.Connecting;
        StatusHint = isRetry ? "正在重连…" : "正在连接语音房间...";
        StateChanged?.Invoke();

        _voice.SetPlayoutVolume(Profile.VoiceVolume);
        await _voice.JoinRoomAsync(
            _config.ArtcAppId,
            _config.ArtcAppKey,
            _roomId,
            Profile.Uid,
            Profile.Nickname,
            !_micMuted);
    }

    private async Task HandleVoiceFailureAsync(int sessionSeq, int voiceSeq, string? hint)
    {
        if (Volatile.Read(ref _roomSessionSeq) != sessionSeq ||
            Volatile.Read(ref _voiceSessionSeq) != voiceSeq ||
            !IsInRoom ||
            _voiceTeardownInProgress)
        {
            return;
        }

        // 若底层语音引擎不可用，无需无意义退避重试，直接彻底释放并进入 Failed 状态
        if (!_voice.IsNativeAvailable || !_config.IsArtcConfigured)
        {
            await TeardownVoiceSessionOnlyAsync(sessionSeq, voiceSeq, hint);
            return;
        }

        if (_voiceRetryAttempt < MaxVoiceJoinRetries)
        {
            var delayMs = VoiceRetryDelaysMs[_voiceRetryAttempt];
            _voiceRetryAttempt++;

            // 清理本次失败的底层会话（不清空房间与消息）
            DisposeVoiceSyncComponents();
            _voiceTeardownInProgress = true;
            try
            {
                await _voice.LeaveRoomAsync();
            }
            catch
            {
                // ignore leave failure during retry
            }
            finally
            {
                _voiceTeardownInProgress = false;
            }

            if (Volatile.Read(ref _roomSessionSeq) != sessionSeq ||
                Volatile.Read(ref _voiceSessionSeq) != voiceSeq ||
                !IsInRoom)
            {
                return;
            }

            ConnectionState = VoiceConnectionState.Reconnecting;
            StatusHint = "正在重连…";
            StateChanged?.Invoke();

            CancelVoiceRetryTimer();
            var retryCts = new CancellationTokenSource();
            _voiceRetryCts = retryCts;

            try
            {
                await Task.Delay(delayMs, retryCts.Token);
            }
            catch (OperationCanceledException)
            {
                return;
            }

            if (Volatile.Read(ref _roomSessionSeq) != sessionSeq ||
                Volatile.Read(ref _voiceSessionSeq) != voiceSeq ||
                !IsInRoom)
            {
                return;
            }

            CreateVoiceSyncComponents(sessionSeq, _roomId);
            await StartVoiceJoinAttemptAsync(sessionSeq, voiceSeq, isRetry: true);
            return;
        }

        // 3 次重试均失败：彻底释放语音底层资源杜绝空跑计费，保留用户停留在房间页面
        await TeardownVoiceSessionOnlyAsync(sessionSeq, voiceSeq, null);
    }

    private async Task TeardownVoiceSessionOnlyAsync(int sessionSeq, int voiceSeq, string? statusHint)
    {
        CancelVoiceRetryTimer();
        DisposeVoiceSyncComponents();

        _voiceTeardownInProgress = true;
        try
        {
            await _voice.LeaveRoomAsync();
        }
        catch
        {
            // ignore teardown error
        }
        finally
        {
            _voiceTeardownInProgress = false;
        }

        if (Volatile.Read(ref _roomSessionSeq) != sessionSeq ||
            Volatile.Read(ref _voiceSessionSeq) != voiceSeq ||
            !IsInRoom)
        {
            return;
        }

        _peers = [];
        _speaking = new Dictionary<string, bool>();
        ConnectionState = VoiceConnectionState.Failed;
        StatusHint = statusHint;
        RebuildMembers();
        StateChanged?.Invoke();
    }

    private void CancelVoiceRetryTimer()
    {
        try { _voiceRetryCts?.Cancel(); } catch { /* ignore */ }
        _voiceRetryCts?.Dispose();
        _voiceRetryCts = null;
    }

    public void ToggleMic()
    {
        _micMuted = !_micMuted;
        _voice.SetMicMuted(_micMuted);
        RebuildMembers();
        StateChanged?.Invoke();
    }

    public void ToggleDeafen()
    {
        _deafened = !_deafened;
        _voice.SetDeafened(_deafened);
        StateChanged?.Invoke();
    }

    public void SetVoiceVolume(float volume)
    {
        var clamped = Math.Clamp(volume, 0f, 2.0f);
        Profile = Profile with { VoiceVolume = clamped };
        ScheduleDebouncedSaveProfile();
        _voice.SetPlayoutVolume(clamped);
        StateChanged?.Invoke();
    }

    public void SetLiveVolume(float volume)
    {
        var clamped = Math.Clamp(volume, 0f, 1.0f);
        Profile = Profile with { LiveVolume = clamped };
        _liveMuted = clamped <= 0f;
        ScheduleDebouncedSaveProfile();
        _livePlayer.SetVolume(clamped);
        _livePlayer.SetMuted(_liveMuted);
        StateChanged?.Invoke();
    }

    public void ToggleLiveMuted()
    {
        if (_liveMuted)
        {
            var restored = Profile.LiveVolume > 0f ? Profile.LiveVolume : DefaultUnmuteLiveVolume;
            Profile = Profile with { LiveVolume = restored };
            _liveMuted = false;
            ScheduleDebouncedSaveProfile();
            _livePlayer.SetVolume(restored);
            _livePlayer.SetMuted(false);
        }
        else
        {
            _liveMuted = true;
            _livePlayer.SetMuted(true);
        }
        StateChanged?.Invoke();
    }

    public void AttachLiveSurface(nint swapChainPanelUnknown) =>
        _livePlayer.AttachSwapChainPanel(swapChainPanelUnknown);

    public void ResizeLiveSurface(int width, int height) =>
        _livePlayer.ResizeSurface(width, height);

    public BroadcastCredentials? BuildFreshBroadcastCredentials()
    {
        if (!_config.IsLiveConfigured || string.IsNullOrWhiteSpace(Profile.Uid)) return null;
        var ts = DateTimeOffset.UtcNow.ToUnixTimeSeconds() + 3600;
        var ertmp = AliyunSigner.BuildErtmpPushTarget(
            _config.LivePushDomain,
            _config.LiveAppName,
            Profile.Uid,
            _config.LiveAuthKey,
            ts);
        var whip = AliyunSigner.BuildWhipPushUrl(
            _config.LivePushDomain,
            _config.LiveAppName,
            Profile.Uid,
            _config.LiveAuthKey,
            ts);
        return new BroadcastCredentials(ertmp, whip);
    }

    public BroadcastCredentials? GetOrCreateBroadcastCredentials() => BuildFreshBroadcastCredentials();

    public void ToggleBroadcastLive()
    {
        _isBroadcastingLive = !_isBroadcastingLive;
        if (!_isBroadcastingLive && string.Equals(_watchingStream, Profile.Uid, StringComparison.Ordinal))
        {
            StopWatchingLive();
        }
        // 遵守 specs/protocol.md：不做额外补发心跳，由 3 秒定时心跳自然同步 liveStream 状态
        RebuildMembers();
        StateChanged?.Invoke();
    }

    public void WatchMemberLive(RoomMemberItem member)
    {
        if (string.IsNullOrWhiteSpace(member.LiveStream)) return;
        if (string.Equals(_watchingStream, member.LiveStream, StringComparison.Ordinal) &&
            LiveState is LivePlayerState.Playing or LivePlayerState.Connecting or LivePlayerState.Reconnecting)
        {
            return;
        }
        if (!_config.IsLiveConfigured)
        {
            LiveErrorMessage = "当前版本暂未开启直播功能";
            StateChanged?.Invoke();
            return;
        }

        var liveSeq = Interlocked.Increment(ref _liveSessionSeq);
        _watchingStream = member.LiveStream;
        LiveErrorMessage = null;
        LiveState = LivePlayerState.Connecting;
        var playUrl = AliyunSigner.BuildRtsPlayUrl(
            _config.LivePlayDomain,
            _config.LiveAppName,
            member.LiveStream,
            _config.LiveAuthKey);
        var volume = Profile.LiveVolume;
        var muted = _liveMuted;

        // 放到串行后台队列执行（gua_rts_start 内部会 join 上一个解码线程），绝不阻塞 UI 线程
        EnqueueLiveOp(() =>
        {
            if (Volatile.Read(ref _liveSessionSeq) != liveSeq) return;
            Volatile.Write(ref _runningLiveSeq, liveSeq);
            _livePlayer.Start(playUrl, volume, muted);
        });
        StateChanged?.Invoke();
    }

    public void StopWatchingLive()
    {
        var wasActive = _watchingStream is not null || LiveState != LivePlayerState.Idle || LiveErrorMessage is not null;
        if (!wasActive) return;

        Interlocked.Increment(ref _liveSessionSeq);
        _watchingStream = null;
        LiveErrorMessage = null;
        LiveState = LivePlayerState.Idle;

        // 卸载到后台线程执行 gua_rts_stop（内部 worker_.join()），防止停播/切主播/退房冻结 WinUI 窗口
        EnqueueLiveOp(() => _livePlayer.Stop());
        StateChanged?.Invoke();
    }

    public string? GetWatchingHostName()
    {
        if (string.IsNullOrWhiteSpace(_watchingStream)) return null;
        return Members.FirstOrDefault(m => string.Equals(m.LiveStream, _watchingStream, StringComparison.Ordinal))?.Name
            ?? "好友直播";
    }

    public bool TrySendTextMessage(string text, out string? error)
    {
        error = null;
        if (!IsInRoom)
        {
            error = "尚未进入房间";
            return false;
        }

        var normalized = text.Replace("\r\n", "\n").Replace('\r', '\n');
        var trimmed = normalized.Trim();
        var check = MessageValidator.ValidateTextMessage(trimmed);
        if (!check.Ok)
        {
            error = check.Error == TextValidationError.TooLong
                ? $"消息超出长度限制（{check.ByteLength}/{MessageValidator.MaxTextUtf8Bytes} 字节）"
                : null;
            return false;
        }

        var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        var id = UlidGenerator.NewUlid(now);
        var bodyElem = _codec.SerializeToElement(new TextBody(trimmed));
        var chatData = new ChatData(id, Profile.Nickname, Profile.AvatarId, ChatTypes.Text, bodyElem);
        var item = new ChatItem(id, Profile.Uid, now, Profile.Nickname, Profile.AvatarId, ChatTypes.Text, bodyElem);

        if (_sender is not null && !_sender.Enqueue(ProtocolConstants.Version, PacketKinds.Chat, Profile.Uid, now, chatData, SendPriority.High))
        {
            error = "消息体积超限，请缩短后重发";
            return false;
        }

        PersistAndAppendMessages(Volatile.Read(ref _roomSessionSeq), _roomId, new[] { item }, emitDanmaku: true);
        return true;
    }

    public async Task SendFileAsync(string localFilePath, MediaMetadata? metadata = null)
    {
        if (!IsInRoom) return;
        var sessionSeq = Volatile.Read(ref _roomSessionSeq);
        var targetRoomId = _roomId;

        CancelUpload();
        var currentCts = new CancellationTokenSource();
        _uploadCts = currentCts;
        _uploadCancelRequested = false;

        var progress = new Progress<UploadProgressInfo>(p => RunOnUi(() =>
        {
            if (Volatile.Read(ref _roomSessionSeq) == sessionSeq && ReferenceEquals(_uploadCts, currentCts))
            {
                UploadProgressChanged?.Invoke(p);
            }
        }));
        try
        {
            var fileBody = await _oss.UploadFileAsync(_config, localFilePath, null, metadata, progress, currentCts.Token);
            if (Volatile.Read(ref _roomSessionSeq) != sessionSeq || !string.Equals(_roomId, targetRoomId, StringComparison.Ordinal))
            {
                return;
            }
            var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            var id = UlidGenerator.NewUlid(now);
            var fittedBody = MessageValidator.FitFileBodyToPacketLimit(fileBody, body =>
            {
                var probeElem = _codec.SerializeToElement(body);
                var probeData = new ChatData(id, Profile.Nickname, Profile.AvatarId, ChatTypes.File, probeElem);
                return _codec.Encode(ProtocolConstants.Version, PacketKinds.Chat, Profile.Uid, now, probeData).Length;
            });
            var bodyElem = _codec.SerializeToElement(fittedBody);
            var chatData = new ChatData(id, Profile.Nickname, Profile.AvatarId, ChatTypes.File, bodyElem);
            var item = new ChatItem(id, Profile.Uid, now, Profile.Nickname, Profile.AvatarId, ChatTypes.File, bodyElem);

            if (_sender is not null && !_sender.Enqueue(ProtocolConstants.Version, PacketKinds.Chat, Profile.Uid, now, chatData, SendPriority.High))
            {
                throw new InvalidOperationException("文件信息过长，未能发送到房间");
            }
            RunOnUi(() =>
            {
                if (Volatile.Read(ref _roomSessionSeq) == sessionSeq && string.Equals(_roomId, targetRoomId, StringComparison.Ordinal))
                {
                    PersistAndAppendMessages(sessionSeq, targetRoomId, new[] { item }, emitDanmaku: false);
                }
            });
        }
        finally
        {
            RunOnUi(() =>
            {
                if (ReferenceEquals(_uploadCts, currentCts))
                {
                    _uploadCts.Dispose();
                    _uploadCts = null;
                    if (Volatile.Read(ref _roomSessionSeq) == sessionSeq)
                    {
                        UploadProgressChanged?.Invoke(null);
                    }
                }
            });
        }
    }

    public void CancelUpload()
    {
        if (_uploadCts is not null)
        {
            _uploadCancelRequested = true;
            try { _uploadCts.Cancel(); } catch { /* ignore */ }
            _uploadCts.Dispose();
            _uploadCts = null;
        }
        UploadProgressChanged?.Invoke(null);
    }

    public string ResolveMediaUrl(string rawUrl) => _oss.ResolveSignedGetUrl(_config, rawUrl);

    public IReadOnlyList<AudioDeviceInfo> GetRecordingDevices() => _voice.GetRecordingDevices();
    public IReadOnlyList<AudioDeviceInfo> GetPlayoutDevices() => _voice.GetPlayoutDevices();
    public string? GetCurrentRecordingDeviceId() => _voice.GetCurrentRecordingDeviceId();
    public string? GetCurrentPlayoutDeviceId() => _voice.GetCurrentPlayoutDeviceId();
    public bool SetRecordingDevice(string deviceId) => _voice.SetRecordingDevice(deviceId);
    public bool SetPlayoutDevice(string deviceId) => _voice.SetPlayoutDevice(deviceId);

    private PresenceData GetSelfPresence() =>
        new(Profile.Nickname, Profile.AvatarId, _joinedAt, _isBroadcastingLive ? Profile.Uid : null);

    private void ApplyPeersChanged(int sessionSeq, IReadOnlyList<PeerPresence> peers)
    {
        if (Volatile.Read(ref _roomSessionSeq) != sessionSeq || !IsInRoom) return;
        _peers = peers;
        // 若当前正在观看的主播已停播或掉线，自动收起看播画面
        if (!string.IsNullOrWhiteSpace(_watchingStream) &&
            !string.Equals(_watchingStream, _isBroadcastingLive ? Profile.Uid : null, StringComparison.Ordinal) &&
            !peers.Any(p => string.Equals(p.LiveStream, _watchingStream, StringComparison.Ordinal)))
        {
            StopWatchingLive();
        }
        RebuildMembers();
        StateChanged?.Invoke();
    }

    private void OnVoiceConnectionStateChanged(VoiceConnectionState state, string? hint)
    {
        var sessionSeq = Volatile.Read(ref _roomSessionSeq);
        var voiceSeq = Volatile.Read(ref _voiceSessionSeq);
        RunOnUi(() =>
        {
            if (Volatile.Read(ref _roomSessionSeq) != sessionSeq ||
                Volatile.Read(ref _voiceSessionSeq) != voiceSeq ||
                !IsInRoom ||
                _voiceTeardownInProgress)
            {
                return;
            }

            switch (state)
            {
                case VoiceConnectionState.Connected:
                    CancelVoiceRetryTimer();
                    _voiceRetryAttempt = 0;
                    ConnectionState = VoiceConnectionState.Connected;
                    StatusHint = null;
                    if (!_syncStarted && _syncEngine is not null)
                    {
                        _syncStarted = true;
                        _syncEngine.Start(_initialBaselineTs);
                    }
                    StateChanged?.Invoke();
                    break;

                case VoiceConnectionState.Connecting:
                    ConnectionState = VoiceConnectionState.Connecting;
                    StatusHint = hint;
                    StateChanged?.Invoke();
                    break;

                case VoiceConnectionState.Reconnecting:
                    ConnectionState = VoiceConnectionState.Reconnecting;
                    StatusHint = "正在重连…";
                    StateChanged?.Invoke();
                    break;

                case VoiceConnectionState.Failed:
                    _ = HandleVoiceFailureSafeAsync(sessionSeq, voiceSeq, hint);
                    break;

                case VoiceConnectionState.Disconnected:
                    // 退房流程已主动管理状态，忽略内部 leave 触发的 Disconnected 防止覆盖 Reconnecting/Failed
                    break;
            }
        });
    }

    private async Task HandleVoiceFailureSafeAsync(int sessionSeq, int voiceSeq, string? hint)
    {
        try
        {
            await HandleVoiceFailureAsync(sessionSeq, voiceSeq, hint);
        }
        catch
        {
            // ignore background retry/teardown errors
        }
    }

    private void OnRemoteUserOffline(string uid) => _syncEngine?.OnRemoteUserOffline(uid);

    private void OnDataChannelReceived(string uid, byte[] data)
    {
        var engine = _syncEngine;
        if (engine is not null)
        {
            _ = ProcessRawPacketSafeAsync(engine, data);
        }
    }

    private static async Task ProcessRawPacketSafeAsync(RoomSyncEngine engine, byte[] data)
    {
        try
        {
            await engine.OnRawPacketAsync(data).ConfigureAwait(false);
        }
        catch
        {
            // ignore malformed packet dispatch errors
        }
    }

    private void OnSpeakingStatesChanged(IReadOnlyDictionary<string, bool> states)
    {
        var sessionSeq = Volatile.Read(ref _roomSessionSeq);
        RunOnUi(() =>
        {
            if (Volatile.Read(ref _roomSessionSeq) != sessionSeq || !IsInRoom) return;
            var changed = false;
            foreach (var member in Members)
            {
                var nextSpeaking = member.IsSelf
                    ? !_micMuted && states.TryGetValue(Profile.Uid, out var selfSpeak) && selfSpeak
                    : states.TryGetValue(member.Uid, out var peerSpeak) && peerSpeak;
                if (member.IsSpeaking != nextSpeaking)
                {
                    changed = true;
                    break;
                }
            }

            _speaking = states;
            if (!changed) return;

            RebuildMembers();
            StateChanged?.Invoke();
        });
    }

    private void PersistAndAppendMessages(int sessionSeq, string targetRoomId, IReadOnlyList<ChatItem> incoming, bool emitDanmaku)
    {
        if (Volatile.Read(ref _roomSessionSeq) != sessionSeq ||
            string.IsNullOrEmpty(targetRoomId) ||
            !string.Equals(_roomId, targetRoomId, StringComparison.Ordinal) ||
            incoming.Count == 0)
        {
            return;
        }

        var newlyAdded = new List<ChatItem>(incoming.Count);
        foreach (var item in incoming)
        {
            if (_messageIds.Add(item.Id))
            {
                newlyAdded.Add(item);
            }
        }

        if (newlyAdded.Count == 0) return;

        // 按 (ts ASC, id ASC) 增量插入内存列表并立刻刷新 UI
        var sorted = newlyAdded
            .OrderBy(m => m.Ts)
            .ThenBy(m => m.Id, StringComparer.Ordinal)
            .ToList();

        foreach (var item in sorted)
        {
            var insertIdx = Messages.Count;
            while (insertIdx > 0)
            {
                var prev = Messages[insertIdx - 1];
                if (prev.Ts < item.Ts || (prev.Ts == item.Ts && string.CompareOrdinal(prev.Id, item.Id) <= 0))
                {
                    break;
                }
                insertIdx--;
            }
            Messages.Insert(insertIdx, item);

            // 全屏弹幕层严格仅消费 type == "text"，忽略一切 file 消息（遵守 AGENTS.md）
            if (emitDanmaku && string.Equals(item.Type, ChatTypes.Text, StringComparison.Ordinal))
            {
                var textBody = item.TryGetTextBody();
                if (textBody is not null && !string.IsNullOrWhiteSpace(textBody.Text))
                {
                    DanmakuArrived?.Invoke(item.Name, textBody.Text);
                }
            }
        }

        // 后台单事务批量异步落盘，彻底解耦 UI 与 SQLite IO
        var roomForDb = targetRoomId;
        EnqueueDbWrite(() => _store.InsertMessages(roomForDb, sorted));

        StateChanged?.Invoke();
    }

    private void RebuildMembers()
    {
        Members.Clear();
        if (string.IsNullOrEmpty(_roomId)) return;

        Members.Add(new RoomMemberItem(
            Uid: Profile.Uid,
            Name: Profile.Nickname,
            AvatarId: Profile.AvatarId,
            LiveStream: _isBroadcastingLive ? Profile.Uid : null,
            IsSelf: true,
            IsSpeaking: !_micMuted && _speaking.TryGetValue(Profile.Uid, out var selfSpeak) && selfSpeak));

        foreach (var peer in _peers)
        {
            Members.Add(new RoomMemberItem(
                Uid: peer.Uid,
                Name: peer.Name,
                AvatarId: peer.Avatar,
                LiveStream: peer.LiveStream,
                IsSelf: false,
                IsSpeaking: _speaking.TryGetValue(peer.Uid, out var peerSpeak) && peerSpeak));
        }
    }

    private void ScheduleDebouncedSaveProfile()
    {
        var snapshot = Profile;
        lock (_profileSaveTimerGate)
        {
            if (_disposed) return;
            _profileSaveDebounceTimer?.Dispose();
            _profileSaveDebounceTimer = new Timer(_ =>
            {
                EnqueueDbWrite(() => _store.SaveProfile(snapshot));
            }, null, ProfileSaveDebounceMs, Timeout.Infinite);
        }
    }

    private void EnqueueDbWrite(Action work)
    {
        lock (_dbQueueGate)
        {
            if (_disposed) return;
            _dbWriteTail = _dbWriteTail.ContinueWith(_ =>
            {
                try { work(); } catch { /* ignore background db errors */ }
            }, TaskScheduler.Default);
        }
    }

    private void EnqueueLiveOp(Action work)
    {
        lock (_liveQueueGate)
        {
            if (_disposed) return;
            _liveOpTail = _liveOpTail.ContinueWith(_ =>
            {
                try { work(); } catch { /* ignore background live op errors */ }
            }, TaskScheduler.Default);
        }
    }

    private void RunOnUi(Action action)
    {
        if (_disposed) return;
        if (_dispatcher.HasThreadAccess) action();
        else _dispatcher.TryEnqueue(() =>
        {
            if (!_disposed) action();
        });
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;

        Interlocked.Increment(ref _roomSessionSeq);
        Interlocked.Increment(ref _voiceSessionSeq);
        Interlocked.Increment(ref _liveSessionSeq);

        lock (_profileSaveTimerGate)
        {
            _profileSaveDebounceTimer?.Dispose();
            _profileSaveDebounceTimer = null;
        }

        CancelVoiceRetryTimer();
        CancelUpload();
        _syncEngine?.Dispose();
        _sender?.Dispose();

        // 等待已排队的后台直播停止和数据库写任务短暂收尾
        Task liveTail;
        lock (_liveQueueGate) { liveTail = _liveOpTail; }
        try { liveTail.Wait(500); } catch { /* ignore */ }

        _livePlayer.Dispose();
        _voice.Dispose();

        Task dbTail;
        lock (_dbQueueGate) { dbTail = _dbWriteTail; }
        try { dbTail.Wait(500); } catch { /* ignore */ }

        _store.Dispose();
    }
}
