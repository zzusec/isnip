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
using iSnip.Core.Ocr;
using WpfBrushes = System.Windows.Media.Brushes;
using WpfKey = System.Windows.Input.Key;
using WpfOrientation = System.Windows.Controls.Orientation;

namespace iSnip.App.Views;

/// <summary>
/// Magpie Dual-Pane Offline OCR, QR Code Link Opener &amp; Consent-Gated Translation Floating Window.
/// </summary>
public sealed class OcrResultWindow : Window
{
    private readonly AppConfig _config;
    private readonly PixelBufferRgba? _sourceImage;
    private readonly System.Windows.Controls.TextBox _sourceBox;
    private readonly System.Windows.Controls.TextBox _translatedBox;
    private readonly Border _translationPane;
    private readonly TextBlock _metaLabel;
    private readonly Border _openQrBtn;
    private string? _detectedUrl;

    public OcrResultWindow(AppConfig config, PixelBufferRgba? sourceImage, string initialText = "", bool autoTranslate = false)
    {
        _config = config;
        _sourceImage = sourceImage;
        var theme = MagpieTheme.Current;

        WindowStyle = WindowStyle.None;
        ResizeMode = ResizeMode.CanResize;
        Width = autoTranslate ? 800 : 500;
        Height = 430;
        MinWidth = 420;
        MinHeight = 320;
        Topmost = true;
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        Background = theme.CanvasBg;
        Foreground = theme.InkPrimary;
        MagpieUiKit.ApplyCrispRenderingAndChrome(this, resizable: true);

        Loaded += (_, _) =>
        {
            var hwnd = new WindowInteropHelper(this).Handle;
            NativeMethods.ApplyWindows11WindowStyle(hwnd, theme.IsDark, rounded: true);
        };

        var titleBar = MagpieUiKit.CreateWindowTitleBar(
            this, theme, Strings.Tr("文字识别与翻译", "OCR & Translation"), showMinimize: false);

        _sourceBox = MagpieUiKit.CreateStyledTextBox(theme, initialText, multiline: true, readOnly: false);
        _translatedBox = MagpieUiKit.CreateStyledTextBox(theme, "", multiline: true, readOnly: true);

        // Action bar
        var actionDock = new DockPanel { Margin = new Thickness(16, 12, 16, 10) };
        var leftBtns = new StackPanel { Orientation = WpfOrientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };

        if (sourceImage != null)
        {
            var langSeg = MagpieUiKit.CreateSegmentedControl(theme,
            [
                (OcrLanguageOption.Auto, Strings.Tr("自动", "Auto")),
                (OcrLanguageOption.ZhHans, "中"),
                (OcrLanguageOption.English, "EN"),
                (OcrLanguageOption.Japanese, "日")
            ], _config.OcrLanguage, async opt =>
            {
                _config.OcrLanguage = opt;
                _config.Save();
                await RunOcrAsync();
            });
            langSeg.Margin = new Thickness(0, 0, 8, 0);
            leftBtns.Children.Add(langSeg);
        }

        var copySrcBtn = MagpieUiKit.CreateOutlineButton(theme, Strings.Tr("复制原文", "Copy"), () =>
        {
            if (!string.IsNullOrEmpty(_sourceBox.Text))
            {
                ClipboardAndFileService.CopyTextToClipboard(_sourceBox.Text);
                ToastNotificationWindow.Show(Strings.Tr("已复制识别文字", "Copied OCR text"));
            }
        }, iconPath: MagpieIcons.Copy, height: 28);
        copySrcBtn.Margin = new Thickness(0, 0, 6, 0);
        leftBtns.Children.Add(copySrcBtn);

        var translateBtn = MagpieUiKit.CreateSolidButton(theme, Strings.Tr("翻译", "Translate"), async () => await RunTranslateAsync(), iconPath: MagpieIcons.Translate, height: 28);
        translateBtn.Margin = new Thickness(0, 0, 6, 0);
        leftBtns.Children.Add(translateBtn);

        _openQrBtn = MagpieUiKit.CreateOutlineButton(theme, Strings.Tr("打开链接", "Open URL"), () =>
        {
            if (!string.IsNullOrEmpty(_detectedUrl))
                StartupAndUpdateService.OpenUrl(_detectedUrl);
        }, iconPath: MagpieIcons.Link, height: 28);
        _openQrBtn.Visibility = Visibility.Collapsed;
        leftBtns.Children.Add(_openQrBtn);

        DockPanel.SetDock(leftBtns, Dock.Left);
        actionDock.Children.Add(leftBtns);

        _metaLabel = new TextBlock
        {
            Foreground = theme.InkSecondary,
            FontFamily = MagpieTheme.UiFont,
            FontSize = 11.5,
            VerticalAlignment = VerticalAlignment.Center,
            HorizontalAlignment = System.Windows.HorizontalAlignment.Right
        };
        actionDock.Children.Add(_metaLabel);

        // Translation pane
        var copyTransBtn = MagpieUiKit.CreateOutlineButton(theme, Strings.Tr("复制译文 (Ctrl+Shift+C)", "Copy Translation"), () =>
        {
            if (!string.IsNullOrEmpty(_translatedBox.Text))
            {
                ClipboardAndFileService.CopyTextToClipboard(_translatedBox.Text);
                ToastNotificationWindow.Show(Strings.Tr("已复制译文", "Copied translation"));
            }
        }, iconPath: MagpieIcons.Copy, height: 28);
        copyTransBtn.HorizontalAlignment = System.Windows.HorizontalAlignment.Right;
        copyTransBtn.Margin = new Thickness(0, 8, 0, 0);

        var transDock = new DockPanel();
        DockPanel.SetDock(copyTransBtn, Dock.Bottom);
        transDock.Children.Add(copyTransBtn);
        transDock.Children.Add(WrapTextCard(theme, _translatedBox));

        _translationPane = new Border
        {
            Margin = new Thickness(12, 0, 0, 0),
            Width = 350,
            Visibility = autoTranslate ? Visibility.Visible : Visibility.Collapsed,
            Child = transDock
        };

        var grid = new Grid { Margin = new Thickness(16, 0, 16, 16) };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var srcCard = WrapTextCard(theme, _sourceBox);
        Grid.SetColumn(srcCard, 0);
        Grid.SetColumn(_translationPane, 1);
        grid.Children.Add(srcCard);
        grid.Children.Add(_translationPane);

        var outerDock = new DockPanel();
        DockPanel.SetDock(titleBar, Dock.Top);
        DockPanel.SetDock(actionDock, Dock.Top);
        outerDock.Children.Add(titleBar);
        outerDock.Children.Add(actionDock);
        outerDock.Children.Add(grid);

        Content = new Border
        {
            Background = theme.CanvasBg,
            BorderBrush = theme.CardBorder,
            BorderThickness = new Thickness(1),
            Child = outerDock
        };

        PreviewKeyDown += async (_, e) =>
        {
            var ctrl = Keyboard.Modifiers.HasFlag(ModifierKeys.Control);
            var shift = Keyboard.Modifiers.HasFlag(ModifierKeys.Shift);
            if (e.Key == WpfKey.Escape) { Close(); e.Handled = true; }
            else if (ctrl && e.Key == WpfKey.Enter) { await RunTranslateAsync(); e.Handled = true; }
            else if (ctrl && shift && e.Key == WpfKey.C && !string.IsNullOrEmpty(_translatedBox.Text))
            {
                ClipboardAndFileService.CopyTextToClipboard(_translatedBox.Text);
                ToastNotificationWindow.Show(Strings.Tr("已复制译文", "Copied translation"));
                e.Handled = true;
            }
        };

        ContentRendered += async (_, _) =>
        {
            if (_sourceImage != null) await RunOcrAsync();
            else UpdateQrLink(_sourceBox.Text);

            if (autoTranslate && !string.IsNullOrWhiteSpace(_sourceBox.Text))
                await RunTranslateAsync();
        };
    }

    private static Border WrapTextCard(MagpieTheme theme, System.Windows.Controls.TextBox box)
    {
        box.BorderThickness = new Thickness(0);
        box.Background = WpfBrushes.Transparent;
        return new Border
        {
            Background = theme.CardBg,
            BorderBrush = theme.CardBorder,
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(2),
            Child = box
        };
    }

    public void SetPreviewTranslationForSnapshot(string translated, string meta)
    {
        _translationPane.Visibility = Visibility.Visible;
        _translatedBox.Text = translated;
        _metaLabel.Text = meta;
    }

    private async Task RunOcrAsync()
    {
        if (_sourceImage == null) return;
        _metaLabel.Text = Strings.Tr("端侧离线识别中…", "Recognizing offline...");
        try
        {
            var res = await WindowsOcrService.RecognizeAsync(_sourceImage, _config.OcrLanguage, _config.OcrMergeParagraphLines);
            _sourceBox.Text = res.Text;
            _metaLabel.Text = Strings.Tr($"离线 OCR · {res.LanguageUsed}", $"Offline OCR · {res.LanguageUsed}");
            UpdateQrLink(res.QrCodeText ?? res.Text);
        }
        catch (Exception ex)
        {
            _metaLabel.Text = ex.Message;
        }
    }

    private void UpdateQrLink(string text)
    {
        if (OcrTextFormatter.TryExtractOpenableUrl(text, out var url))
        {
            _detectedUrl = url;
            _openQrBtn.Visibility = Visibility.Visible;
            _openQrBtn.ToolTip = url;
        }
        else
        {
            _detectedUrl = null;
            _openQrBtn.Visibility = Visibility.Collapsed;
        }
    }

    private async Task RunTranslateAsync()
    {
        var src = _sourceBox.Text.Trim();
        if (string.IsNullOrEmpty(src)) return;

        if (_translationPane.Visibility != Visibility.Visible)
        {
            _translationPane.Visibility = Visibility.Visible;
            Width = Math.Max(Width, 800);
        }

        if (TranslationPrivacyPolicy.RequiresOnlineConsent(_config))
        {
            if (!PromptOnlineTranslationConsent())
            {
                _translatedBox.Text = Strings.Tr(
                    "已取消在线翻译（未向任何外部服务发送文本）。可在「设置 → OCR 与翻译」中配置本地离线模型。",
                    "Online translation cancelled (no text was sent externally). You can switch to a local offline model in Settings.");
                _metaLabel.Text = Strings.Tr("未外发数据", "No external request sent");
                return;
            }
        }

        _translatedBox.Text = Strings.Tr("翻译中…", "Translating...");
        try
        {
            var (translated, provider) = await TranslationService.TranslateAsync(src, _config);
            _translatedBox.Text = translated;
            _metaLabel.Text = Strings.Tr($"{provider} · Ctrl+Enter 重译", $"{provider} · Ctrl+Enter");
        }
        catch (Exception ex)
        {
            _translatedBox.Text = ex.Message;
        }
    }

    private bool PromptOnlineTranslationConsent()
    {
        var theme = MagpieTheme.Current;
        var approved = false;

        var dlg = new Window
        {
            Owner = this,
            Title = Strings.Tr("在线翻译数据流向说明", "Online Translation Data Disclosure"),
            WindowStyle = WindowStyle.None,
            ResizeMode = ResizeMode.NoResize,
            SizeToContent = SizeToContent.Height,
            Width = 480,
            WindowStartupLocation = WindowStartupLocation.CenterOwner,
            Background = theme.CanvasBg,
            Foreground = theme.InkPrimary,
            Topmost = true
        };
        MagpieUiKit.ApplyCrispRenderingAndChrome(dlg, resizable: false);
        dlg.Loaded += (_, _) =>
        {
            var hwnd = new WindowInteropHelper(dlg).Handle;
            NativeMethods.ApplyWindows11WindowStyle(hwnd, theme.IsDark, rounded: true);
        };

        var primaryVendor = _config.TranslationProvider == TranslationProvider.GoogleFree
            ? "Google Translate (translate.googleapis.com)"
            : "Microsoft Translator (api-edge.cognitive.microsofttranslator.com)";

        var bodyText = new TextBlock
        {
            Text = Strings.Tr(
                $"• 文字识别（OCR）已在本机 100% 离线完成，图片不会上传。\n" +
                $"• 若继续使用在线翻译，编辑框内的待译文本将通过 HTTPS POST 请求正文发送至 {primaryVendor}（不在 URL 参数中附带原文）。\n" +
                $"• 您也可以选择切换为本地离线模型（Ollama / OpenAI 兼容接口：{ _config.LocalTranslateEndpoint }），全程不向外部云服务发送文本。",
                $"• OCR ran 100% offline on your device; screenshots are never uploaded.\n" +
                $"• Continuing with online translation sends the source text via HTTPS POST body to {primaryVendor} (never in URL query strings).\n" +
                $"• Or switch to a local offline model ({_config.LocalTranslateEndpoint}) so no text leaves your machine."),
            Foreground = theme.InkSecondary,
            FontFamily = MagpieTheme.UiFont,
            FontSize = 12.5,
            LineHeight = 20,
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(0, 8, 0, 14)
        };

        var allowSingleBtn = MagpieUiKit.CreateSolidButton(
            theme,
            Strings.Tr("仅允许当前服务商（不跨商回退）", "Allow Selected Vendor Only"),
            () =>
            {
                _config.OnlineTranslationConsentGranted = true;
                _config.AllowTranslationProviderFallback = false;
                if (_config.TranslationProvider == TranslationProvider.AutoFree)
                    _config.TranslationProvider = TranslationProvider.BingFree;
                _config.Save();
                approved = true;
                dlg.Close();
            },
            height: 30);

        var allowFallbackBtn = MagpieUiKit.CreateOutlineButton(
            theme,
            Strings.Tr("允许并启用备用回退 (Microsoft ↔ Google)", "Allow + Enable Fallback"),
            () =>
            {
                _config.OnlineTranslationConsentGranted = true;
                _config.AllowTranslationProviderFallback = true;
                _config.Save();
                approved = true;
                dlg.Close();
            },
            height: 30);
        allowFallbackBtn.Margin = new Thickness(0, 7, 0, 0);

        var useLocalBtn = MagpieUiKit.CreateOutlineButton(
            theme,
            Strings.Tr("改用本地离线模型（不外发数据）", "Switch to Local Offline Model"),
            () =>
            {
                _config.TranslationProvider = TranslationProvider.LocalOpenAICompatible;
                _config.AllowTranslationProviderFallback = false;
                _config.Save();
                approved = true;
                dlg.Close();
            },
            height: 30);
        useLocalBtn.Margin = new Thickness(0, 7, 0, 0);

        var cancelBtn = MagpieUiKit.CreateOutlineButton(
            theme,
            Strings.Tr("取消（不发送请求）", "Cancel (Send Nothing)"),
            () =>
            {
                approved = false;
                dlg.Close();
            },
            height: 28);
        cancelBtn.Margin = new Thickness(0, 10, 0, 0);

        var inner = new StackPanel { Margin = new Thickness(20, 18, 20, 18) };
        inner.Children.Add(new TextBlock
        {
            Text = Strings.Tr("确认在线翻译数据接收方", "Confirm Translation Data Recipient"),
            Foreground = theme.InkPrimary,
            FontFamily = MagpieTheme.UiFont,
            FontSize = 15,
            FontWeight = FontWeights.SemiBold
        });
        inner.Children.Add(bodyText);
        inner.Children.Add(allowSingleBtn);
        inner.Children.Add(allowFallbackBtn);
        inner.Children.Add(useLocalBtn);
        inner.Children.Add(cancelBtn);

        dlg.PreviewKeyDown += (_, e) =>
        {
            if (e.Key == WpfKey.Escape)
            {
                approved = false;
                dlg.Close();
                e.Handled = true;
            }
        };

        dlg.Content = new Border
        {
            Background = theme.CardBg,
            BorderBrush = theme.CardBorder,
            BorderThickness = new Thickness(1),
            Child = inner
        };
        dlg.ShowDialog();
        return approved;
    }
}
