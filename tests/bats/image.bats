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

@test "image initramfs: kept for plain and for the LUKS image as it is" {
	install_image_keeps_initramfs plain
	install_image_keeps_initramfs keep
	! install_image_keeps_initramfs new
	! install_image_keeps_initramfs rekey
	! install_image_keeps_initramfs decrypt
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

@test "live changes: no upper layer, nothing to do" {
	run install_image_live_changes "$BATS_TEST_TMPDIR" "$BATS_TEST_TMPDIR/none"
	[ "$status" -eq 0 ]
}
