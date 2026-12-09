#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Choose which SSV6051 driver LibreELEC loads at boot (runs on the box).
#
#   ssv-switch.sh ssvwrap    original iComm driver in a modern wrapper, 802.11n (ssvwrap.ko)
#   ssv-switch.sh vendor     802.11n vendor-derived driver                      (ssv6051.ko)
#   ssv-switch.sh fallback   802.11b/g mac80211 driver                          (ssv6xxx.ko)
#   ssv-switch.sh status
#
# All three modules claim the same SDIO ID (3030:3030), so only the selected one
# is placed in the kernel overlay's module directory. The choice is applied to
# every kernel version that has been staged under drivers/, so a module staged
# for a future LibreELEC release is picked up on the first boot after updating.
O=/storage/ssv-overlay
K=$(uname -r)
ALL="ssvwrap.ko ssv6051.ko ssv6xxx.ko"

case "$1" in
  ssvwrap)  want=ssvwrap.ko ;;
  vendor)   want=ssv6051.ko ;;
  fallback) want=ssv6xxx.ko ;;
  status)
    echo "running kernel : $K"
    echo "loaded driver  : $(lsmod | awk '$1 ~ /^(ssvwrap|ssv6051|ssv6xxx)$/ {print $1}')"
    echo "selected       : $(cat "$O/selected" 2>/dev/null || echo none)"
    for d in "$O"/drivers/*/; do
      [ -d "$d" ] || continue
      v=$(basename "$d")
      sel=$(ls "$O/lib/modules/$v/updates" 2>/dev/null | tr '\n' ' ')
      mark=""; [ "$v" = "$K" ] && mark=" (running)"
      echo "staged kernel  : $v$mark  boot driver: ${sel:-none}"
    done
    [ -d "$O/drivers/$K" ] || echo "WARNING: no module staged for the running kernel $K"
    exit 0 ;;
  *) echo "usage: $0 ssvwrap|vendor|fallback|status"; exit 1 ;;
esac

n=0
for d in "$O"/drivers/*/; do
  [ -d "$d" ] || continue
  v=$(basename "$d")
  if [ ! -f "$d/$want" ]; then echo "skipping $v: no $want staged"; continue; fi
  u=$O/lib/modules/$v/updates
  mkdir -p "$u"
  for m in $ALL; do rm -f "$u/$m"; done
  cp "$d/$want" "$u/"
  n=$((n+1))
done
[ $n -gt 0 ] || { echo "nothing staged under $O/drivers"; exit 1; }
echo "$1" > "$O/selected"
sync
echo "boot driver set to $want for $n kernel(s); reboot to apply"
