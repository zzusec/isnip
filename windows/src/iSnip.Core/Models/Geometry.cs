using System.Text.Json.Serialization;

namespace iSnip.Core.Models;

public readonly record struct ASPoint(double X, double Y)
{
    public double DistanceTo(ASPoint other) => Math.Sqrt((other.X - X) * (other.X - X) + (other.Y - Y) * (other.Y - Y));
    public ASPoint Offset(double dx, double dy) => new(X + dx, Y + dy);
    public static ASPoint Lerp(ASPoint a, ASPoint b, double t) => new(a.X + (b.X - a.X) * t, a.Y + (b.Y - a.Y) * t);
}

public readonly record struct ASRect(double X, double Y, double Width, double Height)
{
    public double MinX => X;
    public double MinY => Y;
    public double MaxX => X + Math.Max(0, Width);
    public double MaxY => Y + Math.Max(0, Height);
    public double MidX => X + Math.Max(0, Width) * 0.5;
    public double MidY => Y + Math.Max(0, Height) * 0.5;
    public bool IsEmpty => Width <= 0 || Height <= 0;

    public static ASRect Between(ASPoint a, ASPoint b)
    {
        var x0 = Math.Min(a.X, b.X);
        var y0 = Math.Min(a.Y, b.Y);
        return new ASRect(x0, y0, Math.Abs(b.X - a.X), Math.Abs(b.Y - a.Y));
    }

    public ASRect InsetBy(double dx, double dy)
        => new(X + dx, Y + dy, Math.Max(0, Width - dx * 2), Math.Max(0, Height - dy * 2));

    public bool Contains(ASPoint p)
        => p.X >= MinX && p.X <= MaxX && p.Y >= MinY && p.Y <= MaxY;

    public ASRect Clamp(double maxWidth, double maxHeight)
    {
        var x0 = Math.Clamp(X, 0, maxWidth);
        var y0 = Math.Clamp(Y, 0, maxHeight);
        var x1 = Math.Clamp(MaxX, x0, maxWidth);
        var y1 = Math.Clamp(MaxY, y0, maxHeight);
        return new ASRect(x0, y0, x1 - x0, y1 - y0);
    }
}

public readonly record struct PixelRect(int X, int Y, int Width, int Height)
{
    public int MaxX => X + Math.Max(0, Width);
    public int MaxY => Y + Math.Max(0, Height);
    public bool IsEmpty => Width <= 0 || Height <= 0;

    public PixelRect Clamp(int maxW, int maxH)
    {
        var x0 = Math.Clamp(X, 0, maxW);
        var y0 = Math.Clamp(Y, 0, maxH);
        var x1 = Math.Clamp(X + Math.Max(0, Width), x0, maxW);
        var y1 = Math.Clamp(Y + Math.Max(0, Height), y0, maxH);
        return new PixelRect(x0, y0, x1 - x0, y1 - y0);
    }
}

public readonly record struct RgbaColor(byte R, byte G, byte B, byte A = 255)
{
    public static RgbaColor FromHex(uint hex, byte alpha = 255)
        => new((byte)((hex >> 16) & 0xFF), (byte)((hex >> 8) & 0xFF), (byte)(hex & 0xFF), alpha);

    [JsonIgnore]
    public string HexString => $"#{R:X2}{G:X2}{B:X2}";

    [JsonIgnore]
    public string RgbString => $"{R}, {G}, {B}";
}

public static class ColorPalette
{
    public const int SwatchCount = 5;

    public static readonly RgbaColor[] DefaultSwatches =
    [
        new(255, 255, 255),
        new(255, 0, 0),
        new(251, 140, 0),
        new(67, 160, 71),
        new(30, 136, 229)
    ];

    public static readonly RgbaColor[] QuickColors =
    [
        new(255, 255, 255),
        new(0, 0, 0),
        new(158, 158, 158),
        new(255, 0, 0),
        new(251, 140, 0),
        new(253, 216, 53),
        new(67, 160, 71),
        new(0, 172, 193),
        new(30, 136, 229),
        new(142, 36, 170),
        new(216, 27, 96),
        new(109, 76, 65)
    ];

    public static RgbaColor HsvToRgb(double h, double s, double v)
    {
        var hue = h % 360.0;
        if (hue < 0) hue += 360.0;
        var sat = Math.Clamp(s, 0.0, 1.0);
        var val = Math.Clamp(v, 0.0, 1.0);
        var c = val * sat;
        var sector = hue / 60.0;
        var x = c * (1.0 - Math.Abs(sector % 2.0 - 1.0));
        var (r1, g1, b1) = (int)sector switch
        {
            0 => (c, x, 0.0),
            1 => (x, c, 0.0),
            2 => (0.0, c, x),
            3 => (0.0, x, c),
            4 => (x, 0.0, c),
            _ => (c, 0.0, x)
        };
        var m = val - c;
        static byte ToByte(double f) => (byte)Math.Clamp((int)Math.Round(f * 255.0), 0, 255);
        return new RgbaColor(ToByte(r1 + m), ToByte(g1 + m), ToByte(b1 + m), 255);
    }

    public static (double H, double S, double V) RgbToHsv(RgbaColor c)
    {
        var r = c.R / 255.0;
        var g = c.G / 255.0;
        var b = c.B / 255.0;
        var maxC = Math.Max(r, Math.Max(g, b));
        var minC = Math.Min(r, Math.Min(g, b));
        var d = maxC - minC;
        double h;
        if (d < 1e-6) h = 0;
        else if (maxC == r) h = 60.0 * (((g - b) / d) % 6.0);
        else if (maxC == g) h = 60.0 * (((b - r) / d) + 2.0);
        else h = 60.0 * (((r - g) / d) + 4.0);
        if (h < 0) h += 360.0;
        var s = maxC < 1e-6 ? 0.0 : d / maxC;
        return (h, s, maxC);
    }
}

public static class GeometrySnap
{
    public static ASPoint SquareCorner(ASPoint from, ASPoint to)
    {
        var dx = to.X - from.X;
        var dy = to.Y - from.Y;
        var side = Math.Max(Math.Abs(dx), Math.Abs(dy));
        var sx = dx >= 0 ? 1.0 : -1.0;
        var sy = dy >= 0 ? 1.0 : -1.0;
        return new ASPoint(from.X + sx * side, from.Y + sy * side);
    }

    public static ASPoint SnapDirection(ASPoint from, ASPoint to)
    {
        var dx = to.X - from.X;
        var dy = to.Y - from.Y;
        var len = Math.Sqrt(dx * dx + dy * dy);
        if (len <= 1e-5) return to;
        var angle = Math.Atan2(dy, dx);
        const double step = Math.PI / 4.0;
        var snapped = Math.Round(angle / step) * step;
        return new ASPoint(from.X + Math.Cos(snapped) * len, from.Y + Math.Sin(snapped) * len);
    }
}

public static class CubicCurve
{
    public const int Segments = 48;

    public static ASPoint Point(ASPoint p0, ASPoint p1, ASPoint p2, ASPoint p3, double t)
    {
        var u = 1.0 - t;
        var tt = t * t;
        var uu = u * u;
        var uuu = uu * u;
        var ttt = tt * t;
        var x = uuu * p0.X + 3 * uu * t * p1.X + 3 * u * tt * p2.X + ttt * p3.X;
        var y = uuu * p0.Y + 3 * uu * t * p1.Y + 3 * u * tt * p2.Y + ttt * p3.Y;
        return new ASPoint(x, y);
    }

    public static List<ASPoint> Flatten(ASPoint p0, ASPoint p1, ASPoint p2, ASPoint p3, int count = Segments)
    {
        var safeCount = Math.Max(1, count);
        var list = new List<ASPoint>(safeCount + 1);
        for (var i = 0; i <= safeCount; i++)
            list.Add(Point(p0, p1, p2, p3, (double)i / safeCount));
        return list;
    }

    public static ASPoint EndTangent(ASPoint p0, ASPoint p1, ASPoint p2, ASPoint p3)
    {
        var dx1 = p3.X - p2.X;
        var dy1 = p3.Y - p2.Y;
        var l1 = Math.Sqrt(dx1 * dx1 + dy1 * dy1);
        if (l1 > 0.5) return new ASPoint(dx1 / l1, dy1 / l1);

        var dx2 = p3.X - p1.X;
        var dy2 = p3.Y - p1.Y;
        var l2 = Math.Sqrt(dx2 * dx2 + dy2 * dy2);
        if (l2 > 0.5) return new ASPoint(dx2 / l2, dy2 / l2);

        var dx3 = p3.X - p0.X;
        var dy3 = p3.Y - p0.Y;
        var l3 = Math.Max(1e-5, Math.Sqrt(dx3 * dx3 + dy3 * dy3));
        return new ASPoint(dx3 / l3, dy3 / l3);
    }

    public static (ASPoint P0, ASPoint P1, ASPoint P2, ASPoint P3) SplitLeft(
        ASPoint p0, ASPoint p1, ASPoint p2, ASPoint p3, double t)
    {
        var q0 = ASPoint.Lerp(p0, p1, t);
        var q1 = ASPoint.Lerp(p1, p2, t);
        var q2 = ASPoint.Lerp(p2, p3, t);
        var r0 = ASPoint.Lerp(q0, q1, t);
        var r1 = ASPoint.Lerp(q1, q2, t);
        var s0 = ASPoint.Lerp(r0, r1, t);
        return (p0, q0, r0, s0);
    }

    public static double TAtArcFromEnd(IReadOnlyList<ASPoint> pts, double arcFromEnd)
    {
        if (pts.Count < 2) return 1.0;
        var accum = 0.0;
        for (var i = pts.Count - 1; i >= 1; i--)
        {
            var segLen = pts[i].DistanceTo(pts[i - 1]);
            if (accum + segLen >= arcFromEnd && segLen > 1e-6)
            {
                var rem = arcFromEnd - accum;
                var frac = 1.0 - rem / segLen;
                return (i - 1 + frac) / (pts.Count - 1);
            }
            accum += segLen;
        }
        return 0.0;
    }

    public static double DistanceToSegment(ASPoint p, ASPoint a, ASPoint b)
    {
        var vx = b.X - a.X;
        var vy = b.Y - a.Y;
        var len2 = vx * vx + vy * vy;
        if (len2 < 1e-8) return p.DistanceTo(a);
        var t = Math.Clamp(((p.X - a.X) * vx + (p.Y - a.Y) * vy) / len2, 0.0, 1.0);
        return p.DistanceTo(new ASPoint(a.X + t * vx, a.Y + t * vy));
    }

    public static double DistanceToPolyline(ASPoint p, IReadOnlyList<ASPoint> pts)
    {
        if (pts.Count == 0) return double.PositiveInfinity;
        if (pts.Count == 1) return p.DistanceTo(pts[0]);
        var best = double.PositiveInfinity;
        for (var i = 0; i < pts.Count - 1; i++)
        {
            var d = DistanceToSegment(p, pts[i], pts[i + 1]);
            if (d < best) best = d;
        }
        return best;
    }
}
