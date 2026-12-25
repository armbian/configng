#!/usr/bin/env bats
#
# Unit tests for boot-config generation and verification: fstab, armbianEnv
# rewriting, and the empty-/boot guard (build#10099/#10064) plus the
# not-bootable guard (build#6905).

setup() {
	declare -A module_options
	source "${BATS_TEST_DIRNAME}/../../tools/modules/functions/module_install_engine.sh"
	TMP="$BATS_TEST_TMPDIR"
	INSTALL_LOG=/dev/null
}

# --- fstab -------------------------------------------------------------------

@test "fstab: root-only ext4 has tmpfs + root, no boot line" {
	run install_gen_fstab "UUID=aaaa" ext4
	[ "$status" -eq 0 ]
	[[ "$output" == *"tmpfs	/tmp	tmpfs"* ]]
	[[ "$output" == *"UUID=aaaa	/	ext4"* ]]
	[[ "$output" != *"	/boot	"* ]]
}

@test "fstab: separate boot + ESP produce /boot and /boot/efi lines" {
	run install_gen_fstab "UUID=root1" btrfs "UUID=boot1" ext4 "UUID=efi1"
	[ "$status" -eq 0 ]
	[[ "$output" == *"UUID=root1	/	btrfs"* ]]
	[[ "$output" == *"UUID=boot1	/boot	ext4"* ]]
	[[ "$output" == *"UUID=efi1	/boot/efi	vfat"* ]]
}

@test "fstab: btrfs root carries subvol=@ option" {
	run install_gen_fstab "UUID=root1" btrfs
	[ "$status" -eq 0 ]
	[[ "$output" == *"subvol=@"* ]]
}

@test "fstab: a swap partition UUID produces a swap entry" {
	run install_gen_fstab "UUID=root1" btrfs "UUID=boot1" ext4 "" "UUID=swap1"
	[[ "$output" == *"UUID=swap1	none	swap	sw"* ]]
}

@test "fstab: no swap UUID emits no swap entry" {
	run install_gen_fstab "UUID=root1" ext4
	[ "$status" -eq 0 ]
	[[ "$output" != *"	swap	"* ]]
}

# --- armbianEnv rewrite ------------------------------------------------------

@test "bootenv: existing rootdev/rootfstype are replaced in place" {
	f="$TMP/armbianEnv.txt"
	printf 'verbosity=1\nrootdev=UUID=old\nrootfstype=ext4\n' >"$f"
	run install_rewrite_bootenv "$f" "UUID=new" btrfs
	[ "$status" -eq 0 ]
	grep -q '^rootdev=UUID=new$' "$f"
	grep -q '^rootfstype=btrfs$' "$f"
	# no duplicate keys
	[ "$(grep -c '^rootdev=' "$f")" -eq 1 ]
}

@test "bootenv: missing keys are appended" {
	f="$TMP/armbianEnv.txt"
	printf 'verbosity=1\n' >"$f"
	run install_rewrite_bootenv "$f" "UUID=new" ext4
	[ "$status" -eq 0 ]
	grep -q '^rootdev=UUID=new$' "$f"
	grep -q '^rootfstype=ext4$' "$f"
}

@test "bootenv: missing file returns bootcfg error" {
	run install_rewrite_bootenv "$TMP/nope.txt" "UUID=new" ext4
	[ "$status" -eq 71 ]
}

# --- extlinux rewrite --------------------------------------------------------
#
# Distro-boot boards (spacemit/riscv and other vendor kernels) ship no
# armbianEnv.txt; root= lives on the extlinux "append" line instead.

# A real /boot/extlinux/extlinux.conf as written for a SpacemiT MUSE Book.
_extlinux_fixture() {
	cat >"$1" <<-'EOF'
		label Armbian
		  kernel /boot/Image
		  initrd /boot/uInitrd
		  fdt /boot/dtb/spacemit/k1-musebook.dtb
		  append root=UUID=old-uuid console=ttyS0,115200 loglevel=1 rw splash
	EOF
}

@test "extlinux: root= on the append line is repointed" {
	f="$TMP/extlinux.conf"; _extlinux_fixture "$f"
	run install_rewrite_extlinux "$f" "UUID=new-uuid" ext4
	[ "$status" -eq 0 ]
	grep -q 'root=UUID=new-uuid' "$f"
	! grep -q 'old-uuid' "$f"
	# every other kernel arg survives, in place
	grep -q 'console=ttyS0,115200' "$f"
	grep -q 'splash' "$f"
}

@test "extlinux: label/kernel/initrd/fdt lines are left alone" {
	f="$TMP/extlinux.conf"; _extlinux_fixture "$f"
	install_rewrite_extlinux "$f" "UUID=new-uuid" ext4
	grep -q '^label Armbian$' "$f"
	grep -q '^  kernel /boot/Image$' "$f"
	grep -q '^  fdt /boot/dtb/spacemit/k1-musebook.dtb$' "$f"
	[ "$(grep -c 'root=' "$f")" -eq 1 ]
}

@test "extlinux: rootfstype is added when absent and replaced when present" {
	f="$TMP/extlinux.conf"; _extlinux_fixture "$f"
	install_rewrite_extlinux "$f" "UUID=new-uuid" ext4
	grep -q 'rootfstype=ext4' "$f"
	# second pass with a different fs must not duplicate the token
	install_rewrite_extlinux "$f" "UUID=new-uuid" f2fs
	grep -q 'rootfstype=f2fs' "$f"
	[ "$(grep -o 'rootfstype=' "$f" | wc -l)" -eq 1 ]
}

@test "extlinux: btrfs root also gets rootflags=subvol=@" {
	# It names the root subvolume @ that install_make_filesystems creates.
	# armbianEnv boards mount @ as the default subvolume.
	f="$TMP/extlinux.conf"; _extlinux_fixture "$f"
	install_rewrite_extlinux "$f" "UUID=new-uuid" btrfs
	grep -q 'rootflags=subvol=@' "$f"
	run install_rewrite_extlinux "$f" "UUID=new-uuid" ext4
	[ "$status" -eq 0 ]
	# ...and rewriting back to a non-btrfs root must take subvol=@ away again:
	# a non-btrfs kernel rejects it and fails to mount the root filesystem.
	! grep -q 'subvol=@' "$f"
	grep -q 'rootfstype=ext4' "$f"
}

@test "extlinux: a non-btrfs rewrite keeps rootflags the board ships" {
	# aml-s9xx-box and the RISC-V boards ship rootflags=data=writeback on an
	# ext4 root; only the btrfs subvol= component may be removed.
	f="$TMP/flags.conf"
	printf 'label Armbian\n  append root=UUID=old rootflags=data=writeback console=tty0 rw\n' >"$f"
	install_rewrite_extlinux "$f" "UUID=new-uuid" ext4
	grep -q 'rootflags=data=writeback' "$f"
	grep -q 'root=UUID=new-uuid' "$f"
	grep -q 'console=tty0' "$f"
}

@test "extlinux: subvol= is removed from a compound rootflags, the rest kept" {
	f="$TMP/mixed.conf"
	printf 'label Armbian\n  append root=UUID=old rootflags=data=writeback,subvol=@ console=tty0 rw\n' >"$f"
	install_rewrite_extlinux "$f" "UUID=new-uuid" ext4
	grep -q 'rootflags=data=writeback' "$f"
	! grep -q 'subvol=' "$f"
	grep -q 'console=tty0' "$f"
}

@test "extlinux: dropping a lone subvol= leaves no stray whitespace or token" {
	f="$TMP/lone.conf"
	printf 'label Armbian\n  append root=UUID=old rootflags=subvol=@ console=tty0 rw\n' >"$f"
	install_rewrite_extlinux "$f" "UUID=new-uuid" ext4
	! grep -q 'rootflags' "$f"
	grep -q 'root=UUID=new-uuid console=tty0 rw' "$f"
}

@test "extlinux: rewriting twice is a no-op (idempotent)" {
	f="$TMP/extlinux.conf"; _extlinux_fixture "$f"
	install_rewrite_extlinux "$f" "UUID=new-uuid" ext4
	cp "$f" "$TMP/once"
	install_rewrite_extlinux "$f" "UUID=new-uuid" ext4
	diff -q "$TMP/once" "$f"
}

@test "extlinux: an append line with no root= gets one" {
	f="$TMP/extlinux.conf"
	printf 'label Armbian\n  kernel /boot/Image\n  append console=ttyS0,115200 rw\n' >"$f"
	run install_rewrite_extlinux "$f" "UUID=new-uuid" ext4
	[ "$status" -eq 0 ]
	grep -q 'root=UUID=new-uuid' "$f"
	grep -q 'console=ttyS0,115200' "$f"
}

@test "extlinux: uppercase APPEND is handled" {
	f="$TMP/extlinux.conf"
	printf 'LABEL Armbian\n  APPEND root=/dev/mmcblk0p1 rw\n' >"$f"
	install_rewrite_extlinux "$f" "UUID=new-uuid" ext4
	grep -q 'root=UUID=new-uuid' "$f"
	! grep -q 'mmcblk0p1' "$f"
}

@test "extlinux: file mode is preserved" {
	f="$TMP/extlinux.conf"; _extlinux_fixture "$f"; chmod 600 "$f"
	install_rewrite_extlinux "$f" "UUID=new-uuid" ext4
	[ "$(stat -c '%a' "$f")" = "600" ]
	[ ! -e "$f.new" ]
}

@test "extlinux: a file with no append line is an error, not a silent no-op" {
	# Nothing to repoint means root= was never set; succeeding here would let
	# the install continue and report success on an unbootable target.
	f="$TMP/no-append.conf"
	printf 'label Armbian\n  kernel /boot/Image\n  initrd /boot/uInitrd\n' >"$f"
	cp "$f" "$TMP/before"
	run install_rewrite_extlinux "$f" "UUID=new-uuid" ext4
	[ "$status" -ne 0 ]
	# and the original must be left exactly as it was
	diff -q "$TMP/before" "$f"
	[ ! -e "$f.new" ]
}

@test "extlinux: missing file returns bootcfg error" {
	run install_rewrite_extlinux "$TMP/nope.conf" "UUID=new" ext4
	[ "$status" -eq 71 ]
}

# --- boot config discovery / dispatch ----------------------------------------

@test "boot cfg: armbianEnv.txt wins when both exist" {
	d="$TMP/boot1"; mkdir -p "$d/extlinux"
	: >"$d/armbianEnv.txt"; : >"$d/extlinux/extlinux.conf"
	run install_boot_cfg_file "$d"
	[ "$status" -eq 0 ]
	[ "$output" = "$d/armbianEnv.txt" ]
}

@test "boot cfg: extlinux.conf is found when there is no armbianEnv.txt" {
	d="$TMP/boot2"; mkdir -p "$d/extlinux"
	: >"$d/extlinux/extlinux.conf"
	run install_boot_cfg_file "$d"
	[ "$status" -eq 0 ]
	[ "$output" = "$d/extlinux/extlinux.conf" ]
}

@test "boot cfg: neither present reports failure and prints nothing" {
	d="$TMP/boot3"; mkdir -p "$d"
	run install_boot_cfg_file "$d"
	[ "$status" -ne 0 ]
	[ -z "$output" ]
}

@test "boot cfg: dispatch rewrites each format in its own syntax" {
	d="$TMP/boot4"; mkdir -p "$d/extlinux"
	printf 'verbosity=1\nrootdev=UUID=old\n' >"$d/armbianEnv.txt"
	_extlinux_fixture "$d/extlinux/extlinux.conf"

	install_rewrite_bootcfg "$d/armbianEnv.txt" "UUID=new" ext4
	grep -q '^rootdev=UUID=new$' "$d/armbianEnv.txt"

	install_rewrite_bootcfg "$d/extlinux/extlinux.conf" "UUID=new" ext4
	grep -q 'root=UUID=new' "$d/extlinux/extlinux.conf"
	# the extlinux file must not have grown armbianEnv-style keys
	! grep -q '^rootdev=' "$d/extlinux/extlinux.conf"
}

# --- verify: bootable /boot --------------------------------------------------

@test "verify boot dir: kernel + boot script passes" {
	d="$TMP/boot"; mkdir -p "$d"
	: >"$d/vmlinuz-6.6.0"; : >"$d/boot.scr"
	run install_verify_boot_dir "$d"
	[ "$status" -eq 0 ]
}

@test "verify boot dir: empty /boot fails (build#10099)" {
	d="$TMP/boot"; mkdir -p "$d"
	run install_verify_boot_dir "$d"
	[ "$status" -eq 73 ]
}

@test "verify boot dir: kernel but no boot script fails (build#6905)" {
	d="$TMP/boot"; mkdir -p "$d"
	: >"$d/Image"
	run install_verify_boot_dir "$d"
	[ "$status" -eq 73 ]
}

@test "verify boot dir: extlinux config counts as a boot script" {
	d="$TMP/boot"; mkdir -p "$d/extlinux"
	: >"$d/Image"; : >"$d/extlinux/extlinux.conf"
	run install_verify_boot_dir "$d"
	[ "$status" -eq 0 ]
}

@test "verify boot dir: uEnv.txt counts as a boot script (k3/BeaglePlay)" {
	d="$TMP/boot"; mkdir -p "$d"
	: >"$d/Image"; : >"$d/uEnv.txt"
	run install_verify_boot_dir "$d"
	[ "$status" -eq 0 ]
}

@test "verify boot dir: boot.ini counts as a boot script (amlogic/odroid)" {
	d="$TMP/boot"; mkdir -p "$d"
	: >"$d/Image"; : >"$d/boot.ini"
	run install_verify_boot_dir "$d"
	[ "$status" -eq 0 ]
}

@test "verify boot dir: nested firmware/config.txt+cmdline.txt counts (native mode)" {
	d="$TMP/boot"; mkdir -p "$d/firmware"
	: >"$d/vmlinuz-test"; : >"$d/firmware/config.txt"; : >"$d/firmware/cmdline.txt"
	run install_verify_boot_dir "$d"
	[ "$status" -eq 0 ]
}

@test "verify boot dir: firmware/ with only one of the two files does not count" {
	d="$TMP/boot"; mkdir -p "$d/firmware"
	: >"$d/vmlinuz-test"; : >"$d/firmware/config.txt"
	run install_verify_boot_dir "$d"
	[ "$status" -eq 73 ]
}

# --- populate /boot (synced separately from the main rootfs rsync) -----------

@test "populate_boot: copies the kernel into the target /boot and verifies" {
	src="$TMP/srcboot"; mkdir -p "$src"; : >"$src/vmlinuz-test"; : >"$src/boot.scr"
	rootfs="$TMP/rootfs"; mkdir -p "$rootfs"
	run install_populate_boot "$rootfs" 1 "$src"
	[ "$status" -eq 0 ]
	[ -f "$rootfs/boot/vmlinuz-test" ]
	# The populated /boot must pass the bootable check (regression for the empty
	# /boot that produced verify code 73 on the x86 BIOS install).
	run install_verify_boot_dir "$rootfs/boot"
	[ "$status" -eq 0 ]
}

@test "populate_boot: copy=0 leaves /boot empty (sd mode, boot on removable)" {
	src="$TMP/srcboot"; mkdir -p "$src"; : >"$src/vmlinuz-test"
	rootfs="$TMP/rootfs"; mkdir -p "$rootfs"
	run install_populate_boot "$rootfs" 0 "$src"
	[ "$status" -eq 0 ]
	[ -d "$rootfs/boot" ]
	[ ! -f "$rootfs/boot/vmlinuz-test" ]
}

@test "grub firstboot: installs a self-removing one-shot update-grub unit" {
	r="$TMP/rootfs"; mkdir -p "$r/etc/systemd/system"
	install_setup_grub_firstboot "$r"
	[ -f "$r/etc/systemd/system/armbian-grub-update.service" ]
	grep -q "update-grub" "$r/etc/systemd/system/armbian-grub-update.service"
	# one lock with the update-grub of armbian-firstrun
	grep -q "^ExecStart=/usr/bin/flock /run/lock/armbian-update-grub /usr/sbin/update-grub$" "$r/etc/systemd/system/armbian-grub-update.service"
	# enabled via a wants symlink so it runs on first boot
	[ -L "$r/etc/systemd/system/multi-user.target.wants/armbian-grub-update.service" ]
}

# --- bootloader capability pre-flight ----------------------------------------

@test "bootloader available: emmc needs write_uboot_platform (x86 has none)" {
	# No write_uboot_platform defined -> emmc must report unavailable, so the
	# installer refuses before wiping (the code-72-after-wipe scenario).
	unset -f write_uboot_platform 2>/dev/null || true
	run install_bootloader_available emmc
	[ "$status" -ne 0 ]
}

@test "bootloader available: sd needs no capability - it never writes a bootloader" {
	# sd mode only moves root and leaves the current boot media untouched
	# (install_run_scenario skips install_write_bootloader for it), so unlike
	# emmc it must be available even with no write_uboot_platform hook at all -
	# that is what makes it usable on Raspberry Pi (no u-boot whatsoever).
	unset -f write_uboot_platform 2>/dev/null || true
	run install_bootloader_available sd
	[ "$status" -eq 0 ]
}

@test "bootloader available: spi needs no capability - u-boot is pre-flashed in SPI" {
	# spi mode installs a self-contained target but writes no bootloader: u-boot
	# already lives in the board's on-board SPI/NOR (flashed via fastboot/DFU),
	# and install_run_scenario skips install_write_bootloader for it - so, like
	# sd, it must be available even with no write_uboot_platform hook at all.
	unset -f write_uboot_platform 2>/dev/null || true
	run install_bootloader_available spi
	[ "$status" -eq 0 ]
}

@test "bootloader available: standalone needs no capability - u-boot stays on SD/eMMC" {
	unset -f write_uboot_platform 2>/dev/null || true
	run install_bootloader_available standalone
	[ "$status" -eq 0 ]
}

@test "bootloader available: emmc ok once the write_uboot_platform hook exists" {
	write_uboot_platform() { :; }
	run install_bootloader_available emmc
	[ "$status" -eq 0 ]
	unset -f write_uboot_platform
}

@test "bootloader write: board hooks keep the caller's stdout and stderr" {
	# rockchip64's write_uboot_platform_mtd checks [[ -t 1 ]] to offer an SPI
	# image menu on a terminal; the TUI sends stderr to INSTALL_LOG itself.
	INSTALL_LOG="$TMP/install.log"
	: >"$INSTALL_LOG"
	write_uboot_platform_mtd() { echo "mtd out"; echo "mtd err" >&2; }
	write_uboot_platform_ufs() { echo "ufs out"; echo "ufs err" >&2; }
	write_uboot_platform() { echo "emmc out"; echo "emmc err" >&2; }
	local mode
	for mode in mtd ufs emmc; do
		install_write_bootloader "$mode" /dev/null "$TMP" "$TMP" mtdblock0 /dev/null \
			>"$TMP/out.$mode" 2>"$TMP/err.$mode"
		grep -q "$mode out" "$TMP/out.$mode"
		grep -q "$mode err" "$TMP/err.$mode"
	done
	[ ! -s "$INSTALL_LOG" ]
	unset -f write_uboot_platform_mtd write_uboot_platform_ufs write_uboot_platform
}

@test "bootloader write: mtd passes the image for the install target" {
	write_uboot_platform_mtd() { echo "args=$#:${5:-}"; }
	local dir="$TMP/uboot"; mkdir -p "$dir"; touch "$dir/spi.bin" "$dir/spi-sata.bin"
	BOOTLOADER_MTD_IMAGE="spi.bin" BOOTLOADER_MTD_IMAGE_SATA="spi-sata.bin"
	_install_rootfs_tran() { echo nvme; }
	run install_write_bootloader mtd /dev/mtdblock0 "$TMP" "$dir" mtdblock0
	[ "$output" = "args=5:$dir/spi.bin" ]
	_install_rootfs_tran() { echo sata; }
	run install_write_bootloader mtd /dev/mtdblock0 "$TMP" "$dir" mtdblock0
	[ "$output" = "args=5:$dir/spi-sata.bin" ]
	_install_rootfs_tran() { echo ata; }
	run install_write_bootloader mtd /dev/mtdblock0 "$TMP" "$dir" mtdblock0
	[ "$output" = "args=5:$dir/spi-sata.bin" ]
	_install_rootfs_tran() { echo usb; }
	run install_write_bootloader mtd /dev/mtdblock0 "$TMP" "$dir" mtdblock0
	[ "$output" = "args=5:$dir/spi.bin" ]
	# The image follows the disk that holds /boot, not /.
	mkdir -p "$TMP/boot"
	_install_rootfs_tran() { [[ "$1" == "$TMP/boot" ]] && echo sata || echo nvme; }
	run install_write_bootloader mtd /dev/mtdblock0 "$TMP" "$dir" mtdblock0
	[ "$output" = "args=5:$dir/spi-sata.bin" ]
	rmdir "$TMP/boot"
	# An unknown transport writes the default image.
	_install_rootfs_tran() { :; }
	run install_write_bootloader mtd /dev/mtdblock0 "$TMP" "$dir" mtdblock0
	[ "$output" = "args=5:$dir/spi.bin" ]
	# A clone names the target transport: it wins over the running /boot.
	_install_rootfs_tran() { echo mmc; }
	INSTALL_TARGET_TRAN=sata run install_write_bootloader mtd /dev/mtdblock0 "$TMP" "$dir" mtdblock0
	[ "$output" = "args=5:$dir/spi-sata.bin" ]
	INSTALL_TARGET_TRAN=nvme run install_write_bootloader mtd /dev/mtdblock0 "$TMP" "$dir" mtdblock0
	[ "$output" = "args=5:$dir/spi.bin" ]
	# A declared image missing from the package fails before the writer runs.
	rm "$dir/spi-sata.bin"
	_install_rootfs_tran() { echo sata; }
	run install_write_bootloader mtd /dev/mtdblock0 "$TMP" "$dir" mtdblock0
	[ "$status" -eq "$INSTALL_EX_BOOTLOADER" ] && [ -z "$output" ]
	# A board without a declared image keeps the 4-argument call.
	unset BOOTLOADER_MTD_IMAGE BOOTLOADER_MTD_IMAGE_SATA
	run install_write_bootloader mtd /dev/mtdblock0 "$TMP" "$dir" mtdblock0
	[ "$output" = "args=4:" ]
	unset -f write_uboot_platform_mtd _install_rootfs_tran
}

@test "bootloader write: rootfs transport walks up through LUKS and LVM" {
	# lsblk -rnso lists the root device first, then its parents. Only the disk has a transport.
	findmnt() { echo /dev/mapper/vg-root; }
	lsblk() { printf '\n\nsata\n'; }
	run _install_rootfs_tran /
	[ "$output" = "sata" ]
	lsblk() { printf '\n\n'; }
	run _install_rootfs_tran /
	[ "$status" -eq 0 ] && [ -z "$output" ]
	unset -f findmnt lsblk
}

@test "bootloader available: native needs Raspberry Pi-style firmware" {
	# native writes a plain FAT32 boot partition only the board's own firmware
	# reads; on anything else the target would never boot, so it must report
	# unavailable unless install_rpi_style_boot detects raspi firmware.
	unset -f write_uboot_platform 2>/dev/null || true
	d="$TMP/fw-none"; mkdir -p "$d"
	install_boot_firmware_dir() { echo "$d"; }
	run install_bootloader_available native
	[ "$status" -ne 0 ]
	: >"$d/config.txt"; : >"$d/cmdline.txt"
	run install_bootloader_available native
	[ "$status" -eq 0 ]
}

# --- sd capability (current boot config must be rewirable) ---------------------

@test "sd capable: true with a u-boot armbianEnv.txt, no raspi firmware" {
	d="$TMP/fw-none"; mkdir -p "$d"
	install_boot_firmware_dir() { echo "$d"; }
	envf="$TMP/armbianEnv.txt"; : >"$envf"
	install_sd_env_file() { echo "$envf"; }
	run install_sd_capable
	[ "$status" -eq 0 ]
}

@test "sd capable: true with Raspberry Pi-style firmware, no armbianEnv.txt" {
	d="$TMP/fw"; mkdir -p "$d"; : >"$d/config.txt"; : >"$d/cmdline.txt"
	install_boot_firmware_dir() { echo "$d"; }
	install_sd_env_file() { echo "$TMP/no-such-armbianEnv.txt"; }
	run install_sd_capable
	[ "$status" -eq 0 ]
}

@test "sd capable: false when neither boot config exists (bare firmware)" {
	d="$TMP/fw-none2"; mkdir -p "$d"
	install_boot_firmware_dir() { echo "$d"; }
	install_sd_env_file() { echo "$TMP/no-such-armbianEnv.txt"; }
	run install_sd_capable
	[ "$status" -ne 0 ]
}

@test "sd capable: true on an extlinux board (no armbianEnv.txt)" {
	# Distro-boot boards carry extlinux/extlinux.conf instead of armbianEnv.txt;
	# without this sd mode would be hidden from them entirely.
	d="$TMP/fw-none3"; mkdir -p "$d"
	install_boot_firmware_dir() { echo "$d"; }
	b="$TMP/sdboot"; mkdir -p "$b/extlinux"; _extlinux_fixture "$b/extlinux/extlinux.conf"
	install_sd_boot_dir() { echo "$b"; }
	run install_sd_capable
	[ "$status" -eq 0 ]
}

@test "sd env file: prefers armbianEnv.txt, falls back to extlinux.conf" {
	b="$TMP/sdboot2"; mkdir -p "$b/extlinux"
	_extlinux_fixture "$b/extlinux/extlinux.conf"
	install_sd_boot_dir() { echo "$b"; }
	run install_sd_env_file
	[ "$status" -eq 0 ]
	[ "$output" = "$b/extlinux/extlinux.conf" ]
	: >"$b/armbianEnv.txt"
	run install_sd_env_file
	[ "$status" -eq 0 ]
	[ "$output" = "$b/armbianEnv.txt" ]
}

@test "fs tools: ext4 always available; missing fs reports its package" {
	# ext4 tools are part of the base system.
	run install_check_fs_tools ext4
	[ "$status" -eq 0 ]
	# For a filesystem whose tool is absent, the package name is reported so the
	# pre-flight can refuse before wiping (the mkfs.f2fs-missing scenario).
	if ! command -v mkfs.f2fs >/dev/null 2>&1; then
		run install_check_fs_tools f2fs
		[ "$status" -ne 0 ]
		[ "$output" = "f2fs-tools" ]
	fi
}

@test "update_initramfs: built-in fs is a no-op, module fs gets listed" {
	rootfs="$TMP/rootfs"; mkdir -p "$rootfs/etc/initramfs-tools" "$rootfs/usr/sbin"
	: >"$rootfs/etc/initramfs-tools/modules"
	# Fake update-initramfs so no real chroot/mount happens; ext4 must not even
	# reach it (built-in), f2fs must add itself to the module list first.
	printf '#!/bin/sh\nexit 0\n' >"$rootfs/usr/sbin/update-initramfs"; chmod +x "$rootfs/usr/sbin/update-initramfs"

	run install_update_initramfs "$rootfs" ext4
	[ "$status" -eq 0 ]
	[ ! -s "$rootfs/etc/initramfs-tools/modules" ]   # ext4 added nothing
}

@test "update_initramfs: a module fs (f2fs) is added to the module list" {
	rootfs="$TMP/rootfs-mod"; mkdir -p "$rootfs/etc/initramfs-tools" "$rootfs/usr/sbin"
	: >"$rootfs/etc/initramfs-tools/modules"
	printf '#!/bin/sh\nexit 0\n' >"$rootfs/usr/sbin/update-initramfs"; chmod +x "$rootfs/usr/sbin/update-initramfs"
	# f2fs is a module root fs: it must be added to the initramfs module list.
	# That add happens before the chroot step, which may fail unprivileged on
	# the mount --bind, so assert on the module list rather than the exit status.
	install_update_initramfs "$rootfs" f2fs || true
	grep -qxF f2fs "$rootfs/etc/initramfs-tools/modules"
}

@test "update_initramfs: a failed run is fatal, not silently swallowed (build report)" {
	# Previously this always returned 0 even when the chroot update-initramfs
	# run failed - a btrfs/f2fs install "succeeded" then never actually booted
	# (dropped to an (initramfs) shell: "mount ... failed: Invalid argument",
	# the module missing from the initrd that was really booted). Whether it's
	# this fake script failing or chroot itself refusing unprivileged, either
	# way the function must report failure.
	rootfs="$TMP/rootfs-fail"; mkdir -p "$rootfs/etc/initramfs-tools" "$rootfs/usr/sbin"
	: >"$rootfs/etc/initramfs-tools/modules"
	printf '#!/bin/sh\nexit 1\n' >"$rootfs/usr/sbin/update-initramfs"; chmod +x "$rootfs/usr/sbin/update-initramfs"
	run install_update_initramfs "$rootfs" btrfs
	[ "$status" -ne 0 ]
}

@test "fs kernel support: ext4 always supported; a bogus fs is not" {
	run install_fs_kernel_supported ext4
	[ "$status" -eq 0 ]
	run install_fs_kernel_supported notafs_zzz
	[ "$status" -ne 0 ]
}

@test "bootloader available: grub modes depend on grub-install presence" {
	if command -v grub-install >/dev/null 2>&1; then
		run install_bootloader_available bios; [ "$status" -eq 0 ]
		run install_bootloader_available uefi; [ "$status" -eq 0 ]
	else
		run install_bootloader_available bios; [ "$status" -ne 0 ]
	fi
}

# --- sd mode: map current /boot into the target (mount + bind) ---------------

@test "map current boot: dedicated /boot partition mounts straight at /boot" {
	findmnt() { case "${@: -1}" in /boot) case "$*" in *SOURCE*) echo /dev/mmcblk1p1 ;; *FSTYPE*) echo vfat ;; *FSROOT*) echo / ;; esac ;; esac; }
	install_uuid() { echo "UUID=bootpart"; }
	f="$TMP/fstab"; : >"$f"; mp="$TMP/target"; mkdir -p "$mp"
	run install_map_current_boot "$f" "$mp"
	[ "$status" -eq 0 ]
	grep -qE '^UUID=bootpart	/boot	vfat	defaults,nofail' "$f"
	# straight mount, no bind indirection
	! grep -qE 'boot-media|subvol=' "$f"
}

@test "map current boot: dedicated btrfs /boot subvolume mounts that subvolume at /boot" {
	# Like findmnt: a subvolume gets a [/@boot] suffix unless --nofsroot is given.
	findmnt() {
		case "${@: -1}" in
			/boot) case "$*" in
				*--nofsroot*) echo /dev/mmcblk0p1 ;;
				*SOURCE*) echo '/dev/mmcblk0p1[/@boot]' ;;
				*FSTYPE*) echo btrfs ;;
				*FSROOT*) echo /@boot ;;
				*OPTIONS*) echo rw,relatime,subvolid=257,subvol=/@boot ;;
			esac ;;
		esac
	}
	# Like blkid: only the bare device resolves.
	install_uuid() { [ "$1" = /dev/mmcblk0p1 ] && echo "UUID=bootpart"; }
	install_btrfs_default_id() { [ "$1" = /boot ] && echo 5; }
	f="$TMP/fstab"; : >"$f"; mp="$TMP/target"; mkdir -p "$mp"
	run install_map_current_boot "$f" "$mp"
	[ "$status" -eq 0 ]
	grep -qE '^UUID=bootpart	/boot	btrfs	defaults,nofail,subvol=/@boot	0	2$' "$f"
	! grep -q 'boot-media' "$f"
}

@test "map current boot: dedicated btrfs /boot in the default subvolume mounts without subvol=" {
	findmnt() { case "${@: -1}" in /boot) case "$*" in *SOURCE*) echo /dev/mmcblk0p1 ;; *FSTYPE*) echo btrfs ;; *FSROOT*) echo /@boot ;; *OPTIONS*) echo rw,relatime,subvolid=257,subvol=/@boot ;; esac ;; esac; }
	install_uuid() { echo "UUID=bootpart"; }
	install_btrfs_default_id() { [ "$1" = /boot ] && echo 257; }
	f="$TMP/fstab"; : >"$f"; mp="$TMP/target"; mkdir -p "$mp"
	run install_map_current_boot "$f" "$mp"
	[ "$status" -eq 0 ]
	grep -qE '^UUID=bootpart	/boot	btrfs	defaults,nofail	0	2$' "$f"
}

@test "map current boot: /boot dir on root partition uses mount + bind" {
	findmnt() { case "${@: -1}" in /boot) return 1 ;; /) case "$*" in *SOURCE*) echo /dev/mmcblk1p1 ;; *FSTYPE*) echo ext4 ;; *FSROOT*) echo / ;; esac ;; esac; }
	install_uuid() { [ "$1" = /dev/mmcblk1p1 ] && echo "UUID=rootpart"; }
	f="$TMP/fstab"; : >"$f"; mp="$TMP/target"; mkdir -p "$mp"
	run install_map_current_boot "$f" "$mp"
	[ "$status" -eq 0 ]
	grep -qE '^UUID=rootpart	/media/boot-media	ext4	defaults,nofail	0	2$' "$f"
	grep -qE '^/media/boot-media/boot	/boot	none	bind,nofail' "$f"
	[ -d "$mp/media/boot-media" ]
	! grep -q 'subvol=' "$f"
}

@test "map current boot: btrfs root in subvolume @ (Turris medkit) mounts @ and binds its /boot" {
	# Like findmnt: a subvolume gets a [/@] suffix unless --nofsroot is given.
	findmnt() {
		case "${@: -1}" in
			/boot) return 1 ;;
			/) case "$*" in
				*--nofsroot*) echo /dev/mmcblk0p1 ;;
				*SOURCE*) echo '/dev/mmcblk0p1[/@]' ;;
				*FSTYPE*) echo btrfs ;;
				*FSROOT*) echo /@ ;;
				*OPTIONS*) echo rw,relatime,subvolid=256,subvol=/@ ;;
			esac ;;
		esac
	}
	# Like blkid: only the bare device resolves.
	install_uuid() { [ "$1" = /dev/mmcblk0p1 ] && echo "UUID=medkit"; }
	# The rescue system leaves the top level as the default.
	install_btrfs_default_id() { [ "$1" = / ] && echo 5; }
	f="$TMP/fstab"; : >"$f"; mp="$TMP/target"; mkdir -p "$mp"
	run install_map_current_boot "$f" "$mp"
	[ "$status" -eq 0 ]
	grep -qE '^UUID=medkit	/media/boot-media	btrfs	defaults,nofail,subvol=/@	0	2$' "$f"
	grep -qE '^/media/boot-media/boot	/boot	none	bind,nofail' "$f"
	[ -d "$mp/media/boot-media" ]
}

@test "map current boot: btrfs root in the default subvolume mounts without subvol=" {
	findmnt() { case "${@: -1}" in /boot) return 1 ;; /) case "$*" in *SOURCE*) echo /dev/mmcblk0p1 ;; *FSTYPE*) echo btrfs ;; *FSROOT*) echo /@ ;; *OPTIONS*) echo rw,relatime,subvolid=256,subvol=/@ ;; esac ;; esac; }
	install_uuid() { echo "UUID=rootpart"; }
	install_btrfs_default_id() { [ "$1" = / ] && echo 256; }
	f="$TMP/fstab"; : >"$f"; mp="$TMP/target"; mkdir -p "$mp"
	run install_map_current_boot "$f" "$mp"
	[ "$status" -eq 0 ]
	grep -qE '^UUID=rootpart	/media/boot-media	btrfs	defaults,nofail	0	2$' "$f"
}

@test "map current boot: btrfs root without btrfs-progs keeps subvol=" {
	findmnt() { case "${@: -1}" in /boot) return 1 ;; /) case "$*" in *SOURCE*) echo /dev/mmcblk0p1 ;; *FSTYPE*) echo btrfs ;; *FSROOT*) echo /@ ;; *OPTIONS*) echo rw,relatime,subvolid=256,subvol=/@ ;; esac ;; esac; }
	install_uuid() { echo "UUID=rootpart"; }
	install_btrfs_default_id() { return 1; }
	f="$TMP/fstab"; : >"$f"; mp="$TMP/target"; mkdir -p "$mp"
	run install_map_current_boot "$f" "$mp"
	[ "$status" -eq 0 ]
	grep -qE '^UUID=rootpart	/media/boot-media	btrfs	defaults,nofail,subvol=/@	0	2$' "$f"
}

@test "map current boot: btrfs root at the top level mounts subvol=/, not the default subvolume" {
	findmnt() { case "${@: -1}" in /boot) return 1 ;; /) case "$*" in *SOURCE*) echo /dev/sda2 ;; *FSTYPE*) echo btrfs ;; *FSROOT*) echo / ;; *OPTIONS*) echo rw,relatime,subvolid=5,subvol=/ ;; esac ;; esac; }
	install_uuid() { [ "$1" = /dev/sda2 ] && echo "UUID=rootpart"; }
	install_btrfs_default_id() { echo 256; }
	f="$TMP/fstab"; : >"$f"; mp="$TMP/target"; mkdir -p "$mp"
	run install_map_current_boot "$f" "$mp"
	[ "$status" -eq 0 ]
	grep -qE '^UUID=rootpart	/media/boot-media	btrfs	defaults,nofail,subvol=/	0	2$' "$f"
}

@test "map current boot: btrfs root at the top level, the default, mounts without subvol=" {
	findmnt() { case "${@: -1}" in /boot) return 1 ;; /) case "$*" in *SOURCE*) echo /dev/sda2 ;; *FSTYPE*) echo btrfs ;; *FSROOT*) echo / ;; *OPTIONS*) echo rw,relatime,subvolid=5,subvol=/ ;; esac ;; esac; }
	install_uuid() { [ "$1" = /dev/sda2 ] && echo "UUID=rootpart"; }
	install_btrfs_default_id() { echo 5; }
	f="$TMP/fstab"; : >"$f"; mp="$TMP/target"; mkdir -p "$mp"
	run install_map_current_boot "$f" "$mp"
	[ "$status" -eq 0 ]
	grep -qE '^UUID=rootpart	/media/boot-media	btrfs	defaults,nofail	0	2$' "$f"
}

@test "btrfs default id: reads the ID that btrfs subvolume get-default prints" {
	btrfs() { [ "$*" = "subvolume get-default /" ] && echo "$printed"; }
	local printed
	printed='ID 5 (FS_TREE)'; run install_btrfs_default_id /; [ "$status" -eq 0 ]; [ "$output" = 5 ]
	printed='ID 256 gen 9 top level 5 path @'; run install_btrfs_default_id /; [ "$status" -eq 0 ]; [ "$output" = 256 ]
	printed='ERROR: not a btrfs filesystem'; run install_btrfs_default_id /; [ "$status" -ne 0 ]
	btrfs() { return 1; }
	run install_btrfs_default_id /; [ "$status" -ne 0 ]
}

@test "map current boot: refuses a btrfs root without FSROOT rather than mount the default subvolume" {
	findmnt() { case "${@: -1}" in /boot) return 1 ;; /) case "$*" in *SOURCE*) echo /dev/sda2 ;; *FSTYPE*) echo btrfs ;; esac ;; esac; }
	install_uuid() { [ "$1" = /dev/sda2 ] && echo "UUID=rootpart"; }
	f="$TMP/fstab"; : >"$f"; mp="$TMP/target"; mkdir -p "$mp"
	run install_map_current_boot "$f" "$mp"
	[ "$status" -eq "$INSTALL_EX_BOOTCFG" ]
	[ ! -s "$f" ]
	[ ! -d "$mp/media/boot-media" ]
}

@test "map current boot: refuses a btrfs subvolume name that fstab cannot hold" {
	# findmnt keeps spaces and commas, and prints control chars as \xNN.
	findmnt() { case "${@: -1}" in /boot) return 1 ;; /) case "$*" in *SOURCE*) echo /dev/mmcblk0p1 ;; *FSTYPE*) echo btrfs ;; *FSROOT*) echo "$sv" ;; esac ;; esac; }
	install_uuid() { echo "UUID=medkit"; }
	local sv
	for sv in '/my sub' '/a,b' '/t\x09ab' '/q"x' '/b\040z'; do
		f="$TMP/fstab"; : >"$f"; mp="$TMP/target"; mkdir -p "$mp"
		run install_map_current_boot "$f" "$mp"
		[ "$status" -eq "$INSTALL_EX_BOOTCFG" ]
		[ ! -s "$f" ]
		[ ! -d "$mp/media/boot-media" ]
	done
}

@test "map current boot: refuses a dedicated btrfs /boot subvolume name that fstab cannot hold" {
	findmnt() { case "${@: -1}" in /boot) case "$*" in *SOURCE*) echo /dev/mmcblk0p1 ;; *FSTYPE*) echo btrfs ;; *FSROOT*) echo '/@boot x' ;; *OPTIONS*) echo 'rw,subvol=/@boot x' ;; esac ;; esac; }
	install_uuid() { echo "UUID=bootpart"; }
	f="$TMP/fstab"; : >"$f"; mp="$TMP/target"; mkdir -p "$mp"
	run install_map_current_boot "$f" "$mp"
	[ "$status" -eq "$INSTALL_EX_BOOTCFG" ]
	[ ! -s "$f" ]
}

@test "map current boot: refuses a /boot that an earlier sd install bound from the old root" {
	# ext4: findmnt shows the bound directory as FSROOT.
	findmnt() { case "${@: -1}" in /boot) case "$*" in *SOURCE*) echo /dev/mmcblk0p1 ;; *FSTYPE*) echo ext4 ;; *FSROOT*) echo /boot ;; *OPTIONS*) echo rw,relatime ;; esac ;; esac; }
	install_uuid() { echo "UUID=oldroot"; }
	f="$TMP/fstab"; : >"$f"; mp="$TMP/target"; mkdir -p "$mp"
	run install_map_current_boot "$f" "$mp"
	[ "$status" -eq "$INSTALL_EX_BOOTCFG" ]
	[ ! -s "$f" ]
}

@test "map current boot: refuses a /boot bound from a directory in a btrfs subvolume" {
	# subvol= names the subvolume @, FSROOT the directory /@/boot in it.
	findmnt() { case "${@: -1}" in /boot) case "$*" in *SOURCE*) echo /dev/mmcblk0p1 ;; *FSTYPE*) echo btrfs ;; *FSROOT*) echo /@/boot ;; *OPTIONS*) echo rw,relatime,subvolid=256,subvol=/@ ;; esac ;; esac; }
	install_uuid() { echo "UUID=oldroot"; }
	f="$TMP/fstab"; : >"$f"; mp="$TMP/target"; mkdir -p "$mp"
	run install_map_current_boot "$f" "$mp"
	[ "$status" -eq "$INSTALL_EX_BOOTCFG" ]
	[ ! -s "$f" ]
}

# --- Raspberry Pi-style boot (native firmware, static cmdline.txt) -----------

@test "boot firmware dir: separately-mounted /boot/firmware wins" {
	findmnt() { [ "$3" = /boot/firmware ]; }
	[ "$(install_boot_firmware_dir)" = /boot/firmware ]
}

@test "boot firmware dir: falls back to /boot when not separately mounted" {
	findmnt() { return 1; }
	[ "$(install_boot_firmware_dir)" = /boot ]
}

@test "rpi style boot: true when config.txt + cmdline.txt are both present" {
	d="$TMP/fw"; mkdir -p "$d"; : >"$d/config.txt"; : >"$d/cmdline.txt"
	install_boot_firmware_dir() { echo "$d"; }
	run install_rpi_style_boot
	[ "$status" -eq 0 ]
}

@test "rpi style boot: false when only one of the two files exists (u-boot board)" {
	d="$TMP/fw"; mkdir -p "$d"; : >"$d/config.txt"
	install_boot_firmware_dir() { echo "$d"; }
	run install_rpi_style_boot
	[ "$status" -ne 0 ]
}

@test "rewrite rpi cmdline: replaces root= (LABEL/UUID/PARTUUID), leaves the rest" {
	f="$TMP/cmdline.txt"
	printf 'console=serial0,115200 root=LABEL=armbi_root rootfstype=ext4 rootwait\n' >"$f"
	run install_rewrite_rpi_cmdline "$f" "UUID=1234-5678"
	[ "$status" -eq 0 ]
	grep -q 'root=UUID=1234-5678' "$f"
	grep -q 'console=serial0,115200' "$f"
	grep -q 'rootfstype=ext4 rootwait' "$f"
	# no leftover LABEL=
	! grep -q 'armbi_root' "$f"
}

@test "rewrite rpi cmdline: given a fs, also replaces a stale rootfstype=" {
	# initramfs-tools mounts root with `mount -t "$ROOTFSTYPE"` whenever
	# rootfstype= is set to anything but empty/auto - a stale rootfstype=ext4
	# on a btrfs/f2fs root fails that mount with "Invalid argument" even once
	# root= is correct and the module is present in the initrd (build report).
	f="$TMP/cmdline.txt"
	printf 'console=serial0,115200 root=LABEL=armbi_root rootfstype=ext4 rootwait\n' >"$f"
	run install_rewrite_rpi_cmdline "$f" "UUID=1234-5678" btrfs
	[ "$status" -eq 0 ]
	grep -q 'root=UUID=1234-5678' "$f"
	grep -q 'rootfstype=btrfs' "$f"
	! grep -q 'rootfstype=ext4' "$f"
}

@test "rewrite rpi cmdline: given a fs, appends rootfstype= when absent" {
	f="$TMP/cmdline.txt"
	printf 'console=serial0,115200 root=LABEL=armbi_root rootwait\n' >"$f"
	run install_rewrite_rpi_cmdline "$f" "UUID=1234-5678" f2fs
	[ "$status" -eq 0 ]
	grep -q 'rootfstype=f2fs' "$f"
}

@test "rewrite rpi cmdline: no fs argument leaves rootfstype= untouched" {
	f="$TMP/cmdline.txt"
	printf 'console=serial0,115200 root=LABEL=armbi_root rootfstype=ext4 rootwait\n' >"$f"
	run install_rewrite_rpi_cmdline "$f" "UUID=1234-5678"
	[ "$status" -eq 0 ]
	grep -q 'rootfstype=ext4' "$f"
}

@test "rewrite rpi cmdline: missing file returns bootcfg error" {
	run install_rewrite_rpi_cmdline "$TMP/nope-cmdline.txt" "UUID=x"
	[ "$status" -eq 71 ]
}

@test "rewrite rpi cmdline: no root= in file returns bootcfg error" {
	f="$TMP/cmdline.txt"; printf 'console=serial0,115200 rootwait\n' >"$f"
	run install_rewrite_rpi_cmdline "$f" "UUID=x"
	[ "$status" -eq 71 ]
}

# --- grub-install command line -----------------------------------------------

# Stubs for install_grub_install: chroot records the command it would run.
_grub_stubs() {
	mountpoint() { return 0; }
	mount() { :; }
	umount() { :; }
	install_enable_os_prober() { :; }
	install_setup_grub_firstboot() { :; }
	uname() { echo x86_64; }
	chroot() {
		if [[ "$2" == grub-install && "$3" == --help ]]; then
			echo "$GRUB_HELP"
		elif [[ "$4" == grub-install* ]]; then
			echo "$4" >"$TMP/grub_cmd"
		fi
	}
}

@test "grub: dual-boot keeps the EFI fallback where grub-install can (Ubuntu)" {
	_grub_stubs
	GRUB_HELP="      --no-extra-removable   Do not install bootloader code to the removable"
	install_grub_install "$TMP" dualboot
	[[ "$(cat "$TMP/grub_cmd")" == *" --no-extra-removable"* ]]
	[[ "$(cat "$TMP/grub_cmd")" != *" --removable"* ]]
}

@test "grub: dual-boot without the option (Debian) adds nothing" {
	_grub_stubs
	GRUB_HELP="      --removable            the installation device is removable."
	install_grub_install "$TMP" dualboot
	[[ "$(cat "$TMP/grub_cmd")" != *"removable"* ]]
}

@test "grub: a sole-OS install writes the EFI fallback" {
	_grub_stubs
	GRUB_HELP="      --no-extra-removable   Do not install bootloader code to the removable"
	install_grub_install "$TMP" solo
	[[ "$(cat "$TMP/grub_cmd")" == *" --removable"* ]]
	[[ "$(cat "$TMP/grub_cmd")" != *"--no-extra-removable"* ]]
}

@test "fstab swap files: swap files carry over, swap devices and comments do not" {
	local f="$BATS_TEST_TMPDIR/fstab"
	printf '%s\n' "UUID=1 / ext4 defaults 0 1" "/var/swap none swap sw 0 0" "UUID=2 none swap sw 0 0" \
		"/dev/mapper/vg-swap none swap sw 0 0" "LABEL=sw none swap sw 0 0" "#/swap2 none swap sw 0 0" >"$f"
	run install_fstab_swapfiles "$f"
	[ "$status" -eq 0 ]
	[ "$output" = "/var/swap none swap sw 0 0" ]
	run install_fstab_swapfiles "$BATS_TEST_TMPDIR/none"
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}
