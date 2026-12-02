module_options+=(
	["module_ssh_root_login,author"]="@SkillDMonkey"
	["module_ssh_root_login,feature"]="module_ssh_root_login"
	["module_ssh_root_login,desc"]="Root login over SSH, as sshd applies it"
	["module_ssh_root_login,example"]="disable enable allowed password help"
	["module_ssh_root_login,status"]="Active"
	["module_ssh_root_login,group"]="System"
	["module_ssh_root_login,help_disable"]="PermitRootLogin no"
	["module_ssh_root_login,help_enable"]="PermitRootLogin yes"
	["module_ssh_root_login,help_allowed"]="Exit 0 when root can log in over SSH in any way"
	["module_ssh_root_login,help_password"]="Exit 0 when root can log in over SSH with a password"
)
#
# Root login over SSH. The state is the value that sshd applies to root (sshd -T).
# A change goes to 01-armbian-root-ssh.conf, the file that armbian-firstlogin writes.
# sshd reads sshd_config.d before sshd_config, and the first value wins.
#
function module_ssh_root_login() {
	local title="SSH root login"
	local dropin="/etc/ssh/sshd_config.d/01-armbian-root-ssh.conf"
	local commands
	IFS=' ' read -r -a commands <<< "${module_options["module_ssh_root_login,example"]}"

	# The value for root from this host and, over SSH, from the client's address (a Match
	# Address block can open root to the LAN only): one line per address.
	_ssh_root_login_values() {
		local addr
		for addr in 127.0.0.1 ${SSH_CONNECTION:+"${SSH_CONNECTION%% *}"}; do
			sshd -T -C "user=root,host=localhost,addr=${addr}" 2> /dev/null | awk '$1 == "permitrootlogin" {print $2}'
		done
	}

	# The menu state: the most permissive value. Without a usable sshd -T: the OpenSSH default.
	_ssh_root_login_value() {
		local v value="" rank best=-1
		while read -r v; do
			case "${v}" in
				yes) rank=3 ;; prohibit-password | without-password) rank=2 ;; forced-commands-only) rank=1 ;; no) rank=0 ;; *) continue ;;
			esac
			((rank > best)) && best=${rank} && value=${v}
		done < <(_ssh_root_login_values)
		echo "${value:-prohibit-password}"
	}

	# Write through a temporary file: a failed write keeps the previous file.
	# sshd reads only *.conf from sshd_config.d.
	_ssh_root_login_write() {
		mkdir -p "${dropin%/*}" && printf '%s\n' "$1" > "${dropin}.tmp" && mv -f "${dropin}.tmp" "${dropin}" ||
			{ rm -f "${dropin}.tmp"; return 1; }
	}

	_ssh_root_login_set() {
		local value="$1" backup="" v
		# An exact copy of the previous file for the rollback.
		if [[ -e "${dropin}" ]]; then
			backup="${dropin}.bak"
			cp -p "${dropin}" "${backup}" || { rm -f "${backup}"; return 1; }
		fi
		_ssh_root_login_write "# Written by armbian-config or armbian-firstlogin. Read before sshd_config: this value wins.
PermitRootLogin ${value}" || { rm -f "${backup}"; return 1; }
		# sshd must accept the configuration. Else the previous state comes back.
		if ! sshd -t; then
			if [[ -n "${backup}" ]]; then mv -f "${backup}" "${dropin}"; else rm -f "${dropin}"; fi
			echo "Error: sshd does not accept the configuration, nothing changed"
			return 1
		fi
		rm -f "${backup}"
		# srv_restart hides the result. Inside a container there is no restart.
		if _srv_system_running && ! systemctl restart ssh; then
			echo "Error: the SSH service did not restart"
			return 1
		fi
		# Another setting can still win: a Match block, a drop-in read before this file,
		# or no Include of sshd_config.d. Each address must have the new value.
		while read -r v; do
			[[ "${v}" == "${value}" ]] && continue
			echo "Error: PermitRootLogin for root is \"${v}\": another sshd setting wins"
			return 1
		done < <(_ssh_root_login_values)
	}

	case "$1" in
		"${commands[0]}") _ssh_root_login_set no ;;
		"${commands[1]}") _ssh_root_login_set yes ;;
		"${commands[2]}") [[ "$(_ssh_root_login_value)" != no ]] ;;
		"${commands[3]}") [[ "$(_ssh_root_login_value)" == yes ]] ;;
		*) show_module_help "module_ssh_root_login" "$title" "" "native" ;;
	esac
}
