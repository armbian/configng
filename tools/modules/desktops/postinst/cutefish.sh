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
