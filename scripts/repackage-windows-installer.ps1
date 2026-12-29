# Repackages an upstream Flick Windows portable zip (Flick-Windows-x86_64.zip)
# into Flick's per-user Inno Setup 6.3+ GUI installer (.exe + .sha256).
#
# Compatible with both Windows PowerShell 5.1 and PowerShell 7 (pwsh).
#
# Usage:
#   scripts/repackage-windows-installer.ps1 -Version 0.1.4 `
#     -ZipUrl https://.../Flick-Windows-x86_64.zip `
#     -Sha256Url https://.../Flick-Windows-x86_64.zip.sha256 `
#     [-OutputDir target/package-windows] `
#     [-OutputAssetName Flick-Windows-x86_64-setup.exe] `
#     [-IsccPath ISCC.exe]
#
# Local/offline usage:
#   scripts/repackage-windows-installer.ps1 -Version 0.1.4 `
#     -LocalZipPath path\to\Flick-Windows-x86_64.zip `
#     -ExpectedSha256 <64-hex>
param(
    [string]$Version = "",
    [string]$ZipUrl = "",
    [string]$Sha256Url = "",
    [string]$LocalZipPath = "",
    [string]$ExpectedSha256 = "",
    [switch]$SkipChecksum,
    [string]$OutputDir = "target/package-windows",
    [string]$OutputAssetName = "Flick-Windows-x86_64-setup.exe",
    [string]$IsccPath = ""
)
$ErrorActionPreference = 'Stop'

# Ensure TLS 1.2 is enabled on Windows PowerShell 5.1.
try {
    [System.Net.ServicePointManager]::SecurityProtocol =
        [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
}
catch {
    # Ignore on runtimes where ServicePointManager TLS configuration is managed by the OS.
}

function Resolve-Iscc {
    param([string]$ExplicitPath)
    if ($ExplicitPath) {
        if (-not (Test-Path -LiteralPath $ExplicitPath)) {
            throw "Specified -IsccPath does not exist: $ExplicitPath"
        }
        return (Resolve-Path -LiteralPath $ExplicitPath).Path
    }
    $cmd = Get-Command iscc -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $candidates = @()
    if ($env:LOCALAPPDATA) { $candidates += (Join-Path $env:LOCALAPPDATA 'Programs\Inno Setup 6\ISCC.exe') }
    if (${env:ProgramFiles(x86)}) { $candidates += (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe') }
    if ($env:ProgramFiles) { $candidates += (Join-Path $env:ProgramFiles 'Inno Setup 6\ISCC.exe') }
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate)) { return $candidate }
    }
    throw 'Inno Setup 6.3+ compiler (ISCC.exe) was not found. Install Inno Setup 6.3+ or pass -IsccPath.'
}

function Invoke-DownloadWithRetry {
    param(
        [Parameter(Mandatory = $true)][string]$Uri,
        [Parameter(Mandatory = $true)][string]$OutFile,
        [int]$MaxAttempts = 3,
        [int]$DelaySeconds = 10
    )
    $prevProgress = $ProgressPreference
    $ProgressPreference = 'SilentlyContinue'
    try {
        for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
            try {
                Invoke-WebRequest -Uri $Uri -OutFile $OutFile -UseBasicParsing
                return
            }
            catch {
                if ($attempt -eq $MaxAttempts) {
                    throw "Failed to download $Uri after $MaxAttempts attempts: $($_.Exception.Message)"
                }
                Write-Warning "Download attempt $attempt of $MaxAttempts failed for ${Uri}: $($_.Exception.Message). Retrying in ${DelaySeconds}s..."
                Start-Sleep -Seconds $DelaySeconds
            }
        }
    }
    finally {
        $ProgressPreference = $prevProgress
    }
}

function Get-ExpectedHashFromFile {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string]$TargetFileName = ""
    )
    $raw = [System.IO.File]::ReadAllText($FilePath)
    if ($raw.Length -gt 0 -and $raw[0] -eq [char]0xFEFF) {
        $raw = $raw.Substring(1)
    }
    $lines = $raw -split "\r?\n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' }
    $firstMatchHash = $null
    foreach ($line in $lines) {
        if ($line -match '^([0-9a-fA-F]{64})(?:\s+\*?(.+))?$') {
            $hash = $Matches[1].ToLowerInvariant()
            $filePart = if ($Matches[2]) { $Matches[2].Trim() } else { "" }
            if ($TargetFileName -and $filePart) {
                $leaf = [System.IO.Path]::GetFileName(($filePart -replace '/', '\'))
                if ($leaf.Equals($TargetFileName, [StringComparison]::OrdinalIgnoreCase)) {
                    return $hash
                }
            }
            if (-not $firstMatchHash) {
                $firstMatchHash = $hash
            }
        }
    }
    if ($firstMatchHash) {
        return $firstMatchHash
    }
    throw "Could not parse a valid 64-character SHA-256 hash from $FilePath"
}

function Assert-HttpsUri {
    param(
        [Parameter(Mandatory = $true)][string]$Value,
        [Parameter(Mandatory = $true)][string]$ParameterName
    )
    $parsed = $null
    if (-not [System.Uri]::TryCreate($Value, [System.UriKind]::Absolute, [ref]$parsed) -or
        ($parsed.Scheme -ne [System.Uri]::UriSchemeHttps) -or
        [string]::IsNullOrWhiteSpace($parsed.Host)) {
        throw "Invalid $ParameterName (expected a valid https:// URL): $Value"
    }
    return $parsed
}

# Validate parameters
$Version = $Version.Trim()
if ([string]::IsNullOrWhiteSpace($Version)) {
    throw 'Parameter -Version is required and must be non-empty.'
}

$ZipUrl = $ZipUrl.Trim()
$Sha256Url = $Sha256Url.Trim()
$LocalZipPath = $LocalZipPath.Trim()
$ExpectedSha256 = $ExpectedSha256.Trim()
$OutputAssetName = $OutputAssetName.Trim()

$hasZipUrl = -not [string]::IsNullOrWhiteSpace($ZipUrl)
$hasLocalZip = -not [string]::IsNullOrWhiteSpace($LocalZipPath)
if ($hasZipUrl -eq $hasLocalZip) {
    throw 'Specify exactly one of -ZipUrl or -LocalZipPath.'
}

$zipUri = $null
if ($hasZipUrl) {
    $zipUri = Assert-HttpsUri -Value $ZipUrl -ParameterName '-ZipUrl'
}
if ($Sha256Url) {
    [void](Assert-HttpsUri -Value $Sha256Url -ParameterName '-Sha256Url')
}

if ($hasLocalZip) {
    if (-not (Test-Path -LiteralPath $LocalZipPath -PathType Leaf)) {
        throw "Local zip file not found: $LocalZipPath"
    }
    $LocalZipPath = (Resolve-Path -LiteralPath $LocalZipPath).Path
}

if ($ExpectedSha256) {
    if ($ExpectedSha256 -notmatch '^[0-9a-fA-F]{64}$') {
        throw "Invalid -ExpectedSha256 value (expected 64 hex characters): $ExpectedSha256"
    }
    $ExpectedSha256 = $ExpectedSha256.ToLowerInvariant()
}

if (-not $SkipChecksum -and -not $Sha256Url -and -not $ExpectedSha256) {
    throw 'Checksum verification is required. Provide -Sha256Url or -ExpectedSha256, or explicitly pass -SkipChecksum.'
}

if ([string]::IsNullOrWhiteSpace($OutputAssetName) -or
    ([System.IO.Path]::GetFileName($OutputAssetName) -ne $OutputAssetName) -or
    ($OutputAssetName.Length -le 4) -or
    (-not $OutputAssetName.EndsWith('.exe', [StringComparison]::OrdinalIgnoreCase))) {
    throw "Parameter -OutputAssetName must be a filename ending with .exe: $OutputAssetName"
}
$baseName = $OutputAssetName.Substring(0, $OutputAssetName.Length - 4)

$root = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
$iss = Join-Path $root 'packaging\windows\flick.iss'
if (-not (Test-Path -LiteralPath $iss -PathType Leaf)) {
    throw "Inno Setup script not found: $iss"
}

$iscc = Resolve-Iscc -ExplicitPath $IsccPath

New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null
$resolvedOutputDir = (Resolve-Path -LiteralPath $OutputDir).Path
$workDir = Join-Path $resolvedOutputDir ("work-repackage-" + [Guid]::NewGuid().ToString('N'))

try {
    New-Item -ItemType Directory -Force -Path $workDir | Out-Null

    if ($hasZipUrl) {
        $uriFileName = [System.IO.Path]::GetFileName($zipUri.AbsolutePath)
        if ([string]::IsNullOrWhiteSpace($uriFileName) -or $uriFileName -eq '.' -or $uriFileName -eq '..') {
            $uriFileName = 'Flick-Windows-x86_64.zip'
        }
        $zipPath = Join-Path $workDir 'upstream.zip'
        Write-Host "Downloading upstream archive from $ZipUrl"
        Invoke-DownloadWithRetry -Uri $ZipUrl -OutFile $zipPath
        $targetZipFileName = $uriFileName
    }
    else {
        $zipPath = $LocalZipPath
        $targetZipFileName = [System.IO.Path]::GetFileName($LocalZipPath)
    }

    if (-not $SkipChecksum) {
        $resolvedExpectedHash = $ExpectedSha256
        if ($Sha256Url) {
            $shaDownloadPath = Join-Path $workDir 'upstream.sha256'
            Write-Host "Downloading upstream SHA-256 from $Sha256Url"
            Invoke-DownloadWithRetry -Uri $Sha256Url -OutFile $shaDownloadPath
            $urlHash = Get-ExpectedHashFromFile -FilePath $shaDownloadPath -TargetFileName $targetZipFileName
            if ($resolvedExpectedHash -and ($resolvedExpectedHash -ne $urlHash)) {
                throw "Checksum mismatch between -ExpectedSha256 ($resolvedExpectedHash) and -Sha256Url ($urlHash)."
            }
            $resolvedExpectedHash = $urlHash
        }
        if (-not $resolvedExpectedHash) {
            throw 'Missing expected SHA-256 hash for verification.'
        }

        $actualHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $zipPath).Hash.ToLowerInvariant()
        if ($actualHash -ne $resolvedExpectedHash) {
            throw "SHA-256 verification failed for ${zipPath}: expected $resolvedExpectedHash, got $actualHash"
        }
        Write-Host "Verified SHA-256: $actualHash"
    }
    else {
        Write-Warning 'Skipping SHA-256 checksum verification (-SkipChecksum was specified).'
    }

    $extractDir = Join-Path $workDir 'extract'
    New-Item -ItemType Directory -Force -Path $extractDir | Out-Null
    Write-Host "Extracting archive to $extractDir"
    Expand-Archive -LiteralPath $zipPath -DestinationPath $extractDir -Force

    $flickExes = @(Get-ChildItem -LiteralPath $extractDir -Recurse -File -Filter 'flick.exe')
    if ($flickExes.Count -eq 0) {
        throw "No flick.exe found in extracted archive: $zipPath"
    }
    if ($flickExes.Count -gt 1) {
        $foundPaths = ($flickExes | ForEach-Object { $_.FullName }) -join ', '
        throw "Expected exactly one flick.exe in archive, found $($flickExes.Count): $foundPaths"
    }

    $stageDir = $flickExes[0].DirectoryName
    $libmpvPath = Join-Path $stageDir 'libmpv-2.dll'
    if (-not (Test-Path -LiteralPath $libmpvPath -PathType Leaf)) {
        throw "Expected libmpv-2.dll beside flick.exe in $stageDir"
    }

    $installerPath = Join-Path $resolvedOutputDir $OutputAssetName
    $shaFile = Join-Path $resolvedOutputDir "$OutputAssetName.sha256"
    Remove-Item -Force -LiteralPath $installerPath -ErrorAction SilentlyContinue
    Remove-Item -Force -LiteralPath $shaFile -ErrorAction SilentlyContinue

    Write-Host "Building installer $OutputAssetName (version $Version) with $iscc"
    & $iscc /Qp "/DAppVersion=$Version" "/DSourceDir=$stageDir" "/DOutputDir=$resolvedOutputDir" "/DOutputBaseFilename=$baseName" $iss
    if ($LASTEXITCODE -ne 0) {
        throw "Inno Setup compilation failed ($LASTEXITCODE)"
    }

    if (-not (Test-Path -LiteralPath $installerPath -PathType Leaf)) {
        throw "Expected installer was not created: $installerPath"
    }
    $installerInfo = Get-Item -LiteralPath $installerPath
    if ($installerInfo.Length -le 0) {
        throw "Produced installer is empty: $installerPath"
    }

    $outHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $installerPath).Hash.ToLowerInvariant()
    [System.IO.File]::WriteAllText($shaFile, "$outHash  $OutputAssetName`n", [System.Text.UTF8Encoding]::new($false))

    Write-Host "Built $installerPath ($($installerInfo.Length) bytes)"
    Write-Host "SHA-256 ($shaFile): $outHash"
}
finally {
    if (Test-Path -LiteralPath $workDir) {
        Remove-Item -Recurse -Force -LiteralPath $workDir -ErrorAction SilentlyContinue
    }
}
