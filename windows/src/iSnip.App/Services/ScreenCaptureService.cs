using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using iSnip.App.Interop;
using iSnip.Core.Imaging;
using iSnip.Core.Models;
using DrawingPixelFormat = System.Drawing.Imaging.PixelFormat;

namespace iSnip.App.Services;

public sealed record ScreenSnapshot(
    int VirtualLeft,
    int VirtualTop,
    int Width,
    int Height,
    PixelBufferRgba Pixels,
    BitmapSource Bitmap);

public static class ScreenCaptureService
{
    public static (int Left, int Top, int Width, int Height) GetVirtualScreenBounds()
    {
        var left = NativeMethods.GetSystemMetrics(NativeMethods.SM_XVIRTUALSCREEN);
        var top = NativeMethods.GetSystemMetrics(NativeMethods.SM_YVIRTUALSCREEN);
        var width = NativeMethods.GetSystemMetrics(NativeMethods.SM_CXVIRTUALSCREEN);
        var height = NativeMethods.GetSystemMetrics(NativeMethods.SM_CYVIRTUALSCREEN);
        return (left, top, Math.Max(1, width), Math.Max(1, height));
    }

    /// <summary>
    /// Zero-flicker instant full virtual-desktop freeze capture across all monitors at native physical DPI.
    /// </summary>
    public static ScreenSnapshot CaptureVirtualScreen()
    {
        var (left, top, width, height) = GetVirtualScreenBounds();
        var pixels = CaptureRegionPixels(left, top, width, height);
        var bmp = ToBitmapSource(pixels);
        return new ScreenSnapshot(left, top, width, height, pixels, bmp);
    }

    public static PixelBufferRgba CaptureRegionPixels(int screenX, int screenY, int width, int height)
    {
        width = Math.Max(1, width);
        height = Math.Max(1, height);
        using var bmp = new Bitmap(width, height, DrawingPixelFormat.Format32bppArgb);
        using (var g = Graphics.FromImage(bmp))
        {
            g.CopyFromScreen(screenX, screenY, 0, 0, new System.Drawing.Size(width, height), CopyPixelOperation.SourceCopy);
        }
        return BitmapToPixelBuffer(bmp);
    }

    public delegate bool PrintWindowInvoker(nint hwnd, nint hdc, uint flags);

    /// <summary>
    /// Independent occlusion-free window capture using PrintWindow(PW_RENDERFULLCONTENT)
    /// trimmed precisely to DWMWA_EXTENDED_FRAME_BOUNDS (no drop shadow margin, Windows 11 rounded corners preserved).
    /// Returns <c>null</c> if PrintWindow fails — NEVER falls back to desktop CopyFromScreen so overlapping
    /// windows can never leak into isolated window captures.
    /// </summary>
    public static PixelBufferRgba? CaptureWindowIndependent(nint hwnd, PrintWindowInvoker? printWindowOverride = null)
    {
        if (hwnd == 0 || !NativeMethods.IsWindowVisible(hwnd) || NativeMethods.IsIconic(hwnd))
            return null;

        if (!NativeMethods.GetWindowRect(hwnd, out var winRect))
            return null;
        if (winRect.Width <= 0 || winRect.Height <= 0)
            return null;

        NativeMethods.RECT extRect;
        var hasExt = NativeMethods.DwmGetWindowAttribute(
            hwnd,
            NativeMethods.DWMWA_EXTENDED_FRAME_BOUNDS,
            out extRect,
            Marshal.SizeOf<NativeMethods.RECT>()) == 0;

        var printFn = printWindowOverride ?? NativeMethods.PrintWindow;

        using var fullBmp = new Bitmap(winRect.Width, winRect.Height, DrawingPixelFormat.Format32bppArgb);
        bool ok;
        using (var g = Graphics.FromImage(fullBmp))
        {
            var hdc = g.GetHdc();
            try
            {
                ok = printFn(hwnd, hdc, NativeMethods.PW_RENDERFULLCONTENT);
                if (!ok) ok = printFn(hwnd, hdc, 0);
            }
            finally
            {
                g.ReleaseHdc(hdc);
            }
        }

        if (!ok)
        {
            return null;
        }

        var fullBuf = BitmapToPixelBuffer(fullBmp);
        // Ensure opaque fallback if GDI PrintWindow left alpha channel zeroed
        var hasAnyAlpha = false;
        for (var i = 3; i < fullBuf.Data.Length; i += 4)
        {
            if (fullBuf.Data[i] != 0) { hasAnyAlpha = true; break; }
        }
        if (!hasAnyAlpha)
        {
            for (var i = 3; i < fullBuf.Data.Length; i += 4)
                fullBuf.Data[i] = 255;
        }

        if (hasExt)
        {
            var cropRect = new PixelRect(
                extRect.Left - winRect.Left,
                extRect.Top - winRect.Top,
                extRect.Width,
                extRect.Height);
            var cropped = fullBuf.Crop(cropRect);
            if (cropped != null)
            {
                ApplyWindows11RoundedCornerMask(cropped, radius: 8);
                return cropped;
            }
        }

        ApplyWindows11RoundedCornerMask(fullBuf, radius: 8);
        return fullBuf;
    }

    private static void ApplyWindows11RoundedCornerMask(PixelBufferRgba buf, int radius)
    {
        if (buf.Width < radius * 3 || buf.Height < radius * 3) return;
        var r = (double)radius;
        for (var y = 0; y < radius; y++)
        {
            for (var x = 0; x < radius; x++)
            {
                var dx = r - x - 0.5;
                var dy = r - y - 0.5;
                var dist = Math.Sqrt(dx * dx + dy * dy);
                if (dist <= r - 0.5) continue;
                var cov = Math.Clamp(r + 0.5 - dist, 0.0, 1.0);

                void Mask(int px, int py)
                {
                    var idx = (py * buf.Width + px) * 4 + 3;
                    buf.Data[idx] = (byte)Math.Round(buf.Data[idx] * cov);
                }

                Mask(x, y);
                Mask(buf.Width - 1 - x, y);
                Mask(x, buf.Height - 1 - y);
                Mask(buf.Width - 1 - x, buf.Height - 1 - y);
            }
        }
    }

    public static PixelBufferRgba BitmapToPixelBuffer(Bitmap bmp)
    {
        var rect = new Rectangle(0, 0, bmp.Width, bmp.Height);
        var data = bmp.LockBits(rect, ImageLockMode.ReadOnly, DrawingPixelFormat.Format32bppArgb);
        try
        {
            var bytes = new byte[Math.Abs(data.Stride) * bmp.Height];
            Marshal.Copy(data.Scan0, bytes, 0, bytes.Length);
            return PixelBufferRgba.FromBgra32(bmp.Width, bmp.Height, bytes, data.Stride);
        }
        finally
        {
            bmp.UnlockBits(data);
        }
    }

    public static BitmapSource ToBitmapSource(PixelBufferRgba buf)
    {
        var bgra = buf.ToBgra32();
        var wb = BitmapSource.Create(
            buf.Width,
            buf.Height,
            96,
            96,
            PixelFormats.Bgra32,
            null,
            bgra,
            buf.Width * 4);
        wb.Freeze();
        return wb;
    }

    public static PixelBufferRgba FromBitmapSource(BitmapSource src)
    {
        BitmapSource formatted = src.Format == PixelFormats.Bgra32
            ? src
            : new FormatConvertedBitmap(src, PixelFormats.Bgra32, null, 0);
        var stride = formatted.PixelWidth * 4;
        var bgra = new byte[stride * formatted.PixelHeight];
        formatted.CopyPixels(bgra, stride, 0);
        return PixelBufferRgba.FromBgra32(formatted.PixelWidth, formatted.PixelHeight, bgra, stride);
    }
}
