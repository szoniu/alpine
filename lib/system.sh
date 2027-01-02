#!/usr/bin/env bash
# system.sh — timezone, locale, hostname, keymap, fstab, users, finalization
# Alpine Linux uses OpenRC init system
source "${LIB_DIR}/protection.sh"

# --- Timezone ---

# _windows_keeps_the_clock — Is there a Windows that starts on this computer?
#
# A BitLocker volume alone does not say so: nobody can look into it, and it can be a stick or a
# disk with data. A Windows that starts has its loader on an EFI partition.
_windows_keeps_the_clock() {
    if [[ "${WINDOWS_DETECTED:-0}" != "1" ]]; then return 1; fi
    if [[ -n "${WINDOWS_ESP:-}" || -d "${MOUNTPOINT}/boot/efi/EFI/Microsoft/Boot" || -d "${MOUNTPOINT}/boot/EFI/Microsoft/Boot" ]]; then return 0; fi
    local name locked=0
    for name in "${DETECTED_OSES[@]}"; do
        case "${name}" in
            *BitLocker*) locked=1 ;;
            *Windows*)   return 0 ;;
        esac
    done
    [[ ${locked} -eq 0 ]]
}

system_set_timezone() {
    local tz="${TIMEZONE:-UTC}"

    # Install tzdata (not in alpine-base by default)
    apk_install "Installing timezone data" tzdata

    # Looked up on the target: the live ISO has no tzdata, and every timezone was
    # "invalid" there
    if [[ ! -f "${MOUNTPOINT}/usr/share/zoneinfo/${tz}" ]]; then
        ewarn "Invalid timezone '${tz}', falling back to UTC"
        tz="UTC"
    fi

    einfo "Setting timezone: ${tz}"

    try "Setting timezone" \
        chroot_exec "ln -sf /usr/share/zoneinfo/${tz} /etc/localtime"

    # Write timezone to /etc/timezone for OpenRC
    chroot_exec "echo '${tz}' > /etc/timezone"

    # Hardware clock (UTC by default, localtime for dual-boot with Windows)
    if _windows_keeps_the_clock; then
        chroot_exec "sed -i 's/^clock=.*/clock=\"local\"/' /etc/conf.d/hwclock 2>/dev/null || echo 'clock=\"local\"' > /etc/conf.d/hwclock"
        ewarn "Hardware clock set to localtime for Windows dual-boot"
    fi
}

# --- Locale ---

system_set_locale() {
    local locale="${LOCALE:-en_US.UTF-8}"
    einfo "Setting locale: ${locale}"

    # /etc/profile.d/locale.sh — login-shell sessions (TTY, ssh).
    chroot_exec "mkdir -p /etc/profile.d"
    chroot_exec "cat > /etc/profile.d/locale.sh << LOCEOF
export LANG=${locale}
export LC_COLLATE=${locale}
LOCEOF"
    chroot_exec "chmod +x /etc/profile.d/locale.sh"

    # Display managers (SDDM/GDM/LightDM), greetd and elogind/PAM sessions do
    # NOT source a login shell, so /etc/profile.d alone leaves the GUI in the C
    # locale. /etc/locale.conf and /etc/environment are read by PAM/elogind and
    # apply to graphical sessions.
    chroot_exec "cat > /etc/locale.conf << LOCEOF
LANG=${locale}
LC_COLLATE=${locale}
LOCEOF"
    chroot_exec "cat > /etc/environment << ENVEOF
LANG=${locale}
LC_COLLATE=${locale}
ENVEOF"

    # Install musl-locales for locale data (musl has minimal built-in locale support)
    apk_install_if_available musl-locales
    apk_install_if_available musl-locales-lang

    einfo "Locale set to ${locale}"
}

# --- Hostname ---

system_set_hostname() {
    local hostname="${HOSTNAME:-alpine}"

    # Validate hostname (RFC 1123)
    if [[ ! "${hostname}" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]]; then
        ewarn "Invalid hostname '${hostname}', falling back to 'alpine'"
        hostname="alpine"
    fi

    einfo "Setting hostname: ${hostname}"

    chroot_exec "echo '${hostname}' > /etc/hostname"

    # Update /etc/hosts
    chroot_exec "cat > /etc/hosts << HOSTSEOF
# /etc/hosts
127.0.0.1   localhost
::1         localhost
127.0.1.1   ${hostname}.localdomain ${hostname}
HOSTSEOF"
}

# --- Keymap ---

system_set_keymap() {
    local keymap="${KEYMAP:-us}"
    einfo "Setting keymap: ${keymap}"

    # Install kbd for loadkeys
    apk_install_if_available kbd-bkeymaps

    # The wizard's "uk" is gb there, and in XKB below as well
    local map="${keymap}" xkb
    if [[ "${map}" == "uk" ]]; then map="gb"; fi
    xkb="${map}"    # a layout the console has no file for can still exist there

    # loadkmap wants a whole path; /etc/keymap is where setup-keymap puts the file
    if [[ "${DRY_RUN:-0}" != "1" ]]; then
        if [[ ! -f "${MOUNTPOINT}/usr/share/bkeymaps/${map}/${map}.bmap.gz" ]]; then
            ewarn "No console keymap '${map}', using us"
            map="us"
        fi
        mkdir -p "${MOUNTPOINT}/etc/keymap" "${MOUNTPOINT}/etc/conf.d"
        cp "${MOUNTPOINT}/usr/share/bkeymaps/${map}/${map}.bmap.gz" "${MOUNTPOINT}/etc/keymap/" || true
        echo "KEYMAP=/etc/keymap/${map}.bmap.gz" > "${MOUNTPOINT}/etc/conf.d/loadkmap"
    fi

    # Enable loadkmap service
    chroot_exec "rc-update add loadkmap boot" 2>/dev/null || true

    # Also set Xorg/Wayland keymap via /etc/X11/xorg.conf.d or environment
    chroot_exec "mkdir -p /etc/X11/xorg.conf.d"
    chroot_exec "cat > /etc/X11/xorg.conf.d/00-keyboard.conf << XKBEOF
Section \"InputClass\"
    Identifier \"keyboard-all\"
    MatchIsKeyboard \"on\"
    Option \"XkbLayout\" \"${xkb}\"
    Option \"XkbModel\" \"pc105\"
EndSection
XKBEOF"
}

# --- fstab ---

generate_fstab() {
    einfo "Generating /etc/fstab..."

    if [[ "${DRY_RUN}" == "1" ]]; then
        einfo "[DRY-RUN] Would generate fstab"
        return 0
    fi

    # Manual fstab generation (Alpine doesn't have genfstab)
    _generate_fstab_manual

    einfo "fstab generated"
}

# --- crypttab ---

generate_crypttab() {
    if [[ "${LUKS_ENABLED:-no}" != "yes" ]]; then
        return 0
    fi

    einfo "Generating /etc/crypttab..."

    # No container was made, and in a dual boot not even the partition has a name yet
    if [[ "${DRY_RUN}" == "1" ]]; then
        einfo "[DRY-RUN] Would generate crypttab"
        return 0
    fi

    local luks_uuid
    luks_uuid=$(get_uuid "${LUKS_PARTITION}")

    if [[ -z "${luks_uuid}" ]]; then
        eerror "Cannot determine UUID for LUKS partition ${LUKS_PARTITION}"
        return 1
    fi

    echo "cryptroot UUID=${luks_uuid} none luks" > "${MOUNTPOINT}/etc/crypttab"

    einfo "crypttab generated for ${LUKS_PARTITION} (UUID=${luks_uuid})"
}

_generate_fstab_manual() {
    local fstab="${MOUNTPOINT}/etc/fstab"
    local fs="${FILESYSTEM:-ext4}"

    {
        echo "# /etc/fstab"
        echo "# Generated by ${INSTALLER_NAME} v${INSTALLER_VERSION}"
        echo "#"
        echo "# <fs>                                  <mountpoint>  <type>  <opts>                                  <dump/pass>"

        # Root filesystem
        local root_dev="${ROOT_PARTITION}"
        if [[ "${LUKS_ENABLED:-no}" == "yes" ]]; then
            root_dev="/dev/mapper/cryptroot"
        fi
        local root_uuid
        root_uuid=$(get_uuid "${root_dev}")

        if [[ -n "${root_uuid}" ]]; then
            case "${fs}" in
                btrfs)
                    local root_opts="compress=zstd,noatime,defaults"
                    if btrfs_root_on_subvolume; then
                        root_opts="subvol=@,${root_opts}"
                    fi
                    echo "UUID=${root_uuid}   /             btrfs   ${root_opts}  0 1"
                    if [[ -n "${BTRFS_SUBVOLUMES:-}" ]]; then
                        local IFS=':'
                        local -a parts
                        read -ra parts <<< "${BTRFS_SUBVOLUMES}"
                        local idx
                        for (( idx = 0; idx < ${#parts[@]}; idx += 2 )); do
                            local subvol="${parts[$idx]}"
                            local mpoint="${parts[$((idx + 1))]}"
                            [[ "${subvol}" == "@" ]] && continue
                            echo "UUID=${root_uuid}   ${mpoint}          btrfs   subvol=${subvol// /\\040},compress=zstd,noatime,defaults  0 2"
                        done
                    fi
                    ;;
                ext4)
                    echo "UUID=${root_uuid}   /             ext4    noatime,defaults        0 1"
                    ;;
                xfs)
                    echo "UUID=${root_uuid}   /             xfs     noatime,defaults        0 1"
                    ;;
            esac
        else
            echo "${root_dev}              /             ${fs}     noatime,defaults        0 1"
        fi

        # ESP
        local esp_uuid
        esp_uuid=$(get_uuid "${ESP_PARTITION}")
        local esp_mount="/boot/efi"

        if [[ -n "${esp_uuid}" ]]; then
            echo "UUID=${esp_uuid}   ${esp_mount}          vfat    noatime,defaults        0 2"
        else
            echo "${ESP_PARTITION}              ${esp_mount}          vfat    noatime,defaults        0 2"
        fi

        # Swap partition
        if [[ "${SWAP_TYPE:-}" == "partition" && -n "${SWAP_PARTITION:-}" ]]; then
            local swap_uuid
            swap_uuid=$(get_uuid "${SWAP_PARTITION}")
            if [[ -n "${swap_uuid}" ]]; then
                echo "UUID=${swap_uuid}   none          swap    sw              0 0"
            else
                echo "${SWAP_PARTITION}              none          swap    sw              0 0"
            fi
        fi

        echo "tmpfs                                   /tmp          tmpfs   defaults,nosuid,nodev   0 0"

    } > "${fstab}"
}

# --- Kernel ---

# kernel_flavor — The package linux-<this>, also the end of the names of its files
#
# The newest kernel is linux-stable since v3.23; v3.22 and older have linux-edge.
kernel_flavor() {
    # The config is lost: the one that is installed
    if [[ -z "${KERNEL_TYPE:-}" ]]; then
        local dir
        for dir in "${MOUNTPOINT}"/lib/modules/*-{lts,stable,edge}/kernel; do
            if [[ -d "${dir}" ]]; then dir="${dir%/kernel}"; echo "${dir##*-}"; return 0; fi
        done
    fi
    if [[ "${KERNEL_TYPE:-lts}" != "edge" ]]; then echo "lts"; return 0; fi
    # The release that is being installed: --resume may run from a newer live system
    local branch
    branch=$(sed -n 's#^[^\#]*/\(v[0-9.]*\|latest-stable\|edge\)/main.*#\1#p' "${MOUNTPOINT}/etc/apk/repositories" 2>/dev/null | head -1) || branch=""
    case "${branch:-${ALPINE_BRANCH:-}}" in
        v3.[0-9]|v3.1[0-9]|v3.2[0-2]) echo "edge" ;;
        *)                            echo "stable" ;;
    esac
}

# generate_initramfs — For the installed kernel
#
# mkinitfs alone takes the running kernel, which is the one of the live system. The
# filename has to match what the bootloader expects.
generate_initramfs() {
    local flavor
    flavor=$(kernel_flavor)
    chroot_exec "kver=\$(basename /lib/modules/*-${flavor} 2>/dev/null); \
        mkinitfs -o /boot/initramfs-${flavor} \${kver:-\$(uname -r)}"
}

# make_initramfs — The image, from a list of kernel modules made just before
#
# The list can be empty after a power cut. That is no error to the tool that makes the
# image: it leaves the modules out.
make_initramfs() {
    local dir
    for dir in "${MOUNTPOINT}"/lib/modules/*/kernel; do
        [[ -d "${dir}" ]] || continue
        dir="${dir%/kernel}"
        chroot_exec "depmod ${dir##*/}" || return 1
    done
    generate_initramfs
}

# check_initramfs [driver...] — Can the image reach the root filesystem?
# With the driver has to come what it needs itself: made from an empty list of modules the
# image can have btrfs.ko, and nothing that btrfs.ko cannot be loaded without.
check_initramfs() {
    [[ "${DRY_RUN:-0}" != "1" ]] || return 0
    local image list need name needs missing="" dir deps builtin
    local -a drivers=("${FILESYSTEM:-ext4}" "$@")
    for image in "${MOUNTPOINT}"/boot/initramfs-*; do
        [[ -f "${image}" ]] || { eerror "There is no initramfs in /boot"; return 1; }
        list=$(chroot_exec "{ zcat /boot/${image##*/} || zstd -dc /boot/${image##*/}; } | cpio -t" 2>/dev/null) || list=""
        # Cut off while it was written it is empty, or ends in the middle
        if [[ -z "${list}" ]]; then eerror "${image##*/} is empty or damaged. The system would not start"; return 1; fi
        # The kernel starts a script in there, and a script needs a shell
        if ! grep -E '(^|/)bin/(sh|busybox)$' <<< "${list}" >/dev/null; then eerror "${image##*/} has no shell. The system would not start"; return 1; fi
        # The kernel this image is for; another one has other modules
        deps="" builtin=""
        for dir in "${MOUNTPOINT}"/lib/modules/*-"${image##*/initramfs-}"; do
            if [[ -s "${dir}/modules.dep" ]]; then deps=$(cat "${dir}/modules.dep"); fi
            if [[ -s "${dir}/modules.builtin" ]]; then builtin=$(cat "${dir}/modules.builtin"); fi
        done
        for need in "${drivers[@]}"; do
            needs=$(sed -n "/^[^:]*\\/${need}[.]ko[^:\\/]*:/{s/://;p;}" <<< "${deps}" | \
                tr ' ' '\n' | sed '/^$/d; s|.*/||; s|[.]ko.*||' | sort -u)
            for name in ${needs:-${need}}; do
                # In the image, or in the kernel itself
                if grep -E "/${name}[.]ko" <<< "${list}"$'\n'"${builtin}" >/dev/null; then continue; fi
                missing+=" ${name}"
            done
        done
        if [[ -n "${missing}" ]]; then eerror "${image##*/} has no driver for:${missing}. The system would not start"; return 1; fi
    done
}

kernel_install() {
    local kernel_type="${KERNEL_TYPE:-lts}"
    einfo "Installing kernel: linux-${kernel_type}"

    case "${kernel_type}" in
        lts)
            apk_install "Installing LTS kernel" linux-lts
            ;;
        edge)
            enable_community_repo
            apk_install "Installing the newest kernel" "linux-$(kernel_flavor)"
            ;;
        *)
            ewarn "Unknown kernel type '${kernel_type}', defaulting to linux-lts"
            kernel_type="lts"
            apk_install "Installing LTS kernel" linux-lts
            ;;
    esac

    # Linux firmware (Wi-Fi/GPU). The meta-package name may vary per branch, so
    # install it best-effort rather than failing the whole phase.
    apk_install_if_available linux-firmware

    # CPU microcode
    local ucode_pkg
    ucode_pkg=$(get_microcode_package "${CPU_VENDOR:-}")
    if [[ -n "${ucode_pkg}" ]]; then
        apk_install "Installing CPU microcode" "${ucode_pkg}"
    fi

    # cryptsetup is needed inside the initramfs for LUKS root.
    if [[ "${LUKS_ENABLED:-no}" == "yes" ]]; then
        apk_install "Installing cryptsetup" cryptsetup
    fi

    # mkinitfs.conf features. The stock default (base ata ide scsi usb virtio
    # ext4) cannot mount a btrfs/xfs root — the system would be unbootable.
    # Always declare the features matching the chosen filesystem, keymap (for
    # LUKS passphrase / console), and cryptsetup when encrypted.
    local features="base ata ide scsi usb virtio nvme mmc keymap kms"
    case "${FILESYSTEM:-ext4}" in
        btrfs) features+=" btrfs" ;;
        xfs)   features+=" xfs ext4" ;;
        *)     features+=" ext4" ;;
    esac
    [[ "${LUKS_ENABLED:-no}" == "yes" ]] && features+=" cryptsetup"

    chroot_exec "mkdir -p /etc/mkinitfs"
    chroot_exec "echo 'features=\"${features}\"' > /etc/mkinitfs/mkinitfs.conf"

    # The linux-* apk trigger already created one with the default config;
    # this rebuilds it with the features above.
    try "Generating initramfs" make_initramfs
    try "Checking the initramfs" check_initramfs

    einfo "Kernel installed"
}

# --- Networking ---

install_networking() {
    einfo "Installing networking..."

    # D-Bus is a hard dependency of NetworkManager (and elogind/polkit later).
    # It must be installed and enabled regardless of desktop choice, and the
    # OpenRC init script lives in the dbus-openrc subpackage on modern Alpine.
    apk_install "Installing D-Bus" dbus dbus-openrc
    chroot_exec "rc-update add dbus default" 2>/dev/null || true

    # NetworkManager: the OpenRC init script and Wi-Fi backend live in separate
    # subpackages. networkmanager-wifi pulls wpa_supplicant. Without these,
    # `rc-update add networkmanager` silently has no init script and Wi-Fi
    # laptops have no connectivity on first boot.
    apk_install "Installing NetworkManager" \
        networkmanager networkmanager-openrc networkmanager-wifi \
        networkmanager-cli networkmanager-tui wpa_supplicant

    # Enable NetworkManager via OpenRC
    try "Enabling NetworkManager" \
        chroot_exec "rc-update add networkmanager default"

    # NetworkManager manages interfaces itself; keep the `networking` service
    # only for the loopback interface.
    chroot_exec "cat > /etc/network/interfaces << 'NETEOF'
auto lo
iface lo inet loopback
NETEOF" 2>/dev/null || true
    chroot_exec "rc-update add networking boot" 2>/dev/null || true

    einfo "Networking configured"
}

# --- Users ---

# _drop_account_leftovers — What a power cut leaves behind useradd and chpasswd
#
# They write a new /etc/shadow next to the old one (shadow.cioXXXXXX) and rename it. Cut in
# between, the finished system would keep a copy with password hashes for good. Nobody else
# changes accounts in there, so a lock is a leftover, too, and with the number of a living
# process in it useradd would refuse to work.
_drop_account_leftovers() {
    # Ours, from a run that ended between writing the hash and handing it over
    rm -f "${MOUNTPOINT:?}"/tmp/.pw_hash_*
    local file left
    for file in passwd shadow group gshadow subuid subgid; do
        for left in "${MOUNTPOINT}/etc/${file}".cio?????? "${MOUNTPOINT}/etc/${file}+" "${MOUNTPOINT}/etc/${file}".[0-9]* "${MOUNTPOINT}/etc/${file}.lock"; do
            # A lock has the number of a process: passwd.4711. passwd.20261230 or shadow.1.bak
            # is a copy somebody has made.
            if [[ "${left##*/}" =~ \.[0-9] && ! "${left##*/}" =~ \.[0-9]{1,7}$ ]]; then continue; fi
            if [[ -f "${left}" || -L "${left}" ]]; then try "Removing ${left}" rm -f "${left}"; fi
        done
    done
}

system_create_users() {
    einfo "Creating users..."
    _drop_account_leftovers

    # Install shadow for full useradd/chpasswd (busybox versions are limited)
    apk_install "Installing shadow" shadow

    # Set root password (chpasswd -e avoids exposing hash in process list)
    if [[ -n "${ROOT_PASSWORD_HASH:-}" ]]; then
        ( umask 077; echo "root:${ROOT_PASSWORD_HASH}" > "${MOUNTPOINT}/tmp/.pw_hash_$$" )
        try "Setting root password" \
            chroot_exec "chpasswd -e < /tmp/.pw_hash_$$ && rm -f /tmp/.pw_hash_$$"
        rm -f "${MOUNTPOINT}/tmp/.pw_hash_$$" 2>/dev/null
    fi

    # Create regular user
    if [[ -n "${USERNAME:-}" ]]; then
        local groups="${USER_GROUPS:-wheel,audio,video,input,plugdev,seat}"

        # Filter out groups that don't exist on the target system
        local valid_groups=""
        local g
        IFS=',' read -ra _groups <<< "${groups}"
        for g in "${_groups[@]}"; do
            if chroot_exec "getent group ${g}" &>/dev/null; then
                valid_groups+="${valid_groups:+,}${g}"
            else
                # Try to create common groups that may not exist yet
                case "${g}" in
                    plugdev|input|seat)
                        chroot_exec "addgroup ${g}" 2>/dev/null || true
                        valid_groups+="${valid_groups:+,}${g}"
                        ;;
                    *)
                        ewarn "Group '${g}' does not exist, skipping"
                        ;;
                esac
            fi
        done
        groups="${valid_groups:-wheel}"

        # Install bash and use it as login shell
        apk_install_if_available bash

        local user_shell="/bin/sh"
        if chroot_exec "test -x /bin/bash" 2>/dev/null; then
            user_shell="/bin/bash"
        fi

        # After a power cut in this phase the account is there, perhaps half-made. One of
        # the system (games, nobody) is not ours: useradd refuses it, and says so.
        local uid home="/home/${USERNAME}"
        uid=$(chroot_exec "id -u ${USERNAME}" 2>/dev/null) || uid=""
        if [[ "${uid}" =~ ^[0-9]+$ && ${uid} -ge 1000 && ${uid} -lt 60000 ]]; then
            try "Completing user ${USERNAME}" \
                chroot_exec "{ getent group \$(id -g ${USERNAME}) >/dev/null || groupadd -g \$(id -g ${USERNAME}) ${USERNAME}; } && usermod -s ${user_shell} -aG ${groups} ${USERNAME} && mkdir -p ${home} && { [ ! -d /etc/skel ] || [ -n \"\$(ls -A ${home})\" ] || cp -a /etc/skel/. ${home}/; } && chown -R ${USERNAME}:\$(id -g ${USERNAME}) ${home} && chmod 700 ${home}"
        else
            try "Creating user ${USERNAME}" \
                chroot_exec "useradd -m -G ${groups} -s ${user_shell} ${USERNAME}"
        fi

        if [[ -n "${USER_PASSWORD_HASH:-}" ]]; then
            ( umask 077; echo "${USERNAME}:${USER_PASSWORD_HASH}" > "${MOUNTPOINT}/tmp/.pw_hash_$$" )
            try "Setting user password" \
                chroot_exec "chpasswd -e < /tmp/.pw_hash_$$ && rm -f /tmp/.pw_hash_$$"
            rm -f "${MOUNTPOINT}/tmp/.pw_hash_$$" 2>/dev/null
        fi

        # Setup doas (Alpine uses doas by default, lighter than sudo)
        apk_install_if_available doas
        chroot_exec "mkdir -p /etc/doas.d"
        chroot_exec "echo 'permit persist :wheel' > /etc/doas.d/wheel.conf"
        chroot_exec "chmod 0640 /etc/doas.d/wheel.conf"

        einfo "User ${USERNAME} created with groups: ${groups}"
    fi

    # SSH
    if [[ "${ENABLE_SSH:-no}" == "yes" ]]; then
        apk_install "Installing OpenSSH" openssh

        try "Enabling sshd" \
            chroot_exec "rc-update add sshd default"

        einfo "SSH server enabled"
    fi
}

# --- Device manager ---

# _setup_device_manager — eudev (udev), also without a desktop
#
# Desktops need it (libinput, DRM/KMS, GPU), and so does NetworkManager, which is
# always installed: with mdev it saw the network card and waited for udev for ever,
# so a system without a desktop had no network. Running mdev alongside corrupts
# device nodes.
_setup_device_manager() {
    einfo "Configuring eudev device manager..."
    apk_install "Installing eudev" eudev udev-init-scripts-openrc

    # eudev OpenRC scripts: udev/udev-trigger/udev-settle in sysinit,
    # udev-postmount in default.
    chroot_exec "rc-update del mdev sysinit" 2>/dev/null || true
    chroot_exec "rc-update add udev sysinit" 2>/dev/null || true
    chroot_exec "rc-update add udev-trigger sysinit" 2>/dev/null || true
    chroot_exec "rc-update add udev-settle sysinit" 2>/dev/null || true
    chroot_exec "rc-update add udev-postmount default" 2>/dev/null || true
}

# --- Finalization ---

# _install_gum_to_target — gum on the installed system, for dotfiles and scripts
#
# Always out of the archive: it used to be copied from a directory in /tmp, with
# whatever had been planted there (alpine#7). Never a reason to stop the installation.
_install_gum_to_target() {
    local archive="${DATA_DIR:-}/gum.tar.gz" target="${MOUNTPOINT}/usr/local/bin/gum" tmp
    if [[ "${DRY_RUN:-0}" == "1" ]]; then einfo "[DRY-RUN] Would install gum to /usr/local/bin/gum"; return 0; fi
    [[ -f "${archive}" ]] || return 0
    if tmp=$(mktemp -d) && \
       tar xzf "${archive}" -C "${tmp}" --strip-components=1 "gum_${GUM_VERSION}_Linux_x86_64/gum" 2>/dev/null && \
       mkdir -p "${target%/*}" && cp "${tmp}/gum" "${target}" && chmod 755 "${target}"; then
        einfo "Installed gum to /usr/local/bin/gum"
    else
        rm -f "${target}" || true    # half of a program is worse than none
        ewarn "gum was not installed to /usr/local/bin"
    fi
    if [[ -n "${tmp}" ]]; then rm -rf "${tmp}" || true; fi
}

system_finalize() {
    einfo "Finalizing system..."

    # Enable the core OpenRC runlevels.
    #
    # `apk add --root --initdb alpine-base` does NOT populate /etc/runlevels
    # (the official setup-disk/setup-alpine scripts do that). Without this an
    # otherwise-correct install boots degraded: no /etc/fstab mounts (ESP, /tmp),
    # no swap, no fsck, no entropy seeding. We replicate a stock Alpine layout.
    _rc_add() { chroot_exec "rc-update add $1 $2" 2>/dev/null || true; }

    # --- sysinit: device manager + early kernel plumbing ---
    # Device manager (eudev vs mdev) is configured in _setup_device_manager;
    # here we only add the manager-agnostic services.
    _rc_add devfs sysinit
    _rc_add dmesg sysinit
    _rc_add cgroups sysinit
    _rc_add hwdrivers sysinit

    # --- boot: mount fstab, swap, fsck, clock, modules, entropy ---
    _rc_add modules boot
    _rc_add sysctl boot
    _rc_add hostname boot
    _rc_add bootmisc boot
    _rc_add hwclock boot   # RTC-backed; swclock is for RTC-less boards only
    _rc_add seedrng boot
    _rc_add fsck boot
    _rc_add root boot
    _rc_add localmount boot      # mounts ESP, /tmp and extra fstab entries
    if [[ "${SWAP_TYPE:-}" == "partition" || "${SWAP_TYPE:-}" == "zram" ]]; then
        _rc_add swap boot
    fi
    apk_install_if_available busybox-syslogd
    _rc_add syslog boot
    _rc_add klogd boot

    # --- default: late services ---
    _rc_add netmount default
    _rc_add local default
    apk_install_if_available acpid
    _rc_add acpid default
    apk_install_if_available cronie
    _rc_add crond default

    # --- shutdown ---
    _rc_add mount-ro shutdown
    _rc_add killprocs shutdown
    _rc_add savecache shutdown

    # Device manager: eudev (udev) for desktops, mdev otherwise.
    _setup_device_manager

    # Generate machine-id (dbus is installed in install_networking).
    chroot_exec "dbus-uuidgen --ensure=/var/lib/dbus/machine-id" 2>/dev/null || true
    chroot_exec "dbus-uuidgen --ensure=/etc/machine-id" 2>/dev/null || true

    # Set correct date/time inside chroot if possible
    chroot_exec "hwclock --systohc" 2>/dev/null || true

    _install_gum_to_target

    # Checkpoints and the config stay for now: without them a crash here would leave a
    # finished system that the next run formats. See _execute_phase.

    einfo "System finalization complete"
}
