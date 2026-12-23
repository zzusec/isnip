using System.Runtime.InteropServices.WindowsRuntime;
using iSnip.Core.Imaging;
using iSnip.Core.Models;
using iSnip.Core.Ocr;
using Windows.Globalization;
using Windows.Graphics.Imaging;
using Windows.Media.Ocr;
using ZXing;
using ZXing.Common;

namespace iSnip.App.Services;

public sealed record OcrRecognitionOutput(
    string Text,
    string? QrCodeText,
    string LanguageUsed);

public static class WindowsOcrService
{
    public static int GetMaxSupportedImageDimension()
        => Math.Max(64, (int)Math.Min(int.MaxValue, OcrEngine.MaxImageDimension));

    public static IReadOnlyList<string> GetAvailableLanguageTags()
        => OcrEngine.AvailableRecognizerLanguages.Select(l => l.LanguageTag).ToList();

    public static async Task<OcrRecognitionOutput> RecognizeAsync(
        PixelBufferRgba image,
        OcrLanguageOption langOption = OcrLanguageOption.Auto,
        bool mergeParagraphLines = true)
    {
        ArgumentNullException.ThrowIfNull(image);

        var qr = TryDecodeQrCode(image);

        var engine = ResolveEngine(langOption);
        if (engine == null)
        {
            return new OcrRecognitionOutput(qr ?? "", qr, "unavailable");
        }

        var maxDim = GetMaxSupportedImageDimension();
        var plan = OcrImageTilePlanner.PlanTiles(image, maxDim);
        var tileResults = new List<(OcrTileSpec Tile, IReadOnlyList<OcrLineBox> Lines)>(plan.Tiles.Count);

        foreach (var tile in plan.Tiles)
        {
            var bgra = tile.Pixels.ToBgra32();
            using var softwareBitmap = new SoftwareBitmap(
                BitmapPixelFormat.Bgra8,
                tile.Pixels.Width,
                tile.Pixels.Height,
                BitmapAlphaMode.Premultiplied);
            softwareBitmap.CopyFromBuffer(bgra.AsBuffer());

            var result = await engine.RecognizeAsync(softwareBitmap);
            var lineBoxes = new List<OcrLineBox>(result.Lines.Count);
            foreach (var line in result.Lines)
            {
                if (line.Words.Count == 0) continue;
                var left = line.Words.Min(w => w.BoundingRect.X);
                var top = line.Words.Min(w => w.BoundingRect.Y);
                var right = line.Words.Max(w => w.BoundingRect.X + w.BoundingRect.Width);
                var bottom = line.Words.Max(w => w.BoundingRect.Y + w.BoundingRect.Height);

                // Windows.Media.Ocr inserts spaces between CJK words; clean spurious spaces between CJK glyphs
                var rawLine = CleanCjkSpaces(line.Text);
                lineBoxes.Add(new OcrLineBox(rawLine, left, top, right - left, bottom - top));
            }

            tileResults.Add((tile, lineBoxes));
        }

        var mergedLines = OcrImageTilePlanner.MergeTileRecognitions(tileResults);
        var formatted = OcrTextFormatter.FormatLines(mergedLines, mergeParagraphLines);
        if (string.IsNullOrWhiteSpace(formatted) && !string.IsNullOrWhiteSpace(qr))
            formatted = qr;

        return new OcrRecognitionOutput(formatted, qr, engine.RecognizerLanguage.LanguageTag);
    }

    private static OcrEngine? ResolveEngine(OcrLanguageOption option)
    {
        string? desiredPrefix = option switch
        {
            OcrLanguageOption.ZhHans => "zh-Hans",
            OcrLanguageOption.ZhHant => "zh-Hant",
            OcrLanguageOption.English => "en",
            OcrLanguageOption.Japanese => "ja",
            OcrLanguageOption.Korean => "ko",
            _ => null
        };

        var available = OcrEngine.AvailableRecognizerLanguages;
        if (desiredPrefix != null)
        {
            var matched = available.FirstOrDefault(l => l.LanguageTag.StartsWith(desiredPrefix, StringComparison.OrdinalIgnoreCase));
            if (matched != null)
            {
                var eng = OcrEngine.TryCreateFromLanguage(matched);
                if (eng != null) return eng;
            }
            try
            {
                var direct = OcrEngine.TryCreateFromLanguage(new Language(desiredPrefix));
                if (direct != null) return direct;
            }
            catch { }
        }

        return OcrEngine.TryCreateFromUserProfileLanguages()
            ?? (available.Count > 0 ? OcrEngine.TryCreateFromLanguage(available[0]) : null);
    }

    private static string CleanCjkSpaces(string input)
    {
        if (string.IsNullOrEmpty(input)) return input;
        var sb = new System.Text.StringBuilder(input.Length);
        for (var i = 0; i < input.Length; i++)
        {
            var c = input[i];
            if (c == ' ' && i > 0 && i + 1 < input.Length && IsCjk(input[i - 1]) && IsCjk(input[i + 1]))
                continue;
            sb.Append(c);
        }
        return sb.ToString();
    }

    private static bool IsCjk(char c)
        => (c >= 0x4E00 && c <= 0x9FFF) || (c >= 0x3000 && c <= 0x303F) || (c >= 0xFF00 && c <= 0xFFEF);

    public static string? TryDecodeQrCode(PixelBufferRgba image)
    {
        foreach (var candidate in OcrImageTilePlanner.PrepareQrScanBuffers(image))
        {
            try
            {
                var source = new RGBLuminanceSource(candidate.Data, candidate.Width, candidate.Height, RGBLuminanceSource.BitmapFormat.RGBA32);
                var binarizer = new HybridBinarizer(source);
                var bitmap = new BinaryBitmap(binarizer);
                var reader = new MultiFormatReader();
                var hints = new Dictionary<DecodeHintType, object>
                {
                    [DecodeHintType.TRY_HARDER] = true,
                    [DecodeHintType.POSSIBLE_FORMATS] = new List<BarcodeFormat>
                    {
                        BarcodeFormat.QR_CODE,
                        BarcodeFormat.DATA_MATRIX,
                        BarcodeFormat.AZTEC,
                        BarcodeFormat.CODE_128
                    }
                };
                var res = reader.decode(bitmap, hints);
                if (!string.IsNullOrWhiteSpace(res?.Text))
                    return res.Text;
            }
            catch
            {
                // Continue trying next candidate crop/scale
            }
        }
        return null;
    }
}
