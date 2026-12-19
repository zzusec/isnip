using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using iSnip.App.Interop;
using iSnip.App.Services;
using iSnip.Core.Imaging;
using iSnip.Core.L10n;
using iSnip.Core.Models;
using MediaColor = System.Windows.Media.Color;
using WpfBrushes = System.Windows.Media.Brushes;
using WpfKey = System.Windows.Input.Key;

namespace iSnip.App.Views;

public sealed class PinWindow : Window
{
    private static readonly List<PinWindow> ActivePins = [];

    private readonly AppConfig _config;
    private PixelBufferRgba _pixels;
    private readonly System.Windows.Controls.Image _imageControl;
    private readonly Border _frameBorder;
    private double _zoom = 1.0;
    private bool _showHighContrastBorder = true;
    private bool _clickThrough;

    public event Action<PixelBufferRgba>? OcrRequested;
    public event Action<PixelBufferRgba, Action<PixelBufferRgba>>? ReAnnotateRequested;

    public PinWindow(AppConfig config, PixelBufferRgba pixels)
    {
        _config = config;
        _pixels = pixels;

        WindowStyle = WindowStyle.None;
        AllowsTransparency = true;
        Background = WpfBrushes.Transparent;
        Topmost = true;
        ShowInTaskbar = false;
        ResizeMode = ResizeMode.NoResize;

        _imageControl = new System.Windows.Controls.Image
        {
            Source = ScreenCaptureService.ToBitmapSource(pixels),
            Stretch = Stretch.Fill
        };

        _frameBorder = new Border
        {
            BorderBrush = new SolidColorBrush(MediaColor.FromRgb(10, 132, 255)),
            BorderThickness = new Thickness(1.5),
            CornerRadius = new CornerRadius(4),
            Effect = new System.Windows.Media.Effects.DropShadowEffect { BlurRadius = 18, ShadowDepth = 4, Opacity = 0.35, Color = Colors.Black },
            Child = _imageControl
        };

        Content = _frameBorder;
        Width = Math.Clamp(pixels.Width, 80, 1100);
        Height = Width * pixels.Height / Math.Max(1.0, pixels.Width);
        WindowStartupLocation = WindowStartupLocation.CenterScreen;

        ContextMenu = BuildContextMenu();

        MouseLeftButtonDown += (_, e) =>
        {
            if (e.ButtonState == MouseButtonState.Pressed) DragMove();
        };

        MouseWheel += (_, e) =>
        {
            if (Keyboard.Modifiers.HasFlag(ModifierKeys.Control))
            {
                Opacity = Math.Clamp(Opacity + (e.Delta > 0 ? 0.08 : -0.08), 0.2, 1.0);
            }
            else
            {
                var factor = e.Delta > 0 ? 1.1 : 0.91;
                var newZoom = Math.Clamp(_zoom * factor, 0.2, 5.0);
                var ratio = newZoom / _zoom;
                _zoom = newZoom;
                var cx = Left + Width * 0.5;
                var cy = Top + Height * 0.5;
                Width = Math.Max(60, Width * ratio);
                Height = Math.Max(40, Height * ratio);
                Left = cx - Width * 0.5;
                Top = cy - Height * 0.5;
            }
        };

        PreviewKeyDown += (_, e) =>
        {
            if (e.Key == WpfKey.Escape) { Close(); e.Handled = true; }
            else if (e.Key == WpfKey.T) { OcrRequested?.Invoke(_pixels); e.Handled = true; }
            else if (e.Key == WpfKey.Space)
            {
                ReAnnotateRequested?.Invoke(_pixels, updated =>
                {
                    _pixels = updated;
                    _imageControl.Source = ScreenCaptureService.ToBitmapSource(updated);
                });
                e.Handled = true;
            }
            else if (Keyboard.Modifiers.HasFlag(ModifierKeys.Control) && e.Key == WpfKey.C)
            {
                ClipboardAndFileService.CopyImageWithSmartCompression(_pixels, _config, m => ToastNotificationWindow.Show(m));
                e.Handled = true;
            }
            else if (Keyboard.Modifiers.HasFlag(ModifierKeys.Control) && e.Key == WpfKey.S)
            {
                ClipboardAndFileService.SaveImageSilently(_pixels, _config, "iSnip_Pin", m => ToastNotificationWindow.Show(m));
                e.Handled = true;
            }
        };

        ActivePins.Add(this);
        Closed += (_, _) => ActivePins.Remove(this);
    }

    private ContextMenu BuildContextMenu()
    {
        var theme = MagpieTheme.Current;
        var menu = new ContextMenu
        {
            Background = theme.CardBg,
            Foreground = theme.InkPrimary,
            BorderBrush = theme.CardBorder,
            BorderThickness = new Thickness(1)
        };
        MenuItem Item(string title, Action onClick)
        {
            var mi = new MenuItem { Header = title, Foreground = theme.InkPrimary };
            mi.Click += (_, _) => onClick();
            return mi;
        }

        menu.Items.Add(Item(Strings.Tr("复制图片 (Ctrl+C)", "Copy Image (Ctrl+C)"),
            () => ClipboardAndFileService.CopyImageWithSmartCompression(_pixels, _config, m => ToastNotificationWindow.Show(m))));
        menu.Items.Add(Item(Strings.Tr("保存图片 (Ctrl+S)", "Save Image (Ctrl+S)"),
            () => ClipboardAndFileService.SaveImageSilently(_pixels, _config, "iSnip_Pin", m => ToastNotificationWindow.Show(m))));
        menu.Items.Add(Item(Strings.Tr("识别文字 OCR (T)", "Recognize Text OCR (T)"),
            () => OcrRequested?.Invoke(_pixels)));
        menu.Items.Add(new Separator());
        menu.Items.Add(Item(Strings.Tr("切换细边框", "Toggle Border"), ToggleBorder));
        menu.Items.Add(Item(Strings.Tr("开启鼠标穿透（Ctrl+F3 恢复）", "Enable Click-Through"), () => SetClickThroughState(true)));
        menu.Items.Add(new Separator());
        menu.Items.Add(Item(Strings.Tr("关闭贴图 (Esc)", "Close Pin (Esc)"), Close));
        return menu;
    }

    public void ToggleBorder()
    {
        _showHighContrastBorder = !_showHighContrastBorder;
        _frameBorder.BorderThickness = _showHighContrastBorder ? new Thickness(1.5) : new Thickness(0);
    }

    public void SetClickThroughState(bool enabled)
    {
        _clickThrough = enabled;
        var hwnd = new WindowInteropHelper(this).Handle;
        NativeMethods.SetClickThrough(hwnd, enabled);
    }

    public static void ToggleAllBordersOrRestoreClickThrough()
    {
        var anyClickThrough = ActivePins.Any(p => p._clickThrough);
        foreach (var pin in ActivePins.ToList())
        {
            if (anyClickThrough) pin.SetClickThroughState(false);
            else pin.ToggleBorder();
        }
    }
}
