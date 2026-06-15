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
    [tuna]="Tsinghua TUNA (China)"
    [ustc]="USTC (China)"
    [aliyun]="Aliyun (China)"
    [official]="Gentoo Official"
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
    [i3]="i3 (tiling window manager)"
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
    [kde]="Full-featured; large deps; long compile (hours)"
    [gnome]="Modern desktop; good systemd integration"
    [xfce]="Lightweight and stable for daily use"
    [cinnamon]="Windows-like layout; GNOME stack"
    [mate]="Classic GNOME 2 style desktop"
    [lxqt]="Very lightweight; Qt-based"
    [i3]="Minimal tiling WM; quick compile"
)

declare -A DM_NAMES=(
    [auto]="Auto (recommended for desktop)"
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
    [[ $EUID -eq 0 ]] || die "Please run as root."
}

require_gentoo() {
    [[ -f /etc/gentoo-release ]] || die "Gentoo system not detected (/etc/gentoo-release missing)."
    ok "Gentoo: $(cat /etc/gentoo-release)"
}

require_commands() {
    local missing=()
    for cmd in emerge eselect systemctl; do
        command -v "$cmd" &>/dev/null || missing+=("$cmd")
    done
    ((${#missing[@]} == 0)) || die "Missing required commands: ${missing[*]}"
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
    info "Mounting build tmpfs ${RAM_TMPFS_GB}G -> /var/tmp/portage"
    mkdir -p /var/tmp/portage
    if mountpoint -q /var/tmp/portage && ! mount | grep -q 'tmpfs on /var/tmp/portage'; then
        warn "/var/tmp/portage mounted non-tmpfs; skipping"
        return 0
    fi
    if mountpoint -q /var/tmp/portage; then
        umount /var/tmp/portage 2>/dev/null || true
    fi
    mount -t tmpfs -o "size=${RAM_TMPFS_GB}G,noatime,mode=1777" tmpfs /var/tmp/portage
    ok "RAM tmpfs mounted"
}

# ---------------------------------------------------------------------------
# Interactive configuration
# ---------------------------------------------------------------------------
select_mirror() {
    prompt_yes_no SYNC_PORTAGE "Sync Portage tree (emerge --sync)?" "y"
    [[ "$SYNC_PORTAGE" != "y" ]] && return 0

    echo
    info "Select Portage mirror:"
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

select_desktop() {
    echo
    info "Select desktop environment:"
    local keys=(kde gnome xfce cinnamon mate lxqt i3)
    local i=1
    for key in "${keys[@]}"; do
        echo "  ${i}) ${DE_NAMES[$key]}"
        echo "      ${DE_NOTES[$key]}"
        ((i++))
    done
    local choice
    read -r -p "Choose [3] (Xfce): " choice
    choice="${choice:-3}"
    case "$choice" in
        1) DE_KEY="kde" ;;
        2) DE_KEY="gnome" ;;
        3) DE_KEY="xfce" ;;
        4) DE_KEY="cinnamon" ;;
        5) DE_KEY="mate" ;;
        6) DE_KEY="lxqt" ;;
        7) DE_KEY="i3" ;;
        *) die "Invalid choice: $choice" ;;
    esac
    ok "Desktop: ${DE_NAMES[$DE_KEY]}"
}

select_display_manager() {
    echo
    info "Select display manager:"
    echo "  Recommended for ${DE_NAMES[$DE_KEY]}: ${DE_DEFAULT_DM[$DE_KEY]##*/}"
    echo "  1) Auto (recommended)"
    echo "  2) SDDM  (common for KDE)"
    echo "  3) GDM   (common for GNOME)"
    echo "  4) LightDM (universal)"
    local choice
    read -r -p "Choose [1]: " choice
    choice="${choice:-1}"
    case "$choice" in
        1) DM_KEY="auto" ;;
        2) DM_KEY="sddm" ;;
        3) DM_KEY="gdm" ;;
        4) DM_KEY="lightdm" ;;
        *) die "Invalid choice: $choice" ;;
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
    info "Select GPU driver:"
    echo "  1) Auto detect / generic (Mesa)"
    echo "  2) Intel"
    echo "  3) AMD (amdgpu)"
    echo "  4) NVIDIA (proprietary, slow compile)"
    local choice
    read -r -p "Choose [1]: " choice
    choice="${choice:-1}"
    case "$choice" in
        1) GPU_KEY="auto" ;;
        2) GPU_KEY="intel" ;;
        3) GPU_KEY="amd" ;;
        4) GPU_KEY="nvidia" ;;
        *) die "Invalid choice: $choice" ;;
    esac
}

select_user() {
    echo
    info "Add user to desktop groups (video, audio, ...)"
    local users=()
    while IFS= read -r u; do
        [[ "$u" -ge 1000 ]] 2>/dev/null || continue
        users+=("$u")
    done < <(awk -F: '$3 >= 1000 && $3 < 65534 { print $1 }' /etc/passwd)

    if ((${#users[@]} == 0)); then
        warn "No regular users found; skipping group setup."
        DESKTOP_USER=""
        return
    fi

    echo "  Available users: ${users[*]}"
    prompt_default DESKTOP_USER "Username" "${users[0]}"
    id "$DESKTOP_USER" &>/dev/null || die "User does not exist: $DESKTOP_USER"
}

collect_options() {
    echo
    info "Additional components"
    prompt_yes_no INSTALL_CJK "Install CJK fonts (Noto CJK)?" "y"
    prompt_yes_no INSTALL_FCITX "Install Fcitx 5 input method?" "y"
    echo "  Browser: 1=Firefox  2=Chromium  3=none"
    local browser_choice
    read -r -p "Choose [1]: " browser_choice
    browser_choice="${browser_choice:-1}"
    case "$browser_choice" in
        1) INSTALL_BROWSER="firefox" ;;
        2) INSTALL_BROWSER="chromium" ;;
        3) INSTALL_BROWSER="none" ;;
        *) die "Invalid choice" ;;
    esac

    echo
    local mem_gb
    mem_gb="$(detect_mem_gb)"
    RAM_TMPFS_GB="${RAM_TMPFS_GB:-$(suggest_ram_tmpfs_gb "$mem_gb")}"
    echo "  RAM: ${mem_gb} GiB"
    prompt_yes_no USE_RAM_BUILD "Use RAM disk (tmpfs) for builds?" "y"
    if [[ "$USE_RAM_BUILD" == "y" ]]; then
        prompt_default RAM_TMPFS_GB "RAM tmpfs size (GiB)" "$RAM_TMPFS_GB"
    fi
    prompt_default CPU_CORES "MAKEOPTS -j (parallel jobs)" "$CPU_CORES"
}

confirm_install() {
    local dm_pkg
    dm_pkg="$(resolve_display_manager_pkg)"

    echo
    echo "========================================"
    echo " Desktop install summary"
    echo "========================================"
    echo " Desktop:         ${DE_NAMES[$DE_KEY]}"
    echo " Packages:        ${DE_PACKAGES[$DE_KEY]}"
    echo " Display manager: ${dm_pkg}"
    echo " GPU:             ${GPU_KEY}"
    [[ -n "$DESKTOP_USER" ]] && echo " User:            ${DESKTOP_USER}"
    [[ "$INSTALL_CJK" == "y" ]] && echo " CJK fonts:       yes"
    [[ "$INSTALL_FCITX" == "y" ]] && echo " Input method:    Fcitx 5"
    [[ "$INSTALL_BROWSER" != "none" ]] && echo " Browser:         ${INSTALL_BROWSER}"
    [[ "$USE_RAM_BUILD" == "y" ]] && echo " RAM build:       ${RAM_TMPFS_GB} GiB tmpfs"
    echo " MAKEOPTS:        -j${CPU_CORES}"
    echo "========================================"
    echo
    warn "Desktop compile may take hours; ensure stable network and power."
    prompt_yes_no CONFIRM "Confirm install?" "n"
    [[ "$CONFIRM" == "y" ]] || die "Aborted."
}

# ---------------------------------------------------------------------------
# System configuration
# ---------------------------------------------------------------------------
configure_portage_mirror() {
    [[ "$SYNC_PORTAGE" != "y" ]] && return 0

    info "Configuring Portage mirror"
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

    info "Syncing Portage tree..."
    emerge --sync
    ok "Portage sync complete"
}

configure_makeconf() {
    info "Configuring make.conf build options"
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
            warn "VIDEO_CARDS already set in make.conf; verify drivers manually."
        else
            echo "VIDEO_CARDS=\"${video_cards}\"" >> /etc/portage/make.conf
        fi
    fi

    if ((${#extra_packages[@]} > 0)); then
        info "Installing NVIDIA drivers..."
        emerge --ask=n "${extra_packages[@]}"
    fi
}

configure_desktop_use_flags() {
    info "Writing desktop USE flags"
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
# gnome-base/gnome: no extra USE needed on systemd profile
EOF
            ;;
    esac
}

add_user_to_groups() {
    [[ -z "$DESKTOP_USER" ]] && return 0
    info "Adding ${DESKTOP_USER} to desktop groups"
    local groups=(video audio usb input plugdev)
    [[ "$DE_KEY" == "i3" ]] && groups+=(wheel)
    for g in "${groups[@]}"; do
        getent group "$g" &>/dev/null && usermod -aG "$g" "$DESKTOP_USER" || true
    done
    ok "User groups configured"
}

# ---------------------------------------------------------------------------
# Installation
# ---------------------------------------------------------------------------
install_base_stack() {
    info "Installing base graphics stack (Xorg, Mesa, PipeWire)..."
    emerge --ask=n \
        x11-base/xorg-server \
        x11-base/xorg-xinit \
        media-libs/mesa \
        x11-apps/xauth \
        x11-apps/xinit

    info "Installing PipeWire audio..."
    emerge --ask=n media-video/pipewire media-video/wireplumber
    systemctl enable pipewire.service wireplumber.service 2>/dev/null || true
}

install_desktop() {
    local dm_pkg
    dm_pkg="$(resolve_display_manager_pkg)"

    info "Installing desktop: ${DE_NAMES[$DE_KEY]} (may take a while)..."
    # shellcheck disable=SC2086
    emerge --ask=n ${DE_PACKAGES[$DE_KEY]}

    info "Installing display manager: ${dm_pkg##*/}..."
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
        info "Installing additional packages..."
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
    ok "Desktop installation complete!"
    echo "========================================"
    echo
    echo "  Desktop:       ${DE_NAMES[$DE_KEY]}"
    echo "  Display mgr:   ${dm_pkg##*/}"
    echo
    echo "  Reboot into desktop:"
    echo "    reboot"
    echo
    if [[ "$INSTALL_FCITX" == "y" ]]; then
        echo "  Input method: fcitx5 should autostart; if not, re-login and add to ~/.profile:"
        echo "    export GTK_IM_MODULE=fcitx"
        echo "    export QT_IM_MODULE=fcitx"
        echo "    export XMODIFIERS=@im=fcitx"
        echo
    fi
    if [[ "$DE_KEY" == "i3" ]]; then
        echo "  i3: create ~/.config/i3/config on first login"
        echo "      run: i3-config-wizard  or  cp /etc/i3/config ~/.config/i3/"
        echo
    fi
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
