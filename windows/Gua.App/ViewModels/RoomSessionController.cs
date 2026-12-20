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
public sealed class RoomSessionController : IRoomSyncCallbacks, IDisposable
{
    private readonly DispatcherQueue _dispatcher;
    private readonly CloudConfig _config;
    private readonly LocalMessageStore _store;
    private readonly IVoiceEngine _voice;
    private readonly ILiveStreamPlayer _livePlayer;
    private readonly OssUploader _oss;
    private readonly JsonPacketCodec _codec = new();

    private DataChannelSender? _sender;
    private RoomSyncEngine? _syncEngine;
    private CancellationTokenSource? _uploadCts;

    private string _roomId = string.Empty;
    private long _joinedAt;
    private int _roomSessionSeq;
    private bool _syncStarted;
    private bool _micMuted;
    private bool _deafened;
    private bool _isBroadcastingLive;
    private string? _watchingStream;
    private bool _liveMuted;
    private float _lastNonZeroLiveVolume = 0.65f;
    private IReadOnlyList<PeerPresence> _peers = [];
    private IReadOnlyDictionary<string, bool> _speaking = new Dictionary<string, bool>();

    public SharedAssetsCatalog Assets { get; }
    public UserProfile Profile { get; private set; }
    public string RoomId => _roomId;
    public bool IsInRoom => !string.IsNullOrEmpty(_roomId);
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
        _lastNonZeroLiveVolume = Profile.LiveVolume > 0f ? Profile.LiveVolume : 0.65f;

        _voice.ConnectionStateChanged += OnVoiceConnectionStateChanged;
        _voice.RemoteUserOffline += OnRemoteUserOffline;
        _voice.DataChannelMessageReceived += OnDataChannelReceived;
        _voice.SpeakingStatesChanged += OnSpeakingStatesChanged;

        _livePlayer.StateChanged += (state, msg) =>
        {
            RunOnUi(() =>
            {
                LiveState = state;
                LiveErrorMessage = state == LivePlayerState.Error ? msg : null;
                StateChanged?.Invoke();
            });
        };
        _livePlayer.VideoSizeChanged += (w, h) =>
        {
            if (w > 0 && h > 0)
            {
                RunOnUi(() => LiveVideoSizeChanged?.Invoke(w, h));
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
        _store.SaveProfile(Profile);
        RebuildMembers();
        StateChanged?.Invoke();
    }

    public async Task EnterRoomAsync(string roomId, string nickname, int avatarId, bool defaultMicOn)
    {
        var cleanRoom = roomId.Trim();
        var cleanNick = string.IsNullOrWhiteSpace(nickname) ? "神秘好友" : nickname.Trim();
        UpdateProfile(cleanNick, avatarId, defaultMicOn);

        await LeaveRoomAsync();

        _roomSessionSeq++;
        _syncStarted = false;
        _roomId = cleanRoom;
        _joinedAt = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        _micMuted = !defaultMicOn;
        _deafened = false;
        _isBroadcastingLive = false;
        _watchingStream = null;
        _peers = [];
        _speaking = new Dictionary<string, bool>();
        StatusHint = null;

        Messages.Clear();
        foreach (var item in _store.LoadRoomMessages(_roomId))
        {
            Messages.Add(item);
        }

        _sender = new DataChannelSender(_codec, bytes => _voice.SendDataChannelMessage(bytes));
        _sender.Start();

        // 遵守 specs/protocol.md：等待入房成功回调后再启动心跳与历史同步
        _syncEngine = new RoomSyncEngine(Profile.Uid, _sender, _codec, this);

        RebuildMembers();
        StateChanged?.Invoke();

        if (_config.IsArtcConfigured)
        {
            _voice.SetPlayoutVolume(Profile.VoiceVolume);
            await _voice.JoinRoomAsync(
                _config.ArtcAppId,
                _config.ArtcAppKey,
                _roomId,
                Profile.Uid,
                Profile.Nickname,
                defaultMicOn);
        }
        else
        {
            StatusHint = "当前版本暂未开启语音服务";
            StateChanged?.Invoke();
        }
    }

    public async Task LeaveRoomAsync()
    {
        _roomSessionSeq++;
        _syncStarted = false;
        CancelUpload();
        StopWatchingLive();

        _syncEngine?.Dispose();
        _syncEngine = null;
        _sender?.Dispose();
        _sender = null;

        await _voice.LeaveRoomAsync();

        _roomId = string.Empty;
        _isBroadcastingLive = false;
        _peers = [];
        _speaking = new Dictionary<string, bool>();
        Messages.Clear();
        Members.Clear();
        StatusHint = null;
        StateChanged?.Invoke();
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
        _store.SaveProfile(Profile);
        _voice.SetPlayoutVolume(clamped);
        StateChanged?.Invoke();
    }

    public void SetLiveVolume(float volume)
    {
        var clamped = Math.Clamp(volume, 0f, 1.0f);
        if (clamped > 0f)
        {
            _lastNonZeroLiveVolume = clamped;
        }
        Profile = Profile with { LiveVolume = clamped };
        _liveMuted = clamped == 0f;
        _store.SaveProfile(Profile);
        _livePlayer.SetVolume(clamped);
        _livePlayer.SetMuted(_liveMuted);
        StateChanged?.Invoke();
    }

    public void ToggleLiveMuted()
    {
        if (_liveMuted)
        {
            var restored = Profile.LiveVolume > 0f ? Profile.LiveVolume : _lastNonZeroLiveVolume;
            Profile = Profile with { LiveVolume = restored };
            _liveMuted = false;
            _store.SaveProfile(Profile);
            _livePlayer.SetVolume(restored);
            _livePlayer.SetMuted(false);
        }
        else
        {
            if (Profile.LiveVolume > 0f)
            {
                _lastNonZeroLiveVolume = Profile.LiveVolume;
            }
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

        _watchingStream = member.LiveStream;
        LiveErrorMessage = null;
        var playUrl = AliyunSigner.BuildRtsPlayUrl(
            _config.LivePlayDomain,
            _config.LiveAppName,
            member.LiveStream,
            _config.LiveAuthKey);

        _livePlayer.Start(playUrl, Profile.LiveVolume, _liveMuted);
        StateChanged?.Invoke();
    }

    public void StopWatchingLive()
    {
        if (_watchingStream is null && LiveState == LivePlayerState.Idle && LiveErrorMessage is null) return;
        _watchingStream = null;
        LiveErrorMessage = null;
        _livePlayer.Stop();
        LiveState = LivePlayerState.Idle;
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

        var trimmed = text.Trim();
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

        PersistAndAppendMessages(new[] { item }, emitDanmaku: true);
        return true;
    }

    public async Task SendFileAsync(string localFilePath, MediaMetadata? metadata = null)
    {
        if (!IsInRoom) return;
        var sessionSeq = _roomSessionSeq;
        var targetRoomId = _roomId;

        CancelUpload();
        _uploadCts = new CancellationTokenSource();

        var progress = new Progress<UploadProgressInfo>(p => RunOnUi(() =>
        {
            if (_roomSessionSeq == sessionSeq) UploadProgressChanged?.Invoke(p);
        }));
        try
        {
            var fileBody = await _oss.UploadFileAsync(_config, localFilePath, null, metadata, progress, _uploadCts.Token);
            if (_roomSessionSeq != sessionSeq || !string.Equals(_roomId, targetRoomId, StringComparison.Ordinal))
            {
                return;
            }
            var now = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            var id = UlidGenerator.NewUlid(now);
            var fittedBody = FitFileBodyToPacketLimit(fileBody, id, now);
            var bodyElem = _codec.SerializeToElement(fittedBody);
            var chatData = new ChatData(id, Profile.Nickname, Profile.AvatarId, ChatTypes.File, bodyElem);
            var item = new ChatItem(id, Profile.Uid, now, Profile.Nickname, Profile.AvatarId, ChatTypes.File, bodyElem);

            if (_sender is not null && !_sender.Enqueue(ProtocolConstants.Version, PacketKinds.Chat, Profile.Uid, now, chatData, SendPriority.High))
            {
                throw new InvalidOperationException("文件信息过长，未能发送到房间");
            }
            RunOnUi(() =>
            {
                if (_roomSessionSeq == sessionSeq && string.Equals(_roomId, targetRoomId, StringComparison.Ordinal))
                {
                    PersistAndAppendMessages(new[] { item }, emitDanmaku: false);
                }
            });
        }
        finally
        {
            RunOnUi(() =>
            {
                if (_roomSessionSeq == sessionSeq) UploadProgressChanged?.Invoke(null);
            });
        }
    }

    private FileBody FitFileBodyToPacketLimit(FileBody fileBody, string id, long ts)
    {
        int EncodedSize(FileBody body)
        {
            var bodyElem = _codec.SerializeToElement(body);
            var chatData = new ChatData(id, Profile.Nickname, Profile.AvatarId, ChatTypes.File, bodyElem);
            return _codec.Encode(ProtocolConstants.Version, PacketKinds.Chat, Profile.Uid, ts, chatData).Length;
        }

        if (EncodedSize(fileBody) <= MessageValidator.MaxPacketUtf8Bytes) return fileBody;

        var name = fileBody.FileName;
        var dotIdx = name.LastIndexOf('.');
        var ext = dotIdx > 0 && name.Length - dotIdx <= 12 ? name[dotIdx..] : string.Empty;
        var stem = dotIdx > 0 && ext.Length > 0 ? name[..dotIdx] : name;

        var baseSize = EncodedSize(fileBody with { FileName = ext });
        var avail = Math.Max(0, MessageValidator.MaxPacketUtf8Bytes - baseSize - 3);
        var shortened = avail > 0
            ? MessageValidator.TrimToUtf8Bytes(stem, avail) + ext
            : MessageValidator.TrimToUtf8Bytes(name, 48);
        if (string.IsNullOrWhiteSpace(shortened)) shortened = "file";
        return fileBody with { FileName = shortened };
    }

    public void CancelUpload()
    {
        try { _uploadCts?.Cancel(); } catch { /* ignore */ }
        _uploadCts?.Dispose();
        _uploadCts = null;
        UploadProgressChanged?.Invoke(null);
    }

    public string ResolveMediaUrl(string rawUrl) => _oss.ResolveSignedGetUrl(_config, rawUrl);

    public IReadOnlyList<AudioDeviceInfo> GetRecordingDevices() => _voice.GetRecordingDevices();
    public IReadOnlyList<AudioDeviceInfo> GetPlayoutDevices() => _voice.GetPlayoutDevices();
    public string? GetCurrentRecordingDeviceId() => _voice.GetCurrentRecordingDeviceId();
    public string? GetCurrentPlayoutDeviceId() => _voice.GetCurrentPlayoutDeviceId();
    public bool SetRecordingDevice(string deviceId) => _voice.SetRecordingDevice(deviceId);
    public bool SetPlayoutDevice(string deviceId) => _voice.SetPlayoutDevice(deviceId);

    // -------------------- IRoomSyncCallbacks --------------------

    public PresenceData GetSelfPresence() =>
        new(Profile.Nickname, Profile.AvatarId, _joinedAt, _isBroadcastingLive ? Profile.Uid : null);

    public Task<IReadOnlyList<ChatItem>> QueryLocalHistoryAsync(long sinceTs, int limit) =>
        Task.FromResult(string.IsNullOrEmpty(_roomId)
            ? (IReadOnlyList<ChatItem>)Array.Empty<ChatItem>()
            : _store.QueryMessagesSince(_roomId, sinceTs, limit));

    public Task<long?> GetLatestLocalTsAsync() =>
        Task.FromResult(string.IsNullOrEmpty(_roomId) ? null : _store.GetLatestMessageTimestamp(_roomId));

    public Task OnIncomingChatAsync(ChatItem item)
    {
        RunOnUi(() => PersistAndAppendMessages(new[] { item }, emitDanmaku: true));
        return Task.CompletedTask;
    }

    public Task OnSyncedMessagesAsync(IReadOnlyList<ChatItem> items)
    {
        // 历史同步补齐的消息不触发实时弹幕轰炸
        RunOnUi(() => PersistAndAppendMessages(items, emitDanmaku: false));
        return Task.CompletedTask;
    }

    public void OnPeersChanged(IReadOnlyList<PeerPresence> peers)
    {
        RunOnUi(() =>
        {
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
        });
    }

    private void OnVoiceConnectionStateChanged(VoiceConnectionState state, string? hint)
    {
        RunOnUi(() =>
        {
            ConnectionState = state;
            StatusHint = hint;
            if (state == VoiceConnectionState.Connected && !_syncStarted && _syncEngine is not null)
            {
                _syncStarted = true;
                _syncEngine.Start();
            }
            StateChanged?.Invoke();
        });
    }

    private void OnRemoteUserOffline(string uid) => _syncEngine?.OnRemoteUserOffline(uid);

    private void OnDataChannelReceived(string uid, byte[] data)
    {
        if (_syncEngine is not null)
        {
            _ = _syncEngine.OnRawPacketAsync(data);
        }
    }

    private void OnSpeakingStatesChanged(IReadOnlyDictionary<string, bool> states)
    {
        RunOnUi(() =>
        {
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

    private void PersistAndAppendMessages(IReadOnlyList<ChatItem> incoming, bool emitDanmaku)
    {
        if (string.IsNullOrEmpty(_roomId) || incoming.Count == 0) return;

        var existingIds = new HashSet<string>(Messages.Select(m => m.Id), StringComparer.Ordinal);
        var newlyAdded = new List<ChatItem>();

        foreach (var item in incoming)
        {
            if (_store.InsertMessage(_roomId, item) || !existingIds.Contains(item.Id))
            {
                if (existingIds.Add(item.Id))
                {
                    newlyAdded.Add(item);
                }
            }
        }

        if (newlyAdded.Count == 0) return;

        // 按 ts 升序插入，保持同步历史后时间线整齐
        foreach (var item in newlyAdded.OrderBy(m => m.Ts))
        {
            var insertIdx = Messages.Count;
            while (insertIdx > 0 && Messages[insertIdx - 1].Ts > item.Ts)
            {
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

    private void RunOnUi(Action action)
    {
        if (_dispatcher.HasThreadAccess) action();
        else _dispatcher.TryEnqueue(() => action());
    }

    public void Dispose()
    {
        CancelUpload();
        _syncEngine?.Dispose();
        _sender?.Dispose();
        _livePlayer.Dispose();
        _voice.Dispose();
        _store.Dispose();
    }
}
