using System.Windows;
using System.Windows.Controls;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Threading;
using iSnip.App.Interop;
using iSnip.App.Services;

namespace iSnip.App.Views;

public sealed class ToastNotificationWindow : Window
{
    private static ToastNotificationWindow? _current;

    private ToastNotificationWindow(string message)
    {
        var theme = MagpieTheme.Current;
        WindowStyle = WindowStyle.None;
        AllowsTransparency = true;
        Background = System.Windows.Media.Brushes.Transparent;
        Topmost = true;
        ShowInTaskbar = false;
        ShowActivated = false;
        SizeToContent = SizeToContent.WidthAndHeight;
        ResizeMode = ResizeMode.NoResize;

        Content = new Border
        {
            Background = theme.CardBg,
            BorderBrush = theme.CardBorder,
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(16, 10, 16, 10),
            Effect = new System.Windows.Media.Effects.DropShadowEffect
            {
                BlurRadius = 18,
                ShadowDepth = 4,
                Opacity = 0.22,
                Color = Colors.Black
            },
            Child = new TextBlock
            {
                Text = message,
                Foreground = theme.InkPrimary,
                FontFamily = new System.Windows.Media.FontFamily("Microsoft YaHei UI, Segoe UI"),
                FontSize = 13,
                FontWeight = FontWeights.Medium
            }
        };

        Loaded += (_, _) =>
        {
            var hwnd = new WindowInteropHelper(this).Handle;
            NativeMethods.SetClickThrough(hwnd, true);
            NativeMethods.SetWindowDisplayAffinity(hwnd, NativeMethods.WDA_EXCLUDEFROMCAPTURE);
            var area = SystemParameters.WorkArea;
            Left = area.Right - ActualWidth - 20;
            Top = area.Bottom - ActualHeight - 20;
        };
    }

    public static void Show(string message, int durationMs = 2400)
    {
        System.Windows.Application.Current?.Dispatcher.BeginInvoke(() =>
        {
            try { _current?.Close(); } catch { }
            var win = new ToastNotificationWindow(message);
            _current = win;
            win.Show();
            var timer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(durationMs) };
            timer.Tick += (_, _) =>
            {
                timer.Stop();
                if (_current == win) _current = null;
                try { win.Close(); } catch { }
            };
            timer.Start();
        });
    }
}
