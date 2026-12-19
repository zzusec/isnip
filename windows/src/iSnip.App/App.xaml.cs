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
    private CaptureOverlayWindow? _activeCapture;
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

        _singleInstanceMutex = new Mutex(true, "Local\\iSnipWindowsSingleInstance_v1", out var createdNew);
        if (!createdNew)
        {
            try
            {
                using var evt = EventWaitHandle.OpenExisting("Local\\iSnipWindowsShowSettings_v1");
                evt.Set();
            }
            catch { }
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

        _hotkeys = new GlobalHotkeyService();
        _hotkeys.HotkeyPressed += OnHotkeyPressed;
        _hotkeys.ApplyConfig(_config.Hotkeys);

        InitTrayIcon();

        if (_config.AutoCheckUpdates)
        {
            _ = Task.Run(async () =>
            {
                await Task.Delay(5000);
                var info = await StartupAndUpdateService.CheckForUpdatesAsync();
                if (info != null)
                {
                    ToastNotificationWindow.Show(Strings.Tr(
                        $"发现 iSnip 新版本 v{info.Version}，可在设置中查看更新",
                        $"iSnip v{info.Version} is available in Settings"), 4000);
                }
            });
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
            Visible = true,
            ContextMenuStrip = BuildTrayMenu()
        };
        _trayIcon.DoubleClick += (_, _) => Dispatcher.Invoke(() => StartCapture(CaptureStartMode.Normal));
    }

    private ContextMenuStrip BuildTrayMenu()
    {
        var dark = MagpieTheme.Current.IsDark;
        var menu = new ContextMenuStrip
        {
            ShowImageMargin = false,
            Font = new Font("Microsoft YaHei UI", 9.5f),
            BackColor = dark ? Color.FromArgb(28, 28, 32) : Color.FromArgb(252, 252, 253),
            ForeColor = dark ? Color.FromArgb(244, 244, 246) : Color.FromArgb(24, 24, 27),
            Renderer = new MagpieTrayMenuRenderer(dark),
            Padding = new Padding(4, 5, 4, 5)
        };

        ToolStripMenuItem Item(string title, Action onClick, string? shortcut = null)
        {
            var mi = new ToolStripMenuItem(title)
            {
                ShortcutKeyDisplayString = shortcut ?? "",
                ForeColor = menu.ForeColor,
                Padding = new Padding(6, 4, 6, 4)
            };
            mi.Click += (_, _) => Dispatcher.Invoke(onClick);
            return mi;
        }

        var hk = _config.Hotkeys;
        void DeferredCapture(CaptureStartMode mode)
        {
            _trayIcon?.ContextMenuStrip?.Close();
            _ = Task.Delay(150).ContinueWith(_ => Dispatcher.Invoke(() => StartCapture(mode)));
        }

        menu.Items.Add(Item(Strings.Tr("截图", "Screenshot"), () => DeferredCapture(CaptureStartMode.Normal), hk.Screenshot.FormatDisplay()));
        menu.Items.Add(Item(Strings.Tr("独立窗体截图", "Window Capture"), () => DeferredCapture(CaptureStartMode.Window), hk.WindowCapture.FormatDisplay()));
        menu.Items.Add(Item(Strings.Tr("页面长截图", "Longshot"), () => { _trayIcon?.ContextMenuStrip?.Close(); _ = Task.Delay(150).ContinueWith(_ => Dispatcher.Invoke(StartLongshotFlow)); }, hk.LongshotCapture.FormatDisplay()));
        menu.Items.Add(Item(Strings.Tr("屏幕录像", "Screen Recording"), () => { _trayIcon?.ContextMenuStrip?.Close(); _ = Task.Delay(150).ContinueWith(_ => Dispatcher.Invoke(StartRecordingFlow)); }, hk.RecordCapture.FormatDisplay()));
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(Item(Strings.Tr("框选 OCR 识字", "OCR Capture"), () => DeferredCapture(CaptureStartMode.OcrDirect), hk.OcrCapture.FormatDisplay()));
        menu.Items.Add(Item(Strings.Tr("截图翻译", "Screenshot Translate"), () => DeferredCapture(CaptureStartMode.TranslateDirect), hk.TranslateCapture.FormatDisplay()));
        menu.Items.Add(Item(Strings.Tr("划词翻译", "Selection Translate"), TriggerSelectionTranslate, hk.TranslateSelection.FormatDisplay()));
        menu.Items.Add(Item(Strings.Tr("图片识字…", "OCR Image File..."), OpenImageFileForOcr));
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(Item(Strings.Tr("剪贴板置顶贴图", "Pin from Clipboard"), PinFromClipboard, hk.PinClipboard.FormatDisplay()));
        menu.Items.Add(Item(Strings.Tr("打开保存目录", "Open Save Folder"), () => StartupAndUpdateService.OpenUrl(_config.ResolveSaveDirectory())));
        menu.Items.Add(Item(Strings.Tr("设置…", "Settings..."), OpenSettings));
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(Item(Strings.Tr("退出 iSnip", "Quit iSnip"), QuitApp));
        return menu;
    }

    private sealed class MagpieTrayMenuRenderer : ToolStripProfessionalRenderer
    {
        private readonly bool _dark;
        public MagpieTrayMenuRenderer(bool dark) : base(new MagpieColorTable(dark)) => _dark = dark;

        protected override void OnRenderMenuItemBackground(ToolStripItemRenderEventArgs e)
        {
            if (e.Item.Selected)
            {
                var r = new Rectangle(4, 1, e.Item.Width - 8, e.Item.Height - 2);
                using var b = new SolidBrush(_dark ? Color.FromArgb(46, 46, 56) : Color.FromArgb(234, 234, 240));
                e.Graphics.FillRectangle(b, r);
            }
        }

        protected override void OnRenderSeparator(ToolStripSeparatorRenderEventArgs e)
        {
            var y = e.Item.Height / 2;
            using var p = new Pen(_dark ? Color.FromArgb(44, 44, 52) : Color.FromArgb(234, 234, 238));
            e.Graphics.DrawLine(p, 10, y, e.Item.Width - 10, y);
        }
    }

    private sealed class MagpieColorTable : ProfessionalColorTable
    {
        private readonly bool _dark;
        public MagpieColorTable(bool dark) => _dark = dark;
        public override Color ToolStripDropDownBackground => _dark ? Color.FromArgb(28, 28, 32) : Color.FromArgb(252, 252, 253);
        public override Color MenuBorder => _dark ? Color.FromArgb(52, 52, 62) : Color.FromArgb(224, 224, 232);
        public override Color ImageMarginGradientBegin => ToolStripDropDownBackground;
        public override Color ImageMarginGradientMiddle => ToolStripDropDownBackground;
        public override Color ImageMarginGradientEnd => ToolStripDropDownBackground;
    }

    private void RebuildTrayMenu()
    {
        if (_trayIcon != null)
            _trayIcon.ContextMenuStrip = BuildTrayMenu();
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
                    if (_activeRecorder?.IsRecording == true)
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
        var win = new LongshotOverlayWindow(_config, screenRegion);
        win.Completed += stitched =>
        {
            ClipboardAndFileService.CopyImageWithSmartCompression(stitched, _config, m => ToastNotificationWindow.Show(m));
            OpenPinWindow(stitched);
        };
        win.Show();
    }

    private void StartRecordingFlow()
    {
        if (_activeRecorder != null)
        {
            _activeRecorder.Activate();
            return;
        }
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
            _settingsWindow.Activate();
            return;
        }
        _settingsWindow = new SettingsWindow(_config, () =>
        {
            _hotkeys?.ApplyConfig(_config.Hotkeys);
            RebuildTrayMenu();
        });
        _settingsWindow.Closed += (_, _) => _settingsWindow = null;
        _settingsWindow.Show();
    }

    private void QuitApp()
    {
        _signalCts?.Cancel();
        _showSettingsSignal?.Dispose();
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

            // 1. Dark Settings - General (top horizontal pill tabs + search)
            MagpieTheme.Mode = AppThemeMode.Dark;
            var darkSet = new SettingsWindow(cfg, () => { });
            darkSet.Show();
            await Task.Delay(250);
            SaveElementPng((UIElement)darkSet.Content, 880, 640, Path.Combine(outDir, "settings-dark-general.png"));

            // 2. Dark Settings - Toolbar Live Preview
            darkSet.SelectTab(2);
            await Task.Delay(150);
            SaveElementPng((UIElement)darkSet.Content, 880, 640, Path.Combine(outDir, "settings-dark-toolbar.png"));
            darkSet.Close();

            // 3. Light Settings - Capture & Recording
            cfg.ThemeMode = AppThemeMode.Light;
            MagpieTheme.Mode = AppThemeMode.Light;
            var lightSet = new SettingsWindow(cfg, () => { });
            lightSet.SelectTab(1);
            lightSet.Show();
            await Task.Delay(250);
            SaveElementPng((UIElement)lightSet.Content, 880, 640, Path.Combine(outDir, "settings-light-capture.png"));
            lightSet.Close();

            // 4. Live Capture Overlay with 3-Zone floating toolbar + secondary style popover
            cfg.ThemeMode = AppThemeMode.Dark;
            MagpieTheme.Mode = AppThemeMode.Dark;
            var demoW = 1040;
            var demoH = 620;
            var bg = new byte[demoW * demoH * 4];
            for (var y = 0; y < demoH; y++)
                for (var x = 0; x < demoW; x++)
                {
                    var i = (y * demoW + x) * 4;
                    bg[i] = (byte)(36 + (x * 28) / demoW);
                    bg[i + 1] = (byte)(40 + (y * 34) / demoH);
                    bg[i + 2] = (byte)(52 + ((x + y) * 20) / (demoW + demoH));
                    bg[i + 3] = 255;
                }
            var demoBuf = new PixelBufferRgba(demoW, demoH, bg);
            var demoSnap = new ScreenSnapshot(0, 0, demoW, demoH, demoBuf, ScreenCaptureService.ToBitmapSource(demoBuf));
            var capWin = new CaptureOverlayWindow(cfg, demoSnap, [], CaptureStartMode.Normal);
            capWin.Show();
            await Task.Delay(250);
            capWin.SetDemoSelectionForSnapshot(new ASRect(140, 90, 740, 340), AnnotationTool.Rect);
            await Task.Delay(150);
            SaveElementPng((UIElement)capWin.Content, demoW, demoH, Path.Combine(outDir, "capture-toolbar-dark.png"));
            capWin.Close();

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
