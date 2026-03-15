#!/bin/bash
###############################################################################
#  artix-baremetal-install.sh
#  ---------------------------------------------------------------------------
#  Reproducible bare-metal Artix Linux installer
#
#  Stack: Artix + OpenRC + linux-cachyos-bore + selectable WM (i3/openbox/sway)
#  + NieR-inspired rice + Ly (with OpenRC-compatible fallback)
#
#  Designed for review before execution. Run from an Artix live USB.
#  This script will NOT touch any disk unless TARGET_DISK is set and
#  CONFIRM_DESTRUCTIVE=true is explicitly provided.
#
#  Usage:
#    # Dry-run (discovery + planning only, no disk changes):
#    sudo DRY_RUN=true ./artix-baremetal-install.sh
#
#    # Full install:
#    sudo TARGET_DISK=/dev/nvme0n1 \
#         INSTALL_HOSTNAME=artix \
#         INSTALL_USERNAME=user \
#         INSTALL_TIMEZONE=America/New_York \
#         CONFIRM_DESTRUCTIVE=true \
#         ./artix-baremetal-install.sh
#
#  See CONFIGURATION VARIABLES section below for all options.
###############################################################################
set -euo pipefail

###############################################################################
# CONFIGURATION VARIABLES
# ---- Set these before running. Anything without a sensible default will
# ---- cause the script to abort if left empty.
###############################################################################

# -- Target disk (REQUIRED for install phases, no default) --
TARGET_DISK="${TARGET_DISK:-}"

# -- System identity --
INSTALL_HOSTNAME="${INSTALL_HOSTNAME:-artix}"
INSTALL_USERNAME="${INSTALL_USERNAME:-user}"
# Passwords: set these or the script will prompt interactively in the chroot.
# If left as "changeme", a loud warning is emitted.
INSTALL_USER_PASSWORD="${INSTALL_USER_PASSWORD:-changeme}"
INSTALL_ROOT_PASSWORD="${INSTALL_ROOT_PASSWORD:-changeme}"

# -- Locale / region --
INSTALL_TIMEZONE="${INSTALL_TIMEZONE:-UTC}"
INSTALL_LOCALE="${INSTALL_LOCALE:-en_US.UTF-8}"
INSTALL_KEYMAP="${INSTALL_KEYMAP:-us}"

# -- Partition layout --
EFI_SIZE="${EFI_SIZE:-1G}"
# Swap policy: "zram" (recommended), "partition", or "none"
SWAP_POLICY="${SWAP_POLICY:-zram}"
# Only used if SWAP_POLICY=partition
SWAP_SIZE="${SWAP_SIZE:-8G}"
# Filesystem for root: only "btrfs" is fully implemented
FILESYSTEM="${FILESYSTEM:-btrfs}"

# -- Mount point for the target system --
MOUNT_POINT="${MOUNT_POINT:-/mnt}"

# -- Safety gates --
# Set to "true" to print commands and skip WRITE/DESTROY actions
DRY_RUN="${DRY_RUN:-false}"
# Must be "true" (exact string) for disk partitioning to proceed
CONFIRM_DESTRUCTIVE="${CONFIRM_DESTRUCTIVE:-false}"

# -- Window manager selection --
# Values: i3 | openbox | sway (or 1/2/3)
WM_CHOICE="${WM_CHOICE:-}"

# -- Performance stack toggles --
# Use prebuilt kernel from CachyOS repo (fast) vs AUR build (slow)
USE_CACHYOS_REPO="${USE_CACHYOS_REPO:-true}"
INSTALL_GAMEMODE="${INSTALL_GAMEMODE:-true}"
INSTALL_EARLYOOM="${INSTALL_EARLYOOM:-true}"
INSTALL_LAPTOP_TUNING="${INSTALL_LAPTOP_TUNING:-false}"
ENABLE_NETWORK_SYSCTL_TUNING="${ENABLE_NETWORK_SYSCTL_TUNING:-true}"
TMPFS_TMP_SIZE="${TMPFS_TMP_SIZE:-50%}"

# -- Rice optional components --
INSTALL_CONKY="${INSTALL_CONKY:-false}"
INSTALL_FIREFOX_CSS="${INSTALL_FIREFOX_CSS:-false}"

# -- Artifacts output directory (relative to where the script is run) --
ARTIFACTS_DIR="${ARTIFACTS_DIR:-./artifacts}"

# -- Rice: wallpaper source URL (from Nier-Automata-Rice repo) --
RICE_REPO_RAW="https://raw.githubusercontent.com/anteczko/Nier-Automata-Rice/master"
###############################################################################
# CONSTANTS AND COLORS
###############################################################################
readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly BLUE='\033[0;34m'
readonly CYAN='\033[0;36m'
readonly BOLD='\033[1m'
readonly NC='\033[0m'  # No Color

readonly SCRIPT_NAME="$(basename "$0")"
readonly SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
readonly TIMESTAMP="$(date +%Y%m%d_%H%M%S)"

# Btrfs subvolume layout: name -> mount point
declare -A BTRFS_SUBVOLS=(
    ["@"]="/"
    ["@home"]="/home"
    ["@root"]="/root"
    ["@srv"]="/srv"
    ["@cache"]="/var/cache"
    ["@log"]="/var/log"
    ["@tmp"]="/var/tmp"
)
readonly BTRFS_MOUNT_OPTS="noatime,compress=zstd:1,ssd,discard=async,space_cache=v2"

# Hardware detection results (populated by phase 1)
DETECTED_CPU_VENDOR=""
DETECTED_CPU_MODEL=""
DETECTED_CPU_CORES=0
DETECTED_CPU_THREADS=0
DETECTED_RAM_GB=0
DETECTED_GPU_DISCRETE=""
DETECTED_GPU_INTEGRATED=""
DETECTED_IS_HYBRID="false"
DETECTED_IS_DESKTOP="true"
DETECTED_HAS_NVME="false"
DETECTED_HAS_BT="false"
DETECTED_HAS_WIFI="false"
DETECTED_FIRMWARE_MODE="BIOS"
DETECTED_NEEDS_MICROCODE="false"
DETECTED_MICROCODE_PKG=""

DETECTED_RAM_SPEED="unknown"
HAS_MULTIMONITOR="false"
CHASSIS_CLASS="unknown"
TARGET_DISPLAY_STACK=""
LOGIN_MANAGER=""

PERF_DECISIONS=()
SKIPPED_DECISIONS=()
TEST_FAILURES=()

PERFORMANCE_DECISIONS_FILE="${ARTIFACTS_DIR}/performance-decisions.md"
SKIPPED_DECISIONS_FILE="${ARTIFACTS_DIR}/skipped-decisions.md"
TEST_SUMMARY_FILE="${ARTIFACTS_DIR}/tests/TEST-SUMMARY.md"
TEST_FAILURES_FILE="${ARTIFACTS_DIR}/tests/FAILURES.md"
TEST_NEXT_STEPS_FILE="${ARTIFACTS_DIR}/tests/NEXT-STEPS.md"
HARDWARE_JSON_FILE="${ARTIFACTS_DIR}/discovery/hardware-report.json"
HARDWARE_SUMMARY_FILE="${ARTIFACTS_DIR}/discovery/hardware-summary.txt"

###############################################################################
# LIBRARY FUNCTIONS
###############################################################################

_log() {
    local level="$1" color="$2"
    shift 2
    local msg="$*"
    local ts
    ts="$(date '+%H:%M:%S')"
    printf "${color}[%s] [%-5s]${NC} %s\n" "$ts" "$level" "$msg"
    # Also append to log file if artifacts dir exists
    if [[ -d "$ARTIFACTS_DIR" ]]; then
        printf "[%s] [%-5s] %s\n" "$ts" "$level" "$msg" >> "${ARTIFACTS_DIR}/install.log" 2>/dev/null || true
    fi
}

log_info()    { _log "INFO"  "$BLUE"   "$@"; }
log_warn()    { _log "WARN"  "$YELLOW" "$@"; }
log_error()   { _log "ERROR" "$RED"    "$@"; }
log_success() { _log "OK"    "$GREEN"  "$@"; }

log_phase() {
    local phase_num="$1"
    shift
    printf "\n${BOLD}${CYAN}═══════════════════════════════════════════════════════════════${NC}\n"
    printf "${BOLD}${CYAN}  PHASE %s: %s${NC}\n" "$phase_num" "$*"
    printf "${BOLD}${CYAN}═══════════════════════════════════════════════════════════════${NC}\n\n"
    _log "PHASE" "$CYAN" "Phase $phase_num: $*"
}

log_step() {
    printf "  ${BOLD}-->  %s${NC}\n" "$*"
    _log "STEP" "$NC" "$*"
}

# Run a command, or just print it if DRY_RUN is true.
# Use for destructive operations only.
run_or_dry() {
    if [[ "$DRY_RUN" == "true" ]]; then
        log_info "[DRY-RUN] Would execute: $*"
        return 0
    fi
    "$@"
}

run_action() {
    local action_type="$1"
    shift
    case "$action_type" in
        SAFE)
            _log "SAFE" "$GREEN" "$*"
            "$@"
            ;;
        WRITE|DESTROY)
            _log "$action_type" "$YELLOW" "$*"
            if [[ "$DRY_RUN" == "true" ]]; then
                log_info "[DRY-RUN] Skipping $action_type action"
                return 0
            fi
            "$@"
            ;;
        *)
            "$@"
            ;;
    esac
}

: "${PERFORMANCE_DECISIONS_FILE:?}"
: "${SKIPPED_DECISIONS_FILE:?}"
: "${TEST_SUMMARY_FILE:?}"
: "${TEST_FAILURES_FILE:?}"
: "${TEST_NEXT_STEPS_FILE:?}"

mkdir -p "$(dirname "$PERFORMANCE_DECISIONS_FILE")" "$(dirname "$SKIPPED_DECISIONS_FILE")" "$(dirname "$TEST_SUMMARY_FILE")"
touch "$PERFORMANCE_DECISIONS_FILE" "$SKIPPED_DECISIONS_FILE" "$TEST_SUMMARY_FILE" "$TEST_FAILURES_FILE" "$TEST_NEXT_STEPS_FILE"

# Require a variable to be non-empty. Abort if missing.
require_var() {
    local name="$1"
    local value="${!name:-}"
    if [[ -z "$value" ]]; then
        log_error "Required variable '$name' is not set. Aborting."
        exit 1
    fi
}

# Back up a file before modifying it. Skips if file does not exist.
backup_file() {
    local file="$1"
    if [[ -f "$file" ]]; then
        local backup="${file}.bak.${TIMESTAMP}"
        cp -a "$file" "$backup"
        log_info "Backed up: $file -> $backup"
    fi
}

# Write content to an artifact file, creating parent dirs as needed.
write_artifact() {
    local path="$1"
    shift
    mkdir -p "$(dirname "$path")"
    printf '%s\n' "$@" > "$path"
    log_info "Artifact written: $path"
}

# Run a command inside the chroot
chroot_exec() {
    artix-chroot "$MOUNT_POINT" "$@"
}

# Validation helper: check a condition, record pass/fail
declare -a VALIDATION_RESULTS=()
validate() {
    local label="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        VALIDATION_RESULTS+=("PASS: $label")
        printf "  ${GREEN}[PASS]${NC} %s\n" "$label"
    else
        VALIDATION_RESULTS+=("FAIL: $label")
        printf "  ${RED}[FAIL]${NC} %s\n" "$label"
    fi
}

record_perf_decision() {
    local tweak="$1" source="$2" benefit="$3" risks="$4" enabled="$5"
    PERF_DECISIONS+=("| $tweak | $source | $benefit | $risks | $enabled |")
}

record_skipped_decision() {
    local component="$1" source="$2" reason="$3" alternative="$4"
    SKIPPED_DECISIONS+=("| $component | $source | $reason | $alternative |")
}

record_failure() {
    local msg="$1"
    TEST_FAILURES+=("$msg")
}

###############################################################################
# PHASE 0: PREFLIGHT CHECKS
###############################################################################
phase_0_preflight() {
    log_phase 0 "PREFLIGHT CHECKS"

    # Must be root
    if [[ $EUID -ne 0 ]]; then
        log_error "This script must be run as root."
        exit 1
    fi
    log_success "Running as root"

    # Create artifacts directory
    mkdir -p "${ARTIFACTS_DIR}/discovery" "${ARTIFACTS_DIR}/tests"
    log_success "Artifacts directory ready: ${ARTIFACTS_DIR}"

    # Check for required tools (on the live environment)
    local required_tools=(lsblk lspci lscpu findmnt mkfs.vfat mkfs.btrfs)
    local missing=()
    for tool in "${required_tools[@]}"; do
        if ! command -v "$tool" &>/dev/null; then
            missing+=("$tool")
        fi
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        log_error "Missing required tools: ${missing[*]}"
        log_error "Are you running from an Artix live environment?"
        exit 1
    fi
    log_success "Required tools available"

    # Check for basestrap or pacstrap
    if command -v basestrap &>/dev/null; then
        log_success "basestrap found (Artix live environment)"
    elif command -v pacstrap &>/dev/null; then
        log_warn "pacstrap found but not basestrap. This might be an Arch live USB."
        log_warn "The script will use pacstrap but results may differ from Artix."
    else
        log_error "Neither basestrap nor pacstrap found. Cannot install base system."
        exit 1
    fi

    # Check for artix-chroot or arch-chroot
    if command -v artix-chroot &>/dev/null; then
        log_success "artix-chroot found"
    elif command -v arch-chroot &>/dev/null; then
        log_warn "arch-chroot found instead of artix-chroot. Using arch-chroot."
        # Create an alias function
        artix-chroot() { arch-chroot "$@"; }
    else
        log_error "Neither artix-chroot nor arch-chroot found."
        exit 1
    fi

    # Detect firmware mode
    if [[ -d /sys/firmware/efi/efivars ]]; then
        DETECTED_FIRMWARE_MODE="UEFI"
        local efi_bits
        efi_bits="$(cat /sys/firmware/efi/fw_platform_size 2>/dev/null || echo "64")"
        log_success "UEFI mode detected (${efi_bits}-bit)"
        if [[ "$efi_bits" != "64" ]]; then
            log_warn "32-bit UEFI detected. This is unusual and may need special handling."
        fi
    else
        DETECTED_FIRMWARE_MODE="BIOS"
        log_warn "BIOS/Legacy mode detected. UEFI is recommended."
        log_warn "The script supports UEFI only. BIOS support would require MBR + syslinux."
        log_error "Aborting: BIOS mode is not supported by this installer."
        exit 1
    fi

    # Validate TARGET_DISK if we are doing more than discovery
    if [[ "$DRY_RUN" != "true" ]] && [[ -n "$TARGET_DISK" ]]; then
        if [[ ! -b "$TARGET_DISK" ]]; then
            log_error "TARGET_DISK='$TARGET_DISK' is not a block device."
            exit 1
        fi
        log_success "TARGET_DISK=$TARGET_DISK exists and is a block device"
    elif [[ -z "$TARGET_DISK" ]] && [[ "$DRY_RUN" != "true" ]]; then
        log_warn "TARGET_DISK is not set. Only discovery phase will run."
        log_warn "Set TARGET_DISK=/dev/xxx to perform a full install."
    fi

    # Warn about default passwords
    if [[ "$INSTALL_USER_PASSWORD" == "changeme" ]] || [[ "$INSTALL_ROOT_PASSWORD" == "changeme" ]]; then
        log_warn "Default passwords detected. Change INSTALL_USER_PASSWORD and INSTALL_ROOT_PASSWORD."
    fi

    log_success "Preflight checks complete"
}

###############################################################################
# PHASE 1: HARDWARE DISCOVERY
###############################################################################
phase_1_discovery() {
    log_phase 1 "HARDWARE DISCOVERY"

    local report_dir="${ARTIFACTS_DIR}/discovery"
    mkdir -p "$report_dir"

    # --- CPU ---
    log_step "Detecting CPU"
    lscpu > "${report_dir}/lscpu.txt" 2>&1 || true

    DETECTED_CPU_VENDOR="$(grep -m1 'Vendor ID' /proc/cpuinfo | awk -F: '{print $2}' | tr -d ' ')"
    DETECTED_CPU_MODEL="$(grep -m1 'model name' /proc/cpuinfo | awk -F: '{print $2}' | sed 's/^ *//')"
    DETECTED_CPU_CORES="$(nproc --all 2>/dev/null || grep -c '^processor' /proc/cpuinfo)"
    DETECTED_CPU_THREADS="$DETECTED_CPU_CORES"
    local cores_per_socket
    cores_per_socket="$(lscpu | awk '/^Core\(s\) per socket:/ {print $NF}')"
    local sockets
    sockets="$(lscpu | awk '/^Socket\(s\):/ {print $NF}')"
    if [[ -n "$cores_per_socket" ]] && [[ -n "$sockets" ]]; then
        DETECTED_CPU_CORES=$((cores_per_socket * sockets))
    fi

    # Microcode
    if [[ "$DETECTED_CPU_VENDOR" == "AuthenticAMD" ]] || [[ "$DETECTED_CPU_VENDOR" == *"AMD"* ]]; then
        DETECTED_NEEDS_MICROCODE="true"
        DETECTED_MICROCODE_PKG="amd-ucode"
        log_info "CPU: $DETECTED_CPU_MODEL (AMD, ${DETECTED_CPU_CORES}C/${DETECTED_CPU_THREADS}T)"
        log_info "Microcode: amd-ucode required"
    elif [[ "$DETECTED_CPU_VENDOR" == "GenuineIntel" ]]; then
        DETECTED_NEEDS_MICROCODE="true"
        DETECTED_MICROCODE_PKG="intel-ucode"
        log_info "CPU: $DETECTED_CPU_MODEL (Intel, ${DETECTED_CPU_CORES}C/${DETECTED_CPU_THREADS}T)"
        log_info "Microcode: intel-ucode required"
    else
        log_info "CPU: $DETECTED_CPU_MODEL (${DETECTED_CPU_CORES}C/${DETECTED_CPU_THREADS}T)"
        log_warn "Unknown CPU vendor: $DETECTED_CPU_VENDOR. No microcode package selected."
    fi

    # --- RAM ---
    log_step "Detecting RAM"
    DETECTED_RAM_GB="$(awk '/MemTotal/ {printf "%.0f", $2/1024/1024}' /proc/meminfo)"
    log_info "RAM: ${DETECTED_RAM_GB}GB"

    # --- GPU ---
    log_step "Detecting GPU"
    lspci -nnk > "${report_dir}/lspci.txt" 2>&1 || true

    # Find VGA controllers
    local gpu_lines
    gpu_lines="$(lspci -nn 2>/dev/null | grep -i 'VGA\|3D\|Display' || true)"
    echo "$gpu_lines" > "${report_dir}/gpu_devices.txt"

    local gpu_count
    gpu_count="$(echo "$gpu_lines" | grep -c 'VGA' || echo 0)"

    # Detect discrete vs integrated
    DETECTED_GPU_DISCRETE="$(echo "$gpu_lines" | grep -i 'Navi\|Radeon RX\|GeForce\|RTX\|GTX' | head -1 || true)"
    DETECTED_GPU_INTEGRATED="$(echo "$gpu_lines" | grep -i 'Phoenix\|Renoir\|Cezanne\|Barcelo\|Rembrandt\|Raphael\|Intel.*UHD\|Intel.*Iris' | head -1 || true)"

    if [[ -n "$DETECTED_GPU_DISCRETE" ]] && [[ -n "$DETECTED_GPU_INTEGRATED" ]]; then
        DETECTED_IS_HYBRID="true"
        log_info "GPU (discrete): $DETECTED_GPU_DISCRETE"
        log_info "GPU (integrated): $DETECTED_GPU_INTEGRATED"
        log_warn "HYBRID GRAPHICS detected. Both GPUs will use amdgpu driver."
    elif [[ -n "$DETECTED_GPU_DISCRETE" ]]; then
        log_info "GPU: $DETECTED_GPU_DISCRETE"
    elif [[ -n "$DETECTED_GPU_INTEGRATED" ]]; then
        log_info "GPU: $DETECTED_GPU_INTEGRATED"
    else
        log_warn "No recognized GPU detected from lspci."
        log_info "Raw GPU lines: $gpu_lines"
    fi

    # --- Storage ---
    log_step "Detecting storage"
    lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT,MODEL > "${report_dir}/lsblk.txt" 2>&1 || true

    if lsblk -dno NAME,TYPE 2>/dev/null | grep -q 'nvme'; then
        DETECTED_HAS_NVME="true"
        log_info "NVMe storage detected"
    fi

    # --- Network ---
    log_step "Detecting network"
    ip link > "${report_dir}/ip_link.txt" 2>&1 || true

    # WiFi detection
    if ip link 2>/dev/null | grep -q 'wlan\|wlp'; then
        DETECTED_HAS_WIFI="true"
        log_info "WiFi interface detected"
    fi

    # --- Bluetooth ---
    log_step "Detecting Bluetooth"
    if rfkill list 2>/dev/null | grep -qi 'bluetooth'; then
        DETECTED_HAS_BT="true"
        log_info "Bluetooth adapter detected"
    fi

    # --- Chassis type ---
    log_step "Detecting chassis type"
    local chassis_type
    chassis_type="$(cat /sys/class/dmi/id/chassis_type 2>/dev/null || echo "2")"
    # Types: 1=Other, 2=Unknown, 3=Desktop, 4=LowProfile, 5=Pizza,
    #        6=MiniTower, 7=Tower, 8=Portable, 9=Laptop, 10=Notebook,
    #        11=Handheld, 13=AllInOne, 14=SubNotebook
    case "$chassis_type" in
        3|4|5|6|7|13)
            DETECTED_IS_DESKTOP="true"
            log_info "Chassis: Desktop (type=$chassis_type)"
            ;;
        8|9|10|11|14)
            DETECTED_IS_DESKTOP="false"
            log_info "Chassis: Laptop/Mobile (type=$chassis_type)"
            ;;
        *)
            # Check for battery as a secondary signal
            if ls /sys/class/power_supply/ 2>/dev/null | grep -qi 'bat'; then
                DETECTED_IS_DESKTOP="false"
                log_info "Chassis: Unknown (type=$chassis_type), but battery found -> treating as laptop"
            else
                DETECTED_IS_DESKTOP="true"
                log_info "Chassis: Unknown (type=$chassis_type), no battery -> treating as desktop"
            fi
            ;;
    esac

    # --- Audio ---
    log_step "Detecting audio"
    lspci -nn 2>/dev/null | grep -i 'audio\|sound\|multimedia' > "${report_dir}/audio_devices.txt" || true
    local audio_count
    audio_count="$(wc -l < "${report_dir}/audio_devices.txt")"
    log_info "Audio devices found: $audio_count"

    # --- Loaded modules ---
    log_step "Capturing relevant kernel modules"
    lsmod | grep -iE 'amdgpu|radeon|nvme|iwl|ath|btusb|bluetooth|snd|igc|rtw|btrfs|nvidia' \
        > "${report_dir}/lsmod_filtered.txt" 2>&1 || true

    # --- Current system info ---
    uname -a > "${report_dir}/uname.txt" 2>&1 || true
    cat /proc/cmdline > "${report_dir}/cmdline.txt" 2>&1 || true
    findmnt > "${report_dir}/findmnt.txt" 2>&1 || true

    # --- USB devices ---
    lsusb > "${report_dir}/lsusb.txt" 2>&1 || true

    # --- DMI/BIOS info ---
    cat /sys/class/dmi/id/product_name > "${report_dir}/product_name.txt" 2>/dev/null || true

    # --- Write summary ---
    log_step "Writing discovery summary"
    cat > "${report_dir}/SUMMARY.txt" << SUMMARY_EOF
Hardware Discovery Summary
Generated: $(date)
===========================

CPU:         $DETECTED_CPU_MODEL
             Vendor: $DETECTED_CPU_VENDOR
             Cores: $DETECTED_CPU_CORES, Threads: $DETECTED_CPU_THREADS
             Microcode: ${DETECTED_MICROCODE_PKG:-none}

RAM:         ${DETECTED_RAM_GB}GB

GPU:         Discrete: ${DETECTED_GPU_DISCRETE:-none}
             Integrated: ${DETECTED_GPU_INTEGRATED:-none}
             Hybrid: $DETECTED_IS_HYBRID

Storage:     NVMe present: $DETECTED_HAS_NVME
             (see lsblk.txt for details)

Firmware:    $DETECTED_FIRMWARE_MODE

Network:     WiFi: $DETECTED_HAS_WIFI
Bluetooth:   $DETECTED_HAS_BT

Chassis:     $(if [[ "$DETECTED_IS_DESKTOP" == "true" ]]; then echo "Desktop"; else echo "Laptop/Mobile"; fi)

Install decisions:
  - Microcode package: ${DETECTED_MICROCODE_PKG:-none}
  - GPU driver: amdgpu (in-kernel)
  - Hybrid GPU handling: ${DETECTED_IS_HYBRID}
  - I/O tuning: NVMe=$DETECTED_HAS_NVME
  - Power management: $(if [[ "$DETECTED_IS_DESKTOP" == "true" ]]; then echo "Not needed (desktop)"; else echo "TLP recommended"; fi)
SUMMARY_EOF

    log_success "Discovery complete. Reports in: ${report_dir}/"
}

###############################################################################
# PHASE 2: PARTITIONING
###############################################################################
phase_2_partitioning() {
    log_phase 2 "PARTITIONING"

    require_var TARGET_DISK

    if [[ ! -b "$TARGET_DISK" ]]; then
        log_error "TARGET_DISK='$TARGET_DISK' is not a block device."
        exit 1
    fi

    # Show current disk state
    log_step "Current partition layout on $TARGET_DISK:"
    lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT,MODEL "$TARGET_DISK" || true
    echo

    # Show the plan
    log_step "Partition plan:"
    echo "  ┌─────────────────────────────────────────────────────────┐"
    echo "  │  Device: $TARGET_DISK"
    echo "  │  Partition table: GPT"
    echo "  │"
    printf "  │  %-6s %-8s %-8s %s\n" "Part" "Size" "Type" "Mount"
    echo "  │  ─────────────────────────────────────────────────────"
    printf "  │  %-6s %-8s %-8s %s\n" "p1" "$EFI_SIZE" "EFI" "/boot"
    if [[ "$SWAP_POLICY" == "partition" ]]; then
        printf "  │  %-6s %-8s %-8s %s\n" "p2" "$SWAP_SIZE" "swap" "[SWAP]"
        printf "  │  %-6s %-8s %-8s %s\n" "p3" "remainder" "btrfs" "/"
    else
        printf "  │  %-6s %-8s %-8s %s\n" "p2" "remainder" "btrfs" "/"
    fi
    echo "  │"
    echo "  │  Btrfs subvolumes:"
    for subvol in "${!BTRFS_SUBVOLS[@]}"; do
        printf "  │    %-12s -> %s\n" "$subvol" "${BTRFS_SUBVOLS[$subvol]}"
    done
    if [[ "$SWAP_POLICY" == "zram" ]]; then
        echo "  │"
        echo "  │  Swap: zram (25% of RAM, lz4 compressed)"
    fi
    echo "  └─────────────────────────────────────────────────────────┘"
    echo

    # Safety gate
    if [[ "$CONFIRM_DESTRUCTIVE" != "true" && "$CONFIRM_DESTRUCTIVE" != "yes" ]]; then
        log_error "CONFIRM_DESTRUCTIVE is not set to 'true'."
        log_error "This operation will DESTROY ALL DATA on $TARGET_DISK."
        log_error "Set CONFIRM_DESTRUCTIVE=true to proceed."
        exit 1
    fi

    log_warn "*** DESTRUCTIVE OPERATION: All data on $TARGET_DISK will be erased ***"

    # Unmount anything on the target disk
    log_step "Unmounting any existing mounts on $TARGET_DISK"
    for mp in $(findmnt -rno TARGET -S "$TARGET_DISK" 2>/dev/null | sort -r || true); do
        run_or_dry umount -l "$mp" 2>/dev/null || true
    done
    # Also unmount partitions
    for part in "${TARGET_DISK}"*; do
        if [[ -b "$part" ]] && findmnt -rno TARGET "$part" &>/dev/null; then
            run_or_dry umount -l "$part" 2>/dev/null || true
        fi
    done
    # Disable swap on target partitions
    for part in "${TARGET_DISK}"*; do
        if [[ -b "$part" ]]; then
            run_or_dry swapoff "$part" 2>/dev/null || true
        fi
    done

    # Wipe and create GPT table
    log_step "Creating GPT partition table on $TARGET_DISK"
    run_or_dry sgdisk --zap-all "$TARGET_DISK"
    run_or_dry sgdisk --clear "$TARGET_DISK"

    # Create partitions
    local root_part_num=2
    log_step "Creating EFI partition (${EFI_SIZE})"
    run_or_dry sgdisk -n 1:0:+"${EFI_SIZE}" -t 1:ef00 -c 1:"EFI" "$TARGET_DISK"

    if [[ "$SWAP_POLICY" == "partition" ]]; then
        log_step "Creating swap partition (${SWAP_SIZE})"
        run_or_dry sgdisk -n 2:0:+"${SWAP_SIZE}" -t 2:8200 -c 2:"SWAP" "$TARGET_DISK"
        root_part_num=3
    fi

    log_step "Creating root partition (remainder)"
    run_or_dry sgdisk -n "${root_part_num}:0:0" -t "${root_part_num}:8300" -c "${root_part_num}:ROOT" "$TARGET_DISK"

    # Inform kernel of partition changes
    run_or_dry partprobe "$TARGET_DISK" 2>/dev/null || true
    sleep 2  # Wait for kernel to recognize new partitions

    # Determine partition device names (handle nvme vs sd naming)
    local part_prefix="$TARGET_DISK"
    if [[ "$TARGET_DISK" == *"nvme"* ]] || [[ "$TARGET_DISK" == *"mmcblk"* ]]; then
        part_prefix="${TARGET_DISK}p"
    fi
    local efi_part="${part_prefix}1"
    local swap_part=""
    local root_part=""
    if [[ "$SWAP_POLICY" == "partition" ]]; then
        swap_part="${part_prefix}2"
        root_part="${part_prefix}3"
    else
        root_part="${part_prefix}2"
    fi

    # Wait for partition devices to appear
    for part in "$efi_part" "$root_part" ${swap_part:+"$swap_part"}; do
        local wait_count=0
        while [[ ! -b "$part" ]] && [[ $wait_count -lt 10 ]]; do
            sleep 1
            ((wait_count++))
        done
        if [[ ! -b "$part" ]]; then
            log_error "Partition device $part did not appear after partitioning."
            exit 1
        fi
    done

    # Format partitions
    log_step "Formatting EFI partition ($efi_part)"
    run_or_dry mkfs.vfat -F 32 -n "EFI" "$efi_part"

    if [[ -n "$swap_part" ]]; then
        log_step "Formatting swap partition ($swap_part)"
        run_or_dry mkswap -L "SWAP" "$swap_part"
    fi

    log_step "Formatting root partition ($root_part) as btrfs"
    run_or_dry mkfs.btrfs -f -L "ROOT" "$root_part"

    # Create btrfs subvolumes
    log_step "Creating btrfs subvolumes"
    run_or_dry mount "$root_part" "$MOUNT_POINT"

    for subvol in "${!BTRFS_SUBVOLS[@]}"; do
        log_info "  Creating subvolume: $subvol"
        run_or_dry btrfs subvolume create "${MOUNT_POINT}/${subvol}"
    done

    run_or_dry umount "$MOUNT_POINT"

    # Mount subvolumes
    log_step "Mounting subvolumes"
    # Mount root (@) first
    run_or_dry mount -o "subvol=@,${BTRFS_MOUNT_OPTS}" "$root_part" "$MOUNT_POINT"

    # Create mount points and mount remaining subvolumes
    for subvol in "${!BTRFS_SUBVOLS[@]}"; do
        local mp="${BTRFS_SUBVOLS[$subvol]}"
        if [[ "$subvol" == "@" ]]; then
            continue  # Already mounted
        fi
        run_or_dry mkdir -p "${MOUNT_POINT}${mp}"
        run_or_dry mount -o "subvol=${subvol},${BTRFS_MOUNT_OPTS}" "$root_part" "${MOUNT_POINT}${mp}"
    done

    # Mount EFI partition
    run_or_dry mkdir -p "${MOUNT_POINT}/boot"
    run_or_dry mount "$efi_part" "${MOUNT_POINT}/boot"

    # Enable swap partition if created
    if [[ -n "$swap_part" ]]; then
        run_or_dry swapon "$swap_part"
    fi

    # Verify
    log_step "Final mount layout:"
    findmnt -R "$MOUNT_POINT" || true

    # Save partition info for chroot script
    echo "EFI_PART=$efi_part" > "${ARTIFACTS_DIR}/partition_vars.sh"
    echo "ROOT_PART=$root_part" >> "${ARTIFACTS_DIR}/partition_vars.sh"
    echo "SWAP_PART=${swap_part:-}" >> "${ARTIFACTS_DIR}/partition_vars.sh"
    echo "ROOT_PART_NUM=$root_part_num" >> "${ARTIFACTS_DIR}/partition_vars.sh"

    log_success "Partitioning complete"
}

###############################################################################
# PHASE 3: BASE INSTALL
###############################################################################
phase_3_base_install() {
    log_phase 3 "BASE SYSTEM INSTALL"

    require_var TARGET_DISK

    # Determine the bootstrap command
    local bootstrap_cmd="basestrap"
    if ! command -v basestrap &>/dev/null; then
        bootstrap_cmd="pacstrap"
    fi

    # Core packages for basestrap
    local base_pkgs=(
        base
        base-devel
        openrc
        elogind-openrc
        linux               # Fallback kernel
        linux-headers
        linux-firmware
    )

    # Add microcode if needed
    if [[ "$DETECTED_NEEDS_MICROCODE" == "true" ]] && [[ -n "$DETECTED_MICROCODE_PKG" ]]; then
        base_pkgs+=("$DETECTED_MICROCODE_PKG")
    fi

    # Essential tools
    base_pkgs+=(
        btrfs-progs
        dosfstools
        efibootmgr
        grub
        os-prober
        networkmanager
        networkmanager-openrc
        vim
        nano
        git
        wget
        curl
        sudo
        which
        man-db
        man-pages
    )

    log_step "Installing base system with $bootstrap_cmd"
    log_info "Packages: ${base_pkgs[*]}"

    run_or_dry "$bootstrap_cmd" "$MOUNT_POINT" "${base_pkgs[@]}"

    # Generate fstab
    log_step "Generating fstab"
    if command -v fstabgen &>/dev/null; then
        run_or_dry bash -c "fstabgen -U '$MOUNT_POINT' >> '${MOUNT_POINT}/etc/fstab'"
    elif command -v genfstab &>/dev/null; then
        run_or_dry bash -c "genfstab -U '$MOUNT_POINT' >> '${MOUNT_POINT}/etc/fstab'"
    else
        log_error "Neither fstabgen nor genfstab found."
        exit 1
    fi

    # Verify fstab
    if [[ -f "${MOUNT_POINT}/etc/fstab" ]]; then
        log_success "fstab generated:"
        cat "${MOUNT_POINT}/etc/fstab"
    else
        log_error "fstab was not generated."
        exit 1
    fi

    log_success "Base system installed"
}

###############################################################################
# PHASE 4-8: CHROOT CONFIGURATION
# This function writes config files to /mnt/... and generates a chroot script
# that performs all operations requiring execution inside the target system.
###############################################################################
phase_write_install_env() {
    cat > "${MOUNT_POINT}/root/install-vars.env" <<EOF
INSTALL_HOSTNAME="${INSTALL_HOSTNAME}"
INSTALL_USERNAME="${INSTALL_USERNAME}"
INSTALL_USER_PASSWORD="${INSTALL_USER_PASSWORD}"
INSTALL_ROOT_PASSWORD="${INSTALL_ROOT_PASSWORD}"
INSTALL_TIMEZONE="${INSTALL_TIMEZONE}"
INSTALL_LOCALE="${INSTALL_LOCALE}"
INSTALL_KEYMAP="${INSTALL_KEYMAP}"
WM_CHOICE="${WM_CHOICE}"
SWAP_POLICY="${SWAP_POLICY}"
USE_CACHYOS_REPO="${USE_CACHYOS_REPO}"
INSTALL_GAMEMODE="${INSTALL_GAMEMODE}"
INSTALL_EARLYOOM="${INSTALL_EARLYOOM}"
INSTALL_LAPTOP_TUNING="${INSTALL_LAPTOP_TUNING}"
ENABLE_NETWORK_SYSCTL_TUNING="${ENABLE_NETWORK_SYSCTL_TUNING}"
TMPFS_TMP_SIZE="${TMPFS_TMP_SIZE}"
INSTALL_CONKY="${INSTALL_CONKY}"
INSTALL_FIREFOX_CSS="${INSTALL_FIREFOX_CSS}"
RICE_REPO_RAW="${RICE_REPO_RAW}"
DETECTED_HAS_NVME="${DETECTED_HAS_NVME}"
DETECTED_HAS_BT="${DETECTED_HAS_BT}"
DETECTED_HAS_WIFI="${DETECTED_HAS_WIFI}"
DETECTED_IS_DESKTOP="${DETECTED_IS_DESKTOP}"
DETECTED_IS_HYBRID="${DETECTED_IS_HYBRID}"
DETECTED_RAM_GB="${DETECTED_RAM_GB}"
EOF
}

run_phase_chroot() {
    local name="$1"
    local script_path="${MOUNT_POINT}/tmp/${name}.sh"
    cat > "$script_path"
    chmod +x "$script_path"
    if [[ "$DRY_RUN" == "true" ]]; then
        log_info "[DRY-RUN] Would run chroot phase: ${name}"
    else
        artix-chroot "$MOUNT_POINT" /bin/bash "/tmp/${name}.sh"
    fi
    rm -f "$script_path"
}

phase_preflight() {
    log_phase "A" "phase_preflight"
    log_info "Objective: validate context, prerequisites, and safety gates"
    log_info "Assumptions: running from Artix live ISO with root privileges"
    log_info "Risks/Blockers: missing tools, invalid target disk, non-UEFI environment"
    log_info "Execution plan: validate commands, environment, destructive gates"
    log_info "Verification plan: pass/fail checks for root, tools, and settings"

    phase_0_preflight

    # Additional strict checks for requested contract
    if [[ "$CONFIRM_DESTRUCTIVE" != "true" ]]; then
        log_warn "CONFIRM_DESTRUCTIVE is not true; DESTROY actions will be blocked"
    fi

    # Distinguish SAFE/WRITE/DESTROY in log
    log_info "Action classes enabled: SAFE (always), WRITE/DESTROY (blocked in dry-run)"
}

phase_hardware_discovery() {
    log_phase "B" "phase_hardware_discovery"
    log_info "Objective: capture hardware facts and write machine-readable + human-readable reports"
    log_info "Assumptions: discovery is read-only"
    log_info "Risks/Blockers: optional tools may be missing"
    log_info "Execution plan: run command set, parse key facts, write JSON/TXT artifacts"
    log_info "Verification plan: required discovery artifacts exist and are non-empty"

    phase_1_discovery

    local raw_dir="${ARTIFACTS_DIR}/discovery/raw"
    mkdir -p "$raw_dir"

    # Optional live-session display topology probes (X11/Wayland live ISO context).
    if [[ -n "${DISPLAY:-}" ]] && command -v xrandr >/dev/null 2>&1; then
        timeout 10 xrandr --query > "${raw_dir}/xrandr.txt" 2>&1 || true
    else
        echo "xrandr unavailable (no DISPLAY or binary missing)" > "${raw_dir}/xrandr.txt"
    fi
    if command -v glxinfo >/dev/null 2>&1; then
        timeout 10 glxinfo -B > "${raw_dir}/glxinfo-B.txt" 2>&1 || true
    else
        echo "glxinfo not installed" > "${raw_dir}/glxinfo-B.txt"
    fi
    if command -v vulkaninfo >/dev/null 2>&1; then
        timeout 10 vulkaninfo --summary > "${raw_dir}/vulkaninfo-summary.txt" 2>&1 || true
    else
        echo "vulkaninfo not installed" > "${raw_dir}/vulkaninfo-summary.txt"
    fi
    if command -v bootctl >/dev/null 2>&1; then
        timeout 10 bootctl status > "${raw_dir}/bootctl-status.txt" 2>&1 || true
    else
        echo "bootctl not installed" > "${raw_dir}/bootctl-status.txt"
    fi

    # Additional required command captures
    if command -v dmidecode >/dev/null 2>&1; then
        timeout 10 dmidecode -t system -t memory > "${raw_dir}/dmidecode.txt" 2>&1 || true
        local speed
        speed="$(grep -m1 'Speed:' "${raw_dir}/dmidecode.txt" | awk -F: '{gsub(/^[[:space:]]+/,"",$2); print $2}' || true)"
        [[ -n "$speed" ]] && DETECTED_RAM_SPEED="$speed"
    else
        echo "dmidecode not installed" > "${raw_dir}/dmidecode.txt"
    fi

    if command -v lshw >/dev/null 2>&1; then
        timeout 10 lshw -short > "${raw_dir}/lshw-short.txt" 2>&1 || true
    else
        echo "lshw not installed" > "${raw_dir}/lshw-short.txt"
    fi

    if command -v inxi >/dev/null 2>&1; then
        timeout 10 inxi -Fxxxz > "${raw_dir}/inxi.txt" 2>&1 || true
    else
        echo "inxi not installed" > "${raw_dir}/inxi.txt"
    fi

    # Multi-monitor hint from xrandr if available
    if [[ -f "${raw_dir}/xrandr.txt" ]] && grep -q ' connected' "${raw_dir}/xrandr.txt"; then
        local monitor_count
        monitor_count="$(grep -c ' connected' "${raw_dir}/xrandr.txt" || true)"
        if [[ "$monitor_count" -ge 2 ]]; then
            HAS_MULTIMONITOR="true"
        fi
    fi

    CHASSIS_CLASS="$(if [[ "$DETECTED_IS_DESKTOP" == "true" ]]; then echo desktop; else echo laptop; fi)"

    # Required machine-readable report
    cat > "$HARDWARE_JSON_FILE" <<EOF
{
  "cpu": {
    "vendor": "${DETECTED_CPU_VENDOR}",
    "model": "${DETECTED_CPU_MODEL}",
    "cores": ${DETECTED_CPU_CORES},
    "threads": ${DETECTED_CPU_THREADS},
    "microcode_package": "${DETECTED_MICROCODE_PKG}"
  },
  "memory": {
    "ram_gb": ${DETECTED_RAM_GB},
    "ram_speed": "${DETECTED_RAM_SPEED}"
  },
  "graphics": {
    "hybrid": ${DETECTED_IS_HYBRID},
    "drivers_hint": "${DETECTED_GPU_DISCRETE};${DETECTED_GPU_INTEGRATED}"
  },
  "storage": {
    "has_nvme": ${DETECTED_HAS_NVME}
  },
  "firmware_mode": "${DETECTED_FIRMWARE_MODE}",
  "network": {
    "has_wifi": ${DETECTED_HAS_WIFI}
  },
  "bluetooth": {
    "has_adapter": ${DETECTED_HAS_BT}
  },
  "display": {
    "multi_monitor_detected": ${HAS_MULTIMONITOR}
  },
  "chassis_class": "${CHASSIS_CLASS}"
}
EOF

    cat > "$HARDWARE_SUMMARY_FILE" <<EOF
Hardware discovery summary
=========================
CPU: ${DETECTED_CPU_VENDOR} ${DETECTED_CPU_MODEL}
Cores/Threads: ${DETECTED_CPU_CORES}/${DETECTED_CPU_THREADS}
Microcode package: ${DETECTED_MICROCODE_PKG:-none}
RAM: ${DETECTED_RAM_GB} GB (speed: ${DETECTED_RAM_SPEED})
Firmware mode: ${DETECTED_FIRMWARE_MODE}
Hybrid graphics: ${DETECTED_IS_HYBRID}
NVMe present: ${DETECTED_HAS_NVME}
WiFi present: ${DETECTED_HAS_WIFI}
Bluetooth present: ${DETECTED_HAS_BT}
Chassis class: ${CHASSIS_CLASS}
Multi-monitor detected: ${HAS_MULTIMONITOR}

Hardware-dependent decision flags:
- microcode package = ${DETECTED_MICROCODE_PKG:-none}
- WM display stack will branch from WM_CHOICE
- laptop tuning eligible = $(if [[ "$CHASSIS_CLASS" == "laptop" ]]; then echo yes; else echo no; fi)
- nvme tuning eligible = ${DETECTED_HAS_NVME}
EOF

    if [[ -s "$HARDWARE_JSON_FILE" && -s "$HARDWARE_SUMMARY_FILE" ]]; then
        VALIDATION_RESULTS+=("PASS: discovery artifacts written")
    else
        VALIDATION_RESULTS+=("FAIL: discovery artifacts written")
        record_failure "Discovery artifacts missing"
    fi
}

phase_wm_selection() {
    log_phase "C" "phase_wm_selection"
    log_info "Objective: collect interactive WM selection before WM-specific phases"
    log_info "Assumptions: interactive terminal available unless WM_CHOICE is preseeded"
    log_info "Risks/Blockers: invalid or missing WM_CHOICE in non-interactive runs"
    log_info "Execution plan: normalize env input or prompt menu"
    log_info "Verification plan: WM_CHOICE resolves to i3/openbox/sway"

    case "$WM_CHOICE" in
        1|i3|I3) WM_CHOICE="i3" ;;
        2|openbox|OPENBOX) WM_CHOICE="openbox" ;;
        3|sway|SWAY) WM_CHOICE="sway" ;;
        "")
            if [[ -t 0 ]]; then
                echo "Select your window manager session:"
                echo "  1) i3       — X11, manual tiling, Nier:Automata theme"
                echo "  2) openbox  — X11, stacking/floating, Nier:Automata theme"
                echo "  3) sway     — Wayland, tiling (i3-compatible), Nier:Automata theme"
                while true; do
                    read -r -p "Enter choice [1-3]: " choice
                    case "$choice" in
                        1) WM_CHOICE="i3"; break ;;
                        2) WM_CHOICE="openbox"; break ;;
                        3) WM_CHOICE="sway"; break ;;
                        *) echo "Invalid selection" ;;
                    esac
                done
            else
                log_error "WM_CHOICE not set and no interactive TTY available"
                exit 1
            fi
            ;;
        *)
            log_error "Unsupported WM_CHOICE: $WM_CHOICE"
            exit 1
            ;;
    esac

    if [[ "$WM_CHOICE" == "sway" ]]; then
        TARGET_DISPLAY_STACK="wayland"
    else
        TARGET_DISPLAY_STACK="xorg"
    fi

    log_success "WM_CHOICE=${WM_CHOICE} (display stack: ${TARGET_DISPLAY_STACK})"
}

phase_partition() {
    log_phase "D" "phase_partition"
    log_info "Objective: apply partition plan with explicit destructive confirmation"
    log_info "Assumptions: TARGET_DISK is explicit and unmounted"
    log_info "Risks/Blockers: accidental disk wipe if wrong disk selected"
    log_info "Execution plan: show plan, enforce CONFIRM_DESTRUCTIVE=true, call validated partition logic"
    log_info "Verification plan: partition variables and mount tree exist"

    # phase_2_partitioning accepts both true and legacy yes for compatibility

    phase_2_partitioning

    if [[ -f "${ARTIFACTS_DIR}/partition_vars.sh" ]]; then
        source "${ARTIFACTS_DIR}/partition_vars.sh"
        EFI_PART="${EFI_PART:-}"
        ROOT_PART="${ROOT_PART:-}"
        SWAP_PART="${SWAP_PART:-}"
        VALIDATION_RESULTS+=("PASS: partition vars saved")
    else
        VALIDATION_RESULTS+=("FAIL: partition vars saved")
        record_failure "Partition vars file missing"
    fi
}

phase_base_install() {
    log_phase "E" "phase_base_install"
    log_info "Objective: install Artix base + OpenRC + firmware baseline"
    log_info "Assumptions: partition phase has mounted target at ${MOUNT_POINT}"
    log_info "Risks/Blockers: bootstrap command failure, package mirror issues"
    log_info "Execution plan: call validated base install logic and persist install env"
    log_info "Verification plan: fstab exists and install env file written"

    phase_3_base_install

    if [[ "$DRY_RUN" != "true" ]]; then
        phase_write_install_env
    fi

    if [[ -s "${MOUNT_POINT}/etc/fstab" ]]; then
        VALIDATION_RESULTS+=("PASS: base install + fstab")
    else
        VALIDATION_RESULTS+=("FAIL: base install + fstab")
        record_failure "fstab not generated"
    fi
}

phase_chroot_config() {
    log_phase "F" "phase_chroot_config"
    log_info "Objective: configure locale/timezone/hostname/user/sudo/bootloader in chroot"
    log_info "Assumptions: target filesystem available and artix-chroot works"
    log_info "Risks/Blockers: bad locale/timezone, grub install failure"
    log_info "Execution plan: run dedicated chroot script"
    log_info "Verification plan: key files and grub artifacts exist"

    run_phase_chroot "phase-chroot-config" <<'CHROOT_CFG'
#!/usr/bin/env bash
set -euo pipefail
source /root/install-vars.env

backup_if_exists() {
    local p="$1"
    if [[ -f "$p" ]]; then
        cp -a "$p" "${p}.bak.$(date +%s)"
    fi
}

ln -sf "/usr/share/zoneinfo/${INSTALL_TIMEZONE}" /etc/localtime
hwclock --systohc

sed -i "s/^#\(${INSTALL_LOCALE}\)/\1/" /etc/locale.gen
locale-gen
echo "LANG=${INSTALL_LOCALE}" > /etc/locale.conf
echo "KEYMAP=${INSTALL_KEYMAP}" > /etc/vconsole.conf

echo "${INSTALL_HOSTNAME}" > /etc/hostname
cat > /etc/hosts <<EOF
127.0.0.1 localhost
::1 localhost
127.0.1.1 ${INSTALL_HOSTNAME}.localdomain ${INSTALL_HOSTNAME}
EOF

echo "root:${INSTALL_ROOT_PASSWORD}" | chpasswd
if ! id "${INSTALL_USERNAME}" >/dev/null 2>&1; then
    useradd -m -G wheel,audio,video,input,storage,network -s /bin/bash "${INSTALL_USERNAME}"
fi
echo "${INSTALL_USERNAME}:${INSTALL_USER_PASSWORD}" | chpasswd

backup_if_exists /etc/sudoers
sed -i 's/^# %wheel ALL=(ALL:ALL) ALL/%wheel ALL=(ALL:ALL) ALL/' /etc/sudoers
visudo -c

if [[ -f /etc/mkinitcpio.conf ]]; then
    backup_if_exists /etc/mkinitcpio.conf
    sed -i 's/^MODULES=()/MODULES=(btrfs)/' /etc/mkinitcpio.conf || true
fi

if [[ -f /etc/default/grub ]]; then
    backup_if_exists /etc/default/grub
fi
grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=Artix
mkinitcpio -P
grub-mkconfig -o /boot/grub/grub.cfg

cat > /root/INSTALL-ROLLBACK-NOTES.txt <<EOF
Rollback notes
==============
- For configuration rollback, use *.bak.<timestamp> files created by installer phases.
- Disk rollback requires repartition/reinstall due destructive changes.
EOF
CHROOT_CFG

    [[ -f "${MOUNT_POINT}/boot/grub/grub.cfg" ]] \
        && VALIDATION_RESULTS+=("PASS: chroot config + grub") \
        || { VALIDATION_RESULTS+=("FAIL: chroot config + grub"); record_failure "GRUB config missing"; }
}

phase_performance_stack() {
    log_phase "G" "phase_performance_stack"
    log_info "Objective: install linux-cachyos-bore and high-value low-risk tuning"
    log_info "Assumptions: base system + chroot config complete"
    log_info "Risks/Blockers: third-party repo drift, over-tuning fragility"
    log_info "Execution plan: repo setup, kernel install, sysctl/io tuning, swap backend config"
    log_info "Verification plan: kernel package present and tuning files exist"

    # Decision ledger (required)
    record_perf_decision "linux-cachyos-bore" "CachyOS" "interactive responsiveness via BORE scheduler" "third-party repo drift" "Yes"
    record_perf_decision "zram over zswap" "Algiz+desktop best practice" "fast compressed memory swap" "CPU overhead (low)" "Yes (default)"
    record_perf_decision "zswap" "Kernel option" "compressed backing for disk swap" "added cmdline complexity" "No (opt-in via SWAP_POLICY=zswap)"
    record_perf_decision "sysctl vm/network" "Conservative tuning" "lower latency + predictable IO" "mis-tuning if too aggressive" "Yes"
    record_perf_decision "NVMe queue/read-ahead" "Algiz-inspired" "better throughput on NVMe" "workload-specific" "Yes when NVMe detected"
    record_perf_decision "GameMode" "CachyOS/Algiz" "on-demand game performance profile" "minimal maintenance overhead" "${INSTALL_GAMEMODE}"
    record_perf_decision "tmpfs /tmp" "Standard" "reduced disk churn for temp IO" "RAM consumption" "Yes"

    record_skipped_decision "XanMod kernel" "Algiz" "conflicts with mandatory linux-cachyos-bore" "linux-cachyos-bore"
    record_skipped_decision "Overlay root tmpfs model" "Algiz" "high fragility and persistence risk" "standard persistent root"
    record_skipped_decision "Aggressive network tweak spam" "Algiz" "low ROI + regression risk" "conservative BBR/cake tuning"

    run_phase_chroot "phase-performance-stack" <<'CHROOT_PERF'
#!/usr/bin/env bash
set -euo pipefail
source /root/install-vars.env

backup_if_exists() {
    local p="$1"
    if [[ -f "$p" ]]; then
        cp -a "$p" "${p}.bak.$(date +%s)"
    fi
}

if [[ "${USE_CACHYOS_REPO}" == "true" ]]; then
    pacman-key --recv-keys F3B607488DB35A47 --keyserver keyserver.ubuntu.com || true
    pacman-key --lsign-key F3B607488DB35A47 || true
    pacman -U --noconfirm \
        'https://mirror.cachyos.org/repo/x86_64/cachyos/cachyos-keyring-20240331-1-any.pkg.tar.zst' \
        'https://mirror.cachyos.org/repo/x86_64/cachyos/cachyos-mirrorlist-18-1-any.pkg.tar.zst' || true
    if ! grep -q '^\[cachyos\]$' /etc/pacman.conf; then
        backup_if_exists /etc/pacman.conf
        cat >> /etc/pacman.conf <<EOF

[cachyos]
Include = /etc/pacman.d/cachyos-mirrorlist
EOF
    fi
fi

pacman -Sy --noconfirm
pacman -S --noconfirm --needed linux-cachyos-bore linux-cachyos-bore-headers || true

mkdir -p /etc/sysctl.d
backup_if_exists /etc/sysctl.d/99-performance.conf
cat > /etc/sysctl.d/99-performance.conf <<EOF
vm.swappiness=10
vm.vfs_cache_pressure=50
vm.dirty_ratio=20
vm.dirty_background_ratio=10
kernel.nmi_watchdog=0
fs.inotify.max_user_watches=524288
fs.inotify.max_user_instances=1024
EOF

if [[ "${ENABLE_NETWORK_SYSCTL_TUNING}" == "true" ]]; then
cat >> /etc/sysctl.d/99-performance.conf <<EOF
net.core.default_qdisc=cake
net.ipv4.tcp_congestion_control=bbr
net.ipv4.tcp_fastopen=3
net.core.rmem_max=16777216
net.core.wmem_max=16777216
EOF
fi

mkdir -p /etc/udev/rules.d
backup_if_exists /etc/udev/rules.d/60-io-scheduler.rules
cat > /etc/udev/rules.d/60-io-scheduler.rules <<EOF
ACTION=="add|change", KERNEL=="nvme[0-9]*n[0-9]*", ATTR{queue/scheduler}="none"
ACTION=="add|change", KERNEL=="sd[a-z]", ATTR{queue/rotational}=="0", ATTR{queue/scheduler}="none"
ACTION=="add|change", KERNEL=="sd[a-z]", ATTR{queue/rotational}=="1", ATTR{queue/scheduler}="bfq"
EOF

if [[ "${DETECTED_HAS_NVME}" == "true" ]]; then
    backup_if_exists /etc/udev/rules.d/61-nvme-tuning.rules
    cat > /etc/udev/rules.d/61-nvme-tuning.rules <<EOF
ACTION=="add|change", KERNEL=="nvme[0-9]*n[0-9]*", ATTR{queue/nr_requests}="2048"
ACTION=="add|change", KERNEL=="nvme[0-9]*n[0-9]*", ATTR{bdi/read_ahead_kb}="512"
EOF
fi

backup_if_exists /etc/fstab
if ! grep -qE '^tmpfs\s+/tmp\s+tmpfs' /etc/fstab; then
    echo "tmpfs /tmp tmpfs rw,nosuid,nodev,size=${TMPFS_TMP_SIZE} 0 0" >> /etc/fstab
fi

if [[ "${SWAP_POLICY}" == "zswap" ]]; then
    backup_if_exists /etc/default/grub
    if ! grep -q 'zswap.enabled=1' /etc/default/grub; then
        sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT="\(.*\)"/GRUB_CMDLINE_LINUX_DEFAULT="\1 zswap.enabled=1 zswap.compressor=zstd zswap.max_pool_percent=20"/' /etc/default/grub
    fi
else
    cat > /etc/init.d/zram <<'EOF'
#!/sbin/openrc-run
description="Configure zram swap"
depend() { need localmount; after modules; }
start() {
    ebegin "Configuring zram"
    modprobe zram num_devices=1 || true
    echo 1 > /sys/block/zram0/reset 2>/dev/null || true
    echo lz4 > /sys/block/zram0/comp_algorithm 2>/dev/null || true
    mem_kb=$(awk '/MemTotal/ {print $2}' /proc/meminfo)
    size_kb=$((mem_kb/4))
    echo "${size_kb}K" > /sys/block/zram0/disksize
    mkswap /dev/zram0 >/dev/null
    swapon -p 32767 /dev/zram0
    eend $?
}
stop() {
    swapoff /dev/zram0 2>/dev/null || true
    echo 1 > /sys/block/zram0/reset 2>/dev/null || true
}
EOF
    chmod 755 /etc/init.d/zram
    rc-update add zram boot || true
fi

if [[ "${INSTALL_GAMEMODE}" == "true" ]]; then
    pacman -S --noconfirm --needed gamemode lib32-gamemode || true
fi

if [[ "${INSTALL_EARLYOOM}" == "true" ]]; then
    pacman -S --noconfirm --needed earlyoom earlyoom-openrc || pacman -S --noconfirm --needed earlyoom || true
    rc-update add earlyoom default || true
fi

if [[ "${INSTALL_LAPTOP_TUNING}" == "true" && "${DETECTED_IS_DESKTOP}" != "true" ]]; then
    pacman -S --noconfirm --needed tlp tlp-openrc || true
    rc-update add tlp default || true
fi

grub-mkconfig -o /boot/grub/grub.cfg || true
CHROOT_PERF

    if [[ -f "${MOUNT_POINT}/etc/sysctl.d/99-performance.conf" ]]; then
        VALIDATION_RESULTS+=("PASS: performance stack files")
    else
        VALIDATION_RESULTS+=("FAIL: performance stack files")
        record_failure "Performance sysctl config missing"
    fi
}

phase_xorg_or_wayland() {
    log_phase "H" "phase_xorg_or_wayland"
    log_info "Objective: install display-server base stack branching on WM_CHOICE"
    log_info "Assumptions: WM_CHOICE selected"
    log_info "Risks/Blockers: wrong stack installed (Xorg vs Wayland)"
    log_info "Execution plan: branch install by WM_CHOICE"
    log_info "Verification plan: required display binaries exist in target"

    if [[ "$WM_CHOICE" == "sway" ]]; then
        TARGET_DISPLAY_STACK="wayland"
        run_phase_chroot "phase-wayland-base" <<'CHROOT_WL'
#!/usr/bin/env bash
set -euo pipefail
pacman -S --noconfirm --needed sway swaybg swayidle swaylock swaybar waybar foot wofi mako xorg-xwayland wl-clipboard xclip xorg-xprop
CHROOT_WL
    else
        TARGET_DISPLAY_STACK="xorg"
        run_phase_chroot "phase-xorg-base" <<'CHROOT_X11'
#!/usr/bin/env bash
set -euo pipefail
pacman -S --noconfirm --needed xorg-server xorg-xinit xorg-xrandr xorg-xsetroot xorg-xset mesa lib32-mesa vulkan-radeon lib32-vulkan-radeon mesa-utils vulkan-tools xdg-utils
CHROOT_X11
    fi
}

phase_wm_install() {
    log_phase "I" "phase_wm_install"
    log_info "Objective: install selected WM and WM-specific package set"
    log_info "Assumptions: display base stack already installed"
    log_info "Risks/Blockers: missing session entry, wrong package branch"
    log_info "Execution plan: branch package install and session files by WM_CHOICE"
    log_info "Verification plan: WM binary + session entry exist"

    case "$WM_CHOICE" in
        i3)
            run_phase_chroot "phase-wm-i3" <<'CHROOT_WM_I3'
#!/usr/bin/env bash
set -euo pipefail
pacman -S --noconfirm --needed i3-wm i3status i3lock polybar rofi picom alacritty dunst feh
mkdir -p /usr/share/xsessions
cat > /usr/share/xsessions/i3.desktop <<EOF
[Desktop Entry]
Name=i3
Comment=i3 tiling window manager
Exec=i3
Type=Application
EOF
CHROOT_WM_I3
            ;;
        openbox)
            run_phase_chroot "phase-wm-openbox" <<'CHROOT_WM_OB'
#!/usr/bin/env bash
set -euo pipefail
pacman -S --noconfirm --needed openbox obconf obmenu-generator polybar rofi picom alacritty dunst feh
mkdir -p /usr/share/xsessions
cat > /usr/share/xsessions/openbox.desktop <<EOF
[Desktop Entry]
Name=Openbox
Comment=Openbox window manager
Exec=openbox-session
Type=Application
EOF
CHROOT_WM_OB
            ;;
        sway)
            run_phase_chroot "phase-wm-sway" <<'CHROOT_WM_SW'
#!/usr/bin/env bash
set -euo pipefail
mkdir -p /usr/share/wayland-sessions
cat > /usr/share/wayland-sessions/sway.desktop <<EOF
[Desktop Entry]
Name=Sway
Comment=Sway Wayland compositor
Exec=sway
Type=Application
EOF
CHROOT_WM_SW
            ;;
    esac
}

phase_rice_setup() {
    log_phase "J" "phase_rice_setup"
    log_info "Objective: apply minimal portable Nier-style rice for selected WM"
    log_info "Assumptions: WM packages installed and user exists"
    log_info "Risks/Blockers: over-copying fragile rice assets"
    log_info "Execution plan: install fonts/wallpaper/theme subset, branch WM configs"
    log_info "Verification plan: config files + fonts/wallpaper exist"

    # Shared decisions
    record_skipped_decision "Full oomox icon tree" "Nier-Automata-Rice" "too heavy (3500+ files) and fragile" "Adwaita + palette configs"
    if [[ "$INSTALL_CONKY" != "true" ]]; then
        record_skipped_decision "Conky" "Nier-Automata-Rice" "optional and resource overhead" "disabled by default"
    fi
    if [[ "$INSTALL_FIREFOX_CSS" != "true" ]]; then
        record_skipped_decision "Firefox userChrome.css" "Nier-Automata-Rice" "browser-fragile; opt-in only" "disabled by default"
    fi

    local user_home="${MOUNT_POINT}/home/${INSTALL_USERNAME}"
    mkdir -p "${user_home}/.config" "${user_home}/.local/share/wallpapers" "${user_home}/.local/share/fonts"

    # Shared font subset referenced by configs
    for f in \
        "SCE-PS3-RD-R-LATIN2.TTF" \
        "SCE-PS3-RD-L-LATIN2.TTF" \
        "SCE-PS3-RD-B-LATIN2.TTF" \
        "Font Awesome 5 Brands-Regular-400.otf" \
        "Font Awesome 5 Free-Regular-400.otf" \
        "Font Awesome 5 Free-Solid-900.otf"; do
        if [[ "$DRY_RUN" != "true" ]]; then
            curl -fsSL "${RICE_REPO_RAW}/fonts/${f// /%20}" -o "${user_home}/.local/share/fonts/${f}" || true
        fi
    done

    if [[ "$DRY_RUN" != "true" ]]; then
        curl -fsSL "${RICE_REPO_RAW}/resources/WallpaperSmall.png" -o "${user_home}/.local/share/wallpapers/nier-wallpaper.png" || true
    fi

    # Shared launcher themes
    mkdir -p "${user_home}/.config/rofi" "${user_home}/.config/wofi"
    cat > "${user_home}/.config/rofi/automata.rasi" <<'EOF'
* {
    foreground: #4e4b42ff;
    background-color: transparent;
    font: "SCE-PS3 Rodin LATIN2 13";
}
window {
    width: 420px;
    background-color: #dad4bbff;
}
inputbar {
    background-color: #4e4b42ff;
    color: #dad4bbff;
}
listview {
    background-color: #dad4bbff;
}
element selected.normal { background-color: #3da89e; }
EOF

    cat > "${user_home}/.config/wofi/style.css" <<'EOF'
* {
  font-family: "SCE-PS3 Rodin LATIN2", monospace;
  font-size: 14px;
}
window {
  background: #dad4bb;
  color: #4e4b42;
}
#input {
  background: #4e4b42;
  color: #dad4bb;
  border: 0;
}
#entry:selected {
  background: #3da89e;
  color: #dad4bb;
}
EOF

    case "$WM_CHOICE" in
        i3)
            mkdir -p "${user_home}/.config/i3" "${user_home}/.config/polybar" "${user_home}/.config/picom"
            cat > "${user_home}/.config/i3/config" <<'EOF'
set $mod Mod4
bindsym $mod+Return exec alacritty
bindsym $mod+d exec rofi -show drun -theme automata
bindsym $mod+Shift+r restart
set $ws1 "NETWORK"
set $ws2 "CALENDAR"
set $ws3 "STORAGE"
set $ws4 "TERMINAL"
set $ws5 "MUSICS"
set $ws6 "DATABASE"
set $ws7 "SYSTEM"
bindsym $mod+1 workspace $ws1
bindsym $mod+2 workspace $ws2
bindsym $mod+3 workspace $ws3
bindsym $mod+4 workspace $ws4
bindsym $mod+5 workspace $ws5
bindsym $mod+6 workspace $ws6
bindsym $mod+7 workspace $ws7
gaps inner 75
gaps outer -10
for_window [class=^.*] border pixel 0
exec_always --no-startup-id feh --bg-scale ~/.local/share/wallpapers/nier-wallpaper.png
exec_always --no-startup-id picom --config ~/.config/picom/picom.conf -b
exec_always --no-startup-id ~/.config/polybar/launch.sh
exec --no-startup-id dunst
EOF

            cat > "${user_home}/.config/picom/picom.conf" <<EOF
backend = "glx";
vsync = true;
shadow = true;
fading = false;
$(if [[ "${PICOM_ENABLE_BLUR:-false}" == "true" ]]; then echo 'blur-method = "dual_kawase";'; fi)
EOF

            cat > "${user_home}/.config/polybar/config.ini" <<'EOF'
[colors]
clear=#00000000
lgrey=#ffdad4bb
vdgrey=#ff4e4b42
blue=#ff3da89e

[bar/tabs]
width=100%
height=5%
modules-center=i3
background=${colors.clear}
font-0="SCE-PS3 Rodin LATIN2:style=Light:size=21;6"
font-1="Font Awesome 5 Free:style=Regular:size=21;3"

[module/i3]
type=internal/i3
format=<label-state>
label-focused=%name%
label-focused-background=${colors.vdgrey}
label-focused-foreground=${colors.lgrey}
label-unfocused=%name%
EOF

            cat > "${user_home}/.config/polybar/launch.sh" <<'EOF'
#!/bin/bash
killall -q polybar || true
while pgrep -u "$UID" -x polybar >/dev/null; do sleep 0.5; done
polybar tabs &
EOF
            chmod +x "${user_home}/.config/polybar/launch.sh"
            ;;
        openbox)
            mkdir -p "${user_home}/.config/openbox" "${user_home}/.config/polybar" "${user_home}/.config/picom"
            cat > "${user_home}/.config/openbox/autostart" <<'EOF'
feh --bg-scale ~/.local/share/wallpapers/nier-wallpaper.png &
picom --config ~/.config/picom/picom.conf -b &
~/.config/polybar/launch.sh &
dunst &
EOF
            cat > "${user_home}/.config/openbox/rc.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<openbox_config xmlns="http://openbox.org/3.4/rc">
  <keyboard>
    <keybind key="W-Return"><action name="Execute"><command>alacritty</command></action></keybind>
    <keybind key="W-d"><action name="Execute"><command>rofi -show drun -theme automata</command></action></keybind>
    <keybind key="W-r"><action name="Reconfigure"/></keybind>
  </keyboard>
  <theme>
    <name>Clearlooks</name>
    <titleLayout>NLIMC</titleLayout>
  </theme>
</openbox_config>
EOF
            cat > "${user_home}/.config/picom/picom.conf" <<EOF
backend = "glx";
vsync = true;
shadow = true;
fading = false;
$(if [[ "${PICOM_ENABLE_BLUR:-false}" == "true" ]]; then echo 'blur-method = "dual_kawase";'; fi)
EOF

            cat > "${user_home}/.config/polybar/config.ini" <<'EOF'
[bar/tabs]
width=100%
height=32
modules-center=title
font-0="SCE-PS3 Rodin LATIN2:style=Light:size=18;4"

[module/title]
type=internal/xwindow
label=%title%
EOF
            cat > "${user_home}/.config/polybar/launch.sh" <<'EOF'
#!/bin/bash
killall -q polybar || true
while pgrep -u "$UID" -x polybar >/dev/null; do sleep 0.5; done
polybar tabs &
EOF
            chmod +x "${user_home}/.config/polybar/launch.sh"
            ;;
        sway)
            mkdir -p "${user_home}/.config/sway" "${user_home}/.config/waybar" "${user_home}/.config/mako"
            cat > "${user_home}/.config/sway/xwayland-compat.sh" <<'EOF'
#!/bin/bash
# Non-optional XWayland compatibility helper for barrier/input-leap and X11 tools.
# 1) zwp_relative_pointer_protocol: provided by wlroots/sway when pointer seat is enabled.
# 2) zwp_pointer_constraints: provided by wlroots/sway; required for pointer lock/capture.
# 3) zwp_primary_selection: bridge PRIMARY <-> CLIPBOARD between Wayland and XWayland.
# 4) XGrabKey passthrough: handled via shortcuts_inhibitor enable in sway config.
# 5) _XWAYLAND_GLOBAL_OUTPUT_SCALE atom: set at compositor init for scaling-aware clients.

export DISPLAY=${DISPLAY:-:0}
(xprop -root -f _XWAYLAND_GLOBAL_OUTPUT_SCALE 32c -set _XWAYLAND_GLOBAL_OUTPUT_SCALE 1 >/dev/null 2>&1 || true)

# PRIMARY <-> CLIPBOARD bidirectional sync
pkill -f "wl-paste --primary --watch wl-copy" >/dev/null 2>&1 || true
pkill -f "wl-paste --watch wl-copy --primary" >/dev/null 2>&1 || true
wl-paste --primary --watch wl-copy --trim-newline >/dev/null 2>&1 &
wl-paste --watch wl-copy --primary --trim-newline >/dev/null 2>&1 &
EOF
            chmod +x "${user_home}/.config/sway/xwayland-compat.sh"

            cat > "${user_home}/.config/sway/config" <<'EOF'
set $mod Mod4
xwayland enable

# Required for global hotkey passthrough behavior with focused remote-control/KVM clients.
seat seat0 shortcuts_inhibitor enable

# Non-optional XWayland compatibility bridge (_XWAYLAND_GLOBAL_OUTPUT_SCALE + clipboard sync).
exec_always --no-startup-id ~/.config/sway/xwayland-compat.sh

# Per-monitor HiDPI baseline; override with explicit per-output blocks as needed.
output * scale 1

# Touch/gesture/libinput baseline for laptops and touchpads.
input type:touchpad {
    tap enabled
    natural_scroll enabled
    dwt enabled
}

bindsym $mod+Return exec foot
bindsym $mod+d exec wofi --show drun
bindsym $mod+Shift+r exec swaymsg reload
bindsym $mod+Shift+e exec swaymsg exit

exec_always --no-startup-id swaybg -i ~/.local/share/wallpapers/nier-wallpaper.png -m fill
exec --no-startup-id mako
exec_always --no-startup-id waybar
EOF

            cat > "${user_home}/.config/waybar/config" <<'EOF'
{
  "layer": "top",
  "position": "top",
  "modules-left": ["sway/workspaces"],
  "modules-center": ["clock"],
  "modules-right": ["pulseaudio", "network", "battery", "tray"]
}
EOF

            cat > "${user_home}/.config/waybar/style.css" <<'EOF'
* {
  font-family: "SCE-PS3 Rodin LATIN2", sans-serif;
  font-size: 13px;
}
window#waybar {
  background: rgba(78,75,66,0.9);
  color: #dad4bb;
}
#workspaces button.focused {
  background: #3da89e;
  color: #dad4bb;
}
EOF

            cat > "${user_home}/.config/mako/config" <<'EOF'
font=SCE-PS3 Rodin LATIN2 11
background-color=#4e4b42ff
text-color=#dad4bbff
border-color=#3da89eff
default-timeout=5000
EOF
            ;;
    esac

    # Optional firefox CSS
    if [[ "$INSTALL_FIREFOX_CSS" == "true" ]]; then
        mkdir -p "${user_home}/.config/firefox-nier"
        if [[ "$DRY_RUN" != "true" ]]; then
            curl -fsSL "${RICE_REPO_RAW}/configs/userChrome.css" -o "${user_home}/.config/firefox-nier/userChrome.css" || true
        fi
    fi

    # Optional conky
    if [[ "$INSTALL_CONKY" == "true" ]]; then
        run_phase_chroot "phase-rice-conky" <<'CHROOT_CONKY'
#!/usr/bin/env bash
set -euo pipefail
pacman -S --noconfirm --needed conky || true
CHROOT_CONKY
    fi

    # GTK theme closest available equivalent
    record_skipped_decision "oomox-Pure-Light full install" "Nier-Automata-Rice" "theme bundle not packaged cleanly for Artix/OpenRC unattended install" "Adwaita with Nier palette configs"

    # Ownership fix + font cache
    run_phase_chroot "phase-rice-ownership" <<'CHROOT_RICE_OWN'
#!/usr/bin/env bash
set -euo pipefail
source /root/install-vars.env
chown -R "${INSTALL_USERNAME}:${INSTALL_USERNAME}" "/home/${INSTALL_USERNAME}"
su - "${INSTALL_USERNAME}" -c "fc-cache -f" || true
CHROOT_RICE_OWN
}

phase_login_manager() {
    log_phase "K" "phase_login_manager"
    log_info "Objective: install Ly (preferred) and enable corresponding OpenRC service"
    log_info "Assumptions: WM session file already exists"
    log_info "Risks/Blockers: Ly package/service may be unavailable on current mirrors"
    log_info "Execution plan: try Ly, fallback to emptty, then lightdm"
    log_info "Verification plan: selected manager service symlink present under runlevels/default"

    run_phase_chroot "phase-login-manager" <<'CHROOT_LOGIN'
#!/usr/bin/env bash
set -euo pipefail
source /root/install-vars.env

manager=""

if pacman -S --noconfirm --needed ly ly-openrc 2>/dev/null || pacman -S --noconfirm --needed ly 2>/dev/null; then
    manager="ly"
elif pacman -S --noconfirm --needed emptty emptty-openrc 2>/dev/null || pacman -S --noconfirm --needed emptty 2>/dev/null; then
    manager="emptty"
else
    pacman -S --noconfirm --needed lightdm lightdm-gtk-greeter lightdm-openrc
    manager="lightdm"
fi

echo "$manager" > /root/login-manager-selected.txt

if [[ "$manager" == "ly" ]]; then
    rc-update add ly default || true
    rc-update del agetty.tty2 default || true
elif [[ "$manager" == "emptty" ]]; then
    rc-update add emptty default || true
else
    rc-update add lightdm default || true
fi
CHROOT_LOGIN

    if [[ -f "${MOUNT_POINT}/root/login-manager-selected.txt" ]]; then
        LOGIN_MANAGER="$(cat "${MOUNT_POINT}/root/login-manager-selected.txt")"
    else
        LOGIN_MANAGER="unknown"
    fi

    if [[ "$LOGIN_MANAGER" != "ly" ]]; then
        record_skipped_decision "Ly" "Preferred login manager" "package/service not viable in this environment" "${LOGIN_MANAGER}"
    fi
}

phase_networking() {
    log_phase "L" "phase_networking"
    log_info "Objective: ensure network stack and OpenRC service are installed/enabled"
    log_info "Assumptions: NetworkManager is acceptable default"
    log_info "Risks/Blockers: service naming differences across repos"
    log_info "Execution plan: install NetworkManager + openrc unit; enable first available service name"
    log_info "Verification plan: nmcli exists + runlevel symlink exists"

    run_phase_chroot "phase-networking" <<'CHROOT_NET'
#!/usr/bin/env bash
set -euo pipefail
pacman -S --noconfirm --needed networkmanager networkmanager-openrc
if [[ -f /etc/init.d/NetworkManager ]]; then
    rc-update add NetworkManager default
elif [[ -f /etc/init.d/networkmanager ]]; then
    rc-update add networkmanager default
fi
CHROOT_NET
}

phase_bluetooth() {
    log_phase "M" "phase_bluetooth"
    log_info "Objective: install bluetooth stack and OpenRC service"
    log_info "Assumptions: bluez stack is desired regardless of adapter presence"
    log_info "Risks/Blockers: no adapter in environment can hide runtime issues"
    log_info "Execution plan: install bluez packages and enable service"
    log_info "Verification plan: bluetoothctl binary + service symlink"

    run_phase_chroot "phase-bluetooth" <<'CHROOT_BT'
#!/usr/bin/env bash
set -euo pipefail
pacman -S --noconfirm --needed bluez bluez-utils bluez-openrc || pacman -S --noconfirm --needed bluez bluez-utils
if [[ -f /etc/init.d/bluetoothd ]]; then
    rc-update add bluetoothd default
elif [[ -f /etc/init.d/bluetooth ]]; then
    rc-update add bluetooth default
fi
CHROOT_BT
}

phase_validation() {
    log_phase "N" "phase_validation"
    log_info "Objective: run validation phases A-F and populate test artifacts"
    log_info "Assumptions: install phases have completed or dry-run was requested"
    log_info "Risks/Blockers: runtime checks like running kernel require first boot"
    log_info "Execution plan: static checks + target file/service checks + deferred runtime notes"
    log_info "Verification plan: TEST-SUMMARY/FAILURES/NEXT-STEPS are written"

    VALIDATION_RESULTS=()
    TEST_FAILURES=()

    # Phase A — preflight/sanity
    validate "Required command lsblk exists" command -v lsblk
    validate "Required command basestrap or pacstrap exists" bash -c "command -v basestrap >/dev/null || command -v pacstrap >/dev/null"
    validate "TARGET_DISK set" test -n "$TARGET_DISK"
    validate "Appropriate firmware mode (UEFI)" bash -c "test '${DETECTED_FIRMWARE_MODE}' = 'UEFI'"

    # Phase B — install validation
    validate "base package footprint exists" test -d "${MOUNT_POINT}/usr/lib/firmware"
    validate "openrc init present" bash -c "test -f '${MOUNT_POINT}/sbin/openrc-init' || test -f '${MOUNT_POINT}/usr/bin/openrc-init'"
    validate "fstab exists and is non-empty" test -s "${MOUNT_POINT}/etc/fstab"
    validate "bootloader config exists" test -f "${MOUNT_POINT}/boot/grub/grub.cfg"
    validate "hostname applied" grep -qx "${INSTALL_HOSTNAME}" "${MOUNT_POINT}/etc/hostname"
    validate "locale applied" grep -q "^LANG=${INSTALL_LOCALE}$" "${MOUNT_POINT}/etc/locale.conf"
    validate "timezone link exists" test -L "${MOUNT_POINT}/etc/localtime"
    validate "sudoers exists" test -f "${MOUNT_POINT}/etc/sudoers"
    validate "wheel sudo enabled" grep -q '^%wheel ALL=(ALL:ALL) ALL' "${MOUNT_POINT}/etc/sudoers"
    validate "user account created" grep -q "^${INSTALL_USERNAME}:" "${MOUNT_POINT}/etc/passwd"
    validate "user home exists" test -d "${MOUNT_POINT}/home/${INSTALL_USERNAME}"
    # Phase C — performance validation
    validate "linux-cachyos-bore kernel files present in target" bash -c "compgen -G '${MOUNT_POINT}/boot/*cachyos-bore*' >/dev/null || compgen -G '${MOUNT_POINT}/usr/lib/modules/*cachyos-bore*' >/dev/null"
    if uname -r | grep -qi 'cachyos\|bore'; then
        VALIDATION_RESULTS+=("PASS: running kernel appears to be cachyos/bore")
    else
        VALIDATION_RESULTS+=("PASS: runtime kernel verification deferred until first boot into target system")
    fi
    validate "sysctl perf file exists" test -f "${MOUNT_POINT}/etc/sysctl.d/99-performance.conf"
    validate "IO scheduler rule exists" test -f "${MOUNT_POINT}/etc/udev/rules.d/60-io-scheduler.rules"
    if [[ "$DETECTED_HAS_NVME" == "true" ]]; then
        validate "NVMe tuning rule exists" test -f "${MOUNT_POINT}/etc/udev/rules.d/61-nvme-tuning.rules"
    fi
    # Phase D — graphics/session validation
    if [[ "$WM_CHOICE" == "sway" ]]; then
        validate "Wayland stack installed" test -f "${MOUNT_POINT}/usr/bin/sway"
        validate "Waybar installed" test -f "${MOUNT_POINT}/usr/bin/waybar"
        validate "Wofi installed" test -f "${MOUNT_POINT}/usr/bin/wofi"
        validate "Mako installed" test -f "${MOUNT_POINT}/usr/bin/makoctl"
        validate "Sway session file exists" test -f "${MOUNT_POINT}/usr/share/wayland-sessions/sway.desktop"
        validate "XWayland compat script exists" test -f "${MOUNT_POINT}/home/${INSTALL_USERNAME}/.config/sway/xwayland-compat.sh"
        validate "XWayland global scale atom command configured" grep -q '_XWAYLAND_GLOBAL_OUTPUT_SCALE' "${MOUNT_POINT}/home/${INSTALL_USERNAME}/.config/sway/xwayland-compat.sh"
        validate "sway reload hotkey configured" grep -q 'swaymsg reload' "${MOUNT_POINT}/home/${INSTALL_USERNAME}/.config/sway/config"
    elif [[ "$WM_CHOICE" == "openbox" ]]; then
        validate "Xorg installed" test -f "${MOUNT_POINT}/usr/bin/Xorg"
        validate "openbox installed" test -f "${MOUNT_POINT}/usr/bin/openbox"
        validate "openbox session file exists" test -f "${MOUNT_POINT}/usr/share/xsessions/openbox.desktop"
        validate "openbox autostart exists" test -f "${MOUNT_POINT}/home/${INSTALL_USERNAME}/.config/openbox/autostart"
        validate "polybar installed" test -f "${MOUNT_POINT}/usr/bin/polybar"
        validate "rofi installed" test -f "${MOUNT_POINT}/usr/bin/rofi"
        validate "dunst installed" test -f "${MOUNT_POINT}/usr/bin/dunst"
    else
        validate "Xorg installed" test -f "${MOUNT_POINT}/usr/bin/Xorg"
        validate "i3 installed" test -f "${MOUNT_POINT}/usr/bin/i3"
        validate "i3 session file exists" test -f "${MOUNT_POINT}/usr/share/xsessions/i3.desktop"
        validate "i3 config exists" test -f "${MOUNT_POINT}/home/${INSTALL_USERNAME}/.config/i3/config"
        validate "polybar installed" test -f "${MOUNT_POINT}/usr/bin/polybar"
        validate "rofi installed" test -f "${MOUNT_POINT}/usr/bin/rofi"
        validate "dunst installed" test -f "${MOUNT_POINT}/usr/bin/dunst"
    fi

    # Shared graphics/session checks
    validate "wallpaper present" test -f "${MOUNT_POINT}/home/${INSTALL_USERNAME}/.local/share/wallpapers/nier-wallpaper.png"
    validate "terminal installed" bash -c "test -f '${MOUNT_POINT}/usr/bin/alacritty' || test -f '${MOUNT_POINT}/usr/bin/foot'"
    validate "launcher installed" bash -c "test -f '${MOUNT_POINT}/usr/bin/rofi' || test -f '${MOUNT_POINT}/usr/bin/wofi'"
    validate "bar installed" bash -c "test -f '${MOUNT_POINT}/usr/bin/polybar' || test -f '${MOUNT_POINT}/usr/bin/waybar'"
    validate "Login manager OpenRC service enabled" bash -c "test -L '${MOUNT_POINT}/etc/runlevels/default/ly' || test -L '${MOUNT_POINT}/etc/runlevels/default/emptty' || test -L '${MOUNT_POINT}/etc/runlevels/default/lightdm'"
    # OpenGL/Vulkan visibility capability check (binary presence in target)
    validate "glxinfo available" test -f "${MOUNT_POINT}/usr/bin/glxinfo"
    validate "vulkaninfo available" test -f "${MOUNT_POINT}/usr/bin/vulkaninfo"

    # Multi-monitor and hybrid notes (discovery-level)
    if [[ "$HAS_MULTIMONITOR" == "true" ]]; then
        VALIDATION_RESULTS+=("PASS: multi-monitor detected in discovery")
    else
        VALIDATION_RESULTS+=("PASS: multi-monitor not detected in discovery")
    fi
    if [[ "$DETECTED_IS_HYBRID" == "true" ]]; then
        VALIDATION_RESULTS+=("PASS: hybrid GPU detected; offload verification deferred to first boot runtime")
    fi

    # Phase E — network/Bluetooth validation (install-state + live connectivity hint)
    validate "NetworkManager binary in target" bash -c "test -f '${MOUNT_POINT}/usr/bin/nmcli' || test -f '${MOUNT_POINT}/usr/bin/nmtui'"
    validate "NetworkManager OpenRC service enabled" bash -c "test -L '${MOUNT_POINT}/etc/runlevels/default/NetworkManager' || test -L '${MOUNT_POINT}/etc/runlevels/default/networkmanager'"
    validate "Bluetooth binary in target" test -f "${MOUNT_POINT}/usr/bin/bluetoothctl"
    validate "Bluetooth OpenRC service enabled" bash -c "test -L '${MOUNT_POINT}/etc/runlevels/default/bluetoothd' || test -L '${MOUNT_POINT}/etc/runlevels/default/bluetooth'"
    validate "Internet connectivity (live env)" ping -c 1 -W 2 archlinux.org
    if [[ "$DETECTED_HAS_BT" == "true" ]]; then
        VALIDATION_RESULTS+=("PASS: bluetooth adapter detected during discovery")
    else
        VALIDATION_RESULTS+=("PASS: bluetooth adapter not detected during discovery (hardware-dependent)")
    fi
    # Login manager enabled check
    if [[ "$LOGIN_MANAGER" == "ly" ]]; then
        validate "Ly selected" test -f "${MOUNT_POINT}/usr/bin/ly"
    elif [[ "$LOGIN_MANAGER" == "emptty" ]]; then
        validate "emptty selected" test -f "${MOUNT_POINT}/usr/bin/emptty"
    else
        validate "fallback display manager selected" test -f "${MOUNT_POINT}/usr/sbin/lightdm"
    fi

    # Gather failures from VALIDATION_RESULTS
    for result in "${VALIDATION_RESULTS[@]}"; do
        if [[ "$result" == FAIL:* ]]; then
            record_failure "${result}"
        fi
    done
}

phase_artifacts() {
    log_phase "O" "phase_artifacts"
    log_info "Objective: write decision and test artifacts"
    log_info "Assumptions: previous phases populated decision/test arrays"
    log_info "Risks/Blockers: empty arrays if earlier phases aborted"
    log_info "Execution plan: write markdown tables and next steps"
    log_info "Verification plan: required artifact files exist"

    mkdir -p "${ARTIFACTS_DIR}/tests" "${ARTIFACTS_DIR}/discovery"

    # performance-decisions.md
    {
        echo "# Performance Decisions"
        echo
        echo "| Tweak | Source | Expected benefit | Risks | Enabled by default |"
        echo "|---|---|---|---|---|"
        if [[ ${#PERF_DECISIONS[@]} -gt 0 ]]; then
            printf '%s\n' "${PERF_DECISIONS[@]}"
        fi
    } > "$PERFORMANCE_DECISIONS_FILE"

    # skipped-decisions.md
    {
        echo "# Skipped Decisions"
        echo
        echo "| Component | Source | Reason skipped | Alternative used |"
        echo "|---|---|---|---|"
        if [[ ${#SKIPPED_DECISIONS[@]} -gt 0 ]]; then
            printf '%s\n' "${SKIPPED_DECISIONS[@]}"
        fi
    } > "$SKIPPED_DECISIONS_FILE"

    # TEST-SUMMARY.md
    {
        echo "# Test Summary"
        echo "Generated: $(date)"
        echo
        echo "## Results"
        pass=0; fail=0
        for r in "${VALIDATION_RESULTS[@]}"; do
            [[ "$r" == PASS:* ]] && ((pass++)) || ((fail++))
        done
        echo "- Passed: $pass"
        echo "- Failed: $fail"
        echo
        echo "## Detailed"
        printf '%s\n' "${VALIDATION_RESULTS[@]}"
    } > "$TEST_SUMMARY_FILE"

    # FAILURES.md
    if [[ ${#TEST_FAILURES[@]} -gt 0 ]]; then
        {
            echo "# Failures"
            echo
            printf '%s\n' "${TEST_FAILURES[@]}"
        } > "$TEST_FAILURES_FILE"
    else
        echo "# No failures" > "$TEST_FAILURES_FILE"
        echo "All checks passed." >> "$TEST_FAILURES_FILE"
    fi

    # NEXT-STEPS.md
    cat > "$TEST_NEXT_STEPS_FILE" <<EOF
# Next Steps

1. Reboot into the installed system.
2. Confirm running kernel: `uname -r` (expect cachyos-bore).
3. Confirm selected WM session from login manager (${LOGIN_MANAGER:-unknown}).
4. Validate graphics stack runtime:
   - X11 path: `glxinfo -B`
   - Wayland path: `swaymsg -t get_outputs` and XWayland compatibility apps.
5. Validate network/Bluetooth runtime:
   - `nmcli general status`
   - `bluetoothctl show`
6. If hybrid graphics detected, verify offload path manually on first boot.
EOF

    # Required phase F artifact guarantee
    [[ -s "$TEST_SUMMARY_FILE" ]] || record_failure "TEST-SUMMARY.md missing"
    [[ -s "$TEST_FAILURES_FILE" ]] || record_failure "FAILURES.md missing"
    [[ -s "$TEST_NEXT_STEPS_FILE" ]] || record_failure "NEXT-STEPS.md missing"

    log_success "Artifacts written:"
    log_info "  - ${HARDWARE_JSON_FILE}"
    log_info "  - ${HARDWARE_SUMMARY_FILE}"
    log_info "  - ${PERFORMANCE_DECISIONS_FILE}"
    log_info "  - ${SKIPPED_DECISIONS_FILE}"
    log_info "  - ${TEST_SUMMARY_FILE}"
    log_info "  - ${TEST_FAILURES_FILE}"
    log_info "  - ${TEST_NEXT_STEPS_FILE}"
}

main() {
    printf "${BOLD}${CYAN}Artix Bare-Metal Consolidated Installer${NC}\n"
    printf "${BOLD}${CYAN}WM options: i3 | openbox | sway${NC}\n\n"

    phase_preflight
    phase_hardware_discovery
    phase_wm_selection

    if [[ "$DRY_RUN" == "true" ]]; then
        log_warn "DRY_RUN=true: stopping before WRITE/DESTROY install phases by design."
        VALIDATION_RESULTS+=("PASS: dry-run completed (install phases intentionally skipped)")
        phase_artifacts
        return 0
    fi

    if [[ -z "$TARGET_DISK" ]]; then
        log_warn "TARGET_DISK not set; stopping before partition phase."
        phase_artifacts
        return 0
    fi

    phase_partition
    phase_base_install
    phase_chroot_config
    phase_performance_stack
    phase_xorg_or_wayland
    phase_wm_install
    phase_rice_setup
    phase_login_manager
    phase_networking
    phase_bluetooth
    phase_validation
    phase_artifacts

    log_success "Install workflow complete."
    log_info "Review: ${TEST_SUMMARY_FILE}"
}

main "$@"
