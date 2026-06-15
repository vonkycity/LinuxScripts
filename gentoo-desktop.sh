#!/usr/bin/env bash
#
# gentoo-desktop.sh — Interactive Gentoo desktop environment installer
#
# Requirements:
#   - Already installed Gentoo system (systemd profile recommended)
#   - Run as root
#   - Network connectivity for emerge
#
set -euo pipefail

readonly SCRIPT_NAME="$(basename "$0")"
readonly LOG_FILE="/var/log/gentoo-desktop.log"

# ---------------------------------------------------------------------------
# Mirrors (China-first defaults)
# ---------------------------------------------------------------------------
declare -A MIRROR_NAMES=(
    [tuna]="清华大学 TUNA"
    [ustc]="中国科学技术大学 USTC"
    [aliyun]="阿里云 Aliyun"
    [official]="Gentoo 官方 Official"
)
declare -A MIRROR_RSYNC=(
    [tuna]="rsync://mirrors.tuna.tsinghua.edu.cn/gentoo-portage"
    [ustc]="rsync://rsync.mirrors.ustc.edu.cn/gentoo-portage"
    [aliyun]="rsync://rsync.mirrors.aliyun.com/gentoo-portage"
    [official]="rsync://rsync.gentoo.org/gentoo-portage"
)

# Desktop environment definitions
declare -A DE_NAMES=(
    [kde]="KDE Plasma"
    [gnome]="GNOME"
    [xfce]="Xfce"
    [cinnamon]="Cinnamon"
    [mate]="MATE"
    [lxqt]="LXQt"
    [i3]="i3 (平铺窗口管理器)"
)
declare -A DE_PACKAGES=(
    [kde]="kde-plasma/plasma-meta"
    [gnome]="gnome-base/gnome"
    [xfce]="xfce-base/xfce4-meta"
    [cinnamon]="gnome-base/cinnamon"
    [mate]="mate-base/mate"
    [lxqt]="lxqt-base/lxqt-meta"
    [i3]="x11-wm/i3 x11-misc/i3status x11-misc/i3lock x11-misc/dmenu x11-misc/picom x11-terms/xterm"
)
declare -A DE_DEFAULT_DM=(
    [kde]="x11-misc/sddm"
    [gnome]="gnome-base/gdm"
    [xfce]="x11-misc/lightdm"
    [cinnamon]="x11-misc/lightdm"
    [mate]="x11-misc/lightdm"
    [lxqt]="x11-misc/lightdm"
    [i3]="x11-misc/lightdm"
)
declare -A DE_NOTES=(
    [kde]="功能全面，依赖较多，编译时间长（数小时）"
    [gnome]="现代桌面，与 systemd 集成好，编译时间较长"
    [xfce]="轻量稳定，资源占用低，适合日常使用"
    [cinnamon]="类 Windows 布局，基于 GNOME 技术栈"
    [mate]="GNOME 2 风格，经典传统桌面"
    [lxqt]="非常轻量，基于 Qt"
    [i3]="极简平铺 WM，需一定学习成本，编译快"
)

declare -A DM_NAMES=(
    [auto]="自动（按桌面环境推荐）"
    [sddm]="SDDM"
    [gdm]="GDM"
    [lightdm]="LightDM"
)

# Runtime configuration
MIRROR_KEY="tuna"
DE_KEY=""
DM_KEY="auto"
GPU_KEY="auto"
DESKTOP_USER=""
INSTALL_CJK="y"
INSTALL_FCITX="y"
INSTALL_BROWSER="firefox"
USE_RAM_BUILD="y"
RAM_TMPFS_GB=""
SYNC_PORTAGE="y"
CPU_CORES="$(nproc 2>/dev/null || echo 4)"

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

# ---------------------------------------------------------------------------
# Pre-flight
# ---------------------------------------------------------------------------
require_root() {
    [[ $EUID -eq 0 ]] || die "请使用 root 权限运行 Please run as root."
}

require_gentoo() {
    [[ -f /etc/gentoo-release ]] || die "未检测到 Gentoo 系统 (/etc/gentoo-release 不存在)。"
    ok "Gentoo 系统: $(cat /etc/gentoo-release)"
}

require_commands() {
    local missing=()
    for cmd in emerge eselect systemctl; do
        command -v "$cmd" &>/dev/null || missing+=("$cmd")
    done
    ((${#missing[@]} == 0)) || die "缺少必要命令 Missing: ${missing[*]}"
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

setup_ram_build() {
    if [[ "$USE_RAM_BUILD" != "y" ]]; then
        return 0
    fi
    info "挂载内存编译目录 tmpfs ${RAM_TMPFS_GB}G -> /var/tmp/portage"
    mkdir -p /var/tmp/portage
    if mountpoint -q /var/tmp/portage && ! mount | grep -q 'tmpfs on /var/tmp/portage'; then
        warn "/var/tmp/portage 已挂载为非 tmpfs，跳过"
        return 0
    fi
    if mountpoint -q /var/tmp/portage; then
        umount /var/tmp/portage 2>/dev/null || true
    fi
    mount -t tmpfs -o "size=${RAM_TMPFS_GB}G,noatime,mode=1777" tmpfs /var/tmp/portage
    ok "内存盘已挂载"
}

# ---------------------------------------------------------------------------
# Interactive configuration
# ---------------------------------------------------------------------------
select_mirror() {
    prompt_yes_no SYNC_PORTAGE "同步 Portage 树 (emerge --sync) Sync portage tree?" "y"
    [[ "$SYNC_PORTAGE" != "y" ]] && return 0

    echo
    info "选择 Portage 镜像 Select mirror:"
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
    ok "镜像: ${MIRROR_NAMES[$MIRROR_KEY]}"
}

select_desktop() {
    echo
    info "选择桌面环境 Select desktop environment:"
    local keys=(kde gnome xfce cinnamon mate lxqt i3)
    local i=1
    for key in "${keys[@]}"; do
        echo "  ${i}) ${DE_NAMES[$key]}"
        echo "      ${DE_NOTES[$key]}"
        ((i++))
    done
    local choice
    read -r -p "请选择 [3] (Xfce): " choice
    choice="${choice:-3}"
    case "$choice" in
        1) DE_KEY="kde" ;;
        2) DE_KEY="gnome" ;;
        3) DE_KEY="xfce" ;;
        4) DE_KEY="cinnamon" ;;
        5) DE_KEY="mate" ;;
        6) DE_KEY="lxqt" ;;
        7) DE_KEY="i3" ;;
        *) die "无效选择 Invalid choice: $choice" ;;
    esac
    ok "桌面环境: ${DE_NAMES[$DE_KEY]}"
}

select_display_manager() {
    echo
    info "选择显示管理器 (登录界面) Select display manager:"
    echo "  推荐 for ${DE_NAMES[$DE_KEY]}: ${DE_DEFAULT_DM[$DE_KEY]##*/}"
    echo "  1) 自动 (推荐) Auto"
    echo "  2) SDDM  (KDE 常用)"
    echo "  3) GDM   (GNOME 常用)"
    echo "  4) LightDM (通用)"
    local choice
    read -r -p "请选择 [1]: " choice
    choice="${choice:-1}"
    case "$choice" in
        1) DM_KEY="auto" ;;
        2) DM_KEY="sddm" ;;
        3) DM_KEY="gdm" ;;
        4) DM_KEY="lightdm" ;;
        *) die "无效选择 Invalid choice: $choice" ;;
    esac
}

resolve_display_manager_pkg() {
    if [[ "$DM_KEY" == "auto" ]]; then
        echo "${DE_DEFAULT_DM[$DE_KEY]}"
        return
    fi
    case "$DM_KEY" in
        sddm)    echo "x11-misc/sddm" ;;
        gdm)     echo "gnome-base/gdm" ;;
        lightdm) echo "x11-misc/lightdm" ;;
    esac
}

select_gpu() {
    echo
    info "选择显卡驱动 Select GPU driver:"
    echo "  1) 自动检测 / 通用 (mesa) Auto"
    echo "  2) Intel"
    echo "  3) AMD (amdgpu)"
    echo "  4) NVIDIA (闭源驱动，编译慢)"
    local choice
    read -r -p "请选择 [1]: " choice
    choice="${choice:-1}"
    case "$choice" in
        1) GPU_KEY="auto" ;;
        2) GPU_KEY="intel" ;;
        3) GPU_KEY="amd" ;;
        4) GPU_KEY="nvidia" ;;
        *) die "无效选择 Invalid choice: $choice" ;;
    esac
}

select_user() {
    echo
    info "将用户加入 desktop 组 (video, audio, ...) Add user to desktop groups"
    local users=()
    while IFS= read -r u; do
        [[ "$u" -ge 1000 ]] 2>/dev/null || continue
        users+=("$u")
    done < <(awk -F: '$3 >= 1000 && $3 < 65534 { print $1 }' /etc/passwd)

    if ((${#users[@]} == 0)); then
        warn "未找到普通用户，跳过加组。"
        DESKTOP_USER=""
        return
    fi

    echo "  可用用户: ${users[*]}"
    prompt_default DESKTOP_USER "输入用户名 Username" "${users[0]}"
    id "$DESKTOP_USER" &>/dev/null || die "用户不存在: $DESKTOP_USER"
}

collect_options() {
    echo
    info "附加组件 Additional components"
    prompt_yes_no INSTALL_CJK "安装中文字体 (Noto CJK) Install CJK fonts?" "y"
    prompt_yes_no INSTALL_FCITX "安装中文输入法 (Fcitx 5) Install Fcitx 5?" "y"
    echo "  浏览器: 1=Firefox  2=Chromium  3=不安装"
    local browser_choice
    read -r -p "请选择 [1]: " browser_choice
    browser_choice="${browser_choice:-1}"
    case "$browser_choice" in
        1) INSTALL_BROWSER="firefox" ;;
        2) INSTALL_BROWSER="chromium" ;;
        3) INSTALL_BROWSER="none" ;;
        *) die "无效选择" ;;
    esac

    echo
    local mem_gb
    mem_gb="$(detect_mem_gb)"
    RAM_TMPFS_GB="${RAM_TMPFS_GB:-$(suggest_ram_tmpfs_gb "$mem_gb")}"
    echo "  内存 RAM: ${mem_gb} GiB"
    prompt_yes_no USE_RAM_BUILD "使用内存盘编译 (tmpfs) Use RAM disk for builds?" "y"
    if [[ "$USE_RAM_BUILD" == "y" ]]; then
        prompt_default RAM_TMPFS_GB "内存盘大小 (GiB)" "$RAM_TMPFS_GB"
    fi
    prompt_default CPU_CORES "并行编译线程 MAKEOPTS -j" "$CPU_CORES"
}

confirm_install() {
    local dm_pkg
    dm_pkg="$(resolve_display_manager_pkg)"

    echo
    echo "========================================"
    echo " 桌面安装摘要 Desktop install summary"
    echo "========================================"
    echo " 桌面 DE:         ${DE_NAMES[$DE_KEY]}"
    echo " 软件包:          ${DE_PACKAGES[$DE_KEY]}"
    echo " 显示管理器 DM:   ${dm_pkg}"
    echo " 显卡 GPU:        ${GPU_KEY}"
    [[ -n "$DESKTOP_USER" ]] && echo " 用户 User:       ${DESKTOP_USER}"
    [[ "$INSTALL_CJK" == "y" ]] && echo " 中文字体:        是"
    [[ "$INSTALL_FCITX" == "y" ]] && echo " 中文输入法:      Fcitx 5"
    [[ "$INSTALL_BROWSER" != "none" ]] && echo " 浏览器:          ${INSTALL_BROWSER}"
    [[ "$USE_RAM_BUILD" == "y" ]] && echo " 内存盘编译:      ${RAM_TMPFS_GB} GiB"
    echo " MAKEOPTS:        -j${CPU_CORES}"
    echo "========================================"
    echo
    warn "桌面环境编译可能耗时数小时，请确保网络稳定、电源充足。"
    prompt_yes_no CONFIRM "确认开始安装 Confirm install?" "n"
    [[ "$CONFIRM" == "y" ]] || die "已取消 Aborted."
}

# ---------------------------------------------------------------------------
# System configuration
# ---------------------------------------------------------------------------
configure_portage_mirror() {
    [[ "$SYNC_PORTAGE" != "y" ]] && return 0

    info "配置 Portage 镜像"
    mkdir -p /etc/portage/repos.conf
    if [[ -f /etc/portage/repos.conf/gentoo.conf ]]; then
        if grep -q '^sync-uri' /etc/portage/repos.conf/gentoo.conf; then
            sed -i "s|^sync-uri.*|sync-uri = ${MIRROR_RSYNC[$MIRROR_KEY]}|" \
                /etc/portage/repos.conf/gentoo.conf
        else
            echo "sync-uri = ${MIRROR_RSYNC[$MIRROR_KEY]}" >> /etc/portage/repos.conf/gentoo.conf
        fi
    else
        cat > /etc/portage/repos.conf/gentoo.conf <<EOF
[DEFAULT]
main-repo = gentoo

[gentoo]
location = /var/db/repos/gentoo
sync-type = rsync
sync-uri = ${MIRROR_RSYNC[$MIRROR_KEY]}
auto-sync = yes
EOF
    fi

    info "同步 Portage 树..."
    emerge --sync
    ok "Portage 同步完成"
}

configure_makeconf() {
    info "配置 make.conf 编译选项"
    if ! grep -q '^MAKEOPTS=' /etc/portage/make.conf 2>/dev/null; then
        echo "MAKEOPTS=\"-j${CPU_CORES}\"" >> /etc/portage/make.conf
    fi
    if ! grep -q '^PORTAGE_TMPDIR=' /etc/portage/make.conf 2>/dev/null; then
        echo 'PORTAGE_TMPDIR="/var/tmp/portage"' >> /etc/portage/make.conf
    fi
    grep -q '^FEATURES=.*compress-build-logs' /etc/portage/make.conf 2>/dev/null || \
        echo 'FEATURES="compress-build-logs ${FEATURES}"' >> /etc/portage/make.conf
}

configure_gpu() {
    local video_cards=""
    local extra_packages=()

    case "$GPU_KEY" in
        intel)
            video_cards="intel i965 iris"
            ;;
        amd)
            video_cards="amdgpu radeonsi"
            ;;
        nvidia)
            video_cards="nvidia"
            extra_packages+=(x11-drivers/nvidia-drivers)
            mkdir -p /etc/portage/package.accept_keywords
            echo "x11-drivers/nvidia-drivers ~amd64" >> /etc/portage/package.accept_keywords/nvidia
            ;;
        auto)
            video_cards="amdgpu radeonsi intel i965 iris"
            ;;
    esac

    if [[ -n "$video_cards" ]]; then
        if grep -q '^VIDEO_CARDS=' /etc/portage/make.conf 2>/dev/null; then
            warn "make.conf 已有 VIDEO_CARDS，请手动确认是否包含所需驱动。"
        else
            echo "VIDEO_CARDS=\"${video_cards}\"" >> /etc/portage/make.conf
        fi
    fi

    if ((${#extra_packages[@]} > 0)); then
        info "安装 NVIDIA 驱动..."
        emerge --ask=n "${extra_packages[@]}"
    fi
}

configure_desktop_use_flags() {
    info "写入桌面相关 USE 配置"
    mkdir -p /etc/portage/package.use
    local use_file="/etc/portage/package.use/gentoo-desktop"

    cat > "$use_file" <<'EOF'
# Added by gentoo-desktop.sh
media-libs/mesa wayland
dev-libs/libinput -static-libs
EOF

    case "$DE_KEY" in
        kde)
            cat >> "$use_file" <<'EOF'
kde-plasma/plasma-meta -minimal
EOF
            ;;
        gnome)
            cat >> "$use_file" <<'EOF'
# gnome-base/gnome 在 systemd profile 下通常无需额外 USE
EOF
            ;;
    esac
}

add_user_to_groups() {
    [[ -z "$DESKTOP_USER" ]] && return 0
    info "将 ${DESKTOP_USER} 加入 desktop 相关组"
    local groups=(video audio usb input plugdev)
    [[ "$DE_KEY" == "i3" ]] && groups+=(wheel)
    for g in "${groups[@]}"; do
        getent group "$g" &>/dev/null && usermod -aG "$g" "$DESKTOP_USER" || true
    done
    ok "用户组配置完成"
}

# ---------------------------------------------------------------------------
# Installation
# ---------------------------------------------------------------------------
install_base_stack() {
    info "安装基础图形栈 (Xorg, Mesa, PipeWire)..."
    emerge --ask=n \
        x11-base/xorg-server \
        x11-base/xorg-xinit \
        media-libs/mesa \
        x11-apps/xauth \
        x11-apps/xinit

    info "安装 PipeWire 音频..."
    emerge --ask=n media-video/pipewire media-video/wireplumber
    systemctl enable pipewire.service wireplumber.service 2>/dev/null || true
}

install_desktop() {
    local dm_pkg
    dm_pkg="$(resolve_display_manager_pkg)"

    info "安装桌面环境: ${DE_NAMES[$DE_KEY]} (耗时较长)..."
    # shellcheck disable=SC2086
    emerge --ask=n ${DE_PACKAGES[$DE_KEY]}

    info "安装显示管理器: ${dm_pkg##*/}..."
    emerge --ask=n "$dm_pkg"

    case "$dm_pkg" in
        *sddm*) systemctl enable sddm.service ;;
        *gdm*)  systemctl enable gdm.service ;;
        *lightdm*) systemctl enable lightdm.service ;;
    esac
}

install_extras() {
    local packages=()

    if [[ "$INSTALL_CJK" == "y" ]]; then
        packages+=(media-fonts/noto-cjk)
    fi

    if [[ "$INSTALL_FCITX" == "y" ]]; then
        packages+=(
            app-i18n/fcitx
            app-i18n/fcitx-configtool
            app-i18n/fcitx-gtk
            app-i18n/fcitx-qt
            app-i18n/fcitx-chinese-addons
        )
    fi

    case "$INSTALL_BROWSER" in
        firefox)  packages+=(www-client/firefox) ;;
        chromium) packages+=(www-client/chromium) ;;
    esac

    packages+=(
        app-misc/mc
        app-misc/neofetch
        x11-misc/xdg-utils
    )

    if ((${#packages[@]} > 0)); then
        info "安装附加组件..."
        emerge --ask=n "${packages[@]}"
    fi

    if [[ "$INSTALL_FCITX" == "y" && -n "$DESKTOP_USER" ]]; then
        local user_home
        user_home="$(getent passwd "$DESKTOP_USER" | cut -d: -f6)"
        mkdir -p "${user_home}/.config/environment.d"
        cat > "${user_home}/.config/environment.d/99-fcitx.conf" <<EOF
GTK_IM_MODULE=fcitx
QT_IM_MODULE=fcitx
XMODIFIERS=@im=fcitx
EOF
        chown -R "${DESKTOP_USER}:${DESKTOP_USER}" "${user_home}/.config"
    fi
}

print_finish() {
    local dm_pkg
    dm_pkg="$(resolve_display_manager_pkg)"

    echo
    echo "========================================"
    ok "桌面环境安装完成！Desktop installation complete!"
    echo "========================================"
    echo
    echo "  桌面 DE:       ${DE_NAMES[$DE_KEY]}"
    echo "  显示管理器:    ${dm_pkg##*/}"
    echo
    echo "  重启进入图形界面 Reboot into desktop:"
    echo "    reboot"
    echo
    if [[ "$INSTALL_FCITX" == "y" ]]; then
        echo "  输入法: 登录后运行 fcitx5 或使用自动配置"
        echo "          若未生效，请重新登录并在 ~/.profile 加入:"
        echo "          export GTK_IM_MODULE=fcitx"
        echo "          export QT_IM_MODULE=fcitx"
        echo "          export XMODIFIERS=@im=fcitx"
        echo
    fi
    if [[ "$DE_KEY" == "i3" ]]; then
        echo "  i3: 首次登录后需创建 ~/.config/i3/config"
        echo "      可运行: i3-config-wizard  或  cp /etc/i3/config ~/.config/i3/"
        echo
    fi
    echo "  日志 Log: $LOG_FILE"
    echo "========================================"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
    mkdir -p "$(dirname "$LOG_FILE")"
    touch "$LOG_FILE"

    echo "========================================"
    echo " Gentoo 桌面环境交互式安装脚本"
    echo " Interactive Gentoo Desktop Installer"
    echo "========================================"
    echo

    require_root
    require_gentoo
    require_commands

    select_mirror
    select_desktop
    select_display_manager
    select_gpu
    select_user
    collect_options
    confirm_install

    setup_ram_build
    configure_makeconf
    configure_portage_mirror
    configure_gpu
    configure_desktop_use_flags
    install_base_stack
    install_desktop
    install_extras
    add_user_to_groups
    print_finish
}

main "$@"
