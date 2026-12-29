#!/usr/bin/env bash
# bootstrap.sh — Alpine Linux base system installation via apk
source "${LIB_DIR}/protection.sh"

# Default Alpine mirror
: "${ALPINE_MIRROR:=https://dl-cdn.alpinelinux.org/alpine}"

# _live_branch — Release to install: the one of the live system
#
# It used to be a fixed one, and two years later the newest ISO still installed it.
# Anything that is not a plain release (edge, another distribution) gets the newest.
_live_branch() {
    local release=""
    read -r release 2>/dev/null < "${1:-/etc/alpine-release}" || true
    if [[ "${release}" =~ ^([0-9]+\.[0-9]+)\.[0-9]+$ ]]; then echo "v${BASH_REMATCH[1]}"; else echo "latest-stable"; fi
}
: "${ALPINE_BRANCH:=$(_live_branch)}"

_BOOTSTRAP_STASH=""

# _bootstrap_stash — Take what the disks phase has put on the target out of the way
#
# The target has to be empty for the bootstrap, and by then it holds the checkpoints,
# the config for --resume and the log. Deleted along with the rest, the log took the
# installer down: its directory was gone, and the next message could not be written.
_bootstrap_stash() {
    local stash
    stash=$(mktemp -d "${TMPDIR:-/tmp}/alpine-stash.XXXXXX") || die "Cannot create a temporary directory"
    _BOOTSTRAP_STASH="${stash}"
    if [[ "${CHECKPOINT_DIR}" == "${MOUNTPOINT}"/* ]]; then
        mkdir -p "${stash}/checkpoints"
        cp -a "${CHECKPOINT_DIR}/." "${stash}/checkpoints/" 2>/dev/null || true
        CHECKPOINT_DIR="${stash}/checkpoints"
        export CHECKPOINT_DIR
        checkpoint_drop_from bootstrap
    fi
    local var
    for var in LOG_FILE SKIPPED_LOG; do
        [[ "${!var:-}" == "${MOUNTPOINT}"/* ]] || continue
        cat "${!var}" > "${stash}/${var}" 2>/dev/null || true
        printf -v "${var}" '%s' "${stash}/${var}"
        export "${var?}"
    done
}

# _bootstrap_unstash — Put it back, and mount what the cleanup has unmounted
#
# The other subvolumes of a btrfs too: without them /home was written into @, where
# the empty @home hides it from the first boot on.
_bootstrap_unstash() {
    mount_filesystems
    # With /var/log on a subvolume of its own both logs are still there; the copy has it all
    if [[ -n "${_BOOTSTRAP_STASH:-}" ]]; then rm -f "${MOUNTPOINT}/var/log/alpine-installer.log" "${MOUNTPOINT}/var/log/alpine-installer-skipped.log"; fi
    if [[ -s "${SKIPPED_LOG:-}" && "${SKIPPED_LOG}" != "${MOUNTPOINT}"/* ]]; then
        mkdir -p "${MOUNTPOINT}/var/log"
        cat "${SKIPPED_LOG}" >> "${MOUNTPOINT}/var/log/alpine-installer-skipped.log" || true
    fi
    log_relocate_to_target
    checkpoint_migrate_to_target
    _save_config_to_target
    if [[ -n "${_BOOTSTRAP_STASH:-}" ]]; then rm -rf "${_BOOTSTRAP_STASH}"; _BOOTSTRAP_STASH=""; fi
}

# bootstrap_install — Install base Alpine Linux system using apk --root
bootstrap_install() {
    einfo "Installing Alpine Linux base system..."

    if [[ "${DRY_RUN}" == "1" ]]; then
        einfo "[DRY-RUN] Would bootstrap Alpine Linux to ${MOUNTPOINT}"
        return 0
    fi

    # If retrying after a failed attempt, clean up
    if [[ -d "${MOUNTPOINT}" ]] && [[ -n "$(ls -A "${MOUNTPOINT}" 2>/dev/null)" ]]; then
        ewarn "Target directory ${MOUNTPOINT} is not empty — cleaning up"
        _bootstrap_stash

        # Unmount ALL nested mounts (including ESP)
        local -a nested_mounts
        readarray -t nested_mounts < <(awk -v mp="${MOUNTPOINT}" \
            '$2 ~ "^"mp"/" {print $2}' \
            "${PROC_MOUNTS:-/proc/mounts}" 2>/dev/null | sort -r)
        local m
        for m in "${nested_mounts[@]}"; do
            [[ -z "${m}" ]] && continue
            umount -l "${m}" 2>/dev/null || true
        done

        # rm goes through whatever is still mounted: a shared ESP, @home
        if awk -v mp="${MOUNTPOINT}" '$2 ~ "^"mp"/" { found = 1 } END { exit !found }' "${PROC_MOUNTS:-/proc/mounts}" 2>/dev/null; then
            die "Something under ${MOUNTPOINT} cannot be unmounted — nothing was deleted. Reboot the live system and run --resume."
        fi

        # Remove ALL contents
        find "${MOUNTPOINT}" -mindepth 1 -maxdepth 1 \
            -exec rm -rf {} + 2>/dev/null || true
    fi

    # Back at once, not after the bootstrap: it needs the network more than any other
    # phase, and without this a failure left nothing for --resume to find
    _bootstrap_unstash

    # Set up apk repositories for the target system
    mkdir -p "${MOUNTPOINT}/etc/apk"
    cat > "${MOUNTPOINT}/etc/apk/repositories" << REPOEOF
${ALPINE_MIRROR}/${ALPINE_BRANCH}/main
${ALPINE_MIRROR}/${ALPINE_BRANCH}/community
REPOEOF

    # Copy host DNS for network access during bootstrap
    mkdir -p "${MOUNTPOINT}/etc"
    cp -L /etc/resolv.conf "${MOUNTPOINT}/etc/resolv.conf" 2>/dev/null || true

    # Initialize apk keys (needed for signature verification)
    mkdir -p "${MOUNTPOINT}/etc/apk/keys"
    cp -a /etc/apk/keys/* "${MOUNTPOINT}/etc/apk/keys/" 2>/dev/null || true

    # Bootstrap base system using apk --root
    # alpine-base provides OpenRC, busybox, apk-tools, musl, and core system
    try "Bootstrap Alpine Linux base system" \
        apk add --root "${MOUNTPOINT}" --initdb \
            --repositories-file="${MOUNTPOINT}/etc/apk/repositories" \
            alpine-base

    einfo "Base system installed to ${MOUNTPOINT}"
}

# apk_update — Update package database and upgrade
apk_update() {
    einfo "Updating package database..."

    try "Updating apk index" \
        chroot_exec "apk update"

    try "Upgrading packages" \
        chroot_exec "apk upgrade --available"

    # Essential tools for daily use
    einfo "Installing essential tools..."
    apk_install "Installing essential tools" \
        curl wget git build-base pkgconf

    einfo "Packages up to date"
}

# _restore_empty_configs — Put back configuration files that a power cut has emptied
#
# Cut off in the middle of a package, its files in /etc can be there with nothing
# inside. After --resume apk takes them for files changed by the user, keeps them and
# leaves the real ones next to them as .apk-new. An empty initramfs.conf was the end
# of the installation.
_restore_empty_configs() {
    local new old
    while IFS= read -r -d '' new; do
        old="${new%.apk-new}"
        if [[ -f "${old}" && ! -s "${old}" && -s "${new}" ]]; then
            ewarn "${old#"${MOUNTPOINT}"} was empty after an interrupted installation, restoring it"
            mv -f "${new}" "${old}"
        fi
    done < <(find "${MOUNTPOINT}/etc" -type f -name '*.apk-new' -print0 2>/dev/null)
}

# apk_install — Install packages via apk inside chroot
# Usage: apk_install "description" pkg1 pkg2 ...
apk_install() {
    local desc="$1"
    shift
    local -a pkgs=("$@")

    if [[ ${#pkgs[@]} -eq 0 ]]; then
        return 0
    fi

    try "${desc}" \
        chroot_exec "apk add ${pkgs[*]}"
    _restore_empty_configs
}

# apk_install_if_available — Install package only if it exists in repo
apk_install_if_available() {
    local pkg="$1"

    if chroot_exec "apk search -e ${pkg}" >> "${LOG_FILE}" 2>&1; then
        try "Installing ${pkg}" chroot_exec "apk add ${pkg}"
        _restore_empty_configs
    else
        ewarn "Package ${pkg} not found in repositories, skipping"
    fi
}

# enable_community_repo — Ensure community repository is enabled
enable_community_repo() {
    einfo "Ensuring community repository is enabled..."
    local repos="${MOUNTPOINT}/etc/apk/repositories"
    if ! grep -q "community" "${repos}" 2>/dev/null; then
        echo "${ALPINE_MIRROR}/${ALPINE_BRANCH}/community" >> "${repos}"
        try "Updating repos" chroot_exec "apk update"
    fi
}

# enable_testing_repo — Enable testing repository (for bleeding-edge packages)
enable_testing_repo() {
    einfo "Enabling testing repository..."
    local repos="${MOUNTPOINT}/etc/apk/repositories"
    if ! grep -q "testing" "${repos}" 2>/dev/null; then
        echo "${ALPINE_MIRROR}/edge/testing" >> "${repos}"
        try "Updating repos" chroot_exec "apk update"
    fi
}

# --- Peripheral install functions ---

# install_fingerprint_tools — Install fingerprint reader support
install_fingerprint_tools() {
    if [[ "${ENABLE_FINGERPRINT:-no}" != "yes" ]]; then
        return 0
    fi
    einfo "Installing fingerprint reader support..."
    apk_install "Installing fprintd" fprintd libfprint
    einfo "Fingerprint support installed"
}

# install_thunderbolt_tools — Install Thunderbolt device manager
install_thunderbolt_tools() {
    if [[ "${ENABLE_THUNDERBOLT:-no}" != "yes" ]]; then
        return 0
    fi
    einfo "Installing Thunderbolt support..."
    apk_install "Installing bolt" bolt
    einfo "Thunderbolt support installed"
}

# install_sensor_tools — Install IIO sensor proxy
install_sensor_tools() {
    if [[ "${ENABLE_SENSORS:-no}" != "yes" ]]; then
        return 0
    fi
    einfo "Installing IIO sensor support..."
    apk_install "Installing iio-sensor-proxy" iio-sensor-proxy
    einfo "IIO sensor support installed"
}

# install_wwan_tools — Install WWAN/LTE modem support
install_wwan_tools() {
    if [[ "${ENABLE_WWAN:-no}" != "yes" ]]; then
        return 0
    fi
    einfo "Installing WWAN/LTE support..."
    apk_install "Installing ModemManager" modemmanager libmbim libqmi
    einfo "WWAN/LTE support installed"
}
