#!/bin/bash
set +e

# Armbian branding for Plasma Mobile. System defaults only: users can
# still change everything.
light=/usr/share/backgrounds/armbian/armbian18-Dre0x-Minum-light-3840x2160.jpg
dark=/usr/share/backgrounds/armbian/armbian03-Dre0x-Minum-dark-3840x2160.jpg

# Wallpaper package. Plasma shows images_dark with a dark color scheme.
package=/usr/share/wallpapers/Armbian
mkdir -p "$package/contents/images" "$package/contents/images_dark"
ln -sf "$light" "$package/contents/images/3840x2160.jpg"
ln -sf "$dark" "$package/contents/images_dark/3840x2160.jpg"
cat > "$package/metadata.json" <<- EOF
{
	"KPlugin": {
		"Authors": [ { "Name": "Dre0x" } ],
		"Id": "Armbian",
		"Name": "Armbian"
	}
}
EOF

# Home screen wallpaper. Plasma runs each update script once per user
# at login. It changes only the Plasma default.
updates=/usr/share/plasma/shells/org.kde.plasma.mobileshell/contents/updates
mkdir -p "$updates"
cat > "$updates/armbian-branding.js" <<- EOF
	desktops().forEach(function (d) {
		d.currentConfigGroup = ["Wallpaper", "org.kde.image", "General"];
		var image = d.readConfig("Image");
		if (d.wallpaperPlugin == "org.kde.image" && (!image || image == "Next" || image.indexOf("/wallpapers/Next") >= 0)) {
			d.writeConfig("Image", "file://${package}/");
		}
		// The favourites bar background covers the logo on the wallpaper.
		// Folio keeps its settings in the "Folio" group.
		d.currentConfigGroup = ["Folio"];
		if (d.configKeys.indexOf("showFavoritesBarBackground") < 0) {
			d.writeConfig("showFavoritesBarBackground", false);
		}
		// Start with the phone apps in the dock and on the first page.
		// The home screen skips apps that are not installed.
		var app = function (id) { return { type: "application", storageId: id + ".desktop" }; };
		var favorites = d.readConfig("favorites");
		if (!favorites || favorites == "[]" || favorites == "{}") {
			d.writeConfig("favorites", JSON.stringify(["org.kde.plasma.dialer", "org.kde.spacebar",
				"org.kde.angelfish", "org.kde.plasma.camera"].map(app)));
		}
		var pages = d.readConfig("pages");
		if (!pages || pages == "[[]]" || pages == "{}") {
			var first = ["org.kde.merkuro.calendar", "org.kde.koko", "org.kde.elisa", "org.kde.kclock",
				"org.kde.kweather", "org.kde.marble.maps", "org.kde.phonebook", "org.kde.krecorder",
				"org.kde.mobile.plasmasettings", "org.kde.discover", "org.kde.qmlkonsole", "org.kde.qrca"];
			d.writeConfig("pages", JSON.stringify([first.map(function (id, i) {
				var a = app(id);
				a.row = Math.floor(i / 4);
				a.column = i % 4;
				return a;
			})]));
		}
	});
EOF

# Terminal apps (Terminal=true, such as htop) open in qmlkonsole.
# The KDE default is Konsole, which is not installed. KDE starts
# "<terminal> -e sh -c ...", but qmlkonsole 26.08 takes the command
# after -e as one argument. The wrapper joins the arguments.
# Uninstall leaves this setting: then the wrapper starts the system
# default terminal, so other desktops still open terminal apps.
terminal=/usr/share/armbian/plasma-mobile/terminal
mkdir -p "${terminal%/*}"
cat > "$terminal" << 'EOF'
#!/bin/bash
if ! command -v qmlkonsole > /dev/null; then
	for fallback in x-terminal-emulator konsole xterm; do
		command -v "$fallback" > /dev/null && exec "$fallback" "$@"
	done
	echo "No terminal found: install a terminal, such as konsole." >&2
	exit 1
fi
if [[ "$1" == "-e" ]]; then
	shift
	exec qmlkonsole -e "$(printf '%q ' "$@")"
fi
exec qmlkonsole "$@"
EOF
chmod 755 "$terminal"
kwriteconfig6 --file /etc/xdg/kdeglobals --group General --key TerminalApplication "$terminal"
kwriteconfig6 --file /etc/xdg/kdeglobals --group General --key TerminalService --delete

# Welcome screen. It shows the Breeze "Next" images and NAME from
# os-release ("Powered by"). Armbian keeps NAME from Debian or Ubuntu.
# Give the welcome screen only its own images, pages and os-release.
welcome=/usr/share/armbian/plasma-mobile
# The welcome screen zooms its background: a sharp logo gets cut.
# Use the blurred login wallpaper for the light and dark theme.
blurred=/usr/share/backgrounds/armbian-lightdm/armbian03-Dre0x-Minum-dark-blurred-3840x2160.jpg
for variant in images images_dark; do
	dir="$welcome/wallpapers/Next/contents/${variant}"
	mkdir -p "$dir"
	# The welcome screen loads these names. Qt reads the JPEG content.
	for size in 5120x2880 1440x2960; do
		ln -sf "$blurred" "$dir/$size.png"
	done
done
sed 's/^NAME=.*/NAME="Armbian"/' /etc/os-release > "$welcome/os-release"

# Armbian first login sets the time zone and the network. Hide these
# welcome pages: a page here replaces the page with the same ID.
for page in time wifi; do
	id="org.kde.plasma.mobileinitialstart.${page}"
	dir="$welcome/plasma/mobileinitialstart/${id}"
	mkdir -p "$dir/contents/ui"
	cat > "$dir/metadata.json" <<- EOF
	{
		"KPackageStructure": "KPackage/GenericQML",
		"KPlugin": { "Id": "${id}" }
	}
	EOF
	cat > "$dir/contents/ui/main.qml" <<- EOF
	import QtQuick
	import org.kde.plasma.mobileinitialstart.initialstart

	InitialStartModule {
		name: ""
		available: false
		contentItem: Item {}
	}
	EOF
done

# The last welcome page shows the Armbian penguin, not Konqi.
# Every armbian-bsp-cli package ships the penguin (packages/bsp/common).
id=org.kde.plasma.mobileinitialstart.finished
penguin=/usr/share/armbian/fastfetch/penguin.png
if [ -f "$penguin" ] && [ -d "/usr/share/plasma/mobileinitialstart/${id}" ]; then
	dir="$welcome/plasma/mobileinitialstart/${id}"
	rm -rf "$dir"
	mkdir -p "$welcome/plasma/mobileinitialstart"
	cp -r "/usr/share/plasma/mobileinitialstart/${id}" "$dir"
	sed -i "s|\"konqi-calling.png\"|\"file://${penguin}\"|" "$dir/contents/ui/main.qml"
	rm -f "$dir/contents/ui/konqi-calling.png" "$dir/contents/ui/konqi-calling.png.license"
fi

dropin='/etc/systemd/user/app-plasma\x2dmobile\x2dinitial\x2dstart@.service.d'
mkdir -p "$dropin"
cat > "$dropin/armbian-branding.conf" <<- EOF
[Service]
BindReadOnlyPaths=${welcome}/os-release:/etc/os-release
Environment=XDG_DATA_DIRS=${welcome}:/usr/local/share:/usr/share
EOF

# Settings for the Plasma Mobile session only. startplasmamobile reads
# /etc/profile first, then plasma-mobile-envmanager writes its defaults.
cat > /etc/profile.d/armbian-plasma-mobile.sh << 'EOF'
# Armbian: settings for the Plasma Mobile session only.
if [ "$DESKTOP_SESSION" = "plasma-mobile" ]; then
	# Hide Armbian Config, a keyboard text menu, and Merkuro Contacts:
	# Phonebook is the contacts app. The home screen hides the apps in
	# this list. The envmanager rewrites its own copy at every login, so
	# keep ours in the user config directory: that one wins. Other
	# desktops show them.
	if command -v kreadconfig6 > /dev/null; then
		hide_file="${XDG_CONFIG_HOME:-$HOME/.config}/applications-blacklistrc"
		hide_mobile="${XDG_CONFIG_HOME:-$HOME/.config}/plasma-mobile/applications-blacklistrc"
		# Write the list once: keep an empty list that the user sets.
		if ! grep -qs '^blacklist=' "$hide_file"; then
			[ -f "$hide_mobile" ] || PLASMA_PLATFORM=phone:handset QT_QPA_PLATFORM=offscreen plasma-mobile-envmanager --apply-settings > /dev/null 2>&1
			hide_list=$(kreadconfig6 --file "$hide_mobile" --group Applications --key blacklist)
			kwriteconfig6 --file "$hide_file" --group Applications --key blacklist "${hide_list:+$hide_list,}configng,org.kde.merkuro.contact"
		fi
		unset hide_file hide_mobile hide_list
	fi
	# Plain app names, as on other phones. Copy the launchers at every
	# login, so package updates reach the copies. Translations stay.
	if [ -n "$XDG_RUNTIME_DIR" ]; then
		names_dir="$XDG_RUNTIME_DIR/armbian-plasma-mobile"
		mkdir -p "$names_dir/applications"
		rm -f "$names_dir"/applications/*.desktop
		for names_app in org.kde.spacebar:Messages org.kde.angelfish:Browser org.kde.elisa:Music \
			org.kde.qrca:"QR Scanner" org.kde.phonebook:Contacts org.kde.okular.kirigami:Documents \
			org.kde.marble.maps:Maps org.kde.merkuro.calendar:Calendar org.kde.merkuro.mail:Mail; do
			names_src="/usr/share/applications/${names_app%%:*}.desktop"
			[ -f "$names_src" ] || continue
			# Hide the copy when the app is removed during the session.
			names_try=
			grep -q '^TryExec=' "$names_src" || names_try=$(sed -n 's/^Exec=\([^ ]*\).*/\1/p' "$names_src" | head -n 1)
			# Only the main entry: keep the action names.
			sed -e "/^\[Desktop Action/,\$!{s|^Name=.*|Name=${names_app#*:}|; /^Name\[en/d}" \
				-e "${names_try:+/^\[Desktop Entry\]/a TryExec=$names_try}" "$names_src" \
				> "$names_dir/applications/${names_app%%:*}.desktop"
		done
		case ":${XDG_DATA_DIRS}:" in
		*:"$names_dir":*) ;;
		*) export XDG_DATA_DIRS="$names_dir:${XDG_DATA_DIRS:-/usr/local/share:/usr/share}" ;;
		esac
		unset names_dir names_app names_src names_try
	fi
	# en_US shows a 12-hour clock. Outside the 12-hour countries, use
	# en_GB for the time: English, 24-hour. A Plasma setting still wins.
	case "${LANG}:${LC_TIME}" in
	en_US*:)
		tz=$(readlink /etc/localtime | sed 's|.*/zoneinfo/||')
		country=$(awk -F'\t' -v tz="$tz" '$3 == tz { print $1; exit }' /usr/share/zoneinfo/zone.tab 2> /dev/null)
		case "$country" in
		"" | US | CA | AU | NZ | IN | PH | PK | BD | EG | SA | MY | CO | LR) ;;
		*) export LC_TIME=en_GB.UTF-8 ;;
		esac
		unset tz country
		;;
	esac
fi
EOF

# The 24-hour time above needs this locale.
if ! locale -a 2> /dev/null | grep -qi '^en_GB\.utf-\?8$'; then
	sed -i 's/^# *\(en_GB.UTF-8 UTF-8\)/\1/' /etc/locale.gen
	grep -q '^en_GB.UTF-8 UTF-8' /etc/locale.gen || echo "en_GB.UTF-8 UTF-8" >> /etc/locale.gen
	locale-gen > /dev/null
fi

# Weather starts with the system location: the time zone that Armbian
# first login sets. It runs once per user, at the first session start.
weather=/usr/share/armbian/plasma-mobile/weather-location
cat > "$weather" << 'EOF'
#!/bin/bash
# Add the time zone city to KWeather, once per user.
[[ "$DESKTOP_SESSION" == "plasma-mobile" ]] || exit 0
done_file="${XDG_STATE_HOME:-$HOME/.local/state}/armbian/weather-location"
[[ -e "$done_file" ]] && exit 0
# Mark it done only on success: a failed attempt runs again next time.
mark_done() { mkdir -p "${done_file%/*}" && touch "$done_file"; }

config="${XDG_CONFIG_HOME:-$HOME/.config}/kweather/kweatherrc"
# Keep the locations that the user has.
if grep -qs '^\[WeatherLocations\]' "$config"; then
	mark_done
	exit 0
fi

tz=$(timedatectl show -p Timezone --value 2> /dev/null)
[[ "$tz" == */* && "$tz" != Etc/* ]] || exit 0
# zone.tab: "SI	+4603+01431	Europe/Ljubljana". ISO 6709 coordinates.
read -r country coord < <(awk -F'\t' -v tz="$tz" '$3 == tz { print $1, $2; exit }' \
	/usr/share/zoneinfo/zone.tab /usr/share/zoneinfo/zone1970.tab 2> /dev/null)
[[ -n "$coord" ]] || exit 0
# The locale (often en_US) does not tell the unit: use the country.
case "${country%%,*}" in
	US | LR | BS | BZ | KY | PW | FM | MH) unit=Fahrenheit ;;
	*) unit=Celsius ;;
esac
# KWeather reads the numbers in the C locale: "46.05", not "46,05".
read -r lat lon < <(echo "$coord" | LC_ALL=C awk '{
	n = match(substr($0, 2), /[+-]/)
	a = substr($0, 1, n); o = substr($0, n + 1)
	print deg(a, 2), deg(o, 3)
}
function deg(s, d,   v) {
	v = substr(s, 2, d) + substr(s, d + 2, 2) / 60 + substr(s, d + 4, 2) / 3600
	return (substr(s, 1, 1) == "-" ? -v : v)
}')
city="${tz##*/}"
city="${city//_/ }"

# Write a copy, then move it in one step: a failed write leaves no
# partial location, which the check above would take as the user's.
mkdir -p "${config%/*}" || exit 1
# Each run has its own copy: two runs do not change one file.
tmp=$(mktemp "$config.XXXXXX") || exit 1
trap 'rm -f "$tmp"' EXIT
if [[ -f "$config" ]]; then
	cp "$config" "$tmp" || exit 1
fi
# kwriteconfig6 returns 0 also when the save fails (full disk): read
# each value back. On a mismatch the next login tries again.
set_key() { # group... key value
	local args=() key value
	while (($# > 2)); do args+=(--group "$1"); shift; done
	key=$1 value=$2
	kwriteconfig6 --file "$tmp" "${args[@]}" --key "$key" -- "$value" &&
		[[ "$(kreadconfig6 --file "$tmp" "${args[@]}" --key "$key")" == "$value" ]] ||
		{ rm -f "$tmp"; exit 1; }
}
for key in "locationName:$city" "latitude:$lat" "longitude:$lon" "timezone:$tz" "index:0"; do
	set_key WeatherLocations armbian "${key%%:*}" "${key#*:}"
done
set_key General temperatureUnits "$unit"
set_key General firstStartup false
mv -f "$tmp" "$config" || { rm -f "$tmp"; exit 1; }
mark_done
EOF
chmod 755 "$weather"
cat > /etc/xdg/autostart/armbian-weather-location.desktop <<- EOF
[Desktop Entry]
Type=Application
Name=Armbian weather location
Exec=${weather}
NoDisplay=true
X-KDE-autostart-phase=2
EOF

# qmlkonsole 26.08 defaults to the "Breeze" color scheme, but it ships
# only "BreezeModified". The terminal was black on white.
if ! grep -qs '^colorScheme=' /etc/xdg/qmlkonsolerc; then
	kwriteconfig6 --file /etc/xdg/qmlkonsolerc --group General --key colorScheme BreezeModified
fi

# Angelfish opens noai.duckduckgo.com, which shows an "AI turned off"
# popup. Use the Armbian home page, like the other browsers, and the
# plain DuckDuckGo search.
if ! grep -qs '^homepage=' /etc/xdg/angelfishrc; then
	kwriteconfig6 --file /etc/xdg/angelfishrc --group Browser --key homepage https://www.armbian.com
	kwriteconfig6 --file /etc/xdg/angelfishrc --group Browser --key newTabUrl https://www.armbian.com
	kwriteconfig6 --file /etc/xdg/angelfishrc --group Browser --key searchBaseUrl "https://duckduckgo.com/?q="
fi

# Discover: Flathub has more apps for phones.
if command -v flatpak > /dev/null; then
	flatpak remote-add --system --if-not-exists flathub \
		https://dl.flathub.org/repo/flathub.flatpakrepo 2> /dev/null
fi

# Lock screen: the Armbian wallpaper, light or dark.
kwriteconfig6 --file /etc/xdg/kscreenlockerrc --group Greeter --group Wallpaper \
	--group org.kde.image --group General --key Image "file://${package}/"
