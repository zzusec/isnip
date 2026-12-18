using System.Windows;
using System.Windows.Media;
using iSnip.Core.Models;
using Microsoft.Win32;
using MediaColor = System.Windows.Media.Color;
using MediaFontFamily = System.Windows.Media.FontFamily;

namespace iSnip.App.Services;

/// <summary>
/// Magpie Neutral Minimalist Design Tokens — 1:1 parity with macOS iSnip MagpieDesignSystem.
/// </summary>
public sealed class MagpieTheme
{
    public static AppThemeMode Mode { get; set; } = AppThemeMode.FollowSystem;
    public static readonly MediaFontFamily UiFont = new("Segoe UI Variable Text, Microsoft YaHei UI, Segoe UI");
    public static readonly MediaFontFamily MonoFont = new("Cascadia Mono, Consolas, Segoe UI");

    public bool IsDark { get; }

    public MagpieTheme(bool isDark) => IsDark = isDark;

    public static MagpieTheme Current => new(ResolveIsDark());

    public static bool ResolveIsDark() => Mode switch
    {
        AppThemeMode.Light => false,
        AppThemeMode.Dark => true,
        _ => IsSystemDarkMode()
    };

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
    public SolidColorBrush SidebarBg => Brush(IsDark ? "#16161A" : "#F3F3F5");
    public SolidColorBrush CardBg => Brush(IsDark ? "#1C1C20" : "#FFFFFF");
    public SolidColorBrush SubtleSurface => Brush(IsDark ? "#24242A" : "#F4F4F7");
    public SolidColorBrush HoverSurface => Brush(IsDark ? "#2B2B33" : "#ECECF1");
    public SolidColorBrush CardBorder => Brush(IsDark ? "#2B2B31" : "#E6E6EA");
    public SolidColorBrush FocusBorder => Brush(IsDark ? "#5A5A66" : "#9E9EA8");
    public SolidColorBrush RowDivider => Brush(IsDark ? "#26262C" : "#EFEFF2");

    public SolidColorBrush InkPrimary => Brush(IsDark ? "#F4F4F6" : "#18181B");
    public SolidColorBrush InkSecondary => Brush(IsDark ? "#9E9EA8" : "#71717A");
    public SolidColorBrush InkTertiary => Brush(IsDark ? "#6E6E77" : "#A1A1AA");

    public SolidColorBrush NavActivePill => Brush(IsDark ? "#2A2A31" : "#E8E8EE");
    public SolidColorBrush NavHoverPill => Brush(IsDark ? "#222228" : "#EFEFF4");

    public SolidColorBrush SegmentedTrack => Brush(IsDark ? "#232329" : "#EFEFF3");
    public SolidColorBrush SegmentedThumb => Brush(IsDark ? "#36363E" : "#FFFFFF");
    public SolidColorBrush SegmentedThumbBorder => Brush(IsDark ? "#464650" : "#E2E2E7");

    public SolidColorBrush SolidBtnBg => Brush(IsDark ? "#F3F3F6" : "#18181B");
    public SolidColorBrush SolidBtnHoverBg => Brush(IsDark ? "#DFDFE6" : "#2D2D34");
    public SolidColorBrush SolidBtnFg => Brush(IsDark ? "#141418" : "#FFFFFF");

    public SolidColorBrush ToggleOffTrack => Brush(IsDark ? "#33333C" : "#D4D4DC");
    public SolidColorBrush ToggleOnTrack => Brush(IsDark ? "#0A84FF" : "#18181B");
    public SolidColorBrush ToggleThumbOff => Brush("#FFFFFF");
    public SolidColorBrush ToggleThumbOn => Brush("#FFFFFF");

    public SolidColorBrush FloatingBarBg => Brush(IsDark ? "#F21A1A1F" : "#F5FFFFFF");
    public SolidColorBrush FloatingBarBorder => Brush(IsDark ? "#3A3A44" : "#E0E0E6");

    public SolidColorBrush Accent => Brush("#0A84FF");
    public SolidColorBrush Danger => Brush("#E5484D");
    public SolidColorBrush DangerHover => Brush("#DC3B40");
    public SolidColorBrush Success => Brush(IsDark ? "#34D36A" : "#22C55E");
    public SolidColorBrush Warning => Brush(IsDark ? "#F0A33D" : "#C77014");

    public static SolidColorBrush Brush(string hex)
    {
        var c = (MediaColor)System.Windows.Media.ColorConverter.ConvertFromString(hex);
        var b = new SolidColorBrush(c);
        b.Freeze();
        return b;
    }
}
