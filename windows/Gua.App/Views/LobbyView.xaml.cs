using Gua.App.Helpers;
using Gua.App.ViewModels;
using Gua.Core.Engines;
using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.System;
using Windows.UI;

namespace Gua.App.Views;

public sealed partial class LobbyView : UserControl
{
    private readonly RoomSessionController _controller;
    private readonly Action<string, string, int, bool> _onEnterRoom;
    private int _selectedAvatarId;
    private string _selectedCategory = "all";

    public LobbyView(RoomSessionController controller, Action<string, string, int, bool> onEnterRoom)
    {
        InitializeComponent();
        _controller = controller;
        _onEnterRoom = onEnterRoom;
        _controller.LifecycleStateChanged += OnLifecycleStateChanged;
        RefreshFromProfile();
    }

    public void RefreshFromProfile()
    {
        var profile = _controller.Profile;
        _selectedAvatarId = profile.AvatarId;
        NicknameBox.Text = profile.Nickname;
        // 遵守 AGENTS.md：首屏房间号始终为空，不保存最近访问房间历史
        RoomIdBox.Text = string.Empty;
        DefaultMicSwitch.IsOn = profile.DefaultMicOn;
        ErrorText.Visibility = Visibility.Collapsed;

        RenderSelectedAvatar();
        RenderCategories();
        RenderAvatarGrid();
        UpdateEnteringState(_controller.LifecycleState);
    }

    private void OnLifecycleStateChanged(RoomLifecycleState state) => UpdateEnteringState(state);

    private void UpdateEnteringState(RoomLifecycleState state)
    {
        var isBusy = state != RoomLifecycleState.Idle;
        var isEntering = state == RoomLifecycleState.Entering;
        AvatarPickerCard.IsHitTestVisible = !isBusy;
        AvatarPickerCard.Opacity = isBusy ? 0.6 : 1.0;
        NicknameBox.IsEnabled = !isBusy;
        RoomIdBox.IsEnabled = !isBusy;
        RandomRoomButton.IsEnabled = !isBusy;
        DefaultMicSwitch.IsEnabled = !isBusy;
        EnterButton.IsEnabled = !isBusy;
        EnterProgressRing.IsActive = isEntering;
        EnterProgressRing.Visibility = isEntering ? Visibility.Visible : Visibility.Collapsed;
        EnterButtonText.Text = isEntering ? "正在进入…" : "进入房间";
    }

    private void RenderSelectedAvatar()
    {
        SelectedAvatarHost.Content = AvatarImageHelper.CreateAvatarCircle(_controller.Assets, _selectedAvatarId, 76);
    }

    private void RenderCategories()
    {
        CategoryBar.Children.Clear();
        foreach (var cat in _controller.Assets.AvatarCategories)
        {
            var isSelected = string.Equals(cat.Id, _selectedCategory, StringComparison.Ordinal);
            var btn = new Button
            {
                Content = cat.Label,
                FontSize = 12,
                Padding = new Thickness(12, 5, 12, 5),
                CornerRadius = new CornerRadius(14),
                Background = new SolidColorBrush(isSelected
                    ? Color.FromArgb(255, 0x58, 0x65, 0xF2)
                    : Color.FromArgb(255, 0x1C, 0x20, 0x30)),
                Foreground = new SolidColorBrush(isSelected
                    ? Colors.White
                    : Color.FromArgb(255, 0x94, 0xA3, 0xB8)),
                BorderThickness = new Thickness(0),
            };
            btn.Click += (_, _) =>
            {
                _selectedCategory = cat.Id;
                RenderCategories();
                RenderAvatarGrid();
            };
            CategoryBar.Children.Add(btn);
        }
    }

    private void RenderAvatarGrid()
    {
        AvatarGrid.Children.Clear();
        var filtered = _selectedCategory == "all"
            ? _controller.Assets.Avatars
            : _controller.Assets.Avatars.Where(a => string.Equals(a.Category, _selectedCategory, StringComparison.Ordinal)).ToList();

        foreach (var avatar in filtered)
        {
            var isSelected = avatar.Id == _selectedAvatarId;
            var circle = AvatarImageHelper.CreateAvatarCircle(_controller.Assets, avatar.Id, 44);
            var btn = new Button
            {
                Width = 54,
                Height = 54,
                Margin = new Thickness(3),
                Padding = new Thickness(0),
                CornerRadius = new CornerRadius(27),
                Background = new SolidColorBrush(isSelected
                    ? Color.FromArgb(72, 0x58, 0x65, 0xF2)
                    : Colors.Transparent),
                BorderBrush = new SolidColorBrush(isSelected
                    ? Color.FromArgb(255, 0x7C, 0x5C, 0xFF)
                    : Colors.Transparent),
                BorderThickness = new Thickness(isSelected ? 2 : 0),
                Content = circle,
            };
            var id = avatar.Id;
            btn.Click += (_, _) =>
            {
                _selectedAvatarId = id;
                RenderSelectedAvatar();
                RenderAvatarGrid();
            };
            AvatarGrid.Children.Add(btn);
        }
    }

    private void OnRandomRoomClick(object sender, RoutedEventArgs e)
    {
        RoomIdBox.Text = UlidGenerator.GenerateRandomRoomId();
        ErrorText.Visibility = Visibility.Collapsed;
    }

    private void OnRoomIdTextChanged(object sender, TextChangedEventArgs e)
    {
        var raw = RoomIdBox.Text;
        if (string.IsNullOrEmpty(raw)) return;

        var filtered = new System.Text.StringBuilder(raw.Length);
        foreach (var ch in raw)
        {
            if ((ch >= 'a' && ch <= 'z') ||
                (ch >= 'A' && ch <= 'Z') ||
                (ch >= '0' && ch <= '9') ||
                ch is '_' or '-')
            {
                filtered.Append(ch);
                if (filtered.Length >= 32) break;
            }
        }

        var next = filtered.ToString();
        if (!string.Equals(raw, next, StringComparison.Ordinal))
        {
            RoomIdBox.Text = next;
            RoomIdBox.SelectionStart = next.Length;
        }
    }

    private void OnRoomInputKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Enter)
        {
            e.Handled = true;
            TryEnterRoom();
        }
    }

    private void OnEnterRoomClick(object sender, RoutedEventArgs e) => TryEnterRoom();

    private void TryEnterRoom()
    {
        if (_controller.LifecycleState != RoomLifecycleState.Idle) return;

        var roomId = RoomIdBox.Text.Trim();
        if (string.IsNullOrWhiteSpace(roomId))
        {
            ErrorText.Text = "请输入或随机生成一个房间号";
            ErrorText.Visibility = Visibility.Visible;
            return;
        }

        if (roomId.Length > 32 || !IsValidAsciiRoomId(roomId))
        {
            ErrorText.Text = "房间号仅支持字母、数字、下划线和短横线（最多 32 位）";
            ErrorText.Visibility = Visibility.Visible;
            return;
        }

        var nick = NicknameBox.Text.Trim();
        if (string.IsNullOrWhiteSpace(nick))
        {
            nick = "好友";
        }

        ErrorText.Visibility = Visibility.Collapsed;
        _onEnterRoom(roomId, nick, _selectedAvatarId, DefaultMicSwitch.IsOn);
    }

    private static bool IsValidAsciiRoomId(string roomId)
    {
        foreach (var ch in roomId)
        {
            if (!((ch >= 'a' && ch <= 'z') ||
                  (ch >= 'A' && ch <= 'Z') ||
                  (ch >= '0' && ch <= '9') ||
                  ch is '_' or '-'))
            {
                return false;
            }
        }
        return roomId.Length is >= 1 and <= 32;
    }
}
