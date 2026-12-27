# Android 12 `keystore2` vs LG G7 ThinQ (`judyln`) Keymaster 3.0 & TEE Mitigation Guide

This document explains the root causes and concrete PoC triage mitigations for the primary Android 12 (`API 31`, Velvet 4G `30x` donor) bring-up blockers on LG G7 ThinQ (`LM-G710VM`, `judyln`, stock Android 10 `vendor`).

---

## 1. Architectural Mismatch Summary

| Subsystem | LG G7 (`judyln`, Stock A10 Vendor) | LG Velvet 4G (`caymanslm`, Donor A12 System) | Impact on Bring-Up |
| :--- | :--- | :--- | :--- |
| **Keystore Daemon** | Legacy `keystore` | `keystore2` (Rust, AIDL + HIDL compat bridge) | `keystore2` expects KeyMint AIDL or compatible `keymaster@3.0`/`4.0` HIDL wrapper |
| **Hardware HAL** | `android.hardware.keymaster@3.0` (QSEE) | `android.hardware.keymaster@4.0` / Trustonic | Missing `keymaster@4.0` or StrongBox causes `keystore2` / `vold` stall |
| **TEE Implementation** | Qualcomm QSEE (`qseecomd`) | Trustonic Kinibi (`mobicore` / `vendor.trustonic.tee`) | Donor LG security services calling `vendor.trustonic.tee` hang or crash |
| **FBE / Userdata** | FBE v1 (`fileencryption=ice`) on Android 10 `vold` | Android 12 `vold` + `keystore2` `early_boot_ended` gate | `vold` fails to decrypt or stalls waiting for `early_boot_ended` signal |

---

## 2. Failure Signatures & Concrete Mitigations

### A. `early_boot_ended` Hang (`keystore2` / `vold`)
**Symptom in `logcat` / `dmesg`:**
- `keystore2: Error in early_boot_ended` or `vold: Failed to call earlyBootEnded`
- Boot stalls at LG boot animation before `zygote` / `SystemServer` finishes `PHASE_LOCK_SETTINGS_READY`.
- Root cause: `android.hardware.keymaster@3.0` does **not** implement the `earlyBootEnded()` method introduced in Keymaster 4.1 / KeyMint 1.0. Android 12 `keystore2` wraps HIDL `keymaster@3.0` via `km_compat` (`libkm_compat_service`), which emulates `earlyBootEnded` in software—**provided** the HIDL `android.hardware.keymaster@3.0::IKeymasterDevice/default` service is registered in `hwservicemanager` and allowed by the framework VINTF matrix.

**Mitigation Steps:**
1. **Verify VINTF relaxation**: Ensure `patches/vintf/compatibility_matrix_relax.xml` (applied by `patches/apply_patches.sh`) marks `android.hardware.keymaster` `@3.0` as `optional="true"` and permits version `3.0` alongside `4.0`/`4.1`.
2. **Confirm `keymaster@3.0` HIDL is alive**:
   ```bash
   adb shell lshal | grep -i keymaster
   adb shell getprop init.svc.vendor.keymaster-3-0
   ```
   If `vendor.keymaster-3-0` is crashing, inspect `dmesg` for `qseecom` / `avc: denied` and verify `androidboot.selinux=permissive` took effect (`adb shell getenforce` must return `Permissive`).
3. **Disable StrongBox feature advertisement**:
   Remove or comment out `android.hardware.strongbox_keystore.xml` if present under `/system/product/etc/permissions/` or `/system/etc/permissions/` (never present on G7 SDM845 QSEE). `patches/apply_patches.sh` automatically quarantines StrongBox permission XMLs inside the merged system tree for `--profile a12`.

### B. `vold` File-Based Encryption (FBE) Failure vs Unencrypted Userdata Triage
**Symptom in `logcat` / `dmesg`:**
- `vold: fscrypt_init_user0 failed`, `Failed to set policy`, or reboot directly into recovery after `post-fs-data`.
- Root cause: Stock `judyln` Android 10 `userdata` uses `fileencryption=ice` with QSEE Keymaster 3.0 keys bound to A10 metadata format; Android 12 `vold` may reject legacy CE/DE key blobs or fail inline-crypto key derivation.

**PoC Triage Toggle (Unencrypted `/data` for Bring-Up Only):**
> **WARNING**: Formatting `/data` wipes user data. Only perform after completing Stage 1 critical backups.

1. Keep `vendor` untouched whenever possible! First attempt a clean `fastboot -w` / TWRP **Format Data** (not just Wipe) so Android 12 `vold` initializes fresh FBE v1 keys against `keymaster@3.0`.
2. If fresh FBE still fails in `vold` during PoC bring-up, temporarily test unencrypted `/data` by:
   - Passing a modified `fstab.judyln` overlay or testing in TWRP by replacing `fileencryption=ice` (or `forceencrypt=...`) on the `/data` mount entry with `encryptable=footer` (or removing `fileencryption=...` entirely for PoC bring-up) **only** on a backed-up vendor or via early-init bind-mount overlay, then formatting `/data` in TWRP.
   - Note: `patches/apply_patches.sh` supports `--no-fbe-disable` (default behavior does **not** touch `/vendor`; it only stages `a12_mitigations.prop` hints and logs the manual fstab triage instructions when needed).

### C. Trustonic TEE (`vendor.trustonic.tee`) vs Qualcomm QSEE Gap
**Symptom in `logcat` / `dmesg`:**
- `hwservicemanager: getTransport: Cannot find entry vendor.trustonic.tee@1.0::ITee/default`
- `mobicore` / `mcDriverDaemon` restart loop or `LGKeyguard` / `LGPay` / `Widevine` crash.

**Mitigation Steps:**
1. `patches/vintf/compatibility_matrix_relax.xml` marks `vendor.trustonic.tee` as `optional="true"`.
2. `patches/init/init.judyln_ux10_poc.rc` explicitly executes `stop mobicore`, `stop vendor.trustonic.tee-1-0`, `stop vendor.trustonic.tee-1-1`, and `stop mcDriverDaemon` on `post-fs-data`.
3. `patches/props/a12_mitigations.prop` sets `ro.hardware.trustonic.disabled=1`, `persist.vendor.trustonic.disabled=1`, and `ro.vendor.lge.tee.provider=qsee`.
4. Never copy Velvet 4G Trustonic `/vendor` binaries onto `judyln`; keep `judyln` stock Android 10 `vendor` (QSEE) intact.

---

## 3. Fallback Path: Android 11 (`--profile a11`, Donor `20x` KDZ)

If Android 12 `keystore2` + `vold` exhibits unresolvable key-blob or SELinux/BPF hangs on `judyln` stock Android 10 vendor:
- Switch seamlessly to LG Velvet 4G Android 11 (`20x` KDZ) using `--profile a11` across Stages 2–4.
- Android 11 uses the legacy `keystore` C++ daemon (native `keymaster@3.0` support without `keystore2` `early_boot_ended` gating) and aligns much more closely with Linux `4.9.337` cgroup/BPF expectations while still delivering LG UX 10.
