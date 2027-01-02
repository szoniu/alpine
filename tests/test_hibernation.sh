#!/usr/bin/env bash
# tests/test_hibernation.sh — A hibernated system comes back, or the desktop does not offer it
#
# The initramfs looks for a saved session only where resume= points. Without it the memory
# is saved, the computer starts from zero, and the unsaved work is gone.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/_harness.sh
source "${SCRIPT_DIR}/_harness.sh"

harness_init
source "${LIB_DIR}/system.sh"
source "${LIB_DIR}/bootloader.sh"
harness_mock
# /dev/vdz3 is our swap, /dev/vdz9 a partition nobody can find at the start
get_uuid() { case "$1" in /dev/vdz2) echo luks-uuid ;; /dev/vdz3) echo swap-uuid ;; *) return 1 ;; esac; }
mountpoint() { return 0; }

# _install <SWAP_TYPE> <SWAP_PARTITION> [LUKS_ENABLED] — GRUB_CMDLINE_LINUX of the installed system
_install() {
    rec_reset
    SWAP_TYPE="$1" SWAP_PARTITION="$2" LUKS_ENABLED="${3:-no}" LUKS_PARTITION=/dev/vdz2 \
        KERNEL_TYPE=lts FILESYSTEM=ext4 PARTITION_SCHEME=auto bootloader_install > /dev/null 2>&1
    sed -nE "s/^.*GRUB_CMDLINE_LINUX=\"([^\"]*)\".*/\1/p" "${REC}" | paste -sd'|'
}

echo "=== Where the start looks for a saved session ==="
assert_eq "a swap partition of our own: there" "resume=UUID=swap-uuid" "$(_install partition /dev/vdz3)"
# swapon of busybox leaves a saved session on the disk when a start has passed it over. The next
# one would wake up on a disk that has changed since. The one of util-linux drops it.
rec_has "…and an old session that a start has passed over is dropped" '^APK: .*util-linux-misc'

echo "=== Nowhere: elogind reads noresume, and nobody offers hibernation ==="
assert_eq "zram" "noresume" "$(_install zram "")"
rec_not "…and nothing more is installed for it" 'util-linux-misc'
assert_eq "no swap" "noresume" "$(_install none "")"
assert_eq "a partition nobody can find at the start" "noresume" "$(_install partition /dev/vdz9)"
assert_eq "a partition left from an earlier choice, zram now" "noresume" "$(_install zram /dev/vdz3)"
# The saved memory has the key to the encrypted disk in it, and this partition is open
assert_eq "an open swap partition next to an encrypted system, which still opens" \
    "cryptroot=UUID=luks-uuid cryptdm=cryptroot root=/dev/mapper/cryptroot noresume" "$(_install partition /dev/vdz3 yes)"

harness_report
