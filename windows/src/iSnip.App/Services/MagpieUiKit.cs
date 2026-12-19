using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;
using System.Windows.Shell;
using MediaBrush = System.Windows.Media.Brush;
using MediaColor = System.Windows.Media.Color;
using WpfBrushes = System.Windows.Media.Brushes;
using WpfCursors = System.Windows.Input.Cursors;
using WpfOrientation = System.Windows.Controls.Orientation;

namespace iSnip.App.Services;

/// <summary>
/// Custom Magpie WPF controls with crisp ClearType rendering, Win11 WindowChrome shadow/snap,
/// SectionGroupRow headers, ToggleSwitch, SegmentedControl, and crisp vector buttons.
/// </summary>
public static class MagpieUiKit
{
    public static void MakeClickable(Border target, Action onClick)
    {
        WindowChrome.SetIsHitTestVisibleInChrome(target, true);
        var pressedInside = false;
        target.MouseLeftButtonDown += (_, e) =>
        {
            e.Handled = true;
            pressedInside = true;
            target.CaptureMouse();
        };
        target.MouseLeftButtonUp += (_, e) =>
        {
            e.Handled = true;
            var wasPressed = pressedInside;
            pressedInside = false;
            if (target.IsMouseCaptured) target.ReleaseMouseCapture();
            if (wasPressed)
            {
                var p = e.GetPosition(target);
                if (p.X >= -6 && p.Y >= -6 && p.X <= target.ActualWidth + 6 && p.Y <= target.ActualHeight + 6)
                    onClick();
            }
        };
        target.LostMouseCapture += (_, _) => pressedInside = false;
    }

    public static void ApplyCrispRenderingAndChrome(Window win, bool resizable = true, double captionHeight = 46)
    {
        win.UseLayoutRounding = true;
        win.SnapsToDevicePixels = true;
        TextOptions.SetTextFormattingMode(win, TextFormattingMode.Display);
        TextOptions.SetTextRenderingMode(win, TextRenderingMode.ClearType);
        RenderOptions.SetBitmapScalingMode(win, BitmapScalingMode.HighQuality);

        WindowChrome.SetWindowChrome(win, new WindowChrome
        {
            CaptionHeight = 0,
            CornerRadius = new CornerRadius(12),
            GlassFrameThickness = new Thickness(1),
            ResizeBorderThickness = resizable ? new Thickness(6) : new Thickness(0),
            UseAeroCaptionButtons = false
        });
    }

    public static Border CreateSectionGroupRow(MagpieTheme theme, string title, string? trailingText = null)
    {
        var dp = new DockPanel();
        if (!string.IsNullOrWhiteSpace(trailingText))
        {
            var trailing = new TextBlock
            {
                Text = trailingText,
                Foreground = theme.InkTertiary,
                FontFamily = MagpieTheme.MonoFont,
                FontSize = 11,
                VerticalAlignment = VerticalAlignment.Center
            };
            DockPanel.SetDock(trailing, Dock.Right);
            dp.Children.Add(trailing);
        }
        dp.Children.Add(new TextBlock
        {
            Text = title,
            Foreground = theme.InkSecondary,
            FontFamily = MagpieTheme.UiFont,
            FontSize = 11.5,
            FontWeight = FontWeights.Medium,
            VerticalAlignment = VerticalAlignment.Center
        });
        return new Border
        {
            Background = theme.SubtleSurface,
            Padding = new Thickness(20, 7.5, 20, 7.5),
            Child = dp
        };
    }

    public static Border CreateCard(MagpieTheme theme, double cornerRadius = 12, params UIElement[] rows)
    {
        var sp = new StackPanel();
        for (var i = 0; i < rows.Length; i++)
        {
            sp.Children.Add(rows[i]);
            if (i < rows.Length - 1)
                sp.Children.Add(new Border { Height = 1, Background = theme.RowDivider });
        }
        return new Border
        {
            Background = theme.CardBg,
            BorderBrush = theme.CardBorder,
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(cornerRadius),
            ClipToBounds = true,
            Margin = new Thickness(0, 0, 0, 14),
            Child = sp
        };
    }

    public static Border CreateSettingRow(MagpieTheme theme, string title, UIElement control, string? subtitle = null)
    {
        var dp = new DockPanel();
        control.SetValue(FrameworkElement.VerticalAlignmentProperty, VerticalAlignment.Center);
        DockPanel.SetDock(control, Dock.Right);
        dp.Children.Add(control);

        var textStack = new StackPanel
        {
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(0, 0, 16, 0)
        };
        textStack.Children.Add(new TextBlock
        {
            Text = title,
            Foreground = theme.InkPrimary,
            FontFamily = MagpieTheme.UiFont,
            FontSize = 13.5,
            FontWeight = FontWeights.Medium
        });
        if (!string.IsNullOrWhiteSpace(subtitle))
        {
            textStack.Children.Add(new TextBlock
            {
                Text = subtitle,
                Foreground = theme.InkSecondary,
                FontFamily = MagpieTheme.UiFont,
                FontSize = 11.5,
                TextWrapping = TextWrapping.Wrap,
                Margin = new Thickness(0, 3, 0, 0)
            });
        }
        dp.Children.Add(textStack);

        return new Border
        {
            Padding = new Thickness(18, 13, 18, 13),
            Child = dp
        };
    }

    /// <summary>
    /// Tactile capsule toggle switch replacing native checkbox squares.
    /// </summary>
    public static Border CreateToggleSwitch(MagpieTheme theme, bool initialValue, Action<bool> onChanged)
    {
        var value = initialValue;
        var thumb = new Ellipse
        {
            Width = 16,
            Height = 16,
            VerticalAlignment = VerticalAlignment.Center,
            HorizontalAlignment = System.Windows.HorizontalAlignment.Left
        };
        var track = new Border
        {
            Width = 38,
            Height = 22,
            CornerRadius = new CornerRadius(11),
            Padding = new Thickness(3),
            Cursor = WpfCursors.Hand,
            Child = thumb
        };

        void Refresh()
        {
            track.Background = value ? theme.ToggleOnTrack : theme.ToggleOffTrack;
            thumb.Fill = value ? theme.ToggleThumbOn : theme.ToggleThumbOff;
            thumb.Margin = value ? new Thickness(16, 0, 0, 0) : new Thickness(0);
        }

        Refresh();
        MakeClickable(track, () =>
        {
            value = !value;
            Refresh();
            onChanged(value);
        });
        return track;
    }

    /// <summary>
    /// Magpie capsule segmented control with floating elevated thumb.
    /// </summary>
    public static Border CreateSegmentedControl<T>(
        MagpieTheme theme,
        IReadOnlyList<(T Value, string Label)> options,
        T selected,
        Action<T> onSelected) where T : notnull
    {
        var current = selected;
        var panel = new StackPanel { Orientation = WpfOrientation.Horizontal };
        var items = new List<(T Value, Border Pill, TextBlock Label)>();

        void Refresh()
        {
            foreach (var (val, pill, lbl) in items)
            {
                var active = EqualityComparer<T>.Default.Equals(val, current);
                pill.Background = active ? theme.SegmentedThumb : WpfBrushes.Transparent;
                pill.BorderBrush = active ? theme.SegmentedThumbBorder : WpfBrushes.Transparent;
                lbl.Foreground = active ? theme.InkPrimary : theme.InkSecondary;
                lbl.FontWeight = active ? FontWeights.SemiBold : FontWeights.Normal;
            }
        }

        foreach (var (val, label) in options)
        {
            var v = val;
            var tb = new TextBlock
            {
                Text = label,
                FontFamily = MagpieTheme.UiFont,
                FontSize = 12,
                VerticalAlignment = VerticalAlignment.Center
            };
            var pill = new Border
            {
                CornerRadius = new CornerRadius(6.5),
                BorderThickness = new Thickness(1),
                Padding = new Thickness(11, 4.5, 11, 4.5),
                Cursor = WpfCursors.Hand,
                Child = tb
            };
            MakeClickable(pill, () =>
            {
                if (EqualityComparer<T>.Default.Equals(current, v)) return;
                current = v;
                Refresh();
                onSelected(v);
            });
            items.Add((v, pill, tb));
            panel.Children.Add(pill);
        }

        Refresh();
        return new Border
        {
            Background = theme.SegmentedTrack,
            CornerRadius = new CornerRadius(8.5),
            Padding = new Thickness(3),
            Child = panel
        };
    }

    /// <summary>
    /// High-contrast monochrome primary CTA button (matching Magpie solidBtnBg/solidBtnFg).
    /// </summary>
    public static Border CreateSolidButton(
        MagpieTheme theme,
        string label,
        Action onClick,
        string? iconPath = null,
        MediaBrush? customBg = null,
        MediaBrush? customHoverBg = null,
        MediaBrush? customFg = null,
        double height = 30)
    {
        var bg = customBg ?? theme.SolidBtnBg;
        var hoverBg = customHoverBg ?? theme.SolidBtnHoverBg;
        var fg = customFg ?? theme.SolidBtnFg;

        var content = new StackPanel
        {
            Orientation = WpfOrientation.Horizontal,
            VerticalAlignment = VerticalAlignment.Center,
            HorizontalAlignment = System.Windows.HorizontalAlignment.Center
        };
        if (!string.IsNullOrEmpty(iconPath))
        {
            var icon = MagpieIcons.CreateIcon(iconPath, fg, size: 13.5, strokeThickness: 1.9);
            if (icon is FrameworkElement fe) fe.Margin = new Thickness(0, 0, 6, 0);
            content.Children.Add(icon);
        }
        content.Children.Add(new TextBlock
        {
            Text = label,
            Foreground = fg,
            FontFamily = MagpieTheme.UiFont,
            FontSize = 12.5,
            FontWeight = FontWeights.SemiBold,
            VerticalAlignment = VerticalAlignment.Center
        });

        var pill = new Border
        {
            Height = height,
            CornerRadius = new CornerRadius(7.5),
            Padding = new Thickness(12, 0, 12, 0),
            Background = bg,
            Cursor = WpfCursors.Hand,
            Child = content
        };
        pill.MouseEnter += (_, _) => pill.Background = hoverBg;
        pill.MouseLeave += (_, _) => pill.Background = bg;
        MakeClickable(pill, onClick);
        return pill;
    }

    /// <summary>
    /// Secondary hairline-bordered pill button.
    /// </summary>
    public static Border CreateOutlineButton(
        MagpieTheme theme,
        string label,
        Action onClick,
        string? iconPath = null,
        double height = 30)
    {
        var content = new StackPanel
        {
            Orientation = WpfOrientation.Horizontal,
            VerticalAlignment = VerticalAlignment.Center,
            HorizontalAlignment = System.Windows.HorizontalAlignment.Center
        };
        if (!string.IsNullOrEmpty(iconPath))
        {
            var icon = MagpieIcons.CreateIcon(iconPath, theme.InkPrimary, size: 13.5, strokeThickness: 1.7);
            if (icon is FrameworkElement fe) fe.Margin = new Thickness(0, 0, 6, 0);
            content.Children.Add(icon);
        }
        content.Children.Add(new TextBlock
        {
            Text = label,
            Foreground = theme.InkPrimary,
            FontFamily = MagpieTheme.UiFont,
            FontSize = 12.5,
            FontWeight = FontWeights.Medium,
            VerticalAlignment = VerticalAlignment.Center
        });

        var pill = new Border
        {
            Height = height,
            CornerRadius = new CornerRadius(7.5),
            Padding = new Thickness(11, 0, 11, 0),
            Background = theme.CardBg,
            BorderBrush = theme.CardBorder,
            BorderThickness = new Thickness(1),
            Cursor = WpfCursors.Hand,
            Child = content
        };
        pill.MouseEnter += (_, _) => pill.Background = theme.HoverSurface;
        pill.MouseLeave += (_, _) => pill.Background = theme.CardBg;
        MakeClickable(pill, onClick);
        return pill;
    }

    /// <summary>
    /// Crisp icon-only pill button for floating toolbars & window headers.
    /// </summary>
    public static Border CreateIconButton(
        MagpieTheme theme,
        string iconPath,
        string tooltip,
        Action onClick,
        Func<bool>? isActive = null,
        MediaBrush? iconColor = null,
        double size = 30,
        double iconSize = 15)
    {
        var stroke = iconColor ?? theme.InkPrimary;
        var pill = new Border
        {
            Width = size,
            Height = size,
            CornerRadius = new CornerRadius(7),
            Background = WpfBrushes.Transparent,
            BorderBrush = WpfBrushes.Transparent,
            BorderThickness = new Thickness(1),
            ToolTip = tooltip,
            Cursor = WpfCursors.Hand,
            Child = MagpieIcons.CreateIcon(iconPath, stroke, size: iconSize, strokeThickness: 1.7)
        };

        void SyncState(bool hovered)
        {
            var active = isActive?.Invoke() ?? false;
            if (active)
            {
                pill.Background = theme.NavActivePill;
                pill.BorderBrush = theme.FocusBorder;
            }
            else if (hovered)
            {
                pill.Background = theme.HoverSurface;
                pill.BorderBrush = WpfBrushes.Transparent;
            }
            else
            {
                pill.Background = WpfBrushes.Transparent;
                pill.BorderBrush = WpfBrushes.Transparent;
            }
        }

        SyncState(false);
        pill.Tag = (Action)(() => SyncState(false));
        pill.MouseEnter += (_, _) => SyncState(true);
        pill.MouseLeave += (_, _) => SyncState(false);
        MakeClickable(pill, () =>
        {
            onClick();
            SyncState(true);
        });
        return pill;
    }

    public static void RefreshIconButtonState(Border btn)
    {
        if (btn.Tag is Action sync) sync();
    }

    /// <summary>
    /// Clean borderless window titlebar with MagpieBrandMark, title, drag-to-move, and crisp Minimize/Close controls.
    /// </summary>
    public static Border CreateWindowTitleBar(
        Window win,
        MagpieTheme theme,
        string title,
        string? versionBadge = null,
        bool showMinimize = true)
    {
        var dp = new DockPanel { Height = 44 };

        var controls = new StackPanel
        {
            Orientation = WpfOrientation.Horizontal,
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(0, 0, 10, 0)
        };

        if (showMinimize)
        {
            var minBtn = CreateIconButton(theme, MagpieIcons.Minimize, "Minimize", () => win.WindowState = WindowState.Minimized, size: 28, iconSize: 12);
            minBtn.Margin = new Thickness(0, 0, 2, 0);
            controls.Children.Add(minBtn);
        }

        var closeBtn = new Border
        {
            Width = 28,
            Height = 28,
            CornerRadius = new CornerRadius(7),
            Background = WpfBrushes.Transparent,
            Cursor = WpfCursors.Hand,
            Child = MagpieIcons.CreateIcon(MagpieIcons.Close, theme.InkSecondary, size: 12, strokeThickness: 1.8)
        };
        closeBtn.MouseEnter += (_, _) =>
        {
            closeBtn.Background = theme.Danger;
            closeBtn.Child = MagpieIcons.CreateIcon(MagpieIcons.Close, WpfBrushes.White, size: 12, strokeThickness: 1.8);
        };
        closeBtn.MouseLeave += (_, _) =>
        {
            closeBtn.Background = WpfBrushes.Transparent;
            closeBtn.Child = MagpieIcons.CreateIcon(MagpieIcons.Close, theme.InkSecondary, size: 12, strokeThickness: 1.8);
        };
        MakeClickable(closeBtn, () => win.Close());
        WindowChrome.SetIsHitTestVisibleInChrome(controls, true);
        controls.MouseLeftButtonDown += (_, e) => e.Handled = true;
        controls.Children.Add(closeBtn);

        DockPanel.SetDock(controls, Dock.Right);
        dp.Children.Add(controls);

        var leftBrand = new StackPanel
        {
            Orientation = WpfOrientation.Horizontal,
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(16, 0, 0, 0)
        };
        var mark = MagpieIcons.CreateBrandMark(theme.InkPrimary, size: 17);
        if (mark is FrameworkElement mfe) mfe.Margin = new Thickness(0, 0, 9, 0);
        leftBrand.Children.Add(mark);
        leftBrand.Children.Add(new TextBlock
        {
            Text = title,
            Foreground = theme.InkPrimary,
            FontFamily = MagpieTheme.UiFont,
            FontSize = 13.5,
            FontWeight = FontWeights.SemiBold,
            VerticalAlignment = VerticalAlignment.Center
        });
        if (!string.IsNullOrEmpty(versionBadge))
        {
            leftBrand.Children.Add(new Border
            {
                Background = theme.SubtleSurface,
                BorderBrush = theme.CardBorder,
                BorderThickness = new Thickness(1),
                CornerRadius = new CornerRadius(5),
                Padding = new Thickness(6, 1.5, 6, 1.5),
                Margin = new Thickness(8, 0, 0, 0),
                VerticalAlignment = VerticalAlignment.Center,
                Child = new TextBlock
                {
                    Text = versionBadge,
                    Foreground = theme.InkSecondary,
                    FontFamily = MagpieTheme.MonoFont,
                    FontSize = 10.5
                }
            });
        }
        dp.Children.Add(leftBrand);

        var header = new Border
        {
            Background = WpfBrushes.Transparent,
            BorderBrush = theme.RowDivider,
            BorderThickness = new Thickness(0, 0, 0, 1),
            Child = dp
        };
        header.MouseLeftButtonDown += (_, e) =>
        {
            if (!e.Handled && e.LeftButton == MouseButtonState.Pressed) win.DragMove();
        };
        return header;
    }

    public static System.Windows.Controls.TextBox CreateStyledTextBox(MagpieTheme theme, string text = "", bool multiline = false, bool readOnly = false)
    {
        return new System.Windows.Controls.TextBox
        {
            Text = text,
            IsReadOnly = readOnly,
            AcceptsReturn = multiline,
            TextWrapping = multiline ? TextWrapping.Wrap : TextWrapping.NoWrap,
            VerticalScrollBarVisibility = multiline ? ScrollBarVisibility.Auto : ScrollBarVisibility.Disabled,
            Background = theme.SubtleSurface,
            Foreground = theme.InkPrimary,
            CaretBrush = theme.InkPrimary,
            SelectionBrush = theme.Accent,
            BorderBrush = theme.CardBorder,
            BorderThickness = new Thickness(1),
            Padding = multiline ? new Thickness(12, 10, 12, 10) : new Thickness(10, 5, 10, 5),
            FontFamily = MagpieTheme.UiFont,
            FontSize = multiline ? 13.5 : 12.5
        };
    }
}
