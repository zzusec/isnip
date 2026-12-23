using System.Text.Json;
using System.Text.Json.Serialization;
using iSnip.Core.L10n;

namespace iSnip.Core.Models;

public enum AnnotationTool
{
    Rect = 0,
    Arrow = 1,
    Text = 2,
    Highlight = 3,
    Blur = 4,
    Glow = 5,
    Number = 6,
    Line = 7,
    Ellipse = 8,
    Freehand = 9
}

public enum ExportImageFormat
{
    Png,
    Jpeg,
    Webp
}

public enum PngCompressionQualityPreset
{
    VisuallyLossless,
    Balanced,
    HighCompression
}

public enum RecordingFormat
{
    Mp4,
    Gif
}

public enum RecordingQuality
{
    Standard,
    High
}

public enum LongshotSpeed
{
    Slow,
    Normal,
    Fast
}

public enum OcrLanguageOption
{
    Auto,
    ZhHans,
    ZhHant,
    English,
    Japanese,
    Korean
}

public enum TranslationProvider
{
    AutoFree,
    BingFree,
    GoogleFree,
    LocalOpenAICompatible
}

[Flags]
public enum WinHotkeyModifiers
{
    None = 0,
    Alt = 1,
    Control = 2,
    Shift = 4,
    Win = 8
}

public sealed record HotkeyBinding(int VirtualKey, WinHotkeyModifiers Modifiers)
{
    public static readonly HotkeyBinding Unbound = new(0, WinHotkeyModifiers.None);
    [JsonIgnore] public bool IsUnbound => VirtualKey == 0;

    public string FormatDisplay(AppLanguage? lang = null)
    {
        if (IsUnbound) return Strings.Tr("未设置", "Not Set", lang);
        var parts = new List<string>(4);
        if (Modifiers.HasFlag(WinHotkeyModifiers.Control)) parts.Add("Ctrl");
        if (Modifiers.HasFlag(WinHotkeyModifiers.Alt)) parts.Add("Alt");
        if (Modifiers.HasFlag(WinHotkeyModifiers.Shift)) parts.Add("Shift");
        if (Modifiers.HasFlag(WinHotkeyModifiers.Win)) parts.Add("Win");
        parts.Add(VirtualKeyName(VirtualKey));
        return string.Join("+", parts);
    }

    public static string VirtualKeyName(int vk) => vk switch
    {
        >= 0x41 and <= 0x5A => ((char)vk).ToString(),
        >= 0x30 and <= 0x39 => ((char)vk).ToString(),
        >= 0x70 and <= 0x7B => $"F{vk - 0x6F}",
        0x20 => "Space",
        0x0D => "Enter",
        0x1B => "Esc",
        0x09 => "Tab",
        0x2C => "PrtSc",
        _ => $"VK_{vk:X2}"
    };
}

public sealed class HotkeyConfig
{
    // Windows 11 零冲突默认热键（避免占用系统 Ctrl+A/S/V/F）
    public HotkeyBinding Screenshot { get; set; } = new(0x41, WinHotkeyModifiers.Alt);           // Alt+A
    public HotkeyBinding WindowCapture { get; set; } = new(0x53, WinHotkeyModifiers.Alt);        // Alt+S
    public HotkeyBinding LongshotCapture { get; set; } = new(0x44, WinHotkeyModifiers.Alt);      // Alt+D
    public HotkeyBinding RecordCapture { get; set; } = new(0x56, WinHotkeyModifiers.Alt);        // Alt+V
    public HotkeyBinding OcrCapture { get; set; } = new(0x46, WinHotkeyModifiers.Alt);           // Alt+F
    public HotkeyBinding TranslateSelection { get; set; } = new(0x44, WinHotkeyModifiers.Control | WinHotkeyModifiers.Alt); // Ctrl+Alt+D
    public HotkeyBinding TranslateCapture { get; set; } = new(0x53, WinHotkeyModifiers.Control | WinHotkeyModifiers.Alt);   // Ctrl+Alt+S
    public HotkeyBinding PinClipboard { get; set; } = new(0x72, WinHotkeyModifiers.None);        // F3
    public HotkeyBinding PinBorderToggle { get; set; } = new(0x72, WinHotkeyModifiers.Control);  // Ctrl+F3
}

public enum AppThemeMode
{
    FollowSystem,
    Light,
    Dark
}

public sealed class AppConfig
{
    public const string CurrentVersion = "0.3.23";
    public const string UpdateRepository = "zzusec/isnip";

    public AppLanguage Language { get; set; } = AppLanguage.System;
    public AppThemeMode ThemeMode { get; set; } = AppThemeMode.FollowSystem;
    public bool LaunchAtLogin { get; set; } = false;
    public bool AutoCheckUpdates { get; set; } = true;
    public bool ShowToastNotifications { get; set; } = true;

    // Output & Compression
    public string DefaultSaveDirectory { get; set; } = "";
    public ExportImageFormat DefaultExportFormat { get; set; } = ExportImageFormat.Png;
    public bool EnableSmartPngCompression { get; set; } = true;
    public PngCompressionQualityPreset PngCompressionPreset { get; set; } = PngCompressionQualityPreset.VisuallyLossless;
    public int JpegQuality { get; set; } = 92;

    // Annotation defaults
    public AnnotationTool LastTool { get; set; } = AnnotationTool.Rect;
    public int SelectedColorIndex { get; set; } = 1; // Red
    public List<RgbaColor> Swatches { get; set; } = [.. ColorPalette.DefaultSwatches];
    public double StrokeWidth { get; set; } = 3.0;
    public double CornerRadius { get; set; } = 4.0;
    public double FontSize { get; set; } = 18.0;
    public int BlurRadius { get; set; } = 14;
    public bool FillShape { get; set; } = false;
    public HashSet<string> HiddenToolbarSlots { get; set; } = [];

    // Longshot
    public LongshotSpeed LongshotSpeed { get; set; } = LongshotSpeed.Normal;
    public bool LongshotAutoStopOnBottom { get; set; } = true;

    // Recording
    public RecordingFormat RecordingFormat { get; set; } = RecordingFormat.Mp4;
    public RecordingQuality RecordingQuality { get; set; } = RecordingQuality.High;
    public int RecordingFps { get; set; } = 30;
    public bool RecordSystemAudio { get; set; } = true;
    public bool RecordMicrophone { get; set; } = false;
    public bool RecordShowCursor { get; set; } = true;
    public bool RecordMouseClickRipple { get; set; } = true;
    public bool RecordCountdown3s { get; set; } = false;

    // OCR & Translation
    public OcrLanguageOption OcrLanguage { get; set; } = OcrLanguageOption.Auto;
    public bool OcrMergeParagraphLines { get; set; } = true;
    public bool ShowSelectionTranslateButton { get; set; } = false;
    public string TargetTranslateLanguage { get; set; } = "zh-CN";
    public TranslationProvider TranslationProvider { get; set; } = TranslationProvider.AutoFree;
    public bool OnlineTranslationConsentGranted { get; set; } = false;
    public bool AllowTranslationProviderFallback { get; set; } = false;
    public string LocalTranslateEndpoint { get; set; } = "http://127.0.0.1:11434/v1/chat/completions";
    public string LocalTranslateModel { get; set; } = "qwen2.5:3b";

    // Hotkeys
    public HotkeyConfig Hotkeys { get; set; } = new();

    public bool ShouldDisplayToast(bool forceShow = false) => forceShow || ShowToastNotifications;

    public string ResolveSaveDirectory()
    {
        if (!string.IsNullOrWhiteSpace(DefaultSaveDirectory) && Directory.Exists(DefaultSaveDirectory))
            return DefaultSaveDirectory;

        var userProfile = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        var downloads = Path.Combine(userProfile, "Downloads");
        if (Directory.Exists(downloads)) return downloads;
        return Environment.GetFolderPath(Environment.SpecialFolder.MyPictures);
    }

    public bool IsToolbarSlotVisible(string key) => !HiddenToolbarSlots.Contains(key);

    public static string GetConfigPath()
    {
        var dir = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),
            "iSnip");
        Directory.CreateDirectory(dir);
        return Path.Combine(dir, "config.json");
    }

    private static readonly JsonSerializerOptions JsonOpts = new()
    {
        WriteIndented = true,
        Converters = { new JsonStringEnumConverter() }
    };

    public static AppConfig Load(string? path = null)
    {
        var file = path ?? GetConfigPath();
        try
        {
            if (File.Exists(file))
            {
                var json = File.ReadAllText(file);
                var cfg = JsonSerializer.Deserialize<AppConfig>(json, JsonOpts);
                if (cfg != null)
                {
                    if (cfg.Swatches == null || cfg.Swatches.Count < ColorPalette.SwatchCount)
                        cfg.Swatches = [.. ColorPalette.DefaultSwatches];
                    cfg.Hotkeys ??= new HotkeyConfig();
                    cfg.HiddenToolbarSlots ??= [];
                    Strings.Current = cfg.Language;
                    return cfg;
                }
            }
        }
        catch
        {
            // Fall back to defaults on corrupted config
        }
        var fresh = new AppConfig();
        Strings.Current = fresh.Language;
        return fresh;
    }

    public void Save(string? path = null)
    {
        var file = path ?? GetConfigPath();
        Directory.CreateDirectory(Path.GetDirectoryName(file)!);
        var tmp = file + ".tmp";
        File.WriteAllText(tmp, JsonSerializer.Serialize(this, JsonOpts));
        File.Move(tmp, file, overwrite: true);
    }
}

public static class PngPresetExtensions
{
    public static string? QualityArgument(this PngCompressionQualityPreset preset) => preset switch
    {
        PngCompressionQualityPreset.VisuallyLossless => "82-98",
        PngCompressionQualityPreset.Balanced => "65-85",
        PngCompressionQualityPreset.HighCompression => "45-70",
        _ => "82-98"
    };

    public static string DisplayName(this PngCompressionQualityPreset preset, AppLanguage? lang = null) => preset switch
    {
        PngCompressionQualityPreset.VisuallyLossless => Strings.Tr("视觉无损", "Visually Lossless", lang),
        PngCompressionQualityPreset.Balanced => Strings.Tr("均衡", "Balanced", lang),
        PngCompressionQualityPreset.HighCompression => Strings.Tr("高压缩", "High Compression", lang),
        _ => "Visually Lossless"
    };

    public static string DisplayName(this AnnotationTool tool, AppLanguage? lang = null) => tool switch
    {
        AnnotationTool.Rect => Strings.Tr("矩形", "Rectangle", lang),
        AnnotationTool.Arrow => Strings.Tr("箭头", "Arrow", lang),
        AnnotationTool.Text => Strings.Tr("文本", "Text", lang),
        AnnotationTool.Highlight => Strings.Tr("荧光笔", "Highlighter", lang),
        AnnotationTool.Blur => Strings.Tr("模糊", "Blur", lang),
        AnnotationTool.Glow => Strings.Tr("聚光灯", "Spotlight", lang),
        AnnotationTool.Number => Strings.Tr("序号", "Counter", lang),
        AnnotationTool.Line => Strings.Tr("直线", "Line", lang),
        AnnotationTool.Ellipse => Strings.Tr("椭圆", "Ellipse", lang),
        AnnotationTool.Freehand => Strings.Tr("画笔", "Freehand", lang),
        _ => tool.ToString()
    };
}
