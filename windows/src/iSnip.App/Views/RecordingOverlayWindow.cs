using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using iSnip.App.Interop;
using iSnip.App.Services;
using iSnip.Core.L10n;
using iSnip.Core.Models;
using iSnip.Core.Recording;
using WpfBrushes = System.Windows.Media.Brushes;
using WpfCursors = System.Windows.Input.Cursors;
using WpfKey = System.Windows.Input.Key;
using WpfOrientation = System.Windows.Controls.Orientation;

namespace iSnip.App.Views;

public sealed class RecordingOverlayWindow : Window
{
    private readonly AppConfig _config;
    private readonly PixelRect _region;
    private readonly nint _targetHwnd;
    private readonly ScreenRecordingService _recorder = new();
    private readonly RegionFrameIndicatorWindow _regionFrame;

    private readonly TextBlock _timerLabel;
    private readonly Border _startStopBtn;
    private readonly TextBlock _startStopLabel;
    private readonly Border _pauseBtn;
    private readonly Border _fmtBtn;
    private readonly Border _fpsBtn;
    private readonly Border _sysAudioBtn;
    private readonly Border _micBtn;
    private readonly Border _countdownBtn;
    private bool _isCountingDown;

    public event Action<string>? TrayStatusChanged;

    public RecordingOverlayWindow(AppConfig config, PixelRect screenRegion, nint targetWindowHandle = 0)
    {
        _config = config;
        _region = screenRegion;
        _targetHwnd = targetWindowHandle;

        var theme = MagpieTheme.Current;
        WindowStyle = WindowStyle.None;
        AllowsTransparency = true;
        Background = WpfBrushes.Transparent;
        Topmost = true;
        ShowInTaskbar = false;
        SizeToContent = SizeToContent.WidthAndHeight;
        ResizeMode = ResizeMode.NoResize;

        _timerLabel = new TextBlock
        {
            Text = $"{screenRegion.Width}×{screenRegion.Height}",
            Foreground = theme.InkPrimary,
            FontFamily = MagpieTheme.MonoFont,
            FontSize = 12,
            FontWeight = FontWeights.SemiBold,
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(6, 0, 10, 0)
        };

        _regionFrame = new RegionFrameIndicatorWindow(screenRegion, isRecording: true);

        _fmtBtn = MakePillToggle(theme, _config.RecordingFormat.ToString().ToUpperInvariant(), true, ToggleFormat);
        _fpsBtn = MakePillToggle(theme, $"{_config.RecordingFps} FPS", true, ToggleFps);
        _sysAudioBtn = MagpieUiKit.CreateIconButton(theme, MagpieIcons.Speaker, Strings.Tr("系统声音", "System Audio"), ToggleSysAudio, isActive: () => _config.RecordSystemAudio, size: 28, iconSize: 14);
        _micBtn = MagpieUiKit.CreateIconButton(theme, MagpieIcons.Mic, Strings.Tr("麦克风", "Microphone"), ToggleMic, isActive: () => _config.RecordMicrophone, size: 28, iconSize: 14);
        _countdownBtn = MakePillToggle(theme, "3s", _config.RecordCountdown3s, ToggleCountdown);
        _pauseBtn = MagpieUiKit.CreateIconButton(theme, MagpieIcons.Pause, Strings.Tr("暂停/继续", "Pause/Resume"), TogglePause, size: 28, iconSize: 14);
        _pauseBtn.Visibility = Visibility.Collapsed;

        _startStopLabel = new TextBlock
        {
            Text = Strings.Tr("开始录制", "Record"),
            Foreground = WpfBrushes.White,
            FontFamily = MagpieTheme.UiFont,
            FontSize = 12,
            FontWeight = FontWeights.SemiBold,
            VerticalAlignment = VerticalAlignment.Center
        };
        var recContent = new StackPanel { Orientation = WpfOrientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        var recDot = new System.Windows.Shapes.Ellipse { Width = 7, Height = 7, Fill = WpfBrushes.White, Margin = new Thickness(0, 0, 6, 0) };
        recContent.Children.Add(recDot);
        recContent.Children.Add(_startStopLabel);

        _startStopBtn = new Border
        {
            Height = 28,
            CornerRadius = new CornerRadius(7.5),
            Padding = new Thickness(11, 0, 12, 0),
            Margin = new Thickness(6, 0, 4, 0),
            Background = theme.Danger,
            Cursor = WpfCursors.Hand,
            Child = recContent
        };
        _startStopBtn.MouseEnter += (_, _) => _startStopBtn.Background = theme.DangerHover;
        _startStopBtn.MouseLeave += (_, _) => _startStopBtn.Background = theme.Danger;
        _startStopBtn.MouseLeftButtonDown += (_, e) => e.Handled = true;
        _startStopBtn.MouseLeftButtonUp += async (_, e) => { e.Handled = true; await StartOrStopAsync(); };

        var closeBtn = MagpieUiKit.CreateIconButton(theme, MagpieIcons.Close, Strings.Tr("关闭", "Close"), () =>
        {
            if (!_recorder.IsRecording) Close();
        }, iconColor: theme.InkSecondary, size: 28, iconSize: 12);

        var bar = new Border
        {
            Background = theme.FloatingBarBg,
            BorderBrush = theme.FloatingBarBorder,
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(12),
            Padding = new Thickness(10, 6, 8, 6),
            Margin = new Thickness(12),
            Effect = new System.Windows.Media.Effects.DropShadowEffect { BlurRadius = 22, ShadowDepth = 6, Opacity = 0.28, Color = Colors.Black },
            Child = new StackPanel
            {
                Orientation = WpfOrientation.Horizontal,
                Children = { _timerLabel, _fmtBtn, _fpsBtn, _sysAudioBtn, _micBtn, _countdownBtn, _pauseBtn, _startStopBtn, closeBtn }
            }
        };

        Content = bar;
        MouseLeftButtonDown += (_, e) => { if (!e.Handled && e.LeftButton == MouseButtonState.Pressed) DragMove(); };

        Loaded += (_, _) =>
        {
            _regionFrame.Show();
            var hwnd = new WindowInteropHelper(this).Handle;
            NativeMethods.SetWindowDisplayAffinity(hwnd, NativeMethods.WDA_EXCLUDEFROMCAPTURE);
            var area = SystemParameters.WorkArea;
            Left = area.Left + (area.Width - ActualWidth) * 0.5;
            Top = area.Top + 16;
        };

        PreviewKeyDown += (_, e) =>
        {
            if (e.Key == WpfKey.Escape && !_recorder.IsRecording) { Close(); e.Handled = true; }
        };

        _recorder.Tick += elapsed =>
        {
            var txt = RecordingVideoSpec.FormatDuration(elapsed);
            Dispatcher.BeginInvoke(() =>
            {
                _timerLabel.Text = txt;
                TrayStatusChanged?.Invoke($"iSnip REC {txt}");
            });
        };

        Closed += (_, _) =>
        {
            try { _regionFrame.Close(); } catch { }
            TrayStatusChanged?.Invoke("iSnip");
            _recorder.Dispose();
        };
    }

    public bool IsRecording => _recorder.IsRecording;

    public async Task StopIfRecordingAsync()
    {
        if (_recorder.IsRecording) await StartOrStopAsync();
    }

    private static Border MakePillToggle(MagpieTheme theme, string text, bool active, Action onClick)
    {
        var tb = new TextBlock
        {
            Text = text,
            FontFamily = MagpieTheme.MonoFont,
            FontSize = 11.5,
            FontWeight = FontWeights.Medium,
            Foreground = active ? theme.InkPrimary : theme.InkSecondary,
            VerticalAlignment = VerticalAlignment.Center
        };
        var b = new Border
        {
            Height = 26,
            CornerRadius = new CornerRadius(6.5),
            Padding = new Thickness(8, 0, 8, 0),
            Margin = new Thickness(2, 0, 2, 0),
            Background = active ? theme.NavActivePill : WpfBrushes.Transparent,
            Cursor = WpfCursors.Hand,
            Child = tb
        };
        b.MouseLeftButtonDown += (_, e) => e.Handled = true;
        b.MouseLeftButtonUp += (_, e) => { e.Handled = true; onClick(); };
        return b;
    }

    private static void SetPillState(Border pill, bool active, string? newText = null)
    {
        var theme = MagpieTheme.Current;
        pill.Background = active ? theme.NavActivePill : WpfBrushes.Transparent;
        if (pill.Child is TextBlock tb)
        {
            tb.Foreground = active ? theme.InkPrimary : theme.InkSecondary;
            if (newText != null) tb.Text = newText;
        }
    }

    private void ToggleFormat()
    {
        if (_recorder.IsRecording) return;
        _config.RecordingFormat = _config.RecordingFormat == RecordingFormat.Mp4 ? RecordingFormat.Gif : RecordingFormat.Mp4;
        SetPillState(_fmtBtn, true, _config.RecordingFormat.ToString().ToUpperInvariant());
        _config.Save();
    }

    private void ToggleFps()
    {
        if (_recorder.IsRecording) return;
        _config.RecordingFps = _config.RecordingFps == 30 ? 60 : 30;
        SetPillState(_fpsBtn, true, $"{_config.RecordingFps} FPS");
        _config.Save();
    }

    private void ToggleSysAudio()
    {
        if (_recorder.IsRecording) return;
        _config.RecordSystemAudio = !_config.RecordSystemAudio;
        MagpieUiKit.RefreshIconButtonState(_sysAudioBtn);
        _config.Save();
    }

    private void ToggleMic()
    {
        if (_recorder.IsRecording) return;
        _config.RecordMicrophone = !_config.RecordMicrophone;
        MagpieUiKit.RefreshIconButtonState(_micBtn);
        _config.Save();
    }

    private void ToggleCountdown()
    {
        if (_recorder.IsRecording) return;
        _config.RecordCountdown3s = !_config.RecordCountdown3s;
        SetPillState(_countdownBtn, _config.RecordCountdown3s);
        _config.Save();
    }

    private void TogglePause()
    {
        _recorder.TogglePause();
        var theme = MagpieTheme.Current;
        _pauseBtn.Child = MagpieIcons.CreateIcon(_recorder.IsPaused ? MagpieIcons.Play : MagpieIcons.Pause, theme.InkPrimary, 14, 1.7);
    }

    private async Task StartOrStopAsync()
    {
        if (_isCountingDown) return;

        if (!_recorder.IsRecording)
        {
            if (_config.RecordCountdown3s)
            {
                _isCountingDown = true;
                for (var c = 3; c >= 1; c--)
                {
                    _timerLabel.Text = Strings.Tr($"准备 {c}…", $"In {c}...");
                    await Task.Delay(950);
                }
                _isCountingDown = false;
            }

            var ext = _config.RecordingFormat == RecordingFormat.Gif ? "gif" : "mp4";
            var outPath = ClipboardAndFileService.GenerateUniqueFilePath(_config.ResolveSaveDirectory(), "iSnip_Rec", ext);

            var opts = new RecordingStartOptions(
                _region, _targetHwnd, _config.RecordingFormat, _config.RecordingQuality, _config.RecordingFps,
                _config.RecordSystemAudio, _config.RecordMicrophone, _config.RecordShowCursor, _config.RecordMouseClickRipple, outPath);

            _recorder.Start(opts);
            _startStopLabel.Text = Strings.Tr("停止保存", "Stop");
            _pauseBtn.Visibility = Visibility.Visible;
            _fmtBtn.IsEnabled = _fpsBtn.IsEnabled = _sysAudioBtn.IsEnabled = _micBtn.IsEnabled = _countdownBtn.IsEnabled = false;
        }
        else
        {
            _startStopBtn.IsEnabled = false;
            _timerLabel.Text = Strings.Tr("封装中…", "Saving...");
            var saved = await _recorder.StopAsync();
            if (!string.IsNullOrEmpty(saved))
            {
                ClipboardAndFileService.CopyFileDropToClipboard(saved);
                var len = new FileInfo(saved).Length;
                ToastNotificationWindow.Show(Strings.Tr(
                    $"录屏已保存并复制文件：{Path.GetFileName(saved)} ({iSnip.Core.Imaging.PngSmartCompressor.FormatByteCount(len)})",
                    $"Recording saved & copied: {Path.GetFileName(saved)} ({iSnip.Core.Imaging.PngSmartCompressor.FormatByteCount(len)})"), 3400);
            }
            Close();
        }
    }
}
