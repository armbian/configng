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
# Root login over SSH. The state is the value sshd applies to root (sshd -T), not a line
# of sshd_config: a drop-in in sshd_config.d is read first and its value wins, for example
# 01-armbian-root-ssh.conf written by armbian-firstlogin or 50-cloud-init.conf. The change
# goes to the same 01-armbian-root-ssh.conf; without the Include of sshd_config.d, to
# sshd_config as before.
#
function module_ssh_root_login() {
	local title="SSH root login"
	local config="${SDCARD}/etc/ssh/sshd_config"
	local dropin="${SDCARD}/etc/ssh/sshd_config.d/01-armbian-root-ssh.conf"
	local commands
	IFS=' ' read -r -a commands <<< "${module_options["module_ssh_root_login,example"]}"

	# The value for root from this host and, over SSH, from the client's address too (a
	# Match Address block can open the LAN only): the more permissive of the two. Without
	# sshd -T (no sshd, no host keys), the global line of sshd_config.
	_ssh_root_login_value() {
		local value="" addr v rank best=-1
		for addr in 127.0.0.1 ${SSH_CONNECTION:+"${SSH_CONNECTION%% *}"}; do
			v=$(sshd -T -C "user=root,host=localhost,addr=${addr}" 2> /dev/null | awk '$1 == "permitrootlogin" {print $2}')
			case "${v}" in
				yes) rank=3 ;; prohibit-password | without-password) rank=2 ;; forced-commands-only) rank=1 ;; no) rank=0 ;; *) continue ;;
			esac
			((rank > best)) && best=${rank} && value=${v}
		done
		[[ -n "${value}" ]] || value=$(sed -n '0,/^[[:blank:]]*Match[[:blank:]]/Ip' "${config}" 2> /dev/null |
			awk 'tolower($1) == "permitrootlogin" {print $2; exit}')
		echo "${value:-prohibit-password}"
	}

	_ssh_root_login_set() {
		local value="$1" target backup
		if grep -qE '^[[:blank:]]*Include[[:blank:]]+/etc/ssh/sshd_config\.d/' "${config}" 2> /dev/null; then
			target="${dropin}"
		else
			target="${config}"
		fi
		backup=$(mktemp) || return 1
		[[ -e "${target}" ]] && cp -p "${target}" "${backup}"
		if [[ "${target}" == "${dropin}" ]]; then
			printf '# Written by armbian-config (or armbian-firstlogin). Read before sshd_config: this value wins.\nPermitRootLogin %s\n' "${value}" > "${target}"
		elif grep -qE '^#?PermitRootLogin ' "${target}"; then
			sed -i "0,/^#\?PermitRootLogin .*/s//PermitRootLogin ${value}/" "${target}"
		else
			echo "PermitRootLogin ${value}" >> "${target}"
		fi
		# A configuration that sshd refuses must not stop SSH: put the old file back.
		if command -v sshd > /dev/null && ! sshd -t; then
			if [[ -s "${backup}" ]]; then cp -p "${backup}" "${target}"; else rm -f "${target}"; fi
			rm -f "${backup}"
			echo "Error: sshd does not accept the configuration, nothing changed"
			return 1
		fi
		rm -f "${backup}"
		srv_restart ssh
		local now
		now=$(_ssh_root_login_value)
		[[ "${now}" == "${value}" ]] || echo "Warning: PermitRootLogin for root is \"${now}\": another sshd setting wins"
	}

	case "$1" in
		"${commands[0]}") _ssh_root_login_set no ;;
		"${commands[1]}") _ssh_root_login_set yes ;;
		"${commands[2]}") [[ "$(_ssh_root_login_value)" != no ]] ;;
		"${commands[3]}") [[ "$(_ssh_root_login_value)" == yes ]] ;;
		"${commands[4]}") show_module_help "module_ssh_root_login" "$title" "" "native" ;;
		*) show_module_help "module_ssh_root_login" "$title" "" "native" ;;
	esac
}
