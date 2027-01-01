# shellcheck shell=bash
# SPDX-License-Identifier: Apache-2.0
#
# common.sh: shared by the runner test scripts. SOURCED, never run on its own. The caller sets HERE
# (this directory) first.
#
# It gives each test script:
#   T                 a private temp directory under tests/runner (ra-test.XXXXXXXX), removed when
#                     the script ends, also on INT, TERM and HUP
#   ok, bad, check, check_not, rc_is     the assertion helpers; PASS and FAIL hold the counts
#   wait_until SECONDS CMD...            poll CMD until it succeeds or the deadline passes
#   wait_for_path PATH [SECONDS]         wait_until for a path to exist
#
# Temp directories live beside the tests on purpose (a system temp directory may be small or mounted
# noexec). They are ignored by git. A run that was killed outright cannot clean up, so each directory
# records the process that owns it and the next run removes directories whose owner is gone. A
# directory with no owner record (made by an older harness) is left alone.

# Tests load the extractor as a module; without this Python would write a __pycache__ directory
# into the runner source folder under test.
export PYTHONDONTWRITEBYTECODE=1

PASS=0 FAIL=0
OUT=""

_ra_test_start_time() { # PID -> field 22 of /proc/PID/stat, or nothing
    local line
    local -a fields
    IFS= read -r line 2>/dev/null <"/proc/$1/stat" || return 1
    read -r -a fields <<<"${line##*) }"
    printf '%s\n' "${fields[19]:-}"
}

_ra_test_sweep_stale() {
    local d pid start
    for d in "$HERE"/ra-test.*; do
        [ -d "$d" ] && [ ! -L "$d" ] && [ -f "$d/.owner" ] || continue
        read -r pid start <"$d/.owner" || continue
        [[ $pid =~ ^[1-9][0-9]*$ && $start =~ ^[0-9]+$ ]] || continue
        [ "$(_ra_test_start_time "$pid" 2>/dev/null || true)" != "$start" ] || continue
        chmod -R u+rwX -- "$d" 2>/dev/null || true
        rm -rf --one-file-system -- "$d"
    done
}

_ra_test_cleanup() {
    local rc=$?
    trap - EXIT INT TERM HUP
    # Stub loops that hold a job open poll for a release file and stop when their directory is gone,
    # so removing T also ends every helper process this run started.
    if [ -n "${T:-}" ] && [ -d "$T" ] && [ "$(dirname -- "$T")" = "$HERE" ]; then
        chmod -R u+rwX -- "$T" 2>/dev/null || true
        rm -rf --one-file-system -- "$T"
    fi
    exit "$rc"
}

_ra_test_sweep_stale
T="$(python3 -I -c 'import sys, tempfile; print(tempfile.mkdtemp(prefix="ra-test.", dir=sys.argv[1]))' "$HERE")"
printf '%s %s\n' "$$" "$(_ra_test_start_time "$$")" >"$T/.owner"
trap _ra_test_cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

ok() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; }
# check NAME CMD...   passes when CMD succeeds
check() { local n="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$n"; else bad "$n"; fi; }
# check_not NAME CMD...   passes when CMD FAILS (used for negative cases that prove a guard bites)
check_not() { local n="$1"; shift; if "$@" >/dev/null 2>&1; then bad "$n"; else ok "$n"; fi; }
# rc_is NAME EXPECTED CMD...  passes when CMD exits with EXPECTED; output is kept in $OUT
rc_is() {
    local n="$1" want="$2" rc
    shift 2
    OUT="$("$@" 2>&1)"
    rc=$?
    if [ "$rc" -eq "$want" ]; then
        ok "$n (exit $rc)"
    else
        bad "$n (exit $rc, wanted $want)"
        printf '%s\n' "$OUT" | sed 's/^/  | /'
    fi
}

# wait_until SECONDS CMD...   A deadline on the clock, not a count of sleeps: a loaded machine makes
# each poll slower, and a fixed number of polls then gives up while the thing waited for is still on
# its way. The wait ends the moment CMD succeeds, so a generous deadline costs nothing when it does.
RA_TEST_WAIT="${RA_TEST_WAIT:-180}"
wait_until() {
    local deadline=$((SECONDS + $1))
    shift
    while ! "$@" >/dev/null 2>&1; do
        [ "$SECONDS" -lt "$deadline" ] || return 1
        sleep 0.05
    done
}
wait_for_path() { wait_until "${2:-$RA_TEST_WAIT}" test -e "$1"; }
