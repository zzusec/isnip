using System.Diagnostics;
using iSnip.Core.Models;

namespace iSnip.Core.Imaging;

public sealed record PngCompressionResult(
    byte[] Data,
    int OriginalBytes,
    int CompressedBytes,
    bool UsedPngquant,
    bool UsedOxipng)
{
    public double SavedPercent => OriginalBytes > 0
        ? Math.Max(0, (1.0 - (double)CompressedBytes / OriginalBytes) * 100.0)
        : 0;
}

/// <summary>
/// Dual-engine smart PNG compressor mirroring macOS iSnip:
/// Stage 1: pngquant --speed 1 --quality [preset]
/// Stage 2: oxipng -o max --strip safe
/// </summary>
public static class PngSmartCompressor
{
    private static readonly byte[] PngMagic = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];

    public static string FormatByteCount(long bytes)
    {
        if (bytes >= 1_000_000) return $"{bytes / 1_048_576.0:F1} MB";
        if (bytes >= 1024) return $"{Math.Max(1, (long)Math.Round(bytes / 1024.0))} KB";
        return $"{bytes} B";
    }

    public static bool IsValidPng(byte[] data)
    {
        if (data.Length <= PngMagic.Length) return false;
        for (var i = 0; i < PngMagic.Length; i++)
            if (data[i] != PngMagic[i]) return false;
        return true;
    }

    public static string? ResolveHelperBinary(string baseName)
    {
        if (string.IsNullOrWhiteSpace(baseName) || baseName.Contains('/') || baseName.Contains('\\') || baseName.Contains(".."))
            return null;

        var fileName = OperatingSystem.IsWindows() ? $"{baseName}.exe" : baseName;
        var candidates = new List<string>
        {
            Path.Combine(AppContext.BaseDirectory, "Helpers", fileName),
            Path.Combine(AppContext.BaseDirectory, fileName)
        };

        var envDir = Environment.GetEnvironmentVariable("ISNIP_HELPERS_DIR");
        if (!string.IsNullOrWhiteSpace(envDir))
            candidates.Add(Path.Combine(envDir, fileName));

        // Walk up to find Vendor/Helpers during development/testing
        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        for (var i = 0; i < 6 && dir != null; i++)
        {
            candidates.Add(Path.Combine(dir.FullName, "Vendor", "Helpers", fileName));
            dir = dir.Parent;
        }

        foreach (var path in candidates)
        {
            if (File.Exists(path)) return path;
        }
        return null;
    }

    public static bool HasBundledTools =>
        ResolveHelperBinary("pngquant") != null || ResolveHelperBinary("oxipng") != null;

    public static PngCompressionResult Compress(
        byte[] rawPng,
        PngCompressionQualityPreset preset = PngCompressionQualityPreset.VisuallyLossless,
        bool runOxipng = true,
        bool oxipngMax = true)
    {
        if (!IsValidPng(rawPng))
            return new PngCompressionResult(rawPng, rawPng.Length, rawPng.Length, false, false);

        var workDir = Path.Combine(Path.GetTempPath(), $"isnip-png-{Guid.NewGuid():N}");
        Directory.CreateDirectory(workDir);
        try
        {
            var inputPath = Path.Combine(workDir, "input.png");
            var quantPath = Path.Combine(workDir, "quant.png");
            var oxiPath = Path.Combine(workDir, "oxi.png");
            File.WriteAllBytes(inputPath, rawPng);

            var bestData = rawPng;
            var bestPath = inputPath;
            var didPngquant = false;
            var didOxipng = false;

            var pngquant = ResolveHelperBinary("pngquant");
            if (pngquant != null)
            {
                var args = new List<string> { "--speed", "1" };
                var q = preset.QualityArgument();
                if (!string.IsNullOrEmpty(q))
                {
                    args.Add("--quality");
                    args.Add(q);
                }
                args.AddRange(["--force", "--output", quantPath, "--", inputPath]);
                if (RunTool(pngquant, args) == 0 && File.Exists(quantPath))
                {
                    var qData = File.ReadAllBytes(quantPath);
                    if (IsValidPng(qData) && qData.Length < bestData.Length)
                    {
                        bestData = qData;
                        bestPath = quantPath;
                        didPngquant = true;
                    }
                }
            }

            if (runOxipng)
            {
                var oxipng = ResolveHelperBinary("oxipng");
                if (oxipng != null)
                {
                    var args = new List<string>
                    {
                        "-o", oxipngMax ? "max" : "4",
                        "--strip", "safe",
                        "--out", oxiPath,
                        bestPath
                    };
                    if (RunTool(oxipng, args) == 0 && File.Exists(oxiPath))
                    {
                        var oData = File.ReadAllBytes(oxiPath);
                        if (IsValidPng(oData) && oData.Length <= bestData.Length)
                        {
                            bestData = oData;
                            didOxipng = true;
                        }
                    }
                }
            }

            return new PngCompressionResult(bestData, rawPng.Length, bestData.Length, didPngquant, didOxipng);
        }
        finally
        {
            try { Directory.Delete(workDir, recursive: true); } catch { }
        }
    }

    private static int RunTool(string executable, IEnumerable<string> arguments)
    {
        try
        {
            var psi = new ProcessStartInfo
            {
                FileName = executable,
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true
            };
            foreach (var a in arguments) psi.ArgumentList.Add(a);

            using var proc = Process.Start(psi);
            if (proc == null) return -1;
            if (!proc.WaitForExit(30_000))
            {
                try { proc.Kill(entireProcessTree: true); } catch { }
                return -1;
            }
            return proc.ExitCode;
        }
        catch
        {
            return -1;
        }
    }
}
