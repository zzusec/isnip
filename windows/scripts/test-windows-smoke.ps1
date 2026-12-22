param(
    [Parameter(Mandatory = $true)]
    [string]$ExePath
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path $ExePath)) {
    throw "Executable not found: $ExePath"
}

$ResultFile = Join-Path $env:TEMP "isnip-smoke-result.txt"
if (Test-Path $ResultFile) { Remove-Item $ResultFile -Force }

$proc = Start-Process -FilePath $ExePath -ArgumentList "--smoke-test" -PassThru -Wait
if ($proc.ExitCode -ne 0) {
    if (Test-Path $ResultFile) { Get-Content $ResultFile }
    throw "Smoke test exited with code $($proc.ExitCode)"
}

if (-not (Test-Path $ResultFile)) {
    throw "Smoke test did not produce $ResultFile"
}

$content = Get-Content $ResultFile -Raw
Write-Host $content -ForegroundColor Green
if ($content -notmatch "\[PASS\] PngSmartCompressor:.*pngquant=True, oxipng=True") {
    Write-Warning "Note: Check pngquant/oxipng helper bundling in Helpers\ folder."
}

# Stand in for the tray instance without disturbing an already running copy.
$created = $false
$mutex = [Threading.Mutex]::new($false, 'Local\iSnipWindowsSingleInstance_v1', [ref]$created)
try {
    if ($created) {
        $signal = [Threading.EventWaitHandle]::new($false, 'AutoReset', 'Local\iSnipWindowsShowSettings_v1')
        try {
            $silent = Start-Process -FilePath $ExePath -ArgumentList '--minimized' -PassThru
            if (!$silent.WaitForExit(15000) -or $silent.ExitCode -ne 0 -or $signal.WaitOne(0)) {
                throw "Expected a silent exit on duplicate login launch"
            }
            $manual = Start-Process -FilePath $ExePath -PassThru
            if (!$manual.WaitForExit(15000) -or $manual.ExitCode -ne 0 -or !$signal.WaitOne(0)) {
                throw "Manual launch failed to activate the tray instance"
            }
            Write-Host "[PASS] Silent login and manual reopen" -ForegroundColor Green
        } finally { $signal.Dispose() }
    }
} finally { $mutex.Dispose() }
