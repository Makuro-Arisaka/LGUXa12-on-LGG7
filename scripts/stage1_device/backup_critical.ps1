<#
.SYNOPSIS
    Non-destructive critical partition backup via rooted/TWRP ADB for LG G7 ThinQ (LM-G710VM).

.DESCRIPTION
    Dynamically reads config.env, dumps critical device partitions using read-only
    `dd if=/dev/block/bootdevice/by-name/<part>` (never issuing any write/erase/flash
    commands to block devices), verifies critical active-slot partitions, computes
    SHA256SUMS.txt (compatible with both GNU `sha256sum -c` and PowerShell), and
    generates QFIL_9008_CHECKLIST.md for EDL 9008 cold backup.

.PARAMETER ConfigPath
    Path to config.env. Defaults to <repo_root>\config.env.

.PARAMETER AdbPath
    Optional explicit path to adb executable.

.PARAMETER Serial
    Optional device serial passed as -s <serial> to adb.

.PARAMETER BackupRoot
    Optional override for backup root directory. Defaults to BACKUP_DIR from config.env.

.PARAMETER BackupName
    Optional custom subdirectory name under BackupRoot. Defaults to yyyyMMdd_HHmmss.

.PARAMETER ActiveSlot
    Optional active slot override ('a' or 'b'). Otherwise auto-detected via ro.boot.slot_suffix.

.PARAMETER TransferMode
    Transfer method: 'auto' (stream via exec-out with size verification, fallback to pull),
    'stream' (exec-out only), or 'pull' (stage on /tmp or /data/local/tmp then adb pull).

.PARAMETER IncludeSystem
    Also back up system_a and system_b (adds ~9 GiB and takes significantly longer).

.PARAMETER DryRun
    Does not run dd or pull images; emits planned manifest and QFIL_9008_CHECKLIST.md.
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = '',
    [string]$AdbPath = '',
    [string]$Serial = '',
    [string]$BackupRoot = '',
    [string]$BackupName = '',
    [ValidateSet('', 'a', 'b', '_a', '_b')]
    [string]$ActiveSlot = '',
    [ValidateSet('auto', 'stream', 'pull')]
    [string]$TransferMode = 'auto',
    [switch]$IncludeSystem,
    [switch]$DryRun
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
        [int]$TimeoutMs = 30000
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

function Invoke-AdbStreamToFile {
    param(
        [Parameter(Mandatory = $true)][string]$AdbExe,
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [Parameter(Mandatory = $true)][string]$OutFile
    )

    $argParts = New-Object 'System.Collections.Generic.List[string]'
    foreach ($a in $Arguments) {
        $argParts.Add((Escape-ProcessArgument -Arg ([string]$a)))
    }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $AdbExe
    $psi.Arguments = [string]::Join(' ', $argParts.ToArray())
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi

    $tmpFile = $OutFile + '.part'
    if (Test-Path -LiteralPath $tmpFile) {
        Remove-Item -LiteralPath $tmpFile -Force
    }

    $fs = $null
    try {
        [void]$proc.Start()
        $stderrTask = $proc.StandardError.ReadToEndAsync()
        $fs = New-Object System.IO.FileStream($tmpFile, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None, 1048576)
        $proc.StandardOutput.BaseStream.CopyTo($fs)
        $fs.Flush()
        $fs.Dispose()
        $fs = $null
        $proc.WaitForExit()
        $stderr = $stderrTask.Result
        $exitCode = $proc.ExitCode
    } finally {
        if ($null -ne $fs) {
            try { $fs.Dispose() } catch {}
        }
        $proc.Dispose()
    }

    $bytesWritten = [int64]0
    if (Test-Path -LiteralPath $tmpFile -PathType Leaf) {
        $bytesWritten = [int64](Get-Item -LiteralPath $tmpFile).Length
    }

    return [PSCustomObject]@{
        ExitCode     = $exitCode
        StdErr       = $stderr
        TempFile     = $tmpFile
        BytesWritten = $bytesWritten
    }
}

function Get-FileSha256Lower {
    param([Parameter(Mandatory = $true)][string]$Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $fs = $null
    try {
        $fs = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read, 1048576)
        $hashBytes = $sha.ComputeHash($fs)
        $sb = New-Object System.Text.StringBuilder
        foreach ($b in $hashBytes) {
            [void]$sb.Append($b.ToString('x2'))
        }
        return $sb.ToString()
    } finally {
        if ($null -ne $fs) { $fs.Dispose() }
        $sha.Dispose()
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

function Normalize-Slot {
    param([string]$RawSlot)
    if ([string]::IsNullOrWhiteSpace($RawSlot)) {
        return ''
    }
    $s = $RawSlot.Trim().ToLowerInvariant()
    if ($s -eq '_a' -or $s -eq 'a') { return '_a' }
    if ($s -eq '_b' -or $s -eq 'b') { return '_b' }
    return ''
}

function Format-Bytes {
    param([int64]$Bytes)
    $mib = [math]::Round($Bytes / 1048576.0, 2)
    return ('{0:N0} B ({1} MiB)' -f $Bytes, $mib)
}

function Build-QfilChecklist {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Config,
        [Parameter(Mandatory = $true)][string]$Timestamp,
        [Parameter(Mandatory = $true)][string]$BackupDir,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$DetectedModel,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$DetectedDevice,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$DetectedSlot,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$DetectedOperator,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$DetectedSw,
        [Parameter(Mandatory = $true)][bool]$IsDryRun,
        [Parameter(Mandatory = $true)][bool]$IsG710TM
    )

    $targetModel = Get-ConfigValue -Config $Config -Key 'TARGET_MODEL' -Required
    $targetDevice = Get-ConfigValue -Config $Config -Key 'TARGET_DEVICE' -Required
    $targetSoc = Get-ConfigValue -Config $Config -Key 'TARGET_SOC' -Default 'sdm845'
    $forbidden = Get-ConfigValue -Config $Config -Key 'FORBIDDEN_FLASH_PARTITIONS' -Default ''
    $sysMax = [int64](Get-ConfigValue -Config $Config -Key 'TARGET_SYSTEM_MAX_BYTES' -Required)
    $sysBudget = [int64](Get-ConfigValue -Config $Config -Key 'TARGET_SYSTEM_BUDGET_BYTES' -Required)
    $vendorMax = [int64](Get-ConfigValue -Config $Config -Key 'TARGET_VENDOR_MAX_BYTES' -Required)
    $bootMax = [int64](Get-ConfigValue -Config $Config -Key 'TARGET_BOOT_MAX_BYTES' -Required)

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("# QFIL EDL 9008 Cold Backup Checklist ($targetModel / $targetDevice)")
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine("Generated: ``$Timestamp`` | Backup Dir: ``$BackupDir`` | DryRun: ``$IsDryRun``")
    if (-not [string]::IsNullOrWhiteSpace($DetectedModel) -or -not [string]::IsNullOrWhiteSpace($DetectedSlot)) {
        [void]$sb.AppendLine("Detected: model=``$DetectedModel`` device=``$DetectedDevice`` slot=``$DetectedSlot`` operator=``$DetectedOperator`` sw=``$DetectedSw``")
    }
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('> **Why EDL 9008 is mandatory:** ADB/TWRP `dd` dumps cannot always protect against')
    [void]$sb.AppendLine('> a corrupted bootloader (`xbl`/`abl`), damaged GPT, or dead fastboot/download mode.')
    [void]$sb.AppendLine('> Take a complete cold EDL 9008 backup BEFORE flashing any Stage 5 image.')
    [void]$sb.AppendLine('')

    if ($IsG710TM) {
        [void]$sb.AppendLine('> **WARNING: LM-G710TM (T-Mobile) DETECTED**')
        [void]$sb.AppendLine('> Do NOT mix G710VM/EM/ULM firehose dumps, ABL, or KDZ partitions with G710TM.')
        [void]$sb.AppendLine('')
    }

    [void]$sb.AppendLine('## 1. Required Tools & Files')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('- [ ] Qualcomm HS-USB QDLoader 9008 driver installed (verify in Windows Device Manager -> Ports COM & LPT).')
    [void]$sb.AppendLine('- [ ] QFIL (QPST 2.7.496+ recommended) on Windows 11.')
    [void]$sb.AppendLine("- [ ] Compatible Firehose programmer for ``$targetSoc`` LGE: ``prog_ufs_firehose_sdm845_lge.mbn`` (confirm SHA256 from trusted source).")
    [void]$sb.AppendLine('- [ ] Good USB-A to USB-C data cable connected directly to a rear motherboard USB port (avoid hubs).')
    [void]$sb.AppendLine('- [ ] At least 15 GiB free disk space on host (25+ GiB if backing up `system_a`/`system_b`).')
    [void]$sb.AppendLine('')

    [void]$sb.AppendLine('## 2. CRITICAL QFIL Storage Settings (READ CAREFULLY)')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('- [ ] **Select Build Type:** `Flat Build`')
    [void]$sb.AppendLine('- [ ] **Select Programmer:** `prog_ufs_firehose_sdm845_lge.mbn`')
    [void]$sb.AppendLine('- [ ] **Storage Type (Bottom-Right -> Configuration -> FireHose Configuration):** **`ufs`**')
    [void]$sb.AppendLine('  - **4096-byte sector size caveat:** LG G7 (`sdm845`) uses **UFS 2.1 with 4096-byte logical blocks (sectors)**, NOT eMMC 512-byte sectors.')
    [void]$sb.AppendLine('  - Selecting `emmc` or passing 512-byte XML offsets WILL fail to parse LUNs or corrupt partition writes if you ever restore.')
    [void]$sb.AppendLine('- [ ] **Reset After Download:** Unchecked during cold backup.')
    [void]$sb.AppendLine('- [ ] **Action:** Open **`Tools` -> `Partition Manager`** (read-only enumeration). Wait for the partition table window to load cleanly across all LUNs.')
    [void]$sb.AppendLine('')

    [void]$sb.AppendLine('## 3. Entering EDL 9008 Mode on LG G7')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('1. Power off phone completely (or hold `Power + Vol-` until screen goes black).')
    [void]$sb.AppendLine('2. Hold `Vol- + Power`; the moment the screen blanks, repeatedly tap `Vol+` while continuing to hold `Vol- + Power` until Windows detects **Qualcomm HS-USB QDLoader 9008 (COMx)** (screen remains completely black).')
    [void]$sb.AppendLine('3. If key combo fails, use the hardware EDL test point only as a last resort.')
    [void]$sb.AppendLine('')

    [void]$sb.AppendLine('## 4. Exact Partition List to Read Data (Right-Click -> Manage Partition Data -> Read Data)')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('NEVER click **Erase** or **Load Image** during backup. Use **Read Data** only and immediately rename/move each output `ReadData_*.bin` to `<partition>.img`.')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('### Priority 1: Irreplaceable Device-Unique Calibration / EFS / DRM')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('| Done | Partition | Purpose / Risk |')
    [void]$sb.AppendLine('| :---: | --- | --- |')
    [void]$sb.AppendLine('| [ ] | `modemst1` | EFS / IMEI / NV calibration (loss = permanent no-signal) |')
    [void]$sb.AppendLine('| [ ] | `modemst2` | EFS backup copy (loss = permanent no-signal) |')
    [void]$sb.AppendLine('| [ ] | `fsg` | Golden modem NV calibration backup |')
    [void]$sb.AppendLine('| [ ] | `fsc` | Modem NV cookie/calibration metadata |')
    [void]$sb.AppendLine('| [ ] | `ftm` | Factory Test Mode, SN/IMEI/HWID/region flags |')
    [void]$sb.AppendLine('| [ ] | `persist` | Sensor, Wi-Fi/BT MAC, calibration, Widevine/TEE data |')
    [void]$sb.AppendLine('| [ ] | `drm` | Device DRM / attestation / Widevine keys |')
    [void]$sb.AppendLine('| [ ] | `OP_a`, `OP_b` | LG operator/CUPSS assets (`TARGET_CUPSS_ROOT=/oem/OP`) |')
    [void]$sb.AppendLine('')

    [void]$sb.AppendLine('### Priority 2: Bootloader / Firmware / Recovery Chain (A/B)')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('| Done | Partition | Notes |')
    [void]$sb.AppendLine('| :---: | --- | --- |')
    [void]$sb.AppendLine('| [ ] | `xbl_a`, `xbl_b` | Primary bootloader (brick-critical) |')
    [void]$sb.AppendLine('| [ ] | `xbl_config_a`, `xbl_config_b` | XBL configuration tables |')
    [void]$sb.AppendLine('| [ ] | `abl_a`, `abl_b` | Android Bootloader (fastboot/unlock state) |')
    [void]$sb.AppendLine('| [ ] | `tz_a`, `tz_b` | TrustZone / QSEE |')
    [void]$sb.AppendLine('| [ ] | `laf_a`, `laf_b` | LG Download Mode |')
    [void]$sb.AppendLine('| [ ] | `modem_a`, `modem_b` | Baseband firmware |')
    [void]$sb.AppendLine('| [ ] | `boot_a`, `boot_b` | Kernel + ramdisk (limit: ' + (Format-Bytes $bootMax) + ') |')
    [void]$sb.AppendLine('| [ ] | `dtbo_a`, `dtbo_b` | Device tree overlay |')
    [void]$sb.AppendLine('| [ ] | `vbmeta_a`, `vbmeta_b` | Android Verified Boot metadata |')
    [void]$sb.AppendLine('| [ ] | `vendor_a`, `vendor_b` | Stock vendor image (limit: ' + (Format-Bytes $vendorMax) + ') |')
    [void]$sb.AppendLine('')

    [void]$sb.AppendLine('### Priority 3: Optional Full System & GPT Headers (Recommended)')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('| Done | Partition | Notes |')
    [void]$sb.AppendLine('| :---: | --- | --- |')
    [void]$sb.AppendLine('| [ ] | `system_a`, `system_b` | Full stock system (limit: ' + (Format-Bytes $sysMax) + '; Stage 3 budget: ' + (Format-Bytes $sysBudget) + ') |')
    [void]$sb.AppendLine('| [ ] | `PrimaryGPT`, `BackupGPT` (all LUNs) | Record exact UFS LUN layout; read-only recovery reference |')
    [void]$sb.AppendLine('')

    [void]$sb.AppendLine('### Forbidden Flash/Erase Guard List (from `config.env`)')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('Never flash or erase these partitions during the LG UX 10 port workflow:')
    [void]$sb.AppendLine('```text')
    [void]$sb.AppendLine($forbidden)
    [void]$sb.AppendLine('```')
    [void]$sb.AppendLine('')

    [void]$sb.AppendLine('## 5. LM-G710VM vs LM-G710TM Critical Notes')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('| Aspect | LM-G710VM (Target - Verizon) | LM-G710TM (T-Mobile - DO NOT MIX) |')
    [void]$sb.AppendLine('| --- | --- | --- |')
    [void]$sb.AppendLine('| Variant Support | Supported target for this repo | **NOT supported; hard safety guard triggered** |')
    [void]$sb.AppendLine('| Bootloader / ABL | Uses standard G7 SDM845 EDL engineering ABL unlock route | Distinct T-Mobile signing/ABL chain; **do NOT flash VM/ULM/EM `abl` or KDZ** |')
    [void]$sb.AppendLine('| Cross-Flashing | Commonly cross-flashed to `ULM`/`EM`/`EMW`/`N`/`LAO`; always verify `ro.vendor.lge.build.target_operator` and `OP` | Cross-flashing non-TMO KDZ/bootloader bricks device or kills radio/EFS |')
    [void]$sb.AppendLine('| EFS / Modem | Preserve original `modemst1`/`modemst2`/`fsg`/`fsc`/`ftm` from **your own phone** | Never share or swap EFS/FTM/ABL dumps across variants |')
    [void]$sb.AppendLine('| Stock Base | Official Android 10 (`30d/30e/30f/...`) recommended before Stage 5 | Keep separate TMO-only restore archive |')
    [void]$sb.AppendLine('')

    [void]$sb.AppendLine('## 6. Post-Backup Verification')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('Where QFIL writes `ReadData_*.bin` files: typically `%APPDATA%\Qualcomm\QFIL\COMPORT_x\`. Copy them into a dedicated subfolder (e.g. `qfil_9008/`) inside this backup directory and checksum them:')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('```powershell')
    [void]$sb.AppendLine('Get-ChildItem .\qfil_9008\ -File | Get-FileHash -Algorithm SHA256 | Format-Table -AutoSize')
    [void]$sb.AppendLine('```')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('To verify the ADB/TWRP `dd` dumps in WSL2/Linux:')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('```bash')
    [void]$sb.AppendLine('sha256sum -c SHA256SUMS.txt')
    [void]$sb.AppendLine('```')

    return $sb.ToString().Replace("`r`n", "`n")
}

# --- Main ---
$repoRoot = Get-RepoRoot
if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path $repoRoot 'config.env'
}
$cfg = Read-ConfigEnv -Path $ConfigPath

$targetModel = Get-ConfigValue -Config $cfg -Key 'TARGET_MODEL' -Required
$targetDevice = Get-ConfigValue -Config $cfg -Key 'TARGET_DEVICE' -Required
$toolsDirRel = Get-ConfigValue -Config $cfg -Key 'TOOLS_DIR' -Default 'artifacts/tools'
$toolsDir = Resolve-RepoPath -BaseDir $repoRoot -TargetPath $toolsDirRel

if ([string]::IsNullOrWhiteSpace($BackupRoot)) {
    $backupRel = Get-ConfigValue -Config $cfg -Key 'BACKUP_DIR' -Default 'artifacts/backups'
    $BackupRoot = Resolve-RepoPath -BaseDir $repoRoot -TargetPath $backupRel
}

$now = Get-Date
$timestamp = $now.ToString('yyyyMMdd_HHmmss')
$isoTime = $now.ToString('yyyy-MM-ddTHH:mm:sszzz')
if ([string]::IsNullOrWhiteSpace($BackupName)) {
    $BackupName = $timestamp
}
$backupDir = Join-Path $BackupRoot $BackupName

if (-not (Test-Path -LiteralPath $BackupRoot -PathType Container)) {
    New-Item -ItemType Directory -Path $BackupRoot -Force | Out-Null
}
if (-not (Test-Path -LiteralPath $backupDir -PathType Container)) {
    New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
}

# Partition definitions
$allPartitions = @(
    'boot_a', 'boot_b',
    'abl_a', 'abl_b',
    'vendor_a', 'vendor_b',
    'vbmeta_a', 'vbmeta_b',
    'dtbo_a', 'dtbo_b',
    'modem_a', 'modem_b',
    'modemst1', 'modemst2',
    'fsg', 'fsc', 'ftm',
    'OP_a', 'OP_b',
    'persist', 'drm'
)
if ($IncludeSystem) {
    $allPartitions += @('system_a', 'system_b')
}

$criticalSlotless = @('modemst1', 'modemst2', 'fsg', 'ftm')
$criticalSlottedBase = @('boot', 'abl', 'vendor')

$warnings = New-Object 'System.Collections.Generic.List[string]'
$errors = New-Object 'System.Collections.Generic.List[string]'
$results = New-Object 'System.Collections.Generic.List[object]'
$shaLines = New-Object 'System.Collections.Generic.List[string]'

$detectedModel = ''
$detectedDevice = ''
$detectedOperator = ''
$detectedSw = ''
$detectedSlot = Normalize-Slot -RawSlot $ActiveSlot
$isG710TM = $false
$adbSerialUsed = ''
$adbState = ''
$adbRootMethod = 'none'
$remoteStageDir = '/tmp'

if ($DryRun) {
    Write-Host "=== DRY RUN: Critical Partition Backup ===" -ForegroundColor Cyan
    Write-Host "Backup directory: $backupDir"
    Write-Host "Transfer mode   : $TransferMode"
    Write-Host "IncludeSystem   : $IncludeSystem"
    foreach ($part in $allPartitions) {
        $isCrit = ($criticalSlotless -contains $part)
        if (-not $isCrit) {
            if ($detectedSlot -ne '') {
                foreach ($cb in $criticalSlottedBase) {
                    if ($part -eq ($cb + $detectedSlot)) { $isCrit = $true }
                }
            } else {
                foreach ($cb in $criticalSlottedBase) {
                    if ($part -eq ($cb + '_a') -or $part -eq ($cb + '_b')) { $isCrit = $true }
                }
            }
        }
        $results.Add([ordered]@{
            partition   = $part
            critical    = $isCrit
            status      = 'PLANNED_DRY_RUN'
            source_path = "/dev/block/bootdevice/by-name/$part"
            output_file = "$part.img"
            expected_b  = $null
            actual_b    = $null
            sha256      = ''
            method      = 'dry_run'
            note        = 'Skipped because -DryRun was specified.'
        })
    }
} else {
    $resolvedAdb = Resolve-ToolExecutable -Name 'adb' -OverridePath $AdbPath -RepoRoot $repoRoot -ToolsDir $toolsDir
    if ([string]::IsNullOrWhiteSpace($resolvedAdb)) {
        throw "adb executable not found. Put adb on PATH or pass -AdbPath."
    }

    # Find connected device
    $devRes = Invoke-ExternalTool -FilePath $resolvedAdb -Arguments @('devices') -TimeoutMs 10000
    if ($devRes.ExitCode -ne 0) {
        throw "adb devices failed: $($devRes.StdErr.Trim())"
    }
    $adbDevices = @()
    foreach ($line in ($devRes.StdOut -split "`r?`n")) {
        $t = $line.Trim()
        if ($t.Length -eq 0 -or $t.StartsWith('List of devices')) { continue }
        if ($t -match '^(\S+)\s+(\S+)$') {
            $adbDevices += [PSCustomObject]@{ Serial = $matches[1]; State = $matches[2] }
        }
    }

    $selected = $null
    if (-not [string]::IsNullOrWhiteSpace($Serial)) {
        $selected = $adbDevices | Where-Object { $_.Serial -eq $Serial } | Select-Object -First 1
    } else {
        $selected = $adbDevices | Where-Object { $_.State -eq 'recovery' -or $_.State -eq 'device' } | Select-Object -First 1
    }
    if ($null -eq $selected) {
        throw 'No ADB device in device or recovery state found. Connect phone with USB debugging or boot into TWRP.'
    }
    if ($selected.State -ne 'device' -and $selected.State -ne 'recovery') {
        throw "ADB device '$($selected.Serial)' is in state '$($selected.State)'; need 'device' or 'recovery'."
    }

    $adbSerialUsed = $selected.Serial
    $adbState = $selected.State
    $adbBaseArgs = @('-s', $adbSerialUsed)

    # Check root/TWRP privileges
    $idRes = Invoke-ExternalTool -FilePath $resolvedAdb -Arguments ($adbBaseArgs + @('shell', 'id')) -TimeoutMs 10000
    if ($idRes.ExitCode -eq 0 -and $idRes.StdOut -match 'uid=0\(') {
        $adbRootMethod = 'direct_root'
    } else {
        $suRes = Invoke-ExternalTool -FilePath $resolvedAdb -Arguments ($adbBaseArgs + @('shell', 'su', '-c', 'id')) -TimeoutMs 10000
        if ($suRes.ExitCode -eq 0 -and $suRes.StdOut -match 'uid=0\(') {
            $adbRootMethod = 'su'
        } else {
            throw 'ADB shell does not have root privileges (neither uid=0/TWRP nor working su). Aborting backup.'
        }
    }

    # Probe device metadata (read-only)
    $modelRes = Invoke-ExternalTool -FilePath $resolvedAdb -Arguments ($adbBaseArgs + @('shell', 'getprop', 'ro.product.model')) -TimeoutMs 8000
    if ($modelRes.ExitCode -eq 0) { $detectedModel = $modelRes.StdOut.Trim() }
    $devPropRes = Invoke-ExternalTool -FilePath $resolvedAdb -Arguments ($adbBaseArgs + @('shell', 'getprop', 'ro.product.device')) -TimeoutMs 8000
    if ($devPropRes.ExitCode -eq 0) { $detectedDevice = $devPropRes.StdOut.Trim() }
    $opRes = Invoke-ExternalTool -FilePath $resolvedAdb -Arguments ($adbBaseArgs + @('shell', 'getprop', 'ro.vendor.lge.build.target_operator')) -TimeoutMs 8000
    if ($opRes.ExitCode -eq 0) { $detectedOperator = $opRes.StdOut.Trim() }
    $swRes = Invoke-ExternalTool -FilePath $resolvedAdb -Arguments ($adbBaseArgs + @('shell', 'getprop', 'ro.vendor.lge.swversion')) -TimeoutMs 8000
    if ($swRes.ExitCode -eq 0) { $detectedSw = $swRes.StdOut.Trim() }

    if ($detectedSlot -eq '') {
        $slotRes = Invoke-ExternalTool -FilePath $resolvedAdb -Arguments ($adbBaseArgs + @('shell', 'getprop', 'ro.boot.slot_suffix')) -TimeoutMs 8000
        if ($slotRes.ExitCode -eq 0) {
            $detectedSlot = Normalize-Slot -RawSlot $slotRes.StdOut.Trim()
        }
    }

    if ($detectedModel.ToUpperInvariant() -match 'G710TM' -or $detectedSw.ToUpperInvariant() -match 'G710TM' -or $detectedOperator.ToUpperInvariant() -eq 'TMO') {
        $isG710TM = $true
        $warnings.Add("LM-G710TM detected (model=$detectedModel, op=$detectedOperator, sw=$detectedSw). Read-only backup is safe, but DO NOT cross-flash $targetModel images.")
        Write-Host "WARNING: LM-G710TM detected! Backup is read-only and will continue, but DO NOT restore G710VM images onto it." -ForegroundColor Yellow
    }

    if ($detectedSlot -eq '') {
        $warnings.Add('Could not determine active slot (ro.boot.slot_suffix empty). Both _a and _b critical partitions will be strictly checked.')
    }

    if ($adbState -eq 'recovery') {
        $remoteStageDir = '/tmp'
    } else {
        $remoteStageDir = '/data/local/tmp'
    }

    # Build strict critical set
    $criticalSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    foreach ($p in $criticalSlotless) {
        [void]$criticalSet.Add($p)
    }
    if ($detectedSlot -eq '_a' -or $detectedSlot -eq '_b') {
        foreach ($cb in $criticalSlottedBase) {
            [void]$criticalSet.Add($cb + $detectedSlot)
        }
    } else {
        foreach ($cb in $criticalSlottedBase) {
            [void]$criticalSet.Add($cb + '_a')
            [void]$criticalSet.Add($cb + '_b')
        }
    }

    Write-Host "=== Backing up LG G7 partitions (read-only dd) ===" -ForegroundColor Cyan
    Write-Host "Device : $adbSerialUsed ($adbState, root=$adbRootMethod, slot=$(if ($detectedSlot) { $detectedSlot } else { 'unknown' }))"
    Write-Host "Target : $backupDir"

    foreach ($part in $allPartitions) {
        $isCritical = $criticalSet.Contains($part)
        $outFile = Join-Path $backupDir ($part + '.img')

        # Locate partition block device safely (read-only)
        $locateCmd = "if [ -e /dev/block/bootdevice/by-name/$part ]; then echo /dev/block/bootdevice/by-name/$part; elif [ -e /dev/block/by-name/$part ]; then echo /dev/block/by-name/$part; fi"
        $locArgs = @()
        $locArgs += $adbBaseArgs
        if ($adbRootMethod -eq 'su') {
            $locArgs += @('shell', "su -c '$locateCmd'")
        } else {
            $locArgs += @('shell', $locateCmd)
        }
        $locRes = Invoke-ExternalTool -FilePath $resolvedAdb -Arguments $locArgs -TimeoutMs 10000
        $devPath = $locRes.StdOut.Trim()

        if ([string]::IsNullOrWhiteSpace($devPath)) {
            $msg = "Partition '$part' not found under /dev/block/bootdevice/by-name or /dev/block/by-name."
            if ($isCritical) {
                $errors.Add("CRITICAL MISSING: $msg")
                Write-Host "  [FAIL] $part (critical missing)" -ForegroundColor Red
                $status = 'FAILED_MISSING_CRITICAL'
            } else {
                $warnings.Add("OPTIONAL MISSING: $msg")
                Write-Host "  [WARN] $part (missing, skipped)" -ForegroundColor Yellow
                $status = 'SKIPPED_MISSING'
            }
            $results.Add([ordered]@{
                partition   = $part
                critical    = $isCritical
                status      = $status
                source_path = ''
                output_file = ''
                expected_b  = $null
                actual_b    = [int64]0
                sha256      = ''
                method      = 'none'
                note        = $msg
            })
            continue
        }

        # Query exact block device size
        $szCmd = "blockdev --getsize64 $devPath"
        $szArgs = @()
        $szArgs += $adbBaseArgs
        if ($adbRootMethod -eq 'su') {
            $szArgs += @('shell', "su -c '$szCmd'")
        } else {
            $szArgs += @('shell', $szCmd)
        }
        $szRes = Invoke-ExternalTool -FilePath $resolvedAdb -Arguments $szArgs -TimeoutMs 10000
        $expectedBytes = $null
        if ($szRes.ExitCode -eq 0 -and $szRes.StdOut.Trim() -match '^[0-9]+$') {
            $expectedBytes = [int64]$szRes.StdOut.Trim()
        }

        Write-Host ("  [DUMP] {0} ({1})..." -f $part, $(if ($null -ne $expectedBytes) { Format-Bytes $expectedBytes } else { 'unknown size' }))

        $dumpOk = $false
        $usedMethod = ''
        $actualBytes = [int64]0
        $note = ''

        # Method 1: Binary stream via adb exec-out
        if ($TransferMode -eq 'auto' -or $TransferMode -eq 'stream') {
            $ddReadCmd = "dd if=$devPath bs=4194304 2>/dev/null"
            $streamArgs = @()
            $streamArgs += $adbBaseArgs
            if ($adbRootMethod -eq 'su') {
                $streamArgs += @('exec-out', "su -c '$ddReadCmd'")
            } else {
                $streamArgs += @('exec-out', $ddReadCmd)
            }
            $sRes = Invoke-AdbStreamToFile -AdbExe $resolvedAdb -Arguments $streamArgs -OutFile $outFile
            $sizeMatch = $false
            if ($null -ne $expectedBytes) {
                $sizeMatch = ($sRes.BytesWritten -eq $expectedBytes)
            } else {
                $sizeMatch = ($sRes.BytesWritten -gt 0)
            }
            if ($sRes.ExitCode -eq 0 -and $sizeMatch) {
                if (Test-Path -LiteralPath $outFile) {
                    Remove-Item -LiteralPath $outFile -Force
                }
                Move-Item -LiteralPath $sRes.TempFile -Destination $outFile -Force
                $dumpOk = $true
                $usedMethod = 'exec_out_stream'
                $actualBytes = $sRes.BytesWritten
            } else {
                if (Test-Path -LiteralPath $sRes.TempFile) {
                    Remove-Item -LiteralPath $sRes.TempFile -Force
                }
                $note = "stream failed (exit=$($sRes.ExitCode), bytes=$($sRes.BytesWritten), expected=$expectedBytes)"
                if ($TransferMode -eq 'stream') {
                    $errors.Add("Stream backup failed for '$part': $note")
                }
            }
        }

        # Method 2: Stage temp file on device and adb pull (fallback for auto or explicit pull)
        if (-not $dumpOk -and ($TransferMode -eq 'auto' -or $TransferMode -eq 'pull')) {
            $remoteFile = "$remoteStageDir/lgg7_bak_$part.img"
            $stageCmd = "dd if=$devPath of=$remoteFile bs=4194304 2>/dev/null && chmod 644 $remoteFile"
            $stageArgs = @()
            $stageArgs += $adbBaseArgs
            if ($adbRootMethod -eq 'su') {
                $stageArgs += @('shell', "su -c '$stageCmd'")
            } else {
                $stageArgs += @('shell', $stageCmd)
            }
            $ddRes = Invoke-ExternalTool -FilePath $resolvedAdb -Arguments $stageArgs -TimeoutMs 600000
            if ($ddRes.ExitCode -eq 0) {
                $pullRes = Invoke-ExternalTool -FilePath $resolvedAdb -Arguments ($adbBaseArgs + @('pull', $remoteFile, $outFile)) -TimeoutMs 600000
                if ($pullRes.ExitCode -eq 0 -and (Test-Path -LiteralPath $outFile -PathType Leaf)) {
                    $actualBytes = [int64](Get-Item -LiteralPath $outFile).Length
                    if ($null -eq $expectedBytes -or $actualBytes -eq $expectedBytes) {
                        $dumpOk = $true
                        $usedMethod = 'dd_stage_pull'
                    } else {
                        $note = "pull size mismatch (actual=$actualBytes, expected=$expectedBytes)"
                        Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue
                    }
                } else {
                    $note = "adb pull failed (exit=$($pullRes.ExitCode)): $($pullRes.StdErr.Trim())"
                }
            } else {
                $note = "remote dd stage failed (exit=$($ddRes.ExitCode)): $($ddRes.StdErr.Trim())"
            }
            # Always clean up our own temp file (never a block device!)
            $rmCmd = "rm -f $remoteFile"
            $rmArgs = @()
            $rmArgs += $adbBaseArgs
            if ($adbRootMethod -eq 'su') {
                $rmArgs += @('shell', "su -c '$rmCmd'")
            } else {
                $rmArgs += @('shell', $rmCmd)
            }
            [void](Invoke-ExternalTool -FilePath $resolvedAdb -Arguments $rmArgs -TimeoutMs 15000)
        }

        if ($dumpOk) {
            $hash = Get-FileSha256Lower -Path $outFile
            $shaLines.Add("$hash  $part.img")
            Write-Host ("    [OK] {0}.img ({1}) sha256={2}..." -f $part, (Format-Bytes $actualBytes), $hash.Substring(0, 12)) -ForegroundColor Green
            $results.Add([ordered]@{
                partition   = $part
                critical    = $isCritical
                status      = 'OK'
                source_path = $devPath
                output_file = "$part.img"
                expected_b  = $expectedBytes
                actual_b    = $actualBytes
                sha256      = $hash
                method      = $usedMethod
                note        = ''
            })
        } else {
            if ($isCritical) {
                $errors.Add("CRITICAL BACKUP FAILED for '$part': $note")
                Write-Host "    [FAIL] $part (critical): $note" -ForegroundColor Red
                $status = 'FAILED_CRITICAL'
            } else {
                $warnings.Add("OPTIONAL BACKUP FAILED for '$part': $note")
                Write-Host "    [WARN] $part (optional): $note" -ForegroundColor Yellow
                $status = 'FAILED_OPTIONAL'
            }
            $results.Add([ordered]@{
                partition   = $part
                critical    = $isCritical
                status      = $status
                source_path = $devPath
                output_file = ''
                expected_b  = $expectedBytes
                actual_b    = $actualBytes
                sha256      = ''
                method      = $TransferMode
                note        = $note
            })
        }
    }
}

# Write SHA256SUMS.txt (standard GNU sha256sum -c format, LF line endings, no BOM)
$shaPath = Join-Path $backupDir 'SHA256SUMS.txt'
if (-not $DryRun) {
    $shaContent = ''
    if ($shaLines.Count -gt 0) {
        $shaContent = ($shaLines.ToArray() -join "`n") + "`n"
    }
    Write-Utf8NoBom -Path $shaPath -Content $shaContent
}

# Generate QFIL_9008_CHECKLIST.md in both backupDir and BackupRoot
$checklistText = Build-QfilChecklist -Config $cfg -Timestamp $isoTime -BackupDir $backupDir `
    -DetectedModel $detectedModel -DetectedDevice $detectedDevice -DetectedSlot $detectedSlot `
    -DetectedOperator $detectedOperator -DetectedSw $detectedSw -IsDryRun ([bool]$DryRun) -IsG710TM $isG710TM

$checklistInBackup = Join-Path $backupDir 'QFIL_9008_CHECKLIST.md'
$checklistInRoot = Join-Path $BackupRoot 'QFIL_9008_CHECKLIST.md'
Write-Utf8NoBom -Path $checklistInBackup -Content $checklistText
Write-Utf8NoBom -Path $checklistInRoot -Content $checklistText

# Write manifest JSON
$manifest = [ordered]@{
    schema_version    = '1.0'
    generated_at      = $isoTime
    dry_run           = [bool]$DryRun
    backup_dir        = $backupDir
    config_path       = $ConfigPath
    transfer_mode     = $TransferMode
    include_system    = [bool]$IncludeSystem
    device            = [ordered]@{
        serial      = $adbSerialUsed
        adb_state   = $adbState
        root_method = $adbRootMethod
        model       = $detectedModel
        device      = $detectedDevice
        operator    = $detectedOperator
        sw_version  = $detectedSw
        active_slot = $detectedSlot
        is_g710tm   = $isG710TM
    }
    critical_verified = ($errors.Count -eq 0)
    sha256sums_file   = $(if ($DryRun) { '' } else { $shaPath })
    qfil_checklist    = $checklistInBackup
    partitions        = @($results.ToArray())
    warnings          = @($warnings.ToArray())
    errors            = @($errors.ToArray())
}

$manifestPath = Join-Path $backupDir 'backup_manifest.json'
Write-Utf8NoBom -Path $manifestPath -Content (($manifest | ConvertTo-Json -Depth 10) + "`n")

Write-Host ''
Write-Host "=== Backup Summary ===" -ForegroundColor Cyan
Write-Host "Backup Dir     : $backupDir"
Write-Host "Manifest       : $manifestPath"
Write-Host "QFIL Checklist : $checklistInBackup"
Write-Host "QFIL Root Copy : $checklistInRoot"
if (-not $DryRun) {
    Write-Host "SHA256SUMS     : $shaPath ($($shaLines.Count) images)"
}

if ($warnings.Count -gt 0) {
    Write-Host "Warnings ($($warnings.Count)):" -ForegroundColor Yellow
    foreach ($w in $warnings) { Write-Host "  - $w" -ForegroundColor Yellow }
}

if ($errors.Count -gt 0) {
    Write-Host "CRITICAL ERRORS ($($errors.Count)):" -ForegroundColor Red
    foreach ($e in $errors) { Write-Host "  ! $e" -ForegroundColor Red }
    exit 1
}

Write-Host "Status         : $(if ($DryRun) { 'DRY_RUN_OK' } else { 'OK (all critical active-slot partitions verified)' })" -ForegroundColor Green
exit 0
