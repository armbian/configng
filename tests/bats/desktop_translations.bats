#!/usr/bin/env bats
#
# Unit tests for the desktop translations: the preload at image build, the
# check for a preloaded language and the purge of the other languages.

setup() {
	declare -gA module_options
	source "${BATS_TEST_DIRNAME}/../../tools/modules/desktops/module_desktops.sh"
	DESKTOP_TRANSLATIONS_LIST="$BATS_TEST_TMPDIR/translations"
	INSTALLED="$BATS_TEST_TMPDIR/installed"
	REMOVED="$BATS_TEST_TMPDIR/removed"
	: >"$INSTALLED"
	: >"$REMOVED"
	pkg_installed() { grep -qx "$1" "$INSTALLED"; }
	pkg_install() { local a; for a in "$@"; do [[ "$a" == -* || "$a" == Dpkg::* ]] || echo "$a" >>"$INSTALLED"; done; }
	pkg_remove() { printf '%s\n' "$@" >>"$REMOVED"; local p; for p in "$@"; do sed -i "/^$p\$/d" "$INSTALLED"; done; }
	unset DESKTOP_TRANSLATIONS_WANTED
}

@test "preloaded: true when all packages of the language are installed" {
	printf '%s\n' "de_DE thunderbird-l10n-de" "de_DE hunspell-de-de" >"$DESKTOP_TRANSLATIONS_LIST"
	printf '%s\n' thunderbird-l10n-de hunspell-de-de >"$INSTALLED"
	run _module_desktops_translations_preloaded de_DE
	[ "$status" -eq 0 ]
	sed -i '/hunspell/d' "$INSTALLED"
	run _module_desktops_translations_preloaded de_DE
	[ "$status" -ne 0 ]
	run _module_desktops_translations_preloaded sl_SI
	[ "$status" -ne 0 ]
}

@test "preloaded: false when a program with translations came after the preload" {
	printf '%s\n' "@programs firefox-esr" "de_DE hunspell-de-de" >"$DESKTOP_TRANSLATIONS_LIST"
	printf '%s\n' firefox-esr hunspell-de-de >"$INSTALLED"
	run _module_desktops_translations_preloaded de_DE
	[ "$status" -eq 0 ]
	# A tier upgrade adds Thunderbird: its translations need the normal install.
	echo thunderbird >>"$INSTALLED"
	run _module_desktops_translations_preloaded de_DE
	[ "$status" -ne 0 ]
}

@test "purge: a regional variant keeps the packages that its language uses" {
	printf '%s\n' "@programs thunderbird" "de_DE thunderbird-l10n-de" "fr_FR thunderbird-l10n-fr" >"$DESKTOP_TRANSLATIONS_LIST"
	printf '%s\n' thunderbird thunderbird-l10n-de thunderbird-l10n-fr >"$INSTALLED"
	_module_desktops_system_lang() { echo de_AT; }
	DESKTOP_TRANSLATIONS_WANTED="thunderbird-l10n-de"
	run _module_desktops_purge_translations
	[ "$(cat "$REMOVED")" = "thunderbird-l10n-fr" ]
	grep -qx thunderbird-l10n-de "$INSTALLED"
	grep -qx "@programs thunderbird" "$DESKTOP_TRANSLATIONS_LIST"
}

@test "purge: the other languages go, the system language and unlisted packages stay" {
	printf '%s\n' "de_DE thunderbird-l10n-de" "fr_FR thunderbird-l10n-fr" "fr_FR hunspell-fr" >"$DESKTOP_TRANSLATIONS_LIST"
	printf '%s\n' thunderbird-l10n-de thunderbird-l10n-fr hunspell-fr hunspell-sl >"$INSTALLED"
	_module_desktops_system_lang() { echo de_DE; }
	run _module_desktops_purge_translations
	[ "$status" -eq 0 ]
	[ "$(sort "$REMOVED" | xargs)" = "hunspell-fr thunderbird-l10n-fr" ]
	[ "$(sort "$INSTALLED" | xargs)" = "hunspell-sl thunderbird-l10n-de" ]
	[ "$(cat "$DESKTOP_TRANSLATIONS_LIST")" = "de_DE thunderbird-l10n-de" ]
}

@test "purge: a package that the system language shares stays" {
	printf '%s\n' "pt_PT hunspell-pt" "pt_BR hunspell-pt" "pt_BR thunderbird-l10n-pt-br" >"$DESKTOP_TRANSLATIONS_LIST"
	printf '%s\n' hunspell-pt thunderbird-l10n-pt-br >"$INSTALLED"
	_module_desktops_system_lang() { echo pt_PT; }
	run _module_desktops_purge_translations
	[ "$(cat "$REMOVED")" = "thunderbird-l10n-pt-br" ]
	grep -qx hunspell-pt "$INSTALLED"
}

@test "purge: English removes all preloaded translations" {
	printf '%s\n' "de_DE thunderbird-l10n-de" "fr_FR hunspell-fr" >"$DESKTOP_TRANSLATIONS_LIST"
	printf '%s\n' thunderbird-l10n-de hunspell-fr >"$INSTALLED"
	_module_desktops_system_lang() { :; }
	run _module_desktops_purge_translations
	[ "$(sort "$REMOVED" | xargs)" = "hunspell-fr thunderbird-l10n-de" ]
	[ ! -s "$DESKTOP_TRANSLATIONS_LIST" ]
}

@test "preload: a second desktop keeps the entries of the first preload" {
	# check-language-support lists only missing packages: the second preload
	# finds nothing for fr_FR.
	printf '%s\n' "@programs" "fr_FR language-pack-fr" "fr_FR gone-pkg" >"$DESKTOP_TRANSLATIONS_LIST"
	echo language-pack-fr >"$INSTALLED"
	DESKTOP_TRANSLATIONS_PRELOAD="de_DE fr_FR"
	_module_desktops_translation_packages() { [[ "$1" == de_DE ]] && echo "language-pack-de"; return 0; }
	run _module_desktops_preload_translations
	[ "$status" -eq 0 ]
	grep -qx "de_DE language-pack-de" "$DESKTOP_TRANSLATIONS_LIST"
	grep -qx "fr_FR language-pack-fr" "$DESKTOP_TRANSLATIONS_LIST"
	run grep -q gone-pkg "$DESKTOP_TRANSLATIONS_LIST"
	[ "$status" -ne 0 ]
	[ "$(grep -c '^@programs' "$DESKTOP_TRANSLATIONS_LIST")" -eq 1 ]
}

@test "preload: a failed discovery marks the language for a retry" {
	DESKTOP_TRANSLATIONS_PRELOAD="de_DE fr_FR"
	_module_desktops_translation_packages() { [[ "$1" == de_DE ]] && { echo "hunspell-de-de"; return 0; }; return 1; }
	run _module_desktops_preload_translations
	[ "$status" -eq 0 ]
	grep -qx "@retry fr_FR" "$DESKTOP_TRANSLATIONS_LIST"
	! grep -qx "@retry de_DE" "$DESKTOP_TRANSLATIONS_LIST"
}

@test "install: a failed discovery keeps the retry mark" {
	DESKTOP_LOCALE=fr_FR.UTF-8
	printf '%s\n' "@programs" "de_DE hunspell-de-de" >"$DESKTOP_TRANSLATIONS_LIST"
	_module_desktops_translation_packages() { echo "hunspell-fr"; return 1; }
	DESKTOP_TRANSLATIONS_FAILED=""
	_module_desktops_install_translations
	[ "$DESKTOP_TRANSLATIONS_FAILED" = yes ]
	_module_desktops_purge_translations
	grep -qx "@retry fr_FR" "$DESKTOP_TRANSLATIONS_LIST"
}

@test "preload: installs the packages of each language once and lists them" {
	DESKTOP_TRANSLATIONS_PRELOAD="pt_PT pt_BR"
	_module_desktops_translation_packages() {
		case "$1" in
			pt_PT) echo "hunspell-pt thunderbird-l10n-pt-pt" ;;
			pt_BR) echo "hunspell-pt thunderbird-l10n-pt-br" ;;
		esac
	}
	run _module_desktops_preload_translations
	[ "$status" -eq 0 ]
	[ "$(sort "$INSTALLED" | xargs)" = "hunspell-pt thunderbird-l10n-pt-br thunderbird-l10n-pt-pt" ]
	[ "$(grep -c . "$DESKTOP_TRANSLATIONS_LIST")" -eq 5 ]
	grep -qx "pt_BR hunspell-pt" "$DESKTOP_TRANSLATIONS_LIST"
	grep -q "^@programs" "$DESKTOP_TRANSLATIONS_LIST"
}

@test "preload: a failed language installs its packages one by one, other languages stay" {
	DESKTOP_TRANSLATIONS_PRELOAD="de_DE fr_FR"
	_module_desktops_translation_packages() {
		case "$1" in
			de_DE) echo "hunspell-de-de broken-de" ;;
			fr_FR) echo "hunspell-fr" ;;
		esac
	}
	# apt fails for any run that holds broken-de.
	pkg_install() {
		local a
		for a in "$@"; do [[ "$a" == broken-de ]] && return 1; done
		for a in "$@"; do [[ "$a" == -* || "$a" == Dpkg::* ]] || echo "$a" >>"$INSTALLED"; done
	}
	run _module_desktops_preload_translations
	[ "$status" -eq 0 ]
	[ "$(sort "$INSTALLED" | xargs)" = "hunspell-de-de hunspell-fr" ]
	grep -qx "de_DE hunspell-de-de" "$DESKTOP_TRANSLATIONS_LIST"
	grep -qx "fr_FR hunspell-fr" "$DESKTOP_TRANSLATIONS_LIST"
	! grep -q broken-de "$DESKTOP_TRANSLATIONS_LIST"
}

@test "packages: no generic hunspell dictionary when Ubuntu lists one" {
	grep() { [[ "$*" == *ID=ubuntu* ]] && return 0; command grep "$@"; }
	check-language-support() { echo "language-pack-de hunspell-de-de-frami"; }
	apt-cache() { echo "  Candidate: 1.0"; }
	run _module_desktops_translation_packages de_DE
	[ "$status" -eq 0 ]
	[[ " $output " == *" hunspell-de-de-frami "* ]]
	[[ " $output " != *" hunspell-de-de "* ]]
	[[ " $output " != *" hunspell-de "* ]]
	# Without an Ubuntu dictionary, the generic one stays.
	check-language-support() { echo "language-pack-de"; }
	run _module_desktops_translation_packages de_DE
	[[ " $output " == *" hunspell-de-de "* ]]
}

@test "install: a failed apt run returns 1, so the service runs again" {
	_module_desktops_system_lang() { echo sl_SI; }
	_module_desktops_translation_packages() { echo "hunspell-sl"; }
	pkg_install() { return 1; }
	run _module_desktops_install_translations
	[ "$status" -eq 1 ]
	pkg_install() { local a; for a in "$@"; do [[ "$a" == -* || "$a" == Dpkg::* ]] || echo "$a" >>"$INSTALLED"; done; }
	run _module_desktops_install_translations
	[ "$status" -eq 0 ]
	grep -qx hunspell-sl "$INSTALLED"
}

@test "translations: a failed lookup returns 1, so the service runs again" {
	_module_desktops_system_lang() { echo fr_FR; }
	_module_desktops_translations_preloaded() { return 1; }
	apt_operation_progress() { return 0; }
	_module_desktops_translation_packages() { echo "hunspell-fr"; return 1; }
	_module_desktops_purge_translations() { :; }
	run module_desktops translations
	[ "$status" -eq 1 ]
	grep -qx hunspell-fr "$INSTALLED"
	_module_desktops_translation_packages() { echo "hunspell-fr"; }
	run module_desktops translations
	[ "$status" -eq 0 ]
}

@test "packages: the apt output of the language-selector-common install stays out of the list" {
	grep() { [[ "$*" == *ID=ubuntu* ]] && return 0; command grep "$@"; }
	# Hide a check-language-support of the host until pkg_install provides the stub.
	command() {
		[[ "$1" == -v && "$2" == check-language-support ]] && ! declare -F check-language-support > /dev/null && return 1
		builtin command "$@"
	}
	pkg_install() {
		echo "Reading package lists..."
		echo "Setting up $1 ..."
		check-language-support() { echo "language-pack-de"; }
	}
	apt-cache() { echo "  Candidate: 1.0"; }
	# The callers read stdout only, as here.
	local out
	out=$(_module_desktops_translation_packages de_DE 2> /dev/null)
	[[ "$out" != *Reading* ]]
	[[ "$out" != *Setting* ]]
	[[ " $out " == *" language-pack-de "* ]]
}

@test "packages: a failed apt-cache query makes the list incomplete" {
	grep() { [[ "$*" == *ID=ubuntu* ]] && return 0; command grep "$@"; }
	check-language-support() { echo "language-pack-de hunspell-de-de"; }
	apt-cache() { [[ "$*" == *hunspell-de-de* ]] && return 100; echo "  Candidate: 1.0"; }
	run _module_desktops_translation_packages de_DE
	[ "$status" -eq 1 ]
	[[ " $output " == *" language-pack-de "* ]]
	# No candidate is a valid answer.
	apt-cache() { echo "  Candidate: (none)"; }
	run _module_desktops_translation_packages de_DE
	[ "$status" -eq 0 ]
}

@test "packages: check-language-support gets the full locale" {
	grep() { [[ "$*" == *os-release* ]] && return 0; command grep "$@"; }
	check-language-support() { echo "$2" > "$BATS_TEST_TMPDIR/cls"; }
	apt-cache() { :; }
	_module_desktops_translation_packages zh_CN > /dev/null
	[ "$(cat "$BATS_TEST_TMPDIR/cls")" = "zh_CN" ]
}

@test "preload: a language with a failed package gets a retry mark" {
	DESKTOP_TRANSLATIONS_PRELOAD="de_DE"
	_module_desktops_translated_programs() { echo libreoffice-core; }
	_module_desktops_translation_packages() { echo "hunspell-de-de libreoffice-l10n-de"; }
	# An earlier preload kept hunspell-de-de. libreoffice-l10n-de fails now.
	echo "de_DE hunspell-de-de" >"$DESKTOP_TRANSLATIONS_LIST"
	echo hunspell-de-de >"$INSTALLED"
	pkg_install() { [[ " $* " == *" libreoffice-l10n-de "* ]] && return 1; return 0; }
	_module_desktops_preload_translations
	grep -qx "@retry de_DE" "$DESKTOP_TRANSLATIONS_LIST"
	run _module_desktops_translations_preloaded de_DE
	[ "$status" -ne 0 ]
}

@test "preload: a shared package that fails marks each language that needs it" {
	DESKTOP_TRANSLATIONS_PRELOAD="pt_PT pt_BR"
	_module_desktops_translation_packages() {
		case "$1" in
			pt_PT) echo "libreoffice-l10n-pt hunspell-pt-pt" ;;
			pt_BR) echo "libreoffice-l10n-pt hunspell-pt-br" ;;
		esac
	}
	pkg_install() {
		local a
		for a in "$@"; do [[ "$a" == libreoffice-l10n-pt ]] && return 1; done
		for a in "$@"; do [[ "$a" == -* || "$a" == Dpkg::* ]] || echo "$a" >>"$INSTALLED"; done
	}
	_module_desktops_preload_translations
	grep -qx "@retry pt_PT" "$DESKTOP_TRANSLATIONS_LIST"
	grep -qx "@retry pt_BR" "$DESKTOP_TRANSLATIONS_LIST"
}

@test "preload: a later preload of another language keeps the retry mark" {
	_module_desktops_translation_packages() {
		case "$1" in
			de_DE) echo "hunspell-de-de libreoffice-l10n-de" ;;
			fr_FR) echo "hunspell-fr" ;;
		esac
	}
	pkg_install() {
		local a
		for a in "$@"; do [[ "$a" == libreoffice-l10n-de ]] && return 1; done
		for a in "$@"; do [[ "$a" == -* || "$a" == Dpkg::* ]] || echo "$a" >>"$INSTALLED"; done
	}
	DESKTOP_TRANSLATIONS_PRELOAD="de_DE" _module_desktops_preload_translations
	DESKTOP_TRANSLATIONS_PRELOAD="fr_FR" _module_desktops_preload_translations
	grep -qx "@retry de_DE" "$DESKTOP_TRANSLATIONS_LIST"
	run _module_desktops_translations_preloaded de_DE
	[ "$status" -ne 0 ]
}

@test "purge: a failed install of the system language keeps its retry mark" {
	_module_desktops_system_lang() { echo de_DE; }
	printf '%s\n' "@programs" "@retry de_DE" "de_DE hunspell-de-de" "fr_FR hunspell-fr" >"$DESKTOP_TRANSLATIONS_LIST"
	printf '%s\n' hunspell-de-de hunspell-fr >"$INSTALLED"
	DESKTOP_TRANSLATIONS_FAILED=yes _module_desktops_purge_translations
	grep -qx "@retry de_DE" "$DESKTOP_TRANSLATIONS_LIST"
	DESKTOP_TRANSLATIONS_FAILED="" _module_desktops_purge_translations
	if grep -q "^@retry" "$DESKTOP_TRANSLATIONS_LIST"; then exit 1; fi
}

@test "system lang: DESKTOP_LOCALE comes before /etc/default/locale" {
	DESKTOP_LOCALE=sl_SI.UTF-8 run _module_desktops_system_lang
	[ "$output" = "sl_SI" ]
	DESKTOP_LOCALE=en_US.UTF-8 run _module_desktops_system_lang
	[ -z "$output" ]
}

@test "purge: the general fonts stay" {
	_module_desktops_system_lang() { echo sl_SI; }
	printf '%s\n' "@programs" "de_DE fonts-noto-core" "de_DE hunspell-de-de" >"$DESKTOP_TRANSLATIONS_LIST"
	printf '%s\n' fonts-noto-core hunspell-de-de >"$INSTALLED"
	_module_desktops_purge_translations
	grep -qx fonts-noto-core "$INSTALLED"
	if grep -qx hunspell-de-de "$INSTALLED"; then exit 1; fi
}
