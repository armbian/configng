#!/bin/bash
set +e
# overwrite stock lightdm greeter configuration
if [ -d /etc/armbian/lightdm ]; then cp -R /etc/armbian/lightdm /etc/; fi

# Armbian session defaults: labwc reads /etc/xdg/labwc when the user has no
# ~/.config/labwc. Panel, launcher and notification configs stay in the same
# folder: the session starts them with explicit paths, so other desktops
# that use waybar, fuzzel or mako keep their own defaults.
config_src="$(dirname "$(readlink -f "$0")")/../branding/labwc"
if [ -d "$config_src" ]; then
	mkdir -p /etc/xdg/labwc
	cp -R --no-preserve=ownership "$config_src/." /etc/xdg/labwc/
	chmod 755 /etc/xdg/labwc/lock
fi

# Browser launcher in the panel, as on Raspberry Pi OS. The mid and full
# tiers install a browser; the minimal tier has none.
panel=/etc/xdg/labwc/wf-panel.ini
if [ -f "$panel" ] && ! grep -q '^launcher_1_browser' "$panel"; then
	for app in chromium google-chrome firefox-esr firefox; do
		if [ -f "/usr/share/applications/${app}.desktop" ]; then
			sed -i "/^launcher_2_files/i launcher_1_browser = ${app}.desktop" "$panel"
			break
		fi
	done
fi
