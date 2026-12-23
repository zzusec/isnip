using System.ComponentModel;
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
    private CancellationTokenSource? _countdownCts;
    private Task<bool>? _activeSaveFlowTask;
    private bool _isCountingDown;
    private bool _allowClose;
    private bool _isClosed;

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

        var closeBtn = MagpieUiKit.CreateIconButton(theme, MagpieIcons.Close, Strings.Tr("关闭", "Close"), async () =>
        {
            await HandleUserCloseRequestAsync();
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

        PreviewKeyDown += async (_, e) =>
        {
            if (e.Key == WpfKey.Escape && !_recorder.IsFinalizing)
            {
                e.Handled = true;
                await HandleUserCloseRequestAsync();
            }
        };

        _recorder.Tick += elapsed =>
        {
            var txt = RecordingVideoSpec.FormatDuration(elapsed);
            Dispatcher.BeginInvoke(() =>
            {
                if (_isClosed || _recorder.IsFinalizing) return;
                _timerLabel.Text = txt;
                TrayStatusChanged?.Invoke($"iSnip REC {txt}");
            });
        };

        _recorder.AudioNoticeChanged += notice =>
        {
            Dispatcher.BeginInvoke(() =>
            {
                if (_isClosed) return;
                ToastNotificationWindow.Show(notice, 3600, forceShow: true);
            });
        };

        _recorder.RecordingFailed += ex =>
        {
            Dispatcher.BeginInvoke(() =>
            {
                if (_isClosed || _recorder.IsFinalizing) return;
                TrayStatusChanged?.Invoke("iSnip");
                System.Windows.MessageBox.Show(
                    this,
                    Strings.Tr($"屏幕录像过程中发生错误，录制已停止：\n{ex.Message}", $"Screen recording stopped due to an error:\n{ex.Message}"),
                    Strings.Tr("录屏失败", "Recording Failed"),
                    MessageBoxButton.OK,
                    MessageBoxImage.Error);
                ForceCloseCleanly();
            });
        };

        Closed += (_, _) =>
        {
            _isClosed = true;
            CancelCountdownInternal();
            try { _regionFrame.Close(); } catch { }
            TrayStatusChanged?.Invoke("iSnip");
            _recorder.Dispose();
        };
    }

    public bool IsCountingDown => _isCountingDown;
    public bool IsRecording => _recorder.IsRecording;
    public bool IsFinalizing => _recorder.IsFinalizing;

    protected override void OnClosing(CancelEventArgs e)
    {
        if (!_allowClose && (_recorder.IsRecording || _recorder.IsFinalizing))
        {
            e.Cancel = true;
            _ = Dispatcher.BeginInvoke(async () => await HandleUserCloseRequestAsync());
            return;
        }
        base.OnClosing(e);
    }

    private void ForceCloseCleanly()
    {
        _allowClose = true;
        Close();
    }

    private void CancelCountdownInternal()
    {
        _isCountingDown = false;
        if (_countdownCts != null)
        {
            try { _countdownCts.Cancel(); } catch { }
            _countdownCts.Dispose();
            _countdownCts = null;
        }
    }

    public void CancelCountdownAndClose()
    {
        CancelCountdownInternal();
        ForceCloseCleanly();
    }

    public async Task DiscardAndCloseAsync()
    {
        CancelCountdownInternal();
        await _recorder.DiscardAsync();
        ForceCloseCleanly();
    }

    public Task<bool> StopAndSaveForExitAsync()
    {
        if (_activeSaveFlowTask != null)
            return _activeSaveFlowTask;
        if (!_recorder.IsRecording && !_recorder.IsFinalizing)
        {
            CancelCountdownAndClose();
            return Task.FromResult(true);
        }
        _activeSaveFlowTask = StopAndPersistCoreAsync();
        return _activeSaveFlowTask;
    }

    public Task<bool> WaitForActiveFinalizationAsync()
        => _activeSaveFlowTask ?? StopAndPersistCoreAsync();

    private async Task HandleUserCloseRequestAsync()
    {
        if (_isCountingDown)
        {
            CancelCountdownAndClose();
            return;
        }

        if (_recorder.IsFinalizing)
            return;

        if (!_recorder.IsRecording)
        {
            ForceCloseCleanly();
            return;
        }

        var choice = System.Windows.MessageBox.Show(
            this,
            Strings.Tr(
                "当前正在录制屏幕。\n\n• 点击「是」：停止并保存本次录像\n• 点击「否」：放弃并删除当前未保存的录制内容\n• 点击「取消」：继续录屏",
                "Screen recording is in progress.\n\n• Yes: Stop and save recording\n• No: Discard unsaved recording\n• Cancel: Keep recording"),
            Strings.Tr("结束屏幕录像", "Screen Recording"),
            MessageBoxButton.YesNoCancel,
            MessageBoxImage.Question,
            MessageBoxResult.Cancel);

        if (choice == MessageBoxResult.Yes)
        {
            await StopAndSaveForExitAsync();
        }
        else if (choice == MessageBoxResult.No)
        {
            var confirmDiscard = System.Windows.MessageBox.Show(
                this,
                Strings.Tr("确认放弃当前屏幕录像？未保存的内容将被删除。", "Confirm discarding the current screen recording?"),
                Strings.Tr("放弃录像", "Discard Recording"),
                MessageBoxButton.OKCancel,
                MessageBoxImage.Warning,
                MessageBoxResult.Cancel);
            if (confirmDiscard == MessageBoxResult.OK)
                await DiscardAndCloseAsync();
        }
    }

    public async Task StopIfRecordingAsync()
    {
        if (_isCountingDown)
        {
            CancelCountdownInternal();
            ResetIdleControls();
            return;
        }
        if (_recorder.IsRecording)
            await StopAndSaveForExitAsync();
    }

    private void ResetIdleControls()
    {
        _timerLabel.Text = $"{_region.Width}×{_region.Height}";
        _startStopLabel.Text = Strings.Tr("开始录制", "Record");
        _pauseBtn.Visibility = Visibility.Collapsed;
        _startStopBtn.IsEnabled = true;
        _fmtBtn.IsEnabled = _fpsBtn.IsEnabled = _sysAudioBtn.IsEnabled = _micBtn.IsEnabled = _countdownBtn.IsEnabled = true;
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
        if (_recorder.IsRecording || _isCountingDown || _recorder.IsFinalizing) return;
        _config.RecordingFormat = _config.RecordingFormat == RecordingFormat.Mp4 ? RecordingFormat.Gif : RecordingFormat.Mp4;
        SetPillState(_fmtBtn, true, _config.RecordingFormat.ToString().ToUpperInvariant());
        _config.Save();
    }

    private void ToggleFps()
    {
        if (_recorder.IsRecording || _isCountingDown || _recorder.IsFinalizing) return;
        _config.RecordingFps = _config.RecordingFps == 30 ? 60 : 30;
        SetPillState(_fpsBtn, true, $"{_config.RecordingFps} FPS");
        _config.Save();
    }

    private void ToggleSysAudio()
    {
        if (_recorder.IsRecording || _isCountingDown || _recorder.IsFinalizing) return;
        _config.RecordSystemAudio = !_config.RecordSystemAudio;
        MagpieUiKit.RefreshIconButtonState(_sysAudioBtn);
        _config.Save();
    }

    private void ToggleMic()
    {
        if (_recorder.IsRecording || _isCountingDown || _recorder.IsFinalizing) return;
        _config.RecordMicrophone = !_config.RecordMicrophone;
        MagpieUiKit.RefreshIconButtonState(_micBtn);
        _config.Save();
    }

    private void ToggleCountdown()
    {
        if (_recorder.IsRecording || _isCountingDown || _recorder.IsFinalizing) return;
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
        if (_isCountingDown)
        {
            // Allow clicking button during countdown to cancel countdown cleanly
            CancelCountdownInternal();
            ResetIdleControls();
            return;
        }

        if (_recorder.IsFinalizing)
            return;

        if (!_recorder.IsRecording)
        {
            if (_config.RecordCountdown3s)
            {
                CancelCountdownInternal();
                var cts = new CancellationTokenSource();
                _countdownCts = cts;
                _isCountingDown = true;
                _startStopLabel.Text = Strings.Tr("取消", "Cancel");
                _fmtBtn.IsEnabled = _fpsBtn.IsEnabled = _sysAudioBtn.IsEnabled = _micBtn.IsEnabled = _countdownBtn.IsEnabled = false;

                try
                {
                    for (var c = 3; c >= 1; c--)
                    {
                        cts.Token.ThrowIfCancellationRequested();
                        if (_isClosed || !IsLoaded) return;
                        _timerLabel.Text = Strings.Tr($"准备 {c}…", $"In {c}...");
                        await Task.Delay(950, cts.Token);
                    }
                    cts.Token.ThrowIfCancellationRequested();
                }
                catch (OperationCanceledException)
                {
                    if (!_isClosed) ResetIdleControls();
                    return;
                }
                finally
                {
                    if (ReferenceEquals(_countdownCts, cts))
                    {
                        _countdownCts = null;
                        _isCountingDown = false;
                    }
                    cts.Dispose();
                }
            }

            if (_isClosed || !IsLoaded)
                return;

            var ext = _config.RecordingFormat == RecordingFormat.Gif ? "gif" : "mp4";
            var outPath = ClipboardAndFileService.GenerateUniqueFilePath(_config.ResolveSaveDirectory(), "iSnip_Rec", ext);

            var opts = new RecordingStartOptions(
                _region, _targetHwnd, _config.RecordingFormat, _config.RecordingQuality, _config.RecordingFps,
                _config.RecordSystemAudio, _config.RecordMicrophone, _config.RecordShowCursor, _config.RecordMouseClickRipple, outPath);

            try
            {
                _recorder.Start(opts);
                _startStopLabel.Text = Strings.Tr("停止保存", "Stop");
                _pauseBtn.Visibility = Visibility.Visible;
                _fmtBtn.IsEnabled = _fpsBtn.IsEnabled = _sysAudioBtn.IsEnabled = _micBtn.IsEnabled = _countdownBtn.IsEnabled = false;
            }
            catch (Exception ex)
            {
                ResetIdleControls();
                System.Windows.MessageBox.Show(
                    this,
                    Strings.Tr($"无法启动屏幕录像：\n{ex.Message}", $"Failed to start screen recording:\n{ex.Message}"),
                    Strings.Tr("录屏启动失败", "Recording Failed"),
                    MessageBoxButton.OK,
                    MessageBoxImage.Warning);
            }
        }
        else
        {
            await StopAndSaveForExitAsync();
        }
    }

    private async Task<bool> StopAndPersistCoreAsync()
    {
        _startStopBtn.IsEnabled = false;
        _pauseBtn.IsEnabled = false;
        _timerLabel.Text = Strings.Tr("封装中…", "Saving...");
        TrayStatusChanged?.Invoke(Strings.Tr("iSnip 正在封装录像…", "iSnip Saving..."));

        try
        {
            var saved = await _recorder.StopAsync();
            ClipboardAndFileService.CopyFileDropToClipboard(saved);
            var len = new FileInfo(saved).Length;
            ToastNotificationWindow.Show(Strings.Tr(
                $"录屏已保存并复制文件：{Path.GetFileName(saved)} ({iSnip.Core.Imaging.PngSmartCompressor.FormatByteCount(len)})",
                $"Recording saved & copied: {Path.GetFileName(saved)} ({iSnip.Core.Imaging.PngSmartCompressor.FormatByteCount(len)})"), 3400);
            ForceCloseCleanly();
            return true;
        }
        catch (Exception ex)
        {
            TrayStatusChanged?.Invoke("iSnip");
            if (!_isClosed)
            {
                System.Windows.MessageBox.Show(
                    this,
                    Strings.Tr($"录像保存或编码失败：\n{ex.Message}", $"Failed to encode or save screen recording:\n{ex.Message}"),
                    Strings.Tr("录屏失败", "Recording Failed"),
                    MessageBoxButton.OK,
                    MessageBoxImage.Error);
                ForceCloseCleanly();
            }
            return false;
        }
    }
}
