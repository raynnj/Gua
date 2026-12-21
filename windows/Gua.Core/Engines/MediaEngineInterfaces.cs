using System.Security.Cryptography;

namespace Gua.Core.Engines;

public sealed record AudioDeviceInfo(string DeviceId, string DeviceName);

public enum VoiceConnectionState
{
    Disconnected = 0,
    Connecting = 1,
    Connected = 2,
    Reconnecting = 3,
    Failed = 4,
}

/// <summary>
/// 语音与 DataChannel 引擎抽象（Windows 原生由 Gua.NativeBridge 封装 AliRTCSdk 实现）。
/// 闭麦严格使用 MuteLocalMic(true) 推静音帧，绝不停止音频推流导致 DataChannel 断链。
/// </summary>
public interface IVoiceEngine : IDisposable
{
    event Action<VoiceConnectionState, string?>? ConnectionStateChanged;
    event Action<string>? RemoteUserOnline;
    event Action<string>? RemoteUserOffline;
    event Action<string, byte[]>? DataChannelMessageReceived;
    event Action<IReadOnlyDictionary<string, bool>>? SpeakingStatesChanged;

    bool IsNativeAvailable { get; }

    Task EnsureInitializedAsync() => Task.CompletedTask;
    Task JoinRoomAsync(string appId, string appKey, string roomId, string userId, string userName, bool micEnabled);
    Task LeaveRoomAsync();

    void SetMicMuted(bool muted);
    void SetDeafened(bool deafened);
    void SetPlayoutVolume(float volume); // 0.0 .. 2.0

    bool SendDataChannelMessage(byte[] payload);

    IReadOnlyList<AudioDeviceInfo> GetRecordingDevices();
    IReadOnlyList<AudioDeviceInfo> GetPlayoutDevices();
    string? GetCurrentRecordingDeviceId();
    string? GetCurrentPlayoutDeviceId();
    bool SetRecordingDevice(string deviceId);
    bool SetPlayoutDevice(string deviceId);
}

public enum LivePlayerState
{
    Idle = 0,
    Connecting = 1,
    Playing = 2,
    Reconnecting = 3,
    Error = 4,
}

/// <summary>
/// 亚秒级 RTS 2.0 直播播放器抽象（Windows 原生由 Gua.NativeBridge 封装 RtsSDK + FFmpeg D3D11VA + WASAPI 实现）。
/// 支持独立软件音量调节，互不干扰语音音量。
/// </summary>
public interface ILiveStreamPlayer : IDisposable
{
    event Action<LivePlayerState, string?>? StateChanged;
    event Action<int, int>? VideoSizeChanged;

    bool IsNativeAvailable { get; }

    Task EnsureInitializedAsync() => Task.CompletedTask;
    void AttachSwapChainPanel(nint swapChainPanelUnknown);
    void ResizeSurface(int width, int height);
    void Start(string artcUrl, float volume, bool muted);
    void Stop();
    void SetVolume(float volume); // 0.0 .. 1.0
    void SetMuted(bool muted);
}

/// <summary>
/// 兼容 Crockford Base32 的全局唯一短 ULID 生成器（用于消息主键去重）。
/// </summary>
public static class UlidGenerator
{
    private const string Crockford = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";

    public static string NewUlid(long? timestampMs = null)
    {
        var ts = timestampMs ?? DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        Span<char> chars = stackalloc char[26];

        // 48-bit timestamp -> 10 Base32 chars
        for (var i = 9; i >= 0; i--)
        {
            chars[i] = Crockford[(int)(ts & 31)];
            ts >>= 5;
        }

        // 80-bit random -> 16 Base32 chars
        Span<byte> rand = stackalloc byte[10];
        RandomNumberGenerator.Fill(rand);
        chars[10] = Crockford[(rand[0] & 0xF8) >> 3];
        chars[11] = Crockford[((rand[0] & 0x07) << 2) | ((rand[1] & 0xC0) >> 6)];
        chars[12] = Crockford[(rand[1] & 0x3E) >> 1];
        chars[13] = Crockford[((rand[1] & 0x01) << 4) | ((rand[2] & 0xF0) >> 4)];
        chars[14] = Crockford[((rand[2] & 0x0F) << 1) | ((rand[3] & 0x80) >> 7)];
        chars[15] = Crockford[(rand[3] & 0x7C) >> 2];
        chars[16] = Crockford[((rand[3] & 0x03) << 3) | ((rand[4] & 0xE0) >> 5)];
        chars[17] = Crockford[rand[4] & 0x1F];
        chars[18] = Crockford[(rand[5] & 0xF8) >> 3];
        chars[19] = Crockford[((rand[5] & 0x07) << 2) | ((rand[6] & 0xC0) >> 6)];
        chars[20] = Crockford[(rand[6] & 0x3E) >> 1];
        chars[21] = Crockford[((rand[6] & 0x01) << 4) | ((rand[7] & 0xF0) >> 4)];
        chars[22] = Crockford[((rand[7] & 0x0F) << 1) | ((rand[8] & 0x80) >> 7)];
        chars[23] = Crockford[(rand[8] & 0x7C) >> 2];
        chars[24] = Crockford[((rand[8] & 0x03) << 3) | ((rand[9] & 0xE0) >> 5)];
        chars[25] = Crockford[rand[9] & 0x1F];

        return new string(chars);
    }

    public static string GenerateRandomRoomId()
    {
        const string alphabet = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
        Span<char> chars = stackalloc char[6];
        for (var i = 0; i < chars.Length; i++)
        {
            chars[i] = alphabet[RandomNumberGenerator.GetInt32(alphabet.Length)];
        }
        return new string(chars);
    }
}
