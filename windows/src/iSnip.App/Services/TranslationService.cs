using System.Net.Http;
using System.Windows.Automation;
using iSnip.Core.Models;
using iSnip.Core.Ocr;

namespace iSnip.App.Services;

/// <summary>
/// Non-invasive selected-text reader via Windows UI Automation (never simulates Ctrl+C or mutates clipboard)
/// + consent-gated online translation (HTTPS POST body only) &amp; strict offline local OpenAI/Ollama support.
/// </summary>
public static class TranslationService
{
    private static readonly HttpClient DefaultHttp = CreateDefaultHttpClient();

    private static HttpClient CreateDefaultHttpClient()
    {
        var client = new HttpClient
        {
            Timeout = TimeSpan.FromSeconds(12)
        };
        client.DefaultRequestHeaders.UserAgent.ParseAdd("Mozilla/5.0 (Windows NT 10.0; Win64; x64) iSnip/0.3.23");
        return client;
    }

    public static string? TryReadSelectedTextViaUia()
    {
        try
        {
            var focused = AutomationElement.FocusedElement;
            if (focused == null || focused.Current.IsPassword)
                return null;

            if (focused.TryGetCurrentPattern(TextPattern.Pattern, out var patObj) && patObj is TextPattern textPattern)
            {
                var ranges = textPattern.GetSelection();
                if (ranges != null && ranges.Length > 0)
                {
                    var text = string.Join(
                        Environment.NewLine,
                        ranges.Select(r => r.GetText(SelectionTranslateMonitorService.MaxSelectionCharacters))
                              .Where(s => !string.IsNullOrWhiteSpace(s)));
                    if (!string.IsNullOrWhiteSpace(text))
                        return text.Trim();
                }
            }
        }
        catch { }
        return null;
    }

    public static string DetectSmartTargetLanguage(string text, string preferredTarget)
        => TranslationPrivacyPolicy.DetectSmartTargetLanguage(text, preferredTarget);

    public static Task<(string TranslatedText, string ProviderUsed)> TranslateAsync(
        string sourceText,
        AppConfig config,
        string? explicitTargetLang = null)
        => TranslationPrivacyPolicy.ExecuteWithClientAsync(DefaultHttp, sourceText, config, explicitTargetLang);

    public static Task<(string TranslatedText, string ProviderUsed)> TranslateWithClientAsync(
        HttpClient httpClient,
        string sourceText,
        AppConfig config,
        string? explicitTargetLang = null)
        => TranslationPrivacyPolicy.ExecuteWithClientAsync(httpClient, sourceText, config, explicitTargetLang);
}
