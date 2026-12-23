using System.Security.Cryptography;
using System.Text.Json;

namespace iSnip.Core.Updates;

public sealed record ReleaseInfo(
    string Version,
    string ReleaseNotes,
    string HtmlUrl,
    string? DownloadUrl,
    string? Sha256Url);

public static class OtaUpdateChecker
{
    private static readonly HashSet<string> TrustedHosts = new(StringComparer.OrdinalIgnoreCase)
    {
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "github-releases.githubusercontent.com"
    };

    public static string NormalizeVersion(string raw)
    {
        var t = raw.Trim();
        return t.StartsWith('v') || t.StartsWith('V') ? t[1..] : t;
    }

    public static bool IsNewerVersion(string latest, string current)
    {
        var a = ParseSemVer(NormalizeVersion(latest));
        var b = ParseSemVer(NormalizeVersion(current));
        for (var i = 0; i < 3; i++)
        {
            if (a[i] != b[i]) return a[i] > b[i];
        }
        return false;
    }

    private static int[] ParseSemVer(string v)
    {
        var parts = v.Split(new[] { '.', '-', '+' }, StringSplitOptions.RemoveEmptyEntries);
        var nums = new int[3];
        for (var i = 0; i < Math.Min(3, parts.Length); i++)
            int.TryParse(parts[i], out nums[i]);
        return nums;
    }

    public static bool IsTrustedDownloadUrl(string? url)
    {
        if (string.IsNullOrWhiteSpace(url)) return false;
        if (!Uri.TryCreate(url, UriKind.Absolute, out var uri)) return false;
        return uri.Scheme.Equals("https", StringComparison.OrdinalIgnoreCase)
            && TrustedHosts.Contains(uri.Host);
    }

    public static ReleaseInfo? ParseGitHubReleaseJson(string json, string arch = "x64")
    {
        using var doc = JsonDocument.Parse(json);
        var root = doc.RootElement;
        var tag = root.TryGetProperty("tag_name", out var tagProp) ? tagProp.GetString() ?? "" : "";
        if (string.IsNullOrWhiteSpace(tag)) return null;

        var body = root.TryGetProperty("body", out var bodyProp) ? bodyProp.GetString() ?? "" : "";
        var htmlUrl = root.TryGetProperty("html_url", out var htmlProp) ? htmlProp.GetString() ?? "" : "";

        string? dlUrl = null;
        string? shaUrl = null;

        if (root.TryGetProperty("assets", out var assets) && assets.ValueKind == JsonValueKind.Array)
        {
            var list = new List<(string Name, string Url)>();
            foreach (var a in assets.EnumerateArray())
            {
                var name = a.TryGetProperty("name", out var np) ? np.GetString() ?? "" : "";
                var url = a.TryGetProperty("browser_download_url", out var up) ? up.GetString() ?? "" : "";
                if (!string.IsNullOrEmpty(name) && IsTrustedDownloadUrl(url))
                    list.Add((name, url));
            }

            var archLower = arch.ToLowerInvariant();
            var winAssets = list.Where(x =>
            {
                var n = x.Name.ToLowerInvariant();
                return (n.Contains("windows") || n.Contains("win")) && (n.EndsWith(".zip") || n.EndsWith(".exe"));
            }).ToList();

            var best = winAssets.FirstOrDefault(x => x.Name.ToLowerInvariant().Contains(archLower));
            if (string.IsNullOrEmpty(best.Url))
                best = winAssets.FirstOrDefault();

            if (!string.IsNullOrEmpty(best.Url))
            {
                dlUrl = best.Url;
                var shaName = best.Name + ".sha256";
                shaUrl = list.FirstOrDefault(x => x.Name.Equals(shaName, StringComparison.OrdinalIgnoreCase)).Url;
            }
        }

        return new ReleaseInfo(NormalizeVersion(tag), body, htmlUrl, dlUrl, shaUrl);
    }

    public static string? ParseSha256Hex(string text)
    {
        var token = text.Trim().Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries).FirstOrDefault();
        if (token == null || token.Length != 64) return null;
        foreach (var ch in token)
        {
            var ok = (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f') || (ch >= 'A' && ch <= 'F');
            if (!ok) return null;
        }
        return token.ToLowerInvariant();
    }

    public static string ComputeFileSha256Hex(string filePath)
    {
        using var fs = File.OpenRead(filePath);
        var hash = SHA256.HashData(fs);
        return Convert.ToHexString(hash).ToLowerInvariant();
    }
}
