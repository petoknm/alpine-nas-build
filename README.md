# Alpine NAS Build for Zyxel NAS542 / NAS5xx

Minimal, fast, flash-friendly **Alpine Linux (`armv7`)** disk image builder for Zyxel NAS542/NAS540/NAS520 (Comcerto 2000 / LS1024A), paired with a modern **Linux 7.3.x** kernel (`ls1024a-7.3.y`).

## Architecture: Read-Only USB + RAM OverlayFS + Alpine `lbu`

To eliminate USB flash wear without relying on SATA RAID at boot:
- **USB Boot (`TC_BOOT`, FAT32)** is mounted read-only at `/media/boot` (symlinked at `/boot`) and stores `uImage` (DTB-appended `uImage-dtb.ls1024a-nas5xx`), `ls1024a-*.dtb`, and `*.apkovl.tar.gz` config overlays.
- **USB Root (`TC_ROOT`, ext4)** stays mounted **strictly Read-Only (`ro`)** at `/media/usb-root` and includes the matching `/lib/modules/<krel>/` and `/lib/firmware/`.
- **NAND Kernel (`kernel2` / `/dev/mtd6`)**: Barebox loads the kernel from NAND `kernel2`, not from USB `TC_BOOT`. The `uImage` flashed to NAND `kernel2` **must match** the kernel modules in `TC_ROOT` (otherwise `overlay`, `pfe`, and `ls1024a_nand` will not load).
- **`/etc/preinit`** disarms the Comcerto MCU hardware watchdog (`/proc/mcu_wdt`), loads `overlay.ko`, mounts a `256M` RAM `tmpfs` upper layer, extracts any `*.apkovl.tar.gz` from `TC_BOOT` (`/media/boot`), and pivots into OverlayFS before starting Alpine OpenRC.
- **Zero writes to the USB drive** during normal operation—logs, `/var`, `/tmp`, and runtime state live in RAM.
- **Config persistence via `lbu commit`**: After editing `/etc` (network, Samba, NFS, mdadm, passwords, OpenRC services), run:
  ```sh
  lbu commit
  ```
  `lbu` temporarily remounts `/media/boot` read-write, saves `<hostname>.apkovl.tar.gz` (keeping up to 3 rolling backups), syncs, and remounts `/media/boot` read-only.
- **Permanent package installs/upgrades**: Use `nas-usb-shell` to safely remount `/media/usb-root` read-write in a chroot, run `apk add` / `apk upgrade`, and automatically sync & remount read-only on exit:
  ```sh
  nas-usb-shell apk upgrade
  ```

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

If the NAS is currently running an older kernel in NAND, flash the matching `uImage` (included on `TC_BOOT` at `/media/boot/uImage` and in the release kernel bundle) to `kernel2` (`/dev/mtd6`) from the NAS before rebooting into the new USB image:

```sh
flash_erase /dev/mtd6 0 0
nandwrite -p /dev/mtd6 /media/boot/uImage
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
