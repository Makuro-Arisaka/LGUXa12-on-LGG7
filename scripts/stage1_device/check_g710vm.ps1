<#
.SYNOPSIS
    Inspects a connected LG G7 ThinQ (LM-G710VM / judyln) via ADB and/or Fastboot.

.DESCRIPTION
    Dynamically reads configuration constants from config.env, probes the device
    over ADB and Fastboot (supporting partial/offline/dry-run modes gracefully),
    checks active slot, firmware lineage (stock VZW vs cross-flashed ULM/EM/EMW/N/LAO),
    applies a hard safety warning if G710TM is detected, verifies partition sizes
    against TARGET_SYSTEM_MAX_BYTES / TARGET_VENDOR_MAX_BYTES / TARGET_BOOT_MAX_BYTES,
    and writes structured JSON and Markdown reports into artifacts/logs/.

.PARAMETER ConfigPath
    Path to config.env. Defaults to <repo_root>\config.env.

.PARAMETER AdbPath
    Optional explicit path to adb executable.

.PARAMETER FastbootPath
    Optional explicit path to fastboot executable.

.PARAMETER Serial
    Optional device serial passed as -s <serial> to adb and fastboot.

.PARAMETER OutputDir
    Optional override for report output directory. Defaults to LOGS_DIR from config.env.

.PARAMETER DryRun
    Skips live adb/fastboot device queries and generates an offline dry-run report.

.PARAMETER Strict
    Exit with code 1 if verdict is FAIL_FLASH_REQUIRED or INCOMPLETE_OFFLINE.
    (BLOCKED_G710TM always exits with code 2.)
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = '',
    [string]$AdbPath = '',
    [string]$FastbootPath = '',
    [string]$Serial = '',
    [string]$OutputDir = '',
    [switch]$DryRun,
    [switch]$Strict
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-RepoRoot {
    $stageDir = $PSScriptRoot
    if ([string]::IsNullOrWhiteSpace($stageDir)) {
        $stageDir = Split-Path -Parent $MyInvocation.MyCommand.Path
    }
    $scriptsDir = Split-Path -Parent $stageDir
    return (Split-Path -Parent $scriptsDir)
}

function Read-ConfigEnv {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "config.env not found at: $Path"
    }

    $cfg = @{}
    $lines = [System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::UTF8)
    foreach ($rawLine in $lines) {
        $line = $rawLine.Trim()
        if ($line.Length -eq 0 -or $line.StartsWith('#')) {
            continue
        }
        $eqIdx = $line.IndexOf('=')
        if ($eqIdx -lt 1) {
            continue
        }
        $key = $line.Substring(0, $eqIdx).Trim()
        $val = $line.Substring($eqIdx + 1).Trim()
        if ($val.Length -ge 2) {
            if (($val.StartsWith('"') -and $val.EndsWith('"')) -or ($val.StartsWith("'") -and $val.EndsWith("'"))) {
                $val = $val.Substring(1, $val.Length - 2)
            }
        }
        $cfg[$key] = $val
    }
    return $cfg
}

function Get-ConfigValue {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Config,
        [Parameter(Mandatory = $true)][string]$Key,
        [switch]$Required,
        [string]$Default = ''
    )
    if ($Config.ContainsKey($Key) -and -not [string]::IsNullOrWhiteSpace([string]$Config[$Key])) {
        return [string]$Config[$Key]
    }
    if ($Required) {
        throw "Missing required key '$Key' in config.env"
    }
    return $Default
}

function Resolve-RepoPath {
    param(
        [Parameter(Mandatory = $true)][string]$BaseDir,
        [Parameter(Mandatory = $true)][string]$TargetPath
    )
    if ([System.IO.Path]::IsPathRooted($TargetPath)) {
        return $TargetPath
    }
    $normalized = $TargetPath.Replace('/', [System.IO.Path]::DirectorySeparatorChar)
    return (Join-Path $BaseDir $normalized)
}

function Resolve-ToolExecutable {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [string]$OverridePath,
        [string]$RepoRoot,
        [string]$ToolsDir
    )
    if (-not [string]::IsNullOrWhiteSpace($OverridePath)) {
        if (Test-Path -LiteralPath $OverridePath -PathType Leaf) {
            return (Resolve-Path -LiteralPath $OverridePath).Path
        }
        throw "Explicit override path for '$Name' not found: $OverridePath"
    }

    $cmd = Get-Command -Name $Name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $cmd) {
        return $cmd.Source
    }

    $exeName = $Name
    if (-not $exeName.EndsWith('.exe', [System.StringComparison]::OrdinalIgnoreCase)) {
        $exeName = $Name + '.exe'
    }

    $candidates = New-Object 'System.Collections.Generic.List[string]'
    if (-not [string]::IsNullOrWhiteSpace($ToolsDir)) {
        $candidates.Add((Join-Path (Join-Path $ToolsDir 'platform-tools') $exeName))
        $candidates.Add((Join-Path (Join-Path $ToolsDir 'bin') $exeName))
    }
    if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
        $candidates.Add((Join-Path (Join-Path (Join-Path $env:LOCALAPPDATA 'Android') 'Sdk') (Join-Path 'platform-tools' $exeName)))
    }
    if (-not [string]::IsNullOrWhiteSpace($env:ANDROID_HOME)) {
        $candidates.Add((Join-Path (Join-Path $env:ANDROID_HOME 'platform-tools') $exeName))
    }
    if (-not [string]::IsNullOrWhiteSpace($env:ANDROID_SDK_ROOT)) {
        $candidates.Add((Join-Path (Join-Path $env:ANDROID_SDK_ROOT 'platform-tools') $exeName))
    }
    $candidates.Add((Join-Path (Join-Path $RepoRoot 'platform-tools') $exeName))

    foreach ($cand in $candidates) {
        if (Test-Path -LiteralPath $cand -PathType Leaf) {
            return $cand
        }
    }
    return ''
}

function Escape-ProcessArgument {
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Arg)
    if ($Arg.Length -eq 0) {
        return '""'
    }
    if ($Arg -notmatch '[\s"]') {
        return $Arg
    }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $backslashes = 0
    for ($i = 0; $i -lt $Arg.Length; $i++) {
        $ch = $Arg[$i]
        if ($ch -eq '\') {
            $backslashes++
        } elseif ($ch -eq '"') {
            [void]$sb.Append('\', ($backslashes * 2 + 1))
            [void]$sb.Append('"')
            $backslashes = 0
        } else {
            if ($backslashes -gt 0) {
                [void]$sb.Append('\', $backslashes)
                $backslashes = 0
            }
            [void]$sb.Append($ch)
        }
    }
    if ($backslashes -gt 0) {
        [void]$sb.Append('\', ($backslashes * 2))
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Invoke-ExternalTool {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$Arguments = @(),
        [int]$TimeoutMs = 15000
    )

    $argParts = New-Object 'System.Collections.Generic.List[string]'
    foreach ($a in $Arguments) {
        $argParts.Add((Escape-ProcessArgument -Arg ([string]$a)))
    }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = [string]::Join(' ', $argParts.ToArray())
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi

    $timedOut = $false
    try {
        [void]$proc.Start()
        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        $stderrTask = $proc.StandardError.ReadToEndAsync()
        $exited = $proc.WaitForExit($TimeoutMs)
        if (-not $exited) {
            $timedOut = $true
            try { $proc.Kill() } catch {}
            $stdout = ''
            $stderr = "Timed out after $TimeoutMs ms"
            $exitCode = -1
        } else {
            $stdout = $stdoutTask.Result
            $stderr = $stderrTask.Result
            $exitCode = $proc.ExitCode
        }
    } finally {
        $proc.Dispose()
    }

    return [PSCustomObject]@{
        ExitCode = $exitCode
        StdOut   = $stdout
        StdErr   = $stderr
        TimedOut = $timedOut
    }
}

function Write-Utf8NoBom {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Content
    )
    $parent = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($parent) -and -not (Test-Path -LiteralPath $parent -PathType Container)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Content, $enc)
}

function Get-AdbProp {
    param(
        [string]$Exe,
        [string[]]$BaseArgs,
        [string]$PropName
    )
    $callArgs = @()
    $callArgs += $BaseArgs
    $callArgs += @('shell', 'getprop', $PropName)
    $res = Invoke-ExternalTool -FilePath $Exe -Arguments $callArgs -TimeoutMs 10000
    if ($res.ExitCode -eq 0 -and -not $res.TimedOut) {
        return $res.StdOut.Trim()
    }
    return ''
}

function Get-FastbootVar {
    param(
        [string]$Exe,
        [string[]]$BaseArgs,
        [string]$VarName
    )
    $callArgs = @()
    $callArgs += $BaseArgs
    $callArgs += @('getvar', $VarName)
    $res = Invoke-ExternalTool -FilePath $Exe -Arguments $callArgs -TimeoutMs 10000
    $combined = ($res.StdOut + "`n" + $res.StdErr).Replace("`r`n", "`n").Replace("`r", "`n")
    $pattern = '(?m)^\s*' + [regex]::Escape($VarName) + ':\s*(.+?)\s*$'
    $m = [regex]::Match($combined, $pattern)
    if ($m.Success) {
        return $m.Groups[1].Value.Trim()
    }
    # Handle case where fastboot prints "(bootloader) var: value"
    $patternBl = '(?m)^\s*\(bootloader\)\s*' + [regex]::Escape($VarName) + ':\s*(.+?)\s*$'
    $m2 = [regex]::Match($combined, $patternBl)
    if ($m2.Success) {
        return $m2.Groups[1].Value.Trim()
    }
    return ''
}

function ConvertTo-Int64Size {
    param([string]$Raw)
    if ([string]::IsNullOrWhiteSpace($Raw)) {
        return $null
    }
    $s = $Raw.Trim()
    if ($s -match '^0x([0-9a-fA-F]+)$') {
        try {
            return [System.Convert]::ToInt64($matches[1], 16)
        } catch {
            return $null
        }
    }
    if ($s -match '^([0-9]+)$') {
        try {
            return [System.Convert]::ToInt64($matches[1], 10)
        } catch {
            return $null
        }
    }
    return $null
}

function Format-Bytes {
    param($Bytes)
    if ($null -eq $Bytes) {
        return 'N/A'
    }
    $b = [int64]$Bytes
    $gib = [math]::Round($b / 1073741824.0, 3)
    $mib = [math]::Round($b / 1048576.0, 2)
    return ('{0:N0} B ({1} MiB / {2} GiB)' -f $b, $mib, $gib)
}

function Normalize-Slot {
    param([string]$RawSlot)
    if ([string]::IsNullOrWhiteSpace($RawSlot)) {
        return ''
    }
    $s = $RawSlot.Trim().ToLowerInvariant()
    if ($s -eq '_a' -or $s -eq 'a') { return '_a' }
    if ($s -eq '_b' -or $s -eq 'b') { return '_b' }
    return $s
}

function Get-SwVersionToken {
    param([string]$SwVersion)
    if ([string]::IsNullOrWhiteSpace($SwVersion)) {
        return ''
    }
    # Typical LG format: G710VM30d, G710EM30f, G710ULM20e, V30d, 30d
    $m = [regex]::Match($SwVersion.Trim(), '([0-9]{2}[a-zA-Z])')
    if ($m.Success) {
        return $m.Groups[1].Value.ToLowerInvariant()
    }
    return ''
}

function Get-MajorAndroidVersion {
    param([string]$Release)
    if ([string]::IsNullOrWhiteSpace($Release)) {
        return $null
    }
    $m = [regex]::Match($Release.Trim(), '^([0-9]+)')
    if ($m.Success) {
        return [int]$m.Groups[1].Value
    }
    return $null
}

# --- Main ---
$repoRoot = Get-RepoRoot
if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path $repoRoot 'config.env'
}
$cfg = Read-ConfigEnv -Path $ConfigPath

$targetDevice = Get-ConfigValue -Config $cfg -Key 'TARGET_DEVICE' -Required
$targetModel = Get-ConfigValue -Config $cfg -Key 'TARGET_MODEL' -Required
$targetSoc = Get-ConfigValue -Config $cfg -Key 'TARGET_SOC' -Default 'sdm845'
$targetSystemMaxBytes = [int64](Get-ConfigValue -Config $cfg -Key 'TARGET_SYSTEM_MAX_BYTES' -Required)
$targetSystemBudgetBytes = [int64](Get-ConfigValue -Config $cfg -Key 'TARGET_SYSTEM_BUDGET_BYTES' -Required)
$targetVendorMaxBytes = [int64](Get-ConfigValue -Config $cfg -Key 'TARGET_VENDOR_MAX_BYTES' -Required)
$targetBootMaxBytes = [int64](Get-ConfigValue -Config $cfg -Key 'TARGET_BOOT_MAX_BYTES' -Required)
$minStockAndroid = [int](Get-ConfigValue -Config $cfg -Key 'MIN_STOCK_ANDROID' -Required)
$recommendedPrefixesRaw = Get-ConfigValue -Config $cfg -Key 'RECOMMENDED_STOCK_SW_PREFIXES' -Required
$recommendedPrefixes = @()
foreach ($tok in $recommendedPrefixesRaw.Split(',')) {
    $t = $tok.Trim().ToLowerInvariant()
    if ($t.Length -gt 0) { $recommendedPrefixes += $t }
}
$toolsDirRel = Get-ConfigValue -Config $cfg -Key 'TOOLS_DIR' -Default 'artifacts/tools'
$toolsDir = Resolve-RepoPath -BaseDir $repoRoot -TargetPath $toolsDirRel

if ([string]::IsNullOrWhiteSpace($OutputDir)) {
    $logsDirRel = Get-ConfigValue -Config $cfg -Key 'LOGS_DIR' -Default 'artifacts/logs'
    $OutputDir = Resolve-RepoPath -BaseDir $repoRoot -TargetPath $logsDirRel
}
if (-not (Test-Path -LiteralPath $OutputDir -PathType Container)) {
    New-Item -ItemType Directory -Path $OutputDir -Force | Out-Null
}

$now = Get-Date
$timestamp = $now.ToString('yyyyMMdd_HHmmss')
$isoTime = $now.ToString('yyyy-MM-ddTHH:mm:sszzz')

$resolvedAdb = Resolve-ToolExecutable -Name 'adb' -OverridePath $AdbPath -RepoRoot $repoRoot -ToolsDir $toolsDir
$resolvedFastboot = Resolve-ToolExecutable -Name 'fastboot' -OverridePath $FastbootPath -RepoRoot $repoRoot -ToolsDir $toolsDir

$warnings = New-Object 'System.Collections.Generic.List[string]'
$errors = New-Object 'System.Collections.Generic.List[string]'
$missingProbes = New-Object 'System.Collections.Generic.List[string]'

$adbDevices = @()
$adbState = ''
$adbSerialUsed = ''
$adbVersion = ''
$fastbootDevices = @()
$fastbootSerialUsed = ''
$fastbootVersion = ''
$hasAdbShell = $false
$hasFastboot = $false
$adbUid = ''
$adbRootMethod = 'none'

if (-not [string]::IsNullOrWhiteSpace($resolvedAdb)) {
    $verRes = Invoke-ExternalTool -FilePath $resolvedAdb -Arguments @('version') -TimeoutMs 8000
    if ($verRes.ExitCode -eq 0) {
        $firstLine = ($verRes.StdOut -split "`r?`n") | Where-Object { $_.Trim().Length -gt 0 } | Select-Object -First 1
        if ($null -ne $firstLine) { $adbVersion = $firstLine.Trim() }
    }
} else {
    $missingProbes.Add('adb executable not found on PATH or override')
}

if (-not [string]::IsNullOrWhiteSpace($resolvedFastboot)) {
    $verRes = Invoke-ExternalTool -FilePath $resolvedFastboot -Arguments @('--version') -TimeoutMs 8000
    if ($verRes.ExitCode -eq 0) {
        $firstLine = ($verRes.StdOut -split "`r?`n") | Where-Object { $_.Trim().Length -gt 0 } | Select-Object -First 1
        if ($null -ne $firstLine) { $fastbootVersion = $firstLine.Trim() }
    }
} else {
    $missingProbes.Add('fastboot executable not found on PATH or override')
}

$props = [ordered]@{
    'ro.boot.slot_suffix'                  = ''
    'ro.product.model'                     = ''
    'ro.product.device'                    = ''
    'ro.vendor.product.model'              = ''
    'ro.vendor.product.device'             = ''
    'ro.vendor.build.version.release'      = ''
    'ro.build.version.release'             = ''
    'ro.vendor.lge.swversion'              = ''
    'ro.vendor.lge.build.target_operator'  = ''
    'ro.vendor.lge.build.target_country'   = ''
    'ro.vndk.version'                      = ''
    'ro.boot.flash.locked'                 = ''
    'ro.boot.vbmeta.device_state'          = ''
    'ro.boot.verifiedbootstate'            = ''
    'ro.vendor.lge.capp_cupss.rootdir'     = ''
    'ro.build.fingerprint'                 = ''
    'ro.vendor.build.fingerprint'          = ''
}

$fbVars = [ordered]@{
    'current-slot' = ''
    'unlocked'     = ''
    'product'      = ''
    'variant'      = ''
    'secure'       = ''
}

$partitionNames = @('system_a', 'system_b', 'vendor_a', 'vendor_b', 'boot_a', 'boot_b')
$partitions = [ordered]@{}
foreach ($pName in $partitionNames) {
    $partitions[$pName] = [ordered]@{
        name         = $pName
        bytes        = $null
        source       = 'unavailable'
        limit_bytes  = $null
        budget_bytes = $null
        status       = 'UNKNOWN'
    }
}

$mode = 'disconnected'

if ($DryRun) {
    $mode = 'dry_run'
    $missingProbes.Add('DryRun enabled: live ADB/Fastboot device queries skipped')
} else {
    # Probe ADB devices
    if (-not [string]::IsNullOrWhiteSpace($resolvedAdb)) {
        $devRes = Invoke-ExternalTool -FilePath $resolvedAdb -Arguments @('devices') -TimeoutMs 10000
        if ($devRes.ExitCode -eq 0) {
            $parsed = @()
            foreach ($line in ($devRes.StdOut -split "`r?`n")) {
                $t = $line.Trim()
                if ($t.Length -eq 0 -or $t.StartsWith('List of devices')) { continue }
                if ($t -match '^(\S+)\s+(\S+)$') {
                    $parsed += [PSCustomObject]@{ Serial = $matches[1]; State = $matches[2] }
                }
            }
            $adbDevices = $parsed
            $selected = $null
            if (-not [string]::IsNullOrWhiteSpace($Serial)) {
                $selected = $adbDevices | Where-Object { $_.Serial -eq $Serial } | Select-Object -First 1
            } else {
                $selected = $adbDevices | Where-Object { $_.State -eq 'device' -or $_.State -eq 'recovery' } | Select-Object -First 1
                if ($null -eq $selected -and $adbDevices.Count -gt 0) {
                    $selected = $adbDevices[0]
                }
            }
            if ($null -ne $selected) {
                $adbSerialUsed = $selected.Serial
                $adbState = $selected.State
                if ($adbState -eq 'device' -or $adbState -eq 'recovery') {
                    $hasAdbShell = $true
                } else {
                    $warnings.Add("ADB device '$adbSerialUsed' is in state '$adbState' (shell unavailable)")
                    $missingProbes.Add("ADB shell unavailable (state=$adbState)")
                }
            } else {
                $missingProbes.Add('No ADB device connected')
            }
        } else {
            $warnings.Add("adb devices failed (exit $($devRes.ExitCode)): $($devRes.StdErr.Trim())")
            $missingProbes.Add('adb devices command failed')
        }
    }

    # Probe Fastboot devices
    if (-not [string]::IsNullOrWhiteSpace($resolvedFastboot)) {
        $fbRes = Invoke-ExternalTool -FilePath $resolvedFastboot -Arguments @('devices') -TimeoutMs 10000
        if ($fbRes.ExitCode -eq 0) {
            $parsedFb = @()
            foreach ($line in ($fbRes.StdOut -split "`r?`n")) {
                $t = $line.Trim()
                if ($t.Length -eq 0) { continue }
                if ($t -match '^(\S+)\s+(\S+)$') {
                    $parsedFb += [PSCustomObject]@{ Serial = $matches[1]; State = $matches[2] }
                }
            }
            $fastbootDevices = $parsedFb
            $selectedFb = $null
            if (-not [string]::IsNullOrWhiteSpace($Serial)) {
                $selectedFb = $fastbootDevices | Where-Object { $_.Serial -eq $Serial } | Select-Object -First 1
            } elseif ($fastbootDevices.Count -gt 0) {
                $selectedFb = $fastbootDevices[0]
            }
            if ($null -ne $selectedFb) {
                $fastbootSerialUsed = $selectedFb.Serial
                $hasFastboot = $true
            } else {
                $missingProbes.Add('No Fastboot device connected')
            }
        } else {
            $warnings.Add("fastboot devices failed (exit $($fbRes.ExitCode)): $($fbRes.StdErr.Trim())")
            $missingProbes.Add('fastboot devices command failed')
        }
    }

    if ($hasAdbShell -and $hasFastboot) {
        $mode = 'adb_and_fastboot'
        if ($adbSerialUsed -ne $fastbootSerialUsed) {
            $warnings.Add("Both ADB ($adbSerialUsed) and Fastboot ($fastbootSerialUsed) devices detected with different serials; consider passing -Serial.")
        }
    } elseif ($hasAdbShell) {
        if ($adbState -eq 'recovery') {
            $mode = 'adb_recovery'
        } else {
            $mode = 'adb_os'
        }
    } elseif ($hasFastboot) {
        $mode = 'fastboot'
    } else {
        $mode = 'disconnected'
    }

    # Query ADB props and blockdev sizes
    if ($hasAdbShell) {
        $adbBaseArgs = @()
        if (-not [string]::IsNullOrWhiteSpace($adbSerialUsed)) {
            $adbBaseArgs = @('-s', $adbSerialUsed)
        }
        $propKeys = @($props.Keys)
        foreach ($pk in $propKeys) {
            $props[$pk] = Get-AdbProp -Exe $resolvedAdb -BaseArgs $adbBaseArgs -PropName $pk
        }

        $idArgs = $adbBaseArgs + @('shell', 'id')
        $idRes = Invoke-ExternalTool -FilePath $resolvedAdb -Arguments $idArgs -TimeoutMs 8000
        if ($idRes.ExitCode -eq 0) {
            $adbUid = $idRes.StdOut.Trim()
            if ($adbUid -match 'uid=0\(') {
                $adbRootMethod = 'direct_root'
            }
        }
        if ($adbRootMethod -eq 'none') {
            $suArgs = $adbBaseArgs + @('shell', 'su', '-c', 'id')
            $suRes = Invoke-ExternalTool -FilePath $resolvedAdb -Arguments $suArgs -TimeoutMs 8000
            if ($suRes.ExitCode -eq 0 -and $suRes.StdOut -match 'uid=0\(') {
                $adbRootMethod = 'su'
            } else {
                $missingProbes.Add('ADB shell is non-root (blockdev partition sizes require root/TWRP or Fastboot)')
            }
        }

        if ($adbRootMethod -ne 'none') {
            foreach ($pName in $partitionNames) {
                $sizeCmd = "blockdev --getsize64 /dev/block/bootdevice/by-name/$pName 2>/dev/null || blockdev --getsize64 /dev/block/by-name/$pName 2>/dev/null"
                $cmdArgs = @()
                $cmdArgs += $adbBaseArgs
                if ($adbRootMethod -eq 'su') {
                    $cmdArgs += @('shell', 'su', '-c', $sizeCmd)
                } else {
                    $cmdArgs += @('shell', $sizeCmd)
                }
                $szRes = Invoke-ExternalTool -FilePath $resolvedAdb -Arguments $cmdArgs -TimeoutMs 10000
                if ($szRes.ExitCode -eq 0 -and -not $szRes.TimedOut) {
                    $parsedSz = ConvertTo-Int64Size -Raw $szRes.StdOut.Trim()
                    if ($null -ne $parsedSz -and $parsedSz -gt 0) {
                        $partitions[$pName].bytes = $parsedSz
                        if ($adbRootMethod -eq 'su') {
                            $partitions[$pName].source = 'adb_su_blockdev'
                        } else {
                            $partitions[$pName].source = 'adb_blockdev'
                        }
                    }
                }
            }
        }
    }

    # Query Fastboot vars and partition sizes
    if ($hasFastboot) {
        $fbBaseArgs = @()
        if (-not [string]::IsNullOrWhiteSpace($fastbootSerialUsed)) {
            $fbBaseArgs = @('-s', $fastbootSerialUsed)
        }
        $fbKeys = @($fbVars.Keys)
        foreach ($fk in $fbKeys) {
            $fbVars[$fk] = Get-FastbootVar -Exe $resolvedFastboot -BaseArgs $fbBaseArgs -VarName $fk
        }
        foreach ($pName in $partitionNames) {
            if ($null -eq $partitions[$pName].bytes) {
                $rawSz = Get-FastbootVar -Exe $resolvedFastboot -BaseArgs $fbBaseArgs -VarName ("partition-size:" + $pName)
                $parsedSz = ConvertTo-Int64Size -Raw $rawSz
                if ($null -ne $parsedSz -and $parsedSz -gt 0) {
                    $partitions[$pName].bytes = $parsedSz
                    $partitions[$pName].source = 'fastboot_getvar'
                }
            }
        }
    }
}

# Evaluate partition limits
foreach ($pName in $partitionNames) {
    $entry = $partitions[$pName]
    if ($pName.StartsWith('system_')) {
        $entry.limit_bytes = $targetSystemMaxBytes
        $entry.budget_bytes = $targetSystemBudgetBytes
        if ($null -ne $entry.bytes) {
            if ([int64]$entry.bytes -lt $targetSystemMaxBytes) {
                $entry.status = 'FAIL_TOO_SMALL'
                $warnings.Add("Partition $pName ($(Format-Bytes $entry.bytes)) is smaller than TARGET_SYSTEM_MAX_BYTES ($(Format-Bytes $targetSystemMaxBytes))")
            } else {
                $entry.status = 'PASS'
            }
        }
    } elseif ($pName.StartsWith('vendor_')) {
        $entry.limit_bytes = $targetVendorMaxBytes
        if ($null -ne $entry.bytes) {
            if ([int64]$entry.bytes -lt $targetVendorMaxBytes) {
                $entry.status = 'WARN_SMALLER_THAN_TARGET'
                $warnings.Add("Partition $pName ($(Format-Bytes $entry.bytes)) is smaller than TARGET_VENDOR_MAX_BYTES ($(Format-Bytes $targetVendorMaxBytes))")
            } else {
                $entry.status = 'PASS'
            }
        }
    } elseif ($pName.StartsWith('boot_')) {
        $entry.limit_bytes = $targetBootMaxBytes
        if ($null -ne $entry.bytes) {
            if ([int64]$entry.bytes -lt $targetBootMaxBytes) {
                $entry.status = 'WARN_SMALLER_THAN_TARGET'
                $warnings.Add("Partition $pName ($(Format-Bytes $entry.bytes)) is smaller than TARGET_BOOT_MAX_BYTES ($(Format-Bytes $targetBootMaxBytes))")
            } else {
                $entry.status = 'PASS'
            }
        }
    }
}

# Determine active slot
$activeSlot = Normalize-Slot -RawSlot $props['ro.boot.slot_suffix']
if ([string]::IsNullOrWhiteSpace($activeSlot)) {
    $activeSlot = Normalize-Slot -RawSlot $fbVars['current-slot']
}
$activeSlotSource = 'unavailable'
if (-not [string]::IsNullOrWhiteSpace($props['ro.boot.slot_suffix'])) {
    $activeSlotSource = 'adb:ro.boot.slot_suffix'
} elseif (-not [string]::IsNullOrWhiteSpace($fbVars['current-slot'])) {
    $activeSlotSource = 'fastboot:current-slot'
}

# Determine bootloader unlock state
$unlockState = 'UNKNOWN'
$unlockEvidence = New-Object 'System.Collections.Generic.List[string]'
$fbUnlocked = $fbVars['unlocked'].Trim().ToLowerInvariant()
$flashLocked = $props['ro.boot.flash.locked'].Trim()
$vbmetaState = $props['ro.boot.vbmeta.device_state'].Trim().ToLowerInvariant()

if ($fbUnlocked -eq 'yes' -or $fbUnlocked -eq 'true' -or $fbUnlocked -eq '1') {
    $unlockState = 'UNLOCKED'
    $unlockEvidence.Add("fastboot unlocked=$fbUnlocked")
} elseif ($fbUnlocked -eq 'no' -or $fbUnlocked -eq 'false' -or $fbUnlocked -eq '0') {
    $unlockState = 'LOCKED'
    $unlockEvidence.Add("fastboot unlocked=$fbUnlocked")
}
if ($vbmetaState -eq 'unlocked') {
    if ($unlockState -eq 'UNKNOWN') { $unlockState = 'UNLOCKED' }
    $unlockEvidence.Add("ro.boot.vbmeta.device_state=unlocked")
} elseif ($vbmetaState -eq 'locked') {
    if ($unlockState -eq 'UNKNOWN') { $unlockState = 'LOCKED' }
    $unlockEvidence.Add("ro.boot.vbmeta.device_state=locked")
}
if ($flashLocked -eq '0') {
    if ($unlockState -eq 'UNKNOWN') { $unlockState = 'UNLOCKED' }
    $unlockEvidence.Add("ro.boot.flash.locked=0")
} elseif ($flashLocked -eq '1') {
    if ($unlockState -eq 'UNKNOWN') { $unlockState = 'LOCKED' }
    $unlockEvidence.Add("ro.boot.flash.locked=1")
}

# Device & firmware identity analysis
$model = $props['ro.product.model']
$device = $props['ro.product.device']
$vendorRelease = $props['ro.vendor.build.version.release']
$swVersion = $props['ro.vendor.lge.swversion']
$operator = $props['ro.vendor.lge.build.target_operator']
$country = $props['ro.vendor.lge.build.target_country']
$vndkVersion = $props['ro.vndk.version']
$fbProduct = $fbVars['product']

$modelUpper = $model.ToUpperInvariant()
$vendorModelUpper = $props['ro.vendor.product.model'].ToUpperInvariant()
$swUpper = $swVersion.ToUpperInvariant()
$opUpper = $operator.ToUpperInvariant()
$countryUpper = $country.ToUpperInvariant()
$fpUpper = ($props['ro.build.fingerprint'] + ' ' + $props['ro.vendor.build.fingerprint']).ToUpperInvariant()

# Hard guard: G710TM detection
$isG710TM = $false
$g710tmReasons = New-Object 'System.Collections.Generic.List[string]'
if ($modelUpper -match 'G710TM') { $isG710TM = $true; $g710tmReasons.Add("ro.product.model=$model") }
if ($vendorModelUpper -match 'G710TM') { $isG710TM = $true; $g710tmReasons.Add("ro.vendor.product.model=$($props['ro.vendor.product.model'])") }
if ($swUpper -match 'G710TM') { $isG710TM = $true; $g710tmReasons.Add("ro.vendor.lge.swversion=$swVersion") }
if ($opUpper -eq 'TMO' -or $opUpper -eq 'TMUS' -or $opUpper -eq 'MET') {
    $isG710TM = $true
    $g710tmReasons.Add("ro.vendor.lge.build.target_operator=$operator")
}
if ($fpUpper -match 'G710TM|JUDYLN_TMO') {
    $isG710TM = $true
    $g710tmReasons.Add('fingerprint matches G710TM/TMO')
}
if ($isG710TM) {
    $errors.Add("HARD SAFETY GUARD: LM-G710TM / T-Mobile variant detected ($($g710tmReasons -join '; ')). DO NOT apply LM-G710VM/EM/ULM KDZ, ABL, or partition images. T-Mobile G7 uses distinct RSA/ABL signing and bootloader unlock paths; cross-flashing risks permanent hard-brick or lost modem/IMEI.")
}

# Firmware lineage classification (VZW stock vs cross-flashed ULM/EM/EMW/N/LAO)
$firmwareLineage = 'UNKNOWN'
$firmwareNotes = New-Object 'System.Collections.Generic.List[string]'
if ($isG710TM) {
    $firmwareLineage = 'TMO_BLOCKED'
    $firmwareNotes.Add('T-Mobile G710TM detected; blocked by safety guard.')
} elseif ($hasAdbShell) {
    if ($opUpper -eq 'VZW' -or $swUpper -match 'G710VM' -or $modelUpper -match 'G710VM') {
        if ($opUpper -eq 'VZW') {
            $firmwareLineage = 'STOCK_VZW'
            $firmwareNotes.Add("Detected stock Verizon (VZW) firmware on $targetModel.")
        } elseif ($opUpper -eq 'ULM' -or $swUpper -match 'G710ULM') {
            $firmwareLineage = 'CROSSFLASHED_ULM'
            $firmwareNotes.Add("Cross-flashed ULM firmware detected (operator=$operator, sw=$swVersion).")
        } elseif ($opUpper -eq 'EMW' -or $swUpper -match 'G710EMW') {
            $firmwareLineage = 'CROSSFLASHED_EMW'
            $firmwareNotes.Add("Cross-flashed EMW firmware detected (operator=$operator, sw=$swVersion).")
        } elseif ($opUpper -eq 'EM' -or $swUpper -match 'G710EM' -or $opUpper -eq 'OPEN') {
            $firmwareLineage = 'CROSSFLASHED_EM'
            $firmwareNotes.Add("Cross-flashed EM/OPEN firmware detected (operator=$operator, sw=$swVersion).")
        } elseif ($opUpper -eq 'N' -or $swUpper -match 'G710N' -or $opUpper -eq 'KR' -or $opUpper -eq 'LGT' -or $opUpper -eq 'KT' -or $opUpper -eq 'SKT') {
            $firmwareLineage = 'CROSSFLASHED_N'
            $firmwareNotes.Add("Cross-flashed Korean G710N firmware detected (operator=$operator, sw=$swVersion).")
        } elseif ($opUpper -eq 'LAO') {
            $firmwareLineage = 'CROSSFLASHED_LAO'
            $firmwareNotes.Add("Cross-flashed LAO firmware detected (operator=$operator, sw=$swVersion).")
        } elseif ($opUpper -ne '') {
            $firmwareLineage = 'CROSSFLASHED_OTHER'
            $firmwareNotes.Add("Non-VZW operator '$operator' detected (model=$model, sw=$swVersion).")
        } else {
            $firmwareLineage = 'STOCK_VZW'
            $firmwareNotes.Add("Model/SW indicates G710VM, but target_operator prop is empty; verify KDZ lineage manually.")
            $warnings.Add('ro.vendor.lge.build.target_operator is empty; cannot confirm pure VZW stock vs cross-flash.')
        }
    } else {
        if ($opUpper -eq 'ULM' -or $swUpper -match 'G710ULM' -or $modelUpper -match 'G710ULM') {
            $firmwareLineage = 'CROSSFLASHED_ULM'
            $firmwareNotes.Add("Cross-flashed ULM firmware detected (model=$model, operator=$operator, sw=$swVersion).")
        } elseif ($opUpper -eq 'EMW' -or $swUpper -match 'G710EMW' -or $modelUpper -match 'G710EMW') {
            $firmwareLineage = 'CROSSFLASHED_EMW'
            $firmwareNotes.Add("Cross-flashed EMW firmware detected (model=$model, operator=$operator, sw=$swVersion).")
        } elseif ($opUpper -eq 'EM' -or $swUpper -match 'G710EM' -or $modelUpper -match 'G710EM' -or $opUpper -eq 'OPEN') {
            $firmwareLineage = 'CROSSFLASHED_EM'
            $firmwareNotes.Add("Cross-flashed EM/OPEN firmware detected (model=$model, operator=$operator, sw=$swVersion).")
        } elseif ($opUpper -eq 'N' -or $swUpper -match 'G710N' -or $modelUpper -match 'G710N' -or $opUpper -eq 'KR' -or $opUpper -eq 'LGT' -or $opUpper -eq 'KT' -or $opUpper -eq 'SKT') {
            $firmwareLineage = 'CROSSFLASHED_N'
            $firmwareNotes.Add("Cross-flashed Korean G710N firmware detected (model=$model, operator=$operator, sw=$swVersion).")
        } elseif ($opUpper -eq 'LAO' -or $swUpper -match 'G710.*LAO') {
            $firmwareLineage = 'CROSSFLASHED_LAO'
            $firmwareNotes.Add("Cross-flashed LAO firmware detected (model=$model, operator=$operator, sw=$swVersion).")
        } elseif ($opUpper -ne '' -or $modelUpper -ne '' -or $swUpper -ne '') {
            $firmwareLineage = 'CROSSFLASHED_OTHER'
            $firmwareNotes.Add("Non-VZW firmware detected (model=$model, operator=$operator, sw=$swVersion).")
        }
    }
}

if ($firmwareLineage.StartsWith('CROSSFLASHED_')) {
    $warnings.Add("Cross-flashed firmware detected ($firmwareLineage): verify OP partition, modem, and vendor match Android 10 base for $targetModel.")
}

# Check device codename match
$deviceMatches = $null
if (-not [string]::IsNullOrWhiteSpace($device)) {
    $deviceMatches = ($device.Trim().ToLowerInvariant() -eq $targetDevice.ToLowerInvariant())
    if (-not $deviceMatches) {
        $warnings.Add("ro.product.device='$device' does not match config TARGET_DEVICE='$targetDevice'.")
    }
} elseif (-not [string]::IsNullOrWhiteSpace($fbProduct)) {
    $deviceMatches = ($fbProduct.Trim().ToLowerInvariant() -eq $targetDevice.ToLowerInvariant())
    if (-not $deviceMatches) {
        $warnings.Add("fastboot product='$fbProduct' does not match config TARGET_DEVICE='$targetDevice'.")
    }
}

# Evaluate Android 10 stock base verdict
$vendorMajor = Get-MajorAndroidVersion -Release $vendorRelease
$swToken = Get-SwVersionToken -SwVersion $swVersion
$swRecommendedMatch = $false
if (-not [string]::IsNullOrWhiteSpace($swToken)) {
    foreach ($pref in $recommendedPrefixes) {
        if ($swToken -eq $pref -or $swToken.StartsWith($pref)) {
            $swRecommendedMatch = $true
            break
        }
    }
}

$stockBaseVerdict = 'INCOMPLETE_OFFLINE'
$requiresStockFlash = $null
$verdictReasons = New-Object 'System.Collections.Generic.List[string]'

if ($isG710TM) {
    $stockBaseVerdict = 'BLOCKED_G710TM'
    $requiresStockFlash = $true
    $verdictReasons.Add('G710TM variant detected; workflow halted by safety guard.')
} elseif ($mode -eq 'dry_run') {
    $stockBaseVerdict = 'DRY_RUN'
    $requiresStockFlash = $null
    $verdictReasons.Add('Dry-run mode; no live device properties read.')
} elseif (-not $hasAdbShell) {
    $stockBaseVerdict = 'INCOMPLETE_OFFLINE'
    $requiresStockFlash = $null
    if ($hasFastboot) {
        $verdictReasons.Add('Fastboot only: Android/vendor version and SW version require ADB (OS or TWRP).')
    } else {
        $verdictReasons.Add('No device connected via ADB or Fastboot.')
    }
} else {
    $needFlash = $false
    if ($null -eq $vendorMajor) {
        $warnings.Add('ro.vendor.build.version.release is empty; cannot verify Android 10 vendor base.')
        $verdictReasons.Add('Missing ro.vendor.build.version.release.')
        $stockBaseVerdict = 'INCOMPLETE_OFFLINE'
        $requiresStockFlash = $null
    } elseif ($vendorMajor -lt $minStockAndroid) {
        $needFlash = $true
        $verdictReasons.Add("Vendor Android version ($vendorRelease) is below MIN_STOCK_ANDROID ($minStockAndroid). Official Android 10 stock base flash is REQUIRED.")
    } else {
        $verdictReasons.Add("Vendor Android version ($vendorRelease) meets MIN_STOCK_ANDROID ($minStockAndroid).")
        if (-not $swRecommendedMatch) {
            if ([string]::IsNullOrWhiteSpace($swToken)) {
                $warnings.Add("Unable to extract SW prefix from ro.vendor.lge.swversion='$swVersion'; expected one of: $recommendedPrefixesRaw.")
                $verdictReasons.Add("SW version '$swVersion' could not be matched to recommended prefixes ($recommendedPrefixesRaw).")
            } else {
                $warnings.Add("SW version '$swVersion' (token '$swToken') is not in RECOMMENDED_STOCK_SW_PREFIXES ($recommendedPrefixesRaw).")
                $verdictReasons.Add("SW token '$swToken' is outside recommended prefixes ($recommendedPrefixesRaw); consider updating stock base.")
            }
        } else {
            $verdictReasons.Add("SW version '$swVersion' matches recommended prefix '$swToken'.")
        }
    }

    if ($null -ne $vendorMajor) {
        if ($needFlash) {
            $stockBaseVerdict = 'FAIL_FLASH_REQUIRED'
            $requiresStockFlash = $true
        } elseif ($unlockState -eq 'LOCKED') {
            $stockBaseVerdict = 'PASS_WITH_WARNING'
            $requiresStockFlash = $false
            $warnings.Add('Bootloader appears LOCKED; unlock bootloader before flashing Stage 5 images.')
            $verdictReasons.Add('Bootloader appears LOCKED.')
        } elseif (-not $swRecommendedMatch -or $firmwareLineage.StartsWith('CROSSFLASHED_') -or ($deviceMatches -eq $false)) {
            $stockBaseVerdict = 'PASS_WITH_WARNING'
            $requiresStockFlash = $false
        } else {
            $stockBaseVerdict = 'PASS'
            $requiresStockFlash = $false
        }
    }
}

$activeSystemStatus = 'UNKNOWN'
if ($activeSlot -eq '_a' -or $activeSlot -eq '_b') {
    $activeSystemStatus = $partitions['system' + $activeSlot].status
}

# Build structured report object
$report = [ordered]@{
    schema_version = '1.0'
    generated_at   = $isoTime
    mode           = $mode
    config_path    = $ConfigPath
    target         = [ordered]@{
        model                        = $targetModel
        device                       = $targetDevice
        soc                          = $targetSoc
        system_max_bytes             = $targetSystemMaxBytes
        system_budget_bytes          = $targetSystemBudgetBytes
        vendor_max_bytes             = $targetVendorMaxBytes
        boot_max_bytes               = $targetBootMaxBytes
        min_stock_android            = $minStockAndroid
        recommended_stock_sw_prefix  = $recommendedPrefixes
    }
    tools          = [ordered]@{
        adb_path         = $resolvedAdb
        adb_version      = $adbVersion
        fastboot_path    = $resolvedFastboot
        fastboot_version = $fastbootVersion
    }
    connection     = [ordered]@{
        adb_devices      = @($adbDevices | ForEach-Object { [ordered]@{ serial = $_.Serial; state = $_.State } })
        adb_serial_used  = $adbSerialUsed
        adb_state        = $adbState
        adb_uid          = $adbUid
        adb_root_method  = $adbRootMethod
        fastboot_devices = @($fastbootDevices | ForEach-Object { [ordered]@{ serial = $_.Serial; state = $_.State } })
        fastboot_serial  = $fastbootSerialUsed
    }
    device_state   = [ordered]@{
        active_slot              = $activeSlot
        active_slot_source       = $activeSlotSource
        bootloader_unlock_state  = $unlockState
        bootloader_evidence      = @($unlockEvidence.ToArray())
        device_codename_matches  = $deviceMatches
        g710tm_detected          = $isG710TM
        g710tm_reasons           = @($g710tmReasons.ToArray())
        firmware_lineage         = $firmwareLineage
        firmware_notes           = @($firmwareNotes.ToArray())
        sw_version_token         = $swToken
        sw_recommended_match     = $swRecommendedMatch
        active_system_status     = $activeSystemStatus
    }
    properties     = $props
    fastboot_vars  = $fbVars
    partitions     = $partitions
    verdict        = [ordered]@{
        stock_base_verdict                = $stockBaseVerdict
        requires_stock_android10_flash    = $requiresStockFlash
        reasons                           = @($verdictReasons.ToArray())
    }
    missing_probes = @($missingProbes.ToArray())
    warnings       = @($warnings.ToArray())
    errors         = @($errors.ToArray())
}

$jsonText = ($report | ConvertTo-Json -Depth 10) + "`n"

# Build Markdown report
$md = New-Object System.Text.StringBuilder
[void]$md.AppendLine("# LG G7 ThinQ ($targetModel / $targetDevice) Device Check Report")
[void]$md.AppendLine('')
[void]$md.AppendLine("- Generated: ``$isoTime``")
[void]$md.AppendLine("- Probe Mode: ``$mode``")
[void]$md.AppendLine("- Verdict: **$stockBaseVerdict**")
if ($null -eq $requiresStockFlash) {
    [void]$md.AppendLine('- Stock Android 10 Flash Required: `UNKNOWN` (incomplete/offline probe)')
} elseif ($requiresStockFlash) {
    [void]$md.AppendLine('- Stock Android 10 Flash Required: **YES**')
} else {
    [void]$md.AppendLine('- Stock Android 10 Flash Required: **NO**')
}
[void]$md.AppendLine('')

if ($isG710TM) {
    [void]$md.AppendLine('> **CRITICAL SAFETY GUARD: LM-G710TM (T-Mobile) DETECTED**')
    [void]$md.AppendLine('> Do NOT flash LM-G710VM / EM / ULM firmware, ABL, or partition images onto this device.')
    [void]$md.AppendLine("> Reasons: $($g710tmReasons -join '; ')")
    [void]$md.AppendLine('')
}

[void]$md.AppendLine('## 1. Identity & Bootloader Summary')
[void]$md.AppendLine('')
[void]$md.AppendLine('| Field | Value |')
[void]$md.AppendLine('| --- | --- |')
[void]$md.AppendLine("| Active Slot | ``$activeSlot`` (source: ``$activeSlotSource``) |")
[void]$md.AppendLine("| Model (``ro.product.model``) | ``$model`` |")
[void]$md.AppendLine("| Device (``ro.product.device``) | ``$device`` |")
[void]$md.AppendLine("| Fastboot Product | ``$fbProduct`` |")
[void]$md.AppendLine("| Vendor Android Release | ``$vendorRelease`` (min required: ``$minStockAndroid``) |")
[void]$md.AppendLine("| SW Version (``ro.vendor.lge.swversion``) | ``$swVersion`` (token: ``$swToken``, recommended: ``$recommendedPrefixesRaw``) |")
[void]$md.AppendLine("| Operator / Country | ``$operator`` / ``$country`` |")
[void]$md.AppendLine("| Firmware Lineage | ``$firmwareLineage`` |")
[void]$md.AppendLine("| VNDK Version | ``$vndkVersion`` |")
[void]$md.AppendLine("| Bootloader Unlock State | ``$unlockState`` ($($unlockEvidence -join ', ')) |")
[void]$md.AppendLine("| ADB Root Method | ``$adbRootMethod`` ($adbUid) |")
[void]$md.AppendLine("| CUPSS Rootdir | ``$($props['ro.vendor.lge.capp_cupss.rootdir'])`` |")
[void]$md.AppendLine('')

[void]$md.AppendLine('## 2. Partition Size Check')
[void]$md.AppendLine('')
[void]$md.AppendLine('| Partition | Actual Size | Target Limit | Source | Status |')
[void]$md.AppendLine('| --- | --- | --- | --- | --- |')
foreach ($pName in $partitionNames) {
    $entry = $partitions[$pName]
    [void]$md.AppendLine("| ``$pName`` | $(Format-Bytes $entry.bytes) | $(Format-Bytes $entry.limit_bytes) | ``$($entry.source)`` | ``$($entry.status)`` |")
}
[void]$md.AppendLine('')
[void]$md.AppendLine("- System Budget (Stage 3 hard target): $(Format-Bytes $targetSystemBudgetBytes)")
[void]$md.AppendLine("- System Max (GPT limit): $(Format-Bytes $targetSystemMaxBytes)")
[void]$md.AppendLine('')

[void]$md.AppendLine('## 3. Verdict Reasons')
[void]$md.AppendLine('')
foreach ($r in $verdictReasons) {
    [void]$md.AppendLine("- $r")
}
if ($firmwareNotes.Count -gt 0) {
    [void]$md.AppendLine('')
    [void]$md.AppendLine('### Firmware Lineage Notes')
    [void]$md.AppendLine('')
    foreach ($fn in $firmwareNotes) {
        [void]$md.AppendLine("- $fn")
    }
}
[void]$md.AppendLine('')

if ($missingProbes.Count -gt 0) {
    [void]$md.AppendLine('## 4. Missing Probe Sources')
    [void]$md.AppendLine('')
    foreach ($mp in $missingProbes) {
        [void]$md.AppendLine("- $mp")
    }
    [void]$md.AppendLine('')
}

if ($warnings.Count -gt 0) {
    [void]$md.AppendLine('## 5. Warnings')
    [void]$md.AppendLine('')
    foreach ($w in $warnings) {
        [void]$md.AppendLine("- $w")
    }
    [void]$md.AppendLine('')
}

if ($errors.Count -gt 0) {
    [void]$md.AppendLine('## 6. Errors / Hard Guards')
    [void]$md.AppendLine('')
    foreach ($e in $errors) {
        [void]$md.AppendLine("- $e")
    }
    [void]$md.AppendLine('')
}

$mdText = $md.ToString().Replace("`r`n", "`n")

$jsonTsPath = Join-Path $OutputDir ("device_check_$timestamp.json")
$mdTsPath = Join-Path $OutputDir ("device_check_$timestamp.md")
$jsonLatestPath = Join-Path $OutputDir 'device_check_latest.json'
$mdLatestPath = Join-Path $OutputDir 'device_check_latest.md'

Write-Utf8NoBom -Path $jsonTsPath -Content $jsonText
Write-Utf8NoBom -Path $mdTsPath -Content $mdText
Write-Utf8NoBom -Path $jsonLatestPath -Content $jsonText
Write-Utf8NoBom -Path $mdLatestPath -Content $mdText

# Console summary
Write-Host "=== LG G7 Device Check ($mode) ===" -ForegroundColor Cyan
Write-Host "Active Slot : $(if ($activeSlot) { $activeSlot } else { 'unknown' }) ($activeSlotSource)"
Write-Host "Model/Dev   : $model / $device (lineage: $firmwareLineage)"
Write-Host "Vendor Rel  : $vendorRelease | SW: $swVersion (token: $swToken) | VNDK: $vndkVersion"
Write-Host "Bootloader  : $unlockState"

if ($isG710TM) {
    Write-Host "CRITICAL: LM-G710TM detected! Halting with hard safety guard." -ForegroundColor Red
    foreach ($e in $errors) { Write-Host "  ! $e" -ForegroundColor Red }
}

$verdictColor = 'Yellow'
if ($stockBaseVerdict -eq 'PASS') { $verdictColor = 'Green' }
elseif ($stockBaseVerdict -eq 'FAIL_FLASH_REQUIRED' -or $stockBaseVerdict -eq 'BLOCKED_G710TM') { $verdictColor = 'Red' }
elseif ($stockBaseVerdict -eq 'DRY_RUN') { $verdictColor = 'Cyan' }

Write-Host "Verdict     : $stockBaseVerdict (requires_stock_android10_flash=$requiresStockFlash)" -ForegroundColor $verdictColor
Write-Host "Reports     :"
Write-Host "  - $jsonTsPath"
Write-Host "  - $mdTsPath"
Write-Host "  - $jsonLatestPath"
Write-Host "  - $mdLatestPath"

if ($isG710TM) {
    exit 2
}
if ($Strict -and ($stockBaseVerdict -eq 'FAIL_FLASH_REQUIRED' -or $stockBaseVerdict -eq 'INCOMPLETE_OFFLINE')) {
    exit 1
}
exit 0
