using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;
using Gua.Core.Config;

namespace Gua.Core.Network;

public sealed record ErtmpPushTarget(
    [property: JsonPropertyName("server")] string Server,
    [property: JsonPropertyName("streamKey")] string StreamKey,
    [property: JsonPropertyName("fullUrl")] string FullUrl);

public sealed record LivePushCredentialsResponse(
    [property: JsonPropertyName("ertmp")] ErtmpPushTarget Ertmp,
    [property: JsonPropertyName("whipUrl")] string WhipUrl,
    [property: JsonPropertyName("expireAt")] long ExpireAt = 0);

/// <summary>
/// ESA 边缘存储读链接同步 HMAC-SHA256 签名工具（对齐 specs/signing.md §3 与 specs/edge-api.md §3.3）。
/// </summary>
public static partial class EdgeMediaSigner
{
    private const long SignedGetWindowSec = 1800;

    [GeneratedRegex(@"^[0-9]{8}/[a-zA-Z0-9._-]{1,64}$", RegexOptions.Compiled)]
    private static partial Regex StoragePathRegex();

    public static string ComputeMediaSignature(string appToken, string storagePath, long expSec)
    {
        var payload = $"storage/{storagePath}:{expSec}";
        var keyBytes = Encoding.UTF8.GetBytes(appToken);
        var dataBytes = Encoding.UTF8.GetBytes(payload);
        var hash = HMACSHA256.HashData(keyBytes, dataBytes);
        return Convert.ToHexString(hash).ToLowerInvariant();
    }

    public static string ResolveSignedMediaUrl(
        CloudConfig config,
        string rawUrl,
        long? nowSec = null,
        long? expOverrideSec = null)
    {
        if (string.IsNullOrWhiteSpace(rawUrl) || !config.IsConfigured) return rawUrl;
        if (rawUrl.Contains("sig=", StringComparison.Ordinal)) return rawUrl;

        var storagePrefix = $"{config.NormalizedBaseUrl}/storage/";
        if (!rawUrl.StartsWith(storagePrefix, StringComparison.OrdinalIgnoreCase)) return rawUrl;

        var rest = rawUrl[storagePrefix.Length..].Split(['?', '#'])[0];
        if (!StoragePathRegex().IsMatch(rest) || rest.Contains("..", StringComparison.Ordinal)) return rawUrl;

        var now = nowSec ?? DateTimeOffset.UtcNow.ToUnixTimeSeconds();
        var exp = expOverrideSec ?? ((now / SignedGetWindowSec) + 2) * SignedGetWindowSec;
        var sig = ComputeMediaSignature(config.NormalizedAppToken, rest, exp);
        return $"{storagePrefix}{rest}?exp={exp}&sig={sig}";
    }
}

/// <summary>
/// 阿里云 ESA 边缘函数 API 客户端（按需拉取 ARTC Token 与直播推/拉流凭证）。
/// </summary>
public sealed class EdgeApiClient : IDisposable
{
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNameCaseInsensitive = true,
    };

    private sealed record ArtcTokenRequest(
        [property: JsonPropertyName("channelId")] string ChannelId,
        [property: JsonPropertyName("userId")] string UserId);

    private sealed record ArtcTokenResponse(
        [property: JsonPropertyName("token")] string Token,
        [property: JsonPropertyName("expireAt")] long ExpireAt = 0);

    private sealed record LiveStreamRequest(
        [property: JsonPropertyName("streamName")] string StreamName);

    private sealed record LivePlayResponse(
        [property: JsonPropertyName("playUrl")] string PlayUrl,
        [property: JsonPropertyName("expireAt")] long ExpireAt = 0);

    private readonly CloudConfig _config;
    private readonly HttpClient _http;
    private readonly bool _ownsHttp;

    public EdgeApiClient(CloudConfig config, HttpClient? httpClient = null)
    {
        _config = config;
        _ownsHttp = httpClient is null;
        _http = httpClient ?? new HttpClient { Timeout = TimeSpan.FromSeconds(10) };
    }

    public async Task<string> FetchArtcTokenAsync(string channelId, string userId, CancellationToken ct = default)
    {
        var resp = await PostJsonAsync<ArtcTokenRequest, ArtcTokenResponse>(
            "/api/artc/token",
            new ArtcTokenRequest(channelId, userId),
            ct).ConfigureAwait(false);
        if (string.IsNullOrWhiteSpace(resp.Token))
        {
            throw new InvalidOperationException("语音连接凭证为空");
        }
        return resp.Token;
    }

    public async Task<LivePushCredentialsResponse> FetchLivePushCredentialsAsync(string streamName, CancellationToken ct = default)
    {
        var resp = await PostJsonAsync<LiveStreamRequest, LivePushCredentialsResponse>(
            "/api/live/push",
            new LiveStreamRequest(streamName),
            ct).ConfigureAwait(false);
        if (resp.Ertmp is null ||
            string.IsNullOrWhiteSpace(resp.Ertmp.Server) ||
            string.IsNullOrWhiteSpace(resp.Ertmp.StreamKey) ||
            string.IsNullOrWhiteSpace(resp.Ertmp.FullUrl) ||
            string.IsNullOrWhiteSpace(resp.WhipUrl))
        {
            throw new InvalidOperationException("推流地址返回不完整");
        }
        return resp;
    }

    public async Task<string> FetchLivePlayUrlAsync(string streamName, CancellationToken ct = default)
    {
        var resp = await PostJsonAsync<LiveStreamRequest, LivePlayResponse>(
            "/api/live/play",
            new LiveStreamRequest(streamName),
            ct).ConfigureAwait(false);
        if (string.IsNullOrWhiteSpace(resp.PlayUrl))
        {
            throw new InvalidOperationException("直播拉流地址为空");
        }
        return resp.PlayUrl;
    }

    private async Task<TResp> PostJsonAsync<TReq, TResp>(string path, TReq payload, CancellationToken ct)
    {
        if (!_config.IsConfigured)
        {
            throw new InvalidOperationException("服务暂未配置");
        }

        var url = $"{_config.NormalizedBaseUrl}{path}";
        var jsonBytes = JsonSerializer.SerializeToUtf8Bytes(payload, JsonOptions);
        using var req = new HttpRequestMessage(HttpMethod.Post, url)
        {
            Content = new ByteArrayContent(jsonBytes),
        };
        req.Content.Headers.ContentType = new System.Net.Http.Headers.MediaTypeHeaderValue("application/json")
        {
            CharSet = "utf-8",
        };
        req.Headers.TryAddWithoutValidation("X-Gua-Token", _config.NormalizedAppToken);

        using var resp = await _http.SendAsync(req, ct).ConfigureAwait(false);
        var raw = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
        if (!resp.IsSuccessStatusCode)
        {
            throw new InvalidOperationException($"服务请求失败 ({(int)resp.StatusCode})");
        }

        return JsonSerializer.Deserialize<TResp>(raw, JsonOptions)
            ?? throw new InvalidOperationException("服务响应解析失败");
    }

    public void Dispose()
    {
        if (_ownsHttp)
        {
            _http.Dispose();
        }
    }
}
