#!/usr/bin/env bash
# tests/test_boot_and_release.sh — what the installed system needs to start, and
# which release it is. All of it was found missing in a virtual machine.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/_harness.sh
source "${SCRIPT_DIR}/_harness.sh"

harness_init
source "${LIB_DIR}/bootstrap.sh"
source "${LIB_DIR}/system.sh"
source "${LIB_DIR}/bootloader.sh"
harness_mock
get_uuid() { [[ "$1" != /dev/vdz2 ]] || echo "luks-uuid"; }
mountpoint() { return 0; }

echo "=== Encrypted btrfs ==="
rec_reset
KERNEL_TYPE=lts FILESYSTEM=btrfs LUKS_ENABLED=yes LUKS_PARTITION=/dev/vdz2 PARTITION_SCHEME=auto bootloader_install
rec_has "the initramfs is told what to open and under which name" '^GRUB_CMDLINE_LINUX="cryptroot=UUID=luks-uuid cryptdm=cryptroot root=/dev/mapper/cryptroot noresume"$'
rec_has "…and which filesystem is inside" 'quiet modules=[^ ]*,btrfs rootfstype=btrfs'
rec_has "grub-install needs efibootmgr" 'APK: .*efibootmgr'
rec_has "the initramfs is for the installed kernel" 'mkinitfs -o /boot/initramfs-lts'
rec_not "…never for the running one" 'CHROOT: mkinitfs$'

echo "=== Without encryption ==="
rec_reset
KERNEL_TYPE=lts FILESYSTEM=xfs LUKS_ENABLED=no PARTITION_SCHEME=auto bootloader_install
rec_has "xfs is named too" 'modules=[^ ]*,xfs rootfstype=xfs'
rec_not "nothing about a container" 'cryptroot'

echo "=== No UUID: stop, do not install something that cannot start ==="
rec_reset
( LUKS_ENABLED=yes LUKS_PARTITION=/dev/vdz9 FILESYSTEM=ext4 bootloader_install ) || true
rec_has "it says so" 'DIE: No UUID on the encrypted partition /dev/vdz9'

harness_mock
echo "=== The firmware entry points to this partition ==="
SYSFS="${MOUNTPOINT}/sys"; mkdir -p "${SYSFS}/class/block/vdz1"; echo 1 > "${SYSFS}/class/block/vdz1/partition"
blkid() { echo "new-uuid"; }; whole_disk_of() { echo /dev/vdz; }
_entry() { # <what efibootmgr -v prints>
    local ENTRIES="$1"; rec_reset
    chroot_exec() { if [[ "$1" == "efibootmgr -v" ]]; then echo "${ENTRIES}"; else printf 'CHROOT: %s\n' "$*" >> "${REC}"; fi; }
    ESP_PARTITION=/dev/vdz1 _ensure_efi_entry
}
_entry 'Boot0002* alpine HD(1,GPT,old-uuid,0x800,0x100000)/\EFI\alpine\grubx64.efi'
rec_has "left by an earlier installation: one more is added" "efibootmgr -q -c -d '/dev/vdz' -p 1 -L alpine -l '.EFI.alpine.grubx64.efi'"
rec_not "…and nothing is deleted" 'efibootmgr.* -B'
_entry 'Boot0002* alpine HD(1,GPT,NEW-UUID,0x800,0x100000)/\EFI\alpine\grubx64.efi'
rec_not "it is there: nothing to do" 'efibootmgr'
_entry 'Boot0002* debian HD(1,GPT,new-uuid,0x800,0x100000)/\EFI\debian\shimx64.efi'
rec_has "another system on the same ESP is not ours" 'efibootmgr -q -c'

harness_mock
echo "=== Timezone: the live ISO has no tzdata ==="
rec_reset
mkdir -p "${MOUNTPOINT}/usr/share/zoneinfo/Mars"; : > "${MOUNTPOINT}/usr/share/zoneinfo/Mars/Base"
TIMEZONE=Mars/Base system_set_timezone
rec_has "found on the target" 'ln -sf /usr/share/zoneinfo/Mars/Base /etc/localtime'
rec_reset
TIMEZONE=Mars/Moon system_set_timezone
rec_has "not there: UTC" 'ln -sf /usr/share/zoneinfo/UTC /etc/localtime'

echo "=== Console keymap ==="
for k in us pl gb; do mkdir -p "${MOUNTPOINT}/usr/share/bkeymaps/${k}"; echo "map ${k}" > "${MOUNTPOINT}/usr/share/bkeymaps/${k}/${k}.bmap.gz"; done
_keymap() {
    local KEYMAP="$1" file; rm -rf "${MOUNTPOINT}/etc/keymap"; rec_reset
    DRY_RUN=0 system_set_keymap
    file=$(sed -n 's/^KEYMAP=//p' "${MOUNTPOINT}/etc/conf.d/loadkmap"); cat "${MOUNTPOINT}${file}" 2>/dev/null
}
assert_eq "loadkmap gets the path of a file that is there" "map pl" "$(_keymap pl)"
assert_eq "uk is gb" "map gb" "$(_keymap uk)"
rec_has "…also for the desktop" 'XkbLayout" "gb"'
assert_eq "not known: us" "map us" "$(_keymap xx)"
rec_has "…but the desktop may know it" 'XkbLayout" "xx"'

echo "=== The release of the live system ==="
f="${MOUNTPOINT}/release"
echo "3.25.1" > "${f}"; assert_eq "a release" "v3.25" "$(_live_branch "${f}")"
echo "3.26.0_alpha20270101" > "${f}"; assert_eq "edge: the newest release" "latest-stable" "$(_live_branch "${f}")"
assert_eq "another distribution: the newest release" "latest-stable" "$(_live_branch "${f}-none")"

harness_report
