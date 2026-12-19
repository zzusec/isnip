using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using iSnip.App.Interop;
using iSnip.App.Services;
using iSnip.Core.L10n;
using iSnip.Core.Models;
using WpfBrushes = System.Windows.Media.Brushes;
using WpfCursors = System.Windows.Input.Cursors;
using WpfKey = System.Windows.Input.Key;
using WpfOrientation = System.Windows.Controls.Orientation;

namespace iSnip.App.Views;

/// <summary>
/// Modern Magpie WPF rounded tray popup menu replacing legacy WinForms ContextMenuStrip.
/// Features crisp 1.7px vector icons, aligned monospace hotkey pills, smooth hover & auto-dismiss.
/// </summary>
public sealed class TrayMenuWindow : Window
{
    public sealed record MenuActionItem(string Title, string IconPath, string? Shortcut, Action OnClick, bool IsDanger = false);

    public TrayMenuWindow(AppConfig config, IReadOnlyList<MenuActionItem?> items)
    {
        var theme = MagpieTheme.Current;
        WindowStyle = WindowStyle.None;
        AllowsTransparency = true;
        Background = WpfBrushes.Transparent;
        Topmost = true;
        ShowInTaskbar = false;
        SizeToContent = SizeToContent.WidthAndHeight;
        ResizeMode = ResizeMode.NoResize;
        UseLayoutRounding = true;
        SnapsToDevicePixels = true;
        TextOptions.SetTextFormattingMode(this, TextFormattingMode.Display);
        TextOptions.SetTextRenderingMode(this, TextRenderingMode.ClearType);

        var stack = new StackPanel { MinWidth = 236 };

        // Compact brand header strip
        var headerRow = new DockPanel { Margin = new Thickness(10, 6, 10, 6) };
        var ver = new TextBlock
        {
            Text = $"v{AppConfig.CurrentVersion}",
            Foreground = theme.InkTertiary,
            FontFamily = MagpieTheme.MonoFont,
            FontSize = 10.5,
            VerticalAlignment = VerticalAlignment.Center
        };
        DockPanel.SetDock(ver, Dock.Right);
        headerRow.Children.Add(ver);

        var brandLeft = new StackPanel { Orientation = WpfOrientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        var mark = MagpieIcons.CreateBrandMark(theme.InkPrimary, 14);
        if (mark is FrameworkElement mfe) mfe.Margin = new Thickness(0, 0, 7, 0);
        brandLeft.Children.Add(mark);
        brandLeft.Children.Add(new TextBlock
        {
            Text = "iSnip",
            Foreground = theme.InkPrimary,
            FontFamily = MagpieTheme.UiFont,
            FontSize = 12.5,
            FontWeight = FontWeights.SemiBold,
            VerticalAlignment = VerticalAlignment.Center
        });
        headerRow.Children.Add(brandLeft);
        stack.Children.Add(headerRow);
        stack.Children.Add(new Border { Height = 1, Background = theme.RowDivider, Margin = new Thickness(4, 2, 4, 4) });

        foreach (var item in items)
        {
            if (item == null)
            {
                stack.Children.Add(new Border { Height = 1, Background = theme.RowDivider, Margin = new Thickness(8, 4, 8, 4) });
                continue;
            }

            var current = item;
            var iconColor = current.IsDanger ? theme.Danger : theme.InkSecondary;
            var textColor = current.IsDanger ? theme.Danger : theme.InkPrimary;

            var rowDock = new DockPanel();
            if (!string.IsNullOrEmpty(current.Shortcut))
            {
                var hk = new TextBlock
                {
                    Text = current.Shortcut,
                    Foreground = theme.InkTertiary,
                    FontFamily = MagpieTheme.MonoFont,
                    FontSize = 11,
                    VerticalAlignment = VerticalAlignment.Center,
                    Margin = new Thickness(14, 0, 0, 0)
                };
                DockPanel.SetDock(hk, Dock.Right);
                rowDock.Children.Add(hk);
            }

            var left = new StackPanel { Orientation = WpfOrientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            var icon = MagpieIcons.CreateIcon(current.IconPath, iconColor, size: 14, strokeThickness: 1.7);
            if (icon is FrameworkElement ife) ife.Margin = new Thickness(0, 0, 9, 0);
            left.Children.Add(icon);
            left.Children.Add(new TextBlock
            {
                Text = current.Title,
                Foreground = textColor,
                FontFamily = MagpieTheme.UiFont,
                FontSize = 12.5,
                VerticalAlignment = VerticalAlignment.Center
            });
            rowDock.Children.Add(left);

            var rowBorder = new Border
            {
                Height = 32,
                CornerRadius = new CornerRadius(7),
                Padding = new Thickness(10, 0, 10, 0),
                Background = WpfBrushes.Transparent,
                Cursor = WpfCursors.Hand,
                Child = rowDock
            };

            rowBorder.MouseEnter += (_, _) => rowBorder.Background = current.IsDanger
                ? new SolidColorBrush(System.Windows.Media.Color.FromArgb(30, 229, 72, 77))
                : theme.HoverSurface;
            rowBorder.MouseLeave += (_, _) => rowBorder.Background = WpfBrushes.Transparent;
            MagpieUiKit.MakeClickable(rowBorder, () =>
            {
                Close();
                current.OnClick();
            });
            stack.Children.Add(rowBorder);
        }

        Content = new Border
        {
            Background = theme.FloatingBarBg,
            BorderBrush = theme.FloatingBarBorder,
            BorderThickness = new Thickness(1),
            CornerRadius = new CornerRadius(12),
            Padding = new Thickness(6),
            Margin = new Thickness(12),
            Effect = new System.Windows.Media.Effects.DropShadowEffect
            {
                BlurRadius = 24,
                ShadowDepth = 6,
                Opacity = theme.IsDark ? 0.42 : 0.18,
                Color = Colors.Black
            },
            Child = stack
        };

        Loaded += (_, _) =>
        {
            var hwnd = new WindowInteropHelper(this).Handle;
            NativeMethods.SetWindowDisplayAffinity(hwnd, NativeMethods.WDA_EXCLUDEFROMCAPTURE);

            var src = PresentationSource.FromVisual(this);
            var sx = src?.CompositionTarget?.TransformToDevice.M11 ?? 1.0;
            var sy = src?.CompositionTarget?.TransformToDevice.M22 ?? 1.0;

            var area = SystemParameters.WorkArea;
            if (NativeMethods.GetCursorPos(out var pt))
            {
                var cx = pt.X / sx;
                var cy = pt.Y / sy;
                Left = Math.Clamp(cx - ActualWidth + 24, area.Left + 4, Math.Max(area.Left + 4, area.Right - ActualWidth - 4));
                Top = Math.Clamp(cy - ActualHeight + 8, area.Top + 4, Math.Max(area.Top + 4, area.Bottom - ActualHeight - 4));
            }
            else
            {
                Left = area.Right - ActualWidth - 10;
                Top = area.Bottom - ActualHeight - 10;
            }
            Activate();
            Focus();
        };

        Deactivated += (_, _) => { try { Close(); } catch { } };
        PreviewKeyDown += (_, e) => { if (e.Key == WpfKey.Escape) { Close(); e.Handled = true; } };
    }
}
