using System.Windows.Interop;
using iSnip.App.Interop;
using iSnip.Core.Models;

namespace iSnip.App.Services;

public enum HotkeyAction
{
    Screenshot = 1,
    WindowCapture = 2,
    LongshotCapture = 3,
    RecordCapture = 4,
    OcrCapture = 5,
    TranslateSelection = 6,
    TranslateCapture = 7,
    PinClipboard = 8,
    PinBorderToggle = 9
}

public sealed class GlobalHotkeyService : IDisposable
{
    private readonly HwndSource _hwndSource;
    private readonly Dictionary<int, HotkeyAction> _registered = [];

    public event Action<HotkeyAction>? HotkeyPressed;
    public List<string> LastRegistrationWarnings { get; } = [];

    public GlobalHotkeyService()
    {
        var p = new HwndSourceParameters("iSnipHotkeySink")
        {
            Width = 0,
            Height = 0,
            WindowStyle = 0
        };
        _hwndSource = new HwndSource(p);
        _hwndSource.AddHook(WndProc);
    }

    public void ApplyConfig(HotkeyConfig cfg)
    {
        UnregisterAll();
        LastRegistrationWarnings.Clear();

        Register(HotkeyAction.Screenshot, cfg.Screenshot);
        Register(HotkeyAction.WindowCapture, cfg.WindowCapture);
        Register(HotkeyAction.LongshotCapture, cfg.LongshotCapture);
        Register(HotkeyAction.RecordCapture, cfg.RecordCapture);
        Register(HotkeyAction.OcrCapture, cfg.OcrCapture);
        Register(HotkeyAction.TranslateSelection, cfg.TranslateSelection);
        Register(HotkeyAction.TranslateCapture, cfg.TranslateCapture);
        Register(HotkeyAction.PinClipboard, cfg.PinClipboard);
        Register(HotkeyAction.PinBorderToggle, cfg.PinBorderToggle);
    }

    private void Register(HotkeyAction action, HotkeyBinding binding)
    {
        if (binding.IsUnbound) return;
        const uint MOD_NOREPEAT = 0x4000;
        var mods = (uint)binding.Modifiers | MOD_NOREPEAT;
        var id = (int)action;
        if (NativeMethods.RegisterHotKey(_hwndSource.Handle, id, mods, (uint)binding.VirtualKey))
        {
            _registered[id] = action;
        }
        else
        {
            LastRegistrationWarnings.Add($"{action}: {binding.FormatDisplay()}");
        }
    }

    public void UnregisterAll()
    {
        foreach (var id in _registered.Keys)
            NativeMethods.UnregisterHotKey(_hwndSource.Handle, id);
        _registered.Clear();
    }

    private nint WndProc(nint hwnd, int msg, nint wParam, nint lParam, ref bool handled)
    {
        if (msg == NativeMethods.WM_HOTKEY && _registered.TryGetValue(wParam.ToInt32(), out var action))
        {
            handled = true;
            HotkeyPressed?.Invoke(action);
        }
        return 0;
    }

    public void Dispose()
    {
        UnregisterAll();
        _hwndSource.RemoveHook(WndProc);
        _hwndSource.Dispose();
    }
}
