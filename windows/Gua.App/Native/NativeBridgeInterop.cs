using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Gua.Core.Engines;
using Gua.Core.Signing;

namespace Gua.App.Native;

internal static class NativeBridgeDll
{
    private const string DllName = "Gua.NativeBridge.dll";

    public const int CapArtc = 1 << 0;
    public const int CapRts = 1 << 1;
    public const int CapFfmpeg = 1 << 2;

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    public delegate void ArtcJoinCb(nint userData, int result, [MarshalAs(UnmanagedType.LPUTF8Str)] string channelId, [MarshalAs(UnmanagedType.LPUTF8Str)] string userId);

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    public delegate void ArtcLeaveCb(nint userData, int result);

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    public delegate void ArtcPeerCb(nint userData, [MarshalAs(UnmanagedType.LPUTF8Str)] string uid, int isOnline);

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    public delegate void ArtcDcCb(nint userData, [MarshalAs(UnmanagedType.LPUTF8Str)] string uid, nint data, int length);

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    public delegate void ArtcVolumeCb(nint userData, [MarshalAs(UnmanagedType.LPUTF8Str)] string uid, int isSpeaking, int volume);

    [StructLayout(LayoutKind.Sequential)]
    public struct ArtcCallbacks
    {
        public nint UserData;
        public ArtcJoinCb? OnJoinResult;
        public ArtcLeaveCb? OnLeaveResult;
        public ArtcPeerCb? OnPeerPresence;
        public ArtcDcCb? OnDataChannelMsg;
        public ArtcVolumeCb? OnAudioVolume;
    }

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    public delegate void RtsStateCb(nint userData, int state, [MarshalAs(UnmanagedType.LPUTF8Str)] string message);

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    public delegate void RtsVideoSizeCb(nint userData, int width, int height);

    [StructLayout(LayoutKind.Sequential)]
    public struct RtsCallbacks
    {
        public nint UserData;
        public RtsStateCb? OnStateChanged;
        public RtsVideoSizeCb? OnVideoSizeChanged;
    }

    [DllImport(DllName, CallingConvention = CallingConvention.StdCall)]
    public static extern int gua_bridge_get_capabilities();

    [DllImport(DllName, CallingConvention = CallingConvention.StdCall)]
    public static extern nint gua_artc_create(ref ArtcCallbacks callbacks);

    [DllImport(DllName, CallingConvention = CallingConvention.StdCall)]
    public static extern void gua_artc_destroy(nint handle);

    [DllImport(DllName, CallingConvention = CallingConvention.StdCall)]
    public static extern int gua_artc_join_channel(
        nint handle,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string base64Token,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string channelId,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string userId,
        [MarshalAs(UnmanagedType.LPUTF8Str)] string userName,
        int micEnabled);

    [DllImport(DllName, CallingConvention = CallingConvention.StdCall)]
    public static extern int gua_artc_leave_channel(nint handle);

    [DllImport(DllName, CallingConvention = CallingConvention.StdCall)]
    public static extern int gua_artc_mute_local_mic(nint handle, int muted);

    [DllImport(DllName, CallingConvention = CallingConvention.StdCall)]
    public static extern int gua_artc_set_deafened(nint handle, int deafened);

    [DllImport(DllName, CallingConvention = CallingConvention.StdCall)]
    public static extern int gua_artc_set_playout_volume(nint handle, int volumePercent);

    [DllImport(DllName, CallingConvention = CallingConvention.StdCall)]
    public static extern int gua_artc_send_data_channel(nint handle, byte[] data, int length);

    [DllImport(DllName, CallingConvention = CallingConvention.StdCall)]
    public static extern int gua_artc_get_recording_devices_json(nint handle, byte[] outBuf, int bufSize);

    [DllImport(DllName, CallingConvention = CallingConvention.StdCall)]
    public static extern int gua_artc_get_playout_devices_json(nint handle, byte[] outBuf, int bufSize);

    [DllImport(DllName, CallingConvention = CallingConvention.StdCall)]
    public static extern int gua_artc_get_current_recording_device(nint handle, byte[] outBuf, int bufSize);

    [DllImport(DllName, CallingConvention = CallingConvention.StdCall)]
    public static extern int gua_artc_get_current_playout_device(nint handle, byte[] outBuf, int bufSize);

    [DllImport(DllName, CallingConvention = CallingConvention.StdCall)]
    public static extern int gua_artc_set_recording_device(nint handle, [MarshalAs(UnmanagedType.LPUTF8Str)] string deviceId);

    [DllImport(DllName, CallingConvention = CallingConvention.StdCall)]
    public static extern int gua_artc_set_playout_device(nint handle, [MarshalAs(UnmanagedType.LPUTF8Str)] string deviceId);

    [DllImport(DllName, CallingConvention = CallingConvention.StdCall)]
    public static extern nint gua_rts_create(ref RtsCallbacks callbacks);

    [DllImport(DllName, CallingConvention = CallingConvention.StdCall)]
    public static extern void gua_rts_destroy(nint handle);

    [DllImport(DllName, CallingConvention = CallingConvention.StdCall)]
    public static extern int gua_rts_attach_swapchain_panel(nint handle, nint swapChainPanelUnknown);

    [DllImport(DllName, CallingConvention = CallingConvention.StdCall)]
    public static extern int gua_rts_resize(nint handle, int width, int height);

    [DllImport(DllName, CallingConvention = CallingConvention.StdCall)]
    public static extern int gua_rts_start(nint handle, [MarshalAs(UnmanagedType.LPUTF8Str)] string artcUrl, float volume, int muted);

    [DllImport(DllName, CallingConvention = CallingConvention.StdCall)]
    public static extern int gua_rts_stop(nint handle);

    [DllImport(DllName, CallingConvention = CallingConvention.StdCall)]
    public static extern int gua_rts_set_volume(nint handle, float volume);

    [DllImport(DllName, CallingConvention = CallingConvention.StdCall)]
    public static extern int gua_rts_set_muted(nint handle, int muted);

    public static int TryGetCapabilities()
    {
        try
        {
            return gua_bridge_get_capabilities();
        }
        catch
        {
            return 0;
        }
    }
}

public sealed class NativeVoiceEngine : IVoiceEngine
{
    private sealed record DeviceDto(
        [property: JsonPropertyName("id")] string Id,
        [property: JsonPropertyName("name")] string Name);

    public event Action<VoiceConnectionState, string?>? ConnectionStateChanged;
    public event Action<string>? RemoteUserOnline;
    public event Action<string>? RemoteUserOffline;
    public event Action<string, byte[]>? DataChannelMessageReceived;
    public event Action<IReadOnlyDictionary<string, bool>>? SpeakingStatesChanged;

    private readonly object _gate = new();
    private readonly Dictionary<string, bool> _speaking = new(StringComparer.Ordinal);

    // 强引用委托，防止 Native 回调期间被 GC 回收
    private readonly NativeBridgeDll.ArtcJoinCb _joinCb;
    private readonly NativeBridgeDll.ArtcLeaveCb _leaveCb;
    private readonly NativeBridgeDll.ArtcPeerCb _peerCb;
    private readonly NativeBridgeDll.ArtcDcCb _dcCb;
    private readonly NativeBridgeDll.ArtcVolumeCb _volumeCb;

    private nint _handle;
    private string _localUid = string.Empty;
    private bool _disposed;

    public bool IsNativeAvailable { get; }

    public NativeVoiceEngine()
    {
        _joinCb = OnJoinResult;
        _leaveCb = OnLeaveResult;
        _peerCb = OnPeerPresence;
        _dcCb = OnDataChannelMsg;
        _volumeCb = OnAudioVolume;

        var caps = NativeBridgeDll.TryGetCapabilities();
        IsNativeAvailable = (caps & NativeBridgeDll.CapArtc) != 0;

        if (caps != 0 || File.Exists(Path.Combine(AppContext.BaseDirectory, "Gua.NativeBridge.dll")))
        {
            try
            {
                var cbs = new NativeBridgeDll.ArtcCallbacks
                {
                    UserData = nint.Zero,
                    OnJoinResult = _joinCb,
                    OnLeaveResult = _leaveCb,
                    OnPeerPresence = _peerCb,
                    OnDataChannelMsg = _dcCb,
                    OnAudioVolume = _volumeCb,
                };
                _handle = NativeBridgeDll.gua_artc_create(ref cbs);
            }
            catch
            {
                _handle = nint.Zero;
            }
        }
    }

    public Task JoinRoomAsync(string appId, string appKey, string roomId, string userId, string userName, bool micEnabled)
    {
        _localUid = userId;
        ConnectionStateChanged?.Invoke(VoiceConnectionState.Connecting, "正在连接语音房间...");

        if (_handle == nint.Zero || !IsNativeAvailable)
        {
            ConnectionStateChanged?.Invoke(VoiceConnectionState.Disconnected, "语音组件尚未就绪，请确认已放置语音运行库");
            return Task.CompletedTask;
        }

        var token = AliyunSigner.BuildArtcBase64Token(appId, appKey, roomId, userId);
        var rc = NativeBridgeDll.gua_artc_join_channel(_handle, token, roomId, userId, userName, micEnabled ? 1 : 0);
        if (rc != 0)
        {
            ConnectionStateChanged?.Invoke(VoiceConnectionState.Disconnected, "进入语音房间失败，请稍后重试");
        }
        return Task.CompletedTask;
    }

    public Task LeaveRoomAsync()
    {
        if (_handle != nint.Zero && IsNativeAvailable)
        {
            NativeBridgeDll.gua_artc_leave_channel(_handle);
        }
        lock (_gate)
        {
            _speaking.Clear();
            _pendingSpeaking.Clear();
        }
        ConnectionStateChanged?.Invoke(VoiceConnectionState.Disconnected, null);
        return Task.CompletedTask;
    }

    public void SetMicMuted(bool muted)
    {
        if (_handle != nint.Zero && IsNativeAvailable)
        {
            NativeBridgeDll.gua_artc_mute_local_mic(_handle, muted ? 1 : 0);
        }
    }

    public void SetDeafened(bool deafened)
    {
        if (_handle != nint.Zero && IsNativeAvailable)
        {
            NativeBridgeDll.gua_artc_set_deafened(_handle, deafened ? 1 : 0);
        }
    }

    public void SetPlayoutVolume(float volume)
    {
        if (_handle != nint.Zero && IsNativeAvailable)
        {
            var pct = (int)Math.Round(Math.Clamp(volume, 0f, 2.0f) * 100f);
            NativeBridgeDll.gua_artc_set_playout_volume(_handle, pct);
        }
    }

    public bool SendDataChannelMessage(byte[] payload)
    {
        if (_handle == nint.Zero || !IsNativeAvailable || payload.Length == 0) return false;
        return NativeBridgeDll.gua_artc_send_data_channel(_handle, payload, payload.Length) == 0;
    }

    public IReadOnlyList<AudioDeviceInfo> GetRecordingDevices() => ReadDevices(isRecording: true);
    public IReadOnlyList<AudioDeviceInfo> GetPlayoutDevices() => ReadDevices(isRecording: false);

    public string? GetCurrentRecordingDeviceId() => ReadCurrentDevice(isRecording: true);
    public string? GetCurrentPlayoutDeviceId() => ReadCurrentDevice(isRecording: false);

    public bool SetRecordingDevice(string deviceId) =>
        _handle != nint.Zero && IsNativeAvailable && NativeBridgeDll.gua_artc_set_recording_device(_handle, deviceId) == 0;

    public bool SetPlayoutDevice(string deviceId) =>
        _handle != nint.Zero && IsNativeAvailable && NativeBridgeDll.gua_artc_set_playout_device(_handle, deviceId) == 0;

    private IReadOnlyList<AudioDeviceInfo> ReadDevices(bool isRecording)
    {
        if (_handle == nint.Zero || !IsNativeAvailable) return [];
        var buf = new byte[16 * 1024];
        var len = isRecording
            ? NativeBridgeDll.gua_artc_get_recording_devices_json(_handle, buf, buf.Length)
            : NativeBridgeDll.gua_artc_get_playout_devices_json(_handle, buf, buf.Length);
        if (len <= 0) return [];
        try
        {
            var json = Encoding.UTF8.GetString(buf, 0, len);
            var list = JsonSerializer.Deserialize<List<DeviceDto>>(json);
            return list?.Select(d => new AudioDeviceInfo(d.Id, d.Name)).ToList() ?? [];
        }
        catch
        {
            return [];
        }
    }

    private string? ReadCurrentDevice(bool isRecording)
    {
        if (_handle == nint.Zero || !IsNativeAvailable) return null;
        var buf = new byte[1024];
        var len = isRecording
            ? NativeBridgeDll.gua_artc_get_current_recording_device(_handle, buf, buf.Length)
            : NativeBridgeDll.gua_artc_get_current_playout_device(_handle, buf, buf.Length);
        return len > 0 ? Encoding.UTF8.GetString(buf, 0, len) : null;
    }

    private void OnJoinResult(nint _, int result, string channelId, string userId)
    {
        if (result == 0)
        {
            ConnectionStateChanged?.Invoke(VoiceConnectionState.Connected, null);
        }
        else
        {
            ConnectionStateChanged?.Invoke(VoiceConnectionState.Disconnected, "进入语音房间失败，请稍后重试");
        }
    }

    private void OnLeaveResult(nint _, int result)
    {
        ConnectionStateChanged?.Invoke(VoiceConnectionState.Disconnected, null);
    }

    private void OnPeerPresence(nint _, string uid, int isOnline)
    {
        if (string.IsNullOrWhiteSpace(uid)) return;
        if (isOnline != 0) RemoteUserOnline?.Invoke(uid);
        else RemoteUserOffline?.Invoke(uid);
    }

    private void OnDataChannelMsg(nint _, string uid, nint data, int length)
    {
        if (data == nint.Zero || length <= 0 || length > 4096) return;
        var bytes = new byte[length];
        Marshal.Copy(data, bytes, 0, length);
        DataChannelMessageReceived?.Invoke(uid, bytes);
    }

    private readonly Dictionary<string, bool> _pendingSpeaking = new(StringComparer.Ordinal);

    private void OnAudioVolume(nint _, string uid, int isSpeaking, int volume)
    {
        if (string.IsNullOrWhiteSpace(uid)) return;
        if (uid == "__reset__")
        {
            lock (_gate) _pendingSpeaking.Clear();
            return;
        }
        if (uid == "__commit__")
        {
            Dictionary<string, bool> snapshot;
            lock (_gate)
            {
                _speaking.Clear();
                foreach (var kv in _pendingSpeaking)
                {
                    _speaking[kv.Key] = kv.Value;
                }
                snapshot = new Dictionary<string, bool>(_speaking, StringComparer.Ordinal);
            }
            SpeakingStatesChanged?.Invoke(snapshot);
            return;
        }

        var normalizedUid = uid == "0" ? _localUid : uid;
        if (normalizedUid == "1") return; // 忽略远端混音汇总伪 uid

        lock (_gate)
        {
            _pendingSpeaking[normalizedUid] = isSpeaking != 0;
        }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        if (_handle != nint.Zero)
        {
            try { NativeBridgeDll.gua_artc_destroy(_handle); } catch { /* ignore */ }
            _handle = nint.Zero;
        }
    }
}

public sealed class NativeLiveStreamPlayer : ILiveStreamPlayer
{
    public event Action<LivePlayerState, string?>? StateChanged;
    public event Action<int, int>? VideoSizeChanged;

    private readonly NativeBridgeDll.RtsStateCb _stateCb;
    private readonly NativeBridgeDll.RtsVideoSizeCb _sizeCb;
    private nint _handle;
    private bool _disposed;

    public bool IsNativeAvailable { get; }

    public NativeLiveStreamPlayer()
    {
        _stateCb = (_, state, msg) =>
            StateChanged?.Invoke((LivePlayerState)Math.Clamp(state, 0, 4), string.IsNullOrEmpty(msg) ? null : msg);
        _sizeCb = (_, w, h) => VideoSizeChanged?.Invoke(w, h);

        var caps = NativeBridgeDll.TryGetCapabilities();
        IsNativeAvailable = (caps & NativeBridgeDll.CapRts) != 0 && (caps & NativeBridgeDll.CapFfmpeg) != 0;

        if (File.Exists(Path.Combine(AppContext.BaseDirectory, "Gua.NativeBridge.dll")))
        {
            try
            {
                var cbs = new NativeBridgeDll.RtsCallbacks
                {
                    UserData = nint.Zero,
                    OnStateChanged = _stateCb,
                    OnVideoSizeChanged = _sizeCb,
                };
                _handle = NativeBridgeDll.gua_rts_create(ref cbs);
            }
            catch
            {
                _handle = nint.Zero;
            }
        }
    }

    public void AttachSwapChainPanel(nint swapChainPanelUnknown)
    {
        if (_handle != nint.Zero)
        {
            NativeBridgeDll.gua_rts_attach_swapchain_panel(_handle, swapChainPanelUnknown);
        }
    }

    public void ResizeSurface(int width, int height)
    {
        if (_handle != nint.Zero)
        {
            NativeBridgeDll.gua_rts_resize(_handle, width, height);
        }
    }

    public void Start(string artcUrl, float volume, bool muted)
    {
        if (_handle == nint.Zero)
        {
            StateChanged?.Invoke(LivePlayerState.Error, "播放引擎尚未就绪");
            return;
        }
        NativeBridgeDll.gua_rts_start(_handle, artcUrl, volume, muted ? 1 : 0);
    }

    public void Stop()
    {
        if (_handle != nint.Zero)
        {
            NativeBridgeDll.gua_rts_stop(_handle);
        }
    }

    public void SetVolume(float volume)
    {
        if (_handle != nint.Zero)
        {
            NativeBridgeDll.gua_rts_set_volume(_handle, volume);
        }
    }

    public void SetMuted(bool muted)
    {
        if (_handle != nint.Zero)
        {
            NativeBridgeDll.gua_rts_set_muted(_handle, muted ? 1 : 0);
        }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        if (_handle != nint.Zero)
        {
            try { NativeBridgeDll.gua_rts_destroy(_handle); } catch { /* ignore */ }
            _handle = nint.Zero;
        }
    }
}
