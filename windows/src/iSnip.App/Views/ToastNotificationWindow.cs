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
    private static Func<bool> _isEnabledProvider = static () => true;

    public static void Configure(Func<bool> isEnabledProvider)
    {
        _isEnabledProvider = isEnabledProvider ?? (static () => true);
    }

    public static void DismissActive()
    {
        System.Windows.Application.Current?.Dispatcher.BeginInvoke(() =>
        {
            var cur = _current;
            _current = null;
            try { cur?.Close(); } catch { }
        });
    }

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

        var row = new StackPanel
        {
            Orientation = System.Windows.Controls.Orientation.Horizontal,
            VerticalAlignment = VerticalAlignment.Center
        };
        var mark = MagpieIcons.CreateBrandMark(theme.InkPrimary, 14);
        if (mark is FrameworkElement mfe) mfe.Margin = new Thickness(0, 0, 9, 0);
        row.Children.Add(mark);
        row.Children.Add(new TextBlock
        {
            Text = message,
            Foreground = theme.InkPrimary,
            FontFamily = MagpieTheme.UiFont,
            FontSize = 12.5,
            FontWeight = FontWeights.Medium,
            VerticalAlignment = VerticalAlignment.Center
        });

        Content = new Border
        {
            Background = theme.FloatingBarBg,
            BorderBrush = theme.FloatingBarBorder,
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(14, 9, 16, 9),
            Margin = new Thickness(12),
            Effect = new System.Windows.Media.Effects.DropShadowEffect
            {
                BlurRadius = 20,
                ShadowDepth = 5,
                Opacity = 0.24,
                Color = Colors.Black
            },
            Child = row
        };

        Loaded += (_, _) =>
        {
            var hwnd = new WindowInteropHelper(this).Handle;
            NativeMethods.SetClickThrough(hwnd, true);
            NativeMethods.SetWindowDisplayAffinity(hwnd, NativeMethods.WDA_EXCLUDEFROMCAPTURE);
            var area = SystemParameters.WorkArea;
            Left = area.Right - ActualWidth - 10;
            Top = area.Bottom - ActualHeight - 10;
        };
    }

    public static void Show(string message, int durationMs = 2400, bool forceShow = false)
    {
        if (!forceShow && !_isEnabledProvider())
        {
            DismissActive();
            return;
        }

        System.Windows.Application.Current?.Dispatcher.BeginInvoke(() =>
        {
            if (!forceShow && !_isEnabledProvider())
            {
                try { _current?.Close(); } catch { }
                _current = null;
                return;
            }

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
