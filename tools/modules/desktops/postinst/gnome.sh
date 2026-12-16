#!/bin/bash
set +e
# overwrite stock lightdm greeter configuration
if [ -d /etc/armbian/lightdm ]; then cp -R /etc/armbian/lightdm /etc/; fi
#if [ -f /etc/lightdm/slick-greeter.conf ]; then sed -i 's/armbian03-Dre0x-Minum-dark-blurred-3840x2160.jpg/armbian-4k-black-psycho-gauss.jpg/g' /etc/lightdm/slick-greeter.conf; fi

# Disable Pulseaudio timer scheduling which does not work with sndhdmi driver
if [ -f /etc/pulse/default.pa ]; then sed "s/load-module module-udev-detect$/& tsched=0/g" -i  /etc/pulse/default.pa; fi

# set wallpapper to armbian
keys=/etc/dconf/db/local.d/00-bg
profile=/etc/dconf/profile/user

install -Dv /dev/null $keys
install -Dv /dev/null $profile

# set default shortcuts
# Build the favorites list dynamically — armbian-imager is only
# published for amd64/arm64 (see common.yaml mid-tier arch gate),
# so skip the shortcut on arches where the .desktop file isn't
# going to exist. Uses the file presence at postinst time as the
# single source of truth: if apt just installed armbian-imager,
# the .desktop is there; if it was stripped via tier_overrides,
# it isn't, and the favorites bar stays clean instead of showing
# a broken shortcut.
# Dock: the terminal, then the browsers that are installed. Ptyxis where
# the release ships it, else Terminator (still installed for splits).
if [ -f /usr/share/applications/org.gnome.Ptyxis.desktop ]; then
	favorites="'org.gnome.Ptyxis.desktop'"
else
	favorites="'terminator.desktop'"
fi
for app in chromium.desktop chromium-browser.desktop google-chrome.desktop; do
	if [ -f "/usr/share/applications/${app}" ]; then
		favorites="${favorites}, '${app}'"
	fi
done
# The armbian-imager package ships "Armbian Imager.desktop".
for app in armbian-imager.desktop "Armbian Imager.desktop"; do
	if [ -f "/usr/share/applications/${app}" ]; then
		favorites="${favorites}, '${app}'"
	fi
done
# VS Code (mid tier): the new file name, else the old one.
for app in com.microsoft.VSCode.desktop code.desktop; do
	if [ -f "/usr/share/applications/${app}" ]; then
		favorites="${favorites}, '${app}'"
		break
	fi
done
# Discord: amd64 only.
for app in thunderbird.desktop discord.desktop; do
	if [ -f "/usr/share/applications/${app}" ]; then
		favorites="${favorites}, '${app}'"
	fi
done

# Tray icons. Debian and Ubuntu use different UUIDs. GNOME skips a missing one.
extensions="'appindicatorsupport@rgcjonas.gmail.com', 'ubuntu-appindicators@ubuntu.com'"
# AI agents panel (mid and full tiers). GNOME skips it when not installed.
extensions="${extensions}, 'armbian-agents@armbian.com'"

# Tiling Shell replaces Ubuntu Tiling Assistant. Debian and Ubuntu do not
# package it, so get the build for this GNOME version from
# extensions.gnome.org. If the download fails, the image has no tiling.
tilingshell_uuid='tilingshell@ferrarodomenico.com'
tilingshell_dir="/usr/share/gnome-shell/extensions/${tilingshell_uuid}"
shell_ver=$(dpkg-query -W -f='${Version}' gnome-shell 2>/dev/null)
# Leading digits after the epoch: 1:43.9-1 -> 43, 48~beta-4 -> 48.
# Enable the extension only when the download, extraction and schemas all succeed.
tilingshell_ok=0
if [[ "${shell_ver#*:}" =~ ^([0-9]+) ]] &&
	python3 - "$tilingshell_uuid" "${BASH_REMATCH[1]}" "$tilingshell_dir" <<- 'PYEOF'
	import io, json, sys, urllib.request, zipfile
	uuid, shell, dest = sys.argv[1:]
	ego = "https://extensions.gnome.org"
	url = f"{ego}/extension-info/?uuid={uuid}&shell_version={shell}"
	info = json.load(urllib.request.urlopen(url, timeout=60))
	data = urllib.request.urlopen(ego + info["download_url"], timeout=120).read()
	zipfile.ZipFile(io.BytesIO(data)).extractall(dest)
	PYEOF
then
	[[ -f "${tilingshell_dir}/metadata.json" ]] &&
		glib-compile-schemas "${tilingshell_dir}/schemas" &&
		tilingshell_ok=1
fi
if [[ ${tilingshell_ok} == 1 ]]; then
	extensions="${extensions}, '${tilingshell_uuid}'"
else
	rm -rf "$tilingshell_dir"
	echo "Warning: Tiling Shell install failed, image has no tiling extension" >&2
fi

# Top bar: Show Apps and workspace buttons. The branding module installs it.
[[ -f /usr/share/gnome-shell/extensions/armbian-panel@armbian.com/metadata.json ]] &&
	extensions="${extensions}, 'armbian-panel@armbian.com'"

cat >> "$keys" <<- EOF

	[org/gnome/shell]
	favorite-apps = [${favorites}]
	enabled-extensions = [${extensions}]
	disabled-extensions = ['tiling-assistant@ubuntu.com']

	# Tiling Shell layouts. Layout 1 suits ultrawide screens: two stacked
	# tiles on each side, two equal columns in the center.
	[org/gnome/shell/extensions/tilingshell]
	layouts-json='[{"id":"Layout 1","tiles":[{"x":0,"y":0,"width":0.22,"height":0.5,"groups":[1,2]},{"x":0,"y":0.5,"width":0.22,"height":0.5,"groups":[1,2]},{"x":0.22,"y":0,"width":0.28,"height":1,"groups":[2,5]},{"x":0.5,"y":0,"width":0.28,"height":1,"groups":[5,3]},{"x":0.78,"y":0,"width":0.22,"height":0.5,"groups":[3,4]},{"x":0.78,"y":0.5,"width":0.22,"height":0.5,"groups":[3,4]}]},{"id":"Layout 2","tiles":[{"x":0,"y":0,"width":0.22,"height":1,"groups":[1]},{"x":0.22,"y":0,"width":0.56,"height":1,"groups":[1,2]},{"x":0.78,"y":0,"width":0.22,"height":1,"groups":[2]}]},{"id":"Layout 3","tiles":[{"x":0,"y":0,"width":0.33,"height":1,"groups":[1]},{"x":0.33,"y":0,"width":0.67,"height":1,"groups":[1]}]},{"id":"Layout 4","tiles":[{"x":0,"y":0,"width":0.67,"height":1,"groups":[1]},{"x":0.67,"y":0,"width":0.33,"height":1,"groups":[1]}]}]'

	# Four fixed workspaces: the top bar has a button for each.
	# Ubuntu turns on dynamic workspaces in its schema override.
	[org/gnome/mutter]
	dynamic-workspaces=false

	[org/gnome/desktop/wm/preferences]
	num-workspaces=4

	[org/gnome/settings-daemon/plugins/power]
	sleep-inactive-ac-timeout='0'

	# Clickpad right-click. Modern Lenovo / Dell / HP laptops use
	# clickpads (no separate physical buttons under the touchpad), and
	# GNOME's per-arch defaults sometimes leave new users without a
	# working right-click out of the box.
	#
	# tap-to-click=true: single-finger tap → left click.
	# click-method='areas': physical press in the bottom-right corner
	#                       of the touchpad → right-click. Verified
	#                       working on a current-gen Lenovo where the
	#                       'fingers' (two-finger tap) default did not
	#                       reliably trigger BTN_RIGHT.
	#
	# Alternative (single-valued, so only one of the two): swap the
	# line below to click-method='fingers' if you prefer two-finger
	# tap. The system-wide default here is just a default — users can
	# override per-account via 'gsettings set …' or GNOME Settings.
	[org/gnome/desktop/peripherals/touchpad]
	tap-to-click=true
	click-method='areas'

	[org/gnome/desktop/interface]
	icon-theme='Numix'

	[org/gnome/desktop/background]
	picture-uri='file:///usr/share/backgrounds/armbian/armbian18-Dre0x-Minum-light-3840x2160.jpg'
	picture-uri-dark='file:///usr/share/backgrounds/armbian/armbian03-Dre0x-Minum-dark-3840x2160.jpg'
	picture-options='zoom'
	primary-color='#456789'
	secondary-color='#FFFFFF'

	[org/gnome/desktop/screensaver]
	picture-uri='file:///usr/share/backgrounds/armbian/armbian03-Dre0x-Minum-dark-3840x2160.jpg'
	picture-options='zoom'
	primary-color='#456789'
	secondary-color='#FFFFFF'
	EOF

echo "user-db:user
system-db:local" >> $profile

# App grid folders: GNOME's defaults, plus Armbian Config and the Ubuntu
# repository, driver and language tools in System, and Characters and
# Xournal++ in Utilities.
# GNOME writes its own defaults only when this list is empty.
# GNOME 47+ ships the folder names. Older GNOME: the gnome-menus name for
# Utilities, a plain name for System.
dirs=/usr/share/desktop-directories
system_name="name='X-GNOME-Shell-System.directory'\ntranslate=true"
[ -f "$dirs/X-GNOME-Shell-System.directory" ] || system_name="name='System'\ntranslate=false"
utilities_name="name='X-GNOME-Shell-Utilities.directory'\ntranslate=true"
if [ ! -f "$dirs/X-GNOME-Shell-Utilities.directory" ]; then
	if [ -f "$dirs/X-GNOME-Utilities.directory" ]; then
		utilities_name="name='X-GNOME-Utilities.directory'\ntranslate=true"
	else
		utilities_name="name='Utilities'\ntranslate=false"
	fi
fi
cat > /etc/dconf/db/local.d/00-app-folders <<- EOF
	[org/gnome/desktop/app-folders]
	folder-children=['System', 'Utilities']

	[org/gnome/desktop/app-folders/folders/System]
	$(printf '%b' "$system_name")
	apps=['nm-connection-editor.desktop', 'org.gnome.DejaDup.desktop', 'org.gnome.baobab.desktop', 'org.gnome.DiskUtility.desktop', 'im-config.desktop', 'org.gnome.Logs.desktop', 'org.freedesktop.MalcontentControl.desktop', 'org.gnome.Sysprof.desktop', 'org.gnome.SystemMonitor.desktop', 'org.gnome.tweaks.desktop', 'software-properties-gtk.desktop', 'software-properties-drivers.desktop', 'gnome-language-selector.desktop', 'configng.desktop']

	[org/gnome/desktop/app-folders/folders/Utilities]
	$(printf '%b' "$utilities_name")
	apps=['org.gnome.Decibels.desktop', 'org.gnome.Connections.desktop', 'org.gnome.Papers.desktop', 'org.gnome.Evince.desktop', 'org.gnome.FileRoller.desktop', 'org.gnome.font-viewer.desktop', 'org.gnome.Loupe.desktop', 'org.gnome.seahorse.Application.desktop', 'org.gnome.Seahorse.desktop', 'org.gnome.Characters.desktop', 'com.github.xournalpp.xournalpp.desktop']
EOF

dconf update

# Clean up any leftover gnome-ubuntu-panel.desktop hider stub. An
# earlier version of this postinst dropped a NoDisplay=true stub at
# /usr/local/share/applications/gnome-ubuntu-panel.desktop to hide
# Canonical's broken-iconed "Ubuntu" panel entry from the GNOME app
# grid. The stub turned out to break gnome-control-center entirely:
# the panel is a gnome-control-center compiled-in descriptor, not a
# normal app launcher, and on startup the panel-walk asserts on the
# stub being a valid desktop file, abort()s, and Settings will not
# launch at all. Strip the stub if it exists.
rm -f /usr/local/share/applications/gnome-ubuntu-panel.desktop

# Ptyxis defaults: the neutral GNOME palette instead of Ubuntu's, and
# the same transparency as Terminator. Users can still change both.
if [ -f /usr/share/applications/org.gnome.Ptyxis.desktop ]; then
	cat > /usr/share/glib-2.0/schemas/90_armbian-ptyxis.gschema.override <<- EOF
		[org.gnome.Ptyxis.Profile]
		palette='gnome'
		opacity=0.90
	EOF
fi

# No donation reminder notification, where GNOME has one.
if grep -qs donation-reminder-enabled /usr/share/glib-2.0/schemas/org.gnome.settings-daemon.plugins.housekeeping.gschema.xml; then
	cat > /usr/share/glib-2.0/schemas/90_armbian-housekeeping.gschema.override <<- EOF
		[org.gnome.settings-daemon.plugins.housekeeping]
		donation-reminder-enabled=false
	EOF
fi

#compile schemas
if [ -d /usr/share/glib-2.0/schemas ]; then
	glib-compile-schemas /usr/share/glib-2.0/schemas
fi

# GNOME Software: apps from Flathub and from the apt repositories.
if command -v gnome-software > /dev/null; then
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
