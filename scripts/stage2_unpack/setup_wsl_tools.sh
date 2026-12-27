#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
CONFIG_FILE="${REPO_ROOT}/config.env"

if [[ ! -f "${CONFIG_FILE}" ]]; then
    echo "[ERROR] Missing config.env at ${CONFIG_FILE}" >&2
    exit 1
fi
# shellcheck source=/dev/null
source "${CONFIG_FILE}"

resolve_path() {
    local p="$1"
    if [[ "${p}" = /* ]]; then
        printf '%s\n' "${p}"
    else
        printf '%s/%s\n' "${REPO_ROOT}" "${p}"
    fi
}

ABS_TOOLS_DIR="$(resolve_path "${TOOLS_DIR:-artifacts/tools}")"
ABS_TOOLS_BIN="${ABS_TOOLS_DIR}/bin"
ABS_KDZTOOLS_DIR="${ABS_TOOLS_DIR}/kdztools"
ABS_LPUNPACK_DIR="${ABS_TOOLS_DIR}/lpunpack_and_lpmake"
ABS_VENV_DIR="${ABS_TOOLS_DIR}/venv"
ENV_FILE="${ABS_TOOLS_DIR}/env.sh"

CHECK_ONLY=0
DRY_RUN=0
SKIP_APT=0
SKIP_MAGISKBOOT=0

usage() {
    cat <<EOF
Usage: $(basename "$0") [options]

Idempotently installs/fetches open-source WSL2 Ubuntu tools required by stages 2, 3, and 4.
Reads paths from config.env (${CONFIG_FILE}).

Options:
  --check-only        Check tool availability without modifying the system
  --dry-run           Show planned commands without installing or downloading
  --skip-apt          Skip apt-get package installation
  --skip-magiskboot   Skip downloading/extracting magiskboot
  -h, --help          Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --check-only)
            CHECK_ONLY=1
            shift
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        --skip-apt)
            SKIP_APT=1
            shift
            ;;
        --skip-magiskboot)
            SKIP_MAGISKBOOT=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "[ERROR] Unknown argument: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

log() {
    printf '[setup_wsl_tools] %s\n' "$*"
}

warn() {
    printf '[setup_wsl_tools][WARN] %s\n' "$*" >&2
}

run_cmd() {
    if [[ "${DRY_RUN}" -eq 1 ]]; then
        printf '[DRY-RUN] %s\n' "$*"
        return 0
    fi
    "$@"
}

SUDO=""
if [[ "$(id -u)" -ne 0 ]]; then
    if command -v sudo >/dev/null 2>&1; then
        SUDO="sudo"
    else
        warn "Not running as root and sudo not found; apt-get may fail."
    fi
fi

# Candidate resolution for Ubuntu 26.04 package name differences
apt_pkg_available() {
    local pkg="$1"
    local cand
    cand="$(apt-cache policy "${pkg}" 2>/dev/null | awk '/Candidate:/ {print $2; exit}')"
    [[ -n "${cand}" && "${cand}" != "(none)" ]]
}

check_tools() {
    local missing=0
    local -a core_cmds=(
        python3 git mke2fs e2fsck dumpe2fs resize2fs debugfs
        simg2img zstd unzip bc rsync jq curl file getfattr bsdtar secilc
    )

    log "Checking tool availability (TOOLS_DIR=${ABS_TOOLS_DIR})..."
    for cmd in "${core_cmds[@]}"; do
        if command -v "${cmd}" >/dev/null 2>&1; then
            printf '  [OK]      %-18s -> %s\n' "${cmd}" "$(command -v "${cmd}")"
        else
            printf '  [MISSING] %-18s\n' "${cmd}"
            missing=1
        fi
    done

    # Optional / fallback-capable system commands
    for cmd in 7z abootimg fsck.erofs dump.erofs dump.f2fs img2simg e2fsdroid; do
        if command -v "${cmd}" >/dev/null 2>&1; then
            printf '  [OK]      %-18s -> %s\n' "${cmd}" "$(command -v "${cmd}")"
        else
            printf '  [OPT-ABS] %-18s\n' "${cmd}"
        fi
    done

    # kdztools
    if [[ -f "${ABS_KDZTOOLS_DIR}/unkdz.py" && -f "${ABS_KDZTOOLS_DIR}/undz.py" ]]; then
        printf '  [OK]      %-18s -> %s\n' "kdztools" "${ABS_KDZTOOLS_DIR}"
    else
        printf '  [MISSING] %-18s (expected %s)\n' "kdztools" "${ABS_KDZTOOLS_DIR}"
        missing=1
    fi

    # lpunpack
    if [[ -x "${ABS_TOOLS_BIN}/lpunpack" ]]; then
        printf '  [OK]      %-18s -> %s\n' "lpunpack" "${ABS_TOOLS_BIN}/lpunpack"
    elif command -v lpunpack >/dev/null 2>&1; then
        printf '  [OK]      %-18s -> %s\n' "lpunpack" "$(command -v lpunpack)"
    else
        printf '  [MISSING] %-18s (expected %s/lpunpack)\n' "lpunpack" "${ABS_TOOLS_BIN}"
        missing=1
    fi

    # magiskboot
    if [[ -x "${ABS_TOOLS_BIN}/magiskboot" ]]; then
        printf '  [OK]      %-18s -> %s\n' "magiskboot" "${ABS_TOOLS_BIN}/magiskboot"
    elif command -v magiskboot >/dev/null 2>&1; then
        printf '  [OK]      %-18s -> %s\n' "magiskboot" "$(command -v magiskboot)"
    else
        printf '  [MISSING] %-18s (expected %s/magiskboot)\n' "magiskboot" "${ABS_TOOLS_BIN}"
        missing=1
    fi

    # env.sh
    if [[ -f "${ENV_FILE}" ]]; then
        printf '  [OK]      %-18s -> %s\n' "env.sh" "${ENV_FILE}"
    else
        printf '  [MISSING] %-18s (expected %s)\n' "env.sh" "${ENV_FILE}"
        missing=1
    fi

    return "${missing}"
}

if [[ "${CHECK_ONLY}" -eq 1 ]]; then
    if check_tools; then
        log "All required tools are installed."
        exit 0
    else
        warn "Some required tools are missing."
        exit 1
    fi
fi

run_cmd mkdir -p "${ABS_TOOLS_DIR}" "${ABS_TOOLS_BIN}"

# 1. Install apt packages with graceful Ubuntu 26.04 fallbacks
if [[ "${SKIP_APT}" -eq 0 ]]; then
    log "Updating apt metadata..."
    if [[ "${DRY_RUN}" -eq 1 ]]; then
        printf '[DRY-RUN] %s apt-get update -y\n' "${SUDO}"
    else
        ${SUDO} apt-get update -y
    fi

    # Entries may use "primary|fallback1|fallback2" syntax
    APT_SPECS=(
        "python3"
        "python3-pip"
        "python3-venv"
        "git"
        "e2fsprogs"
        "android-sdk-libsparse-utils"
        "abootimg"
        "zstd"
        "unzip"
        "p7zip-full|7zip"
        "bc"
        "rsync"
        "jq"
        "curl"
        "ca-certificates"
        "build-essential"
        "cmake"
        "libzstd-dev"
        "zlib1g-dev"
        "file"
        "attr"
        "secilc"
        "libarchive-tools"
        "erofs-utils"
        "android-sdk-ext4-utils"
        "libgtest-dev"
        "clang"
    )

    TO_INSTALL=()
    SKIPPED_PKGS=()
    for spec in "${APT_SPECS[@]}"; do
        IFS='|' read -r -a candidates <<< "${spec}"
        chosen=""
        for pkg in "${candidates[@]}"; do
            if apt_pkg_available "${pkg}"; then
                chosen="${pkg}"
                break
            fi
        done
        if [[ -n "${chosen}" ]]; then
            TO_INSTALL+=("${chosen}")
        else
            SKIPPED_PKGS+=("${spec}")
        fi
    done

    if [[ "${#SKIPPED_PKGS[@]}" -gt 0 ]]; then
        warn "Unavailable apt packages on this Ubuntu release (skipping gracefully): ${SKIPPED_PKGS[*]}"
    fi

    if [[ "${#TO_INSTALL[@]}" -gt 0 ]]; then
        log "Installing apt packages: ${TO_INSTALL[*]}"
        if [[ "${DRY_RUN}" -eq 1 ]]; then
            printf '[DRY-RUN] %s env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends %s\n' "${SUDO}" "${TO_INSTALL[*]}"
        else
            ${SUDO} env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${TO_INSTALL[@]}"
        fi
    fi
else
    log "Skipping apt-get (--skip-apt)."
fi

# 2. Clone/update kdztools and configure Python venv
if [[ -d "${ABS_KDZTOOLS_DIR}/.git" ]]; then
    log "Updating kdztools in ${ABS_KDZTOOLS_DIR}..."
    run_cmd git -C "${ABS_KDZTOOLS_DIR}" fetch --depth 1 origin || warn "Failed to fetch kdztools updates; keeping existing checkout."
    if [[ "${DRY_RUN}" -eq 0 ]]; then
        git -C "${ABS_KDZTOOLS_DIR}" pull --ff-only || warn "kdztools pull skipped (local changes or detached HEAD)."
    fi
else
    log "Cloning steadfasterX/kdztools into ${ABS_KDZTOOLS_DIR}..."
    run_cmd git clone --depth 1 https://github.com/steadfasterX/kdztools.git "${ABS_KDZTOOLS_DIR}"
fi

if [[ ! -d "${ABS_VENV_DIR}" ]]; then
    log "Creating Python venv at ${ABS_VENV_DIR}..."
    run_cmd python3 -m venv "${ABS_VENV_DIR}"
fi

KDZ_PYTHON="${ABS_VENV_DIR}/bin/python3"
if [[ "${DRY_RUN}" -eq 1 ]]; then
    printf '[DRY-RUN] %s -m pip install --upgrade pip zstandard\n' "${KDZ_PYTHON}"
else
    if ! "${KDZ_PYTHON}" -m pip install --quiet --upgrade pip zstandard; then
        warn "pip install zstandard failed (offline or proxy); continuing with stdlib."
    fi
    if [[ -f "${ABS_KDZTOOLS_DIR}/requirements.txt" ]]; then
        "${KDZ_PYTHON}" -m pip install --quiet -r "${ABS_KDZTOOLS_DIR}/requirements.txt" || warn "Some kdztools requirements failed to install."
    fi
fi

# Wrapper scripts for unkdz / undz
write_wrapper() {
    local target="$1"
    local content="$2"
    if [[ "${DRY_RUN}" -eq 1 ]]; then
        printf '[DRY-RUN] write %s\n' "${target}"
        return 0
    fi
    printf '%s\n' "${content}" > "${target}"
    chmod +x "${target}"
}

write_wrapper "${ABS_TOOLS_BIN}/unkdz" "#!/usr/bin/env bash
set -euo pipefail
exec \"${KDZ_PYTHON}\" \"${ABS_KDZTOOLS_DIR}/unkdz.py\" \"\$@\""

write_wrapper "${ABS_TOOLS_BIN}/undz" "#!/usr/bin/env bash
set -euo pipefail
exec \"${KDZ_PYTHON}\" \"${ABS_KDZTOOLS_DIR}/undz.py\" \"\$@\""

# 3. Clone/build lpunpack (and lpmake if supported)
LPUNPACK_EXISTING=""
if [[ -x "${ABS_TOOLS_BIN}/lpunpack" ]]; then
    LPUNPACK_EXISTING="${ABS_TOOLS_BIN}/lpunpack"
elif command -v lpunpack >/dev/null 2>&1; then
    LPUNPACK_EXISTING="$(command -v lpunpack)"
fi

if [[ -n "${LPUNPACK_EXISTING}" ]]; then
    log "lpunpack already available at ${LPUNPACK_EXISTING}"
    if [[ "${LPUNPACK_EXISTING}" != "${ABS_TOOLS_BIN}/lpunpack" ]]; then
        run_cmd ln -sf "${LPUNPACK_EXISTING}" "${ABS_TOOLS_BIN}/lpunpack"
    fi
else
    if [[ -d "${ABS_LPUNPACK_DIR}/.git" ]]; then
        log "Updating lpunpack_and_lpmake in ${ABS_LPUNPACK_DIR}..."
        run_cmd git -C "${ABS_LPUNPACK_DIR}" pull --ff-only || warn "lpunpack_and_lpmake pull skipped."
    else
        log "Cloning LonelyFool/lpunpack_and_lpmake into ${ABS_LPUNPACK_DIR}..."
        run_cmd git clone --depth 1 https://github.com/LonelyFool/lpunpack_and_lpmake.git "${ABS_LPUNPACK_DIR}"
    fi

    if [[ "${DRY_RUN}" -eq 1 ]]; then
        printf '[DRY-RUN] build lpunpack inside %s\n' "${ABS_LPUNPACK_DIR}"
    else
        BUILT_LPUNPACK=""
        if [[ -f "${ABS_LPUNPACK_DIR}/make.sh" ]]; then
            log "Building lpunpack_and_lpmake via make.sh..."
            if (cd "${ABS_LPUNPACK_DIR}" && bash make.sh); then
                BUILT_LPUNPACK="$(find "${ABS_LPUNPACK_DIR}" -type f -name 'lpunpack' -executable | head -n 1 || true)"
            else
                warn "make.sh failed; attempting standalone GCC/G++ fallback check."
            fi
        fi

        if [[ -z "${BUILT_LPUNPACK}" && -f "${ABS_LPUNPACK_DIR}/CMakeLists.txt" ]]; then
            log "Attempting CMake build of lpunpack_and_lpmake..."
            mkdir -p "${ABS_LPUNPACK_DIR}/build"
            if (cd "${ABS_LPUNPACK_DIR}/build" && cmake .. && make -j"$(nproc)"); then
                BUILT_LPUNPACK="$(find "${ABS_LPUNPACK_DIR}/build" -type f -name 'lpunpack' -executable | head -n 1 || true)"
            fi
        fi

        if [[ -z "${BUILT_LPUNPACK}" ]]; then
            warn "Building LonelyFool/lpunpack_and_lpmake did not produce lpunpack."
            warn "Trying fallback Python implementation (unix3dgforce/lpunpack) if reachable..."
            LP_PY_DIR="${ABS_TOOLS_DIR}/lpunpack_py"
            if [[ ! -d "${LP_PY_DIR}/.git" ]]; then
                git clone --depth 1 https://github.com/unix3dgforce/lpunpack.git "${LP_PY_DIR}" || warn "Fallback clone failed."
            fi
            if [[ -f "${LP_PY_DIR}/lpunpack.py" ]]; then
                write_wrapper "${ABS_TOOLS_BIN}/lpunpack" "#!/usr/bin/env bash
set -euo pipefail
exec \"${KDZ_PYTHON}\" \"${LP_PY_DIR}/lpunpack.py\" \"\$@\""
                BUILT_LPUNPACK="${ABS_TOOLS_BIN}/lpunpack"
            else
                warn "No lpunpack binary built. Install a prebuilt Linux x86_64 lpunpack into ${ABS_TOOLS_BIN}/lpunpack manually."
            fi
        else
            if [[ "${BUILT_LPUNPACK}" != "${ABS_TOOLS_BIN}/lpunpack" ]]; then
                cp -f "${BUILT_LPUNPACK}" "${ABS_TOOLS_BIN}/lpunpack"
                chmod +x "${ABS_TOOLS_BIN}/lpunpack"
            fi
            BUILT_LPMAKE="$(find "${ABS_LPUNPACK_DIR}" -type f -name 'lpmake' -executable | head -n 1 || true)"
            if [[ -n "${BUILT_LPMAKE}" ]]; then
                cp -f "${BUILT_LPMAKE}" "${ABS_TOOLS_BIN}/lpmake"
                chmod +x "${ABS_TOOLS_BIN}/lpmake"
            fi
            log "Installed lpunpack to ${ABS_TOOLS_BIN}/lpunpack"
        fi
    fi
fi

# 4. Download/extract magiskboot from official Magisk release APK
if [[ "${SKIP_MAGISKBOOT}" -eq 0 ]]; then
    if [[ -x "${ABS_TOOLS_BIN}/magiskboot" ]]; then
        log "magiskboot already present at ${ABS_TOOLS_BIN}/magiskboot"
    elif [[ "${DRY_RUN}" -eq 1 ]]; then
        printf '[DRY-RUN] fetch latest topjohnwu/Magisk APK and extract lib/x86_64/libmagiskboot.so -> %s/magiskboot\n' "${ABS_TOOLS_BIN}"
    else
        log "Fetching latest Magisk release metadata from GitHub..."
        TMP_MB_DIR="$(mktemp -d)"
        trap 'rm -rf "${TMP_MB_DIR}"' EXIT
        MAGISK_API_JSON="${TMP_MB_DIR}/release.json"
        if curl -fsSL --retry 3 --connect-timeout 15 \
            -H "Accept: application/vnd.github+json" \
            "https://api.github.com/repos/topjohnwu/Magisk/releases/latest" \
            -o "${MAGISK_API_JSON}"; then
            MAGISK_APK_URL="$(jq -r '.assets[] | select(.name | test("^Magisk-v.*\\.apk$")) | .browser_download_url' "${MAGISK_API_JSON}" | head -n 1)"
            if [[ -n "${MAGISK_APK_URL}" && "${MAGISK_APK_URL}" != "null" ]]; then
                log "Downloading ${MAGISK_APK_URL}..."
                if curl -fsSL --retry 3 --connect-timeout 20 "${MAGISK_APK_URL}" -o "${TMP_MB_DIR}/Magisk.apk"; then
                    if unzip -q -j "${TMP_MB_DIR}/Magisk.apk" "lib/x86_64/libmagiskboot.so" -d "${TMP_MB_DIR}"; then
                        mv -f "${TMP_MB_DIR}/libmagiskboot.so" "${ABS_TOOLS_BIN}/magiskboot"
                        chmod +x "${ABS_TOOLS_BIN}/magiskboot"
                        log "Extracted magiskboot to ${ABS_TOOLS_BIN}/magiskboot"
                    else
                        warn "Could not find lib/x86_64/libmagiskboot.so inside Magisk APK."
                    fi
                else
                    warn "Failed to download Magisk APK. Place x86_64 magiskboot at ${ABS_TOOLS_BIN}/magiskboot manually."
                fi
            else
                warn "Could not locate Magisk APK URL in GitHub release JSON."
            fi
        else
            warn "GitHub API unreachable or rate-limited; place x86_64 magiskboot at ${ABS_TOOLS_BIN}/magiskboot manually."
        fi
        rm -rf "${TMP_MB_DIR}"
        trap - EXIT
    fi
else
    log "Skipping magiskboot (--skip-magiskboot)."
fi

# 5. Symlink convenient host tools into bin/ if present
for tool in simg2img img2simg abootimg fsck.erofs dump.erofs dump.f2fs e2fsdroid; do
    if command -v "${tool}" >/dev/null 2>&1; then
        run_cmd ln -sf "$(command -v "${tool}")" "${ABS_TOOLS_BIN}/${tool}"
    fi
done

# 6. Write env.sh for stages 2, 3, and 4
ENV_CONTENT="$(cat <<EOF
# Generated by scripts/stage2_unpack/setup_wsl_tools.sh
# Source this file in stages 2, 3, and 4 to expose unpacked/built tools.
export TOOLS_DIR="${ABS_TOOLS_DIR}"
export TOOLS_BIN_DIR="${ABS_TOOLS_BIN}"
export KDZTOOLS_DIR="${ABS_KDZTOOLS_DIR}"
export LPUNPACK_DIR="${ABS_LPUNPACK_DIR}"
export KDZ_PYTHON="${KDZ_PYTHON}"
export UNKDZ_BIN="${ABS_TOOLS_BIN}/unkdz"
export UNDZ_BIN="${ABS_TOOLS_BIN}/undz"
export LPUNPACK_BIN="${ABS_TOOLS_BIN}/lpunpack"
export MAGISKBOOT_BIN="${ABS_TOOLS_BIN}/magiskboot"
export SIMG2IMG_BIN="\$(command -v simg2img || echo "${ABS_TOOLS_BIN}/simg2img")"
export IMG2SIMG_BIN="\$(command -v img2simg || echo "${ABS_TOOLS_BIN}/img2simg")"
case ":\${PATH}:" in
    *":${ABS_TOOLS_BIN}:"*) ;;
    *) export PATH="${ABS_TOOLS_BIN}:\${PATH}" ;;
esac
EOF
)"
if [[ "${DRY_RUN}" -eq 1 ]]; then
    printf '[DRY-RUN] write %s\n' "${ENV_FILE}"
else
    printf '%s\n' "${ENV_CONTENT}" > "${ENV_FILE}"
    chmod +x "${ENV_FILE}"
    log "Wrote tool environment script to ${ENV_FILE}"
fi

# 7. Final check summary
if [[ "${DRY_RUN}" -eq 0 ]]; then
    check_tools || warn "Setup completed with one or more missing tools; inspect output above."
else
    log "Dry-run complete. No changes made."
fi
