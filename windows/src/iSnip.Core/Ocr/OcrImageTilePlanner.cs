using iSnip.Core.Imaging;
using iSnip.Core.Models;

namespace iSnip.Core.Ocr;

public sealed record OcrTileSpec(
    PixelBufferRgba Pixels,
    int TileOffsetY,
    double ScaleFactor);

public sealed record OcrPreparedPlan(
    IReadOnlyList<OcrTileSpec> Tiles,
    double ScaleFactor,
    bool WasScaledHorizontally,
    bool WasTiledVertically);

/// <summary>
/// Adapts arbitrary high-DPI / ultra-tall longshot images to runtime <c>OcrEngine.MaxImageDimension</c>
/// by proportionally scaling width (when wider than maxDimension) and slicing height into overlapping
/// horizontal bands (when taller than maxDimension), then merging &amp; deduplicating seam lines in
/// original source pixel coordinates.
/// </summary>
public static class OcrImageTilePlanner
{
    public static OcrPreparedPlan PlanTiles(PixelBufferRgba source, int runtimeMaxDimension)
    {
        ArgumentNullException.ThrowIfNull(source);
        var maxDim = Math.Max(64, runtimeMaxDimension);

        var scaleFactor = 1.0;
        var working = source;
        var scaledHorizontally = false;

        if (source.Width > maxDim)
        {
            scaleFactor = (double)maxDim / source.Width;
            var scaledH = Math.Max(1, (int)Math.Round(source.Height * scaleFactor));
            working = source.ResizeBilinear(maxDim, scaledH);
            scaledHorizontally = true;
        }

        if (working.Height <= maxDim)
        {
            return new OcrPreparedPlan(
                [new OcrTileSpec(working, 0, scaleFactor)],
                scaleFactor,
                scaledHorizontally,
                WasTiledVertically: false);
        }

        var overlap = Math.Clamp(maxDim / 10, 24, Math.Min(220, maxDim / 3));
        var step = Math.Max(16, maxDim - overlap);
        var tiles = new List<OcrTileSpec>();

        for (var top = 0; top < working.Height;)
        {
            var tileH = Math.Min(maxDim, working.Height - top);
            if (working.Height - top > maxDim && working.Height - (top + step) < overlap)
            {
                // Ensure the final band is tall enough for clean line context
                tileH = Math.Min(maxDim, working.Height - top);
            }

            var cropped = working.Crop(new PixelRect(0, top, working.Width, tileH));
            if (cropped != null)
                tiles.Add(new OcrTileSpec(cropped, top, scaleFactor));

            if (top + tileH >= working.Height)
                break;

            top += step;
        }

        return new OcrPreparedPlan(tiles, scaleFactor, scaledHorizontally, WasTiledVertically: tiles.Count > 1);
    }

    public static List<OcrLineBox> MergeTileRecognitions(
        IReadOnlyList<(OcrTileSpec Tile, IReadOnlyList<OcrLineBox> Lines)> tileOutputs)
    {
        var merged = new List<OcrLineBox>();
        var invScale = tileOutputs.Count > 0 && tileOutputs[0].Tile.ScaleFactor > 0
            ? 1.0 / tileOutputs[0].Tile.ScaleFactor
            : 1.0;

        for (var tIdx = 0; tIdx < tileOutputs.Count; tIdx++)
        {
            var (tile, lines) = tileOutputs[tIdx];
            var prevTileBottomInWorking = tIdx > 0
                ? tileOutputs[tIdx - 1].Tile.TileOffsetY + tileOutputs[tIdx - 1].Tile.Pixels.Height
                : -1;

            foreach (var raw in lines)
            {
                if (string.IsNullOrWhiteSpace(raw.Text))
                    continue;

                var workTop = tile.TileOffsetY + raw.Top;
                var mapped = new OcrLineBox(
                    raw.Text,
                    raw.Left * invScale,
                    workTop * invScale,
                    raw.Width * invScale,
                    raw.Height * invScale);

                if (tIdx > 0 && workTop <= prevTileBottomInWorking + 4)
                {
                    var dupIdx = FindSeamDuplicateIndex(merged, mapped);
                    if (dupIdx >= 0)
                    {
                        // Prefer whichever recognition captured fuller text across the seam
                        if (mapped.Text.Length > merged[dupIdx].Text.Length)
                            merged[dupIdx] = mapped;
                        continue;
                    }
                }

                merged.Add(mapped);
            }
        }

        return merged;
    }

    public static IReadOnlyList<PixelBufferRgba> PrepareQrScanBuffers(PixelBufferRgba source, int maxDirectEdge = 2048)
    {
        ArgumentNullException.ThrowIfNull(source);
        var cap = Math.Max(256, maxDirectEdge);
        if (source.Width <= cap && source.Height <= cap)
            return [source];

        var candidates = new List<PixelBufferRgba>(3);
        var scale = Math.Min(1.0, (double)cap / Math.Max(source.Width, source.Height));
        if (scale < 1.0)
        {
            candidates.Add(source.ResizeBilinear(
                Math.Max(32, (int)Math.Round(source.Width * scale)),
                Math.Max(32, (int)Math.Round(source.Height * scale))));
        }

        // For tall stitched longshots, also scan top and bottom viewports at native sharpness
        var bandH = Math.Min(source.Height, Math.Min(cap, source.Width * 2));
        var topBand = source.Crop(new PixelRect(0, 0, source.Width, bandH));
        if (topBand != null)
        {
            candidates.Add(topBand.Width > cap
                ? topBand.ResizeBilinear(cap, Math.Max(32, (int)Math.Round(topBand.Height * ((double)cap / topBand.Width))))
                : topBand);
        }

        if (source.Height > bandH + 200)
        {
            var bottomBand = source.Crop(new PixelRect(0, source.Height - bandH, source.Width, bandH));
            if (bottomBand != null)
            {
                candidates.Add(bottomBand.Width > cap
                    ? bottomBand.ResizeBilinear(cap, Math.Max(32, (int)Math.Round(bottomBand.Height * ((double)cap / bottomBand.Width))))
                    : bottomBand);
            }
        }

        return candidates;
    }

    private static int FindSeamDuplicateIndex(List<OcrLineBox> existing, OcrLineBox candidate)
    {
        var candMidY = candidate.Top + candidate.Height * 0.5;
        var startIdx = Math.Max(0, existing.Count - 24);
        for (var i = existing.Count - 1; i >= startIdx; i--)
        {
            var prev = existing[i];
            var avgH = Math.Max(8.0, (prev.Height + candidate.Height) * 0.5);
            var prevMidY = prev.Top + prev.Height * 0.5;
            if (Math.Abs(candMidY - prevMidY) > avgH * 0.68)
                continue;

            var overlapLeft = Math.Max(prev.Left, candidate.Left);
            var overlapRight = Math.Min(prev.Left + prev.Width, candidate.Left + candidate.Width);
            var horizOverlap = overlapRight - overlapLeft;
            var minW = Math.Max(1.0, Math.Min(prev.Width, candidate.Width));

            if (horizOverlap >= minW * 0.45 || TextsSubstantiallyMatch(prev.Text, candidate.Text))
                return i;
        }
        return -1;
    }

    private static bool TextsSubstantiallyMatch(string a, string b)
    {
        var na = a.Trim();
        var nb = b.Trim();
        if (na.Length == 0 || nb.Length == 0) return false;
        if (string.Equals(na, nb, StringComparison.OrdinalIgnoreCase)) return true;
        return na.Contains(nb, StringComparison.OrdinalIgnoreCase)
               || nb.Contains(na, StringComparison.OrdinalIgnoreCase);
    }
}
