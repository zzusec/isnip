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
using WpfBrushes = System.Windows.Media.Brushes;
using WpfKey = System.Windows.Input.Key;
using WpfOrientation = System.Windows.Controls.Orientation;

namespace iSnip.App.Views;

public sealed class LongshotOverlayWindow : Window
{
    private readonly AppConfig _config;
    private readonly PixelRect _region;
    private readonly RegionFrameIndicatorWindow _regionFrame;
    private readonly LongshotStitcher _stitcher = new();
    private readonly DispatcherTimer _timer;
    private readonly TextBlock _statusText;
    private readonly System.Windows.Controls.Image _previewImage;
    private readonly Border _pauseBtn;
    private readonly Border _speedBtn;
    private bool _isPaused;
    private LongshotSpeed _speed;

    public event Action<PixelBufferRgba>? Completed;

    public LongshotOverlayWindow(AppConfig config, PixelRect screenRegion)
    {
        _config = config;
        _region = screenRegion;
        _regionFrame = new RegionFrameIndicatorWindow(screenRegion, isRecording: false);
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
            Text = Strings.Tr("自动滚动拼接中…", "Auto-scrolling..."),
            Foreground = theme.InkPrimary,
            FontFamily = MagpieTheme.MonoFont,
            FontSize = 11.5,
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(6, 0, 10, 0)
        };

        _pauseBtn = MagpieUiKit.CreateIconButton(theme, MagpieIcons.Pause, Strings.Tr("暂停/继续 (Space)", "Pause/Resume (Space)"), TogglePause, size: 28, iconSize: 14);
        _speedBtn = MagpieUiKit.CreateOutlineButton(theme, SpeedLabel(_speed), CycleSpeed, height: 28);
        _speedBtn.Margin = new Thickness(4, 0, 4, 0);
        var undoBtn = MagpieUiKit.CreateIconButton(theme, MagpieIcons.Undo, Strings.Tr("回退一段 (Ctrl+Z)", "Undo Segment (Ctrl+Z)"), () =>
        {
            if (_stitcher.UndoLastSegment()) RefreshPreview();
        }, size: 28, iconSize: 14);
        var doneBtn = MagpieUiKit.CreateSolidButton(theme, Strings.Tr("完成", "Done"), FinishAndEmit, iconPath: MagpieIcons.Check, height: 28);
        doneBtn.Margin = new Thickness(6, 0, 4, 0);
        var cancelBtn = MagpieUiKit.CreateIconButton(theme, MagpieIcons.Close, Strings.Tr("取消 (Esc)", "Cancel (Esc)"), Close, iconColor: theme.InkSecondary, size: 28, iconSize: 12);

        var controlBar = new Border
        {
            Background = theme.FloatingBarBg,
            BorderBrush = theme.FloatingBarBorder,
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(11),
            Padding = new Thickness(8, 5, 8, 5),
            Effect = new System.Windows.Media.Effects.DropShadowEffect { BlurRadius = 20, ShadowDepth = 5, Opacity = 0.26, Color = Colors.Black },
            Child = new StackPanel
            {
                Orientation = WpfOrientation.Horizontal,
                Children = { _statusText, _pauseBtn, _speedBtn, undoBtn, doneBtn, cancelBtn }
            }
        };

        _previewImage = new System.Windows.Controls.Image
        {
            Stretch = Stretch.Uniform,
            MaxWidth = 148,
            MaxHeight = 360
        };

        var previewCard = new Border
        {
            Background = theme.FloatingBarBg,
            BorderBrush = theme.FloatingBarBorder,
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(5),
            Margin = new Thickness(0, 0, 0, 8),
            HorizontalAlignment = System.Windows.HorizontalAlignment.Right,
            Effect = new System.Windows.Media.Effects.DropShadowEffect { BlurRadius = 18, ShadowDepth = 4, Opacity = 0.24, Color = Colors.Black },
            Child = _previewImage
        };

        var root = new StackPanel { Margin = new Thickness(10) };
        root.Children.Add(previewCard);
        root.Children.Add(controlBar);
        Content = root;
        SizeToContent = SizeToContent.WidthAndHeight;

        _timer = new DispatcherTimer { Interval = IntervalForSpeed(_speed) };
        _timer.Tick += (_, _) => StepScrollAndStitch();

        Loaded += (_, _) =>
        {
            _regionFrame.Show();
            var hwnd = new WindowInteropHelper(this).Handle;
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

        Closed += (_, _) =>
        {
            try { _regionFrame.Close(); } catch { }
            _timer.Stop();
        };
    }

    private static TimeSpan IntervalForSpeed(LongshotSpeed s) => s switch
    {
        LongshotSpeed.Slow => TimeSpan.FromMilliseconds(460),
        LongshotSpeed.Fast => TimeSpan.FromMilliseconds(220),
        _ => TimeSpan.FromMilliseconds(330)
    };

    private static string SpeedLabel(LongshotSpeed s) => s switch
    {
        LongshotSpeed.Slow => Strings.Tr("慢速", "Slow"),
        LongshotSpeed.Fast => Strings.Tr("快速", "Fast"),
        _ => Strings.Tr("标准", "Normal")
    };

    private void TogglePause()
    {
        _isPaused = !_isPaused;
        var theme = MagpieTheme.Current;
        _pauseBtn.Child = MagpieIcons.CreateIcon(_isPaused ? MagpieIcons.Play : MagpieIcons.Pause, theme.InkPrimary, 14, 1.7);
    }

    private void CycleSpeed()
    {
        _speed = _speed switch
        {
            LongshotSpeed.Slow => LongshotSpeed.Normal,
            LongshotSpeed.Normal => LongshotSpeed.Fast,
            _ => LongshotSpeed.Slow
        };
        if (_speedBtn.Child is StackPanel sp && sp.Children.OfType<TextBlock>().FirstOrDefault() is TextBlock tb)
            tb.Text = SpeedLabel(_speed);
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
        _statusText.Text = $"{_stitcher.Width}×{_stitcher.TotalHeight}px · {_stitcher.SegmentCount}";
        var img = _stitcher.BuildResult();
        if (img != null) _previewImage.Source = ScreenCaptureService.ToBitmapSource(img);
    }

    private void FinishAndEmit()
    {
        _timer.Stop();
        var result = _stitcher.BuildResult();
        Close();
        if (result != null) Completed?.Invoke(result);
    }
}
