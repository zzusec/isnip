$ErrorActionPreference = "Stop"

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$WinRoot = Split-Path -Parent $ScriptDir
$HelpersDir = Join-Path $WinRoot "Vendor\Helpers"
New-Item -ItemType Directory -Force -Path $HelpersDir | Out-Null

$TempDir = Join-Path $env:TEMP ("isnip-vendor-" + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $TempDir | Out-Null

try {
    # 1. Fetch official open-source pngquant for Windows
    $pqTarget = Join-Path $HelpersDir "pngquant.exe"
    if (-not (Test-Path $pqTarget)) {
        Write-Host "[1/2] Downloading pngquant for Windows (official pngquant.org)..." -ForegroundColor Cyan
        $pqZip = Join-Path $TempDir "pngquant-windows.zip"
        Invoke-WebRequest -Uri "https://pngquant.org/pngquant-windows.zip" -OutFile $pqZip -UseBasicParsing
        $pqExtract = Join-Path $TempDir "pngquant"
        Expand-Archive -Path $pqZip -DestinationPath $pqExtract -Force
        $pqExe = Get-ChildItem -Path $pqExtract -Filter "pngquant.exe" -Recurse | Select-Object -First 1
        if (-not $pqExe) { throw "pngquant.exe not found in downloaded archive" }
        Copy-Item $pqExe.FullName $pqTarget -Force
        Write-Host "Installed: $pqTarget" -ForegroundColor Green
    } else {
        Write-Host "[1/2] pngquant.exe already present." -ForegroundColor Green
    }

    # 2. Fetch official open-source oxipng x86_64 Windows release from GitHub
    $oxiTarget = Join-Path $HelpersDir "oxipng.exe"
    if (-not (Test-Path $oxiTarget)) {
        Write-Host "[2/2] Downloading oxipng for Windows (GitHub shssoichiro/oxipng)..." -ForegroundColor Cyan
        $release = Invoke-RestMethod -Uri "https://api.github.com/repos/shssoichiro/oxipng/releases/latest" -Headers @{ "User-Agent" = "iSnip-Builder" }
        $asset = $release.assets | Where-Object { $_.name -match "x86_64-pc-windows-msvc\.zip$" } | Select-Object -First 1
        if (-not $asset) { throw "Could not find Windows x86_64 oxipng release asset" }
        $oxiZip = Join-Path $TempDir $asset.name
        Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $oxiZip -UseBasicParsing
        $oxiExtract = Join-Path $TempDir "oxipng"
        Expand-Archive -Path $oxiZip -DestinationPath $oxiExtract -Force
        $oxiExe = Get-ChildItem -Path $oxiExtract -Filter "oxipng.exe" -Recurse | Select-Object -First 1
        if (-not $oxiExe) { throw "oxipng.exe not found in downloaded archive" }
        Copy-Item $oxiExe.FullName $oxiTarget -Force
        Write-Host "Installed: $oxiTarget" -ForegroundColor Green
    } else {
        Write-Host "[2/2] oxipng.exe already present." -ForegroundColor Green
    }

    & $pqTarget --version
    & $oxiTarget --version
}
finally {
    Remove-Item -Path $TempDir -Recurse -Force -ErrorAction SilentlyContinue
}
