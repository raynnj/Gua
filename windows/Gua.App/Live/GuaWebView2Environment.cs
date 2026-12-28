using Microsoft.Web.WebView2.Core;

namespace Gua.App.Live;

/// <summary>
/// 进程级共享 WebView2 环境工厂：
/// - 统一将 UserDataFolder 指向 %LOCALAPPDATA%\Gua\WebView2，避免非打包应用装入只读目录报错
/// - 供直播 WebView2（gua.local）与小游戏 WebView2（games.gua.local）共用同一套环境参数，
///   彻底杜绝同目录不同 EnvironmentOptions 导致的 HRESULT 0x8007139F 崩溃。
/// </summary>
internal static class GuaWebView2Environment
{
    private static readonly object Gate = new();
    private static Task<CoreWebView2Environment>? _sharedTask;

    public static Task<CoreWebView2Environment> GetSharedAsync()
    {
        lock (Gate)
        {
            if (_sharedTask is null || _sharedTask.IsFaulted || _sharedTask.IsCanceled)
            {
                _sharedTask = CreateAsync();
            }
            return _sharedTask;
        }
    }

    private static async Task<CoreWebView2Environment> CreateAsync()
    {
        var userDataFolder = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Gua",
            "WebView2");
        Directory.CreateDirectory(userDataFolder);

        var options = new CoreWebView2EnvironmentOptions
        {
            AdditionalBrowserArguments = "--autoplay-policy=no-user-gesture-required",
        };
        return await CoreWebView2Environment.CreateWithOptionsAsync(
            string.Empty,
            userDataFolder,
            options);
    }
}
