namespace Gua.Core.Config;

/// <summary>
/// 阿里云服务构建期配置（严禁在面向用户的 UI 中暴露配置页面，密钥仅通过构建期 props / 环境变量注入）。
/// </summary>
public sealed record CloudConfig(
    string ArtcAppId,
    string ArtcAppKey,
    string LivePushDomain,
    string LivePlayDomain,
    string LiveAppName,
    string LiveAuthKey,
    string OssEndpoint,
    string OssBucket,
    string OssAccessKeyId,
    string OssAccessKeySecret,
    string OssPublicBaseUrl)
{
    public static CloudConfig Empty => new(
        string.Empty,
        string.Empty,
        string.Empty,
        string.Empty,
        "gua",
        string.Empty,
        string.Empty,
        string.Empty,
        string.Empty,
        string.Empty,
        string.Empty);

    public bool IsArtcConfigured =>
        !string.IsNullOrWhiteSpace(ArtcAppId) && !string.IsNullOrWhiteSpace(ArtcAppKey);

    public bool IsLiveConfigured =>
        !string.IsNullOrWhiteSpace(LivePushDomain) &&
        !string.IsNullOrWhiteSpace(LivePlayDomain) &&
        !string.IsNullOrWhiteSpace(LiveAppName) &&
        !string.IsNullOrWhiteSpace(LiveAuthKey);

    public bool IsOssConfigured =>
        !string.IsNullOrWhiteSpace(OssEndpoint) &&
        !string.IsNullOrWhiteSpace(OssBucket) &&
        !string.IsNullOrWhiteSpace(OssAccessKeyId) &&
        !string.IsNullOrWhiteSpace(OssAccessKeySecret);

    public static CloudConfig FromEnvironment(Func<string, string?>? getter = null)
    {
        getter ??= Environment.GetEnvironmentVariable;
        static string Read(Func<string, string?> g, string key, string fallback = "") =>
            (g(key) ?? fallback).Trim();

        var appName = Read(getter, "GUA_LIVE_APP_NAME", "gua");
        if (string.IsNullOrWhiteSpace(appName)) appName = "gua";

        return new CloudConfig(
            ArtcAppId: Read(getter, "GUA_ARTC_APP_ID"),
            ArtcAppKey: Read(getter, "GUA_ARTC_APP_KEY"),
            LivePushDomain: Read(getter, "GUA_LIVE_PUSH_DOMAIN"),
            LivePlayDomain: Read(getter, "GUA_LIVE_PLAY_DOMAIN"),
            LiveAppName: appName,
            LiveAuthKey: Read(getter, "GUA_LIVE_AUTH_KEY"),
            OssEndpoint: Read(getter, "GUA_OSS_ENDPOINT"),
            OssBucket: Read(getter, "GUA_OSS_BUCKET"),
            OssAccessKeyId: Read(getter, "GUA_OSS_ACCESS_KEY_ID"),
            OssAccessKeySecret: Read(getter, "GUA_OSS_ACCESS_KEY_SECRET"),
            OssPublicBaseUrl: Read(getter, "GUA_OSS_PUBLIC_BASE_URL"));
    }
}
