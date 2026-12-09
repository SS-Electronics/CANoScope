#!/usr/bin/env bash
# Install CANoScope, or add hardware support independently of the application.
set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
MODE=install
PREFIX=/usr/local
JOBS=$(getconf _NPROCESSORS_ONLN 2>/dev/null || printf '1')
ASSUME_YES=0
INSTALL_PACKAGES=1
SETUP_VCAN=1
WITH_PCAN_DRIVER=0
DRIVER_MODE=netdev
USE_DKMS=0
PERSIST_MODULES=1
PEAK_OPTIONS=0
PREFIX_SET=0
VCAN_SET=0
STAGE=preflight
WORK_DIR=
BUILD_USER=
PKG_MGR=
PACKAGES=()

info() { printf '[INFO] %s\n' "$*"; }
warn() { printf '[WARN] %s\n' "$*" >&2; }
error() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
require_cmd() { command -v "$1" >/dev/null 2>&1 || error "Required command not found: $1"; }
cleanup() { if [[ -n $WORK_DIR ]]; then rm -rf -- "$WORK_DIR"; fi; }
on_error()
{
    local code=$1 line=$2
    printf '[ERROR] %s failed (line %s, exit %s).\n' "$STAGE" "$line" "$code" >&2
    exit "$code"
}
trap cleanup EXIT
trap 'on_error "$?" "$LINENO"' ERR

usage()
{
    cat <<'EOF'
Usage: ./install.sh [OPTIONS]
       ./install.sh --driver peak [OPTIONS]

Default: install dependencies, build a release version, install CANoScope and
its desktop launcher, then create vcan0 for this boot. Shows a summary before
confirmation. Run as your regular user; sudo is used for system changes.
Supports Debian/Ubuntu (apt), Fedora (dnf), and Arch (pacman).

General options:
  -y, --yes               Accept the summary without prompting (sudo may prompt).
  --prefix PATH           Absolute install prefix (default: /usr/local).
  -j, --jobs N            Parallel build jobs (default: online CPU count).
  --skip-deps             Skip package installation; dependencies must exist.
  --no-vcan               Skip virtual CAN setup.
  --deps-only             Install application dependencies only.
  -h, --help              Show this help without changing anything.

Optional PEAK support (driver-only; never builds/installs CANoScope):
  --driver peak          Prepare the kernel's PEAK SocketCAN drivers.
  --with-pcan-driver     Download/build/install PEAK's vendor driver instead.
                         Default vendor mode: netdev (SocketCAN).
  --dkms                 Register the vendor driver for kernel-update rebuilds.
                         Requires --with-pcan-driver.
  --no-persist           Skip the PEAK modules-load configuration file.
  --driver-mode MODE     Vendor mode: netdev or chardev. chardev is for other
                         applications using PCAN-Basic, not CANoScope.

Legacy PEAK aliases: --no-package-install, --netdev, --chardev.
Vendor environment: PCAN_DRIVER_URL (HTTPS download override),
  PCAN_DRIVER_SHA256 (optional expected SHA-256), PEAK_SRC_PARENT
  (source archive destination; default: /usr/local/src).

Examples:
  ./install.sh
  ./install.sh --yes --prefix /opt/canoscope
  ./install.sh --driver peak
  ./install.sh --driver peak --with-pcan-driver --dkms
  sudo make uninstall PREFIX=/usr/local
EOF
}

select_mode()
{
    [[ $MODE == install ]] || error "Choose only one of --deps-only and --driver."
    MODE=$1
}

while (( $# )); do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        -y|--yes) ASSUME_YES=1 ;;
        --prefix)
            (( $# >= 2 )) || error '--prefix requires a path'
            PREFIX=$2; PREFIX_SET=1; shift ;;
        -j|--jobs)
            (( $# >= 2 )) || error '--jobs requires a positive integer'
            JOBS=$2; shift ;;
        --skip-deps|--no-package-install) INSTALL_PACKAGES=0 ;;
        --no-vcan) SETUP_VCAN=0; VCAN_SET=1 ;;
        --deps-only) select_mode deps ;;
        --driver)
            (( $# >= 2 )) || error '--driver requires a driver name'
            [[ $2 == peak ]] || error "Unknown driver: $2 (supported: peak)"
            select_mode driver; shift ;;
        --with-pcan-driver) WITH_PCAN_DRIVER=1; PEAK_OPTIONS=1 ;;
        --dkms) USE_DKMS=1; PEAK_OPTIONS=1 ;;
        --no-persist) PERSIST_MODULES=0; PEAK_OPTIONS=1 ;;
        --driver-mode)
            (( $# >= 2 )) || error '--driver-mode requires netdev or chardev'
            DRIVER_MODE=$2; PEAK_OPTIONS=1; shift ;;
        --netdev) DRIVER_MODE=netdev; PEAK_OPTIONS=1 ;;
        --chardev) DRIVER_MODE=chardev; PEAK_OPTIONS=1 ;;
        *) error "Unknown option: $1 (see --help)" ;;
    esac
    shift
done

[[ $(uname -s) == Linux ]] || error 'This installer requires Linux.'
[[ $JOBS =~ ^[1-9][0-9]*$ ]] || error '--jobs must be a positive integer'
[[ $DRIVER_MODE == netdev || $DRIVER_MODE == chardev ]] || error 'Invalid --driver-mode'
(( ! PEAK_OPTIONS )) || [[ $MODE == driver ]] || error 'PEAK options require --driver peak'
(( ! USE_DKMS || WITH_PCAN_DRIVER )) || error '--dkms requires --with-pcan-driver'
[[ $DRIVER_MODE != chardev ]] || (( WITH_PCAN_DRIVER )) || error '--chardev requires --with-pcan-driver'
[[ $MODE == install ]] || (( ! PREFIX_SET && ! VCAN_SET )) || error '--prefix and --no-vcan apply only to application installation'
[[ $MODE != deps ]] || (( INSTALL_PACKAGES )) || error '--deps-only cannot be combined with --skip-deps'
# Prefixes become Make variables and desktop-entry paths. Reject metacharacters
# that would be interpreted by Make, the shell, or the desktop Exec field.
[[ $PREFIX =~ ^/[a-zA-Z0-9_./+\ -]*$ ]] || error '--prefix must be absolute and contain only letters, numbers, spaces, /, ., _, +, or -'
PREFIX=$(realpath -m -- "$PREFIX")
[[ $PREFIX != / ]] || error 'Use a dedicated prefix such as /usr/local or /opt/canoscope.'

as_root()
{
    if (( EUID == 0 )); then "$@"; else sudo -- "$@"; fi
}

as_user()
{
    if [[ -n $BUILD_USER ]]; then runuser -u "$BUILD_USER" -- "$@"; else "$@"; fi
}

detect_packages()
{
    local ID='' ID_LIKE='' family
    [[ -r /etc/os-release ]] || error 'Cannot identify Linux distribution: /etc/os-release is missing.'
    # shellcheck source=/dev/null
    . /etc/os-release
    for family in "$ID" ${ID_LIKE:-}; do
        case "$family" in
            debian|ubuntu) PKG_MGR=apt-get; break ;;
            fedora) PKG_MGR=dnf; break ;;
            arch) PKG_MGR=pacman; break ;;
        esac
    done
    [[ -n $PKG_MGR ]] || error "Unsupported distribution: $ID. Install dependencies manually and use --skip-deps."
    require_cmd "$PKG_MGR"
    if [[ $MODE != driver ]]; then
        case $PKG_MGR in
            apt-get) PACKAGES=(build-essential pkg-config libgtk-3-dev libglib2.0-dev can-utils iproute2 kmod pkexec desktop-file-utils) ;;
            dnf) PACKAGES=(gcc make pkgconf-pkg-config gtk3-devel glib2-devel can-utils iproute kmod polkit desktop-file-utils) ;;
            pacman) PACKAGES=(base-devel gtk3 glib2 can-utils iproute2 kmod polkit desktop-file-utils) ;;
        esac
    else
        peak_packages
    fi
}

install_packages()
{
    (( INSTALL_PACKAGES )) || return 0
    STAGE='Dependency installation'
    case $PKG_MGR in
        apt-get)
            as_root apt-get update
            as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y -- "${PACKAGES[@]}" ;;
        dnf) as_root dnf install -y -- "${PACKAGES[@]}" ;;
        # A synchronized full upgrade avoids an unsupported Arch partial upgrade.
        pacman) as_root pacman -Syu --needed --noconfirm -- "${PACKAGES[@]}" ;;
    esac
}

setup_vcan()
{
    STAGE='Virtual CAN setup'
    require_cmd ip
    require_cmd modprobe
    as_root modprobe can
    as_root modprobe can_raw
    as_root modprobe vcan
    if ip link show dev vcan0 >/dev/null 2>&1; then
        # Never reconfigure an unrelated interface merely because its name matches.
        ip -details link show dev vcan0 | grep -Eq '(^|[[:space:]])vcan([[:space:]]|$)' || error 'vcan0 exists but is not a virtual CAN interface.'
    else
        as_root ip link add dev vcan0 type vcan
    fi
    as_root ip link set dev vcan0 up
    info 'vcan0 is ready for this boot. No boot-time configuration was added.'
}

install_application()
{
    STAGE='Application build'
    require_cmd make
    require_cmd pkg-config
    pkg-config --exists gtk+-3.0 glib-2.0 || error 'GTK 3 / GLib development files are missing. Run without --skip-deps.'
    # A clean release build also replaces objects left by an earlier DEBUG=1 run.
    as_user make -C "$SCRIPT_DIR" clean
    as_user make -C "$SCRIPT_DIR" -j "$JOBS" DEBUG=0 all
    as_user "$SCRIPT_DIR/build/canoscope" --version
    STAGE='Application file installation'
    # install-files also serves Debian packaging; it never installs OS packages.
    as_root make -C "$SCRIPT_DIR" --question DEBUG=0 build/canoscope || error 'Build is not up to date; rerun the installer.'
    as_root make -C "$SCRIPT_DIR" -o build/canoscope DEBUG=0 "PREFIX=$PREFIX" DESTDIR= install-files
    "$PREFIX/bin/canoscope" --version
    if command -v update-desktop-database >/dev/null 2>&1; then
        as_root update-desktop-database "$PREFIX/share/applications" || warn 'Desktop cache refresh failed.'
    fi
    if command -v gtk-update-icon-cache >/dev/null 2>&1; then
        as_root gtk-update-icon-cache -q -f -t "$PREFIX/share/icons/hicolor" || warn 'Icon cache refresh failed.'
    fi
    info "Application files installed in $PREFIX."
    if (( SETUP_VCAN )); then setup_vcan; fi
    info 'CANoScope installation finished.'
    info "Launch: $PREFIX/bin/canoscope"
    info "Add PEAK support later: $SCRIPT_DIR/install.sh --driver peak"
    if [[ $PREFIX != /usr && $PREFIX != /usr/local ]]; then
        info "For application-menu discovery, add $PREFIX/share to XDG_DATA_DIRS; add $PREFIX/bin to PATH for the canoscope command."
    fi
}

if [[ $MODE == driver ]]; then
    # shellcheck source=scripts/install_peak_deps.sh
    . "$SCRIPT_DIR/scripts/install_peak_deps.sh"
    peak_validate
else
    [[ -f $SCRIPT_DIR/Makefile && -f $SCRIPT_DIR/main.c ]] || error 'Run this script from a complete CANoScope source checkout.'
fi

# Do not inherit make -j / command-line overrides into an installer launched by
# make install-deps. Package installation, build and file copying must be ordered.
unset MAKEFLAGS MFLAGS MAKEOVERRIDES
if (( INSTALL_PACKAGES )); then detect_packages; fi
if (( EUID == 0 )) && [[ -n ${SUDO_USER:-} && ${SUDO_USER} != root ]]; then
    require_cmd runuser
    id "$SUDO_USER" >/dev/null || error 'Cannot identify the invoking sudo user.'
    BUILD_USER=$SUDO_USER
fi

info "Action: $MODE"
if (( INSTALL_PACKAGES )); then
    info "Package manager: $PKG_MGR"
    info "Packages: ${PACKAGES[*]}"
    [[ $PKG_MGR != pacman ]] || info 'Arch: pacman -Syu will also upgrade installed system packages.'
else
    info 'OS package installation: skipped'
fi
case $MODE in
    install)
        info "Release build: $JOBS jobs; install prefix: $PREFIX"
        info "Create/bring up vcan0 for this boot: $SETUP_VCAN"
        info 'Existing application files will be replaced; user settings are preserved.' ;;
    driver) peak_summary ;;
esac
if (( ! ASSUME_YES )); then
    [[ -t 0 ]] || error 'Confirmation requires a terminal; use --yes for an unattended run.'
    read -r -p 'Continue? [y/N] ' answer || error 'No confirmation received.'
    case $answer in
        y|Y|yes|YES) ;;
        *) info 'Cancelled. No changes made.'; exit 0 ;;
    esac
fi
if (( EUID != 0 )); then require_cmd sudo; sudo -v; fi
install_packages
case $MODE in
    install) install_application ;;
    deps) info 'Application dependencies installed.' ;;
    driver) peak_install ;;
esac
