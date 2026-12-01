#requires -Version 5.1
<#
.SYNOPSIS
Diagnoses and repairs Codex tool-mode incompatibilities with third-party OpenAI gateways.

.DESCRIPTION
Codex 0.172 can mark a model as code_mode_only. That mode exposes a free-form custom
"exec" tool. Some OpenAI-compatible gateways translate that custom tool into an ordinary
function_call, after which Codex reports:

    Fatal error: tool exec invoked with incompatible payload

This script reads the effective model catalog, changes the selected model to direct
tool mode, writes a dedicated catalog, points config.toml at it, and removes known
obsolete Windows settings that fail Codex's strict configuration checks.

The default run is read-only. -Apply writes a backup and repairs the configuration.
-RestartAppServer restarts the managed Codex background server after the repair.

.PARAMETER CodexHome
Codex home directory. Defaults to %USERPROFILE%\.codex.

.PARAMETER CodexCommand
Command used to inspect Codex. Defaults to codex from PATH.

.PARAMETER OutputCatalog
Generated direct-mode catalog. Defaults to <CodexHome>\models-win-direct.json.

.PARAMETER Apply
Write the catalog and config.toml changes.

.PARAMETER RestartAppServer
Restart the managed Codex app-server daemon after applying changes.

.PARAMETER SelfTest
Run offline helper tests and exit.

.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\windows\Repair-CodexToolMode.ps1

.EXAMPLE
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\windows\Repair-CodexToolMode.ps1 -Apply -RestartAppServer
#>
[CmdletBinding()]
param(
    [string]$CodexHome = (Join-Path $env:USERPROFILE '.codex'),
    [string]$CodexCommand = 'codex',
    [string]$OutputCatalog,
    [switch]$Apply,
    [switch]$RestartAppServer,
    [switch]$SelfTest
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:Failures = 0
$script:Warnings = 0
$script:CodexExecutable = $null
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Write-Result {
    param(
        [ValidateSet('INFO', 'PASS', 'WARN', 'FAIL')]
        [string]$Level,
        [string]$Message
    )

    switch ($Level) {
        'PASS' { Write-Host ('[PASS] ' + $Message) -ForegroundColor Green }
        'WARN' {
            Write-Host ('[WARN] ' + $Message) -ForegroundColor Yellow
            $script:Warnings++
        }
        'FAIL' {
            Write-Host ('[FAIL] ' + $Message) -ForegroundColor Red
            $script:Failures++
        }
        default { Write-Host ('[INFO] ' + $Message) }
    }
}

function Read-TextDocument {
    param([string]$Path)

    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $hasBom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
    $offset = if ($hasBom) { 3 } else { 0 }
    $text = (New-Object System.Text.UTF8Encoding($false)).GetString($bytes, $offset, $bytes.Length - $offset)
    $newline = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
    return [pscustomobject]@{
        Text   = $text
        HasBom = $hasBom
        Newline = $newline
    }
}

function Write-TextDocument {
    param(
        [string]$Path,
        [string]$Text,
        [bool]$HasBom
    )

    $encoding = New-Object System.Text.UTF8Encoding($HasBom)
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    [System.IO.File]::WriteAllText($Path, $Text, $encoding)
}

function Backup-File {
    param([string]$Path)

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $backup = $Path + '.bak-toolmode-' + $stamp
    Copy-Item -LiteralPath $Path -Destination $backup -Force
    return $backup
}

function Get-RootTomlString {
    param(
        [string]$Text,
        [string]$Key
    )

    $root = [regex]::Split($Text, '(?m)^\s*\[', 2)[0]
    $pattern = '(?m)^\s*' + [regex]::Escape($Key) + '\s*=\s*"([^"]+)"'
    $match = [regex]::Match($root, $pattern)
    if ($match.Success) { return $match.Groups[1].Value }
    return $null
}

function Get-ConfigIssueNames {
    param([string]$Text)

    $issues = New-Object System.Collections.Generic.List[string]
    foreach ($key in @('disable_response_storage', 'network_access', 'windows_wsl_setup_acknowledged')) {
        if ($Text -match ('(?m)^\s*' + [regex]::Escape($key) + '\s*=')) {
            $issues.Add('deprecated root key: ' + $key)
        }
    }
    if ($Text -match '(?m)^\s*"max_concurrent_threads_per_session"\s*=') {
        $issues.Add('duplicate agent limit: max_concurrent_threads_per_session')
    }
    $windowsPattern = '(?ms)^\[windows\]\r?\n(?:[ \t]*(?:#.*)?\r?\n)*[ \t]*sandbox\s*=\s*"elevated"\s*\r?\n(?=(?:\r?\n)?\[|\z)'
    if ($Text -match $windowsPattern) {
        $issues.Add('elevated Windows sandbox section')
    }
    return @($issues)
}

function Update-ConfigText {
    param(
        [string]$Text,
        [string]$CatalogPath
    )

    $updated = $Text
    $updated = [regex]::Replace($updated, '(?m)^[ \t]*disable_response_storage\s*=.*(?:\r?\n|\z)', '')
    $updated = [regex]::Replace($updated, '(?m)^[ \t]*network_access\s*=.*(?:\r?\n|\z)', '')
    $updated = [regex]::Replace($updated, '(?m)^[ \t]*windows_wsl_setup_acknowledged\s*=.*(?:\r?\n|\z)', '')
    $updated = [regex]::Replace($updated, '(?m)^[ \t]*"max_concurrent_threads_per_session"\s*=.*(?:\r?\n|\z)', '')
    $windowsPattern = '(?ms)^\[windows\]\r?\n(?:[ \t]*(?:#.*)?\r?\n)*[ \t]*sandbox\s*=\s*"elevated"\s*\r?\n(?=(?:\r?\n)?\[|\z)'
    $updated = [regex]::Replace($updated, $windowsPattern, '')

    $updated = [regex]::Replace($updated, '(?m)^[ \t]*# Force direct function tools[^\r\n]*(?:\r?\n|\z)', '')
    $updated = [regex]::Replace($updated, '(?m)^[ \t]*#\s*model_catalog_json\s*=.*(?:\r?\n|\z)', '')
    $updated = [regex]::Replace($updated, '(?m)^[ \t]*model_catalog_json\s*=.*(?:\r?\n|\z)', '')

    $tomlPath = $CatalogPath.Replace('\', '\\').Replace('"', '\"')
    $newline = if ($Text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $catalogBlock = '# Force direct function tools for gateways that do not support custom tool calls.' + $newline +
        'model_catalog_json = "' + $tomlPath + '"' + $newline

    $anchor = [regex]::Match($updated, '(?m)^\s*service_tier\s*=.*(?:\r?\n|\z)')
    if (-not $anchor.Success) {
        $anchor = [regex]::Match($updated, '(?m)^\s*model\s*=\s*"[^"]+"\s*(?:\r?\n|\z)')
    }
    if (-not $anchor.Success) {
        throw 'cannot find service_tier or model anchor in config.toml'
    }

    $insertAt = $anchor.Index + $anchor.Length
    $updated = $updated.Insert($insertAt, $catalogBlock)
    return $updated
}

function Convert-ModelToDirect {
    param([object]$Model)

    if (-not $Model.PSObject.Properties['tool_mode']) {
        $Model | Add-Member -NotePropertyName tool_mode -NotePropertyValue 'direct' -Force
    } else {
        $Model.tool_mode = 'direct'
    }
    return $Model
}

function Invoke-CodexJson {
    param([string[]]$Arguments)

    $stderrPath = Join-Path ([System.IO.Path]::GetTempPath()) ('codex-toolmode-' + [guid]::NewGuid().ToString('N') + '.err')
    Push-Location $env:USERPROFILE
    try {
        $lines = & $script:CodexExecutable @Arguments 2> $stderrPath
        $exitCode = $LASTEXITCODE
        $stderr = if (Test-Path -LiteralPath $stderrPath) { Get-Content -LiteralPath $stderrPath -Raw -Encoding UTF8 } else { '' }
        if ($exitCode -ne 0) {
            throw ('codex ' + ($Arguments -join ' ') + ' exited ' + $exitCode + ': ' + $stderr.Trim())
        }
        $json = ($lines -join "`n").Trim()
        if (-not $json) { throw ('codex ' + ($Arguments -join ' ') + ' returned no JSON') }
        return $json | ConvertFrom-Json
    } finally {
        Pop-Location
        Remove-Item -LiteralPath $stderrPath -Force -ErrorAction SilentlyContinue
    }
}

function Get-JsonToolNames {
    param([object]$Node)

    $result = New-Object System.Collections.Generic.List[string]
    if ($null -eq $Node) { return @() }
    if ($Node -is [string]) { return @() }
    if ($Node -is [System.Collections.IEnumerable] -and -not ($Node -is [System.Management.Automation.PSCustomObject])) {
        foreach ($item in $Node) {
            foreach ($name in Get-JsonToolNames -Node $item) { $result.Add($name) }
        }
        return @($result)
    }
    if ($Node -is [System.Management.Automation.PSCustomObject]) {
        $properties = $Node.PSObject.Properties
        if ($properties['type'] -and $properties['name']) {
            $type = [string]$Node.type
            if ($type -eq 'function' -or $type -eq 'custom') {
                $result.Add([string]$Node.name)
            }
        }
        foreach ($property in $properties) {
            foreach ($name in Get-JsonToolNames -Node $property.Value) { $result.Add($name) }
        }
    }
    return @($result | Select-Object -Unique)
}

function Test-DirectToolSurface {
    $promptInput = Invoke-CodexJson -Arguments @('debug', 'prompt-input', 'tool-mode-probe')
    $names = @(Get-JsonToolNames -Node $promptInput)
    return [pscustomobject]@{
        Names = $names
        Direct = $names -contains 'exec_command'
        LegacyCustom = $names -contains 'exec'
    }
}

function Invoke-SelfTest {
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ('codex-toolmode-selftest-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $root -Force | Out-Null
    try {
        $sample = @"
model = "demo-model"
disable_response_storage = true
network_access = "enabled"
web_search = "live"
windows_wsl_setup_acknowledged = true
service_tier = "fast"
# model_catalog_json = "old.json"

[agents]
max_threads = 24
"max_concurrent_threads_per_session" = 999

[windows]
sandbox = "elevated"

[features]
goals = true
"@
        $catalogPath = Join-Path $root 'models-direct.json'
        $updated = Update-ConfigText -Text $sample -CatalogPath $catalogPath
        if ($updated -match 'disable_response_storage|network_access|windows_wsl_setup_acknowledged') { throw 'deprecated key survived' }
        if ($updated -match 'max_concurrent_threads_per_session') { throw 'duplicate agent limit survived' }
        if ($updated -match '(?m)^\[windows\]') { throw 'elevated Windows section survived' }
        if ($updated -notmatch 'model_catalog_json\s*=') { throw 'catalog path missing' }

        $crlfSample = $sample.Replace("`n", "`r`n")
        $crlfUpdated = Update-ConfigText -Text $crlfSample -CatalogPath $catalogPath
        if (-not $crlfUpdated.Contains("`r`n")) { throw 'CRLF line endings were not preserved' }

        $model = [pscustomobject]@{
            slug = 'demo-model'
            tool_mode = 'code_mode_only'
        }
        $direct = Convert-ModelToDirect -Model $model
        if ($direct.tool_mode -ne 'direct') { throw 'model tool mode was not updated' }

        Write-Result PASS 'Self-test passed (config cleanup, catalog injection, direct mode mutation)'
        return 0
    } catch {
        Write-Result FAIL ('Self-test failed: ' + $_.Exception.Message)
        return 1
    } finally {
        Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
    }
}

if ($SelfTest) { exit (Invoke-SelfTest) }

if ([string]::IsNullOrWhiteSpace($OutputCatalog)) {
    $OutputCatalog = Join-Path $CodexHome 'models-win-direct.json'
}
$configPath = Join-Path $CodexHome 'config.toml'
if (-not (Test-Path -LiteralPath $configPath)) {
    Write-Result FAIL ('missing config: ' + $configPath)
    exit 1
}

$commandInfo = Get-Command $CodexCommand -ErrorAction Stop
$script:CodexExecutable = $commandInfo.Source
if (-not $script:CodexExecutable) { $script:CodexExecutable = $commandInfo.Path }

Write-Host ''
Write-Host 'Codex tool-mode doctor'
Write-Host ('  config  : ' + $configPath)
Write-Host ('  catalog : ' + $OutputCatalog)
Write-Host ('  codex   : ' + $script:CodexExecutable)
Write-Host ''

$document = Read-TextDocument -Path $configPath
$modelSlug = Get-RootTomlString -Text $document.Text -Key 'model'
if ([string]::IsNullOrWhiteSpace($modelSlug)) {
    Write-Result FAIL 'config.toml has no top-level model slug'
    exit 1
}
Write-Result INFO ('active model: ' + $modelSlug)

$models = Invoke-CodexJson -Arguments @('debug', 'models')
$model = @($models.models | Where-Object { $_.slug -eq $modelSlug }) | Select-Object -First 1
if (-not $model) {
    Write-Result FAIL ('model not found in effective catalog: ' + $modelSlug)
    exit 1
}

$toolMode = if ($model.PSObject.Properties['tool_mode']) { [string]$model.tool_mode } else { 'direct (implicit)' }
Write-Result INFO ('tool mode  : ' + $toolMode)
foreach ($issue in Get-ConfigIssueNames -Text $document.Text) {
    Write-Result WARN ('config issue: ' + $issue)
}

$surface = Test-DirectToolSurface
Write-Result INFO ('tools      : ' + ($surface.Names -join ', '))
if ($surface.Direct -and -not $surface.LegacyCustom) {
    Write-Result PASS 'standard exec_command tool is active'
} elseif ($surface.Direct) {
    Write-Result WARN 'exec_command is active, but legacy custom exec is also present'
} elseif ($surface.LegacyCustom) {
    Write-Result FAIL 'only custom exec is active; incompatible third-party gateways will return incompatible payload'
} else {
    Write-Result FAIL 'no execution tool is present'
}

if (-not $Apply) {
    if ($toolMode -ne 'direct' -or -not $surface.Direct) {
        Write-Host ''
        Write-Host 'Run again with -Apply to generate a direct-mode catalog and update config.toml.'
    }
    if ($script:Failures -gt 0) { exit 1 }
    exit 0
}

$configBackup = Backup-File -Path $configPath
if (Test-Path -LiteralPath $OutputCatalog) {
    $catalogBackup = Backup-File -Path $OutputCatalog
    Write-Result INFO ('catalog backup: ' + $catalogBackup)
}

$directModel = Convert-ModelToDirect -Model $model
$directCatalog = [pscustomobject]@{ models = @($directModel) }
$catalogJson = $directCatalog | ConvertTo-Json -Depth 100
Write-TextDocument -Path $OutputCatalog -Text ($catalogJson + "`n") -HasBom $false

$updatedText = Update-ConfigText -Text $document.Text -CatalogPath $OutputCatalog
if (-not $updatedText.EndsWith("`n")) { $updatedText += $document.Newline }
Write-TextDocument -Path $configPath -Text $updatedText -HasBom $document.HasBom
Write-Result PASS ('config backup: ' + $configBackup)
Write-Result PASS 'wrote direct-mode model catalog and updated config.toml'

$verifySurface = Test-DirectToolSurface
Write-Result INFO ('post-repair tools: ' + ($verifySurface.Names -join ', '))
if (-not $verifySurface.Direct) {
    Write-Result FAIL 'post-repair prompt still lacks exec_command'
    exit 1
}
Write-Result PASS 'post-repair direct tool surface verified'

if ($RestartAppServer) {
    Push-Location $env:USERPROFILE
    try {
        $restartOutput = & $script:CodexExecutable app-server daemon restart 2>&1
        $restartExitCode = $LASTEXITCODE
    } finally {
        Pop-Location
    }
    if ($restartExitCode -ne 0) {
        Write-Result FAIL ('app-server restart failed: ' + (($restartOutput | Out-String).Trim()))
        exit 1
    }
    Write-Result PASS 'managed app-server daemon restarted'
    $versionOutput = & $script:CodexExecutable app-server daemon version 2>&1
    Write-Host (($versionOutput | Out-String).Trim())
}

Write-Host ''
Write-Host ('Summary: ' + $script:Failures + ' failure(s), ' + $script:Warnings + ' warning(s)')
if ($script:Failures -gt 0) { exit 1 }
exit 0
