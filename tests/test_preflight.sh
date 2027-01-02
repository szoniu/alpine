#!/usr/bin/env bash
# tests/test_preflight.sh — is there a network, also when it drops ping
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
export _ALPINE_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" DATA_DIR="${SCRIPT_DIR}/data" LOG_FILE="${T}/log" DRY_RUN=0
: > "${LOG_FILE}"
source "${LIB_DIR}/constants.sh"; source "${LIB_DIR}/logging.sh"; source "${LIB_DIR}/utils.sh"

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}

echo "=== Tools for the chosen filesystem, before the disk is erased ==="
# _missing <filesystem> [busybox] — what is installed on a live system that has everything else
_missing() {
    ( command() { if [[ "$1" == -v && -n "${GONE:-}" && "$2" == "${GONE}" ]]; then return 1; elif [[ "$1" == -v && "$2" == @(mkfs.btrfs|mkfs.xfs|fsfreeze|resize2fs|ntfsresize) ]]; then return 1; elif [[ "$1" == -v ]]; then return 0; fi; builtin command "$@"; }
      apk() { echo "$*"; }; _tool() { echo "from util-linux 2.42"; }
      if [[ "${2:-}" == busybox ]]; then _tool() { echo "unrecognized option: version"; return 1; }; fi
      blkid() { if [[ $# -eq 0 ]]; then echo "/dev/x2: UUID=\"1\" TYPE=\"${ON_DISK:-swap}\""; else _tool; fi; }; lsblk() { _tool; }; mount() { _tool; }; umount() { _tool; }
      LUKS_ENABLED=no MODE="${_mode:-install}" FILESYSTEM="$1" ensure_dependencies 2>/dev/null | grep '^add' || true )
}
shopt -s extglob
assert_eq "btrfs" yes "$([[ "$(_missing btrfs)" == *btrfs-progs* ]] && echo yes || echo no)"
assert_eq "xfs" yes "$([[ "$(_missing xfs)" == *xfsprogs* ]] && echo yes || echo no)"
assert_eq "…with fsfreeze, or an installation seconds old is only in its journal" yes "$([[ "$(_missing xfs)" == *util-linux-misc* ]] && echo yes || echo no)"
assert_eq "ext4: nothing to install" "" "$(_missing ext4)"
assert_eq "--resume: btrfs, the filesystem is not known yet" "add util-linux-misc btrfs-progs" "$(_mode=resume _missing "" | sed 's/--no-interactive //')"
# Without btrfs(8) the list of subvolumes cannot be read, and a disk with photos was "unreadable"
assert_eq "the wizard, a btrfs on some disk: what it takes to look into it" "add btrfs-progs" "$(_mode=full ON_DISK=btrfs _missing "" | sed 's/--no-interactive //')"
assert_eq "…the same with the filesystem chosen already: the neighbours are looked at all the same" "add btrfs-progs" "$(ON_DISK=btrfs _missing ext4 | sed 's/--no-interactive //')"
assert_eq "…no btrfs anywhere: nothing" "" "$(_mode=full ON_DISK=xfs _missing "")"
# The live medium has none of them: the wizard left such a partition out without a word, and
# --install with a file stopped at "command not found"
_add() { sed 's/--no-interactive //'; }
assert_eq "the wizard, ext4 on some disk: what it takes to shrink it" "add e2fsprogs-extra" "$(_mode=full ON_DISK=ext4 _missing "" | _add)"
assert_eq "…NTFS" "add ntfs-3g-progs" "$(_mode=full ON_DISK=ntfs _missing "" | _add)"
assert_eq "…neither: nothing" "" "$(_mode=full _missing "" | _add)"
assert_eq "…the wizard is over and nothing is to be shrunk: an NTFS stick stops nothing" "" "$(PARTITION_SCHEME=auto _mode=full ON_DISK=ntfs _missing "" | _add)"
assert_eq "a file that says what to shrink" "add e2fsprogs-extra" "$(SHRINK_PARTITION=/dev/x2 SHRINK_PARTITION_FSTYPE=ext4 _missing ext4 | _add)"
assert_eq "…NTFS" "add ntfs-3g-progs" "$(SHRINK_PARTITION=/dev/x2 SHRINK_PARTITION_FSTYPE=ntfs _missing ext4 | _add)"
assert_eq "…btrfs" "add btrfs-progs" "$(SHRINK_PARTITION=/dev/x2 SHRINK_PARTITION_FSTYPE=btrfs _missing ext4 | _add)"
assert_eq "…nothing to shrink: nothing" "" "$(ON_DISK=ext4 _missing ext4 | _add)"
# With anything on the disk in use (an open LUKS container, a mounted EFI partition) the kernel refuses the new
# table as a whole, and only partx adds the partition. The medium has none: "New partition did not appear".
assert_eq "partx, always" "add partx" "$(GONE=partx _missing ext4 | _add)"
assert_eq "busybox: the real tools, although it has them all" "add blkid lsblk mount umount" "$(_missing ext4 busybox)"
_resume_tools() (
    command() { [[ "$1" != -v || "$2" != cryptsetup ]] || return 1; [[ "$1" == -v ]] || builtin command "$@"; }
    lsblk() { echo "unrecognized option"; return 1; }; blkid() { echo util-linux; }; mount() { echo util-linux; }; umount() { echo util-linux; }
    apk() { echo "$*"; }
    LUKS_ENABLED=no MODE=resume ensure_dependencies 2>/dev/null | grep '^add' || true
)
assert_eq "--resume: cryptsetup, although nothing can see the container yet" "add lsblk cryptsetup" "$(_resume_tools)"
source "${SCRIPT_DIR}/lib/dialog.sh"; source "${SCRIPT_DIR}/tui/welcome.sh"
_welcome() ( # <DRY_RUN> — what has been done when the first screen is over
    dialog_msgbox() { :; }; dialog_yesno() { :; }; dialog_infobox() { :; }; is_root() { return 0; }; is_efi() { return 0; }
    is_supported_arch() { return 0; }; has_network() { return 0; }; ensure_dependencies() { echo installed >&3; }
    DRY_RUN="$1" DIALOG_CMD=gum screen_welcome 3>&1 > /dev/null 2>&1 || true
)
assert_eq "the wizard has them before it looks for disks" "installed" "$(_welcome 0)"
assert_eq "…but a dry run installs nothing" "" "$(_welcome 1)"

echo "=== The clock ==="
# _clock <what the program does> [the only program there is] — preflight in --non-interactive, where try ends the installation
_clock() {
    local tool="${2:-ntpdate}" bin="${T}/clock-bin"
    rm -rf "${bin}"; mkdir -p "${bin}"; : > "${T}/clock"
    printf '#!/bin/sh\n[ "$1" != --help ] || { echo "%s"; exit 1; }\necho "%s:$(printf " [%%s]" "$@")" >> "%s"\n%s\n' "${3:-}" "${tool}" "${T}/clock" "$1" > "${bin}/${tool}"; chmod +x "${bin}/${tool}"
    ( eval "$(sed -n '/^preflight_checks() {/,/^}/p' "${SCRIPT_DIR}/install.sh")"
      is_root() { :; }; is_efi() { :; }; ensure_dns() { :; }; has_network() { :; }; ensure_dependencies() { :; }; pgrep() { return 1; }
      command() { if [[ "$1" == -v && " ntpdate sntp chronyd ntpd " == *" $2 "* ]]; then [[ "$2" == "${tool}" ]]; else builtin command "$@"; fi; }
      PATH="${bin}:${PATH}"; NON_INTERACTIVE=1; CLOCK_TIMEOUT=1; preflight_checks; echo WENT-ON ) > "${T}/clock-said" 2>&1 || true
    echo "$(cat "${T}/clock") $(grep -o 'WENT-ON\|could not be set\|Clock set' "${T}/clock-said" | paste -sd' ' - || true)"
}
assert_eq "set, not from port 123, which many networks block" "ntpdate: [-u] [pool.ntp.org] Clock set WENT-ON" "$(_clock true)"
assert_eq "it cannot be set: said, but no reason to stop" "ntpdate: [-u] [pool.ntp.org] could not be set WENT-ON" "$(_clock false)"
assert_eq "…nor with ntpd" "ntpd: [-gq] could not be set WENT-ON" "$(_clock false ntpd)"
assert_eq "chrony waits for its server for ever: not here" "chronyd: [-q] [pool pool.ntp.org iburst] could not be set WENT-ON" "$(_clock "exec sleep 5" chronyd)"
assert_eq "ntpd of busybox: takes the server from the command line, and says how it went only in the foreground" \
    "ntpd: [-n] [-q] [-p] [pool.ntp.org] Clock set WENT-ON" "$(_clock true ntpd "BusyBox v1.37.0 multi-call binary.")"

echo "=== Filesystems busybox mount would not find ==="
modprobe() { echo "${!#}" >> "${T}/loaded"; return 1; }
is_root() { return 0; }
load_filesystem_modules
assert_eq "all that can be scanned or installed on, also when one is missing" "btrfs ext4 xfs f2fs vfat ntfs3" "$(paste -sd' ' "${T}/loaded")"
assert_eq "before anything is scanned or mounted" yes "$(awk '/^    load_filesystem_modules$/ {m=NR} /^    case "\$\{MODE\}" in/ {c=NR} END {print (m && m<c) ? "yes" : "no"}' "${SCRIPT_DIR}/install.sh")"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
