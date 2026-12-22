module_options+=(
	["module_desktops,author"]="@igorpecovnik"
	["module_desktops,feature"]="module_desktops"
	["module_desktops,desc"]="Install and manage desktop environments (YAML-driven)"
	["module_desktops,example"]="install remove disable enable status auto manual login supported installed help upgrade downgrade tier at-tier set-tier translations switch"
	["module_desktops,status"]="Active"
	["module_desktops,arch"]=""
	["module_desktops,help_install"]="Install desktop (de=name tier=minimal|mid|full [mode=build])"
	["module_desktops,help_remove"]="Remove desktop (de=name)"
	["module_desktops,help_disable"]="Disable display manager"
	["module_desktops,help_enable"]="Enable display manager"
	["module_desktops,help_status"]="Check if installed and at which tier (de=name)"
	["module_desktops,help_auto"]="Enable auto-login (de=name)"
	["module_desktops,help_manual"]="Disable auto-login (de=name)"
	["module_desktops,help_login"]="Check auto-login status (de=name)"
	["module_desktops,help_supported"]="JSON list or check one (de=name arch=X release=Y filter=available|unavailable|all status=csv-of-supported,community,unsupported)"
	["module_desktops,help_installed"]="Returns 0 if any desktop is installed (no de=)"
	["module_desktops,help_upgrade"]="Upgrade installed desktop to a higher tier (de=name tier=mid|full)"
	["module_desktops,help_downgrade"]="Downgrade installed desktop to a lower tier (de=name tier=minimal|mid)"
	["module_desktops,help_tier"]="Print the installed tier of a desktop, or 'not installed' (de=name)"
	["module_desktops,help_at-tier"]="Silent gate: exit 0 if a desktop is installed AND at the given tier (de=name tier=X)"
	["module_desktops,help_set-tier"]="Move installed desktop to a target tier; auto-detects upgrade vs downgrade (de=name tier=X)"
	["module_desktops,help_translations"]="Install the translations of the system language (LANG in /etc/default/locale) and remove the preloaded ones of other languages"
	["module_desktops,help_switch"]="Install a desktop and remove the others; keep what it needs (de=name tier=minimal|mid|full [mode=build] [stage=download|install|remove])"
)

#
# Check if running inside a container
#
_desktop_in_container() {
	[[ -f /.dockerenv || -f /run/.containerenv || -n "${CI:-}" || -n "${GITHUB_ACTIONS:-}" ]]
}

#
# Write the apt pin that forces apt.armbian.com .debs to win over
# Ubuntu's snap-transitional packages for desktop apps. Idempotent —
# writes via temp + atomic mv so a partial write never leaves apt with
# an unparseable preferences file.
#
# Lives at /etc/apt/preferences.d/armbian-desktops (note: NOT the
# legacy `armbian` filename, which is a dpkg conffile shipped by the
# BSP — that one gets preserved on upgrade once a user has it,
# leaving stale content on the system. By using a distinct filename
# managed entirely by armbian-config we can update the pin via
# configng upgrades alone, no BSP rebuild required).
#
# Priority 1001 (not 990) is mandatory: Ubuntu's snap-transitional
# packages have a higher epoch than Armbian's real .debs. 990 only
# permits upgrades; 1001 also permits the downgrade required to swap
# the snap-shim out for the real package. The Ubuntu-side priority
# of 50 keeps the snap-shim from ever being auto-selected when the
# real .deb is available.
#
# Non-fatal: a write failure warns and returns 1 but does not abort
# the install — apt without the pin will pick whatever wins by
# default, which is wrong but not catastrophic.
#
function _module_desktops_write_apt_pin() {
	local pin_file="/etc/apt/preferences.d/armbian-desktops"
	local pin_tmp="${pin_file}.tmp"

	# Packages where apt.armbian.com hosts a real .deb that should
	# always win over Ubuntu's snap-transitional / older Debian
	# version. Wildcards cover the codec / l10n meta-packages: Debian
	# names them *-l10n-*, Ubuntu *-locale-*.
	local force_pkgs="chromium chromium-* firefox firefox-esr firefox-l10n-* firefox-locale-* thunderbird thunderbird-l10n-* thunderbird-locale-* google-chrome-stable code microsoft-edge-stable"

	# Subset to deprioritize from the Ubuntu archive — only those
	# that have a Ubuntu equivalent. `code` and `microsoft-edge-stable`
	# are Microsoft-only, no Ubuntu version to push down.
	local strip_pkgs="chromium chromium-* firefox firefox-esr firefox-l10n-* firefox-locale-* thunderbird thunderbird-l10n-* thunderbird-locale-* google-chrome-stable"

	if ! cat > "$pin_tmp" <<- EOF
	# Managed by armbian-config (module_desktops). Do not edit by hand.
	#
	# Force apt.armbian.com versions of these desktop packages over
	# Ubuntu's snap-transitional ones. Priority 1001 is required
	# (not 990) because the snap-shim packages have a higher epoch —
	# 990 only allows upgrades; 1001 also permits the downgrade
	# required to replace the snap-shim with the real .deb.
	Package: ${force_pkgs}
	Pin: release o=Armbian
	Pin-Priority: 1001

	# Push Ubuntu's snap-shim versions below the default 500 so they
	# are never auto-selected when the real apt.armbian.com .deb is
	# available.
	Package: ${strip_pkgs}
	Pin: release o=Ubuntu
	Pin-Priority: 50
	EOF
	then
		echo "Warning: failed to write ${pin_tmp}, desktop apt pin not installed" >&2
		rm -f "$pin_tmp"
		return 1
	fi

	if ! mv "$pin_tmp" "$pin_file"; then
		echo "Warning: failed to install ${pin_file}" >&2
		rm -f "$pin_tmp"
		return 1
	fi

	return 0
}

#
# Wire up the Rockchip 3D + multimedia stack on rk3588-family boards
# running the vendor kernel, when a Wayland-capable desktop is being
# installed. Two stages:
#
#   1. On noble specifically: add amazingfated's rockchip-multimedia
#      PPA (ppa:liujianfeng1994/rockchip-multimedia), pin it at 1001,
#      and pull the hardware-accelerated userspace —
#      rockchip-multimedia-config, libv4l-rkmpp (V4L2 -> MPP codec
#      plugin), libwidevinecdm0 (so Netflix/Spotify/DRM video
#      actually plays), and chromium-browser (the PPA's rk3588-VPU +
#      Widevine patched build, distinct from the stock `chromium`
#      package). Pin priority 1001 is required to override
#      apt.armbian.com and the Ubuntu archive.
#
#   2. On any non-legacy release: enable the panthor-gpu DT overlay.
#      panthor-gpu is the Mesa panthor-kbase GPU driver overlay —
#      required for hardware-accelerated GL / Vulkan / GBM on rk3588
#      under Mesa + vendor kernel, unused (and ignored) elsewhere.
#
# Mirrors armbian/build's extensions/mesa-vpu.sh so a desktop
# installed on top of a minimal image converges on the same state
# an image-built desktop would have.
#
# Gating (both stages):
#   - BOARDFAMILY rockchip-rk3588 / rk35xx, BRANCH=vendor.
#   - Skip tier=minimal — neither the Mesa stack nor the GStreamer
#     plugin has a consumer in minimal.
#   - Skip xfce / i3-wm — X11-only, no GBM/Wayland path.
#
# Extra gating:
#   - PPA stage: noble only. The PPA publishes against noble; on
#     other releases the .debs would hit ABI mismatches.
#   - Overlay stage: skip bookworm / bullseye / buster / focal /
#     jammy — panthor kernel bits didn't land in a usable shape.
#
# BOARDFAMILY + BRANCH are globals set at configng init time by
# module_env_init.sh (which sources /etc/armbian-release); present
# in the chroot under mode=build because armbian-base-files is
# installed before module_desktops. Overlay write is delegated to
# module_devicetree_overlays (atomic temp+mv, .bak preserved,
# validates name against the discovered .dtbo set, idempotent).
#
#
# True when desktop $1 at tier $2 uses the Rockchip multimedia stack.
#
function _module_desktops_uses_rockchip_multimedia() {
	# Board/branch gate — shared by both stages.
	[[ "${BOARDFAMILY:-}" =~ ^(rockchip-rk3588|rk35xx)$ && "${BRANCH:-}" == "vendor" ]] || return 1
	# Tier gate — minimal doesn't install the Mesa / GStreamer stack
	# that would use any of this.
	[[ "$2" != "minimal" ]] || return 1
	# X11-only DEs — no Wayland compositor, no GBM path, and no
	# chromium-in-Wayland benefit from the PPA build either.
	[[ "$1" != xfce && "$1" != i3-wm ]]
}

function _module_desktops_rockchip_multimedia() {
	if ! _module_desktops_uses_rockchip_multimedia "${de:-}" "${tier:-}"; then
		debug_log "_module_desktops_rockchip_multimedia: de=${de:-} tier=${tier:-} BOARDFAMILY=${BOARDFAMILY:-} BRANCH=${BRANCH:-}, skipping"
		return 0
	fi

	# ---------------------------------------------------------------
	# Stage 1: amazingfated rockchip-multimedia PPA (noble only).
	# ---------------------------------------------------------------
	if [[ "${DISTROID:-}" == "noble" ]]; then
		display_alert "Adding amazingfated's multimedia PPA" "liujianfeng1994/rockchip-multimedia" "info" 2>/dev/null \
			|| echo "Adding amazingfated's multimedia PPA (liujianfeng1994/rockchip-multimedia)"

		# add-apt-repository lives in software-properties-common —
		# minimal images do not ship it. Pull it on demand; track
		# via pkg_install so uninstall removes it.
		if ! command -v add-apt-repository > /dev/null 2>&1; then
			if ! pkg_install software-properties-common; then
				echo "Warning: could not install software-properties-common; skipping rockchip-multimedia PPA" >&2
				return 0
			fi
		fi

		# --yes: non-interactive. --no-update: skip the implicit
		# apt-get update — we run pkg_update ourselves once the pin
		# is in place so the first resolution already sees priority
		# 1001 for the PPA.
		if ! DEBIAN_FRONTEND=noninteractive add-apt-repository --yes --no-update ppa:liujianfeng1994/rockchip-multimedia; then
			echo "Warning: add-apt-repository ppa:liujianfeng1994/rockchip-multimedia failed; skipping multimedia packages" >&2
			return 0
		fi

		# Pin the PPA above both apt.armbian.com and the Ubuntu
		# archive. Priority 1001 is required (not 990) so the PPA's
		# patched chromium can *replace* an already-installed
		# apt.armbian.com chromium — a downgrade-across-origins that
		# 990 would refuse.
		display_alert "Pinning amazingfated's multimedia PPA" "priority 1001" "info" 2>/dev/null \
			|| echo "Pinning amazingfated's multimedia PPA (priority 1001)"
		local pin_file="/etc/apt/preferences.d/amazingfated-rk3588-rockchip-multimedia-pin"
		local pin_tmp="${pin_file}.tmp"
		if ! cat > "$pin_tmp" <<- EOF
		Package: *
		Pin: release o=LP-PPA-liujianfeng1994-rockchip-multimedia
		Pin-Priority: 1001
		EOF
		then
			echo "Warning: failed to write ${pin_tmp}; multimedia PPA left unpinned" >&2
			rm -f "$pin_tmp"
		elif ! mv "$pin_tmp" "$pin_file"; then
			echo "Warning: failed to install ${pin_file}; multimedia PPA left unpinned" >&2
			rm -f "$pin_tmp"
		fi

		# Refresh apt with the PPA now in sources + the pin in place.
		pkg_update

		# libv4l-0 must be installed BEFORE rockchip-multimedia-config
		# — the latter's postinst expects the V4L2 userspace library to
		# already be on the system. Mirrors the ordering in
		# armbian/build's extensions/mesa-vpu.sh (separate apt-get
		# install call before the rockchip-multimedia-* batch).
		pkg_install -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" libv4l-0 || \
			echo "Warning: libv4l-0 install failed; rockchip-multimedia postinst may fail" >&2

		# Install the Rockchip multimedia + Widevine stack. These
		# packages all come from the PPA (except libwidevinecdm0 on
		# arm64, which the PPA specifically republishes with a
		# working arm64 binary). pkg_install tracks them in
		# ACTUALLY_INSTALLED so uninstall removes them.
		display_alert "Installing Rockchip multimedia + Widevine" "de=${de} tier=${tier}" "info" 2>/dev/null \
			|| echo "Installing Rockchip multimedia + Widevine (de=${de} tier=${tier})"
		pkg_install -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" \
			rockchip-multimedia-config libv4l-rkmpp libwidevinecdm0 chromium-browser || \
			echo "Warning: rockchip multimedia package install failed (see above)" >&2

		# /etc/chromium.d drop-in for EME-based streaming services.
		# Debian's chromium launcher sources every file in this
		# directory and accumulates $CHROMIUM_FLAGS before exec.
		#
		# 1. --enable-unsafe-swiftshader
		#    Chromium 128+ removed the silent software WebGL fallback
		#    (crbug.com/242999). Modern EME players — Netflix's
		#    "Akira" client, Disney+, Amazon Prime Video — rely on a
		#    working WebGL context for client-side init even when
		#    hardware acceleration is otherwise present. Without an
		#    explicit opt-in the context creation fails silently and
		#    the player aborts with opaque errors (Netflix surfaces
		#    it as error code E100). No-op when hardware WebGL works;
		#    only matters as a fallback when the GPU sandbox rejects
		#    the context.
		#
		# 2. --user-agent (ChromeOS spoof)
		#    Netflix's Akira player is the only mainstream service
		#    that rejects the legacy Linux UA server-side —
		#    `osname=linux` is not on its supported-platform
		#    whitelist regardless of arch, while `osname=cros`
		#    (ChromeOS) is. Same workaround Raspberry Pi OS
		#    hardcodes. Safe because Chromium 107+ already freezes
		#    navigator.platform to "Linux x86_64" on every Linux
		#    host (UA Reduction), and Netflix doesn't query
		#    Sec-CH-UA-Arch via Accept-CH — so the fiction is
		#    contained to the legacy UA string; Client Hints headers
		#    and JS APIs keep reporting the real platform.
		#
		# IMPORTANT: the stock Chromium launcher (/usr/bin/chromium)
		# applies word-splitting to $CHROMIUM_FLAGS and cannot pass a
		# flag that contains spaces — which any valid User-Agent
		# string does. Armbian ships a drop-in replacement wrapper at
		# /usr/bin/chromium that execs via `eval` so quoted flags
		# survive; the upstream wrapper is preserved via dpkg-divert
		# at /usr/bin/chromium.upstream. This drop-in is only fully
		# effective when that wrapper is in place.
		local chromium_d="/etc/chromium.d"
		local chromium_flags_file="${chromium_d}/armbian-rk3588-multimedia"
		mkdir -p "$chromium_d"
		if ! cat > "$chromium_flags_file" <<- 'EOF'
		# Managed by armbian-config (module_desktops). Do not edit by hand.
		# Enables WebGL software fallback and spoofs a ChromeOS UA so
		# Netflix / Disney+ / Prime Video work on the PPA's rk3588
		# chromium-browser build.
		export CHROMIUM_FLAGS="$CHROMIUM_FLAGS --enable-unsafe-swiftshader"
		export CHROMIUM_FLAGS="$CHROMIUM_FLAGS --user-agent=\"Mozilla/5.0 (X11; CrOS aarch64 15359.58.0) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/132.0.0.0 Safari/537.36\""
		EOF
		then
			echo "Warning: failed to write ${chromium_flags_file}; streaming services may not work in chromium-browser" >&2
		fi
	fi

	# ---------------------------------------------------------------
	# Stage 2: panthor-gpu DT overlay (any non-legacy release).
	# ---------------------------------------------------------------
	case "${DISTROID:-}" in
		bookworm|bullseye|buster|focal|jammy)
			debug_log "_module_desktops_rockchip_multimedia: release '${DISTROID}' predates usable panthor, skipping overlay"
			return 0
		;;
	esac

	# Delegate to the existing DT overlays module. It reads/writes
	# /boot/armbianEnv.txt atomically, keeps a .bak, and silently
	# no-ops if 'panthor-gpu' is already enabled. 'install' also
	# validates the name against the .dtbo set discovered on the
	# running / in-chroot system, so if the overlay isn't shipped
	# (e.g. kernel without panthor), we get a loud error instead of
	# a silently broken image.
	display_alert "Enabling panthor-gpu DT overlay" "BOARDFAMILY=${BOARDFAMILY} BRANCH=vendor" "info" 2>/dev/null \
		|| echo "Enabling panthor-gpu DT overlay (BOARDFAMILY=${BOARDFAMILY} BRANCH=vendor)"
	module_devicetree_overlays install overlays=panthor-gpu || \
		echo "Warning: failed to enable panthor-gpu overlay (see above)" >&2

	return 0
}

#
# Switch the host from systemd-networkd (the Armbian minimal image
# baseline) to NetworkManager so the freshly-installed desktop's
# NM-applet / Quick Settings tile actually control the network link.
#
# Armbian's build-time desktop images use armbian/build's
# extensions/network/net-network-manager.sh to do this at image
# assembly; a desktop installed after the fact on top of a minimal
# image needs the same transition, but at runtime. This mirrors
# those files exactly — same netplan renderer flip, same
# NetworkManager conf.d drop-ins, same NetworkManager-wait-online
# disable — so the two paths converge on the same end state.
#
# Idempotent. Safe to run on a system that is already on
# NetworkManager (files overwrite to identical content, netplan
# generate is a no-op). Safe to run in mode=build (skips the
# netplan apply; the image's first boot will drive it).
# Safe inside a container (skips apply + service start).
#
# Arguments: none. Uses SRC path via $desktops_dir for asset
# resolution, same as module_desktop_branding.
#
#
# HiDPI panel (wider than 1920 px): double the greeter and Xfce scale.
# armbian-firstlogin does this for images. A desktop installed after
# the first login needs it here. Not in build mode: /sys shows the
# build host there.
#
function _module_desktops_hidpi() {
	local width xsettings=/etc/skel/.config/xfce4/xfconf/xfce-perchannel-xml/xsettings.xml
	width=$(cut -d, -f1 /sys/class/graphics/fb0/virtual_size 2> /dev/null)
	[[ "$width" =~ ^[0-9]+$ ]] && (( width > 1920 )) || return 0

	if [[ -f /etc/lightdm/slick-greeter.conf ]] &&
		! grep -q '^enable-hidpi *= *on' /etc/lightdm/slick-greeter.conf; then
		echo "enable-hidpi = on" >> /etc/lightdm/slick-greeter.conf
	fi
	if [[ -f "$xsettings" ]]; then
		sed -i 's|\(name="WindowScalingFactor" type="int" value="\)[0-9]*"|\12"|' "$xsettings"
	fi
}

#
# Wire fprintd into PAM so fingerprint login / sudo / screen-unlock
# works as soon as the user enrols a finger. libpam-fprintd installs
# the PAM module but does NOT enable it by default - pam-auth-update
# is the standard Debian/Ubuntu way to flip it on idempotently.
#
# Safe to call unconditionally: pam-auth-update is a no-op when the
# fprintd module is already enabled, and libpam-fprintd's PAM
# fragment falls back to password auth when no finger is enrolled,
# so machines without a reader still log in normally.
#
# Also runs in build mode: the PAM stack is system-wide, so images
# need it too. Skipped on hosts where the fprintd userspace did not
# install (older releases / arches stripped via tier_overrides).
#
function _module_desktops_configure_fprintd() {
	if ! command -v fprintd-enroll > /dev/null 2>&1; then
		debug_log "_module_desktops_configure_fprintd: fprintd not installed, skipping"
		return 0
	fi
	if ! command -v pam-auth-update > /dev/null 2>&1; then
		debug_log "_module_desktops_configure_fprintd: pam-auth-update missing, skipping"
		return 0
	fi
	debug_log "_module_desktops_configure_fprintd: enabling fprintd PAM module"
	DEBIAN_FRONTEND=noninteractive pam-auth-update --enable fprintd 2> /dev/null || true
}

# Do not hold up the boot for services that the login screen does not need.
# intel_lpmd (Type=dbus) takes about 4 s to get on D-Bus, and multi-user.target
# waits for it. It still starts at boot, without the wait.
function _module_desktops_configure_boot_services() {
	if [[ -f /usr/lib/systemd/system/intel_lpmd.service ]]; then
		mkdir -p /etc/systemd/system/intel_lpmd.service.d
		cat > /etc/systemd/system/intel_lpmd.service.d/zz-armbian-no-wait.conf <<- EOF
			# Written by armbian-config: do not hold up the boot until intel_lpmd is on D-Bus.
			[Service]
			Type=exec
		EOF
	fi
}

#
# profile-sync-daemon (psd) copies the browser profiles back to disk when
# the user session stops. Ubuntu's systemd caps that stop at 5 s
# (user@.service.d/timeout.conf) and kills a longer copy-back, so the
# profiles go through crash recovery at the next login. Raise the cap to
# 60 s where that Ubuntu file exists; Debian keeps its 120 s default.
# armbian-hyprland-shell (Omarchy) ships a 5 s cap too: 10-faster-shutdown.conf.
# The "zz-" name sorts after both. See configng#1072.
#
# psd is enabled for all users. Do not run it for system users such as
# the display manager's greeter: they have no browser profiles, and psd
# delays their session start and stop.
#
# _module_desktops_configure_psd <mode> [user]
#   With a user: psd 6.x mounts its overlays through psd-overlay-helper as
#   root, so grant it in a sudoers drop-in. psd 7 and later have no helper
#   and need no sudo.
#
function _module_desktops_configure_psd() {
	local mode="${1:-}" user="${2:-}"
	command -v psd > /dev/null 2>&1 || return 0

	local unit
	for unit in psd.service psd-resync.service; do
		mkdir -p "/etc/systemd/user/${unit}.d"
		cat > "/etc/systemd/user/${unit}.d/zz-armbian-real-users.conf" <<- EOF
			# Written by armbian-config: system users have no browser profiles.
			[Unit]
			ConditionUser=!@system
		EOF
	done

	if [[ -f /usr/lib/systemd/system/user@.service.d/timeout.conf ||
		-f /etc/systemd/system/user@.service.d/10-faster-shutdown.conf ]]; then
		mkdir -p /etc/systemd/system/user@.service.d
		cat > /etc/systemd/system/user@.service.d/zz-armbian-psd-timeout.conf <<- EOF
			# Written by armbian-config: psd copies browser profiles back at logout.
			[Service]
			TimeoutStopSec=60
		EOF
		[[ "$mode" != "build" ]] && ! _desktop_in_container && systemctl daemon-reload 2> /dev/null
	fi

	[[ -n "$user" && -x /usr/bin/psd-overlay-helper ]] || return 0
	local sudoers=/etc/sudoers.d/armbian-psd tmp uid
	# Use the UID: sudo reads a user named ALL as all users.
	uid="$(id -u "$user" 2> /dev/null)" || return 0
	local rule="#${uid} ALL=(ALL) NOPASSWD: /usr/bin/psd-overlay-helper"
	grep -qsxF -- "$rule" "$sudoers" && return 0
	# sudo skips names with a dot, so the temporary file is never read.
	tmp="$(mktemp /etc/sudoers.d/.armbian-psd.XXXXXX)" || return 0
	# Keep the grants of other users. Stop if the file exists but cannot be read.
	if [[ -e "$sudoers" ]] && ! cat "$sudoers" > "$tmp"; then
		rm -f "$tmp"
		return 0
	fi
	echo "$rule" >> "$tmp"
	chmod 440 "$tmp"
	if visudo -cqf "$tmp" > /dev/null 2>&1; then
		mv "$tmp" "$sudoers"
	else
		rm -f "$tmp"
	fi
}

function _module_desktops_configure_networking() {
	local src_dir="${desktops_dir}/networking"
	if [[ ! -d "$src_dir" ]]; then
		debug_log "_module_desktops_configure_networking: no ${src_dir}, skipping"
		return 0
	fi

	# NetworkManager binary must exist, otherwise the renderer flip
	# would orphan the network. The minimal tier now declares
	# network-manager in common.yaml so the pkg_install step already
	# brought it in; this is a belt-and-suspenders check in case a
	# YAML override ever drops it.
	if ! command -v NetworkManager > /dev/null 2>&1; then
		echo "Warning: NetworkManager binary not found; skipping netplan renderer flip" >&2
		return 0
	fi

	# Drop the networkd-renderer netplan file shipped by minimal
	# images. Leaving it in place next to our NetworkManager-renderer
	# one makes `netplan generate` emit for both backends and the two
	# race to claim each interface at boot.
	if [[ -f /etc/netplan/10-dhcp-all-interfaces.yaml ]]; then
		debug_log "_module_desktops_configure_networking: removing /etc/netplan/10-dhcp-all-interfaces.yaml (was networkd renderer)"
		rm -f /etc/netplan/10-dhcp-all-interfaces.yaml
	fi

	# Install the NetworkManager-renderer netplan + NM conf.d drop-ins.
	mkdir -p /etc/netplan /etc/NetworkManager/conf.d
	cp "${src_dir}/netplan/00-default-use-network-manager.yaml" \
		/etc/netplan/00-default-use-network-manager.yaml
	chmod 600 /etc/netplan/00-default-use-network-manager.yaml

	for conf in "${src_dir}"/NetworkManager/*.conf; do
		[[ -f "$conf" ]] || continue
		cp "$conf" "/etc/NetworkManager/conf.d/$(basename "$conf")"
	done

	# NetworkManager-wait-online holds boot for up to 90s waiting
	# for carrier on every managed device — on a desktop with an
	# unplugged Ethernet port that's 90s of visible "why is this so
	# slow" at every boot. The NM tile in the DE catches up within
	# seconds of login anyway.
	srv_disable NetworkManager-wait-online.service 2>/dev/null || true

	# systemd-networkd stays enabled (netplan needs it), but it manages
	# no link after the renderer flip. Its wait-online then holds boot
	# until the timeout of the minimal image's drop-in, and fails.
	srv_disable systemd-networkd-wait-online.service 2>/dev/null || true

	# systemd-resolved is typically already enabled on minimal images;
	# ensure it stays that way. NetworkManager uses it as the DNS
	# resolver/cache when /etc/resolv.conf points at the stub.
	srv_enable systemd-resolved.service 2>/dev/null || true

	# Build mode: don't apply. The image is offline; netplan will
	# generate + apply on first boot via armbian-firstrun. We only
	# laid the config files.
	if [[ "$mode" == "build" ]]; then
		debug_log "_module_desktops_configure_networking: mode=build, skipping netplan apply"
		return 0
	fi

	# Container mode: no real network to flip, no systemd to drive
	# NM. Just lay the files (done above) and exit.
	if _desktop_in_container; then
		debug_log "_module_desktops_configure_networking: in container, skipping netplan apply + NM start"
		return 0
	fi

	# Live install. Regenerate netplan output and apply it. netplan
	# apply stops systemd-networkd.service on interfaces it hands
	# over to NetworkManager, so the user's current SSH session over
	# those interfaces can stall briefly — that's expected.
	if command -v netplan > /dev/null 2>&1; then
		netplan generate 2>&1 || echo "Warning: netplan generate failed" >&2
		netplan apply    2>&1 || echo "Warning: netplan apply failed" >&2
	fi

	# Make sure NM is enabled + started. On a minimal image the
	# service was installed a moment ago and masked/not enabled by
	# default on some distros; enabling + starting here is
	# idempotent.
	srv_enable NetworkManager.service 2>/dev/null || true
	srv_start  NetworkManager.service 2>/dev/null || true

	return 0
}

#
# Detect whether desktop $de is installed. Returns 0 if so, 1 otherwise.
# Layered to avoid the dpkg-only check misfiring when DEs share
# packages (e.g. Bianbu's bianbu-desktop-minimal-en depends on
# gnome-session, so a naive dpkg check would mark gnome as installed
# on a Bianbu-only system and surface a "Uninstall GNOME" entry that
# would actually nuke Bianbu's display stack).
#
#   1. /etc/armbian/desktop/<de>.tier exists → installed. The marker
#      is written by `install` and removed by `remove`, so it tracks
#      exactly what configng put on the system. Authoritative.
#
#   2. A different DE has its marker present → not installed. The
#      other DE's marker is the tiebreaker against the dpkg fallback.
#
#   3. No markers anywhere AND dpkg shows DESKTOP_PRIMARY_PKG
#      installed → legacy installs that pre-date the marker
#      convention or were done with apt directly. Caller must have
#      populated DESKTOP_PRIMARY_PKG via module_desktop_yamlparse.
#
function _module_desktops_is_installed() {
	local de="$1"
	[[ -n "$de" ]] || return 1
	# Layer 1
	if [[ -f "/etc/armbian/desktop/${de}.tier" ]]; then
		return 0
	fi
	# Layer 2 — any other DE's marker means dpkg is unsafe
	local m
	for m in /etc/armbian/desktop/*.tier; do
		[[ -f "$m" ]] || continue
		return 1
	done
	# Layer 3 — legacy dpkg fallback
	[[ -n "${DESKTOP_PRIMARY_PKG:-}" ]] || return 1
	dpkg -l "$DESKTOP_PRIMARY_PKG" 2>/dev/null | grep -q "^ii"
}

#
# Print the packages of the arguments that are not in the network stack,
# one per line. Install switched the system network to NetworkManager
# (netplan renderer), so purging it, or a package it needs, leaves the
# system offline. The kept packages become manually installed.
#
# Wait until no process holds the dpkg lock, for at most 10 minutes.
function _module_desktops_wait_dpkg() {
	local i
	for (( i = 0; i < 300; i++ )); do
		lslocks -n -o PATH 2> /dev/null | grep -q '^/var/lib/dpkg/lock' || return 0
		(( i == 0 )) && echo "Waiting for another package manager to finish..."
		sleep 2
	done
	echo "Error: another package manager holds the dpkg lock" >&2
	return 1
}

function _module_desktops_without_network() {
	(( $# )) || return 0
	local -A keep=()
	local pkg kept=()
	for pkg in network-manager netplan.io wpasupplicant \
		$(apt-cache depends --recurse --no-recommends --no-suggests --no-conflicts \
			--no-breaks --no-replaces --no-enhances network-manager netplan.io wpasupplicant 2>/dev/null |
			sed -n 's/^\([a-z0-9][a-z0-9.+-]*\)$/\1/p; s/^ *|\{0,1\}\(Pre\)\{0,1\}Depends: \([a-z0-9][a-z0-9.+-]*\)$/\2/p'); do
		keep[$pkg]=1
	done
	for pkg; do
		if [[ -n "${keep[${pkg%:*}]:-}" ]]; then
			kept+=("$pkg")
		else
			printf '%s\n' "$pkg"
		fi
	done
	if [[ ${#kept[@]} -gt 0 ]]; then
		echo "Keeping the network stack: ${kept[*]}" >&2
		apt-mark manual "${kept[@]}" > /dev/null 2>&1
	fi
}

#
# Finish a package operation that a power loss or a kill cut short: apt
# refuses every change while dpkg is in that state.
#
# Finish the retirement of the desktops that a switch replaced: a stop can
# leave their records (<de>.retired lists the desktop).
function _module_desktops_finish_retire() {
	local f name rc=0
	for f in /etc/armbian/desktop/*.retired; do
		[[ -f "$f" ]] || continue
		name="${f##*/}"
		name="${name%.retired}"
		[[ "$name" =~ ^[a-zA-Z0-9._-]+$ ]] || continue
		rm -f "/etc/armbian/desktop/${name}.tier" "/etc/armbian/desktop/${name}.packages" "/etc/apt/preferences.d/${name}" \
			&& rm -f "$f"
		if [[ -e "$f" ]]; then
			echo "Error: cannot remove the records of ${name}" >&2
			rc=1
		fi
	done
	return "$rc"
}

function _module_desktops_dpkg_heal() {
	local state pkg
	# A removal that a kill cut short leaves the package half-installed
	# (rH, pH): finish it. A refused removal leaves it to --fix-broken.
	while read -r state pkg; do
		case "$state" in
			rH*) DEBIAN_FRONTEND=noninteractive dpkg --remove --force-remove-reinstreq "$pkg" ;;
			pH*) DEBIAN_FRONTEND=noninteractive dpkg --purge --force-remove-reinstreq "$pkg" ;;
		esac
	done < <(dpkg-query -W -f='${db:Status-Abbrev} ${binary:Package}\n' 2> /dev/null | awk '$1 ~ /^[rp]H/')
	# The other remove or purge selections of a killed apt, for the packages
	# of a desktop: the caller decides again. Other selections stay.
	dpkg-query -W -f='${db:Status-Abbrev} ${binary:Package}\n' 2> /dev/null \
		| awk 'FILENAME != "-" { sub(/:.*/, ""); own[$1] = 1; next }
			$1 ~ /^[rp]i/ { p = $2; sub(/:.*/, "", p); if (p in own) print $2, "install" }' /etc/armbian/desktop/*.packages - 2> /dev/null \
		| dpkg --set-selections 2> /dev/null || true
	if [[ -n "$(ls -A /var/lib/dpkg/updates/ 2> /dev/null)" ]] || dpkg --audit 2> /dev/null | grep -q .; then
		echo "Finishing an interrupted package operation"
		DEBIAN_FRONTEND=noninteractive dpkg --force-confdef --force-confold --configure -a || true
	fi
	# Done: apt sees no broken dependency and dpkg has no pending work.
	_module_desktops_pkg_clean && return 0
	DEBIAN_FRONTEND=noninteractive apt-get -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" --fix-broken install || return 1
	_module_desktops_pkg_clean
}

# True when apt sees no broken dependency and dpkg reports no pending work.
function _module_desktops_pkg_clean() {
	local audit
	apt-get check > /dev/null 2>&1 || return 1
	audit=$(dpkg --audit 2> /dev/null) || return 1
	[[ -z "$audit" ]]
}

#
# Purge the packages of the arguments. No packages: return 0.
#
# Straight purge — do NOT use pkg_remove (which does `apt-get autopurge`).
# autopurge adds an orphan-cleanup cascade on top of the removal: on fresh
# noble/trixie images several t64-renamed libs (libext2fs2t64, libss2,
# logsave) are marked auto-installed, and once the DE is gone nothing
# manual depends on them — so apt proposes to orphan-remove the whole
# chain, which transitively reaches e2fsprogs (Essential). apt 2.9+/solver
# 3.0 vetoes the transaction:
#   E: Essential packages were removed and -y was used
#      without --allow-remove-essential.
# Nothing actually gets removed and the DE is left fully installed.
#
# Essential filter: some base images (notably
# armbian/repository-update:*-armhf/*-arm64 built from debian-slim) ship
# *without* e2fsprogs pre-installed. A desktop that pulls in
# dracut-install or gnome-disk-utility transitively installs e2fsprogs
# during `install`, which then lands in the manifest. Purging it is what
# triggers the 'Essential packages will be removed' refusal. Simulate the
# purge, pull any packages apt flags as essential-breaking out of the
# list, and run the real purge without them. These packages weren't added
# by the user's choice of DE — they were holes in the base image — so
# leaving them in place is the correct outcome.
#
function _module_desktops_purge() {
	local -a to_remove=("$@") essentials=()
	[[ ${#to_remove[@]} -gt 0 ]] || return 0
	_module_desktops_dpkg_heal || return 1
	mapfile -t essentials < <(
		DEBIAN_FRONTEND=noninteractive apt-get -s -y purge "${to_remove[@]}" 2>&1 | \
		awk '
			/^WARNING: The following essential packages/ { capture=1; next }
			/^This should NOT be done/ { next }
			capture && /^[^[:space:]]/ { capture=0 }
			capture {
				gsub(/\(due to [^)]*\)/, "")
				for (i=1;i<=NF;i++) print $i
			}
		'
	)
	if [[ ${#essentials[@]} -gt 0 ]]; then
		echo "Warning: skipping packages apt flagged as essential-breaking: ${essentials[*]}" >&2
		local -A skip=()
		local pkg filtered=()
		for pkg in "${essentials[@]}"; do skip[$pkg]=1; done
		for pkg in "${to_remove[@]}"; do
			[[ -n "${skip[$pkg]:-}" ]] || filtered+=("$pkg")
		done
		to_remove=("${filtered[@]}")
	fi
	[[ ${#to_remove[@]} -gt 0 ]] || return 0
	DEBIAN_FRONTEND=noninteractive apt-get -y purge "${to_remove[@]}"
}

#
# Read `apt-cache depends` output. Print each dependency group on one
# line: the alternatives of an OR dependency and the providers of virtual
# packages. A virtual package keeps its <name>. An OR group starts with "|".
#
function _module_desktops_dep_groups() {
	awk '
		function flush() { if (g != "") print (is_or ? "|" : "") g; g = ""; is_or = 0 }
		/^[^ ]/ { flush(); closed = 0; next }
		/^ +[|]?(Pre)?Depends: / {
			if (closed) flush()
			alt = ($0 ~ /^ +[|]/)
			if (alt) is_or = 1
			n = $0
			sub(/^ +[|]?(Pre)?Depends: /, "", n)
			sub(/:[a-z0-9]+>?$/, "", n)
			if (n ~ /^</ && n !~ />$/) n = n ">"
			g = g " " n
			closed = !alt
			next
		}
		/^    [^ ]/ { n = $1; sub(/:.*/, "", n); g = g " " n; next }
		END { flush() }
	'
}

#
# switch: print the packages of install manifest $1 that the other
# installed packages do not need, one per line. Arguments after $1: the
# packages of the new desktop; they stay, with a manual mark.
#
# apt decides, in a loop. Simulate the purge of the list. A package
# outside the list that the purge takes is collateral: its direct
# dependencies leave the list. Repeat until the purge takes no collateral.
# Autoremove does not fit: it keeps every installed alternative of an OR
# dependency (update-manager: gnome-shell | mate-polkit) and every
# recommended package, so most of the old desktop stays.
#
# _DESKTOPS_SWITCH_TRANSIENT: packages that go later (the preloaded
# translations). The simulation purges them too, so that no other package
# relies on them (libenchant-2-2: hunspell-en-us | hunspell-dictionary).
# They are not in the output. A second round of simulations without them
# keeps their dependencies.
#
# _DESKTOPS_SWITCH_REPLACE: a file. A dependency that only list packages
# satisfy gets its first alternative there, if that is not installed: the
# install of the new desktop took the old package in its place (blueman:
# notification-daemon, which gnome-shell provides). The caller installs
# the replacements and runs this again without the file.
#
function _module_desktops_switch_unused() {
	local manifest="$1"
	shift
	local -a cand=() keep=() purged=() collateral=()
	local -A in_list=()
	local pkg round size raw
	# No manifest: nothing to remove. A manifest that cannot be read is
	# not an empty one.
	[[ -e "$manifest" ]] || return 0
	if ! raw=$(cat "$manifest"); then
		echo "Error: cannot read ${manifest}" >&2
		return 1
	fi
	mapfile -t cand < <(awk 'NF { sub(/:.*/, ""); print }' <<< "$raw")
	mapfile -t cand < <(_module_desktops_without_network "${cand[@]}")
	# Fonts stay: every program uses them, also the old session that still
	# runs during the background remove. Its text turns to boxes without them.
	mapfile -t cand < <(printf '%s\n' "${cand[@]}" | grep -v '^fonts-')
	# dpkg-query without names lists all packages.
	[[ ${#cand[@]} -gt 0 ]] || return 0
	# Only the installed packages. dpkg-query exits 1 for unknown packages; a
	# higher status is no empty plan.
	local states state_rc=0
	states=$(dpkg-query -W -f='${db:Status-Status} ${Package}\n' "${cand[@]}" 2> /dev/null) || state_rc=$?
	if (( state_rc > 1 )); then
		echo "Error: cannot read the package states of ${manifest}" >&2
		return 1
	fi
	mapfile -t cand < <(awk '$1 == "installed" { print $2 }' <<< "$states")
	[[ ${#cand[@]} -gt 0 ]] || return 0
	local keep_states keep_rc=0
	keep_states=$(dpkg-query -W -f='${db:Status-Status} ${Package}\n' "$@" 2> /dev/null) || keep_rc=$?
	if (( keep_rc > 1 )); then
		echo "Error: cannot read the package states of the new desktop" >&2
		return 1
	fi
	mapfile -t keep < <(awk '$1 == "installed" { print $2 }' <<< "$keep_states")
	[[ ${#keep[@]} -gt 0 ]] && apt-mark manual "${keep[@]}" > /dev/null
	for pkg in "${cand[@]}"; do in_list[$pkg]=1; done
	for pkg in "${keep[@]}"; do unset "in_list[$pkg]"; done
	# For the OR replacements: the old packages, the OR groups that only
	# old packages satisfied, and the old packages that a single
	# dependency needs.
	local -A old_pkg=() hard=()
	local -a or_groups=()
	local -A installed=()
	local -a essential=() transient=()
	while read -r pkg; do installed[$pkg]=1; done < <(dpkg-query -W -f='${db:Status-Status} ${Package}\n' 2> /dev/null | awk '$1 == "installed" { print $2 }')
	read -r -a transient <<< "${_DESKTOPS_SWITCH_TRANSIENT:-}"
	for pkg in "${transient[@]}"; do
		[[ -n "${installed[$pkg]:-}" ]] && in_list[$pkg]=2
	done
	# Essential, protected, required and important packages stay, with all
	# their dependencies: apt refuses a purge that takes one (e2fsprogs:
	# important), and lists nothing.
	mapfile -t essential < <(dpkg-query -W -f='${db:Status-Status}|${Essential}|${Protected}|${Priority}|${Package}\n' 2> /dev/null \
		| awk -F'|' '$1 == "installed" && ($2 == "yes" || $3 == "yes" || $4 == "required" || $4 == "important") { print $5 }')
	if [[ ${#essential[@]} -gt 0 ]]; then
		while read -r pkg; do
			unset "in_list[$pkg]"
		done < <(apt-cache depends --recurse --installed --no-recommends --no-suggests --no-conflicts \
			--no-breaks --no-replaces --no-enhances "${essential[@]}" 2> /dev/null \
			| sed -n 's/^\([a-z0-9][a-z0-9.+-]*\)\(:[a-z0-9]*\)\{0,1\}$/\1/p; s/^ *|\{0,1\}\(Pre\)\{0,1\}Depends: <\{0,1\}\([a-z0-9][a-z0-9.+-]*\).*/\2/p; s/^    \([a-z0-9][a-z0-9.+-]*\).*$/\1/p')
	fi
	local sim
	# A desktop installed with Recommends keeps them.
	if [[ "${DESKTOP_INSTALL_RECOMMENDS:-}" == yes && ${#keep[@]} -gt 0 ]]; then
		while read -r pkg; do
			unset "in_list[$pkg]"
		done < <(apt-cache depends --installed --no-depends --no-pre-depends --no-suggests --no-conflicts \
			--no-breaks --no-replaces --no-enhances "${keep[@]}" 2> /dev/null \
			| sed -n 's/^ *|\{0,1\}Recommends: <\{0,1\}\([a-z0-9][a-z0-9.+-]*\).*/\1/p; s/^    \([a-z0-9][a-z0-9.+-]*\)$/\1/p')
	fi
	for pkg in "${!in_list[@]}"; do
		[[ "${in_list[$pkg]}" == 1 ]] && old_pkg[$pkg]=1
	done

	for (( round = 0; round < 100; round++ )); do
		collateral=()
		if [[ ${#in_list[@]} -eq 0 ]]; then
			:
		elif sim=$(LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get -s -y purge "${!in_list[@]}" 2>&1); then
			mapfile -t purged < <(awk '/^(Purg|Remv) / { sub(/:.*/, "", $2); print $2 }' <<< "$sim")
			local listed=0
			for pkg in "${purged[@]}"; do
				if [[ -n "${in_list[$pkg]:-}" ]]; then
					listed=$((listed + 1))
				else
					collateral+=("$pkg")
				fi
			done
			# Each list package is installed, so the simulation names each one.
			# Else the apt output is not understood: the collateral is unknown.
			if (( listed < ${#in_list[@]} )); then
				local -A named=()
				local -a missing=()
				for pkg in "${purged[@]}"; do named[$pkg]=1; done
				for pkg in "${!in_list[@]}"; do [[ -n "${named[$pkg]:-}" ]] || missing+=("$pkg"); done
				echo "Error: the apt simulation does not name all packages of the purge: ${missing[*]:0:10}" >&2
				return 1
			fi
		else
			# apt refuses to remove some packages. Their dependencies stay:
			# the packages with unmet dependencies are the collateral. A
			# failed simulation lists nothing: without names, no proof.
			mapfile -t collateral < <(sed -n 's/^ \([a-z0-9][a-z0-9.+-]*\)\(:[a-z0-9]*\)\{0,1\} : .*/\1/p' <<< "$sim" | sort -u)
			if [[ ${#collateral[@]} -eq 0 ]]; then
				echo "Error: apt cannot simulate the purge:" >&2
				grep '^E:' <<< "$sim" | head -n 5 >&2
				return 1
			fi
		fi
		if [[ ${#collateral[@]} -eq 0 ]]; then
			# The transient packages stay for now: their dependencies too.
			# Simulate again without them.
			if [[ ${#transient[@]} -gt 0 ]]; then
				for pkg in "${transient[@]}"; do
					[[ "${in_list[$pkg]:-}" == 2 ]] && unset "in_list[$pkg]"
				done
				transient=()
				continue
			fi
			[[ -n "${_DESKTOPS_SWITCH_REPLACE:-}" ]] && _module_desktops_switch_or_replace
			printf '%s\n' "${!in_list[@]}"
			return 0
		fi
		# Keep the packages of each dependency group of the collateral
		# that only list packages satisfy. A group: the alternatives of an
		# OR dependency, with the providers of virtual packages. Every
		# installed package outside the list stays. No --installed: it
		# drops alternatives, but keeps their OR marks.
		size=${#in_list[@]}
		local -a group=()
		local member satisfied
		while read -r -a group; do
			satisfied=0
			for member in "${group[@]}"; do
				[[ -n "${installed[$member]:-}" && -z "${in_list[$member]:-}" ]] || continue
				satisfied=1
				break
			done
			(( satisfied )) && continue
			if [[ "${group[0]}" == "|" ]]; then
				or_groups+=("${group[*]:1}")
			elif [[ ${#group[@]} -eq 1 && "${group[0]}" != "<"* ]]; then
				hard[${group[0]}]=1
			fi
			# Replacement: a dependency on one real package that other packages
			# provide. A fresh install of the new desktop takes the real package.
			# Not for an OR group: there a fresh install takes an installed
			# alternative.
			member="${group[0]}"
			if [[ -n "${_DESKTOPS_SWITCH_REPLACE:-}" && "$member" != "|"* && "$member" != "<"* \
				&& ${#group[@]} -gt 1 && -z "${installed[$member]:-}" ]] \
				&& [[ ! "$(LC_ALL=C apt-cache policy "$member" 2> /dev/null | awk '/Candidate:/ { print $2 }')" =~ ^(|\(none\))$ ]]; then
				echo "$member" >> "$_DESKTOPS_SWITCH_REPLACE"
				installed[$member]=1
				continue
			fi
			for member in "${group[@]}"; do
				unset "in_list[$member]"
			done
		done < <(apt-cache depends --no-recommends --no-suggests --no-conflicts \
			--no-breaks --no-replaces --no-enhances "${collateral[@]}" 2> /dev/null | _module_desktops_dep_groups)
		# No package left the list: the collateral has another cause.
		if [[ ${#in_list[@]} -eq $size ]]; then
			echo "Error: the purge takes other packages: ${collateral[*]}" >&2
			return 1
		fi
	done
	echo "Error: no stable package list after ${round} rounds" >&2
	return 1
}

#
# switch: the OR replacements, after the loop of _module_desktops_switch_unused
# (dynamic scope: in_list, installed, old_pkg, hard, or_groups). An OR group
# that only kept old packages satisfy, none of them needed by a single
# dependency, gets the alternative that a fresh install takes: the first
# one with a candidate (mate: mate-notification-daemon | notification-daemon,
# which gnome-shell provides).
#
function _module_desktops_switch_or_replace() {
	local g m outside
	local -a members=()
	for g in "${or_groups[@]}"; do
		read -r -a members <<< "$g"
		outside=0
		for m in "${members[@]}"; do
			[[ -n "${installed[$m]:-}" && -z "${in_list[$m]:-}" ]] || continue
			[[ -z "${old_pkg[$m]:-}" || -n "${hard[$m]:-}" ]] && { outside=1; break; }
		done
		(( outside )) && continue
		# apt takes the first alternative that it can install. An installed
		# one: a fresh install has it too.
		for m in "${members[@]}"; do
			[[ "$m" == "<"* ]] && continue
			[[ -n "${installed[$m]:-}" ]] && break
			[[ "$(LC_ALL=C apt-cache policy "$m" 2> /dev/null | awk '/Candidate:/ { print $2 }')" =~ ^(|\(none\))$ ]] && continue
			echo "$m" >> "$_DESKTOPS_SWITCH_REPLACE"
			installed[$m]=1
			break
		done
	done
}

#
# switch: session $1 is the default session of every account. GDM, SDDM and
# LightDM start the last session of a user: without this, the old desktop,
# which the background remove takes from under it.
#
function _module_desktops_switch_session() {
	local session="$1" user uid home f tmp path
	path="/usr/share/wayland-sessions/${session}.desktop"
	[[ -e "$path" ]] || path="/usr/share/xsessions/${session}.desktop"
	[[ -e "$path" ]] || return 0
	while IFS=: read -r user _ uid _ _ home _; do
		[[ "$uid" =~ ^[0-9]+$ ]] && (( uid >= 1000 && uid < 60000 )) || continue
		# AccountsService: Session (new key) and XSession, in section [User].
		f="/var/lib/AccountsService/users/${user}"
		if [[ -f "$f" ]]; then
			tmp=$(awk -v s="$session" '
				function add() { if (!a) print "Session=" s; if (!b) print "XSession=" s; a = b = 1 }
				/^\[/ { if (sec == "User") add(); sec = substr($0, 2, length($0) - 2); if (sec == "User") seen = 1; print; next }
				sec == "User" && /^Session=/ { print "Session=" s; a = 1; next }
				sec == "User" && /^XSession=/ { print "XSession=" s; b = 1; next }
				{ print }
				END { if (sec == "User") add(); else if (!seen) { print "[User]"; add() } }' "$f") &&
				printf '%s\n' "$tmp" > "$f"
		elif [[ -d /var/lib/AccountsService/users ]]; then
			printf '[User]\nSession=%s\nXSession=%s\n' "$session" "$session" > "$f"
		fi
		# ~/.dmrc of LightDM, as the user: the home belongs to the user, who
		# can swap the file for a link between a check and a write by root.
		f="${home}/.dmrc"
		if [[ -f "$f" ]]; then
			runuser -u "$user" -- sh -c 'tmp=$(awk -v s="$1" "/^Session=/ { print \"Session=\" s; d = 1; next } { print } END { if (!d) print \"Session=\" s }" "$2") &&
				printf "%s\n" "$tmp" > "$2"' _ "$session" "$f" 2> /dev/null
		fi
	done < /etc/passwd
	# SDDM: one last session for all users, as the path of the session file.
	# As the user sddm, which owns the directory: root does not follow a link
	# there. A new file replaces state.conf, also when root owns it.
	if [[ -d /var/lib/sddm ]] && id -u sddm > /dev/null 2>&1; then
		runuser -u sddm -- sh -c '
			f="$3/state.conf"
			[ ! -e "$f" ] || [ -r "$f" ] || exit 0
			t=$(mktemp "$3/.state.XXXXXX") || exit 0
			if { [ ! -e "$f" ] || cat "$f"; } | awk -v s="$1" "$2" > "$t" && chmod 644 "$t" && mv -f "$t" "$f"; then
				exit 0
			fi
			rm -f "$t"' _ "$path" '
			/^\[/ { if (sec == "Last" && !d) print "Session=" s; sec = substr($0, 2, length($0) - 2); if (sec == "Last") seen = 1; print; next }
			sec == "Last" && /^Session=/ { print "Session=" s; d = 1; next }
			{ print }
			END { if (sec == "Last" && !d) print "Session=" s; else if (!seen) { print "[Last]"; print "Session=" s } }' /var/lib/sddm 2> /dev/null
	fi
	# A running accounts-daemon keeps the old values in memory.
	_desktop_in_container || systemctl try-restart accounts-daemon.service 2> /dev/null
	return 0
}

#
# switch: make display manager $1 the display manager after the switch.
# mode=build: leave it off; armbian-firstlogin starts it after the user
# setup. Else start it.
#
function _module_desktops_switch_dm() {
	local dm="$1" mode="$2" unit
	[[ -n "$dm" && "$dm" != none ]] || return 0
	command -v "$dm" > /etc/X11/default-display-manager 2> /dev/null || true
	unit="$dm"
	[[ "$dm" == gdm3 ]] && unit=gdm
	if [[ "$mode" == build ]]; then
		# The state of an install with mode=build: the purge of the old
		# display manager can link the new one.
		srv_disable "$unit" 2> /dev/null || true
		srv_disable display-manager 2> /dev/null || true
		rm -f /etc/systemd/system/display-manager.service || return 1
		return 0
	fi
	_desktop_in_container && return 0
	systemctl enable --force "${unit}.service" 2> /dev/null || return 1
	# A greeter without an Install alias (cosmic-greeter): enable makes no link.
	if [[ "$(readlink -f /etc/systemd/system/display-manager.service)" != */"${unit}.service" ]]; then
		ln -sf "/usr/lib/systemd/system/${unit}.service" /etc/systemd/system/display-manager.service || return 1
		systemctl daemon-reload 2> /dev/null || true
	fi
	# The boot target changes only after the display manager starts.
	systemctl restart display-manager 2> /dev/null || return 1
	systemctl set-default graphical.target 2> /dev/null || true
}

#
# Module to install and manage desktop environments (YAML-driven)
#
function module_desktops() {

	local de=""
	local query_arch=""
	local query_release=""
	local tier=""
	local mode=""
	local stage=""
	local filter=""
	local status=""
	local selected
	for selected in "${@:2}"; do
		IFS='=' read -r -a split <<< "${selected}"
		[[ "${split[0]}" == "de" ]] && de="${split[1]}"
		[[ "${split[0]}" == "arch" ]] && query_arch="${split[1]}"
		[[ "${split[0]}" == "release" ]] && query_release="${split[1]}"
		[[ "${split[0]}" == "tier" ]] && tier="${split[1]}"
		[[ "${split[0]}" == "mode" ]] && mode="${split[1]}"
		[[ "${split[0]}" == "stage" ]] && stage="${split[1]}"
		[[ "${split[0]}" == "filter" ]] && filter="${split[1]}"
		[[ "${split[0]}" == "status" ]] && status="${split[1]}"
	done

	local commands
	IFS=' ' read -r -a commands <<< "${module_options["module_desktops,example"]}"

	case "$1" in
		"${commands[0]}")
			# install
			# The old records of a replaced desktop go: a new install starts a new manifest.
			_module_desktops_finish_retire || return 1
			if [[ -z "$de" ]]; then
				local available=$(module_desktop_yamlparse_list | cut -f1 | tr '\n' ', ' | sed 's/,$//')
				echo "Error: specify de=name. Available: ${available}" >&2
				return 1
			fi

			# tier= is required. The YAML schema has no flat default
			# packages list anymore — every install picks one of
			# minimal/mid/full and the parser refuses to run without
			# --tier. Reject early with a clear message instead of
			# letting the parser bail with a generic usage error.
			if [[ -z "$tier" ]]; then
				echo "Error: specify tier=minimal|mid|full" >&2
				return 1
			fi
			case "$tier" in
				minimal|mid|full) ;;
				*)
					echo "Error: invalid tier '${tier}', must be one of minimal|mid|full" >&2
					return 1
				;;
			esac

			# mode=build: image-build time — no real user exists yet
			# (armbian-firstrun creates the first user on first boot).
			# Skip user detection, group membership, skel propagation,
			# and DM start/autologin. Package install, branding, repos,
			# apt pin, and manifest recording run in both modes.
			local user=""
			if [[ "$mode" != "build" ]]; then
				user=$(module_desktop_getuser) || return 1
			fi

			module_desktop_yamlparse "$de" "$(dpkg --print-architecture)" "$DISTROID" "$tier" || return 1

			if [[ -z "$DESKTOP_PACKAGES" || -z "$DESKTOP_PRIMARY_PKG" ]]; then
				echo "Error: YAML definition for '${de}' tier '${tier}' has no packages" >&2
				return 1
			fi

			if [[ "$DESKTOP_AVAILABLE" != "yes" ]]; then
				echo "Warning: '${de}' is not supported on ${DISTROID}/$(dpkg --print-architecture)" >&2
			fi

			# Suppress interactive prompts during automated installation:
			#   - pkg_install / apt_operation_progress handle DEBIAN_FRONTEND=noninteractive
			#     internally to prevent apt/dpkg prompts (works in chroot and build envs)
			#   - `--force-confdef --force-confold` on pkg_install (below): when a
			#     conffile differs from both the shipped version AND any local edit,
			#     dpkg normally prompts "keep / replace / diff / shell". These flags
			#     say "always pick the default (=keep local)" silently. Without
			#     `--force-confdef`, `--force-confold` alone still prompts when both
			#     sides have diverged.
			#   - debconf-set-selections pre-seeds known interactive package questions:
			#     the `code` (Microsoft VSCode) postinst asks about adding Microsoft's
			#     apt repo — say no, apt.armbian.com already hosts code and a parallel
			#     source would race against our pin.
			debconf-set-selections 2>/dev/null <<- 'EOF' || true
			encfs encfs/security-information boolean true
			code code/add-microsoft-repo boolean false
			EOF

			# set up custom repo if needed
			if ! module_desktop_repo "$de"; then
				echo "Error: failed to set up repository for '${de}', aborting install" >&2
				return 1
			fi

			# Install the apt pin BEFORE pkg_update / pkg_install so apt
			# resolves the desktop package list with apt.armbian.com .debs
			# winning over Ubuntu's snap-transitional packages. Non-fatal:
			# the install continues even if the pin write fails.
			_module_desktops_write_apt_pin || true

			# update package list
			pkg_update

			# The manifest gets each planned package before its install: a
			# power loss during the install keeps them listed.
			mkdir -p /etc/armbian/desktop
			# shellcheck disable=SC2034 # read by pkg_install
			local PKG_INSTALL_PLAN_FILE="/etc/armbian/desktop/${de}.packages"

			# Reset the install tracker before invoking pkg_install. pkg_install
			# does an `apt-get -s install` dry-run and appends the resulting
			# list of packages-to-be-newly-installed to ACTUALLY_INSTALLED.
			# We persist this list below so that uninstall can remove the
			# exact set we added without touching pre-existing packages
			# (#799 design — restored after #815 dropped the persistence).
			ACTUALLY_INSTALLED=()

			# install packages. Bail out on failure: half-installing
			# a desktop and then flipping default.target to graphical
			# leaves the next boot pinned to a graphical target with
			# no working DM, which is a black-screen regression.
			#
			# --allow-downgrades is required for DEs whose per-DE pin
			# (written by module_desktop_repo above) outranks the distro
			# at priority >1000 — the whole point of those pins is to
			# pull packages from a vendor archive even when the distro
			# ships a *newer* version. Without --allow-downgrades, apt
			# refuses with "Packages were downgraded and -y was used
			# without --allow-downgrades" and the install aborts.
			# Bianbu / SpacemiT K1 hits this with libdrm pulled from
			# archive.spacemit.com. Flag is a no-op for DEs without a
			# pin, since apt only picks a downgrade when explicitly
			# directed to.
			# A release block can ask for Recommends and keep out packages
			# that they pull in (DESKTOP_INSTALL_RECOMMENDS,
			# DESKTOP_PACKAGES_EXCLUDE). apt reads "pkg-" as "do not install".
			local apt_extra=()
			# Say it explicitly: image builds install the desktop before the
			# BSP package turns Recommends off in the apt config.
			if [[ "$DESKTOP_INSTALL_RECOMMENDS" == "yes" ]]; then
				apt_extra+=(--install-recommends)
			else
				apt_extra+=(--no-install-recommends)
			fi
			local exclude
			for exclude in $DESKTOP_PACKAGES_EXCLUDE; do
				apt_extra+=("${exclude}-")
			done
			local -a desktop_packages=()
			local pkg
			for pkg in ${DESKTOP_PACKAGES}; do
				_module_desktops_skip_unavailable "$pkg" && continue
				desktop_packages+=("$pkg")
			done
			if ! pkg_install --allow-downgrades -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" "${apt_extra[@]}" "${desktop_packages[@]}"; then
				echo "Error: ${de} package install failed; the desktop setup stops" >&2
				return 1
			fi
			# apt gets AppStream metadata only when the appstream package is installed.
			# Refresh now, so Discover and GNOME Software list the applications at the first start.
			pkg_update || true

			# install and register display manager
			if [[ -n "$DESKTOP_DM" && "$DESKTOP_DM" != "none" ]]; then
				if ! pkg_install --allow-downgrades -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" "$DESKTOP_DM"; then
					echo "Error: ${DESKTOP_DM} install failed; aborting before flipping systemd target" >&2
					return 1
				fi
				command -v "$DESKTOP_DM" > /etc/X11/default-display-manager 2>/dev/null || true

				# In build mode, disable services that package postinst
				# auto-enabled. The firstrun script re-enables the DM
				# after initial user setup completes; psd is activated
				# per-user via ~/.activate_psd at runtime.
				if [[ "$mode" == "build" ]]; then
					srv_disable "$DESKTOP_DM" 2>/dev/null || true
					srv_disable display-manager 2>/dev/null || true
					# A display manager without [Install] (cosmic-greeter)
					# links itself here. systemctl disable keeps that link.
					rm -f /etc/systemd/system/display-manager.service
					srv_disable psd.service 2>/dev/null || true
				fi
			fi

			# Armbian-only branding extras: install only when the Armbian
			# apt source is configured AND we're running on a live system
			# (mode != build). armbian-plymouth-theme lives in Armbian's
			# own repo; on a non-Armbian system the apt install would
			# hard-fail with "Unable to locate package" and abort the
			# entire desktop install. At image-build time (mode=build)
			# the armbian/build framework installs this package directly
			# from the locally-built .deb artifact — no apt fetch needed
			# — so skip it here to avoid racing the build framework.
			# Match either the legacy single-line .list file or the modern
			# deb822 .sources file.
			if [[ "$mode" != "build" ]] && { [[ -f /etc/apt/sources.list.d/armbian.list ]] \
				|| [[ -f /etc/apt/sources.list.d/armbian.sources ]]; }; then
				pkg_install -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" armbian-plymouth-theme || \
					echo "Warning: armbian-plymouth-theme not installed (package not found in armbian repo)" >&2
			fi

			# Translations. At image build: the preloaded languages. Else the
			# system language.
			if [[ "$mode" == "build" ]]; then
				_module_desktops_preload_translations
			else
				_module_desktops_install_translations || true
			fi

			# Save the install manifest for uninstall to consume.
			# Don't truncate an existing manifest if this run added nothing
			# new (e.g. a re-install of an already-installed DE at the
			# same tier) — keeping the previous manifest is more useful
			# than overwriting it with an empty file that would make
			# uninstall a no-op.
			mkdir -p /etc/armbian/desktop
			if [[ ${#ACTUALLY_INSTALLED[@]} -gt 0 ]]; then
				# Keep the entries of an earlier attempt: a failed install
				# can stop after its packages are on the system.
				if ! { cat "/etc/armbian/desktop/${de}.packages" 2>/dev/null; printf '%s\n' "${ACTUALLY_INSTALLED[@]}"; } \
					| awk 'NF && !seen[$0]++' > "/etc/armbian/desktop/${de}.packages.tmp" \
					|| ! mv "/etc/armbian/desktop/${de}.packages.tmp" "/etc/armbian/desktop/${de}.packages"; then
					rm -f "/etc/armbian/desktop/${de}.packages.tmp"
					echo "Error: cannot write /etc/armbian/desktop/${de}.packages" >&2
					return 1
				fi
				debug_log "module_desktops install: wrote ${#ACTUALLY_INSTALLED[@]} packages to /etc/armbian/desktop/${de}.packages"
			elif [[ ! -f "/etc/armbian/desktop/${de}.packages" ]] && ! : > "/etc/armbian/desktop/${de}.packages"; then
				# The install added no package: an empty manifest says so.
				echo "Error: cannot write /etc/armbian/desktop/${de}.packages" >&2
				return 1
			fi
			# The package leaves its display manager disabled. --force takes the
			# display-manager alias from a different display manager. A failure
			# comes after the manifest write, so the removal knows the packages.
			if [[ "$mode" != "build" && "$DESKTOP_DM" == cutefish-dm ]] \
				&& ! systemctl enable --force cutefish-dm.service; then
				echo "Error: cannot enable cutefish-dm" >&2
				return 1
			fi
			# Always write the tier marker file. This is the source of
			# truth for `module_desktops status` and for the upgrade /
			# downgrade commands' "what's currently installed" check.
			# Written even when ACTUALLY_INSTALLED is empty (re-install
			# at the same tier) so the marker stays accurate.
			printf '%s\n' "$tier" > "/etc/armbian/desktop/${de}.tier"
			debug_log "module_desktops install: wrote tier=${tier} to /etc/armbian/desktop/${de}.tier"

			# remove unwanted packages
			if [[ -n "$DESKTOP_PACKAGES_UNINSTALL" ]]; then
				pkg_remove ${DESKTOP_PACKAGES_UNINSTALL} 2>/dev/null || true
			fi

			# install branding
			module_desktop_branding "$de"

			# The greeter's default session. The branding template has xfce.
			if [[ "$DESKTOP_DM" == lightdm && -f /etc/lightdm/lightdm.conf.d/11-armbian.conf ]]; then
				sed -i "s/^user-session=.*/user-session=${DESKTOP_SESSION:-$de}/" /etc/lightdm/lightdm.conf.d/11-armbian.conf
			fi

			# Flip netplan renderer from systemd-networkd to
			# NetworkManager. On a minimal-image base the baseline
			# is systemd-networkd; the desktop's NM-applet / Quick
			# Settings tile needs NM to be driving the link,
			# otherwise the UI shows an always-disconnected state
			# even though the machine is online.
			_module_desktops_configure_networking

			# Enable fprintd in PAM so fingerprint login works once
			# the user enrols a finger via `fprintd-enroll`. Inert on
			# hosts without a reader (libpam-fprintd falls back to
			# password) and on tiers/arches that stripped fprintd.
			_module_desktops_configure_fprintd

			# Give psd time to copy the browser profiles back at logout.
			_module_desktops_configure_psd "$mode"

			# intel_lpmd: no wait at boot.
			_module_desktops_configure_boot_services

			# Wire up the Rockchip 3D + multimedia stack on
			# rk3588-family / vendor-kernel boards: panthor-gpu DT
			# overlay (Mesa GBM path), and — on noble — the
			# amazingfated multimedia PPA with its hardware-
			# accelerated chromium, gstreamer plugins, libv4l-rkmpp,
			# and libwidevinecdm0. No-op on every other board /
			# branch / release / tier / DE combination. Mirrors
			# armbian/build's extensions/mesa-vpu.sh.
			_module_desktops_rockchip_multimedia

			# add user to desktop groups
			# User-specific setup: group membership, skel propagation,
			# display manager start + autologin. Skipped in build mode
			# because no real user exists at image-build time — the
			# first user inherits /etc/skel at creation via useradd,
			# and the build framework manages DM state separately.
			if [[ "$mode" != "build" ]]; then
				for group in sudo netdev audio video dialout plugdev input bluetooth systemd-journal ssh; do
					usermod -aG "$group" "$user" 2>/dev/null || true
				done

				# set up profile sync daemon
				local user_home
				user_home=$(getent passwd "$user" | cut -d: -f6)
				if command -v psd > /dev/null 2>&1; then
					_module_desktops_configure_psd "$mode" "$user"
					touch "${user_home}/.activate_psd"
				fi

				_module_desktops_hidpi

				# update skel to existing users
				module_update_skel install

				# display manager and auto-login (skip in containers).
				# Only flip default.target to graphical AFTER the DM has
				# actually started — if the start fails, the next boot
				# would otherwise pin to graphical.target with a broken
				# DM and the user gets a black screen.
				if ! _desktop_in_container; then
					# Auto-login for the first desktop, or when another desktop
					# has it. Manual login on another desktop stays manual.
					local auto_login=1 t o
					for t in /etc/armbian/desktop/*.tier; do
						[[ -f "$t" ]] || continue
						o=$(basename "$t" .tier)
						[[ "$o" != "$de" ]] || continue
						# A subshell: login parses other YAML files.
						if (module_desktops login de="$o" > /dev/null 2>&1); then
							auto_login=1
							break
						fi
						auto_login=0
					done
					for dm in gdm3 lightdm sddm; do
						systemctl is-active --quiet "$dm" 2>/dev/null && systemctl stop "$dm" 2>/dev/null
					done
					# The new desktop is the default session before the greeter starts.
					_module_desktops_switch_session "${DESKTOP_SESSION:-$de}"
					if systemctl start display-manager 2>/dev/null \
						|| systemctl start "$DESKTOP_DM" 2>/dev/null; then
						systemctl set-default graphical.target 2>/dev/null || true
						if (( auto_login )); then
							module_desktops auto de="$de"
						fi
					else
						echo "Warning: ${DESKTOP_DM} did not start; leaving default.target unchanged" >&2
					fi
				fi
			fi

			unset _DESKTOPS_INSTALLED_CACHE
			echo "${de} installed."
		;;

		"${commands[1]}")
			# remove
			if [[ -z "$de" ]]; then
				echo "Error: specify de=name" >&2
				return 1
			fi

			# Read the installed tier from the marker file so the
			# YAML fallback (when the manifest is missing) walks the
			# right tier's package list. Default to 'minimal' if no
			# marker exists, which is the safest fallback for the
			# pre-tier era.
			local installed_tier="minimal"
			if [[ -f "/etc/armbian/desktop/${de}.tier" ]]; then
				installed_tier=$(< "/etc/armbian/desktop/${de}.tier")
			fi
			module_desktop_yamlparse "$de" "$(dpkg --print-architecture)" "$DISTROID" "$installed_tier" || return 1

			# disable auto-login
			module_desktops manual de="$de" 2>/dev/null

			# Stop display manager and switch the default systemd
			# target back to multi-user. Without this step, the next
			# boot still tries to reach graphical.target — but the
			# display manager is about to be purged below, so the
			# system arrives at graphical.target with no DM, no
			# getty@tty1 (it Conflicts= with display-manager), and
			# the user gets a black tty1 with no login prompt.
			# Switching to multi-user.target now means the next boot
			# brings up the regular console login regardless.
			#
			# Isolate to multi-user.target on the running session so
			# the user gets a console prompt on tty1 immediately
			# after the uninstall, without needing to reboot first.
			# Starting getty@tty1.service on its own does not work
			# while graphical.target is still active, hence isolate.
			# isolate is destructive (kills any open GUI sessions),
			# but we are tearing down the GUI anyway.
			if ! _desktop_in_container; then
				systemctl stop display-manager 2>/dev/null || true
				systemctl set-default multi-user.target 2>/dev/null || true
				systemctl isolate multi-user.target 2>/dev/null || true
			fi

			# Remove the exact set of packages that were newly installed by
			# the install path. This list was captured at install time from
			# `apt-get -s install` and saved to /etc/armbian/desktop/<de>.packages
			# by the install branch below — see #799 for the original design.
			# It correctly excludes packages that were already on the system
			# before the desktop install (so we don't yank shared deps).
			local desktop_pkg_file="/etc/armbian/desktop/${de}.packages"
			local to_remove=() pkg
			if [[ -f "$desktop_pkg_file" ]]; then
				while IFS= read -r pkg; do
					[[ -z "$pkg" ]] && continue
					to_remove+=("$pkg")
				done < "$desktop_pkg_file"
			else
				# Fallback for desktops installed before the tracking file
				# existed: walk the YAML package list, keeping only what's
				# currently installed. This is less precise (it can keep
				# packages the system had pre-install) but it's the best we
				# can do without the manifest.
				echo "Warning: no install manifest at ${desktop_pkg_file}, falling back to YAML package list" >&2
				for pkg in $DESKTOP_PACKAGES $DESKTOP_DM; do
					[[ "$pkg" == "none" ]] && continue
					if dpkg-query -W -f='${Status}\n' "$pkg" 2>/dev/null | grep -q "install ok installed"; then
						to_remove+=("$pkg")
					fi
				done
			fi

			# Keep the network stack: purging it leaves the system offline.
			mapfile -t to_remove < <(_module_desktops_without_network "${to_remove[@]}")

			# On failure, keep the manifest so the next `remove`
			# call retries against the same list instead of falling
			# into the less-precise YAML-walk path.
			if ! _module_desktops_purge "${to_remove[@]}"; then
				echo "Error: package purge failed for ${de}; manifest preserved at ${desktop_pkg_file} for retry" >&2
				return 1
			fi
			rm -f "$desktop_pkg_file" "/etc/armbian/desktop/${de}.tier"

			# APT pin preferences written by module_desktop_repo apply
			# to all packages on the system, not just the DE's — leaving
			# the file behind would keep a third-party archive outranking
			# the distro even after the DE is gone. Drop it on uninstall.
			if [[ "$de" =~ ^[a-zA-Z0-9._-]+$ ]]; then
				rm -f "/etc/apt/preferences.d/${de}"
			fi

			# Drop the amazingfated rockchip-multimedia PPA pin written
			# by _module_desktops_rockchip_multimedia. Pin priority 1001
			# overrides the distro for *every* package on the system,
			# not just the DE's — leaving it behind after the multimedia
			# packages are gone would keep the PPA outranking the
			# archive on the next unrelated apt upgrade. Safe to rm
			# unconditionally: the file is absent when the DE had no
			# PPA stage (non-noble, non-rk3588, tier=minimal, etc.).
			rm -f /etc/apt/preferences.d/amazingfated-rk3588-rockchip-multimedia-pin

			# Drop the /etc/chromium.d streaming drop-in written by
			# _module_desktops_rockchip_multimedia. The spoofed
			# ChromeOS User-Agent applies to ANY chromium launch, not
			# just the PPA-patched build — if the desktop is being
			# removed, the user is almost certainly done with that
			# customisation too. Safe to rm unconditionally.
			rm -f /etc/chromium.d/armbian-rk3588-multimedia

			# Drop the psd stop timeout and sudoers drop-ins written by
			# _module_desktops_configure_psd.
			rm -f /etc/systemd/system/user@.service.d/zz-armbian-psd-timeout.conf /etc/sudoers.d/armbian-psd \
				/etc/sudoers.d/armbian-firstlogin-psd \
				/etc/systemd/user/psd.service.d/zz-armbian-real-users.conf \
				/etc/systemd/user/psd-resync.service.d/zz-armbian-real-users.conf
			rmdir /etc/systemd/user/psd.service.d /etc/systemd/user/psd-resync.service.d 2> /dev/null || true
			# The intel_lpmd drop-in of _module_desktops_configure_boot_services.
			rm -f /etc/systemd/system/intel_lpmd.service.d/zz-armbian-no-wait.conf
			rmdir /etc/systemd/system/intel_lpmd.service.d 2> /dev/null || true
			# Older installs appended the psd grant to /etc/sudoers.
			if grep -qs 'NOPASSWD: /usr/bin/psd-overlay-helper$' /etc/sudoers; then
				local sudoers_tmp
				sudoers_tmp="$(mktemp /etc/.sudoers.XXXXXX)" &&
					sed '\|^[[:alnum:]_][[:alnum:]._-]* ALL=(ALL) NOPASSWD: /usr/bin/psd-overlay-helper$|d' /etc/sudoers > "$sudoers_tmp" &&
					chmod 440 "$sudoers_tmp" && visudo -cqf "$sudoers_tmp" > /dev/null 2>&1 &&
					mv "$sudoers_tmp" /etc/sudoers
				rm -f "$sudoers_tmp"
			fi

			# Reclaim disk space: clear apt's downloaded .deb cache. A full
			# DE removal frees hundreds of MB of installed files; the
			# matching .deb archives in /var/cache/apt/archives are no
			# longer needed and would otherwise just sit there.
			pkg_clean

			unset _DESKTOPS_INSTALLED_CACHE
			echo "${de} removed."
		;;

		"${commands[2]}")
			# disable
			systemctl stop display-manager 2>/dev/null || true
			systemctl disable display-manager 2>/dev/null || true
		;;

		"${commands[3]}")
			# enable
			systemctl enable display-manager 2>/dev/null || true
			systemctl start display-manager 2>/dev/null || true
		;;

		"${commands[4]}")
			# status — pure exit-code query. Returns 0 if the desktop
			# is installed, 1 if not. SILENT on both paths: this
			# command runs from every dialog menu entry's `condition`
			# field, dozens of times per menu render, and any stdout
			# output leaks into the dialog. To get the installed
			# tier name, use the `tier` command instead.
			if [[ -z "$de" ]]; then
				echo "Error: specify de=name" >&2
				return 1
			fi
			module_desktop_yamlparse "$de" || return 1
			_module_desktops_is_installed "$de"
		;;

		"${commands[5]}")
			# auto-login
			if [[ -z "$de" ]]; then echo "Error: specify de=name" >&2; return 1; fi
			local user
			user=$(module_desktop_getuser) || return 1
			module_desktop_yamlparse "$de" || return 1

			case "$DESKTOP_DM" in
				gdm3)
					mkdir -p /etc/gdm3
					# gdm3 has NO conf.d drop-in support upstream or
					# in Debian/Ubuntu patches: it loads exactly one
					# file. So we have to edit it in place. The file
					# is /etc/gdm3/daemon.conf on Debian (any release)
					# and /etc/gdm3/custom.conf on Ubuntu — branch on
					# /etc/os-release ID=, not on release codename.
					local gdm_conf="/etc/gdm3/daemon.conf"
					if [[ -f /etc/os-release ]] && grep -q '^ID=ubuntu' /etc/os-release; then
						gdm_conf="/etc/gdm3/custom.conf"
					fi
					# Idempotent in-place edit of the [daemon] section.
					# Preserves any other sections / settings the user
					# may have customized.
					if [[ ! -f "$gdm_conf" ]]; then
						cat > "$gdm_conf" <<- EOF
						[daemon]
						AutomaticLoginEnable = true
						AutomaticLogin = ${user}
						EOF
					else
						# Make sure [daemon] section exists.
						grep -q '^\[daemon\]' "$gdm_conf" || \
							printf '\n[daemon]\n' >> "$gdm_conf"
						# Update or insert AutomaticLoginEnable.
						if grep -q '^AutomaticLoginEnable' "$gdm_conf"; then
							sed -i 's/^AutomaticLoginEnable.*/AutomaticLoginEnable = true/' "$gdm_conf"
						else
							sed -i '/^\[daemon\]/a AutomaticLoginEnable = true' "$gdm_conf"
						fi
						# Update or insert AutomaticLogin.
						if grep -q '^AutomaticLogin\b' "$gdm_conf"; then
							sed -i "s/^AutomaticLogin\b.*/AutomaticLogin = ${user}/" "$gdm_conf"
						else
							sed -i "/^\[daemon\]/a AutomaticLogin = ${user}" "$gdm_conf"
						fi
					fi
				;;
				sddm)
					mkdir -p /etc/sddm.conf.d
					cat > /etc/sddm.conf.d/autologin.conf <<- EOF
					[Autologin]
					User=${user}
					EOF
					# Without Session= SDDM can start another installed session.
					if [[ -n "$DESKTOP_SESSION" ]]; then
						echo "Session=${DESKTOP_SESSION}.desktop" >> /etc/sddm.conf.d/autologin.conf
					fi
				;;
				cosmic-greeter)
					# greetd starts [initial_session] once per boot. The package
					# config stays unchanged: a drop-in points greetd to a copy.
					{
						cat /etc/greetd/cosmic-greeter.toml
						printf '\n[initial_session]\ncommand = "start-cosmic"\nuser = "%s"\n' "$user"
					} > /etc/greetd/armbian-autologin.toml
					mkdir -p /etc/systemd/system/cosmic-greeter.service.d
					printf '[Service]\nExecStart=\nExecStart=greetd --config /etc/greetd/armbian-autologin.toml\n' \
						> "/etc/systemd/system/cosmic-greeter.service.d/armbian-autologin.conf"
					systemctl daemon-reload 2>/dev/null || true
					# The marker of the first greetd start in this boot. Stop greetd
					# first: a starting greetd can write the marker again.
					_desktop_in_container || systemctl stop display-manager 2>/dev/null || true
					rm -f /run/greetd.run
				;;
				cutefish-dm)
					# The package does not ship this file.
					printf '[Autologin]\nUser=%s\nSession=%s\n' "$user" "$DESKTOP_SESSION" \
						> /etc/cutefish-dm.conf
					# The marker of the autologin in this boot.
					_desktop_in_container || systemctl stop display-manager 2>/dev/null || true
					rm -f /run/cutefish-dm/autologin
				;;
				lightdm)
					# The session file name: the YAML session, else the DE name.
					local session="${DESKTOP_SESSION:-$de}"
					mkdir -p /etc/lightdm/lightdm.conf.d
					cat > /etc/lightdm/lightdm.conf.d/22-armbian-autologin.conf <<- EOF
					[Seat:*]
					autologin-user=${user}
					autologin-user-timeout=0
					user-session=${session}
					EOF
				;;
			esac
			_desktop_in_container || systemctl restart display-manager 2>/dev/null || true
		;;

		"${commands[6]}")
			# manual login (disable auto-login)
			if [[ -z "$de" ]]; then echo "Error: specify de=name" >&2; return 1; fi
			module_desktop_yamlparse "$de" || return 1

			case "$DESKTOP_DM" in
				gdm3)
					# Match any whitespace around the '=' so we don't
					# care whether the file has 'Enable=true' or
					# 'Enable = true'.
					for f in /etc/gdm3/custom.conf /etc/gdm3/daemon.conf; do
						[[ -f "$f" ]] || continue
						sed -i -E 's/^(AutomaticLoginEnable)[[:space:]]*=.*/\1 = false/' "$f"
					done
				;;
				sddm)    rm -f /etc/sddm.conf.d/autologin.conf ;;
				lightdm) rm -f /etc/lightdm/lightdm.conf.d/22-armbian-autologin.conf ;;
				cosmic-greeter)
					rm -f /etc/systemd/system/cosmic-greeter.service.d/armbian-autologin.conf /etc/greetd/armbian-autologin.toml
					systemctl daemon-reload 2>/dev/null || true
				;;
				cutefish-dm) rm -f /etc/cutefish-dm.conf ;;
			esac
			# The switch: the display manager of the new desktop runs a session.
			[[ -n "${_DESKTOPS_NO_DM_RESTART:-}" ]] || _desktop_in_container || systemctl restart display-manager 2>/dev/null || true
		;;

		"${commands[7]}")
			# login status (check auto-login)
			if [[ -z "$de" ]]; then echo "Error: specify de=name" >&2; return 1; fi
			module_desktop_yamlparse "$de" || return 1

			case "$DESKTOP_DM" in
				gdm3)
					# Anchor at the line start so the stock custom.conf
					# template's commented sample line
					#   #  AutomaticLoginEnable = true
					# does not match. The previous unanchored regex
					# returned 0 (autologin enabled) on every fresh
					# noble install where the user had never touched
					# autologin, because the substring 'AutomaticLoginEnable
					# = true' was present inside the comment.
					grep -qE '^AutomaticLoginEnable[[:space:]]*=[[:space:]]*true' \
						/etc/gdm3/custom.conf /etc/gdm3/daemon.conf 2>/dev/null && return 0
				;;
				sddm)    [[ -f /etc/sddm.conf.d/autologin.conf ]] && return 0 ;;
				lightdm) [[ -f /etc/lightdm/lightdm.conf.d/22-armbian-autologin.conf ]] && return 0 ;;
				cosmic-greeter) [[ -f /etc/systemd/system/cosmic-greeter.service.d/armbian-autologin.conf ]] && return 0 ;;
				cutefish-dm) grep -qs '^User=' /etc/cutefish-dm.conf && return 0 ;;
			esac
			return 1
		;;

		"${commands[8]}")
			# supported
			local use_arch="${query_arch:-$(dpkg --print-architecture)}"
			local use_release="${query_release:-$DISTROID}"

			if [[ -z "$de" ]]; then
				local yaml_dir="${desktops_dir}/yaml"
				local parser="${desktops_dir}/scripts/parse_desktop_yaml.py"
				local -a parser_args=("$yaml_dir" "--list-json" "$use_release" "$use_arch")
				if [[ -n "$filter" ]]; then
					case "$filter" in
						available|unavailable|all) parser_args+=(--filter "$filter") ;;
						*)
							echo "Error: invalid filter '${filter}', must be available|unavailable|all" >&2
							return 1
						;;
					esac
				fi
				if [[ -n "$status" ]]; then
					# comma-separated keep-list of status values
					# (supported, community, unsupported).
					local _s _bad=0
					IFS=',' read -r -a _s <<< "$status"
					for _v in "${_s[@]}"; do
						case "$_v" in
							supported|community|unsupported) ;;
							*) _bad=1; break ;;
						esac
					done
					if (( _bad )); then
						echo "Error: invalid status '${status}', must be CSV of supported|community|unsupported" >&2
						return 1
					fi
					parser_args+=(--status "$status")
				fi
				local result
				result=$(python3 "$parser" "${parser_args[@]}")
				echo "$result"
				[[ "$result" == "[]" ]] && return 1
				return 0
			fi

			module_desktop_supported "$de" "$use_arch" "$use_release" && echo "true" && return 0
			echo "false"
			return 1
		;;

		"${commands[9]}")
			# installed — returns 0 if any known desktop is installed.
			# Cached in _DESKTOPS_INSTALLED_CACHE for the lifetime of one armbian-config
			# session so the menu condition can be re-evaluated cheaply per render.
			# Cache is invalidated by `install` and `remove` below.
			if [[ -n "${_DESKTOPS_INSTALLED_CACHE-}" ]]; then
				[[ "$_DESKTOPS_INSTALLED_CACHE" == "yes" ]]
				return $?
			fi
			local yaml_dir="${desktops_dir}/yaml"
			local parser="${desktops_dir}/scripts/parse_desktop_yaml.py"
			local primaries pkgs
			primaries=$(python3 "$parser" "$yaml_dir" --primaries "$DISTROID" "$(dpkg --print-architecture)" 2>/dev/null) || {
				_DESKTOPS_INSTALLED_CACHE=no
				return 1
			}
			# Collapse '<name>\t<pkg>\n...' to a space-separated package list
			pkgs=$(awk -F'\t' '{print $2}' <<< "$primaries" | tr '\n' ' ')
			if [[ -n "${pkgs// /}" ]] && dpkg-query -W -f='${Status}\n' $pkgs 2>/dev/null | grep -q "install ok installed"; then
				_DESKTOPS_INSTALLED_CACHE=yes
				return 0
			fi
			_DESKTOPS_INSTALLED_CACHE=no
			return 1
		;;

		"${commands[10]}")
			show_module_help "module_desktops" "Desktops" \
				"Examples:\n  module_desktops install de=xfce tier=minimal\n  module_desktops install de=gnome tier=full\n  module_desktops upgrade de=xfce tier=mid\n  module_desktops downgrade de=xfce tier=minimal\n  module_desktops status de=xfce\n  module_desktops supported arch=arm64 release=trixie\n  module_desktops supported arch=arm64 release=trixie filter=all\n  module_desktops supported arch=riscv64 release=noble status=supported,community" "native"
		;;

		"${commands[11]}")
			# upgrade — install the delta from the currently
			# installed tier up to a higher target tier. Refuses
			# to "upgrade" to the same or a lower tier (use the
			# downgrade command for that).
			_module_desktops_change_tier upgrade "$de" "$tier"
			return $?
		;;

		"${commands[12]}")
			# downgrade — remove the delta from the currently
			# installed tier down to a lower target tier. The
			# removable set is intersected with the install
			# manifest so packages the user installed manually
			# (outside the desktop install path) are never
			# touched.
			_module_desktops_change_tier downgrade "$de" "$tier"
			return $?
		;;

		"${commands[13]}")
			# tier — value-returning getter, separate from
			# `status` which is a silent exit-code query. Prints
			# the installed tier name (minimal/mid/full) on
			# stdout, or "not installed" if no marker file
			# exists. Returns 0 if installed, 1 if not.
			# Use this from the CLI when you want the actual
			# tier; use `status` from menu condition gates.
			if [[ -z "$de" ]]; then
				echo "Error: specify de=name" >&2
				return 1
			fi
			module_desktop_yamlparse "$de" || return 1
			if _module_desktops_is_installed "$de"; then
				if [[ -f "/etc/armbian/desktop/${de}.tier" ]]; then
					cat "/etc/armbian/desktop/${de}.tier"
				else
					echo "minimal"
				fi
				return 0
			fi
			echo "not installed"
			return 1
		;;

		"${commands[14]}")
			# at-tier — silent gate. Exit 0 if the desktop is
			# installed AND the current tier marker matches the
			# target. Used by the dialog menu's `condition` field
			# to hide the "Change to <tier>" entry that matches
			# the currently-installed tier. Pure exit-code query;
			# no stdout output, just like `status`.
			if [[ -z "$de" || -z "$tier" ]]; then
				echo "Error: specify de=name tier=X" >&2
				return 1
			fi
			module_desktop_yamlparse "$de" || return 1
			_module_desktops_is_installed "$de" || return 1
			local current="minimal"
			[[ -f "/etc/armbian/desktop/${de}.tier" ]] && current=$(< "/etc/armbian/desktop/${de}.tier")
			[[ "$current" == "$tier" ]]
		;;

		"${commands[15]}")
			# set-tier — direction-agnostic tier change. Reads
			# the current tier from the marker file and dispatches
			# to upgrade or downgrade based on which is higher.
			# Used by the dialog menu's "Change to <tier>" entries
			# so a single button can either upgrade or downgrade
			# without the menu having to know the current state.
			if [[ -z "$de" ]]; then
				echo "Error: specify de=name" >&2
				return 1
			fi
			if [[ -z "$tier" ]]; then
				echo "Error: specify tier=minimal|mid|full" >&2
				return 1
			fi
			case "$tier" in
				minimal|mid|full) ;;
				*)
					echo "Error: invalid tier '${tier}'" >&2
					return 1
				;;
			esac
			if [[ ! -f "/etc/armbian/desktop/${de}.tier" ]]; then
				echo "Error: ${de} is not installed" >&2
				return 1
			fi
			local current
			current=$(< "/etc/armbian/desktop/${de}.tier")
			if [[ "$current" == "$tier" ]]; then
				echo "${de} is already at tier '${tier}', nothing to do."
				return 0
			fi
			# Numeric ordering for direction detection.
			local _tier_n_minimal=1 _tier_n_mid=2 _tier_n_full=3
			local _cur_var="_tier_n_${current}"
			local _tgt_var="_tier_n_${tier}"
			if [[ "${!_tgt_var}" -gt "${!_cur_var}" ]]; then
				_module_desktops_change_tier upgrade "$de" "$tier"
			else
				_module_desktops_change_tier downgrade "$de" "$tier"
			fi
			return $?
		;;

		"${commands[16]}")
			# translations — for a language chosen after the desktop install:
			# armbian-firstlogin on desktop images, or a new system locale.
			# A preloaded language needs no download. Then the other preloaded
			# languages go away.
			# A failed update or install returns 1: the service then runs again at the
			# next boot.
			local lang rc=0
			lang=$(_module_desktops_system_lang)
			DESKTOP_TRANSLATIONS_FAILED=""
			if [[ -n "$lang" ]] && ! _module_desktops_translations_preloaded "$lang"; then
				# Offline, apt-get update returns 0 without --error-on=any.
				apt_operation_progress update --error-on=any || rc=1
				_module_desktops_install_translations || rc=1
			fi
			# A failed lookup also gets a retry.
			[[ "$DESKTOP_TRANSLATIONS_FAILED" == yes ]] && rc=1
			_module_desktops_purge_translations
			return $rc
		;;

		"${commands[17]}")
			# switch — install desktop $de, then remove the other
			# desktops. The removal keeps the packages that the new
			# desktop needs. A failed install keeps the old desktop.
			# mode=build: no user, no display manager start
			# (armbian-firstlogin before the user setup).
			# stage=download: only download the packages of $de (a live ISO,
			# before the copy). stage=install: only install $de; prints its
			# display manager. stage=remove: only remove the other desktops,
			# no display manager change (the new desktop runs already).
			if [[ -z "$de" || -z "$tier" ]]; then
				echo "Error: specify de=name tier=minimal|mid|full" >&2
				return 1
			fi
			case "$tier" in
				minimal|mid|full) ;;
				*)
					echo "Error: invalid tier '${tier}', must be one of minimal|mid|full" >&2
					return 1
				;;
			esac
			if [[ ! -f "${desktops_dir}/yaml/${de}.yaml" ]]; then
				echo "Error: unknown desktop '${de}'" >&2
				return 1
			fi
			case "$stage" in
				""|download|install|remove) ;;
				*)
					echo "Error: invalid stage '${stage}', must be one of download|install|remove" >&2
					return 1
				;;
			esac
			# At the first boot, PackageKit can install packages: wait for
			# it, and let each apt call wait for the dpkg lock.
			_module_desktops_wait_dpkg || return 1
			# dpkg writes without fsync: one sync at the end of the install is
			# much faster. A marker file records an install that did not end:
			# its retry installs the packages again, with fsync.
			local apt_safe apt_config
			apt_safe=$(mktemp) && apt_config=$(mktemp) || return 1
			{
				[[ -f /etc/apt/apt.conf ]] && echo '#include "/etc/apt/apt.conf";'
				echo 'DPkg::Lock::Timeout "600";'
			} > "$apt_safe"
			{ cat "$apt_safe"; echo 'DPkg::Options:: "--force-unsafe-io";'; } > "$apt_config"
			# fsync by default. Only the desktop install, with a checked plan
			# and no upgrade, writes without (PKG_INSTALL_FAST_APT_CONFIG).
			local -x APT_CONFIG="$apt_safe" PKG_INSTALL_FAST_APT_CONFIG=""
			# One switch at a time: the retry marker belongs to one switch.
			local lock_fd
			if ! exec {lock_fd}> "${DESKTOP_SWITCH_LOCK:-/run/armbian-desktop-switch.lock}"; then
				rm -f "$apt_config" "$apt_safe"
				return 1
			fi
			if ! flock -n "$lock_fd"; then
				echo "Error: another desktop switch runs" >&2
				exec {lock_fd}>&-
				rm -f "$apt_config" "$apt_safe"
				return 1
			fi
			# The manual page index: the next man-db run builds it, not each
			# package trigger. The off file restores the marker after a stop.
			local man_auto="${DESKTOP_MAN_AUTO:-/var/lib/man-db/auto-update}"
			local man_off="${man_auto}.armbian-off"
			# On return, and on exit: armbian-config exits on INT and TERM.
			local man_back="[[ -e '$man_off' ]] && touch '$man_auto' && rm -f '$man_off'"
			# shellcheck disable=SC2064 # expand now
			trap "$man_back; rm -f '$apt_config' '$apt_safe'" EXIT
			# shellcheck disable=SC2064 # expand now
			trap "rm -f '$apt_config' '$apt_safe'; $man_back; exec ${lock_fd}>&-; trap - EXIT RETURN" RETURN
			# A switch that a power loss cut short runs again from here. The
			# download stage changes no package.
			if [[ "$stage" != download ]] && ! APT_CONFIG="$apt_safe" _module_desktops_dpkg_heal; then
				echo "Error: the package system is broken; run 'apt-get --fix-broken install'" >&2
				return 1
			fi
			if [[ "$stage" != download ]]; then
				_module_desktops_finish_retire || return 1
			fi
			local m old rc=0
			local -a olds=()
			for m in /etc/armbian/desktop/*.tier; do
				[[ -f "$m" ]] || continue
				old="${m##*/}"
				old="${old%.tier}"
				[[ "$old" == "$de" ]] || olds+=("$old")
			done
			# The download stage retires no desktop: no manifest needed.
			for old in "${olds[@]}"; do
				if [[ "$stage" != download && ! -f "/etc/armbian/desktop/${old}.packages" ]]; then
					echo "Error: no install manifest for ${old}: remove it with 'module_desktops remove de=${old}'" >&2
					return 1
				fi
			done

			# The install removes the excluded packages of the new desktop
			# (xdg-desktop-portal-gnome for hyprland). dpkg has no rollback:
			# a failed install puts them back for the old desktop.
			module_desktop_yamlparse "$de" "$(dpkg --print-architecture)" "$DISTROID" "$tier" || return 1
			local -a excluded=()
			# A switch that a stop cut short removed them already: its record.
			local excl_file=/etc/armbian/desktop/.switch-excluded
			if [[ -f /etc/armbian/desktop/.switch-install && -f "$excl_file" ]]; then
				mapfile -t excluded < "$excl_file"
			elif [[ -n "$DESKTOP_PACKAGES_EXCLUDE" ]]; then
				# shellcheck disable=SC2086,SC2016 # a word list; a dpkg-query format
				mapfile -t excluded < <(dpkg-query -W -f='${db:Status-Status} ${Package}\n' $DESKTOP_PACKAGES_EXCLUDE 2> /dev/null \
					| awk '$1 == "installed" { print $2 }')
			fi
			# A live ISO: the packages go to the apt cache. The copy takes them
			# to the installed system: its first boot only installs.
			if [[ "$stage" == download ]]; then
				# The sources and the pin of the install.
				if ! module_desktop_repo "$de"; then
					echo "Error: failed to set up repository for '${de}'" >&2
					return 1
				fi
				_module_desktops_write_apt_pin || true
				pkg_update || return 1
				local -a dl=() dl_opts=(--no-install-recommends)
				[[ "$DESKTOP_INSTALL_RECOMMENDS" == yes ]] && dl_opts=(--install-recommends)
				local pkg
				for pkg in $DESKTOP_PACKAGES; do
					_module_desktops_skip_unavailable "$pkg" && continue
					dl+=("$pkg")
				done
				[[ -n "$DESKTOP_DM" && "$DESKTOP_DM" != none ]] && dl+=("$DESKTOP_DM")
				for pkg in $DESKTOP_PACKAGES_EXCLUDE; do dl_opts+=("${pkg}-"); done
				echo "Downloading ${de}: ${#dl[@]} packages and their dependencies"
				DEBIAN_FRONTEND=noninteractive apt-get -y -d install --allow-downgrades "${dl_opts[@]}" "${dl[@]}"
				return $?
			fi
			# A switch that a stop cut short left the marker off.
			[[ -e "$man_off" ]] && touch "$man_auto" && rm -f "$man_off"
			[[ -e "$man_auto" ]] && touch "$man_off" && rm -f "$man_auto"
			if [[ "$stage" == remove && ! -f "/etc/armbian/desktop/${de}.tier" ]]; then
				echo "Error: ${de} is not installed: install it first (stage=install)" >&2
				return 1
			fi
			# The remove keeps the packages of the installed tier only.
			if [[ "$stage" == remove && "$(< "/etc/armbian/desktop/${de}.tier")" != "$tier" ]]; then
				echo "Error: ${de} is installed at tier $(< "/etc/armbian/desktop/${de}.tier"), not ${tier}" >&2
				return 1
			fi
			# The language is known: preload only its translations. English: none.
			local DESKTOP_TRANSLATIONS_PRELOAD
			DESKTOP_TRANSLATIONS_PRELOAD=$(_module_desktops_system_lang)
			local current="" ok=1 marker=/etc/armbian/desktop/.switch-install reinstall=0
			if [[ -f "$marker" ]]; then
				reinstall=1
				# The install of another desktop stopped: it needs its retry first.
				local marker_de
				marker_de=$(< "$marker")
				if [[ -n "$marker_de" && "$marker_de" != "$de" ]]; then
					echo "Error: an install of ${marker_de} stopped: switch to ${marker_de} first" >&2
					return 1
				fi
				if [[ "$stage" == remove ]]; then
					echo "Error: the install of ${de} stopped: run stage=install first" >&2
					return 1
				fi
			fi
			[[ -f "/etc/armbian/desktop/${de}.tier" ]] && current=$(< "/etc/armbian/desktop/${de}.tier")
			if [[ "$stage" != remove ]]; then
				# No install without fsync before the marker is on disk.
				# The exclusions before the first package change: a retry restores them.
				if (( ! reinstall )) && ! { mkdir -p /etc/armbian/desktop && printf '%s\n' "${excluded[@]}" > "$excl_file" && sync -f "$excl_file"; }; then
					echo "Error: cannot write ${excl_file}" >&2
					return 1
				fi
				if ! { mkdir -p /etc/armbian/desktop && echo "$de" > "$marker" && sync -f "$marker"; }; then
					echo "Error: cannot write ${marker}" >&2
					return 1
				fi
				PKG_INSTALL_FAST_APT_CONFIG="$apt_config"
				# An install without fsync that a power loss stopped: its files
				# can be empty. Install the packages of the desktop again, before
				# the install: its branding changes files of these packages.
				if (( ok && reinstall )) && [[ -s "/etc/armbian/desktop/${de}.packages" ]]; then
					local -a again=() again_names=()
					local again_states="" again_rc=0
					mapfile -t again_names < <(awk 'NF { sub(/:.*/, ""); print }' "/etc/armbian/desktop/${de}.packages")
					# dpkg-query exits 1 for unknown packages. A higher status keeps the marker.
					# shellcheck disable=SC2016 # a dpkg-query format
					again_states=$(dpkg-query -W -f='${db:Status-Status} ${Package}\n' "${again_names[@]}" 2> /dev/null) || again_rc=$?
					if (( again_rc > 1 )); then
						echo "Error: cannot read the package states of ${de}" >&2
						return 1
					fi
					mapfile -t again < <(awk '$1 == "installed" { print $2 }' <<< "$again_states")
					if [[ ${#again[@]} -gt 0 ]]; then
						echo "Installing again after a stop: ${#again[@]} packages"
						# A configuration file that the stop left empty goes: the
						# reinstall puts back the missing files (--force-confmiss).
						local cf_path cf_sum
						# shellcheck disable=SC2016 # a dpkg-query format
						while read -r cf_path cf_sum _; do
							[[ "$cf_path" == /* && -f "$cf_path" && ! -s "$cf_path" ]] || continue
							[[ "$cf_sum" == d41d8cd98f00b204e9800998ecf8427e ]] && continue
							rm -f "$cf_path"
						done < <(dpkg-query -W -f='${Conffiles}\n' "${again[@]}" 2> /dev/null)
						# apt skips a package without an archive and exits 0.
						local again_out
						again_out=$(APT_CONFIG="$apt_safe" LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get -y --reinstall install \
							-o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" \
							-o Dpkg::Options::="--force-confmiss" "${again[@]}" 2>&1) || ok=0
						printf '%s\n' "$again_out"
						if grep -q "^Reinstallation of .* is not possible" <<< "$again_out"; then
							echo "Error: cannot install all packages of ${de} again" >&2
							return 1
						fi
					fi
				fi
				if [[ -n "$current" && "$current" != "$tier" ]]; then
					module_desktops set-tier de="$de" tier="$tier" || ok=0
				fi
				# A new desktop, or a switch cut short (an old desktop is still
				# there, or a marker): the install runs. At the installed tier,
				# it only does the setup again.
				if (( ok )) && [[ -z "$current" || ${#olds[@]} -gt 0 || $reinstall -eq 1 ]]; then
					module_desktops install de="$de" tier="$tier" ${mode:+mode="$mode"} || ok=0
				fi
				# A failed sync keeps the marker: the retry installs again.
				# sync -f reports write errors; a plain sync does not.
				if (( ok )) && { ! sync -f / /etc /usr /var || ! rm -f "$marker"; }; then
					echo "Error: cannot sync the install to disk" >&2
					return 1
				fi
				(( ok )) && rm -f "$excl_file"
			fi
			# The marker is gone: the next package writes use fsync.
			PKG_INSTALL_FAST_APT_CONFIG=""
			if (( ! ok )); then
				if [[ ${#excluded[@]} -gt 0 ]]; then
					echo "Installing again for the old desktop: ${excluded[*]}"
					if pkg_install --no-install-recommends -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" "${excluded[@]}"; then
						[[ -f "$marker" ]] || rm -f "$excl_file"
					else
						echo "Warning: ${excluded[*]} not installed" >&2
					fi
				else
					[[ -f "$marker" ]] || rm -f "$excl_file"
				fi
				return 1
			fi

			# The packages of the new desktop. Read after the install:
			# install and set-tier parse other YAML files.
			module_desktop_yamlparse "$de" "$(dpkg --print-architecture)" "$DISTROID" "$tier" || return 1
			local new_dm="$DESKTOP_DM" new_session="${DESKTOP_SESSION:-$de}"
			local -a new_pkgs=()
			read -r -a new_pkgs <<< "$DESKTOP_PACKAGES"
			[[ -n "$new_dm" && "$new_dm" != none ]] && new_pkgs+=("$new_dm")
			# The session of the new desktop, before the old one goes: its file
			# exists only after the install. With stage=install, also before
			# armbian-desktop-switch starts the display manager.
			[[ "$stage" == remove ]] || _module_desktops_switch_session "$new_session"
			if [[ "$stage" == install ]]; then
				pkg_clean
				echo "Installed ${de}. Display manager: ${new_dm:-none}"
				return 0
			fi

			# check-language-support finds the translations of the system
			# language at the first login.
			new_pkgs+=(language-selector-common)
			# The preloaded translations stay, but the first login removes most
			# of them: no other package may rely on them.
			local l p
			local -a transient=()
			while read -r l p; do
				[[ "$l" == @* || -z "$p" ]] || transient+=("$p")
			done < "$DESKTOP_TRANSLATIONS_LIST" 2> /dev/null
			local _DESKTOPS_SWITCH_TRANSIENT="${transient[*]}" _DESKTOPS_SWITCH_REPLACE=""

			local -a unused=() replace=()
			local list
			for old in "${olds[@]}"; do
				# The autologin of the old desktop goes. With the same display
				# manager, the file is the autologin of the new desktop.
				if [[ "$mode" != build && "$(module_desktop_yamlparse "$old" > /dev/null 2>&1; echo "$DESKTOP_DM")" != "$new_dm" ]]; then
					_DESKTOPS_NO_DM_RESTART=1 module_desktops manual de="$old" 2> /dev/null
				fi
				# The packages that a fresh install of the new desktop takes in
				# place of the old ones. They join the manifest of the new desktop.
				# No replacements: the first result is the final one.
				_DESKTOPS_SWITCH_REPLACE=$(mktemp) || return 1
				local first_rc=0
				list=$(_module_desktops_switch_unused "/etc/armbian/desktop/${old}.packages" "${new_pkgs[@]}") || first_rc=1
				mapfile -t replace < <(sort -u "$_DESKTOPS_SWITCH_REPLACE")
				rm -f "$_DESKTOPS_SWITCH_REPLACE"
				_DESKTOPS_SWITCH_REPLACE=""
				if [[ ${#replace[@]} -gt 0 ]]; then
					echo "Installing in place of ${old} packages: ${replace[*]}"
					if PKG_INSTALL_PLAN_FILE="/etc/armbian/desktop/${de}.packages" \
						pkg_install --no-install-recommends -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" "${replace[@]}"; then
						new_pkgs+=("${replace[@]}")
					else
						echo "Warning: ${replace[*]} not installed; ${old} keeps the packages in their place" >&2
					fi
				fi
				if [[ ${#replace[@]} -gt 0 || $first_rc -ne 0 ]] \
					&& ! list=$(_module_desktops_switch_unused "/etc/armbian/desktop/${old}.packages" "${new_pkgs[@]}"); then
					echo "Error: ${old} stays: no safe package list" >&2
					rc=1
					continue
				fi
				mapfile -t unused < <(awk 'NF' <<< "$list")
				echo "Removing ${old}: ${#unused[@]} packages that ${de} does not use."
				if ! _module_desktops_purge "${unused[@]}"; then
					echo "Error: package purge failed for ${old}" >&2
					rc=1
					continue
				fi
				# A purge that a power loss cut short leaves packages with their
				# configuration files only. Purge them too, except the packages
				# of the new desktop.
				local -a conffiles=()
				local owned_file="/etc/armbian/desktop/${de}.packages"
				[[ -e "$owned_file" ]] || owned_file=/dev/null
				# shellcheck disable=SC2016 # a dpkg-query format
				local -a cf_names=()
				local cf_states="" cf_rc=0
				local cf_list
				if ! cf_list=$(awk 'NF { sub(/:.*/, ""); print }' "/etc/armbian/desktop/${old}.packages"); then
					echo "Error: cannot read /etc/armbian/desktop/${old}.packages" >&2
					rc=1
					continue
				fi
				mapfile -t cf_names < <(awk 'NF' <<< "$cf_list")
				# dpkg-query exits 1 for the purged packages. A higher status: the
				# old records stay for a retry.
				[[ ${#cf_names[@]} -eq 0 ]] || cf_states=$(dpkg-query -W -f='${db:Status-Status} ${Package}\n' "${cf_names[@]}" 2> /dev/null) || cf_rc=$?
				if (( cf_rc > 1 )); then
					echo "Error: cannot read the package states of ${old}" >&2
					rc=1
					continue
				fi
				mapfile -t conffiles < <(awk 'FILENAME == ARGV[1] { sub(/:.*/, ""); own[$1] = 1; next } $1 == "config-files" && !($2 in own) { print $2 }' \
					"$owned_file" - <<< "$cf_states")
				[[ ${#conffiles[@]} -gt 0 ]] && mapfile -t conffiles < <(_module_desktops_without_network "${conffiles[@]}")
				if [[ ${#conffiles[@]} -gt 0 && -n "${conffiles[0]}" ]] && ! dpkg --purge "${conffiles[@]}" > /dev/null; then
					echo "Error: cannot purge the configuration files of ${conffiles[*]}" >&2
					rc=1
					continue
				fi
				# The packages of the old desktop that stay belong to the new
				# desktop now, as after a fresh install: its remove or
				# downgrade takes them. The old records go only after the new
				# manifest is on disk.
				local target="/etc/armbian/desktop/${de}.packages" owned="" old_states="" kept_rc=0
				# dpkg-query exits 1 for the purged packages. A higher status: the
				# old records stay for a retry.
				local -a old_names=()
				local old_list
				if ! old_list=$(awk 'NF { sub(/:.*/, ""); print }' "/etc/armbian/desktop/${old}.packages"); then
					echo "Error: cannot read /etc/armbian/desktop/${old}.packages" >&2
					rc=1
					continue
				fi
				mapfile -t old_names < <(awk 'NF' <<< "$old_list")
				# shellcheck disable=SC2016 # a dpkg-query format
				[[ ${#old_names[@]} -eq 0 ]] || old_states=$(dpkg-query -W -f='${db:Status-Status} ${Package}\n' "${old_names[@]}" 2> /dev/null) || kept_rc=$?
				if (( kept_rc > 1 )); then
					echo "Error: cannot read the package states of ${old}" >&2
					rc=1
					continue
				fi
				if { [[ -e "$target" ]] && ! owned=$(cat "$target"); } \
					|| ! { printf '%s\n' "$owned"; awk '$1 == "installed" { print $2 }' <<< "$old_states"; } | awk 'NF && !seen[$0]++' > "${target}.tmp" \
					|| ! sync -f "${target}.tmp" || ! mv "${target}.tmp" "$target"; then
					rm -f "${target}.tmp"
					echo "Error: cannot write ${target}" >&2
					rc=1
					continue
				fi
				# A retirement record first: a stop leaves it, and the next switch
				# or install removes the rest.
				if ! { : > "/etc/armbian/desktop/${old}.retired" && sync -f "/etc/armbian/desktop/${old}.retired"; }; then
					echo "Error: cannot remove the records of ${old}" >&2
					rc=1
					continue
				fi
				if ! _module_desktops_finish_retire; then
					rc=1
					continue
				fi
			done

			# The Rockchip multimedia files of the old desktop, when the new
			# desktop does not use them. remove deletes them too.
			if (( rc == 0 )) && ! _module_desktops_uses_rockchip_multimedia "$de" "$tier" \
				&& ! rm -f /etc/apt/preferences.d/amazingfated-rk3588-rockchip-multimedia-pin /etc/chromium.d/armbian-rk3588-multimedia; then
				echo "Error: cannot remove the Rockchip multimedia files" >&2
				rc=1
			fi
			if [[ "$stage" != remove ]]; then
				_module_desktops_switch_dm "$new_dm" "$mode" || {
					echo "Error: display manager ${new_dm} not set up" >&2
					rc=1
				}
			fi
			sync
			pkg_clean
			unset _DESKTOPS_INSTALLED_CACHE
			(( rc == 0 )) && echo "Switched to ${de}."
			return $rc
		;;

		*)
			${module_options["module_desktops,feature"]} help
		;;
	esac
}

# Translations of desktop programs. Ubuntu moves most of them out of the
# program packages into language packs; Mozilla and LibreOffice ship them in
# separate packages on Debian too. A failure only warns: the desktop works in
# English.
#
# Desktop images carry the translations of the languages in
# DESKTOP_TRANSLATIONS_PRELOAD: the first-login setup then downloads nothing for
# them. The list file names each preloaded package and its language. After
# the user picks a language, the packages of the other languages go away.
# Not zh_CN: on Ubuntu it adds CJK fonts and the Fcitx 5 input method, 300 to 400 MB
# of packages. The largest images then exceed the 2 GiB limit of a GitHub release file.
DESKTOP_TRANSLATIONS_PRELOAD="${DESKTOP_TRANSLATIONS_PRELOAD-de_DE fr_FR es_ES it_IT pt_PT pt_BR ru_RU pl_PL nl_NL sl_SI}"
DESKTOP_TRANSLATIONS_LIST="${DESKTOP_TRANSLATIONS_LIST:-/etc/armbian/desktop/translations}"
# Preloaded packages that the purge of the other languages keeps.
DESKTOP_TRANSLATIONS_KEEP="fonts-noto-core fonts-noto-ui-core fonts-noto-mono"

# The system language without codeset or modifier (sl_SI), empty for English.
# DESKTOP_LOCALE: the locale that the first-login setup sets later.
_module_desktops_system_lang() {
	local f lang="${DESKTOP_LOCALE:-}"
	if [[ -z "$lang" ]]; then
		f=$(readlink -f /etc/default/locale)
		lang=$(sed -n 's/^LANG=//p' "$f" 2> /dev/null | tr -d '"' | tail -n 1)
	fi
	lang=${lang%%[.@]*}
	[[ -n "$lang" && "$lang" != C && "$lang" != POSIX && "$lang" != en_* ]] || return 0
	echo "$lang"
}

# The translation packages of <lang> (sl_SI) that the repositories have, for the
# installed programs. Needs the package lists. Returns 1 when the language
# packs cannot be listed: the list is then not complete.
_module_desktops_translation_packages() {
	local lang="$1" ll=${1%%_*} region=${1#*_} pkgs=() want=() p v found=0
	region=${region,,}
	# Ubuntu: check-language-support lists the language packs, fonts and help.
	# The caller reads stdout as the package list: apt output goes to stderr.
	if grep -qs '^ID=ubuntu' /etc/os-release; then
		command -v check-language-support > /dev/null || pkg_install language-selector-common >&2 || true
		# The full locale: a language alone needs /usr/share/i18n/SUPPORTED
		# (package locales, missing on a fresh image), and zh gives zh-hant.
		local cls
		if command -v check-language-support > /dev/null && cls=$(check-language-support -l "$lang" 2> /dev/null); then
			read -r -a pkgs <<< "$cls"
		else
			found=1
		fi
	fi
	# Programs with separate translations. Debian names them *-l10n-*, Ubuntu *-locale-*.
	for p in libreoffice-core:libreoffice-l10n thunderbird:thunderbird-l10n thunderbird:thunderbird-locale \
		firefox:firefox-l10n firefox:firefox-locale firefox-esr:firefox-esr-l10n :hunspell; do
		[[ -z ${p%%:*} ]] || pkg_installed "${p%%:*}" || continue
		# Dictionaries of one language can conflict (hunspell-de-de and
		# hunspell-de-de-frami): keep the one that Ubuntu lists.
		[[ ${p#*:} == hunspell && " ${pkgs[*]} " == *" hunspell-$ll"[-\ ]* ]] && continue
		pkgs+=("${p#*:}-$ll-$region" "${p#*:}-$ll")
	done
	# Keep the names that the repositories have: some have a region. Skip the
	# Ubuntu snap packages: they install snapd.
	local policy
	for p in "${pkgs[@]}"; do
		# A failed query is no "no candidate": the list is then not complete.
		if ! policy=$(LC_ALL=C apt-cache policy "$p" 2> /dev/null); then
			found=1
			continue
		fi
		v=$(awk '/Candidate:/ { print $2 }' <<< "$policy")
		[[ -n $v && $v != "(none)" && $v != *snap* && " ${want[*]} " != *" $p "* ]] && want+=("$p")
	done
	echo "${want[*]}"
	return $found
}

# The programs that have separate translations. The preload list records the
# installed ones: a program added later needs its translations.
DESKTOP_TRANSLATED_PROGRAMS="libreoffice-core thunderbird firefox firefox-esr"
_module_desktops_translated_programs() {
	local p out=()
	for p in $DESKTOP_TRANSLATED_PROGRAMS; do
		pkg_installed "$p" && out+=("$p")
	done
	echo "${out[*]}"
}

# Install the translations of the system language. DESKTOP_TRANSLATIONS_WANTED:
# the packages of the system language, for the purge that follows.
# DESKTOP_TRANSLATIONS_FAILED=yes: the install failed, the purge keeps a retry mark.
# Returns 1 when apt fails, for example without a network.
_module_desktops_install_translations() {
	local lang want=()
	DESKTOP_TRANSLATIONS_WANTED=""
	lang=$(_module_desktops_system_lang)
	[[ -n "$lang" ]] || return 0
	local list
	# A failed discovery keeps the retry mark: the list can miss packages.
	list=$(_module_desktops_translation_packages "$lang") || DESKTOP_TRANSLATIONS_FAILED=yes
	read -r -a want <<< "$list"
	DESKTOP_TRANSLATIONS_WANTED="${want[*]}"
	((${#want[@]})) || return 0
	echo "Installing translations for ${lang}: ${want[*]}"
	pkg_install -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" "${want[@]}" && return 0
	echo "Warning: translations for ${lang} not installed" >&2
	DESKTOP_TRANSLATIONS_FAILED=yes
	return 1
}

# At image build: install the translations of DESKTOP_TRANSLATIONS_PRELOAD and
# write the list file: "<lang> <package>" per line, and "@programs <names>",
# the programs with translations at this time.
_module_desktops_preload_translations() {
	local lang p line
	local -a want new
	local -A seen
	local opts=(-o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold")
	mkdir -p "$(dirname "$DESKTOP_TRANSLATIONS_LIST")"
	: > "$DESKTOP_TRANSLATIONS_LIST.tmp" || return 0
	echo "Preloading translations: ${DESKTOP_TRANSLATIONS_PRELOAD}"
	# One apt run per language. If it fails, install the packages one by one:
	# a conflict or a broken package then costs that package only.
	local list
	local -a missed=()
	for lang in $DESKTOP_TRANSLATIONS_PRELOAD; do
		# A failed discovery: the first login lists the packages again.
		list=$(_module_desktops_translation_packages "$lang") || missed+=("$lang")
		read -r -a want <<< "$list"
		new=()
		for p in "${want[@]}"; do
			echo "$lang $p" >> "$DESKTOP_TRANSLATIONS_LIST.tmp"
			[[ -n "${seen[$p]:-}" ]] || { seen[$p]=1; new+=("$p"); }
		done
		((${#new[@]})) || continue
		pkg_install "${opts[@]}" "${new[@]}" && continue
		for p in "${new[@]}"; do
			pkg_install "${opts[@]}" "$p" && continue
			echo "Warning: translation package $p not preloaded" >&2
		done
	done
	# Only the packages that are installed now. Keep the entries of an
	# earlier preload (another desktop): check-language-support lists only
	# the missing packages.
	{
		echo "@programs $(_module_desktops_translated_programs)"
		# A language with a missing package: the first login installs it.
		# The marks of the languages outside this preload stay.
		{
			while read -r lang p; do
				pkg_installed "$p" || echo "@retry $lang"
			done < "$DESKTOP_TRANSLATIONS_LIST.tmp"
			for lang in "${missed[@]}"; do echo "@retry $lang"; done
			awk -v sel=" ${DESKTOP_TRANSLATIONS_PRELOAD} " '$1 == "@retry" && !index(sel, " " $2 " ")' "$DESKTOP_TRANSLATIONS_LIST" 2> /dev/null
		} | awk '!seen[$0]++'
		{
			cat "$DESKTOP_TRANSLATIONS_LIST.tmp"
			grep -v '^@' "$DESKTOP_TRANSLATIONS_LIST" 2> /dev/null
		} | awk '!seen[$0]++' | while read -r line; do
			if pkg_installed "${line#* }"; then echo "$line"; fi
		done
	} > "$DESKTOP_TRANSLATIONS_LIST.new" && mv "$DESKTOP_TRANSLATIONS_LIST.new" "$DESKTOP_TRANSLATIONS_LIST"
	rm -f "$DESKTOP_TRANSLATIONS_LIST.tmp" "$DESKTOP_TRANSLATIONS_LIST.new"
}

# True when the image preloaded the translations of <lang>, they are installed,
# and no program with translations came after the preload.
_module_desktops_translations_preloaded() {
	local lang="$1" l p found=0 programs=""
	[[ -f "$DESKTOP_TRANSLATIONS_LIST" ]] || return 1
	while read -r l p; do
		if [[ "$l" == "@programs" ]]; then
			programs="$p"
			continue
		fi
		[[ "$l" == "@retry" && "$p" == "$lang" ]] && return 1
		[[ "$l" == "$lang" ]] || continue
		pkg_installed "$p" || return 1
		found=1
	done < "$DESKTOP_TRANSLATIONS_LIST"
	[[ "$found" == 1 && "$programs" == "$(_module_desktops_translated_programs)" ]]
}

# Purge the preloaded translations of the other languages. The packages of the
# system language stay: its list entries and DESKTOP_TRANSLATIONS_WANTED (de_AT
# uses thunderbird-l10n-de, listed for de_DE). Unlisted packages stay.
_module_desktops_purge_translations() {
	[[ -f "$DESKTOP_TRANSLATIONS_LIST" ]] || return 0
	local lang l p purge=()
	local -A keep
	lang=$(_module_desktops_system_lang)
	for p in ${DESKTOP_TRANSLATIONS_WANTED:-}; do keep[$p]=1; done
	# The general fonts stay: the desktop uses them for all languages, and a
	# session that runs already loses its text when they go.
	for p in $DESKTOP_TRANSLATIONS_KEEP; do keep[$p]=1; done
	while read -r l p; do
		[[ "$l" == "$lang" ]] && keep[$p]=1
	done < "$DESKTOP_TRANSLATIONS_LIST"
	while read -r l p; do
		[[ "$l" == @* ]] && continue
		[[ -z "${keep[$p]:-}" ]] && pkg_installed "$p" && [[ " ${purge[*]} " != *" $p "* ]] && purge+=("$p")
	done < "$DESKTOP_TRANSLATIONS_LIST"
	if ((${#purge[@]})); then
		echo "Removing the translations of other languages: ${purge[*]}"
		pkg_remove "${purge[@]}" || { echo "Warning: translations of other languages not removed" >&2; return 0; }
	fi
	# The list keeps the program line and the system language only. A failed
	# install keeps a retry mark for the system language.
	awk -v lang="$lang" -v failed="${DESKTOP_TRANSLATIONS_FAILED:-}" '$1 == "@programs" || $1 == lang
		END { if (failed == "yes" && lang != "") print "@retry " lang }' "$DESKTOP_TRANSLATIONS_LIST" > "$DESKTOP_TRANSLATIONS_LIST.tmp" \
		&& mv "$DESKTOP_TRANSLATIONS_LIST.tmp" "$DESKTOP_TRANSLATIONS_LIST"
	return 0
}

#
# _module_desktops_change_tier <upgrade|downgrade> <de> <target_tier>
#
# Move an installed desktop from its current tier to a target tier.
# upgrade installs the delta of (target - current); downgrade removes
# the delta of (current - target). Refuses wrong-direction calls.
#
# The downgrade path intersects the removable set with the install
# manifest at /etc/armbian/desktop/<de>.packages, so any package the
# user installed manually after the desktop install (and which
# happens to also be named in the YAML) is never touched.
#
_module_desktops_skip_unavailable() {
	# _module_desktops_skip_unavailable <package>
	# True for a package from the Armbian repository only that apt has no
	# candidate for: no Armbian source, or the repository does not have it yet.
	# armbian-desktopswitch-gui: new in armbian/external, not in every repository yet.
	[[ "$1" == update-manager || "$1" == software-properties-gtk || "$1" == armbian-desktopswitch-gui ]] || return 1
	apt-cache show "$1" > /dev/null 2>&1 && return 1
	echo "Warning: ${1} is not in the configured repositories; skipping it" >&2
}

_module_desktops_change_tier() {
	local direction="$1"
	local de="$2"
	local target="$3"

	if [[ -z "$de" ]]; then
		echo "Error: specify de=name" >&2
		return 1
	fi
	if [[ -z "$target" ]]; then
		echo "Error: specify tier=minimal|mid|full" >&2
		return 1
	fi
	case "$target" in
		minimal|mid|full) ;;
		*)
			echo "Error: invalid tier '${target}', must be one of minimal|mid|full" >&2
			return 1
		;;
	esac

	# Numeric ordering for comparison.
	local _tier_n_minimal=1 _tier_n_mid=2 _tier_n_full=3
	local _target_n_var="_tier_n_${target}"
	local target_n="${!_target_n_var}"

	if [[ ! -f "/etc/armbian/desktop/${de}.tier" ]]; then
		echo "Error: ${de} is not installed (no tier marker at /etc/armbian/desktop/${de}.tier)" >&2
		return 1
	fi
	local current
	current=$(< "/etc/armbian/desktop/${de}.tier")
	local _current_n_var="_tier_n_${current}"
	local current_n="${!_current_n_var}"
	if [[ -z "$current_n" ]]; then
		echo "Error: unrecognised tier '${current}' in /etc/armbian/desktop/${de}.tier" >&2
		return 1
	fi

	if [[ "$current" == "$target" ]]; then
		echo "${de} is already at tier '${target}', nothing to do."
		return 0
	fi
	if [[ "$direction" == "upgrade" && "$target_n" -lt "$current_n" ]]; then
		echo "Error: cannot upgrade ${de} from '${current}' to '${target}' (target is lower); use 'downgrade' instead" >&2
		return 1
	fi
	if [[ "$direction" == "downgrade" && "$target_n" -gt "$current_n" ]]; then
		echo "Error: cannot downgrade ${de} from '${current}' to '${target}' (target is higher); use 'upgrade' instead" >&2
		return 1
	fi

	# Parse the YAML twice — once at current tier, once at target.
	# Save and restore the parser output variables across the two
	# calls so the install path's globals are not stomped on.
	local _arch="$(dpkg --print-architecture)"
	local _release="$DISTROID"

	module_desktop_yamlparse "$de" "$_arch" "$_release" "$current" || return 1
	local current_arr=()
	read -ra current_arr <<< "$DESKTOP_PACKAGES"

	module_desktop_yamlparse "$de" "$_arch" "$_release" "$target" || return 1
	local target_arr=()
	read -ra target_arr <<< "$DESKTOP_PACKAGES"

	# Compute the set difference. Use awk with two file arguments
	# (stdin redirection from process substitution), reading the
	# arrays one element per line via printf so each entry is its
	# own awk record. Plain '$current_pkgs' would put every package
	# on one line and break the comparison.
	local to_install=()
	local to_remove=() conffiles_left=()
	if [[ "$direction" == "upgrade" ]]; then
		# Packages of the target tier that are not installed. Not "target
		# minus current": both come from today's YAML, so a package added
		# to the current tier after the install would never come.
		# Held packages count as installed: db:Status-Status, not the wanted
		# action. Skip packages that the first install skips too.
		local installed_set
		installed_set=" $(dpkg-query -W -f='${db:Status-Status} ${Package}\n' "${target_arr[@]}" 2>/dev/null \
			| awk '$1 == "installed" {print $2}' | tr '\n' ' ') "
		for pkg in "${target_arr[@]}"; do
			[[ "$installed_set" == *" $pkg "* ]] && continue
			_module_desktops_skip_unavailable "$pkg" && continue
			to_install+=("$pkg")
		done
	else
		# downgrade: packages in current but not in target,
		# intersected with the install manifest so user-installed
		# packages are never touched.
		# A downgrade that a stop cut short: finish the package operation
		# first, else its half-installed packages drop out of the lists.
		if ! _module_desktops_dpkg_heal; then
			echo "Error: the package system is broken; run 'apt-get --fix-broken install'" >&2
			return 1
		fi
		local manifest_pkgs=()
		if [[ -f "/etc/armbian/desktop/${de}.packages" ]]; then
			while IFS= read -r pkg; do
				[[ -n "$pkg" ]] && manifest_pkgs+=("$pkg")
			done < "/etc/armbian/desktop/${de}.packages"
		fi
		local candidates=()
		while IFS= read -r pkg; do
			[[ -n "$pkg" ]] && candidates+=("$pkg")
		done < <(awk 'NR==FNR{a[$0]=1; next} !($0 in a)' \
			<(printf '%s\n' "${target_arr[@]}") \
			<(printf '%s\n' "${current_arr[@]}"))
		# intersect candidates with manifest_pkgs
		local manifest_set=" ${manifest_pkgs[*]} "
		for pkg in "${candidates[@]}"; do
			if [[ "$manifest_set" == *" $pkg "* ]]; then
				to_remove+=("$pkg")
			fi
		done
		# Only the packages that the target tier does not need. A plain
		# purge takes the packages that depend on them along: gdm3 and
		# gnome-shell for a GNOME mid to minimal downgrade.
		if [[ ${#to_remove[@]} -gt 0 ]]; then
			local delta list
			local -a keep_pkgs=("${target_arr[@]}" language-selector-common)
			[[ -n "$DESKTOP_DM" && "$DESKTOP_DM" != none ]] && keep_pkgs+=("$DESKTOP_DM")
			delta=$(mktemp) || return 1
			if ! printf '%s\n' "${to_remove[@]}" > "$delta"; then
				rm -f "$delta"
				echo "Error: cannot write the downgrade candidates" >&2
				return 1
			fi
			if ! list=$(_module_desktops_switch_unused "$delta" "${keep_pkgs[@]}"); then
				rm -f "$delta"
				echo "Error: no safe package list for the downgrade" >&2
				return 1
			fi
			rm -f "$delta"
			# A downgrade that a stop cut short leaves packages with their
			# configuration files only: the purge below finishes them.
			# dpkg-query exits 1 for unknown packages. A higher status stops the downgrade.
			local cf_states="" cf_rc=0
			# shellcheck disable=SC2016 # a dpkg-query format
			cf_states=$(dpkg-query -W -f='${db:Status-Status} ${Package}\n' "${to_remove[@]}" 2> /dev/null) || cf_rc=$?
			if (( cf_rc > 1 )); then
				echo "Error: cannot read the package states of ${de}" >&2
				return 1
			fi
			mapfile -t conffiles_left < <(awk '$1 == "config-files" { print $2 }' <<< "$cf_states")
			mapfile -t to_remove < <(awk 'NF' <<< "$list")
		fi
	fi

	# Apply the change.
	if [[ "$direction" == "upgrade" ]]; then
		if [[ ${#to_install[@]} -eq 0 ]]; then
			echo "${de}: nothing to install for upgrade ${current} -> ${target}"
		else
			echo "Upgrading ${de} from ${current} to ${target} (${#to_install[@]} new packages)"
			ACTUALLY_INSTALLED=()
			# --allow-downgrades for the same reason as the initial
			# install path: the per-DE pin (still in effect during a
			# tier upgrade) can resolve some packages to an older
			# vendor-archive version, and apt -y refuses without it.
			# Same Recommends and exclusions as the first install.
			local apt_extra=()
			# Say it explicitly: image builds install the desktop before the
			# BSP package turns Recommends off in the apt config.
			if [[ "$DESKTOP_INSTALL_RECOMMENDS" == "yes" ]]; then
				apt_extra+=(--install-recommends)
			else
				apt_extra+=(--no-install-recommends)
			fi
			local exclude
			for exclude in $DESKTOP_PACKAGES_EXCLUDE; do
				apt_extra+=("${exclude}-")
			done
			# The manifest lists the new packages before the install: a power
			# loss then keeps them.
			mkdir -p /etc/armbian/desktop
			if ! PKG_INSTALL_PLAN_FILE="/etc/armbian/desktop/${de}.packages" \
				pkg_install --allow-downgrades -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" "${apt_extra[@]}" "${to_install[@]}"; then
				echo "Error: pkg_install failed during upgrade" >&2
				return 1
			fi
			# Configure the new packages, as an install does (for example the
			# COSMIC Store backends at the mid tier).
			if [[ -f "${desktops_dir}/postinst/${de}.sh" ]]; then
				bash "${desktops_dir}/postinst/${de}.sh" || true
			fi
			# Hide the listed entries that the new packages brought.
			_desktop_hide_apps
		fi
		# The Rockchip multimedia setup of an install at this tier.
		PKG_INSTALL_PLAN_FILE="/etc/armbian/desktop/${de}.packages" tier="$target" _module_desktops_rockchip_multimedia
	else
		if [[ ${#to_remove[@]} -eq 0 && ${#conffiles_left[@]} -eq 0 ]]; then
			echo "${de}: nothing to remove for downgrade ${current} -> ${target}"
		else
			echo "Downgrading ${de} from ${current} to ${target} (${#to_remove[@]} packages to remove)"
			if ! _module_desktops_purge "${to_remove[@]}"; then
				echo "Error: package purge failed during downgrade" >&2
				return 1
			fi
			if [[ ${#conffiles_left[@]} -gt 0 ]] && ! DEBIAN_FRONTEND=noninteractive dpkg --purge "${conffiles_left[@]}" > /dev/null; then
				echo "Error: cannot purge the configuration files of ${conffiles_left[*]}" >&2
				return 1
			fi
			# rewrite the manifest, removing the just-removed packages
			if [[ -f "/etc/armbian/desktop/${de}.packages" ]]; then
				local removed_set=" ${to_remove[*]} ${conffiles_left[*]} "
				local kept=()
				while IFS= read -r pkg; do
					[[ -z "$pkg" ]] && continue
					if [[ "$removed_set" != *" $pkg "* ]]; then
						kept+=("$pkg")
					fi
				done < "/etc/armbian/desktop/${de}.packages"
				# An empty manifest stays: the desktop owns no package.
				if [[ ${#kept[@]} -gt 0 ]]; then
					printf '%s\n' "${kept[@]}" > "/etc/armbian/desktop/${de}.packages"
				else
					: > "/etc/armbian/desktop/${de}.packages"
				fi
			fi
		fi
	fi

	# Update the tier marker
	printf '%s\n' "$target" > "/etc/armbian/desktop/${de}.tier"
	debug_log "module_desktops ${direction}: ${de} ${current} -> ${target}"
	return 0
}
