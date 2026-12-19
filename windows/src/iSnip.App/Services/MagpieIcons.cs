using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Shapes;
using MediaBrush = System.Windows.Media.Brush;
using WpfPath = System.Windows.Shapes.Path;

namespace iSnip.App.Services;

/// <summary>
/// Unified 24x24 single-stroke crisp vector icon library (1.7px round-cap/round-join)
/// matching macOS SF Symbols & MagpieBrandMark — zero emoji or unicode symbols.
/// </summary>
public static class MagpieIcons
{
    public const string Rect = "M4,6 A2,2 0 0 1 6,4 L18,4 A2,2 0 0 1 20,6 L20,18 A2,2 0 0 1 18,20 L6,20 A2,2 0 0 1 4,18 Z";
    public const string Ellipse = "M12,4 A8,6.5 0 1 0 12.01,4 Z";
    public const string Line = "M5,19 L19,5";
    public const string Arrow = "M6,18 L18,6 M10,6 L18,6 L18,14";
    public const string Freehand = "M4,18 C7,12 9,16 12,11 C15,6 17,12 20,7";
    public const string Highlight = "M15,4 L20,9 L10,19 L4,20 L5,14 Z M13,6 L18,11";
    public const string Blur = "M5,5 H7 V7 H5 Z M11,5 H13 V7 H11 Z M17,5 H19 V7 H17 Z M8,11 H10 V13 H8 Z M14,11 H16 V13 H14 Z M5,17 H7 V19 H5 Z M11,17 H13 V19 H11 Z M17,17 H19 V19 H17 Z";
    public const string Spotlight = "M12,3 V5 M12,19 V21 M3,12 H5 M19,12 H21 M12,8 A4,4 0 1 0 12.01,8 Z";
    public const string Counter = "M12,3 A9,9 0 1 0 12.01,3 Z M11,9 L12.5,8 V16 M10.5,16 H14.5";
    public const string Text = "M5,6 H19 M12,6 V19 M9,19 H15";

    public const string Undo = "M9,7 L4,12 L9,17 M4,12 H15 A5,5 0 0 1 15,20 H13";
    public const string Redo = "M15,7 L20,12 L15,17 M20,12 H9 A5,5 0 0 0 9,20 H11";
    public const string Pin = "M9,4 H15 L14,10 L17,13 V15 H13 V21 L12,22 L11,21 V15 H7 V13 L10,10 Z";
    public const string Longshot = "M7,4 H17 M7,20 H17 M12,7 V17 M9,10 L12,7 L15,10 M9,14 L12,17 L15,14";
    public const string Record = "M12,4 A8,8 0 1 0 12.01,4 Z M12,9 A3,3 0 1 0 12.01,9 Z";
    public const string Ocr = "M4,8 V5 A1,1 0 0 1 5,4 H8 M16,4 H19 A1,1 0 0 1 20,5 V8 M20,16 V19 A1,1 0 0 1 19,20 H16 M8,20 H5 A1,1 0 0 1 4,19 V16 M8,9 H16 M12,9 V16";
    public const string Save = "M12,4 V15 M8,11 L12,15 L16,11 M5,19 H19";
    public const string Copy = "M9,9 H18 A1.5,1.5 0 0 1 19.5,10.5 V18.5 A1.5,1.5 0 0 1 18,20 H9 A1.5,1.5 0 0 1 7.5,18.5 V10.5 A1.5,1.5 0 0 1 9,9 Z M15,9 V6.5 A1.5,1.5 0 0 0 13.5,5 H6 A1.5,1.5 0 0 0 4.5,6.5 V14.5 A1.5,1.5 0 0 0 6,16 H7.5";
    public const string Check = "M5,13 L10,18 L19,7";
    public const string Close = "M6,6 L18,18 M18,6 L6,18";
    public const string Minimize = "M5,12 H19";
    public const string Maximize = "M5,5 H19 V19 H5 Z";
    public const string Capture = "M4,8 V5 A1,1 0 0 1 5,4 H8 M16,4 H19 A1,1 0 0 1 20,5 V8 M20,16 V19 A1,1 0 0 1 19,20 H16 M8,20 H5 A1,1 0 0 1 4,19 V16 M9,12 A3,3 0 1 0 15,12 A3,3 0 1 0 9,12";
    public const string WindowSnap = "M4,6 A2,2 0 0 1 6,4 H18 A2,2 0 0 1 20,6 V18 A2,2 0 0 1 18,20 H6 A2,2 0 0 1 4,18 Z M4,9 H20";
    public const string ImageFile = "M4,6 A2,2 0 0 1 6,4 H18 A2,2 0 0 1 20,6 V18 A2,2 0 0 1 18,20 H6 A2,2 0 0 1 4,18 Z M5,16 L10,11 L14,15 L17,12 L20,15";
    public const string Settings = "M12,8.5 A3.5,3.5 0 1 0 12.01,8.5 Z M12,3 V5 M12,19 V21 M3,12 H5 M19,12 H21 M5.6,5.6 L7.1,7.1 M16.9,16.9 L18.4,18.4 M5.6,18.4 L7.1,16.9 M16.9,7.1 L18.4,5.6";
    public const string Power = "M12,3 V12 M7.5,5.8 A7,7 0 1 0 16.5,5.8";
    public const string Pause = "M8,5 V19 M16,5 V19";
    public const string Play = "M7,5 L19,12 L7,19 Z";
    public const string Stop = "M6,6 H18 V18 H6 Z";
    public const string Translate = "M4,6 H13 M8.5,4 V6 M6,6 C6,10 8.5,13 12,15 M11,6 C10.5,9.5 8,12.5 5,15 M13,19 L16.5,10 L20,19 M14.3,16 H18.7";
    public const string Link = "M10,14 L14,10 M8,16 L6.5,17.5 A3.5,3.5 0 0 1 1.5,12.5 L3,11 M16,8 L17.5,6.5 A3.5,3.5 0 0 1 22.5,11.5 L21,13";
    public const string Folder = "M3,7 A2,2 0 0 1 5,5 H9 L11,7 H19 A2,2 0 0 1 21,9 V18 A2,2 0 0 1 19,20 H5 A2,2 0 0 1 3,18 Z";

    // Sidebar icons
    public const string NavGeneral = "M12,3 A9,9 0 1 0 12.01,3 Z M12,8 V12 L15,14";
    public const string NavOutput = "M4,16 V18 A2,2 0 0 0 6,20 H18 A2,2 0 0 0 20,18 V16 M12,4 V15 M8,11 L12,15 L16,11";
    public const string NavToolbar = "M4,7 H20 M8,4.5 V9.5 M4,12 H20 M16,9.5 V14.5 M4,17 H20 M10,14.5 V19.5";
    public const string NavHotkeys = "M4,7 A2,2 0 0 1 6,5 H18 A2,2 0 0 1 20,7 V17 A2,2 0 0 1 18,19 H6 A2,2 0 0 1 4,17 Z M7,10 H9 M11,10 H13 M15,10 H17 M8,14 H16";
    public const string NavRecording = "M4,7 A2,2 0 0 1 6,5 H14 A2,2 0 0 1 16,7 V17 A2,2 0 0 1 14,19 H6 A2,2 0 0 1 4,17 Z M16,10 L21,7 V17 L16,14 Z";
    public const string NavAbout = "M12,3 A9,9 0 1 0 12.01,3 Z M12,11 V16 M12,8 H12.01";
    public const string Speaker = "M4,10 H8 L13,6 V18 L8,14 H4 Z M16.5,9 A4.5,4.5 0 0 1 16.5,15 M19,6.5 A8,8 0 0 1 19,17.5";
    public const string Mic = "M12,4 A3,3 0 0 1 15,7 V12 A3,3 0 0 1 9,12 V7 A3,3 0 0 1 12,4 Z M6,11 A6,6 0 0 0 18,11 M12,17 V21 M9,21 H15";
    public const string Search = "M11,4 A7,7 0 1 0 11.01,4 Z M16.5,16.5 L20.5,20.5";
    public const string Refresh = "M20,12 A8,8 0 1 1 17.6,6.3 M20,4 V9 H15";
    public const string Sun = "M12,7 A5,5 0 1 0 12.01,7 Z M12,2 V4 M12,20 V22 M4.9,4.9 L6.3,6.3 M17.7,17.7 L19.1,19.1 M2,12 H4 M20,12 H22 M4.9,19.1 L6.3,17.7 M17.7,6.3 L19.1,4.9";
    public const string Moon = "M19,14.5 A7.5,7.5 0 1 1 9.5,5 A6,6 0 0 0 19,14.5 Z";

    public static UIElement CreateIcon(string pathData, MediaBrush stroke, double size = 15, double strokeThickness = 1.75)
    {
        var path = new WpfPath
        {
            Data = Geometry.Parse(pathData),
            Stroke = stroke,
            StrokeThickness = strokeThickness,
            StrokeStartLineCap = PenLineCap.Round,
            StrokeEndLineCap = PenLineCap.Round,
            StrokeLineJoin = PenLineJoin.Round,
            Stretch = Stretch.Uniform,
            Width = size,
            Height = size,
            SnapsToDevicePixels = true
        };
        return path;
    }

    /// <summary>
    /// Monochrome viewfinder aperture silhouette matching macOS MagpieBrandMark.
    /// </summary>
    public static UIElement CreateBrandMark(MediaBrush ink, double size = 18)
    {
        var canvas = new Canvas { Width = 24, Height = 24 };
        var corners = new WpfPath
        {
            Data = Geometry.Parse(
                "M3,8 V5 A2,2 0 0 1 5,3 H8 " +
                "M16,3 H19 A2,2 0 0 1 21,5 V8 " +
                "M21,16 V19 A2,2 0 0 1 19,21 H16 " +
                "M8,21 H5 A2,2 0 0 1 3,19 V16"),
            Stroke = ink,
            StrokeThickness = 2.0,
            StrokeStartLineCap = PenLineCap.Round,
            StrokeEndLineCap = PenLineCap.Round,
            StrokeLineJoin = PenLineJoin.Round
        };
        var ring = new Ellipse
        {
            Width = 8,
            Height = 8,
            Stroke = ink,
            StrokeThickness = 1.7
        };
        Canvas.SetLeft(ring, 8);
        Canvas.SetTop(ring, 8);

        var dot = new Ellipse { Width = 3, Height = 3, Fill = ink };
        Canvas.SetLeft(dot, 10.5);
        Canvas.SetTop(dot, 10.5);

        canvas.Children.Add(corners);
        canvas.Children.Add(ring);
        canvas.Children.Add(dot);

        return new Viewbox
        {
            Width = size,
            Height = size,
            Stretch = Stretch.Uniform,
            Child = canvas
        };
    }
}
