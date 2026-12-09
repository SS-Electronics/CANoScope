#!/usr/bin/env bash
# PEAK implementation shared with install.sh. Keep the old command usable.
# STAGE is consumed by the error trap in the sourcing installer.
# shellcheck disable=SC2034
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    exec bash "$(cd -- "$(dirname -- "$0")/.." && pwd)/install.sh" --driver peak "$@"
fi

peak_validate()
{
    PCAN_DRIVER_URL=${PCAN_DRIVER_URL:-https://www.peak-system.com/quick/PCAN-Linux-Driver}
    PEAK_SRC_PARENT=${PEAK_SRC_PARENT:-/usr/local/src}
    PCAN_DRIVER_SHA256=${PCAN_DRIVER_SHA256:-}
    KERNEL_RELEASE=$(uname -r)
    if (( WITH_PCAN_DRIVER )); then
        [[ $PCAN_DRIVER_URL == https://* ]] || error 'PCAN_DRIVER_URL must use HTTPS.'
        [[ -z $PCAN_DRIVER_SHA256 || $PCAN_DRIVER_SHA256 =~ ^[[:xdigit:]]{64}$ ]] || error 'PCAN_DRIVER_SHA256 must contain 64 hexadecimal characters.'
        [[ $PEAK_SRC_PARENT =~ ^/[a-zA-Z0-9_./+-]+$ ]] || error 'PEAK_SRC_PARENT must be an absolute path without spaces or shell metacharacters (vendor Makefile limitation).'
    fi
}

peak_packages()
{
    case $PKG_MGR in
        apt-get)
            PACKAGES=(can-utils iproute2 kmod)
            if (( WITH_PCAN_DRIVER )); then
                PACKAGES+=(build-essential ca-certificates curl tar pkg-config libpopt-dev libelf-dev "linux-headers-$KERNEL_RELEASE")
            fi ;;
        dnf)
            PACKAGES=(can-utils iproute kmod)
            if (( WITH_PCAN_DRIVER )); then
                PACKAGES+=(gcc gcc-c++ make ca-certificates curl tar pkgconf-pkg-config popt-devel elfutils-libelf-devel "kernel-devel-$KERNEL_RELEASE")
            fi ;;
        pacman)
            PACKAGES=(can-utils iproute2 kmod)
            if (( WITH_PCAN_DRIVER )); then
                local pkgbase
                [[ -r /usr/lib/modules/$KERNEL_RELEASE/pkgbase ]] || error 'Cannot identify the Arch kernel package. Install its headers manually and use --skip-deps.'
                read -r pkgbase < "/usr/lib/modules/$KERNEL_RELEASE/pkgbase"
                [[ $pkgbase =~ ^[a-zA-Z0-9_-]+$ ]] || error 'Invalid Arch kernel package name.'
                PACKAGES+=(base-devel ca-certificates curl tar popt libelf "$pkgbase-headers")
            fi ;;
    esac
    if (( USE_DKMS )); then PACKAGES+=(dkms); fi
}

peak_summary()
{
    if (( WITH_PCAN_DRIVER )); then
        info "PEAK vendor driver: $DRIVER_MODE; kernel: $KERNEL_RELEASE; DKMS: $USE_DKMS"
        info "Download: $PCAN_DRIVER_URL"
        info "Keep source for maintenance in: $PEAK_SRC_PARENT"
        warn 'The vendor installer replaces/blacklists the kernel PEAK drivers and may disconnect attached PEAK hardware. Close CAN applications first.'
        if [[ $DRIVER_MODE == chardev ]]; then
            warn 'chardev/PCAN-Basic mode does not work with CANoScope; use netdev for this application.'
        fi
    else
        info 'Enable installed kernel drivers: peak_usb, peak_pci, peak_pciefd.'
        info 'No vendor driver download or kernel-header installation.'
    fi
    info "Write /etc/modules-load.d/peak-can.conf: $PERSIST_MODULES"
}

peak_persist()
{
    (( PERSIST_MODULES )) || return 0
    if [[ -z $WORK_DIR ]]; then WORK_DIR=$(as_user mktemp -d /tmp/canoscope-peak.XXXXXXXX); fi
    {
        printf '# PEAK modules configured by CANoScope install.sh\n'
        printf '%s\n' "$@"
    } > "$WORK_DIR/peak-can.conf"
    as_root install -Dm644 "$WORK_DIR/peak-can.conf" /etc/modules-load.d/peak-can.conf
}

peak_kernel_driver()
{
    STAGE='PEAK kernel driver setup'
    local module
    local loaded=()
    [[ ! -f /etc/modprobe.d/blacklist-peak.conf && ! -d /sys/module/pcan ]] || error 'The PEAK vendor driver is installed or loaded. Uninstall it and reboot before switching back to kernel PEAK drivers.'
    as_root modprobe can
    as_root modprobe can_raw
    as_root modprobe can_dev
    for module in peak_usb peak_pci peak_pciefd; do
        if as_root modprobe "$module"; then
            loaded+=("$module")
        else
            warn "Could not load $module; your kernel may not provide that driver."
        fi
    done
    (( ${#loaded[@]} )) || error 'No PEAK kernel driver could be loaded. Check your kernel modules or use --with-pcan-driver.'
    peak_persist can can_raw can_dev "${loaded[@]}"
}

peak_refresh_dkms()
{
    # The vendor's install target reuses an existing registration and source
    # symlink. Refresh this exact version so an earlier chardev build cannot
    # silently override the netdev mode selected on this run.
    local config=$1 name version source_path registered
    name=$(sed -n 's/^PACKAGE_NAME="\([^"]*\)"$/\1/p' "$config")
    version=$(sed -n 's/^PACKAGE_VERSION="\([^"]*\)"$/\1/p' "$config")
    [[ $name == peak-linux-driver && $version =~ ^[a-zA-Z0-9._+-]+$ ]] || error 'Unexpected PEAK DKMS package metadata.'
    source_path=/usr/src/$name-$version
    [[ ! -e $source_path || -L $source_path ]] || error "Existing DKMS source directory $source_path needs to be managed manually; refusing to overwrite it."
    registered=$(dkms status -m "$name" -v "$version")
    if [[ -n $registered ]]; then as_root dkms remove -m "$name" -v "$version" --all; fi
    if [[ -L $source_path ]]; then as_root rm -- "$source_path"; fi
}

peak_vendor_driver()
{
    STAGE='PEAK vendor driver preparation'
    local cmd archive member src_dir build_dir net_option target dst
    for cmd in curl tar make gcc sha256sum depmod; do require_cmd "$cmd"; done
    if (( USE_DKMS )); then require_cmd dkms; fi
    [[ -f /lib/modules/$KERNEL_RELEASE/build/Makefile ]] || error "Headers for running kernel $KERNEL_RELEASE are missing. Install matching headers or reboot into the updated kernel, then retry."
    WORK_DIR=$(as_user mktemp -d /tmp/canoscope-peak.XXXXXXXX)
    archive=$WORK_DIR/peak-linux-driver.tar.gz
    as_user curl --fail --show-error --location --proto '=https' --proto-redir '=https' --connect-timeout 30 "$PCAN_DRIVER_URL" -o "$archive"
    if [[ -n $PCAN_DRIVER_SHA256 ]]; then
        printf '%s  %s\n' "$PCAN_DRIVER_SHA256" "$archive" | sha256sum --check -
    fi
    # Validate member paths before extraction. Extract/build as the invoking user.
    as_user tar -tzf "$archive" > "$WORK_DIR/archive-members"
    while IFS= read -r member; do
        case /$member/ in
            *'/../'*|//* ) error 'Unsafe path in PEAK archive.' ;;
        esac
    done < "$WORK_DIR/archive-members"
    as_user tar --extract --gzip --file "$archive" --directory "$WORK_DIR" --no-same-owner --no-same-permissions
    local sources=("$WORK_DIR"/peak-linux-driver-*)
    (( ${#sources[@]} == 1 )) && [[ -d ${sources[0]} ]] || error 'Archive must contain exactly one peak-linux-driver-* source directory.'
    src_dir=${sources[0]}
    [[ -f $src_dir/driver/Makefile ]] || error 'PEAK archive has no driver/Makefile.'
    [[ $(basename -- "$src_dir") =~ ^peak-linux-driver-[a-zA-Z0-9._+-]+$ ]] || error 'Unexpected PEAK source directory name.'
    net_option=NET=NETDEV_SUPPORT
    build_dir=$src_dir/driver
    if [[ $DRIVER_MODE == chardev ]]; then
        net_option=NET=NO_NETDEV_SUPPORT
        build_dir=$src_dir
    fi
    STAGE='PEAK vendor driver build'
    # Keep clean and build sequential even when the caller uses parallel make.
    as_user make -C "$build_dir" "$net_option" clean
    as_user make -C "$build_dir" -j "$JOBS" "$net_option" all
    [[ -f $src_dir/driver/pcan.ko ]] || error 'PEAK build did not produce driver/pcan.ko.'
    if (( USE_DKMS )); then
        grep -Fq "$net_option" "$src_dir/driver/dkms.conf" || error 'DKMS configuration does not preserve the requested driver mode.'
    fi
    # Preserve fresh sources for maintenance without overwriting existing trees.
    dst=$PEAK_SRC_PARENT/$(basename -- "$src_dir")-$(date +%Y%m%d%H%M%S)-$$
    as_root install -d -m755 "$PEAK_SRC_PARENT"
    as_root cp -a --no-preserve=ownership -- "$src_dir" "$dst"
    if [[ $DRIVER_MODE == netdev ]]; then build_dir=$dst/driver; else build_dir=$dst; fi
    STAGE='PEAK vendor driver installation'
    target=install
    if (( USE_DKMS )); then
        peak_refresh_dkms "$dst/driver/dkms.conf"
        target=install_with_dkms
    fi
    as_root make -C "$build_dir" "$net_option" "$target"
    as_root depmod -a
    # Replace our old peak_* list if kernel support was set up on an earlier run.
    peak_persist can can_raw can_dev pcan
    if ! as_root modprobe pcan; then
        error "PEAK files were installed, but pcan could not load. Check dmesg, Secure Boot signing, and kernel compatibility; a reboot may be needed. Sources: $dst"
    fi
    info "PEAK source/build retained at $dst"
    info "Vendor removal: sudo make -C $build_dir uninstall"
    if (( ! USE_DKMS )); then info 'Re-run vendor installation after changing kernels, or use --dkms.'; fi
}

peak_install()
{
    require_cmd modprobe
    require_cmd ip
    if (( WITH_PCAN_DRIVER )); then peak_vendor_driver; else peak_kernel_driver; fi
    info 'PEAK support setup finished. CANoScope was not rebuilt or reinstalled.'
    info 'Available CAN interfaces (connect hardware if the list is empty):'
    ip link show type can
    info 'Select the hardware interface, for example can0, in CANoScope.'
}
