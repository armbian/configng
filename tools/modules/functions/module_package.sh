# package.sh

# internal function
_pkg_have_stdin() { [[ -t 0 ]]; }

declare -A module_options
module_options+=(
	["apt_operation_progress,author"]="@igorpecovnik"
	["apt_operation_progress,desc"]="Internal wrapper for APT operations with progress display"
	["apt_operation_progress,status"]="Internal"
)

# Wrapper for apt operations with progress display
# Replaces debconf-apt-progress with dialog_gauge UI
# Usage: apt_operation_progress <operation> [apt_args...]
# Operations: update, upgrade, full-upgrade, install, remove, fix-broken, clean
apt_operation_progress() {
	local operation="$1"
	shift
	local args=("$@")
	local title="APT Operation"
	local error_file=$(mktemp)
	local rc_file=$(mktemp)
	local exit_code

	# Pre-flight self-heal: a previous apt/dpkg run cut short (power loss or a
	# reboot mid-upgrade) leaves dpkg half-configured, and apt then refuses EVERY
	# mutating operation with "dpkg was interrupted ... run 'dpkg --configure -a'".
	# Repair it up front so install/upgrade/remove recover a board that is only
	# in an interrupted state instead of failing on it. The exit-100 retry in
	# pkg_install/pkg_remove can't cover this: the dialog_gauge path masks apt's
	# real rc, so it never fires non-interactively (DIALOG=word). Cheap no-op when
	# nothing is pending; read-only operations (update/clean) can't hit this.
	case "$operation" in
		install|upgrade|full-upgrade|remove|autopurge|purge|fix-broken)
			if [[ -n "$(ls -A /var/lib/dpkg/updates/ 2>/dev/null)" ]] \
				|| dpkg --audit 2>/dev/null | grep -q .; then
				DEBIAN_FRONTEND=noninteractive dpkg --configure -a >/dev/null 2>&1 || true
			fi
			;;
	esac

	case "$operation" in
		update)
			title="Package Update"
			;;
		upgrade)
			title="Package Upgrade"
			;;
		full-upgrade)
			title="Full Package Upgrade"
			;;
		install)
			title="Install Package"
			;;
		remove|autopurge|purge)
			title="Remove Package"
			;;
		fix-broken)
			title="Fix Broken Packages"
			;;
		clean)
			title="Clean Package Cache"
			;;
		*)
			title="APT Operation"
			;;
	esac

	if [[ "$DIALOG" == "read" ]]; then
		# For read mode, just run without progress
		if [[ "$operation" == "fix-broken" ]]; then
			DEBIAN_FRONTEND=noninteractive apt-get -y --fix-broken install "$@" 2>&1 | tee "$error_file"
		elif [[ "$operation" == "autopurge" ]]; then
			DEBIAN_FRONTEND=noninteractive apt-get -y autopurge "$@" 2>&1 | tee "$error_file"
		else
			DEBIAN_FRONTEND=noninteractive apt-get -y "$operation" "$@" 2>&1 | tee "$error_file"
		fi
		exit_code=${PIPESTATUS[0]}
	else
		# With dialog/whiptail, show progress
		(
			echo "XXX"
			echo "0"
			echo "Starting $operation..."
			echo "XXX"

			# Build apt command
			local apt_cmd
			if [[ "$operation" == "fix-broken" ]]; then
				apt_cmd="DEBIAN_FRONTEND=noninteractive apt-get -o APT::Status-Fd=3 -y --fix-broken install ${args[*]}"
			elif [[ "$operation" == "autopurge" ]]; then
				apt_cmd="DEBIAN_FRONTEND=noninteractive apt-get -o APT::Status-Fd=3 -y autopurge ${args[*]}"
			else
				apt_cmd="DEBIAN_FRONTEND=noninteractive apt-get -o APT::Status-Fd=3 -y $operation ${args[*]}"
			fi

			# Run apt command. APT::Status-Fd=3 adds status lines with the real
			# progress: "dlstatus:<n>:<percent>:<text>" while it downloads,
			# "pmstatus:<pkg>:<percent>:<text>" while dpkg works. Downloads take
			# 0-40 %, dpkg 40-100 %. Without downloads, dpkg takes 0-100 %.
			# update has no dpkg step: downloads take 0-100 %.
			# Only fd 3 goes to the loop. stdout and stderr go to the error file
			# for the error dialog. A line without a newline then cannot join a
			# status record.
			# Not fd 1: with Dpkg::Use-Pty=0, apt closes the status fd for dpkg,
			# and maintainer scripts that write to stdout fail.
			# ${PIPESTATUS[0]} preserves apt's own exit code, which the outer
			# `... | dialog_gauge` pipeline would otherwise hide behind
			# dialog_gauge's (always-success) status - masking a failed apt run.
			local percent=0 downloaded=0 dl_share=40 status pct text field
			local -a fields
			# update and download-only have no dpkg step.
			[[ "$operation" == update || " ${args[*]} " == *" --download-only "* || " ${args[*]} " == *" -d "* ]] && dl_share=100
			eval "$apt_cmd" 3>&1 1>> "$error_file" 2>&1 | while IFS= read -r line; do
				case "$line" in
					dlstatus:* | pmstatus:*)
						# The package name can hold a colon (libc6:amd64): take the
						# first number after the status name as the percent.
						IFS=: read -ra fields <<< "$line"
						status=${fields[0]} pct="" text=""
						for ((field = 2; field < ${#fields[@]}; field++)); do
							if [[ "${fields[field]}" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
								pct=${fields[field]%%.*}
								text=${line#*:"${fields[field]}":}
								break
							fi
						done
						[[ -n "$pct" ]] || continue
						if [[ "$status" == dlstatus ]]; then
							downloaded=1
							pct=$((pct * dl_share / 100))
						elif [[ $downloaded -eq 1 ]]; then
							pct=$((dl_share + pct * (100 - dl_share) / 100))
						fi
						# Never go back: apt restarts the count for some steps.
						((pct > percent)) && percent=$pct
						printf 'XXX\n%s\n%s\nXXX\n' "$percent" "$text"
						;;
					pmconffile:*)
						# "pmconffile:<file>:<percent>:'<current>' '<new>' ...": dpkg asks
						# about a changed config file. Keep the file name only.
						IFS=: read -ra fields <<< "$line"
						printf 'Config file changed: %s\n' "${fields[1]}" >> "$error_file"
						;;
					pmerror:*)
						# "pmerror:<pkg>:<percent>:<message>": keep the message only.
						IFS=: read -ra fields <<< "$line"
						text=$line
						for ((field = 2; field < ${#fields[@]}; field++)); do
							if [[ "${fields[field]}" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
								text=${line#*:"${fields[field]}":}
								break
							fi
						done
						printf '%s\n' "$text" >> "$error_file"
						printf 'XXX\n%s\n%s\nXXX\n' "$percent" "Error: $text"
						;;
				esac
			done
			local apt_exit_code=${PIPESTATUS[0]}
			echo "$apt_exit_code" > "$rc_file"

			echo "XXX"
			echo "100"
			if [[ $apt_exit_code -eq 0 ]]; then
				echo "$operation complete!"
			else
				echo "$operation failed."
			fi
			echo "XXX"
		) | dialog_gauge "$title" "Processing $operation..." 8 80

		# Recover apt's real exit code (written inside the subshell); the outer
		# pipe makes $? reflect dialog_gauge, not apt. A missing/garbled value
		# (e.g. the dialog was cancelled) counts as a failure.
		exit_code="$(cat "$rc_file" 2>/dev/null)"
		[[ "$exit_code" =~ ^[0-9]+$ ]] || exit_code=1
	fi

	# Show any errors
	if [[ -s "$error_file" ]]; then
		if [[ $exit_code -ne 0 ]]; then
			dialog_msgbox "$title Failed" "$operation failed.\n\n$(cat "$error_file" | tail -20)" 12 60
		elif [[ "$DIALOG" != "read" ]] && grep -qE '^(Err:|E:|W: Some index files failed)' "$error_file"; then
			# apt can exit 0 when some sources fail. The gauge does not show apt
			# output, so show the errors here.
			dialog_msgbox "$title Warning" "$operation completed with errors.\n\n$(grep -E '^(Err:|E:|W:)' "$error_file" | tail -20)" 12 60
		fi
	fi

	rm -f "$error_file" "$rc_file"
	return $exit_code
}

declare -A module_options
module_options+=(
	["pkg_configure,author"]="@dimitry-ishenko"
	["pkg_configure,desc"]="Configure an unconfigured package"
	["pkg_configure,example"]="pkg_configure"
	["pkg_configure,feature"]="pkg_configure"
	["pkg_configure,status"]="Interface"
)

pkg_configure()
{
	_pkg_have_stdin && debconf-apt-progress -- dpkg --configure "$@" || dpkg --configure "$@"
}

module_options+=(
	["pkg_full_upgrade,author"]="@dimitry-ishenko"
	["pkg_full_upgrade,desc"]="Upgrade installed packages (potentially removing some)"
	["pkg_full_upgrade,example"]="pkg_full_upgrade"
	["pkg_full_upgrade,feature"]="pkg_full_upgrade"
	["pkg_full_upgrade,status"]="Interface"
)

pkg_full_upgrade()
{
	apt_operation_progress full-upgrade "$@"
}

module_options+=(
	["pkg_install,author"]="@dimitry-ishenko"
	["pkg_install,desc"]="Install package"
	["pkg_install,example"]="pkg_install neovim"
	["pkg_install,feature"]="pkg_install"
	["pkg_install,status"]="Interface"
)

pkg_install()
{
	# Extract only package names from args (skip apt options). Keep the
	# Recommends switches: they change what apt installs.
	local pkg_names=()
	local dry_opts=()
	local skip_next=false
	for arg in "$@"; do
		if $skip_next; then skip_next=false; continue; fi
		case "$arg" in
			-o) skip_next=true; continue ;;
			# Options that change the plan: the simulation needs them too.
			--install-recommends|--no-install-recommends|--allow-downgrades|--allow-change-held-packages) dry_opts+=("$arg"); continue ;;
			-*) continue ;;
		esac
		pkg_names+=("$arg")
	done

	# Dry-run to capture the list of new packages apt will install
	local dry_run_output
	local dry_rc=0
	# The parser reads the English headings.
	dry_run_output=$(LC_ALL=C apt-get -s -y install "${dry_opts[@]}" "${pkg_names[@]}" 2>&1) || dry_rc=$?
	debug_log "pkg_install: dry-run for ${#pkg_names[@]} packages"
	# An install that records its packages needs the list: no simulation, no install.
	if [[ -n "${PKG_INSTALL_PLAN_FILE:-}" && $dry_rc -ne 0 ]]; then
		echo "Error: apt cannot simulate the install:" >&2
		grep '^E:' <<< "$dry_run_output" | head -n 5 >&2
		return 1
	fi
	# PKG_INSTALL_FAST_APT_CONFIG: the apt configuration without fsync. Only
	# for a recorded plan that upgrades no installed package: a retry
	# reinstalls the recorded packages only.
	if [[ -n "${PKG_INSTALL_FAST_APT_CONFIG:-}" && -n "${PKG_INSTALL_PLAN_FILE:-}" && $dry_rc -eq 0 ]] \
		&& ! grep -q '^Inst [^ ]* \[' <<< "$dry_run_output"; then
		local -x APT_CONFIG="$PKG_INSTALL_FAST_APT_CONFIG"
	fi
	local new_packages=()
	local capture=false
	while IFS= read -r line; do
		if [[ "$line" == "The following NEW packages will be installed:" ]]; then
			capture=true
			debug_log "pkg_install: found: $line"
			continue
		fi
		# Stop capturing when we hit any other section header
		if [[ "$line" == "The following additional packages will be installed:" ]] || \
		[[ "$line" == "The following packages will be upgraded:" ]] || \
		[[ "$line" == "The following packages will be REMOVED:" ]]; then
			capture=false
			continue
		fi
		if $capture; then
			if [[ "$line" =~ ^[[:space:]] ]]; then
				new_packages+=($line)
			else
				capture=false
			fi
		fi
	done <<< "$dry_run_output"
	debug_log "pkg_install: apt dry-run reports ${#new_packages[@]} new packages"
	# PKG_INSTALL_PLAN_FILE: list the new packages before the install. A
	# power loss during the install then keeps the list. A failed write
	# keeps the old list.
	local -A plan_before=()
	if [[ -n "${PKG_INSTALL_PLAN_FILE:-}" && -f "$PKG_INSTALL_PLAN_FILE" ]]; then
		local planned
		while read -r planned; do [[ -n "$planned" ]] && plan_before[$planned]=1; done < "$PKG_INSTALL_PLAN_FILE"
	fi
	if [[ -n "${PKG_INSTALL_PLAN_FILE:-}" && ${#new_packages[@]} -gt 0 ]]; then
		local plan_dir plan_prev=""
		plan_dir=$(dirname "$PKG_INSTALL_PLAN_FILE")
		[[ -e "$PKG_INSTALL_PLAN_FILE" ]] && plan_prev="${PKG_INSTALL_PLAN_FILE}.prev"
		if { [[ -z "$plan_prev" ]] || cp -p "$PKG_INSTALL_PLAN_FILE" "$plan_prev"; } \
			&& ( [[ -z "$plan_prev" ]] || cat "$plan_prev" || exit 1; printf '%s\n' "${new_packages[@]}" ) > "${PKG_INSTALL_PLAN_FILE}.tmp" \
			&& sync -f "${PKG_INSTALL_PLAN_FILE}.tmp" && mv "${PKG_INSTALL_PLAN_FILE}.tmp" "$PKG_INSTALL_PLAN_FILE"; then
			if ! sync -f "$plan_dir"; then
				# The old list again: an unsynced list authorizes no purge.
				if [[ -n "$plan_prev" ]]; then
					mv "$plan_prev" "$PKG_INSTALL_PLAN_FILE" || echo "Error: ${PKG_INSTALL_PLAN_FILE} is not confirmed" >&2
				else
					rm -f "$PKG_INSTALL_PLAN_FILE"
				fi
				echo "Error: cannot write ${PKG_INSTALL_PLAN_FILE}" >&2
				return 1
			fi
			rm -f "$plan_prev"
		else
			rm -f "${PKG_INSTALL_PLAN_FILE}.tmp" "$plan_prev"
			echo "Error: cannot write ${PKG_INSTALL_PLAN_FILE}" >&2
			return 1
		fi
	fi

	local exit_code
	apt_operation_progress install "$@"
	exit_code=$?

	if [[ $exit_code == 100 ]]; then
		DEBIAN_FRONTEND=noninteractive dpkg --configure -a
		apt_operation_progress install "$@"
		exit_code=$?
	fi

	# A failed install: the plan drops the packages that dpkg did not touch.
	# dpkg-query exits 1 for unknown packages; a higher status is a failure,
	# and the plan stays.
	local status_out status_rc=0
	if [[ $exit_code -ne 0 && -n "${PKG_INSTALL_PLAN_FILE:-}" && ${#new_packages[@]} -gt 0 ]]; then
		status_out=$(dpkg-query -W -f='${db:Status-Status} ${Package}\n' "${new_packages[@]}" 2> /dev/null) || status_rc=$?
	fi
	if [[ $exit_code -ne 0 && -n "${PKG_INSTALL_PLAN_FILE:-}" && ${#new_packages[@]} -gt 0 && $status_rc -le 1 ]]; then
		local -A touched=()
		local p untouched=()
		while read -r p; do [[ -n "$p" ]] && touched[$p]=1; done < <(awk '$1 != "not-installed" && $1 != "config-files" && $2 != "" { print $2 }' <<< "$status_out")
		# The records from before this install stay.
		for p in "${new_packages[@]}"; do
			[[ -n "${touched[$p]:-}" || -n "${plan_before[$p]:-}" ]] || untouched+=("$p")
		done
		if [[ ${#untouched[@]} -gt 0 ]]; then
			if ! printf '%s\n' "${untouched[@]}" | awk 'NR == FNR { drop[$1] = 1; next } !($1 in drop)' - "$PKG_INSTALL_PLAN_FILE" \
				> "${PKG_INSTALL_PLAN_FILE}.tmp" || ! mv "${PKG_INSTALL_PLAN_FILE}.tmp" "$PKG_INSTALL_PLAN_FILE"; then
				rm -f "${PKG_INSTALL_PLAN_FILE}.tmp"
				echo "Error: ${PKG_INSTALL_PLAN_FILE} still lists packages that apt did not install: ${untouched[*]}" >&2
			fi
		fi
	fi

	# Track newly installed packages
	if [[ $exit_code -eq 0 ]]; then
		ACTUALLY_INSTALLED+=("${new_packages[@]}")
		debug_log "pkg_install: ACTUALLY_INSTALLED now has ${#ACTUALLY_INSTALLED[@]} entries"
	fi

	return $exit_code
}

module_options+=(
	["pkg_installed,author"]="@dimitry-ishenko"
	["pkg_installed,desc"]="Check if package is installed"
	["pkg_installed,example"]="pkg_installed mc"
	["pkg_installed,feature"]="pkg_installed"
	["pkg_installed,status"]="Interface"
)

pkg_installed()
{
	local status=$(dpkg -s "$1" 2>/dev/null | sed -n "s/Status: //p")
	! [[ -z "$status" || "$status" = *deinstall* || "$status" = *not-installed* ]]
}

module_options+=(
	["pkg_clean,author"]="@igorpecovnik"
	["pkg_clean,desc"]="Clear apt's downloaded .deb cache (apt-get clean)"
	["pkg_clean,example"]="pkg_clean"
	["pkg_clean,feature"]="pkg_clean"
	["pkg_clean,status"]="Interface"
)

pkg_clean()
{
	apt_operation_progress clean "$@"
}

module_options+=(
	["pkg_remove,author"]="@dimitry-ishenko"
	["pkg_remove,desc"]="Remove package"
	["pkg_remove,example"]="pkg_remove nmap"
	["pkg_remove,feature"]="pkg_remove"
	["pkg_remove,status"]="Interface"
)

pkg_remove()
{
	local exit_code
	# `purge`, not `autopurge`: autopurge also cascade-removes every OTHER
	# package apt currently considers "automatically installed and now
	# unneeded", not just the package(s) named here. On a system where those
	# marks are wrong (e.g. an OMV-modified image, see #712) removing a single
	# named package - such as unattended-upgrades - can take out base-system
	# packages with it. `purge` only ever touches the exact package(s) passed
	# in. Same reasoning module_desktops.sh and module_armbian_firmware.sh
	# already apply by hand-rolling apt-get purge instead of calling this.
	apt_operation_progress purge "$@"
	exit_code=$?

	if [[ $exit_code == 100 ]]; then
		DEBIAN_FRONTEND=noninteractive dpkg --configure -a
		apt_operation_progress purge "$@"
		exit_code=$?
	fi

	return $exit_code
}

module_options+=(
	["pkg_update,author"]="@dimitry-ishenko"
	["pkg_update,desc"]="Update package repository"
	["pkg_update,example"]="pkg_update"
	["pkg_update,feature"]="pkg_update"
	["pkg_update,status"]="Interface"
)

pkg_update()
{
	apt_operation_progress update
}

module_options+=(
	["pkg_upgrade,author"]="@dimitry-ishenko"
	["pkg_upgrade,desc"]="Upgrade installed packages"
	["pkg_upgrade,example"]="pkg_upgrade"
	["pkg_upgrade,feature"]="pkg_upgrade"
	["pkg_upgrade,status"]="Interface"
)

pkg_upgrade()
{
	apt_operation_progress upgrade "$@"
}

module_options+=(
	["pkg_fix,author"]="@igorpecovnik"
	["pkg_fix,desc"]="Fix dependency issues"
	["pkg_fix,example"]="pkg_fix"
	["pkg_fix,feature"]="pkg_fix"
	["pkg_fix,status"]="Interface"
)

pkg_fix()
{
	apt_operation_progress fix-broken "$@"
}
