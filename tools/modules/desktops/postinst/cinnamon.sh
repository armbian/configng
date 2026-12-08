#!/bin/bash
set +e
# overwrite stock lightdm greeter configuration
if [ -d /etc/armbian/lightdm ]; then cp -R /etc/armbian/lightdm /etc/; fi
#if [ -f /etc/lightdm/slick-greeter.conf ]; then sed -i 's/armbian03-Dre0x-Minum-dark-blurred-3840x2160.jpg/armbian-4k-neon-gray-penguin-gauss.jpg/g' /etc/lightdm/slick-greeter.conf; fi

# Cinnamon defaults name gedit and eog, which are not installed.
# Without them, text opens in LibreOffice and images in GIMP. The Cinnamon
# session puts /usr/share/cinnamon first in XDG_DATA_DIRS, so this file
# overrides the packaged one. /etc/xdg/mimeapps.list stays in control.
rm -f /etc/xdg/x-cinnamon-mimeapps.list
install -d /usr/share/cinnamon/applications
cat > /usr/share/cinnamon/applications/x-cinnamon-mimeapps.list <<EOF
[Default Applications]
text/plain=org.gnome.TextEditor.desktop;
image/bmp=org.gnome.Loupe.desktop;viewnior.desktop;
image/gif=org.gnome.Loupe.desktop;viewnior.desktop;
image/jpeg=org.gnome.Loupe.desktop;viewnior.desktop;
image/png=org.gnome.Loupe.desktop;viewnior.desktop;
image/tiff=org.gnome.Loupe.desktop;viewnior.desktop;
image/webp=org.gnome.Loupe.desktop;viewnior.desktop;
EOF

# disable Pulseaudio timer scheduling which does not work with sndhdmi driver
if [ -f /etc/pulse/default.pa ]; then sed "s/load-module module-udev-detect$/& tsched=0/g" -i /etc/pulse/default.pa; fi

##dconf desktop settings
keys=/etc/dconf/db/local.d/00-desktop
profile=/etc/dconf/profile/user

install -Dv /dev/null $keys
install -Dv /dev/null $profile

# gather dconf settings
# deconf dump org/nemo/ > nemo_backup
# deconf dump org/cinnamon/ > cinnamon_desktop_backup

# The terminal: gnome-terminal (cinnamon.yaml). An older install can have
# only another x-terminal-emulator: branding runs again without installs.
cinnamon_terminal=$(command -v gnome-terminal || readlink -f /usr/bin/x-terminal-emulator)

echo "[org/nemo/list-view]
default-visible-columns=['name', 'size', 'type', 'date_modified', 'owner', 'permissions']

[org/nemo/preferences]
quick-renames-with-pause-in-between=true
show-advanced-permissions=true
show-compact-view-icon-toolbar=false
show-full-path-titles=true
show-hidden-files=true
show-home-icon-toolbar=true
show-icon-view-icon-toolbar=false
show-image-thumbnails='never'
show-list-view-icon-toolbar=false
show-new-folder-icon-toolbar=true
show-open-in-terminal-toolbar=true

[org/nemo/window-state]
geometry='800x550+550+244'
maximized=false
sidebar-bookmark-breakpoint=5

[org/cinnamon]
desklet-decorations=0
desktop-effects=false
enabled-applets=['panel1:left:0:menu@cinnamon.org:0', 'panel1:left:1:show-desktop@cinnamon.org:1', 'panel1:left:2:grouped-window-list@cinnamon.org:2', 'panel1:right:0:systray@cinnamon.org:3', 'panel1:right:1:xapp-status@cinnamon.org:4', 'panel1:right:2:notifications@cinnamon.org:5', 'panel1:right:3:printers@cinnamon.org:6', 'panel1:right:4:removable-drives@cinnamon.org:7', 'panel1:right:5:keyboard@cinnamon.org:8', 'panel1:right:6:favorites@cinnamon.org:9', 'panel1:right:7:network@cinnamon.org:10', 'panel1:right:8:sound@cinnamon.org:11', 'panel1:right:9:power@cinnamon.org:12', 'panel1:right:10:calendar@cinnamon.org:13']
enabled-desklets=@as []
next-applet-id=14
panels-height=['1:33']
panels-resizable=['1:true']
startup-animation=false

[org/cinnamon/desktop/a11y/applications]
screen-keyboard-enabled=false
screen-reader-enabled=false

[org/cinnamon/desktop/a11y/mouse]
dwell-click-enabled=false
dwell-threshold=10
dwell-time=1.2
secondary-click-enabled=false
secondary-click-time=1.2

[org/cinnamon/desktop/background]
picture-options='zoom'
picture-uri='file:///usr/share/backgrounds/armbian/armbian03-Dre0x-Minum-dark-3840x2160.jpg'
primary-color='#456789'
secondary-color='#FFFFFF'

[org/cinnamon/desktop/applications/terminal]
exec='${cinnamon_terminal}'

[org/cinnamon/desktop/default-applications/terminal]
exec='${cinnamon_terminal}'

[org/cinnamon/desktop/interface]
clock-show-date=true
cursor-theme='whiteglass'
gtk-theme='Numix'
icon-theme='Numix'
scaling-factor=uint32 0
toolkit-accessibility=false

[org/cinnamon/desktop/media-handling]
autorun-never=false

[org/cinnamon/desktop/screensaver]
picture-options='zoom'
picture-uri='file:///usr/share/backgrounds/armbian-lightdm/armbian03-Dre0x-Minum-dark-3840x2160'
primary-color='#456789'
secondary-color='#FFFFFF'

[org/cinnamon/desktop/wm/preferences]
num-workspaces=2
theme='Numix'

[org/cinnamon/settings-daemon/peripherals/touchpad]
disable-while-typing=true
horiz-scroll-enabled=false
motion-acceleration=5.4820717131474108
motion-threshold=2
natural-scroll=false
scroll-method='two-finger-scrolling'
three-finger-click=2
two-finger-click=3

[org/cinnamon/settings-daemon/plugins/power]
button-power='interactive'
critical-battery-action='hibernate'
idle-brightness=30
idle-dim-time=90
lid-close-ac-action='nothing'
lid-close-battery-action='nothing'
sleep-display-ac=600
sleep-display-battery=600
sleep-inactive-ac-timeout=0
sleep-inactive-battery-timeout=0

[org/cinnamon/settings-daemon/plugins/xsettings]
buttons-have-icons=true
menus-have-icons=true

[org/cinnamon/sounds]
login-enabled=false
logout-enabled=false
plug-enabled=false
switch-enabled=false
tile-enabled=false
unplug-enabled=false" >> $keys

# Panel and menu launchers. The Cinnamon defaults name firefox, which is
# not installed. Pin the file manager, the installed browsers and the
# terminal (gnome-terminal, cinnamon.yaml).
apps=(nemo.desktop)
for app in chromium.desktop chromium-browser.desktop google-chrome.desktop org.gnome.Terminal.desktop; do
	[ -f "/usr/share/applications/${app}" ] && apps+=("${app}")
done
gwl=/usr/share/cinnamon/applets/grouped-window-list@cinnamon.org
if [ -d "$gwl" ]; then
	printf '{"pinned-apps": {"override-props": true, "default": [%s]}}\n' \
		"$(printf '"%s",' "${apps[@]}" | sed 's/,$//')" > "$gwl/settings-override.json"
fi
printf "[org/cinnamon]\nfavorite-apps=[%s, 'cinnamon-settings.desktop']\n" \
	"$(printf "'%s'," "${apps[@]}" | sed 's/,$//; s/,/, /g')" > /etc/dconf/db/local.d/01-launchers

echo "user-db:user
system-db:local" >> $profile

dconf update

#re-compile schemas
if [ -d /usr/share/glib-2.0/schemas ]; then glib-compile-schemas /usr/share/glib-2.0/schemas; fi
