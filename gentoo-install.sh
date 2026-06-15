#!/usr/bin/env bash
#
# gentoo-install.sh — Interactive Gentoo Linux installer
#
# Requirements:
#   - Boot from Gentoo minimal/installation media (or any live environment with
#     parted, wget/curl, tar, and bash)
#   - UEFI firmware
#   - Run as root
#   - Network: WiFi-only systems supported (uses iwd + systemd-networkd)
#
# Layout (entire disk):
#   1. EFI System Partition  512 MiB  FAT32  -> /boot/efi
#   2. Linux swap              2 GiB  swap
#   3. Linux root            remainder (ext4 / btrfs / xfs)  -> /
#
set -euo pipefail

readonly SCRIPT_NAME="$(basename "$0")"
readonly LOG_FILE="/var/log/gentoo-install.log"
readonly MNT="/mnt/gentoo"
readonly ESP_SIZE_MIB=512
readonly SWAP_SIZE_GIB=2

# ---------------------------------------------------------------------------
# Mirrors (China-first defaults)
# ---------------------------------------------------------------------------
declare -A MIRROR_NAMES=(
    [tuna]="Tsinghua TUNA (China)"
    [ustc]="USTC (China)"
    [aliyun]="Aliyun (China)"
    [official]="Gentoo Official"
)
declare -A MIRROR_BASE=(
    [tuna]="https://mirrors.tuna.tsinghua.edu.cn/gentoo"
    [ustc]="https://mirrors.ustc.edu.cn/gentoo"
    [aliyun]="https://mirrors.aliyun.com/gentoo"
    [official]="https://distfiles.gentoo.org"
)
declare -A MIRROR_RSYNC=(
    [tuna]="rsync://mirrors.tuna.tsinghua.edu.cn/gentoo-portage"
    [ustc]="rsync://rsync.mirrors.ustc.edu.cn/gentoo-portage"
    [aliyun]="rsync://rsync.mirrors.aliyun.com/gentoo-portage"
    [official]="rsync://rsync.gentoo.org/gentoo-portage"
)

STAGE3_LATEST="releases/amd64/autobuilds/current-stage3-amd64-systemd/latest-stage3-amd64-systemd.txt"

# Runtime configuration (filled by prompts)
MIRROR_KEY="tuna"
DISK=""
HOSTNAME="gentoo"
TIMEZONE="Asia/Shanghai"
LOCALE="en_US.UTF-8"
KEYMAP="us"
ROOT_PASSWORD=""
CREATE_USER="n"
USERNAME=""
USER_PASSWORD=""
CPU_CORES="$(nproc 2>/dev/null || echo 4)"
NETWORK_TYPE="wifi"
WIFI_SSID=""
WIFI_PASS=""
USE_RAM_BUILD="y"
RAM_TMPFS_GB=""
PERSIST_RAM_BUILD="y"
ROOT_FS="ext4"
BTRFS_COMPRESS="y"

declare -A FS_NAMES=(
    [ext4]="ext4"
    [btrfs]="Btrfs"
    [xfs]="XFS"
)
declare -A FS_NOTES=(
    [ext4]="Stable, compatible, easy (default)"
    [btrfs]="Snapshots, compression, checksums"
    [xfs]="Good for large files; common on RHEL"
)

# Partition device paths (set after partitioning)
PART_ESP=""
PART_SWAP=""
PART_ROOT=""

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------
log() {
    local msg="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
    echo "$msg" >>"$LOG_FILE"
    echo "$msg"
}

info()  { echo -e "\033[1;34m[INFO]\033[0m  $*"; log "INFO: $*"; }
ok()    { echo -e "\033[1;32m[ OK ]\033[0m  $*"; log "OK:   $*"; }
warn()  { echo -e "\033[1;33m[WARN]\033[0m  $*"; log "WARN: $*"; }
die()   { echo -e "\033[1;31m[ERR ]\033[0m  $*" >&2; log "ERR:  $*"; exit 1; }

prompt_default() {
    local var_name="$1" prompt_text="$2" default_val="$3"
    local input
    read -r -p "${prompt_text} [${default_val}]: " input
    if [[ -z "$input" ]]; then
        printf -v "$var_name" '%s' "$default_val"
    else
        printf -v "$var_name" '%s' "$input"
    fi
}

prompt_yes_no() {
    local var_name="$1" prompt_text="$2" default_val="${3:-n}"
    local hint="y/N"
    [[ "$default_val" == "y" ]] && hint="Y/n"
    local input
    read -r -p "${prompt_text} (${hint}): " input
    input="${input:-$default_val}"
    case "${input,,}" in
        y|yes) printf -v "$var_name" '%s' "y" ;;
        *)     printf -v "$var_name" '%s' "n" ;;
    esac
}

prompt_password() {
    local var_name="$1" prompt_text="$2"
    local pw pw2
    while true; do
        read -r -s -p "${prompt_text}: " pw
        echo
        read -r -s -p "Confirm password: " pw2
        echo
        if [[ -z "$pw" ]]; then
            warn "Password cannot be empty."
            continue
        fi
        if [[ "$pw" != "$pw2" ]]; then
            warn "Passwords do not match."
            continue
        fi
        printf -v "$var_name" '%s' "$pw"
        return 0
    done
}

# ---------------------------------------------------------------------------
# Pre-flight checks
# ---------------------------------------------------------------------------
require_root() {
    [[ $EUID -eq 0 ]] || die "Please run as root."
}

require_commands() {
    local missing=()
    for cmd in parted mkfs.fat mkswap swapon mount tar wget curl chroot blkid; do
        command -v "$cmd" &>/dev/null || missing+=("$cmd")
    done
    if ((${#missing[@]} > 0)); then
        die "Missing required commands: ${missing[*]}"
    fi
}

require_commands_for_root_fs() {
    local missing=()
    case "$ROOT_FS" in
        ext4)  command -v mkfs.ext4 &>/dev/null || missing+=(mkfs.ext4) ;;
        btrfs) command -v mkfs.btrfs &>/dev/null || missing+=(mkfs.btrfs)
               command -v btrfs &>/dev/null || missing+=(btrfs) ;;
        xfs)   command -v mkfs.xfs &>/dev/null || missing+=(mkfs.xfs) ;;
    esac
    if ((${#missing[@]} > 0)); then
        die "Missing ${ROOT_FS} formatting tools: ${missing[*]}"
    fi
}

root_fs_mount_options() {
    case "$ROOT_FS" in
        btrfs)
            local opts="subvol=@,noatime,space_cache=v2"
            [[ "$BTRFS_COMPRESS" == "y" ]] && opts="subvol=@,compress=zstd:3,noatime,space_cache=v2"
            echo "$opts"
            ;;
        xfs)   echo "noatime" ;;
        ext4)  echo "noatime" ;;
    esac
}

root_fs_fstab_options() {
    root_fs_mount_options
}

check_uefi() {
    if [[ ! -d /sys/firmware/efi ]]; then
        warn "UEFI not detected (/sys/firmware/efi missing)."
        prompt_yes_no CONTINUE_ANYWAY "Continue anyway?" "n"
        [[ "$CONTINUE_ANYWAY" == "y" ]] || die "Aborted."
    else
        ok "UEFI environment OK"
    fi
}

detect_wlan_iface() {
    ls /sys/class/net 2>/dev/null | grep -E '^wl' | head -1 || true
}

mirror_host() {
    local host="${MIRROR_BASE[$MIRROR_KEY]#https://}"
    echo "${host%%/*}"
}

network_is_up() {
    local host
    host="$(mirror_host)"
    ping -c1 -W5 "$host" &>/dev/null
}

connect_live_wifi() {
    local iface="$1" ssid="$2" pass="$3"

    if command -v iwctl &>/dev/null; then
        if [[ -n "$pass" ]]; then
            iwctl --passphrase "$pass" station "$iface" connect "$ssid"
        else
            iwctl station "$iface" connect "$ssid"
        fi
    elif command -v nmcli &>/dev/null; then
        if [[ -n "$pass" ]]; then
            nmcli dev wifi connect "$ssid" password "$pass" ifname "$iface"
        else
            nmcli dev wifi connect "$ssid" ifname "$iface"
        fi
    elif command -v wpa_supplicant &>/dev/null; then
        local conf="/tmp/wpa-gentoo-install.conf"
        if [[ -n "$pass" ]]; then
            wpa_passphrase "$ssid" "$pass" >"$conf"
        else
            cat >"$conf" <<EOF
network={
    ssid="$ssid"
    key_mgmt=NONE
}
EOF
        fi
        ip link set "$iface" up
        pkill -f "wpa_supplicant.*${iface}" 2>/dev/null || true
        wpa_supplicant -B -i "$iface" -c "$conf"
        sleep 2
        if command -v dhcpcd &>/dev/null; then
            dhcpcd "$iface"
        elif command -v dhclient &>/dev/null; then
            dhclient "$iface"
        elif command -v udhcpc &>/dev/null; then
            udhcpc -i "$iface"
        else
            die "Cannot get IP: missing DHCP client (dhcpcd/dhclient/udhcpc)"
        fi
    else
        die "Live environment missing WiFi tools; connect manually (iwctl/nmcli/wpa_supplicant) and retry"
    fi
}

ensure_network() {
    if network_is_up; then
        ok "Network connectivity OK"
        return 0
    fi

    if [[ "$NETWORK_TYPE" == "wired" ]]; then
        die "No network. Plug in Ethernet or configure network in Live environment, then retry."
    fi

    [[ -n "$WIFI_SSID" ]] || die "No network and no WiFi SSID provided."

    local iface
    iface="$(detect_wlan_iface)"
    [[ -n "$iface" ]] || die "No wireless interface (wlan*/wlp*). Check WiFi hardware."

    info "No network in Live env; connecting WiFi: ${WIFI_SSID} (${iface})"
    rfkill unblock wifi 2>/dev/null || true
    ip link set "$iface" up 2>/dev/null || true
    connect_live_wifi "$iface" "$WIFI_SSID" "$WIFI_PASS"

    local i
    for i in 1 2 3 4 5; do
        sleep 2
        network_is_up && break
    done

    network_is_up || die "WiFi connection failed; check SSID/password or connect manually."
    ok "WiFi connected"
}

collect_network_settings() {
    echo
    info "Network settings"
    echo "  1) WiFi only (default, no Ethernet port)"
    echo "  2) Ethernet only"
    echo "  3) WiFi + Ethernet"
    local choice
    read -r -p "Choose [1]: " choice
    choice="${choice:-1}"
    case "$choice" in
        1) NETWORK_TYPE="wifi" ;;
        2) NETWORK_TYPE="wired" ;;
        3) NETWORK_TYPE="both" ;;
        *) die "Invalid choice: $choice" ;;
    esac

    if [[ "$NETWORK_TYPE" == "wifi" || "$NETWORK_TYPE" == "both" ]]; then
        prompt_default WIFI_SSID "WiFi SSID" "$WIFI_SSID"
        [[ -n "$WIFI_SSID" ]] || die "WiFi SSID cannot be empty."
        read -r -s -p "WiFi password (empty=open network): " WIFI_PASS
        echo
        local iface
        iface="$(detect_wlan_iface)"
        if [[ -n "$iface" ]]; then
            ok "Wireless interface: $iface"
        else
            warn "No wireless interface yet; WiFi config will be written for use after reboot."
        fi
    fi
}

partition_suffix() {
    local disk="$1" num="$2"
    if [[ "$disk" =~ [0-9]$ ]]; then
        echo "${disk}p${num}"
    else
        echo "${disk}${num}"
    fi
}

detect_mem_gb() {
    awk '/^MemTotal:/ { printf "%.0f\n", $2/1024/1024 }' /proc/meminfo
}

suggest_ram_tmpfs_gb() {
    local mem="${1:-$(detect_mem_gb)}"
    local half=$((mem / 2))
    (( half < 2 )) && half=2
    (( half > 12 )) && half=12
    echo "$half"
}

# ---------------------------------------------------------------------------
# Interactive configuration
# ---------------------------------------------------------------------------
select_mirror() {
    echo
    info "Select mirror:"
    local keys=(tuna ustc aliyun official)
    local i=1
    for key in "${keys[@]}"; do
        echo "  ${i}) ${MIRROR_NAMES[$key]}"
        ((i++))
    done
    local choice
    read -r -p "Choose [1]: " choice
    choice="${choice:-1}"
    case "$choice" in
        1) MIRROR_KEY="tuna" ;;
        2) MIRROR_KEY="ustc" ;;
        3) MIRROR_KEY="aliyun" ;;
        4) MIRROR_KEY="official" ;;
        *) die "Invalid choice: $choice" ;;
    esac
    ok "Mirror: ${MIRROR_NAMES[$MIRROR_KEY]}"
}

select_disk() {
    echo
    info "Available disks:"
    lsblk -d -o NAME,SIZE,TYPE,MODEL,TRAN 2>/dev/null || lsblk -d -o NAME,SIZE,TYPE,MODEL
    echo
    local disks=()
    while IFS= read -r line; do
        [[ -n "$line" ]] && disks+=("$line")
    done < <(lsblk -d -n -o NAME,TYPE | awk '$2=="disk"{print "/dev/"$1}')

    if ((${#disks[@]} == 0)); then
        die "No disks found."
    fi

    if ((${#disks[@]} == 1)); then
        DISK="${disks[0]}"
        info "Only one disk found: $DISK"
        prompt_yes_no USE_DEFAULT "Use this disk?" "y"
        [[ "$USE_DEFAULT" == "y" ]] || select_disk_manual
    else
        select_disk_manual
    fi

    [[ -b "$DISK" ]] || die "Not a block device: $DISK"

    if mount | grep -q "^${DISK}"; then
        warn "Mounted partitions on $DISK:"
        mount | grep "^${DISK}" || true
        prompt_yes_no UNMOUNT "Try to unmount?" "y"
        if [[ "$UNMOUNT" == "y" ]]; then
            umount -R "${DISK}"* 2>/dev/null || umount "${DISK}"* 2>/dev/null || true
            swapoff -a 2>/dev/null || true
        fi
    fi
}

select_disk_manual() {
    read -r -p "Enter target disk (e.g. /dev/nvme0n1): " DISK
    [[ -n "$DISK" ]] || die "Disk cannot be empty."
}

select_root_filesystem() {
    echo
    info "Select root filesystem:"
    local keys=(ext4 btrfs xfs)
    local i=1
    for key in "${keys[@]}"; do
        echo "  ${i}) ${FS_NAMES[$key]}"
        echo "      ${FS_NOTES[$key]}"
        ((i++))
    done
    local choice
    read -r -p "Choose [1] (ext4): " choice
    choice="${choice:-1}"
    case "$choice" in
        1) ROOT_FS="ext4" ;;
        2) ROOT_FS="btrfs" ;;
        3) ROOT_FS="xfs" ;;
        *) die "Invalid choice: $choice" ;;
    esac
    ok "Root filesystem: ${FS_NAMES[$ROOT_FS]}"

    if [[ "$ROOT_FS" == "btrfs" ]]; then
        echo "  Btrfs will create @ subvolume as / and write fstab."
        prompt_yes_no BTRFS_COMPRESS "Enable zstd transparent compression?" "y"
    fi

    require_commands_for_root_fs
}

collect_settings() {
    echo
    info "Basic settings"
    prompt_default HOSTNAME "Hostname" "$HOSTNAME"
    prompt_default TIMEZONE "Timezone" "$TIMEZONE"
    echo "Common locales: en_US.UTF-8, zh_CN.UTF-8"
    prompt_default LOCALE "System locale" "$LOCALE"
    prompt_default KEYMAP "Console keymap" "$KEYMAP"
    prompt_default CPU_CORES "MAKEOPTS -j (parallel jobs)" "$CPU_CORES"

    echo
    prompt_password ROOT_PASSWORD "Set root password"

    prompt_yes_no CREATE_USER "Create a regular user?" "n"
    if [[ "$CREATE_USER" == "y" ]]; then
        prompt_default USERNAME "Username" "gentoo"
        prompt_password USER_PASSWORD "User password"
    fi

    echo
    info "Build / SSD options"
    local mem_gb
    mem_gb="$(detect_mem_gb)"
    RAM_TMPFS_GB="${RAM_TMPFS_GB:-$(suggest_ram_tmpfs_gb "$mem_gb")}"
    echo "  RAM: ${mem_gb} GiB (detected)"
    echo "  Gentoo builds create heavy temp I/O in /var/tmp/portage."
    echo "  Mounting builds on tmpfs reduces SSD writes."
    echo "  This script uses gentoo-kernel-bin; minimal compile during install."
    prompt_yes_no USE_RAM_BUILD "Use RAM disk (tmpfs) for builds?" "y"
    if [[ "$USE_RAM_BUILD" == "y" ]]; then
        prompt_default RAM_TMPFS_GB "RAM tmpfs size (GiB)" "$RAM_TMPFS_GB"
        if (( RAM_TMPFS_GB > mem_gb - 2 )); then
            warn "tmpfs ${RAM_TMPFS_GB} GiB is close to total RAM; leave at least 2 GiB for the system."
        fi
        prompt_yes_no PERSIST_RAM_BUILD "Keep RAM build after install (add to fstab)?" "y"
    fi
}

confirm_install() {
    echo
    echo "========================================"
    echo " Installation summary"
    echo "========================================"
    echo " Disk:            $DISK  (ALL DATA WILL BE ERASED)"
    echo " Layout:"
    echo "   1  ESP   ${ESP_SIZE_MIB} MiB  FAT32   /boot/efi"
    echo "   2  swap  ${SWAP_SIZE_GIB} GiB  swap"
    if [[ "$ROOT_FS" == "btrfs" ]]; then
        if [[ "$BTRFS_COMPRESS" == "y" ]]; then
            echo "   3  root  rest    btrfs (subvol=@, zstd)  /"
        else
            echo "   3  root  rest    btrfs (subvol=@)  /"
        fi
    else
        echo "   3  root  rest    ${ROOT_FS}    /"
    fi
    echo " Boot:       UEFI + GRUB + systemd stage3"
    echo " Mirror:     ${MIRROR_NAMES[$MIRROR_KEY]}"
    echo " Hostname: $HOSTNAME"
    echo " Timezone:   $TIMEZONE"
    echo " Locale:         $LOCALE"
    echo " MAKEOPTS:       -j${CPU_CORES}"
    case "$NETWORK_TYPE" in
        wifi)  echo " Network:         WiFi (iwd) — ${WIFI_SSID}" ;;
        wired) echo " Network:         Ethernet (systemd-networkd)" ;;
        both)  echo " Network:         WiFi + Ethernet — ${WIFI_SSID}" ;;
    esac
    if [[ "$USE_RAM_BUILD" == "y" ]]; then
        echo " Build:           tmpfs ${RAM_TMPFS_GB} GiB -> /var/tmp/portage"
        [[ "$PERSIST_RAM_BUILD" == "y" ]] && echo "                  persisted in fstab"
    else
        echo " Build:           writes to SSD (/var/tmp/portage)"
    fi
    [[ "$CREATE_USER" == "y" ]] && echo " User:            $USERNAME"
    echo "========================================"
    echo
    warn "This cannot be undone! Confirm the target disk."
    local confirm
    read -r -p "Type disk name to confirm (e.g. nvme0n1): " confirm
    local disk_short="${DISK#/dev/}"
    [[ "$confirm" == "$disk_short" ]] || die "Confirmation failed, aborted."
}

# ---------------------------------------------------------------------------
# Installation steps
# ---------------------------------------------------------------------------
partition_disk() {
    info "Partitioning $DISK ..."
    local esp_end_mib=$((ESP_SIZE_MIB + 1))          # 1–513 MiB => 512 MiB ESP
    local swap_end_mib=$((esp_end_mib + SWAP_SIZE_GIB * 1024))

    parted -s "$DISK" mklabel gpt
    parted -s "$DISK" mkpart ESP fat32 1MiB "${esp_end_mib}MiB"
    parted -s "$DISK" set 1 esp on
    parted -s "$DISK" mkpart swap linux-swap "${esp_end_mib}MiB" "${swap_end_mib}MiB"
    parted -s "$DISK" mkpart root "${ROOT_FS}" "${swap_end_mib}MiB" 100%

    partprobe "$DISK" 2>/dev/null || true
    sleep 2

    PART_ESP="$(partition_suffix "$DISK" 1)"
    PART_SWAP="$(partition_suffix "$DISK" 2)"
    PART_ROOT="$(partition_suffix "$DISK" 3)"

    ok "Partitions: $PART_ESP, $PART_SWAP, $PART_ROOT"
}

format_partitions() {
    info "Formatting filesystems ..."
    mkfs.fat -F32 -n EFI "$PART_ESP"
    mkswap -L swap "$PART_SWAP"

    case "$ROOT_FS" in
        ext4)
            mkfs.ext4 -F -L root "$PART_ROOT"
            ;;
        btrfs)
            mkfs.btrfs -f -L root "$PART_ROOT"
            ;;
        xfs)
            mkfs.xfs -f -L root "$PART_ROOT"
            ;;
        *)
            die "Unknown filesystem: $ROOT_FS"
            ;;
    esac
    ok "Format complete (${FS_NAMES[$ROOT_FS]})"
}

setup_btrfs_subvolume() {
    info "Creating Btrfs subvolume @ ..."
    mkdir -p "$MNT"
    mount "$PART_ROOT" "$MNT"
    btrfs subvolume create "$MNT/@"
    umount "$MNT"
    ok "Btrfs subvolume @ created"
}

mount_root_partition() {
    mount -o "$(root_fs_mount_options)" "$PART_ROOT" "$MNT"
}

download_stage3() {
    local base="${MIRROR_BASE[$MIRROR_KEY]}"
    local latest_url="${base}/${STAGE3_LATEST}"
    info "Fetching stage3 metadata from $latest_url"

    local meta
    meta="$(curl -fsSL "$latest_url")" || die "Failed to fetch stage3 list."

    local tarball
    tarball="$(echo "$meta" | grep '\.tar\.xz' | grep -v 'BEGIN\|SIGNATURE' | awk '{print $1; exit}')"
    [[ -n "$tarball" ]] || die "Failed to parse stage3 filename."

    local stage3_dir="${base}/releases/amd64/autobuilds/current-stage3-amd64-systemd"
    local stage3_url="${stage3_dir}/${tarball}"
    local hashfile="${tarball}.sha256"
    local tmp="/tmp/${tarball}"

    info "Downloading stage3: $tarball"
    info "(~250-500 MB, please wait)"

    if curl -fsSL -o "/tmp/${hashfile}" "${stage3_dir}/${hashfile}" 2>/dev/null; then
        curl -fsSL -o "$tmp" "$stage3_url"
        (cd /tmp && sha256sum -c "$hashfile") || die "stage3 checksum verification failed."
    else
        warn "No SHA256 file found; skipping verification."
        curl -fSL -o "$tmp" "$stage3_url"
    fi

    info "Extracting stage3 to ${MNT} ..."
    tar xpf "$tmp" -C "$MNT" --xattrs-include='*.*' --numeric-owner
    rm -f "$tmp" "/tmp/${hashfile}"
    ok "stage3 extracted"
}

mount_filesystems() {
    info "Mounting filesystems ..."
    mkdir -p "$MNT"

    if [[ "$ROOT_FS" == "btrfs" ]]; then
        setup_btrfs_subvolume
    fi

    mount_root_partition
    mkdir -p "$MNT/boot/efi"
    mount "$PART_ESP" "$MNT/boot/efi"
    swapon "$PART_SWAP"
    ok "Mount complete"
}

prepare_chroot() {
    info "Preparing chroot ..."
    cp -L /etc/resolv.conf "$MNT/etc/" 2>/dev/null || true

    mount --types proc /proc "$MNT/proc"
    mount --rbind /sys "$MNT/sys"
    mount --make-rslave "$MNT/sys"
    mount --rbind /dev "$MNT/dev"
    mount --make-rslave "$MNT/dev"
    mount --bind /run "$MNT/run"
    mount --make-slave "$MNT/run"
    ok "Chroot ready"
}

generate_chroot_script() {
    local uuid_root uuid_esp
    uuid_root="$(blkid -s UUID -o value "$PART_ROOT")"
    uuid_esp="$(blkid -s UUID -o value "$PART_ESP")"
    local uuid_swap
    uuid_swap="$(blkid -s UUID -o value "$PART_SWAP")"

    cat > /tmp/gentoo-chroot-install.sh <<CHROOT_EOF
#!/bin/bash
set -euo pipefail

export LC_ALL=C.UTF-8

info()  { echo -e "\033[1;34m[chroot]\033[0m \$*"; }
die()   { echo -e "\033[1;31m[chroot ERR]\033[0m \$*" >&2; exit 1; }

HOSTNAME="${HOSTNAME}"
TIMEZONE="${TIMEZONE}"
LOCALE="${LOCALE}"
KEYMAP="${KEYMAP}"
CPU_CORES="${CPU_CORES}"
MIRROR_RSYNC="${MIRROR_RSYNC[$MIRROR_KEY]}"
ROOT_PASSWORD='$(printf '%s' "$ROOT_PASSWORD" | sed "s/'/'\\\\''/g")'
CREATE_USER="${CREATE_USER}"
USERNAME="${USERNAME}"
USER_PASSWORD='$(printf '%s' "${USER_PASSWORD:-}" | sed "s/'/'\\\\''/g")'
NETWORK_TYPE="${NETWORK_TYPE}"
WIFI_SSID='$(printf '%s' "$WIFI_SSID" | sed "s/'/'\\\\''/g")'
WIFI_PASS='$(printf '%s' "$WIFI_PASS" | sed "s/'/'\\\\''/g")'
USE_RAM_BUILD="${USE_RAM_BUILD}"
RAM_TMPFS_GB="${RAM_TMPFS_GB}"
PERSIST_RAM_BUILD="${PERSIST_RAM_BUILD}"
ROOT_FS="${ROOT_FS}"
BTRFS_COMPRESS="${BTRFS_COMPRESS}"
FSTAB_ROOT_OPTS="$(root_fs_fstab_options)"
UUID_ROOT="${uuid_root}"
UUID_ESP="${uuid_esp}"
UUID_SWAP="${uuid_swap}"

# ---- fstab ----
info "Writing /etc/fstab"
cat > /etc/fstab <<FSTAB
UUID=\${UUID_ROOT}  /           \${ROOT_FS}  \${FSTAB_ROOT_OPTS}  0 1
UUID=\${UUID_ESP}   /boot/efi   vfat  noatime,fmask=0077,dmask=0077,codepage=437,iocharset=iso8859-1,shortname=mixed,utf8  0 2
UUID=\${UUID_SWAP}  none        swap  sw                   0 0
FSTAB

if [[ "\${ROOT_FS}" == "btrfs" ]]; then
    info "Installing Btrfs tools"
    emerge --ask=n sys-fs/btrfs-progs
fi

if [[ "\${USE_RAM_BUILD}" == "y" && "\${PERSIST_RAM_BUILD}" == "y" ]]; then
    echo "tmpfs  /var/tmp/portage  tmpfs  defaults,noatime,mode=1777,size=\${RAM_TMPFS_GB}G  0 0" >> /etc/fstab
fi

# ---- ram build (tmpfs) ----
setup_ram_build() {
    if [[ "\${USE_RAM_BUILD}" != "y" ]]; then
        return 0
    fi
    info "Mounting build tmpfs \${RAM_TMPFS_GB}G -> /var/tmp/portage"
    mkdir -p /var/tmp/portage
    if mountpoint -q /var/tmp/portage; then
        umount /var/tmp/portage 2>/dev/null || true
    fi
    mount -t tmpfs -o "size=\${RAM_TMPFS_GB}G,noatime,mode=1777" tmpfs /var/tmp/portage
}
setup_ram_build

# ---- hostname ----
echo "\${HOSTNAME}" > /etc/hostname

# ---- make.conf ----
info "Configuring /etc/portage/make.conf"
cat >> /etc/portage/make.conf <<MAKECONF

# Added by gentoo-install.sh
COMMON_FLAGS="-O2 -pipe -march=native"
MAKEOPTS="-j\${CPU_CORES}"
EMERGE_DEFAULT_OPTS="--jobs=\$(( CPU_CORES / 2 > 1 ? CPU_CORES / 2 : 1 )) --load-average=\${CPU_CORES}"
PORTAGE_TMPDIR="/var/tmp/portage"
FEATURES="compress-build-logs"
MAKECONF

# ---- portage mirror ----
info "Configuring Portage mirror"
mkdir -p /etc/portage/repos.conf
cat > /etc/portage/repos.conf/gentoo.conf <<REPOS
[DEFAULT]
main-repo = gentoo

[gentoo]
location = /var/db/repos/gentoo
sync-type = rsync
sync-uri = \${MIRROR_RSYNC}
auto-sync = yes
REPOS

# ---- sync ----
info "Syncing Portage tree (may take a few minutes)"
if command -v emerge-webrsync &>/dev/null; then
    emerge-webrsync || emerge --sync
else
    emerge --sync
fi

# ---- locale & timezone ----
info "Configuring locale and timezone"
sed -i 's/^#\\(\${LOCALE} UTF-8\\)/\\1/' /etc/locale.gen 2>/dev/null || true
grep -q "\${LOCALE} UTF-8" /etc/locale.gen || echo "\${LOCALE} UTF-8" >> /etc/locale.gen
locale-gen
echo "LANG=\${LOCALE}" > /etc/env.d/02locale
env-update && source /etc/profile

echo "\${TIMEZONE}" > /etc/timezone
emerge --ask=n sys-libs/timezone-data
emerge --config sys-libs/timezone-data

# ---- console ----
cat > /etc/vconsole.conf <<VCON
KEYMAP=\${KEYMAP}
VCON

# ---- packages ----
info "Installing kernel, firmware, and GRUB (may take a while)"
emerge --ask=n \\
    sys-kernel/gentoo-kernel-bin \\
    sys-kernel/linux-firmware \\
    sys-boot/grub \\
    sys-apps/pciutils

info "Installing common tools"
emerge --ask=n \\
    app-editors/vim \\
    net-misc/curl \\
    net-misc/wget \\
    sys-process/htop

# ---- network ----
configure_network() {
    mkdir -p /etc/systemd/network

    if [[ "\${NETWORK_TYPE}" == "wired" || "\${NETWORK_TYPE}" == "both" ]]; then
        info "Configuring wired network (systemd-networkd)"
        cat > /etc/systemd/network/20-wired.network <<'WIRED'
[Match]
Name=en*
Name=eth*
Name=eno*
Name=ens*
Name=enp*

[Network]
DHCP=yes
WIRED
    fi

    if [[ "\${NETWORK_TYPE}" == "wifi" || "\${NETWORK_TYPE}" == "both" ]]; then
        info "Configuring WiFi (iwd + systemd-networkd)"
        emerge --ask=n net-wireless/iwd

        mkdir -p /var/lib/iwd
        if [[ -n "\${WIFI_PASS}" ]]; then
            cat > "/var/lib/iwd/\${WIFI_SSID}.psk" <<PSK
[Security]
Passphrase=\${WIFI_PASS}
PSK
        else
            cat > "/var/lib/iwd/\${WIFI_SSID}.psk" <<PSK
[Security]
PSK
        fi

        cat > /etc/systemd/network/25-wireless.network <<'WLAN'
[Match]
Name=wlan*
Name=wlp*

[Network]
DHCP=yes
WLAN

        systemctl enable iwd.service
    fi

    systemctl enable systemd-networkd.service
    systemctl enable systemd-timesyncd.service
}
configure_network

# ---- bootloader ----
info "Installing GRUB (UEFI)"
grub-install --target=x86_64-efi --efi-directory=/boot/efi --removable
grub-mkconfig -o /boot/grub/grub.cfg

# ---- passwords & user ----
info "Setting root password"
echo "root:\${ROOT_PASSWORD}" | chpasswd

if [[ "\${CREATE_USER}" == "y" && -n "\${USERNAME}" ]]; then
    info "Creating user \${USERNAME}"
    useradd -m -G users,wheel,audio,video,usb -s /bin/bash "\${USERNAME}"
    echo "\${USERNAME}:\${USER_PASSWORD}" | chpasswd
    emerge --ask=n app-eselect/eselect-vim 2>/dev/null || true
fi

info "Chroot configuration complete"
CHROOT_EOF

    chmod +x /tmp/gentoo-chroot-install.sh
}

run_chroot_install() {
    info "Running installation inside chroot ..."
    info "This may take 30 minutes to several hours depending on network and CPU."
    cp /tmp/gentoo-chroot-install.sh "$MNT/tmp/gentoo-chroot-install.sh"
    chroot "$MNT" /tmp/gentoo-chroot-install.sh
    rm -f "$MNT/tmp/gentoo-chroot-install.sh"
    ok "Chroot installation complete"
}

cleanup_and_finish() {
    info "Cleaning up mounts ..."
    swapoff "$PART_SWAP" 2>/dev/null || true
    umount -l "$MNT/boot/efi" 2>/dev/null || umount "$MNT/boot/efi"
    umount -l "$MNT/dev" 2>/dev/null || true
    umount -l "$MNT/proc" 2>/dev/null || true
    umount -l "$MNT/run" 2>/dev/null || true
    umount -l "$MNT/sys" 2>/dev/null || true
    umount -l "$MNT" 2>/dev/null || umount "$MNT"

    echo
    echo "========================================"
    ok "Gentoo installation complete!"
    echo "========================================"
    echo
    echo "  Reboot after removing install media:"
    echo "    reboot"
    echo
    echo "  First login: root / (your password)"
    [[ "$CREATE_USER" == "y" ]] && echo "  User: $USERNAME"
    if [[ "$NETWORK_TYPE" == "wifi" || "$NETWORK_TYPE" == "both" ]]; then
        echo "  WiFi preconfigured SSID: $WIFI_SSID"
        echo "  Manage WiFi: iwctl station <device> connect <SSID>"
        echo "  Scan networks: iwctl station <device> get-networks"
    fi
    if [[ "$ROOT_FS" == "btrfs" ]]; then
        echo "  Root FS:       Btrfs (subvol=@)"
        echo "  Btrfs snapshot: btrfs subvolume snapshot / /snapshots/before-update-\$(date +%F)"
    fi
    echo
    echo "  Log: $LOG_FILE"
    echo "========================================"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
    mkdir -p "$(dirname "$LOG_FILE")"
    touch "$LOG_FILE"

    echo "========================================"
    echo " Interactive Gentoo Installer (UEFI + systemd)"
    echo "========================================"
    echo

    require_root
    require_commands
    check_uefi

    select_mirror
    collect_network_settings
    ensure_network
    select_disk
    select_root_filesystem
    collect_settings
    confirm_install

    partition_disk
    format_partitions
    mount_filesystems
    download_stage3
    prepare_chroot
    generate_chroot_script
    run_chroot_install
    cleanup_and_finish
}

main "$@"
