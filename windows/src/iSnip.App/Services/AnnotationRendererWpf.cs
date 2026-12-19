using System.Globalization;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using iSnip.Core.Imaging;
using iSnip.Core.Models;
using MediaBrush = System.Windows.Media.Brush;
using MediaColor = System.Windows.Media.Color;
using MediaPen = System.Windows.Media.Pen;
using WpfPoint = System.Windows.Point;
using WpfRect = System.Windows.Rect;

namespace iSnip.App.Services;

public static class AnnotationRendererWpf
{
    private static readonly Dictionary<Guid, (PixelRect Rect, int Radius, int BaseHash, BitmapSource Bitmap)> BlurCache = [];

    public static void ClearBlurCache() => BlurCache.Clear();

    public static MediaColor ToMediaColor(RgbaColor c, byte? alphaOverride = null)
        => MediaColor.FromArgb(alphaOverride ?? c.A, c.R, c.G, c.B);

    public static void DrawAnnotations(
        DrawingContext dc,
        IReadOnlyList<AnnotationItem> items,
        PixelBufferRgba? basePixels,
        WpfRect clipBounds,
        Guid? selectedId = null)
    {
        // 1. Spotlight (Glow) darkens everything outside spotlight rects
        var spotlights = items.Where(i => i.Tool == AnnotationTool.Glow).ToList();
        if (spotlights.Count > 0)
        {
            var combined = new CombinedGeometry(
                GeometryCombineMode.Exclude,
                new RectangleGeometry(clipBounds),
                CombineSpotlights(spotlights));
            dc.DrawGeometry(new SolidColorBrush(MediaColor.FromArgb(145, 0, 0, 0)), null, combined);
        }

        // 2. Render each annotation in Z-order
        foreach (var item in items)
        {
            DrawItem(dc, item, basePixels);
            if (selectedId.HasValue && item.Id == selectedId.Value)
            {
                var b = item.Bounds;
                var selPen = new MediaPen(new SolidColorBrush(MediaColor.FromRgb(10, 132, 255)), 1.5)
                {
                    DashStyle = DashStyles.Dash
                };
                dc.DrawRectangle(null, selPen, new WpfRect(b.X - 3, b.Y - 3, b.Width + 6, b.Height + 6));
            }
        }
    }

    private static Geometry CombineSpotlights(List<AnnotationItem> spotlights)
    {
        Geometry? g = null;
        foreach (var s in spotlights)
        {
            var b = s.Bounds;
            var rg = new RectangleGeometry(new WpfRect(b.X, b.Y, b.Width, b.Height), s.CornerRadius, s.CornerRadius);
            g = g == null ? rg : new CombinedGeometry(GeometryCombineMode.Union, g, rg);
        }
        return g ?? Geometry.Empty;
    }

    private static void DrawItem(DrawingContext dc, AnnotationItem item, PixelBufferRgba? basePixels)
    {
        var strokeBrush = new SolidColorBrush(ToMediaColor(item.Color));
        var pen = new MediaPen(strokeBrush, Math.Max(1.0, item.StrokeWidth))
        {
            StartLineCap = PenLineCap.Round,
            EndLineCap = PenLineCap.Round,
            LineJoin = PenLineJoin.Round
        };

        switch (item.Tool)
        {
            case AnnotationTool.Rect:
            {
                var b = item.Bounds;
                var fill = item.Filled ? new SolidColorBrush(ToMediaColor(item.Color, 68)) : null;
                dc.DrawRoundedRectangle(fill, pen, new WpfRect(b.X, b.Y, b.Width, b.Height), item.CornerRadius, item.CornerRadius);
                break;
            }
            case AnnotationTool.Ellipse:
            {
                var b = item.Bounds;
                var fill = item.Filled ? new SolidColorBrush(ToMediaColor(item.Color, 68)) : null;
                dc.DrawEllipse(fill, pen, new WpfPoint(b.MidX, b.MidY), b.Width * 0.5, b.Height * 0.5);
                break;
            }
            case AnnotationTool.Line:
            {
                dc.DrawLine(pen, new WpfPoint(item.Start.X, item.Start.Y), new WpfPoint(item.End.X, item.End.Y));
                break;
            }
            case AnnotationTool.Arrow:
            {
                DrawBezierArrow(dc, item, strokeBrush, pen);
                break;
            }
            case AnnotationTool.Freehand:
            {
                DrawPolyline(dc, item.Points, pen);
                break;
            }
            case AnnotationTool.Highlight:
            {
                var hlBrush = new SolidColorBrush(ToMediaColor(item.Color, 110));
                var hlPen = new MediaPen(hlBrush, Math.Max(12.0, item.StrokeWidth * 4.5))
                {
                    StartLineCap = PenLineCap.Round,
                    EndLineCap = PenLineCap.Round,
                    LineJoin = PenLineJoin.Round
                };
                DrawPolyline(dc, item.Points, hlPen);
                break;
            }
            case AnnotationTool.Blur:
            {
                if (basePixels != null)
                {
                    var b = item.Bounds;
                    var pxRect = new PixelRect(
                        (int)Math.Round(b.X),
                        (int)Math.Round(b.Y),
                        (int)Math.Round(b.Width),
                        (int)Math.Round(b.Height));
                    if (!pxRect.IsEmpty)
                    {
                        var baseHash = System.Runtime.CompilerServices.RuntimeHelpers.GetHashCode(basePixels);
                        if (!BlurCache.TryGetValue(item.Id, out var cached)
                            || cached.Rect != pxRect
                            || cached.Radius != item.BlurRadius
                            || cached.BaseHash != baseHash)
                        {
                            var cropped = basePixels.Crop(pxRect);
                            if (cropped == null) break;
                            var blurred = BoxBlurEngine.Blur(cropped, item.BlurRadius);
                            var bmp = ScreenCaptureService.ToBitmapSource(blurred);
                            if (BlurCache.Count > 24) BlurCache.Clear();
                            cached = (pxRect, item.BlurRadius, baseHash, bmp);
                            BlurCache[item.Id] = cached;
                        }
                        dc.DrawImage(cached.Bitmap, new WpfRect(pxRect.X, pxRect.Y, pxRect.Width, pxRect.Height));
                    }
                }
                break;
            }
            case AnnotationTool.Glow:
            {
                var b = item.Bounds;
                var borderPen = new MediaPen(new SolidColorBrush(MediaColor.FromArgb(160, 255, 255, 255)), 1.2);
                dc.DrawRoundedRectangle(null, borderPen, new WpfRect(b.X, b.Y, b.Width, b.Height), item.CornerRadius, item.CornerRadius);
                break;
            }
            case AnnotationTool.Number:
            {
                var radius = Math.Max(13, item.StrokeWidth * 3.0 + 7);
                var center = new WpfPoint(item.Start.X, item.Start.Y);
                var borderPen = new MediaPen(System.Windows.Media.Brushes.White, 2.0);
                dc.DrawEllipse(strokeBrush, borderPen, center, radius, radius);

                var ft = new FormattedText(
                    item.NumberValue.ToString(CultureInfo.InvariantCulture),
                    CultureInfo.CurrentUICulture,
                    System.Windows.FlowDirection.LeftToRight,
                    new Typeface(new System.Windows.Media.FontFamily("Segoe UI"), FontStyles.Normal, FontWeights.Bold, FontStretches.Normal),
                    radius * 1.15,
                    System.Windows.Media.Brushes.White,
                    1.0);
                dc.DrawText(ft, new WpfPoint(center.X - ft.Width * 0.5, center.Y - ft.Height * 0.5));
                break;
            }
            case AnnotationTool.Text:
            {
                if (string.IsNullOrEmpty(item.Text)) break;
                var ft = new FormattedText(
                    item.Text,
                    CultureInfo.CurrentUICulture,
                    System.Windows.FlowDirection.LeftToRight,
                    new Typeface(new System.Windows.Media.FontFamily("Microsoft YaHei UI, Segoe UI"), FontStyles.Normal, FontWeights.SemiBold, FontStretches.Normal),
                    Math.Max(12, item.FontSize),
                    strokeBrush,
                    1.0);
                // Crisp subtle dark halo for readability on light/dark backgrounds
                var shadow = new FormattedText(
                    item.Text,
                    CultureInfo.CurrentUICulture,
                    System.Windows.FlowDirection.LeftToRight,
                    new Typeface(new System.Windows.Media.FontFamily("Microsoft YaHei UI, Segoe UI"), FontStyles.Normal, FontWeights.SemiBold, FontStretches.Normal),
                    Math.Max(12, item.FontSize),
                    new SolidColorBrush(MediaColor.FromArgb(110, 0, 0, 0)),
                    1.0);
                dc.DrawText(shadow, new WpfPoint(item.Start.X + 1, item.Start.Y + 1));
                dc.DrawText(ft, new WpfPoint(item.Start.X, item.Start.Y));
                break;
            }
        }
    }

    private static void DrawPolyline(DrawingContext dc, List<ASPoint> points, MediaPen pen)
    {
        if (points.Count < 2) return;
        var geo = new StreamGeometry();
        using (var ctx = geo.Open())
        {
            ctx.BeginFigure(new WpfPoint(points[0].X, points[0].Y), isFilled: false, isClosed: false);
            for (var i = 1; i < points.Count; i++)
                ctx.LineTo(new WpfPoint(points[i].X, points[i].Y), isStroked: true, isSmoothJoin: true);
        }
        geo.Freeze();
        dc.DrawGeometry(null, pen, geo);
    }

    private static void DrawBezierArrow(DrawingContext dc, AnnotationItem item, MediaBrush brush, MediaPen pen)
    {
        var (p0, p1, p2, p3) = item.GetArrowBezier();
        var flat = CubicCurve.Flatten(p0, p1, p2, p3, 40);
        var headLen = Math.Max(14.0, item.StrokeWidth * 4.2 + 6.0);
        var headHalfW = headLen * 0.42;
        var tangent = CubicCurve.EndTangent(p0, p1, p2, p3);

        var tSplit = CubicCurve.TAtArcFromEnd(flat, headLen * 0.72);
        var (sp0, sp1, sp2, sp3) = CubicCurve.SplitLeft(p0, p1, p2, p3, tSplit);

        var shaft = new PathGeometry();
        var fig = new PathFigure { StartPoint = new WpfPoint(sp0.X, sp0.Y), IsFilled = false };
        fig.Segments.Add(new BezierSegment(
            new WpfPoint(sp1.X, sp1.Y),
            new WpfPoint(sp2.X, sp2.Y),
            new WpfPoint(sp3.X, sp3.Y),
            true));
        shaft.Figures.Add(fig);
        dc.DrawGeometry(null, pen, shaft);

        var perpX = -tangent.Y;
        var perpY = tangent.X;
        var basePt = new ASPoint(p3.X - tangent.X * headLen, p3.Y - tangent.Y * headLen);
        var leftWing = new ASPoint(basePt.X + perpX * headHalfW, basePt.Y + perpY * headHalfW);
        var rightWing = new ASPoint(basePt.X - perpX * headHalfW, basePt.Y - perpY * headHalfW);
        var notch = new ASPoint(p3.X - tangent.X * (headLen * 0.72), p3.Y - tangent.Y * (headLen * 0.72));

        var headGeo = new StreamGeometry();
        using (var ctx = headGeo.Open())
        {
            ctx.BeginFigure(new WpfPoint(p3.X, p3.Y), isFilled: true, isClosed: true);
            ctx.LineTo(new WpfPoint(leftWing.X, leftWing.Y), true, false);
            ctx.LineTo(new WpfPoint(notch.X, notch.Y), true, false);
            ctx.LineTo(new WpfPoint(rightWing.X, rightWing.Y), true, false);
        }
        headGeo.Freeze();
        dc.DrawGeometry(brush, null, headGeo);
    }

    /// <summary>
    /// Renders base image cropped to `cropRect` with all vector annotations composited at 1:1 native resolution.
    /// </summary>
    public static PixelBufferRgba RenderFlattened(
        PixelBufferRgba baseImage,
        PixelRect cropRect,
        IReadOnlyList<AnnotationItem> annotations)
    {
        var cropped = baseImage.Crop(cropRect) ?? baseImage;
        if (annotations.Count == 0) return cropped;

        var shifted = annotations.Select(a =>
        {
            var c = a.Clone();
            c.Translate(-cropRect.X, -cropRect.Y);
            return c;
        }).ToList();

        var visual = new DrawingVisual();
        using (var dc = visual.RenderOpen())
        {
            var baseBmp = ScreenCaptureService.ToBitmapSource(cropped);
            var fullRect = new WpfRect(0, 0, cropped.Width, cropped.Height);
            dc.DrawImage(baseBmp, fullRect);
            DrawAnnotations(dc, shifted, cropped, fullRect, selectedId: null);
        }

        var rtb = new RenderTargetBitmap(cropped.Width, cropped.Height, 96, 96, PixelFormats.Pbgra32);
        rtb.Render(visual);
        rtb.Freeze();
        return ScreenCaptureService.FromBitmapSource(rtb);
    }
}
