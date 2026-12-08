#!/usr/bin/env bats
#
# Integration test for install_run_clone on loop devices: a mounted source with a
# file, copied while frozen, to a larger target. Needs root (losetup, fsfreeze).

setup() {
	declare -A module_options
	source "${BATS_TEST_DIRNAME}/../../tools/modules/functions/module_install_engine.sh"
	INSTALL_LOG="$BATS_TEST_TMPDIR/install.log"
	if [[ "$(id -u)" -ne 0 ]]; then skip "needs root for losetup"; fi
	for t in losetup sfdisk fsfreeze mkfs.ext4 cmp; do command -v "$t" >/dev/null || skip "$t not available"; done
	truncate -s 64M "$BATS_TEST_TMPDIR/src.img"
	truncate -s 128M "$BATS_TEST_TMPDIR/dst.img"
	truncate -s 16M "$BATS_TEST_TMPDIR/small.img"
	SRC="$(losetup -f --show -P "$BATS_TEST_TMPDIR/src.img")"
	DST="$(losetup -f --show -P "$BATS_TEST_TMPDIR/dst.img")"
	SMALL="$(losetup -f --show -P "$BATS_TEST_TMPDIR/small.img")"
	mkdir -p "$BATS_TEST_TMPDIR/src" "$BATS_TEST_TMPDIR/efi" "$BATS_TEST_TMPDIR/dst"
}

teardown() {
	local d
	# A failed test: show the clone log, it holds the error.
	if [[ -z "${BATS_TEST_COMPLETED:-}" && -s "${INSTALL_LOG:-}" ]]; then sed 's/^/# log: /' "$INSTALL_LOG" >&3; fi
	for d in efi src dst; do
		mountpoint -q "$BATS_TEST_TMPDIR/$d" 2>/dev/null && { fsfreeze -u "$BATS_TEST_TMPDIR/$d" 2>/dev/null; umount "$BATS_TEST_TMPDIR/$d"; }
	done
	for d in "${SRC:-}" "${DST:-}" "${SMALL:-}" "${SMALL48:-}"; do [[ -n "$d" ]] && losetup -d "$d" 2>/dev/null; done
	true
}

_source() {
	# _source <gpt|dos>: two partitions, ext4 on the second, mounted, with a file.
	if [[ "$1" == gpt ]]; then
		printf 'label: gpt\nstart=2048, size=8192, type=uefi\nstart=10240, size=81920, type=linux\n' | sfdisk -q "$SRC"
	else
		printf 'label: dos\nstart=2048, size=8192, type=c\nstart=10240, size=81920, type=83\n' | sfdisk -q "$SRC"
	fi
	partx -u "$SRC" 2>/dev/null || true
	mkfs.ext4 -q -F "${SRC}p2"
	mount "${SRC}p2" "$BATS_TEST_TMPDIR/src"
	head -c 4M /dev/urandom >"$BATS_TEST_TMPDIR/src/data"
	# vfat, as the EFI partition: it cannot freeze.
	if command -v mkfs.vfat >/dev/null; then
		mkfs.vfat "${SRC}p1" >/dev/null
		mount "${SRC}p1" "$BATS_TEST_TMPDIR/efi"
		echo efi >"$BATS_TEST_TMPDIR/efi/file"
	fi
}

_install_clone_mounts_for_test() {
	mountpoint -q "$BATS_TEST_TMPDIR/efi" && echo "$BATS_TEST_TMPDIR/efi"
	echo "$BATS_TEST_TMPDIR/src"
}

@test "clone: old blocks in the page cache of the whole disk do not reach the copy" {
	_source gpt
	install_clone_mounts() { _install_clone_mounts_for_test; }
	# Fill the cache of the whole disk, then write through the partition device.
	cat "$SRC" >/dev/null
	head -c 8M /dev/urandom >"$BATS_TEST_TMPDIR/src/late"
	sync
	# No compare: it would find the difference, but the copy must be right.
	run install_run_clone "$SRC" "$DST" 0 1
	[ "$status" -eq 0 ]
	partx -u "$DST" 2>/dev/null || true
	mount -o ro "${DST}p2" "$BATS_TEST_TMPDIR/dst"
	cmp "$BATS_TEST_TMPDIR/src/late" "$BATS_TEST_TMPDIR/dst/late"
}

@test "clone: GPT source to a larger target, consistent and bootable table" {
	_source gpt
	install_clone_mounts() { _install_clone_mounts_for_test; }
	run install_run_clone "$SRC" "$DST" 1 1
	[ "$status" -eq 0 ]
	[ "${lines[-1]}" = "100" ]
	# The source is writable again: no frozen or read-only filesystem left.
	timeout 10 touch "$BATS_TEST_TMPDIR/src/after"
	if mountpoint -q "$BATS_TEST_TMPDIR/efi"; then timeout 10 touch "$BATS_TEST_TMPDIR/efi/after"; fi
	# The backup GPT is at the end of the larger target.
	run sfdisk --verify "$DST"
	[ "$status" -eq 0 ]
	[[ "$output" != *"not on the end"* ]]
	partx -u "$DST" 2>/dev/null || true
	mount -o ro "${DST}p2" "$BATS_TEST_TMPDIR/dst"
	cmp "$BATS_TEST_TMPDIR/src/data" "$BATS_TEST_TMPDIR/dst/data"
}

@test "clone: GPT source to a smaller target, the table names the target size" {
	_source gpt
	install_clone_mounts() { _install_clone_mounts_for_test; }
	# 48 MiB: the last partition of the 64 MiB source ends at 45 MiB.
	truncate -s 48M "$BATS_TEST_TMPDIR/small48.img"
	SMALL48="$(losetup -f --show -P "$BATS_TEST_TMPDIR/small48.img")"
	local small="$SMALL48"
	run install_run_clone "$SRC" "$small" 1 1
	fsfreeze -u "$BATS_TEST_TMPDIR/src" 2>/dev/null || true
	[ "$status" -eq 0 ]
	[ "$(install_gpt_alt_lba "$small")" = "$(($(blockdev --getsz "$small") - 1))" ]
	run sfdisk --verify "$small"
	[ "$status" -eq 0 ]
	partx -u "$small" 2>/dev/null || true
	mount -o ro "${small}p2" "$BATS_TEST_TMPDIR/dst"
	cmp "$BATS_TEST_TMPDIR/src/data" "$BATS_TEST_TMPDIR/dst/data"
}

@test "clone: MBR source, without the compare" {
	_source dos
	install_clone_mounts() { _install_clone_mounts_for_test; }
	run install_run_clone "$SRC" "$DST" 0 1
	[ "$status" -eq 0 ]
	partx -u "$DST" 2>/dev/null || true
	mount -o ro "${DST}p2" "$BATS_TEST_TMPDIR/dst"
	cmp "$BATS_TEST_TMPDIR/src/data" "$BATS_TEST_TMPDIR/dst/data"
}

@test "clone: a read-only source mount stays read-only" {
	_source gpt
	mountpoint -q "$BATS_TEST_TMPDIR/efi" || skip "mkfs.vfat not available"
	mount -o remount,ro "$BATS_TEST_TMPDIR/efi"
	install_clone_mounts() { _install_clone_mounts_for_test; }
	run install_run_clone "$SRC" "$DST" 0 1
	[ "$status" -eq 0 ]
	[[ ",$(findmnt -no OPTIONS --mountpoint "$BATS_TEST_TMPDIR/efi")," == *,ro,* ]]
	timeout 10 touch "$BATS_TEST_TMPDIR/src/after"
}

@test "clone: a read-only bind of a writable filesystem is frozen" {
	_source gpt
	mkdir -p "$BATS_TEST_TMPDIR/bind"
	mount --bind -o ro "$BATS_TEST_TMPDIR/src" "$BATS_TEST_TMPDIR/bind"
	install_clone_mounts() { echo "$BATS_TEST_TMPDIR/bind"; }
	fsfreeze() { echo "$*" >>"$BATS_TEST_TMPDIR/calls"; command fsfreeze "$@"; }
	run install_run_clone "$SRC" "$DST" 0 1
	unset -f fsfreeze
	umount "$BATS_TEST_TMPDIR/bind"
	[ "$status" -eq 0 ]
	grep -qx -- "-f $BATS_TEST_TMPDIR/bind" "$BATS_TEST_TMPDIR/calls"
}

@test "clone: a GPT target without room for a large backup table is refused" {
	printf 'label: gpt\ntable-length: 256\nstart=2048, size=8192\nstart=10240, size=81920\n' | sfdisk -q "$SRC"
	# The span plus 16 KiB and one sector: enough for 128 entries, not for 256.
	truncate -s $(((10240 + 81920) * 512 + 16384 + 512)) "$BATS_TEST_TMPDIR/tight.img"
	TIGHT="$(losetup -f --show "$BATS_TEST_TMPDIR/tight.img")"
	install_clone_mounts() { :; }
	run install_run_clone "$SRC" "$TIGHT" 0 1
	losetup -d "$TIGHT"
	[ "$status" -eq "$INSTALL_EX_NOSPACE" ]
	[ -z "$(sfdisk -d "$BATS_TEST_TMPDIR/tight.img" 2>/dev/null)" ]
}

@test "clone: a failed mount list stops before the copy" {
	_source gpt
	install_clone_mounts() { return "$INSTALL_EX_USAGE"; }
	run install_run_clone "$SRC" "$DST" 0 1
	[ "$status" -eq "$INSTALL_EX_USAGE" ]
	# The target is untouched: no partition table.
	[ -z "$(sfdisk -d "$DST" 2>/dev/null)" ]
}

@test "clone: a failed thaw is an error and keeps the log in /run" {
	_source gpt
	install_clone_mounts() { echo "$BATS_TEST_TMPDIR/src"; }
	fsfreeze() { [[ "$1" == -u ]] && { echo "thaw failed: test" >&2; return 1; }; command fsfreeze "$@"; }
	run install_run_clone "$SRC" "$DST" 0 1
	unset -f fsfreeze
	fsfreeze -u "$BATS_TEST_TMPDIR/src"
	[ "$status" -eq "$INSTALL_EX_TRANSFER" ]
	[[ "$output" == *"still frozen or read-only: $BATS_TEST_TMPDIR/src"* ]]
}

@test "clone: a failed thaw is an error also without the recovery file" {
	_source gpt
	install_clone_mounts() { echo "$BATS_TEST_TMPDIR/src"; }
	mktemp() { [[ "$*" == *stuck* ]] && return 1; command mktemp "$@"; }
	fsfreeze() { [[ "$1" == -u ]] && { echo "thaw failed: test" >&2; return 1; }; command fsfreeze "$@"; }
	run install_run_clone "$SRC" "$DST" 0 1
	unset -f fsfreeze mktemp
	fsfreeze -u "$BATS_TEST_TMPDIR/src"
	[ "$status" -eq "$INSTALL_EX_TRANSFER" ]
	[[ "$output" == *"still frozen or read-only: a source filesystem"* ]]
}

@test "clone cli: a system on UFS is refused before any copy" {
	_source gpt
	source "${BATS_TEST_DIRNAME}/../../tools/modules/system/module_partitioner.sh"
	partitioner_root_disks() { echo "${SRC#/dev/}"; }
	install_ufs_host_of() { [[ "$1" == "${SRC#/dev/}" ]] && echo 0; }
	findmnt() { [[ "$*" == *FSTYPE* ]] && echo ext4; }
	run partitioner_cli_clone --target "$DST" --yes
	[ "$status" -eq "$INSTALL_EX_USAGE" ]
	[[ "$output" == *"on UFS"* ]]
	[ -z "$(sfdisk -d "$DST" 2>/dev/null)" ]
	run partitioner_api clone-size
	[ "$status" -eq "$INSTALL_EX_USAGE" ]
}

@test "clone cli: a failed disk lookup or a root on two disks is refused before any copy" {
	_source gpt
	source "${BATS_TEST_DIRNAME}/../../tools/modules/system/module_partitioner.sh"
	partitioner_root_disk() { echo "${SRC#/dev/}"; }
	partitioner_root_disks() { return 1; }
	findmnt() { [[ "$*" == *FSTYPE* ]] && echo ext4; }
	run partitioner_cli_clone --target "$DST" --yes
	[ "$status" -eq "$INSTALL_EX_NODEV" ]
	[[ "$output" == *"cannot find the disk"* ]]
	partitioner_root_disks() { printf '%s\nsdz\n' "${SRC#/dev/}"; }
	run partitioner_cli_clone --target "$DST" --yes
	[ "$status" -eq "$INSTALL_EX_USAGE" ]
	[[ "$output" == *"several disks"* ]]
	[ -z "$(sfdisk -d "$DST" 2>/dev/null)" ]
}

@test "clone: a too small target is refused before any freeze" {
	_source gpt
	install_clone_mounts() { _install_clone_mounts_for_test; }
	run install_run_clone "$SRC" "$SMALL" 0 1
	[ "$status" -eq "$INSTALL_EX_NOSPACE" ]
	timeout 10 touch "$BATS_TEST_TMPDIR/src/after"
}

@test "clone: the source disk as target is refused" {
	_source gpt
	run install_run_clone "$SRC" "$SRC" 0 1
	[ "$status" -eq "$INSTALL_EX_USAGE" ]
}
