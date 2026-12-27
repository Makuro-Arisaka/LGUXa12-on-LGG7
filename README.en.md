# LGUXa12-on-LGG7

Build scripts and patches for porting **Android 12 (LG UX 10)** from **LG Velvet 4G (`LM-G910EMW` / `caymanslm`)** to **LG G7 ThinQ (`LM-G710VM` / `judyln`, Snapdragon 845)**.

[中文](./README.md) | **English**

> [!CAUTION]
> **Read Before Flashing & Disclaimer**
>
> 1. **Use at Your Own Risk**: This is an unofficial community porting project provided without warranty of any kind. Flashing may brick your device, cause data loss, corrupt calibration partitions, or void your warranty. You assume all risks.
> 2. **Do NOT Flash on `LM-G710TM` (T-Mobile)**: The `G710TM` uses a separate ABL/RSA signing chain; forcing this image onto it will hard-brick the device (`scripts/stage1_device/check_g710vm.ps1` includes a built-in model check).
> 3. **Stock Android 10 (`30d` or newer) Required as Base**: This port relies on the stock Android 10 `/vendor` partition (VNDK 29). The physical `/vendor` partition is never modified during flashing or runtime.
> 4. **Back Up Critical Partitions & Keep a Fallback Slot**: Keep your other A/B slot on intact stock Android 10 for easy rollback. Before making any changes, back up `modemst1`, `modemst2`, `fsg`, `fsc`, `ftm`, `persist`, `drm`, `abl`, `xbl`, `tz`, and `OP` via QFIL or root.
> 5. **Do NOT Copy Someone Else's EDL 9008 Sector Offsets**: GPT partition offsets may differ across regional or firmware variants. Flash **by partition name via Fastboot** (`vbmeta_<slot>`, `boot_<slot>`, `system_<slot>`), or read your own device's GPT in **QFIL Partition Manager** and flash by partition name.

> [!WARNING]
> **Automatic `userdata` Format on First Boot (Unencrypted `/data`)**
>
> Due to incompatibilities between Android 12 `keystore2` and stock Android 10 `vold` FBE v1, [`patches/init/ux10_ramdata_setup.sh`](./patches/init/ux10_ramdata_setup.sh) **automatically formats `userdata` as unencrypted `ext4` (label `ux10_data`) during `early-fs` on first boot**.
> - **Back up all internal storage data before flashing**;
> - An unencrypted `/data` partition can be read directly if the device is lost—weigh the risk before daily-driving it;
> - The script only targets UFS block devices (`/dev/block/sd*`) and explicitly excludes `*mmcblk*`, so microSD / TF cards are never touched.

---

## 1. Feature & Hardware Status

> [!IMPORTANT]
> **Note on Baseband & Cellular Connectivity**: The development unit is **missing its IMEI due to a software issue (the original IMEI backup is lost; this is not a hardware defect)**, so **SIM detection, mobile data, voice calls, SMS, and VoLTE / IMS** are untested. To prevent repeated crashes on boot when IMEI / cellular state is unavailable, two defaults are applied:
> - [`scripts/stage3_merge/debloat_blacklist.txt`](./scripts/stage3_merge/debloat_blacklist.txt): removes `system/system_ext/app/atfwd` (process `com.qualcomm.telephony`)
> - [`patches/props/judyln_common.prop`](./patches/props/judyln_common.prop): sets `ro.vendor.lge.feature.use_lge_data_iwlan=false`
>
> If your device has working baseband and a valid IMEI, comment out or revert those two entries, rebuild, and share logs if you test cellular features.

| Status | Module | Details |
| :--- | :--- | :--- |
| **Working** | Boot & SELinux | Cold boots into **`Enforcing`** by default; `release` builds disable debug backdoors (`ro.adb.secure=1`, `ro.debuggable=0`) |
| **Working** | Display & Sleep | `1440×3120` @ `560 DPI` IPS LCD with G7 wide-notch/corner RRO overlay and brightness curve; backlight shuts off cleanly on sleep |
| **Working** | Wi-Fi & Hotspot | Bind-mounts patched `service-wifi.jar` via `on lapex-mount` for Android 10 `hostapd@1.0/@1.1` compatibility |
| **Working** | Vibrator (`DW7800`) | `ux10_vibrator_bridge` bridges Android 12 AIDL to stock HIDL vibrator service alongside an in-memory patched `immvibed` |
| **Working** | microSD / TF Card | Kernel includes `0001-mmc-sd-uhs-fallback.patch`: healthy slots keep `UHS-I / 4-bit` and step down to `1-bit HS` (~33.58 MHz) only on data timeout (`-110`) for stable R/W |
| **Working** | Lockscreen & Rear Fingerprint | PIN / pattern lockscreen, rear capacitive fingerprint enrollment/matching, and post-reboot unlock work |
| **Working** | Camera | Front camera, rear main/ultrawide switching, video recording with audio, and flash work |
| **Working** | Audio & Recording | Speaker, microphone recording (Codec2 `ccodec=4` with `vndk-sp-29` compat symlinks), Quad DAC, and Bluetooth audio work |
| **Working** | Storage & Connectivity | Persistent `userdata`, sensors, USB MTP file transfer, and manually enabled ADB via Developer Options work |
| **Untested** | Cellular / Calls / VoLTE | Dev unit lost its IMEI (software issue, no backup); untested (see revert steps above) |
| **Untested** | Fast & Wireless Charging | Standard wired charging works; QC3.0 / PD negotiation, Qi wireless charging, and overnight Doze drain are not yet fully tested |
| **Untested** | Play Integrity / Widevine | No attestation/certification workaround is bundled; configure DRM and integrity modules yourself if needed |
| **Not Supported** | Always-On Display (AOD) | G7 uses an IPS LCD; Android 12 SurfaceFlinger vs. stock Android 10 HWC prevents proper Doze frame updates, so AOD is disabled |

---

## 2. Build Modes (`release` / `debug`)

Build scripts accept `--build-type release|debug` (default: `release`) to separate daily-driver builds from bring-up/debugging builds:

| Item | `release` (Default, Daily Use) | `debug` (Bring-up / Troubleshooting Only) |
| :--- | :--- | :--- |
| **Default SELinux Mode** | `enforcing` | `permissive` |
| **ADB & Debug Props** | `ro.adb.secure=1`, `ro.debuggable=0`, `ro.secure=1` | `ro.adb.secure=0`, `ro.debuggable=1`, `ro.secure=0` |
| **Default Boot USB Mode** | `mtp` (ADB disabled by default) | `mtp,adb` |
| **Diagnostics / Pre-baked Keys / OOBE Skip** | Not installed | Installed (defined in `init.judyln_ux10_debug.rc`) |
| **`boot` Ramdisk** | Strips debug props and debug `init` scripts; keeps standard `/init` entrypoint | Injects early ADB debug props and troubleshooting `init` scripts |

---

## 3. Repository Layout

```text
LGUXa12-on-LGG7/
├── LICENSE                         # MIT License (with GPLv2 notice for kernel patches)
├── CHANGELOG.md                    # Release changelog
├── README.md                       # Documentation (Chinese)
├── README.en.md                    # Documentation (English)
├── config.env                      # Device constants, partition size caps & forbidden partitions
├── patches/
│   ├── apply_patches.sh            # Main system patch script
│   ├── camera/                     # G7 camera configuration camera_config_judyln.xml
│   ├── cutout/judyln_cutout_overlay/  # Wide-notch & corner RRO source, build guide & APK
│   ├── init/                       # init RC scripts & early mount helpers
│   ├── kernel/                     # Kernel patches (mmc0 fallback, ReSukiSU/BakaSU) & fragments
│   ├── keystore2/                  # Keymaster 3.0 & Android 12 keystore2 compatibility notes
│   ├── lge_res_overlay/            # G7 lge-res RRO source, build guide & APK
│   ├── props/                      # System property sets (common / debug / a12 / a11)
│   ├── selinux/                    # SELinux CIL policy, offline secilc checker & audit helpers
│   ├── vibrator/                   # Vibrator AIDL→HIDL bridge source/binary & immvibed patcher
│   ├── vintf/                      # VINTF compatibility matrix config & patcher
│   └── wifi/                       # service-wifi.jar hotspot compatibility patcher
└── scripts/
    ├── stage1_device/              # Device check & critical partition backup scripts (PowerShell)
    ├── stage2_unpack/              # WSL2 dependency setup & donor KDZ unpacker
    ├── stage3_merge/               # system/product merge, debloat, patch & ext4 packer
    ├── stage4_boot/                # boot patching, kernel build & enforcing image packer
    └── stage5_triage/              # Fastboot flashing, boot log capture & SELinux audit scripts
```

- **Proprietary Binaries**: This repository does not include stock firmware images or closed-source binaries (such as `service-wifi.jar`, `immvibed`, `*.img`, or `*.kdz`). During build, the scripts extract and patch them locally from your donor firmware and stock `vendor` backup.
- **Bundled Prebuilt Helpers**: Three small components built from source in this repo are included and can be rebuilt from their respective docs:
  - `patches/cutout/judyln_cutout_overlay/JudylnCutoutOverlay.apk` (see [`patches/cutout/judyln_cutout_overlay/README.md`](./patches/cutout/judyln_cutout_overlay/README.md))
  - `patches/lge_res_overlay/JudylnLgeResOverlay.apk` (see [`patches/lge_res_overlay/README.md`](./patches/lge_res_overlay/README.md))
  - `patches/vibrator/ux10_vibrator_bridge` (source `ux10_vibrator_bridge.cpp`, build script `build_vibrator_bridge.sh`)

---

## 4. Flashing Prebuilt Release Images

If you download prebuilt images from GitHub Releases, verify their checksums and decompress them before flashing to your target slot.

### 4.1 Verify & Decompress

`system_port.img` in Releases is compressed with `zstd` (split into `.part00`, `.part01`, etc. when larger than GitHub's 2 GiB file limit). Both **BakaSU-rooted** and **non-root** `boot` images are provided—pick one:

```bash
# Linux / WSL2
sha256sum -c SHA256SUMS.txt
# If split into parts, reassemble the .zst archive first:
cat system_port.img.zst.part* > system_port.img.zst
zstd -d system_port.img.zst -o system_port.img
```

```powershell
# Windows PowerShell SHA256 check
Get-FileHash -Algorithm SHA256 .\system_port.img.zst*, .\boot_port_enforcing*.img, .\vbmeta_disabled.img
```

### 4.2 Flash Target Slot (Example: Slot `_b`)

Confirm your device is a bootloader-unlocked `LM-G710VM` (not `G710TM`) running stock Android 10 (`30d` or newer) on the target slot, then flash only these 3 partitions:

```powershell
fastboot flash --disable-verity --disable-verification vbmeta_b vbmeta_disabled.img
fastboot flash boot_b boot_port_enforcing.img
fastboot flash system_b system_port.img
fastboot set_active b
fastboot reboot
```

- **QFIL / EDL 9008 Tip**: If Fastboot is unstable over USB 3.0, switch QFIL storage type to **`ufs` (4096-byte sectors—never `emmc`)**, open **Partition Manager** to read your device's live partition table, then right-click and flash `vbmeta_b`, `boot_b`, and `system_b` by name.
- **Partitions Never to Touch**: `vendor`, `dtbo`, `abl`, `xbl`, `xbl_config`, `tz`, `modem`, `modemst1`, `modemst2`, `fsg`, `fsc`, `ftm`, `laf`, `persist`, `drm`, `OP`, `gpt`.
- **Enabling USB Debugging**: `release` builds disable ADB by default. Once on the home screen, go to **Settings → About phone → Software information**, tap **Build number** 7 times to unlock Developer Options, enable **USB debugging**, and authorize your host PC.

---

## 5. Building from Source

### 5.1 Environment & Required Inputs

- **Host**: Linux, or Windows 10/11 + WSL2 (Ubuntu); `stage1_device` and `stage5_triage` scripts run in Windows PowerShell.
- **Local Input Files** (place under `artifacts/` in the repo root):
  - `artifacts/input/<Velvet_A12_30x>.kdz`: Official LG Velvet 4G (`LM-G910EMW`) Android 12 KDZ firmware
  - `artifacts/input/boot_judyln_4.9.337.img`: Base `judyln` Linux 4.9.337 `boot.img`
  - `artifacts/input/com.android.vndk.v29.apex`: Android 10 VNDK v29 APEX package
  - `artifacts/tools/bin/busybox_arm64`: Statically linked AArch64 `busybox` binary
  - `artifacts/input/vendor_a.img`: Stock LG G7 Android 10 `vendor` backup from your device (auto-discovered if saved under `artifacts/backups/<timestamp>/vendor_a.img` by `backup_critical.ps1`, or passed via `--vendor-img`)
  - `artifacts/input/Via.apk` (optional): Preinstalled as a lightweight browser if present; skipped otherwise

### 5.2 Build Steps (WSL2 / Linux)

```bash
# 1. Install dependencies and unpack the donor KDZ
bash scripts/stage2_unpack/setup_wsl_tools.sh
bash scripts/stage2_unpack/unpack_and_audit.sh --profile a12

# 2. Merge system + product, apply patches, and pack system_port.img
bash scripts/stage3_merge/merge_and_debloat.sh \
    --profile a12 \
    --build-type release \
    --selinux enforcing \
    --vendor-img artifacts/input/vendor_a.img

# 3. Generate vbmeta_disabled.img and patched boot image
bash scripts/stage4_boot/build_or_patch_boot.sh \
    --mode patch \
    --profile a12 \
    --build-type release \
    --selinux enforcing \
    --boot artifacts/input/boot_judyln_4.9.337.img

# 4. (Optional) Swap in a custom 4.9.337 Image.gz and pack boot_port_enforcing.img
bash scripts/stage4_boot/build_enforcing_boot.sh \
    --build-type release \
    --base-boot artifacts/out/boot_port.img \
    --kernel /path/to/Image.gz
```

The scripts automatically validate outputs against `config.env`:
- `artifacts/out/system_port.img`: must be smaller than `4,508,876,800 B` (partition hard cap `4,756,340,736 B`), passing both `e2fsck -fn` and `secilc` compilation
- `artifacts/out/boot_port_enforcing.img`: `<= 67,108,864 B` (64 MiB)
- `artifacts/out/vbmeta_disabled.img`: `4,096 B` (`AVB0`, `flags=3`)

---

## 6. Kernel Source (GPLv2) & Credits

All Linux kernel patches (`patches/kernel/*.patch`), config fragments (`patches/kernel/*.fragment`), and compiled kernel images are licensed under the **GNU General Public License v2.0 (GPLv2)**. All other scripts, C++ bridge source, overlay resources, and documentation are licensed under the [MIT License](./LICENSE).

### 6.1 Kernel Baseline & Patches

- **Kernel Source Baseline**: `https://github.com/LineageOS/android_kernel_lge_sdm845.git` (branch `lineage-22.2`, commit `fd5c4e9f8`)
- **Optional Root Solution**: `Baka-SU/BakaSU` (branch `main`, commit `591cb528`; skip for a non-root kernel)
- **Repository Kernel Patches**:
  - `patches/kernel/0001-mmc-sd-uhs-fallback.patch`: Progressive `mmc0` microSD fallback (`UHS-I → 3.3V HS 4-bit → 3.3V HS 1-bit → 25MHz DS 1-bit`)
  - `patches/kernel/judyln_ux10_debug.fragment`: Android 12 cgroup, BPF, pstore, and SELinux Kconfig options
  - `patches/kernel/judyln_resukisu_4.9.337.patch` & `judyln_resukisu.fragment`: ReSukiSU / BakaSU 4.9.337 integration patch & config (root builds only)

### 6.2 Building the Kernel (WSL2 / Linux)

```bash
git clone --branch lineage-22.2 https://github.com/LineageOS/android_kernel_lge_sdm845.git kernel_sdm845
cd kernel_sdm845
git checkout fd5c4e9f8

# Apply the microSD fallback patch
git apply /path/to/LGUXa12-on-LGG7/patches/kernel/0001-mmc-sd-uhs-fallback.patch
# For BakaSU root builds, integrate Baka-SU/BakaSU @ 591cb528 and apply judyln_resukisu_4.9.337.patch here

mkdir -p out
make O=out ARCH=arm64 CC=clang CLANG_TRIPLE=aarch64-linux-gnu- \
    CROSS_COMPILE=aarch64-linux-gnu- CROSS_COMPILE_ARM32=arm-linux-gnueabi- \
    lineageos_judyln_defconfig

ARCH=arm64 scripts/kconfig/merge_config.sh -m -O out out/.config \
    /path/to/LGUXa12-on-LGG7/patches/kernel/judyln_ux10_debug.fragment
# For BakaSU root builds, also merge judyln_resukisu.fragment

make O=out ARCH=arm64 CC=clang CLANG_TRIPLE=aarch64-linux-gnu- \
    CROSS_COMPILE=aarch64-linux-gnu- CROSS_COMPILE_ARM32=arm-linux-gnueabi- \
    olddefconfig

make -j"$(nproc)" O=out ARCH=arm64 CC=clang CLANG_TRIPLE=aarch64-linux-gnu- \
    CROSS_COMPILE=aarch64-linux-gnu- CROSS_COMPILE_ARM32=arm-linux-gnueabi- \
    Image.gz
```

Pack the resulting `out/arch/arm64/boot/Image.gz` into `boot_port_enforcing.img` using `build_enforcing_boot.sh` above.

### 6.3 Credits & Trademarks

- Thanks to LineageOS, Baka-SU/BakaSU, Magisk (`magiskboot`), `kdztools`, `lpunpack_and_lpmake`, the SELinux Project (`secilc`), `e2fsprogs`, `erofs-utils`, and LLVM/Clang.
- `LG`, `LG G7 ThinQ`, `LG Velvet`, and `LG UX` are registered trademarks of LG Electronics; `Qualcomm` and `Snapdragon` are registered trademarks of Qualcomm; `Android` is a registered trademark of Google LLC. This is an unofficial enthusiast project unaffiliated with any of the above companies and does not distribute proprietary firmware.
