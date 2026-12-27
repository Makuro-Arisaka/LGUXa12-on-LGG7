#Requires -Version 5.1
<#
.SYNOPSIS
    Live SELinux audit and optional Stage A runtime `setenforce 1` test harness
    for LG G7 ThinQ (LM-G710VM / judyln) running LG UX 10 (Android 12).
    Compatible with Windows PowerShell 5.1 and PowerShell 7+.
#>
[CmdletBinding()]
param(
    [switch]$TestEnforce,
    [switch]$RollbackPermissive,
    [int]$CaptureSeconds = 30,
    [string]$Serial = "",
    [string]$CilPath = "patches/selinux/judyln_ux10_enforcing.cil",
    [switch]$IncludeSu
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$Timestamp = Get-Date -Format "yyyyMMdd_HHmmss"
$OutDir = Join-Path $RepoRoot "artifacts\logs\selinux_audit_$Timestamp"

function Invoke-Adb {
    param([string[]]$AdbArgs)
    $full = @()
    if ($Serial) { $full += @("-s", $Serial) }
    $full += $AdbArgs
    & adb @full
}

function Convert-ToWslPath {
    param([string]$WinPath)
    $full = [System.IO.Path]::GetFullPath($WinPath)
    $drive = $full.Substring(0, 1).ToLowerInvariant()
    $rest = $full.Substring(2).Replace("\", "/")
    return "/mnt/$drive$rest"
}

$devOut = & adb devices 2>&1
$online = @($devOut | Where-Object { $_ -match "^\S+\s+device$" })
if ($online.Count -eq 0) {
    Write-Error "No online ADB device detected. Plug in USB and authorize ADB first."
    exit 1
}

if (-not $Serial) {
    $Serial = ($online[0] -split "\s+")[0]
}
Write-Host "[SELINUX-AUDIT] Target device: $Serial"

if ($RollbackPermissive) {
    Write-Host "[SELINUX-AUDIT] Rolling back to Permissive via su -c 'setenforce 0'..."
    Invoke-Adb @("shell", "su -c 'setenforce 0'") | Out-Null
    $mode = (Invoke-Adb @("shell", "getenforce") | Out-String).Trim()
    Write-Host "[SELINUX-AUDIT] Current getenforce: $mode"
    if ($mode -ne "Permissive") {
        Write-Warning "Failed to confirm Permissive mode (got '$mode'). Ensure shell/adb is authorized in BakaSU Manager."
        exit 2
    }
    exit 0
}

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

$slot = (Invoke-Adb @("shell", "getprop ro.boot.slot_suffix") | Out-String).Trim()
$modeBefore = (Invoke-Adb @("shell", "getenforce") | Out-String).Trim()
$bootComp = (Invoke-Adb @("shell", "getprop sys.boot_completed") | Out-String).Trim()
Write-Host "[SELINUX-AUDIT] Slot=$slot | boot_completed=$bootComp | getenforce(before)=$modeBefore"

if ($TestEnforce) {
    Write-Host "[SELINUX-AUDIT] Clearing logcat ring buffer and enabling Enforcing via su -c 'setenforce 1'..."
    Invoke-Adb @("logcat", "-c") | Out-Null
    $setOut = Invoke-Adb @("shell", "su -c 'setenforce 1' 2>&1") | Out-String
    $modeAfter = (Invoke-Adb @("shell", "getenforce") | Out-String).Trim()
    Write-Host "[SELINUX-AUDIT] getenforce(after)=$modeAfter"
    if ($modeAfter -ne "Enforcing") {
        Write-Error "Could not switch to Enforcing (got '$modeAfter'). Output: $setOut. Authorize ADB shell in BakaSU Manager first."
        exit 2
    }
    Write-Host "[SELINUX-AUDIT] Enforcing active! Exercise Wi-Fi, BT, NFC, Camera (rear+front), Quad DAC/Boombox, Fingerprint, AI key, and BakaSU over the next $CaptureSeconds seconds..."
    Start-Sleep -Seconds $CaptureSeconds
}

$logcatFile = Join-Path $OutDir "logcat_all.txt"
$dmesgFile = Join-Path $OutDir "dmesg.txt"
$metaFile = Join-Path $OutDir "meta.txt"
$reportFile = Join-Path $OutDir "avc_diff_report.md"
$candFile = Join-Path $OutDir "candidate_rules.cil"

Write-Host "[SELINUX-AUDIT] Capturing logcat -d -b all -> $logcatFile"
Invoke-Adb @("logcat", "-d", "-b", "all", "-v", "threadtime") | Out-File -Encoding utf8 -FilePath $logcatFile

Write-Host "[SELINUX-AUDIT] Capturing dmesg -> $dmesgFile"
$dmesgLines = Invoke-Adb @("shell", "su -c dmesg 2>/dev/null || dmesg 2>/dev/null")
$dmesgLines | Out-File -Encoding utf8 -FilePath $dmesgFile

$modeEnd = (Invoke-Adb @("shell", "getenforce") | Out-String).Trim()
@(
    "timestamp=$Timestamp"
    "serial=$Serial"
    "slot=$slot"
    "boot_completed=$bootComp"
    "getenforce_before=$modeBefore"
    "getenforce_end=$modeEnd"
    "test_enforce=$($TestEnforce.IsPresent)"
    "capture_seconds=$CaptureSeconds"
) | Out-File -Encoding utf8 -FilePath $metaFile

$cilFull = Join-Path $RepoRoot $CilPath
if (-not (Test-Path $cilFull)) {
    Write-Error "CIL file not found: $cilFull"
    exit 1
}

$wslScript = Convert-ToWslPath (Join-Path $RepoRoot "patches\selinux\collect_and_diff_avc.py")
$wslCil = Convert-ToWslPath $cilFull
$wslLogcat = Convert-ToWslPath $logcatFile
$wslDmesg = Convert-ToWslPath $dmesgFile
$wslReport = Convert-ToWslPath $reportFile
$wslCand = Convert-ToWslPath $candFile

$pyArgs = @("python3", $wslScript, "--logs", $wslLogcat, $wslDmesg, "--cil", $wslCil, "--out-report", $wslReport, "--out-candidates", $wslCand)
if ($IncludeSu) { $pyArgs += "--include-su" }

Write-Host "[SELINUX-AUDIT] Running collect_and_diff_avc.py in WSL2..."
& wsl.exe -e @pyArgs
if ($LASTEXITCODE -ne 0) {
    Write-Warning "collect_and_diff_avc.py exited with code $LASTEXITCODE"
}

Write-Host "[SELINUX-AUDIT] Done. Artifacts saved under: $OutDir"
Write-Host "  - Report     : $reportFile"
Write-Host "  - Candidates : $candFile"
if ($TestEnforce) {
    Write-Host "[SELINUX-AUDIT] NOTE: Device remains in $modeEnd mode until reboot or '-RollbackPermissive'."
}
