#!/bin/bash
set +e

# Armbian user defaults: orange accent, wallpaper, dock.
config_src="$(dirname "$(readlink -f "$0")")/../branding/cosmic/config"

# cosmic-session pulls in cosmic-greeter. Its postinst points
# display-manager.service to cosmic-greeter. Armbian uses SDDM:
# armbian-firstlogin and the autologin menu know SDDM, not greetd.
# cosmic-greeter reads /etc/X11/default-display-manager on upgrade.
# Image builds remove the link: armbian-firstlogin enables SDDM later.
dm_link=/etc/systemd/system/display-manager.service
if [ -f /usr/lib/systemd/system/sddm.service ]; then
	echo /usr/bin/sddm > /etc/X11/default-display-manager
	echo "sddm shared/default-x-display-manager select sddm" | debconf-set-selections 2> /dev/null
	if [ "$(readlink "$dm_link")" = /lib/systemd/system/cosmic-greeter.service ]; then
		systemctl stop cosmic-greeter.service 2> /dev/null
		ln -sf /usr/lib/systemd/system/sddm.service "$dm_link"
		systemctl daemon-reload 2> /dev/null
	fi
fi

# COSMIC Store: apps from Flathub and from the apt repositories.
if command -v cosmic-store > /dev/null; then
	# appstream-data-pop lists Pop!_OS apt packages. Armbian does not have them.
	for f in /usr/share/app-info/yaml/pop_*.yml.gz; do
		[ -f "$f" ] || continue
		dpkg-divert --quiet --local --rename --divert "$f.disabled" --add "$f"
	done
	# Icons for apt apps. appstream downloads only the metadata by default.
	icons_conf=/etc/apt/apt.conf.d/60armbian-appstream-icons
	if [ ! -f "$icons_conf" ]; then
		cat > "$icons_conf" <<- APT
		Acquire::IndexTargets::deb::DEP-11-icons::DefaultEnabled "true";
		Acquire::IndexTargets::deb::DEP-11-icons-hidpi::DefaultEnabled "true";
		APT
		apt-get update -qq > /dev/null 2>&1
	fi
	if command -v flatpak > /dev/null; then
		flatpak remote-add --system --if-not-exists flathub \
			https://dl.flathub.org/repo/flathub.flatpakrepo 2> /dev/null
	fi
fi

# Dock: the browser, then the COSMIC apps. Only installed apps:
# the dock shows a placeholder icon for a missing app.
dock=""
browser_found=""
for app in google-chrome chromium chromium-browser \
	com.system76.CosmicFiles com.system76.CosmicEdit com.system76.CosmicTerm \
	com.system76.CosmicStore com.system76.CosmicSettings; do
	[ -f "/usr/share/applications/${app}.desktop" ] || continue
	case $app in
		com.system76.*) ;;
		*)
			[ -n "$browser_found" ] && continue
			browser_found=yes
			;;
	esac
	dock="${dock}    \"${app}\",
"
done

# New users get the files from /etc/skel. Existing users keep their own settings.
for home in /etc/skel /home/*; do
	[ -d "$home" ] || continue
	dst="$home/.config/cosmic"
	mkdir -p "$dst"
	[ -d "$config_src" ] && cp -rn "$config_src/." "$dst/"
	fav="$dst/com.system76.CosmicAppList/v1/favorites"
	if [ ! -f "$fav" ]; then
		mkdir -p "${fav%/*}"
		cat > "$fav" <<- RON
		[
		${dock}]
		RON
	fi
	if [ "$home" != /etc/skel ]; then
		user=$(basename "$home")
		chown -R "$user:$user" "$home/.config" 2> /dev/null
	fi
done
