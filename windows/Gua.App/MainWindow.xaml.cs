using Gua.App.Live;
using Gua.App.Native;
using Gua.App.ViewModels;
using Gua.App.Views;
using Gua.Core.Assets;
using Gua.Core.Media;
using Gua.Core.Storage;
using Microsoft.UI;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Windows.Graphics;
using Windows.UI;
using WinRT.Interop;

namespace Gua.App;

public sealed partial class MainWindow : Window
{
    private readonly RoomSessionController _controller;
    private readonly LobbyView _lobbyView;
    private readonly RoomView _roomView;
    private bool _isFullscreen;

    public nint Hwnd { get; }

    public MainWindow()
    {
        InitializeComponent();

        Hwnd = WindowNative.GetWindowHandle(this);
        ConfigureWindowChrome();

        var sharedDir = ResolveSharedAssetsDirectory();
        var catalog = SharedAssetsCatalog.LoadFromDirectory(sharedDir);
        var profilePath = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Gua",
            "user_profile.json");

        var store = new UserProfileStore(profilePath);
        var voice = new NativeVoiceEngine();
        var livePlayer = new WebView2RtsLivePlayer(DispatcherQueue);
        var oss = new OssUploader();

        _controller = new RoomSessionController(
            DispatcherQueue,
            BuildCloudConfig.Current,
            store,
            catalog,
            voice,
            livePlayer,
            oss);

        _lobbyView = new LobbyView(_controller, OnEnterRoomRequested);
        _roomView = new RoomView(_controller, Hwnd, OnLeaveRoomRequested, ToggleFullscreenMode);
        livePlayer.AttachWebView(_roomView.LiveWebViewControl);

        RootHost.Children.Add(_lobbyView);
        Closed += OnMainWindowClosed;
    }

    private void ConfigureWindowChrome()
    {
        var windowId = Win32Interop.GetWindowIdFromWindow(Hwnd);
        var appWindow = AppWindow.GetFromWindowId(windowId);
        appWindow.Title = "Gua";
        var iconPath = Path.Combine(AppContext.BaseDirectory, "Assets", "Gua.ico");
        if (File.Exists(iconPath))
        {
            appWindow.SetIcon(iconPath);
        }
        appWindow.Resize(new SizeInt32(1080, 740));

        if (AppWindowTitleBar.IsCustomizationSupported())
        {
            var bar = appWindow.TitleBar;
            var darkBg = Color.FromArgb(255, 0x0D, 0x0F, 0x16);
            var fg = Color.FromArgb(255, 0xE2, 0xE8, 0xF0);
            bar.BackgroundColor = darkBg;
            bar.InactiveBackgroundColor = darkBg;
            bar.ButtonBackgroundColor = darkBg;
            bar.ButtonInactiveBackgroundColor = darkBg;
            bar.ForegroundColor = fg;
            bar.ButtonForegroundColor = fg;
        }
    }

    private bool _transitionInFlight;

    private async void OnEnterRoomRequested(string roomId, string nickname, int avatarId, bool defaultMicOn)
    {
        if (_transitionInFlight || _controller.LifecycleState != RoomLifecycleState.Idle) return;
        _transitionInFlight = true;
        try
        {
            // 先在 LobbyView 展示 Entering 转圈并完成配置落盘与引擎准备，完成后再挂载 RoomView
            var entered = await _controller.EnterRoomAsync(roomId, nickname, avatarId, defaultMicOn);
            if (entered && _controller.LifecycleState == RoomLifecycleState.InRoom)
            {
                RootHost.Children.Clear();
                RootHost.Children.Add(_roomView);
                _roomView.OnRoomEntered();
            }
            else if (_controller.LifecycleState == RoomLifecycleState.Idle)
            {
                _lobbyView.RefreshFromProfile();
            }
        }
        catch
        {
            // ignore room entry errors (state reflected via RoomSessionController)
        }
        finally
        {
            _transitionInFlight = false;
        }
    }

    private async void OnLeaveRoomRequested()
    {
        if (_transitionInFlight || _controller.LifecycleState != RoomLifecycleState.InRoom) return;
        _transitionInFlight = true;
        try
        {
            SetFullscreen(false);
            _roomView.OnRoomLeaving();
            // LeaveRoomAsync 期间 RoomView 自动展示 Leaving 半透明转圈遮罩并锁定交互
            await _controller.LeaveRoomAsync();
            RootHost.Children.Clear();
            _lobbyView.RefreshFromProfile();
            RootHost.Children.Add(_lobbyView);
        }
        catch
        {
            // ignore room leave errors
        }
        finally
        {
            _transitionInFlight = false;
        }
    }

    private void ToggleFullscreenMode(bool fullscreen) => SetFullscreen(fullscreen);

    private void SetFullscreen(bool fullscreen)
    {
        if (_isFullscreen == fullscreen) return;
        _isFullscreen = fullscreen;
        var windowId = Win32Interop.GetWindowIdFromWindow(Hwnd);
        var appWindow = AppWindow.GetFromWindowId(windowId);
        appWindow.SetPresenter(fullscreen ? AppWindowPresenterKind.FullScreen : AppWindowPresenterKind.Overlapped);
    }

    private void OnMainWindowClosed(object sender, WindowEventArgs args)
    {
        // 退房并彻底释放语音与直播资源，避免后台空跑计费
        _controller.Dispose();
    }

    private static string ResolveSharedAssetsDirectory()
    {
        var bundled = Path.Combine(AppContext.BaseDirectory, "Assets", "shared");
        if (Directory.Exists(bundled)) return bundled;

        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        while (dir is not null)
        {
            var candidate = Path.Combine(dir.FullName, "shared");
            if (Directory.Exists(Path.Combine(candidate, "avatars"))) return candidate;
            dir = dir.Parent;
        }
        return bundled;
    }
}
