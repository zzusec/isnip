using System.Windows;
using System.Windows.Controls;
using System.Windows.Interop;
using System.Windows.Media;
using iSnip.App.Interop;
using iSnip.Core.Models;
using MediaColor = System.Windows.Media.Color;
using WpfBrushes = System.Windows.Media.Brushes;

namespace iSnip.App.Views;

/// <summary>
/// Click-through, capture-excluded visual border indicator showing the exact screen region
/// being recorded or auto-scrolled during Longshot.
/// </summary>
public sealed class RegionFrameIndicatorWindow : Window
{
    private readonly PixelRect _region;

    public RegionFrameIndicatorWindow(PixelRect screenRegion, bool isRecording)
    {
        _region = screenRegion;
        WindowStyle = WindowStyle.None;
        AllowsTransparency = true;
        Background = WpfBrushes.Transparent;
        Topmost = true;
        ShowInTaskbar = false;
        ShowActivated = false;
        ResizeMode = ResizeMode.NoResize;
        IsHitTestVisible = false;

        var strokeColor = isRecording ? MediaColor.FromRgb(229, 72, 77) : MediaColor.FromRgb(10, 132, 255);
        Content = new Border
        {
            BorderBrush = new SolidColorBrush(strokeColor),
            BorderThickness = new Thickness(2),
            CornerRadius = new CornerRadius(2),
            Background = WpfBrushes.Transparent
        };

        Loaded += (_, _) =>
        {
            var hwnd = new WindowInteropHelper(this).Handle;
            NativeMethods.SetClickThrough(hwnd, true);
            NativeMethods.SetWindowDisplayAffinity(hwnd, NativeMethods.WDA_EXCLUDEFROMCAPTURE);

            var pad = 2;
            NativeMethods.SetWindowPos(
                hwnd,
                NativeMethods.HWND_TOPMOST,
                _region.X - pad,
                _region.Y - pad,
                _region.Width + pad * 2,
                _region.Height + pad * 2,
                NativeMethods.SWP_NOACTIVATE | NativeMethods.SWP_SHOWWINDOW);
        };
    }
}
