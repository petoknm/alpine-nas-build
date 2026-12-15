#!/usr/bin/env bash
# Automated integrity checks for Alpine NAS542 USB disk images
set -euo pipefail

IMG="${1:-$(ls -t images/*.img.zst 2>/dev/null | head -n1 || true)}"
if [ -z "$IMG" ] || [ ! -f "$IMG" ]; then
    echo "ERROR: No .img.zst image found. Run 'make' first." >&2
    exit 1
fi

PASS=0
FAIL=0
check() {
    local desc="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        echo "  [PASS] $desc"
        PASS=$((PASS + 1))
    else
        echo "  [FAIL] $desc"
        FAIL=$((FAIL + 1))
    fi
}

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

echo "=== Verifying Alpine NAS Image: $IMG ==="
check "zstd integrity" zstd -t "$IMG"
zstd -dc "$IMG" > "$TMP/disk.img"

# 1. Partition layout checks
GPT_INFO=$(sgdisk -p "$TMP/disk.img" 2>/dev/null || true)
PART2_UUID=$(sgdisk -i 2 "$TMP/disk.img" 2>/dev/null | awk '/Partition unique GUID:/ {print tolower($4)}')
check "GPT Partition 1 labeled TC_BOOT" grep -q "TC_BOOT" <<< "$GPT_INFO"
check "GPT Partition 2 labeled TC_ROOT" grep -q "TC_ROOT" <<< "$GPT_INFO"
check "GPT Partition 2 exact PARTUUID (54cdf5da-deb1-f007-a694-32880502ef34)" test "$PART2_UUID" = "54cdf5da-deb1-f007-a694-32880502ef34"

# Extract partition slices for rootless inspection
dd if="$TMP/disk.img" of="$TMP/boot.vfat" bs=1M skip=1 count=95 status=none
dd if="$TMP/disk.img" of="$TMP/root.ext4" bs=1M skip=96 status=none

# 2. Boot partition checks (mtools or raw search)
if command -v mdir >/dev/null 2>&1; then
    BOOT_LS=$(mdir -i "$TMP/boot.vfat" :: 2>/dev/null || true)
    check "TC_BOOT contains uImage" grep -qi "uImage" <<< "$BOOT_LS"
    check "TC_BOOT contains ls1024a-nas540.dtb" grep -qi "nas540" <<< "$BOOT_LS"
else
    check "TC_BOOT contains uImage (raw search)" grep -a -q "UIMAGE" "$TMP/boot.vfat"
fi

# 3. Ext4 TC_ROOT bootstrap checks (via debugfs, no root needed)
EXT4_FEATURES=$(dumpe2fs -h "$TMP/root.ext4" 2>/dev/null | grep "Filesystem features:" || true)
check "TC_ROOT is 32-bit ext4 (^64bit)" bash -c "! grep -qw 64bit <<< '$EXT4_FEATURES'"
check "TC_ROOT /etc/preinit present" bash -c "debugfs -R 'stat /etc/preinit' '$TMP/root.ext4' 2>/dev/null | grep -q 'Type: regular'"
check "TC_ROOT /sbin/init symlinks to /etc/preinit" bash -c "debugfs -R 'stat /sbin/init' '$TMP/root.ext4' 2>/dev/null | grep -q '/etc/preinit'"
check "TC_ROOT /bin/busybox present" bash -c "debugfs -R 'stat /bin/busybox' '$TMP/root.ext4' 2>/dev/null | grep -q 'Type: regular'"
check "TC_ROOT overlay.ko present in /lib/modules" bash -c "KREL=\$(debugfs -R 'ls -p /lib/modules' '$TMP/root.ext4' 2>/dev/null | awk -F/ '\$6 ~ /^[0-9]+\./ {print \$6; exit}'); [ -n \"\$KREL\" ] && debugfs -R \"stat /lib/modules/\$KREL/kernel/fs/overlayfs/overlay.ko\" '$TMP/root.ext4' 2>/dev/null | grep -q 'Type: regular'"

# 4. Rootfs content checks (either Copy-to-RAM /rootfs.sqfs or direct ext4)
if debugfs -R 'stat /rootfs.sqfs' "$TMP/root.ext4" 2>/dev/null | grep -q 'Type: regular'; then
    echo "  [INFO] Detected Copy-to-RAM SquashFS image (/rootfs.sqfs)"
    check "TC_ROOT /etc/nas-overlay.conf enables ROOTFS_TORAM" bash -c "debugfs -R 'cat /etc/nas-overlay.conf' '$TMP/root.ext4' 2>/dev/null | grep -q 'ROOTFS_TORAM=\"yes\"'"
    debugfs -R "dump /rootfs.sqfs $TMP/rootfs.sqfs" "$TMP/root.ext4" >/dev/null 2>&1
    unsquashfs -ll "$TMP/rootfs.sqfs" > "$TMP/sqfs.list" 2>/dev/null || true

    sqfs_has() { grep -qE "[[:space:]]squashfs-root$1( |$)" "$TMP/sqfs.list"; }

    check "SquashFS /etc/alpine-release present" sqfs_has "/etc/alpine-release"
    check "SquashFS /etc/preinit present" sqfs_has "/etc/preinit"
    check "SquashFS /etc/lbu/lbu.conf present" sqfs_has "/etc/lbu/lbu.conf"
    check "SquashFS /etc/init.d/zy-hw-init present" sqfs_has "/etc/init.d/zy-hw-init"
    check "SquashFS /etc/init.d/zy-fanctrl present" sqfs_has "/etc/init.d/zy-fanctrl"
    check "SquashFS /etc/init.d/zy-watchdog present" sqfs_has "/etc/init.d/zy-watchdog"
    check "SquashFS /usr/local/sbin/zy-rtc present" sqfs_has "/usr/local/sbin/zy-rtc"
    check "SquashFS /usr/local/sbin/transmission-exporter present" sqfs_has "/usr/local/sbin/transmission-exporter"
    check "SquashFS overlay.ko present" grep -q "kernel/fs/overlayfs/overlay.ko" "$TMP/sqfs.list"
    check "SquashFS pfe.ko present" grep -q "kernel/drivers/pfe_ctrl/pfe.ko" "$TMP/sqfs.list"
    check "No pre-baked SSH host keys" bash -c "! grep -q 'squashfs-root/etc/ssh/ssh_host_' '$TMP/sqfs.list'"
    check "mdevd enabled in sysinit (no legacy hotplug mdev)" bash -c "grep -q 'squashfs-root/etc/runlevels/sysinit/mdevd ' '$TMP/sqfs.list' && ! grep -q 'squashfs-root/etc/runlevels/sysinit/mdev ' '$TMP/sqfs.list'"
    check "zy-rtc and mdadm-raid enabled in boot" bash -c "grep -q 'squashfs-root/etc/runlevels/boot/zy-rtc ' '$TMP/sqfs.list' && grep -q 'squashfs-root/etc/runlevels/boot/mdadm-raid ' '$TMP/sqfs.list'"
    check "nfs, node-exporter, and zy-watchdog enabled in default" bash -c "grep -q 'squashfs-root/etc/runlevels/default/nfs ' '$TMP/sqfs.list' && grep -q 'squashfs-root/etc/runlevels/default/node-exporter ' '$TMP/sqfs.list' && grep -q 'squashfs-root/etc/runlevels/default/zy-watchdog ' '$TMP/sqfs.list'"
    check "syncthing enabled in default with /etc/conf.d/syncthing" bash -c "grep -q 'squashfs-root/etc/runlevels/default/syncthing ' '$TMP/sqfs.list' && grep -q 'squashfs-root/etc/conf.d/syncthing$' '$TMP/sqfs.list'"
    check "transmission-daemon and transmission-exporter enabled in default" bash -c "grep -q 'squashfs-root/etc/runlevels/default/transmission-daemon ' '$TMP/sqfs.list' && grep -q 'squashfs-root/etc/runlevels/default/transmission-exporter ' '$TMP/sqfs.list'"
    check "99-nas542.conf uses valid tcp_rmem min (>=4096)" bash -c "unsquashfs -cat '$TMP/rootfs.sqfs' /etc/sysctl.d/99-nas542.conf 2>/dev/null | grep -q 'tcp_rmem = 4096 '"
    check "fstab uses noauto for TC_BOOT (zero USB mounts at runtime)" bash -c "unsquashfs -cat '$TMP/rootfs.sqfs' /etc/fstab 2>/dev/null | grep -q 'LABEL=TC_BOOT.*noauto'"
    check "preinit disables USB autosuspend" bash -c "unsquashfs -cat '$TMP/rootfs.sqfs' /etc/preinit 2>/dev/null | grep -q 'disable_usb_autosuspend'"
else
    echo "  [INFO] Detected direct ext4 rootfs image (ROOTFS_TORAM=no)"
    check "/etc/alpine-release present" bash -c "debugfs -R 'stat /etc/alpine-release' '$TMP/root.ext4' 2>/dev/null | grep -q 'Type: regular'"
    check "/etc/lbu/lbu.conf present" bash -c "debugfs -R 'stat /etc/lbu/lbu.conf' '$TMP/root.ext4' 2>/dev/null | grep -q 'Type: regular'"
    check "/etc/init.d/zy-hw-init present" bash -c "debugfs -R 'stat /etc/init.d/zy-hw-init' '$TMP/root.ext4' 2>/dev/null | grep -q 'Type: regular'"
    check "/etc/init.d/zy-fanctrl present" bash -c "debugfs -R 'stat /etc/init.d/zy-fanctrl' '$TMP/root.ext4' 2>/dev/null | grep -q 'Type: regular'"
    check "/etc/init.d/zy-watchdog present" bash -c "debugfs -R 'stat /etc/init.d/zy-watchdog' '$TMP/root.ext4' 2>/dev/null | grep -q 'Type: regular'"
    check "/usr/local/sbin/nas-usb-shell present" bash -c "debugfs -R 'stat /usr/local/sbin/nas-usb-shell' '$TMP/root.ext4' 2>/dev/null | grep -q 'Type: regular'"
    check "pfe.ko present in /lib/modules" bash -c "KREL=\$(debugfs -R 'ls -p /lib/modules' '$TMP/root.ext4' 2>/dev/null | awk -F/ '\$6 ~ /^[0-9]+\./ {print \$6; exit}'); [ -n \"\$KREL\" ] && debugfs -R \"stat /lib/modules/\$KREL/kernel/drivers/pfe_ctrl/pfe.ko\" '$TMP/root.ext4' 2>/dev/null | grep -q 'Type: regular'"
    check "No pre-baked SSH host keys" bash -c "! debugfs -R 'ls /etc/ssh' '$TMP/root.ext4' 2>/dev/null | grep -q 'ssh_host_'"
    check "mdevd enabled in sysinit (no legacy hotplug mdev)" bash -c "debugfs -R 'ls /etc/runlevels/sysinit' '$TMP/root.ext4' 2>/dev/null | grep -q 'mdevd' && ! debugfs -R 'ls /etc/runlevels/sysinit' '$TMP/root.ext4' 2>/dev/null | grep -qw 'mdev'"
    check "zy-rtc enabled in boot" bash -c "debugfs -R 'ls /etc/runlevels/boot' '$TMP/root.ext4' 2>/dev/null | grep -q 'zy-rtc'"
    check "mdadm-raid enabled in boot" bash -c "debugfs -R 'ls /etc/runlevels/boot' '$TMP/root.ext4' 2>/dev/null | grep -q 'mdadm-raid'"
    check "nfs, node-exporter, and zy-watchdog enabled in default" bash -c "debugfs -R 'ls /etc/runlevels/default' '$TMP/root.ext4' 2>/dev/null | grep -qw 'nfs' && debugfs -R 'ls /etc/runlevels/default' '$TMP/root.ext4' 2>/dev/null | grep -qw 'node-exporter' && debugfs -R 'ls /etc/runlevels/default' '$TMP/root.ext4' 2>/dev/null | grep -qw 'zy-watchdog'"
    check "syncthing enabled in default with /etc/conf.d/syncthing" bash -c "debugfs -R 'ls /etc/runlevels/default' '$TMP/root.ext4' 2>/dev/null | grep -qw 'syncthing' && debugfs -R 'stat /etc/conf.d/syncthing' '$TMP/root.ext4' 2>/dev/null | grep -q 'Type: regular'"
    check "transmission-daemon and transmission-exporter enabled in default" bash -c "debugfs -R 'ls /etc/runlevels/default' '$TMP/root.ext4' 2>/dev/null | grep -qw 'transmission-daemon' && debugfs -R 'ls /etc/runlevels/default' '$TMP/root.ext4' 2>/dev/null | grep -qw 'transmission-exporter'"
    check "/usr/local/sbin/transmission-exporter present" bash -c "debugfs -R 'stat /usr/local/sbin/transmission-exporter' '$TMP/root.ext4' 2>/dev/null | grep -q 'Type: regular'"
    check "/usr/local/sbin/zy-rtc present" bash -c "debugfs -R 'stat /usr/local/sbin/zy-rtc' '$TMP/root.ext4' 2>/dev/null | grep -q 'Type: regular'"
    check "99-nas542.conf uses valid tcp_rmem min (>=4096)" bash -c "debugfs -R 'cat /etc/sysctl.d/99-nas542.conf' '$TMP/root.ext4' 2>/dev/null | grep -q 'tcp_rmem = 4096 '"
fi

echo "=== Summary: $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
