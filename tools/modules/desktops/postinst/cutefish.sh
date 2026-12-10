#!/bin/bash
set +e

# Armbian wallpaper on the desktop, the lock screen and the login screen.
# Cutefish uses this file when the user has no wallpaper. The login screen
# shows the wallpaper of the last user. The divert survives package upgrades.
default=/usr/share/backgrounds/cutefishos/default.jpg
armbian=/usr/share/backgrounds/armbian/armbian03-Dre0x-Minum-dark-3840x2160.jpg
if [ -f "$armbian" ] && [ -d "${default%/*}" ]; then
	dpkg-divert --quiet --local --rename --divert "$default.cutefish" --add "$default"
	ln -sf "$armbian" "$default"
fi

# Icons in the Cutefish style for two apps: Additional Drivers names the
# icon "jockey", which no theme has, and Armbian Imager has a dark tile.
# The drawing goes on the theme's own tile. /usr/local keeps it out of the
# theme package; the theme searches there first.
icons_src="$(dirname "$(readlink -f "$0")")/../branding/cutefish/icons"
plate=/usr/share/icons/Cutefish/apps/scalable/cutefish-application-plate.svg
icons_dst=/usr/local/share/icons/Cutefish/apps/scalable
if [ -f "$plate" ] && [ -d "$icons_src" ]; then
	mkdir -p "$icons_dst"
	plate_svg=$(cat "$plate")
	for icon in "$icons_src"/*.svg; do
		[ -f "$icon" ] || continue
		printf '%s%s\n</svg>\n' "${plate_svg%</svg>*}" "$(cat "$icon")" > "$icons_dst/${icon##*/}"
	done
fi

# Dock: Files, Terminal, the browser and Settings. The other Cutefish apps
# stay in the Apps grid. The dock reads Dock/Pinned from
# ~/.config/cutefish/shell.conf; without it, it pins 11 apps.
# New users get it from /etc/skel. An existing user has the file from the
# first login, without the pins: add them as the user, not as root.
pins="cutefish-filemanager, cutefish-terminal"
for app in google-chrome chromium chromium-browser firefox-esr firefox; do
	if [ -f "/usr/share/applications/${app}.desktop" ]; then
		pins="${pins}, ${app}"
		break
	fi
done
pins="${pins}, cutefish-settings"
mkdir -p /etc/skel/.config/cutefish
conf=/etc/skel/.config/cutefish/shell.conf
if [ ! -f "$conf" ] || ! grep -q '^\[Dock\]' "$conf"; then
	printf '[Dock]\nPinned=%s\n' "$pins" >> "$conf"
fi
while IFS=: read -r username _ uid _ _ home _; do
	[ "$uid" -ge 1000 ] && [ "$uid" -lt 65534 ] && [ -d "$home" ] || continue
	runuser -u "$username" -- sh -c '
		f="$1/.config/cutefish/shell.conf"
		[ -f "$f" ] && [ ! -L "$f" ] || exit 0
		grep -q "^Pinned=" "$f" && exit 0
		if grep -q "^\[Dock\]$" "$f"; then
			sed -i "/^\[Dock\]\$/a Pinned=$2" "$f"
		else
			printf "\n[Dock]\nPinned=%s\n" "$2" >> "$f"
		fi' sh "$home" "$pins"
done < /etc/passwd
