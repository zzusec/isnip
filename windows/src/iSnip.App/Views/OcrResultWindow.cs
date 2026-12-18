using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using iSnip.App.Interop;
using iSnip.App.Services;
using iSnip.Core.Imaging;
using iSnip.Core.L10n;
using iSnip.Core.Models;
using iSnip.Core.Ocr;
using WpfBrushes = System.Windows.Media.Brushes;
using WpfKey = System.Windows.Input.Key;

namespace iSnip.App.Views;

/// <summary>
/// Dual-pane Offline OCR, QR Code Link Opener & Zero-API-Key Translation floating window.
/// Supports Ctrl+Enter re-translate, Ctrl+Shift+C copy translation, Esc close.
/// </summary>
public sealed class OcrResultWindow : Window
{
    private readonly AppConfig _config;
    private readonly PixelBufferRgba? _sourceImage;
    private readonly System.Windows.Controls.TextBox _sourceBox;
    private readonly System.Windows.Controls.TextBox _translatedBox;
    private readonly Border _translationPane;
    private readonly TextBlock _metaLabel;
    private readonly System.Windows.Controls.Button _openQrBtn;
    private readonly System.Windows.Controls.ComboBox _langCombo;
    private string? _detectedUrl;

    public OcrResultWindow(AppConfig config, PixelBufferRgba? sourceImage, string initialText = "", bool autoTranslate = false)
    {
        _config = config;
        _sourceImage = sourceImage;
        var theme = MagpieTheme.Current;

        Title = Strings.Tr("iSnip · 文字识别与翻译", "iSnip · OCR & Translation");
        Width = autoTranslate ? 780 : 480;
        Height = 420;
        MinWidth = 400;
        MinHeight = 300;
        Topmost = true;
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        Background = theme.CanvasBg;
        Foreground = theme.InkPrimary;

        Loaded += (_, _) =>
        {
            var hwnd = new WindowInteropHelper(this).Handle;
            NativeMethods.ApplyWindows11WindowStyle(hwnd, theme.IsDark, rounded: true);
        };

        // Top toolbar
        var topBar = new DockPanel { Margin = new Thickness(14, 12, 14, 8) };

        _langCombo = new System.Windows.Controls.ComboBox
        {
            Width = 115,
            Height = 28,
            Visibility = sourceImage != null ? Visibility.Visible : Visibility.Collapsed
        };
        foreach (var opt in Enum.GetValues<OcrLanguageOption>())
            _langCombo.Items.Add(opt);
        _langCombo.SelectedItem = _config.OcrLanguage;
        _langCombo.SelectionChanged += async (_, _) =>
        {
            if (_langCombo.SelectedItem is OcrLanguageOption opt && _sourceImage != null)
            {
                _config.OcrLanguage = opt;
                _config.Save();
                await RunOcrAsync();
            }
        };

        var copySrcBtn = MakeButton(Strings.Tr("复制原文", "Copy"), () =>
        {
            var txt = _sourceBox?.Text;
            if (!string.IsNullOrEmpty(txt))
            {
                System.Windows.Clipboard.SetText(txt);
                ToastNotificationWindow.Show(Strings.Tr("已复制识别文字", "Copied OCR text"));
            }
        });

        var translateBtn = MakeButton(Strings.Tr("翻译", "Translate"), async () => await RunTranslateAsync(), accent: true);

        _openQrBtn = MakeButton(Strings.Tr("打开二维码链接", "Open QR Link"), () =>
        {
            if (!string.IsNullOrEmpty(_detectedUrl))
                StartupAndUpdateService.OpenUrl(_detectedUrl);
        });
        _openQrBtn.Visibility = Visibility.Collapsed;

        var leftControls = new StackPanel { Orientation = System.Windows.Controls.Orientation.Horizontal };
        leftControls.Children.Add(_langCombo);
        leftControls.Children.Add(copySrcBtn);
        leftControls.Children.Add(translateBtn);
        leftControls.Children.Add(_openQrBtn);
        DockPanel.SetDock(leftControls, Dock.Left);
        topBar.Children.Add(leftControls);

        _metaLabel = new TextBlock
        {
            Foreground = theme.InkSecondary,
            FontSize = 11.5,
            VerticalAlignment = VerticalAlignment.Center,
            HorizontalAlignment = System.Windows.HorizontalAlignment.Right
        };
        topBar.Children.Add(_metaLabel);

        // Source text pane
        _sourceBox = new System.Windows.Controls.TextBox
        {
            Text = initialText,
            AcceptsReturn = true,
            TextWrapping = TextWrapping.Wrap,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            Background = theme.CardBg,
            Foreground = theme.InkPrimary,
            CaretBrush = theme.InkPrimary,
            BorderBrush = theme.CardBorder,
            BorderThickness = new Thickness(1),
            Padding = new Thickness(12),
            FontFamily = new System.Windows.Media.FontFamily("Microsoft YaHei UI, Segoe UI"),
            FontSize = 14
        };

        // Translation pane
        _translatedBox = new System.Windows.Controls.TextBox
        {
            IsReadOnly = true,
            AcceptsReturn = true,
            TextWrapping = TextWrapping.Wrap,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            Background = theme.SubtleSurface,
            Foreground = theme.InkPrimary,
            BorderBrush = theme.CardBorder,
            BorderThickness = new Thickness(1),
            Padding = new Thickness(12),
            FontFamily = new System.Windows.Media.FontFamily("Microsoft YaHei UI, Segoe UI"),
            FontSize = 14
        };

        var copyTransBtn = MakeButton(Strings.Tr("复制译文 (Ctrl+Shift+C)", "Copy Translation"), () =>
        {
            if (!string.IsNullOrEmpty(_translatedBox.Text))
            {
                System.Windows.Clipboard.SetText(_translatedBox.Text);
                ToastNotificationWindow.Show(Strings.Tr("已复制译文", "Copied translation"));
            }
        });
        copyTransBtn.HorizontalAlignment = System.Windows.HorizontalAlignment.Right;
        copyTransBtn.Margin = new Thickness(0, 8, 0, 0);

        var transStack = new DockPanel();
        DockPanel.SetDock(copyTransBtn, Dock.Bottom);
        transStack.Children.Add(copyTransBtn);
        transStack.Children.Add(_translatedBox);

        _translationPane = new Border
        {
            Margin = new Thickness(10, 0, 0, 0),
            Visibility = autoTranslate ? Visibility.Visible : Visibility.Collapsed,
            Child = transStack
        };

        var grid = new Grid { Margin = new Thickness(14, 0, 14, 14) };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Grid.SetColumn(_sourceBox, 0);
        Grid.SetColumn(_translationPane, 1);
        _translationPane.Width = 340;
        grid.Children.Add(_sourceBox);
        grid.Children.Add(_translationPane);

        var root = new DockPanel();
        DockPanel.SetDock(topBar, Dock.Top);
        root.Children.Add(topBar);
        root.Children.Add(grid);
        Content = root;

        PreviewKeyDown += async (_, e) =>
        {
            var ctrl = Keyboard.Modifiers.HasFlag(ModifierKeys.Control);
            var shift = Keyboard.Modifiers.HasFlag(ModifierKeys.Shift);
            if (e.Key == WpfKey.Escape) { Close(); e.Handled = true; }
            else if (ctrl && e.Key == WpfKey.Enter) { await RunTranslateAsync(); e.Handled = true; }
            else if (ctrl && shift && e.Key == WpfKey.C && !string.IsNullOrEmpty(_translatedBox.Text))
            {
                System.Windows.Clipboard.SetText(_translatedBox.Text);
                ToastNotificationWindow.Show(Strings.Tr("已复制译文", "Copied translation"));
                e.Handled = true;
            }
        };

        ContentRendered += async (_, _) =>
        {
            if (_sourceImage != null)
                await RunOcrAsync();
            else
                UpdateQrLink(_sourceBox.Text);

            if (autoTranslate && !string.IsNullOrWhiteSpace(_sourceBox.Text))
                await RunTranslateAsync();
        };
    }

    private static System.Windows.Controls.Button MakeButton(string text, Action onClick, bool accent = false)
    {
        var theme = MagpieTheme.Current;
        var b = new System.Windows.Controls.Button
        {
            Content = text,
            Height = 28,
            Padding = new Thickness(10, 0, 10, 0),
            Margin = new Thickness(4, 0, 4, 0),
            Background = accent ? theme.Accent : theme.CardBg,
            Foreground = accent ? WpfBrushes.White : theme.InkPrimary,
            BorderBrush = theme.CardBorder,
            BorderThickness = new Thickness(1),
            FontSize = 12,
            Cursor = System.Windows.Input.Cursors.Hand
        };
        b.Click += (_, _) => onClick();
        return b;
    }

    private async Task RunOcrAsync()
    {
        if (_sourceImage == null) return;
        _metaLabel.Text = Strings.Tr("离线识别中…", "Recognizing offline...");
        try
        {
            var res = await WindowsOcrService.RecognizeAsync(_sourceImage, _config.OcrLanguage, _config.OcrMergeParagraphLines);
            _sourceBox.Text = res.Text;
            _metaLabel.Text = Strings.Tr($"离线 OCR ({res.LanguageUsed})", $"Offline OCR ({res.LanguageUsed})");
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
            Width = Math.Max(Width, 780);
        }

        _translatedBox.Text = Strings.Tr("翻译中…", "Translating...");
        try
        {
            var (translated, provider) = await TranslationService.TranslateAsync(src, _config);
            _translatedBox.Text = translated;
            _metaLabel.Text = Strings.Tr($"译文来源：{provider}（Ctrl+Enter 重译）", $"Via {provider} (Ctrl+Enter)");
        }
        catch (Exception ex)
        {
            _translatedBox.Text = ex.Message;
        }
    }
}
