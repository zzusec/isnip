using System.Net.Http;
using System.Text;
using System.Text.Json;
using System.Windows.Automation;
using iSnip.Core.Models;

namespace iSnip.App.Services;

/// <summary>
/// Non-invasive selected-text reader via Windows UI Automation (never simulates Ctrl+C or mutates clipboard)
/// + zero-API-key free translation with local OpenAI-compatible/Ollama offline support.
/// </summary>
public static class TranslationService
{
    private static readonly HttpClient Http = new()
    {
        Timeout = TimeSpan.FromSeconds(12)
    };

    static TranslationService()
    {
        Http.DefaultRequestHeaders.UserAgent.ParseAdd("Mozilla/5.0 (Windows NT 10.0; Win64; x64) iSnip/0.3.22");
    }

    public static string? TryReadSelectedTextViaUia()
    {
        try
        {
            var focused = AutomationElement.FocusedElement;
            if (focused == null) return null;

            if (focused.TryGetCurrentPattern(TextPattern.Pattern, out var patObj) && patObj is TextPattern textPattern)
            {
                var ranges = textPattern.GetSelection();
                if (ranges != null && ranges.Length > 0)
                {
                    var text = string.Join(Environment.NewLine, ranges.Select(r => r.GetText(-1)).Where(s => !string.IsNullOrWhiteSpace(s)));
                    if (!string.IsNullOrWhiteSpace(text))
                        return text.Trim();
                }
            }
        }
        catch { }
        return null;
    }

    public static string DetectSmartTargetLanguage(string text, string preferredTarget)
    {
        var cjkCount = text.Count(c => c >= 0x4E00 && c <= 0x9FFF);
        var letterCount = text.Count(char.IsLetter);
        if (preferredTarget.StartsWith("zh", StringComparison.OrdinalIgnoreCase) && cjkCount > letterCount * 0.45)
            return "en";
        return string.IsNullOrWhiteSpace(preferredTarget) ? "zh-CN" : preferredTarget;
    }

    public static async Task<(string TranslatedText, string ProviderUsed)> TranslateAsync(
        string sourceText,
        AppConfig config,
        string? explicitTargetLang = null)
    {
        if (string.IsNullOrWhiteSpace(sourceText))
            return ("", "none");

        var target = explicitTargetLang ?? DetectSmartTargetLanguage(sourceText, config.TargetTranslateLanguage);

        if (config.TranslationProvider == TranslationProvider.LocalOpenAICompatible)
        {
            var local = await TranslateViaLocalOpenAiAsync(sourceText, target, config);
            return (local, $"Local ({config.LocalTranslateModel})");
        }

        if (config.TranslationProvider is TranslationProvider.BingFree or TranslationProvider.AutoFree)
        {
            try
            {
                var bing = await TranslateViaEdgeFreeAsync(sourceText, target);
                if (!string.IsNullOrWhiteSpace(bing))
                    return (bing, "Microsoft Edge");
            }
            catch { }
        }

        if (config.TranslationProvider is TranslationProvider.GoogleFree or TranslationProvider.AutoFree)
        {
            try
            {
                var google = await TranslateViaGoogleFreeAsync(sourceText, target);
                if (!string.IsNullOrWhiteSpace(google))
                    return (google, "Google Translate");
            }
            catch { }
        }

        throw new InvalidOperationException("Translation failed: check network or switch to local offline model in Settings.");
    }

    private static async Task<string> TranslateViaEdgeFreeAsync(string text, string targetLang)
    {
        var token = await Http.GetStringAsync("https://edge.microsoft.com/translate/auth");
        var to = targetLang.Equals("zh-CN", StringComparison.OrdinalIgnoreCase) ? "zh-Hans" : targetLang;
        var url = $"https://api-edge.cognitive.microsofttranslator.com/translate?from=&to={Uri.EscapeDataString(to)}&api-version=3.0&includeSentenceLength=false";

        using var req = new HttpRequestMessage(HttpMethod.Post, url);
        req.Headers.TryAddWithoutValidation("Authorization", $"Bearer {token.Trim()}");
        req.Content = new StringContent(JsonSerializer.Serialize(new[] { new { Text = text } }), Encoding.UTF8, "application/json");

        using var resp = await Http.SendAsync(req);
        resp.EnsureSuccessStatusCode();
        var body = await resp.Content.ReadAsStringAsync();
        using var doc = JsonDocument.Parse(body);
        return doc.RootElement[0].GetProperty("translations")[0].GetProperty("text").GetString() ?? "";
    }

    private static async Task<string> TranslateViaGoogleFreeAsync(string text, string targetLang)
    {
        var url = $"https://translate.googleapis.com/translate_a/single?client=gtx&sl=auto&tl={Uri.EscapeDataString(targetLang)}&dt=t&q={Uri.EscapeDataString(text)}";
        var body = await Http.GetStringAsync(url);
        using var doc = JsonDocument.Parse(body);
        var sb = new StringBuilder();
        foreach (var seg in doc.RootElement[0].EnumerateArray())
        {
            if (seg.GetArrayLength() > 0 && seg[0].ValueKind == JsonValueKind.String)
                sb.Append(seg[0].GetString());
        }
        return sb.ToString();
    }

    private static async Task<string> TranslateViaLocalOpenAiAsync(string text, string targetLang, AppConfig config)
    {
        var payload = new
        {
            model = config.LocalTranslateModel,
            temperature = 0.1,
            messages = new[]
            {
                new { role = "system", content = $"You are a precise translator. Translate the user text into {targetLang}. Output ONLY the translated text." },
                new { role = "user", content = text }
            }
        };
        using var content = new StringContent(JsonSerializer.Serialize(payload), Encoding.UTF8, "application/json");
        using var resp = await Http.PostAsync(config.LocalTranslateEndpoint, content);
        resp.EnsureSuccessStatusCode();
        var json = await resp.Content.ReadAsStringAsync();
        using var doc = JsonDocument.Parse(json);
        return doc.RootElement.GetProperty("choices")[0].GetProperty("message").GetProperty("content").GetString()?.Trim() ?? "";
    }
}
