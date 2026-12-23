param(
    [switch]$ForceRefresh = $false,
    [switch]$VerifyOnly = $false
)

$ErrorActionPreference = "Stop"

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$WinRoot = Split-Path -Parent $ScriptDir
$HelpersDir = Join-Path $WinRoot "Vendor\Helpers"
New-Item -ItemType Directory -Force -Path $HelpersDir | Out-Null

# Pinned vendor tool manifest: immutable versions, archive SHA-256, and extracted PE binary SHA-256.
# Any tampered cache file, wrong version, or interrupted download fails closed before execution.
$PinnedTools = @(
    @{
        Name          = "pngquant"
        ExeName       = "pngquant.exe"
        PinnedVersion = "2.18.0"
        VersionMatch  = "^2\.1[78]\."
        ArchiveUrl    = "https://pngquant.org/pngquant-windows.zip"
        ArchiveSha256 = "bd0257aeeccfe446a4cd764927e26f8af6051796f28abed104307284107b120d"
        BinarySha256  = "7aadad6a50aa5c40cfcb20f9478c92f6030360a3424bc262ce383dc1e97fb86a"
    },
    @{
        Name          = "oxipng"
        ExeName       = "oxipng.exe"
        PinnedVersion = "10.2.1"
        VersionMatch  = "10\.2\.1"
        ArchiveUrl    = "https://github.com/oxipng/oxipng/releases/download/v10.2.1/oxipng-10.2.1-x86_64-pc-windows-msvc.zip"
        ArchiveSha256 = "7e940f83ee46874b73f53031f96a15834cb70b220af27391fb06fe7b4dd798e1"
        BinarySha256  = "35ae3980ab831af64f4aecc98f69b81bfa146fa750a61d17ebbb12520128cbc8"
    }
)

function Get-LowerSha256([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Expected file does not exist: $Path"
    }
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Assert-Sha256Match([string]$Path, [string]$ExpectedHex, [string]$ContextLabel) {
    $actual = Get-LowerSha256 -Path $Path
    $expected = $ExpectedHex.ToLowerInvariant()
    if ($actual -ne $expected) {
        throw "Integrity check FAILED for $ContextLabel ($Path): expected SHA-256 $expected, got $actual"
    }
    return $actual
}

$TempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("isnip-vendor-" + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $TempDir | Out-Null

try {
    $idx = 0
    foreach ($tool in $PinnedTools) {
        $idx++
        $targetExe = Join-Path $HelpersDir $tool.ExeName

        if ((Test-Path -LiteralPath $targetExe -PathType Leaf) -and (-not $ForceRefresh)) {
            # Verify existing cached binary BEFORE trusting or executing it!
            $cachedSha = Assert-Sha256Match -Path $targetExe -ExpectedHex $tool.BinarySha256 -ContextLabel "cached $($tool.ExeName)"
            Write-Host "[$idx/$($PinnedTools.Count)] Verified cached $($tool.ExeName) (pinned $($tool.PinnedVersion), sha256=$cachedSha)" -ForegroundColor Green
        }
        else {
            if ($VerifyOnly) {
                throw "Missing required cached vendor binary in -VerifyOnly mode: $targetExe"
            }

            Write-Host "[$idx/$($PinnedTools.Count)] Downloading pinned $($tool.Name) $($tool.PinnedVersion) from $($tool.ArchiveUrl)..." -ForegroundColor Cyan
            $zipPath = Join-Path $TempDir "$($tool.Name)-$($tool.PinnedVersion).zip"
            Invoke-WebRequest -Uri $tool.ArchiveUrl -OutFile $zipPath -UseBasicParsing

            $zipSha = Assert-Sha256Match -Path $zipPath -ExpectedHex $tool.ArchiveSha256 -ContextLabel "downloaded $($tool.Name) archive"

            $extractDir = Join-Path $TempDir "$($tool.Name)-extract"
            Expand-Archive -LiteralPath $zipPath -DestinationPath $extractDir -Force

            $extractedExe = Get-ChildItem -LiteralPath $extractDir -Filter $tool.ExeName -Recurse -File | Select-Object -First 1
            if (-not $extractedExe) {
                throw "$($tool.ExeName) not found inside verified archive $($tool.ArchiveUrl)"
            }

            $exeSha = Assert-Sha256Match -Path $extractedExe.FullName -ExpectedHex $tool.BinarySha256 -ContextLabel "extracted $($tool.ExeName)"

            $stageExe = Join-Path $HelpersDir ".$($tool.ExeName).$([Guid]::NewGuid().ToString('N')).tmp"
            Copy-Item -LiteralPath $extractedExe.FullName -Destination $stageExe -Force
            Move-Item -LiteralPath $stageExe -Destination $targetExe -Force

            Write-Host "Installed verified $($tool.ExeName) (archive sha256=$zipSha, binary sha256=$exeSha)" -ForegroundColor Green
        }

        # Re-verify target hash immediately prior to execution
        $finalSha = Assert-Sha256Match -Path $targetExe -ExpectedHex $tool.BinarySha256 -ContextLabel "pre-exec $($tool.ExeName)"

        if (-not $VerifyOnly) {
            $verOutput = (& $targetExe --version 2>&1 | Out-String).Trim()
            if ($LASTEXITCODE -ne 0) {
                throw "$($tool.ExeName) --version exited with non-zero code $LASTEXITCODE"
            }
            if ($verOutput -notmatch $tool.VersionMatch) {
                throw "Unexpected $($tool.ExeName) version output '$verOutput' (expected pattern $($tool.VersionMatch))"
            }
            Write-Host "  Tool Ready: $($tool.ExeName) | version='$verOutput' | sha256=$finalSha" -ForegroundColor Gray
        }
    }
}
finally {
    Remove-Item -LiteralPath $TempDir -Recurse -Force -ErrorAction SilentlyContinue
}
