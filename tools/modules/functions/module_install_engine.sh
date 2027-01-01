# shellcheck shell=bash
# This is a sourced armbian-config module fragment, not a standalone script.
declare -A module_options
module_options+=(
	["module_install_engine,author"]="@igorpecovnik"
	["module_install_engine,maintainer"]="@igorpecovnik"
	["module_install_engine,feature"]="module_install_engine"
	["module_install_engine,example"]="detect plan"
	["module_install_engine,desc"]="Armbian installer engine (backend library, no UI)"
	["module_install_engine,status"]="review"
	["module_install_engine,doc_link"]="https://docs.armbian.com"
	["module_install_engine,group"]="System"
	["module_install_engine,port"]=""
	["module_install_engine,arch"]=""
)

#
# module_install_engine.sh - armbian-install backend.
#
# Pure, dialog-free, individually testable functions. Every function takes its
# inputs as explicit arguments (or on stdin) and returns data on stdout or a
# status code - nothing reaches into ambient globals. The dialog frontend
# (module_partitioner.sh) and the non-interactive CLI both call into this file;
# the bats suite under tests/bats/ sources it directly and drives the pure
# functions with fixtures.
#
# Design notes / bugs this shape fixes:
#   * install_detect_targets emits one TAB-separated record per device and never
#     space-joins names -> multi-disk concatenation (build#8738).
#   * install_plan_layout is a pure function of (boot_mode, fs, uefi, capacity,
#     sector_size, has_swap); it selects GPT when uefi | >2TiB | 4Kn and emits
#     explicit ESP/boot flags -> MBR-only & missing-boot-flag installs
#     (build#9454, #9794, #6905).
#   * install_apply_partitions lays partitions in MiB units so alignment is
#     valid on both 512-byte and 4Kn media (build#9454).
#   * install_populate_boot always populates the target /boot and
#     install_verify_boot_dir refuses an empty /boot -> unbootable installs
#     (build#10099, #10064).
#

# ---- named exit codes (replace the old scattered magic numbers) -------------
readonly INSTALL_EX_OK=0
readonly INSTALL_EX_USAGE=64          # bad arguments
readonly INSTALL_EX_NODEV=65          # no / invalid target device
readonly INSTALL_EX_NOSPACE=66        # target too small
readonly INSTALL_EX_TOOL=67           # required tool / package missing
readonly INSTALL_EX_PARTITION=68      # partitioning failed
readonly INSTALL_EX_FORMAT=69         # mkfs failed
readonly INSTALL_EX_TRANSFER=70       # rootfs copy failed
readonly INSTALL_EX_BOOTCFG=71        # boot config / fstab rewrite failed
readonly INSTALL_EX_BOOTLOADER=72     # bootloader write failed
readonly INSTALL_EX_VERIFY=73         # post-install verification failed

# Log sink. Callers may point INSTALL_LOG at a file; defaults to stderr.
INSTALL_LOG="${INSTALL_LOG:-/dev/stderr}"

install_log() {
	# install_log <LEVEL> <message...>
	local level="$1"; shift
	printf '%s [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo now)" "$level" "$*" >>"$INSTALL_LOG" 2>/dev/null || true
}

# ---- capacity / geometry helpers -------------------------------------------

# 2 TiB in bytes - the msdos/MBR addressing ceiling on 512-byte sectors.
readonly INSTALL_TWO_TIB=$(( 2 * 1024 * 1024 * 1024 * 1024 ))

install_table_type() {
	# install_table_type <is_uefi> <capacity_bytes> <sector_size> [preferred]
	# GPT when firmware is UEFI, the disk is larger than the MBR ceiling, or the
	# medium is 4Kn - these are hard requirements and override everything. When
	# none of those force the choice, honour <preferred> (gpt|msdos) if given -
	# this is how an eMMC/SD install replicates the running image's table type so
	# the board's u-boot can actually read it. Falls back to msdos. Pure - no
	# device access.
	local is_uefi="$1" cap="${2:-0}" sec="${3:-512}" preferred="${4:-}"
	if [[ "$is_uefi" == "1" || "$is_uefi" == "uefi" ]] \
		|| (( cap > INSTALL_TWO_TIB )) \
		|| (( sec == 4096 )); then
		echo "gpt"
		return 0
	fi
	case "$preferred" in
		gpt|msdos) echo "$preferred" ;;
		*)         echo "msdos" ;;
	esac
}

install_source_table_type() {
	# Echo the partition-table type (gpt|msdos) of the disk the board actually
	# boots from, or nothing if it can't be determined. An eMMC/SD install must
	# replicate this so the board's bootloader can read the result: Rockchip
	# vendor u-boot (2017.09) parses GPT only - an MBR eMMC gives endless
	# "Invalid GPT" and never finds the kernel - while Allwinner needs MBR
	# because its SPL at sector 16 (8KiB) overlaps a GPT partition-entry array.
	#
	# Prefer the device that holds /boot: that is the one u-boot reads, and it can
	# be a different disk with a different table than / (e.g. SD /boot + NVMe root).
	# Fall back to / when /boot is not its own mount. --nofsroot strips any bind or
	# subvolume suffix so lsblk gets a bare device. Impure: reads the live layout.
	local src disk ptt
	src="$(findmnt -no SOURCE --nofsroot /boot 2>/dev/null)"
	[[ "$src" == /dev/* ]] || src="$(findmnt -no SOURCE --nofsroot / 2>/dev/null)"
	[[ "$src" == /dev/* ]] || return 0
	disk="$(lsblk -no PKNAME "$src" 2>/dev/null | head -1)"
	[[ -n "$disk" ]] || return 0
	ptt="$(lsblk -ndo PTTYPE "/dev/$disk" 2>/dev/null | head -1)"
	case "$ptt" in
		gpt) echo "gpt" ;;
		dos) echo "msdos" ;;
	esac
}

# True when lsblk lists a mount point or [SWAP] for <disk> or a device under it, or fails.
install_disk_in_use() {
	local mp
	mp="$(lsblk -nro MOUNTPOINT "$1" 2>/dev/null)" \
		|| { install_log ERR "disk-in-use: lsblk failed for $1, treating it as in use"; return 0; }
	grep -q . <<<"$mp"
}

# ---- detection --------------------------------------------------------------

# Thin, overridable wrapper around lsblk so tests can inject fixtures.
_install_lsblk_raw() {
	lsblk -b -d -o NAME,TYPE,SIZE,PHY-SEC,TRAN,ROTA,MODEL --json 2>/dev/null
}

# UFS logical units of every ufshcd host, one "<blk> <class>" line each:
#   general - the install target, the largest LU of normal memory type that
#             is no boot LU (JEDEC LUN 0 on RK3576 and Qualcomm boards)
#   boot-a / boot-b - bBootLunID 1 / 2, where the BootROM reads the idblock
#   aux     - any other LU (vendor config, Qualcomm XBL/firmware), never a target
# The class comes from the unit descriptor in sysfs, with the LUN number as
# fallback on kernels without it. [host] limits the output to that SCSI host
# number. INSTALL_SYSFS lets tests feed a fake tree.
install_ufs_luns() {
	local sys="${INSTALL_SYSFS:-/sys}" only="${1:-}" host hid dev lun blk bid mem sz cls
	local best best_sz
	local -a out
	for host in "$sys"/class/scsi_host/host*; do
		[[ "$(cat "$host/proc_name" 2>/dev/null)" == ufshcd ]] || continue
		hid="${host##*/host}"
		[[ -z "$only" || "$hid" == "$only" ]] || continue
		out=() best="" best_sz=0
		for dev in "$sys"/class/scsi_device/"$hid":*; do
			lun="${dev##*:}"
			# Well-known LUs (0xC000 and up) have no block device.
			[[ "$lun" =~ ^[0-9]+$ ]] && ((lun < 49152)) || continue
			blk="$(ls "$dev/device/block" 2>/dev/null | head -1)"
			[[ -n "$blk" ]] || continue
			bid="$(cat "$dev/device/unit_descriptor/boot_lun_id" 2>/dev/null)"
			mem="$(cat "$dev/device/unit_descriptor/lun_memory_type" 2>/dev/null)"
			if [[ "$bid" =~ ^0x[0-9a-fA-F]+$ ]]; then
				bid=$((bid))
			else
				bid=0
				case "$lun" in 1) bid=1 ;; 2) bid=2 ;; esac
			fi
			case "$bid" in
				1) cls=boot-a ;;
				2) cls=boot-b ;;
				*) cls=aux ;;
			esac
			sz="$(cat "$sys/block/$blk/size" 2>/dev/null)"
			[[ "$sz" =~ ^[0-9]+$ ]] || sz=0
			if [[ "$cls" == aux && ( -z "$mem" || $((mem)) -eq 0 ) ]] \
				&& ((sz * 512 >= 1024 * 1024 * 1024 && sz > best_sz)); then
				best="$blk" best_sz="$sz"
			fi
			out+=("$blk $cls")
		done
		for cls in "${out[@]}"; do
			[[ "${cls% *}" == "$best" ]] && cls="$best general"
			echo "$cls"
		done
	done
}

# True when a UFS device answered but has no general LU: the module is blank
# and must be provisioned (e.g. over EDL on Qualcomm boards) first. A host
# with no SCSI device at all has no module fitted, or its link failed.
install_ufs_unprovisioned() {
	local sys="${INSTALL_SYSFS:-/sys}" host hid
	local -a devs
	for host in "$sys"/class/scsi_host/host*; do
		[[ "$(cat "$host/proc_name" 2>/dev/null)" == ufshcd ]] || continue
		hid="${host##*/host}"
		devs=("$sys"/class/scsi_device/"$hid":*)
		[[ -e "${devs[0]}" ]] || continue
		install_ufs_luns "$hid" | grep -q ' general$' || return 0
	done
	return 1
}

# SCSI host number of the ufshcd host that exposes block device <blk>.
install_ufs_host_of() {
	local sys="${INSTALL_SYSFS:-/sys}" host hid dev
	for host in "$sys"/class/scsi_host/host*; do
		[[ "$(cat "$host/proc_name" 2>/dev/null)" == ufshcd ]] || continue
		hid="${host##*/host}"
		for dev in "$sys"/class/scsi_device/"$hid":*; do
			[[ -e "$dev/device/block/$1" ]] && { echo "$hid"; return 0; }
		done
	done
	return 1
}

# True when <disk>, or the disk holding partition <disk>, is a UFS boot or
# vendor LU: firmware storage, never an install target.
install_ufs_reserved_lu() {
	local sys="${INSTALL_SYSFS:-/sys}" blk="${1#/dev/}" hid p
	for p in "$sys"/block/*/"$blk"; do
		[[ -e "$p/start" ]] && { p="${p%/*}"; blk="${p##*/}"; }
	done
	hid="$(install_ufs_host_of "$blk")" || return 1
	install_ufs_luns "$hid" | awk -v d="$blk" '$1 == d && $2 != "general" { f = 1 } END { exit !f }'
}

# True when u-boot can be written to the raw sectors of UFS general LU <blk>:
# it holds an install whose partitions all start at or past the 16MiB reserve
# (or the board's larger BOOTLOADER_RESERVED_MIB). Installs made before that
# reserve start at 1MiB, where u-boot.itb at 8MiB would land inside the
# filesystem. An LU without partitions is refused: a full install writes
# the bootloader there.
install_ufs_uboot_room() {
	local blk="$1" floor=16 starts start parts=0
	[[ "${BOOTLOADER_RESERVED_MIB:-}" =~ ^[0-9]+$ ]] && ((10#$BOOTLOADER_RESERVED_MIB > floor)) \
		&& floor=$((10#$BOOTLOADER_RESERVED_MIB))
	# The on-disk table, not the kernel's view. partx counts 512-byte sectors.
	starts="$(partx --show --noheadings -o START "/dev/$blk" 2>/dev/null)" || return 1
	for start in $starts; do
		[[ "$start" =~ ^[0-9]+$ ]] || return 1
		parts=1
		((start * 512 >= floor * 1024 * 1024)) || return 1
	done
	((parts))
}

# The UFS boot LU the BootROM reads, as /dev/<blk>, on the same host as
# general LU [blk] (the first UFS host without it): the one bBootLunEn selects,
# boot LU A when the attribute is unreadable. Empty when there is none or
# bBootLunEn is 0 (boot disabled, the BootROM reads no boot LU).
install_ufs_boot_lun() {
	local sys="${INSTALL_SYSFS:-/sys}" host hid="" en want=boot-a blk cls
	if [[ -n "${1:-}" ]]; then
		hid="$(install_ufs_host_of "$1")" || return 0
	else
		for host in "$sys"/class/scsi_host/host*; do
			[[ "$(cat "$host/proc_name" 2>/dev/null)" == ufshcd ]] && { hid="${host##*/host}"; break; }
		done
		[[ -n "$hid" ]] || return 0
	fi
	en="$(cat "$(readlink -f "$sys/class/scsi_host/host$hid/device")/../attributes/boot_lun_enabled" 2>/dev/null)"
	if [[ "$en" =~ ^0x[0-9a-fA-F]+$ ]]; then
		(($((en)) == 0)) && return 0
		(($((en)) == 2)) && want=boot-b
	fi
	while read -r blk cls; do
		[[ "$cls" == "$want" ]] && { echo "/dev/$blk"; return 0; }
	done < <(install_ufs_luns "$hid")
}

install_detect_targets() {
	# install_detect_targets [root_disk] [lsblk_json] [ufs_luns]
	# Emit one TAB-separated record per candidate whole disk:
	#   name <TAB> role <TAB> size_bytes <TAB> sector_size <TAB> bus <TAB> rota <TAB> model
	# role in {nvme,mmc,ufs,usb,sata,disk}. ufs_luns is install_ufs_luns output:
	# the general UFS LU gets role ufs, the boot and vendor LUs are dropped. The disk hosting the running rootfs
	# (root_disk, a bare kernel name such as "mmcblk0") is excluded, as is SPI/MTD
	# flash (mtdblockN) - a boot device, not a target; it is offered as the mtd
	# boot mode once a real target is picked (see INSTALL_MTD_LIST).
	local root_disk="${1:-}"
	local json="${2:-}"
	[[ -z "$json" ]] && json="$(_install_lsblk_raw)"
	[[ -z "$json" ]] && return "$INSTALL_EX_NODEV"
	# After lsblk: every LU it lists is then in the map.
	local ufs
	if (($# >= 3)); then ufs="$3"; else ufs="$(install_ufs_luns)"; fi

	# Note: empty fields are emitted as "-" (never ""), because a `read` loop with
	# IFS=$'\t' collapses consecutive tabs (tab is IFS-whitespace) and an empty
	# column would shift every field after it.
	echo "$json" | jq -r --arg root "$root_disk" --arg ufs "$ufs" '
		( [ $ufs | splits("\n") | select(length > 0) | split(" ")
			| { key: .[0], value: .[1] } ] | from_entries ) as $u
		| .blockdevices[]?
		| select(.type == "disk")
		| select(.name != $root)
		# UFS boot LUs hold the BootROM idblock and vendor LUs hold firmware
		# (Qualcomm XBL and friends): only the general LU is a target.
		| select(($u[.name] // "general") == "general")
		# Drop pseudo/virtual block devices that are never install targets:
		# zram (compressed RAM swap), ram disks, loop, optical (sr), floppy (fd),
		# and device-mapper (dm-) nodes.
		| select(.name | test("^(zram|ram|loop|sr|fd|dm-)[0-9-]") | not)
		# eMMC exposes its read-only boot areas (mmcblkXboot0/boot1) and the
		# RPMB partition as their own TYPE=disk block devices. They are ~4 MB,
		# not writable as normal storage, and never valid install targets, so
		# drop them - only the main mmcblkX user-data device is a candidate.
		| select(.name | test("^mmcblk[0-9]+(boot[0-9]+|rpmb)$") | not)
		# SPI/MTD flash (mtdblockN) holds the bootloader, not a root filesystem -
		# it is a *boot* device (offered via the mtd boot mode after picking a
		# real target), never an install destination, so keep it out of the list.
		| select(.name | test("^mtdblock[0-9]+$") | not)
		| { n: .name, t: (.tran // ""), sz: (.size // 0),
			ps: (."phy-sec" // 512), ro: (.rota // false), md: ((.model // "") | gsub("\t"; " ")) }
		| .role = ( if   $u[.n] == "general"     then "ufs"
			elif (.n | test("^nvme"))     then "nvme"
			elif (.n | test("^mmcblk"))   then "mmc"
			elif (.t == "usb")            then "usb"
			elif (.t == "sata" or .t == "ata") then "sata"
			else "disk" end )
		| [ .n, .role, (.sz|tostring), (.ps|tostring),
			(if .t  == "" then "-" else .t  end),
			(.ro|tostring),
			(if .md == "" then "-" else .md end) ]
		| @tsv
	'
}

# ---- partition planning (pure) ---------------------------------------------

install_plan_layout() {
	# install_plan_layout <boot_mode> <fs> <is_uefi> <capacity_bytes> <sector_size> [has_swap] [table_pref] [crypt]
	#
	# crypt (0|1): the root is LUKS-encrypted. The bootloader cannot read it, so
	# every mode that keeps /boot on the root gets an ext4 /boot partition.
	#
	# table_pref (gpt|msdos): preferred partition table when capacity/sector/uefi
	# don't force GPT - used to replicate the running image's table type on an
	# eMMC/SD target so the board's u-boot can read it. Empty = default (msdos).
	#
	# boot_mode: uefi | emmc | sd | mtd | ufs | native
	#   uefi   - full install to an internal disk with an ESP + GRUB
	#   emmc   - full self-contained install (boot + root) to eMMC/SD
	#   sd     - boot stays on removable media, only the rootfs lands on the target
	#   mtd    - boot lives in SPI/MTD flash, only the rootfs lands on the target
	#   ufs    - boot idblock on a UFS boot LUN, rootfs on the UFS general LUN
	#   native - full self-contained install (boot + root) to any disk on a board
	#            with no u-boot/EFI/GRUB - its own firmware reads a plain FAT32
	#            boot partition directly off whatever bus it's on (Raspberry
	#            Pi's SoC/EEPROM bootrom). No bootloader write needed.
	#
	# Emits a declarative plan on stdout:
	#   table=gpt|msdos
	#   part=<role>:<size>:<fstype>:<flags>       (one line per partition, in order)
	# where size is an absolute "<N>MiB" or "100%" (fill), and flags is a
	# comma-separated subset of {esp,boot,bios_grub} ("" for none). Pure: no device I/O.
	local boot_mode="$1" fs="$2" is_uefi="$3" cap="${4:-0}" sec="${5:-512}" has_swap="${6:-0}" table_pref="${7:-}" crypt="${8:-0}"
	local table
	table="$(install_table_type "$is_uefi" "$cap" "$sec" "$table_pref")"

	local -a parts=()
	case "$boot_mode" in
		uefi)
			# ESP is mandatory and the table is always GPT for UEFI.
			table="gpt"
			parts+=("esp:512MiB:vfat:esp,boot")
			[[ "$crypt" == 1 ]] && parts+=("boot:1024MiB:ext4:")
			parts+=("root:100%:${fs}:")
			;;
		bios)
			# x86 legacy BIOS install with GRUB (grub-pc). On GPT a 1MiB BIOS boot
			# partition is required for GRUB to embed core.img; on MBR it embeds in
			# the post-MBR gap, so the root partition just carries the boot flag.
			if [[ "$table" == "gpt" ]]; then
				parts+=("biosboot:1MiB::bios_grub")
				[[ "$crypt" == 1 ]] && parts+=("boot:1024MiB:ext4:")
				parts+=("root:100%:${fs}:")
			elif [[ "$crypt" == 1 ]]; then
				parts+=("boot:1024MiB:ext4:boot")
				parts+=("root:100%:${fs}:")
			else
				parts+=("root:100%:${fs}:boot")
			fi
			;;
		emmc|spi|standalone)
			# All are fully self-contained targets (local /boot the board's
			# u-boot reads directly). They differ only in where u-boot itself
			# lives - on the eMMC's raw sectors for "emmc" (hence the 16MiB
			# offset below), pre-flashed to on-board SPI/NOR for "spi" or left
			# on the current SD/eMMC for "standalone" (so no raw reservation on
			# this disk, 1MiB offset) - which is handled at the start-offset
			# step, not here; the partition shape is identical.
			if [[ "$fs" == "btrfs" || "$fs" == "f2fs" || "$crypt" == 1 ]]; then
				# u-boot cannot read btrfs/f2fs or LUKS -> a dedicated ext4 /boot.
				parts+=("boot:512MiB:ext4:boot")
				[[ "$has_swap" == "1" ]] && parts+=("swap:256MiB:swap:")
				parts+=("root:100%:${fs}:")
			else
				# ext4 keeps /boot as a directory on a single partition.
				parts+=("root:100%:ext4:boot")
			fi
			;;
		emmc-boot)
			# eMMC used as the BOOT device in a split install: the root filesystem
			# lives on another disk (e.g. NVMe, which the SoC bootrom cannot load
			# u-boot from). eMMC carries u-boot in the 16MiB gap, a dedicated ext4
			# /boot the board's u-boot can always read, and the remainder as a data
			# partition auto-mounted at /emmc_storage (the fs is fixed to ext4 here;
			# the <fs> argument applies to the root device, planned separately).
			parts+=("boot:512MiB:ext4:boot")
			parts+=("storage:100%:ext4:")
			;;
		sd|mtd|ufs)
			# Only the rootfs lands here; boot lives elsewhere. mtd and ufs
			# u-boot read /boot from this disk, and cannot read btrfs, f2fs
			# or LUKS: those roots need an ext4 /boot apart.
			if [[ "$boot_mode" != sd && ( "$crypt" == 1 || "$fs" == btrfs || "$fs" == f2fs ) ]]; then
				parts+=("boot:512MiB:ext4:boot")
				parts+=("root:100%:${fs}:")
			else
				parts+=("root:100%:${fs}:boot")
			fi
			;;
		native)
			# No u-boot involved, so no raw-sector reservation and no ext4-boot-
			# as-directory shortcut either: the board's own firmware can only
			# read a real FAT32 partition, never a directory inside another
			# filesystem, regardless of what <fs> is. Partition 1 mirrors the
			# shipped image's own boot partition (mirrors its position too, so
			# the board's firmware finds it the same way); partition 2 is a
			# normal root with /boot as an ordinary directory.
			parts+=("firmware:512MiB:vfat:boot")
			parts+=("root:100%:${fs}:")
			;;
		*)
			install_log ERR "install_plan_layout: unknown boot mode '$boot_mode'"
			return "$INSTALL_EX_USAGE"
			;;
	esac

	# First-partition start offset, in MiB. emmc, emmc-boot and ufs write u-boot
	# to raw sectors of this same device (on Rockchip idbloader at 32KiB of the
	# eMMC, u-boot.itb at 8MiB of the eMMC or of the UFS general LUN), so the
	# first partition must clear that region or the filesystem and the
	# bootloader overwrite each other and the board won't boot. The floor is
	# 16MiB, the classic installer's FIRSTSECTOR=32768. A board whose image
	# reserves more (BOOTLOADER_RESERVED_MIB from platform_install.sh, the
	# build's OFFSET) gets that instead. All other modes keep u-boot off this
	# device or on removable media, so 1MiB alignment is fine.
	local start_mib=1
	case "$boot_mode" in
		emmc | emmc-boot | ufs)
			start_mib=16
			[[ "${BOOTLOADER_RESERVED_MIB:-}" =~ ^[0-9]+$ ]] \
				&& ((10#$BOOTLOADER_RESERVED_MIB > start_mib)) \
				&& start_mib=$((10#$BOOTLOADER_RESERVED_MIB))
			;;
	esac

	echo "start=$start_mib"
	echo "table=$table"
	local p
	for p in "${parts[@]}"; do
		echo "part=$p"
	done
}

# Map a logical filesystem to the hint parted understands (empty = let parted
# skip the type, e.g. f2fs which parted does not know about).
_install_parted_fs_hint() {
	case "$1" in
		vfat)  echo "fat32" ;;
		swap)  echo "linux-swap" ;;
		ext4)  echo "ext4" ;;
		btrfs) echo "btrfs" ;;
		*)     echo "" ;;
	esac
}

# ---- partitioning -----------------------------------------------------------

install_apply_partitions() {
	# install_apply_partitions <device> [plan]
	# Applies a plan (from arg or stdin) to <device> with parted, in MiB units so
	# alignment is correct on 512-byte and 4Kn media alike. Echoes one line per
	# created partition: "<role> <device_partition>" for the caller to consume.
	local device="$1"
	local plan="${2:-}"
	[[ -z "$plan" ]] && plan="$(cat)"
	[[ -b "$device" ]] || { install_log ERR "apply_partitions: '$device' is not a block device"; return "$INSTALL_EX_NODEV"; }

	local table="" start_override="" ; local -a parts=()
	local line
	while IFS= read -r line; do
		case "$line" in
			table=*) table="${line#table=}" ;;
			start=*) start_override="${line#start=}" ;;
			part=*)  parts+=("${line#part=}") ;;
		esac
	done <<<"$plan"
	[[ -n "$table" && ${#parts[@]} -gt 0 ]] || { install_log ERR "apply_partitions: empty plan"; return "$INSTALL_EX_PARTITION"; }

	# Rockchip parks per-unit data in sectors 7168-16383: vendor storage (MACs,
	# serial) tagged "DVKR" at 7168, secure storage (HDCP/DRM keys) tagged
	# "SSKR" at 8192. Nothing recreates either. Keep that window only when it
	# is in use, so any other target is cleared exactly as before.
	# tr -d '\0' only strips what bash would discard anyway: on a device without
	# the magics those 4 bytes are usually NULs, and the bare substitution makes
	# bash print "ignored null byte in input" over the installer dialog.
	local keep_window="no"
	[[ "$(dd if="$device" bs=1 skip=$(( 7168 * 512 )) count=4 2>/dev/null | tr -d '\0')" == "DVKR" ]] && keep_window="yes"
	[[ "$(dd if="$device" bs=1 skip=$(( 8192 * 512 )) count=4 2>/dev/null | tr -d '\0')" == "SSKR" ]] && keep_window="yes"

	wipefs -aq "$device" >>"$INSTALL_LOG" 2>&1 || true
	if [[ "$keep_window" == "yes" ]]; then
		install_log INFO "apply_partitions: keeping Rockchip reserved sectors 7168-16383 on $device"
		dd if=/dev/zero of="$device" bs=512 count=7168 conv=notrunc >>"$INSTALL_LOG" 2>&1 || true
		dd if=/dev/zero of="$device" bs=512 seek=16384 count=4096 conv=notrunc >>"$INSTALL_LOG" 2>&1 || true
	else
		dd if=/dev/zero of="$device" bs=1M count=10 conv=notrunc >>"$INSTALL_LOG" 2>&1 || true
	fi
	parted -s "$device" mklabel "$table" >>"$INSTALL_LOG" 2>&1 \
		|| { install_log ERR "apply_partitions: mklabel $table failed"; return "$INSTALL_EX_PARTITION"; }

	# Honour the plan's start offset (emmc reserves 16MiB for on-device u-boot);
	# default to 1MiB when a plan predates the directive.
	local start_mib="${start_override:-1}" idx=0
	local spec role size fstype flags hint end
	for spec in "${parts[@]}"; do
		IFS=':' read -r role size fstype flags <<<"$spec"
		idx=$(( idx + 1 ))
		hint="$(_install_parted_fs_hint "$fstype")"
		if [[ "$size" == "100%" ]]; then
			end="100%"
		else
			# "<N>MiB" -> integer MiB, absolute end = start + N.
			end="$(( start_mib + ${size%MiB} ))MiB"
		fi
		# parted's fs-type hint is optional (e.g. f2fs is unknown) - build the
		# mkpart argv in an array so an empty hint drops out cleanly.
		local -a mkpart_args=(mkpart primary)
		[[ -n "$hint" ]] && mkpart_args+=("$hint")
		mkpart_args+=("${start_mib}MiB" "$end")
		parted -s -a optimal "$device" "${mkpart_args[@]}" >>"$INSTALL_LOG" 2>&1 \
			|| { install_log ERR "apply_partitions: mkpart $role failed"; return "$INSTALL_EX_PARTITION"; }

		# Flags are table-aware: on GPT parted aliases "boot" to the ESP flag, so
		# a plain bootable (non-ESP) partition must use legacy_boot instead.
		if [[ ",$flags," == *",esp,"* ]]; then
			parted -s "$device" set "$idx" esp on >>"$INSTALL_LOG" 2>&1 || true
		fi
		if [[ ",$flags," == *",boot,"* && ",$flags," != *",esp,"* ]]; then
			if [[ "$table" == "gpt" ]]; then
				parted -s "$device" set "$idx" legacy_boot on >>"$INSTALL_LOG" 2>&1 || true
			else
				parted -s "$device" set "$idx" boot on >>"$INSTALL_LOG" 2>&1 || true
			fi
		fi
		# BIOS boot partition on GPT: where GRUB embeds core.img (no filesystem).
		if [[ ",$flags," == *",bios_grub,"* ]]; then
			parted -s "$device" set "$idx" bios_grub on >>"$INSTALL_LOG" 2>&1 || true
		fi

		[[ "$size" != "100%" ]] && start_mib=$(( start_mib + ${size%MiB} ))
		echo "${role} $(_install_part_dev "$device" "$idx")"
	done

	partprobe "$device" >>"$INSTALL_LOG" 2>&1 || true
	udevadm settle >>"$INSTALL_LOG" 2>&1 || true
}

# Partition node naming: /dev/sda -> /dev/sda1 ; /dev/nvme0n1 -> /dev/nvme0n1p1.
_install_part_dev() {
	local dev="$1" n="$2"
	if [[ "$dev" =~ [0-9]$ ]]; then
		echo "${dev}p${n}"
	else
		echo "${dev}${n}"
	fi
}

# ---- filesystem creation ----------------------------------------------------

# Which package supplies mkfs.<fs>; empty for the always-present ones.
_install_fs_pkg() {
	case "$1" in
		btrfs) echo "btrfs-progs" ;;
		f2fs)  echo "f2fs-tools" ;;
		*)     echo "" ;;
	esac
}

install_check_fs_tools() {
	# install_check_fs_tools <fs> - returns 0 if mkfs.<fs> is present, else the
	# name of the package that provides it (on stdout) with a non-zero status.
	local fs="$1"
	command -v "mkfs.${fs}" >/dev/null 2>&1 && return 0
	_install_fs_pkg "$fs"
	return "$INSTALL_EX_TOOL"
}

install_fs_kernel_supported() {
	# install_fs_kernel_supported <fs> - true if the RUNNING kernel can mount it.
	# The mkfs tool can exist while the kernel lacks the driver (e.g. f2fs on a
	# cloud kernel): mkfs succeeds but the subsequent mount fails. Try to load the
	# module, then check /proc/filesystems.
	local fs="$1"
	case "$fs" in ext2|ext3|ext4|vfat|msdos) return 0 ;; esac   # always built in
	grep -qw "$fs" /proc/filesystems && return 0
	modprobe "$fs" >/dev/null 2>&1 || true
	grep -qw "$fs" /proc/filesystems
}

install_btrfs_make_root() {
	# install_btrfs_make_root <device_partition>
	# Create the subvolume @ and make it the default, as Armbian images do. A
	# plain mount then gives @, which fstab (subvol=@) and extlinux
	# (rootflags=subvol=@) name. Impure: mounts the new fs on a temp dir.
	local dev="$1" top rc=0
	top="$(mktemp -d)" || return 1
	# -t: directly after mkfs, udev can still have the old filesystem type of the
	# partition, and mount(8) of util-linux 2.42 takes the type from udev.
	if mount -t btrfs "$dev" "$top"; then
		{ btrfs subvolume create "$top/@" && btrfs subvolume set-default "$top/@"; } >>"$INSTALL_LOG" 2>&1 || rc=1
		umount "$top" || rc=1
	else
		rc=1
	fi
	rmdir "$top" 2>/dev/null
	[[ "$rc" -eq 0 ]] || install_log ERR "make_filesystems: btrfs subvolume @ on $dev failed"
	return "$rc"
}

install_make_filesystems() {
	# install_make_filesystems <mapfile>
	# mapfile lines: "<role> <device_partition> <fstype>". Creates each fs after a
	# tool pre-flight; ext4 for mvebu drops the 64bit feature (ARMv7 u-boot). A
	# btrfs root gets the default subvolume @.
	local map="$1"
	[[ -n "$map" ]] || { install_log ERR "make_filesystems: empty map"; return "$INSTALL_EX_FORMAT"; }
	local role dev fs
	local -a ext4_opts
	while read -r role dev fs; do
		[[ -n "$dev" && -n "$fs" ]] || continue
		if ! install_check_fs_tools "$fs" >/dev/null; then
			install_log ERR "make_filesystems: mkfs.$fs missing (install $(_install_fs_pkg "$fs"))"
			return "$INSTALL_EX_TOOL"
		fi
		# An old signature can survive mkfs on a disk that accepts TRIM but keeps
		# the data. A mount without a type then takes the old filesystem.
		wipefs -aq "$dev" >>"$INSTALL_LOG" 2>&1 || true
		case "$fs" in
			ext4)
				# ARMv7 mvebu u-boot cannot read the ext4 64bit feature.
				ext4_opts=(-qF)
				[[ "${LINUXFAMILY:-}" == "mvebu" ]] && ext4_opts=(-O '^64bit' -qF)
				mkfs.ext4 "${ext4_opts[@]}" "$dev" >>"$INSTALL_LOG" 2>&1 ;;
			vfat)  mkfs.vfat -F 32 "$dev" >>"$INSTALL_LOG" 2>&1 ;;
			btrfs)
				mkfs.btrfs -f "$dev" >>"$INSTALL_LOG" 2>&1 \
					&& { [[ "$role" != root ]] || install_btrfs_make_root "$dev"; } ;;
			f2fs)  mkfs.f2fs -f "$dev" >>"$INSTALL_LOG" 2>&1 ;;
			swap)  mkswap "$dev" >>"$INSTALL_LOG" 2>&1 ;;
			*)     install_log ERR "make_filesystems: unsupported fs '$fs'"; return "$INSTALL_EX_FORMAT" ;;
		esac || { install_log ERR "make_filesystems: mkfs.$fs on $dev failed"; return "$INSTALL_EX_FORMAT"; }
	done <<<"$map"
	# The callers mount the new filesystems without a type. mount(8) of
	# util-linux 2.42 takes the type from udev, which has the old filesystem of
	# a partition until it has read the new one: the mount then fails with
	# "wrong fs type". Wait for udev.
	udevadm settle >>"$INSTALL_LOG" 2>&1 || true
}

# ---- rootfs transfer --------------------------------------------------------

install_transfer_rootfs() {
	# install_transfer_rootfs <target_rootfs_mount> <exclude_file> [progress_fd]
	# rsync / -> target with the exclude list, emitting integer percentages to
	# progress_fd (default 1) for a gauge. Returns INSTALL_EX_TRANSFER on failure.
	# src defaults to "/" (the running rootfs); overridable for tests.
	# lo/hi scale the emitted percentage into a band, so the caller can reserve
	# the tail of the bar for the post-copy stages (grub, verify, ...).
	local dest="$1" exclude="$2" pfd="${3:-1}" src="${4:-/}" lo="${5:-0}" hi="${6:-100}"
	[[ -d "$dest" ]] || { install_log ERR "transfer: '$dest' is not a directory"; return "$INSTALL_EX_TRANSFER"; }
	[[ -f "$exclude" ]] || { install_log ERR "transfer: exclude file '$exclude' missing"; return "$INSTALL_EX_TRANSFER"; }

	# -HAX keeps hard links, ACLs and xattrs (file capabilities, security labels).
	# Track rsync's file-count progress (to-chk=REMAIN/TOTAL from --info=progress2)
	# rather than its byte percentage: for a rootfs (mostly small files) the byte
	# percentage rushes then crawls through the long small-file tail, while the
	# file count advances linearly. --no-inc-recursive fixes TOTAL up front so the
	# fraction is stable. progress2 rewrites its line with \r; split on \r.
	local rc_file; rc_file="$(mktemp)"
	{
		# editorconfig-checker-disable
		rsync -aHAXx --delete --info=progress2 --no-inc-recursive --exclude-from="$exclude" "$src" "$dest" \
			| stdbuf -oL tr '\r' '\n' \
			| stdbuf -oL sed -u -n 's/.*to-chk=\([0-9]*\)\/\([0-9]*\).*/\1 \2/p' \
			| {
				# Bash, not awk: mawk (the awk of Debian and Ubuntu) reads its input in
				# blocks, and the percentages come only at the end of the copy.
				local r t p last="$lo"
				while read -r r t; do
					[[ "$r" =~ ^[0-9]+$ && "$t" =~ ^[0-9]+$ ]] && ((t > 0)) || continue
					p=$((lo + (hi - lo) * (t - r) / t))
					if ((p > hi)); then p=$hi; fi
					if ((p != last)); then echo "$p"; last=$p; fi
				done
			} >&"$pfd"
		# editorconfig-checker-enable
		echo "${PIPESTATUS[0]}" >"$rc_file"
	}
	local rc; rc="$(cat "$rc_file")"; rm -f "$rc_file"
	# Exit 24 means files vanished during the copy (normal on a live system).
	[[ "$rc" == "0" || "$rc" == "24" ]] || { install_log ERR "transfer: rsync exit $rc"; return "$INSTALL_EX_TRANSFER"; }

	# Second, quiet pass to catch files that changed during the first copy.
	rc=0
	rsync -aHAXx --delete --exclude-from="$exclude" "$src" "$dest" >>"$INSTALL_LOG" 2>&1 || rc=$?
	[[ "$rc" == "0" || "$rc" == "24" ]] || { install_log ERR "transfer: second rsync pass exit $rc"; return "$INSTALL_EX_TRANSFER"; }
}

# ---- boot configuration -----------------------------------------------------

install_rewrite_bootenv() {
	# install_rewrite_bootenv <file> <rootdev> [rootfstype]
	# Rewrite an armbianEnv.txt-style key=value file to point at <rootdev>
	# (a "UUID=..." string or a device path) and, if given, <rootfstype>.
	# Idempotent: keys are updated in place or appended if absent. Pure text op.
	local file="$1" rootdev="$2" fstype="${3:-}"
	[[ -f "$file" ]] || return "$INSTALL_EX_BOOTCFG"
	if grep -q '^rootdev=' "$file"; then
		sed -i "s|^rootdev=.*|rootdev=${rootdev}|" "$file"
	else
		echo "rootdev=${rootdev}" >>"$file"
	fi
	if [[ -n "$fstype" ]]; then
		if grep -q '^rootfstype=' "$file"; then
			sed -i "s|^rootfstype=.*|rootfstype=${fstype}|" "$file"
		else
			echo "rootfstype=${fstype}" >>"$file"
		fi
	fi
}

install_rewrite_extlinux() {
	# install_rewrite_extlinux <file> <rootdev> [rootfstype]
	# Repoint an extlinux/syslinux config (u-boot sysboot / distro boot) at
	# <rootdev> - a "UUID=..." string or a device path. The kernel command line
	# lives on the "append" line(s), so root= is substituted there (added when
	# absent), and rootfstype= the same way when a fs is given.
	#
	# btrfs additionally gets rootflags=subvol=@, the root subvolume that
	# install_make_filesystems creates. armbianEnv.txt boards mount it as the
	# default subvolume.
	# Idempotent: re-running with the same values is a no-op. Pure text op.
	local file="$1" rootdev="$2" fstype="${3:-}"
	[[ -f "$file" ]] || return "$INSTALL_EX_BOOTCFG"
	local flags=""
	[[ "$fstype" == "btrfs" ]] && flags="subvol=@"
	local tmp="${file}.new"
	awk -v root="$rootdev" -v fstype="$fstype" -v flags="$flags" '
		function set_token(line, key, val,   re) {
			re = "(^|[ \t])" key "=[^ \t]*"
			if (line ~ re) { sub(re, " " key "=" val, line) } else { line = line " " key "=" val }
			return line
		}
		function drop_subvol(line,   tok, lead, pre, post, val, n, parts, i, kept) {
			# Remove only the subvol= component of rootflags, not the whole
			# token: rootflags=data=writeback is a legitimate ext4/f2fs option
			# that several boards ship in their stock cmdline.
			if (!match(line, /(^|[ \t])rootflags=[^ \t]*/)) return line
			tok  = substr(line, RSTART, RLENGTH)
			lead = (substr(tok, 1, 1) ~ /[ \t]/) ? substr(tok, 1, 1) : ""
			pre  = substr(line, 1, RSTART - 1)
			post = substr(line, RSTART + RLENGTH)
			val  = substr(line, RSTART + length(lead) + 10, RLENGTH - length(lead) - 10)
			n = split(val, parts, ",")
			kept = ""
			for (i = 1; i <= n; i++)
				if (parts[i] !~ /^subvol=/)
					kept = (kept == "") ? parts[i] : kept "," parts[i]
			if (kept == "") return pre post
			return pre lead "rootflags=" kept post
		}
		tolower($1) == "append" {
			saw_append = 1
			$0 = set_token($0, "root", root)
			if (fstype != "") $0 = set_token($0, "rootfstype", fstype)
			# Drop a subvol=@ left over from a previous btrfs root: a non-btrfs
			# kernel rejects it and the root mount fails. Any other rootflags
			# the board ships stay.
			if (flags != "")       $0 = set_token($0, "rootflags", flags)
			else if (fstype != "") $0 = drop_subvol($0)
		}
		{ print }
		# No append line means root= was never set: the caller would otherwise
		# carry on believing the target had been repointed.
		END { if (!saw_append) exit 1 }
	' "$file" >"$tmp" || { rm -f "$tmp"; return "$INSTALL_EX_BOOTCFG"; }
	# Copy back rather than rename: keeps the original mode/owner/inode.
	cat "$tmp" >"$file" || { rm -f "$tmp"; return "$INSTALL_EX_BOOTCFG"; }
	rm -f "$tmp"
	return 0
}

install_boot_cfg_file() {
	# install_boot_cfg_file <boot_dir>
	# Echo the boot config that <boot_dir> actually uses - armbianEnv.txt on most
	# u-boot boards, extlinux/extlinux.conf on distro-boot ones (spacemit/riscv,
	# some vendor kernels). Returns 1 and prints nothing when neither is present.
	local d="$1"
	[[ -f "$d/armbianEnv.txt" ]]        && { echo "$d/armbianEnv.txt"; return 0; }
	[[ -f "$d/extlinux/extlinux.conf" ]] && { echo "$d/extlinux/extlinux.conf"; return 0; }
	return 1
}

install_rewrite_bootcfg() {
	# install_rewrite_bootcfg <file> <rootdev> [rootfstype]
	# Point <file> at the new root, dispatching on which boot config it is.
	local file="$1"; shift
	case "$file" in
		*/extlinux.conf) install_rewrite_extlinux "$file" "$@" ;;
		*)               install_rewrite_bootenv "$file" "$@" ;;
	esac
}

install_fstab_swapfiles() {
	# install_fstab_swapfiles <fstab> - print the swap file entries of <fstab>.
	# A swap device (UUID=, LABEL=, /dev/...) is on the source disk, not on the target.
	[[ -r "$1" ]] || return 0
	awk '$1 !~ /^#/ && $3 == "swap" && $1 ~ /^\// && $1 !~ /^\/dev\//' "$1"
}

install_gen_fstab() {
	# install_gen_fstab <root_uuid> <root_fs> [boot_uuid] [boot_fs] [esp_uuid] [swap_uuid]
	# Emit a fresh fstab on stdout. root_* required; boot_* optional (separate
	# /boot); esp_uuid optional (UEFI /boot/efi); swap_uuid optional (a dedicated
	# swap partition). Mirrors the mount option set the image ships with.
	local root_uuid="$1" root_fs="$2" boot_uuid="${3:-}" boot_fs="${4:-ext4}" esp_uuid="${5:-}" swap_uuid="${6:-}"
	local root_opts boot_opts
	case "$root_fs" in
		btrfs) root_opts="defaults,commit=120,compress=lzo,x-gvfs-hide,subvol=@	0	2" ;;
		f2fs)  root_opts="defaults,noatime,x-gvfs-hide	0	2" ;;
		*)     root_opts="defaults,noatime,commit=120,errors=remount-ro,x-gvfs-hide	0	1" ;;
	esac
	boot_opts="defaults,noatime,commit=120,errors=remount-ro,x-gvfs-hide	0	2"

	echo "# <file system>	<mount point>	<type>	<options>	<dump>	<pass>"
	echo "tmpfs	/tmp	tmpfs	defaults,nosuid	0	0"
	echo "${root_uuid}	/	${root_fs}	${root_opts}"
	[[ -n "$boot_uuid" ]] && echo "${boot_uuid}	/boot	${boot_fs}	${boot_opts}"
	[[ -n "$esp_uuid" ]]  && echo "${esp_uuid}	/boot/efi	vfat	defaults	0	2"
	[[ -n "$swap_uuid" ]] && echo "${swap_uuid}	none	swap	sw	0	0"
	return 0
}

install_populate_boot() {
	# install_populate_boot <target_rootfs_mount> [copy:0|1] [src]
	# Sync the running /boot into the target's /boot. The main rootfs rsync
	# excludes /boot, so this is what actually places the kernel/dtb/boot script -
	# onto a separate boot partition if one is mounted at <rootfs>/boot, otherwise
	# into the rootfs itself. copy=0 leaves /boot empty (ARM "sd" mode: boot stays
	# on the removable media). Guard against build#10099 (empty /boot).
	local rootfs="$1" copy="${2:-1}" src="${3:-/boot}"
	[[ -d "$rootfs" ]] || { install_log ERR "populate_boot: rootfs '$rootfs' missing"; return "$INSTALL_EX_BOOTCFG"; }
	mkdir -p "$rootfs/boot"
	[[ "$copy" == "1" ]] || return 0
	# No -x here: on ARM /boot is often a separate mount, and one-filesystem would
	# skip its contents. Exclude a mounted ESP (that is handled separately).
	rsync -aq --exclude 'efi/**' "$src"/ "$rootfs/boot"/ >>"$INSTALL_LOG" 2>&1 \
		|| { install_log ERR "populate_boot: copy $src -> $rootfs/boot failed"; return "$INSTALL_EX_BOOTCFG"; }
	return 0
}

# ---- verification -----------------------------------------------------------

install_verify_boot_dir() {
	# install_verify_boot_dir <boot_dir>
	# Assert the directory holds something u-boot/GRUB can actually boot:
	# a kernel image AND a boot script/config. build#10099/#6905 guard.
	local d="$1"
	[[ -d "$d" ]] || { install_log ERR "verify: boot dir '$d' missing"; return "$INSTALL_EX_VERIFY"; }
	local have_kernel=0 have_script=0
	compgen -G "$d/vmlinu*" >/dev/null 2>&1 && have_kernel=1
	compgen -G "$d/Image*"  >/dev/null 2>&1 && have_kernel=1
	compgen -G "$d/zImage*" >/dev/null 2>&1 && have_kernel=1
	compgen -G "$d/uImage*" >/dev/null 2>&1 && have_kernel=1
	# Recognise every boot mechanism Armbian ships: boot.scr/boot.cmd (most
	# u-boot), boot.ini (amlogic/odroid), uEnv.txt (k3/TI and others),
	# extlinux.conf (distro boot), grub (x86/UEFI), config.txt+cmdline.txt in a
	# nested firmware/ dir (native mode's Raspberry Pi-style FAT32 partition,
	# mounted at boot/firmware under the directory checked here).
	[[ -f "$d/boot.scr" || -f "$d/boot.cmd" || -f "$d/boot.ini" || -f "$d/uEnv.txt" \
		|| -f "$d/extlinux/extlinux.conf" || -d "$d/grub" \
		|| ( -f "$d/firmware/config.txt" && -f "$d/firmware/cmdline.txt" ) ]] && have_script=1
	if (( have_kernel == 0 || have_script == 0 )); then
		install_log ERR "verify: '$d' is not bootable (kernel=$have_kernel script=$have_script)"
		return "$INSTALL_EX_VERIFY"
	fi
	return 0
}

install_verify_fstab() {
	# install_verify_fstab <fstab_file>
	# Every UUID= referenced must resolve to a real device (blkid). Catches a
	# root/boot UUID that was never written or points at the wrong partition.
	local fstab="$1"
	[[ -f "$fstab" ]] || { install_log ERR "verify: fstab '$fstab' missing"; return "$INSTALL_EX_VERIFY"; }
	local uuid rc=0
	while read -r uuid; do
		[[ -n "$uuid" ]] || continue
		if ! blkid -U "$uuid" >/dev/null 2>&1; then
			install_log ERR "verify: fstab UUID $uuid does not resolve"
			rc="$INSTALL_EX_VERIFY"
		fi
	done < <(grep -oE 'UUID=[0-9A-Fa-f-]+' "$fstab" | cut -d= -f2)
	return "$rc"
}

# ---- bootloader -------------------------------------------------------------

install_bootloader_available() {
	# install_bootloader_available <boot_mode>
	# True if the bootloader method for this mode can actually run on this system.
	# Called BEFORE any destructive step so we never wipe a disk we can't make
	# bootable (e.g. a u-boot mode on x86, which has no write_uboot_platform).
	case "$1" in
		uefi|uefi-dualboot|bios) command -v grub-install >/dev/null 2>&1 ;;
		emmc)    [[ "$(type -t write_uboot_platform)" == function ]] ;;
		# Neither "sd" nor "native" ever calls install_write_bootloader (see the
		# boot_mode guard below) - "sd" only moves root and leaves the current
		# boot media untouched; "native" writes a plain FAT32 boot partition the
		# board's own firmware reads directly. "sd" writes no bootloader and only
		# needs the current boot config to be rewirable (gated separately in the
		# scenario pre-flight via install_sd_capable). "native" writes a plain
		# FAT32 boot partition that only Raspberry Pi-style firmware reads, so it
		# IS gated on that capability here.
		sd)     return 0 ;;
		# "spi" installs a self-contained target (local /boot + root here) but
		# writes NO bootloader: u-boot already lives in the board's on-board
		# SPI/NOR flash (pre-flashed via fastboot/DFU), and its boot script
		# scans the attached media for /boot/boot.scr. So, like "sd", there is
		# nothing to write and nothing to gate on - the target just has to be
		# self-contained, which the layout guarantees.
		spi)    return 0 ;;
		# "standalone" is the same with u-boot left on the current SD/eMMC.
		standalone) return 0 ;;
		native) install_rpi_style_boot ;;
		mtd)     [[ "$(type -t write_uboot_platform_mtd)" == function ]] ;;
		ufs)     [[ "$(type -t write_uboot_platform_ufs)" == function ]] ;;
		*)       return 1 ;;
	esac
}

# Transport (sata, nvme, usb, ...) of the disk that holds <rootfs_mount>.
# Overridable in tests. Impure: reads the live layout.
_install_rootfs_tran() {
	local src
	src="$(findmnt -no SOURCE --nofsroot --target "$1" 2>/dev/null)"
	[[ "$src" == /dev/* ]] || return 0
	# Walk up from the root device: a LUKS, LVM or RAID layer has no transport, its disk has.
	lsblk -rnso TRAN "$src" 2>/dev/null | grep -m1 . || true
}

install_mtd_image() {
	# install_mtd_image <rootfs_mount> <uboot_dir>
	# Echo the SPI image that boots the disk holding <rootfs_mount>/boot: u-boot
	# loads from /boot, which can be a separate mount. The board declares
	# BOOTLOADER_MTD_IMAGE and BOOTLOADER_MTD_IMAGE_SATA in platform_install.sh.
	# A SATA image can switch a shared M.2 slot to SATA, so use it only for a
	# SATA disk. Echo nothing when the board declares no image.
	# INSTALL_TARGET_TRAN names the transport of the disk to boot when <rootfs_mount> is
	# not on it (clone: the copy is not mounted).
	# Fail when the declared image is missing: the writer's own choice can be the wrong image.
	[[ -n "${BOOTLOADER_MTD_IMAGE:-}" ]] || return 0
	local image="$2/$BOOTLOADER_MTD_IMAGE"
	if [[ -n "${BOOTLOADER_MTD_IMAGE_SATA:-}" ]]; then
		local boot="$1/boot" tran; [[ -d "$boot" ]] || boot="$1"
		tran="${INSTALL_TARGET_TRAN:-$(_install_rootfs_tran "$boot")}"
		# install_detect_targets also counts ata as SATA. An unknown transport (NFS,
		# overlay) is not a SATA disk: keep the default image.
		case "$tran" in
			sata | ata) image="$2/$BOOTLOADER_MTD_IMAGE_SATA" ;;
			"") install_log WARN "bootloader: no disk transport for $boot, writing the default SPI image" ;;
		esac
	fi
	if [[ ! -f "$image" ]]; then
		install_log ERR "bootloader: SPI image $image not found"
		return 1
	fi
	echo "$image"
}

# MTD partitions as character devices. Overridable in tests.
_install_mtd_devs() {
	awk -F: '/^mtd[0-9]+:/ { print "/dev/" $1 }' /proc/mtd 2>/dev/null
}

install_mtd_holds() {
	# install_mtd_holds <uboot_dir> [image]
	# Return 0 when the SPI flash already holds the u-boot files, each one at the
	# start of an MTD partition. A clone then skips the SPI write: on some boards the
	# write also erases the saved u-boot settings (for example the MAC address).
	# [image]: the one image that install_mtd_image selected. Else the SPI files of
	# <uboot_dir>. Return 1 when a file differs, or when there is no file to compare.
	local dir="$1" image="${2:-}" f m size hit
	local -a files=() devs=()
	if [[ -n "$image" ]]; then
		files=("$image")
	else
		for f in "$dir"/idbloader-spi.img "$dir"/u-boot.itb "$dir"/rkspi_loader*.img "$dir"/u-boot-rockchip-spi*.bin; do
			[[ -f "$f" ]] && files+=("$f")
		done
	fi
	mapfile -t devs < <(_install_mtd_devs)
	((${#files[@]} > 0 && ${#devs[@]} > 0)) || return 1
	for f in "${files[@]}"; do
		# -L: the size of the image, not of a symlink to it.
		size="$(stat -Lc %s "$f" 2>/dev/null)" || return 1
		hit=0
		for m in "${devs[@]}"; do
			cmp -s -n "$size" "$f" "$m" 2>/dev/null && { hit=1; break; }
		done
		[[ "$hit" == 1 ]] || return 1
	done
}

install_write_bootloader() {
	# install_write_bootloader <boot_mode> <target_disk> <rootfs_mount> [uboot_dir] [mtd_list] [ufs_boot_lun]
	# Dispatches to the board-provided u-boot hooks (sourced at runtime from
	# /usr/lib/u-boot/platform_install.sh) or GRUB for UEFI. Returns
	# INSTALL_EX_BOOTLOADER on failure.
	local boot_mode="$1" disk="$2" rootfs="$3" uboot_dir="${4:-${DIR:-}}" mtd_list="${5:-}" ufs_boot="${6:-}"
	# Some board u-boot hooks (notably TI k3: BeaglePlay/BeagleBone) copy files to
	# ${MOUNT}/boot instead of dd-ing to the device. The stock installers never
	# set MOUNT, so those files went to the RUNNING system's /boot, not the
	# target. Point MOUNT at the target rootfs so they land in the right place.
	export MOUNT="$rootfs"
	case "$boot_mode" in
		uefi)
			install_grub_install "$rootfs" solo ;;
		bios)
			install_grub_install "$rootfs" bios "$disk" ;;
		mtd)
			[[ "$(type -t write_uboot_platform_mtd)" == function ]] || { install_log ERR "bootloader: write_uboot_platform_mtd missing"; return "$INSTALL_EX_BOOTLOADER"; }
			local mtd_image; mtd_image="$(install_mtd_image "$rootfs" "$uboot_dir")" || return "$INSTALL_EX_BOOTLOADER"
			# INSTALL_MTD_KEEP=1 (the clone fall-back): a SPI flash that holds this u-boot
			# already is not written. The write erases the saved u-boot settings on some boards.
			if [[ "${INSTALL_MTD_KEEP:-0}" == 1 ]] && install_mtd_holds "$uboot_dir" "$mtd_image"; then
				install_log INFO "bootloader: the SPI flash holds this u-boot already: not written"
				return 0
			fi
			write_uboot_platform_mtd "$uboot_dir" "/dev/${mtd_list%% *}" "$INSTALL_LOG" "$mtd_list" ${mtd_image:+"$mtd_image"} \
				|| { install_log ERR "bootloader: MTD write failed"; return "$INSTALL_EX_BOOTLOADER"; } ;;
		ufs)
			[[ "$(type -t write_uboot_platform_ufs)" == function ]] || { install_log ERR "bootloader: write_uboot_platform_ufs missing"; return "$INSTALL_EX_BOOTLOADER"; }
			write_uboot_platform_ufs "$uboot_dir" "$ufs_boot" "$disk" \
				|| { install_log ERR "bootloader: UFS write failed"; return "$INSTALL_EX_BOOTLOADER"; } ;;
		emmc|sd)
			[[ "$(type -t write_uboot_platform)" == function ]] || { install_log ERR "bootloader: write_uboot_platform missing"; return "$INSTALL_EX_BOOTLOADER"; }
			write_uboot_platform "$uboot_dir" "$disk" \
				|| { install_log ERR "bootloader: u-boot write to $disk failed"; return "$INSTALL_EX_BOOTLOADER"; } ;;
		*)
			install_log ERR "bootloader: unknown boot mode '$boot_mode'"; return "$INSTALL_EX_USAGE" ;;
	esac
}

install_grub_install() {
	# install_grub_install <rootfs_mount> [mode] [disk]
	# Bind-mount /dev,/proc,/sys and run grub-install + grub-mkconfig in the
	# target.
	#   mode=solo     (default) sole-OS UEFI install: --removable, so it boots
	#                 even without a working NVRAM entry (typical for wiped disks).
	#                 The ESP must already be mounted at <rootfs>/boot/efi.
	#   mode=dualboot keep an existing OS (Windows): NO --removable (leave the
	#                 /EFI/BOOT fallback alone) and turn on os-prober so the
	#                 GRUB menu offers the other OS. ESP mounted at /boot/efi.
	#   mode=bios     x86 legacy BIOS: grub-pc to <disk>'s MBR, no ESP.
	local rootfs="$1" mode="${2:-solo}" disk="${3:-}" arch_target grub_cmd
	if [[ "$mode" == bios ]]; then
		[[ -b "$disk" ]] || { install_log ERR "grub: bios install needs a disk"; return "$INSTALL_EX_BOOTLOADER"; }
		grub_cmd="grub-install --target=i386-pc --recheck $disk"
	else
		mountpoint -q "$rootfs/boot/efi" || { install_log ERR "grub: ESP not mounted at $rootfs/boot/efi"; return "$INSTALL_EX_BOOTLOADER"; }
		case "$(uname -m)" in
			x86_64) arch_target="x86_64-efi" ;;
			i?86) arch_target="i386-efi" ;;
			aarch64|arm64) arch_target="arm64-efi" ;;
			arm*) arch_target="arm-efi" ;;
			riscv64) arch_target="riscv64-efi" ;;
			*) install_log ERR "grub: unsupported UEFI architecture $(uname -m)"; return "$INSTALL_EX_BOOTLOADER" ;;
		esac
		grub_cmd="grub-install --target=$arch_target --efi-directory=/boot/efi --bootloader-id=Armbian"
		if [[ "$mode" == dualboot ]]; then
			install_enable_os_prober "$rootfs"
			# Ubuntu's grub-install also writes /EFI/BOOT/BOOTX64.EFI by default.
			# Here that file belongs to Windows: keep it.
			chroot "$rootfs" grub-install --help 2>/dev/null | grep -q -- --no-extra-removable \
				&& grub_cmd+=" --no-extra-removable"
		else
			grub_cmd+=" --removable"
		fi
	fi
	mkdir -p "$rootfs"/{dev,proc,sys}
	mount --bind /dev "$rootfs/dev"
	mount --make-rslave --bind /dev/pts "$rootfs/dev/pts"
	mount --bind /proc "$rootfs/proc"
	mount --make-rslave --rbind /sys "$rootfs/sys"
	local rc=0
	# The image clone runs grub-install during the copy (install_image_grub_start).
	if [[ "${INSTALL_GRUB_INSTALLED:-0}" != 1 ]]; then
		chroot "$rootfs" /bin/bash -c "$grub_cmd" >>"$INSTALL_LOG" 2>&1 || rc=1
	fi
	chroot "$rootfs" /bin/bash -c "grub-mkconfig -o /boot/grub/grub.cfg" >>"$INSTALL_LOG" 2>&1 || rc=1
	# os-prober is unreliable inside the install chroot (it often misses Windows),
	# so also regenerate grub.cfg once on the first real boot.
	install_setup_grub_firstboot "$rootfs"
	# Unwind the API mounts regardless of outcome.
	awk -v r="$rootfs/sys" '$2 ~ "^"r {print $2}' /proc/mounts | sort -r | xargs -r umount -n 2>/dev/null
	umount "$rootfs/proc" 2>/dev/null
	umount "$rootfs/dev/pts" 2>/dev/null
	umount "$rootfs/dev" 2>/dev/null
	[[ "$rc" == 0 ]] || { install_log ERR "grub: install failed"; return "$INSTALL_EX_BOOTLOADER"; }
}

install_update_initramfs() {
	# install_update_initramfs <rootfs_mount> <fs> [force]
	# force=1 rebuilds also for ext4: an encrypted target needs cryptsetup in
	# the initramfs, and a copy of an encrypted system must lose it.
	# Rebuild the target's initramfs so a module root filesystem (btrfs, f2fs)
	# is actually present at boot. Armbian sets MODULES=list, which does NOT
	# auto-include the root-fs module, and the installer inherits the source's
	# initramfs (built for the source's root fs) - so an f2fs/btrfs root would be
	# unbootable without this. Built-in filesystems (ext4/vfat) need nothing and
	# return immediately. A failure here means the target CANNOT boot (build
	# report: a btrfs native install "succeeded" then dropped to an (initramfs)
	# shell with "mount ... failed: Invalid argument" - the btrfs module was
	# simply missing from the initrd actually booted), so it is fatal - the
	# caller must treat a non-zero return as an install failure, not a warning.
	local rootfs="$1" fs="$2" force="${3:-0}"
	[[ "$force" == 1 ]] || case "$fs" in ext2|ext3|ext4|vfat|msdos) return 0 ;; esac
	command -v chroot >/dev/null 2>&1 \
		|| { install_log ERR "update-initramfs: no chroot on this system; $fs root would be unbootable"; return "$INSTALL_EX_BOOTCFG"; }
	[[ -x "$rootfs/usr/sbin/update-initramfs" || -x "$rootfs/sbin/update-initramfs" ]] \
		|| { install_log ERR "update-initramfs: not present in target; $fs root would be unbootable"; return "$INSTALL_EX_BOOTCFG"; }

	# Force the fs module into the initramfs module list (list mode ships only
	# what is listed here). ext4 and vfat are built in.
	local modfile="$rootfs/etc/initramfs-tools/modules"
	if [[ "$fs" != ext[234] && "$fs" != vfat && -f "$modfile" ]] && ! grep -qxF "$fs" "$modfile"; then
		echo "$fs" >>"$modfile"
	fi

	mkdir -p "$rootfs"/{dev,proc,sys,run}
	mount --bind /dev "$rootfs/dev"
	mount --bind /proc "$rootfs/proc"
	mount --bind /sys "$rootfs/sys"
	mount --bind /run "$rootfs/run" 2>/dev/null || true
	local rc=0
	chroot "$rootfs" /bin/bash -c "update-initramfs -u -k all" >>"$INSTALL_LOG" 2>&1 || rc=1
	mountpoint -q "$rootfs/run" && umount "$rootfs/run" 2>/dev/null
	umount "$rootfs/sys" 2>/dev/null
	umount "$rootfs/proc" 2>/dev/null
	umount "$rootfs/dev" 2>/dev/null
	if [[ "$rc" != 0 ]]; then
		install_log ERR "update-initramfs failed in target; $fs root would be unbootable"
		return "$INSTALL_EX_BOOTCFG"
	fi

	# Armbian's own /etc/initramfs/post-update.d/zzz-update-initramfs hook is
	# supposed to copy the freshly-built initrd into boot/firmware/initrd.img
	# automatically on boards that boot straight out of it (Raspberry Pi) - but
	# a hook firing inside a bare chroot, with no real dpkg transaction or init
	# system driving it, is not guaranteed to run the way it does on a live
	# system. If boot/firmware/initrd.img is still the SOURCE's stale copy
	# (rsynced verbatim earlier, built for the source's own root fs and never
	# regenerated), the board boots the OLD initrd and fails exactly as if this
	# whole function were a no-op - belt and braces: replace it directly.
	if [[ -d "$rootfs/boot/firmware" ]]; then
		local newest
		newest="$(find "$rootfs/boot" -maxdepth 1 -name 'initrd.img-*' -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -1 | cut -d' ' -f2-)"
		# No rebuilt initrd at all is itself a failure - update-initramfs just
		# reported success above, so its absence means we can no longer prove
		# ANY initrd (stale or fresh) is what boot/firmware/initrd.img holds.
		[[ -n "$newest" ]] \
			|| { install_log ERR "update-initramfs: no rebuilt initrd found under $rootfs/boot"; return "$INSTALL_EX_BOOTCFG"; }
		if ! cmp -s "$newest" "$rootfs/boot/firmware/initrd.img" 2>/dev/null; then
			install_log WARN "update-initramfs: boot/firmware/initrd.img was not refreshed by the post-update hook; copying $newest directly"
			cp "$newest" "$rootfs/boot/firmware/initrd.img" \
				|| { install_log ERR "update-initramfs: failed to copy $newest to boot/firmware/initrd.img"; return "$INSTALL_EX_BOOTCFG"; }
		fi
		# Verify rather than trust the copy: confirm boot/firmware/initrd.img
		# now actually matches the freshly-built one before declaring success.
		cmp -s "$newest" "$rootfs/boot/firmware/initrd.img" \
			|| { install_log ERR "update-initramfs: boot/firmware/initrd.img still does not match the rebuilt initrd"; return "$INSTALL_EX_BOOTCFG"; }
	fi
	return 0
}

install_setup_grub_firstboot() {
	# install_setup_grub_firstboot <rootfs_mount>
	# Install a one-shot systemd unit that runs update-grub on the first real
	# boot, then removes itself - so os-prober picks up other OSes (Windows) that
	# it missed while running in the install chroot.
	local rootfs="$1"
	[[ -d "$rootfs/etc/systemd/system" ]] || return 0
	cat >"$rootfs/etc/systemd/system/armbian-grub-update.service" <<-'EOF'
		[Unit]
		Description=Regenerate GRUB config on first boot (detect other OSes)
		ConditionPathExists=/usr/sbin/update-grub
		After=multi-user.target

		[Service]
		Type=oneshot
		# armbian-firstrun runs update-grub at the same boot. Both write
		# grub.cfg.new: one lock for all update-grub runs of the first boot.
		ExecStart=/usr/bin/flock /run/lock/armbian-update-grub /usr/sbin/update-grub
		ExecStartPost=-/usr/bin/systemctl --no-reload disable armbian-grub-update.service
		ExecStartPost=-/bin/rm -f /etc/systemd/system/armbian-grub-update.service

		[Install]
		WantedBy=multi-user.target
	EOF
	# Enable via a wants symlink (chroot `systemctl enable` is unreliable).
	mkdir -p "$rootfs/etc/systemd/system/multi-user.target.wants"
	ln -sf ../armbian-grub-update.service \
		"$rootfs/etc/systemd/system/multi-user.target.wants/armbian-grub-update.service"
}

install_enable_os_prober() {
	# install_enable_os_prober <rootfs_mount>
	# Make grub-mkconfig scan for other operating systems (Windows). GRUB 2.06+
	# disables os-prober by default; re-enable it via the armbian drop-in.
	local rootfs="$1"
	mkdir -p "$rootfs/etc/default/grub.d"
	local cfg="$rootfs/etc/default/grub.d/98-armbian.cfg"
	# idempotent: repeated installs must not accumulate duplicate lines
	grep -qxF "GRUB_DISABLE_OS_PROBER=false" "$cfg" 2>/dev/null \
		|| echo "GRUB_DISABLE_OS_PROBER=false" >>"$cfg"
	command -v os-prober >/dev/null 2>&1 || chroot "$rootfs" /bin/bash -c "command -v os-prober" >/dev/null 2>&1 \
		|| install_log WARN "os-prober not present in target; Windows may be missing from the GRUB menu"
}

# ---- Windows dual-boot ------------------------------------------------------

_install_windows_parts() {
	# _install_windows_parts <lsblk_json>
	# Pure: pick the ESP and the Windows system NTFS volume from lsblk --json.
	# The Windows volume is the LARGEST NTFS partition EXCLUDING the small Windows
	# recovery (WinRE) NTFS partition - so we shrink C:, never the recovery part.
	# size is sorted with tonumber (lsblk may emit it as a string, and a string
	# sort would rank 781MB above 63GB). Emits two lines: esp=<dev|> windows=<dev|>
	local json="$1" esp win
	# The Windows volume is matched by fstype "ntfs" OR, when lsblk could not
	# probe the filesystem (empty fstype - a real risk on freshly-attached or
	# just-formatted disks where the udev/blkid cache has not caught up), by the
	# GPT partition type "Microsoft basic data", which is read from the partition
	# table and is therefore reliable when the fs probe is not. A genuinely
	# encrypted volume (BitLocker) has a NON-empty, non-ntfs fstype, so it is not
	# swept in here - it falls through to the BitLocker branch in the caller.
	# editorconfig-checker-disable
	esp="$(printf '%s' "$json" | jq -r '
		[ .blockdevices[]?.children[]?
		  | select(((.parttypename // "") | test("EFI";"i")) or (.fstype == "vfat"))
		  | .name ] | first // empty')"
	win="$(printf '%s' "$json" | jq -r '
		[ .blockdevices[]?.children[]?
		  | select((.fstype == "ntfs")
		           or (((.parttypename // "") | test("basic data"; "i"))
		               and ((.fstype // "") == "")))
		  | select(((.parttypename // "") | test("recovery"; "i")) | not) ]
		| sort_by(.size | tonumber) | reverse | (.[0].name // empty)')"
	# editorconfig-checker-enable
	printf 'esp=%s\nwindows=%s\n' "$esp" "$win"
}

install_detect_windows() {
	# install_detect_windows <disk> [lsblk_json]
	# On a GPT disk carrying a Windows install, emit:
	#   esp=<esp_partition>          existing EFI System Partition (reused)
	#   windows=<ntfs_partition>     the Windows system NTFS volume (not WinRE)
	# Returns INSTALL_EX_NODEV if the disk is not a shrinkable Windows/UEFI layout.
	local disk="$1" json="${2:-}"
	if [[ -z "$json" ]]; then
		[[ -b "$disk" ]] || return "$INSTALL_EX_NODEV"
		# GPT is required for a UEFI Windows install. Read the label type with lsblk,
		# which opens the disk read-only. parted opens it read-write even for `print`,
		# and closing a write handle fires udev's watch rule: the partitions get
		# re-probed, and the lsblk below sees empty FSTYPE/PARTTYPENAME while that
		# runs, so a valid Windows disk is refused.
		[[ "$(lsblk -ndo PTTYPE "$disk" 2>/dev/null)" == "gpt" ]] || return "$INSTALL_EX_NODEV"
		json="$(lsblk -b -po NAME,FSTYPE,PARTTYPENAME,SIZE --json "$disk" 2>/dev/null)"
	fi

	local esp win parts
	parts="$(_install_windows_parts "$json")"
	esp="$(sed -n 's/^esp=//p' <<<"$parts")"
	win="$(sed -n 's/^windows=//p' <<<"$parts")"
	if [[ -z "$esp" || -z "$win" ]]; then
		# A "Microsoft basic data" partition that is not plain NTFS is almost
		# always BitLocker-encrypted, which ntfsresize cannot shrink - say so.
		local enc
		# editorconfig-checker-disable
		enc="$(printf '%s' "$json" | jq -r '
			[ .blockdevices[]?.children[]?
			  | select(((.parttypename // "") | test("basic data"; "i")) and (.fstype != "ntfs"))
			  | .name ] | first // empty')"
		# editorconfig-checker-enable
		if [[ -n "$enc" ]]; then
			install_log ERR "detect_windows: $enc is not plain NTFS (likely BitLocker); disable device encryption in Windows to enable dual-boot"
		else
			install_log ERR "detect_windows: no ESP+NTFS pair on $disk"
		fi
		return "$INSTALL_EX_NODEV"
	fi
	echo "esp=$esp"
	echo "windows=$win"
}

install_disk_has_bitlocker() {
	# install_disk_has_bitlocker <disk> [lsblk_json]
	# True if the disk carries a BitLocker-encrypted volume. Used to explain why
	# dual-boot is unavailable (ntfsresize cannot shrink an encrypted volume).
	local disk="$1" json="${2:-}"
	[[ -z "$json" ]] && json="$(lsblk -b -po NAME,FSTYPE,PARTTYPENAME,SIZE --json "$disk" 2>/dev/null)"
	printf '%s' "$json" | jq -e 'any(.blockdevices[]?.children[]?; (.fstype // "") | test("bitlocker"; "i"))' >/dev/null 2>&1
}

install_dualboot_blocker() {
	# install_dualboot_blocker <disk>
	# If the disk's Windows volume cannot be shrunk for a dual-boot install, echo
	# a plain, user-facing reason AND the exact fix, and return non-zero. Prints
	# nothing and returns 0 when the disk is ready. The frontends show this text
	# directly (dialog / message) so the user is told what to do without reading
	# the install log.
	local disk="$1" wi win json winpart
	# Identify the Windows system partition INDEPENDENTLY OF FILESYSTEM TYPE first:
	# a BitLocker volume's fstype is "BitLocker", not "ntfs", so install_detect_
	# windows (which keys on ntfs) fails on it - and we must still report BitLocker,
	# not "no Windows". Pick the largest "Microsoft basic data" partition, minus the
	# WinRE recovery one.
	json="$(lsblk -b -po NAME,FSTYPE,PARTTYPENAME,SIZE --json "$disk" 2>/dev/null)"
	winpart="$(printf '%s' "$json" | jq -r '
		[ .blockdevices[]?.children[]?
		| select(((.parttypename // "") | test("basic data"; "i")))
		| select(((.parttypename // "") | test("recovery"; "i")) | not) ]
		| sort_by(.size | tonumber) | reverse | (.[0].name // empty)' 2>/dev/null)"
	# BitLocker FIRST (an encrypted volume also fails the ntfsresize probe below and
	# must not be reported as "dirty"), scoped to THAT partition only: its lsblk/blkid
	# fstype, or its boot sector's "-FVE-FS-" signature (a plain NTFS volume has
	# "NTFS" there) - so a locked volume is caught even if lsblk didn't tag it.
	if [[ -n "$winpart" ]] && { [[ "$(lsblk -no FSTYPE "$winpart" 2>/dev/null)" == *[Bb]it[Ll]ocker* ]] \
		|| dd if="$winpart" bs=512 count=1 2>/dev/null | tr -d '\0' | grep -qa 'FVE-FS'; }; then
		printf '%s\n' \
			"The Windows volume on $disk is BitLocker-encrypted, so it cannot be resized for dual-boot." \
			"" \
			"Fix it in Windows, then run the installer again:" \
			"1) Turn off BitLocker / Device Encryption: manage-bde -off C:" \
			"2) Wait until it reports fully decrypted."
		return 1
	fi
	# Not BitLocker: need a real (shrinkable) Windows/UEFI layout to proceed.
	wi="$(install_detect_windows "$disk")" || {
		echo "No Windows/UEFI install was found on $disk - there is nothing to dual-boot alongside. Use a normal (erase) install instead, or pick the disk that has Windows on it."
		return 1
	}
	win="$(sed -n 's/^windows=//p' <<<"$wi")"
	# ntfsresize refuses a hibernated / Fast-Startup / unclean volume ("NTFS is
	# inconsistent"). This is the most common blocker.
	if ! ntfsresize -f --info "$win" >/dev/null 2>&1; then
		printf '%s\n' \
			"The Windows volume on $disk is hibernated or has Fast Startup enabled, so it cannot be shrunk for dual-boot." \
			"" \
			"Fix it in Windows, then run the installer again:" \
			"1) In an admin Command Prompt, run: powercfg /h off" \
			"2) Then run: chkdsk /f C:  (reboot if it asks)" \
			"3) Shut Windows down fully (not Restart)."
		return 1
	fi
	return 0
}

install_windows_min_bytes() {
	# install_windows_min_bytes <ntfs_partition>
	# Smallest size ntfsresize will shrink the volume to, in bytes (0 on failure).
	local dev="$1" out
	out="$(ntfsresize -f --info "$dev" 2>/dev/null \
		| grep -iE 'You might resize' | grep -oE '[0-9]+ bytes' | grep -oE '[0-9]+' | head -1)"
	[[ -z "$out" ]] && out="$(ntfsresize -f --info "$dev" 2>/dev/null \
		| awk -F'[:(]' '/[Cc]urrent volume size/ {gsub(/[^0-9]/,"",$2); print $2; exit}')"
	echo "${out:-0}"
}

install_dualboot_plan() {
	# install_dualboot_plan <win_size_bytes> <win_min_bytes> <tail_free_bytes> <want_bytes>
	# Pure: decide how small Windows must become to free <want_bytes> for Armbian,
	# keeping a safety margin above the NTFS minimum. Echoes "shrink_to=<bytes>"
	# (the new Windows size) or fails with INSTALL_EX_NOSPACE if it will not fit.
	local wsize="$1" wmin="$2" tail="${3:-0}" want="$4"
	local margin=$(( 8 * 1024 * 1024 * 1024 ))          # keep >=8GiB above the ntfs min
	local shrinkable=$(( wsize - (wmin + margin) ))
	(( shrinkable < 0 )) && shrinkable=0
	local avail=$(( shrinkable + tail ))
	if (( want > avail )); then
		install_log ERR "dualboot: need $want bytes but only $avail free (shrinkable=$shrinkable, tail=$tail)"
		return "$INSTALL_EX_NOSPACE"
	fi
	# Use any existing free tail first, only then eat into Windows.
	local from_win=0
	(( want > tail )) && from_win=$(( want - tail ))
	echo "shrink_to=$(( wsize - from_win ))"
}

install_shrink_windows() {
	# install_shrink_windows <disk> <windows_partition> <new_size_bytes>
	# Shrink the NTFS filesystem, then pull the GPT partition end in to match.
	# The volume must be clean (run chkdsk in Windows first) or ntfsresize aborts.
	local disk="$1" win="$2" new_bytes="$3"
	# Feed the "Are you sure?" answer with a here-string, NOT `yes |`: an infinite
	# `yes` producer dies of SIGPIPE when ntfsresize exits, which under a caller's
	# `set -o pipefail` would mask ntfsresize's real (successful) exit code.
	ntfsresize -f --size "$new_bytes" "$win" <<<'y' >>"$INSTALL_LOG" 2>&1 \
		|| { install_log ERR "shrink: ntfsresize of $win to $new_bytes failed (is the volume clean? boot Windows and disable Fast Startup / run chkdsk)"; return "$INSTALL_EX_PARTITION"; }

	local pnum start_b new_end_b
	pnum="$(grep -oE '[0-9]+$' <<<"$win")"
	start_b="$(parted -sm "$disk" unit B print 2>/dev/null | awk -F: -v p="$pnum" '$1==p {gsub("B","",$2); print $2}')"
	[[ -n "$start_b" ]] || { install_log ERR "shrink: cannot read start of partition $pnum"; return "$INSTALL_EX_PARTITION"; }
	# Leave 16MiB slack past the shrunk fs, then round the end UP to a 1 MiB
	# boundary so the partition created in the freed space starts aligned
	# (a misaligned start makes parted warn and prompt, and hurts performance).
	# The parted end is inclusive: end on the byte before the boundary.
	new_end_b=$(( start_b + new_bytes + 16 * 1024 * 1024 ))
	new_end_b=$(( (new_end_b + 1048575) / 1048576 * 1048576 - 1 ))
	# parted refuses to shrink a partition non-interactively even with --script;
	# ---pretend-input-tty answers its Yes/No prompts (data-loss, closest-location).
	printf 'Yes\nYes\n' | parted ---pretend-input-tty "$disk" unit B resizepart "$pnum" "${new_end_b}B" >>"$INSTALL_LOG" 2>&1 \
		|| { install_log ERR "shrink: resizepart $pnum to ${new_end_b}B failed"; return "$INSTALL_EX_PARTITION"; }
	partprobe "$disk" >>"$INSTALL_LOG" 2>&1 || true
	udevadm settle >>"$INSTALL_LOG" 2>&1 || true
	# Grow NTFS into the slack. NTFS keeps a backup boot sector at the end of
	# the volume; Windows and ntfsfix look for it at the end of the partition.
	ntfsresize -f "$win" <<<'y' >>"$INSTALL_LOG" 2>&1 \
		|| { install_log ERR "shrink: ntfsresize could not grow $win to its partition"; return "$INSTALL_EX_PARTITION"; }
}

install_create_free_partition() {
	# install_create_free_partition <disk> <fs>
	# Create one partition filling the largest free region and echo its device.
	# Does NOT relabel or wipe - existing partitions are preserved.
	local disk="$1" fs="$2" hint
	hint="$(_install_parted_fs_hint "$fs")"
	# Largest free block, aligned to 1 MiB. Use sectors: parted rounds MiB output,
	# so a block that starts one sector past a MiB boundary looks aligned.
	local ss best_start="" best_end=""
	ss="$(LC_ALL=C parted -sm "$disk" unit s print 2>/dev/null | awk -F: 'NR == 2 { print $4 }')"
	[[ "$ss" =~ ^[0-9]+$ ]] && (( ss > 0 )) \
		|| { install_log ERR "create_free: cannot read the sector size of $disk"; return "$INSTALL_EX_PARTITION"; }
	read -r best_start best_end < <(LC_ALL=C parted -sm "$disk" unit s print free 2>/dev/null \
		| _install_largest_free_sectors $(( 1048576 / ss )))
	[[ -n "$best_start" ]] || { install_log ERR "create_free: no free space on $disk"; return "$INSTALL_EX_NOSPACE"; }

	# Record existing partition numbers: parted numbers by creation order but
	# LISTS by position, so "the last line" is the wrong partition when the free
	# space sits before a trailing partition (e.g. a Windows recovery at the disk
	# end). Diff before/after to find the number that was actually created.
	local before_nums
	before_nums="$(parted -sm "$disk" print 2>/dev/null | awk -F: '/^[0-9]/{print $1}')"

	# Fill exactly the free region (best_start..best_end), NOT 100% - 100% would
	# collide with a trailing partition and force parted to clamp/prompt.
	local -a mkpart_args=(mkpart primary)
	[[ -n "$hint" ]] && mkpart_args+=("$hint")
	mkpart_args+=("${best_start}s" "${best_end}s")
	parted -s -a optimal "$disk" unit s "${mkpart_args[@]}" >>"$INSTALL_LOG" 2>&1 \
		|| { install_log ERR "create_free: mkpart failed"; return "$INSTALL_EX_PARTITION"; }
	partprobe "$disk" >>"$INSTALL_LOG" 2>&1 || true
	udevadm settle >>"$INSTALL_LOG" 2>&1 || true

	# The new partition is the number that is present now but was not before.
	local n newnum=""
	while IFS= read -r n; do
		grep -qxF "$n" <<<"$before_nums" || { newnum="$n"; break; }
	done < <(parted -sm "$disk" print 2>/dev/null | awk -F: '/^[0-9]/{print $1}')
	[[ -n "$newnum" ]] || { install_log ERR "create_free: cannot identify the new partition"; return "$INSTALL_EX_PARTITION"; }
	echo "$(_install_part_dev "$disk" "$newnum")"
}

# ---- dual-boot space --------------------------------------------------------

_install_free_regions() {
	# _install_free_regions < "parted -sm <disk> unit MiB print free" (C locale)
	# Pure: echo "<start_mib> <end_mib> <size_mib>" for each free region of at
	# least 8 MiB. The start rounds up and the end rounds down to whole MiB.
	awk -F: '$NF == "free;" {
		s = $2; e = $3; sub(/MiB/, "", s); sub(/MiB/, "", e)
		s = int(s + 0.999); e = int(e)
		if (e - s >= 8) print s, e, e - s
	}'
}

_install_largest_free_sectors() {
	# _install_largest_free_sectors <align> < "parted -sm <disk> unit s print free"
	# Pure: echo "<start> <end>" (inclusive sectors) of the largest free region.
	# The start rounds up and the end rounds down to <align> sectors.
	# Regions under 8 MiB after alignment are ignored.
	awk -F: -v a="$1" '$NF == "free;" {
		s = $2; e = $3; sub(/s$/, "", s); sub(/s$/, "", e)
		s = int((s + a - 1) / a) * a; e = int((e + 1) / a) * a - 1
		if (e - s + 1 >= 8 * a && e - s > best) { best = e - s; bs = s; be = e }
	} END { if (best) printf "%.0f %.0f\n", bs, be }'
}

install_free_regions() {
	# install_free_regions <disk> - the free regions of <disk>, as _install_free_regions.
	LC_ALL=C parted -sm "$1" unit MiB print free 2>/dev/null | _install_free_regions
}

install_largest_free_mib() {
	# install_largest_free_mib <disk> - the size of the largest free region (MiB, 0 if none).
	install_free_regions "$1" | awk 'BEGIN { m = 0 } $3 > m { m = $3 } END { print m }'
}

install_part_span() {
	# install_part_span <disk> <partition> - echo "<start_mib> <end_mib>" of <partition>.
	local pnum
	pnum="$(grep -oE '[0-9]+$' <<<"$2")"
	LC_ALL=C parted -sm "$1" unit MiB print 2>/dev/null | awk -F: -v p="$pnum" '$1 == p {
		s = $2; e = $3; sub(/MiB/, "", s); sub(/MiB/, "", e); print int(s), int(e + 0.999); f = 1
	} END { exit !f }'
}

install_free_region_at() {
	# install_free_region_at <disk> <mib> - echo "<start> <end>" of the free
	# region that starts within 1 MiB of <mib>. Fails when there is none.
	install_free_regions "$1" | awk -v m="$2" '$1 >= m - 1 && $1 <= m + 1 { print $1, $2; f = 1; exit } END { exit !f }'
}

install_free_region_over() {
	# install_free_region_over <disk> <mib> - echo "<start> <end>" of the free
	# region that holds <mib> (1 MiB slack at the start). Fails when there is none.
	install_free_regions "$1" | awk -v m="$2" '$1 <= m + 1 && $2 > m { print $1, $2; f = 1; exit } END { exit !f }'
}

_install_linux_parts() {
	# _install_linux_parts <lsblk_json>
	# Pure: the partitions of another Linux (Armbian) install, which dual-boot can
	# replace. Not the ESP, not a Windows partition (Microsoft type, NTFS,
	# BitLocker, recovery). Echo "<dev>\t<size_bytes>\t<fstype>\t<label>" per partition.
	# editorconfig-checker-disable
	printf '%s' "$1" | jq -r '
		.blockdevices[]?.children[]?
		| select(((.parttypename // "") | test("EFI|Microsoft|recovery|BIOS boot"; "i")) | not)
		| select((.fstype // "") | test("^(vfat|ntfs|BitLocker)$"; "i") | not)
		| select(((.fstype // "") | test("^(ext[234]|btrfs|f2fs|xfs|crypto_LUKS|swap)$"))
		         or ((.parttypename // "") | test("Linux"; "i")))
		| [.name, (.size | tostring), (.fstype // ""), (.label // "")] | @tsv'
	# editorconfig-checker-enable
}

install_linux_parts() {
	# install_linux_parts <disk> - _install_linux_parts for <disk>.
	_install_linux_parts "$(lsblk -b -po NAME,FSTYPE,PARTTYPENAME,SIZE,LABEL --json "$1" 2>/dev/null)"
}

install_linux_groups() {
	# install_linux_groups <disk> - the Linux partitions of <disk>, adjacent ones
	# in one group: an install with /boot and root is one choice. Echo
	# "<dev>[,<dev>...]\t<size_bytes>\t<fstype>[+<fstype>...]" per group, in disk order.
	local disk="$1" dev size fs label span
	while IFS=$'\t' read -r dev size fs label; do
		[[ -n "$dev" ]] || continue
		span="$(install_part_span "$disk" "$dev")" || continue
		echo "$span $dev $size ${fs:--}"
	done < <(install_linux_parts "$disk") | sort -n | _install_group_adjacent
}

_install_group_adjacent() {
	# Pure: read "<start> <end> <dev> <size> <fs>" sorted by start; join the
	# partitions that touch (start <= previous end + 1 MiB).
	awk 'BEGIN { OFS = "\t" }
		NR > 1 && $1 <= pe + 1 { devs = devs "," $3; sz += $4; fss = fss "+" $5; pe = $2; next }
		NR > 1 { print devs, sz, fss }
		{ devs = $3; sz = $4; fss = $5; pe = $2 }
		END { if (NR) print devs, sz, fss }'
}

install_dualboot_needs_shrink() {
	# install_dualboot_needs_shrink <disk> <want_bytes> - true when no free region holds <want_bytes>.
	(( $(install_largest_free_mib "$1") * 1024 * 1024 < $2 ))
}

_install_mkpart() {
	# _install_mkpart <disk> <start_mib> <end_mib> <fs> - create one partition
	# and echo its device. parted numbers partitions by creation but lists them
	# by position, so compare the numbers before and after.
	local disk="$1" start="$2" end="$3" hint before n newnum=""
	hint="$(_install_parted_fs_hint "$4")"
	before="$(parted -sm "$disk" print 2>/dev/null | awk -F: '/^[0-9]/{print $1}')"
	local -a args=(mkpart primary)
	[[ -n "$hint" ]] && args+=("$hint")
	args+=("${start}MiB" "${end}MiB")
	printf 'Yes\nYes\n' | parted ---pretend-input-tty -a optimal "$disk" unit MiB "${args[@]}" >>"$INSTALL_LOG" 2>&1 \
		|| { install_log ERR "mkpart: ${start}-${end}MiB on $disk failed"; return "$INSTALL_EX_PARTITION"; }
	partprobe "$disk" >>"$INSTALL_LOG" 2>&1 || true
	udevadm settle >>"$INSTALL_LOG" 2>&1 || true
	while IFS= read -r n; do
		grep -qxF "$n" <<<"$before" || { newnum="$n"; break; }
	done < <(parted -sm "$disk" print 2>/dev/null | awk -F: '/^[0-9]/{print $1}')
	[[ -n "$newnum" ]] || { install_log ERR "mkpart: cannot identify the new partition on $disk"; return "$INSTALL_EX_PARTITION"; }
	n="$(_install_part_dev "$disk" "$newnum")"
	# Old signatures (a replaced install) must not show through the new filesystem.
	wipefs -aq "$n" >>"$INSTALL_LOG" 2>&1 || true
	echo "$n"
}

_install_replace_region() {
	# _install_replace_region <part_nums> < "parted -sm <disk> unit MiB print free" (C locale)
	# Pure: echo "<start_mib> <end_mib>" of the free region after the removal of
	# <part_nums> (comma-separated). Free space next to them joins the region.
	# Fails when another partition lies between them.
	awk -F: -v sel="$1" '
		BEGIN { n = split(sel, a, ","); for (i = 1; i <= n; i++) want[a[i] + 0] = 1; lo = -1 }
		/^[0-9]+:/ {
			s = $2; e = $3; sub(/MiB/, "", s); sub(/MiB/, "", e); s += 0; e += 0
			k++; S[k] = s; E[k] = e; F[k] = ($NF == "free;"); P[k] = $1 + 0
			if (!F[k] && (P[k] in want)) { if (lo < 0 || s < lo) lo = s; if (e > hi) hi = e; found++ }
		}
		END {
			if (found != n) exit 1
			start = lo; end = hi
			for (i = 1; i <= k; i++) {
				if (!F[i] && !(P[i] in want) && S[i] < hi && E[i] > lo) exit 1
				if (F[i] && E[i] >= lo - 1 && E[i] <= lo + 1) start = S[i]
				if (F[i] && S[i] >= hi - 1 && S[i] <= hi + 1) end = E[i]
			}
			print int(start + 0.999), int(end)
		}'
}

install_dualboot_fits() {
	# install_dualboot_fits <crypt> <mib> - true when <mib> holds the Armbian
	# partitions. crypt=1 needs more than the 2048 MiB /boot and 2048 MiB root.
	if [[ "$1" == 1 ]]; then (( $2 > 2048 + 2048 )); else (( $2 > 0 )); fi
}

install_create_dualboot_parts() {
	# install_create_dualboot_parts <disk> <start_mib> <end_mib> <fs> <crypt>
	# Create the Armbian partitions in the free region start..end. crypt=1 adds
	# an ext4 /boot of 2048 MiB first: GRUB cannot read the LUKS root. Echo
	# "boot <dev>" (crypt only) and "root <dev>". Other partitions stay.
	local disk="$1" start="$2" end="$3" fs="$4" crypt="${5:-0}" dev
	if [[ "$crypt" == 1 ]]; then
		install_dualboot_fits 1 $(( end - start )) || { install_log ERR "dualboot: ${start}-${end}MiB is too small for /boot and the root"; return "$INSTALL_EX_NOSPACE"; }
		dev="$(_install_mkpart "$disk" "$start" $(( start + 2048 )) ext4)" || return
		echo "boot $dev"
		start=$(( start + 2048 ))
	fi
	dev="$(_install_mkpart "$disk" "$start" "$end" "$fs")" || return
	echo "root $dev"
}

install_remove_partition() {
	# install_remove_partition <disk> <partition> - delete <partition> and echo
	# "<start_mib> <end_mib>" of the free region that now holds it.
	local disk="$1" part="$2" span pnum
	span="$(install_part_span "$disk" "$part")" || { install_log ERR "dualboot: cannot read $part on $disk"; return "$INSTALL_EX_PARTITION"; }
	pnum="$(grep -oE '[0-9]+$' <<<"$part")"
	parted -s "$disk" rm "$pnum" >>"$INSTALL_LOG" 2>&1 || { install_log ERR "dualboot: removing $part failed"; return "$INSTALL_EX_PARTITION"; }
	partprobe "$disk" >>"$INSTALL_LOG" 2>&1 || true
	udevadm settle >>"$INSTALL_LOG" 2>&1 || true
	install_free_region_over "$disk" "${span%% *}" || { install_log ERR "dualboot: no free region where $part was"; return "$INSTALL_EX_PARTITION"; }
}

# ---- orchestration ----------------------------------------------------------

install_uuid() {
	# install_uuid <device_partition> -> "UUID=<uuid>" (empty on failure)
	local u; u="$(blkid -s UUID -o value "$1" 2>/dev/null)"
	[[ -n "$u" ]] && echo "UUID=$u"
}

# True when a findmnt FSROOT fits a subvol= option in fstab.
install_fstab_subvol_ok() { [[ "$1" == /* && "$1" != *[[:space:],\\\"]* ]]; }

# install_btrfs_default_id <mount point> -> ID of the default btrfs subvolume
# (5 for the top level). Fails without btrfs-progs. Impure: runs btrfs.
install_btrfs_default_id() {
	local out
	out="$(btrfs subvolume get-default "$1" 2>/dev/null)" || return 1
	[[ "$out" =~ ^ID\ ([0-9]+) ]] || return 1
	echo "${BASH_REMATCH[1]}"
}

# install_btrfs_subvol_opt <mount point> <FSROOT> <OPTIONS> -> ",subvol=<FSROOT>",
# or nothing for the default subvolume. A mount without subvol= then follows a
# later set-default, as U-Boot does. Fails when fstab cannot hold the name.
install_btrfs_subvol_opt() {
	local id def
	[[ ",$3," =~ ,subvolid=([0-9]+), ]] && id="${BASH_REMATCH[1]}"
	if [[ -n "$id" ]] && def="$(install_btrfs_default_id "$1")" && [[ "$def" == "$id" ]]; then
		return 0
	fi
	install_fstab_subvol_ok "$2" || return 1
	echo ",subvol=$2"
}

install_map_current_boot() {
	# install_map_current_boot <target_fstab> <target_root_mount>
	# For "sd" mode (boot stays on the current media, rootfs on the target):
	# make the current media's /boot visible inside the target at /boot so kernel
	# and initramfs upgrades on the target land where u-boot actually reads them.
	# Mirrors the classic armbian-install behaviour:
	#   * dedicated /boot partition  -> mount it straight at /boot
	#   * /boot is a dir on the root -> mount that partition at /media/boot-media
	#                                   and bind /media/boot-media/boot -> /boot
	# All entries use nofail so a later-removed boot medium never blocks boot.
	local fstab="$1" mp="$2"
	local boot_src boot_uuid boot_fstype boot_fsroot boot_mopts boot_opts="defaults,nofail"
	# --nofsroot and subvol=: as for / below.
	boot_src="$(findmnt -no SOURCE --nofsroot /boot 2>/dev/null || true)"
	if [[ -n "$boot_src" ]]; then
		boot_uuid="$(install_uuid "$boot_src")"
		boot_fstype="$(findmnt -no FSTYPE /boot 2>/dev/null || true)"
		[[ -n "$boot_uuid" && -n "$boot_fstype" ]] \
			|| { install_log ERR "boot-map: cannot resolve current /boot partition ($boot_src)"; return "$INSTALL_EX_BOOTCFG"; }
		boot_fsroot="$(findmnt -no FSROOT /boot 2>/dev/null || true)"
		boot_mopts="$(findmnt -no OPTIONS /boot 2>/dev/null || true)"
		# A bind, as sd mode writes, has a directory as FSROOT. A subvolume lists it in subvol= too.
		[[ "$boot_fsroot" == / || ( "$boot_fstype" == btrfs && ",$boot_mopts," == *",subvol=$boot_fsroot,"* ) ]] \
			|| { install_log ERR "boot-map: /boot is a bind mount (${boot_src}[${boot_fsroot}]), cannot map it"; return "$INSTALL_EX_BOOTCFG"; }
		if [[ "$boot_fstype" == btrfs ]]; then
			boot_opts+="$(install_btrfs_subvol_opt /boot "$boot_fsroot" "$boot_mopts")" \
				|| { install_log ERR "boot-map: btrfs subvolume name not usable in fstab ($boot_fsroot)"; return "$INSTALL_EX_BOOTCFG"; }
		fi
		printf '%s\t/boot\t%s\t%s\t0\t2\n' "$boot_uuid" "$boot_fstype" "$boot_opts" >>"$fstab"
		install_log INFO "boot-map: target /boot -> current boot partition $boot_src ($boot_fstype)"
		return 0
	fi
	# /boot is a directory on the current media's root partition.
	local root_src root_media_uuid root_media_fstype root_fsroot root_mopts root_opts="defaults,nofail"
	# --nofsroot: blkid needs the bare device, not "/dev/mmcblk0p1[/@]".
	root_src="$(findmnt -no SOURCE --nofsroot / 2>/dev/null || true)"
	root_media_uuid="$(install_uuid "$root_src")"
	root_media_fstype="$(findmnt -no FSTYPE / 2>/dev/null || true)"
	[[ -n "$root_media_uuid" && -n "$root_media_fstype" ]] \
		|| { install_log ERR "boot-map: cannot resolve current root partition ($root_src)"; return "$INSTALL_EX_BOOTCFG"; }
	# btrfs: mount the root's own subvolume (/@ or /). subvol= only when it is not the default.
	root_fsroot="$(findmnt -no FSROOT / 2>/dev/null || true)"
	if [[ "$root_media_fstype" == btrfs ]]; then
		root_mopts="$(findmnt -no OPTIONS / 2>/dev/null || true)"
		root_opts+="$(install_btrfs_subvol_opt / "$root_fsroot" "$root_mopts")" \
			|| { install_log ERR "boot-map: btrfs subvolume name not usable in fstab ($root_fsroot)"; return "$INSTALL_EX_BOOTCFG"; }
	fi
	mkdir -p "$mp/media/boot-media" || { install_log ERR "boot-map: mkdir /media/boot-media failed"; return "$INSTALL_EX_BOOTCFG"; }
	printf '%s\t/media/boot-media\t%s\t%s\t0\t2\n' "$root_media_uuid" "$root_media_fstype" "$root_opts" >>"$fstab"
	printf '/media/boot-media/boot\t/boot\tnone\tbind,nofail\t0\t0\n' >>"$fstab"
	install_log INFO "boot-map: target /boot -> bind of current root $root_src (/media/boot-media/boot)"
	return 0
}

install_boot_firmware_dir() {
	# Where a raspi-firmware-style boot config (config.txt, cmdline.txt) lives:
	# /boot/firmware if that's mounted separately (current layout), else /boot
	# itself. Pure path logic except for the mount check.
	if findmnt -no TARGET /boot/firmware >/dev/null 2>&1; then
		echo /boot/firmware
	else
		echo /boot
	fi
}

install_rpi_style_boot() {
	# True if this board's firmware reads a static cmdline.txt straight off the
	# boot partition (Raspberry Pi's SoC/EEPROM bootrom) rather than running a
	# u-boot boot script that reads armbianEnv.txt. Detected by config.txt and
	# cmdline.txt sitting together in the current boot tree - both are specific
	# to this boot style and installed only by the raspi-firmware package.
	local dir; dir="$(install_boot_firmware_dir)"
	[[ -f "$dir/config.txt" && -f "$dir/cmdline.txt" ]]
}

install_sd_boot_dir() {
	# The CURRENT media's boot directory. A function so tests can point it at a
	# fixture instead of the real /boot.
	echo /boot
}

install_sd_env_file() {
	# The CURRENT media's boot config, rewritten by sd mode: armbianEnv.txt on
	# most u-boot boards, extlinux/extlinux.conf on distro-boot ones. Prints
	# nothing and returns 1 when the media carries neither.
	install_boot_cfg_file "$(install_sd_boot_dir)"
}

install_sd_capable() {
	# True when the CURRENT boot media's configuration can be pointed at a new
	# root filesystem: either a u-boot-readable armbianEnv.txt to rewrite, or a
	# Raspberry Pi-style static cmdline.txt. Guards both the mode menu and the
	# scenario pre-flight so a board whose firmware reads neither (no EFI, no
	# u-boot hook, no raspi firmware) never sees - or gets wiped by - sd mode.
	[[ -f "$(install_sd_env_file)" ]] || install_rpi_style_boot
}

install_rewrite_rpi_cmdline() {
	# install_rewrite_rpi_cmdline <cmdline_file> <root_uuid> [fs]
	# Point a raspi-firmware cmdline.txt's root= at <root_uuid> ("UUID=..."),
	# replacing whatever selector (LABEL=, UUID=, PARTUUID=, a device path) is
	# there now. UUID rather than the image's built-in LABEL=armbi_root: once
	# two disks both carry that label (the source media is still around), a
	# label lookup is ambiguous - a UUID is unique by construction.
	#
	# [fs], if given, also replaces rootfstype=: initramfs-tools' /scripts/local
	# mounts root with `mount -t "$ROOTFSTYPE"` whenever that key is set to
	# anything other than empty/"auto" (see /usr/share/initramfs-tools/scripts/
	# local) - a stale rootfstype=ext4 on a btrfs/f2fs root fails that mount
	# with the exact same "Invalid argument" a missing kernel module would,
	# regardless of root= being correct and the module being present.
	local file="$1" root_uuid="$2" fs="${3:-}"
	[[ -f "$file" ]] || return "$INSTALL_EX_BOOTCFG"
	grep -q 'root=' "$file" || { install_log ERR "rpi-cmdline: no root= in $file"; return "$INSTALL_EX_BOOTCFG"; }
	sed -i -E "s|root=[^ ]+|root=${root_uuid}|" "$file"
	if [[ -n "$fs" ]]; then
		if grep -q 'rootfstype=' "$file"; then
			sed -i -E "s|rootfstype=[^ ]+|rootfstype=${fs}|" "$file"
		else
			sed -i -E "s|\$| rootfstype=${fs}|" "$file"
		fi
	fi
}

# ---- root encryption (LUKS) -------------------------------------------------
#
# The same switches as the build framework (CRYPTROOT_*). The frontend sets
# them. The engine reads them only in install_crypt_* and in the run_* steps.
#   CRYPTROOT_ENABLE=yes          encrypt the root partition
#   CRYPTROOT_PASSPHRASE          passphrase (unless CRYPTROOT_AUTOUNLOCK=yes)
#   CRYPTROOT_AUTOUNLOCK=yes      unlock with a keyfile in the initramfs
#   CRYPTROOT_SSH_UNLOCK=yes      dropbear in the initramfs, for a remote unlock
#   CRYPTROOT_SSH_UNLOCK_PORT     dropbear port (default 2022)
#   CRYPTROOT_SSH_UNLOCK_KEYS     authorized_keys for dropbear (default /root/.ssh/authorized_keys)
#   CRYPTROOT_MAPPER              device-mapper name of the installed system (default armbian-root)
#   INSTALL_CRYPT_OPEN            device-mapper name during the install (default armbian-target)
#   CRYPTROOT_PARAMETERS          cryptsetup luksFormat options (default --pbkdf pbkdf2)
# The installer makes a new key for each installation, so the first-boot
# re-key (armbian-luks-rekey) of an image is not needed.

install_crypt_enabled() { [[ "${CRYPTROOT_ENABLE:-no}" == yes ]]; }

install_crypt_mode_ok() {
	# install_crypt_mode_ok <boot_mode> - true when the mode can boot an
	# encrypted root: the bootloader reads an unencrypted /boot. "sd" keeps the
	# initramfs of the current media.
	case "$1" in
		uefi|uefi-dualboot|bios|emmc|spi|standalone|mtd|ufs|native|split-emmc) return 0 ;;
		*) return 1 ;;
	esac
}

install_crypt_defaults() {
	# Fill the build defaults. The engine and the frontend call it.
	# The installed system always gets CRYPTROOT_MAPPER (armbian-root), also
	# when the running system holds that name. The install opens the target
	# as the first free armbian-target[-N]. Given names stay as they are.
	: "${CRYPTROOT_MAPPER:=armbian-root}"
	if [[ -z "${INSTALL_CRYPT_OPEN:-}" ]]; then
		local n=1
		INSTALL_CRYPT_OPEN=armbian-target
		while [[ -e "/dev/mapper/$INSTALL_CRYPT_OPEN" ]]; do
			n=$((n + 1))
			INSTALL_CRYPT_OPEN="armbian-target-$n"
		done
	fi
	: "${CRYPTROOT_PARAMETERS:=--pbkdf pbkdf2}"
	: "${CRYPTROOT_SSH_UNLOCK:=no}"
	: "${CRYPTROOT_SSH_UNLOCK_PORT:=2022}"
	: "${CRYPTROOT_SSH_UNLOCK_KEYS:=/root/.ssh/authorized_keys}"
	: "${CRYPTROOT_AUTOUNLOCK:=no}"
}

install_crypt_packages() {
	# Echo the packages that the running system needs for the encrypted root.
	# The rootfs copy carries them to the target.
	local p
	for p in cryptsetup cryptsetup-initramfs; do
		dpkg -s "$p" 2>/dev/null | grep -q '^Status: install ok installed' || echo "$p"
	done
	install_crypt_security_key_enabled && install_security_key_packages
	if [[ "${CRYPTROOT_SSH_UNLOCK:-no}" == yes ]]; then
		dpkg -s dropbear-initramfs 2>/dev/null | grep -q '^Status: install ok installed' || echo dropbear-initramfs
	fi
	return 0
}

# Overridable in tests. Impure: loads a kernel module.
_install_dm_crypt_ok() {
	[[ -d /sys/module/dm_crypt ]] || modprobe dm_crypt >/dev/null 2>&1
}

install_crypt_check() {
	# install_crypt_check <boot_mode> - the pre-flight. Logs the reason and
	# returns non-zero when the encrypted install cannot work. No changes.
	local mode="$1" missing
	install_crypt_defaults
	install_crypt_mode_ok "$mode" \
		|| { install_log ERR "crypt: boot mode '$mode' cannot boot an encrypted root"; return "$INSTALL_EX_USAGE"; }
	[[ "$CRYPTROOT_MAPPER" =~ ^[A-Za-z0-9_-]+$ ]] \
		|| { install_log ERR "crypt: bad mapper name '$CRYPTROOT_MAPPER'"; return "$INSTALL_EX_USAGE"; }
	[[ "$INSTALL_CRYPT_OPEN" =~ ^[A-Za-z0-9_-]+$ ]] \
		|| { install_log ERR "crypt: bad mapper name '$INSTALL_CRYPT_OPEN'"; return "$INSTALL_EX_USAGE"; }
	[[ ! -e "/dev/mapper/$INSTALL_CRYPT_OPEN" ]] \
		|| { install_log ERR "crypt: /dev/mapper/$INSTALL_CRYPT_OPEN exists; set another INSTALL_CRYPT_OPEN"; return "$INSTALL_EX_USAGE"; }
	if [[ "$CRYPTROOT_AUTOUNLOCK" != yes && -z "${CRYPTROOT_PASSPHRASE:-}" ]]; then
		install_log ERR "crypt: set a passphrase or the autounlock"
		return "$INSTALL_EX_USAGE"
	fi
	if install_crypt_security_key_enabled; then
		install_security_key_supported \
			|| { install_log ERR "crypt: this system cannot unlock with a security key (armbian-fido2 hook, systemd-cryptenroll, libfido2)"; return "$INSTALL_EX_TOOL"; }
		install_security_key_present \
			|| { install_log ERR "crypt: no security key found: insert it"; return "$INSTALL_EX_USAGE"; }
	fi
	if [[ "$CRYPTROOT_SSH_UNLOCK" == yes ]]; then
		[[ "$CRYPTROOT_SSH_UNLOCK_PORT" =~ ^[0-9]+$ ]] \
			|| { install_log ERR "crypt: bad SSH unlock port '$CRYPTROOT_SSH_UNLOCK_PORT'"; return "$INSTALL_EX_USAGE"; }
		grep -qE '^(ssh|ecdsa|sk-)' "$CRYPTROOT_SSH_UNLOCK_KEYS" 2>/dev/null \
			|| { install_log ERR "crypt: SSH unlock needs public keys in $CRYPTROOT_SSH_UNLOCK_KEYS"; return "$INSTALL_EX_USAGE"; }
	fi
	missing="$(install_crypt_packages | xargs)"
	[[ -z "$missing" ]] \
		|| { install_log ERR "crypt: install $missing first"; return "$INSTALL_EX_TOOL"; }
	command -v cryptsetup >/dev/null 2>&1 \
		|| { install_log ERR "crypt: cryptsetup missing"; return "$INSTALL_EX_TOOL"; }
	if ! _install_dm_crypt_ok; then
		# A kernel upgrade after boot removes the modules of the running kernel.
		if [[ ! -d "/lib/modules/$(uname -r)" ]]; then
			install_log ERR "crypt: no modules for the running kernel $(uname -r); reboot first"
		else
			install_log ERR "crypt: the running kernel has no dm_crypt"
		fi
		return "$INSTALL_EX_TOOL"
	fi
	return 0
}

install_crypt_format() {
	# install_crypt_format <partition> <keyfile_out>
	# LUKS-format <partition> and open it as /dev/mapper/$INSTALL_CRYPT_OPEN.
	# With autounlock, write a new random keyfile to <keyfile_out>; the
	# passphrase is not used then, as in the build.
	local part="$1" keyfile="$2"
	local -a params
	read -r -a params <<<"$CRYPTROOT_PARAMETERS"
	if [[ "$CRYPTROOT_AUTOUNLOCK" == yes ]]; then
		( umask 077; head -c 64 /dev/urandom >"$keyfile" ) \
			|| { install_log ERR "crypt: cannot write the keyfile"; return "$INSTALL_EX_FORMAT"; }
		cryptsetup luksFormat -q "${params[@]}" "$part" "$keyfile" >>"$INSTALL_LOG" 2>&1 \
			&& cryptsetup open --key-file "$keyfile" "$part" "$INSTALL_CRYPT_OPEN" >>"$INSTALL_LOG" 2>&1
	else
		printf '%s' "$CRYPTROOT_PASSPHRASE" | cryptsetup luksFormat -q "${params[@]}" --key-file - "$part" >>"$INSTALL_LOG" 2>&1 \
			&& printf '%s' "$CRYPTROOT_PASSPHRASE" | cryptsetup open --key-file - "$part" "$INSTALL_CRYPT_OPEN" >>"$INSTALL_LOG" 2>&1
	fi || { install_log ERR "crypt: LUKS format or open of $part failed"; return "$INSTALL_EX_FORMAT"; }
	udevadm settle >>"$INSTALL_LOG" 2>&1 || true
	[[ -b "/dev/mapper/$INSTALL_CRYPT_OPEN" ]] \
		|| { install_log ERR "crypt: /dev/mapper/$INSTALL_CRYPT_OPEN missing after open"; return "$INSTALL_EX_FORMAT"; }
	install_log INFO "crypt: $part is LUKS, open at /dev/mapper/$INSTALL_CRYPT_OPEN"
	if install_crypt_security_key_enabled; then
		install_crypt_security_key "$part" "$keyfile" || { install_crypt_close; return "$INSTALL_EX_FORMAT"; }
	fi
}

# ---- security key (FIDO2) ---------------------------------------------------
#
#   CRYPTROOT_SECURITY_KEY=yes      a FIDO2 security key unlocks the root at
#                                   boot, with a touch. A recovery key unlocks
#                                   without it. No keyfile stays in the initramfs.
#   CRYPTROOT_RECOVERY_KEY_FILE     where to write the recovery key (mode 600).
#                                   Unset: the CLI prints it at the end.
# The target needs the armbian-fido2 initramfs hook (armbian-bsp-cli). The
# install makes a new volume key, so the key slot protects this disk only.

install_crypt_security_key_enabled() { [[ "${CRYPTROOT_SECURITY_KEY:-no}" == yes ]]; }

install_security_key_supported() {
	# True when the running system, and so its copy, can unlock with a key.
	[[ -f /usr/share/initramfs-tools/hooks/armbian-fido2 ]] \
		&& command -v systemd-cryptenroll >/dev/null 2>&1 \
		&& compgen -G '/usr/lib/*/cryptsetup/libcryptsetup-token-systemd-fido2.so' >/dev/null \
		&& compgen -G '/usr/lib/*/libfido2.so.1' >/dev/null
}

install_security_key_packages() {
	# Echo the packages that the security key unlock still needs. Releases
	# before systemd 256 (bookworm, noble) have the token plugin in systemd.
	compgen -G '/usr/lib/*/libfido2.so.1' >/dev/null || echo libfido2-1
	if ! command -v systemd-cryptenroll >/dev/null 2>&1 \
		|| ! compgen -G '/usr/lib/*/cryptsetup/libcryptsetup-token-systemd-fido2.so' >/dev/null; then
		echo systemd-cryptsetup
	fi
	return 0
}

install_security_key_offered() {
	# True when the security key unlock works now, or after an install of
	# packages that the archive has. Board images lack systemd-cryptsetup.
	# A copy of a non-live image does not get host packages: the image itself
	# must unlock with the key. Only a live session carries them (the overlay).
	local img p
	if img="$(install_image_source)" && ! install_image_is_live_root "$img"; then
		install_image_key_ok "$img" || return 1
	fi
	install_security_key_supported && return 0
	[[ -f /usr/share/initramfs-tools/hooks/armbian-fido2 ]] || return 1
	for p in $(install_security_key_packages); do
		LC_ALL=C apt-cache policy "$p" 2>/dev/null | grep -q '^  Candidate: [^(]' || return 1
	done
}

install_security_key_target_ok() {
	# install_security_key_target_ok <target_root> - the target initramfs can
	# unlock with the key. A copy of an image does not get host packages.
	local root="$1"
	[[ -f "$root/usr/share/initramfs-tools/hooks/armbian-fido2" ]] \
		&& compgen -G "$root/usr/lib/*/cryptsetup/libcryptsetup-token-systemd-fido2.so" >/dev/null \
		&& compgen -G "$root/usr/lib/*/libfido2.so.1" >/dev/null
}

install_image_key_ok() {
	# install_image_key_ok <image> - a copy of <image> can unlock with the key.
	# The live root gets the host packages. A LUKS image opens with
	# INSTALL_IMAGE_KEY, as for the clone.
	local img="$1" key="${INSTALL_IMAGE_KEY:-/etc/rootfs.key}" map="armbian-image-key"
	local log="${INSTALL_LOG:-/dev/null}" mnt dev="$1" opened=0 busy=0 rc=1
	install_image_is_live_root "$img" && return 0
	mnt="$(mktemp -d)" || return 1
	if install_image_is_luks "$img"; then
		cryptsetup open --readonly --key-file "$key" "$img" "$map" >>"$log" 2>&1 && opened=1 && dev="/dev/mapper/$map"
	fi
	if mount -o ro "$dev" "$mnt" 2>>"$log"; then
		install_security_key_target_ok "$mnt" && rc=0
		umount "$mnt" 2>>"$log" || busy=1
	fi
	if [[ "$opened" == 1 && "$busy" == 0 ]]; then
		cryptsetup close "$map" >>"$log" 2>&1 || busy=1
	fi
	# rmdir fails while the mount stays. A mount or a mapping that stays would
	# keep the image in use.
	rmdir "$mnt" 2>/dev/null
	[[ "$busy" == 0 ]] || { install_log ERR "image: cannot release the key check of $img (mount $mnt, mapping $map)"; return 1; }
	return "$rc"
}

install_security_key_present() {
	# True when a FIDO2 device is plugged in: a hidraw node with the FIDO usage page 0xF1D0.
	local d
	for d in /sys/class/hidraw/hidraw*; do
		[[ -r "$d/device/report_descriptor" ]] || continue
		[[ "$(od -An -tx1 -v "$d/device/report_descriptor" | tr -d ' \n')" == *06d0f1* ]] && return 0
	done
	return 1
}

install_recovery_code() {
	# 8 groups of 5 digits, about 133 bits, as armbian-security-key. Digits:
	# the same keys on most keyboard layouts.
	local d="" i code=""
	while (( ${#d} < 40 )); do d+="$(head -c 1024 /dev/urandom | LC_ALL=C tr -dc 0-9)"; done
	for (( i = 0; i < 40; i += 5 )); do code+="${d:i:5}-"; done
	printf '%s' "${code%-}"
}

install_key_touch() {
	# install_key_touch create|confirm|done
	# The wizard shows why the key blinks. --progress: a "touch <step>" line on
	# stdout. Else a note on stderr.
	if [[ "${INSTALL_KEY_EVENTS:-0}" == 1 ]]; then
		echo "touch $1"
	else
		case "$1" in
			create) echo "Touch the security key: it makes the disk key." >&2 ;;
			confirm) echo "Touch the security key again: it confirms the disk key." >&2 ;;
		esac
	fi
}

install_crypt_security_key() {
	# install_crypt_security_key <luks_partition> <keyfile>
	# Enroll the security key and a recovery key. With autounlock, then remove
	# the keyfile slot: the key replaces it. A passphrase stays valid.
	local part="$1" keyfile="$2" rk tmp rc=0
	local -a unlock addkey
	if [[ "$CRYPTROOT_AUTOUNLOCK" == yes ]]; then
		unlock=(--unlock-key-file="$keyfile")
		addkey=(--key-file "$keyfile")
	else
		addkey=(--key-file -)
	fi
	install_log INFO "crypt: waiting for a touch of the security key"
	install_key_touch create
	local out
	out="$(mktemp)" || return "$INSTALL_EX_FORMAT"
	# The second touch: systemd-cryptenroll asks the key for the disk secret.
	PASSWORD="${CRYPTROOT_PASSPHRASE:-}" systemd-cryptenroll "${unlock[@]}" --fido2-device=auto \
		--fido2-with-client-pin=no --fido2-with-user-presence=yes "$part" 2>&1 \
		| while IFS= read -r l; do
			printf '%s\n' "$l" >>"$out"
			[[ "$l" == *"secret key generation"* ]] && install_key_touch confirm
		done
	rc="${PIPESTATUS[0]}"
	install_key_touch done
	cat "$out" >>"$INSTALL_LOG"
	if [[ "$rc" != 0 ]]; then
		# The cause for the user: the last message of systemd-cryptenroll.
		echo "The security key was not enrolled: $(grep -v '^(Hint\|^Please\|^Initializing\|^Generating\|^In order' "$out" | tail -n 1)" >&2
		rm -f "$out"
		install_log ERR "crypt: the security key was not enrolled"
		return "$INSTALL_EX_FORMAT"
	fi
	rm -f "$out"
	rk="$(install_recovery_code)"
	tmp="$(umask 077; mktemp)" || return "$INSTALL_EX_FORMAT"
	printf '%s' "$rk" >"$tmp" || rc=1
	# PBKDF2: argon2 can run out of memory in the initramfs of a small board.
	if [[ "$rc" == 0 && "$CRYPTROOT_AUTOUNLOCK" == yes ]]; then
		cryptsetup luksAddKey -q --pbkdf pbkdf2 "${addkey[@]}" "$part" "$tmp" >>"$INSTALL_LOG" 2>&1 || rc=1
	elif [[ "$rc" == 0 ]]; then
		printf '%s' "$CRYPTROOT_PASSPHRASE" | cryptsetup luksAddKey -q --pbkdf pbkdf2 "${addkey[@]}" "$part" "$tmp" >>"$INSTALL_LOG" 2>&1 || rc=1
	fi
	# A systemd-recovery token names the slot: systemd-cryptenroll
	# --wipe-slot=recovery revokes a lost recovery key.
	[[ "$rc" == 0 ]] && { install_luks_tag_slot "$part" "$tmp" systemd-recovery \
		|| install_log WARN "crypt: the recovery key slot has no token: it cannot be revoked by type"; }
	shred -u "$tmp" 2>/dev/null || rm -f "$tmp"
	[[ "$rc" == 0 ]] || { install_log ERR "crypt: the recovery key was not added"; return "$INSTALL_EX_FORMAT"; }
	if [[ "$CRYPTROOT_AUTOUNLOCK" == yes ]]; then
		cryptsetup luksRemoveKey "$part" "$keyfile" >>"$INSTALL_LOG" 2>&1 \
			|| { install_log ERR "crypt: cannot remove the install keyfile slot"; return "$INSTALL_EX_FORMAT"; }
	fi
	INSTALL_RECOVERY_KEY="$rk"
	# Line 2: the LUKS UUID, for a recovery key file on a USB stick (--api recovery-usb).
	if [[ -n "${CRYPTROOT_RECOVERY_KEY_FILE:-}" ]]; then
		# A new private file, renamed over the old one: an existing file keeps
		# its mode, and mv replaces a link in place of its target.
		local out
		out="$(umask 077; mktemp "$CRYPTROOT_RECOVERY_KEY_FILE.XXXXXX")" \
			&& printf '%s\n%s\n' "$rk" "$(cryptsetup luksUUID "$part")" >"$out" \
			&& mv -fT "$out" "$CRYPTROOT_RECOVERY_KEY_FILE" \
			|| { rm -f "$out"; install_log ERR "crypt: cannot write $CRYPTROOT_RECOVERY_KEY_FILE"; return "$INSTALL_EX_FORMAT"; }
	fi
	install_log INFO "crypt: the security key and a recovery key unlock $part"
}

install_luks_slot_of() {
	# install_luks_slot_of <luks_device> <keyfile> - the key slot that <keyfile> opens.
	LC_ALL=C cryptsetup open --test-passphrase -v --key-file "$2" "$1" 2>&1 \
		| sed -n 's/^Key slot \([0-9]*\) unlocked.*/\1/p'
}

install_luks_tag_slot() {
	# install_luks_tag_slot <luks_device> <keyfile> <type> - a LUKS2 token of
	# <type> on the slot of <keyfile>: a later tool finds the slot by type.
	local slot
	slot="$(install_luks_slot_of "$1" "$2")"
	[[ "$slot" =~ ^[0-9]+$ ]] || return 1
	printf '{"type":"%s","keyslots":["%s"]}' "$3" "$slot" | cryptsetup token import "$1" >>"$INSTALL_LOG" 2>&1
}

install_luks_slots_of_type() {
	# install_luks_slots_of_type <luks_device> <type> - "token_id slot" lines.
	cryptsetup luksDump --dump-json-metadata "$1" 2>/dev/null \
		| jq -r --arg t "$2" '.tokens | to_entries[] | select(.value.type == $t) | "\(.key) \(.value.keyslots[])"'
}

_install_recovery_usb_pick() {
	# Pure: from lsblk -J -l -b -o NAME,PKNAME,PATH,TYPE,TRAN,FSTYPE,LABEL,SIZE,MOUNTPOINTS
	# (a flat list: PKNAME names the disk of a partition) on stdin, print
	# "path<TAB>label<TAB>size" of the FAT and exFAT partitions on USB disks
	# without an ISO (the install media). A desktop mounts a stick under /media
	# or /run/media: that counts as unmounted. Another mount (a system on USB,
	# its /boot/efi) excludes the disk.
	jq -r '[.blockdevices[]] as $all
		| $all[] | select(.type == "part" and (.fstype == "vfat" or .fstype == "exfat"))
		| . as $p
		| ($all[] | select(.type == "disk" and .name == $p.pkname)) as $d
		| select($d.tran == "usb" and $d.fstype != "iso9660")
		| select([$all[] | select(.name == $d.name or .pkname == $d.name)
			| .mountpoints // [] | .[] | select(. != null)
			| select(startswith("/media/") or startswith("/run/media/") | not)] | length == 0)
		| select([$all[] | select(.pkname == $d.name and .fstype == "iso9660")] | length == 0)
		| [$p.path, ($p.label // ""), ($p.size | tostring)] | @tsv'
}

install_recovery_usb_list() {
	# The USB stick partitions that can take a recovery key file.
	lsblk -J -l -b -o NAME,PKNAME,PATH,TYPE,TRAN,FSTYPE,LABEL,SIZE,MOUNTPOINTS 2>/dev/null | _install_recovery_usb_pick
}

install_recovery_usb() {
	# install_recovery_usb <luks_device> <usb_partition>
	# Add a random key file slot to <luks_device>, unlocked with the recovery
	# key in CRYPTROOT_RECOVERY_KEY, and write the file armbian-recovery-<first
	# 8 of the LUKS UUID>.key to <usb_partition>. The initramfs (armbian-fido2)
	# looks for it when the security key is missing. A failure removes the slot.
	local dev="$1" usb="$2" uuid name tmp mnt rc=0
	[[ -n "${CRYPTROOT_RECOVERY_KEY:-}" ]] || { echo "armbian-install: CRYPTROOT_RECOVERY_KEY is not set" >&2; return "$INSTALL_EX_USAGE"; }
	cryptsetup isLuks "$dev" 2>/dev/null || { echo "armbian-install: $dev is not LUKS" >&2; return "$INSTALL_EX_USAGE"; }
	install_recovery_usb_list | cut -f1 | grep -qxF "$usb" \
		|| { echo "armbian-install: $usb is not a FAT or exFAT partition on a USB stick" >&2; return "$INSTALL_EX_USAGE"; }
	# A desktop mount: other users could read the key file. Unmount it first.
	while findmnt -rno TARGET -S "$usb" >/dev/null 2>&1; do
		umount "$usb" 2>/dev/null || { echo "armbian-install: $usb is in use: close its files, then try again" >&2; return "$INSTALL_EX_USAGE"; }
	done
	uuid="$(cryptsetup luksUUID "$dev")" || return "$INSTALL_EX_USAGE"
	name="armbian-recovery-${uuid:0:8}.key"
	tmp="$(umask 077; mktemp)" || return "$INSTALL_EX_FORMAT"
	head -c 64 /dev/urandom >"$tmp" && [[ "$(stat -c %s "$tmp")" == 64 ]] || rc=1
	# A random key: the minimum PBKDF2 cost, as armbian-security-key.
	[[ "$rc" == 0 ]] && { printf '%s' "$CRYPTROOT_RECOVERY_KEY" | cryptsetup luksAddKey -q --pbkdf pbkdf2 --pbkdf-force-iterations 1000 \
		--key-file - "$dev" "$tmp" >/dev/null 2>&1 || rc=2; }
	if [[ "$rc" == 0 ]]; then
		# Root only while the file is written: FAT has no file permissions.
		mnt="$(mktemp -d)" && mount -o umask=077 "$usb" "$mnt" || rc=3
		# Only this private mount, as enroll-disk --usb: a desktop that
		# mounted the stick meanwhile would show the file to other users.
		if [[ "$rc" == 0 ]] && ! [[ "$(findmnt -rno TARGET -S "$usb" | wc -l)" == 1 \
			&& ",$(findmnt -rno OPTIONS "$mnt")," == *,fmask=0077,* ]]; then
			echo "armbian-install: $usb was mounted elsewhere: unmount it, then try again" >&2
			umount "$mnt" 2>/dev/null
			rc=4
		fi
		if [[ "$rc" == 0 ]]; then
			# The new file first: an older one stays until the new one is on the stick.
			rm -f "$mnt/$name.new"
			{ cat "$tmp" >"$mnt/$name.new" && sync -f "$mnt/$name.new" && mv -fT "$mnt/$name.new" "$mnt/$name" && sync -f "$mnt"; } \
				|| { rm -f "$mnt/$name.new"; rc=3; }
			umount "$mnt" || rc=3
		fi
		rmdir "$mnt" 2>/dev/null
		[[ "$rc" == 0 ]] || cryptsetup luksRemoveKey "$dev" "$tmp" >/dev/null 2>&1
	fi
	# The new stick replaces the older ones: their slots go, so a lost stick
	# stops opening the disk. Only after the new file is on the stick.
	if [[ "$rc" == 0 ]]; then
		local new_slot id slot
		new_slot="$(install_luks_slot_of "$dev" "$tmp")"
		while read -r id slot; do
			[[ -n "$id" && "$slot" != "$new_slot" ]] || continue
			cryptsetup luksKillSlot -q --key-file "$tmp" "$dev" "$slot" >/dev/null 2>&1 \
				&& cryptsetup token remove --token-id "$id" "$dev" >/dev/null 2>&1 \
				|| echo "armbian-install: cannot revoke the older recovery stick (key slot $slot)" >&2
		done < <(install_luks_slots_of_type "$dev" armbian-recovery-usb)
		install_luks_tag_slot "$dev" "$tmp" armbian-recovery-usb \
			|| echo "armbian-install: the key slot of $name has no token: a new stick will not replace it" >&2
	fi
	shred -u "$tmp" 2>/dev/null || rm -f "$tmp"
	case "$rc" in
		0) echo "$name" ;;
		1) echo "armbian-install: cannot make a key file" >&2; return "$INSTALL_EX_FORMAT" ;;
		2) echo "armbian-install: the recovery key does not open $dev" >&2; return "$INSTALL_EX_USAGE" ;;
		4) return "$INSTALL_EX_USAGE" ;;
		*) echo "armbian-install: cannot write $name to $usb" >&2; return "$INSTALL_EX_TRANSFER" ;;
	esac
}

install_crypt_close() {
	# Best effort: close the mapping that install_crypt_format opened.
	install_crypt_enabled || return 0
	[[ -e "/dev/mapper/${INSTALL_CRYPT_OPEN:-}" ]] && cryptsetup close "$INSTALL_CRYPT_OPEN" >>"$INSTALL_LOG" 2>&1
	return 0
}

install_crypt_bootarg() {
	# install_crypt_bootarg <boot_cfg_file> <luks_uuid> - the root= value for a
	# boot config. armbianEnv.txt also gets cryptdevice=, as the build writes it.
	case "$1" in
		*/armbianEnv.txt) echo "/dev/mapper/$CRYPTROOT_MAPPER cryptdevice=UUID=$2:$CRYPTROOT_MAPPER" ;;
		*)                echo "/dev/mapper/$CRYPTROOT_MAPPER" ;;
	esac
}

install_source_crypt_names() {
	# Echo the crypttab names of the running system's encrypted mounts (/ and
	# /boot). The target must not inherit these entries. Impure: reads mounts.
	local src name
	for src in $(findmnt -no SOURCE --nofsroot / 2>/dev/null) $(findmnt -no SOURCE --nofsroot /boot 2>/dev/null); do
		[[ "$src" == /dev/mapper/* ]] || continue
		name="${src#/dev/mapper/}"
		[[ "$(dmsetup info -c --noheadings -o uuid "$name" 2>/dev/null)" == CRYPT-* ]] && echo "$name"
	done
	return 0
}

install_initrd_rebuild_needed() {
	# install_initrd_rebuild_needed <crypt> - true when the target needs a new
	# initramfs also for ext4. A live boot's initramfs comes from the image:
	# a crypt image's initramfs waits for the image's LUKS root.
	[[ "$1" == 1 ]] || _install_live_boot || [[ -n "$(install_source_crypt_names)" ]]
}

# Overridable in tests. Impure: reads the live-boot run directory.
_install_live_boot() { [[ -d /run/live ]]; }

install_crypt_configure_target() {
	# install_crypt_configure_target <rootfs> <luks_partition> <keyfile>
	# Write the target's crypttab, keyfile, initramfs and dropbear settings.
	# Also drop what the copy took over from an encrypted running system.
	# Without CRYPTROOT_ENABLE it only does the clean-up.
	local rootfs="$1" part="$2" keyfile="${3:-}"
	local crypttab="$rootfs/etc/crypttab" hook="$rootfs/etc/cryptsetup-initramfs/conf-hook" name

	# The running system's entries name devices that the target does not boot.
	if [[ -f "$crypttab" ]]; then
		for name in $(install_source_crypt_names) ${CRYPTROOT_MAPPER:+"$CRYPTROOT_MAPPER"}; do
			sed -i -E "/^[[:space:]]*${name}[[:space:]]/d" "$crypttab"
		done
	fi
	# An image keyfile and its first-boot re-key do not belong to the target.
	rm -f "$rootfs/etc/rootfs.key" "$rootfs/etc/rootfs.key.new" "$rootfs/etc/rootfs.key.old" \
		"$rootfs/etc/systemd/system/multi-user.target.wants/armbian-luks-rekey.service"
	[[ -f "$hook" ]] && sed -i '/^KEYFILE_PATTERN=\/etc\/rootfs\.key$/d' "$hook"

	install_crypt_enabled || return 0
	if install_crypt_security_key_enabled && ! install_security_key_target_ok "$rootfs"; then
		install_log ERR "crypt: the target has no FIDO2 unlock (armbian-fido2 hook, systemd-cryptsetup, libfido2-1)"
		return "$INSTALL_EX_BOOTCFG"
	fi
	local uuid keyspec=none
	uuid="$(blkid -s UUID -o value "$part" 2>/dev/null)"
	[[ -n "$uuid" ]] || { install_log ERR "crypt: no UUID on $part"; return "$INSTALL_EX_BOOTCFG"; }
	# A new LUKS container: armbian-security-key enroll-disk needs this mark.
	mkdir -p "$rootfs/etc/armbian" && touch "$rootfs/etc/armbian/luks-own-volume-key"
	# A security key replaces the keyfile: the initramfs asks for the key.
	if [[ "$CRYPTROOT_AUTOUNLOCK" == yes ]] && ! install_crypt_security_key_enabled; then
		keyspec=/etc/rootfs.key
		install -m 600 "$keyfile" "$rootfs/etc/rootfs.key" \
			|| { install_log ERR "crypt: cannot copy the keyfile"; return "$INSTALL_EX_BOOTCFG"; }
		mkdir -p "$rootfs/etc/initramfs-tools/conf.d" "$(dirname "$hook")"
		echo "UMASK=0077" >"$rootfs/etc/initramfs-tools/conf.d/key-umask.conf"
		echo "KEYFILE_PATTERN=/etc/rootfs.key" >>"$hook"
	fi
	# "initramfs": the cryptsetup hook takes the entry. It cannot match it to
	# an open device: the install opens the target as $INSTALL_CRYPT_OPEN.
	echo "$CRYPTROOT_MAPPER UUID=$uuid $keyspec luks,initramfs" >>"$crypttab"
	# Put cryptsetup into the initramfs, also when the hook cannot see the
	# mapping from the install chroot.
	mkdir -p "$(dirname "$hook")"
	grep -q '^CRYPTSETUP=y' "$hook" 2>/dev/null || echo "CRYPTSETUP=y" >>"$hook"

	if [[ "$CRYPTROOT_SSH_UNLOCK" == yes ]]; then
		local dir="$rootfs/etc/dropbear/initramfs" conf=dropbear.conf
		[[ -d "$dir" ]] || { dir="$rootfs/etc/dropbear-initramfs"; conf=config; }
		[[ -d "$dir" ]] || { install_log ERR "crypt: dropbear-initramfs is not in the target"; return "$INSTALL_EX_BOOTCFG"; }
		install -m 600 "$CRYPTROOT_SSH_UNLOCK_KEYS" "$dir/authorized_keys" \
			|| { install_log ERR "crypt: cannot copy $CRYPTROOT_SSH_UNLOCK_KEYS"; return "$INSTALL_EX_BOOTCFG"; }
		# Another port than the system's sshd avoids the "host key changed" warning.
		sed -i '/^DROPBEAR_OPTIONS=/d' "$dir/$conf" 2>/dev/null
		echo "DROPBEAR_OPTIONS=\"-I 100 -j -k -p ${CRYPTROOT_SSH_UNLOCK_PORT} -s -c cryptroot-unlock\"" >>"$dir/$conf"
	fi
	install_log INFO "crypt: target crypttab: $CRYPTROOT_MAPPER UUID=$uuid $keyspec luks,initramfs"
}

# ---- image clone (live ISO) -------------------------------------------------
#
# A live ISO carries its root as one btrfs image, /live/filesystem.btrfs, plain
# or in a LUKS2 container with the image key (/etc/rootfs.key). The install
# clones the image to the root partition block by block. This is much faster
# than a file copy. The first boot grows the root (armbian-resize-filesystem).
# A LUKS image is cloned as it is by default: the target keeps the image key
# and the LUKS UUID until armbian-luks-rekey runs. Then the initramfs of the
# image matches the target, and the install does not make a new one.
#   INSTALL_IMAGE              image path (default /run/live/medium/live/filesystem.btrfs)
#   INSTALL_IMAGE_KEY          key of a LUKS image (default /etc/rootfs.key)
#   INSTALL_IMAGE_CLONE=no     use the file copy
#   INSTALL_IMAGE_DECRYPT=yes  LUKS image: install without encryption
#   INSTALL_IMAGE_REENCRYPT=yes LUKS image: new key and volume key before the grow
#   CRYPTROOT_ENABLE=yes       new LUKS with a new key, the image cloned into it

install_image_source() {
	# Echo the image when a clone is possible: a live boot with the image.
	local img="${INSTALL_IMAGE:-/run/live/medium/live/filesystem.btrfs}"
	[[ "${INSTALL_IMAGE_CLONE:-yes}" != no ]] || return 1
	_install_live_boot || [[ -n "${INSTALL_IMAGE:-}" ]] || return 1
	[[ -f "$img" ]] || return 1
	echo "$img"
}

install_image_is_luks() { cryptsetup isLuks "$1" >/dev/null 2>&1; }

install_image_mode() {
	# install_image_mode <image> - how the clone handles encryption:
	#   plain   - plain image, plain target
	#   new     - new LUKS on the target, the plain image cloned into it
	#   keep    - LUKS image cloned as it is, image key
	#   rekey   - as keep, then a new key and volume key
	#   decrypt - LUKS image, plain target
	local luks=0
	install_image_is_luks "$1" && luks=1
	if install_crypt_enabled; then echo new
	elif [[ "$luks" == 0 ]]; then echo plain
	elif [[ "${INSTALL_IMAGE_DECRYPT:-no}" == yes ]]; then echo decrypt
	elif [[ "${INSTALL_IMAGE_REENCRYPT:-no}" == yes ]]; then echo rekey
	else echo keep
	fi
}

install_image_copy() {
	# install_image_copy <src> <dst> [progress_fd] [lo] [hi]
	# Copy <src> to the start of block device <dst> in 64 MiB pieces, with up to
	# 8 at once: the reads of a compressed or encrypted source use more CPUs.
	# Emit percentages lo..hi to progress_fd.
	local src="$1" dst="$2" pfd="${3:-1}" lo="${4:-0}" hi="${5:-100}"
	local size pieces n done=0 p last="$lo" rc_file
	size="$(blockdev --getsize64 "$src" 2>/dev/null || stat -L -c %s "$src")" || return "$INSTALL_EX_TRANSFER"
	(( size <= $(blockdev --getsize64 "$dst") )) \
		|| { install_log ERR "image: $src ($size B) does not fit $dst"; return "$INSTALL_EX_NOSPACE"; }
	pieces=$(( (size + 67108863) / 67108864 ))
	n="$(nproc 2>/dev/null || echo 2)"; (( n > 8 )) && n=8
	rc_file="$(mktemp)"
	# A piece counts only when dd copied all its bytes: a zero exit status alone
	# also covers a short read. Direct I/O needs whole 4 KiB blocks.
	# editorconfig-checker-disable
	{
		seq 0 $((pieces - 1)) \
			| xargs -P "$n" -I{} sh -c '
				off=$(($3 * 67108864)); len=$(($4 - off)); [ "$len" -gt 67108864 ] && len=67108864
				oflag=seek_bytes; [ $((len % 4096)) -eq 0 ] && oflag=direct,seek_bytes
				out=$(LC_ALL=C dd if="$1" of="$2" bs=16M iflag=fullblock,skip_bytes,count_bytes oflag=$oflag skip=$off seek=$off count=$len conv=notrunc 2>&1) || { echo "$out" >&2; exit 1; }
				got=$(printf "%s\n" "$out" | awk "/bytes/ { n = \$1 } END { print n }")
				[ "$got" = "$len" ] || { echo "image: piece $3: $got of $len bytes" >&2; exit 1; }
				echo ok' _ "$src" "$dst" {} "$size"
		echo "${PIPESTATUS[1]}" >"$rc_file"
	} 2>>"$INSTALL_LOG" | while read -r _; do
		done=$((done + 1))
		p=$((lo + (hi - lo) * done / pieces))
		if ((p != last)); then echo "$p" >&"$pfd"; last=$p; fi
	done
	# editorconfig-checker-enable
	local rc; rc="$(cat "$rc_file")"; rm -f "$rc_file"
	sync
	[[ "$rc" == 0 ]] || { install_log ERR "image: copy of $src to $dst failed ($rc)"; return "$INSTALL_EX_TRANSFER"; }
	install_log INFO "image: $src copied to $dst ($size B, $n at once)"
}

install_image_fix_btrfs() {
	# install_image_fix_btrfs <device> - a new filesystem UUID. The clone then
	# does not collide with the live root. The first boot grows it.
	# btrfstune -u, not -m: GRUB reads the root without a /boot partition.
	local dev="$1"
	btrfstune -f -u "$dev" >>"$INSTALL_LOG" 2>&1 \
		|| { install_log ERR "image: btrfstune -u $dev failed"; return "$INSTALL_EX_FORMAT"; }
	btrfs device scan "$dev" >>"$INSTALL_LOG" 2>&1 || true
}

install_image_keeps_initramfs() {
	# install_image_keeps_initramfs <mode> <image> - true when the initramfs
	# that the install copies boots the target: the running /boot comes from
	# this image (the live root), and the mode keeps its boot setup: no
	# encryption, or the LUKS image as it is with the mapper name of the image
	# (armbian-root) and without SSH unlock.
	install_image_is_live_root "$2" || return 1
	case "$1" in
		plain) return 0 ;;
		keep) [[ "${CRYPTROOT_MAPPER:-armbian-root}" == armbian-root && "${CRYPTROOT_SSH_UNLOCK:-no}" != yes ]] ;;
		*) return 1 ;;
	esac
}

install_image_is_live_root() {
	# install_image_is_live_root <image> - the live system runs from <image>.
	_install_live_boot && [[ "$(readlink -f "$1")" == "$(readlink -f /run/live/medium/live/filesystem.btrfs)" ]]
}

install_crypt_payload_offset_mib() {
	# install_crypt_payload_offset_mib <data_bytes> - the LUKS data offset in MiB
	# that luksFormat with CRYPTROOT_PARAMETERS gives: a format of a sparse
	# temporary file, read back with luksDump. The minimum PBKDF2 cost keeps it
	# fast; it does not change the layout.
	local data="$1" tmp key params=() fast=(--pbkdf pbkdf2 --pbkdf-force-iterations 1000) off
	read -r -a params <<<"${CRYPTROOT_PARAMETERS:-}"
	# PBKDF options of the user conflict with the fast settings. Keep them as
	# they are: the probe then also rejects bad values before the wipe.
	[[ " ${params[*]} " =~ \ (--pbkdf|--pbkdf-force-iterations|--iter-time|-i|--pbkdf-memory|--pbkdf-parallel)(=|\ ) ]] && fast=()
	tmp="$(mktemp)" && key="$(mktemp)" || return 1
	head -c 32 /dev/urandom >"$key"
	truncate -s $((data + 1024 * 1048576)) "$tmp"
	if cryptsetup luksFormat -q "${params[@]}" "${fast[@]}" --key-file "$key" "$tmp" >>"$INSTALL_LOG" 2>&1; then
		# LUKS2: "offset: <bytes> [bytes]" of the data segment. LUKS1: "Payload offset: <sectors>".
		off="$(LC_ALL=C cryptsetup luksDump "$tmp" 2>/dev/null | awk '
			/^Payload offset:/ { print $3 * 512; exit }
			/^Data segments:/ { d = 1 }
			d && /^[[:space:]]*offset:/ { print $2; exit }')"
	fi
	rm -f "$tmp" "$key"
	[[ "$off" =~ ^[0-9]+$ ]] || { install_log ERR "crypt: cannot read the LUKS data offset of CRYPTROOT_PARAMETERS '${CRYPTROOT_PARAMETERS:-}'"; return 1; }
	echo $(((off + 1048575) / 1048576))
}

install_image_check() {
	# install_image_check <image> <mode> <disk_bytes> <plan> - before the disk
	# is wiped: the image fits the root partition of the plan, and its default
	# subvolume is @, which fstab and GRUB name.
	local img="$1" mode="$2" cap="$3" plan="$4" size need reserved root sub="" map="armbian-image-check" key="${INSTALL_IMAGE_KEY:-/etc/rootfs.key}"
	# -L: INSTALL_IMAGE can be a link.
	size="$(stat -L -c %s "$img")" || return "$INSTALL_EX_TRANSFER"
	# The start offset and the other partitions of the plan, in MiB. Mode new
	# adds a LUKS header. 16 MiB for the alignment.
	reserved="$(awk -F'[=:]' '/^start=/ { r += $2 } /^part=/ && $2 != "root" && $3 ~ /^[0-9]+MiB$/ { r += $3 + 0 } END { print r + 0 }' <<<"$plan")"
	# Mode new: the LUKS header. Its size follows CRYPTROOT_PARAMETERS (--offset,
	# --align-payload, ...): measure it.
	if [[ "$mode" == new ]]; then
		local off
		off="$(install_crypt_payload_offset_mib "$size")" || return "$INSTALL_EX_FORMAT"
		reserved=$((reserved + off))
	fi
	need=$((size + (reserved + 16) * 1048576))
	((cap >= need)) || { install_log ERR "image: $img ($size B) does not fit the disk ($cap B)"; return "$INSTALL_EX_NOSPACE"; }
	if install_image_is_live_root "$img"; then
		sub="$(findmnt -no FSROOT /run/live/rootfs/filesystem.btrfs 2>/dev/null)"
	else
		root="$(mktemp -d)" || return "$INSTALL_EX_TRANSFER"
		local dev="$img" opened=0
		if install_image_is_luks "$img"; then
			cryptsetup open --readonly --key-file "$key" "$img" "$map" >>"$INSTALL_LOG" 2>&1 && opened=1 && dev="/dev/mapper/$map"
		fi
		local busy=0
		if mount -o ro "$dev" "$root" 2>>"$INSTALL_LOG"; then
			sub="/$(btrfs subvolume get-default "$root" 2>/dev/null | awk '{ print $NF }')"
			umount "$root" 2>>"$INSTALL_LOG" || busy=1
		fi
		if [[ "$opened" == 1 && "$busy" == 0 ]]; then
			cryptsetup close "$map" >>"$INSTALL_LOG" 2>&1 || busy=1
		fi
		# A mount or a mapping that stays would keep the image in use: stop here.
		[[ "$busy" == 0 ]] || { install_log ERR "image: cannot release the check of $img (mount $root, mapping $map)"; return "$INSTALL_EX_TRANSFER"; }
		rmdir "$root"
	fi
	[[ "$sub" == /@ ]] || { install_log ERR "image: the default subvolume of $img is '${sub:-unknown}', not @"; return "$INSTALL_EX_FORMAT"; }
}

install_image_clone_root() {
	# install_image_clone_root <image> <mode> <root_partition> <keyfile_out> [progress_fd]
	# <mode>: from install_image_mode.
	# Clone the image to the root partition. Set INSTALL_IMAGE_ROOT_DEV to the
	# device to mount: the partition, or the opened LUKS mapping. <keyfile_out>
	# gets the key of the target when it is LUKS with a key file.
	local img="$1" mode="$2" part="$3" keyfile="$4" pfd="${5:-1}" src dev rc=0
	INSTALL_IMAGE_ROOT_DEV=""
	local key="${INSTALL_IMAGE_KEY:-/etc/rootfs.key}" imgmap="armbian-image"
	install_log INFO "image: clone $img to $part, mode $mode"
	case "$mode" in
		keep|rekey|decrypt)
			[[ -r "$key" ]] || { install_log ERR "image: $img is LUKS, but $key is missing"; return "$INSTALL_EX_FORMAT"; } ;;
	esac
	# The source of a plain target: the image, or the opened LUKS image.
	src="$img"
	if [[ "$mode" == decrypt ]] || { [[ "$mode" == new ]] && install_image_is_luks "$img"; }; then
		cryptsetup open --readonly --key-file "$key" "$img" "$imgmap" >>"$INSTALL_LOG" 2>&1 \
			|| { install_log ERR "image: cannot open $img"; return "$INSTALL_EX_FORMAT"; }
		src="/dev/mapper/$imgmap"
	fi
	case "$mode" in
		plain|decrypt)
			install_image_copy "$src" "$part" "$pfd" 0 85 || rc=$?
			dev="$part" ;;
		new)
			install_crypt_format "$part" "$keyfile" || rc=$?
			[[ "$rc" == 0 ]] && { install_image_copy "$src" "/dev/mapper/$INSTALL_CRYPT_OPEN" "$pfd" 0 85 || rc=$?; }
			dev="/dev/mapper/$INSTALL_CRYPT_OPEN" ;;
		keep|rekey)
			# The LUKS UUID of the image stays: the initramfs of the image names it.
			install_image_copy "$img" "$part" "$pfd" 0 85 || rc=$?
			if [[ "$rc" == 0 && "$mode" == rekey ]]; then
				install_image_rekey "$part" "$key" "$keyfile" || rc=$?
			elif [[ "$rc" == 0 ]]; then
				install -m 600 "$key" "$keyfile" || rc=$INSTALL_EX_FORMAT
			fi
			# The mapping covers the partition. The first boot grows btrfs in it.
			if [[ "$rc" == 0 ]]; then
				cryptsetup open --key-file "$keyfile" "$part" "$INSTALL_CRYPT_OPEN" >>"$INSTALL_LOG" 2>&1 \
					|| { install_log ERR "image: cannot open LUKS on $part"; rc=$INSTALL_EX_FORMAT; }
			fi
			dev="/dev/mapper/$INSTALL_CRYPT_OPEN" ;;
	esac
	[[ "$src" == "/dev/mapper/$imgmap" ]] && cryptsetup close "$imgmap" >>"$INSTALL_LOG" 2>&1
	[[ "$rc" == 0 ]] || return "$rc"
	udevadm settle >>"$INSTALL_LOG" 2>&1 || true
	install_image_fix_btrfs "$dev" || return
	INSTALL_IMAGE_ROOT_DEV="$dev"
}

install_image_grub_start() {
	# install_image_grub_start <boot_partition> <esp_partition>
	# Run grub-install from the live system in the background, during the clone.
	# The target is a clone of the live system: the same GRUB. It needs a /boot
	# partition: the root does not exist yet. install_image_grub_wait ends it.
	local boot="$1" esp="$2" arch
	INSTALL_GRUB_BG="" INSTALL_GRUB_INSTALLED=0
	case "$(uname -m)" in
		x86_64) arch=x86_64-efi ;;
		aarch64) arch=arm64-efi ;;
		riscv64) arch=riscv64-efi ;;
		*) return 0 ;;
	esac
	command -v grub-install >/dev/null && [[ -d "/usr/lib/grub/$arch" ]] || return 0
	INSTALL_GRUB_BG="$(mktemp -d)" || return 0
	mount "$boot" "$INSTALL_GRUB_BG" || { rmdir "$INSTALL_GRUB_BG"; INSTALL_GRUB_BG=""; return 0; }
	mkdir -p "$INSTALL_GRUB_BG/efi"
	mount "$esp" "$INSTALL_GRUB_BG/efi" || { umount "$INSTALL_GRUB_BG"; rmdir "$INSTALL_GRUB_BG"; INSTALL_GRUB_BG=""; return 0; }
	# Same as install_grub_install, mode solo.
	grub-install --target="$arch" --efi-directory="$INSTALL_GRUB_BG/efi" --boot-directory="$INSTALL_GRUB_BG" \
		--bootloader-id=Armbian --removable >>"$INSTALL_LOG" 2>&1 &
	INSTALL_GRUB_PID=$!
}

install_image_grub_wait() {
	# Wait for install_image_grub_start. On success, install_grub_install only
	# writes grub.cfg. On failure, it runs grub-install as usual. Returns an
	# error when a temporary mount stays.
	[[ -n "${INSTALL_GRUB_BG:-}" ]] || return 0
	if wait "$INSTALL_GRUB_PID"; then
		INSTALL_GRUB_INSTALLED=1
	else
		install_log WARN "image: grub-install during the clone failed, running it again"
	fi
	# A busy mount keeps the target in use: detach it at least, else stop.
	local m rc=0
	for m in "$INSTALL_GRUB_BG/efi" "$INSTALL_GRUB_BG"; do
		umount "$m" 2>/dev/null || umount -l "$m" 2>/dev/null \
			|| { install_log ERR "image: cannot unmount $m"; rc=$INSTALL_EX_BOOTLOADER; }
	done
	[[ "$rc" == 0 ]] || return "$rc"
	rmdir "$INSTALL_GRUB_BG" 2>/dev/null
	INSTALL_GRUB_BG=""
}

install_image_rekey() {
	# install_image_rekey <luks_partition> <image_key> <keyfile_out>
	# A new key file and a new volume key. The pass covers the whole partition,
	# also the space after the image: no data there stays under the shared image
	# key. Its time grows with the partition size. Off by default.
	local part="$1" key="$2" keyfile="$3"
	( umask 077; head -c 64 /dev/urandom >"$keyfile" ) || return "$INSTALL_EX_FORMAT"
	cryptsetup luksAddKey --pbkdf pbkdf2 --pbkdf-force-iterations 1000 --key-file "$key" "$part" "$keyfile" >>"$INSTALL_LOG" 2>&1 \
		&& cryptsetup luksRemoveKey "$part" "$key" >>"$INSTALL_LOG" 2>&1 \
		&& cryptsetup reencrypt -q --resilience none --key-file "$keyfile" --pbkdf pbkdf2 --pbkdf-force-iterations 1000 "$part" >>"$INSTALL_LOG" 2>&1 \
		|| { install_log ERR "image: re-encryption of $part failed"; return "$INSTALL_EX_FORMAT"; }
	install_log INFO "image: $part has a new key and volume key"
}

install_image_live_changes() {
	# install_image_live_changes <target_root> [upper]
	# Put the changes of the live session (the overlay upper layer: users, Wi-Fi,
	# settings) onto the target, then remove the live-only files that the ISO
	# lists in /etc/armbian-live-files. Overlay whiteouts delete their path.
	local root="$1" upper="${2:-/run/live/overlay/rw}"
	if [[ -d "$upper" ]]; then
		# The clone has the size of the image. The changes can be larger (the
		# packages of a desktop switch in the apt cache): grow first.
		install_image_grow_root "$root"
		install_image_overlay_copy "$root" "$upper" || return
	fi
	install_image_target_cleanup "$root"
}

install_image_grow_root() {
	# install_image_grow_root <target_root> - grow the file system to its device.
	# A failure only warns: the first boot grows it too.
	local root="$1" fs dev
	fs=$(findmnt -no FSTYPE --target "$root" 2> /dev/null)
	case "$fs" in
		btrfs) btrfs filesystem resize max "$root" >> "$INSTALL_LOG" 2>&1 ;;
		ext4)
			dev=$(findmnt -no SOURCE --target "$root" 2> /dev/null)
			resize2fs "${dev%%[*}" >> "$INSTALL_LOG" 2>&1
		;;
		*) return 0 ;;
	esac || install_log WARN "image: cannot grow the ${fs} root on ${root}"
	return 0
}

_install_rsync_exclude() {
	# _install_rsync_exclude <path> - print a NUL-terminated rsync exclude entry
	# (--from0) that matches only /<path>. rsync reads * ? [ as wildcards, and
	# then a backslash as an escape. Parameter expansion keeps every byte, also
	# a trailing newline: no command substitution.
	local n="$1"
	[[ "$n" == *[\*\?\[]* ]] || { printf '/%s\0' "$n"; return; }
	n="${n//\\/\\\\}"
	n="${n//\*/\\*}"
	n="${n//\?/\\?}"
	n="${n//\[/\\[}"
	n="${n//\]/\\]}"
	printf '/%s\0' "$n"
}

install_image_overlay_copy() {
	# install_image_overlay_copy <target_root> <upper> - the overlay upper layer
	# onto the target. A whiteout deletes its path.
	local root="$1" upper="$2" rel wh
	wh="$(mktemp)" || return "$INSTALL_EX_TRANSFER"
	# A whiteout: a character device 0:0. The exclude file is NUL-terminated
	# (--from0): a name can hold a newline. rsync reads a name with * ? [ as a
	# wildcard pattern: escape them, and the backslash, in such a name.
	while IFS= read -r -d '' rel; do
		[[ "$(stat -c '%t:%T' "$upper/$rel")" == 0:0 ]] || continue
		rm -rf "${root:?}/$rel"
		_install_rsync_exclude "$rel" >>"$wh"
	done < <(cd "$upper" && find . -xdev -type c -printf '%P\0')
	# The exclude list of the installer, in the same format.
	[[ -f "${INSTALL_EXCLUDE:-}" ]] && grep -v -e '^[[:space:]]*$' -e '^[#;]' "$INSTALL_EXCLUDE" | tr '\n' '\0' >>"$wh"
	# An opaque directory hides the lower directory: empty it first.
	while IFS= read -r -d '' rel; do
		[[ "$(getfattr --only-values -n trusted.overlay.opaque "$upper/$rel" 2>/dev/null)" == y ]] || continue
		find "${root:?}/$rel" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null
	done < <(cd "$upper" && find . -xdev -mindepth 1 -type d -printf '%P\0')
	rsync -aHAX --from0 --exclude-from="$wh" "$upper"/ "$root"/ >>"$INSTALL_LOG" 2>&1 \
		|| { rm -f "$wh"; install_log ERR "image: copy of the live changes failed"; return "$INSTALL_EX_TRANSFER"; }
	rm -f "$wh"
}

install_image_target_cleanup() {
	# install_image_target_cleanup <target_root> - undo the live-only state of
	# the image on the target.
	local root="$1" rel
	# The live session disables armbian-resize-filesystem: its root is an overlay.
	# The target needs it: the first boot grows the cloned root.
	if [[ -f "$root/lib/systemd/system/armbian-resize-filesystem.service" ]]; then
		mkdir -p "$root/etc/systemd/system/multi-user.target.wants"
		ln -sfT /lib/systemd/system/armbian-resize-filesystem.service \
			"$root/etc/systemd/system/multi-user.target.wants/armbian-resize-filesystem.service"
	fi
	# The ISO empties crypttab for the live boot. The installer writes the entries.
	[[ -f "$root/etc/crypttab" ]] && sed -i '/^# Live ISO: no encrypted volumes\.$/d' "$root/etc/crypttab"
	if [[ -f "$root/etc/armbian-live-files" ]]; then
		while read -r rel; do
			[[ "$rel" == /* && "$rel" != *..* ]] || continue
			rm -f "${root:?}$rel"
		done <"$root/etc/armbian-live-files"
	fi
}

install_run_scenario() {
	# install_run_scenario <boot_mode> <target_disk> <fs> <exclude_file> [uboot_dir]
	#
	# The single entrypoint shared by the dialog TUI and the non-interactive CLI.
	# Composes the tested primitives (plan -> apply -> mkfs -> transfer -> boot
	# config -> bootloader -> verify) for one target. Side-effecting; validated by
	# the loopback integration test and by board/KVM smoke before rollout.
	local boot_mode="$1" disk="$2" fs="$3" exclude="$4" uboot_dir="${5:-${DIR:-}}"
	[[ -b "$disk" ]] || { install_log ERR "scenario: '$disk' is not a block device"; return "$INSTALL_EX_NODEV"; }
	# SPI/MTD flash (mtdblockN) is a boot device, never a root target. Detection
	# filters it from the menu, but refuse it here too so an explicit
	# --target /dev/mtdblockN (or a TUI selection) can't repartition the SPI.
	[[ "$disk" != /dev/mtdblock* ]] || { install_log ERR "scenario: '$disk' is SPI/MTD flash, not a valid install target"; return "$INSTALL_EX_NODEV"; }
	! install_ufs_reserved_lu "$disk" || { install_log ERR "scenario: '$disk' is a UFS boot or vendor LU, not a valid install target"; return "$INSTALL_EX_NODEV"; }
	! install_disk_in_use "$disk" || { install_log ERR "scenario: '$disk' is in use (mounted, swap, or lsblk failed) - refusing to modify it"; return "$INSTALL_EX_USAGE"; }
	[[ -f "$exclude" ]] || { install_log ERR "scenario: exclude file '$exclude' missing"; return "$INSTALL_EX_TRANSFER"; }
	# Pre-flight: confirm we can make the target bootable AND format it BEFORE
	# wiping anything - never destroy a disk we cannot finish installing to.
	install_bootloader_available "$boot_mode" \
		|| { install_log ERR "scenario: no bootloader method for '$boot_mode' on this system (u-boot hooks or grub-install missing) - refusing to modify $disk"; return "$INSTALL_EX_BOOTLOADER"; }
	# sd mode rewrites the CURRENT boot media's configuration to point at the
	# new root; check we have one to rewrite BEFORE wiping the target, or a
	# firmware-booted board with neither armbianEnv.txt nor a raspi cmdline.txt
	# would pass the check above, erase the disk, and only then fail.
	if [[ "$boot_mode" == sd ]] && ! install_sd_capable; then
		install_log ERR "scenario: sd mode but current boot config is neither armbianEnv.txt nor Raspberry Pi-style (config.txt+cmdline.txt) - refusing to modify $disk"
		return "$INSTALL_EX_BOOTCFG"
	fi
	# mtd mode flashes u-boot to the SPI/MTD device list; refuse before wiping the
	# target if the frontend handed us an empty list (e.g. the device vanished
	# between menu and run) rather than failing after partitioning.
	[[ "$boot_mode" != mtd || -n "${INSTALL_MTD_LIST:-}" ]] \
		|| { install_log ERR "scenario: mtd boot but no MTD/SPI device (INSTALL_MTD_LIST empty) - refusing to modify $disk"; return "$INSTALL_EX_NODEV"; }
	[[ "$boot_mode" != ufs || -b "${INSTALL_UFS_BOOT_LUN:-}" ]] \
		|| { install_log ERR "scenario: ufs boot but no UFS boot LU (INSTALL_UFS_BOOT_LUN '${INSTALL_UFS_BOOT_LUN:-}') - refusing to modify $disk"; return "$INSTALL_EX_NODEV"; }
	install_check_fs_tools "$fs" >/dev/null \
		|| { install_log ERR "scenario: mkfs.$fs not installed (need $(_install_fs_pkg "$fs")) - refusing to modify $disk"; return "$INSTALL_EX_TOOL"; }
	install_fs_kernel_supported "$fs" \
		|| { install_log ERR "scenario: running kernel cannot mount $fs (no driver) - refusing to modify $disk"; return "$INSTALL_EX_TOOL"; }
	# A live ISO with a btrfs root image: clone it in place of the file copy.
	# A LUKS image that stays encrypted is a LUKS root with the image key.
	local img="" img_mode=""
	if [[ "$fs" == btrfs ]] && img="$(install_image_source)"; then
		img_mode="$(install_image_mode "$img")"
		# A LUKS image stays encrypted: a boot mode without /boot apart cannot
		# take it. Copy the files there.
		if [[ "$img_mode" == keep || "$img_mode" == rekey ]] && ! install_crypt_mode_ok "$boot_mode"; then
			install_log INFO "image: $boot_mode cannot boot the LUKS image, copying the files"
			img="" img_mode=""
		fi
		if [[ "$img_mode" == keep || "$img_mode" == rekey ]]; then
			CRYPTROOT_ENABLE=yes
			CRYPTROOT_AUTOUNLOCK=yes
		fi
	else
		img=""
	fi
	# A copy of the image does not get host packages: check it before the wipe.
	if [[ -n "$img" ]] && install_crypt_security_key_enabled && ! install_image_key_ok "$img"; then
		install_log ERR "crypt: image $img has no FIDO2 unlock - refusing to modify $disk"
		return "$INSTALL_EX_TOOL"
	fi
	local crypt=0
	if install_crypt_enabled; then
		install_crypt_check "$boot_mode" || return
		crypt=1
	fi

	# Geometry + firmware context feed the pure planner.
	local cap sec is_uefi=0 has_swap=0
	cap="$(blockdev --getsize64 "$disk" 2>/dev/null || echo 0)"
	sec="$(cat "/sys/block/$(basename "$disk")/queue/physical_block_size" 2>/dev/null || echo 512)"
	[[ "$boot_mode" == uefi ]] && is_uefi=1
	grep -q swap /etc/fstab 2>/dev/null && has_swap=1

	# eMMC/SD/MTD installs must use the same partition-table type as the running
	# image so the board's u-boot can read the result (Rockchip vendor u-boot
	# reads GPT only; Allwinner needs MBR). For mtd the /boot lands on the target
	# and is read by the SPI u-boot, so it matters there too. Replicate the
	# source; the planner still upgrades to GPT when capacity/sector size demand.
	local table_pref=""
	case "$boot_mode" in
		emmc|sd|mtd|spi|standalone|native) table_pref="$(install_source_table_type)"
			[[ -n "$table_pref" ]] && install_log INFO "scenario: inheriting source partition table '$table_pref' for $boot_mode" ;;
	esac

	# An image clone gets a /boot partition also without encryption: grub-install
	# then runs during the clone.
	local boot_part="$crypt"
	[[ -n "$img" ]] && boot_part=1
	local plan; plan="$(install_plan_layout "$boot_mode" "$fs" "$is_uefi" "$cap" "$sec" "$has_swap" "$table_pref" "$boot_part")" \
		|| { install_log ERR "scenario: planning failed"; return "$INSTALL_EX_PARTITION"; }
	if [[ -n "$img" ]]; then
		install_image_check "$img" "$img_mode" "$cap" "$plan" || return
	fi
	install_log INFO "scenario: $boot_mode on $disk (${cap}B, ${sec}B sectors) fs=$fs crypt=$crypt"$'\n'"$plan"

	# Partition, then build the mkfs map + remember the role->device mapping.
	local partmap; partmap="$(install_apply_partitions "$disk" "$plan")" || return "$INSTALL_EX_PARTITION"
	local esp_dev="" boot_dev="" fw_dev="" root_dev="" swap_dev="" role dev
	local mkfs_map=""
	while read -r role dev; do
		[[ -n "$dev" ]] || continue
		case "$role" in
			esp)      esp_dev="$dev";  mkfs_map+="esp $dev vfat"$'\n' ;;
			boot)     boot_dev="$dev"; mkfs_map+="boot $dev ext4"$'\n' ;;
			firmware) fw_dev="$dev";   mkfs_map+="firmware $dev vfat"$'\n' ;;
			swap)     swap_dev="$dev"; mkfs_map+="swap $dev swap"$'\n' ;;
			root)     root_dev="$dev"; mkfs_map+="root $dev $fs"$'\n' ;;
		esac
	done <<<"$partmap"
	[[ -b "$root_dev" ]] || { install_log ERR "scenario: no root partition created"; return "$INSTALL_EX_PARTITION"; }
	# LUKS: the filesystem goes into the opened mapping, not the partition.
	local luks_dev="" keyfile=""
	if [[ -n "$img" ]]; then
		# The clone makes the root filesystem: format the other partitions only.
		keyfile="$(mktemp)" || return "$INSTALL_EX_FORMAT"
		mkfs_map="$(grep -v '^root ' <<<"$mkfs_map")"
		if [[ -n "$mkfs_map" ]]; then
			install_make_filesystems "$mkfs_map" || { rm -f "$keyfile"; return "$INSTALL_EX_FORMAT"; }
		fi
		INSTALL_GRUB_INSTALLED=0
		[[ "$boot_mode" == uefi && -n "$boot_dev" && -n "$esp_dev" ]] && install_image_grub_start "$boot_dev" "$esp_dev"
		install_image_clone_root "$img" "$img_mode" "$root_dev" "$keyfile" \
			|| { local crc=$?; install_image_grub_wait; install_crypt_close; rm -f "$keyfile"; return "$crc"; }
		install_image_grub_wait || { local grc=$?; install_crypt_close; rm -f "$keyfile"; return "$grc"; }
		if [[ "$INSTALL_IMAGE_ROOT_DEV" == /dev/mapper/* ]]; then
			luks_dev="$root_dev"
			root_dev="$INSTALL_IMAGE_ROOT_DEV"
		fi
	elif [[ "$crypt" == 1 ]]; then
		luks_dev="$root_dev"
		keyfile="$(mktemp)" || return "$INSTALL_EX_FORMAT"
		install_crypt_format "$luks_dev" "$keyfile" || { rm -f "$keyfile"; return "$INSTALL_EX_FORMAT"; }
		root_dev="/dev/mapper/$INSTALL_CRYPT_OPEN"
		mkfs_map="${mkfs_map/"root $luks_dev "/"root $root_dev "}"
	fi
	if [[ -z "$img" ]]; then
		install_make_filesystems "$mkfs_map" || { install_crypt_close; rm -f "$keyfile"; return "$INSTALL_EX_FORMAT"; }
	fi

	# The shipped exclude list drops /boot from the main rootfs rsync (it belongs
	# on its own partition/tree, synced separately below). /boot is populated into
	# the target unless boot stays on the removable media (classic ARM "sd" mode).
	local copy_boot=1
	[[ "$boot_mode" == sd ]] && copy_boot=0

	# Mount the freshly-formatted target.
	local mp; mp="$(mktemp -d /mnt/armbian-install.XXXXXX)" || { install_crypt_close; rm -f "$keyfile"; return "$INSTALL_EX_TRANSFER"; }
	mount "$root_dev" "$mp" || { install_log ERR "scenario: mount root failed"; rmdir "$mp"; install_crypt_close; rm -f "$keyfile"; return "$INSTALL_EX_TRANSFER"; }
	if [[ -n "$esp_dev" ]]; then mkdir -p "$mp/boot/efi"; fi

	# One-shot loop so a failing step can `break` straight to teardown. The bar is
	# staged: rsync fills 0-90, the remaining steps advance it to 100 so it never
	# freezes at ~90% during /boot sync, grub-install and verification.
	local rc=0
	while :; do
		if [[ -n "$img" ]]; then
			# The image has /boot in the root. A /boot partition gets it below.
			[[ -n "$boot_dev" ]] && find "$mp/boot" -mindepth 1 -maxdepth 1 ! -name efi -exec rm -rf {} +
			install_image_live_changes "$mp" || { rc=$INSTALL_EX_TRANSFER; break; }
			echo 90
		else
			install_transfer_rootfs "$mp" "$exclude" 1 / 0 90 || { rc=$INSTALL_EX_TRANSFER; break; }
		fi
		echo 92
		# A separate boot partition must be mounted before /boot is synced onto it;
		# a silent mount failure would leave the boot partition empty (unbootable),
		# mirroring the ESP mount guard below.
		if [[ -n "$boot_dev" ]]; then
			mkdir -p "$mp/boot"
			mount "$boot_dev" "$mp/boot" \
				|| { install_log ERR "scenario: mount boot partition $boot_dev failed"; rc=$INSTALL_EX_BOOTCFG; break; }
		fi
		# native mode's FAT32 boot partition mounts at /boot/firmware, mirroring
		# the running system's own layout: the default install_populate_boot
		# rsync of /boot (below) crosses into it the same way it would on the
		# live system, populating both tiers - the ordinary /boot directory
		# (kernel, armbianEnv.txt, ...) and the nested firmware partition
		# (config.txt, cmdline.txt, the active kernel/dtbs) - in one pass.
		if [[ -n "$fw_dev" ]]; then
			mkdir -p "$mp/boot/firmware"
			mount "$fw_dev" "$mp/boot/firmware" \
				|| { install_log ERR "scenario: mount firmware partition $fw_dev failed"; rc=$INSTALL_EX_BOOTCFG; break; }
		fi
		install_populate_boot "$mp" "$copy_boot" || { rc=$INSTALL_EX_BOOTCFG; break; }

		# fstab from the real, freshly-created UUIDs.
		local root_uuid boot_uuid="" esp_uuid="" swap_uuid=""
		root_uuid="$(install_uuid "$root_dev")"
		[[ -n "$boot_dev" ]] && boot_uuid="$(install_uuid "$boot_dev")"
		[[ -n "$esp_dev" ]]  && esp_uuid="$(install_uuid "$esp_dev")"
		[[ -n "$swap_dev" ]] && swap_uuid="$(install_uuid "$swap_dev")"
		install_gen_fstab "$root_uuid" "$fs" "$boot_uuid" ext4 "$esp_uuid" "$swap_uuid" >"$mp/etc/fstab" \
			|| { rc=$INSTALL_EX_BOOTCFG; break; }
		# native mode's firmware partition isn't one of install_gen_fstab's
		# known slots (it's not read by any bootloader the way the ESP is) -
		# append its entry directly, same as the swap carry-over just below.
		[[ -n "$fw_dev" ]] && printf '%s\t/boot/firmware\tvfat\tdefaults,noatime\t0\t2\n' "$(install_uuid "$fw_dev")" >>"$mp/etc/fstab"
		# No dedicated swap partition -> carry over the host's swap files (e.g.
		# /var/swap) so the target keeps swap.
		[[ -n "$swap_dev" ]] || install_fstab_swapfiles /etc/fstab >>"$mp/etc/fstab"

		# Point the board's boot env at the new root (u-boot scenarios only; GRUB
		# modes are handled by grub-mkconfig).
		case "$boot_mode" in
			emmc|mtd|ufs|spi|standalone)
				local env_file
				if env_file="$(install_boot_cfg_file "$mp/boot")"; then
					local rootarg="$root_uuid"
					[[ "$crypt" == 1 ]] && rootarg="$(install_crypt_bootarg "$env_file" "$(blkid -s UUID -o value "$luks_dev")")"
					install_rewrite_bootcfg "$env_file" "$rootarg" "$fs" \
						|| { install_log ERR "scenario: failed to point $env_file at new root $root_uuid"; rc=$INSTALL_EX_BOOTCFG; break; }
				fi ;;
			sd)
				# Boot stays on the current media (the SD/eMMC the board booted
				# from); only the rootfs moved to $disk. Two things are needed:
				#   1. point the CURRENT media's boot env at the new root, so u-boot
				#      (loaded from that media) keeps loading the kernel from there
				#      but tells the kernel to mount rootfs from $disk; and
				#   2. map that media's /boot into the target at /boot, so kernel and
				#      initramfs upgrades on the target land where u-boot reads them.
				# Without (1) the board keeps booting its old rootfs.
				# (2) runs first: if it fails, the current media stays untouched.
				# The two boot styles need different rewrites - select FIRST, or
				# the armbianEnv.txt requirement below would block the Raspberry
				# Pi path (which has no armbianEnv.txt at all).
				if install_rpi_style_boot; then
					# Raspberry Pi-style boards read root= directly from a static
					# cmdline.txt on the CURRENT boot media, not from
					# armbianEnv.txt via a u-boot script.
					local rpi_cmdline; rpi_cmdline="$(install_boot_firmware_dir)/cmdline.txt"
					install_map_current_boot "$mp/etc/fstab" "$mp" \
						|| { install_log ERR "scenario: failed to map current /boot into target fstab"; rc=$INSTALL_EX_BOOTCFG; break; }
					install_rewrite_rpi_cmdline "$rpi_cmdline" "$root_uuid" "$fs" \
						|| { install_log ERR "scenario: sd mode but failed to point current cmdline.txt ($rpi_cmdline) at new root $root_uuid"; rc=$INSTALL_EX_BOOTCFG; break; }
					install_log INFO "scenario: pointed current cmdline.txt ($rpi_cmdline) at new root $root_uuid (Raspberry Pi-style boot) and mapped its /boot into the target"
				else
					local env_file; env_file="$(install_sd_env_file)"
					if [[ ! -f "$env_file" ]]; then
						install_log ERR "scenario: sd mode but the current media has no boot config (armbianEnv.txt or extlinux/extlinux.conf); cannot make $disk bootable"
						rc=$INSTALL_EX_BOOTCFG; break
					fi
					install_map_current_boot "$mp/etc/fstab" "$mp" \
						|| { install_log ERR "scenario: failed to map current /boot into target fstab"; rc=$INSTALL_EX_BOOTCFG; break; }
					install_rewrite_bootcfg "$env_file" "$root_uuid" "$fs" \
						|| { install_log ERR "scenario: failed to point current boot env ($env_file) at new root $root_uuid"; rc=$INSTALL_EX_BOOTCFG; break; }
					install_log INFO "scenario: pointed current boot media ($env_file) at new root $root_uuid ($fs) and mapped its /boot into the target"
				fi ;;
			native)
				# Fully self-contained: the copy of cmdline.txt that
				# install_populate_boot just placed at $mp/boot/firmware/ must
				# point at THIS disk's own new root, not the source's.
				local cmdline="$mp/boot/firmware/cmdline.txt"
				[[ -f "$cmdline" ]] \
					|| { install_log ERR "scenario: native mode but $cmdline missing after boot copy"; rc=$INSTALL_EX_BOOTCFG; break; }
				local rootarg="$root_uuid"
				[[ "$crypt" == 1 ]] && rootarg="$(install_crypt_bootarg "$cmdline" "")"
				install_rewrite_rpi_cmdline "$cmdline" "$rootarg" "$fs" \
					|| { install_log ERR "scenario: failed to point target cmdline.txt ($cmdline) at new root $rootarg"; rc=$INSTALL_EX_BOOTCFG; break; }
				local env_file="$mp/boot/armbianEnv.txt"
				[[ "$crypt" == 1 ]] && rootarg="$(install_crypt_bootarg "$env_file" "$(blkid -s UUID -o value "$luks_dev")")"
				[[ -f "$env_file" ]] && install_rewrite_bootenv "$env_file" "$rootarg" "$fs"
				install_log INFO "scenario: pointed target cmdline.txt ($cmdline) at its own new root $root_uuid ($fs)" ;;
		esac

		# Rebuild the target initramfs so a module root fs (btrfs/f2fs) boots
		# under MODULES=list. Only when the target owns its /boot. Fatal on
		# failure - an unrebuilt initramfs means the target cannot boot at all,
		# not a cosmetic problem to warn about and ship anyway.
		# crypttab, keyfile and dropbear for a LUKS root. Also drops the entries
		# of an encrypted running system, which the target cannot unlock.
		install_crypt_configure_target "$mp" "$luks_dev" "$keyfile" || { rc=$INSTALL_EX_BOOTCFG; break; }
		local initrd_force=0
		install_initrd_rebuild_needed "$crypt" && initrd_force=1
		# A clone that keeps the boot setup of the image keeps its initramfs.
		if [[ "$copy_boot" == 1 ]] && ! { [[ -n "$img" ]] && install_image_keeps_initramfs "$img_mode" "$img"; }; then
			install_update_initramfs "$mp" "$fs" "$initrd_force" || { rc=$INSTALL_EX_BOOTCFG; break; }
		fi

		echo 95
		# ESP must be mounted before GRUB runs. A /boot partition hides the
		# efi directory on the root, so create it again.
		[[ -n "$esp_dev" ]] && { mkdir -p "$mp/boot/efi"; mount "$esp_dev" "$mp/boot/efi" || { rc=$INSTALL_EX_BOOTLOADER; break; }; }
		# In sd mode the bootloader already lives on the current boot media (left
		# untouched) and the boot env there was rewired above; writing u-boot to
		# $disk would target the wrong device - e.g. the Rockchip bootrom cannot
		# load u-boot from NVMe/USB/SATA, so it would silently fail to boot. In
		# native mode there is no bootloader to write at all - the board's own
		# firmware already found and read $disk's new FAT32 boot partition.
		# "spi" also skips the write: u-boot is pre-flashed to on-board SPI/NOR
		# (via fastboot/DFU), so there is no bootloader to write to $disk - the
		# board boots from SPI and its boot script finds this disk's /boot.
		# "standalone" skips it too, u-boot stays on the current SD/eMMC.
		if [[ "$boot_mode" != sd && "$boot_mode" != native && "$boot_mode" != spi && "$boot_mode" != standalone ]]; then
			install_write_bootloader "$boot_mode" "$disk" "$mp" "$uboot_dir" "${INSTALL_MTD_LIST:-}" "${INSTALL_UFS_BOOT_LUN:-}" \
				|| { rc=$INSTALL_EX_BOOTLOADER; break; }
		fi

		echo 99
		# Refuse to declare success on an unbootable result. (sd mode boots from
		# the removable media, so the target has no local /boot to verify.)
		[[ "$copy_boot" == 1 ]] && { install_verify_boot_dir "$mp/boot" || { rc=$INSTALL_EX_VERIFY; break; }; }
		install_verify_fstab "$mp/etc/fstab" || { rc=$INSTALL_EX_VERIFY; break; }
		echo 100
		break
	done 2>>"$INSTALL_LOG"

	# Teardown (best effort).
	sync
	mountpoint -q "$mp/boot/firmware" && umount "$mp/boot/firmware" 2>/dev/null
	mountpoint -q "$mp/boot/efi" && umount "$mp/boot/efi" 2>/dev/null
	mountpoint -q "$mp/boot" && umount "$mp/boot" 2>/dev/null
	umount "$mp" 2>/dev/null
	rmdir "$mp" 2>/dev/null
	install_crypt_close
	[[ -n "$keyfile" ]] && { shred -u "$keyfile" 2>/dev/null || rm -f "$keyfile"; }

	[[ "$rc" == 0 ]] && install_log INFO "scenario: $boot_mode install to $disk completed"
	return "$rc"
}

install_run_split() {
	# install_run_split <boot_disk> <root_disk> <fs> <exclude_file> [uboot_dir]
	#
	# "Split" ARM install: the SoC bootrom cannot load u-boot from NVMe/SATA/USB,
	# so boot lives on an internal eMMC while the root filesystem lives on the
	# fast/large target. The eMMC gets u-boot (raw sectors) + a dedicated ext4
	# /boot that the board's u-boot can always read + the remaining space as a
	# data partition auto-mounted at /emmc_storage. The target disk gets only the
	# rootfs; its fstab mounts /boot from the eMMC boot partition. Restores the
	# classic installer's "Boot from eMMC - system on SATA/USB/NVMe".
	local boot_disk="$1" root_disk="$2" fs="$3" exclude="$4" uboot_dir="${5:-${DIR:-}}"
	[[ -b "$boot_disk" ]] || { install_log ERR "split: boot device '$boot_disk' is not a block device"; return "$INSTALL_EX_NODEV"; }
	[[ -b "$root_disk" ]] || { install_log ERR "split: root device '$root_disk' is not a block device"; return "$INSTALL_EX_NODEV"; }
	[[ "$root_disk" != /dev/mtdblock* ]] || { install_log ERR "split: root device '$root_disk' is SPI/MTD flash, not a valid install target"; return "$INSTALL_EX_NODEV"; }
	[[ "$boot_disk" != "$root_disk" ]] || { install_log ERR "split: boot and root device must differ ('$boot_disk')"; return "$INSTALL_EX_USAGE"; }
	! install_ufs_reserved_lu "$boot_disk" || { install_log ERR "split: boot device '$boot_disk' is a UFS boot or vendor LU, not a valid install target"; return "$INSTALL_EX_NODEV"; }
	! install_ufs_reserved_lu "$root_disk" || { install_log ERR "split: root device '$root_disk' is a UFS boot or vendor LU, not a valid install target"; return "$INSTALL_EX_NODEV"; }
	! install_disk_in_use "$boot_disk" || { install_log ERR "split: boot device '$boot_disk' is in use (mounted, swap, or lsblk failed) - refusing to modify it"; return "$INSTALL_EX_USAGE"; }
	! install_disk_in_use "$root_disk" || { install_log ERR "split: root device '$root_disk' is in use (mounted, swap, or lsblk failed) - refusing to modify it"; return "$INSTALL_EX_USAGE"; }
	[[ -f "$exclude" ]] || { install_log ERR "split: exclude file '$exclude' missing"; return "$INSTALL_EX_TRANSFER"; }
	# Pre-flight: u-boot hook + filesystem tooling must exist BEFORE we wipe.
	[[ "$(type -t write_uboot_platform)" == function ]] \
		|| { install_log ERR "split: write_uboot_platform hook missing - refusing to modify $boot_disk"; return "$INSTALL_EX_BOOTLOADER"; }
	install_check_fs_tools "$fs" >/dev/null \
		|| { install_log ERR "split: mkfs.$fs not installed (need $(_install_fs_pkg "$fs")) - refusing to modify $root_disk"; return "$INSTALL_EX_TOOL"; }
	install_fs_kernel_supported "$fs" \
		|| { install_log ERR "split: running kernel cannot mount $fs - refusing to modify $root_disk"; return "$INSTALL_EX_TOOL"; }
	local crypt=0
	if install_crypt_enabled; then
		install_crypt_check split-emmc || return
		crypt=1
	fi

	# Geometry for each device feeds the pure planner.
	local bcap bsec rcap rsec
	bcap="$(blockdev --getsize64 "$boot_disk" 2>/dev/null || echo 0)"
	bsec="$(cat "/sys/block/$(basename "$boot_disk")/queue/physical_block_size" 2>/dev/null || echo 512)"
	rcap="$(blockdev --getsize64 "$root_disk" 2>/dev/null || echo 0)"
	rsec="$(cat "/sys/block/$(basename "$root_disk")/queue/physical_block_size" 2>/dev/null || echo 512)"
	# eMMC must carry a table its u-boot can read (Rockchip vendor = GPT only);
	# replicate the running image's table type.
	local table_pref; table_pref="$(install_source_table_type)"

	local bplan rplan
	bplan="$(install_plan_layout emmc-boot ext4 0 "$bcap" "$bsec" 0 "$table_pref")" \
		|| { install_log ERR "split: eMMC boot planning failed"; return "$INSTALL_EX_PARTITION"; }
	rplan="$(install_plan_layout sd "$fs" 0 "$rcap" "$rsec" 0 "$table_pref")" \
		|| { install_log ERR "split: root planning failed"; return "$INSTALL_EX_PARTITION"; }
	install_log INFO "split: boot device $boot_disk"$'\n'"$bplan"$'\n'"split: root device $root_disk"$'\n'"$rplan"

	# Partition both devices before formatting anything.
	local bpartmap rpartmap
	bpartmap="$(install_apply_partitions "$boot_disk" "$bplan")" || return "$INSTALL_EX_PARTITION"
	rpartmap="$(install_apply_partitions "$root_disk" "$rplan")" || return "$INSTALL_EX_PARTITION"

	local boot_part="" storage_part="" root_part="" role dev mkfs_map=""
	while read -r role dev; do
		[[ -n "$dev" ]] || continue
		case "$role" in
			boot)    boot_part="$dev";    mkfs_map+="boot $dev ext4"$'\n' ;;
			storage) storage_part="$dev"; mkfs_map+="storage $dev ext4"$'\n' ;;
		esac
	done <<<"$bpartmap"
	while read -r role dev; do
		[[ -n "$dev" ]] || continue
		[[ "$role" == root ]] && { root_part="$dev"; mkfs_map+="root $dev $fs"$'\n'; }
	done <<<"$rpartmap"
	[[ -b "$boot_part" && -b "$root_part" ]] || { install_log ERR "split: expected boot+root partitions not created"; return "$INSTALL_EX_PARTITION"; }
	# LUKS: the filesystem goes into the opened mapping, not the partition.
	local luks_dev="" keyfile=""
	if [[ "$crypt" == 1 ]]; then
		luks_dev="$root_part"
		keyfile="$(mktemp)" || return "$INSTALL_EX_FORMAT"
		install_crypt_format "$luks_dev" "$keyfile" || { rm -f "$keyfile"; return "$INSTALL_EX_FORMAT"; }
		root_part="/dev/mapper/$INSTALL_CRYPT_OPEN"
		mkfs_map="${mkfs_map/"root $luks_dev "/"root $root_part "}"
	fi
	install_make_filesystems "$mkfs_map" || { install_crypt_close; rm -f "$keyfile"; return "$INSTALL_EX_FORMAT"; }

	local mp; mp="$(mktemp -d /mnt/armbian-install.XXXXXX)" || { install_crypt_close; rm -f "$keyfile"; return "$INSTALL_EX_TRANSFER"; }
	mount "$root_part" "$mp" || { install_log ERR "split: mount root $root_part failed"; rmdir "$mp"; install_crypt_close; rm -f "$keyfile"; return "$INSTALL_EX_TRANSFER"; }

	local rc=0
	while :; do
		install_transfer_rootfs "$mp" "$exclude" 1 / 0 90 || { rc=$INSTALL_EX_TRANSFER; break; }
		echo 92
		# The eMMC boot partition carries /boot (kernel, dtb, boot script); mount it
		# before populating or the files land on the rootfs and u-boot never sees them.
		mkdir -p "$mp/boot"
		mount "$boot_part" "$mp/boot" || { install_log ERR "split: mount boot $boot_part failed"; rc=$INSTALL_EX_BOOTCFG; break; }
		install_populate_boot "$mp" 1 || { rc=$INSTALL_EX_BOOTCFG; break; }

		local root_uuid boot_uuid storage_uuid
		root_uuid="$(install_uuid "$root_part")"
		boot_uuid="$(install_uuid "$boot_part")"
		storage_uuid="$(install_uuid "$storage_part")"

		# fstab: root on the target, /boot from the eMMC boot partition, and the
		# eMMC data partition at /emmc_storage (nofail - never block boot on it).
		install_gen_fstab "$root_uuid" "$fs" "$boot_uuid" ext4 "" "" >"$mp/etc/fstab" \
			|| { rc=$INSTALL_EX_BOOTCFG; break; }
		if [[ -n "$storage_uuid" ]]; then
			mkdir -p "$mp/emmc_storage"
			printf '%s\t/emmc_storage\text4\tdefaults,nofail\t0\t2\n' "$storage_uuid" >>"$mp/etc/fstab"
		fi

		# Point the eMMC boot config at the root that now lives on the target device.
		local env_file
		if env_file="$(install_boot_cfg_file "$mp/boot")"; then
			local rootarg="$root_uuid"
			[[ "$crypt" == 1 ]] && rootarg="$(install_crypt_bootarg "$env_file" "$(blkid -s UUID -o value "$luks_dev")")"
			install_rewrite_bootcfg "$env_file" "$rootarg" "$fs" \
				|| { install_log ERR "split: failed to point $env_file at root $rootarg"; rc=$INSTALL_EX_BOOTCFG; break; }
		fi

		install_crypt_configure_target "$mp" "$luks_dev" "$keyfile" || { rc=$INSTALL_EX_BOOTCFG; break; }
		local initrd_force=0
		install_initrd_rebuild_needed "$crypt" && initrd_force=1
		# Module root fs (btrfs/f2fs) needs its driver in the eMMC /boot initramfs.
		# Fatal on failure - see install_run_scenario's identical guard.
		install_update_initramfs "$mp" "$fs" "$initrd_force" || { rc=$INSTALL_EX_BOOTCFG; break; }

		echo 95
		# u-boot goes to the eMMC whole device (raw sectors), never the target.
		install_write_bootloader emmc "$boot_disk" "$mp" "$uboot_dir" \
			|| { rc=$INSTALL_EX_BOOTLOADER; break; }

		echo 99
		install_verify_boot_dir "$mp/boot" || { rc=$INSTALL_EX_VERIFY; break; }
		install_verify_fstab "$mp/etc/fstab" || { rc=$INSTALL_EX_VERIFY; break; }
		echo 100
		break
	done 2>>"$INSTALL_LOG"

	# Teardown (best effort).
	sync
	mountpoint -q "$mp/boot" && umount "$mp/boot" 2>/dev/null
	umount "$mp" 2>/dev/null
	rmdir "$mp" 2>/dev/null
	install_crypt_close
	[[ -n "$keyfile" ]] && { shred -u "$keyfile" 2>/dev/null || rm -f "$keyfile"; }

	[[ "$rc" == 0 ]] && install_log INFO "split: boot on $boot_disk, root on $root_disk completed"
	return "$rc"
}

install_run_dualboot() {
	# install_run_dualboot <disk> <fs> <exclude_file> <armbian_bytes> [replace_partitions]
	#
	# Non-destructive UEFI install alongside Windows. The Armbian space is, in
	# this order: <replace_partitions> (adjacent partitions of another Linux
	# install, comma-separated; <armbian_bytes> is then ignored), a free region
	# of <armbian_bytes>, or space from shrinking
	# the NTFS volume. Reuses the Windows ESP and sets up GRUB + os-prober.
	# CRYPTROOT_ENABLE=yes adds an ext4 /boot and a LUKS root. Windows, the
	# ESP and the partition table stay.
	local disk="$1" fs="$2" exclude="$3" want="$4" replace="${5:-}"
	[[ -b "$disk" ]] || { install_log ERR "dualboot: '$disk' not a block device"; return "$INSTALL_EX_NODEV"; }
	! install_ufs_reserved_lu "$disk" || { install_log ERR "dualboot: '$disk' is a UFS boot or vendor LU, not a valid install target"; return "$INSTALL_EX_NODEV"; }
	[[ -f "$exclude" ]] || { install_log ERR "dualboot: exclude '$exclude' missing"; return "$INSTALL_EX_TRANSFER"; }
	if [[ -z "$replace" ]]; then
		[[ "$want" =~ ^[0-9]+$ && "$want" -gt 0 ]] || { install_log ERR "dualboot: bad size '$want'"; return "$INSTALL_EX_USAGE"; }
	fi
	! install_disk_in_use "$disk" || { install_log ERR "dualboot: '$disk' is in use (mounted, swap, or lsblk failed) - refusing to modify it"; return "$INSTALL_EX_USAGE"; }
	install_check_fs_tools "$fs" >/dev/null || { install_log ERR "dualboot: mkfs.$fs not installed (need $(_install_fs_pkg "$fs")) - refusing to modify $disk"; return "$INSTALL_EX_TOOL"; }
	install_fs_kernel_supported "$fs" || { install_log ERR "dualboot: running kernel cannot mount $fs (no driver) - refusing to modify $disk"; return "$INSTALL_EX_TOOL"; }
	command -v grub-install >/dev/null 2>&1 || { install_log ERR "dualboot: grub-install missing - refusing to modify $disk"; return "$INSTALL_EX_BOOTLOADER"; }
	local crypt=0
	if install_crypt_enabled; then
		install_crypt_check uefi-dualboot || return
		crypt=1
	fi

	# 1) locate the existing Windows ESP + NTFS volume (nothing is touched yet).
	local wi esp win
	wi="$(install_detect_windows "$disk")" || { install_log ERR "dualboot: no Windows/UEFI layout on $disk"; return "$INSTALL_EX_NODEV"; }
	esp="$(sed -n 's/^esp=//p' <<<"$wi")"
	win="$(sed -n 's/^windows=//p' <<<"$wi")"
	install_log INFO "dualboot: ESP=$esp Windows=$win on $disk"

	# 2) find the Armbian space. Nothing is changed before the last check.
	local region="" need_mib=0
	if [[ -n "$replace" ]]; then
		local -a rparts
		local rp rspan lo="" hi=0 linux
		IFS=, read -r -a rparts <<<"$replace"
		linux="$(install_linux_parts "$disk" | cut -f1)"
		for rp in "${rparts[@]}"; do
			grep -qxF "$rp" <<<"$linux" \
				|| { install_log ERR "dualboot: $rp is not a Linux partition on $disk - refusing to replace it"; return "$INSTALL_EX_USAGE"; }
			rspan="$(install_part_span "$disk" "$rp")" || { install_log ERR "dualboot: cannot read $rp on $disk"; return "$INSTALL_EX_PARTITION"; }
			[[ -z "$lo" || "${rspan%% *}" -lt "$lo" ]] && lo="${rspan%% *}"
			(( ${rspan##* } > hi )) && hi="${rspan##* }"
		done
		# Check the whole layout before the first removal.
		local nums="" pros
		for rp in "${rparts[@]}"; do nums+="${nums:+,}$(grep -oE '[0-9]+$' <<<"$rp")"; done
		pros="$(LC_ALL=C parted -sm "$disk" unit MiB print free 2>/dev/null | _install_replace_region "$nums")" \
			|| { install_log ERR "dualboot: $replace are not adjacent - refusing to replace them"; return "$INSTALL_EX_USAGE"; }
		install_dualboot_fits "$crypt" $(( ${pros##* } - ${pros%% *} )) \
			|| { install_log ERR "dualboot: ${pros// /-}MiB is too small for /boot and the root"; return "$INSTALL_EX_NOSPACE"; }
		for rp in "${rparts[@]}"; do
			install_remove_partition "$disk" "$rp" >/dev/null || return "$INSTALL_EX_PARTITION"
		done
		region="$(install_free_region_over "$disk" "$lo")" || { install_log ERR "dualboot: no free region where $replace was"; return "$INSTALL_EX_PARTITION"; }
		(( ${region##* } >= hi - 1 )) || { install_log ERR "dualboot: $replace are not adjacent; the free region ends at ${region##* }MiB"; return "$INSTALL_EX_PARTITION"; }
		install_log INFO "dualboot: removed $replace, Armbian goes to ${region// /-}MiB"
	else
		need_mib=$(( (want + 1048575) / 1048576 ))
		install_dualboot_fits "$crypt" "$need_mib" \
			|| { install_log ERR "dualboot: ${need_mib}MiB is too small for /boot and the root"; return "$INSTALL_EX_NOSPACE"; }
		if install_dualboot_needs_shrink "$disk" "$want"; then
			command -v ntfsresize >/dev/null 2>&1 || { install_log ERR "dualboot: ntfsresize missing - install the ntfs-3g package"; return "$INSTALL_EX_TOOL"; }
			# Refuse - before any change - if Windows can't be shrunk (BitLocker /
			# unclean NTFS). The TUI/CLI already tell the user.
			local blocker; blocker="$(install_dualboot_blocker "$disk")" \
				|| { install_log ERR "dualboot: cannot shrink Windows on $disk"$'\n'"$blocker"; return "$INSTALL_EX_PARTITION"; }
			# Free space right after Windows joins the space from the shrink.
			local wsize wmin span tail_mib=0 after plan new_win
			wsize="$(blockdev --getsize64 "$win")"
			wmin="$(install_windows_min_bytes "$win")"
			span="$(install_part_span "$disk" "$win")" || { install_log ERR "dualboot: cannot read $win on $disk"; return "$INSTALL_EX_PARTITION"; }
			after="$(install_free_region_at "$disk" "${span##* }")" && tail_mib=$(( ${after##* } - ${after%% *} ))
			# install_shrink_windows keeps 16 MiB slack and rounds up 1 MiB; the
			# region rounds to whole MiB. Free 18 MiB more to hold <want>.
			plan="$(install_dualboot_plan "$wsize" "$wmin" $(( tail_mib * 1048576 )) $(( want + 18 * 1048576 )))" || return "$INSTALL_EX_NOSPACE"
			new_win="$(sed -n 's/^shrink_to=//p' <<<"$plan")"
			if (( new_win < wsize )); then
				install_shrink_windows "$disk" "$win" "$new_win" || return "$INSTALL_EX_PARTITION"
			fi
			span="$(install_part_span "$disk" "$win")" || { install_log ERR "dualboot: cannot read $win on $disk"; return "$INSTALL_EX_PARTITION"; }
			region="$(install_free_region_at "$disk" "${span##* }")" || { install_log ERR "dualboot: no free space after $win"; return "$INSTALL_EX_PARTITION"; }
		else
			# The first free region that holds the request; Windows stays as it is.
			region="$(install_free_regions "$disk" | awk -v n="$need_mib" '$3 >= n { print $1, $2; exit }')"
			install_log INFO "dualboot: free region ${region// /-}MiB holds ${need_mib}MiB, Windows is not shrunk"
		fi
		# Use the requested size, not the whole region.
		local rstart="${region%% *}" rend="${region##* }"
		(( rend - rstart > need_mib )) && region="$rstart $(( rstart + need_mib ))"
	fi

	# 3) create + format the Armbian partitions.
	local parts boot_dev="" root_dev
	parts="$(install_create_dualboot_parts "$disk" "${region%% *}" "${region##* }" "$fs" "$crypt")" || return
	boot_dev="$(awk '$1 == "boot" { print $2 }' <<<"$parts")"
	root_dev="$(awk '$1 == "root" { print $2 }' <<<"$parts")"
	[[ -b "$root_dev" ]] || { install_log ERR "dualboot: new partition '$root_dev' missing"; return "$INSTALL_EX_PARTITION"; }
	local mkfs_map="root $root_dev $fs" luks_dev="" keyfile=""
	if [[ "$crypt" == 1 ]]; then
		luks_dev="$root_dev"
		keyfile="$(mktemp)" || return "$INSTALL_EX_FORMAT"
		install_crypt_format "$luks_dev" "$keyfile" || { rm -f "$keyfile"; return "$INSTALL_EX_FORMAT"; }
		root_dev="/dev/mapper/$INSTALL_CRYPT_OPEN"
		mkfs_map="boot $boot_dev ext4"$'\n'"root $root_dev $fs"
	fi
	install_make_filesystems "$mkfs_map" || { install_crypt_close; rm -f "$keyfile"; return "$INSTALL_EX_FORMAT"; }

	# 4) install into it, reusing the existing ESP for GRUB.
	local mp rc=0
	mp="$(mktemp -d /mnt/armbian-install.XXXXXX)" || { install_crypt_close; rm -f "$keyfile"; return "$INSTALL_EX_TRANSFER"; }
	mount "$root_dev" "$mp" || { install_log ERR "dualboot: mount root failed"; rmdir "$mp"; install_crypt_close; rm -f "$keyfile"; return "$INSTALL_EX_TRANSFER"; }
	while :; do
		install_transfer_rootfs "$mp" "$exclude" 1 / 0 90 || { rc=$INSTALL_EX_TRANSFER; break; }
		echo 92
		if [[ -n "$boot_dev" ]]; then
			mkdir -p "$mp/boot"
			mount "$boot_dev" "$mp/boot" || { install_log ERR "dualboot: mount boot partition $boot_dev failed"; rc=$INSTALL_EX_BOOTCFG; break; }
		fi
		install_populate_boot "$mp" || { rc=$INSTALL_EX_BOOTCFG; break; }
		local root_uuid boot_uuid="" esp_uuid
		root_uuid="$(install_uuid "$root_dev")"
		[[ -n "$boot_dev" ]] && boot_uuid="$(install_uuid "$boot_dev")"
		esp_uuid="$(install_uuid "$esp")"
		install_gen_fstab "$root_uuid" "$fs" "$boot_uuid" ext4 "$esp_uuid" >"$mp/etc/fstab" || { rc=$INSTALL_EX_BOOTCFG; break; }
		install_crypt_configure_target "$mp" "$luks_dev" "$keyfile" || { rc=$INSTALL_EX_BOOTCFG; break; }
		local initrd_force=0
		install_initrd_rebuild_needed "$crypt" && initrd_force=1
		# Fatal on failure - see install_run_scenario's identical guard.
		install_update_initramfs "$mp" "$fs" "$initrd_force" || { rc=$INSTALL_EX_BOOTCFG; break; }
		echo 95
		mkdir -p "$mp/boot/efi"
		mount "$esp" "$mp/boot/efi" || { install_log ERR "dualboot: mount ESP failed"; rc=$INSTALL_EX_BOOTLOADER; break; }
		install_grub_install "$mp" dualboot || { rc=$INSTALL_EX_BOOTLOADER; break; }
		echo 99
		install_verify_boot_dir "$mp/boot" || { rc=$INSTALL_EX_VERIFY; break; }
		install_verify_fstab "$mp/etc/fstab" || { rc=$INSTALL_EX_VERIFY; break; }
		# The Windows volume must have survived intact.
		[[ "$(blkid -s TYPE -o value "$win")" == ntfs ]] || { install_log ERR "dualboot: Windows NTFS vanished after install"; rc=$INSTALL_EX_VERIFY; break; }
		echo 100
		break
	done 2>>"$INSTALL_LOG"

	sync
	mountpoint -q "$mp/boot/efi" && umount "$mp/boot/efi" 2>/dev/null
	mountpoint -q "$mp/boot" && umount "$mp/boot" 2>/dev/null
	umount "$mp" 2>/dev/null
	rmdir "$mp" 2>/dev/null
	install_crypt_close
	[[ -n "$keyfile" ]] && { shred -u "$keyfile" 2>/dev/null || rm -f "$keyfile"; }
	[[ "$rc" == 0 ]] && install_log INFO "dualboot: Armbian installed alongside Windows on $disk"
	return "$rc"
}

# ---- entrypoint dispatch (for `armbian-config module_install_engine ...`) ----

# ---- clone: raw copy of the boot media ---------------------------------------
#
# Copy the running system's whole disk (bootloader area, partition table and all
# partitions) to a target disk, up to the end of the last partition. The first-run
# wizard offers it before the root filesystem grows, so the copy stays small.
# The source filesystems are frozen during the copy, so the copy is consistent.

install_clone_span() {
	# install_clone_span <sfdisk_json> [sector_size]
	# Print "<bytes> <label> <sector_size>": the bytes up to the end of the last
	# partition, the table type (gpt or dos) and the logical sector size. sfdisk
	# before util-linux 2.39 prints no sectorsize: pass it from sysfs.
	local json="$1" sec="${2:-}"
	local out
	out="$(jq -r --arg sec "$sec" '
		.partitiontable as $t
		| ($t.partitions // []) as $p
		| if ($p | length) == 0 then empty else
			(if $sec != "" then ($sec | tonumber) else ($t.sectorsize // 512) end) as $s
			| "\(([$p[] | .start + .size] | max) * $s) \($t.label) \($s)"
		end' <<<"$json" 2>/dev/null)"
	[[ -n "$out" ]] || { install_log ERR "clone: no partitions in the source table"; return "$INSTALL_EX_NODEV"; }
	echo "$out"
}

install_clone_gpt_tail() {
	# install_clone_gpt_tail <disk> <sector_size>
	# The bytes the backup GPT needs at the end of a disk: the entry array of the
	# primary header (entries x entry size, whole sectors) and one header sector.
	local disk="$1" sec="$2" sig n size
	sig="$(dd if="$disk" bs="$sec" skip=1 count=1 2>/dev/null | head -c 8)"
	[[ "$sig" == "EFI PART" ]] || { install_log ERR "clone: no GPT header on $disk"; return "$INSTALL_EX_NODEV"; }
	read -r n size <<<"$(od -An -tu4 -j "$((sec + 80))" -N8 "$disk" 2>/dev/null)"
	if ! [[ "$n" =~ ^[0-9]+$ && "$size" =~ ^[0-9]+$ ]] || ((n == 0 || size < 128)); then
		install_log ERR "clone: bad GPT entry array on $disk"; return "$INSTALL_EX_NODEV"
	fi
	echo "$((((n * size + sec - 1) / sec + 1) * sec))"
}

install_clone_check() {
	# install_clone_check <span_bytes> <source_sector> <target_bytes> <target_sector> [tail_bytes]
	# The target must hold the span, with the same logical sector size: a partition
	# table counts in sectors, so a copy to a 4Kn disk from a 512-byte disk breaks it.
	# tail_bytes: room after the span, for GPT the backup table (install_clone_gpt_tail).
	local span="$1" ssec="$2" tbytes="$3" tsec="$4" need=$(($1 + ${5:-0}))
	if [[ "$ssec" != "$tsec" ]]; then
		install_log ERR "clone: sector size differs (source $ssec, target $tsec bytes)"
		return "$INSTALL_EX_USAGE"
	fi
	if ((tbytes < need)); then
		install_log ERR "clone: target too small ($tbytes bytes, need $need)"
		return "$INSTALL_EX_NOSPACE"
	fi
}

install_clone_mounts() {
	# install_clone_mounts <disk> [lsblk_raw]
	# The mount points to freeze: one per mounted filesystem on <disk> (also through
	# LUKS), deepest first. lsblk MOUNTPOINT shows one mount per device, so a btrfs
	# with several subvolume mounts is frozen once. Swap is not frozen.
	# Fails when lsblk fails: an unknown mount must not stay writable during the copy.
	local disk="$1" raw="${2:-}"
	[[ -n "$raw" ]] || raw="$(lsblk -nr -o MOUNTPOINT "$disk" 2>/dev/null)" || return "$INSTALL_EX_USAGE"
	# lsblk -r escapes a space as \x20.
	# No mounts: grep finds no line. That is a success, also with pipefail.
	# A mount can show twice, for example an LV over two partitions: freeze it once.
	{ grep -v -e '^$' -e '^\[SWAP\]$' <<<"$raw" || true; } | sed 's/\\x20/ /g' | awk '!seen[$0]++ { print length($0) "\t" $0 }' | sort -rn | cut -f2-
}

install_clone_copy() {
	# install_clone_copy <source_disk> <target_disk> <bytes> [progress_fd] [lo] [hi]
	# dd the first <bytes> of the source to the target, with integer percentages
	# (lo..hi) to progress_fd for a gauge.
	local src="$1" dst="$2" bytes="$3" pfd="${4:-1}" lo="${5:-0}" hi="${6:-100}"
	# No temp file: the source is frozen, and a file in /tmp could block.
	# The page cache of the whole disk can hold old blocks: the filesystems write
	# through their partition devices, which have their own cache. Drop it first.
	# The source is frozen: no new old blocks come during the copy.
	local rc
	blockdev --flushbufs "$src" 2>/dev/null || true
	# The copy starts now: dd reports its first percentage only after a second.
	echo "$lo" >&"$pfd"
	{
		# editorconfig-checker-disable
		dd if="$src" of="$dst" bs=4M count="$bytes" iflag=count_bytes,fullblock oflag=direct conv=fsync status=progress 2>&1 >/dev/null \
			| stdbuf -oL tr '\r' '\n' \
			| {
				# Bash, not awk: mawk (the awk of Debian and Ubuntu) reads its input in
				# blocks, and the percentages come only at the end of the copy.
				local line p last="$lo"
				while IFS= read -r line; do
					if [[ "$line" =~ ^([0-9]+)\ bytes ]]; then
						p=$((lo + (hi - lo) * BASH_REMATCH[1] / bytes))
						if ((p > hi)); then p=$hi; fi
						if ((p != last)); then echo "$p"; last=$p; fi
					elif [[ -n "${line//[[:space:]]/}" ]]; then
						echo "$line" >>"$INSTALL_LOG"
					fi
				done
			} >&"$pfd"
		# editorconfig-checker-enable
		rc="${PIPESTATUS[0]}"
	}
	[[ "$rc" == 0 ]] || { install_log ERR "clone: dd exit $rc"; return "$INSTALL_EX_TRANSFER"; }
}

install_clone_verify() {
	# install_clone_verify <source_disk> <target_disk> <bytes>
	# Read both back and compare. A page cache of the whole disk can answer from
	# memory with old blocks: drop both first.
	local src="$1" dst="$2" bytes="$3"
	blockdev --flushbufs "$src" "$dst" 2>/dev/null || true
	cmp -n "$bytes" "$src" "$dst" >>"$INSTALL_LOG" 2>&1 \
		|| { install_log ERR "clone: the target differs from the source"; return "$INSTALL_EX_VERIFY"; }
}

install_gpt_alt_lba() {
	# install_gpt_alt_lba <disk>
	# Echo the backup header LBA that the primary GPT header names. Read past the page
	# cache: the check must see the disk. A file on tmpfs refuses O_DIRECT: read it plain.
	local ss
	ss="$(blockdev --getss "$1" 2>/dev/null)" || return 1
	{ dd if="$1" bs="$ss" skip=1 count=1 iflag=direct 2>/dev/null || dd if="$1" bs="$ss" skip=1 count=1 2>/dev/null; } \
		| od -An -tu8 -j32 -N8 | tr -d ' '
}

install_partuuid_refs() {
	# install_partuuid_refs
	# Echo the IDs that the running system names, lower case, one per line: the
	# kernel command line, fstab, crypttab, the text files in /boot and the UEFI
	# boot entries. A clone keeps these PARTUUIDs, so it starts like the source.
	# Return 1 on UEFI when the boot entries cannot be read.
	local efi=""
	if [[ -d /sys/firmware/efi ]]; then
		efi="$(efibootmgr -v 2>/dev/null)" || return 1
	fi
	{
		cat /proc/cmdline /etc/fstab /etc/crypttab 2>/dev/null
		grep -rIhs . /boot 2>/dev/null
		[[ -z "$efi" ]] || echo "$efi"
	} | grep -oiE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | tr 'A-F' 'a-f' | sort -u
}

install_clone_new_ids() {
	# install_clone_new_ids <refs>
	# Filter an "sfdisk -d" table: drop the disk GUID and each partition GUID that
	# <refs> does not name. sfdisk then writes new random GUIDs. Two disks with the
	# same GUIDs confuse tools that look a partition up by its ID.
	awk -v refs="$1" '
		BEGIN { n = split(refs, a, "\n"); for (i = 1; i <= n; i++) keep[a[i]] = 1 }
		/^label-id:/ { next }
		match($0, /uuid=[0-9A-Fa-f-]+/) {
			if (!(tolower(substr($0, RSTART + 5, RLENGTH - 5)) in keep)) sub(/, *uuid=[0-9A-Fa-f-]+/, "")
		}
		{ print }'
}

install_clone_fix_table() {
	# install_clone_fix_table <source_disk> <target_disk> <label> [refs_file]
	# A GPT names the last sector of its disk, and has a backup header there. The
	# copy has the values of the source. Write the table of the source to the target
	# again: sfdisk then uses the size of the target. "sfdisk --relocate" is not
	# enough: on a smaller target sfdisk sees no GPT, only the protective MBR, and
	# writes nothing. Then read the primary header back: a disk can lose the write.
	# The target gets new GPT GUIDs, except the PARTUUIDs that the system names.
	# <refs_file> has these PARTUUIDs, or "all" to keep all partition GUIDs.
	local src="$1" dst="$2" label="$3" refs_file="${4:-}"
	if [[ "$label" == gpt ]]; then
		local dump table last try refs
		dump="$(sfdisk -d "$src" 2>>"$INSTALL_LOG")" || dump=""
		if [[ -s "$refs_file" ]]; then refs="$(<"$refs_file")"; else refs="$(install_partuuid_refs)" || refs=all; fi
		if [[ "$refs" == all ]]; then
			install_log WARN "clone: cannot read the UEFI boot entries: the partitions keep their GUIDs"
			refs="$(grep -oiE 'uuid=[0-9a-f-]+' <<<"$dump" | cut -d= -f2 | tr 'A-F' 'a-f')"
		fi
		table="$(sed '/^last-lba:/d; /^device:/d' <<<"$dump" | install_clone_new_ids "$refs")"
		[[ "$table" == *"label: gpt"* ]] || { install_log ERR "clone: cannot read the GPT of $src"; return "$INSTALL_EX_PARTITION"; }
		last=$(($(blockdev --getsz "$dst") * 512 / $(blockdev --getss "$dst") - 1))
		for try in 1 2; do
			sfdisk -q --wipe never --wipe-partitions never --no-reread --no-tell-kernel "$dst" <<<"$table" >>"$INSTALL_LOG" 2>&1 \
				|| { install_log ERR "clone: cannot write the GPT on $dst"; return "$INSTALL_EX_PARTITION"; }
			blockdev --flushbufs "$dst" 2>/dev/null || true
			[[ "$(install_gpt_alt_lba "$dst")" == "$last" ]] && break
			if [[ "$try" == 2 ]]; then
				install_log ERR "clone: the GPT on $dst does not end at its last sector after two writes. The disk can be faulty"
				return "$INSTALL_EX_PARTITION"
			fi
			install_log WARN "clone: the GPT on $dst does not end at its last sector, writing it again"
		done
	fi
	blockdev --rereadpt "$dst" >>"$INSTALL_LOG" 2>&1 || partprobe "$dst" >>"$INSTALL_LOG" 2>&1 || true
}

install_run_clone() {
	# install_run_clone <source_disk> <target_disk> [verify] [progress_fd]
	# Copy the source disk to the target: checks, freeze, copy, optional compare,
	# thaw, backup GPT. Both disks then have the same filesystem IDs (a GPT target
	# gets new GPT GUIDs): the caller tells the user to remove the source before the next boot.
	local src="$1" dst="$2" verify="${3:-0}" pfd="${4:-1}"
	[[ -b "$src" ]] || { install_log ERR "clone: source '$src' is not a block device"; return "$INSTALL_EX_NODEV"; }
	[[ -b "$dst" ]] || { install_log ERR "clone: target '$dst' is not a block device"; return "$INSTALL_EX_NODEV"; }
	[[ "$(readlink -f "$src")" != "$(readlink -f "$dst")" ]] || { install_log ERR "clone: target is the source disk"; return "$INSTALL_EX_USAGE"; }
	[[ "$dst" != /dev/mtdblock* ]] || { install_log ERR "clone: '$dst' is SPI/MTD flash, not a valid target"; return "$INSTALL_EX_NODEV"; }
	! install_ufs_reserved_lu "$(readlink -f "$dst")" || { install_log ERR "clone: '$dst' is a UFS boot or vendor LU, not a valid target"; return "$INSTALL_EX_NODEV"; }
	! install_disk_in_use "$dst" || { install_log ERR "clone: '$dst' is in use (mounted, swap, or lsblk failed) - refusing to modify it"; return "$INSTALL_EX_USAGE"; }

	local ssec tsec span label tbytes
	ssec="$(blockdev --getss "$src")"; tsec="$(blockdev --getss "$dst")"
	read -r span label _ <<<"$(install_clone_span "$(sfdisk --json "$src" 2>/dev/null)" "$ssec")" || return "$INSTALL_EX_NODEV"
	[[ -n "$span" ]] || return "$INSTALL_EX_NODEV"
	tbytes="$(blockdev --getsize64 "$dst")"
	local tail=0
	if [[ "$label" == gpt ]]; then tail="$(install_clone_gpt_tail "$src" "$ssec")" || return; fi
	install_clone_check "$span" "$ssec" "$tbytes" "$tsec" "$tail" || return

	# Writes to a frozen filesystem block until the thaw: also the log. Log to /run
	# while frozen, append the lines to the real log after the thaw.
	local real_log="$INSTALL_LOG" mounts=() list rc=0 stuck
	list="$(install_clone_mounts "$src")" \
		|| { install_log ERR "clone: cannot list the mounts of $src"; return "$INSTALL_EX_USAGE"; }
	[[ -z "$list" ]] || mapfile -t mounts <<<"$list"
	INSTALL_LOG="$(mktemp -p /run armbian-install-clone.XXXXXX)" || INSTALL_LOG=/dev/null
	# A failed thaw exits the subshell with 79. It also writes the mounts it
	# cannot restore here, for the message: the exit status does not need the file.
	local thaw_failed=79
	stuck="$(mktemp -p /run armbian-install-clone-stuck.XXXXXX)" || stuck=/dev/null
	# The PARTUUIDs that the copied files name: read while the source is frozen.
	local refs
	refs="$(mktemp -p /run armbian-install-clone-refs.XXXXXX)" || refs=""
	# A subshell with its own trap: an error or a signal never leaves a filesystem
	# frozen, and the caller's traps stay as they are.
	(
		# "f:<mount>" is frozen, "r:<mount>" is remounted read-only.
		# A mount is recorded before it changes: a signal during the change
		# still leaves a record for the thaw.
		frozen=()
		# shellcheck disable=SC2329 # called by the trap
		thaw() {
			local i e out left=()
			for ((i = ${#frozen[@]} - 1; i >= 0; i--)); do
				e="${frozen[$i]}"
				if [[ "$e" == f:* ]]; then
					# "Invalid argument": not frozen, the freeze did not happen.
					out="$(LC_ALL=C fsfreeze -u "${e#f:}" 2>&1)" || [[ "$out" == *"Invalid argument"* ]] \
						|| { left=("$e" "${left[@]}"); install_log ERR "clone: cannot thaw ${e#f:}: $out"; }
				else
					mount -o remount,rw "${e#r:}" 2>>"$INSTALL_LOG" \
						|| { left=("$e" "${left[@]}"); install_log ERR "clone: cannot remount ${e#r:} read-write"; }
				fi
			done
			frozen=("${left[@]}")
			((${#frozen[@]} == 0)) && return 0
			printf '%s\n' "${frozen[@]#?:}" >"$stuck" 2>/dev/null || true
			return 1
		}
		trap 'thaw || exit "$thaw_failed"' EXIT
		trap 'exit 130' INT TERM HUP
		sync
		for m in "${mounts[@]}"; do
			# The filesystem (not only this mount) is read-only: no writes during the
			# copy, and it stays read-only. A read-only bind of a writable one is frozen.
			[[ ",$(findmnt -no FS-OPTIONS --mountpoint "$m" 2>/dev/null)," == *,ro,* ]] && continue
			frozen+=("f:$m")
			fsfreeze -f "$m" 2>>"$INSTALL_LOG" && continue
			# vfat (the EFI partition, /boot/firmware) cannot freeze: read-only during the copy.
			frozen[-1]="r:$m"
			mount -o remount,ro "$m" 2>>"$INSTALL_LOG" && continue
			unset 'frozen[-1]'
			install_log ERR "clone: cannot freeze or remount $m read-only"; exit "$INSTALL_EX_TRANSFER"
		done
		[[ -z "$refs" ]] || install_partuuid_refs >"$refs" || echo all >"$refs"
		if [[ "$verify" == 1 ]]; then
			install_clone_copy "$src" "$dst" "$span" "$pfd" 0 60 || exit
			echo 61 >&"$pfd"
			install_clone_verify "$src" "$dst" "$span" || exit
			echo 90 >&"$pfd"
		else
			install_clone_copy "$src" "$dst" "$span" "$pfd" 0 90 || exit
		fi
	) || rc=$?
	# A filesystem still frozen: a write to the real log can block. Keep the log in /run.
	if [[ "$rc" == "$thaw_failed" || -s "$stuck" ]]; then
		[[ -z "$refs" ]] || rm -f "$refs"
		local names=""
		[[ -s "$stuck" ]] && names="$(tr '\n' ' ' <"$stuck")"
		echo "clone: still frozen or read-only: ${names:-a source filesystem}. Log: $INSTALL_LOG" >&2
		INSTALL_LOG="$real_log"
		return "$INSTALL_EX_TRANSFER"
	fi
	[[ "$stuck" == /dev/null ]] || rm -f "$stuck"
	if [[ "$INSTALL_LOG" == /run/* ]]; then
		cat "$INSTALL_LOG" >>"$real_log" 2>/dev/null; rm -f "$INSTALL_LOG"
	fi
	INSTALL_LOG="$real_log"
	[[ "$rc" == 0 ]] || { [[ -z "$refs" ]] || rm -f "$refs"; return "$rc"; }
	install_clone_fix_table "$src" "$dst" "$label" "$refs" || rc=$?
	[[ -z "$refs" ]] || rm -f "$refs"
	[[ "$rc" == 0 ]] || return "$rc"
	echo 100 >&"$pfd"
	install_log INFO "clone: copied $span bytes from $src to $dst"
}

module_install_engine() {
	local commands
	IFS=' ' read -r -a commands <<<"${module_options["module_install_engine,example"]}"
	case "$1" in
		"${commands[0]}")   # detect
			shift; install_detect_targets "$@" ;;
		"${commands[1]}")   # plan
			shift; install_plan_layout "$@" ;;
		*)
			echo "Usage: module_install_engine {detect|plan} ..." >&2
			return "$INSTALL_EX_USAGE" ;;
	esac
}
