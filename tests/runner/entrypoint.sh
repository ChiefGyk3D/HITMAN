#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Focused tests for runner/ra-runner-entrypoint and runner/ra-runner-sweep (agent-47#37):
#   - the request and command checks use no large counted regex repetition (memory),
#   - environment values never reach the entrypoint from the SSH or process environment,
#   - a failed command decode leaves no admission record and no command file,
#   - the sweep fails closed and skips a job that a run holds.
# Plain bash, stubs for podman and timeout, nothing here changes the machine it runs on.
#
#   bash tests/runner/entrypoint.sh     (RUNNER_DIR=/path/to/copy to prove a revert)

set -u
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd -- "$HERE/../.." && pwd)"
RUNNER_DIR="${RUNNER_DIR:-$REPO/bladerunner/runner}"
# shellcheck source=common.sh
. "$HERE/common.sh"

EP_PROD="$RUNNER_DIR/ra-runner-entrypoint"
SWEEP="$RUNNER_DIR/ra-runner-sweep"
STUB="$T/stub"
mkdir -p "$STUB" "$T/runtime"
# podman logs its calls; timeout just succeeds, so a run reaches its end without a container.
cat >"$STUB/podman" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >>"$T/podman.log"
if [ "\${PODMAN_PS_FAIL:-0}" = 1 ] && [ "\$1" = ps ]; then echo "podman: ps failed" >&2; exit 125; fi
exit 0
EOF
printf '#!/bin/sh\nexit 0\n' >"$STUB/timeout"
# stat: every file looks root owned and not group or world writable, so the admission defaults marker
# and its directory chain pass.
cat >"$STUB/stat" <<'EOF'
#!/bin/sh
if [ "$1" = -c ] && [ "$2" = %u ]; then echo 0; exit 0; fi
if [ "$1" = -c ] && [ "$2" = %a ]; then echo 755; exit 0; fi
exec /usr/bin/stat "$@"
EOF
chmod +x "$STUB/podman" "$STUB/timeout" "$STUB/stat"
# $STUB is also the BIN directory of the entrypoint copy (tools called by absolute path): the real tools, linked in
for tool in realpath dirname ls grep getent id cut env awk; do ln -sf "$(command -v "$tool")" "$STUB/$tool"; done
: >"$T/podman.log"
DEFAULTS="$T/defaults/admission.defaults"
mkdir -p "$T/defaults"
: >"$DEFAULTS"
chmod 0644 "$DEFAULTS"
# Keep production settings intact in the trust tests. Redirect all paths into the sandbox.
CONF="$T/ra-runner.conf"
NOCONFIG="$T/no-such-admission.conf"
EPCONF="$T/entrypoint-conf"
sed -e "s|/etc/ra-runner/admission.conf|$NOCONFIG|" -e "s|/etc/ra-runner/admission.defaults|$DEFAULTS|" \
    -e "s|^BIN=.*\$|BIN=$STUB|" -e "s|/etc/ra-runner.conf|$CONF|g" \
    -e "s|/srv/ra-runner|$T/default-base|g" "$EP_PROD" >"$EPCONF"
chmod +x "$EPCONF"
export XDG_RUNTIME_DIR="$T/runtime"
configured() {
    env -u RA_BASE -u RA_ADMISSION_CONFIG PATH="$STUB:$PATH" "$@" bash "$EPCONF"
}
check_not "env: no test variables in the shipped entrypoint" grep -n 'RA_TEST_' "$EP_PROD"
FORGED_BASE="$T/envforged"
mkdir -p "$T/default-base/jobs" "$FORGED_BASE/jobs/c000000000000099"
rc_is "env: the former switch cannot enable a forged base" 0 \
    configured RA_TEST_ALLOW_ENV=1 RA_BASE="$FORGED_BASE" SSH_ORIGINAL_COMMAND="exists c000000000000099"
check "env: the forged job stays invisible" grep -qx gone <<<"$OUT"
FORGED_ADMISSION="$T/forged-admission.conf"
printf 'RA_UNKNOWN_FORGED=1\n' >"$FORGED_ADMISSION"
chmod 0644 "$FORGED_ADMISSION"
rc_is "env: a forged RA_ADMISSION_CONFIG in the environment is ignored" 0 \
    configured RA_ADMISSION_CONFIG="$FORGED_ADMISSION" SSH_ORIGINAL_COMMAND=ping
EPCONF_STRICT="$T/entrypoint-conf-strict"
sed -e "s|$NOCONFIG|$FORGED_ADMISSION|" "$EPCONF" >"$EPCONF_STRICT"
chmod +x "$EPCONF_STRICT"
rc_is "env: forged RA_ADMISSION_CONFIG pointing at admission.defaults cannot bypass host admission.conf" 2 \
    env -u RA_BASE PATH="$STUB:$PATH" RA_ADMISSION_CONFIG="$DEFAULTS" SSH_ORIGINAL_COMMAND=ping bash "$EPCONF_STRICT"

# Other tests supply per-request settings and simulated procfs only in this copy.
EP="$T/entrypoint"
sed -e '/# seam:settings$/c\HOST_SETTINGS=()' -e '/# seam:proc$/c\PROC_ROOT="${RA_PROC_ROOT:-/proc}"' \
    -e '/# seam:admission$/c\ADMISSION_CONFIG="${RA_ADMISSION_CONFIG:-/etc/ra-runner/admission.conf}"' \
    -e "s|$CONF|$T/no-host.conf|g" "$EPCONF" >"$EP"
grep -qxF 'HOST_SETTINGS=()' "$EP" || { bad "entrypoint: missing settings seam"; exit 1; }
grep -qxF 'ADMISSION_CONFIG="${RA_ADMISSION_CONFIG:-/etc/ra-runner/admission.conf}"' "$EP" || { bad "entrypoint: missing admission seam"; exit 1; }
chmod +x "$EP"
new_base() { mkdir -p "$T/$1/jobs" "$T/$1/locks"; printf '%s\n' "$T/$1"; }
new_job() { mkdir -p "$1/jobs/$2/src" "$1/jobs/$2/deps" "$1/jobs/$2/cache" "$1/jobs/$2/host"; }
# ep BASE REQUEST   run one request through the entrypoint copy
ep() {
    local base="$1"
    shift
    env PATH="$STUB:$PATH" RA_BASE="$base" RA_ADMISSION_CONFIG="$NOCONFIG" SSH_ORIGINAL_COMMAND="$*" bash "$EP"
}
# ep_small BASE REQUEST   the same, under a 200 MB address-space limit (a counted regex repetition of
# thousands does not fit: glibc compiles it into about 1 GB)
ep_small() {
    local base="$1"
    shift
    (
        ulimit -v 200000
        ep "$base" "$@"
    )
}
pad() { # PREFIX TOTAL_LENGTH: the prefix padded with spaces to exactly that many characters
    local prefix="$1" total="$2"
    printf '%s%*s' "$prefix" $((total - ${#prefix})) ''
}
outcase() { # NAME PATTERN: $OUT must contain the pattern
    case "$OUT" in *"$2"*) ok "$1" ;; *) bad "$1 ($OUT)" ;; esac
}

# ======================= 1. memory: no large counted repetition =============================================
BASE1="$(new_base mem)"
ID=a000000000000001
new_job "$BASE1" "$ID"
rc_is "request: a normal request passes under 200 MB" 0 ep_small "$BASE1" "exists $ID"
rc_is "request: exactly 8000 characters passes under 200 MB" 0 ep_small "$BASE1" "$(pad "exists $ID" 8000)"
outcase "request: the 8000 character request ran" present
rc_is "request: 8001 characters is refused under 200 MB" 2 ep_small "$BASE1" "$(pad "exists $ID" 8001)"
outcase "request: 8001 characters keeps the refusal message" "refused: characters outside the allowed set"
rc_is "request: one character is inside the limit" 2 ep_small "$BASE1" x
outcase "request: 1 character reaches the verb check" "refused: unknown request"
rc_is "request: empty is refused as interactive use" 2 ep_small "$BASE1" ""
outcase "request: 0 characters keeps its message" "interactive use is not allowed"
rc_is "request: an invalid character is refused" 2 ep_small "$BASE1" "exists $ID;id"
outcase "request: invalid character keeps the refusal message" "refused: characters outside the allowed set"
rc_is "request: a newline is refused" 2 ep_small "$BASE1" "exists $ID"$'\n'"x"

b64_seq=0
b64_run() { # B64 ; runs a fresh job under the 200 MB limit
    local b64="$1" id
    b64_seq=$((b64_seq + 1))
    id="$(printf 'b%015d' "$b64_seq")"
    new_job "$BASE1" "$id"
    ep_small "$BASE1" "run $id 3.11 1 1g 5 0 0 $b64"
}
A6000="$(printf 'A%.0s' $(seq 1 6000))"
rc_is "command: 6000 characters passes under 200 MB" 0 b64_run "$A6000"
rc_is "command: 6001 characters is refused" 2 b64_run "${A6000}A"
outcase "command: 6001 characters keeps the refusal message" "refused: bad command encoding"
rc_is "command: 4 characters passes" 0 b64_run "AAAA"
rc_is "command: 3 characters is refused" 2 b64_run "AAA"
outcase "command: 3 characters keeps the refusal message" "refused: bad command encoding"
rc_is "command: an invalid character is refused" 2 b64_run "AA-A"
outcase "command: invalid character keeps the refusal message" "refused: bad command encoding"

# The guard bites: the old pattern really does not fit in 200 MB (negative case for the limit itself).
check_not "memory guard: a counted {1,8000} class does not compile under 200 MB" \
    bash -c 'ulimit -v 200000; re="^[A-Za-z0-9 _.=:/+-]{1,8000}\$"; [[ "exists a000000000000001" =~ $re ]]'

# ======================= 2. environment trust ================================================================
# RA_BASE, RA_IMAGE, RA_NET_MODE, RA_ARCHIVE_EXTRACT and RA_MAX_ACTIVE_* come only from /etc/ra-runner.conf.
REAL_BASE="$(new_base envreal)"
printf 'RA_BASE=%s\n' "$REAL_BASE" >"$CONF"
new_job "$REAL_BASE" c000000000000001
rc_is "env: a forged RA_BASE is ignored (the conf base is used)" 0 \
    configured RA_BASE="$FORGED_BASE" SSH_ORIGINAL_COMMAND="exists c000000000000001"
outcase "env: the job under the conf base was seen" present
# No base in the conf: a forged RA_BASE must not stand in for it.
printf '# no base\n' >"$CONF"
new_job "$FORGED_BASE" c000000000000099
configured RA_BASE="$FORGED_BASE" SSH_ORIGINAL_COMMAND="exists c000000000000099" >"$T/forged-base.out" 2>&1
check_not "env: a forged RA_BASE is not used when the conf names none" grep -qx present "$T/forged-base.out"
rm -f "$CONF"
rc_is "env: the fixture copy accepts its base" 0 ep "$FORGED_BASE" "exists c000000000000099"
outcase "env: the fixture job is visible in the copy" present
printf 'RA_BASE=%s\n' "$REAL_BASE" >"$CONF"
rc_is "env: a nonnumeric switch value is ignored" 0 \
    configured RA_TEST_ALLOW_ENV=yes RA_BASE="$FORGED_BASE" SSH_ORIGINAL_COMMAND="exists c000000000000001"
outcase "env: switch=yes still reads the conf base" present
# A forged RA_IMAGE never reaches podman (the conf names no image: the compiled-in default is used).
: >"$T/podman.log"
configured RA_IMAGE=localhost/forged-image:1 SSH_ORIGINAL_COMMAND=ping >/dev/null 2>&1
check "env: the default image is used" grep -q 'localhost/ra-runner:2' "$T/podman.log"
check_not "env: a forged RA_IMAGE never reaches podman" grep -q 'forged-image' "$T/podman.log"
# The conf may name the image.
: >"$T/podman.log"
printf 'RA_BASE=%s\nRA_IMAGE=localhost/conf-image:1\n' "$REAL_BASE" >"$CONF"
configured RA_IMAGE=localhost/forged-image:1 SSH_ORIGINAL_COMMAND=ping >/dev/null 2>&1
check "env: an image named in the conf is used" grep -q 'localhost/conf-image:1' "$T/podman.log"
# A forged RA_MAX_ACTIVE_JOBS=1 would refuse the upload beside one retained job; the default 32 does not.
printf 'RA_BASE=%s\n' "$REAL_BASE" >"$CONF"
printf 'x' >"$T/one-byte.tar"
rc_is "env: a forged RA_MAX_ACTIVE_JOBS is ignored" 2 \
    configured RA_MAX_ACTIVE_JOBS=1 SSH_ORIGINAL_COMMAND="put c000000000000002" </dev/null
outcase "env: put reached the archive check, not the active-job cap" "empty archive"
rc_is "env: the same RA_MAX_ACTIVE_JOBS=1 is honored in the fixture copy" 75 \
    env PATH="$STUB:$PATH" RA_BASE="$REAL_BASE" RA_MAX_ACTIVE_JOBS=1 RA_ADMISSION_CONFIG="$NOCONFIG" SSH_ORIGINAL_COMMAND="put c000000000000003" bash "$EP" </dev/null
# A forged RA_ARCHIVE_EXTRACT is never executed.
printf '#!/bin/sh\ntouch "%s/forged-extract-ran"\nexit 0\n' "$T" >"$T/forged-extract"
chmod +x "$T/forged-extract"
rm -f "$T/forged-extract-ran"
printf 'x' | configured RA_ARCHIVE_EXTRACT="$T/forged-extract" SSH_ORIGINAL_COMMAND="put c000000000000004 1" >/dev/null 2>&1
check_not "env: a forged RA_ARCHIVE_EXTRACT is never run" test -e "$T/forged-extract-ran"
# NET_MODE: only pasta or slirp4netns with loopback off reaches --network.
for mode in pasta 'slirp4netns:allow_host_loopback=false'; do
    printf 'RA_BASE=%s\nRA_NET_MODE=%q\n' "$REAL_BASE" "$mode" >"$CONF"
    new_job "$REAL_BASE" c000000000000005
    : >"$T/timeout.log"
    rc_is "net mode: $mode is accepted" 0 configured SSH_ORIGINAL_COMMAND="run c000000000000005 3.11 1 1g 5 0 1 $(printf 'exit 0\n' | base64 -w0)"
done
for mode in host slirp4netns:allow_host_loopback=true 'pasta --x' 'bridge' 'slirp4netns' 'none'; do
    printf 'RA_BASE=%s\nRA_NET_MODE=%q\n' "$REAL_BASE" "$mode" >"$CONF"
    new_job "$REAL_BASE" c000000000000006
    rc_is "net mode: '$mode' from the conf is refused" 2 configured SSH_ORIGINAL_COMMAND="run c000000000000006 3.11 1 1g 5 0 1 $(printf 'exit 0\n' | base64 -w0)"
    outcase "net mode: '$mode' refused with its message" "refused: invalid network mode"
done
rc_is "net mode: a bad mode is refused even for ping" 2 configured SSH_ORIGINAL_COMMAND=ping
printf 'RA_BASE=%s\n' "$REAL_BASE" >"$CONF"
rc_is "net mode: a forged bad mode in the environment is ignored" 0 \
    configured RA_NET_MODE=host SSH_ORIGINAL_COMMAND="exists c000000000000001"

# ======================= 3. admission slot: a failed command decode leaves nothing behind ====================
BASE3="$(new_base slot)"
ID3=d000000000000001
new_job "$BASE3" "$ID3"
GOOD="$(printf 'exit 0\n' | base64 -w0)"
running_count() { find "$BASE3/locks/running" -type f 2>/dev/null | wc -l; }
rc_is "slot: malformed base64 is refused" 2 ep "$BASE3" "run $ID3 3.11 1 1g 5 0 0 AAAAA"
outcase "slot: malformed base64 keeps its message" "refused: command is not valid base64"
check "slot: malformed base64 leaves no admission record" test "$(running_count)" -eq 0
check "slot: malformed base64 leaves no command file" test ! -e "$BASE3/jobs/$ID3/host/command.sh"
rc_is "slot: a retry is not refused with 'command path already exists'" 0 ep "$BASE3" "run $ID3 3.11 1 1g 5 0 0 $GOOD"
check "slot: the retry leaves no admission record either" test "$(running_count)" -eq 0
# Cleanup must never delete a command file this run did not create.
ID3B=d000000000000002
new_job "$BASE3" "$ID3B"
printf 'someone else\n' >"$BASE3/jobs/$ID3B/host/command.sh"
rc_is "slot: an existing command file is refused" 2 ep "$BASE3" "run $ID3B 3.11 1 1g 5 0 0 $GOOD"
outcase "slot: existing command file keeps its message" "refused: command path already exists"
check "slot: the refused run did not delete the other command file" test "$(cat "$BASE3/jobs/$ID3B/host/command.sh")" = "someone else"
check "slot: the refused run left no admission record" test "$(running_count)" -eq 0

# ======================= 4. sweep: fail closed, and never remove a job a run holds ===========================
BASE4="$(new_base sweep)"
SWEEPID1=e000000000000001
SWEEPID2=e000000000000002
sweep() { # extra env...; sweeps jobs older than 3 hours
    env PATH="$STUB:$PATH" RA_BASE="$BASE4" "$@" bash "$SWEEP" 3
}
old_job() { # ID: a job directory that is older than the sweep age
    new_job "$BASE4" "$1"
    touch -d '5 hours ago' "$BASE4/jobs/$1"
}
old_job "$SWEEPID1"
OUT="$(sweep PODMAN_PS_FAIL=1 2>"$T/sweep-psfail.err")"
sweep_rc=$?
check "sweep: a failing podman ps keeps the job (fail closed)" test -d "$BASE4/jobs/$SWEEPID1"
check "sweep: a failing podman ps exits nonzero" test "$sweep_rc" -ne 0
check "sweep: the podman error stays visible" grep -q 'podman: ps failed' "$T/sweep-psfail.err"
rc_is "sweep: with podman working the same job is removed" 0 sweep
check "sweep: the old job is gone after a clean sweep" test ! -e "$BASE4/jobs/$SWEEPID1"

old_job "$SWEEPID2"
mkdir -p "$BASE4/locks"
exec {heldfd}>"$BASE4/locks/job-$SWEEPID2.lock"
flock -n "$heldfd"
rc_is "sweep: a job whose lock is held is skipped without error" 0 sweep
check "sweep: the job with a held lock is kept" test -d "$BASE4/jobs/$SWEEPID2"
exec {heldfd}>&-
rc_is "sweep: once the lock is free the job is removed" 0 sweep
check "sweep: the job is removed after the lock is released" test ! -e "$BASE4/jobs/$SWEEPID2"
check "sweep: its lock file is removed with it" test ! -e "$BASE4/locks/job-$SWEEPID2.lock"

# A run holds the per-job lock from just after its job directory check until it exits.
HOLDSTUB="$T/hold-stub"
mkdir -p "$HOLDSTUB"
cat >"$HOLDSTUB/timeout" <<EOF
#!/bin/sh
while [ ! -e "$T/hold-release" ] && [ -d "$T" ]; do sleep 0.05; done
exit 0
EOF
chmod +x "$HOLDSTUB/timeout"
RUNID=e000000000000003
old_job "$RUNID"
env PATH="$HOLDSTUB:$STUB:$PATH" RA_BASE="$BASE4" RA_ADMISSION_CONFIG="$NOCONFIG" \
    SSH_ORIGINAL_COMMAND="run $RUNID 3.11 1 1g 5 0 0 $GOOD" bash "$EP" </dev/null >"$T/hold-run.out" 2>&1 &
HOLD_PID=$!
held_run_started() { grep -q 'phase 2' "$T/hold-run.out"; }
check "run lock: the held run reached its command phase" wait_until "$RA_TEST_WAIT" held_run_started
check_not "run lock: the lock is taken while the run is in flight" flock -n "$BASE4/locks/job-$RUNID.lock" true
rc_is "run lock: the sweep leaves a job that a run holds" 0 sweep
check "run lock: the job of a running run is kept" test -d "$BASE4/jobs/$RUNID"
# R1-02: rm takes the same lock without waiting and changes nothing while a run holds it.
rc_is "rm lock: rm is refused as busy while a run holds the job" 75 ep "$BASE4" "rm $RUNID"
outcase "rm lock: the refusal says busy" "busy"
check "rm lock: the job directory is still there" test -d "$BASE4/jobs/$RUNID"
check "rm lock: the run's lock file is still there" test -e "$BASE4/locks/job-$RUNID.lock"
touch "$T/hold-release"
wait "$HOLD_PID"
check "run lock: the lock is free once the run has exited" flock -n "$BASE4/locks/job-$RUNID.lock" true
rc_is "rm lock: after the run exits rm succeeds" 0 ep "$BASE4" "rm $RUNID"
check "rm lock: the job directory is gone after rm" test ! -e "$BASE4/jobs/$RUNID"

# ======================= R1-03. get: refuse over the cap, never cut a stream ====================================
BASE6="$(new_base get)"
GETID=f000000000000001
new_job "$BASE6" "$GETID"
head -c 30000 /dev/urandom >"$BASE6/jobs/$GETID/src/res.bin"
GET_SIZE="$(tar -C "$BASE6/jobs/$GETID/src" -cf - -- res.bin | wc -c)"
get_with_cap() { # CAP ; stdout is the stream, stderr goes to $T/get.err
    env PATH="$STUB:$PATH" RA_BASE="$BASE6" RA_ADMISSION_CONFIG="$NOCONFIG" RA_MAX_GET_BYTES="$1" \
        SSH_ORIGINAL_COMMAND="get $GETID res.bin" bash "$EP" >"$T/get.out" 2>"$T/get.err"
}
get_with_cap $((GET_SIZE + 1))
get_rc=$?
check "get: a result under the cap succeeds" test "$get_rc" -eq 0
check "get: a result under the cap is a valid, complete archive" bash -c 'tar -tf "$1" | grep -qx res.bin && [ "$(tar -xOf "$1" | wc -c)" -eq 30000 ]' _ "$T/get.out"
get_with_cap "$GET_SIZE"
get_rc=$?
check "get: a result exactly at the cap is accepted" test "$get_rc" -eq 0
check "get: the exact-cap stream is the whole archive" test "$(wc -c <"$T/get.out")" -eq "$GET_SIZE"
get_with_cap $((GET_SIZE - 1))
get_rc=$?
check "get: a result one byte over the cap is refused (exit 2)" test "$get_rc" -eq 2
check "get: the over-cap refusal sends no partial stream" test ! -s "$T/get.out"
check "get: the over-cap refusal says why" grep -q 'refused: result is over the download cap' "$T/get.err"

# R2-01: the measuring pass stops at cap+1, so a huge sparse file is refused quickly, and nothing is streamed.
SPARSE=f000000000000002
new_job "$BASE6" "$SPARSE"
truncate -s 20G "$BASE6/jobs/$SPARSE/src/sparse.bin"
sparse_get() { # CAP ; bounded so a regression fails fast instead of reading 20 GB
    /usr/bin/timeout 30 env PATH="$STUB:$PATH" RA_BASE="$BASE6" RA_ADMISSION_CONFIG="$NOCONFIG" RA_MAX_GET_BYTES="$1" \
        SSH_ORIGINAL_COMMAND="get $SPARSE sparse.bin" bash "$EP" >"$T/sparse.out" 2>"$T/sparse.err"
}
SPARSE_T0=$SECONDS
sparse_get 1048576
sparse_rc=$?
SPARSE_SECS=$((SECONDS - SPARSE_T0))
check "get sparse: a 20 GB sparse result is refused (exit 2, not a timeout)" test "$sparse_rc" -eq 2
check "get sparse: the refusal came within 8 seconds" test "$SPARSE_SECS" -lt 8
check "get sparse: nothing was streamed" test ! -s "$T/sparse.out"
check "get sparse: the refusal says why" grep -q 'refused: result is over the download cap' "$T/sparse.err"
rm -f -- "$BASE6/jobs/$SPARSE/src/sparse.bin"
# The whole get has a time limit (RA_GET_TIMEOUT, from the conf): one that is not a number is refused.
rc_is "get timeout: an invalid RA_GET_TIMEOUT is refused" 2 \
    env PATH="$STUB:$PATH" RA_BASE="$BASE6" RA_ADMISSION_CONFIG="$NOCONFIG" RA_GET_TIMEOUT=0 SSH_ORIGINAL_COMMAND="get $GETID res.bin" bash "$EP"
rc_is "get timeout: a valid RA_GET_TIMEOUT still serves a result" 0 \
    env PATH="$STUB:$PATH" RA_BASE="$BASE6" RA_ADMISSION_CONFIG="$NOCONFIG" RA_GET_TIMEOUT=30 SSH_ORIGINAL_COMMAND="get $GETID res.bin" bash "$EP"

# R2-02: get holds the per-job lock for the whole operation, and the streamed archive can never exceed the cap
# even when the file changes after it was measured.
GETLOCK=f000000000000003
new_job "$BASE6" "$GETLOCK"
printf 'data\n' >"$BASE6/jobs/$GETLOCK/src/r.txt"
mkdir -p "$BASE6/locks"
exec {getlockfd}>"$BASE6/locks/job-$GETLOCK.lock"
flock -n "$getlockfd"
get_lock() {
    env PATH="$STUB:$PATH" RA_BASE="$BASE6" RA_ADMISSION_CONFIG="$NOCONFIG" SSH_ORIGINAL_COMMAND="get $GETLOCK r.txt" bash "$EP" >"$T/getlock.out" 2>"$T/getlock.err"
}
get_lock
getlock_rc=$?
check "get lock: a get is refused busy (exit 75) while a run holds the job" test "$getlock_rc" -eq 75
check "get lock: the busy refusal streams nothing" test ! -s "$T/getlock.out"
exec {getlockfd}>&-
get_lock
getlock_rc=$?
check "get lock: after release the same get succeeds" test "$getlock_rc" -eq 0
check "get lock: and holds no lock afterwards" flock -n "$BASE6/locks/job-$GETLOCK.lock" true
# A tar shim: the first call is the real tar; every later call appends 100 KB after the archive, as if the
# file had grown between the measuring pass and the stream.
GROWSTUB="$T/grow-stub"
mkdir -p "$GROWSTUB"
cat >"$GROWSTUB/tar" <<EOF
#!/bin/sh
n=\$(cat "$T/tar-calls" 2>/dev/null || echo 0)
echo \$((n + 1)) >"$T/tar-calls"
/usr/bin/tar "\$@" || exit \$?
[ "\$n" -eq 0 ] || head -c 100000 /dev/zero
EOF
chmod +x "$GROWSTUB/tar"
rm -f "$T/tar-calls"
env PATH="$GROWSTUB:$STUB:$PATH" RA_BASE="$BASE6" RA_ADMISSION_CONFIG="$NOCONFIG" RA_MAX_GET_BYTES="$GET_SIZE" \
    SSH_ORIGINAL_COMMAND="get $GETID res.bin" bash "$EP" >"$T/grow.out" 2>"$T/grow.err"
grow_rc=$?
check "get grow: a result that grew after the measurement is aborted (nonzero)" test "$grow_rc" -ne 0
check "get grow: the output never exceeds the cap" test "$(wc -c <"$T/grow.out")" -le "$GET_SIZE"
check "get grow: the abort says why" grep -q 'changed while it was read' "$T/grow.err"

# R3-04: a time limit in the streaming pass is a busy timeout (75), not "the result changed" (1). A tar shim whose
# second call writes the archive and then stalls past RA_GET_TIMEOUT.
SLOWTAR="$T/slowtar-stub"
mkdir -p "$SLOWTAR"
cat >"$SLOWTAR/tar" <<EOF
#!/bin/sh
n=\$(cat "$T/slowtar-calls" 2>/dev/null || echo 0)
echo \$((n + 1)) >"$T/slowtar-calls"
/usr/bin/tar "\$@" || exit \$?
[ "\$n" -eq 0 ] || sleep 30
EOF
chmod +x "$SLOWTAR/tar"
rm -f "$T/slowtar-calls"
SLOWTAR_T0=$SECONDS
/usr/bin/timeout 40 env PATH="$SLOWTAR:$STUB:$PATH" RA_BASE="$BASE6" RA_ADMISSION_CONFIG="$NOCONFIG" RA_GET_TIMEOUT=2 \
    SSH_ORIGINAL_COMMAND="get $GETID res.bin" bash "$EP" >"$T/slowtar.out" 2>"$T/slowtar.err"
slowtar_rc=$?
check "get timeout: a stalled streaming pass exits 75 (busy), not 1 (rc $slowtar_rc)" test "$slowtar_rc" -eq 75
check "get timeout: the message says the get timed out" grep -q 'get timed out' "$T/slowtar.err"
check "get timeout: the output stays within the cap" test "$(wc -c <"$T/slowtar.out")" -le "$GET_SIZE"
check "get timeout: it ended near the limit (took $((SECONDS - SLOWTAR_T0))s)" test $((SECONDS - SLOWTAR_T0)) -le 12

# ======================= R1-01. put: an idle or overlong upload is released ======================================
BASE7="$(new_base put)"
mkdir -p "$T/up-src"
printf 'hello\n' >"$T/up-src/a.txt"
tar -C "$T/up-src" -cf "$T/up.tar" a.txt
UP_SIZE="$(wc -c <"$T/up.tar")"
mkfifo "$T/stall.fifo"
exec {stallfd}<>"$T/stall.fifo"   # a writer that never sends and never closes
stalled_put() { # ID IDLE TOTAL
    env PATH="$STUB:$PATH" RA_BASE="$BASE7" RA_ADMISSION_CONFIG="$NOCONFIG" \
        RA_ARCHIVE_EXTRACT="$RUNNER_DIR/ra-archive-extract" RA_UPLOAD_IDLE_TIMEOUT="$2" RA_UPLOAD_TOTAL_TIMEOUT="$3" \
        SSH_ORIGINAL_COMMAND="put $1 $UP_SIZE" bash "$EP" <"$T/stall.fifo"
}
STALL_T0=$SECONDS
rc_is "put timeout: a stalled upload hits the idle bound and exits busy" 75 stalled_put b000000000000001 1 100
outcase "put timeout: the idle refusal says timed out" "upload timed out"
STALL_SECS=$((SECONDS - STALL_T0))
check "put timeout: the idle bound ended it within seconds" test "$STALL_SECS" -lt 20
check "put timeout: no reservation is left" bash -c '[ -z "$(find "$1/locks/reservations" -type f 2>/dev/null)" ]' _ "$BASE7"
check "put timeout: no staging directory is left" bash -c '[ -z "$(find "$1/staging" -mindepth 1 2>/dev/null)" ]' _ "$BASE7"
check "put timeout: no job directory was published" test ! -e "$BASE7/jobs/b000000000000001"
STALL_T0=$SECONDS
rc_is "put timeout: a stalled upload hits the total bound and exits busy" 75 stalled_put b000000000000002 100 1
STALL_SECS=$((SECONDS - STALL_T0))
check "put timeout: the total bound ended it within seconds" test "$STALL_SECS" -lt 20
check "put timeout: the total bound leaves no reservation or staging directory" bash -c '[ -z "$(find "$1/locks/reservations" "$1/staging" -mindepth 1 2>/dev/null)" ]' _ "$BASE7"
exec {stallfd}>&-
rc_is "put timeout: a normal upload still works" 0 \
    env PATH="$STUB:$PATH" RA_BASE="$BASE7" RA_ADMISSION_CONFIG="$NOCONFIG" \
    RA_ARCHIVE_EXTRACT="$RUNNER_DIR/ra-archive-extract" RA_UPLOAD_IDLE_TIMEOUT=5 RA_UPLOAD_TOTAL_TIMEOUT=30 \
    SSH_ORIGINAL_COMMAND="put b000000000000003 $UP_SIZE" bash "$EP" <"$T/up.tar"
check "put timeout: the normal upload was published" test -f "$BASE7/jobs/b000000000000003/src/a.txt"
# R2-03: the idle bound means "no data for N seconds", not a rate floor per 16 MiB chunk. A steady sender at
# about 1 MB/s with an idle bound of 2 s completes; a true stall still ends quickly (above).
mkdir -p "$T/up6-src"
head -c 6000000 /dev/urandom >"$T/up6-src/big.bin"
tar -C "$T/up6-src" -cf "$T/up6.tar" big.bin
UP6_SIZE="$(wc -c <"$T/up6.tar")"
slow_sender() { # about 1 MB per second, never idle for more than a second
    local i=0
    while [ $((i * 1000000)) -lt "$UP6_SIZE" ]; do
        dd if="$T/up6.tar" bs=1000000 skip="$i" count=1 status=none
        i=$((i + 1))
        sleep 1
    done
}
slow_put() {
    slow_sender | /usr/bin/timeout 60 env PATH="$STUB:$PATH" RA_BASE="$BASE7" RA_ADMISSION_CONFIG="$NOCONFIG" \
        RA_ARCHIVE_EXTRACT="$RUNNER_DIR/ra-archive-extract" RA_UPLOAD_IDLE_TIMEOUT=2 RA_UPLOAD_TOTAL_TIMEOUT=120 \
        SSH_ORIGINAL_COMMAND="put b000000000000005 $UP6_SIZE" bash "$EP"
    return "${PIPESTATUS[1]}"
}
rc_is "put slow: a steady 1 MB/s sender with a 2 s idle bound completes" 0 slow_put
check "put slow: the slow upload was published whole" test "$(wc -c <"$BASE7/jobs/b000000000000005/src/big.bin")" -eq 6000000

rc_is "put timeout: an invalid bound in the conf is refused" 2 \
    env PATH="$STUB:$PATH" RA_BASE="$BASE7" RA_ADMISSION_CONFIG="$NOCONFIG" RA_UPLOAD_IDLE_TIMEOUT=0 SSH_ORIGINAL_COMMAND="put b000000000000004 $UP_SIZE" bash "$EP" </dev/null

# R2-04: the probe for an extra byte after a complete upload honors what is left of the total bound.
exec {holdfd}<>"$T/stall.fifo"
cat "$T/up.tar" >&"$holdfd"
PROBE_T0=$SECONDS
rc_is "put probe: a complete upload on an open stream ends with the total bound" 0 \
    /usr/bin/timeout 40 env PATH="$STUB:$PATH" RA_BASE="$BASE7" RA_ADMISSION_CONFIG="$NOCONFIG" \
    RA_ARCHIVE_EXTRACT="$RUNNER_DIR/ra-archive-extract" RA_UPLOAD_IDLE_TIMEOUT=20 RA_UPLOAD_TOTAL_TIMEOUT=3 \
    SSH_ORIGINAL_COMMAND="put b000000000000006 $UP_SIZE" bash "$EP" <"$T/stall.fifo"
PROBE_SECS=$((SECONDS - PROBE_T0))
exec {holdfd}>&-
check "put probe: it ended within the total bound plus a small margin, not the idle bound (took ${PROBE_SECS}s)" test "$PROBE_SECS" -le 5

# R3-03: when the total deadline is already spent by the time the upload is complete, the probe is skipped.
# A df stub that is slow only on its second call spends the deadline between the last read and the probe;
# a head stub logs every call, so a probe (head -c 1) would show.
SLOWSTUB="$T/slow-stub"
mkdir -p "$SLOWSTUB"
cat >"$SLOWSTUB/df" <<EOF
#!/bin/sh
n=\$(cat "$T/df-calls" 2>/dev/null || echo 0)
echo \$((n + 1)) >"$T/df-calls"
[ "\$n" -ne 2 ] || sleep 3
exec /usr/bin/df "\$@"
EOF
cat >"$SLOWSTUB/head" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >>"$T/slow-head.log"
exec /usr/bin/head "\$@"
EOF
chmod +x "$SLOWSTUB/df" "$SLOWSTUB/head"
rm -f "$T/df-calls" "$T/slow-head.log"
exec {holdfd}<>"$T/stall.fifo"
cat "$T/up.tar" >&"$holdfd"
rc_is "put expired: an upload that completes after its total deadline succeeds without waiting" 0 \
    /usr/bin/timeout 40 env PATH="$SLOWSTUB:$STUB:$PATH" RA_BASE="$BASE7" RA_ADMISSION_CONFIG="$NOCONFIG" \
    RA_ARCHIVE_EXTRACT="$RUNNER_DIR/ra-archive-extract" RA_UPLOAD_IDLE_TIMEOUT=20 RA_UPLOAD_TOTAL_TIMEOUT=1 \
    SSH_ORIGINAL_COMMAND="put b000000000000007 $UP_SIZE" bash "$EP" <"$T/stall.fifo"
exec {holdfd}>&-
check "put expired: the reader ran" grep -q -- '-c' "$T/slow-head.log"
check "put expired: no probe (head -c 1) was started after the deadline" bash -c '! grep -qx -- "-c 1" "$1"' _ "$T/slow-head.log"

# ======================= R2-05. a job lock that is a symlink is refused and never written through ================
BASE8="$(new_base lnk)"
LNKID=a100000000000001
new_job "$BASE8" "$LNKID"
printf 'r\n' >"$BASE8/jobs/$LNKID/src/r.txt"
mkdir -p "$BASE8/locks"
printf 'keep\n' >"$T/lock-target"
ln -s "$T/lock-target" "$BASE8/locks/job-$LNKID.lock"
LNKB64="$(printf 'exit 0\n' | base64 -w0)"
for req in "run $LNKID 3.11 1 1g 5 0 0 $LNKB64" "get $LNKID r.txt" "rm $LNKID"; do
    rc_is "lock link: '${req%% *}' is refused when the job lock is a symlink" 2 ep "$BASE8" "$req"
    outcase "lock link: '${req%% *}' says the lock is unsafe" "refused: unsafe job lock"
    check "lock link: '${req%% *}' did not write through the link" test "$(cat "$T/lock-target")" = keep
done
check "lock link: the job is still there after the refused rm" test -d "$BASE8/jobs/$LNKID"
mkdir -p "$BASE8/jobs"
touch -d '5 hours ago' "$BASE8/jobs/$LNKID"
env PATH="$STUB:$PATH" RA_BASE="$BASE8" bash "$SWEEP" 3 >"$T/lnk-sweep.out" 2>"$T/lnk-sweep.err"
lnk_rc=$?
check "lock link: the sweep keeps a job whose lock is a symlink" test -d "$BASE8/jobs/$LNKID"
check "lock link: the sweep exits nonzero for it" test "$lnk_rc" -ne 0
check "lock link: the sweep did not write through the link" test "$(cat "$T/lock-target")" = keep

# ======================= R3-01 / R3-02: a stalled upload costs ~no CPU and TERM leaves nothing behind ============
BASE9="$(new_base r3)"
proc_ppid() { # PID -> parent pid (field 4 of /proc/PID/stat, counted after the last closing parenthesis)
    local line
    local -a f
    IFS= read -r line <"/proc/$1/stat" 2>/dev/null || return 1
    read -r -a f <<<"${line##*) }"
    printf '%s\n' "${f[1]}"
}
proc_children() { # PID -> child pids, one per line
    local d pid pp
    for d in /proc/[0-9]*; do
        pid="${d#/proc/}"
        pp="$(proc_ppid "$pid")" || continue
        [ "$pp" = "$1" ] && printf '%s\n' "$pid"
    done
    return 0
}
proc_cpu_ticks() { # PID -> utime + stime + cutime + cstime (clock ticks): the process and the children it has reaped
    local line
    local -a f
    IFS= read -r line <"/proc/$1/stat" || return 1
    read -r -a f <<<"${line##*) }"
    printf '%s\n' $((f[11] + f[12] + f[13] + f[14]))
}
mkfifo "$T/r3.fifo"
exec {r3fd}<>"$T/r3.fifo"
env PATH="$STUB:$PATH" RA_BASE="$BASE9" RA_ADMISSION_CONFIG="$NOCONFIG" \
    RA_ARCHIVE_EXTRACT="$RUNNER_DIR/ra-archive-extract" RA_UPLOAD_IDLE_TIMEOUT=60 RA_UPLOAD_TOTAL_TIMEOUT=300 \
    SSH_ORIGINAL_COMMAND="put c000000000000001 $UP_SIZE" bash "$EP" <"$T/r3.fifo" >"$T/r3.out" 2>&1 &
R3_PID=$!
r3_reader_up() { [ -n "$(proc_children "$R3_PID")" ]; }
check "stall cpu: the stalled upload has a reader child" wait_until 30 r3_reader_up
R3_READER="$(proc_children "$R3_PID" | head -n 1)"
R3_T0="$(proc_cpu_ticks "$R3_PID")"
sleep 4
R3_T1="$(proc_cpu_ticks "$R3_PID")"
R3_USED=$((R3_T1 - R3_T0))
check "stall cpu: 4 s of stall cost under 0.25 s of CPU for the whole entrypoint tree (used $R3_USED ticks of 100/s)" test "$R3_USED" -le 25
# R3-02: TERM while the reader is blocked. No reader, staging directory or reservation may remain.
kill -TERM "$R3_PID"
r3_gone() { ! kill -0 "$R3_PID" 2>/dev/null; }
check "stall term: the entrypoint exits after TERM" wait_until 20 r3_gone
wait "$R3_PID" 2>/dev/null
check "stall term: the blocked reader is gone" bash -c '! kill -0 "$1" 2>/dev/null' _ "$R3_READER"
check "stall term: no staging directory is left" bash -c '[ -z "$(find "$1/staging" -mindepth 1 2>/dev/null)" ]' _ "$BASE9"
check "stall term: no reservation is left" bash -c '[ -z "$(find "$1/locks/reservations" -type f 2>/dev/null)" ]' _ "$BASE9"
exec {r3fd}>&-

# ======================= R4-01: no progress source -> refuse, never degrade ======================================
BASE10="$(new_base r4)"
mkdir -p "$T/noproc" "$T/halfproc/self"
printf 'rchar: 0\n' >"$T/halfproc/self/io"
printf '1000.00 1000.00\n' >"$T/halfproc/uptime"
mkfifo "$T/r4.fifo"
exec {r4fd}<>"$T/r4.fifo"
r4_put() { # PROC_ROOT ID ; the stream stays open and silent; bounded so a regression fails fast
    /usr/bin/timeout 20 env PATH="$STUB:$PATH" RA_BASE="$BASE10" RA_ADMISSION_CONFIG="$NOCONFIG" \
        RA_ARCHIVE_EXTRACT="$RUNNER_DIR/ra-archive-extract" RA_UPLOAD_IDLE_TIMEOUT=60 RA_UPLOAD_TOTAL_TIMEOUT=300 \
        RA_PROC_ROOT="$1" SSH_ORIGINAL_COMMAND="put $2 $UP_SIZE" bash "$EP" <"$T/r4.fifo"
}
R4_T0=$SECONDS
rc_is "progress: a missing progress source is refused before the upload is accepted" 2 r4_put "$T/noproc" d000000000000001
outcase "progress: the refusal says it cannot measure upload progress" "refused: cannot measure upload progress"
check "progress: the refusal was immediate (took $((SECONDS - R4_T0))s)" test $((SECONDS - R4_T0)) -le 5
check "progress: a refused upload leaves no reservation or staging directory" bash -c '[ -z "$(find "$1/locks/reservations" "$1/staging" -mindepth 1 2>/dev/null)" ]' _ "$BASE10"
# The entrypoint's own io file is readable but the reader's is not: refused once the reader exists, and released.
R4_T0=$SECONDS
rc_is "progress: an unreadable reader progress source is refused, not measured another way" 2 r4_put "$T/halfproc" d000000000000002
outcase "progress: that refusal says it cannot measure upload progress" "refused: cannot measure upload progress"
check "progress: that refusal came without waiting for the idle bound (took $((SECONDS - R4_T0))s)" test $((SECONDS - R4_T0)) -le 8
check "progress: that refusal released the reservation and staging directory" bash -c '[ -z "$(find "$1/locks/reservations" "$1/staging" -mindepth 1 2>/dev/null)" ]' _ "$BASE10"
check "progress: that refusal published no job" test ! -e "$BASE10/jobs/d000000000000002"
rc_is "progress: ping reports the progress source as present" 0 ep "$BASE10" ping
outcase "progress: ping line is present" "upload_progress=present"
rc_is "progress: ping reports a missing progress source" 0 env PATH="$STUB:$PATH" RA_BASE="$BASE10" RA_ADMISSION_CONFIG="$NOCONFIG" RA_PROC_ROOT="$T/noproc" SSH_ORIGINAL_COMMAND=ping bash "$EP"
outcase "progress: ping line is missing" "upload_progress=missing"
# R4-03: no wall-clock fallback. Without a readable uptime the upload is refused with its own message.
mkdir -p "$T/nouptime/self"
printf 'rchar: 0\n' >"$T/nouptime/self/io"
R4_T0=$SECONDS
rc_is "uptime: an unreadable uptime source is refused" 2 r4_put "$T/nouptime" d000000000000003
outcase "uptime: the refusal says it cannot read the system uptime" "refused: cannot read system uptime"
check "uptime: the refusal was immediate (took $((SECONDS - R4_T0))s)" test $((SECONDS - R4_T0)) -le 5
check "uptime: nothing is left behind" bash -c '[ -z "$(find "$1/locks/reservations" "$1/staging" -mindepth 1 2>/dev/null)" ]' _ "$BASE10"
rc_is "uptime: ping reports the progress source as missing without uptime" 0 env PATH="$STUB:$PATH" RA_BASE="$BASE10" RA_ADMISSION_CONFIG="$NOCONFIG" RA_PROC_ROOT="$T/nouptime" SSH_ORIGINAL_COMMAND=ping bash "$EP"
outcase "uptime: ping line is missing" "upload_progress=missing"
# R4-02: a pid that was recycled must never be signalled. bash reaps a finished background child at once (before
# wait), so its pid can in principle be reused; the reader's start time (field 22 of its stat) is recorded and
# checked before every signal. The helpers are cut out of the script and run against an unrelated process.
EP_FUNCS="$(sed -n '/^proc_starttime() {/,/^}/p;/^reader_alive() {/,/^}/p;/^stop_reader() {/,/^}/p' "$EP")"
check "recycled pid: the helpers were found in the script" test -n "$EP_FUNCS"
bash -c '
    PROC_ROOT=/proc
    eval "$1"
    other=$(sleep 60 >/dev/null 2>&1 & echo $!)   # not a child of this shell, like a recycled pid
    read -r line </proc/$other/stat
    read -r -a f <<<"${line##*) }"
    start=${f[19]}
    reader_pid=$other
    reader_start=$((start + 1))
    if reader_alive; then echo ALIVE-WRONG; else echo not-mine; fi
    stop_reader
    if kill -0 "$other" 2>/dev/null; then echo untouched; else echo KILLED; fi
    reader_pid=$other
    reader_start=$start
    if reader_alive; then echo mine; else echo MINE-WRONG; fi
    stop_reader
    for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$other" 2>/dev/null || break; sleep 0.1; done
    if reader_alive; then echo ALIVE-AFTER-STOP; else echo gone; fi
    kill "$other" 2>/dev/null || true
' _ "$EP_FUNCS" >"$T/recycled.out" 2>&1
check "recycled pid: a process with another start time is not the reader" grep -qx not-mine "$T/recycled.out"
check "recycled pid: no signal reaches it" grep -qx untouched "$T/recycled.out"
check "recycled pid: the real reader is recognized" grep -qx mine "$T/recycled.out"
check "recycled pid: the right reader is stopped by stop_reader and is then gone" grep -qx gone "$T/recycled.out"
exec {r4fd}>&-

# ======================= R4-04: 32 concurrent stalled uploads stay under a CPU budget ============================
BASE11="$(new_base many)"
many_pids=()
many_fds=()
for n in $(seq 1 32); do
    mkfifo "$T/many-$n.fifo"
    exec {mfd}<>"$T/many-$n.fifo"
    many_fds+=("$mfd")
    env PATH="$STUB:$PATH" RA_BASE="$BASE11" RA_ADMISSION_CONFIG="$NOCONFIG" RA_MAX_ACTIVE_JOBS=64 \
        RA_ARCHIVE_EXTRACT="$RUNNER_DIR/ra-archive-extract" RA_UPLOAD_IDLE_TIMEOUT=60 RA_UPLOAD_TOTAL_TIMEOUT=300 \
        SSH_ORIGINAL_COMMAND="put $(printf 'e%015d' "$n") $UP_SIZE" bash "$EP" <"$T/many-$n.fifo" >"$T/many-$n.out" 2>&1 &
    many_pids+=("$!")
done
many_all_waiting() {
    local pid
    for pid in "${many_pids[@]}"; do [ -n "$(proc_children "$pid")" ] || return 1; done
}
check "many stalled: all 32 uploads are admitted and waiting on their reader" wait_until 90 many_all_waiting
many_ticks() {
    local pid total=0 t
    for pid in "${many_pids[@]}"; do t="$(proc_cpu_ticks "$pid")" || t=0; total=$((total + t)); done
    printf '%s\n' "$total"
}
MANY_T0="$(many_ticks)"
sleep 4
MANY_T1="$(many_ticks)"
MANY_USED=$((MANY_T1 - MANY_T0))
check "many stalled: 32 stalled uploads cost under 0.5 s of CPU in 4 s (used $MANY_USED ticks of 100/s)" test "$MANY_USED" -le 50
for pid in "${many_pids[@]}"; do kill -TERM "$pid" 2>/dev/null || true; done
for pid in "${many_pids[@]}"; do wait "$pid" 2>/dev/null || true; done
for mfd in "${many_fds[@]}"; do exec {mfd}>&-; done
check "many stalled: after TERM no reservation or staging directory is left" bash -c '[ -z "$(find "$1/locks/reservations" "$1/staging" -mindepth 1 2>/dev/null)" ]' _ "$BASE11"

# ======================= 5. phase 2: editable install runs iff pyproject.toml declares [build-system] or [project] (agent-47#77)
BASE12="$(new_base phase2)"
P2STUB="$T/p2-stub"
mkdir -p "$P2STUB"
cat >"$P2STUB/timeout" <<'EOF'
#!/bin/sh
while [ "${1#--}" != "$1" ]; do shift; done
shift
exec "$@"
EOF
cat >"$P2STUB/uv" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >>"$T/p2-uv.log"
exit 0
EOF
cat >"$P2STUB/podman" <<EOF
#!/bin/sh
if [ "\$1" = rm ]; then exit 0; fi
job_src="" job_deps="" cmd_file="" script=""
while [ "\$#" -gt 0 ]; do
    case "\$1" in
    -v)
        case "\$2" in
        *:/job/src:rw) job_src="\${2%:/job/src:rw}" ;;
        *:/job/deps:rw) job_deps="\${2%:/job/deps:rw}" ;;
        *:/run/ra-command:ro) cmd_file="\${2%:/run/ra-command:ro}" ;;
        esac
        shift 2
        ;;
    -c)
        script="\$2"
        shift 2
        ;;
    *)
        shift
        ;;
    esac
done
[ -n "\$script" ] || { echo "p2-stub: missing bash -c script" >&2; exit 99; }
scratch="$T/p2-scratch"
rm -rf -- "\$scratch"
mkdir -p -- "\$scratch"
helper="\${P2_HELPER:-$RUNNER_DIR/ra-build-requires}"
rewritten="\$(printf '%s' "\$script" | sed \
    -e "s|/job/src|\$job_src|g" \
    -e "s|/job/deps|\$job_deps|g" \
    -e "s|/scratch|\$scratch|g" \
    -e "s|/run/ra-command|\$cmd_file|g" \
    -e "s|/usr/local/bin/ra-build-requires|\$helper|g" \
    -e "s|/usr/local/bin/uv|$P2STUB/uv|g")"
exec bash -c "\$rewritten"
EOF
chmod +x "$P2STUB/timeout" "$P2STUB/uv" "$P2STUB/podman"

p2_run() { # id setup_fn [extra_env...]
    local id="$1" setup_fn="$2" b64
    shift 2
    new_job "$BASE12" "$id"
    mkdir -p "$BASE12/jobs/$id/deps/venv/bin"
    printf '#!/bin/sh\nexit 0\n' >"$BASE12/jobs/$id/deps/venv/bin/python"
    chmod +x "$BASE12/jobs/$id/deps/venv/bin/python"
    "$setup_fn" "$BASE12/jobs/$id/src"
    rm -f "$T/p2-uv.log" "$T/p2-cmd-ran"
    : >"$T/p2-uv.log"
    b64="$(printf 'touch "%s/p2-cmd-ran"\n' "$T" | base64 -w0)"
    env PATH="$P2STUB:$STUB:$PATH" RA_BASE="$BASE12" RA_ADMISSION_CONFIG="$NOCONFIG" "$@" \
        SSH_ORIGINAL_COMMAND="run $id 3.12 1 1g 30 0 0 $b64" bash "$EP"
}

p2_tool_only() {
    cat >"$1/pyproject.toml" <<'EOF'
[tool.ruff]
line-length = 100

[tool.pytest.ini_options]
testpaths = ["tests"]
EOF
}
rc_is "phase2: tool-config-only pyproject.toml skips editable install and runs command" 0 p2_run d200000000000001 p2_tool_only
outcase "phase2: tool-config-only logs the skip reason" "ra-runner: skipping editable install (pyproject.toml has no [build-system] or [project])"
check "phase2: tool-config-only did not invoke uv pip install" test ! -s "$T/p2-uv.log"
check "phase2: tool-config-only ran the job command" test -e "$T/p2-cmd-ran"

p2_build_system() {
    cat >"$1/pyproject.toml" <<'EOF'
[build-system]
requires = ["setuptools>=68"]
build-backend = "setuptools.build_meta"

[project]
name = "sample"
version = "0.1.0"
EOF
}
rc_is "phase2: standard [build-system] pyproject.toml runs editable install and command" 0 p2_run d200000000000002 p2_build_system
check "phase2: standard [build-system] invoked uv pip install -e ." grep -Fq -- "--no-build-isolation --no-deps --no-index -e ." "$T/p2-uv.log"
check_not "phase2: standard [build-system] did not log skip message" grep -Fq -- "skipping editable install" <<<"$OUT"
check "phase2: standard [build-system] ran the job command" test -e "$T/p2-cmd-ran"

p2_empty_requires_build_system() {
    cat >"$1/pyproject.toml" <<'EOF'
[build-system]
requires = []
EOF
}
rc_is "phase2: [build-system] with requires = [] runs editable install and command" 0 p2_run d20000000000000a p2_empty_requires_build_system
check "phase2: [build-system] with requires = [] invoked uv pip install -e ." grep -Fq -- "--no-build-isolation --no-deps --no-index -e ." "$T/p2-uv.log"
check_not "phase2: [build-system] with requires = [] did not log skip message" grep -Fq -- "skipping editable install" <<<"$OUT"
check "phase2: [build-system] with requires = [] ran the job command" test -e "$T/p2-cmd-ran"

p2_empty_build_system() {
    printf '[build-system]\n' >"$1/pyproject.toml"
}
rc_is "phase2: empty [build-system] table runs editable install and command" 0 p2_run d20000000000000b p2_empty_build_system
check "phase2: empty [build-system] table invoked uv pip install -e ." grep -Fq -- "--no-build-isolation --no-deps --no-index -e ." "$T/p2-uv.log"
check_not "phase2: empty [build-system] table did not log skip message" grep -Fq -- "skipping editable install" <<<"$OUT"
check "phase2: empty [build-system] table ran the job command" test -e "$T/p2-cmd-ran"

p2_project_no_build_system() {
    cat >"$1/pyproject.toml" <<'EOF'
[project]
name = "legacy-only"
version = "0.1.0"
EOF
    printf 'from setuptools import setup\nsetup()\n' >"$1/setup.py"
}
rc_is "phase2: [project] without [build-system] runs editable install and command" 0 p2_run d200000000000003 p2_project_no_build_system
check "phase2: [project] without [build-system] invoked uv pip install -e ." grep -Fq -- "--no-build-isolation --no-deps --no-index -e ." "$T/p2-uv.log"
check_not "phase2: [project] without [build-system] did not log skip message" grep -Fq -- "skipping editable install" <<<"$OUT"
check "phase2: [project] without [build-system] ran the job command" test -e "$T/p2-cmd-ran"

p2_non_table_project() {
    printf 'project = "bad"\n' >"$1/pyproject.toml"
}
rc_is "phase2: non-table [project] fails closed (exit 2)" 2 p2_run d20000000000000c p2_non_table_project
outcase "phase2: non-table [project] prints fixed refusal" "ra-build-requires: refused pyproject"
check "phase2: non-table [project] did not invoke uv pip install" test ! -s "$T/p2-uv.log"
check "phase2: non-table [project] did not run the job command" test ! -e "$T/p2-cmd-ran"

p2_no_pyproject() { :; }
rc_is "phase2: repo without pyproject.toml runs command without skip log" 0 p2_run d200000000000004 p2_no_pyproject
check "phase2: repo without pyproject.toml did not invoke uv pip install" test ! -s "$T/p2-uv.log"
check_not "phase2: repo without pyproject.toml did not log skip message" grep -Fq -- "skipping editable install" <<<"$OUT"
check "phase2: repo without pyproject.toml ran the job command" test -e "$T/p2-cmd-ran"

p2_malformed() {
    printf '[build-system\nrequires = ["setuptools"]\n' >"$1/pyproject.toml"
}
rc_is "phase2: malformed pyproject.toml fails closed (exit 2)" 2 p2_run d200000000000005 p2_malformed
outcase "phase2: malformed pyproject.toml prints fixed refusal" "ra-build-requires: refused pyproject"
check "phase2: malformed pyproject.toml did not invoke uv pip install" test ! -s "$T/p2-uv.log"
check "phase2: malformed pyproject.toml did not run the job command" test ! -e "$T/p2-cmd-ran"

p2_hostile_req() {
    cat >"$1/pyproject.toml" <<'EOF'
[build-system]
requires = ["evil @ https://example.invalid/evil.whl"]
build-backend = "setuptools.build_meta"
EOF
}
rc_is "phase2: hostile requirement in pyproject.toml fails closed (exit 2)" 2 p2_run d200000000000006 p2_hostile_req
check "phase2: hostile requirement did not invoke uv pip install" test ! -s "$T/p2-uv.log"
check "phase2: hostile requirement did not run the job command" test ! -e "$T/p2-cmd-ran"

p2_symlink() {
    printf '[tool.ruff]\nline-length = 100\n' >"$T/p2-link-target.toml"
    ln -s "$T/p2-link-target.toml" "$1/pyproject.toml"
}
rc_is "phase2: symlinked pyproject.toml fails closed (exit 2)" 2 p2_run d200000000000007 p2_symlink
check "phase2: symlinked pyproject.toml did not invoke uv pip install" test ! -s "$T/p2-uv.log"
check "phase2: symlinked pyproject.toml did not run the job command" test ! -e "$T/p2-cmd-ran"

p2_dangling_symlink() {
    ln -s "$T/does-not-exist.toml" "$1/pyproject.toml"
}
rc_is "phase2: dangling symlink pyproject.toml fails closed (exit 2)" 2 p2_run d200000000000008 p2_dangling_symlink
check "phase2: dangling symlink pyproject.toml did not run the job command" test ! -e "$T/p2-cmd-ran"

rc_is "phase2: missing ra-build-requires helper fails closed (exit 127)" 127 p2_run d200000000000009 p2_tool_only P2_HELPER="$T/no-such-helper"
check "phase2: missing helper did not run the job command" test ! -e "$T/p2-cmd-ran"

# ======================= 6. DEPS=2 (--no-editable) on run (HITMAN#19) ========================================
BASE13="$(new_base deps2)"
D2STUB="$T/d2-stub"
mkdir -p "$D2STUB"
cat >"$D2STUB/timeout" <<'EOF'
#!/bin/sh
while [ "${1#--}" != "$1" ]; do shift; done
shift
exec "$@"
EOF
cat >"$D2STUB/uv" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >>"$T/d2-uv.log"
if [ "\$1" = venv ]; then
    venv_dir=""
    for arg in "\$@"; do venv_dir="\$arg"; done
    mkdir -p "\$venv_dir/bin"
    printf '#!/bin/sh\nexit 0\n' >"\$venv_dir/bin/python"
    chmod +x "\$venv_dir/bin/python"
fi
exit 0
EOF
cat >"$D2STUB/ra-build-requires" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >>"$T/d2-br.log"
exec "$RUNNER_DIR/ra-build-requires" "\$@"
EOF
cat >"$D2STUB/podman" <<EOF
#!/bin/sh
if [ "\$1" = rm ]; then exit 0; fi
printf '%s\n' "\$*" >>"$T/d2-podman.log"
job_src="" job_deps="" cmd_file="" script="" ra_py=""
while [ "\$#" -gt 0 ]; do
    case "\$1" in
    -v)
        case "\$2" in
        *:/job/src:ro) job_src="\${2%:/job/src:ro}" ;;
        *:/job/src:rw) job_src="\${2%:/job/src:rw}" ;;
        *:/job/deps:rw) job_deps="\${2%:/job/deps:rw}" ;;
        *:/run/ra-command:ro) cmd_file="\${2%:/run/ra-command:ro}" ;;
        esac
        shift 2
        ;;
    -e)
        case "\$2" in
        RA_PY=*) ra_py="\${2#RA_PY=}" ;;
        esac
        shift 2
        ;;
    -c)
        script="\$2"
        shift 2
        ;;
    *)
        shift
        ;;
    esac
done
[ -n "\$script" ] || { echo "d2-stub: missing bash -c script" >&2; exit 99; }
scratch="$T/d2-scratch"
rm -rf -- "\$scratch"
mkdir -p -- "\$scratch"
rewritten="\$(printf '%s' "\$script" | sed \
    -e "s|/job/src|\$job_src|g" \
    -e "s|/job/deps|\$job_deps|g" \
    -e "s|/scratch|\$scratch|g" \
    -e "s|/run/ra-command|\$cmd_file|g" \
    -e "s|/usr/local/bin/ra-build-requires|$D2STUB/ra-build-requires|g" \
    -e "s|/usr/local/bin/uv|$D2STUB/uv|g")"
RA_PY="\$ra_py" exec bash -c "\$rewritten"
EOF
chmod +x "$D2STUB/timeout" "$D2STUB/uv" "$D2STUB/ra-build-requires" "$D2STUB/podman"

d2_pkg_setup() {
    cat >"$1/pyproject.toml" <<'EOF'
[build-system]
requires = ["setuptools>=68"]
build-backend = "setuptools.build_meta"

[project]
name = "sample-pkg"
version = "0.1.0"
EOF
    printf 'from setuptools import setup\nsetup()\n' >"$1/setup.py"
    printf 'pytest==8.3.5 --hash=sha256:0000000000000000000000000000000000000000000000000000000000000000\n' >"$1/requirements-dev.txt"
}

d2_run() { # id deps_flag
    local id="$1" dflag="$2" b64
    new_job "$BASE13" "$id"
    d2_pkg_setup "$BASE13/jobs/$id/src"
    rm -f "$T/d2-uv.log" "$T/d2-br.log" "$T/d2-podman.log" "$T/d2-cmd-ran"
    : >"$T/d2-uv.log"
    : >"$T/d2-br.log"
    : >"$T/d2-podman.log"
    b64="$(printf 'touch "%s/d2-cmd-ran"\n' "$T" | base64 -w0)"
    env PATH="$D2STUB:$STUB:$PATH" RA_BASE="$BASE13" RA_ADMISSION_CONFIG="$NOCONFIG" \
        SSH_ORIGINAL_COMMAND="run $id 3.12 1 1g 30 0 $dflag $b64" bash "$EP"
}

# Positive control: DEPS=1 invokes ra-build-requires in phase 1 and editable install in phase 2.
rc_is "deps=1 control: package repo runs both phases and exits 0" 0 d2_run d300000000000001 1
check "deps=1 control: phase 1 created venv" grep -Fq -- "venv --no-config" "$T/d2-uv.log"
check "deps=1 control: phase 1 installed requirements-dev.txt" grep -Fq -- "--require-hashes --only-binary :all: -r" "$T/d2-uv.log"
check "deps=1 control: ra-build-requires ran in phase 1 and phase 2" bash -c '[ "$(wc -l <"$1")" -eq 2 ]' _ "$T/d2-br.log"
check "deps=1 control: phase 2 ran editable install" grep -Fq -- "--no-build-isolation --no-deps --no-index -e ." "$T/d2-uv.log"
check "deps=1 control: job command ran" test -e "$T/d2-cmd-ran"

# DEPS=2 on run: phase 1 installs requirements-dev.txt and skips ra-build-requires; phase 2 skips -e . even on a package repo.
rc_is "deps=2: package repo runs both phases and exits 0" 0 d2_run d300000000000002 2
check "deps=2: phase 1 ran with network and phase 2 ran without network" bash -c \
    'grep -q -- "--network pasta" "$1" && grep -q -- "--network none" "$1"' _ "$T/d2-podman.log"
check "deps=2: phase 1 created venv" grep -Fq -- "venv --no-config" "$T/d2-uv.log"
check "deps=2: phase 1 installed requirements-dev.txt with hashes" grep -Fq -- "--require-hashes --only-binary :all: -r" "$T/d2-uv.log"
check "deps=2: phase 1 did not install build-requirements.txt" bash -c '! grep -Fq -- "build-requirements.txt" "$1"' _ "$T/d2-uv.log"
check "deps=2: neither phase 1 nor phase 2 invoked ra-build-requires" test ! -s "$T/d2-br.log"
check "deps=2: phase 2 skipped editable install even on a package repo" bash -c '! grep -Fq -- " -e ." "$1"' _ "$T/d2-uv.log"
check "deps=2: job command ran" test -e "$T/d2-cmd-ran"

# Negative / fail-closed tests for invalid DEPS values on run.
for bad_deps in 3 -1 abc 02 20; do
    rc_is "deps=$bad_deps on run: refused with exit 2" 2 d2_run d300000000000003 "$bad_deps"
    outcase "deps=$bad_deps on run: refusal message names deps flag" "refused: deps flag"
    check "deps=$bad_deps on run: podman was never called" test ! -s "$T/d2-podman.log"
    check "deps=$bad_deps on run: job command did not run" test ! -e "$T/d2-cmd-ran"
done
new_job "$BASE13" d300000000000004
rc_is "deps empty on run: refused with exit 2" 2 ep "$BASE13" "run d300000000000004 3.12 1 1g 30 0  $(printf 'exit 0\n' | base64 -w0)"

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
