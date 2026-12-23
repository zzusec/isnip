using System.Diagnostics;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;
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
    private readonly SemaphoreSlim _stitchGate = new(1, 1);
    private readonly CancellationTokenSource _sessionCts = new();
    private readonly TextBlock _statusText;
    private readonly System.Windows.Controls.Image _previewImage;
    private readonly Border _pauseBtn;
    private readonly Border _speedBtn;
    private volatile bool _isPaused;
    private volatile bool _isFinishing;
    private volatile bool _notifiedHeightLimit;
    private LongshotSpeed _speed;
    private long _lastPreviewUpdateMs;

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
        var undoBtn = MagpieUiKit.CreateIconButton(theme, MagpieIcons.Undo, Strings.Tr("回退一段 (Ctrl+Z)", "Undo Segment (Ctrl+Z)"), async () =>
        {
            await UndoSegmentAsync();
        }, size: 28, iconSize: 14);
        var doneBtn = MagpieUiKit.CreateSolidButton(theme, Strings.Tr("完成", "Done"), async () => await FinishAndEmitAsync(), iconPath: MagpieIcons.Check, height: 28);
        doneBtn.Margin = new Thickness(6, 0, 4, 0);
        var cancelBtn = MagpieUiKit.CreateIconButton(theme, MagpieIcons.Close, Strings.Tr("取消 (Esc)", "Cancel (Esc)"), CancelSession, iconColor: theme.InkSecondary, size: 28, iconSize: 12);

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

        Loaded += (_, _) =>
        {
            _regionFrame.Show();
            var hwnd = new WindowInteropHelper(this).Handle;
            NativeMethods.SetWindowDisplayAffinity(hwnd, NativeMethods.WDA_EXCLUDEFROMCAPTURE);

            var area = SystemParameters.WorkArea;
            Left = area.Right - Math.Max(460, ActualWidth) - 20;
            Top = area.Bottom - Math.Max(420, ActualHeight) - 20;

            _ = RunAutoScrollLoopAsync(_sessionCts.Token);
        };

        PreviewKeyDown += async (_, e) =>
        {
            if (e.Key == WpfKey.Escape) { CancelSession(); e.Handled = true; }
            else if (e.Key == WpfKey.Space) { TogglePause(); e.Handled = true; }
            else if (e.Key == WpfKey.Enter) { e.Handled = true; await FinishAndEmitAsync(); }
            else if (Keyboard.Modifiers.HasFlag(ModifierKeys.Control) && e.Key == WpfKey.Z)
            {
                e.Handled = true;
                await UndoSegmentAsync();
            }
        };

        Closed += (_, _) =>
        {
            try { _sessionCts.Cancel(); } catch { }
            try { _regionFrame.Close(); } catch { }
            _sessionCts.Dispose();
        };
    }

    private static int IntervalMsForSpeed(LongshotSpeed s) => s switch
    {
        LongshotSpeed.Slow => 420,
        LongshotSpeed.Fast => 190,
        _ => 300
    };

    private static string SpeedLabel(LongshotSpeed s) => s switch
    {
        LongshotSpeed.Slow => Strings.Tr("慢速", "Slow"),
        LongshotSpeed.Fast => Strings.Tr("快速", "Fast"),
        _ => Strings.Tr("标准", "Normal")
    };

    private void TogglePause()
    {
        if (_stitcher.ReachedHeightLimit && _isPaused)
        {
            ToastNotificationWindow.Show(
                Strings.Tr($"已达高度上限 {_stitcher.MaxHeightLimit}px，请点击「完成」保存当前长截图", $"Max height {_stitcher.MaxHeightLimit}px reached; click Done to save"),
                2800,
                forceShow: true);
            return;
        }
        _isPaused = !_isPaused;
        SyncPauseButtonGlyph();
    }

    private void SyncPauseButtonGlyph()
    {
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
        _config.LongshotSpeed = _speed;
        _config.Save();
    }

    private void CancelSession()
    {
        try { _sessionCts.Cancel(); } catch { }
        Close();
    }

    private async Task UndoSegmentAsync()
    {
        if (_isFinishing) return;
        BitmapSource? thumb = null;
        string? status = null;
        var undone = false;

        await Task.Run(async () =>
        {
            await _stitchGate.WaitAsync();
            try
            {
                undone = _stitcher.UndoLastSegment();
                if (undone)
                {
                    if (!_stitcher.ReachedHeightLimit)
                        _notifiedHeightLimit = false;
                    var preview = _stitcher.BuildPreview(148, 360);
                    if (preview != null) thumb = ScreenCaptureService.ToBitmapSource(preview);
                    status = $"{_stitcher.Width}×{_stitcher.TotalHeight}px · {_stitcher.SegmentCount}";
                }
            }
            finally
            {
                _stitchGate.Release();
            }
        });

        if (undone)
        {
            if (status != null) _statusText.Text = status;
            if (thumb != null) _previewImage.Source = thumb;
        }
    }

    private async Task RunAutoScrollLoopAsync(CancellationToken ct)
    {
        var uiClock = Stopwatch.StartNew();

        // 1. Initial frame off the UI thread
        try
        {
            var (initThumb, initStatus) = await Task.Run(async () =>
            {
                await _stitchGate.WaitAsync(ct);
                try
                {
                    var first = ScreenCaptureService.CaptureRegionPixels(_region.X, _region.Y, _region.Width, _region.Height);
                    _stitcher.AppendFrame(first);
                    var p = _stitcher.BuildPreview(148, 360);
                    var bmp = p != null ? ScreenCaptureService.ToBitmapSource(p) : null;
                    return (bmp, $"{_stitcher.Width}×{_stitcher.TotalHeight}px · {_stitcher.SegmentCount}");
                }
                finally
                {
                    _stitchGate.Release();
                }
            }, ct);

            _statusText.Text = initStatus;
            if (initThumb != null) _previewImage.Source = initThumb;
            _lastPreviewUpdateMs = uiClock.ElapsedMilliseconds;
        }
        catch (OperationCanceledException)
        {
            return;
        }

        // 2. Non-blocking background scroll + serial stitch loop
        while (!ct.IsCancellationRequested && !_isFinishing)
        {
            try
            {
                if (_stitcher.ReachedHeightLimit)
                {
                    HandleHeightLimitReached();
                    await Task.Delay(120, ct);
                    continue;
                }

                if (_isPaused)
                {
                    await Task.Delay(80, ct);
                    continue;
                }

                var stepSw = Stopwatch.StartNew();
                var speedSnap = _speed;
                var wheelDelta = speedSnap switch
                {
                    LongshotSpeed.Slow => -240,
                    LongshotSpeed.Fast => -480,
                    _ => -360
                };

                var cx = _region.X + _region.Width / 2;
                var cy = _region.Y + _region.Height / 2;
                NativeMethods.SetCursorPos(cx, cy);
                NativeMethods.SendMouseWheel(wheelDelta);

                // Asynchronous settle wait — UI thread stays 100% responsive to Pause / Undo / Esc!
                await Task.Delay(110, ct);
                if (_isPaused || _isFinishing) continue;

                var nowMs = uiClock.ElapsedMilliseconds;
                var wantPreview = (nowMs - _lastPreviewUpdateMs) >= 150;

                var stepResult = await Task.Run(async () =>
                {
                    await _stitchGate.WaitAsync(ct);
                    try
                    {
                        if (_stitcher.ReachedHeightLimit)
                            return (Added: 0, Thumb: (BitmapSource?)null, Status: "", HitBottom: false, HitCap: true);

                        var frame = ScreenCaptureService.CaptureRegionPixels(_region.X, _region.Y, _region.Width, _region.Height);
                        var added = _stitcher.AppendFrame(frame);
                        var hitCap = _stitcher.ReachedHeightLimit;
                        var hitBottom = _stitcher.ReachedBottom;

                        BitmapSource? thumb = null;
                        if ((added > 0 && wantPreview) || hitCap || hitBottom)
                        {
                            var preview = _stitcher.BuildPreview(148, 360);
                            if (preview != null)
                                thumb = ScreenCaptureService.ToBitmapSource(preview);
                        }

                        var status = $"{_stitcher.Width}×{_stitcher.TotalHeight}px · {_stitcher.SegmentCount}";
                        return (Added: added, Thumb: thumb, Status: status, HitBottom: hitBottom, HitCap: hitCap);
                    }
                    finally
                    {
                        _stitchGate.Release();
                    }
                }, ct);

                if (!string.IsNullOrEmpty(stepResult.Status))
                    _statusText.Text = stepResult.Status;

                if (stepResult.Thumb != null)
                {
                    _previewImage.Source = stepResult.Thumb;
                    _lastPreviewUpdateMs = uiClock.ElapsedMilliseconds;
                }

                if (stepResult.HitCap)
                {
                    HandleHeightLimitReached();
                    continue;
                }

                if (_config.LongshotAutoStopOnBottom && stepResult.HitBottom)
                {
                    ToastNotificationWindow.Show(Strings.Tr("已自动检测触底并完成拼接", "Auto-stopped at page bottom"));
                    await FinishAndEmitAsync();
                    return;
                }

                var remainingWait = IntervalMsForSpeed(speedSnap) - (int)stepSw.ElapsedMilliseconds;
                if (remainingWait > 15)
                    await Task.Delay(remainingWait, ct);
            }
            catch (OperationCanceledException)
            {
                return;
            }
        }
    }

    private void HandleHeightLimitReached()
    {
        _isPaused = true;
        SyncPauseButtonGlyph();
        _statusText.Text = Strings.Tr(
            $"已达上限 {_stitcher.Width}×{_stitcher.TotalHeight}px（点击完成保存）",
            $"Limit {_stitcher.Width}×{_stitcher.TotalHeight}px reached (Click Done)");

        if (!_notifiedHeightLimit)
        {
            _notifiedHeightLimit = true;
            ToastNotificationWindow.Show(
                Strings.Tr(
                    $"长截图已达最大高度上限 ({_stitcher.MaxHeightLimit}px)，已停止滚动并截断；请点击「完成」保存已有内容",
                    $"Reached maximum height limit ({_stitcher.MaxHeightLimit}px); stopped scrolling. Click Done to save captured content."),
                4200,
                forceShow: true);
        }
    }

    private async Task FinishAndEmitAsync()
    {
        if (_isFinishing) return;
        _isFinishing = true;
        _statusText.Text = Strings.Tr("正在导出完整长截图…", "Building full image...");

        try { _sessionCts.Cancel(); } catch { }

        // Build full-resolution result ONLY once at final export off the UI thread!
        var result = await Task.Run(async () =>
        {
            await _stitchGate.WaitAsync();
            try
            {
                return _stitcher.BuildResult();
            }
            finally
            {
                _stitchGate.Release();
            }
        });

        Close();
        if (result != null)
            Completed?.Invoke(result);
    }
}
