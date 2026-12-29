# Local verification for Windows installer packaging assets:
#   1. PowerShell AST syntax check on scripts/package-windows.ps1 and this script.
#   2. Structural ICO validation on packaging/windows/flick.ico.
#   3. Inno Setup 6.3+ dummy-staging compile of packaging/windows/flick.iss.
#   4. Stale Windows zip reference check on GitHub Actions workflows.
param(
    [string]$IsccPath = ""
)
$ErrorActionPreference = 'Stop'

$root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path

function Resolve-Iscc {
    param([string]$ExplicitPath)
    if ($ExplicitPath) {
        if (-not (Test-Path $ExplicitPath)) {
            throw "Specified -IsccPath does not exist: $ExplicitPath"
        }
        return (Resolve-Path $ExplicitPath).Path
    }
    $cmd = Get-Command iscc -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA 'Programs\Inno Setup 6\ISCC.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe'),
        (Join-Path $env:ProgramFiles 'Inno Setup 6\ISCC.exe')
    )
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path $candidate)) { return $candidate }
    }
    throw 'Inno Setup 6.3+ compiler (ISCC.exe) was not found. Install Inno Setup 6.3+ or pass -IsccPath.'
}

# 1. PowerShell AST syntax check
Write-Host 'Checking PowerShell syntax...'
$scriptsToParse = @(
    (Join-Path $root 'scripts\package-windows.ps1'),
    (Join-Path $root 'packaging\windows\test-package-script.ps1')
)
foreach ($scriptPath in $scriptsToParse) {
    $errors = $null
    [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$null, [ref]$errors) | Out-Null
    if ($errors -and $errors.Count -gt 0) {
        $details = ($errors | Out-String)
        throw "PowerShell syntax error(s) in ${scriptPath}:`n$details"
    }
}
Write-Host '  PowerShell AST syntax OK.'

# 2. Structural ICO validation
Write-Host 'Validating packaging/windows/flick.ico...'
$icoPath = Join-Path $root 'packaging\windows\flick.ico'
if (-not (Test-Path $icoPath)) {
    throw "Missing icon file: $icoPath"
}
$icoBytes = [System.IO.File]::ReadAllBytes($icoPath)
if ($icoBytes.Length -lt 22) {
    throw "ICO file is too short ($($icoBytes.Length) bytes): $icoPath"
}
$reserved = [BitConverter]::ToUInt16($icoBytes, 0)
$icoType = [BitConverter]::ToUInt16($icoBytes, 2)
$imageCount = [BitConverter]::ToUInt16($icoBytes, 4)
if ($reserved -ne 0 -or $icoType -ne 1 -or $imageCount -lt 1) {
    throw "Invalid ICO header (reserved=$reserved, type=$icoType, count=$imageCount)"
}
$headerEnd = 6 + (16 * $imageCount)
if ($icoBytes.Length -lt $headerEnd) {
    throw "ICO file truncated before end of directory table ($($icoBytes.Length) < $headerEnd)"
}
for ($i = 0; $i -lt $imageCount; $i++) {
    $entryOffset = 6 + (16 * $i)
    $bytesInRes = [BitConverter]::ToUInt32($icoBytes, $entryOffset + 8)
    $imageOffset = [BitConverter]::ToUInt32($icoBytes, $entryOffset + 12)
    if ($bytesInRes -le 0) {
        throw "ICO entry $i has invalid bytesInRes ($bytesInRes)"
    }
    if ($imageOffset -lt $headerEnd -or (([int64]$imageOffset + [int64]$bytesInRes) -gt $icoBytes.Length)) {
        throw "ICO entry $i out of bounds (offset=$imageOffset, size=$bytesInRes, fileLength=$($icoBytes.Length))"
    }
}
Write-Host "  ICO valid ($imageCount images, $($icoBytes.Length) bytes)."

# 3. Dummy staging directory + Inno Setup compile
Write-Host 'Compiling packaging/windows/flick.iss against dummy staging directory...'
$iscc = Resolve-Iscc -ExplicitPath $IsccPath
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("flick-iss-test-" + [Guid]::NewGuid().ToString('N'))
$stageDir = Join-Path $tempRoot 'stage'
$outDir = Join-Path $tempRoot 'out'
$issPath = Join-Path $root 'packaging\windows\flick.iss'
$baseName = 'Flick-0.0.0-windows-x86_64-setup'

try {
    New-Item -ItemType Directory -Force -Path $stageDir | Out-Null
    New-Item -ItemType Directory -Force -Path $outDir | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $stageDir 'licenses\dummy') | Out-Null

    $dummyFiles = @(
        'flick.exe',
        'libmpv-2.dll',
        'libdvdnav-4.dll',
        'libbluray-4.dll',
        'libbluray-j2se-1.5.0.jar',
        'libbluray-awt-j2se-1.5.0.jar',
        'LICENSE.txt',
        'NOTICE.txt',
        'licenses\dummy\LICENSE'
    )
    foreach ($rel in $dummyFiles) {
        Set-Content -Encoding ascii -Path (Join-Path $stageDir $rel) -Value "dummy $rel"
    }

    & $iscc /Qp '/DAppVersion=0.0.0' "/DSourceDir=$stageDir" "/DOutputDir=$outDir" "/DOutputBaseFilename=$baseName" $issPath
    if ($LASTEXITCODE -ne 0) {
        throw "ISCC.exe failed with exit code $LASTEXITCODE"
    }

    $exePath = Join-Path $outDir "$baseName.exe"
    if (-not (Test-Path $exePath)) {
        throw "Compiled installer not found: $exePath"
    }
    $exeInfo = Get-Item $exePath
    if ($exeInfo.Length -le 0) {
        throw "Compiled installer is empty: $exePath"
    }
    Write-Host "  Compiled $baseName.exe ($($exeInfo.Length) bytes)."
}
finally {
    if (Test-Path $tempRoot) {
        Remove-Item -Recurse -Force $tempRoot -ErrorAction SilentlyContinue
    }
}

# 4. Stale Windows zip reference check in GitHub Actions workflows
Write-Host 'Checking GitHub Actions workflows for legacy Windows zip references...'
$legacyPatterns = @(
    ('Flick-Windows-x86_64' + '.zip'),
    ('Flick-*-windows-x86_64' + '.zip')
)
$workflows = @(
    (Join-Path $root '.github\workflows\package-windows-linux.yml'),
    (Join-Path $root '.github\workflows\release.yml')
)
foreach ($wf in $workflows) {
    if (-not (Test-Path $wf)) {
        throw "Workflow file not found: $wf"
    }
    $content = Get-Content -Raw -Path $wf
    foreach ($pattern in $legacyPatterns) {
        if ($content.Contains($pattern)) {
            throw "Legacy Windows zip reference '$pattern' found in $wf"
        }
    }
}
Write-Host '  Workflows clean.'
Write-Host 'All Windows installer packaging checks passed.'
