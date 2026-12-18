using System.Globalization;

namespace iSnip.Core.L10n;

public enum AppLanguage
{
    System,
    ZhHans,
    En
}

public static class Strings
{
    private static readonly object LockObj = new();
    private static AppLanguage _current = AppLanguage.System;

    public static AppLanguage Current
    {
        get
        {
            lock (LockObj) return _current;
        }
        set
        {
            lock (LockObj) _current = value;
        }
    }

    public static bool IsEnglish(AppLanguage? lang = null)
    {
        var resolved = lang ?? Current;
        return resolved switch
        {
            AppLanguage.ZhHans => false,
            AppLanguage.En => true,
            _ => !CultureInfo.CurrentUICulture.Name.StartsWith("zh", StringComparison.OrdinalIgnoreCase)
        };
    }

    public static string Tr(string zh, string en, AppLanguage? lang = null)
        => IsEnglish(lang) ? en : zh;

    public static string LanguageTitle(AppLanguage target, AppLanguage? uiLang = null) => target switch
    {
        AppLanguage.System => Tr("跟随系统", "System", uiLang),
        AppLanguage.ZhHans => "简体中文",
        AppLanguage.En => "English",
        _ => "简体中文"
    };
}
