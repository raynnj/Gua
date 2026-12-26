namespace Gua.Core.Config;

/// <summary>
/// ESA 边缘函数后端构建期配置（所有阿里云永久密钥均托管于 ESA 加密函数变量，严禁在 UI 中暴露配置页面）。
/// </summary>
public sealed record CloudConfig(
    string ApiBaseUrl,
    string AppToken)
{
    public static CloudConfig Empty => new(string.Empty, string.Empty);

    public string NormalizedBaseUrl => (ApiBaseUrl ?? string.Empty).Trim().TrimEnd('/');

    public string NormalizedAppToken => (AppToken ?? string.Empty).Trim();

    public bool IsConfigured =>
        !string.IsNullOrWhiteSpace(NormalizedBaseUrl) &&
        !string.IsNullOrWhiteSpace(NormalizedAppToken);

    public static CloudConfig FromEnvironment(Func<string, string?>? getter = null)
    {
        getter ??= Environment.GetEnvironmentVariable;
        static string Read(Func<string, string?> g, string key) => (g(key) ?? string.Empty).Trim();

        return new CloudConfig(
            ApiBaseUrl: Read(getter, "GUA_API_BASE_URL"),
            AppToken: Read(getter, "GUA_APP_TOKEN"));
    }
}
