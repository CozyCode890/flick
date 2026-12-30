# Local verification for Windows installer packaging assets:
#   1. PowerShell AST syntax check on Windows packaging scripts and this script.
#   2. Structural ICO validation on packaging/windows/flick.ico.
#   3. Inno Setup 6.3+ dummy-staging compile of packaging/windows/flick.iss.
#   4. End-to-end local test of scripts/repackage-windows-installer.ps1 (positive + checksum mismatch).
#   5. Stale Windows zip reference check on GitHub Actions workflows.
#   6. Inno Setup [Setup] and [InstallDelete] manifest checks against
#      scripts/fetch-windows-disc-libraries.ps1.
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
    $candidates = @()
    if ($env:LOCALAPPDATA) { $candidates += (Join-Path $env:LOCALAPPDATA 'Programs\Inno Setup 6\ISCC.exe') }
    if (${env:ProgramFiles(x86)}) { $candidates += (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe') }
    if ($env:ProgramFiles) { $candidates += (Join-Path $env:ProgramFiles 'Inno Setup 6\ISCC.exe') }
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate)) { return $candidate }
    }
    throw 'Inno Setup 6.3+ compiler (ISCC.exe) was not found. Install Inno Setup 6.3+ or pass -IsccPath.'
}

# 1. PowerShell AST syntax check
Write-Host 'Checking PowerShell syntax...'
$scriptsToParse = @(
    (Join-Path $root 'scripts\package-windows.ps1'),
    (Join-Path $root 'scripts\repackage-windows-installer.ps1'),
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

# 4. End-to-end local test of scripts/repackage-windows-installer.ps1
Write-Host 'Testing scripts/repackage-windows-installer.ps1 end-to-end...'
$repackageScript = Join-Path $root 'scripts\repackage-windows-installer.ps1'
$repackageTemp = Join-Path ([System.IO.Path]::GetTempPath()) ("flick-repackage-test-" + [Guid]::NewGuid().ToString('N'))
$zipStageParent = Join-Path $repackageTemp 'zip-src'
$zipStageFlick = Join-Path $zipStageParent 'Flick'
$dummyZip = Join-Path $repackageTemp 'Flick-Windows-x86_64.zip'
$repackageOut = Join-Path $repackageTemp 'out'
$repackageNegOut = Join-Path $repackageTemp 'out-neg'

try {
    New-Item -ItemType Directory -Force -Path $zipStageFlick | Out-Null
    foreach ($rel in 'flick.exe', 'libmpv-2.dll', 'LICENSE.txt', 'NOTICE.txt') {
        Set-Content -Encoding ascii -Path (Join-Path $zipStageFlick $rel) -Value "dummy $rel"
    }
    Compress-Archive -Path $zipStageFlick -DestinationPath $dummyZip -Force
    $zipSha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $dummyZip).Hash.ToLowerInvariant()

    & $repackageScript `
        -Version '0.0.0' `
        -LocalZipPath $dummyZip `
        -ExpectedSha256 $zipSha256 `
        -OutputDir $repackageOut `
        -IsccPath $iscc

    $repackagedExe = Join-Path $repackageOut 'Flick-Windows-x86_64-setup.exe'
    $repackagedSha = Join-Path $repackageOut 'Flick-Windows-x86_64-setup.exe.sha256'
    if (-not (Test-Path -LiteralPath $repackagedExe -PathType Leaf)) {
        throw "Repackaged installer not found: $repackagedExe"
    }
    $repackagedExeInfo = Get-Item -LiteralPath $repackagedExe
    if ($repackagedExeInfo.Length -le 0) {
        throw "Repackaged installer is empty: $repackagedExe"
    }
    if (-not (Test-Path -LiteralPath $repackagedSha -PathType Leaf)) {
        throw "Repackaged checksum file not found: $repackagedSha"
    }

    $shaBytes = [System.IO.File]::ReadAllBytes($repackagedSha)
    if ($shaBytes.Length -ge 3 -and $shaBytes[0] -eq 0xEF -and $shaBytes[1] -eq 0xBB -and $shaBytes[2] -eq 0xBF) {
        throw "Checksum file unexpectedly contains a UTF-8 BOM: $repackagedSha"
    }
    if ($shaBytes -contains [byte]0x0D) {
        throw "Checksum file unexpectedly contains CR (CRLF line ending): $repackagedSha"
    }
    if ($shaBytes.Length -eq 0 -or $shaBytes[$shaBytes.Length - 1] -ne [byte]0x0A) {
        throw "Checksum file does not end with LF: $repackagedSha"
    }
    $shaText = [System.Text.Encoding]::UTF8.GetString($shaBytes)
    $actualExeSha256 = (Get-FileHash -Algorithm SHA256 -LiteralPath $repackagedExe).Hash.ToLowerInvariant()
    $expectedShaText = "$actualExeSha256  Flick-Windows-x86_64-setup.exe`n"
    if ($shaText -cne $expectedShaText) {
        throw "Checksum file content mismatch. Expected '$expectedShaText', got '$shaText'"
    }
    Write-Host "  Repackaged Flick-Windows-x86_64-setup.exe ($($repackagedExeInfo.Length) bytes, SHA-256 $actualExeSha256)."

    # Negative test: wrong -ExpectedSha256 must fail.
    $wrongSha256 = if ($zipSha256 -eq ('0' * 64)) { '1' * 64 } else { '0' * 64 }
    $mismatchFailed = $false
    try {
        & $repackageScript `
            -Version '0.0.0' `
            -LocalZipPath $dummyZip `
            -ExpectedSha256 $wrongSha256 `
            -OutputDir $repackageNegOut `
            -IsccPath $iscc
    }
    catch {
        if ($_.Exception.Message -like '*SHA-256 verification failed*') {
            $mismatchFailed = $true
        }
        else {
            throw "Unexpected error during negative checksum mismatch test: $($_.Exception.Message)"
        }
    }
    if (-not $mismatchFailed) {
        throw 'repackage-windows-installer.ps1 unexpectedly succeeded with a mismatched -ExpectedSha256.'
    }
    if (Test-Path -LiteralPath (Join-Path $repackageNegOut 'Flick-Windows-x86_64-setup.exe')) {
        throw 'repackage-windows-installer.ps1 produced an installer despite checksum mismatch.'
    }
    Write-Host '  Negative checksum mismatch test passed.'

    # Negative tests: non-HTTPS and malformed URLs must be rejected before any download.
    foreach ($badUrl in @('http://example.com/Flick-Windows-x86_64.zip', 'https://')) {
        $urlRejected = $false
        try {
            & $repackageScript `
                -Version '0.0.0' `
                -ZipUrl $badUrl `
                -ExpectedSha256 $zipSha256 `
                -OutputDir $repackageNegOut `
                -IsccPath $iscc
        }
        catch {
            if ($_.Exception.Message -like '*Invalid -ZipUrl*https://*') {
                $urlRejected = $true
            }
            else {
                throw "Unexpected error rejecting -ZipUrl '$badUrl': $($_.Exception.Message)"
            }
        }
        if (-not $urlRejected) {
            throw "repackage-windows-installer.ps1 unexpectedly accepted -ZipUrl '$badUrl'."
        }
    }
    Write-Host '  Negative HTTPS URL validation tests passed.'
}
finally {
    if (Test-Path -LiteralPath $repackageTemp) {
        Remove-Item -Recurse -Force -LiteralPath $repackageTemp -ErrorAction SilentlyContinue
    }
}

# 5. Stale Windows zip reference and GUI-subsystem probe checks in GitHub Actions workflows
Write-Host 'Checking GitHub Actions workflows for legacy Windows zip references and GUI-subsystem probes...'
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

$probeWorkflows = @(
    (Join-Path $root '.github\workflows\package-windows-linux.yml'),
    (Join-Path $root '.github\workflows\release.yml'),
    (Join-Path $root '.github\workflows\upstream-windows-installer.yml')
)
$directFlickCallRegex = '(?i)(?:^|[\s=;(])&\s+(?:\$exe\b|\$flickExe\b|["''][^"'']*flick\.exe["'']|[^\s"''&]*flick\.exe\b)'
foreach ($wf in $probeWorkflows) {
    if (-not (Test-Path $wf)) {
        throw "Workflow file not found: $wf"
    }
    $lines = Get-Content -Path $wf
    $i = 0
    while ($i -lt $lines.Count) {
        $startLine = $i + 1
        $raw = $lines[$i]
        $trimmed = $raw.Trim()
        if ($trimmed.StartsWith('#')) {
            $i++
            continue
        }
        $cmd = $raw
        while ($cmd.TrimEnd().EndsWith('`') -and ($i + 1) -lt $lines.Count) {
            $i++
            $cmd = $cmd.TrimEnd().TrimEnd('`') + ' ' + $lines[$i].Trim()
        }
        if ($cmd -match $directFlickCallRegex) {
            throw "Direct PowerShell '&' invocation of GUI-subsystem flick.exe is forbidden at ${wf}:${startLine}; use Start-Process -Wait -PassThru instead: $($cmd.Trim())"
        }
        $isMessageOnly = $cmd.Trim() -match '(?i)^(?:if\s*\([^)]*\)\s*\{\s*)?(?:throw|Write-Host|Write-Warning|Write-Error)\b'
        $isWindowsProbe = (-not $isMessageOnly) -and (
            ($cmd -match '(?i)--probe-disc-libraries\b') -or
            (($cmd -match '(?i)--version\b') -and ($cmd -match '(?i)(?:\$exe\b|\$flickExe\b|flick\.exe\b)'))
        )
        if ($isWindowsProbe) {
            if ($cmd -notmatch '(?i)\bStart-Process\b' -or $cmd -notmatch '(?i)-Wait\b' -or $cmd -notmatch '(?i)-PassThru\b') {
                throw "Windows flick.exe probe at ${wf}:${startLine} must use Start-Process with -Wait and -PassThru: $($cmd.Trim())"
            }
        }
        $i++
    }
}
Write-Host '  Workflows clean.'

# 6. Inno Setup [Setup] and [InstallDelete] manifest checks
Write-Host 'Checking packaging/windows/flick.iss [Setup] and [InstallDelete] manifest...'
$fetchScriptPath = Join-Path $root 'scripts\fetch-windows-disc-libraries.ps1'
if (-not (Test-Path $fetchScriptPath)) {
    throw "Disc library manifest script not found: $fetchScriptPath"
}
$fetchErrors = $null
$fetchAst = [System.Management.Automation.Language.Parser]::ParseFile($fetchScriptPath, [ref]$null, [ref]$fetchErrors)
if ($fetchErrors -and $fetchErrors.Count -gt 0) {
    $details = ($fetchErrors | Out-String)
    throw "PowerShell syntax error(s) in ${fetchScriptPath}:`n$details"
}

$packagesAssignment = $fetchAst.Find({
    param($node)
    $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
    $node.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and
    $node.Left.VariablePath.UserPath -eq 'Packages'
}, $true)
if (-not $packagesAssignment) {
    throw "Could not locate `$Packages assignment in $fetchScriptPath"
}

$packagesArrayExpr = $packagesAssignment.Right.Find({
    param($node)
    $node -is [System.Management.Automation.Language.ArrayExpressionAst]
}, $false)
if (-not $packagesArrayExpr) {
    throw "Expected `@(...) array expression for `$Packages in $fetchScriptPath"
}

$packageEntryNodes = @()
if ($packagesArrayExpr.SubExpression.Statements.Count -eq 1 -and
    $packagesArrayExpr.SubExpression.Statements[0] -is [System.Management.Automation.Language.PipelineAst]) {
    $expr = $packagesArrayExpr.SubExpression.Statements[0].PipelineElements[0].Expression
    if ($expr -is [System.Management.Automation.Language.ArrayLiteralAst]) {
        $packageEntryNodes = @($expr.Elements)
    } elseif ($expr -is [System.Management.Automation.Language.ArrayExpressionAst]) {
        $packageEntryNodes = @($expr)
    }
}

$expectedPackages = New-Object System.Collections.Generic.List[string]
$expectedDlls = New-Object System.Collections.Generic.List[string]
foreach ($entryNode in $packageEntryNodes) {
    if ($entryNode -isnot [System.Management.Automation.Language.ArrayExpressionAst]) {
        throw "Unexpected non-array entry in `$Packages in $fetchScriptPath"
    }
    $entryPipeline = $entryNode.SubExpression.Statements[0]
    $entryLiteral = $entryPipeline.PipelineElements[0].Expression
    if ($entryLiteral -isnot [System.Management.Automation.Language.ArrayLiteralAst] -or $entryLiteral.Elements.Count -ne 4) {
        throw "Expected 4-element tuple in `$Packages entry in $fetchScriptPath"
    }
    $pkgNameNode = $entryLiteral.Elements[0]
    if ($pkgNameNode -isnot [System.Management.Automation.Language.StringConstantExpressionAst] -or [string]::IsNullOrWhiteSpace($pkgNameNode.Value)) {
        throw "Invalid package name element in `$Packages in $fetchScriptPath"
    }
    $expectedPackages.Add($pkgNameNode.Value)

    $dllNodes = $entryLiteral.Elements[3].FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.StringConstantExpressionAst]
    }, $true)
    $entryDllCount = 0
    foreach ($dllNode in $dllNodes) {
        if (-not [string]::IsNullOrWhiteSpace($dllNode.Value)) {
            $expectedDlls.Add($dllNode.Value)
            $entryDllCount++
        }
    }
    if ($entryDllCount -eq 0) {
        throw "No DLLs parsed for package '$($pkgNameNode.Value)' in $fetchScriptPath"
    }
}

if ($expectedPackages.Count -eq 0 -or $expectedDlls.Count -eq 0) {
    throw "Failed to parse packages ($($expectedPackages.Count)) or DLLs ($($expectedDlls.Count)) from $fetchScriptPath"
}

$issSections = @{}
$currentSection = ''
foreach ($rawLine in (Get-Content -Path $issPath)) {
    $trimmed = $rawLine.Trim()
    if ([string]::IsNullOrWhiteSpace($trimmed) -or $trimmed.StartsWith(';')) {
        continue
    }
    if ($trimmed -match '^\[([^\]]+)\]$') {
        $currentSection = $Matches[1]
        if (-not $issSections.ContainsKey($currentSection)) {
            $issSections[$currentSection] = New-Object System.Collections.Generic.List[string]
        }
        continue
    }
    if ($currentSection) {
        $issSections[$currentSection].Add($trimmed)
    }
}

if (-not $issSections.ContainsKey('Setup') -or $issSections['Setup'].Count -eq 0) {
    throw "Missing or empty [Setup] section in $issPath"
}
$changesAssocLines = @($issSections['Setup'] | Where-Object { $_ -match '^\s*ChangesAssociations\s*=' })
if ($changesAssocLines.Count -eq 0) {
    throw "Missing ChangesAssociations setting in [Setup] of $issPath"
}
foreach ($line in $changesAssocLines) {
    if ($line -notmatch '^\s*ChangesAssociations\s*=\s*yes\s*$') {
        throw "Expected 'ChangesAssociations=yes' in [Setup] of $issPath, found: $line"
    }
}

if (-not $issSections.ContainsKey('InstallDelete') -or $issSections['InstallDelete'].Count -eq 0) {
    throw "Missing or empty [InstallDelete] section in $issPath"
}
$installDeleteLines = $issSections['InstallDelete']

foreach ($line in $installDeleteLines) {
    if ($line -match '(?i)\*\.dll') {
        throw "Broad *.dll wildcard is forbidden in [InstallDelete] of ${issPath}: $line"
    }
    if ($line -match '(?i)\{app\}\\libbluray-\*\.jar') {
        throw "Broad {app}\libbluray-*.jar wildcard is forbidden in [InstallDelete] of ${issPath}: $line"
    }
    if ($line -match '(?i)Type:\s*filesandordirs\b' -and $line -match '(?i)Name:\s*"?\{app\}\\licenses(?:\\\*?)?"?(?:\s*;|$)') {
        throw "Recursive filesandordirs directly on {app}\licenses is forbidden in [InstallDelete] of ${issPath}: $line"
    }
}

$requiredEntries = New-Object System.Collections.Generic.List[string]
$requiredEntries.Add('Type: files; Name: "{app}\libmpv-2.dll"; Check: FlickAlreadyInstalled')
foreach ($dll in $expectedDlls) {
    $requiredEntries.Add("Type: files; Name: `"{app}\$dll`"; Check: FlickAlreadyInstalled")
}
$requiredEntries.Add('Type: files; Name: "{app}\libbluray-j2se-*.jar"; Check: FlickAlreadyInstalled')
$requiredEntries.Add('Type: files; Name: "{app}\libbluray-awt-*.jar"; Check: FlickAlreadyInstalled')
foreach ($pkg in $expectedPackages) {
    $requiredEntries.Add("Type: filesandordirs; Name: `"{app}\licenses\$pkg`"; Check: FlickAlreadyInstalled")
}
$requiredEntries.Add('Type: dirifempty; Name: "{app}\licenses"; Check: FlickAlreadyInstalled')

foreach ($entry in $requiredEntries) {
    if (-not $installDeleteLines.Contains($entry)) {
        throw "Missing required [InstallDelete] entry in ${issPath}: $entry"
    }
}

$dirIfEmptyIndex = $installDeleteLines.IndexOf('Type: dirifempty; Name: "{app}\licenses"; Check: FlickAlreadyInstalled')
foreach ($pkg in $expectedPackages) {
    $pkgEntry = "Type: filesandordirs; Name: `"{app}\licenses\$pkg`"; Check: FlickAlreadyInstalled"
    $pkgIndex = $installDeleteLines.IndexOf($pkgEntry)
    if ($pkgIndex -ge $dirIfEmptyIndex) {
        throw "Expected '$pkgEntry' to appear before 'Type: dirifempty; Name: `"{app}\licenses`"; Check: FlickAlreadyInstalled' in $issPath"
    }
}

Write-Host "  flick.iss [Setup] and [InstallDelete] manifest OK ($($expectedDlls.Count) disc DLLs + libmpv-2.dll, $($expectedPackages.Count) license dirs)."

# 6. Inno Setup [Code] flick: protocol ownership guard check
Write-Host 'Checking packaging/windows/flick.iss [Registry] and [Code] flick: protocol ownership guard...'
if (-not $issSections.ContainsKey('Registry') -or $issSections['Registry'].Count -eq 0) {
    throw "Missing or empty [Registry] section in $issPath"
}
$flickProtocolRegistryLines = @($issSections['Registry'] | Where-Object {
    $_ -match '(?i)\bSubkey\s*:\s*"?Software\\Classes\\flick(?:\\[^";]*)?"?(?:\s*;|$)'
})
if ($flickProtocolRegistryLines.Count -eq 0) {
    throw "Missing HKCU\Software\Classes\flick entries in [Registry] of $issPath"
}
foreach ($line in $flickProtocolRegistryLines) {
    if ($line -match '(?i)\b(?:uninsdeletekey|uninsdeletevalue)\b') {
        throw "Unconditional uninstall deletion flag (uninsdeletekey/uninsdeletevalue) is forbidden on Software\Classes\flick in [Registry] of ${issPath}: $line"
    }
}

if (-not $issSections.ContainsKey('Code') -or $issSections['Code'].Count -eq 0) {
    throw "Missing or empty [Code] section in $issPath"
}
$codeText = $issSections['Code'] -join "`n"
$ownerFnMatch = [regex]::Match($codeText, '(?is)function\s+FlickProtocolOwnedByThisInstall\s*:\s*Boolean\s*;.*?(?=\n(?:function|procedure)\s|\z)')
if (-not $ownerFnMatch.Success) {
    throw "Missing FlickProtocolOwnedByThisInstall helper function in [Code] of $issPath"
}
$ownerFnBody = $ownerFnMatch.Value
if ($ownerFnBody -notmatch "(?is)RegQueryStringValue\s*\(\s*HKCU\s*,\s*'Software\\Classes\\flick\\shell\\open\\command'\s*,\s*''") {
    throw "FlickProtocolOwnedByThisInstall in [Code] of $issPath must query HKCU\Software\Classes\flick\shell\open\command"
}
if ($ownerFnBody -notmatch "(?is)ExpandConstant\s*\(\s*'\{app\}\\flick\.exe'\s*\)") {
    throw "FlickProtocolOwnedByThisInstall in [Code] of $issPath must verify ownership against ExpandConstant('{app}\flick.exe')"
}
if ($ownerFnBody -notmatch '(?is)\bCompareText\s*\(') {
    throw "FlickProtocolOwnedByThisInstall in [Code] of $issPath must compare the resolved executable path with CompareText"
}

$deleteFlickPattern = "(?i)RegDeleteKeyIncludingSubkeys\s*\(\s*HKCU\s*,\s*'Software\\Classes\\flick'\s*\)"

$removeAssocMatch = [regex]::Match($codeText, '(?is)procedure\s+RemoveFlickAssociations\s*;.*?(?=\n(?:function|procedure)\s|\z)')
if (-not $removeAssocMatch.Success) {
    throw "Missing RemoveFlickAssociations procedure in [Code] of $issPath"
}
$removeAssocBody = $removeAssocMatch.Value
$removeAssocDeletes = [regex]::Matches($removeAssocBody, $deleteFlickPattern)
if ($removeAssocDeletes.Count -ne 1) {
    throw "Expected exactly one deletion of HKCU\Software\Classes\flick in RemoveFlickAssociations of $issPath, found $($removeAssocDeletes.Count)"
}
if ($removeAssocBody -notmatch "(?is)if\s+\(?\s*FlickProtocolOwnedByThisInstall\s*\)?\s+then\s+(?:begin\s+)?RegDeleteKeyIncludingSubkeys\s*\(\s*HKCU\s*,\s*'Software\\Classes\\flick'\s*\)") {
    throw "RegDeleteKeyIncludingSubkeys(HKCU, 'Software\Classes\flick') in RemoveFlickAssociations of $issPath must be guarded by FlickProtocolOwnedByThisInstall"
}

$uninstallFnMatch = [regex]::Match($codeText, '(?is)procedure\s+CurUninstallStepChanged\s*\(\s*CurUninstallStep\s*:\s*TUninstallStep\s*\)\s*;.*?(?=\n(?:function|procedure)\s|\z)')
if (-not $uninstallFnMatch.Success) {
    throw "Missing CurUninstallStepChanged(CurUninstallStep: TUninstallStep) procedure in [Code] of $issPath"
}
$uninstallFnBody = $uninstallFnMatch.Value
$uninstallDeletes = [regex]::Matches($uninstallFnBody, $deleteFlickPattern)
if ($uninstallDeletes.Count -ne 1) {
    throw "Expected exactly one deletion of HKCU\Software\Classes\flick in CurUninstallStepChanged of $issPath, found $($uninstallDeletes.Count)"
}
if ($uninstallFnBody -notmatch "(?is)if\s+\(?\s*CurUninstallStep\s*=\s*usUninstall\s*\)?\s+and\s+\(?\s*FlickProtocolOwnedByThisInstall\s*\)?\s+then\s+(?:begin\s+)?RegDeleteKeyIncludingSubkeys\s*\(\s*HKCU\s*,\s*'Software\\Classes\\flick'\s*\)") {
    throw "CurUninstallStepChanged in [Code] of $issPath must guard RegDeleteKeyIncludingSubkeys(HKCU, 'Software\Classes\flick') with CurUninstallStep = usUninstall and FlickProtocolOwnedByThisInstall"
}

$deleteFlickMatches = [regex]::Matches($codeText, $deleteFlickPattern)
if ($deleteFlickMatches.Count -ne 2) {
    throw "Expected exactly two guarded deletions of HKCU\Software\Classes\flick in [Code] of $issPath (RemoveFlickAssociations and CurUninstallStepChanged), found $($deleteFlickMatches.Count)"
}
Write-Host '  flick.iss [Registry] and [Code] flick: protocol ownership guard OK.'

# 7. Windows GUI subsystem attribute and Default Apps ApplicationIcon checks
Write-Host 'Checking Windows subsystem attribute and Default Apps ApplicationIcon...'
$desktopMainPath = Join-Path $root 'apps\desktop\src\main.rs'
if (-not (Test-Path -LiteralPath $desktopMainPath)) {
    throw "Desktop entry point not found: $desktopMainPath"
}
$desktopMainContent = Get-Content -Raw -Path $desktopMainPath
if ($desktopMainContent -notmatch '(?m)^\s*#!\[cfg_attr\(not\(debug_assertions\),\s*windows_subsystem\s*=\s*"windows"\)\]\s*$') {
    throw "Missing '#![cfg_attr(not(debug_assertions), windows_subsystem = `"windows`")]' attribute in $desktopMainPath"
}
$appIconLines = @($issSections['Registry'] | Where-Object {
    $_ -match '(?i)\bSubkey\s*:\s*"Software\\Flick\\Capabilities"' -and
    $_ -match '(?i)\bValueName\s*:\s*"ApplicationIcon"' -and
    $_ -match '(?i)\bValueData\s*:\s*"\{app\}\\flick\.ico"'
})
if ($appIconLines.Count -eq 0) {
    throw "Missing ApplicationIcon = {app}\flick.ico under Software\Flick\Capabilities in [Registry] of $issPath"
}
Write-Host '  Windows subsystem attribute and ApplicationIcon OK.'
Write-Host 'All Windows installer packaging checks passed.'
