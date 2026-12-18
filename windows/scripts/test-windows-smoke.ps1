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
