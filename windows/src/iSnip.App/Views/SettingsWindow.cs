using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using iSnip.App.Interop;
using iSnip.App.Services;
using iSnip.Core.Imaging;
using iSnip.Core.L10n;
using iSnip.Core.Models;
using WpfBrushes = System.Windows.Media.Brushes;
using WpfCheckBox = System.Windows.Controls.CheckBox;
using WpfComboBox = System.Windows.Controls.ComboBox;
using WpfKey = System.Windows.Input.Key;
using WpfOrientation = System.Windows.Controls.Orientation;

namespace iSnip.App.Views;

/// <summary>
/// Magpie Neutral Minimalist Settings panel mirroring macOS iSnip sections:
/// General / Output & Compression / Toolbar / Hotkeys / Recording / OCR & Translation / About & Updates.
/// </summary>
public sealed class SettingsWindow : Window
{
    private readonly AppConfig _config;
    private readonly Action _onConfigSaved;
    private readonly ContentControl _contentHost = new();
    private readonly List<System.Windows.Controls.Button> _navButtons = [];

    public SettingsWindow(AppConfig config, Action onConfigSaved)
    {
        _config = config;
        _onConfigSaved = onConfigSaved;
        var theme = MagpieTheme.Current;

        Title = Strings.Tr("iSnip 设置", "iSnip Settings");
        Width = 760;
        Height = 560;
        MinWidth = 680;
        MinHeight = 480;
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        Background = theme.CanvasBg;
        Foreground = theme.InkPrimary;

        Loaded += (_, _) =>
        {
            var hwnd = new WindowInteropHelper(this).Handle;
            NativeMethods.ApplyWindows11WindowStyle(hwnd, theme.IsDark, rounded: true);
        };

        var sidebar = new StackPanel
        {
            Width = 178,
            Margin = new Thickness(12, 16, 10, 16)
        };

        (string Title, Func<UIElement> Builder)[] tabs =
        [
            (Strings.Tr("常规", "General"), BuildGeneralTab),
            (Strings.Tr("输出与压缩", "Output & PNG"), BuildOutputTab),
            (Strings.Tr("工具栏", "Toolbar"), BuildToolbarTab),
            (Strings.Tr("快捷键", "Hotkeys"), BuildHotkeysTab),
            (Strings.Tr("屏幕录像", "Recording"), BuildRecordingTab),
            (Strings.Tr("OCR 与翻译", "OCR & Translate"), BuildOcrTab),
            (Strings.Tr("关于与更新", "About & Updates"), BuildAboutTab)
        ];

        for (var i = 0; i < tabs.Length; i++)
        {
            var idx = i;
            var btn = new System.Windows.Controls.Button
            {
                Content = tabs[i].Title,
                Height = 34,
                HorizontalContentAlignment = System.Windows.HorizontalAlignment.Left,
                Padding = new Thickness(12, 0, 12, 0),
                Margin = new Thickness(0, 2, 0, 2),
                Background = WpfBrushes.Transparent,
                Foreground = theme.InkPrimary,
                BorderThickness = new Thickness(0),
                FontSize = 13,
                Cursor = System.Windows.Input.Cursors.Hand
            };
            btn.Click += (_, _) => SelectTab(idx, tabs[idx].Builder);
            _navButtons.Add(btn);
            sidebar.Children.Add(btn);
        }

        var divider = new Border { Width = 1, Background = theme.RowDivider };
        var scroller = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            Padding = new Thickness(20, 18, 22, 20),
            Content = _contentHost
        };

        var root = new DockPanel();
        DockPanel.SetDock(sidebar, Dock.Left);
        DockPanel.SetDock(divider, Dock.Left);
        root.Children.Add(sidebar);
        root.Children.Add(divider);
        root.Children.Add(scroller);
        Content = root;

        SelectTab(0, tabs[0].Builder);
    }

    private void SelectTab(int index, Func<UIElement> builder)
    {
        var theme = MagpieTheme.Current;
        for (var i = 0; i < _navButtons.Count; i++)
        {
            _navButtons[i].Background = i == index ? theme.NavActivePill : WpfBrushes.Transparent;
            _navButtons[i].FontWeight = i == index ? FontWeights.SemiBold : FontWeights.Normal;
        }
        _contentHost.Content = builder();
    }

    private void SaveAndNotify()
    {
        Strings.Current = _config.Language;
        _config.Save();
        _onConfigSaved();
    }

    private static StackPanel MakePage(string title, params UIElement[] cards)
    {
        var theme = MagpieTheme.Current;
        var sp = new StackPanel();
        sp.Children.Add(new TextBlock
        {
            Text = title,
            FontSize = 18,
            FontWeight = FontWeights.SemiBold,
            Foreground = theme.InkPrimary,
            Margin = new Thickness(0, 0, 0, 14)
        });
        foreach (var c in cards) sp.Children.Add(c);
        return sp;
    }

    private static Border MakeCard(params UIElement[] rows)
    {
        var theme = MagpieTheme.Current;
        var sp = new StackPanel();
        for (var i = 0; i < rows.Length; i++)
        {
            sp.Children.Add(rows[i]);
            if (i < rows.Length - 1)
                sp.Children.Add(new Border { Height = 1, Background = theme.RowDivider, Margin = new Thickness(0, 8, 0, 8) });
        }
        return new Border
        {
            Background = theme.CardBg,
            BorderBrush = theme.CardBorder,
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(14, 12, 14, 12),
            Margin = new Thickness(0, 0, 0, 12),
            Child = sp
        };
    }

    private static DockPanel MakeRow(string label, UIElement control, string? subtitle = null)
    {
        var theme = MagpieTheme.Current;
        var dp = new DockPanel();
        DockPanel.SetDock(control, Dock.Right);
        dp.Children.Add(control);

        var textStack = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        textStack.Children.Add(new TextBlock { Text = label, Foreground = theme.InkPrimary, FontSize = 13 });
        if (!string.IsNullOrEmpty(subtitle))
            textStack.Children.Add(new TextBlock { Text = subtitle, Foreground = theme.InkSecondary, FontSize = 11.5, Margin = new Thickness(0, 2, 0, 0) });
        dp.Children.Add(textStack);
        return dp;
    }

    private UIElement BuildGeneralTab()
    {
        var langCombo = new WpfComboBox { Width = 140 };
        foreach (var l in Enum.GetValues<AppLanguage>()) langCombo.Items.Add(l);
        langCombo.SelectedItem = _config.Language;
        langCombo.SelectionChanged += (_, _) =>
        {
            if (langCombo.SelectedItem is AppLanguage l)
            {
                _config.Language = l;
                SaveAndNotify();
            }
        };

        var loginCb = new WpfCheckBox { IsChecked = _config.LaunchAtLogin, VerticalAlignment = VerticalAlignment.Center };
        loginCb.Click += (_, _) =>
        {
            _config.LaunchAtLogin = loginCb.IsChecked == true;
            StartupAndUpdateService.SetLaunchAtLogin(_config.LaunchAtLogin);
            SaveAndNotify();
        };

        var toastCb = new WpfCheckBox { IsChecked = _config.ShowToastNotifications, VerticalAlignment = VerticalAlignment.Center };
        toastCb.Click += (_, _) =>
        {
            _config.ShowToastNotifications = toastCb.IsChecked == true;
            SaveAndNotify();
        };

        var updateCb = new WpfCheckBox { IsChecked = _config.AutoCheckUpdates, VerticalAlignment = VerticalAlignment.Center };
        updateCb.Click += (_, _) =>
        {
            _config.AutoCheckUpdates = updateCb.IsChecked == true;
            SaveAndNotify();
        };

        return MakePage(Strings.Tr("常规", "General"),
            MakeCard(
                MakeRow(Strings.Tr("界面语言", "Interface Language"), langCombo, Strings.Tr("重启设置窗后即时生效", "Applies immediately")),
                MakeRow(Strings.Tr("开机自动启动", "Launch at Login"), loginCb),
                MakeRow(Strings.Tr("显示操作轻提示", "Show Toast Notifications"), toastCb),
                MakeRow(Strings.Tr("自动检查更新", "Auto-Check GitHub Updates"), updateCb)
            ));
    }

    private UIElement BuildOutputTab()
    {
        var dirText = new System.Windows.Controls.TextBox
        {
            Text = _config.ResolveSaveDirectory(),
            Width = 220,
            IsReadOnly = true,
            VerticalAlignment = VerticalAlignment.Center
        };
        var browseBtn = new System.Windows.Controls.Button { Content = Strings.Tr("选择…", "Browse..."), Margin = new Thickness(6, 0, 0, 0), Padding = new Thickness(8, 2, 8, 2) };
        browseBtn.Click += (_, _) =>
        {
            using var dlg = new System.Windows.Forms.FolderBrowserDialog { SelectedPath = _config.ResolveSaveDirectory() };
            if (dlg.ShowDialog() == System.Windows.Forms.DialogResult.OK)
            {
                _config.DefaultSaveDirectory = dlg.SelectedPath;
                dirText.Text = dlg.SelectedPath;
                SaveAndNotify();
            }
        };
        var dirPanel = new StackPanel { Orientation = WpfOrientation.Horizontal };
        dirPanel.Children.Add(dirText);
        dirPanel.Children.Add(browseBtn);

        var smartCb = new WpfCheckBox { IsChecked = _config.EnableSmartPngCompression, VerticalAlignment = VerticalAlignment.Center };
        smartCb.Click += (_, _) => { _config.EnableSmartPngCompression = smartCb.IsChecked == true; SaveAndNotify(); };

        var presetCombo = new WpfComboBox { Width = 150 };
        foreach (var p in Enum.GetValues<PngCompressionQualityPreset>()) presetCombo.Items.Add(p);
        presetCombo.SelectedItem = _config.PngCompressionPreset;
        presetCombo.SelectionChanged += (_, _) =>
        {
            if (presetCombo.SelectedItem is PngCompressionQualityPreset p)
            {
                _config.PngCompressionPreset = p;
                SaveAndNotify();
            }
        };

        var pq = PngSmartCompressor.ResolveHelperBinary("pngquant") != null ? "✓" : "✕";
        var ox = PngSmartCompressor.ResolveHelperBinary("oxipng") != null ? "✓" : "✕";

        return MakePage(Strings.Tr("输出与智能压缩", "Output & Smart Compression"),
            MakeCard(
                MakeRow(Strings.Tr("默认静默保存目录", "Default Save Folder"), dirPanel, Strings.Tr("Ctrl+S 静默直存，同名自动递增编号", "Ctrl+S silent save without popup")),
                MakeRow(Strings.Tr("启用 pngquant + oxipng 智能无损压缩", "Smart PNG Compression"), smartCb, $"pngquant: {pq}   oxipng: {ox}"),
                MakeRow(Strings.Tr("PNG 压缩档位", "Compression Preset"), presetCombo, Strings.Tr("视觉无损(82-98) / 均衡(65-85) / 高压缩(45-70)", "Visually Lossless / Balanced / High"))
            ));
    }

    private UIElement BuildToolbarTab()
    {
        var wrap = new WrapPanel();
        (string Key, string Name)[] slots =
        [
            ("tool.rect", Strings.Tr("矩形", "Rect")),
            ("tool.ellipse", Strings.Tr("椭圆", "Ellipse")),
            ("tool.line", Strings.Tr("直线", "Line")),
            ("tool.arrow", Strings.Tr("箭头", "Arrow")),
            ("tool.freehand", Strings.Tr("画笔", "Freehand")),
            ("tool.highlight", Strings.Tr("荧光笔", "Highlight")),
            ("tool.blur", Strings.Tr("模糊", "Blur")),
            ("tool.glow", Strings.Tr("聚光灯", "Spotlight")),
            ("tool.number", Strings.Tr("序号", "Counter")),
            ("tool.text", Strings.Tr("文本", "Text")),
            ("edit.undo", Strings.Tr("撤销", "Undo")),
            ("edit.redo", Strings.Tr("重做", "Redo")),
            ("output.pin", Strings.Tr("贴图", "Pin")),
            ("output.longshot", Strings.Tr("长截图", "Longshot")),
            ("output.record", Strings.Tr("录屏", "Record")),
            ("output.ocr", Strings.Tr("OCR", "OCR")),
            ("file.save", Strings.Tr("保存", "Save")),
            ("file.copy", Strings.Tr("复制", "Copy"))
        ];

        foreach (var (key, name) in slots)
        {
            var k = key;
            var cb = new WpfCheckBox
            {
                Content = name,
                IsChecked = _config.IsToolbarSlotVisible(k),
                Width = 120,
                Margin = new Thickness(4, 6, 4, 6),
                Foreground = MagpieTheme.Current.InkPrimary
            };
            cb.Click += (_, _) =>
            {
                if (cb.IsChecked == true) _config.HiddenToolbarSlots.Remove(k);
                else _config.HiddenToolbarSlots.Add(k);
                SaveAndNotify();
            };
            wrap.Children.Add(cb);
        }

        return MakePage(Strings.Tr("工具栏槽位显隐", "Toolbar Slots"), MakeCard(wrap));
    }

    private UIElement BuildHotkeysTab()
    {
        UIElement MakeHotkeyRow(string label, Func<HotkeyBinding> getter, Action<HotkeyBinding> setter)
        {
            var btn = new System.Windows.Controls.Button
            {
                Content = getter().FormatDisplay(),
                Width = 140,
                Height = 28
            };
            var recording = false;
            btn.Click += (_, _) =>
            {
                recording = true;
                btn.Content = Strings.Tr("请按组合键…", "Press keys...");
            };
            btn.PreviewKeyDown += (_, e) =>
            {
                if (!recording) return;
                e.Handled = true;
                var key = e.Key == WpfKey.System ? e.SystemKey : e.Key;
                if (key is WpfKey.LeftCtrl or WpfKey.RightCtrl or WpfKey.LeftAlt or WpfKey.RightAlt or WpfKey.LeftShift or WpfKey.RightShift or WpfKey.LWin or WpfKey.RWin)
                    return;

                if (key == WpfKey.Escape)
                {
                    recording = false;
                    btn.Content = getter().FormatDisplay();
                    return;
                }
                if (key == WpfKey.Back)
                {
                    setter(HotkeyBinding.Unbound);
                    recording = false;
                    btn.Content = getter().FormatDisplay();
                    SaveAndNotify();
                    return;
                }

                var mods = WinHotkeyModifiers.None;
                if (Keyboard.Modifiers.HasFlag(ModifierKeys.Control)) mods |= WinHotkeyModifiers.Control;
                if (Keyboard.Modifiers.HasFlag(ModifierKeys.Alt)) mods |= WinHotkeyModifiers.Alt;
                if (Keyboard.Modifiers.HasFlag(ModifierKeys.Shift)) mods |= WinHotkeyModifiers.Shift;
                var vk = KeyInterop.VirtualKeyFromKey(key);
                setter(new HotkeyBinding(vk, mods));
                recording = false;
                btn.Content = getter().FormatDisplay();
                SaveAndNotify();
            };
            return MakeRow(label, btn);
        }

        var hk = _config.Hotkeys;
        return MakePage(Strings.Tr("全局快捷键（点击录制，Backspace 清除）", "Global Hotkeys (Click to record, Backspace to clear)"),
            MakeCard(
                MakeHotkeyRow(Strings.Tr("开始截图", "Screenshot"), () => hk.Screenshot, v => hk.Screenshot = v),
                MakeHotkeyRow(Strings.Tr("独立窗体截图", "Window Capture"), () => hk.WindowCapture, v => hk.WindowCapture = v),
                MakeHotkeyRow(Strings.Tr("页面长截图", "Longshot"), () => hk.LongshotCapture, v => hk.LongshotCapture = v),
                MakeHotkeyRow(Strings.Tr("屏幕录像", "Screen Recording"), () => hk.RecordCapture, v => hk.RecordCapture = v),
                MakeHotkeyRow(Strings.Tr("框选 OCR 识字", "OCR Capture"), () => hk.OcrCapture, v => hk.OcrCapture = v),
                MakeHotkeyRow(Strings.Tr("划词翻译", "Translate Selection"), () => hk.TranslateSelection, v => hk.TranslateSelection = v),
                MakeHotkeyRow(Strings.Tr("截图翻译", "Translate Capture"), () => hk.TranslateCapture, v => hk.TranslateCapture = v),
                MakeHotkeyRow(Strings.Tr("剪贴板置顶贴图", "Pin Clipboard"), () => hk.PinClipboard, v => hk.PinClipboard = v),
                MakeHotkeyRow(Strings.Tr("切换全部贴图边框/穿透", "Toggle Pin Borders"), () => hk.PinBorderToggle, v => hk.PinBorderToggle = v)
            ));
    }

    private UIElement BuildRecordingTab()
    {
        var fmtCombo = new WpfComboBox { Width = 120 };
        foreach (var f in Enum.GetValues<RecordingFormat>()) fmtCombo.Items.Add(f);
        fmtCombo.SelectedItem = _config.RecordingFormat;
        fmtCombo.SelectionChanged += (_, _) => { if (fmtCombo.SelectedItem is RecordingFormat f) { _config.RecordingFormat = f; SaveAndNotify(); } };

        var fpsCombo = new WpfComboBox { Width = 120, ItemsSource = new[] { 30, 60 } };
        fpsCombo.SelectedItem = _config.RecordingFps;
        fpsCombo.SelectionChanged += (_, _) => { if (fpsCombo.SelectedItem is int fps) { _config.RecordingFps = fps; SaveAndNotify(); } };

        var sysCb = new WpfCheckBox { IsChecked = _config.RecordSystemAudio };
        sysCb.Click += (_, _) => { _config.RecordSystemAudio = sysCb.IsChecked == true; SaveAndNotify(); };
        var micCb = new WpfCheckBox { IsChecked = _config.RecordMicrophone };
        micCb.Click += (_, _) => { _config.RecordMicrophone = micCb.IsChecked == true; SaveAndNotify(); };
        var curCb = new WpfCheckBox { IsChecked = _config.RecordShowCursor };
        curCb.Click += (_, _) => { _config.RecordShowCursor = curCb.IsChecked == true; SaveAndNotify(); };
        var ripCb = new WpfCheckBox { IsChecked = _config.RecordMouseClickRipple };
        ripCb.Click += (_, _) => { _config.RecordMouseClickRipple = ripCb.IsChecked == true; SaveAndNotify(); };
        var cdCb = new WpfCheckBox { IsChecked = _config.RecordCountdown3s };
        cdCb.Click += (_, _) => { _config.RecordCountdown3s = cdCb.IsChecked == true; SaveAndNotify(); };

        return MakePage(Strings.Tr("屏幕录像", "Screen Recording"),
            MakeCard(
                MakeRow(Strings.Tr("默认输出格式", "Output Format"), fmtCombo),
                MakeRow(Strings.Tr("目标帧率 (FPS)", "Frame Rate"), fpsCombo),
                MakeRow(Strings.Tr("录制系统声音 (WASAPI Loopback)", "Record System Audio"), sysCb),
                MakeRow(Strings.Tr("录制麦克风（软限幅混音为单立体声轨）", "Record Microphone (Mixed)"), micCb),
                MakeRow(Strings.Tr("显示鼠标光标", "Show Mouse Cursor"), curCb),
                MakeRow(Strings.Tr("鼠标点击高亮波纹", "Mouse Click Ripple"), ripCb),
                MakeRow(Strings.Tr("开始前 3 秒倒计时", "3-Second Countdown"), cdCb)
            ));
    }

    private UIElement BuildOcrTab()
    {
        var ocrCombo = new WpfComboBox { Width = 140 };
        foreach (var l in Enum.GetValues<OcrLanguageOption>()) ocrCombo.Items.Add(l);
        ocrCombo.SelectedItem = _config.OcrLanguage;
        ocrCombo.SelectionChanged += (_, _) => { if (ocrCombo.SelectedItem is OcrLanguageOption l) { _config.OcrLanguage = l; SaveAndNotify(); } };

        var mergeCb = new WpfCheckBox { IsChecked = _config.OcrMergeParagraphLines };
        mergeCb.Click += (_, _) => { _config.OcrMergeParagraphLines = mergeCb.IsChecked == true; SaveAndNotify(); };

        var selBtnCb = new WpfCheckBox { IsChecked = _config.ShowSelectionTranslateButton };
        selBtnCb.Click += (_, _) => { _config.ShowSelectionTranslateButton = selBtnCb.IsChecked == true; SaveAndNotify(); };

        var provCombo = new WpfComboBox { Width = 180 };
        foreach (var p in Enum.GetValues<TranslationProvider>()) provCombo.Items.Add(p);
        provCombo.SelectedItem = _config.TranslationProvider;
        provCombo.SelectionChanged += (_, _) => { if (provCombo.SelectedItem is TranslationProvider p) { _config.TranslationProvider = p; SaveAndNotify(); } };

        var installed = string.Join(", ", WindowsOcrService.GetAvailableLanguageTags());
        return MakePage(Strings.Tr("离线 OCR 与翻译", "Offline OCR & Translation"),
            MakeCard(
                MakeRow(Strings.Tr("默认识别语言", "Default OCR Language"), ocrCombo, Strings.Tr($"本机已安装 Windows OCR 语言：{installed}", $"Installed Windows OCR: {installed}")),
                MakeRow(Strings.Tr("智能合并段落软换行", "Smart Paragraph Line Merge"), mergeCb),
                MakeRow(Strings.Tr("划词后弹出快捷翻译提示", "Selection Translate Helper"), selBtnCb, Strings.Tr("基于 UI Automation 无侵入取词，不改写剪贴板", "Uses UI Automation without touching clipboard")),
                MakeRow(Strings.Tr("翻译引擎（零费用免 Key）", "Translation Provider (Free)"), provCombo)
            ));
    }

    private UIElement BuildAboutTab()
    {
        var status = new TextBlock
        {
            Text = $"iSnip for Windows 11 · v{AppConfig.CurrentVersion}",
            Foreground = MagpieTheme.Current.InkSecondary,
            FontSize = 12.5,
            Margin = new Thickness(0, 6, 0, 0)
        };

        var checkBtn = new System.Windows.Controls.Button
        {
            Content = Strings.Tr("立即检查更新", "Check for Updates"),
            Padding = new Thickness(12, 4, 12, 4)
        };
        checkBtn.Click += async (_, _) =>
        {
            status.Text = Strings.Tr("正在查询 GitHub Releases…", "Checking GitHub Releases...");
            var info = await StartupAndUpdateService.CheckForUpdatesAsync();
            if (info != null)
            {
                status.Text = Strings.Tr($"发现新版本 v{info.Version}", $"New version v{info.Version} available");
                StartupAndUpdateService.OpenUrl(info.DownloadUrl ?? info.HtmlUrl);
            }
            else
            {
                status.Text = Strings.Tr($"当前已是最新版本 v{AppConfig.CurrentVersion}", $"Up to date (v{AppConfig.CurrentVersion})");
            }
        };

        var repoBtn = new System.Windows.Controls.Button
        {
            Content = "GitHub (zzusec/isnip)",
            Padding = new Thickness(10, 4, 10, 4),
            Margin = new Thickness(8, 0, 0, 0)
        };
        repoBtn.Click += (_, _) => StartupAndUpdateService.OpenUrl("https://github.com/zzusec/isnip");

        var btnPanel = new StackPanel { Orientation = WpfOrientation.Horizontal };
        btnPanel.Children.Add(checkBtn);
        btnPanel.Children.Add(repoBtn);

        return MakePage(Strings.Tr("关于 iSnip", "About iSnip"),
            MakeCard(
                MakeRow($"iSnip Windows v{AppConfig.CurrentVersion}", btnPanel, "Native .NET 8 + WPF + Win32 + Windows.Media.Ocr · GPL-3.0"),
                status
            ));
    }
}
