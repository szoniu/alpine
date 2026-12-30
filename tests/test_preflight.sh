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
# _net <ping> <https> <curl|wget> — 0 works, 1 does not; the last one is the only client there is
_net() {
    mkdir -p "${T}/bin-$3"; rm -f "${T}/asked"
    printf '#!/bin/sh\nexit %s\n' "$1" > "${T}/bin-$3/ping"
    printf '#!/bin/sh\necho "$*" > "%s"\nexit %s\n' "${T}/asked" "$2" > "${T}/bin-$3/$3"
    chmod +x "${T}/bin-$3/ping" "${T}/bin-$3/$3"
    local rc=0
    PATH="${T}/bin-$3" has_network || rc=1
    echo "${rc}"
}
echo "=== A network that drops ping ==="
assert_eq "ping works" 0 "$(_net 0 1 curl)"
assert_eq "ping dropped, curl gets through" 0 "$(_net 1 0 curl)"
assert_eq "…it was not left without a time limit" yes "$([[ "$(cat "${T}/asked")" == *--max-time*https://* ]] && echo yes || echo no)"
assert_eq "ping dropped, there is only wget" 0 "$(_net 1 0 wget)"
assert_eq "…with a time limit too" yes "$([[ "$(cat "${T}/asked")" == *"-T 5"*https://* ]] && echo yes || echo no)"
assert_eq "nothing works" 1 "$(_net 1 1 curl)"

echo "=== Tools for the chosen filesystem, before the disk is erased ==="
# _missing <filesystem> [busybox] — what is installed on a live system that has everything else
_missing() {
    ( command() { if [[ "$1" == -v && "$2" == @(mkfs.btrfs|mkfs.xfs|fsfreeze) ]]; then return 1; elif [[ "$1" == -v ]]; then return 0; fi; builtin command "$@"; }
      apk() { echo "$*"; }; _tool() { echo "from util-linux 2.42"; }
      if [[ "${2:-}" == busybox ]]; then _tool() { echo "unrecognized option: version"; return 1; }; fi
      blkid() { _tool; }; lsblk() { _tool; }; mount() { _tool; }; umount() { _tool; }
      LUKS_ENABLED=no MODE="${_mode:-install}" FILESYSTEM="$1" ensure_dependencies 2>/dev/null | grep '^add' || true )
}
shopt -s extglob
assert_eq "btrfs" yes "$([[ "$(_missing btrfs)" == *btrfs-progs* ]] && echo yes || echo no)"
assert_eq "xfs" yes "$([[ "$(_missing xfs)" == *xfsprogs* ]] && echo yes || echo no)"
assert_eq "…with fsfreeze, or an installation seconds old is only in its journal" yes "$([[ "$(_missing xfs)" == *util-linux-misc* ]] && echo yes || echo no)"
assert_eq "ext4: nothing to install" "" "$(_missing ext4)"
assert_eq "--resume: btrfs, the filesystem is not known yet" "add util-linux-misc btrfs-progs" "$(_mode=resume _missing "" | sed 's/--no-interactive //')"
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
