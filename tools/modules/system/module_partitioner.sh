# shellcheck shell=bash
# This is a sourced armbian-config module fragment, not a standalone script.
declare -A module_options
module_options+=(
	["module_partitioner,author"]="@igorpecovnik"
	["module_partitioner,maintainer"]="@igorpecovnik"
	["module_partitioner,feature"]="module_partitioner"
	["module_partitioner,example"]="run install detect plan help bootloader clone"
	["module_partitioner,desc"]="Armbian installer (transfer rootfs to eMMC/NVMe/SATA/USB/UFS)"
	["module_partitioner,status"]="review"
	["module_partitioner,doc_link"]="https://docs.armbian.com"
	["module_partitioner,group"]="System"
	["module_partitioner,port"]=""
	["module_partitioner,arch"]=""
)

#
# module_partitioner.sh - armbian-install frontend.
#
# Thin layer over module_install_engine.sh: it collects the target disk, boot
# mode and filesystem (interactively via dialog, or from CLI flags) and then
# calls the single shared entrypoint install_run_scenario. No install logic
# lives here.
#
# Invocation:
#   module_partitioner run                         interactive dialog TUI
#   module_partitioner install --target /dev/sdX --boot emmc --fs ext4 --yes
#   module_partitioner detect                      TSV inventory (machine)
#   module_partitioner plan --target /dev/sdX --boot uefi --fs ext4
#
# The /usr/bin/armbian-install shim shipped by the bsp package execs:
#   armbian-config --api module_partitioner "$@"
# so a bare `armbian-install` lands in the TUI and `armbian-install --target …`
# runs unattended.

# Where the rsync exclude list lives (shipped by the bsp package).
: "${INSTALL_EXCLUDE:=/usr/lib/armbian-install/exclude.txt}"

# The device that holds the running rootfs: "/dev/mmcblk0p2", "/dev/mapper/armbian-root".
# Is "$1" a block device.
partitioner_is_block() {
	[[ -b "$1" ]]
}

# The member devices of a mounted btrfs, one per line. Fails when sysfs lists none.
partitioner_btrfs_members() {
	local m found=1
	for m in "/sys/fs/btrfs/$1/devices/"*; do
		[[ -e "$m" ]] || continue
		echo "/dev/${m##*/}"
		found=0
	done
	return "$found"
}

# The mounted root first: an attached older clone has the same UUID.
partitioner_root_part() {
	local root_uuid root_part
	root_part=$(findmnt -no SOURCE --nofsroot / 2>/dev/null)
	if ! partitioner_is_block "$root_part"; then
		root_uuid=$(sed -e 's/^.*root=//' -e 's/ .*$//' </proc/cmdline)
		root_part=$(blkid | tr -d '":' | grep -w "${root_uuid#UUID=}" | awk '{print $1}' | head -1)
	fi
	echo "$root_part"
}

# All disks under the rootfs, one per line. More than one: LVM or RAID over several disks.
# Fails when the lookup fails or finds no disk.
# A btrfs root counts all its member devices. An unknown filesystem or member list fails.
partitioner_root_disks() {
	local root_part tree disks fstype uuid members
	local -a parts
	root_part="$(partitioner_root_part)"
	[[ -n "$root_part" ]] || return 1
	parts=("$root_part")
	read -r fstype uuid <<<"$(findmnt -no FSTYPE,UUID / 2>/dev/null)"
	[[ -n "$fstype" ]] || return 1
	if [[ "$fstype" == btrfs ]]; then
		[[ -n "$uuid" ]] || return 1
		members="$(partitioner_btrfs_members "$uuid")" || return 1
		mapfile -t parts <<<"$members"
	fi
	tree="$(lsblk -nrso NAME,TYPE "${parts[@]}" 2>/dev/null)" || return 1
	disks="$(awk '$2 == "disk" && !seen[$1]++ { print $1 }' <<<"$tree")"
	[[ -n "$disks" ]] || return 1
	echo "$disks"
}

# The one disk of the running system, for clone. 1: no disk found. 2: several disks,
# printed on one line.
partitioner_clone_disk() {
	local disks
	disks="$(partitioner_root_disks)" || return 1
	if (( $(grep -c . <<<"$disks") != 1 )); then
		echo "${disks//$'\n'/ }"
		return 2
	fi
	echo "$disks"
}

# Which whole disk hosts the currently running rootfs (excluded as a target).
partitioner_root_disk() {
	local root_part disk medium
	root_part="$(partitioner_root_part)"
	# The top device of type disk: also through LUKS or LVM, where the parent of the
	# root device is a partition or another mapping.
	disk=$(lsblk -nrso NAME,TYPE "$root_part" 2>/dev/null | awk '$2 == "disk" { print $1; exit }')
	# Live ISO: / is an overlay over a squashfs, with no backing disk, so the above
	# is empty. Exclude the boot MEDIUM instead - the USB/disk the ISO is running
	# from - so we never offer to wipe the device we booted from.
	if [[ -z "$disk" ]]; then
		medium=$(findmnt -no SOURCE /run/live/medium 2>/dev/null)
		if [[ -n "$medium" ]]; then
			disk=$(lsblk -ndo pkname "$medium" 2>/dev/null | head -1)   # medium is a partition
			[[ -z "$disk" ]] && disk=$(lsblk -ndo name "$medium" 2>/dev/null | head -1)  # ...or a whole disk
		fi
	fi
	echo "$disk"
}

# A human label for one detect record (TSV: name role size sector bus rota model).
partitioner_disk_label() {
	local name="$1" role="$2" size_bytes="$3" bus="$4" model="$5"
	local human
	human=$(numfmt --to=iec --suffix=B "$size_bytes" 2>/dev/null || echo "${size_bytes}B")
	# "-" is the detect placeholder for an absent bus/model column.
	local info="$role"
	[[ -n "$bus" && "$bus" != "null" && "$bus" != "-" ]] && info="$bus $role"
	[[ -n "$model" && "$model" != "null" && "$model" != "-" ]] && info="$model"
	# lsblk reports no transport for UFS, so name it here.
	[[ "$role" == ufs && "$info" != ufs ]] && info="UFS $info"
	printf '%-10s %8s  %s' "/dev/$name" "$human" "$info"
}

# Short kind of a detected disk for the menus: SD, eMMC, NVMe, SATA, USB, UFS.
partitioner_disk_kind() {
	case "$2" in
		mmc)
			if [[ "/dev/$1" == "$(partitioner_emmc_device)" ]]; then echo eMMC; else echo SD; fi ;;
		nvme) echo NVMe ;;
		sata) echo SATA ;;
		usb) echo USB ;;
		ufs) echo UFS ;;
		*) echo disk ;;
	esac
}

# Echo the eMMC whole-disk device (empty if none). eMMC exposes a boot0 hardware
# boot partition and/or reports device type MMC; SD cards report type SD and have
# no boot0. Used to offer "boot from eMMC, root on NVMe/SATA/USB" only when an
# eMMC actually exists.
partitioner_emmc_device() {
	local d n
	for d in /dev/mmcblk[0-9]; do
		[[ -b "$d" ]] || continue
		n="${d#/dev/}"
		if [[ -b "${d}boot0" || "$(cat "/sys/block/$n/device/type" 2>/dev/null)" == "MMC" ]]; then
			echo "$d"; return 0
		fi
	done
}

# Echo the SPI/MTD device+partition list the board's u-boot lives on (empty if
# none), space-separated, in the format write_uboot_platform_mtd expects: the
# mtdblock whole-devices first, then any char-device SPL/boot partitions as
# "mtdN:label" (e.g. "mtdblock0 mtd0:uboot"). Mirrors the classic installer's
# mtdcheck. Used to offer "boot from SPI/MTD, root on NVMe/SATA/USB" and to feed
# INSTALL_MTD_LIST to the engine.
#
# Contract for board-provided write_uboot_platform_mtd (in /usr/lib/u-boot/
# platform_install.sh): the engine calls it as
#   write_uboot_platform_mtd "$DIR" "/dev/<first-entry>" "$LOG" "$INSTALL_MTD_LIST"
# i.e. the FIRST list entry (with any ":label" stripped) is the primary boot
# device, and the FULL list is passed as the 4th argument. Implementations
# should accept both the "mtdblockN" and "mtdN:label" forms and pick the right
# partition(s) to flash from the full list. When the board declares
# BOOTLOADER_MTD_IMAGE (and optionally BOOTLOADER_MTD_IMAGE_SATA), the engine
# passes the image for the install target as a 5th argument; write only that.
# platform_install.sh may also set BOOTLOADER_NAME (default "u-boot") to name
# the firmware it writes in the bootloader flash messages, and
# BOOTLOADER_BOOTS_FROM to list the disk roles (nvme sata usb) its bootloader
# loads /boot from, which enables the "standalone" mode for those targets
# and, when set, limits "spi" to them. A board can also list only mmc, as
# the Turris Omnia does, to offer neither.
partitioner_mtd_list() {
	local list chr
	list="$(grep 'mtdblock' /proc/partitions 2>/dev/null | awk '{print $NF}' | xargs)"
	if [[ -f /proc/mtd ]]; then
		chr="$(grep -iE '^mtd[0-9]+:.*(spl|boot|uboot).*' /proc/mtd 2>/dev/null | awk '{print $1$NF}' | sed 's/"//g' | xargs)"
		list="${list}${list:+ }${chr}"
	fi
	echo "$list" | xargs 2>/dev/null   # trim
}

# Boot modes that actually work on this system for a given target, gated by
# capability so we never offer a mode whose bootloader cannot be written:
#   * UEFI firmware present            -> GRUB EFI (uefi, +dualboot with Windows)
#   * u-boot board (ARM)               -> media-specific u-boot modes
#   * x86 legacy BIOS (no EFI/u-boot)  -> GRUB BIOS (grub-pc)
#   * none of the above, Raspberry Pi-style firmware confirmed present
#     (config.txt + cmdline.txt)       -> "sd" (root only) or "native" (full
#     self-contained install - the board's own firmware can boot straight off
#     the target, so the SD card becomes removable)
#   * none of the above, board unrecognised -> "sd" only: it moves root and
#     never touches the boot media, so it needs no board capability to be safe.
partitioner_modes_for() {
	local role="$1" disk="$2"
	local -a m=()
	local have_uboot=0
	[[ "$(type -t write_uboot_platform)" == function ]] && have_uboot=1

	if [[ -d /sys/firmware/efi ]]; then
		if [[ -n "$disk" ]] && install_detect_windows "/dev/$disk" >/dev/null 2>&1; then
			m+=(uefi-dualboot)
		fi
		m+=(uefi)
	fi
	if [[ "$have_uboot" -eq 1 ]]; then
		case "$role" in
			mmc)           m+=(emmc sd) ;;   # eMMC: full install or just root
			nvme|sata|usb)
				# The SoC bootrom can't load u-boot from NVMe/SATA/USB, so boot
				# lives elsewhere. Prefer SPI/MTD flash when the board can write
				# u-boot there and an MTD device is present (e.g. Odroid M1 SPI +
				# NVMe root): the board then boots straight from internal flash,
				# independent of the removable media staying inserted — so offer
				# it FIRST (top / default).
				local have_mtd=""; have_mtd="$(partitioner_mtd_list)"
				if [[ "$(type -t write_uboot_platform_mtd)" == function && -n "$have_mtd" ]]; then
					m+=(mtd)
				elif [[ -n "$have_mtd" && ( -z "${BOOTLOADER_BOOTS_FROM:-}" || " ${BOOTLOADER_BOOTS_FROM:-} " == *" $role "* ) ]]; then
					# SPI/MTD flash is present but the board has no installer
					# hook to write u-boot into it (e.g. SpacemiT K3: u-boot is
					# flashed once via fastboot/DFU, not from the OS). The board
					# still boots from that SPI and its boot script scans this
					# NVMe/SATA/USB for /boot/boot.scr - so a fully self-contained
					# install here (local /boot + root, no dependency on the
					# removable media) is bootable. Offer it FIRST (top / default).
					# A set BOOTLOADER_BOOTS_FROM must list this role (Turris Omnia: eMMC first).
					m+=(spi)
				fi
				# u-boot on SD/eMMC loads /boot from this role: full install, media untouched.
				[[ " ${BOOTLOADER_BOOTS_FROM:-} " == *" $role "* ]] && m+=(standalone)
				m+=(sd)                       # keep boot on current media, root here
				# ...or from an internal eMMC (if present, not the target, nothing on it mounted).
				local emmc; emmc="$(partitioner_emmc_device)"
				[[ -n "$emmc" && "/dev/$disk" != "$emmc" ]] && ! install_disk_in_use "$emmc" && m+=(split-emmc)
				;;
			ufs)
				# u-boot idblock on the UFS boot LU, rootfs and /boot here.
				[[ "$(type -t write_uboot_platform_ufs)" == function && -n "$(install_ufs_boot_lun "$disk")" ]] && m+=(ufs)
				# Or u-boot on SPI/MTD, for boards set to boot from SPI.
				[[ "$(type -t write_uboot_platform_mtd)" == function && -n "$(partitioner_mtd_list)" ]] && m+=(mtd)
				;;
		esac
	fi
	# x86 legacy BIOS: neither EFI firmware nor a u-boot board.
	local have_bios=0
	if [[ ! -d /sys/firmware/efi && "$have_uboot" -eq 0 ]] && command -v grub-install >/dev/null 2>&1; then
		m+=(bios); have_bios=1
	fi
	# No EFI, no u-boot hooks, no GRUB either: the board boots via its own
	# firmware, and there is no board-provided bootloader-write hook to gate
	# on. "sd" mode only moves root and leaves the current boot media
	# untouched - but only when that media's config can be rewired
	# (install_sd_capable). When that firmware is confirmed to be Raspberry
	# Pi-style (reads a plain FAT32 boot partition off whatever bus it's on),
	# "native" is safe too: a full self-contained install straight to the
	# target, so the SD card becomes removable — offer it first.
	if [[ ! -d /sys/firmware/efi && "$have_uboot" -eq 0 && "$have_bios" -eq 0 ]]; then
		install_rpi_style_boot && m+=(native)
		install_sd_capable && m+=(sd)
	fi

	# No writable boot mode for this firmware/disk: emit nothing so the caller
	# can show a clear error rather than offer a mode guaranteed to fail.
	echo "${m[@]}"
}

# Can a raw copy (clone) of the boot media start from this target without other media?
# It copies the bootloader area too, so it starts where a self-contained mode works:
#   yes  uefi, bios, emmc (the BootROM reads SD/eMMC), spi (u-boot in SPI scans the
#        target), native (Raspberry Pi firmware)
#   spi  mtd: only after u-boot is written to the SPI flash (clone --spi)
#   no   only modes that keep the bootloader on the current media (sd, standalone,
#        split-emmc), or no mode at all
partitioner_clone_boot() {
	local role="$1" disk="$2" m
	local -a modes=()
	read -r -a modes <<<"$(partitioner_modes_for "$role" "$disk")"
	for m in "${modes[@]}"; do
		case "$m" in uefi|bios|emmc|spi|native) echo yes; return 0 ;; esac
	done
	for m in "${modes[@]}"; do
		[[ "$m" == mtd ]] && { echo spi; return 0; }
	done
	echo no
}

# The normal install mode that replaces a clone the engine cannot do (another sector
# size). The first self-contained mode of the target, as partitioner_clone_boot;
# mtd only with clone --spi.
#   partitioner_clone_fallback_mode <spi 0|1> <mode>...
partitioner_clone_fallback_mode() {
	local spi="$1" m; shift
	for m in "$@"; do
		case "$m" in uefi|bios|emmc|spi|native) echo "$m"; return 0 ;; esac
	done
	for m in "$@"; do
		[[ "$m" == mtd && "$spi" == 1 ]] && { echo mtd; return 0; }
	done
	return 1
}

# The logical sector size of a disk, in bytes. Empty: unknown. sysfs needs no root.
partitioner_sector_size() {
	local dev size
	dev="$(readlink -f "$1" 2>/dev/null)" || dev="$1"
	size="$(cat "/sys/class/block/${dev#/dev/}/queue/logical_block_size" 2>/dev/null)" \
		|| size="$(blockdev --getss "$dev" 2>/dev/null)" || size=""
	echo "$size"
}

# Is the running root on LUKS? A normal install does not copy the LUKS container.
#   0 encrypted, 1 not encrypted, 2 unknown (the lookup failed)
partitioner_root_encrypted() {
	local src types
	src="$(partitioner_root_part)"
	partitioner_is_block "$src" || return 2
	types="$(lsblk -nrso TYPE "$src" 2>/dev/null)" || return 2
	[[ -n "$types" ]] || return 2
	grep -qx crypt <<<"$types"
}

# The filesystem type of the running root: "btrfs", "ext4". Empty when unknown.
partitioner_root_fstype() {
	findmnt -no FSTYPE / 2>/dev/null
}

# Is the source encrypted: a LUKS root, or the LUKS root image of a live ISO?
# The install then suggests an encrypted target, so it matches the source.
partitioner_source_encrypted() {
	partitioner_root_encrypted && return 0
	local img
	img="$(install_image_source)" && install_image_is_luks "$img"
}

# The mounts of real block devices: "<mount point><TAB><disk><TAB><filesystem device number>".
# Fails when a lookup fails, or when the root mount is not in the list.
partitioner_mount_records() {
	local list target src disk dev seen_root=0
	list="$(findmnt -rn -o TARGET,SOURCE --nofsroot 2>/dev/null)" || return 2
	while IFS=' ' read -r target src; do
		# The root can show as an alias (/dev/root): resolve it as partitioner_root_part.
		if [[ "$target" == / ]] && ! partitioner_is_block "$src"; then
			src="$(partitioner_root_part)"
			partitioner_is_block "$src" || return 2
		fi
		[[ "$src" == /dev/* ]] || continue
		# findmnt -r escapes a space as \\x20.
		target="${target//\\x20/ }"
		disk="$(lsblk -nrso NAME,TYPE "$src" 2>/dev/null)" || return 2
		disk="$(awk '$2 == "disk" { print $1; exit }' <<<"$disk")"
		[[ -n "$disk" ]] || continue
		dev="$(stat -c %d "$target" 2>/dev/null)" || return 2
		[[ "$target" == / ]] && seen_root=1
		printf '%s\t%s\t%s\n' "$target" "$disk" "$dev"
	done <<<"$list"
	[[ "$seen_root" == 1 ]] || return 2
}

# The devices of a disk that hold a filesystem and are not in use: partitions, and
# devices on top of them (LVM, LUKS, RAID). A raw copy takes them, a normal install
# does not. In use: the device, or a device on top of it, is mounted or is swap.
# Swap does not count. PKNAME gives the kernel name (/dev/dm-0), so the marks use KNAME.
#   partitioner_clone_unmounted_parts <disk> [lsblk_pairs]
#   pairs: lsblk -nP -p -o NAME,KNAME,TYPE,FSTYPE,MOUNTPOINT,PKNAME
# Fails when lsblk fails.
partitioner_clone_unmounted_parts() {
	local disk="$1" raw="${2:-}"
	[[ $# -ge 2 ]] || raw="$(lsblk -nP -p -o NAME,KNAME,TYPE,FSTYPE,MOUNTPOINT,PKNAME "/dev/${disk#/dev/}" 2>/dev/null)" || return 2
	awk '
		function val(key,    m) { return match($0, "(^| )" key "=\"[^\"]*\"") ? substr($0, RSTART, RLENGTH) : "" }
		function get(key,    s) { s = val(key); sub(/^ /, "", s); return substr(s, length(key) + 3, length(s) - length(key) - 3) }
		{
			name[NR] = get("NAME"); k = get("KNAME"); if (k == "") k = name[NR]
			kn[NR] = k; type[NR] = get("TYPE"); fs[NR] = get("FSTYPE"); parent[NR] = get("PKNAME")
			if (get("MOUNTPOINT") != "") used[k] = 1
		}
		END {
			# A device in use marks the devices below it. One pass per level of the tree.
			for (pass = 0; pass < NR; pass++)
				for (i = 1; i <= NR; i++)
					if (used[kn[i]] && parent[i] != "") used[parent[i]] = 1
			for (i = 1; i <= NR; i++)
				if (type[i] != "disk" && type[i] != "loop" && fs[i] != "" && fs[i] != "swap" && !used[kn[i]] && !seen[kn[i]]++) print name[i]
		}
	' <<<"$raw"
}

# The btrfs subvolumes other than the root subvolume: below it, or next to it (for
# example @snapshots). A normal install copies the mounted root only, with rsync -x.
# Prints them. Fails when a lookup fails. Not btrfs: no output.
partitioner_root_other_subvols() {
	local fs id list
	fs="$(findmnt -no FSTYPE / 2>/dev/null)" || return 2
	[[ -n "$fs" ]] || return 2
	[[ "$fs" == btrfs ]] || return 0
	id="$(btrfs inspect-internal rootid / 2>/dev/null)" || return 2
	[[ "$id" =~ ^[0-9]+$ ]] || return 2
	list="$(btrfs subvolume list / 2>/dev/null)" || return 2
	awk -v id="$id" '$1 == "ID" && $2 != id' <<<"$list"
}

# The mounted filesystems on the system disk that a normal install does not copy: not
# the root filesystem (also its binds and its other mount points) and not a boot mount.
#   partitioner_clone_extra_mounts <disk> <root device number> [records]
partitioner_clone_extra_mounts() {
	local disk="$1" rootdev="$2" records="${3:-}"
	[[ $# -ge 3 ]] || records="$(partitioner_mount_records)" || return 2
	awk -F'\t' -v d="$disk" -v r="$rootdev" '
		$2 == d && $3 != r && $1 != "/boot" && $1 != "/boot/efi" && $1 != "/boot/firmware" && $1 != "/media/boot-media" { print $1 }
	' <<<"$records"
}

# The role of a target disk ("mmc", "nvme", ...) from install_detect_targets. Empty: not a target.
partitioner_target_role() {
	local records
	records="$(install_detect_targets "$(partitioner_root_disk)")" || return 0
	awk -F'\t' -v d="${1#/dev/}" '$1 == d { print $2 }' <<<"$records"
}

partitioner_ufs_blank_msg() {
	echo "The UFS module has no usable logical unit, it is not provisioned yet. Provision it with Armbian Imager, or over EDL with edl-ng and the board's provision XML from github.com/armbian/qcombin, then run armbian-install again."
}

partitioner_mode_desc() {
	case "$1" in
		uefi-dualboot) echo "Dual-boot: keep Windows, install Armbian next to it" ;;
		uefi) echo "UEFI install with GRUB (ERASES the disk)" ;;
		bios) echo "Legacy BIOS install with GRUB (ERASES the disk)" ;;
		emmc) echo "Full install to this device (boot + system)" ;;
		native) echo "Full install to this disk — SD card no longer needed" ;;
		sd)   echo "Keep boot on current media, system on this disk" ;;
		split-emmc) echo "Boot from eMMC, system on this disk (+ /emmc_storage)" ;;
		mtd)  echo "Boot from SPI/MTD flash, system on this disk" ;;
		spi)  echo "Boot from on-board SPI flash, full system on this disk" ;;
		standalone) echo "Keep the current ${BOOTLOADER_NAME:-u-boot}, full system on this disk" ;;
		ufs)  echo "Boot idblock on UFS boot LUN, system on UFS" ;;
		*)    echo "$1" ;;
	esac
}

# Ensure the packages for a <fs> root are on the running system: mkfs.<fs>
# (the engine refuses to wipe without it) and, for btrfs, armbian-snapshots
# (the rootfs copy carries it to the target). Installs the missing ones,
# without a question. interactive=1 shows an infobox, 0 prints. Returns 0
# when all are there.
partitioner_fs_packages() {
	case "$1" in
		btrfs)
			command -v mkfs.btrfs >/dev/null 2>&1 || echo btrfs-progs
			# Not pkg_installed: a failed configure leaves "half-configured".
			dpkg -s armbian-snapshots 2>/dev/null | grep -q '^Status: install ok installed' || echo armbian-snapshots
			;;
		f2fs) command -v mkfs.f2fs >/dev/null 2>&1 || echo f2fs-tools ;;
	esac
	return 0
}

# Install packages on the running system. Refresh the package lists first:
# armbian-install does not refresh them, and old lists can lack a new
# package. A failed refresh does not stop: the caller checks the result.
partitioner_install_pkgs() {
	pkg_update >>"${INSTALL_LOG:-/dev/null}" 2>&1 || true
	pkg_install "$@" >>"${INSTALL_LOG:-/dev/null}" 2>&1
}

partitioner_ensure_fs_tool() {
	local fs="$1" interactive="${2:-1}" missing
	case "$fs" in btrfs|f2fs) ;; *) command -v "mkfs.$fs" >/dev/null 2>&1; return ;; esac
	missing="$(partitioner_fs_packages "$fs" | xargs)"
	[[ -z "$missing" ]] && return 0
	if [[ "$interactive" == 1 ]]; then
		dialog_infobox " Armbian installer " "\nInstalling $missing ..." 5 60 2>/dev/null
	else
		echo "Installing $missing ..."
	fi
	# shellcheck disable=SC2086 # one word per package
	partitioner_install_pkgs $missing
	[[ -z "$(partitioner_fs_packages "$fs")" ]]
}

# Ensure the packages for an encrypted root are on the running system: the
# rootfs copy carries them to the target. Same contract as
# partitioner_ensure_fs_tool.
partitioner_ensure_crypt_tools() {
	local interactive="${1:-1}" missing
	missing="$(install_crypt_packages | xargs)"
	[[ -z "$missing" ]] && return 0
	if [[ "$interactive" == 1 ]]; then
		dialog_yesno " Install packages " "\nAn encrypted root needs: $missing\n\nInstall now?" "Install" "Cancel" 10 64 || return 1
		dialog_infobox " Armbian installer " "\nInstalling $missing ..." 5 60 2>/dev/null
	else
		echo "Installing $missing ..."
	fi
	# shellcheck disable=SC2086 # one word per package
	partitioner_install_pkgs $missing
	[[ -z "$(install_crypt_packages)" ]]
}

# Ask for root encryption. Sets the CRYPTROOT_* switches. Returns 1 on cancel.
partitioner_crypt_tui() {
	local title="$1" disk="$2" unlock pw pw2 port
	CRYPTROOT_ENABLE=no
	# The default answer matches the source: Encrypt for an encrypted source, else No.
	local -a def=(--defaultno)
	local note=""
	if partitioner_source_encrypted; then
		def=()
		note="\n\nThe running system is encrypted."
	fi
	# No: also no encryption from the LUKS root image of a live ISO.
	if ! dialog_yesno " $title " "\nEncrypt the root filesystem of /dev/$disk (LUKS)?\n\n/boot stays unencrypted on its own partition.${note}" "Encrypt" "No" 12 64 "${def[@]}"; then
		INSTALL_IMAGE_DECRYPT=yes
		return 0
	fi
	INSTALL_IMAGE_DECRYPT=no
	local -a umenu=(passphrase "Type the passphrase at the console"
		ssh "Type the passphrase at the console or over SSH")
	install_security_key_offered && umenu+=(key "Touch a FIDO2 security key, with a recovery key")
	umenu+=(auto "Keyfile in /boot: no protection if the disk is stolen")
	unlock=$(dialog_menu " $title " "\nHow does the root unlock at boot?" 0 76 4 -- "${umenu[@]}")
	[[ -n "$unlock" ]] || return 1
	CRYPTROOT_ENABLE=yes
	CRYPTROOT_AUTOUNLOCK=no
	CRYPTROOT_SSH_UNLOCK=no
	CRYPTROOT_SECURITY_KEY=no
	if [[ "$unlock" == key ]]; then
		# The key replaces the install keyfile: no passphrase.
		while ! install_security_key_present; do
			dialog_yesno " $title " "\nInsert the security key." "Retry" "Cancel" 8 50 || return 1
		done
		CRYPTROOT_SECURITY_KEY=yes
		CRYPTROOT_AUTOUNLOCK=yes
	elif [[ "$unlock" == auto ]]; then
		CRYPTROOT_AUTOUNLOCK=yes
	else
		while :; do
			pw=$(dialog_passwordbox " $title " "Passphrase for /dev/$disk" 8 60) || return 1
			pw2=$(dialog_passwordbox " $title " "Type the passphrase again" 8 60) || return 1
			pw="${pw#$'\n'}"; pw2="${pw2#$'\n'}"
			[[ -n "$pw" && "$pw" == "$pw2" ]] && break
			dialog_msgbox " $title " "\nThe passphrases are empty or differ. Try again."
		done
		CRYPTROOT_PASSPHRASE="$pw"
	fi
	if [[ "$unlock" == ssh ]]; then
		CRYPTROOT_SSH_UNLOCK=yes
		port=$(dialog_inputbox " $title " "\nSSH port for the unlock (not the port of the system's sshd):" "2022") || return 1
		CRYPTROOT_SSH_UNLOCK_PORT="$port"
		install_crypt_defaults
		if ! grep -qE '^(ssh|ecdsa|sk-)' "$CRYPTROOT_SSH_UNLOCK_KEYS" 2>/dev/null; then
			dialog_msgbox " $title " "\nSSH unlock needs public keys in $CRYPTROOT_SSH_UNLOCK_KEYS.\n\nAdd your key there and try again."
			return 1
		fi
	fi
	install_crypt_defaults
	if ! partitioner_ensure_crypt_tools 1; then
		dialog_msgbox " $title " "\nThe packages for an encrypted root are not installed."
		return 1
	fi
	export CRYPTROOT_ENABLE CRYPTROOT_PASSPHRASE CRYPTROOT_AUTOUNLOCK CRYPTROOT_SSH_UNLOCK CRYPTROOT_SSH_UNLOCK_PORT CRYPTROOT_SSH_UNLOCK_KEYS CRYPTROOT_MAPPER CRYPTROOT_PARAMETERS CRYPTROOT_SECURITY_KEY
	return 0
}

# Gauge input filter: "touch <step>" lines of the engine become gauge text.
# <prompt> is the normal text. Percentages pass.
partitioner_gauge_touch() {
	local prompt="$1" pct=0 l
	while IFS= read -r l; do
		case "$l" in
			"touch create") printf 'XXX\n%s\n\nTouch the security key: it makes the disk key.\nXXX\n' "$pct" ;;
			"touch confirm") printf 'XXX\n%s\n\nTouch the security key again: it confirms the disk key.\nXXX\n' "$pct" ;;
			"touch done") printf 'XXX\n%s\n%s\nXXX\n' "$pct" "$prompt" ;;
			*) [[ "$l" =~ ^[0-9]+$ ]] && pct="$l"; printf '%s\n' "$l" ;;
		esac
	done
}

# After an install with a security key: show the recovery key from <file>
# (line 1: key, line 2: LUKS UUID), and offer a recovery key file on a USB stick.
partitioner_recovery_tui() {
	local title="$1" file="$2" rk uuid dev usb name line
	local -a menu=()
	{ IFS= read -r rk; IFS= read -r uuid; } <"$file"
	[[ -n "$rk" ]] || return 0
	dialog_msgbox " $title " "\nWrite down this recovery key. It unlocks the disk without the security key:\n\n  \Zb$rk\Zn\n\nAt boot, press Enter instead of a touch to type it." 13 72
	dev="$(blkid -U "$uuid" 2>/dev/null)" || return 0
	while :; do
		menu=()
		# Tab is IFS whitespace: read would merge the empty label field.
		while IFS= read -r line; do
			usb="${line%%$'\t'*}" name="${line#*$'\t'}" name="${name%%$'\t'*}"
			[[ -n "$usb" ]] && menu+=("$usb" "${name:-USB stick}")
		done < <(install_recovery_usb_list)
		if [[ ${#menu[@]} -eq 0 ]]; then
			dialog_yesno " $title " "\nA USB stick with a recovery key file unlocks the disk without typing.\n\nInsert a FAT or exFAT USB stick, or skip." "Retry" "Skip" 11 64 || return 0
			continue
		fi
		usb=$(dialog_menu " $title " "\nWrite a recovery key file to a USB stick? It unlocks the disk without the security key." 0 76 6 -- "${menu[@]}") || return 0
		[[ -n "$usb" ]] || return 0
		if name=$(CRYPTROOT_RECOVERY_KEY="$rk" install_recovery_usb "$dev" "$usb" 2>&1); then
			dialog_msgbox " $title " "\n$usb has the recovery key file $name.\n\nKeep the stick safe: it unlocks the disk." 10 64
			return 0
		fi
		dialog_yesno " $title " "\n$name" "Retry" "Skip" 10 64 || return 0
	done
}

# ---- interactive TUI --------------------------------------------------------

partitioner_tui() {
	local title="Armbian installer"
	INSTALL_LOG="/var/log/armbian-install.log"
	{ : >>"$INSTALL_LOG"; } 2>/dev/null || INSTALL_LOG=/dev/stderr
	local root_disk; root_disk="$(partitioner_root_disk)"

	# 1) target disk
	local records; records="$(install_detect_targets "$root_disk")"
	if install_ufs_unprovisioned; then
		dialog_msgbox " $title " "\n$(partitioner_ufs_blank_msg)"
	fi
	if [[ -z "$records" ]]; then
		dialog_msgbox " $title " "\nNo installation targets were found.\n\nAttach an eMMC/NVMe/SATA/USB/UFS disk and try again."
		return "$INSTALL_EX_NODEV"
	fi
	local -a menu=() names=() roles=()
	local name role size sec bus rota model
	while IFS=$'\t' read -r name role size sec bus rota model; do
		[[ -n "$name" ]] || continue
		names+=("$name"); roles+=("$role")
		menu+=("$name" "$(partitioner_disk_label "$name" "$role" "$size" "$bus" "$model")")
	done <<<"$records"

	local disk
	disk=$(dialog_menu " $title " "\nSelect the destination disk:" 0 76 10 -- "${menu[@]}")
	[[ -z "$disk" ]] && return "$INSTALL_EX_OK"
	local disk_role="mmc" i
	for i in "${!names[@]}"; do [[ "${names[$i]}" == "$disk" ]] && disk_role="${roles[$i]}"; done
	if install_disk_in_use "/dev/$disk"; then
		dialog_msgbox " $title " "\n/dev/$disk is in use: it is mounted, holds swap, or lsblk failed on it.\n\nUnmount it or turn its swap off, and try again."
		return "$INSTALL_EX_USAGE"
	fi

	# 2) boot mode (dual-boot is offered when Windows is detected on the disk)
	local -a modes; read -r -a modes <<<"$(partitioner_modes_for "$disk_role" "$disk")"
	if [[ ${#modes[@]} -eq 0 ]]; then
		dialog_msgbox " $title " "\nNo bootable install method is available for /dev/$disk on this system (no EFI firmware, no GRUB, and no board u-boot support)."
		return "$INSTALL_EX_BOOTLOADER"
	fi
	# When the disk holds a BitLocker Windows, dual-boot is impossible (ntfsresize
	# cannot shrink it). Explain why and let the user either cancel or wipe the
	# whole disk, instead of the option silently vanishing.
	if [[ -d /sys/firmware/efi && " ${modes[*]} " != *" uefi-dualboot "* ]] \
		&& install_disk_has_bitlocker "/dev/$disk"; then
		if ! dialog_yesno " $title " "\n/dev/$disk has a Windows install with \Zb\Z1BitLocker\Zn device encryption, which cannot be resized for dual-boot.\n\nTo dual-boot: turn off Device Encryption / BitLocker in Windows ('manage-bde -off C:'), let it fully decrypt, then re-run.\n\nOr WIPE the whole disk and install Armbian only?" "Wipe & install" "Cancel" 15 76; then
			return "$INSTALL_EX_OK"
		fi
	fi
	local boot
	if [[ "${#modes[@]}" -eq 1 ]]; then
		boot="${modes[0]}"
	else
		local -a mmenu=()
		for i in "${modes[@]}"; do mmenu+=("$i" "$(partitioner_mode_desc "$i")"); done
		boot=$(dialog_menu " $title " "\nChoose how /dev/$disk should boot:" 0 76 8 -- "${mmenu[@]}")
		[[ -z "$boot" ]] && return "$INSTALL_EX_OK"
	fi

	# 3) filesystem - only offer what the running kernel can actually mount
	# (mkfs.f2fs can succeed on a kernel with no f2fs driver, then mount fails).
	local fs
	local -a fsmenu=(ext4 "Default, most compatible")
	install_fs_kernel_supported btrfs && fsmenu+=(btrfs "Copy-on-write, compression, snapshots")
	# A live ISO clones its btrfs root image: btrfs first, the menu default.
	# A btrfs root: btrfs first too, the target matches the running system.
	if partitioner_clone_applies "$boot"; then
		fsmenu=(btrfs "Fastest install: clones the ISO image" ext4 "Most compatible, copies the files")
	elif [[ "$(partitioner_root_fstype)" == btrfs ]] && install_fs_kernel_supported btrfs; then
		fsmenu=(btrfs "Same as the running system" ext4 "Default, most compatible")
	fi
	install_fs_kernel_supported f2fs  && fsmenu+=(f2fs "Flash-friendly log-structured fs")
	fs=$(dialog_menu " $title " "\nRoot filesystem for /dev/$disk:" 0 60 6 -- "${fsmenu[@]}")
	[[ -z "$fs" ]] && return "$INSTALL_EX_OK"
	if ! partitioner_ensure_fs_tool "$fs" 1; then
		dialog_msgbox " $title " "\nCannot format as $fs: $(partitioner_fs_packages "$fs" | xargs) not installed.\n\nInstall the packages and try again."
		return "$INSTALL_EX_TOOL"
	fi

	# 3b) root encryption, for the modes that keep /boot apart.
	CRYPTROOT_ENABLE=no
	if install_crypt_mode_ok "$boot"; then
		partitioner_crypt_tui "$title" "$disk" || return "$INSTALL_EX_OK"
	fi
	local fs_desc="$fs"
	[[ "$CRYPTROOT_ENABLE" == yes ]] && fs_desc="$fs, encrypted"

	# 4) dual-boot needs a size; other modes erase the whole disk.
	local want_bytes=0 replace_part=""
	if [[ "$boot" == uefi-dualboot ]]; then
		# Where Armbian goes: in place of another Linux install, or a new partition.
		local -a smenu=()
		local lp lsize lfs space=new free_gib
		while IFS=$'\t' read -r lp lsize lfs; do
			[[ -n "$lp" ]] || continue
			smenu+=("$lp" "Replace: $(( lsize / 1073741824 )) GiB ${lfs//-/no filesystem}")
		done < <(install_linux_groups "/dev/$disk")
		free_gib=$(( $(install_largest_free_mib "/dev/$disk") / 1024 ))
		smenu+=(new "New partition: free space ($free_gib GiB) first, then shrink Windows")
		if [[ ${#smenu[@]} -gt 2 ]]; then
			space=$(dialog_menu " $title " "\nWhere does Armbian go on /dev/$disk? Windows is not changed." 0 76 8 -- "${smenu[@]}")
			[[ -z "$space" ]] && return "$INSTALL_EX_OK"
		fi
		if [[ "$space" != new ]]; then
			replace_part="$space"
			if ! dialog_yesno " WARNING " "\nThis will ERASE ${replace_part//,/ and } and install Armbian ($fs_desc) in its place.\n\nWindows is not changed. Proceed?" "Erase and install" "Cancel" 11 72; then
				return "$INSTALL_EX_OK"
			fi
		else
			local gib
			gib=$(dialog_inputbox " $title " "\nGiB to give Armbian:" "32")
			[[ "$gib" =~ ^[0-9]+$ && "$gib" -gt 0 ]] || { dialog_msgbox " $title " "\nInvalid size."; return "$INSTALL_EX_USAGE"; }
			want_bytes=$(( gib * 1024 * 1024 * 1024 ))
			if install_dualboot_needs_shrink "/dev/$disk" "$want_bytes"; then
				# Tell the user up-front (and before touching the disk) if Windows can't be
				# shrunk - BitLocker or an unclean/hibernated NTFS - with the exact fix.
				local blocker
				if ! blocker="$(install_dualboot_blocker "/dev/$disk")"; then
					# dialog honours literal "\n" but collapses real newlines - convert so
					# the numbered steps render on separate lines.
					dialog_msgbox " Cannot dual-boot yet " "\n${blocker//$'\n'/\\n}"
					return "$INSTALL_EX_USAGE"
				fi
				if ! dialog_yesno " WARNING " "\nThis will SHRINK Windows on /dev/$disk and install Armbian ($fs_desc, ${gib}GiB) alongside it.\n\nBack up first. Proceed?" "Shrink and install" "Cancel" 11 72; then
					return "$INSTALL_EX_OK"
				fi
			elif ! dialog_yesno " $title " "\nArmbian ($fs_desc, ${gib}GiB) goes to free space on /dev/$disk.\n\nWindows is not changed. Proceed?" "Install" "Cancel" 11 72; then
				return "$INSTALL_EX_OK"
			fi
		fi
	elif [[ "$boot" == split-emmc ]]; then
		local emmc; emmc="$(partitioner_emmc_device)"
		if ! dialog_yesno " WARNING " "\nThis will ERASE BOTH devices:\n  $emmc (eMMC) -> u-boot + /boot + /emmc_storage\n  /dev/$disk -> Armbian root ($fs_desc)\n\nProceed?" "Erase and install" "Cancel" 12 74; then
			return "$INSTALL_EX_OK"
		fi
	elif [[ "$boot" == mtd ]]; then
		if ! dialog_yesno " WARNING " "\nThis will ERASE /dev/$disk (Armbian root, $fs_desc) AND overwrite the bootloader on SPI/MTD flash:\n  [ $(partitioner_mtd_list) ]\n\nProceed?" "Erase and install" "Cancel" 12 74; then
			return "$INSTALL_EX_OK"
		fi
	elif [[ "$boot" == ufs ]]; then
		if ! dialog_yesno " WARNING " "\nThis will ERASE /dev/$disk (Armbian root, $fs_desc) AND overwrite the bootloader on the UFS boot LU:\n  [ $(install_ufs_boot_lun "$disk") ]\n\nProceed?" "Erase and install" "Cancel" 12 74; then
			return "$INSTALL_EX_OK"
		fi
	elif [[ "$boot" == spi ]]; then
		if ! dialog_yesno " WARNING " "\nThis will ERASE /dev/$disk and install a self-contained Armbian ($fs_desc): boot + system both on this disk.\n\nu-boot is NOT touched - the board boots from its on-board SPI flash and loads /boot from this disk. The install stays bootable on its own (no dependency on removable media).\n\nProceed?" "Erase and install" "Cancel" 13 74; then
			return "$INSTALL_EX_OK"
		fi
	elif [[ "$boot" == standalone ]]; then
		if ! dialog_yesno " WARNING " "\nThis will ERASE /dev/$disk and install a self-contained Armbian ($fs_desc): boot + system both on this disk.\n\n${BOOTLOADER_NAME:-u-boot} and the current boot media are NOT touched - the bootloader loads /boot from this disk, and the current system stays bootable as a fallback.\n\nProceed?" "Erase and install" "Cancel" 13 74; then
			return "$INSTALL_EX_OK"
		fi
	else
		if ! dialog_yesno " WARNING " "\nThis will ERASE /dev/$disk and install Armbian ($boot, $fs_desc).\n\nProceed?" "Erase and install" "Cancel" 10 70; then
			return "$INSTALL_EX_OK"
		fi
	fi

	# 5) run - pipe the transfer percentage into a gauge, capture the real rc.
	local rc_file; rc_file="$(mktemp)"
	local gauge_text="\nInstalling to /dev/$disk - please wait..." rk_file=""
	if [[ "${CRYPTROOT_SECURITY_KEY:-no}" == yes ]]; then
		rk_file="$(umask 077; mktemp)"
		export CRYPTROOT_RECOVERY_KEY_FILE="$rk_file" INSTALL_KEY_EVENTS=1
	fi
	{
		if [[ "$boot" == uefi-dualboot ]]; then
			install_run_dualboot "/dev/$disk" "$fs" "$INSTALL_EXCLUDE" "$want_bytes" "$replace_part"
		elif [[ "$boot" == split-emmc ]]; then
			install_run_split "$(partitioner_emmc_device)" "/dev/$disk" "$fs" "$INSTALL_EXCLUDE"
		else
			# mtd mode writes u-boot to SPI/MTD; hand the engine the device list.
			[[ "$boot" == mtd ]] && export INSTALL_MTD_LIST="$(partitioner_mtd_list)"
			[[ "$boot" == ufs ]] && export INSTALL_UFS_BOOT_LUN="$(install_ufs_boot_lun "$disk")"
			install_run_scenario "$boot" "/dev/$disk" "$fs" "$INSTALL_EXCLUDE"
		fi
		echo "$?" >"$rc_file"
	} 2>>"$INSTALL_LOG" | partitioner_gauge_touch "$gauge_text" | dialog_gauge " $title " "$gauge_text" 10 74
	local rc; rc="$(cat "$rc_file")"; rm -f "$rc_file"
	if [[ -n "$rk_file" ]]; then
		[[ "$rc" == 0 ]] && partitioner_recovery_tui "$title" "$rk_file"
		shred -u "$rk_file" 2>/dev/null || rm -f "$rk_file"
		unset CRYPTROOT_RECOVERY_KEY_FILE INSTALL_KEY_EVENTS
	fi

	if [[ "$rc" == "0" && "$boot" == standalone ]]; then
		dialog_msgbox " $title " "\nInstallation to /dev/$disk finished successfully.\n\nKeep the current boot media in place: ${BOOTLOADER_NAME:-u-boot} stays there and loads the system from /dev/$disk. Reboot when ready."
	elif [[ "$rc" == "0" ]]; then
		dialog_msgbox " $title " "\nInstallation to /dev/$disk finished successfully.\n\nRemove the boot media (if applicable) and reboot."
	else
		dialog_msgbox " $title " "\nInstallation FAILED (code $rc).\n\nSee ${INSTALL_LOG:-the install log} for details."
	fi
	return "$rc"
}

# ---- flash bootloader only --------------------------------------------------

# Block devices u-boot can be written to (SD/eMMC whole-disks). The SoC bootrom
# only loads u-boot from SD/eMMC (or SPI/MTD, offered separately) - never from
# NVMe/SATA/USB - so only mmcblk* whole devices are listed (boot0/boot1 hw
# partitions skipped). Emits "<name>\t<human size>\t<note>" per line.
partitioner_uboot_block_targets() {
	local root_disk emmc d name secs
	root_disk="$(partitioner_root_disk)"
	emmc="$(partitioner_emmc_device)"; emmc="${emmc#/dev/}"
	for d in /sys/block/mmcblk[0-9]; do
		[[ -e "$d" ]] || continue
		name="$(basename "$d")"
		secs="$(cat "$d/size" 2>/dev/null || echo 0)"
		local note="SD"; [[ "$name" == "$emmc" ]] && note="eMMC"
		[[ "$name" == "$root_disk" ]] && note="$note, running root"
		printf '%s\t%s\t%s\n' "$name" \
			"$(numfmt --to=iec --suffix=B $(( secs * 512 )) 2>/dev/null || echo $(( secs / 2 ))K)" "$note"
	done
}

# UFS general LU (bare name) u-boot can be flashed to: the board has a UFS
# writer and the module a boot LU. Empty otherwise.
partitioner_ufs_flash_target() {
	[[ "$(type -t write_uboot_platform_ufs)" == function ]] || return 0
	local blk cls
	while read -r blk cls; do
		[[ "$cls" == general && -n "$(install_ufs_boot_lun "$blk")" ]] && { echo "$blk"; return 0; }
	done < <(install_ufs_luns)
}

partitioner_ufs_no_room_msg() {
	echo "/dev/$1 holds no Armbian install with room for u-boot: it has no partitions, or one starts inside the area reserved for u-boot (16MiB, or BOOTLOADER_RESERVED_MIB when larger), as installs made before that reserve do. Install Armbian to the UFS: that writes the bootloader too."
}

# Standalone "flash the bootloader only" flow: write the RUNNING system's u-boot
# to SPI/MTD or an SD/eMMC device, without partitioning or touching any rootfs.
# For bringup scenarios (e.g. running from NVMe, initial boot via Maskrom/ramboot)
# where you just need u-boot on internal flash or the SD - the old armbian-install
# could do this; the new one only did it as part of a full install. Reuses the
# same install_write_bootloader path the installer uses, so it's no riskier than
# the install's bootloader step.
partitioner_flash_uboot_tui() {
	local title="Armbian installer - bootloader"
	INSTALL_LOG="/var/log/armbian-install.log"
	{ : >>"$INSTALL_LOG"; } 2>/dev/null || INSTALL_LOG=/dev/stderr

	local bl="${BOOTLOADER_NAME:-u-boot}"
	local mtd_list; mtd_list="$(partitioner_mtd_list)"
	local -a menu=()
	[[ "$(type -t write_uboot_platform_mtd)" == function && -n "$mtd_list" ]] \
		&& menu+=("mtd" "SPI / on-board flash ($bl)")
	local ufs_disk; ufs_disk="$(partitioner_ufs_flash_target)"
	[[ -n "$ufs_disk" ]] && menu+=("ufs" "UFS: idblock on $(install_ufs_boot_lun "$ufs_disk"), $bl on /dev/$ufs_disk")
	if [[ "$(type -t write_uboot_platform)" == function ]]; then
		local name size note
		while IFS=$'\t' read -r name size note; do
			[[ -n "$name" ]] || continue
			menu+=("$name" "/dev/$name   $size   ($note)")
		done < <(partitioner_uboot_block_targets)
	fi

	if [[ ${#menu[@]} -eq 0 ]]; then
		dialog_msgbox " $title " "\nThis board has no writable u-boot target: no SPI/MTD flash, no UFS boot LU, and no board u-boot hook for SD/eMMC."
		return "$INSTALL_EX_BOOTLOADER"
	fi

	local sel
	sel=$(dialog_menu " $title " "\nWrite the running system's $bl (bootloader) to:" 0 78 10 -- "${menu[@]}")
	[[ -z "$sel" ]] && return "$INSTALL_EX_OK"

	local mode target warn ufs_boot=""
	if [[ "$sel" == "mtd" ]]; then
		mode="mtd"; target="/dev/${mtd_list%% *}"; warn="the on-board SPI / MTD flash"
	elif [[ "$sel" == "ufs" ]]; then
		if ! install_ufs_uboot_room "$ufs_disk"; then
			dialog_msgbox " $title " "\n$(partitioner_ufs_no_room_msg "$ufs_disk")"
			return "$INSTALL_EX_USAGE"
		fi
		ufs_boot="$(install_ufs_boot_lun "$ufs_disk")"
		mode="ufs"; target="/dev/$ufs_disk"; warn="the UFS ($ufs_boot and /dev/$ufs_disk)"
	else
		mode="sd"; target="/dev/$sel"; warn="$target"
	fi

	if ! dialog_yesno " WARNING " "\nThis will OVERWRITE the bootloader ($bl) on:\n\n  $warn\n\nwith $bl from the running system. Your OS install and data are not touched.\n\nProceed?" "Flash bootloader" "Cancel" 13 74; then
		return "$INSTALL_EX_OK"
	fi

	local rc_file; rc_file="$(mktemp)"
	{
		install_write_bootloader "$mode" "$target" "/" "${DIR:-/usr/lib/u-boot}" "$mtd_list" "$ufs_boot"
		echo "$?" >"$rc_file"
	} 2>>"$INSTALL_LOG" | dialog_gauge " $title " "\nWriting $bl to $warn - please wait..." 9 74
	local rc; rc="$(cat "$rc_file")"; rm -f "$rc_file"

	if [[ "$rc" == "0" ]]; then
		dialog_msgbox " $title " "\nBootloader ($bl) written to $warn successfully."
	else
		dialog_msgbox " $title " "\nFlashing FAILED (code $rc).\n\nSee ${INSTALL_LOG:-the install log} for details."
	fi
	return "$rc"
}

# Kinds of the detected install targets in detection order, e.g. "UFS / SD",
# for the install entry of the action picker.
partitioner_target_kinds() {
	local name role kind out=""
	while IFS=$'\t' read -r name role _; do
		[[ -n "$name" ]] || continue
		kind="$(partitioner_disk_kind "$name" "$role")"
		[[ " / $out / " == *" / $kind / "* ]] || out="${out:+$out / }$kind"
	done <<<"$1"
	echo "$out"
}

# Top-level action picker for the interactive installer: full install vs the
# standalone bootloader flash. Built from what is ACTUALLY actionable on this
# machine - so a board with no spare install target (e.g. booting from SPI with
# root on NVMe, nothing left to install onto) just offers the u-boot update, and
# a board that can only install (x86, no u-boot) goes straight to install. Only
# shows the menu when both are possible; runs the single option directly otherwise.
partitioner_menu() {
	local title="Armbian installer"
	local root_disk; root_disk="$(partitioner_root_disk)"

	local -a menu=(); local nact=0
	local records; records="$(install_detect_targets "$root_disk")"
	if [[ -n "$records" ]]; then
		menu+=("install" "Install Armbian to a disk ($(partitioner_target_kinds "$records"))"); ((nact++))
	fi
	if [[ "$(type -t write_uboot_platform)" == function || "$(type -t write_uboot_platform_mtd)" == function \
		|| "$(type -t write_uboot_platform_ufs)" == function ]]; then
		menu+=("bootloader" "Flash / update the bootloader (${BOOTLOADER_NAME:-u-boot}) only"); ((nact++))
	fi

	local act
	if [[ "$nact" -eq 0 ]]; then
		partitioner_tui; return "$?"                # nothing to flash & no target -> install shows its "no targets" msg
	elif [[ "$nact" -eq 1 ]]; then
		act="${menu[0]}"                            # only one action possible -> run it, skip the pointless menu
	else
		act=$(dialog_menu " $title " "\nWhat would you like to do?" 0 78 4 -- "${menu[@]}") || return "$INSTALL_EX_OK"
	fi

	case "$act" in
		install)    partitioner_tui ;;
		bootloader) partitioner_flash_uboot_tui ;;
		*)          return "$INSTALL_EX_OK" ;;
	esac
}

# True when an install in boot mode <mode> clones the btrfs root image of a
# live ISO: the engine takes the image only in install_run_scenario. A clone
# that stays encrypted needs a mode with /boot apart, as in the engine. The
# kernel must mount btrfs.
partitioner_clone_applies() {
	local mode="$1" img
	case "$mode" in uefi-dualboot|split-emmc) return 1 ;; esac
	install_fs_kernel_supported btrfs || return 1
	img="$(install_image_source)" || return 1
	case "$(install_image_mode "$img")" in
		keep|rekey) install_crypt_mode_ok "$mode" || return 1 ;;
	esac
	return 0
}

# ---- non-interactive CLI ----------------------------------------------------

partitioner_cli_install() {
	# partitioner_cli_install --target /dev/X --boot MODE --fs FS [--size GiB] [--replace /dev/Xn[,/dev/Xm]] [crypt flags] [--progress] [--yes]
	# The crypt flags set the build framework's CRYPTROOT_* switches; those
	# can also come from the environment.
	# --progress: stdout carries only the percentages, one per line, as clone
	# --progress. With --security-key, also "touch create|confirm|done" lines.
	# The other messages go to stderr.
	local target="" boot="" fs="" assume_yes=0 size_gib=0 pwfile="" replace="" info=1
	INSTALL_LOG="/var/log/armbian-install.log"
	while [[ $# -gt 0 ]]; do
		case "$1" in
			--target) [[ $# -ge 2 ]] || { echo "armbian-install: --target requires a value" >&2; return "$INSTALL_EX_USAGE"; }; target="$2"; shift 2 ;;
			--boot)   [[ $# -ge 2 ]] || { echo "armbian-install: --boot requires a value" >&2; return "$INSTALL_EX_USAGE"; }; boot="$2"; shift 2 ;;
			--fs)     [[ $# -ge 2 ]] || { echo "armbian-install: --fs requires a value" >&2; return "$INSTALL_EX_USAGE"; }; fs="$2"; shift 2 ;;
			--size)   [[ $# -ge 2 ]] || { echo "armbian-install: --size requires a value" >&2; return "$INSTALL_EX_USAGE"; }; size_gib="$2"; shift 2 ;;
			--replace) [[ $# -ge 2 ]] || { echo "armbian-install: --replace requires a value" >&2; return "$INSTALL_EX_USAGE"; }; replace="$2"; shift 2 ;;
			--encrypt) CRYPTROOT_ENABLE=yes INSTALL_IMAGE_DECRYPT=no; shift ;;
			--no-encrypt) CRYPTROOT_ENABLE=no INSTALL_IMAGE_DECRYPT=yes; shift ;;
			--autounlock) CRYPTROOT_AUTOUNLOCK=yes; shift ;;
			--ssh-unlock) CRYPTROOT_SSH_UNLOCK=yes; shift ;;
			--security-key) CRYPTROOT_SECURITY_KEY=yes; shift ;;
			--passphrase-file|--ssh-unlock-port|--ssh-unlock-keys|--mapper|--luks-params|--recovery-key-file)
				[[ $# -ge 2 ]] || { echo "armbian-install: $1 requires a value" >&2; return "$INSTALL_EX_USAGE"; }
				case "$1" in
					--passphrase-file) pwfile="$2" ;;
					--ssh-unlock-port) CRYPTROOT_SSH_UNLOCK_PORT="$2" ;;
					--ssh-unlock-keys) CRYPTROOT_SSH_UNLOCK_KEYS="$2" ;;
					--mapper)          CRYPTROOT_MAPPER="$2" ;;
					--luks-params)     CRYPTROOT_PARAMETERS="$2" ;;
					--recovery-key-file) CRYPTROOT_RECOVERY_KEY_FILE="$2" ;;
				esac
				shift 2 ;;
			--progress) info=2; INSTALL_KEY_EVENTS=1; shift ;;
			--yes|-y) assume_yes=1; shift ;;
			*) echo "armbian-install: unknown argument '$1'" >&2; return "$INSTALL_EX_USAGE" ;;
		esac
	done

	if [[ "${CRYPTROOT_SECURITY_KEY:-no}" == yes && "${CRYPTROOT_ENABLE:-no}" != yes ]]; then
		echo "armbian-install: --security-key needs --encrypt" >&2
		return "$INSTALL_EX_USAGE"
	fi
	[[ -b "$target" ]] || { echo "armbian-install: --target must be a block device" >&2; return "$INSTALL_EX_NODEV"; }
	# Default: btrfs when the install clones the btrfs root image of a live ISO, else ext4.
	if [[ -z "$fs" ]]; then
		if partitioner_clone_applies "$boot"; then fs=btrfs; else fs=ext4; fi
	fi
	[[ -z "$replace" || "$boot" == uefi-dualboot ]] || { echo "armbian-install: --replace works only with --boot uefi-dualboot" >&2; return "$INSTALL_EX_USAGE"; }
	if [[ "${CRYPTROOT_ENABLE:-no}" == yes ]]; then
		install_crypt_mode_ok "$boot" \
			|| { echo "armbian-install: --encrypt does not work with --boot $boot: it needs /boot apart from the root" >&2; return "$INSTALL_EX_USAGE"; }
		if [[ -n "$pwfile" ]]; then
			# The whole file is the passphrase, less one trailing newline.
			[[ -r "$pwfile" ]] || { echo "armbian-install: cannot read $pwfile" >&2; return "$INSTALL_EX_USAGE"; }
			CRYPTROOT_PASSPHRASE="$(cat "$pwfile")"
		fi
		install_crypt_defaults
		if [[ "$CRYPTROOT_AUTOUNLOCK" != yes && -z "${CRYPTROOT_PASSPHRASE:-}" ]]; then
			if [[ -t 0 ]]; then
				local pw2
				read -r -s -p "LUKS passphrase: " CRYPTROOT_PASSPHRASE; echo >&2
				read -r -s -p "Again: " pw2; echo >&2
				[[ -n "$CRYPTROOT_PASSPHRASE" && "$CRYPTROOT_PASSPHRASE" == "$pw2" ]] \
					|| { echo "armbian-install: the passphrases are empty or differ" >&2; return "$INSTALL_EX_USAGE"; }
			else
				echo "armbian-install: --encrypt needs --passphrase-file, CRYPTROOT_PASSPHRASE or --autounlock" >&2
				return "$INSTALL_EX_USAGE"
			fi
		fi
		export CRYPTROOT_ENABLE CRYPTROOT_PASSPHRASE CRYPTROOT_AUTOUNLOCK CRYPTROOT_SSH_UNLOCK CRYPTROOT_SSH_UNLOCK_PORT CRYPTROOT_SSH_UNLOCK_KEYS CRYPTROOT_MAPPER CRYPTROOT_PARAMETERS CRYPTROOT_SECURITY_KEY CRYPTROOT_RECOVERY_KEY_FILE
	fi
	# The checks and the engine use kernel names, so resolve /dev/disk/by-id
	# or by-path links.
	local given="$target"
	target="$(readlink -f "$target")"
	case "$boot" in uefi|uefi-dualboot|bios|emmc|sd|mtd|spi|standalone|ufs|native|split-emmc) ;; *) echo "armbian-install: --boot must be one of uefi|uefi-dualboot|bios|emmc|sd|mtd|spi|standalone|ufs|native|split-emmc" >&2; return "$INSTALL_EX_USAGE" ;; esac
	case "$fs"   in ext4|btrfs|f2fs) ;;     *) echo "armbian-install: --fs must be one of ext4|btrfs|f2fs" >&2; return "$INSTALL_EX_USAGE" ;; esac
	[[ -f "$INSTALL_EXCLUDE" ]] || { echo "armbian-install: exclude list $INSTALL_EXCLUDE missing" >&2; return "$INSTALL_EX_TRANSFER"; }

	if [[ "$assume_yes" -ne 1 ]]; then
		echo "armbian-install: refusing to modify $target without --yes" >&2
		return "$INSTALL_EX_USAGE"
	fi
	! install_disk_in_use "$target" || { echo "armbian-install: $target is in use (mounted, swap, or lsblk failed) - refusing to modify it" >&2; return "$INSTALL_EX_USAGE"; }
	if [[ "$boot" == standalone || ( "$boot" == spi && -n "${BOOTLOADER_BOOTS_FROM:-}" ) ]]; then
		# Same gate as the TUI: u-boot must load /boot from the target's role.
		local records role
		records="$(install_detect_targets "$(partitioner_root_disk)")" \
			|| { echo "armbian-install: could not list the install targets" >&2; return "$INSTALL_EX_NODEV"; }
		role="$(awk -F'\t' -v d="${target#/dev/}" '$1 == d { print $2 }' <<<"$records")"
		if [[ -z "$role" || " ${BOOTLOADER_BOOTS_FROM:-} " != *" $role "* ]]; then
			echo "armbian-install: --boot $boot needs a disk ${BOOTLOADER_NAME:-u-boot} boots from (BOOTLOADER_BOOTS_FROM='${BOOTLOADER_BOOTS_FROM:-}', $target is '${role:-not a target}')" >&2
			return "$INSTALL_EX_USAGE"
		fi
	fi
	local emmc=""
	if [[ "$boot" == split-emmc ]]; then
		# Refuse before partitioner_ensure_fs_tool, which may install packages.
		emmc="$(partitioner_emmc_device)"
		[[ -n "$emmc" ]] || { echo "armbian-install: --boot split-emmc needs an eMMC, none detected" >&2; return "$INSTALL_EX_NODEV"; }
		[[ "$emmc" != "$target" ]] || { echo "armbian-install: --boot split-emmc target must differ from the eMMC ($emmc)" >&2; return "$INSTALL_EX_USAGE"; }
		! install_disk_in_use "$emmc" || { echo "armbian-install: --boot split-emmc would erase the eMMC ($emmc), which is in use (mounted, swap, or lsblk failed)" >&2; return "$INSTALL_EX_USAGE"; }
	fi
	if ! partitioner_ensure_fs_tool "$fs" 0 >&"$info"; then
		echo "armbian-install: the packages for a $fs root are unavailable: $(partitioner_fs_packages "$fs" | xargs)" >&2
		return "$INSTALL_EX_TOOL"
	fi
	if [[ "${CRYPTROOT_ENABLE:-no}" == yes ]] && ! partitioner_ensure_crypt_tools 0 >&"$info"; then
		echo "armbian-install: the packages for an encrypted root are unavailable: $(install_crypt_packages | xargs)" >&2
		return "$INSTALL_EX_TOOL"
	fi
	# A package install takes a while. Stop if the given link points elsewhere now.
	[[ "$(readlink -f "$given")" == "$target" && -b "$target" ]] \
		|| { echo "armbian-install: $given no longer points at $target - refusing to continue" >&2; return "$INSTALL_EX_NODEV"; }

	if [[ "$boot" == uefi-dualboot ]]; then
		if [[ -n "$replace" ]]; then
			local -a rparts
			local rp linux resolved=""
			IFS=, read -r -a rparts <<<"$replace"
			linux="$(install_linux_parts "$target" | cut -f1)"
			for rp in "${rparts[@]}"; do
				rp="$(readlink -f "$rp")"
				grep -qxF "$rp" <<<"$linux" \
					|| { echo "armbian-install: --replace $rp is not a Linux partition on $target" >&2; return "$INSTALL_EX_USAGE"; }
				resolved+="${resolved:+,}$rp"
			done
			replace="$resolved"
			echo "Installing Armbian alongside Windows on $target in place of $replace ($fs)..." >&"$info"
			install_run_dualboot "$target" "$fs" "$INSTALL_EXCLUDE" 0 "$replace"
		else
			[[ "$size_gib" =~ ^[0-9]+$ && "$size_gib" -gt 0 ]] || { echo "armbian-install: --size <GiB> or --replace <partition> is required for uefi-dualboot" >&2; return "$INSTALL_EX_USAGE"; }
			local want=$(( size_gib * 1024 * 1024 * 1024 ))
			# Explain up-front (before touching the disk) if Windows can't be shrunk.
			if install_dualboot_needs_shrink "$target" "$want"; then
				local blocker
				if ! blocker="$(install_dualboot_blocker "$target")"; then
					echo "$blocker" >&2
					return "$INSTALL_EX_USAGE"
				fi
			fi
			echo "Installing Armbian alongside Windows on $target (${size_gib}GiB, $fs)..." >&"$info"
			install_run_dualboot "$target" "$fs" "$INSTALL_EXCLUDE" "$want"
		fi
	elif [[ "$boot" == split-emmc ]]; then
		echo "Installing Armbian: boot on $emmc (eMMC), root on $target ($fs), data at /emmc_storage..." >&"$info"
		install_run_split "$emmc" "$target" "$fs" "$INSTALL_EXCLUDE"
	else
		if [[ "$boot" == mtd ]]; then
			export INSTALL_MTD_LIST="$(partitioner_mtd_list)"
			[[ -n "$INSTALL_MTD_LIST" ]] || { echo "armbian-install: --boot mtd but no MTD/SPI device found (need mtdblock or /proc/mtd spl/boot)" >&2; return "$INSTALL_EX_NODEV"; }
			echo "Installing Armbian: boot on MTD/SPI [$INSTALL_MTD_LIST], root on $target ($fs)..." >&"$info"
		elif [[ "$boot" == ufs ]]; then
			install_ufs_luns | grep -qx "${target#/dev/} general" \
				|| { echo "armbian-install: --boot ufs needs the UFS general LU as target, $target is not" >&2
					install_ufs_unprovisioned && echo "armbian-install: $(partitioner_ufs_blank_msg)" >&2
					return "$INSTALL_EX_USAGE"; }
			export INSTALL_UFS_BOOT_LUN="$(install_ufs_boot_lun "${target#/dev/}")"
			[[ -n "$INSTALL_UFS_BOOT_LUN" ]] || { echo "armbian-install: --boot ufs but no UFS boot LU found" >&2; return "$INSTALL_EX_NODEV"; }
			echo "Installing Armbian: idblock on UFS boot LU $INSTALL_UFS_BOOT_LUN, root on $target ($fs)..." >&"$info"
		else
			echo "Installing Armbian to $target ($boot, $fs)..." >&"$info"
		fi
		install_run_scenario "$boot" "$target" "$fs" "$INSTALL_EXCLUDE"
	fi
	local rc=$?
	[[ "$rc" == 0 ]] && echo "Done." >&"$info" || echo "Failed (code $rc). See ${INSTALL_LOG:-install log}." >&2
	if [[ "$rc" == 0 && -n "${INSTALL_RECOVERY_KEY:-}" && -z "${CRYPTROOT_RECOVERY_KEY_FILE:-}" ]]; then
		echo "Recovery key (it unlocks without the security key, keep it safe): $INSTALL_RECOVERY_KEY" >&2
	fi
	return "$rc"
}

# Non-interactive bootloader flash - the CLI counterpart of partitioner_flash_uboot_tui:
#   armbian-install bootloader --target <mtd|ufs|/dev/mmcblkN> --yes
# Writes the running system's u-boot to SPI/MTD, the UFS or an SD/eMMC device, no rootfs.
# Refuses to write without --yes (it overwrites the bootloader).
partitioner_cli_flash() {
	local target="" assume_yes=0
	INSTALL_LOG="/var/log/armbian-install.log"
	while [[ $# -gt 0 ]]; do
		case "$1" in
			--target) [[ $# -ge 2 ]] || { echo "armbian-install bootloader: --target requires a value" >&2; return "$INSTALL_EX_USAGE"; }
				target="$2"; shift 2 ;;
			--yes|-y) assume_yes=1; shift ;;
			*) echo "armbian-install bootloader: unknown option '$1'" >&2; return "$INSTALL_EX_USAGE" ;;
		esac
	done
	[[ -n "$target" ]] || { echo "armbian-install bootloader: --target <mtd|ufs|/dev/mmcblkN> required" >&2; return "$INSTALL_EX_USAGE"; }

	local bl="${BOOTLOADER_NAME:-u-boot}" mtd_list mode dev shown ufs_boot=""
	mtd_list="$(partitioner_mtd_list)"
	if [[ "$target" == "mtd" ]]; then
		[[ "$(type -t write_uboot_platform_mtd)" == function && -n "$mtd_list" ]] \
			|| { echo "armbian-install bootloader: no SPI/MTD u-boot target on this board" >&2; return "$INSTALL_EX_BOOTLOADER"; }
		mode="mtd"; dev="/dev/${mtd_list%% *}"; shown="the on-board SPI / MTD flash"
	elif [[ "$target" == "ufs" ]]; then
		local ufs_disk; ufs_disk="$(partitioner_ufs_flash_target)"
		[[ -n "$ufs_disk" ]] \
			|| { echo "armbian-install bootloader: no UFS u-boot target on this board (needs write_uboot_platform_ufs, a UFS boot LU and a general LU)" >&2; return "$INSTALL_EX_BOOTLOADER"; }
		install_ufs_uboot_room "$ufs_disk" \
			|| { echo "armbian-install bootloader: $(partitioner_ufs_no_room_msg "$ufs_disk")" >&2; return "$INSTALL_EX_USAGE"; }
		ufs_boot="$(install_ufs_boot_lun "$ufs_disk")"
		mode="ufs"; dev="/dev/$ufs_disk"; shown="the UFS ($ufs_boot and $dev)"
	else
		[[ "$(type -t write_uboot_platform)" == function ]] \
			|| { echo "armbian-install bootloader: board has no write_uboot_platform hook" >&2; return "$INSTALL_EX_BOOTLOADER"; }
		# Only whole SD/eMMC disks - u-boot is dd'd at fixed offsets, so a partition
		# or a non-boot disk (NVMe/SATA/USB) would get its partition table clobbered.
		[[ "$target" =~ ^/dev/mmcblk[0-9]+$ ]] \
			|| { echo "armbian-install bootloader: '$target' is not an SD/eMMC whole device (expected /dev/mmcblkN, 'mtd' or 'ufs')" >&2; return "$INSTALL_EX_USAGE"; }
		[[ -b "$target" ]] || { echo "armbian-install bootloader: '$target' is not a block device" >&2; return "$INSTALL_EX_USAGE"; }
		mode="sd"; dev="$target"; shown="$target"
	fi

	if [[ "$assume_yes" != 1 ]]; then
		echo "armbian-install bootloader: refusing to write $bl to $shown without --yes (overwrites the bootloader)." >&2
		return "$INSTALL_EX_USAGE"
	fi

	echo "Writing $bl to $shown..."
	install_write_bootloader "$mode" "$dev" "/" "${DIR:-/usr/lib/u-boot}" "$mtd_list" "$ufs_boot"
	local rc=$?
	[[ "$rc" == 0 ]] && echo "Done." || echo "Failed (code $rc). See ${INSTALL_LOG:-install log}." >&2
	return "$rc"
}

# The disk that holds a boot mount, when it is not <root_disk>: a split install
# (boot on SD, root on another disk). Clone copies one disk only.
# Mounted or only in fstab: a split install mounts its boot media with nofail.
# Returns 0 and prints the disk (split), 1 (one disk), 2 (lookup failed).
partitioner_boot_elsewhere() {
	local mp src disk
	for mp in /boot /boot/efi /boot/firmware /media/boot-media; do
		src="$(findmnt -no SOURCE --nofsroot --mountpoint "$mp" 2>/dev/null)" \
			|| src="$(findmnt --fstab -no SOURCE --mountpoint "$mp" 2>/dev/null)" || continue
		# A bind (a path): /media/boot-media is checked on its own.
		case "$src" in
			UUID=* | PARTUUID=* | LABEL=* | PARTLABEL=*)
				src="$(findfs "$src" 2>/dev/null)" || return 2 ;;
			/dev/*) ;;
			*) continue ;;
		esac
		disk="$(lsblk -nrso NAME,TYPE "$src" 2>/dev/null)" || return 2
		disk="$(awk '$2 == "disk" { print $1; exit }' <<<"$disk")"
		[[ -n "$disk" ]] || return 2
		[[ "$disk" != "$1" ]] && { echo "$disk"; return 0; }
	done
	return 1
}

# Non-interactive raw copy of the running system's disk:
#   armbian-install clone --target /dev/X [--verify] [--progress] --yes
# Copies the boot media (bootloader area, partition table, partitions) up to the
# end of the last partition. The whole target is lost. Both disks then have the
# same IDs: remove the source before the next boot.
# A target with another sector size gets a normal install of the same system.
partitioner_cli_clone() {
	local target="" verify=0 progress=0 assume_yes=0 spi=0
	INSTALL_LOG="/var/log/armbian-install.log"
	{ : >>"$INSTALL_LOG"; } 2>/dev/null || INSTALL_LOG=/dev/null
	while [[ $# -gt 0 ]]; do
		case "$1" in
			--target) [[ $# -ge 2 ]] || { echo "armbian-install clone: --target requires a value" >&2; return "$INSTALL_EX_USAGE"; }
				target="$2"; shift 2 ;;
			--verify) verify=1; shift ;;
			--progress) progress=1; shift ;;
			--spi) spi=1; shift ;;
			--yes|-y) assume_yes=1; shift ;;
			*) echo "armbian-install clone: unknown option '$1'" >&2; return "$INSTALL_EX_USAGE" ;;
		esac
	done
	[[ -b "$target" ]] || { echo "armbian-install clone: --target must be a block device" >&2; return "$INSTALL_EX_NODEV"; }
	# The checks use kernel names: resolve /dev/disk/by-id and by-path links.
	target="$(readlink -f "$target")"
	# A live ISO runs from an overlay: its medium is not an installed system.
	[[ "$(findmnt -no FSTYPE / 2>/dev/null)" != overlay ]] \
		|| { echo "armbian-install clone: the running system is a live medium, use a normal install" >&2; return "$INSTALL_EX_USAGE"; }
	local root_disk drc=0
	root_disk="$(partitioner_clone_disk)" || drc=$?
	[[ "$drc" != 2 ]] \
		|| { echo "armbian-install clone: the system is on several disks ($root_disk). Clone copies one disk: use a normal install" >&2; return "$INSTALL_EX_USAGE"; }
	[[ "$drc" == 0 && -n "$root_disk" && -b "/dev/$root_disk" ]] \
		|| { echo "armbian-install clone: cannot find the disk of the running system" >&2; return "$INSTALL_EX_NODEV"; }
	# UFS: the bootloader is on a boot LU. Clone copies the general LU only.
	if install_ufs_host_of "$root_disk" >/dev/null; then
		echo "armbian-install clone: the system is on UFS, its bootloader on a UFS boot LU. Clone copies one disk: use a normal install" >&2
		return "$INSTALL_EX_USAGE"
	fi
	local boot_disk brc=0
	boot_disk="$(partitioner_boot_elsewhere "$root_disk")" || brc=$?
	case "$brc" in
		0) echo "armbian-install clone: /boot is on /dev/$boot_disk, the system on /dev/$root_disk. Clone copies one disk: use a normal install" >&2
			return "$INSTALL_EX_USAGE" ;;
		2) echo "armbian-install clone: cannot find the disk of a boot mount (/boot, /boot/efi, /boot/firmware)" >&2
			return "$INSTALL_EX_NODEV" ;;
	esac
	# The board must start from the copy without the source media.
	local boots role
	role="$(partitioner_target_role "$target")"
	boots="$(partitioner_clone_boot "$role" "${target#/dev/}")"
	case "$boots" in
		no)
			echo "armbian-install clone: this board cannot start from $target on its own. Use a normal install: armbian-install" >&2
			return "$INSTALL_EX_USAGE" ;;
		spi)
			[[ "$spi" == 1 ]] || { echo "armbian-install clone: this board starts from $target only with ${BOOTLOADER_NAME:-u-boot} in the SPI flash. Add --spi to write it after the copy" >&2; return "$INSTALL_EX_USAGE"; } ;;
	esac
	if [[ "$assume_yes" != 1 ]]; then
		echo "armbian-install clone: refusing to overwrite all of $target without --yes" >&2
		return "$INSTALL_EX_USAGE"
	fi
	# A raw copy keeps the partition table, which counts in sectors. Another sector
	# size (a 512-byte USB disk to 4Kn UFS) needs a normal install: it copies the files.
	local ssec tsec
	ssec="$(partitioner_sector_size "/dev/$root_disk")"; tsec="$(partitioner_sector_size "$target")"
	if [[ -n "$ssec" && -n "$tsec" && "$ssec" != "$tsec" ]]; then
		local -a fb_modes=() fb_args=()
		local fb_mode fb_fs
		read -r -a fb_modes <<<"$(partitioner_modes_for "$role" "${target#/dev/}")"
		local enc=0 extra=""
		partitioner_root_encrypted || enc=$?
		case "$enc" in
			0) echo "armbian-install clone: sector size differs (source $ssec, target $tsec bytes) and the root is encrypted. Use a normal install with --encrypt" >&2
				return "$INSTALL_EX_USAGE" ;;
			1) ;;
			*) echo "armbian-install clone: sector size differs (source $ssec, target $tsec bytes) and the check for an encrypted root failed. Use a normal install: armbian-install" >&2
				return "$INSTALL_EX_USAGE" ;;
		esac
		# A normal install has no compare of the copy with the source.
		if [[ "$verify" == 1 ]]; then
			echo "armbian-install clone: sector size differs (source $ssec, target $tsec bytes): a normal install replaces the raw copy and --verify does not apply to it. Run again without --verify" >&2
			return "$INSTALL_EX_USAGE"
		fi
		# A normal install copies the root filesystem and the boot mounts only.
		extra="$(partitioner_clone_extra_mounts "$root_disk" "$(stat -c %d / 2>/dev/null)")" \
			|| { echo "armbian-install clone: sector size differs (source $ssec, target $tsec bytes) and the list of mounts failed. Use a normal install: armbian-install" >&2; return "$INSTALL_EX_USAGE"; }
		if [[ -n "$extra" ]]; then
			echo "armbian-install clone: sector size differs (source $ssec, target $tsec bytes). A normal install does not copy these filesystems of /dev/$root_disk: $(xargs <<<"$extra"). Copy them by hand after a normal install: armbian-install" >&2
			return "$INSTALL_EX_USAGE"
		fi
		extra="$(partitioner_clone_unmounted_parts "$root_disk")" \
			|| { echo "armbian-install clone: sector size differs (source $ssec, target $tsec bytes) and the list of block devices failed. Use a normal install: armbian-install" >&2; return "$INSTALL_EX_USAGE"; }
		if [[ -n "$extra" ]]; then
			echo "armbian-install clone: sector size differs (source $ssec, target $tsec bytes). A normal install does not copy these unmounted filesystems of /dev/$root_disk: $(xargs <<<"$extra"). Copy them by hand after a normal install: armbian-install" >&2
			return "$INSTALL_EX_USAGE"
		fi
		extra="$(partitioner_root_other_subvols)" \
			|| { echo "armbian-install clone: sector size differs (source $ssec, target $tsec bytes) and the list of btrfs subvolumes failed. Use a normal install: armbian-install" >&2; return "$INSTALL_EX_USAGE"; }
		if [[ -n "$extra" ]]; then
			echo "armbian-install clone: sector size differs (source $ssec, target $tsec bytes). A normal install does not copy the other btrfs subvolumes: $(awk '{print $NF}' <<<"$extra" | xargs). Copy them by hand after a normal install: armbian-install" >&2
			return "$INSTALL_EX_USAGE"
		fi
		fb_mode="$(partitioner_clone_fallback_mode "$spi" "${fb_modes[@]}")" \
			|| { echo "armbian-install clone: sector size differs (source $ssec, target $tsec bytes). Use a normal install: armbian-install" >&2; return "$INSTALL_EX_USAGE"; }
		fb_fs="$(findmnt -no FSTYPE / 2>/dev/null)"
		case "$fb_fs" in ext4|btrfs|f2fs) ;; *) fb_fs=ext4 ;; esac
		echo "Sector size differs (source $ssec, target $tsec bytes): a raw copy does not work. Doing a normal install (--boot $fb_mode --fs $fb_fs)." >&2
		# A raw copy freezes the source. A normal install copies the files while they change.
		echo "Stop the services that write data before the copy starts." >&2
		fb_args=(--target "$target" --boot "$fb_mode" --fs "$fb_fs" --yes)
		[[ "$progress" == 1 ]] && fb_args+=(--progress)
		# As the clone: a SPI flash that holds this u-boot already is not written.
		# INSTALL_IMAGE_CLONE=no: copy the running system, never an image set in INSTALL_IMAGE.
		INSTALL_IMAGE_CLONE=no INSTALL_MTD_KEEP=1 partitioner_cli_install "${fb_args[@]}"
		return
	fi
	local rc=0
	if [[ "$progress" == 1 ]]; then
		install_run_clone "/dev/$root_disk" "$target" "$verify" 1 || rc=$?
	else
		echo "Copying /dev/$root_disk to $target..."
		install_run_clone "/dev/$root_disk" "$target" "$verify" 3 3>/dev/null || rc=$?
	fi
	# After the copy: the bootloader to SPI, the image for the target's transport (a SATA
	# image for SATA). stdout carries only the percentages.
	# A SPI flash that holds this u-boot already is not written: the write erases the
	# saved u-boot settings on some boards.
	if [[ "$rc" == 0 && "$boots" == spi ]]; then
		local image=""
		# A declared image that is missing fails: the generic files are not the right image.
		if ! image="$(INSTALL_TARGET_TRAN="$role" install_mtd_image / "${DIR:-/usr/lib/u-boot}" 2>/dev/null)"; then
			rc="$INSTALL_EX_BOOTLOADER"
		elif install_mtd_holds "${DIR:-/usr/lib/u-boot}" "$image"; then
			echo "The SPI flash holds this ${BOOTLOADER_NAME:-u-boot} already: not written." >&2
		else
			INSTALL_TARGET_TRAN="$role" partitioner_cli_flash --target mtd --yes >&2 || rc=$?
		fi
	fi
	if [[ "$rc" == 0 ]]; then
		echo "Done. Power off, remove /dev/$root_disk, then start from $target." >&2
		# U-Boot does not scan every USB port (often not the OTG port).
		[[ "$boots" == spi && "$role" == usb ]] && echo "If it does not start, use another USB port." >&2
	else
		echo "Failed (code $rc). See ${INSTALL_LOG}." >&2
	fi
	return "$rc"
}

# ---- --api helpers (machine-readable, for scripts and tests) ----------------

partitioner_api() {
	# partitioner_api detect|plan [flags]
	local what="$1"; shift
	case "$what" in
		detect)
			install_ufs_unprovisioned && echo "armbian-install: $(partitioner_ufs_blank_msg)" >&2
			install_detect_targets "$(partitioner_root_disk)" ;;
		plan)
			local target="" boot="" fs="ext4" crypt=0
			while [[ $# -gt 0 ]]; do
				case "$1" in
					--target) target="$2"; shift 2 ;;
					--boot)   boot="$2";   shift 2 ;;
					--fs)     fs="$2";     shift 2 ;;
					--encrypt) crypt=1;    shift ;;
					*) shift ;;
				esac
			done
			local cap=0 sec=512 uefi=0
			if [[ -b "$target" ]]; then
				cap="$(blockdev --getsize64 "$target" 2>/dev/null || echo 0)"
				sec="$(cat "/sys/block/$(basename "$target")/queue/physical_block_size" 2>/dev/null || echo 512)"
			fi
			[[ "$boot" == uefi ]] && uefi=1
			install_plan_layout "$boot" "$fs" "$uefi" "$cap" "$sec" 0 "" "$crypt" ;;
		recovery-usb-list)
			# TSV: the USB stick partitions for a recovery key file (path, label, bytes).
			install_recovery_usb_list ;;
		recovery-usb)
			# --luks <device|UUID=x> --usb <partition>, recovery key on stdin or in CRYPTROOT_RECOVERY_KEY.
			# Prints the name of the key file.
			local ru_luks="" ru_usb="" ru_use="usage: armbian-install --api recovery-usb --luks <device|UUID=x> --usb <partition>"
			while [[ $# -gt 0 ]]; do
				case "$1" in
					--luks) [[ $# -ge 2 ]] || { echo "$ru_use" >&2; return "$INSTALL_EX_USAGE"; }; ru_luks="$2"; shift 2 ;;
					--usb)  [[ $# -ge 2 ]] || { echo "$ru_use" >&2; return "$INSTALL_EX_USAGE"; }; ru_usb="$2";  shift 2 ;;
					*) echo "armbian-install: unknown argument '$1'" >&2; return "$INSTALL_EX_USAGE" ;;
				esac
			done
			[[ -n "$ru_luks" && -n "$ru_usb" ]] || { echo "$ru_use" >&2; return "$INSTALL_EX_USAGE"; }
			# The key from stdin, not from the command line: a shell history keeps that.
			# On a terminal: ask, without an echo.
			if [[ -z "${CRYPTROOT_RECOVERY_KEY:-}" ]]; then
				if [[ -t 0 ]]; then
					IFS= read -rsp "Recovery key: " CRYPTROOT_RECOVERY_KEY; echo >&2
				else
					IFS= read -r CRYPTROOT_RECOVERY_KEY || [[ -n "${CRYPTROOT_RECOVERY_KEY:-}" ]]
				fi
			fi
			[[ "$ru_luks" == UUID=* ]] && ru_luks="$(blkid -U "${ru_luks#UUID=}")"
			install_recovery_usb "$ru_luks" "$ru_usb" ;;
		clone-boot)
			# Can a clone start from --target on its own: yes, spi (with clone --spi) or no.
			[[ "${1:-}" == --target && -n "${2:-}" ]] || { echo "usage: armbian-install --api clone-boot --target /dev/X" >&2; return "$INSTALL_EX_USAGE"; }
			local cb_target; cb_target="$(readlink -f "$2")"
			[[ -b "$cb_target" ]] || { echo "armbian-install: $2 is not a block device" >&2; return "$INSTALL_EX_NODEV"; }
			partitioner_clone_boot "$(partitioner_target_role "$cb_target")" "${cb_target#/dev/}" ;;
		clone-size)
			# The smallest target for clone, in bytes: the copy, and for GPT the backup table.
			# The system on several disks: clone copies one.
			local disk drc=0
			disk="$(partitioner_clone_disk)" || drc=$?
			[[ "$drc" != 2 ]] || return "$INSTALL_EX_USAGE"
			[[ "$drc" == 0 && -b "/dev/$disk" ]] || return "$INSTALL_EX_NODEV"
			# UFS, a split install, or a boot mount on an unknown disk: clone cannot copy it.
			! install_ufs_host_of "$disk" >/dev/null || return "$INSTALL_EX_USAGE"
			local brc=0
			partitioner_boot_elsewhere "$disk" >/dev/null || brc=$?
			[[ "$brc" == 1 ]] || return "$INSTALL_EX_USAGE"
			local span label sec tail=0
			read -r span label sec <<<"$(install_clone_span "$(sfdisk --json "/dev/$disk" 2>/dev/null)" "$(blockdev --getss "/dev/$disk")")"
			[[ -n "$span" ]] || return "$INSTALL_EX_NODEV"
			if [[ "$label" == gpt ]]; then tail="$(install_clone_gpt_tail "/dev/$disk" "$sec")" || return; fi
			echo "$((span + tail))" ;;
		options)
			[[ "${1:-}" == --target && -n "${2:-}" ]] || { echo "usage: armbian-install --api options --target /dev/X" >&2; return "$INSTALL_EX_USAGE"; }
			partitioner_api_options "$2" ;;
		*)
			echo "usage: armbian-install --api {detect|plan|options|clone-size|clone-boot}" >&2; return "$INSTALL_EX_USAGE" ;;
	esac
}

# The choices the TUI offers for one target, as JSON, for graphical frontends.
# It reads the disk only. A refused target gets "error" and no modes.
partitioner_api_options() {
	local target; target="$(readlink -f "$1")"
	[[ -b "$target" ]] || { echo "armbian-install: $1 is not a block device" >&2; return "$INSTALL_EX_NODEV"; }
	local disk="${target#/dev/}" records role error=""
	records="$(install_detect_targets "$(partitioner_root_disk)")" || records=""
	role="$(awk -F'\t' -v d="$disk" '$1 == d { print $2 }' <<<"$records")"
	if [[ -z "$role" ]]; then
		error="$target is not an install target"
	elif install_disk_in_use "$target"; then
		error="$target is in use: it is mounted, holds swap, or lsblk failed on it"
	fi

	local -a modes=() fs=(ext4)
	[[ -n "$error" ]] || read -r -a modes <<<"$(partitioner_modes_for "$role" "$disk")"
	install_fs_kernel_supported btrfs && fs+=(btrfs)
	install_fs_kernel_supported f2fs && fs+=(f2fs)
	# The first file system is the default. A live ISO clones its btrfs image.
	# A btrfs root: the target matches the running system.
	if [[ " ${fs[*]} " == *" btrfs "* ]] && { install_image_source >/dev/null || [[ "$(partitioner_root_fstype)" == btrfs ]]; }; then
		fs=(btrfs "${fs[@]/btrfs/}")
		read -r -a fs <<<"${fs[*]}"
	fi

	local m crypt modes_json="[]"
	for m in "${modes[@]}"; do
		crypt=false; install_crypt_mode_ok "$m" && crypt=true
		modes_json="$(jq -c --arg id "$m" --arg desc "$(partitioner_mode_desc "$m")" --argjson crypt "$crypt" \
			'. + [{id: $id, desc: $desc, crypt: $crypt}]' <<<"$modes_json")"
	done

	local bitlocker=false dualboot=null
	[[ -d /sys/firmware/efi ]] && install_disk_has_bitlocker "$target" && bitlocker=true
	[[ " ${modes[*]} " == *" uefi-dualboot "* ]] && dualboot="$(partitioner_api_dualboot "$target")"

	local security_key=false
	install_security_key_offered && security_key=true
	# encrypt: the default of the encryption question, as in the TUI.
	local encrypt=false
	partitioner_source_encrypted && encrypt=true
	jq -n --arg target "$target" --arg role "$role" --arg error "$error" \
		--argjson security_key "$security_key" --argjson encrypt "$encrypt" \
		--argjson size "$(blockdev --getsize64 "$target" 2>/dev/null || echo 0)" \
		--argjson modes "$modes_json" --argjson bitlocker "$bitlocker" --argjson dualboot "$dualboot" \
		'{target: $target, role: $role, size: $size, error: $error, modes: $modes,
			fs: $ARGS.positional, bitlocker: $bitlocker, dualboot: $dualboot,
			security_key: $security_key, encrypt: $encrypt}' --args "${fs[@]}"
}

# The dual-boot facts of a disk with Windows, as JSON. min_new_mib is the
# smallest --size that holds the running system: its used space plus 25 %
# and 1 GiB. An encrypted root needs 2 GiB more for /boot. max_new_mib is the
# largest --size: the largest free region, or the free space after Windows
# plus what Windows can give (8 GiB over the NTFS minimum, as the engine).
# blocker is the text that tells why Windows cannot shrink, empty when it can.
# after_windows_mib is the free space right after Windows: a shrink adds to it, so
# Windows gets smaller by --size minus this.
partitioner_api_dualboot() {
	local disk="$1" free_mib max_mib min_mib used_mib win blocker groups="[]" tail_mib=0 span after
	used_mib="$(df -B1M --output=used / 2>/dev/null | tail -n 1 | tr -dc 0-9)"
	min_mib=$(( ${used_mib:-0} * 5 / 4 + 1024 ))
	# Windows first: parted (the free-space probe) can make udev probe the disk again, and
	# lsblk shows no file system types until it is done.
	win="$(install_detect_windows "$disk" 2>/dev/null | sed -n 's/^windows=//p')"
	blocker="$(install_dualboot_blocker "$disk")"
	free_mib="$(install_largest_free_mib "$disk")"
	max_mib="${free_mib:-0}"
	if [[ -n "$win" ]] && span="$(install_part_span "$disk" "$win")"; then
		after="$(install_free_region_at "$disk" "${span##* }")" && tail_mib=$(( ${after##* } - ${after%% *} ))
	fi
	if [[ -z "$blocker" && -n "$win" && -n "$span" ]]; then
		local wsize wmin shrink_mib
		wsize="$(blockdev --getsize64 "$win" 2>/dev/null || echo 0)"
		wmin="$(install_windows_min_bytes "$win")"
		if (( wmin > 0 )); then
			shrink_mib=$(( (wsize - wmin) / 1048576 - 8192 ))
			(( shrink_mib < 0 )) && shrink_mib=0
			# The engine frees 18 MiB more than --size.
			(( tail_mib + shrink_mib - 18 > max_mib )) && max_mib=$(( tail_mib + shrink_mib - 18 ))
		fi
	fi
	# The free-space probes above can start a udev probe: wait, then read the Linux file systems.
	udevadm settle >/dev/null 2>&1 || true
	local parts bytes fstypes
	while IFS=$'\t' read -r parts bytes fstypes; do
		[[ -n "$parts" ]] || continue
		groups="$(jq -c --arg p "$parts" --argjson b "$bytes" --arg f "$fstypes" \
			'. + [{parts: ($p | split(",")), size: $b, fs: ($f | split("+") | map(select(. != "-")))}]' <<<"$groups")"
	done < <(install_linux_groups "$disk")
	jq -n --arg windows "$win" --argjson free "$free_mib" --argjson min "$min_mib" --argjson max "$max_mib" \
		--argjson after "$tail_mib" --arg blocker "$blocker" --argjson replace "$groups" \
		'{windows: $windows, free_mib: $free, after_windows_mib: $after, min_new_mib: $min, max_new_mib: $max, blocker: $blocker, replace: $replace}'
}

partitioner_help() {
	# editorconfig-checker-disable
	cat <<-EOF
	Armbian installer - transfer the running system to internal storage.

	Interactive:
	  armbian-install

	Non-interactive:
	  armbian-install --target /dev/sdX --boot <mode> --fs <fs> --yes
	    --boot   uefi | uefi-dualboot | bios | emmc | sd | mtd | spi | standalone | ufs | native | split-emmc
	             native: full self-contained install on a board with no
	                     u-boot/EFI/GRUB (e.g. Raspberry Pi) - target boots on
	                     its own, no other media needed
	             split-emmc: boot from eMMC, root on --target (NVMe/SATA/USB),
	                         eMMC remainder mounted at /emmc_storage
	             standalone: full self-contained install on --target, for boards
	                         whose bootloader loads /boot from that disk
	                         (BOOTLOADER_BOOTS_FROM) - current media untouched
	    --fs     ext4 | btrfs | f2fs. Default: btrfs when the install clones
	             the btrfs root image of a live ISO (fastest), else ext4.
	             uefi-dualboot and split-emmc copy the files
	    --size   GiB for Armbian (uefi-dualboot only): free space first,
	             then space from shrinking Windows
	    --replace <partition>[,<partition>...]
	             uefi-dualboot only: install in place of these adjacent
	             partitions of another Linux install (erased); Windows is
	             not changed
	    --progress  only the percentages on stdout, one per line, and with
	                --security-key "touch create|confirm|done" lines;
	                the other messages go to stderr
	    --yes    required to actually modify the target

	Encrypted root (LUKS), as the build framework's CRYPTROOT_* switches.
	/boot stays on its own unencrypted partition. Not with sd.
	    --encrypt                 CRYPTROOT_ENABLE=yes
	    --no-encrypt              no encryption, also from the LUKS root image of a live ISO
	    --passphrase-file <file>  CRYPTROOT_PASSPHRASE; asked when not given
	    --autounlock              CRYPTROOT_AUTOUNLOCK=yes: a new keyfile in the
	                              initramfs unlocks the root; no passphrase
	    --ssh-unlock              CRYPTROOT_SSH_UNLOCK=yes: dropbear in the initramfs
	    --ssh-unlock-port <port>  CRYPTROOT_SSH_UNLOCK_PORT (default 2022)
	    --ssh-unlock-keys <file>  CRYPTROOT_SSH_UNLOCK_KEYS (default /root/.ssh/authorized_keys)
	    --mapper <name>           CRYPTROOT_MAPPER (default armbian-root)
	    --luks-params "<opts>"    CRYPTROOT_PARAMETERS (default --pbkdf pbkdf2)
	    --security-key            CRYPTROOT_SECURITY_KEY=yes: a FIDO2 security key
	                              (touch) unlocks the root; with --autounlock no
	                              keyfile stays. Prints a recovery key.
	    --recovery-key-file <file>  CRYPTROOT_RECOVERY_KEY_FILE: write the
	                              recovery key there, not to stderr

	Recovery key file on a USB stick (the boot uses it without the security key):
	  armbian-install --api recovery-usb-list
	  armbian-install --api recovery-usb --luks UUID=<uuid> --usb /dev/sdX1
	  (it asks for the recovery key, or reads it from stdin; a new stick
	  revokes the older ones)
	A lost recovery key: systemd-cryptenroll --wipe-slot=recovery <device>

	Encrypted NVMe install, passphrase asked:
	  armbian-install --target /dev/nvme0n1 --boot spi --fs ext4 --encrypt --yes

	Dual-boot with Windows 10/11 (UEFI):
	  armbian-install --target /dev/sdX --boot uefi-dualboot --fs ext4 --size 32 --yes
	  armbian-install --target /dev/nvme0n1 --boot uefi-dualboot --fs btrfs --replace /dev/nvme0n1p5 --encrypt --yes

	Flash the bootloader (u-boot) only - no partitioning, no rootfs:
	  armbian-install bootloader --target mtd --yes            # to SPI/MTD
	  armbian-install bootloader --target ufs --yes            # to the UFS boot LU
	  armbian-install bootloader --target /dev/mmcblk1 --yes   # to SD/eMMC
	    writes the running system's u-boot; the interactive TUI offers it too

	Copy this system as it is (raw copy of the boot media) - all of the target is lost:
	  armbian-install clone --target /dev/mmcblk1 --yes [--verify] [--progress] [--spi]
	    copies up to the end of the last partition; then power off and remove
	    the source media, because both disks have the same IDs
	    refused when the board cannot start from the target on its own;
	    --spi writes ${BOOTLOADER_NAME:-u-boot} to the SPI flash after the copy, where the
	    board needs it to start from the target (e.g. NVMe)
	    a target with another sector size (e.g. 4Kn UFS) gets a normal install
	    of the same system; not with an encrypted root, --verify or other
	    data filesystems or partitions on the source disk

	Machine-readable:
	  armbian-install --api detect
	  armbian-install --api clone-size                         # smallest clone target, bytes
	  armbian-install --api clone-boot --target /dev/nvme0n1   # clone starts there: yes, spi or no
	  armbian-install --api plan --target /dev/sdX --boot uefi --fs ext4
	  armbian-install --api options --target /dev/sdX
	    JSON: the boot modes, filesystems and dual-boot choices for the disk
	EOF
	# editorconfig-checker-enable
}

# ---- dispatch ---------------------------------------------------------------

module_partitioner() {
	# Source the board u-boot hooks so install_write_bootloader can find them.
	[[ -f /usr/lib/u-boot/platform_install.sh ]] && source /usr/lib/u-boot/platform_install.sh

	local commands
	IFS=' ' read -r -a commands <<<"${module_options["module_partitioner,example"]}"

	case "$1" in
		"${commands[0]}"|"")              # run (or bare invocation) -> TUI
			partitioner_menu ;;
		"${commands[1]}")                 # install -> non-interactive
			shift; partitioner_cli_install "$@" ;;
		"${commands[2]}")                 # detect -> engine inventory
			partitioner_api detect ;;
		"${commands[3]}")                 # plan -> engine planner
			shift; partitioner_api plan "$@" ;;
		"${commands[4]}"|-h|--help)       # help
			partitioner_help ;;
		"${commands[5]}")                 # bootloader -> flash u-boot only
			shift; partitioner_cli_flash "$@" ;;
		"${commands[6]}")                 # clone -> raw copy of the boot media
			shift; partitioner_cli_clone "$@" ;;
		--target)                         # bare flags from the shim -> CLI
			partitioner_cli_install "$@" ;;
		--api)                            # bare --api from the shim
			shift; partitioner_api "$@" ;;
		*)
			partitioner_help; return "$INSTALL_EX_USAGE" ;;
	esac
}
