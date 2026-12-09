# SSV6051 Wi-Fi on LibreELEC (X96 Mini / Amlogic S905W)

Build scripts that make the on-board **SSV6051P** Wi-Fi chip (SDIO ID `3030:3030`)
work on official, unmodified **LibreELEC** images for Amlogic boxes such as the
X96 Mini, and keep it working across LibreELEC updates.

LibreELEC ships no driver for this chip and the box cannot compile anything
itself. These scripts cross-compile three community drivers against the exact
kernel of a given LibreELEC release and install them through LibreELEC's
kernel-overlay mechanism under `/storage`. The system image is not modified.

| Driver | `ssv-switch.sh` name | Module | Mode | 12.2.1 (kernel 6.16)* | 13.0 beta (kernel 7.3)* |
|---|---|---|---|---|---|
| ssvwrap (default) | `ssvwrap` | `ssvwrap.ko` | 802.11n, 2.4 GHz | ~18 down, ~17 up§ | ~20 down, ~18 up‡ |
| Vendor-derived | `vendor` | `ssv6051.ko` | 802.11n, 2.4 GHz | ~19 down, ~20 up | ~15 down, ~18 up |
| mac80211 rewrite | `fallback` | `ssv6xxx.ko` | 802.11b/g, 2.4 GHz | ~10 down, ~14 up | ~11 down, ~12 up† |

\* Mbit/s, measured on an X96 Mini with signal about -30 dBm, using short HTTP
transfers bound to the Wi-Fi interface. Ethernet on the same box: ~75 Mbit/s.
† Median of the transfers that did not stall; see Known limitations.
‡ 2 of 8 downloads stalled at the start; over about an hour, 0 ping loss and
no block-ack errors or disconnects. Box↔PC copies over SSH on the LAN ran at
15–20 Mbit/s with no stalls.
§ LAN copies over SSH to the box's Wi-Fi address (20 MB each way every
2 minutes for an hour), so not directly comparable with the HTTP figures:
34 of 34 rounds completed, slowest 13.5 Mbit/s, no stalls, 0 ping loss.

ssvwrap is the default because it was the only driver still healthy after an
hour on 13.0 beta: the vendor-derived driver degraded once after about 35
minutes there (see Known limitations).

## Status

Tested on one X96 Mini (S905W, reported as "P281"):

- **LibreELEC 12.2.1:** both drivers load at boot, auto-join a saved WPA2
  network and survive reboots.
- **Update 12.2.1 → 13.0 beta (12.95.1):** modules for kernel 7.3.4 were built
  from the LibreELEC repository and staged before updating. After the update
  the box booted straight onto Wi-Fi with no further action. All three drivers
  were then cold-boot tested on 13.0 beta.
- **ssvwrap** on 13.0 beta, and on 12.2.1 after going back from the beta
  (`.nocompat` needed again). On 12.2.1 the pre-staged module loaded on the
  first boot and joined Wi-Fi 15 s in; a one-hour soak followed (see above).

Not yet tested: other boards, AP/hotspot mode and long soak runs.

## Requirements

- A build machine: x86-64 Linux or WSL 2 with
  `build-essential gcc-aarch64-linux-gnu bc bison flex libssl-dev libelf-dev git wget xz-utils patch zstd kmod`
- About 3 GB of disk space per kernel version.
- Key-based SSH access to the box as `root`, over Ethernet for the first install.

## Usage

Build for the LibreELEC release the box runs (a tag or commit of LibreELEC.tv):

```sh
./build.sh 12.2.1
```

Copy everything to the box and select the boot driver:

```sh
./stage.sh 192.168.1.50 --driver ssvwrap
```

Reboot the box, then join a network once (LibreELEC settings, or `connmanctl`
over SSH: `agent on`, `scan wifi`, `services`, `connect <service>`).

On the box, switch drivers with:

```sh
/storage/ssv-overlay/ssv-switch.sh vendor   # or: ssvwrap, fallback, status
```

## Surviving a LibreELEC update

A kernel module only loads on the exact kernel it was built for, so a LibreELEC
update that changes the kernel would otherwise leave the box without Wi-Fi.
Modules for several kernels can be staged side by side, so do this **before**
updating:

```sh
./build.sh <new-release-tag>
./stage.sh <box-address>
```

Then update LibreELEC. The new kernel finds its module on first boot. Keep
LibreELEC's automatic updates off so an update cannot arrive before its module.
If the new release keeps the same kernel release string, `build.sh` still
rebuilds against that release's patches and config.

LibreELEC 13 merges the `AMLGX` device into a single `Amlogic` device, so
build for it with:

```sh
DEVICE=Amlogic ./build.sh <13.x-tag>
```

After the update, rebuild from the kernel config the box actually runs and
re-stage. This also runs the symbol check against the new kernel:

```sh
scp root@<box-address>:/proc/config.gz box-config.gz
./build.sh <new-release-tag> --config box-config.gz   # add DEVICE=Amlogic for 13.x
./stage.sh <box-address>
```

`build.sh` warns when your cross compiler's major version differs from the
GCC LibreELEC used for that release (12.2 uses GCC 13, 13.x uses GCC 16).
Point `CROSS_COMPILE` at a matching toolchain if you have one.

## What gets installed on the box

| Path | Purpose |
|---|---|
| `/storage/ssv-overlay/drivers/<kernel>/` | all three modules for each staged kernel |
| `/storage/ssv-overlay/lib/modules/<kernel>/updates/` | the selected boot driver |
| `/storage/ssv-overlay/lib/firmware/` | chip firmware and the vendor driver's config |
| `/storage/.cache/kernel-overlays/50-ssv6051.conf` | registers the overlay |
| `/storage/.config/iwd/main.conf` | tells iwd to keep the driver's default interface |
| `/storage/.config/system.d/iwd.service.d/` | points iwd at that config; persists its known networks |

To remove everything, delete those paths and reboot.

## How it works, and what had to be fixed

- **Matching the kernel.** `build.sh` checks out LibreELEC.tv at the requested
  ref, reads the kernel version and checksum from `packages/linux/package.mk`,
  applies the same patch directories and kernel config LibreELEC uses, and runs
  `modules_prepare`. LibreELEC kernels have `CONFIG_MODVERSIONS` and module
  signing off, so a module with the right vermagic loads. The script stops if a
  future release turns either on.
- **API backport.** All three drivers target kernel 6.17+, where mac80211's
  `config()` and `set_rts_threshold()` take an extra `int radio_idx`. For older
  kernels the script strips that argument. Kernel 7.x removed `strncpy()`; the
  vendor driver's four uses copy NUL-terminated paths into a zeroed struct, so
  the script replaces them with `strscpy()`.
- **ssvwrap firmware.** ssvwrap starts the vendor driver from a kernel worker
  thread. On LibreELEC those threads still see the initramfs root, where
  `/storage` and `/lib/firmware` do not exist, so its file reads failed
  (`filp_open`, probe error -12). `build.sh` builds it with `EMBUTIR=1`, which
  embeds the firmware and the LibreELEC-adjusted `.cfg` in the module. The
  resulting `ssvwrap.ko` contains iComm's firmware: build it for your own box
  and do not redistribute it.
- **iwd interface creation.** LibreELEC uses iwd, which deletes a driver's
  default interface and creates its own. With the vendor driver this failed at
  boot with `NEW_INTERFACE failed: Too many open files in system`. The installed
  `main.conf` makes iwd keep the default interface.
- **Auto-connect after reboot.** iwd stores known networks in `/var/lib/iwd`,
  a RAM disk on LibreELEC. After a reboot it had nothing to reconnect to, and
  with Ethernet connected ConnMan did not start a Wi-Fi connection either. A
  systemd drop-in binds that directory to `/storage/.cache/iwd`. This means
  Wi-Fi passphrases are also stored there.
- **Vendor driver config.** `ssv6051-wifi.cfg` is adjusted for LibreELEC: the
  Android firmware path is removed so the kernel firmware loader is used, and
  the MAC fallback file is moved under `/storage`.

## Known limitations

- 2.4 GHz only; the chip has no 5 GHz radio.
- Single transfers occasionally stall for 30–70 seconds before completing,
  and the next one runs at full speed. Seen with both drivers (vendor driver
  twice in about 25 transfers on 12.2.1; fallback driver three times in 8 on
  13.0 beta), on a busy 2.4 GHz channel. The cause is not known yet.
- On 13.0 beta the vendor-derived driver degraded once after about 35 minutes
  (271 block-ack errors in the log, 50% ping loss and ~1 s round trips).
  Because the box answers LAN traffic over Wi-Fi when it is up, SSH to the
  Ethernet address went down too; unloading the module brought it back.
  Observed once, not yet repeated.
- ssvwrap's idle encryption threads sleep in uninterruptible state, so the
  load average sits near 5 while the CPU is over 90% idle. The 13.0 beta
  kernel has `CONFIG_DETECT_HUNG_TASK` on and logs "hung task" warnings for
  them; 12.2.1 has it off and stays quiet. This looks cosmetic but has not been
  proven harmless.
- With Ethernet and Wi-Fi both up, 12.2.1 sends LAN traffic out of Ethernet
  and 13.0 beta out of Wi-Fi. Keep this in mind when measuring Wi-Fi from
  another machine on the same network.
- Updating from 12.x (device `AMLGX`) to 13.x (device `Amlogic`) needs
  `touch /storage/.update/.nocompat` before rebooting into the update, because
  LibreELEC renamed the device.
- With `stage.sh` the symbol check only runs when a staged module matches the
  running kernel. A module pre-staged for a future kernel is first exercised on
  the boot after the update, so keep Ethernet available for that boot.
- `build.sh` evaluates the kernel version table from LibreELEC's `package.mk`
  as shell code. Only point it at the official LibreELEC repository.

## Credits

This repository contains only build and install glue. The drivers are fetched
at build time, at pinned revisions, from:

- [rayhanorigin/SV6051-SV6051P-WiFi-driver-for-Amlogic-S905W-X96-Mini-with-DKMS-support.](https://github.com/rayhanorigin/SV6051-SV6051P-WiFi-driver-for-Amlogic-S905W-X96-Mini-with-DKMS-support.)
  — vendor driver packaged for the X96 Mini, based on Armbian's Rockchip
  patches, including the SDIO slow-clock fix found by @lukas-kuna.
- [eloirotava/ssvwrap](https://github.com/eloirotava/ssvwrap) — the original
  iComm SSV6051/SSV6x5x drivers, unmodified, wrapped for current kernels.
- [eloirotava/ssv6xxx](https://github.com/eloirotava/ssv6xxx) — a from-scratch
  mac80211 driver for the SSV6051 and SSV6256.

The firmware images `ssv6051-sw.bin` and `ssv6x5x-sw.bin` come from the
`ssv6xxx` repository. The
drivers and firmware carry their own licenses; check them before redistributing
built binaries.

## License

The scripts and configuration files in this repository are licensed under the
GNU General Public License, version 2 only (`GPL-2.0-only`); see [LICENSE](LICENSE).
