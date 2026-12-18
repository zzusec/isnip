namespace iSnip.Core.Models;

public enum ResizeHandle
{
    TopLeft = 0,
    Top = 1,
    TopRight = 2,
    Right = 3,
    BottomRight = 4,
    Bottom = 5,
    BottomLeft = 6,
    Left = 7
}

public sealed class AnnotationItem
{
    public Guid Id { get; init; } = Guid.NewGuid();
    public AnnotationTool Tool { get; set; }
    public RgbaColor Color { get; set; } = new(255, 0, 0);
    public double StrokeWidth { get; set; } = 3.0;
    public double CornerRadius { get; set; } = 4.0;
    public bool Filled { get; set; }
    public ASPoint Start { get; set; }
    public ASPoint End { get; set; }
    public ASPoint? Control1 { get; set; }
    public ASPoint? Control2 { get; set; }
    public List<ASPoint> Points { get; set; } = [];
    public string Text { get; set; } = "";
    public double FontSize { get; set; } = 18.0;
    public int NumberValue { get; set; } = 1;
    public int BlurRadius { get; set; } = 14;

    public ASRect Bounds
    {
        get
        {
            if (Tool == AnnotationTool.Freehand || Tool == AnnotationTool.Highlight)
            {
                if (Points.Count == 0) return ASRect.Between(Start, End);
                var minX = Points.Min(p => p.X);
                var minY = Points.Min(p => p.Y);
                var maxX = Points.Max(p => p.X);
                var maxY = Points.Max(p => p.Y);
                return new ASRect(minX, minY, Math.Max(4, maxX - minX), Math.Max(4, maxY - minY));
            }
            if (Tool == AnnotationTool.Number)
            {
                var r = Math.Max(13, StrokeWidth * 3.2 + 8);
                return new ASRect(Start.X - r, Start.Y - r, r * 2, r * 2);
            }
            if (Tool == AnnotationTool.Text)
            {
                var lines = (Text ?? "").Split('\n');
                var maxChars = Math.Max(2, lines.Max(l => l.Length));
                var w = Math.Max(48, maxChars * FontSize * 0.72 + 12);
                var h = Math.Max(FontSize * 1.45, lines.Length * FontSize * 1.38 + 8);
                return new ASRect(Start.X, Start.Y, w, h);
            }
            return ASRect.Between(Start, End);
        }
    }

    public AnnotationItem Clone() => new()
    {
        Id = Id,
        Tool = Tool,
        Color = Color,
        StrokeWidth = StrokeWidth,
        CornerRadius = CornerRadius,
        Filled = Filled,
        Start = Start,
        End = End,
        Control1 = Control1,
        Control2 = Control2,
        Points = [.. Points],
        Text = Text,
        FontSize = FontSize,
        NumberValue = NumberValue,
        BlurRadius = BlurRadius
    };

    public void Translate(double dx, double dy)
    {
        Start = Start.Offset(dx, dy);
        End = End.Offset(dx, dy);
        if (Control1.HasValue) Control1 = Control1.Value.Offset(dx, dy);
        if (Control2.HasValue) Control2 = Control2.Value.Offset(dx, dy);
        for (var i = 0; i < Points.Count; i++)
            Points[i] = Points[i].Offset(dx, dy);
    }

    public bool HitTest(ASPoint pt, double tolerance = 8.0)
    {
        var tol = Math.Max(tolerance, StrokeWidth * 0.8 + 4.0);
        return Tool switch
        {
            AnnotationTool.Freehand or AnnotationTool.Highlight
                => CubicCurve.DistanceToPolyline(pt, Points) <= tol,
            AnnotationTool.Line
                => CubicCurve.DistanceToSegment(pt, Start, End) <= tol,
            AnnotationTool.Arrow
                => HitTestArrow(pt, tol),
            AnnotationTool.Number or AnnotationTool.Text or AnnotationTool.Blur or AnnotationTool.Glow
                => Bounds.InsetBy(-tol * 0.5, -tol * 0.5).Contains(pt),
            AnnotationTool.Rect or AnnotationTool.Ellipse
                => Filled
                    ? Bounds.InsetBy(-tol * 0.5, -tol * 0.5).Contains(pt)
                    : Bounds.InsetBy(-tol, -tol).Contains(pt) && !Bounds.InsetBy(tol, tol).Contains(pt),
            _ => Bounds.Contains(pt)
        };
    }

    private bool HitTestArrow(ASPoint pt, double tol)
    {
        var (p0, p1, p2, p3) = GetArrowBezier();
        var flat = CubicCurve.Flatten(p0, p1, p2, p3, 28);
        return CubicCurve.DistanceToPolyline(pt, flat) <= tol;
    }

    public (ASPoint P0, ASPoint P1, ASPoint P2, ASPoint P3) GetArrowBezier()
    {
        var p0 = Start;
        var p3 = End;
        var p1 = Control1 ?? ASPoint.Lerp(p0, p3, 1.0 / 3.0);
        var p2 = Control2 ?? ASPoint.Lerp(p0, p3, 2.0 / 3.0);
        return (p0, p1, p2, p3);
    }
}

public sealed class AnnotationDocument
{
    public const int MaxUndoSteps = 100;

    private readonly List<List<AnnotationItem>> _undoStack = [];
    private readonly List<List<AnnotationItem>> _redoStack = [];
    public List<AnnotationItem> Items { get; private set; } = [];
    public Guid? SelectedId { get; set; }

    public bool CanUndo => _undoStack.Count > 0;
    public bool CanRedo => _redoStack.Count > 0;

    public int NextNumberValue
    {
        get
        {
            var max = 0;
            foreach (var it in Items)
                if (it.Tool == AnnotationTool.Number && it.NumberValue > max)
                    max = it.NumberValue;
            return max + 1;
        }
    }

    public void RecordSnapshot()
    {
        _undoStack.Add(CloneList(Items));
        if (_undoStack.Count > MaxUndoSteps)
            _undoStack.RemoveAt(0);
        _redoStack.Clear();
    }

    public void AddItem(AnnotationItem item)
    {
        RecordSnapshot();
        Items.Add(item);
        SelectedId = item.Id;
    }

    public bool DeleteSelected()
    {
        if (SelectedId == null) return false;
        var idx = Items.FindIndex(i => i.Id == SelectedId.Value);
        if (idx < 0) return false;
        RecordSnapshot();
        Items.RemoveAt(idx);
        SelectedId = null;
        return true;
    }

    public bool Undo()
    {
        if (_undoStack.Count == 0) return false;
        _redoStack.Add(CloneList(Items));
        Items = _undoStack[^1];
        _undoStack.RemoveAt(_undoStack.Count - 1);
        if (SelectedId != null && Items.All(i => i.Id != SelectedId))
            SelectedId = null;
        return true;
    }

    public bool Redo()
    {
        if (_redoStack.Count == 0) return false;
        _undoStack.Add(CloneList(Items));
        Items = _redoStack[^1];
        _redoStack.RemoveAt(_redoStack.Count - 1);
        return true;
    }

    public AnnotationItem? HitTestTopmost(ASPoint pt)
    {
        for (var i = Items.Count - 1; i >= 0; i--)
        {
            if (Items[i].HitTest(pt)) return Items[i];
        }
        return null;
    }

    public AnnotationItem? GetSelected()
        => SelectedId == null ? null : Items.FirstOrDefault(i => i.Id == SelectedId.Value);

    private static List<AnnotationItem> CloneList(List<AnnotationItem> src)
        => src.Select(i => i.Clone()).ToList();
}
