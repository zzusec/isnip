using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using iSnip.Core.Models;

namespace iSnip.App.Interop;

public static class WindowEnumerator
{
    private static readonly HashSet<string> IgnoredClasses = new(StringComparer.OrdinalIgnoreCase)
    {
        "Progman",
        "WorkerW",
        "Shell_TrayWnd",
        "Shell_SecondaryTrayWnd",
        "Windows.UI.Core.CoreWindow",
        "ApplicationFrameInputSinkWindow",
        "PopupHost"
    };

    public static List<WindowSnapCandidate> EnumerateVisibleWindows(
        int virtualLeft,
        int virtualTop,
        int virtualWidth,
        int virtualHeight)
    {
        var myPid = (uint)Environment.ProcessId;
        var result = new List<WindowSnapCandidate>();
        var screenBounds = new ASRect(0, 0, virtualWidth, virtualHeight);

        NativeMethods.EnumWindows((hwnd, _) =>
        {
            if (!NativeMethods.IsWindowVisible(hwnd) || NativeMethods.IsIconic(hwnd))
                return true;

            NativeMethods.GetWindowThreadProcessId(hwnd, out var pid);
            if (pid == myPid) return true;

            // Skip cloaked UWP / other virtual desktop windows
            if (NativeMethods.DwmGetWindowAttribute(hwnd, NativeMethods.DWMWA_CLOAKED, out int cloaked, sizeof(int)) == 0 && cloaked != 0)
                return true;

            var exStyle = NativeMethods.GetWindowLong(hwnd, NativeMethods.GWL_EXSTYLE);
            if ((exStyle & NativeMethods.WS_EX_TOOLWINDOW) != 0)
                return true;

            var clsSb = new StringBuilder(128);
            NativeMethods.GetClassName(hwnd, clsSb, clsSb.Capacity);
            var clsName = clsSb.ToString();
            if (IgnoredClasses.Contains(clsName))
                return true;

            // Prefer DWM extended frame bounds (strips Windows 11 invisible drop-shadow margin)
            NativeMethods.RECT rect;
            if (NativeMethods.DwmGetWindowAttribute(hwnd, NativeMethods.DWMWA_EXTENDED_FRAME_BOUNDS, out rect, Marshal.SizeOf<NativeMethods.RECT>()) != 0)
            {
                if (!NativeMethods.GetWindowRect(hwnd, out rect))
                    return true;
            }

            if (rect.Width < 24 || rect.Height < 24) return true;

            var unclipped = new ASRect(rect.Left - virtualLeft, rect.Top - virtualTop, rect.Width, rect.Height);
            var clamped = unclipped.Clamp(virtualWidth, virtualHeight);
            if (clamped.Width < 16 || clamped.Height < 16) return true;

            var titleLen = NativeMethods.GetWindowTextLength(hwnd);
            var title = string.Empty;
            if (titleLen > 0)
            {
                var titleSb = new StringBuilder(Math.Min(titleLen + 1, 256));
                NativeMethods.GetWindowText(hwnd, titleSb, titleSb.Capacity);
                title = titleSb.ToString();
            }

            var owner = string.Empty;
            try
            {
                using var proc = Process.GetProcessById((int)pid);
                owner = proc.ProcessName;
            }
            catch { }

            var cand = WindowSnapCandidate.Create(hwnd, clamped, unclipped, owner, title, screenBounds);
            if (cand != null) result.Add(cand);

            return true;
        }, 0);

        return result;
    }
}
