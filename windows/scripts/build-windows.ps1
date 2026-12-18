param(
    [string]$Runtime = "win-x64",
    [switch]$SelfContained = $true,
    [switch]$SkipTests = $false
)

$ErrorActionPreference = "Stop"

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$WinRoot = Split-Path -Parent $ScriptDir
$DistDir = Join-Path $WinRoot "dist"
$PublishDir = Join-Path $DistDir "iSnip-$Runtime"
$SlnPath = Join-Path $WinRoot "iSnip.sln"
$AppProj = Join-Path $WinRoot "src\iSnip.App\iSnip.App.csproj"
$TestProj = Join-Path $WinRoot "tests\iSnip.Core.Tests\iSnip.Core.Tests.csproj"

# Ensure pngquant.exe and oxipng.exe are bundled
& (Join-Path $ScriptDir "fetch-vendor-tools.ps1")

if (-not $SkipTests) {
    Write-Host "[1/4] Running iSnip.Core unit tests..." -ForegroundColor Cyan
    dotnet test $TestProj -c Release --nologo
    if ($LASTEXITCODE -ne 0) { throw "Unit tests failed" }
}

Write-Host "[2/4] Publishing single-file Windows 11 Release ($Runtime)..." -ForegroundColor Cyan
if (Test-Path $PublishDir) { Remove-Item $PublishDir -Recurse -Force }
$scFlag = if ($SelfContained) { "true" } else { "false" }

dotnet publish $AppProj `
    -c Release `
    -r $Runtime `
    --self-contained $scFlag `
    -p:PublishSingleFile=true `
    -p:IncludeNativeLibrariesForSelfExtract=true `
    -p:IncludeAllContentForSelfExtract=true `
    -p:DebugType=none `
    -p:DebugSymbols=false `
    -o $PublishDir `
    --nologo
if ($LASTEXITCODE -ne 0) { throw "dotnet publish failed" }

# Ensure Helpers sit right next to iSnip.exe for instant discovery
$OutHelpers = Join-Path $PublishDir "Helpers"
New-Item -ItemType Directory -Force -Path $OutHelpers | Out-Null
Copy-Item (Join-Path $WinRoot "Vendor\Helpers\*.exe") $OutHelpers -Force -ErrorAction SilentlyContinue

Write-Host "[3/4] Running Windows 11 live smoke test..." -ForegroundColor Cyan
$ExePath = Join-Path $PublishDir "iSnip.exe"
& (Join-Path $ScriptDir "test-windows-smoke.ps1") -ExePath $ExePath

Write-Host "[4/4] Packaging portable ZIP + SHA-256..." -ForegroundColor Cyan
$Version = ([xml](Get-Content (Join-Path $WinRoot "Directory.Build.props"))).Project.PropertyGroup.Version
$ArchTag = if ($Runtime -eq "win-arm64") { "arm64" } else { "x64" }
$ZipName = "isnip-windows-$ArchTag-v$Version.zip"
$ZipPath = Join-Path $DistDir $ZipName
if (Test-Path $ZipPath) { Remove-Item $ZipPath -Force }
Compress-Archive -Path (Join-Path $PublishDir "*") -DestinationPath $ZipPath -CompressionLevel Optimal

$Hash = (Get-FileHash -Path $ZipPath -Algorithm SHA256).Hash.ToLowerInvariant()
Set-Content -Path ($ZipPath + ".sha256") -Value "$Hash  $ZipName" -Encoding ascii

Write-Host ""
Write-Host "BUILD & PACKAGE COMPLETE" -ForegroundColor Green
Write-Host "  EXE    : $ExePath" -ForegroundColor Green
Write-Host "  ZIP    : $ZipPath" -ForegroundColor Green
Write-Host "  SHA256 : $Hash" -ForegroundColor Green
