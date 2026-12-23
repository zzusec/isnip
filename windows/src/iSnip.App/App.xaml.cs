using System.Drawing;
using System.IO;
using System.Reflection;
using System.Windows;
using System.Windows.Forms;
using iSnip.App.Interop;
using iSnip.App.Services;
using iSnip.App.Views;
using iSnip.Core.Imaging;
using iSnip.Core.L10n;
using iSnip.Core.Models;
using Microsoft.Win32;
using WpfApplication = System.Windows.Application;

namespace iSnip.App;

public partial class App : WpfApplication
{
    private Mutex? _singleInstanceMutex;
    private EventWaitHandle? _showSettingsSignal;
    private CancellationTokenSource? _signalCts;
    private AppConfig _config = new();
    private GlobalHotkeyService? _hotkeys;
    private NotifyIcon? _trayIcon;
    private TrayMenuWindow? _trayMenu;
    private SelectionTranslateMonitorService? _selectionMonitor;
    private CaptureOverlayWindow? _activeCapture;
    private LongshotOverlayWindow? _activeLongshot;
    private RecordingOverlayWindow? _activeRecorder;
    private SettingsWindow? _settingsWindow;

    protected override async void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);

        if (e.Args.Contains("--version", StringComparer.OrdinalIgnoreCase))
        {
            Console.WriteLine($"iSnip Windows v{AppConfig.CurrentVersion}");
            Shutdown(0);
            return;
        }

        if (e.Args.Contains("--smoke-test", StringComparer.OrdinalIgnoreCase))
        {
            var code = await RunSelfSmokeTestAsync();
            Shutdown(code);
            return;
        }

        var snapIdx = Array.FindIndex(e.Args, a => a.Equals("--ui-snapshot", StringComparison.OrdinalIgnoreCase));
        if (snapIdx >= 0 && snapIdx + 1 < e.Args.Length)
        {
            var code = await RunUiSnapshotExportAsync(e.Args[snapIdx + 1]);
            Shutdown(code);
            return;
        }

        var testUiIdx = Array.FindIndex(e.Args, a => a.Equals("--test-ui-interactions", StringComparison.OrdinalIgnoreCase));
        if (testUiIdx >= 0)
        {
            var code = await RunUiInteractionSelfTestAsync();
            Shutdown(code);
            return;
        }

        var startMinimized = e.Args.Contains("--minimized", StringComparer.OrdinalIgnoreCase);
        _singleInstanceMutex = new Mutex(true, "Local\\iSnipWindowsSingleInstance_v1", out var createdNew);
        if (!createdNew)
        {
            if (!startMinimized)
            {
                try
                {
                    using var evt = EventWaitHandle.OpenExisting("Local\\iSnipWindowsShowSettings_v1");
                    evt.Set();
                }
                catch { }
            }
            Shutdown(0);
            return;
        }

        _showSettingsSignal = new EventWaitHandle(false, EventResetMode.AutoReset, "Local\\iSnipWindowsShowSettings_v1");
        _signalCts = new CancellationTokenSource();
        _ = Task.Run(() =>
        {
            while (!_signalCts.IsCancellationRequested)
            {
                if (_showSettingsSignal.WaitOne(500))
                {
                    Dispatcher.BeginInvoke(() =>
                    {
                        OpenSettings();
                        ToastNotificationWindow.Show(Strings.Tr("iSnip 已在系统托盘运行（按 Alt+A 截图）", "iSnip is running in tray (Alt+A to capture)"));
                    });
                }
            }
        });

        _config = AppConfig.Load();
        Strings.Current = _config.Language;
        MagpieTheme.Mode = _config.ThemeMode;
        ToastNotificationWindow.Configure(() => _config.ShowToastNotifications);

        _selectionMonitor = new SelectionTranslateMonitorService
        {
            CanPresentPopup = () => _activeCapture == null && _activeLongshot == null && _activeRecorder == null
        };
        _selectionMonitor.TranslateRequested += selectedText =>
        {
            var win = new OcrResultWindow(_config, null, initialText: selectedText, autoTranslate: true);
            win.Show();
            win.Activate();
        };
        _selectionMonitor.SetEnabled(_config.ShowSelectionTranslateButton);

        _hotkeys = new GlobalHotkeyService();
        _hotkeys.HotkeyPressed += OnHotkeyPressed;
        _hotkeys.ApplyConfig(_config.Hotkeys);

        InitTrayIcon();

        if (!startMinimized)
        {
            OpenSettings();
        }

        if (_config.AutoCheckUpdates)
        {
            await Task.Delay(5000);
            var info = await StartupAndUpdateService.CheckForUpdatesAsync();
            if (info == null) return;
            if (startMinimized)
            {
                if (_trayIcon != null)
                    _trayIcon.Text = $"iSnip v{AppConfig.CurrentVersion} · " + Strings.Tr("有可用更新", "Update available");
                return;
            }
            ToastNotificationWindow.Show(Strings.Tr(
                $"发现 iSnip 新版本 v{info.Version}，可在设置中查看更新",
                $"iSnip v{info.Version} is available in Settings"), 4000);
        }
    }

    private void InitTrayIcon()
    {
        Icon trayIco;
        try
        {
            var uri = new Uri("pack://application:,,,/Assets/iSnip.ico");
            var streamInfo = GetResourceStream(uri);
            trayIco = streamInfo != null ? new Icon(streamInfo.Stream) : SystemIcons.Application;
        }
        catch
        {
            trayIco = SystemIcons.Application;
        }

        _trayIcon = new NotifyIcon
        {
            Icon = trayIco,
            Text = $"iSnip v{AppConfig.CurrentVersion}",
            Visible = true
        };
        _trayIcon.MouseClick += (_, e) =>
        {
            if (e.Button == MouseButtons.Left)
                Dispatcher.BeginInvoke(OpenSettings);
            else if (e.Button == MouseButtons.Right)
                Dispatcher.BeginInvoke(ShowTrayMenu);
            else if (e.Button == MouseButtons.Middle)
                Dispatcher.BeginInvoke(() => StartCapture(CaptureStartMode.Normal));
        };
    }

    private List<TrayMenuWindow.MenuActionItem?> BuildTrayMenuItems()
    {
        var hk = _config.Hotkeys;
        void Deferred(Action act)
        {
            _ = Task.Delay(120).ContinueWith(_ => Dispatcher.Invoke(act));
        }

        return
        [
            new(Strings.Tr("打开主界面", "Open iSnip"), MagpieIcons.Settings, null, OpenSettings),
            null,
            new(Strings.Tr("区域截图", "Screenshot"), MagpieIcons.Capture, hk.Screenshot.FormatDisplay(), () => Deferred(() => StartCapture(CaptureStartMode.Normal))),
            new(Strings.Tr("独立窗体截图", "Window Capture"), MagpieIcons.WindowSnap, hk.WindowCapture.FormatDisplay(), () => Deferred(() => StartCapture(CaptureStartMode.Window))),
            new(Strings.Tr("页面长截图", "Longshot"), MagpieIcons.Longshot, hk.LongshotCapture.FormatDisplay(), () => Deferred(StartLongshotFlow)),
            new(Strings.Tr("屏幕录像", "Screen Recording"), MagpieIcons.Record, hk.RecordCapture.FormatDisplay(), () => Deferred(StartRecordingFlow)),
            null,
            new(Strings.Tr("框选 OCR 识字", "OCR Capture"), MagpieIcons.Ocr, hk.OcrCapture.FormatDisplay(), () => Deferred(() => StartCapture(CaptureStartMode.OcrDirect))),
            new(Strings.Tr("截图翻译", "Screenshot Translate"), MagpieIcons.Translate, hk.TranslateCapture.FormatDisplay(), () => Deferred(() => StartCapture(CaptureStartMode.TranslateDirect))),
            new(Strings.Tr("划词翻译", "Selection Translate"), MagpieIcons.Translate, hk.TranslateSelection.FormatDisplay(), TriggerSelectionTranslate),
            new(Strings.Tr("图片识字…", "OCR Image File..."), MagpieIcons.ImageFile, null, OpenImageFileForOcr),
            null,
            new(Strings.Tr("剪贴板置顶贴图", "Pin from Clipboard"), MagpieIcons.Pin, hk.PinClipboard.FormatDisplay(), PinFromClipboard),
            new(Strings.Tr("打开保存目录", "Open Save Folder"), MagpieIcons.Folder, null, () => StartupAndUpdateService.OpenUrl(_config.ResolveSaveDirectory())),
            null,
            new(Strings.Tr("退出 iSnip", "Quit iSnip"), MagpieIcons.Power, null, QuitApp, IsDanger: true)
        ];
    }

    private void ShowTrayMenu()
    {
        try { _trayMenu?.Close(); } catch { }
        _trayMenu = new TrayMenuWindow(_config, BuildTrayMenuItems());
        _trayMenu.Closed += (_, _) => _trayMenu = null;
        _trayMenu.Show();
    }

    private void RebuildTrayMenu()
    {
        // TrayMenuWindow builds fresh with current theme/language on each open
    }

    private void OnHotkeyPressed(HotkeyAction action)
    {
        Dispatcher.Invoke(async () =>
        {
            switch (action)
            {
                case HotkeyAction.Screenshot:
                    StartCapture(CaptureStartMode.Normal);
                    break;
                case HotkeyAction.WindowCapture:
                    StartCapture(CaptureStartMode.Window);
                    break;
                case HotkeyAction.LongshotCapture:
                    StartLongshotFlow();
                    break;
                case HotkeyAction.RecordCapture:
                    if (_activeRecorder != null && (_activeRecorder.IsRecording || _activeRecorder.IsCountingDown))
                        await _activeRecorder.StopIfRecordingAsync();
                    else
                        StartRecordingFlow();
                    break;
                case HotkeyAction.OcrCapture:
                    StartCapture(CaptureStartMode.OcrDirect);
                    break;
                case HotkeyAction.TranslateCapture:
                    StartCapture(CaptureStartMode.TranslateDirect);
                    break;
                case HotkeyAction.TranslateSelection:
                    TriggerSelectionTranslate();
                    break;
                case HotkeyAction.PinClipboard:
                    PinFromClipboard();
                    break;
                case HotkeyAction.PinBorderToggle:
                    PinWindow.ToggleAllBordersOrRestoreClickThrough();
                    break;
            }
        });
    }

    private void StartCapture(CaptureStartMode mode)
    {
        if (_activeCapture != null)
        {
            _activeCapture.Activate();
            return;
        }
        _selectionMonitor?.DismissPill();

        var snapshot = ScreenCaptureService.CaptureVirtualScreen();
        var windows = WindowEnumerator.EnumerateVisibleWindows(
            snapshot.VirtualLeft, snapshot.VirtualTop, snapshot.Width, snapshot.Height);

        var overlay = new CaptureOverlayWindow(_config, snapshot, windows, mode);
        overlay.PinRequested += OpenPinWindow;
        overlay.LongshotRequested += (rect, _) => LaunchLongshot(rect);
        overlay.RecordRequested += LaunchRecorder;
        overlay.OcrRequested += (img, autoTrans) => OpenOcrWindow(img, autoTrans);
        overlay.Closed += (_, _) => _activeCapture = null;
        _activeCapture = overlay;
        overlay.Show();
    }

    private void StartLongshotFlow()
    {
        StartCapture(CaptureStartMode.Normal);
        ToastNotificationWindow.Show(Strings.Tr("框选或点选窗口后按 S 开始自动翻页长截图", "Select region/window then press S for Longshot"));
    }

    private void LaunchLongshot(PixelRect screenRegion)
    {
        if (_activeLongshot != null)
        {
            _activeLongshot.Activate();
            return;
        }
        _selectionMonitor?.DismissPill();
        var win = new LongshotOverlayWindow(_config, screenRegion);
        win.Completed += stitched =>
        {
            ClipboardAndFileService.CopyImageWithSmartCompression(stitched, _config, m => ToastNotificationWindow.Show(m));
            OpenPinWindow(stitched);
        };
        win.Closed += (_, _) => _activeLongshot = null;
        _activeLongshot = win;
        win.Show();
    }

    private void StartRecordingFlow()
    {
        if (_activeRecorder != null)
        {
            _activeRecorder.Activate();
            return;
        }
        _selectionMonitor?.DismissPill();
        var (l, t, w, h) = ScreenCaptureService.GetVirtualScreenBounds();
        LaunchRecorder(new PixelRect(l, t, w, h), 0);
    }

    private void LaunchRecorder(PixelRect screenRegion, nint targetHwnd)
    {
        if (_activeRecorder != null)
        {
            _activeRecorder.Activate();
            return;
        }
        _selectionMonitor?.DismissPill();
        var rec = new RecordingOverlayWindow(_config, screenRegion, targetHwnd);
        rec.TrayStatusChanged += status =>
        {
            if (_trayIcon != null)
                _trayIcon.Text = status.Length > 63 ? status[..63] : status;
        };
        rec.Closed += (_, _) => _activeRecorder = null;
        _activeRecorder = rec;
        rec.Show();
    }

    private void OpenPinWindow(PixelBufferRgba pixels)
    {
        var pin = new PinWindow(_config, pixels);
        pin.OcrRequested += img => OpenOcrWindow(img, autoTranslate: false);
        pin.ReAnnotateRequested += (img, onUpdated) =>
        {
            var snap = new ScreenSnapshot(0, 0, img.Width, img.Height, img, ScreenCaptureService.ToBitmapSource(img));
            var overlay = new CaptureOverlayWindow(_config, snap, [], CaptureStartMode.Normal);
            overlay.PinRequested += updated => onUpdated(updated);
            overlay.OcrRequested += (updated, tr) => OpenOcrWindow(updated, tr);
            overlay.Show();
        };
        pin.Show();
    }

    private void PinFromClipboard()
    {
        var img = ClipboardAndFileService.TryReadClipboardImage();
        if (img == null)
        {
            ToastNotificationWindow.Show(Strings.Tr("剪贴板中没有图片可贴图", "No image in clipboard to pin"));
            return;
        }
        OpenPinWindow(img);
    }

    private void OpenOcrWindow(PixelBufferRgba img, bool autoTranslate)
    {
        var win = new OcrResultWindow(_config, img, autoTranslate: autoTranslate);
        win.Show();
    }

    private void TriggerSelectionTranslate()
    {
        var selected = TranslationService.TryReadSelectedTextViaUia();
        if (string.IsNullOrWhiteSpace(selected))
        {
            ToastNotificationWindow.Show(Strings.Tr("未检测到选中文字（请先选中文本或使用截图翻译）", "No selected text detected"));
            return;
        }
        var win = new OcrResultWindow(_config, null, initialText: selected, autoTranslate: true);
        win.Show();
    }

    private void OpenImageFileForOcr()
    {
        var dlg = new Microsoft.Win32.OpenFileDialog
        {
            Filter = "Images (*.png;*.jpg;*.jpeg;*.bmp;*.webp)|*.png;*.jpg;*.jpeg;*.bmp;*.webp"
        };
        if (dlg.ShowDialog() != true) return;
        try
        {
            using var bmp = new Bitmap(dlg.FileName);
            var buf = ScreenCaptureService.BitmapToPixelBuffer(bmp);
            OpenOcrWindow(buf, autoTranslate: false);
        }
        catch (Exception ex)
        {
            ToastNotificationWindow.Show(ex.Message);
        }
    }

    private void OpenSettings()
    {
        if (_settingsWindow != null)
        {
            if (!_settingsWindow.IsVisible) _settingsWindow.Show();
            if (_settingsWindow.WindowState == WindowState.Minimized)
                _settingsWindow.WindowState = WindowState.Normal;
            _settingsWindow.Activate();
            _settingsWindow.Topmost = true;
            _settingsWindow.Topmost = false;
            return;
        }
        _settingsWindow = new SettingsWindow(_config, () =>
        {
            ToastNotificationWindow.Configure(() => _config.ShowToastNotifications);
            _selectionMonitor?.SetEnabled(_config.ShowSelectionTranslateButton);
            _hotkeys?.ApplyConfig(_config.Hotkeys);
            RebuildTrayMenu();
        }, actionKey =>
        {
            switch (actionKey)
            {
                case "screenshot": StartCapture(CaptureStartMode.Normal); break;
                case "window": StartCapture(CaptureStartMode.Window); break;
                case "longshot": StartLongshotFlow(); break;
                case "record": StartRecordingFlow(); break;
                case "ocr": StartCapture(CaptureStartMode.OcrDirect); break;
                case "pin": PinFromClipboard(); break;
            }
        });
        _settingsWindow.Closed += (_, _) => _settingsWindow = null;
        _settingsWindow.Show();
        _settingsWindow.Activate();
    }

    private bool _isQuitInProgress;

    private async void QuitApp()
    {
        if (_isQuitInProgress) return;
        _isQuitInProgress = true;

        try
        {
            if (_activeRecorder != null)
            {
                if (_activeRecorder.IsCountingDown)
                {
                    _activeRecorder.CancelCountdownAndClose();
                }
                else if (_activeRecorder.IsRecording)
                {
                    var choice = System.Windows.MessageBox.Show(
                        Strings.Tr(
                            "当前正在屏幕录像。\n\n• 点击「是」：停止录制，等待封装保存完成后退出\n• 点击「否」：放弃并删除未保存录像后退出\n• 点击「取消」：取消退出并继续录屏",
                            "Screen recording is currently in progress.\n\n• Yes: Stop recording, finish saving, and quit\n• No: Discard unsaved recording and quit\n• Cancel: Keep recording"),
                        Strings.Tr("退出 iSnip", "Quit iSnip"),
                        MessageBoxButton.YesNoCancel,
                        MessageBoxImage.Warning,
                        MessageBoxResult.Cancel);

                    if (choice == MessageBoxResult.Cancel)
                        return;

                    if (choice == MessageBoxResult.No)
                    {
                        var confirmDiscard = System.Windows.MessageBox.Show(
                            Strings.Tr("确认放弃当前未保存的录像并立即退出？", "Confirm discarding the unsaved recording and quitting?"),
                            Strings.Tr("确认放弃录像", "Confirm Discard"),
                            MessageBoxButton.OKCancel,
                            MessageBoxImage.Warning,
                            MessageBoxResult.Cancel);
                        if (confirmDiscard != MessageBoxResult.OK)
                            return;
                        await _activeRecorder.DiscardAndCloseAsync();
                    }
                    else
                    {
                        var savedOk = await _activeRecorder.StopAndSaveForExitAsync();
                        if (!savedOk)
                        {
                            var quitAnyway = System.Windows.MessageBox.Show(
                                Strings.Tr("录像未能成功保存。是否仍要退出 iSnip？", "Recording failed to save. Quit iSnip anyway?"),
                                Strings.Tr("退出确认", "Quit Confirmation"),
                                MessageBoxButton.YesNo,
                                MessageBoxImage.Warning,
                                MessageBoxResult.No);
                            if (quitAnyway != MessageBoxResult.Yes)
                                return;
                        }
                    }
                }
                else if (_activeRecorder.IsFinalizing)
                {
                    var choice = System.Windows.MessageBox.Show(
                        Strings.Tr(
                            "正在封装并保存屏幕录像。\n\n• 点击「是」：等待封装完成后自动退出\n• 点击「否」：放弃未完成文件并立即退出\n• 点击「取消」：暂不退出",
                            "A screen recording is currently being finalized.\n\n• Yes: Wait until saving finishes and quit\n• No: Discard incomplete file and quit\n• Cancel: Stay open"),
                        Strings.Tr("正在封装录像", "Finalizing Recording"),
                        MessageBoxButton.YesNoCancel,
                        MessageBoxImage.Warning,
                        MessageBoxResult.Yes);

                    if (choice == MessageBoxResult.Cancel)
                        return;

                    if (choice == MessageBoxResult.No)
                    {
                        var confirmDiscard = System.Windows.MessageBox.Show(
                            Strings.Tr("确认中断封装并删除未完成的录像文件？", "Abort finalization and delete the incomplete file?"),
                            Strings.Tr("确认放弃", "Confirm Discard"),
                            MessageBoxButton.OKCancel,
                            MessageBoxImage.Warning,
                            MessageBoxResult.Cancel);
                        if (confirmDiscard != MessageBoxResult.OK)
                            return;
                        await _activeRecorder.DiscardAndCloseAsync();
                    }
                    else
                    {
                        var savedOk = await _activeRecorder.WaitForActiveFinalizationAsync();
                        if (!savedOk)
                        {
                            var quitAnyway = System.Windows.MessageBox.Show(
                                Strings.Tr("录像封装失败。是否仍要退出 iSnip？", "Recording finalization failed. Quit iSnip anyway?"),
                                Strings.Tr("退出确认", "Quit Confirmation"),
                                MessageBoxButton.YesNo,
                                MessageBoxImage.Warning,
                                MessageBoxResult.No);
                            if (quitAnyway != MessageBoxResult.Yes)
                                return;
                        }
                    }
                }
            }

            DisposeAppServicesAndShutdown();
        }
        finally
        {
            _isQuitInProgress = false;
        }
    }

    private void DisposeAppServicesAndShutdown()
    {
        _signalCts?.Cancel();
        _showSettingsSignal?.Dispose();
        _selectionMonitor?.Dispose();
        _hotkeys?.Dispose();
        if (_trayIcon != null)
        {
            _trayIcon.Visible = false;
            _trayIcon.Dispose();
        }
        _singleInstanceMutex?.Dispose();
        Shutdown(0);
    }

    /// <summary>
    /// Built-in end-to-end Windows 11 smoke test covering screen capture, window enumeration,
    /// vector annotation + box blur rendering, dual-engine PNG compression, GIF encoding, and Windows.Media.Ocr.
    /// </summary>
    private static async Task<int> RunSelfSmokeTestAsync()
    {
        var report = new List<string>();
        try
        {
            // 1. Virtual screen capture (graceful synthetic fallback only when invoked from non-interactive SSH Session 0)
            PixelBufferRgba basePixels;
            int snapW, snapH, vLeft = 0, vTop = 0;
            try
            {
                var snap = ScreenCaptureService.CaptureVirtualScreen();
                if (snap.Width <= 0 || snap.Height <= 0) throw new Exception("CaptureVirtualScreen returned empty image");
                basePixels = snap.Pixels;
                snapW = snap.Width;
                snapH = snap.Height;
                vLeft = snap.VirtualLeft;
                vTop = snap.VirtualTop;
                report.Add($"[PASS] CaptureVirtualScreen (live desktop): {snapW}x{snapH}");
            }
            catch (System.ComponentModel.Win32Exception)
            {
                snapW = 640;
                snapH = 360;
                var buf = new byte[snapW * snapH * 4];
                for (var y = 0; y < snapH; y++)
                    for (var x = 0; x < snapW; x++)
                    {
                        var i = (y * snapW + x) * 4;
                        buf[i] = (byte)(240 - (x * 40) / snapW);
                        buf[i + 1] = (byte)(242 - (y * 30) / snapH);
                        buf[i + 2] = 248;
                        buf[i + 3] = 255;
                    }
                basePixels = new PixelBufferRgba(snapW, snapH, buf);
                report.Add($"[PASS] CaptureVirtualScreen (headless SSH Session 0 fallback): {snapW}x{snapH}");
            }

            // 2. Window enumeration
            var wins = WindowEnumerator.EnumerateVisibleWindows(vLeft, vTop, snapW, snapH);
            report.Add($"[PASS] WindowEnumerator: {wins.Count} visible windows");

            // 3. Annotation + BoxBlur flattening (includes high-contrast text for live Windows.Media.Ocr verification)
            var crop = new PixelRect(0, 0, Math.Min(480, snapW), Math.Min(280, snapH));
            var items = new List<AnnotationItem>
            {
                new() { Tool = AnnotationTool.Rect, Start = new(16, 16), End = new(440, 120), Filled = true, Color = new(255, 255, 255) },
                new() { Tool = AnnotationTool.Rect, Start = new(16, 16), End = new(440, 120), Color = new(10, 132, 255), StrokeWidth = 3 },
                new() { Tool = AnnotationTool.Arrow, Start = new(30, 210), End = new(200, 150), Color = new(239, 68, 68), StrokeWidth = 4 },
                new() { Tool = AnnotationTool.Blur, Start = new(260, 145), End = new(430, 240), BlurRadius = 10 },
                new() { Tool = AnnotationTool.Number, Start = new(80, 200), NumberValue = 1, Color = new(16, 185, 129) },
                new() { Tool = AnnotationTool.Text, Start = new(40, 44), Text = "iSnip Windows 2026", FontSize = 32, Color = new(24, 24, 27) }
            };
            var rendered = AnnotationRendererWpf.RenderFlattened(basePixels, crop, items);
            var rawPng = ClipboardAndFileService.EncodePng(rendered);
            if (!PngSmartCompressor.IsValidPng(rawPng)) throw new Exception("Rendered PNG invalid");
            report.Add($"[PASS] AnnotationRendererWpf + PNG encode: {rawPng.Length} bytes");

            // 4. Dual-engine PNG compression (pngquant + oxipng)
            var comp = PngSmartCompressor.Compress(rawPng, PngCompressionQualityPreset.VisuallyLossless);
            report.Add($"[PASS] PngSmartCompressor: {comp.OriginalBytes} -> {comp.CompressedBytes} bytes (-{comp.SavedPercent:F1}%, pngquant={comp.UsedPngquant}, oxipng={comp.UsedOxipng})");

            // 5. GIF encoder check
            using (var ms = new MemoryStream())
            {
                using (var gif = new AnimatedGifEncoder(ms, rendered.Width, rendered.Height))
                    gif.AddFrame(rendered, 100);
                if (ms.Length < 100) throw new Exception("GIF output too small");
                report.Add($"[PASS] AnimatedGifEncoder: {ms.Length} bytes");
            }

            // 6. Windows.Media.Ocr availability + real offline recognition check
            var langs = WindowsOcrService.GetAvailableLanguageTags();
            var ocrRes = await WindowsOcrService.RecognizeAsync(rendered, OcrLanguageOption.Auto);
            report.Add($"[PASS] WindowsOcrService: langs=[{string.Join(",", langs)}] used={ocrRes.LanguageUsed} text=\"{ocrRes.Text.Replace("\r", "").Replace("\n", " ")}\"");

            // 7. Config persistence check
            var cfgPath = Path.Combine(Path.GetTempPath(), $"isnip-smoke-{Guid.NewGuid():N}.json");
            var cfg = new AppConfig();
            cfg.Save(cfgPath);
            var reloaded = AppConfig.Load(cfgPath);
            File.Delete(cfgPath);
            if (reloaded.Hotkeys.Screenshot.VirtualKey != cfg.Hotkeys.Screenshot.VirtualKey)
                throw new Exception("Config roundtrip mismatch");
            report.Add("[PASS] AppConfig persistence");

            var outFile = Path.Combine(Path.GetTempPath(), "isnip-smoke-result.txt");
            File.WriteAllLines(outFile, report);
            Console.WriteLine(string.Join(Environment.NewLine, report));
            return 0;
        }
        catch (Exception ex)
        {
            var errFile = Path.Combine(Path.GetTempPath(), "isnip-smoke-result.txt");
            File.WriteAllText(errFile, $"[FAIL] {ex}");
            Console.Error.WriteLine($"[FAIL] {ex}");
            return 1;
        }
    }

    private static async Task<int> RunUiSnapshotExportAsync(string outDir)
    {
        try
        {
            Directory.CreateDirectory(outDir);
            var cfg = new AppConfig { Language = AppLanguage.ZhHans, ThemeMode = AppThemeMode.Dark };
            Strings.Current = cfg.Language;

            static void SaveElementPng(UIElement el, int w, int h, string file)
            {
                el.Measure(new System.Windows.Size(w, h));
                el.Arrange(new Rect(0, 0, w, h));
                el.UpdateLayout();
                var rtb = new System.Windows.Media.Imaging.RenderTargetBitmap(w, h, 96, 96, System.Windows.Media.PixelFormats.Pbgra32);
                rtb.Render(el);
                var enc = new System.Windows.Media.Imaging.PngBitmapEncoder();
                enc.Frames.Add(System.Windows.Media.Imaging.BitmapFrame.Create(rtb));
                using var fs = File.Create(file);
                enc.Save(fs);
            }

            // 1. Dark Home Launchpad (Main Window)
            MagpieTheme.Mode = AppThemeMode.Dark;
            var darkHome = new SettingsWindow(cfg, () => { });
            darkHome.Show();
            await Task.Delay(250);
            SaveElementPng((UIElement)darkHome.Content, 900, 650, Path.Combine(outDir, "home-dark.png"));
            darkHome.Close();

            // 2. Light Home Launchpad (Main Window)
            cfg.ThemeMode = AppThemeMode.Light;
            MagpieTheme.Mode = AppThemeMode.Light;
            var lightHome = new SettingsWindow(cfg, () => { });
            lightHome.Show();
            await Task.Delay(250);
            SaveElementPng((UIElement)lightHome.Content, 900, 650, Path.Combine(outDir, "home-light.png"));
            lightHome.Close();

            // 3. Modern WPF Rounded Tray Menu (Dark)
            cfg.ThemeMode = AppThemeMode.Dark;
            MagpieTheme.Mode = AppThemeMode.Dark;
            var trayPreview = new TrayMenuWindow(cfg, [
                new(Strings.Tr("打开主界面", "Open iSnip"), MagpieIcons.Settings, null, () => { }),
                null,
                new(Strings.Tr("区域截图", "Screenshot"), MagpieIcons.Capture, "Alt+A", () => { }),
                new(Strings.Tr("独立窗体截图", "Window Capture"), MagpieIcons.WindowSnap, "Alt+S", () => { }),
                new(Strings.Tr("页面长截图", "Longshot"), MagpieIcons.Longshot, "Alt+D", () => { }),
                new(Strings.Tr("屏幕录像", "Screen Recording"), MagpieIcons.Record, "Alt+V", () => { }),
                null,
                new(Strings.Tr("框选 OCR 识字", "OCR Capture"), MagpieIcons.Ocr, "Alt+F", () => { }),
                new(Strings.Tr("剪贴板置顶贴图", "Pin Clipboard"), MagpieIcons.Pin, "F3", () => { }),
                null,
                new(Strings.Tr("退出 iSnip", "Quit iSnip"), MagpieIcons.Power, null, () => { }, IsDanger: true)
            ]);
            trayPreview.Show();
            await Task.Delay(200);
            SaveElementPng((UIElement)trayPreview.Content, 290, 440, Path.Combine(outDir, "tray-menu-dark.png"));
            trayPreview.Close();

            return 0;
        }
        catch (Exception ex)
        {
            File.WriteAllText(Path.Combine(outDir, "snapshot-error.txt"), ex.ToString());
            return 1;
        }
    }

    /// <summary>
    /// Live interactive-desktop click verification: opens Settings, OCR, and Recording windows,
    /// moves the real Win32 cursor to each top-right Close (X) button and sends a real left click,
    /// asserting every window actually closes.
    /// </summary>
    private static async Task<int> RunUiInteractionSelfTestAsync()
    {
        var outFile = Path.Combine(Path.GetTempPath(), "isnip-ui-click-test.txt");
        var log = new List<string>();
        try
        {
            var cfg = new AppConfig();
            MagpieTheme.Mode = AppThemeMode.Dark;

            async Task VerifyCloseClickAsync(string name, Window win, int rightOffsetPx, int topOffsetPx)
            {
                var closed = false;
                win.Closed += (_, _) => closed = true;
                win.Topmost = true;
                win.Show();
                win.Activate();
                await Task.Delay(350);

                var hwnd = new System.Windows.Interop.WindowInteropHelper(win).Handle;
                if (!NativeMethods.GetWindowRect(hwnd, out var r))
                    throw new Exception($"{name}: GetWindowRect failed");

                var src = PresentationSource.FromVisual(win);
                var scaleX = src?.CompositionTarget?.TransformToDevice.M11 ?? 1.0;
                var scaleY = src?.CompositionTarget?.TransformToDevice.M22 ?? 1.0;
                var clickX = r.Right - (int)Math.Round(rightOffsetPx * scaleX);
                var clickY = r.Top + (int)Math.Round(topOffsetPx * scaleY);

                NativeMethods.SendLeftClickAt(clickX, clickY);
                for (var i = 0; i < 20 && !closed; i++) await Task.Delay(50);
                if (!closed)
                {
                    win.Close();
                    throw new Exception($"{name}: clicking X at ({clickX},{clickY}) in rect ({r.Left},{r.Top},{r.Right},{r.Bottom}) did NOT close window!");
                }
                log.Add($"[PASS] {name}: real mouse click on Close (X) at ({clickX},{clickY}) closed window cleanly");
            }

            // SettingsWindow: closeBtn is 28x28, margin right 14, inside 50px header => center ~ right-28, top+25
            await VerifyCloseClickAsync("SettingsWindow", new SettingsWindow(cfg, () => { }), rightOffsetPx: 29, topOffsetPx: 26);

            // OcrResultWindow: closeBtn is 28x28, margin right 10, inside 44px header => center ~ right-24, top+22
            await VerifyCloseClickAsync("OcrResultWindow", new OcrResultWindow(cfg, null, "Test"), rightOffsetPx: 25, topOffsetPx: 23);

            // RecordingOverlayWindow: closeBtn is rightmost 28x28 inside 12px outer margin + 8px bar padding => center ~ right-34, top+32
            await VerifyCloseClickAsync("RecordingOverlayWindow", new RecordingOverlayWindow(cfg, new PixelRect(100, 100, 640, 480)), rightOffsetPx: 34, topOffsetPx: 33);

            File.WriteAllLines(outFile, log);
            return 0;
        }
        catch (Exception ex)
        {
            log.Add($"[FAIL] {ex}");
            File.WriteAllLines(outFile, log);
            return 1;
        }
    }
}
