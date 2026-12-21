using System.Collections.Concurrent;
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

    public const int ArtcConnDisconnected = 0;
    public const int ArtcConnConnecting = 1;
    public const int ArtcConnConnected = 2;
    public const int ArtcConnReconnecting = 3;
    public const int ArtcConnFailed = 4;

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

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    public delegate void ArtcConnStatusCb(nint userData, int status, int reason);

    [StructLayout(LayoutKind.Sequential)]
    public struct ArtcCallbacks
    {
        public nint UserData;
        public ArtcJoinCb? OnJoinResult;
        public ArtcLeaveCb? OnLeaveResult;
        public ArtcPeerCb? OnPeerPresence;
        public ArtcDcCb? OnDataChannelMsg;
        public ArtcVolumeCb? OnAudioVolume;
        public ArtcConnStatusCb? OnConnectionStatus;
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
    private readonly ReaderWriterLockSlim _handleLock = new();
    private readonly BlockingCollection<Action> _voiceQueue = new();
    private readonly Thread _voiceWorker;
    private readonly TaskCompletionSource _initTcs = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly Dictionary<string, bool> _speaking = new(StringComparer.Ordinal);
    private readonly Dictionary<string, bool> _pendingSpeaking = new(StringComparer.Ordinal);

    // 强引用委托，防止 Native 回调期间被 GC 回收
    private readonly NativeBridgeDll.ArtcJoinCb _joinCb;
    private readonly NativeBridgeDll.ArtcLeaveCb _leaveCb;
    private readonly NativeBridgeDll.ArtcPeerCb _peerCb;
    private readonly NativeBridgeDll.ArtcDcCb _dcCb;
    private readonly NativeBridgeDll.ArtcVolumeCb _volumeCb;
    private readonly NativeBridgeDll.ArtcConnStatusCb _connStatusCb;

    private nint _handle;
    private bool _isNativeAvailable;
    private volatile string _localUid = string.Empty;
    private volatile string? _activeRoomId;
    private long _requestedJoinGen;
    private long _nativeActiveJoinGen;
    private volatile bool _disposed;

    public bool IsNativeAvailable => Volatile.Read(ref _isNativeAvailable);

    public NativeVoiceEngine()
    {
        _joinCb = OnJoinResult;
        _leaveCb = OnLeaveResult;
        _peerCb = OnPeerPresence;
        _dcCb = OnDataChannelMsg;
        _volumeCb = OnAudioVolume;
        _connStatusCb = OnConnectionStatus;

        _voiceWorker = new Thread(RunVoiceWorker)
        {
            IsBackground = true,
            Name = "Gua.NativeVoiceQueue",
        };
        _voiceWorker.Start();

        // 将耗时的 ARTC SDK / WASAPI 初始化放到专用后台线程执行，绝不阻塞窗口首帧启动
        EnqueueVoiceWork(InitializeNativeOnWorker);
    }

    public Task EnsureInitializedAsync() => _initTcs.Task;

    private void RunVoiceWorker()
    {
        foreach (var work in _voiceQueue.GetConsumingEnumerable())
        {
            try
            {
                work();
            }
            catch
            {
                // isolated per-work-item failure
            }
        }
    }

    private void InitializeNativeOnWorker()
    {
        try
        {
            if (_disposed) return;
            var caps = NativeBridgeDll.TryGetCapabilities();
            var available = (caps & NativeBridgeDll.CapArtc) != 0;
            Volatile.Write(ref _isNativeAvailable, available);

            if (caps != 0 || File.Exists(Path.Combine(AppContext.BaseDirectory, "Gua.NativeBridge.dll")))
            {
                var cbs = new NativeBridgeDll.ArtcCallbacks
                {
                    UserData = nint.Zero,
                    OnJoinResult = _joinCb,
                    OnLeaveResult = _leaveCb,
                    OnPeerPresence = _peerCb,
                    OnDataChannelMsg = _dcCb,
                    OnAudioVolume = _volumeCb,
                    OnConnectionStatus = _connStatusCb,
                };
                var created = NativeBridgeDll.gua_artc_create(ref cbs);
                _handleLock.EnterWriteLock();
                try
                {
                    if (_disposed)
                    {
                        if (created != nint.Zero)
                        {
                            try { NativeBridgeDll.gua_artc_destroy(created); } catch { /* ignore */ }
                        }
                    }
                    else
                    {
                        _handle = created;
                    }
                }
                finally
                {
                    _handleLock.ExitWriteLock();
                }
            }
        }
        catch
        {
            Volatile.Write(ref _isNativeAvailable, false);
        }
        finally
        {
            _initTcs.TrySetResult();
        }
    }

    private void EnqueueVoiceWork(Action action)
    {
        if (_disposed) return;
        try
        {
            _voiceQueue.Add(action);
        }
        catch (InvalidOperationException)
        {
            // queue already completed during Dispose
        }
    }

    public Task JoinRoomAsync(string appId, string appKey, string roomId, string userId, string userName, bool micEnabled)
    {
        if (_disposed)
        {
            return Task.CompletedTask;
        }

        var joinGen = Interlocked.Increment(ref _requestedJoinGen);
        var tcs = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        EnqueueVoiceWork(() =>
        {
            try
            {
                if (_disposed || Volatile.Read(ref _requestedJoinGen) != joinGen)
                {
                    return;
                }

                var unavailable = false;
                var rc = 0;

                _handleLock.EnterReadLock();
                try
                {
                    if (_disposed || _handle == nint.Zero || !IsNativeAvailable)
                    {
                        unavailable = true;
                    }
                    else if (Volatile.Read(ref _requestedJoinGen) == joinGen)
                    {
                        // 仅在真正进入本次原生 join 前激活 nativeActiveJoinGen，
                        // 确保上一次 LeaveRoom 的迟到回调在旧房间彻底离开前绝不会命中新房间
                        _localUid = userId;
                        _activeRoomId = roomId;
                        Volatile.Write(ref _nativeActiveJoinGen, joinGen);

                        var token = AliyunSigner.BuildArtcBase64Token(appId, appKey, roomId, userId);
                        rc = NativeBridgeDll.gua_artc_join_channel(_handle, token, roomId, userId, userName, micEnabled ? 1 : 0);
                    }
                }
                finally
                {
                    _handleLock.ExitReadLock();
                }

                if (unavailable)
                {
                    Volatile.Write(ref _nativeActiveJoinGen, 0);
                    _activeRoomId = null;
                    DispatchConnectionStateAsync(joinGen, VoiceConnectionState.Failed, "语音服务暂不可用，请稍后重试", ignoreGenCheck: true);
                }
                else if (rc != 0)
                {
                    DispatchConnectionStateAsync(joinGen, VoiceConnectionState.Failed, "进入语音房间失败，请稍后重试");
                }
            }
            finally
            {
                tcs.TrySetResult();
            }
        });

        if (_disposed)
        {
            tcs.TrySetResult();
        }
        return tcs.Task;
    }

    public Task LeaveRoomAsync()
    {
        // 立刻递增请求代际并清零活跃原生代际，瞬时屏蔽所有旧房延迟回调
        Interlocked.Increment(ref _requestedJoinGen);
        Volatile.Write(ref _nativeActiveJoinGen, 0);
        _activeRoomId = null;

        lock (_gate)
        {
            _speaking.Clear();
            _pendingSpeaking.Clear();
        }

        if (_disposed)
        {
            return Task.CompletedTask;
        }

        var tcs = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        EnqueueVoiceWork(() =>
        {
            try
            {
                _handleLock.EnterReadLock();
                try
                {
                    if (!_disposed && _handle != nint.Zero && IsNativeAvailable)
                    {
                        NativeBridgeDll.gua_artc_leave_channel(_handle);
                    }
                }
                finally
                {
                    _handleLock.ExitReadLock();
                }

                lock (_gate)
                {
                    _speaking.Clear();
                    _pendingSpeaking.Clear();
                }
            }
            finally
            {
                tcs.TrySetResult();
            }
        });

        if (_disposed)
        {
            tcs.TrySetResult();
        }
        return tcs.Task;
    }

    public void SetMicMuted(bool muted)
    {
        _handleLock.EnterReadLock();
        try
        {
            if (!_disposed && _handle != nint.Zero && IsNativeAvailable)
            {
                NativeBridgeDll.gua_artc_mute_local_mic(_handle, muted ? 1 : 0);
            }
        }
        finally
        {
            _handleLock.ExitReadLock();
        }
    }

    public void SetDeafened(bool deafened)
    {
        _handleLock.EnterReadLock();
        try
        {
            if (!_disposed && _handle != nint.Zero && IsNativeAvailable)
            {
                NativeBridgeDll.gua_artc_set_deafened(_handle, deafened ? 1 : 0);
            }
        }
        finally
        {
            _handleLock.ExitReadLock();
        }
    }

    public void SetPlayoutVolume(float volume)
    {
        _handleLock.EnterReadLock();
        try
        {
            if (!_disposed && _handle != nint.Zero && IsNativeAvailable)
            {
                var pct = (int)Math.Round(Math.Clamp(volume, 0f, 2.0f) * 100f);
                NativeBridgeDll.gua_artc_set_playout_volume(_handle, pct);
            }
        }
        finally
        {
            _handleLock.ExitReadLock();
        }
    }

    public bool SendDataChannelMessage(byte[] payload)
    {
        if (payload.Length == 0 || Volatile.Read(ref _nativeActiveJoinGen) == 0) return false;
        _handleLock.EnterReadLock();
        try
        {
            if (_disposed || _handle == nint.Zero || !IsNativeAvailable) return false;
            return NativeBridgeDll.gua_artc_send_data_channel(_handle, payload, payload.Length) == 0;
        }
        finally
        {
            _handleLock.ExitReadLock();
        }
    }

    public IReadOnlyList<AudioDeviceInfo> GetRecordingDevices() => ReadDevices(isRecording: true);
    public IReadOnlyList<AudioDeviceInfo> GetPlayoutDevices() => ReadDevices(isRecording: false);

    public string? GetCurrentRecordingDeviceId() => ReadCurrentDevice(isRecording: true);
    public string? GetCurrentPlayoutDeviceId() => ReadCurrentDevice(isRecording: false);

    public bool SetRecordingDevice(string deviceId)
    {
        _handleLock.EnterReadLock();
        try
        {
            return !_disposed && _handle != nint.Zero && IsNativeAvailable &&
                   NativeBridgeDll.gua_artc_set_recording_device(_handle, deviceId) == 0;
        }
        finally
        {
            _handleLock.ExitReadLock();
        }
    }

    public bool SetPlayoutDevice(string deviceId)
    {
        _handleLock.EnterReadLock();
        try
        {
            return !_disposed && _handle != nint.Zero && IsNativeAvailable &&
                   NativeBridgeDll.gua_artc_set_playout_device(_handle, deviceId) == 0;
        }
        finally
        {
            _handleLock.ExitReadLock();
        }
    }

    private IReadOnlyList<AudioDeviceInfo> ReadDevices(bool isRecording)
    {
        var buf = new byte[16 * 1024];
        int len;
        _handleLock.EnterReadLock();
        try
        {
            if (_disposed || _handle == nint.Zero || !IsNativeAvailable) return [];
            len = isRecording
                ? NativeBridgeDll.gua_artc_get_recording_devices_json(_handle, buf, buf.Length)
                : NativeBridgeDll.gua_artc_get_playout_devices_json(_handle, buf, buf.Length);
        }
        finally
        {
            _handleLock.ExitReadLock();
        }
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
        var buf = new byte[1024];
        int len;
        _handleLock.EnterReadLock();
        try
        {
            if (_disposed || _handle == nint.Zero || !IsNativeAvailable) return null;
            len = isRecording
                ? NativeBridgeDll.gua_artc_get_current_recording_device(_handle, buf, buf.Length)
                : NativeBridgeDll.gua_artc_get_current_playout_device(_handle, buf, buf.Length);
        }
        finally
        {
            _handleLock.ExitReadLock();
        }
        return len > 0 ? Encoding.UTF8.GetString(buf, 0, len) : null;
    }

    private void DispatchConnectionStateAsync(long expectedGen, VoiceConnectionState state, string? hint, bool ignoreGenCheck = false)
    {
        // 一律异步派发到线程池，杜绝原生回调内联重入 NativeVoiceEngine / 锁导致自死锁
        ThreadPool.QueueUserWorkItem(_ =>
        {
            if (_disposed) return;
            if (!ignoreGenCheck && Volatile.Read(ref _nativeActiveJoinGen) != expectedGen) return;
            if (ignoreGenCheck && Volatile.Read(ref _requestedJoinGen) != expectedGen) return;
            ConnectionStateChanged?.Invoke(state, hint);
        });
    }

    private void OnJoinResult(nint _, int result, string channelId, string userId)
    {
        var activeGen = Volatile.Read(ref _nativeActiveJoinGen);
        if (_disposed || activeGen == 0) return;

        var activeRoom = _activeRoomId;
        if (string.IsNullOrEmpty(activeRoom) ||
            (!string.IsNullOrEmpty(channelId) && !string.Equals(channelId, activeRoom, StringComparison.Ordinal)))
        {
            return;
        }
        if (result == 0)
        {
            DispatchConnectionStateAsync(activeGen, VoiceConnectionState.Connected, null);
        }
        else
        {
            DispatchConnectionStateAsync(activeGen, VoiceConnectionState.Failed, "进入语音房间失败，请稍后重试");
        }
    }

    private void OnLeaveResult(nint _, int result)
    {
        // 忽略旧房间延迟到达的退房回调，避免覆盖新房间连接状态
        if (_disposed || Volatile.Read(ref _nativeActiveJoinGen) != 0) return;
    }

    private void OnConnectionStatus(nint _, int status, int reason)
    {
        var activeGen = Volatile.Read(ref _nativeActiveJoinGen);
        if (_disposed || activeGen == 0 || string.IsNullOrEmpty(_activeRoomId)) return;

        switch (status)
        {
            case NativeBridgeDll.ArtcConnConnected:
                DispatchConnectionStateAsync(activeGen, VoiceConnectionState.Connected, null);
                break;
            case NativeBridgeDll.ArtcConnReconnecting:
                DispatchConnectionStateAsync(activeGen, VoiceConnectionState.Reconnecting, "正在重连…");
                break;
            case NativeBridgeDll.ArtcConnFailed:
                DispatchConnectionStateAsync(activeGen, VoiceConnectionState.Failed, "语音连接已断开");
                break;
        }
    }

    private void OnPeerPresence(nint _, string uid, int isOnline)
    {
        var activeGen = Volatile.Read(ref _nativeActiveJoinGen);
        if (_disposed || activeGen == 0 || string.IsNullOrWhiteSpace(uid)) return;
        if (isOnline != 0) RemoteUserOnline?.Invoke(uid);
        else RemoteUserOffline?.Invoke(uid);
    }

    private void OnDataChannelMsg(nint _, string uid, nint data, int length)
    {
        var activeGen = Volatile.Read(ref _nativeActiveJoinGen);
        if (_disposed || activeGen == 0 || data == nint.Zero || length <= 0 || length > 4096) return;
        var bytes = new byte[length];
        Marshal.Copy(data, bytes, 0, length);
        DataChannelMessageReceived?.Invoke(uid, bytes);
    }

    private void OnAudioVolume(nint _, string uid, int isSpeaking, int volume)
    {
        var activeGen = Volatile.Read(ref _nativeActiveJoinGen);
        if (_disposed || activeGen == 0 || string.IsNullOrWhiteSpace(uid)) return;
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
        Interlocked.Increment(ref _requestedJoinGen);
        Volatile.Write(ref _nativeActiveJoinGen, 0);
        _activeRoomId = null;

        try { _voiceQueue.CompleteAdding(); } catch { /* ignore */ }
        _initTcs.TrySetResult();

        if (_handleLock.TryEnterWriteLock(TimeSpan.FromMilliseconds(250)))
        {
            try
            {
                DestroyHandleLocked();
            }
            finally
            {
                _handleLock.ExitWriteLock();
            }
        }
        else
        {
            // 若后台原生调用尚未返回，不阻塞关窗 UI 线程，转交后台线程安全收尾销毁
            _ = Task.Run(() =>
            {
                _handleLock.EnterWriteLock();
                try
                {
                    DestroyHandleLocked();
                }
                finally
                {
                    _handleLock.ExitWriteLock();
                }
            });
        }
    }

    private void DestroyHandleLocked()
    {
        if (_handle != nint.Zero)
        {
            var h = _handle;
            _handle = nint.Zero;
            try { NativeBridgeDll.gua_artc_destroy(h); } catch { /* ignore */ }
        }
    }
}

public sealed class NativeLiveStreamPlayer : ILiveStreamPlayer
{
    public event Action<LivePlayerState, string?>? StateChanged;
    public event Action<int, int>? VideoSizeChanged;

    private readonly ReaderWriterLockSlim _handleLock = new();
    private readonly TaskCompletionSource _initTcs = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly NativeBridgeDll.RtsStateCb _stateCb;
    private readonly NativeBridgeDll.RtsVideoSizeCb _sizeCb;
    private nint _handle;
    private bool _isNativeAvailable;
    private volatile bool _disposed;

    public bool IsNativeAvailable => Volatile.Read(ref _isNativeAvailable);

    public NativeLiveStreamPlayer()
    {
        _stateCb = (_, state, msg) =>
        {
            if (_disposed) return;
            StateChanged?.Invoke((LivePlayerState)Math.Clamp(state, 0, 4), string.IsNullOrEmpty(msg) ? null : msg);
        };
        _sizeCb = (_, w, h) =>
        {
            if (_disposed) return;
            VideoSizeChanged?.Invoke(w, h);
        };

        // 后台异步创建 D3D11/RTS 原生上下文，避免启动期阻塞 UI 线程
        _ = Task.Run(InitializeNativeAsync);
    }

    public Task EnsureInitializedAsync() => _initTcs.Task;

    private void InitializeNativeAsync()
    {
        try
        {
            if (_disposed) return;
            var caps = NativeBridgeDll.TryGetCapabilities();
            var available = (caps & NativeBridgeDll.CapRts) != 0 && (caps & NativeBridgeDll.CapFfmpeg) != 0;
            Volatile.Write(ref _isNativeAvailable, available);

            if (File.Exists(Path.Combine(AppContext.BaseDirectory, "Gua.NativeBridge.dll")))
            {
                var cbs = new NativeBridgeDll.RtsCallbacks
                {
                    UserData = nint.Zero,
                    OnStateChanged = _stateCb,
                    OnVideoSizeChanged = _sizeCb,
                };
                var created = NativeBridgeDll.gua_rts_create(ref cbs);
                _handleLock.EnterWriteLock();
                try
                {
                    if (_disposed)
                    {
                        if (created != nint.Zero)
                        {
                            try { NativeBridgeDll.gua_rts_destroy(created); } catch { /* ignore */ }
                        }
                    }
                    else
                    {
                        _handle = created;
                    }
                }
                finally
                {
                    _handleLock.ExitWriteLock();
                }
            }
        }
        catch
        {
            Volatile.Write(ref _isNativeAvailable, false);
        }
        finally
        {
            _initTcs.TrySetResult();
        }
    }

    public void AttachSwapChainPanel(nint swapChainPanelUnknown)
    {
        _handleLock.EnterReadLock();
        try
        {
            if (!_disposed && _handle != nint.Zero)
            {
                NativeBridgeDll.gua_rts_attach_swapchain_panel(_handle, swapChainPanelUnknown);
            }
        }
        finally
        {
            _handleLock.ExitReadLock();
        }
    }

    public void ResizeSurface(int width, int height)
    {
        _handleLock.EnterReadLock();
        try
        {
            if (!_disposed && _handle != nint.Zero)
            {
                NativeBridgeDll.gua_rts_resize(_handle, width, height);
            }
        }
        finally
        {
            _handleLock.ExitReadLock();
        }
    }

    public void Start(string artcUrl, float volume, bool muted)
    {
        var unavailable = false;
        _handleLock.EnterReadLock();
        try
        {
            if (_disposed || _handle == nint.Zero)
            {
                unavailable = true;
            }
            else
            {
                NativeBridgeDll.gua_rts_start(_handle, artcUrl, volume, muted ? 1 : 0);
            }
        }
        finally
        {
            _handleLock.ExitReadLock();
        }

        if (unavailable && !_disposed)
        {
            ThreadPool.QueueUserWorkItem(_ =>
            {
                if (!_disposed)
                {
                    StateChanged?.Invoke(LivePlayerState.Error, "播放引擎尚未就绪");
                }
            });
        }
    }

    public void Stop()
    {
        _handleLock.EnterReadLock();
        try
        {
            if (!_disposed && _handle != nint.Zero)
            {
                NativeBridgeDll.gua_rts_stop(_handle);
            }
        }
        finally
        {
            _handleLock.ExitReadLock();
        }
    }

    public void SetVolume(float volume)
    {
        _handleLock.EnterReadLock();
        try
        {
            if (!_disposed && _handle != nint.Zero)
            {
                NativeBridgeDll.gua_rts_set_volume(_handle, volume);
            }
        }
        finally
        {
            _handleLock.ExitReadLock();
        }
    }

    public void SetMuted(bool muted)
    {
        _handleLock.EnterReadLock();
        try
        {
            if (!_disposed && _handle != nint.Zero)
            {
                NativeBridgeDll.gua_rts_set_muted(_handle, muted ? 1 : 0);
            }
        }
        finally
        {
            _handleLock.ExitReadLock();
        }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _initTcs.TrySetResult();

        // 在 UI 线程先解绑 SwapChainPanel 并静音，不等待可能阻塞在 rts->open/read 的后台操作
        if (_handleLock.TryEnterReadLock(TimeSpan.FromMilliseconds(50)))
        {
            try
            {
                if (_handle != nint.Zero)
                {
                    try { NativeBridgeDll.gua_rts_set_muted(_handle, 1); } catch { /* ignore */ }
                    try { NativeBridgeDll.gua_rts_attach_swapchain_panel(_handle, nint.Zero); } catch { /* ignore */ }
                }
            }
            finally
            {
                _handleLock.ExitReadLock();
            }
        }

        // 有界等待写锁：若后台正卡在 rts->open/read 中，转交后台线程释放，避免关窗无限挂起 UI 线程
        if (_handleLock.TryEnterWriteLock(TimeSpan.FromMilliseconds(250)))
        {
            try
            {
                DestroyHandleLocked();
            }
            finally
            {
                _handleLock.ExitWriteLock();
            }
        }
        else
        {
            _ = Task.Run(() =>
            {
                _handleLock.EnterWriteLock();
                try
                {
                    DestroyHandleLocked();
                }
                finally
                {
                    _handleLock.ExitWriteLock();
                }
            });
        }
    }

    private void DestroyHandleLocked()
    {
        if (_handle != nint.Zero)
        {
            var h = _handle;
            _handle = nint.Zero;
            try { NativeBridgeDll.gua_rts_destroy(h); } catch { /* ignore */ }
        }
    }
}
