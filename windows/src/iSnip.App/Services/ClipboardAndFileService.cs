using System.Collections.Specialized;
using System.IO;
using System.Windows;
using System.Windows.Media.Imaging;
using iSnip.Core.Imaging;
using iSnip.Core.L10n;
using iSnip.Core.Models;
using Microsoft.Win32;
using WpfClipboard = System.Windows.Clipboard;
using WpfDataObject = System.Windows.DataObject;

namespace iSnip.App.Services;

public static class ClipboardAndFileService
{
    public static byte[] EncodePng(PixelBufferRgba buf)
    {
        var bmp = ScreenCaptureService.ToBitmapSource(buf);
        var enc = new PngBitmapEncoder();
        enc.Frames.Add(BitmapFrame.Create(bmp));
        using var ms = new MemoryStream();
        enc.Save(ms);
        return ms.ToArray();
    }

    public static byte[] EncodeJpeg(PixelBufferRgba buf, int quality = 92)
    {
        var bmp = ScreenCaptureService.ToBitmapSource(buf);
        var enc = new JpegBitmapEncoder { QualityLevel = Math.Clamp(quality, 40, 100) };
        enc.Frames.Add(BitmapFrame.Create(bmp));
        using var ms = new MemoryStream();
        enc.Save(ms);
        return ms.ToArray();
    }

    public static string GenerateUniqueFilePath(string directory, string prefix, string extension)
    {
        Directory.CreateDirectory(directory);
        var stamp = DateTime.Now.ToString("yyyy-MM-dd_HH-mm-ss");
        var baseName = $"{prefix}_{stamp}";
        var candidate = Path.Combine(directory, $"{baseName}.{extension}");
        var idx = 1;
        while (File.Exists(candidate))
        {
            candidate = Path.Combine(directory, $"{baseName}_{idx}.{extension}");
            idx++;
        }
        return candidate;
    }

    /// <summary>
    /// 0ms instant clipboard output + background dual-engine PNG compression update.
    /// </summary>
    public static void CopyImageWithSmartCompression(
        PixelBufferRgba buf,
        AppConfig config,
        Action<string>? onToast = null)
    {
        var bmp = ScreenCaptureService.ToBitmapSource(buf);
        var rawPng = EncodePng(buf);
        SetClipboardBitmapAndPng(bmp, rawPng);

        if (!config.EnableSmartPngCompression || !PngSmartCompressor.HasBundledTools)
        {
            onToast?.Invoke(Strings.Tr(
                $"已复制到剪贴板 ({PngSmartCompressor.FormatByteCount(rawPng.Length)})",
                $"Copied to clipboard ({PngSmartCompressor.FormatByteCount(rawPng.Length)})"));
            return;
        }

        _ = Task.Run(() =>
        {
            var res = PngSmartCompressor.Compress(rawPng, config.PngCompressionPreset, runOxipng: true, oxipngMax: true);
            System.Windows.Application.Current?.Dispatcher.BeginInvoke(() =>
            {
                if (res.CompressedBytes < res.OriginalBytes)
                {
                    SetClipboardBitmapAndPng(bmp, res.Data);
                    onToast?.Invoke(Strings.Tr(
                        $"已复制 · 压缩 {PngSmartCompressor.FormatByteCount(res.OriginalBytes)} → {PngSmartCompressor.FormatByteCount(res.CompressedBytes)} (-{res.SavedPercent:F0}%)",
                        $"Copied · {PngSmartCompressor.FormatByteCount(res.OriginalBytes)} → {PngSmartCompressor.FormatByteCount(res.CompressedBytes)} (-{res.SavedPercent:F0}%)"));
                }
                else
                {
                    onToast?.Invoke(Strings.Tr(
                        $"已复制到剪贴板 ({PngSmartCompressor.FormatByteCount(res.CompressedBytes)})",
                        $"Copied ({PngSmartCompressor.FormatByteCount(res.CompressedBytes)})"));
                }
            });
        });
    }

    private static void SetClipboardBitmapAndPng(BitmapSource bmp, byte[] pngBytes)
    {
        try
        {
            var data = new WpfDataObject();
            data.SetImage(bmp);
            data.SetData("PNG", new MemoryStream(pngBytes), false);
            WpfClipboard.SetDataObject(data, true);
        }
        catch
        {
            try { WpfClipboard.SetImage(bmp); } catch { }
        }
    }

    /// <summary>
    /// Silent direct save to default directory (no popup interruption) with 0ms write + atomic background compression.
    /// </summary>
    public static string SaveImageSilently(
        PixelBufferRgba buf,
        AppConfig config,
        string prefix = "iSnip",
        Action<string>? onToast = null)
    {
        var dir = config.ResolveSaveDirectory();
        var ext = config.DefaultExportFormat == ExportImageFormat.Jpeg ? "jpg" : "png";
        var path = GenerateUniqueFilePath(dir, prefix, ext);
        WriteAndOptimizeAsync(buf, path, config, onToast);
        return path;
    }

    public static string? SaveImageAsDialog(
        PixelBufferRgba buf,
        AppConfig config,
        string prefix = "iSnip",
        Action<string>? onToast = null)
    {
        var dlg = new Microsoft.Win32.SaveFileDialog
        {
            InitialDirectory = config.ResolveSaveDirectory(),
            FileName = $"{prefix}_{DateTime.Now:yyyy-MM-dd_HH-mm-ss}.png",
            Filter = "PNG Image (*.png)|*.png|JPEG Image (*.jpg)|*.jpg"
        };
        if (dlg.ShowDialog() != true) return null;
        WriteAndOptimizeAsync(buf, dlg.FileName, config, onToast);
        return dlg.FileName;
    }

    private static void WriteAndOptimizeAsync(
        PixelBufferRgba buf,
        string targetPath,
        AppConfig config,
        Action<string>? onToast)
    {
        var isJpeg = targetPath.EndsWith(".jpg", StringComparison.OrdinalIgnoreCase)
            || targetPath.EndsWith(".jpeg", StringComparison.OrdinalIgnoreCase);

        if (isJpeg)
        {
            var jpg = EncodeJpeg(buf, config.JpegQuality);
            File.WriteAllBytes(targetPath, jpg);
            onToast?.Invoke(Strings.Tr(
                $"已保存 {Path.GetFileName(targetPath)} ({PngSmartCompressor.FormatByteCount(jpg.Length)})",
                $"Saved {Path.GetFileName(targetPath)} ({PngSmartCompressor.FormatByteCount(jpg.Length)})"));
            return;
        }

        var rawPng = EncodePng(buf);
        File.WriteAllBytes(targetPath, rawPng);

        if (!config.EnableSmartPngCompression || !PngSmartCompressor.HasBundledTools)
        {
            onToast?.Invoke(Strings.Tr(
                $"已保存 {Path.GetFileName(targetPath)} ({PngSmartCompressor.FormatByteCount(rawPng.Length)})",
                $"Saved {Path.GetFileName(targetPath)} ({PngSmartCompressor.FormatByteCount(rawPng.Length)})"));
            return;
        }

        _ = Task.Run(() =>
        {
            var res = PngSmartCompressor.Compress(rawPng, config.PngCompressionPreset, runOxipng: true, oxipngMax: true);
            if (res.CompressedBytes < res.OriginalBytes && File.Exists(targetPath))
            {
                var tmp = targetPath + ".opt.tmp";
                File.WriteAllBytes(tmp, res.Data);
                File.Move(tmp, targetPath, overwrite: true);
            }
            System.Windows.Application.Current?.Dispatcher.BeginInvoke(() =>
            {
                if (res.CompressedBytes < res.OriginalBytes)
                {
                    onToast?.Invoke(Strings.Tr(
                        $"已保存 {Path.GetFileName(targetPath)} · {PngSmartCompressor.FormatByteCount(res.OriginalBytes)} → {PngSmartCompressor.FormatByteCount(res.CompressedBytes)} (-{res.SavedPercent:F0}%)",
                        $"Saved {Path.GetFileName(targetPath)} · {PngSmartCompressor.FormatByteCount(res.OriginalBytes)} → {PngSmartCompressor.FormatByteCount(res.CompressedBytes)} (-{res.SavedPercent:F0}%)"));
                }
                else
                {
                    onToast?.Invoke(Strings.Tr(
                        $"已保存 {Path.GetFileName(targetPath)} ({PngSmartCompressor.FormatByteCount(res.CompressedBytes)})",
                        $"Saved {Path.GetFileName(targetPath)} ({PngSmartCompressor.FormatByteCount(res.CompressedBytes)})"));
                }
            });
        });
    }

    public static void CopyFileDropToClipboard(string filePath)
    {
        if (!File.Exists(filePath)) return;
        try
        {
            var list = new StringCollection { filePath };
            WpfClipboard.SetFileDropList(list);
        }
        catch { }
    }

    public static PixelBufferRgba? TryReadClipboardImage()
    {
        try
        {
            if (WpfClipboard.ContainsImage())
            {
                var src = WpfClipboard.GetImage();
                if (src != null) return ScreenCaptureService.FromBitmapSource(src);
            }
        }
        catch { }
        return null;
    }
}
