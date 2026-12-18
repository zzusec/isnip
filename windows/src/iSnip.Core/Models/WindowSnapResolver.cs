namespace iSnip.Core.Models;

public sealed record WindowSnapCandidate(
    nint WindowHandle,
    ASRect Rect,
    ASRect UnclippedRect,
    string OwnerName,
    string Title,
    bool IsMaximizedLike)
{
    public static WindowSnapCandidate? Create(
        nint hwnd,
        ASRect localRect,
        ASRect? unclippedRect,
        string ownerName,
        string title,
        ASRect screenBounds)
    {
        if (localRect.Width < 16 || localRect.Height < 16) return null;
        var fullArea = Math.Max(1.0, screenBounds.Width * screenBounds.Height);
        var isMax = localRect.Width >= screenBounds.Width * 0.92
            && localRect.Height >= screenBounds.Height * 0.82
            && (localRect.Width * localRect.Height) / fullArea >= 0.78;
        return new WindowSnapCandidate(
            hwnd,
            localRect,
            unclippedRect ?? localRect,
            ownerName,
            title,
            isMax);
    }
}

public static class WindowSnapResolver
{
    public static List<WindowSnapCandidate> CandidatesContaining(
        ASPoint point,
        IReadOnlyList<WindowSnapCandidate> candidatesFrontToBack,
        bool allowMaximizedSnap)
    {
        var hits = candidatesFrontToBack.Where(c => c.Rect.Contains(point)).ToList();
        if (hits.Count == 0) return hits;
        if (!allowMaximizedSnap)
        {
            return hits[0].IsMaximizedLike ? [] : [hits[0]];
        }
        return hits;
    }

    public static WindowSnapCandidate? ResolveCandidate(
        ASPoint point,
        IReadOnlyList<WindowSnapCandidate> candidatesFrontToBack,
        bool allowMaximizedSnap,
        int depthIndex = 0)
    {
        var hits = CandidatesContaining(point, candidatesFrontToBack, allowMaximizedSnap);
        if (hits.Count == 0) return null;
        var idx = ((depthIndex % hits.Count) + hits.Count) % hits.Count;
        return hits[idx];
    }
}
