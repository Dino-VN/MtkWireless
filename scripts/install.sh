#!/usr/bin/env bash
#
# MtkWireless Interactive Installer / Updater CLI for OpenCore (macOS x86_64)
#
# One-line usage (fetches prebuilt .kext bundles from GitHub Releases):
#   curl -fsSL https://raw.githubusercontent.com/Dino-VN/MtkWireless/main/scripts/install.sh | bash
#   sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/Dino-VN/MtkWireless/main/scripts/install.sh)"
#
# Detects MediaTek MT7921/MT7922 Wi-Fi and USB Bluetooth hardware, finds or
# lets you pick the OpenCore EFI partition, removes conflicting Wi-Fi/BT kexts
# (Intel itlwm/IntelBluetooth, Broadcom BrcmPatchRAM, SimpleMtk*), installs or
# updates MtkWirelessWifi.kext / MtkWirelessBT.kext (+ Lilu & BlueToolFixup
# when missing), updates config.plist (Kernel -> Add and Bluetooth NVRAM keys),
# and prints which features work on your macOS build. Everything modified is
# backed up to ~/Desktop/MtkWireless-backup-<date>/ first.
#
# Uses only built-in macOS tools (bash, curl, unzip, diskutil, nvram,
# osascript JXA, PlistBuddy, plutil) — no Python or Xcode required.
#
# Options:
#   --dry-run         show what would change without modifying EFI or config.plist
#   --yes, -y         apply changes without asking for confirmation
#   --force           reinstall even if the EFI already has the latest version
#   --efi DIR         EFI root to use (the folder that contains EFI/OC)
#   --oc-dir DIR      OpenCore directory directly (e.g. /Volumes/EFI/EFI/OC)
#   --kexts DIR       use MtkWireless*.kext from DIR instead of downloading
#   --version TAG     install a specific release tag (e.g. v1.1.3) instead of latest
#   --status          show live kext, self-test, Bluetooth and Wi-Fi status and exit
#   --uninstall       uninstall MtkWireless kexts from OpenCore EFI
#   -h, --help        show help
#
set -euo pipefail

REPO="${MTKWIRELESS_REPO:-Dino-VN/MtkWireless}"
API_BASE="https://api.github.com/repos/${REPO}"
PB="/usr/libexec/PlistBuddy"

DRY_RUN=0
ASSUME_YES=0
FORCE=0
PRESET_OC_DIR=""
KEXT_SRC=""
TAG=""
ACTION=""
EXPLICIT_NON_MENU=0

# ---- ANSI Styling ----
if [[ -t 1 ]] || [[ -w /dev/tty ]]; then
    BOLD=$'\033[1m'
    DIM=$'\033[2m'
    RED=$'\033[31m'
    GREEN=$'\033[32m'
    YELLOW=$'\033[33m'
    CYAN=$'\033[36m'
    RESET=$'\033[0m'
else
    BOLD="" DIM="" RED="" GREEN="" YELLOW="" CYAN="" RESET=""
fi

info() { printf '%s==>%s %s\n'   "$BOLD$CYAN" "$RESET" "$*"; }
ok()   { printf '  %s✓%s %s\n'   "$GREEN"     "$RESET" "$*"; }
warn() { printf '  %s!%s %s\n'   "$YELLOW"    "$RESET" "$*"; }
err()  { printf '%serror:%s %s\n' "$RED"      "$RESET" "$*" >&2; }

# ---- Cleanup State ----
TMP_DIR=""
MOUNTED_EFI_DEVS=()

ensure_tmp_dir() {
    if [[ -z "$TMP_DIR" || ! -d "$TMP_DIR" ]]; then
        TMP_DIR="$(mktemp -d /tmp/mtkwireless.XXXXXX)"
    fi
}

cleanup() {
    local dev
    for dev in ${MOUNTED_EFI_DEVS[@]+"${MOUNTED_EFI_DEVS[@]}"}; do
        info "Unmounting EFI (/dev/${dev})..."
        diskutil unmount "$dev" >/dev/null 2>&1 || \
            sudo -n diskutil unmount "$dev" >/dev/null 2>&1 || \
            sudo diskutil unmount "$dev" >/dev/null 2>&1 || true
    done
    MOUNTED_EFI_DEVS=()
    if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT

# ---- TTY-Safe Prompting (works with `curl ... | bash`) ----
has_tty() {
    [[ -t 0 ]] || [[ -r /dev/tty ]]
}

prompt_read() {
    local __var="$1"
    local __msg="$2"
    local __def="${3:-}"
    local __ans=""
    if [[ -t 0 ]]; then
        read -r -p "$__msg" __ans || true
    elif [[ -r /dev/tty ]]; then
        read -r -p "$__msg" __ans </dev/tty || true
    else
        __ans="$__def"
    fi
    [[ -z "$__ans" ]] && __ans="$__def"
    printf -v "$__var" '%s' "$__ans"
}

prompt_yn() {
    local msg="$1"
    local def="${2:-n}"
    if (( ASSUME_YES == 1 )); then
        return 0
    fi
    local hint="[y/N]"
    [[ "$def" == "y" ]] && hint="[Y/n]"
    local ans=""
    prompt_read ans "${msg} ${hint} " "$def"
    case "$ans" in
        [yY]|[yY][eE][sS]|[cC]) return 0 ;;
        *) return 1 ;;
    esac
}

require_tools() {
    local missing=()
    local cmd
    for cmd in curl unzip diskutil osascript plutil; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done
    [[ -x "$PB" ]] || missing+=("PlistBuddy")
    if (( ${#missing[@]} > 0 )); then
        err "Missing required macOS tool(s): ${missing[*]}"
        exit 1
    fi
}

# ---- Privilege Helpers ----
EFI_USE_SUDO=0

detect_efi_sudo() {
    local oc_dir="$1"
    local cfg="${oc_dir}/config.plist"
    if [[ "$(id -u)" == "0" ]]; then
        EFI_USE_SUDO=0
    elif [[ -w "$oc_dir" && ( ! -e "$cfg" || -w "$cfg" ) && ( ! -d "${oc_dir}/Kexts" || -w "${oc_dir}/Kexts" ) ]]; then
        EFI_USE_SUDO=0
    else
        EFI_USE_SUDO=1
    fi
}

run_efi() {
    if (( EFI_USE_SUDO == 1 )); then
        sudo "$@"
    else
        "$@"
    fi
}

# Move a kext bundle out of EFI/OC/Kexts into user-owned backup dir safely.
backup_and_remove_kext() {
    local src="$1"
    local backup_kexts="$2"
    local name
    name="$(basename "$src")"
    rm -rf "${backup_kexts}/${name}"
    if (( EFI_USE_SUDO == 1 )); then
        cp -R "$src" "${backup_kexts}/${name}" 2>/dev/null || {
            sudo cp -R "$src" "${backup_kexts}/${name}"
            sudo chown -R "$(id -un):$(id -gn)" "${backup_kexts}/${name}" 2>/dev/null || true
        }
        sudo rm -rf "$src"
    else
        mv "$src" "${backup_kexts}/${name}"
    fi
}

make_backup_dir() {
    local real_home="$HOME"
    if [[ -n "${SUDO_USER:-}" ]]; then
        real_home="$(eval echo "~${SUDO_USER}")"
    fi
    local bdir="${real_home}/Desktop/MtkWireless-backup-$(date +%Y%m%d-%H%M%S)"
    mkdir -p "${bdir}/Kexts"
    echo "$bdir"
}

fix_backup_owner() {
    local bdir="$1"
    if [[ "$(id -u)" == "0" && -n "${SUDO_USER:-}" ]]; then
        local grp
        grp="$(id -gn "$SUDO_USER" 2>/dev/null || echo staff)"
        chown -R "${SUDO_USER}:${grp}" "$bdir" 2>/dev/null || true
    fi
}

# ---- Version & Kext Helpers ----
loaded_kext_version() {
    local bid="$1"
    local line=""
    if command -v kmutil >/dev/null 2>&1; then
        line="$(kmutil showloaded --list-only 2>/dev/null | grep -F "$bid" | head -n 1 || true)"
    else
        line="$(kextstat -b "$bid" 2>/dev/null | grep -F "$bid" | head -n 1 || true)"
    fi
    if [[ -n "$line" ]]; then
        printf '%s\n' "$line" | sed -n 's/.*(\([^)]*\)).*/\1/p'
    fi
}

kver() {
    local kpath="$1"
    if [[ -f "${kpath}/Contents/Info.plist" ]]; then
        "$PB" -c 'Print :CFBundleVersion' "${kpath}/Contents/Info.plist" 2>/dev/null || \
        "$PB" -c 'Print :CFBundleShortVersionString' "${kpath}/Contents/Info.plist" 2>/dev/null || true
    fi
}

vlt() {
    # Returns 0 if version $1 < $2
    [[ -z "$1" || -z "$2" ]] && return 1
    [[ "$1" == "$2" ]] && return 1
    [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -t. -k1,1n -k2,2n -k3,3n -k4,4n | head -n 1)" == "$1" ]]
}

# ---- System & Hardware Detection ----
BUILD=""
PRODUCT=""
DARWIN_VER=""
KMAJOR=""
HW_MODEL=""
WIFI_ID=""
WIFI_NAME=""
BT_ID=""
USB_DEVICES=""

# Known MT7921 / MT7922 USB Bluetooth IDs (mirrors kext/BT/Info.plist).
# Also refreshed dynamically from MtkWirelessBT.kext/Contents/Info.plist once downloaded.
KNOWN_BT_IDS="0489:e0c8 0489:e0cd 0489:e0d8 0489:e0d9 0489:e0e0 0489:e0e2 0489:e0e4 0489:e0f1 0489:e0f2 0489:e0f5 0489:e0f6 0489:e102 0489:e11d 0489:e152 0489:e153 0489:e170 0489:e174 \
04ca:3802 04ca:3804 04ca:3807 04ca:38e4 \
0e8d:0608 0e8d:0616 0e8d:223c \
13d3:3563 13d3:3564 13d3:3567 13d3:3568 13d3:3576 13d3:3578 13d3:3583 13d3:3584 13d3:3585 13d3:3605 13d3:3606 13d3:3607 13d3:3610 13d3:3614 13d3:3615 13d3:3633 \
35f5:7922"

detect_system() {
    BUILD="$(sw_vers -buildVersion 2>/dev/null || echo 'Unknown')"
    PRODUCT="$(sw_vers -productVersion 2>/dev/null || echo 'Unknown')"
    DARWIN_VER="$(uname -r 2>/dev/null || echo '0.0.0')"
    KMAJOR="${DARWIN_VER%%.*}"
    HW_MODEL="$(sysctl -n hw.model 2>/dev/null || echo 'Unknown')"
}

detect_hardware() {
    WIFI_ID=""
    WIFI_NAME=""
    local dev
    while IFS= read -r dev; do
        case "$dev" in
            7961) WIFI_ID="14c3:7961"; WIFI_NAME="MT7921" ;;
            0608) WIFI_ID="14c3:0608"; WIFI_NAME="MT7921K (RZ608)" ;;
            7922) WIFI_ID="14c3:7922"; WIFI_NAME="MT7922" ;;
            0616) WIFI_ID="14c3:0616"; WIFI_NAME="MT7922 (RZ616)" ;;
        esac
    done < <(ioreg -r -c IOPCIDevice -l -w0 2>/dev/null | LC_ALL=C awk '
        /"vendor-id" = </ { v = substr($0, index($0, "<") + 1, 4) }
        /"device-id" = </ { d = substr($0, index($0, "<") + 1, 4) }
        /^[ |]*}$/ { if (v == "c314") print substr(d, 3, 2) substr(d, 1, 2); v = ""; d = "" }')

    USB_DEVICES="$(ioreg -p IOUSB -l -w0 2>/dev/null | LC_ALL=C awk '
        /"idVendor" = / { v = $NF }
        /"idProduct" = / { p = $NF }
        /"bDeviceClass" = / { c = $NF }
        /"bDeviceSubClass" = / { sc = $NF }
        /"bDeviceProtocol" = / { pr = $NF }
        /^[ |]*}$/ {
            if (v != "" && p != "") printf "%04x:%04x %s/%s/%s\n", v, p, c, sc, pr;
            v = ""; p = ""; c = ""; sc = ""; pr = ""
        }' | sort -u || true)"

    BT_ID=""
    local line id cls
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        id="${line%% *}"
        cls="${line#* }"
        case " $KNOWN_BT_IDS " in
            *" $id "*) BT_ID="$id"; break ;;
        esac
        # Generic MediaTek USB Bluetooth personality (vendor 0e8d, class 224/1/1)
        if [[ "$id" == 0e8d:* && "$cls" == "224/1/1" ]]; then
            BT_ID="$id"
            break
        fi
    done <<< "$USB_DEVICES"
}

refresh_bt_hardware_from_kext() {
    local plist="$1"
    [[ -f "$plist" ]] || return 0
    local bt_match=""
    bt_match="$(osascript -l JavaScript - "$plist" << 'JXA' 2>/dev/null || true
ObjC.import('Foundation');
function run(argv) {
  const d = ObjC.deepUnwrap($.NSDictionary.dictionaryWithContentsOfFile(argv[0]));
  const out = [];
  for (const k in d.IOKitPersonalities || {}) {
    const p = d.IOKitPersonalities[k];
    if (p.idVendor !== undefined && p.idProduct !== undefined) {
      out.push(('000' + p.idVendor.toString(16)).slice(-4) + ':' + ('000' + p.idProduct.toString(16)).slice(-4));
    } else if (p.idVendor !== undefined && p.bDeviceClass !== undefined) {
      out.push('CLASS:' + ('000' + p.idVendor.toString(16)).slice(-4) + ':' + p.bDeviceClass + '/' + (p.bDeviceSubClass || 0) + '/' + (p.bDeviceProtocol || 0));
    }
  }
  return out.join('\n');
}
JXA
)"
    [[ -z "$bt_match" ]] && return 0

    local found="" line id cls vend
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        id="${line%% *}"
        cls="${line#* }"
        vend="${id%%:*}"
        if printf '%s\n' "$bt_match" | grep -qx "$id"; then
            found="$id"
            break
        fi
        if printf '%s\n' "$bt_match" | grep -qx "CLASS:${vend}:${cls}"; then
            found="$id"
            break
        fi
    done <<< "$USB_DEVICES"
    if [[ -n "$found" ]]; then
        BT_ID="$found"
    fi
}

# ---- Banner & Live Status ----
loaded_conflicts() {
    local raw=""
    if command -v kmutil >/dev/null 2>&1; then
        raw="$(kmutil showloaded --list-only 2>/dev/null || true)"
    else
        raw="$(kextstat 2>/dev/null || true)"
    fi
    printf '%s\n' "$raw" | grep -oiE 'itlwm|AirportItlwm|IntelBluetooth[A-Za-z]*|IntelBTPatcher|BrcmPatchRAM[0-9]*|BrcmFirmware[A-Za-z]*|BrcmBluetoothInjector[A-Za-z]*|SimpleMtk[A-Za-z]*|AirportMtkWlan' | sort -u | tr '\n' ' ' | sed 's/ *$//' || true
}

print_banner() {
    local wifi_ver bt_ver lilu_ver btf_ver
    wifi_ver="$(loaded_kext_version com.dinovn.MtkWirelessWifi)"
    bt_ver="$(loaded_kext_version com.dinovn.MtkWirelessBT)"
    lilu_ver="$(loaded_kext_version as.vit9696.Lilu)"
    btf_ver="$(loaded_kext_version as.acidanthera.BlueToolFixup)"

    printf '\n%s============================================================%s\n' "$BOLD$CYAN" "$RESET"
    printf '%s  MtkWireless Interactive Installer & Updater%s  (%s)\n' "$BOLD" "$RESET" "$REPO"
    printf '%s============================================================%s\n' "$BOLD$CYAN" "$RESET"
    printf '  macOS      : %s (%s, Darwin %s, %s)\n' "$PRODUCT" "$BUILD" "$DARWIN_VER" "$HW_MODEL"

    if [[ -n "$WIFI_ID" ]]; then
        printf '  Wi-Fi HW   : %s%s (%s)%s\n' "$GREEN" "$WIFI_NAME" "$WIFI_ID" "$RESET"
    else
        printf '  Wi-Fi HW   : %snot detected%s\n' "$DIM" "$RESET"
    fi

    if [[ -n "$BT_ID" ]]; then
        printf '  BT HW      : %sMediaTek USB %s%s\n' "$GREEN" "$BT_ID" "$RESET"
    else
        printf '  BT HW      : %snot detected%s\n' "$DIM" "$RESET"
    fi

    if [[ -n "$wifi_ver" ]]; then
        printf '  Wi-Fi Kext : %sloaded v%s%s\n' "$GREEN" "$wifi_ver" "$RESET"
    else
        printf '  Wi-Fi Kext : %snot loaded%s\n' "$DIM" "$RESET"
    fi

    if [[ -n "$bt_ver" ]]; then
        local deps=""
        [[ -n "$lilu_ver" ]] && deps="Lilu v${lilu_ver}"
        [[ -n "$btf_ver" ]] && deps="${deps:+${deps}, }BlueToolFixup v${btf_ver}"
        if [[ -n "$deps" ]]; then
            printf '  BT Kext    : %sloaded v%s%s (%s)\n' "$GREEN" "$bt_ver" "$RESET" "$deps"
        else
            printf '  BT Kext    : %sloaded v%s%s\n' "$GREEN" "$bt_ver" "$RESET"
        fi
    else
        printf '  BT Kext    : %snot loaded%s\n' "$DIM" "$RESET"
    fi
    printf '%s------------------------------------------------------------%s\n' "$DIM" "$RESET"
}

bt_ioreg_prop() {
    local blob="$1"
    local key="$2"
    printf '%s\n' "$blob" | LC_ALL=C sed -nE "s/.*\"${key}\"=([^,}]+).*/\1/p" | head -n 1 | tr -d '"'
}

show_detailed_status() {
    print_banner

    # 1) Loaded kexts & RustSelfTestFailed
    printf '\n%sLoaded Kexts & Self-Test:%s\n' "$BOLD" "$RESET"
    local wifi_ver bt_ver lilu_ver btf_ver conflicts
    wifi_ver="$(loaded_kext_version com.dinovn.MtkWirelessWifi)"
    bt_ver="$(loaded_kext_version com.dinovn.MtkWirelessBT)"
    lilu_ver="$(loaded_kext_version as.vit9696.Lilu)"
    btf_ver="$(loaded_kext_version as.acidanthera.BlueToolFixup)"
    conflicts="$(loaded_conflicts)"

    if [[ -n "$wifi_ver" ]]; then
        local wifi_rst=""
        wifi_rst="$(ioreg -r -c MtkWirelessWifi -l -w0 2>/dev/null | LC_ALL=C sed -nE 's/.*"RustSelfTestFailed" = ([0-9]+).*/\1/p' | head -n 1 || true)"
        if [[ "$wifi_rst" == "0" ]]; then
            ok "MtkWirelessWifi v${wifi_ver} (RustSelfTestFailed = 0)"
        elif [[ -n "$wifi_rst" ]]; then
            warn "MtkWirelessWifi v${wifi_ver} (RustSelfTestFailed = ${wifi_rst} — expected 0!)"
        else
            ok "MtkWirelessWifi v${wifi_ver}"
        fi
    else
        warn "MtkWirelessWifi is not loaded"
    fi

    local bt_blob=""
    bt_blob="$(ioreg -r -c IOResources -d 1 -w0 2>/dev/null | LC_ALL=C grep '"MtkWirelessBT" =' | head -n 1 || true)"
    if [[ -n "$bt_ver" ]]; then
        local bt_rst=""
        bt_rst="$(bt_ioreg_prop "$bt_blob" RustSelfTestFailed)"
        if [[ "$bt_rst" == "0" ]]; then
            ok "MtkWirelessBT v${bt_ver} (RustSelfTestFailed = 0)"
        elif [[ -n "$bt_rst" ]]; then
            warn "MtkWirelessBT v${bt_ver} (RustSelfTestFailed = ${bt_rst} — expected 0!)"
        else
            ok "MtkWirelessBT v${bt_ver}"
        fi
    else
        warn "MtkWirelessBT is not loaded"
    fi

    [[ -n "$lilu_ver" ]] && ok "Lilu v${lilu_ver}" || warn "Lilu is not loaded (required for MtkWirelessBT)"
    [[ -n "$btf_ver" ]] && ok "BlueToolFixup v${btf_ver}" || warn "BlueToolFixup is not loaded (required for MtkWirelessBT)"
    if [[ -n "$conflicts" ]]; then
        warn "Conflicting kext(s) currently loaded: ${conflicts}"
    fi

    # 2) Bluetooth Status
    printf '\n%sBluetooth Status:%s\n' "$BOLD" "$RESET"
    local bt_sp="" bt_chipset="" bt_state="" bt_fw=""
    bt_sp="$(system_profiler SPBluetoothDataType 2>/dev/null | awk '
        /Bluetooth Controller:/ { in_ctrl = 1; next }
        in_ctrl && /^(      |    )(Connected|Not Connected|Devices):/ { exit }
        in_ctrl { print }
    ' || true)"
    bt_chipset="$(printf '%s\n' "$bt_sp" | sed -nE 's/^[[:space:]]*Chipset:[[:space:]]*//p' | head -n 1)"
    bt_state="$(printf '%s\n' "$bt_sp" | sed -nE 's/^[[:space:]]*State:[[:space:]]*//p' | head -n 1)"
    bt_fw="$(printf '%s\n' "$bt_sp" | sed -nE 's/^[[:space:]]*Firmware Version:[[:space:]]*//p' | head -n 1)"

    if [[ -n "$bt_chipset" || -n "$bt_state" ]]; then
        if [[ "$bt_chipset" == "THIRD_PARTY_DONGLE" ]]; then
            ok "Chipset: ${bt_chipset}"
        elif [[ -n "$bt_chipset" ]]; then
            warn "Chipset: ${bt_chipset} (expected THIRD_PARTY_DONGLE; check NVRAM Bluetooth keys)"
        fi
        if [[ "$bt_state" == "On" ]]; then
            ok "State: ${bt_state}${bt_fw:+ (Firmware: ${bt_fw})}"
        elif [[ -n "$bt_state" ]]; then
            warn "State: ${bt_state}${bt_fw:+ (Firmware: ${bt_fw})}"
        fi
    else
        warn "No active Bluetooth controller reported by system_profiler"
    fi

    if [[ -n "$bt_blob" ]]; then
        local b_build b_ext b_addr b_retry b_wbs b_hfp b_rpa b_unp b_vfail
        b_build="$(bt_ioreg_prop "$bt_blob" BluetoothdBuild)"
        b_ext="$(bt_ioreg_prop "$bt_blob" BluetoothdExtAdvPatched)"
        b_addr="$(bt_ioreg_prop "$bt_blob" BluetoothdAdvAddressPatched)"
        b_retry="$(bt_ioreg_prop "$bt_blob" BluetoothdAdvAddressRetryPatched)"
        b_wbs="$(bt_ioreg_prop "$bt_blob" BluetoothdWbsPatched)"
        b_hfp="$(bt_ioreg_prop "$bt_blob" BluetoothdHfpFillPatched)"
        b_rpa="$(bt_ioreg_prop "$bt_blob" BluetoothdRpaPlanState)"
        b_unp="$(bt_ioreg_prop "$bt_blob" BluetoothdPagesUnpatched)"
        b_vfail="$(bt_ioreg_prop "$bt_blob" BluetoothdVerifyFailed)"
        printf '    bluetoothd patches (%s): ExtAdv=%s AdvAddr=%s AdvRetry=%s WBS=%s HfpFill=%s RpaPlan=%s\n' \
            "${b_build:-?}" "${b_ext:-?}" "${b_addr:-?}" "${b_retry:-?}" "${b_wbs:-?}" "${b_hfp:-?}" "${b_rpa:-?}"
        if [[ "${b_unp:-0}" != "0" || "${b_vfail:-0}" != "0" ]]; then
            warn "Patch diagnostics: PagesUnpatched=${b_unp:-0}, VerifyFailed=${b_vfail:-0}"
        fi
    fi

    # 3) Wi-Fi Status
    printf '\n%sWi-Fi Status:%s\n' "$BOLD" "$RESET"
    local wifi_dev="" wifi_pwr="" wifi_link="" wifi_ip="" mtk_wlan_attached=""
    wifi_dev="$(networksetup -listallhardwareports 2>/dev/null | awk '
        /Hardware Port: (Wi-Fi|AirPort)/ { f = 1; next }
        f && /Device:/ { print $2; exit }
    ' || true)"
    mtk_wlan_attached="$(ioreg -r -c AirportMtkWlan -d 1 -w0 2>/dev/null | LC_ALL=C grep -c 'AirportMtkWlan' || true)"

    if [[ -n "$wifi_dev" ]]; then
        wifi_pwr="$(networksetup -getairportpower "$wifi_dev" 2>/dev/null | awk -F': ' '{print $2}' || true)"
        wifi_link="$(ifconfig "$wifi_dev" 2>/dev/null | awk '/status:/ {print $2; exit}' || true)"
        wifi_ip="$(ifconfig "$wifi_dev" 2>/dev/null | awk '/inet / {print $2; exit}' || true)"
        if [[ "$wifi_link" == "active" ]]; then
            ok "Interface ${wifi_dev}: Power=${wifi_pwr:-?}, Link=active${wifi_ip:+, IP=${wifi_ip}}"
        else
            warn "Interface ${wifi_dev}: Power=${wifi_pwr:-?}, Link=${wifi_link:-inactive}"
        fi
    else
        warn "No Wi-Fi network interface found"
    fi

    if [[ "${mtk_wlan_attached:-0}" -gt 0 ]]; then
        ok "Driver: AirportMtkWlan attached in IORegistry"
    elif [[ -n "$WIFI_ID" ]]; then
        warn "Driver: AirportMtkWlan not attached for ${WIFI_NAME} (${WIFI_ID})"
    fi

    # 4) Feature matrix for this macOS build
    local ref_ver="${bt_ver:-${wifi_ver:-1.1.3}}"
    local has_w=0 has_b=0
    [[ -n "$WIFI_ID" || -n "$wifi_ver" ]] && has_w=1
    [[ -n "$BT_ID" || -n "$bt_ver" ]] && has_b=1
    echo ""
    print_feature_support "$ref_ver" "$has_w" "$has_b"
}

# ---- Feature Support by macOS Build ----
# A minimum is a filter only: the kext still validates native signatures/ABI.
tahoe_since() {
    local minimum=$1 train number seed
    [[ ${#BUILD} -le 15 ]] || return 1
    [[ "$BUILD" =~ ^25([A-Z])([0-9]+)([a-z]?)$ ]] || return 1
    train=${BASH_REMATCH[1]}; number=${BASH_REMATCH[2]}; seed=${BASH_REMATCH[3]}
    [[ ${#number} -le 10 ]] || return 1
    number=$((10#$number))
    [[ "$number" -le 4294967295 ]] || return 1
    [[ "$train" > G ]] || { [[ "$train" == G ]] && { [[ "$number" -gt "$minimum" ]] || { [[ "$number" -eq "$minimum" ]] && [[ -z "$seed" ]]; }; }; }
}

print_feature_support() {
    local ver="$1"
    local want_wifi="$2"
    local want_bt="$3"

    info "What works on this Mac (macOS ${PRODUCT} ${BUILD})"
    local ble="unknown" hotspot="no" dynamic_bt=0
    case "$BUILD" in
        25G332) ble=yes; hotspot=yes ;;
        25G241) ble=yes; hotspot=no ;;
        *) ble=unknown; hotspot=no ;;
    esac
    if [[ -n "$ver" ]] && ! vlt "$ver" 1.1.1; then
        dynamic_bt=1
        if [[ "$BUILD" == "25G342" ]]; then
            ble=yes
            hotspot=yes
        else
            if tahoe_since 241 && [[ "$ble" == "unknown" ]]; then ble=conditional; fi
            if tahoe_since 332 && [[ "$hotspot" != "yes" ]]; then hotspot=conditional; fi
        fi
    fi

    if (( want_wifi == 1 )); then
        ok "Wi-Fi: scan, join, WPA2/WPA3, AWDL, 2.4/5 GHz"
        case "$WIFI_ID" in
            14c3:7922|14c3:0616|14c3:0608)
                printf '    6 GHz: off by default, boot-arg amtk_6ghz=1 (OWE/SAE-H2E networks cannot be joined yet)\n'
                ;;
        esac
    fi
    if (( want_bt == 1 )); then
        ok "Bluetooth: pairing, audio, AirPods (AAC-ELD), BLE scanning"
        case "$BT_ID" in
            13d3:3610|0489:e0cd)
                if [[ "$ble" == "yes" ]]; then
                    ok "HFP 16 kHz (mSBC) microphone"
                else
                    warn "HFP 16 kHz (mSBC) microphone: native patches/hardware unverified on ${BUILD}"
                fi
                ;;
            "")
                warn "HFP microphone: 16 kHz mSBC is verified only on 0489:e0cd and 13d3:3610"
                ;;
            *)
                warn "HFP microphone: CVSD 8 kHz only (${BT_ID} is not one of the mSBC-tested IDs)"
                ;;
        esac
    fi
    if (( want_bt == 1 && want_wifi == 1 )); then
        case "$ble" in
            yes)
                ok "AirDrop, Handoff, Universal Clipboard, AirPlay to Mac"
                ;;
            conditional)
                warn "AirDrop/Handoff: 25G241+ signature/layout checks enabled in ${ver}; verify patch counters on ${BUILD} (hardware unverified)"
                ;;
            *)
                warn "AirDrop/Handoff: this release/build has no verified advertising compatibility; inspect bluetoothd patch counters on ${BUILD}"
                ;;
        esac
        case "$hotspot" in
            yes)
                ok "Instant Hotspot"
                ;;
            conditional)
                warn "Instant Hotspot: dynamic RPA preflight required (BluetoothdRpaPlanState=2); new hook/hardware verification pending"
                ;;
            *)
                if (( dynamic_bt == 1 )); then
                    warn "Instant Hotspot: needs Darwin 25 build 25G332+ and a complete native RPA plan; not available on ${BUILD}"
                else
                    warn "Instant Hotspot: this release needs macOS 26.7.2 (25G332); not available on ${BUILD}"
                fi
                ;;
        esac
    else
        warn "AirDrop, Handoff and Instant Hotspot need both the Wi-Fi card and the Bluetooth controller"
    fi
    warn "iPhone Mirroring: not supported natively (needs Apple silicon or T2; experimental via Mirra only)"
}

# ---- OpenCore EFI Detection & Selection ----
SELECTED_OC_DIR=""

detect_booted_efi_dev() {
    # boot-path ends in HD(n,GPT,<partition uuid>,start,size) or, for an
    # MBR disk (e.g. a USB stick), HD(n,MBR,0x<disk signature>,start,size);
    # start/size are in device blocks.
    local hd=""
    hd="$(nvram 4D1FDA02-38C7-4A6A-9CC6-4BCCA8B30102:boot-path 2>/dev/null | \
        grep -oE 'HD\([0-9]+,(GPT|MBR),[^,]+,0x[0-9A-Fa-f]+,0x[0-9A-Fa-f]+\)' | head -n 1 || true)"
    [[ -z "$hd" ]] && return 1
    hd="${hd#HD(}"; hd="${hd%)}"
    local _p scheme sig start size
    IFS=, read -r _p scheme sig start size <<< "$hd"
    start=$((start))
    size=$((size))

    local d inf bs off len dsig
    for d in $(diskutil list | grep -oE 'disk[0-9]+s[0-9]+$' || true); do
        inf="$(diskutil info "$d" 2>/dev/null || true)"
        [[ -z "$inf" ]] && continue
        if [[ "$scheme" == "GPT" ]]; then
            if grep -qi "Partition UUID: *${sig}" <<< "$inf"; then
                echo "$d"
                return 0
            fi
            continue
        fi
        bs="$(sed -nE 's/^ *Device Block Size: *([0-9]+) Bytes.*/\1/p' <<< "$inf")"
        off="$(sed -nE 's/^ *Partition Offset: *([0-9]+) Bytes.*/\1/p' <<< "$inf")"
        len="$(sed -nE 's/^ *Disk Size:.*\(([0-9]+) Bytes\).*/\1/p' <<< "$inf")"
        [[ -n "$bs" && "$off" == "$((start * bs))" && "$len" == "$((size * bs))" ]] || continue
        # MBR disk signature (offset 440, little endian), when readable.
        dsig="$(dd if="/dev/r${d%s*}" bs=512 count=1 2>/dev/null | od -An -tx4 -j440 -N4 2>/dev/null | tr -d ' \n' || true)"
        [[ -z "$dsig" || $((16#$dsig)) == $((sig)) ]] || continue
        echo "$d"
        return 0
    done
    return 1
}

normalize_oc_dir() {
    local p="$1"
    p="${p/#\~/$HOME}"
    p="${p%/}"
    if [[ -f "${p}/config.plist" ]]; then
        echo "$p"
        return 0
    elif [[ -f "${p}/EFI/OC/config.plist" ]]; then
        echo "${p}/EFI/OC"
        return 0
    fi
    return 1
}

mount_partition() {
    local dev="$1"
    if [[ "$(id -u)" == "0" ]]; then
        diskutil mount "$dev" >/dev/null
    else
        info "Mounting /dev/${dev} (requires sudo)..."
        sudo diskutil mount "$dev" >/dev/null
    fi
}

select_opencore_dir() {
    if [[ -n "$PRESET_OC_DIR" ]]; then
        local norm=""
        if ! norm="$(normalize_oc_dir "$PRESET_OC_DIR")"; then
            err "OpenCore config.plist not found at: ${PRESET_OC_DIR}"
            return 1
        fi
        SELECTED_OC_DIR="$norm"
        detect_efi_sudo "$SELECTED_OC_DIR"
        ok "Using OpenCore EFI: ${SELECTED_OC_DIR}"
        return 0
    fi

    local booted_dev=""
    booted_dev="$(detect_booted_efi_dev || true)"

    ensure_tmp_dir
    local disk_plist="${TMP_DIR}/disks.plist"
    diskutil list -plist > "$disk_plist"

    local efi_list=""
    efi_list="$(osascript -l JavaScript - "$disk_plist" "$booted_dev" << 'JXA'
ObjC.import('Foundation');
function run(argv) {
  const pl = ObjC.deepUnwrap($.NSDictionary.dictionaryWithContentsOfFile(argv[0]));
  const booted = argv[1] || '';
  const rows = [];
  for (const disk of (pl.AllDisksAndPartitions || [])) {
    for (const part of (disk.Partitions || [])) {
      const ct = part.Content || '';
      const dev = part.DeviceIdentifier || '';
      const isBoot = (booted && dev === booted) ? 1 : 0;
      if (isBoot || ct === 'EFI' || ct === 'C12A7328-F81F-11D2-BA4B-00A0C93EC93B') {
        const vol = part.VolumeName || 'EFI';
        const mb = Math.floor((part.Size || 0) / (1024 * 1024));
        const mp = part.MountPoint || '';
        rows.push({ dev, vol, mb, mp, isBoot });
      }
    }
  }
  rows.sort((a, b) => b.isBoot - a.isBoot);
  return rows.map((r, i) => `${i + 1}|${r.dev}|${r.vol}|${r.mb}MB|${r.mp}|${r.isBoot}`).join('\n');
}
JXA
)"

    local devs=() mps=() boots=()
    local i=0 _idx dev vol sz mp is_boot
    while IFS='|' read -r _idx dev vol sz mp is_boot; do
        [[ -z "$dev" ]] && continue
        i=$((i + 1))
        devs+=("$dev")
        mps+=("$mp")
        boots+=("$is_boot")
    done <<< "$efi_list"

    # Non-interactive (--yes or --dry-run): auto-pick OpenCore booted EFI directly
    local choice=""
    if (( ASSUME_YES == 1 || DRY_RUN == 1 )); then
        if (( i > 0 )) && [[ "${boots[0]}" == "1" ]]; then
            choice="1"
        else
            err "Not booted by OpenCore (no boot-path in NVRAM); specify --efi /Volumes/EFI"
            return 1
        fi
    else
        printf '\n%sSelect OpenCore EFI target:%s\n' "$BOLD" "$RESET"
        local idx
        while IFS='|' read -r _idx dev vol sz mp is_boot; do
            [[ -z "$dev" ]] && continue
            local mp_str="unmounted"
            [[ -n "$mp" ]] && mp_str="mounted at ${mp}"
            local boot_tag=""
            [[ "$is_boot" == "1" ]] && boot_tag=" ${GREEN}[OpenCore booted]${RESET}"
            printf '  %s%s)%s /dev/%s (%s, %s, %s)%s\n' "$CYAN" "$_idx" "$RESET" "$dev" "$vol" "$sz" "$mp_str" "$boot_tag"
        done <<< "$efi_list"
        printf '  %sc)%s Enter custom EFI or EFI/OC directory path\n' "$CYAN" "$RESET"

        local def="1"
        (( i == 0 )) && def="c"
        prompt_read choice "Choose target [${def}]: " "$def"
    fi

    if [[ "$choice" == "c" || "$choice" == "C" ]]; then
        local custom="" norm=""
        prompt_read custom "Path to EFI root or EFI/OC directory: " ""
        if [[ -z "$custom" ]] || ! norm="$(normalize_oc_dir "$custom")"; then
            err "OpenCore config.plist not found in '${custom}'"
            return 1
        fi
        SELECTED_OC_DIR="$norm"
        detect_efi_sudo "$SELECTED_OC_DIR"
        ok "Using OpenCore EFI: ${SELECTED_OC_DIR}"
        return 0
    fi

    if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > i )); then
        err "Invalid selection."
        return 1
    fi

    local chosen_dev="${devs[$((choice - 1))]}"
    local chosen_mp="${mps[$((choice - 1))]}"

    if [[ -z "$chosen_mp" ]]; then
        if ! mount_partition "$chosen_dev"; then
            err "Failed to mount /dev/${chosen_dev}"
            return 1
        fi
        MOUNTED_EFI_DEVS+=("$chosen_dev")
        chosen_mp="$(diskutil info "$chosen_dev" | sed -n 's/^ *Mount Point: *//p')"
    fi

    if [[ -z "$chosen_mp" || ! -f "${chosen_mp}/EFI/OC/config.plist" ]]; then
        err "OpenCore config.plist not found at ${chosen_mp}/EFI/OC/config.plist"
        return 1
    fi

    SELECTED_OC_DIR="${chosen_mp}/EFI/OC"
    detect_efi_sudo "$SELECTED_OC_DIR"
    ok "Using OpenCore EFI: ${SELECTED_OC_DIR} (/dev/${chosen_dev})"
    return 0
}

check_opencore_vault() {
    local cfg="$1"
    local vault=""
    vault="$("$PB" -c 'Print :Misc:Security:Vault' "$cfg" 2>/dev/null || echo "Optional")"
    if [[ "$vault" != "Optional" ]]; then
        err "Misc -> Security -> Vault is '${vault}'. Editing config.plist would break boot. Set Vault to Optional first."
        return 1
    fi
    if ! plutil -lint "$cfg" >/dev/null 2>&1; then
        err "Existing config.plist is not a valid plist."
        return 1
    fi
    return 0
}

# ---- GitHub Releases Download (zero python) ----
RELEASE_TAG=""
RELEASE_SRC=""

fetch_mtk_release() {
    if [[ -n "$KEXT_SRC" ]]; then
        RELEASE_SRC="$KEXT_SRC"
        RELEASE_TAG="local"
        return 0
    fi

    local api_url="${API_BASE}/releases/latest"
    if [[ -n "$TAG" ]]; then
        api_url="${API_BASE}/releases/tags/${TAG}"
    fi

    info "Fetching release from GitHub (${REPO})..."
    ensure_tmp_dir
    local json_file="${TMP_DIR}/mtk-release.json"
    if ! curl -fsSL -H 'Accept: application/vnd.github+json' "$api_url" -o "$json_file"; then
        err "Cannot reach GitHub Releases (${api_url})"
        return 1
    fi

    local parsed=""
    if ! parsed="$(osascript -l JavaScript - "$json_file" << 'JXA' 2>&1
ObjC.import('Foundation');
function run(argv) {
  const data = $.NSData.dataWithContentsOfFile(argv[0]);
  const str = $.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding);
  const rel = JSON.parse(ObjC.unwrap(str));
  const tag = rel.tag_name || '';
  const assets = (rel.assets || []).filter(a => (a.name || '').endsWith('-RELEASE.zip'));
  if (!assets.length) throw 'no RELEASE zip asset';
  const pick = assets[0];
  return [tag, pick.name, pick.browser_download_url].join('\n');
}
JXA
    )"; then
        err "No RELEASE zip found in ${api_url} (${parsed})"
        return 1
    fi

    local asset_name asset_url
    RELEASE_TAG="$(printf '%s\n' "$parsed" | sed -n '1p')"
    asset_name="$(printf '%s\n' "$parsed" | sed -n '2p')"
    asset_url="$(printf '%s\n' "$parsed" | sed -n '3p')"
    ok "Release ${BOLD}${RELEASE_TAG}${RESET} (${asset_name})"

    local zip_path="${TMP_DIR}/mtk.zip"
    local extract_dir="${TMP_DIR}/mtk"
    rm -rf "$extract_dir"
    mkdir -p "$extract_dir"

    info "Downloading ${asset_name}..."
    if ! curl -fL --progress-bar "$asset_url" -o "$zip_path"; then
        err "Download failed: ${asset_url}"
        return 1
    fi
    if ! unzip -qo "$zip_path" -d "$extract_dir"; then
        err "Failed to extract ${asset_name}"
        return 1
    fi

    local found_kext=""
    found_kext="$(find "$extract_dir" -maxdepth 4 \( -name MtkWirelessWifi.kext -o -name MtkWirelessBT.kext \) -type d | head -n 1 || true)"
    if [[ -z "$found_kext" ]]; then
        err "MtkWireless*.kext not found inside ${asset_name}"
        return 1
    fi
    RELEASE_SRC="$(dirname "$found_kext")"
    return 0
}

fetch_acidanthera_kext() {
    # Args: <repo> <kext_base_name> <dest_kexts_dir>
    local repo="$1"
    local kname="$2"
    local dest="$3"
    ensure_tmp_dir

    local json_file="${TMP_DIR}/${repo}.json"
    if ! curl -fsSL -H 'Accept: application/vnd.github+json' "https://api.github.com/repos/acidanthera/${repo}/releases/latest" -o "$json_file"; then
        return 1
    fi
    local url=""
    url="$(osascript -l JavaScript - "$json_file" << 'JXA' 2>/dev/null
ObjC.import('Foundation');
function run(argv) {
  const data = $.NSData.dataWithContentsOfFile(argv[0]);
  const str = $.NSString.alloc.initWithDataEncoding(data, $.NSUTF8StringEncoding);
  const rel = JSON.parse(ObjC.unwrap(str));
  const pick = (rel.assets || []).find(a => (a.name || '').endsWith('-RELEASE.zip'));
  if (!pick) throw 'no release zip';
  return pick.browser_download_url;
}
JXA
)" || return 1
    [[ -n "$url" ]] || return 1

    info "Downloading ${kname} from acidanthera/${repo}..."
    curl -fL --progress-bar "$url" -o "${TMP_DIR}/${repo}.zip" || return 1
    rm -rf "${TMP_DIR}/${repo}"
    mkdir -p "${TMP_DIR}/${repo}"
    unzip -qo "${TMP_DIR}/${repo}.zip" -d "${TMP_DIR}/${repo}" || return 1

    local kpath=""
    kpath="$(find "${TMP_DIR}/${repo}" -maxdepth 3 -name "${kname}.kext" -type d | head -n 1 || true)"
    [[ -n "$kpath" ]] || return 1
    run_efi cp -R "$kpath" "${dest}/"
    ok "Installed ${kname}.kext v$(kver "${dest}/${kname}.kext")"
}

# ---- OpenCore config.plist Plan / Write / Uninstall Engine (JXA — zero python) ----
WIFI_CONFLICTS="itlwm AirportItlwm SimpleMtkWlan AirportMtkWlan"
BT_CONFLICTS="IntelBluetoothFirmware IntelBTPatcher IntelBluetoothInjector BrcmPatchRAM BrcmPatchRAM2 BrcmPatchRAM3 BrcmFirmwareData BrcmFirmwareRepo BrcmBluetoothInjector BrcmBluetoothInjectorLegacy BrcmNonPatchRAM BrcmNonPatchRAM2 SimpleMtkBtFw SimpleMtkBtPatcher MtkBtFw"

write_config_jxa() {
    ensure_tmp_dir
    cat > "${TMP_DIR}/config.js" << 'JXA'
ObjC.import('Foundation');

function loadPlist(p) {
  const d = $.NSData.dataWithContentsOfFile(p);
  if (!d || d.isNil()) return null;
  return $.NSPropertyListSerialization.propertyListWithDataOptionsFormatError(d, 2, null, null);
}
function str(o) { return (o && !o.isNil()) ? ObjC.unwrap(o) : ''; }
function boolVal(o) { return (o && !o.isNil()) ? Boolean(o.boolValue) : false; }
function bundleBase(bp) { return bp.split('/')[0].replace(/\.kext$/i, ''); }

function makeEntry(bundle, exe, comment, minK, maxK) {
  const e = $.NSMutableDictionary.dictionary;
  e.setObjectForKey($('x86_64'), 'Arch');
  e.setObjectForKey($(bundle + '.kext'), 'BundlePath');
  e.setObjectForKey($(comment), 'Comment');
  e.setObjectForKey($.NSNumber.numberWithBool(true), 'Enabled');
  e.setObjectForKey($('Contents/MacOS/' + exe), 'ExecutablePath');
  e.setObjectForKey($(maxK), 'MaxKernel');
  e.setObjectForKey($(minK), 'MinKernel');
  e.setObjectForKey($('Contents/Info.plist'), 'PlistPath');
  return e;
}

function run(argv) {
  // argv: [path, mode(plan|write|uninstall-plan|uninstall|list-mtk), conflictList, wifi(0|1), bt(0|1)]
  const [path, mode, conflictList, wifi, bt] = argv;
  const pl = loadPlist(path);
  if (!pl || pl.isNil()) throw 'cannot read ' + path;

  let kernel = pl.objectForKey('Kernel');
  if (!kernel || kernel.isNil()) {
    kernel = $.NSMutableDictionary.dictionary;
    pl.setObjectForKey(kernel, 'Kernel');
  }
  let add = kernel.objectForKey('Add');
  if (!add || add.isNil()) {
    add = $.NSMutableArray.array;
    kernel.setObjectForKey(add, 'Add');
  }

  if (mode === 'list-mtk') {
    const found = [];
    for (let i = 0; i < add.count; i++) {
      const bp = str(add.objectAtIndex(i).objectForKey('BundlePath'));
      const b = bundleBase(bp).toLowerCase();
      if (b === 'mtkwirelesswifi' && !found.includes('MtkWirelessWifi.kext')) found.push('MtkWirelessWifi.kext');
      if (b === 'mtkwirelessbt' && !found.includes('MtkWirelessBT.kext')) found.push('MtkWirelessBT.kext');
    }
    return found.join('\n');
  }

  const out = [];

  if (mode === 'uninstall-plan' || mode === 'uninstall') {
    const targets = [];
    if (wifi === '1') targets.push('mtkwirelesswifi');
    if (bt === '1') targets.push('mtkwirelessbt');
    for (let i = add.count - 1; i >= 0; i--) {
      const bp = str(add.objectAtIndex(i).objectForKey('BundlePath'));
      if (targets.includes(bundleBase(bp).toLowerCase())) {
        out.push('REMOVE:' + bp);
        add.removeObjectAtIndex(i);
      }
    }
    if (mode === 'uninstall') {
      const data = $.NSPropertyListSerialization.dataWithPropertyListFormatOptionsError(pl, 100, 0, null);
      if (!data || data.isNil() || !data.writeToFileAtomically(path, true)) throw 'cannot write ' + path;
    }
    return out.join('\n');
  }

  // mode: plan | write
  const conflicts = (conflictList || '').split(/\s+/).filter(Boolean).map(x => x.toLowerCase());
  const names = [];
  const origInfo = {};
  for (let i = 0; i < add.count; i++) {
    const item = add.objectAtIndex(i);
    const base = bundleBase(str(item.objectForKey('BundlePath')));
    names.push(base);
    origInfo[base.toLowerCase()] = {
      idx: i,
      enabled: boolVal(item.objectForKey('Enabled')),
      minK: str(item.objectForKey('MinKernel')),
      maxK: str(item.objectForKey('MaxKernel')),
      exe: str(item.objectForKey('ExecutablePath')),
    };
  }
  const isEnabled = i => boolVal(add.objectAtIndex(i).objectForKey('Enabled'));

  // Remove conflicts and selected MtkWireless entries (re-added below in clean order).
  for (let i = names.length - 1; i >= 0; i--) {
    const n = names[i].toLowerCase();
    if (conflicts.includes(n)) {
      out.push('REMOVE_CONFLICT:' + names[i] + (isEnabled(i) ? '' : ' (disabled)'));
      add.removeObjectAtIndex(i);
      names.splice(i, 1);
    } else if ((wifi === '1' && n === 'mtkwirelesswifi') || (bt === '1' && n === 'mtkwirelessbt')) {
      add.removeObjectAtIndex(i);
      names.splice(i, 1);
    }
  }

  let lilu = names.findIndex(n => n.toLowerCase() === 'lilu');
  let btf = names.findIndex(n => n.toLowerCase() === 'bluetoolfixup');

  if (bt === '1') {
    if (lilu < 0) {
      add.insertObjectAtIndex(makeEntry('Lilu', 'Lilu', 'Lilu (needed by MtkWirelessBT)', '', ''), 0);
      names.unshift('Lilu');
      lilu = 0;
      btf = names.findIndex(n => n.toLowerCase() === 'bluetoolfixup');
      out.push('ADD:Lilu.kext');
    } else if (!isEnabled(lilu)) {
      add.objectAtIndex(lilu).setObjectForKey($.NSNumber.numberWithBool(true), 'Enabled');
      out.push('ENABLE:Lilu.kext');
    }

    if (btf < 0) {
      add.insertObjectAtIndex(makeEntry('BlueToolFixup', 'BlueToolFixup', 'BrcmPatchRAM BlueToolFixup', '21.0.0', ''), lilu + 1);
      names.splice(lilu + 1, 0, 'BlueToolFixup');
      btf = lilu + 1;
      out.push('ADD:BlueToolFixup.kext');
    } else {
      if (!isEnabled(btf)) {
        add.objectAtIndex(btf).setObjectForKey($.NSNumber.numberWithBool(true), 'Enabled');
        out.push('ENABLE:BlueToolFixup.kext');
      }
      if (btf < lilu) {
        out.push('WARN:BlueToolFixup.kext is listed before Lilu.kext in Kernel -> Add');
      }
    }
  }

  if (wifi === '1') {
    add.addObject(makeEntry('MtkWirelessWifi', 'MtkWirelessWifi', 'MediaTek MT7921/MT7922 Wi-Fi (macOS 26)', '25.0.0', '25.99.99'));
    const prev = origInfo['mtkwirelesswifi'];
    if (!prev) {
      out.push('ADD:MtkWirelessWifi.kext');
    } else if (!prev.enabled || prev.minK !== '25.0.0' || prev.maxK !== '25.99.99' || prev.exe !== 'Contents/MacOS/MtkWirelessWifi') {
      out.push('UPDATE:MtkWirelessWifi.kext');
    } else {
      out.push('KEEP:MtkWirelessWifi.kext');
    }
  }

  if (bt === '1') {
    add.addObject(makeEntry('MtkWirelessBT', 'MtkWirelessBT', 'MediaTek MT7921/MT7922 Bluetooth', '', ''));
    const prev = origInfo['mtkwirelessbt'];
    const prevLilu = origInfo['lilu'];
    const prevBtf = origInfo['bluetoolfixup'];
    const badOrder = prev && ((prevLilu && prev.idx < prevLilu.idx) || (prevBtf && prev.idx < prevBtf.idx));
    if (!prev) {
      out.push('ADD:MtkWirelessBT.kext');
    } else if (!prev.enabled || prev.exe !== 'Contents/MacOS/MtkWirelessBT' || badOrder) {
      out.push('UPDATE:MtkWirelessBT.kext');
    } else {
      out.push('KEEP:MtkWirelessBT.kext');
    }

    const guid = '7C436110-AB2A-4BBB-A880-FE41995C9F82';
    let nv = pl.objectForKey('NVRAM');
    if (!nv || nv.isNil()) { nv = $.NSMutableDictionary.dictionary; pl.setObjectForKey(nv, 'NVRAM'); }
    for (const sect of ['Add', 'Delete']) {
      if (!nv.objectForKey(sect) || nv.objectForKey(sect).isNil()) {
        nv.setObjectForKey($.NSMutableDictionary.dictionary, sect);
      }
    }
    let nvAdd = nv.objectForKey('Add').objectForKey(guid);
    if (!nvAdd || nvAdd.isNil()) {
      nvAdd = $.NSMutableDictionary.dictionary;
      nv.objectForKey('Add').setObjectForKey(nvAdd, guid);
    }
    const want = {
      bluetoothInternalControllerInfo: 'AAAAAAAAAAAAAAAAAAA=',
      bluetoothExternalDongleFailed: 'AA==',
    };
    for (const k in want) {
      const v = $.NSData.alloc.initWithBase64EncodedStringOptions($(want[k]), 0);
      const cur = nvAdd.objectForKey(k);
      if (!cur || cur.isNil() || !cur.isEqual(v)) {
        nvAdd.setObjectForKey(v, k);
        out.push('NVRAM_ADD:' + k);
      }
    }
    let nvDel = nv.objectForKey('Delete').objectForKey(guid);
    if (!nvDel || nvDel.isNil()) {
      nvDel = $.NSMutableArray.array;
      nv.objectForKey('Delete').setObjectForKey(nvDel, guid);
    }
    for (const k in want) {
      if (!nvDel.containsObject($(k))) {
        nvDel.addObject($(k));
        out.push('NVRAM_DELETE:' + k);
      }
    }
  }

  if (mode === 'write') {
    const data = $.NSPropertyListSerialization.dataWithPropertyListFormatOptionsError(pl, 100, 0, null);
    if (!data || data.isNil() || !data.writeToFileAtomically(path, true)) throw 'cannot write ' + path;
  }
  return out.join('\n');
}
JXA
}

# ---- Option 1: Install / Update Flow ----
do_install_update() {
    if [[ "$(uname -m)" != "x86_64" ]]; then
        err "MtkWireless is x86_64 only."
        return 1
    fi

    fetch_mtk_release || return 1

    local src="$RELEASE_SRC"
    local has_wifi_pkg=0 has_bt_pkg=0
    [[ -d "${src}/MtkWirelessWifi.kext" ]] && has_wifi_pkg=1
    [[ -d "${src}/MtkWirelessBT.kext" ]] && has_bt_pkg=1
    if (( has_wifi_pkg == 0 && has_bt_pkg == 0 )); then
        err "MtkWireless*.kext not found in ${src}"
        return 1
    fi

    local newver=""
    if (( has_wifi_pkg == 1 )); then
        newver="$(kver "${src}/MtkWirelessWifi.kext")"
    else
        newver="$(kver "${src}/MtkWirelessBT.kext")"
    fi
    ok "Package version: v${newver:-unknown}"

    if (( has_bt_pkg == 1 )); then
        refresh_bt_hardware_from_kext "${src}/MtkWirelessBT.kext/Contents/Info.plist"
    fi

    select_opencore_dir || return 1
    local cfg="${SELECTED_OC_DIR}/config.plist"
    local kx="${SELECTED_OC_DIR}/Kexts"
    check_opencore_vault "$cfg" || return 1

    local old_wifi="" old_bt=""
    old_wifi="$(kver "${kx}/MtkWirelessWifi.kext")"
    old_bt="$(kver "${kx}/MtkWirelessBT.kext")"

    # Hardware-aware default selection
    local install_wifi=0 install_bt=0
    if (( has_wifi_pkg == 1 )) && [[ -n "$WIFI_ID" ]]; then
        if [[ "$KMAJOR" == "25" ]]; then
            install_wifi=1
        else
            warn "MtkWirelessWifi needs macOS 26 Tahoe (Darwin 25); this is Darwin ${KMAJOR}, Wi-Fi kext unselected by default"
        fi
    fi
    if (( has_bt_pkg == 1 )) && [[ -n "$BT_ID" ]]; then
        install_bt=1
    fi

    # Interactive kext selector
    if (( ASSUME_YES == 0 && DRY_RUN == 0 )); then
        while true; do
            printf '\n%sKexts available (v%s):%s\n' "$BOLD" "$newver" "$RESET"
            if (( has_wifi_pkg == 1 )); then
                local wmark="[ ]"
                (( install_wifi == 1 )) && wmark="${GREEN}[x]${RESET}"
                local wstatus="new"
                if [[ -n "$old_wifi" ]]; then
                    if vlt "$old_wifi" "$newver"; then
                        wstatus="EFI: v${old_wifi} -> v${newver}"
                    else
                        wstatus="EFI: v${old_wifi} (up to date)"
                    fi
                fi
                local whw="no MediaTek Wi-Fi card detected"
                [[ -n "$WIFI_ID" ]] && whw="HW: ${WIFI_NAME} (${WIFI_ID})"
                printf '  %s1)%s %s %-21s (%s; %s)\n' "$CYAN" "$RESET" "$wmark" "MtkWirelessWifi.kext" "$wstatus" "$whw"
            fi
            if (( has_bt_pkg == 1 )); then
                local bmark="[ ]"
                (( install_bt == 1 )) && bmark="${GREEN}[x]${RESET}"
                local bstatus="new"
                if [[ -n "$old_bt" ]]; then
                    if vlt "$old_bt" "$newver"; then
                        bstatus="EFI: v${old_bt} -> v${newver}"
                    else
                        bstatus="EFI: v${old_bt} (up to date)"
                    fi
                fi
                local bhw="no MediaTek BT controller detected"
                [[ -n "$BT_ID" ]] && bhw="HW: MediaTek USB ${BT_ID}"
                printf '  %s2)%s %s %-21s (%s; %s)\n' "$CYAN" "$RESET" "$bmark" "MtkWirelessBT.kext" "$bstatus" "$bhw"
            fi
            printf '  %sToggle (1-2), "a" all, or press Enter to preview Install Plan:%s ' "$DIM" "$RESET"
            local ans=""
            prompt_read ans "" ""
            if [[ -z "$ans" ]]; then
                break
            elif [[ "$ans" == "a" || "$ans" == "A" ]]; then
                (( has_wifi_pkg == 1 )) && install_wifi=1
                (( has_bt_pkg == 1 )) && install_bt=1
            elif [[ "$ans" == "1" ]] && (( has_wifi_pkg == 1 )); then
                install_wifi=$(( 1 - install_wifi ))
                if (( install_wifi == 1 )) && [[ "$KMAJOR" != "25" ]]; then
                    warn "Note: MtkWirelessWifi targets macOS 26 Tahoe (Darwin 25); this Mac runs Darwin ${KMAJOR}"
                fi
            elif [[ "$ans" == "2" ]] && (( has_bt_pkg == 1 )); then
                install_bt=$(( 1 - install_bt ))
            fi
        done
    fi

    if (( install_wifi == 0 && install_bt == 0 )); then
        if [[ -z "$WIFI_ID" && -z "$BT_ID" ]]; then
            err "No MediaTek MT7921/MT7922 hardware found and no kexts selected; nothing to install."
            return 1
        fi
        warn "No kexts selected."
        return 0
    fi

    # Determine per-kext copy/update requirements
    local update_wifi=0 update_bt=0
    if (( install_wifi == 1 )); then
        if [[ -z "$old_wifi" ]] || vlt "$old_wifi" "$newver" || (( FORCE == 1 )); then
            update_wifi=1
        fi
    fi
    if (( install_bt == 1 )); then
        if [[ -z "$old_bt" ]] || vlt "$old_bt" "$newver" || (( FORCE == 1 )); then
            update_bt=1
        fi
    fi

    # Scope conflicts to the role(s) being installed
    local active_conflicts=""
    (( install_wifi == 1 )) && active_conflicts="${active_conflicts} ${WIFI_CONFLICTS}"
    (( install_bt == 1 )) && active_conflicts="${active_conflicts} ${BT_CONFLICTS}"
    active_conflicts="${active_conflicts# }"

    local remove_files=()
    local k
    for k in $active_conflicts; do
        if [[ -d "${kx}/${k}.kext" ]]; then
            remove_files+=("${k}.kext")
        fi
    done

    local need_lilu=0 need_btf=0
    if (( install_bt == 1 )); then
        [[ -d "${kx}/Lilu.kext" ]] || need_lilu=1
        [[ -d "${kx}/BlueToolFixup.kext" ]] || need_btf=1
    fi

    write_config_jxa
    local plan=""
    if ! plan="$(osascript -l JavaScript "${TMP_DIR}/config.js" "$cfg" plan "$active_conflicts" "$install_wifi" "$install_bt" 2>&1)"; then
        err "Failed to analyze config.plist: ${plan}"
        return 1
    fi

    # Print clear Install Plan BEFORE touching EFI
    printf '\n'
    info "Install Plan (${SELECTED_OC_DIR})"
    if (( install_wifi == 1 )); then
        if [[ -z "$old_wifi" ]]; then
            ok "install   MtkWirelessWifi.kext v${newver}"
        elif vlt "$old_wifi" "$newver"; then
            ok "update    MtkWirelessWifi.kext v${old_wifi} -> v${newver}"
        elif (( FORCE == 1 )); then
            ok "reinstall MtkWirelessWifi.kext v${newver} (--force)"
        else
            ok "keep      MtkWirelessWifi.kext v${old_wifi} (already up to date; use --force to overwrite)"
        fi
    fi
    if (( install_bt == 1 )); then
        if [[ -z "$old_bt" ]]; then
            ok "install   MtkWirelessBT.kext v${newver}"
        elif vlt "$old_bt" "$newver"; then
            ok "update    MtkWirelessBT.kext v${old_bt} -> v${newver}"
        elif (( FORCE == 1 )); then
            ok "reinstall MtkWirelessBT.kext v${newver} (--force)"
        else
            ok "keep      MtkWirelessBT.kext v${old_bt} (already up to date; use --force to overwrite)"
        fi
    fi

    (( need_lilu == 1 )) && ok "download  Lilu.kext (latest acidanthera release)"
    (( need_btf == 1 )) && ok "download  BlueToolFixup.kext (latest BrcmPatchRAM release)"

    local f
    for f in ${remove_files[@]+"${remove_files[@]}"}; do
        warn "remove    EFI/OC/Kexts/${f} (conflicts; moved to backup)"
    done

    local config_changes=0 nvram_changed=0 line
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        case "$line" in
            REMOVE_CONFLICT:*)
                warn "config.plist: remove conflicting entry ${line#REMOVE_CONFLICT:}"
                config_changes=$((config_changes + 1))
                ;;
            ADD:*)
                ok "config.plist: add ${line#ADD:} to Kernel -> Add"
                config_changes=$((config_changes + 1))
                ;;
            ENABLE:*)
                ok "config.plist: enable ${line#ENABLE:} in Kernel -> Add"
                config_changes=$((config_changes + 1))
                ;;
            UPDATE:*)
                ok "config.plist: update/reorder ${line#UPDATE:} in Kernel -> Add"
                config_changes=$((config_changes + 1))
                ;;
            KEEP:*)
                ok "config.plist: ${line#KEEP:} already configured in Kernel -> Add"
                ;;
            NVRAM_ADD:*)
                ok "config.plist: set NVRAM -> Add -> ${line#NVRAM_ADD:}"
                config_changes=$((config_changes + 1))
                nvram_changed=1
                ;;
            NVRAM_DELETE:*)
                ok "config.plist: add NVRAM -> Delete -> ${line#NVRAM_DELETE:}"
                config_changes=$((config_changes + 1))
                nvram_changed=1
                ;;
            WARN:*)
                warn "${line#WARN:}"
                ;;
        esac
    done <<< "$plan"

    local loaded_conf=""
    loaded_conf="$(loaded_conflicts)"
    if [[ -n "$loaded_conf" ]]; then
        warn "Currently loaded conflicting kext(s) (cleared after reboot): ${loaded_conf}"
    fi

    local nothing=0
    if (( update_wifi == 0 && update_bt == 0 && need_lilu == 0 && need_btf == 0 && ${#remove_files[@]} == 0 && config_changes == 0 )); then
        nothing=1
    fi

    echo ""
    if (( nothing == 1 )); then
        info "Nothing to change: MtkWireless v${newver} and config.plist are already set up."
    elif (( DRY_RUN == 1 )); then
        info "Dry run: nothing changed."
    else
        if ! prompt_yn "Apply these changes to ${SELECTED_OC_DIR}?" "y"; then
            warn "Cancelled. Nothing changed."
            return 0
        fi

        local backup_dir=""
        backup_dir="$(make_backup_dir)"
        cp "$cfg" "${backup_dir}/config.plist" || { err "Cannot back up config.plist to ${backup_dir}"; return 1; }
        ok "Backup saved to ${backup_dir}"

        run_efi mkdir -p "$kx"

        if (( need_lilu == 1 )); then
            fetch_acidanthera_kext Lilu Lilu "$kx" || { err "Lilu download failed"; return 1; }
        fi
        if (( need_btf == 1 )); then
            fetch_acidanthera_kext BrcmPatchRAM BlueToolFixup "$kx" || { err "BlueToolFixup download failed"; return 1; }
        fi

        for f in ${remove_files[@]+"${remove_files[@]}"}; do
            backup_and_remove_kext "${kx}/${f}" "${backup_dir}/Kexts"
            ok "Removed ${f} (moved to backup)"
        done

        if (( update_wifi == 1 )); then
            if [[ -d "${kx}/MtkWirelessWifi.kext" ]]; then
                backup_and_remove_kext "${kx}/MtkWirelessWifi.kext" "${backup_dir}/Kexts"
            fi
            run_efi cp -R "${src}/MtkWirelessWifi.kext" "${kx}/"
            ok "Installed MtkWirelessWifi.kext v$(kver "${kx}/MtkWirelessWifi.kext")"
        fi
        if (( update_bt == 1 )); then
            if [[ -d "${kx}/MtkWirelessBT.kext" ]]; then
                backup_and_remove_kext "${kx}/MtkWirelessBT.kext" "${backup_dir}/Kexts"
            fi
            run_efi cp -R "${src}/MtkWirelessBT.kext" "${kx}/"
            ok "Installed MtkWirelessBT.kext v$(kver "${kx}/MtkWirelessBT.kext")"
        fi

        local write_out=""
        if ! write_out="$(run_efi osascript -l JavaScript "${TMP_DIR}/config.js" "$cfg" write "$active_conflicts" "$install_wifi" "$install_bt" 2>&1)"; then
            run_efi cp "${backup_dir}/config.plist" "$cfg"
            fix_backup_owner "$backup_dir"
            err "config.plist update failed (restored from backup): ${write_out}"
            return 1
        fi
        if ! plutil -lint "$cfg" >/dev/null 2>&1; then
            run_efi cp "${backup_dir}/config.plist" "$cfg"
            fix_backup_owner "$backup_dir"
            err "config.plist failed validation after edit (restored from backup)."
            return 1
        fi
        fix_backup_owner "$backup_dir"
        ok "Updated ${cfg} (validated with plutil -lint)"
        echo ""
    fi

    print_feature_support "$newver" "$install_wifi" "$install_bt"

    if (( DRY_RUN == 0 && nothing == 0 )); then
        printf '\n%s%sDone! Reboot macOS to load MtkWireless v%s.%s\n' "$BOLD" "$GREEN" "$newver" "$RESET"
        if (( nvram_changed == 1 )); then
            printf '  %sTip:%s Bluetooth NVRAM keys were updated — choose %sReset NVRAM%s once in OpenCore picker.\n' "$YELLOW" "$RESET" "$BOLD" "$RESET"
        fi
        printf '  After reboot: %skmutil showloaded --list-only | grep MtkWireless%s\n' "$DIM" "$RESET"
        printf '                %sioreg -l -w0 | grep RustSelfTestFailed%s  (expect 0)\n' "$DIM" "$RESET"
    fi
}

# ---- Option 2: Uninstall Flow ----
do_uninstall() {
    select_opencore_dir || return 1
    local cfg="${SELECTED_OC_DIR}/config.plist"
    local kx="${SELECTED_OC_DIR}/Kexts"
    check_opencore_vault "$cfg" || return 1

    write_config_jxa
    local cfg_mtk=""
    cfg_mtk="$(osascript -l JavaScript "${TMP_DIR}/config.js" "$cfg" list-mtk "" 0 0 2>/dev/null || true)"

    local installed=()
    local k
    for k in MtkWirelessWifi.kext MtkWirelessBT.kext; do
        if [[ -d "${kx}/${k}" ]] || printf '%s\n' "$cfg_mtk" | grep -qx "$k"; then
            installed+=("$k")
        fi
    done

    if (( ${#installed[@]} == 0 )); then
        warn "No MtkWireless*.kext bundles or config.plist entries found in ${SELECTED_OC_DIR}."
        return 0
    fi

    local to_remove=()
    if (( ASSUME_YES == 1 || DRY_RUN == 1 )); then
        to_remove=("${installed[@]}")
    else
        printf '\n%sInstalled MtkWireless kexts in %s:%s\n' "$BOLD" "$SELECTED_OC_DIR" "$RESET"
        local idx=0 ver loc
        for k in "${installed[@]}"; do
            idx=$((idx + 1))
            ver="$(kver "${kx}/${k}")"
            if [[ -d "${kx}/${k}" ]]; then
                loc="v${ver:-?}"
            else
                loc="config.plist entry only"
            fi
            printf '  %s%d)%s %s (%s)\n' "$CYAN" "$idx" "$RESET" "$k" "$loc"
        done
        printf '  %sa)%s Remove ALL of the above\n' "$CYAN" "$RESET"

        local ans=""
        prompt_read ans "Choose kext to remove (number or 'a', Enter to cancel): " ""
        [[ -z "$ans" ]] && return 0

        if [[ "$ans" == "a" || "$ans" == "A" ]]; then
            to_remove=("${installed[@]}")
        elif [[ "$ans" =~ ^[0-9]+$ ]] && (( ans >= 1 && ans <= ${#installed[@]} )); then
            to_remove=("${installed[$((ans - 1))]}")
        else
            err "Invalid selection."
            return 1
        fi
    fi

    local rm_wifi=0 rm_bt=0
    for k in "${to_remove[@]}"; do
        [[ "$k" == "MtkWirelessWifi.kext" ]] && rm_wifi=1
        [[ "$k" == "MtkWirelessBT.kext" ]] && rm_bt=1
    done

    local uplan=""
    uplan="$(osascript -l JavaScript "${TMP_DIR}/config.js" "$cfg" uninstall-plan "" "$rm_wifi" "$rm_bt" 2>&1)" || {
        err "Failed to analyze config.plist: ${uplan}"
        return 1
    }

    printf '\n'
    info "Uninstall Plan (${SELECTED_OC_DIR})"
    for k in "${to_remove[@]}"; do
        if [[ -d "${kx}/${k}" ]]; then
            warn "remove  EFI/OC/Kexts/${k} (moved to backup)"
        fi
    done
    local line
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        case "$line" in
            REMOVE:*) warn "config.plist: remove ${line#REMOVE:} from Kernel -> Add" ;;
        esac
    done <<< "$uplan"
    printf '  %sNote:%s Lilu.kext, BlueToolFixup.kext and NVRAM entries are kept untouched.\n' "$DIM" "$RESET"

    if (( DRY_RUN == 1 )); then
        info "Dry run: nothing changed."
        return 0
    fi

    if ! prompt_yn "Remove ${to_remove[*]} from ${SELECTED_OC_DIR}?" "n"; then
        warn "Cancelled. Nothing changed."
        return 0
    fi

    local backup_dir=""
    backup_dir="$(make_backup_dir)"
    cp "$cfg" "${backup_dir}/config.plist" || { err "Cannot back up config.plist to ${backup_dir}"; return 1; }
    ok "Backup saved to ${backup_dir}"

    for k in "${to_remove[@]}"; do
        if [[ -d "${kx}/${k}" ]]; then
            backup_and_remove_kext "${kx}/${k}" "${backup_dir}/Kexts"
            ok "Removed ${k} (moved to backup)"
        fi
    done

    local uout=""
    if ! uout="$(run_efi osascript -l JavaScript "${TMP_DIR}/config.js" "$cfg" uninstall "" "$rm_wifi" "$rm_bt" 2>&1)"; then
        run_efi cp "${backup_dir}/config.plist" "$cfg"
        fix_backup_owner "$backup_dir"
        err "config.plist update failed (restored from backup): ${uout}"
        return 1
    fi
    if ! plutil -lint "$cfg" >/dev/null 2>&1; then
        run_efi cp "${backup_dir}/config.plist" "$cfg"
        fix_backup_owner "$backup_dir"
        err "config.plist invalid after uninstall (restored from backup)."
        return 1
    fi
    fix_backup_owner "$backup_dir"
    ok "Updated ${cfg} (validated with plutil -lint). Reboot macOS to finish."
}

# ---- CLI Arg Parsing ----
usage() {
    cat << EOF
MtkWireless Interactive Installer & Updater (${REPO})

Usage:
  curl -fsSL https://raw.githubusercontent.com/${REPO}/main/scripts/install.sh | bash
  sudo bash -c "\$(curl -fsSL https://raw.githubusercontent.com/${REPO}/main/scripts/install.sh)"
  ./scripts/install.sh [options]

Options:
  --dry-run         show what would change without modifying EFI or config.plist
  --yes, -y         apply changes without asking for confirmation
  --force           reinstall even if the EFI already has the latest version
  --efi DIR         EFI root directory containing EFI/OC (e.g. /Volumes/EFI)
  --oc-dir DIR      OpenCore directory directly (e.g. /Volumes/EFI/EFI/OC)
  --kexts DIR       use MtkWireless*.kext from DIR instead of downloading
  --version TAG     install a specific GitHub Release tag (e.g. v1.1.3)
  --status          show live kext, self-test, Bluetooth and Wi-Fi status and exit
  --uninstall       uninstall MtkWireless kexts from OpenCore EFI
  -h, --help        show this help message
EOF
}

while (( $# > 0 )); do
    case "$1" in
        --dry-run)   DRY_RUN=1; EXPLICIT_NON_MENU=1; shift ;;
        --yes|-y)    ASSUME_YES=1; EXPLICIT_NON_MENU=1; shift ;;
        --force)     FORCE=1; EXPLICIT_NON_MENU=1; shift ;;
        --efi)       PRESET_OC_DIR="${2:?missing DIR for --efi}/EFI/OC"; EXPLICIT_NON_MENU=1; shift 2 ;;
        --oc-dir)    PRESET_OC_DIR="${2:?missing DIR for --oc-dir}"; EXPLICIT_NON_MENU=1; shift 2 ;;
        --kexts)     KEXT_SRC="${2:?missing DIR for --kexts}"; EXPLICIT_NON_MENU=1; shift 2 ;;
        --version)   TAG="${2:?missing TAG for --version}"; EXPLICIT_NON_MENU=1; shift 2 ;;
        --status)    ACTION="status"; shift ;;
        --uninstall) ACTION="uninstall"; shift ;;
        -h|--help)   usage; exit 0 ;;
        *)           err "Unknown option: $1"; usage >&2; exit 2 ;;
    esac
done

require_tools

if [[ "$(uname -s)" != "Darwin" ]]; then
    err "MtkWireless installer only runs on macOS."
    exit 1
fi

detect_system
detect_hardware

if [[ "$ACTION" == "status" ]]; then
    show_detailed_status
    exit 0
fi

if [[ "$ACTION" == "uninstall" ]]; then
    print_banner
    do_uninstall
    exit $?
fi

if (( EXPLICIT_NON_MENU == 1 )); then
    print_banner
    do_install_update
    exit $?
fi

if ! has_tty; then
    print_banner
    err "Interactive menu requires a terminal (/dev/tty). Pass --status, --dry-run, or --yes for non-interactive use."
    exit 1
fi

# ---- Interactive Main Menu ----
while true; do
    print_banner
    printf '  %s1)%s Install / Update MtkWireless kexts from GitHub Releases\n' "$CYAN" "$RESET"
    printf '  %s2)%s Uninstall MtkWireless kexts from OpenCore EFI\n' "$CYAN" "$RESET"
    printf '  %s3)%s Show live status (kexts, RustSelfTestFailed, Bluetooth, Wi-Fi)\n' "$CYAN" "$RESET"
    printf '  %s0)%s Exit\n\n' "$CYAN" "$RESET"

    choice=""
    prompt_read choice "Select an option [1]: " "1"
    case "$choice" in
        1) do_install_update || true ;;
        2) do_uninstall || true ;;
        3) show_detailed_status ;;
        0|q|Q) exit 0 ;;
        *) warn "Invalid option: ${choice}" ;;
    esac
    echo ""
    prompt_read _ "Press Enter to continue..." ""
done
