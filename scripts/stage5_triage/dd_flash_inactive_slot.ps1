<#
.SYNOPSIS
    ADB + Magisk Root inactive-slot DD flasher for LG G7 ThinQ (LM-G710VM, judyln) LG UX 10 PoC.
.DESCRIPTION
    Compatible with Windows PowerShell 5.1 and PowerShell 7 (pwsh).
    Designed for hosts where LG Fastboot / Download Mode USB negotiation fails, while normal-boot
    ADB + Magisk Root (uid=0) is stable.

    Hard safety guarantees:
      - Reads ro.boot.slot_suffix and strictly locks writes to the OPPOSITE inactive slot only.
      - Rejects the active slot and every entry in FORBIDDEN_FLASH_PARTITIONS (abl/xbl/tz/modem/
        modemst1/modemst2/fsg/fsc/ftm/laf/persist/drm/OP/gpt, etc.).
      - Verifies backup SHA256SUMS.txt, image sizes, and AVB0 flags=3 before any write.
      - Uses HIDL bootctl against android.hardware.boot@1.0::IBootControl/default
        (never modifies raw GPT bytes).
      - Verifies active slot is marked successful before allowing slot switch.
      - Verifies every push and every block write by SHA256 readback.
      - Requires exact interactive confirmation token before live writes.
.EXAMPLE
    .\scripts\stage5_triage\dd_flash_inactive_slot.ps1 -DryRun
.EXAMPLE
    .\scripts\stage5_triage\dd_flash_inactive_slot.ps1
.EXAMPLE
    .\scripts\stage5_triage\dd_flash_inactive_slot.ps1 -SkipReboot
#>

[CmdletBinding()]
param(
    [switch]$DryRun,

    [switch]$SkipVendorSync,

    [switch]$SkipSystem,

    [switch]$SkipSlotSwitch,

    [switch]$SkipReboot,

    [string]$ConfirmationToken,

    [string]$BackupDir,

    [string]$BootctlPath,

    [string]$SystemImg,

    [string]$BootImg,

    [string]$VbmetaImg,

    [string]$Serial,

    [string]$AdbPath,

    [string]$ConfigPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Console & Encoding Helpers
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

function Resolve-RepoRoot {
    $stageDir = $PSScriptRoot
    $scriptsDir = Split-Path -Parent $stageDir
    return (Split-Path -Parent $scriptsDir)
}

function Resolve-RepoPath {
    param(
        [string]$RepoRoot,
        [string]$RelativeOrAbsPath
    )
    if ([System.IO.Path]::IsPathRooted($RelativeOrAbsPath)) {
        return $RelativeOrAbsPath
    }
    $winRel = $RelativeOrAbsPath -replace '/', '\'
    return (Join-Path $RepoRoot $winRel)
}

# ---------------------------------------------------------------------------
# Config Loader
# ---------------------------------------------------------------------------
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
        'TARGET_VENDOR_MAX_BYTES',
        'TARGET_BOOT_MAX_BYTES',
        'BACKUP_DIR',
        'TOOLS_DIR',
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

# ---------------------------------------------------------------------------
# External Tool & ADB Helpers
# ---------------------------------------------------------------------------
function Resolve-AdbExecutable {
    param([string]$OverridePath)
    if (-not [string]::IsNullOrWhiteSpace($OverridePath)) {
        if (-not (Test-Path -LiteralPath $OverridePath)) {
            throw "Specified -AdbPath not found: $OverridePath"
        }
        return (Resolve-Path -LiteralPath $OverridePath).Path
    }
    $cmd = Get-Command adb -ErrorAction SilentlyContinue
    if ($null -eq $cmd) {
        throw "adb not found on PATH. Provide -AdbPath or add platform-tools to PATH."
    }
    return $cmd.Source
}

function Invoke-Adb {
    param(
        [Parameter(Mandatory = $true)][string]$Exe,
        [Parameter(Mandatory = $true)][string[]]$ArgsList,
        [string]$DeviceSerial
    )
    $fullArgs = @()
    if (-not [string]::IsNullOrWhiteSpace($DeviceSerial)) {
        $fullArgs += @('-s', $DeviceSerial)
    }
    $fullArgs += $ArgsList

    $prevEap = $ErrorActionPreference
    $outputLines = New-Object System.Collections.Generic.List[string]
    $exitCode = -1
    try {
        $ErrorActionPreference = 'Continue'
        $raw = & $Exe @fullArgs 2>&1
        $exitCode = $LASTEXITCODE
        if ($null -ne $raw) {
            foreach ($item in $raw) {
                $outputLines.Add([string]$item)
            }
        }
    } finally {
        $ErrorActionPreference = $prevEap
    }
    return [pscustomobject]@{
        ExitCode = $exitCode
        Lines    = $outputLines.ToArray()
        Text     = ($outputLines -join "`n").Trim()
    }
}

function Invoke-AdbRoot {
    param(
        [Parameter(Mandatory = $true)][string]$Exe,
        [Parameter(Mandatory = $true)][string]$Command,
        [string]$DeviceSerial
    )
    if ($Command.Contains("'")) {
        throw "Internal error: Invoke-AdbRoot command must not contain single quotes: $Command"
    }
    $wrapped = "su -c '" + $Command + "'"
    return (Invoke-Adb -Exe $Exe -ArgsList @('shell', $wrapped) -DeviceSerial $DeviceSerial)
}

function Parse-FirstSha256 {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $m = [regex]::Match($Text, '\b([0-9a-fA-F]{64})\b')
    if ($m.Success) {
        return $m.Groups[1].Value.ToLowerInvariant()
    }
    return ''
}

function Parse-FirstInt64 {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return [int64]-1 }
    $m = [regex]::Match($Text.Trim(), '^(\d+)$', [System.Text.RegularExpressions.RegexOptions]::Multiline)
    if ($m.Success) {
        return [int64]$m.Groups[1].Value
    }
    $m2 = [regex]::Match($Text.Trim(), '(\d+)')
    if ($m2.Success) {
        return [int64]$m2.Groups[1].Value
    }
    return [int64]-1
}

# ---------------------------------------------------------------------------
# Safety Validation Helpers
# ---------------------------------------------------------------------------
function Get-ForbiddenPartitionSet {
    param([string]$CsvList)
    $set = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $baseline = @(
        'abl', 'abl_a', 'abl_b',
        'xbl', 'xbl_a', 'xbl_b',
        'xbl_config', 'xbl_config_a', 'xbl_config_b',
        'tz', 'tz_a', 'tz_b',
        'modem', 'modem_a', 'modem_b',
        'modemst1', 'modemst2', 'fsg', 'fsc', 'ftm',
        'laf', 'laf_a', 'laf_b',
        'persist', 'drm',
        'OP', 'OP_a', 'OP_b',
        'gpt'
    )
    foreach ($b in $baseline) { [void]$set.Add($b) }
    if (-not [string]::IsNullOrWhiteSpace($CsvList)) {
        foreach ($tok in ($CsvList -split ',')) {
            $t = $tok.Trim()
            if (-not [string]::IsNullOrWhiteSpace($t)) {
                [void]$set.Add($t)
            }
        }
    }
    return $set
}

function Assert-SafeWritePartition {
    param(
        [Parameter(Mandatory = $true)][string]$Partition,
        [Parameter(Mandatory = $true)][string]$ActiveSlot,
        [Parameter(Mandatory = $true)][string]$TargetSlot,
        [Parameter(Mandatory = $true)][System.Collections.Generic.HashSet[string]]$ForbiddenSet
    )
    if ([string]::IsNullOrWhiteSpace($Partition)) {
        throw "SAFETY VIOLATION: Empty partition name."
    }
    if ($Partition -notmatch '^[A-Za-z0-9_]+$') {
        throw "SAFETY VIOLATION: Invalid characters in partition name '$Partition'."
    }
    if ($Partition.EndsWith("_$ActiveSlot", [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "SAFETY VIOLATION: Refusing to write to ACTIVE slot partition '$Partition'."
    }
    if ($ForbiddenSet.Contains($Partition)) {
        throw "SAFETY VIOLATION: Partition '$Partition' is in FORBIDDEN_FLASH_PARTITIONS."
    }
    $baseName = $Partition -replace '_[abAB]$', ''
    if ($ForbiddenSet.Contains($baseName)) {
        throw "SAFETY VIOLATION: Base partition '$baseName' (from '$Partition') is in FORBIDDEN_FLASH_PARTITIONS."
    }

    $allowed = @(
        "vendor_$TargetSlot",
        "vbmeta_$TargetSlot",
        "boot_$TargetSlot",
        "system_$TargetSlot"
    )
    $isAllowed = $false
    foreach ($a in $allowed) {
        if ($Partition.Equals($a, [System.StringComparison]::Ordinal)) {
            $isAllowed = $true
            break
        }
    }
    if (-not $isAllowed) {
        throw "SAFETY VIOLATION: Partition '$Partition' is not in strict inactive-slot allowlist ($($allowed -join ', '))."
    }
}

function Test-Elf64Aarch64 {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "bootctl binary not found at: $Path"
    }
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -lt 64) {
        throw "bootctl binary too small ($($bytes.Length) bytes): $Path"
    }
    if ($bytes[0] -ne 0x7F -or $bytes[1] -ne 0x45 -or $bytes[2] -ne 0x4C -or $bytes[3] -ne 0x46) {
        throw "bootctl binary is not a valid ELF file: $Path"
    }
    $eiClass = $bytes[4]
    $eiData = $bytes[5]
    $eMachine = [BitConverter]::ToUInt16($bytes, 18)
    if ($eiClass -ne 2 -or $eiData -ne 1 -or $eMachine -ne 183) {
        throw "bootctl binary is not ELF64 LE AArch64 (class=$eiClass, data=$eiData, e_machine=$eMachine): $Path"
    }
    return $bytes.Length
}

function Test-VbmetaDisabled {
    param([Parameter(Mandatory = $true)][string]$Path)
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -lt 256) {
        throw "vbmeta image too small ($($bytes.Length) bytes): $Path"
    }
    if ($bytes.Length -gt 65536) {
        throw "vbmeta image exceeds 65536-byte partition limit ($($bytes.Length) bytes): $Path"
    }
    $magic = [System.Text.Encoding]::ASCII.GetString($bytes, 0, 4)
    if ($magic -ne 'AVB0') {
        throw "vbmeta image does not start with AVB0 magic (got '$magic'): $Path"
    }
    # AOSP AvbVBMetaImageHeader: flags is big-endian uint32 at offset 120
    $flags = (([uint32]$bytes[120] -shl 24) -bor
              ([uint32]$bytes[121] -shl 16) -bor
              ([uint32]$bytes[122] -shl 8)  -bor
              ([uint32]$bytes[123]))
    if ($flags -ne 3) {
        throw "vbmeta image flags must be 3 (--disable-verity --disable-verification), got $flags"
    }
    return [pscustomobject]@{
        Magic = $magic
        Flags = $flags
        Size  = $bytes.Length
    }
}

function Resolve-BackupDirectory {
    param(
        [string]$RepoRoot,
        [string]$ConfigBackupDir,
        [string]$OverrideBackupDir,
        [string]$ActiveSlot
    )
    $candidate = $null
    if (-not [string]::IsNullOrWhiteSpace($OverrideBackupDir)) {
        $candidate = Resolve-RepoPath -RepoRoot $RepoRoot -RelativeOrAbsPath $OverrideBackupDir
    } else {
        $backupRoot = Resolve-RepoPath -RepoRoot $RepoRoot -RelativeOrAbsPath $ConfigBackupDir
        if (-not (Test-Path -LiteralPath $backupRoot)) {
            throw "Backup root directory does not exist: $backupRoot"
        }
        $dirs = Get-ChildItem -LiteralPath $backupRoot -Directory | Sort-Object Name -Descending
        foreach ($d in $dirs) {
            $sumFile = Join-Path $d.FullName 'SHA256SUMS.txt'
            if (Test-Path -LiteralPath $sumFile) {
                $candidate = $d.FullName
                break
            }
        }
    }

    if ([string]::IsNullOrWhiteSpace($candidate) -or -not (Test-Path -LiteralPath $candidate)) {
        throw "No valid backup directory containing SHA256SUMS.txt found. Run backup_critical.ps1 first."
    }

    $sumsPath = Join-Path $candidate 'SHA256SUMS.txt'
    if (-not (Test-Path -LiteralPath $sumsPath)) {
        throw "SHA256SUMS.txt missing in backup directory: $candidate"
    }
    $sumLines = [System.IO.File]::ReadAllLines($sumsPath)
    $entries = @{}
    foreach ($line in $sumLines) {
        $m = [regex]::Match($line.Trim(), '^([0-9a-fA-F]{64})\s+\*?(.+)$')
        if ($m.Success) {
            $entries[$m.Groups[2].Value.Trim()] = $m.Groups[1].Value.ToLowerInvariant()
        }
    }
    if ($entries.Count -eq 0) {
        throw "SHA256SUMS.txt contains no valid checksum lines: $sumsPath"
    }

    $requiredFiles = @(
        "boot_$ActiveSlot.img",
        "vendor_$ActiveSlot.img",
        "vbmeta_$ActiveSlot.img",
        "abl_$ActiveSlot.img",
        'modemst1.img',
        'modemst2.img',
        'fsg.img',
        'ftm.img'
    )
    $missing = @()
    foreach ($rf in $requiredFiles) {
        if (-not $entries.ContainsKey($rf)) {
            $missing += $rf
        }
    }
    if ($missing.Count -gt 0) {
        throw "Backup SHA256SUMS.txt ($sumsPath) is missing required critical entries: $($missing -join ', ')"
    }
    return [pscustomobject]@{
        Directory  = $candidate
        SumsPath   = $sumsPath
        EntryCount = $entries.Count
        Entries    = $entries
    }
}

function Get-HostFileSha256 {
    param([Parameter(Mandatory = $true)][string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-DevicePartitionSize {
    param(
        [string]$AdbExe,
        [string]$DeviceSerial,
        [string]$Partition
    )
    $r = Invoke-AdbRoot -Exe $AdbExe -Command "blockdev --getsize64 /dev/block/bootdevice/by-name/$Partition" -DeviceSerial $DeviceSerial
    if ($r.ExitCode -ne 0) {
        throw "Failed to read block device size for $Partition (exit $($r.ExitCode)): $($r.Text)"
    }
    $sz = Parse-FirstInt64 $r.Text
    if ($sz -le 0) {
        throw "Invalid block device size '$($r.Text)' for $Partition"
    }
    return $sz
}

function Get-DeviceDataFreeBytes {
    param(
        [string]$AdbExe,
        [string]$DeviceSerial
    )
    $r = Invoke-AdbRoot -Exe $AdbExe -Command 'df -k /data | tail -n 1' -DeviceSerial $DeviceSerial
    if ($r.ExitCode -ne 0) {
        return [int64]-1
    }
    $parts = ($r.Text -replace '\s+', ' ').Trim().Split(' ')
    if ($parts.Length -ge 4) {
        $kb = [int64]0
        if ([int64]::TryParse($parts[3], [ref]$kb)) {
            return ($kb * 1024)
        }
    }
    return [int64]-1
}

function Invoke-Bootctl {
    param(
        [string]$AdbExe,
        [string]$DeviceSerial,
        [string]$RemoteBin,
        [string]$ArgsStr
    )
    $cmd = "LD_LIBRARY_PATH=/vendor/lib64:/system/lib64 $RemoteBin $ArgsStr"
    return (Invoke-AdbRoot -Exe $AdbExe -Command $cmd -DeviceSerial $DeviceSerial)
}

function Get-RemotePartitionReadbackSha256 {
    param(
        [string]$AdbExe,
        [string]$DeviceSerial,
        [string]$Partition,
        [int64]$ByteCount
    )
    $devPath = "/dev/block/bootdevice/by-name/$Partition"
    if (($ByteCount % 4096) -eq 0) {
        $blocks = [int64]($ByteCount / 4096)
        $cmd = "dd if=$devPath bs=4096 count=$blocks 2>/dev/null | sha256sum"
    } else {
        $cmd = "head -c $ByteCount $devPath | sha256sum"
    }
    $r = Invoke-AdbRoot -Exe $AdbExe -Command $cmd -DeviceSerial $DeviceSerial
    if ($r.ExitCode -ne 0) {
        throw "Readback SHA256 failed for $Partition (exit $($r.ExitCode)): $($r.Text)"
    }
    $hash = Parse-FirstSha256 $r.Text
    if ([string]::IsNullOrWhiteSpace($hash)) {
        throw "Could not parse SHA256 from readback of ${Partition}: $($r.Text)"
    }
    return $hash
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
$timestamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$reportLines = New-Object System.Collections.Generic.List[string]
$remoteBootctl = '/data/local/tmp/bootctl_ux10'
$remoteStageDir = '/data/local/tmp/ux10_stage'
$bootctlPushed = $false
$stageCreated = $false
$adbExe = $null

function Add-ReportLine {
    param([string]$Line)
    $reportLines.Add($Line)
}

try {
    Write-Banner "LG G7 ThinQ (judyln) Inactive-Slot DD Flasher (ADB + Magisk Root)"
    if ($DryRun) {
        Write-WarnMsg "DRY-RUN MODE ENABLED: zero bytes will be written to any block partition, and slot will NOT be switched."
    }

    $repoRoot = Resolve-RepoRoot
    if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
        $ConfigPath = Join-Path $repoRoot 'config.env'
    } else {
        $ConfigPath = Resolve-RepoPath -RepoRoot $repoRoot -RelativeOrAbsPath $ConfigPath
    }
    $cfg = Import-ConfigEnv -Path $ConfigPath
    Write-Ok "Loaded config.env: $ConfigPath"

    $maxSystemBytes = [int64]$cfg['TARGET_SYSTEM_MAX_BYTES']
    $budgetSystemBytes = [int64]$cfg['TARGET_SYSTEM_BUDGET_BYTES']
    $maxVendorBytes = [int64]$cfg['TARGET_VENDOR_MAX_BYTES']
    $maxBootBytes = [int64]$cfg['TARGET_BOOT_MAX_BYTES']
    $targetDeviceExpected = $cfg['TARGET_DEVICE']
    $forbiddenSet = Get-ForbiddenPartitionSet -CsvList $cfg['FORBIDDEN_FLASH_PARTITIONS']

    if ([string]::IsNullOrWhiteSpace($SystemImg)) {
        $SystemImg = Resolve-RepoPath -RepoRoot $repoRoot -RelativeOrAbsPath $cfg['OUT_SYSTEM_IMG']
    } else {
        $SystemImg = Resolve-RepoPath -RepoRoot $repoRoot -RelativeOrAbsPath $SystemImg
    }
    if ([string]::IsNullOrWhiteSpace($BootImg)) {
        $BootImg = Resolve-RepoPath -RepoRoot $repoRoot -RelativeOrAbsPath $cfg['OUT_BOOT_IMG']
    } else {
        $BootImg = Resolve-RepoPath -RepoRoot $repoRoot -RelativeOrAbsPath $BootImg
    }
    if ([string]::IsNullOrWhiteSpace($VbmetaImg)) {
        $VbmetaImg = Resolve-RepoPath -RepoRoot $repoRoot -RelativeOrAbsPath $cfg['OUT_VBMETA_IMG']
    } else {
        $VbmetaImg = Resolve-RepoPath -RepoRoot $repoRoot -RelativeOrAbsPath $VbmetaImg
    }
    if ([string]::IsNullOrWhiteSpace($BootctlPath)) {
        $BootctlPath = Resolve-RepoPath -RepoRoot $repoRoot -RelativeOrAbsPath ($cfg['TOOLS_DIR'] + '/bin/bootctl_arm64')
    } else {
        $BootctlPath = Resolve-RepoPath -RepoRoot $repoRoot -RelativeOrAbsPath $BootctlPath
    }

    $logsRoot = Resolve-RepoPath -RepoRoot $repoRoot -RelativeOrAbsPath $cfg['LOGS_DIR']
    $reportPath = Join-Path $logsRoot ("dd_flash_" + $timestamp + ".md")

    Add-ReportLine "# LG G7 ThinQ Inactive-Slot DD Flash Report ($timestamp)"
    Add-ReportLine ""
    Add-ReportLine "- Mode: $(if ($DryRun) { 'DRY-RUN' } else { 'LIVE' })"
    Add-ReportLine "- Config: ``$ConfigPath``"

    # 1. Verify host bootctl ELF binary
    $bootctlLen = Test-Elf64Aarch64 -Path $BootctlPath
    $bootctlSha = Get-HostFileSha256 -Path $BootctlPath
    Write-Ok "bootctl binary verified (ELF64 LE AArch64, $bootctlLen B, sha256=$bootctlSha)"

    # 2. Verify host images (before touching device)
    Write-Banner "Step A: Verify Host Images"
    $hostCheckList = @(
        @{ Name = 'boot';   Path = $BootImg },
        @{ Name = 'vbmeta'; Path = $VbmetaImg }
    )
    if (-not $SkipSystem) {
        $hostCheckList = @(@{ Name = 'system'; Path = $SystemImg }) + $hostCheckList
    }
    foreach ($pair in $hostCheckList) {
        if (-not (Test-Path -LiteralPath $pair.Path)) {
            throw "Required image missing ($($pair.Name)): $($pair.Path)"
        }
    }

    $sysInfo = $null
    $systemHostSha = ''
    $bootInfo = Get-Item -LiteralPath $BootImg
    $vbmetaCheck = Test-VbmetaDisabled -Path $VbmetaImg

    if (-not $SkipSystem) {
        $sysInfo = Get-Item -LiteralPath $SystemImg
        if ($sysInfo.Length -ge $maxSystemBytes) {
            throw "system_port.img ($(Format-ByteSize $sysInfo.Length)) >= TARGET_SYSTEM_MAX_BYTES ($(Format-ByteSize $maxSystemBytes))"
        }
        if ($sysInfo.Length -ge $budgetSystemBytes) {
            Write-WarnMsg "system_port.img ($(Format-ByteSize $sysInfo.Length)) >= TARGET_SYSTEM_BUDGET_BYTES ($(Format-ByteSize $budgetSystemBytes)), but still < hard max."
        } else {
            Write-Ok "system_port.img size OK: $(Format-ByteSize $sysInfo.Length) (budget $(Format-ByteSize $budgetSystemBytes))"
        }
    } else {
        Write-WarnMsg "Skipping host system image validation (-SkipSystem); will verify existing ext4 signature on target slot."
    }
    if ($bootInfo.Length -gt $maxBootBytes) {
        throw "boot image ($(Format-ByteSize $bootInfo.Length)) > TARGET_BOOT_MAX_BYTES ($(Format-ByteSize $maxBootBytes))"
    }
    Write-Ok "boot image size OK: $(Format-ByteSize $bootInfo.Length) ($BootImg)"
    Write-Ok "vbmeta_disabled.img verified: magic=$($vbmetaCheck.Magic), flags=$($vbmetaCheck.Flags), size=$($vbmetaCheck.Size) B"

    Write-Info "Computing host SHA256 checksums..."
    $vbmetaHostSha = Get-HostFileSha256 -Path $VbmetaImg
    $bootHostSha = Get-HostFileSha256 -Path $BootImg
    if (-not $SkipSystem) {
        $systemHostSha = Get-HostFileSha256 -Path $SystemImg
        Write-Ok "system sha256: $systemHostSha"
    }
    Write-Ok "vbmeta sha256: $vbmetaHostSha"
    Write-Ok "boot   sha256: $bootHostSha"

    if (-not $SkipSystem) {
        Add-ReportLine "- system_port.img: ``$($sysInfo.Length)`` bytes, sha256 ``$systemHostSha``"
    } else {
        Add-ReportLine "- system_port.img: **SKIPPED** (-SkipSystem)"
    }
    Add-ReportLine "- boot image (``$BootImg``): ``$($bootInfo.Length)`` bytes, sha256 ``$bootHostSha``"
    Add-ReportLine "- vbmeta_disabled.img: ``$($vbmetaCheck.Size)`` bytes (AVB0 flags=3), sha256 ``$vbmetaHostSha``"

    # 3. Connect & verify device identity, root, and active slot
    Write-Banner "Step B: Verify Live Device, Root, Active Slot & Backup"
    $adbExe = Resolve-AdbExecutable -OverridePath $AdbPath
    $devCheck = Invoke-Adb -Exe $adbExe -ArgsList @('get-state') -DeviceSerial $Serial
    if ($devCheck.ExitCode -ne 0 -or $devCheck.Text -ne 'device') {
        throw "ADB device not online in 'device' state (exit=$($devCheck.ExitCode), output='$($devCheck.Text)')."
    }
    $idRes = Invoke-AdbRoot -Exe $adbExe -Command 'id' -DeviceSerial $Serial
    if ($idRes.ExitCode -ne 0 -or $idRes.Text -notmatch 'uid=0') {
        throw "Magisk root (uid=0) unavailable: $($idRes.Text)"
    }
    Write-Ok "ADB device online with root: $($idRes.Text)"

    $propRes = Invoke-AdbRoot -Exe $adbExe -Command 'echo "DEV=$(getprop ro.product.device)"; echo "MOD=$(getprop ro.product.model)"; echo "SLOT=$(getprop ro.boot.slot_suffix)"; echo "SW=$(getprop ro.vendor.lge.swversion)"; echo "VREL=$(getprop ro.vendor.build.version.release)"; echo "VNDK=$(getprop ro.vndk.version)"; echo "OP=$(getprop ro.vendor.lge.build.target_operator)"' -DeviceSerial $Serial
    if ($propRes.ExitCode -ne 0) {
        throw "Failed to read device properties: $($propRes.Text)"
    }
    $props = @{}
    foreach ($ln in $propRes.Lines) {
        $idx = $ln.IndexOf('=')
        if ($idx -gt 0) {
            $props[$ln.Substring(0, $idx).Trim()] = $ln.Substring($idx + 1).Trim()
        }
    }

    $devCodename = $props['DEV']
    $devModel = $props['MOD']
    $slotSuffix = $props['SLOT']
    $devSw = $props['SW']
    $devVrel = $props['VREL']
    $devVndk = $props['VNDK']
    $devOp = $props['OP']

    Write-Info "Device=$devCodename, Model=$devModel, Slot=$slotSuffix, VendorAndroid=$devVrel, SW=$devSw, VNDK=$devVndk, Operator=$devOp"

    if ($devModel -match 'G710TM') {
        throw "HARD BLOCK: T-Mobile G710TM detected ($devModel). Refusing to flash."
    }
    if ($devCodename -ne $targetDeviceExpected) {
        throw "Device mismatch: expected '$targetDeviceExpected', got '$devCodename'."
    }
    if ($slotSuffix -ne '_a' -and $slotSuffix -ne '_b') {
        throw "Invalid or missing ro.boot.slot_suffix: '$slotSuffix'"
    }

    $activeSlot = $slotSuffix.Substring(1, 1)
    if ($activeSlot -eq 'a') {
        $activeSlotNum = 0
        $targetSlot = 'b'
        $targetSlotNum = 1
    } else {
        $activeSlotNum = 1
        $targetSlot = 'a'
        $targetSlotNum = 0
    }
    $confirmRequired = "DD-FLASH-INACTIVE-SLOT-$($targetSlot.ToUpperInvariant())"

    Write-Ok "Active slot LOCKED as PROTECTED: _$activeSlot (index $activeSlotNum)"
    Write-Ok "Target inactive slot for writes: _$targetSlot (index $targetSlotNum)"

    # Verify backup SHA256SUMS.txt
    $backupInfo = Resolve-BackupDirectory -RepoRoot $repoRoot -ConfigBackupDir $cfg['BACKUP_DIR'] -OverrideBackupDir $BackupDir -ActiveSlot $activeSlot
    Write-Ok "Backup verified: $($backupInfo.Directory) ($($backupInfo.EntryCount) SHA256 entries)"

    Add-ReportLine "- Device: ``$devCodename`` / ``$devModel`` (Vendor A$devVrel, SW ``$devSw``, VNDK ``$devVndk``, OP ``$devOp``)"
    Add-ReportLine "- Active Slot (protected): ``_$activeSlot`` (index ``$activeSlotNum``)"
    Add-ReportLine "- Target Inactive Slot: ``_$targetSlot`` (index ``$targetSlotNum``)"
    Add-ReportLine "- Backup Verified: ``$($backupInfo.Directory)`` ($($backupInfo.EntryCount) entries)"

    # Check partition allowlist explicitly right now
    $writePlan = @("vendor_$targetSlot", "vbmeta_$targetSlot", "boot_$targetSlot", "system_$targetSlot")
    foreach ($wp in $writePlan) {
        Assert-SafeWritePartition -Partition $wp -ActiveSlot $activeSlot -TargetSlot $targetSlot -ForbiddenSet $forbiddenSet
    }
    Write-Ok "Safety allowlist passed for target partitions: $($writePlan -join ', ')"

    # Check device partition sizes
    $devVendorActiveSize = Get-DevicePartitionSize -AdbExe $adbExe -DeviceSerial $Serial -Partition "vendor_$activeSlot"
    $devVendorTargetSize = Get-DevicePartitionSize -AdbExe $adbExe -DeviceSerial $Serial -Partition "vendor_$targetSlot"
    $devVbmetaTargetSize = Get-DevicePartitionSize -AdbExe $adbExe -DeviceSerial $Serial -Partition "vbmeta_$targetSlot"
    $devBootTargetSize = Get-DevicePartitionSize -AdbExe $adbExe -DeviceSerial $Serial -Partition "boot_$targetSlot"
    $devSystemTargetSize = Get-DevicePartitionSize -AdbExe $adbExe -DeviceSerial $Serial -Partition "system_$targetSlot"

    Write-Info "Partition sizes: vendor_$activeSlot=$devVendorActiveSize, vendor_$targetSlot=$devVendorTargetSize, vbmeta_$targetSlot=$devVbmetaTargetSize, boot_$targetSlot=$devBootTargetSize, system_$targetSlot=$devSystemTargetSize"
    if ($devVendorTargetSize -ne $devVendorActiveSize) {
        throw "vendor_$targetSlot size ($devVendorTargetSize) != vendor_$activeSlot size ($devVendorActiveSize)"
    }
    if ($devVendorActiveSize -gt $maxVendorBytes) {
        Write-WarnMsg "vendor_$activeSlot ($devVendorActiveSize B) exceeds config TARGET_VENDOR_MAX_BYTES ($maxVendorBytes B)."
    }
    if ($vbmetaCheck.Size -gt $devVbmetaTargetSize) {
        throw "vbmeta image ($($vbmetaCheck.Size)) > vbmeta_$targetSlot ($devVbmetaTargetSize)"
    }
    if ($bootInfo.Length -gt $devBootTargetSize) {
        throw "boot image ($($bootInfo.Length)) > boot_$targetSlot ($devBootTargetSize)"
    }
    if (-not $SkipSystem -and $sysInfo.Length -gt $devSystemTargetSize) {
        throw "system image ($($sysInfo.Length)) > system_$targetSlot ($devSystemTargetSize)"
    }

    # Check /data free space
    $dataFree = Get-DeviceDataFreeBytes -AdbExe $adbExe -DeviceSerial $Serial
    $sumImgBytes = [int64]$vbmetaCheck.Size + [int64]$bootInfo.Length
    if (-not $SkipSystem) {
        $sumImgBytes += [int64]$sysInfo.Length
    }
    $minFreeRequired = $sumImgBytes + [int64]536870912
    if ($dataFree -lt 0) {
        Write-WarnMsg "Could not parse free space on /data; verify manually before live flash."
    } elseif ($dataFree -lt $minFreeRequired) {
        throw "Insufficient /data free space: $(Format-ByteSize $dataFree) < required $(Format-ByteSize $minFreeRequired)"
    } else {
        Write-Ok "/data free space OK: $(Format-ByteSize $dataFree) (need >= $(Format-ByteSize $minFreeRequired))"
    }

    # 4. Inspect vendor_a vs vendor_b and OP_a vs OP_b
    Write-Banner "Step C: Inspect Vendor Sync & OP Partition Status (Read-Only)"
    $blkidRes = Invoke-AdbRoot -Exe $adbExe -Command "blkid /dev/block/bootdevice/by-name/vendor_$activeSlot /dev/block/bootdevice/by-name/vendor_$targetSlot /dev/block/bootdevice/by-name/OP_$activeSlot /dev/block/bootdevice/by-name/OP_$targetSlot /dev/block/bootdevice/by-name/system_$targetSlot 2>&1 || true" -DeviceSerial $Serial
    foreach ($bl in $blkidRes.Lines) {
        Write-Info "blkid: $bl"
    }

    if ($SkipSystem) {
        $sysTargetInfo = ''
        foreach ($bl in $blkidRes.Lines) {
            if ($bl -match "by-name/system_$targetSlot\b") {
                $sysTargetInfo = $bl
            }
        }
        if ([string]::IsNullOrWhiteSpace($sysTargetInfo) -or $sysTargetInfo -notmatch 'TYPE="ext4"') {
            throw "SAFETY BLOCK (-SkipSystem): system_$targetSlot does not contain a valid ext4 signature ($sysTargetInfo)!"
        }
        Write-Ok "system_$targetSlot existing ext4 verified: $sysTargetInfo"
        Add-ReportLine "- system_$targetSlot existing ext4 (SkipSystem): ``$sysTargetInfo``"
    }

    $opTargetInfo = ''
    foreach ($bl in $blkidRes.Lines) {
        if ($bl -match "by-name/OP_$targetSlot\b") {
            $opTargetInfo = $bl
        }
    }
    if ([string]::IsNullOrWhiteSpace($opTargetInfo)) {
        Write-WarnMsg "OP_$targetSlot has no valid filesystem signature (blkid empty). OP is in FORBIDDEN_FLASH_PARTITIONS and will NOT be touched. If UX10 CUPSS lookup fails during boot, rely on /system/product or prop fallback."
        Add-ReportLine "- OP_$targetSlot status: **EMPTY/INVALID** (untouched per FORBIDDEN_FLASH_PARTITIONS)"
    } else {
        Write-Ok "OP_$targetSlot blkid: $opTargetInfo (untouched per FORBIDDEN_FLASH_PARTITIONS)"
        Add-ReportLine "- OP_$targetSlot status: ``$opTargetInfo`` (untouched)"
    }

    Write-Info "Computing on-device SHA256 for vendor_$activeSlot and vendor_$targetSlot..."
    $vActRes = Invoke-AdbRoot -Exe $adbExe -Command "sha256sum /dev/block/bootdevice/by-name/vendor_$activeSlot" -DeviceSerial $Serial
    $vTgtRes = Invoke-AdbRoot -Exe $adbExe -Command "sha256sum /dev/block/bootdevice/by-name/vendor_$targetSlot" -DeviceSerial $Serial
    $vendorActiveSha = Parse-FirstSha256 $vActRes.Text
    $vendorTargetSha = Parse-FirstSha256 $vTgtRes.Text
    if ([string]::IsNullOrWhiteSpace($vendorActiveSha) -or [string]::IsNullOrWhiteSpace($vendorTargetSha)) {
        throw "Failed to compute vendor SHA256 (active='$($vActRes.Text)', target='$($vTgtRes.Text)')"
    }
    Write-Info "vendor_$activeSlot sha256: $vendorActiveSha"
    Write-Info "vendor_$targetSlot sha256: $vendorTargetSha"

    $needVendorSync = ($vendorActiveSha -ne $vendorTargetSha)
    if ($needVendorSync) {
        Write-WarnMsg "vendor_$targetSlot DIFFERS from vendor_$activeSlot -> vendor sync REQUIRED before booting _$targetSlot!"
        Add-ReportLine "- Vendor sync needed: **YES** (``vendor_$activeSlot`` != ``vendor_$targetSlot``)"
    } else {
        Write-Ok "vendor_$targetSlot already matches vendor_$activeSlot byte-for-byte."
        Add-ReportLine "- Vendor sync needed: **NO** (identical SHA256)"
    }

    # 5. Read-only bootctl HIDL probe (runs in BOTH DryRun and Live modes)
    Write-Banner "Step D: Read-Only Boot Control HAL Probe (bootctl)"
    $pushBc = Invoke-Adb -Exe $adbExe -ArgsList @('push', $BootctlPath, $remoteBootctl) -DeviceSerial $Serial
    if ($pushBc.ExitCode -ne 0) {
        throw "Failed to push bootctl binary to ${remoteBootctl}: $($pushBc.Text)"
    }
    $bootctlPushed = $true
    $chmodBc = Invoke-AdbRoot -Exe $adbExe -Command "chmod 755 $remoteBootctl" -DeviceSerial $Serial
    if ($chmodBc.ExitCode -ne 0) {
        throw "Failed to chmod bootctl: $($chmodBc.Text)"
    }

    $halInfo = Invoke-Bootctl -AdbExe $adbExe -DeviceSerial $Serial -RemoteBin $remoteBootctl -ArgsStr 'hal-info'
    $numSlots = Invoke-Bootctl -AdbExe $adbExe -DeviceSerial $Serial -RemoteBin $remoteBootctl -ArgsStr 'get-number-slots'
    $curSlot = Invoke-Bootctl -AdbExe $adbExe -DeviceSerial $Serial -RemoteBin $remoteBootctl -ArgsStr 'get-current-slot'
    $suf0 = Invoke-Bootctl -AdbExe $adbExe -DeviceSerial $Serial -RemoteBin $remoteBootctl -ArgsStr 'get-suffix 0'
    $suf1 = Invoke-Bootctl -AdbExe $adbExe -DeviceSerial $Serial -RemoteBin $remoteBootctl -ArgsStr 'get-suffix 1'
    $boot0 = Invoke-Bootctl -AdbExe $adbExe -DeviceSerial $Serial -RemoteBin $remoteBootctl -ArgsStr 'is-slot-bootable 0'
    $boot1 = Invoke-Bootctl -AdbExe $adbExe -DeviceSerial $Serial -RemoteBin $remoteBootctl -ArgsStr 'is-slot-bootable 1'
    $succ0 = Invoke-Bootctl -AdbExe $adbExe -DeviceSerial $Serial -RemoteBin $remoteBootctl -ArgsStr 'is-slot-marked-successful 0'
    $succ1 = Invoke-Bootctl -AdbExe $adbExe -DeviceSerial $Serial -RemoteBin $remoteBootctl -ArgsStr 'is-slot-marked-successful 1'

    Write-Info "hal-info (exit $($halInfo.ExitCode)): $($halInfo.Text)"
    Write-Info "get-number-slots (exit $($numSlots.ExitCode)): $($numSlots.Text)"
    Write-Info "get-current-slot (exit $($curSlot.ExitCode)): $($curSlot.Text)"
    Write-Info "get-suffix 0/1: '$($suf0.Text)' / '$($suf1.Text)'"
    Write-Info "is-slot-bootable 0/1 exit codes: $($boot0.ExitCode) / $($boot1.ExitCode)"
    Write-Info "is-slot-marked-successful 0/1 exit codes: $($succ0.ExitCode) / $($succ1.ExitCode)"

    if ($halInfo.ExitCode -ne 0) {
        throw "bootctl hal-info failed (exit $($halInfo.ExitCode)): $($halInfo.Text)"
    }
    if ((Parse-FirstInt64 $numSlots.Text) -ne 2) {
        throw "Unexpected slot count from bootctl: '$($numSlots.Text)' (expected 2)"
    }
    if ((Parse-FirstInt64 $curSlot.Text) -ne $activeSlotNum) {
        throw "Slot mismatch: ro.boot.slot_suffix=_$activeSlot ($activeSlotNum), bootctl get-current-slot='$($curSlot.Text)'"
    }

    $activeSuccExit = if ($activeSlotNum -eq 0) { $succ0.ExitCode } else { $succ1.ExitCode }
    if ($activeSuccExit -ne 0) {
        throw "SAFETY VIOLATION: Active slot $activeSlotNum (_$activeSlot) is NOT marked successful (exit $activeSuccExit)! Refusing to switch slots because automatic fallback is not guaranteed."
    }
    Write-Ok "bootctl HIDL probe PASSED! Slot $activeSlotNum (_$activeSlot) is active and MARKED SUCCESSFUL (safe fallback verified)."

    Add-ReportLine "- bootctl HAL: ``$($halInfo.Text)``"
    Add-ReportLine "- bootctl slots: ``$($numSlots.Text)``, current: ``$($curSlot.Text)`` (``$($suf0.Text)``/``$($suf1.Text)``)"
    Add-ReportLine "- is-slot-bootable (0/1 exit): ``$($boot0.ExitCode)`` / ``$($boot1.ExitCode)``"
    Add-ReportLine "- is-slot-marked-successful (0/1 exit): ``$($succ0.ExitCode)`` / ``$($succ1.ExitCode)``"

    # 6. Stop cleanly if DryRun
    if ($DryRun) {
        Write-Banner "DRY-RUN SUMMARY"
        Write-Ok "All preflight checks, image SHA256/size/AVB0 checks, backup gate, and bootctl HIDL probe PASSED."
        Write-Info "Planned live actions (NOT executed):"
        if ($needVendorSync -and -not $SkipVendorSync) {
            Write-Info "  1. Sync vendor_$activeSlot -> vendor_$targetSlot (bs=4194304 conv=fsync) + full SHA256 verify"
        } elseif ($SkipVendorSync) {
            Write-WarnMsg "  1. Vendor sync SKIPPED by -SkipVendorSync"
        } else {
            Write-Info "  1. Vendor sync NOT needed (already identical)"
        }
        Write-Info "  2. Push & dd $(Split-Path -Leaf $VbmetaImg) -> vbmeta_$targetSlot + readback SHA256 verify"
        Write-Info "  3. Push & dd $(Split-Path -Leaf $BootImg) -> boot_$targetSlot + readback SHA256 verify"
        if (-not $SkipSystem) {
            Write-Info "  4. Push & dd $(Split-Path -Leaf $SystemImg) -> system_$targetSlot + readback SHA256 verify"
        } else {
            Write-WarnMsg "  4. system_$targetSlot write SKIPPED by -SkipSystem (existing ext4 verified)"
        }
        if (-not $SkipSlotSwitch) {
            Write-Info "  5. bootctl set-active-boot-slot $targetSlotNum (HAL only; zero raw GPT edits) + verify fallback"
        } else {
            Write-WarnMsg "  5. Slot switch SKIPPED by -SkipSlotSwitch"
        }
        if (-not $SkipReboot) {
            Write-Info "  6. adb reboot -> follow with scripts\stage5_triage\flash_and_capture.ps1 -CaptureOnly -LogTimeoutSeconds 240"
        } else {
            Write-WarnMsg "  6. Reboot SKIPPED by -SkipReboot"
        }
        Write-Info "Live confirmation token required: $confirmRequired"
        Add-ReportLine ""
        Add-ReportLine "## Result"
        Add-ReportLine "DRY-RUN PASSED. No partitions modified and boot slot unchanged."
        Write-Utf8NoBomFile -Path $reportPath -Content ($reportLines -join "`r`n")
        Write-Ok "Dry-run report saved to: $reportPath"
        exit 0
    }

    # 7. Interactive confirmation gate
    Write-Banner "FINAL CONFIRMATION BEFORE LIVE INACTIVE-SLOT WRITE"
    Write-WarnMsg "Target device: $devCodename ($devModel), serial: $(if ($Serial) { $Serial } else { '<default>' })"
    Write-WarnMsg "PROTECTED active slot: _$activeSlot (index $activeSlotNum, marked successful)"
    Write-WarnMsg "WRITE target slot:     _$targetSlot (index $targetSlotNum)"
    Write-WarnMsg "Partitions to write:   $(if ($needVendorSync -and -not $SkipVendorSync) { "vendor_$targetSlot, " } else { '' })vbmeta_$targetSlot, boot_$targetSlot$(if (-not $SkipSystem) { ", system_$targetSlot" } else { '' })"
    Write-WarnMsg "Slot switch via HAL:   $(if ($SkipSlotSwitch) { 'NO (-SkipSlotSwitch)' } else { "YES -> slot $targetSlotNum (_$targetSlot)" })"
    Write-WarnMsg "Auto reboot:           $(if ($SkipReboot) { 'NO (-SkipReboot)' } else { 'YES' })"

    $entered = $ConfirmationToken
    if ([string]::IsNullOrWhiteSpace($entered)) {
        $entered = Read-Host "Type EXACT token '$confirmRequired' to proceed (anything else aborts)"
    }
    if ($entered -cne $confirmRequired) {
        throw "Confirmation token mismatch (expected '$confirmRequired'). Aborting with zero writes."
    }
    Write-Ok "Confirmation token accepted."

    # 8. Step 1: Vendor sync
    Write-Banner "Step 1: Vendor Slot Sync"
    if ($needVendorSync -and -not $SkipVendorSync) {
        $vDst = "vendor_$targetSlot"
        Assert-SafeWritePartition -Partition $vDst -ActiveSlot $activeSlot -TargetSlot $targetSlot -ForbiddenSet $forbiddenSet
        Write-Info "Syncing vendor_$activeSlot -> $vDst (bs=4194304 conv=fsync)..."
        $vSyncCmd = "dd if=/dev/block/bootdevice/by-name/vendor_$activeSlot of=/dev/block/bootdevice/by-name/$vDst bs=4194304 conv=fsync && sync"
        $vSyncRes = Invoke-AdbRoot -Exe $adbExe -Command $vSyncCmd -DeviceSerial $Serial
        if ($vSyncRes.ExitCode -ne 0) {
            throw "Vendor sync dd failed (exit $($vSyncRes.ExitCode)): $($vSyncRes.Text)"
        }
        Write-Info "Verifying $vDst SHA256 readback..."
        $vCheckRes = Invoke-AdbRoot -Exe $adbExe -Command "sha256sum /dev/block/bootdevice/by-name/$vDst" -DeviceSerial $Serial
        $vCheckSha = Parse-FirstSha256 $vCheckRes.Text
        if ($vCheckSha -ne $vendorActiveSha) {
            throw "Vendor sync SHA256 mismatch! expected=$vendorActiveSha actual=$vCheckSha"
        }
        Write-Ok "vendor_$targetSlot synced and verified (sha256=$vCheckSha)"
        Add-ReportLine "- Vendor sync executed: **PASS** (``$vCheckSha``)"
    } elseif ($SkipVendorSync) {
        Write-WarnMsg "Skipped vendor sync (-SkipVendorSync)."
        Add-ReportLine "- Vendor sync: SKIPPED by flag"
    } else {
        Write-Ok "Vendor sync not required (already matched)."
        Add-ReportLine "- Vendor sync: NOT NEEDED"
    }

    # 9. Step 2: Push & dd vbmeta, boot, system
    Write-Banner "Step 2: Stage, DD Flash, and Readback-Verify Inactive Slot Images"
    $mkStage = Invoke-AdbRoot -Exe $adbExe -Command "rm -rf $remoteStageDir && mkdir -p $remoteStageDir && chown shell:shell $remoteStageDir && chmod 0775 $remoteStageDir" -DeviceSerial $Serial
    if ($mkStage.ExitCode -ne 0) {
        throw "Failed to create staging dir ${remoteStageDir}: $($mkStage.Text)"
    }
    $stageCreated = $true

    $flashPlan = @(
        @{ Partition = "vbmeta_$targetSlot"; LocalPath = $VbmetaImg; FileName = (Split-Path -Leaf $VbmetaImg); ExpectedSha = $vbmetaHostSha; ByteCount = [int64]$vbmetaCheck.Size },
        @{ Partition = "boot_$targetSlot";   LocalPath = $BootImg;   FileName = (Split-Path -Leaf $BootImg);   ExpectedSha = $bootHostSha;   ByteCount = [int64]$bootInfo.Length }
    )
    if (-not $SkipSystem) {
        $flashPlan += @{ Partition = "system_$targetSlot"; LocalPath = $SystemImg; FileName = (Split-Path -Leaf $SystemImg); ExpectedSha = $systemHostSha; ByteCount = [int64]$sysInfo.Length }
    }

    foreach ($item in $flashPlan) {
        $part = $item.Partition
        Assert-SafeWritePartition -Partition $part -ActiveSlot $activeSlot -TargetSlot $targetSlot -ForbiddenSet $forbiddenSet
        $remoteFile = "$remoteStageDir/$($item.FileName)"

        Write-Info "Pushing $($item.FileName) ($(Format-ByteSize $item.ByteCount)) -> $remoteFile ..."
        $pushRes = Invoke-Adb -Exe $adbExe -ArgsList @('push', $item.LocalPath, $remoteFile) -DeviceSerial $Serial
        if ($pushRes.ExitCode -ne 0) {
            throw "adb push failed for $($item.FileName) (exit $($pushRes.ExitCode)): $($pushRes.Text)"
        }

        Write-Info "Verifying staged SHA256 on device for $($item.FileName)..."
        $stShaRes = Invoke-AdbRoot -Exe $adbExe -Command "sha256sum $remoteFile" -DeviceSerial $Serial
        $stSha = Parse-FirstSha256 $stShaRes.Text
        if ($stSha -ne $item.ExpectedSha) {
            throw "Staged SHA256 mismatch for $($item.FileName)! host=$($item.ExpectedSha) device=$stSha"
        }
        Write-Ok "Staged SHA256 matched: $stSha"

        Write-Info "Writing $remoteFile -> /dev/block/bootdevice/by-name/$part (bs=4194304 conv=fsync)..."
        $ddCmd = "dd if=$remoteFile of=/dev/block/bootdevice/by-name/$part bs=4194304 conv=fsync && sync"
        $ddRes = Invoke-AdbRoot -Exe $adbExe -Command $ddCmd -DeviceSerial $Serial
        if ($ddRes.ExitCode -ne 0) {
            throw "dd failed for $part (exit $($ddRes.ExitCode)): $($ddRes.Text)"
        }

        Write-Info "Verifying block device readback SHA256 for $part ($($item.ByteCount) bytes)..."
        $rbSha = Get-RemotePartitionReadbackSha256 -AdbExe $adbExe -DeviceSerial $Serial -Partition $part -ByteCount $item.ByteCount
        if ($rbSha -ne $item.ExpectedSha) {
            throw "BLOCK READBACK SHA256 MISMATCH for $part! expected=$($item.ExpectedSha) readback=$rbSha"
        }
        Write-Ok "$part flashed and readback-verified (sha256=$rbSha)"
        Add-ReportLine "- Flashed ``$part``: **PASS** (``$($item.ByteCount)`` bytes, readback ``$rbSha``)"

        [void](Invoke-AdbRoot -Exe $adbExe -Command "rm -f $remoteFile" -DeviceSerial $Serial)
    }

    # 10. Step 3: Safe HAL slot switch
    Write-Banner "Step 3: Switch Active Boot Slot via Boot Control HAL"
    if (-not $SkipSlotSwitch) {
        $swRes = Invoke-Bootctl -AdbExe $adbExe -DeviceSerial $Serial -RemoteBin $remoteBootctl -ArgsStr "set-active-boot-slot $targetSlotNum"
        if ($swRes.ExitCode -ne 0) {
            throw "bootctl set-active-boot-slot $targetSlotNum failed (exit $($swRes.ExitCode)): $($swRes.Text)"
        }
        $postBootTgt = Invoke-Bootctl -AdbExe $adbExe -DeviceSerial $Serial -RemoteBin $remoteBootctl -ArgsStr "is-slot-bootable $targetSlotNum"
        $postSuccAct = Invoke-Bootctl -AdbExe $adbExe -DeviceSerial $Serial -RemoteBin $remoteBootctl -ArgsStr "is-slot-marked-successful $activeSlotNum"
        Write-Info "Post-switch is-slot-bootable $targetSlotNum exit: $($postBootTgt.ExitCode)"
        Write-Info "Post-switch is-slot-marked-successful $activeSlotNum exit: $($postSuccAct.ExitCode)"
        if ($postBootTgt.ExitCode -ne 0) {
            throw "Post-switch verification failed: target slot $targetSlotNum is not bootable!"
        }
        if ($postSuccAct.ExitCode -ne 0) {
            Write-WarnMsg "Active fallback slot $activeSlotNum no longer reports successful (exit $($postSuccAct.ExitCode))! Inspect before rebooting."
            Add-ReportLine "- Slot switch: DONE, WARNING fallback slot success exit=$($postSuccAct.ExitCode)"
        } else {
            Write-Ok "Switched next boot slot to $targetSlotNum (_$targetSlot). Fallback slot $activeSlotNum (_$activeSlot) remains marked successful."
            Add-ReportLine "- Slot switch: **PASS** -> ``$targetSlotNum`` (``_$targetSlot``); fallback ``$activeSlotNum`` still successful."
        }
    } else {
        Write-WarnMsg "Slot switch skipped (-SkipSlotSwitch). Current boot slot remains _$activeSlot."
        Add-ReportLine "- Slot switch: SKIPPED by flag"
    }

    Write-Utf8NoBomFile -Path $reportPath -Content ($reportLines -join "`r`n")
    Write-Ok "Execution report saved to: $reportPath"

    # 11. Step 4: Reboot & print follow-up capture command
    $captureHint = ".\scripts\stage5_triage\flash_and_capture.ps1 -CaptureOnly -LogTimeoutSeconds 240"
    if (-not $SkipReboot) {
        if ($SkipSlotSwitch) {
            Write-WarnMsg "Skipping automatic reboot because -SkipSlotSwitch was set."
        } else {
            Write-Banner "Step 4: Rebooting to Slot _$targetSlot"
            $rbRes = Invoke-Adb -Exe $adbExe -ArgsList @('reboot') -DeviceSerial $Serial
            if ($rbRes.ExitCode -ne 0) {
                Write-WarnMsg "adb reboot returned exit $($rbRes.ExitCode): $($rbRes.Text)"
            } else {
                Write-Ok "Reboot command sent! Device is booting slot _$targetSlot."
            }
            Write-Info "Immediately run log capture:"
            Write-Host ("  " + $captureHint) -ForegroundColor Yellow
        }
    } else {
        Write-WarnMsg "Reboot skipped (-SkipReboot). When ready, run 'adb reboot' and then:"
        Write-Host ("  " + $captureHint) -ForegroundColor Yellow
    }
    exit 0
}
finally {
    if ($adbExe) {
        if ($stageCreated) {
            [void](Invoke-AdbRoot -Exe $adbExe -Command "rm -rf $remoteStageDir" -DeviceSerial $Serial)
        }
        if ($bootctlPushed) {
            [void](Invoke-AdbRoot -Exe $adbExe -Command "rm -f $remoteBootctl" -DeviceSerial $Serial)
        }
    }
}
