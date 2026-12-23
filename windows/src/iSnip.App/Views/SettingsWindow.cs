using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Shapes;
using iSnip.App.Interop;
using iSnip.App.Services;
using iSnip.Core.Imaging;
using iSnip.Core.L10n;
using iSnip.Core.Models;
using iSnip.Core.Ocr;
using WpfBrushes = System.Windows.Media.Brushes;
using WpfCursors = System.Windows.Input.Cursors;
using WpfKey = System.Windows.Input.Key;
using WpfOrientation = System.Windows.Controls.Orientation;

namespace iSnip.App.Views;

/// <summary>
/// 1:1 Magpie Settings Window matching macOS SettingsRootView:
/// Row 1: Unified borderless brand header + instant theme toggle & update check
/// Row 2: Horizontal pill category tabs + live search input
/// Row 3: Full-width breathing continuous elevated cards with inline section headers
/// </summary>
public sealed class SettingsWindow : Window
{
    private readonly AppConfig _config;
    private readonly Action _onConfigSaved;
    private readonly Action<string>? _onQuickAction;
    private int _activeTabIndex;
    private string _searchQuery = "";
    private ContentControl _contentHost = new();
    private Border? _outerBorder;
    private readonly List<(Border Pill, TextBlock Label, string Title, Func<UIElement> Builder)> _tabs = [];

    public SettingsWindow(AppConfig config, Action onConfigSaved, Action<string>? onQuickAction = null)
    {
        _config = config;
        _onConfigSaved = onConfigSaved;
        _onQuickAction = onQuickAction;

        WindowStyle = WindowStyle.None;
        AllowsTransparency = false;
        ResizeMode = ResizeMode.CanResize;
        ShowInTaskbar = true;
        Width = 900;
        Height = 650;
        MinWidth = 820;
        MinHeight = 520;
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        MagpieUiKit.ApplyCrispRenderingAndChrome(this, resizable: true);

        StateChanged += (_, _) =>
        {
            if (_outerBorder != null)
                _outerBorder.Padding = WindowState == WindowState.Maximized ? new Thickness(7) : new Thickness(0);
        };

        Loaded += (_, _) => ApplyWindowChromeStyle();
        PreviewKeyDown += (_, e) =>
        {
            if (e.Key == WpfKey.Escape)
            {
                if (!string.IsNullOrEmpty(_searchQuery))
                {
                    _searchQuery = "";
                    BuildShell();
                }
                else
                {
                    Close();
                }
                e.Handled = true;
            }
        };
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
        MagpieTheme.Mode = _config.ThemeMode;
        var theme = MagpieTheme.Current;
        Background = theme.CanvasBg;
        Foreground = theme.InkPrimary;
        Title = Strings.Tr("iSnip 设置", "iSnip Settings");
        _tabs.Clear();
        _contentHost = new ContentControl();

        if (IsLoaded) ApplyWindowChromeStyle();

        // Row 1: Unified Brand Header Bar (no hard separator line — blends seamlessly into canvas)
        var headerDock = new DockPanel { Height = 50 };
        var rightControls = new StackPanel
        {
            Orientation = WpfOrientation.Horizontal,
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(0, 0, 14, 0)
        };

        var quickThemeBtn = MagpieUiKit.CreateIconButton(
            theme,
            theme.IsDark ? MagpieIcons.Sun : MagpieIcons.Moon,
            Strings.Tr("切换浅色 / 深色外观", "Toggle Light / Dark Mode"),
            () =>
            {
                _config.ThemeMode = theme.IsDark ? AppThemeMode.Light : AppThemeMode.Dark;
                SaveAndNotify(rebuildUi: true);
            },
            iconColor: theme.InkSecondary,
            size: 30,
            iconSize: 14.5);
        quickThemeBtn.Margin = new Thickness(0, 0, 2, 0);
        rightControls.Children.Add(quickThemeBtn);

        var checkUpdateBtn = MagpieUiKit.CreateIconButton(
            theme,
            MagpieIcons.Refresh,
            Strings.Tr("检查更新", "Check for Updates"),
            async () =>
            {
                ToastNotificationWindow.Show(Strings.Tr("正在检查 GitHub Releases 更新…", "Checking for updates..."), forceShow: true);
                var info = await StartupAndUpdateService.CheckForUpdatesAsync();
                if (info != null)
                {
                    ToastNotificationWindow.Show(Strings.Tr($"发现新版本 v{info.Version}", $"New version v{info.Version} available"), forceShow: true);
                    StartupAndUpdateService.OpenUrl(info.DownloadUrl ?? info.HtmlUrl);
                }
                else
                {
                    ToastNotificationWindow.Show(Strings.Tr($"已是最新版本 v{AppConfig.CurrentVersion}", $"Up to date (v{AppConfig.CurrentVersion})"), forceShow: true);
                }
            },
            iconColor: theme.InkSecondary,
            size: 30,
            iconSize: 14.5);
        checkUpdateBtn.Margin = new Thickness(0, 0, 8, 0);
        rightControls.Children.Add(checkUpdateBtn);

        var minBtn = MagpieUiKit.CreateIconButton(theme, MagpieIcons.Minimize, Strings.Tr("最小化", "Minimize"), () => WindowState = WindowState.Minimized, iconColor: theme.InkSecondary, size: 28, iconSize: 12);
        minBtn.Margin = new Thickness(0, 0, 2, 0);
        rightControls.Children.Add(minBtn);

        var maxBtn = MagpieUiKit.CreateIconButton(theme, MagpieIcons.Maximize, Strings.Tr("最大化 / 还原", "Maximize / Restore"), () =>
            WindowState = WindowState == WindowState.Maximized ? WindowState.Normal : WindowState.Maximized,
            iconColor: theme.InkSecondary, size: 28, iconSize: 11);
        maxBtn.Margin = new Thickness(0, 0, 2, 0);
        rightControls.Children.Add(maxBtn);

        var closeGlyph = (Path)MagpieIcons.CreateIcon(MagpieIcons.Close, theme.InkSecondary, size: 12, strokeThickness: 1.8);
        var closeBtn = new Border
        {
            Width = 28,
            Height = 28,
            CornerRadius = new CornerRadius(7),
            Background = WpfBrushes.Transparent,
            Cursor = WpfCursors.Hand,
            Child = closeGlyph
        };
        closeBtn.MouseEnter += (_, _) =>
        {
            closeBtn.Background = theme.Danger;
            closeGlyph.Stroke = WpfBrushes.White;
        };
        closeBtn.MouseLeave += (_, _) =>
        {
            closeBtn.Background = WpfBrushes.Transparent;
            closeGlyph.Stroke = theme.InkSecondary;
        };
        MagpieUiKit.MakeClickable(closeBtn, () => Close());
        System.Windows.Shell.WindowChrome.SetIsHitTestVisibleInChrome(rightControls, true);
        rightControls.MouseLeftButtonDown += (_, e) => e.Handled = true;
        rightControls.Children.Add(closeBtn);

        DockPanel.SetDock(rightControls, Dock.Right);
        headerDock.Children.Add(rightControls);

        var leftBrand = new StackPanel
        {
            Orientation = WpfOrientation.Horizontal,
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(22, 0, 0, 0)
        };
        var mark = MagpieIcons.CreateBrandMark(theme.InkPrimary, size: 18);
        if (mark is FrameworkElement mfe) mfe.Margin = new Thickness(0, 0, 9, 0);
        leftBrand.Children.Add(mark);
        leftBrand.Children.Add(new TextBlock
        {
            Text = "iSnip",
            Foreground = theme.InkPrimary,
            FontFamily = MagpieTheme.UiFont,
            FontSize = 15,
            FontWeight = FontWeights.Bold,
            VerticalAlignment = VerticalAlignment.Center
        });
        leftBrand.Children.Add(new Border
        {
            Background = theme.SubtleSurface,
            BorderBrush = theme.CardBorder,
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(5),
            Padding = new Thickness(6, 1.5, 6, 1.5),
            Margin = new Thickness(9, 0, 0, 0),
            VerticalAlignment = VerticalAlignment.Center,
            Child = new TextBlock
            {
                Text = $"v{AppConfig.CurrentVersion}",
                Foreground = theme.InkSecondary,
                FontFamily = MagpieTheme.MonoFont,
                FontSize = 10.5
            }
        });
        headerDock.Children.Add(leftBrand);
        headerDock.Background = WpfBrushes.Transparent;
        headerDock.MouseLeftButtonDown += (_, e) =>
        {
            if (e.Handled || e.LeftButton != MouseButtonState.Pressed) return;
            if (e.ClickCount == 2)
                WindowState = WindowState == WindowState.Maximized ? WindowState.Normal : WindowState.Maximized;
            else
                DragMove();
        };

        // Row 2: Horizontal Category Pill Tabs + Live Search Input
        (string Title, Func<UIElement> Builder)[] tabDefs =
        [
            (Strings.Tr("主页", "Home"), BuildHomeTab),
            (Strings.Tr("通用", "General"), BuildGeneralTab),
            (Strings.Tr("截图与录屏", "Capture"), BuildCaptureAndRecordingTab),
            (Strings.Tr("工具栏", "Toolbar"), BuildToolbarTab),
            (Strings.Tr("快捷键", "Shortcuts"), BuildHotkeysTab),
            (Strings.Tr("标注", "Annotation"), BuildAnnotationDefaultsTab),
            (Strings.Tr("OCR 与翻译", "OCR & Translate"), BuildOcrTab),
            (Strings.Tr("关于", "About"), BuildAboutTab)
        ];

        var tabStrip = new StackPanel { Orientation = WpfOrientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        for (var i = 0; i < tabDefs.Length; i++)
        {
            var idx = i;
            var lbl = new TextBlock
            {
                Text = tabDefs[i].Title,
                FontFamily = MagpieTheme.UiFont,
                FontSize = 12.5,
                VerticalAlignment = VerticalAlignment.Center
            };
            var pill = new Border
            {
                Height = 30,
                CornerRadius = new CornerRadius(8),
                Padding = new Thickness(12, 0, 12, 0),
                Margin = new Thickness(0, 0, 4, 0),
                Background = WpfBrushes.Transparent,
                Cursor = WpfCursors.Hand,
                Child = lbl
            };
            pill.MouseEnter += (_, _) => { if (_activeTabIndex != idx || !string.IsNullOrWhiteSpace(_searchQuery)) pill.Background = theme.NavHoverPill; };
            pill.MouseLeave += (_, _) => { if (_activeTabIndex != idx || !string.IsNullOrWhiteSpace(_searchQuery)) pill.Background = WpfBrushes.Transparent; };
            MagpieUiKit.MakeClickable(pill, () =>
            {
                _searchQuery = "";
                SelectTab(idx);
            });
            _tabs.Add((pill, lbl, tabDefs[i].Title, tabDefs[i].Builder));
            tabStrip.Children.Add(pill);
        }

        // Compact Search Input on right of Row 2
        var searchBox = new System.Windows.Controls.TextBox
        {
            Text = _searchQuery,
            Width = 152,
            Background = WpfBrushes.Transparent,
            Foreground = theme.InkPrimary,
            CaretBrush = theme.InkPrimary,
            BorderThickness = new Thickness(0),
            FontFamily = MagpieTheme.UiFont,
            FontSize = 12,
            VerticalAlignment = VerticalAlignment.Center
        };
        var placeholder = new TextBlock
        {
            Text = Strings.Tr("搜索设置…", "Search settings..."),
            Foreground = theme.InkTertiary,
            FontFamily = MagpieTheme.UiFont,
            FontSize = 12,
            IsHitTestVisible = false,
            VerticalAlignment = VerticalAlignment.Center,
            Visibility = string.IsNullOrEmpty(_searchQuery) ? Visibility.Visible : Visibility.Collapsed
        };
        var searchTextGrid = new Grid { VerticalAlignment = VerticalAlignment.Center };
        searchTextGrid.Children.Add(placeholder);
        searchTextGrid.Children.Add(searchBox);

        var searchIcon = MagpieIcons.CreateIcon(MagpieIcons.Search, theme.InkTertiary, size: 13, strokeThickness: 1.7);
        if (searchIcon is FrameworkElement sfe) sfe.Margin = new Thickness(0, 0, 7, 0);
        var searchInner = new StackPanel { Orientation = WpfOrientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        searchInner.Children.Add(searchIcon);
        searchInner.Children.Add(searchTextGrid);

        var searchBorder = new Border
        {
            Height = 30,
            CornerRadius = new CornerRadius(8),
            Background = theme.CardBg,
            BorderBrush = theme.CardBorder,
            BorderThickness = new Thickness(1),
            Padding = new Thickness(10, 0, 10, 0),
            VerticalAlignment = VerticalAlignment.Center,
            Child = searchInner
        };
        searchBox.GotFocus += (_, _) => searchBorder.BorderBrush = theme.FocusBorder;
        searchBox.LostFocus += (_, _) => searchBorder.BorderBrush = theme.CardBorder;
        searchBox.TextChanged += (_, _) =>
        {
            _searchQuery = searchBox.Text;
            placeholder.Visibility = string.IsNullOrEmpty(_searchQuery) ? Visibility.Visible : Visibility.Collapsed;
            RenderActiveView();
        };

        var row2Dock = new DockPanel { Margin = new Thickness(20, 0, 20, 10), Height = 36 };
        DockPanel.SetDock(searchBorder, Dock.Right);
        row2Dock.Children.Add(searchBorder);
        row2Dock.Children.Add(tabStrip);

        // Row 3: Full-Width Continuous Content Scroll Area
        var scroller = new ScrollViewer
        {
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled,
            Padding = new Thickness(20, 2, 20, 22),
            Content = _contentHost
        };

        var rootDock = new DockPanel();
        DockPanel.SetDock(headerDock, Dock.Top);
        DockPanel.SetDock(row2Dock, Dock.Top);
        rootDock.Children.Add(headerDock);
        rootDock.Children.Add(row2Dock);
        rootDock.Children.Add(scroller);

        _outerBorder = new Border
        {
            Background = theme.CanvasBg,
            BorderBrush = theme.CardBorder,
            BorderThickness = new Thickness(1),
            Padding = WindowState == WindowState.Maximized ? new Thickness(7) : new Thickness(0),
            Child = rootDock
        };
        Content = _outerBorder;

        SelectTab(Math.Clamp(_activeTabIndex, 0, _tabs.Count - 1));
    }

    public void SelectTab(int index)
    {
        _activeTabIndex = index;
        RenderActiveView();
    }

    private void RenderActiveView()
    {
        var theme = MagpieTheme.Current;
        var hasSearch = !string.IsNullOrWhiteSpace(_searchQuery);
        for (var i = 0; i < _tabs.Count; i++)
        {
            var (pill, lbl, _, _) = _tabs[i];
            var active = !hasSearch && i == _activeTabIndex;
            pill.Background = active ? theme.NavActivePill : WpfBrushes.Transparent;
            lbl.Foreground = active ? theme.InkPrimary : theme.InkSecondary;
            lbl.FontWeight = active ? FontWeights.SemiBold : FontWeights.Normal;
        }
        _contentHost.Content = hasSearch ? BuildSearchResults(_searchQuery.Trim()) : _tabs[_activeTabIndex].Builder();
    }

    private void SaveAndNotify(bool rebuildUi = false)
    {
        Strings.Current = _config.Language;
        MagpieTheme.Mode = _config.ThemeMode;
        _config.Save();
        _onConfigSaved();
        if (rebuildUi) BuildShell();
    }

    private UIElement BuildSearchResults(string query)
    {
        var theme = MagpieTheme.Current;
        (string Keywords, string Title, string Subtitle, int TabIdx)[] index =
        [
            ("外观 主题 浅色 深色 theme dark light", Strings.Tr("外观主题", "Appearance"), Strings.Tr("跟随系统 / 浅色 / 深色", "Auto / Light / Dark"), 1),
            ("语言 中文 英文 language english", Strings.Tr("界面语言", "Language"), Strings.Tr("简体中文 / English 实时切换", "Switch UI language"), 1),
            ("开机 自启 启动 提示 通知 toast startup login", Strings.Tr("开机自动启动与操作轻提示", "Startup & Toast Notifications"), Strings.Tr("登录静默驻留托盘与右下角操作提示开关", "Silent tray startup & toast feedback toggle"), 1),
            ("保存 目录 路径 压缩 png pngquant oxipng", Strings.Tr("输出目录与智能无损压缩", "Output & Smart PNG Compression"), Strings.Tr("默认 Downloads 静默直存与双引擎压缩", "Silent save & pngquant/oxipng"), 2),
            ("录屏 录像 mp4 gif fps 系统音 麦克风 倒计时 record audio", Strings.Tr("屏幕录像与音频混音", "Screen Recording & Audio"), Strings.Tr("MP4/GIF、30/60 FPS、WASAPI 系统音与麦克风", "MP4/GIF, WASAPI loopback & mic"), 2),
            ("工具栏 槽位 隐藏 显示 预览 toolbar", Strings.Tr("悬浮工具栏定制与预览", "Floating Toolbar Customization"), Strings.Tr("自由开关 18 个工具栏按钮并实时预览", "Toggle toolbar buttons with live preview"), 3),
            ("快捷键 热键 alt ctrl f3 hotkey shortcut", Strings.Tr("全局快捷键设置", "Global Shortcuts"), Strings.Tr("自定义截图、长截图、录屏、OCR 与贴图热键", "Customize all global hotkeys"), 4),
            ("标注 线宽 圆角 字号 模糊 颜色 annotation stroke blur color", Strings.Tr("默认标注样式与常用色板", "Annotation Defaults & Swatches"), Strings.Tr("线宽、圆角、字号、模糊半径与 5 色板", "Stroke, corner radius, font & swatches"), 5),
            ("ocr 识字 翻译 划词 二维码 隐私 回退 本地 ollama translate privacy fallback", Strings.Tr("离线 OCR 与翻译引擎", "Offline OCR & Translation"), Strings.Tr("Windows.Media.Ocr 多语种、翻译隐私告知与本地离线模型", "On-device OCR, translation disclosure & local model"), 6)
        ];

        var matches = index.Where(x =>
            x.Keywords.Contains(query, StringComparison.OrdinalIgnoreCase)
            || x.Title.Contains(query, StringComparison.OrdinalIgnoreCase)
            || x.Subtitle.Contains(query, StringComparison.OrdinalIgnoreCase)).ToList();

        if (matches.Count == 0)
        {
            return MagpieUiKit.CreateCard(theme, 12,
                new Border
                {
                    Padding = new Thickness(24, 34, 24, 34),
                    Child = new TextBlock
                    {
                        Text = Strings.Tr($"未找到与“{query}”相关的设置项", $"No settings matching \"{query}\""),
                        Foreground = theme.InkSecondary,
                        FontFamily = MagpieTheme.UiFont,
                        FontSize = 13,
                        HorizontalAlignment = System.Windows.HorizontalAlignment.Center
                    }
                });
        }

        var rows = new List<UIElement> { MagpieUiKit.CreateSectionGroupRow(theme, Strings.Tr($"搜索结果 ({matches.Count})", $"Results ({matches.Count})")) };
        foreach (var m in matches)
        {
            var targetTab = m.TabIdx;
            var goBtn = MagpieUiKit.CreateOutlineButton(theme, Strings.Tr("前往", "Open") + " →", () =>
            {
                _searchQuery = "";
                BuildShell();
                SelectTab(targetTab);
            }, height: 26);
            rows.Add(MagpieUiKit.CreateSettingRow(theme, m.Title, goBtn, m.Subtitle));
        }
        return MagpieUiKit.CreateCard(theme, 12, rows.ToArray());
    }

    private UIElement BuildHomeTab()
    {
        var theme = MagpieTheme.Current;
        var hk = _config.Hotkeys;

        void TriggerAction(string actionKey)
        {
            Hide();
            _ = Task.Delay(160).ContinueWith(_ => Dispatcher.BeginInvoke(() => _onQuickAction?.Invoke(actionKey)));
        }

        // 3x2 Quick Action Launchpad
        var grid = new System.Windows.Controls.Primitives.UniformGrid
        {
            Columns = 3,
            Margin = new Thickness(12, 12, 12, 12)
        };

        (string Key, string Title, string Desc, string Icon, string Shortcut, System.Windows.Media.Brush? Accent)[] actions =
        [
            ("screenshot", Strings.Tr("区域截图", "Area Capture"), Strings.Tr("零抖动抓屏 · 10种标注", "Instant freeze & annotate"), MagpieIcons.Capture, hk.Screenshot.FormatDisplay(), theme.Accent),
            ("window", Strings.Tr("独立窗体截图", "Window Capture"), Strings.Tr("无遮挡截窗 · 保留圆角", "Occlusion-free window snap"), MagpieIcons.WindowSnap, hk.WindowCapture.FormatDisplay(), null),
            ("longshot", Strings.Tr("页面长截图", "Longshot"), Strings.Tr("自动平滑滚屏拼接", "Auto-scroll stitch"), MagpieIcons.Longshot, hk.LongshotCapture.FormatDisplay(), null),
            ("record", Strings.Tr("屏幕录像", "Screen Record"), Strings.Tr("MP4 / GIF · 音频混音", "Hardware MP4 & GIF"), MagpieIcons.Record, hk.RecordCapture.FormatDisplay(), theme.Danger),
            ("ocr", Strings.Tr("离线 OCR 识字", "Offline OCR"), Strings.Tr("端侧识别 · 二维码 · 翻译", "On-device OCR & translate"), MagpieIcons.Ocr, hk.OcrCapture.FormatDisplay(), null),
            ("pin", Strings.Tr("剪贴板贴图", "Pin Clipboard"), Strings.Tr("置顶悬浮 · 滚轮缩放", "Always-on-top reference"), MagpieIcons.Pin, hk.PinClipboard.FormatDisplay(), null)
        ];

        foreach (var act in actions)
        {
            var a = act;
            var iconBg = new Border
            {
                Width = 34,
                Height = 34,
                CornerRadius = new CornerRadius(9),
                Background = theme.SubtleSurface,
                BorderBrush = theme.CardBorder,
                BorderThickness = new Thickness(1),
                Child = MagpieIcons.CreateIcon(a.Icon, a.Accent ?? theme.InkPrimary, size: 16, strokeThickness: 1.75)
            };

            var topRow = new DockPanel();
            var badge = new Border
            {
                Background = theme.SubtleSurface,
                BorderBrush = theme.CardBorder,
                BorderThickness = new Thickness(1),
                CornerRadius = new CornerRadius(5),
                Padding = new Thickness(6, 2, 6, 2),
                VerticalAlignment = VerticalAlignment.Top,
                Child = new TextBlock
                {
                    Text = a.Shortcut,
                    Foreground = theme.InkSecondary,
                    FontFamily = MagpieTheme.MonoFont,
                    FontSize = 10.5
                }
            };
            DockPanel.SetDock(badge, Dock.Right);
            topRow.Children.Add(badge);
            topRow.Children.Add(iconBg);
            iconBg.HorizontalAlignment = System.Windows.HorizontalAlignment.Left;

            var cardInner = new StackPanel();
            cardInner.Children.Add(topRow);
            cardInner.Children.Add(new TextBlock
            {
                Text = a.Title,
                Foreground = theme.InkPrimary,
                FontFamily = MagpieTheme.UiFont,
                FontSize = 13.5,
                FontWeight = FontWeights.SemiBold,
                Margin = new Thickness(0, 12, 0, 2)
            });
            cardInner.Children.Add(new TextBlock
            {
                Text = a.Desc,
                Foreground = theme.InkSecondary,
                FontFamily = MagpieTheme.UiFont,
                FontSize = 11.5
            });

            var tile = new Border
            {
                Background = theme.CardBg,
                BorderBrush = theme.CardBorder,
                BorderThickness = new Thickness(1),
                CornerRadius = new CornerRadius(10),
                Padding = new Thickness(14, 13, 14, 13),
                Margin = new Thickness(5),
                Cursor = WpfCursors.Hand,
                Child = cardInner
            };
            tile.MouseEnter += (_, _) =>
            {
                tile.Background = theme.HoverSurface;
                tile.BorderBrush = theme.FocusBorder;
            };
            tile.MouseLeave += (_, _) =>
            {
                tile.Background = theme.CardBg;
                tile.BorderBrush = theme.CardBorder;
            };
            MagpieUiKit.MakeClickable(tile, () => TriggerAction(a.Key));
            grid.Children.Add(tile);
        }

        // Recent captures list
        var saveDir = _config.ResolveSaveDirectory();
        var recentRows = new List<UIElement>();
        var openFolderBtn = MagpieUiKit.CreateOutlineButton(theme, Strings.Tr("打开保存目录", "Open Folder"), () => StartupAndUpdateService.OpenUrl(saveDir), iconPath: MagpieIcons.Folder, height: 24);
        var recentHeaderDock = new DockPanel();
        DockPanel.SetDock(openFolderBtn, Dock.Right);
        recentHeaderDock.Children.Add(openFolderBtn);
        recentHeaderDock.Children.Add(new TextBlock
        {
            Text = Strings.Tr("最近保存的截图与录屏", "Recent Captures & Recordings"),
            Foreground = theme.InkSecondary,
            FontFamily = MagpieTheme.UiFont,
            FontSize = 11.5,
            FontWeight = FontWeights.Medium,
            VerticalAlignment = VerticalAlignment.Center
        });
        recentRows.Add(new Border { Background = theme.SubtleSurface, Padding = new Thickness(20, 7, 16, 7), Child = recentHeaderDock });

        List<System.IO.FileInfo> files = [];
        try
        {
            if (System.IO.Directory.Exists(saveDir))
            {
                files = new System.IO.DirectoryInfo(saveDir)
                    .EnumerateFiles("iSnip*")
                    .Where(f => f.Extension.ToLowerInvariant() is ".png" or ".jpg" or ".jpeg" or ".mp4" or ".gif")
                    .OrderByDescending(f => f.LastWriteTimeUtc)
                    .Take(5)
                    .ToList();
            }
        }
        catch { }

        if (files.Count == 0)
        {
            recentRows.Add(new Border
            {
                Padding = new Thickness(20, 24, 20, 24),
                Child = new TextBlock
                {
                    Text = Strings.Tr($"暂无保存记录 · 按 {hk.Screenshot.FormatDisplay()} 截屏后按 Ctrl+S 静默保存至此目录", $"No saved captures yet · Press {hk.Screenshot.FormatDisplay()} then Ctrl+S"),
                    Foreground = theme.InkTertiary,
                    FontFamily = MagpieTheme.UiFont,
                    FontSize = 12,
                    HorizontalAlignment = System.Windows.HorizontalAlignment.Center
                }
            });
        }
        else
        {
            foreach (var f in files)
            {
                var path = f.FullName;
                var openBtn = MagpieUiKit.CreateOutlineButton(theme, Strings.Tr("查看", "Open"), () => StartupAndUpdateService.OpenUrl(path), height: 25);
                var meta = $"{PngSmartCompressor.FormatByteCount(f.Length)} · {f.LastWriteTime:MM-dd HH:mm}";
                recentRows.Add(MagpieUiKit.CreateSettingRow(theme, f.Name, openBtn, meta));
            }
        }

        // Engine status summary bar
        var hasPq = PngSmartCompressor.ResolveHelperBinary("pngquant") != null;
        var hasOx = PngSmartCompressor.ResolveHelperBinary("oxipng") != null;
        var ocrLangs = WindowsOcrService.GetAvailableLanguageTags();
        var statusRow = new StackPanel { Orientation = WpfOrientation.Horizontal, Margin = new Thickness(18, 10, 18, 10) };
        statusRow.Children.Add(MakeStatusPill(theme, "pngquant", hasPq));
        var oxP = MakeStatusPill(theme, "oxipng", hasOx); oxP.Margin = new Thickness(8, 0, 0, 0); statusRow.Children.Add(oxP);
        var ocrP = MakeStatusPill(theme, ocrLangs.Count > 0 ? $"OCR: {ocrLangs[0]}" : "OCR", ocrLangs.Count > 0); ocrP.Margin = new Thickness(8, 0, 0, 0); statusRow.Children.Add(ocrP);

        var sp = new StackPanel();
        sp.Children.Add(MagpieUiKit.CreateCard(theme, 12,
            MagpieUiKit.CreateSectionGroupRow(theme, Strings.Tr("快捷操作", "Quick Actions"), Strings.Tr("点击立即启动 · 窗口自动隐藏", "Click to launch immediately")),
            grid,
            statusRow
        ));
        sp.Children.Add(MagpieUiKit.CreateCard(theme, 12, recentRows.ToArray()));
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
            (AppLanguage.System, Strings.Tr("跟随系统", "Auto")),
            (AppLanguage.ZhHans, "简体中文"),
            (AppLanguage.En, "English")
        ], _config.Language, v => { _config.Language = v; SaveAndNotify(rebuildUi: true); });

        var sp = new StackPanel();
        sp.Children.Add(MagpieUiKit.CreateCard(theme, 12,
            MagpieUiKit.CreateSectionGroupRow(theme, Strings.Tr("外观与语言", "Appearance & Language")),
            MagpieUiKit.CreateSettingRow(theme, Strings.Tr("外观主题", "Appearance"), themeSeg, Strings.Tr("即时切换浅色或深色极简中性界面", "Instant light or dark neutral palette")),
            MagpieUiKit.CreateSettingRow(theme, Strings.Tr("界面语言", "Interface Language"), langSeg, Strings.Tr("中英双语实时切换，无需重启应用", "Live switch without restart")),
            MagpieUiKit.CreateSectionGroupRow(theme, Strings.Tr("后台与反馈", "Startup & Feedback")),
            MagpieUiKit.CreateSettingRow(theme, Strings.Tr("开机自动启动", "Launch at Login"), MagpieUiKit.CreateToggleSwitch(theme, _config.LaunchAtLogin, v =>
            {
                _config.LaunchAtLogin = v;
                StartupAndUpdateService.SetLaunchAtLogin(v);
                SaveAndNotify();
            }), Strings.Tr("随 Windows 11 登录静默驻留系统托盘", "Start silently in the Windows tray")),
            MagpieUiKit.CreateSettingRow(theme, Strings.Tr("操作轻提示", "Toast Notifications"), MagpieUiKit.CreateToggleSwitch(theme, _config.ShowToastNotifications, v =>
            {
                _config.ShowToastNotifications = v;
                if (!v) ToastNotificationWindow.DismissActive();
                SaveAndNotify();
            }), Strings.Tr("复制、静默保存与精压完成后在右下角轻量提示体积变化", "Show compact compression & save status toast")),
            MagpieUiKit.CreateSettingRow(theme, Strings.Tr("自动检查更新", "Auto-Check Updates"), MagpieUiKit.CreateToggleSwitch(theme, _config.AutoCheckUpdates, v =>
            {
                _config.AutoCheckUpdates = v;
                SaveAndNotify();
            }), Strings.Tr("仅在启动时查询 GitHub Releases 最新版本", "Checks GitHub Releases only on launch"))
        ));
        return sp;
    }

    private UIElement BuildCaptureAndRecordingTab()
    {
        var theme = MagpieTheme.Current;

        var dirChip = new Border
        {
            Background = theme.SubtleSurface,
            BorderBrush = theme.CardBorder,
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(7),
            Padding = new Thickness(10, 5, 10, 5),
            MaxWidth = 280,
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

        var sp = new StackPanel();
        sp.Children.Add(MagpieUiKit.CreateCard(theme, 12,
            MagpieUiKit.CreateSectionGroupRow(theme, Strings.Tr("输出与智能无损压缩", "Output & Smart PNG Compression")),
            MagpieUiKit.CreateSettingRow(theme, Strings.Tr("默认保存目录", "Default Save Folder"), dirRowCtrl, Strings.Tr("Ctrl+S 静默直存免弹窗，同名自动递增编号", "Ctrl+S saves directly without popup")),
            MagpieUiKit.CreateSettingRow(theme, Strings.Tr("启用 pngquant + oxipng 智能压缩", "Smart PNG Compression"), MagpieUiKit.CreateToggleSwitch(theme, _config.EnableSmartPngCompression, v => { _config.EnableSmartPngCompression = v; SaveAndNotify(); }), Strings.Tr("复制与保存双链路 0ms 瞬时输出 + 后台原子精压", "0ms instant output with background optimization")),
            MagpieUiKit.CreateSettingRow(theme, Strings.Tr("压缩强度档位", "Compression Preset"), presetSeg, Strings.Tr("视觉无损默认可缩减 60%~75% 体积", "Visually lossless saves 60–75% size")),
            MagpieUiKit.CreateSettingRow(theme, Strings.Tr("内置压缩引擎状态", "Bundled Compression Engines"), engineBadge)
        ));

        sp.Children.Add(MagpieUiKit.CreateCard(theme, 12,
            MagpieUiKit.CreateSectionGroupRow(theme, Strings.Tr("屏幕录像与音频混音", "Screen Recording & Audio")),
            MagpieUiKit.CreateSettingRow(theme, Strings.Tr("默认输出格式", "Output Format"), fmtSeg),
            MagpieUiKit.CreateSettingRow(theme, Strings.Tr("目标帧率", "Target Frame Rate"), fpsSeg),
            MagpieUiKit.CreateSettingRow(theme, Strings.Tr("录制系统声音", "System Audio"), MagpieUiKit.CreateToggleSwitch(theme, _config.RecordSystemAudio, v => { _config.RecordSystemAudio = v; SaveAndNotify(); }), "WASAPI Loopback"),
            MagpieUiKit.CreateSettingRow(theme, Strings.Tr("同时录制麦克风", "Microphone"), MagpieUiKit.CreateToggleSwitch(theme, _config.RecordMicrophone, v => { _config.RecordMicrophone = v; SaveAndNotify(); }), Strings.Tr("48kHz 软限幅混音为通用单立体声轨", "Soft-limited 48kHz stereo mix")),
            MagpieUiKit.CreateSettingRow(theme, Strings.Tr("显示鼠标光标", "Show Cursor"), MagpieUiKit.CreateToggleSwitch(theme, _config.RecordShowCursor, v => { _config.RecordShowCursor = v; SaveAndNotify(); })),
            MagpieUiKit.CreateSettingRow(theme, Strings.Tr("鼠标点击高亮波纹", "Mouse Click Ripple"), MagpieUiKit.CreateToggleSwitch(theme, _config.RecordMouseClickRipple, v => { _config.RecordMouseClickRipple = v; SaveAndNotify(); })),
            MagpieUiKit.CreateSettingRow(theme, Strings.Tr("开录前 3 秒倒计时", "3-Second Countdown"), MagpieUiKit.CreateToggleSwitch(theme, _config.RecordCountdown3s, v => { _config.RecordCountdown3s = v; SaveAndNotify(); }))
        ));
        return sp;
    }

    private UIElement BuildToolbarTab()
    {
        var theme = MagpieTheme.Current;
        var previewHost = new ContentControl { HorizontalAlignment = System.Windows.HorizontalAlignment.Center };

        (string Key, string Name, string Icon, int Zone)[] slots =
        [
            ("tool.rect", Strings.Tr("矩形", "Rect"), MagpieIcons.Rect, 0),
            ("tool.ellipse", Strings.Tr("椭圆", "Ellipse"), MagpieIcons.Ellipse, 0),
            ("tool.line", Strings.Tr("直线", "Line"), MagpieIcons.Line, 0),
            ("tool.arrow", Strings.Tr("箭头", "Arrow"), MagpieIcons.Arrow, 0),
            ("tool.freehand", Strings.Tr("画笔", "Freehand"), MagpieIcons.Freehand, 0),
            ("tool.highlight", Strings.Tr("荧光笔", "Highlight"), MagpieIcons.Highlight, 0),
            ("tool.blur", Strings.Tr("模糊", "Blur"), MagpieIcons.Blur, 0),
            ("tool.text", Strings.Tr("文本", "Text"), MagpieIcons.Text, 0),
            ("tool.number", Strings.Tr("序号", "Counter"), MagpieIcons.Counter, 0),
            ("tool.glow", Strings.Tr("聚光灯", "Spotlight"), MagpieIcons.Spotlight, 0),
            ("output.pin", Strings.Tr("贴图", "Pin"), MagpieIcons.Pin, 1),
            ("edit.undo", Strings.Tr("撤销", "Undo"), MagpieIcons.Undo, 1),
            ("edit.redo", Strings.Tr("重做", "Redo"), MagpieIcons.Redo, 1),
            ("output.ocr", Strings.Tr("OCR", "OCR"), MagpieIcons.Ocr, 1),
            ("output.longshot", Strings.Tr("长截图", "Longshot"), MagpieIcons.Longshot, 2),
            ("output.record", Strings.Tr("录屏", "Record"), MagpieIcons.Record, 2),
            ("file.save", Strings.Tr("保存", "Save"), MagpieIcons.Save, 2),
            ("file.copy", Strings.Tr("复制", "Copy"), MagpieIcons.Check, 2)
        ];

        void RefreshLivePreview()
        {
            var barPanel = new StackPanel { Orientation = WpfOrientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            int? lastZone = null;
            foreach (var (key, _, icon, zone) in slots)
            {
                if (!_config.IsToolbarSlotVisible(key)) continue;
                if (lastZone.HasValue && lastZone.Value != zone)
                {
                    barPanel.Children.Add(new Border
                    {
                        Width = 1,
                        Height = 16,
                        Margin = new Thickness(5, 0, 5, 0),
                        Background = theme.RowDivider
                    });
                }
                lastZone = zone;
                var stroke = key == "output.record" ? theme.Danger : theme.InkPrimary;
                barPanel.Children.Add(new Border
                {
                    Width = 28,
                    Height = 28,
                    CornerRadius = new CornerRadius(6.5),
                    Margin = new Thickness(1, 0, 1, 0),
                    Background = key == "tool.rect" ? theme.NavActivePill : WpfBrushes.Transparent,
                    Child = MagpieIcons.CreateIcon(icon, stroke, size: 14.5, strokeThickness: 1.7)
                });
            }

            previewHost.Content = new Border
            {
                Background = theme.FloatingBarBg,
                BorderBrush = theme.FloatingBarBorder,
                BorderThickness = new Thickness(1),
                CornerRadius = new CornerRadius(9.5),
                Padding = new Thickness(8, 4.5, 8, 4.5),
                Effect = new System.Windows.Media.Effects.DropShadowEffect { BlurRadius = 18, ShadowDepth = 4, Opacity = theme.IsDark ? 0.35 : 0.14, Color = Colors.Black },
                Child = barPanel
            };
        }

        RefreshLivePreview();

        var previewArea = new Border
        {
            Background = theme.SubtleSurface,
            Padding = new Thickness(20, 22, 20, 22),
            Child = previewHost
        };

        var wrap = new WrapPanel { Margin = new Thickness(16, 14, 16, 14) };
        foreach (var (key, name, iconPath, _) in slots)
        {
            var k = key;
            var visible = _config.IsToolbarSlotVisible(k);
            var icon = MagpieIcons.CreateIcon(iconPath, visible ? theme.InkPrimary : theme.InkTertiary, size: 14, strokeThickness: 1.7);
            if (icon is FrameworkElement fe) fe.Margin = new Thickness(0, 0, 7, 0);
            var lbl = new TextBlock { Text = name, FontFamily = MagpieTheme.UiFont, FontSize = 12.5, VerticalAlignment = VerticalAlignment.Center };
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
                if (icon is Path p) p.Stroke = visible ? theme.InkPrimary : theme.InkTertiary;
            }

            RefreshChip();
            MagpieUiKit.MakeClickable(chip, () =>
            {
                visible = !visible;
                if (visible) _config.HiddenToolbarSlots.Remove(k);
                else _config.HiddenToolbarSlots.Add(k);
                RefreshChip();
                RefreshLivePreview();
                SaveAndNotify();
            });
            wrap.Children.Add(chip);
        }

        var page = new StackPanel();
        page.Children.Add(MagpieUiKit.CreateCard(theme, 12,
            MagpieUiKit.CreateSectionGroupRow(theme, Strings.Tr("实时工具栏预览", "Live Toolbar Preview"), Strings.Tr("所见即所得", "WYSIWYG")),
            previewArea,
            MagpieUiKit.CreateSectionGroupRow(theme, Strings.Tr("点击槽位显隐", "Toggle Visible Slots")),
            wrap
        ));
        return page;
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
                MinWidth = 116,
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
                keyText.Text = recording ? Strings.Tr("请按组合键…", "Press keys...") : getter().FormatDisplay();
                keyText.Foreground = recording ? theme.Accent : theme.InkPrimary;
            }

            keycap.MouseLeftButtonUp += (_, e) => { e.Handled = true; recording = true; UpdateVisual(); keycap.Focus(); };
            keycap.LostFocus += (_, _) => { if (recording) { recording = false; UpdateVisual(); } };
            keycap.PreviewKeyDown += (_, e) =>
            {
                if (!recording) return;
                e.Handled = true;
                var key = e.Key == WpfKey.System ? e.SystemKey : e.Key;
                if (key is WpfKey.LeftCtrl or WpfKey.RightCtrl or WpfKey.LeftAlt or WpfKey.RightAlt or WpfKey.LeftShift or WpfKey.RightShift or WpfKey.LWin or WpfKey.RWin) return;
                if (key == WpfKey.Escape) { recording = false; UpdateVisual(); return; }
                if (key == WpfKey.Back) { setter(HotkeyBinding.Unbound); recording = false; UpdateVisual(); SaveAndNotify(); return; }

                var mods = WinHotkeyModifiers.None;
                if (Keyboard.Modifiers.HasFlag(ModifierKeys.Control)) mods |= WinHotkeyModifiers.Control;
                if (Keyboard.Modifiers.HasFlag(ModifierKeys.Alt)) mods |= WinHotkeyModifiers.Alt;
                if (Keyboard.Modifiers.HasFlag(ModifierKeys.Shift)) mods |= WinHotkeyModifiers.Shift;
                setter(new HotkeyBinding(KeyInterop.VirtualKeyFromKey(key), mods));
                recording = false;
                UpdateVisual();
                SaveAndNotify();
            };

            return MagpieUiKit.CreateSettingRow(theme, label, keycap);
        }

        var hk = _config.Hotkeys;
        var sp = new StackPanel();
        sp.Children.Add(MagpieUiKit.CreateCard(theme, 12,
            MagpieUiKit.CreateSectionGroupRow(theme, Strings.Tr("截图、长截图与录屏", "Capture & Recording"), Strings.Tr("点击录制 · Backspace 清除", "Click to rebind · Backspace clears")),
            MakeHotkeyRow(Strings.Tr("开始截图", "Screenshot"), () => hk.Screenshot, v => hk.Screenshot = v),
            MakeHotkeyRow(Strings.Tr("独立窗体截图", "Window Capture"), () => hk.WindowCapture, v => hk.WindowCapture = v),
            MakeHotkeyRow(Strings.Tr("页面长截图", "Longshot"), () => hk.LongshotCapture, v => hk.LongshotCapture = v),
            MakeHotkeyRow(Strings.Tr("屏幕录像", "Screen Recording"), () => hk.RecordCapture, v => hk.RecordCapture = v),
            MakeHotkeyRow(Strings.Tr("框选 OCR 识字", "OCR Capture"), () => hk.OcrCapture, v => hk.OcrCapture = v),
            MagpieUiKit.CreateSectionGroupRow(theme, Strings.Tr("翻译与置顶贴图", "Translate & Pin")),
            MakeHotkeyRow(Strings.Tr("划词翻译", "Selection Translate"), () => hk.TranslateSelection, v => hk.TranslateSelection = v),
            MakeHotkeyRow(Strings.Tr("截图翻译", "Screenshot Translate"), () => hk.TranslateCapture, v => hk.TranslateCapture = v),
            MakeHotkeyRow(Strings.Tr("剪贴板置顶贴图", "Pin from Clipboard"), () => hk.PinClipboard, v => hk.PinClipboard = v),
            MakeHotkeyRow(Strings.Tr("切换贴图边框 / 恢复穿透", "Toggle Pin Borders"), () => hk.PinBorderToggle, v => hk.PinBorderToggle = v)
        ));
        return sp;
    }

    private UIElement BuildAnnotationDefaultsTab()
    {
        var theme = MagpieTheme.Current;

        var strokeSeg = MagpieUiKit.CreateSegmentedControl(theme,
        [
            (2.0, "2 px"),
            (3.0, "3 px"),
            (5.0, "5 px"),
            (8.0, "8 px")
        ], _config.StrokeWidth, v => { _config.StrokeWidth = v; SaveAndNotify(); });

        var cornerSeg = MagpieUiKit.CreateSegmentedControl(theme,
        [
            (0.0, Strings.Tr("直角", "Sharp")),
            (4.0, "4 px"),
            (8.0, "8 px"),
            (12.0, "12 px")
        ], _config.CornerRadius, v => { _config.CornerRadius = v; SaveAndNotify(); });

        var fontSeg = MagpieUiKit.CreateSegmentedControl(theme,
        [
            (14.0, "14 pt"),
            (18.0, "18 pt"),
            (22.0, "22 pt"),
            (28.0, "28 pt")
        ], _config.FontSize, v => { _config.FontSize = v; SaveAndNotify(); });

        var blurSeg = MagpieUiKit.CreateSegmentedControl(theme,
        [
            (8, Strings.Tr("轻柔", "Light")),
            (14, Strings.Tr("标准", "Medium")),
            (22, Strings.Tr("深度", "Strong"))
        ], _config.BlurRadius, v => { _config.BlurRadius = v; SaveAndNotify(); });

        var swatchesPanel = new StackPanel { Orientation = WpfOrientation.Horizontal };
        for (var i = 0; i < ColorPalette.QuickColors.Length; i++)
        {
            var c = ColorPalette.QuickColors[i];
            var dot = new Ellipse
            {
                Width = 18,
                Height = 18,
                Fill = new SolidColorBrush(AnnotationRendererWpf.ToMediaColor(c)),
                Stroke = theme.CardBorder,
                StrokeThickness = 1
            };
            var ring = new Border
            {
                Width = 26,
                Height = 26,
                CornerRadius = new CornerRadius(13),
                Margin = new Thickness(2, 0, 2, 0),
                BorderThickness = new Thickness(1.5),
                BorderBrush = _config.Swatches[_config.SelectedColorIndex] == c ? theme.InkPrimary : WpfBrushes.Transparent,
                Cursor = WpfCursors.Hand,
                ToolTip = c.HexString,
                Child = dot
            };
            MagpieUiKit.MakeClickable(ring, () =>
            {
                _config.Swatches[_config.SelectedColorIndex] = c;
                SaveAndNotify(rebuildUi: true);
            });
            swatchesPanel.Children.Add(ring);
        }

        var sp = new StackPanel();
        sp.Children.Add(MagpieUiKit.CreateCard(theme, 12,
            MagpieUiKit.CreateSectionGroupRow(theme, Strings.Tr("默认矢量标注参数", "Default Vector Annotation")),
            MagpieUiKit.CreateSettingRow(theme, Strings.Tr("默认画笔线宽", "Stroke Width"), strokeSeg),
            MagpieUiKit.CreateSettingRow(theme, Strings.Tr("矩形默认圆角", "Rectangle Corner Radius"), cornerSeg),
            MagpieUiKit.CreateSettingRow(theme, Strings.Tr("文本默认字号", "Text Font Size"), fontSeg),
            MagpieUiKit.CreateSettingRow(theme, Strings.Tr("高斯模糊强度", "Gaussian Blur Strength"), blurSeg),
            MagpieUiKit.CreateSettingRow(theme, Strings.Tr("形状默认填充", "Fill Shapes by Default"), MagpieUiKit.CreateToggleSwitch(theme, _config.FillShape, v => { _config.FillShape = v; SaveAndNotify(); })),
            MagpieUiKit.CreateSettingRow(theme, Strings.Tr("默认主标注色", "Default Primary Color"), swatchesPanel)
        ));
        return sp;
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

        var flowDesc = new TextBlock
        {
            Text = TranslationPrivacyPolicy.DescribeActiveDataFlow(_config),
            Foreground = theme.InkSecondary,
            FontFamily = MagpieTheme.UiFont,
            FontSize = 11.5,
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(18, 10, 18, 10)
        };

        var provSeg = MagpieUiKit.CreateSegmentedControl(theme,
        [
            (TranslationProvider.AutoFree, Strings.Tr("自动在线", "Auto Online")),
            (TranslationProvider.BingFree, "Microsoft"),
            (TranslationProvider.GoogleFree, "Google"),
            (TranslationProvider.LocalOpenAICompatible, Strings.Tr("本地离线", "Local Offline"))
        ], _config.TranslationProvider, v =>
        {
            _config.TranslationProvider = v;
            flowDesc.Text = TranslationPrivacyPolicy.DescribeActiveDataFlow(_config);
            SaveAndNotify(rebuildUi: true);
        });

        var endpointBox = MagpieUiKit.CreateStyledTextBox(theme, _config.LocalTranslateEndpoint, multiline: false, readOnly: false);
        endpointBox.Width = 280;
        endpointBox.LostFocus += (_, _) =>
        {
            if (!string.IsNullOrWhiteSpace(endpointBox.Text))
            {
                _config.LocalTranslateEndpoint = endpointBox.Text.Trim();
                flowDesc.Text = TranslationPrivacyPolicy.DescribeActiveDataFlow(_config);
                SaveAndNotify();
            }
        };

        var modelBox = MagpieUiKit.CreateStyledTextBox(theme, _config.LocalTranslateModel, multiline: false, readOnly: false);
        modelBox.Width = 160;
        modelBox.LostFocus += (_, _) =>
        {
            if (!string.IsNullOrWhiteSpace(modelBox.Text))
            {
                _config.LocalTranslateModel = modelBox.Text.Trim();
                SaveAndNotify();
            }
        };

        var installed = string.Join(", ", WindowsOcrService.GetAvailableLanguageTags());
        var maxDim = WindowsOcrService.GetMaxSupportedImageDimension();
        var sp = new StackPanel();
        sp.Children.Add(MagpieUiKit.CreateCard(theme, 12,
            MagpieUiKit.CreateSectionGroupRow(theme, Strings.Tr("端侧离线 OCR", "On-Device Offline OCR")),
            MagpieUiKit.CreateSettingRow(theme, Strings.Tr("默认识别语言", "OCR Language"), ocrSeg, Strings.Tr($"Windows.Media.Ocr 已安装：{installed}（单块上限 {maxDim}px，超限自动分块拼接）", $"Installed: {installed} (max tile {maxDim}px, auto-tiled for longshots)")),
            MagpieUiKit.CreateSettingRow(theme, Strings.Tr("智能合并段落软换行", "Smart Paragraph Merge"), MagpieUiKit.CreateToggleSwitch(theme, _config.OcrMergeParagraphLines, v => { _config.OcrMergeParagraphLines = v; SaveAndNotify(); }), Strings.Tr("自动区分段落空行、句末标点与中英文空格规则", "Merges wrapped lines while keeping paragraphs")),
            MagpieUiKit.CreateSectionGroupRow(theme, Strings.Tr("翻译与数据隐私控制", "Translation & Privacy Controls")),
            MagpieUiKit.CreateSettingRow(theme, Strings.Tr("翻译服务提供方", "Translation Provider"), provSeg, Strings.Tr("首次使用在线翻译前会明确告知接收方并征询授权", "Prompts for explicit recipient consent before first online translation")),
            MagpieUiKit.CreateSettingRow(theme, Strings.Tr("允许在线失败时跨服务商回退", "Allow Cross-Vendor Fallback"), MagpieUiKit.CreateToggleSwitch(theme, _config.AllowTranslationProviderFallback, v =>
            {
                _config.AllowTranslationProviderFallback = v;
                flowDesc.Text = TranslationPrivacyPolicy.DescribeActiveDataFlow(_config);
                SaveAndNotify();
            }), Strings.Tr("开启后主在线服务商失败时才回退至另一在线服务商；本地离线模式永不外发回退", "Only falls back across online vendors when enabled; local mode never sends externally")),
            MagpieUiKit.CreateSettingRow(theme, Strings.Tr("本地离线翻译接口 (OpenAI/Ollama)", "Local Offline Endpoint"), endpointBox),
            MagpieUiKit.CreateSettingRow(theme, Strings.Tr("本地模型名称", "Local Model Name"), modelBox),
            MagpieUiKit.CreateSettingRow(theme, Strings.Tr("划词取词悬浮翻译按钮", "Floating Selection Translate Pill"), MagpieUiKit.CreateToggleSwitch(theme, _config.ShowSelectionTranslateButton, v => { _config.ShowSelectionTranslateButton = v; SaveAndNotify(); }), Strings.Tr("划选文字后在光标旁显示「翻译」胶囊（UI Automation 公开选区，跳过密码框且不改剪贴板）", "Shows floating Translate pill on text selection via UI Automation; skips password fields")),
            new Border { Background = theme.SubtleSurface, Child = flowDesc }
        ));
        return sp;
    }

    private UIElement BuildAboutTab()
    {
        var theme = MagpieTheme.Current;
        var status = new TextBlock
        {
            Text = Strings.Tr($"当前版本 v{AppConfig.CurrentVersion} · 零联网采集 · GPL-3.0 开源", $"Version v{AppConfig.CurrentVersion} · Zero telemetry · GPL-3.0"),
            Foreground = theme.InkSecondary,
            FontFamily = MagpieTheme.UiFont,
            FontSize = 12
        };

        var checkBtn = MagpieUiKit.CreateSolidButton(theme, Strings.Tr("检查更新", "Check Updates"), async () =>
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
        }, height: 30);

        var repoBtn = MagpieUiKit.CreateOutlineButton(theme, "GitHub", () => StartupAndUpdateService.OpenUrl("https://github.com/zzusec/isnip"), iconPath: MagpieIcons.Link, height: 30);
        repoBtn.Margin = new Thickness(8, 0, 0, 0);
        var actions = new StackPanel { Orientation = WpfOrientation.Horizontal };
        actions.Children.Add(checkBtn);
        actions.Children.Add(repoBtn);

        var sp = new StackPanel();
        sp.Children.Add(MagpieUiKit.CreateCard(theme, 12,
            MagpieUiKit.CreateSectionGroupRow(theme, Strings.Tr("应用信息", "Application")),
            MagpieUiKit.CreateSettingRow(theme, $"iSnip for Windows 11  v{AppConfig.CurrentVersion}", actions, ".NET 8 · WPF · Win32/DWM · Windows.Media.Ocr · WASAPI · pngquant + oxipng"),
            new Border { Padding = new Thickness(18, 12, 18, 12), Child = status }
        ));
        return sp;
    }

    private static Border MakeStatusPill(MagpieTheme theme, string label, bool ok)
    {
        var dot = new Ellipse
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
}
