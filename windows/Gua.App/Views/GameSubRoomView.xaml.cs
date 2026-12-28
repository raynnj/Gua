using Gua.App.Live;
using Gua.App.ViewModels;
using Gua.Core.Protocol;
using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Microsoft.Web.WebView2.Core;
using Windows.System;
using Windows.UI;

namespace Gua.App.Views;

public sealed partial class GameSubRoomView : UserControl
{
    private const string GameVirtualHostName = "games.gua.local";

    private readonly RoomSessionController _controller;
    private readonly Action<UIElement> _onAudioDeviceMenuRequested;
    private readonly SolidColorBrush _micActiveBg = new(Color.FromArgb(40, 34, 197, 94));
    private readonly SolidColorBrush _micActiveFg = new(Color.FromArgb(255, 74, 222, 128));
    private readonly SolidColorBrush _micMutedBg = new(Color.FromArgb(45, 239, 68, 68));
    private readonly SolidColorBrush _micMutedFg = new(Color.FromArgb(255, 248, 113, 113));
    private readonly SolidColorBrush _deafenActiveBg = new(Color.FromArgb(45, 245, 158, 11));
    private readonly SolidColorBrush _deafenActiveFg = new(Color.FromArgb(255, 251, 191, 36));
    private readonly SolidColorBrush _idleBg = new(Color.FromArgb(255, 28, 32, 48));
    private readonly SolidColorBrush _idleFg = new(Color.FromArgb(255, 226, 232, 240));
    private readonly SolidColorBrush _speakingRing = new(Color.FromArgb(255, 34, 197, 94));
    private readonly SolidColorBrush _normalRing = new(Color.FromArgb(50, 255, 255, 255));
    private readonly SolidColorBrush _accentNameBrush = new(Color.FromArgb(255, 167, 139, 250));
    private readonly SolidColorBrush _textPrimaryBrush = new(Color.FromArgb(255, 241, 245, 249));
    private readonly SolidColorBrush _textMutedBrush = new(Color.FromArgb(255, 148, 163, 184));

    private CoreWebView2? _core;
    private string? _loadedSid;
    private bool _chatCollapsed;
    private bool _emojiBuilt;
    private int _renderedChatCount;
    private bool _disposed;

    public GameSubRoomView(RoomSessionController controller, Action<UIElement> onAudioDeviceMenuRequested)
    {
        InitializeComponent();
        _controller = controller;
        _onAudioDeviceMenuRequested = onAudioDeviceMenuRequested;
        GameWebView.DefaultBackgroundColor = Color.FromArgb(255, 0x0D, 0x0F, 0x16);

        _controller.StateChanged += OnControllerStateChanged;
        _controller.GameWebOutbound += OnGameWebOutbound;
        Unloaded += (_, _) => Teardown();
    }

    public void SyncAndLoad()
    {
        var active = _controller.ActiveSubRoom;
        if (active is null)
        {
            TeardownWebViewNavigation();
            return;
        }
        RefreshChrome();
        if (!string.Equals(_loadedSid, active.Sid, StringComparison.Ordinal))
        {
            _loadedSid = active.Sid;
            _renderedChatCount = 0;
            SubChatStack.Children.Clear();
            _ = LoadGamePageAsync(active.Sid, active.EntryPath);
        }
        RefreshSubChat();
    }

    public void Teardown()
    {
        if (_disposed) return;
        _disposed = true;
        _controller.StateChanged -= OnControllerStateChanged;
        _controller.GameWebOutbound -= OnGameWebOutbound;
        TeardownWebViewNavigation();
        try { GameWebView.Close(); } catch { /* ignore */ }
    }

    private void TeardownWebViewNavigation()
    {
        _loadedSid = null;
        if (_core is not null)
        {
            _core.WebMessageReceived -= OnWebMessageReceived;
            _core.NewWindowRequested -= OnNewWindowRequested;
            _core.PermissionRequested -= OnPermissionRequested;
            try { _core.Navigate("about:blank"); } catch { /* ignore */ }
            _core = null;
        }
    }

    private async Task LoadGamePageAsync(string expectedSid, string entryPath)
    {
        try
        {
            var env = await GuaWebView2Environment.GetSharedAsync();
            if (_disposed || !string.Equals(_loadedSid, expectedSid, StringComparison.Ordinal)) return;

            await GameWebView.EnsureCoreWebView2Async(env);
            if (_disposed || !string.Equals(_loadedSid, expectedSid, StringComparison.Ordinal) || GameWebView.CoreWebView2 is null)
            {
                return;
            }

            var core = GameWebView.CoreWebView2;
            if (!ReferenceEquals(_core, core))
            {
                if (_core is not null)
                {
                    _core.WebMessageReceived -= OnWebMessageReceived;
                    _core.NewWindowRequested -= OnNewWindowRequested;
                    _core.PermissionRequested -= OnPermissionRequested;
                }
                _core = core;
                core.Settings.AreDefaultContextMenusEnabled = false;
                core.Settings.AreDevToolsEnabled = false;
                core.Settings.IsStatusBarEnabled = false;
                core.Settings.IsZoomControlEnabled = false;
                core.Settings.AreBrowserAcceleratorKeysEnabled = false;

                core.WebMessageReceived += OnWebMessageReceived;
                core.NewWindowRequested += OnNewWindowRequested;
                core.PermissionRequested += OnPermissionRequested;

                core.SetVirtualHostNameToFolderMapping(
                    GameVirtualHostName,
                    _controller.Assets.SharedRootDir,
                    CoreWebView2HostResourceAccessKind.Allow);
            }

            core.Navigate($"https://{GameVirtualHostName}/games/{entryPath.TrimStart('/')}");
        }
        catch
        {
            // ignore load errors during teardown
        }
    }

    private void OnNewWindowRequested(CoreWebView2 sender, CoreWebView2NewWindowRequestedEventArgs args) =>
        args.Handled = true;

    private void OnPermissionRequested(CoreWebView2 sender, CoreWebView2PermissionRequestedEventArgs args)
    {
        // 严禁小游戏 WebView2 申请麦克风或摄像头权限，保障 ARTC 语音通道纯净
        args.State = CoreWebView2PermissionState.Deny;
    }

    private void OnWebMessageReceived(CoreWebView2 sender, CoreWebView2WebMessageReceivedEventArgs args)
    {
        if (_disposed) return;
        try
        {
            var raw = args.TryGetWebMessageAsString();
            if (!string.IsNullOrWhiteSpace(raw))
            {
                _controller.HandleGameWebMessage(raw);
            }
        }
        catch
        {
            // ignore malformed webview messages
        }
    }

    private void OnGameWebOutbound(string jsonPayload)
    {
        if (_disposed || _core is null) return;
        try
        {
            _core.PostWebMessageAsJson(jsonPayload);
        }
        catch
        {
            // ignore messaging errors during teardown
        }
    }

    private void OnControllerStateChanged()
    {
        if (_disposed) return;
        RefreshChrome();
        RefreshSubChat();
    }

    private void RefreshChrome()
    {
        var active = _controller.ActiveSubRoom;
        if (active is null) return;

        GameTitleText.Text = active.GameName;
        GameMemberCountText.Text = $"{_controller.SubRoomMembers.Count} 人在桌";

        SubMicIcon.Glyph = _controller.MicMuted ? "\uF781" : "\uE720";
        SubMicButton.Background = _controller.MicMuted ? _micMutedBg : _micActiveBg;
        SubMicIcon.Foreground = _controller.MicMuted ? _micMutedFg : _micActiveFg;

        SubDeafenIcon.Glyph = _controller.Deafened ? "\uE74F" : "\uE7F6";
        SubDeafenButton.Background = _controller.Deafened ? _deafenActiveBg : _idleBg;
        SubDeafenIcon.Foreground = _controller.Deafened ? _deafenActiveFg : _idleFg;

        SubSfxIcon.Glyph = active.SfxMuted ? "\uE74F" : "\uE767";

        SubRoomMembersStack.Children.Clear();
        foreach (var member in _controller.SubRoomMembers.Take(5))
        {
            var border = new Border
            {
                Width = 26,
                Height = 26,
                CornerRadius = new CornerRadius(13),
                BorderThickness = new Thickness(member.IsSpeaking ? 2 : 1),
                BorderBrush = member.IsSpeaking ? _speakingRing : _normalRing,
                Background = _idleBg,
            };
            var avatarPath = _controller.Assets.GetAvatarFilePath(member.AvatarId);
            if (!string.IsNullOrEmpty(avatarPath) && File.Exists(avatarPath))
            {
                border.Child = new Image
                {
                    Width = 22,
                    Height = 22,
                    Source = new SvgImageSource(new Uri(avatarPath)),
                };
            }
            ToolTipService.SetToolTip(border, member.Name);
            SubRoomMembersStack.Children.Add(border);
        }
    }

    private void RefreshSubChat()
    {
        var msgs = _controller.SubRoomChatMessages;
        var last = msgs.Count > 0 ? msgs[^1] : null;
        ChatHeaderPreviewText.Text = _chatCollapsed && last is not null
            ? $"{last.Name}: {last.Text}"
            : "桌内聊天";

        if (_renderedChatCount == msgs.Count) return;
        if (msgs.Count < _renderedChatCount)
        {
            SubChatStack.Children.Clear();
            _renderedChatCount = 0;
        }
        if (msgs.Count == 0)
        {
            SubChatStack.Children.Clear();
            SubChatStack.Children.Add(new TextBlock
            {
                Text = "仅本桌可见的语音与文字聊天",
                FontSize = 11,
                Foreground = _textMutedBrush,
            });
            return;
        }
        if (_renderedChatCount == 0)
        {
            SubChatStack.Children.Clear();
        }
        for (var i = _renderedChatCount; i < msgs.Count; i++)
        {
            SubChatStack.Children.Add(BuildCompactChatRow(msgs[i]));
        }
        _renderedChatCount = msgs.Count;
        SubChatScroller.ChangeView(null, SubChatScroller.ScrollableHeight + 200, null, disableAnimation: true);
    }

    private UIElement BuildCompactChatRow(GameChatItem msg)
    {
        var row = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 6,
            VerticalAlignment = VerticalAlignment.Center,
        };
        var avatarPath = _controller.Assets.GetAvatarFilePath(msg.Avatar);
        if (!string.IsNullOrEmpty(avatarPath) && File.Exists(avatarPath))
        {
            row.Children.Add(new Image
            {
                Width = 18,
                Height = 18,
                Source = new SvgImageSource(new Uri(avatarPath)),
            });
        }
        row.Children.Add(new TextBlock
        {
            Text = $"{msg.Name}:",
            FontSize = 12,
            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
            Foreground = _accentNameBrush,
            VerticalAlignment = VerticalAlignment.Center,
        });

        var segments = MessageValidator.TokenizeEmojiText(msg.Text);
        foreach (var seg in segments)
        {
            if (seg is PlainTextSegment plain)
            {
                row.Children.Add(new TextBlock
                {
                    Text = plain.Value,
                    FontSize = 12,
                    Foreground = _textPrimaryBrush,
                    TextWrapping = TextWrapping.Wrap,
                    VerticalAlignment = VerticalAlignment.Center,
                });
            }
            else if (seg is EmojiSegment emoji)
            {
                var path = _controller.Assets.GetEmojiFilePath(emoji.Code);
                if (!string.IsNullOrEmpty(path) && File.Exists(path))
                {
                    row.Children.Add(new Image
                    {
                        Width = 22,
                        Height = 22,
                        Source = new BitmapImage(new Uri(path)),
                    });
                }
                else
                {
                    row.Children.Add(new TextBlock
                    {
                        Text = emoji.Raw,
                        FontSize = 12,
                        Foreground = _textPrimaryBrush,
                    });
                }
            }
        }
        return row;
    }

    private async void OnExitSubRoomClick(object sender, RoutedEventArgs e)
    {
        var active = _controller.ActiveSubRoom;
        if (active is null) return;

        var needConfirm = string.Equals(active.Role, GameRoles.Host, StringComparison.Ordinal) ||
            (string.Equals(active.Role, GameRoles.Player, StringComparison.Ordinal) &&
             string.Equals(active.Phase, GamePhases.Playing, StringComparison.Ordinal));
        if (needConfirm && XamlRoot is not null)
        {
            var dialog = new ContentDialog
            {
                XamlRoot = XamlRoot,
                Title = "退出游戏？",
                Content = string.Equals(active.Role, GameRoles.Host, StringComparison.Ordinal)
                    ? "你是当前房主，退出将结束本桌对局并返回房间语音。"
                    : "当前对局正在进行中，确定退出并返回房间语音吗？",
                PrimaryButtonText = "退出游戏",
                CloseButtonText = "继续游玩",
                DefaultButton = ContentDialogButton.Close,
            };
            var res = await dialog.ShowAsync();
            if (res != ContentDialogResult.Primary) return;
        }
        _controller.LeaveGameSubRoom();
    }

    private void OnToggleMicClick(object sender, RoutedEventArgs e) => _controller.ToggleMic();
    private void OnToggleDeafenClick(object sender, RoutedEventArgs e) => _controller.ToggleDeafen();
    private void OnToggleSfxClick(object sender, RoutedEventArgs e) => _controller.ToggleGameSfxMuted();

    private void OnAudioDeviceMenuRequested(object sender, RightTappedRoutedEventArgs e)
    {
        if (sender is UIElement el)
        {
            _onAudioDeviceMenuRequested(el);
        }
    }

    private void OnToggleChatCollapsedClick(object sender, RoutedEventArgs e)
    {
        _chatCollapsed = !_chatCollapsed;
        SubChatScroller.Visibility = _chatCollapsed ? Visibility.Collapsed : Visibility.Visible;
        ChatCollapseIcon.Glyph = _chatCollapsed ? "\uE70E" : "\uE70D";
        RefreshSubChat();
    }

    private void OnToggleEmojiPanelClick(object sender, RoutedEventArgs e)
    {
        var open = SubEmojiPanel.Visibility != Visibility.Visible;
        SubEmojiPanel.Visibility = open ? Visibility.Visible : Visibility.Collapsed;
        if (open && !_emojiBuilt)
        {
            _emojiBuilt = true;
            foreach (var emoji in _controller.Assets.Emojis)
            {
                var path = _controller.Assets.GetEmojiFilePath(emoji.Code);
                if (string.IsNullOrEmpty(path) || !File.Exists(path)) continue;
                var code = emoji.Code;
                var btn = new Button
                {
                    Width = 40,
                    Height = 40,
                    Padding = new Thickness(3),
                    Background = new SolidColorBrush(Colors.Transparent),
                    BorderThickness = new Thickness(0),
                    Content = new Image
                    {
                        Width = 30,
                        Height = 30,
                        Source = new BitmapImage(new Uri(path)),
                    },
                };
                btn.Click += (_, _) =>
                {
                    SubChatInput.Text += $"::{code}::";
                    SubChatInput.SelectionStart = SubChatInput.Text.Length;
                };
                SubEmojiGrid.Children.Add(btn);
            }
        }
    }

    private void OnSubChatKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Enter)
        {
            e.Handled = true;
            SendSubChat();
        }
    }

    private void OnSendSubChatClick(object sender, RoutedEventArgs e) => SendSubChat();

    private void SendSubChat()
    {
        var text = SubChatInput.Text;
        if (string.IsNullOrWhiteSpace(text)) return;
        if (_controller.SendSubRoomChat(text))
        {
            SubChatInput.Text = string.Empty;
            SubEmojiPanel.Visibility = Visibility.Collapsed;
        }
    }
}
