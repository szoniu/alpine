#!/usr/bin/env bash
# bootloader.sh — GRUB (UEFI) installation for Alpine Linux
#
# Alpine has no systemd, so systemd-boot/bootctl is unavailable. GRUB is the
# only supported bootloader (full UEFI + LUKS + dual-boot support).
source "${LIB_DIR}/protection.sh"

# bootloader_install — Install and configure the bootloader
bootloader_install() {
    _install_grub
}

# _efi_entries_here — Boot entries of the firmware that point to THIS ESP and are used
# Returns 1 when that cannot be found out.
_efi_entries_here() {
    local partuuid entries here order line number
    partuuid=$(blkid -s PARTUUID -o value "${ESP_PARTITION:-}" 2>/dev/null) || partuuid=""
    # Before version 18 the paths are shown only with -v
    entries=$(chroot_exec "efibootmgr -v" 2>/dev/null) || entries=""
    if [[ -z "${partuuid}" || -z "${entries}" ]]; then return 1; fi
    # On a disk with an MBR blkid says 1234abcd-01 and efibootmgr HD(1,MBR,0x1234abcd,...
    here="${partuuid}"
    if [[ "${partuuid}" =~ ^([0-9A-Fa-f]{8})-([0-9A-Fa-f]{2})$ ]]; then
        here="HD($(( 16#${BASH_REMATCH[2]} )),MBR,0x${BASH_REMATCH[1]},"
    fi
    order=$(sed -n 's/^BootOrder: *//p' <<< "${entries}")
    while IFS= read -r line; do
        # Without the star it is switched off, and one that is not in the order is not tried
        [[ "${line}" =~ ^Boot([0-9A-Fa-f]{4})\* ]] || continue
        number="${BASH_REMATCH[1]}"
        if [[ -n "${order}" && ",${order^^}," != *",${number^^},"* ]]; then continue; fi
        if grep -iF "${here}" <<< "${line}" >/dev/null; then printf '%s\n' "${line}"; fi
    done <<< "${entries}"
}

# _install_grub — Install GRUB for x86_64 EFI
# _ensure_efi_entry — An entry of the firmware that points to THIS partition
#
# Alpine's grub-install looks at the path only: with an entry left by an earlier
# installation it says "already registered" and adds nothing. That one names a
# partition which is gone, and the new system did not start. Entries of others stay:
# there may be a second Alpine on another disk.
_ensure_efi_entry() {
    if [[ "${DRY_RUN:-0}" == "1" ]]; then return 0; fi
    local ESP_PARTITION="${ESP_PARTITION:-}"
    local loader='\EFI\alpine\grubx64.efi' number entries
    number=$(cat "${SYSFS:-/sys}/class/block/$(basename "$(readlink -f "${ESP_PARTITION}")")/partition" 2>/dev/null) || number=""
    if [[ -z "${number}" ]] || ! entries=$(_efi_entries_here); then
        ewarn "Cannot check the UEFI boot entry. If the system does not start, add ${loader} in the firmware setup."
        return 0
    fi
    if grep -iF "${loader}" <<< "${entries}" >/dev/null; then return 0; fi
    try "Adding the UEFI boot entry" \
        chroot_exec "efibootmgr -q -c -d '$(whole_disk_of "${ESP_PARTITION}")' -p ${number} -L alpine -l '${loader}'"
}

# _hibernation_param — Where the start looks for a saved session: resume=, or noresume
#
# The initramfs of Alpine looks only where resume= points, and knows only UUID and LABEL.
# Without it elogind still offers hibernation, and then fails. noresume tells it that
# nothing would come back, so the desktop does not offer it, nor choose it by itself on an
# empty battery. Not next to an encrypted system: the key to it would lie in the open.
_hibernation_param() {
    local uuid=""
    if [[ "${SWAP_TYPE:-}" == "partition" && -n "${SWAP_PARTITION:-}" && "${LUKS_ENABLED:-no}" != "yes" ]]; then
        uuid=$(get_uuid "${SWAP_PARTITION}") || uuid=""
    fi
    if [[ -n "${uuid}" ]]; then echo "resume=UUID=${uuid}"; else echo "noresume"; fi
}

_install_grub() {
    einfo "Installing GRUB bootloader..."

    apk_install "Installing GRUB" grub grub-efi efibootmgr

    # Ensure ESP is mounted
    local efi_dir="/boot/efi"
    if [[ -n "${ESP_PARTITION:-}" ]] && ! mountpoint -q "${MOUNTPOINT}${efi_dir}" 2>/dev/null; then
        einfo "Re-mounting ESP at ${efi_dir}..."
        mkdir -p "${MOUNTPOINT}${efi_dir}"
        _mount_esp "${MOUNTPOINT}${efi_dir}"
    fi

    # Build kernel cmdline (GRUB_CMDLINE_LINUX_DEFAULT)
    #
    # Alpine's initramfs loads only what "modules" names, and its mount has to be told
    # the type: without the two a btrfs or xfs root is not found.
    local fs="${FILESYSTEM:-ext4}"
    local default_params="quiet modules=sd-mod,usb-storage,nvme,${fs} rootfstype=${fs}"

    # UMPC portrait-panel quirk: fbcon for early console + panel_orientation
    # for KMS-aware compositors (KWin, Mutter). Without this the first boot
    # (GRUB → console → SDDM/GDM → Plasma/GNOME) shows the image rotated
    # because the panel is mounted physically rotated relative to the casing.
    if [[ "${UMPC_DETECTED:-0}" == "1" ]] && [[ -n "${UMPC_PANEL_ORIENTATION:-}" ]]; then
        default_params="${default_params} fbcon=rotate:${UMPC_FBCON_ROTATE} video=${UMPC_VIDEO_CONNECTOR}:panel_orientation=${UMPC_PANEL_ORIENTATION}"
        einfo "UMPC panel rotation applied to GRUB_CMDLINE_LINUX_DEFAULT"
    fi

    # Configure /etc/default/grub BEFORE grub-install (LUKS requires CRYPTODISK=y at install time)
    chroot_exec "mkdir -p /etc/default"
    chroot_exec "cat > /etc/default/grub << 'GRUBEOF'
GRUB_DEFAULT=0
GRUB_TIMEOUT=5
GRUB_TIMEOUT_STYLE=menu
GRUB_DISTRIBUTOR=\"Alpine\"
GRUB_CMDLINE_LINUX_DEFAULT=\"__DEFAULT_PARAMS__\"
GRUBEOF"
    # Inject the assembled kernel cmdline (kept out of the quoted heredoc so
    # the params — incl. UMPC video= with ':' — are written verbatim).
    chroot_exec "sed -i 's|__DEFAULT_PARAMS__|${default_params}|' /etc/default/grub"

    local resume
    resume=$(_hibernation_param)
    if [[ "${resume}" != "noresume" ]]; then
        # swapon of busybox leaves a session on the disk that a start has passed over (menu
        # entry changed by hand). The next start would wake it up on a disk that has changed
        # since, and damage the files. The one of util-linux drops it, and says so.
        apk_install "Installing swapon that drops an old session" util-linux-misc
    fi
    if [[ "${LUKS_ENABLED:-no}" != "yes" ]]; then
        chroot_exec "echo 'GRUB_CMDLINE_LINUX=\"${resume}\"' >> /etc/default/grub"
    fi

    if [[ "${LUKS_ENABLED:-no}" == "yes" ]]; then
        # cryptroot= is what makes the initramfs ask for the passphrase; it does not
        # read /etc/crypttab
        local luks_uuid
        luks_uuid=$(get_uuid "${LUKS_PARTITION:-}") || luks_uuid=""
        # A dry run has made no container
        if [[ -z "${luks_uuid}" && "${DRY_RUN:-0}" == "1" ]]; then luks_uuid="uuid-of-the-encrypted-partition"; fi
        [[ -n "${luks_uuid}" ]] || die "No UUID on the encrypted partition ${LUKS_PARTITION:-?} — the system could not be started"
        chroot_exec "cat >> /etc/default/grub << 'GRUBEOF'

# LUKS encryption support
GRUB_CMDLINE_LINUX=\"cryptroot=UUID=${luks_uuid} cryptdm=cryptroot root=/dev/mapper/cryptroot ${resume}\"
GRUB_ENABLE_CRYPTODISK=y
GRUBEOF"
    fi

    if [[ "${PARTITION_SCHEME:-}" == "dual-boot" ]]; then
        apk_install_if_available os-prober
        chroot_exec "echo 'GRUB_DISABLE_OS_PROBER=false' >> /etc/default/grub" || true
    fi

    # Install GRUB to ESP with unique bootloader-id
    try "Installing GRUB to ${efi_dir}" \
        chroot_exec "grub-install --target=x86_64-efi --efi-directory=${efi_dir} --bootloader-id=alpine"
    _ensure_efi_entry

    # Regenerate initramfs with LUKS support if needed
    if [[ "${LUKS_ENABLED:-no}" == "yes" ]]; then
        try "Regenerating initramfs with LUKS support" \
            make_initramfs
        try "Checking the initramfs" check_initramfs dm-crypt
    fi

    # Generate GRUB config (Alpine uses grub-mkconfig, not update-grub)
    try "Generating GRUB configuration" \
        chroot_exec "grub-mkconfig -o /boot/grub/grub.cfg"

    einfo "GRUB installed"
}
