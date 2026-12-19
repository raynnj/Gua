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

    public static Border CreateAvatarCircle(SharedAssetsCatalog catalog, int avatarId, double size, bool isSpeaking = false)
    {
        var entry = catalog.GetAvatar(avatarId);
        var bg = ParseHexColor(entry?.Bg, Color.FromArgb(255, 0x28, 0x2E, 0x45));
        var img = new Image
        {
            Width = size - 4,
            Height = size - 4,
            Stretch = Stretch.UniformToFill,
        };

        var filePath = catalog.GetAvatarFilePath(avatarId);
        if (!string.IsNullOrEmpty(filePath) && File.Exists(filePath))
        {
            img.Source = new SvgImageSource(new Uri(filePath));
        }

        return new Border
        {
            Width = size,
            Height = size,
            CornerRadius = new CornerRadius(size / 2.0),
            Background = new SolidColorBrush(bg),
            BorderBrush = new SolidColorBrush(isSpeaking
                ? Color.FromArgb(255, 0x22, 0xC5, 0x5E)
                : Color.FromArgb(64, 255, 255, 255)),
            BorderThickness = new Thickness(isSpeaking ? 2 : 1),
            Child = img,
        };
    }

    public static string FormatFileSize(long bytes)
    {
        if (bytes < 1024) return $"{bytes} B";
        if (bytes < 1024 * 1024) return $"{bytes / 1024.0:F1} KB";
        if (bytes < 1024L * 1024 * 1024) return $"{bytes / (1024.0 * 1024.0):F1} MB";
        return $"{bytes / (1024.0 * 1024.0 * 1024.0):F2} GB";
    }
}
