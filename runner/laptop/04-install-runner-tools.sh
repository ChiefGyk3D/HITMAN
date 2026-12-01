#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# 04-install-runner-tools: install the entrypoint and sweep scripts root-owned, write
# /etc/ra-runner.conf and /etc/ra-runner/admission.conf, stage the build files for the runner user,
# and install the sweep
# as a systemd timer and service. Run 02 first (the account and /srv/ra-runner).
#
# usage: 04-install-runner-tools.sh [--profile FILE] [--src DIR] [--net-mode pasta|slirp4netns]
#                                   [--verify-sums FILE] [--user NAME] [--apply]
#   --src          folder holding the five runner tool files and laptop/{lib.sh,05-build-image.sh}
#                  (default: the parent of this folder)
#   --net-mode     must match the helper installed in step 03 (default RA_NET_HELPER, else pasta)
#   --verify-sums  an exact sha256sum-format manifest for all nine installed or staged source files
#
# The runner account is handed only the image pins: a pins file generated from the profile
# holds the image tag key and nothing else (no address, no account name). Every tool pin comes from the
# tool manifest tools.toml, staged with its reader ra-tools beside the Containerfile.
#
# Fact status (INFERRED; `systemd-analyze verify` below reads the real answer):
#   systemd oneshot service with User= and a timer using OnBootSec and OnUnitActiveSec is valid;
#   /usr/local/lib is root-owned and not writable by the runner, so the runner cannot edit its
#   own forced command; RA_NET_MODE `pasta` for passt, `slirp4netns:allow_host_loopback=false`
#   for the older helper.

set -Eeuo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"

SRC="" NET_MODE_ARG="" SUMS=""
usage() { echo "usage: $0 [--profile FILE] [--src DIR] [--net-mode pasta|slirp4netns] [--verify-sums FILE] [--user NAME] [--apply]"; }
while [ $# -gt 0 ]; do
    case "$1" in
    --apply) APPLY=1; shift ;;
    --profile) need_value "$1" $#; PROFILE_FILE="$2"; shift 2 ;;
    --src) need_value "$1" $#; SRC="$2"; shift 2 ;;
    --net-mode) need_value "$1" $#; NET_MODE_ARG="$2"; shift 2 ;;
    --verify-sums) need_value "$1" $#; SUMS="$2"; shift 2 ;;
    --user) need_value "$1" $#; set_user "$2"; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" 2 ;;
    esac
done
load_profile
resolve_user
[ -n "$NET_MODE_ARG" ] || NET_MODE_ARG="$(prof RA_NET_HELPER)"
[ -n "$NET_MODE_ARG" ] || NET_MODE_ARG=pasta
case "$NET_MODE_ARG" in
pasta) NET_MODE=pasta ;;
slirp4netns) NET_MODE='slirp4netns:allow_host_loopback=false' ;;
*) die "net mode must be pasta or slirp4netns" 2 ;;
esac
IMAGE_TAG="$(prof RA_IMAGE_TAG)"
[[ $IMAGE_TAG =~ ^[a-z0-9./_:-]+$ ]] || die "RA_IMAGE_TAG is missing or malformed in the profile" 2

[ -n "$SRC" ] || SRC="$(cd -- "$HERE/.." && pwd)"
# setup-all hands a staged phase its source folder as /proc/self/fd/N (an inherited, already verified stage
# directory). After the drop to the admin account the process cannot readlink that path (non-dumpable), so realpath
# fails on it; it is also not a symlink to follow, so it is kept as is. Only this exact form is accepted; every
# other path is resolved once with realpath -e.
SRC_IS_FD=0
if [[ $SRC =~ ^/proc/self/fd/[0-9]+$ ]]; then
    [ -d "$SRC" ] || die "source folder not found: $SRC" 2
    SRC_IS_FD=1
    [ -n "$SUMS" ] || die "refusing to install from $SRC: an inherited directory handle is not bound by the source-trust checks; pass --verify-sums" 3
else
    SRC="$(realpath -e -- "$SRC")" || die "source folder not found: $SRC" 2
fi
SOURCE_FILES=(ra-runner-entrypoint ra-runner-sweep ra-archive-extract ra-build-requires ra-tools tools.toml Containerfile.runner laptop/lib.sh laptop/05-build-image.sh)
for f in "${SOURCE_FILES[@]}"; do
    [ -f "$SRC/$f" ] && [ ! -L "$SRC/$f" ] || die "missing source file: $SRC/$f" 2
done

# Without --verify-sums the installer reads the source folder again after it prints the hashes, so
# anything on the way to it that anyone but this admin or root can write could be swapped between the
# two. Refuse it; --verify-sums copies the bytes to a root-owned directory first and has no such window.
# The folder, its laptop subfolder and the nine files must be owned by this admin or root and not group
# or world writable, and so must every ancestor directory up to /. A sticky directory that others can
# write (/tmp) counts only when the entry below it is owned by this admin (only its owner may rename or
# delete it there). SRC is resolved once above and only that path is used afterwards.
if [ -z "$SUMS" ]; then
    me_uid="$(id -u)"
    for src_path in "$SRC" "$SRC/laptop" "${SOURCE_FILES[@]/#/$SRC/}"; do
        read -r src_owner src_mode < <(stat -c '%u %a' -- "$src_path")
        { [ "$src_owner" = 0 ] || [ "$src_owner" = "$me_uid" ]; } && [ $((8#$src_mode & 8#022)) -eq 0 ] ||
            die "refusing to install from $src_path: it is writable by (or owned by) someone other than you or root, and the hashes shown would not bind what is installed; fix its owner and mode, or use --verify-sums" 3
    done
    read -r child_owner _ < <(stat -c '%u %a' -- "$SRC")
    src_dir="$SRC"
    while [ "$src_dir" != / ]; do
        src_dir="$(dirname -- "$src_dir")"
        read -r src_owner src_mode < <(stat -c '%u %a' -- "$src_dir")
        { [ "$src_owner" = 0 ] || [ "$src_owner" = "$me_uid" ]; } ||
            die "refusing to install from $SRC: its parent directory $src_dir is owned by someone other than you or root; fix it, or use --verify-sums" 3
        if [ $((8#$src_mode & 8#022)) -ne 0 ]; then
            { [ $((8#$src_mode & 8#1000)) -ne 0 ] && [ "$child_owner" = "$me_uid" ]; } ||
                die "refusing to install from $SRC: its parent directory $src_dir is writable by others (not sticky with an entry you own); fix it, or use --verify-sums" 3
        fi
        child_owner="$src_owner"
    done
fi

banner "04 install runner tools" \
    "creates /usr/local/lib/ra-runner (3 root-owned tools), runner configuration under /etc, files under /srv/ra-runner/build, /etc/systemd/system/ra-runner-sweep.{service,timer}; enables the timer" \
    "sudo systemctl disable --now ra-runner-sweep.timer, remove the paths above (99-uninstall.sh does all of it)" \
    "your admin user (sudo for each change)"
require_admin
init_tmp
VERIFIED_SRC=""
cleanup_install_tmp() {
    if [ -n "$VERIFIED_SRC" ]; then
        sudo rm -rf --one-file-system -- "$VERIFIED_SRC"
    fi
    rm -rf -- "$RA_TMPDIR"
}
trap cleanup_install_tmp EXIT
say "Source folder: $SRC"
say "Install payload: nine source files, including laptop/lib.sh and laptop/05-build-image.sh."

INSTALL_SRC="$SRC"
if [ -n "$SUMS" ]; then
    declare -A expected_sum=()
    manifest_error="manifest must contain exactly one entry for each installed source file"
    [ -f "$SUMS" ] || die "--verify-sums file not found" 2
    sums_abs="$(realpath -e -- "$SUMS")"
    while IFS= read -r line || [ -n "$line" ]; do
        [[ $line =~ ^([0-9a-f]{64})\ \ ([A-Za-z0-9./-]+)$ ]] || die "$manifest_error" 3
        digest="${BASH_REMATCH[1]}"
        name="${BASH_REMATCH[2]}"
        case " $name " in
        " ra-runner-entrypoint " | " ra-runner-sweep " | " ra-archive-extract " | " ra-build-requires " | " ra-tools " | " tools.toml " | " Containerfile.runner " | " laptop/lib.sh " | " laptop/05-build-image.sh ") ;;
        *) die "$manifest_error" 3 ;;
        esac
        [ -z "${expected_sum[$name]+x}" ] || die "$manifest_error" 3
        expected_sum["$name"]="$digest"
    done <"$sums_abs"
    [ "${#expected_sum[@]}" -eq "${#SOURCE_FILES[@]}" ] || die "$manifest_error" 3

    VERIFIED_BASE=/var/lib/ra-runner-install
    stage_suffix="$(python3 -I -c 'import secrets; print(secrets.token_hex(16))')"
    VERIFIED_SRC="$VERIFIED_BASE/verified.$stage_suffix"
    [[ $VERIFIED_SRC =~ ^/var/lib/ra-runner-install/verified\.[0-9a-f]{32}$ ]] || die "could not create a safe verified staging path" 3
    sudo install -d -o root -g root -m 0700 -- "$VERIFIED_BASE" "$VERIFIED_SRC"
    sudo install -d -o root -g root -m 0700 -- "$VERIFIED_SRC/laptop"
    source_fds=()
    for f in "${SOURCE_FILES[@]}"; do
        exec {source_fd}<"$SRC/$f" || die "could not open source file: $f" 3
        source_fds+=("$source_fd")
        [ "$(stat -Lc %F -- "/proc/$$/fd/$source_fd")" = "regular file" ] || die "source is not a regular file: $f" 3
        sudo install -o root -g root -m 0600 -- "/proc/$$/fd/$source_fd" "$VERIFIED_SRC/$f"
    done
    for f in "${SOURCE_FILES[@]}"; do
        actual_sum="$(sudo sha256sum -- "$VERIFIED_SRC/$f")"
        actual_sum="${actual_sum%% *}"
        [ "$actual_sum" = "${expected_sum[$f]}" ] ||
            die "the source files do not match $SUMS. Stop: they differ from what you inspected." 3
    done
    INSTALL_SRC="$VERIFIED_SRC"
    say "  checksum file matches."
fi
say ""
say "sha256 of the source files (compare with your inspection record):"
if [ -n "$VERIFIED_SRC" ]; then
    sudo sha256sum -- "${SOURCE_FILES[@]/#/$INSTALL_SRC/}" | sed 's/^/  /'
else
    (cd -- "$SRC" && sha256sum "${SOURCE_FILES[@]}") | sed 's/^/  /'
fi
for f in ra-runner-entrypoint ra-runner-sweep; do
    if [ -n "$VERIFIED_SRC" ]; then
        sudo bash -n "$INSTALL_SRC/$f" || die "bash -n failed on $f" 3
    else
        bash -n "$INSTALL_SRC/$f" || die "bash -n failed on $f" 3
    fi
done
say "  bash -n passed on both scripts."

if ! getent passwd "$RA_USER" >/dev/null; then
    if [ "$APPLY" -eq 1 ]; then die "the runner account does not exist; run 02-user-and-key.sh first" 3; fi
    say "NOTE: the runner account does not exist yet (run 02 first); showing the plan anyway."
fi

# install_file DESC SRC DEST OWNER GROUP MODE
install_file() {
    local desc="$1" src="$2" dest="$3" owner="$4" group="$5" mode="$6"
    if [ -n "$VERIFIED_SRC" ] && [[ $src == "$VERIFIED_SRC/"* ]]; then
        local name="${src#"$VERIFIED_SRC/"}"
        file_provenance_begin "$dest"
        run_change "$desc" sudo python3 -I -c '
import hashlib
import os
import stat
import subprocess
import sys

stage, source, destination, digest, owner, group, mode = sys.argv[1:]
stage_stat = os.stat(stage, follow_symlinks=False)
if not stat.S_ISDIR(stage_stat.st_mode) or stage_stat.st_uid != 0 or stat.S_IMODE(stage_stat.st_mode) != 0o700:
    raise SystemExit("refused: verified staging directory changed")
fd = os.open(source, os.O_RDONLY | os.O_NOFOLLOW)
try:
    source_stat = os.fstat(fd)
    if not stat.S_ISREG(source_stat.st_mode):
        raise SystemExit("refused: verified source is not a regular file")
    with os.fdopen(os.dup(fd), "rb") as source_file:
        actual = hashlib.file_digest(source_file, "sha256").hexdigest()
    if actual != digest:
        raise SystemExit("refused: verified source digest changed")
    stage_stat = os.stat(stage, follow_symlinks=False)
    if not stat.S_ISDIR(stage_stat.st_mode) or stage_stat.st_uid != 0 or stat.S_IMODE(stage_stat.st_mode) != 0o700:
        raise SystemExit("refused: verified staging directory changed")
    result = subprocess.run(
        ["install", "--backup=numbered", "-o", owner, "-g", group, "-m", mode, "--", f"/proc/self/fd/{fd}", destination],
        pass_fds=(fd,),
        check=False,
    )
    raise SystemExit(result.returncode)
finally:
    os.close(fd)
' "$VERIFIED_SRC" "$src" "$dest" "${expected_sum[$name]}" "$owner" "$group" "$mode"
        file_provenance_finish "$dest"
        return 0
    fi
    if [ -f "$dest" ] && [ ! -L "$dest" ] && cmp -s -- "$src" "$dest" && meta_matches "$dest" "$owner" "$group" "$mode"; then
        already_ok "$desc ($dest)"
        return 0
    fi
    file_provenance_begin "$dest"
    run_change "$desc" sudo install --backup=numbered -o "$owner" -g "$group" -m "$mode" -- "$src" "$dest"
    file_provenance_finish "$dest"
}

LIBDIR=/usr/local/lib/ra-runner
BASE=/srv/ra-runner
STAGE="$BASE/build/laptop"
UNIT_DIR=/etc/systemd/system

ensure_dir "root-owned tool directory" "$LIBDIR" root root 0755
install_file "install the forced-command entrypoint (root-owned, 0755)" "$INSTALL_SRC/ra-runner-entrypoint" "$LIBDIR/ra-runner-entrypoint" root root 0755
install_file "install the sweep script (root-owned, 0755)" "$INSTALL_SRC/ra-runner-sweep" "$LIBDIR/ra-runner-sweep" root root 0755
install_file "install the archive extractor (root-owned, 0755)" "$INSTALL_SRC/ra-archive-extract" "$LIBDIR/ra-archive-extract" root root 0755
add_undo "sudo rm -f $LIBDIR/ra-runner-entrypoint $LIBDIR/ra-runner-sweep $LIBDIR/ra-archive-extract && sudo rmdir $LIBDIR"

write_file "runner configuration" /etc/ra-runner.conf root root 0644 <<EOF
RA_BASE=$BASE
RA_IMAGE=$IMAGE_TAG
RA_NET_MODE=$NET_MODE
EOF
add_undo "sudo rm -f /etc/ra-runner.conf"

ensure_dir "runner admission configuration directory" /etc/ra-runner root root 0755
write_file "runner compiled admission defaults marker" /etc/ra-runner/admission.defaults root root 0444 <<'EOF'
This file records that the installer provisioned the compiled admission defaults.
EOF
write_file "runner admission configuration" /etc/ra-runner/admission.conf root root 0644 <<'EOF'
RA_MAX_JOBS=10
RA_MEM_BUDGET_MB=81920
RA_CPU_BUDGET=16
RA_LOAD_GUARD=0
RA_TMPFS_MB=1024
RA_MAX_ACTIVE_JOBS=32
RA_MAX_ACTIVE_BYTES=85899345920
RA_UPLOAD_CLAIM_BYTES=4294967296
EOF
add_undo "sudo rm -f /etc/ra-runner/admission.conf /etc/ra-runner/admission.defaults && sudo rmdir /etc/ra-runner"

if getent passwd "$RA_USER" >/dev/null || [ "$APPLY" -ne 1 ]; then
    ensure_dir "build directory" "$BASE/build" "$RA_USER" "$RA_USER" 0700
    install_file "stage Containerfile for the runner user" "$INSTALL_SRC/Containerfile.runner" "$BASE/build/Containerfile.runner" "$RA_USER" "$RA_USER" 0600
    install_file "stage build-requirement parser for the runner image" "$INSTALL_SRC/ra-build-requires" "$BASE/build/ra-build-requires" "$RA_USER" "$RA_USER" 0500
    install_file "stage the tool manifest reader for the runner image" "$INSTALL_SRC/ra-tools" "$BASE/build/ra-tools" "$RA_USER" "$RA_USER" 0500
    install_file "stage the tool manifest for the runner image" "$INSTALL_SRC/tools.toml" "$BASE/build/tools.toml" "$RA_USER" "$RA_USER" 0400
    ensure_dir "staged helper directory" "$STAGE" "$RA_USER" "$RA_USER" 0700
    install_file "stage lib.sh for step 05" "$INSTALL_SRC/laptop/lib.sh" "$STAGE/lib.sh" "$RA_USER" "$RA_USER" 0600
    install_file "stage 05-build-image.sh" "$INSTALL_SRC/laptop/05-build-image.sh" "$STAGE/05-build-image.sh" "$RA_USER" "$RA_USER" 0700
    prof_subset RA_IMAGE_TAG >"$RA_TMPDIR/pins.env"
    chmod 0600 "$RA_TMPDIR/pins.env"
    install_file "stage the image pins (only the image tag of the profile)" "$RA_TMPDIR/pins.env" "$STAGE/ra-pins.env" "$RA_USER" "$RA_USER" 0600
    add_undo "sudo rm -rf --one-file-system $STAGE   (the rest of $BASE is removed by 99-uninstall.sh)"
fi

UNITS_CHANGED=0
write_file "sweep service unit" "$UNIT_DIR/ra-runner-sweep.service" root root 0644 <<EOF
[Unit]
Description=Remove stale remote-runner job directories

[Service]
Type=oneshot
User=$RA_USER
WorkingDirectory=/
ExecStart=$LIBDIR/ra-runner-sweep 6
EOF
[ "$LAST" != done ] || UNITS_CHANGED=1
write_file "sweep timer unit" "$UNIT_DIR/ra-runner-sweep.timer" root root 0644 <<EOF
[Unit]
Description=Sweep stale remote-runner job directories every 30 minutes

[Timer]
OnBootSec=10min
OnUnitActiveSec=30min

[Install]
WantedBy=timers.target
EOF
[ "$LAST" != done ] || UNITS_CHANGED=1
add_undo "sudo systemctl disable --now ra-runner-sweep.timer; sudo rm -f $UNIT_DIR/ra-runner-sweep.service $UNIT_DIR/ra-runner-sweep.timer; sudo systemctl daemon-reload"

if [ "$UNITS_CHANGED" -eq 1 ] || [ "$APPLY" -ne 1 ]; then
    run_change "reload systemd so it sees the units" sudo systemctl daemon-reload
fi
if [ "$(systemctl is-enabled ra-runner-sweep.timer 2>/dev/null || true)" = enabled ] && systemctl is-active --quiet ra-runner-sweep.timer; then
    already_ok "sweep timer enabled and active"
else
    run_change "enable and start the sweep timer" sudo systemctl enable --now ra-runner-sweep.timer
fi

if [ -f "$UNIT_DIR/ra-runner-sweep.service" ] && [ -f "$UNIT_DIR/ra-runner-sweep.timer" ]; then
    say ""
    say "Verification (read-only):"
    if systemd-analyze verify "$UNIT_DIR/ra-runner-sweep.service" "$UNIT_DIR/ra-runner-sweep.timer" 2>&1 | sed 's/^/  analyze: /'; then
        record OK "systemd-analyze verify ran (read its output above; any line is a warning to read)"
    fi
    say "  timer enabled: $(systemctl is-enabled ra-runner-sweep.timer 2>&1 || true)"
    say "  timer active:  $(systemctl is-active ra-runner-sweep.timer 2>&1 || true)"
fi

if [ -d "$BASE/jobs" ] && getent passwd "$RA_USER" >/dev/null; then
    run_change "run the sweep once now (removes nothing unless a job dir is over 6 hours old)" sudo systemctl start ra-runner-sweep.service
fi

say ""
say "Next: step 05 as the runner account (the cd / matters: the runner cannot read your current directory):"
say "  (cd / && sudo -u $RA_USER -H bash $STAGE/05-build-image.sh --pins $STAGE/ra-pins.env --user $RA_USER --apply)"
finish
