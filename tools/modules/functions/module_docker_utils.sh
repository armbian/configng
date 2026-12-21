#
# Armbian Docker utilities
#

#
# Warn when Docker's storage is on an overlay filesystem
# Usage: docker_check_overlay_root
# Returns: 0 if ok, 1 if the storage is on overlay (after warning)
#
# With overlayroot enabled the root fs is overlay, so Docker's storage lives on
# overlay too. The overlay drivers cannot stack overlay-on-overlay, and
# containers fail to start with a cryptic "overlay ... invalid argument".
# Catch it early with a clear, actionable message instead.
#
docker_check_overlay_root() {
	local driver path fstype msg
	# The paths below are on the daemon's host. With a mounted docker.sock
	# (CI, containers) the daemon runs elsewhere, so the local fs says nothing.
	pgrep -x dockerd >/dev/null 2>&1 || return 0
	driver=$(docker info --format '{{.Driver}}' 2>/dev/null)

	case "${driver:-overlay2}" in
		# classic graph driver: layers live under Docker's data-root
		overlay2)
			path=$(docker info --format '{{.DockerRootDir}}' 2>/dev/null)
			[[ -n "$path" ]] || path="/var/lib/docker"
			;;
		# containerd image store (default on fresh Docker 29): snapshots live
		# under containerd's root, which Docker's data-root does not move
		overlayfs)
			# dockerd without --containerd runs its own containerd, socket under
			# its exec-root, and keeps that containerd's data under data-root
			if [[ "$(docker info --format '{{.Containerd.Address}}' 2>/dev/null)" == */docker/containerd/* ]]; then
				path=$(docker info --format '{{.DockerRootDir}}' 2>/dev/null)
				path="${path:-/var/lib/docker}/containerd/daemon"
			else
				path=$(containerd config dump 2>/dev/null | sed -nE "s/^root = [\"'](.*)[\"']$/\1/p")
				[[ -n "$path" ]] || path="/var/lib/containerd"
			fi
			;;
		# vfs, fuse-overlayfs, btrfs, zfs ... work on any backing filesystem
		*) return 0 ;;
	esac

	[[ -e "$path" ]] || path=$(dirname "$path")
	fstype=$(findmnt -no FSTYPE -T "$path" 2>/dev/null) || fstype=$(stat -f -c %T "$path" 2>/dev/null)
	if [[ "$fstype" == overlay* ]]; then
		msg="Docker storage ($path) is on an overlay filesystem, likely because overlayroot is enabled.\n\nThe overlay storage driver cannot stack on overlay, so containers fail to start (\"overlay ... invalid argument\").\n\nFix: disable overlayroot, or move the storage to a non-overlay partition: Docker's data-root (/etc/docker/daemon.json \"data-root\") for overlay2, containerd's root (/etc/containerd/config.toml \"root\") for the containerd image store."
		# dialog alone is invisible to --api / non-TTY callers
		echo -e "$msg" >&2
		dialog_msgbox "Docker storage" "$msg" 16 72
		return 1
	fi
	return 0
}

#
# Ensure Docker is available
# Usage: docker_ensure_docker
# Returns: 0 if Docker is available, exits if it fails to install
#
docker_ensure_docker() {
	if ! module_docker status >/dev/null 2>&1; then
		module_docker install
		# Wait for Docker daemon to be ready after installation
		local max_wait=30
		local wait_count=0
		while [[ $wait_count -lt $max_wait ]]; do
			if docker info >/dev/null 2>&1; then
				return 0
			fi
			sleep 1
			((wait_count++))
		done
		dialog_msgbox "Error" "Docker installation failed or timed out.\n\nDocker daemon is not responding.\nPlease install Docker manually and try again." 10 60
		return 1
	fi
	return 0
}

#
# Get container ID by name
# Usage: docker_get_container_id <container_name>
# Outputs: Container ID or empty string if not found
#
docker_get_container_id() {
	local container_name="$1"
	docker container ls -a --filter "name=^${container_name}$" --format '{{.ID}}' 2>/dev/null || echo ""
}

#
# Get image reference by image pattern
# Usage: docker_get_image_ref <image_pattern>
# Outputs: Image reference (repo:tag) or empty string if not found
#
docker_get_image_ref() {
	local image_pattern="$1"
	docker image ls -a --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep "$image_pattern" | head -1 || echo ""
}

#
# Check if container and image are installed
# Usage: docker_is_installed <container_name> <image_pattern>
# Returns: 0 if both container and image exist, 1 otherwise
#
docker_is_installed() {
	local container_name="$1"
	local image_pattern="$2"
	local container=$(docker_get_container_id "$container_name")
	local image=$(docker_get_image_ref "$image_pattern")
	[[ "${container}" && "${image}" ]] && return 0 || return 1
}

#
# Manage base directory with error handling
# Usage: docker_manage_base_dir <create|remove> <base_dir>
# Returns: 0 on success, 1 on failure
#
docker_manage_base_dir() {
	local mode="$1"
	local base_dir="$2"

	docker_ensure_docker

	case "$mode" in
		create)
			if [[ ! -d "$base_dir" ]]; then
				if ! mkdir -p "$base_dir"; then
					dialog_msgbox "Error" "Failed to create directory:\n$base_dir" 8 50
					return 1
				fi
				# Set ownership to the Docker user
				chown -R "${DOCKER_USERUID}:${DOCKER_GROUPUID}" "$base_dir"
			fi
			;;
		remove)
			if [[ -n "$base_dir" && -d "$base_dir" && "$base_dir" != "/" ]]; then
				rm -rf "$base_dir"
			fi
			;;
		*)
			dialog_msgbox "Error" "Invalid mode: $mode\nUse 'create' or 'remove'" 8 50
			return 1
			;;
	esac

	return 0
}

#
# Backward compatibility wrapper
# Deprecated: Use docker_manage_base_dir instead
#
docker_create_base_dir() {
	docker_manage_base_dir create "$1"
}

#
# Parse module commands array
# Usage: docker_parse_commands <module_prefix>
# Outputs: Array reference to commands
#
docker_parse_commands() {
	local module_prefix="$1"
	local commands_var="${module_prefix},example"
	IFS=' ' read -r -a commands <<< "${module_options["$commands_var"]}"
	echo "${commands[@]}"
}

#
# Docker operation with progress display
# Supports: pull, rm (container), rmi (image), run (container)
#
# Usage:
#   docker_operation_progress pull <image_name>
#   docker_operation_progress rm <container_name>
#   docker_operation_progress rmi <image_name>
#   docker_operation_progress run <container_name> [docker_run_args...]
#
# Example for run:
#   docker_operation_progress run mycontainer --name mycontainer -d -p 80:80 nginx
#
docker_operation_progress() {
	local operation="$1"
	local target="$2"
	# No /v1.XX/ prefix on the Docker API URL below: the daemon
	# serves versions between MinAPIVersion and APIVersion, and any
	# hardcoded value ages out of that window. Docker 29.x already
	# has MinAPIVersion 1.44, so a pin at v1.41 returns HTTP 400
	# outright. Omitting the prefix makes the daemon pick its own
	# latest, which is backward-compatible for the endpoints we use.
	local socket_path="/var/run/docker.sock"

	# Ensure Docker is available
	docker_ensure_docker || return 1

	# Argument validation
	if [[ -z "$operation" || -z "$target" ]]; then
		dialog_msgbox "Usage Error" "Usage: docker_operation_progress <pull|rm|rmi> <target>\n\n  pull <image>   - Pull Docker image\n  rm <container> - Remove container\n  rmi <image>    - Remove image" 12 60
		return 1
	fi

	# Validate operation type
	case "$operation" in
		pull|rm|rmi|run)
			;;
		*)
			dialog_msgbox "Error" "Invalid operation: $operation\n\nValid operations: pull, rm, rmi, run" 10 50
			return 1
			;;
	esac

	# Containers can't be unpacked or started on overlay storage (overlayroot);
	# rm and rmi still work there, so cleanup stays possible
	if [[ "$operation" == "pull" || "$operation" == "run" ]]; then
		docker_check_overlay_root || return 1
	fi

	# Check for socket access
	if [[ ! -r "$socket_path" || ! -w "$socket_path" ]]; then
		dialog_msgbox "Permission Error" "Cannot access Docker socket at $socket_path\n\nYou may need to be in the 'docker' group or run with sudo." 12 60
		return 1
	fi

	# Check if docker is running
	if ! docker info &> /dev/null; then
		dialog_msgbox "Docker Error" "Docker daemon is not running.\nPlease start Docker and try again." 10 60
		return 1
	fi

	local exit_code
	local error_file=$(mktemp)
	# rc_file threads the true exit status of the subshell past the
	# `... | dialog_gauge ...` pipe. Without it, `exit_code=$?` only
	# captures dialog_gauge's rc (almost always 0), so every docker
	# run/rm/rmi/pull failure bubbled up as success — the caller
	# (e.g. module_owncloud install) then reported success for a
	# container that never started, and the test suite's downstream
	# `status` step was the first to notice. Each branch writes 0
	# on success / 1 on failure to rc_file; the post-pipe check
	# reads it and surfaces the real result.
	local rc_file=$(mktemp)
	echo 0 > "$rc_file"
	local title="Docker $operation"

	# surface_failure <friendly-title>
	# Unified failure handler: emits the captured stderr to the
	# *real* stderr (so --api / CI consumers see the docker error)
	# AND shows a TUI msgbox (for interactive sessions). Without the
	# echo-to-stderr, dialog_msgbox alone hides the error from any
	# non-TTY caller, since msgbox writes to the dialog tool's FD
	# and --api mode has no one to read it.
	surface_failure() {
		local heading="$1"
		local body="$2"
		local error_output=""
		[[ -s "$error_file" ]] && error_output=$(<"$error_file")
		echo "${heading}: ${target}" >&2
		[[ -n "$error_output" ]] && printf '%s\n' "$error_output" >&2
		dialog_msgbox "$heading" "${body}: $target\n\n${error_output}" 14 60
	}

	case "$operation" in
		pull)
			# Ensure Docker is installed
			docker_ensure_docker || { rm -f "$error_file" "$rc_file"; return 1; }

			# Check if image already exists
			local existing_image
			existing_image=$(docker image ls --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep "^${target}$" | head -1)

			if [[ -n "$existing_image" ]]; then
				# Image already exists, skip pull
				rm -f "$error_file" "$rc_file"
				return 0
			fi

			# Pull image with progress via Docker API. raw_response_file
			# keeps the stream for the error check after the pull.
			local raw_response_file=$(mktemp)

			# Split `repo:tag` into separate `fromImage` + `tag` query
			# params. Modern dockerd returns HTTP 400 when fromImage
			# carries the tag inline — `docker pull owncloud/server:
			# 10.16.1` works from the CLI but the same request shaped
			# as `POST /images/create?fromImage=owncloud/server:
			# 10.16.1` is rejected. The canonical API form passes
			# image and tag as separate query params. Split on the
			# LAST `:` so a registry:port prefix
			# (registry.example.com:5000/repo:tag) stays in fromImage
			# and only the tag goes to `tag=`. Default missing tag
			# to `latest` to match docker CLI behavior.
			local pull_image pull_tag
			if [[ "$target" == *:* ]]; then
				pull_image="${target%:*}"
				pull_tag="${target##*:}"
			else
				pull_image="$target"
				pull_tag="latest"
			fi

			(
				echo "XXX"
				echo "0"
				echo "Pulling: $target"
				echo "XXX"

				# Stream the API answer into jq while the pull runs. Saving
				# it first and parsing it later kept the gauge at 0 % until
				# the pull ended. An HTTP error passes its {"message": ...}
				# body, and the check after the pull finds it. -q: ignore
				# ~/.curlrc.
				#
				# The gauge shows the whole image. Each layer has the same
				# share: download 80 % and extraction 20 % of it. Layers
				# report their size only when they start to download, so a
				# share by size jumps when the first small layer completes.
				# "Already exists" layers count for nothing. The value never
				# goes back.
				curl -q --silent --show-error --no-buffer \
					--unix-socket "$socket_path" \
					-X POST "http://localhost/images/create?fromImage=${pull_image}&tag=${pull_tag}" \
					2> "$error_file" \
				| tee "$raw_response_file" 2>> "$error_file" \
				| jq -nr --unbuffered --arg target "$target" '
					def layer_pct:
						[.layers[]] as $l
						| if ($l | length) > 0 then ($l | add) / ($l | length) * 100 | floor else 0 end;
					foreach (inputs | objects) as $e (
						{layers: {}, pct: 0};
						($e.id // "") as $id
						| ($e.status // "") as $st
						| ($e.progressDetail.current // 0) as $cur
						| ($e.progressDetail.total // 0) as $tot
						| if $id == "" or ($st | test("^(Pulling from|Digest|Status)")) then .
						elif $st == "Already exists" then del(.layers[$id])
						elif $st == "Pulling fs layer" or $st == "Waiting" then .layers[$id] = (.layers[$id] // 0)
						elif $st == "Downloading" and $tot > 0 then .layers[$id] = 0.8 * ([$cur / $tot, 1] | min)
						elif $st == "Verifying Checksum" or $st == "Download complete" then .layers[$id] = 0.8
						elif $st == "Extracting" and $tot > 0 then .layers[$id] = 0.8 + 0.2 * ([$cur / $tot, 1] | min)
						elif $st == "Pull complete" then .layers[$id] = 1
						else . end
						| ([.pct, ([layer_pct, 99] | min)] | max) as $p
						| .pct = $p;
						if ($e.error // $e.message) then
							"XXX\n\(.pct)\nError: \($e.error // $e.message)\nXXX"
						elif ($e.id // "") != "" and ($e.status // "" | test("^(Pulling from|Digest|Status)") | not) then
							"XXX\n\(.pct)\nLayer \($e.id[0:12]): \($e.status // "")\nXXX"
						else
							"XXX\n\(.pct)\n\($e.status // "Pulling: \($target)")\nXXX"
						end
					)
				' 2>> "$error_file"
				local -a rc=("${PIPESTATUS[@]}")

				# Errors in the stream: an HTTP error body ({"message"}) or
				# a failed layer ({"error"}). Other stderr text is shown
				# with a failure, but does not cause one.
				local api_errors
				api_errors=$(jq -r 'objects | select(.error or .message) | (.error // .message)' \
					"$raw_response_file" 2> /dev/null)
				[[ -n "$api_errors" ]] && echo "$api_errors" >> "$error_file"
				if [[ ${rc[0]} -ne 0 || ${rc[1]} -ne 0 || ${rc[2]} -ne 0 || -n "$api_errors" || ! -s "$raw_response_file" ]]; then
					[[ ${rc[0]} -ne 0 ]] && echo "curl exit code ${rc[0]}" >> "$error_file"
					[[ ${rc[1]} -ne 0 ]] && echo "failed to save Docker API response" >> "$error_file"
					[[ ${rc[2]} -ne 0 ]] && echo "failed to parse Docker API response" >> "$error_file"
					[[ ! -s "$raw_response_file" ]] && echo "empty Docker API response" >> "$error_file"
					echo "XXX"
					echo "100"
					echo "Pull failed."
					echo "XXX"
					echo 1 > "$rc_file"
					exit 0
				fi

				echo "XXX"
				echo "100"
				echo "Pull complete!"
				echo "XXX"
			) | dialog_gauge "$title" "Pulling: $target" 8 80

			rm -f "$raw_response_file"

			exit_code=$(<"$rc_file")

			# Verify and show result
			if [[ $exit_code -ne 0 ]]; then
				surface_failure "Pull Failed" "Failed to pull"
				rm -f "$error_file" "$rc_file"
				return 1
			fi
			# Note: We trust the Docker API response. If HTTP 200 with no errors,
			# the pull succeeded. Additional verification can fail when running
			# in Docker-in-Docker scenarios due to image registration delays.
			;;

		rm)
			# Remove container - check if exists first
			if ! docker container ls -a --format '{{.Names}}' | grep -q "^${target}$"; then
				# Container doesn't exist, silently succeed
				rm -f "$error_file" "$rc_file"
				return 0
			fi

			(
				echo "XXX"
				echo "0"
				echo "Removing container: $target"
				echo "XXX"

				# Remove container and show progress
				if docker rm -f "$target" 2> "$error_file"; then
					echo "XXX"
					echo "100"
					echo "Container removed successfully!"
					echo "XXX"
				else
					echo "XXX"
					echo "0"
					echo "Failed to remove container"
					echo "XXX"
					echo 1 > "$rc_file"
				fi
			) | dialog_gauge "$title" "Removing: $target" 6 80

			exit_code=$(<"$rc_file")

			if [[ $exit_code -ne 0 ]]; then
				surface_failure "Docker rm Failed" "Failed to remove container"
				rm -f "$error_file" "$rc_file"
				return 1
			fi
			;;

		rmi)
			# Remove image - check if exists first
			if ! docker image ls --format '{{.Repository}}:{{.Tag}}' | grep -q "^${target}$"; then
				# Image doesn't exist, silently succeed
				rm -f "$error_file" "$rc_file"
				return 0
			fi

			(
				echo "XXX"
				echo "0"
				echo "Removing image: $target"
				echo "XXX"

				# Remove image and show progress
				if docker rmi -f "$target" 2> "$error_file"; then
					echo "XXX"
					echo "100"
					echo "Image removed successfully!"
					echo "XXX"
				else
					echo "XXX"
					echo "0"
					echo "Failed to remove image"
					echo "XXX"
					echo 1 > "$rc_file"
				fi
			) | dialog_gauge "$title" "Removing: $target" 6 80

			exit_code=$(<"$rc_file")

			if [[ $exit_code -ne 0 ]]; then
				surface_failure "Docker rmi Failed" "Failed to remove image"
				rm -f "$error_file" "$rc_file"
				return 1
			fi
			;;

		run)
			# Run container - $target is container name, rest are docker run args
			local docker_args=("${@:3}")
			(
				echo "XXX"
				echo "0"
				echo "Starting container: $target"
				echo "XXX"

				# Run the container and capture output
				if docker run "${docker_args[@]}" 2> "$error_file"; then
					echo "XXX"
					echo "50"
					echo "Container started. Waiting for ready..."
					echo "XXX"

					# Wait for container to be ready. Timeout is a soft
					# warning (progress bar shows 75% + message) — not a
					# failure. docker run succeeded, container is up;
					# some images take a while to become "ready" by
					# their own definition.
					if wait_for_container_ready "$target" 2>/dev/null; then
						echo "XXX"
						echo "100"
						echo "Container is ready!"
						echo "XXX"
					else
						echo "XXX"
						echo "75"
						echo "Container started but readiness check timed out"
						echo "XXX"
					fi
				else
					echo "XXX"
					echo "0"
					echo "Failed to start container"
					echo "XXX"
					echo 1 > "$rc_file"
				fi
			) | dialog_gauge "$title" "Starting: $target" 8 80

			exit_code=$(<"$rc_file")

			if [[ $exit_code -ne 0 ]]; then
				surface_failure "Docker run Failed" "Failed to start container"
				rm -f "$error_file" "$rc_file"
				return 1
			fi
			;;
	esac

	# Clean up
	rm -f "$error_file" "$rc_file"

	return 0
}

#
# Build --publish options: 127.0.0.1 and the Docker bridge gateway.
# Usage: docker_publish_local <array_name> <host_port> <container_port>
# BIND_ADDRESS overrides the addresses (space or comma separated, 0.0.0.0 for all).
#
docker_publish_local() {
	local -n _publish="$1"
	local host_port="$2" container_port="$3" addr gw
	local -a addrs=()

	if [[ -n "${BIND_ADDRESS}" ]]; then
		local -a parts=()
		IFS=', ' read -r -a parts <<< "${BIND_ADDRESS}"
		for addr in "${parts[@]}"; do
			[[ -n "$addr" ]] && addrs+=("$addr")
		done
	fi
	# An empty or separator-only BIND_ADDRESS gives no address: use the default.
	if [[ ${#addrs[@]} -eq 0 ]]; then
		addrs=("127.0.0.1")
		for gw in $(docker network inspect bridge --format '{{range .IPAM.Config}}{{.Gateway}} {{end}}' 2>/dev/null); do
			[[ "$gw" == *.* ]] && addrs+=("$gw")
		done
	fi

	_publish=()
	for addr in "${addrs[@]}"; do
		[[ -n "$addr" ]] || continue
		[[ "$addr" == *:* ]] && addr="[${addr}]"
		_publish+=(--publish "${addr}:${host_port}:${container_port}")
	done
}

#
# Human-readable list of the addresses a --publish array listens on
# Usage: docker_publish_describe <array_name>
#
docker_publish_describe() {
	local -n _publish="$1"
	local i out=""
	for ((i = 1; i < ${#_publish[@]}; i += 2)); do
		out+="${out:+, }${_publish[i]%:*}"
	done
	echo "$out"
}
