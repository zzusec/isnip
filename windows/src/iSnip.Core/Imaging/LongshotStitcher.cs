namespace iSnip.Core.Imaging;

public sealed record LongshotMatch(
    int Offset,
    int StartRow,
    int EndRow,
    bool Confident,
    int OverlapRefreshRows = 0);

/// <summary>
/// 32-bin perceptual horizontal row signatures (1/8-unit RGB + horizontal edge contrast),
/// resilient to DPI subpixel noise, right-edge scrollbars, and fixed headers/footers.
/// </summary>
internal sealed class RowSignatures
{
    public int Width { get; }
    public int Height { get; }
    public int BinCount { get; }
    public ushort[] Data { get; }
    public byte[] StructuredBinCount { get; }

    public RowSignatures(byte[] rgba, int width, int height)
    {
        Width = width;
        Height = height;
        var margin = LongshotStitcher.DefaultHorizontalMargin(width);
        var x0 = Math.Clamp(margin, 0, Math.Max(0, width - 1));
        var x1 = Math.Clamp(width - margin, x0 + 1, width);
        var innerW = x1 - x0;
        var bins = Math.Clamp(innerW / 4, 4, 32);
        BinCount = bins;

        var data = new ushort[height * bins * 4];
        var structCounts = new byte[height];
        var stride = width * 4;

        var binRanges = new (int Bx0, int Bx1, int Step)[bins];
        for (var b = 0; b < bins; b++)
        {
            var bx0 = x0 + (b * innerW) / bins;
            var bx1 = Math.Max(bx0 + 1, x0 + ((b + 1) * innerW) / bins);
            var step = Math.Max(1, (bx1 - bx0) / 32);
            binRanges[b] = (bx0, bx1, step);
        }

        for (var y = 0; y < height; y++)
        {
            var rowBase = y * stride;
            var outBase = y * bins * 4;

            for (var b = 0; b < bins; b++)
            {
                var (bx0, bx1, step) = binRanges[b];
                int rSum = 0, gSum = 0, bSum = 0, edgeSum = 0, samples = 0;
                int prevR = 0, prevG = 0, prevB = 0;
                for (var x = bx0; x < bx1; x += step)
                {
                    var o = rowBase + x * 4;
                    int cr = rgba[o], cg = rgba[o + 1], cb = rgba[o + 2];
                    rSum += cr; gSum += cg; bSum += cb;
                    if (samples > 0)
                        edgeSum += Math.Abs(cr - prevR) + Math.Abs(cg - prevG) + Math.Abs(cb - prevB);
                    prevR = cr; prevG = cg; prevB = cb;
                    samples++;
                }

                var dst = outBase + b * 4;
                if (samples > 0)
                {
                    data[dst] = (ushort)((rSum * 8) / samples);
                    data[dst + 1] = (ushort)((gSum * 8) / samples);
                    data[dst + 2] = (ushort)((bSum * 8) / samples);
                    var edgeDenom = Math.Max(1, samples - 1) * 3;
                    data[dst + 3] = (ushort)Math.Min(2040, (edgeSum * 8) / edgeDenom);
                }
            }

            var r0 = outBase;
            var r1 = outBase + (bins - 1) * 4;
            var bgR = (data[r0] + data[r1]) / 2;
            var bgG = (data[r0 + 1] + data[r1 + 1]) / 2;
            var bgB = (data[r0 + 2] + data[r1 + 2]) / 2;
            byte sc = 0;
            for (var b = 0; b < bins; b++)
            {
                var idx = outBase + b * 4;
                var dev = Math.Abs(data[idx] - bgR) + Math.Abs(data[idx + 1] - bgG) + Math.Abs(data[idx + 2] - bgB);
                if (dev > 64 || data[idx + 3] > 24) sc++;
            }
            structCounts[y] = sc;
        }

        Data = data;
        StructuredBinCount = structCounts;
    }

    public bool RowsMatch(int rowA, RowSignatures other, int rowB)
    {
        var baseA = rowA * BinCount * 4;
        var baseB = rowB * other.BinCount * 4;
        var outliers = 0;
        var maxOutliers = BinCount >= 16 ? Math.Max(1, BinCount / 12) : 0;
        var diffSum = 0;

        for (var b = 0; b < BinCount; b++)
        {
            var ia = baseA + b * 4;
            var ib = baseB + b * 4;
            var dr = Math.Abs(Data[ia] - other.Data[ib]);
            var dg = Math.Abs(Data[ia + 1] - other.Data[ib + 1]);
            var db = Math.Abs(Data[ia + 2] - other.Data[ib + 2]);
            var de = Math.Abs(Data[ia + 3] - other.Data[ib + 3]);
            var rgbDiff = dr + dg + db;
            if (rgbDiff > 216 || de > 96)
            {
                outliers++;
                if (outliers > maxOutliers) return false;
            }
            else
            {
                diffSum += rgbDiff;
            }
        }

        var matchedBins = Math.Max(1, BinCount - outliers);
        var avgPerChannel = (double)diffSum / (matchedBins * 24.0);
        return avgPerChannel <= 3.5;
    }
}

public sealed class LongshotStitcher
{
    public const int MaxTotalHeight = 32_000;

    private readonly object _sync = new();
    private readonly List<byte[]> _segments = [];
    private readonly List<int> _segmentHeights = [];
    private readonly int _maxTotalHeight;
    private int _width;
    private int _totalHeight;
    private PixelBufferRgba? _lastFrame;
    private int _consecutiveStaticFrames;
    private bool _reachedHeightLimit;

    public LongshotStitcher(int maxTotalHeight = MaxTotalHeight)
    {
        _maxTotalHeight = Math.Clamp(maxTotalHeight, 64, MaxTotalHeight);
    }

    public int MaxHeightLimit => _maxTotalHeight;
    public int Width { get { lock (_sync) return _width; } }
    public int TotalHeight { get { lock (_sync) return _totalHeight; } }
    public int SegmentCount { get { lock (_sync) return _segments.Count; } }
    public bool ReachedBottom { get { lock (_sync) return _consecutiveStaticFrames >= 3; } }
    public bool ReachedHeightLimit { get { lock (_sync) return _reachedHeightLimit; } }

    public static int DefaultHorizontalMargin(int width)
        => Math.Clamp(width / 20, 8, 48);

    public void Reset()
    {
        lock (_sync)
        {
            _segments.Clear();
            _segmentHeights.Clear();
            _width = 0;
            _totalHeight = 0;
            _lastFrame = null;
            _consecutiveStaticFrames = 0;
            _reachedHeightLimit = false;
        }
    }

    public bool UndoLastSegment()
    {
        lock (_sync)
        {
            if (_segments.Count <= 1) return false;
            _totalHeight -= _segmentHeights[^1];
            _segments.RemoveAt(_segments.Count - 1);
            _segmentHeights.RemoveAt(_segmentHeights.Count - 1);
            _consecutiveStaticFrames = 0;
            _reachedHeightLimit = _totalHeight >= _maxTotalHeight;
            return true;
        }
    }

    /// <summary>
    /// Appends a new scrolled viewport frame and returns how many new pixel rows were stitched.
    /// Transitions <see cref="ReachedHeightLimit"/> to <c>true</c> as soon as <see cref="MaxHeightLimit"/> is reached.
    /// </summary>
    public int AppendFrame(PixelBufferRgba frame)
    {
        ArgumentNullException.ThrowIfNull(frame);

        lock (_sync)
        {
            if (_lastFrame == null)
            {
                _width = frame.Width;
                var initialRows = Math.Min(frame.Height, _maxTotalHeight);
                var rowStride = _width * 4;
                var initBytes = new byte[initialRows * rowStride];
                Buffer.BlockCopy(frame.Data, 0, initBytes, 0, initBytes.Length);
                _segments.Add(initBytes);
                _segmentHeights.Add(initialRows);
                _totalHeight = initialRows;
                _lastFrame = frame;
                _consecutiveStaticFrames = 0;
                _reachedHeightLimit = _totalHeight >= _maxTotalHeight;
                return initialRows;
            }

            if (frame.Width != _width)
                return 0;

            if (_totalHeight >= _maxTotalHeight)
            {
                _reachedHeightLimit = true;
                return 0;
            }

            var prev = _lastFrame;
            var match = MatchFrames(prev, frame);
            if (!match.Confident || match.Offset <= 0)
            {
                if (match.Offset == 0 && match.Confident)
                    _consecutiveStaticFrames++;
                return 0;
            }

            _consecutiveStaticFrames = 0;
            var desiredRows = match.EndRow - match.StartRow;
            var remainingCap = _maxTotalHeight - _totalHeight;
            var rowsToAdd = Math.Min(desiredRows, remainingCap);
            if (rowsToAdd <= 0)
            {
                _reachedHeightLimit = _totalHeight >= _maxTotalHeight;
                return 0;
            }

            var rowBytes = _width * 4;
            var segData = new byte[rowsToAdd * rowBytes];
            Buffer.BlockCopy(frame.Data, match.StartRow * rowBytes, segData, 0, segData.Length);

            _segments.Add(segData);
            _segmentHeights.Add(rowsToAdd);
            _totalHeight += rowsToAdd;
            _lastFrame = frame;
            if (_totalHeight >= _maxTotalHeight || desiredRows >= remainingCap)
                _reachedHeightLimit = true;
            return rowsToAdd;
        }
    }

    /// <summary>
    /// Builds a lightweight downsampled thumbnail directly from stitched segments without allocating
    /// a full 3840x32000 (~469 MiB) intermediate buffer on every scroll step.
    /// </summary>
    public PixelBufferRgba? BuildPreview(int maxWidth = 148, int maxHeight = 360)
    {
        lock (_sync)
        {
            if (_segments.Count == 0 || _width <= 0 || _totalHeight <= 0)
                return null;

            var capW = Math.Max(16, maxWidth);
            var capH = Math.Max(16, maxHeight);
            var scale = Math.Min(1.0, Math.Min((double)capW / _width, (double)capH / _totalHeight));
            var outW = Math.Max(1, (int)Math.Round(_width * scale));
            var outH = Math.Max(1, (int)Math.Round(_totalHeight * scale));
            var preview = new byte[outW * outH * 4];

            var segIndex = 0;
            var segTopY = 0;
            var srcRowStride = _width * 4;

            for (var py = 0; py < outH; py++)
            {
                var srcY = Math.Min(_totalHeight - 1, (int)((py + 0.5) * _totalHeight / outH));
                while (segIndex + 1 < _segments.Count && srcY >= segTopY + _segmentHeights[segIndex])
                {
                    segTopY += _segmentHeights[segIndex];
                    segIndex++;
                }

                var localRow = Math.Clamp(srcY - segTopY, 0, _segmentHeights[segIndex] - 1);
                var segBytes = _segments[segIndex];
                var srcRowBase = localRow * srcRowStride;
                var dstRowBase = py * outW * 4;

                for (var px = 0; px < outW; px++)
                {
                    var srcX = Math.Min(_width - 1, (int)((px + 0.5) * _width / outW));
                    var si = srcRowBase + srcX * 4;
                    var di = dstRowBase + px * 4;
                    preview[di] = segBytes[si];
                    preview[di + 1] = segBytes[si + 1];
                    preview[di + 2] = segBytes[si + 2];
                    preview[di + 3] = segBytes[si + 3];
                }
            }

            return new PixelBufferRgba(outW, outH, preview);
        }
    }

    public PixelBufferRgba? BuildResult()
    {
        lock (_sync)
        {
            if (_segments.Count == 0 || _width <= 0 || _totalHeight <= 0) return null;
            var rowBytes = _width * 4;
            var combined = new byte[_totalHeight * rowBytes];
            var dstOffset = 0;
            foreach (var seg in _segments)
            {
                Buffer.BlockCopy(seg, 0, combined, dstOffset, seg.Length);
                dstOffset += seg.Length;
            }
            return new PixelBufferRgba(_width, _totalHeight, combined);
        }
    }

    public static LongshotMatch MatchFrames(PixelBufferRgba prev, PixelBufferRgba next)
    {
        if (prev.Width != next.Width || prev.Height != next.Height || prev.Height < 24)
            return new LongshotMatch(0, 0, 0, false);

        var h = prev.Height;
        var sigA = new RowSignatures(prev.Data, prev.Width, h);
        var sigB = new RowSignatures(next.Data, next.Width, h);

        // 0. Check if virtually the entire frame is static (hit bottom / no scroll occurred)
        var staticMatches = 0;
        var checkStep = Math.Max(1, h / 60);
        var checkedRows = 0;
        for (var y = 0; y < h; y += checkStep)
        {
            checkedRows++;
            if (sigA.RowsMatch(y, sigB, y)) staticMatches++;
        }
        if (checkedRows > 0 && (double)staticMatches / checkedRows >= 0.94)
            return new LongshotMatch(0, 0, 0, true);

        // 1. Detect fixed header / footer rows (identical at exact same Y)
        var fixedTop = 0;
        while (fixedTop < h / 3 && sigA.RowsMatch(fixedTop, sigB, fixedTop))
            fixedTop++;

        var fixedBottom = 0;
        while (fixedBottom < h / 3 && sigA.RowsMatch(h - 1 - fixedBottom, sigB, h - 1 - fixedBottom))
            fixedBottom++;

        var activeTop = fixedTop;
        var activeBottom = h - fixedBottom;
        var activeH = activeBottom - activeTop;
        if (activeH < 16)
            return new LongshotMatch(0, 0, 0, true);

        // 2. Search downward scroll offset d in [4, activeH - 12]
        // Row (activeTop + d + k) in prev aligns with row (activeTop + k) in next
        var bestOffset = 0;
        var bestScore = 0.0;
        var maxOffset = activeH - 12;

        for (var d = 4; d <= maxOffset; d++)
        {
            var overlap = activeH - d;
            var sampleStep = Math.Max(1, overlap / 48);
            var matched = 0;
            var structuredMatched = 0;
            var totalSampled = 0;

            for (var k = 0; k < overlap; k += sampleStep)
            {
                var rA = activeTop + d + k;
                var rB = activeTop + k;
                totalSampled++;
                if (sigA.RowsMatch(rA, sigB, rB))
                {
                    matched++;
                    if (sigA.StructuredBinCount[rA] >= 2) structuredMatched++;
                }
            }

            if (totalSampled == 0) continue;
            var ratio = (double)matched / totalSampled;
            if (ratio >= 0.86 && (structuredMatched >= 2 || ratio >= 0.96))
            {
                var score = ratio * 1000.0 + structuredMatched * 15.0 + Math.Min(overlap, 200) * 0.2;
                if (score > bestScore)
                {
                    bestScore = score;
                    bestOffset = d;
                }
            }
        }

        if (bestOffset <= 0)
            return new LongshotMatch(0, 0, 0, false);

        var startRow = Math.Clamp(activeBottom - bestOffset, activeTop, activeBottom);
        var endRow = activeBottom;
        return new LongshotMatch(bestOffset, startRow, endRow, true);
    }
}
