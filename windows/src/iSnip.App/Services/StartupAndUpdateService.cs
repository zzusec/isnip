using System.Diagnostics;
using System.Net.Http;
using System.Runtime.InteropServices;
using iSnip.Core.Models;
using iSnip.Core.Updates;
using Microsoft.Win32;

namespace iSnip.App.Services;

public static class StartupAndUpdateService
{
    private const string RunKeyPath = @"Software\Microsoft\Windows\CurrentVersion\Run";
    private const string AppValueName = "iSnip";

    private static readonly HttpClient Http = new() { Timeout = TimeSpan.FromSeconds(12) };

    static StartupAndUpdateService()
    {
        Http.DefaultRequestHeaders.UserAgent.ParseAdd($"iSnip/{AppConfig.CurrentVersion} (Windows)");
    }

    public static void SetLaunchAtLogin(bool enabled)
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(RunKeyPath, writable: true);
            if (key == null) return;
            if (enabled)
            {
                var exe = Process.GetCurrentProcess().MainModule?.FileName;
                if (!string.IsNullOrEmpty(exe))
                    key.SetValue(AppValueName, $"\"{exe}\" --minimized");
            }
            else
            {
                key.DeleteValue(AppValueName, throwOnMissingValue: false);
            }
        }
        catch { }
    }

    public static async Task<ReleaseInfo?> CheckForUpdatesAsync()
    {
        try
        {
            var url = $"https://api.github.com/repos/{AppConfig.UpdateRepository}/releases/latest";
            var json = await Http.GetStringAsync(url);
            var arch = RuntimeInformation.ProcessArchitecture == Architecture.Arm64 ? "arm64" : "x64";
            var info = OtaUpdateChecker.ParseGitHubReleaseJson(json, arch);
            if (info != null && OtaUpdateChecker.IsNewerVersion(info.Version, AppConfig.CurrentVersion))
                return info;
        }
        catch { }
        return null;
    }

    public static void OpenUrl(string url)
    {
        if (string.IsNullOrWhiteSpace(url)) return;
        try
        {
            Process.Start(new ProcessStartInfo(url) { UseShellExecute = true });
        }
        catch { }
    }
}
