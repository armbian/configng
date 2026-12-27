#!/usr/bin/env bats
#
# Unit tests for "armbian-install --api options": the JSON that graphical
# frontends read to offer the same choices as the TUI.

bats_require_minimum_version 1.5.0

setup() {
	declare -A module_options
	source "${BATS_TEST_DIRNAME}/../../tools/modules/functions/module_install_engine.sh"
	source "${BATS_TEST_DIRNAME}/../../tools/modules/system/module_partitioner.sh"
	INSTALL_LOG=/dev/null
	readlink() { echo /dev/nvme0n1; }
	partitioner_root_disk() { echo mmcblk0; }
	install_detect_targets() { printf 'nvme0n1\tnvme\t512110190592\t512\tnvme\tfalse\tSSD\n'; }
	install_disk_in_use() { return 1; }
	install_fs_kernel_supported() { [[ "$1" == btrfs ]]; }
	install_disk_has_bitlocker() { return 1; }
	blockdev() { echo 512110190592; }
	partitioner_modes_for() { echo "uefi"; }
	install_image_source() { return 1; }
	partitioner_root_fstype() { echo ext4; }
	partitioner_root_encrypted() { return 1; }
	# [[ -b ]] cannot be stubbed: run the function body on a fake target check.
	eval "$(declare -f partitioner_api_options | sed 's/\[\[ -b "\$target" \]\]/true/')"
}

@test "options: lists the modes with their encryption support and the filesystems" {
	run partitioner_api_options /dev/nvme0n1
	[ "$status" -eq 0 ]
	[ "$(jq -r .error <<<"$output")" = "" ]
	[ "$(jq -r .role <<<"$output")" = "nvme" ]
	[ "$(jq -c '[.modes[] | [.id, .crypt]]' <<<"$output")" = '[["uefi",true]]' ]
	[ "$(jq -c .fs <<<"$output")" = '["ext4","btrfs"]' ]
	[ "$(jq -r .dualboot <<<"$output")" = "null" ]
}

@test "options: security_key tells whether a security key can unlock the root" {
	install_security_key_offered() { return 1; }
	run partitioner_api_options /dev/nvme0n1
	[ "$(jq -r .security_key <<<"$output")" = false ]
	install_security_key_offered() { return 0; }
	run partitioner_api_options /dev/nvme0n1
	[ "$(jq -r .security_key <<<"$output")" = true ]
}

@test "options: a live ISO with a root image offers btrfs first, the default" {
	install_image_source() { echo /run/live/medium/live/filesystem.btrfs; }
	install_fs_kernel_supported() { return 0; }
	run partitioner_api_options /dev/nvme0n1
	[ "$(jq -c .fs <<<"$output")" = '["btrfs","ext4","f2fs"]' ]
}

@test "options: a btrfs root offers btrfs first, the default" {
	partitioner_root_fstype() { echo btrfs; }
	install_fs_kernel_supported() { return 0; }
	run partitioner_api_options /dev/nvme0n1
	[ "$(jq -c .fs <<<"$output")" = '["btrfs","ext4","f2fs"]' ]
}

@test "options: encrypt follows the source" {
	run partitioner_api_options /dev/nvme0n1
	[ "$(jq -r .encrypt <<<"$output")" = false ]
	partitioner_root_encrypted() { return 0; }
	run partitioner_api_options /dev/nvme0n1
	[ "$(jq -r .encrypt <<<"$output")" = true ]
}

@test "options: a live ISO with a LUKS root image suggests encryption" {
	install_image_source() { echo img; }
	install_image_is_luks() { return 0; }
	run partitioner_api_options /dev/nvme0n1
	[ "$(jq -r .encrypt <<<"$output")" = true ]
}

@test "clone default: only where the install clones the image" {
	install_image_source() { echo img; }
	install_image_is_luks() { return 1; }
	run partitioner_clone_applies uefi
	[ "$status" -eq 0 ]
	run partitioner_clone_applies uefi-dualboot
	[ "$status" -ne 0 ]
	run partitioner_clone_applies split-emmc
	[ "$status" -ne 0 ]
	# A LUKS image that stays encrypted needs a mode with /boot apart.
	install_image_is_luks() { return 0; }
	run partitioner_clone_applies sd
	[ "$status" -ne 0 ]
	run partitioner_clone_applies uefi
	[ "$status" -eq 0 ]
	# Decrypted, it clones in sd mode too.
	INSTALL_IMAGE_DECRYPT=yes
	run partitioner_clone_applies sd
	[ "$status" -eq 0 ]
	unset INSTALL_IMAGE_DECRYPT
	# No btrfs in the running kernel.
	install_fs_kernel_supported() { return 1; }
	run partitioner_clone_applies uefi
	[ "$status" -ne 0 ]
}

@test "options: sd mode cannot encrypt" {
	partitioner_modes_for() { echo "sd split-emmc"; }
	run partitioner_api_options /dev/nvme0n1
	[ "$(jq -c '[.modes[] | [.id, .crypt]]' <<<"$output")" = '[["sd",false],["split-emmc",true]]' ]
}

@test "options: a disk in use gets an error and no modes" {
	install_disk_in_use() { return 0; }
	run partitioner_api_options /dev/nvme0n1
	[ "$status" -eq 0 ]
	[[ "$(jq -r .error <<<"$output")" == *"in use"* ]]
	[ "$(jq '.modes | length' <<<"$output")" -eq 0 ]
}

@test "options: a disk that is not a target gets an error" {
	install_detect_targets() { :; }
	run partitioner_api_options /dev/nvme0n1
	[[ "$(jq -r .error <<<"$output")" == *"not an install target"* ]]
}

@test "options: dual-boot reports free space, the shrink limit and old Linux installs" {
	partitioner_modes_for() { echo "uefi-dualboot uefi"; }
	install_largest_free_mib() { echo 2048; }
	install_detect_windows() { printf 'esp=/dev/nvme0n1p1\nwindows=/dev/nvme0n1p3\n'; }
	install_dualboot_blocker() { :; }
	blockdev() { [[ "$2" == /dev/nvme0n1p3 ]] && echo $(( 200 * 1073741824 )) || echo 512110190592; }
	install_windows_min_bytes() { echo $(( 60 * 1073741824 )); }
	install_part_span() { echo "300 205100"; }
	install_free_region_at() { echo "205100 206124"; }
	df() { printf 'Used\n8000\n'; }
	install_linux_groups() { printf '/dev/nvme0n1p5,/dev/nvme0n1p6\t34359738368\text4+-\n'; }
	run partitioner_api_options /dev/nvme0n1
	[ "$status" -eq 0 ]
	db="$(jq -c .dualboot <<<"$output")"
	[ "$(jq -r .windows <<<"$db")" = /dev/nvme0n1p3 ]
	[ "$(jq -r .free_mib <<<"$db")" -eq 2048 ]
	# The free region right after Windows: a shrink adds to it.
	[ "$(jq -r .after_windows_mib <<<"$db")" -eq 1024 ]
	# 8000 MiB used: + 25 % + 1 GiB.
	[ "$(jq -r .min_new_mib <<<"$db")" -eq 11024 ]
	# 1024 MiB after Windows + (140 GiB - 8 GiB) - 18 MiB.
	[ "$(jq -r .max_new_mib <<<"$db")" -eq $(( 1024 + 132 * 1024 - 18 )) ]
	[ "$(jq -c .replace <<<"$db")" = '[{"parts":["/dev/nvme0n1p5","/dev/nvme0n1p6"],"size":34359738368,"fs":["ext4"]}]' ]
}

@test "options: a dual-boot blocker keeps the free space as the limit" {
	partitioner_modes_for() { echo "uefi-dualboot uefi"; }
	install_largest_free_mib() { echo 2048; }
	install_detect_windows() { printf 'esp=/dev/nvme0n1p1\nwindows=/dev/nvme0n1p3\n'; }
	install_dualboot_blocker() { echo "hibernated"; return 1; }
	install_linux_groups() { :; }
	install_part_span() { echo "300 205100"; }
	install_free_region_at() { echo "205100 205612"; }
	run partitioner_api_options /dev/nvme0n1
	[ "$(jq -r .dualboot.blocker <<<"$output")" = hibernated ]
	[ "$(jq -r .dualboot.max_new_mib <<<"$output")" -eq 2048 ]
	# The free space after Windows is told also when Windows cannot shrink.
	[ "$(jq -r .dualboot.after_windows_mib <<<"$output")" -eq 512 ]
}

@test "api: options needs --target" {
	run partitioner_api options
	[ "$status" -eq "$INSTALL_EX_USAGE" ]
}

@test "TUI: No to encryption also decrypts the LUKS root image" {
	dialog_yesno() { return 1; }
	partitioner_crypt_tui title vda
	[ "$CRYPTROOT_ENABLE" = no ]
	[ "$INSTALL_IMAGE_DECRYPT" = yes ]
	install_image_is_luks() { return 0; }
	run install_image_mode img
	[ "$output" = decrypt ]
}

@test "TUI: the security key unlock needs no passphrase and is offered only when supported" {
	dialog_yesno() { return 0; }
	install_crypt_defaults() { :; }
	partitioner_ensure_crypt_tools() { return 0; }
	install_security_key_present() { return 0; }
	install_security_key_offered() { return 1; }
	dialog_menu() { [[ " $* " != *" key "* ]] && echo auto; }
	partitioner_crypt_tui title vda
	[ "$CRYPTROOT_SECURITY_KEY" = no ]
	install_security_key_offered() { return 0; }
	dialog_menu() { [[ " $* " == *" key "* ]] && echo key; }
	partitioner_crypt_tui title vda
	[ "$CRYPTROOT_ENABLE" = yes ]
	[ "$CRYPTROOT_SECURITY_KEY" = yes ]
	[ "$CRYPTROOT_AUTOUNLOCK" = yes ]
}

@test "crypt packages: the security key adds its missing packages" {
	dpkg() { echo 'Status: install ok installed'; }
	install_security_key_packages() { echo systemd-cryptsetup; }
	CRYPTROOT_SECURITY_KEY=no
	[ "$(install_crypt_packages)" = "" ]
	CRYPTROOT_SECURITY_KEY=yes
	[ "$(install_crypt_packages)" = systemd-cryptsetup ]
}

@test "security key: offered when the archive has the missing packages" {
	install_security_key_supported() { return 1; }
	install_security_key_packages() { echo systemd-cryptsetup; }
	[[ -f /usr/share/initramfs-tools/hooks/armbian-fido2 ]] || skip "no armbian-fido2 hook here"
	apt-cache() { printf 'systemd-cryptsetup:\n  Installed: (none)\n  Candidate: 259-1\n'; }
	install_security_key_offered
	apt-cache() { printf 'systemd-cryptsetup:\n  Installed: (none)\n  Candidate: (none)\n'; }
	! install_security_key_offered
}

@test "security key: not offered for a non-live image that lacks the packages" {
	install_security_key_supported() { return 1; }
	install_security_key_packages() { echo systemd-cryptsetup; }
	[[ -f /usr/share/initramfs-tools/hooks/armbian-fido2 ]] || skip "no armbian-fido2 hook here"
	apt-cache() { printf 'systemd-cryptsetup:\n  Candidate: 259-1\n'; }
	install_image_source() { echo /srv/armbian.img; }
	install_image_is_live_root() { return 1; }
	install_image_key_ok() { return 1; }
	! install_security_key_offered
}

@test "security key: a non-live image decides, also when the host can unlock" {
	install_security_key_supported() { return 0; }
	install_image_source() { echo /srv/armbian.img; }
	install_image_is_live_root() { return 1; }
	install_image_key_ok() { return 1; }
	run install_security_key_offered
	[ "$status" -ne 0 ]
	install_image_key_ok() { return 0; }
	install_security_key_offered
}

@test "security key: the live root image needs no image check" {
	install_image_is_live_root() { return 0; }
	install_image_is_luks() { return 1; }
	mount() { return 1; }
	install_image_key_ok /run/live/medium/live/filesystem.btrfs
	install_image_is_live_root() { return 1; }
	install_image_is_luks() { return 0; }
	cryptsetup() { return 1; }
	! install_image_key_ok /srv/armbian.img
}

@test "security key: the target must have the FIDO2 unlock" {
	local root="$BATS_TEST_TMPDIR/root"
	mkdir -p "$root/usr/share/initramfs-tools/hooks" "$root/usr/lib/x86_64-linux-gnu/cryptsetup"
	touch "$root/usr/share/initramfs-tools/hooks/armbian-fido2" "$root/usr/lib/x86_64-linux-gnu/libfido2.so.1"
	run install_security_key_target_ok "$root"
	[ "$status" -ne 0 ]
	touch "$root/usr/lib/x86_64-linux-gnu/cryptsetup/libcryptsetup-token-systemd-fido2.so"
	install_security_key_target_ok "$root"
	CRYPTROOT_ENABLE=yes CRYPTROOT_SECURITY_KEY=yes
	rm "$root/usr/lib/x86_64-linux-gnu/libfido2.so.1"
	run install_crypt_configure_target "$root" /dev/null ""
	[ "$status" -ne 0 ]
}

@test "TUI: the gauge shows each security key touch, then the install text" {
	run partitioner_gauge_touch "Installing" <<<$'5\ntouch create\ntouch confirm\ntouch done\n60'
	[ "${lines[0]}" = 5 ]
	[ "${lines[1]}" = XXX ]
	[ "${lines[2]}" = 5 ]
	[[ "$output" == *"Touch the security key: it makes the disk key."* ]]
	[[ "$output" == *"Touch the security key again: it confirms the disk key."* ]]
	[ "${lines[-3]}" = Installing ]
	[ "${lines[-1]}" = 60 ]
}

@test "TUI: a USB stick without a label shows as USB stick" {
	local f; f="$(mktemp)"
	printf '%s\n%s\n' 11111-22222 3f2a91c0-0000 >"$f"
	dialog_msgbox() { :; }
	blkid() { echo /dev/vda2; }
	install_recovery_usb_list() { printf '/dev/sdd2\t\t1000000\n/dev/sde1\tKEYS\t2000000\n'; }
	dialog_menu() { printf '%s|' "$@" >"$BATS_TEST_TMPDIR/menu"; }
	partitioner_recovery_tui title "$f"
	[[ "$(cat "$BATS_TEST_TMPDIR/menu")" == *"|/dev/sdd2|USB stick|/dev/sde1|KEYS|" ]]
	rm -f "$f"
}

@test "CLI: the last of --encrypt and --no-encrypt wins over the environment" {
	CRYPTROOT_ENABLE=yes
	partitioner_cli_install --no-encrypt --target /nonexistent || true
	[ "$CRYPTROOT_ENABLE" = no ]
	[ "$INSTALL_IMAGE_DECRYPT" = yes ]
	partitioner_cli_install --no-encrypt --encrypt --target /nonexistent || true
	[ "$CRYPTROOT_ENABLE" = yes ]
	[ "$INSTALL_IMAGE_DECRYPT" = no ]
}

@test "CLI: --security-key needs --encrypt" {
	run partitioner_cli_install --security-key --target /nonexistent
	[ "$status" -ne 0 ]
	[[ "$output" == *"--security-key needs --encrypt"* ]]
}

@test "security key: --progress names each touch on stdout" {
	systemd-cryptenroll() {
		echo "Initializing FIDO2 credential on security token."
		echo "In order to allow secret key generation, please confirm presence on security token."
		return 1
	}
	INSTALL_KEY_EVENTS=1
	run --separate-stderr install_crypt_security_key /dev/null /dev/null
	[ "$status" -ne 0 ]
	[ "$output" = $'touch create\ntouch confirm\ntouch done' ]
}

@test "security key: a failed enroll names the cause, not the touch" {
	systemd-cryptenroll() {
		echo "Initializing FIDO2 credential on security token."
		echo "Specified device /dev/hidraw2 is not a FIDO2 device."
		return 1
	}
	run --separate-stderr install_crypt_security_key /dev/null /dev/null
	[ "$status" -ne 0 ]
	[ "$stderr" = "Touch the security key: it makes the disk key."$'\n'"The security key was not enrolled: Specified device /dev/hidraw2 is not a FIDO2 device." ]
}

@test "security key: a directory at the recovery key path fails, nothing goes into it" {
	systemd-cryptenroll() { return 0; }
	cryptsetup() { return 0; }
	local dir
	dir="$(mktemp -d)"
	CRYPTROOT_AUTOUNLOCK=yes CRYPTROOT_RECOVERY_KEY_FILE="$dir"
	run --separate-stderr install_crypt_security_key /dev/null /dev/null
	[ "$status" -ne 0 ]
	[ -z "$(ls -A "$dir")" ]
	rmdir "$dir"
}

@test "recovery USB: FAT and exFAT partitions of USB sticks, not the ISO stick or a system disk" {
	# The flat form of lsblk -l: PKNAME names the disk.
	local json='{"blockdevices":[
		{"name": "sda", "pkname": null, "path": "/dev/sda", "type": "disk", "tran": "usb", "fstype": null, "label": null, "size": 8000000000, "mountpoints": [null]},
		{"name": "sda1", "pkname": "sda", "path": "/dev/sda1", "type": "part", "tran": null, "fstype": "vfat", "label": "KEYS", "size": 7999000000, "mountpoints": [null]},
		{"name": "sdb", "pkname": null, "path": "/dev/sdb", "type": "disk", "tran": "usb", "fstype": "iso9660", "label": "ARMBIAN", "size": 4000000000, "mountpoints": [null]},
		{"name": "sdb2", "pkname": "sdb", "path": "/dev/sdb2", "type": "part", "tran": null, "fstype": "vfat", "label": "ESP", "size": 5000000, "mountpoints": [null]},
		{"name": "sdc", "pkname": null, "path": "/dev/sdc", "type": "disk", "tran": "usb", "fstype": null, "label": null, "size": 16000000000, "mountpoints": [null]},
		{"name": "sdc1", "pkname": "sdc", "path": "/dev/sdc1", "type": "part", "tran": null, "fstype": "exfat", "label": "DATA", "size": 15999000000, "mountpoints": ["/media/data"]},
		{"name": "sde", "pkname": null, "path": "/dev/sde", "type": "disk", "tran": "usb", "fstype": null, "label": null, "size": 32000000000, "mountpoints": [null]},
		{"name": "sde1", "pkname": "sde", "path": "/dev/sde1", "type": "part", "tran": null, "fstype": "vfat", "label": null, "size": 500000000, "mountpoints": ["/boot/efi"]},
		{"name": "sde2", "pkname": "sde", "path": "/dev/sde2", "type": "part", "tran": null, "fstype": "ext4", "label": null, "size": 31000000000, "mountpoints": ["/"]},
		{"name": "sdd", "pkname": null, "path": "/dev/sdd", "type": "disk", "tran": "usb", "fstype": null, "label": null, "size": 2000000000, "mountpoints": [null]},
		{"name": "sdd1", "pkname": "sdd", "path": "/dev/sdd1", "type": "part", "tran": null, "fstype": "ext4", "label": null, "size": 1999000000, "mountpoints": [null]},
		{"name": "sdd2", "pkname": "sdd", "path": "/dev/sdd2", "type": "part", "tran": null, "fstype": "exfat", "label": null, "size": 1000000, "mountpoints": [null]},
		{"name": "nvme0n1", "pkname": null, "path": "/dev/nvme0n1", "type": "disk", "tran": "nvme", "fstype": null, "label": null, "size": 512000000000, "mountpoints": [null]},
		{"name": "nvme0n1p1", "pkname": "nvme0n1", "path": "/dev/nvme0n1p1", "type": "part", "tran": null, "fstype": "vfat", "label": null, "size": 500000000, "mountpoints": [null]}]}'
	run _install_recovery_usb_pick <<<"$json"
	[ "$status" -eq 0 ]
	[ "$output" = "$(printf '/dev/sda1\tKEYS\t7999000000\n/dev/sdc1\tDATA\t15999000000\n/dev/sdd2\t\t1000000')" ]
}

@test "recovery USB: refuses a partition that is not offered" {
	install_recovery_usb_list() { printf '/dev/sda1\tKEYS\t1\n'; }
	cryptsetup() { [[ "$1" == isLuks ]]; }
	CRYPTROOT_RECOVERY_KEY=1 run install_recovery_usb /dev/vda3 /dev/sdb1
	[ "$status" -ne 0 ]
	[[ "$output" == *"not a FAT or exFAT partition"* ]]
}

@test "recovery USB: a trailing --luks or --usb gives the usage" {
	install_recovery_usb() { echo "written"; }
	local args
	for args in "--usb /dev/sda1 --luks" "--luks /dev/vda3 --usb /dev/sda1 --luks" "--luks /dev/vda3 --usb /dev/sda1 --usb"; do
		run partitioner_api recovery-usb $args
		[ "$status" -ne 0 ]
		[[ "$output" == *"usage: armbian-install --api recovery-usb"* ]]
		[[ "$output" != *written* ]]
	done
}

@test "recovery USB: the recovery key comes from stdin, not the command line" {
	install_recovery_usb() { echo "key=$CRYPTROOT_RECOVERY_KEY dev=$1 usb=$2"; }
	unset CRYPTROOT_RECOVERY_KEY
	run partitioner_api recovery-usb --luks /dev/vda3 --usb /dev/sda1 <<<"11111-22222"
	[ "$status" -eq 0 ]
	[ "$output" = "key=11111-22222 dev=/dev/vda3 usb=/dev/sda1" ]
}

@test "recovery USB: a second mount of the stick stops the write and drops the new slot" {
	install_recovery_usb_list() { printf '/dev/sda1\tKEYS\t1\n'; }
	local calls="$BATS_TEST_TMPDIR/calls"
	cryptsetup() { echo "cryptsetup $1" >>"$calls"; case "$1" in isLuks|luksAddKey|luksRemoveKey) return 0 ;; luksUUID) echo 12345678-aaaa ;; esac; }
	# Not mounted before; after our mount, a desktop mounts it too, under /media.
	mount() { : >"$BATS_TEST_TMPDIR/mounted"; }
	umount() { echo "umount $*" >>"$calls"; rm -f "$BATS_TEST_TMPDIR/mounted"; }
	findmnt() {
		[[ -e "$BATS_TEST_TMPDIR/mounted" ]] || return 1
		case "$*" in *"-S /dev/sda1"*) printf '/tmp/x\n/media/user/KEYS\n' ;; *OPTIONS*) echo rw,fmask=0077,dmask=0077 ;; esac
	}
	CRYPTROOT_RECOVERY_KEY=1 run install_recovery_usb /dev/vda3 /dev/sda1
	[ "$status" -ne 0 ]
	[[ "$output" == *"was mounted elsewhere"* ]]
	grep -qx "cryptsetup luksRemoveKey" "$calls"
	! grep -q "token import" "$calls"
}
