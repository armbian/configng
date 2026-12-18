#!/usr/bin/env bats
#
# Integration tests for the side-effecting engine primitives against a real
# (loop-backed) block device: partitioning, mkfs and fstab generation. These
# need root + losetup, so they run under sudo in CI and skip locally otherwise.
#
# They exercise the exact chain the installer uses, minus the rootfs rsync and
# bootloader write, and assert with sfdisk/blkid/lsblk that the on-disk result
# matches the plan - proving the GPT/MBR/flag/blocksize fixes end to end.

setup() {
	declare -A module_options
	source "${BATS_TEST_DIRNAME}/../../tools/modules/functions/module_install_engine.sh"
	INSTALL_LOG=/dev/null

	if [[ "$(id -u)" -ne 0 ]]; then skip "needs root for losetup"; fi
	command -v losetup >/dev/null || skip "losetup not available"
	command -v parted  >/dev/null || skip "parted not available"
	command -v sfdisk  >/dev/null || skip "sfdisk not available"

	IMG="$BATS_TEST_TMPDIR/disk.img"
	truncate -s 8G "$IMG"
	LOOP="$(losetup -f --show -P "$IMG")"
}

teardown() {
	local d
	# A failed crypt test can leave its mapping open, which keeps the loop busy.
	mountpoint -q "$BATS_TEST_TMPDIR/top" 2>/dev/null && umount "$BATS_TEST_TMPDIR/top"
	[[ -n "${INSTALL_CRYPT_OPEN:-}" && -e "/dev/mapper/$INSTALL_CRYPT_OPEN" ]] && cryptsetup close "$INSTALL_CRYPT_OPEN"
	[[ -n "${BATS_IMAGE_MAP:-}" && -e "/dev/mapper/$BATS_IMAGE_MAP" ]] && cryptsetup close "$BATS_IMAGE_MAP"
	mountpoint -q "$BATS_TEST_TMPDIR/imgtop" 2>/dev/null && umount "$BATS_TEST_TMPDIR/imgtop"
	# Unmount first, or losetup -d leaves a busy loop.
	for d in nr/boot nr/media/boot-media cur/boot old cur top; do
		mountpoint -q "$BATS_TEST_TMPDIR/$d" 2>/dev/null && umount "$BATS_TEST_TMPDIR/$d"
	done
	mountpoint -q "$BATS_TEST_TMPDIR/stick" 2>/dev/null && umount "$BATS_TEST_TMPDIR/stick"
	[[ -n "${BATS_STICK:-}" ]] && losetup -d "$BATS_STICK" 2>/dev/null
	[[ -n "${LOOP:-}" ]] && losetup -d "$LOOP" 2>/dev/null || true
}

# Partition-table assertions read `sfdisk -d`, which opens the disk read-only.
# parted opens it read-write even for `print`, and closing that handle makes udev
# re-probe the disk; `[ -b ]` node checks right after a parted call flaked on that.
_ptable() { sfdisk -d "$LOOP" 2>/dev/null; }

@test "loopback: uefi plan yields GPT with an ESP-flagged first partition" {
	local plan; plan="$(install_plan_layout uefi ext4 1 $((8*1024*1024*1024)) 512 0)"
	run install_apply_partitions "$LOOP" "$plan"
	[ "$status" -eq 0 ]
	# Label type and the ESP partition type GUID, straight from the on-disk table.
	grep -q '^label: gpt' <<<"$(_ptable)"
	grep -q "^${LOOP}p1 : .*type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B" <<<"$(_ptable)"
	# Two partition nodes exist.
	[ -b "${LOOP}p1" ]
	[ -b "${LOOP}p2" ]
}

@test "loopback: emmc plan keeps the Rockchip reserved window, clears the loaders" {
	# Sectors 7168-16383 hold vendor storage (MACs, serial) and secure storage
	# (HDCP/DRM keys), provisioned per unit and never recreated. The loader areas
	# either side of them must still be cleared. Markers sit on both edges so an
	# off-by-one cannot pass.
	printf 'IDB'   | dd of="$LOOP" bs=512 seek=64    conv=notrunc status=none
	printf 'LDR0'  | dd of="$LOOP" bs=512 seek=7167  conv=notrunc status=none
	printf 'DVKR'  | dd of="$LOOP" bs=512 seek=7168  conv=notrunc status=none
	printf 'SSKR'  | dd of="$LOOP" bs=512 seek=8192  conv=notrunc status=none
	printf 'RVEN'  | dd of="$LOOP" bs=512 seek=16383 conv=notrunc status=none
	printf 'UBOOT' | dd of="$LOOP" bs=512 seek=16384 conv=notrunc status=none
	printf 'TAIL'  | dd of="$LOOP" bs=512 seek=20479 conv=notrunc status=none
	printf 'NEXT'  | dd of="$LOOP" bs=512 seek=20480 conv=notrunc status=none

	local plan; plan="$(install_plan_layout emmc ext4 0 $((8*1024*1024*1024)) 512 0)"
	run install_apply_partitions "$LOOP" "$plan"
	[ "$status" -eq 0 ]
	[ -b "${LOOP}p1" ]

	# preserved: the window, both edges included
	[ "$(dd if="$LOOP" bs=1 skip=$((7168*512))  count=4 status=none)" = "DVKR" ]
	[ "$(dd if="$LOOP" bs=1 skip=$((8192*512))  count=4 status=none)" = "SSKR" ]
	[ "$(dd if="$LOOP" bs=1 skip=$((16383*512)) count=4 status=none)" = "RVEN" ]
	# cleared: the loader areas, up to the last sector the old wipe reached
	[ -z "$(dd if="$LOOP" bs=1 skip=$((64*512))    count=3 status=none | tr -d '\0')" ]
	[ -z "$(dd if="$LOOP" bs=1 skip=$((7167*512))  count=4 status=none | tr -d '\0')" ]
	[ -z "$(dd if="$LOOP" bs=1 skip=$((16384*512)) count=5 status=none | tr -d '\0')" ]
	[ -z "$(dd if="$LOOP" bs=1 skip=$((20479*512)) count=4 status=none | tr -d '\0')" ]
	# untouched: beyond the wiped region
	[ "$(dd if="$LOOP" bs=1 skip=$((20480*512)) count=4 status=none)" = "NEXT" ]
}

@test "loopback: without the Rockchip tags the full 10MiB is still cleared" {
	# No DVKR/SSKR present, so this must behave exactly as before the reserved
	# window existed - nothing in the first 10MiB survives.
	printf 'AAAA' | dd of="$LOOP" bs=512 seek=7168  conv=notrunc status=none
	printf 'BBBB' | dd of="$LOOP" bs=512 seek=8192  conv=notrunc status=none
	printf 'CCCC' | dd of="$LOOP" bs=512 seek=12000 conv=notrunc status=none
	printf 'NEXT' | dd of="$LOOP" bs=512 seek=20480 conv=notrunc status=none

	local plan; plan="$(install_plan_layout emmc ext4 0 $((8*1024*1024*1024)) 512 0)"
	run install_apply_partitions "$LOOP" "$plan"
	[ "$status" -eq 0 ]

	[ -z "$(dd if="$LOOP" bs=1 skip=$((7168*512))  count=4 status=none | tr -d '\0')" ]
	[ -z "$(dd if="$LOOP" bs=1 skip=$((8192*512))  count=4 status=none | tr -d '\0')" ]
	[ -z "$(dd if="$LOOP" bs=1 skip=$((12000*512)) count=4 status=none | tr -d '\0')" ]
	[ "$(dd if="$LOOP" bs=1 skip=$((20480*512)) count=4 status=none)" = "NEXT" ]
}

@test "loopback: either Rockchip tag alone keeps the reserved window" {
	# The gate is an OR, so each tag must work on its own. A marker inside the
	# window that is not itself a tag shows the whole range survived.
	for tag_sector in "DVKR 7168" "SSKR 8192"; do
		set -- $tag_sector
		dd if=/dev/zero of="$LOOP" bs=1M count=10 conv=notrunc status=none
		printf '%s' "$1" | dd of="$LOOP" bs=512 seek="$2"  conv=notrunc status=none
		printf 'MARK'    | dd of="$LOOP" bs=512 seek=12000 conv=notrunc status=none

		local plan; plan="$(install_plan_layout emmc ext4 0 $((8*1024*1024*1024)) 512 0)"
		run install_apply_partitions "$LOOP" "$plan"
		[ "$status" -eq 0 ]
		[ "$(dd if="$LOOP" bs=1 skip=$((12000*512)) count=4 status=none)" = "MARK" ]
	done
}

@test "loopback: emmc ext4 plan yields a single MBR boot-flagged partition" {
	local plan; plan="$(install_plan_layout emmc ext4 0 $((8*1024*1024*1024)) 512 0)"
	run install_apply_partitions "$LOOP" "$plan"
	[ "$status" -eq 0 ]
	grep -q '^label: dos' <<<"$(_ptable)"
	grep -q "^${LOOP}p1 : .*bootable" <<<"$(_ptable)"
	[ -b "${LOOP}p1" ]
	[ ! -b "${LOOP}p2" ]
	# p1 must start at 16MiB (sector 32768) so it clears the on-device u-boot region
	# (idbloader@32KiB + u-boot.itb@8MiB); starting at 1MiB corrupts boot.
	grep -qE "^${LOOP}p1 : start= *32768," <<<"$(_ptable)"
}

@test "loopback: emmc-boot plan yields /boot + /emmc_storage, p1 at 16MiB" {
	local plan; plan="$(install_plan_layout emmc-boot ext4 0 $((8*1024*1024*1024)) 512 0 gpt)"
	run install_apply_partitions "$LOOP" "$plan"
	[ "$status" -eq 0 ]
	[[ "$output" == *"boot ${LOOP}p1"* ]]
	[[ "$output" == *"storage ${LOOP}p2"* ]]
	[ -b "${LOOP}p1" ]
	[ -b "${LOOP}p2" ]
	# boot partition clears the u-boot region (starts at sector 32768 = 16MiB) and is
	# 512MiB (1048576 sectors); storage fills the rest
	grep -qE "^${LOOP}p1 : start= *32768, size= *1048576," <<<"$(_ptable)"
}

@test "loopback: ufs plan on 4KiB sectors keeps u-boot.itb at 8MiB out of the rootfs" {
	# UFS LUNs use 4KiB logical blocks and write_uboot_platform_ufs puts u-boot.itb
	# at 8MiB of the same general LUN. A 1MiB start put it in the ext4 inode tables.
	losetup -d "$LOOP"
	LOOP="$(losetup -f --show -P -b 4096 "$IMG")"
	local plan; plan="$(install_plan_layout ufs ext4 0 $((8*1024*1024*1024)) 4096 0)"
	run install_apply_partitions "$LOOP" "$plan"
	[ "$status" -eq 0 ]
	[ -b "${LOOP}p1" ]
	# 16MiB in 4KiB sectors
	grep -qE "^${LOOP}p1 : start= *4096," <<<"$(_ptable)"
	# mkfs with eager inode table init zeroes every metadata block of p1; the
	# bootloader marker must survive it
	printf 'UBOOT' | dd of="$LOOP" bs=4096 seek=2048 conv=notrunc status=none
	mkfs.ext4 -qF -E lazy_itable_init=0 "${LOOP}p1"
	[ "$(dd if="$LOOP" bs=4096 skip=2048 count=1 status=none | head -c 5)" = "UBOOT" ]
}

@test "loopback: apply_partitions echoes role->device for each partition" {
	local plan; plan="$(install_plan_layout uefi ext4 1 $((8*1024*1024*1024)) 512 0)"
	run install_apply_partitions "$LOOP" "$plan"
	[[ "$output" == *"esp ${LOOP}p1"* ]]
	[[ "$output" == *"root ${LOOP}p2"* ]]
}

@test "loopback: make_filesystems creates the requested filesystems with UUIDs" {
	local plan map; plan="$(install_plan_layout uefi ext4 1 $((8*1024*1024*1024)) 512 0)"
	install_apply_partitions "$LOOP" "$plan" >/dev/null
	# Explicit fs map: esp->vfat, root->ext4 (real newline between rows).
	map="esp ${LOOP}p1 vfat
root ${LOOP}p2 ext4"
	run install_make_filesystems "$map"
	[ "$status" -eq 0 ]
	[ "$(blkid -s TYPE -o value "${LOOP}p1")" = "vfat" ]
	[ "$(blkid -s TYPE -o value "${LOOP}p2")" = "ext4" ]
	# A generated fstab from these real UUIDs must verify.
	local ru; ru="$(install_uuid "${LOOP}p2")"
	local fstab="$BATS_TEST_TMPDIR/fstab"
	install_gen_fstab "$ru" ext4 >"$fstab"
	run install_verify_fstab "$fstab"
	[ "$status" -eq 0 ]
}

@test "loopback: make_filesystems gives a btrfs root the default subvolume @ that fstab names" {
	command -v mkfs.btrfs >/dev/null || skip "btrfs-progs not available"
	install_fs_kernel_supported btrfs || skip "kernel has no btrfs"
	run install_make_filesystems "root $LOOP btrfs"
	[ "$status" -eq 0 ]
	local top="$BATS_TEST_TMPDIR/top" opts
	mkdir -p "$top"
	# A plain mount, as the installer does before the rsync, gives @.
	mount "$LOOP" "$top"
	[ "$(findmnt -no FSROOT "$top")" = /@ ]
	umount "$top"
	# So does the root line of the generated fstab.
	opts="$(install_gen_fstab UUID=x btrfs | awk '$2 == "/" {print $4}')"
	mount -o "$opts" "$LOOP" "$top"
	[ "$(findmnt -no FSROOT "$top")" = /@ ]
}

@test "loopback: bios msdos plan yields a single boot-flagged partition" {
	local plan; plan="$(install_plan_layout bios ext4 0 $((8*1024*1024*1024)) 512 0)"
	run install_apply_partitions "$LOOP" "$plan"
	[ "$status" -eq 0 ]
	grep -q '^label: dos' <<<"$(_ptable)"
	grep -q "^${LOOP}p1 : .*bootable" <<<"$(_ptable)"
	[ -b "${LOOP}p1" ]
	[ ! -b "${LOOP}p2" ]
}

@test "loopback: bios gpt plan yields a bios_grub-flagged partition + root" {
	# Force GPT via a >2TiB capacity in the plan (applied to the small loop dev).
	local plan; plan="$(install_plan_layout bios ext4 0 $((3*1024*1024*1024*1024)) 512 0)"
	[[ "$plan" == *"table=gpt"* ]]
	run install_apply_partitions "$LOOP" "$plan"
	[ "$status" -eq 0 ]
	grep -q "^${LOOP}p1 : .*type=21686148-6449-6E6F-744E-656564454649" <<<"$(_ptable)"
	[[ "$output" == *"biosboot ${LOOP}p1"* ]]
	[[ "$output" == *"root ${LOOP}p2"* ]]
}

@test "loopback: >2TiB capacity forces GPT even in a non-uefi plan (build#9794)" {
	# We cannot allocate 2TiB, but the planner decision is capacity-driven, so
	# feed the large capacity to the plan and apply it to the small loop dev.
	local plan; plan="$(install_plan_layout sd ext4 0 $((3*1024*1024*1024*1024)) 512 0)"
	[[ "$plan" == *"table=gpt"* ]]
	run install_apply_partitions "$LOOP" "$plan"
	[ "$status" -eq 0 ]
	grep -q '^label: gpt' <<<"$(_ptable)"
}

# sd scenario with a failing /boot mapping. Only the [ -b ] checks need the loop
# device: every disk-touching step is stubbed.
_sd_scenario_map_fails() {
	install_sd_capable() { return 0; }
	install_check_fs_tools() { return 0; }
	install_fs_kernel_supported() { return 0; }
	install_source_table_type() { echo msdos; }
	install_apply_partitions() { echo "root $LOOP"; }
	install_make_filesystems() { return 0; }
	mktemp() { mkdir -p "$BATS_TEST_TMPDIR/mp"; echo "$BATS_TEST_TMPDIR/mp"; }
	mount() { return 0; }
	umount() { return 0; }
	install_transfer_rootfs() { mkdir -p "$1/etc"; }
	install_uuid() { echo UUID=new; }
	install_map_current_boot() { return 1; }
	: >"$BATS_TEST_TMPDIR/exclude.txt"
	run install_run_scenario sd "$LOOP" ext4 "$BATS_TEST_TMPDIR/exclude.txt"
}

@test "loopback: sd scenario leaves the current boot env alone when mapping /boot fails" {
	local env="$BATS_TEST_TMPDIR/armbianEnv.txt"
	printf 'rootdev=UUID=old\n' >"$env"
	install_rpi_style_boot() { return 1; }
	install_sd_env_file() { echo "$env"; }
	_sd_scenario_map_fails
	[ "$status" -eq "$INSTALL_EX_BOOTCFG" ]
	[ "$(cat "$env")" = "rootdev=UUID=old" ]
}

@test "loopback: sd scenario leaves the current cmdline.txt alone when mapping /boot fails" {
	local fw="$BATS_TEST_TMPDIR/fw"
	mkdir -p "$fw"; printf 'console=tty1 root=UUID=old rootwait\n' >"$fw/cmdline.txt"
	install_rpi_style_boot() { return 0; }
	install_boot_firmware_dir() { echo "$fw"; }
	_sd_scenario_map_fails
	[ "$status" -eq "$INSTALL_EX_BOOTCFG" ]
	[ "$(cat "$fw/cmdline.txt")" = "console=tty1 root=UUID=old rootwait" ]
}

# btrfs on $LOOP with subvolumes @, @boot and the default @decoy. Each tree,
# the top level too, has zImage and boot/zImage holding its name.
_btrfs_layout() {
	command -v mkfs.btrfs >/dev/null || skip "btrfs-progs not available"
	install_fs_kernel_supported btrfs || skip "kernel has no btrfs"
	local top="$BATS_TEST_TMPDIR/top" sv
	mkfs.btrfs -q -f "$LOOP"
	mkdir -p "$top"; mount "$LOOP" "$top"
	mkdir -p "$top/boot"; echo top >"$top/boot/zImage"
	for sv in @ @boot @decoy; do
		btrfs subvolume create "$top/$sv"
		mkdir -p "$top/$sv/boot"; echo "$sv" >"$top/$sv/zImage"; echo "$sv" >"$top/$sv/boot/zImage"
	done
	# A mount without subvol= now gives @decoy.
	btrfs subvolume set-default "$top/@decoy"
	umount "$top"
}

# Map /boot with real findmnt, btrfs and blkid, / and /boot redirected to $cur.
# Then mount the generated lines under $nr, as the new root would at boot.
_map_and_mount() {
	cur="$BATS_TEST_TMPDIR/cur" nr="$BATS_TEST_TMPDIR/nr" fstab="$BATS_TEST_TMPDIR/fstab"
	findmnt() { local t="${*: -1}"; case "$t" in /) t="$cur" ;; /boot) t="$cur/boot" ;; esac; command findmnt "${@:1:$#-1}" "$t"; }
	btrfs() { local t="${*: -1}"; case "$t" in /) t="$cur" ;; /boot) t="$cur/boot" ;; esac; command btrfs "${@:1:$#-1}" "$t"; }
	mkdir -p "$nr/boot"; : >"$fstab"
	run install_map_current_boot "$fstab" "$nr"
	[ "$status" -eq 0 ]
	install_verify_fstab "$fstab"
	# By device path, as loop devices may lack by-uuid links. Bind source under $nr.
	sed -i -e "s|^UUID=[^[:space:]]*|$LOOP|" -e "s|^/media/boot-media/boot|$nr&|" "$fstab"
	_mount_fstab
}

_mount_fstab() {
	local tgt
	while read -r _ tgt _; do
		mount --fstab "$fstab" --target-prefix "$nr" "$tgt"
	done <"$fstab"
}

# Options column of the generated line for <mount point>.
_opts() { awk -v t="$1" '$2 == t {print $4}' "$fstab"; }

@test "loopback: sd map of a btrfs root in @ mounts @, not the default subvolume" {
	_btrfs_layout
	mkdir -p "$BATS_TEST_TMPDIR/cur"; mount -o subvol=@ "$LOOP" "$BATS_TEST_TMPDIR/cur"
	_map_and_mount
	[ "$(_opts /media/boot-media)" = "defaults,nofail,subvol=/@" ]
	[ "$(cat "$nr/boot/zImage")" = "@" ]
}

@test "loopback: sd map of a btrfs root in the default subvolume follows a later set-default" {
	_btrfs_layout
	local top="$BATS_TEST_TMPDIR/top"
	mkdir -p "$BATS_TEST_TMPDIR/cur" "$top"; mount -o subvol=@ "$LOOP" "$BATS_TEST_TMPDIR/cur"
	mount -o subvolid=5 "$LOOP" "$top"
	btrfs subvolume set-default "$top/@"
	_map_and_mount
	[ "$(_opts /media/boot-media)" = "defaults,nofail" ]
	[ "$(cat "$nr/boot/zImage")" = "@" ]
	# Like U-Boot, the new root then reads /boot from the new default.
	umount "$nr/boot" "$nr/media/boot-media"
	btrfs subvolume set-default "$top/@decoy"
	_mount_fstab
	[ "$(cat "$nr/boot/zImage")" = "@decoy" ]
}

@test "loopback: sd map of a top-level btrfs root mounts subvol=/" {
	_btrfs_layout
	mkdir -p "$BATS_TEST_TMPDIR/cur"; mount -o subvolid=5 "$LOOP" "$BATS_TEST_TMPDIR/cur"
	_map_and_mount
	[ "$(_opts /media/boot-media)" = "defaults,nofail,subvol=/" ]
	[ "$(cat "$nr/boot/zImage")" = "top" ]
}

@test "loopback: sd map of a btrfs /boot subvolume mounts it at /boot" {
	_btrfs_layout
	mkdir -p "$BATS_TEST_TMPDIR/cur"; mount -o subvol=@ "$LOOP" "$BATS_TEST_TMPDIR/cur"
	mount -o subvol=@boot "$LOOP" "$BATS_TEST_TMPDIR/cur/boot"
	_map_and_mount
	[ "$(_opts /boot)" = "defaults,nofail,subvol=/@boot" ]
	[ "$(wc -l <"$fstab")" -eq 1 ]
	[ "$(cat "$nr/boot/zImage")" = "@boot" ]
}

@test "loopback: sd map refuses a /boot bound from the old root, as a second sd install sees it" {
	_btrfs_layout
	cur="$BATS_TEST_TMPDIR/cur" fstab="$BATS_TEST_TMPDIR/fstab"
	mkdir -p "$BATS_TEST_TMPDIR/old" "$cur/boot"; mount -o subvol=@ "$LOOP" "$BATS_TEST_TMPDIR/old"
	mount --bind "$BATS_TEST_TMPDIR/old/boot" "$cur/boot"
	findmnt() { local t="${*: -1}"; case "$t" in /) t="$cur" ;; /boot) t="$cur/boot" ;; esac; command findmnt "${@:1:$#-1}" "$t"; }
	: >"$fstab"
	run install_map_current_boot "$fstab" "$BATS_TEST_TMPDIR/nr"
	[ "$status" -eq "$INSTALL_EX_BOOTCFG" ]
	[ ! -s "$fstab" ]
}

@test "loopback: sd map of an ext4 root binds its /boot without subvol=" {
	mkfs.ext4 -qF "$LOOP"
	mkdir -p "$BATS_TEST_TMPDIR/cur"; mount "$LOOP" "$BATS_TEST_TMPDIR/cur"
	mkdir -p "$BATS_TEST_TMPDIR/cur/boot"; echo ext4 >"$BATS_TEST_TMPDIR/cur/boot/zImage"
	_map_and_mount
	[ "$(_opts /media/boot-media)" = "defaults,nofail" ]
	[ "$(cat "$nr/boot/zImage")" = "ext4" ]
}

# --- encrypted root (LUKS) ---------------------------------------------------

_crypt_setup() {
	command -v cryptsetup >/dev/null || skip "cryptsetup not available"
	CRYPTROOT_ENABLE=yes
	CRYPTROOT_MAPPER="bats-root-$$"
	INSTALL_CRYPT_OPEN="bats-crypt-$$"
	# Fast key derivation: the test checks the layout, not the KDF.
	CRYPTROOT_PARAMETERS="--type luks2 --pbkdf pbkdf2 --pbkdf-force-iterations 1000"
	install_crypt_defaults
	install_source_crypt_names() { :; }
	ROOTFS="$BATS_TEST_TMPDIR/rootfs"
	mkdir -p "$ROOTFS/etc/cryptsetup-initramfs" "$ROOTFS/etc/systemd/system/multi-user.target.wants"
	: >"$ROOTFS/etc/crypttab"
}

_crypt_teardown() {
	mountpoint -q "$BATS_TEST_TMPDIR/top" && umount "$BATS_TEST_TMPDIR/top"
	[[ -e "/dev/mapper/${INSTALL_CRYPT_OPEN:-none}" ]] && cryptsetup close "$INSTALL_CRYPT_OPEN"
	return 0
}

@test "loopback crypt: passphrase root - LUKS2, mkfs in the mapping, crypttab without a keyfile" {
	_crypt_setup
	CRYPTROOT_PASSPHRASE='bats pass'
	local plan part; plan="$(install_plan_layout emmc ext4 0 $((8*1024*1024*1024)) 512 0 "" 1)"
	install_apply_partitions "$LOOP" "$plan" >/dev/null
	part="${LOOP}p2"
	run install_crypt_format "$part" "$BATS_TEST_TMPDIR/key"
	[ "$status" -eq 0 ] || { _crypt_teardown; false; }
	[ "$(cryptsetup luksDump "$part" | awk '/^Version:/ { print $2 }')" = 2 ]
	install_make_filesystems "root /dev/mapper/$INSTALL_CRYPT_OPEN ext4"
	[ "$(blkid -s TYPE -o value "/dev/mapper/$INSTALL_CRYPT_OPEN")" = ext4 ]
	# The passphrase opens it; no keyfile was written.
	printf '%s' "$CRYPTROOT_PASSPHRASE" | cryptsetup open --test-passphrase --key-file - "$part"
	[ ! -e "$BATS_TEST_TMPDIR/key" ]
	run install_crypt_configure_target "$ROOTFS" "$part" ""
	_crypt_teardown
	[ "$status" -eq 0 ]
	grep -qx "$CRYPTROOT_MAPPER UUID=$(blkid -s UUID -o value "$part") none luks,initramfs" "$ROOTFS/etc/crypttab"
	[ ! -e "$ROOTFS/etc/rootfs.key" ]
	grep -qx 'CRYPTSETUP=y' "$ROOTFS/etc/cryptsetup-initramfs/conf-hook"
}

@test "loopback crypt: autounlock - a new keyfile opens the root and lands in the target" {
	_crypt_setup
	CRYPTROOT_AUTOUNLOCK=yes
	local plan part; plan="$(install_plan_layout uefi ext4 1 $((8*1024*1024*1024)) 512 0 "" 1)"
	install_apply_partitions "$LOOP" "$plan" >/dev/null
	part="${LOOP}p3"
	run install_crypt_format "$part" "$BATS_TEST_TMPDIR/key"
	[ "$status" -eq 0 ] || { _crypt_teardown; false; }
	[ "$(stat -c %a "$BATS_TEST_TMPDIR/key")" = 600 ]
	cryptsetup open --test-passphrase --key-file "$BATS_TEST_TMPDIR/key" "$part"
	run install_crypt_configure_target "$ROOTFS" "$part" "$BATS_TEST_TMPDIR/key"
	_crypt_teardown
	[ "$status" -eq 0 ]
	cmp -s "$BATS_TEST_TMPDIR/key" "$ROOTFS/etc/rootfs.key"
	[ "$(stat -c %a "$ROOTFS/etc/rootfs.key")" = 600 ]
	grep -qx "$CRYPTROOT_MAPPER UUID=$(blkid -s UUID -o value "$part") /etc/rootfs.key luks,initramfs" "$ROOTFS/etc/crypttab"
	grep -qx 'KEYFILE_PATTERN=/etc/rootfs.key' "$ROOTFS/etc/cryptsetup-initramfs/conf-hook"
	grep -qx 'UMASK=0077' "$ROOTFS/etc/initramfs-tools/conf.d/key-umask.conf"
}

@test "loopback crypt: security key - a recovery key replaces the keyfile, crypttab asks" {
	_crypt_setup
	CRYPTROOT_AUTOUNLOCK=yes
	CRYPTROOT_SECURITY_KEY=yes
	CRYPTROOT_RECOVERY_KEY_FILE="$BATS_TEST_TMPDIR/recovery"
	# An older file readable by all: the new one must be private all the same.
	install -m 644 /dev/null "$CRYPTROOT_RECOVERY_KEY_FILE"
	# No key in the test: the enrollment succeeds without a touch.
	systemd-cryptenroll() { return 0; }
	install_security_key_target_ok() { return 0; }
	local plan part; plan="$(install_plan_layout uefi ext4 1 $((8*1024*1024*1024)) 512 0 "" 1)"
	install_apply_partitions "$LOOP" "$plan" >/dev/null
	part="${LOOP}p3"
	run install_crypt_format "$part" "$BATS_TEST_TMPDIR/key"
	[ "$status" -eq 0 ] || { _crypt_teardown; false; }
	run install_crypt_configure_target "$ROOTFS" "$part" "$BATS_TEST_TMPDIR/key"
	# Line 1 the recovery key, line 2 the LUKS UUID.
	local rk ruuid; { read -r rk; read -r ruuid; } <"$BATS_TEST_TMPDIR/recovery"
	local opens_rk=0 opens_key=0
	printf '%s' "$rk" | cryptsetup open --test-passphrase --key-file - "$part" && opens_rk=1
	local rk_slot rk_token
	rk_slot="$(printf '%s' "$rk" | LC_ALL=C cryptsetup open --test-passphrase -v --key-file - "$part" 2>&1 | sed -n 's/^Key slot \([0-9]*\) unlocked.*/\1/p')"
	rk_token="$(install_luks_slots_of_type "$part" systemd-recovery | cut -d' ' -f2)"
	cryptsetup open --test-passphrase --key-file "$BATS_TEST_TMPDIR/key" "$part" 2>/dev/null && opens_key=1
	_crypt_teardown
	[ "$status" -eq 0 ]
	[[ "$rk" =~ ^[0-9]{5}(-[0-9]{5}){7}$ ]]
	[ "$ruuid" = "$(blkid -s UUID -o value "$part")" ]
	[ "$(stat -c %a "$BATS_TEST_TMPDIR/recovery")" = 600 ]
	[ "$opens_rk" = 1 ]
	[ "$opens_key" = 0 ]
	[ ! -e "$ROOTFS/etc/rootfs.key" ]
	grep -qx "$CRYPTROOT_MAPPER UUID=$(blkid -s UUID -o value "$part") none luks,initramfs" "$ROOTFS/etc/crypttab"
	[ -f "$ROOTFS/etc/armbian/luks-own-volume-key" ]
	# The recovery key slot carries a systemd-recovery token.
	[ "$rk_token" = "$rk_slot" ]
}

@test "loopback crypt: recovery USB - a key file on the stick opens the root" {
	_crypt_setup
	command -v mkfs.vfat >/dev/null || skip "mkfs.vfat not available"
	CRYPTROOT_PASSPHRASE="11111-22222"
	local plan part stick; plan="$(install_plan_layout uefi ext4 1 $((8*1024*1024*1024)) 512 0 "" 1)"
	install_apply_partitions "$LOOP" "$plan" >/dev/null
	part="${LOOP}p3"
	run install_crypt_format "$part" "$BATS_TEST_TMPDIR/key"
	cryptsetup close "$INSTALL_CRYPT_OPEN"
	truncate -s 64M "$BATS_TEST_TMPDIR/stick.img"
	mkfs.vfat "$BATS_TEST_TMPDIR/stick.img" >/dev/null
	stick="$(losetup -f --show "$BATS_TEST_TMPDIR/stick.img")"
	# teardown detaches it also when an assertion fails.
	BATS_STICK="$stick"
	install_recovery_usb_list() { printf '%s\tSTICK\t1\n' "$stick"; }
	CRYPTROOT_RECOVERY_KEY="11111-22222" run install_recovery_usb "$part" "$stick"
	local name="armbian-recovery-$(cryptsetup luksUUID "$part" | cut -c1-8).key" opens=0 mnt
	mnt="$BATS_TEST_TMPDIR/stick"; mkdir -p "$mnt"; mount -o ro "$stick" "$mnt"
	cryptsetup open --test-passphrase --key-file "$mnt/$name" "$part" && opens=1
	umount "$mnt"
	_crypt_teardown
	[ "$status" -eq 0 ]
	[ "$output" = "$name" ]
	[ "$opens" = 1 ]
}

@test "loopback crypt: security key - systemd-cryptenroll --wipe-slot=recovery revokes the recovery key" {
	_crypt_setup
	command -v systemd-cryptenroll >/dev/null || skip "systemd-cryptenroll not available"
	CRYPTROOT_SECURITY_KEY=yes
	CRYPTROOT_PASSPHRASE="pass-phrase"
	CRYPTROOT_RECOVERY_KEY_FILE="$BATS_TEST_TMPDIR/recovery"
	# No key in the test: the FIDO2 enrollment succeeds without a touch.
	systemd-cryptenroll() { return 0; }
	local plan part; plan="$(install_plan_layout uefi ext4 1 $((8*1024*1024*1024)) 512 0 "" 1)"
	install_apply_partitions "$LOOP" "$plan" >/dev/null
	part="${LOOP}p3"
	run install_crypt_format "$part" "$BATS_TEST_TMPDIR/key"
	[ "$status" -eq 0 ] || { _crypt_teardown; false; }
	local rk before=0 after=0 pass=0
	read -r rk <"$BATS_TEST_TMPDIR/recovery"
	printf '%s' "$rk" | cryptsetup open --test-passphrase --key-file - "$part" && before=1
	printf '%s' "$CRYPTROOT_PASSPHRASE" >"$BATS_TEST_TMPDIR/pw"
	unset -f systemd-cryptenroll
	systemd-cryptenroll --unlock-key-file="$BATS_TEST_TMPDIR/pw" --wipe-slot=recovery "$part"
	printf '%s' "$rk" | cryptsetup open --test-passphrase --key-file - "$part" && after=1
	cryptsetup open --test-passphrase --key-file "$BATS_TEST_TMPDIR/pw" "$part" && pass=1
	_crypt_teardown
	[ "$before" = 1 ]
	[ "$after" = 0 ]
	[ "$pass" = 1 ]
}

@test "loopback crypt: recovery USB - a new stick revokes the older one" {
	_crypt_setup
	command -v mkfs.vfat >/dev/null || skip "mkfs.vfat not available"
	CRYPTROOT_PASSPHRASE="11111-22222"
	local plan part stick; plan="$(install_plan_layout uefi ext4 1 $((8*1024*1024*1024)) 512 0 "" 1)"
	install_apply_partitions "$LOOP" "$plan" >/dev/null
	part="${LOOP}p3"
	run install_crypt_format "$part" "$BATS_TEST_TMPDIR/key"
	cryptsetup close "$INSTALL_CRYPT_OPEN"
	truncate -s 64M "$BATS_TEST_TMPDIR/stick.img"
	mkfs.vfat "$BATS_TEST_TMPDIR/stick.img" >/dev/null
	stick="$(losetup -f --show "$BATS_TEST_TMPDIR/stick.img")"
	BATS_STICK="$stick"
	install_recovery_usb_list() { printf '%s\tSTICK\t1\n' "$stick"; }
	local name="armbian-recovery-$(cryptsetup luksUUID "$part" | cut -c1-8).key" mnt="$BATS_TEST_TMPDIR/stick"
	mkdir -p "$mnt"
	CRYPTROOT_RECOVERY_KEY="11111-22222" run install_recovery_usb "$part" "$stick"
	local first="$status"
	# The first stick: keep a copy of its file, as the one that gets lost.
	mount -o ro "$stick" "$mnt"; cp "$mnt/$name" "$BATS_TEST_TMPDIR/lost.key"; umount "$mnt"
	CRYPTROOT_RECOVERY_KEY="11111-22222" run install_recovery_usb "$part" "$stick"
	local second="$status" opens_old=0 opens_new=0 tokens
	mount -o ro "$stick" "$mnt"
	cryptsetup open --test-passphrase --key-file "$BATS_TEST_TMPDIR/lost.key" "$part" && opens_old=1
	cryptsetup open --test-passphrase --key-file "$mnt/$name" "$part" && opens_new=1
	umount "$mnt"
	tokens="$(install_luks_slots_of_type "$part" armbian-recovery-usb | wc -l)"
	_crypt_teardown
	[ "$first" -eq 0 ]
	[ "$second" -eq 0 ]
	[ "$opens_old" = 0 ]
	[ "$opens_new" = 1 ]
	[ "$tokens" = 1 ]
}

@test "crypt target: a copy of an encrypted system loses its crypt entries and image key" {
	ROOTFS="$BATS_TEST_TMPDIR/rootfs"
	mkdir -p "$ROOTFS/etc/cryptsetup-initramfs" "$ROOTFS/etc/systemd/system/multi-user.target.wants"
	printf 'armbian-root UUID=1111 /etc/rootfs.key luks\ndata UUID=2222 none luks\n' >"$ROOTFS/etc/crypttab"
	echo key >"$ROOTFS/etc/rootfs.key"
	printf 'CRYPTSETUP=y\nKEYFILE_PATTERN=/etc/rootfs.key\n' >"$ROOTFS/etc/cryptsetup-initramfs/conf-hook"
	ln -s /lib/systemd/system/armbian-luks-rekey.service "$ROOTFS/etc/systemd/system/multi-user.target.wants/armbian-luks-rekey.service"
	install_source_crypt_names() { echo armbian-root; }
	CRYPTROOT_ENABLE=no
	run install_crypt_configure_target "$ROOTFS" "" ""
	[ "$status" -eq 0 ]
	[ "$(cat "$ROOTFS/etc/crypttab")" = "data UUID=2222 none luks" ]
	[ ! -e "$ROOTFS/etc/rootfs.key" ]
	[ ! -L "$ROOTFS/etc/systemd/system/multi-user.target.wants/armbian-luks-rekey.service" ]
	! grep -q KEYFILE_PATTERN "$ROOTFS/etc/cryptsetup-initramfs/conf-hook"
}

# A btrfs root image as the ISO has it: one metadata copy, the root in @.
# $1: image path. With $2 (a key file), the image is a LUKS2 container.
# With $3 = fido, the root has the files of the FIDO2 unlock.
_mkimage() {
	local img="$1" key="${2:-}" plain="$BATS_TEST_TMPDIR/plain.btrfs" top="$BATS_TEST_TMPDIR/imgtop"
	truncate -s 512M "$plain"
	mkfs.btrfs -q -m single "$plain"
	mkdir -p "$top"
	mount -o loop "$plain" "$top"
	btrfs subvolume create "$top/@" >/dev/null
	btrfs subvolume set-default "$top/@"
	echo image >"$top/@/marker"
	if [[ "${3:-}" == fido ]]; then
		local lib="$top/@/usr/lib/x86_64-linux-gnu"
		mkdir -p "$top/@/usr/share/initramfs-tools/hooks" "$lib/cryptsetup"
		touch "$top/@/usr/share/initramfs-tools/hooks/armbian-fido2" "$lib/libfido2.so.1" \
			"$lib/cryptsetup/libcryptsetup-token-systemd-fido2.so"
	fi
	umount "$top"
	if [[ -z "$key" ]]; then
		mv "$plain" "$img"
		return
	fi
	truncate -s $((512 + 16))M "$img"
	cryptsetup luksFormat -q --type luks2 --pbkdf pbkdf2 --pbkdf-force-iterations 1000 --key-file "$key" "$img"
	# A name of this test only: teardown closes it when the test stops early.
	local map="bats-image-$$-$BATS_TEST_NUMBER"
	cryptsetup open --key-file "$key" "$img" "$map"
	BATS_IMAGE_MAP="$map"
	dd if="$plain" of="/dev/mapper/$map" bs=16M status=none
	cryptsetup close "$map"
	BATS_IMAGE_MAP=""
	rm -f "$plain"
}

# The root partition of a uefi plan with a /boot partition, for LUKS.
_root_part() {
	local plan map
	plan="$(install_plan_layout uefi btrfs 1 $((8*1024*1024*1024)) 512 0 "" "${1:-0}")"
	map="$(install_apply_partitions "$LOOP" "$plan")"
	awk '$1 == "root" { print $2 }' <<<"$map"
}

@test "loopback image: a plain image is cloned and gets its own UUID; the first boot grows it" {
	command -v btrfstune >/dev/null || skip "btrfs-progs not available"
	local img="$BATS_TEST_TMPDIR/filesystem.btrfs" part key="$BATS_TEST_TMPDIR/key"
	_mkimage "$img"
	part="$(_root_part)"
	install_image_clone_root "$img" plain "$part" "$key"
	[ "$INSTALL_IMAGE_ROOT_DEV" = "$part" ]
	[ "$(blkid -s UUID -o value "$part")" != "$(blkid -s UUID -o value "$img")" ]
	mkdir -p "$BATS_TEST_TMPDIR/top"
	mount "$part" "$BATS_TEST_TMPDIR/top"
	[ "$(cat "$BATS_TEST_TMPDIR/top/marker")" = image ]
	# Not grown yet: armbian-resize-filesystem grows it at the first boot.
	[ "$(btrfs filesystem usage -b "$BATS_TEST_TMPDIR/top" | awk '/Device size:/ { print $3 }')" -eq $((512*1024*1024)) ]
}

@test "loopback image: a LUKS image is cloned as it is, with the LUKS UUID and the key of the image" {
	command -v btrfstune >/dev/null || skip "btrfs-progs not available"
	local img="$BATS_TEST_TMPDIR/filesystem.btrfs" part key="$BATS_TEST_TMPDIR/image.key" out="$BATS_TEST_TMPDIR/out.key"
	head -c 64 /dev/urandom >"$key"
	_mkimage "$img" "$key"
	CRYPTROOT_ENABLE=yes CRYPTROOT_AUTOUNLOCK=yes
	install_crypt_defaults
	part="$(_root_part 1)"
	INSTALL_IMAGE_KEY="$key" install_image_clone_root "$img" keep "$part" "$out"
	[ "$INSTALL_IMAGE_ROOT_DEV" = "/dev/mapper/$INSTALL_CRYPT_OPEN" ]
	# The initramfs of the image names this LUKS UUID.
	[ "$(cryptsetup luksUUID "$part")" = "$(cryptsetup luksUUID "$img")" ]
	cmp -s "$key" "$out"
	mkdir -p "$BATS_TEST_TMPDIR/top"
	mount "$INSTALL_IMAGE_ROOT_DEV" "$BATS_TEST_TMPDIR/top"
	[ "$(cat "$BATS_TEST_TMPDIR/top/marker")" = image ]
	umount "$BATS_TEST_TMPDIR/top"
	cryptsetup close "$INSTALL_CRYPT_OPEN"
}

@test "loopback image: the security key check reads the image, before the wipe" {
	command -v btrfstune >/dev/null || skip "btrfs-progs not available"
	local d="$BATS_TEST_TMPDIR" key="$BATS_TEST_TMPDIR/image.key"
	install_image_is_live_root() { return 1; }
	_mkimage "$d/plain.img"
	run install_image_key_ok "$d/plain.img"
	[ "$status" -ne 0 ]
	_mkimage "$d/fido.img" "" fido
	install_image_key_ok "$d/fido.img"
	# A LUKS image opens with the image key, as for the clone.
	head -c 64 /dev/urandom >"$key"
	_mkimage "$d/luks.img" "$key" fido
	INSTALL_IMAGE_KEY="$d/missing.key" run install_image_key_ok "$d/luks.img"
	[ "$status" -ne 0 ]
	INSTALL_IMAGE_KEY="$key" install_image_key_ok "$d/luks.img"
	# The check leaves no mount and no mapping behind.
	run grep -q " $d/" /proc/mounts
	[ "$status" -ne 0 ]
	[ ! -e /dev/mapper/armbian-image-key ]
}

@test "loopback image: --encrypt clones a plain image into a new LUKS with a new key" {
	command -v btrfstune >/dev/null || skip "btrfs-progs not available"
	local img="$BATS_TEST_TMPDIR/filesystem.btrfs" part out="$BATS_TEST_TMPDIR/out.key"
	_mkimage "$img"
	CRYPTROOT_ENABLE=yes CRYPTROOT_AUTOUNLOCK=yes
	install_crypt_defaults
	part="$(_root_part 1)"
	install_image_clone_root "$img" new "$part" "$out"
	cryptsetup isLuks "$part"
	[ -s "$out" ]
	cryptsetup open --test-passphrase --key-file "$out" "$part"
	mkdir -p "$BATS_TEST_TMPDIR/top"
	mount "$INSTALL_IMAGE_ROOT_DEV" "$BATS_TEST_TMPDIR/top"
	[ "$(cat "$BATS_TEST_TMPDIR/top/marker")" = image ]
	umount "$BATS_TEST_TMPDIR/top"
	cryptsetup close "$INSTALL_CRYPT_OPEN"
}

@test "loopback image: re-encryption gives a new key; the image key no longer opens it" {
	command -v btrfstune >/dev/null || skip "btrfs-progs not available"
	local img="$BATS_TEST_TMPDIR/filesystem.btrfs" part key="$BATS_TEST_TMPDIR/image.key" out="$BATS_TEST_TMPDIR/out.key"
	head -c 64 /dev/urandom >"$key"
	_mkimage "$img" "$key"
	CRYPTROOT_ENABLE=yes CRYPTROOT_AUTOUNLOCK=yes
	install_crypt_defaults
	part="$(_root_part 1)"
	INSTALL_IMAGE_KEY="$key" install_image_clone_root "$img" rekey "$part" "$out"
	run cmp -s "$key" "$out"
	[ "$status" -ne 0 ]
	run cryptsetup open --test-passphrase --key-file "$key" "$part"
	[ "$status" -ne 0 ]
	mkdir -p "$BATS_TEST_TMPDIR/top"
	mount "$INSTALL_IMAGE_ROOT_DEV" "$BATS_TEST_TMPDIR/top"
	[ "$(cat "$BATS_TEST_TMPDIR/top/marker")" = image ]
	umount "$BATS_TEST_TMPDIR/top"
	cryptsetup close "$INSTALL_CRYPT_OPEN"
}

@test "loopback image: a whiteout name with a wildcard deletes only its own path" {
	local upper="$BATS_TEST_TMPDIR/upper" root="$BATS_TEST_TMPDIR/troot"
	mkdir -p "$upper" "$root"
	echo old >"$root/x*"
	echo keep >"$root/xa"
	mknod "$upper/x*" c 0 0 || skip "mknod is not allowed here"
	echo new >"$upper/xy"
	INSTALL_EXCLUDE=/dev/null
	run install_image_overlay_copy "$root" "$upper"
	[ "$status" -eq 0 ]
	[ ! -e "$root/x*" ]
	[ "$(cat "$root/xa")" = keep ]
	[ "$(cat "$root/xy")" = new ]
}
