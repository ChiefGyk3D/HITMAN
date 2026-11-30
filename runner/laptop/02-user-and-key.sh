#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# 02-user-and-key: create the unprivileged runner account, its job base directory,
# install the restricted authorized key, add the sshd Match block.
#
# usage: 02-user-and-key.sh [--profile FILE] [--key-file PUBKEY_FILE] [--from ADDRESS] [--user NAME] [--apply]
#   --key-file  a file holding exactly one public key line. Default: the file named by
#               RA_RUNNER_KEY_FILE in the profile, looked up in the profile file's own folder.
#   --from      the address (or CIDR) the key may connect from; becomes from="...". Default:
#               RA_CONNECTOR_ADDRS (one address or CIDR only). With a connector in between this is the
#               CONNECTOR's address, NOT the main machine's own address. A wrong value locks
#               the runner key out; recovery is at the laptop console (edit the key file).
#
# Fact status:
#   VERIFIED  sshd(8) AUTHORIZED_KEYS FILE FORMAT: `restrict` disables port, agent and X11
#             forwarding, PTY and ~/.ssh/rc; from="pattern-list" accepts addresses and CIDR;
#             command= runs on every auth and ignores the client's command.
#   VERIFIED  sshd_config(5): the Match keywords below are allowed in Match; drop-ins in
#             sshd_config.d are read before the main file.
#   INFERRED  adduser (Debian) with --disabled-password puts the account in only its own
#             group and allocates subuid and subgid ranges; the script checks both after.
#   INFERRED  linger state is the file /var/lib/systemd/linger/<user>.
#
# The key itself is never printed or logged: only its type and fingerprint.

set -Eeuo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"

KEYFILE="" FROM=""
usage() { echo "usage: $0 [--profile FILE] [--key-file PUBKEY_FILE] [--from ADDRESS] [--user NAME] [--apply]"; }
while [ $# -gt 0 ]; do
    case "$1" in
    --apply) APPLY=1; shift ;;
    --profile) need_value "$1" $#; PROFILE_FILE="$2"; shift 2 ;;
    --key-file) need_value "$1" $#; KEYFILE="$2"; shift 2 ;;
    --from) need_value "$1" $#; FROM="$2"; shift 2 ;;
    --user) need_value "$1" $#; set_user "$2"; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" 2 ;;
    esac
done
load_profile
resolve_user
if [ -z "$KEYFILE" ]; then
    kn="$(prof RA_RUNNER_KEY_FILE)"
    [ -n "$kn" ] || die "no key file: pass --key-file or set RA_RUNNER_KEY_FILE in the profile" 2
    valid_pubkey_name "$kn" || die "RA_RUNNER_KEY_FILE must be a plain file name ending .pub" 2
    [ -n "$PROFILE_FILE" ] || die "RA_RUNNER_KEY_FILE needs a profile file to find its folder" 2
    KEYFILE="$(dirname -- "$PROFILE_FILE")/$kn"
fi
if [ -z "$FROM" ]; then
    mapfile -t _c < <(prof_list RA_CONNECTOR_ADDRS)
    [ "${#_c[@]}" -eq 1 ] || die "pass --from, or list exactly one RA_CONNECTOR_ADDRS entry in the profile (found ${#_c[@]})" 2
    FROM="${_c[0]}"
fi
valid_addr "$FROM" || die "--from is not an address or CIDR shape" 2
[ -f "$KEYFILE" ] && [ -r "$KEYFILE" ] || die "key file not readable" 2

banner "02 user and key" \
    "creates the runner account (no password, no extra groups), enables linger, creates /srv/ra-runner and subdirs, /etc/ssh/ra-runner/authorized_keys, /etc/ssh/sshd_config.d/60-ra-runner.conf, reloads sshd" \
    "run 99-uninstall.sh, or the hints printed at the end" \
    "your admin user (sudo for each change)"
require_admin
init_tmp

check_pubkey "$KEYFILE" ra-runner-key
say "Key accepted: type $KTYPE, fingerprint $FP (the key itself is not shown)."
say "Compare that fingerprint with: ssh-keygen -lf <your .pub file> on the main machine."

ENTRY=/usr/local/lib/ra-runner/ra-runner-entrypoint
AKDIR=/etc/ssh/ra-runner
AKFILE="$AKDIR/authorized_keys"
DROPIN=/etc/ssh/sshd_config.d/60-ra-runner.conf
BASE=/srv/ra-runner
MARKER_DIR=/var/lib/ra-runner-setup
SSH_CHANGED=0

# ---- 1. the account ---------------------------------------------------------
if ! getent passwd "$RA_USER" >/dev/null; then
    run_change "create the runner account (no password, no gecos)" \
        sudo adduser --disabled-password --gecos "" -- "$RA_USER"
    add_undo "sudo deluser --remove-home $RA_USER   (after 99-uninstall steps for its files)"
    if [ "$LAST" = done ]; then
        write_account_marker runner "$RA_USER" "$MARKER_DIR"
        add_undo "sudo rm -f $MARKER_DIR/runner-account"
    fi
fi
fix_extra_groups "$RA_USER"

# ---- 2. linger ---------------------------------------------------------------
if [ -e "/var/lib/systemd/linger/$RA_USER" ]; then
    already_ok "linger enabled for the runner"
else
    run_change "enable linger so rootless podman has a runtime directory for the forced command" \
        sudo loginctl enable-linger "$RA_USER"
    add_undo "sudo loginctl disable-linger $RA_USER"
fi

# ---- 3. subuid and subgid (check only) --------------------------------------
if getent passwd "$RA_USER" >/dev/null; then
    if grep -q "^$RA_USER:" /etc/subuid && grep -q "^$RA_USER:" /etc/subgid; then
        already_ok "subuid and subgid ranges exist for the runner"
    else
        err "no subuid/subgid range for the runner. Rootless containers need one."
        err "Not added automatically (stop for a review). Suggested, after you read it:"
        err "  sudo usermod --add-subuids 200000-265535 --add-subgids 200000-265535 $RA_USER"
        record FAILED "subuid/subgid missing for the runner"
        finish
    fi
else
    skip_step "subuid/subgid check (account does not exist yet in this dry run)"
fi

# ---- 4. base directory -------------------------------------------------------
ensure_dir "base directory" "$BASE" "$RA_USER" "$RA_USER" 0700
for sub in jobs cache locks build; do
    ensure_dir "base subdirectory $sub" "$BASE/$sub" "$RA_USER" "$RA_USER" 0700
done
add_undo "sudo rm -rf --one-file-system $BASE   (99-uninstall.sh does this with a path check)"

# ---- 5. authorized key (root-owned so the runner cannot widen it) ----------
ensure_dir "root-owned key directory" "$AKDIR" root root 0755
KEYLINE="restrict,from=\"$FROM\",command=\"$ENTRY\" $KTYPE $KB64 ra-runner-key"
WF_DISPLAY="restrict,from=\"$FROM\",command=\"$ENTRY\" $KTYPE <key redacted, fingerprint $FP> ra-runner-key" \
    write_file "install the restricted authorized key" "$AKFILE" root root 0644 <<<"$KEYLINE"
[ "$LAST" != done ] || SSH_CHANGED=1
unset KEYLINE
add_undo "sudo rm -f $AKFILE && sudo rmdir $AKDIR"

# ---- 6. sshd Match block -----------------------------------------------------
write_file "sshd Match block for the runner" "$DROPIN" root root 0644 <<EOF
Match User $RA_USER
    AuthorizedKeysFile $AKFILE
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    PermitTTY no
    AllowTcpForwarding no
    AllowAgentForwarding no
    X11Forwarding no
    PermitTunnel no
    GatewayPorts no
    PermitUserRC no
    MaxSessions 4
    ForceCommand $ENTRY
EOF
if [ "$LAST" = done ]; then
    SSH_CHANGED=1
    if ! sudo sshd -t; then
        err "sshd -t rejected the new configuration. Removing the drop-in now (automatic rollback)."
        sudo rm -f -- "$DROPIN"
        record FAILED "sshd -t failed after writing $DROPIN; file removed"
        finish
    fi
    say "sshd -t: configuration OK"
fi
add_undo "sudo rm -f $DROPIN && sudo sshd -t && sudo systemctl reload ssh"

# ---- 7. reload sshd (keeps current sessions) --------------------------------
if [ "$SSH_CHANGED" -eq 1 ]; then
    say ""
    say "Keep THIS session open. After the reload, test from a second one."
    run_change "reload sshd so the Match block and key file take effect" sudo systemctl reload ssh
elif [ "$APPLY" -ne 1 ] && { [ ! -f "$DROPIN" ] || [ ! -f "$AKFILE" ]; }; then
    say "(dry-run) sshd would be reloaded after the files above are written."
fi

# ---- 8. read back what sshd will apply --------------------------------------
if [ -f "$DROPIN" ]; then
    say ""
    say "Effective sshd settings for the runner from the allowed source (read-only):"
    eff="$(sudo sshd -T -C "user=$RA_USER,host=x,addr=${FROM%%/*}" 2>/dev/null || true)"
    printf '%s\n' "$eff" | grep -Ei '^(authorizedkeysfile|forcecommand|permittty|allowtcpforwarding|passwordauthentication|x11forwarding|maxsessions) ' || true
    if grep -Eqi "^forcecommand $ENTRY\$" <<<"$eff" && grep -Eqi "^authorizedkeysfile $AKFILE\$" <<<"$eff"; then
        record OK "sshd effective config shows ForceCommand and AuthorizedKeysFile for the runner"
    else
        record FAILED "sshd effective config does not show the expected ForceCommand and AuthorizedKeysFile (the entrypoint may not exist yet; step 04 installs it)"
    fi
fi

say ""
say "Note: ForceCommand points at $ENTRY, which step 04 installs. Until then the key cannot run anything."
finish
