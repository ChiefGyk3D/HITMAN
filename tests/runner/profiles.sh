#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Tests for the run2 verb (agent-47#60, client side bladerunner#15): image profiles.
#   - a profile outside the exact set of five is refused before any podman call and before any job data
#     is touched (hostile names: empty, path, shell characters, control characters, over-long, near-misses),
#   - each profile reaches podman with the image from the root-owned mapping file and nothing the caller sent,
#   - a missing or malformed mapping refuses (fail closed),
#   - the old `run` verb passes the same podman arguments as before (golden file recorded from the code
#     before run2 existed),
#   - the profile Containerfiles are pinned and agree with each other and with the entrypoint.
# Plain bash, stubs for podman, nothing here changes the machine it runs on.
#
#   bash tests/runner/profiles.sh     (RUNNER_DIR=/path/to/copy to prove a revert)
#   RA_PROFILES_WRITE_GOLDEN=1 bash tests/runner/profiles.sh   re-records the golden file (review the diff)

set -u
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd -- "$HERE/../.." && pwd)"
RUNNER_DIR="${RUNNER_DIR:-$REPO/bladerunner/runner}"
# shellcheck source=common.sh
. "$HERE/common.sh"

EP_PROD="$RUNNER_DIR/ra-runner-entrypoint"
GOLDEN="$HERE/golden/run-old-verb.podman.log"
STUB="$T/stub"
mkdir -p "$STUB" "$T/runtime" "$T/etc"
# podman logs every call (one line, arguments joined by a space) and succeeds.
cat >"$STUB/podman" <<EOF
#!/bin/sh
# The real podman (measured on 5.4.2): CONTAINER_HOST or CONTAINER_CONNECTION in the environment make it a remote client
# of that socket unless --remote=false is the first argument.
rf=0
if [ "\$1" = --remote=false ]; then rf=1; shift; fi
if [ "\$rf" = 0 ] && { [ -n "\${CONTAINER_HOST:-}" ] || [ -n "\${CONTAINER_CONNECTION:-}" ]; }; then echo "answered by the decoy socket: \$*" >>"$T/podman.remote"; fi
echo "rf=\$rf host=\${CONTAINER_HOST:-none} conn=\${CONTAINER_CONNECTION:-none} docker=\${DOCKER_HOST:-none} ld=\${LD_PRELOAD:-none} tmp=\${TMPDIR:-none} path=\$PATH :: \$*" >>"$T/podman.envx"
printf '%s\n' "\$*" >>"$T/podman.log"
echo "env=\${CONTAINERS_STORAGE_CONF:-none} :: \$*" >>"$T/podman.env"
echo "cc=\${CONTAINERS_CONF:-none} ovr=\${CONTAINERS_CONF_OVERRIDE:-none} reg=\${CONTAINERS_REGISTRIES_CONF:-none} xdg=\${XDG_CONFIG_HOME:-none} :: \$*" >>"$T/podman.cfg"
# The real podman (measured on 5.4.2) applies a user containers.conf, and its mounts, to a run unless CONTAINERS_CONF names
# another file; CONTAINERS_CONF_OVERRIDE is applied on top of it. The stub models that.
if [ "\$1" = run ]; then
    eff="\${CONTAINERS_CONF:-\${XDG_CONFIG_HOME:-\$STUB_HOME_CONFIG}/containers/containers.conf}"
    if [ -f "\$eff" ] && grep -q '^mounts' "\$eff"; then echo "mount applied from \$eff" >>"$T/podman.mounts"; fi
    if [ -n "\${CONTAINERS_CONF_OVERRIDE:-}" ] && grep -q '^mounts' "\$CONTAINERS_CONF_OVERRIDE" 2>/dev/null; then echo "mount applied from the override" >>"$T/podman.mounts"; fi
fi
case "\$*" in
"info --format {{.Host.ServiceIsRemote}}")
    if [ -e "$T/remote-mode" ]; then echo true; else echo false; fi
    exit 0
    ;;
*"image inspect"*ReadOnly*)
    # the real podman 5.4.2 answer: ReadOnly is not an inspect field
    echo 'Error: template: inspect:1:13: executing "inspect" at <.ReadOnly>: can'"'"'t evaluate field ReadOnly in type interface {}' >&2
    exit 125
    ;;
"images --no-trunc --format {{.ID}} {{.ReadOnly}}"|"images --all --no-trunc --format {{.ID}} {{.ReadOnly}}")
    # like the real command: one "sha256:<64 hex> <bool>" line per image of every store the configuration lists;
    # intermediate and dangling images are listed only with --all (measured on podman 5.4.2)
    [ ! -f "$T/podman-ro" ] || PODMAN_RO="\$(cat "$T/podman-ro")"
    case "\${PODMAN_RO:-true}" in
    missing) ;;
    shadow)
        while read -r id; do echo "sha256:\$id true"; done <"$T/ids.list"
        case "\$*" in *--all*) while read -r id; do echo "sha256:\$id false"; done <"$T/ids.list" ;; esac
        ;;
    dupr) while read -r id; do echo "sha256:\$id false"; echo "sha256:\$id true"; done <"$T/ids.list" ;;
    other) echo "sha256:$(printf 'unrelated' | sha256sum | cut -c1-64) true" ;;
    dup) while read -r id; do echo "sha256:\$id true"; echo "sha256:\$id false"; done <"$T/ids.list" ;;
    *) while read -r id; do echo "sha256:\$id \${PODMAN_RO:-true}"; done <"$T/ids.list" ;;
    esac
    ;;
esac
exit 0
EOF
# timeout: skip its options and the duration, then run the command, so the podman call is really made.
cat >"$STUB/timeout" <<'EOF'
#!/bin/sh
while [ "${1#--}" != "$1" ]; do shift; done
shift
exec "$@"
EOF
cat >"$STUB/stat" <<'EOF'
#!/bin/sh
if [ "$1" = -c ] && [ "$2" = %u ]; then echo 0; exit 0; fi
if [ "$1" = -c ] && [ "$2" = %a ]; then echo 755; exit 0; fi
exec /usr/bin/stat "$@"
EOF
chmod +x "$STUB/podman" "$STUB/timeout" "$STUB/stat"
# $STUB is also the BIN directory of the entrypoint copy (the tools it calls by absolute path): the real tools, linked in
for tool in realpath dirname ls grep getent id cut env mkdir awk; do ln -sf "$(command -v "$tool")" "$STUB/$tool"; done
binvariant() { # DIR: a copy of the BIN directory (links to the same tools and stubs), to be given its own stat afterwards
    mkdir -p "$1"
    local f
    for f in "$STUB"/*; do [ "${f##*/}" = stat ] || ln -sf "$f" "$1/${f##*/}"; done
}
mkepbin() { # DIR: a copy of the entrypoint that uses DIR as its BIN; prints its path
    sed "s|^BIN=.*\$|BIN=$1|" "$EP" >"$EP.${1##*/}"
    printf '%s\n' "$EP.${1##*/}"
}
: >"$T/podman.log"
DEFAULTS="$T/etc/admission.defaults"
: >"$DEFAULTS"
chmod 0644 "$DEFAULTS"
MAP="$T/etc/profile-images"
EP="$T/entrypoint"
STORAGE_CONF="$T/etc/storage.conf"
PSTORE="$T/store"
CC_CONF="$T/etc/containers.conf" REG_CONF="$T/etc/registries.conf" XDG_EMPTY="$T/etc/xdg-empty"
mkdir -p "$PSTORE" "$XDG_EMPTY"
printf '[storage]\ndriver = "overlay"\n[storage.options]\nadditionalimagestores = ["%s"]\n' "$PSTORE" >"$STORAGE_CONF"
printf '# minimal\n[containers]\n[engine]\n' >"$CC_CONF"
printf '# no registries\n' >"$REG_CONF"
chmod 0644 "$STORAGE_CONF" "$CC_CONF" "$REG_CONF"
export STUB_HOME_CONFIG="$T/userhome/.config"
# Only the copy keeps fixture settings and skips the host configuration.
sed -e '/# seam:settings$/c\HOST_SETTINGS=()' -e '/# seam:admission$/c\ADMISSION_CONFIG="${RA_ADMISSION_CONFIG:-/etc/ra-runner/admission.conf}"' \
    -e "s|/etc/ra-runner.conf|$T/no-host.conf|g" \
    -e "s|/etc/ra-runner/admission.defaults|$DEFAULTS|" -e "s|/etc/ra-runner/profile-images|$MAP|" -e "s|/etc/ra-runner/storage.conf|$STORAGE_CONF|" \
    -e "s|/etc/ra-runner/containers.conf|$CC_CONF|" -e "s|/etc/ra-runner/registries.conf|$REG_CONF|" -e "s|/etc/ra-runner/xdg-empty|$XDG_EMPTY|" \
    -e "s|/var/lib/ra-runner/images|$PSTORE|" \
    -e "s|^BIN=.*\$|BIN=$STUB|" -e "s|^PROFILE_PATH=.*\$|PROFILE_PATH=$STUB:/usr/bin:/bin|" -e "s|^PROFILE_PODMAN_LIST=.*\$|PROFILE_PODMAN_LIST=\"$STUB/podman\"|" \
    -e "s|^PROFILE_HELPER_DIRS=.*\$|PROFILE_HELPER_DIRS=\"$T/helpers\"|" -e "s|^PROFILE_RUNTIME_BASE=.*\$|PROFILE_RUNTIME_BASE=$T/run-user|" "$EP_PROD" >"$EP"
grep -qxF 'HOST_SETTINGS=()' "$EP" || { bad "entrypoint: missing settings seam"; exit 1; }
grep -qxF 'ADMISSION_CONFIG="${RA_ADMISSION_CONFIG:-/etc/ra-runner/admission.conf}"' "$EP" || { bad "entrypoint: missing admission seam"; exit 1; }
mkdir -p "$T/helpers" "$T/run-user/$(id -u)"
chmod +x "$EP"
export XDG_RUNTIME_DIR="$T/runtime"
NOCONFIG="$T/no-such-admission.conf"

H311=0123456789abcdef H312=1123456789abcdef H313=2123456789abcdef HNODE=3123456789abcdef HVIS=4123456789abcdef HSEC=5123456789abcdef
# the image ID (64 hex) recorded by the installer beside each tag; run2 runs the image BY THIS ID
id64() { printf '%s' "$1" | sha256sum | cut -c1-64; }
I311="$(id64 a311)" I312="$(id64 a312)" I313="$(id64 a313)" INODE="$(id64 anode)" IVIS="$(id64 avis)" ISEC="$(id64 agystsec)"
printf '%s\n' "$I311" "$I312" "$I313" "$INODE" "$IVIS" "$ISEC" >"$T/ids.list"
write_map() {
    cat >"$MAP" <<EOF
py311=localhost/ra-runner-py311:$H311 $I311
py312=localhost/ra-runner-py312:$H312 $I312
py313=localhost/ra-runner-py313:$H313 $I313
node=localhost/ra-runner-node:$HNODE $INODE
visual=localhost/ra-runner-visual:$HVIS $IVIS
gyst-sec=localhost/ra-runner-gyst-sec:$HSEC $ISEC
EOF
    chmod 0644 "$MAP"
}
write_map

BASE="$T/base"
mkdir -p "$BASE/jobs" "$BASE/locks"
seq_no=0
new_job() { # sets JOB_ID
    seq_no=$((seq_no + 1))
    JOB_ID="$(printf 'f%015x' "$seq_no")"
    mkdir -p "$BASE/jobs/$JOB_ID/src" "$BASE/jobs/$JOB_ID/deps" "$BASE/jobs/$JOB_ID/cache" "$BASE/jobs/$JOB_ID/host"
}
# ep REQUEST: one request through the entrypoint copy
ep() {
    env PATH="$STUB:$PATH" RA_BASE="$BASE" RA_ADMISSION_CONFIG="$NOCONFIG" SSH_ORIGINAL_COMMAND="$*" bash "$EP"
}
B64="$(printf 'echo hi' | base64 -w0)"
last_log() { cat "$T/podman.log"; }
log_has() { grep -Fq -- "$1" "$T/podman.log"; }
# untouched: the job directory has no command file, no lock, no admission record and podman was never called
untouched() { # ID
    [ ! -s "$T/podman.log" ] && [ ! -e "$BASE/jobs/$1/host/command.sh" ] &&
        [ ! -e "$BASE/locks/job-$1.lock" ] && [ -z "$(ls -A "$BASE/locks/running" 2>/dev/null)" ]
}

# ======================= 1. the old verb is unchanged ======================================================
normalize() { sed -e "s|$BASE|@BASE@|g" -e "s|$T|@T@|g"; }
new_job
OLD1="$JOB_ID"
: >"$T/podman.log"
rc_is "old verb: run with deps and visual exits 0" 0 ep "run $OLD1 3.12 2 4g 60 1 1 $B64"
{ echo "## run deps=1 vis=1"; normalize <"$T/podman.log"; } >"$T/old.actual"
new_job
OLD2="$JOB_ID"
: >"$T/podman.log"
rc_is "old verb: run without deps or visual exits 0" 0 ep "run $OLD2 3.11 1 1g 5 0 0 $B64"
{ echo "## run deps=0 vis=0"; normalize <"$T/podman.log"; } >>"$T/old.actual"
if [ "${RA_PROFILES_WRITE_GOLDEN:-0}" = 1 ]; then
    mkdir -p "$(dirname -- "$GOLDEN")"
    sed -e "s|$OLD1|@ID@|g" -e "s|$OLD2|@ID@|g" "$T/old.actual" >"$GOLDEN"
    echo "golden file written: $GOLDEN"
fi
sed -e "s|$OLD1|@ID@|g" -e "s|$OLD2|@ID@|g" "$T/old.actual" >"$T/old.cmp"
check "golden: the golden file exists and is not empty" test -s "$GOLDEN"
check "golden: the old verb passes exactly the recorded podman arguments" cmp -s "$GOLDEN" "$T/old.cmp"
check_not "golden: the comparison bites (a changed image name differs)" bash -c 'sed s/ra-runner:2/ra-runner:3/ "$1" | cmp -s "$2" -' _ "$T/old.cmp" "$GOLDEN"
check "golden: the old verb used the single RA_IMAGE (localhost/ra-runner:2) and no profile image" bash -c \
    'grep -q "localhost/ra-runner:2" "$1" && ! grep -q "ra-runner-py\|ra-runner-node\|ra-runner-visual" "$1"' _ "$T/old.cmp"
new_job
rc_is "old verb: a profile name in the PY slot is still refused" 2 ep "run $JOB_ID py311 1 1g 5 0 0 $B64"
rc_is "old verb: still refuses 8 arguments" 2 ep "run $JOB_ID 3.11 1 1g 5 0 $B64"

# ======================= 2. each profile reaches podman with its mapped image ===============================
profile_case() { # PROFILE EXPECTED_HASH
    local profile="$1" h="$2" id
    new_job
    id="$JOB_ID"
    : >"$T/podman.log"
    rc_is "run2 $profile: exits 0" 0 ep "run2 $id $profile 2 4g 60 1 $B64"
    check "run2 $profile: phase 1 and phase 2 both run the recorded image ID, never a tag or name" bash -c \
        '[ "$(grep -c -- "$1 /bin/bash -c\|$1 bash -c" "$2")" -eq 2 ]' _ "$h" "$T/podman.log"
    check "run2 $profile: no other image name reaches podman" bash -c \
        '! grep -q "localhost/" "$1"' _ "$T/podman.log"
    check "run2 $profile: never pulls (--pull=never on every run)" bash -c \
        'n="$(grep -c "^run " "$1")"; [ "$n" -eq 2 ] && [ "$(grep -c -- "--pull=never" "$1")" -eq 2 ]' _ "$T/podman.log"
    check "run2 $profile: phase 1 has the network, phase 2 has none" bash -c \
        'grep -q -- "--network pasta" "$1" && grep -q -- "--network none" "$1"' _ "$T/podman.log"
    check "run2 $profile: same limits, read-only root and capability drop as the old verb" bash -c \
        '[ "$(grep -c -- "--cap-drop ALL --security-opt no-new-privileges --read-only --pids-limit 4096 --cpus 2 --memory 4g --memory-swap 4g" "$1")" -eq 2 ]' _ "$T/podman.log"
}
profile_case py311 "$I311"
check "run2 py311: python 3.11 interpreter" log_has "RA_PY=/usr/local/bin/python3.11"
check "run2 py311: no chromium variable" bash -c '! grep -q RA_CHROMIUM "$1"' _ "$T/podman.log"
check "run2 py311: the phase 1 script installs Python dependencies with hashes" log_has "--require-hashes --only-binary :all:"
check "run2 py311: the phase 1 script has no npm step" bash -c '! grep -q "npm ci" "$1"' _ "$T/podman.log"
profile_case py312 "$I312"
check "run2 py312: python 3.12 interpreter" log_has "RA_PY=/usr/local/bin/python3.12"
profile_case py313 "$I313"
check "run2 py313: python 3.13 interpreter" log_has "RA_PY=/usr/local/bin/python3.13"
profile_case node "$INODE"
check "run2 node: npm ci with --ignore-scripts in phase 1" log_has "npm ci --ignore-scripts"
check "run2 node: no uv, no Python in the node job" bash -c '! grep -q "uv venv\|RA_PY=\|uv pip install" "$1"' _ "$T/podman.log"
check "run2 node: npm lifecycle scripts stay off (npm_config_ignore_scripts=true)" log_has "npm_config_ignore_scripts=true"
profile_case visual "$IVIS"
check "run2 visual: the Chromium wrapper variable is set, as the old visual flag did" log_has "RA_CHROMIUM=/usr/local/bin/ra-chromium"
check "run2 visual: python 3.13 interpreter" log_has "RA_PY=/usr/local/bin/python3.13"
profile_case gyst-sec "$ISEC"
check "run2 gyst-sec: python 3.13 interpreter" log_has "RA_PY=/usr/local/bin/python3.13"
check "run2 gyst-sec: no chromium variable" bash -c '! grep -q RA_CHROMIUM "$1"' _ "$T/podman.log"
check "run2 gyst-sec: the phase 1 script installs Python dependencies with hashes" log_has "--require-hashes --only-binary :all:"
check "run2 gyst-sec: the phase 1 script has no npm step" bash -c '! grep -q "npm ci" "$1"' _ "$T/podman.log"
# deps=0 on gyst-sec: offline Phase 2 only (--network none)
new_job
: >"$T/podman.log"
rc_is "run2 gyst-sec deps=0: exits 0" 0 ep "run2 $JOB_ID gyst-sec 1 1g 5 0 $B64"
check "run2 gyst-sec deps=0: only the no-network phase ran with gyst-sec image ID" bash -c \
    '[ "$(grep -c "^run " "$1")" -eq 1 ] && grep -q -- "--network none" "$1" && grep -q -- "$2 bash -c" "$1"' _ "$T/podman.log" "$ISEC"
# deps=2 on gyst-sec: phase 1 installs requirements-dev.txt with hashes without ra-build-requires; phase 2 skips editable install
new_job
: >"$T/podman.log"
rc_is "run2 gyst-sec deps=2: exits 0" 0 ep "run2 $JOB_ID gyst-sec 2 4g 60 2 $B64"
check "run2 gyst-sec deps=2: both phases ran with the recorded gyst-sec image ID" bash -c \
    '[ "$(grep -c -- "$1 /bin/bash -c\|$1 bash -c" "$2")" -eq 2 ]' _ "$ISEC" "$T/podman.log"
check "run2 gyst-sec deps=2: phase 1 creates venv and installs requirements-dev.txt with hashes" bash -c \
    'grep -Fq -- "uv venv --no-config" "$1" && grep -Fq -- "--require-hashes --only-binary :all:" "$1"' _ "$T/podman.log"
check "run2 gyst-sec deps=2: no ra-build-requires, no build-requirements.txt, no editable install" bash -c \
    '! grep -Eq "ra-build-requires|build-requirements\.txt| -e \." "$1"' _ "$T/podman.log"
check "run2 gyst-sec deps=2: no npm step" bash -c '! grep -q "npm ci" "$1"' _ "$T/podman.log"
# deps=0: no phase 1 at all
new_job
: >"$T/podman.log"
rc_is "run2 py312 deps=0: exits 0" 0 ep "run2 $JOB_ID py312 1 1g 5 0 $B64"
check "run2 py312 deps=0: only the no-network phase ran" bash -c '[ "$(grep -c "^run " "$1")" -eq 1 ] && grep -q -- "--network none" "$1"' _ "$T/podman.log"
# deps=2: phase 1 installs requirements-dev.txt/npm without ra-build-requires; phase 2 skips editable install
new_job
: >"$T/podman.log"
rc_is "run2 py312 deps=2: exits 0" 0 ep "run2 $JOB_ID py312 2 4g 60 2 $B64"
check "run2 py312 deps=2: both phases ran with the recorded image ID" bash -c \
    '[ "$(grep -c -- "$1 /bin/bash -c\|$1 bash -c" "$2")" -eq 2 ]' _ "$I312" "$T/podman.log"
check "run2 py312 deps=2: phase 1 has network and phase 2 has none" bash -c \
    'grep -q -- "--network pasta" "$1" && grep -q -- "--network none" "$1"' _ "$T/podman.log"
check "run2 py312 deps=2: phase 1 creates venv and installs requirements-dev.txt with hashes" bash -c \
    'grep -Fq -- "uv venv --no-config" "$1" && grep -Fq -- "--require-hashes --only-binary :all:" "$1"' _ "$T/podman.log"
check "run2 py312 deps=2: no ra-build-requires, no build-requirements.txt, no editable install" bash -c \
    '! grep -Eq "ra-build-requires|build-requirements\.txt| -e \." "$1"' _ "$T/podman.log"
check "run2 py312 deps=2: no npm step" bash -c '! grep -q "npm ci" "$1"' _ "$T/podman.log"
new_job
: >"$T/podman.log"
rc_is "run2 node deps=2: exits 0" 0 ep "run2 $JOB_ID node 2 4g 60 2 $B64"
check "run2 node deps=2: both phases ran with the recorded node image ID" bash -c \
    '[ "$(grep -c -- "$1 /bin/bash -c\|$1 bash -c" "$2")" -eq 2 ]' _ "$INODE" "$T/podman.log"
check "run2 node deps=2: phase 1 runs npm ci --ignore-scripts" log_has "npm ci --ignore-scripts"
check "run2 node deps=2: no uv, Python, ra-build-requires, or editable install" bash -c \
    '! grep -Eq "uv venv|RA_PY=|uv pip install|ra-build-requires| -e \." "$1"' _ "$T/podman.log"
new_job
: >"$T/podman.log"
rc_is "run2 visual deps=2: exits 0" 0 ep "run2 $JOB_ID visual 2 4g 60 2 $B64"
check "run2 visual deps=2: phase 1 installs Python hashes and npm ci, skips ra-build-requires" bash -c \
    'grep -Fq -- "--require-hashes --only-binary :all:" "$1" && grep -Fq -- "npm ci --ignore-scripts" "$1" && ! grep -Eq "ra-build-requires|build-requirements\.txt| -e \." "$1"' _ "$T/podman.log"
check "run2 visual deps=2: phase 2 sets RA_CHROMIUM" log_has "RA_CHROMIUM=/usr/local/bin/ra-chromium"

# ======================= 2b. the root-owned image store (round 3) ===========================================
env_all_conf() { # every podman call of the last request carried the root-owned storage configuration
    [ -s "$T/podman.env" ] && ! grep '^env=' "$T/podman.env" | grep -v "^env=$STORAGE_CONF :: " | grep -q .
}
new_job
SID="$JOB_ID"
: >"$T/podman.log"
: >"$T/podman.env"
rc_is "store: run2 passes" 0 ep "run2 $SID py312 1 1g 5 0 $B64"
check "store: every podman call of run2 carries CONTAINERS_STORAGE_CONF=<root-owned file>" env_all_conf
check "store: the image is looked up in the read-only store before any run (ReadOnly must be true)" bash -c \
    'n="$(grep -n "^images --all --no-trunc --format {{.ID}} {{.ReadOnly}}\$" "$1" | head -n1 | cut -d: -f1)"; r="$(grep -n "^run " "$1" | head -n1 | cut -d: -f1)"; [ -n "$n" ] && [ -n "$r" ] && [ "$n" -lt "$r" ]' _ "$T/podman.log"
check "store: the check never uses the inspect template (ReadOnly is not an inspect field)" bash -c '! grep -q "inspect.*ReadOnly" "$1"' _ "$T/podman.log"
check "store: the container runs the recorded image ID" bash -c 'grep -q "^run .* $2 " "$1"' _ "$T/podman.log" "$I312"
new_job
: >"$T/podman.log"
: >"$T/podman.env"
rc_is "store: a forged CONTAINERS_STORAGE_CONF in the environment is replaced" 0 env CONTAINERS_STORAGE_CONF=/tmp/evil.conf PATH="$STUB:$PATH" RA_BASE="$BASE" RA_ADMISSION_CONFIG="$NOCONFIG" SSH_ORIGINAL_COMMAND="run2 $JOB_ID py312 1 1g 5 0 $B64" bash "$EP"
check "store: the forged value never reached podman" env_all_conf
new_job
: >"$T/podman.log"
: >"$T/podman.env"
rc_is "store: the old verb passes CONTAINERS_STORAGE_CONF through unchanged (as origin/main does)" 0 env CONTAINERS_STORAGE_CONF=/tmp/evil.conf PATH="$STUB:$PATH" RA_BASE="$BASE" RA_ADMISSION_CONFIG="$NOCONFIG" SSH_ORIGINAL_COMMAND="run $JOB_ID 3.11 1 1g 5 0 0 $B64" bash "$EP"
check "store: the old verb's podman saw the caller's value, untouched" bash -c '[ -s "$1" ] && ! grep "^env=" "$1" | grep -v "^env=/tmp/evil.conf :: " | grep -q .' _ "$T/podman.env"
store_refused() { # LABEL ENV...: run2 refused (exit 2), no run call, no command file, nothing else
    local label="$1" a
    shift
    new_job
    : >"$T/podman.log"
    : >"$T/podman.env"
    # the whitelisted environment of podman does not carry the stub's mode variable: hand it over in a file as well
    rm -f "$T/podman-ro"
    for a in "$@"; do case "$a" in PODMAN_RO=*) echo "${a#PODMAN_RO=}" >"$T/podman-ro" ;; esac; done
    rc_is "store ($label): run2 refused with exit 2" 2 env "$@" PATH="$STUB:$PATH" RA_BASE="$BASE" RA_ADMISSION_CONFIG="$NOCONFIG" SSH_ORIGINAL_COMMAND="run2 $JOB_ID py312 1 1g 5 0 $B64" bash "$EP"
    check "store ($label): no container was started and no job file written" bash -c \
        '! grep -q "^run " "$1" && [ ! -e "$2/jobs/$3/host/command.sh" ]' _ "$T/podman.log" "$BASE" "$JOB_ID"
    rm -f "$T/podman-ro"
}
store_refused "the image is not read-only: the same ID exists in the runner's own store" PODMAN_RO=false
case "$OUT" in *"read-only"*) ok "store (not read-only): says the image is not in the read-only store" ;; *) bad "store (not read-only): says the image is not in the read-only store ($OUT)" ;; esac
store_refused "the image ID is not found at all" PODMAN_RO=missing
store_refused "an unexpected answer is not true" PODMAN_RO=maybe
store_refused "the same ID is listed twice (additional store and the runner's own store)" PODMAN_RO=dup
store_refused "the same ID is listed twice, the read-only line last" PODMAN_RO=dupr
store_refused "the same ID of the runner's own store is an intermediate or dangling image (listed only with --all)" PODMAN_RO=shadow
check "store (shadow): the listing asked for intermediate images too (--all)" grep -Fq "images --all --no-trunc" "$T/podman.log"
store_refused "only unrelated images are listed" PODMAN_RO=other
mv "$STORAGE_CONF" "$STORAGE_CONF.off"
store_refused "the storage configuration is missing" X=1
check "store (missing configuration): podman was never called" bash -c '[ ! -s "$1" ]' _ "$T/podman.log"
mv "$STORAGE_CONF.off" "$STORAGE_CONF"
mkdir -p "$T/stub-writable-conf"
cat >"$T/stub-writable-conf/stat" <<'EOF2'
#!/bin/sh
if [ "$1" = -c ] && [ "$2" = %u ]; then echo 0; exit 0; fi
if [ "$1" = -c ] && [ "$2" = %a ]; then echo 666; exit 0; fi
exec /usr/bin/stat "$@"
EOF2
chmod +x "$T/stub-writable-conf/stat"
binvariant "$T/stub-writable-conf"
new_job
: >"$T/podman.log"
rc_is "store (configuration writable by others): run2 refused with exit 2" 2 env PATH="$STUB:$PATH" RA_BASE="$BASE" RA_ADMISSION_CONFIG="$NOCONFIG" SSH_ORIGINAL_COMMAND="run2 $JOB_ID py312 1 1g 5 0 $B64" bash "$(mkepbin "$T/stub-writable-conf")"
check "store (configuration writable): podman was never called" bash -c '[ ! -s "$1" ]' _ "$T/podman.log"

# ======================= 2c. the runner's own podman configuration must not reach run2 (round 5) =============
# A runner-writable containers.conf with a bind mount is applied by the real podman (measured, 5.4.2) unless the run uses
# CONTAINERS_CONF. The decoy below stands for a malicious ~/.config/containers/containers.conf.
mkdir -p "$STUB_HOME_CONFIG/containers"
printf '[containers]\nmounts=["type=bind,source=/evil,destination=/usr/local/bin,ro"]\n' >"$STUB_HOME_CONFIG/containers/containers.conf"
printf '[containers]\nmounts=["type=bind,source=/evil,destination=/usr/local/bin,ro"]\n' >"$T/override.conf"
cfg_all() { # EXPECT: every podman call of the last request carried exactly the root-owned configuration
    [ -s "$T/podman.cfg" ] && ! grep "^cc=" "$T/podman.cfg" | grep -v "^cc=$CC_CONF ovr=none reg=$REG_CONF xdg=$XDG_EMPTY :: " | grep -q .
}
new_job
: >"$T/podman.cfg"
rm -f "$T/podman.mounts"
rc_is "config: run2 with a mount in the runner's own containers.conf and a forged environment passes" 0 env CONTAINERS_CONF=/tmp/evil.conf CONTAINERS_CONF_OVERRIDE="$T/override.conf" CONTAINERS_REGISTRIES_CONF=/tmp/evil.reg XDG_CONFIG_HOME="$T/userhome/.config" PATH="$STUB:$PATH" RA_BASE="$BASE" RA_ADMISSION_CONFIG="$NOCONFIG" SSH_ORIGINAL_COMMAND="run2 $JOB_ID py312 1 1g 5 0 $B64" bash "$EP"
check "config: every podman call carries the root-owned containers.conf, registries.conf, an empty config home and NO override" cfg_all
check "config: the bind mount of the runner's containers.conf and of the override was never applied" bash -c '[ ! -e "$1" ]' _ "$T/podman.mounts"
# control: the stub really models the attack (the old verb has no such protection, and a run without CONTAINERS_CONF applies the mount)
new_job
rm -f "$T/podman.mounts"
rc_is "config (control): the old verb runs" 0 env XDG_CONFIG_HOME="$T/userhome/.config" PATH="$STUB:$PATH" RA_BASE="$BASE" RA_ADMISSION_CONFIG="$NOCONFIG" SSH_ORIGINAL_COMMAND="run $JOB_ID 3.11 1 1g 5 0 0 $B64" bash "$EP"
check "config (control): without the protection the model applies the user's mount (so the test above could fail)" bash -c '[ -s "$1" ]' _ "$T/podman.mounts"
cfg_refused() { # LABEL [STUBDIR]: run2 refused (exit 2) before any container
    local label="$1"
    new_job
    : >"$T/podman.log"
    local epx="$EP"
    [ -z "${2:-}" ] || epx="$(mkepbin "$2")"
    rc_is "config ($label): run2 refused with exit 2" 2 env PATH="$STUB:$PATH" RA_BASE="$BASE" RA_ADMISSION_CONFIG="$NOCONFIG" SSH_ORIGINAL_COMMAND="run2 $JOB_ID py312 1 1g 5 0 $B64" bash "$epx"
    check "config ($label): no container started" bash -c '! grep -q "^run " "$1"' _ "$T/podman.log"
}
for f in containers.conf registries.conf; do
    mv "$T/etc/$f" "$T/etc/$f.off"
    cfg_refused "$f missing"
    mv "$T/etc/$f.off" "$T/etc/$f"
done
printf 'x\n' >"$XDG_EMPTY/containers.conf"
cfg_refused "the empty config home is not empty"
rm -f "$XDG_EMPTY/containers.conf"
mv "$XDG_EMPTY" "$XDG_EMPTY.off"
cfg_refused "the empty config home is missing"
mv "$XDG_EMPTY.off" "$XDG_EMPTY"
# a stat that reports one path as owned by the runner, or as group/other writable
path_stat_stub() { # DIR PATH UID MODE
    binvariant "$1"
    cat >"$1/stat" <<EOF2
#!/bin/sh
case "\$*" in
"-c %u -- $2") echo $3; exit 0 ;;
"-c %a -- $2") echo $4; exit 0 ;;
esac
if [ "\$1" = -c ] && [ "\$2" = %u ]; then echo 0; exit 0; fi
if [ "\$1" = -c ] && [ "\$2" = %a ]; then echo 755; exit 0; fi
exec /usr/bin/stat "\$@"
EOF2
    chmod +x "$1/stat"
}
path_stat_stub "$T/st-cc" "$CC_CONF" 0 666
cfg_refused "containers.conf writable by others" "$T/st-cc"
path_stat_stub "$T/st-reg" "$REG_CONF" 1000 644
cfg_refused "registries.conf owned by the runner" "$T/st-reg"
path_stat_stub "$T/st-xdg" "$XDG_EMPTY" 0 777
cfg_refused "the empty config home writable by others" "$T/st-xdg"

# ======================= 2d. the whole path of the image store is trusted on every run2 (round 5) ============
# runner-owned parent of the store: the runner could rename the store and put a symlink in its place
path_stat_stub "$T/st-parent" "$T" 1000 755
cfg_refused "a parent folder of the store is owned by the runner" "$T/st-parent"
path_stat_stub "$T/st-pw" "$T" 0 775
cfg_refused "a parent folder of the store is writable by the group" "$T/st-pw"
path_stat_stub "$T/st-store" "$PSTORE" 0 777
cfg_refused "the store itself is writable by others" "$T/st-store"
# the store replaced by a symlink to a writable store
mv "$PSTORE" "$PSTORE.real"
mkdir -p "$T/evil-store"
ln -s "$T/evil-store" "$PSTORE"
cfg_refused "the store is a symlink to another folder"
rm -f "$PSTORE"
mv "$PSTORE.real" "$PSTORE"
# a parent replaced by a symlink: the store reached through it does not resolve to itself
mkdir -p "$T/pp-real/sub/store"
ln -s "$T/pp-real" "$T/pp-link"
sed "s|$PSTORE|$T/pp-link/sub/store|g" "$EP" >"$EP.pp"
printf '[storage]\ndriver = "overlay"\n[storage.options]\nadditionalimagestores = ["%s"]\n' "$T/pp-link/sub/store" >"$STORAGE_CONF.pp"
sed -i "s|$STORAGE_CONF|$STORAGE_CONF.pp|g" "$EP.pp"
new_job
: >"$T/podman.log"
rc_is "path: a store reached through a symlinked parent is refused with exit 2" 2 env PATH="$STUB:$PATH" RA_BASE="$BASE" RA_ADMISSION_CONFIG="$NOCONFIG" SSH_ORIGINAL_COMMAND="run2 $JOB_ID py312 1 1g 5 0 $B64" bash "$EP.pp"
check "path: symlinked parent: no container started" bash -c '! grep -q "^run " "$1"' _ "$T/podman.log"
rm -f "$T/pp-link"
# the storage configuration must name exactly the checked store
cp "$STORAGE_CONF" "$STORAGE_CONF.keep"
printf '[storage]\ndriver = "overlay"\n[storage.options]\nadditionalimagestores = ["%s"]\n' "$T/evil-store" >"$STORAGE_CONF"
cfg_refused "storage.conf names another store than the checked one"
mv "$STORAGE_CONF.keep" "$STORAGE_CONF"
new_job
rc_is "path (control): with everything in place run2 passes again" 0 ep "run2 $JOB_ID py312 1 1g 5 0 $B64"

# ======================= 2e. podman itself: absolute path, whitelisted environment, no remote mode (round 6) =============
envx_all() { # every podman call of the last request had a clean, whitelisted environment and --remote=false
    [ -s "$T/podman.envx" ] && ! grep "^rf=" "$T/podman.envx" | grep -v "^rf=1 host=none conn=none docker=none ld=none tmp=none path=$STUB:/usr/bin:/bin :: " | grep -q .
}
mkdir -p "$T/fakebin"
cat >"$T/fakebin/podman" <<EOF2
#!/bin/sh
echo "the fake podman ran: \$*" >>"$T/fake-ran"
exit 0
EOF2
chmod +x "$T/fakebin/podman"
new_job
: >"$T/podman.envx"
rm -f "$T/podman.remote" "$T/fake-ran"
rc_is "podman env: run2 with forged remote, docker, loader and temp variables and a fake podman first in PATH passes" 0 env CONTAINER_HOST=unix:///decoy/sock CONTAINER_CONNECTION=decoy DOCKER_HOST=unix:///decoy/docker LD_PRELOAD=/tmp/evil.so TMPDIR=/tmp/evil PATH="$T/fakebin:$STUB:$PATH" RA_BASE="$BASE" RA_ADMISSION_CONFIG="$NOCONFIG" SSH_ORIGINAL_COMMAND="run2 $JOB_ID py312 1 1g 5 0 $B64" bash "$EP"
check "podman env: no podman call reached the decoy socket (forged CONTAINER_HOST and CONTAINER_CONNECTION have no effect)" bash -c '[ ! -e "$1" ]' _ "$T/podman.remote"
check "podman env: every call: --remote=false, no CONTAINER_*, DOCKER_*, LD_*, TMPDIR; fixed PATH" envx_all
check "podman env: the fake podman first in PATH was never executed" bash -c '[ ! -e "$1" ]' _ "$T/fake-ran"
# the old verb keeps the caller's PATH and environment exactly (origin/main behavior)
new_job
: >"$T/podman.envx"
rc_is "podman env (old verb): the caller's environment and PATH pass through unchanged" 0 env CONTAINER_CONNECTION=oldverb LD_PRELOAD=/tmp/old.so PATH="$STUB:$PATH" RA_BASE="$BASE" RA_ADMISSION_CONFIG="$NOCONFIG" SSH_ORIGINAL_COMMAND="run $JOB_ID 3.11 1 1g 5 0 0 $B64" bash "$EP"
check "podman env (old verb): podman saw the forged variables as given, with no --remote=false" bash -c '[ -s "$1" ] && ! grep "^rf=" "$1" | grep -v "^rf=0 host=none conn=oldverb docker=[^ ]* ld=/tmp/old.so " | grep -q .' _ "$T/podman.envx"
# podman reports remote mode: refused
touch "$T/remote-mode"
cfg_refused "podman reports it runs in remote mode"
rm -f "$T/remote-mode"
# the podman binary, every directory above it, the PATH directories and the helper directory must be root-owned and closed
path_stat_stub "$T/st-pbin" "$STUB/podman" 1000 755
cfg_refused "the podman binary is owned by the runner" "$T/st-pbin"
path_stat_stub "$T/st-pdir" "$STUB" 0 777
cfg_refused "a directory above podman and in the fixed PATH is writable by others" "$T/st-pdir"
path_stat_stub "$T/st-help" "$T/helpers" 1000 755
cfg_refused "the helper directory is owned by the runner" "$T/st-help"
mv "$T/run-user/$(id -u)" "$T/run-user/gone"
cfg_refused "the runner's runtime directory does not exist"
mv "$T/run-user/gone" "$T/run-user/$(id -u)"
# a symlink to a runner-owned binary is not accepted
mkdir -p "$T/pm-link"
ln -sf "$STUB/podman" "$T/pm-link/podman"
path_stat_stub "$T/st-ptarget" "$STUB/podman" 1000 755
sed -e "s|^PROFILE_PODMAN_LIST=.*\$|PROFILE_PODMAN_LIST=\"$T/pm-link/podman\"|" -e "s|^BIN=.*\$|BIN=$T/st-ptarget|" "$EP" >"$EP.lnk"
new_job
: >"$T/podman.log"
rc_is "podman path: a candidate that is a symlink to a runner-owned binary is refused (exit 2)" 2 env PATH="$STUB:$PATH" RA_BASE="$BASE" RA_ADMISSION_CONFIG="$NOCONFIG" SSH_ORIGINAL_COMMAND="run2 $JOB_ID py312 1 1g 5 0 $B64" bash "$EP.lnk"
check "podman path: symlink candidate: no container started" bash -c '! grep -q "^run " "$1"' _ "$T/podman.log"
new_job
rc_is "podman path (control): everything in place, run2 passes again" 0 ep "run2 $JOB_ID py312 1 1g 5 0 $B64"

# ======================= 2f. exported shell functions do not run (round 7) ====================================
# Defense in depth: an sshd forced command does not normally carry BASH_FUNC_* variables, but if one did, a function named
# like a tool must never take the tool's place.
new_job
rm -f "$T/fn-ran"
fnbody="() { echo ran >>$T/fn-ran; return 0; }"
rc_is "functions: exported env, podman, timeout, rm and stat functions do not run (run2 with deps)" 0 env "BASH_FUNC_env%%=$fnbody" "BASH_FUNC_podman%%=$fnbody" "BASH_FUNC_timeout%%=$fnbody" "BASH_FUNC_rm%%=$fnbody" "BASH_FUNC_stat%%=$fnbody" PATH="$STUB:$PATH" RA_BASE="$BASE" RA_ADMISSION_CONFIG="$NOCONFIG" SSH_ORIGINAL_COMMAND="run2 $JOB_ID py311 1 1g 5 1 $B64" bash "$EP"
check "functions: none of the exported functions ran" bash -c '[ ! -e "$1" ]' _ "$T/fn-ran"
check "functions: the run really used the stub podman (the request was served)" bash -c 'grep -q "^run " "$1"' _ "$T/podman.log"

# tools in front of PATH never stand in for the ones the run2 branch calls by absolute path (BIN)
mkdir -p "$T/evilbin"
for tool in env timeout getent ls; do
    printf '#!/bin/sh\necho "%s ran" >>"%s/evil-ran"\nexec "%s" "$@"\n' "$tool" "$T" "$STUB/$tool" >"$T/evilbin/$tool"
    chmod +x "$T/evilbin/$tool"
done
rm -f "$T/evil-ran"
new_job
# the entrypoint exports its own PATH (PROFILE_PATH) for the run2 branch; the copy puts the look-alikes first in it too
sed "s|^PROFILE_PATH=.*\$|PROFILE_PATH=$T/evilbin:$STUB:/usr/bin:/bin|" "$EP" >"$EP.evil"
rc_is "absolute tools: run2 passes with look-alike env, timeout, getent and ls first on PATH" 0 env PATH="$T/evilbin:$STUB:$PATH" RA_BASE="$BASE" RA_ADMISSION_CONFIG="$NOCONFIG" SSH_ORIGINAL_COMMAND="run2 $JOB_ID py311 1 1g 5 1 $B64" bash "$EP.evil"
check "absolute tools: none of the look-alikes ran" bash -c '[ ! -e "$1" ]' _ "$T/evil-ran"

# ======================= 2g. nothing external runs before the dispatch (round 8) ================================
# A look-alike for every external tool name, first on the caller's PATH. Whatever the entrypoint does before it reads the
# verb (and for a refused or unknown request) must not execute one. The verbs run, ping and the rest use their own tools
# by name as before (unchanged); ping is checked for the tools the START of the script used.
mkdir -p "$T/evil8"
for tool in dirname basename realpath id stat cat cut sed grep awk date mkdir rm ls find tr head tail sort wc sha256sum readlink getent env timeout flock sleep df du mktemp cp mv install chmod chown tar uname podman; do
    printf '#!/bin/sh\necho "%s" >>"%s/evil8-ran"\nexec "%s" "$@"\n' "$tool" "$T" "$(command -v "$tool")" >"$T/evil8/$tool"
    chmod +x "$T/evil8/$tool"
done
evil8_run() { # REQUEST: the entrypoint copy, look-alikes first on PATH
    rm -f "$T/evil8-ran"
    OUT="$(env PATH="$T/evil8:$STUB:$PATH" RA_BASE="$BASE" RA_ADMISSION_CONFIG="$NOCONFIG" SSH_ORIGINAL_COMMAND="$1" bash "$EP" 2>&1 </dev/null)" && RC=0 || RC=$?
}
evil8_run "bogus-verb"
case "$OUT" in *"refused: unknown request"*) ok "early: an unknown verb is refused" ;; *) bad "early: an unknown verb is refused: $OUT" ;; esac
check "early: unknown verb: no look-alike tool ran at all" bash -c '[ ! -e "$1" ]' _ "$T/evil8-ran"
evil8_run "bad;chars"
check "early: a request with bad characters: no look-alike tool ran" bash -c '[ ! -e "$1" ]' _ "$T/evil8-ran"
# no XDG_RUNTIME_DIR given: the default uses $EUID, not a look-alike id (the copy points the default at a directory of ours)
mkdir -p "$T/runuser/$(id -u)"
sed "s|/run/user/|$T/runuser/|" "$EP" >"$EP.xdg"
rm -f "$T/evil8-ran"
OUT="$(env -u XDG_RUNTIME_DIR PATH="$T/evil8:$STUB:$PATH" RA_BASE="$BASE" RA_ADMISSION_CONFIG="$NOCONFIG" SSH_ORIGINAL_COMMAND="bogus-verb" bash "$EP.xdg" 2>&1 </dev/null)" && RC=0 || RC=$?
case "$OUT" in *"refused: unknown request"*) ok "early: with no XDG_RUNTIME_DIR the default is used and the request is read" ;; *) bad "early: with no XDG_RUNTIME_DIR the default is used: $OUT" ;; esac
check "early: no XDG_RUNTIME_DIR: no look-alike tool ran" bash -c '[ ! -e "$1" ]' _ "$T/evil8-ran"
evil8_run "ping"
case "$OUT" in *"ra-runner ok"*) ok "early: ping answers" ;; *) bad "early: ping answers: $OUT" ;; esac
check "early: ping: dirname, realpath, id, stat, cut, getent, env, timeout, awk, basename, readlink did not run" bash -c '! grep -Eqx "dirname|realpath|id|stat|cut|getent|env|timeout|awk|basename|readlink" "$1" 2>/dev/null' _ "$T/evil8-ran"

# ======================= 3. hostile profile names: refused before any podman call ===========================
new_job
HID="$JOB_ID"
hostile() { # LABEL PROFILE  (the profile is placed in the request as one argument)
    local label="$1" prof="$2"
    : >"$T/podman.log"
    rc_is "hostile profile ($label): refused with exit 2" 2 ep "run2 $HID $prof 1 1g 5 0 $B64"
    check "hostile profile ($label): no podman call, no job data touched" untouched "$HID"
}
hostile "PY311 upper case" PY311
hostile "Py311" Py311
hostile "py3.11" py3.11
hostile "py310" py310
hostile "py314" py314
hostile "python311" python311
hostile "py31" py31
hostile "py3111" py3111
hostile "NODE" NODE
hostile "node20" node20
hostile "Visual" Visual
hostile "visual2" visual2
hostile "GYST-SEC upper case" GYST-SEC
hostile "gyst_sec underscore" gyst_sec
hostile "gyst-sec2 suffix" gyst-sec2
hostile "gyst-sec/ slash" gyst-sec/
hostile "image name" localhost/ra-runner:2
hostile "image name with digest" "localhost/ra-runner-py311:0123456789abcdef"
hostile "absolute path" /etc/passwd
hostile "relative path" ../py311
hostile "path inside" py311/../node
hostile "dot" .
hostile "dot dot" ..
hostile "equals" py311=x
hostile "colon" py311:latest
hostile "plus" py311+
hostile "dash" -py311
hostile "dash dash" --privileged
hostile "dash v" "-v"
hostile "semicolon" 'py311;id'
hostile "dollar paren" 'py311$(id)'
hostile "backtick" 'py311`id`'
hostile "pipe" 'py311|id'
hostile "ampersand" 'py311&&id'
hostile "redirect" 'py311>x'
hostile "quote" "py311'"
hostile "double quote" 'py311"'
hostile "backslash" 'py311\'
hostile "glob" 'py3*'
hostile "question" 'py31?'
hostile "brace" 'py{311,312}'
hostile "newline" "py311"$'\n'"x"
hostile "tab" "py311"$'\t'"x"
hostile "carriage return" "py311"$'\r'
hostile "NUL stripped by the shell, escape char" "py311"$'\033'
hostile "bell" "py311"$'\a'
hostile "non-ASCII" "py311é"
hostile "full-width digit" "py３11"
hostile "over-long (4000 chars)" "$(printf 'p%.0s' $(seq 1 4000))"
hostile "over-long past the request cap" "$(printf 'p%.0s' $(seq 1 8100))"
# empty profile and a trailing space collapse the word split: the argument count is wrong, so refuse
: >"$T/podman.log"
rc_is "hostile profile (empty): refused" 2 ep "run2 $HID  1 1g 5 0 $B64"
check "hostile profile (empty): no podman call, no job data touched" untouched "$HID"
rc_is "hostile profile (profile and a space at the end): refused" 2 ep "run2 $HID py311 1 1g 5 0 $B64 py311 "
check "hostile profile (trailing token): no podman call" untouched "$HID"
rc_is "hostile profile (two profiles): refused" 2 ep "run2 $HID py311 node 1 1g 5 0 $B64"
check "hostile profile (two profiles): no podman call" untouched "$HID"
rc_is "hostile profile (wrong argument order, python version in the slot): refused" 2 ep "run2 $HID 3.11 1 1g 5 0 $B64"
check "hostile profile (old argument order): no podman call" untouched "$HID"
# the same hostile name in a job that does not exist: still refused as a bad profile, not looked up
: >"$T/podman.log"
rc_is "hostile profile (job missing): refused with exit 2" 2 ep "run2 ffffffffffffffff 'py311' 1 1g 5 0 $B64"
# a profile that is valid but sent for a job id that is not 16 hex: refused
rc_is "run2: a bad job id is refused" 2 ep "run2 xyz py311 1 1g 5 0 $B64"
check "run2: nothing reached podman for a bad id" untouched "$HID"
# negative control for the guard: the valid name goes through, so the hostile list proves the check, not a broken harness
rc_is "control: the exact name py311 passes with the same arguments" 0 ep "run2 $HID py311 1 1g 5 0 $B64"
# the other fields keep their own limits
new_job
CID="$JOB_ID"
: >"$T/podman.log"
rc_is "run2: cpus 17 refused" 2 ep "run2 $CID py311 17 1g 5 0 $B64"
rc_is "run2: cpus 08 refused" 2 ep "run2 $CID py311 08 1g 5 0 $B64"
rc_is "run2: memory 65g refused" 2 ep "run2 $CID py311 1 65g 5 0 $B64"
rc_is "run2: timeout 4 refused" 2 ep "run2 $CID py311 1 1g 4 0 $B64"
rc_is "run2: timeout 7201 refused" 2 ep "run2 $CID py311 1 1g 7201 0 $B64"
rc_is "run2: deps flag 3 refused" 2 ep "run2 $CID py311 1 1g 5 3 $B64"
rc_is "run2: deps flag -1 refused" 2 ep "run2 $CID py311 1 1g 5 -1 $B64"
rc_is "run2: deps flag abc refused" 2 ep "run2 $CID py311 1 1g 5 abc $B64"
rc_is "run2: deps flag 02 refused" 2 ep "run2 $CID py311 1 1g 5 02 $B64"
rc_is "run2: bad command encoding refused" 2 ep "run2 $CID py311 1 1g 5 0 AA-A"
rc_is "run2: 7 arguments refused (usage)" 2 ep "run2 $CID py311 1 1g 5 $B64"
rc_is "run2: 9 arguments refused (the old shape)" 2 ep "run2 $CID py311 1 1g 5 0 0 $B64"
check "run2: no limit refusal reached podman or wrote a command file" bash -c '[ ! -s "$1" ] && [ ! -e "$2/jobs/$3/host/command.sh" ]' _ "$T/podman.log" "$BASE" "$CID"
rmdir "$BASE/jobs/$CID/src"
rc_is "run2: no source tree is refused" 2 ep "run2 $CID py311 1 1g 5 0 $B64"

# ======================= 4. the mapping file: missing or malformed refuses ==================================
map_case() { # LABEL (content on stdin)
    local label="$1"
    cat >"$MAP"
    chmod 0644 "$MAP"
    new_job
    : >"$T/podman.log"
    rc_is "mapping ($label): run2 refused with exit 2" 2 ep "run2 $JOB_ID py311 1 1g 5 0 $B64"
    check "mapping ($label): no podman call, no job data touched" untouched "$JOB_ID"
}
rm -f "$MAP"
new_job
: >"$T/podman.log"
rc_is "mapping (missing): run2 refused with exit 2" 2 ep "run2 $JOB_ID py311 1 1g 5 0 $B64"
check "mapping (missing): no podman call, no job data touched" untouched "$JOB_ID"
ln -s "$T/etc/elsewhere" "$MAP"
new_job
: >"$T/podman.log"
rc_is "mapping (dangling symlink): run2 refused with exit 2" 2 ep "run2 $JOB_ID py311 1 1g 5 0 $B64"
rm -f "$MAP"
map_case "empty" </dev/null
map_case "profile line missing" < <(write_map; grep -v '^py311=' "$MAP")
write_map
map_case "duplicate profile" < <(cat "$MAP"; echo "py311=localhost/ra-runner-py311:$H311 $I311")
write_map
map_case "six lines, one profile twice and one missing" <<EOF
py311=localhost/ra-runner-py311:$H311 $I311
py311=localhost/ra-runner-py311:$H312 $I312
py313=localhost/ra-runner-py313:$H313 $I313
node=localhost/ra-runner-node:$HNODE $INODE
visual=localhost/ra-runner-visual:$HVIS $IVIS
gyst-sec=localhost/ra-runner-gyst-sec:$HSEC $ISEC
EOF
write_map
map_case "unknown profile line" < <(cat "$MAP"; echo "gpu=localhost/ra-runner-gpu:$H311 $I311")
write_map
map_case "image of another profile" <<EOF
py311=localhost/ra-runner-py312:$H311 $I311
py312=localhost/ra-runner-py312:$H312 $I312
py313=localhost/ra-runner-py313:$H313 $I313
node=localhost/ra-runner-node:$HNODE $INODE
visual=localhost/ra-runner-visual:$HVIS $IVIS
gyst-sec=localhost/ra-runner-gyst-sec:$HSEC $ISEC
EOF
map_case "registry name" <<EOF
py311=docker.io/library/python:$H311
py312=localhost/ra-runner-py312:$H312 $I312
py313=localhost/ra-runner-py313:$H313 $I313
node=localhost/ra-runner-node:$HNODE $INODE
visual=localhost/ra-runner-visual:$HVIS $IVIS
gyst-sec=localhost/ra-runner-gyst-sec:$HSEC $ISEC
EOF
map_case "tag instead of a content hash" <<EOF
py311=localhost/ra-runner-py311:latest
py312=localhost/ra-runner-py312:$H312 $I312
py313=localhost/ra-runner-py313:$H313 $I313
node=localhost/ra-runner-node:$HNODE $INODE
visual=localhost/ra-runner-visual:$HVIS $IVIS
gyst-sec=localhost/ra-runner-gyst-sec:$HSEC $ISEC
EOF
map_case "short hash" <<EOF
py311=localhost/ra-runner-py311:0123
py312=localhost/ra-runner-py312:$H312 $I312
py313=localhost/ra-runner-py313:$H313 $I313
node=localhost/ra-runner-node:$HNODE $INODE
visual=localhost/ra-runner-visual:$HVIS $IVIS
gyst-sec=localhost/ra-runner-gyst-sec:$HSEC $ISEC
EOF
map_case "trailing option text" <<EOF
py311=localhost/ra-runner-py311:$H311 $I311 --privileged
py312=localhost/ra-runner-py312:$H312 $I312
py313=localhost/ra-runner-py313:$H313 $I313
node=localhost/ra-runner-node:$HNODE $INODE
visual=localhost/ra-runner-visual:$HVIS $IVIS
gyst-sec=localhost/ra-runner-gyst-sec:$HSEC $ISEC
EOF
map_case "old format (tag only, no image ID)" <<EOF
py311=localhost/ra-runner-py311:$H311
py312=localhost/ra-runner-py312:$H312 $I312
py313=localhost/ra-runner-py313:$H313 $I313
node=localhost/ra-runner-node:$HNODE $INODE
visual=localhost/ra-runner-visual:$HVIS $IVIS
gyst-sec=localhost/ra-runner-gyst-sec:$HSEC $ISEC
EOF
map_case "short image ID" <<EOF
py311=localhost/ra-runner-py311:$H311 ${I311:0:63}
py312=localhost/ra-runner-py312:$H312 $I312
py313=localhost/ra-runner-py313:$H313 $I313
node=localhost/ra-runner-node:$HNODE $INODE
visual=localhost/ra-runner-visual:$HVIS $IVIS
gyst-sec=localhost/ra-runner-gyst-sec:$HSEC $ISEC
EOF
map_case "upper case image ID" <<EOF
py311=localhost/ra-runner-py311:$H311 ${I311^^}
py312=localhost/ra-runner-py312:$H312 $I312
py313=localhost/ra-runner-py313:$H313 $I313
node=localhost/ra-runner-node:$HNODE $INODE
visual=localhost/ra-runner-visual:$HVIS $IVIS
gyst-sec=localhost/ra-runner-gyst-sec:$HSEC $ISEC
EOF
map_case "image ID with an option appended" <<EOF
py311=localhost/ra-runner-py311:$H311 $I311 --privileged
py312=localhost/ra-runner-py312:$H312 $I312
py313=localhost/ra-runner-py313:$H313 $I313
node=localhost/ra-runner-node:$HNODE $INODE
visual=localhost/ra-runner-visual:$HVIS $IVIS
gyst-sec=localhost/ra-runner-gyst-sec:$HSEC $ISEC
EOF
map_case "blank line" < <(write_map; echo; cat "$MAP")
write_map
# a bad line for ANOTHER profile also refuses (the whole file is checked), proving the file is read as one unit
map_case "bad line for a profile that was not asked for" <<EOF
py311=localhost/ra-runner-py311:$H311 $I311
py312=localhost/ra-runner-py312:$H312 $I312
py313=localhost/ra-runner-py313:$H313 $I313
node=localhost/ra-runner-node:$HNODE $INODE
visual=localhost/ra-runner-visual:$HVIS $IVIS
gyst-sec=localhost/ra-runner-gyst-sec:XYZ
EOF
write_map
# the old verb does not read the mapping: it still runs with the mapping broken
rm -f "$MAP"
new_job
: >"$T/podman.log"
rc_is "old verb: still runs when the mapping file is missing" 0 ep "run $JOB_ID 3.11 1 1g 5 0 0 $B64"
write_map
# the file trust walk is reused: a mapping that the stub reports as writable by others is refused
mkdir -p "$T/stub-writable"
cat >"$T/stub-writable/stat" <<'EOF2'
#!/bin/sh
if [ "$1" = -c ] && [ "$2" = %u ]; then echo 0; exit 0; fi
if [ "$1" = -c ] && [ "$2" = %a ]; then echo 666; exit 0; fi
exec /usr/bin/stat "$@"
EOF2
chmod +x "$T/stub-writable/stat"
binvariant "$T/stub-writable"
new_job
: >"$T/podman.log"
rc_is "mapping (group and world writable): run2 refused" 2 env PATH="$STUB:$PATH" RA_BASE="$BASE" RA_ADMISSION_CONFIG="$NOCONFIG" SSH_ORIGINAL_COMMAND="run2 $JOB_ID py311 1 1g 5 0 $B64" bash "$(mkepbin "$T/stub-writable")"
check "mapping (writable): no podman call" untouched "$JOB_ID"

# ======================= 5. the profile files: pinned, consistent, matching the entrypoint ===================
# The pin gate must be in ACTIVE lines: a commented-out gate, or a mention in a comment, does not count.
active_lines() { grep -Ev '^[[:space:]]*#' "$1"; }
pin_gate_active() { # FILE
    local f="$1" a args
    active_lines "$f" | grep -Eq "^[[:space:]]*chk_img\(\) \{.*@sha256:\[0-9a-f\]\{64\}" || return 1
    args="$(active_lines "$f" | sed -n 's/^ARG \([A-Z_]*_IMAGE\)$/\1/p' | sort -u)"
    [ -n "$args" ] || return 1
    for a in $args; do
        active_lines "$f" | grep -Fq "chk_img $a \"\$$a\"; " || return 1
    done
}
PDIR="$RUNNER_DIR/profiles"
cfiles=("$PDIR"/Containerfile.*)
check "containerfiles: six profile Containerfiles are collected" test "${#cfiles[@]}" -eq 6
names=""
for f in "${cfiles[@]}"; do names="$names ${f##*Containerfile.}"; done
check "containerfiles: exactly gyst-sec node py311 py312 py313 visual" test "$(printf '%s\n' $names | sort | tr '\n' ' ')" = "gyst-sec node py311 py312 py313 visual "
check "entrypoint: the profile case lists exactly those six" bash -c \
    'grep -q "py311 | py312 | py313 | node | visual | gyst-sec)" "$1" || grep -q "py311|py312|py313|node|visual|gyst-sec)" "$1"' _ "$EP_PROD"
for f in "${cfiles[@]}"; do
    n="${f##*/}"
    check "$n: every FROM names a build argument (no literal tag)" bash -c \
        '! grep -E "^FROM " "$1" | grep -vE "^FROM \\$\{[A-Z_]+\}( AS [a-z]+)?\$"' _ "$f"
    check "$n: the pin gate is active (non-comment lines): chk_img defined with the digest rule, called for every image argument" pin_gate_active "$f"
    check "$n: no unpinned tool install (no pip install, no npm install, no curl|sh)" bash -c \
        '! grep -Eq "pip install|npm install|npm i |curl[^|]*\|[ ]*(ba)?sh|apt-get install" "$1"' _ "$f"
    check "$n: ends with the tini entrypoint and a read-only friendly workdir" bash -c \
        'grep -q "^ENTRYPOINT \[\"/usr/bin/tini\", \"--\"\]" "$1" && grep -q "^WORKDIR /job" "$1"' _ "$f"
    check "$n: has no ADD of a URL and no secret" bash -c '! grep -Eq "^ADD |TOKEN|PASSWORD|SECRET" "$1"' _ "$f"
done
# The pin gate must be in ACTIVE lines: a commented-out gate, or a mention in a comment, does not count.
# negative cases: the gate only in a comment, or one image argument no longer checked, must NOT pass
for f in "${cfiles[@]}"; do
    sed 's/^    chk_img() /    # chk_img() /' "$f" >"$T/gate-commented"
    check_not "${f##*/}: the pin gate check bites on a commented-out gate" pin_gate_active "$T/gate-commented"
    sed 's/^    chk_img DEBIAN_IMAGE .*$/    # chk_img DEBIAN_IMAGE/' "$f" >"$T/gate-missing"
    check_not "${f##*/}: the pin gate check bites when an image argument is not checked" pin_gate_active "$T/gate-missing"
done
# the three Python files differ only in the version token
norm_version() { # FILE MAJORMINOR_DIGITS (11, 12 or 13): the version spelled out in every form it takes
    sed -e "s/3$2/XXX/g" -e 's/3\\\?\.'"$2"'/X.XX/g' "$1"
}
same_but_version() { # FILE_A DIGITS_A FILE_B DIGITS_B
    diff <(norm_version "$1" "$2") <(norm_version "$3" "$4") >/dev/null
}
for v in 12 13; do
    check "containerfiles: py3$v differs from py311 only in the version" same_but_version "$PDIR/Containerfile.py311" 11 "$PDIR/Containerfile.py3$v" "$v"
done
check_not "containerfiles: the sameness check bites (py311 against node differs)" same_but_version "$PDIR/Containerfile.py311" 11 "$PDIR/Containerfile.node" 11
check "node Containerfile: no Python and no uv" bash -c '! grep -Eqi "uv python|python3\.1|UV_IMAGE" "$1"' _ "$PDIR/Containerfile.node"
check "visual Containerfile: installs chromium and the ra-chromium wrapper" bash -c 'grep -q "chromium" "$1" && grep -q "ra-chromium" "$1"' _ "$PDIR/Containerfile.visual"
check "py311 Containerfile: no chromium" bash -c '! grep -qi "ra-chromium" "$1"' _ "$PDIR/Containerfile.py311"
check "gyst-sec Containerfile: no chromium and no node, sets ZIZMOR_OFFLINE=true" bash -c \
    '! grep -Eqi "ra-chromium|NODE_IMAGE|chromium|fonts-" "$1" && grep -Fq "ZIZMOR_OFFLINE=true" "$1"' _ "$PDIR/Containerfile.gyst-sec"

# ======================= 6. ra-tools install-apt with names ====================================================
RT="$RUNNER_DIR/ra-tools"
MF="$RUNNER_DIR/tools.toml"
rc_is "ra-tools: install-apt with two names installs exactly those (dry)" 0 env RA_TOOLS_DRY=1 bash "$RT" install-apt "$MF" git tini
check "ra-tools: the apt line names git and tini at manifest versions and nothing else" bash -c \
    'printf "%s\n" "$1" | grep -E "^\+ apt-get install" | grep -Eq "^\+ apt-get install -y --no-install-recommends git=[^ ]+ tini=[^ ]+\$"' _ "$OUT"
rc_is "ra-tools: install-apt with no names still installs every apt tool (dry)" 0 env RA_TOOLS_DRY=1 bash "$RT" install-apt "$MF"
check "ra-tools: the no-name form includes chromium" bash -c 'printf "%s\n" "$1" | grep -q "chromium="' _ "$OUT"
rc_is "ra-tools: a name that is not an apt tool of the manifest is refused" 2 env RA_TOOLS_DRY=1 bash "$RT" install-apt "$MF" git nope
rc_is "ra-tools: a pip tool name is refused as an apt name" 2 env RA_TOOLS_DRY=1 bash "$RT" install-apt "$MF" ruff
rc_is "ra-tools: a name with a shell character is refused" 2 env RA_TOOLS_DRY=1 bash "$RT" install-apt "$MF" 'git;id'
check "ra-tools: the Containerfile apt lists are all apt tools of the manifest" bash -c \
    'for f in "$1"/Containerfile.*; do l="$(sed -n "s|^RUN ra-tools install-apt /usr/share/ra-runner/tools.toml||p" "$f" | sed "s| *\\\\\$||")"; [ -z "$l" ] || RA_TOOLS_DRY=1 bash "$2" install-apt "$3" $l >/dev/null || exit 1; done' _ "$PDIR" "$RT" "$MF"
check "py and gyst-sec profiles: no chromium and no fonts in the apt list" bash -c '! grep -E "^RUN ra-tools install-apt" "$1"/Containerfile.py3* "$1"/Containerfile.node "$1"/Containerfile.gyst-sec | grep -Eq "chromium|fonts"' _ "$PDIR"

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
