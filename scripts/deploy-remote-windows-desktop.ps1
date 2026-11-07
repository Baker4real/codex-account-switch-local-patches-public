[CmdletBinding()]
param(
    [string]$RemoteTarget = $env:CODEX_SWITCH_REMOTE_TARGET,
    [string]$RemoteDesktopLink = $env:CODEX_SWITCH_REMOTE_DESKTOP_LINK,
    [string]$RemoteStageRoot = $env:CODEX_REMOTE_STAGE_ROOT,
    [string]$ReleaseRoot,
    [string]$LoaderPath,
    [string]$EvidenceRoot = $env:CODEX_SWITCH_DEPLOY_EVIDENCE_ROOT,
    [string]$KnownHostsPath,
    [string]$IdentityFile,
    [string]$RemotePowerShellPath = $env:CODEX_SWITCH_REMOTE_POWERSHELL_PATH,
    [string]$TransferLedgerScript = $env:CODEX_SWITCH_TRANSFER_LEDGER_SCRIPT,
    [string]$PythonPath = $env:CODEX_SWITCH_PYTHON,
    [switch]$InspectOnly
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

if ($PSVersionTable.PSVersion.Major -lt 7) {
    throw 'PowerShell 7 (pwsh) is required for remote desktop deployment.'
}

if ([string]::IsNullOrWhiteSpace($RemotePowerShellPath)) {
    $RemotePowerShellPath = 'pwsh.exe'
}

if ([string]::IsNullOrWhiteSpace($PythonPath)) {
    $PythonPath = 'python'
}

# A remote whose OpenSSH default shell is cmd.exe truncates command lines past
# 8191 characters, and slightly-over commands fail without a clear error.
$MaxRemoteCommandLength = 8000

# CODEX_HOME as the remote user's shortcuts and shim see it. The runtime CLI
# there is what the desktop restart shortcut and the codex shim run.
$RemoteRuntimeCliResolver = @'
$codexHome = @($env:CODEX_HOME, [Environment]::GetEnvironmentVariable('CODEX_HOME', 'User')) | Where-Object { $_ } | Select-Object -First 1
if (-not $codexHome) { $codexHome = Join-Path $env:USERPROFILE '.codex' }
$runtimeCli = Join-Path $codexHome 'account_backup\windows\codex_switch_cli.exe'
'@

function Resolve-RepoRoot {
    return (Split-Path -Parent $PSScriptRoot)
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

function Quote-PSLiteral {
    param([AllowNull()][string]$Value)
    if ($null -eq $Value) {
        return "''"
    }

    return "'" + ($Value -replace "'", "''") + "'"
}

function ConvertTo-ScpRemotePath {
    param([string]$Path)
    return ($Path -replace '\\', '/')
}

function New-RunDirectory {
    param([string]$Root)

    New-Item -ItemType Directory -Force -Path $Root | Out-Null
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $path = Join-Path $Root "remote-desktop-deploy-$stamp"
    New-Item -ItemType Directory -Force -Path $path | Out-Null

    [pscustomobject]@{
        Stamp = $stamp
        Path = $path
    }
}

function Resolve-ReleaseArtifacts {
    param(
        [string]$Root,
        [string]$ExplicitLoaderPath
    )

    $exePath = Join-Path $Root 'codex_switch.exe'
    if (-not (Test-Path -LiteralPath $exePath)) {
        throw "Missing Windows release executable: $exePath"
    }

    $resolvedLoader = $ExplicitLoaderPath
    if (-not $resolvedLoader) {
        $buildRoot = Join-Path $Root 'build'
        if (-not (Test-Path -LiteralPath $buildRoot)) {
            throw "Missing Tauri build output directory: $buildRoot"
        }

        $resolvedLoader = Get-ChildItem -LiteralPath $buildRoot -Recurse -Filter 'WebView2Loader.dll' |
            Where-Object { $_.FullName -like '*\out\x64\WebView2Loader.dll' } |
            Sort-Object LastWriteTimeUtc -Descending |
            Select-Object -First 1 -ExpandProperty FullName
    }

    if (-not $resolvedLoader -or -not (Test-Path -LiteralPath $resolvedLoader)) {
        throw 'Missing x64 WebView2Loader.dll. Build with npm run tauri:build:windows:portable first.'
    }

    $exeHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $exePath).Hash
    $loaderHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $resolvedLoader).Hash

    [pscustomobject]@{
        ExePath = $exePath
        LoaderPath = $resolvedLoader
        ExeHash = $exeHash
        LoaderHash = $loaderHash
    }
}

function Invoke-CapturedProcess {
    param(
        [Parameter(Mandatory = $true)]
        [string]$FileName,

        [Parameter(Mandatory = $true)]
        [string[]]$Arguments,

        [string]$OutFile,

        [string]$ErrFile
    )

    # PowerShell 7 exposes ArgumentList so every SSH/SCP item remains a
    # discrete argument, including remote commands and paths with spaces.
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $FileName
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
    $psi.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)

    foreach ($argument in $Arguments) {
        [void]$psi.ArgumentList.Add($argument)
    }

    $process = [Diagnostics.Process]::Start($psi)
    $process.StandardInput.Close()
    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()
    $process.WaitForExit()

    $stdout = $stdoutTask.Result
    $stderr = $stderrTask.Result

    if ($OutFile) {
        [IO.File]::WriteAllText($OutFile, $stdout, [Text.UTF8Encoding]::new($false))
    }

    if ($ErrFile) {
        [IO.File]::WriteAllText($ErrFile, $stderr, [Text.UTF8Encoding]::new($false))
    }

    [pscustomobject]@{
        ExitCode = $process.ExitCode
        Stdout = $stdout
        Stderr = $stderr
    }
}

function Invoke-CheckedProcess {
    param(
        [Parameter(Mandatory = $true)]
        [string]$FileName,

        [Parameter(Mandatory = $true)]
        [string[]]$Arguments,

        [string]$OutFile,

        [string]$ErrFile
    )

    $result = Invoke-CapturedProcess -FileName $FileName -Arguments $Arguments -OutFile $OutFile -ErrFile $ErrFile
    if ($result.ExitCode -ne 0) {
        $detail = if ($result.Stderr) { $result.Stderr } else { $result.Stdout }
        throw "$FileName failed with exit code $($result.ExitCode). $detail"
    }

    return $result.Stdout
}

function Get-SshBaseArgs {
    param(
        [Parameter(Mandatory = $true)]
        [string]$KnownHosts,

        [Parameter(Mandatory = $true)]
        [string]$Identity
    )

    return @(
        '-i', $Identity,
        '-o', 'BatchMode=yes',
        '-o', 'IdentitiesOnly=yes',
        '-o', 'StrictHostKeyChecking=yes',
        '-o', "UserKnownHostsFile=$KnownHosts",
        '-o', 'ConnectTimeout=10',
        '-o', 'PasswordAuthentication=no',
        '-o', 'KbdInteractiveAuthentication=no'
    )
}

function Get-RemotePowerShellCommand {
    param(
        [Parameter(Mandatory = $true)]
        [string]$PowerShellPath,

        [Parameter(Mandatory = $true)]
        [string]$EncodedCommand
    )

    if ($PowerShellPath -match '["\r\n]') {
        throw 'RemotePowerShellPath must be a single executable path without quotes or line breaks.'
    }

    return '"{0}" -NoLogo -NoProfile -ExecutionPolicy Bypass -EncodedCommand {1}' -f $PowerShellPath, $EncodedCommand
}

function Invoke-RemotePowerShell {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Command,

        [Parameter(Mandatory = $true)]
        [string]$OutFile,

        [Parameter(Mandatory = $true)]
        [string]$ErrFile,

        [Parameter(Mandatory = $true)]
        [string]$KnownHosts
    )

    # OpenSSH can preserve remote Unicode paths, while a Windows console can
    # still decode the returned JSON with its active code page. Return the
    # remote stdout as UTF-8 base64 so evidence always retains the exact text.
    $transportCommand = @"
`$ErrorActionPreference = 'Stop'
`$ProgressPreference = 'SilentlyContinue'
`$WarningPreference = 'SilentlyContinue'
`$InformationPreference = 'SilentlyContinue'
`$result = & {
$Command
} | Out-String
`$payload = [Text.Encoding]::UTF8.GetBytes([string]`$result)
[Console]::Out.Write([Convert]::ToBase64String(`$payload))
"@
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($transportCommand))
    $remoteCommand = Get-RemotePowerShellCommand -PowerShellPath $RemotePowerShellPath -EncodedCommand $encoded
    if ($remoteCommand.Length -gt $MaxRemoteCommandLength) {
        throw "Remote command is $($remoteCommand.Length) characters; keep it at most $MaxRemoteCommandLength so cmd.exe on the remote cannot truncate it."
    }
    $arguments = @()
    $arguments += Get-SshBaseArgs -KnownHosts $KnownHosts -Identity $IdentityFile
    $arguments += @(
        $RemoteTarget,
        $remoteCommand
    )

    $encodedStdout = Invoke-CheckedProcess -FileName (Get-Command ssh).Source -Arguments $arguments -ErrFile $ErrFile
    $trimmedStdout = $encodedStdout.Trim()
    if ([string]::IsNullOrWhiteSpace($trimmedStdout)) {
        $stdout = ''
    } else {
        try {
            $stdout = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($trimmedStdout))
        } catch {
            throw "Remote PowerShell returned invalid UTF-8 base64 output: $($_.Exception.Message)"
        }
    }

    if ($OutFile) {
        [IO.File]::WriteAllText($OutFile, $stdout, [Text.UTF8Encoding]::new($false))
    }

    return $stdout
}

function Invoke-TimedScp {
    param(
        [Parameter(Mandatory = $true)]
        [string]$LocalPath,

        [Parameter(Mandatory = $true)]
        [string]$RemotePath,

        [Parameter(Mandatory = $true)]
        [string]$OutFile,

        [Parameter(Mandatory = $true)]
        [string]$ErrFile,

        [Parameter(Mandatory = $true)]
        [string]$KnownHosts
    )

    $arguments = @()
    $arguments += Get-SshBaseArgs -KnownHosts $KnownHosts -Identity $IdentityFile
    $arguments += @(
        $LocalPath,
        "${RemoteTarget}:$(ConvertTo-ScpRemotePath -Path $RemotePath)"
    )

    # The transfer ledger times the whole scp process, SSH handshake included.
    # A process that never starts keeps a null exit code.
    $exitCode = $null
    $stopwatch = [Diagnostics.Stopwatch]::StartNew()
    try {
        $exitCode = (Invoke-CapturedProcess -FileName (Get-Command scp).Source -Arguments $arguments -OutFile $OutFile -ErrFile $ErrFile).ExitCode
    } catch {
        [IO.File]::WriteAllText($ErrFile, $_.Exception.Message, [Text.UTF8Encoding]::new($false))
    } finally {
        $stopwatch.Stop()
    }

    [pscustomobject]@{
        ExitCode = $exitCode
        ElapsedSeconds = $stopwatch.Elapsed.TotalSeconds
    }
}

function Get-StagedFileProbe {
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$Paths,

        [Parameter(Mandatory = $true)]
        [string]$OutFile,

        [Parameter(Mandatory = $true)]
        [string]$ErrFile,

        [Parameter(Mandatory = $true)]
        [string]$KnownHosts
    )

    $pathList = ($Paths | ForEach-Object { Quote-PSLiteral -Value $_ }) -join ', '
    $command = @"
`$ErrorActionPreference = 'Stop'
@(foreach (`$path in @($pathList)) {
    `$exists = Test-Path -LiteralPath `$path -PathType Leaf
    [pscustomobject]@{
        path = `$path
        exists = `$exists
        length = if (`$exists) { (Get-Item -LiteralPath `$path).Length } else { 0 }
        hash = if (`$exists) { (Get-FileHash -Algorithm SHA256 -LiteralPath `$path).Hash } else { `$null }
    }
}) | ConvertTo-Json -Depth 3 -AsArray
"@

    # A failed probe leaves every attempt unverified instead of failing the
    # classification, so the ledger still records what is known.
    try {
        $json = Invoke-RemotePowerShell -Command $command -OutFile $OutFile -ErrFile $ErrFile -KnownHosts $KnownHosts
        return @($json | ConvertFrom-Json)
    } catch {
        [IO.File]::AppendAllText($ErrFile, "`n$($_.Exception.Message)", [Text.UTF8Encoding]::new($false))
        return $null
    }
}

function Get-ScpAttemptRecord {
    param(
        [Nullable[int]]$ExitCode,

        [Parameter(Mandatory = $true)]
        [long]$SourceBytes,

        [Parameter(Mandatory = $true)]
        [string]$SourceHash,

        [AllowNull()]
        [object]$Remote
    )

    # Status combinations follow the ssh-transfer-ledger status contract that
    # record_transfer_attempt.py enforces.
    if ($ExitCode -eq 0) {
        if ($null -eq $Remote) {
            return [pscustomobject]@{ status = 'verification-unavailable'; bytes = $SourceBytes; transferStarted = 'true'; bytesVerified = 'false'; integrityStatus = 'not-checked' }
        }
        if ($Remote.exists -and $Remote.hash -eq $SourceHash) {
            return [pscustomobject]@{ status = 'succeeded'; bytes = $SourceBytes; transferStarted = 'true'; bytesVerified = 'true'; integrityStatus = 'matched' }
        }
        return [pscustomobject]@{ status = 'integrity-failed'; bytes = [long]$Remote.length; transferStarted = 'true'; bytesVerified = 'true'; integrityStatus = 'mismatched' }
    }

    if ($null -eq $Remote) {
        return [pscustomobject]@{ status = 'failed-bytes-unverified'; bytes = 0; transferStarted = 'unknown'; bytesVerified = 'false'; integrityStatus = 'not-checked' }
    }
    if ($Remote.exists -and [long]$Remote.length -gt 0) {
        return [pscustomobject]@{ status = 'failed'; bytes = [long]$Remote.length; transferStarted = 'true'; bytesVerified = 'true'; integrityStatus = 'not-checked' }
    }
    return [pscustomobject]@{ status = 'failed-before-transfer'; bytes = 0; transferStarted = 'false'; bytesVerified = 'true'; integrityStatus = 'not-checked' }
}

function Add-TransferLedgerAttempt {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Id,

        [Parameter(Mandatory = $true)]
        [object]$Record,

        [Nullable[int]]$ExitCode,

        [Parameter(Mandatory = $true)]
        [double]$ElapsedSeconds
    )

    $arguments = @(
        $TransferLedgerScript,
        '--ledger', $ledgerPath,
        '--id', $Id,
        '--method', 'scp',
        '--status', $Record.status,
        '--bytes', [string]$Record.bytes,
        '--elapsed-seconds', [string]$ElapsedSeconds,
        '--transfer-started', $Record.transferStarted,
        '--bytes-verified', $Record.bytesVerified,
        '--integrity-status', $Record.integrityStatus
    )
    if ($null -ne $ExitCode) {
        $arguments += @('--exit-code', [string]$ExitCode)
    }

    $result = Invoke-CapturedProcess -FileName $python -Arguments $arguments
    if ($result.ExitCode -ne 0) {
        throw "Transfer ledger rejected attempt ${Id}: $($result.Stderr)"
    }
}

function New-InspectCommand {
    param([string]$DesktopLink)

    $linkLiteral = Quote-PSLiteral -Value $DesktopLink
    # The generated probe reads the shortcut through Shell.Application
    # (PIDL-based, Unicode end to end): the WScript.Shell shortcut pipeline
    # converts the .lnk path through the system ANSI codepage and corrupts
    # CJK shortcut names on non-CJK system locales.
    @"
`$ErrorActionPreference = 'Stop'
`$ProgressPreference = 'SilentlyContinue'
`$desktopLink = $linkLiteral
`$shortcut = `$null
if (Test-Path -LiteralPath `$desktopLink) {
    `$linkDir = [System.IO.Path]::GetDirectoryName(`$desktopLink)
    `$linkName = [System.IO.Path]::GetFileName(`$desktopLink)
    `$linkFolder = (New-Object -ComObject Shell.Application).NameSpace(`$linkDir)
    `$linkItem = if (`$linkFolder) { `$linkFolder.ParseName(`$linkName) } else { `$null }
    if (`$linkItem) { `$shortcut = `$linkItem.GetLink }
}
`$targetPath = if (`$shortcut) { `$shortcut.Path } else { `$null }
`$workingDirectory = if (`$shortcut) { `$shortcut.WorkingDirectory } else { `$null }
`$targetDir = if (`$targetPath) { Split-Path -Parent `$targetPath } else { `$null }
`$loaderPath = if (`$targetDir) { Join-Path `$targetDir 'WebView2Loader.dll' } else { `$null }
$RemoteRuntimeCliResolver
[pscustomobject]@{
    computerName = `$env:COMPUTERNAME
    desktopLink = `$desktopLink
    desktopLinkExists = Test-Path -LiteralPath `$desktopLink
    targetPath = `$targetPath
    targetExists = if (`$targetPath) { Test-Path -LiteralPath `$targetPath } else { `$false }
    workingDirectory = `$workingDirectory
    loaderPath = `$loaderPath
    loaderExists = if (`$loaderPath) { Test-Path -LiteralPath `$loaderPath } else { `$false }
    targetHash = if (`$targetPath -and (Test-Path -LiteralPath `$targetPath)) { (Get-FileHash -Algorithm SHA256 -LiteralPath `$targetPath).Hash } else { `$null }
    loaderHash = if (`$loaderPath -and (Test-Path -LiteralPath `$loaderPath)) { (Get-FileHash -Algorithm SHA256 -LiteralPath `$loaderPath).Hash } else { `$null }
    runtimeCliPath = `$runtimeCli
    runtimeCliExists = Test-Path -LiteralPath `$runtimeCli
    runtimeCliHash = if (Test-Path -LiteralPath `$runtimeCli) { (Get-FileHash -Algorithm SHA256 -LiteralPath `$runtimeCli).Hash } else { `$null }
} | ConvertTo-Json -Depth 5
"@
}

function Write-RemoteDeployFiles {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RunDir,

        [Parameter(Mandatory = $true)]
        [string]$StageDir,

        [Parameter(Mandatory = $true)]
        [object]$Artifacts,

        [Parameter(Mandatory = $true)]
        [string]$DesktopLink,

        [Parameter(Mandatory = $true)]
        [string]$Stamp,

        [Parameter(Mandatory = $true)]
        [object]$Revision
    )

    $configPath = Join-Path $RunDir 'remote-deploy-config.json'
    $scriptPath = Join-Path $RunDir 'remote-deploy-codex-switch.ps1'

    [pscustomobject]@{
        desktopLink = $DesktopLink
        stageDir = $StageDir
        expectedExeHash = $Artifacts.ExeHash
        expectedLoaderHash = $Artifacts.LoaderHash
        stamp = $Stamp
        sourceCommit = $Revision.commit
        sourceTreeClean = $Revision.treeClean
    } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $configPath -Encoding UTF8

    $remoteScript = @'
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$configPath = Join-Path $PSScriptRoot 'remote-deploy-config.json'
$config = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json

$stageExe = Join-Path $config.stageDir 'codex_switch.exe'
$stageLoader = Join-Path $config.stageDir 'WebView2Loader.dll'
if (-not (Test-Path -LiteralPath $stageExe)) { throw "Missing staged exe: $stageExe" }
if (-not (Test-Path -LiteralPath $stageLoader)) { throw "Missing staged loader: $stageLoader" }

$stageExeHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $stageExe).Hash
$stageLoaderHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $stageLoader).Hash
if ($stageExeHash -ne $config.expectedExeHash) { throw "Staged exe hash mismatch: $stageExeHash" }
if ($stageLoaderHash -ne $config.expectedLoaderHash) { throw "Staged loader hash mismatch: $stageLoaderHash" }

if (-not (Test-Path -LiteralPath $config.desktopLink)) {
    throw "Desktop shortcut not found: $($config.desktopLink)"
}

# Resolve the shortcut through Shell.Application (PIDL-based, Unicode end
# to end): the WScript.Shell shortcut pipeline converts the .lnk path
# through the system ANSI codepage and corrupts CJK shortcut names on
# non-CJK system locales.
$shortcut = $null
$linkDir = [System.IO.Path]::GetDirectoryName($config.desktopLink)
$linkName = [System.IO.Path]::GetFileName($config.desktopLink)
$linkFolder = (New-Object -ComObject Shell.Application).NameSpace($linkDir)
$linkItem = if ($linkFolder) { $linkFolder.ParseName($linkName) } else { $null }
if ($linkItem) { $shortcut = $linkItem.GetLink }
$targetExe = if ($shortcut) { $shortcut.Path } else { $null }
if ([string]::IsNullOrWhiteSpace($targetExe)) {
    throw "Desktop shortcut has no target path: $($config.desktopLink)"
}
if (-not (Test-Path -LiteralPath $targetExe)) {
    throw "Desktop shortcut target does not exist: $targetExe"
}

$targetDir = Split-Path -Parent $targetExe
$targetLoader = Join-Path $targetDir 'WebView2Loader.dll'

# The runtime CLI copy runs the restart shortcut and the codex shim. It is
# replaced with the same exe when present; a running copy (a shim-wrapped
# codex session) blocks the deployment before anything changes.
#RUNTIME_CLI_RESOLVER#
$hasRuntimeCli = Test-Path -LiteralPath $runtimeCli -PathType Leaf
if ($hasRuntimeCli) {
    $runtimeCliProcesses = @(
        Get-Process -Name 'codex_switch_cli' -ErrorAction SilentlyContinue | Where-Object {
            $runtimePath = $null
            try { $runtimePath = $_.Path } catch { $runtimePath = $null }
            $runtimePath -and [string]::Equals($runtimePath, $runtimeCli, [StringComparison]::OrdinalIgnoreCase)
        }
    )
    if ($runtimeCliProcesses.Count -gt 0) {
        $runtimeIds = ($runtimeCliProcesses | ForEach-Object { $_.Id }) -join ', '
        throw "Runtime CLI is in use by PID(s) $runtimeIds ($runtimeCli); nothing was changed. Close the codex sessions that run through it and retry."
    }
}

$backupDir = Join-Path $targetDir ("backup\deploy-" + $config.stamp)
New-Item -ItemType Directory -Force -Path $backupDir | Out-Null

$beforeExeHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $targetExe).Hash
$hadOriginalLoader = Test-Path -LiteralPath $targetLoader
$beforeLoaderHash = if ($hadOriginalLoader) { (Get-FileHash -Algorithm SHA256 -LiteralPath $targetLoader).Hash } else { $null }
$beforeRuntimeCliHash = if ($hasRuntimeCli) { (Get-FileHash -Algorithm SHA256 -LiteralPath $runtimeCli).Hash } else { $null }
$backupExe = Join-Path $backupDir 'codex_switch.exe'
$backupLoader = Join-Path $backupDir 'WebView2Loader.dll'
$backupRuntimeCli = Join-Path $backupDir 'codex_switch_cli.exe'

Copy-Item -LiteralPath $targetExe -Destination $backupExe -Force
if ($hadOriginalLoader) {
    Copy-Item -LiteralPath $targetLoader -Destination $backupLoader -Force
}
if ($hasRuntimeCli) {
    Copy-Item -LiteralPath $runtimeCli -Destination $backupRuntimeCli -Force
}

function Get-TargetProcesses {
    param([string]$TargetExe)

    @(
        Get-Process -Name 'codex_switch' -ErrorAction SilentlyContinue | Where-Object {
            $processPath = $null
            try { $processPath = $_.Path } catch { $processPath = $null }
            $processPath -and [string]::Equals($processPath, $TargetExe, [StringComparison]::OrdinalIgnoreCase)
        }
    )
}

$stopped = @()
Get-TargetProcesses -TargetExe $targetExe | ForEach-Object {
    $processId = $_.Id
    $processPath = $_.Path
    $stopped += [pscustomobject]@{ id = $processId; path = $processPath }
    Stop-Process -Id $processId -Force -ErrorAction SilentlyContinue
    Wait-Process -Id $processId -Timeout 15 -ErrorAction SilentlyContinue
    if (Get-Process -Id $processId -ErrorAction SilentlyContinue) {
        throw "Target process did not exit after Stop-Process: PID $processId ($processPath)"
    }
}

$remainingTargetProcesses = @(Get-TargetProcesses -TargetExe $targetExe)
if ($remainingTargetProcesses.Count -gt 0) {
    $remainingIds = ($remainingTargetProcesses | ForEach-Object { $_.Id }) -join ', '
    throw "Target process still running before deployment copy: PID(s) $remainingIds ($targetExe)"
}

$afterRuntimeCliHash = $null
try {
    Copy-Item -LiteralPath $stageExe -Destination $targetExe -Force
    Copy-Item -LiteralPath $stageLoader -Destination $targetLoader -Force
    if ($hasRuntimeCli) {
        Copy-Item -LiteralPath $stageExe -Destination $runtimeCli -Force
    }

    $afterExeHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $targetExe).Hash
    $afterLoaderHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $targetLoader).Hash
    if ($afterExeHash -ne $config.expectedExeHash) { throw "Target exe hash mismatch after copy: $afterExeHash" }
    if ($afterLoaderHash -ne $config.expectedLoaderHash) { throw "Target loader hash mismatch after copy: $afterLoaderHash" }
    if ($hasRuntimeCli) {
        $afterRuntimeCliHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $runtimeCli).Hash
        if ($afterRuntimeCliHash -ne $config.expectedExeHash) { throw "Runtime CLI hash mismatch after copy: $afterRuntimeCliHash" }
    }
} catch {
    $deployError = $_.Exception.Message
    $rollbackStatus = 'started'
    try {
        Copy-Item -LiteralPath $backupExe -Destination $targetExe -Force
        $restoredExeHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $targetExe).Hash
        if ($restoredExeHash -ne $beforeExeHash) {
            throw "Restored executable hash mismatch: $restoredExeHash"
        }

        if (-not $hadOriginalLoader) {
            if (Test-Path -LiteralPath $targetLoader) {
                Remove-Item -LiteralPath $targetLoader -Force
            }
            if (Test-Path -LiteralPath $targetLoader) {
                throw "Restored loader state mismatch: expected no file at $targetLoader"
            }
        } else {
            Copy-Item -LiteralPath $backupLoader -Destination $targetLoader -Force
            $restoredLoaderHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $targetLoader).Hash
            if ($restoredLoaderHash -ne $beforeLoaderHash) {
                throw "Restored loader hash mismatch: $restoredLoaderHash"
            }
        }

        if ($hasRuntimeCli) {
            Copy-Item -LiteralPath $backupRuntimeCli -Destination $runtimeCli -Force
            $restoredRuntimeCliHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $runtimeCli).Hash
            if ($restoredRuntimeCliHash -ne $beforeRuntimeCliHash) {
                throw "Restored runtime CLI hash mismatch: $restoredRuntimeCliHash"
            }
        }
        $rollbackStatus = 'succeeded'
    } catch {
        $rollbackStatus = "failed: $($_.Exception.Message)"
    }
    throw "Deployment failed: $deployError; backupDir=$backupDir; rollback=$rollbackStatus"
}

[pscustomobject]@{
    computerName = $env:COMPUTERNAME
    desktopLink = $config.desktopLink
    targetExe = $targetExe
    targetLoader = $targetLoader
    workingDirectory = $shortcut.WorkingDirectory
    stageDir = $config.stageDir
    backupDir = $backupDir
    stoppedProcesses = $stopped
    beforeExeHash = $beforeExeHash
    beforeLoaderHash = $beforeLoaderHash
    afterExeHash = $afterExeHash
    afterLoaderHash = $afterLoaderHash
    runtimeCli = $runtimeCli
    runtimeCliPresent = $hasRuntimeCli
    beforeRuntimeCliHash = $beforeRuntimeCliHash
    afterRuntimeCliHash = $afterRuntimeCliHash
} | ConvertTo-Json -Depth 8
'@
    $remoteScript.Replace('#RUNTIME_CLI_RESOLVER#', $RemoteRuntimeCliResolver) |
        Set-Content -LiteralPath $scriptPath -Encoding UTF8

    [pscustomobject]@{
        ConfigPath = $configPath
        ScriptPath = $scriptPath
    }
}

$repoRoot = Resolve-RepoRoot
if ([string]::IsNullOrWhiteSpace($RemoteTarget)) {
    throw 'RemoteTarget is required. Pass -RemoteTarget or set CODEX_SWITCH_REMOTE_TARGET.'
}
if ([string]::IsNullOrWhiteSpace($RemoteDesktopLink)) {
    throw 'RemoteDesktopLink is required. Pass -RemoteDesktopLink or set CODEX_SWITCH_REMOTE_DESKTOP_LINK.'
}
if (-not $InspectOnly -and [string]::IsNullOrWhiteSpace($RemoteStageRoot)) {
    throw 'RemoteStageRoot is required. Pass -RemoteStageRoot or set CODEX_REMOTE_STAGE_ROOT.'
}
if ([string]::IsNullOrWhiteSpace($EvidenceRoot)) {
    throw 'EvidenceRoot is required. Pass -EvidenceRoot or set CODEX_SWITCH_DEPLOY_EVIDENCE_ROOT.'
}
if (-not $ReleaseRoot) {
    $ReleaseRoot = Join-Path $repoRoot 'src-tauri\target\x86_64-pc-windows-msvc\release'
}

if ([string]::IsNullOrWhiteSpace($KnownHostsPath)) {
    throw 'KnownHostsPath is required. Pass the direction-specific known_hosts file explicitly.'
}
if (-not (Test-Path -LiteralPath $KnownHostsPath -PathType Leaf)) {
    throw "KnownHostsPath does not exist: $KnownHostsPath"
}
if ([string]::IsNullOrWhiteSpace($IdentityFile)) {
    throw 'IdentityFile is required. Pass the direction-specific SSH private key explicitly.'
}
if (-not (Test-Path -LiteralPath $IdentityFile -PathType Leaf)) {
    throw "IdentityFile does not exist: $IdentityFile"
}

# Every scp of a deployment is recorded in the run's transfer ledger by the
# ssh-transfer-ledger skill's record_transfer_attempt.py.
$python = $null
if (-not $InspectOnly) {
    if ([string]::IsNullOrWhiteSpace($TransferLedgerScript)) {
        throw 'TransferLedgerScript is required for deploy. Pass -TransferLedgerScript or set CODEX_SWITCH_TRANSFER_LEDGER_SCRIPT to record_transfer_attempt.py from the ssh-transfer-ledger skill.'
    }
    if (-not (Test-Path -LiteralPath $TransferLedgerScript -PathType Leaf)) {
        throw "TransferLedgerScript does not exist: $TransferLedgerScript"
    }
    $python = Get-Command $PythonPath -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1 -ExpandProperty Source
    if (-not $python) {
        throw "Python was not found: $PythonPath. Pass -PythonPath or set CODEX_SWITCH_PYTHON."
    }
}

$run = New-RunDirectory -Root $EvidenceRoot

$inspectCommand = New-InspectCommand -DesktopLink $RemoteDesktopLink
$inspectBeforePath = Join-Path $run.Path 'inspect-before.json'
$inspectBeforeErrPath = Join-Path $run.Path 'inspect-before.stderr.txt'
$inspectBefore = Invoke-RemotePowerShell -Command $inspectCommand -OutFile $inspectBeforePath -ErrFile $inspectBeforeErrPath -KnownHosts $KnownHostsPath

if ($InspectOnly) {
    [pscustomobject]@{
        mode = 'inspect'
        evidenceDir = $run.Path
        remoteTarget = $RemoteTarget
        inspect = ($inspectBefore | ConvertFrom-Json)
    } | ConvertTo-Json -Depth 8
    return
}

$artifacts = Resolve-ReleaseArtifacts -Root $ReleaseRoot -ExplicitLoaderPath $LoaderPath
$revision = Get-SourceRevision -Root $repoRoot
$remoteStageDir = ($RemoteStageRoot.TrimEnd([char[]]@('\', '/')) + '\' + $run.Stamp)
$createStageCommand = @"
`$ErrorActionPreference = 'Stop'
`$ProgressPreference = 'SilentlyContinue'
New-Item -ItemType Directory -Force -Path $(Quote-PSLiteral -Value $remoteStageDir) | Out-Null
"@

Invoke-RemotePowerShell -Command $createStageCommand -OutFile (Join-Path $run.Path 'create-stage.stdout.txt') -ErrFile (Join-Path $run.Path 'create-stage.stderr.txt') -KnownHosts $KnownHostsPath | Out-Null

$remoteFiles = Write-RemoteDeployFiles -RunDir $run.Path -StageDir $remoteStageDir -Artifacts $artifacts -DesktopLink $RemoteDesktopLink -Stamp $run.Stamp -Revision $revision

$ledgerPath = Join-Path $run.Path 'transfer-attempts.json'
$ledgerPreflight = Invoke-CapturedProcess -FileName $python -Arguments @($TransferLedgerScript, '--preflight', '--ledger', $ledgerPath, '--method', 'scp')
if ($ledgerPreflight.ExitCode -ne 0) {
    throw "Transfer ledger preflight failed: $($ledgerPreflight.Stderr)"
}

$uploads = @(
    [pscustomobject]@{ Name = 'exe'; LocalPath = $artifacts.ExePath; RemoteName = 'codex_switch.exe' }
    [pscustomobject]@{ Name = 'loader'; LocalPath = $artifacts.LoaderPath; RemoteName = 'WebView2Loader.dll' }
    [pscustomobject]@{ Name = 'config'; LocalPath = $remoteFiles.ConfigPath; RemoteName = 'remote-deploy-config.json' }
    [pscustomobject]@{ Name = 'script'; LocalPath = $remoteFiles.ScriptPath; RemoteName = 'remote-deploy-codex-switch.ps1' }
)
$attempted = [Collections.Generic.List[object]]::new()
foreach ($upload in $uploads) {
    $remotePath = Join-Path $remoteStageDir $upload.RemoteName
    $timing = Invoke-TimedScp -LocalPath $upload.LocalPath -RemotePath $remotePath -OutFile (Join-Path $run.Path "copy-$($upload.Name).stdout.txt") -ErrFile (Join-Path $run.Path "copy-$($upload.Name).stderr.txt") -KnownHosts $KnownHostsPath
    $attempted.Add([pscustomobject]@{
            Name = $upload.Name
            RemotePath = $remotePath
            SourceBytes = (Get-Item -LiteralPath $upload.LocalPath).Length
            SourceHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $upload.LocalPath).Hash
            ExitCode = $timing.ExitCode
            ElapsedSeconds = $timing.ElapsedSeconds
        })
    if ($timing.ExitCode -ne 0) {
        break
    }
}

$stagedProbe = Get-StagedFileProbe -Paths @($attempted | ForEach-Object { $_.RemotePath }) -OutFile (Join-Path $run.Path 'stage-probe.json') -ErrFile (Join-Path $run.Path 'stage-probe.stderr.txt') -KnownHosts $KnownHostsPath
$failedUploads = @(foreach ($attempt in $attempted) {
        $remote = $null
        if ($stagedProbe) {
            $remote = $stagedProbe | Where-Object { $_.path -eq $attempt.RemotePath } | Select-Object -First 1
        }
        $record = Get-ScpAttemptRecord -ExitCode $attempt.ExitCode -SourceBytes $attempt.SourceBytes -SourceHash $attempt.SourceHash -Remote $remote
        Add-TransferLedgerAttempt -Id "$($run.Stamp)-$($attempt.Name)" -Record $record -ExitCode $attempt.ExitCode -ElapsedSeconds $attempt.ElapsedSeconds
        if ($record.status -ne 'succeeded') {
            "$($attempt.Name)=$($record.status)"
        }
    })
if ($failedUploads.Count -gt 0 -or $attempted.Count -lt $uploads.Count) {
    throw "Upload to the remote stage failed ($($failedUploads -join ', ')); nothing on the remote was replaced. Ledger: $ledgerPath"
}

$deployCommand = "& $(Quote-PSLiteral -Value (Join-Path $remoteStageDir 'remote-deploy-codex-switch.ps1'))"
$deployResultPath = Join-Path $run.Path 'deploy-result.json'
$deployErrPath = Join-Path $run.Path 'deploy-result.stderr.txt'
$deployResult = Invoke-RemotePowerShell -Command $deployCommand -OutFile $deployResultPath -ErrFile $deployErrPath -KnownHosts $KnownHostsPath

$inspectAfterPath = Join-Path $run.Path 'inspect-after.json'
$inspectAfterErrPath = Join-Path $run.Path 'inspect-after.stderr.txt'
$inspectAfter = Invoke-RemotePowerShell -Command $inspectCommand -OutFile $inspectAfterPath -ErrFile $inspectAfterErrPath -KnownHosts $KnownHostsPath
$inspectAfterObject = $inspectAfter | ConvertFrom-Json

# Independent readback: every file of the set must now hold this build.
$readbackMatches = $inspectAfterObject.targetHash -eq $artifacts.ExeHash -and
    $inspectAfterObject.loaderHash -eq $artifacts.LoaderHash -and
    (-not $inspectAfterObject.runtimeCliExists -or $inspectAfterObject.runtimeCliHash -eq $artifacts.ExeHash)

$summaryJson = [pscustomobject]@{
    mode = 'deploy'
    evidenceDir = $run.Path
    remoteTarget = $RemoteTarget
    sourceCommit = $revision.commit
    sourceTreeClean = $revision.treeClean
    localExe = $artifacts.ExePath
    localLoader = $artifacts.LoaderPath
    localExeHash = $artifacts.ExeHash
    localLoaderHash = $artifacts.LoaderHash
    transferLedger = $ledgerPath
    readbackMatches = $readbackMatches
    inspectBefore = ($inspectBefore | ConvertFrom-Json)
    deploy = ($deployResult | ConvertFrom-Json)
    inspectAfter = $inspectAfterObject
} | ConvertTo-Json -Depth 10
[IO.File]::WriteAllText((Join-Path $run.Path 'deploy-summary.json'), $summaryJson, [Text.UTF8Encoding]::new($false))
$summaryJson

if (-not $readbackMatches) {
    throw "Post-deploy readback does not match the local build; see $inspectAfterPath."
}
