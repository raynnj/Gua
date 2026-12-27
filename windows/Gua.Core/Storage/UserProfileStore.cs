using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Gua.Core.Protocol;

namespace Gua.Core.Storage;

public sealed record UserProfile(
    string Uid,
    string Nickname,
    int AvatarId,
    bool DefaultMicOn,
    float VoiceVolume = 1.0f,
    float LiveVolume = 0.65f,
    bool LiveMuted = false);

/// <summary>
/// 端侧轻量 JSON 用户配置持久化（严格遵守 AGENTS.md）：
/// - 仅保存本地身份与音频偏好（uid、昵称、预设头像 0..35、默认开麦、语音/直播音量与静音）
/// - 不持久化聊天消息（纯内存实时收发，退房清空），严禁保存最近访问房间历史
/// - 单锁串行 + 临时文件原子替换（atomic temp-file + replace）防写半截损坏
/// </summary>
public sealed class UserProfileStore : IDisposable
{
    private const float DefaultVoiceVolume = 1.0f;
    private const float DefaultLiveVolume = 0.65f;

    private static readonly JsonSerializerOptions SerializerOptions = new()
    {
        PropertyNameCaseInsensitive = true,
        WriteIndented = true,
        Encoder = System.Text.Encodings.Web.JavaScriptEncoder.UnsafeRelaxedJsonEscaping,
    };

    private sealed class ProfileDto
    {
        [JsonPropertyName("uid")]
        public string? Uid { get; set; }

        [JsonPropertyName("nickname")]
        public string? Nickname { get; set; }

        [JsonPropertyName("avatarId")]
        public int? AvatarId { get; set; }

        [JsonPropertyName("defaultMicOn")]
        public bool? DefaultMicOn { get; set; }

        [JsonPropertyName("voiceVolume")]
        public float? VoiceVolume { get; set; }

        [JsonPropertyName("liveVolume")]
        public float? LiveVolume { get; set; }

        [JsonPropertyName("liveMuted")]
        public bool? LiveMuted { get; set; }
    }

    private readonly string _filePath;
    private readonly object _gate = new();
    private bool _disposed;

    public UserProfileStore(string filePath)
    {
        if (string.IsNullOrWhiteSpace(filePath))
        {
            throw new ArgumentException("Profile file path must not be empty.", nameof(filePath));
        }
        _filePath = filePath;
    }

    public UserProfile LoadOrCreateProfile()
    {
        lock (_gate)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);

            if (File.Exists(_filePath))
            {
                try
                {
                    var raw = File.ReadAllText(_filePath, Encoding.UTF8);
                    var dto = JsonSerializer.Deserialize<ProfileDto>(raw, SerializerOptions);
                    if (dto is not null)
                    {
                        var needsPersist = string.IsNullOrWhiteSpace(dto.Uid);
                        var loaded = Sanitize(new UserProfile(
                            Uid: needsPersist ? GenerateShortUid() : dto.Uid!.Trim(),
                            Nickname: dto.Nickname ?? string.Empty,
                            AvatarId: dto.AvatarId ?? RandomNumberGenerator.GetInt32(0, ProtocolConstants.MaxAvatarId + 1),
                            DefaultMicOn: dto.DefaultMicOn ?? true,
                            VoiceVolume: dto.VoiceVolume ?? DefaultVoiceVolume,
                            LiveVolume: dto.LiveVolume ?? DefaultLiveVolume,
                            LiveMuted: dto.LiveMuted ?? ((dto.LiveVolume ?? DefaultLiveVolume) <= 0f)));

                        if (needsPersist)
                        {
                            WriteAtomicLocked(loaded);
                        }
                        return loaded;
                    }
                }
                catch
                {
                    // 文件损坏或格式非法时回退重建全新配置，不阻塞启动
                }
            }

            var created = new UserProfile(
                Uid: GenerateShortUid(),
                Nickname: string.Empty,
                AvatarId: RandomNumberGenerator.GetInt32(0, ProtocolConstants.MaxAvatarId + 1),
                DefaultMicOn: true,
                VoiceVolume: DefaultVoiceVolume,
                LiveVolume: DefaultLiveVolume,
                LiveMuted: false);

            WriteAtomicLocked(created);
            return created;
        }
    }

    public void SaveProfile(UserProfile profile)
    {
        ArgumentNullException.ThrowIfNull(profile);
        lock (_gate)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            WriteAtomicLocked(Sanitize(profile));
        }
    }

    private void WriteAtomicLocked(UserProfile profile)
    {
        var dir = Path.GetDirectoryName(_filePath);
        if (!string.IsNullOrWhiteSpace(dir))
        {
            Directory.CreateDirectory(dir);
        }

        var dto = new ProfileDto
        {
            Uid = profile.Uid,
            Nickname = profile.Nickname,
            AvatarId = profile.AvatarId,
            DefaultMicOn = profile.DefaultMicOn,
            VoiceVolume = profile.VoiceVolume,
            LiveVolume = profile.LiveVolume,
            LiveMuted = profile.LiveMuted,
        };

        var json = JsonSerializer.Serialize(dto, SerializerOptions);
        var tmpPath = $"{_filePath}.{Guid.NewGuid():N}.tmp";
        try
        {
            File.WriteAllText(tmpPath, json, new UTF8Encoding(encoderShouldEmitUTF8Identifier: false));
            File.Move(tmpPath, _filePath, overwrite: true);
        }
        catch
        {
            try
            {
                if (File.Exists(tmpPath)) File.Delete(tmpPath);
            }
            catch
            {
                // ignore temp cleanup failure
            }
            throw;
        }
    }

    public static string TruncateNicknameSafely(string? raw, int maxRunes = 16)
    {
        var trimmed = (raw ?? string.Empty).Trim();
        if (trimmed.Length == 0) return string.Empty;
        var sb = new StringBuilder(Math.Min(trimmed.Length, maxRunes * 2));
        var count = 0;
        foreach (var rune in trimmed.EnumerateRunes())
        {
            if (count >= maxRunes) break;
            sb.Append(rune);
            count++;
        }
        return sb.ToString();
    }

    private static UserProfile Sanitize(UserProfile profile)
    {
        var uid = string.IsNullOrWhiteSpace(profile.Uid) ? GenerateShortUid() : profile.Uid.Trim();
        var nick = TruncateNicknameSafely(profile.Nickname);

        var avatarId = Math.Clamp(profile.AvatarId, 0, ProtocolConstants.MaxAvatarId);
        var voiceVolume = float.IsFinite(profile.VoiceVolume)
            ? Math.Clamp(profile.VoiceVolume, 0f, 2.0f)
            : DefaultVoiceVolume;
        var liveVolume = float.IsFinite(profile.LiveVolume)
            ? Math.Clamp(profile.LiveVolume, 0f, 1.0f)
            : DefaultLiveVolume;
        var liveMuted = profile.LiveMuted || liveVolume <= 0f;

        return new UserProfile(
            Uid: uid,
            Nickname: nick,
            AvatarId: avatarId,
            DefaultMicOn: profile.DefaultMicOn,
            VoiceVolume: voiceVolume,
            LiveVolume: liveVolume,
            LiveMuted: liveMuted);
    }

    public static string GenerateShortUid() =>
        $"u_{Convert.ToHexString(RandomNumberGenerator.GetBytes(3)).ToLowerInvariant()}";

    public void Dispose()
    {
        lock (_gate)
        {
            _disposed = true;
        }
    }
}
