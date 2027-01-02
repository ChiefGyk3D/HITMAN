#!/bin/bash -p
# SPDX-License-Identifier: Apache-2.0
#
# 11-install-profiles: build the six run2 profile images (py311 py312 py313 node visual gyst-sec) as the unprivileged
# runner user, install the run2-aware ra-runner-entrypoint and the root-owned profile image list, then PROVE the
# change through the installed entrypoint, and undo everything by itself when any step fails (agent-47#60).
#
# usage (as root; dry run by default, nothing is changed without --apply):
#   11-install-profiles.sh --user RUNNER [--src DIR] [--apply]
#     --user      the unprivileged runner account (the account that owns the rootless podman store)
#     --src       the runner source folder holding ra-runner-entrypoint, ra-tools, tools.toml,
#                 ra-build-requires and profiles/ (default: the folder above this script). It must be owned by
#                 root and not writable by group or others, like the step 04 source folder.
#   --rehearsal   for tests on a copy ONLY: allows --base, --lib-dir and --etc-dir, runs without root and
#                 without a runner account switch, rewrites the /etc paths inside the installed entrypoint copy,
#                 and keeps the caller's PATH (so a stub podman can stand in). Never use it on a live runner.
#   --base DIR / --lib-dir DIR / --etc-dir DIR / --store-dir DIR      only with --rehearsal (defaults /srv/ra-runner,
#                 /usr/local/lib/ra-runner, /etc, /var/lib/ra-runner/images)
#
# What it does, in order (a failure at any point rolls back what was done up to there):
#   1  checks the sources (a resolved absolute path with no symlink, every directory and file root-owned and closed
#      to group and others, profiles/ included) and the manifest; nothing changes yet
#   2  checks free disk space (install files, the image store, the build context), backs up the files it will
#      replace, copies the sources into a fresh root-owned stage under LIB (hash read-back) and builds from the stage
#   3  builds every image AS ROOT into a ROOT-OWNED image store (STORE, default /var/lib/ra-runner/images, created
#      0755 root and checked at full depth: no entry the runner could change, and ZERO sticky or world-writable directories: the script clears those bits after each build),
#      tags it localhost/ra-runner-PROFILE:<16 hex of the content hash of its inputs>, never trusts an existing
#      tag (it is built again, its old ID is recorded), refuses a tag whose ID differs from the build's own ID,
#      and smoke-checks each image AS THE RUNNER through the root-owned storage configuration
#      ETC/ra-runner/storage.conf, which lists STORE as an additional (read-only) image store; the image must
#      be listed by `podman images` as exactly one entry with ReadOnly true there
#      Also installed, root-owned: ETC/ra-runner/containers.conf (minimal), registries.conf (empty) and an empty directory
#      xdg-empty: run2 uses them (CONTAINERS_CONF, CONTAINERS_REGISTRIES_CONF, XDG_CONFIG_HOME) so the runner's own podman
#      configuration never applies. Every folder on the way to the store, the configuration folder and the lib folder is
#      walked and trusted first (chain_check); missing parents are created root-owned 0755.
#   4  backs up and then replaces, atomically (temp file, then rename), ETC/ra-runner/profile-images (profile,
#      tag and the 64 hex image ID, the ID is what run2 runs), ETC/ra-runner/storage.conf and
#      LIB/ra-runner-entrypoint
#   5  LIVE END-TO-END CHECK through the installed entrypoint, as the runner user, with a clean environment, the
#      way sshd runs the forced command: for every profile one real run2 job that must exit 0, print the
#      pinned interpreter version and see only the loopback interface; a hostile profile name must be refused
#      (exit 2) with no container started; the old `run` verb must still work. The throwaway job is removed
#      by the real `rm` verb. Every output line is printed.
#   6  success: removes the backup and the stage (a failed removal is reported, exit 4). Failure at 2 to 5:
#      restores the old files and PROVES it by hash and mode, puts every pre-existing tag back on its old image
#      ID (read back), removes the images THIS run made (checked), removes the test job, exits 1. When any of
#      that cannot be proved: exit 5, the leftovers are listed and the backup is kept.
#
# Exit codes: 0 done and verified; 1 a step or the live check failed (rolled back); 2 usage error or refused
# input (nothing changed); 3 precondition missing (not root, no podman, sources not trusted, not enough disk);
# 4 installed and verified but the cleanup failed (nothing to undo, remove the listed paths); 5 the rollback could
# not be proved (leftovers listed, backup kept, manual recovery).
#
# Undo after a success: sudo rm -f /etc/ra-runner/profile-images /etc/ra-runner/storage.conf; reinstall the previous
# entrypoint (step 04 installs the entrypoint from the repository too); remove the image store directory.

# The environment of a root script. No alias and no shell function from the caller (an exported BASH_FUNC_* variable)
# may stand in for a command; the shebang is `bash -p` (functions are not imported, ENV and BASH_ENV are ignored), and
# this loop covers a run as `bash script`. A live run is refused unless it is `bash -p` or --env-checked is given.
builtin unalias -a
for ra_fn in $(builtin compgen -A function); do builtin unset -f -- "$ra_fn"; done
builtin unset ra_fn
set -Eeuo pipefail
umask 077
IFS=$' \t\n'
# Constants a test copy replaces (a real run uses these values): who is root, who owns trusted files, where trust walks stop,
# and the ONE fixed PATH of a live run. A live run never uses the caller's PATH.
ROOT_UID=0
TRUST_UID=0
TRUST_STOP=/
SAFE_PATH=/usr/sbin:/usr/bin:/sbin:/bin

# No external command runs before the scrub below: the script's directory is cut with parameter expansion, not dirname.
case "${BASH_SOURCE[0]}" in */*) SELF_DIR="${BASH_SOURCE[0]%/*}" ;; *) SELF_DIR=. ;; esac
SELF_DIR="$(builtin cd -- "$SELF_DIR" && builtin pwd)"
RA_USER="" SRC="" APPLY=0 REHEARSAL=0 ENV_CHECKED=0 PODMAN=""
BASE=/srv/ra-runner LIB=/usr/local/lib/ra-runner ETC=/etc STORE=/var/lib/ra-runner/images
PROFILES=(py311 py312 py313 node visual gyst-sec)
CHECK_PATH=/usr/local/bin:/usr/bin:/bin

say() { printf '%s\n' "$*"; }
err() { printf 'ERROR: %s\n' "$*" >&2; }
die() {
    err "$1"
    exit "${2:-1}"
}
usage() { say "usage: sudo env -i PATH=$SAFE_PATH /bin/bash -p $0 --user RUNNER [--src DIR] [--apply] [--env-checked] [--rehearsal --base DIR --lib-dir DIR --etc-dir DIR --store-dir DIR]"; }

need_value() { [ "$2" -ge 2 ] || die "$1 needs a value" 2; }
while [ $# -gt 0 ]; do
    case "$1" in
    --apply) APPLY=1; shift ;;
    --rehearsal) REHEARSAL=1; shift ;;
    --env-checked) ENV_CHECKED=1; shift ;;
    --user) need_value "$1" $#; RA_USER="$2"; shift 2 ;;
    --src) need_value "$1" $#; SRC="$2"; shift 2 ;;
    --base) need_value "$1" $#; BASE_ARG="$2"; shift 2 ;;
    --lib-dir) need_value "$1" $#; LIB_ARG="$2"; shift 2 ;;
    --etc-dir) need_value "$1" $#; ETC_ARG="$2"; shift 2 ;;
    --store-dir) need_value "$1" $#; STORE_ARG="$2"; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" 2 ;;
    esac
done
if [ -n "${BASE_ARG:-}${LIB_ARG:-}${ETC_ARG:-}${STORE_ARG:-}" ]; then
    [ "$REHEARSAL" -eq 1 ] || die "--base, --lib-dir, --etc-dir and --store-dir are for --rehearsal on a copy only" 2
    BASE="${BASE_ARG:-$BASE}" LIB="${LIB_ARG:-$LIB}" ETC="${ETC_ARG:-$ETC}" STORE="${STORE_ARG:-$STORE}"
fi
[[ $RA_USER =~ ^[a-z_][a-z0-9_-]{0,30}$ ]] || { usage >&2; die "--user NAME is required (a plain account name)" 2; }
SRC="${SRC:-$(cd -- "$SELF_DIR/.." && pwd)}"
for p in "$BASE" "$LIB" "$ETC" "$STORE" "$SRC"; do
    [[ $p =~ ^/[A-Za-z0-9._/+-]+$ ]] || die "a path has a character outside the allowed set" 2
done
RUNROOT=/run/ra-runner-images
STATBIN=/usr/bin/stat
if [ "$REHEARSAL" -eq 1 ]; then
    CHECK_PATH="$PATH"
    RUNROOT="$STORE.run"
    PODMAN="$(command -v podman)" || die "a rehearsal needs a podman (stub) on PATH" 2
else
    [[ $- == *p* ]] || [ "$ENV_CHECKED" -eq 1 ] || die "start it as: sudo env -i PATH=$SAFE_PATH /bin/bash -p $0 ... (bash -p keeps exported shell functions and ENV files out; --env-checked says the caller already scrubbed the environment)" 3
    [ "$EUID" -eq "$ROOT_UID" ] || die "run as root (sudo); the runner account is used only for the build and the checks" 3
    # The environment root's tools see: nothing from the caller that podman, buildah or the loader read, and ONE fixed PATH
    # whose directories (and the podman in them) are verified below as root-owned and closed to group and others.
    for ra_v in $(builtin compgen -v); do
        case "$ra_v" in
        CONTAINER* | DOCKER* | PODMAN* | BUILDAH* | REGISTRY_* | STORAGE_* | LD_* | BASH_ENV | ENV | CDPATH | GLOBIGNORE | TMPDIR | XDG_* | PYTHON*) builtin unset "$ra_v" ;;
        esac
    done
    builtin unset ra_v
    export LANG=C HOME=/root
    sys_chain() { # RESOLVED_DIR: every component up to TRUST_STOP is owned by TRUST_UID and closed to group and others
        local d="$1" owner mode
        while :; do
            owner="$("$STATBIN" -c %u -- "$d")" || return 1
            mode="$("$STATBIN" -c %a -- "$d")" || return 1
            [ "$owner" -eq "$TRUST_UID" ] && [ $((8#$mode & 8#022)) -eq 0 ] || return 1
            { [ "$d" = "$TRUST_STOP" ] || [ "$d" = / ]; } && return 0
            d="${d%/*}"
            [ -n "$d" ] || d=/
        done
    }
    podman_cand=""
    IFS=: read -r -a sp_dirs <<<"$SAFE_PATH"
    for sp in "${sp_dirs[@]}"; do
        rd="$(/usr/bin/realpath -e -- "$sp" 2>/dev/null)" || continue
        sys_chain "$rd" || die "a directory of the fixed PATH is not root-owned and closed to group and others: $rd" 3
        if [ -z "$podman_cand" ] && [ -f "$rd/podman" ]; then podman_cand="$rd/podman"; fi
    done
    [ -n "$podman_cand" ] || die "podman is not installed (looked only in the fixed PATH: $SAFE_PATH)" 3
    PODMAN="$(/usr/bin/realpath -e -- "$podman_cand")" || die "podman is not installed" 3
    { [ -f "$PODMAN" ] && [ ! -L "$PODMAN" ]; } || die "podman is not a regular file: $PODMAN" 3
    sys_chain "${PODMAN%/*}" || die "the directory of podman is not root-owned and closed to group and others: ${PODMAN%/*}" 3
    p_owner="$("$STATBIN" -c %u -- "$PODMAN")"
    p_mode="$("$STATBIN" -c %a -- "$PODMAN")"
    { [ "$p_owner" -eq "$TRUST_UID" ] && [ $((8#$p_mode & 8#022)) -eq 0 ]; } || die "podman is not root-owned and closed to group and others: $PODMAN" 3
    export PATH="$SAFE_PATH"
fi

# as_runner CMD...: the command as the runner account in a clean environment (rootless podman needs HOME and
# XDG_RUNTIME_DIR), from a directory the account can read. In a rehearsal there is no account switch.
RUNNER_UID="" RUNNER_HOME=""
if [ "$REHEARSAL" -eq 1 ]; then
    RUNNER_UID="$(id -u)" RUNNER_HOME="${HOME:-/}"
else
    getent passwd "$RA_USER" >/dev/null || die "no such account: $RA_USER" 3
    RUNNER_UID="$(id -u -- "$RA_USER")"
    RUNNER_HOME="$(getent passwd "$RA_USER" | cut -d: -f6)"
    [ "$RUNNER_UID" -ne 0 ] || die "the runner account must not be root" 3
fi
as_runner() {
    if [ "$REHEARSAL" -eq 1 ]; then
        (cd / && env "XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-/run/user/$RUNNER_UID}" "$@")
    else
        (cd / && runuser -u "$RA_USER" -- env -i "HOME=$RUNNER_HOME" "PATH=$CHECK_PATH" "XDG_RUNTIME_DIR=/run/user/$RUNNER_UID" "$@")
    fi
}

# ---------- 1. checks (nothing changes) ----------------------------------------------------------------------
# The build stage is made fresh under the root-owned LIB (see step 2), never inside a path the runner account
# owns: root writes only into directories root made, so a symlink planted by the runner cannot redirect a write.
STAGE=""
ENTRY_SRC="$SRC/ra-runner-entrypoint"
INPUTS=(ra-tools tools.toml ra-build-requires)
for f in ra-runner-entrypoint "${INPUTS[@]}"; do
    [ -f "$SRC/$f" ] && [ ! -L "$SRC/$f" ] || die "missing or not a regular file: $SRC/$f" 3
done
for pr in "${PROFILES[@]}"; do
    [ -f "$SRC/profiles/Containerfile.$pr" ] && [ ! -L "$SRC/profiles/Containerfile.$pr" ] || die "missing profile file: profiles/Containerfile.$pr" 3
done
# The source must not be changeable by anyone but root: every directory from the source folder up to / (live), the
# profiles directory, and every file the build reads. A directory the runner account can write lets it rename a
# checked file and swap another in before the copy, so profiles/ is walked like the rest. Symlinks are refused.
# In a rehearsal the owner may also be the invoking user and the walk stops at the source folder.
trusted() { # PATH: not a symlink, owned by root (or by us in a rehearsal), closed to group and others
    local owner mode
    [ ! -L "$1" ] || return 1
    owner="$("$STATBIN" -c %u -- "$1")" || return 1
    mode="$("$STATBIN" -c %a -- "$1")" || return 1
    [[ $owner =~ ^[0-9]+$ && $mode =~ ^[0-7]+$ ]] || return 1
    [ "$owner" -eq "$TRUST_UID" ] || { [ "$REHEARSAL" -eq 1 ] && [ "$owner" -eq "$(id -u)" ]; } || return 1
    [ $((8#$mode & 8#022)) -eq 0 ]
}
# chain_check PATH: the whole path is trusted: the nearest EXISTING ancestor resolves to itself (no symlink in any
# component) and every directory from there up to / is root-owned and closed to group and others (so the runner can not
# rename a folder and put a symlink in its place). In a rehearsal the walk stops below the parent of BASE (the tester's own
# folders above the copy are not part of the test). A missing tail is fine: chain_make creates it.
chain_check() {
    local path="$1" d stop=/
    d="$path"
    while [ ! -e "$d" ] && [ ! -L "$d" ]; do d="$(dirname -- "$d")"; done
    [ "$(realpath -e -- "$d" 2>/dev/null)" = "$d" ] || die "a path component is a symlink or does not resolve to itself (not trusted): $d (for $path)" 3
    [ -d "$d" ] || die "not a directory: $d (for $path)" 3
    if [ "$REHEARSAL" -eq 1 ]; then stop="$(dirname -- "$BASE")"; fi
    while :; do
        [ "$d" != "$stop" ] || [ "$stop" = / ] || break
        trusted "$d" || die "path is not root-owned and closed to group and others: $d (for $path)" 3
        [ "$d" != / ] || break
        d="$(dirname -- "$d")"
    done
}
# chain_make PATH: create the missing folders, top down, root-owned 0755 (mkdir -m ignores the umask)
chain_make() {
    local d="$1" parts=()
    while [ ! -e "$d" ] && [ ! -L "$d" ]; do parts=("$d" "${parts[@]}"); d="$(dirname -- "$d")"; done
    for d in "${parts[@]}"; do mkdir -m 0755 -- "$d"; done
}
trust_source() {
    local d f top
    # One path only: SRC must already be the fully resolved absolute path (no symlink in ANY component, no ".",
    # ".." or doubled or trailing slash). The check is repeated before the copy and after it, so a component
    # swapped for a symlink in between is caught, and nothing below ever uses a different spelling of the path.
    top="$(realpath -e -- "$SRC")" || die "source folder missing" 3
    [ "$top" = "$SRC" ] || die "the source path is not a resolved absolute path (a symlink, dot or extra slash in it): $SRC" 3
    [ ! -L "$SRC" ] || die "the source path is a symlink: $SRC" 3
    d="$top"
    while :; do
        trusted "$d" || die "source path is not root-owned and closed to group and others: $d" 3
        { [ "$REHEARSAL" -eq 1 ] && [ "$d" = "$top" ]; } && break
        [ "$d" != / ] || break
        d="$(dirname -- "$d")"
    done
    trusted "$SRC/profiles" || die "source profiles directory is not root-owned and closed to group and others" 3
    for f in ra-runner-entrypoint "${INPUTS[@]}"; do
        trusted "$SRC/$f" || die "source file is not root-owned and closed to group and others: $f" 3
    done
    for f in "${PROFILES[@]}"; do
        trusted "$SRC/profiles/Containerfile.$f" || die "source file is not root-owned and closed to group and others: profiles/Containerfile.$f" 3
    done
}
trust_source
if [ "$REHEARSAL" -ne 1 ]; then
    [ -d "$BASE/jobs" ] && [ ! -L "$BASE/jobs" ] || die "base directory not initialised: $BASE (run steps 02 to 05 first)" 3
fi
bash "$SRC/ra-tools" validate "$SRC/tools.toml" >/dev/null || die "the tool manifest is not valid; nothing was changed" 2
mapfile -t BUILD_ARGS < <(bash "$SRC/ra-tools" build-args "$SRC/tools.toml")
[ "${#BUILD_ARGS[@]}" -gt 0 ] || die "the manifest gave no build arguments" 2
for kv in "${BUILD_ARGS[@]}"; do
    [[ $kv =~ ^[A-Z0-9_]+=[A-Za-z0-9./:@_+-]+$ ]] || die "a build argument has a character outside the allowed set" 2
done

# tag_for PROFILE: sha256 of the four inputs, in a fixed order, first 16 hex.
tag_for() {
    local h
    h="$(cat -- "$STAGE_HASH_DIR/Containerfile.$1" "$STAGE_HASH_DIR/tools.toml" "$STAGE_HASH_DIR/ra-tools" "$STAGE_HASH_DIR/ra-build-requires" | sha256sum | cut -c1-16)"
    printf 'localhost/ra-runner-%s:%s\n' "$1" "$h"
}
# The hash is computed over the files exactly as they will be built: the staged copies (in a dry run, the source).
STAGE_HASH_DIR=""
declare -A TAG=()
if [ "$APPLY" -eq 1 ]; then :; else
    DRY_TMP=""
    trap '[ -z "$DRY_TMP" ] || rm -rf --one-file-system -- "$DRY_TMP"' EXIT
    DRY_TMP="$(mktemp -d)"
    STAGE_HASH_DIR="$DRY_TMP"
    for pr in "${PROFILES[@]}"; do cp -- "$SRC/profiles/Containerfile.$pr" "$STAGE_HASH_DIR/Containerfile.$pr"; done
    for f in "${INPUTS[@]}"; do cp -- "$SRC/$f" "$STAGE_HASH_DIR/$f"; done
    for pr in "${PROFILES[@]}"; do TAG[$pr]="$(tag_for "$pr")"; done
    rm -rf --one-file-system -- "$DRY_TMP"
    DRY_TMP=""
    say "DRY RUN: nothing was changed. With --apply this would:"
    say "  stage the Containerfiles and inputs in a fresh root-owned directory under $LIB (read-only for $RA_USER)"
    for pr in "${PROFILES[@]}"; do say "  build ${TAG[$pr]}   (always built; a tag that already exists is not trusted)"; done
    say "  build into the root-owned image store $STORE, smoke-check each image as $RA_USER through the additional-store configuration"
    say "  back up and replace $ETC/ra-runner/profile-images, $ETC/ra-runner/storage.conf and $LIB/ra-runner-entrypoint"
    say "  run the live end-to-end check through the installed entrypoint and roll back by itself on any failure"
    exit 0
fi

# ---------- 2. stage ------------------------------------------------------------------------------------------
BACKUP="" STAGE="" CREATED_TAGS=() TEST_JOB="" INSTALLED=0 CONF_DONE=0 VERIFIED=0 DONE=0
HAD_ENTRY=0 HAD_MAP=0 HAD_CONF=0 HAD_CC=0 HAD_REG=0 XDG_MADE=0
ENTRY_DST="$LIB/ra-runner-entrypoint"
MAP_DST="$ETC/ra-runner/profile-images"
CONF_DST="$ETC/ra-runner/storage.conf"
CC_DST="$ETC/ra-runner/containers.conf"
REG_DST="$ETC/ra-runner/registries.conf"
XDG_DIR="$ETC/ra-runner/xdg-empty"
declare -A IMG_ID=() OLD_ID=() NEW_ID=() BUILT=() NEW_SET=() NEW_UNKNOWN=()

file_hash() { sha256sum -- "$1" | cut -d' ' -f1; }
file_mode() { "$STATBIN" -c %a -- "$1"; }
# restore_file BACKUPFILE DST HAD: put the old file back and PROVE it (read-back of hash and mode), or remove the new
# one and prove it is gone. Returns non-zero on any doubt; a failure is never ignored.
restore_file() {
    local bak="$1" dst="$2" had="$3"
    if [ "$had" -eq 1 ]; then
        cp -p -- "$bak" "$dst.new" || return 1
        mv -fT -- "$dst.new" "$dst" || return 1
        [ "$(file_hash "$dst")" = "$(file_hash "$bak")" ] && [ "$(file_mode "$dst")" = "$(file_mode "$bak")" ] || return 1
    else
        rm -f -- "$dst" || return 1
        [ ! -e "$dst" ] || return 1
    fi
}

# rootpodman ARGS...: podman as root against the root-owned image store (never the runner's own store).
rootpodman() { "$PODMAN" --root "$STORE" --runroot "$RUNROOT" "$@"; }

# image_ids: the IDs of every image of the root store, intermediate ones too
# A failed listing is an error, never an empty list: the output goes through a variable with an explicit status check.
image_ids() {
    local out
    out="$(rootpodman images --all --no-trunc --format '{{.ID}}' 2>/dev/null)" || return 1
    printf '%s\n' "$out" | sed 's/^sha256://' | sort -u
}
# new_ids BEFORE AFTER: the IDs in AFTER that are not in BEFORE (plain bash, no process substitution)
new_ids() {
    local id out=""
    while read -r id; do
        [ -n "$id" ] || continue
        case $'\n'"$1"$'\n' in *$'\n'"$id"$'\n'*) ;; *) out+="$id " ;; esac
    done <<<"$2"
    printf '%s' "$out"
}
# image_in_use REF: a container in ANY state references the image
image_in_use() { [ -n "$(rootpodman ps -a --filter "ancestor=$1" --format '{{.ID}}' 2>/dev/null)" ]; }
# remove_images ID...: remove the images that nothing uses, WITHOUT force (podman refuses an image with children or a
# container, and so do we); children go first by repeating the pass. The IDs that are still there are put in LEFT_IDS.
LEFT_IDS=""
remove_images() {
    local pass id progress next=() rest=("$@")
    LEFT_IDS=""
    for pass in 1 2 3 4 5 6 7 8 9 10; do
        progress=0 next=()
        for id in "${rest[@]}"; do
            rootpodman image exists "$id" 2>/dev/null || continue
            if image_in_use "$id"; then next+=("$id"); continue; fi
            if rootpodman rmi "$id" >/dev/null 2>&1; then progress=1; else next+=("$id"); fi
        done
        rest=("${next[@]}")
        [ "${#rest[@]}" -gt 0 ] || return 0
        [ "$progress" -eq 1 ] || break
    done
    LEFT_IDS="${rest[*]}"
    return 1
}
# undo_image PROFILE: undo what this run did to the profile's tag in the root store, and PROVE it. A tag that did not
# exist is removed; a tag that did exist is put back on the image ID it had (read back). Then every image that is new
# since this profile's build started (the snapshot of the IDs before and after the build: the final image, a commit that
# was never tagged, intermediate layers) is removed, never forced and never when a container still uses it. Returns
# non-zero on any doubt; the images that are still there are named in LEFT_IDS.
undo_image() {
    local rc=0
    undo_image_core "$1" || rc=1
    if [ -n "${NEW_UNKNOWN[$1]:-}" ]; then
        LEFT_IDS="${LEFT_IDS:+$LEFT_IDS; }(the image list after the build could not be read: images, even untagged ones, may remain)"
        rc=1
    fi
    return "$rc"
}
undo_image_core() {
    local pr="$1" tag="${TAG[$pr]:-}" old="${OLD_ID[$pr]:-}" new="${NEW_ID[$pr]:-}" now id
    local -a gone=()
    LEFT_IDS=""
    [ -n "$tag" ] || return 0
    [ -n "$new" ] || [ -n "${BUILT[$pr]:-}" ] || return 0
    if [ -z "$old" ]; then
        if rootpodman image exists "$tag" 2>/dev/null; then
            if image_in_use "$tag"; then LEFT_IDS="$tag"; return 1; fi
            rootpodman rmi "$tag" >/dev/null 2>&1 || true
            if rootpodman image exists "$tag" 2>/dev/null; then LEFT_IDS="$tag"; return 1; fi
        fi
    else
        now="$(rootpodman image inspect --format '{{.Id}}' "$tag" 2>/dev/null)" || now=""
        now="${now#sha256:}"
        if [ "$now" != "$old" ]; then
            rootpodman tag "$old" "$tag" >/dev/null 2>&1 || { LEFT_IDS="$tag"; return 1; }
            now="$(rootpodman image inspect --format '{{.Id}}' "$tag" 2>/dev/null)" || { LEFT_IDS="$tag"; return 1; }
            [ "${now#sha256:}" = "$old" ] || { LEFT_IDS="$tag"; return 1; }
        fi
    fi
    [ -z "$new" ] || [ "$new" = "$old" ] || gone+=("$new")
    for id in ${NEW_SET[$pr]:-}; do
        [ "$id" != "$old" ] || continue
        gone+=("$id")
    done
    [ "${#gone[@]}" -eq 0 ] || remove_images "${gone[@]}"
}
rollback() {
    local rc=$? pr
    local -a left=()
    trap - EXIT ERR
    if [ "$DONE" -eq 1 ]; then exit 0; fi
    if [ "$VERIFIED" -eq 1 ]; then
        # The install was verified end to end; only the cleanup failed. Nothing is undone.
        err "installed and verified, but the cleanup failed: remove these as root: ${BACKUP:-} ${STAGE:-}"
        exit 4
    fi
    err "failed (exit $rc): rolling back"
    set +e
    if [ -n "$TEST_JOB" ]; then remove_test_job; fi
    if [ "$INSTALLED" -eq 1 ]; then
        restore_file "$BACKUP/ra-runner-entrypoint" "$ENTRY_DST" "$HAD_ENTRY" || left+=("$ENTRY_DST")
        restore_file "$BACKUP/profile-images" "$MAP_DST" "$HAD_MAP" || left+=("$MAP_DST")
    fi
    if [ "$CONF_DONE" -eq 1 ]; then
        restore_file "$BACKUP/storage.conf" "$CONF_DST" "$HAD_CONF" || left+=("$CONF_DST")
        restore_file "$BACKUP/containers.conf" "$CC_DST" "$HAD_CC" || left+=("$CC_DST")
        restore_file "$BACKUP/registries.conf" "$REG_DST" "$HAD_REG" || left+=("$REG_DST")
        if [ "$XDG_MADE" -eq 1 ]; then rmdir -- "$XDG_DIR" 2>/dev/null || left+=("$XDG_DIR"); fi
    fi
    for pr in "${PROFILES[@]}"; do
        undo_image "$pr" || left+=("image ${TAG[$pr]:-$pr} (old ID ${OLD_ID[$pr]:-none}, built ID ${NEW_ID[$pr]:-none}); still there or in use: ${LEFT_IDS:-?}")
    done
    if [ "${#left[@]}" -eq 0 ] && { [ "$INSTALLED" -eq 1 ] || [ "$CONF_DONE" -eq 1 ]; }; then
        say "rolled back and verified: entrypoint, profile image list and storage configuration restored; images undone"
    fi
    rm -f -- "$ENTRY_DST.new" "$MAP_DST.new" "$CONF_DST.new" "$CC_DST.new" "$REG_DST.new"
    if [ -n "$STAGE" ]; then rm -rf --one-file-system -- "$STAGE"; fi
    if [ "${#left[@]}" -gt 0 ]; then
        err "ROLLBACK INCOMPLETE: these could not be restored and verified (files may still hold the NEW content, images may be left):"
        for pr in "${left[@]}"; do err "  $pr"; done
        err "the backup is KEPT: $BACKUP (ra-runner-entrypoint, profile-images and storage.conf as they were before this run)"
        err "manual recovery: as root, copy each file from the backup over its path (cp -p, then mv), check with sha256sum and stat -c %a; put an image tag back with: podman --root $STORE --runroot $RUNROOT tag OLD_ID TAG; then remove the backup directory"
        exit 5
    fi
    if [ -n "$BACKUP" ]; then rm -rf --one-file-system -- "$BACKUP"; fi
    exit 1
}
# Free space first, before anything is made: the lib and etc directories need room for the backup, the stage and the
# new files; the filesystem that actually holds the IMAGE STORE needs room for six images (and the build context is the
# stage under LIB, checked above).
avail_kb() { # DIR: free kilobytes of the nearest existing parent
    local d="$1"
    while [ ! -d "$d" ]; do d="$(dirname -- "$d")"; done
    df --output=avail -k -- "$d" | tail -n 1 | tr -dc '0-9'
}
need_kb() { # DIR MINIMUM_KB LABEL
    local have
    have="$(avail_kb "$1")"
    [[ $have =~ ^[0-9]+$ ]] && [ "$have" -ge "$2" ] || die "not enough free disk space for $3 (need $(( $2 / 1024 )) MB, have $(( ${have:-0} / 1024 )) MB at $1); nothing was changed" 3
}
need_kb "$LIB" 65536 "the install files"
need_kb "$ETC" 16384 "the profile image list and storage configuration"
if [ "$REHEARSAL" -eq 1 ]; then need_kb "$STORE" 65536 "the image store"; else need_kb "$STORE" 10485760 "the image store (the filesystem that holds it)"; fi

# The whole path of every folder this script installs into or builds in is checked BEFORE anything is made.
chain_check "$LIB"
chain_check "$ETC/ra-runner"
chain_check "$STORE"
if [ -e "$XDG_DIR" ]; then
    [ -d "$XDG_DIR" ] && [ ! -L "$XDG_DIR" ] && [ -z "$(ls -A -- "$XDG_DIR")" ] || die "$XDG_DIR exists and is not an empty directory; refusing" 3
fi

# From here on a failure rolls back. The trap comes before the first thing that is made.
trap rollback EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

chain_make "$LIB"
chain_make "$ETC/ra-runner"
chain_check "$LIB"
chain_check "$ETC/ra-runner"
BACKUP="$(mktemp -d "$LIB/.profiles-backup.XXXXXXXX")"
backup_one() { # DST NAME HADVAR
    local dst="$1" name="$2"
    if [ -f "$dst" ] && [ ! -L "$dst" ]; then
        cp -p -- "$dst" "$BACKUP/$name"
        [ "$(file_hash "$dst")" = "$(file_hash "$BACKUP/$name")" ] || die "backup of $name does not read back" 1
        return 0
    fi
    [ ! -e "$dst" ] || die "$dst exists and is not a regular file; refusing" 3
    return 1
}
if backup_one "$ENTRY_DST" ra-runner-entrypoint; then HAD_ENTRY=1; fi
if backup_one "$MAP_DST" profile-images; then HAD_MAP=1; fi
if backup_one "$CONF_DST" storage.conf; then HAD_CONF=1; fi
if backup_one "$CC_DST" containers.conf; then HAD_CC=1; fi
if backup_one "$REG_DST" registries.conf; then HAD_REG=1; fi

# A fresh directory made by root under the root-owned LIB (mktemp -d creates it with O_EXCL, 0700; opened up to 0755
# so the runner can read the build context). Everything in it is root-owned and not writable by the runner: no
# chown, no path the runner can alter is followed. Checked: a plain directory, owned by us, resolving to itself.
STAGE="$(mktemp -d "$LIB/.profiles-stage.XXXXXXXX")"
[ -d "$STAGE" ] && [ ! -L "$STAGE" ] && [ -O "$STAGE" ] && [ "$(realpath -e -- "$STAGE")" = "$STAGE" ] ||
    die "the build stage is not a plain directory of ours: $STAGE" 3
chmod 0755 -- "$STAGE"
# Everything below is built and installed FROM THE STAGE only. Each copy is checked against its source by hash.
stage_copy() { # SRCFILE NAME MODE
    local h
    [ -f "$1" ] && [ ! -L "$1" ] || die "source is not a regular file: $1" 3
    install -m "$3" -- "$1" "$STAGE/$2"
    h="$(file_hash "$1")"
    [ "$(file_hash "$STAGE/$2")" = "$h" ] || die "the staged copy of $2 differs from its source" 3
}
trust_source   # again, right before the copy: a path component swapped since the first walk is refused here
for pr in "${PROFILES[@]}"; do stage_copy "$SRC/profiles/Containerfile.$pr" "Containerfile.$pr" 0444; done
stage_copy "$SRC/ra-tools" ra-tools 0555
stage_copy "$SRC/ra-build-requires" ra-build-requires 0555
stage_copy "$SRC/tools.toml" tools.toml 0444
stage_copy "$SRC/ra-runner-entrypoint" ra-runner-entrypoint 0444
trust_source   # nothing in the source changed owner, mode or path while it was copied
ENTRY_SRC="$STAGE/ra-runner-entrypoint"
bash "$STAGE/ra-tools" validate "$STAGE/tools.toml" >/dev/null || die "the staged tool manifest is not valid" 2
mapfile -t BUILD_ARGS < <(bash "$STAGE/ra-tools" build-args "$STAGE/tools.toml")
for kv in "${BUILD_ARGS[@]}"; do
    [[ $kv =~ ^[A-Z0-9_]+=[A-Za-z0-9./:@_+-]+$ ]] || die "a staged build argument has a character outside the allowed set" 2
done
STAGE_HASH_DIR="$STAGE"
for pr in "${PROFILES[@]}"; do TAG[$pr]="$(tag_for "$pr")"; done

# The root-owned image store: made by root, 0755, and checked at FULL depth (store_scan). An entry is refused when the
# runner account could change it: owned by the runner, writable by "other", or writable by group when the group is one of
# the runner's groups (in a rehearsal, where everything is owned by the tester: any group or other write bit). Symlinks
# are not followed, and a root-owned STICKY directory is allowed (a base image's /tmp is 1777), but it is counted and
# printed, because it is a stated residual: a process that can traverse into the layer directories can create new files in
# such a directory of a stored layer. Recommended closure, not done by this script: mount the store read-only for the
# runner (mount --bind, then mount -o remount,ro,bind STORE) or keep the layer directories untraversable.
# The store root is 0700 (root only) from here until a scan passed: the runner cannot traverse into the layers while root
# builds, changes modes and scans, so nothing it owns can be renamed or planted under a path root is about to touch (no
# rename-to-symlink race for chmod). It is published (0755) only after the scan, per profile, so the runner's checks can read it.
chain_make "$STORE"
chmod 0700 -- "$STORE"
chain_check "$STORE"
trusted "$STORE" || die "the image store directory is not root-owned and closed to group and others: $STORE" 3
store_scan() { # prints every entry the runner could change (non-empty output = not clean)
    local test_expr=() g
    if [ "$REHEARSAL" -eq 1 ]; then
        test_expr=(-perm /022)
    else
        test_expr=(-uid "$RUNNER_UID" -o -perm /002)
        for g in $(id -G -- "$RA_USER"); do test_expr+=(-o \( -perm /020 -gid "$g" \)); done
    fi
    find "$STORE" -xdev ! -type l \( "${test_expr[@]}" -o \( -type d -perm -1000 \) \) -print 2>/dev/null | head -n 5
}
SENTINEL="${RA_REHEARSAL_SENTINEL:-/tmp}"
[ "$REHEARSAL" -eq 1 ] || SENTINEL=/tmp
store_harden() { # root: no directory of a stored layer stays world-writable or sticky (a base image's /tmp is 1777)
    # Only directories root owns are changed (find does not follow symlinks; -type d is never a link). Containers get tmpfs
    # on /tmp and /scratch at run time, so the mode of a layer's /tmp does not matter to a job (measured, README).
    local before after
    [ "$("$STATBIN" -c %a -- "$STORE")" = 700 ] || die "the image store root is not 0700 while it is hardened" 1
    before="$("$STATBIN" -c %a -- "$SENTINEL")" || die "cannot read the mode of $SENTINEL" 1
    find "$STORE" -xdev -type d -uid "$EUID" \( -perm -0002 -o -perm -1000 \) -exec chmod go-w,-t -- {} + || die "could not clear the world-write and sticky bits in the image store" 1
    # Defense in depth: a chmod that followed a symlink out of the store would change an outside directory (/tmp is 1777).
    after="$("$STATBIN" -c %a -- "$SENTINEL")" || die "cannot read the mode of $SENTINEL" 1
    [ "$before" = "$after" ] || die "a symlink may have been followed: the mode of $SENTINEL changed from $before to $after during the store hardening" 1
}
store_report() { # one line for the live-check list
    local n sticky
    n="$(find "$STORE" -xdev 2>/dev/null | wc -l)"
    sticky="$(find "$STORE" -xdev -type d \( -perm -1000 -o -perm -0002 \) 2>/dev/null | wc -l)"
    say "store check: $n entries examined at full depth, writable entries: $(store_scan | wc -l), sticky or world-writable directories: $sticky"
}

# ---------- 3. storage configuration, build and smoke-check ----------------------------------------------------
manifest_version() { bash "$STAGE/ra-tools" get "$STAGE/tools.toml" "$1" version; }
expect_for() { # PROFILE: the line the smoke check must print first
    case "$1" in
    py311 | py312 | py313) printf 'Python %s\n' "$(manifest_version "python3.${1#py3}")" ;;
    node) printf 'v%s\n' "$(manifest_version node)" ;;
    visual | gyst-sec) printf 'Python %s\n' "$(manifest_version python3.13)" ;;
    esac
}
smoke_cmd_for() {
    case "$1" in
    py311 | py312 | py313) printf '/usr/local/bin/python3.%s --version' "${1#py3}" ;;
    node) printf 'node --version' ;;
    visual) printf '/usr/local/bin/python3.13 --version && node --version && command -v ra-chromium >/dev/null && chromium --version' ;;
    gyst-sec) printf '/usr/local/bin/python3.13 --version && gitleaks version && zizmor --version && actionlint -version && shellcheck --version && shfmt --version && hadolint --version && yamllint --version && ruff --version && mypy --version && opa version' ;;
    esac
}

# The runner's podman reads its storage configuration from this root-owned file (the entrypoint sets
# CONTAINERS_STORAGE_CONF for run2): the runner's own graph and run roots, plus the root-owned image store as an
# ADDITIONAL (read-only) image store. The two roots are asked of the runner's podman, not guessed.
graph_root="$(as_runner "$PODMAN" info --format '{{.Store.GraphRoot}}')" || die "cannot read the runner's graph root" 1
run_root="$(as_runner "$PODMAN" info --format '{{.Store.RunRoot}}')" || die "cannot read the runner's run root" 1
[[ $graph_root =~ ^/[A-Za-z0-9._/+-]+$ ]] || die "the runner's graph root has a character outside the allowed set" 1
[[ $run_root =~ ^/[A-Za-z0-9._/+-]+$ ]] || die "the runner's run root has a character outside the allowed set" 1
conf_tmp="$CONF_DST.new"
cat >"$conf_tmp" <<CONF
# Written by 11-install-profiles.sh, root-owned. run2 jobs use the profile images from the additional image store
# below, which only root can change. graphroot and runroot are the runner account's own.
[storage]
driver = "overlay"
graphroot = "$graph_root"
runroot = "$run_root"

[storage.options]
additionalimagestores = ["$STORE"]
CONF
chmod 0644 -- "$conf_tmp"
# containers.conf: minimal on purpose, no mounts, volumes, devices, env, cap_add, sysctls, seccomp profile or hooks. Every
# security setting of a job is an explicit flag of the entrypoint. registries.conf: nothing (run2 never pulls).
helper_dirs="$(sed -n 's/^PROFILE_HELPER_DIRS="\(.*\)"$/\1/p' "$ENTRY_SRC")"
[[ $helper_dirs =~ ^(/[A-Za-z0-9._+-]+)+( (/[A-Za-z0-9._+-]+)+)*$ ]] || die "the entrypoint's helper directory list is missing or has an unexpected form" 2
helper_toml=""
for d in $helper_dirs; do helper_toml+="${helper_toml:+, }\"$d\""; done
cat >"$CC_DST.new" <<CCONF
# Written by 11-install-profiles.sh, root-owned. run2 uses THIS file (CONTAINERS_CONF) instead of the runner's own
# containers.conf. Deliberately empty of settings: the entrypoint passes every security setting as a flag. The one setting
# is where podman finds its helper binaries (conmon, crun, pasta, netavark): root-owned directories only, not the PATH.
[containers]

[engine]
helper_binaries_dir = [$helper_toml]
CCONF
printf '# Written by 11-install-profiles.sh, root-owned. run2 never pulls an image, so no registry is configured.
' >"$REG_DST.new"
chmod 0644 -- "$CC_DST.new" "$REG_DST.new"
CONF_DONE=1
mv -fT -- "$conf_tmp" "$CONF_DST"
mv -fT -- "$CC_DST.new" "$CC_DST"
mv -fT -- "$REG_DST.new" "$REG_DST"
if [ ! -e "$XDG_DIR" ]; then mkdir -m 0755 -- "$XDG_DIR"; XDG_MADE=1; fi
if [ "$REHEARSAL" -ne 1 ]; then chown root:root -- "$CONF_DST" "$CC_DST" "$REG_DST" "$XDG_DIR"; fi
say "installed: $CONF_DST (additional image store: $STORE), $CC_DST, $REG_DST, $XDG_DIR"
# what the runner's podman is given for run2 (and for the smoke checks here)
RUNNER_CFG=("CONTAINERS_STORAGE_CONF=$CONF_DST" "CONTAINERS_CONF=$CC_DST" "CONTAINERS_REGISTRIES_CONF=$REG_DST" "XDG_CONFIG_HOME=$XDG_DIR")

# A tag is a mutable name, so an existing image is never trusted by its tag: every profile is built again from the
# stage, the ID the build reports is compared with the ID the tag resolves to, and that ID (64 hex) is what the
# root-owned list records and what run2 runs. A tag that already existed has its old image ID recorded, so a
# rollback can put it back.
for pr in "${PROFILES[@]}"; do
    tag="${TAG[$pr]}"
    args=()
    for kv in "${BUILD_ARGS[@]}"; do
        if grep -Eq "^ARG ${kv%%=*}\$" "$STAGE/Containerfile.$pr"; then args+=(--build-arg "$kv"); fi
    done
    if rootpodman image exists "$tag" 2>/dev/null; then
        old_id="$(rootpodman image inspect --format '{{.Id}}' "$tag")" || die "cannot read the ID of the existing $tag" 1
        old_id="${old_id#sha256:}"
        [[ $old_id =~ ^[0-9a-f]{64}$ ]] || die "the existing $tag has no readable image ID" 1
        OLD_ID[$pr]="$old_id"
        say "image $tag: tag existed before: rebuilt, not trusted (old ID $old_id)"
    fi
    ids_before="$(image_ids)" || die "cannot list the images before the build of $tag; refusing to build" 1
    BUILT[$pr]=1
    chmod 0700 -- "$STORE"
    say "build $tag as root into $STORE (network on, several minutes)"
    build_ok=1
    built_id="$(rootpodman build -q -f "$STAGE/Containerfile.$pr" "${args[@]}" -t "$tag" "$STAGE")" || build_ok=0
    # Whatever the build made, finished or not: every ID that is new since before it. A rollback removes them all.
    if ids_after="$(image_ids)"; then
        NEW_SET[$pr]="$(new_ids "$ids_before" "$ids_after")"
    else
        NEW_UNKNOWN[$pr]=1
        die "cannot list the images after the build of $tag; the new images are unknown" 1
    fi
    chain_check "$STORE"
    if [ "$build_ok" -eq 0 ]; then
        # A build can commit and move the tag and still exit non-zero before it reports an ID: look the tag up now, so a
        # rollback removes whatever is new (and puts the old image back on the tag).
        left_id="$(rootpodman image inspect --format '{{.Id}}' "$tag" 2>/dev/null)" || left_id=""
        left_id="${left_id#sha256:}"
        if [[ $left_id =~ ^[0-9a-f]{64}$ ]] && [ "$left_id" != "${OLD_ID[$pr]:-}" ]; then NEW_ID[$pr]="$left_id"; fi
        die "build failed for $tag" 1
    fi
    built_id="${built_id##*$'\n'}"
    built_id="${built_id#sha256:}"
    [[ $built_id =~ ^[0-9a-f]{64}$ ]] || die "the build of $tag did not report an image ID" 1
    NEW_ID[$pr]="$built_id"
    tag_id="$(rootpodman image inspect --format '{{.Id}}' "$tag")" || die "cannot read the ID of $tag" 1
    tag_id="${tag_id#sha256:}"
    [ "$tag_id" = "$built_id" ] || die "image ID mismatch for $tag: the build made $built_id, the tag now resolves to ${tag_id:-nothing}" 1
    store_harden
    offenders="$(store_scan)"
    [ -z "$offenders" ] || die "the image store is not clean: an entry the runner could change (writable by the runner, group or others; first ones: $(printf '%s' "$offenders" | tr '\n' ' ')), refusing" 1
    chmod 0755 -- "$STORE"   # published: the scan passed
    IMG_ID[$pr]="$built_id"
    # The check the runner's account sees: the image is found by ID in the READ-ONLY additional store, and runs.
    # ReadOnly is not an inspect field; `podman images` prints it (measured, podman 5.4.2: "sha256:<64 hex> false").
    # EXACTLY ONE line must carry the ID and say `true`; the same ID also in the runner's own store gives two lines.
    listing="$(as_runner env "${RUNNER_CFG[@]}" "$PODMAN" images --all --no-trunc --format '{{.ID}} {{.ReadOnly}}')" || die "the runner cannot list the images" 1
    hits="$(printf '%s\n' "$listing" | sed 's/^sha256://' | grep -Ec "^$built_id " || true)"
    ro_hits="$(printf '%s\n' "$listing" | sed 's/^sha256://' | grep -Fxc "$built_id true" || true)"
    { [ "$hits" -eq 1 ] && [ "$ro_hits" -eq 1 ]; } || die "image $built_id is not exactly one read-only entry for the runner ($hits listed, $ro_hits read-only): it is not served from the root-owned store alone" 1
    out="$(as_runner env "${RUNNER_CFG[@]}" timeout 300 "$PODMAN" run --rm --pull=never --network none --read-only --cap-drop ALL "$built_id" bash -c "$(smoke_cmd_for "$pr")")" ||
        die "smoke check failed for $tag"
    first="$(printf '%s\n' "$out" | head -n 1)"
    [ "$first" = "$(expect_for "$pr")" ] || die "smoke check: $tag printed '$first', the manifest says '$(expect_for "$pr")'"
    say "smoke $pr: $first (image $built_id, read-only store)"
done

# ---------- 4. install -----------------------------------------------------------------------------------------
map_tmp="$MAP_DST.new"
{ for pr in "${PROFILES[@]}"; do printf '%s=%s %s\n' "$pr" "${TAG[$pr]}" "${IMG_ID[$pr]}"; done; } >"$map_tmp"
chmod 0644 -- "$map_tmp"
entry_tmp="$ENTRY_DST.new"
if [ "$REHEARSAL" -eq 1 ]; then
    # A rehearsal copy has its own /etc: the copy of the entrypoint names the copy's files.
    [[ $PATH =~ ^[A-Za-z0-9._/:+-]+$ ]] || die "a rehearsal needs a plain PATH" 2
    rehearsal_podman="$PODMAN"
    mkdir -p -- "$ETC/ra-runner/run-user/$(id -u)"
    # The entrypoint calls its tools by absolute path (BIN); in a rehearsal BIN is a directory of links to the tester's tools
    # (the stat stub among them), made beside the runtime base.
    mkdir -p -- "$ETC/ra-runner/run-user/bin"
    for tool in stat realpath dirname ls grep getent id cut env timeout; do ln -sf -- "$(command -v "$tool")" "$ETC/ra-runner/run-user/bin/$tool"; done
    # A rehearsal only: the whitelisted environment of run2 would also drop the variables that steer the stub podman. They are
    # added to the whitelist of the REHEARSAL COPY of the entrypoint (never of the real one), as NAME=value words.
    rehearsal_pass=""
    while IFS= read -r v; do
        [[ $v =~ ^(STUB_[A-Z0-9_]+|PSTATE|SHIMS)$ ]] || continue
        [[ ${!v} =~ ^[A-Za-z0-9._/:+=,-]*$ ]] || continue
        rehearsal_pass+="\"$v=${!v}\" "
    done < <(compgen -e)
    sed -e "s|/etc/ra-runner|$ETC/ra-runner|g" -e "s|/var/lib/ra-runner/images|$STORE|g" \
        -e "s|^BIN=.*\$|BIN=$ETC/ra-runner/run-user/bin|" -e "s|^PROFILE_PATH=.*\$|PROFILE_PATH=$PATH|" -e "s|^PROFILE_PODMAN_LIST=.*\$|PROFILE_PODMAN_LIST=\"$rehearsal_podman\"|" \
        -e 's|^PROFILE_HELPER_DIRS=.*$|PROFILE_HELPER_DIRS=""|' -e "s|^PROFILE_RUNTIME_BASE=.*\$|PROFILE_RUNTIME_BASE=$ETC/ra-runner/run-user|" -- "$ENTRY_SRC" |
        sed -e "s|^        podman_cmd=(\"\$BIN/env\" -i |        podman_cmd=(\"\$BIN/env\" -i $rehearsal_pass|" >"$entry_tmp"
else
    cp -- "$ENTRY_SRC" "$entry_tmp"
fi
chmod 0755 -- "$entry_tmp"
INSTALLED=1
mv -fT -- "$map_tmp" "$MAP_DST"
mv -fT -- "$entry_tmp" "$ENTRY_DST"
if [ "$REHEARSAL" -ne 1 ]; then chown root:root -- "$MAP_DST" "$ENTRY_DST"; fi
say "installed: $MAP_DST and $ENTRY_DST"

# ---------- 5. live end-to-end check ----------------------------------------------------------------------------
# run_entry REQUEST: the installed entrypoint, as the runner user, with a clean environment, the way sshd does.
run_entry() {
    as_runner env "SSH_ORIGINAL_COMMAND=$1" bash "$ENTRY_DST" </dev/null
}
remove_test_job() {
    run_entry "rm $TEST_JOB" >/dev/null 2>&1 || true
    TEST_JOB=""
}
TEST_JOB="$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
[[ $TEST_JOB =~ ^[a-f0-9]{16}$ ]] || die "could not make a job id"
job_dir="$(realpath -e -- "$BASE")/jobs/$TEST_JOB"
as_runner mkdir -p -- "$job_dir/src" "$job_dir/deps" "$job_dir/cache" "$job_dir/host"
FAILED=0
quote() { printf '%s\n' "$1" | sed 's/^/  | /'; }
check_job() { # PROFILE
    local pr="$1" cmd b64 out rc want
    cmd="$(smoke_cmd_for "$pr"); ls /sys/class/net"
    b64="$(printf '%s' "$cmd" | base64 -w0)"
    say "live check run2 $pr:"
    out="$(run_entry "run2 $TEST_JOB $pr 1 1g 120 0 $b64" 2>&1)" && rc=0 || rc=$?
    quote "$out"
    want="$(expect_for "$pr")"
    if [ "$rc" -ne 0 ]; then err "run2 $pr exited $rc"; FAILED=1; return; fi
    printf '%s\n' "$out" | grep -Fxq -- "$want" || { err "run2 $pr did not print '$want'"; FAILED=1; return; }
    # The job saw only the loopback interface: the last line of the job output is the listing.
    printf '%s\n' "$out" | grep -Ex 'lo' >/dev/null || { err "run2 $pr: loopback not seen"; FAILED=1; return; }
    if printf '%s\n' "$out" | grep -Ex '(eth|en|wl|tap|veth|pasta)[a-z0-9]*' >/dev/null; then err "run2 $pr: the job saw a network interface"; FAILED=1; return; fi
    say "  ok: run2 $pr exit 0, printed '$want', network none"
}
store_report
for pr in "${PROFILES[@]}"; do check_job "$pr"; done
say "live check: a hostile profile name must be refused with no container started"
for bad in PY311 py311x '../py311' 'py311;id'; do
    # The semicolon case is refused by the character filter, the others by the exact match; all exit 2.
    out="$(run_entry "run2 $TEST_JOB $bad 1 1g 120 0 $(printf 'true' | base64 -w0)" 2>&1)" && rc=0 || rc=$?
    quote "$out"
    [ "$rc" -eq 2 ] || { err "hostile profile '$bad' exited $rc, wanted 2"; FAILED=1; }
done
if [ -n "$(as_runner "$PODMAN" ps -a --filter "name=ra-$TEST_JOB" --format '{{.Names}}')" ]; then err "a container for the hostile request exists"; FAILED=1; fi
OLD_IMAGE="$(sed -n 's/^RA_IMAGE=//p' "$ETC/ra-runner.conf" 2>/dev/null | head -n 1)"
[[ ${OLD_IMAGE:-} =~ ^[a-z0-9./_:-]+$ ]] || OLD_IMAGE="localhost/ra-runner:2"
if as_runner "$PODMAN" image exists "$OLD_IMAGE" 2>/dev/null; then
    say "live check: the old run verb ($OLD_IMAGE) still works"
    out="$(run_entry "run $TEST_JOB 3.13 1 1g 120 0 0 $(printf 'echo old-verb-ok' | base64 -w0)" 2>&1)" && rc=0 || rc=$?
    quote "$out"
    { [ "$rc" -eq 0 ] && printf '%s\n' "$out" | grep -Fxq old-verb-ok; } || { err "the old run verb failed (exit $rc)"; FAILED=1; }
else
    say "live check: SKIPPED the old run verb: image $OLD_IMAGE is not in the runner's store (the old verb cannot run on this host either way; this change does not touch it)"
    OLD_SKIPPED=1
fi
remove_test_job
[ "$FAILED" -eq 0 ] || die "the live end-to-end check failed" 1

# Verified end to end. From here a failure is only a cleanup failure: it is reported (exit 4) and nothing is undone.
VERIFIED=1
rm -rf --one-file-system -- "$BACKUP" "$STAGE" || die "cleanup failed" 4
if [ -e "$BACKUP" ] || [ -e "$STAGE" ]; then die "cleanup failed: $BACKUP $STAGE still exist" 4; fi
DONE=1
trap - EXIT
say ""
say "DONE and verified through the installed entrypoint. Images:"
if [ "${OLD_SKIPPED:-0}" -eq 1 ]; then say "NOTE: the old run verb was NOT checked (its image is not in the runner's store)"; fi
for pr in "${PROFILES[@]}"; do say "  $pr = ${TAG[$pr]}"; done
