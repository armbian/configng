#!/usr/bin/env bats
#
# Regression tests for apt_operation_progress() exit-code propagation.
#
# The dialog/whiptail progress path runs apt inside `( ... ) | dialog_gauge`, so
# a naive `exit_code=$?` captures dialog_gauge (which succeeds) and masks a
# failed apt operation - pkg_install then treats a failed install as success and
# appends to ACTUALLY_INSTALLED. These lock the real apt rc down.

setup() {
	declare -A module_options
	source "${BATS_TEST_DIRNAME}/../../tools/modules/functions/module_package.sh"

	# apt-get stub on PATH; its exit code is driven by FAKE_APT_RC.
	STUB="$BATS_TEST_TMPDIR/bin"
	mkdir -p "$STUB"
	cat > "$STUB/apt-get" <<-'STUBEOF'
		#!/usr/bin/env bash
		echo "E: stub apt-get $*"
		exit "${FAKE_APT_RC:-0}"
	STUBEOF
	chmod +x "$STUB/apt-get"
	PATH="$STUB:$PATH"

	# A non-"read" DIALOG exercises the dialog_gauge progress pipeline.
	DIALOG="dialog"

	# Neutralise the UI + preflight so the test is deterministic and unprivileged.
	# dialog_gauge MUST succeed - the whole point is that its success must not be
	# mistaken for apt's result.
	dialog_gauge()  { cat > /dev/null; return 0; }
	dialog_msgbox() { return 0; }
	dpkg()          { return 0; }
}

@test "apt_operation_progress: progress path propagates an apt failure" {
	export FAKE_APT_RC=100
	run apt_operation_progress install stub-pkg
	[ "$status" -ne 0 ]
}

@test "apt_operation_progress: progress path reports apt success" {
	export FAKE_APT_RC=0
	run apt_operation_progress install stub-pkg
	[ "$status" -eq 0 ]
}

@test "apt_operation_progress: output without a newline does not join a status record" {
	cat > "$STUB/apt-get" <<-'STUBEOF'
		#!/usr/bin/env bash
		printf 'postinst output'
		printf 'pmstatus:demo:50.0000:Installed demo\n' >&3
		exit 100
	STUBEOF
	dialog_gauge()  { cat > "$BATS_TEST_TMPDIR/gauge"; }
	dialog_msgbox() { printf '%s\n' "$2" > "$BATS_TEST_TMPDIR/msgbox"; }
	run apt_operation_progress install demo
	[ "$status" -eq 100 ]
	grep -q "Installed demo" "$BATS_TEST_TMPDIR/gauge"
	grep -q "postinst output" "$BATS_TEST_TMPDIR/msgbox"
	run grep -q "pmstatus" "$BATS_TEST_TMPDIR/msgbox"
	[ "$status" -ne 0 ]
}

@test "apt_operation_progress: an update with a failed source shows a warning" {
	cat > "$STUB/apt-get" <<-'STUBEOF'
		#!/usr/bin/env bash
		echo "Err:1 http://bad.example stable InRelease"
		printf 'dlstatus:1:100.0000:Done\n' >&3
		exit 0
	STUBEOF
	dialog_msgbox() { printf '%s\n' "$1" "$2" > "$BATS_TEST_TMPDIR/msgbox"; }
	run apt_operation_progress update
	[ "$status" -eq 0 ]
	grep -q "Package Update Warning" "$BATS_TEST_TMPDIR/msgbox"
	grep -q "Err:1 http://bad.example" "$BATS_TEST_TMPDIR/msgbox"
}

# Regression test for #712: disabling automatic updates (module_armbian_upgrades.sh
# -> `pkg_remove unattended-upgrades`) used to run `apt-get -y autopurge
# unattended-upgrades`. autopurge cascade-removes every OTHER package apt
# currently considers "automatically installed and now unneeded" - on a
# system where those marks are wrong (e.g. an OMV-modified image, per the
# issue) that took out base-system packages along with unattended-upgrades.
# pkg_remove must issue a scoped `purge` of only the named package(s), never
# the cascading `autopurge`.
@test "pkg_remove: removes only the named package, never autopurge" {
	local log="$BATS_TEST_TMPDIR/apt-invocations.log"
	cat > "$STUB/apt-get" <<-STUBEOF
		#!/usr/bin/env bash
		echo "\$*" >> "$log"
		exit 0
	STUBEOF
	chmod +x "$STUB/apt-get"

	run pkg_remove unattended-upgrades
	[ "$status" -eq 0 ]

	# Confirm what apt-get was actually asked to do.
	run cat "$log"
	[[ "$output" == *"purge"*"unattended-upgrades"* ]]
	# The dangerous cascading operation must never be invoked by pkg_remove.
	[[ "$output" != *"autopurge"* ]]
}

@test "pkg_remove: a package with corrupted auto-install marks does not take other packages with it" {
	# Simulate an apt state (like the OMV-modified image in #712) where
	# unrelated base-system packages are wrongly marked "automatically
	# installed" and would be swept up by a real autopurge. Our stub apt-get
	# only removes what it was explicitly told to remove/purge - exactly
	# what `purge` (not `autopurge`) guarantees on a real system too.
	local removed_log="$BATS_TEST_TMPDIR/removed.log"
	cat > "$STUB/apt-get" <<-STUBEOF
		#!/usr/bin/env bash
		# Skip the options: the operation is the first other word.
		while [[ "\$1" == -* ]]; do
			[[ "\$1" == -o ]] && shift
			shift
		done
		op=\$1
		shift
		if [[ "\$op" == autopurge ]]; then
			# Real autopurge would also remove these orphaned-looking base packages.
			printf '%s\n' "\$@" coreutils libc6 dpkg >> "$removed_log"
		elif [[ "\$op" == purge ]]; then
			printf '%s\n' "\$@" >> "$removed_log"
		fi
		exit 0
	STUBEOF
	chmod +x "$STUB/apt-get"

	run pkg_remove unattended-upgrades
	[ "$status" -eq 0 ]

	run cat "$removed_log"
	[[ "$output" == *"unattended-upgrades"* ]]
	[[ "$output" != *"coreutils"* ]]
	[[ "$output" != *"libc6"* ]]
	[[ "$output" != *"dpkg"* ]]
}

@test "pkg_install: a failed install drops the planned packages that dpkg did not touch" {
	local plan="$BATS_TEST_TMPDIR/plan"
	echo old-pkg > "$plan"
	# The simulation succeeds. The real install sees the plan, then fails.
	cat > "$STUB/apt-get" <<-'STUBEOF'
		#!/usr/bin/env bash
		if [[ " $* " == *" -s "* ]]; then
			printf '%s\n' "The following NEW packages will be installed:" "  pkg-a pkg-b"
			exit 0
		fi
		xargs < "$PLAN" > "$SEEN"
		exit 1
	STUBEOF
	export PLAN="$plan" SEEN="$BATS_TEST_TMPDIR/seen"
	# dpkg unpacked pkg-a; pkg-b is unknown.
	dpkg-query() { echo "half-configured pkg-a"; return 1; }
	DIALOG=read
	PKG_INSTALL_PLAN_FILE="$plan" run pkg_install pkg-a pkg-b
	[ "$status" -ne 0 ]
	[ "$(cat "$SEEN")" = "old-pkg pkg-a pkg-b" ]
	[ "$(xargs < "$plan")" = "old-pkg pkg-a" ]
}

@test "pkg_install: a failed dpkg-query keeps the plan of a failed install" {
	local plan="$BATS_TEST_TMPDIR/plan"
	echo old-pkg > "$plan"
	cat > "$STUB/apt-get" <<-'STUBEOF'
		#!/usr/bin/env bash
		[[ " $* " == *" -s "* ]] && printf '%s\n' "The following NEW packages will be installed:" "  pkg-a pkg-b" && exit 0
		exit 1
	STUBEOF
	dpkg-query() { return 2; }
	DIALOG=read
	PKG_INSTALL_PLAN_FILE="$plan" run pkg_install pkg-a pkg-b
	[ "$status" -ne 0 ]
	[ "$(xargs < "$plan")" = "old-pkg pkg-a pkg-b" ]
}

@test "pkg_install: a failed simulation stops an install with a plan" {
	local plan="$BATS_TEST_TMPDIR/plan"
	echo old-pkg > "$plan"
	cat > "$STUB/apt-get" <<-'STUBEOF'
		#!/usr/bin/env bash
		[[ " $* " == *" -s "* ]] && { echo "E: broken"; exit 100; }
		echo real >> "$CALLS"
		exit 0
	STUBEOF
	export CALLS="$BATS_TEST_TMPDIR/calls"
	DIALOG=read
	PKG_INSTALL_PLAN_FILE="$plan" run pkg_install pkg-a
	[ "$status" -ne 0 ]
	[ ! -e "$CALLS" ]
	[ "$(xargs < "$plan")" = "old-pkg" ]
}

@test "pkg_install: a failed install keeps the records from before it" {
	local plan="$BATS_TEST_TMPDIR/plan"
	printf '%s\n' old-pkg pkg-a > "$plan"
	cat > "$STUB/apt-get" <<-'STUBEOF'
		#!/usr/bin/env bash
		[[ " $* " == *" -s "* ]] && printf '%s\n' "The following NEW packages will be installed:" "  pkg-a pkg-b" && exit 0
		exit 1
	STUBEOF
	# pkg-a: only its configuration files. pkg-b: unknown.
	dpkg-query() { echo "config-files pkg-a"; return 1; }
	DIALOG=read
	PKG_INSTALL_PLAN_FILE="$plan" run pkg_install pkg-a pkg-b
	[ "$status" -ne 0 ]
	grep -qx pkg-a "$plan"
	! grep -qx pkg-b "$plan"
}

@test "pkg_install: the fast apt configuration only for a recorded plan without upgrades" {
	local log="$BATS_TEST_TMPDIR/apt-config.log" plan="$BATS_TEST_TMPDIR/plan"
	cat > "$STUB/apt-get" <<-STUBEOF
		#!/usr/bin/env bash
		[[ " \$* " == *" -s "* ]] && { printf '%s\n' "The following NEW packages will be installed:" "  newpkg" "Inst chrome [1.0] (2.0 stable [amd64])" "Inst newpkg (1.0 stable [amd64])"; exit 0; }
		echo "\${APT_CONFIG:-none}" >> "$log"
	STUBEOF
	chmod +x "$STUB/apt-get"
	apt_operation_progress() { apt-get "$@"; }
	debug_log() { :; }
	DIALOG=read
	# An upgrade: the configuration stays.
	APT_CONFIG=safe PKG_INSTALL_FAST_APT_CONFIG=fast PKG_INSTALL_PLAN_FILE="$plan" pkg_install chrome newpkg
	[ "$(cat "$log")" = safe ]
	cat > "$STUB/apt-get" <<-STUBEOF
		#!/usr/bin/env bash
		[[ " \$* " == *" -s "* ]] && { printf '%s\n' "The following NEW packages will be installed:" "  newpkg" "Inst newpkg (1.0 stable [amd64])"; exit 0; }
		echo "\${APT_CONFIG:-none}" >> "$log"
	STUBEOF
	: > "$log"
	APT_CONFIG=safe PKG_INSTALL_FAST_APT_CONFIG=fast PKG_INSTALL_PLAN_FILE="$plan" pkg_install newpkg
	[ "$(cat "$log")" = fast ]
	# No recorded plan: the configuration stays.
	: > "$log"
	APT_CONFIG=safe PKG_INSTALL_FAST_APT_CONFIG=fast pkg_install newpkg
	[ "$(cat "$log")" = safe ]
}

@test "pkg_install: the simulation keeps --allow-downgrades" {
	local log="$BATS_TEST_TMPDIR/apt.log"
	cat > "$STUB/apt-get" <<-STUBEOF
		#!/usr/bin/env bash
		echo "\$*" >> "$log"
	STUBEOF
	chmod +x "$STUB/apt-get"
	apt_operation_progress() { :; }
	debug_log() { :; }
	DIALOG=read
	pkg_install --allow-downgrades -o Dpkg::Options::="--force-confold" newpkg
	grep -q -- "-s -y install --allow-downgrades newpkg" "$log"
}
