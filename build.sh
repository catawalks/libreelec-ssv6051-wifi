#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Build the SSV6051 Wi-Fi kernel modules for a given LibreELEC release.
#
#   ./build.sh <libreelec-ref> [--config FILE]
#
#   <libreelec-ref>  LibreELEC.tv tag or commit, e.g. 12.2.1
#   --config FILE    use this kernel config instead of the one in the LibreELEC
#                    tree (e.g. /proc/config.gz copied off the running box)
#
# Environment:
#   WORK     scratch directory for sources and kernel trees  (default ~/x96-ssv-work)
#   OUT      where built modules go                          (default ./dist)
#   PROJECT  LibreELEC project                               (default Amlogic)
#   DEVICE   LibreELEC device                                (default AMLGX)
#   JOBS     parallel make jobs                              (default: nproc)
#   CROSS_COMPILE  toolchain prefix                          (default aarch64-linux-gnu-)
#
# Result: $OUT/<kernel release>/{ssvwrap.ko,ssv6051.ko,ssv6xxx.ko,BUILDINFO} and $OUT/firmware/.
# ssvwrap.ko has iComm's firmware embedded: build it for your own box, do not
# redistribute it.
# Runs on any x86-64 Linux (including WSL 2) with an aarch64 cross toolchain.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
WORK=${WORK:-$HOME/x96-ssv-work}
OUT=${OUT:-$HERE/dist}
PROJECT=${PROJECT:-Amlogic}
DEVICE=${DEVICE:-AMLGX}
JOBS=${JOBS:-$(nproc)}
LE_URL=https://github.com/LibreELEC/LibreELEC.tv.git

# Driver sources, pinned.
VENDOR_URL="https://github.com/rayhanorigin/SV6051-SV6051P-WiFi-driver-for-Amlogic-S905W-X96-Mini-with-DKMS-support..git"
VENDOR_REV=e3469b9f8f876ec0c14cb08819f4220a45969d62
REWRITE_URL=https://github.com/eloirotava/ssv6xxx.git
REWRITE_REV=6f740973a6513b10b2a15fc527d0d5e80772dbd7
SSVWRAP_URL=https://github.com/eloirotava/ssvwrap.git
SSVWRAP_REV=8d09295ac2da9beeaca2fdd7561a453367ea7394

export ARCH=arm64 CROSS_COMPILE=${CROSS_COMPILE:-aarch64-linux-gnu-}

die() { echo "ERROR: $*" >&2; exit 1; }
say() { echo; echo "==> $*"; }

REF=""; USER_CONFIG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --config) USER_CONFIG=$(readlink -f "$2"); shift 2 ;;
    -h|--help) sed -n '3,23p' "$0"; exit 0 ;;
    -*) die "unknown option $1" ;;
    *) REF=$1; shift ;;
  esac
done
[ -n "$REF" ] || die "usage: $0 <libreelec-ref> [--config FILE]"
[ -z "$USER_CONFIG" ] || [ -f "$USER_CONFIG" ] || die "config file not found: $USER_CONFIG"

for t in ${CROSS_COMPILE}gcc make bc bison flex git wget patch sha256sum zstd; do
  command -v $t >/dev/null || die "missing '$t'. On Debian/Ubuntu:
  sudo apt-get install build-essential gcc-aarch64-linux-gnu bc bison flex libssl-dev libelf-dev git wget xz-utils patch zstd"
done

mkdir -p "$WORK/dl" "$WORK/src" "$OUT"

# fetch_rev <dir> <url> <rev>: shallow checkout of one exact revision
fetch_rev() {
  local dir=$1 url=$2 rev=$3
  if [ ! -d "$dir/.git" ]; then
    mkdir -p "$dir"; git -C "$dir" init -q; git -C "$dir" remote add origin "$url"
  fi
  git -C "$dir" fetch -q --depth 1 origin "$rev"
  git -C "$dir" checkout -q -f FETCH_HEAD
}

# ---------------------------------------------------------------- LibreELEC tree
say "LibreELEC tree at '$REF'"
LE=$WORK/LibreELEC.tv
fetch_rev "$LE" "$LE_URL" "$REF"
LE_SHA=$(git -C "$LE" rev-parse HEAD)
echo "commit $LE_SHA"

if [ ! -d "$LE/projects/$PROJECT/devices/$DEVICE" ]; then
  die "device '$DEVICE' does not exist in $PROJECT at '$REF'. Available: $(ls "$LE/projects/$PROJECT/devices" 2>/dev/null | tr '\n' ' ')
  (LibreELEC 13 merged AMLGX into 'Amlogic': run with DEVICE=Amlogic)"
fi

# Which kernel flavour does this project/device use?
LINUX=""
for f in "$LE/projects/$PROJECT/options" "$LE/projects/$PROJECT/devices/$DEVICE/options"; do
  [ -f "$f" ] || continue
  v=$(sed -n 's/^[[:space:]]*LINUX="\([^"]*\)".*/\1/p' "$f" | tail -1)
  [ -n "$v" ] && LINUX=$v
done
[ -n "$LINUX" ] || die "could not determine LINUX= for $PROJECT/$DEVICE"

# Evaluate the kernel version table from packages/linux/package.mk.
PKG_NAME=linux PKG_VERSION="" PKG_SHA256="" PKG_URL="" PKG_PATCH_DIRS="" PKG_SOURCE_NAME=""
eval "$(sed -n '/^case "\?\${\?LINUX}\?"\? in/,/^esac/p' "$LE/packages/linux/package.mk")"
[ -n "$PKG_VERSION" ] && [ -n "$PKG_URL" ] || die "could not parse kernel version from package.mk"
echo "kernel flavour '$LINUX': $PKG_VERSION"
echo "source $PKG_URL"

# LibreELEC builds its kernel with its own GCC. Modules from a different major
# version usually load fine, but compiler-dependent config options can differ.
LE_GCC=$(sed -n 's/^PKG_VERSION="\([0-9]*\)\..*/\1/p' "$LE/packages/lang/gcc/package.mk" | head -1)
MY_GCC=$(${CROSS_COMPILE}gcc -dumpversion | cut -d. -f1)
if [ -n "$LE_GCC" ] && [ "$LE_GCC" != "$MY_GCC" ]; then
  echo "WARNING: LibreELEC '$REF' uses GCC $LE_GCC, this build uses GCC $MY_GCC (${CROSS_COMPILE}gcc)."
  echo "         Set CROSS_COMPILE to a GCC $LE_GCC cross compiler for a closer match, and after"
  echo "         updating, rebuild with --config from the box (see README) and re-stage."
fi

# ---------------------------------------------------------------- kernel tree
case "$PKG_URL" in *.tar.xz) EXT=tar.xz ;; *.tar.gz) EXT=tar.gz ;; *) die "unexpected kernel archive type: $PKG_URL" ;; esac
TARBALL=$WORK/dl/linux-$PKG_VERSION.$EXT
if [ ! -f "$TARBALL" ]; then
  say "Downloading kernel source"
  wget -q --show-progress -O "$TARBALL.part" "$PKG_URL" && mv "$TARBALL.part" "$TARBALL"
fi
if [ -n "$PKG_SHA256" ]; then
  echo "$PKG_SHA256  $TARBALL" | sha256sum -c - >/dev/null || die "kernel tarball checksum mismatch"
fi

CFG_TAG=repo; [ -n "$USER_CONFIG" ] && CFG_TAG=user-$(sha256sum "$USER_CONFIG" | cut -c1-8)
K=$WORK/linux-${PKG_VERSION:0:16}-${LE_SHA:0:10}-$CFG_TAG
if [ ! -f "$K/.x96-prepared" ]; then
  say "Preparing kernel tree $K"
  rm -rf "$K"; mkdir -p "$K"
  tar -xf "$TARBALL" -C "$K" --strip-components=1

  # Same patch directories LibreELEC's build system applies.
  dirs=()
  for d in $PKG_PATCH_DIRS; do dirs+=("$LE/packages/linux/patches/$d"); done
  dirs+=("$LE/packages/linux/patches/$PKG_VERSION" "$LE/packages/linux/patches/$LINUX")
  for base in "$LE/projects/$PROJECT/patches/linux" "$LE/projects/$PROJECT/devices/$DEVICE/patches/linux"; do
    dirs+=("$base" "$base/$PKG_VERSION" "$base/$LINUX")
  done
  n=0
  for d in "${dirs[@]}"; do
    [ -d "$d" ] || continue
    for p in "$d"/*.patch; do
      [ -f "$p" ] || continue
      patch -d "$K" -p1 -N -s -i "$p" >/dev/null || die "kernel patch failed: $p"
      n=$((n+1))
    done
  done
  echo "applied $n LibreELEC kernel patches"

  if [ -n "$USER_CONFIG" ]; then
    case "$USER_CONFIG" in *.gz) gzip -dc "$USER_CONFIG" > "$K/.config" ;; *) cp "$USER_CONFIG" "$K/.config" ;; esac
    echo "config: $USER_CONFIG"
  else
    # Same lookup order as kernel_config_path() in LibreELEC's config/functions.
    cn=linux.aarch64.conf; CFG=""
    for c in "$LE/projects/$PROJECT/devices/$DEVICE/linux/$PKG_VERSION/$cn" \
             "$LE/projects/$PROJECT/devices/$DEVICE/linux/$LINUX/$cn" \
             "$LE/projects/$PROJECT/devices/$DEVICE/linux/$cn" \
             "$LE/projects/$PROJECT/linux/$PKG_VERSION/$cn" \
             "$LE/projects/$PROJECT/linux/$LINUX/$cn" \
             "$LE/projects/$PROJECT/linux/$cn" \
             "$LE/packages/linux/config/$PKG_VERSION/$cn" \
             "$LE/packages/linux/config/$LINUX/$cn" \
             "$LE/packages/linux/config/$cn"; do
      [ -f "$c" ] && { CFG=$c; break; }
    done
    [ -n "$CFG" ] || die "no kernel config found in the LibreELEC tree"
    cp "$CFG" "$K/.config"
    echo "config: ${CFG#$LE/}"
  fi
  make -s -C "$K" olddefconfig
  make -s -C "$K" -j"$JOBS" modules_prepare
  touch "$K/.x96-prepared"
fi
KREL=$(make -s -C "$K" kernelrelease)
say "Kernel release: $KREL"

grep -q '^CONFIG_MODVERSIONS=y' "$K/.config" && \
  die "this kernel uses CONFIG_MODVERSIONS; a full kernel build (Module.symvers) would be needed"
grep -q '^CONFIG_MODULE_SIG_FORCE=y' "$K/.config" && \
  die "this kernel enforces module signatures; unsigned modules cannot be loaded"

# ---------------------------------------------------------------- drivers
# mac80211's config()/set_rts_threshold() gained an "int radio_idx" argument in 6.17.
# The driver sources target the new API; strip the argument for older kernels.
needs_radio_idx_backport() { ! grep -q 'int radio_idx, u32 changed' "$K/include/net/mac80211.h"; }

build_module() { # <dir> <extra make args...>
  local dir=$1; shift
  make -C "$K" M="$dir" KBUILD_MODPOST_WARN=1 -j"$JOBS" "$@" modules >"$dir/build.log" 2>&1 \
    || { grep -E 'error' -A5 "$dir/build.log" | head -60; die "build failed, full log: $dir/build.log"; }
}

D=$OUT/$KREL; rm -rf "$D"; mkdir -p "$D" "$OUT/firmware/ssv"
B=$WORK/build-$KREL; rm -rf "$B"; mkdir -p "$B"

say "Building ssv6xxx (802.11b/g mac80211 driver)"
fetch_rev "$WORK/src/ssv6xxx" "$REWRITE_URL" "$REWRITE_REV"
cp -r "$WORK/src/ssv6xxx" "$B/ssv6xxx"; rm -rf "$B/ssv6xxx/.git"
if needs_radio_idx_backport; then
  sed -i 's/(struct ieee80211_hw \*hw, int radio_idx, u32 /(struct ieee80211_hw *hw, u32 /' \
    "$B/ssv6xxx/ssv6051/mac.c" "$B/ssv6xxx/ssv6256/mac.c"
  echo "applied radio_idx backport"
fi
build_module "$B/ssv6xxx" CONFIG_SSV6XXX=m
cp "$B/ssv6xxx/ssv6xxx.ko" "$D/"
cp "$B/ssv6xxx/ssv6051/ssv6051-sw.bin" "$OUT/firmware/ssv/ssv6051-sw.bin"

say "Building ssv6051 (802.11n vendor-derived driver)"
fetch_rev "$WORK/src/ssv6051-vendor" "$VENDOR_URL" "$VENDOR_REV"
mkdir -p "$B/vendor-x"
tar -xzf "$WORK/src/ssv6051-vendor/ssv6051-dkms-master-backup.tar.gz" -C "$B/vendor-x"
mv "$B/vendor-x/ssv6051-1.0" "$B/ssv6051"; rm -rf "$B/vendor-x"
# the upstream archive ships stale build products
find "$B/ssv6051" \( -name '*.o' -o -name '*.ko' -o -name '.*.cmd' -o -name '*.mod' -o -name '*.mod.c' \
  -o -name 'modules.order' -o -name 'Module.symvers' \) -delete
if needs_radio_idx_backport; then
  sed -i 's/ssv6200_config(struct ieee80211_hw \*hw, int radio_idx, u32 /ssv6200_config(struct ieee80211_hw *hw, u32 /' \
    "$B/ssv6051/smac/dev.c"
  echo "applied radio_idx backport"
fi
# Kernel 7.x no longer provides strncpy(). The four calls copy NUL-terminated paths
# into a zeroed struct, so strscpy() (available since 4.3) is a drop-in replacement.
sed -i -e 's/\bstrncpy(/strscpy(/' -e 's/sizeof(\(sh->cfg\.[a-z_]*\)) - 1)/sizeof(\1))/' \
  "$B/ssv6051/smac/init.c"
grep -q 'strncpy' -r "$B/ssv6051" --include=*.c && die "unexpected strncpy() left in the vendor driver"
build_module "$B/ssv6051"
cp "$B/ssv6051/ssv6051.ko" "$D/"
# The vendor driver uses the same firmware image, looked up as /lib/firmware/ssv6051-sw.bin,
# and reads its settings from /lib/firmware/ssv6051-wifi.cfg. Adapt the config for LibreELEC:
# no Android firmware path (use the kernel firmware loader), MAC fallback file under /storage.
cp "$OUT/firmware/ssv/ssv6051-sw.bin" "$OUT/firmware/ssv6051-sw.bin"
sed -e 's|^firmware_path = .*|#firmware_path = (unset: ssv6051-sw.bin is loaded through the kernel firmware loader)|' \
    -e 's|^mac_output_path = .*|mac_output_path = /storage/.cache/ssv6051-wifimac|' \
    "$B/ssv6051/firmware/ssv6051-wifi.cfg" > "$OUT/firmware/ssv6051-wifi.cfg"

say "Building ssvwrap (802.11n, original iComm driver in a modern-kernel wrapper)"
fetch_rev "$WORK/src/ssvwrap" "$SSVWRAP_URL" "$SSVWRAP_REV"
cp -r "$WORK/src/ssvwrap" "$B/ssvwrap"; rm -rf "$B/ssvwrap/.git" "$B/ssvwrap/out"
if needs_radio_idx_backport; then
  sed -i 's/(struct ieee80211_hw \*hw, int radio_idx, u32 /(struct ieee80211_hw *hw, u32 /' \
    "$B/ssvwrap/w51/compat/compat.c" "$B/ssvwrap/w65/compat/compat.c"
  echo "applied radio_idx backport"
fi
# ssvwrap starts the vendor driver from a kernel worker thread. On LibreELEC those
# threads still see the initramfs root, where /storage and /lib/firmware do not
# exist, so reading the firmware and .cfg from files fails (filp_open, probe -12).
# Embed them in the module instead (EMBUTIR=1); same LibreELEC .cfg changes as above.
FW=$B/ssvwrap-fw; mkdir -p "$FW"
cp "$OUT/firmware/ssv6051-sw.bin" "$FW/"
cp "$B/ssv6xxx/ssv6256/ssv6x5x-sw.bin" "$FW/"
cp "$B/ssvwrap/w65/config/ssv6x5x-wifi.cfg" "$FW/"
sed -e 's|^firmware_path = .*|#firmware_path = (unset: firmware is embedded in ssvwrap.ko)|' \
    -e 's|^mac_output_path = .*|mac_output_path = /storage/.cache/ssv6051-wifimac|' \
    "$B/ssvwrap/w51/config/ssv6051-wifi.cfg" > "$FW/ssv6051-wifi.cfg"
make -C "$B/ssvwrap" KDIR="$K" OUT="$B/ssvwrap/out" EMBUTIR=1 FWDIR="$FW" -j"$JOBS" \
  >"$B/ssvwrap/build.log" 2>&1 \
  || { grep -E ' error' -A5 "$B/ssvwrap/build.log" | head -60; die "build failed, full log: $B/ssvwrap/build.log"; }
cp "$B/ssvwrap/out/mod/ssvwrap-s.ko" "$D/ssvwrap.ko"

for m in "$D"/*.ko; do
  vm=$(modinfo -F vermagic "$m")
  [ "${vm%% *}" = "$KREL" ] || die "$m has vermagic '$vm', expected $KREL"
  ${CROSS_COMPILE}nm -u "$m" | awk '{print $2}' | sort -u > "${m%.ko}.undef"
done

cat > "$D/BUILDINFO" <<EOF
libreelec_ref=$REF
libreelec_commit=$LE_SHA
project=$PROJECT
device=$DEVICE
kernel_source=$PKG_VERSION
kernel_release=$KREL
kernel_config=${USER_CONFIG:-repo}
compiler=$(${CROSS_COMPILE}gcc --version | head -1)
ssv6051_vendor_rev=$VENDOR_REV
ssv6xxx_rewrite_rev=$REWRITE_REV
ssvwrap_rev=$SSVWRAP_REV (firmware embedded)
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF

say "Done"
ls -l "$D"
echo
echo "Next: ./stage.sh <box-address>   (copies every kernel under $OUT to the box)"
