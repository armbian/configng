#!/usr/bin/env bats
#
# Unit tests for the boot modes the installer offers per target disk.

setup() {
	declare -A module_options
	source "${BATS_TEST_DIRNAME}/../../tools/modules/functions/module_install_engine.sh"
	source "${BATS_TEST_DIRNAME}/../../tools/modules/system/module_partitioner.sh"
	INSTALL_LOG=/dev/null
	write_uboot_platform() { :; }
	partitioner_mtd_list() { :; }
	install_ufs_boot_lun() { :; }
	partitioner_emmc_device() { echo /dev/mmcblk0; }
	install_disk_in_use() { return 1; }
	pkg_update() { :; }
	unset BOOTLOADER_BOOTS_FROM
}

@test "modes: nvme without BOOTLOADER_BOOTS_FROM keeps boot on current media" {
	run partitioner_modes_for nvme nvme0n1
	[ "$status" -eq 0 ]
	[[ " $output " == *" sd split-emmc "* ]]
	[[ " $output " != *" standalone "* ]]
}

@test "menu: the install entry lists the kinds of disks found" {
	partitioner_emmc_device() { echo /dev/mmcblk0; }
	run partitioner_target_kinds "$(printf 'sda\tufs\t1\t4096\t-\tfalse\t-\nmmcblk1\tmmc\t1\t512\tmmc\tfalse\t-\nmmcblk0\tmmc\t1\t512\tmmc\tfalse\t-\nsdb\tusb\t1\t512\tusb\tfalse\t-\nsdc\tusb\t1\t512\tusb\tfalse\t-')"
	[ "$output" = "UFS / SD / eMMC / USB" ]
}

@test "label: a UFS disk is named UFS next to its model" {
	run partitioner_disk_label sda ufs 255894487040 - BWU3AKC46C256G
	[[ "$output" == *"UFS BWU3AKC46C256G" ]]
	run partitioner_disk_label sda ufs 255894487040 - -
	[[ "$output" == *" ufs" ]]
	run partitioner_disk_label sde usb 32010928128 usb "STORE N GO"
	[[ "$output" == *"  STORE N GO" ]]
}

@test "modes: ufs needs the board UFS writer and a boot LU" {
	run partitioner_modes_for ufs sda
	[[ " $output " != *" ufs "* ]]
	write_uboot_platform_ufs() { :; }
	run partitioner_modes_for ufs sda
	[[ " $output " != *" ufs "* ]]
	install_ufs_boot_lun() { echo /dev/sdb; }
	run partitioner_modes_for ufs sda
	[[ " $output " == *" ufs "* ]]
	[[ " $output " != *" sd "* ]]
}

@test "modes: UFS offers its own boot LU first, SPI/MTD second" {
	write_uboot_platform_ufs() { :; }
	write_uboot_platform_mtd() { :; }
	install_ufs_boot_lun() { echo /dev/sdb; }
	partitioner_mtd_list() { echo mtdblock0; }
	run partitioner_modes_for ufs sda
	[[ " $output " == *" ufs mtd "* ]]
}

@test "bootloader ufs: writes idblock to the boot LU and u-boot to the general LU" {
	write_uboot_platform_ufs() { :; }
	install_ufs_boot_lun() { echo /dev/sdb; }
	install_ufs_luns() { printf 'sda general\nsdb boot-a\n'; }
	install_ufs_uboot_room() { return 0; }
	install_write_bootloader() { echo "write $1 $2 $6"; }
	run partitioner_cli_flash --target ufs --yes
	[ "$status" -eq 0 ]
	[[ "$output" == *"write ufs /dev/sda /dev/sdb"* ]]
}

@test "bootloader ufs: refuses a UFS install made before the 16MiB reserve" {
	write_uboot_platform_ufs() { :; }
	install_ufs_boot_lun() { echo /dev/sdb; }
	install_ufs_luns() { printf 'sda general\nsdb boot-a\n'; }
	install_ufs_uboot_room() { return 1; }
	install_write_bootloader() { echo "wrote"; }
	run partitioner_cli_flash --target ufs --yes
	[ "$status" -eq "$INSTALL_EX_USAGE" ]
	[[ "$output" != *"wrote"* ]]
	[[ "$output" == *"16MiB"* ]]
}

@test "bootloader ufs: no UFS writer means no ufs target" {
	install_write_bootloader() { echo "wrote"; }
	run partitioner_cli_flash --target ufs --yes
	[ "$status" -eq "$INSTALL_EX_BOOTLOADER" ]
	[[ "$output" != *"wrote"* ]]
}

@test "modes: standalone is offered first for a role the bootloader boots from" {
	BOOTLOADER_BOOTS_FROM="nvme usb"
	run partitioner_modes_for nvme nvme0n1
	[[ " $output " == *" standalone sd split-emmc "* ]]
	run partitioner_modes_for usb sda
	[[ " $output " == *" standalone sd "* ]]
}

@test "modes: standalone is not offered for a role missing from the list" {
	BOOTLOADER_BOOTS_FROM="nvme"
	run partitioner_modes_for sata sda
	[[ " $output " != *" standalone "* ]]
}

@test "cli: standalone refuses a target the bootloader does not boot from" {
	local dev
	for dev in /dev/loop0 /dev/sda /dev/vda /dev/nvme0n1 /dev/mmcblk0 ""; do [[ -b "$dev" ]] && break; done
	[[ -n "$dev" ]] || skip "no block device to point --target at"
	partitioner_root_disk() { echo none; }
	install_detect_targets() { printf '%s\tsata\t0\t512\tsata\t0\tdisk\n' "${dev#/dev/}"; }
	partitioner_ensure_fs_tool() { return 1; }
	install_run_scenario() { echo "scenario ran"; return 99; }
	INSTALL_EXCLUDE="$BATS_TEST_TMPDIR/exclude"
	: >"$INSTALL_EXCLUDE"
	BOOTLOADER_BOOTS_FROM="nvme"
	run partitioner_cli_install --target "$dev" --boot standalone --fs ext4 --yes
	[ "$status" -eq "$INSTALL_EX_USAGE" ]
	[[ "$output" == *"--boot standalone needs a disk"* ]]
	[[ "$output" != *"scenario ran"* ]]
}

@test "cli: standalone passes the gate for a target the bootloader boots from" {
	local dev
	for dev in /dev/loop0 /dev/sda /dev/vda /dev/nvme0n1 /dev/mmcblk0 ""; do [[ -b "$dev" ]] && break; done
	[[ -n "$dev" ]] || skip "no block device to point --target at"
	partitioner_root_disk() { echo none; }
	install_detect_targets() { printf '%s\tnvme\t0\t512\tnvme\t0\tdisk\n' "${dev#/dev/}"; }
	partitioner_ensure_fs_tool() { return 1; }
	install_run_scenario() { echo "scenario ran"; return 99; }
	INSTALL_EXCLUDE="$BATS_TEST_TMPDIR/exclude"
	: >"$INSTALL_EXCLUDE"
	BOOTLOADER_BOOTS_FROM="nvme usb"
	run partitioner_cli_install --target "$dev" --boot standalone --fs ext4 --yes
	[ "$status" -eq "$INSTALL_EX_TOOL" ]
	[[ "$output" != *"--boot standalone needs a disk"* ]]
}

@test "modes: spi is offered first when BOOTLOADER_BOOTS_FROM is unset" {
	partitioner_mtd_list() { echo "mtdblock0 mtd0:U-Boot"; }
	run partitioner_modes_for nvme nvme0n1
	[[ " $output " == *" spi sd split-emmc "* ]]
}

@test "modes: spi is not offered for a role missing from BOOTLOADER_BOOTS_FROM" {
	partitioner_mtd_list() { echo "mtdblock0 mtd0:U-Boot"; }
	BOOTLOADER_BOOTS_FROM="mmc"
	local role
	for role in nvme sata usb; do
		run partitioner_modes_for "$role" sda
		[[ " $output " != *" spi "* ]]
		[[ " $output " == *" sd split-emmc "* ]]
	done
	BOOTLOADER_BOOTS_FROM="nvme usb"
	run partitioner_modes_for nvme nvme0n1
	[[ " $output " == *" spi standalone sd "* ]]
	run partitioner_modes_for sata sda
	[[ " $output " != *" spi "* ]]
}

@test "modes: spi for each BOOTLOADER_BOOTS_FROM and role" {
	partitioner_mtd_list() { echo "mtdblock0 mtd0:U-Boot"; }
	local list role want got
	while IFS=: read -r list role want; do
		BOOTLOADER_BOOTS_FROM="$list"
		run partitioner_modes_for "$role" sda </dev/null
		[[ " $output " == *" spi "* ]] && got=yes || got=no
		[[ "$got" == "$want" ]] || { echo "BOOTLOADER_BOOTS_FROM='$list' $role: $output"; false; }
	done <<-'EOF'
	:nvme:yes
	:sata:yes
	:usb:yes
	mmc:nvme:no
	mmc:sata:no
	mmc:usb:no
	nvme usb:nvme:yes
	nvme usb:sata:no
	nvme usb:usb:yes
	EOF
	# Turris Omnia: the eMMC itself keeps both of its modes.
	BOOTLOADER_BOOTS_FROM="mmc"
	run partitioner_modes_for mmc mmcblk0
	[[ " $output " == *" emmc sd "* ]]
}

@test "modes: an mtd writer keeps mtd offered whatever BOOTLOADER_BOOTS_FROM lists" {
	partitioner_mtd_list() { echo "mtdblock0"; }
	write_uboot_platform_mtd() { :; }
	BOOTLOADER_BOOTS_FROM="mmc"
	run partitioner_modes_for nvme nvme0n1
	[[ " $output " == *" mtd sd split-emmc "* && " $output " != *" spi "* ]]
}

@test "cli: spi refuses a target the bootloader does not boot from" {
	local dev
	for dev in /dev/loop0 /dev/sda /dev/vda /dev/nvme0n1 /dev/mmcblk0 ""; do [[ -b "$dev" ]] && break; done
	[[ -n "$dev" ]] || skip "no block device to point --target at"
	partitioner_root_disk() { echo none; }
	install_detect_targets() { printf '%s\tnvme\t0\t512\tnvme\t0\tdisk\n' "${dev#/dev/}"; }
	partitioner_ensure_fs_tool() { return 1; }
	install_run_scenario() { echo "scenario ran"; return 99; }
	INSTALL_EXCLUDE="$BATS_TEST_TMPDIR/exclude"
	: >"$INSTALL_EXCLUDE"
	BOOTLOADER_BOOTS_FROM="mmc"
	run partitioner_cli_install --target "$dev" --boot spi --fs ext4 --yes
	[ "$status" -eq "$INSTALL_EX_USAGE" ]
	[[ "$output" == *"--boot spi needs a disk"* ]]
	[[ "$output" != *"scenario ran"* ]]
}

@test "cli: spi skips the gate when BOOTLOADER_BOOTS_FROM is unset" {
	local dev
	for dev in /dev/loop0 /dev/sda /dev/vda /dev/nvme0n1 /dev/mmcblk0 ""; do [[ -b "$dev" ]] && break; done
	[[ -n "$dev" ]] || skip "no block device to point --target at"
	partitioner_root_disk() { echo none; }
	install_detect_targets() { :; }
	partitioner_ensure_fs_tool() { return 1; }
	install_run_scenario() { echo "scenario ran"; return 99; }
	INSTALL_EXCLUDE="$BATS_TEST_TMPDIR/exclude"
	: >"$INSTALL_EXCLUDE"
	run partitioner_cli_install --target "$dev" --boot spi --fs ext4 --yes
	[ "$status" -eq "$INSTALL_EX_TOOL" ]
	[[ "$output" != *"needs a disk"* ]]
}

@test "cli: spi passes the gate for a target the bootloader boots from" {
	local dev
	for dev in /dev/loop0 /dev/sda /dev/vda /dev/nvme0n1 /dev/mmcblk0 ""; do [[ -b "$dev" ]] && break; done
	[[ -n "$dev" ]] || skip "no block device to point --target at"
	partitioner_root_disk() { echo none; }
	install_detect_targets() { printf '%s\tnvme\t0\t512\tnvme\t0\tdisk\n' "${dev#/dev/}"; }
	partitioner_ensure_fs_tool() { return 1; }
	install_run_scenario() { echo "scenario ran"; return 99; }
	INSTALL_EXCLUDE="$BATS_TEST_TMPDIR/exclude"
	: >"$INSTALL_EXCLUDE"
	BOOTLOADER_BOOTS_FROM="nvme usb"
	run partitioner_cli_install --target "$dev" --boot spi --fs ext4 --yes
	[ "$status" -eq "$INSTALL_EX_TOOL" ]
	[[ "$output" != *"needs a disk"* ]]
}

@test "cli: spi passes the gate for a /dev/disk/by-id link to an allowed disk" {
	local dev
	for dev in /dev/loop0 /dev/sda /dev/vda /dev/nvme0n1 /dev/mmcblk0 ""; do [[ -b "$dev" ]] && break; done
	[[ -n "$dev" ]] || skip "no block device to point --target at"
	ln -s "$dev" "$BATS_TEST_TMPDIR/nvme-Example_SSD_1234"
	partitioner_root_disk() { echo none; }
	install_detect_targets() { printf '%s\tnvme\t0\t512\tnvme\t0\tdisk\n' "${dev#/dev/}"; }
	partitioner_ensure_fs_tool() { return 1; }
	install_run_scenario() { echo "scenario ran"; return 99; }
	INSTALL_EXCLUDE="$BATS_TEST_TMPDIR/exclude"
	: >"$INSTALL_EXCLUDE"
	BOOTLOADER_BOOTS_FROM="nvme"
	run partitioner_cli_install --target "$BATS_TEST_TMPDIR/nvme-Example_SSD_1234" --boot spi --fs ext4 --yes
	[ "$status" -eq "$INSTALL_EX_TOOL" ]
	[[ "$output" != *"needs a disk"* ]]
}

@test "cli: spi reports a failed target listing instead of 'not a target'" {
	local dev
	for dev in /dev/loop0 /dev/sda /dev/vda /dev/nvme0n1 /dev/mmcblk0 ""; do [[ -b "$dev" ]] && break; done
	[[ -n "$dev" ]] || skip "no block device to point --target at"
	partitioner_root_disk() { echo none; }
	install_detect_targets() { return 3; }
	partitioner_ensure_fs_tool() { return 1; }
	install_run_scenario() { echo "scenario ran"; return 99; }
	INSTALL_EXCLUDE="$BATS_TEST_TMPDIR/exclude"
	: >"$INSTALL_EXCLUDE"
	BOOTLOADER_BOOTS_FROM="nvme"
	run partitioner_cli_install --target "$dev" --boot spi --fs ext4 --yes
	[ "$status" -eq "$INSTALL_EX_NODEV" ]
	[[ "$output" == *"could not list the install targets"* ]]
	[[ "$output" != *"not a target"* ]]
}

@test "cli: stops when the target link points elsewhere after the package install" {
	local dev
	for dev in /dev/loop0 /dev/sda /dev/vda /dev/nvme0n1 /dev/mmcblk0 ""; do [[ -b "$dev" ]] && break; done
	[[ -n "$dev" ]] || skip "no block device to point --target at"
	ln -s "$dev" "$BATS_TEST_TMPDIR/nvme-Example_SSD_1234"
	partitioner_root_disk() { echo none; }
	install_detect_targets() { printf '%s\tnvme\t0\t512\tnvme\t0\tdisk\n' "${dev#/dev/}"; }
	# The disk goes away while mkfs is installed, the link with it
	partitioner_ensure_fs_tool() { rm -f "$BATS_TEST_TMPDIR/nvme-Example_SSD_1234"; return 0; }
	install_run_scenario() { echo "scenario ran"; return 99; }
	INSTALL_EXCLUDE="$BATS_TEST_TMPDIR/exclude"
	: >"$INSTALL_EXCLUDE"
	BOOTLOADER_BOOTS_FROM="nvme"
	run partitioner_cli_install --target "$BATS_TEST_TMPDIR/nvme-Example_SSD_1234" --boot spi --fs ext4 --yes
	[ "$status" -eq "$INSTALL_EX_NODEV" ]
	[[ "$output" == *"no longer points at $dev"* ]]
	[[ "$output" != *"scenario ran"* ]]
}

@test "modes: split-emmc is not offered when the eMMC has mounted filesystems" {
	# Turris Omnia medkit: root on the eMMC, U-Boot in SPI NOR without an mtd hook.
	install_disk_in_use() { [[ "$1" == /dev/mmcblk0 ]]; }
	partitioner_mtd_list() { echo "mtd0:U-Boot"; }
	BOOTLOADER_BOOTS_FROM="mmc"
	run partitioner_modes_for nvme nvme0n1
	[[ " $output " == *" sd "* && " $output " != *" spi "* && " $output " != *" split-emmc "* ]]
	run partitioner_modes_for usb sda
	[[ " $output " == *" sd "* && " $output " != *" spi "* && " $output " != *" split-emmc "* ]]
}

@test "modes: split-emmc stays offered when only the SD card is mounted" {
	install_disk_in_use() { [[ "$1" == /dev/mmcblk1 ]]; }
	run partitioner_modes_for nvme nvme0n1
	[[ " $output " == *" sd split-emmc "* ]]
}

@test "cli: split-emmc refuses an eMMC with mounted filesystems" {
	local dev
	for dev in /dev/loop0 /dev/sda /dev/vda /dev/nvme0n1 ""; do [[ -b "$dev" ]] && break; done
	[[ -n "$dev" ]] || skip "no block device to point --target at"
	partitioner_emmc_device() { echo /dev/mmcblk9; }
	install_disk_in_use() { [[ "$1" == /dev/mmcblk9 ]]; }
	partitioner_ensure_fs_tool() { echo "fs tool installed"; return 0; }
	install_run_split() { echo "split ran"; return 99; }
	INSTALL_EXCLUDE="$BATS_TEST_TMPDIR/exclude"
	: >"$INSTALL_EXCLUDE"
	run partitioner_cli_install --target "$dev" --boot split-emmc --fs btrfs --yes
	[ "$status" -eq "$INSTALL_EX_USAGE" ]
	[[ "$output" == *"is in use"* ]]
	[[ "$output" != *"fs tool installed"* ]]
	[[ "$output" != *"split ran"* ]]
}

@test "cli: split-emmc passes the gate when nothing on the eMMC is mounted" {
	local dev
	for dev in /dev/loop0 /dev/sda /dev/vda /dev/nvme0n1 ""; do [[ -b "$dev" ]] && break; done
	[[ -n "$dev" ]] || skip "no block device to point --target at"
	partitioner_emmc_device() { echo /dev/mmcblk9; }
	partitioner_ensure_fs_tool() { return 0; }
	install_run_split() { echo "split ran"; return 99; }
	INSTALL_EXCLUDE="$BATS_TEST_TMPDIR/exclude"
	: >"$INSTALL_EXCLUDE"
	run partitioner_cli_install --target "$dev" --boot split-emmc --fs ext4 --yes
	[ "$status" -eq 99 ]
	[[ "$output" == *"split ran"* ]]
}

@test "split: refuses a boot device with a mounted filesystem (e.g. the running /boot)" {
	local -a devs=() d
	for d in /dev/loop0 /dev/loop1 /dev/sda /dev/sdb /dev/vda /dev/vdb /dev/nvme0n1; do [[ -b "$d" ]] && devs+=("$d"); done
	[[ ${#devs[@]} -ge 2 ]] || skip "needs two block devices"
	install_disk_in_use() { [[ "$1" == "${devs[0]}" ]]; }
	install_apply_partitions() { echo "$1" >>"$BATS_TEST_TMPDIR/partitioned"; }
	INSTALL_LOG="$BATS_TEST_TMPDIR/log"
	: >"$BATS_TEST_TMPDIR/exclude"
	run install_run_split "${devs[0]}" "${devs[1]}" ext4 "$BATS_TEST_TMPDIR/exclude"
	[ "$status" -eq "$INSTALL_EX_USAGE" ]
	[ ! -e "$BATS_TEST_TMPDIR/partitioned" ]
	grep -q "is in use" "$INSTALL_LOG"
}

@test "split: refuses a root device with a mounted filesystem" {
	local -a devs=() d
	for d in /dev/loop0 /dev/loop1 /dev/sda /dev/sdb /dev/vda /dev/vdb /dev/nvme0n1; do [[ -b "$d" ]] && devs+=("$d"); done
	[[ ${#devs[@]} -ge 2 ]] || skip "needs two block devices"
	install_disk_in_use() { [[ "$1" == "${devs[1]}" ]]; }
	install_apply_partitions() { echo "$1" >>"$BATS_TEST_TMPDIR/partitioned"; }
	INSTALL_LOG="$BATS_TEST_TMPDIR/log"
	: >"$BATS_TEST_TMPDIR/exclude"
	run install_run_split "${devs[0]}" "${devs[1]}" ext4 "$BATS_TEST_TMPDIR/exclude"
	[ "$status" -eq "$INSTALL_EX_USAGE" ]
	[ ! -e "$BATS_TEST_TMPDIR/partitioned" ]
	grep -q "root device '${devs[1]}' is in use" "$INSTALL_LOG"
}

@test "scenario: refuses a target with a mounted filesystem (Turris Omnia medkit eMMC)" {
	local dev
	for dev in /dev/loop0 /dev/sda /dev/vda /dev/nvme0n1 /dev/mmcblk0 ""; do [[ -b "$dev" ]] && break; done
	[[ -n "$dev" ]] || skip "no block device to point --target at"
	install_disk_in_use() { [[ "$1" == "$dev" ]]; }
	install_apply_partitions() { echo "$1" >>"$BATS_TEST_TMPDIR/partitioned"; }
	INSTALL_LOG="$BATS_TEST_TMPDIR/log"
	: >"$BATS_TEST_TMPDIR/exclude"
	run install_run_scenario emmc "$dev" ext4 "$BATS_TEST_TMPDIR/exclude"
	[ "$status" -eq "$INSTALL_EX_USAGE" ]
	[ ! -e "$BATS_TEST_TMPDIR/partitioned" ]
	grep -q "'$dev' is in use" "$INSTALL_LOG"
}

@test "cli: refuses a target with mounted filesystems before any other step" {
	local dev
	for dev in /dev/loop0 /dev/sda /dev/vda /dev/nvme0n1 /dev/mmcblk0 ""; do [[ -b "$dev" ]] && break; done
	[[ -n "$dev" ]] || skip "no block device to point --target at"
	install_disk_in_use() { [[ "$1" == "$dev" ]]; }
	partitioner_ensure_fs_tool() { echo "fs tool ran"; return 0; }
	install_run_scenario() { echo "scenario ran"; return 99; }
	INSTALL_EXCLUDE="$BATS_TEST_TMPDIR/exclude"
	: >"$INSTALL_EXCLUDE"
	run partitioner_cli_install --target "$dev" --boot emmc --fs btrfs --yes
	[ "$status" -eq "$INSTALL_EX_USAGE" ]
	[[ "$output" == *"$dev is in use"* ]]
	[[ "$output" != *"fs tool ran"* && "$output" != *"Installing"* && "$output" != *"scenario ran"* ]]
}

@test "tui: refuses a selected disk with mounted filesystems before the mode menu" {
	partitioner_root_disk() { echo mmcblk0; }
	install_detect_targets() { printf 'sda\tusb\t0\t512\tusb\t0\tstick\n'; }
	install_disk_in_use() { [[ "$1" == /dev/sda ]]; }
	dialog_menu() { echo sda; }
	dialog_msgbox() { echo "$2"; }
	# Runs in a command substitution, so it leaves a file, not output.
	partitioner_modes_for() { : >"$BATS_TEST_TMPDIR/modes"; }
	run partitioner_tui
	[ "$status" -eq "$INSTALL_EX_USAGE" ]
	[[ "$output" == *"/dev/sda is in use"* ]]
	[ ! -e "$BATS_TEST_TMPDIR/modes" ]
	install_disk_in_use() { return 1; }
	run partitioner_tui
	[ "$status" -eq "$INSTALL_EX_BOOTLOADER" ]
	[ -e "$BATS_TEST_TMPDIR/modes" ]
}

@test "root disk: findmnt gives the root without a btrfs subvolume suffix" {
	blkid() { :; }
	partitioner_is_block() { [[ "$1" == /dev/mmcblk0p1 ]]; }
	findmnt() { case "$*" in *live*) ;; *--nofsroot*) echo /dev/mmcblk0p1 ;; *) echo "/dev/mmcblk0p1[/@]" ;; esac; }
	lsblk() { [[ "${*: -1}" == /dev/mmcblk0p1 ]] && printf 'mmcblk0p1 part\nmmcblk0 disk\n'; }
	run partitioner_root_disk
	[ "$output" = "mmcblk0" ]
}

@test "root disk: a LUKS root gives the disk, not the partition under the mapping" {
	findmnt() { echo /dev/root; }
	partitioner_is_block() { return 1; }
	blkid() { echo '/dev/mapper/armbian-root: UUID="1111-2222" TYPE="ext4"'; }
	sed() { [[ "$*" == *root=* ]] && echo "UUID=1111-2222" || command sed "$@"; }
	lsblk() { [[ "${*: -1}" == /dev/mapper/armbian-root ]] && printf 'armbian-root crypt\nvda3 part\nvda disk\n'; }
	run partitioner_root_disk
	[ "$output" = "vda" ]
}

@test "root disks: an LV over two disks lists both, once each" {
	findmnt() { echo ext4; }
	partitioner_root_part() { echo /dev/mapper/vg-root; }
	lsblk() { printf 'vg-root lvm\nsda2 part\nsda disk\nvg-root lvm\nsdb1 part\nsdb disk\nsda3 part\nsda disk\n'; }
	run partitioner_root_disks
	[ "$output" = $'sda\nsdb' ]
}

@test "root disks: a failed lookup fails, also with no disk in the output" {
	findmnt() { echo ext4; }
	partitioner_root_part() { echo /dev/mapper/vg-root; }
	lsblk() { return 1; }
	run partitioner_root_disks
	[ "$status" -ne 0 ]
	lsblk() { printf 'vg-root lvm\n'; }
	run partitioner_root_disks
	[ "$status" -ne 0 ]
	partitioner_root_part() { :; }
	run partitioner_root_disks
	[ "$status" -ne 0 ]
}

@test "root part: the mounted root wins over an older clone with the same UUID" {
	blkid() { printf '/dev/sdb2: UUID="5555-6666" TYPE="ext4"\n/dev/mmcblk0p2: UUID="5555-6666" TYPE="ext4"\n'; }
	sed() { [[ "$*" == *root=* ]] && echo "UUID=5555-6666" || command sed "$@"; }
	findmnt() { echo /dev/mmcblk0p2; }
	partitioner_is_block() { [[ "$1" == /dev/mmcblk0p2 ]]; }
	run partitioner_root_part
	[ "$output" = /dev/mmcblk0p2 ]
}

@test "root disks: a btrfs root on two disks lists both" {
	partitioner_root_part() { echo /dev/sda2; }
	findmnt() { echo "btrfs 7777-8888"; }
	partitioner_btrfs_members() { [[ "$1" == 7777-8888 ]] && printf '/dev/sda2\n/dev/sdb1\n'; }
	lsblk() { local d; for d in "${@: -2}"; do printf '%s part\n%s disk\n' "${d#/dev/}" "$(sed 's/[0-9]*$//' <<<"${d#/dev/}")"; done; }
	run partitioner_root_disks
	[ "$output" = $'sda\nsdb' ]
	run partitioner_clone_disk
	[ "$status" -eq 2 ]
}

@test "root disks: an unknown filesystem or btrfs member list fails" {
	partitioner_root_part() { echo /dev/sda2; }
	lsblk() { printf 'sda2 part\nsda disk\n'; }
	findmnt() { :; }
	run partitioner_root_disks
	[ "$status" -ne 0 ]
	findmnt() { echo btrfs; }
	run partitioner_root_disks
	[ "$status" -ne 0 ]
	findmnt() { echo "btrfs 7777-8888"; }
	partitioner_btrfs_members() { return 1; }
	run partitioner_root_disks
	[ "$status" -ne 0 ]
}

@test "clone-size: a failed disk lookup is refused" {
	partitioner_root_disk() { echo sda; }
	partitioner_root_disks() { return 1; }
	run partitioner_api clone-size
	[ "$status" -eq "$INSTALL_EX_NODEV" ]
}

@test "clone-size: a system on two disks is refused" {
	partitioner_root_disk() { echo sda; }
	partitioner_root_disks() { printf 'sda\nsdb\n'; }
	run partitioner_api clone-size
	[ "$status" -eq "$INSTALL_EX_USAGE" ]
}

@test "root disk: LVM on LUKS gives the disk" {
	findmnt() { echo /dev/root; }
	partitioner_is_block() { return 1; }
	blkid() { echo '/dev/mapper/vg-root: UUID="3333-4444" TYPE="ext4"'; }
	sed() { [[ "$*" == *root=* ]] && echo "UUID=3333-4444" || command sed "$@"; }
	lsblk() { [[ "${*: -1}" == /dev/mapper/vg-root ]] && printf 'vg-root lvm\ncryptlvm crypt\nnvme0n1p3 part\nnvme0n1 disk\n'; }
	run partitioner_root_disk
	[ "$output" = "nvme0n1" ]
}

@test "make_filesystems: the mount of a new btrfs root names the type" {
	# Directly after mkfs, udev can still have the old type of the partition, and
	# mount(8) without -t takes the type from udev.
	mkfs.btrfs() { :; }
	btrfs() { :; }
	umount() { :; }
	udevadm() { :; }
	wipefs() { :; }
	mount() { echo "$*" >"$BATS_TEST_TMPDIR/mount"; }
	run install_make_filesystems "root /dev/fake2 btrfs"
	[ "$status" -eq 0 ]
	[[ "$(cat "$BATS_TEST_TMPDIR/mount")" == "-t btrfs /dev/fake2 "* ]]
}

@test "make_filesystems: udev settles after the last mkfs, before a caller mounts" {
	mkfs.vfat() { echo mkfs >>"$BATS_TEST_TMPDIR/calls"; }
	mkfs.ext4() { echo mkfs >>"$BATS_TEST_TMPDIR/calls"; }
	udevadm() { echo "udevadm $*" >>"$BATS_TEST_TMPDIR/calls"; }
	wipefs() { :; }
	run install_make_filesystems "$(printf 'esp /dev/fake1 vfat\nroot /dev/fake2 ext4')"
	[ "$status" -eq 0 ]
	[ "$(cat "$BATS_TEST_TMPDIR/calls")" = "$(printf 'mkfs\nmkfs\nudevadm settle')" ]
}

@test "make_filesystems: wipefs clears each partition before its mkfs" {
	mkfs.vfat() { echo "mkfs $*" >>"$BATS_TEST_TMPDIR/calls"; }
	mkfs.ext4() { echo "mkfs $*" >>"$BATS_TEST_TMPDIR/calls"; }
	wipefs() { echo "wipefs $*" >>"$BATS_TEST_TMPDIR/calls"; }
	udevadm() { :; }
	run install_make_filesystems "$(printf 'esp /dev/fake1 vfat\nroot /dev/fake2 ext4')"
	[ "$status" -eq 0 ]
	[ "$(cat "$BATS_TEST_TMPDIR/calls")" = "$(printf 'wipefs -aq /dev/fake1\nmkfs -F 32 /dev/fake1\nwipefs -aq /dev/fake2\nmkfs -qF /dev/fake2')" ]
}

@test "fs packages: btrfs installs btrfs-progs and armbian-snapshots together, without a question" {
	command() { [[ "$1 $2" == "-v mkfs.btrfs" ]] && [[ -e "$BATS_TEST_TMPDIR/pkg" ]] && return 0; [[ "$2" == mkfs.* ]] && return 1; builtin command "$@"; }
	dpkg() { [[ -e "$BATS_TEST_TMPDIR/pkg" ]] && echo "Status: install ok installed"; }
	dialog_yesno() { echo asked >"$BATS_TEST_TMPDIR/asked"; return 1; }
	dialog_infobox() { :; }
	# The output of pkg_install goes to the log: leave a file.
	pkg_install() { echo "$*" >"$BATS_TEST_TMPDIR/pkg"; }
	run partitioner_ensure_fs_tool btrfs 1
	[ "$status" -eq 0 ]
	grep -qx "btrfs-progs armbian-snapshots" "$BATS_TEST_TMPDIR/pkg"
	[ ! -e "$BATS_TEST_TMPDIR/asked" ]
}

@test "fs packages: btrfs installs only armbian-snapshots when mkfs.btrfs is there" {
	command() { [[ "$1 $2" == "-v mkfs.btrfs" ]] && return 0; builtin command "$@"; }
	dpkg() { [[ -e "$BATS_TEST_TMPDIR/pkg" ]] && echo "Status: install ok installed"; }
	pkg_install() { echo "$*" >"$BATS_TEST_TMPDIR/pkg"; }
	run partitioner_ensure_fs_tool btrfs 0
	[ "$status" -eq 0 ]
	grep -qx armbian-snapshots "$BATS_TEST_TMPDIR/pkg"
}

@test "fs packages: btrfs fails when armbian-snapshots does not install" {
	command() { [[ "$1 $2" == "-v mkfs.btrfs" ]] && return 0; builtin command "$@"; }
	dpkg() { :; }
	pkg_install() { return 100; }
	run partitioner_ensure_fs_tool btrfs 0
	[ "$status" -ne 0 ]
}

@test "fs packages: nothing to install when all are there" {
	command() { [[ "$2" == mkfs.* ]] && return 0; builtin command "$@"; }
	dpkg() { echo "Status: install ok installed"; }
	pkg_install() { echo "$*" >"$BATS_TEST_TMPDIR/pkg"; }
	run partitioner_ensure_fs_tool btrfs 0
	[ "$status" -eq 0 ]
	run partitioner_ensure_fs_tool f2fs 0
	[ "$status" -eq 0 ]
	[ ! -e "$BATS_TEST_TMPDIR/pkg" ]
}

@test "fs packages: ext4 installs nothing" {
	dpkg() { :; }
	pkg_install() { echo "$*" >"$BATS_TEST_TMPDIR/pkg"; }
	run partitioner_ensure_fs_tool ext4 0
	[ ! -e "$BATS_TEST_TMPDIR/pkg" ]
}

@test "fs packages: a half-configured armbian-snapshots counts as missing" {
	command() { [[ "$1 $2" == "-v mkfs.btrfs" ]] && return 0; builtin command "$@"; }
	dpkg() { echo "Status: install ok half-configured"; }
	pkg_install() { return 0; }
	run partitioner_ensure_fs_tool btrfs 0
	[ "$status" -ne 0 ]
}

@test "fs packages: the package lists are refreshed before the install" {
	command() { [[ "$1 $2" == "-v mkfs.btrfs" ]] && return 0; builtin command "$@"; }
	dpkg() { [[ -e "$BATS_TEST_TMPDIR/pkg" ]] && echo "Status: install ok installed"; }
	pkg_update() { echo update >>"$BATS_TEST_TMPDIR/order"; }
	pkg_install() { echo install >>"$BATS_TEST_TMPDIR/order"; : >"$BATS_TEST_TMPDIR/pkg"; }
	run partitioner_ensure_fs_tool btrfs 0
	[ "$status" -eq 0 ]
	[ "$(tr '\n' ' ' <"$BATS_TEST_TMPDIR/order")" = "update install " ]
}

@test "fs packages: a failed refresh does not stop the install" {
	command() { [[ "$1 $2" == "-v mkfs.btrfs" ]] && return 0; builtin command "$@"; }
	dpkg() { [[ -e "$BATS_TEST_TMPDIR/pkg" ]] && echo "Status: install ok installed"; }
	pkg_update() { return 100; }
	pkg_install() { : >"$BATS_TEST_TMPDIR/pkg"; }
	run partitioner_ensure_fs_tool btrfs 0
	[ "$status" -eq 0 ]
}

@test "fs packages: no refresh when nothing is missing" {
	command() { [[ "$2" == mkfs.* ]] && return 0; builtin command "$@"; }
	dpkg() { echo "Status: install ok installed"; }
	pkg_update() { : >"$BATS_TEST_TMPDIR/updated"; }
	run partitioner_ensure_fs_tool btrfs 0
	[ "$status" -eq 0 ]
	[ ! -e "$BATS_TEST_TMPDIR/updated" ]
}

# ---- clone: split boot detection ----

_boot_mocks() {
	# BOOT_MOUNTED / BOOT_FSTAB: "<mountpoint>=<source>" lines. DISKS: "<dev>=<disk>".
	findmnt() {
		local mp="${*: -1}" src
		if [[ " $* " == *" --fstab "* ]]; then src="$(sed -n "s|^$mp=||p" <<<"${BOOT_FSTAB:-}")"
		else src="$(sed -n "s|^$mp=||p" <<<"${BOOT_MOUNTED:-}")"; fi
		[[ -n "$src" ]] && echo "$src"
	}
	findfs() { [[ "$1" == UUID=boot ]] && echo /dev/mmcblk0p1; }
	lsblk() {
		local dev="${*: -1}" d
		d="$(sed -n "s|^$dev=||p" <<<"${DISKS:-}")"
		[[ -n "$d" ]] || return 32
		printf '%s part\n%s disk\n' "${dev#/dev/}" "$d"
	}
}

@test "boot elsewhere: /boot on the root disk is one disk" {
	_boot_mocks
	BOOT_MOUNTED="/boot=/dev/nvme0n1p1"; DISKS="/dev/nvme0n1p1=nvme0n1"
	run partitioner_boot_elsewhere nvme0n1
	[ "$status" -eq 1 ]
}

@test "boot elsewhere: a mounted boot media on SD is a split install" {
	_boot_mocks
	BOOT_MOUNTED="/media/boot-media=/dev/mmcblk0p1"; DISKS="/dev/mmcblk0p1=mmcblk0"
	run partitioner_boot_elsewhere nvme0n1
	[ "$status" -eq 0 ]
	[ "$output" = mmcblk0 ]
}

@test "boot elsewhere: a nofail boot media only in fstab is a split install" {
	_boot_mocks
	BOOT_FSTAB=$'/boot=/media/boot-media/boot\n/media/boot-media=UUID=boot'; DISKS="/dev/mmcblk0p1=mmcblk0"
	run partitioner_boot_elsewhere nvme0n1
	[ "$status" -eq 0 ]
	[ "$output" = mmcblk0 ]
}

@test "boot elsewhere: an fstab boot media that is absent is a failed lookup" {
	_boot_mocks
	BOOT_FSTAB="/media/boot-media=UUID=gone"
	run partitioner_boot_elsewhere nvme0n1
	[ "$status" -eq 2 ]
}

@test "boot elsewhere: a failed lsblk is a failed lookup" {
	_boot_mocks
	BOOT_MOUNTED="/boot=/dev/mmcblk0p1"
	run partitioner_boot_elsewhere nvme0n1
	[ "$status" -eq 2 ]
}

@test "clone boot: a self-contained mode means the clone starts" {
	partitioner_modes_for() { echo "uefi"; }
	[ "$(partitioner_clone_boot "" sda)" = yes ]
	partitioner_modes_for() { echo "emmc sd"; }
	[ "$(partitioner_clone_boot mmc mmcblk1)" = yes ]
	partitioner_modes_for() { echo "spi standalone sd"; }
	[ "$(partitioner_clone_boot nvme nvme0n1)" = yes ]
	partitioner_modes_for() { echo "native sd"; }
	[ "$(partitioner_clone_boot usb sda)" = yes ]
}

@test "clone boot: SPI flash without u-boot needs the SPI write" {
	partitioner_modes_for() { echo "mtd sd split-emmc"; }
	[ "$(partitioner_clone_boot nvme nvme0n1)" = spi ]
}

@test "clone boot: boot on the current media, or no mode, means no" {
	partitioner_modes_for() { echo "sd split-emmc"; }
	[ "$(partitioner_clone_boot nvme nvme0n1)" = no ]
	partitioner_modes_for() { echo "standalone sd"; }
	[ "$(partitioner_clone_boot usb sda)" = no ]
	partitioner_modes_for() { echo ""; }
	[ "$(partitioner_clone_boot nvme nvme0n1)" = no ]
}

# A block device as clone target, and stubs up to the copy.
_clone_setup() {
	local d
	for d in /dev/loop0 /dev/sda /dev/vda /dev/nvme0n1 /dev/mmcblk0; do [[ -b "$d" ]] && { dev="$d"; break; }; done
	[[ -n "${dev:-}" ]] || skip "no block device to point --target at"
	findmnt() { echo ext4; }
	partitioner_clone_disk() { echo "${dev#/dev/}"; }
	install_ufs_host_of() { return 1; }
	partitioner_boot_elsewhere() { return 1; }
	partitioner_target_role() { [[ "$1" == "$dev" ]] && echo "${ROLE:-nvme}"; }
	install_run_clone() { echo copied >>"$BATS_TEST_TMPDIR/log"; }
	partitioner_cli_flash() { echo "flash $* tran=${INSTALL_TARGET_TRAN:-}" >>"$BATS_TEST_TMPDIR/log"; }
	install_mtd_holds() { return 1; }
	: >"$BATS_TEST_TMPDIR/log"
}

@test "cli: clone to a target the board cannot start from is refused before any copy" {
	local dev=""
	_clone_setup
	partitioner_modes_for() { echo "sd split-emmc"; }
	run partitioner_cli_clone --target "$dev" --yes
	[ "$status" -eq "$INSTALL_EX_USAGE" ]
	[[ "$output" == *"cannot start from"* ]]
	[ ! -s "$BATS_TEST_TMPDIR/log" ]
}

@test "cli: clone that needs SPI is refused without --spi" {
	local dev=""
	_clone_setup
	partitioner_modes_for() { echo "mtd sd"; }
	run partitioner_cli_clone --target "$dev" --yes
	[ "$status" -eq "$INSTALL_EX_USAGE" ]
	[[ "$output" == *"--spi"* ]]
	[ ! -s "$BATS_TEST_TMPDIR/log" ]
}

@test "cli: clone --spi writes u-boot to SPI after the copy, stdout only percentages" {
	local dev=""
	_clone_setup
	partitioner_modes_for() { echo "mtd sd"; }
	install_run_clone() { echo copied >>"$BATS_TEST_TMPDIR/log"; echo 100; }
	partitioner_cli_flash() { echo "Writing u-boot..."; echo "flash $* tran=${INSTALL_TARGET_TRAN:-}" >>"$BATS_TEST_TMPDIR/log"; }
	partitioner_cli_clone --target "$dev" --spi --progress --yes >"$BATS_TEST_TMPDIR/out" 2>"$BATS_TEST_TMPDIR/err"
	[ "$(cat "$BATS_TEST_TMPDIR/log")" = $'copied\nflash --target mtd --yes tran=nvme' ]
	[ "$(cat "$BATS_TEST_TMPDIR/out")" = "100" ]
	grep -q "Writing u-boot" "$BATS_TEST_TMPDIR/err"
}

@test "cli: a failed clone does not write SPI" {
	local dev=""
	_clone_setup
	partitioner_modes_for() { echo "mtd sd"; }
	install_run_clone() { return 7; }
	run partitioner_cli_clone --target "$dev" --spi --yes
	[ "$status" -eq 7 ]
	[ ! -s "$BATS_TEST_TMPDIR/log" ]
}

@test "cli: clone where the board starts from the target needs no --spi" {
	local dev=""
	_clone_setup
	partitioner_modes_for() { echo "emmc sd"; }
	run partitioner_cli_clone --target "$dev" --yes
	[ "$status" -eq 0 ]
	[ "$(cat "$BATS_TEST_TMPDIR/log")" = copied ]
}

# Another sector size on the target (a 512-byte USB disk to 4Kn UFS). The source and
# the target are one device here: the first size asked is the source.
_clone_4kn() {
	: >"$BATS_TEST_TMPDIR/asked"
	partitioner_sector_size() {
		if [[ -s "$BATS_TEST_TMPDIR/asked" ]]; then echo 4096; else echo x >"$BATS_TEST_TMPDIR/asked"; echo 512; fi
	}
	partitioner_root_encrypted() { return 1; }
	partitioner_clone_extra_mounts() { :; }
	partitioner_root_other_subvols() { :; }
	partitioner_clone_unmounted_parts() { :; }
	partitioner_cli_install() { echo "install $* keep=${INSTALL_MTD_KEEP:-} image=${INSTALL_IMAGE_CLONE:-}" >>"$BATS_TEST_TMPDIR/log"; }
}

@test "clone fallback mode: the first self-contained mode, mtd only with --spi" {
	[ "$(partitioner_clone_fallback_mode 0 uefi-dualboot uefi)" = uefi ]
	[ "$(partitioner_clone_fallback_mode 0 emmc sd)" = emmc ]
	[ "$(partitioner_clone_fallback_mode 1 mtd sd)" = mtd ]
	run partitioner_clone_fallback_mode 0 mtd sd
	[ "$status" -ne 0 ]
	run partitioner_clone_fallback_mode 0 sd split-emmc
	[ "$status" -ne 0 ]
}

@test "cli: clone to another sector size does a normal install, no raw copy" {
	local dev=""
	_clone_setup
	_clone_4kn
	partitioner_modes_for() { echo "uefi"; }
	partitioner_cli_clone --target "$dev" --yes >"$BATS_TEST_TMPDIR/out" 2>"$BATS_TEST_TMPDIR/err"
	[ "$(cat "$BATS_TEST_TMPDIR/log")" = "install --target $dev --boot uefi --fs ext4 --yes keep=1 image=no" ]
	grep -q "Sector size differs" "$BATS_TEST_TMPDIR/err"
	grep -q "Stop the services that write data" "$BATS_TEST_TMPDIR/err"
	[ ! -s "$BATS_TEST_TMPDIR/out" ]
}

@test "cli: clone --progress to another sector size keeps --progress" {
	local dev=""
	_clone_setup
	_clone_4kn
	partitioner_modes_for() { echo "emmc sd"; }
	partitioner_cli_clone --target "$dev" --progress --yes >/dev/null 2>&1
	[ "$(cat "$BATS_TEST_TMPDIR/log")" = "install --target $dev --boot emmc --fs ext4 --yes --progress keep=1 image=no" ]
}

@test "cli: clone to another sector size with an encrypted root is refused" {
	local dev=""
	_clone_setup
	_clone_4kn
	partitioner_root_encrypted() { return 0; }
	partitioner_modes_for() { echo "uefi"; }
	run partitioner_cli_clone --target "$dev" --yes
	[ "$status" -eq "$INSTALL_EX_USAGE" ]
	[[ "$output" == *"encrypted"* ]]
	[ ! -s "$BATS_TEST_TMPDIR/log" ]
}

@test "cli: clone to another sector size is refused when the encryption check fails" {
	local dev=""
	_clone_setup
	_clone_4kn
	partitioner_root_encrypted() { return 2; }
	partitioner_modes_for() { echo "uefi"; }
	run partitioner_cli_clone --target "$dev" --yes
	[ "$status" -eq "$INSTALL_EX_USAGE" ]
	[[ "$output" == *"check for an encrypted root failed"* ]]
	[ ! -s "$BATS_TEST_TMPDIR/log" ]
}

@test "cli: clone --verify to another sector size is refused before any write" {
	local dev=""
	_clone_setup
	_clone_4kn
	partitioner_modes_for() { echo "uefi"; }
	run partitioner_cli_clone --target "$dev" --verify --yes
	[ "$status" -eq "$INSTALL_EX_USAGE" ]
	[[ "$output" == *"--verify"* ]]
	[ ! -s "$BATS_TEST_TMPDIR/log" ]
}

@test "cli: clone to another sector size is refused with another data filesystem on the disk" {
	local dev=""
	_clone_setup
	_clone_4kn
	partitioner_clone_extra_mounts() { echo /home; }
	partitioner_modes_for() { echo "uefi"; }
	run partitioner_cli_clone --target "$dev" --yes
	[ "$status" -eq "$INSTALL_EX_USAGE" ]
	[[ "$output" == *"/home"* ]]
	[ ! -s "$BATS_TEST_TMPDIR/log" ]
}

@test "cli: clone to another sector size is refused when the list of mounts fails" {
	local dev=""
	_clone_setup
	_clone_4kn
	partitioner_clone_extra_mounts() { return 2; }
	partitioner_modes_for() { echo "uefi"; }
	run partitioner_cli_clone --target "$dev" --yes
	[ "$status" -eq "$INSTALL_EX_USAGE" ]
	[ ! -s "$BATS_TEST_TMPDIR/log" ]
}

@test "cli: clone with an unknown sector size still copies" {
	local dev=""
	_clone_setup
	partitioner_sector_size() { echo ""; }
	partitioner_modes_for() { echo "uefi"; }
	partitioner_cli_clone --target "$dev" --yes >/dev/null 2>&1
	[ "$(cat "$BATS_TEST_TMPDIR/log")" = copied ]
}

@test "clone extra mounts: other filesystems of the system disk, not root binds or boot mounts" {
	local rec
	rec="$(printf '/\tsda\t100\n/var/log.hdd\tsda\t100\n/boot/efi\tsda\t101\n/home\tsda\t102\n/mnt/data\tsdb\t200\n/srv/my files\tsda\t103')"
	run partitioner_clone_extra_mounts sda 100 "$rec"
	[ "$status" -eq 0 ]
	[ "$output" = $'/home\n/srv/my files' ]
	run partitioner_clone_extra_mounts sda 100 "$(printf '/\tsda\t100\n/boot\tsda\t101')"
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "cli: clone to another sector size is refused with other btrfs subvolumes" {
	local dev=""
	_clone_setup
	_clone_4kn
	partitioner_root_other_subvols() { echo "ID 257 gen 9 top level 256 path @/home"; }
	partitioner_modes_for() { echo "uefi"; }
	run partitioner_cli_clone --target "$dev" --yes
	[ "$status" -eq "$INSTALL_EX_USAGE" ]
	[[ "$output" == *"btrfs subvolumes: @/home"* ]]
	[ ! -s "$BATS_TEST_TMPDIR/log" ]
}

@test "cli: clone to another sector size is refused when the btrfs subvolume list fails" {
	local dev=""
	_clone_setup
	_clone_4kn
	partitioner_root_other_subvols() { return 2; }
	partitioner_modes_for() { echo "uefi"; }
	run partitioner_cli_clone --target "$dev" --yes
	[ "$status" -eq "$INSTALL_EX_USAGE" ]
	[ ! -s "$BATS_TEST_TMPDIR/log" ]
}

@test "other subvols: not btrfs gives nothing, btrfs lists all but the root, a failed lookup is an error" {
	findmnt() { echo ext4; }
	run partitioner_root_other_subvols
	[ "$status" -eq 0 ]
	[ -z "$output" ]
	findmnt() { echo btrfs; }
	# Root @ (256): a subvolume below it and one next to it.
	btrfs() {
		case "$1 $2" in
			"inspect-internal rootid") echo 256 ;;
			"subvolume list") printf '%s\n' "ID 256 gen 9 top level 5 path @" "ID 257 gen 9 top level 256 path @/home" "ID 258 gen 9 top level 5 path @snapshots" ;;
		esac
	}
	run partitioner_root_other_subvols
	[ "$status" -eq 0 ]
	[[ "$output" == *"path @/home"* ]]
	[[ "$output" == *"path @snapshots"* ]]
	[[ "$output" != *"path @"$'\n'* && "$output" != *"ID 256 "* ]]
	# The root subvolume only.
	btrfs() { case "$1 $2" in "inspect-internal rootid") echo 256 ;; "subvolume list") echo "ID 256 gen 9 top level 5 path @" ;; esac; }
	run partitioner_root_other_subvols
	[ "$status" -eq 0 ]
	[ -z "$output" ]
	# The root is the top level: every subvolume is another one.
	btrfs() { case "$1 $2" in "inspect-internal rootid") echo 5 ;; "subvolume list") echo "ID 258 gen 9 top level 5 path snap" ;; esac; }
	run partitioner_root_other_subvols
	[[ "$output" == *"path snap"* ]]
	# A failed list, a failed or bad root id.
	btrfs() { case "$1 $2" in "inspect-internal rootid") echo 256 ;; *) return 1 ;; esac; }
	run partitioner_root_other_subvols
	[ "$status" -eq 2 ]
	btrfs() { case "$1 $2" in "inspect-internal rootid") return 1 ;; *) : ;; esac; }
	run partitioner_root_other_subvols
	[ "$status" -eq 2 ]
	btrfs() { case "$1 $2" in "inspect-internal rootid") echo x ;; *) : ;; esac; }
	run partitioner_root_other_subvols
	[ "$status" -eq 2 ]
	# The filesystem type lookup fails, or gives nothing.
	findmnt() { return 1; }
	run partitioner_root_other_subvols
	[ "$status" -eq 2 ]
	findmnt() { :; }
	run partitioner_root_other_subvols
	[ "$status" -eq 2 ]
}

@test "mount records: a failed findmnt is an error" {
	findmnt() { return 1; }
	run partitioner_mount_records
	[ "$status" -eq 2 ]
}

@test "mount records: a list without the root mount is an error" {
	findmnt() { echo "/boot/efi /dev/null"; }
	partitioner_is_block() { return 0; }
	lsblk() { printf 'null part\nsda disk\n'; }
	stat() { echo 101; }
	run partitioner_mount_records
	[ "$status" -eq 2 ]
}

@test "mount records: the root as an alias resolves, a space in a mount point stays" {
	findmnt() { printf '/ /dev/root\n/srv/my\\x20files /dev/sda3\n/proc proc\n'; }
	partitioner_is_block() { [[ "$1" != /dev/root ]]; }
	partitioner_root_part() { echo /dev/sda2; }
	lsblk() { printf 'x part\nsda disk\n'; }
	stat() { case "$3" in /) echo 100 ;; *) echo 103 ;; esac; }
	run partitioner_mount_records
	[ "$status" -eq 0 ]
	[ "$output" = $'/\tsda\t100\n/srv/my files\tsda\t103' ]
}

@test "mount records: a root alias that does not resolve is an error" {
	findmnt() { echo "/ /dev/root"; }
	partitioner_is_block() { return 1; }
	partitioner_root_part() { echo ""; }
	run partitioner_mount_records
	[ "$status" -eq 2 ]
}

@test "cli: clone to another sector size is refused with an unmounted data partition on the disk" {
	local dev=""
	_clone_setup
	_clone_4kn
	partitioner_clone_unmounted_parts() { echo /dev/sda3; }
	partitioner_modes_for() { echo "uefi"; }
	run partitioner_cli_clone --target "$dev" --yes
	[ "$status" -eq "$INSTALL_EX_USAGE" ]
	[[ "$output" == *"/dev/sda3"* ]]
	[ ! -s "$BATS_TEST_TMPDIR/log" ]
}

@test "cli: clone to another sector size is refused when the list of partitions fails" {
	local dev=""
	_clone_setup
	_clone_4kn
	partitioner_clone_unmounted_parts() { return 2; }
	partitioner_modes_for() { echo "uefi"; }
	run partitioner_cli_clone --target "$dev" --yes
	[ "$status" -eq "$INSTALL_EX_USAGE" ]
	[ ! -s "$BATS_TEST_TMPDIR/log" ]
}

_lsblk_pair() { printf 'NAME="%s" TYPE="%s" FSTYPE="%s" MOUNTPOINT="%s" PKNAME="%s"\n' "$@"; }

@test "clone unmounted parts: a filesystem without a mount counts, swap and empty partitions do not" {
	local raw
	raw="$(_lsblk_pair /dev/sda disk "" "" ""
		_lsblk_pair /dev/sda1 part vfat /boot/efi /dev/sda
		_lsblk_pair /dev/sda2 part ext4 / /dev/sda
		_lsblk_pair /dev/sda3 part ext4 "" /dev/sda
		_lsblk_pair /dev/sda4 part swap "[SWAP]" /dev/sda
		_lsblk_pair /dev/sda5 part "" "" /dev/sda
		_lsblk_pair /dev/sda6 part swap "" /dev/sda)"
	run partitioner_clone_unmounted_parts sda "$raw"
	[ "$status" -eq 0 ]
	[ "$output" = /dev/sda3 ]
	run partitioner_clone_unmounted_parts sda "$(_lsblk_pair /dev/sda disk "" "" ""; _lsblk_pair /dev/sda1 part vfat /boot/efi /dev/sda; _lsblk_pair /dev/sda2 part ext4 / /dev/sda)"
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

# As lsblk: NAME KNAME TYPE FSTYPE MOUNTPOINT PKNAME. PKNAME is the kernel name.
_lsblk_k() { printf 'NAME="%s" KNAME="%s" TYPE="%s" FSTYPE="%s" MOUNTPOINT="%s" PKNAME="%s"\n' "$@"; }

@test "clone unmounted parts: a partition under the mounted root (LVM, LUKS) does not count" {
	local raw
	raw="$(_lsblk_k /dev/sda /dev/sda disk "" "" ""
		_lsblk_k /dev/sda1 /dev/sda1 part vfat /boot/efi /dev/sda
		_lsblk_k /dev/sda2 /dev/sda2 part LVM2_member "" /dev/sda
		_lsblk_k /dev/mapper/vg-root /dev/dm-0 lvm ext4 / /dev/sda2
		_lsblk_k /dev/sda3 /dev/sda3 part crypto_LUKS "" /dev/sda
		_lsblk_k /dev/mapper/data /dev/dm-1 crypt LVM2_member "" /dev/sda3
		_lsblk_k /dev/mapper/vg2-home /dev/dm-2 lvm ext4 /home /dev/dm-1
		_lsblk_k /dev/sda4 /dev/sda4 part LVM2_member "" /dev/sda
		_lsblk_k /dev/mapper/vg3-spare /dev/dm-3 lvm ext4 "" /dev/sda4)"
	run partitioner_clone_unmounted_parts sda "$raw"
	[ "$status" -eq 0 ]
	[ "$output" = $'/dev/sda4\n/dev/mapper/vg3-spare' ]
}

@test "clone unmounted parts: the root on dm over dm, the partition below does not count" {
	local raw
	raw="$(_lsblk_k /dev/sda /dev/sda disk "" "" ""
		_lsblk_k /dev/sda3 /dev/sda3 part LVM2_member "" /dev/sda
		_lsblk_k /dev/mapper/lin /dev/dm-0 dm LVM2_member "" /dev/sda3
		_lsblk_k /dev/mapper/vg-root /dev/dm-1 lvm ext4 / /dev/dm-0)"
	run partitioner_clone_unmounted_parts sda "$raw"
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "clone unmounted parts: an unmounted logical volume next to the mounted root counts" {
	local raw
	raw="$(_lsblk_k /dev/sda /dev/sda disk "" "" ""
		_lsblk_k /dev/sda2 /dev/sda2 part LVM2_member "" /dev/sda
		_lsblk_k /dev/mapper/vg-root /dev/dm-0 lvm ext4 / /dev/sda2
		_lsblk_k /dev/mapper/vg-data /dev/dm-1 lvm ext4 "" /dev/sda2
		_lsblk_k /dev/mapper/vg-swap /dev/dm-2 lvm swap "" /dev/sda2)"
	run partitioner_clone_unmounted_parts sda "$raw"
	[ "$status" -eq 0 ]
	[ "$output" = /dev/mapper/vg-data ]
}

@test "clone unmounted parts: a failed lsblk is an error" {
	lsblk() { return 1; }
	run partitioner_clone_unmounted_parts sda
	[ "$status" -eq 2 ]
}

@test "bootloader: INSTALL_MTD_KEEP skips a SPI flash that holds this u-boot, else writes" {
	write_uboot_platform_mtd() { echo written >>"$BATS_TEST_TMPDIR/log"; }
	install_mtd_image() { echo img; }
	: >"$BATS_TEST_TMPDIR/log"
	install_mtd_holds() { return 0; }
	INSTALL_MTD_KEEP=1 install_write_bootloader mtd /dev/x /mnt /usr/lib/u-boot mtd0
	[ ! -s "$BATS_TEST_TMPDIR/log" ]
	install_write_bootloader mtd /dev/x /mnt /usr/lib/u-boot mtd0
	[ "$(cat "$BATS_TEST_TMPDIR/log")" = written ]
	: >"$BATS_TEST_TMPDIR/log"
	install_mtd_holds() { return 1; }
	INSTALL_MTD_KEEP=1 install_write_bootloader mtd /dev/x /mnt /usr/lib/u-boot mtd0
	[ "$(cat "$BATS_TEST_TMPDIR/log")" = written ]
}

@test "clone extra mounts: a failed lookup is an error" {
	partitioner_mount_records() { return 2; }
	run partitioner_clone_extra_mounts sda 100
	[ "$status" -eq 2 ]
}

@test "root encrypted: crypt in the device chain, plain, and a failed lookup" {
	partitioner_root_part() { echo /dev/null; }
	partitioner_is_block() { return 0; }
	lsblk() { printf 'crypt\npart\ndisk\n'; }
	run partitioner_root_encrypted
	[ "$status" -eq 0 ]
	lsblk() { printf 'part\ndisk\n'; }
	run partitioner_root_encrypted
	[ "$status" -eq 1 ]
	lsblk() { return 1; }
	run partitioner_root_encrypted
	[ "$status" -eq 2 ]
	lsblk() { :; }
	run partitioner_root_encrypted
	[ "$status" -eq 2 ]
	partitioner_is_block() { return 1; }
	run partitioner_root_encrypted
	[ "$status" -eq 2 ]
}

@test "cli: clone with the same sector size still copies" {
	local dev=""
	_clone_setup
	partitioner_sector_size() { echo 512; }
	partitioner_cli_install() { echo "install $*" >>"$BATS_TEST_TMPDIR/log"; }
	partitioner_modes_for() { echo "uefi"; }
	run partitioner_cli_clone --target "$dev" --yes
	[ "$status" -eq 0 ]
	[ "$(cat "$BATS_TEST_TMPDIR/log")" = copied ]
}

@test "cli: clone to SATA writes the SPI image for SATA" {
	local dev=""
	_clone_setup
	partitioner_modes_for() { echo "mtd sd"; }
	ROLE=sata partitioner_cli_clone --target "$dev" --spi --yes >/dev/null 2>&1
	[ "$(cat "$BATS_TEST_TMPDIR/log")" = $'copied\nflash --target mtd --yes tran=sata' ]
}

@test "cli: clone resolves a /dev/disk/by-id link before the checks" {
	local dev=""
	_clone_setup
	partitioner_modes_for() { [[ "$1" == nvme ]] && echo "emmc sd"; }
	ln -s "$dev" "$BATS_TEST_TMPDIR/by-id-link"
	run partitioner_cli_clone --target "$BATS_TEST_TMPDIR/by-id-link" --yes
	[ "$status" -eq 0 ]
	[ "$(cat "$BATS_TEST_TMPDIR/log")" = copied ]
}

@test "cli: clone --spi keeps a SPI flash that holds this u-boot already" {
	local dev=""
	_clone_setup
	partitioner_modes_for() { echo "mtd sd"; }
	install_mtd_holds() { return 0; }
	run partitioner_cli_clone --target "$dev" --spi --yes
	[ "$status" -eq 0 ]
	[ "$(cat "$BATS_TEST_TMPDIR/log")" = copied ]
	[[ "$output" == *"holds this u-boot already"* ]]
}

@test "cli: clone --spi to USB tells to try another USB port" {
	local dev=""
	_clone_setup
	partitioner_modes_for() { echo "mtd sd"; }
	ROLE=usb run partitioner_cli_clone --target "$dev" --spi --yes
	[ "$status" -eq 0 ]
	[[ "$output" == *"another USB port"* ]]
	ROLE=nvme run partitioner_cli_clone --target "$dev" --spi --yes
	[[ "$output" != *"another USB port"* ]]
}

@test "mtd holds: each u-boot file at the start of a partition, else no" {
	local d="$BATS_TEST_TMPDIR/ub" spi="$BATS_TEST_TMPDIR/mtd"
	mkdir -p "$d" "$spi"
	head -c 4096 /dev/urandom >"$d/idbloader-spi.img"
	head -c 8192 /dev/urandom >"$d/u-boot.itb"
	{ cat "$d/idbloader-spi.img"; head -c 1000 /dev/zero; } >"$spi/mtd0"
	head -c 4096 /dev/zero >"$spi/mtd1"
	{ cat "$d/u-boot.itb"; head -c 1000 /dev/zero; } >"$spi/mtd2"
	_install_mtd_devs() { printf '%s\n' "$spi/mtd0" "$spi/mtd1" "$spi/mtd2"; }
	install_mtd_holds "$d"
	# Another u-boot.itb: write.
	head -c 8192 /dev/urandom >"$d/u-boot.itb"
	run install_mtd_holds "$d"
	[ "$status" -eq 1 ]
	# The selected image only.
	run install_mtd_holds "$d" "$d/idbloader-spi.img"
	[ "$status" -eq 0 ]
	# Nothing to compare: write.
	run install_mtd_holds "$BATS_TEST_TMPDIR/none"
	[ "$status" -eq 1 ]
	_install_mtd_devs() { :; }
	run install_mtd_holds "$d" "$d/idbloader-spi.img"
	[ "$status" -eq 1 ]
}

@test "mtd holds: a symlinked image compares in full, not the length of the link" {
	local d="$BATS_TEST_TMPDIR/ub" spi="$BATS_TEST_TMPDIR/mtd"
	mkdir -p "$d" "$spi"
	head -c 8192 /dev/urandom >"$d/real.img"
	ln -s real.img "$d/u-boot.itb"
	# The flash holds the start of the image only: the rest differs.
	{ head -c 64 "$d/real.img"; head -c 9000 /dev/zero; } >"$spi/mtd0"
	_install_mtd_devs() { printf '%s\n' "$spi/mtd0"; }
	run install_mtd_holds "$d" "$d/u-boot.itb"
	[ "$status" -eq 1 ]
	{ cat "$d/real.img"; head -c 1000 /dev/zero; } >"$spi/mtd0"
	run install_mtd_holds "$d" "$d/u-boot.itb"
	[ "$status" -eq 0 ]
}

@test "cli: clone --spi fails when the declared SPI image is missing" {
	local dev=""
	_clone_setup
	partitioner_modes_for() { echo "mtd sd"; }
	install_mtd_image() { return 1; }
	install_mtd_holds() { echo holds >>"$BATS_TEST_TMPDIR/log"; return 0; }
	run partitioner_cli_clone --target "$dev" --spi --yes
	[ "$status" -eq "$INSTALL_EX_BOOTLOADER" ]
	[ "$(cat "$BATS_TEST_TMPDIR/log")" = copied ]
}

# A block device for --target, and stubs that let partitioner_cli_install reach the engine.
_progress_setup() {
	local d
	for d in /dev/loop0 /dev/sda /dev/vda /dev/nvme0n1 /dev/mmcblk0; do [[ -b "$d" ]] && { dev="$d"; break; }; done
	[[ -n "${dev:-}" ]] || skip "no block device to point --target at"
	install_disk_in_use() { return 1; }
	partitioner_ensure_fs_tool() { return 0; }
	install_dualboot_needs_shrink() { return 1; }
	install_run_dualboot() { printf '0\n50\n100\n'; }
	install_run_scenario() { printf '0\n50\n100\n'; }
	INSTALL_EXCLUDE="$BATS_TEST_TMPDIR/exclude"
	: >"$INSTALL_EXCLUDE"
}

@test "cli: --progress puts only the percentages on stdout (dual-boot)" {
	local dev=""
	_progress_setup
	partitioner_cli_install --target "$dev" --boot uefi-dualboot --fs ext4 --size 16 --progress --yes \
		>"$BATS_TEST_TMPDIR/out" 2>"$BATS_TEST_TMPDIR/err"
	[ "$(cat "$BATS_TEST_TMPDIR/out")" = $'0\n50\n100' ]
	grep -q "alongside Windows" "$BATS_TEST_TMPDIR/err"
	grep -qx "Done." "$BATS_TEST_TMPDIR/err"
}

@test "cli: --progress puts only the percentages on stdout (install)" {
	local dev=""
	_progress_setup
	partitioner_cli_install --target "$dev" --boot uefi --fs ext4 --progress --yes \
		>"$BATS_TEST_TMPDIR/out" 2>"$BATS_TEST_TMPDIR/err"
	[ "$(cat "$BATS_TEST_TMPDIR/out")" = $'0\n50\n100' ]
	grep -q "Installing Armbian to" "$BATS_TEST_TMPDIR/err"
}

@test "cli: without --progress the messages stay on stdout" {
	local dev=""
	_progress_setup
	partitioner_cli_install --target "$dev" --boot uefi-dualboot --fs ext4 --size 16 --yes \
		>"$BATS_TEST_TMPDIR/out" 2>"$BATS_TEST_TMPDIR/err"
	grep -q "alongside Windows" "$BATS_TEST_TMPDIR/out"
	grep -qx "Done." "$BATS_TEST_TMPDIR/out"
	grep -qx "100" "$BATS_TEST_TMPDIR/out"
}

@test "cli: --progress with a failure: the error goes to stderr" {
	local dev=""
	_progress_setup
	install_run_dualboot() { echo 10; return 7; }
	local rc=0
	partitioner_cli_install --target "$dev" --boot uefi-dualboot --fs ext4 --size 16 --progress --yes \
		>"$BATS_TEST_TMPDIR/out" 2>"$BATS_TEST_TMPDIR/err" || rc=$?
	[ "$rc" -eq 7 ]
	[ "$(cat "$BATS_TEST_TMPDIR/out")" = "10" ]
	grep -q "Failed (code 7)" "$BATS_TEST_TMPDIR/err"
}

@test "cli: --progress keeps package messages off stdout" {
	local dev=""
	_progress_setup
	partitioner_ensure_fs_tool() { echo "Installing f2fs-tools ..."; }
	partitioner_cli_install --target "$dev" --boot uefi --fs f2fs --progress --yes \
		>"$BATS_TEST_TMPDIR/out" 2>"$BATS_TEST_TMPDIR/err"
	[ "$(cat "$BATS_TEST_TMPDIR/out")" = $'0\n50\n100' ]
	grep -q "Installing f2fs-tools" "$BATS_TEST_TMPDIR/err"
}
