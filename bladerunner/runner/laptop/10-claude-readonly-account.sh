#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# 10-claude-readonly-account: a READ-ONLY diagnostics account for the agent, with its own key.
#
# WHAT THIS ACCOUNT CAN DO: read diagnostics. It can run exactly seven allowlisted subcommands with
# no arguments (checks, status, ssh-sources, ufw, nft, journal-ra, ping) through a root-owned forced
# command. It cannot change anything: no shell, no tty, no forwarding, no file transfer, no arbitrary
# command, no sudo beyond four exact read-only command lines.
# WHAT IT STILL EXPOSES: the output of those commands: the firewall rules (ufw, nft), the runner
# units' journal lines, the last five ssh "Accepted" lines (these show the source address of recent
# logins, the connector's address), disk, memory and policy state. Nobody should paste that output
# outside the private work session.
#
# usage: 10-claude-readonly-account.sh [--profile FILE] [--key-file PUBKEY_FILE] [--from ADDRESS]
#                                      [--user NAME] [--runner-user NAME] [--apply]
#   --key-file  one public key line. Default: RA_CLAUDE_RO_KEY_FILE from the profile, in the profile's
#               own folder. A private key is refused.
#   --from      the address (or CIDR) the key may connect from; becomes from="...". Default: the single
#               RA_CONNECTOR_ADDRS entry. Same meaning as step 02.
#   --user      the diagnostics account name (default RA_CLAUDE_RO_USER); must not be the runner account
#
# Design choices:
#   - No extra groups. The systemd-journal group would let the account read the WHOLE journal; the
#     exact sudoers lines below reach only the needed unit logs instead.
#   - The account keeps a real login shell (/bin/bash) because sshd runs the forced command through it;
#     interactive use is blocked by PermitTTY no, restrict, and the forced command ignoring the client.
#   - 01-readonly-checks runs AS the account (not root) with --non-interactive.
#
# Fact status:
#   VERIFIED  sshd(8) and sshd_config(5): restrict, from=, command=; ForceCommand exposes the client's
#             command in SSH_ORIGINAL_COMMAND; the Match keywords used below are in the Match list.
#             PermitUserEnvironment is NOT in the Match list, so it is not set here.
#   VERIFIED  sudoers(5): arguments in a command spec must match the command line, wildcards exist only
#             if written (none are used), NOEXEC blocks further commands for a dynamically linked
#             executable, include-directory file names with a dot or ending in ~ are skipped.
#   INFERRED  sudoers file mode 0440 root:root; `visudo -cf FILE` checks one file without installing it.
#   INFERRED  NOEXEC is left OFF for ufw (a Python program that runs iptables as children); ON for nft and journalctl.
#   VERIFIED  sshd_config(5): a keyword inside a matching Match block OVERRIDES the same keyword in the
#             global section, so the Match AllowUsers below replaces the global AllowUsers from 00 for this
#             account only; the script reads the live result with sshd -T -C and fails loudly if the
#             account is not allowed.
#   INFERRED  absolute paths /usr/sbin/ufw, /usr/sbin/nft, /usr/bin/journalctl; the script refuses if missing.
#
# The key itself is never printed or logged: only its type and fingerprint.

set -Eeuo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"

RUNNER_USER=""
KEYFILE="" FROM=""
usage() { echo "usage: $0 [--profile FILE] [--key-file PUBKEY_FILE] [--from ADDRESS] [--user NAME] [--runner-user NAME] [--apply]"; }
while [ $# -gt 0 ]; do
    case "$1" in
    --apply) APPLY=1; shift ;;
    --profile) need_value "$1" $#; PROFILE_FILE="$2"; shift 2 ;;
    --key-file) need_value "$1" $#; KEYFILE="$2"; shift 2 ;;
    --from) need_value "$1" $#; FROM="$2"; shift 2 ;;
    --user) need_value "$1" $#; set_user "$2"; shift 2 ;;
    --runner-user) need_value "$1" $#; valid_account "$2" || die "bad account name" 2; RUNNER_USER="$2"; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" 2 ;;
    esac
done
load_profile
# here RA_USER is the diagnostics account (lib.sh calls the active account RA_USER)
[ -n "$RA_USER" ] || RA_USER="$(prof RA_CLAUDE_RO_USER)"
[ -n "$RA_USER" ] || die "no diagnostics account: pass --user NAME or set RA_CLAUDE_RO_USER in the profile" 2
valid_account "$RA_USER" || die "bad account name" 2
[ -n "$RUNNER_USER" ] || RUNNER_USER="$(prof RA_RUNNER_USER)"
[ -n "$RUNNER_USER" ] || die "no runner account to compare with: pass --runner-user or set RA_RUNNER_USER" 2
[ "$RA_USER" != "$RUNNER_USER" ] || die "the diagnostics account must not be the runner account" 2
if [ -z "$KEYFILE" ]; then
    kn="$(prof RA_CLAUDE_RO_KEY_FILE)"
    [ -n "$kn" ] || die "no key file: pass --key-file or set RA_CLAUDE_RO_KEY_FILE in the profile" 2
    valid_pubkey_name "$kn" || die "RA_CLAUDE_RO_KEY_FILE must be a plain file name ending .pub" 2
    [ -n "$PROFILE_FILE" ] || die "RA_CLAUDE_RO_KEY_FILE needs a profile file to find its folder" 2
    KEYFILE="$(dirname -- "$PROFILE_FILE")/$kn"
fi
if [ -z "$FROM" ]; then
    mapfile -t _c < <(prof_list RA_CONNECTOR_ADDRS)
    [ "${#_c[@]}" -eq 1 ] || die "pass --from, or list exactly one RA_CONNECTOR_ADDRS entry in the profile (found ${#_c[@]})" 2
    FROM="${_c[0]}"
fi
valid_addr "$FROM" || die "--from is not an address or CIDR shape" 2
[ -f "$KEYFILE" ] && [ -r "$KEYFILE" ] || die "key file not readable" 2

SRC_ENTRY="$HERE/ra-claude-ro-entrypoint"
SRC_CHECKS="$HERE/01-readonly-checks.sh"
SRC_LIB="$HERE/lib.sh"
for f in "$SRC_ENTRY" "$SRC_CHECKS" "$SRC_LIB"; do
    [ -f "$f" ] || die "missing file next to this script: $f" 2
done

banner "10 read-only diagnostics account" \
    "creates the diagnostics account (no password, no extra groups, no home); writes /etc/ssh/ra-claude-ro/authorized_keys, /etc/ssh/sshd_config.d/61-ra-claude-ro.conf, /etc/sudoers.d/61-ra-claude-ro, and root-owned files under /usr/local/lib/ra-runner; reloads sshd. The account can read diagnostics only" \
    "99-uninstall.sh --undo-claude-ro, or the hints printed at the end" \
    "your admin user (sudo for each change)"
require_admin
init_tmp
bash -n "$SRC_ENTRY" || die "bash -n failed on the wrapper" 3
bash -n "$SRC_CHECKS" || die "bash -n failed on 01-readonly-checks.sh" 3

check_pubkey "$KEYFILE" ra-claude-ro-key
say "Key accepted: type $KTYPE, fingerprint $FP (the key itself is not shown)."

LIBDIR=/usr/local/lib/ra-runner
MARKER_DIR=/var/lib/ra-runner-setup
CHKDIR="$LIBDIR/claude-ro"
ENTRY="$LIBDIR/ra-claude-ro-entrypoint"
AKDIR=/etc/ssh/ra-claude-ro
AKFILE="$AKDIR/authorized_keys"
DROPIN=/etc/ssh/sshd_config.d/61-ra-claude-ro.conf
SUDOERS=/etc/sudoers.d/61-ra-claude-ro
SSH_CHANGED=0

for p in /usr/sbin/ufw /usr/sbin/nft /usr/bin/journalctl /usr/sbin/visudo /usr/bin/sudo; do
    [ -x "$p" ] || die "expected $p but it is missing; this script writes exact paths into sudoers (install the tool or stop)" 3
done

if ! getent passwd "$RA_USER" >/dev/null; then
    run_change "create the diagnostics account (no password, no gecos, no home directory)" \
        sudo adduser --disabled-password --gecos "" --shell /bin/bash --home /nonexistent --no-create-home -- "$RA_USER"
    if [ "$LAST" = done ]; then
        write_account_marker claude "$RA_USER" "$MARKER_DIR"
        add_undo "sudo rm -f $MARKER_DIR/claude-account"
    fi
fi
fix_extra_groups "$RA_USER"
add_undo "sudo deluser $RA_USER   (or: 99-uninstall.sh --undo-claude-ro, which removes everything below too)"

ensure_dir "root-owned tool directory" "$LIBDIR" root root 0755
install_one() { # DESC SRC DEST MODE
    if [ -f "$3" ] && [ ! -L "$3" ] && cmp -s -- "$2" "$3" && meta_matches "$3" root root "$4"; then
        already_ok "$1 ($3)"
        return 0
    fi
    file_provenance_begin "$3"
    run_change "$1" sudo install --backup=numbered -o root -g root -m "$4" -- "$2" "$3"
    file_provenance_finish "$3"
}
install_one "install the read-only forced-command wrapper (root-owned, 0755)" "$SRC_ENTRY" "$ENTRY" 0755
ensure_dir "root-owned directory for the checks copy" "$CHKDIR" root root 0755
install_one "install the checks script copy the wrapper runs (root-owned, 0755)" "$SRC_CHECKS" "$CHKDIR/01-readonly-checks.sh" 0755
install_one "install its helper library (root-owned, 0644)" "$SRC_LIB" "$CHKDIR/lib.sh" 0644
add_undo "sudo rm -f $ENTRY $CHKDIR/01-readonly-checks.sh $CHKDIR/lib.sh && sudo rmdir $CHKDIR"

ensure_dir "root-owned key directory" "$AKDIR" root root 0755
KEYLINE="restrict,from=\"$FROM\",command=\"$ENTRY\" $KTYPE $KB64 ra-claude-ro-key"
WF_DISPLAY="restrict,from=\"$FROM\",command=\"$ENTRY\" $KTYPE <key redacted, fingerprint $FP> ra-claude-ro-key" \
    write_file "install the restricted authorized key" "$AKFILE" root root 0644 <<<"$KEYLINE"
[ "$LAST" != done ] || SSH_CHANGED=1
unset KEYLINE
add_undo "sudo rm -f $AKFILE && sudo rmdir $AKDIR"

cat >"$RA_TMPDIR/sudoers" <<EOF
# Managed by 10-claude-readonly-account.sh. Read-only diagnostics.
# Exact command lines, no wildcards. Do not edit by hand; remove with
# 99-uninstall.sh --undo-claude-ro.
$RA_USER ALL=(root) NOPASSWD: /usr/sbin/ufw status numbered
$RA_USER ALL=(root) NOPASSWD: NOEXEC: /usr/sbin/nft list table inet ra_runner
$RA_USER ALL=(root) NOPASSWD: NOEXEC: /usr/bin/journalctl -u ssh -g Accepted --no-pager -o cat -n 5
$RA_USER ALL=(root) NOPASSWD: NOEXEC: /usr/bin/journalctl -u ra-runner-sweep.service -u ra-runner-egress.service -n 100 --no-pager -o short-iso
EOF
chmod 0440 "$RA_TMPDIR/sudoers"
if ! sudo /usr/sbin/visudo -cf "$RA_TMPDIR/sudoers" >"$RA_TMPDIR/visudo.out" 2>&1; then
    sed 's/^/  visudo: /' "$RA_TMPDIR/visudo.out" >&2
    die "visudo rejected the sudoers content; nothing was installed" 1
fi
say "visudo -cf: the sudoers content parses (checked before install)."
say "Lines to be allowed as root for the diagnostics account (each is one full command line, no wildcards):"
sed -n 's/^'"$RA_USER"' ALL=(root) NOPASSWD: /  /p' "$RA_TMPDIR/sudoers"
write_file "sudoers file (mode 0440)" "$SUDOERS" root root 0440 <"$RA_TMPDIR/sudoers"
if [ "$LAST" = done ]; then
    if ! sudo /usr/sbin/visudo -c >/dev/null 2>&1; then
        err "visudo -c on the live configuration failed after the install. Removing $SUDOERS now."
        sudo rm -f -- "$SUDOERS"
        record FAILED "visudo -c failed after installing $SUDOERS; file removed"
        finish
    fi
    say "visudo -c: live sudoers configuration OK"
fi
add_undo "sudo rm -f $SUDOERS && sudo visudo -c"

write_file "sshd Match block for the diagnostics account" "$DROPIN" root root 0644 <<EOF
Match User $RA_USER
    AllowUsers $RA_USER
    AuthorizedKeysFile $AKFILE
    AuthorizedKeysCommand none
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    PermitTTY no
    DisableForwarding yes
    AllowTcpForwarding no
    AllowAgentForwarding no
    X11Forwarding no
    PermitTunnel no
    GatewayPorts no
    PermitUserRC no
    MaxSessions 2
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

if [ "$SSH_CHANGED" -eq 1 ]; then
    say ""
    say "Keep THIS session open. After the reload, test from the main machine."
    run_change "reload sshd so the Match block and key file take effect" sudo systemctl reload ssh
elif [ "$APPLY" -ne 1 ] && { [ ! -f "$DROPIN" ] || [ ! -f "$AKFILE" ]; }; then
    say "(dry-run) sshd would be reloaded after the files above are written."
fi

if [ -f "$DROPIN" ]; then
    say ""
    say "Effective sshd settings for the diagnostics account from the allowed source (read-only):"
    eff="$(sudo sshd -T -C "user=$RA_USER,host=x,addr=${FROM%%/*}" 2>/dev/null || true)"
    printf '%s\n' "$eff" | grep -Ei '^(authorizedkeysfile|forcecommand|permittty|disableforwarding|allowtcpforwarding|passwordauthentication|maxsessions) ' || true
    if grep -Eqi "^forcecommand $ENTRY\$" <<<"$eff" && grep -Eqi "^authorizedkeysfile $AKFILE\$" <<<"$eff"; then
        record OK "sshd effective config shows ForceCommand and AuthorizedKeysFile for the diagnostics account"
    else
        record FAILED "sshd effective config does not show the expected ForceCommand and AuthorizedKeysFile"
    fi
    if grep -Eqi '^allowusers ' <<<"$eff"; then
        au_set="$(awk 'tolower($1)=="allowusers" {for (i = 2; i <= NF; i++) print $i}' <<<"$eff" | sort -u | tr '\n' ' ')"
        if [[ " $au_set" == *" $RA_USER "* ]]; then
            record OK "sshd AllowUsers (per-user view) includes the diagnostics account"
        else
            err "sshd AllowUsers does not include the diagnostics account (a Match block overrides the global AllowUsers from step 00 for its account, so the Match block written by this script was not applied: check that $DROPIN is read and that no earlier Match block sets AllowUsers for this account), then: sudo sshd -t && sudo systemctl reload ssh"
            record FAILED "sshd AllowUsers does not include the diagnostics account"
        fi
    fi
fi
if [ -f "$SUDOERS" ] && getent passwd "$RA_USER" >/dev/null; then
    say ""
    say "sudo rights of the diagnostics account (read-only, sudo -l -U):"
    sudo -l -U "$RA_USER" 2>/dev/null | sed -n '/may run/,$p' | sed 's/^/  /' || true
fi

say ""
say "Next: on the main machine add an ssh alias for this account and run its ping subcommand."
say "If the connection is refused after a wrong --from: console, edit $AKFILE, fix from=\"...\", sudo systemctl reload ssh."
finish
