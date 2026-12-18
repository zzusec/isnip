using System.Text;
using System.Text.RegularExpressions;

namespace iSnip.Core.Ocr;

public sealed record OcrLineBox(string Text, double Left, double Top, double Width, double Height);

public static partial class OcrTextFormatter
{
    /// <summary>
    /// Intelligently merges soft line breaks in paragraphs while preserving intentional paragraph breaks,
    /// bullet lists, and CJK vs Latin spacing rules.
    /// </summary>
    public static string FormatLines(IReadOnlyList<OcrLineBox> lines, bool mergeParagraphLines = true)
    {
        if (lines.Count == 0) return string.Empty;
        var ordered = lines
            .Where(l => !string.IsNullOrWhiteSpace(l.Text))
            .OrderBy(l => l.Top)
            .ThenBy(l => l.Left)
            .ToList();

        if (ordered.Count == 0) return string.Empty;
        if (!mergeParagraphLines)
            return string.Join(Environment.NewLine, ordered.Select(l => l.Text.Trim()));

        var sb = new StringBuilder();
        var prev = ordered[0];
        sb.Append(prev.Text.Trim());

        for (var i = 1; i < ordered.Count; i++)
        {
            var cur = ordered[i];
            var curText = cur.Text.Trim();
            var prevText = prev.Text.Trim();
            var verticalGap = cur.Top - (prev.Top + prev.Height);
            var avgHeight = Math.Max(8.0, (prev.Height + cur.Height) * 0.5);

            var isParagraphBreak =
                verticalGap > avgHeight * 0.85
                || EndsWithTerminalPunctuation(prevText)
                || StartsWithListMarker(curText);

            if (isParagraphBreak)
            {
                sb.AppendLine();
                sb.Append(curText);
            }
            else
            {
                var needsSpace = NeedsSpaceBetween(prevText, curText);
                if (needsSpace) sb.Append(' ');
                sb.Append(curText);
            }

            prev = cur;
        }

        return sb.ToString();
    }

    public static bool TryExtractOpenableUrl(string text, out string url)
    {
        url = string.Empty;
        if (string.IsNullOrWhiteSpace(text)) return false;
        var trimmed = text.Trim();
        if (Uri.TryCreate(trimmed, UriKind.Absolute, out var direct)
            && (direct.Scheme == Uri.UriSchemeHttp || direct.Scheme == Uri.UriSchemeHttps))
        {
            url = direct.ToString();
            return true;
        }
        var m = UrlRegex().Match(trimmed);
        if (m.Success)
        {
            url = m.Value;
            return true;
        }
        return false;
    }

    private static bool EndsWithTerminalPunctuation(string s)
    {
        if (string.IsNullOrEmpty(s)) return false;
        var ch = s[^1];
        return ch is '。' or '！' or '？' or '；' or ':' or '：' or '.' or '!' or '?';
    }

    private static bool StartsWithListMarker(string s)
    {
        if (string.IsNullOrEmpty(s)) return false;
        if (s[0] is '-' or '•' or '*' or '·') return true;
        return ListPrefixRegex().IsMatch(s);
    }

    private static bool NeedsSpaceBetween(string a, string b)
    {
        if (string.IsNullOrEmpty(a) || string.IsNullOrEmpty(b)) return false;
        return !IsCjk(a[^1]) && !IsCjk(b[0]);
    }

    private static bool IsCjk(char c)
        => (c >= 0x4E00 && c <= 0x9FFF) || (c >= 0x3000 && c <= 0x303F) || (c >= 0xFF00 && c <= 0xFFEF);

    [GeneratedRegex(@"^(\d+[\.\)、]|[（(]\d+[)）])\s*")]
    private static partial Regex ListPrefixRegex();

    [GeneratedRegex(@"https?://[^\s<>""']+")]
    private static partial Regex UrlRegex();
}
