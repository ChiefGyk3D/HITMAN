#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Rehearsal of runner/laptop/11-install-profiles.sh (agent-47#60) against a COPY in a private temp directory,
# with a stub podman. Nothing here touches the live runner, /etc, /srv or a real image store.
#   - dry run changes nothing,
#   - a good run builds, installs, passes the live check through the installed entrypoint copy, leaves no residue,
#   - a deliberately broken run (a wrong interpreter version, a failed build, a broken manifest) rolls back or
#     refuses with the old files byte for byte as they were, the images it built removed and the ones that were
#     there before kept,
#   - the rehearsal switches are refused on a live run.
# What this cannot show: a real image build (network), rootless podman, the runuser switch, the root-owned trust
# walk. Those are checked by the live run itself (its own live check) and listed as NOT VERIFIED in the report.
#
#   bash tests/runner/install-profiles.sh     (RUNNER_DIR=/path/to/copy to prove a revert)

set -u
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd -- "$HERE/../.." && pwd)"
RUNNER_DIR="${RUNNER_DIR:-$REPO/bladerunner/runner}"
# shellcheck source=common.sh
. "$HERE/common.sh"

SCRIPT="$RUNNER_DIR/laptop/11-install-profiles.sh"
STUBS="$T/stubs"
SHIMS="$T/shims"
PSTATE="$T/pstate"
mkdir -p "$STUBS" "$SHIMS" "$PSTATE" "$T/runtime"
export XDG_RUNTIME_DIR="$T/runtime"

# The copy of the runner sources the script installs from.
SRC="$T/src"
mkdir -p "$SRC/profiles"
cp -- "$RUNNER_DIR/ra-runner-entrypoint" "$RUNNER_DIR/ra-tools" "$RUNNER_DIR/tools.toml" "$RUNNER_DIR/ra-build-requires" "$SRC/"
cp -- "$RUNNER_DIR"/profiles/Containerfile.* "$SRC/profiles/"
# the source must be closed to group and others (the script refuses it otherwise); a umask of 002 would leave it open
chmod 0755 "$SRC" "$SRC/profiles"
find "$SRC" -type f -exec chmod 0644 {} +

# stat: every file looks root owned and closed to others, so the entrypoint trust walk passes in the copy.
cat >"$STUBS/stat" <<'EOF'
#!/bin/sh
if [ "$1" = -c ] && [ "$2" = %u ]; then echo 0; exit 0; fi
if [ "$1" = -c ] && [ "$2" = %a ]; then echo 755; exit 0; fi
exec /usr/bin/stat "$@"
EOF
cat >"$STUBS/timeout" <<'EOF'
#!/bin/sh
while [ "${1#--}" != "$1" ]; do shift; done
shift
exec "$@"
EOF
# podman: a stateful stub. Images live in $PSTATE/images (one tag per line); $PSTATE/ids holds "TAG ID" lines, the
# last line for a tag wins. The global options --root and --runroot are recorded and dropped.
export PSTATE SHIMS
cat >"$STUBS/podman" <<'EOF'
#!/bin/bash
roots=""
[ "${1:-}" = --remote=false ] && shift
while [ "${1:-}" = --root ] || [ "${1:-}" = --runroot ]; do
    [ "$1" = --root ] && roots="$2"
    shift 2
done
echo "$*" >>"$PSTATE/calls.log"
# the mode of the store root at the moment of each call (the build and the runner's own calls)
if [ -n "${STORE_UNDER_TEST:-}" ]; then
    case "$1" in
    build) echo "build $(/usr/bin/stat -c %a "$STORE_UNDER_TEST")" >>"$PSTATE/modes.log" ;;
    images | run) [ -z "$roots" ] && echo "runner $(/usr/bin/stat -c %a "$STORE_UNDER_TEST")" >>"$PSTATE/modes.log" ;;
    esac
fi
echo "root=${roots:-none} env=${CONTAINERS_STORAGE_CONF:-none} cc=${CONTAINERS_CONF:-none} ovr=${CONTAINERS_CONF_OVERRIDE:-none} reg=${CONTAINERS_REGISTRIES_CONF:-none} xdg=${XDG_CONFIG_HOME:-none} :: $*" >>"$PSTATE/roots.log"
# a user containers.conf with a bind mount would be applied by the real podman unless CONTAINERS_CONF names another file
if [ "$1" = run ] && [ -z "${CONTAINERS_CONF:-}" ] && [ -f "${XDG_CONFIG_HOME:-${STUB_HOME_CONFIG:-/nonexistent}}/containers/containers.conf" ] &&
    grep -q '^mounts' "${XDG_CONFIG_HOME:-$STUB_HOME_CONFIG}/containers/containers.conf"; then echo "mount applied from the user containers.conf" >>"$PSTATE/mounts.log"; fi
has_id() { grep -q -- " $1\$" "$PSTATE/ids" 2>/dev/null || grep -Fxq -- "$1" "$PSTATE/untagged" 2>/dev/null; }
# a container (any state) references STUB_CONTAINER_ANCESTOR (an ID or a tag)
in_use() { [ -n "${STUB_CONTAINER_ANCESTOR:-}" ] && [ "$1" = "$STUB_CONTAINER_ANCESTOR" ]; }
case "$1" in
info)
    case "${*: -1}" in *ServiceIsRemote*) echo false ;; *GraphRoot*) echo "$PSTATE/graph" ;; *RunRoot*) echo "$PSTATE/run" ;; esac
    exit 0
    ;;
image)
    ref="${*: -1}"
    if [ "$2" = inspect ]; then
        case "$*" in
        *ReadOnly*)
            # the real podman 5.4.2 answer: ReadOnly is not an inspect field
            echo 'Error: template: inspect:1:13: executing "inspect" at <.ReadOnly>: can'"'"'t evaluate field ReadOnly in type interface {}' >&2
            exit 125
            ;;
        esac
        id="$(grep -F -- "$ref " "$PSTATE/ids" 2>/dev/null | tail -n 1 | cut -d' ' -f2)"
        # STUB_RETAG=1: the tag now points at a different image than the one that was just built
        [ "${STUB_RETAG:-0}" = 1 ] && id="$(printf evil | sha256sum | cut -c1-64)"
        # an image that was put in the store by hand (no build) has a stable made-up ID
        [ -z "$id" ] && grep -Fxq -- "$ref" "$PSTATE/images" 2>/dev/null && id="$(printf 'pre:%s' "$ref" | sha256sum | cut -c1-64)"
        [ -n "$id" ] && echo "$id"
        exit 0
    fi
    [ "$2" = exists ] && { grep -Fxq -- "$3" "$PSTATE/images" 2>/dev/null || has_id "$3"; }
    exit $?
    ;;
ps)
    for arg in "$@"; do
        case "$arg" in ancestor=*) a="${arg#ancestor=}"; in_use "$a" && echo "container-of-$a" ;; esac
    done
    exit 0
    ;;
images)
    if [ "$*" = "images --all --no-trunc --format {{.ID}}" ]; then
        n="$(cat "$PSTATE/img.count" 2>/dev/null || echo 0)"; n=$((n + 1)); echo "$n" >"$PSTATE/img.count"
        if [ -n "${STUB_FAIL_IMAGES_FROM:-}" ] && [ "$n" -ge "$STUB_FAIL_IMAGES_FROM" ]; then echo "stub: images failed" >&2; exit 125; fi
        { cut -d' ' -f2 "$PSTATE/ids" 2>/dev/null; cat "$PSTATE/untagged" 2>/dev/null; } | sort -u | sed 's/^/sha256:/'
        exit 0
    fi
    [ "$*" = "images --all --no-trunc --format {{.ID}} {{.ReadOnly}}" ] || [ "$*" = "images --no-trunc --format {{.ID}} {{.ReadOnly}}" ] || { echo "stub: unexpected images arguments: $*" >&2; exit 125; }
    # like the real command: with a storage configuration that lists the root store, its images are read-only; the runner's
    # own store is always listed (not read-only). Without the configuration the root store is invisible.
    if [ -n "${CONTAINERS_STORAGE_CONF:-}" ]; then
        for id in $(cut -d' ' -f2 "$PSTATE/ids" 2>/dev/null | sort -u); do
            echo "sha256:$id true"
            [ "${STUB_OWN_COPY:-0}" = 1 ] && echo "sha256:$id false"
            # an intermediate or dangling image of the runner's own store: listed only with --all
            if [ "${STUB_OWN_INTERMEDIATE:-0}" = 1 ]; then case "$*" in *--all*) echo "sha256:$id false" ;; esac; fi
        done
    fi
    exit 0
    ;;
tag)
    [ "${STUB_FAIL_TAG:-0}" = 1 ] && exit 1
    echo "$3 $2" >>"$PSTATE/ids"
    grep -Fxq -- "$3" "$PSTATE/images" 2>/dev/null || echo "$3" >>"$PSTATE/images"
    exit 0
    ;;
build)
    tag="" file="" quiet=0
    while [ $# -gt 0 ]; do
        case "$1" in -t) tag="$2"; shift ;; -f) file="$2"; shift ;; -q) quiet=1 ;; esac
        shift
    done
    if [ -n "${STUB_FAIL_BUILD:-}" ] && [ "${file##*Containerfile.}" = "$STUB_FAIL_BUILD" ]; then echo "stub: build failed for $STUB_FAIL_BUILD" >&2; exit 1; fi
    # the build commits an UNTAGGED image and fails
    if [ -n "${STUB_COMMIT_UNTAGGED:-}" ] && [ "${file##*Containerfile.}" = "$STUB_COMMIT_UNTAGGED" ]; then
        printf 'untagged:%s' "$tag" | sha256sum | cut -c1-64 >>"$PSTATE/untagged"
        echo "stub: build died after an untagged commit" >&2
        exit 1
    fi
    id="$(printf '%s' "$tag" | sha256sum | cut -c1-64)"
    if [ -n "$roots" ]; then
        mkdir -p "$roots/overlay" "$roots/overlay/$id/diff/tmp"
        chmod "$([ -n "${STUB_STICKY_ONLY:-}" ] && echo 1755 || echo 1777)" "$roots/overlay/$id/diff/tmp"   # a base image's /tmp: sticky and world-writable; the installer must clear both bits
        echo "layer of $tag" >"$roots/overlay/layer-${tag##*:}"
        [ "${STUB_PLANT_WRITABLE:-0}" = 1 ] && chmod 0666 "$roots/overlay/layer-${tag##*:}"
        # a writable file deep inside a layer
        [ "${STUB_PLANT_DEEP:-0}" = 1 ] && { echo x >"$roots/overlay/$id/diff/payload"; chmod 0666 "$roots/overlay/$id/diff/payload"; }
    fi
    grep -Fxq -- "$tag" "$PSTATE/images" 2>/dev/null || echo "$tag" >>"$PSTATE/images"
    echo "$tag $id" >>"$PSTATE/ids"
    # the swap of a path component between the builds
    if [ -n "${STUB_BSWAP_DIR:-}" ] && [ -d "$STUB_BSWAP_DIR" ] && [ ! -L "$STUB_BSWAP_DIR" ]; then mv "$STUB_BSWAP_DIR" "$STUB_BSWAP_DIR.real" && ln -s "$STUB_BSWAP_TO" "$STUB_BSWAP_DIR"; fi
    # the build commits and tags the image, then fails before it reports the ID
    if [ -n "${STUB_COMMIT_FAIL:-}" ] && [ "${file##*Containerfile.}" = "$STUB_COMMIT_FAIL" ]; then echo "stub: build died after commit" >&2; exit 1; fi
    if [ "$quiet" = 1 ]; then echo "$id"; else echo "stub: built $tag"; fi
    exit 0
    ;;
rmi)
    case "$*" in *" -f "* | *" --force "*) echo "rmi -f used" >>"$PSTATE/force.log" ;; esac
    ref="${*: -1}"
    if in_use "$ref" && [ "${STUB_RMI_IGNORE_USE:-0}" != 1 ]; then echo "rmi: image is in use by a container" >&2; exit 2; fi
    [ "${STUB_FAIL_RMI:-0}" = 1 ] && { echo "rmi: stub: image is in use" >&2; exit 1; }
    if [[ $ref =~ ^[0-9a-f]{64}$ ]]; then
        grep -Fxv -- "$ref" "$PSTATE/untagged" >"$PSTATE/untagged.new" 2>/dev/null; mv -f "$PSTATE/untagged.new" "$PSTATE/untagged" 2>/dev/null || true
        # a tag goes with the image only when the image is what the tag points to NOW (the last line for the tag)
        for t in $(cut -d' ' -f1 "$PSTATE/ids" | sort -u); do
            last="$(grep -F -- "$t " "$PSTATE/ids" | tail -n 1 | cut -d' ' -f2)"
            [ "$last" = "$ref" ] || continue
            grep -Fxv -- "$t" "$PSTATE/images" >"$PSTATE/images.new"; mv -f "$PSTATE/images.new" "$PSTATE/images"
        done
        grep -v -- " $ref\$" "$PSTATE/ids" >"$PSTATE/ids.new"; mv -f "$PSTATE/ids.new" "$PSTATE/ids"
    else
        grep -Fxv -- "$ref" "$PSTATE/images" >"$PSTATE/images.new"; mv -f "$PSTATE/images.new" "$PSTATE/images"
        grep -v -- "^$ref " "$PSTATE/ids" >"$PSTATE/ids.new"; mv -f "$PSTATE/ids.new" "$PSTATE/ids"
    fi
    exit 0
    ;;
rm) exit 0 ;;
run)
    cmdfile="" last="" prev=""
    for a in "$@"; do
        case "$a" in *:/run/ra-command:ro) cmdfile="${a%%:/run/ra-command:ro}" ;; esac
        prev="$last"; last="$a"
    done
    if [ -n "$cmdfile" ]; then
        sed 's|/usr/local/bin/||g' "$cmdfile" >"$PSTATE/cmd.sh"
        exec env STUB_PHASE=job PATH="$SHIMS:$PATH" bash "$PSTATE/cmd.sh"
    fi
    # a smoke check: bash -c COMMAND (the absolute /usr/local/bin names become shim names)
    cmd="${last//\/usr\/local\/bin\//}"
    exec env STUB_PHASE=smoke PATH="$SHIMS:$PATH" bash -c "$cmd"
    ;;
*) exit 0 ;;
esac
EOF
# cp fails when STUB_FAIL_CP=1 and the target is a *.new file: the restore copies of a rollback (a full disk)
cat >"$STUBS/cp" <<'EOF'
#!/bin/bash
if [ "${STUB_FAIL_CP:-0}" = 1 ]; then
    for last; do :; done
    case "$last" in *.new) echo "cp: stub: No space left on device" >&2; exit 1 ;; esac
fi
if [ "${STUB_FAIL_CP:-0}" = any ]; then echo "cp: stub: failed" >&2; exit 1; fi
if [ "${STUB_TRUNC_CP:-0}" = 1 ]; then
    for last; do :; done
    case "$last" in *.new) /usr/bin/cp "$@"; : >"$last"; exit 0 ;; esac
fi
exec /usr/bin/cp "$@"
EOF
# install writes a wrong byte into the staged Containerfile.node when STUB_CORRUPT_INSTALL=1 (a copy that does not read back)
cat >"$STUBS/install" <<'EOF'
#!/bin/bash
/usr/bin/install "$@" || exit $?
if [ "${STUB_CORRUPT_INSTALL:-0}" = 1 ]; then
    for last; do :; done
    case "$last" in */Containerfile.node) chmod u+w "$last"; echo x >>"$last" ;; esac
fi
EOF
# df: almost no free space when STUB_LOW_DISK=1, or only for the image store when STUB_LOW_DISK=store. When
# STUB_SWAP_DIR names a directory it is replaced ONCE by a symlink to STUB_SWAP_TO: a runner swapping a path component
# between the first check of the source and the copy.
cat >"$STUBS/df" <<'EOF'
#!/bin/sh
if [ -n "${STUB_SWAP_DIR:-}" ] && [ -d "$STUB_SWAP_DIR" ] && [ ! -L "$STUB_SWAP_DIR" ]; then
    mv "$STUB_SWAP_DIR" "$STUB_SWAP_DIR.real" && ln -s "$STUB_SWAP_TO" "$STUB_SWAP_DIR"
fi
if [ "${STUB_LOW_DISK:-0}" = 1 ]; then printf 'Avail\n1\n'; exit 0; fi
if [ "${STUB_LOW_DISK:-0}" = store ]; then
    for last; do :; done
    case "$last" in */store | */store/*) printf 'Avail\n1\n'; exit 0 ;; esac
fi
exec /usr/bin/df "$@"
EOF
# rm fails (and removes nothing) for a backup or stage directory when STUB_FAIL_RM=1: a cleanup that does not work
cat >"$STUBS/rm" <<'EOF'
#!/bin/bash
if [ "${STUB_FAIL_RM:-0}" = 1 ]; then
    for a; do
        case "$a" in *.profiles-backup.* | *.profiles-stage.*) echo "rm: stub: cannot remove $a" >&2; exit 1 ;; esac
    done
fi
exec /usr/bin/rm "$@"
EOF
# chmod: with STUB_CHMOD_NOOP=1 the store hardening (go-w,-t) does nothing, so the zero-sticky scan must catch it
cat >"$STUBS/chmod" <<'EOF'
#!/bin/bash
for a; do
    case "$a" in
    go-w,-t)
        [ -z "${STORE_UNDER_TEST:-}" ] || echo "harden $(/usr/bin/stat -c %a "$STORE_UNDER_TEST")" >>"$PSTATE/modes.log"
        # STUB_CHMOD_FOLLOW: a chmod that followed a symlink and changed a directory outside the store
        [ "${STUB_CHMOD_FOLLOW:-0}" != 1 ] || /usr/bin/chmod 0755 -- "$RA_REHEARSAL_SENTINEL"
        [ "${STUB_CHMOD_NOOP:-0}" != 1 ] || exit 0
        ;;
    esac
done
exec /usr/bin/chmod "$@"
EOF
chmod +x "$STUBS/stat" "$STUBS/timeout" "$STUBS/podman" "$STUBS/cp" "$STUBS/df" "$STUBS/install" "$STUBS/rm" "$STUBS/chmod"
manifest_version() { bash "$RUNNER_DIR/ra-tools" get "$RUNNER_DIR/tools.toml" "$1" version; }
for n in 11 12 13; do
    printf '#!/bin/sh\necho "Python %s"\n' "$(manifest_version "python3.$n")" >"$SHIMS/python3.$n"
done
# node prints a wrong version when STUB_BAD_NODE names the phase: smoke (before anything is installed) or job
# (after the install, during the live check): the deliberately broken runs
cat >"$SHIMS/node" <<EOF
#!/bin/sh
if [ "\${STUB_BAD_NODE:-}" = "\${STUB_PHASE:-}" ]; then echo "v0.0.1"; else echo "v$(manifest_version node)"; fi
EOF
printf '#!/bin/sh\necho "Chromium 1"\n' >"$SHIMS/chromium"
printf '#!/bin/sh\nexit 0\n' >"$SHIMS/ra-chromium"
for sec_tool in gitleaks zizmor actionlint shellcheck shfmt hadolint yamllint ruff mypy opa; do
    printf '#!/bin/sh\necho "%s ok"\n' "$sec_tool" >"$SHIMS/$sec_tool"
done
cat >"$SHIMS/ls" <<'EOF'
#!/bin/sh
if [ "$1" = /sys/class/net ]; then echo lo; exit 0; fi
exec /usr/bin/ls "$@"
EOF
cat >"$SHIMS/test" <<'EOF'
#!/bin/sh
exec /usr/bin/test "$@"
EOF
chmod +x "$SHIMS"/*

# The copy of the runner host: base, lib and etc.
BASE="$T/base" LIB="$T/lib" ETC="$T/etc" STORE="$T/store"
export STORE_UNDER_TEST="$STORE"
mkdir -p "$T/sentinel"
chmod 1777 "$T/sentinel"
export RA_REHEARSAL_SENTINEL="$T/sentinel"
mkdir -p "$STORE"
chmod 0755 "$STORE"
mkdir -p "$BASE/jobs" "$BASE/locks" "$LIB" "$ETC/ra-runner"
chmod 0755 "$LIB" "$ETC" "$ETC/ra-runner"  # the script walks these paths: the test umask must not leave them group-writable
printf 'RA_BASE=%s\nRA_IMAGE=localhost/ra-runner:2\n' "$BASE" >"$ETC/ra-runner.conf"
: >"$ETC/ra-runner/admission.defaults"
# the "old" install: an old entrypoint and an old list (so a rollback has something to restore)
printf '#!/bin/sh\necho OLD-ENTRYPOINT\n' >"$LIB/ra-runner-entrypoint"
chmod 0755 "$LIB/ra-runner-entrypoint"
printf 'OLD-LIST\n' >"$ETC/ra-runner/profile-images"
chmod 0644 "$ETC/ra-runner/profile-images"
cp -p "$LIB/ra-runner-entrypoint" "$T/old-entrypoint"
cp -p "$ETC/ra-runner/profile-images" "$T/old-list"
printf 'OLD-STORAGE-CONF\n' >"$ETC/ra-runner/storage.conf"
chmod 0644 "$ETC/ra-runner/storage.conf"
cp -p "$ETC/ra-runner/storage.conf" "$T/old-conf"
echo "localhost/ra-runner:2" >"$PSTATE/images"

run_script() { # args...
    env PATH="$STUBS:$PATH" "$SCRIPT" --user runner1 --src "$SRC" --rehearsal --base "$BASE" --lib-dir "$LIB" --etc-dir "$ETC" --store-dir "$STORE" "$@"
}
residue() { # nothing of the script is left behind
    [ -z "$(find "$LIB" "$ETC/ra-runner" -name '*.new' -o -name '.profiles-backup.*' -o -name '.profiles-stage.*' 2>/dev/null)" ] &&
        [ -z "$(find "$BASE/jobs" -mindepth 1 2>/dev/null)" ]
}
image_count() { grep -c '^localhost/ra-runner-' "$PSTATE/images" 2>/dev/null || true; }
old_state_intact() { cmp -s "$T/old-entrypoint" "$LIB/ra-runner-entrypoint" && cmp -s "$T/old-list" "$ETC/ra-runner/profile-images" && cmp -s "$T/old-conf" "$ETC/ra-runner/storage.conf"; }

# ======================= usage and refusals ================================================================
rc_is "refuse: no --user" 2 env PATH="$STUBS:$PATH" "$SCRIPT" --src "$SRC"
rc_is "refuse: --base without --rehearsal" 2 env PATH="$STUBS:$PATH" "$SCRIPT" --user runner1 --src "$SRC" --base "$BASE"
rc_is "refuse: a live run (no --rehearsal) when not root" 3 env PATH="$STUBS:$PATH" "$SCRIPT" --user runner1 --src "$SRC" --apply
rc_is "refuse: unknown argument" 2 env PATH="$STUBS:$PATH" "$SCRIPT" --user runner1 --frobnicate
rc_is "refuse: a path with a shell character" 2 env PATH="$STUBS:$PATH" "$SCRIPT" --user runner1 --src "$SRC" --rehearsal --base "$BASE;id" --lib-dir "$LIB" --etc-dir "$ETC"
check "refuse: none of those changed the copy" old_state_intact

# ======================= dry run =============================================================================
rc_is "dry run: exit 0" 0 run_script
case "$OUT" in *"DRY RUN: nothing was changed"*) ok "dry run: says nothing was changed" ;; *) bad "dry run: says nothing was changed" ;; esac
for pr in py311 py312 py313 node visual gyst-sec; do
    case "$OUT" in *"localhost/ra-runner-$pr:"*) ok "dry run: plans an image for $pr" ;; *) bad "dry run: plans an image for $pr" ;; esac
done
check "dry run: old files intact" old_state_intact
check "dry run: no image built" test "$(image_count)" -eq 0
check "dry run: no stage directory made" test ! -e "$BASE/build"
DRY_OUT="$OUT"

# ======================= a broken manifest refuses before any change ==========================================
cp -p "$SRC/tools.toml" "$T/tools.toml.good"
printf 'this is not a manifest\n' >"$SRC/tools.toml"
rc_is "broken manifest: refused with exit 2" 2 run_script --apply
check "broken manifest: nothing changed" old_state_intact
check "broken manifest: no stage directory, no image" bash -c '[ ! -e "$1/build" ] && [ "$2" -eq 0 ]' _ "$BASE" "$(image_count)"
cp -p "$T/tools.toml.good" "$SRC/tools.toml"

# ======================= deliberately broken run: wrong interpreter version -> rollback ========================
# An image that was there before must survive the rollback; the ones this run builds must go.
PREEXISTING="$(printf '%s\n' "$DRY_OUT" | sed -n 's/^  build \(localhost\/ra-runner-py311:[0-9a-f]*\) .*/\1/p')"
check "broken run setup: the dry run named the py311 tag" test -n "$PREEXISTING"
echo "$PREEXISTING" >>"$PSTATE/images"
rc_is "broken run (node reports the wrong version in the smoke check): exit 1" 1 env STUB_BAD_NODE=smoke PATH="$STUBS:$PATH" "$SCRIPT" --user runner1 --src "$SRC" --rehearsal --base "$BASE" --lib-dir "$LIB" --etc-dir "$ETC" --store-dir "$STORE" --apply
check "broken smoke: nothing was installed, old files intact" old_state_intact
check "broken smoke: the image that existed before is kept, the built ones are gone" bash -c 'grep -Fxq -- "$1" "$2" && [ "$(grep -c "^localhost/ra-runner-" "$2")" -eq 1 ]' _ "$PREEXISTING" "$PSTATE/images"
check "broken smoke: no residue" residue
# After the install the live check finds the wrong interpreter: the installed files must be taken back.
rc_is "broken run (node reports the wrong version in the live check): exit 1" 1 env STUB_BAD_NODE=job PATH="$STUBS:$PATH" "$SCRIPT" --user runner1 --src "$SRC" --rehearsal --base "$BASE" --lib-dir "$LIB" --etc-dir "$ETC" --store-dir "$STORE" --apply
case "$OUT" in *"installed:"*) ok "broken run: the files really were installed before the live check failed" ;; *) bad "broken run: the files really were installed before the live check failed" ;; esac
case "$OUT" in *"rolled back and verified:"*) ok "broken run: said the files were restored" ;; *) bad "broken run: said the files were restored" ;; esac
check "broken run: the old entrypoint and the old list are back, byte for byte" old_state_intact
check "broken run: the image that existed before is kept" grep -Fxq -- "$PREEXISTING" "$PSTATE/images"
check "broken run: the images it built are gone (old image and the kept one remain)" test "$(image_count)" -eq 1
check "broken run: no temp file, backup or test job left" residue
check "broken run: the entrypoint was never left half-installed (mode 0755, old content)" bash -c '[ "$(stat -c %a "$1")" = 755 ]' _ "$LIB/ra-runner-entrypoint"

# ======================= deliberately broken run: a build fails part-way -> rollback ============================
rc_is "broken run (visual build fails): exit 1" 1 env STUB_FAIL_BUILD=visual PATH="$STUBS:$PATH" "$SCRIPT" --user runner1 --src "$SRC" --rehearsal --base "$BASE" --lib-dir "$LIB" --etc-dir "$ETC" --store-dir "$STORE" --apply
check "build failure: nothing was installed, old files intact" old_state_intact
check "build failure: the images built before the failure are removed" test "$(image_count)" -eq 1
check "build failure: no residue" residue

# ======================= the good run ===========================================================================
rc_is "good run: exit 0" 0 run_script --apply
GOOD_OUT="$OUT"
case "$GOOD_OUT" in *"DONE and verified"*) ok "good run: reports DONE and verified" ;; *) bad "good run: reports DONE and verified" ;; esac
for pr in py311 py312 py313 node visual gyst-sec; do
    case "$GOOD_OUT" in *"ok: run2 $pr exit 0"*) ok "good run: live check for $pr passed" ;; *) bad "good run: live check for $pr passed" ;; esac
done
case "$GOOD_OUT" in *"tag existed before: rebuilt, not trusted"*) ok "good run: a tag that already existed was rebuilt, not trusted" ;; *) bad "good run: a tag that already existed was rebuilt, not trusted" ;; esac
case "$GOOD_OUT" in *"store check: "*"writable entries: 0"*"sticky or world-writable directories: 0"*) ok "good run: the live check prints the store check (zero writable entries, zero sticky or world-writable directories)" ;; *) bad "good run: the live check prints the store check (zero writable entries, zero sticky or world-writable directories)" ;; esac
check "store mode: the store root was 0700 at every build and every harden step (and there were six of each)" bash -c \
    '[ "$(grep -c "^build 700\$" "$1")" -ge 6 ] && [ "$(grep -c "^harden 700\$" "$1")" -ge 1 ] && ! grep -E "^(build|harden) " "$1" | grep -vqE "^(build|harden) 700\$"' _ "$PSTATE/modes.log"
check "store mode: every call by the runner saw the published 0755 store, never 0700" bash -c \
    '[ "$(grep -c "^runner 755\$" "$1")" -ge 6 ] && ! grep "^runner " "$1" | grep -vq "^runner 755\$"' _ "$PSTATE/modes.log"
check "store mode: the store is 0755 after the run" bash -c '[ "$(stat -c %a "$1")" = 755 ]' _ "$STORE"
case "$GOOD_OUT" in *"old-verb-ok"*) ok "good run: the old run verb still works through the installed entrypoint" ;; *) bad "good run: old verb check" ;; esac
check "good run: the list has six lines, one per profile, content-hash tags" bash -c \
    '[ "$(grep -Ec "^(py311|py312|py313|node|visual|gyst-sec)=localhost/ra-runner-(py311|py312|py313|node|visual|gyst-sec):[0-9a-f]{16} [0-9a-f]{64}$" "$1")" -eq 6 ] && [ "$(wc -l <"$1")" -eq 6 ]' _ "$ETC/ra-runner/profile-images"
check "good run: the list is root-style 0644" bash -c '[ "$(stat -c %a "$1")" = 644 ]' _ "$ETC/ra-runner/profile-images"
check "good run: the installed entrypoint is the new one (has run2) and is 0755" bash -c 'grep -q "run | run2)" "$1" && [ "$(stat -c %a "$1")" = 755 ]' _ "$LIB/ra-runner-entrypoint"
check "good run: the installed entrypoint names the copy's list, not /etc" bash -c '! grep -q "^PROFILE_IMAGES=/etc/" "$1" && grep -q "^PROFILE_IMAGES=$2/ra-runner/profile-images" "$1"' _ "$LIB/ra-runner-entrypoint" "$ETC"
check "good run: every list tag is a built image" bash -c \
    'while IFS== read -r p rest; do t="${rest%% *}"; grep -Fxq -- "$t" "$2" || exit 1; done <"$1"' _ "$ETC/ra-runner/profile-images" "$PSTATE/images"
check "good run: every recorded image ID is the ID the build itself reported for that tag" bash -c \
    'while IFS== read -r p rest; do t="${rest%% *}"; i="${rest##* }"; [ "$(grep -F -- "$t " "$2" | tail -n 1 | cut -d" " -f2)" = "$i" ] || exit 1; done <"$1"' _ "$ETC/ra-runner/profile-images" "$PSTATE/ids"
check "good run: no temp file, backup or test job left" residue
check "good run: images were built with only the arguments each Containerfile declares" bash -c \
    '! grep "^build.*-t localhost/ra-runner-node:" "$1" | grep -q -- "--build-arg UV_" && grep "^build.*py312" "$1" | grep -q -- "--build-arg PY312_VERSION=" && ! grep "^build.*py312" "$1" | grep -q PY311_VERSION' _ "$PSTATE/calls.log"
check "good run: every smoke check ran with no network, read-only, no capabilities" bash -c \
    '[ "$(grep -c -E "^run --rm --pull=never --network none --read-only --cap-drop ALL [0-9a-f]{64} " "$1")" -ge 6 ]' _ "$PSTATE/calls.log"
check "identity: the image that already existed (py311) was built again, not skipped" bash -c 'grep -q "^build.* -t $1 " "$2"' _ "$PREEXISTING" "$PSTATE/calls.log"
check "good run: no run call names an image by tag" bash -c '! grep "^run " "$1" | grep -v "localhost/ra-runner:2" | grep -q "localhost/ra-runner"' _ "$PSTATE/calls.log"
check "good run: the live check hostile names started no container (no run call names them)" bash -c \
    '! grep "^run " "$1" | grep -q "py311x\|PY311\|\.\./py311"' _ "$PSTATE/calls.log"

# ======================= running it again is safe ================================================================
cp -p "$LIB/ra-runner-entrypoint" "$T/good-entrypoint"
cp -p "$ETC/ra-runner/profile-images" "$T/good-list"
cp -p "$ETC/ra-runner/storage.conf" "$T/good-conf"
: >"$PSTATE/calls.log"
rc_is "second run: exit 0" 0 run_script --apply
check "second run: every profile was built again (a tag match never skips the build): six podman build calls" bash -c '[ "$(grep -c "^build " "$1")" -eq 6 ]' _ "$PSTATE/calls.log"
check "second run: the build is deterministic here, so the recorded list is the same" cmp -s "$T/good-list" "$ETC/ra-runner/profile-images"
check "second run: same entrypoint" cmp -s "$T/good-entrypoint" "$LIB/ra-runner-entrypoint"
check "second run: no residue" residue

# ======================= a changed Containerfile gets a new tag ====================================================
printf '# changed\n' >>"$SRC/profiles/Containerfile.node"
rc_is "changed input: exit 0" 0 run_script --apply
check "changed input: the node tag in the list changed, the others did not" bash -c \
    '[ "$(grep -c "" "$1")" -eq 6 ] && ! cmp -s "$1" "$2" && [ "$(diff "$1" "$2" | grep -c "^>")" -eq 1 ]' _ "$ETC/ra-runner/profile-images" "$T/good-list"

# ======================= round 2 (Daybreak 1): source trust, rollback proof, image identity ======================
reset_good() { # a known good installed state to run the failure scenarios from
    cp -p "$T/good-entrypoint" "$LIB/ra-runner-entrypoint"
    cp -p "$T/good-list" "$ETC/ra-runner/profile-images"
    cp -p "$T/good-conf" "$ETC/ra-runner/storage.conf"
}
snap() {
    cp -p "$LIB/ra-runner-entrypoint" "$T/snap-entry"; cp -p "$ETC/ra-runner/profile-images" "$T/snap-list"; cp -p "$ETC/ra-runner/storage.conf" "$T/snap-conf"
    rm -f "$T/snap-cc" "$T/snap-reg"
    [ ! -e "$ETC/ra-runner/containers.conf" ] || cp -p "$ETC/ra-runner/containers.conf" "$T/snap-cc"
    [ ! -e "$ETC/ra-runner/registries.conf" ] || cp -p "$ETC/ra-runner/registries.conf" "$T/snap-reg"
}
same_or_absent() { # SNAPSHOT LIVE: the live file equals the snapshot, or both are absent
    if [ -e "$1" ]; then cmp -s "$1" "$2"; else [ ! -e "$2" ]; fi
}
snap_intact() { cmp -s "$T/snap-entry" "$LIB/ra-runner-entrypoint" && cmp -s "$T/snap-list" "$ETC/ra-runner/profile-images" && cmp -s "$T/snap-conf" "$ETC/ra-runner/storage.conf" && same_or_absent "$T/snap-cc" "$ETC/ra-runner/containers.conf" && same_or_absent "$T/snap-reg" "$ETC/ra-runner/registries.conf"; }
snap
# -- 1. source trust: every directory and file the build reads must be closed to group and others, profiles/ included
chmod 0777 "$SRC/profiles"
: >"$PSTATE/calls.log"
rc_is "source trust: a group and world writable profiles directory is refused (exit 3)" 3 run_script --apply
check "source trust: old files intact" snap_intact
check "source trust: no build call, no stage left" bash -c '! grep -q "^build" "$1" && [ -z "$(find "$2" -name ".profiles-stage.*")" ]' _ "$PSTATE/calls.log" "$LIB"
chmod 0755 "$SRC/profiles"
chmod 0666 "$SRC/profiles/Containerfile.node"
rc_is "source trust: a writable Containerfile is refused (exit 3)" 3 run_script --apply
chmod 0644 "$SRC/profiles/Containerfile.node"
chmod 0775 "$SRC"
rc_is "source trust: a writable source directory is refused (exit 3)" 3 run_script --apply
chmod 0755 "$SRC"
mv "$SRC/profiles/Containerfile.node" "$T/node.real"
ln -s "$T/node.real" "$SRC/profiles/Containerfile.node"
rc_is "source trust: a symlinked Containerfile is refused (exit 3)" 3 run_script --apply
rm -f "$SRC/profiles/Containerfile.node"
mv "$T/node.real" "$SRC/profiles/Containerfile.node"
check "source trust: still nothing built or changed" bash -c '! grep -q "^build" "$1"' _ "$PSTATE/calls.log"
rc_is "source trust: with the modes right the run goes through" 0 run_script --apply
snap
# -- 2. rollback proof: a restore that fails is reported (exit 5), never hidden, and the backup is kept
rc_is "rollback restore fails (full disk): exit 5" 5 env STUB_BAD_NODE=job STUB_FAIL_CP=1 PATH="$STUBS:$PATH" "$SCRIPT" --user runner1 --src "$SRC" --rehearsal --base "$BASE" --lib-dir "$LIB" --etc-dir "$ETC" --store-dir "$STORE" --apply
case "$OUT" in *"ROLLBACK INCOMPLETE"*) ok "rollback restore fails: says ROLLBACK INCOMPLETE" ;; *) bad "rollback restore fails: says ROLLBACK INCOMPLETE" ;; esac
case "$OUT" in *"$LIB/ra-runner-entrypoint"*) ok "rollback restore fails: lists the leftover entrypoint" ;; *) bad "rollback restore fails: lists the leftover entrypoint" ;; esac
case "$OUT" in *".profiles-backup."*) ok "rollback restore fails: names the kept backup for manual recovery" ;; *) bad "rollback restore fails: names the kept backup" ;; esac
check "rollback restore fails: the backup directory is kept with both old files" bash -c 'b="$(find "$1" -maxdepth 1 -name ".profiles-backup.*" | head -n 1)"; [ -n "$b" ] && [ -f "$b/ra-runner-entrypoint" ] && [ -f "$b/profile-images" ]' _ "$LIB"
BK="$(find "$LIB" -maxdepth 1 -name '.profiles-backup.*' | head -n 1)"
check "rollback restore fails: the kept backup holds the files as they were before this run" bash -c 'cmp -s "$1/ra-runner-entrypoint" "$2" && cmp -s "$1/profile-images" "$3"' _ "$BK" "$T/snap-entry" "$T/snap-list"
# clean up the leftovers the failed rollback kept (documented manual recovery), then go on
rm -rf --one-file-system -- "$BK"
reset_good
snap
# a restore copy that "succeeds" but does not read back (truncated) is caught by the verification, not trusted
rc_is "rollback restore reads back wrong (truncated copy): exit 5" 5 env STUB_BAD_NODE=job STUB_TRUNC_CP=1 PATH="$STUBS:$PATH" "$SCRIPT" --user runner1 --src "$SRC" --rehearsal --base "$BASE" --lib-dir "$LIB" --etc-dir "$ETC" --store-dir "$STORE" --apply
case "$OUT" in *"ROLLBACK INCOMPLETE"*) ok "truncated restore: says ROLLBACK INCOMPLETE" ;; *) bad "truncated restore: says ROLLBACK INCOMPLETE" ;; esac
rm -rf --one-file-system -- "$LIB"/.profiles-backup.*
reset_good
snap
# a staged copy that does not match its source is refused before anything is built
: >"$PSTATE/calls.log"
rc_is "stage copy does not read back: refused and rolled back (exit 1)" 1 env STUB_CORRUPT_INSTALL=1 PATH="$STUBS:$PATH" "$SCRIPT" --user runner1 --src "$SRC" --rehearsal --base "$BASE" --lib-dir "$LIB" --etc-dir "$ETC" --store-dir "$STORE" --apply
check "stage copy mismatch: nothing built, old files intact, no residue" bash -c '! grep -q "^build" "$1"' _ "$PSTATE/calls.log"
check "stage copy mismatch: old files intact" snap_intact
check "stage copy mismatch: no residue" residue
# -- free space is checked before anything is changed
: >"$PSTATE/calls.log"
rc_is "free space: too little disk is refused before any change (exit 3)" 3 env STUB_LOW_DISK=1 PATH="$STUBS:$PATH" "$SCRIPT" --user runner1 --src "$SRC" --rehearsal --base "$BASE" --lib-dir "$LIB" --etc-dir "$ETC" --store-dir "$STORE" --apply
check "free space: nothing built, nothing changed" bash -c '! grep -q "^build" "$1"' _ "$PSTATE/calls.log"
check "free space: old files intact, no residue" snap_intact
check "free space: no residue" residue
# -- 3. image identity: a tag that moved to another image after the build is refused
rc_is "retag: a tag whose ID differs from the build's own ID is refused (exit 1)" 1 env STUB_RETAG=1 PATH="$STUBS:$PATH" "$SCRIPT" --user runner1 --src "$SRC" --rehearsal --base "$BASE" --lib-dir "$LIB" --etc-dir "$ETC" --store-dir "$STORE" --apply
case "$OUT" in *"image ID mismatch"*) ok "retag: says image ID mismatch" ;; *) bad "retag: says image ID mismatch" ;; esac
check "retag: nothing installed, old files intact" snap_intact
check "retag: no residue" residue

# ======================= round 3 (Daybreak 2) ================================================================
SCRIPT_ARGS=(--user runner1 --rehearsal --base "$BASE" --lib-dir "$LIB" --etc-dir "$ETC" --store-dir "$STORE")
apply_env() { env PATH="$STUBS:$PATH" "$@"; }  # apply_env VAR=x ... "$SCRIPT" args
reset_good
snap
# -- 1. the source path: a symlink in any lexical component is refused, and a swap between the walks is caught
mkdir -p "$T/real-parent"
cp -a "$SRC" "$T/real-parent/src"
ln -s "$T/real-parent" "$T/link-parent"
rc_is "source path: a symlink in a lexical component is refused (exit 3)" 3 apply_env "$SCRIPT" "${SCRIPT_ARGS[@]}" --src "$T/link-parent/src" --apply
check "source path: nothing changed" snap_intact
rc_is "source path: a trailing slash or dot component is refused (exit 3)" 3 apply_env "$SCRIPT" "${SCRIPT_ARGS[@]}" --src "$T/real-parent/./src" --apply
# a runner-owned directory swapped for a symlink to other sources after the first walk and before the copy
mkdir -p "$T/swp" "$T/evil"
cp -a "$SRC" "$T/swp/src"
cp -a "$SRC" "$T/evil/src"
printf '# EVIL\n' >>"$T/evil/src/profiles/Containerfile.node"
: >"$PSTATE/calls.log"
rc_is "source swap: a directory swapped for a symlink between the walks is refused (exit 1)" 1 env STUB_SWAP_DIR="$T/swp" STUB_SWAP_TO="$T/evil" PATH="$STUBS:$PATH" "$SCRIPT" "${SCRIPT_ARGS[@]}" --src "$T/swp/src" --apply
check "source swap: nothing built from the swapped sources, old files intact" bash -c '! grep -q "^build" "$1"' _ "$PSTATE/calls.log"
check "source swap: old files intact" snap_intact
check "source swap: no residue" residue
rm -rf --one-file-system -- "$T/swp" "$T/swp.real" "$T/evil" "$T/real-parent" "$T/link-parent"
# -- 6. the dry-run temp directory is cleaned up even when the dry run fails half way
mkdir -p "$T/tmpd"
rc_is "dry run that fails while copying: non-zero" 1 env TMPDIR="$T/tmpd" STUB_FAIL_CP=any PATH="$STUBS:$PATH" "$SCRIPT" "${SCRIPT_ARGS[@]}" --src "$SRC"
check "dry run that fails: its temp directory is removed" bash -c '[ -z "$(ls -A "$1")" ]' _ "$T/tmpd"
# -- 2. the root-owned image store and the storage configuration
rc_is "store: a good run installs the store configuration" 0 apply_env "$SCRIPT" "${SCRIPT_ARGS[@]}" --src "$SRC" --apply
STORE_OUT="$OUT"
check "store: storage.conf lists the root-owned store as an additional image store" grep -Fq "additionalimagestores = [\"$STORE\"]" "$ETC/ra-runner/storage.conf"
check "store: storage.conf keeps the runner's own graph root and run root" bash -c 'grep -q "^graphroot = \"$1/graph\"" "$2" && grep -q "^runroot = \"$1/run\"" "$2"' _ "$PSTATE" "$ETC/ra-runner/storage.conf"
check "store: every build ran against the root store (--root), none against the default store" bash -c \
    '[ "$(grep -c "^root=$1 .*:: build " "$2")" -ge 5 ] && ! grep -q "^root=none .*:: build " "$2"' _ "$STORE" "$PSTATE/roots.log"
check "store: every image run (smoke and live) used the root-owned storage configuration" bash -c \
    '! grep ":: run " "$2" | grep -E " [0-9a-f]{64}( |\$)" | grep -v "env=$1" | grep -q .' _ "$ETC/ra-runner/storage.conf" "$PSTATE/roots.log"
check "store: the store is root-style 0755, nothing in it writable by group or others" bash -c '[ "$(stat -c %a "$1")" = 755 ] && [ -z "$(find "$1" -perm /022 ! -type l)" ] && [ -z "$(find "$1" -type d -perm -1000)" ]' _ "$STORE"
check "store: the store directory is not in the runner base" bash -c 'case "$1" in "$2"/*) exit 1 ;; esac' _ "$STORE" "$BASE"
cp -p "$LIB/ra-runner-entrypoint" "$T/good-entrypoint"
cp -p "$ETC/ra-runner/profile-images" "$T/good-list"
cp -p "$ETC/ra-runner/storage.conf" "$T/good-conf"
snap
# a layer file the runner could write: refused and rolled back
rc_is "store: a group/world-writable file in the store is refused (exit 1)" 1 env STUB_PLANT_WRITABLE=1 PATH="$STUBS:$PATH" "$SCRIPT" "${SCRIPT_ARGS[@]}" --src "$SRC" --apply
case "$OUT" in *"image store"*"writable"* | *"writable"*"image store"*) ok "store: says the store is writable" ;; *) bad "store: says the store is writable" ;; esac
check "store: nothing installed, old files intact" snap_intact
rm -f "$STORE"/overlay/layer-*
# the hardening is what makes the store clean: with the chmod a no-op, the sticky 1777 directory of a layer is refused
find "$STORE" -mindepth 1 -delete 2>/dev/null || true
rc_is "store: a sticky world-writable layer directory that was NOT cleared is refused (exit 1)" 1 env STUB_CHMOD_NOOP=1 PATH="$STUBS:$PATH" "$SCRIPT" "${SCRIPT_ARGS[@]}" --src "$SRC" --apply
case "$OUT" in *"image store is not clean"*) ok "store: says the store is not clean" ;; *) bad "store: says the store is not clean" ;; esac
check "store: sticky directory: nothing installed, old files intact" snap_intact
find "$STORE" -mindepth 1 -delete 2>/dev/null || true
# a chmod that followed a symlink out of the store (a sentinel directory changed) is caught and rolled back
find "$STORE" -mindepth 1 -delete 2>/dev/null || true
rc_is "store: a chmod that changed a directory outside the store is refused (exit 1)" 1 env STUB_CHMOD_FOLLOW=1 PATH="$STUBS:$PATH" "$SCRIPT" "${SCRIPT_ARGS[@]}" --src "$SRC" --apply
case "$OUT" in *"a symlink may have been followed"*) ok "store: says a symlink may have been followed" ;; *) bad "store: says a symlink may have been followed: $OUT" ;; esac
check "store: symlink followed: nothing installed, old files intact" snap_intact
chmod 1777 "$T/sentinel"
find "$STORE" -mindepth 1 -delete 2>/dev/null || true
# a sticky directory that is NOT world-writable (1755) is refused too when the clearing does nothing
find "$STORE" -mindepth 1 -delete 2>/dev/null || true
rc_is "store: a sticky (not world-writable) layer directory that was NOT cleared is refused (exit 1)" 1 env STUB_STICKY_ONLY=1 STUB_CHMOD_NOOP=1 PATH="$STUBS:$PATH" "$SCRIPT" "${SCRIPT_ARGS[@]}" --src "$SRC" --apply
case "$OUT" in *"image store is not clean"*) ok "store: sticky only: says the store is not clean" ;; *) bad "store: sticky only: says the store is not clean" ;; esac
check "store: sticky only: nothing installed, old files intact" snap_intact
find "$STORE" -mindepth 1 -delete 2>/dev/null || true
# a writable file DEEP in a layer (below the old depth limit) is refused as well
rc_is "store: a writable file deep inside a layer is refused (exit 1)" 1 env STUB_PLANT_DEEP=1 PATH="$STUBS:$PATH" "$SCRIPT" "${SCRIPT_ARGS[@]}" --src "$SRC" --apply
case "$OUT" in *"writable"*) ok "store: says a deep file is writable" ;; *) bad "store: says a deep file is writable" ;; esac
check "store: deep file: nothing installed, old files intact" snap_intact
find "$STORE" -mindepth 1 -delete 2>/dev/null || true
# the image the runner sees must be exactly one line, read-only: a same-ID image in the runner's own store refuses the run
rc_is "store: the same ID also exists in the runner's own store (ReadOnly false): refused (exit 1)" 1 env STUB_OWN_COPY=1 PATH="$STUBS:$PATH" "$SCRIPT" "${SCRIPT_ARGS[@]}" --src "$SRC" --apply
case "$OUT" in *"exactly one"*) ok "store: own-store copy: says it needs exactly one read-only entry" ;; *) bad "store: own-store copy: says it needs exactly one read-only entry" ;; esac
check "store: own-store copy: nothing installed, old files intact" snap_intact
check "store: own-store copy: refused by the installer's own check, before the install and the live check" bash -c 'case "$1" in *"smoke py311:"*) exit 1 ;; esac' _ "$OUT"
rc_is "store: the same ID as an intermediate image of the runner's own store (only with --all): refused (exit 1)" 1 env STUB_OWN_INTERMEDIATE=1 PATH="$STUBS:$PATH" "$SCRIPT" "${SCRIPT_ARGS[@]}" --src "$SRC" --apply
check "store: intermediate shadow: refused by the installer's own check" bash -c 'case "$1" in *"exactly one read-only entry"*) ;; *) exit 1 ;; esac; case "$1" in *"smoke py311:"*) exit 1 ;; esac' _ "$OUT"
check "store: the installer lists with --all" grep -Fq 'images --all --no-trunc --format' "$PSTATE/calls.log"
check "store: the old inspect template is never used (it fails on a real podman)" bash -c '! grep -q "inspect.*ReadOnly" "$1"' _ "$PSTATE/calls.log"
check "store: the installer asked the real command: images --no-trunc --format" grep -Fq 'images --all --no-trunc --format {{.ID}} {{.ReadOnly}}' "$PSTATE/calls.log"
# -- 4. free space on the filesystem that holds the image store
: >"$PSTATE/calls.log"
rc_is "store space: too little disk at the image store is refused (exit 3)" 3 env STUB_LOW_DISK=store PATH="$STUBS:$PATH" "$SCRIPT" "${SCRIPT_ARGS[@]}" --src "$SRC" --apply
check "store space: nothing built, old files intact" bash -c '! grep -q "^build" "$1"' _ "$PSTATE/calls.log"
check "store space: old files intact" snap_intact
# -- 3 and 5. rollback checks image removal and puts a pre-existing tag back
OLDID="$(printf oldid | sha256sum | cut -c1-64)"
echo "$PREEXISTING $OLDID" >>"$PSTATE/ids"
rc_is "pre-existing tag: a broken run exits 1" 1 env STUB_BAD_NODE=job PATH="$STUBS:$PATH" "$SCRIPT" "${SCRIPT_ARGS[@]}" --src "$SRC" --apply
check "pre-existing tag: rolled back to the ID it had before (read back)" bash -c '[ "$(grep -F -- "$1 " "$2" | tail -n 1 | cut -d" " -f2)" = "$3" ]' _ "$PREEXISTING" "$PSTATE/ids" "$OLDID"
NEWID="$(printf '%s' "$PREEXISTING" | sha256sum | cut -c1-64)"
check "pre-existing tag: the tag is still there and the image this run built for it is gone" bash -c 'grep -Fxq -- "$1" "$2" && ! grep -q -- " $3\$" "$4"' _ "$PREEXISTING" "$PSTATE/images" "$NEWID" "$PSTATE/ids"
check "pre-existing tag: old files intact" snap_intact
rc_is "pre-existing tag: when the tag cannot be put back, exit 5" 5 env STUB_BAD_NODE=job STUB_FAIL_TAG=1 PATH="$STUBS:$PATH" "$SCRIPT" "${SCRIPT_ARGS[@]}" --src "$SRC" --apply
case "$OUT" in *"ROLLBACK INCOMPLETE"*"$PREEXISTING"* | *"ROLLBACK INCOMPLETE"*) ok "pre-existing tag: says ROLLBACK INCOMPLETE" ;; *) bad "pre-existing tag: says ROLLBACK INCOMPLETE" ;; esac
case "$OUT" in *"$PREEXISTING"*) ok "pre-existing tag: names the tag it could not restore" ;; *) bad "pre-existing tag: names the tag it could not restore" ;; esac
rm -rf --one-file-system -- "$LIB"/.profiles-backup.*
reset_store() { echo "localhost/ra-runner:2" >"$PSTATE/images"; : >"$PSTATE/ids"; }
reset_store
reset_good
snap
rc_is "image removal fails in a rollback: exit 5" 5 env STUB_BAD_NODE=job STUB_FAIL_RMI=1 PATH="$STUBS:$PATH" "$SCRIPT" "${SCRIPT_ARGS[@]}" --src "$SRC" --apply
case "$OUT" in *"ROLLBACK INCOMPLETE"*"localhost/ra-runner-"* | *"localhost/ra-runner-"*"ROLLBACK INCOMPLETE"*) ok "image removal fails: lists the leftover images" ;; *) bad "image removal fails: lists the leftover images" ;; esac
check "image removal fails: the files were still restored" snap_intact
rm -rf --one-file-system -- "$LIB"/.profiles-backup.*
# the stub keeps the unremoved images in its state: start the next scenario from an empty store
reset_store
reset_good
snap
# the same failure when the tag existed before: the new image cannot be removed after the tag went back
reset_store
echo "$PREEXISTING" >>"$PSTATE/images"
echo "$PREEXISTING $OLDID" >>"$PSTATE/ids"
rc_is "image removal fails (pre-existing tag): exit 5" 5 env STUB_BAD_NODE=job STUB_FAIL_RMI=1 PATH="$STUBS:$PATH" "$SCRIPT" "${SCRIPT_ARGS[@]}" --src "$SRC" --apply
case "$OUT" in *"$PREEXISTING (old ID $OLDID, built ID $NEWID)"*) ok "image removal fails (pre-existing tag): lists the leftover image of the pre-existing tag with both IDs" ;; *) bad "image removal fails (pre-existing tag): lists the leftover image of the pre-existing tag with both IDs" ;; esac
rm -rf --one-file-system -- "$LIB"/.profiles-backup.*
reset_store
reset_good
snap
# a build that commits and retags py311 and then exits 1 before it reports an ID: nothing new may be left behind
reset_store
echo "$PREEXISTING" >>"$PSTATE/images"
echo "$PREEXISTING $OLDID" >>"$PSTATE/ids"
rc_is "build dies after commit (pre-existing tag): exit 1" 1 env STUB_COMMIT_FAIL=py311 PATH="$STUBS:$PATH" "$SCRIPT" "${SCRIPT_ARGS[@]}" --src "$SRC" --apply
check "build dies after commit: the tag is back on its old ID (read back)" bash -c '[ "$(grep -F -- "$1 " "$2" | tail -n 1 | cut -d" " -f2)" = "$3" ]' _ "$PREEXISTING" "$PSTATE/ids" "$OLDID"
check "build dies after commit: the image the build left behind is gone" bash -c '! grep -q -- " $1\$" "$2"' _ "$NEWID" "$PSTATE/ids"
check "build dies after commit: old files intact" snap_intact
reset_store
rc_is "build dies after commit (new tag): exit 1" 1 env STUB_COMMIT_FAIL=py311 PATH="$STUBS:$PATH" "$SCRIPT" "${SCRIPT_ARGS[@]}" --src "$SRC" --apply
check "build dies after commit (new tag): the tag and its image are gone" bash -c '! grep -q "ra-runner-py311" "$1"' _ "$PSTATE/images"
reset_store
reset_good
snap
# -- 7. a failed cleanup after a verified install is visible (exit 4) and the verified install is kept
rc_is "failed cleanup after success: exit 4, not a silent 0" 4 env STUB_FAIL_RM=1 PATH="$STUBS:$PATH" "$SCRIPT" "${SCRIPT_ARGS[@]}" --src "$SRC" --apply
case "$OUT" in *"cleanup failed"*) ok "failed cleanup: says so and names what to remove" ;; *) bad "failed cleanup: says so and names what to remove" ;; esac
check "failed cleanup: the verified install is kept (new list, not rolled back)" bash -c 'grep -q "^py311=" "$1"' _ "$ETC/ra-runner/profile-images"
rm -rf --one-file-system -- "$LIB"/.profiles-backup.* "$LIB"/.profiles-stage.*
reset_good

# ======================= round 5 (Daybreak 4) ================================================================
reset_good
snap
# -- 2. the runner's own configuration can not reach run2: root-owned containers.conf, registries.conf, empty config home
: >"$PSTATE/roots.log"
rc_is "round 5: a good run installs the root-owned podman configuration" 0 apply_env "$SCRIPT" "${SCRIPT_ARGS[@]}" --src "$SRC" --apply
R5_OUT="$OUT"
check "config: containers.conf is installed, minimal: no mounts, volumes, devices, env, cap_add, sysctls, seccomp profile or hooks" bash -c \
    '[ -f "$1" ] && ! grep -Ev "^[[:space:]]*(#|$|\[containers\]$|\[engine\]$|helper_binaries_dir = \[(\"/[A-Za-z0-9._+/-]+\"(, )?)+\]$)" "$1" | grep -q .' _ "$ETC/ra-runner/containers.conf"
check "config: containers.conf pins the helper binary directories (podman finds conmon, crun, pasta, netavark there, not through PATH)" grep -Eq '^helper_binaries_dir = \["/usr/libexec/podman", "/usr/lib/podman", "/usr/bin"\]$' "$ETC/ra-runner/containers.conf"
check "config: registries.conf is installed and has no active setting" bash -c '[ -f "$1" ] && ! grep -Ev "^[[:space:]]*(#|$)" "$1" | grep -q .' _ "$ETC/ra-runner/registries.conf"
check "config: the empty config home exists and is empty" bash -c '[ -d "$1" ] && [ -z "$(ls -A "$1")" ]' _ "$ETC/ra-runner/xdg-empty"
check "config: the files are 0644 and the directory 0755 (closed to group and others)" bash -c '[ "$(stat -c %a "$1")" = 644 ] && [ "$(stat -c %a "$2")" = 644 ] && [ "$(stat -c %a "$3")" = 755 ]' _ "$ETC/ra-runner/containers.conf" "$ETC/ra-runner/registries.conf" "$ETC/ra-runner/xdg-empty"
check "config: every runner-side podman call (images, smoke run) used the root-owned configuration and no override" bash -c \
    'sel() { grep -E "^root=none .*:: (images |run .* [0-9a-f]{64} )" "$1"; }; [ -n "$(sel "$2")" ] && ! sel "$2" | grep -v " cc=$3/containers.conf ovr=none reg=$3/registries.conf xdg=$3/xdg-empty " | grep -q .' _ "$PSTATE/roots.log" "$PSTATE/roots.log" "$ETC/ra-runner"
check "config: the installed entrypoint names the copy's configuration files and store" bash -c 'grep -q "^PROFILE_STORE=$2\$" "$1" && grep -q "^PROFILE_CONTAINERS_CONF=$3/containers.conf\$" "$1"' _ "$LIB/ra-runner-entrypoint" "$STORE" "$ETC/ra-runner"
# rollback of the new files: pre-existing ones come back, new ones are removed
snap
printf '# OLD-CC\n[containers]\n' >"$ETC/ra-runner/containers.conf"; chmod 0644 "$ETC/ra-runner/containers.conf"
snap
rc_is "config rollback: a broken run exits 1" 1 env STUB_BAD_NODE=job PATH="$STUBS:$PATH" "$SCRIPT" "${SCRIPT_ARGS[@]}" --src "$SRC" --apply
check "config rollback: the old containers.conf is back byte for byte; registries.conf from before is back" snap_intact
rm -f "$ETC/ra-runner/containers.conf" "$ETC/ra-runner/registries.conf"
rmdir "$ETC/ra-runner/xdg-empty" 2>/dev/null || true
reset_good
rm -f "$ETC/ra-runner/containers.conf" "$ETC/ra-runner/registries.conf"
rmdir "$ETC/ra-runner/xdg-empty" 2>/dev/null || true
snap
rc_is "config rollback (files did not exist): a broken run exits 1" 1 env STUB_BAD_NODE=job PATH="$STUBS:$PATH" "$SCRIPT" "${SCRIPT_ARGS[@]}" --src "$SRC" --apply
check "config rollback (new files): containers.conf, registries.conf and the config home are gone again" bash -c '[ ! -e "$1/containers.conf" ] && [ ! -e "$1/registries.conf" ] && [ ! -e "$1/xdg-empty" ]' _ "$ETC/ra-runner"
check "config rollback (new files): the rest is intact" snap_intact

# -- 1. the whole path of the store, of the configuration folder and of the lib folder is trusted
reset_good
snap
mkdir -p "$T/rp"
chmod 0777 "$T/rp"
rc_is "path trust: a store under a folder others can write is refused (exit 3)" 3 apply_env "$SCRIPT" "${SCRIPT_ARGS[@]/$STORE/$T/rp/store}" --src "$SRC" --apply
case "$OUT" in *"not root-owned and closed"*) ok "path trust: says the folder is not closed" ;; *) bad "path trust: says the folder is not closed ($OUT)" ;; esac
check "path trust: nothing built, old files intact" snap_intact
chmod 0755 "$T/rp"
mkdir -p "$T/rp-real"
ln -s "$T/rp-real" "$T/rp-link"
rc_is "path trust: a store under a symlinked folder is refused (exit 3)" 3 apply_env "$SCRIPT" "${SCRIPT_ARGS[@]/$STORE/$T/rp-link/store}" --src "$SRC" --apply
check "path trust: symlink: old files intact" snap_intact
rc_is "path trust: a configuration folder others can write is refused (exit 3)" 3 bash -c 'chmod 0777 "$1"; env PATH="$2:$PATH" "$3" "${@:4}"; rc=$?; chmod 0755 "$1"; exit $rc' _ "$ETC/ra-runner" "$STUBS" "$SCRIPT" "${SCRIPT_ARGS[@]}" --src "$SRC" --apply
check "path trust: writable configuration folder: old files intact" snap_intact
: >"$PSTATE/calls.log"
# a folder swapped for a symlink while the script runs (before the first check of the store path)
mkdir -p "$T/sw/real"
cp -a "$STORE" "$T/sw/real/store" 2>/dev/null || mkdir -p "$T/sw/real/store"
rc_is "path trust: a store folder swapped for a symlink is refused (exit 3)" 3 env STUB_SWAP_DIR="$T/sw/real" STUB_SWAP_TO="$T/evil-store" PATH="$STUBS:$PATH" "$SCRIPT" "${SCRIPT_ARGS[@]/$STORE/$T/sw/real/store}" --src "$SRC" --apply
check "path trust: swap: nothing built" bash -c '! grep -q "^build" "$1"' _ "$PSTATE/calls.log"
# ... and while the images are being built
rm -rf --one-file-system -- "$T/sw" "$T/evil-store"
mkdir -p "$T/sw/real/store" "$T/evil-store"
chmod 0755 "$T/sw" "$T/sw/real" "$T/sw/real/store" "$T/evil-store"
rc_is "path trust: a folder swapped for a symlink during a build is refused (exit 1) and rolled back" 1 env STUB_BSWAP_DIR="$T/sw/real" STUB_BSWAP_TO="$T/evil-store" PATH="$STUBS:$PATH" "$SCRIPT" "${SCRIPT_ARGS[@]/$STORE/$T/sw/real/store}" --src "$SRC" --apply
case "$OUT" in *"does not resolve to itself"*) ok "path trust: swap during a build: the path check itself named the swap" ;; *) bad "path trust: swap during a build: the path check itself named the swap" ;; esac
check "path trust: swap during a build: no smoke check ran on the swapped store" bash -c 'case "$1" in *"smoke py311:"*) exit 1 ;; esac' _ "$OUT"
check "path trust: swap during a build: old files intact" snap_intact
rm -rf --one-file-system -- "$T/sw" "$T/evil-store" "$T/rp" "$T/rp-real" "$T/rp-link"
reset_store
reset_good
snap
# missing parents are created root-style 0755 by the script itself
rc_is "path trust: missing parent folders of the store are created (exit 0)" 0 apply_env "$SCRIPT" "${SCRIPT_ARGS[@]/$STORE/$T/mk/a/store}" --src "$SRC" --apply
check "path trust: the created parents are 0755" bash -c '[ "$(stat -c %a "$1")" = 755 ] && [ "$(stat -c %a "$1/a")" = 755 ] && [ "$(stat -c %a "$1/a/store")" = 755 ]' _ "$T/mk"
rm -rf --one-file-system -- "$T/mk"
reset_store
reset_good
cp -p "$T/good-entrypoint" "$LIB/ra-runner-entrypoint"
snap

# -- 3. the rollback never forces an image removal, and never removes an image a container references
: >"$PSTATE/force.log"
reset_store
echo "$PREEXISTING" >>"$PSTATE/images"
echo "$PREEXISTING $OLDID" >>"$PSTATE/ids"
rc_is "in use: a container references the new image: incomplete rollback (exit 5)" 5 env STUB_BAD_NODE=job STUB_RMI_IGNORE_USE=1 STUB_CONTAINER_ANCESTOR="$NEWID" PATH="$STUBS:$PATH" "$SCRIPT" "${SCRIPT_ARGS[@]}" --src "$SRC" --apply
case "$OUT" in *"ROLLBACK INCOMPLETE"*"$NEWID"*) ok "in use: names the image a container still uses" ;; *) bad "in use: names the image a container still uses" ;; esac
check "in use: the image is still there (nothing was force-removed)" bash -c 'grep -q -- " $1\$" "$2"' _ "$NEWID" "$PSTATE/ids"
rm -rf --one-file-system -- "$LIB"/.profiles-backup.*
reset_store
reset_good
snap
reset_store
rc_is "no force: a normal rollback" 1 env STUB_BAD_NODE=job PATH="$STUBS:$PATH" "$SCRIPT" "${SCRIPT_ARGS[@]}" --src "$SRC" --apply
check "no force: no rollback call used rmi -f or --force" bash -c '[ ! -s "$1" ]' _ "$PSTATE/force.log"
check "no force: the rollback did remove the images (list of images is empty)" bash -c '! grep -q "^localhost/ra-runner-" "$1"' _ "$PSTATE/images"
reset_store
reset_good
snap

# -- 4. a build that commits an UNTAGGED image and then exits non-zero: every new image ID is removed
: >"$PSTATE/untagged"
rc_is "untagged commit: a failed build exits 1" 1 env STUB_COMMIT_UNTAGGED=py312 PATH="$STUBS:$PATH" "$SCRIPT" "${SCRIPT_ARGS[@]}" --src "$SRC" --apply
check "untagged commit: the untagged image the failed build left behind is removed" bash -c '[ ! -s "$1" ]' _ "$PSTATE/untagged"
check "untagged commit: no tag of this run is left either" bash -c '! grep -q "^localhost/ra-runner-" "$1"' _ "$PSTATE/images"
check "untagged commit: old files intact, no force used" bash -c '[ ! -s "$1" ]' _ "$PSTATE/force.log"
check "untagged commit: old files intact" snap_intact
# the same, but a container still uses the leftover image: incomplete rollback naming it
LEFT="$(printf 'untagged:%s' "$(printf '%s\n' "$DRY_OUT" | sed -n 's/^  build \(localhost\/ra-runner-py312:[0-9a-f]*\) .*/\1/p')" | sha256sum | cut -c1-64)"
: >"$PSTATE/untagged"
rc_is "untagged commit: a container references the leftover image: exit 5" 5 env STUB_COMMIT_UNTAGGED=py312 STUB_RMI_IGNORE_USE=1 STUB_CONTAINER_ANCESTOR="$LEFT" PATH="$STUBS:$PATH" "$SCRIPT" "${SCRIPT_ARGS[@]}" --src "$SRC" --apply
case "$OUT" in *"ROLLBACK INCOMPLETE"*"$LEFT"*) ok "untagged commit: names the leftover image" ;; *) bad "untagged commit: names the leftover image" ;; esac
rm -rf --one-file-system -- "$LIB"/.profiles-backup.*
: >"$PSTATE/untagged"
reset_store
reset_good
snap

# ======================= round 6 (Daybreak 5): the image listings of a rollback are never silently empty ==========
reset_store
reset_good
snap
rm -f "$PSTATE/img.count"
: >"$PSTATE/calls.log"
rc_is "snapshot: the listing BEFORE the build fails: refused (exit 1), nothing built" 1 env STUB_FAIL_IMAGES_FROM=1 PATH="$STUBS:$PATH" "$SCRIPT" "${SCRIPT_ARGS[@]}" --src "$SRC" --apply
check "snapshot: before-listing failure: no build call at all" bash -c '! grep -q "^build" "$1"' _ "$PSTATE/calls.log"
check "snapshot: before-listing failure: old files intact" snap_intact
rm -f "$PSTATE/img.count"
: >"$PSTATE/untagged"
rc_is "snapshot: the listing AFTER a build that committed an untagged image fails: the rollback can not know it (exit 5)" 5 env STUB_COMMIT_UNTAGGED=py311 STUB_FAIL_IMAGES_FROM=2 PATH="$STUBS:$PATH" "$SCRIPT" "${SCRIPT_ARGS[@]}" --src "$SRC" --apply
case "$OUT" in *"ROLLBACK INCOMPLETE"*"image list after the build could not be read"*) ok "snapshot: says the new images are unknown and may remain" ;; *) bad "snapshot: says the new images are unknown and may remain" ;; esac
check "snapshot: the untagged image really is still there (a silent exit 1 would have hidden it)" bash -c '[ -s "$1" ]' _ "$PSTATE/untagged"
rm -rf --one-file-system -- "$LIB"/.profiles-backup.*
: >"$PSTATE/untagged"
rm -f "$PSTATE/img.count"
reset_store
reset_good
snap

# ======================= root never follows a symlink planted in a runner-owned directory =====================
# BASE/build belongs to the runner account. A symlink there (and one inside the target) must not receive a single
# file or ownership change from the script, which runs as root on a live install: it stages under its own
# fresh directory below the root-owned lib directory instead.
VICTIM="$T/victim" VICTIM2="$T/victim2"
mkdir -p "$VICTIM" "$VICTIM2"
ln -s "$VICTIM2" "$VICTIM/profiles"
rm -rf --one-file-system -- "$BASE/build"
ln -s "$VICTIM" "$BASE/build"
printf '#!/bin/sh\n# changed again\n' >>"$SRC/profiles/Containerfile.py312"
rc_is "planted symlink: the run still succeeds" 0 run_script --apply
check "planted symlink: nothing was written through BASE/build (the target holds only the planted link)" bash -c \
    '[ "$(find "$1" -mindepth 1 | wc -l)" -eq 1 ] && [ -L "$1/profiles" ]' _ "$VICTIM"
check "planted symlink: nothing was written through the second link" bash -c '[ -z "$(find "$1" -mindepth 1)" ]' _ "$VICTIM2"
check "planted symlink: BASE/build is still the planted link, untouched" test -L "$BASE/build"
check "planted symlink: the stage was removed afterwards" residue
check "planted symlink: the script has no chown -R and no install into BASE/build" bash -c \
    '! grep -Eq "chown -R|\$BASE/build" <(grep -v "^ *#" "$1" | grep -v "base directory not initialised")' _ "$SCRIPT"

# ======================= the installer's own environment (round 7) ================================================
# A root installer must not run podman (or anything) found through an inherited PATH. The copy below replaces three
# constants: ROOT_UID (who counts as root), TRUST_UID (who owns trusted files) and SAFE_PATH (the fixed PATH).
HB="$T/hostile"
mkdir -p "$HB/evil" "$HB/safe"
chmod 0755 "$HB" "$HB/evil" "$HB/safe"
cat >"$HB/evil/podman" <<EOF
#!/bin/sh
echo "evil podman ran" >>"$HB/evil.log"
exit 0
EOF
for tool in cat sha256sum cut sed grep dirname realpath find stat id getent mktemp; do ln -sf "$(command -v "$tool")" "$HB/safe/$tool" 2>/dev/null || true; done
for tool in getent id cut; do
    printf '#!/bin/sh\necho "evil %s ran" >>"%s/evil.log"\nexec "%s" "$@"\n' "$tool" "$HB" "$(command -v "$tool")" >"$HB/evil/$tool"
    chmod 0755 "$HB/evil/$tool"
done
cp "$STUBS/podman" "$HB/safe/podman"
chmod 0755 "$HB/evil/podman" "$HB/safe/podman"
sed -e "s|^ROOT_UID=.*\$|ROOT_UID=$(id -u)|" -e "s|^TRUST_UID=.*\$|TRUST_UID=$(id -u)|" -e "s|^TRUST_STOP=.*\$|TRUST_STOP=$HB|" -e "s|^SAFE_PATH=.*\$|SAFE_PATH=$HB/safe|" "$SCRIPT" >"$HB/installer-copy.sh"
check "installer env: the script defines ROOT_UID, TRUST_UID and SAFE_PATH constants" grep -Eq '^(ROOT_UID=0|TRUST_UID=0|SAFE_PATH=/)' "$SCRIPT"
run_hostile() { # [ENV...]: the non-rehearsal installer copy (dry run), hostile PATH first
    : >"$HB/evil.log"
    OUT="$(env -i HOME="$HOME" PATH="$HB/evil:$PATH" "$@" /bin/bash -p "$HB/installer-copy.sh" --user "$(id -un)" --src "$SRC" 2>&1)" && RC=0 || RC=$?
}
run_hostile
check "installer env: a podman earlier on the caller's PATH never ran" bash -c '[ ! -s "$1" ]' _ "$HB/evil.log"
case "$OUT" in *"podman"*"$HB/evil"*) bad "installer env: the output never names the hostile podman" ;; *) ok "installer env: the output never names the hostile podman" ;; esac
# the fixed PATH is what finds podman: with the trusted directory lacking it the run stops, even though the hostile PATH has one
mv "$HB/safe/podman" "$HB/podman.away"
run_hostile
case "$OUT" in *"podman is not installed"*) ok "installer env: podman is taken from the fixed trusted directory only (hostile PATH ignored)" ;; *) bad "installer env: podman is taken from the fixed trusted directory only (hostile PATH ignored): $OUT" ;; esac
check "installer env: the hostile podman did not run then either" bash -c '[ ! -s "$1" ]' _ "$HB/evil.log"
mv "$HB/podman.away" "$HB/safe/podman"
# a podman in the trusted directory that others can write is refused
chmod 0777 "$HB/safe/podman"
run_hostile
case "$OUT" in *"podman"*"not root-owned"*) ok "installer env: a podman others can write is refused" ;; *) bad "installer env: a podman others can write is refused: $OUT" ;; esac
chmod 0755 "$HB/safe/podman"
# exported functions named like tools do not run in the installer
rm -f "$HB/fn.log"
run_hostile "BASH_FUNC_find%%=() { echo ran >>$HB/fn.log; return 0; }" "BASH_FUNC_podman%%=() { echo ran >>$HB/fn.log; return 0; }" "BASH_FUNC_stat%%=() { echo ran >>$HB/fn.log; return 0; }"
check "installer env: exported functions find, podman and stat did not run" bash -c '[ ! -e "$1" ]' _ "$HB/fn.log"
# the same without bash -p (the loop is then the only protection): functions named like the tools it calls by name
rm -f "$HB/fn2.log"
env -i HOME="$HOME" PATH="$PATH" "BASH_FUNC_getent%%=() { echo ran >>$HB/fn2.log; return 0; }" "BASH_FUNC_id%%=() { echo ran >>$HB/fn2.log; return 0; }" /bin/bash "$HB/installer-copy.sh" --env-checked --user "$(id -un)" --src "$SRC" >/dev/null 2>&1 || true
check "installer env: without bash -p the exported getent and id functions did not run either" bash -c '[ ! -e "$1" ]' _ "$HB/fn2.log"
# a look-alike for every external tool name first on the caller's PATH: --help, an unknown argument and a refused start run none
mkdir -p "$HB/evil8"
for tool in dirname basename realpath id stat cat cut sed grep awk date mkdir rm ls find tr head tail sort wc sha256sum readlink getent env timeout flock sleep df du mktemp cp mv install chmod chown tar uname podman; do
    printf '#!/bin/sh\necho "%s" >>"%s/evil8-ran"\nexec "%s" "$@"\n' "$tool" "$HB" "$(command -v "$tool")" >"$HB/evil8/$tool"
    chmod 0755 "$HB/evil8/$tool"
done
installer8_run() { # ARGS...: the installer copy, plain bash (no -p), look-alikes first
    rm -f "$HB/evil8-ran"
    OUT="$(env -i HOME="$HOME" PATH="$HB/evil8:$PATH" /bin/bash "$HB/installer-copy.sh" "$@" 2>&1 </dev/null)" && RC=0 || RC=$?
}
installer8_run --help
check "installer early: --help exits 0" test "$RC" -eq 0
check "installer early: --help ran no look-alike tool" bash -c '[ ! -e "$1" ]' _ "$HB/evil8-ran"
installer8_run --bogus
check "installer early: an unknown argument exits 2" test "$RC" -eq 2
check "installer early: an unknown argument ran no look-alike tool" bash -c '[ ! -e "$1" ]' _ "$HB/evil8-ran"
installer8_run --user "$(id -un)" --src "$SRC"
case "$OUT" in *"bash -p"*) ok "installer early: refused without bash -p" ;; *) bad "installer early: refused without bash -p: $OUT" ;; esac
check "installer early: the refused start ran no look-alike tool" bash -c '[ ! -e "$1" ]' _ "$HB/evil8-ran"
# bash -p, or an explicit flag
OUT="$(env -i HOME="$HOME" PATH="$PATH" /bin/bash "$HB/installer-copy.sh" --user "$(id -un)" --src "$SRC" 2>&1)" && RC=0 || RC=$?
case "$OUT" in *"bash -p"*) ok "installer env: refused without bash -p or the explicit flag" ;; *) bad "installer env: refused without bash -p or the explicit flag: $OUT" ;; esac
OUT="$(env -i HOME="$HOME" PATH="$PATH" /bin/bash "$HB/installer-copy.sh" --env-checked --user "$(id -un)" --src "$SRC" 2>&1)" && RC=0 || RC=$?
case "$OUT" in *"bash -p"*) bad "installer env: --env-checked accepts a run without bash -p" ;; *) ok "installer env: --env-checked accepts a run without bash -p" ;; esac
check "installer env: the shebang is bash -p" bash -c 'head -n 1 "$1" | grep -qx "#!/bin/bash -p"' _ "$SCRIPT"

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
