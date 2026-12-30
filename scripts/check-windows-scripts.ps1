# Static lint and constraint checker for Flick's Windows PowerShell scripts
# and Inno Setup installer manifest.
#
# Compatible with both Windows PowerShell 5.1 and PowerShell 7 (pwsh), with no
# external module or network dependencies.
#
# Checks:
#   1. PowerShell AST syntax check on scripts/*.ps1 and packaging/windows/*.ps1.
#   2. Every script explicitly sets `$ErrorActionPreference = 'Stop'`.
#   3. No script uses `Invoke-Expression` / `iex`.
#   4. GUI-subsystem `flick.exe` is never invoked directly with `&` (must use
#      `Start-Process`); any `Start-Process -Wait` on `flick.exe` also passes
#      `-PassThru` so exit codes are checked.
#   5. `packaging/windows/flick.iss` invariants:
#      - Inno Setup 6.3+ version check
#      - Per-user `[Setup]` settings (`PrivilegesRequired=lowest`,
#        `ArchitecturesAllowed=x64compatible`, `ChangesAssociations=yes`,
#        `CloseApplications=yes`)
#      - `[Registry]` entries stay in `HKCU`, never overwrite
#        `Software\Classes\magnet`, never put `uninsdeletekey` on shared
#        `OpenWithProgids`, and never put unconditional uninstall delete flags
#        on `Software\Classes\flick`
#      - `[InstallDelete]` avoids broad wildcards and covers every DLL/license
#        folder declared in `scripts/fetch-windows-disc-libraries.ps1`
#      - `[Code]` guards `Software\Classes\flick` deletion with
#        `FlickProtocolOwnedByThisInstall`
#
# Usage: scripts/check-windows-scripts.ps1
$ErrorActionPreference = 'Stop'

$root = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
$failures = New-Object System.Collections.Generic.List[string]

function Add-Failure {
    param(
        [string]$RelativePath,
        [int]$Line = 0,
        [Parameter(Mandatory = $true)][string]$Message
    )
    if ($RelativePath) {
        $loc = if ($Line -gt 0) { "file=$RelativePath,line=$Line" } else { "file=$RelativePath" }
        Write-Host "::error $loc::$Message"
        $failures.Add("${RelativePath}:${Line}: $Message")
    }
    else {
        Write-Host "::error::$Message"
        $failures.Add($Message)
    }
}

function Get-RelativeRepoPath {
    param([string]$FullPath)
    $rel = $FullPath.Substring($root.Length).TrimStart('\', '/')
    return ($rel -replace '\\', '/')
}

$psFiles = @()
$psFiles += Get-ChildItem -LiteralPath (Join-Path $root 'scripts') -File -Filter '*.ps1'
$psFiles += Get-ChildItem -LiteralPath (Join-Path $root 'packaging\windows') -File -Filter '*.ps1'
$psFiles = $psFiles | Sort-Object FullName

if ($psFiles.Count -eq 0) {
    throw 'No PowerShell scripts found under scripts/ or packaging/windows/.'
}

$parsedAsts = @{}

foreach ($file in $psFiles) {
    $rel = Get-RelativeRepoPath $file.FullName
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$parseErrors)
    if ($parseErrors -and $parseErrors.Count -gt 0) {
        foreach ($err in $parseErrors) {
            Add-Failure -RelativePath $rel -Line $err.Extent.StartLineNumber -Message "PowerShell syntax error: $($err.Message)"
        }
        continue
    }
    $parsedAsts[$file.FullName] = $ast

    # Rule 1: Top-level `$ErrorActionPreference = 'Stop'`
    $hasStopEap = $false
    $eapAssignments = $ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
        $node.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and
        $node.Left.VariablePath.UserPath -eq 'ErrorActionPreference'
    }, $true)
    foreach ($assign in $eapAssignments) {
        $rhs = $assign.Right.Extent.Text.Trim()
        if ($rhs -eq "'Stop'" -or $rhs -eq '"Stop"') {
            $hasStopEap = $true
            break
        }
    }
    if (-not $hasStopEap) {
        Add-Failure -RelativePath $rel -Line 1 -Message "Script must explicitly set `$ErrorActionPreference = 'Stop'."
    }

    # Rule 2: Disallow Invoke-Expression / iex
    $commands = $ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst]
    }, $true)
    foreach ($cmd in $commands) {
        $cmdName = $cmd.GetCommandName()
        if ($cmdName -and ($cmdName -ieq 'Invoke-Expression' -or $cmdName -ieq 'iex')) {
            Add-Failure -RelativePath $rel -Line $cmd.Extent.StartLineNumber -Message "Avoid '$cmdName' in repository scripts."
        }

        # Rule 3: GUI-subsystem flick.exe must be launched via Start-Process, not `&`.
        if ($cmd.InvocationOperator -eq [System.Management.Automation.Language.TokenKind]::Ampersand -and
            $cmd.CommandElements.Count -gt 0 -and
            $cmd.CommandElements[0].Extent.Text -match '(?i)(?:flick\.exe|\$(?:flickExe|Executable)\b)') {
            Add-Failure -RelativePath $rel -Line $cmd.Extent.StartLineNumber -Message "Do not invoke GUI-subsystem flick.exe directly with '&'; use Start-Process -PassThru (and -Wait when expecting exit code)."
        }

        if ($cmdName -ieq 'Start-Process') {
            $extentText = $cmd.Extent.Text
            if ($extentText -match '(?i)flick\.exe') {
                $paramNames = @($cmd.CommandElements |
                    Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } |
                    ForEach-Object { $_.ParameterName })
                $hasWait = $paramNames -contains 'Wait'
                $hasPassThru = $paramNames -contains 'PassThru'
                if ($hasWait -and -not $hasPassThru) {
                    Add-Failure -RelativePath $rel -Line $cmd.Extent.StartLineNumber -Message "Start-Process -Wait for flick.exe must also specify -PassThru so `$process.ExitCode is checked."
                }
            }
        }
    }
}

# Rule 4: Inno Setup packaging/windows/flick.iss invariants
$issPath = Join-Path $root 'packaging\windows\flick.iss'
$issRel = Get-RelativeRepoPath $issPath
if (-not (Test-Path -LiteralPath $issPath -PathType Leaf)) {
    Add-Failure -RelativePath $issRel -Message 'Missing packaging/windows/flick.iss.'
}
else {
    $issLines = Get-Content -LiteralPath $issPath
    $issRaw = $issLines -join "`n"

    if ($issRaw -notmatch '#if\s+VER\s*<\s*EncodeVer\(6,\s*3,\s*0,\s*0\)') {
        Add-Failure -RelativePath $issRel -Line 1 -Message 'flick.iss must enforce Inno Setup 6.3+ via `#if VER < EncodeVer(6, 3, 0, 0)`.'
    }

    $sections = @{}
    $currentSection = ''
    for ($i = 0; $i -lt $issLines.Count; $i++) {
        $trimmed = $issLines[$i].Trim()
        if ([string]::IsNullOrWhiteSpace($trimmed) -or $trimmed.StartsWith(';')) {
            continue
        }
        if ($trimmed -match '^\[([^\]]+)\]$') {
            $currentSection = $Matches[1]
            if (-not $sections.ContainsKey($currentSection)) {
                $sections[$currentSection] = New-Object System.Collections.Generic.List[object]
            }
            continue
        }
        if ($currentSection) {
            $sections[$currentSection].Add([pscustomobject]@{
                Line = $i + 1
                Text = $trimmed
            })
        }
    }

    # [Setup] invariants
    if (-not $sections.ContainsKey('Setup')) {
        Add-Failure -RelativePath $issRel -Message 'Missing [Setup] section.'
    }
    else {
        $setupTexts = @($sections['Setup'] | ForEach-Object { $_.Text })
        $requiredSetup = @(
            'PrivilegesRequired=lowest',
            'ArchitecturesAllowed=x64compatible',
            'ChangesAssociations=yes',
            'CloseApplications=yes',
            'UninstallDisplayIcon={app}\flick.ico'
        )
        foreach ($req in $requiredSetup) {
            if ($setupTexts -notcontains $req) {
                Add-Failure -RelativePath $issRel -Message "Missing required [Setup] directive: $req"
            }
        }
    }

    # [Registry] invariants
    if (-not $sections.ContainsKey('Registry')) {
        Add-Failure -RelativePath $issRel -Message 'Missing [Registry] section.'
    }
    else {
        foreach ($entry in $sections['Registry']) {
            if ($entry.Text -match '(?i)\bRoot\s*:\s*(?!HKCU\b)([A-Z0-9_]+)') {
                Add-Failure -RelativePath $issRel -Line $entry.Line -Message "Per-user installer must only write HKCU registry entries, found Root: $($Matches[1])."
            }
            if ($entry.Text -match '(?i)\bSubkey\s*:\s*"?Software\\Classes\\magnet(?:\\|")') {
                Add-Failure -RelativePath $issRel -Line $entry.Line -Message 'Must not overwrite HKCU\Software\Classes\magnet directly.'
            }
            if ($entry.Text -match '(?i)\\OpenWithProgids\b' -and $entry.Text -match '(?i)\buninsdeletekey\b') {
                Add-Failure -RelativePath $issRel -Line $entry.Line -Message 'Shared OpenWithProgids entries must use uninsdeletevalue, never uninsdeletekey.'
            }
            if ($entry.Text -match '(?i)\bSubkey\s*:\s*"?Software\\Classes\\flick(?:\\[^";]*)?"?(?:\s*;|$)' -and
                $entry.Text -match '(?i)\b(?:uninsdeletekey|uninsdeletevalue)\b') {
                Add-Failure -RelativePath $issRel -Line $entry.Line -Message 'Software\Classes\flick must not use unconditional uninsdeletekey/uninsdeletevalue; deletion is guarded in [Code].'
            }
        }
    }

    # [InstallDelete] invariants synced against scripts/fetch-windows-disc-libraries.ps1
    $fetchPath = Join-Path $root 'scripts\fetch-windows-disc-libraries.ps1'
    if ($parsedAsts.ContainsKey($fetchPath) -and $sections.ContainsKey('InstallDelete')) {
        $fetchAst = $parsedAsts[$fetchPath]
        $packagesAssign = $fetchAst.Find({
            param($node)
            $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
            $node.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and
            $node.Left.VariablePath.UserPath -eq 'Packages'
        }, $true)

        if (-not $packagesAssign) {
            Add-Failure -RelativePath (Get-RelativeRepoPath $fetchPath) -Message 'Could not locate `$Packages manifest.'
        }
        else {
            $pkgNames = New-Object System.Collections.Generic.List[string]
            $dllNames = New-Object System.Collections.Generic.List[string]
            $arrayExpr = $packagesAssign.Right.Find({
                param($node)
                $node -is [System.Management.Automation.Language.ArrayExpressionAst]
            }, $false)
            if ($arrayExpr -and $arrayExpr.SubExpression.Statements.Count -eq 1) {
                $topExpr = $arrayExpr.SubExpression.Statements[0].PipelineElements[0].Expression
                $entries = if ($topExpr -is [System.Management.Automation.Language.ArrayLiteralAst]) {
                    @($topExpr.Elements)
                }
                else {
                    @($topExpr)
                }
                foreach ($entryNode in $entries) {
                    $lit = $entryNode.SubExpression.Statements[0].PipelineElements[0].Expression
                    if ($lit -is [System.Management.Automation.Language.ArrayLiteralAst] -and $lit.Elements.Count -eq 4) {
                        $pkgNames.Add($lit.Elements[0].Value)
                        foreach ($dllNode in $lit.Elements[3].FindAll({
                            param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst]
                        }, $true)) {
                            if (-not [string]::IsNullOrWhiteSpace($dllNode.Value)) {
                                $dllNames.Add($dllNode.Value)
                            }
                        }
                    }
                }
            }

            if ($pkgNames.Count -eq 0 -or $dllNames.Count -eq 0) {
                Add-Failure -RelativePath (Get-RelativeRepoPath $fetchPath) -Message "Failed to extract `$Packages manifest ($($pkgNames.Count) packages, $($dllNames.Count) DLLs)."
            }

            $installDeleteTexts = New-Object System.Collections.Generic.List[string]
            foreach ($entry in $sections['InstallDelete']) {
                $installDeleteTexts.Add($entry.Text)
                if ($entry.Text -match '(?i)\*\.dll') {
                    Add-Failure -RelativePath $issRel -Line $entry.Line -Message 'Broad *.dll wildcard is forbidden in [InstallDelete].'
                }
                if ($entry.Text -match '(?i)\{app\}\\libbluray-\*\.jar') {
                    Add-Failure -RelativePath $issRel -Line $entry.Line -Message 'Broad {app}\libbluray-*.jar wildcard is forbidden in [InstallDelete].'
                }
                if ($entry.Text -match '(?i)Type:\s*filesandordirs\b' -and
                    $entry.Text -match '(?i)Name:\s*"?\{app\}\\licenses(?:\\\*?)?"?(?:\s*;|$)') {
                    Add-Failure -RelativePath $issRel -Line $entry.Line -Message 'Recursive filesandordirs directly on {app}\licenses is forbidden in [InstallDelete].'
                }
            }

            $requiredDelete = New-Object System.Collections.Generic.List[string]
            $requiredDelete.Add('Type: files; Name: "{app}\libmpv-2.dll"; Check: FlickAlreadyInstalled')
            foreach ($dll in $dllNames) {
                $requiredDelete.Add("Type: files; Name: `"{app}\$dll`"; Check: FlickAlreadyInstalled")
            }
            $requiredDelete.Add('Type: files; Name: "{app}\libbluray-j2se-*.jar"; Check: FlickAlreadyInstalled')
            $requiredDelete.Add('Type: files; Name: "{app}\libbluray-awt-*.jar"; Check: FlickAlreadyInstalled')
            foreach ($pkg in $pkgNames) {
                $requiredDelete.Add("Type: filesandordirs; Name: `"{app}\licenses\$pkg`"; Check: FlickAlreadyInstalled")
            }
            $dirIfEmptyEntry = 'Type: dirifempty; Name: "{app}\licenses"; Check: FlickAlreadyInstalled'
            $requiredDelete.Add($dirIfEmptyEntry)

            foreach ($req in $requiredDelete) {
                if (-not $installDeleteTexts.Contains($req)) {
                    Add-Failure -RelativePath $issRel -Message "Missing required [InstallDelete] entry: $req"
                }
            }

            $dirIfEmptyIdx = $installDeleteTexts.IndexOf($dirIfEmptyEntry)
            if ($dirIfEmptyIdx -ge 0) {
                foreach ($pkg in $pkgNames) {
                    $pkgEntry = "Type: filesandordirs; Name: `"{app}\licenses\$pkg`"; Check: FlickAlreadyInstalled"
                    $pkgIdx = $installDeleteTexts.IndexOf($pkgEntry)
                    if ($pkgIdx -ge $dirIfEmptyIdx) {
                        Add-Failure -RelativePath $issRel -Message "[InstallDelete] entry '$pkgEntry' must appear before '$dirIfEmptyEntry'."
                    }
                }
            }
        }
    }

    # [Code] invariants
    if (-not $sections.ContainsKey('Code')) {
        Add-Failure -RelativePath $issRel -Message 'Missing [Code] section.'
    }
    else {
        $codeText = ($sections['Code'] | ForEach-Object { $_.Text }) -join "`n"
        foreach ($symbol in 'FlickAlreadyInstalled', 'FlickProtocolOwnedByThisInstall', 'RemoveFlickAssociations', 'CurStepChanged', 'CurUninstallStepChanged') {
            if ($codeText -notmatch "(?i)\b(?:function|procedure)\s+$symbol\b") {
                Add-Failure -RelativePath $issRel -Message "Missing expected [Code] routine: $symbol"
            }
        }
    }
}

if ($failures.Count -gt 0) {
    Write-Error "Windows script lint failed with $($failures.Count) issue(s)."
    exit 1
}

Write-Host "Windows script & Inno Setup lint OK ($($psFiles.Count) PowerShell scripts + packaging/windows/flick.iss)."
