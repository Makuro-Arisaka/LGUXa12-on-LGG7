<#
.SYNOPSIS
    Stage 5 flash, boot-log capture, and automated crash triage for LG G7 ThinQ (LM-G710VM, judyln) LG UX 10 PoC.
.DESCRIPTION
    Compatible with Windows PowerShell 5.1 and PowerShell 7 (pwsh).
    Enforces hard safety rails from config.env (forbidden partition blocklist, strict allowlist,
    backup verification, image size limits, AVB0 flags=3 check, and explicit slot confirmation token).
    Supports flashing + capture, -CaptureOnly, -DryRun, -SkipReboot, and standalone -AnalyzeLogDir.
.EXAMPLE
    .\scripts\stage5_triage\flash_and_capture.ps1 -DryRun
.EXAMPLE
    .\scripts\stage5_triage\flash_and_capture.ps1 -Slot a
.EXAMPLE
    .\scripts\stage5_triage\flash_and_capture.ps1 -CaptureOnly -LogTimeoutSeconds 180
.EXAMPLE
    .\scripts\stage5_triage\flash_and_capture.ps1 -AnalyzeLogDir .\artifacts\logs\triage_20261226_120000
#>

[CmdletBinding()]
param(
    [ValidateSet('a', 'b')]
    [string]$Slot,

    [switch]$CaptureOnly,

    [switch]$DryRun,

    [switch]$SkipReboot,

    [switch]$SkipBackupCheck,

    [ValidateRange(5, 3600)]
    [int]$LogTimeoutSeconds = 180,

    [ValidateRange(0, 600)]
    [int]$LogcatCaptureSeconds = 25,

    [string]$AnalyzeLogDir,

    [string[]]$Partitions = @('vbmeta', 'boot', 'system'),

    [string]$SystemImg,

    [string]$BootImg,

    [string]$VbmetaImg,

    [string]$AdbPath,

    [string]$FastbootPath,

    [string]$ConfigPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Helpers: Console & Encoding
# ---------------------------------------------------------------------------
function Write-Banner {
    param([string]$Title)
    Write-Host ''
    Write-Host ('=' * 78) -ForegroundColor Cyan
    Write-Host ("  " + $Title) -ForegroundColor Cyan
    Write-Host ('=' * 78) -ForegroundColor Cyan
}

function Write-Info {
    param([string]$Message)
    Write-Host ("[INFO] " + $Message) -ForegroundColor Gray
}

function Write-Ok {
    param([string]$Message)
    Write-Host ("[OK]   " + $Message) -ForegroundColor Green
}

function Write-WarnMsg {
    param([string]$Message)
    Write-Host ("[WARN] " + $Message) -ForegroundColor Yellow
}

function Write-ErrMsg {
    param([string]$Message)
    Write-Host ("[ERR]  " + $Message) -ForegroundColor Red
}

function Write-Utf8NoBomFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Content
    )
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Content, $enc)
}

function Format-ByteSize {
    param([int64]$Bytes)
    $mib = [math]::Round($Bytes / 1048576.0, 2)
    $gib = [math]::Round($Bytes / 1073741824.0, 3)
    return ("{0:N0} bytes ({1} MiB / {2} GiB)" -f $Bytes, $mib, $gib)
}

# ---------------------------------------------------------------------------
# Config Loader
# ---------------------------------------------------------------------------
function Resolve-RepoRoot {
    $stageDir = $PSScriptRoot
    $scriptsDir = Split-Path -Parent $stageDir
    return (Split-Path -Parent $scriptsDir)
}

function Import-ConfigEnv {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "config.env not found at: $Path"
    }
    $cfg = @{}
    $lines = [System.IO.File]::ReadAllLines($Path)
    foreach ($rawLine in $lines) {
        $line = $rawLine.Trim()
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        if ($line.StartsWith('#')) { continue }
        $eqIdx = $line.IndexOf('=')
        if ($eqIdx -lt 1) { continue }
        $key = $line.Substring(0, $eqIdx).Trim()
        $val = $line.Substring($eqIdx + 1).Trim()
        if ($val.Length -ge 2) {
            if (($val.StartsWith('"') -and $val.EndsWith('"')) -or ($val.StartsWith("'") -and $val.EndsWith("'"))) {
                $val = $val.Substring(1, $val.Length - 2)
            }
        }
        $cfg[$key] = $val
    }

    $requiredKeys = @(
        'TARGET_DEVICE',
        'TARGET_MODEL',
        'TARGET_SYSTEM_MAX_BYTES',
        'TARGET_SYSTEM_BUDGET_BYTES',
        'TARGET_BOOT_MAX_BYTES',
        'BACKUP_DIR',
        'LOGS_DIR',
        'OUT_SYSTEM_IMG',
        'OUT_BOOT_IMG',
        'OUT_VBMETA_IMG',
        'FORBIDDEN_FLASH_PARTITIONS'
    )
    foreach ($rk in $requiredKeys) {
        if (-not $cfg.ContainsKey($rk) -or [string]::IsNullOrWhiteSpace($cfg[$rk])) {
            throw "Required key '$rk' missing or empty in $Path"
        }
    }
    return $cfg
}

function Resolve-RepoPath {
    param(
        [string]$RepoRoot,
        [string]$RelativeOrAbsolute
    )
    if ([System.IO.Path]::IsPathRooted($RelativeOrAbsolute)) {
        return [System.IO.Path]::GetFullPath($RelativeOrAbsolute)
    }
    $normalized = $RelativeOrAbsolute -replace '/', [System.IO.Path]::DirectorySeparatorChar
    return [System.IO.Path]::GetFullPath((Join-Path $RepoRoot $normalized))
}

# ---------------------------------------------------------------------------
# Hard Safety Rails: Forbidden Partitions & Strict Allowlist
# ---------------------------------------------------------------------------
$script:BaselineForbiddenBases = @(
    'abl', 'xbl', 'xbl_config', 'tz', 'modem', 'modemst1', 'modemst2',
    'fsg', 'fsc', 'ftm', 'laf', 'persist', 'drm', 'op', 'gpt',
    'partition', 'primarygpt', 'backupgpt', 'userdata', 'vendor', 'dtbo',
    'hyp', 'rpm', 'devcfg', 'cmnlib', 'cmnlib64', 'keymaster', 'dsp', 'misc'
)

$script:StrictAllowedBasePartitions = @('vbmeta', 'boot', 'system')
$script:StrictAllowedSlotPartitions = @('vbmeta_a', 'vbmeta_b', 'boot_a', 'boot_b', 'system_a', 'system_b')

function Get-ForbiddenPartitionSet {
    param([hashtable]$Config)
    $set = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($b in $script:BaselineForbiddenBases) {
        [void]$set.Add($b)
        [void]$set.Add(($b + '_a'))
        [void]$set.Add(($b + '_b'))
    }
    $raw = $Config['FORBIDDEN_FLASH_PARTITIONS']
    foreach ($item in ($raw -split ',')) {
        $trimmed = $item.Trim()
        if ([string]::IsNullOrWhiteSpace($trimmed)) { continue }
        [void]$set.Add($trimmed)
        $base = $trimmed -replace '_(a|b)$', ''
        [void]$set.Add($base)
        [void]$set.Add(($base + '_a'))
        [void]$set.Add(($base + '_b'))
    }
    return $set
}

function Assert-PartitionSafeToFlash {
    param(
        [Parameter(Mandatory = $true)][string]$PartitionName,
        [Parameter(Mandatory = $true)]$ForbiddenSet,
        [switch]$RequireSlotSuffix
    )
    $clean = $PartitionName.Trim()
    if ([string]::IsNullOrWhiteSpace($clean)) {
        throw "SAFETY VIOLATION: Empty partition name rejected."
    }

    $base = $clean -replace '_(a|b)$', ''
    if ($ForbiddenSet.Contains($clean) -or $ForbiddenSet.Contains($base)) {
        throw ("HARD SAFETY BLOCK: Partition '{0}' (base '{1}') is in FORBIDDEN_FLASH_PARTITIONS. Flashing/modifying critical LG G7 partitions (abl/xbl/tz/modem/efs/ftm/laf/persist/drm/OP/gpt) is strictly prohibited." -f $clean, $base)
    }

    if ($RequireSlotSuffix) {
        $allowed = $false
        foreach ($a in $script:StrictAllowedSlotPartitions) {
            if ($clean.Equals($a, [System.StringComparison]::OrdinalIgnoreCase)) {
                $allowed = $true
                break
            }
        }
        if (-not $allowed) {
            throw ("HARD SAFETY BLOCK: Slotted partition '{0}' is outside the strict PoC flash allowlist ({1})." -f $clean, ($script:StrictAllowedSlotPartitions -join ', '))
        }
    }
    else {
        $allowedBase = $false
        foreach ($a in $script:StrictAllowedBasePartitions) {
            if ($base.Equals($a, [System.StringComparison]::OrdinalIgnoreCase)) {
                $allowedBase = $true
                break
            }
        }
        if (-not $allowedBase) {
            throw ("HARD SAFETY BLOCK: Partition '{0}' is outside the strict PoC flash allowlist ({1})." -f $clean, ($script:StrictAllowedBasePartitions -join ', '))
        }
    }
}

# ---------------------------------------------------------------------------
# Tool Discovery & External Process Runner
# ---------------------------------------------------------------------------
function Resolve-ToolBinary {
    param(
        [string]$ExplicitPath,
        [string]$BinaryName,
        [switch]$Optional
    )
    if (-not [string]::IsNullOrWhiteSpace($ExplicitPath)) {
        if (-not (Test-Path -LiteralPath $ExplicitPath)) {
            if ($Optional) { return $null }
            throw "Specified $BinaryName binary not found at: $ExplicitPath"
        }
        return [System.IO.Path]::GetFullPath($ExplicitPath)
    }
    $cmd = Get-Command -Name $BinaryName -ErrorAction SilentlyContinue
    if ($cmd) {
        return $cmd.Source
    }
    if ($Optional) { return $null }
    throw "Required tool '$BinaryName' not found on PATH. Install Android Platform-Tools or pass -AdbPath / -FastbootPath."
}

function Invoke-ExternalCapture {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$Arguments = @(),
        [int]$TimeoutMs = 30000
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $escaped = @()
    foreach ($arg in $Arguments) {
        if ($arg -match '[\s"]') {
            $escaped += ('"' + ($arg -replace '"', '\"') + '"')
        }
        else {
            $escaped += $arg
        }
    }
    $psi.Arguments = ($escaped -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi

    [void]$proc.Start()
    $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
    $stderrTask = $proc.StandardError.ReadToEndAsync()

    $exited = $proc.WaitForExit($TimeoutMs)
    $timedOut = $false
    if (-not $exited) {
        $timedOut = $true
        try { $proc.Kill() } catch { }
        try { [void]$proc.WaitForExit(3000) } catch { }
    }
    else {
        $proc.WaitForExit()
    }

    $stdOutText = ''
    $stdErrText = ''
    try {
        if ($stdoutTask.Wait(3000)) { $stdOutText = $stdoutTask.Result }
    }
    catch { }
    try {
        if ($stderrTask.Wait(3000)) { $stdErrText = $stderrTask.Result }
    }
    catch { }

    $exitCode = -1
    if (-not $timedOut) {
        $exitCode = $proc.ExitCode
    }
    $proc.Dispose()

    return [PSCustomObject]@{
        ExitCode = $exitCode
        TimedOut = $timedOut
        StdOut   = $stdOutText
        StdErr   = $stdErrText
        Combined = ($stdOutText + "`n" + $stdErrText).Trim()
    }
}

# ---------------------------------------------------------------------------
# Pre-Flash Safety Checks
# ---------------------------------------------------------------------------
function Test-BackupRequirement {
    param(
        [Parameter(Mandatory = $true)][string]$BackupRoot,
        [switch]$AllowSkip,
        [switch]$IsDryRun
    )
    Write-Info ("Checking backup directory: " + $BackupRoot)
    $validBackupDirs = @()

    if (Test-Path -LiteralPath $BackupRoot) {
        $subDirs = Get-ChildItem -LiteralPath $BackupRoot -Directory -ErrorAction SilentlyContinue
        foreach ($dir in $subDirs) {
            $shaFile = Join-Path $dir.FullName 'SHA256SUMS.txt'
            if (Test-Path -LiteralPath $shaFile) {
                $content = [System.IO.File]::ReadAllLines($shaFile)
                $hashLines = @($content | Where-Object { $_ -match '^[0-9a-fA-F]{64}\s+' })
                if ($hashLines.Count -gt 0) {
                    $validBackupDirs += [PSCustomObject]@{
                        Name      = $dir.Name
                        FullName  = $dir.FullName
                        HashCount = $hashLines.Count
                    }
                }
            }
        }
    }

    if ($validBackupDirs.Count -gt 0) {
        $latest = $validBackupDirs | Sort-Object Name -Descending | Select-Object -First 1
        Write-Ok ("Verified backup directory '{0}' with {1} SHA256 entries in SHA256SUMS.txt." -f $latest.Name, $latest.HashCount)
        return $latest
    }

    if (-not $AllowSkip) {
        Write-ErrMsg "NO VALID BACKUP FOUND in $BackupRoot!"
        Write-ErrMsg "Expected at least one timestamped backup subdirectory containing a non-empty SHA256SUMS.txt."
        Write-ErrMsg "Run .\scripts\stage1_device\backup_critical.ps1 (and QFIL 9008 cold backup) before flashing."
        throw "Backup verification failed. Pass -SkipBackupCheck only if you have an verified external/QFIL backup."
    }

    Write-Host ''
    Write-Host ('!' * 78) -ForegroundColor Red
    Write-Host '  DANGER: -SkipBackupCheck SUPPLIED AND NO LOCAL SHA256SUMS.txt BACKUP FOUND! ' -ForegroundColor Red
    Write-Host '  Flashing without verified EFS/modemst/ftm/abl/boot/QFIL 9008 backups can    ' -ForegroundColor Red
    Write-Host '  cause unrecoverable IMEI loss or hard brick on LM-G710VM.                   ' -ForegroundColor Red
    Write-Host ('!' * 78) -ForegroundColor Red
    Write-Host ''

    if ($IsDryRun) {
        Write-WarnMsg "[DRY-RUN] Extra confirmation token 'I-ACCEPT-BRICK-RISK-WITHOUT-BACKUP' would be required here."
        return $null
    }

    $skipToken = 'I-ACCEPT-BRICK-RISK-WITHOUT-BACKUP'
    $typed = Read-Host ("Type exact token '" + $skipToken + "' to continue WITHOUT a verified local backup")
    if ($typed -cne $skipToken) {
        throw "Backup bypass confirmation token did not match. Aborting safely."
    }
    Write-WarnMsg "Proceeding with -SkipBackupCheck after explicit operator override."
    return $null
}

function Test-AvbVbmetaDisabledImage {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "vbmeta image not found: $Path"
    }
    $fi = Get-Item -LiteralPath $Path
    if ($fi.Length -lt 256) {
        throw ("vbmeta image '{0}' is too small ({1} bytes); expected >= 256 bytes AVB2 header." -f $Path, $fi.Length)
    }
    $bytes = [System.IO.File]::ReadAllBytes($fi.FullName)
    $magic = [System.Text.Encoding]::ASCII.GetString($bytes, 0, 4)
    if ($magic -cne 'AVB0') {
        throw ("INVALID VBMETA MAGIC in '{0}': got '{1}', expected 'AVB0'." -f $Path, $magic)
    }
    # AVB2 AvbVBMetaImageHeader: flags is big-endian uint32 at byte offset 120
    $flags = ([uint32]$bytes[120] -shl 24) -bor ([uint32]$bytes[121] -shl 16) -bor ([uint32]$bytes[122] -shl 8) -bor ([uint32]$bytes[123])
    if ($flags -ne 3) {
        throw ("INVALID VBMETA FLAGS in '{0}': flags={1}, expected flags=3 (AVB_VBMETA_IMAGE_FLAGS_HASHTREE_DISABLED | VERIFICATION_DISABLED)." -f $Path, $flags)
    }
    $sha = (Get-FileHash -LiteralPath $fi.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    Write-Ok ("vbmeta verified: AVB0 magic, flags=3, size={0}, sha256={1}" -f (Format-ByteSize -Bytes $fi.Length), $sha.Substring(0, 16) + '...')
    return [PSCustomObject]@{
        Path   = $fi.FullName
        Length = $fi.Length
        Flags  = $flags
        Sha256 = $sha
    }
}

function Test-FlashImages {
    param(
        [hashtable]$Config,
        [string[]]$TargetBasePartitions,
        [string]$ResolvedSystemPath,
        [string]$ResolvedBootPath,
        [string]$ResolvedVbmetaPath
    )
    $maxSystem = [int64]$Config['TARGET_SYSTEM_MAX_BYTES']
    $budgetSystem = [int64]$Config['TARGET_SYSTEM_BUDGET_BYTES']
    $maxBoot = [int64]$Config['TARGET_BOOT_MAX_BYTES']

    $results = @{}

    if ($TargetBasePartitions -contains 'vbmeta') {
        $results['vbmeta'] = Test-AvbVbmetaDisabledImage -Path $ResolvedVbmetaPath
    }

    if ($TargetBasePartitions -contains 'boot') {
        if (-not (Test-Path -LiteralPath $ResolvedBootPath)) {
            throw "boot image not found: $ResolvedBootPath"
        }
        $bfi = Get-Item -LiteralPath $ResolvedBootPath
        if ($bfi.Length -le 0) {
            throw "boot image is empty (0 bytes): $ResolvedBootPath"
        }
        if ($bfi.Length -gt $maxBoot) {
            throw ("HARD SIZE LIMIT EXCEEDED for boot image: {0} > TARGET_BOOT_MAX_BYTES ({1})." -f (Format-ByteSize $bfi.Length), (Format-ByteSize $maxBoot))
        }
        $bHeader = New-Object byte[] 8
        $fs = [System.IO.File]::OpenRead($bfi.FullName)
        try { [void]$fs.Read($bHeader, 0, 8) } finally { $fs.Dispose() }
        $bMagic = [System.Text.Encoding]::ASCII.GetString($bHeader)
        if ($bMagic -cne 'ANDROID!') {
            Write-WarnMsg ("boot image header magic is '{0}' rather than 'ANDROID!' - verify boot image integrity before flashing." -f ($bMagic -replace '[^\x20-\x7E]', '?'))
        }
        $bSha = (Get-FileHash -LiteralPath $bfi.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        Write-Ok ("boot verified:   size={0} <= {1}, sha256={2}" -f (Format-ByteSize $bfi.Length), (Format-ByteSize $maxBoot), $bSha.Substring(0, 16) + '...')
        $results['boot'] = [PSCustomObject]@{
            Path   = $bfi.FullName
            Length = $bfi.Length
            Sha256 = $bSha
        }
    }

    if ($TargetBasePartitions -contains 'system') {
        if (-not (Test-Path -LiteralPath $ResolvedSystemPath)) {
            throw "system image not found: $ResolvedSystemPath"
        }
        $sfi = Get-Item -LiteralPath $ResolvedSystemPath
        if ($sfi.Length -le 0) {
            throw "system image is empty (0 bytes): $ResolvedSystemPath"
        }
        if ($sfi.Length -ge $maxSystem) {
            throw ("HARD SIZE LIMIT EXCEEDED for system image: {0} >= TARGET_SYSTEM_MAX_BYTES ({1}). Must be strictly < {2} bytes! Never modify GPT; debloat Stage 3 further." -f (Format-ByteSize $sfi.Length), (Format-ByteSize $maxSystem), $maxSystem)
        }
        if ($sfi.Length -ge $budgetSystem) {
            Write-Host ''
            Write-Host ('!' * 78) -ForegroundColor Yellow
            Write-Host ("  WARNING: system_port.img is {0}" -f (Format-ByteSize $sfi.Length)) -ForegroundColor Yellow
            Write-Host ("  This is >= TARGET_SYSTEM_BUDGET_BYTES ({0}), leaving minimal headroom" -f (Format-ByteSize $budgetSystem)) -ForegroundColor Yellow
            Write-Host ("  below the hard 4.43 GiB ceiling ({0})." -f (Format-ByteSize $maxSystem)) -ForegroundColor Yellow
            Write-Host ('!' * 78) -ForegroundColor Yellow
            Write-Host ''
        }
        $sSha = (Get-FileHash -LiteralPath $sfi.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        Write-Ok ("system verified: size={0} < {1}, sha256={2}" -f (Format-ByteSize $sfi.Length), (Format-ByteSize $maxSystem), $sSha.Substring(0, 16) + '...')
        $results['system'] = [PSCustomObject]@{
            Path   = $sfi.FullName
            Length = $sfi.Length
            Sha256 = $sSha
        }
    }

    return $results
}

function Resolve-TargetSlot {
    param(
        [string]$ExplicitSlot,
        [string]$FastbootBin,
        [switch]$IsDryRun
    )
    if (-not [string]::IsNullOrWhiteSpace($ExplicitSlot)) {
        $s = $ExplicitSlot.ToLowerInvariant()
        Write-Info ("Using operator-specified slot: " + $s)
        return $s
    }

    if ([string]::IsNullOrWhiteSpace($FastbootBin)) {
        if ($IsDryRun) {
            Write-WarnMsg "[DRY-RUN] fastboot not found on PATH; previewing with default slot 'a'."
            return 'a'
        }
        throw "Cannot auto-detect current-slot: fastboot binary not available."
    }

    Write-Info "Auto-detecting active slot via 'fastboot getvar current-slot'..."
    $res = Invoke-ExternalCapture -FilePath $FastbootBin -Arguments @('getvar', 'current-slot') -TimeoutMs 10000
    if ($res.Combined -match 'current-slot:\s*_?([abAB])\b') {
        $detected = $Matches[1].ToLowerInvariant()
        Write-Ok ("Detected active fastboot slot: " + $detected)
        return $detected
    }

    if ($IsDryRun) {
        Write-WarnMsg "[DRY-RUN] No fastboot device responded to 'getvar current-slot'; previewing with default slot 'a'."
        return 'a'
    }

    throw ("Failed to auto-detect current-slot via fastboot. Connect device in Fastboot mode or specify -Slot a|b. Output: " + $res.Combined)
}

function Invoke-SafeFastbootFlash {
    param(
        [Parameter(Mandatory = $true)][string]$FastbootBin,
        [Parameter(Mandatory = $true)][string]$SlottedPartition,
        [Parameter(Mandatory = $true)][string]$ImagePath,
        [Parameter(Mandatory = $true)]$ForbiddenSet,
        [string[]]$ExtraArgs = @(),
        [switch]$IsDryRun
    )
    # Last-line-of-defense safety check right before invoking fastboot
    Assert-PartitionSafeToFlash -PartitionName $SlottedPartition -ForbiddenSet $ForbiddenSet -RequireSlotSuffix

    $fbArgs = @('flash')
    if ($ExtraArgs.Count -gt 0) {
        $fbArgs += $ExtraArgs
    }
    $fbArgs += $SlottedPartition
    $fbArgs += $ImagePath

    $cmdPreview = ($FastbootBin + ' ' + ($fbArgs -join ' '))
    if ($IsDryRun) {
        Write-Host ("[DRY-RUN] " + $cmdPreview) -ForegroundColor Magenta
        return
    }

    Write-Info ("Executing: " + $cmdPreview)
    & $FastbootBin @fbArgs
    if ($LASTEXITCODE -ne 0) {
        throw ("fastboot flash failed for '{0}' with exit code {1}." -f $SlottedPartition, $LASTEXITCODE)
    }
    Write-Ok ("Flashed " + $SlottedPartition + " successfully.")
}

# ---------------------------------------------------------------------------
# ADB Polling & Log / Pstore Capture
# ---------------------------------------------------------------------------
function Get-AdbDeviceState {
    param([string]$AdbBin)
    $res = Invoke-ExternalCapture -FilePath $AdbBin -Arguments @('devices') -TimeoutMs 8000
    if ($res.TimedOut) {
        return [PSCustomObject]@{ State = 'none'; Serial = $null; Raw = 'timeout' }
    }
    $lines = $res.StdOut -split "`r?`n"
    foreach ($line in $lines) {
        $t = $line.Trim()
        if ([string]::IsNullOrWhiteSpace($t)) { continue }
        if ($t.StartsWith('List of devices')) { continue }
        if ($t.StartsWith('*')) { continue }
        if ($t -match '^(\S+)\s+(device|recovery|sideload|unauthorized|offline|bootloader)\b') {
            return [PSCustomObject]@{
                State  = $Matches[2]
                Serial = $Matches[1]
                Raw    = $t
            }
        }
    }
    return [PSCustomObject]@{ State = 'none'; Serial = $null; Raw = $res.Combined }
}

function Invoke-AdbCapture {
    param(
        [Parameter(Mandatory = $true)][string]$AdbBin,
        [Parameter(Mandatory = $true)][string]$LogDir,
        [int]$TimeoutSeconds,
        [int]$StreamSeconds
    )
    if (-not (Test-Path -LiteralPath $LogDir)) {
        New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
    }
    $pstoreDir = Join-Path $LogDir 'pstore'
    New-Item -ItemType Directory -Path $pstoreDir -Force | Out-Null

    $meta = [ordered]@{
        capture_started_utc = (Get-Date).ToUniversalTime().ToString('o')
        adb_state           = 'timeout'
        device_serial       = $null
        boot_completed      = 'unknown'
        slot_suffix         = 'unknown'
        android_release     = 'unknown'
        files_captured      = @()
        notes               = @()
    }

    Write-Info ("Polling for ADB device connection (timeout: {0}s)..." -f $TimeoutSeconds)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $detected = $null
    $warnedUnauthorized = $false

    while ((Get-Date) -lt $deadline) {
        $stateObj = Get-AdbDeviceState -AdbBin $AdbBin
        if ($stateObj.State -eq 'device' -or $stateObj.State -eq 'recovery') {
            $detected = $stateObj
            break
        }
        elseif ($stateObj.State -eq 'unauthorized' -and -not $warnedUnauthorized) {
            Write-WarnMsg "ADB device detected as 'unauthorized'. Accept RSA key on screen or verify boot ramdisk ro.adb.secure=0."
            $warnedUnauthorized = $true
        }
        Start-Sleep -Seconds 3
    }

    if ($null -eq $detected) {
        Write-WarnMsg ("ADB did not connect within {0}s. Device may be stuck before adbd/USB init, in crashdump, or in Fastboot." -f $TimeoutSeconds)
        $meta.notes += "ADB connection timed out after ${TimeoutSeconds}s. Boot into TWRP recovery to pull /sys/fs/pstore/* or switch slots via fastboot."
        return $meta
    }

    $meta.adb_state = $detected.State
    $meta.device_serial = $detected.Serial
    Write-Ok ("ADB connected: serial={0} state={1}" -f $detected.Serial, $detected.State)

    if ($detected.State -eq 'recovery') {
        Write-WarnMsg "Device landed in RECOVERY (e.g. TWRP) instead of normal Android OS! Collecting pstore & recovery logs..."
        $meta.notes += "Device detected in recovery/TWRP mode; collected pstore, dmesg, and recovery logs."
        $recDir = Join-Path $LogDir 'recovery'
        New-Item -ItemType Directory -Path $recDir -Force | Out-Null

        # dmesg in recovery
        $dmesgRes = Invoke-ExternalCapture -FilePath $AdbBin -Arguments @('-s', $detected.Serial, 'shell', 'dmesg') -TimeoutMs 20000
        if (-not [string]::IsNullOrWhiteSpace($dmesgRes.StdOut)) {
            $dPath = Join-Path $LogDir 'dmesg.txt'
            Write-Utf8NoBomFile -Path $dPath -Content $dmesgRes.StdOut
            $meta.files_captured += 'dmesg.txt'
        }

        # Pull /sys/fs/pstore/* and recovery logs
        $pstoreList = Invoke-ExternalCapture -FilePath $AdbBin -Arguments @('-s', $detected.Serial, 'shell', 'ls /sys/fs/pstore 2>/dev/null') -TimeoutMs 10000
        foreach ($f in ($pstoreList.StdOut -split "`r?`n")) {
            $fn = $f.Trim()
            if ([string]::IsNullOrWhiteSpace($fn)) { continue }
            $dest = Join-Path $pstoreDir $fn
            $pullRes = Invoke-ExternalCapture -FilePath $AdbBin -Arguments @('-s', $detected.Serial, 'pull', ("/sys/fs/pstore/" + $fn), $dest) -TimeoutMs 15000
            if (Test-Path -LiteralPath $dest) {
                $meta.files_captured += ("pstore/" + $fn)
            }
            elseif ($pullRes.Combined) {
                $catRes = Invoke-ExternalCapture -FilePath $AdbBin -Arguments @('-s', $detected.Serial, 'shell', ("cat /sys/fs/pstore/" + $fn)) -TimeoutMs 15000
                if (-not [string]::IsNullOrWhiteSpace($catRes.StdOut)) {
                    Write-Utf8NoBomFile -Path $dest -Content $catRes.StdOut
                    $meta.files_captured += ("pstore/" + $fn)
                }
            }
        }

        $recoveryTargets = @(
            @{ Remote = '/tmp/recovery.log'; Local = (Join-Path $recDir 'recovery.log'); Rel = 'recovery/recovery.log' },
            @{ Remote = '/cache/recovery/last_log'; Local = (Join-Path $recDir 'last_log.txt'); Rel = 'recovery/last_log.txt' },
            @{ Remote = '/proc/last_kmsg'; Local = (Join-Path $pstoreDir 'last_kmsg.txt'); Rel = 'pstore/last_kmsg.txt' }
        )
        foreach ($rt in $recoveryTargets) {
            [void](Invoke-ExternalCapture -FilePath $AdbBin -Arguments @('-s', $detected.Serial, 'pull', $rt.Remote, $rt.Local) -TimeoutMs 15000)
            if (Test-Path -LiteralPath $rt.Local) {
                $meta.files_captured += $rt.Rel
            }
        }
        return $meta
    }

    # Normal Android OS ADB mode
    # 1. getprop
    $propRes = Invoke-ExternalCapture -FilePath $AdbBin -Arguments @('-s', $detected.Serial, 'shell', 'getprop') -TimeoutMs 15000
    if (-not [string]::IsNullOrWhiteSpace($propRes.StdOut)) {
        Write-Utf8NoBomFile -Path (Join-Path $LogDir 'getprop.txt') -Content $propRes.StdOut
        $meta.files_captured += 'getprop.txt'
        if ($propRes.StdOut -match '\[sys\.boot_completed\]:\s*\[([^\]]*)\]') { $meta.boot_completed = $Matches[1] }
        if ($propRes.StdOut -match '\[ro\.boot\.slot_suffix\]:\s*\[([^\]]*)\]') { $meta.slot_suffix = $Matches[1] }
        if ($propRes.StdOut -match '\[ro\.build\.version\.release\]:\s*\[([^\]]*)\]') { $meta.android_release = $Matches[1] }
    }

    # 2. Optional streaming window if boot has not completed yet
    if ($StreamSeconds -gt 0 -and $meta.boot_completed -ne '1') {
        Write-Info ("Boot not yet completed (sys.boot_completed={0}); streaming logcat for up to {1}s..." -f $meta.boot_completed, $StreamSeconds)
        $streamRes = Invoke-ExternalCapture -FilePath $AdbBin -Arguments @('-s', $detected.Serial, 'logcat', '-b', 'all', '-v', 'threadtime') -TimeoutMs ($StreamSeconds * 1000)
        if (-not [string]::IsNullOrWhiteSpace($streamRes.StdOut)) {
            Write-Utf8NoBomFile -Path (Join-Path $LogDir 'logcat_stream.txt') -Content $streamRes.StdOut
            $meta.files_captured += 'logcat_stream.txt'
        }
        # Re-check boot_completed after window
        $bcCheck = Invoke-ExternalCapture -FilePath $AdbBin -Arguments @('-s', $detected.Serial, 'shell', 'getprop sys.boot_completed') -TimeoutMs 8000
        if (-not [string]::IsNullOrWhiteSpace($bcCheck.StdOut)) {
            $meta.boot_completed = $bcCheck.StdOut.Trim()
        }
    }

    # 3. Full ring-buffer logcat dump (-b all -d)
    Write-Info "Capturing 'adb logcat -b all -d -v threadtime'..."
    $lcRes = Invoke-ExternalCapture -FilePath $AdbBin -Arguments @('-s', $detected.Serial, 'logcat', '-b', 'all', '-d', '-v', 'threadtime') -TimeoutMs 30000
    if (-not [string]::IsNullOrWhiteSpace($lcRes.StdOut)) {
        Write-Utf8NoBomFile -Path (Join-Path $LogDir 'logcat_all.txt') -Content $lcRes.StdOut
        $meta.files_captured += 'logcat_all.txt'
        Write-Ok ("Saved logcat_all.txt ({0} chars)." -f $lcRes.StdOut.Length)
    }
    else {
        Write-WarnMsg ("logcat_all.txt capture returned empty output. stderr: " + $lcRes.StdErr.Trim())
    }

    # 4. dmesg with su / adb root fallback
    Write-Info "Capturing kernel dmesg..."
    $dmesgText = $null
    $d1 = Invoke-ExternalCapture -FilePath $AdbBin -Arguments @('-s', $detected.Serial, 'shell', 'dmesg') -TimeoutMs 20000
    if ($d1.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($d1.StdOut) -and ($d1.StdOut -notmatch 'Operation not permitted|Permission denied')) {
        $dmesgText = $d1.StdOut
    }
    else {
        Write-Info "Unprivileged dmesg denied; trying 'su -c dmesg'..."
        $d2 = Invoke-ExternalCapture -FilePath $AdbBin -Arguments @('-s', $detected.Serial, 'shell', 'su -c dmesg') -TimeoutMs 20000
        if ($d2.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($d2.StdOut) -and ($d2.StdOut -notmatch 'not found|Permission denied')) {
            $dmesgText = $d2.StdOut
        }
        else {
            Write-Info "Trying 'adb root' + dmesg fallback..."
            [void](Invoke-ExternalCapture -FilePath $AdbBin -Arguments @('-s', $detected.Serial, 'root') -TimeoutMs 10000)
            Start-Sleep -Seconds 2
            $d3 = Invoke-ExternalCapture -FilePath $AdbBin -Arguments @('-s', $detected.Serial, 'shell', 'dmesg') -TimeoutMs 20000
            if ($d3.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace($d3.StdOut)) {
                $dmesgText = $d3.StdOut
            }
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($dmesgText)) {
        Write-Utf8NoBomFile -Path (Join-Path $LogDir 'dmesg.txt') -Content $dmesgText
        $meta.files_captured += 'dmesg.txt'
        Write-Ok ("Saved dmesg.txt ({0} chars)." -f $dmesgText.Length)
    }
    else {
        Write-WarnMsg "Unable to read dmesg (requires permissive/root/su). Check pstore in TWRP if kernel crashed."
        $meta.notes += "dmesg capture failed (unprivileged shell without root/su)."
    }

    # 5. /sys/fs/pstore/* and exported pstore_last snapshots
    Write-Info "Checking /sys/fs/pstore/* and pstore_last exports..."
    $pstoreSources = @('/sys/fs/pstore', '/data/local/tmp/pstore_last', '/cache/pstore_last')
    $pstoreCount = 0
    foreach ($src in $pstoreSources) {
        $lsCmd = ("ls -1 {0} 2>/dev/null || su -c 'ls -1 {0} 2>/dev/null'" -f $src)
        $lsRes = Invoke-ExternalCapture -FilePath $AdbBin -Arguments @('-s', $detected.Serial, 'shell', $lsCmd) -TimeoutMs 10000
        $entries = @($lsRes.StdOut -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -notmatch 'No such file|Permission denied|not found' })
        foreach ($entry in $entries) {
            $safePrefix = ($src -replace '^/', '' -replace '/', '_')
            $localName = ($safePrefix + '__' + ($entry -replace '[^a-zA-Z0-9._-]', '_'))
            $localPath = Join-Path $pstoreDir $localName
            $catCmd = ("cat {0}/{1} 2>/dev/null || su -c 'cat {0}/{1} 2>/dev/null'" -f $src, $entry)
            $catRes = Invoke-ExternalCapture -FilePath $AdbBin -Arguments @('-s', $detected.Serial, 'shell', $catCmd) -TimeoutMs 15000
            if (-not [string]::IsNullOrWhiteSpace($catRes.StdOut)) {
                Write-Utf8NoBomFile -Path $localPath -Content $catRes.StdOut
                $meta.files_captured += ("pstore/" + $localName)
                $pstoreCount++
            }
        }
    }
    if ($pstoreCount -gt 0) {
        Write-Ok ("Captured {0} pstore file(s) into pstore/." -f $pstoreCount)
    }
    else {
        Write-Info "No pstore crash dumps found (normal on clean cold boot)."
    }

    return $meta
}

# ---------------------------------------------------------------------------
# Built-in Triage Analyzer (works post-capture AND standalone -AnalyzeLogDir)
# ---------------------------------------------------------------------------
function Invoke-TriageAnalysis {
    param(
        [Parameter(Mandatory = $true)][string]$LogDir,
        [System.Collections.IDictionary]$CaptureMeta
    )
    if (-not (Test-Path -LiteralPath $LogDir)) {
        throw "Log directory not found for analysis: $LogDir"
    }

    $fullLogDir = [System.IO.Path]::GetFullPath($LogDir)
    Write-Banner ("Triage Log Analyzer: " + $fullLogDir)

    # Required 13 signatures + supplemental high-signal indicators
    $signatures = @(
        [PSCustomObject]@{ Key = 'keystore2';        Pattern = 'keystore2';                                       Category = 'error';   Weight = 95; Cause = 'Android 12 keystore2 <-> G7 Keymaster 3.0 HIDL incompatibility or early_boot_ended hang'; Hint = 'Check patches/keystore2/README.md and patches/props/a12_mitigations.prop; verify android.hardware.keymaster@3.0 service is running, disable StrongBox XML, or test Android 11 (20x) fallback profile.' },
        [PSCustomObject]@{ Key = 'keymaster';        Pattern = 'keymaster';                                       Category = 'error';   Weight = 90; Cause = 'Keymaster 3.0 HAL failure / binder mismatch with Android 12/11 keystore'; Hint = 'Inspect keymaster@3.0 errors in logcat; confirm vendor keymaster HAL starts cleanly and patches/vintf/compatibility_matrix_relax.xml marks keymaster@3.0 optional.' },
        [PSCustomObject]@{ Key = 'vold';             Pattern = '\bvold\b';                                        Category = 'error';   Weight = 92; Cause = 'vold / FBE userdata encryption or mount failure (ICE/ext4/f2fs mismatch)'; Hint = 'Verify userdata encryption state (format data in TWRP for PoC or inspect fstab FBE flags per patches/keystore2/README.md). Confirm kernel ext4/f2fs ICE encryption config.' },
        [PSCustomObject]@{ Key = 'lge-res';          Pattern = 'lge-res|capp_cupss';                              Category = 'error';   Weight = 85; Cause = 'Missing lge-res framework resources or broken CUPSS rootdir (/oem/OP vs /system/product)'; Hint = 'Confirm /system/framework/lge-res/lge-res.apk survived Stage 3 debloat whitelist and check ro.vendor.lge.capp_cupss.rootdir mapping in patches/props/judyln_common.prop.' },
        [PSCustomObject]@{ Key = 'SurfaceFlinger';   Pattern = 'SurfaceFlinger';                                  Category = 'error';   Weight = 88; Cause = 'SurfaceFlinger / HWC display composer or notch/cutout resource failure'; Hint = 'Check HWC / Gralloc / Vulkan binder logs in logcat; verify DPI 560 and patches/cutout/judyln_cutout_overlay/ config.' },
        [PSCustomObject]@{ Key = 'hwservicemanager'; Pattern = 'hwservicemanager';                                Category = 'error';   Weight = 84; Cause = 'VINTF / HIDL HAL lookup failure (Android 10 vendor vs Android 12/11 framework)'; Hint = 'Check which HIDL interface failed lookup; add missing vendor.lge.hardware.* or android.hardware.* entries as optional="true" in patches/vintf/compatibility_matrix_relax.xml.' },
        [PSCustomObject]@{ Key = 'avc: denied';      Pattern = 'avc:\s*denied';                                   Category = 'warn';    Weight = 65; Cause = 'SELinux denials blocking framework/vendor interaction'; Hint = 'Verify kernel has CONFIG_SECURITY_SELINUX_DEVELOP=y and cmdline contains androidboot.selinux=permissive (Stage 4). If enforcing, denials are fatal.' },
        [PSCustomObject]@{ Key = 'FATAL EXCEPTION';  Pattern = 'FATAL EXCEPTION';                                 Category = 'error';   Weight = 82; Cause = 'Java SystemServer / LGSystemUI / framework unhandled exception'; Hint = 'Read the stack trace immediately below FATAL EXCEPTION in logcat_all.txt (often LG UX 10 priv-app permissions, missing lge-res, or API mismatch).' },
        [PSCustomObject]@{ Key = 'Trustonic';        Pattern = 'Trustonic|tbase|McRegistry|vendor\.trustonic';    Category = 'error';   Weight = 78; Cause = 'Velvet 4G Trustonic TEE service crashing on G7 QSEE hardware'; Hint = 'Ensure Trustonic binaries/services are disabled by Stage 3 debloat_blacklist.txt and patches/init/init.judyln_ux10_poc.rc.' },
        [PSCustomObject]@{ Key = 'SIGSEGV';          Pattern = 'SIGSEGV|Fatal signal 11|tombstone';               Category = 'error';   Weight = 86; Cause = 'Native binary/HAL segmentation fault (ABI/VNDK/library mismatch)'; Hint = 'Inspect backtrace/fault address around SIGSEGV in logcat_all.txt; check VNDK version and donor vs stock vendor shared libraries.' },
        [PSCustomObject]@{ Key = 'watchdog';         Pattern = 'watchdog|Watchdog|WATCHDOG';                      Category = 'error';   Weight = 80; Cause = 'SystemServer or hardware watchdog timeout (blocked binder/HAL thread)'; Hint = 'Look for blocked monitor/thread dump before Watchdog kill; frequently secondary to keystore2/hwservicemanager/vold stall.' },
        [PSCustomObject]@{ Key = 'boot_completed';   Pattern = 'boot_completed|sys\.boot_completed';              Category = 'info';    Weight = 10; Cause = 'Boot milestone marker observed (check value=1 for full userspace boot)'; Hint = 'If sys.boot_completed=1 is present, OS reached launcher/setup stage; focus remaining triage on UI/sensors/audio/DPI polish.' },
        [PSCustomObject]@{ Key = 'BootAnimation';    Pattern = 'BootAnimation|bootanim';                          Category = 'info';    Weight = 25; Cause = 'BootAnimation lifecycle marker (looping forever indicates SystemServer/SurfaceFlinger stall)'; Hint = 'If BootAnimation starts but never exits, correlate with FATAL EXCEPTION, keystore2, vold, or SurfaceFlinger errors.' },
        [PSCustomObject]@{ Key = 'UDFPS/Egistec';    Pattern = 'egistec|udfps|\bfod\b|optical.*finger';           Category = 'warn';    Weight = 72; Cause = 'Velvet 4G optical UDFPS overlay/service conflict with G7 rear capacitive fingerprint'; Hint = 'Verify Stage 3 debloat removed Egistec/UDFPS assets and patches/props/judyln_common.prop sets persist.vendor.fingerprint.type=rear.' },
        [PSCustomObject]@{ Key = 'KernelPanic';      Pattern = 'Kernel panic|Unable to handle kernel|BUG: failure|ramoops'; Category = 'error'; Weight = 100; Cause = 'Kernel panic / ramoops crash detected in dmesg or pstore'; Hint = 'Inspect dmesg.txt and pstore/* immediately; verify Stage 4 boot_port.img kernel config and DTB/ramdisk integrity.' }
    )

    $stats = @{}
    foreach ($sig in $signatures) {
        $stats[$sig.Key] = [PSCustomObject]@{
            Key        = $sig.Key
            Pattern    = $sig.Pattern
            Category   = $sig.Category
            Weight     = $sig.Weight
            Cause      = $sig.Cause
            Hint       = $sig.Hint
            TotalHits  = 0
            ErrorHits  = 0
            Samples    = New-Object 'System.Collections.Generic.List[string]'
        }
    }

    $logFiles = @(Get-ChildItem -LiteralPath $fullLogDir -Recurse -File -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -ne 'triage_summary.md' -and $_.Length -gt 0 -and $_.Length -lt 104857600
    })

    $totalLinesScanned = 0
    $bootCompletedSuccess = $false
    $selinuxEnforcingSeen = $false
    $errorSignalRegex = '(?i)\b(E/|F/|ERROR|FATAL|FAILED|CRASH|DENIED|EXCEPTION|SIGSEGV|ABRT|PANIC|TIMED OUT|TIMEOUT|CANNOT|UNABLE|DIED|MISSING)\b'

    foreach ($lf in $logFiles) {
        $relPath = $lf.FullName.Substring($fullLogDir.Length).TrimStart('\', '/')
        $lineNum = 0
        try {
            $reader = [System.IO.File]::OpenText($lf.FullName)
            try {
                while ($null -ne ($line = $reader.ReadLine())) {
                    $lineNum++
                    $totalLinesScanned++

                    if ($line -match 'sys\.boot_completed\s*[=:]\s*\[?1\]?') {
                        $bootCompletedSuccess = $true
                    }
                    if ($line -match 'permissive=0') {
                        $selinuxEnforcingSeen = $true
                    }

                    foreach ($sig in $signatures) {
                        if ($line -match $sig.Pattern) {
                            $st = $stats[$sig.Key]
                            $st.TotalHits++
                            if ($line -match $errorSignalRegex -or $sig.Key -in @('avc: denied', 'FATAL EXCEPTION', 'SIGSEGV', 'KernelPanic')) {
                                $st.ErrorHits++
                            }
                            if ($st.Samples.Count -lt 5) {
                                $snippet = $line.Trim()
                                if ($snippet.Length -gt 180) {
                                    $snippet = $snippet.Substring(0, 177) + '...'
                                }
                                $st.Samples.Add(("{0}:{1}: {2}" -f $relPath, $lineNum, $snippet))
                            }
                        }
                    }
                }
            }
            finally {
                $reader.Dispose()
            }
        }
        catch {
            Write-WarnMsg ("Skipped unreadable file '{0}': {1}" -f $relPath, $_.Exception.Message)
        }
    }

    # Compute probable root cause ranking
    $candidates = @()
    foreach ($sig in $signatures) {
        $st = $stats[$sig.Key]
        if ($st.TotalHits -eq 0) { continue }
        if ($sig.Key -eq 'boot_completed') { continue }
        if ($sig.Key -eq 'BootAnimation' -and $bootCompletedSuccess -and $st.ErrorHits -eq 0) { continue }

        $score = 0
        if ($st.ErrorHits -gt 0) {
            $score = $st.Weight + [math]::Min(25, $st.ErrorHits * 2)
        }
        elseif ($sig.Category -eq 'warn') {
            $score = [int]($st.Weight * 0.7) + [math]::Min(15, $st.TotalHits)
        }
        else {
            # Informational mention only without explicit error token
            $score = [int]($st.Weight * 0.35) + [math]::Min(10, $st.TotalHits)
        }

        if ($sig.Key -eq 'avc: denied' -and $selinuxEnforcingSeen) {
            $score += 35
        }

        $candidates += [PSCustomObject]@{
            Key       = $st.Key
            Score     = $score
            TotalHits = $st.TotalHits
            ErrorHits = $st.ErrorHits
            Cause     = $st.Cause
            Hint      = $st.Hint
        }
    }

    $ranked = @($candidates | Sort-Object -Property Score, ErrorHits, TotalHits -Descending)

    # Console summary (color-coded)
    Write-Host ("Files scanned: {0} | Total lines: {1:N0}" -f $logFiles.Count, $totalLinesScanned) -ForegroundColor Cyan
    if ($bootCompletedSuccess) {
        Write-Host "BOOT MILESTONE: sys.boot_completed=1 DETECTED!" -ForegroundColor Green
    }
    elseif ($logFiles.Count -eq 0) {
        Write-Host "BOOT MILESTONE: NO LOG FILES CAPTURED (ADB did not come online or directory empty)." -ForegroundColor Red
    }
    else {
        Write-Host "BOOT MILESTONE: sys.boot_completed=1 NOT observed in captured logs." -ForegroundColor Yellow
    }

    if ($selinuxEnforcingSeen) {
        Write-Host "SELINUX ALERT: Found 'permissive=0' in avc: denied logs! Kernel is ENFORCING - check CONFIG_SECURITY_SELINUX_DEVELOP=y!" -ForegroundColor Red
    }

    Write-Host ''
    Write-Host 'Keyword Hit Summary:' -ForegroundColor Cyan
    foreach ($sig in $signatures) {
        $st = $stats[$sig.Key]
        $lineText = ("  {0,-18} total={1,-6} error_lines={2,-6}" -f $st.Key, $st.TotalHits, $st.ErrorHits)
        if ($st.Key -eq 'boot_completed' -and $bootCompletedSuccess) {
            Write-Host $lineText -ForegroundColor Green
        }
        elseif ($st.ErrorHits -gt 0 -and $st.Category -eq 'error') {
            Write-Host $lineText -ForegroundColor Red
        }
        elseif ($st.TotalHits -gt 0 -and $st.Category -eq 'warn') {
            Write-Host $lineText -ForegroundColor Yellow
        }
        elseif ($st.TotalHits -gt 0) {
            Write-Host $lineText -ForegroundColor White
        }
        else {
            Write-Host $lineText -ForegroundColor DarkGray
        }
    }

    Write-Host ''
    Write-Host 'Probable Root Cause Ranking:' -ForegroundColor Cyan
    if ($ranked.Count -eq 0) {
        if ($bootCompletedSuccess) {
            Write-Host '  No critical crash signatures detected; device appears to have reached boot_completed=1.' -ForegroundColor Green
        }
        else {
            Write-Host '  No known crash signatures matched (logs empty or failure occurred before ADB/logcat init).' -ForegroundColor Yellow
            Write-Host '  Next action: Boot TWRP to pull /sys/fs/pstore/*, verify vbmeta flags=3 & boot_port.img kernel, or switch slot.' -ForegroundColor Yellow
        }
    }
    else {
        $rank = 1
        foreach ($item in ($ranked | Select-Object -First 5)) {
            $color = 'Yellow'
            if ($item.Score -ge 90) { $color = 'Red' }
            Write-Host ("  #{0} [{1}] (score={2}, hits={3}, errors={4}) - {5}" -f $rank, $item.Key, $item.Score, $item.TotalHits, $item.ErrorHits, $item.Cause) -ForegroundColor $color
            Write-Host ("      Next action: {0}" -f $item.Hint) -ForegroundColor Gray
            $rank++
        }
    }

    # Build triage_summary.md
    $md = New-Object System.Text.StringBuilder
    [void]$md.AppendLine('# LG G7 ThinQ (LM-G710VM / judyln) LG UX 10 PoC - Triage Summary')
    [void]$md.AppendLine('')
    [void]$md.AppendLine(('- **Generated (UTC)**: `{0}`' -f (Get-Date).ToUniversalTime().ToString('o')))
    [void]$md.AppendLine(('- **Log Directory**: `{0}`' -f $fullLogDir))
    [void]$md.AppendLine(('- **Files Scanned**: `{0}` ({1:N0} lines)' -f $logFiles.Count, $totalLinesScanned))
    if ($null -ne $CaptureMeta) {
        [void]$md.AppendLine(('- **ADB State**: `{0}` (Serial: `{1}`)' -f $CaptureMeta['adb_state'], $CaptureMeta['device_serial']))
        [void]$md.AppendLine(('- **Slot Suffix**: `{0}` | **Android Release**: `{1}` | **sys.boot_completed**: `{2}`' -f $CaptureMeta['slot_suffix'], $CaptureMeta['android_release'], $CaptureMeta['boot_completed']))
    }
    [void]$md.AppendLine(('- **Boot Completed Observed**: `{0}`' -f $bootCompletedSuccess))
    if ($selinuxEnforcingSeen) {
        [void]$md.AppendLine('- **SELinux Warning**: `permissive=0` detected in AVC logs -> kernel is ENFORCING (`CONFIG_SECURITY_SELINUX_DEVELOP=y` or cmdline missing!).')
    }
    [void]$md.AppendLine('')

    [void]$md.AppendLine('## 1. Probable Root Cause Ranking')
    [void]$md.AppendLine('')
    if ($ranked.Count -eq 0) {
        if ($bootCompletedSuccess) {
            [void]$md.AppendLine('No critical crash signatures were triggered and `sys.boot_completed=1` was observed.')
        }
        else {
            [void]$md.AppendLine('No crash signatures matched. Likely causes:')
            [void]$md.AppendLine('1. **Pre-ADB / Early Kernel or Init Hang**: Device never brought up `adbd` over USB.')
            [void]$md.AppendLine('   - **Next Action**: Reboot to TWRP (`VolDown + Power` -> Fastboot -> `fastboot boot twrp.img`), pull `/sys/fs/pstore/*`, verify `vbmeta_disabled.img` (`flags=3`), and check Stage 4 `boot_port.img` ramdisk (`ro.adb.secure=0`, `persist.sys.usb.config=mtp,adb`).')
        }
    }
    else {
        [void]$md.AppendLine('| Rank | Signature | Score | Total Hits | Error Lines | Probable Root Cause | Recommended Next Action |')
        [void]$md.AppendLine('|---:|---|---:|---:|---:|---|---|')
        $rank = 1
        foreach ($item in ($ranked | Select-Object -First 8)) {
            [void]$md.AppendLine(('| {0} | `{1}` | {2} | {3} | {4} | {5} | {6} |' -f $rank, $item.Key, $item.Score, $item.TotalHits, $item.ErrorHits, $item.Cause, $item.Hint))
            $rank++
        }
    }
    [void]$md.AppendLine('')

    [void]$md.AppendLine('## 2. Keyword Hit Counts')
    [void]$md.AppendLine('')
    [void]$md.AppendLine('| Keyword | Total Hits | Error-Context Hits |')
    [void]$md.AppendLine('|---|---:|---:|')
    foreach ($sig in $signatures) {
        $st = $stats[$sig.Key]
        [void]$md.AppendLine(('| `{0}` | {1} | {2} |' -f $st.Key, $st.TotalHits, $st.ErrorHits))
    }
    [void]$md.AppendLine('')

    [void]$md.AppendLine('## 3. Matched Log Excerpts')
    [void]$md.AppendLine('')
    $anySamples = $false
    foreach ($sig in $signatures) {
        $st = $stats[$sig.Key]
        if ($st.Samples.Count -gt 0) {
            $anySamples = $true
            [void]$md.AppendLine(('### `{0}` ({1} total / {2} error lines)' -f $st.Key, $st.TotalHits, $st.ErrorHits))
            [void]$md.AppendLine('```text')
            foreach ($s in $st.Samples) {
                [void]$md.AppendLine($s)
            }
            [void]$md.AppendLine('```')
            [void]$md.AppendLine('')
        }
    }
    if (-not $anySamples) {
        [void]$md.AppendLine('_No matching excerpts found in the scanned files._')
        [void]$md.AppendLine('')
    }

    [void]$md.AppendLine('## 4. TWRP / Emergency Recovery Fallback')
    [void]$md.AppendLine('')
    [void]$md.AppendLine('If ADB did not come online or the device bootlooped before userspace init:')
    [void]$md.AppendLine('1. Force reboot to Download/Fastboot (`VolDown + Power`, then enter Fastboot).')
    [void]$md.AppendLine('2. Boot TWRP temporarily (`fastboot boot twrp_judyln.img`) and pull crash dumps:')
    [void]$md.AppendLine('   ```powershell')
    [void]$md.AppendLine('   adb pull /sys/fs/pstore/ .\pstore_dump\')
    [void]$md.AppendLine('   adb shell dmesg > .\dmesg_twrp.txt')
    [void]$md.AppendLine('   ```')
    [void]$md.AppendLine('3. To immediately recover the stock Android 10 slot without losing data, switch active slot:')
    [void]$md.AppendLine('   ```powershell')
    [void]$md.AppendLine('   fastboot --set-active=a   # or b (the untouched stock slot)')
    [void]$md.AppendLine('   fastboot reboot')
    [void]$md.AppendLine('   ```')

    $summaryPath = Join-Path $fullLogDir 'triage_summary.md'
    Write-Utf8NoBomFile -Path $summaryPath -Content $md.ToString()
    Write-Ok ("Wrote triage summary report: " + $summaryPath)

    return $summaryPath
}

# ---------------------------------------------------------------------------
# Main Execution Flow
# ---------------------------------------------------------------------------
try {
    $repoRoot = Resolve-RepoRoot
    $resolvedConfigPath = if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
        Join-Path $repoRoot 'config.env'
    }
    else {
        [System.IO.Path]::GetFullPath($ConfigPath)
    }

    $cfg = Import-ConfigEnv -Path $resolvedConfigPath
    $forbiddenSet = Get-ForbiddenPartitionSet -Config $cfg

    # Always validate -Partitions immediately (even in -DryRun / -CaptureOnly) so forbidden targets are rejected hard
    $normalizedTargetParts = @()
    foreach ($p in $Partitions) {
        Assert-PartitionSafeToFlash -PartitionName $p -ForbiddenSet $forbiddenSet
        $base = ($p.Trim() -replace '_(a|b)$', '').ToLowerInvariant()
        if ($normalizedTargetParts -notcontains $base) {
            $normalizedTargetParts += $base
        }
    }

    # Mode A: Standalone Log Analysis
    if (-not [string]::IsNullOrWhiteSpace($AnalyzeLogDir)) {
        $resolvedAnalyzeDir = Resolve-RepoPath -RepoRoot $repoRoot -RelativeOrAbsolute $AnalyzeLogDir
        [void](Invoke-TriageAnalysis -LogDir $resolvedAnalyzeDir -CaptureMeta $null)
        exit 0
    }

    Write-Banner ("Stage 5 Flash & Triage - {0} ({1})" -f $cfg['TARGET_MODEL'], $cfg['TARGET_DEVICE'])
    Write-Info ("Repo Root: " + $repoRoot)
    Write-Info ("Config:    " + $resolvedConfigPath)

    $backupDir = Resolve-RepoPath -RepoRoot $repoRoot -RelativeOrAbsolute $cfg['BACKUP_DIR']
    $logsRoot = Resolve-RepoPath -RepoRoot $repoRoot -RelativeOrAbsolute $cfg['LOGS_DIR']
    $sysPath = if ([string]::IsNullOrWhiteSpace($SystemImg)) { Resolve-RepoPath -RepoRoot $repoRoot -RelativeOrAbsolute $cfg['OUT_SYSTEM_IMG'] } else { [System.IO.Path]::GetFullPath($SystemImg) }
    $bootPath = if ([string]::IsNullOrWhiteSpace($BootImg)) {
        $enforcingCandidate = Resolve-RepoPath -RepoRoot $repoRoot -RelativeOrAbsolute 'artifacts/out/boot_port_enforcing.img'
        if (Test-Path -LiteralPath $enforcingCandidate) { $enforcingCandidate } else { Resolve-RepoPath -RepoRoot $repoRoot -RelativeOrAbsolute $cfg['OUT_BOOT_IMG'] }
    } else {
        [System.IO.Path]::GetFullPath($BootImg)
    }
    $vbmetaPath = if ([string]::IsNullOrWhiteSpace($VbmetaImg)) { Resolve-RepoPath -RepoRoot $repoRoot -RelativeOrAbsolute $cfg['OUT_VBMETA_IMG'] } else { [System.IO.Path]::GetFullPath($VbmetaImg) }

    # Mode B: Flash + Capture (unless -CaptureOnly)
    if (-not $CaptureOnly) {
        $fastbootBin = Resolve-ToolBinary -ExplicitPath $FastbootPath -BinaryName 'fastboot' -Optional:$DryRun
        if ([string]::IsNullOrWhiteSpace($fastbootBin) -and $DryRun) {
            $fastbootBin = 'fastboot'
        }

        # 1. Backup safety check
        [void](Test-BackupRequirement -BackupRoot $backupDir -AllowSkip:$SkipBackupCheck -IsDryRun:$DryRun)

        # 2. Image size + AVB0 flags=3 validation
        $verifiedImages = Test-FlashImages -Config $cfg -TargetBasePartitions $normalizedTargetParts `
            -ResolvedSystemPath $sysPath -ResolvedBootPath $bootPath -ResolvedVbmetaPath $vbmetaPath

        # 3. Resolve target slot (a or b)
        $targetSlot = Resolve-TargetSlot -ExplicitSlot $Slot -FastbootBin $(if ($fastbootBin -eq 'fastboot') { '' } else { $fastbootBin }) -IsDryRun:$DryRun
        $slotUpper = $targetSlot.ToUpperInvariant()
        $confirmToken = ("FLASH-JUDYLN-SLOT-" + $slotUpper)

        # Build ordered flash plan: vbmeta -> boot -> system
        $flashOrder = @('vbmeta', 'boot', 'system')
        $plan = @()
        foreach ($basePart in $flashOrder) {
            if ($normalizedTargetParts -contains $basePart) {
                $slotted = ($basePart + '_' + $targetSlot)
                Assert-PartitionSafeToFlash -PartitionName $slotted -ForbiddenSet $forbiddenSet -RequireSlotSuffix
                $extra = @()
                if ($basePart -eq 'vbmeta') {
                    $extra = @('--disable-verity', '--disable-verification')
                }
                $plan += [PSCustomObject]@{
                    Base      = $basePart
                    Slotted   = $slotted
                    Image     = $verifiedImages[$basePart].Path
                    Length    = $verifiedImages[$basePart].Length
                    Sha256    = $verifiedImages[$basePart].Sha256
                    ExtraArgs = $extra
                }
            }
        }

        Write-Banner ("FLASH PLAN REVIEW (Target: {0} / {1} / Slot {2})" -f $cfg['TARGET_MODEL'], $cfg['TARGET_DEVICE'], $slotUpper)
        foreach ($step in $plan) {
            Write-Host ("  -> {0,-10} <= {1}" -f $step.Slotted, $step.Image) -ForegroundColor White
            Write-Host ("     Size: {0} | SHA256: {1}" -f (Format-ByteSize $step.Length), $step.Sha256) -ForegroundColor DarkGray
            if ($step.ExtraArgs.Count -gt 0) {
                Write-Host ("     Flags: {0}" -f ($step.ExtraArgs -join ' ')) -ForegroundColor DarkGray
            }
        }
        Write-Host ''
        Write-WarnMsg "No fastboot erase, fastboot format, or GPT commands will ever be executed."

        if ($DryRun) {
            Write-Host ("[DRY-RUN] Interactive confirmation token required on real run: " + $confirmToken) -ForegroundColor Magenta
        }
        else {
            $userInput = Read-Host ("Type exact confirmation token '" + $confirmToken + "' to begin flashing")
            if ($userInput -cne $confirmToken) {
                Write-ErrMsg ("Confirmation token mismatch (expected '{0}'). Aborting without flashing." -f $confirmToken)
                exit 2
            }
            Write-Ok "Confirmation token accepted."
        }

        # Execute flash plan
        foreach ($step in $plan) {
            Invoke-SafeFastbootFlash -FastbootBin $fastbootBin -SlottedPartition $step.Slotted `
                -ImagePath $step.Image -ForbiddenSet $forbiddenSet -ExtraArgs $step.ExtraArgs -IsDryRun:$DryRun
        }

        # Reboot unless -SkipReboot
        if (-not $SkipReboot) {
            if ($DryRun) {
                Write-Host ("[DRY-RUN] " + $fastbootBin + " reboot") -ForegroundColor Magenta
            }
            else {
                Write-Info "Rebooting device via 'fastboot reboot'..."
                & $fastbootBin reboot
                if ($LASTEXITCODE -ne 0) {
                    Write-WarnMsg ("'fastboot reboot' returned exit code {0}; reboot manually if needed." -f $LASTEXITCODE)
                }
            }
        }
        else {
            Write-Info "-SkipReboot specified; leaving device in Fastboot mode."
        }
    }
    else {
        Write-Info "-CaptureOnly mode: skipping pre-flash checks and fastboot flashing."
    }

    # Mode C: Post-Flash ADB Capture + Triage Analysis
    if ($DryRun) {
        $previewStamp = (Get-Date).ToString('yyyyMMdd_HHmmss')
        $previewLogDir = Join-Path $logsRoot ("triage_" + $previewStamp)
        Write-Host ("[DRY-RUN] Would poll ADB for up to {0}s, capture logcat/dmesg/pstore into '{1}', and generate triage_summary.md." -f $LogTimeoutSeconds, $previewLogDir) -ForegroundColor Magenta
        Write-Ok "Dry-run completed with 0 errors."
        exit 0
    }

    if ($SkipReboot -and -not $CaptureOnly) {
        Write-Info "Skipping post-flash ADB polling because -SkipReboot was set. Run with -CaptureOnly after rebooting."
        exit 0
    }

    $adbBin = Resolve-ToolBinary -ExplicitPath $AdbPath -BinaryName 'adb'
    $timestamp = (Get-Date).ToString('yyyyMMdd_HHmmss')
    $triageDir = Join-Path $logsRoot ("triage_" + $timestamp)
    New-Item -ItemType Directory -Path $triageDir -Force | Out-Null

    $captureMeta = Invoke-AdbCapture -AdbBin $adbBin -LogDir $triageDir -TimeoutSeconds $LogTimeoutSeconds -StreamSeconds $LogcatCaptureSeconds
    $summaryFile = Invoke-TriageAnalysis -LogDir $triageDir -CaptureMeta $captureMeta
    Write-Ok ("Stage 5 triage complete. Summary: " + $summaryFile)
    exit 0
}
catch {
    Write-ErrMsg $_.Exception.Message
    exit 1
}
