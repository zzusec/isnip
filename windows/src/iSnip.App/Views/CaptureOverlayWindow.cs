using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;
using iSnip.App.Services;
using iSnip.Core.Imaging;
using iSnip.Core.L10n;
using iSnip.Core.Models;
using MediaColor = System.Windows.Media.Color;
using MediaPen = System.Windows.Media.Pen;
using WpfBrushes = System.Windows.Media.Brushes;
using WpfCursors = System.Windows.Input.Cursors;
using WpfKey = System.Windows.Input.Key;
using WpfKeyEventArgs = System.Windows.Input.KeyEventArgs;
using WpfMouseEventArgs = System.Windows.Input.MouseEventArgs;
using WpfOrientation = System.Windows.Controls.Orientation;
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
    private readonly Border _hoverTooltipPill;
    private readonly TextBlock _hoverTooltipText;
    private readonly List<Border> _toolButtons = [];
    private readonly List<(double WidthVal, Border Pill)> _strokeButtons = [];
    private readonly List<(RgbaColor Color, Border Ring)> _colorButtons = [];
    private Border? _undoBtn;
    private Border? _redoBtn;
    private Border? _fillTogglePill;
    private StackPanel? _colorGroupPanel;
    private Border? _subSep1;
    private readonly System.Windows.Controls.TextBox _inlineTextBox;
    private readonly CaptureStartMode _startMode;

    private bool _windowMode;
    private int _windowDepthIndex;
    private WindowSnapCandidate? _hoveredWindow;
    private WindowSnapCandidate? _lockedWindow;
    private PixelBufferRgba? _lockedWindowPixels;
    private System.Windows.Media.Imaging.BitmapSource? _lockedWindowBitmap;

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
        Cursor = WpfCursors.Cross;
        UseLayoutRounding = true;
        SnapsToDevicePixels = true;
        TextOptions.SetTextFormattingMode(this, TextFormattingMode.Display);
        TextOptions.SetTextRenderingMode(this, TextRenderingMode.ClearType);

        var root = new Canvas();
        _canvas = new CaptureCanvas(this);
        root.Children.Add(_canvas);

        _hoverTooltipText = new TextBlock
        {
            Foreground = WpfBrushes.White,
            FontFamily = MagpieTheme.UiFont,
            FontSize = 11,
            FontWeight = FontWeights.Medium
        };
        _hoverTooltipPill = new Border
        {
            Background = new SolidColorBrush(MediaColor.FromArgb(232, 20, 20, 25)),
            BorderBrush = new SolidColorBrush(MediaColor.FromArgb(75, 255, 255, 255)),
            BorderThickness = new Thickness(0.8),
            CornerRadius = new CornerRadius(6),
            Padding = new Thickness(8, 3.5, 8, 3.5),
            IsHitTestVisible = false,
            Visibility = Visibility.Collapsed,
            Child = _hoverTooltipText
        };

        _toolbar = BuildMainToolbar();
        _toolbar.Visibility = Visibility.Collapsed;
        root.Children.Add(_toolbar);

        _subToolbar = BuildSubToolbar();
        _subToolbar.Visibility = Visibility.Collapsed;
        root.Children.Add(_subToolbar);
        root.Children.Add(_hoverTooltipPill);

        _inlineTextBox = new System.Windows.Controls.TextBox
        {
            Visibility = Visibility.Collapsed,
            AcceptsReturn = true,
            Background = new SolidColorBrush(MediaColor.FromArgb(215, 18, 18, 22)),
            Foreground = WpfBrushes.White,
            CaretBrush = WpfBrushes.White,
            BorderBrush = MagpieTheme.Current.Accent,
            BorderThickness = new Thickness(1.5),
            Padding = new Thickness(8, 5, 8, 5),
            MinWidth = 110,
            FontFamily = MagpieTheme.UiFont,
            FontWeight = FontWeights.SemiBold
        };
        _inlineTextBox.KeyDown += InlineTextBox_KeyDown;
        _inlineTextBox.LostKeyboardFocus += (_, _) => CommitInlineText();
        root.Children.Add(_inlineTextBox);

        Content = root;

        SourceInitialized += (_, _) =>
        {
            var hwnd = new System.Windows.Interop.WindowInteropHelper(this).Handle;
            Interop.NativeMethods.SetWindowPos(
                hwnd,
                Interop.NativeMethods.HWND_TOPMOST,
                _snapshot.VirtualLeft,
                _snapshot.VirtualTop,
                _snapshot.Width,
                _snapshot.Height,
                Interop.NativeMethods.SWP_SHOWWINDOW);
        };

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

            if (Interop.NativeMethods.GetCursorPos(out var cur))
            {
                _lastMousePt = new ASPoint(cur.X - _snapshot.VirtualLeft, cur.Y - _snapshot.VirtualTop);
                UpdateHoveredWindow(_lastMousePt);
            }

            Activate();
            Focus();
            _canvas.InvalidateVisual();
        };

        PreviewKeyDown += OnPreviewKeyDown;
        Closed += (_, _) => AnnotationRendererWpf.ClearBlurCache();
    }

    private ASPoint ToPhysical(WpfPoint dip) => new(dip.X * _dpiScaleX, dip.Y * _dpiScaleY);
    private WpfPoint ToDip(ASPoint px) => new(px.X / _dpiScaleX, px.Y / _dpiScaleY);
    private WpfRect ToDipRect(ASRect px) => new(px.X / _dpiScaleX, px.Y / _dpiScaleY, px.Width / _dpiScaleX, px.Height / _dpiScaleY);
    private RgbaColor CurrentColor => _config.Swatches[Math.Clamp(_config.SelectedColorIndex, 0, _config.Swatches.Count - 1)];

    private void ShowInstantHoverTip(Border anchor, string text)
    {
        _hoverTooltipText.Text = text;
        _hoverTooltipPill.Visibility = Visibility.Visible;
        _hoverTooltipPill.Measure(new System.Windows.Size(double.PositiveInfinity, double.PositiveInfinity));
        var pos = anchor.TranslatePoint(new WpfPoint(anchor.ActualWidth * 0.5, 0), _canvas);
        var tx = Math.Clamp(pos.X - _hoverTooltipPill.DesiredSize.Width * 0.5, 8, Math.Max(8, Width - _hoverTooltipPill.DesiredSize.Width - 8));
        var ty = Math.Max(8, pos.Y - _hoverTooltipPill.DesiredSize.Height - 10);
        Canvas.SetLeft(_hoverTooltipPill, tx);
        Canvas.SetTop(_hoverTooltipPill, ty);
    }

    private void HideInstantHoverTip() => _hoverTooltipPill.Visibility = Visibility.Collapsed;

    private Border MakeBarIcon(
        MagpieTheme theme,
        string iconPath,
        string hoverLabel,
        Action onClick,
        Func<bool>? isActive = null,
        System.Windows.Media.Brush? iconColor = null,
        bool isCancel = false,
        bool isConfirm = false)
    {
        var baseStroke = iconColor ?? theme.InkPrimary;
        var pill = new Border
        {
            Width = 28,
            Height = 28,
            CornerRadius = new CornerRadius(6.5),
            Margin = new Thickness(1.5, 0, 1.5, 0),
            Background = WpfBrushes.Transparent,
            BorderBrush = WpfBrushes.Transparent,
            BorderThickness = new Thickness(1),
            Cursor = WpfCursors.Hand,
            Child = MagpieIcons.CreateIcon(iconPath, baseStroke, size: 14.5, strokeThickness: isConfirm ? 2.1 : 1.7)
        };

        void Sync(bool hovered)
        {
            var active = isActive?.Invoke() ?? false;
            if (active)
            {
                pill.Background = theme.NavActivePill;
                pill.BorderBrush = theme.FocusBorder;
                pill.Child = MagpieIcons.CreateIcon(iconPath, theme.InkPrimary, size: 14.5, strokeThickness: 1.85);
            }
            else if (hovered && isCancel)
            {
                pill.Background = new SolidColorBrush(MediaColor.FromArgb(42, 239, 68, 68));
                pill.BorderBrush = WpfBrushes.Transparent;
                pill.Child = MagpieIcons.CreateIcon(iconPath, theme.Danger, size: 14, strokeThickness: 1.85);
            }
            else if (hovered && isConfirm)
            {
                pill.Background = new SolidColorBrush(MediaColor.FromArgb(44, 34, 197, 94));
                pill.BorderBrush = WpfBrushes.Transparent;
                pill.Child = MagpieIcons.CreateIcon(iconPath, theme.Success, size: 15, strokeThickness: 2.2);
            }
            else if (hovered)
            {
                pill.Background = theme.HoverSurface;
                pill.BorderBrush = WpfBrushes.Transparent;
                pill.Child = MagpieIcons.CreateIcon(iconPath, baseStroke, size: 14.5, strokeThickness: isConfirm ? 2.1 : 1.7);
            }
            else
            {
                pill.Background = WpfBrushes.Transparent;
                pill.BorderBrush = WpfBrushes.Transparent;
                pill.Child = MagpieIcons.CreateIcon(iconPath, baseStroke, size: 14.5, strokeThickness: isConfirm ? 2.1 : 1.7);
            }
        }

        Sync(false);
        pill.Tag = (Action)(() => Sync(false));
        pill.MouseEnter += (_, _) => { Sync(true); ShowInstantHoverTip(pill, hoverLabel); };
        pill.MouseLeave += (_, _) => { Sync(false); HideInstantHoverTip(); };
        pill.MouseLeftButtonDown += (_, e) => e.Handled = true;
        pill.MouseLeftButtonUp += (_, e) => { e.Handled = true; HideInstantHoverTip(); onClick(); Sync(true); };
        return pill;
    }

    private Border BuildMainToolbar()
    {
        var theme = MagpieTheme.Current;
        var panel = new StackPanel { Orientation = WpfOrientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };

        void AddSep() => panel.Children.Add(new Border
        {
            Width = 1,
            Height = 16,
            Margin = new Thickness(5.5, 0, 5.5, 0),
            Background = theme.RowDivider
        });

        // Zone 1: 10 Vector annotation tools (exact 1-9, 0 visual order)
        (AnnotationTool Tool, string Icon, string Key, string Digit)[] tools =
        [
            (AnnotationTool.Rect, MagpieIcons.Rect, "tool.rect", "1"),
            (AnnotationTool.Ellipse, MagpieIcons.Ellipse, "tool.ellipse", "2"),
            (AnnotationTool.Line, MagpieIcons.Line, "tool.line", "3"),
            (AnnotationTool.Arrow, MagpieIcons.Arrow, "tool.arrow", "4"),
            (AnnotationTool.Freehand, MagpieIcons.Freehand, "tool.freehand", "5"),
            (AnnotationTool.Highlight, MagpieIcons.Highlight, "tool.highlight", "6"),
            (AnnotationTool.Blur, MagpieIcons.Blur, "tool.blur", "7"),
            (AnnotationTool.Text, MagpieIcons.Text, "tool.text", "8"),
            (AnnotationTool.Number, MagpieIcons.Counter, "tool.number", "9"),
            (AnnotationTool.Glow, MagpieIcons.Spotlight, "tool.glow", "0")
        ];

        foreach (var (tool, icon, key, digit) in tools)
        {
            if (!_config.IsToolbarSlotVisible(key)) continue;
            var t = tool;
            var btn = MakeBarIcon(theme, icon, $"{t.DisplayName()} · {digit}", () => SelectTool(t), isActive: () => _activeTool == t);
            _toolButtons.Add(btn);
            panel.Children.Add(btn);
        }

        // Zone 2: Pin / Undo / Redo / OCR
        AddSep();
        if (_config.IsToolbarSlotVisible("output.pin"))
            panel.Children.Add(MakeBarIcon(theme, MagpieIcons.Pin, Strings.Tr("置顶贴图", "Pin"), CommitPin));
        if (_config.IsToolbarSlotVisible("edit.undo"))
        {
            _undoBtn = MakeBarIcon(theme, MagpieIcons.Undo, Strings.Tr("撤销 · Ctrl+Z", "Undo · Ctrl+Z"), DoUndo);
            panel.Children.Add(_undoBtn);
        }
        if (_config.IsToolbarSlotVisible("edit.redo"))
        {
            _redoBtn = MakeBarIcon(theme, MagpieIcons.Redo, Strings.Tr("重做 · Ctrl+Shift+Z", "Redo"), DoRedo);
            panel.Children.Add(_redoBtn);
        }
        if (_config.IsToolbarSlotVisible("output.ocr"))
            panel.Children.Add(MakeBarIcon(theme, MagpieIcons.Ocr, Strings.Tr("离线 OCR · T", "Offline OCR · T"), () => CommitOcr(false)));

        // Zone 3: Cancel / Longshot / Record / Save / Copy Checkmark (compact macOS single-pill rhythm)
        AddSep();
        panel.Children.Add(MakeBarIcon(theme, MagpieIcons.Close, Strings.Tr("取消 · Esc", "Cancel · Esc"), Close, isCancel: true));
        if (_config.IsToolbarSlotVisible("output.longshot"))
            panel.Children.Add(MakeBarIcon(theme, MagpieIcons.Longshot, Strings.Tr("页面长截图 · S", "Longshot · S"), CommitLongshot));
        if (_config.IsToolbarSlotVisible("output.record"))
            panel.Children.Add(MakeBarIcon(theme, MagpieIcons.Record, Strings.Tr("屏幕录像 · V", "Record · V"), CommitRecord, iconColor: theme.Danger));
        if (_config.IsToolbarSlotVisible("file.save"))
            panel.Children.Add(MakeBarIcon(theme, MagpieIcons.Save, Strings.Tr("保存 · Ctrl+S（Shift 另存为）", "Save · Ctrl+S (Shift: Save As)"), () => CommitSave(Keyboard.Modifiers.HasFlag(ModifierKeys.Shift))));
        if (_config.IsToolbarSlotVisible("file.copy"))
            panel.Children.Add(MakeBarIcon(theme, MagpieIcons.Check, Strings.Tr("复制完成 · Enter", "Copy · Enter"), CommitCopy, iconColor: theme.Success, isConfirm: true));

        return new Border
        {
            Background = theme.FloatingBarBg,
            BorderBrush = theme.FloatingBarBorder,
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(9.5),
            Padding = new Thickness(8, 4.5, 8, 4.5),
            Effect = new System.Windows.Media.Effects.DropShadowEffect
            {
                BlurRadius = 24,
                ShadowDepth = 6,
                Opacity = 0.30,
                Color = Colors.Black
            },
            Child = panel
        };
    }

    public void SetDemoSelectionForSnapshot(ASRect selection, AnnotationTool? activeTool = AnnotationTool.Rect)
    {
        _selection = selection;
        _hasSelection = true;
        _doc.AddItem(new AnnotationItem
        {
            Tool = AnnotationTool.Rect,
            Start = new(selection.X + 46, selection.Y + 42),
            End = new(selection.X + 270, selection.Y + 150),
            Color = new(239, 68, 68),
            StrokeWidth = 3,
            CornerRadius = 6
        });
        _doc.AddItem(new AnnotationItem
        {
            Tool = AnnotationTool.Arrow,
            Start = new(selection.X + 340, selection.Y + 185),
            End = new(selection.X + 245, selection.Y + 125),
            Color = new(10, 132, 255),
            StrokeWidth = 3.5
        });
        _doc.AddItem(new AnnotationItem
        {
            Tool = AnnotationTool.Number,
            Start = new(selection.X + 46, selection.Y + 42),
            NumberValue = 1,
            Color = new(239, 68, 68),
            StrokeWidth = 3
        });
        _doc.SelectedId = null;
        if (activeTool.HasValue) SelectTool(activeTool.Value);
        else PositionToolbars();
        _canvas.InvalidateVisual();
    }

    private Border BuildSubToolbar()
    {
        var theme = MagpieTheme.Current;
        var panel = new StackPanel { Orientation = WpfOrientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };

        // Tactile circular stroke width selectors
        foreach (var w in new[] { 2.0, 3.0, 5.0, 8.0 })
        {
            var widthVal = w;
            var dot = new Ellipse
            {
                Width = widthVal + 3.5,
                Height = widthVal + 3.5,
                Fill = theme.InkPrimary
            };
            var pill = new Border
            {
                Width = 26,
                Height = 26,
                CornerRadius = new CornerRadius(6.5),
                Margin = new Thickness(1, 0, 1, 0),
                BorderThickness = new Thickness(1),
                ToolTip = Strings.Tr($"线宽 {widthVal}px", $"Stroke {widthVal}px"),
                Cursor = WpfCursors.Hand,
                Child = dot
            };
            pill.MouseLeftButtonDown += (_, e) => e.Handled = true;
            pill.MouseLeftButtonUp += (_, e) =>
            {
                e.Handled = true;
                _config.StrokeWidth = widthVal;
                _config.FontSize = 14 + widthVal * 1.5;
                _config.BlurRadius = (int)(8 + widthVal * 2.5);
                if (_doc.GetSelected() is { } sel)
                {
                    _doc.RecordSnapshot();
                    sel.StrokeWidth = widthVal * _dpiScaleX;
                    sel.FontSize = _config.FontSize * _dpiScaleX;
                    sel.BlurRadius = _config.BlurRadius;
                    _canvas.InvalidateVisual();
                }
                _config.Save();
                RefreshSubToolbarStates();
            };
            _strokeButtons.Add((widthVal, pill));
            panel.Children.Add(pill);
        }

        _subSep1 = new Border { Width = 1, Height = 16, Margin = new Thickness(6, 0, 6, 0), Background = theme.RowDivider };
        panel.Children.Add(_subSep1);

        // Fill mode pill (only shown for Rect / Ellipse)
        var fillText = new TextBlock
        {
            Text = Strings.Tr("填充", "Fill"),
            FontFamily = MagpieTheme.UiFont,
            FontSize = 11.5,
            FontWeight = FontWeights.Medium,
            VerticalAlignment = VerticalAlignment.Center
        };
        _fillTogglePill = new Border
        {
            Height = 24,
            CornerRadius = new CornerRadius(6),
            Padding = new Thickness(9, 0, 9, 0),
            Margin = new Thickness(0, 0, 6, 0),
            BorderThickness = new Thickness(1),
            Cursor = WpfCursors.Hand,
            Child = fillText
        };
        _fillTogglePill.MouseLeftButtonDown += (_, e) => e.Handled = true;
        _fillTogglePill.MouseLeftButtonUp += (_, e) =>
        {
            e.Handled = true;
            _config.FillShape = !_config.FillShape;
            if (_doc.GetSelected() is { } sel)
            {
                _doc.RecordSnapshot();
                sel.Filled = _config.FillShape;
                _canvas.InvalidateVisual();
            }
            _config.Save();
            RefreshSubToolbarStates();
        };
        panel.Children.Add(_fillTogglePill);

        // Crisp circular color dots with double-ring active state
        _colorGroupPanel = new StackPanel { Orientation = WpfOrientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        foreach (var col in ColorPalette.QuickColors)
        {
            var c = col;
            var dot = new Ellipse
            {
                Width = 14,
                Height = 14,
                Fill = new SolidColorBrush(AnnotationRendererWpf.ToMediaColor(c)),
                Stroke = new SolidColorBrush(MediaColor.FromArgb(65, 128, 128, 128)),
                StrokeThickness = 0.8
            };
            var ring = new Border
            {
                Width = 22,
                Height = 22,
                CornerRadius = new CornerRadius(11),
                Margin = new Thickness(1.5, 0, 1.5, 0),
                BorderThickness = new Thickness(1.5),
                ToolTip = c.HexString,
                Cursor = WpfCursors.Hand,
                Child = dot
            };
            ring.MouseLeftButtonDown += (_, e) => e.Handled = true;
            ring.MouseLeftButtonUp += (_, e) =>
            {
                e.Handled = true;
                _config.Swatches[_config.SelectedColorIndex] = c;
                if (_doc.GetSelected() is { } sel)
                {
                    _doc.RecordSnapshot();
                    sel.Color = c;
                    _canvas.InvalidateVisual();
                }
                _config.Save();
                RefreshSubToolbarStates();
            };
            _colorButtons.Add((c, ring));
            _colorGroupPanel.Children.Add(ring);
        }
        panel.Children.Add(_colorGroupPanel);

        RefreshSubToolbarStates();
        return new Border
        {
            Background = theme.FloatingBarBg,
            BorderBrush = theme.FloatingBarBorder,
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(8, 5, 8, 5),
            Effect = new System.Windows.Media.Effects.DropShadowEffect
            {
                BlurRadius = 18,
                ShadowDepth = 4,
                Opacity = 0.24,
                Color = Colors.Black
            },
            Child = panel
        };
    }

    private void RefreshUndoRedoVisuals()
    {
        if (_undoBtn != null) _undoBtn.Opacity = _doc.CanUndo ? 1.0 : 0.34;
        if (_redoBtn != null) _redoBtn.Opacity = _doc.CanRedo ? 1.0 : 0.34;
    }

    private void RefreshSubToolbarStates()
    {
        var theme = MagpieTheme.Current;
        var tool = _activeTool;
        var showFill = tool is AnnotationTool.Rect or AnnotationTool.Ellipse;
        var showColor = tool is not (AnnotationTool.Blur or AnnotationTool.Glow);

        if (_fillTogglePill != null)
            _fillTogglePill.Visibility = showFill ? Visibility.Visible : Visibility.Collapsed;
        if (_colorGroupPanel != null)
            _colorGroupPanel.Visibility = showColor ? Visibility.Visible : Visibility.Collapsed;
        if (_subSep1 != null)
            _subSep1.Visibility = (showFill || showColor) ? Visibility.Visible : Visibility.Collapsed;

        foreach (var (w, pill) in _strokeButtons)
        {
            var active = Math.Abs(_config.StrokeWidth - w) < 0.2;
            pill.Background = active ? theme.NavActivePill : WpfBrushes.Transparent;
            pill.BorderBrush = active ? theme.FocusBorder : WpfBrushes.Transparent;
        }
        if (_fillTogglePill != null)
        {
            _fillTogglePill.Background = _config.FillShape ? theme.SolidBtnBg : theme.SubtleSurface;
            _fillTogglePill.BorderBrush = _config.FillShape ? theme.SolidBtnBg : theme.CardBorder;
            if (_fillTogglePill.Child is TextBlock tb)
                tb.Foreground = _config.FillShape ? theme.SolidBtnFg : theme.InkPrimary;
        }
        var cur = CurrentColor;
        foreach (var (c, ring) in _colorButtons)
        {
            var active = c == cur;
            ring.BorderBrush = active ? theme.InkPrimary : WpfBrushes.Transparent;
            ring.Background = active ? theme.SubtleSurface : WpfBrushes.Transparent;
        }
        RefreshUndoRedoVisuals();
    }

    private void SelectTool(AnnotationTool tool)
    {
        CommitInlineText();
        _activeTool = (_activeTool == tool) ? null : tool;
        _config.LastTool = tool;
        foreach (var b in _toolButtons) MagpieUiKit.RefreshIconButtonState(b);
        _subToolbar.Visibility = _activeTool.HasValue ? Visibility.Visible : Visibility.Collapsed;
        RefreshSubToolbarStates();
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
        var x = Math.Clamp(selDip.Right - tbW, 10, Math.Max(10, Width - tbW - 10));
        var y = selDip.Bottom + 10;
        if (y + tbH + 54 > Height)
            y = Math.Max(10, selDip.Top - tbH - 10);

        Canvas.SetLeft(_toolbar, x);
        Canvas.SetTop(_toolbar, y);

        if (_subToolbar.Visibility == Visibility.Visible)
        {
            _subToolbar.Measure(new System.Windows.Size(double.PositiveInfinity, double.PositiveInfinity));
            var subX = Math.Clamp(x, 10, Math.Max(10, Width - _subToolbar.DesiredSize.Width - 10));
            var subY = y + tbH + 7;
            if (subY + _subToolbar.DesiredSize.Height > Height)
                subY = Math.Max(10, y - _subToolbar.DesiredSize.Height - 7);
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
        else if (e.Key == WpfKey.Enter && !Keyboard.Modifiers.HasFlag(ModifierKeys.Shift))
        {
            CommitInlineText();
            e.Handled = true;
        }
    }

    private bool TryLockWindowCandidate(WindowSnapCandidate candidate, bool requireIndependentMode)
    {
        var winImg = ScreenCaptureService.CaptureWindowIndependent(candidate.WindowHandle);
        if (winImg != null)
        {
            _lockedWindow = candidate;
            _lockedWindowPixels = winImg;
            _lockedWindowBitmap = ScreenCaptureService.ToBitmapSource(winImg);
            var clampedX = Math.Clamp(candidate.Rect.X, 0, Math.Max(0, _snapshot.Width - winImg.Width));
            var clampedY = Math.Clamp(candidate.Rect.Y, 0, Math.Max(0, _snapshot.Height - winImg.Height));
            _selection = new ASRect(clampedX, clampedY, winImg.Width, winImg.Height);
            return true;
        }

        if (!requireIndependentMode)
        {
            // Area-snap click (not explicit independent window mode): use already-visible desktop snapshot rect
            _lockedWindow = null;
            _lockedWindowPixels = null;
            _lockedWindowBitmap = null;
            _selection = candidate.Rect.Clamp(_snapshot.Width, _snapshot.Height);
            return _selection.Width >= 4 && _selection.Height >= 4;
        }

        var choice = System.Windows.MessageBox.Show(
            this,
            Strings.Tr(
                "无法无遮挡独立捕获该窗口（目标窗口可能已最小化、受系统保护或不支持后台绘制）。\n\n是否切换为普通桌面区域截图（可能包含上方遮挡窗口内容）？",
                "Unable to capture this window independently without occlusion (it may be minimized, protected, or unsupported).\n\nSwitch to desktop region capture (which may include overlapping windows)?"),
            Strings.Tr("独立窗口捕获失败", "Independent Window Capture Failed"),
            MessageBoxButton.YesNo,
            MessageBoxImage.Warning,
            MessageBoxResult.No);

        if (choice == MessageBoxResult.Yes)
        {
            _lockedWindow = null;
            _lockedWindowPixels = null;
            _lockedWindowBitmap = null;
            _windowMode = false;
            _selection = candidate.Rect.Clamp(_snapshot.Width, _snapshot.Height);
            return _selection.Width >= 4 && _selection.Height >= 4;
        }

        Activate();
        Focus();
        return false;
    }

    private PixelBufferRgba BuildFinalImage()
    {
        CommitInlineText();
        if (_lockedWindowPixels != null)
        {
            var offsetRect = new PixelRect(0, 0, _lockedWindowPixels.Width, _lockedWindowPixels.Height);
            var shifted = _doc.Items.Select(i =>
            {
                var c = i.Clone();
                c.Translate(-_selection.X, -_selection.Y);
                return c;
            }).ToList();
            return AnnotationRendererWpf.RenderFlattened(_lockedWindowPixels, offsetRect, shifted);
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

        if (!saveAs)
        {
            var silentRes = ClipboardAndFileService.TrySaveImageSilently(
                img, _config, "iSnip", msg => ToastNotificationWindow.Show(msg));
            if (silentRes.IsSuccess)
            {
                Close();
                return;
            }

            var askFallback = System.Windows.MessageBox.Show(
                this,
                Strings.Tr(
                    $"无法写入默认保存目录：{silentRes.ErrorMessage}\n\n是否选择其他位置另存为？（点击「否」返回继续编辑标注）",
                    $"Failed to save to default folder: {silentRes.ErrorMessage}\n\nChoose another folder via Save As? (Click No to return to editing)"),
                Strings.Tr("保存失败", "Save Failed"),
                MessageBoxButton.YesNo,
                MessageBoxImage.Warning,
                MessageBoxResult.Yes);
            if (askFallback != MessageBoxResult.Yes)
            {
                Activate();
                Focus();
                return;
            }
        }

        while (true)
        {
            var dlgRes = ClipboardAndFileService.TrySaveImageAsDialog(
                img, _config, "iSnip", msg => ToastNotificationWindow.Show(msg), owner: this);
            if (dlgRes.IsSuccess)
            {
                Close();
                return;
            }
            if (dlgRes.Status == SaveOutcomeStatus.Cancelled)
            {
                Activate();
                Focus();
                return;
            }

            var retry = System.Windows.MessageBox.Show(
                this,
                Strings.Tr(
                    $"保存失败：{dlgRes.ErrorMessage}\n\n是否重试另存到其他位置？（点击「否」保留当前选区与标注）",
                    $"Failed to save: {dlgRes.ErrorMessage}\n\nChoose another location? (Click No to keep editing)"),
                Strings.Tr("保存失败", "Save Failed"),
                MessageBoxButton.YesNo,
                MessageBoxImage.Warning,
                MessageBoxResult.Yes);
            if (retry != MessageBoxResult.Yes)
            {
                Activate();
                Focus();
                return;
            }
        }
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

    private void DoUndo() { if (_doc.Undo()) { RefreshUndoRedoVisuals(); _canvas.InvalidateVisual(); } }
    private void DoRedo() { if (_doc.Redo()) { RefreshUndoRedoVisuals(); _canvas.InvalidateVisual(); } }

    private void OnPreviewKeyDown(object sender, WpfKeyEventArgs e)
    {
        if (_inlineTextBox.Visibility == Visibility.Visible) return;

        var ctrl = Keyboard.Modifiers.HasFlag(ModifierKeys.Control);
        var shift = Keyboard.Modifiers.HasFlag(ModifierKeys.Shift);
        var alt = Keyboard.Modifiers.HasFlag(ModifierKeys.Alt);

        if (e.Key == WpfKey.Escape) { Close(); e.Handled = true; return; }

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
                ClipboardAndFileService.CopyTextToClipboard(val);
                ToastNotificationWindow.Show(Strings.Tr($"已复制色值 {val}", $"Copied color {val}"));
                Close();
                e.Handled = true;
                return;
            }
            return;
        }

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
                case WpfKey.D2: SelectTool(AnnotationTool.Ellipse); e.Handled = true; return;
                case WpfKey.D3: SelectTool(AnnotationTool.Line); e.Handled = true; return;
                case WpfKey.D4: SelectTool(AnnotationTool.Arrow); e.Handled = true; return;
                case WpfKey.D5: SelectTool(AnnotationTool.Freehand); e.Handled = true; return;
                case WpfKey.D6: SelectTool(AnnotationTool.Highlight); e.Handled = true; return;
                case WpfKey.D7: SelectTool(AnnotationTool.Blur); e.Handled = true; return;
                case WpfKey.D8: SelectTool(AnnotationTool.Text); e.Handled = true; return;
                case WpfKey.D9: SelectTool(AnnotationTool.Number); e.Handled = true; return;
                case WpfKey.D0: SelectTool(AnnotationTool.Glow); e.Handled = true; return;
                case WpfKey.S: CommitLongshot(); e.Handled = true; return;
                case WpfKey.V: CommitRecord(); e.Handled = true; return;
                case WpfKey.T: CommitOcr(false); e.Handled = true; return;
                case WpfKey.C:
                    var px = _snapshot.Pixels.GetPixel((int)_lastMousePt.X, (int)_lastMousePt.Y);
                    var val = shift ? px.RgbString : px.HexString;
                    ClipboardAndFileService.CopyTextToClipboard(val);
                    ToastNotificationWindow.Show(Strings.Tr($"已复制色值 {val}", $"Copied color {val}"));
                    e.Handled = true;
                    return;
            }
        }

        if (alt && _lockedWindowPixels == null)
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
            physPt, _windows, allowMaximizedSnap: _windowMode, depthIndex: _windowMode ? _windowDepthIndex : 0);
    }

    private ResizeHandle? HitTestResizeHandle(ASPoint physPt)
    {
        if (!_hasSelection || _lockedWindowPixels != null) return null;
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
                _lockedWindowPixels = null;
                _lockedWindowBitmap = null;
                _activeTool = null;
                foreach (var b in _toolButtons) MagpieUiKit.RefreshIconButtonState(b);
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

        if (e.ClickCount == 2 && _hasSelection && _activeTool == null && _selection.Contains(pt))
        {
            CommitCopy();
            return;
        }

        if (!_hasSelection)
        {
            if (_windowMode && _hoveredWindow != null)
            {
                if (TryLockWindowCandidate(_hoveredWindow, requireIndependentMode: true))
                {
                    _hasSelection = true;
                    HandleDirectModeAutoCommit();
                    PositionToolbars();
                    _canvas.InvalidateVisual();
                }
                return;
            }

            _isDraggingSelection = true;
            _dragOrigin = pt;
            _selection = new ASRect(pt.X, pt.Y, 0, 0);
            _canvas.CaptureMouse();
            _canvas.InvalidateVisual();
            return;
        }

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

        if (_selection.Contains(pt) && _lockedWindowPixels == null)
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
                _drawingItem.End = GeometrySnap.SquareCorner(_drawingItem.Start, pt);
            else if (shift && _drawingItem.Tool is AnnotationTool.Line or AnnotationTool.Arrow)
                _drawingItem.End = GeometrySnap.SnapDirection(_drawingItem.Start, pt);
            else
                _drawingItem.End = pt;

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
            Cursor = _windowMode ? WpfCursors.Hand : WpfCursors.Cross;
            UpdateHoveredWindow(pt);
            _canvas.InvalidateVisual();
            return;
        }

        // Dynamic context cursor inside active selection
        if (_activeTool.HasValue && _selection.Contains(pt))
        {
            Cursor = _activeTool.Value == AnnotationTool.Text ? WpfCursors.IBeam : WpfCursors.Cross;
        }
        else if (HitTestResizeHandle(pt) is { } h)
        {
            Cursor = h switch
            {
                ResizeHandle.TopLeft or ResizeHandle.BottomRight => WpfCursors.SizeNWSE,
                ResizeHandle.TopRight or ResizeHandle.BottomLeft => WpfCursors.SizeNESW,
                ResizeHandle.Top or ResizeHandle.Bottom => WpfCursors.SizeNS,
                ResizeHandle.Left or ResizeHandle.Right => WpfCursors.SizeWE,
                _ => WpfCursors.Arrow
            };
        }
        else if (_doc.HitTestTopmost(pt) != null || _selection.Contains(pt))
        {
            Cursor = WpfCursors.SizeAll;
        }
        else
        {
            Cursor = WpfCursors.Arrow;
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
                if (!TryLockWindowCandidate(_hoveredWindow, requireIndependentMode: _windowMode))
                {
                    _canvas.InvalidateVisual();
                    return;
                }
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
            RefreshUndoRedoVisuals();
            _canvas.InvalidateVisual();
            return;
        }

        _draggingAnnotation = null;
        _activeResizeHandle = null;
        _isMovingSelection = false;
    }

    private void HandleDirectModeAutoCommit()
    {
        if (_startMode == CaptureStartMode.OcrDirect) CommitOcr(autoTranslate: false);
        else if (_startMode == CaptureStartMode.TranslateDirect) CommitOcr(autoTranslate: true);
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
                dc.DrawGeometry(new SolidColorBrush(MediaColor.FromArgb(112, 8, 8, 12)), null, mask);

                if (_owner._hasSelection)
                {
                    dc.PushClip(new RectangleGeometry(rDip));
                    if (_owner._lockedWindowBitmap != null && _owner._lockedWindowPixels != null)
                    {
                        // Render the exact immutable isolated window image captured at lock time (no occluded desktop bleed)
                        dc.DrawRectangle(new SolidColorBrush(MediaColor.FromArgb(245, 24, 24, 28)), null, rDip);
                        dc.DrawImage(_owner._lockedWindowBitmap, rDip);

                        dc.PushTransform(new ScaleTransform(1.0 / _owner._dpiScaleX, 1.0 / _owner._dpiScaleY));
                        dc.PushTransform(new TranslateTransform(_owner._selection.X, _owner._selection.Y));
                        var shiftedItems = new List<AnnotationItem>(_owner._doc.Items.Count + 1);
                        foreach (var a in _owner._doc.Items)
                        {
                            var c = a.Clone();
                            c.Translate(-_owner._selection.X, -_owner._selection.Y);
                            shiftedItems.Add(c);
                        }
                        if (_owner._drawingItem != null)
                        {
                            var c = _owner._drawingItem.Clone();
                            c.Translate(-_owner._selection.X, -_owner._selection.Y);
                            shiftedItems.Add(c);
                        }
                        AnnotationRendererWpf.DrawAnnotations(
                            dc,
                            shiftedItems,
                            _owner._lockedWindowPixels,
                            new WpfRect(0, 0, _owner._lockedWindowPixels.Width, _owner._lockedWindowPixels.Height),
                            _owner._doc.SelectedId);
                        dc.Pop();
                        dc.Pop();
                    }
                    else
                    {
                        dc.PushTransform(new ScaleTransform(1.0 / _owner._dpiScaleX, 1.0 / _owner._dpiScaleY));
                        var itemsToDraw = new List<AnnotationItem>(_owner._doc.Items);
                        if (_owner._drawingItem != null) itemsToDraw.Add(_owner._drawingItem);
                        AnnotationRendererWpf.DrawAnnotations(
                            dc, itemsToDraw, _owner._snapshot.Pixels,
                            new WpfRect(activeRect.Value.X, activeRect.Value.Y, activeRect.Value.Width, activeRect.Value.Height),
                            _owner._doc.SelectedId);
                        dc.Pop();
                    }
                    dc.Pop();
                }

                var borderColor = _owner._windowMode && !_owner._hasSelection
                    ? MediaColor.FromRgb(52, 211, 106)
                    : MediaColor.FromRgb(10, 132, 255);
                // Dual-layer high-contrast selection outline (visible on both pure white & pure black)
                dc.DrawRectangle(null, new MediaPen(new SolidColorBrush(MediaColor.FromArgb(140, 0, 0, 0)), 3.0), rDip);
                dc.DrawRectangle(null, new MediaPen(new SolidColorBrush(borderColor), 1.6), rDip);

                if (_owner._hasSelection && _owner._lockedWindowPixels == null)
                {
                    var handlePen = new MediaPen(new SolidColorBrush(borderColor), 1.4);
                    WpfPoint[] handles =
                    [
                        new(rDip.Left, rDip.Top), new(rDip.Left + rDip.Width / 2, rDip.Top), new(rDip.Right, rDip.Top),
                        new(rDip.Right, rDip.Top + rDip.Height / 2), new(rDip.Right, rDip.Bottom),
                        new(rDip.Left + rDip.Width / 2, rDip.Bottom), new(rDip.Left, rDip.Bottom),
                        new(rDip.Left, rDip.Top + rDip.Height / 2)
                    ];
                    foreach (var hp in handles)
                        dc.DrawEllipse(WpfBrushes.White, handlePen, hp, 3.6, 3.6);
                }

                var badgeText = $"{(int)Math.Round(activeRect.Value.Width)} × {(int)Math.Round(activeRect.Value.Height)}";
                if (!_owner._hasSelection && _owner._hoveredWindow != null && !string.IsNullOrWhiteSpace(_owner._hoveredWindow.OwnerName))
                {
                    var modeTag = _owner._windowMode ? Strings.Tr("窗体 · Tab 切换", "Window · Tab") : Strings.Tr("Space 切窗体", "Space: Window");
                    badgeText += $"  ·  {_owner._hoveredWindow.OwnerName}  ·  {modeTag}";
                }
                DrawBadge(dc, badgeText, new WpfPoint(rDip.Left, Math.Max(8, rDip.Top - 28)));
            }

            if (!_owner._hasSelection)
            {
                // Subtle full-screen alignment crosshair guides
                var dipCur = _owner.ToDip(_owner._lastMousePt);
                var guidePen = new MediaPen(new SolidColorBrush(MediaColor.FromArgb(95, 10, 132, 255)), 0.8)
                {
                    DashStyle = DashStyles.Dash
                };
                dc.DrawLine(guidePen, new WpfPoint(0, dipCur.Y), new WpfPoint(ActualWidth, dipCur.Y));
                dc.DrawLine(guidePen, new WpfPoint(dipCur.X, 0), new WpfPoint(dipCur.X, ActualHeight));

                if (!_owner._isDraggingSelection)
                {
                    var hint = _owner._windowMode
                        ? Strings.Tr("窗体模式 · 点击锁定窗口 · Tab 切换叠放窗口 · Space 返回框选 · Esc 退出", "Window Mode · Click to capture · Tab cycle · Space back · Esc cancel")
                        : Strings.Tr("拖拽框选 · Space 切换窗体截图 · C 复制色值 · 右键 / Esc 退出", "Drag to select · Space window mode · C copy color · Right-click / Esc cancel");
                    var ftHint = new FormattedText(
                        hint,
                        System.Globalization.CultureInfo.CurrentUICulture,
                        System.Windows.FlowDirection.LeftToRight,
                        new Typeface(MagpieTheme.UiFont, FontStyles.Normal, FontWeights.Medium, FontStretches.Normal),
                        11.5,
                        WpfBrushes.White,
                        1.0);
                    var pillW = ftHint.Width + 24;
                    var pillH = ftHint.Height + 12;
                    var pillRect = new WpfRect((ActualWidth - pillW) * 0.5, 18, pillW, pillH);
                    dc.DrawRoundedRectangle(
                        new SolidColorBrush(MediaColor.FromArgb(215, 20, 20, 25)),
                        new MediaPen(new SolidColorBrush(MediaColor.FromArgb(75, 255, 255, 255)), 0.8),
                        pillRect, 8, 8);
                    dc.DrawText(ftHint, new WpfPoint(pillRect.X + 12, pillRect.Y + 6));
                }

                DrawMagnifier(dc, _owner._lastMousePt);
            }
        }

        private static void DrawBadge(DrawingContext dc, string text, WpfPoint origin)
        {
            var ft = new FormattedText(
                text,
                System.Globalization.CultureInfo.CurrentUICulture,
                System.Windows.FlowDirection.LeftToRight,
                new Typeface(MagpieTheme.MonoFont, FontStyles.Normal, FontWeights.Medium, FontStretches.Normal),
                11.5,
                WpfBrushes.White,
                1.0);
            var rect = new WpfRect(origin.X, origin.Y, ft.Width + 16, ft.Height + 8);
            dc.DrawRoundedRectangle(
                new SolidColorBrush(MediaColor.FromArgb(228, 22, 22, 27)),
                new MediaPen(new SolidColorBrush(MediaColor.FromArgb(70, 255, 255, 255)), 0.8),
                rect, 6, 6);
            dc.DrawText(ft, new WpfPoint(rect.X + 8, rect.Y + 4));
        }

        private void DrawMagnifier(DrawingContext dc, ASPoint physPt)
        {
            const int grid = 11;
            const int cell = 11;
            const int boxSize = grid * cell;
            var dipPt = _owner.ToDip(physPt);

            var x = dipPt.X + 20;
            var y = dipPt.Y + 20;
            if (x + boxSize + 14 > ActualWidth) x = dipPt.X - boxSize - 22;
            if (y + boxSize + 58 > ActualHeight) y = dipPt.Y - boxSize - 62;

            var outer = new WpfRect(x - 4, y - 4, boxSize + 8, boxSize + 50);
            dc.DrawRoundedRectangle(
                new SolidColorBrush(MediaColor.FromArgb(240, 20, 20, 24)),
                new MediaPen(new SolidColorBrush(MediaColor.FromArgb(80, 255, 255, 255)), 1),
                outer, 10, 10);

            var cx = (int)Math.Round(physPt.X);
            var cy = (int)Math.Round(physPt.Y);
            var half = grid / 2;
            var gridPen = new MediaPen(new SolidColorBrush(MediaColor.FromArgb(28, 255, 255, 255)), 0.5);

            dc.PushClip(new RectangleGeometry(new WpfRect(x, y, boxSize, boxSize), 6, 6));
            for (var dy = -half; dy <= half; dy++)
            {
                for (var dx = -half; dx <= half; dx++)
                {
                    var c = _owner._snapshot.Pixels.GetPixel(cx + dx, cy + dy);
                    var r = new WpfRect(x + (dx + half) * cell, y + (dy + half) * cell, cell, cell);
                    dc.DrawRectangle(new SolidColorBrush(MediaColor.FromRgb(c.R, c.G, c.B)), gridPen, r);
                }
            }
            var centerRect = new WpfRect(x + half * cell, y + half * cell, cell, cell);
            dc.DrawRectangle(null, new MediaPen(new SolidColorBrush(MediaColor.FromRgb(10, 132, 255)), 1.6), centerRect);
            dc.Pop();

            var centerColor = _owner._snapshot.Pixels.GetPixel(cx, cy);
            // Color swatch dot
            dc.DrawRoundedRectangle(
                new SolidColorBrush(MediaColor.FromRgb(centerColor.R, centerColor.G, centerColor.B)),
                new MediaPen(WpfBrushes.White, 1),
                new WpfRect(x + 2, y + boxSize + 8, 12, 12), 3, 3);

            var ftHex = new FormattedText(
                $"{centerColor.HexString}   {cx},{cy}",
                System.Globalization.CultureInfo.CurrentUICulture,
                System.Windows.FlowDirection.LeftToRight,
                new Typeface(MagpieTheme.MonoFont, FontStyles.Normal, FontWeights.SemiBold, FontStretches.Normal),
                10.5,
                WpfBrushes.White,
                1.0);
            dc.DrawText(ftHex, new WpfPoint(x + 20, y + boxSize + 7));

            var ftRgb = new FormattedText(
                $"RGB {centerColor.RgbString} · C",
                System.Globalization.CultureInfo.CurrentUICulture,
                System.Windows.FlowDirection.LeftToRight,
                new Typeface(MagpieTheme.MonoFont, FontStyles.Normal, FontWeights.Normal, FontStretches.Normal),
                9.8,
                new SolidColorBrush(MediaColor.FromRgb(162, 162, 174)),
                1.0);
            dc.DrawText(ftRgb, new WpfPoint(x + 2, y + boxSize + 24));
        }
    }
}
