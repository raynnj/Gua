using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace Gua.Core.Signing;

public sealed record ErtmpPushTarget(string Server, string StreamKey, string FullUrl);

/// <summary>
/// 阿里云签名算法（100% 对齐 specs/signing.md）：
/// - ARTC 单参数 Base64 Token（SHA-256）
/// - 视频直播 A 类 URL 鉴权（MD5）：OBS eRTMP 推流、OBS WHIP 推流、RTS 2.0 artc:// 拉流
/// </summary>
public static class AliyunSigner
{
    public static string Sha256Hex(string input)
    {
        var hash = SHA256.HashData(Encoding.UTF8.GetBytes(input));
        return Convert.ToHexString(hash).ToLowerInvariant();
    }

    public static string Md5Hex(string input)
    {
        var hash = MD5.HashData(Encoding.UTF8.GetBytes(input));
        return Convert.ToHexString(hash).ToLowerInvariant();
    }

    public static string ComputeArtcTokenHash(
        string appId,
        string appKey,
        string channelId,
        string userId,
        long timestampSec,
        string nonce = "")
    {
        var raw = $"{appId}{appKey}{channelId}{userId}{nonce}{timestampSec}";
        return Sha256Hex(raw);
    }

    public static string BuildArtcBase64Token(
        string appId,
        string appKey,
        string channelId,
        string userId,
        long? timestampSec = null,
        string nonce = "")
    {
        var ts = timestampSec ?? DateTimeOffset.UtcNow.ToUnixTimeSeconds() + 24 * 3600;
        var token = ComputeArtcTokenHash(appId, appKey, channelId, userId, ts, nonce);
        var payload = new
        {
            appid = appId,
            channelid = channelId,
            userid = userId,
            nonce,
            timestamp = ts,
            token,
        };
        var json = JsonSerializer.Serialize(payload);
        return Convert.ToBase64String(Encoding.UTF8.GetBytes(json));
    }

    public static string BuildLiveAuthKey(
        string appName,
        string streamName,
        string authKey,
        long? timestampSec = null,
        string rand = "0",
        string uid = "0")
    {
        var ts = timestampSec ?? DateTimeOffset.UtcNow.ToUnixTimeSeconds() + 3600;
        var uri = $"/{appName}/{streamName}";
        var sstring = $"{uri}-{ts}-{rand}-{uid}-{authKey}";
        var md5Hash = Md5Hex(sstring);
        return $"{ts}-{rand}-{uid}-{md5Hash}";
    }

    public static ErtmpPushTarget BuildErtmpPushTarget(
        string pushDomain,
        string appName,
        string streamName,
        string authKey,
        long? timestampSec = null,
        string rand = "0")
    {
        var domain = StripScheme(pushDomain);
        var auth = BuildLiveAuthKey(appName, streamName, authKey, timestampSec, rand);
        var server = $"rtmp://{domain}/{appName}";
        var streamKey = $"{streamName}?auth_key={auth}";
        var fullUrl = $"{server}/{streamKey}";
        return new ErtmpPushTarget(server, streamKey, fullUrl);
    }

    public static string BuildWhipPushUrl(
        string pushDomain,
        string appName,
        string streamName,
        string authKey,
        long? timestampSec = null,
        string rand = "0")
    {
        var domain = StripScheme(pushDomain);
        var auth = BuildLiveAuthKey(appName, streamName, authKey, timestampSec, rand);
        return $"https://{domain}/{appName}/{streamName}?auth_key={auth}";
    }

    public static string BuildRtsPlayUrl(
        string playDomain,
        string appName,
        string streamName,
        string authKey,
        long? timestampSec = null,
        string rand = "0")
    {
        var domain = StripScheme(playDomain);
        var auth = BuildLiveAuthKey(appName, streamName, authKey, timestampSec, rand);
        return $"artc://{domain}/{appName}/{streamName}?auth_key={auth}";
    }

    private static string StripScheme(string host)
    {
        var trimmed = host.Trim();
        foreach (var prefix in new[] { "artc://", "rtmp://", "rtmps://", "https://", "http://" })
        {
            if (trimmed.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
            {
                trimmed = trimmed[prefix.Length..];
                break;
            }
        }
        return trimmed.TrimEnd('/');
    }
}
