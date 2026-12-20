using Gua.Core.Assets;
using Microsoft.UI;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.UI;

namespace Gua.App.Helpers;

internal static class AvatarImageHelper
{
    public static Color ParseHexColor(string? hex, Color fallback)
    {
        if (string.IsNullOrWhiteSpace(hex)) return fallback;
        var clean = hex.Trim().TrimStart('#');
        if (clean.Length == 6 &&
            byte.TryParse(clean[0..2], System.Globalization.NumberStyles.HexNumber, null, out var r) &&
            byte.TryParse(clean[2..4], System.Globalization.NumberStyles.HexNumber, null, out var g) &&
            byte.TryParse(clean[4..6], System.Globalization.NumberStyles.HexNumber, null, out var b))
        {
            return Color.FromArgb(255, r, g, b);
        }
        return fallback;
    }

    private static readonly Dictionary<int, SvgImageSource> SvgCache = new();
    private static readonly SolidColorBrush SpeakingBorderBrush = new(Color.FromArgb(255, 0x22, 0xC5, 0x5E));
    private static readonly SolidColorBrush IdleBorderBrush = new(Color.FromArgb(64, 255, 255, 255));

    public static SvgImageSource? GetAvatarSvgSource(SharedAssetsCatalog catalog, int avatarId)
    {
        if (SvgCache.TryGetValue(avatarId, out var cached))
        {
            return cached;
        }

        var filePath = catalog.GetAvatarFilePath(avatarId);
        if (string.IsNullOrEmpty(filePath) || !File.Exists(filePath))
        {
            return null;
        }

        var source = new SvgImageSource(new Uri(filePath));
        SvgCache[avatarId] = source;
        return source;
    }

    public static Border CreateAvatarCircle(SharedAssetsCatalog catalog, int avatarId, double size, bool isSpeaking = false)
    {
        var entry = catalog.GetAvatar(avatarId);
        var bg = ParseHexColor(entry?.Bg, Color.FromArgb(255, 0x28, 0x2E, 0x45));
        var img = new Image
        {
            Width = size - 4,
            Height = size - 4,
            Stretch = Stretch.UniformToFill,
            Source = GetAvatarSvgSource(catalog, avatarId),
        };

        return new Border
        {
            Width = size,
            Height = size,
            CornerRadius = new CornerRadius(size / 2.0),
            Background = new SolidColorBrush(bg),
            BorderBrush = isSpeaking ? SpeakingBorderBrush : IdleBorderBrush,
            BorderThickness = new Thickness(isSpeaking ? 2 : 1),
            Child = img,
        };
    }

    public static void UpdateAvatarCircle(Border border, SharedAssetsCatalog catalog, int avatarId, bool isSpeaking)
    {
        var entry = catalog.GetAvatar(avatarId);
        var bg = ParseHexColor(entry?.Bg, Color.FromArgb(255, 0x28, 0x2E, 0x45));
        border.Background = new SolidColorBrush(bg);
        UpdateSpeakingBorder(border, isSpeaking);
        if (border.Child is Image img)
        {
            img.Source = GetAvatarSvgSource(catalog, avatarId);
        }
    }

    public static void UpdateSpeakingBorder(Border border, bool isSpeaking)
    {
        border.BorderBrush = isSpeaking ? SpeakingBorderBrush : IdleBorderBrush;
        border.BorderThickness = new Thickness(isSpeaking ? 2 : 1);
    }

    public static string FormatFileSize(long bytes)
    {
        if (bytes < 1024) return $"{bytes} B";
        if (bytes < 1024 * 1024) return $"{bytes / 1024.0:F1} KB";
        if (bytes < 1024L * 1024 * 1024) return $"{bytes / (1024.0 * 1024.0):F1} MB";
        return $"{bytes / (1024.0 * 1024.0 * 1024.0):F2} GB";
    }
}
