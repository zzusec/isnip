using System.Windows.Media;
using Microsoft.Win32;
using MediaColor = System.Windows.Media.Color;

namespace iSnip.App.Services;

/// <summary>
/// Magpie Neutral Minimalist Design Tokens synced with macOS iSnip.
/// Automatically detects Windows 11 system light/dark mode.
/// </summary>
public sealed class MagpieTheme
{
    public bool IsDark { get; }

    public MagpieTheme(bool isDark) => IsDark = isDark;

    public static MagpieTheme Current => new(IsSystemDarkMode());

    public static bool IsSystemDarkMode()
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize");
            if (key?.GetValue("AppsUseLightTheme") is int val)
                return val == 0;
        }
        catch { }
        return true;
    }

    public SolidColorBrush CanvasBg => Brush(IsDark ? "#131316" : "#F7F7F8");
    public SolidColorBrush CardBg => Brush(IsDark ? "#1C1C20" : "#FFFFFF");
    public SolidColorBrush SubtleSurface => Brush(IsDark ? "#25252A" : "#F6F6F8");
    public SolidColorBrush CardBorder => Brush(IsDark ? "#2B2B31" : "#E6E6EA");
    public SolidColorBrush RowDivider => Brush(IsDark ? "#26262C" : "#EFEFF2");
    public SolidColorBrush InkPrimary => Brush(IsDark ? "#F4F4F6" : "#18181B");
    public SolidColorBrush InkSecondary => Brush(IsDark ? "#9E9EA8" : "#71717A");
    public SolidColorBrush NavActivePill => Brush(IsDark ? "#2A2A31" : "#EAEAEF");
    public SolidColorBrush Accent => Brush("#0A84FF");
    public SolidColorBrush Danger => Brush("#EF4444");
    public SolidColorBrush Success => Brush("#10B981");

    public static SolidColorBrush Brush(string hex)
    {
        var c = (MediaColor)System.Windows.Media.ColorConverter.ConvertFromString(hex);
        var b = new SolidColorBrush(c);
        b.Freeze();
        return b;
    }
}
