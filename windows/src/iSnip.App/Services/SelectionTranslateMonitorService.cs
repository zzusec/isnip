using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Threading;
using iSnip.App.Interop;
using iSnip.Core.L10n;
using WpfBrushes = System.Windows.Media.Brushes;
using WpfCursors = System.Windows.Input.Cursors;
using WpfOrientation = System.Windows.Controls.Orientation;

namespace iSnip.App.Services;

/// <summary>
/// Non-invasive UI Automation text-selection watcher that presents a compact floating
/// "Translate" pill near the cursor when <see cref="iSnip.Core.Models.AppConfig.ShowSelectionTranslateButton"/> is enabled.
/// Never simulates Ctrl+C, never mutates the clipboard, and strictly skips password controls.
/// </summary>
public sealed class SelectionTranslateMonitorService : IDisposable
{
    public const int MaxSelectionCharacters = 4096;

    private nint _mouseHook;
    private NativeMethods.LowLevelMouseProc? _mouseProc;
    private CancellationTokenSource? _probeCts;
    private SelectionTranslatePillWindow? _pillWindow;
    private int _downX;
    private int _downY;
    private long _lastUpTickMs;
    private bool _hasMouseDown;
    private bool _enabled;
    private bool _disposed;

    public Func<bool>? CanPresentPopup { get; set; }
    public event Action<string>? TranslateRequested;

    public bool IsEnabled => _enabled;

    public void SetEnabled(bool enabled)
    {
        if (_disposed) return;
        if (_enabled == enabled)
        {
            if (!enabled) DismissPill();
            return;
        }

        _enabled = enabled;
        CancelPendingProbe();
        DismissPill();

        if (enabled)
            InstallHook();
        else
            UninstallHook();
    }

    private void InstallHook()
    {
        if (_mouseHook != 0) return;
        _mouseProc = OnLowLevelMouse;
        _mouseHook = NativeMethods.SetWindowsHookEx(
            NativeMethods.WH_MOUSE_LL,
            _mouseProc,
            NativeMethods.GetModuleHandle(null),
            0);
    }

    private void UninstallHook()
    {
        if (_mouseHook != 0)
        {
            NativeMethods.UnhookWindowsHookEx(_mouseHook);
            _mouseHook = 0;
        }
        _mouseProc = null;
    }

    private nint OnLowLevelMouse(int nCode, nint wParam, nint lParam)
    {
        if (nCode >= 0 && _enabled)
        {
            var msg = (int)wParam;
            if (msg == NativeMethods.WM_LBUTTONDOWN)
            {
                var info = Marshal.PtrToStructure<NativeMethods.MSLLHOOKSTRUCT>(lParam);
                if (!IsPointInsideActivePill(info.pt.X, info.pt.Y))
                {
                    _downX = info.pt.X;
                    _downY = info.pt.Y;
                    _hasMouseDown = true;
                    CancelPendingProbe();
                    DismissPillAsync();
                }
            }
            else if (msg == NativeMethods.WM_LBUTTONUP)
            {
                var info = Marshal.PtrToStructure<NativeMethods.MSLLHOOKSTRUCT>(lParam);
                if (!IsPointInsideActivePill(info.pt.X, info.pt.Y) && _hasMouseDown)
                {
                    _hasMouseDown = false;
                    var dx = info.pt.X - _downX;
                    var dy = info.pt.Y - _downY;
                    var distSq = dx * dx + dy * dy;
                    var nowTick = Environment.TickCount64;
                    var isDoubleClick = (nowTick - _lastUpTickMs) <= 450;
                    _lastUpTickMs = nowTick;

                    if (distSq >= 36 || isDoubleClick)
                        ScheduleSelectionProbe(info.pt.X, info.pt.Y);
                }
            }
            else if (msg is NativeMethods.WM_RBUTTONDOWN or NativeMethods.WM_MBUTTONDOWN or NativeMethods.WM_MOUSEWHEEL)
            {
                _hasMouseDown = false;
                CancelPendingProbe();
                DismissPillAsync();
            }
        }

        return NativeMethods.CallNextHookEx(_mouseHook, nCode, wParam, lParam);
    }

    private bool IsPointInsideActivePill(int screenX, int screenY)
    {
        var pill = _pillWindow;
        if (pill == null) return false;
        return pill.ContainsScreenPoint(screenX, screenY);
    }

    private void ScheduleSelectionProbe(int screenX, int screenY)
    {
        CancelPendingProbe();
        var cts = new CancellationTokenSource();
        _probeCts = cts;
        var ct = cts.Token;

        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay(95, ct);
                if (!_enabled || ct.IsCancellationRequested) return;

                var fgHwnd = NativeMethods.GetForegroundWindow();
                if (fgHwnd == 0) return;
                NativeMethods.GetWindowThreadProcessId(fgHwnd, out var fgPid);
                if (fgPid == (uint)Environment.ProcessId)
                    return;

                // Strictly skip password fields and read via non-invasive UI Automation TextPattern
                var focused = AutomationElement.FocusedElement;
                if (focused == null || focused.Current.IsPassword)
                    return;

                var text = TranslationService.TryReadSelectedTextViaUia();
                if (string.IsNullOrWhiteSpace(text))
                    return;

                if (text.Length > MaxSelectionCharacters)
                    text = text[..MaxSelectionCharacters];

                System.Windows.Application.Current?.Dispatcher.BeginInvoke(() =>
                {
                    if (!_enabled || ct.IsCancellationRequested) return;
                    if (CanPresentPopup != null && !CanPresentPopup()) return;
                    PresentPill(text, screenX, screenY);
                });
            }
            catch
            {
                // Ignore UIA transient cross-process element disposal
            }
        }, ct);
    }

    private void PresentPill(string selectedText, int screenX, int screenY)
    {
        DismissPill();
        var win = new SelectionTranslatePillWindow(selectedText, screenX, screenY, text =>
        {
            DismissPill();
            TranslateRequested?.Invoke(text);
        });
        _pillWindow = win;
        win.Show();
    }

    private void CancelPendingProbe()
    {
        var old = Interlocked.Exchange(ref _probeCts, null);
        if (old != null)
        {
            try { old.Cancel(); } catch { }
            old.Dispose();
        }
    }

    private void DismissPillAsync()
    {
        if (_pillWindow == null) return;
        System.Windows.Application.Current?.Dispatcher.BeginInvoke(DismissPill);
    }

    public void DismissPill()
    {
        var win = _pillWindow;
        _pillWindow = null;
        if (win != null)
        {
            try { win.Close(); } catch { }
        }
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        _enabled = false;
        CancelPendingProbe();
        UninstallHook();
        DismissPill();
    }

    private sealed class SelectionTranslatePillWindow : Window
    {
        private NativeMethods.RECT _screenBounds;
        private readonly DispatcherTimer _autoHideTimer;

        public SelectionTranslatePillWindow(string selectedText, int anchorScreenX, int anchorScreenY, Action<string> onActivate)
        {
            var theme = MagpieTheme.Current;
            WindowStyle = WindowStyle.None;
            AllowsTransparency = true;
            Background = WpfBrushes.Transparent;
            Topmost = true;
            ShowInTaskbar = false;
            ShowActivated = false;
            Focusable = false;
            SizeToContent = SizeToContent.WidthAndHeight;
            ResizeMode = ResizeMode.NoResize;

            var row = new StackPanel
            {
                Orientation = WpfOrientation.Horizontal,
                VerticalAlignment = VerticalAlignment.Center
            };
            var icon = MagpieIcons.CreateIcon(MagpieIcons.Translate, theme.InkPrimary, size: 13.5, strokeThickness: 1.75);
            if (icon is FrameworkElement fe) fe.Margin = new Thickness(0, 0, 6, 0);
            row.Children.Add(icon);
            row.Children.Add(new TextBlock
            {
                Text = Strings.Tr("翻译", "Translate"),
                Foreground = theme.InkPrimary,
                FontFamily = MagpieTheme.UiFont,
                FontSize = 12,
                FontWeight = FontWeights.SemiBold,
                VerticalAlignment = VerticalAlignment.Center
            });

            var pill = new Border
            {
                Background = theme.FloatingBarBg,
                BorderBrush = theme.FloatingBarBorder,
                BorderThickness = new Thickness(1),
                CornerRadius = new CornerRadius(9),
                Padding = new Thickness(10, 5, 11, 5),
                Margin = new Thickness(8),
                Cursor = WpfCursors.Hand,
                Effect = new System.Windows.Media.Effects.DropShadowEffect
                {
                    BlurRadius = 16,
                    ShadowDepth = 4,
                    Opacity = 0.24,
                    Color = Colors.Black
                },
                Child = row
            };
            pill.MouseEnter += (_, _) => pill.BorderBrush = theme.FocusBorder;
            pill.MouseLeave += (_, _) => pill.BorderBrush = theme.FloatingBarBorder;
            pill.MouseLeftButtonDown += (_, e) => e.Handled = true;
            pill.MouseLeftButtonUp += (_, e) =>
            {
                e.Handled = true;
                onActivate(selectedText);
            };

            Content = pill;

            _autoHideTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(5.5) };
            _autoHideTimer.Tick += (_, _) =>
            {
                _autoHideTimer.Stop();
                try { Close(); } catch { }
            };

            SourceInitialized += (_, _) =>
            {
                var hwnd = new WindowInteropHelper(this).Handle;
                var exStyle = NativeMethods.GetWindowLong(hwnd, NativeMethods.GWL_EXSTYLE);
                NativeMethods.SetWindowLong(hwnd, NativeMethods.GWL_EXSTYLE, exStyle | NativeMethods.WS_EX_NOACTIVATE | NativeMethods.WS_EX_TOOLWINDOW);
                NativeMethods.SetWindowDisplayAffinity(hwnd, NativeMethods.WDA_EXCLUDEFROMCAPTURE);
            };

            Loaded += (_, _) =>
            {
                var src = PresentationSource.FromVisual(this);
                var scaleX = src?.CompositionTarget?.TransformToDevice.M11 ?? 1.0;
                var scaleY = src?.CompositionTarget?.TransformToDevice.M22 ?? 1.0;
                var area = SystemParameters.WorkArea;
                var dipX = (anchorScreenX / scaleX) + 8;
                var dipY = (anchorScreenY / scaleY) + 12;
                Left = Math.Clamp(dipX, area.Left + 6, Math.Max(area.Left + 6, area.Right - ActualWidth - 6));
                Top = Math.Clamp(dipY, area.Top + 6, Math.Max(area.Top + 6, area.Bottom - ActualHeight - 6));

                var hwnd = new WindowInteropHelper(this).Handle;
                NativeMethods.GetWindowRect(hwnd, out _screenBounds);
                _autoHideTimer.Start();
            };

            Closed += (_, _) => _autoHideTimer.Stop();
        }

        public bool ContainsScreenPoint(int x, int y)
            => x >= _screenBounds.Left && x <= _screenBounds.Right
               && y >= _screenBounds.Top && y <= _screenBounds.Bottom;
    }
}
