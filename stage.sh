#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Copy built SSV6051 modules, firmware and config to a LibreELEC box over SSH.
#
#   ./stage.sh <box-address> [--driver ssvwrap|vendor|fallback] [--dist DIR]
#
# Every kernel version found under dist/ is staged side by side, so you can
# build for the release you are about to install, stage it, and only then
# update: the new kernel finds its module on first boot.
#
# --driver   which driver to load at boot. Default: keep the box's current
#            choice, or "ssvwrap" on a first install.
#
# Needs key-based SSH access as root. Nothing is loaded or rebooted.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
DIST=$HERE/dist; DRIVER=""; HOST=""
while [ $# -gt 0 ]; do
  case "$1" in
    --driver) DRIVER=$2; shift 2 ;;
    --dist) DIST=$2; shift 2 ;;
    -h|--help) sed -n '3,16p' "$0"; exit 0 ;;
    -*) echo "unknown option $1" >&2; exit 1 ;;
    *) HOST=$1; shift ;;
  esac
done
[ -n "$HOST" ] || { echo "usage: $0 <box-address> [--driver ssvwrap|vendor|fallback] [--dist DIR]" >&2; exit 1; }
case "$HOST" in *@*) ;; *) HOST=root@$HOST ;; esac
case "$DRIVER" in ""|ssvwrap|vendor|fallback) ;; *) echo "--driver must be ssvwrap, vendor or fallback" >&2; exit 1 ;; esac
SSH="ssh -o BatchMode=yes -o ConnectTimeout=8 $HOST"

kvers=()
for d in "$DIST"/*/; do [ -f "$d/BUILDINFO" ] && kvers+=("$(basename "$d")"); done
[ ${#kvers[@]} -gt 0 ] || { echo "no builds found in $DIST (run build.sh first)" >&2; exit 1; }

# Assemble the tree exactly as it will sit under /storage.
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
O=$T/ssv-overlay
mkdir -p "$O/lib/firmware" "$T/.cache/kernel-overlays" "$T/.cache/iwd" \
         "$T/.config/iwd" "$T/.config/system.d/iwd.service.d"
for v in "${kvers[@]}"; do
  mkdir -p "$O/drivers/$v"
  cp "$DIST/$v"/*.ko "$DIST/$v/BUILDINFO" "$O/drivers/$v/"
done
cp -r "$DIST/firmware/." "$O/lib/firmware/"
cp "$HERE/box/ssv-switch.sh" "$O/"; chmod 755 "$O/ssv-switch.sh"
echo /storage/ssv-overlay > "$T/.cache/kernel-overlays/50-ssv6051.conf"
cp "$HERE/box/iwd-main.conf" "$T/.config/iwd/main.conf"
cp "$HERE/box/10-config-dir.conf" "$HERE/box/20-persist-state.conf" "$T/.config/system.d/iwd.service.d/"

RUNNING=$($SSH uname -r)
echo "box kernel: $RUNNING    staging: ${kvers[*]}"

# --no-same-owner/-o: files become root's; existing directories keep their modes.
tar -C "$T" --owner=0 --group=0 -cf - . | $SSH 'tar -C /storage -xof - && chmod 700 /storage/.cache/iwd && rm -f /storage/.cache/kernel-overlays/50-ssv6xxx.conf'

$SSH "D='$DRIVER'; [ -n \"\$D\" ] || D=\$(cat /storage/ssv-overlay/selected 2>/dev/null || echo ssvwrap); /storage/ssv-overlay/ssv-switch.sh \$D && systemctl daemon-reload && /storage/ssv-overlay/ssv-switch.sh status"

# If we staged a module for the kernel that is running right now, check that every
# symbol it needs exists there. This catches a config/ABI mismatch before a reboot does.
if [ -f "$DIST/$RUNNING/BUILDINFO" ]; then
  $SSH 'modprobe mac80211 2>/dev/null; awk "{print \$3}" /proc/kallsyms' | sort -u > "$T/kallsyms"
  bad=0
  for u in "$DIST/$RUNNING"/*.undef; do
    miss=$(comm -23 "$u" "$T/kallsyms")
    if [ -n "$miss" ]; then bad=1; echo "MISSING symbols for $(basename "${u%.undef}").ko:"; echo "$miss" | sed 's/^/    /'; fi
  done
  [ $bad -eq 0 ] && echo "symbol check against running kernel $RUNNING: OK" || { echo "symbol check FAILED"; exit 1; }
else
  echo "note: nothing staged for the running kernel $RUNNING (fine if you are pre-staging for an update)"
fi
echo "staged. Reboot the box to load a changed module."
