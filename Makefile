# ==============================================================================
# Makefile for Alpine NAS Build (Zyxel NAS542 / NAS540 / NAS520 - armv7)
# Read-Only USB + RAM OverlayFS + Alpine lbu Persistence
# ==============================================================================
.ONESHELL:
SHELL        := /bin/bash
.SHELLFLAGS  := -eu -o pipefail -c
.DEFAULT_GOAL := all

IN_CONTAINER ?= 0

-include .config
MODEL              ?= nas542
HOSTNAME           ?= alpine-nas
ALPINE_VERSION     ?= v3.24
ALPINE_MIRROR      ?= https://dl-cdn.alpinelinux.org/alpine
ROOT_PASSWORD      ?= alpine-nas
ETH0_MODE          ?= dhcp
ETH0_IP            ?= 192.168.1.100
ETH0_NETMASK       ?= 255.255.255.0
GATEWAY            ?= 192.168.1.1
NAMESERVER         ?= 1.1.1.1
ETH0_MAC           ?=
READONLY_OVERLAY   ?= yes
ROOTFS_TORAM       ?= yes
SQUASHFS_COMP      ?= gzip
OVERLAY_TMPFS_SIZE ?= 256M
DISK               ?=
IMG                ?=
ZSTD_LEVEL         ?= 9

KERNEL_VER   ?= 7.3.11-20261230
KERNEL_ZIP   := linux-image-$(KERNEL_VER)-nas5xx-armhf.zip
KERNEL_URL   ?= https://github.com/petoknm/alpine-nas-build/releases/download/alpine-nas-20261230/$(KERNEL_ZIP)
TRANSMISSION_APK ?= $(shell ls -v ../transmission/apk-armv7/transmission-daemon-*.apk 2>/dev/null | tail -n1)

CONTAINER    ?= $(shell if docker info >/dev/null 2>&1; then which docker; else which podman 2>/dev/null; fi)
SUDO         ?= $(if $(shell $(CONTAINER) info >/dev/null 2>&1 && echo ok),,sudo)
BUILDER_IMG  := alpine-nas-builder

.PHONY: all full image diskimage bootstrap kernel prep shell clean clean-all flash test verify help builder-image

# ==============================================================================
# HOST ORCHESTRATION (IN_CONTAINER == 0)
# ==============================================================================
ifeq ($(IN_CONTAINER),0)

.config: .config.default
	@cp $< $@

kernel/$(KERNEL_ZIP):
	@mkdir -p kernel
	@if [ -f "../linux/$(KERNEL_ZIP)" ]; then \
		cp -p "../linux/$(KERNEL_ZIP)" $@; \
	elif [ -f "../debian-nas-build/kernel/$(KERNEL_ZIP)" ]; then \
		cp -p "../debian-nas-build/kernel/$(KERNEL_ZIP)" $@; \
	elif [ ! -f "$@" ]; then \
		echo "Downloading kernel bundle $(KERNEL_ZIP)..."; \
		curl -fLs -o $@ $(KERNEL_URL); \
	fi

prep: .config kernel/$(KERNEL_ZIP)
	@if [ -n "$(TRANSMISSION_APK)" ] && [ -f "$(TRANSMISSION_APK)" ]; then \
		mkdir -p build; \
		cp -p "$(TRANSMISSION_APK)" build/transmission-daemon-custom.apk; \
		echo "Staged custom Transmission APK: $(TRANSMISSION_APK)"; \
	else \
		rm -f build/transmission-daemon-custom.apk; \
	fi

builder-image:
	@if [ -n "$(FORCE)" ] || ! $(CONTAINER) image inspect $(BUILDER_IMG) >/dev/null 2>&1; then \
		$(SUDO) $(CONTAINER) build -t $(BUILDER_IMG) -f Containerfile .; \
	fi

DOCKER_CMD = $(SUDO) $(CONTAINER) run --rm $(if $(shell test -t 0 && echo 1),-it,-i) --privileged -v /dev:/dev -v $(CURDIR):/build -w /build $(BUILDER_IMG) make IN_CONTAINER=1

all: builder-image prep       ## Full build from scratch (bootstrap + kernel + USB image)
full: builder-image prep      ## Alias for all
bootstrap: builder-image prep ## Stage 1: Bootstrap Alpine armv7 rootfs
kernel: builder-image prep    ## Stage 2: Deploy Linux 7.3 kernel modules, uImage & overlay
image: diskimage              ## Alias for diskimage
diskimage: builder-image prep ## Stage 3: Build hybrid MBR/GPT bootable USB image

all full bootstrap kernel diskimage:
	@$(DOCKER_CMD) $@

shell: builder-image ## Drop into an interactive builder container shell
	@$(SUDO) $(CONTAINER) run --rm -it --privileged -v /dev:/dev -v $(CURDIR):/build -w /build $(BUILDER_IMG) bash

flash: ## Flash latest built image to USB drive (Usage: make flash DISK=/dev/sdX)
	@test -b "$(DISK)" || { echo "ERROR: DISK=/dev/sdX block device required."; exit 1; }
	IMG=$$(ls -t images/*.img.zst 2>/dev/null | head -n1 || true)
	test -n "$$IMG" || { echo "ERROR: No image found in images/. Run 'make' first."; exit 1; }
	read -p "Overwrite $(DISK) with $$IMG? [y/N] " -n 1 -r; echo ""
	[[ $$REPLY =~ ^[Yy]$$ ]] || exit 1
	@sudo umount $(DISK)* 2>/dev/null || true
	@echo "Zapping partition table and ghost backup GPT on $(DISK)..."
	@sudo sgdisk -Z $(DISK) 2>/dev/null || sudo wipefs -a $(DISK) 2>/dev/null || true
	zstd -dc "$$IMG" | sudo dd of=$(DISK) bs=4M status=progress conv=fsync oflag=direct && sync
	echo "Flashing complete!"

test: verify ## Run automated integrity checks on the built image
verify: ## Run automated integrity checks on the built image
	@./scripts/test-image-integrity.sh $(IMG)

clean: ## Clean generated disk images
	rm -rf images/*

clean-all: clean ## Clean rootfs and images
	@$(SUDO) $(CONTAINER) run --rm -v $(CURDIR):/build -w /build $(BUILDER_IMG) rm -rf rootfs mnt_tmp

help: ## Show this help message
	@echo "Usage: make [target] [VARIABLE=value]"
	@grep -h -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2}'

# ==============================================================================
# CONTAINER EXECUTION (IN_CONTAINER == 1)
# ==============================================================================
else

R := rootfs
BOOTDIR := kernel/boot_stage

all: full
full: bootstrap kernel diskimage
	@echo "=== Alpine NAS Build Complete ==="

bootstrap: $(R)/etc/alpine-release
$(R)/etc/alpine-release:
	@echo "=== [Stage 1] Bootstrapping Alpine $(ALPINE_VERSION) (armv7) ==="
	rm -rf $(R)
	mkdir -p $(R)/etc/apk
	printf '%s/%s/main\n%s/%s/community\n' "$(ALPINE_MIRROR)" "$(ALPINE_VERSION)" "$(ALPINE_MIRROR)" "$(ALPINE_VERSION)" > $(R)/etc/apk/repositories
	apk.static \
		--arch armv7 \
		-X "$(ALPINE_MIRROR)/$(ALPINE_VERSION)/main" \
		-X "$(ALPINE_MIRROR)/$(ALPINE_VERSION)/community" \
		-U --allow-untrusted \
		--root $(R) \
		--initdb add \
		alpine-base \
		alpine-conf \
		openrc \
		busybox \
		busybox-openrc \
		ca-certificates \
		chrony \
		curl \
		devmem2 \
		dhcpcd \
		dhcpcd-openrc \
		dosfstools \
		e2fsprogs \
		e2fsprogs-extra \
		ethtool \
		hdparm \
		htop \
		i2c-tools \
		iproute2 \
		kmod \
		lsblk \
		mdadm \
		mdadm-openrc \
		mdevd \
		mdevd-openrc \
		mtd-utils \
		nano \
		nfs-utils \
		nfs-utils-openrc \
		openssh \
		prometheus-node-exporter \
		prometheus-node-exporter-openrc \
		rsync \
		samba \
		sgdisk \
		smartmontools \
		smartmontools-openrc \
		syncthing \
		syncthing-openrc \
		transmission-daemon \
		transmission-daemon-openrc \
		transmission-remote \
		tzdata \
		util-linux \
		xfsprogs \
		btrfs-progs

	if [ -f build/transmission-daemon-custom.apk ]; then \
		echo "=== Installing custom Transmission APK ==="; \
		apk.static --arch armv7 --allow-untrusted --root $(R) add build/transmission-daemon-custom.apk; \
	fi

	@echo "=== Configuring base Alpine system ==="
	echo "$(HOSTNAME)" > $(R)/etc/hostname
	printf '127.0.0.1\tlocalhost %s\n::1\t\tlocalhost\n' "$(HOSTNAME)" > $(R)/etc/hosts
	printf 'nameserver %s\nnameserver 8.8.8.8\n' "$(NAMESERVER)" > $(R)/etc/resolv.conf

	# Network interfaces
	mkdir -p $(R)/etc/network
	if [ "$(ETH0_MODE)" = "static" ]; then \
		printf 'auto lo\niface lo inet loopback\n\nauto eth0\niface eth0 inet static\n\taddress %s\n\tnetmask %s\n\tgateway %s\n' \
			"$(ETH0_IP)" "$(ETH0_NETMASK)" "$(GATEWAY)" > $(R)/etc/network/interfaces; \
	else \
		printf 'auto lo\niface lo inet loopback\n' > $(R)/etc/network/interfaces; \
		sed -i \
			-e 's/^#hostname$$/hostname/' \
			-e 's/^#clientid$$/clientid/' \
			-e 's/^duid$$/#duid/' \
			$(R)/etc/dhcpcd.conf; \
	fi

	# Enable serial console on ttyS0
	grep -q '^ttyS0::' $(R)/etc/inittab || \
		echo 'ttyS0::respawn:/sbin/getty -L 115200 ttyS0 vt100' >> $(R)/etc/inittab

	# Configure OpenSSH (root login with password for first boot; keys generated on first boot)
	sed -i \
		-e 's/^#*PermitRootLogin.*/PermitRootLogin yes/' \
		-e 's/^#*PasswordAuthentication.*/PasswordAuthentication yes/' \
		$(R)/etc/ssh/sshd_config

	# Set default root password
	printf 'root:%s\n' "$(ROOT_PASSWORD)" | chroot $(R) chpasswd

	# Enable OpenRC runlevels
	chroot $(R) rc-update add devfs sysinit
	chroot $(R) rc-update add dmesg sysinit
	chroot $(R) rc-update add mdevd sysinit
	chroot $(R) rc-update add mdevd-init sysinit
	chroot $(R) rc-update add hwdrivers sysinit

	chroot $(R) rc-update add modules boot
	chroot $(R) rc-update add mdadm-raid boot
	chroot $(R) rc-update add swap boot
	chroot $(R) rc-update add sysctl boot
	chroot $(R) rc-update add hostname boot
	chroot $(R) rc-update add bootmisc boot
	chroot $(R) rc-update add syslog boot
	chroot $(R) rc-update add networking boot
	if [ "$(ETH0_MODE)" != "static" ]; then \
		chroot $(R) rc-update add dhcpcd boot; \
	fi

	chroot $(R) rc-update add chronyd default
	chroot $(R) rc-update add sshd default
	chroot $(R) rc-update add rpcbind default
	chroot $(R) rc-update add nfs default
	chroot $(R) rc-update add node-exporter default
	chroot $(R) rc-update add syncthing default
	chroot $(R) rc-update add local default

	chroot $(R) rc-update add mount-ro shutdown
	chroot $(R) rc-update add killprocs shutdown
	chroot $(R) rc-update add savecache shutdown

	# Clean apk cache inside rootfs
	rm -rf $(R)/var/cache/apk/*

kernel: bootstrap
	@echo "=== [Stage 2] Deploying Linux $(KERNEL_VER) Kernel, Modules & NAS Overlay ==="
	rm -rf $(BOOTDIR) $(R)/lib/modules/* $(R)/usr/lib/modules
	mkdir -p $(BOOTDIR) $(R)/lib/modules $(R)/lib/firmware $(R)/media/boot $(R)/media/usb-root $(R)/mnt/raid

	# Extract uImage, DTBs, modules & firmware from kernel ZIP bundle
	TMP=$$(mktemp -d)
	unzip -qo "kernel/$(KERNEL_ZIP)" -d "$$TMP"
	cp -p "$$TMP/uImage" $(BOOTDIR)/uImage
	find "$$TMP" -name "*.dtb" -exec cp -p {} $(BOOTDIR)/ \;
	for deb in "$$TMP"/linux-image-*.deb "$$TMP"/firmware-*.deb; do \
		[ -f "$$deb" ] || continue; \
		DTMP=$$(mktemp -d); \
		(cd "$$DTMP" && ar x "$$deb" && tar -xf data.tar.* -C "$(CURDIR)/$(R)"); \
		rm -rf "$$DTMP"; \
	done
	rm -rf "$$TMP"

	# Ensure Debian merged-usr /usr/lib/modules & /usr/lib/firmware are placed in Alpine's /lib/
	if [ -d "$(R)/usr/lib/modules" ]; then \
		cp -a $(R)/usr/lib/modules/* $(R)/lib/modules/ 2>/dev/null || true; \
		rm -rf $(R)/usr/lib/modules; \
	fi
	if [ -d "$(R)/usr/lib/firmware" ]; then \
		cp -a $(R)/usr/lib/firmware/* $(R)/lib/firmware/ 2>/dev/null || true; \
		rm -rf $(R)/usr/lib/firmware; \
	fi

	# Run depmod for the installed kernel version
	KREL=$$(ls -1 $(R)/lib/modules | head -n1)
	echo "Running depmod for kernel release: $$KREL"
	depmod -b $(R) "$$KREL"

	# Build transmission-exporter (static ARMv7 Go binary, cached in gitignored build/)
	if [ ! -x build/transmission-exporter ]; then \
		mkdir -p build; \
		ETMP=$$(mktemp -d); \
		git clone --depth 1 https://github.com/metalmatze/transmission-exporter.git "$$ETMP/src"; \
		(cd "$$ETMP/src" && CGO_ENABLED=0 GOOS=linux GOARCH=arm GOARM=7 go build -ldflags="-s -w" -o "$(CURDIR)/build/transmission-exporter" ./cmd/transmission-exporter); \
		rm -rf "$$ETMP"; \
	fi
	mkdir -p $(R)/usr/local/sbin
	cp -p build/transmission-exporter $(R)/usr/local/sbin/transmission-exporter

	# Copy overlay files
	cp -a overlay/etc/* $(R)/etc/
	cp -a overlay/usr/local/sbin/* $(R)/usr/local/sbin/
	chmod +x $(R)/etc/preinit $(R)/etc/init.d/zy-hw-init $(R)/etc/init.d/zy-fanctrl $(R)/etc/init.d/zy-rtc $(R)/etc/init.d/zy-watchdog $(R)/etc/init.d/transmission-exporter $(R)/usr/local/sbin/*

	# Generate runtime config files from .config
	printf 'READONLY_OVERLAY="%s"\nROOTFS_TORAM="%s"\nOVERLAY_TMPFS_SIZE="%s"\n' "$(READONLY_OVERLAY)" "$(ROOTFS_TORAM)" "$(OVERLAY_TMPFS_SIZE)" > $(R)/etc/nas-overlay.conf
	printf 'ETH0_MAC="%s"\n' "$(ETH0_MAC)" > $(R)/etc/zy-nas.conf

	# Load Comcerto 2000 drivers at boot
	printf 'ls1024a_nand\npfe\n' > $(R)/etc/modules

	# fstab: TC_BOOT is mounted on-demand by lbu/zy-kernel-flash when ROOTFS_TORAM=yes
	if [ "$(ROOTFS_TORAM)" = "yes" ]; then \
		printf 'LABEL=TC_BOOT\t/media/boot\tvfat\tnoauto,ro,noatime,umask=0022,nofail\t0 0\n' > $(R)/etc/fstab; \
	else \
		printf 'LABEL=TC_BOOT\t/media/boot\tvfat\tro,noatime,umask=0022,nofail\t0 0\n' > $(R)/etc/fstab; \
	fi
	printf 'tmpfs\t\t/tmp\t\ttmpfs\tdefaults,nosuid,nodev\t\t0 0\n' >> $(R)/etc/fstab

	# Symlink /boot -> media/boot so /boot/uImage and /media/boot are identical
	rm -rf $(R)/boot
	ln -s media/boot $(R)/boot

	# Wire PID 1 to /etc/preinit (which disarms watchdog, sets up RO+RAM overlay, then execs /bin/busybox init)
	ln -sf /etc/preinit $(R)/sbin/init

	# Enable Zyxel hardware & NAS OpenRC services
	chroot $(R) rc-update add zy-rtc boot
	chroot $(R) rc-update add zy-hw-init boot
	chroot $(R) rc-update add zy-fanctrl default
	chroot $(R) rc-update add zy-watchdog default
	chroot $(R) rc-update add transmission-daemon default
	chroot $(R) rc-update add transmission-exporter default

image: diskimage
diskimage: kernel
	@echo "=== [Stage 3] Generating Hybrid MBR/GPT USB Disk Image ==="
	mkdir -p images mnt_tmp

	# Ensure unique first-boot SSH host keys
	rm -f $(R)/etc/ssh/ssh_host_*
	rm -rf $(R)/root/.ssh $(R)/tmp/* $(R)/var/tmp/*

	for i in $$(seq 0 7); do [ -e /dev/loop$$i ] || mknod /dev/loop$$i b 7 $$i 2>/dev/null || true; done

	IMG="images/alpine-nas-$(ALPINE_VERSION)-$$(date +%y.%j)-armv7.img"
	rm -f "$$IMG" "$${IMG}.zst"

	SQFS=""
	if [ "$(ROOTFS_TORAM)" = "yes" ]; then \
		SQFS="build/rootfs.sqfs"; \
		mkdir -p build; \
		echo "Packing SquashFS rootfs (comp=$(SQUASHFS_COMP))..."; \
		mksquashfs $(R) "$$SQFS" -comp "$(SQUASHFS_COMP)" -noappend -no-exports -quiet; \
		echo "SquashFS size: $$(ls -lh "$$SQFS" | awk '{print $$5}')"; \
		ROOT_M=$$(( $$(du -sk "$$SQFS" | cut -f1) / 1024 + 32 )); \
	else \
		# Calculate compact rootfs size (+128 MB headroom for future apk upgrades via nas-usb-shell)
		ROOT_M=$$(( $$(du -sk $(R) | cut -f1) / 1024 + 128 )); \
	fi
	dd if=/dev/zero of="$$IMG" bs=1M count=1 seek=$$(( 97 + ROOT_M + 16 )) status=none

	# Hybrid MBR/GPT with exact PARTUUID expected by Barebox on NAS542
	sgdisk -o \
	  -n 1:2048:196607 -c 1:TC_BOOT -t 1:0700 -u 1:54cdf5da-deb1-b007-a694-32880502ef34 \
	  -n 2:196608:$$(( 196608 + ROOT_M * 2048 - 1 )) -c 2:TC_ROOT -t 2:8300 -u 2:54cdf5da-deb1-f007-a694-32880502ef34 \
	  "$$IMG" > /dev/null

	ROOT_M=$$ROOT_M python3 -c "import os, struct; rm = int(os.environ['ROOT_M']) * 2048; f = open('$$IMG', 'r+b'); f.seek(440); m = bytearray(72); struct.pack_into('<I', m, 0, 0x54cdf5da); struct.pack_into('<BBBBBBBBII', m, 6, 0x80, 0x20, 0x21, 0x00, 0x0c, 0xff, 0xff, 0xff, 2048, 194560); struct.pack_into('<BBBBBBBBII', m, 22, 0x00, 0xff, 0xff, 0xff, 0x83, 0xff, 0xff, 0xff, 196608, rm); struct.pack_into('<BBBBBBBBII', m, 38, 0x00, 0x01, 0x01, 0x00, 0xee, 0xff, 0xff, 0xff, 1, 2047); m[70] = 0x55; m[71] = 0xaa; f.write(m); f.close()"

	BDEV=$$(losetup -o 1M --sizelimit 95M -f --show "$$IMG")
	RDEV=$$(losetup -o 96M --sizelimit $${ROOT_M}M -f --show "$$IMG")
	trap 'umount -l mnt_tmp/media/boot mnt_tmp 2>/dev/null || true; losetup -d "$$BDEV" "$$RDEV" 2>/dev/null || true; rm -rf mnt_tmp' EXIT

	mkfs.vfat -n TC_BOOT -S 512 -s 16 "$$BDEV" > /dev/null
	mkfs.ext4 -F -O ^64bit,^metadata_csum,^orphan_file -L TC_ROOT -m 1 "$$RDEV" > /dev/null

	mount "$$RDEV" mnt_tmp
	mkdir -p mnt_tmp/media/boot
	mount -t vfat "$$BDEV" mnt_tmp/media/boot

	if [ "$(ROOTFS_TORAM)" = "yes" ]; then \
		# Populate minimal ext4 preinit bootstrap + /rootfs.sqfs (copied to RAM and unmounted at boot)
		KREL=$$(ls -1 $(R)/lib/modules | head -n1); \
		mkdir -p mnt_tmp/bin mnt_tmp/sbin mnt_tmp/etc mnt_tmp/lib \
			"mnt_tmp/lib/modules/$$KREL/kernel/fs/overlayfs" \
			mnt_tmp/proc mnt_tmp/sys mnt_tmp/dev mnt_tmp/run mnt_tmp/media/usb-root; \
		cp -a $(R)/bin/busybox mnt_tmp/bin/busybox; \
		ln -sf busybox mnt_tmp/bin/sh; \
		cp -a $(R)/lib/ld-musl-*.so.1 $(R)/lib/libc.musl-*.so.1 mnt_tmp/lib/; \
		cp -a "$(R)/lib/modules/$$KREL/kernel/fs/overlayfs/overlay.ko" "mnt_tmp/lib/modules/$$KREL/kernel/fs/overlayfs/"; \
		cp -a $(R)/etc/preinit $(R)/etc/nas-overlay.conf $(R)/etc/hostname mnt_tmp/etc/; \
		ln -sf /etc/preinit mnt_tmp/sbin/init; \
		cp -p "$$SQFS" mnt_tmp/rootfs.sqfs; \
	else \
		rsync -aHAX --exclude='/media/boot/*' $(R)/ mnt_tmp/; \
	fi
	rsync -rtLv --modify-window=1 $(BOOTDIR)/ mnt_tmp/media/boot/

	sync
	umount mnt_tmp/media/boot mnt_tmp
	rm -rf mnt_tmp
	trap - EXIT
	losetup -d "$$BDEV" "$$RDEV"

	zstd -$(ZSTD_LEVEL) -f --rm "$$IMG"
	chown $$(stat -c '%u:%g' images 2>/dev/null || echo 1000:1000) "$${IMG}.zst" 2>/dev/null || true
	echo "Generated: $${IMG}.zst ($$(ls -lh "$${IMG}.zst" | awk '{print $$5}'))"

endif
