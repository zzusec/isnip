using iSnip.Core.Models;

namespace iSnip.Core.Imaging;

/// <summary>
/// Top-down straight RGBA pixel buffer (4 bytes per pixel: R, G, B, A).
/// </summary>
public sealed class PixelBufferRgba
{
    public const int MaxPixelCount = 150_000_000;

    public int Width { get; }
    public int Height { get; }
    public byte[] Data { get; }

    public PixelBufferRgba(int width, int height, byte[] data)
    {
        if (width <= 0 || height <= 0 || data.Length != width * height * 4)
            throw new ArgumentException("Invalid RGBA pixel buffer dimensions.");
        Width = width;
        Height = height;
        Data = data;
    }

    public static PixelBufferRgba FromBgra32(int width, int height, byte[] bgra, int stride)
    {
        var rgba = new byte[width * height * 4];
        for (var y = 0; y < height; y++)
        {
            var srcRow = y * stride;
            var dstRow = y * width * 4;
            for (var x = 0; x < width; x++)
            {
                var si = srcRow + x * 4;
                var di = dstRow + x * 4;
                rgba[di] = bgra[si + 2];     // R
                rgba[di + 1] = bgra[si + 1]; // G
                rgba[di + 2] = bgra[si];     // B
                rgba[di + 3] = bgra[si + 3]; // A
            }
        }
        return new PixelBufferRgba(width, height, rgba);
    }

    public byte[] ToBgra32()
    {
        var bgra = new byte[Data.Length];
        for (var i = 0; i < Data.Length; i += 4)
        {
            bgra[i] = Data[i + 2];     // B
            bgra[i + 1] = Data[i + 1]; // G
            bgra[i + 2] = Data[i];     // R
            bgra[i + 3] = Data[i + 3]; // A
        }
        return bgra;
    }

    public RgbaColor GetPixel(int x, int y)
    {
        var cx = Math.Clamp(x, 0, Width - 1);
        var cy = Math.Clamp(y, 0, Height - 1);
        var idx = (cy * Width + cx) * 4;
        return new RgbaColor(Data[idx], Data[idx + 1], Data[idx + 2], Data[idx + 3]);
    }

    public PixelBufferRgba? Crop(PixelRect rect)
    {
        var r = rect.Clamp(Width, Height);
        if (r.IsEmpty) return null;
        var outBuf = new byte[r.Width * r.Height * 4];
        var rowBytes = r.Width * 4;
        for (var row = 0; row < r.Height; row++)
        {
            var srcOffset = ((r.Y + row) * Width + r.X) * 4;
            Buffer.BlockCopy(Data, srcOffset, outBuf, row * rowBytes, rowBytes);
        }
        return new PixelBufferRgba(r.Width, r.Height, outBuf);
    }

    /// <summary>
    /// Alpha-premultiplied bilinear resampler preserving crisp UI edges and transparent corners.
    /// </summary>
    public PixelBufferRgba ResizeBilinear(int targetWidth, int targetHeight)
    {
        var dstW = Math.Max(1, targetWidth);
        var dstH = Math.Max(1, targetHeight);
        if (dstW == Width && dstH == Height)
            return new PixelBufferRgba(Width, Height, (byte[])Data.Clone());

        var outData = new byte[dstW * dstH * 4];
        var scaleX = (double)Width / dstW;
        var scaleY = (double)Height / dstH;
        var srcData = Data;
        var srcW = Width;
        var srcH = Height;

        for (var dy = 0; dy < dstH; dy++)
        {
            var sy = (dy + 0.5) * scaleY - 0.5;
            var y0 = (int)Math.Floor(sy);
            var fy = sy - y0;
            var y0c = Math.Clamp(y0, 0, srcH - 1);
            var y1c = Math.Clamp(y0 + 1, 0, srcH - 1);
            var wy0 = 1.0 - fy;
            var wy1 = fy;

            var row0 = y0c * srcW * 4;
            var row1 = y1c * srcW * 4;
            var dstRow = dy * dstW * 4;

            for (var dx = 0; dx < dstW; dx++)
            {
                var sx = (dx + 0.5) * scaleX - 0.5;
                var x0 = (int)Math.Floor(sx);
                var fx = sx - x0;
                var x0c = Math.Clamp(x0, 0, srcW - 1);
                var x1c = Math.Clamp(x0 + 1, 0, srcW - 1);
                var wx0 = 1.0 - fx;
                var wx1 = fx;

                var i00 = row0 + x0c * 4;
                var i10 = row0 + x1c * 4;
                var i01 = row1 + x0c * 4;
                var i11 = row1 + x1c * 4;

                var w00 = wx0 * wy0;
                var w10 = wx1 * wy0;
                var w01 = wx0 * wy1;
                var w11 = wx1 * wy1;

                double a00 = srcData[i00 + 3], a10 = srcData[i10 + 3], a01 = srcData[i01 + 3], a11 = srcData[i11 + 3];
                var aMix = a00 * w00 + a10 * w10 + a01 * w01 + a11 * w11;
                var di = dstRow + dx * 4;

                if (aMix <= 0.5)
                {
                    outData[di] = 0;
                    outData[di + 1] = 0;
                    outData[di + 2] = 0;
                    outData[di + 3] = 0;
                    continue;
                }

                var rPremul = srcData[i00] * a00 * w00 + srcData[i10] * a10 * w10 + srcData[i01] * a01 * w01 + srcData[i11] * a11 * w11;
                var gPremul = srcData[i00 + 1] * a00 * w00 + srcData[i10 + 1] * a10 * w10 + srcData[i01 + 1] * a01 * w01 + srcData[i11 + 1] * a11 * w11;
                var bPremul = srcData[i00 + 2] * a00 * w00 + srcData[i10 + 2] * a10 * w10 + srcData[i01 + 2] * a01 * w01 + srcData[i11 + 2] * a11 * w11;

                outData[di] = (byte)Math.Clamp((int)Math.Round(rPremul / aMix), 0, 255);
                outData[di + 1] = (byte)Math.Clamp((int)Math.Round(gPremul / aMix), 0, 255);
                outData[di + 2] = (byte)Math.Clamp((int)Math.Round(bPremul / aMix), 0, 255);
                outData[di + 3] = (byte)Math.Clamp((int)Math.Round(aMix), 0, 255);
            }
        }

        return new PixelBufferRgba(dstW, dstH, outData);
    }
}

/// <summary>
/// Three-pass separable box blur approximating a true Gaussian kernel in premultiplied alpha space
/// so transparent rounded corners never bleed dark fringes.
/// </summary>
public static class BoxBlurEngine
{
    public static PixelBufferRgba Blur(PixelBufferRgba source, int radius)
    {
        var r = Math.Clamp(radius, 1, 96);
        var w = source.Width;
        var h = source.Height;
        var count = source.Data.Length;

        var bufA = new byte[count];
        var bufB = new byte[count];
        var hasAlpha = false;

        // Premultiply alpha
        for (var i = 0; i < count; i += 4)
        {
            var a = source.Data[i + 3];
            if (a == 255)
            {
                bufA[i] = source.Data[i];
                bufA[i + 1] = source.Data[i + 1];
                bufA[i + 2] = source.Data[i + 2];
                bufA[i + 3] = 255;
            }
            else if (a == 0)
            {
                hasAlpha = true;
            }
            else
            {
                hasAlpha = true;
                bufA[i] = (byte)((source.Data[i] * a + 127) / 255);
                bufA[i + 1] = (byte)((source.Data[i + 1] * a + 127) / 255);
                bufA[i + 2] = (byte)((source.Data[i + 2] * a + 127) / 255);
                bufA[i + 3] = a;
            }
        }

        // 3 separable passes approximate Gaussian
        for (var pass = 0; pass < 3; pass++)
        {
            HorizontalPass(bufA, bufB, w, h, r);
            VerticalPass(bufB, bufA, w, h, r);
        }

        // Unpremultiply alpha
        if (hasAlpha)
        {
            for (var i = 0; i < count; i += 4)
            {
                var a = bufA[i + 3];
                if (a > 0 && a < 255)
                {
                    var half = a >> 1;
                    bufA[i] = (byte)Math.Min(255, (bufA[i] * 255 + half) / a);
                    bufA[i + 1] = (byte)Math.Min(255, (bufA[i + 1] * 255 + half) / a);
                    bufA[i + 2] = (byte)Math.Min(255, (bufA[i + 2] * 255 + half) / a);
                }
            }
        }

        return new PixelBufferRgba(w, h, bufA);
    }

    private static void HorizontalPass(byte[] src, byte[] dst, int w, int h, int r)
    {
        var window = r * 2 + 1;
        Parallel.For(0, h, y =>
        {
            var row = y * w * 4;
            int sumR = 0, sumG = 0, sumB = 0, sumA = 0;
            for (var k = -r; k <= r; k++)
            {
                var sx = Math.Clamp(k, 0, w - 1);
                var idx = row + sx * 4;
                sumR += src[idx];
                sumG += src[idx + 1];
                sumB += src[idx + 2];
                sumA += src[idx + 3];
            }

            for (var x = 0; x < w; x++)
            {
                var di = row + x * 4;
                dst[di] = (byte)(sumR / window);
                dst[di + 1] = (byte)(sumG / window);
                dst[di + 2] = (byte)(sumB / window);
                dst[di + 3] = (byte)(sumA / window);

                var removeX = Math.Clamp(x - r, 0, w - 1);
                var addX = Math.Clamp(x + r + 1, 0, w - 1);
                var ri = row + removeX * 4;
                var ai = row + addX * 4;
                sumR += src[ai] - src[ri];
                sumG += src[ai + 1] - src[ri + 1];
                sumB += src[ai + 2] - src[ri + 2];
                sumA += src[ai + 3] - src[ri + 3];
            }
        });
    }

    private static void VerticalPass(byte[] src, byte[] dst, int w, int h, int r)
    {
        var window = r * 2 + 1;
        Parallel.For(0, w, x =>
        {
            int sumR = 0, sumG = 0, sumB = 0, sumA = 0;
            for (var k = -r; k <= r; k++)
            {
                var sy = Math.Clamp(k, 0, h - 1);
                var idx = (sy * w + x) * 4;
                sumR += src[idx];
                sumG += src[idx + 1];
                sumB += src[idx + 2];
                sumA += src[idx + 3];
            }

            for (var y = 0; y < h; y++)
            {
                var di = (y * w + x) * 4;
                dst[di] = (byte)(sumR / window);
                dst[di + 1] = (byte)(sumG / window);
                dst[di + 2] = (byte)(sumB / window);
                dst[di + 3] = (byte)(sumA / window);

                var removeY = Math.Clamp(y - r, 0, h - 1);
                var addY = Math.Clamp(y + r + 1, 0, h - 1);
                var ri = (removeY * w + x) * 4;
                var ai = (addY * w + x) * 4;
                sumR += src[ai] - src[ri];
                sumG += src[ai + 1] - src[ri + 1];
                sumB += src[ai + 2] - src[ri + 2];
                sumA += src[ai + 3] - src[ri + 3];
            }
        });
    }
}

/// <summary>
/// Pure-managed zero-dependency looping GIF89a encoder with 6x6x6 + grayscale perceptual palette & LZW compression.
/// </summary>
public sealed class AnimatedGifEncoder : IDisposable
{
    private readonly Stream _stream;
    private readonly int _width;
    private readonly int _height;
    private bool _headerWritten;
    private bool _finished;
    private static readonly byte[] Palette = BuildWebSafePlusGrayPalette();

    public AnimatedGifEncoder(Stream stream, int width, int height)
    {
        _stream = stream;
        _width = width;
        _height = height;
    }

    private static byte[] BuildWebSafePlusGrayPalette()
    {
        // 256 colors: 6x6x6 RGB cube (216 colors) + 40 neutral grays for crisp UI text
        var pal = new byte[256 * 3];
        var idx = 0;
        for (var r = 0; r < 6; r++)
            for (var g = 0; g < 6; g++)
                for (var b = 0; b < 6; b++)
                {
                    pal[idx++] = (byte)(r * 51);
                    pal[idx++] = (byte)(g * 51);
                    pal[idx++] = (byte)(b * 51);
                }
        for (var i = 0; i < 40; i++)
        {
            var v = (byte)Math.Clamp((int)Math.Round(i * 255.0 / 39.0), 0, 255);
            pal[idx++] = v;
            pal[idx++] = v;
            pal[idx++] = v;
        }
        return pal;
    }

    private static byte QuantizePixel(byte r, byte g, byte b)
    {
        if (Math.Abs(r - g) <= 8 && Math.Abs(g - b) <= 8 && Math.Abs(r - b) <= 8)
        {
            var gray = (r + g + b) / 3;
            return (byte)(216 + Math.Clamp((gray * 39 + 127) / 255, 0, 39));
        }
        var ri = (r * 5 + 127) / 255;
        var gi = (g * 5 + 127) / 255;
        var bi = (b * 5 + 127) / 255;
        return (byte)(ri * 36 + gi * 6 + bi);
    }

    public void AddFrame(PixelBufferRgba frame, int delayMs)
    {
        if (frame.Width != _width || frame.Height != _height)
            throw new ArgumentException("GIF frame dimensions must match encoder dimensions.");

        if (!_headerWritten)
        {
            WriteHeader();
            _headerWritten = true;
        }

        // Graphic Control Extension
        var delayCs = (ushort)Math.Clamp(delayMs / 10, 2, 65535);
        _stream.Write([0x21, 0xF9, 0x04, 0x04, (byte)(delayCs & 0xFF), (byte)(delayCs >> 8), 0x00, 0x00]);

        // Image Descriptor
        _stream.WriteByte(0x2C);
        WriteUInt16(0);
        WriteUInt16(0);
        WriteUInt16((ushort)_width);
        WriteUInt16((ushort)_height);
        _stream.WriteByte(0x00); // Use global color table

        var pixelCount = _width * _height;
        var indices = new byte[pixelCount];
        var data = frame.Data;
        for (var i = 0; i < pixelCount; i++)
        {
            var o = i * 4;
            indices[i] = QuantizePixel(data[o], data[o + 1], data[o + 2]);
        }

        WriteLzw(indices);
    }

    public void Finish()
    {
        if (_finished) return;
        _finished = true;
        if (_headerWritten)
        {
            _stream.WriteByte(0x3B); // GIF Trailer
            _stream.Flush();
        }
    }

    public void Dispose() => Finish();

    private void WriteHeader()
    {
        _stream.Write("GIF89a"u8);
        WriteUInt16((ushort)_width);
        WriteUInt16((ushort)_height);
        _stream.WriteByte(0xF7); // Global color table flag, 8-bit color res, 256 colors
        _stream.WriteByte(0x00);
        _stream.WriteByte(0x00);
        _stream.Write(Palette);

        // Netscape 2.0 infinite loop extension
        _stream.Write([0x21, 0xFF, 0x0B]);
        _stream.Write("NETSCAPE2.0"u8);
        _stream.Write([0x03, 0x01, 0x00, 0x00, 0x00]);
    }

    private void WriteUInt16(ushort v)
    {
        _stream.WriteByte((byte)(v & 0xFF));
        _stream.WriteByte((byte)(v >> 8));
    }

    private void WriteLzw(byte[] indices)
    {
        const int minCodeSize = 8;
        const int clearCode = 256;
        const int eoiCode = 257;
        const int maxTableSize = 4096;

        _stream.WriteByte(minCodeSize);

        var block = new byte[255];
        var blockPos = 0;
        var bitBuffer = 0;
        var bitCount = 0;

        void EmitBits(int code, int bits)
        {
            bitBuffer |= code << bitCount;
            bitCount += bits;
            while (bitCount >= 8)
            {
                block[blockPos++] = (byte)(bitBuffer & 0xFF);
                bitBuffer >>= 8;
                bitCount -= 8;
                if (blockPos == 255)
                {
                    _stream.WriteByte(255);
                    _stream.Write(block, 0, 255);
                    blockPos = 0;
                }
            }
        }

        // Flat open-addressed hash table for fast LZW
        const int hashSize = 8192;
        var keys = new int[hashSize];
        var vals = new short[hashSize];
        Array.Fill(keys, -1);

        var codeSize = minCodeSize + 1;
        var nextCode = eoiCode + 1;
        EmitBits(clearCode, codeSize);

        if (indices.Length > 0)
        {
            int prefix = indices[0];
            for (var i = 1; i < indices.Length; i++)
            {
                int k = indices[i];
                var combined = (prefix << 8) | k;
                var slot = ((prefix << 4) ^ k) & (hashSize - 1);
                var found = false;
                while (keys[slot] != -1)
                {
                    if (keys[slot] == combined)
                    {
                        prefix = vals[slot];
                        found = true;
                        break;
                    }
                    slot = (slot + 1) & (hashSize - 1);
                }

                if (!found)
                {
                    EmitBits(prefix, codeSize);
                    if (nextCode < maxTableSize)
                    {
                        keys[slot] = combined;
                        vals[slot] = (short)nextCode++;
                        if (nextCode > (1 << codeSize) && codeSize < 12)
                            codeSize++;
                    }
                    else
                    {
                        EmitBits(clearCode, codeSize);
                        Array.Fill(keys, -1);
                        codeSize = minCodeSize + 1;
                        nextCode = eoiCode + 1;
                    }
                    prefix = k;
                }
            }
            EmitBits(prefix, codeSize);
        }

        EmitBits(eoiCode, codeSize);
        if (bitCount > 0)
            block[blockPos++] = (byte)(bitBuffer & 0xFF);
        if (blockPos > 0)
        {
            _stream.WriteByte((byte)blockPos);
            _stream.Write(block, 0, blockPos);
        }
        _stream.WriteByte(0x00); // Block terminator
    }
}
