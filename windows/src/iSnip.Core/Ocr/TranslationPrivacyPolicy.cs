using System.Net.Http;
using System.Text;
using System.Text.Json;
using iSnip.Core.L10n;
using iSnip.Core.Models;

namespace iSnip.Core.Ocr;

public sealed class OnlineTranslationConsentRequiredException : InvalidOperationException
{
    public OnlineTranslationConsentRequiredException()
        : base(Strings.Tr(
            "在线翻译需要先确认数据发送告知，或在设置中切换为本地离线模型。",
            "Online translation requires prior data-sharing consent, or switching to a local offline model."))
    {
    }
}

/// <summary>
/// Pure translation routing, consent, and HTTP transport policy:
/// - Local mode NEVER falls back to cloud vendors.
/// - Online mode requires explicit user consent before sending any request.
/// - Cross-vendor fallback (e.g. Microsoft -> Google) only happens when <see cref="AppConfig.AllowTranslationProviderFallback"/> is true.
/// - Google Translate requests send text in HTTPS POST form body rather than URL query parameters.
/// </summary>
public static class TranslationPrivacyPolicy
{
    public static bool IsOnlineProvider(TranslationProvider provider)
        => provider != TranslationProvider.LocalOpenAICompatible;

    public static bool RequiresOnlineConsent(AppConfig config)
        => IsOnlineProvider(config.TranslationProvider) && !config.OnlineTranslationConsentGranted;

    public static string DetectSmartTargetLanguage(string text, string preferredTarget)
    {
        var cjkCount = text.Count(c => c >= 0x4E00 && c <= 0x9FFF);
        var letterCount = text.Count(char.IsLetter);
        if (preferredTarget.StartsWith("zh", StringComparison.OrdinalIgnoreCase) && cjkCount > letterCount * 0.45)
            return "en";
        return string.IsNullOrWhiteSpace(preferredTarget) ? "zh-CN" : preferredTarget;
    }

    public static IReadOnlyList<TranslationProvider> ResolveProviderChain(AppConfig config)
    {
        return config.TranslationProvider switch
        {
            TranslationProvider.LocalOpenAICompatible => [TranslationProvider.LocalOpenAICompatible],
            TranslationProvider.BingFree => config.AllowTranslationProviderFallback
                ? [TranslationProvider.BingFree, TranslationProvider.GoogleFree]
                : [TranslationProvider.BingFree],
            TranslationProvider.GoogleFree => config.AllowTranslationProviderFallback
                ? [TranslationProvider.GoogleFree, TranslationProvider.BingFree]
                : [TranslationProvider.GoogleFree],
            TranslationProvider.AutoFree => config.AllowTranslationProviderFallback
                ? [TranslationProvider.BingFree, TranslationProvider.GoogleFree]
                : [TranslationProvider.BingFree],
            _ => [TranslationProvider.LocalOpenAICompatible]
        };
    }

    public static (Uri Endpoint, IReadOnlyList<KeyValuePair<string, string>> FormBody) BuildGooglePostRequest(
        string targetLang,
        string sourceText)
    {
        var uri = new Uri(
            $"https://translate.googleapis.com/translate_a/single?client=dict-chrome-ex&sl=auto&tl={Uri.EscapeDataString(targetLang)}&dt=t");
        var form = new KeyValuePair<string, string>[]
        {
            new("q", sourceText)
        };
        return (uri, form);
    }

    public static string DescribeActiveDataFlow(AppConfig config)
    {
        if (!IsOnlineProvider(config.TranslationProvider))
        {
            return Strings.Tr(
                $"本地离线模式：仅将待译文本发往本机/内网端点 ({config.LocalTranslateEndpoint})，绝不回退至外部云服务。",
                $"Local offline mode: text is sent only to {config.LocalTranslateEndpoint} with zero external fallback.");
        }

        var primary = config.TranslationProvider switch
        {
            TranslationProvider.GoogleFree => "Google Translate (translate.googleapis.com)",
            _ => "Microsoft Translator (api-edge.cognitive.microsofttranslator.com)"
        };

        if (config.AllowTranslationProviderFallback)
        {
            var backup = config.TranslationProvider == TranslationProvider.GoogleFree
                ? "Microsoft Translator"
                : "Google Translate";
            return Strings.Tr(
                $"在线模式：待译文本通过 HTTPS POST 正文发往 {primary}；若失败将回退发往 {backup}。",
                $"Online mode: text is sent via HTTPS POST body to {primary}, falling back to {backup} on failure.");
        }

        return Strings.Tr(
            $"在线模式：待译文本仅通过 HTTPS POST 正文发往 {primary}（已关闭跨服务商回退）。",
            $"Online mode: text is sent via HTTPS POST body only to {primary} (cross-vendor fallback disabled).");
    }

    public static async Task<(string TranslatedText, string ProviderUsed)> ExecuteWithClientAsync(
        HttpClient httpClient,
        string sourceText,
        AppConfig config,
        string? explicitTargetLang = null)
    {
        ArgumentNullException.ThrowIfNull(httpClient);
        ArgumentNullException.ThrowIfNull(config);

        if (string.IsNullOrWhiteSpace(sourceText))
            return ("", "none");

        if (RequiresOnlineConsent(config))
            throw new OnlineTranslationConsentRequiredException();

        var target = explicitTargetLang ?? DetectSmartTargetLanguage(sourceText, config.TargetTranslateLanguage);
        var chain = ResolveProviderChain(config);

        Exception? lastErr = null;
        foreach (var provider in chain)
        {
            try
            {
                switch (provider)
                {
                    case TranslationProvider.LocalOpenAICompatible:
                    {
                        var local = await TranslateViaLocalOpenAiAsync(httpClient, sourceText, target, config);
                        return (local, $"Local ({config.LocalTranslateModel})");
                    }
                    case TranslationProvider.BingFree:
                    {
                        var bing = await TranslateViaEdgeFreeAsync(httpClient, sourceText, target);
                        if (!string.IsNullOrWhiteSpace(bing))
                            return (bing, "Microsoft Translator");
                        break;
                    }
                    case TranslationProvider.GoogleFree:
                    {
                        var google = await TranslateViaGoogleFreePostAsync(httpClient, sourceText, target);
                        if (!string.IsNullOrWhiteSpace(google))
                            return (google, "Google Translate");
                        break;
                    }
                }
            }
            catch (Exception ex)
            {
                lastErr = ex;
                if (provider == TranslationProvider.LocalOpenAICompatible)
                {
                    // Local offline mode NEVER falls back to external cloud services!
                    throw new InvalidOperationException(
                        Strings.Tr(
                            $"本地离线翻译请求失败（未向任何外部服务回退）：{ex.Message}",
                            $"Local offline translation failed (no external fallback attempted): {ex.Message}"),
                        ex);
                }
            }
        }

        throw new InvalidOperationException(
            Strings.Tr(
                $"在线翻译失败{(lastErr != null ? $"：{lastErr.Message}" : "")}。可检查网络，或在设置中开启备用服务商回退 / 切换本地模型。",
                $"Online translation failed{(lastErr != null ? $": {lastErr.Message}" : "")}. Check network or switch provider/local model in Settings."),
            lastErr);
    }

    private static async Task<string> TranslateViaEdgeFreeAsync(HttpClient httpClient, string text, string targetLang)
    {
        var token = await httpClient.GetStringAsync("https://edge.microsoft.com/translate/auth");
        var to = targetLang.Equals("zh-CN", StringComparison.OrdinalIgnoreCase) ? "zh-Hans" : targetLang;
        var url = $"https://api-edge.cognitive.microsofttranslator.com/translate?from=&to={Uri.EscapeDataString(to)}&api-version=3.0&includeSentenceLength=false";

        using var req = new HttpRequestMessage(HttpMethod.Post, url);
        req.Headers.TryAddWithoutValidation("Authorization", $"Bearer {token.Trim()}");
        req.Content = new StringContent(JsonSerializer.Serialize(new[] { new { Text = text } }), Encoding.UTF8, "application/json");

        using var resp = await httpClient.SendAsync(req);
        resp.EnsureSuccessStatusCode();
        var body = await resp.Content.ReadAsStringAsync();
        using var doc = JsonDocument.Parse(body);
        return doc.RootElement[0].GetProperty("translations")[0].GetProperty("text").GetString() ?? "";
    }

    private static async Task<string> TranslateViaGoogleFreePostAsync(HttpClient httpClient, string text, string targetLang)
    {
        var (endpoint, formFields) = BuildGooglePostRequest(targetLang, text);
        using var req = new HttpRequestMessage(HttpMethod.Post, endpoint)
        {
            Content = new FormUrlEncodedContent(formFields)
        };
        using var resp = await httpClient.SendAsync(req);
        resp.EnsureSuccessStatusCode();
        var body = await resp.Content.ReadAsStringAsync();
        using var doc = JsonDocument.Parse(body);
        var root = doc.RootElement;
        if (root.ValueKind != JsonValueKind.Array || root.GetArrayLength() == 0)
            return "";

        var first = root[0];
        if (first.ValueKind == JsonValueKind.String)
            return first.GetString() ?? "";

        var sb = new StringBuilder();
        foreach (var seg in first.EnumerateArray())
        {
            if (seg.ValueKind == JsonValueKind.String)
                sb.Append(seg.GetString());
            else if (seg.ValueKind == JsonValueKind.Array && seg.GetArrayLength() > 0 && seg[0].ValueKind == JsonValueKind.String)
                sb.Append(seg[0].GetString());
        }
        return sb.ToString();
    }

    private static async Task<string> TranslateViaLocalOpenAiAsync(HttpClient httpClient, string text, string targetLang, AppConfig config)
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
        using var resp = await httpClient.PostAsync(config.LocalTranslateEndpoint, content);
        resp.EnsureSuccessStatusCode();
        var json = await resp.Content.ReadAsStringAsync();
        using var doc = JsonDocument.Parse(json);
        return doc.RootElement.GetProperty("choices")[0].GetProperty("message").GetProperty("content").GetString()?.Trim() ?? "";
    }
}
