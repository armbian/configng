#!/usr/bin/env bats
#
# Unit tests for the live ISO image clone: the mode choice, the image source
# and the copy of the live session changes.

setup() {
	declare -A module_options
	source "${BATS_TEST_DIRNAME}/../../tools/modules/functions/module_install_engine.sh"
	INSTALL_LOG="$BATS_TEST_TMPDIR/log"
	unset CRYPTROOT_ENABLE INSTALL_IMAGE INSTALL_IMAGE_CLONE INSTALL_IMAGE_DECRYPT INSTALL_IMAGE_REENCRYPT
}

@test "image mode: a plain image gives a plain target" {
	install_image_is_luks() { return 1; }
	run install_image_mode img
	[ "$output" = plain ]
}

@test "image mode: --encrypt gives a new LUKS, also from a LUKS image" {
	CRYPTROOT_ENABLE=yes
	install_image_is_luks() { return 0; }
	run install_image_mode img
	[ "$output" = new ]
}

@test "image mode: a LUKS image is cloned as it is by default" {
	install_image_is_luks() { return 0; }
	run install_image_mode img
	[ "$output" = keep ]
}

@test "image mode: a LUKS image with re-encryption or without encryption" {
	install_image_is_luks() { return 0; }
	INSTALL_IMAGE_REENCRYPT=yes
	run install_image_mode img
	[ "$output" = rekey ]
	INSTALL_IMAGE_DECRYPT=yes
	run install_image_mode img
	[ "$output" = decrypt ]
}

@test "image initramfs: kept for plain and for the LUKS image as it is, from the live root" {
	install_image_is_live_root() { return 0; }
	run install_image_keeps_initramfs plain img
	[ "$status" -eq 0 ]
	run install_image_keeps_initramfs keep img
	[ "$status" -eq 0 ]
	local m
	for m in new rekey decrypt; do
		run install_image_keeps_initramfs "$m" img
		[ "$status" -ne 0 ]
	done
}

@test "image initramfs: rebuilt for another mapper name or SSH unlock" {
	install_image_is_live_root() { return 0; }
	CRYPTROOT_MAPPER=mine
	run install_image_keeps_initramfs keep img
	[ "$status" -ne 0 ]
	CRYPTROOT_MAPPER=armbian-root CRYPTROOT_SSH_UNLOCK=yes
	run install_image_keeps_initramfs keep img
	[ "$status" -ne 0 ]
	CRYPTROOT_SSH_UNLOCK=no
	run install_image_keeps_initramfs keep img
	[ "$status" -eq 0 ]
	unset CRYPTROOT_MAPPER CRYPTROOT_SSH_UNLOCK
}

@test "image check: the reserved bootloader area and swap of an eMMC plan count" {
	local img="$BATS_TEST_TMPDIR/filesystem.btrfs"
	truncate -s 1G "$img"
	local plan=$'start=1024\ntable=msdos\npart=boot:512MiB:ext4:boot\npart=swap:256MiB:swap:\npart=root:100%:btrfs:'
	run install_image_check "$img" plain $((2640 * 1024 * 1024)) "$plan"
	[ "$status" -eq "$INSTALL_EX_NOSPACE" ]
}

@test "image check: mode new counts a larger LUKS offset" {
	local img="$BATS_TEST_TMPDIR/filesystem.btrfs"
	truncate -s 1G "$img"
	install_image_is_live_root() { return 0; }
	findmnt() { echo /@; }
	# 1024 + 512 + 1024 + 16 alignment + 16 header = 2592 MiB fit 2600 MiB.
	run install_image_check "$img" new $((2600 * 1024 * 1024)) "$UEFI_PLAN"
	[ "$status" -eq 0 ]
	# --offset 65536 sectors: a 32 MiB header.
	CRYPTROOT_PARAMETERS="--pbkdf pbkdf2 --offset 65536"
	run install_image_check "$img" new $((2600 * 1024 * 1024)) "$UEFI_PLAN"
	[ "$status" -eq "$INSTALL_EX_NOSPACE" ]
	unset CRYPTROOT_PARAMETERS
}

@test "image initramfs: rebuilt for an image that the live system does not run from" {
	install_image_is_live_root() { return 1; }
	run install_image_keeps_initramfs keep img
	[ "$status" -ne 0 ]
}

UEFI_PLAN=$'start=1\ntable=gpt\npart=esp:512MiB:vfat:esp,boot\npart=boot:1024MiB:ext4:\npart=root:100%:btrfs:'
SD_PLAN=$'start=1\ntable=msdos\npart=root:100%:btrfs:boot'

@test "image check: an image larger than the disk stops before the disk is wiped" {
	local img="$BATS_TEST_TMPDIR/filesystem.btrfs"
	truncate -s 6G "$img"
	run install_image_check "$img" plain $((4 * 1024 * 1024 * 1024)) "$UEFI_PLAN"
	[ "$status" -eq "$INSTALL_EX_NOSPACE" ]
}

@test "image check: the size of a linked image counts, not of the link" {
	local img="$BATS_TEST_TMPDIR/filesystem.btrfs"
	truncate -s 6G "$img"
	ln -s "$img" "$BATS_TEST_TMPDIR/link.btrfs"
	run install_image_check "$BATS_TEST_TMPDIR/link.btrfs" plain $((4 * 1024 * 1024 * 1024)) "$UEFI_PLAN"
	[ "$status" -eq "$INSTALL_EX_NOSPACE" ]
}

@test "image check: the space comes from the plan; sd mode has no ESP and no /boot" {
	local img="$BATS_TEST_TMPDIR/filesystem.btrfs"
	truncate -s 1G "$img"
	install_image_is_live_root() { return 0; }
	findmnt() { echo /@; }
	run install_image_check "$img" plain $((2 * 1024 * 1024 * 1024)) "$SD_PLAN"
	[ "$status" -eq 0 ]
	run install_image_check "$img" plain $((2 * 1024 * 1024 * 1024)) "$UEFI_PLAN"
	[ "$status" -eq "$INSTALL_EX_NOSPACE" ]
}

@test "image check: the live root image needs @ as its root" {
	local img="$BATS_TEST_TMPDIR/filesystem.btrfs"
	truncate -s 1G "$img"
	install_image_is_live_root() { return 0; }
	findmnt() { echo /@; }
	run install_image_check "$img" keep $((32 * 1024 * 1024 * 1024)) "$UEFI_PLAN"
	[ "$status" -eq 0 ]
	findmnt() { echo /; }
	run install_image_check "$img" keep $((32 * 1024 * 1024 * 1024)) "$UEFI_PLAN"
	[ "$status" -eq "$INSTALL_EX_FORMAT" ]
}

@test "image source: none without a live boot" {
	_install_live_boot() { return 1; }
	run install_image_source
	[ "$status" -ne 0 ]
}

@test "image source: a given image, unless the clone is off" {
	INSTALL_IMAGE="$BATS_TEST_TMPDIR/filesystem.btrfs"
	: >"$INSTALL_IMAGE"
	run install_image_source
	[ "$status" -eq 0 ]
	[ "$output" = "$INSTALL_IMAGE" ]
	INSTALL_IMAGE_CLONE=no
	run install_image_source
	[ "$status" -ne 0 ]
}

@test "live changes: the session files go to the target, the live-only files go away" {
	local upper="$BATS_TEST_TMPDIR/upper" root="$BATS_TEST_TMPDIR/root"
	mkdir -p "$upper/etc" "$upper/home/user" "$root/etc/systemd/system" "$root/usr/lib/armbian"
	echo user >"$upper/home/user/file"
	echo changed >"$upper/etc/hostname"
	echo old >"$root/etc/hostname"
	echo "# Live ISO: no encrypted volumes." >"$root/etc/crypttab"
	ln -s /dev/null "$root/etc/systemd/system/grub-initrd-fallback.service"
	echo x >"$root/usr/lib/armbian/armbian-live-preload"
	mkdir -p "$root/lib/systemd/system"
	: >"$root/lib/systemd/system/armbian-resize-filesystem.service"
	printf '%s\n' "# list" /etc/systemd/system/grub-initrd-fallback.service \
		/usr/lib/armbian/armbian-live-preload /etc/armbian-live-files >"$root/etc/armbian-live-files"
	INSTALL_EXCLUDE=/dev/null
	run install_image_live_changes "$root" "$upper"
	[ "$status" -eq 0 ]
	[ "$(cat "$root/home/user/file")" = user ]
	[ "$(cat "$root/etc/hostname")" = changed ]
	[ ! -e "$root/etc/systemd/system/grub-initrd-fallback.service" ]
	[ ! -L "$root/etc/systemd/system/grub-initrd-fallback.service" ]
	[ ! -e "$root/usr/lib/armbian/armbian-live-preload" ]
	[ ! -e "$root/etc/armbian-live-files" ]
	[ ! -s "$root/etc/crypttab" ]
	# The live session disabled the resize; the target needs it.
	[ -L "$root/etc/systemd/system/multi-user.target.wants/armbian-resize-filesystem.service" ]
}

@test "live changes: no upper layer, the target still loses its live-only files" {
	local root="$BATS_TEST_TMPDIR/root"
	mkdir -p "$root/etc" "$root/usr/lib/armbian"
	echo x >"$root/usr/lib/armbian/armbian-live-preload"
	printf '%s\n' /usr/lib/armbian/armbian-live-preload /etc/armbian-live-files >"$root/etc/armbian-live-files"
	run install_image_live_changes "$root" "$BATS_TEST_TMPDIR/none"
	[ "$status" -eq 0 ]
	[ ! -e "$root/usr/lib/armbian/armbian-live-preload" ]
	[ ! -e "$root/etc/armbian-live-files" ]
}

@test "image check: a mount that stays stops the install before the disk is wiped" {
	local img="$BATS_TEST_TMPDIR/filesystem.btrfs"
	truncate -s 1G "$img"
	install_image_is_live_root() { return 1; }
	install_image_is_luks() { return 1; }
	mount() { return 0; }
	btrfs() { echo "ID 256 gen 7 top level 5 path @"; }
	umount() { return 1; }
	run install_image_check "$img" plain $((32 * 1024 * 1024 * 1024)) "$UEFI_PLAN"
	[ "$status" -eq "$INSTALL_EX_TRANSFER" ]
	umount() { return 0; }
	run install_image_check "$img" plain $((32 * 1024 * 1024 * 1024)) "$UEFI_PLAN"
	[ "$status" -eq 0 ]
}

@test "rsync exclude: wildcards and the backslash escaped, a trailing newline kept" {
	local f="$BATS_TEST_TMPDIR/ex"
	_install_rsync_exclude 'home/a b.txt' >"$f"
	[ "$(tr '\0' '|' <"$f")" = '/home/a b.txt|' ]
	_install_rsync_exclude 'note[1].txt' >"$f"
	[ "$(tr '\0' '|' <"$f")" = '/note\[1\].txt|' ]
	_install_rsync_exclude 'a\b*' >"$f"
	[ "$(tr '\0' '|' <"$f")" = '/a\\b\*|' ]
	_install_rsync_exclude $'x*\n' >"$f"
	[ "$(tr '\0' '|' <"$f")" = $'/x\\*\n|' ]
}

@test "image check: the short -o offset counts too" {
	local img="$BATS_TEST_TMPDIR/filesystem.btrfs"
	truncate -s 1G "$img"
	install_image_is_live_root() { return 0; }
	findmnt() { echo /@; }
	CRYPTROOT_PARAMETERS="--pbkdf pbkdf2 -o 131072"
	run install_image_check "$img" new $((2600 * 1024 * 1024)) "$UEFI_PLAN"
	[ "$status" -eq "$INSTALL_EX_NOSPACE" ]
	CRYPTROOT_PARAMETERS="-o131072"
	run install_image_check "$img" new $((2600 * 1024 * 1024)) "$UEFI_PLAN"
	[ "$status" -eq "$INSTALL_EX_NOSPACE" ]
	unset CRYPTROOT_PARAMETERS
}

@test "image check: the offset comes from a real format, also for --align-payload" {
	local img="$BATS_TEST_TMPDIR/filesystem.btrfs"
	truncate -s 1G "$img"
	install_image_is_live_root() { return 0; }
	findmnt() { echo /@; }
	CRYPTROOT_PARAMETERS="--align-payload 131072"
	run install_crypt_payload_offset_mib $((1024 * 1024 * 1024))
	[ "$output" = 64 ]
	run install_image_check "$img" new $((2600 * 1024 * 1024)) "$UEFI_PLAN"
	[ "$status" -eq "$INSTALL_EX_NOSPACE" ]
	unset CRYPTROOT_PARAMETERS
	run install_crypt_payload_offset_mib $((1024 * 1024 * 1024))
	[ "$output" = 16 ]
}

@test "image check: the offset probe keeps the PBKDF options of the user" {
	CRYPTROOT_PARAMETERS="--pbkdf pbkdf2 --iter-time 100 --align-payload 131072"
	run install_crypt_payload_offset_mib $((1024 * 1024 * 1024))
	[ "$status" -eq 0 ]
	[ "$output" = 64 ]
	# A bad value fails before the wipe, not at the real format.
	CRYPTROOT_PARAMETERS="--pbkdf-memory invalid --align-payload 131072"
	run install_crypt_payload_offset_mib $((1024 * 1024 * 1024))
	[ "$status" -ne 0 ]
	unset CRYPTROOT_PARAMETERS
}
