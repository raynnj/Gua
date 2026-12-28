using System.Collections.ObjectModel;
using System.Text.Json;
using System.Text.Json.Nodes;
using Gua.Core.Assets;
using Gua.Core.Config;
using Gua.Core.Engines;
using Gua.Core.Media;
using Gua.Core.Network;
using Gua.Core.Protocol;
using Gua.Core.Storage;
using Microsoft.UI.Dispatching;

namespace Gua.App.ViewModels;

public enum RoomLifecycleState
{
    Idle = 0,
    Entering = 1,
    InRoom = 2,
    Leaving = 3,
}

public sealed record RoomMemberItem(
    string Uid,
    string Name,
    int AvatarId,
    string? LiveStream,
    bool IsSelf,
    bool IsSpeaking,
    bool InGame = false);

public sealed record ActiveSubRoomState(
    string Sid,
    string Gid,
    string GameName,
    string EntryPath,
    string HostUid,
    string Role,
    string Phase,
    bool SfxMuted = false);

public sealed record BroadcastCredentials(
    ErtmpPushTarget Ertmp,
    string WhipUrl);

/// <summary>
/// 房内状态与音视频/消息协调器（供 LobbyView 与 RoomView 共享，所有 UI 回调统一调度至 WinUI DispatcherQueue）。
/// 遵守方案 A 架构：聊天消息纯内存实时收发、退房清空；仅持久化轻量用户配置（UserProfileStore）。
/// </summary>
public sealed class RoomSessionController : IDisposable
{
    private const int MaxVoiceJoinRetries = 3;
    private static readonly int[] VoiceRetryDelaysMs = [1000, 2000, 4000];
    private const float DefaultUnmuteLiveVolume = 0.05f;
    private const int ProfileSaveDebounceMs = 300;
    private static readonly TimeSpan LeaveVoiceCleanupTimeout = TimeSpan.FromSeconds(5);

    private readonly DispatcherQueue _dispatcher;
    private readonly CloudConfig _config;
    private readonly UserProfileStore _store;
    private readonly IVoiceEngine _voice;
    private readonly ILiveStreamPlayer _livePlayer;
    private readonly OssUploader _oss;
    private readonly EdgeApiClient _edgeApi;
    private readonly JsonPacketCodec _codec = new();

    private readonly object _profileWriteGate = new();
    private Task _profileWriteTail = Task.CompletedTask;
    private readonly object _profileSaveTimerGate = new();
    private Timer? _profileSaveDebounceTimer;
    private bool _hasPendingDebouncedProfileSave;

    private int _liveSessionSeq;
    private int _runningLiveSeq;

    private volatile UserProfile _profile;
    private DataChannelSender? _sender;
    private RoomSyncEngine? _syncEngine;
    private CancellationTokenSource? _uploadCts;
    private int _uploadSeq;
    private bool _uploadInProgress;
    private volatile bool _uploadCancelRequested;
    private CancellationTokenSource? _voiceRetryCts;
    private CancellationTokenSource? _livePlayCts;
    private CancellationTokenSource? _liveReconcileCts;

    private string _roomId = string.Empty;
    private long _joinedAt;
    private int _roomSessionSeq;
    private int _voiceSessionSeq;
    private int _voiceRetryAttempt;
    private int _voiceTeardownCount;
    private int _voiceFailureHandlingOwnerSeq;
    private long _lastAppliedPeersRevision;
    private long _liveReconcileGraceUntilMs;
    private bool _micMuted;
    private bool _deafened;
    private volatile bool _isBroadcastingLive;
    private string? _watchingStream;
    private bool _liveMuted;
    private IReadOnlyList<PeerPresence> _peers = [];
    private IReadOnlyDictionary<string, bool> _speaking = new Dictionary<string, bool>();
    private readonly HashSet<string> _messageIds = new(StringComparer.Ordinal);
    private volatile PresenceGameData? _selfGamePresence;
    private ActiveSubRoomState? _activeSubRoom;
    private readonly List<ActiveGameTable> _activeGameTables = [];
    private readonly List<RoomMemberItem> _subRoomMembers = [];
    private readonly List<GameChatItem> _subRoomChatMessages = [];
    private readonly HashSet<string> _subRoomChatIds = new(StringComparer.Ordinal);
    private long _gameSendWindowStartMs;
    private int _gameSendCountInWindow;
    private volatile bool _disposed;

    public SharedAssetsCatalog Assets { get; }
    public UserProfile Profile => _profile;
    public string RoomId => _roomId;
    public RoomLifecycleState LifecycleState { get; private set; } = RoomLifecycleState.Idle;
    public bool IsInRoom => LifecycleState == RoomLifecycleState.InRoom;
    public int CurrentSessionSeq => Volatile.Read(ref _roomSessionSeq);
    public bool IsUploadCancelRequested => _uploadCancelRequested;
    public bool IsUploading => _uploadInProgress;
    public bool MicMuted => _micMuted;
    public bool Deafened => _deafened;
    public bool IsBroadcastingLive => _isBroadcastingLive;
    public string? WatchingStream => _watchingStream;
    public float VoiceVolume => _profile.VoiceVolume;
    public float LiveVolume => _profile.LiveVolume;
    public bool LiveMuted => _liveMuted;
    public bool IsLiveConfigured => _config.IsConfigured;
    public bool IsOssConfigured => _config.IsConfigured;
    public VoiceConnectionState ConnectionState { get; private set; } = VoiceConnectionState.Disconnected;
    public LivePlayerState LiveState { get; private set; } = LivePlayerState.Idle;
    public string? LiveErrorMessage { get; private set; }
    public string? StatusHint { get; private set; }
    public ActiveSubRoomState? ActiveSubRoom => _activeSubRoom;
    public IReadOnlyList<ActiveGameTable> ActiveGameTables => _activeGameTables;
    public IReadOnlyList<RoomMemberItem> SubRoomMembers => _subRoomMembers;
    public IReadOnlyList<GameChatItem> SubRoomChatMessages => _subRoomChatMessages;

    public ObservableCollection<ChatItem> Messages { get; } = [];
    public ObservableCollection<RoomMemberItem> Members { get; } = [];

    public event Action<RoomLifecycleState>? LifecycleStateChanged;
    public event Action? StateChanged;
    public event Action<string, string>? DanmakuArrived; // senderName, plainText (strictly type == "text")
    public event Action<UploadProgressInfo?>? UploadProgressChanged;
    public event Action<int, int>? LiveVideoSizeChanged;
    public event Action<string>? GameWebOutbound;

    private sealed class SessionSyncCallbacks(
        RoomSessionController owner,
        int sessionSeq,
        int voiceSeq,
        string roomId) : IRoomSyncCallbacks
    {
        public PresenceData GetSelfPresence() => owner.GetSelfPresence();

        public Task OnIncomingChatAsync(ChatItem item)
        {
            owner.PostToUi(() => owner.AppendMessages(sessionSeq, roomId, [item], emitDanmaku: true));
            return Task.CompletedTask;
        }

        public void OnPeersChanged(IReadOnlyList<PeerPresence> peers, long peersRevision)
        {
            owner.PostToUi(() => owner.ApplyPeersChanged(sessionSeq, voiceSeq, peers, peersRevision));
        }

        public Task OnIncomingGameAsync(string fromUid, long ts, GameData data)
        {
            owner.PostToUi(() => owner.HandleIncomingGamePacket(sessionSeq, voiceSeq, fromUid, ts, data));
            return Task.CompletedTask;
        }

        public void OnGamePresenceRev(string hostUid, string sid, int rev)
        {
            owner.PostToUi(() => owner.HandleGamePresenceRev(sessionSeq, voiceSeq, hostUid, sid, rev));
        }
    }

    public RoomSessionController(
        DispatcherQueue dispatcher,
        CloudConfig config,
        UserProfileStore store,
        SharedAssetsCatalog assets,
        IVoiceEngine voice,
        ILiveStreamPlayer livePlayer,
        OssUploader oss,
        EdgeApiClient? edgeApi = null)
    {
        _dispatcher = dispatcher;
        _config = config;
        _store = store;
        Assets = assets;
        _voice = voice;
        _livePlayer = livePlayer;
        _oss = oss;
        _edgeApi = edgeApi ?? new EdgeApiClient(config);
        _profile = _store.LoadOrCreateProfile();
        _liveMuted = _profile.LiveMuted || _profile.LiveVolume <= 0f;

        _voice.ConnectionStateChanged += OnVoiceConnectionStateChanged;
        _voice.RemoteUserOffline += OnRemoteUserOffline;
        _voice.DataChannelMessageReceived += OnDataChannelReceived;
        _voice.SpeakingStatesChanged += OnSpeakingStatesChanged;

        _livePlayer.StateChanged += (state, msg) =>
        {
            var runningSeq = Volatile.Read(ref _runningLiveSeq);
            if (runningSeq == 0) return;
            PostToUi(() =>
            {
                if (runningSeq != Volatile.Read(ref _liveSessionSeq) ||
                    LifecycleState != RoomLifecycleState.InRoom ||
                    string.IsNullOrWhiteSpace(_watchingStream))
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
            if (runningSeq == 0 || w <= 0 || h <= 0) return;
            PostToUi(() =>
            {
                if (runningSeq != Volatile.Read(ref _liveSessionSeq) ||
                    LifecycleState != RoomLifecycleState.InRoom ||
                    string.IsNullOrWhiteSpace(_watchingStream))
                {
                    return;
                }
                LiveVideoSizeChanged?.Invoke(w, h);
            });
        };
    }

    public void UpdateProfile(string nickname, int avatarId, bool defaultMicOn)
    {
        var trimmedNick = UserProfileStore.TruncateNicknameSafely(nickname);

        // 立即保存前取消挂起的防抖定时器，防止旧音量快照回写覆盖最新昵称/头像
        CancelDebouncedProfileSave();

        var updated = _profile with
        {
            Nickname = trimmedNick,
            AvatarId = Math.Clamp(avatarId, 0, ProtocolConstants.MaxAvatarId),
            DefaultMicOn = defaultMicOn,
        };
        _profile = updated;
        EnqueueProfileSave(updated);
        RebuildMembers();
        StateChanged?.Invoke();
    }

    public async Task<bool> EnterRoomAsync(string roomId, string nickname, int avatarId, bool defaultMicOn)
    {
        if (_disposed || LifecycleState != RoomLifecycleState.Idle)
        {
            return false;
        }

        var cleanRoom = roomId.Trim();
        if (string.IsNullOrWhiteSpace(cleanRoom))
        {
            return false;
        }
        var cleanNick = string.IsNullOrWhiteSpace(nickname) ? "神秘好友" : nickname.Trim();

        SetLifecycleState(RoomLifecycleState.Entering);
        try
        {
            UpdateProfile(cleanNick, avatarId, defaultMicOn);

            // 后台串行确保用户配置已落盘且原生语音/直播引擎完成初始化，准备完毕再进入房间页
            await WithTimeoutAsync(GetProfileWriteTail(), TimeSpan.FromSeconds(2));
            await WithTimeoutAsync(
                Task.WhenAll(_voice.EnsureInitializedAsync(), _livePlayer.EnsureInitializedAsync()),
                TimeSpan.FromSeconds(5));

            if (_disposed || LifecycleState != RoomLifecycleState.Entering)
            {
                return false;
            }

            var sessionSeq = Interlocked.Increment(ref _roomSessionSeq);
            var voiceSeq = Interlocked.Increment(ref _voiceSessionSeq);
            _voiceRetryAttempt = 0;
            _voiceFailureHandlingOwnerSeq = 0;
            _lastAppliedPeersRevision = 0;
            _liveReconcileGraceUntilMs = 0;
            _roomId = cleanRoom;
            Volatile.Write(ref _joinedAt, DateTimeOffset.UtcNow.ToUnixTimeMilliseconds());
            _micMuted = !defaultMicOn;
            _deafened = false;
            _isBroadcastingLive = false;
            _watchingStream = null;
            LiveState = LivePlayerState.Idle;
            LiveErrorMessage = null;
            _peers = [];
            _speaking = new Dictionary<string, bool>();
            ClearGameSubRoomState();
            StatusHint = "正在连接语音房间...";
            ConnectionState = VoiceConnectionState.Connecting;

            _messageIds.Clear();
            Messages.Clear();
            RebuildMembers();

            // 进房前立即创建并启动 _sender 与 _syncEngine，防止入房瞬间早到的 DataChannel 报文被静默丢弃
            CreateVoiceSyncComponents(sessionSeq, voiceSeq, cleanRoom);

            SetLifecycleState(RoomLifecycleState.InRoom);
            _ = StartVoiceJoinAttemptSafeAsync(sessionSeq, voiceSeq, isRetry: false);
            return true;
        }
        catch
        {
            if (!_disposed && LifecycleState == RoomLifecycleState.Entering)
            {
                SetLifecycleState(RoomLifecycleState.Idle);
            }
            return false;
        }
    }

    public async Task ReconnectVoiceAsync()
    {
        if (_disposed || LifecycleState != RoomLifecycleState.InRoom) return;
        var sessionSeq = Volatile.Read(ref _roomSessionSeq);
        var targetRoom = _roomId;

        CancelVoiceRetryTimer();
        CancelLiveReconcileTimer();
        var voiceSeq = Interlocked.Increment(ref _voiceSessionSeq);
        _voiceRetryAttempt = 0;
        _voiceFailureHandlingOwnerSeq = 0;
        _lastAppliedPeersRevision = 0;
        // 重连期间给予在线心跳恢复宽限期，不因初始空 peers 误关正在观看的直播
        _liveReconcileGraceUntilMs = Environment.TickCount64 + RoomSyncEngine.PeerTimeoutMs;

        DisposeVoiceSyncComponents();

        _voiceTeardownCount++;
        try
        {
            await WithTimeoutAsync(_voice.LeaveRoomAsync(), LeaveVoiceCleanupTimeout);
        }
        catch
        {
            // ignore leave error before reconnect
        }
        finally
        {
            _voiceTeardownCount--;
        }

        if (_disposed ||
            Volatile.Read(ref _roomSessionSeq) != sessionSeq ||
            Volatile.Read(ref _voiceSessionSeq) != voiceSeq ||
            LifecycleState != RoomLifecycleState.InRoom)
        {
            return;
        }

        CreateVoiceSyncComponents(sessionSeq, voiceSeq, targetRoom);
        await StartVoiceJoinAttemptAsync(sessionSeq, voiceSeq, isRetry: false);
    }

    public async Task LeaveRoomAsync()
    {
        if (LifecycleState is RoomLifecycleState.Idle or RoomLifecycleState.Leaving)
        {
            return;
        }

        // 退房前先向同桌发 leave/close 通知并清理子房间状态
        if (_activeSubRoom is not null)
        {
            SendGameLeaveOrClosePacket(_activeSubRoom);
            ClearGameSubRoomState();
        }

        SetLifecycleState(RoomLifecycleState.Leaving);

        Interlocked.Increment(ref _roomSessionSeq);
        Interlocked.Increment(ref _voiceSessionSeq);
        Interlocked.Increment(ref _liveSessionSeq);
        Interlocked.Increment(ref _uploadSeq);

        CancelVoiceRetryTimer();
        CancelLivePlayFetch();
        CancelLiveReconcileTimer();
        _voiceRetryAttempt = 0;
        _voiceFailureHandlingOwnerSeq = 0;
        CancelUpload();

        // 退房瞬间立刻静音并停播（WebView2 播放器为非阻塞指令，不会阻塞 UI 线程）
        _livePlayer.SetMuted(true);
        Volatile.Write(ref _runningLiveSeq, 0);
        _watchingStream = null;
        LiveErrorMessage = null;
        LiveState = LivePlayerState.Idle;
        _livePlayer.Stop();

        // 严格按序清理：sync.Stop() -> sender.Stop() -> voice.LeaveRoomAsync()
        DisposeVoiceSyncComponents();

        _voiceTeardownCount++;
        try
        {
            await WithTimeoutAsync(_voice.LeaveRoomAsync(), LeaveVoiceCleanupTimeout);
        }
        catch
        {
            // ignore teardown error
        }
        finally
        {
            _voiceTeardownCount--;
        }

        _roomId = string.Empty;
        _isBroadcastingLive = false;
        _peers = [];
        _lastAppliedPeersRevision = 0;
        _liveReconcileGraceUntilMs = 0;
        _speaking = new Dictionary<string, bool>();
        ClearGameSubRoomState();
        _messageIds.Clear();
        Messages.Clear();
        Members.Clear();
        ConnectionState = VoiceConnectionState.Disconnected;
        StatusHint = null;

        if (!_disposed)
        {
            SetLifecycleState(RoomLifecycleState.Idle);
        }
    }

    private void CreateVoiceSyncComponents(int sessionSeq, int voiceSeq, string roomId)
    {
        DisposeVoiceSyncComponents();
        var sender = new DataChannelSender(_codec, bytes => _voice.SendDataChannelMessage(bytes));
        sender.Start();
        var sync = new RoomSyncEngine(
            _profile.Uid,
            sender,
            _codec,
            new SessionSyncCallbacks(this, sessionSeq, voiceSeq, roomId));
        sync.Start();
        Volatile.Write(ref _sender, sender);
        Volatile.Write(ref _syncEngine, sync);
    }

    private void DisposeVoiceSyncComponents()
    {
        var sync = Interlocked.Exchange(ref _syncEngine, null);
        if (sync is not null)
        {
            sync.Stop();
            sync.Dispose();
        }
        var sender = Interlocked.Exchange(ref _sender, null);
        if (sender is not null)
        {
            sender.Stop();
            sender.Dispose();
        }
    }

    private async Task StartVoiceJoinAttemptSafeAsync(int sessionSeq, int voiceSeq, bool isRetry)
    {
        try
        {
            await StartVoiceJoinAttemptAsync(sessionSeq, voiceSeq, isRetry);
        }
        catch
        {
            // ignore unexpected voice join errors
        }
    }

    private async Task StartVoiceJoinAttemptAsync(int sessionSeq, int voiceSeq, bool isRetry)
    {
        if (_disposed ||
            Volatile.Read(ref _roomSessionSeq) != sessionSeq ||
            Volatile.Read(ref _voiceSessionSeq) != voiceSeq ||
            LifecycleState != RoomLifecycleState.InRoom)
        {
            return;
        }

        if (!_config.IsConfigured)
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

        var uidForToken = _profile.Uid;
        string base64Token;
        try
        {
            base64Token = await _edgeApi.FetchArtcTokenAsync(_roomId, uidForToken);
        }
        catch
        {
            await HandleVoiceFailureAsync(sessionSeq, voiceSeq, "语音连接失败，请检查网络后重试");
            return;
        }

        if (_disposed ||
            Volatile.Read(ref _roomSessionSeq) != sessionSeq ||
            Volatile.Read(ref _voiceSessionSeq) != voiceSeq ||
            LifecycleState != RoomLifecycleState.InRoom)
        {
            return;
        }

        // 在 FetchArtcTokenAsync 挂起返回后再现读最新 _profile / 麦 / 闭耳状态
        var latestProfile = _profile;
        _voice.SetPlayoutVolume(latestProfile.VoiceVolume);
        await _voice.JoinRoomAsync(
            base64Token,
            _roomId,
            latestProfile.Uid,
            latestProfile.Nickname,
            !_micMuted,
            initialDeafened: _deafened);
    }

    private async Task HandleVoiceFailureAsync(int sessionSeq, int voiceSeq, string? hint)
    {
        if (_disposed ||
            Volatile.Read(ref _roomSessionSeq) != sessionSeq ||
            Volatile.Read(ref _voiceSessionSeq) != voiceSeq ||
            LifecycleState != RoomLifecycleState.InRoom ||
            _voiceTeardownCount > 0 ||
            _voiceFailureHandlingOwnerSeq != 0)
        {
            return;
        }

        // 立刻递增 _voiceSessionSeq 并以归属序列号加锁，避免旧任务 finally 误清新一轮重试的互斥状态
        var teardownVoiceSeq = Interlocked.Increment(ref _voiceSessionSeq);
        _voiceFailureHandlingOwnerSeq = teardownVoiceSeq;
        int? nextRetryVoiceSeq = null;
        try
        {
            CancelVoiceRetryTimer();
            CancelLiveReconcileTimer();

            // 若底层语音引擎不可用，无需无意义退避重试，直接彻底释放并进入 Failed 状态
            if (!_voice.IsNativeAvailable || !_config.IsConfigured)
            {
                await TeardownVoiceSessionOnlyAsync(sessionSeq, teardownVoiceSeq, hint);
                return;
            }

            if (_voiceRetryAttempt < MaxVoiceJoinRetries)
            {
                var delayMs = VoiceRetryDelaysMs[_voiceRetryAttempt];
                _voiceRetryAttempt++;
                _lastAppliedPeersRevision = 0;
                _liveReconcileGraceUntilMs = Environment.TickCount64 + delayMs + RoomSyncEngine.PeerTimeoutMs;

                // 清理本次失败的底层会话（不清空房间与消息，也不误关正在观看的直播）
                DisposeVoiceSyncComponents();
                _voiceTeardownCount++;
                try
                {
                    await WithTimeoutAsync(_voice.LeaveRoomAsync(), LeaveVoiceCleanupTimeout);
                }
                catch
                {
                    // ignore leave failure during retry
                }
                finally
                {
                    _voiceTeardownCount--;
                }

                if (_disposed ||
                    Volatile.Read(ref _roomSessionSeq) != sessionSeq ||
                    Volatile.Read(ref _voiceSessionSeq) != teardownVoiceSeq ||
                    LifecycleState != RoomLifecycleState.InRoom)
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

                if (_disposed ||
                    Volatile.Read(ref _roomSessionSeq) != sessionSeq ||
                    Volatile.Read(ref _voiceSessionSeq) != teardownVoiceSeq ||
                    LifecycleState != RoomLifecycleState.InRoom)
                {
                    return;
                }

                var retryVoiceSeq = Interlocked.Increment(ref _voiceSessionSeq);
                _lastAppliedPeersRevision = 0;
                _liveReconcileGraceUntilMs = Environment.TickCount64 + RoomSyncEngine.PeerTimeoutMs;
                CreateVoiceSyncComponents(sessionSeq, retryVoiceSeq, _roomId);
                nextRetryVoiceSeq = retryVoiceSeq;
                return;
            }

            // 3 次重试均失败：彻底释放语音底层资源杜绝空跑计费，保留用户停留在房间页面
            await TeardownVoiceSessionOnlyAsync(sessionSeq, teardownVoiceSeq, hint);
        }
        finally
        {
            if (_voiceFailureHandlingOwnerSeq == teardownVoiceSeq)
            {
                _voiceFailureHandlingOwnerSeq = 0;
            }
        }

        if (nextRetryVoiceSeq.HasValue)
        {
            await StartVoiceJoinAttemptAsync(sessionSeq, nextRetryVoiceSeq.Value, isRetry: true);
        }
    }

    private async Task TeardownVoiceSessionOnlyAsync(int sessionSeq, int voiceSeq, string? statusHint)
    {
        CancelVoiceRetryTimer();
        CancelLiveReconcileTimer();
        DisposeVoiceSyncComponents();

        _voiceTeardownCount++;
        try
        {
            await WithTimeoutAsync(_voice.LeaveRoomAsync(), LeaveVoiceCleanupTimeout);
        }
        catch
        {
            // ignore teardown error
        }
        finally
        {
            _voiceTeardownCount--;
        }

        if (_disposed ||
            Volatile.Read(ref _roomSessionSeq) != sessionSeq ||
            Volatile.Read(ref _voiceSessionSeq) != voiceSeq ||
            LifecycleState != RoomLifecycleState.InRoom)
        {
            return;
        }

        _peers = [];
        _lastAppliedPeersRevision = 0;
        _speaking = new Dictionary<string, bool>();
        ClearGameSubRoomState();
        ConnectionState = VoiceConnectionState.Failed;
        StatusHint = statusHint;
        RebuildMembers();
        StateChanged?.Invoke();
    }

    private void CancelVoiceRetryTimer()
    {
        var cts = _voiceRetryCts;
        _voiceRetryCts = null;
        if (cts is not null)
        {
            try { cts.Cancel(); } catch { /* ignore */ }
            cts.Dispose();
        }
    }

    public void ToggleMic()
    {
        if (LifecycleState != RoomLifecycleState.InRoom) return;
        _micMuted = !_micMuted;
        _voice.SetMicMuted(_micMuted);
        RebuildMembers();
        StateChanged?.Invoke();
    }

    public void ToggleDeafen()
    {
        if (LifecycleState != RoomLifecycleState.InRoom) return;
        _deafened = !_deafened;
        _voice.SetDeafened(_deafened);
        StateChanged?.Invoke();
    }

    public void SetVoiceVolume(float volume)
    {
        var clamped = Math.Clamp(volume, 0f, 2.0f);
        _profile = _profile with { VoiceVolume = clamped };
        ScheduleDebouncedSaveProfile();
        _voice.SetPlayoutVolume(clamped);
        StateChanged?.Invoke();
    }

    public void SetLiveVolume(float volume)
    {
        var clamped = Math.Clamp(volume, 0f, 1.0f);
        var muted = clamped <= 0f;
        _profile = _profile with { LiveVolume = clamped, LiveMuted = muted };
        _liveMuted = muted;
        ScheduleDebouncedSaveProfile();
        _livePlayer.SetVolume(clamped);
        _livePlayer.SetMuted(muted);
        StateChanged?.Invoke();
    }

    public void ToggleLiveMuted()
    {
        if (_liveMuted)
        {
            var restored = _profile.LiveVolume > 0f ? _profile.LiveVolume : DefaultUnmuteLiveVolume;
            _profile = _profile with { LiveVolume = restored, LiveMuted = false };
            _liveMuted = false;
            ScheduleDebouncedSaveProfile();
            _livePlayer.SetVolume(restored);
            _livePlayer.SetMuted(false);
        }
        else
        {
            _profile = _profile with { LiveMuted = true };
            _liveMuted = true;
            ScheduleDebouncedSaveProfile();
            _livePlayer.SetMuted(true);
        }
        StateChanged?.Invoke();
    }

    public async Task<BroadcastCredentials?> FetchFreshBroadcastCredentialsAsync(CancellationToken ct = default)
    {
        var profile = _profile;
        if (!_config.IsConfigured || string.IsNullOrWhiteSpace(profile.Uid)) return null;
        try
        {
            var resp = await _edgeApi.FetchLivePushCredentialsAsync(profile.Uid, ct);
            return new BroadcastCredentials(resp.Ertmp, resp.WhipUrl);
        }
        catch
        {
            return null;
        }
    }

    public void ToggleBroadcastLive()
    {
        if (LifecycleState != RoomLifecycleState.InRoom) return;
        _isBroadcastingLive = !_isBroadcastingLive;
        if (!_isBroadcastingLive && string.Equals(_watchingStream, _profile.Uid, StringComparison.Ordinal))
        {
            StopWatchingLive();
        }
        // 遵守 specs/protocol.md：不做额外补发心跳，由 3 秒定时心跳自然同步 liveStream 状态
        RebuildMembers();
        StateChanged?.Invoke();
    }

    public void WatchMemberLive(RoomMemberItem member)
    {
        if (LifecycleState != RoomLifecycleState.InRoom) return;
        if (string.IsNullOrWhiteSpace(member.LiveStream)) return;
        if (string.Equals(_watchingStream, member.LiveStream, StringComparison.Ordinal) &&
            LiveState is LivePlayerState.Playing or LivePlayerState.Connecting)
        {
            return;
        }
        StartWatchingStream(member.LiveStream);
    }

    public void RetryWatchingLive()
    {
        if (LifecycleState != RoomLifecycleState.InRoom) return;
        if (string.IsNullOrWhiteSpace(_watchingStream)) return;
        StartWatchingStream(_watchingStream);
    }

    private void StartWatchingStream(string streamName)
    {
        if (!_config.IsConfigured)
        {
            LiveErrorMessage = "当前版本暂未开启直播功能";
            LiveState = LivePlayerState.Error;
            StateChanged?.Invoke();
            return;
        }

        var sessionSeq = Volatile.Read(ref _roomSessionSeq);
        var liveSeq = Interlocked.Increment(ref _liveSessionSeq);
        Volatile.Write(ref _runningLiveSeq, 0);
        CancelLivePlayFetch();
        CancelLiveReconcileTimer();
        _livePlayer.Stop();
        _watchingStream = streamName;
        LiveErrorMessage = null;
        LiveState = LivePlayerState.Connecting;
        StateChanged?.Invoke();

        var cts = new CancellationTokenSource();
        _livePlayCts = cts;
        _ = StartLivePlaybackWithFetchedUrlAsync(sessionSeq, liveSeq, streamName, cts.Token);
    }

    private void CancelLivePlayFetch()
    {
        var cts = _livePlayCts;
        _livePlayCts = null;
        if (cts is not null)
        {
            try { cts.Cancel(); } catch { /* ignore */ }
            cts.Dispose();
        }
    }

    private async Task StartLivePlaybackWithFetchedUrlAsync(
        int sessionSeq,
        int liveSeq,
        string streamName,
        CancellationToken ct)
    {
        string playUrl;
        try
        {
            playUrl = await _edgeApi.FetchLivePlayUrlAsync(streamName, ct);
        }
        catch (OperationCanceledException) when (ct.IsCancellationRequested)
        {
            return;
        }
        catch
        {
            PostToUi(() =>
            {
                if (_disposed ||
                    Volatile.Read(ref _roomSessionSeq) != sessionSeq ||
                    Volatile.Read(ref _liveSessionSeq) != liveSeq)
                {
                    return;
                }
                LiveState = LivePlayerState.Error;
                LiveErrorMessage = "获取直播画面失败，请稍后重试";
                StateChanged?.Invoke();
            });
            return;
        }

        PostToUi(() =>
        {
            if (_disposed ||
                Volatile.Read(ref _roomSessionSeq) != sessionSeq ||
                Volatile.Read(ref _liveSessionSeq) != liveSeq)
            {
                return;
            }
            Volatile.Write(ref _runningLiveSeq, liveSeq);
            _livePlayer.Start(playUrl, _profile.LiveVolume, _liveMuted);
        });
    }

    public void StopWatchingLive()
    {
        var wasActive = _watchingStream is not null || LiveState != LivePlayerState.Idle || LiveErrorMessage is not null;
        if (!wasActive) return;

        Interlocked.Increment(ref _liveSessionSeq);
        Volatile.Write(ref _runningLiveSeq, 0);
        CancelLivePlayFetch();
        CancelLiveReconcileTimer();
        _watchingStream = null;
        LiveErrorMessage = null;
        LiveState = LivePlayerState.Idle;

        _livePlayer.SetMuted(true);
        _livePlayer.Stop();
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
        if (LifecycleState != RoomLifecycleState.InRoom)
        {
            error = "尚未进入房间";
            return false;
        }

        var sender = _sender;
        if (ConnectionState != VoiceConnectionState.Connected || sender is null)
        {
            error = ConnectionState == VoiceConnectionState.Reconnecting
                ? "正在重连，请稍后再发"
                : "当前未连接到房间，暂时无法发送消息";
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

        var profile = _profile;
        var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        var id = UlidGenerator.NewUlid(now);
        var bodyElem = _codec.SerializeToElement(new TextBody(trimmed));
        var chatData = new ChatData(id, profile.Nickname, profile.AvatarId, ChatTypes.Text, bodyElem);
        var item = new ChatItem(id, profile.Uid, now, profile.Nickname, profile.AvatarId, ChatTypes.Text, bodyElem);

        if (!sender.Enqueue(ProtocolConstants.Version, PacketKinds.Chat, profile.Uid, now, chatData, SendPriority.High))
        {
            error = "消息体积超限或发送队列繁忙，请稍后重试";
            return false;
        }

        AppendMessages(Volatile.Read(ref _roomSessionSeq), _roomId, [item], emitDanmaku: true);
        return true;
    }

    public async Task SendFileAsync(string localFilePath, MediaMetadata? metadata = null)
    {
        if (LifecycleState != RoomLifecycleState.InRoom) return;
        if (ConnectionState != VoiceConnectionState.Connected || _sender is null)
        {
            throw new InvalidOperationException("当前未连接到房间，暂时无法发送文件");
        }
        if (_uploadInProgress)
        {
            throw new InvalidOperationException("已有文件正在上传，请稍候");
        }

        var sessionSeq = Volatile.Read(ref _roomSessionSeq);
        var uploadSeq = Interlocked.Increment(ref _uploadSeq);
        var targetRoomId = _roomId;

        var currentCts = new CancellationTokenSource();
        _uploadInProgress = true;
        _uploadCts = currentCts;
        _uploadCancelRequested = false;

        var progress = new Progress<UploadProgressInfo>(p => PostToUi(() =>
        {
            if (Volatile.Read(ref _roomSessionSeq) == sessionSeq &&
                Volatile.Read(ref _uploadSeq) == uploadSeq &&
                ReferenceEquals(_uploadCts, currentCts) &&
                !_uploadCancelRequested)
            {
                UploadProgressChanged?.Invoke(p);
            }
        }));

        try
        {
            var fileBody = await _oss.UploadFileAsync(_config, localFilePath, null, metadata, progress, currentCts.Token);
            if (Volatile.Read(ref _roomSessionSeq) != sessionSeq ||
                Volatile.Read(ref _uploadSeq) != uploadSeq ||
                LifecycleState != RoomLifecycleState.InRoom ||
                !string.Equals(_roomId, targetRoomId, StringComparison.Ordinal))
            {
                return;
            }

            var sender = _sender;
            if (ConnectionState != VoiceConnectionState.Connected || sender is null)
            {
                throw new InvalidOperationException("当前未连接到房间，文件未能发送");
            }

            var profile = _profile;
            var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            var id = UlidGenerator.NewUlid(now);
            var fittedBody = MessageValidator.FitFileBodyToPacketLimit(fileBody, body =>
            {
                var probeElem = _codec.SerializeToElement(body);
                var probeData = new ChatData(id, profile.Nickname, profile.AvatarId, ChatTypes.File, probeElem);
                return _codec.Encode(ProtocolConstants.Version, PacketKinds.Chat, profile.Uid, now, probeData).Length;
            });
            var bodyElem = _codec.SerializeToElement(fittedBody);
            var chatData = new ChatData(id, profile.Nickname, profile.AvatarId, ChatTypes.File, bodyElem);
            var item = new ChatItem(id, profile.Uid, now, profile.Nickname, profile.AvatarId, ChatTypes.File, bodyElem);

            if (!sender.Enqueue(ProtocolConstants.Version, PacketKinds.Chat, profile.Uid, now, chatData, SendPriority.High))
            {
                throw new InvalidOperationException("文件信息过长，未能发送到房间");
            }

            RunOnUi(() =>
            {
                if (Volatile.Read(ref _roomSessionSeq) == sessionSeq &&
                    LifecycleState == RoomLifecycleState.InRoom &&
                    string.Equals(_roomId, targetRoomId, StringComparison.Ordinal))
                {
                    AppendMessages(sessionSeq, targetRoomId, [item], emitDanmaku: false);
                }
            });
        }
        finally
        {
            // 统一由 finally 释放 currentCts，避免 CancelUpload 提前 Dispose 导致 ObjectDisposedException
            var isCurrent = ReferenceEquals(_uploadCts, currentCts);
            if (isCurrent)
            {
                _uploadCts = null;
                _uploadInProgress = false;
            }
            currentCts.Dispose();

            if (isCurrent)
            {
                PostToUi(() =>
                {
                    if (Volatile.Read(ref _roomSessionSeq) == sessionSeq || LifecycleState != RoomLifecycleState.InRoom)
                    {
                        UploadProgressChanged?.Invoke(null);
                    }
                });
            }
        }
    }

    public void CancelUpload()
    {
        Interlocked.Increment(ref _uploadSeq);
        var cts = _uploadCts;
        if (cts is not null)
        {
            _uploadCancelRequested = true;
            try { cts.Cancel(); } catch { /* ignore */ }
        }
        RunOnUi(() => UploadProgressChanged?.Invoke(null));
    }

    public string ResolveMediaUrl(string rawUrl) => _oss.ResolveSignedGetUrl(_config, rawUrl);

    public IReadOnlyList<AudioDeviceInfo> GetRecordingDevices() => _voice.GetRecordingDevices();
    public IReadOnlyList<AudioDeviceInfo> GetPlayoutDevices() => _voice.GetPlayoutDevices();
    public string? GetCurrentRecordingDeviceId() => _voice.GetCurrentRecordingDeviceId();
    public string? GetCurrentPlayoutDeviceId() => _voice.GetCurrentPlayoutDeviceId();
    public bool SetRecordingDevice(string deviceId) => _voice.SetRecordingDevice(deviceId);
    public bool SetPlayoutDevice(string deviceId) => _voice.SetPlayoutDevice(deviceId);

    private PresenceData GetSelfPresence()
    {
        var profile = _profile;
        var joinedAt = Volatile.Read(ref _joinedAt);
        var liveStream = _isBroadcastingLive ? profile.Uid : null;
        return new PresenceData(profile.Nickname, profile.AvatarId, joinedAt, liveStream, _selfGamePresence);
    }

    private void ApplyPeersChanged(int sessionSeq, int voiceSeq, IReadOnlyList<PeerPresence> peers, long peersRevision)
    {
        if (Volatile.Read(ref _roomSessionSeq) != sessionSeq ||
            Volatile.Read(ref _voiceSessionSeq) != voiceSeq ||
            LifecycleState != RoomLifecycleState.InRoom)
        {
            return;
        }
        if (peersRevision <= _lastAppliedPeersRevision)
        {
            return;
        }
        _lastAppliedPeersRevision = peersRevision;
        _peers = peers;

        // 若当前正在观看的主播已停播或掉线，自动收起看播画面；
        // 但语音重连或重连宽限期内不因初始空 peers 误杀正在观看的直播（除非该主播显式上报停止直播）
        ReconcileWatchingHost(forceAfterGrace: false);

        RebuildMembers();
        StateChanged?.Invoke();
    }

    private void ReconcileWatchingHost(bool forceAfterGrace)
    {
        var selfLive = _isBroadcastingLive ? _profile.Uid : null;
        if (string.IsNullOrWhiteSpace(_watchingStream) ||
            string.Equals(_watchingStream, selfLive, StringComparison.Ordinal))
        {
            return;
        }
        if (ConnectionState != VoiceConnectionState.Connected)
        {
            return;
        }
        var nowMs = Environment.TickCount64;
        var inReconnectGrace = !forceAfterGrace && nowMs < _liveReconcileGraceUntilMs;
        if (inReconnectGrace)
        {
            var explicitlyStopped = _peers.Any(p =>
                string.Equals(p.Uid, _watchingStream, StringComparison.Ordinal) &&
                string.IsNullOrWhiteSpace(p.LiveStream));
            if (explicitlyStopped)
            {
                StopWatchingLive();
            }
        }
        else if (!_peers.Any(p => string.Equals(p.LiveStream, _watchingStream, StringComparison.Ordinal)))
        {
            StopWatchingLive();
        }
    }

    private void ScheduleLiveReconcileGraceTimer(int sessionSeq, int voiceSeq)
    {
        CancelLiveReconcileTimer();
        var selfLive = _isBroadcastingLive ? _profile.Uid : null;
        if (string.IsNullOrWhiteSpace(_watchingStream) ||
            string.Equals(_watchingStream, selfLive, StringComparison.Ordinal))
        {
            return;
        }
        var delayMs = Math.Max(500L, _liveReconcileGraceUntilMs - Environment.TickCount64);
        if (_liveReconcileGraceUntilMs <= 0)
        {
            delayMs = 5_000L;
            _liveReconcileGraceUntilMs = Environment.TickCount64 + delayMs;
        }
        var cts = new CancellationTokenSource();
        _liveReconcileCts = cts;
        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay((int)Math.Min(delayMs, 30_000L), cts.Token).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                return;
            }
            PostToUi(() =>
            {
                if (_disposed ||
                    Volatile.Read(ref _roomSessionSeq) != sessionSeq ||
                    Volatile.Read(ref _voiceSessionSeq) != voiceSeq ||
                    LifecycleState != RoomLifecycleState.InRoom ||
                    ConnectionState != VoiceConnectionState.Connected)
                {
                    return;
                }
                ReconcileWatchingHost(forceAfterGrace: true);
            });
        });
    }

    private void CancelLiveReconcileTimer()
    {
        var cts = _liveReconcileCts;
        _liveReconcileCts = null;
        if (cts is not null)
        {
            try { cts.Cancel(); } catch { /* ignore */ }
            cts.Dispose();
        }
    }

    private void OnVoiceConnectionStateChanged(VoiceConnectionState state, string? hint)
    {
        var sessionSeq = Volatile.Read(ref _roomSessionSeq);
        var voiceSeq = Volatile.Read(ref _voiceSessionSeq);
        PostToUi(() =>
        {
            if (Volatile.Read(ref _roomSessionSeq) != sessionSeq ||
                Volatile.Read(ref _voiceSessionSeq) != voiceSeq ||
                LifecycleState != RoomLifecycleState.InRoom ||
                _voiceTeardownCount > 0)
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
                    // 连上语音后全量重放当前最新麦/闭耳/音量状态，杜绝握手期间操作被旧快照覆盖
                    _voice.SetMicMuted(_micMuted);
                    _voice.SetPlayoutVolume(_profile.VoiceVolume);
                    _voice.SetDeafened(_deafened);
                    ApplyVoiceIsolation();
                    _syncEngine?.SendPresenceHeartbeat();
                    if (!string.IsNullOrWhiteSpace(_watchingStream))
                    {
                        var nowMs = Environment.TickCount64;
                        if (_liveReconcileGraceUntilMs < nowMs + 5_000L)
                        {
                            _liveReconcileGraceUntilMs = nowMs + 5_000L;
                        }
                        ScheduleLiveReconcileGraceTimer(sessionSeq, voiceSeq);
                    }
                    StateChanged?.Invoke();
                    break;

                case VoiceConnectionState.Connecting:
                    // 重试期间保持 Reconnecting，不被回退覆盖为 Connecting
                    if (ConnectionState != VoiceConnectionState.Reconnecting)
                    {
                        ConnectionState = VoiceConnectionState.Connecting;
                        StatusHint = hint;
                        StateChanged?.Invoke();
                    }
                    break;

                case VoiceConnectionState.Reconnecting:
                    CancelLiveReconcileTimer();
                    _liveReconcileGraceUntilMs = Environment.TickCount64 + RoomSyncEngine.PeerTimeoutMs;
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

    private void OnRemoteUserOffline(string uid)
    {
        Volatile.Read(ref _syncEngine)?.OnRemoteUserOffline(uid);
        var sessionSeq = Volatile.Read(ref _roomSessionSeq);
        PostToUi(() =>
        {
            if (Volatile.Read(ref _roomSessionSeq) != sessionSeq ||
                LifecycleState != RoomLifecycleState.InRoom ||
                _activeSubRoom is null)
            {
                return;
            }
            EmitToGameWeb("host_peer_offline", new JsonObject { ["uid"] = uid });
        });
    }

    private void OnDataChannelReceived(string uid, byte[] data)
    {
        var engine = Volatile.Read(ref _syncEngine);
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
        PostToUi(() =>
        {
            if (Volatile.Read(ref _roomSessionSeq) != sessionSeq || LifecycleState != RoomLifecycleState.InRoom) return;
            var profile = _profile;
            var changed = false;
            foreach (var member in Members)
            {
                var nextSpeaking = member.IsSelf
                    ? !_micMuted && states.TryGetValue(profile.Uid, out var selfSpeak) && selfSpeak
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

    private void AppendMessages(int sessionSeq, string targetRoomId, IReadOnlyList<ChatItem> incoming, bool emitDanmaku)
    {
        if (Volatile.Read(ref _roomSessionSeq) != sessionSeq ||
            LifecycleState != RoomLifecycleState.InRoom ||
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

        // 按 (ts ASC, id ASC) 增量插入纯内存列表并立刻刷新 UI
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

        StateChanged?.Invoke();
    }

    private void RebuildMembers()
    {
        Members.Clear();
        _activeGameTables.Clear();
        _subRoomMembers.Clear();
        if (string.IsNullOrEmpty(_roomId)) return;

        var profile = _profile;
        var activeSid = _activeSubRoom?.Sid;
        var selfMember = new RoomMemberItem(
            Uid: profile.Uid,
            Name: profile.Nickname,
            AvatarId: profile.AvatarId,
            LiveStream: _isBroadcastingLive ? profile.Uid : null,
            IsSelf: true,
            IsSpeaking: !_micMuted && _speaking.TryGetValue(profile.Uid, out var selfSpeak) && selfSpeak,
            InGame: activeSid is not null);
        Members.Add(selfMember);

        foreach (var peer in _peers)
        {
            Members.Add(new RoomMemberItem(
                Uid: peer.Uid,
                Name: peer.Name,
                AvatarId: peer.Avatar,
                LiveStream: peer.LiveStream,
                IsSelf: false,
                IsSpeaking: _speaking.TryGetValue(peer.Uid, out var peerSpeak) && peerSpeak,
                InGame: peer.Game is not null));
        }

        var tables = SharedAssetsCatalog.AggregateActiveTables(
            profile.Uid,
            profile.Nickname,
            profile.AvatarId,
            _selfGamePresence,
            _peers,
            Assets.Games);
        _activeGameTables.AddRange(tables);

        if (activeSid is not null)
        {
            _subRoomMembers.Add(selfMember);
            foreach (var peer in _peers)
            {
                if (string.Equals(peer.Game?.Sid, activeSid, StringComparison.Ordinal))
                {
                    _subRoomMembers.Add(new RoomMemberItem(
                        Uid: peer.Uid,
                        Name: peer.Name,
                        AvatarId: peer.Avatar,
                        LiveStream: null,
                        IsSelf: false,
                        IsSpeaking: _speaking.TryGetValue(peer.Uid, out var pSpeak) && pSpeak,
                        InGame: true));
                }
            }
        }

        ApplyVoiceIsolation();

        if (activeSid is not null)
        {
            var subUids = new JsonArray();
            foreach (var m in _subRoomMembers)
            {
                subUids.Add(m.Uid);
            }
            EmitToGameWeb("host_members", new JsonObject
            {
                ["members"] = BuildMembersJsonArray(),
                ["subRoomUids"] = subUids,
            });
        }
    }

    public void CreateGameSubRoom(GameManifestEntry game)
    {
        if (LifecycleState != RoomLifecycleState.InRoom || _activeSubRoom is not null) return;
        var profile = _profile;
        if (string.IsNullOrWhiteSpace(profile.Uid)) return;

        // 进入小游戏子房间前自动收起外层看播，避免直播与游戏音频混叠
        if (!string.IsNullOrWhiteSpace(_watchingStream))
        {
            StopWatchingLive();
        }

        var sid = $"g_{Guid.NewGuid():N}"[..10];
        _selfGamePresence = new PresenceGameData(
            Sid: sid,
            Gid: game.Id,
            Role: GameRoles.Host,
            Phase: GamePhases.Lobby,
            Rev: 1);
        _activeSubRoom = new ActiveSubRoomState(
            Sid: sid,
            Gid: game.Id,
            GameName: game.Name,
            EntryPath: game.Entry,
            HostUid: profile.Uid,
            Role: GameRoles.Host,
            Phase: GamePhases.Lobby,
            SfxMuted: false);
        _subRoomChatMessages.Clear();
        _subRoomChatIds.Clear();

        RebuildMembers();
        StateChanged?.Invoke();
    }

    public void JoinGameSubRoom(ActiveGameTable table)
    {
        if (LifecycleState != RoomLifecycleState.InRoom || _activeSubRoom is not null) return;
        var profile = _profile;
        if (string.IsNullOrWhiteSpace(profile.Uid)) return;
        var meta = Assets.GetGame(table.Gid);
        if (meta is null) return;

        if (!string.IsNullOrWhiteSpace(_watchingStream))
        {
            StopWatchingLive();
        }

        var initialRole = table.CanJoinAsPlayer ? GameRoles.Player : GameRoles.Spec;
        _selfGamePresence = new PresenceGameData(
            Sid: table.Sid,
            Gid: table.Gid,
            Role: initialRole,
            Phase: table.Phase,
            Rev: null);
        _activeSubRoom = new ActiveSubRoomState(
            Sid: table.Sid,
            Gid: table.Gid,
            GameName: meta.Name,
            EntryPath: meta.Entry,
            HostUid: table.HostUid,
            Role: initialRole,
            Phase: table.Phase,
            SfxMuted: false);
        _subRoomChatMessages.Clear();
        _subRoomChatIds.Clear();

        RebuildMembers();
        StateChanged?.Invoke();
    }

    public void LeaveGameSubRoom()
    {
        var active = _activeSubRoom;
        if (active is null) return;
        SendGameLeaveOrClosePacket(active);
        ClearGameSubRoomState();
        RebuildMembers();
        StateChanged?.Invoke();
    }

    public void ToggleGameSfxMuted()
    {
        var active = _activeSubRoom;
        if (active is null) return;
        var nextMuted = !active.SfxMuted;
        _activeSubRoom = active with { SfxMuted = nextMuted };
        EmitToGameWeb("host_sfx_muted", new JsonObject { ["muted"] = nextMuted });
        StateChanged?.Invoke();
    }

    public bool SendSubRoomChat(string rawText)
    {
        var active = _activeSubRoom;
        var sender = Volatile.Read(ref _sender);
        if (active is null || sender is null) return false;
        var trimmed = rawText.Trim();
        if (!MessageValidator.ValidateGameChatMessage(trimmed).Ok) return false;
        var profile = _profile;
        if (string.IsNullOrWhiteSpace(profile.Uid)) return false;

        var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        var msgId = $"gc_{Guid.NewGuid():N}"[..13];
        var payload = new GameChatPayload(msgId, profile.Nickname, profile.AvatarId, trimmed);
        var gameData = new GameData(
            Sid: active.Sid,
            Gid: active.Gid,
            T: GameSubTypes.Chat,
            P: _codec.SerializeToElement(payload));
        var ok = sender.Enqueue(
            ProtocolConstants.Version,
            PacketKinds.Game,
            profile.Uid,
            now,
            gameData,
            SendPriority.High);
        if (!ok) return false;

        AppendSubRoomChatItem(new GameChatItem(msgId, profile.Uid, now, payload.Name, payload.Avatar, payload.Text));
        StateChanged?.Invoke();
        return true;
    }

    public void HandleGameWebMessage(string rawJson)
    {
        var active = _activeSubRoom;
        if (active is null || string.IsNullOrWhiteSpace(rawJson)) return;

        JsonDocument? doc = null;
        try
        {
            doc = JsonDocument.Parse(rawJson);
            var root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object ||
                !root.TryGetProperty("type", out var typeProp) ||
                typeProp.ValueKind != JsonValueKind.String)
            {
                return;
            }
            var type = typeProp.GetString();
            var hasPayload = root.TryGetProperty("payload", out var payloadEl) &&
                payloadEl.ValueKind == JsonValueKind.Object;

            switch (type)
            {
                case "game_ready":
                {
                    var profile = _profile;
                    EmitToGameWeb("host_init", new JsonObject
                    {
                        ["sid"] = active.Sid,
                        ["gid"] = active.Gid,
                        ["hostUid"] = active.HostUid,
                        ["myUid"] = profile.Uid,
                        ["myName"] = profile.Nickname,
                        ["myAvatar"] = profile.AvatarId,
                        ["initialRole"] = active.Role,
                        ["sfxMuted"] = active.SfxMuted,
                        ["avatarBaseUrl"] = "https://games.gua.local/avatars",
                        ["members"] = BuildMembersJsonArray(),
                    });
                    break;
                }
                case "game_send":
                {
                    if (!hasPayload) return;
                    if (!payloadEl.TryGetProperty("t", out var tProp) ||
                        tProp.ValueKind != JsonValueKind.String)
                    {
                        return;
                    }
                    var t = tProp.GetString();
                    if (string.IsNullOrWhiteSpace(t)) return;

                    var to = payloadEl.TryGetProperty("to", out var toProp) && toProp.ValueKind == JsonValueKind.String
                        ? toProp.GetString()
                        : null;
                    if (string.IsNullOrWhiteSpace(to)) to = null;

                    int? rev = payloadEl.TryGetProperty("rev", out var revProp) && revProp.TryGetInt32(out var revVal)
                        ? revVal
                        : null;

                    var aid = payloadEl.TryGetProperty("aid", out var aidProp) && aidProp.ValueKind == JsonValueKind.String
                        ? aidProp.GetString()
                        : null;
                    if (string.IsNullOrWhiteSpace(aid)) aid = null;

                    JsonElement? innerP = payloadEl.TryGetProperty("p", out var pProp) && pProp.ValueKind == JsonValueKind.Object
                        ? pProp.Clone()
                        : null;

                    // 单端防洪软限频（15 包/秒）
                    var nowMono = Environment.TickCount64;
                    if (nowMono - _gameSendWindowStartMs >= 1_000L)
                    {
                        _gameSendWindowStartMs = nowMono;
                        _gameSendCountInWindow = 0;
                    }
                    if (_gameSendCountInWindow >= 15)
                    {
                        var errObj = new JsonObject { ["code"] = "RATE_LIMITED" };
                        if (aid is not null) errObj["aid"] = aid;
                        EmitToGameWeb("host_send_error", errObj);
                        return;
                    }
                    _gameSendCountInWindow++;

                    var gameData = new GameData(
                        Sid: active.Sid,
                        Gid: active.Gid,
                        T: t,
                        To: to,
                        Rev: rev,
                        Aid: aid,
                        P: innerP);
                    var sender = Volatile.Read(ref _sender);
                    var enqueued = sender?.Enqueue(
                        ProtocolConstants.Version,
                        PacketKinds.Game,
                        _profile.Uid,
                        DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
                        gameData,
                        SendPriority.High) ?? false;
                    if (!enqueued)
                    {
                        var errObj = new JsonObject { ["code"] = "PACKET_TOO_LARGE" };
                        if (aid is not null) errObj["aid"] = aid;
                        EmitToGameWeb("host_send_error", errObj);
                    }
                    break;
                }
                case "game_meta":
                {
                    if (!hasPayload) return;
                    var role = payloadEl.TryGetProperty("role", out var rProp) && rProp.ValueKind == JsonValueKind.String
                        ? rProp.GetString() ?? active.Role
                        : active.Role;
                    var phase = payloadEl.TryGetProperty("phase", out var phProp) && phProp.ValueKind == JsonValueKind.String
                        ? phProp.GetString() ?? active.Phase
                        : active.Phase;
                    int? rev = payloadEl.TryGetProperty("rev", out var revProp) && revProp.TryGetInt32(out var revVal)
                        ? revVal
                        : null;
                    _selfGamePresence = new PresenceGameData(active.Sid, active.Gid, role, phase, rev);
                    if (!string.Equals(active.Role, role, StringComparison.Ordinal) ||
                        !string.Equals(active.Phase, phase, StringComparison.Ordinal))
                    {
                        _activeSubRoom = active with { Role = role, Phase = phase };
                        StateChanged?.Invoke();
                    }
                    break;
                }
                case "game_leave_request":
                {
                    LeaveGameSubRoom();
                    break;
                }
            }
        }
        catch
        {
            // ignore malformed bridge message
        }
        finally
        {
            doc?.Dispose();
        }
    }

    private void HandleIncomingGamePacket(int sessionSeq, int voiceSeq, string fromUid, long ts, GameData data)
    {
        if (Volatile.Read(ref _roomSessionSeq) != sessionSeq ||
            Volatile.Read(ref _voiceSessionSeq) != voiceSeq ||
            LifecycleState != RoomLifecycleState.InRoom)
        {
            return;
        }
        var active = _activeSubRoom;
        if (active is null || !string.Equals(data.Sid, active.Sid, StringComparison.Ordinal)) return;
        if (!string.IsNullOrWhiteSpace(data.To) && !string.Equals(data.To, _profile.Uid, StringComparison.Ordinal))
        {
            return;
        }

        if (string.Equals(data.T, GameSubTypes.Chat, StringComparison.Ordinal))
        {
            if (data.P is null) return;
            var payload = _codec.DecodePayload<GameChatPayload>(data.P.Value);
            if (payload is null || string.IsNullOrWhiteSpace(payload.Id) || string.IsNullOrWhiteSpace(payload.Text))
            {
                return;
            }
            var item = new GameChatItem(
                Id: payload.Id,
                Uid: fromUid,
                Ts: ts,
                Name: string.IsNullOrWhiteSpace(payload.Name) ? "好友" : payload.Name,
                Avatar: Math.Clamp(payload.Avatar, 0, ProtocolConstants.MaxAvatarId),
                Text: payload.Text);
            if (AppendSubRoomChatItem(item))
            {
                StateChanged?.Invoke();
            }
            return;
        }

        var dNode = JsonNode.Parse(JsonSerializer.Serialize(data, JsonPacketCodec.SerializerOptions));
        EmitToGameWeb("host_packet", new JsonObject
        {
            ["fromUid"] = fromUid,
            ["ts"] = ts,
            ["d"] = dNode,
        });
    }

    private void HandleGamePresenceRev(int sessionSeq, int voiceSeq, string hostUid, string sid, int rev)
    {
        if (Volatile.Read(ref _roomSessionSeq) != sessionSeq ||
            Volatile.Read(ref _voiceSessionSeq) != voiceSeq ||
            LifecycleState != RoomLifecycleState.InRoom)
        {
            return;
        }
        var active = _activeSubRoom;
        if (active is null || !string.Equals(active.Sid, sid, StringComparison.Ordinal)) return;
        EmitToGameWeb("host_presence_rev", new JsonObject
        {
            ["hostUid"] = hostUid,
            ["rev"] = rev,
        });
    }

    private bool AppendSubRoomChatItem(GameChatItem item)
    {
        if (!_subRoomChatIds.Add(item.Id)) return false;
        _subRoomChatMessages.Add(item);
        if (_subRoomChatMessages.Count > 50)
        {
            _subRoomChatMessages.RemoveAt(0);
        }
        return true;
    }

    private void SendGameLeaveOrClosePacket(ActiveSubRoomState active)
    {
        var sender = Volatile.Read(ref _sender);
        var uid = _profile.Uid;
        if (sender is null || string.IsNullOrWhiteSpace(uid)) return;
        var isHost = string.Equals(active.Role, GameRoles.Host, StringComparison.Ordinal) ||
            string.Equals(active.HostUid, uid, StringComparison.Ordinal);
        var data = new GameData(
            Sid: active.Sid,
            Gid: active.Gid,
            T: isHost ? GameSubTypes.Close : GameSubTypes.Leave,
            To: isHost ? null : active.HostUid);
        sender.Enqueue(
            ProtocolConstants.Version,
            PacketKinds.Game,
            uid,
            DateTimeOffset.UtcNow.ToUnixTimeMilliseconds(),
            data,
            SendPriority.High);
    }

    private void ClearGameSubRoomState()
    {
        _selfGamePresence = null;
        _activeSubRoom = null;
        _activeGameTables.Clear();
        _subRoomMembers.Clear();
        _subRoomChatMessages.Clear();
        _subRoomChatIds.Clear();
    }

    private void ApplyVoiceIsolation()
    {
        var policy = SharedAssetsCatalog.ComputeVoiceIsolation(_activeSubRoom?.Sid, _peers);
        _voice.SetVoiceIsolation(policy.AllowedUids, policy.MutedUids);
    }

    private void EmitToGameWeb(string type, JsonObject payload)
    {
        var envelope = new JsonObject
        {
            ["type"] = type,
            ["payload"] = payload,
        };
        GameWebOutbound?.Invoke(envelope.ToJsonString());
    }

    private JsonArray BuildMembersJsonArray()
    {
        var arr = new JsonArray();
        foreach (var member in Members)
        {
            arr.Add(new JsonObject
            {
                ["uid"] = member.Uid,
                ["name"] = member.Name,
                ["avatar"] = member.AvatarId,
                ["speaking"] = member.IsSpeaking,
            });
        }
        return arr;
    }

    private void SetLifecycleState(RoomLifecycleState next)
    {
        if (LifecycleState == next) return;
        LifecycleState = next;
        LifecycleStateChanged?.Invoke(next);
        StateChanged?.Invoke();
    }

    private void CancelDebouncedProfileSave()
    {
        lock (_profileSaveTimerGate)
        {
            _profileSaveDebounceTimer?.Dispose();
            _profileSaveDebounceTimer = null;
            _hasPendingDebouncedProfileSave = false;
        }
    }

    private void ScheduleDebouncedSaveProfile()
    {
        lock (_profileSaveTimerGate)
        {
            if (_disposed) return;
            _hasPendingDebouncedProfileSave = true;
            _profileSaveDebounceTimer?.Dispose();
            _profileSaveDebounceTimer = new Timer(_ =>
            {
                UserProfile? toSave = null;
                lock (_profileSaveTimerGate)
                {
                    if (_disposed || !_hasPendingDebouncedProfileSave) return;
                    _hasPendingDebouncedProfileSave = false;
                    toSave = _profile;
                }
                if (toSave is not null)
                {
                    EnqueueProfileSave(toSave);
                }
            }, null, ProfileSaveDebounceMs, Timeout.Infinite);
        }
    }

    private void EnqueueProfileSave(UserProfile snapshot)
    {
        lock (_profileWriteGate)
        {
            if (_disposed) return;
            _profileWriteTail = _profileWriteTail.ContinueWith(_ =>
            {
                try { _store.SaveProfile(snapshot); } catch { /* ignore background profile save errors */ }
            }, TaskScheduler.Default);
        }
    }

    private Task GetProfileWriteTail()
    {
        lock (_profileWriteGate)
        {
            return _profileWriteTail;
        }
    }

    private static async Task WithTimeoutAsync(Task task, TimeSpan timeout)
    {
        if (task.IsCompleted)
        {
            try { await task; } catch { /* ignore */ }
            return;
        }

        using var cts = new CancellationTokenSource();
        var delayTask = Task.Delay(timeout, cts.Token);
        var completed = await Task.WhenAny(task, delayTask);
        if (completed == task)
        {
            cts.Cancel();
            try { await task; } catch { /* ignore */ }
        }
    }

    private void RunOnUi(Action action)
    {
        if (_disposed) return;
        if (_dispatcher.HasThreadAccess) action();
        else PostToUi(action);
    }

    private void PostToUi(Action action)
    {
        if (_disposed) return;
        _dispatcher.TryEnqueue(() =>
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
        Interlocked.Increment(ref _uploadSeq);

        var flushProfile = false;
        lock (_profileSaveTimerGate)
        {
            _profileSaveDebounceTimer?.Dispose();
            _profileSaveDebounceTimer = null;
            flushProfile = _hasPendingDebouncedProfileSave;
            _hasPendingDebouncedProfileSave = false;
        }

        CancelVoiceRetryTimer();
        CancelLivePlayFetch();
        CancelLiveReconcileTimer();
        var uploadCts = _uploadCts;
        if (uploadCts is not null)
        {
            _uploadCancelRequested = true;
            try { uploadCts.Cancel(); } catch { /* ignore */ }
        }

        DisposeVoiceSyncComponents();

        _livePlayer.SetMuted(true);
        _livePlayer.Dispose();
        _voice.Dispose();
        _oss.Dispose();

        // 等待已排队的配置写入并刷出挂起的防抖音量配置
        Task profileTail;
        lock (_profileWriteGate) { profileTail = _profileWriteTail; }
        try { profileTail.Wait(300); } catch { /* ignore */ }
        if (flushProfile)
        {
            try { _store.SaveProfile(_profile); } catch { /* ignore */ }
        }

        _store.Dispose();
        _edgeApi.Dispose();
    }
}
