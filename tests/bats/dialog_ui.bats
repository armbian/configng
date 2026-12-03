#!/usr/bin/env bats

setup() {
	declare -A module_options
	source "${BATS_TEST_DIRNAME}/../../tools/modules/functions/module_dialog_ui.sh"
	DIALOG=dialog
	export TERM=xterm-256color

	dialog() { printenv TERM >> "$BATS_TEST_TMPDIR/dialog-term"; }
	sleep() { :; }
}

@test "show_infobox: here-string preserves the caller's TERM" {
	# Call directly so Bats' run subshell cannot hide changes to TERM.
	show_infobox <<< "Hello world" > /dev/null
	[ "$(<"$BATS_TEST_TMPDIR/dialog-term")" = ansi ]
	[ "$TERM" = xterm-256color ]
}

@test "show_infobox: argument leaves an unset TERM unset" {
	unset TERM
	show_infobox "Hello world" < /dev/null > /dev/null
	[ "$(<"$BATS_TEST_TMPDIR/dialog-term")" = ansi ]
	[ -z "${TERM+x}" ]
}

@test "show_infobox: each piped update uses ansi with lastpipe enabled" {
	shopt -s lastpipe
	printf '%s\n' "First line" "Second line" | show_infobox > /dev/null
	[ "$(<"$BATS_TEST_TMPDIR/dialog-term")" = $'ansi\nansi' ]
	[ "$TERM" = xterm-256color ]
}

@test "set_colors: no escape code when stdout is not a terminal" {
	run set_colors 2
	[ "$status" -eq 0 ]
	[ -z "$output" ]
}
