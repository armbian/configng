module_options+=(
	["module_haos,author"]="@armbian"
	["module_haos,maintainer"]="@igorpecovnik"
	["module_haos,feature"]="module_haos"
	["module_haos,example"]="install remove purge status help"
	["module_haos,desc"]="Install HA supervised container"
	["module_haos,status"]="Active"
	["module_haos,doc_link"]="https://github.com/home-assistant/supervised-installer"
	["module_haos,group"]="HomeAutomation"
	["module_haos,port"]="8123"
	["module_haos,arch"]="x86-64 arm64 armhf"
)
#
# Install haos supervised
#
function module_haos() {

	local title="haos"
	local condition=$(which "$title" 2>/dev/null)

	# Ensure Docker is available for commands that need it (install, remove, purge)
	if [[ "$1" != "status" && "$1" != "help" ]]; then
		if ! module_docker status >/dev/null 2>&1; then
			module_docker install
		fi
	fi

	local container=$(docker container ls -a --filter "name=home-assistant" --format '{{.ID}}' 2>/dev/null) || echo ""
	local image=$(docker image ls -a --format '{{.Repository}} {{.ID}}' 2>/dev/null | grep 'home-assistant' | awk '{print $2}') || echo ""

	local commands
	IFS=' ' read -r -a commands <<< "${module_options["module_haos,example"]}"

	HAOS_BASE="${SOFTWARE_FOLDER}/haos"

	case "$1" in
		"${commands[0]}")
			if ! module_docker status >/dev/null 2>&1; then
				module_docker install
			fi
			[[ -d "$HAOS_BASE" ]] || mkdir -p "$HAOS_BASE" || { echo "Couldn't create storage directory: $HAOS_BASE"; exit 1; }

			# we host packages at our repository and version for both is determined:
			# https://github.com/armbian/os/blob/main/external/haos-agent.conf
			# https://github.com/armbian/os/blob/main/external/haos-supervised-installer.conf

			pkg_install --download-only homeassistant-supervised os-agent

			# determine machine type
			case "${ARCH}" in
				arm | armhf) MACHINE="tinker";;
				x86_64) MACHINE="generic-x86-64";;
				arm64) MACHINE="odroid-n2";;
				*) exit 1;;
			esac

			# this we can't put behind wrapper
			DATA_SHARE="$HAOS_BASE" MACHINE="${MACHINE}" pkg_install homeassistant-supervised os-agent

			# Supervisor reads host internet state from NetworkManager. With the networkd
			# renderer, NetworkManager reports no connectivity and Supervisor blocks restores and updates.
			local yaml renderer_changed="no"
			for yaml in /etc/netplan/*.yaml; do
				[[ -f "$yaml" ]] && grep -qE '^[[:space:]]*renderer:[[:space:]]*networkd[[:space:]]*$' "$yaml" || continue
				sed -i -E 's/^([[:space:]]*renderer:[[:space:]]*)networkd[[:space:]]*$/\1NetworkManager/' "$yaml"
				renderer_changed="yes"
			done
			if [[ "$renderer_changed" == "yes" ]]; then
				echo "Switching network management to NetworkManager. The connection can drop for a moment."
				netplan apply
			fi

			# workarounding supervisor loosing healthy state https://github.com/home-assistant/supervisor/issues/4381
			cat <<- SUPERVISOR_FIX > "/usr/local/bin/supervisor_fix.sh"
			#!/bin/bash
			while true; do
			if ha supervisor info 2>&1 | grep -q "healthy: false"; then
				echo "Unhealthy detected, restarting" | systemd-cat -t $(basename "$0") -p debug
				systemctl restart hassio-supervisor
				sleep 600
			else
				sleep 5
			fi
			done
			SUPERVISOR_FIX

			# add executable bit
			chmod +x "/usr/local/bin/supervisor_fix.sh"

			# generate service file to run this script
			cat <<- SUPERVISOR_FIX_SERVICE > "/etc/systemd/system/supervisor-fix.service"
			[Unit]
			Description=Supervisor Unhealthy Fix

			[Service]
			StandardOutput=null
			StandardError=null
			ExecStart=/usr/local/bin/supervisor_fix.sh

			[Install]
			WantedBy=multi-user.target
			SUPERVISOR_FIX_SERVICE

			# Armbian kernels run AppArmor by default. Older kernels build it but
			# run another LSM: turn AppArmor on at boot, then reboot. Keep the
			# args when this boot runs AppArmor only because of them.
			local apparmor_enabled apparmor_reboot=""
			apparmor_enabled=$(cat /sys/module/apparmor/parameters/enabled 2> /dev/null)
			if [[ "$apparmor_enabled" != "Y" ]] || grep -qw 'security=apparmor' /proc/cmdline; then
				if [[ -f /boot/firmware/cmdline.txt ]]; then
					# Raspberry Pi
					grep -q 'apparmor=1 security=apparmor' /boot/firmware/cmdline.txt ||
						sed -i '/./ s/$/ apparmor=1 security=apparmor/' /boot/firmware/cmdline.txt
				elif [[ -f /boot/armbianEnv.txt ]]; then
					# U-Boot uses only the last extraargs line: check and extend that one.
					local last
					last=$(grep -n '^extraargs=' /boot/armbianEnv.txt | tail -n 1 | cut -d: -f1)
					if [[ -z "$last" ]]; then
						echo "extraargs=apparmor=1 security=apparmor" >> /boot/armbianEnv.txt
					elif ! sed -n "${last}p" /boot/armbianEnv.txt | grep -q 'apparmor=1 security=apparmor'; then
						sed -i "${last} s/\$/ apparmor=1 security=apparmor/" /boot/armbianEnv.txt
					fi
				fi
				[[ "$apparmor_enabled" != "Y" ]] && apparmor_reboot=yes
			fi
			sleep 5

			if [[ -t 1 ]]; then
				# We have a terminal, use dialog
				for s in {1..30}; do
					for i in {0..100..10}; do
						echo "$i"
						sleep 1
					done
					if curl -sf http://localhost:${module_options["module_haos,port"]}/ > /dev/null; then
						break
					fi
				done | dialog_gauge "Home Assistant Supervised" "Preparing Home Assistant Supervised\n\nPlease wait! (can take a few minutes)"
			else
				# No terminal, fallback to echoing progress
				echo "Waiting for Home Assistant Supervised to become available..."
				for s in {1..30}; do
					sleep 10
					if curl -sf http://localhost:${module_options["module_haos,port"]}/ > /dev/null; then
						echo "✅ Home Assistant Supervised is responding."
						break
					fi
				done
			fi

			# enable service
			srv_enable supervisor-fix
			srv_start supervisor-fix

			# reboot related to apparmor install
			if [[ -t 1 && -n "$apparmor_reboot" ]]; then
				if dialog_yesno "Reboot required" "A reboot is required to enable AppArmor. Shall we reboot now?" "Reboot" "Cancel" 7 68; then
					srv_power reboot
				fi
			fi

		;;
		"${commands[1]}")
			# disable service
			srv_disable supervisor-fix
			srv_stop supervisor-fix
			pkg_remove homeassistant-supervised os-agent
			echo "Removing Home Assistant containers."
			echo "Please wait, this may take a few minutes..."
			if [[ "${container}" ]]; then
				echo "Removing containers: $container"
				echo "${container}" | xargs docker stop 2>&1
				echo "${container}" | xargs docker container rm 2>&1
			fi
			if [[ "${image}" ]]; then
				echo "${image}" | xargs docker image rm 2>&1
			fi
			rm -f /usr/local/bin/supervisor_fix.sh
			rm -f /etc/systemd/system/supervisor-fix.service
			if [[ -f /boot/armbianEnv.txt ]]; then
				sed -i -E '/^extraargs=/ s/ ?apparmor=1 security=apparmor//g; /^extraargs=$/d' /boot/armbianEnv.txt
			fi
			# Raspberry Pi
			if [[ -f /boot/firmware/cmdline.txt ]]; then
				sed -i 's/ apparmor=1 security=apparmor//g' /boot/firmware/cmdline.txt
			fi
			srv_daemon_reload
		;;
		"${commands[2]}")
			${module_options["module_haos,feature"]} ${commands[1]}
			if [[ -n "${HAOS_BASE}" && "${HAOS_BASE}" != "/" ]]; then
				rm -rf "${HAOS_BASE}"
			fi
		;;
		"${commands[3]}")
			if [[ "${container}" && "${image}" ]]; then
				return 0
			else
				return 1
			fi
		;;
		"${commands[4]}")
			echo -e "\nUsage: ${module_options["module_haos,feature"]} <command>"
			echo -e "Commands:  ${module_options["module_haos,example"]}"
			echo "Available commands:"
			echo -e "\tinstall\t- Install $title."
			echo -e "\tstatus\t- Installation status $title."
			echo -e "\tremove\t- Remove $title."
			echo -e "\tpurge\t- Purge $title."
			echo
		;;
		*)
		${module_options["module_haos,feature"]} ${commands[4]}
		;;
	esac
}
