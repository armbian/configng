#!/usr/bin/env bats
#
# Unit tests for "module_armbian_firmware list": the kernel JSON that
# graphical frontends read.

setup() {
	declare -gA module_options
	source "${BATS_TEST_DIRNAME}/../../tools/modules/system/module_armbian_firmware.sh"
	FIXTURE="${BATS_TEST_DIRNAME}/fixtures/kernel-packages.txt"
	LINUXFAMILY=x86 BRANCH=current KERNELPKG_LINUXFAMILY=x86
	update_kernel_env() { :; }
	apt-mark() { :; }
	dpkg() { :; }
	# Print the stanzas of the asked packages, and the installed one again, as apt-cache does.
	apt-cache() {
		shift
		local p
		for p; do awk -v RS= -v ORS='\n\n' -v p="$p" '$0 ~ "^Package: " p "\n"' "$FIXTURE"; done
		printf 'Package: linux-image-current-x86\nVersion: 26.11.4\nArmbian-Kernel-Version: 6.18.65\n\n'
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
