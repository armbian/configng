#!/usr/bin/env bats
#
# Unit tests for the desktop switch: the old desktop goes, the packages
# that the new desktop needs stay. A fake apt keeps the installed
# packages, the manual marks and the dependencies in files.
# Dependencies: "pkg a|b c" — pkg needs (a or b) and c.

setup() {
	declare -gA module_options
	source "${BATS_TEST_DIRNAME}/../../tools/modules/desktops/module_desktops.sh"
	desktops_dir="${BATS_TEST_DIRNAME}/../../tools/modules/desktops"
	INSTALLED="$BATS_TEST_TMPDIR/installed"
	MANUAL="$BATS_TEST_TMPDIR/manual"
	DEPS="$BATS_TEST_TMPDIR/deps"
	PURGED="$BATS_TEST_TMPDIR/purged"
	MANIFEST="$BATS_TEST_TMPDIR/gnome.packages"
	: >"$INSTALLED"; : >"$MANUAL"; : >"$DEPS"; : >"$PURGED"

	dpkg-query() {
		local p
		if [[ $# -eq 2 ]]; then
			sed 's/^/installed /' "$INSTALLED"
			return 0
		fi
		local rc=0
		for p in "${@:3}"; do
			if grep -qx "$p" "$INSTALLED"; then echo "installed $p"; else rc=1; fi
		done
		return "$rc"
	}
	apt-mark() {
		local cmd="$1" p
		shift
		case "$cmd" in
			manual) for p; do grep -qx "$p" "$MANUAL" || echo "$p" >>"$MANUAL"; done ;;
		esac
		return 0
	}
	# apt-cache depends: the network stack query gets nothing.
	apt-cache() {
		local p g m first
		for p in "$@"; do
			[[ "$p" == -* || "$p" == depends ]] && continue
			grep -q "^$p\( \|\$\)" "$DEPS" || continue
			echo "$p"
			for g in $(awk -v p="$p" '$1 == p { $1 = ""; print }' "$DEPS"); do
				IFS='|' read -r -a m <<< "$g"
				for (( first = 0; first < ${#m[@]}; first++ )); do
					if (( first < ${#m[@]} - 1 )); then echo " |Depends: ${m[first]}"; else echo "  Depends: ${m[first]}"; fi
				done
			done
		done
	}
	# apt-get -s purge: the list, then every installed package with a
	# dependency group that only removed or missing packages satisfy.
	apt-get() {
		local -a args=() m
		local -A gone=()
		local p g ok changed=1 sim=0
		for p; do
			case "$p" in -s) sim=1 ;; -*|purge) ;; *) args+=("$p"); gone[$p]=1 ;; esac
		done
		while (( changed )); do
			changed=0
			while read -r p; do
				[[ -n "${gone[$p]:-}" ]] && continue
				for g in $(awk -v p="$p" '$1 == p { $1 = ""; print }' "$DEPS"); do
					IFS='|' read -r -a m <<< "$g"
					ok=0
					for g in "${m[@]}"; do
						grep -qx "$g" "$INSTALLED" && [[ -z "${gone[$g]:-}" ]] && { ok=1; break; }
					done
					(( ok )) || { gone[$p]=1; changed=1; break; }
				done
			done <"$INSTALLED"
		done
		for p in "${!gone[@]}"; do
			grep -qx "$p" "$INSTALLED" || continue
			if (( sim )); then echo "Purg $p [1.0]"; else echo "$p" >>"$PURGED"; sed -i "/^${p}\$/d" "$INSTALLED"; fi
		done
		return 0
	}
}

# GNOME brought gtk, polkit and xorg. XFCE came later and uses them.
# update-manager (from the common list) needs gnome-shell or mate-polkit.
gnome_then_xfce() {
	printf '%s\n' base gnome-shell gdm3 libmutter gtk xorg polkit update-manager xfce4 mate-polkit lightdm >"$INSTALLED"
	printf '%s\n' base gnome-shell gdm3 xorg update-manager xfce4 mate-polkit lightdm >"$MANUAL"
	printf '%s\n' "gnome-shell libmutter gtk polkit" "gdm3 gnome-shell" "xfce4 gtk" "mate-polkit polkit gtk" \
		"update-manager gnome-shell|mate-polkit gtk" >"$DEPS"
	printf '%s\n' gnome-shell gdm3 libmutter gtk xorg polkit update-manager >"$MANIFEST"
}

@test "unused: the old desktop goes, the shared dependencies of the new desktop stay" {
	gnome_then_xfce
	run _module_desktops_switch_unused "$MANIFEST" xfce4 mate-polkit lightdm update-manager
	[ "$status" -eq 0 ]
	[ "$(sort <<< "$output" | xargs)" = "gdm3 gnome-shell libmutter xorg" ]
}

@test "unused: an OR dependency with another installed alternative does not keep the old desktop" {
	gnome_then_xfce
	# update-manager is not in the list of the new desktop: it stays because
	# nothing removes it, and mate-polkit satisfies it.
	run _module_desktops_switch_unused "$MANIFEST" xfce4 mate-polkit lightdm
	[ "$status" -eq 0 ]
	[[ " $(xargs <<< "$output") " == *" gnome-shell "* ]]
	[[ " $(xargs <<< "$output") " == *" update-manager "* ]]
}

@test "unused: an OR dependency without another alternative keeps the old package" {
	gnome_then_xfce
	sed -i '/^mate-polkit$/d' "$INSTALLED"
	sed -i '/^mate-polkit /d' "$DEPS"
	run _module_desktops_switch_unused "$MANIFEST" xfce4 lightdm update-manager
	[ "$status" -eq 0 ]
	[ "$(sort <<< "$output" | xargs)" = "gdm3 xorg" ]
}

@test "unused: a package in the list of the new desktop stays, with a manual mark" {
	gnome_then_xfce
	sed -i '/^xorg$/d' "$MANUAL"
	run _module_desktops_switch_unused "$MANIFEST" xfce4 mate-polkit lightdm update-manager xorg
	[ "$(sort <<< "$output" | xargs)" = "gdm3 gnome-shell libmutter" ]
	grep -qx xorg "$MANUAL"
}

@test "unused: the purge of the result takes no other package" {
	gnome_then_xfce
	run _module_desktops_switch_unused "$MANIFEST" xfce4 mate-polkit lightdm
	[ "$status" -eq 0 ]
	mapfile -t list <<< "$output"
	apt-get -y purge "${list[@]}"
	grep -qx gdm3 "$PURGED"
	for p in base xfce4 mate-polkit lightdm gtk polkit; do grep -qx "$p" "$INSTALLED"; done
}

@test "unused: a manifest that cannot be read is an error" {
	gnome_then_xfce
	mkdir "$BATS_TEST_TMPDIR/dir.packages"
	run _module_desktops_switch_unused "$BATS_TEST_TMPDIR/dir.packages" xfce4
	[ "$status" -eq 1 ]
	[[ "$output" == *"cannot read"* ]]
}

@test "unused: a package of the manifest that is not installed is skipped" {
	gnome_then_xfce
	expected=$(_module_desktops_switch_unused "$MANIFEST" xfce4 mate-polkit lightdm | sort)
	gnome_then_xfce
	echo old-pkg >>"$MANIFEST"
	run _module_desktops_switch_unused "$MANIFEST" xfce4 mate-polkit lightdm
	[ "$status" -eq 0 ]
	[ "$(sort <<< "$output")" = "$expected" ]
}

@test "unused: no manifest, nothing to remove" {
	run _module_desktops_switch_unused "$BATS_TEST_TMPDIR/none.packages" xfce4
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "unused: a provided package that the old desktop satisfies gets a replacement" {
	# blueman needs notification-daemon, a real package that gnome-shell
	# provides. The install of the new desktop kept gnome-shell for it.
	printf '%s\n' base gnome-shell blueman xfce4 >"$INSTALLED"
	printf '%s\n' gnome-shell >"$MANIFEST"
	: >"$DEPS"
	apt-cache() {
		case "$1" in
			policy) echo "  Candidate: 1.0" ;;
			*) [[ " $* " == *" blueman "* ]] && printf '%s\n' blueman "  Depends: notification-daemon" "    gnome-shell" "    xfce4-notifyd" ;;
		esac
	}
	apt-get() { [[ " $* " == *" gnome-shell "* ]] && printf '%s\n' "Purg gnome-shell [1]" "Purg blueman [1]"; return 0; }
	_DESKTOPS_SWITCH_REPLACE="$BATS_TEST_TMPDIR/replace"
	: >"$_DESKTOPS_SWITCH_REPLACE"
	run _module_desktops_switch_unused "$MANIFEST" xfce4
	[ "$(cat "$_DESKTOPS_SWITCH_REPLACE")" = "notification-daemon" ]
	# Without the replacement file, gnome-shell stays.
	unset _DESKTOPS_SWITCH_REPLACE
	run _module_desktops_switch_unused "$MANIFEST" xfce4
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "unused: a failed purge simulation is an error, not an empty collateral list" {
	gnome_then_xfce
	apt-get() { echo "E: Error, pkgProblemResolver::Resolve generated breaks"; return 100; }
	run _module_desktops_switch_unused "$MANIFEST" xfce4 mate-polkit lightdm
	[ "$status" -eq 1 ]
	[[ "$output" == *"apt cannot simulate the purge"* ]]
	[[ "$output" != *gnome-shell* ]]
}

@test "unused: a package that apt refuses to remove keeps its dependencies" {
	gnome_then_xfce
	# apt refuses to remove e2fsprogs (priority important): it needs gtk here.
	apt-get() {
		if [[ " $* " == *" gtk "* ]]; then
			printf '%s\n' "The following packages have unmet dependencies:" \
				" e2fsprogs : PreDepends: gtk (= 1.0) but it is not going to be installed" "E: Error"
			return 100
		fi
		local a
		for a; do [[ "$a" == -* || "$a" == purge ]] || echo "Purg $a [1.0]"; done
		return 0
	}
	apt-cache() { [[ " $* " == *" e2fsprogs "* ]] && printf '%s\n' e2fsprogs "  PreDepends: gtk"; return 0; }
	run _module_desktops_switch_unused "$MANIFEST" xfce4 mate-polkit lightdm
	[ "$status" -eq 0 ]
	[[ " $(xargs <<< "$output") " != *" gtk "* ]]
	[[ " $(xargs <<< "$output") " == *" gnome-shell "* ]]
}

@test "unused: a transient package satisfies nothing, and stays" {
	# libenchant needs en-us or another dictionary. hunspell-fr (preloaded
	# translation) goes at the first login: en-us must stay.
	printf '%s\n' base libenchant hunspell-en-us hunspell-fr gnome-shell xfce4 >"$INSTALLED"
	printf '%s\n' "libenchant hunspell-en-us|hunspell-fr" "xfce4 libenchant" >"$DEPS"
	printf '%s\n' gnome-shell hunspell-en-us >"$MANIFEST"
	# Without the transient list, hunspell-fr satisfies libenchant.
	run _module_desktops_switch_unused "$MANIFEST" xfce4
	[ "$(sort <<< "$output" | xargs)" = "gnome-shell hunspell-en-us" ]
	_DESKTOPS_SWITCH_TRANSIENT="hunspell-fr not-installed-pkg"
	run _module_desktops_switch_unused "$MANIFEST" xfce4
	[ "$status" -eq 0 ]
	[ "$(xargs <<< "$output")" = "gnome-shell" ]
}

@test "unused: the dependencies of a transient package stay" {
	# libreoffice-l10n-de (preloaded translation) needs locales from GNOME.
	printf '%s\n' base gnome-shell locales libreoffice-l10n-de xfce4 >"$INSTALLED"
	printf '%s\n' "libreoffice-l10n-de locales" >"$DEPS"
	printf '%s\n' gnome-shell locales libreoffice-l10n-de >"$MANIFEST"
	_DESKTOPS_SWITCH_TRANSIENT="libreoffice-l10n-de"
	run _module_desktops_switch_unused "$MANIFEST" xfce4
	[ "$status" -eq 0 ]
	[ "$(xargs <<< "$output")" = "gnome-shell" ]
}

@test "unused: an OR group that only kept old packages satisfy gets its first alternative" {
	# mate-applets needs mate-notification-daemon or notification-daemon;
	# gnome-shell (old) provides notification-daemon.
	printf '%s\n' base gnome-shell mate-applets >"$INSTALLED"
	printf '%s\n' gnome-shell >"$MANIFEST"
	: >"$DEPS"
	apt-cache() {
		case "$1" in
			policy) echo "  Candidate: 1.0" ;;
			*) [[ " $* " == *" mate-applets "* ]] && printf '%s\n' mate-applets " |Depends: mate-notification-daemon" "  Depends: notification-daemon" "    gnome-shell" ;;
		esac
	}
	apt-get() { [[ " $* " == *" gnome-shell "* ]] && printf '%s\n' "Purg gnome-shell [1]" "Purg mate-applets [1]"; return 0; }
	_DESKTOPS_SWITCH_REPLACE="$BATS_TEST_TMPDIR/replace"
	: >"$_DESKTOPS_SWITCH_REPLACE"
	run _module_desktops_switch_unused "$MANIFEST" mate-applets
	[ "$(cat "$_DESKTOPS_SWITCH_REPLACE")" = "mate-notification-daemon" ]
}

@test "unused: no OR replacement when the first alternative is installed" {
	# update-manager: gnome-shell | mate-polkit. A fresh install takes gnome-shell too.
	printf '%s\n' base gnome-shell update-manager >"$INSTALLED"
	printf '%s\n' gnome-shell >"$MANIFEST"
	apt-cache() {
		case "$1" in
			policy) echo "  Candidate: 1.0" ;;
			*) [[ " $* " == *" update-manager "* ]] && printf '%s\n' update-manager " |Depends: gnome-shell" "  Depends: mate-polkit" ;;
		esac
	}
	apt-get() { [[ " $* " == *" gnome-shell "* ]] && printf '%s\n' "Purg gnome-shell [1]" "Purg update-manager [1]"; return 0; }
	_DESKTOPS_SWITCH_REPLACE="$BATS_TEST_TMPDIR/replace"
	: >"$_DESKTOPS_SWITCH_REPLACE"
	run _module_desktops_switch_unused "$MANIFEST" update-manager
	[ "$status" -eq 0 ]
	[ ! -s "$_DESKTOPS_SWITCH_REPLACE" ]
}

@test "dep groups: alternatives and providers of a virtual package form one group" {
	run _module_desktops_dep_groups <<< $'blueman\n |Depends: dconf-gsettings-backend\n  Depends: <gsettings-backend>\n    dconf-gsettings-backend\n  Depends: python3:any\n  PreDepends: dpkg'
	[ "${lines[0]}" = "| dconf-gsettings-backend <gsettings-backend> dconf-gsettings-backend" ]
	[ "${lines[1]}" = " python3" ]
	[ "${lines[2]}" = " dpkg" ]
}

@test "purge: no packages, no apt run" {
	apt-get() { echo "$*" >>"$BATS_TEST_TMPDIR/apt.log"; }
	run _module_desktops_purge
	[ "$status" -eq 0 ]
	[ ! -e "$BATS_TEST_TMPDIR/apt.log" ]
	[ ! -s "$PURGED" ]
}

@test "switch: an invalid tier stops before the package repair" {
	_module_desktops_dpkg_heal() { echo healed; }
	run module_desktops switch de=xfce tier=typo
	[ "$status" -eq 1 ]
	[[ "$output" == *"invalid tier"* ]]
	[[ "$output" != *healed* ]]
}

@test "switch: the command needs de= and tier=" {
	run module_desktops switch de=xfce
	[ "$status" -eq 1 ]
	[[ "$output" == *"specify de=name tier="* ]]
}

@test "unused: a simulation that does not name the list packages is an error" {
	gnome_then_xfce
	# An apt output format that the parser does not know.
	apt-get() { echo "Purge gnome-shell"; return 0; }
	run _module_desktops_switch_unused "$MANIFEST" xfce4 mate-polkit lightdm
	[ "$status" -eq 1 ]
	[[ "$output" == *"does not name all packages"* ]]
}

@test "unused: a manifest of network packages only gives no list" {
	gnome_then_xfce
	# dpkg-query without names lists all packages.
	_module_desktops_without_network() { :; }
	run _module_desktops_switch_unused "$MANIFEST" xfce4 mate-polkit lightdm
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "multimedia: only a Wayland desktop above minimal on an rk3588 vendor kernel uses the stack" {
	uses() { BOARDFAMILY=$1 BRANCH=$2 _module_desktops_uses_rockchip_multimedia "$3" "$4" && echo yes || echo no; }
	[ "$(uses rockchip-rk3588 vendor gnome mid)" = yes ]
	[ "$(uses rk35xx vendor kde-plasma full)" = yes ]
	[ "$(uses rockchip-rk3588 vendor xfce mid)" = no ]
	[ "$(uses rockchip-rk3588 vendor i3-wm full)" = no ]
	[ "$(uses rockchip-rk3588 vendor kde-plasma minimal)" = no ]
	[ "$(uses rockchip-rk3588 current gnome mid)" = no ]
	[ "$(uses sun50iw9 vendor gnome mid)" = no ]
}

@test "wait dpkg: returns when no process holds the dpkg lock" {
	lslocks() { echo /var/lib/apt/lists/lock; }
	run _module_desktops_wait_dpkg
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}

@test "wait dpkg: waits while another process holds the lock" {
	n="$BATS_TEST_TMPDIR/n"
	echo 0 >"$n"
	lslocks() { local c; c=$(<"$n"); echo $((c + 1)) >"$n"; (( c < 2 )) && echo /var/lib/dpkg/lock-frontend; return 0; }
	sleep() { :; }
	run _module_desktops_wait_dpkg
	[ "$status" -eq 0 ]
	[[ "$output" == *"Waiting for another package manager"* ]]
	[ "$(<"$n")" -eq 3 ]
}

@test "switch: an invalid stage stops before the package repair" {
	_module_desktops_dpkg_heal() { echo healed; }
	run module_desktops switch de=xfce tier=mid stage=typo
	[ "$status" -eq 1 ]
	[[ "$output" == *"invalid stage"* ]]
	[[ "$output" != *healed* ]]
}

@test "switch: the download stage repairs no package and uses the desktop sources" {
	# The switch reads the desktop records of the host first.
	compgen -G "/etc/armbian/desktop/*.tier" > /dev/null && skip "the host has desktop records"
	DESKTOP_MAN_AUTO="$BATS_TEST_TMPDIR/auto-update" DESKTOP_SWITCH_LOCK="$BATS_TEST_TMPDIR/switch.lock"
	_module_desktops_dpkg_heal() { echo healed; }
	_module_desktops_wait_dpkg() { :; }
	module_desktop_repo() { echo "repo $1"; }
	_module_desktops_write_apt_pin() { :; }
	pkg_update() { :; }
	module_desktop_yamlparse() { DESKTOP_PACKAGES="a b" DESKTOP_DM=lightdm DESKTOP_PACKAGES_EXCLUDE="" DESKTOP_INSTALL_RECOMMENDS=no; }
	_module_desktops_skip_unavailable() { return 1; }
	apt-get() { echo "apt-get $*"; }
	run module_desktops switch de=xfce tier=mid stage=download
	[ "$status" -eq 0 ]
	[[ "$output" != *healed* ]]
	[[ "$output" == *"repo xfce"* ]]
	[[ "$output" == *"-d install --allow-downgrades --no-install-recommends a b lightdm"* ]]
}

@test "switch: an unknown desktop stops before the package repair" {
	_module_desktops_dpkg_heal() { echo healed; }
	run module_desktops switch de=not-a-desktop tier=mid
	[ "$status" -eq 1 ]
	[[ "$output" == *"unknown desktop"* ]]
	[[ "$output" != *healed* ]]
}
