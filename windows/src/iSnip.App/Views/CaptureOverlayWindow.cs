using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using iSnip.App.Interop;
using iSnip.App.Services;
using iSnip.Core.Imaging;
using iSnip.Core.L10n;
using iSnip.Core.Models;
using MediaColor = System.Windows.Media.Color;
using MediaPen = System.Windows.Media.Pen;
using WpfBrushes = System.Windows.Media.Brushes;
using WpfKey = System.Windows.Input.Key;
using WpfKeyEventArgs = System.Windows.Input.KeyEventArgs;
using WpfMouseEventArgs = System.Windows.Input.MouseEventArgs;
using WpfPoint = System.Windows.Point;
using WpfRect = System.Windows.Rect;

namespace iSnip.App.Views;

public enum CaptureStartMode
{
    Normal,
    Window,
    OcrDirect,
    TranslateDirect
}

public sealed class CaptureOverlayWindow : Window
{
    private readonly AppConfig _config;
    private readonly ScreenSnapshot _snapshot;
    private readonly List<WindowSnapCandidate> _windows;
    private readonly AnnotationDocument _doc = new();
    private readonly CaptureCanvas _canvas;
    private readonly Border _toolbar;
    private readonly Border _subToolbar;
    private readonly System.Windows.Controls.TextBox _inlineTextBox;
    private readonly CaptureStartMode _startMode;

    private bool _windowMode;
    private int _windowDepthIndex;
    private WindowSnapCandidate? _hoveredWindow;
    private WindowSnapCandidate? _lockedWindow;

    private ASRect _selection;
    private bool _hasSelection;
    private bool _isDraggingSelection;
    private bool _isMovingSelection;
    private ResizeHandle? _activeResizeHandle;
    private ASPoint _dragOrigin;
    private ASRect _dragInitialRect;

    private AnnotationTool? _activeTool;
    private AnnotationItem? _drawingItem;
    private AnnotationItem? _draggingAnnotation;
    private ASPoint _lastMousePt;
    private double _dpiScaleX = 1.0;
    private double _dpiScaleY = 1.0;

    public event Action<PixelBufferRgba>? PinRequested;
    public event Action<PixelRect, nint>? LongshotRequested;
    public event Action<PixelRect, nint>? RecordRequested;
    public event Action<PixelBufferRgba, bool>? OcrRequested;

    public CaptureOverlayWindow(
        AppConfig config,
        ScreenSnapshot snapshot,
        List<WindowSnapCandidate> windows,
        CaptureStartMode startMode = CaptureStartMode.Normal)
    {
        _config = config;
        _snapshot = snapshot;
        _windows = windows;
        _startMode = startMode;
        _windowMode = startMode == CaptureStartMode.Window;

        WindowStyle = WindowStyle.None;
        ResizeMode = ResizeMode.NoResize;
        Topmost = true;
        ShowInTaskbar = false;
        AllowsTransparency = false;
        Background = WpfBrushes.Black;
        Cursor = System.Windows.Input.Cursors.Cross;

        var root = new Canvas();
        _canvas = new CaptureCanvas(this);
        root.Children.Add(_canvas);

        _toolbar = BuildMainToolbar();
        _toolbar.Visibility = Visibility.Collapsed;
        root.Children.Add(_toolbar);

        _subToolbar = BuildSubToolbar();
        _subToolbar.Visibility = Visibility.Collapsed;
        root.Children.Add(_subToolbar);

        _inlineTextBox = new System.Windows.Controls.TextBox
        {
            Visibility = Visibility.Collapsed,
            AcceptsReturn = true,
            Background = new SolidColorBrush(MediaColor.FromArgb(190, 20, 20, 24)),
            Foreground = WpfBrushes.White,
            CaretBrush = WpfBrushes.White,
            BorderBrush = MagpieTheme.Current.Accent,
            BorderThickness = new Thickness(1.5),
            Padding = new Thickness(6, 4, 6, 4),
            MinWidth = 100,
            FontFamily = new System.Windows.Media.FontFamily("Microsoft YaHei UI, Segoe UI"),
            FontWeight = FontWeights.SemiBold
        };
        _inlineTextBox.KeyDown += InlineTextBox_KeyDown;
        root.Children.Add(_inlineTextBox);

        Content = root;

        Loaded += (_, _) =>
        {
            var src = PresentationSource.FromVisual(this);
            if (src?.CompositionTarget != null)
            {
                _dpiScaleX = src.CompositionTarget.TransformToDevice.M11;
                _dpiScaleY = src.CompositionTarget.TransformToDevice.M22;
            }
            Left = _snapshot.VirtualLeft / _dpiScaleX;
            Top = _snapshot.VirtualTop / _dpiScaleY;
            Width = _snapshot.Width / _dpiScaleX;
            Height = _snapshot.Height / _dpiScaleY;
            _canvas.Width = Width;
            _canvas.Height = Height;
            Activate();
            Focus();
            _canvas.InvalidateVisual();
        };

        PreviewKeyDown += OnPreviewKeyDown;
    }

    private ASPoint ToPhysical(WpfPoint dip) => new(dip.X * _dpiScaleX, dip.Y * _dpiScaleY);
    private WpfPoint ToDip(ASPoint px) => new(px.X / _dpiScaleX, px.Y / _dpiScaleY);
    private WpfRect ToDipRect(ASRect px) => new(px.X / _dpiScaleX, px.Y / _dpiScaleY, px.Width / _dpiScaleX, px.Height / _dpiScaleY);

    private RgbaColor CurrentColor => _config.Swatches[Math.Clamp(_config.SelectedColorIndex, 0, _config.Swatches.Count - 1)];

    private Border BuildMainToolbar()
    {
        var theme = MagpieTheme.Current;
        var panel = new StackPanel { Orientation = System.Windows.Controls.Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };

        void AddSep() => panel.Children.Add(new Border
        {
            Width = 1,
            Height = 20,
            Margin = new Thickness(4, 0, 4, 0),
            Background = theme.RowDivider
        });

        System.Windows.Controls.Button MakeBtn(string label, string tip, Action onClick, bool accent = false)
        {
            var btn = new System.Windows.Controls.Button
            {
                Content = label,
                ToolTip = tip,
                Height = 28,
                MinWidth = 28,
                Padding = new Thickness(7, 0, 7, 0),
                Margin = new Thickness(1, 0, 1, 0),
                Background = accent ? theme.Accent : WpfBrushes.Transparent,
                Foreground = accent ? WpfBrushes.White : theme.InkPrimary,
                BorderThickness = new Thickness(0),
                FontSize = 12,
                FontFamily = new System.Windows.Media.FontFamily("Segoe UI, Microsoft YaHei UI"),
                Cursor = System.Windows.Input.Cursors.Hand
            };
            btn.Click += (_, _) => onClick();
            return btn;
        }

        // 10 Vector annotation tools
        (AnnotationTool Tool, string Glyph, string Key)[] tools =
        [
            (AnnotationTool.Rect, "▭", "tool.rect"),
            (AnnotationTool.Ellipse, "○", "tool.ellipse"),
            (AnnotationTool.Line, "╱", "tool.line"),
            (AnnotationTool.Arrow, "↗", "tool.arrow"),
            (AnnotationTool.Freehand, "✎", "tool.freehand"),
            (AnnotationTool.Highlight, "🖍", "tool.highlight"),
            (AnnotationTool.Blur, "▦", "tool.blur"),
            (AnnotationTool.Glow, "◉", "tool.glow"),
            (AnnotationTool.Number, "①", "tool.number"),
            (AnnotationTool.Text, "T", "tool.text")
        ];

        foreach (var (tool, glyph, key) in tools)
        {
            if (!_config.IsToolbarSlotVisible(key)) continue;
            var t = tool;
            panel.Children.Add(MakeBtn(glyph, $"{t.DisplayName()} ({(int)t + 1})", () => SelectTool(t)));
        }

        AddSep();
        if (_config.IsToolbarSlotVisible("edit.undo"))
            panel.Children.Add(MakeBtn("↶", Strings.Tr("撤销 (Ctrl+Z)", "Undo (Ctrl+Z)"), DoUndo));
        if (_config.IsToolbarSlotVisible("edit.redo"))
            panel.Children.Add(MakeBtn("↷", Strings.Tr("重做 (Ctrl+Shift+Z)", "Redo (Ctrl+Shift+Z)"), DoRedo));

        AddSep();
        if (_config.IsToolbarSlotVisible("output.pin"))
            panel.Children.Add(MakeBtn("📌", Strings.Tr("置顶贴图", "Pin"), CommitPin));
        if (_config.IsToolbarSlotVisible("output.longshot"))
            panel.Children.Add(MakeBtn("↕", Strings.Tr("页面长截图 (S)", "Longshot (S)"), CommitLongshot));
        if (_config.IsToolbarSlotVisible("output.record"))
            panel.Children.Add(MakeBtn("●", Strings.Tr("录屏 (V)", "Record (V)"), CommitRecord));
        if (_config.IsToolbarSlotVisible("output.ocr"))
            panel.Children.Add(MakeBtn("文", Strings.Tr("OCR 识字 (T)", "OCR (T)"), () => CommitOcr(false)));

        AddSep();
        if (_config.IsToolbarSlotVisible("file.save"))
            panel.Children.Add(MakeBtn("↓", Strings.Tr("静默保存 (Ctrl+S) / Shift+Ctrl+S 另存为", "Save (Ctrl+S)"), () => CommitSave(false)));
        if (_config.IsToolbarSlotVisible("file.copy"))
            panel.Children.Add(MakeBtn("✓ " + Strings.Tr("复制", "Copy"), Strings.Tr("复制到剪贴板 (Enter)", "Copy (Enter)"), CommitCopy, accent: true));

        return new Border
        {
            Background = theme.CardBg,
            BorderBrush = theme.CardBorder,
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(6, 4, 6, 4),
            Effect = new System.Windows.Media.Effects.DropShadowEffect { BlurRadius = 16, ShadowDepth = 4, Opacity = 0.25, Color = Colors.Black },
            Child = panel
        };
    }

    private Border BuildSubToolbar()
    {
        var theme = MagpieTheme.Current;
        var panel = new StackPanel { Orientation = System.Windows.Controls.Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };

        // Stroke width presets
        foreach (var w in new[] { 2.0, 3.0, 5.0, 8.0 })
        {
            var widthVal = w;
            var b = new System.Windows.Controls.Button
            {
                Content = new System.Windows.Shapes.Ellipse
                {
                    Width = widthVal + 4,
                    Height = widthVal + 4,
                    Fill = theme.InkPrimary
                },
                Width = 26,
                Height = 26,
                Margin = new Thickness(2, 0, 2, 0),
                Background = WpfBrushes.Transparent,
                BorderThickness = new Thickness(0),
                ToolTip = Strings.Tr($"线宽 {widthVal}px", $"Width {widthVal}px"),
                Cursor = System.Windows.Input.Cursors.Hand
            };
            b.Click += (_, _) =>
            {
                _config.StrokeWidth = widthVal;
                _config.FontSize = 14 + widthVal * 1.5;
                _config.BlurRadius = (int)(8 + widthVal * 2.5);
                _config.Save();
            };
            panel.Children.Add(b);
        }

        // Fill toggle
        var fillBtn = new System.Windows.Controls.Button
        {
            Content = Strings.Tr("填充", "Fill"),
            Height = 24,
            Padding = new Thickness(6, 0, 6, 0),
            Margin = new Thickness(4, 0, 6, 0),
            Background = theme.SubtleSurface,
            Foreground = theme.InkPrimary,
            BorderThickness = new Thickness(0),
            FontSize = 11,
            Cursor = System.Windows.Input.Cursors.Hand
        };
        fillBtn.Click += (_, _) =>
        {
            _config.FillShape = !_config.FillShape;
            fillBtn.Background = _config.FillShape ? theme.Accent : theme.SubtleSurface;
            fillBtn.Foreground = _config.FillShape ? WpfBrushes.White : theme.InkPrimary;
            _config.Save();
        };
        panel.Children.Add(fillBtn);

        // Quick colors + HSV spectrum colors
        for (var i = 0; i < ColorPalette.QuickColors.Length; i++)
        {
            var col = ColorPalette.QuickColors[i];
            var btn = new System.Windows.Controls.Button
            {
                Width = 18,
                Height = 18,
                Margin = new Thickness(2, 0, 2, 0),
                Background = new SolidColorBrush(AnnotationRendererWpf.ToMediaColor(col)),
                BorderBrush = theme.CardBorder,
                BorderThickness = new Thickness(1),
                ToolTip = col.HexString,
                Cursor = System.Windows.Input.Cursors.Hand
            };
            btn.Click += (_, _) =>
            {
                _config.Swatches[_config.SelectedColorIndex] = col;
                _config.Save();
            };
            panel.Children.Add(btn);
        }

        return new Border
        {
            Background = theme.CardBg,
            BorderBrush = theme.CardBorder,
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(8),
            Padding = new Thickness(8, 4, 8, 4),
            Child = panel
        };
    }

    private void SelectTool(AnnotationTool tool)
    {
        CommitInlineText();
        _activeTool = (_activeTool == tool) ? null : tool;
        _config.LastTool = tool;
        _subToolbar.Visibility = _activeTool.HasValue ? Visibility.Visible : Visibility.Collapsed;
        PositionToolbars();
        _canvas.InvalidateVisual();
    }

    private void PositionToolbars()
    {
        if (!_hasSelection)
        {
            _toolbar.Visibility = Visibility.Collapsed;
            _subToolbar.Visibility = Visibility.Collapsed;
            return;
        }

        _toolbar.Visibility = Visibility.Visible;
        _toolbar.Measure(new System.Windows.Size(double.PositiveInfinity, double.PositiveInfinity));
        var tbW = _toolbar.DesiredSize.Width;
        var tbH = _toolbar.DesiredSize.Height;

        var selDip = ToDipRect(_selection);
        var x = Math.Clamp(selDip.Right - tbW, 8, Math.Max(8, Width - tbW - 8));
        var y = selDip.Bottom + 8;
        if (y + tbH + 46 > Height)
            y = Math.Max(8, selDip.Top - tbH - 8);

        Canvas.SetLeft(_toolbar, x);
        Canvas.SetTop(_toolbar, y);

        if (_subToolbar.Visibility == Visibility.Visible)
        {
            _subToolbar.Measure(new System.Windows.Size(double.PositiveInfinity, double.PositiveInfinity));
            var subX = Math.Clamp(x, 8, Math.Max(8, Width - _subToolbar.DesiredSize.Width - 8));
            var subY = y + tbH + 6;
            if (subY + _subToolbar.DesiredSize.Height > Height)
                subY = Math.Max(8, y - _subToolbar.DesiredSize.Height - 6);
            Canvas.SetLeft(_subToolbar, subX);
            Canvas.SetTop(_subToolbar, subY);
        }
    }

    private void CommitInlineText()
    {
        if (_inlineTextBox.Visibility != Visibility.Visible) return;
        var text = _inlineTextBox.Text.Trim();
        var dipX = Canvas.GetLeft(_inlineTextBox);
        var dipY = Canvas.GetTop(_inlineTextBox);
        _inlineTextBox.Visibility = Visibility.Collapsed;
        _inlineTextBox.Text = "";
        if (!string.IsNullOrEmpty(text))
        {
            var pt = ToPhysical(new WpfPoint(dipX, dipY));
            _doc.AddItem(new AnnotationItem
            {
                Tool = AnnotationTool.Text,
                Color = CurrentColor,
                FontSize = _config.FontSize * _dpiScaleX,
                Start = pt,
                End = pt,
                Text = text
            });
            _canvas.InvalidateVisual();
        }
    }

    private void InlineTextBox_KeyDown(object sender, WpfKeyEventArgs e)
    {
        if (e.Key == WpfKey.Escape)
        {
            _inlineTextBox.Visibility = Visibility.Collapsed;
            _inlineTextBox.Text = "";
            e.Handled = true;
        }
        else if (e.Key == WpfKey.Enter && Keyboard.Modifiers.HasFlag(ModifierKeys.Control))
        {
            CommitInlineText();
            e.Handled = true;
        }
    }

    private PixelBufferRgba BuildFinalImage()
    {
        CommitInlineText();
        if (_lockedWindow != null)
        {
            var winImg = ScreenCaptureService.CaptureWindowIndependent(_lockedWindow.WindowHandle);
            if (winImg != null)
            {
                var offsetRect = new PixelRect(0, 0, winImg.Width, winImg.Height);
                var shifted = _doc.Items.Select(i =>
                {
                    var c = i.Clone();
                    c.Translate(-_selection.X, -_selection.Y);
                    return c;
                }).ToList();
                return AnnotationRendererWpf.RenderFlattened(winImg, offsetRect, shifted);
            }
        }

        var crop = new PixelRect(
            (int)Math.Round(_selection.X),
            (int)Math.Round(_selection.Y),
            Math.Max(1, (int)Math.Round(_selection.Width)),
            Math.Max(1, (int)Math.Round(_selection.Height)));
        return AnnotationRendererWpf.RenderFlattened(_snapshot.Pixels, crop, _doc.Items);
    }

    private PixelRect CurrentScreenPixelRect => new(
        _snapshot.VirtualLeft + (int)Math.Round(_selection.X),
        _snapshot.VirtualTop + (int)Math.Round(_selection.Y),
        Math.Max(2, (int)Math.Round(_selection.Width)),
        Math.Max(2, (int)Math.Round(_selection.Height)));

    private void CommitCopy()
    {
        if (!_hasSelection) return;
        var img = BuildFinalImage();
        Close();
        ClipboardAndFileService.CopyImageWithSmartCompression(img, _config, msg => ToastNotificationWindow.Show(msg));
    }

    private void CommitSave(bool saveAs)
    {
        if (!_hasSelection) return;
        var img = BuildFinalImage();
        Close();
        if (saveAs)
            ClipboardAndFileService.SaveImageAsDialog(img, _config, "iSnip", msg => ToastNotificationWindow.Show(msg));
        else
            ClipboardAndFileService.SaveImageSilently(img, _config, "iSnip", msg => ToastNotificationWindow.Show(msg));
    }

    private void CommitPin()
    {
        if (!_hasSelection) return;
        var img = BuildFinalImage();
        Close();
        PinRequested?.Invoke(img);
    }

    private void CommitLongshot()
    {
        if (!_hasSelection) return;
        var rect = CurrentScreenPixelRect;
        var hwnd = _lockedWindow?.WindowHandle ?? 0;
        Close();
        LongshotRequested?.Invoke(rect, hwnd);
    }

    private void CommitRecord()
    {
        if (!_hasSelection) return;
        var rect = CurrentScreenPixelRect;
        var hwnd = _lockedWindow?.WindowHandle ?? 0;
        Close();
        RecordRequested?.Invoke(rect, hwnd);
    }

    private void CommitOcr(bool autoTranslate)
    {
        if (!_hasSelection) return;
        var img = BuildFinalImage();
        Close();
        OcrRequested?.Invoke(img, autoTranslate);
    }

    private void DoUndo()
    {
        if (_doc.Undo()) _canvas.InvalidateVisual();
    }

    private void DoRedo()
    {
        if (_doc.Redo()) _canvas.InvalidateVisual();
    }

    private void OnPreviewKeyDown(object sender, WpfKeyEventArgs e)
    {
        if (_inlineTextBox.Visibility == Visibility.Visible) return;

        var ctrl = Keyboard.Modifiers.HasFlag(ModifierKeys.Control);
        var shift = Keyboard.Modifiers.HasFlag(ModifierKeys.Shift);
        var alt = Keyboard.Modifiers.HasFlag(ModifierKeys.Alt);

        if (e.Key == WpfKey.Escape)
        {
            Close();
            e.Handled = true;
            return;
        }

        if (!_hasSelection)
        {
            if (e.Key == WpfKey.Space)
            {
                _windowMode = !_windowMode;
                _windowDepthIndex = 0;
                UpdateHoveredWindow(_lastMousePt);
                _canvas.InvalidateVisual();
                e.Handled = true;
                return;
            }
            if (e.Key == WpfKey.Tab && _windowMode)
            {
                _windowDepthIndex++;
                UpdateHoveredWindow(_lastMousePt);
                _canvas.InvalidateVisual();
                e.Handled = true;
                return;
            }
            if (e.Key == WpfKey.C)
            {
                var px = _snapshot.Pixels.GetPixel((int)_lastMousePt.X, (int)_lastMousePt.Y);
                var val = shift ? px.RgbString : px.HexString;
                System.Windows.Clipboard.SetText(val);
                ToastNotificationWindow.Show(Strings.Tr($"已复制色值 {val}", $"Copied color {val}"));
                Close();
                e.Handled = true;
                return;
            }
            return;
        }

        // With active selection
        if (e.Key == WpfKey.Enter) { CommitCopy(); e.Handled = true; return; }
        if (ctrl && e.Key == WpfKey.S) { CommitSave(shift); e.Handled = true; return; }
        if (ctrl && e.Key == WpfKey.C) { CommitCopy(); e.Handled = true; return; }
        if (ctrl && e.Key == WpfKey.Z) { if (shift) DoRedo(); else DoUndo(); e.Handled = true; return; }
        if (ctrl && e.Key == WpfKey.Y) { DoRedo(); e.Handled = true; return; }
        if (e.Key == WpfKey.Delete || e.Key == WpfKey.Back) { if (_doc.DeleteSelected()) _canvas.InvalidateVisual(); e.Handled = true; return; }

        if (!ctrl && !alt)
        {
            switch (e.Key)
            {
                case WpfKey.D1: SelectTool(AnnotationTool.Rect); e.Handled = true; return;
                case WpfKey.D2: SelectTool(AnnotationTool.Arrow); e.Handled = true; return;
                case WpfKey.D3: SelectTool(AnnotationTool.Text); e.Handled = true; return;
                case WpfKey.D4: SelectTool(AnnotationTool.Highlight); e.Handled = true; return;
                case WpfKey.D5: SelectTool(AnnotationTool.Blur); e.Handled = true; return;
                case WpfKey.D6: SelectTool(AnnotationTool.Glow); e.Handled = true; return;
                case WpfKey.D7: SelectTool(AnnotationTool.Number); e.Handled = true; return;
                case WpfKey.D8: SelectTool(AnnotationTool.Line); e.Handled = true; return;
                case WpfKey.D9: SelectTool(AnnotationTool.Ellipse); e.Handled = true; return;
                case WpfKey.D0: SelectTool(AnnotationTool.Freehand); e.Handled = true; return;
                case WpfKey.S: CommitLongshot(); e.Handled = true; return;
                case WpfKey.V: CommitRecord(); e.Handled = true; return;
                case WpfKey.T: CommitOcr(false); e.Handled = true; return;
                case WpfKey.C:
                    var px = _snapshot.Pixels.GetPixel((int)_lastMousePt.X, (int)_lastMousePt.Y);
                    var val = shift ? px.RgbString : px.HexString;
                    System.Windows.Clipboard.SetText(val);
                    ToastNotificationWindow.Show(Strings.Tr($"已复制色值 {val}", $"Copied color {val}"));
                    e.Handled = true;
                    return;
            }
        }

        // Alt + Arrow pixel-accurate resize
        if (alt)
        {
            var step = shift ? 5.0 : 1.0;
            if (e.Key == WpfKey.Right) _selection = _selection with { Width = _selection.Width + step };
            else if (e.Key == WpfKey.Left) _selection = _selection with { Width = Math.Max(4, _selection.Width - step) };
            else if (e.Key == WpfKey.Down) _selection = _selection with { Height = _selection.Height + step };
            else if (e.Key == WpfKey.Up) _selection = _selection with { Height = Math.Max(4, _selection.Height - step) };
            PositionToolbars();
            _canvas.InvalidateVisual();
            e.Handled = true;
        }
    }

    private void UpdateHoveredWindow(ASPoint physPt)
    {
        _hoveredWindow = WindowSnapResolver.ResolveCandidate(
            physPt,
            _windows,
            allowMaximizedSnap: _windowMode,
            depthIndex: _windowMode ? _windowDepthIndex : 0);
    }

    private ResizeHandle? HitTestResizeHandle(ASPoint physPt)
    {
        if (!_hasSelection) return null;
        var tol = 8.0 * _dpiScaleX;
        var pts = new (ResizeHandle H, ASPoint P)[]
        {
            (ResizeHandle.TopLeft, new(_selection.MinX, _selection.MinY)),
            (ResizeHandle.Top, new(_selection.MidX, _selection.MinY)),
            (ResizeHandle.TopRight, new(_selection.MaxX, _selection.MinY)),
            (ResizeHandle.Right, new(_selection.MaxX, _selection.MidY)),
            (ResizeHandle.BottomRight, new(_selection.MaxX, _selection.MaxY)),
            (ResizeHandle.Bottom, new(_selection.MidX, _selection.MaxY)),
            (ResizeHandle.BottomLeft, new(_selection.MinX, _selection.MaxY)),
            (ResizeHandle.Left, new(_selection.MinX, _selection.MidY))
        };
        foreach (var (h, p) in pts)
            if (physPt.DistanceTo(p) <= tol) return h;
        return null;
    }

    internal void HandleMouseDown(MouseButtonEventArgs e)
    {
        if (e.ChangedButton == MouseButton.Right)
        {
            if (_hasSelection)
            {
                _hasSelection = false;
                _lockedWindow = null;
                _activeTool = null;
                _doc.Items.Clear();
                PositionToolbars();
                _canvas.InvalidateVisual();
            }
            else
            {
                Close();
            }
            return;
        }

        if (e.ChangedButton != MouseButton.Left) return;
        CommitInlineText();

        var dip = e.GetPosition(_canvas);
        var pt = ToPhysical(dip);
        _lastMousePt = pt;

        // Double click inside selection copies immediately
        if (e.ClickCount == 2 && _hasSelection && _activeTool == null && _selection.Contains(pt))
        {
            CommitCopy();
            return;
        }

        if (!_hasSelection)
        {
            if (_windowMode && _hoveredWindow != null)
            {
                _lockedWindow = _hoveredWindow;
                _selection = _hoveredWindow.Rect;
                _hasSelection = true;
                HandleDirectModeAutoCommit();
                PositionToolbars();
                _canvas.InvalidateVisual();
                return;
            }

            _isDraggingSelection = true;
            _dragOrigin = pt;
            _selection = new ASRect(pt.X, pt.Y, 0, 0);
            _canvas.CaptureMouse();
            _canvas.InvalidateVisual();
            return;
        }

        // Active annotation tool
        if (_activeTool.HasValue && _selection.Contains(pt))
        {
            var tool = _activeTool.Value;
            if (tool == AnnotationTool.Text)
            {
                Canvas.SetLeft(_inlineTextBox, dip.X);
                Canvas.SetTop(_inlineTextBox, dip.Y);
                _inlineTextBox.FontSize = _config.FontSize;
                _inlineTextBox.Foreground = new SolidColorBrush(AnnotationRendererWpf.ToMediaColor(CurrentColor));
                _inlineTextBox.Visibility = Visibility.Visible;
                _inlineTextBox.Focus();
                return;
            }
            if (tool == AnnotationTool.Number)
            {
                _doc.AddItem(new AnnotationItem
                {
                    Tool = AnnotationTool.Number,
                    Color = CurrentColor,
                    StrokeWidth = _config.StrokeWidth * _dpiScaleX,
                    Start = pt,
                    End = pt,
                    NumberValue = _doc.NextNumberValue
                });
                _canvas.InvalidateVisual();
                return;
            }

            _drawingItem = new AnnotationItem
            {
                Tool = tool,
                Color = CurrentColor,
                StrokeWidth = _config.StrokeWidth * _dpiScaleX,
                CornerRadius = _config.CornerRadius * _dpiScaleX,
                Filled = _config.FillShape,
                BlurRadius = _config.BlurRadius,
                Start = pt,
                End = pt
            };
            if (tool is AnnotationTool.Freehand or AnnotationTool.Highlight)
                _drawingItem.Points.Add(pt);
            _canvas.CaptureMouse();
            _canvas.InvalidateVisual();
            return;
        }

        // Hit test existing annotation to select & drag
        var hit = _doc.HitTestTopmost(pt);
        if (hit != null)
        {
            _doc.SelectedId = hit.Id;
            _doc.RecordSnapshot();
            _draggingAnnotation = hit;
            _dragOrigin = pt;
            _canvas.CaptureMouse();
            _canvas.InvalidateVisual();
            return;
        }
        _doc.SelectedId = null;

        // Resize handle or move selection
        var handle = HitTestResizeHandle(pt);
        if (handle.HasValue)
        {
            _activeResizeHandle = handle;
            _dragOrigin = pt;
            _dragInitialRect = _selection;
            _lockedWindow = null;
            _canvas.CaptureMouse();
            return;
        }

        if (_selection.Contains(pt))
        {
            _isMovingSelection = true;
            _dragOrigin = pt;
            _dragInitialRect = _selection;
            _lockedWindow = null;
            _canvas.CaptureMouse();
        }
    }

    internal void HandleMouseMove(WpfMouseEventArgs e)
    {
        var dip = e.GetPosition(_canvas);
        var pt = ToPhysical(dip);
        var dx = pt.X - _lastMousePt.X;
        var dy = pt.Y - _lastMousePt.Y;
        _lastMousePt = pt;

        if (_isDraggingSelection)
        {
            _selection = ASRect.Between(_dragOrigin, pt).Clamp(_snapshot.Width, _snapshot.Height);
            _canvas.InvalidateVisual();
            return;
        }

        if (_drawingItem != null)
        {
            var shift = Keyboard.Modifiers.HasFlag(ModifierKeys.Shift);
            if (_drawingItem.Tool is AnnotationTool.Freehand or AnnotationTool.Highlight)
            {
                if (_drawingItem.Points.Count == 0 || _drawingItem.Points[^1].DistanceTo(pt) >= 2.0)
                    _drawingItem.Points.Add(pt);
            }
            else if (shift && _drawingItem.Tool is AnnotationTool.Rect or AnnotationTool.Ellipse)
            {
                _drawingItem.End = GeometrySnap.SquareCorner(_drawingItem.Start, pt);
            }
            else if (shift && _drawingItem.Tool is AnnotationTool.Line or AnnotationTool.Arrow)
            {
                _drawingItem.End = GeometrySnap.SnapDirection(_drawingItem.Start, pt);
            }
            else
            {
                _drawingItem.End = pt;
            }
            _canvas.InvalidateVisual();
            return;
        }

        if (_draggingAnnotation != null)
        {
            _draggingAnnotation.Translate(dx, dy);
            _canvas.InvalidateVisual();
            return;
        }

        if (_activeResizeHandle.HasValue)
        {
            var r = _dragInitialRect;
            double x0 = r.MinX, y0 = r.MinY, x1 = r.MaxX, y1 = r.MaxY;
            switch (_activeResizeHandle.Value)
            {
                case ResizeHandle.TopLeft: x0 = pt.X; y0 = pt.Y; break;
                case ResizeHandle.Top: y0 = pt.Y; break;
                case ResizeHandle.TopRight: x1 = pt.X; y0 = pt.Y; break;
                case ResizeHandle.Right: x1 = pt.X; break;
                case ResizeHandle.BottomRight: x1 = pt.X; y1 = pt.Y; break;
                case ResizeHandle.Bottom: y1 = pt.Y; break;
                case ResizeHandle.BottomLeft: x0 = pt.X; y1 = pt.Y; break;
                case ResizeHandle.Left: x0 = pt.X; break;
            }
            _selection = ASRect.Between(new ASPoint(x0, y0), new ASPoint(x1, y1)).Clamp(_snapshot.Width, _snapshot.Height);
            PositionToolbars();
            _canvas.InvalidateVisual();
            return;
        }

        if (_isMovingSelection)
        {
            var nx = Math.Clamp(_dragInitialRect.X + (pt.X - _dragOrigin.X), 0, _snapshot.Width - _dragInitialRect.Width);
            var ny = Math.Clamp(_dragInitialRect.Y + (pt.Y - _dragOrigin.Y), 0, _snapshot.Height - _dragInitialRect.Height);
            _selection = new ASRect(nx, ny, _dragInitialRect.Width, _dragInitialRect.Height);
            PositionToolbars();
            _canvas.InvalidateVisual();
            return;
        }

        if (!_hasSelection)
        {
            UpdateHoveredWindow(pt);
            _canvas.InvalidateVisual();
        }
    }

    internal void HandleMouseUp(MouseButtonEventArgs e)
    {
        if (e.ChangedButton != MouseButton.Left) return;
        _canvas.ReleaseMouseCapture();

        if (_isDraggingSelection)
        {
            _isDraggingSelection = false;
            if (_selection.Width < 4 && _selection.Height < 4 && _hoveredWindow != null)
            {
                _selection = _hoveredWindow.Rect;
                _lockedWindow = _hoveredWindow;
            }
            if (_selection.Width >= 4 && _selection.Height >= 4)
            {
                _hasSelection = true;
                HandleDirectModeAutoCommit();
                PositionToolbars();
            }
            _canvas.InvalidateVisual();
            return;
        }

        if (_drawingItem != null)
        {
            var item = _drawingItem;
            _drawingItem = null;
            if (item.Start.DistanceTo(item.End) >= 3 || item.Points.Count >= 2)
                _doc.AddItem(item);
            _canvas.InvalidateVisual();
            return;
        }

        _draggingAnnotation = null;
        _activeResizeHandle = null;
        _isMovingSelection = false;
    }

    private void HandleDirectModeAutoCommit()
    {
        if (_startMode == CaptureStartMode.OcrDirect)
            CommitOcr(autoTranslate: false);
        else if (_startMode == CaptureStartMode.TranslateDirect)
            CommitOcr(autoTranslate: true);
    }

    private sealed class CaptureCanvas : FrameworkElement
    {
        private readonly CaptureOverlayWindow _owner;

        public CaptureCanvas(CaptureOverlayWindow owner)
        {
            _owner = owner;
            MouseDown += (_, e) => _owner.HandleMouseDown(e);
            MouseMove += (_, e) => _owner.HandleMouseMove(e);
            MouseUp += (_, e) => _owner.HandleMouseUp(e);
        }

        protected override void OnRender(DrawingContext dc)
        {
            var fullRect = new WpfRect(0, 0, ActualWidth, ActualHeight);
            dc.DrawImage(_owner._snapshot.Bitmap, fullRect);

            // Determine active highlight rect
            ASRect? activeRect = _owner._hasSelection || _owner._isDraggingSelection
                ? _owner._selection
                : _owner._hoveredWindow?.Rect;

            if (activeRect.HasValue && activeRect.Value.Width > 2 && activeRect.Value.Height > 2)
            {
                var rDip = _owner.ToDipRect(activeRect.Value);
                var mask = new CombinedGeometry(
                    GeometryCombineMode.Exclude,
                    new RectangleGeometry(fullRect),
                    new RectangleGeometry(rDip));
                dc.DrawGeometry(new SolidColorBrush(MediaColor.FromArgb(105, 0, 0, 0)), null, mask);

                // Draw annotations clipped to selection in physical->DIP transform
                if (_owner._hasSelection)
                {
                    dc.PushClip(new RectangleGeometry(rDip));
                    dc.PushTransform(new ScaleTransform(1.0 / _owner._dpiScaleX, 1.0 / _owner._dpiScaleY));
                    var itemsToDraw = new List<AnnotationItem>(_owner._doc.Items);
                    if (_owner._drawingItem != null) itemsToDraw.Add(_owner._drawingItem);
                    AnnotationRendererWpf.DrawAnnotations(
                        dc,
                        itemsToDraw,
                        _owner._snapshot.Pixels,
                        new WpfRect(activeRect.Value.X, activeRect.Value.Y, activeRect.Value.Width, activeRect.Value.Height),
                        _owner._doc.SelectedId);
                    dc.Pop();
                    dc.Pop();
                }

                // Crisp border
                var borderColor = _owner._windowMode && !_owner._hasSelection
                    ? MediaColor.FromRgb(16, 185, 129)
                    : MediaColor.FromRgb(10, 132, 255);
                dc.DrawRectangle(null, new MediaPen(new SolidColorBrush(borderColor), 1.8), rDip);

                // 8 resize handles
                if (_owner._hasSelection)
                {
                    var handleBrush = WpfBrushes.White;
                    var handlePen = new MediaPen(new SolidColorBrush(MediaColor.FromRgb(10, 132, 255)), 1.2);
                    WpfPoint[] handles =
                    [
                        new(rDip.Left, rDip.Top), new(rDip.Left + rDip.Width / 2, rDip.Top), new(rDip.Right, rDip.Top),
                        new(rDip.Right, rDip.Top + rDip.Height / 2), new(rDip.Right, rDip.Bottom),
                        new(rDip.Left + rDip.Width / 2, rDip.Bottom), new(rDip.Left, rDip.Bottom),
                        new(rDip.Left, rDip.Top + rDip.Height / 2)
                    ];
                    foreach (var hp in handles)
                        dc.DrawEllipse(handleBrush, handlePen, hp, 3.8, 3.8);
                }

                // Size & window title pill above selection
                var badgeText = $"{(int)Math.Round(activeRect.Value.Width)} × {(int)Math.Round(activeRect.Value.Height)}";
                if (!_owner._hasSelection && _owner._hoveredWindow != null && !string.IsNullOrWhiteSpace(_owner._hoveredWindow.OwnerName))
                {
                    var modeTag = _owner._windowMode ? Strings.Tr("窗体(Tab切层)", "Window(Tab)") : Strings.Tr("吸附(Space切窗体)", "Snap(Space)");
                    badgeText += $" · {_owner._hoveredWindow.OwnerName} · {modeTag}";
                }
                DrawBadge(dc, badgeText, new WpfPoint(rDip.Left, Math.Max(6, rDip.Top - 26)));
            }

            // 11x11 optical magnifier + #HEX/RGB readout before selection finishes
            if (!_owner._hasSelection)
            {
                DrawMagnifier(dc, _owner._lastMousePt);
            }
        }

        private void DrawBadge(DrawingContext dc, string text, WpfPoint origin)
        {
            var ft = new FormattedText(
                text,
                System.Globalization.CultureInfo.CurrentUICulture,
                System.Windows.FlowDirection.LeftToRight,
                new Typeface("Segoe UI, Microsoft YaHei UI"),
                11.5,
                WpfBrushes.White,
                1.0);
            var rect = new WpfRect(origin.X, origin.Y, ft.Width + 14, ft.Height + 6);
            dc.DrawRoundedRectangle(new SolidColorBrush(MediaColor.FromArgb(210, 20, 20, 24)), null, rect, 5, 5);
            dc.DrawText(ft, new WpfPoint(rect.X + 7, rect.Y + 3));
        }

        private void DrawMagnifier(DrawingContext dc, ASPoint physPt)
        {
            const int grid = 11;
            const int cell = 10;
            const int boxSize = grid * cell;
            var dipPt = _owner.ToDip(physPt);

            var x = dipPt.X + 18;
            var y = dipPt.Y + 18;
            if (x + boxSize + 10 > ActualWidth) x = dipPt.X - boxSize - 18;
            if (y + boxSize + 54 > ActualHeight) y = dipPt.Y - boxSize - 58;

            var outer = new WpfRect(x, y, boxSize, boxSize + 44);
            dc.DrawRoundedRectangle(new SolidColorBrush(MediaColor.FromArgb(235, 22, 22, 26)), new MediaPen(WpfBrushes.Gray, 1), outer, 8, 8);

            var cx = (int)Math.Round(physPt.X);
            var cy = (int)Math.Round(physPt.Y);
            var half = grid / 2;

            for (var dy = -half; dy <= half; dy++)
            {
                for (var dx = -half; dx <= half; dx++)
                {
                    var c = _owner._snapshot.Pixels.GetPixel(cx + dx, cy + dy);
                    var r = new WpfRect(x + (dx + half) * cell, y + (dy + half) * cell, cell, cell);
                    dc.DrawRectangle(new SolidColorBrush(MediaColor.FromRgb(c.R, c.G, c.B)), null, r);
                }
            }

            // Center crosshair pixel box
            var centerRect = new WpfRect(x + half * cell, y + half * cell, cell, cell);
            dc.DrawRectangle(null, new MediaPen(new SolidColorBrush(MediaColor.FromRgb(10, 132, 255)), 1.6), centerRect);

            var centerColor = _owner._snapshot.Pixels.GetPixel(cx, cy);
            var info = $"{centerColor.HexString}  ({cx},{cy})\nRGB {centerColor.RgbString}  [C]";
            var ft = new FormattedText(
                info,
                System.Globalization.CultureInfo.CurrentUICulture,
                System.Windows.FlowDirection.LeftToRight,
                new Typeface("Consolas, Segoe UI"),
                10.5,
                WpfBrushes.White,
                1.0);
            dc.DrawText(ft, new WpfPoint(x + 6, y + boxSize + 6));
        }
    }
}
