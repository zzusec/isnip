using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Threading;
using iSnip.App.Interop;
using iSnip.App.Services;
using iSnip.Core.Imaging;
using iSnip.Core.L10n;
using iSnip.Core.Models;
using MediaColor = System.Windows.Media.Color;
using WpfBrushes = System.Windows.Media.Brushes;
using WpfKey = System.Windows.Input.Key;

namespace iSnip.App.Views;

/// <summary>
/// Auto-scrolling long screenshot overlay with real-time stitching preview, 3 speed presets,
/// Space pause/resume, Ctrl+Z segment undo, and automatic bottom detection.
/// </summary>
public sealed class LongshotOverlayWindow : Window
{
    private readonly AppConfig _config;
    private readonly PixelRect _region;
    private readonly LongshotStitcher _stitcher = new();
    private readonly DispatcherTimer _timer;
    private readonly TextBlock _statusText;
    private readonly System.Windows.Controls.Image _previewImage;
    private readonly System.Windows.Controls.Button _pauseBtn;
    private readonly System.Windows.Controls.Button _speedBtn;
    private bool _isPaused;
    private LongshotSpeed _speed;

    public event Action<PixelBufferRgba>? Completed;

    public LongshotOverlayWindow(AppConfig config, PixelRect screenRegion)
    {
        _config = config;
        _region = screenRegion;
        _speed = config.LongshotSpeed;

        var theme = MagpieTheme.Current;
        WindowStyle = WindowStyle.None;
        AllowsTransparency = true;
        Background = WpfBrushes.Transparent;
        Topmost = true;
        ShowInTaskbar = false;
        ResizeMode = ResizeMode.NoResize;

        _statusText = new TextBlock
        {
            Text = Strings.Tr("正在自动滚动拼接…", "Auto-scrolling & stitching..."),
            Foreground = theme.InkPrimary,
            FontSize = 12,
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(6, 0, 10, 0)
        };

        _pauseBtn = MakeBarButton(Strings.Tr("暂停 (Space)", "Pause (Space)"), TogglePause);
        _speedBtn = MakeBarButton(SpeedLabel(_speed), CycleSpeed);
        var undoBtn = MakeBarButton(Strings.Tr("回退 (Ctrl+Z)", "Undo"), () =>
        {
            if (_stitcher.UndoLastSegment()) RefreshPreview();
        });
        var doneBtn = MakeBarButton(Strings.Tr("完成", "Done"), FinishAndEmit, accent: true);
        var cancelBtn = MakeBarButton(Strings.Tr("取消", "Cancel"), Close);

        var controlBar = new Border
        {
            Background = theme.CardBg,
            BorderBrush = theme.CardBorder,
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(8, 5, 8, 5),
            Child = new StackPanel
            {
                Orientation = System.Windows.Controls.Orientation.Horizontal,
                Children = { _statusText, _pauseBtn, _speedBtn, undoBtn, doneBtn, cancelBtn }
            }
        };

        _previewImage = new System.Windows.Controls.Image
        {
            Stretch = Stretch.Uniform,
            MaxWidth = 140,
            MaxHeight = 360
        };

        var previewCard = new Border
        {
            Background = theme.CardBg,
            BorderBrush = theme.CardBorder,
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(8),
            Padding = new Thickness(4),
            Margin = new Thickness(0, 0, 0, 8),
            HorizontalAlignment = System.Windows.HorizontalAlignment.Right,
            Child = _previewImage
        };

        var root = new StackPanel { Margin = new Thickness(6) };
        root.Children.Add(previewCard);
        root.Children.Add(controlBar);
        Content = root;
        SizeToContent = SizeToContent.WidthAndHeight;

        _timer = new DispatcherTimer { Interval = IntervalForSpeed(_speed) };
        _timer.Tick += (_, _) => StepScrollAndStitch();

        Loaded += (_, _) =>
        {
            var hwnd = new WindowInteropHelper(this).Handle;
            // Exclude our own overlay & preview from screen capture!
            NativeMethods.SetWindowDisplayAffinity(hwnd, NativeMethods.WDA_EXCLUDEFROMCAPTURE);

            var area = SystemParameters.WorkArea;
            Left = area.Right - Math.Max(460, ActualWidth) - 20;
            Top = area.Bottom - Math.Max(420, ActualHeight) - 20;

            CaptureFirstFrame();
            _timer.Start();
        };

        PreviewKeyDown += (_, e) =>
        {
            if (e.Key == WpfKey.Escape) { Close(); e.Handled = true; }
            else if (e.Key == WpfKey.Space) { TogglePause(); e.Handled = true; }
            else if (e.Key == WpfKey.Enter) { FinishAndEmit(); e.Handled = true; }
            else if (Keyboard.Modifiers.HasFlag(ModifierKeys.Control) && e.Key == WpfKey.Z)
            {
                if (_stitcher.UndoLastSegment()) RefreshPreview();
                e.Handled = true;
            }
        };

        Closed += (_, _) => _timer.Stop();
    }

    private static System.Windows.Controls.Button MakeBarButton(string text, Action onClick, bool accent = false)
    {
        var theme = MagpieTheme.Current;
        var b = new System.Windows.Controls.Button
        {
            Content = text,
            Height = 26,
            Padding = new Thickness(8, 0, 8, 0),
            Margin = new Thickness(3, 0, 3, 0),
            Background = accent ? theme.Accent : theme.SubtleSurface,
            Foreground = accent ? WpfBrushes.White : theme.InkPrimary,
            BorderThickness = new Thickness(0),
            FontSize = 11.5,
            Cursor = System.Windows.Input.Cursors.Hand
        };
        b.Click += (_, _) => onClick();
        return b;
    }

    private static TimeSpan IntervalForSpeed(LongshotSpeed s) => s switch
    {
        LongshotSpeed.Slow => TimeSpan.FromMilliseconds(460),
        LongshotSpeed.Fast => TimeSpan.FromMilliseconds(220),
        _ => TimeSpan.FromMilliseconds(330)
    };

    private static string SpeedLabel(LongshotSpeed s) => s switch
    {
        LongshotSpeed.Slow => Strings.Tr("速度: 慢", "Speed: Slow"),
        LongshotSpeed.Fast => Strings.Tr("速度: 快", "Speed: Fast"),
        _ => Strings.Tr("速度: 标准", "Speed: Normal")
    };

    private void TogglePause()
    {
        _isPaused = !_isPaused;
        _pauseBtn.Content = _isPaused
            ? Strings.Tr("继续 (Space)", "Resume (Space)")
            : Strings.Tr("暂停 (Space)", "Pause (Space)");
    }

    private void CycleSpeed()
    {
        _speed = _speed switch
        {
            LongshotSpeed.Slow => LongshotSpeed.Normal,
            LongshotSpeed.Normal => LongshotSpeed.Fast,
            _ => LongshotSpeed.Slow
        };
        _speedBtn.Content = SpeedLabel(_speed);
        _timer.Interval = IntervalForSpeed(_speed);
        _config.LongshotSpeed = _speed;
        _config.Save();
    }

    private void CaptureFirstFrame()
    {
        var first = ScreenCaptureService.CaptureRegionPixels(_region.X, _region.Y, _region.Width, _region.Height);
        _stitcher.AppendFrame(first);
        RefreshPreview();
    }

    private void StepScrollAndStitch()
    {
        if (_isPaused) return;

        // Place cursor at center of region and send smooth downward wheel notch
        var cx = _region.X + _region.Width / 2;
        var cy = _region.Y + _region.Height / 2;
        NativeMethods.SetCursorPos(cx, cy);
        var wheelDelta = _speed switch
        {
            LongshotSpeed.Slow => -240,
            LongshotSpeed.Fast => -480,
            _ => -360
        };
        NativeMethods.SendMouseWheel(wheelDelta);

        // Let target window repaint before grabbing frame
        Thread.Sleep(110);
        var frame = ScreenCaptureService.CaptureRegionPixels(_region.X, _region.Y, _region.Width, _region.Height);
        _stitcher.AppendFrame(frame);
        RefreshPreview();

        if (_config.LongshotAutoStopOnBottom && _stitcher.ReachedBottom)
        {
            _timer.Stop();
            ToastNotificationWindow.Show(Strings.Tr("已自动检测触底并完成拼接", "Auto-stopped at page bottom"));
            FinishAndEmit();
        }
    }

    private void RefreshPreview()
    {
        _statusText.Text = Strings.Tr(
            $"已拼接 {_stitcher.Width}×{_stitcher.TotalHeight}px ({_stitcher.SegmentCount}段)",
            $"Stitched {_stitcher.Width}×{_stitcher.TotalHeight}px ({_stitcher.SegmentCount} segs)");
        var img = _stitcher.BuildResult();
        if (img != null)
            _previewImage.Source = ScreenCaptureService.ToBitmapSource(img);
    }

    private void FinishAndEmit()
    {
        _timer.Stop();
        var result = _stitcher.BuildResult();
        Close();
        if (result != null)
            Completed?.Invoke(result);
    }
}
