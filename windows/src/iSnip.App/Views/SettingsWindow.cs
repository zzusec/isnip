using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using iSnip.App.Interop;
using iSnip.App.Services;
using iSnip.Core.Imaging;
using iSnip.Core.L10n;
using iSnip.Core.Models;
using WpfBrushes = System.Windows.Media.Brushes;
using WpfCursors = System.Windows.Input.Cursors;
using WpfKey = System.Windows.Input.Key;
using WpfOrientation = System.Windows.Controls.Orientation;

namespace iSnip.App.Views;

/// <summary>
/// Magpie Neutral Minimalist Settings Window — 1:1 visual parity with macOS iSnip.
/// Zero default gray Win32 controls: uses ToggleSwitch, SegmentedControl, Keycap pills & vector icons.
/// </summary>
public sealed class SettingsWindow : Window
{
    private readonly AppConfig _config;
    private readonly Action _onConfigSaved;
    private int _activeTabIndex;
    private ContentControl _contentHost = new();
    private readonly List<(Border Pill, TextBlock Label, UIElement Icon, Func<UIElement> Builder)> _navItems = [];

    public SettingsWindow(AppConfig config, Action onConfigSaved)
    {
        _config = config;
        _onConfigSaved = onConfigSaved;

        WindowStyle = WindowStyle.None;
        AllowsTransparency = false;
        ResizeMode = ResizeMode.CanResize;
        Width = 860;
        Height = 620;
        MinWidth = 760;
        MinHeight = 520;
        WindowStartupLocation = WindowStartupLocation.CenterScreen;

        Loaded += (_, _) => ApplyWindowChromeStyle();
        BuildShell();
    }

    private void ApplyWindowChromeStyle()
    {
        var theme = MagpieTheme.Current;
        var hwnd = new WindowInteropHelper(this).Handle;
        NativeMethods.ApplyWindows11WindowStyle(hwnd, theme.IsDark, rounded: true);
    }

    private void BuildShell()
    {
        var theme = MagpieTheme.Current;
        MagpieTheme.Mode = _config.ThemeMode;
        Background = theme.CanvasBg;
        Foreground = theme.InkPrimary;
        Title = Strings.Tr("iSnip 设置", "iSnip Settings");
        _navItems.Clear();
        _contentHost = new ContentControl();

        if (IsLoaded) ApplyWindowChromeStyle();

        var titleBar = MagpieUiKit.CreateWindowTitleBar(
            this, theme, "iSnip", $"v{AppConfig.CurrentVersion}", showMinimize: true);

        (string Title, string Icon, Func<UIElement> Builder)[] tabs =
        [
            (Strings.Tr("常规", "General"), MagpieIcons.NavGeneral, BuildGeneralTab),
            (Strings.Tr("输出与压缩", "Output & PNG"), MagpieIcons.NavOutput, BuildOutputTab),
            (Strings.Tr("工具栏", "Toolbar"), MagpieIcons.NavToolbar, BuildToolbarTab),
            (Strings.Tr("快捷键", "Shortcuts"), MagpieIcons.NavHotkeys, BuildHotkeysTab),
            (Strings.Tr("屏幕录像", "Recording"), MagpieIcons.NavRecording, BuildRecordingTab),
            (Strings.Tr("OCR 与翻译", "OCR & Translate"), MagpieIcons.Translate, BuildOcrTab),
            (Strings.Tr("关于与更新", "About"), MagpieIcons.NavAbout, BuildAboutTab)
        ];

        var sidebarStack = new StackPanel { Margin = new Thickness(12, 14, 12, 14) };
        for (var i = 0; i < tabs.Length; i++)
        {
            var idx = i;
            var icon = MagpieIcons.CreateIcon(tabs[i].Icon, theme.InkSecondary, size: 15, strokeThickness: 1.7);
            if (icon is FrameworkElement ife) ife.Margin = new Thickness(0, 0, 10, 0);

            var lbl = new TextBlock
            {
                Text = tabs[i].Title,
                FontFamily = MagpieTheme.UiFont,
                FontSize = 13,
                Foreground = theme.InkSecondary,
                VerticalAlignment = VerticalAlignment.Center
            };

            var row = new StackPanel { Orientation = WpfOrientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            row.Children.Add(icon);
            row.Children.Add(lbl);

            var pill = new Border
            {
                Height = 36,
                CornerRadius = new CornerRadius(8.5),
                Padding = new Thickness(12, 0, 12, 0),
                Margin = new Thickness(0, 2, 0, 2),
                Background = WpfBrushes.Transparent,
                Cursor = WpfCursors.Hand,
                Child = row
            };
            pill.MouseEnter += (_, _) =>
            {
                if (_activeTabIndex != idx) pill.Background = theme.NavHoverPill;
            };
            pill.MouseLeave += (_, _) =>
            {
                if (_activeTabIndex != idx) pill.Background = WpfBrushes.Transparent;
            };
            pill.MouseLeftButtonUp += (_, e) =>
            {
                e.Handled = true;
                SelectTab(idx);
            };

            _navItems.Add((pill, lbl, icon, tabs[i].Builder));
            sidebarStack.Children.Add(pill);
        }

        var sidebarBorder = new Border
        {
            Width = 204,
            Background = theme.SidebarBg,
            BorderBrush = theme.RowDivider,
            BorderThickness = new Thickness(0, 0, 1, 0),
            Child = sidebarStack
        };

        var scroller = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            Padding = new Thickness(26, 22, 28, 26),
            Content = _contentHost
        };

        var body = new DockPanel();
        DockPanel.SetDock(sidebarBorder, Dock.Left);
        body.Children.Add(sidebarBorder);
        body.Children.Add(scroller);

        var outerFrame = new Border
        {
            Background = theme.CanvasBg,
            BorderBrush = theme.CardBorder,
            BorderThickness = new Thickness(1),
            Child = new DockPanel()
        };
        var rootDock = (DockPanel)outerFrame.Child;
        DockPanel.SetDock(titleBar, Dock.Top);
        rootDock.Children.Add(titleBar);
        rootDock.Children.Add(body);

        Content = outerFrame;
        SelectTab(Math.Clamp(_activeTabIndex, 0, _navItems.Count - 1));
    }

    public void SelectTab(int index)
    {
        _activeTabIndex = index;
        var theme = MagpieTheme.Current;
        for (var i = 0; i < _navItems.Count; i++)
        {
            var (pill, lbl, icon, _) = _navItems[i];
            var active = i == index;
            pill.Background = active ? theme.NavActivePill : WpfBrushes.Transparent;
            lbl.Foreground = active ? theme.InkPrimary : theme.InkSecondary;
            lbl.FontWeight = active ? FontWeights.SemiBold : FontWeights.Normal;
            if (icon is System.Windows.Shapes.Path p)
                p.Stroke = active ? theme.InkPrimary : theme.InkSecondary;
        }
        _contentHost.Content = _navItems[index].Builder();
    }

    private void SaveAndNotify(bool rebuildUi = false)
    {
        Strings.Current = _config.Language;
        MagpieTheme.Mode = _config.ThemeMode;
        _config.Save();
        _onConfigSaved();
        if (rebuildUi) BuildShell();
    }

    private static StackPanel MakePage(MagpieTheme theme, string title, string subtitle, params UIElement[] cards)
    {
        var sp = new StackPanel();
        sp.Children.Add(new TextBlock
        {
            Text = title,
            FontFamily = MagpieTheme.UiFont,
            FontSize = 20,
            FontWeight = FontWeights.SemiBold,
            Foreground = theme.InkPrimary
        });
        sp.Children.Add(new TextBlock
        {
            Text = subtitle,
            FontFamily = MagpieTheme.UiFont,
            FontSize = 12.5,
            Foreground = theme.InkSecondary,
            Margin = new Thickness(0, 4, 0, 18)
        });
        foreach (var c in cards) sp.Children.Add(c);
        return sp;
    }

    private UIElement BuildGeneralTab()
    {
        var theme = MagpieTheme.Current;

        var themeSeg = MagpieUiKit.CreateSegmentedControl(theme,
        [
            (AppThemeMode.FollowSystem, Strings.Tr("跟随系统", "Auto")),
            (AppThemeMode.Light, Strings.Tr("浅色", "Light")),
            (AppThemeMode.Dark, Strings.Tr("深色", "Dark"))
        ], _config.ThemeMode, v => { _config.ThemeMode = v; SaveAndNotify(rebuildUi: true); });

        var langSeg = MagpieUiKit.CreateSegmentedControl(theme,
        [
            (AppLanguage.System, Strings.Tr("自动", "Auto")),
            (AppLanguage.ZhHans, "简体中文"),
            (AppLanguage.En, "English")
        ], _config.Language, v => { _config.Language = v; SaveAndNotify(rebuildUi: true); });

        var loginToggle = MagpieUiKit.CreateToggleSwitch(theme, _config.LaunchAtLogin, v =>
        {
            _config.LaunchAtLogin = v;
            StartupAndUpdateService.SetLaunchAtLogin(v);
            SaveAndNotify();
        });

        var toastToggle = MagpieUiKit.CreateToggleSwitch(theme, _config.ShowToastNotifications, v =>
        {
            _config.ShowToastNotifications = v;
            SaveAndNotify();
        });

        var updateToggle = MagpieUiKit.CreateToggleSwitch(theme, _config.AutoCheckUpdates, v =>
        {
            _config.AutoCheckUpdates = v;
            SaveAndNotify();
        });

        return MakePage(theme,
            Strings.Tr("常规", "General"),
            Strings.Tr("外观、语言与后台启动偏好", "Appearance, language and startup preferences"),
            MagpieUiKit.CreateCard(theme, 12,
                MagpieUiKit.CreateSettingRow(theme, Strings.Tr("外观主题", "Appearance"), themeSeg, Strings.Tr("即时切换浅色或深色极简中性界面", "Instant light/dark neutral interface")),
                MagpieUiKit.CreateSettingRow(theme, Strings.Tr("界面语言", "Language"), langSeg, Strings.Tr("中英双语实时生效", "Switches UI language immediately"))
            ),
            MagpieUiKit.CreateCard(theme, 12,
                MagpieUiKit.CreateSettingRow(theme, Strings.Tr("开机自动启动", "Launch at Login"), loginToggle, Strings.Tr("随 Windows 11 登录静默驻留托盘", "Start silently in system tray")),
                MagpieUiKit.CreateSettingRow(theme, Strings.Tr("操作轻提示", "Toast Feedback"), toastToggle, Strings.Tr("显示压缩前后体积、保存路径与取色结果", "Show compression savings and color copy feedback")),
                MagpieUiKit.CreateSettingRow(theme, Strings.Tr("自动检查更新", "Auto-Check Updates"), updateToggle, Strings.Tr("仅在启动时查询 GitHub Releases 最新版本", "Checks GitHub Releases only"))
            ));
    }

    private UIElement BuildOutputTab()
    {
        var theme = MagpieTheme.Current;

        var dirChip = new Border
        {
            Background = theme.SubtleSurface,
            BorderBrush = theme.CardBorder,
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(7),
            Padding = new Thickness(10, 5, 10, 5),
            MaxWidth = 230,
            Child = new TextBlock
            {
                Text = _config.ResolveSaveDirectory(),
                Foreground = theme.InkPrimary,
                FontFamily = MagpieTheme.MonoFont,
                FontSize = 11.5,
                TextTrimming = TextTrimming.CharacterEllipsis
            }
        };
        var browseBtn = MagpieUiKit.CreateOutlineButton(theme, Strings.Tr("更改", "Change"), () =>
        {
            using var dlg = new System.Windows.Forms.FolderBrowserDialog { SelectedPath = _config.ResolveSaveDirectory() };
            if (dlg.ShowDialog() == System.Windows.Forms.DialogResult.OK)
            {
                _config.DefaultSaveDirectory = dlg.SelectedPath;
                if (dirChip.Child is TextBlock tb) tb.Text = dlg.SelectedPath;
                SaveAndNotify();
            }
        }, iconPath: MagpieIcons.Folder, height: 28);
        browseBtn.Margin = new Thickness(8, 0, 0, 0);

        var dirRowCtrl = new StackPanel { Orientation = WpfOrientation.Horizontal };
        dirRowCtrl.Children.Add(dirChip);
        dirRowCtrl.Children.Add(browseBtn);

        var smartToggle = MagpieUiKit.CreateToggleSwitch(theme, _config.EnableSmartPngCompression, v =>
        {
            _config.EnableSmartPngCompression = v;
            SaveAndNotify();
        });

        var presetSeg = MagpieUiKit.CreateSegmentedControl(theme,
        [
            (PngCompressionQualityPreset.VisuallyLossless, Strings.Tr("视觉无损", "Lossless")),
            (PngCompressionQualityPreset.Balanced, Strings.Tr("均衡", "Balanced")),
            (PngCompressionQualityPreset.HighCompression, Strings.Tr("高压缩", "Compact"))
        ], _config.PngCompressionPreset, v => { _config.PngCompressionPreset = v; SaveAndNotify(); });

        var hasPq = PngSmartCompressor.ResolveHelperBinary("pngquant") != null;
        var hasOx = PngSmartCompressor.ResolveHelperBinary("oxipng") != null;
        var engineBadge = new StackPanel { Orientation = WpfOrientation.Horizontal };
        engineBadge.Children.Add(MakeStatusPill(theme, "pngquant", hasPq));
        var oxPill = MakeStatusPill(theme, "oxipng", hasOx);
        oxPill.Margin = new Thickness(8, 0, 0, 0);
        engineBadge.Children.Add(oxPill);

        return MakePage(theme,
            Strings.Tr("输出与智能压缩", "Output & Compression"),
            Strings.Tr("静默直存路径与 pngquant + oxipng 两阶段无损精压管线", "Silent direct save & dual-engine PNG compression pipeline"),
            MagpieUiKit.CreateCard(theme, 12,
                MagpieUiKit.CreateSettingRow(theme, Strings.Tr("默认保存目录", "Default Save Folder"), dirRowCtrl, Strings.Tr("Ctrl+S 静默保存免弹窗，同名自动递增编号", "Ctrl+S saves directly without dialog"))
            ),
            MagpieUiKit.CreateCard(theme, 12,
                MagpieUiKit.CreateSettingRow(theme, Strings.Tr("智能无损 PNG 压缩", "Smart PNG Compression"), smartToggle, Strings.Tr("复制与保存双链路 0ms 瞬时输出 + 后台原子精压", "Instant 0ms output with atomic background optimization")),
                MagpieUiKit.CreateSettingRow(theme, Strings.Tr("压缩强度档位", "Compression Preset"), presetSeg, Strings.Tr("默认视觉无损可直降 60%~75% 体积", "Visually lossless typically saves 60–75%")),
                MagpieUiKit.CreateSettingRow(theme, Strings.Tr("内置压缩引擎状态", "Bundled Engines"), engineBadge, Strings.Tr("随安装包自带，无需配置命令行环境", "Bundled locally, zero external setup"))
            ));
    }

    private static Border MakeStatusPill(MagpieTheme theme, string label, bool ok)
    {
        var dot = new System.Windows.Shapes.Ellipse
        {
            Width = 7,
            Height = 7,
            Fill = ok ? theme.Success : theme.Warning,
            Margin = new Thickness(0, 0, 6, 0),
            VerticalAlignment = VerticalAlignment.Center
        };
        var sp = new StackPanel { Orientation = WpfOrientation.Horizontal };
        sp.Children.Add(dot);
        sp.Children.Add(new TextBlock
        {
            Text = label,
            Foreground = theme.InkPrimary,
            FontFamily = MagpieTheme.MonoFont,
            FontSize = 11.5,
            VerticalAlignment = VerticalAlignment.Center
        });
        return new Border
        {
            Background = theme.SubtleSurface,
            BorderBrush = theme.CardBorder,
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(12),
            Padding = new Thickness(9, 4, 10, 4),
            Child = sp
        };
    }

    private UIElement BuildToolbarTab()
    {
        var theme = MagpieTheme.Current;
        var wrap = new WrapPanel { Margin = new Thickness(14, 12, 14, 12) };

        (string Key, string Name, string Icon)[] slots =
        [
            ("tool.rect", Strings.Tr("矩形", "Rect"), MagpieIcons.Rect),
            ("tool.ellipse", Strings.Tr("椭圆", "Ellipse"), MagpieIcons.Ellipse),
            ("tool.line", Strings.Tr("直线", "Line"), MagpieIcons.Line),
            ("tool.arrow", Strings.Tr("箭头", "Arrow"), MagpieIcons.Arrow),
            ("tool.freehand", Strings.Tr("画笔", "Freehand"), MagpieIcons.Freehand),
            ("tool.highlight", Strings.Tr("荧光笔", "Highlight"), MagpieIcons.Highlight),
            ("tool.blur", Strings.Tr("模糊", "Blur"), MagpieIcons.Blur),
            ("tool.glow", Strings.Tr("聚光灯", "Spotlight"), MagpieIcons.Spotlight),
            ("tool.number", Strings.Tr("序号", "Counter"), MagpieIcons.Counter),
            ("tool.text", Strings.Tr("文本", "Text"), MagpieIcons.Text),
            ("edit.undo", Strings.Tr("撤销", "Undo"), MagpieIcons.Undo),
            ("edit.redo", Strings.Tr("重做", "Redo"), MagpieIcons.Redo),
            ("output.pin", Strings.Tr("置顶贴图", "Pin"), MagpieIcons.Pin),
            ("output.longshot", Strings.Tr("长截图", "Longshot"), MagpieIcons.Longshot),
            ("output.record", Strings.Tr("录屏", "Record"), MagpieIcons.Record),
            ("output.ocr", Strings.Tr("OCR 识字", "OCR"), MagpieIcons.Ocr),
            ("file.save", Strings.Tr("保存", "Save"), MagpieIcons.Save),
            ("file.copy", Strings.Tr("复制", "Copy"), MagpieIcons.Copy)
        ];

        foreach (var (key, name, iconPath) in slots)
        {
            var k = key;
            var visible = _config.IsToolbarSlotVisible(k);
            var icon = MagpieIcons.CreateIcon(iconPath, visible ? theme.InkPrimary : theme.InkTertiary, size: 14, strokeThickness: 1.7);
            if (icon is FrameworkElement fe) fe.Margin = new Thickness(0, 0, 7, 0);
            var lbl = new TextBlock
            {
                Text = name,
                FontFamily = MagpieTheme.UiFont,
                FontSize = 12.5,
                VerticalAlignment = VerticalAlignment.Center
            };
            var sp = new StackPanel { Orientation = WpfOrientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            sp.Children.Add(icon);
            sp.Children.Add(lbl);

            var chip = new Border
            {
                Height = 32,
                CornerRadius = new CornerRadius(8),
                Padding = new Thickness(11, 0, 12, 0),
                Margin = new Thickness(4),
                BorderThickness = new Thickness(1),
                Cursor = WpfCursors.Hand,
                Child = sp
            };

            void RefreshChip()
            {
                chip.Background = visible ? theme.NavActivePill : theme.SubtleSurface;
                chip.BorderBrush = visible ? theme.FocusBorder : theme.CardBorder;
                lbl.Foreground = visible ? theme.InkPrimary : theme.InkTertiary;
                lbl.FontWeight = visible ? FontWeights.Medium : FontWeights.Normal;
                if (icon is System.Windows.Shapes.Path p) p.Stroke = visible ? theme.InkPrimary : theme.InkTertiary;
            }

            RefreshChip();
            chip.MouseLeftButtonUp += (_, e) =>
            {
                e.Handled = true;
                visible = !visible;
                if (visible) _config.HiddenToolbarSlots.Remove(k);
                else _config.HiddenToolbarSlots.Add(k);
                RefreshChip();
                SaveAndNotify();
            };
            wrap.Children.Add(chip);
        }

        return MakePage(theme,
            Strings.Tr("悬浮工具栏定制", "Floating Toolbar"),
            Strings.Tr("点击按钮自由切换截图工具栏中各功能槽位的显示与隐藏", "Click any pill to toggle visibility in the capture toolbar"),
            MagpieUiKit.CreateCard(theme, 12, wrap));
    }

    private UIElement BuildHotkeysTab()
    {
        var theme = MagpieTheme.Current;

        UIElement MakeHotkeyRow(string label, Func<HotkeyBinding> getter, Action<HotkeyBinding> setter)
        {
            var recording = false;
            var keyText = new TextBlock
            {
                Text = getter().FormatDisplay(),
                Foreground = theme.InkPrimary,
                FontFamily = MagpieTheme.MonoFont,
                FontSize = 12,
                FontWeight = FontWeights.Medium,
                HorizontalAlignment = System.Windows.HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center
            };
            var keycap = new Border
            {
                MinWidth = 112,
                Height = 28,
                CornerRadius = new CornerRadius(7),
                Padding = new Thickness(12, 0, 12, 0),
                Background = theme.SubtleSurface,
                BorderBrush = theme.CardBorder,
                BorderThickness = new Thickness(1),
                Cursor = WpfCursors.Hand,
                Focusable = true,
                Child = keyText
            };

            void UpdateVisual()
            {
                keycap.BorderBrush = recording ? theme.Accent : theme.CardBorder;
                keycap.Background = recording ? theme.NavActivePill : theme.SubtleSurface;
                keyText.Text = recording ? Strings.Tr("按下快捷键…", "Press keys...") : getter().FormatDisplay();
                keyText.Foreground = recording ? theme.Accent : theme.InkPrimary;
            }

            keycap.MouseLeftButtonUp += (_, e) =>
            {
                e.Handled = true;
                recording = true;
                UpdateVisual();
                keycap.Focus();
            };
            keycap.LostFocus += (_, _) =>
            {
                if (recording) { recording = false; UpdateVisual(); }
            };
            keycap.PreviewKeyDown += (_, e) =>
            {
                if (!recording) return;
                e.Handled = true;
                var key = e.Key == WpfKey.System ? e.SystemKey : e.Key;
                if (key is WpfKey.LeftCtrl or WpfKey.RightCtrl or WpfKey.LeftAlt or WpfKey.RightAlt or WpfKey.LeftShift or WpfKey.RightShift or WpfKey.LWin or WpfKey.RWin)
                    return;

                if (key == WpfKey.Escape) { recording = false; UpdateVisual(); return; }
                if (key == WpfKey.Back)
                {
                    setter(HotkeyBinding.Unbound);
                    recording = false;
                    UpdateVisual();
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
                UpdateVisual();
                SaveAndNotify();
            };

            return MagpieUiKit.CreateSettingRow(theme, label, keycap);
        }

        var hk = _config.Hotkeys;
        return MakePage(theme,
            Strings.Tr("全局快捷键", "Global Shortcuts"),
            Strings.Tr("点击键帽即可重新录制，按 Backspace 清除绑定，已默认避开系统 Ctrl+A/S/V/F", "Click any keycap to rebind, Backspace to clear"),
            MagpieUiKit.CreateCard(theme, 12,
                MakeHotkeyRow(Strings.Tr("开始截图", "Screenshot"), () => hk.Screenshot, v => hk.Screenshot = v),
                MakeHotkeyRow(Strings.Tr("独立窗体截图", "Window Capture"), () => hk.WindowCapture, v => hk.WindowCapture = v),
                MakeHotkeyRow(Strings.Tr("页面长截图", "Longshot"), () => hk.LongshotCapture, v => hk.LongshotCapture = v),
                MakeHotkeyRow(Strings.Tr("屏幕录像", "Screen Recording"), () => hk.RecordCapture, v => hk.RecordCapture = v),
                MakeHotkeyRow(Strings.Tr("框选 OCR 识字", "OCR Capture"), () => hk.OcrCapture, v => hk.OcrCapture = v)
            ),
            MagpieUiKit.CreateCard(theme, 12,
                MakeHotkeyRow(Strings.Tr("划词翻译", "Selection Translate"), () => hk.TranslateSelection, v => hk.TranslateSelection = v),
                MakeHotkeyRow(Strings.Tr("截图翻译", "Screenshot Translate"), () => hk.TranslateCapture, v => hk.TranslateCapture = v),
                MakeHotkeyRow(Strings.Tr("剪贴板置顶贴图", "Pin from Clipboard"), () => hk.PinClipboard, v => hk.PinClipboard = v),
                MakeHotkeyRow(Strings.Tr("切换贴图边框 / 恢复穿透", "Toggle Pin Borders"), () => hk.PinBorderToggle, v => hk.PinBorderToggle = v)
            ));
    }

    private UIElement BuildRecordingTab()
    {
        var theme = MagpieTheme.Current;

        var fmtSeg = MagpieUiKit.CreateSegmentedControl(theme,
        [
            (RecordingFormat.Mp4, "MP4 (H.264)"),
            (RecordingFormat.Gif, "GIF")
        ], _config.RecordingFormat, v => { _config.RecordingFormat = v; SaveAndNotify(); });

        var fpsSeg = MagpieUiKit.CreateSegmentedControl(theme,
        [
            (30, "30 FPS"),
            (60, "60 FPS")
        ], _config.RecordingFps, v => { _config.RecordingFps = v; SaveAndNotify(); });

        return MakePage(theme,
            Strings.Tr("屏幕录像", "Screen Recording"),
            Strings.Tr("硬件加速 MP4 与循环 GIF，支持免驱动系统音+麦克风实时软限幅混音", "Hardware-accelerated MP4 & looping GIF with WASAPI audio mixing"),
            MagpieUiKit.CreateCard(theme, 12,
                MagpieUiKit.CreateSettingRow(theme, Strings.Tr("默认输出格式", "Output Format"), fmtSeg),
                MagpieUiKit.CreateSettingRow(theme, Strings.Tr("目标帧率", "Frame Rate"), fpsSeg)
            ),
            MagpieUiKit.CreateCard(theme, 12,
                MagpieUiKit.CreateSettingRow(theme, Strings.Tr("录制系统声音", "System Audio"), MagpieUiKit.CreateToggleSwitch(theme, _config.RecordSystemAudio, v => { _config.RecordSystemAudio = v; SaveAndNotify(); }), "WASAPI Loopback"),
                MagpieUiKit.CreateSettingRow(theme, Strings.Tr("同时录制麦克风", "Microphone"), MagpieUiKit.CreateToggleSwitch(theme, _config.RecordMicrophone, v => { _config.RecordMicrophone = v; SaveAndNotify(); }), Strings.Tr("48kHz 软限幅混音为通用单立体声轨", "Soft-limited 48kHz stereo mix")),
                MagpieUiKit.CreateSettingRow(theme, Strings.Tr("显示鼠标光标", "Show Cursor"), MagpieUiKit.CreateToggleSwitch(theme, _config.RecordShowCursor, v => { _config.RecordShowCursor = v; SaveAndNotify(); })),
                MagpieUiKit.CreateSettingRow(theme, Strings.Tr("鼠标点击高亮波纹", "Click Ripple"), MagpieUiKit.CreateToggleSwitch(theme, _config.RecordMouseClickRipple, v => { _config.RecordMouseClickRipple = v; SaveAndNotify(); })),
                MagpieUiKit.CreateSettingRow(theme, Strings.Tr("开录前 3 秒倒计时", "3-Second Countdown"), MagpieUiKit.CreateToggleSwitch(theme, _config.RecordCountdown3s, v => { _config.RecordCountdown3s = v; SaveAndNotify(); }))
            ));
    }

    private UIElement BuildOcrTab()
    {
        var theme = MagpieTheme.Current;

        var ocrSeg = MagpieUiKit.CreateSegmentedControl(theme,
        [
            (OcrLanguageOption.Auto, Strings.Tr("自动", "Auto")),
            (OcrLanguageOption.ZhHans, "简中"),
            (OcrLanguageOption.English, "EN"),
            (OcrLanguageOption.Japanese, "日本語"),
            (OcrLanguageOption.Korean, "한국어")
        ], _config.OcrLanguage, v => { _config.OcrLanguage = v; SaveAndNotify(); });

        var provSeg = MagpieUiKit.CreateSegmentedControl(theme,
        [
            (TranslationProvider.AutoFree, Strings.Tr("智能免费", "Auto Free")),
            (TranslationProvider.BingFree, "Edge"),
            (TranslationProvider.GoogleFree, "Google"),
            (TranslationProvider.LocalOpenAICompatible, Strings.Tr("本地模型", "Local"))
        ], _config.TranslationProvider, v => { _config.TranslationProvider = v; SaveAndNotify(); });

        var installed = string.Join(", ", WindowsOcrService.GetAvailableLanguageTags());
        return MakePage(theme,
            Strings.Tr("离线 OCR 与翻译", "OCR & Translation"),
            Strings.Tr("基于 Windows.Media.Ocr 端侧离线识别，零云端上传", "100% on-device Windows.Media.Ocr with zero API-key translation"),
            MagpieUiKit.CreateCard(theme, 12,
                MagpieUiKit.CreateSettingRow(theme, Strings.Tr("默认识别语言", "OCR Language"), ocrSeg, Strings.Tr($"本机已安装：{installed}", $"Installed: {installed}")),
                MagpieUiKit.CreateSettingRow(theme, Strings.Tr("智能合并段落软换行", "Smart Paragraph Merge"), MagpieUiKit.CreateToggleSwitch(theme, _config.OcrMergeParagraphLines, v => { _config.OcrMergeParagraphLines = v; SaveAndNotify(); }))
            ),
            MagpieUiKit.CreateCard(theme, 12,
                MagpieUiKit.CreateSettingRow(theme, Strings.Tr("翻译引擎（零费用免 Key）", "Translation Engine"), provSeg),
                MagpieUiKit.CreateSettingRow(theme, Strings.Tr("划词取词辅助", "Selection Translate"), MagpieUiKit.CreateToggleSwitch(theme, _config.ShowSelectionTranslateButton, v => { _config.ShowSelectionTranslateButton = v; SaveAndNotify(); }), Strings.Tr("使用 UI Automation 读取公开选区，绝不改写剪贴板", "Uses UI Automation without touching clipboard"))
            ));
    }

    private UIElement BuildAboutTab()
    {
        var theme = MagpieTheme.Current;
        var status = new TextBlock
        {
            Text = Strings.Tr($"当前版本 v{AppConfig.CurrentVersion} · Windows 11 原生单文件版", $"Version v{AppConfig.CurrentVersion} · Native Windows 11"),
            Foreground = theme.InkSecondary,
            FontFamily = MagpieTheme.UiFont,
            FontSize = 12.5
        };

        var checkBtn = MagpieUiKit.CreateSolidButton(theme, Strings.Tr("检查更新", "Check Updates"), async () =>
        {
            status.Text = Strings.Tr("正在查询 GitHub Releases…", "Checking GitHub Releases...");
            var info = await StartupAndUpdateService.CheckForUpdatesAsync();
            if (info != null)
            {
                status.Text = Strings.Tr($"发现新版本 v{info.Version}，正在打开下载页…", $"Found v{info.Version}, opening download...");
                StartupAndUpdateService.OpenUrl(info.DownloadUrl ?? info.HtmlUrl);
            }
            else
            {
                status.Text = Strings.Tr($"已是最新版本 v{AppConfig.CurrentVersion}", $"Up to date (v{AppConfig.CurrentVersion})");
            }
        }, height: 30);

        var repoBtn = MagpieUiKit.CreateOutlineButton(theme, "GitHub", () => StartupAndUpdateService.OpenUrl("https://github.com/zzusec/isnip"), iconPath: MagpieIcons.Link, height: 30);
        repoBtn.Margin = new Thickness(8, 0, 0, 0);

        var actions = new StackPanel { Orientation = WpfOrientation.Horizontal };
        actions.Children.Add(checkBtn);
        actions.Children.Add(repoBtn);

        return MakePage(theme,
            Strings.Tr("关于 iSnip", "About iSnip"),
            Strings.Tr("轻量、极速的原生截图标注、长截图、录屏与离线 OCR 工具", "Lightweight native screenshot, longshot, recorder & offline OCR"),
            MagpieUiKit.CreateCard(theme, 12,
                MagpieUiKit.CreateSettingRow(theme, $"iSnip for Windows 11  v{AppConfig.CurrentVersion}", actions, ".NET 8 · WPF · Win32/DWM · Windows.Media.Ocr · GPL-3.0"),
                new Border { Padding = new Thickness(18, 12, 18, 12), Child = status }
            ));
    }
}
