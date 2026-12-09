#!/usr/bin/env bats
#
# Unit tests for the clone helpers: the copy span from sfdisk JSON, the target
# check and the list of mounts to freeze.

setup() {
	declare -A module_options
	source "${BATS_TEST_DIRNAME}/../../tools/modules/functions/module_install_engine.sh"
	INSTALL_LOG=/dev/null
}

GPT='{"partitiontable":{"label":"gpt","sectorsize":512,"partitions":[
	{"start":2048,"size":20480},{"start":22528,"size":40960}]}}'
DOS='{"partitiontable":{"label":"dos","partitions":[{"start":32768,"size":65536}]}}'

@test "clone span: GPT ends at the last partition" {
	run install_clone_span "$GPT"
	[ "$status" -eq 0 ]
	[ "$output" = "$(( (22528 + 40960) * 512 )) gpt 512" ]
}

@test "clone span: the sector size argument wins (old sfdisk prints none)" {
	run install_clone_span "$DOS" 4096
	[ "$status" -eq 0 ]
	[ "$output" = "$(( (32768 + 65536) * 4096 )) dos 4096" ]
}

@test "clone span: without a sector size, 512" {
	run install_clone_span "$DOS"
	[ "$output" = "$(( (32768 + 65536) * 512 )) dos 512" ]
}

@test "clone span: partitions in any order, the last end counts" {
	run install_clone_span '{"partitiontable":{"label":"dos","partitions":[{"start":90000,"size":10},{"start":2048,"size":4096}]}}' 512
	[ "$output" = "$(( 90010 * 512 )) dos 512" ]
}

@test "clone span: no partitions is an error" {
	run install_clone_span '{"partitiontable":{"label":"gpt","partitions":[]}}' 512
	[ "$status" -eq "$INSTALL_EX_NODEV" ]
	run install_clone_span '' 512
	[ "$status" -eq "$INSTALL_EX_NODEV" ]
}

@test "clone check: a target with the span fits" {
	run install_clone_check 1000 512 1000 512
	[ "$status" -eq 0 ]
}

@test "clone check: a smaller target is refused" {
	run install_clone_check 1000 512 999 512
	[ "$status" -eq "$INSTALL_EX_NOSPACE" ]
}

@test "clone check: the tail (backup GPT) must fit after the span" {
	run install_clone_check 1000 512 1000 512 17408
	[ "$status" -eq "$INSTALL_EX_NOSPACE" ]
	run install_clone_check 1000 512 18408 512 17408
	[ "$status" -eq 0 ]
}

@test "clone check: without a tail (DOS), the exact span fits" {
	run install_clone_check 1000 512 1000 512
	[ "$status" -eq 0 ]
}

@test "clone gpt tail: from the header, 128 entries is 16 KiB + 1 sector" {
	command -v sfdisk >/dev/null || skip "sfdisk not available"
	truncate -s 8M "$BATS_TEST_TMPDIR/g.img"
	printf 'label: gpt\nstart=2048, size=2048\n' | sfdisk -q "$BATS_TEST_TMPDIR/g.img"
	run install_clone_gpt_tail "$BATS_TEST_TMPDIR/g.img" 512
	[ "$status" -eq 0 ]
	[ "$output" -eq $((16384 + 512)) ]
}

@test "clone gpt tail: a larger entry array counts (256 entries)" {
	command -v sfdisk >/dev/null || skip "sfdisk not available"
	truncate -s 8M "$BATS_TEST_TMPDIR/g.img"
	printf 'label: gpt\ntable-length: 256\nstart=2048, size=2048\n' | sfdisk -q "$BATS_TEST_TMPDIR/g.img"
	run install_clone_gpt_tail "$BATS_TEST_TMPDIR/g.img" 512
	[ "$status" -eq 0 ]
	[ "$output" -eq $((32768 + 512)) ]
}

@test "clone gpt tail: no GPT header is an error" {
	truncate -s 1M "$BATS_TEST_TMPDIR/z.img"
	run install_clone_gpt_tail "$BATS_TEST_TMPDIR/z.img" 512
	[ "$status" -eq "$INSTALL_EX_NODEV" ]
}

@test "clone check: another sector size is refused (4Kn)" {
	run install_clone_check 1000 512 99999 4096
	[ "$status" -eq "$INSTALL_EX_USAGE" ]
}

@test "clone mounts: a mount shown twice is frozen once" {
	# An LV over two partitions of the disk: lsblk shows / under both.
	run install_clone_mounts /dev/x $'/boot/efi\n/\n/\n'
	[ "$status" -eq 0 ]
	[ "${lines[0]}" = "/boot/efi" ]
	[ "${lines[1]}" = "/" ]
	[ "${#lines[@]}" -eq 2 ]
}

@test "clone mounts: deepest first, no swap, no empty lines" {
	run install_clone_mounts /dev/x $'\n/\n/boot\n[SWAP]\n/boot/efi\n'
	[ "$status" -eq 0 ]
	[ "${lines[0]}" = "/boot/efi" ]
	[ "${lines[1]}" = "/boot" ]
	[ "${lines[2]}" = "/" ]
	[ "${#lines[@]}" -eq 3 ]
}

@test "clone mounts: lsblk escapes a space as \\x20" {
	run install_clone_mounts /dev/x '/media/my\x20disk'
	[ "$output" = "/media/my disk" ]
}

@test "clone mounts: a failed lsblk is an error" {
	lsblk() { return 32; }
	run install_clone_mounts /dev/x
	[ "$status" -eq "$INSTALL_EX_USAGE" ]
}

@test "clone mounts: a disk without mounts gives no lines" {
	lsblk() { printf '\n\n'; }
	run install_clone_mounts /dev/x
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "clone mounts: no mounts is a success also with pipefail" {
	set -o pipefail
	run install_clone_mounts /dev/x $'[SWAP]\n'
	set +o pipefail
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "clone copy: the first percentage comes before dd reports, once" {
	blockdev() { :; }
	stdbuf() { shift; "$@"; }
	dd() { printf '%s\r' "0 bytes copied" "524288 bytes copied" "1048576 bytes copied" >&2; }
	run install_clone_copy /dev/null /dev/null 1048576 1 0 90
	[ "$status" -eq 0 ]
	[ "$output" = $'0\n45\n90' ]
}

@test "clone copy: each percentage comes when dd reports it, not at the end" {
	blockdev() { :; }
	dd() { printf '%s\r' "524288 bytes copied" >&2; sleep 2; printf '%s\r' "1048576 bytes copied" >&2; }
	# The real stdbuf: without it, tr buffers its output.
	# The second line must come within 1 s: dd reports 45 % before its pause.
	# The reader closes the pipe after two lines. The CI runner ignores SIGPIPE:
	# the next echo then prints a write error to stderr. Drop it.
	first_two() { install_clone_copy /dev/null /dev/null 1048576 1 0 90 2>/dev/null | { read -r a; read -r -t 1 b; echo "$a $b"; }; }
	run first_two
	[ "$output" = "0 45" ]
}

# A GPT source of 8 MiB, copied up to its last partition to <size>: the copy names
# the last sector of the source.
_gpt_copy() {
	command -v sfdisk >/dev/null || skip "sfdisk not available"
	src="$BATS_TEST_TMPDIR/src.img" img="$BATS_TEST_TMPDIR/dst.img"
	truncate -s 8M "$src"
	printf 'label: gpt\nstart=2048, size=2048, type=uefi\nstart=4096, size=2048, type=linux\n' | sfdisk -q "$src"
	truncate -s "$1" "$img"
	dd if="$src" of="$img" bs=512 count=6144 conv=notrunc 2>/dev/null
	blockdev() {
		case "$1" in
			--getss) echo 512 ;;
			--getsz) echo $(($(stat -c %s "${@: -1}") / 512)) ;;
		esac
	}
}

@test "clone table: the GPT ends at the last sector of a smaller target" {
	local src img
	_gpt_copy 4M
	install_partuuid_refs() { return 0; }
	[ "$(install_gpt_alt_lba "$img")" = 16383 ]
	install_clone_fix_table "$src" "$img" gpt
	[ "$(install_gpt_alt_lba "$img")" = 8191 ]
	# The same partitions, new GUIDs.
	[ "$(sfdisk -d "$src" | grep -oE 'start=[^,]*, size=[^,]*, type=[^,]*')" = "$(sfdisk -d "$img" | grep -oE 'start=[^,]*, size=[^,]*, type=[^,]*')" ]
	[ "$(sfdisk -d "$src" | grep label-id)" != "$(sfdisk -d "$img" | grep label-id)" ]
	[ "$(sfdisk --part-uuid "$src" 2)" != "$(sfdisk --part-uuid "$img" 2)" ]
}

@test "clone table: a PARTUUID that the system names stays" {
	local src img
	_gpt_copy 12M
	local keep; keep="$(sfdisk --part-uuid "$src" 2 | tr 'A-F' 'a-f')"
	install_partuuid_refs() { echo "$keep"; }
	install_clone_fix_table "$src" "$img" gpt
	[ "$(sfdisk --part-uuid "$img" 2)" = "$(sfdisk --part-uuid "$src" 2)" ]
	[ "$(sfdisk --part-uuid "$img" 1)" != "$(sfdisk --part-uuid "$src" 1)" ]
}

@test "clone table: no UEFI boot entries: the partition GUIDs stay" {
	local src img
	_gpt_copy 12M
	install_partuuid_refs() { return 1; }
	install_clone_fix_table "$src" "$img" gpt
	[ "$(sfdisk --part-uuid "$img" 1)" = "$(sfdisk --part-uuid "$src" 1)" ]
	[ "$(sfdisk --part-uuid "$img" 2)" = "$(sfdisk --part-uuid "$src" 2)" ]
	[ "$(sfdisk -d "$src" | grep label-id)" != "$(sfdisk -d "$img" | grep label-id)" ]
}

@test "clone table: the refs file wins" {
	local src img
	_gpt_copy 12M
	local refs="$BATS_TEST_TMPDIR/refs"
	sfdisk --part-uuid "$src" 1 | tr 'A-F' 'a-f' >"$refs"
	install_partuuid_refs() { echo none; }
	install_clone_fix_table "$src" "$img" gpt "$refs"
	[ "$(sfdisk --part-uuid "$img" 1)" = "$(sfdisk --part-uuid "$src" 1)" ]
	[ "$(sfdisk --part-uuid "$img" 2)" != "$(sfdisk --part-uuid "$src" 2)" ]
}

@test "clone ids: drop the disk GUID and the GUIDs not named" {
	local table='label: gpt
label-id: 11111111-1111-1111-1111-111111111111
/dev/x1 : start=2048, size=2048, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, uuid=AAAAAAAA-0000-0000-0000-000000000001, name="efi"
/dev/x2 : start=4096, size=2048, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, uuid=BBBBBBBB-0000-0000-0000-000000000002, name="rootfs"'
	run install_clone_new_ids "bbbbbbbb-0000-0000-0000-000000000002" <<<"$table"
	[ "$status" -eq 0 ]
	[[ "$output" != *label-id* ]]
	[[ "$output" != *AAAAAAAA* ]]
	[[ "$output" == *"type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, name=\"efi\""* ]]
	[[ "$output" == *"uuid=BBBBBBBB-0000-0000-0000-000000000002"* ]]
}

@test "clone table: the GPT ends at the last sector of a bigger target" {
	local src img
	_gpt_copy 12M
	install_clone_fix_table "$src" "$img" gpt
	[ "$(install_gpt_alt_lba "$img")" = 24575 ]
}

@test "clone table: a lost GPT write is an error, after a second write" {
	local src img
	_gpt_copy 4M
	INSTALL_LOG="$BATS_TEST_TMPDIR/install.log"
	sfdisk() {
		if [[ "$1" == -d ]]; then command sfdisk "$@"; else cat >/dev/null; echo write >>"$BATS_TEST_TMPDIR/tries"; fi
	}
	run install_clone_fix_table "$src" "$img" gpt
	[ "$status" -eq "$INSTALL_EX_PARTITION" ]
	[ "$(wc -l <"$BATS_TEST_TMPDIR/tries")" -eq 2 ]
	grep -q "can be faulty" "$INSTALL_LOG"
}
