
# Start of config ng interface

module_options+=(
	["set_colors,author"]="@Tearran"
	["set_colors,ref_link"]=""
	["set_colors,feature"]="set_colors"
	["set_colors,desc"]="Change the background color of the terminal or dialog box"
	["set_colors,example"]="set_colors 0-7"
	["set_colors,doc_link"]=""
	["set_colors,status"]="Active"
)
#
# Function to set the tui colors
#
function set_colors() {
	local color_code=$1

	if [ "$DIALOG" = "whiptail" ]; then
		set_newt_colors "$color_code"
		#echo "color code: $color_code" | show_infobox ;
	elif [ "$DIALOG" = "dialog" ]; then
		set_term_colors "$color_code"
	elif [ "$DIALOG" = "read" ]; then
		# Text-based interface doesn't support colors, just return success
		return 0
	else
		echo "Invalid dialog type: $DIALOG"
		return 1
	fi
}

#
# Function to set the colors for newt
#
function set_newt_colors() {
	local color_code=$1
	case $color_code in
		0) color="black" ;;
		1) color="red" ;;
		2) color="green" ;;
		3) color="yellow" ;;
		4) color="blue" ;;
		5) color="magenta" ;;
		6) color="cyan" ;;
		7) color="white" ;;
		8) color="black" ;;
		9) color="red" ;;
		*) return ;;
	esac
	export NEWT_COLORS="root=,$color"
}

#
# Function to set the colors for terminal
#
function set_term_colors() {
	local color_code=$1
	# Not a terminal: the output is data, for example an --api answer.
	[[ -t 1 ]] || return 0
	case $color_code in
		0) color="\e[40m" ;; # black
		1) color="\e[41m" ;; # red
		2) color="\e[42m" ;; # green
		3) color="\e[43m" ;; # yellow
		4) color="\e[44m" ;; # blue
		5) color="\e[45m" ;; # magenta
		6) color="\e[46m" ;; # cyan
		7) color="\e[47m" ;; # white
		*)
			echo "Invalid color code"
			return 1
			;;
	esac
	# Only to a terminal: --api output is read by programs.
	[[ -t 1 ]] && echo -e "$color"
	return 0
}

module_options+=(
	["set_desktop_theme,author"]="@igorpecovnik"
	["set_desktop_theme,ref_link"]=""
	["set_desktop_theme,feature"]="set_desktop_theme"
	["set_desktop_theme,desc"]="Use the Armbian colors in a desktop terminal"
	["set_desktop_theme,example"]="set_desktop_theme"
	["set_desktop_theme,doc_link"]=""
	["set_desktop_theme,status"]="Active"
)
#
# Terminal background: "light", "dark" or empty (no answer). Asks the terminal (OSC 11).
#
function get_term_background() {
	local old reply="" c traps sig=""
	old=$(stty -g 2> /dev/null < /dev/tty) || return 0
	# Ctrl-C during the query: restore echo and line input, then send the signal again.
	# Not exit in the trap: read then restores its own saved state, without echo.
	traps=$(trap -p INT TERM)
	trap 'sig=INT' INT
	trap 'sig=TERM' TERM
	stty -icanon -echo < /dev/tty
	printf '\e]11;?\a' > /dev/tty
	# No answer in 0.3 s: the terminal does not support the query.
	while [[ -z "${sig}" ]] && IFS= read -r -s -n1 -t 0.3 -d '' c < /dev/tty; do
		reply+="${c}"
		[[ "${c}" == $'\a' || "${reply}" == *$'\e\\' ]] && break
	done
	stty "${old}" < /dev/tty
	trap - INT TERM
	eval "${traps}"
	[[ -n "${sig}" ]] && kill -s "${sig}" "${BASHPID}"
	# Reply: rgb:RRRR/GGGG/BBBB. The first two hex digits of each are enough.
	[[ "${reply}" =~ rgb:([[:xdigit:]]{2})[[:xdigit:]]*/([[:xdigit:]]{2})[[:xdigit:]]*/([[:xdigit:]]{2}) ]] || return 0
	if (( 299 * 16#${BASH_REMATCH[1]} + 587 * 16#${BASH_REMATCH[2]} + 114 * 16#${BASH_REMATCH[3]} > 127000 )); then
		echo light
	else
		echo dark
	fi
}

#
# Use the Armbian colors when armbian-config starts from a desktop terminal.
# Return 1 when there is no desktop color scheme (SSH, console).
#
function set_desktop_theme() {
	# sudo keeps these two. A terminal on a desktop sets one of them.
	[[ -n "${XDG_CURRENT_DESKTOP}${DISPLAY}" && -n "${SUDO_UID}" ]] || return 1
	[[ -S "/run/user/${SUDO_UID}/bus" ]] || return 1
	# ssh -X sets DISPLAY. sudo drops SSH_CONNECTION: look for sshd in the parent processes.
	local pid=$$ comm
	while (( pid > 1 )); do
		comm=$(< "/proc/${pid}/comm") || break
		[[ "${comm}" == sshd* ]] && return 1
		pid=$(awk '/^PPid:/ {print $2}' "/proc/${pid}/status") || break
	done
	local scheme theme term rc="dialogrc" fg="default" bg="default" method
	local -a user_bus=(runuser -u "${SUDO_USER}" -- env DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${SUDO_UID}/bus"
		XDG_RUNTIME_DIR="/run/user/${SUDO_UID}" timeout 2)
	# ReadOne: portal 1.18 and newer. Read: older portals (bookworm, jammy).
	if command -v gdbus > /dev/null; then
		for method in ReadOne Read; do
			scheme=$("${user_bus[@]}" gdbus call --session --dest org.freedesktop.portal.Desktop \
				--object-path /org/freedesktop/portal/desktop \
				--method "org.freedesktop.portal.Settings.${method}" org.freedesktop.appearance color-scheme 2> /dev/null) && break
		done
	fi
	case "${scheme}" in
		*"uint32 1"*) theme="dark" ;;
		*"uint32 2"*) theme="light" ;;
		*)
			# No preference (0) or no portal. Xfce and Cinnamon answer 0 also for a dark theme.
			# Use the GTK theme name. GNOME default: Adwaita, light.
			case "${XDG_CURRENT_DESKTOP}" in
				*XFCE*) scheme=$("${user_bus[@]}" xfconf-query -c xsettings -p /Net/ThemeName 2> /dev/null) ;;
				*Cinnamon*) scheme=$("${user_bus[@]}" gsettings get org.cinnamon.desktop.interface gtk-theme 2> /dev/null) ;;
				*MATE*) scheme=$("${user_bus[@]}" gsettings get org.mate.interface gtk-theme 2> /dev/null) ;;
				*)
					# GNOME dark style: color-scheme prefer-dark, gtk-theme stays Adwaita.
					scheme=$("${user_bus[@]}" gsettings get org.gnome.desktop.interface color-scheme 2> /dev/null)
					[[ "${scheme}" == *prefer-* ]] ||
						scheme=$("${user_bus[@]}" gsettings get org.gnome.desktop.interface gtk-theme 2> /dev/null)
					;;
			esac
			[[ -n "${scheme}" ]] || return 1
			theme="light"
			[[ "${scheme,,}" == *dark* ]] && theme="dark"
			;;
	esac
	# Terminal colors that do not follow the desktop (Terminator): paint the theme colors.
	# dialog cannot paint white: its WHITE is grey. It keeps the terminal colors.
	term=$(get_term_background)
	if [[ -n "${term}" && "${term}" != "${theme}" ]]; then
		fg="#1a1f36" bg="#ffffff"
		[[ "${theme}" == "dark" ]] && rc="dialogrc-dark" fg="#e6e6e6" bg="#161616"
	fi
	# White (\Z7) back title text is invisible on a light background.
	BACKTITLE="${BACKTITLE//\\Z7/}"
	case "${DIALOG}" in
		dialog)
			# dialog knows only the 8 terminal colors.
			[[ -f "${script_dir}/../share/armbian-config/${rc}" ]] || return 1
			export DIALOGRC="${script_dir}/../share/armbian-config/${rc}"
			;;
		whiptail)
			# Desktop terminals show 24-bit color. sudo drops COLORTERM.
			# The focused button uses "button", the other buttons "compactbutton".
			local orange="#f05a28" purple="#8b3dff" white="#ffffff" n="${fg},${bg}"
			export COLORTERM=truecolor
			export NEWT_COLORS="root=${n} window=${n} shadow=${n} textbox=${n} listbox=${n}
				border=${orange},${bg} title=${orange},${bg} sellistbox=${orange},${bg}
				button=${white},${purple} actbutton=${white},${purple} compactbutton=${n}
				actlistbox=${white},${orange} actsellistbox=${white},${orange}
				checkbox=${n} actcheckbox=${white},${orange} entry=${n} label=${n}
				roottext=${n} helpline=${n} emptyscale=${n} fullscale=${fg},${orange}"
			;;
		*) return 1 ;;
	esac
}

#
# Function to reset the colors
#
function reset_colors() {
	echo -e "\e[0m"
}

module_options+=(
	["parse_menu_items,author"]="@viraniac"
	["parse_menu_items,ref_link"]=""
	["parse_menu_items,feature"]="parse_menu_items"
	["parse_menu_items,desc"]="Parse json to get list of desired menu or submenu items. Can return pairs or triplets depending on --with-help flag."
	["parse_menu_items,example"]="parse_menu_items 'menu_options_array'\nparse_menu_items 'menu_options_array' --with-help"
	["parse_menu_items,doc_link"]=""
	["parse_menu_items,status"]="Active"
)
#
# Function to parse the menu items
#
parse_menu_items() {
	local -n options=$1
	local with_help=false

	# Check if --with-help flag is passed
	[[ "$2" == "--with-help" ]] && with_help=true

	while IFS= read -r id; do
		IFS= read -r description
		IFS= read -r condition
		IFS= read -r container_type
		IFS= read -r help_text
		# Append [C] for container-based software
		if [[ "$container_type" != "null" && -n "$container_type" ]]; then
			description="$description [C]"
		fi
		# If the condition field is not empty and not null, run the function specified in the condition
		if [[ -n $condition && $condition != "null" ]]; then
			# If the function returns a truthy value, add the menu item to the menu
			if eval $condition; then
				if $with_help; then
					# Return triplets: id, description, help
					options+=("$id" "  -  $description" "$help_text")
				else
					# Return pairs: id, description
					options+=("$id" "  -  $description")
				fi
			fi
		else
			# If the condition field is empty or null, add the menu item to the menu
			if $with_help; then
				# Return triplets: id, description, help
				options+=("$id" "  -  $description " "$help_text")
			else
				# Return pairs: id, description
				options+=("$id" "  -  $description ")
			fi
		fi
	done < <(echo "$json_data" | jq -r '.menu[] | '${parent_id:+".. | objects | select(.id==\"$parent_id\") | .sub[]? |"}' select(.status != "Disabled") | "\(.id)\n\(.description)\n\(.condition)\n\(.container_type // "null")\n\(.help // "")"' || exit 1)
}

module_options+=(
	["generate_top_menu,author"]="@Tearran"
	["generate_top_menu,ref_link"]=""
	["generate_top_menu,feature"]="generate_top_menu"
	["generate_top_menu,desc"]="Build the main menu from a object"
	["generate_top_menu,example"]="generate_top_menu 'json_data'"
	["generate_top_menu,status"]="Active"
)
#
# Function to generate the main menu from a JSON object
#
generate_top_menu() {
	local json_data="$1"
	local status=" "

	while true; do
		local menu_options=()

		parse_menu_items menu_options --with-help

		local OPTION=$(dialog_menu "armbian-config" "$status" 0 100 10 --ok-button Select --cancel-button Exit --item-help -- "${menu_options[@]}")
		local exitstatus=$?

		if [ $exitstatus = 0 ]; then
			[ -z "$OPTION" ] && break
			[[ -n "$debug" ]] && echo "$OPTION"
			# A top-level entry may be a leaf (no 'sub'), in which case it runs
			# its command directly instead of opening an empty submenu. Same
			# test generate_menu uses for its own children.
			local submenu_count=$(jq -r --arg id "$OPTION" '.menu[] | .. | objects | select(.id==$id) | .sub? | length' "$json_file")
			submenu_count=${submenu_count:-0}
			[[ "$submenu_count" == "null" ]] && submenu_count=0
			if [ "$submenu_count" -gt 0 ]; then
				generate_menu "$OPTION"
			else
				execute_command "$OPTION"
			fi
		fi
	done
}

module_options+=(
	["generate_menu,author"]="@Tearran"
	["generate_menu,ref_link"]=""
	["generate_menu,feature"]="generate_menu"
	["generate_menu,desc"]="Generate a submenu from a parent_id"
	["generate_menu,example"]="generate_menu 'parent_id'"
	["generate_menu,status"]="Active"
)
#
# Function to generate the submenu
#
function generate_menu() {
	local parent_id="$1"
	local top_parent_id="$2"
	local status=""
	local menu_title

	# Build menu title from parent IDs
	if [[ -n "$top_parent_id" && -n "$parent_id" ]]; then
		menu_title="$TITLE > $top_parent_id > $parent_id"
	elif [[ -n "$parent_id" ]]; then
		menu_title="$TITLE > $parent_id"
	else
		menu_title="$TITLE"
	fi

	# Get the 'description' text for the current menu item to use as prompt
	local description_text=$(jq -r --arg id "$parent_id" '.menu[] | .. | objects | select(.id==$id) | .description // ""' "$json_file" 2>/dev/null)
	status="$description_text"

	while true; do
		# Get the submenu options for the current parent_id
		local submenu_options=()
		parse_menu_items submenu_options --with-help

		local OPTION=$(dialog_menu "$menu_title" "$status" 0 100 10 --ok-button Select --cancel-button Back --item-help -- "${submenu_options[@]}")

		local exitstatus=$?

		if [ $exitstatus = 0 ]; then
			[ -z "$OPTION" ] && break

			# Check if the selected option has a submenu
			local submenu_count=$(jq -r --arg id "$OPTION" '.menu[] | .. | objects | select(.id==$id) | .sub? | length' "$json_file")
			submenu_count=${submenu_count:-0} # If submenu_count is null or empty, set it to 0
			if [ "$submenu_count" -gt 0 ]; then
				# If it does, generate a new menu for the submenu
				[[ -n "$debug" ]] && echo "$OPTION"
				generate_menu "$OPTION" "$parent_id"
			else
				# If it doesn't, execute the command
				[[ -n "$debug" ]] && echo "$OPTION"
				execute_command "$OPTION"
			fi
		fi
	done
}

module_options+=(
	["execute_command,author"]="@Tearran"
	["execute_command,ref_link"]=""
	["execute_command,feature"]="execute_command"
	["execute_command,desc"]="Needed by generate_menu"
	["execute_command,example"]="execute_command 'id'"
	["execute_command,doc_link"]=""
	["execute_command,status"]="Active"
)
#
# Function to execute the command
#
function execute_command() {
	local id=$1

	# Extract commands
	local commands=$(jq -r --arg id "$id" '
		.menu[] |
		.. |
		objects |
		select(.id == $id) |
		.command[]?' "$json_file")

	# Check if a about exists
	local about=$(jq -r --arg id "$id" '
		.menu[] |
		.. |
		objects |
		select(.id == $id) |
		.about?' "$json_file")

	# If a about exists, display it and wait for user confirmation
	if [[ -n "$about" && "$about" != "null" && $INPUTMODE != "cmd" ]]; then
		get_user_continue "\n\n$about\n\nWould you like to continue?" process_input
	fi

	# Execute each command
	for command in "${commands[@]}"; do
		[[ -n "$debug" ]] && echo "$command"
		eval "$command"
	done
}

module_options+=(
	["show_message,author"]="@Tearran"
	["show_message,ref_link"]=""
	["show_message,feature"]="show_message"
	["show_message,desc"]="Display a message box"
	["show_message,example"]="show_message <<< 'hello world' "
	["show_message,doc_link"]=""
	["show_message,status"]="Active"
)
#
# Function to display a message box
#
function show_message() {
	# Read the input from the pipe
	input=$(cat)

	# Display the "OK" message box with the input data using the dialog_msgbox wrapper
	if [[ $DIALOG != "bash" ]]; then
		dialog_msgbox "$TITLE" "$input" 0 0
	else
		echo -e "$input"
		read -p -r "Press [Enter] to continue..."
	fi
}

module_options+=(
	["show_infobox,author"]="@Tearran"
	["show_infobox,ref_link"]=""
	["show_infobox,feature"]="show_infobox"
	["show_infobox,desc"]="pipeline strings to an infobox "
	["show_infobox,example"]="show_infobox <<< 'hello world' ; "
	["show_infobox,doc_link"]=""
	["show_infobox,status"]="Active"
)
#
# Function to display an infobox with a message
#
function show_infobox() {
	local input
	local BACKTITLE="$BACKTITLE"
	local -a buffer # Declare buffer as an array
	if [ -p /dev/stdin ]; then
		while IFS= read -r line; do
			buffer+=("$line") # Add the line to the buffer
			# If the buffer has more than 10 lines, remove the oldest line
			if ((${#buffer[@]} > 18)); then
				buffer=("${buffer[@]:1}")
			fi
			# Display the lines in the buffer in the infobox using the dialog_infobox wrapper
			TERM=ansi dialog_infobox "$TITLE" "$(printf "%s\n" "${buffer[@]}")" 16 90
			sleep 0.5
		done
	else

		input="$1"
		# Display the infobox using the dialog_infobox wrapper
		TERM=ansi dialog_infobox "$TITLE" "$input" 6 80
	fi
	echo -ne '\033[3J' # clear the screen
}

module_options+=(
	["show_menu,author"]="@Tearran"
	["show_menu,ref_link"]=""
	["show_menu,feature"]="show_menu"
	["show_menu,desc"]="Display a menu from pipe"
	["show_menu,example"]="show_menu <<< armbianmonitor -h  ; "
	["show_menu,doc_link"]=""
	["show_menu,status"]="Active"
)
#
#
#
show_menu() {

	# Get the input and convert it into an array of options
	inpu_raw=$(cat)
	# Remove the lines before -h
	input=$(echo "$inpu_raw" | sed 's/-\([a-zA-Z]\)/\1/' | grep '^  [a-zA-Z] ' | grep -v '\[')
	options=()
	while read -r line; do
		package=$(echo "$line" | awk '{print $1}')
		description=$(echo "$line" | awk '{$1=""; print $0}' | sed 's/^ *//')
		options+=("$package" "$description")
	done <<< "$input"

	# Display the menu and get the user's choice using the dialog_menu wrapper
	[[ $DIALOG != "bash" ]] && choice=$(dialog_menu "$TITLE" "Choose an option:" 0 0 9 -- "${options[@]}")

	# Check if the user made a choice
	if [ $? -eq 0 ]; then
		echo "$choice"
	else
		exit 0
	fi

}

module_options+=(
	["get_user_continue,author"]="@Tearran"
	["get_user_continue,ref_link"]=""
	["get_user_continue,feature"]="get_user_continue"
	["get_user_continue,desc"]="Display a Yes/No dialog box and process continue/exit"
	["get_user_continue,example"]="get_user_continue 'Do you wish to continue?' process_input"
	["get_user_continue,doc_link"]=""
	["get_user_continue,status"]="Active"
)
#
# Function to display a Yes/No dialog box
#
function get_user_continue() {
	local message="$1"
	local next_action="$2"

	if dialog_yesno "Warning" "$message" "Yes" "No" 15 80; then
		$next_action
	else
		$next_action "No"
	fi
}


#
# Functions to display warning for 10 seconds with a gauge
#
module_options+=(
	["info_wait_autocontinue,author"]="@igorpecovnik"
	["info_wait_autocontinue,ref_link"]=""
	["info_wait_autocontinue,feature"]="info_wait_autocontinue"
	["info_wait_autocontinue,desc"]="Display a warning with a gauge for 10 seconds then continue"
	["info_wait_autocontinue,example"]=""
	["info_wait_autocontinue,doc_link"]=""
	["info_wait_autocontinue,status"]="Active"
)
function info_wait_continue() {
	local message="$1"
	local next_action="$2"
	{
	for ((i=0; i<=100; i+=10)); do
		sleep 1
		echo $i
	done
	} | dialog_gauge "$TITLE" "$message" 15 80

	# Execute the next action after the gauge completes
	[[ -n "$next_action" ]] && $next_action
}

menu_options+=(
	["get_user_continue,author"]="@Tearran"
	["get_user_continue,ref_link"]=""
	["get_user_continue,feature"]="process_input"
	["get_user_continue,desc"]="used to process the user's choice paired with get_user_continue"
	["get_user_continue,example"]="get_user_continue 'Do you wish to continue?' process_input"
	["get_user_continue,status"]="Active"
	["get_user_continue,doc_link"]=""
)
#
# Function to process the user's choice paired with get_user_continue
#
function process_input() {
	local input="$1"
	if [ "$input" = "No" ]; then
		# user canceled
		echo "User canceled. exiting"
		exit 0
	fi
}

module_options+=(
	["get_user_continue_secure,author"]="@Tearran"
	["get_user_continue_secure,ref_link"]=""
	["get_user_continue_secure,feature"]="get_user_continue_secure"
	["get_user_continue_secure,desc"]="Secure version of get_user_continue"
	["get_user_continue_secure,example"]="get_user_continue_secure 'Do you wish to continue?' process_input"
	["get_user_continue_secure,doc_link"]=""
	["get_user_continue_secure,status"]="Active"
)
#
# Secure version of get_user_continue
#
function get_user_continue_secure() {
	local message="$1"
	local next_action="$2"

	# Define a list of allowed functions
	local allowed_functions=("process_input" "other_function")
	# Check if the next_action is in the list of allowed functions
	found=0
	for func in "${allowed_functions[@]}"; do
		if [[ "$func" == "$next_action" ]]; then
			found=1
			break
		fi
	done

	if [[ "$found" -eq 1 ]]; then
		if dialog_yesno "" "$message" "Yes" "No" 10 80; then
			$next_action
		else
			$next_action "No"
		fi
	else
		echo "Error: Invalid function"

		exit 1
	fi
}

module_options+=(
	["see_current_apt,author"]="@Tearran"
	["see_current_apt,ref_link"]=""
	["see_current_apt,feature"]="see_current_apt"
	["see_current_apt,desc"]="Check when apt list was last updated and suggest updating or update"
	["see_current_apt,example"]="see_current_apt or see_current_apt update"
	["see_current_apt,doc_link"]=""
	["see_current_apt,status"]="Active"
)
#
# Function to check when the package list was last updated
#
see_current_apt() {
	# Number of seconds in a day
	local update_apt="$1"
	local day=86400
	local ten_minutes=600
	# Get the current date as a Unix timestamp
	local now=$(date +%s)

	# Get the timestamp of the most recently updated file in /var/lib/apt/lists/
	local update=$(stat -c %Y /var/lib/apt/lists/* 2>/dev/null | sort -n | tail -1)

	# Check if the update timestamp was found
	if [[ -z "$update" ]]; then
		echo "No package lists found."
		return 1 # No package lists exist
	fi

	# Calculate the number of seconds since the last update
	local elapsed=$((now - update))

	# Check if any apt-related processes are running
	if ps -C apt-get,apt,dpkg > /dev/null; then
		echo "A package manager is currently running."
		export running_pkg="true"
		return 1 # The processes are running
	else
		export running_pkg="false"
	fi

	# Check if the package list is up-to-date
	if ((elapsed < ten_minutes)); then
		[[ "$update_apt" != "update" ]] && echo "The package lists are up-to-date."
		return 0 # The package lists are up-to-date
	else
		[[ "$update_apt" != "update" ]] && echo "Update the package lists." # Suggest updating
		[[ "$update_apt" == "update" ]] && pkg_update
		return 0 # The package lists are not up-to-date
	fi
}

module_options+=(
	["sanitize,author"]="@Tearran"
	["sanitize,desc"]="Make sure param contains only valid chars"
	["sanitize,example"]="sanitize 'foo_bar_42'"
	["sanitize,feature"]="sanitize"
	["sanitize,status"]="Interface"
)

sanitize() {
	[[ "$1" =~ ^[a-zA-Z0-9_=-]+$ ]] && echo "$1" || die "Invalid argument: $1"
}

module_options+=(
	["die,author"]="@dimitry-ishenko"
	["die,desc"]="Exit with error code 1, optionally printing a message to stderr"
	["die,example"]="run_critical_function || die 'The world is about to end'"
	["die,feature"]="die"
	["die,status"]="Interface"
)

die() {
	(( $# )) && echo "$@" >&2
	exit 1
}

#
# Dialog abstraction layer - provides unified interface for whiptail/dialog
# Maintains backward compatibility while allowing easy switching between dialog tools
#

module_options+=(
	["dialog_menu,author"]="@armbian"
	["dialog_menu,desc"]="Display a menu dialog using the configured dialog tool. Supports --item-help for additional help text per item."
	["dialog_menu,example"]="dialog_menu \"Title\" \"Prompt\" option1 \"Description 1\" option2 \"Description 2\"\n# With --item-help:\ndialog_menu \"Title\" \"Prompt\" --item-help tag1 \"Item 1\" \"Help for item 1\" tag2 \"Item 2\" \"Help for item 2\""
	["dialog_menu,feature"]="dialog_menu"
	["dialog_menu,status"]="Active"
)

#
# Function to strip dialog color codes
# Removes \Z sequences (e.g., \Zb\Z1\Zn) used by dialog colors
# Used when whiptail is active since it doesn't support color codes
#
strip_color_codes() {
	local text="$1"
	# Remove all dialog color escape sequences \Z<any char>
	echo "$text" | sed 's/\\Z.//g'
}

# Display a menu dialog with proper redirection for each dialog tool
dialog_menu() {
	local title="$1"
	local prompt="$2"
	local height="${3:-0}"
	local width="${4:-80}"
	local list_height="${5:-9}"
	shift 5

	# Parse arguments: everything before -- is extra args, everything after is data
	local extra_args=()
	local options=()
	local use_item_help=false

	while [[ $# -gt 0 ]]; do
		if [[ "$1" == "--" ]]; then
			shift
			break
		elif [[ "$1" == --* ]]; then
			# For dialog options that require arguments (like --ok-button), consume both the flag and its value
			case "$1" in
				--ok-button|--cancel-button|--yes-button|--no-button|--default-item|--backtitle)
					extra_args+=("$1")
					shift
					if [[ $# -gt 0 && "$1" != --* ]]; then
						extra_args+=("$1")
						shift
					fi
					;;
				--item-help)
					use_item_help=true
					extra_args+=("$1")
					shift
					;;
				*)
					extra_args+=("$1")
					shift
					;;
			esac
		else
			break
		fi
	done

	# All remaining arguments are data (options)
	options=("$@")

	case "$DIALOG" in
		"whiptail")
			# whiptail doesn't support --item-help, convert triplets to pairs
			local whiptail_args=()
			local whiptail_options=()
			for arg in "${extra_args[@]}"; do
				[[ "$arg" != "--item-help" ]] && whiptail_args+=("$arg")
			done
			# If using item-help, convert triplets (tag, item, help) to pairs (tag, item)
			if $use_item_help; then
				for ((j=0; j<${#options[@]}; j+=3)); do
					whiptail_options+=("${options[j]}" "${options[j+1]}")
				done
			else
				whiptail_options=("${options[@]}")
			fi
			whiptail --title "$(strip_color_codes "$title")" "${whiptail_args[@]}" --backtitle "$(strip_color_codes "$BACKTITLE")" --menu "$prompt" $height $width $list_height "${whiptail_options[@]}" 3>&1 1>&2 2>&3
			;;
		"dialog")
			# dialog outputs selection to stderr by default; swap stdout/stderr (3>&1 1>&2 2>&3) to capture stderr to stdout for command substitution
			dialog --colors --title "$title" "${extra_args[@]}" --backtitle "$BACKTITLE" --menu "$prompt" $height $width $list_height "${options[@]}" 3>&1 1>&2 2>&3
			;;
		"read")
			# Fallback to read - handle --no-items and --item-help if present
			local use_no_items=false
			for arg in "${extra_args[@]}"; do
				[[ "$arg" == "--no-items" ]] && use_no_items=true
			done

			# Debug: show options array
			debug_log "dialog_menu(read): options array has ${#options[@]} elements"
			debug_log "dialog_menu(read): use_item_help=$use_item_help"

			if $use_no_items; then
				# Simple list without descriptions
				local i=1
				for item in "${options[@]}"; do
					echo "$i. $item" >&2
					((i++))
				done
			elif $use_item_help; then
				# Triplets of tag, item, and help text. Only print tag +
				# item; the help text is meant for F1/hover in dialog and
				# would just produce noisy three-segment lines like
				#   "1. CINM01 - Install Cinnamon - Install the Cinnamon desktop environment"
				# in this read-mode fallback.
				local i=1
				for ((j=0; j<${#options[@]}; j+=3)); do
					# Remove "  -  " prefix from description for cleaner display
					local desc="${options[j+1]#\  -\  }"
					echo "$i. ${options[j]} - $desc" >&2
					((i++))
				done
			else
				# Pairs of item and description
				local i=1
				for ((j=0; j<${#options[@]}; j+=2)); do
					# Remove "  -  " prefix from description for cleaner display
					local desc="${options[j]#\  -\  }"
					echo "$i. $desc - ${options[j+1]}" >&2
					((i++))
				done
			fi
			read -p "Enter choice number: " choice_index
			if [[ "$choice_index" =~ ^[0-9]+$ ]] && [ "$choice_index" -ge 1 ] && [ "$choice_index" -lt "$i" ]; then
				if $use_no_items; then
					echo "${options[((choice_index-1))]}"
				elif $use_item_help; then
					echo "${options[((choice_index-1)*3)]}"
				else
					echo "${options[((choice_index-1)*2)]}"
				fi
			fi
			;;
	esac
}

module_options+=(
	["dialog_inputbox,author"]="@armbian"
	["dialog_inputbox,desc"]="Display an input box dialog using the configured dialog tool"
	["dialog_inputbox,example"]="dialog_inputbox \"Title\" \"Prompt\" \"default_value\""
	["dialog_inputbox,feature"]="dialog_inputbox"
	["dialog_inputbox,status"]="Active"
)

# Display an input box dialog with proper redirection for each dialog tool
dialog_inputbox() {
	local title="$1"
	local prompt="$2"
	local default="${3:-}"
	local height="${4:-0}"
	local width="${5:-80}"
	local extra_args=("${@:6}")

	# Parse remaining arguments as extra args

	case "$DIALOG" in
		"whiptail")
			whiptail --title "$(strip_color_codes "$title")" "${extra_args[@]}" --backtitle "$(strip_color_codes "$BACKTITLE")" --inputbox "$prompt" $height $width "$default" 3>&1 1>&2 2>&3
			;;
		"dialog")
			# dialog outputs selection to stderr by default; swap stdout/stderr (3>&1 1>&2 2>&3) to capture stderr to stdout for command substitution
			dialog --colors --title "$title" "${extra_args[@]}" --backtitle "$BACKTITLE" --inputbox "$prompt" $height $width "$default" 3>&1 1>&2 2>&3
			;;
		"read")
			read -p "$prompt [$default]: " result
			echo "${result:-$default}"
			;;
	esac
}

module_options+=(
	["dialog_passwordbox,author"]="@armbian"
	["dialog_passwordbox,desc"]="Display a password input dialog using the configured dialog tool"
	["dialog_passwordbox,example"]="dialog_passwordbox "Title" "Prompt""
	["dialog_passwordbox,feature"]="dialog_passwordbox"
	["dialog_passwordbox,status"]="Active"
)

# Display a password input dialog with proper redirection for each dialog tool
dialog_passwordbox() {
	local title="$1"
	local prompt="$2"
	local height="${3:-0}"
	local width="${4:-80}"
	local extra_args=("${@:5}")
	# Parse remaining arguments as extra args

	case "$DIALOG" in
		"whiptail")
			whiptail --title "$(strip_color_codes "$title")" "${extra_args[@]}" --backtitle "$(strip_color_codes "$BACKTITLE")" --passwordbox "$prompt" $height $width 3>&1 1>&2 2>&3
			;;
		"dialog")
			# dialog outputs selection to stderr by default; swap stdout/stderr (3>&1 1>&2 2>&3) to capture stderr to stdout for command substitution
			dialog --colors --title "$title" "${extra_args[@]}" --backtitle "$BACKTITLE" --insecure --passwordbox "$prompt" $height $width 3>&1 1>&2 2>&3
			;;
		"read")
			# For read mode, use read -s to hide input
			# EOF or Ctrl-D cancels, as in the dialog tools. The newline after the
			# hidden input goes to the terminal, not into the result.
			read -r -s -p "$prompt: " result || { echo "" >&2; return 1; }
			echo "" >&2
			echo "$result"
			;;
	esac
}

module_options+=(
	["dialog_yesno,author"]="@armbian"
	["dialog_yesno,desc"]="Display a yes/no dialog using the configured dialog tool"
	["dialog_yesno,example"]="dialog_yesno \"Title\" \"Question\""
	["dialog_yesno,feature"]="dialog_yesno"
	["dialog_yesno,status"]="Active"
)

# Display a yes/no dialog with proper redirection for each dialog tool
dialog_yesno() {
	local title="$1"
	local prompt="$2"
	local yes_label="${3:-Yes}"
	local no_label="${4:-No}"
	local height="${5:-0}"
	local width="${6:-80}"
	local extra_args=("${@:7}")
	# Parse remaining arguments as extra args

	case "$DIALOG" in
		"whiptail")
			whiptail --title "$(strip_color_codes "$title")" "${extra_args[@]}" --backtitle "$(strip_color_codes "$BACKTITLE")" --yes-button "$yes_label" --no-button "$no_label" --yesno "$prompt" $height $width 3>&1 1>&2 2>&3
			local rc=$?
			clear
			return $rc
			;;
		"dialog")
			dialog --clear --colors --title "$title" "${extra_args[@]}" --backtitle "$BACKTITLE" --yes-button "$yes_label" --no-button "$no_label" --yesno "$prompt" $height $width
			;;
		"read")
			read -p "$prompt [$yes_label/$no_label]: " choice
			local choice_lower=$(echo "$choice" | tr '[:upper:]' '[:lower:]')
			local yes_label_lower=$(echo "$yes_label" | tr '[:upper:]' '[:lower:]')
			[[ "$choice_lower" == "y" ]] || [[ "$choice_lower" == "yes" ]] || [[ "$choice_lower" == "$yes_label_lower" ]]
			;;
	esac
}

module_options+=(
	["dialog_msgbox,author"]="@armbian"
	["dialog_msgbox,desc"]="Display a message box using the configured dialog tool"
	["dialog_msgbox,example"]="dialog_msgbox \"Title\" \"Message\""
	["dialog_msgbox,feature"]="dialog_msgbox"
	["dialog_msgbox,status"]="Active"
)

# Display a message box with proper handling for each dialog tool
dialog_msgbox() {
	local title="$1"
	local prompt="$2"
	local height="${3:-0}"
	local width="${4:-0}"
	local extra_args=("${@:5}")

	case "$DIALOG" in
		"whiptail")
			whiptail --title "$(strip_color_codes "$title")" "${extra_args[@]}" --backtitle "$(strip_color_codes "$BACKTITLE")" --msgbox "$prompt" $height $width
			;;
		"dialog")
			dialog --colors --title "$title" "${extra_args[@]}" --backtitle "$BACKTITLE" --msgbox "$prompt" $height $width
			;;
		"read")
			echo "$prompt"
			# A message box has nothing to cancel, so it must never fail.
			# Non-interactive callers (--api, CI) have no tty: skip the
			# prompt rather than let read's EOF status become the exit
			# code of whatever module called us.
			if [[ -t 0 ]]; then
				read -p "Press Enter to continue..."
			fi
			;;
	esac
}

module_options+=(
	["dialog_infobox,author"]="@armbian"
	["dialog_infobox,desc"]="Display an info box using the configured dialog tool"
	["dialog_infobox,example"]="dialog_infobox \"Title\" \"Message\" 6 80"
	["dialog_infobox,feature"]="dialog_infobox"
	["dialog_infobox,status"]="Active"
)

# Display an info box with proper handling for each dialog tool
dialog_infobox() {
	local title="$1"
	local prompt="$2"
	local height="${3:-6}"
	local width="${4:-80}"

	local extra_args=("${@:5}")

	case "$DIALOG" in
		"whiptail")
			whiptail --title "$(strip_color_codes "$title")" "${extra_args[@]}" --backtitle "$(strip_color_codes "$BACKTITLE")" --infobox "$prompt" $height $width
			;;
		"dialog")
			dialog --colors --title "$title" "${extra_args[@]}" --backtitle "$BACKTITLE" --infobox "$prompt" $height $width
			;;
		"read")
			echo "$prompt"
			;;
	esac
}

module_options+=(
	["dialog_gauge,author"]="@armbian"
	["dialog_gauge,desc"]="Display a gauge dialog for progress indication"
	["dialog_gauge,example"]="echo 50 | dialog_gauge \"Title\" \"Progress\" 10 70"
	["dialog_gauge,feature"]="dialog_gauge"
	["dialog_gauge,status"]="Active"
)

# Display a gauge dialog (typically used with pipes for progress bars)
dialog_gauge() {
	local title="$1"
	local prompt="$2"
	local height="${3:-10}"
	local width="${4:-70}"

	# Parse remaining arguments as extra args
	local extra_args=("${@:5}")
	case "$DIALOG" in
		"whiptail")
			whiptail --title "$(strip_color_codes "$title")" "${extra_args[@]}" --backtitle "$(strip_color_codes "$BACKTITLE")" --gauge "$prompt" $height $width 0
			;;
		"dialog")
			dialog --colors --title "$title" "${extra_args[@]}" --backtitle "$BACKTITLE" --gauge "$prompt" $height $width 0
			;;
		"read")
			# For read mode, just display the prompt
			echo "$prompt"
			cat > /dev/null  # Consume the input
			;;
	esac
}

module_options+=(
	["show_module_help,author"]="@armbian"
	["show_module_help,desc"]="Generic module help dialog for containers and native installs"
	["show_module_help,example"]="show_module_help \"module_headers\" \"Kernel Headers\" \"\" \"native\""
	["show_module_help,feature"]="show_module_help"
	["show_module_help,status"]="Active"
)

#
# Generic module help dialog - works for containers and native installs
# Usage: show_module_help <module_prefix> <title> [additional_info] [module_type]
#   module_prefix: e.g., "module_unbound", "module_headers"
#   title: Display title for the help dialog
#   additional_info: Optional extra info to append (e.g., port, image)
#   module_type: Optional, "container" (default) or "native"
#
show_module_help() {
	local module_prefix="$1"
	local title="$2"
	local additional_info="${3:-}"
	local module_type="${4:-container}"

	local feature="${module_options["${module_prefix},feature"]}"
	local desc="${module_options["${module_prefix},desc"]}"
	local example="${module_options["${module_prefix},example"]}"
	local doc_link="${module_options["${module_prefix},doc_link"]}"

	local help_text="Usage: $feature <command>\n\n"
	help_text+="Available commands:\n\n"

	# Parse commands and create descriptions
	IFS=' ' read -r -a commands <<< "$example"
	for cmd in "${commands[@]}"; do
		# Check if module has custom description for this command
		local custom_desc="${module_options["${module_prefix},help_${cmd}"]}"
		if [[ -n "$custom_desc" ]]; then
			help_text+="$(printf "  %-9s- %s" "$cmd" "$custom_desc")\n"
			continue
		fi

		# Fall back to default descriptions based on module type
		case "$cmd" in
			install)
				if [[ "$module_type" == "container" ]]; then
					help_text+="  install  - Pull Docker image and create container\n"
				else
					help_text+="  install  - $desc\n"
				fi
				;;
			remove)
				if [[ "$module_type" == "container" ]]; then
					help_text+="  remove   - Remove container and image\n"
				else
					help_text+="  remove   - Remove installed packages\n"
				fi
				;;
			purge)
				if [[ "$module_type" == "container" ]]; then
					help_text+="  purge    - Remove container, image, and all data directories\n"
				else
					help_text+="  purge    - Remove packages and all configuration/data\n"
				fi
				;;
			status)
				help_text+="  status   - Show installation status\n"
				;;
			help)
				help_text+="  help     - Show this help message\n"
				;;
			password)
				help_text+="  password - Set admin password\n"
				;;
			*)
				help_text+="  $cmd  - $cmd command\n"
				;;
		esac
	done

	[[ -n "$additional_info" ]] && help_text+="\n$additional_info"
	help_text+="\nDocumentation: $doc_link"

	if [[ "$DIALOG" == "read" ]]; then
		echo -e "$help_text"
	else
		dialog_msgbox "$title Help" "$help_text" 20 70
	fi
}

module_options+=(
	["dialog_checklist,author"]="@armbian"
	["dialog_checklist,desc"]="Display a checklist dialog using the configured dialog tool"
	["dialog_checklist,example"]="dialog_checklist \"Title\" \"Prompt\" option1 \"Description 1\" ON option2 \"Description 2\" OFF"
	["dialog_checklist,feature"]="dialog_checklist"
	["dialog_checklist,status"]="Active"
)

# Display a checklist dialog with proper redirection for each dialog tool
dialog_checklist() {
	local title="$1"
	local prompt="$2"
	local height="${3:-0}"
	local width="${4:-80}"
	local list_height="${5:-9}"
	shift 5

	# Parse arguments: everything before -- is extra args, everything after is data
	local extra_args=()
	local options=()

	while [[ $# -gt 0 ]]; do
		if [[ "$1" == "--" ]]; then
			shift
			break
		elif [[ "$1" == --* ]]; then
			# For dialog options that require arguments, consume both the flag and its value
			case "$1" in
				--ok-button|--cancel-button|--yes-button|--no-button)
					extra_args+=("$1")
					shift
					if [[ $# -gt 0 && "$1" != --* ]]; then
						extra_args+=("$1")
						shift
					fi
					;;
				--separate-output|--nocancel)
					extra_args+=("$1")
					shift
					;;
				*)
					extra_args+=("$1")
					shift
					;;
			esac
		else
			break
		fi
	done

	# All remaining arguments are data (options)
	options=("$@")

	case "$DIALOG" in
		"whiptail")
			whiptail --title "$(strip_color_codes "$title")" "${extra_args[@]}" --backtitle "$(strip_color_codes "$BACKTITLE")" --checklist "$prompt" $height $width $list_height "${options[@]}" 3>&1 1>&2 2>&3
			;;
		"dialog")
			# dialog outputs selection to stderr by default; swap stdout/stderr (3>&1 1>&2 2>&3) to capture stderr to stdout for command substitution
			dialog --colors --title "$title" "${extra_args[@]}" --backtitle "$BACKTITLE" --checklist "$prompt" $height $width $list_height "${options[@]}" 3>&1 1>&2 2>&3
			;;
		"read")
			# Fallback to read - handle checklist by showing numbered list
			local i=1
			for ((j=0; j<${#options[@]}; j+=3)); do
				local status="${options[j+2]}"
				local marker=" "
				[[ "$status" =~ ^[Oo][Nn]$ ]] && marker="*"
				echo "$i. [$marker] ${options[j]} - ${options[j+1]}"
				((i++))
			done
			read -p "Enter choice numbers (comma-separated): " choices
			for choice in ${choices//,/ }; do
				if [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -lt "$i" ]; then
					idx=$((choice - 1))
					echo "${options[idx*3]}"
				fi
			done
			;;
	esac
}

dialog_radiolist() {
	local title="$1"
	local prompt="$2"
	local height="${3:-0}"
	local width="${4:-80}"
	local list_height="${5:-9}"
	shift 5

	# Parse arguments: everything before -- is extra args, everything after is data
	local extra_args=()
	local options=()

	while [[ $# -gt 0 ]]; do
		if [[ "$1" == "--" ]]; then
			shift
			break
		elif [[ "$1" == --* ]]; then
			# For dialog options that require arguments, consume both the flag and its value
			case "$1" in
				--ok-button|--cancel-button|--yes-button|--no-button)
					extra_args+=("$1")
					shift
					if [[ $# -gt 0 && "$1" != --* ]]; then
						extra_args+=("$1")
						shift
					fi
					;;
				--separate-output|--nocancel|--notags)
					extra_args+=("$1")
					shift
					;;
				*)
					extra_args+=("$1")
					shift
					;;
			esac
		else
			break
		fi
	done

	# All remaining arguments are data (options)
	options=("$@")

	case "$DIALOG" in
		"whiptail")
			whiptail --title "$(strip_color_codes "$title")" "${extra_args[@]}" --backtitle "$(strip_color_codes "$BACKTITLE")" --radiolist "$prompt" $height $width $list_height "${options[@]}" 3>&1 1>&2 2>&3
			;;
		"dialog")
			# dialog outputs selection to stderr by default; swap stdout/stderr (3>&1 1>&2 2>&3) to capture stderr to stdout for command substitution
			dialog --colors --title "$title" "${extra_args[@]}" --backtitle "$BACKTITLE" --radiolist "$prompt" $height $width $list_height "${options[@]}" 3>&1 1>&2 2>&3
			;;
		"read")
			# Fallback to read - handle radiolist by showing numbered list
			local i=1
			for ((j=0; j<${#options[@]}; j+=3)); do
				local status="${options[j+2]}"
				local marker=" "
				[[ "$status" =~ ^[Oo][Nn]$ ]] && marker="*"
				echo "$i. [$marker] ${options[j]} - ${options[j+1]}"
				((i++))
			done
			read -p "Enter choice number: " choice
			if [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -lt "$i" ]; then
				idx=$((choice - 1))
				echo "${options[idx*3]}"
			fi
			;;
	esac
}

module_options+=(
	["wait_for_container_ready,author"]="@armbian"
	["wait_for_container_ready,desc"]="Wait for a Docker container to be ready (default: check if running)"
	["wait_for_container_ready,example"]="wait_for_container_ready \"container_name\" 20 3"
	["wait_for_container_ready,feature"]="wait_for_container_ready"
	["wait_for_container_ready,status"]="Active"
)

# Wait for a Docker container to be ready
# Usage: wait_for_container_ready <container_name> [max_attempts] [sleep_interval] [check_type] [extra_condition]
# check_type: "running" (default, works for all containers) or "build_version" (LinuxServer-specific)
wait_for_container_ready() {
	local container_name="$1"
	local max_attempts="${2:-20}"
	local sleep_interval="${3:-3}"
	local check_type="${4:-running}"
	local extra_condition="${5:-}"

	for ((i=1; i<=max_attempts; i++)); do
		local container_ready=false

		case "$check_type" in
			"running"|*)
				local state
				state="$(docker inspect -f '{{.State.Status}}' "$container_name" 2>/dev/null || true)"
				if [[ "$state" == "running" ]]; then
					container_ready=true
				fi
				;;
			"build_version")
				if docker inspect -f '{{ index .Config.Labels "build_version" }}' "$container_name" >/dev/null 2>&1; then
					container_ready=true
				fi
				;;
		esac

		if $container_ready; then
			# Check extra condition if provided
			if [[ -n "$extra_condition" ]]; then
				if eval "$extra_condition"; then
					return 0
				fi
			else
				return 0
			fi
		fi
		sleep "$sleep_interval"
	done

	echo -e "\nTimed out waiting for ${container_name} to start, consult your container logs for more info (\`docker logs ${container_name}\`)"
	return 1
}
