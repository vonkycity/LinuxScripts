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
#   3. Linux root            remainder (ext4 / btrfs / xfs, 可选)  -> /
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
    [tuna]="清华大学 TUNA"
    [ustc]="中国科学技术大学 USTC"
    [aliyun]="阿里云 Aliyun"
    [official]="Gentoo 官方 Official"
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
    [ext4]="成熟稳定，兼容性好，上手简单（默认）"
    [btrfs]="支持快照/压缩/校验，适合长期维护 Gentoo"
    [xfs]="高并发与大文件表现好，RHEL 等常用"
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
        read -r -s -p "请再次输入 Confirm: " pw2
        echo
        if [[ -z "$pw" ]]; then
            warn "密码不能为空 Password cannot be empty."
            continue
        fi
        if [[ "$pw" != "$pw2" ]]; then
            warn "两次输入不一致 Passwords do not match."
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
    [[ $EUID -eq 0 ]] || die "请使用 root 权限运行 Please run as root."
}

require_commands() {
    local missing=()
    for cmd in parted mkfs.fat mkswap swapon mount tar wget curl chroot blkid; do
        command -v "$cmd" &>/dev/null || missing+=("$cmd")
    done
    if ((${#missing[@]} > 0)); then
        die "缺少必要命令 Missing required commands: ${missing[*]}"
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
        die "缺少 ${ROOT_FS} 格式化工具 Missing: ${missing[*]}"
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
        warn "未检测到 UEFI 环境 (/sys/firmware/efi 不存在)。"
        prompt_yes_no CONTINUE_ANYWAY "仍要继续吗 Continue anyway?" "n"
        [[ "$CONTINUE_ANYWAY" == "y" ]] || die "已取消 Aborted."
    else
        ok "UEFI 环境检测通过"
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
            die "无法获取 IP：缺少 DHCP 客户端 (dhcpcd/dhclient/udhcpc)"
        fi
    else
        die "Live 环境缺少 WiFi 工具，请手动连接网络后重试 (iwctl / nmcli / wpa_supplicant)"
    fi
}

ensure_network() {
    if network_is_up; then
        ok "网络连接正常 Network connectivity OK"
        return 0
    fi

    if [[ "$NETWORK_TYPE" == "wired" ]]; then
        die "无网络连接。请插入网线或在 Live 环境中手动配置网络后再运行脚本。"
    fi

    [[ -n "$WIFI_SSID" ]] || die "无网络连接，且未提供 WiFi SSID。"

    local iface
    iface="$(detect_wlan_iface)"
    [[ -n "$iface" ]] || die "未检测到无线网卡 (wlan*/wlp*)。请确认 WiFi 硬件可用。"

    info "Live 环境无网络，正在连接 WiFi: ${WIFI_SSID} (${iface})"
    rfkill unblock wifi 2>/dev/null || true
    ip link set "$iface" up 2>/dev/null || true
    connect_live_wifi "$iface" "$WIFI_SSID" "$WIFI_PASS"

    local i
    for i in 1 2 3 4 5; do
        sleep 2
        network_is_up && break
    done

    network_is_up || die "WiFi 连接失败，请检查 SSID/密码或手动连接后重试。"
    ok "WiFi 已连接 WiFi connected"
}

collect_network_settings() {
    echo
    info "网络设置 Network settings"
    echo "  1) 仅 WiFi (默认，适合无网口设备)"
    echo "  2) 仅有线 Ethernet"
    echo "  3) WiFi + 有线"
    local choice
    read -r -p "请选择 [1]: " choice
    choice="${choice:-1}"
    case "$choice" in
        1) NETWORK_TYPE="wifi" ;;
        2) NETWORK_TYPE="wired" ;;
        3) NETWORK_TYPE="both" ;;
        *) die "无效选择 Invalid choice: $choice" ;;
    esac

    if [[ "$NETWORK_TYPE" == "wifi" || "$NETWORK_TYPE" == "both" ]]; then
        prompt_default WIFI_SSID "WiFi 名称 (SSID)" "$WIFI_SSID"
        [[ -n "$WIFI_SSID" ]] || die "WiFi SSID 不能为空。"
        read -r -s -p "WiFi 密码 (留空=开放网络): " WIFI_PASS
        echo
        local iface
        iface="$(detect_wlan_iface)"
        if [[ -n "$iface" ]]; then
            ok "检测到无线网卡 Wireless interface: $iface"
        else
            warn "暂未检测到无线网卡，安装阶段将写入 WiFi 配置供重启后使用。"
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
    info "选择镜像源 Select mirror:"
    local keys=(tuna ustc aliyun official)
    local i=1
    for key in "${keys[@]}"; do
        echo "  ${i}) ${MIRROR_NAMES[$key]}"
        ((i++))
    done
    local choice
    read -r -p "请选择 [1]: " choice
    choice="${choice:-1}"
    case "$choice" in
        1) MIRROR_KEY="tuna" ;;
        2) MIRROR_KEY="ustc" ;;
        3) MIRROR_KEY="aliyun" ;;
        4) MIRROR_KEY="official" ;;
        *) die "无效选择 Invalid choice: $choice" ;;
    esac
    ok "镜像源: ${MIRROR_NAMES[$MIRROR_KEY]}"
}

select_disk() {
    echo
    info "可用磁盘 Available disks:"
    lsblk -d -o NAME,SIZE,TYPE,MODEL,TRAN 2>/dev/null || lsblk -d -o NAME,SIZE,TYPE,MODEL
    echo
    local disks=()
    while IFS= read -r line; do
        [[ -n "$line" ]] && disks+=("$line")
    done < <(lsblk -d -n -o NAME,TYPE | awk '$2=="disk"{print "/dev/"$1}')

    if ((${#disks[@]} == 0)); then
        die "未找到可用磁盘 No disks found."
    fi

    if ((${#disks[@]} == 1)); then
        DISK="${disks[0]}"
        info "仅有一块磁盘，默认使用 Only one disk found: $DISK"
        prompt_yes_no USE_DEFAULT "使用此磁盘 Use this disk?" "y"
        [[ "$USE_DEFAULT" == "y" ]] || select_disk_manual
    else
        select_disk_manual
    fi

    [[ -b "$DISK" ]] || die "不是有效块设备 Not a block device: $DISK"

    if mount | grep -q "^${DISK}"; then
        warn "磁盘 $DISK 上有已挂载分区 Mounted partitions detected on $DISK:"
        mount | grep "^${DISK}" || true
        prompt_yes_no UNMOUNT "尝试卸载 Try to unmount?" "y"
        if [[ "$UNMOUNT" == "y" ]]; then
            umount -R "${DISK}"* 2>/dev/null || umount "${DISK}"* 2>/dev/null || true
            swapoff -a 2>/dev/null || true
        fi
    fi
}

select_disk_manual() {
    read -r -p "请输入目标磁盘 Enter target disk (e.g. /dev/nvme0n1): " DISK
    [[ -n "$DISK" ]] || die "磁盘不能为空 Disk cannot be empty."
}

select_root_filesystem() {
    echo
    info "选择根分区文件系统 Select root filesystem:"
    local keys=(ext4 btrfs xfs)
    local i=1
    for key in "${keys[@]}"; do
        echo "  ${i}) ${FS_NAMES[$key]}"
        echo "      ${FS_NOTES[$key]}"
        ((i++))
    done
    local choice
    read -r -p "请选择 [1] (ext4): " choice
    choice="${choice:-1}"
    case "$choice" in
        1) ROOT_FS="ext4" ;;
        2) ROOT_FS="btrfs" ;;
        3) ROOT_FS="xfs" ;;
        *) die "无效选择 Invalid choice: $choice" ;;
    esac
    ok "根文件系统 Root FS: ${FS_NAMES[$ROOT_FS]}"

    if [[ "$ROOT_FS" == "btrfs" ]]; then
        echo "  Btrfs 将创建 @ 子卷作为根目录，并写入 fstab。"
        prompt_yes_no BTRFS_COMPRESS "启用 zstd 透明压缩 Enable zstd compression?" "y"
    fi

    require_commands_for_root_fs
}

collect_settings() {
    echo
    info "基本系统设置 Basic settings"
    prompt_default HOSTNAME "主机名 Hostname" "$HOSTNAME"
    prompt_default TIMEZONE "时区 Timezone" "$TIMEZONE"
    echo "常用 locale: en_US.UTF-8, zh_CN.UTF-8"
    prompt_default LOCALE "系统 locale" "$LOCALE"
    prompt_default KEYMAP "控制台键盘 Console keymap" "$KEYMAP"
    prompt_default CPU_CORES "并行编译线程 MAKEOPTS -j" "$CPU_CORES"

    echo
    prompt_password ROOT_PASSWORD "设置 root 密码 Set root password"

    prompt_yes_no CREATE_USER "是否创建普通用户 Create a regular user?" "n"
    if [[ "$CREATE_USER" == "y" ]]; then
        prompt_default USERNAME "用户名 Username" "gentoo"
        prompt_password USER_PASSWORD "用户密码 User password"
    fi

    echo
    info "编译与 SSD 保护 Build / SSD options"
    local mem_gb
    mem_gb="$(detect_mem_gb)"
    RAM_TMPFS_GB="${RAM_TMPFS_GB:-$(suggest_ram_tmpfs_gb "$mem_gb")}"
    echo "  内存 RAM: ${mem_gb} GiB（检测到）"
    echo "  Gentoo 编译时会在 /var/tmp/portage 产生大量临时读写。"
    echo "  将编译目录挂载到内存盘 (tmpfs) 可显著减少 SSD 写入。"
    echo "  本脚本已默认使用 gentoo-kernel-bin 预编译内核，安装阶段编译量较小。"
    prompt_yes_no USE_RAM_BUILD "使用内存盘编译 (tmpfs) Use RAM disk for builds?" "y"
    if [[ "$USE_RAM_BUILD" == "y" ]]; then
        prompt_default RAM_TMPFS_GB "内存盘大小 (GiB) RAM tmpfs size" "$RAM_TMPFS_GB"
        if (( RAM_TMPFS_GB > mem_gb - 2 )); then
            warn "内存盘 ${RAM_TMPFS_GB} GiB 接近或超过总内存，可能导致 OOM，建议留至少 2 GiB 给系统。"
        fi
        prompt_yes_no PERSIST_RAM_BUILD "安装后永久保留内存盘编译 (写入 fstab) Keep RAM build after install?" "y"
    fi
}

confirm_install() {
    echo
    echo "========================================"
    echo " 安装摘要 Installation summary"
    echo "========================================"
    echo " 磁盘 Disk:       $DISK  (将清空全部数据 ALL DATA WILL BE ERASED)"
    echo " 分区 Layout:"
    echo "   1  ESP   ${ESP_SIZE_MIB} MiB  FAT32   /boot/efi"
    echo "   2  swap  ${SWAP_SIZE_GIB} GiB  swap"
    if [[ "$ROOT_FS" == "btrfs" ]]; then
        if [[ "$BTRFS_COMPRESS" == "y" ]]; then
            echo "   3  root  剩余   btrfs (subvol=@, zstd)  /"
        else
            echo "   3  root  剩余   btrfs (subvol=@)  /"
        fi
    else
        echo "   3  root  剩余   ${ROOT_FS}    /"
    fi
    echo " 引导 Boot:       UEFI + GRUB + systemd stage3"
    echo " 镜像 Mirror:     ${MIRROR_NAMES[$MIRROR_KEY]}"
    echo " 主机名 Hostname: $HOSTNAME"
    echo " 时区 Timezone:   $TIMEZONE"
    echo " Locale:         $LOCALE"
    echo " MAKEOPTS:       -j${CPU_CORES}"
    case "$NETWORK_TYPE" in
        wifi)  echo " 网络 Network:    WiFi (iwd) — ${WIFI_SSID}" ;;
        wired) echo " 网络 Network:    有线 Ethernet (systemd-networkd)" ;;
        both)  echo " 网络 Network:    WiFi + 有线 — ${WIFI_SSID}" ;;
    esac
    if [[ "$USE_RAM_BUILD" == "y" ]]; then
        echo " 编译 Build:      内存盘 tmpfs ${RAM_TMPFS_GB} GiB -> /var/tmp/portage"
        [[ "$PERSIST_RAM_BUILD" == "y" ]] && echo "                  安装后保留 (fstab)"
    else
        echo " 编译 Build:      直接写入 SSD (/var/tmp/portage)"
    fi
    [[ "$CREATE_USER" == "y" ]] && echo " 用户 User:       $USERNAME"
    echo "========================================"
    echo
    warn "此操作不可逆！请确认目标磁盘正确。"
    local confirm
    read -r -p "输入磁盘名以确认 (如 nvme0n1) Type disk name to confirm: " confirm
    local disk_short="${DISK#/dev/}"
    [[ "$confirm" == "$disk_short" ]] || die "确认失败，已取消 Confirmation failed, aborted."
}

# ---------------------------------------------------------------------------
# Installation steps
# ---------------------------------------------------------------------------
partition_disk() {
    info "正在分区 Partitioning $DISK ..."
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

    ok "分区完成 Partitions: $PART_ESP, $PART_SWAP, $PART_ROOT"
}

format_partitions() {
    info "正在格式化 Formatting filesystems ..."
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
            die "未知文件系统 Unknown filesystem: $ROOT_FS"
            ;;
    esac
    ok "格式化完成 (${FS_NAMES[$ROOT_FS]})"
}

setup_btrfs_subvolume() {
    info "创建 Btrfs 子卷 @ ..."
    mkdir -p "$MNT"
    mount "$PART_ROOT" "$MNT"
    btrfs subvolume create "$MNT/@"
    umount "$MNT"
    ok "Btrfs 子卷 @ 已创建"
}

mount_root_partition() {
    mount -o "$(root_fs_mount_options)" "$PART_ROOT" "$MNT"
}

download_stage3() {
    local base="${MIRROR_BASE[$MIRROR_KEY]}"
    local latest_url="${base}/${STAGE3_LATEST}"
    info "获取 stage3 信息 Fetching stage3 metadata from $latest_url"

    local meta
    meta="$(curl -fsSL "$latest_url")" || die "无法获取 stage3 列表 Failed to fetch stage3 list."

    local tarball
    tarball="$(echo "$meta" | grep '\.tar\.xz' | grep -v 'BEGIN\|SIGNATURE' | awk '{print $1; exit}')"
    [[ -n "$tarball" ]] || die "无法解析 stage3 文件名 Failed to parse stage3 filename."

    local stage3_dir="${base}/releases/amd64/autobuilds/current-stage3-amd64-systemd"
    local stage3_url="${stage3_dir}/${tarball}"
    local hashfile="${tarball}.sha256"
    local tmp="/tmp/${tarball}"

    info "下载 stage3 Downloading: $tarball"
    info "（约 250–500 MB，请耐心等待）"

    if curl -fsSL -o "/tmp/${hashfile}" "${stage3_dir}/${hashfile}" 2>/dev/null; then
        curl -fsSL -o "$tmp" "$stage3_url"
        (cd /tmp && sha256sum -c "$hashfile") || die "stage3 校验失败 Checksum verification failed."
    else
        warn "未找到 SHA256 校验文件，跳过校验 No checksum file, skipping verification."
        curl -fSL -o "$tmp" "$stage3_url"
    fi

    info "解压 stage3 到 ${MNT} Extracting ..."
    tar xpf "$tmp" -C "$MNT" --xattrs-include='*.*' --numeric-owner
    rm -f "$tmp" "/tmp/${hashfile}"
    ok "stage3 解压完成"
}

mount_filesystems() {
    info "挂载文件系统 Mounting ..."
    mkdir -p "$MNT"

    if [[ "$ROOT_FS" == "btrfs" ]]; then
        setup_btrfs_subvolume
    fi

    mount_root_partition
    mkdir -p "$MNT/boot/efi"
    mount "$PART_ESP" "$MNT/boot/efi"
    swapon "$PART_SWAP"
    ok "挂载完成"
}

prepare_chroot() {
    info "准备 chroot 环境 Preparing chroot ..."
    cp -L /etc/resolv.conf "$MNT/etc/" 2>/dev/null || true

    mount --types proc /proc "$MNT/proc"
    mount --rbind /sys "$MNT/sys"
    mount --make-rslave "$MNT/sys"
    mount --rbind /dev "$MNT/dev"
    mount --make-rslave "$MNT/dev"
    mount --bind /run "$MNT/run"
    mount --make-slave "$MNT/run"
    ok "chroot 环境就绪"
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
info "写入 /etc/fstab"
cat > /etc/fstab <<FSTAB
UUID=\${UUID_ROOT}  /           \${ROOT_FS}  \${FSTAB_ROOT_OPTS}  0 1
UUID=\${UUID_ESP}   /boot/efi   vfat  noatime,fmask=0077,dmask=0077,codepage=437,iocharset=iso8859-1,shortname=mixed,utf8  0 2
UUID=\${UUID_SWAP}  none        swap  sw                   0 0
FSTAB

if [[ "\${ROOT_FS}" == "btrfs" ]]; then
    info "确保安装 Btrfs 工具"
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
    info "挂载内存编译目录 tmpfs \${RAM_TMPFS_GB}G -> /var/tmp/portage"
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
info "配置 /etc/portage/make.conf"
cat >> /etc/portage/make.conf <<MAKECONF

# Added by gentoo-install.sh
COMMON_FLAGS="-O2 -pipe -march=native"
MAKEOPTS="-j\${CPU_CORES}"
EMERGE_DEFAULT_OPTS="--jobs=\$(( CPU_CORES / 2 > 1 ? CPU_CORES / 2 : 1 )) --load-average=\${CPU_CORES}"
PORTAGE_TMPDIR="/var/tmp/portage"
FEATURES="compress-build-logs"
MAKECONF

# ---- portage mirror ----
info "配置 Portage 镜像"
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
info "同步 Portage 树（可能需要几分钟）"
if command -v emerge-webrsync &>/dev/null; then
    emerge-webrsync || emerge --sync
else
    emerge --sync
fi

# ---- locale & timezone ----
info "配置 locale 和时区"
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
info "安装内核、固件与 GRUB（耗时较长，请耐心等待）"
emerge --ask=n \\
    sys-kernel/gentoo-kernel-bin \\
    sys-kernel/linux-firmware \\
    sys-boot/grub \\
    sys-apps/pciutils

info "安装常用工具"
emerge --ask=n \\
    app-editors/vim \\
    net-misc/curl \\
    net-misc/wget \\
    sys-process/htop

# ---- network ----
configure_network() {
    mkdir -p /etc/systemd/network

    if [[ "\${NETWORK_TYPE}" == "wired" || "\${NETWORK_TYPE}" == "both" ]]; then
        info "配置有线网络 systemd-networkd"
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
        info "配置 WiFi (iwd + systemd-networkd)"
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
info "安装 GRUB (UEFI)"
grub-install --target=x86_64-efi --efi-directory=/boot/efi --removable
grub-mkconfig -o /boot/grub/grub.cfg

# ---- passwords & user ----
info "设置 root 密码"
echo "root:\${ROOT_PASSWORD}" | chpasswd

if [[ "\${CREATE_USER}" == "y" && -n "\${USERNAME}" ]]; then
    info "创建用户 \${USERNAME}"
    useradd -m -G users,wheel,audio,video,usb -s /bin/bash "\${USERNAME}"
    echo "\${USERNAME}:\${USER_PASSWORD}" | chpasswd
    emerge --ask=n app-eselect/eselect-vim 2>/dev/null || true
fi

info "chroot 配置完成"
CHROOT_EOF

    chmod +x /tmp/gentoo-chroot-install.sh
}

run_chroot_install() {
    info "在 chroot 中执行安装 Running installation inside chroot ..."
    info "此步骤可能需要 30 分钟到数小时，取决于网络与 CPU。"
    cp /tmp/gentoo-chroot-install.sh "$MNT/tmp/gentoo-chroot-install.sh"
    chroot "$MNT" /tmp/gentoo-chroot-install.sh
    rm -f "$MNT/tmp/gentoo-chroot-install.sh"
    ok "chroot 安装完成"
}

cleanup_and_finish() {
    info "清理挂载 Cleaning up ..."
    swapoff "$PART_SWAP" 2>/dev/null || true
    umount -l "$MNT/boot/efi" 2>/dev/null || umount "$MNT/boot/efi"
    umount -l "$MNT/dev" 2>/dev/null || true
    umount -l "$MNT/proc" 2>/dev/null || true
    umount -l "$MNT/run" 2>/dev/null || true
    umount -l "$MNT/sys" 2>/dev/null || true
    umount -l "$MNT" 2>/dev/null || umount "$MNT"

    echo
    echo "========================================"
    ok "Gentoo 安装完成！Installation complete!"
    echo "========================================"
    echo
    echo "  请移除安装介质后重启 Reboot after removing install media:"
    echo "    reboot"
    echo
    echo "  首次登录 First login: root / (你设置的密码)"
    [[ "$CREATE_USER" == "y" ]] && echo "  普通用户 User: $USERNAME"
    if [[ "$NETWORK_TYPE" == "wifi" || "$NETWORK_TYPE" == "both" ]]; then
        echo "  WiFi 已预配置 Preconfigured SSID: $WIFI_SSID"
        echo "  连接/管理 WiFi: iwctl station <设备> connect <SSID>"
        echo "  扫描附近网络:   iwctl station <设备> get-networks"
    fi
    if [[ "$ROOT_FS" == "btrfs" ]]; then
        echo "  根文件系统:    Btrfs (subvol=@)"
        echo "  Btrfs 快照:    btrfs subvolume snapshot / /snapshots/before-update-\$(date +%F)"
    fi
    echo
    echo "  安装日志 Log: $LOG_FILE"
    echo "========================================"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
    mkdir -p "$(dirname "$LOG_FILE")"
    touch "$LOG_FILE"

    echo "========================================"
    echo " Gentoo Linux 交互式安装脚本"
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
