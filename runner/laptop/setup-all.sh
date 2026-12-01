#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# setup-all: the way to set up the runner laptop. One run, one confirmation. It runs the whole series in
# the safe order by calling the numbered scripts in their --yes mode (RA_YES=1: the per-change y/N is
# suppressed after the plan was confirmed once; every command is still printed before it runs and every
# safety check inside the scripts still runs). Dry-run is the default.
#
#   bootstrap    00  sshd hardening FIRST, updates, base packages, hostname, ufw, ssh service
#   runner-user  02  runner account, restricted key, sshd Match block
#   packages     03  podman, uidmap, network helper, nftables
#   tools        04  root-owned entrypoint and sweep, sweep timer, build files, image pins
#   image        05  rootless build with base images and selected direct packages pinned
#   keep-awake   09  lid closed keeps it running, Wi-Fi power save off
#   egress       07  nftables egress filter for the runner account + boot unit
#   claude-ro    10  read-only diagnostics account (own key)
#   firewall     06  ssh only from the connector (LAST; it STOPS if your session is not from there)
#
# usage: setup-all.sh --profile FILE [--apply --recorded] [--no-claude-ro] [--skip-upgrade] [--resume-from PHASE]
#   --profile FILE     the profile env file (docs/runner-profile-keys.md); or set RA_PROFILE_ENV. Every site
#                      value comes from it; there are no defaults for addresses, names or pins.
#   (no --apply)       print the full plan and run every script in dry-run mode
#   --apply            run for real. Needs --recorded, the sudo password (asked once by sudo itself before
#                      immutable staging) and the fixed word typed once after the plan.
#   --recorded         you recorded the files, packages and images listed in the plan in the private
#                      inspection record. Without it the run stays a dry run.
#   --no-claude-ro     skip phase claude-ro
#   --skip-upgrade     skip apt full-upgrade in phase bootstrap
#   --resume-from P    start at phase P (after a failure); earlier phases are skipped
#
# 00 REFUSES (exit 3) when the admin account has no ssh key yet, so the run stops at phase 1 before any
# change. No reboot is done: if one is needed it is reported at the end.
#
# Exit codes: 0 ok (dry-run: plan printed), 1 a phase failed, 2 usage error, 3 wrong user or missing
# precondition, 4 you did not type the confirmation word.

set -Eeuo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"

USE_CLAUDE=1
SKIP_UPGRADE=0
RECORDED=0
RESUME=""
CONFIRM_WORD=proceed
PHASES=(bootstrap runner-user packages tools image keep-awake egress claude-ro firewall)

usage() {
    cat <<EOF
usage: $0 --profile FILE [--apply --recorded] [--no-claude-ro] [--skip-upgrade] [--resume-from PHASE]
phases: ${PHASES[*]}
EOF
}
while [ $# -gt 0 ]; do
    case "$1" in
    --apply) APPLY=1; shift ;;
    --recorded) RECORDED=1; shift ;;
    --profile) need_value "$1" $#; PROFILE_FILE="$2"; shift 2 ;;
    --no-claude-ro) USE_CLAUDE=0; shift ;;
    --skip-upgrade) SKIP_UPGRADE=1; shift ;;
    --resume-from) need_value "$1" $#; RESUME="$2"; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" 2 ;;
    esac
done
[ -n "$PROFILE_FILE" ] || { usage >&2; die "no profile: pass --profile FILE or set RA_PROFILE_ENV" 2; }
load_profile
resolve_user
HOST_NEW="$(prof RA_HOSTNAME)"
[ -n "$HOST_NEW" ] || die "RA_HOSTNAME is missing in the profile" 2
mapfile -t CONNECTORS < <(prof_list RA_CONNECTOR_ADDRS)
[ "${#CONNECTORS[@]}" -ge 1 ] || die "RA_CONNECTOR_ADDRS is missing in the profile" 2
for c in "${CONNECTORS[@]}"; do valid_addr "$c" || die "RA_CONNECTOR_ADDRS holds an entry that is not an address or CIDR shape" 2; done
[ "${#CONNECTORS[@]}" -eq 1 ] || die "the key from= and the firewall rule take one connector entry; list a single address or CIDR (found ${#CONNECTORS[@]})" 2
CONNECTOR="${CONNECTORS[0]}"
mapfile -t RESOLVERS < <(prof_list RA_RESOLVER_ADDRS)
[ "${#RESOLVERS[@]}" -ge 1 ] || die "RA_RESOLVER_ADDRS is missing in the profile (the egress filter needs the one resolver the runner may use)" 2
NET_HELPER="$(prof RA_NET_HELPER)"
[ -n "$NET_HELPER" ] || NET_HELPER=pasta
case "$NET_HELPER" in pasta | slirp4netns) ;; *) die "RA_NET_HELPER must be pasta or slirp4netns" 2 ;; esac
IMAGE_TAG="$(prof RA_IMAGE_TAG)"
[ -n "$IMAGE_TAG" ] || die "RA_IMAGE_TAG is missing in the profile" 2
CLAUDE_USER="$(prof RA_CLAUDE_RO_USER)"
if [ "$USE_CLAUDE" -eq 1 ] && [ -z "$CLAUDE_USER" ]; then die "RA_CLAUDE_RO_USER is missing in the profile (or pass --no-claude-ro)" 2; fi
if [ -n "$RESUME" ]; then
    ok=0
    for p in "${PHASES[@]}"; do [ "$p" = "$RESUME" ] && ok=1; done
    [ "$ok" -eq 1 ] || die "--resume-from must be one of: ${PHASES[*]}" 2
fi
if [ "$APPLY" -eq 1 ] && [ "$RECORDED" -eq 0 ]; then
    say "NOTE: --apply without --recorded: this stays a DRY RUN. The inspection record gate (the list in the plan) must be done first, then pass --recorded."
    APPLY=0
fi

banner "setup-all: the whole runner laptop in one run" \
    "everything in the plan below (accounts, keys, sshd, sudoers, packages, image, services, nftables, ufw)" \
    "99-uninstall.sh --undo-bootstrap --undo-keep-awake --undo-claude-ro --apply (and per-phase hints on a failure)" \
    "your admin user (sudo; the password is asked once, by sudo itself)"
[ "$(id -u)" -ne 0 ] || die "run this as your normal admin user, not root" 3
ADMIN="$(id -un)"
[ "$ADMIN" != "$RA_USER" ] || die "run this as your admin user, not as the runner account" 3
command -v sudo >/dev/null 2>&1 || die "sudo is not installed" 3
if [ "$APPLY" -eq 1 ]; then need_tty; fi
init_tmp
LOGDIR="$RA_TMPDIR/logs"
mkdir -m 0700 "$LOGDIR"
KEEP_PID=""
VERIFIED_STAGE=""
# Root-only parent of the staged copies. No helper touches this directory: lib.sh creates and re-modes
# /var/lib/ra-runner-setup (markers, provenance manifest) as 0755, so the stage must NOT live under it.
STAGE_PARENT=/var/lib/ra-runner-stage
cleanup() {
    [ -z "$KEEP_PID" ] || kill "$KEEP_PID" 2>/dev/null || true
    [ -z "$VERIFIED_STAGE" ] || sudo rm -rf --one-file-system -- "$VERIFIED_STAGE" 2>/dev/null || true
    [ -z "$VERIFIED_STAGE" ] || sudo rmdir -- "$STAGE_PARENT" 2>/dev/null || true
    rm -rf -- "$RA_TMPDIR"
}
trap cleanup EXIT

PROFILE_DIR="$(cd -- "$(dirname -- "$PROFILE_FILE")" && pwd)"
RUNNER_KEY="$PROFILE_DIR/$(prof RA_RUNNER_KEY_FILE)"
CLAUDE_KEY="$PROFILE_DIR/$(prof RA_CLAUDE_RO_KEY_FILE)"
valid_pubkey_name "$(prof RA_RUNNER_KEY_FILE)" || die "RA_RUNNER_KEY_FILE must be a plain file name ending .pub" 2
if [ "$USE_CLAUDE" -eq 1 ]; then valid_pubkey_name "$(prof RA_CLAUDE_RO_KEY_FILE)" || die "RA_CLAUDE_RO_KEY_FILE must be a plain file name ending .pub" 2; fi

SRC_PARENT="$(cd -- "$HERE/.." && pwd)"
for f in "$SRC_PARENT/ra-runner-entrypoint" "$SRC_PARENT/ra-runner-sweep" "$SRC_PARENT/ra-archive-extract" "$SRC_PARENT/ra-build-requires" "$SRC_PARENT/ra-tools" "$SRC_PARENT/tools.toml" "$SRC_PARENT/Containerfile.runner" \
    "$HERE/00-bootstrap.sh" "$HERE/02-user-and-key.sh" "$HERE/03-packages.sh" "$HERE/04-install-runner-tools.sh" \
    "$HERE/05-build-image.sh" "$HERE/06-firewall.sh" "$HERE/07-egress-filter.sh" "$HERE/09-keep-awake.sh" \
    "$HERE/10-claude-readonly-account.sh" "$HERE/ra-claude-ro-entrypoint" "$HERE/01-readonly-checks.sh"; do
    [ -f "$f" ] || die "missing file: $f (use the whole folder)" 3
done

sum_of() { (cd -- "$(dirname -- "$1")" && sha256sum -- "$(basename -- "$1")" | awk '{print $1}'); }
# The nine files step 04 installs or stages. Their sums are taken ONCE, when the plan is printed, into a private
# file; the tools phase is run with --verify-sums on that file, so the bytes that get installed must be the bytes
# whose hashes were shown and recorded. A file changed after the display makes the tools phase refuse (exit 3).
PAYLOAD_FILES=(ra-runner-entrypoint ra-runner-sweep ra-archive-extract ra-build-requires ra-tools tools.toml Containerfile.runner laptop/lib.sh laptop/05-build-image.sh)
STAGE_FILES=(
    ra-runner-entrypoint ra-runner-sweep ra-archive-extract ra-build-requires ra-tools tools.toml Containerfile.runner
    laptop/lib.sh laptop/00-bootstrap.sh laptop/01-readonly-checks.sh laptop/02-user-and-key.sh
    laptop/03-packages.sh laptop/04-install-runner-tools.sh laptop/05-build-image.sh laptop/06-firewall.sh
    laptop/07-egress-filter.sh laptop/09-keep-awake.sh laptop/10-claude-readonly-account.sh
    laptop/ra-claude-ro-entrypoint
)
PAYLOAD_SUMS="$RA_TMPDIR/payload.sha256"
STAGE_SUMS="$RA_TMPDIR/setup-stage.sha256"

stage_apply_sources() {
    local rel source_fd actual expected stage_suffix
    stage_suffix="$(python3 -I -c 'import secrets; print(secrets.token_hex(16))')"
    VERIFIED_STAGE="$STAGE_PARENT/verified.$stage_suffix"
    [[ $VERIFIED_STAGE =~ ^/var/lib/ra-runner-stage/verified\.[0-9a-f]{32}$ ]] || die "could not create a safe setup staging path" 3
    # The parent is a dedicated root-only 0700 directory that no helper touches; phases reach the stage dir through
    # an inherited fd, never by name. The stage dir itself is 0711 (execute only): the admin or runner account a
    # phase drops to must traverse it to open /proc/self/fd/N/<rel>, but only root can list it or write in it.
    # Files are root-owned 0555, laptop/ 0755. The launcher re-checks the parent and the stage dir by descriptor.
    sudo install -d -o root -g root -m 0700 -- "$STAGE_PARENT"
    sudo install -d -o root -g root -m 0711 -- "$VERIFIED_STAGE"
    sudo install -d -o root -g root -m 0755 -- "$VERIFIED_STAGE/laptop"
    : >"$STAGE_SUMS"
    chmod 0600 "$STAGE_SUMS"
    for rel in "${STAGE_FILES[@]}"; do
        [ -f "$SRC_PARENT/$rel" ] && [ ! -L "$SRC_PARENT/$rel" ] || die "missing or linked setup source: $rel" 3
        exec {source_fd}<"$SRC_PARENT/$rel" || die "could not open setup source: $rel" 3
        [ "$(stat -Lc %F -- "/proc/$$/fd/$source_fd")" = "regular file" ] || die "setup source is not a regular file: $rel" 3
        expected="$(sha256sum -- "/proc/$$/fd/$source_fd")"
        expected="${expected%% *}"
        printf '%s  %s\n' "$expected" "$rel" >>"$STAGE_SUMS"
        sudo install -o root -g root -m 0555 -- "/proc/$$/fd/$source_fd" "$VERIFIED_STAGE/$rel"
        exec {source_fd}<&-
    done
    [ "$(wc -l <"$STAGE_SUMS")" -eq "${#STAGE_FILES[@]}" ] || die "setup staging manifest is incomplete" 3
    for rel in "${STAGE_FILES[@]}"; do
        expected="$(awk -v name="$rel" '$2 == name { print $1 }' "$STAGE_SUMS")"
        [ -n "$expected" ] || die "setup staging manifest is incomplete" 3
        actual="$(sudo sha256sum -- "$VERIFIED_STAGE/$rel")"
        actual="${actual%% *}"
        [ "$actual" = "$expected" ] || die "setup staging verification failed for $rel" 3
    done
    : >"$PAYLOAD_SUMS"
    for rel in "${PAYLOAD_FILES[@]}"; do
        awk -v name="$rel" '$2 == name { print }' "$STAGE_SUMS" >>"$PAYLOAD_SUMS"
    done
    chmod 0600 "$PAYLOAD_SUMS"
}

run_staged_as() { # USER REL ARG...
    local user="$1" rel="$2" digest
    shift 2
    digest="$(awk -v name="$rel" '$2 == name { print $1 }' "$STAGE_SUMS")"
    [ -n "$digest" ] || die "staged phase is absent from the exact manifest: $rel" 3
    sudo env RA_YES=1 RA_RECORDED=1 python3 -I -c '
import hashlib
import os
import pwd
import stat
import sys

stage, rel, expected, user, *args = sys.argv[1:]
parent_fd = os.open(os.path.dirname(stage), os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
try:
    parent_stat = os.fstat(parent_fd)
    if not stat.S_ISDIR(parent_stat.st_mode) or parent_stat.st_uid != os.geteuid() or stat.S_IMODE(parent_stat.st_mode) & 0o077:
        raise SystemExit("refused: verified setup staging parent changed")
    stage_fd = os.open(os.path.basename(stage), os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent_fd)
finally:
    os.close(parent_fd)
try:
    stage_stat = os.fstat(stage_fd)
    if not stat.S_ISDIR(stage_stat.st_mode) or stage_stat.st_uid != os.geteuid() or stat.S_IMODE(stage_stat.st_mode) != 0o711:
        raise SystemExit("refused: verified setup staging directory changed")
    source_fd = os.open(rel, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=stage_fd)
    try:
        source_stat = os.fstat(source_fd)
        if not stat.S_ISREG(source_stat.st_mode) or source_stat.st_uid != os.geteuid():
            raise SystemExit("refused: staged phase changed")
        with os.fdopen(os.dup(source_fd), "rb") as source:
            actual = hashlib.file_digest(source, "sha256").hexdigest()
        if actual != expected:
            raise SystemExit("refused: staged phase digest changed")
    finally:
        os.close(source_fd)
    account = pwd.getpwnam(user)
    args = [f"/proc/self/fd/{stage_fd}" if arg == "@STAGE@" else arg for arg in args]
    if os.geteuid() != 0 and account.pw_uid != os.geteuid():
        raise SystemExit("refused: staged launcher did not receive privilege for the requested account")
    if os.geteuid() == 0:
        os.initgroups(account.pw_name, account.pw_gid)
        os.setgid(account.pw_gid)
        os.setuid(account.pw_uid)
    os.chdir("/")
    # Intended: the target account inherits this read-only fd on the stage dir, so it can read every staged file.
    # That is code only (no secrets), the files are root-owned 0555 and nothing is writable, and the admin has sudo.
    os.set_inheritable(stage_fd, True)
    environment = {
        "HOME": account.pw_dir,
        "LOGNAME": account.pw_name,
        "PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
        "RA_RECORDED": "1",
        "RA_YES": "1",
        "USER": account.pw_name,
        "XDG_RUNTIME_DIR": f"/run/user/{account.pw_uid}",
        **({"SSH_CONNECTION": os.environ["SSH_CONNECTION"]} if "SSH_CONNECTION" in os.environ else {}),
        **({"TERM": os.environ["TERM"]} if "TERM" in os.environ else {}),
    }
    os.execve("/usr/bin/bash", ["/usr/bin/bash", f"/proc/self/fd/{stage_fd}/{rel}", *args], environment)
finally:
    os.close(stage_fd)
' "$VERIFIED_STAGE" "$rel" "$digest" "$user" "$@"
}

run_staged() { run_staged_as "$ADMIN" "$@"; }
print_plan() {
    say ""
    say "==================== THE PLAN ===================="
    say "Settings come from the profile; values are shown on this screen only."
    say "  hostname:            $HOST_NEW"
    say "  admin account:       $ADMIN"
    say "  runner account:      $RA_USER"
    say "  connector address:   $CONNECTOR  (runner key from=, diagnostics key from=, firewall rule, egress reply path)"
    say "  DNS resolver(s):     ${RESOLVERS[*]}  (egress allow, port 53 only)"
    say "  net helper:          $NET_HELPER"
    say "  image tag:           $IMAGE_TAG (base images and selected direct packages pinned)"
    if [ "$USE_CLAUDE" -eq 1 ]; then say "  diagnostics account: $CLAUDE_USER"; else say "  diagnostics account: skipped (--no-claude-ro)"; fi
    say ""
    say "Phases, in order:"
    say "  1 bootstrap    00-bootstrap.sh  (REFUSES if the admin account has no ssh key; writes the sshd key-only drop-in BEFORE installing or"
    say "                 reloading ssh and before opening ufw; apt update/upgrade$([ "$SKIP_UPGRADE" -eq 1 ] && echo " (skipped)"); base packages; hostname; ufw allow ssh then enable)"
    say "  2 runner-user  02-user-and-key.sh  (runner account, linger, /srv/ra-runner, restricted key with from=, sshd Match block)"
    say "  3 packages     03-packages.sh --net-helper $NET_HELPER --with-nftables"
    say "  4 tools        04-install-runner-tools.sh  (root-owned tools, host and admission config, sweep timer, staged build files, image pins only)"
    say "  5 image        05-build-image.sh as the runner account  (pinned digests, versions; smoke check; image-record.txt)"
    say "  6 keep-awake   09-keep-awake.sh"
    say "  7 egress       07-egress-filter.sh  (resolver port 53 only; connector reply path only; private ranges dropped)"
    if [ "$USE_CLAUDE" -eq 1 ]; then say "  8 claude-ro    10-claude-readonly-account.sh"; else say "  8 claude-ro    skipped"; fi
    say "  9 firewall     06-firewall.sh  (STOPS if this ssh session is not from the allowed address; deletes broad ssh rules)"
    if [ -n "${SSH_CONNECTION:-}" ] && ! addr_in_cidr "${SSH_CONNECTION%% *}" "$CONNECTOR"; then
        say ""
        say "  WARNING: this ssh session does not come from the connector. The firewall phase will STOP (exit 3) at the end."
        say "           Run the whole thing from the laptop console, or from a session that arrives from the connector."
    fi
    say ""
    say "---- RECORD GATE (private inspection record) -- --recorded means ALL of this is recorded with a verdict ----"
    say "Files (sha256):"
    if [ "$APPLY" -ne 1 ]; then
        (cd -- "$SRC_PARENT" && sha256sum -- "${PAYLOAD_FILES[@]}") >"$PAYLOAD_SUMS" || die "could not hash the payload files" 3
        chmod 0600 "$PAYLOAD_SUMS"
    fi
    for f in "$SRC_PARENT/ra-runner-entrypoint" "$SRC_PARENT/ra-runner-sweep" "$SRC_PARENT/ra-archive-extract" "$SRC_PARENT/ra-build-requires" "$SRC_PARENT/ra-tools" "$SRC_PARENT/tools.toml" "$SRC_PARENT/Containerfile.runner" \
        "$HERE/lib.sh" "$HERE/setup-all.sh" "$HERE/00-bootstrap.sh" "$HERE/01-readonly-checks.sh" "$HERE/02-user-and-key.sh" "$HERE/03-packages.sh" \
        "$HERE/04-install-runner-tools.sh" "$HERE/05-build-image.sh" "$HERE/06-firewall.sh" "$HERE/07-egress-filter.sh" "$HERE/09-keep-awake.sh" \
        "$HERE/10-claude-readonly-account.sh" "$HERE/ra-claude-ro-entrypoint"; do
        rel="${f#"$SRC_PARENT"/}"
        staged_sum=""
        if [ "$APPLY" -eq 1 ]; then staged_sum="$(awk -v name="$rel" '$2 == name { print $1 }' "$STAGE_SUMS")"; fi
        if [ -n "$staged_sum" ]; then
            printf '  %s  %s\n' "$staged_sum" "$rel"
        else
            printf '  %s  %s\n' "$(sum_of "$f")" "$rel"
        fi
    done
    say "Open design risk: the dependency phase (docs/runner-install-phase.md). Send only public code until the owner decides."
    say "=================================================="
}
if [ "$APPLY" -eq 1 ]; then
    say "sudo will ask for your password once so the inspected sources can be staged before confirmation."
    sudo -v || die "sudo failed" 3
    stage_apply_sources
fi
print_plan

if [ "$APPLY" -eq 1 ]; then
    say ""
    printf 'Type the word %s to run every phase above, anything else stops: ' "$CONFIRM_WORD"
    read -r ans || ans=""
    [ "$ans" = "$CONFIRM_WORD" ] || { say "Not confirmed. Nothing was changed."; exit 4; }
    PARENT_PID=$$
    (
        i=0
        while [ "$i" -lt 240 ]; do
            sleep 45
            kill -0 "$PARENT_PID" 2>/dev/null || exit 0
            sudo -n -v 2>/dev/null || exit 0
            i=$((i + 1))
        done
    ) >/dev/null 2>&1 &
    KEEP_PID=$!
    export RA_YES=1 RA_RECORDED=1
elif [ -t 0 ]; then
    say ""
    say "Dry run: sudo may ask for your password once so read-only checks can run."
    sudo -v 2>/dev/null || say "(no sudo credential: root-only reads inside the dry runs show as unavailable)"
fi

ST_NAME=() ST_STAT=() ST_NOTE=()
rec_phase() { ST_NAME+=("$1"); ST_STAT+=("$2"); ST_NOTE+=("$3"); }
SKIPPING=0
[ -z "$RESUME" ] || SKIPPING=1
FAILED_PHASE=""

fail_report() { # NAME UNDO LOG CMD...
    local name="$1" undo="$2" log="$3"
    shift 3
    say ""
    say "################ PHASE FAILED: $name ################"
    say "command: $(fmt_cmd "$@")"
    say "last output:"
    tail -n 40 "$log" 2>/dev/null | sed 's/^/  | /' || true
    say ""
    say "Fix the cause, then resume (every phase is safe to re-run):"
    say "  bash $HERE/setup-all.sh --profile <PROFILE> --apply --recorded --resume-from $name"
    say "Undo this phase: $undo"
    FAILED_PHASE="$name"
}

# run_phase NAME UNDO_HINT SUMMARY CMD...
run_phase() {
    local name="$1" undo="$2" summary="$3" log rc
    shift 3
    log="$LOGDIR/$name.log"
    if [ "$SKIPPING" -eq 1 ]; then
        if [ "$name" = "$RESUME" ]; then SKIPPING=0; else
            say "PHASE $name: skipped (resuming from $RESUME)"
            rec_phase "$name" SKIPPED "resume"
            return 0
        fi
    fi
    say ""
    say "================ PHASE $name ================"
    say "command: $(fmt_cmd "$@")"
    set +e
    "$@" 2>&1 | tee -a "$log"
    rc="${PIPESTATUS[0]}"
    set -e
    if [ "$APPLY" -eq 1 ]; then
        if [ "$rc" -eq 0 ]; then
            rec_phase "$name" DONE "$summary"
        else
            rec_phase "$name" FAILED "exit $rc"
            fail_report "$name" "$undo" "$log" "$@"
            return 1
        fi
    else
        case "$rc" in
        0) rec_phase "$name" PLANNED "$summary" ;;
        3) say "(plan detail for this phase needs the earlier phases applied or a different session; the summary above is the plan)"
            rec_phase "$name" PLANNED "$summary (detail after earlier phases)" ;;
        *) rec_phase "$name" "PLAN-ERROR" "exit $rc"; FAILED_PHASE="$name"; return 1 ;;
        esac
    fi
    return 0
}

APPLY_ARG=()
VERIFY_ARG=()
# A dry run installs nothing, and 04 stages verified copies with sudo when it is given --verify-sums, so only a
# real run binds the install to the recorded hashes.
if [ "$APPLY" -eq 1 ]; then APPLY_ARG=(--apply); VERIFY_ARG=(--verify-sums "$PAYLOAD_SUMS"); fi
PROF_ARG=(--profile "$PROFILE_FILE")

run_sequence() {
    local uid i
    local boot runner_cmd packages_cmd tools_cmd awake egress_cmd claude_cmd firewall_cmd
    if [ "$APPLY" -eq 1 ]; then
        boot=(run_staged laptop/00-bootstrap.sh "${PROF_ARG[@]}")
        runner_cmd=(run_staged laptop/02-user-and-key.sh)
        packages_cmd=(run_staged laptop/03-packages.sh)
        tools_cmd=(run_staged laptop/04-install-runner-tools.sh --src @STAGE@)
        awake=(run_staged laptop/09-keep-awake.sh "${PROF_ARG[@]}")
        egress_cmd=(run_staged laptop/07-egress-filter.sh)
        claude_cmd=(run_staged laptop/10-claude-readonly-account.sh)
        firewall_cmd=(run_staged laptop/06-firewall.sh)
    else
        boot=(bash "$HERE/00-bootstrap.sh" "${PROF_ARG[@]}")
        runner_cmd=(bash "$HERE/02-user-and-key.sh")
        packages_cmd=(bash "$HERE/03-packages.sh")
        tools_cmd=(bash "$HERE/04-install-runner-tools.sh")
        awake=(bash "$HERE/09-keep-awake.sh" "${PROF_ARG[@]}")
        egress_cmd=(bash "$HERE/07-egress-filter.sh")
        claude_cmd=(bash "$HERE/10-claude-readonly-account.sh")
        firewall_cmd=(bash "$HERE/06-firewall.sh")
    fi
    if [ "$SKIP_UPGRADE" -eq 1 ]; then boot+=(--skip-upgrade); fi
    run_phase bootstrap "bash $HERE/99-uninstall.sh --undo-bootstrap --apply  (removes the sshd hardening and update origin; packages and hostname stay)" \
        "base system, sshd baseline, ufw" "${boot[@]}" "${APPLY_ARG[@]}" || return 1

    run_phase runner-user "bash $HERE/99-uninstall.sh --apply" "runner account, key, sshd block" \
        "${runner_cmd[@]}" "${PROF_ARG[@]}" "${APPLY_ARG[@]}" || return 1

    run_phase packages "sudo apt-get remove -y podman uidmap passt   (99-uninstall.sh --remove-packages does it with simulations)" \
        "podman, uidmap, helper, nftables" \
        "${packages_cmd[@]}" "${PROF_ARG[@]}" --with-nftables "${APPLY_ARG[@]}" || return 1

    run_phase tools "bash $HERE/99-uninstall.sh --apply" "root-owned entrypoint and sweep, sweep timer, build files, pins" \
        "${tools_cmd[@]}" "${PROF_ARG[@]}" "${VERIFY_ARG[@]}" "${APPLY_ARG[@]}" || return 1

    local stage=/srv/ra-runner/build/laptop
    # Dry run: the runner account and the staged build files may not exist yet, so the build step only prints what it would do.
    local imgcmd=(printf '%s\n' "(dry-run) would run 05-build-image.sh as the runner account with the staged pins; it refuses to run unless every pin is set")
    if [ "$APPLY" -eq 1 ]; then
        uid="$(id -u "$RA_USER")"
        imgcmd=(run_staged_as "$RA_USER" laptop/05-build-image.sh --pins "$stage/ra-pins.env" --user "$RA_USER" --apply)
        if [ "$SKIPPING" -eq 0 ] || [ "$RESUME" = image ]; then
            for i in $(seq 1 30); do [ -d "/run/user/$uid" ] && break; sleep 1; done
            [ -d "/run/user/$uid" ] || { say "ERROR: /run/user/$uid is not there: linger did not start the runner's user manager."; rec_phase image FAILED "no runtime dir"; FAILED_PHASE=image; return 1; }
        fi
    fi
    run_phase image "(cd / && sudo -u $RA_USER -H env XDG_RUNTIME_DIR=/run/user/<UID> podman rmi $IMAGE_TAG)" \
        "image $IMAGE_TAG built from pinned inputs, smoke check passed, record written" "${imgcmd[@]}" || return 1

    run_phase keep-awake "bash $HERE/99-uninstall.sh --undo-keep-awake --apply" "lid-closed keep-awake, Wi-Fi power save off" \
        "${awake[@]}" "${APPLY_ARG[@]}" || return 1

    run_phase egress "sudo systemctl disable --now ra-runner-egress.service ; sudo nft delete table inet ra_runner  (99-uninstall.sh does both)" \
        "egress filter loaded and enabled at boot" \
        "${egress_cmd[@]}" "${PROF_ARG[@]}" "${APPLY_ARG[@]}" || return 1

    if [ "$USE_CLAUDE" -eq 1 ]; then
        run_phase claude-ro "bash $HERE/99-uninstall.sh --undo-claude-ro --apply" "read-only diagnostics account, key, wrapper, sudoers" \
            "${claude_cmd[@]}" "${PROF_ARG[@]}" "${APPLY_ARG[@]}" || return 1
    else
        rec_phase claude-ro SKIPPED "--no-claude-ro"
    fi

    run_phase firewall "sudo ufw delete allow from <CONNECTOR> to any port 22 proto tcp  (and sudo ufw allow in 22/tcp if you need ssh from elsewhere)" \
        "ssh allowed from the connector only" \
        "${firewall_cmd[@]}" "${PROF_ARG[@]}" "${APPLY_ARG[@]}" || return 1
    return 0
}

rc_seq=0
run_sequence || rc_seq=1

say ""
say "================ STATUS ================"
for i in "${!ST_NAME[@]}"; do printf '  %-12s %-10s %s\n' "${ST_NAME[$i]}" "${ST_STAT[$i]}" "${ST_NOTE[$i]}"; done
say "========================================"

if [ "$APPLY" -ne 1 ]; then
    say ""
    if [ "$rc_seq" -ne 0 ]; then
        say "The dry run hit a problem in phase $FAILED_PHASE (see above). Nothing was changed."
        exit 1
    fi
    say "This was a DRY RUN: nothing was changed. If the plan is right, run it for real with --apply --recorded."
    exit 0
fi
if [ "$rc_seq" -ne 0 ]; then
    say ""
    say "Stopped at phase $FAILED_PHASE. Nothing after it ran. See the resume and undo lines above."
    exit 1
fi

MANUAL_LINES="$(cat "$LOGDIR"/*.log 2>/dev/null | sed -n 's/^MANUAL-STEP: //p' | sort -u || true)"
say ""
say "----- BEGIN PASTE-BACK (no hostnames, addresses or key material inside) -----"
for i in "${!ST_NAME[@]}"; do printf '  %-12s %-10s %s\n' "${ST_NAME[$i]}" "${ST_STAT[$i]}" "${ST_NOTE[$i]}"; done
say ""
say "01-readonly-checks (non-interactive):"
run_staged laptop/01-readonly-checks.sh "${PROF_ARG[@]}" --non-interactive 2>&1 | sed -n '/BEGIN PASTE-BACK/,/END PASTE-BACK/p' | sed '1d;$d' || true
if [ -n "$MANUAL_LINES" ]; then
    say ""
    say "manual steps pending (WARN, not failures):"
    printf '%s\n' "$MANUAL_LINES" | sed 's/^/  - /'
fi
say "----- END PASTE-BACK -----"
say ""
if [ -f /var/run/reboot-required ]; then
    say "REBOOT NEEDED: the upgrade asks for one. It was NOT done. With full-disk encryption the laptop stays offline until you type the passphrase at it."
else
    say "No reboot is required."
fi
say ""
say "The laptop's ssh host key fingerprint (public; compare it on the main machine the first time you connect):"
ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub 2>/dev/null | awk '{print "  " $2}' || true
say "Next: 08-selftest-notes.sh prints the main-machine steps."
exit 0
