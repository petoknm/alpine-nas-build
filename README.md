# Alpine NAS Build for Zyxel NAS542 / NAS5xx

Minimal, fast, flash-friendly **Alpine Linux (`armv7`)** disk image builder for Zyxel NAS542/NAS540/NAS520 (Comcerto 2000 / LS1024A), paired with a modern **Linux 7.3.x** kernel (`ls1024a-7.3.y`).

## Architecture: Copy-to-RAM SquashFS + RAM OverlayFS + Alpine `lbu`

To eliminate USB flash wear **and** prevent runtime USB dropouts from crashing the NAS (without relying on SATA RAID at boot):
- **USB Boot (`TC_BOOT`, FAT32)** stores `uImage` (DTB-appended `uImage-dtb.ls1024a-nas5xx`), `ls1024a-*.dtb`, and `*.apkovl.tar.gz` config overlays. With `ROOTFS_TORAM=yes` (default), it is mounted read-only briefly at boot to extract `*.apkovl.tar.gz`, then unmounted (`noauto` in `/etc/fstab`) and mounted on-demand by `lbu commit` or `zy-kernel-flash`.
- **USB Root (`TC_ROOT`, ext4)** stores a minimal `/etc/preinit` bootstrap + compressed `/rootfs.sqfs` (~80 MB, `gzip` SquashFS) containing the full Alpine rootfs, `/lib/modules/<krel>/`, and `/lib/firmware/`.
- **NAND Kernel (`kernel2` / `/dev/mtd6`)**: Barebox loads the kernel from NAND `kernel2`, not from USB `TC_BOOT`. The `uImage` flashed to NAND `kernel2` **must match** the kernel modules in `TC_ROOT` (otherwise `overlay`, `pfe`, and `ls1024a_nand` will not load).
- **`/etc/preinit`** disarms the Comcerto MCU hardware watchdog (`/proc/mcu_wdt`), disables USB autosuspend/runtime PM, loads `overlay.ko`, copies `/rootfs.sqfs` into RAM, loop-mounts it as the read-only lower layer, mounts a `256M` RAM `tmpfs` upper layer, extracts `*.apkovl.tar.gz` from `TC_BOOT`, pivots into OverlayFS, and **unmounts the USB drive completely** before starting Alpine OpenRC.
- **Hardware Watchdog (`zy-watchdog`)**: Runs BusyBox `watchdog` against `/dev/watchdog` (`fsl,ls1024a-wdt`, 15s kick / 60s timeout) so a kernel or userspace lockup automatically resets the NAS instead of hanging NFS clients.
- **Zero runtime USB dependency**: After boot, neither `TC_BOOT` nor `TC_ROOT` is mounted—logs, `/var`, `/tmp`, and the entire OS run purely from RAM.
- **Config persistence via `lbu commit`**: After editing `/etc` (network, Samba, NFS, mdadm, passwords, OpenRC services), run:
  ```sh
  lbu commit
  ```
  `lbu` mounts `/media/boot` read-write, saves `<hostname>.apkovl.tar.gz` (keeping up to 3 rolling backups), syncs, and unmounts `/media/boot`.
- **System upgrades**: Rebuild and flash a fresh USB image (`make && make flash DISK=/dev/sdX`) — since the USB drive is unmounted at runtime, future images can also be written remotely from the running NAS (remember to preserve `*.apkovl.tar.gz` on `TC_BOOT`). Alternatively, set `ROOTFS_TORAM=no` in `.config` to keep a live read-only ext4 USB root (compatible with `nas-usb-shell`).

## Quick Start

```bash
# 1. Build the Alpine armv7 USB image (uses ../linux/linux-image-*.zip if present, or downloads KERNEL_URL)
make

# 2. Verify image integrity
make test

# 3. Flash to a spare USB drive (zaps old GPT/MBR first)
make flash DISK=/dev/sdX
```

## Flashing the Matching Kernel to NAND (`kernel2`)

If the NAS is currently running an older kernel in NAND, flash the matching `uImage` (included on `TC_BOOT` and in the release kernel bundle) to `kernel2` (`/dev/mtd6`) before rebooting into the new USB image:

```sh
mount /media/boot
flash_erase /dev/mtd6 0 0
nandwrite -p /dev/mtd6 /media/boot/uImage
umount /media/boot
```

Or recover/flash directly from the Barebox serial prompt via TFTP:

```sh
dhcp
eth0.serverip=<tftp-server-ip>
erase /dev/nand0.kernel2.bb && tftp uImage /dev/nand0.kernel2.bb
boot
```

## First Boot & Common Tasks

Default SSH login: `root` / `alpine-nas` (configurable in `.config`).

```sh
# 1. Change root password & persist initial SSH host keys + password
passwd
lbu commit

# 2. Assemble & persist an existing mdadm RAID array
mdadm --assemble --scan
mdadm --detail --scan > /etc/mdadm.conf
rc-update add mdadm boot
lbu commit

# 3. Enable Samba or NFS after editing /etc/samba/smb.conf or /etc/exports
rc-update add samba default
rc-update add nfs default
lbu commit

# 4. Check CPU temperature / fan control
zy-fanctrl temp
```
