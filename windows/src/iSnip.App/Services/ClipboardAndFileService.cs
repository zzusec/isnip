using System.Collections.Specialized;
using System.IO;
using System.Windows;
using System.Windows.Media.Imaging;
using iSnip.App.Interop;
using iSnip.Core.Imaging;
using iSnip.Core.L10n;
using iSnip.Core.Models;
using Microsoft.Win32;
using WpfClipboard = System.Windows.Clipboard;
using WpfDataObject = System.Windows.DataObject;

namespace iSnip.App.Services;

public enum SaveOutcomeStatus
{
    Succeeded,
    Cancelled,
    Failed
}

public sealed record SaveAttemptResult(
    SaveOutcomeStatus Status,
    string? FilePath = null,
    string? ErrorMessage = null)
{
    public bool IsSuccess => Status == SaveOutcomeStatus.Succeeded;
}

public static class ClipboardAndFileService
{
    private static readonly ClipboardOwnershipTracker ClipboardTracker = new(NativeMethods.GetClipboardSequenceNumber);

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
    /// 0ms instant clipboard output + ownership-verified background dual-engine PNG compression update.
    /// Never overwrites clipboard if the user copied text, files, or another screenshot in the meantime.
    /// </summary>
    public static void CopyImageWithSmartCompression(
        PixelBufferRgba buf,
        AppConfig config,
        Action<string>? onToast = null)
    {
        var bmp = ScreenCaptureService.ToBitmapSource(buf);
        var rawPng = EncodePng(buf);
        var gen = ClipboardTracker.BeginCopySession();
        if (SetClipboardBitmapAndPng(bmp, rawPng, gen))
            ClipboardTracker.ConfirmInitialClipboardWrite(gen);

        if (!config.EnableSmartPngCompression || !PngSmartCompressor.HasBundledTools)
        {
            onToast?.Invoke(Strings.Tr(
                $"已复制到剪贴板 ({PngSmartCompressor.FormatByteCount(rawPng.Length)})",
                $"Copied to clipboard ({PngSmartCompressor.FormatByteCount(rawPng.Length)})"));
            return;
        }

        var preset = config.PngCompressionPreset;
        _ = Task.Run(() =>
        {
            if (!ClipboardTracker.CanUpgrade(gen))
                return;

            var res = PngSmartCompressor.Compress(rawPng, preset, runOxipng: true, oxipngMax: true);
            System.Windows.Application.Current?.Dispatcher.BeginInvoke(() =>
            {
                if (res.CompressedBytes < res.OriginalBytes && PngSmartCompressor.IsValidPng(res.Data))
                {
                    var upgraded = ClipboardTracker.TryUpgradeIfOwned(
                        gen,
                        TryReadClipboardMarkerGeneration,
                        g => SetClipboardBitmapAndPng(bmp, res.Data, g));
                    if (upgraded)
                    {
                        onToast?.Invoke(Strings.Tr(
                            $"已复制 · 压缩 {PngSmartCompressor.FormatByteCount(res.OriginalBytes)} → {PngSmartCompressor.FormatByteCount(res.CompressedBytes)} (-{res.SavedPercent:F0}%)",
                            $"Copied · {PngSmartCompressor.FormatByteCount(res.OriginalBytes)} → {PngSmartCompressor.FormatByteCount(res.CompressedBytes)} (-{res.SavedPercent:F0}%)"));
                    }
                }
                else if (ClipboardTracker.CanUpgrade(gen, TryReadClipboardMarkerGeneration()))
                {
                    onToast?.Invoke(Strings.Tr(
                        $"已复制到剪贴板 ({PngSmartCompressor.FormatByteCount(res.CompressedBytes)})",
                        $"Copied ({PngSmartCompressor.FormatByteCount(res.CompressedBytes)})"));
                }
            });
        });
    }

    public static void CopyTextToClipboard(string text)
    {
        ClipboardTracker.ClearOwnership();
        try
        {
            WpfClipboard.SetText(text);
        }
        catch { }
    }

    private static long? TryReadClipboardMarkerGeneration()
    {
        try
        {
            var dataObj = WpfClipboard.GetDataObject();
            if (dataObj != null && dataObj.GetDataPresent(ClipboardOwnershipTracker.GenerationDataFormat))
            {
                var raw = dataObj.GetData(ClipboardOwnershipTracker.GenerationDataFormat);
                if (raw is long l) return l;
                if (raw is string s && long.TryParse(s, out var parsed)) return parsed;
            }
        }
        catch { }
        return null;
    }

    private static bool SetClipboardBitmapAndPng(BitmapSource bmp, byte[] pngBytes, long generation)
    {
        try
        {
            var data = new WpfDataObject();
            data.SetImage(bmp);
            data.SetData("PNG", new MemoryStream(pngBytes), false);
            data.SetData(ClipboardOwnershipTracker.GenerationDataFormat, generation.ToString(), false);
            WpfClipboard.SetDataObject(data, true);
            return true;
        }
        catch
        {
            try
            {
                WpfClipboard.SetImage(bmp);
                return true;
            }
            catch
            {
                return false;
            }
        }
    }

    /// <summary>
    /// Silent direct save to default directory with atomic initial write + ownership-verified background compression.
    /// </summary>
    public static SaveAttemptResult TrySaveImageSilently(
        PixelBufferRgba buf,
        AppConfig config,
        string prefix = "iSnip",
        Action<string>? onToast = null)
    {
        try
        {
            var dir = config.ResolveSaveDirectory();
            var ext = config.DefaultExportFormat == ExportImageFormat.Jpeg ? "jpg" : "png";
            var path = GenerateUniqueFilePath(dir, prefix, ext);
            WriteAndOptimizeAsync(buf, path, config, onToast);
            return new SaveAttemptResult(SaveOutcomeStatus.Succeeded, path);
        }
        catch (Exception ex)
        {
            return new SaveAttemptResult(SaveOutcomeStatus.Failed, null, ex.Message);
        }
    }

    public static string? SaveImageSilently(
        PixelBufferRgba buf,
        AppConfig config,
        string prefix = "iSnip",
        Action<string>? onToast = null)
    {
        var res = TrySaveImageSilently(buf, config, prefix, onToast);
        return res.IsSuccess ? res.FilePath : null;
    }

    public static SaveAttemptResult TrySaveImageAsDialog(
        PixelBufferRgba buf,
        AppConfig config,
        string prefix = "iSnip",
        Action<string>? onToast = null,
        Window? owner = null)
    {
        var dlg = new SaveFileDialog
        {
            InitialDirectory = config.ResolveSaveDirectory(),
            FileName = $"{prefix}_{DateTime.Now:yyyy-MM-dd_HH-mm-ss}.png",
            Filter = "PNG Image (*.png)|*.png|JPEG Image (*.jpg)|*.jpg"
        };
        var confirmed = owner != null ? dlg.ShowDialog(owner) : dlg.ShowDialog();
        if (confirmed != true || string.IsNullOrWhiteSpace(dlg.FileName))
            return new SaveAttemptResult(SaveOutcomeStatus.Cancelled);

        try
        {
            WriteAndOptimizeAsync(buf, dlg.FileName, config, onToast);
            return new SaveAttemptResult(SaveOutcomeStatus.Succeeded, dlg.FileName);
        }
        catch (Exception ex)
        {
            return new SaveAttemptResult(SaveOutcomeStatus.Failed, dlg.FileName, ex.Message);
        }
    }

    public static string? SaveImageAsDialog(
        PixelBufferRgba buf,
        AppConfig config,
        string prefix = "iSnip",
        Action<string>? onToast = null)
    {
        var res = TrySaveImageAsDialog(buf, config, prefix, onToast);
        return res.IsSuccess ? res.FilePath : null;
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
            OutputFileOwnershipTracker.Shared.WriteInitialBytesAtomically(targetPath, jpg);
            onToast?.Invoke(Strings.Tr(
                $"已保存 {Path.GetFileName(targetPath)} ({PngSmartCompressor.FormatByteCount(jpg.Length)})",
                $"Saved {Path.GetFileName(targetPath)} ({PngSmartCompressor.FormatByteCount(jpg.Length)})"));
            return;
        }

        var rawPng = EncodePng(buf);
        var (gen, fingerprint) = OutputFileOwnershipTracker.Shared.WriteInitialBytesAtomically(targetPath, rawPng);

        if (!config.EnableSmartPngCompression || !PngSmartCompressor.HasBundledTools)
        {
            onToast?.Invoke(Strings.Tr(
                $"已保存 {Path.GetFileName(targetPath)} ({PngSmartCompressor.FormatByteCount(rawPng.Length)})",
                $"Saved {Path.GetFileName(targetPath)} ({PngSmartCompressor.FormatByteCount(rawPng.Length)})"));
            return;
        }

        var preset = config.PngCompressionPreset;
        _ = Task.Run(() =>
        {
            var res = PngSmartCompressor.Compress(rawPng, preset, runOxipng: true, oxipngMax: true);
            var committed = false;
            if (res.CompressedBytes < res.OriginalBytes)
            {
                committed = OutputFileOwnershipTracker.Shared.TryCommitCompressedIfOwned(
                    targetPath,
                    gen,
                    fingerprint,
                    res.Data,
                    PngSmartCompressor.IsValidPng);
            }

            System.Windows.Application.Current?.Dispatcher.BeginInvoke(() =>
            {
                if (committed)
                {
                    onToast?.Invoke(Strings.Tr(
                        $"已保存 {Path.GetFileName(targetPath)} · {PngSmartCompressor.FormatByteCount(res.OriginalBytes)} → {PngSmartCompressor.FormatByteCount(res.CompressedBytes)} (-{res.SavedPercent:F0}%)",
                        $"Saved {Path.GetFileName(targetPath)} · {PngSmartCompressor.FormatByteCount(res.OriginalBytes)} → {PngSmartCompressor.FormatByteCount(res.CompressedBytes)} (-{res.SavedPercent:F0}%)"));
                }
                else if (res.CompressedBytes >= res.OriginalBytes)
                {
                    onToast?.Invoke(Strings.Tr(
                        $"已保存 {Path.GetFileName(targetPath)} ({PngSmartCompressor.FormatByteCount(rawPng.Length)})",
                        $"Saved {Path.GetFileName(targetPath)} ({PngSmartCompressor.FormatByteCount(rawPng.Length)})"));
                }
            });
        });
    }

    public static void CopyFileDropToClipboard(string filePath)
    {
        if (!File.Exists(filePath)) return;
        ClipboardTracker.ClearOwnership();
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
