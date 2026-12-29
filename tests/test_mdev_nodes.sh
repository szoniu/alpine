#!/usr/bin/env bash
# tests/test_mdev_nodes.sh — partitions stay in /dev on a live system with mdev
#
# partprobe here does what it does on the Alpine ISO: the mdev started for the
# "remove" event is slower than the rest and takes the node away in the end.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT
export _ALPINE_INSTALLER=1 LIB_DIR="${SCRIPT_DIR}/lib" DATA_DIR="${SCRIPT_DIR}/data" LOG_FILE="${T}/log" DRY_RUN=0
export NODE="${T}/vdz2" CALLS="${T}/calls" TARGET_DISK="${T}/vdz"
: > "${LOG_FILE}"
source "${LIB_DIR}/constants.sh"; source "${LIB_DIR}/logging.sh"; source "${LIB_DIR}/utils.sh"; source "${LIB_DIR}/disk.sh"

PASS=0
FAIL=0
assert_eq() {
    if [[ "$2" == "$3" ]]; then echo "  PASS: $1"; (( PASS++ )) || true
    else echo "  FAIL: $1 — expected '$2', got '$3'"; (( FAIL++ )) || true; fi
}
if ! command -v pgrep &>/dev/null; then echo "SKIP: no pgrep"; exit 0; fi
mkdir "${T}/bin" "${T}/udev"
for t in bash sh sleep rm touch pgrep; do ln -s "$(command -v "${t}")" "${T}/bin/${t}"; done
cat > "${T}/bin/mdev" <<'MDEV'
#!/bin/sh
echo "$*" >> "${CALLS}"
if [ "$1" = -s ]; then touch "${NODE}"; else sleep 1; rm -f "${NODE}"; fi
MDEV
printf '#!/bin/sh\ntouch "${NODE}"\nmdev remove > /dev/null 2>&1 &\n' > "${T}/bin/partprobe"
printf '#!/bin/sh\ntouch "${NODE}"\n' > "${T}/udev/partprobe"
printf '#!/bin/sh\nexit 0\n' > "${T}/udev/udevadm"
chmod +x "${T}/bin/mdev" "${T}/bin/partprobe" "${T}/udev/partprobe" "${T}/udev/udevadm"

echo "=== mdev, events in no order ==="
PATH="${T}/bin" _reread_partition_table
sleep 1.5
assert_eq "the partition is there, also after the last event" yes "$([[ -e "${NODE}" ]] && echo yes || echo no)"

echo "=== udev ==="
: > "${CALLS}"
PATH="${T}/udev:${T}/bin" _reread_partition_table
assert_eq "mdev is left alone" "" "$(cat "${CALLS}")"

echo ""
echo "=== Results ==="
echo "Passed: ${PASS}"
echo "Failed: ${FAIL}"
[[ ${FAIL} -eq 0 ]]
