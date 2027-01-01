#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# 99-uninstall: remove everything the series 02..07 created, by exact path, one confirmed change at a
# time. Dry run by default: it lists what exists and what it would remove.
#
# usage: 99-uninstall.sh [--profile FILE] [--remove-packages] [--undo-bootstrap] [--undo-keep-awake]
#                        [--undo-claude-ro [--claude-user NAME]] [--user NAME] [--apply]
#   --undo-bootstrap   also remove the step 00 sshd hardening drop-in and update origin file. It does
#                      NOT remove /etc/apt/apt.conf.d/20auto-upgrades: that file is the standard
#                      package-owned switch for the daily update timers and may predate this series
#                      (ai-hardening#13 minor note). Remove it by hand if you really want to.
#   --undo-claude-ro   also remove step 10 (sshd drop-in, key file, wrapper, checks copy, sudoers file
#                      and the account), by exact path
#   --remove-packages  also offer to remove podman, uidmap, passt, slirp4netns and nftables, one at a
#                      time, after an apt simulation (other things may use them: your call)
#
# It does not delete this script folder, your admin-home copies, or anything on the main machine.
#
# Fact status (INFERRED; not read from vendor docs this session):
#   `ufw --force delete <N>` removes rule N without a second prompt; rules are found by their fixed
#   comment and deleted highest number first. `podman system reset --force` removes the runner
#   account's images, containers and storage. `deluser --remove-home` (Debian adduser) removes the
#   account, its home and its mail spool.

set -Eeuo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"

REMOVE_PKGS=0
UNDO_BOOT=0
UNDO_AWAKE=0
UNDO_CRO=0
CRO_USER=""
usage() { echo "usage: $0 [--profile FILE] [--remove-packages] [--undo-bootstrap] [--undo-keep-awake] [--undo-claude-ro [--claude-user NAME]] [--user NAME] [--apply]"; }
while [ $# -gt 0 ]; do
    case "$1" in
    --apply) APPLY=1; shift ;;
    --profile) need_value "$1" $#; PROFILE_FILE="$2"; shift 2 ;;
    --undo-keep-awake) UNDO_AWAKE=1; shift ;;
    --remove-packages) REMOVE_PKGS=1; shift ;;
    --undo-bootstrap) UNDO_BOOT=1; shift ;;
    --undo-claude-ro) UNDO_CRO=1; shift ;;
    --claude-user) need_value "$1" $#; valid_account "$2" || die "bad account name" 2; CRO_USER="$2"; shift 2 ;;
    --user) need_value "$1" $#; set_user "$2"; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" 2 ;;
    esac
done
load_profile
resolve_user
[ -n "$CRO_USER" ] || CRO_USER="$(prof RA_CLAUDE_RO_USER)"
if [ "$UNDO_CRO" -eq 1 ] && [ -z "$CRO_USER" ]; then die "--undo-claude-ro needs --claude-user or RA_CLAUDE_RO_USER in the profile" 2; fi

BASE=/srv/ra-runner
LIBDIR=/usr/local/lib/ra-runner
UNIT_DIR=/etc/systemd/system
AKDIR=/etc/ssh/ra-runner
DROPIN=/etc/ssh/sshd_config.d/60-ra-runner.conf
NFT_FILE=/etc/nftables.d-ra-runner.nft
MARKER_DIR=/var/lib/ra-runner-setup

# Establish provenance before even previewing destructive changes. A username,
# ordinary uid, and sparse group list are not evidence that the toolkit created
# an account.
if getent passwd "$RA_USER" >/dev/null && ! account_marker_matches "$MARKER_DIR/runner-account" "$RA_USER"; then
    die "refusing: runner account lacks a matching creation marker; storage, files, and account are left alone" 3
fi
if [ "$UNDO_CRO" -eq 1 ] && getent passwd "$CRO_USER" >/dev/null &&
    ! account_marker_matches "$MARKER_DIR/claude-account" "$CRO_USER"; then
    die "refusing: diagnostics account lacks a matching creation marker; files and account are left alone" 3
fi
COMMENT='ra-runner ssh from main only'

banner "99 uninstall" \
    "REMOVES: sweep timer and service, sshd Match block and key file, egress filter boot unit, nft table, ufw rule (and ufw enable if this series did it), runner image store, linger, $BASE, $LIBDIR, /etc/ra-runner.conf, the runner account and its home" \
    "none: this is the undo. Re-run 02 to 06 to set up again" \
    "your admin user (sudo for each change)"
require_admin
init_tmp
[ "$(id -un)" != "$RA_USER" ] || die "do not run this as the runner account" 3

# rm_path DESC PATH: act only on the installer's explicit path record.
rm_path() {
    local desc="$1" path="$2" action backup
    action="$(managed_file_action "$MARKER_DIR/files.tsv" "$path")"
    case "$action" in
    remove)
        if [ -e "$path" ] || [ -L "$path" ]; then run_change "$desc" sudo rm -f -- "$path"; else already_ok "absent: $path"; fi
        ;;
    restore\|*)
        backup="${action#restore|}"
        [ -f "$backup" ] && [ ! -L "$backup" ] || die "refusing: recorded backup for $path is missing or unsafe" 3
        run_change "$desc (restore replaced file)" sudo mv -f -- "$backup" "$path"
        ;;
    leave) already_ok "untracked, left alone: $path" ;;
    *) die "refusing: malformed file provenance for $path" 3 ;;
    esac
}

rm_marker() {
    if [ -e "$2" ] || [ -L "$2" ]; then run_change "$1" sudo rm -f -- "$2"; else already_ok "absent: $2"; fi
}

# ---- 1. sweep timer and units ------------------------------------------------------
if [ -e "$UNIT_DIR/ra-runner-sweep.timer" ]; then
    run_change "stop and disable the sweep timer" sudo systemctl disable --now ra-runner-sweep.timer
else
    already_ok "sweep timer not installed"
fi
UCH=0
for u in ra-runner-sweep.service ra-runner-sweep.timer; do
    if [ -e "$UNIT_DIR/$u" ]; then
        rm_path "remove unit $u" "$UNIT_DIR/$u"
        UCH=1
    else
        already_ok "absent: $UNIT_DIR/$u"
    fi
done
if [ "$UCH" -eq 1 ]; then run_change "reload systemd" sudo systemctl daemon-reload; fi

# ---- 2. sshd Match block and key ---------------------------------------------------
SSH_TOUCHED=0
if [ -e "$DROPIN" ]; then rm_path "remove sshd Match block" "$DROPIN"; SSH_TOUCHED=1; else already_ok "absent: $DROPIN"; fi
if [ -e "$AKDIR/authorized_keys" ]; then rm_path "remove the runner key file" "$AKDIR/authorized_keys"; SSH_TOUCHED=1; else already_ok "absent: $AKDIR/authorized_keys"; fi
if [ -d "$AKDIR" ]; then run_change "remove the key directory (must be empty)" sudo rmdir -- "$AKDIR"; else already_ok "absent: $AKDIR"; fi
if [ "$SSH_TOUCHED" -eq 1 ]; then
    run_change "check sshd configuration before reload" sudo sshd -t
    run_change "reload sshd" sudo systemctl reload ssh
fi

# ---- 2b. step 00 files (only with --undo-bootstrap; the hardening is worth keeping) --------
if [ "$UNDO_BOOT" -eq 1 ]; then
    BOOT_SSH=0
    if [ -e /etc/ssh/sshd_config.d/00-ra-hardening.conf ]; then BOOT_SSH=1; fi
    rm_path "remove the sshd hardening drop-in from 00" /etc/ssh/sshd_config.d/00-ra-hardening.conf
    rm_path "remove the unattended-upgrades origin file from 00" /etc/apt/apt.conf.d/52ra-unattended
    if [ "$BOOT_SSH" -eq 1 ]; then
        run_change "check sshd configuration before reload" sudo sshd -t
        run_change "reload sshd" sudo systemctl reload-or-restart ssh
    fi
    say "Kept on purpose: the daily update timers file in apt.conf.d (package-owned switch, may predate this series)."
    say "Not undone: the hostname and the /etc/hosts line (backup: /etc/hosts.ra-bak), upgraded packages."
fi

# ---- 2c. step 09 files (only with --undo-keep-awake) ----
if [ "$UNDO_AWAKE" -eq 1 ]; then
    rm_path "remove the logind keep-awake drop-in from 09" /etc/systemd/logind.conf.d/60-ra-keep-awake.conf
    rm_path "remove the Wi-Fi power-save drop-in from 09" /etc/NetworkManager/conf.d/zz-ra-wifi-powersave.conf
    rm_path "remove the first-version Wi-Fi power-save drop-in name from 09" /etc/NetworkManager/conf.d/60-ra-wifi-powersave.conf
    rm_path "remove the charge-limit tmpfiles line from 09" /etc/tmpfiles.d/ra-battery-threshold.conf
    for t in sleep.target suspend.target hibernate.target hybrid-sleep.target; do
        if [ "$(systemctl is-enabled "$t" 2>/dev/null || true)" = masked ]; then
            run_change "unmask $t" sudo systemctl unmask "$t"
        else
            already_ok "$t is not masked"
        fi
    done
    run_change "ask logind to re-read its configuration" sudo systemctl kill -s HUP systemd-logind.service
    say "Not undone: Wi-Fi profile changes (autoconnect, permissions) and any charge limit already written to the battery (reboot clears it)."
fi

# ---- 2d. step 10 files (only with --undo-claude-ro) ----------
if [ "$UNDO_CRO" -eq 1 ]; then
    [ "$CRO_USER" != "$RA_USER" ] || die "--claude-user must differ from the runner account" 2
    CRO_AKDIR=/etc/ssh/ra-claude-ro
    CRO_CHK="$LIBDIR/claude-ro"
    CRO_SSH=0
    for f in /etc/ssh/sshd_config.d/61-ra-claude-ro.conf "$CRO_AKDIR/authorized_keys"; do
        if [ -e "$f" ]; then rm_path "remove $f (read-only diagnostics account)" "$f"; CRO_SSH=1; else already_ok "absent: $f"; fi
    done
    if [ -d "$CRO_AKDIR" ]; then run_change "remove the diagnostics key directory (must be empty)" sudo rmdir -- "$CRO_AKDIR"; else already_ok "absent: $CRO_AKDIR"; fi
    if [ "$CRO_SSH" -eq 1 ]; then
        run_change "check sshd configuration before reload" sudo sshd -t
        run_change "reload sshd" sudo systemctl reload ssh
    fi
    rm_path "remove the sudoers file for the diagnostics account" /etc/sudoers.d/61-ra-claude-ro
    run_change "check the live sudoers configuration" sudo /usr/sbin/visudo -c
    rm_path "remove the diagnostics wrapper" "$LIBDIR/ra-claude-ro-entrypoint"
    rm_path "remove the checks copy" "$CRO_CHK/01-readonly-checks.sh"
    rm_path "remove the checks helper library" "$CRO_CHK/lib.sh"
    if [ -d "$CRO_CHK" ]; then run_change "remove the checks directory (must be empty)" sudo rmdir -- "$CRO_CHK"; else already_ok "absent: $CRO_CHK"; fi
    if getent passwd "$CRO_USER" >/dev/null; then
        CUID="$(id -u "$CRO_USER")"
        [ "$CUID" -ge 1000 ] || die "refusing: the diagnostics account has uid $CUID (under 1000); this does not look like the account step 10 made" 3
        case "$(extra_groups "$CRO_USER")" in "" | users) ;; *) die "refusing: the diagnostics account has extra groups; this does not look like the account step 10 made" 3 ;; esac
        run_change "end the diagnostics account's user sessions" sudo loginctl terminate-user "$CRO_USER"
        run_change "delete the diagnostics account" sudo deluser "$CRO_USER"
        if [ "$LAST" = done ]; then rm_marker "remove diagnostics account creation marker" "$MARKER_DIR/claude-account"; fi
    else
        already_ok "the diagnostics account does not exist"
    fi
fi

# ---- 3. nftables -----------------------------------------------------------------------
EGRESS_UNIT="$UNIT_DIR/ra-runner-egress.service"
if [ -e "$EGRESS_UNIT" ]; then
    run_change "stop and disable the egress filter boot unit" sudo systemctl disable --now ra-runner-egress.service
    rm_path "remove the egress filter boot unit" "$EGRESS_UNIT"
    run_change "reload systemd" sudo systemctl daemon-reload
else
    already_ok "egress filter boot unit not installed"
fi
if command -v nft >/dev/null 2>&1 && sudo nft list table inet ra_runner >/dev/null 2>&1; then
    run_change "delete the nft table inet ra_runner" sudo nft delete table inet ra_runner
else
    already_ok "nft table inet ra_runner not loaded"
fi
rm_path "remove the nft rule file" "$NFT_FILE"

# ---- 4. ufw ------------------------------------------------------------------------------
if command -v ufw >/dev/null 2>&1; then
    ufw_numbered="$(sudo ufw status numbered 2>/dev/null || true)"
    mapfile -t NUMS < <(sed -n -e "s/^\[ *\([0-9]\{1,4\}\)\].*# *$COMMENT.*/\1/p" -e "s/^\[ *\([0-9]\{1,4\}\)\].*# *ra-bootstrap ssh.*/\1/p" <<<"$ufw_numbered" | sort -rn)
    if [ "${#NUMS[@]}" -eq 0 ]; then
        already_ok "no ufw rule with the comment '$COMMENT'"
    else
        for n in "${NUMS[@]}"; do
            say "ufw rule $n: $(grep -E "^\[ *$n\]" <<<"$ufw_numbered")"
            run_change "delete ufw rule number $n (highest first, so numbers stay valid)" sudo ufw --force delete "$n"
        done
    fi
    if [ -e "$MARKER_DIR/ufw-enabled-by-series" ]; then
        say "This series enabled ufw (marker present). Disabling it returns the laptop to its earlier open state."
        run_change "disable ufw (it was enabled by this series)" sudo ufw disable
        if [ "$LAST" = done ]; then rm_marker "remove marker" "$MARKER_DIR/ufw-enabled-by-series"; fi
    else
        already_ok "ufw was not enabled by this series; its enabled state is left alone"
    fi
fi
if [ -d "$MARKER_DIR" ]; then
    if [ -z "$(find "$MARKER_DIR" -mindepth 1 -maxdepth 1 -print -quit)" ]; then
        run_change "remove the empty marker directory" sudo rmdir -- "$MARKER_DIR"
    else
        say "NOTE: $MARKER_DIR still holds files; left in place."
    fi
fi

# ---- 5. the runner's images and the account ---------------------------------------------
if getent passwd "$RA_USER" >/dev/null; then
    RUID="$(id -u "$RA_USER")"
    [ "$RUID" -ge 1000 ] || die "refusing: the runner account has uid $RUID (under 1000); this does not look like the account step 02 made" 3
    case "$(extra_groups "$RA_USER")" in "" | users) ;; *) die "refusing: the runner account has extra groups; this does not look like the account step 02 made" 3 ;; esac
    if command -v podman >/dev/null 2>&1 && [ -d "/run/user/$RUID" ]; then
        run_change "reset the runner's rootless podman store (all its images, containers and volumes)" \
            bash -c 'cd / && exec "$@"' ra-cwd sudo -u "$RA_USER" -H env "XDG_RUNTIME_DIR=/run/user/$RUID" podman system reset --force
    else
        skip_step "podman reset (podman or the runtime directory is absent)"
    fi
    run_change "disable linger" sudo loginctl disable-linger "$RA_USER"
    run_change "end the runner's user sessions" sudo loginctl terminate-user "$RA_USER"
else
    already_ok "the runner account does not exist"
fi

# ---- 6. directories and config -------------------------------------------------------------
if [ -e "$BASE" ] || [ -L "$BASE" ]; then
    if [ -d "$BASE" ] && [ ! -L "$BASE" ] && [ "$(realpath -e -- "$BASE")" = "$BASE" ]; then
        run_change "remove the base directory (exact path, one filesystem only)" sudo rm -rf --one-file-system -- "$BASE"
    else
        err "$BASE is not a plain directory that resolves to itself; refusing to delete it. Look at it by hand."
        record FAILED "$BASE is not a plain directory"
        finish
    fi
else
    already_ok "absent: $BASE"
fi
if [ -d "$LIBDIR" ] && [ ! -L "$LIBDIR" ] && [ "$(realpath -e -- "$LIBDIR")" = "$LIBDIR" ]; then
    rm_path "remove entrypoint script" "$LIBDIR/ra-runner-entrypoint"
    rm_path "remove sweep script" "$LIBDIR/ra-runner-sweep"
    rm_path "remove archive extractor" "$LIBDIR/ra-archive-extract"
    if [ -d "$LIBDIR/claude-ro" ] || [ -e "$LIBDIR/ra-claude-ro-entrypoint" ]; then
        say "NOTE: step 10 files still exist in $LIBDIR; re-run with --undo-claude-ro first or the rmdir below will fail."
    fi
    run_change "remove the tool directory (must be empty)" sudo rmdir -- "$LIBDIR"
else
    already_ok "absent: $LIBDIR"
fi
rm_path "remove runner configuration" /etc/ra-runner.conf
rm_path "remove runner admission configuration" /etc/ra-runner/admission.conf
rm_path "remove runner compiled admission defaults marker" /etc/ra-runner/admission.defaults
if [ -d /etc/ra-runner ] && [ ! -L /etc/ra-runner ]; then
    run_change "remove the runner configuration directory (must be empty)" sudo rmdir -- /etc/ra-runner
else
    already_ok "absent: /etc/ra-runner"
fi

# ---- 7. the account itself (last) ---------------------------------------------------------------
if getent passwd "$RA_USER" >/dev/null; then
    run_change "delete the runner account and its home directory" sudo deluser --remove-home "$RA_USER"
fi
rm_marker "remove runner account creation marker" "$MARKER_DIR/runner-account"
rm_marker "remove file provenance manifest" "$MARKER_DIR/files.tsv"

# ---- 8. packages (optional) -----------------------------------------------------------------------
if [ "$REMOVE_PKGS" -eq 1 ]; then
    say ""
    say "Packages installed by step 03 (other software may depend on them; read the simulation):"
    for p in podman uidmap passt slirp4netns nftables; do
        if pkg_installed "$p"; then
            say "  $p: installed"
            apt-get -s remove "$p" 2>/dev/null | awk '/^Remv / {print "    would remove: " $2}' | sed -n '1,30p' || true
            run_change "remove package $p" sudo apt-get remove -y "$p"
        else
            already_ok "package $p not installed"
        fi
    done
    say "Afterwards read: sudo apt-get autoremove --dry-run"
fi

say ""
say "Left for you, on purpose:"
say "  - this script folder and any copies in your admin home (rm them yourself)"
say "  - the main machine: alias block, known_hosts line, the runner settings, key files"
finish
