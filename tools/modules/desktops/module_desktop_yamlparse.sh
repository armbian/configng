module_options+=(
	["module_desktop_yamlparse,author"]="@igorpecovnik"
	["module_desktop_yamlparse,feature"]="module_desktop_yamlparse"
	["module_desktop_yamlparse,desc"]="Parse desktop YAML definitions"
	["module_desktop_yamlparse,example"]="module_desktop_yamlparse xfce"
	["module_desktop_yamlparse,status"]="Active"
	["module_desktop_yamlparse,arch"]="arm64 amd64 armhf riscv64"
)

#
# Parse YAML desktop definition via Python helper
# Usage: module_desktop_yamlparse <de_name> [arch] [release] [tier]
# Sets: DESKTOP_PACKAGES, DESKTOP_PACKAGES_UNINSTALL, DESKTOP_PRIMARY_PKG,
#       DESKTOP_DM, DESKTOP_STATUS, DESKTOP_AVAILABLE, DESKTOP_DESC,
#       DESKTOP_TIER, DESKTOP_REPO_URL, DESKTOP_REPO_KEY_URL,
#       DESKTOP_REPO_KEYRING
#
# tier defaults to 'minimal' when omitted, so callers that only need
# the primary package or display manager (status checks, listing) can
# pass just the de_name without thinking about tiers.
#
function module_desktop_yamlparse() {
	local de="$1"
	local yaml_dir="${desktops_dir}/yaml"
	local parser="${desktops_dir}/scripts/parse_desktop_yaml.py"
	local arch="${2:-${_DESKTOP_ARCH:=$(dpkg --print-architecture)}}"
	local release="${3:-$DISTROID}"
	local tier="${4:-minimal}"

	case "$de" in
		help|"")
			echo "Usage: module_desktop_yamlparse <de_name> [arch] [release] [tier]"
			echo ""
			echo "Parse a desktop YAML definition and set package variables."
			echo "Variables set: DESKTOP_PACKAGES, DESKTOP_PACKAGES_UNINSTALL,"
			echo "  DESKTOP_PRIMARY_PKG, DESKTOP_DM, DESKTOP_STATUS,"
			echo "  DESKTOP_AVAILABLE, DESKTOP_DESC, DESKTOP_TIER, DESKTOP_REPO_*"
			echo ""
			echo "tier is one of minimal|mid|full, defaults to minimal."
			echo ""
			echo "Examples:"
			echo "  module_desktop_yamlparse xfce"
			echo "  module_desktop_yamlparse kde-neon arm64 noble"
			echo "  module_desktop_yamlparse xfce arm64 trixie full"
			return 0
		;;
		*)
			if [[ ! -f "$parser" ]]; then
				echo "Error: YAML parser not found at $parser" >&2
				return 1
			fi

			# reset variables
			DESKTOP_PACKAGES=""
			DESKTOP_PACKAGES_UNINSTALL=""
			DESKTOP_PRIMARY_PKG=""
			DESKTOP_DM=""
			DESKTOP_SESSION=""
			DESKTOP_INSTALL_RECOMMENDS=""
			DESKTOP_PACKAGES_EXCLUDE=""
			DESKTOP_STATUS=""
			DESKTOP_AVAILABLE=""
			DESKTOP_DESC=""
			DESKTOP_TIER=""
			DESKTOP_REPO_URL=""
			DESKTOP_REPO_KEY_URL=""
			DESKTOP_REPO_KEYRING=""

			# Menu conditions call this about 100 times per render, and the
			# YAML does not change while armbian-config runs. Parse all
			# desktops in one Python run and keep the result.
			declare -gA _DESKTOP_YAML_CACHE
			local _set="${arch}|${release}|${tier}"
			if [[ -z "${_DESKTOP_YAML_CACHE[$_set]+x}" ]]; then
				_DESKTOP_YAML_CACHE[$_set]=1
				local _line _name="" _block=""
				while IFS= read -r _line; do
					if [[ "$_line" == "#DESKTOP "* ]]; then
						[[ -n "$_name" ]] && _DESKTOP_YAML_CACHE["${_name}|${_set}"]="$_block"
						_name="${_line#\#DESKTOP }"
						_block=""
					else
						_block+="${_line}"$'\n'
					fi
				done < <(python3 "$parser" "$yaml_dir" --all "$release" "$arch" --tier "$tier" 2>/dev/null)
				[[ -n "$_name" ]] && _DESKTOP_YAML_CACHE["${_name}|${_set}"]="$_block"
			fi

			local _output
			if [[ -n "${_DESKTOP_YAML_CACHE["${de}|${_set}"]+x}" ]]; then
				_output="${_DESKTOP_YAML_CACHE["${de}|${_set}"]}"
			else
				_output=$(python3 "$parser" "$yaml_dir" "$de" "$release" "$arch" --tier "$tier" 2>&1) || {
					echo "Error: failed to parse YAML for '${de}' at tier '${tier}': ${_output}" >&2
					return 1
				}
			fi
			eval "$_output" || return 1
		;;
	esac
}

#
# List available desktops via Python helper
# Usage: module_desktop_yamlparse_list [arch] [release]
#
function module_desktop_yamlparse_list() {
	local yaml_dir="${desktops_dir}/yaml"
	local parser="${desktops_dir}/scripts/parse_desktop_yaml.py"
	local arch="${1:-${_DESKTOP_ARCH:=$(dpkg --print-architecture)}}"
	local release="${2:-$DISTROID}"

	python3 "$parser" "$yaml_dir" "--list" "$release" "$arch"
}
