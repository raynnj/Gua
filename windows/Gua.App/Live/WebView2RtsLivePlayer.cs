using System.Text.Json;
using Gua.Core.Engines;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml.Controls;
using Microsoft.Web.WebView2.Core;
using Windows.UI;

namespace Gua.App.Live;

/// <summary>
/// Windows 11 直播播放器（内置 Edge WebView2 + 阿里云 Web RTS SDK，与 macOS 端一致）：
/// - 全部交互收敛在 WinUI 3 UI 线程执行，无跨线程锁与裸指针生命周期风险
/// - 首次观看直播时懒加载 WebView2，仅语音聊天时零额外浏览器进程开销
/// - 通过虚拟域名 https://gua.local/ 离线加载本地 HTML 与 aliyun-rts-sdk.js（CDN 兜底）
/// - 将 UserDataFolder 指向 %LOCALAPPDATA%\Gua\WebView2，避免安装目录只读权限问题
/// </summary>
public sealed class WebView2RtsLivePlayer : ILiveStreamPlayer
{
    private const string VirtualHostName = "gua.local";
    private const string PlayerPageUrl = "https://gua.local/rts-player.html";

    public event Action<LivePlayerState, string?>? StateChanged;
    public event Action<int, int>? VideoSizeChanged;

    private readonly DispatcherQueue _dispatcher;
    private readonly string _liveAssetsDir;

    private WebView2? _webView;
    private CoreWebView2? _core;
    private Task? _initTask;
    private bool _pageReady;
    private bool _navigationInFlight;
    private bool _disposed;

    private string? _pendingUrl;
    private int _playCommandSeq;
    private int _lastDispatchedSeq;
    private int _activeReqId;
    private float _volume = 0.7f;
    private bool _muted;

    public bool IsNativeAvailable => true;

    public WebView2RtsLivePlayer(DispatcherQueue dispatcher, string? liveAssetsDir = null)
    {
        _dispatcher = dispatcher;
        _liveAssetsDir = liveAssetsDir ?? Path.Combine(AppContext.BaseDirectory, "Assets", "live");
    }

    public void AttachWebView(WebView2 webView)
    {
        RunOnUi(() =>
        {
            if (_disposed || ReferenceEquals(_webView, webView)) return;
            _webView = webView;
            _webView.DefaultBackgroundColor = Color.FromArgb(255, 0x05, 0x07, 0x0B);

            if (!string.IsNullOrWhiteSpace(_pendingUrl))
            {
                _ = EnsureInitializedAndDispatchAsync();
            }
        });
    }

    public void Start(string artcUrl, float volume, bool muted)
    {
        RunOnUi(() =>
        {
            if (_disposed) return;
            _volume = Math.Clamp(volume, 0f, 1f);
            _muted = muted;
            _pendingUrl = artcUrl;

            if (string.IsNullOrWhiteSpace(artcUrl))
            {
                StopOnUi();
                return;
            }

            _playCommandSeq++;
            _activeReqId = _playCommandSeq;
            StateChanged?.Invoke(LivePlayerState.Connecting, null);
            _ = EnsureInitializedAndDispatchAsync();
        });
    }

    public void Stop()
    {
        RunOnUi(StopOnUi);
    }

    public void SetVolume(float volume)
    {
        RunOnUi(() =>
        {
            if (_disposed) return;
            _volume = Math.Clamp(volume, 0f, 1f);
            if (_pageReady && _core is not null)
            {
                PostCommand(new { cmd = "volume", volume = _volume });
            }
        });
    }

    public void SetMuted(bool muted)
    {
        RunOnUi(() =>
        {
            if (_disposed) return;
            _muted = muted;
            if (_pageReady && _core is not null)
            {
                PostCommand(new { cmd = "muted", muted = _muted });
            }
        });
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _pendingUrl = null;
        _activeReqId = 0;
        _pageReady = false;
        _navigationInFlight = false;

        RunOnUi(() =>
        {
            DetachCore(sendStop: true);
            if (_webView is not null)
            {
                try { _webView.Close(); } catch { /* ignore */ }
                _webView = null;
            }
        });
    }

    private void DetachCore(bool sendStop)
    {
        var core = _core;
        if (core is not null)
        {
            if (sendStop)
            {
                try { PostCommand(new { cmd = "stop", notifyIdle = false }); } catch { /* ignore */ }
            }
            core.WebMessageReceived -= OnWebMessageReceived;
            core.NavigationCompleted -= OnNavigationCompleted;
            core.NewWindowRequested -= OnNewWindowRequested;
            core.ProcessFailed -= OnProcessFailed;
            _core = null;
        }
        _initTask = null;
        _pageReady = false;
        _navigationInFlight = false;
        _lastDispatchedSeq = 0;
    }

    private void StopOnUi()
    {
        _pendingUrl = null;
        _activeReqId = 0;
        _lastDispatchedSeq = 0;
        if (_pageReady && _core is not null)
        {
            PostCommand(new { cmd = "stop", notifyIdle = false });
        }
        if (!_disposed)
        {
            StateChanged?.Invoke(LivePlayerState.Idle, null);
        }
    }

    private async Task EnsureInitializedAndDispatchAsync()
    {
        if (_disposed || _webView is null) return;

        if (_pageReady && _core is not null)
        {
            DispatchPendingPlay();
            return;
        }

        if (_core is not null && !_pageReady)
        {
            if (!_navigationInFlight)
            {
                _navigationInFlight = true;
                try
                {
                    _core.Navigate(PlayerPageUrl);
                }
                catch
                {
                    _navigationInFlight = false;
                    if (!_disposed && !string.IsNullOrWhiteSpace(_pendingUrl))
                    {
                        StateChanged?.Invoke(LivePlayerState.Error, "直播画面加载失败，请点击重试");
                    }
                }
            }
            return;
        }

        if (_initTask is null)
        {
            _initTask = InitializeWebViewAsync();
        }

        try
        {
            await _initTask;
        }
        catch
        {
            _initTask = null;
            _navigationInFlight = false;
            if (!_disposed && !string.IsNullOrWhiteSpace(_pendingUrl))
            {
                StateChanged?.Invoke(LivePlayerState.Error, "直播画面暂时无法加载，请稍后重试");
            }
            return;
        }

        if (!_disposed && _pageReady && _core is not null)
        {
            DispatchPendingPlay();
        }
    }

    private async Task InitializeWebViewAsync()
    {
        var webView = _webView;
        if (_disposed || webView is null) return;

        var userDataFolder = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Gua",
            "WebView2");
        Directory.CreateDirectory(userDataFolder);

        var options = new CoreWebView2EnvironmentOptions
        {
            AdditionalBrowserArguments = "--autoplay-policy=no-user-gesture-required",
        };
        var env = await CoreWebView2Environment.CreateWithOptionsAsync(
            string.Empty,
            userDataFolder,
            options);

        if (_disposed || !ReferenceEquals(_webView, webView)) return;

        await webView.EnsureCoreWebView2Async(env);
        if (_disposed || !ReferenceEquals(_webView, webView) || webView.CoreWebView2 is null) return;

        var core = webView.CoreWebView2;
        _core = core;

        var settings = core.Settings;
        settings.AreDefaultContextMenusEnabled = false;
        settings.AreDevToolsEnabled = false;
        settings.IsStatusBarEnabled = false;
        settings.IsZoomControlEnabled = false;
        settings.AreBrowserAcceleratorKeysEnabled = false;

        core.WebMessageReceived += OnWebMessageReceived;
        core.NavigationCompleted += OnNavigationCompleted;
        core.NewWindowRequested += OnNewWindowRequested;
        core.ProcessFailed += OnProcessFailed;

        if (Directory.Exists(_liveAssetsDir))
        {
            core.SetVirtualHostNameToFolderMapping(
                VirtualHostName,
                _liveAssetsDir,
                CoreWebView2HostResourceAccessKind.Allow);
            _navigationInFlight = true;
            core.Navigate(PlayerPageUrl);
        }
        else
        {
            throw new DirectoryNotFoundException($"Live player assets directory not found: {_liveAssetsDir}");
        }
    }

    private void OnNewWindowRequested(CoreWebView2 sender, CoreWebView2NewWindowRequestedEventArgs args)
    {
        args.Handled = true;
    }

    private void OnProcessFailed(CoreWebView2 sender, CoreWebView2ProcessFailedEventArgs args)
    {
        if (_disposed || !ReferenceEquals(sender, _core)) return;
        DetachCore(sendStop: false);
        if (!string.IsNullOrWhiteSpace(_pendingUrl))
        {
            StateChanged?.Invoke(LivePlayerState.Error, "直播画面渲染异常，请点击重试");
        }
    }

    private void OnNavigationCompleted(CoreWebView2 sender, CoreWebView2NavigationCompletedEventArgs args)
    {
        if (_disposed || !ReferenceEquals(sender, _core)) return;
        _navigationInFlight = false;
        if (!args.IsSuccess && !string.IsNullOrWhiteSpace(_pendingUrl))
        {
            StateChanged?.Invoke(LivePlayerState.Error, "直播画面加载失败，请点击重试");
        }
    }

    private void OnWebMessageReceived(CoreWebView2 sender, CoreWebView2WebMessageReceivedEventArgs args)
    {
        if (_disposed || !ReferenceEquals(sender, _core)) return;
        try
        {
            var raw = args.TryGetWebMessageAsString();
            if (string.IsNullOrWhiteSpace(raw)) return;

            using var doc = JsonDocument.Parse(raw);
            var root = doc.RootElement;
            if (!root.TryGetProperty("type", out var typeProp)) return;
            var type = typeProp.GetString();

            var msgReqId = root.TryGetProperty("reqId", out var reqProp) && reqProp.TryGetInt32(out var parsedReqId)
                ? parsedReqId
                : 0;

            switch (type)
            {
                case "ready":
                    _pageReady = true;
                    _navigationInFlight = false;
                    DispatchPendingPlay();
                    break;

                case "size":
                    if (_activeReqId == 0 || (msgReqId != 0 && msgReqId != _activeReqId)) return;
                    if (root.TryGetProperty("width", out var wProp) &&
                        root.TryGetProperty("height", out var hProp))
                    {
                        var w = wProp.GetInt32();
                        var h = hProp.GetInt32();
                        if (w > 0 && h > 0)
                        {
                            VideoSizeChanged?.Invoke(w, h);
                        }
                    }
                    break;

                case "state":
                    if (_activeReqId == 0 || (msgReqId != 0 && msgReqId != _activeReqId)) return;
                    if (!root.TryGetProperty("state", out var stateProp)) return;
                    var stateStr = stateProp.GetString();
                    var message = root.TryGetProperty("message", out var msgProp) ? msgProp.GetString() : null;
                    var mapped = stateStr switch
                    {
                        "idle" => LivePlayerState.Idle,
                        "connecting" => LivePlayerState.Connecting,
                        "playing" => LivePlayerState.Playing,
                        "reconnecting" => LivePlayerState.Reconnecting,
                        "error" => LivePlayerState.Error,
                        _ => (LivePlayerState?)null,
                    };
                    if (mapped is not null)
                    {
                        StateChanged?.Invoke(mapped.Value, string.IsNullOrWhiteSpace(message) ? null : message);
                    }
                    break;
            }
        }
        catch
        {
            // ignore malformed webview messages
        }
    }

    private void DispatchPendingPlay()
    {
        if (_disposed || !_pageReady || _core is null) return;
        if (string.IsNullOrWhiteSpace(_pendingUrl))
        {
            PostCommand(new { cmd = "stop", notifyIdle = false });
            return;
        }
        if (_lastDispatchedSeq == _playCommandSeq)
        {
            return;
        }
        _lastDispatchedSeq = _playCommandSeq;
        _activeReqId = _playCommandSeq;
        PostCommand(new
        {
            cmd = "play",
            reqId = _playCommandSeq,
            url = _pendingUrl,
            volume = _volume,
            muted = _muted,
        });
    }

    private void PostCommand(object payload)
    {
        if (_core is null) return;
        try
        {
            _core.PostWebMessageAsJson(JsonSerializer.Serialize(payload));
        }
        catch
        {
            // ignore webview messaging errors during teardown
        }
    }

    private void RunOnUi(Action action)
    {
        if (_dispatcher.HasThreadAccess)
        {
            action();
        }
        else
        {
            _dispatcher.TryEnqueue(() => action());
        }
    }
}
