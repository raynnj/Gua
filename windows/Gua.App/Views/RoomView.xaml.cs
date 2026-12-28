using System.Collections.Specialized;
using System.Diagnostics;
using Gua.App.Helpers;
using Gua.App.ViewModels;
using Gua.Core.Assets;
using Gua.Core.Engines;
using Gua.Core.Protocol;
using Microsoft.UI;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.ApplicationModel.DataTransfer;
using Windows.Media.Core;
using Windows.Storage.Pickers;
using Windows.System;
using Windows.UI;
using Windows.UI.Core;
using WinRT.Interop;

namespace Gua.App.Views;

public sealed partial class RoomView : UserControl
{
    private readonly SolidColorBrush _micMutedBgBrush = new(Color.FromArgb(48, 0xEF, 0x44, 0x44));
    private readonly SolidColorBrush _micActiveBgBrush = new(Color.FromArgb(48, 0x22, 0xC5, 0x5E));
    private readonly SolidColorBrush _micMutedFgBrush = new(Color.FromArgb(255, 0xF8, 0x71, 0x71));
    private readonly SolidColorBrush _micActiveFgBrush = new(Color.FromArgb(255, 0x4A, 0xDE, 0x80));
    private readonly SolidColorBrush _deafenOnBgBrush = new(Color.FromArgb(56, 0xEF, 0x44, 0x44));
    private readonly SolidColorBrush _deafenOffBgBrush = new(Color.FromArgb(255, 0x1C, 0x20, 0x30));
    private readonly SolidColorBrush _deafenOnFgBrush = new(Color.FromArgb(255, 0xF8, 0x71, 0x71));
    private readonly SolidColorBrush _deafenOffFgBrush = new(Color.FromArgb(255, 0xE2, 0xE8, 0xF0));

    private readonly RoomSessionController _controller;
    private readonly nint _hwnd;
    private readonly Action _onLeaveRoom;
    private readonly Action<bool> _onFullscreenChanged;

    private bool _railCollapsed;
    private bool _isFullscreen;
    private bool _danmakuEnabled = true;
    private bool _emojiGridBuilt;
    private bool _emojiGridBuilding;
    private bool _updatingSliders;
    private bool _dialogOpen;
    private bool _broadcastDialogOpening;
    private bool _reconnectingClickInFlight;
    private int _danmakuLane;
    private int _danmakuErrorSeq;
    private int _sendErrorSeq;
    private int _audioMenuRequestSeq;
    private int _renderedMessageCount;
    private GameSubRoomView? _gameSubRoomView;
    private readonly List<MemberRailEntry> _voiceRailEntries = [];
    private readonly List<MemberRailEntry> _fullscreenHostEntries = [];
    private readonly List<(MediaPlayerElement Element, MediaSource Source)> _chatVideoPlayers = [];
    private readonly List<Storyboard> _activeDanmakuStoryboards = [];
    private readonly Dictionary<string, BitmapImage?> _emojiBitmapCache = new(StringComparer.Ordinal);

    public WebView2 LiveWebViewControl => LiveWebView;

    private sealed class MemberRailEntry
    {
        public required string Uid { get; init; }
        public required Button Button { get; init; }
        public required Border AvatarBorder { get; init; }
        public required Border LiveBadge { get; init; }
        public required Border GameBadge { get; init; }
        public int AvatarId { get; set; }
        public string Name { get; set; } = string.Empty;
        public string? LiveStream { get; set; }
        public bool IsSpeaking { get; set; }
        public bool InGame { get; set; }
        public RoomMemberItem Member { get; set; } = null!;
    }

    public RoomView(
        RoomSessionController controller,
        nint hwnd,
        Action onLeaveRoom,
        Action<bool> onFullscreenChanged)
    {
        InitializeComponent();
        _controller = controller;
        _hwnd = hwnd;
        _onLeaveRoom = onLeaveRoom;
        _onFullscreenChanged = onFullscreenChanged;

        _controller.LifecycleStateChanged += OnLifecycleStateChanged;
        _controller.StateChanged += RefreshUi;
        _controller.Messages.CollectionChanged += OnMessagesCollectionChanged;
        _controller.DanmakuArrived += OnDanmakuArrived;
        _controller.UploadProgressChanged += OnUploadProgressChanged;

        Loaded += OnLoaded;
        PreviewKeyDown += OnRoomPreviewKeyDown;
    }

    private void OnRoomPreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Escape && _isFullscreen)
        {
            e.Handled = true;
            SetFullscreenMode(false);
        }
    }

    private void ReleaseChatVideoPlayers()
    {
        foreach (var (player, source) in _chatVideoPlayers)
        {
            try
            {
                player.MediaPlayer?.Pause();
                player.Source = null;
            }
            catch
            {
                // ignore media teardown errors
            }
            try
            {
                source.Dispose();
            }
            catch
            {
                // ignore media source dispose errors
            }
        }
        _chatVideoPlayers.Clear();
    }

    private BitmapImage? TryGetEmojiBitmap(string code)
    {
        if (_emojiBitmapCache.TryGetValue(code, out var cached))
        {
            return cached;
        }
        var path = _controller.Assets.GetEmojiFilePath(code);
        BitmapImage? bitmap = null;
        if (!string.IsNullOrEmpty(path) && File.Exists(path))
        {
            bitmap = new BitmapImage(new Uri(path));
        }
        _emojiBitmapCache[code] = bitmap;
        return bitmap;
    }

    private void OnLoaded(object sender, RoutedEventArgs e)
    {
        UpdateLeavingState(_controller.LifecycleState);
        RefreshUi();
    }

    public void OnRoomEntered()
    {
        _isFullscreen = false;
        FullscreenDanmakuErrorBanner.Visibility = Visibility.Collapsed;
        SendErrorBanner.Visibility = Visibility.Collapsed;
        ClearDanmaku();
        if (_renderedMessageCount != _controller.Messages.Count)
        {
            RebuildAllMessages();
        }
        UpdateLeavingState(_controller.LifecycleState);
        RefreshUi();
    }

    public void OnRoomLeaving()
    {
        if (_isFullscreen)
        {
            SetFullscreenMode(false);
        }
        TearDownGameSubRoomView();
        FullscreenDanmakuErrorBanner.Visibility = Visibility.Collapsed;
        SendErrorBanner.Visibility = Visibility.Collapsed;
        ReleaseChatVideoPlayers();
        ClearDanmaku();
    }

    private void OnLifecycleStateChanged(RoomLifecycleState state) => UpdateLeavingState(state);

    private void UpdateLeavingState(RoomLifecycleState state)
    {
        var isLeaving = state == RoomLifecycleState.Leaving;
        LeavingOverlay.Visibility = isLeaving ? Visibility.Visible : Visibility.Collapsed;
        LeavingProgressRing.IsActive = isLeaving;

        var interactive = !isLeaving;
        LeaveButton.IsEnabled = interactive;
        MicButton.IsEnabled = interactive;
        DeafenButton.IsEnabled = interactive;
        ReconnectVoiceButton.IsEnabled = interactive && !_reconnectingClickInFlight;
        PlusButton.IsEnabled = interactive;
        MessageInputBox.IsEnabled = interactive;
        EmojiButton.IsEnabled = interactive;
        SendButton.IsEnabled = interactive;
    }

    private async void OnEmojiFlyoutOpening(object? sender, object e)
    {
        if (_emojiGridBuilt || _emojiGridBuilding) return;
        _emojiGridBuilding = true;
        try
        {
            // 将 68 次本地文件存在性检查移出 UI 线程，首次展开表情面板时按需构建
            var emojis = _controller.Assets.Emojis;
            var available = await Task.Run(() =>
            {
                var list = new List<(string Code, string Path)>(emojis.Count);
                foreach (var emoji in emojis)
                {
                    var path = _controller.Assets.GetEmojiFilePath(emoji.Code);
                    if (!string.IsNullOrEmpty(path) && File.Exists(path))
                    {
                        list.Add((emoji.Code, path));
                    }
                }
                return list;
            });

            if (_emojiGridBuilt) return;
            _emojiGridBuilt = true;
            EmojiGrid.Children.Clear();

            // 遵守 AGENTS.md：纯动图表情网格，不在表情后添加文字说明
            foreach (var (code, path) in available)
            {
                var bmp = _emojiBitmapCache.TryGetValue(code, out var existing) && existing is not null
                    ? existing
                    : (_emojiBitmapCache[code] = new BitmapImage(new Uri(path)));
                var img = new Image
                {
                    Width = 34,
                    Height = 34,
                    Source = bmp,
                };
                var btn = new Button
                {
                    Width = 44,
                    Height = 44,
                    Padding = new Thickness(4),
                    Margin = new Thickness(2),
                    CornerRadius = new CornerRadius(10),
                    Background = new SolidColorBrush(Colors.Transparent),
                    BorderThickness = new Thickness(0),
                    Content = img,
                };
                var capturedCode = code;
                btn.Click += (_, _) =>
                {
                    var token = $"::{capturedCode}::";
                    var next = MessageInputBox.Text + token;
                    var normalizedTrimmed = next.Replace("\r\n", "\n").Replace('\r', '\n').Trim();
                    if (MessageValidator.GetUtf8ByteLength(normalizedTrimmed) <= MessageValidator.MaxTextUtf8Bytes)
                    {
                        MessageInputBox.Text = next;
                        MessageInputBox.SelectionStart = MessageInputBox.Text.Length;
                    }
                };
                EmojiGrid.Children.Add(btn);
            }
        }
        catch
        {
            // ignore emoji grid initialization errors
        }
        finally
        {
            _emojiGridBuilding = false;
        }
    }

    private void RefreshUi()
    {
        RoomIdText.Text = _controller.RoomId;
        OnlineCountText.Text = $"{_controller.Members.Count} 人在线";

        ReconnectBanner.Visibility =
            (!_isFullscreen && _controller.ConnectionState == VoiceConnectionState.Failed)
                ? Visibility.Visible
                : Visibility.Collapsed;
        if (_controller.ConnectionState == VoiceConnectionState.Failed)
        {
            ReconnectBannerText.Text = string.IsNullOrWhiteSpace(_controller.StatusHint)
                ? "语音连接已断开"
                : _controller.StatusHint;
        }

        if (_controller.ConnectionState == VoiceConnectionState.Reconnecting)
        {
            StatusHintText.Text = "正在重连…";
            StatusHintText.Visibility = Visibility.Visible;
        }
        else if (_controller.ConnectionState != VoiceConnectionState.Failed &&
                 !string.IsNullOrWhiteSpace(_controller.StatusHint))
        {
            StatusHintText.Text = _controller.StatusHint;
            StatusHintText.Visibility = Visibility.Visible;
        }
        else
        {
            StatusHintText.Visibility = Visibility.Collapsed;
        }

        // 麦克风与闭耳状态
        MicIcon.Glyph = _controller.MicMuted ? "\uF781" : "\uE720";
        MicButton.Background = _controller.MicMuted ? _micMutedBgBrush : _micActiveBgBrush;
        MicIcon.Foreground = _controller.MicMuted ? _micMutedFgBrush : _micActiveFgBrush;
        FullscreenMicIcon.Glyph = MicIcon.Glyph;

        DeafenIcon.Glyph = _controller.Deafened ? "\uE74F" : "\uE7F6";
        DeafenButton.Background = _controller.Deafened ? _deafenOnBgBrush : _deafenOffBgBrush;
        DeafenIcon.Foreground = _controller.Deafened ? _deafenOnFgBrush : _deafenOffFgBrush;

        BroadcastMenuItem.Text = _controller.IsBroadcastingLive ? "直播设置（直播中）" : "开播";
        PlusBroadcastDot.Visibility = _controller.IsBroadcastingLive ? Visibility.Visible : Visibility.Collapsed;
        var activeTables = _controller.ActiveGameTables;
        PlusGameDot.Visibility = (!_controller.IsBroadcastingLive && activeTables.Count > 0)
            ? Visibility.Visible
            : Visibility.Collapsed;

        // 外层右侧浮动小游戏胶囊（无活跃对局时完全隐藏）
        if (activeTables.Count > 0 && _controller.ActiveSubRoom is null)
        {
            GameCapsuleButton.Visibility = Visibility.Visible;
            GameCapsuleText.Text = activeTables.Count == 1
                ? $"{activeTables[0].GameName} {activeTables[0].Players.Count}/{activeTables[0].MaxPlayers}"
                : $"{activeTables.Count} 桌进行中";
        }
        else
        {
            GameCapsuleButton.Visibility = Visibility.Collapsed;
        }

        SyncGameSubRoomHost();

        // 直播看播区
        var isWatching = !string.IsNullOrWhiteSpace(_controller.WatchingStream);
        LiveStageContainer.Visibility = isWatching ? Visibility.Visible : Visibility.Collapsed;
        if (!isWatching && _isFullscreen)
        {
            SetFullscreenMode(false);
        }

        LiveHostNameText.Text = _controller.GetWatchingHostName() ?? string.Empty;
        LiveMuteIcon.Glyph = _controller.LiveMuted ? "\uE74F" : "\uE767";

        LiveOverlayPanel.Visibility = _controller.LiveState switch
        {
            LivePlayerState.Connecting => Visibility.Visible,
            LivePlayerState.Reconnecting => Visibility.Visible,
            LivePlayerState.Error => Visibility.Visible,
            _ => Visibility.Collapsed,
        };
        LiveOverlayMessage.Text = _controller.LiveState switch
        {
            LivePlayerState.Connecting => "正在连接画面...",
            LivePlayerState.Reconnecting => "画面重连中...",
            LivePlayerState.Error => _controller.LiveErrorMessage ?? "暂时无法连接画面",
            _ => string.Empty,
        };
        LiveRetryButton.Visibility = _controller.LiveState == LivePlayerState.Error
            ? Visibility.Visible
            : Visibility.Collapsed;

        // 双轨独立音量滑块同步（静音时直播滑块显示为 0%）
        _updatingSliders = true;
        var livePct = _controller.LiveMuted ? 0 : Math.Round(_controller.LiveVolume * 100);
        var voicePct = Math.Round(_controller.VoiceVolume * 100);
        LiveVolumeSlider.Value = livePct;
        VoiceVolumeSlider.Value = voicePct;
        LiveVolumeLabel.Text = $"{livePct:F0}%";
        VoiceVolumeLabel.Text = $"{voicePct:F0}%";
        _updatingSliders = false;

        RenderVoiceRail();
    }

    private void SyncGameSubRoomHost()
    {
        if (_controller.ActiveSubRoom is not null)
        {
            if (_isFullscreen)
            {
                SetFullscreenMode(false);
            }
            if (_gameSubRoomView is null)
            {
                _gameSubRoomView = new GameSubRoomView(_controller, target =>
                {
                    if (target is FrameworkElement fe)
                    {
                        _ = ShowAudioDeviceMenuAsync(fe);
                    }
                });
                GameSubRoomHost.Children.Clear();
                GameSubRoomHost.Children.Add(_gameSubRoomView);
            }
            GameSubRoomHost.Visibility = Visibility.Visible;
            _gameSubRoomView.SyncAndLoad();
        }
        else
        {
            GameSubRoomHost.Visibility = Visibility.Collapsed;
            TearDownGameSubRoomView();
        }
    }

    private void TearDownGameSubRoomView()
    {
        if (_gameSubRoomView is not null)
        {
            _gameSubRoomView.Teardown();
            _gameSubRoomView = null;
        }
        GameSubRoomHost.Children.Clear();
    }

    private void RenderVoiceRail()
    {
        RailCollapseIcon.Glyph = _railCollapsed ? "\uE70D" : "\uE70E";
        VoiceRailStack.Visibility = _railCollapsed ? Visibility.Collapsed : Visibility.Visible;

        SyncMemberRail(VoiceRailStack, _voiceRailEntries, _controller.Members, 28);

        var liveMembers = _controller.Members.Where(m => !string.IsNullOrWhiteSpace(m.LiveStream)).ToList();
        SyncMemberRail(FullscreenHostStack, _fullscreenHostEntries, liveMembers, 30);

        FullscreenHostRail.Visibility =
            (_isFullscreen && _fullscreenHostEntries.Count > 0)
                ? Visibility.Visible
                : Visibility.Collapsed;
    }

    private void SyncMemberRail(
        StackPanel container,
        List<MemberRailEntry> entries,
        IReadOnlyList<RoomMemberItem> members,
        double size)
    {
        var sameOrder = entries.Count == members.Count;
        if (sameOrder)
        {
            for (var i = 0; i < members.Count; i++)
            {
                if (!string.Equals(entries[i].Uid, members[i].Uid, StringComparison.Ordinal))
                {
                    sameOrder = false;
                    break;
                }
            }
        }

        if (sameOrder)
        {
            for (var i = 0; i < members.Count; i++)
            {
                UpdateMemberRailEntry(entries[i], members[i]);
            }
            return;
        }

        // 成员列表增删或重排时，尽量复用已有 UID 控件，避免 SVG 重新加载闪烁
        var byUid = new Dictionary<string, MemberRailEntry>(StringComparer.Ordinal);
        foreach (var existing in entries)
        {
            byUid[existing.Uid] = existing;
        }

        entries.Clear();
        container.Children.Clear();

        foreach (var member in members)
        {
            if (byUid.TryGetValue(member.Uid, out var reused))
            {
                UpdateMemberRailEntry(reused, member);
                entries.Add(reused);
                container.Children.Add(reused.Button);
            }
            else
            {
                var created = CreateMemberRailEntry(member, size);
                entries.Add(created);
                container.Children.Add(created.Button);
            }
        }
    }

    private MemberRailEntry CreateMemberRailEntry(RoomMemberItem member, double size)
    {
        var grid = new Grid { Width = size + 6, Height = size + 6 };
        var showSpeaking = member.IsSpeaking && !member.InGame;
        var avatar = AvatarImageHelper.CreateAvatarCircle(_controller.Assets, member.AvatarId, size, showSpeaking);
        grid.Children.Add(avatar);

        var isLive = !string.IsNullOrWhiteSpace(member.LiveStream);
        var badge = new Border
        {
            Width = 10,
            Height = 10,
            CornerRadius = new CornerRadius(5),
            Background = new SolidColorBrush(Color.FromArgb(255, 0xEF, 0x44, 0x44)),
            BorderBrush = new SolidColorBrush(Color.FromArgb(255, 0x0D, 0x0F, 0x16)),
            BorderThickness = new Thickness(1.5),
            HorizontalAlignment = HorizontalAlignment.Right,
            VerticalAlignment = VerticalAlignment.Bottom,
            Visibility = isLive ? Visibility.Visible : Visibility.Collapsed,
        };
        grid.Children.Add(badge);

        var gameBadge = new Border
        {
            Width = 10,
            Height = 10,
            CornerRadius = new CornerRadius(5),
            Background = new SolidColorBrush(Color.FromArgb(255, 0x8B, 0x5C, 0xF6)),
            BorderBrush = new SolidColorBrush(Color.FromArgb(255, 0x0D, 0x0F, 0x16)),
            BorderThickness = new Thickness(1.5),
            HorizontalAlignment = HorizontalAlignment.Right,
            VerticalAlignment = VerticalAlignment.Bottom,
            Visibility = (!isLive && member.InGame) ? Visibility.Visible : Visibility.Collapsed,
        };
        grid.Children.Add(gameBadge);

        var btn = new Button
        {
            Padding = new Thickness(0),
            Background = new SolidColorBrush(Colors.Transparent),
            BorderThickness = new Thickness(0),
            CornerRadius = new CornerRadius((size + 6) / 2.0),
            Content = grid,
        };

        var entry = new MemberRailEntry
        {
            Uid = member.Uid,
            Button = btn,
            AvatarBorder = avatar,
            LiveBadge = badge,
            GameBadge = gameBadge,
            AvatarId = member.AvatarId,
            Name = member.Name,
            LiveStream = member.LiveStream,
            IsSpeaking = showSpeaking,
            InGame = member.InGame,
            Member = member,
        };

        ToolTipService.SetToolTip(
            btn,
            isLive
                ? $"{member.Name}（直播中，点击观看）"
                : member.InGame
                    ? $"{member.Name}（小游戏中）"
                    : member.Name);
        btn.Click += (_, _) =>
        {
            if (!string.IsNullOrWhiteSpace(entry.Member.LiveStream))
            {
                _controller.WatchMemberLive(entry.Member);
            }
        };
        return entry;
    }

    private void UpdateMemberRailEntry(MemberRailEntry entry, RoomMemberItem member)
    {
        entry.Member = member;
        var showSpeaking = member.IsSpeaking && !member.InGame;

        if (entry.AvatarId != member.AvatarId)
        {
            entry.AvatarId = member.AvatarId;
            entry.IsSpeaking = showSpeaking;
            AvatarImageHelper.UpdateAvatarCircle(entry.AvatarBorder, _controller.Assets, member.AvatarId, showSpeaking);
        }
        else if (entry.IsSpeaking != showSpeaking)
        {
            entry.IsSpeaking = showSpeaking;
            AvatarImageHelper.UpdateSpeakingBorder(entry.AvatarBorder, showSpeaking);
        }

        var wasLive = !string.IsNullOrWhiteSpace(entry.LiveStream);
        var isLive = !string.IsNullOrWhiteSpace(member.LiveStream);
        if (wasLive != isLive ||
            entry.InGame != member.InGame ||
            !string.Equals(entry.Name, member.Name, StringComparison.Ordinal))
        {
            entry.Name = member.Name;
            entry.LiveStream = member.LiveStream;
            entry.InGame = member.InGame;
            entry.LiveBadge.Visibility = isLive ? Visibility.Visible : Visibility.Collapsed;
            entry.GameBadge.Visibility = (!isLive && member.InGame) ? Visibility.Visible : Visibility.Collapsed;
            ToolTipService.SetToolTip(
                entry.Button,
                isLive
                    ? $"{member.Name}（直播中，点击观看）"
                    : member.InGame
                        ? $"{member.Name}（小游戏中）"
                        : member.Name);
        }
        else
        {
            entry.LiveStream = member.LiveStream;
        }
    }

    private void OnMessagesCollectionChanged(object? sender, NotifyCollectionChangedEventArgs e)
    {
        if (e.Action == NotifyCollectionChangedAction.Add && e.NewItems is not null)
        {
            var idx = e.NewStartingIndex;
            var appendingToEnd = idx < 0 || idx >= MessagesStack.Children.Count;
            foreach (ChatItem item in e.NewItems)
            {
                var row = BuildMessageRow(item);
                if (idx >= 0 && idx <= MessagesStack.Children.Count)
                {
                    MessagesStack.Children.Insert(idx, row);
                    idx++;
                }
                else
                {
                    MessagesStack.Children.Add(row);
                }
                _renderedMessageCount++;
            }
            if (appendingToEnd)
            {
                ScrollMessagesToBottom();
            }
        }
        else if (e.Action == NotifyCollectionChangedAction.Reset && _controller.Messages.Count == 0)
        {
            ReleaseChatVideoPlayers();
            MessagesStack.Children.Clear();
            _renderedMessageCount = 0;
        }
        else
        {
            RebuildAllMessages();
        }
    }

    private void RebuildAllMessages()
    {
        ReleaseChatVideoPlayers();
        MessagesStack.Children.Clear();
        foreach (var item in _controller.Messages)
        {
            MessagesStack.Children.Add(BuildMessageRow(item));
        }
        _renderedMessageCount = _controller.Messages.Count;
        ScrollMessagesToBottom();
    }

    private void ScrollMessagesToBottom()
    {
        DispatcherQueue.TryEnqueue(() =>
            MessagesScroller.ChangeView(null, MessagesScroller.ScrollableHeight, null, disableAnimation: false));
    }

    /// <summary>
    /// 遵守 AGENTS.md：全员消息（含自己）统一左对齐展示。
    /// </summary>
    private UIElement BuildMessageRow(ChatItem item)
    {
        var row = new Grid
        {
            HorizontalAlignment = HorizontalAlignment.Stretch,
            ColumnSpacing = 10,
        };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var avatar = AvatarImageHelper.CreateAvatarCircle(_controller.Assets, item.Avatar, 32);
        avatar.VerticalAlignment = VerticalAlignment.Top;
        Grid.SetColumn(avatar, 0);
        row.Children.Add(avatar);

        var contentStack = new StackPanel { Spacing = 4, HorizontalAlignment = HorizontalAlignment.Left };
        Grid.SetColumn(contentStack, 1);

        var header = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        header.Children.Add(new TextBlock
        {
            Text = item.Name,
            FontSize = 12,
            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
            Foreground = new SolidColorBrush(Color.FromArgb(255, 0xCB, 0xD5, 0xE1)),
        });
        var timeStr = DateTimeOffset.FromUnixTimeMilliseconds(item.Ts).ToLocalTime().ToString("HH:mm");
        header.Children.Add(new TextBlock
        {
            Text = timeStr,
            FontSize = 11,
            Foreground = new SolidColorBrush(Color.FromArgb(255, 0x64, 0x74, 0x8B)),
        });
        contentStack.Children.Add(header);

        if (string.Equals(item.Type, ChatTypes.Text, StringComparison.Ordinal))
        {
            var textBody = item.TryGetTextBody();
            contentStack.Children.Add(BuildTextMessageContent(textBody?.Text ?? string.Empty));
        }
        else if (string.Equals(item.Type, ChatTypes.File, StringComparison.Ordinal))
        {
            var fileBody = item.TryGetFileBody();
            if (fileBody is not null)
            {
                contentStack.Children.Add(BuildFileMessageContent(fileBody));
            }
        }

        row.Children.Add(contentStack);
        return row;
    }

    private UIElement BuildTextMessageContent(string text)
    {
        var singleCode = MessageValidator.ExtractSingleEmojiCode(text);
        if (!string.IsNullOrEmpty(singleCode))
        {
            var singleBitmap = TryGetEmojiBitmap(singleCode);
            if (singleBitmap is not null)
            {
                return new Image
                {
                    Width = 56,
                    Height = 56,
                    HorizontalAlignment = HorizontalAlignment.Left,
                    Source = singleBitmap,
                };
            }
        }

        var rtb = new RichTextBlock
        {
            FontSize = 14,
            Foreground = new SolidColorBrush(Color.FromArgb(255, 0xF1, 0xF5, 0xF9)),
            IsTextSelectionEnabled = true,
            TextWrapping = TextWrapping.Wrap,
            MaxWidth = 640,
        };
        var para = new Paragraph();
        foreach (var seg in MessageValidator.TokenizeEmojiText(text))
        {
            switch (seg)
            {
                case PlainTextSegment p:
                    para.Inlines.Add(new Run { Text = p.Value });
                    break;
                case EmojiSegment e:
                    var emojiBitmap = TryGetEmojiBitmap(e.Code);
                    if (emojiBitmap is not null)
                    {
                        para.Inlines.Add(new InlineUIContainer
                        {
                            Child = new Image
                            {
                                Width = 22,
                                Height = 22,
                                Margin = new Thickness(1, 0, 1, -4),
                                Source = emojiBitmap,
                            },
                        });
                    }
                    else
                    {
                        para.Inlines.Add(new Run { Text = e.Raw });
                    }
                    break;
            }
        }
        rtb.Blocks.Add(para);

        return new Border
        {
            Background = new SolidColorBrush(Color.FromArgb(255, 0x14, 0x17, 0x22)),
            BorderBrush = new SolidColorBrush(Color.FromArgb(32, 255, 255, 255)),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(12),
            Padding = new Thickness(12, 8, 12, 8),
            Child = rtb,
        };
    }

    private UIElement BuildFileMessageContent(FileBody file)
    {
        var resolvedUrl = _controller.ResolveMediaUrl(file.Url);
        var hasValidUri = Uri.TryCreate(resolvedUrl, UriKind.Absolute, out var mediaUri);

        if (hasValidUri && mediaUri is not null && file.Kind is FileKinds.Image or FileKinds.Gif)
        {
            var img = new Image
            {
                MaxWidth = 300,
                MaxHeight = 240,
                Stretch = Stretch.Uniform,
                Source = new BitmapImage(mediaUri),
            };
            var btn = new Button
            {
                Padding = new Thickness(0),
                CornerRadius = new CornerRadius(12),
                Background = new SolidColorBrush(Color.FromArgb(255, 0x14, 0x17, 0x22)),
                BorderBrush = new SolidColorBrush(Color.FromArgb(32, 255, 255, 255)),
                Content = img,
            };
            btn.Click += async (_, _) =>
            {
                try
                {
                    // 点击时实时生成新鲜预签名链接，避免在房内停留超 1 小时后打开 403 过期
                    var freshUrl = _controller.ResolveMediaUrl(file.Url);
                    await ShowImageLightboxAsync(freshUrl, file.FileName);
                }
                catch
                {
                    // ignore lightbox errors
                }
            };
            return btn;
        }

        if (hasValidUri && mediaUri is not null && file.Kind == FileKinds.Video)
        {
            var mediaSource = MediaSource.CreateFromUri(mediaUri);
            var player = new MediaPlayerElement
            {
                Width = 340,
                Height = 196,
                AreTransportControlsEnabled = true,
                AutoPlay = false,
                Source = mediaSource,
            };
            _chatVideoPlayers.Add((player, mediaSource));
            return new Border
            {
                CornerRadius = new CornerRadius(12),
                Background = new SolidColorBrush(Colors.Black),
                BorderBrush = new SolidColorBrush(Color.FromArgb(32, 255, 255, 255)),
                BorderThickness = new Thickness(1),
                Child = player,
            };
        }

        // 通用文件卡片
        var card = new Border
        {
            Background = new SolidColorBrush(Color.FromArgb(255, 0x14, 0x17, 0x22)),
            BorderBrush = new SolidColorBrush(Color.FromArgb(38, 255, 255, 255)),
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(12),
            Padding = new Thickness(12, 10, 12, 10),
            MinWidth = 220,
            MaxWidth = 360,
        };
        var stack = new Grid { ColumnSpacing = 10 };
        stack.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        stack.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        stack.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        stack.Children.Add(new FontIcon { Glyph = "\uE8A5", FontSize = 20, Foreground = new SolidColorBrush(Color.FromArgb(255, 0x81, 0x8C, 0xF8)) });

        var info = new StackPanel { Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
        info.Children.Add(new TextBlock { Text = file.FileName, FontSize = 13, TextTrimming = TextTrimming.CharacterEllipsis });
        info.Children.Add(new TextBlock { Text = AvatarImageHelper.FormatFileSize(file.Size), FontSize = 11, Foreground = new SolidColorBrush(Color.FromArgb(255, 0x94, 0xA3, 0xB8)) });
        Grid.SetColumn(info, 1);
        stack.Children.Add(info);

        var openBtn = new Button
        {
            Content = "打开",
            FontSize = 12,
            Padding = new Thickness(10, 4, 10, 4),
            CornerRadius = new CornerRadius(8),
        };
        openBtn.Click += (_, _) =>
        {
            try
            {
                var freshUrl = _controller.ResolveMediaUrl(file.Url);
                Process.Start(new ProcessStartInfo(freshUrl) { UseShellExecute = true });
            }
            catch
            {
                // ignore
            }
        };
        Grid.SetColumn(openBtn, 2);
        stack.Children.Add(openBtn);
        card.Child = stack;
        return card;
    }

    private async Task<ContentDialogResult?> ShowDialogSafeAsync(ContentDialog dialog)
    {
        if (_dialogOpen || XamlRoot is null) return null;
        _dialogOpen = true;
        try
        {
            dialog.XamlRoot = XamlRoot;
            return await dialog.ShowAsync();
        }
        catch
        {
            return null;
        }
        finally
        {
            _dialogOpen = false;
        }
    }

    private async Task ShowImageLightboxAsync(string url, string title)
    {
        if (!Uri.TryCreate(url, UriKind.Absolute, out var uri)) return;
        var dialog = new ContentDialog
        {
            Title = title,
            CloseButtonText = "关闭",
            Content = new Image
            {
                MaxWidth = 760,
                MaxHeight = 520,
                Stretch = Stretch.Uniform,
                Source = new BitmapImage(uri),
            },
        };
        await ShowDialogSafeAsync(dialog);
    }

    private void ClearDanmaku()
    {
        foreach (var sb in _activeDanmakuStoryboards.ToArray())
        {
            try { sb.Stop(); } catch { /* ignore */ }
        }
        _activeDanmakuStoryboards.Clear();
        DanmakuCanvas.Children.Clear();
    }

    private void OnDanmakuArrived(string senderName, string text)
    {
        if (!_isFullscreen || !_danmakuEnabled) return;
        var width = DanmakuCanvas.ActualWidth > 0 ? DanmakuCanvas.ActualWidth : 1080;
        var laneY = 58 + (_danmakuLane++ % 6) * 36;

        // 弹幕层支持行内 ::code:: 动图表情，不做单表情放大（遵守 specs/design.md）
        var rtb = new RichTextBlock
        {
            FontSize = 15,
            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
            Foreground = new SolidColorBrush(Colors.White),
            TextWrapping = TextWrapping.NoWrap,
            IsTextSelectionEnabled = false,
        };
        var para = new Paragraph();
        para.Inlines.Add(new Run
        {
            Text = $"{senderName}: ",
            Foreground = new SolidColorBrush(Color.FromArgb(220, 0xC7, 0xD2, 0xFE)),
        });
        foreach (var seg in MessageValidator.TokenizeEmojiText(text.Replace('\r', ' ').Replace('\n', ' ')))
        {
            switch (seg)
            {
                case PlainTextSegment p:
                    para.Inlines.Add(new Run { Text = p.Value });
                    break;
                case EmojiSegment e:
                    var emojiBitmap = TryGetEmojiBitmap(e.Code);
                    if (emojiBitmap is not null)
                    {
                        para.Inlines.Add(new InlineUIContainer
                        {
                            Child = new Image
                            {
                                Width = 20,
                                Height = 20,
                                Margin = new Thickness(1, 0, 1, -4),
                                Source = emojiBitmap,
                            },
                        });
                    }
                    else
                    {
                        para.Inlines.Add(new Run { Text = e.Raw });
                    }
                    break;
            }
        }
        rtb.Blocks.Add(para);

        var pill = new Border
        {
            Background = new SolidColorBrush(Color.FromArgb(110, 0x0D, 0x0F, 0x16)),
            CornerRadius = new CornerRadius(12),
            Padding = new Thickness(10, 4, 10, 4),
            Child = rtb,
        };

        pill.Measure(new Windows.Foundation.Size(double.PositiveInfinity, double.PositiveInfinity));
        var pillWidth = pill.DesiredSize.Width > 0 ? pill.DesiredSize.Width : 360;

        var tt = new TranslateTransform { X = width + 20, Y = laneY };
        pill.RenderTransform = tt;
        DanmakuCanvas.Children.Add(pill);

        var anim = new DoubleAnimation
        {
            From = width + 20,
            To = -(pillWidth + 40),
            Duration = TimeSpan.FromSeconds(7),
        };
        var sb = new Storyboard();
        Storyboard.SetTarget(anim, tt);
        Storyboard.SetTargetProperty(anim, "X");
        sb.Children.Add(anim);
        _activeDanmakuStoryboards.Add(sb);
        sb.Completed += (_, _) =>
        {
            _activeDanmakuStoryboards.Remove(sb);
            DanmakuCanvas.Children.Remove(pill);
        };
        sb.Begin();
    }

    private void OnUploadProgressChanged(Gua.Core.Media.UploadProgressInfo? progress)
    {
        if (progress is null)
        {
            UploadProgressBarContainer.Visibility = Visibility.Collapsed;
            return;
        }
        UploadProgressBarContainer.Visibility = Visibility.Visible;
        var resumedTag = progress.Resumed ? "（续传）" : string.Empty;
        UploadProgressLabel.Text = $"正在上传 {progress.FileName}{resumedTag} · {progress.Percent}%";
        UploadProgressBar.Value = progress.Percent;
    }

    private void OnMessageInputTextChanged(object sender, TextChangedEventArgs e)
    {
        var normalized = MessageInputBox.Text.Replace("\r\n", "\n").Replace('\r', '\n');
        var trimmed = normalized.Trim();
        var bytes = MessageValidator.GetUtf8ByteLength(trimmed);
        if (bytes > MessageValidator.MaxTextUtf8Bytes)
        {
            MessageInputBox.Text = MessageValidator.TrimToUtf8Bytes(trimmed, MessageValidator.MaxTextUtf8Bytes);
            MessageInputBox.SelectionStart = MessageInputBox.Text.Length;
            bytes = MessageValidator.GetUtf8ByteLength(MessageInputBox.Text.Trim());
        }

        // 遵守 specs/design.md：仅在接近 680B 上限（>= 500B）时显示静默计数
        if (bytes >= MessageValidator.SilentCounterThresholdBytes)
        {
            ByteCountText.Text = $"{bytes}/{MessageValidator.MaxTextUtf8Bytes}";
            ByteCountText.Foreground = new SolidColorBrush(bytes >= MessageValidator.MaxTextUtf8Bytes
                ? Color.FromArgb(255, 0xF8, 0x71, 0x71)
                : Color.FromArgb(255, 0x94, 0xA3, 0xB8));
            ByteCountText.Visibility = Visibility.Visible;
        }
        else
        {
            ByteCountText.Visibility = Visibility.Collapsed;
        }
    }

    private void OnFullscreenDanmakuTextChanged(object sender, TextChangedEventArgs e)
    {
        var normalized = FullscreenDanmakuInput.Text.Replace("\r\n", "\n").Replace('\r', '\n');
        var trimmed = normalized.Trim();
        if (MessageValidator.GetUtf8ByteLength(trimmed) > MessageValidator.MaxTextUtf8Bytes)
        {
            FullscreenDanmakuInput.Text = MessageValidator.TrimToUtf8Bytes(trimmed, MessageValidator.MaxTextUtf8Bytes);
            FullscreenDanmakuInput.SelectionStart = FullscreenDanmakuInput.Text.Length;
            _ = ShowFullscreenDanmakuErrorAsync($"弹幕最多 {MessageValidator.MaxTextUtf8Bytes} 字节");
        }
    }

    private async Task ShowFullscreenDanmakuErrorAsync(string message)
    {
        var seq = ++_danmakuErrorSeq;
        FullscreenDanmakuErrorText.Text = message;
        FullscreenDanmakuErrorBanner.Visibility = Visibility.Visible;
        try
        {
            await Task.Delay(2200);
            if (_danmakuErrorSeq == seq)
            {
                FullscreenDanmakuErrorBanner.Visibility = Visibility.Collapsed;
            }
        }
        catch
        {
            // ignore
        }
    }

    private void OnMessageInputPreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Enter)
        {
            var shift = InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Shift).HasFlag(CoreVirtualKeyStates.Down);
            if (!shift)
            {
                e.Handled = true;
                SendCurrentMessage();
            }
        }
    }

    private void OnSendMessageClick(object sender, RoutedEventArgs e) => SendCurrentMessage();

    private void SendCurrentMessage()
    {
        if (_controller.TrySendTextMessage(MessageInputBox.Text, out var err))
        {
            MessageInputBox.Text = string.Empty;
            SendErrorBanner.Visibility = Visibility.Collapsed;
        }
        else if (!string.IsNullOrWhiteSpace(err))
        {
            _ = ShowSendErrorAsync(err);
        }
    }

    private async Task ShowSendErrorAsync(string message)
    {
        var seq = ++_sendErrorSeq;
        SendErrorText.Text = message;
        SendErrorBanner.Visibility = Visibility.Visible;
        try
        {
            await Task.Delay(2400);
            if (_sendErrorSeq == seq)
            {
                SendErrorBanner.Visibility = Visibility.Collapsed;
            }
        }
        catch
        {
            // ignore
        }
    }

    private void OnFullscreenDanmakuKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Enter)
        {
            e.Handled = true;
            if (_controller.TrySendTextMessage(FullscreenDanmakuInput.Text, out var err))
            {
                FullscreenDanmakuInput.Text = string.Empty;
                FullscreenDanmakuErrorBanner.Visibility = Visibility.Collapsed;
            }
            else if (!string.IsNullOrWhiteSpace(err))
            {
                _ = ShowFullscreenDanmakuErrorAsync(err);
            }
        }
    }

    private void OnLeaveClick(object sender, RoutedEventArgs e)
    {
        if (_controller.LifecycleState == RoomLifecycleState.InRoom)
        {
            _onLeaveRoom();
        }
    }

    private void OnToggleMicClick(object sender, RoutedEventArgs e) => _controller.ToggleMic();
    private void OnToggleDeafenClick(object sender, RoutedEventArgs e) => _controller.ToggleDeafen();
    private void OnStopWatchingClick(object sender, RoutedEventArgs e) => _controller.StopWatchingLive();
    private void OnRetryLiveClick(object sender, RoutedEventArgs e) => _controller.RetryWatchingLive();
    private void OnToggleLiveMuteClick(object sender, RoutedEventArgs e) => _controller.ToggleLiveMuted();
    private void OnCancelUploadClick(object sender, RoutedEventArgs e) => _controller.CancelUpload();

    private async void OnReconnectVoiceClick(object sender, RoutedEventArgs e)
    {
        if (_reconnectingClickInFlight || _controller.LifecycleState != RoomLifecycleState.InRoom) return;
        _reconnectingClickInFlight = true;
        try
        {
            ReconnectVoiceButton.IsEnabled = false;
            await _controller.ReconnectVoiceAsync();
        }
        catch
        {
            // ignore reconnect errors (controller updates ConnectionState)
        }
        finally
        {
            _reconnectingClickInFlight = false;
            ReconnectVoiceButton.IsEnabled = _controller.LifecycleState == RoomLifecycleState.InRoom;
        }
    }

    private void OnToggleRailCollapseClick(object sender, RoutedEventArgs e)
    {
        _railCollapsed = !_railCollapsed;
        RenderVoiceRail();
    }

    private void OnToggleDanmakuClick(object sender, RoutedEventArgs e)
    {
        _danmakuEnabled = !_danmakuEnabled;
        FullscreenDanmakuToggle.Content = _danmakuEnabled ? "弹幕开" : "弹幕关";
        if (!_danmakuEnabled) ClearDanmaku();
    }

    private void OnToggleFullscreenClick(object sender, RoutedEventArgs e) =>
        SetFullscreenMode(!_isFullscreen);

    private void SetFullscreenMode(bool fullscreen)
    {
        _isFullscreen = fullscreen;
        _onFullscreenChanged(fullscreen);

        TopBarBorder.Visibility = fullscreen ? Visibility.Collapsed : Visibility.Visible;
        ReconnectBanner.Visibility =
            (!fullscreen && _controller.ConnectionState == VoiceConnectionState.Failed)
                ? Visibility.Visible
                : Visibility.Collapsed;
        MessagesAreaGrid.Visibility = fullscreen ? Visibility.Collapsed : Visibility.Visible;
        InputBarBorder.Visibility = fullscreen ? Visibility.Collapsed : Visibility.Visible;

        LiveStageRow.Height = fullscreen ? new GridLength(1, GridUnitType.Star) : GridLength.Auto;
        MessagesRow.Height = fullscreen ? new GridLength(0) : new GridLength(1, GridUnitType.Star);
        LiveStageContainer.Height = fullscreen ? double.NaN : 360;

        if (!fullscreen)
        {
            ClearDanmaku();
            FullscreenDanmakuErrorBanner.Visibility = Visibility.Collapsed;
        }

        DanmakuCanvas.Visibility = fullscreen ? Visibility.Visible : Visibility.Collapsed;
        FullscreenDanmakuToggle.Visibility = fullscreen ? Visibility.Visible : Visibility.Collapsed;
        FullscreenDanmakuInput.Visibility = fullscreen ? Visibility.Visible : Visibility.Collapsed;
        FullscreenMicBtn.Visibility = fullscreen ? Visibility.Visible : Visibility.Collapsed;
        FullscreenIcon.Glyph = fullscreen ? "\uE73F" : "\uE740";

        RenderVoiceRail();
    }

    private void OnLiveVolumeChanged(object sender, Microsoft.UI.Xaml.Controls.Primitives.RangeBaseValueChangedEventArgs e)
    {
        if (_updatingSliders) return;
        _controller.SetLiveVolume((float)(e.NewValue / 100.0));
    }

    private void OnVoiceVolumeChanged(object sender, Microsoft.UI.Xaml.Controls.Primitives.RangeBaseValueChangedEventArgs e)
    {
        if (_updatingSliders) return;
        _controller.SetVoiceVolume((float)(e.NewValue / 100.0));
    }

    private void OnAudioDeviceMenuRequested(object sender, RightTappedRoutedEventArgs e)
    {
        if (sender is FrameworkElement target)
        {
            _ = ShowAudioDeviceMenuAsync(target);
        }
    }

    private async Task ShowAudioDeviceMenuAsync(FrameworkElement target)
    {
        if (_controller.LifecycleState != RoomLifecycleState.InRoom) return;
        var sessionSeq = _controller.CurrentSessionSeq;
        var reqSeq = ++_audioMenuRequestSeq;

        try
        {
            // 将 WASAPI 设备枚举移至后台线程，避免右键点击阻塞 UI 线程
            var snapshot = await Task.Run(() => (
                CurrentRec: _controller.GetCurrentRecordingDeviceId(),
                RecDevices: _controller.GetRecordingDevices(),
                CurrentPlay: _controller.GetCurrentPlayoutDeviceId(),
                PlayDevices: _controller.GetPlayoutDevices()));

            if (_audioMenuRequestSeq != reqSeq ||
                !target.IsLoaded ||
                _controller.CurrentSessionSeq != sessionSeq ||
                _controller.LifecycleState != RoomLifecycleState.InRoom)
            {
                return;
            }

            var flyout = new MenuFlyout();
            var recSub = new MenuFlyoutSubItem { Text = "输入设备（麦克风）" };
            if (snapshot.RecDevices.Count == 0)
            {
                recSub.Items.Add(new MenuFlyoutItem { Text = "系统默认", IsEnabled = false });
            }
            else
            {
                foreach (var d in snapshot.RecDevices)
                {
                    var item = new ToggleMenuFlyoutItem
                    {
                        Text = d.DeviceName,
                        IsChecked = string.Equals(d.DeviceId, snapshot.CurrentRec, StringComparison.Ordinal),
                    };
                    var id = d.DeviceId;
                    item.Click += (_, _) => _ = Task.Run(() => _controller.SetRecordingDevice(id));
                    recSub.Items.Add(item);
                }
            }

            var playSub = new MenuFlyoutSubItem { Text = "输出设备（扬声器 / 耳机）" };
            if (snapshot.PlayDevices.Count == 0)
            {
                playSub.Items.Add(new MenuFlyoutItem { Text = "系统默认", IsEnabled = false });
            }
            else
            {
                foreach (var d in snapshot.PlayDevices)
                {
                    var item = new ToggleMenuFlyoutItem
                    {
                        Text = d.DeviceName,
                        IsChecked = string.Equals(d.DeviceId, snapshot.CurrentPlay, StringComparison.Ordinal),
                    };
                    var id = d.DeviceId;
                    item.Click += (_, _) => _ = Task.Run(() => _controller.SetPlayoutDevice(id));
                    playSub.Items.Add(item);
                }
            }

            flyout.Items.Add(recSub);
            flyout.Items.Add(playSub);
            flyout.ShowAt(target);
        }
        catch
        {
            // ignore device menu enumeration errors
        }
    }

    private async void OnPickMediaClick(object sender, RoutedEventArgs e)
    {
        if (_controller.LifecycleState != RoomLifecycleState.InRoom) return;
        try
        {
            await PickAndSendFileAsync([".png", ".jpg", ".jpeg", ".webp", ".gif", ".bmp", ".mp4", ".mov", ".mkv", ".webm"]);
        }
        catch
        {
            // ignore unexpected picker errors
        }
    }

    private async void OnPickFileClick(object sender, RoutedEventArgs e)
    {
        if (_controller.LifecycleState != RoomLifecycleState.InRoom) return;
        try
        {
            await PickAndSendFileAsync(["*"]);
        }
        catch
        {
            // ignore unexpected picker errors
        }
    }

    private async Task PickAndSendFileAsync(string[] extensions)
    {
        if (_controller.LifecycleState != RoomLifecycleState.InRoom) return;
        var sessionSeq = _controller.CurrentSessionSeq;
        var picker = new FileOpenPicker();
        InitializeWithWindow.Initialize(picker, _hwnd);
        foreach (var ext in extensions) picker.FileTypeFilter.Add(ext);

        var file = await picker.PickSingleFileAsync();
        if (file is null || _controller.CurrentSessionSeq != sessionSeq || !_controller.IsInRoom) return;

        try
        {
            var metadata = await ExtractLocalMediaMetadataAsync(file);
            if (_controller.CurrentSessionSeq != sessionSeq || !_controller.IsInRoom) return;
            await _controller.SendFileAsync(file.Path, metadata);
        }
        catch (OperationCanceledException) when (_controller.IsUploadCancelRequested || _controller.CurrentSessionSeq != sessionSeq || !_controller.IsInRoom)
        {
            // 用户主动取消上传或已离开当前房间
        }
        catch (OperationCanceledException)
        {
            if (_controller.CurrentSessionSeq != sessionSeq || !_controller.IsInRoom) return;
            var timeoutDialog = new ContentDialog
            {
                Title = "发送失败",
                Content = "上传超时，请检查网络后重试",
                CloseButtonText = "确定",
            };
            await ShowDialogSafeAsync(timeoutDialog);
        }
        catch (Exception ex)
        {
            if (_controller.CurrentSessionSeq != sessionSeq || !_controller.IsInRoom) return;
            var safeMsg = ex is InvalidOperationException && ex.Message is
                "暂未启用文件上传功能" or
                "文件信息过长，未能发送到房间" or
                "当前未连接到房间，暂时无法发送文件" or
                "当前未连接到房间，文件未能发送" or
                "已有文件正在上传，请稍候"
                ? ex.Message
                : ex is FileNotFoundException
                    ? "无法读取所选文件"
                    : "上传失败，请检查网络后重试";
            var errDialog = new ContentDialog
            {
                Title = "发送失败",
                Content = safeMsg,
                CloseButtonText = "确定",
            };
            await ShowDialogSafeAsync(errDialog);
        }
    }

    private static async Task<Gua.Core.Media.MediaMetadata?> ExtractLocalMediaMetadataAsync(Windows.Storage.StorageFile file)
    {
        try
        {
            var mime = Gua.Core.Media.OssUploader.InferMimeType(file.ContentType, file.Name);
            var kind = Gua.Core.Media.OssUploader.ResolveFileKind(mime, file.Name);
            if (kind is FileKinds.Image or FileKinds.Gif)
            {
                var props = await file.Properties.GetImagePropertiesAsync();
                if (props.Width > 0 && props.Height > 0)
                {
                    return new Gua.Core.Media.MediaMetadata((int)props.Width, (int)props.Height, null);
                }
            }
            else if (kind == FileKinds.Video)
            {
                var props = await file.Properties.GetVideoPropertiesAsync();
                int? w = props.Width > 0 ? (int)props.Width : null;
                int? h = props.Height > 0 ? (int)props.Height : null;
                long? durMs = props.Duration.TotalMilliseconds > 0
                    ? (long)Math.Round(props.Duration.TotalMilliseconds)
                    : null;
                if (w is not null || h is not null || durMs is not null)
                {
                    return new Gua.Core.Media.MediaMetadata(w, h, durMs);
                }
            }
        }
        catch
        {
            // ignore metadata extraction failure
        }
        return null;
    }

    private async void OnOpenBroadcastDialogClick(object sender, RoutedEventArgs e)
    {
        if (_broadcastDialogOpening || !_controller.IsInRoom) return;
        _broadcastDialogOpening = true;
        var sessionSeq = _controller.CurrentSessionSeq;
        try
        {
            while (true)
            {
                var creds = await _controller.FetchFreshBroadcastCredentialsAsync();
                if (!_controller.IsInRoom || _controller.CurrentSessionSeq != sessionSeq)
                {
                    return;
                }

                if (creds is null)
                {
                    var isBroadcasting = _controller.IsBroadcastingLive;
                    var unconfigured = new ContentDialog
                    {
                        Title = "电脑开播",
                        Content = isBroadcasting
                            ? "暂未获取到最新推流地址，你可以点击重试或直接结束当前直播。"
                            : "暂未获取推流地址，请稍后重试。",
                        PrimaryButtonText = isBroadcasting ? "结束直播" : "重试",
                        SecondaryButtonText = isBroadcasting ? "重试" : string.Empty,
                        CloseButtonText = "关闭",
                        DefaultButton = ContentDialogButton.Primary,
                    };
                    var failResult = await ShowDialogSafeAsync(unconfigured);
                    if (!_controller.IsInRoom || _controller.CurrentSessionSeq != sessionSeq)
                    {
                        return;
                    }
                    if (isBroadcasting && failResult == ContentDialogResult.Primary)
                    {
                        _controller.ToggleBroadcastLive();
                        return;
                    }
                    if ((!isBroadcasting && failResult == ContentDialogResult.Primary) ||
                        (isBroadcasting && failResult == ContentDialogResult.Secondary))
                    {
                        continue;
                    }
                    return;
                }

                static Grid BuildCopyField(string label, string value)
                {
                    var wrapper = new Grid { RowSpacing = 4 };
                    wrapper.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
                    wrapper.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

                    wrapper.Children.Add(new TextBlock
                    {
                        Text = label,
                        FontSize = 12,
                        Foreground = new SolidColorBrush(Color.FromArgb(255, 0x94, 0xA3, 0xB8)),
                    });

                    var box = new Border
                    {
                        Background = new SolidColorBrush(Color.FromArgb(255, 0x0D, 0x0F, 0x16)),
                        BorderBrush = new SolidColorBrush(Color.FromArgb(36, 255, 255, 255)),
                        BorderThickness = new Thickness(1),
                        CornerRadius = new CornerRadius(10),
                        Padding = new Thickness(10, 8, 8, 8),
                    };
                    var row = new Grid { ColumnSpacing = 8 };
                    row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                    row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

                    row.Children.Add(new TextBlock
                    {
                        Text = value,
                        FontSize = 12,
                        FontFamily = new FontFamily("Consolas"),
                        Foreground = new SolidColorBrush(Color.FromArgb(255, 0xA5, 0xB4, 0xFC)),
                        TextWrapping = TextWrapping.Wrap,
                        IsTextSelectionEnabled = true,
                        VerticalAlignment = VerticalAlignment.Center,
                    });

                    var copyBtn = new Button
                    {
                        Content = "复制",
                        FontSize = 12,
                        Padding = new Thickness(10, 4, 10, 4),
                        CornerRadius = new CornerRadius(8),
                    };
                    copyBtn.Click += async (_, _) =>
                    {
                        try
                        {
                            var pkg = new DataPackage();
                            pkg.SetText(value);
                            Clipboard.SetContent(pkg);
                            copyBtn.Content = "已复制";
                            await Task.Delay(1500);
                            copyBtn.Content = "复制";
                        }
                        catch
                        {
                            // ignore clipboard contention errors
                        }
                    };
                    Grid.SetColumn(copyBtn, 1);
                    row.Children.Add(copyBtn);
                    box.Child = row;
                    Grid.SetRow(box, 1);
                    wrapper.Children.Add(box);
                    return wrapper;
                }

                // 同时展示 eRTMP（推荐，OBS 选「自定义...」填入服务器 + 推流码）与 WHIP 推流地址
                var body = new StackPanel { Spacing = 14, Width = 460 };

                var ertmpPanel = new StackPanel { Spacing = 8 };
                ertmpPanel.Children.Add(new TextBlock
                {
                    Text = "方式一：自定义推流（eRTMP 推荐）",
                    FontSize = 13,
                    FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                });
                ertmpPanel.Children.Add(new TextBlock
                {
                    Text = "在 OBS「设置 → 直播」中将服务选为「自定义...」，分别填入下方服务器与推流码；编码器推荐关闭 B 帧、关键帧间隔 1~2 秒。",
                    FontSize = 12,
                    Foreground = new SolidColorBrush(Color.FromArgb(255, 0x94, 0xA3, 0xB8)),
                    TextWrapping = TextWrapping.Wrap,
                });
                ertmpPanel.Children.Add(BuildCopyField("服务器", creds.Ertmp.Server));
                ertmpPanel.Children.Add(BuildCopyField("推流码", creds.Ertmp.StreamKey));
                body.Children.Add(ertmpPanel);

                var whipPanel = new StackPanel { Spacing = 8 };
                whipPanel.Children.Add(new TextBlock
                {
                    Text = "方式二：WHIP 推流",
                    FontSize = 13,
                    FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                });
                whipPanel.Children.Add(new TextBlock
                {
                    Text = "在 OBS「设置 → 直播」中将服务选为「WHIP」，粘贴下方地址，Bearer Token 留空。",
                    FontSize = 12,
                    Foreground = new SolidColorBrush(Color.FromArgb(255, 0x94, 0xA3, 0xB8)),
                    TextWrapping = TextWrapping.Wrap,
                });
                whipPanel.Children.Add(BuildCopyField("WHIP 地址", creds.WhipUrl));
                body.Children.Add(whipPanel);

                var dialog = new ContentDialog
                {
                    Title = "电脑开播",
                    Content = new ScrollViewer { MaxHeight = 460, Content = body },
                    PrimaryButtonText = _controller.IsBroadcastingLive ? "结束直播" : "开始直播",
                    CloseButtonText = "关闭",
                    DefaultButton = ContentDialogButton.Primary,
                };

                var result = await ShowDialogSafeAsync(dialog);
                if (result == ContentDialogResult.Primary &&
                    _controller.IsInRoom &&
                    _controller.CurrentSessionSeq == sessionSeq)
                {
                    _controller.ToggleBroadcastLive();
                }
                return;
            }
        }
        catch
        {
            // ignore unexpected dialog errors
        }
        finally
        {
            _broadcastDialogOpening = false;
        }
    }

    private void OnOpenGamePickerClick(object sender, RoutedEventArgs e)
    {
        if (_controller.LifecycleState != RoomLifecycleState.InRoom || _controller.ActiveSubRoom is not null)
        {
            return;
        }
        _ = ShowGamePickerDialogAsync();
    }

    private async Task ShowGamePickerDialogAsync()
    {
        var sessionSeq = _controller.CurrentSessionSeq;
        GameManifestEntry? selectedNewGame = null;
        ActiveGameTable? selectedTable = null;

        var dialog = new ContentDialog
        {
            Title = "小游戏",
            CloseButtonText = "关闭",
        };

        var body = new StackPanel { Spacing = 14, Width = 420 };
        var tables = _controller.ActiveGameTables;
        if (tables.Count > 0)
        {
            body.Children.Add(new TextBlock
            {
                Text = $"房间进行中（{tables.Count} 桌）",
                FontSize = 13,
                FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                Foreground = new SolidColorBrush(Color.FromArgb(255, 0xC4, 0xB5, 0xFD)),
            });

            foreach (var table in tables)
            {
                var captured = table;
                var phaseText = string.Equals(table.Phase, GamePhases.Lobby, StringComparison.Ordinal)
                    ? "等待开始"
                    : string.Equals(table.Phase, GamePhases.Playing, StringComparison.Ordinal)
                        ? "对局中"
                        : "本局已结束";
                var specSuffix = table.SpectatorCount > 0 ? $" · {table.SpectatorCount}人观战" : string.Empty;

                var rowGrid = new Grid { ColumnSpacing = 10 };
                rowGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                rowGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

                var info = new StackPanel { Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
                info.Children.Add(new TextBlock
                {
                    Text = $"{table.GameName} · {table.Players.Count}/{table.MaxPlayers}人",
                    FontSize = 14,
                    FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                    Foreground = new SolidColorBrush(Color.FromArgb(255, 0xF1, 0xF5, 0xF9)),
                });
                info.Children.Add(new TextBlock
                {
                    Text = $"{phaseText}{specSuffix}",
                    FontSize = 12,
                    Foreground = new SolidColorBrush(Color.FromArgb(255, 0x94, 0xA3, 0xB8)),
                });
                rowGrid.Children.Add(info);

                var joinBtn = new Button
                {
                    Content = table.CanJoinAsPlayer ? "加入" : "观战",
                    FontSize = 12,
                    Padding = new Thickness(14, 6, 14, 6),
                    CornerRadius = new CornerRadius(10),
                    Background = new SolidColorBrush(table.CanJoinAsPlayer
                        ? Color.FromArgb(255, 0x7C, 0x3A, 0xED)
                        : Color.FromArgb(255, 0x33, 0x41, 0x55)),
                    Foreground = new SolidColorBrush(Colors.White),
                    BorderThickness = new Thickness(0),
                    VerticalAlignment = VerticalAlignment.Center,
                };
                joinBtn.Click += (_, _) =>
                {
                    selectedTable = captured;
                    dialog.Hide();
                };
                Grid.SetColumn(joinBtn, 1);
                rowGrid.Children.Add(joinBtn);

                body.Children.Add(new Border
                {
                    Background = new SolidColorBrush(Color.FromArgb(255, 0x18, 0x1C, 0x2B)),
                    BorderBrush = new SolidColorBrush(Color.FromArgb(60, 0x8B, 0x5C, 0xF6)),
                    BorderThickness = new Thickness(1),
                    CornerRadius = new CornerRadius(12),
                    Padding = new Thickness(12, 10, 12, 10),
                    Child = rowGrid,
                });
            }
        }

        body.Children.Add(new TextBlock
        {
            Text = "开一局新游戏",
            FontSize = 13,
            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
            Foreground = new SolidColorBrush(Color.FromArgb(255, 0xCB, 0xD5, 0xE1)),
        });

        if (_controller.Assets.Games.Count == 0)
        {
            body.Children.Add(new TextBlock
            {
                Text = "暂无可用小游戏",
                FontSize = 13,
                Foreground = new SolidColorBrush(Color.FromArgb(255, 0x94, 0xA3, 0xB8)),
            });
        }
        else
        {
            foreach (var game in _controller.Assets.Games)
            {
                var captured = game;
                var cardGrid = new Grid { ColumnSpacing = 12 };
                cardGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                cardGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                cardGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

                var iconPath = Path.Combine(_controller.Assets.SharedRootDir, "games", game.Icon.Replace('/', Path.DirectorySeparatorChar));
                UIElement iconEl = File.Exists(iconPath)
                    ? new Image { Width = 40, Height = 40, Source = new SvgImageSource(new Uri(iconPath)) }
                    : new FontIcon { Glyph = "\uE7FC", FontSize = 24, Foreground = new SolidColorBrush(Color.FromArgb(255, 0xA7, 0x8B, 0xFA)) };
                cardGrid.Children.Add(new Border
                {
                    Width = 46,
                    Height = 46,
                    CornerRadius = new CornerRadius(12),
                    Background = new SolidColorBrush(Color.FromArgb(40, 0x7C, 0x3A, 0xED)),
                    Child = iconEl,
                });

                var meta = new StackPanel { Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
                meta.Children.Add(new TextBlock
                {
                    Text = $"{game.Name}（{game.MinPlayers}~{game.MaxPlayers}人）",
                    FontSize = 14,
                    FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                    Foreground = new SolidColorBrush(Color.FromArgb(255, 0xF1, 0xF5, 0xF9)),
                });
                meta.Children.Add(new TextBlock
                {
                    Text = game.Subtitle,
                    FontSize = 12,
                    Foreground = new SolidColorBrush(Color.FromArgb(255, 0x94, 0xA3, 0xB8)),
                    TextWrapping = TextWrapping.Wrap,
                });
                Grid.SetColumn(meta, 1);
                cardGrid.Children.Add(meta);

                var startBtn = new Button
                {
                    Content = "开桌",
                    FontSize = 12,
                    Padding = new Thickness(14, 6, 14, 6),
                    CornerRadius = new CornerRadius(10),
                    Background = new SolidColorBrush(Color.FromArgb(255, 0x7C, 0x3A, 0xED)),
                    Foreground = new SolidColorBrush(Colors.White),
                    BorderThickness = new Thickness(0),
                    VerticalAlignment = VerticalAlignment.Center,
                };
                startBtn.Click += (_, _) =>
                {
                    selectedNewGame = captured;
                    dialog.Hide();
                };
                Grid.SetColumn(startBtn, 2);
                cardGrid.Children.Add(startBtn);

                body.Children.Add(new Border
                {
                    Background = new SolidColorBrush(Color.FromArgb(255, 0x14, 0x17, 0x22)),
                    BorderBrush = new SolidColorBrush(Color.FromArgb(36, 255, 255, 255)),
                    BorderThickness = new Thickness(1),
                    CornerRadius = new CornerRadius(12),
                    Padding = new Thickness(12, 10, 12, 10),
                    Child = cardGrid,
                });
            }
        }

        dialog.Content = new ScrollViewer { MaxHeight = 440, Content = body };
        await ShowDialogSafeAsync(dialog);

        if (!_controller.IsInRoom || _controller.CurrentSessionSeq != sessionSeq) return;
        if (selectedTable is not null)
        {
            _controller.JoinGameSubRoom(selectedTable);
        }
        else if (selectedNewGame is not null)
        {
            _controller.CreateGameSubRoom(selectedNewGame);
        }
    }
}
