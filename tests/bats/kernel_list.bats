#!/usr/bin/env bats
#
# Unit tests for "module_armbian_firmware list": the kernel JSON that
# graphical frontends read.

setup() {
	declare -gA module_options
	# The apt pin of a kernel switch: not the one of the host.
	_ARMBIAN_FIRMWARE_POLICY="${BATS_TEST_TMPDIR}/armbian-upgrade-policy"
	source "${BATS_TEST_DIRNAME}/../../tools/modules/system/module_armbian_firmware.sh"
	FIXTURE="${BATS_TEST_DIRNAME}/fixtures/kernel-packages.txt"
	LINUXFAMILY=x86 BRANCH=current KERNELPKG_LINUXFAMILY=x86
	update_kernel_env() { :; }
	apt-mark() { :; }
	dpkg() { :; }
	# show: the stanzas of the asked packages, and the installed one again, as apt-cache does.
	# madison: only the versions of the fixture, which the repositories publish.
	INSTALLED=$'Package: linux-image-current-x86\nVersion: 26.11.4\nArmbian-Kernel-Version: 6.18.65\n\n'
	apt-cache() {
		local cmd=$1 p
		shift
		for p; do
			if [[ $cmd == madison ]]; then
				awk -v RS= -v p="$p" '$0 ~ "^Package: " p "\n" {split($0, f, "\n"); sub("Version: ", "", f[2]); print p " | " f[2] " | http://repo main amd64 Packages"}' "$FIXTURE"
			else
				awk -v RS= -v ORS='\n\n' -v p="$p" '$0 ~ "^Package: " p "\n"' "$FIXTURE"
			fi
		done
		[[ $cmd == show ]] && printf '%s' "$INSTALLED"
	}
	dpkg-query() { printf 'ii \tlinux-image-current-x86\t26.11.4\t6.18.65\n'; }
}

@test "list: branches in order, versions newest first" {
	run module_armbian_firmware list
	[ "$status" -eq 0 ]
	[ "$(jq -c '[.branches[].branch]' <<<"$output")" = '["legacy","current","edge"]' ]
	[ "$(jq -c '[.branches[1].versions[].version]' <<<"$output")" = '["26.11.6","26.11.4","26.8.14"]' ]
	[ "$(jq -r '.branches[2].versions[0].linux' <<<"$output")" = "7.3.8" ]
}

@test "list: the installed kernel is reported and marked once" {
	run module_armbian_firmware list
	[ "$(jq -c .installed <<<"$output")" = '{"package":"linux-image-current-x86","branch":"current","version":"26.11.4","linux":"6.18.65"}' ]
	[ "$(jq -c '[.branches[].versions[] | select(.installed) | .version]' <<<"$output")" = '["26.11.4"]' ]
	[ "$(jq -r .held <<<"$output")" = "false" ]
}

@test "list: no installed kernel gives null" {
	dpkg-query() { :; }
	run module_armbian_firmware list
	[ "$(jq -r .installed <<<"$output")" = "null" ]
	[ "$(jq -c '[.branches[].versions[] | select(.installed)]' <<<"$output")" = '[]' ]
}

@test "list: rk35xx uses rk35xx for vendor and rockchip64 for current and edge" {
	BOARDFAMILY=rk35xx LINUXFAMILY=rk35xx
	run _armbian_firmware_kernel_packages legacy,vendor,current,edge
	[ "$output" = $'linux-image-vendor-rk35xx\nlinux-image-current-rockchip64\nlinux-image-edge-rockchip64' ]
}

@test "list: held kernels are reported" {
	apt-mark() { [[ "$1" == showhold ]] && echo linux-image-current-x86; }
	run module_armbian_firmware list
	[ "$(jq -r .held <<<"$output")" = "true" ]
}

@test "list: an installed version that no repository publishes is not offered" {
	INSTALLED=$'Package: linux-image-current-x86\nVersion: 26.11.9\nArmbian-Kernel-Version: 6.18.70\n\n'
	dpkg-query() { printf 'ii \tlinux-image-current-x86\t26.11.9\t6.18.70\n'; }
	run module_armbian_firmware list
	[ "$(jq -r .installed.version <<<"$output")" = "26.11.9" ]
	[ "$(jq -c '[.branches[1].versions[].version]' <<<"$output")" = '["26.11.6","26.11.4","26.8.14"]' ]
	[ "$(jq -c '[.branches[].versions[] | select(.installed)]' <<<"$output")" = '[]' ]
}

@test "list update: a failed refresh returns 1 and no JSON" {
	apt_operation_progress() { return 1; }
	run module_armbian_firmware list update
	[ "$status" -eq 1 ]
	[ -z "$(jq -c . <<<"$output" 2>/dev/null)" ]
}

@test "list update: the refresh fails on any apt error, also offline" {
	apt_operation_progress() { [[ "$*" == "update --error-on=any" ]] && echo called >"$BATS_TEST_TMPDIR/refresh"; }
	run module_armbian_firmware list update
	[ "$status" -eq 0 ]
	[ "$(cat "$BATS_TEST_TMPDIR/refresh")" = called ]
	[ "$(jq -r .installed.branch <<<"$output")" != null ]
}

@test "download: the packages of the branch go to the apt cache, no install" {
	apt-get() { echo "$*" >> "${BATS_TEST_TMPDIR}/apt-get"; }
	run module_armbian_firmware download edge
	[ "$status" -eq 0 ]
	[ "$(cat "${BATS_TEST_TMPDIR}/apt-get")" = "-o DPkg::Lock::Timeout=600 install --download-only --allow-downgrades -y --reinstall linux-image-edge-x86" ]
	# The pin applies during the download, then goes.
	[ ! -e "${_ARMBIAN_FIRMWARE_POLICY}" ]
}

@test "download: a failed download tries 3 times, then returns 1" {
	apt-get() { echo x >> "${BATS_TEST_TMPDIR}/apt-get"; echo "E: no network" >&2; return 100; }
	sleep() { :; }
	run module_armbian_firmware download edge
	[ "$status" -eq 1 ]
	[ "$(wc -l < "${BATS_TEST_TMPDIR}/apt-get")" -eq 3 ]
	[[ "$output" == *"E: no network"* ]]
}

@test "download: no branch or a branch without packages returns 1" {
	apt-get() { echo x >> "${BATS_TEST_TMPDIR}/apt-get"; }
	run module_armbian_firmware download
	[ "$status" -eq 1 ]
	run module_armbian_firmware download vendor
	[ "$status" -eq 1 ]
	[ ! -e "${BATS_TEST_TMPDIR}/apt-get" ]
}
