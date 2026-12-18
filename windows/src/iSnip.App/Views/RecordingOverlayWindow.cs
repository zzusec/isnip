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
using WpfKey = System.Windows.Input.Key;

namespace iSnip.App.Views;

public sealed class RecordingOverlayWindow : Window
{
    private readonly AppConfig _config;
    private readonly PixelRect _region;
    private readonly nint _targetHwnd;
    private readonly ScreenRecordingService _recorder = new();

    private readonly TextBlock _timerLabel;
    private readonly System.Windows.Controls.Button _startStopBtn;
    private readonly System.Windows.Controls.Button _pauseBtn;
    private readonly System.Windows.Controls.Button _fmtBtn;
    private readonly System.Windows.Controls.Button _fpsBtn;
    private readonly System.Windows.Controls.Button _sysAudioBtn;
    private readonly System.Windows.Controls.Button _micBtn;
    private readonly System.Windows.Controls.Button _countdownBtn;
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
            FontFamily = new System.Windows.Media.FontFamily("Consolas, Segoe UI"),
            FontSize = 12.5,
            FontWeight = FontWeights.SemiBold,
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(6, 0, 8, 0)
        };

        _fmtBtn = MakeToggle(_config.RecordingFormat.ToString().ToUpperInvariant(), true, ToggleFormat);
        _fpsBtn = MakeToggle($"{_config.RecordingFps} FPS", true, ToggleFps);
        _sysAudioBtn = MakeToggle(Strings.Tr("系统音", "SysAudio"), _config.RecordSystemAudio, ToggleSysAudio);
        _micBtn = MakeToggle(Strings.Tr("麦克风", "Mic"), _config.RecordMicrophone, ToggleMic);
        _countdownBtn = MakeToggle("3s", _config.RecordCountdown3s, ToggleCountdown);

        _pauseBtn = MakeToggle(Strings.Tr("暂停", "Pause"), false, TogglePause);
        _pauseBtn.Visibility = Visibility.Collapsed;

        _startStopBtn = new System.Windows.Controls.Button
        {
            Content = "● " + Strings.Tr("开始录制", "Record"),
            Height = 28,
            Padding = new Thickness(12, 0, 12, 0),
            Margin = new Thickness(4, 0, 4, 0),
            Background = theme.Danger,
            Foreground = WpfBrushes.White,
            BorderThickness = new Thickness(0),
            FontSize = 12,
            FontWeight = FontWeights.SemiBold,
            Cursor = System.Windows.Input.Cursors.Hand
        };
        _startStopBtn.Click += async (_, _) => await StartOrStopAsync();

        var closeBtn = MakeToggle("✕", false, () =>
        {
            if (!_recorder.IsRecording) Close();
        });

        var bar = new Border
        {
            Background = theme.CardBg,
            BorderBrush = theme.CardBorder,
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(12),
            Padding = new Thickness(10, 6, 10, 6),
            Effect = new System.Windows.Media.Effects.DropShadowEffect { BlurRadius = 18, ShadowDepth = 4, Opacity = 0.28, Color = Colors.Black },
            Child = new StackPanel
            {
                Orientation = System.Windows.Controls.Orientation.Horizontal,
                Children = { _timerLabel, _fmtBtn, _fpsBtn, _sysAudioBtn, _micBtn, _countdownBtn, _pauseBtn, _startStopBtn, closeBtn }
            }
        };

        Content = bar;
        MouseLeftButtonDown += (_, e) =>
        {
            if (e.ButtonState == MouseButtonState.Pressed) DragMove();
        };

        Loaded += (_, _) =>
        {
            var hwnd = new WindowInteropHelper(this).Handle;
            NativeMethods.SetWindowDisplayAffinity(hwnd, NativeMethods.WDA_EXCLUDEFROMCAPTURE);
            var area = SystemParameters.WorkArea;
            Left = area.Left + (area.Width - ActualWidth) * 0.5;
            Top = area.Top + 20;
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
                _timerLabel.Text = "● " + txt;
                TrayStatusChanged?.Invoke($"iSnip REC {txt}");
            });
        };

        Closed += (_, _) =>
        {
            TrayStatusChanged?.Invoke("iSnip");
            _recorder.Dispose();
        };
    }

    public bool IsRecording => _recorder.IsRecording;

    public async Task StopIfRecordingAsync()
    {
        if (_recorder.IsRecording)
            await StartOrStopAsync();
    }

    private System.Windows.Controls.Button MakeToggle(string text, bool active, Action onClick)
    {
        var theme = MagpieTheme.Current;
        var b = new System.Windows.Controls.Button
        {
            Content = text,
            Height = 26,
            Padding = new Thickness(8, 0, 8, 0),
            Margin = new Thickness(2, 0, 2, 0),
            Background = active ? theme.NavActivePill : WpfBrushes.Transparent,
            Foreground = active ? theme.InkPrimary : theme.InkSecondary,
            BorderThickness = new Thickness(0),
            FontSize = 11.5,
            Cursor = System.Windows.Input.Cursors.Hand
        };
        b.Click += (_, _) => onClick();
        return b;
    }

    private void UpdateToggleStyle(System.Windows.Controls.Button btn, bool active)
    {
        var theme = MagpieTheme.Current;
        btn.Background = active ? theme.NavActivePill : WpfBrushes.Transparent;
        btn.Foreground = active ? theme.InkPrimary : theme.InkSecondary;
    }

    private void ToggleFormat()
    {
        if (_recorder.IsRecording) return;
        _config.RecordingFormat = _config.RecordingFormat == RecordingFormat.Mp4 ? RecordingFormat.Gif : RecordingFormat.Mp4;
        _fmtBtn.Content = _config.RecordingFormat.ToString().ToUpperInvariant();
        _config.Save();
    }

    private void ToggleFps()
    {
        if (_recorder.IsRecording) return;
        _config.RecordingFps = _config.RecordingFps == 30 ? 60 : 30;
        _fpsBtn.Content = $"{_config.RecordingFps} FPS";
        _config.Save();
    }

    private void ToggleSysAudio()
    {
        if (_recorder.IsRecording) return;
        _config.RecordSystemAudio = !_config.RecordSystemAudio;
        UpdateToggleStyle(_sysAudioBtn, _config.RecordSystemAudio);
        _config.Save();
    }

    private void ToggleMic()
    {
        if (_recorder.IsRecording) return;
        _config.RecordMicrophone = !_config.RecordMicrophone;
        UpdateToggleStyle(_micBtn, _config.RecordMicrophone);
        _config.Save();
    }

    private void ToggleCountdown()
    {
        if (_recorder.IsRecording) return;
        _config.RecordCountdown3s = !_config.RecordCountdown3s;
        UpdateToggleStyle(_countdownBtn, _config.RecordCountdown3s);
        _config.Save();
    }

    private void TogglePause()
    {
        _recorder.TogglePause();
        _pauseBtn.Content = _recorder.IsPaused ? Strings.Tr("继续", "Resume") : Strings.Tr("暂停", "Pause");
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
                    _timerLabel.Text = Strings.Tr($"准备 {c}…", $"Start in {c}...");
                    await Task.Delay(950);
                }
                _isCountingDown = false;
            }

            var ext = _config.RecordingFormat == RecordingFormat.Gif ? "gif" : "mp4";
            var outPath = ClipboardAndFileService.GenerateUniqueFilePath(_config.ResolveSaveDirectory(), "iSnip_Rec", ext);

            var opts = new RecordingStartOptions(
                _region,
                _targetHwnd,
                _config.RecordingFormat,
                _config.RecordingQuality,
                _config.RecordingFps,
                _config.RecordSystemAudio,
                _config.RecordMicrophone,
                _config.RecordShowCursor,
                _config.RecordMouseClickRipple,
                outPath);

            _recorder.Start(opts);
            _startStopBtn.Content = "■ " + Strings.Tr("停止保存", "Stop");
            _pauseBtn.Visibility = Visibility.Visible;
            _fmtBtn.IsEnabled = _fpsBtn.IsEnabled = _sysAudioBtn.IsEnabled = _micBtn.IsEnabled = _countdownBtn.IsEnabled = false;
        }
        else
        {
            _startStopBtn.IsEnabled = false;
            _timerLabel.Text = Strings.Tr("正在封装保存…", "Finalizing...");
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
