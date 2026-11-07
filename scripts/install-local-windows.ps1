<#
.SYNOPSIS
Replace the local Codex Switch installation with this checkout's Windows MSVC build as one set.

.DESCRIPTION
The set is codex_switch.exe and the matching x64 WebView2Loader.dll in the install directory, plus the
runtime CLI copy <CODEX_HOME>\account_backup\windows\codex_switch_cli.exe when it exists. The desktop
"重启 Codex" shortcut and the codex shim run that copy, so replacing only the install directory leaves them
on the old build.

Every target is backed up to <InstallDir>\backup\deploy-<stamp> first. Any copy or hash failure restores the
whole set from that backup. A process running from a target path blocks the install; this script never
stops processes.
#>
[CmdletBinding()]
param(
    [string]$InstallDir = $env:CODEX_SWITCH_INSTALL_DIR,
    [string]$CodexHome = $env:CODEX_HOME,
    [string]$ReleaseRoot,
    [string]$LoaderPath
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

if ($PSVersionTable.PSVersion.Major -lt 7) {
    throw 'PowerShell 7 (pwsh) is required for local installation.'
}
if ([string]::IsNullOrWhiteSpace($InstallDir)) {
    throw 'InstallDir is required. Pass -InstallDir or set CODEX_SWITCH_INSTALL_DIR.'
}
if ([string]::IsNullOrWhiteSpace($CodexHome)) {
    $CodexHome = Join-Path $env:USERPROFILE '.codex'
}
$InstallDir = [IO.Path]::GetFullPath($InstallDir)
$CodexHome = [IO.Path]::GetFullPath($CodexHome)

$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not $ReleaseRoot) {
    $ReleaseRoot = Join-Path $repoRoot 'src-tauri\target\x86_64-pc-windows-msvc\release'
}

function Get-Sha256 {
    param([string]$Path)
    (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash
}

function Get-SourceRevision {
    param([string]$Root)

    $PSNativeCommandUseErrorActionPreference = $false
    $commit = git -C $Root rev-parse HEAD 2>$null
    if ($LASTEXITCODE -ne 0) {
        return [pscustomobject]@{ commit = $null; treeClean = $null }
    }
    $changes = git -C $Root status --porcelain --untracked-files=no 2>$null
    [pscustomobject]@{
        commit = "$commit".Trim()
        treeClean = if ($LASTEXITCODE -eq 0) { -not $changes } else { $null }
    }
}

$buildExe = Join-Path $ReleaseRoot 'codex_switch.exe'
if (-not (Test-Path -LiteralPath $buildExe -PathType Leaf)) {
    throw "Missing Windows release executable: $buildExe"
}
if (-not $LoaderPath) {
    $LoaderPath = Get-ChildItem -LiteralPath (Join-Path $ReleaseRoot 'build') -Recurse -Filter 'WebView2Loader.dll' -File |
        Where-Object { $_.FullName -like '*\out\x64\WebView2Loader.dll' } |
        Sort-Object LastWriteTimeUtc -Descending |
        Select-Object -First 1 -ExpandProperty FullName
}
if (-not $LoaderPath -or -not (Test-Path -LiteralPath $LoaderPath -PathType Leaf)) {
    throw 'Missing x64 WebView2Loader.dll. Build with npm run tauri:build:windows:portable first.'
}
$exeHash = Get-Sha256 $buildExe
$loaderHash = Get-Sha256 $LoaderPath

$targets = @(
    [pscustomobject]@{ role = 'exe'; target = (Join-Path $InstallDir 'codex_switch.exe'); source = $buildExe; buildHash = $exeHash }
    [pscustomobject]@{ role = 'loader'; target = (Join-Path $InstallDir 'WebView2Loader.dll'); source = $LoaderPath; buildHash = $loaderHash }
)
foreach ($target in $targets) {
    if (-not (Test-Path -LiteralPath $target.target -PathType Leaf)) {
        throw "No installed file at $($target.target). This script replaces an existing installation."
    }
}
$runtimeCli = Join-Path $CodexHome 'account_backup\windows\codex_switch_cli.exe'
$runtimeCliPresent = Test-Path -LiteralPath $runtimeCli -PathType Leaf
if ($runtimeCliPresent) {
    $targets += [pscustomobject]@{ role = 'runtimeCli'; target = $runtimeCli; source = $buildExe; buildHash = $exeHash }
}

$targetPaths = @($targets | ForEach-Object { $_.target })
$running = @(Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $processPath = $null
        try { $processPath = $_.Path } catch { $processPath = $null }
        $processPath -and ($targetPaths -contains $processPath)
    })
if ($running.Count -gt 0) {
    $list = ($running | ForEach-Object { "PID $($_.Id) ($($_.Path))" }) -join '; '
    throw "Close these processes before installing; they run files this install replaces: $list"
}

$backupDir = Join-Path $InstallDir ('backup\deploy-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Path $backupDir | Out-Null
foreach ($target in $targets) {
    $oldHash = Get-Sha256 $target.target
    $backup = Join-Path $backupDir (Split-Path -Leaf $target.target)
    Copy-Item -LiteralPath $target.target -Destination $backup
    if ((Get-Sha256 $backup) -ne $oldHash) {
        throw "Backup of $($target.target) does not match the original."
    }
    $target | Add-Member -NotePropertyName oldHash -NotePropertyValue $oldHash
    $target | Add-Member -NotePropertyName backup -NotePropertyValue $backup
    $target | Add-Member -NotePropertyName newHash -NotePropertyValue $null
}

try {
    foreach ($target in $targets) {
        Copy-Item -LiteralPath $target.source -Destination $target.target -Force
        $target.newHash = Get-Sha256 $target.target
        if ($target.newHash -ne $target.buildHash) {
            throw "Hash mismatch after copying $($target.target)."
        }
    }
} catch {
    $failure = $_.Exception.Message
    $rollbackErrors = @(foreach ($target in $targets) {
            try {
                Copy-Item -LiteralPath $target.backup -Destination $target.target -Force
                if ((Get-Sha256 $target.target) -ne $target.oldHash) {
                    "$($target.target): restored hash mismatch"
                }
            } catch {
                "$($target.target): $($_.Exception.Message)"
            }
        })
    $rollback = if ($rollbackErrors.Count) { 'failed: ' + ($rollbackErrors -join '; ') } else { 'succeeded' }
    throw "Install failed: $failure; backupDir=$backupDir; rollback=$rollback"
}

$revision = Get-SourceRevision -Root $repoRoot
[pscustomobject]@{
    status = 'installed'
    backupDir = $backupDir
    sourceCommit = $revision.commit
    sourceTreeClean = $revision.treeClean
    runtimeCli = [pscustomobject]@{ path = $runtimeCli; present = $runtimeCliPresent }
    files = @($targets | ForEach-Object {
            [pscustomobject]@{
                role = $_.role
                target = $_.target
                oldHash = $_.oldHash
                newHash = $_.newHash
                buildHash = $_.buildHash
            }
        })
} | ConvertTo-Json -Depth 4
