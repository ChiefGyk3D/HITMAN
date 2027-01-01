#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# 01-readonly-checks: survey the runner laptop. READ-ONLY; it has no --apply.
#
# usage: 01-readonly-checks.sh [--profile FILE] [--user NAME] [--no-sudo] [--non-interactive]
#   --non-interactive  for the read-only diagnostics account (script 10): never prompts for
#                      a password, prints no address block. Root-only reads are limited to the
#                      exact sudoers lines script 10 installs (ufw status numbered, nft list
#                      table inet ra_runner); the sshd effective-config rows are SKIPPED as WARN.
#
# Fact status:
#   VERIFIED  sshd_config(5): sshd_config.d drop-ins are read first, first value wins.
#   VERIFIED  logind.conf(5): HandleLidSwitch*, IdleAction accept "ignore"; later drop-ins win.
#   INFERRED  kernel.apparmor_restrict_unprivileged_userns=1 can block rootless podman unless
#             its AppArmor profile allows userns; the live value is read and step 05 is the real test.
#   INFERRED  `iw dev <if> get power_save` prints "Power save: on|off".
#   INFERRED  cgroup v2 delegation of cpu, memory and pids to user services is what rootless
#             podman limits need; the live controllers file is read.
#
# Prints a PASS/WARN/FAIL table, then a block to paste back. The block contains no hostnames,
# addresses or rule listings.

set -Eeuo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"

NO_SUDO=0
NON_INTERACTIVE=0
usage() { echo "usage: $0 [--profile FILE] [--user NAME] [--no-sudo] [--non-interactive]   (read-only; no --apply)"; }
while [ $# -gt 0 ]; do
    case "$1" in
    --profile) need_value "$1" $#; PROFILE_FILE="$2"; shift 2 ;;
    --user) need_value "$1" $#; set_user "$2"; shift 2 ;;
    --no-sudo) NO_SUDO=1; shift ;;
    --non-interactive) NON_INTERACTIVE=1; shift ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" 2 ;;
    esac
done
load_profile
# The read-only account runs this copy with no profile; the runner account name is then optional.
if [ -n "$RA_USER" ] || [ -n "$(prof RA_RUNNER_USER)" ]; then resolve_user; fi

banner "01 read-only checks" "nothing (read-only survey)" "nothing to undo" "your normal admin user"
[ "$(id -u)" -ne 0 ] || die "run as your normal admin user, not root" 3
[ -z "$RA_USER" ] || [ "$(id -un)" != "$RA_USER" ] || die "run as your admin user, not the runner account" 3

ROWS=()
n_pass=0 n_warn=0 n_fail=0
row() {
    ROWS+=("$1|$2|$3")
    case "$1" in PASS) n_pass=$((n_pass + 1)) ;; WARN) n_warn=$((n_warn + 1)) ;; FAIL) n_fail=$((n_fail + 1)) ;; esac
}

HAVE_SUDO=0
if [ "$NON_INTERACTIVE" -eq 1 ]; then
    say "Non-interactive mode: no password prompt; only the allowlisted root reads (ufw, nft) are tried."
elif [ "$NO_SUDO" -eq 0 ] && command -v sudo >/dev/null 2>&1; then
    say "Some checks read root-only state. sudo may ask for your password (read-only commands only)."
    if sudo -v; then HAVE_SUDO=1; else say "sudo unavailable: root-only checks will be marked WARN."; fi
fi

# 1. OS release and kernel
if [ -r /etc/os-release ]; then
    os_name="$(. /etc/os-release && printf '%s' "${NAME:-?}")"
    os_ver="$(. /etc/os-release && printf '%s' "${VERSION_ID:-?}")"
    if [ "$os_ver" = "24.04" ]; then
        row PASS "os release" "$os_name $os_ver"
    else
        row WARN "os release" "$os_name $os_ver (written for 24.04; re-check the INFERRED facts)"
    fi
else
    row FAIL "os release" "/etc/os-release unreadable"
fi
row PASS "kernel" "$(uname -r)"

# 2. podman and helpers
if command -v podman >/dev/null 2>&1; then
    row PASS "podman installed" "$(podman --version 2>/dev/null || echo unknown)"
else
    row WARN "podman installed" "not installed yet (step 03 installs it)"
fi
for t in newuidmap newgidmap; do
    if command -v "$t" >/dev/null 2>&1; then row PASS "$t present" "found"; else row WARN "$t present" "missing (package uidmap; step 03)"; fi
done
if command -v pasta >/dev/null 2>&1; then row PASS "pasta present" "found"; else row WARN "pasta present" "missing (package passt; step 03, or use slirp4netns)"; fi

# 3. user namespaces
uns_clone="$(sysctl -n kernel.unprivileged_userns_clone 2>/dev/null || echo absent)"
aa_restrict="$(sysctl -n kernel.apparmor_restrict_unprivileged_userns 2>/dev/null || echo absent)"
max_ns="$(sysctl -n user.max_user_namespaces 2>/dev/null || echo absent)"
if [ "$max_ns" = "absent" ] || [ "$max_ns" = "0" ]; then
    row FAIL "user.max_user_namespaces" "$max_ns (rootless containers need this above 0)"
else
    row PASS "user.max_user_namespaces" "$max_ns"
fi
if [ "$uns_clone" = "0" ]; then
    row FAIL "kernel.unprivileged_userns_clone" "0 (unprivileged user namespaces off)"
else
    row PASS "kernel.unprivileged_userns_clone" "$uns_clone (absent is normal on Ubuntu kernels)"
fi
if [ "$aa_restrict" = "1" ]; then
    row WARN "apparmor_restrict_unprivileged_userns" "1 (restriction ON: rootless podman may be blocked; step 05 tests it; any fix is its own approval)"
else
    row PASS "apparmor_restrict_unprivileged_userns" "$aa_restrict"
fi
if command -v unshare >/dev/null 2>&1; then
    if unshare --user --map-root-user true >/dev/null 2>&1; then
        row PASS "unshare --user as normal user" "works"
    else
        row WARN "unshare --user as normal user" "denied (consistent with the AppArmor restriction; step 05 is the real test)"
    fi
else
    row WARN "unshare --user as normal user" "unshare not installed"
fi

# 4. disk and memory
disk_path=/
[ -d /srv ] && disk_path=/srv
free_gb="$(df --output=avail -BG "$disk_path" | tail -n 1 | tr -dc '0-9')"
if [ "${free_gb:-0}" -ge 50 ]; then
    row PASS "free disk at $disk_path" "${free_gb} GB"
elif [ "${free_gb:-0}" -ge 10 ]; then
    row WARN "free disk at $disk_path" "${free_gb} GB (jobs, cache and image want tens of GB; the runner refuses jobs under 10 GB)"
else
    row FAIL "free disk at $disk_path" "${free_gb:-?} GB (under the runner's 10 GB floor)"
fi
mem_gb="$(free -g | awk '/^Mem:/ {print $2}')"
if [ "${mem_gb:-0}" -ge 40 ]; then
    row PASS "memory" "${mem_gb} GB total (default job limit is 32 GB plus an 8 GB tmpfs)"
else
    row WARN "memory" "${mem_gb:-?} GB total (lower the per-job memory limit)"
fi
row PASS "cpus" "$(nproc) logical"

# 5. sshd effective config
if [ -x /usr/sbin/sshd ]; then
    if [ "$HAVE_SUDO" -eq 1 ]; then
        sshd_out="$(sudo /usr/sbin/sshd -T 2>/dev/null || true)"
        pw="$(printf '%s\n' "$sshd_out" | awk '$1=="passwordauthentication" {print $2}')"
        kb="$(printf '%s\n' "$sshd_out" | awk '$1=="kbdinteractiveauthentication" {print $2}')"
        pk="$(printf '%s\n' "$sshd_out" | awk '$1=="pubkeyauthentication" {print $2}')"
        rl="$(printf '%s\n' "$sshd_out" | awk '$1=="permitrootlogin" {print $2}')"
        if [ -z "$pw" ]; then
            row WARN "sshd effective config" "could not read (sshd -T failed)"
        else
            if [ "$pw" = "no" ]; then row PASS "sshd PasswordAuthentication" "no"; else row FAIL "sshd PasswordAuthentication" "$pw (00-bootstrap sets it to no; re-run it)"; fi
            if [ "$kb" = "no" ]; then row PASS "sshd KbdInteractiveAuthentication" "no"; else row WARN "sshd KbdInteractiveAuthentication" "${kb:-?}"; fi
            if [ "$pk" = "yes" ]; then row PASS "sshd PubkeyAuthentication" "yes"; else row FAIL "sshd PubkeyAuthentication" "${pk:-?}"; fi
            case "$rl" in
            no) row PASS "sshd PermitRootLogin" "no" ;;
            prohibit-password | without-password) row PASS "sshd PermitRootLogin" "$rl (key-only root login; 00-bootstrap sets it to no)" ;;
            *) row WARN "sshd PermitRootLogin" "${rl:-?} (00-bootstrap sets it to no)" ;;
            esac
        fi
    else
        row WARN "sshd effective config" "skipped (needs root: no sudo, or non-interactive mode)"
    fi
    if grep -Eqi '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config 2>/dev/null; then
        row PASS "sshd_config includes sshd_config.d" "yes"
    else
        row FAIL "sshd_config includes sshd_config.d" "no Include line found; step 02 relies on the drop-in being read"
    fi
else
    row WARN "sshd" "openssh-server not found"
fi
if systemctl is-active ssh >/dev/null 2>&1 || systemctl is-active ssh.socket >/dev/null 2>&1; then
    row PASS "ssh service" "active"
else
    row WARN "ssh service" "not active (or unit name differs)"
fi

# 6. runner account
ra_uid=""
if [ -n "$RA_USER" ]; then
    if getent passwd "$RA_USER" >/dev/null; then
        ra_uid="$(id -u "$RA_USER")"
        ra_groups="$(id -nG "$RA_USER")"
        ra_extra="$(printf '%s\n' $ra_groups | grep -vx -- "$RA_USER" | tr '\n' ' ' || true)"
        ra_extra="${ra_extra% }"
        if [ -z "$ra_extra" ]; then
            row PASS "runner account" "exists, uid $ra_uid, groups: only its own"
        elif [ "$ra_extra" = "users" ]; then
            row WARN "runner account" "exists, uid $ra_uid, extra group 'users' (step 02 removes it with gpasswd -d)"
        else
            row FAIL "runner account" "exists but has extra groups: $ra_groups"
        fi
        if grep -q "^$RA_USER:" /etc/subuid 2>/dev/null && grep -q "^$RA_USER:" /etc/subgid 2>/dev/null; then
            row PASS "subuid/subgid for the runner" "present"
        else
            row WARN "subuid/subgid for the runner" "missing"
        fi
        if [ -d "/run/user/$ra_uid" ]; then
            row PASS "runner runtime dir" "present (linger or a session)"
        else
            row WARN "runner runtime dir" "absent (step 02 enables linger)"
        fi
    else
        row PASS "runner account" "does not exist yet (step 02 creates it)"
    fi
fi

# 7. ufw
if command -v ufw >/dev/null 2>&1; then
    if [ "$HAVE_SUDO" -eq 1 ]; then
        ufw_state="$(sudo ufw status 2>/dev/null | awk '/^Status:/ {print $2}')"
        ufw_rules="$(sudo ufw status numbered 2>/dev/null | grep -c '^\[' || true)"
        row PASS "ufw" "installed, status ${ufw_state:-unknown}, ${ufw_rules} rule(s) (rules not printed)"
    elif [ "$NON_INTERACTIVE" -eq 1 ]; then
        ufw_out="$(sudo -n /usr/sbin/ufw status numbered 2>/dev/null || true)"
        if [ -n "$ufw_out" ]; then
            ufw_state="$(printf '%s\n' "$ufw_out" | awk '/^Status:/ {print $2}')"
            ufw_rules="$(printf '%s\n' "$ufw_out" | grep -c '^\[' || true)"
            row PASS "ufw" "installed, status ${ufw_state:-unknown}, ${ufw_rules} rule(s) (rules not printed)"
        else
            row WARN "ufw" "status not readable (the sudoers line is missing or ufw is absent)"
        fi
    else
        row WARN "ufw" "installed; status needs sudo (skipped)"
    fi
else
    row WARN "ufw" "not installed (step 06 needs it)"
fi

# 8. cgroup v2 and delegation
cg_type="$(stat -fc %T /sys/fs/cgroup 2>/dev/null || echo unknown)"
if [ "$cg_type" = "cgroup2fs" ]; then row PASS "cgroup v2" "unified hierarchy"; else row FAIL "cgroup v2" "$cg_type (rootless limits need v2)"; fi
cg_uid="${ra_uid:-$(id -u)}"
cg_note="admin account (proxy; the runner has no session yet)"
[ -n "$ra_uid" ] && [ -d "/run/user/$ra_uid" ] && cg_note="runner account"
cg_file="/sys/fs/cgroup/user.slice/user-${cg_uid}.slice/user@${cg_uid}.service/cgroup.controllers"
if [ -r "$cg_file" ]; then
    ctl="$(tr '\n' ' ' <"$cg_file")"
    miss=""
    for c in cpu memory pids; do case " $ctl " in *" $c "*) ;; *) miss="$miss $c" ;; esac; done
    if [ -z "$miss" ]; then
        row PASS "cgroup delegation ($cg_note)" "cpu memory pids delegated"
    else
        row WARN "cgroup delegation ($cg_note)" "missing:${miss} (podman limits may fail; fix is a systemd Delegate drop-in, own approval)"
    fi
else
    row WARN "cgroup delegation ($cg_note)" "controllers file not readable"
fi

# 9. lid, sleep, Wi-Fi power save, default route (step 09 sets these)
merged_lg="$(systemd-analyze cat-config systemd/logind.conf 2>/dev/null || true)"
lid_bad=0 lid_txt=""
for k in HandleLidSwitch HandleLidSwitchExternalPower HandleLidSwitchDocked IdleAction; do
    v="$(printf '%s\n' "$merged_lg" | sed -n "s/^[[:space:]]*$k=[[:space:]]*//p" | tail -n 1)"
    lid_txt="$lid_txt $k=${v:-unset}"
    [ "$v" = ignore ] || lid_bad=1
done
if [ "$lid_bad" -eq 0 ]; then row PASS "lid switch and idle policy" "all ignore:$lid_txt"; else row WARN "lid switch and idle policy" "not all ignore (step 09 fixes):$lid_txt"; fi
sleep_bad=""
for t in sleep.target suspend.target hibernate.target hybrid-sleep.target; do
    [ "$(systemctl is-enabled "$t" 2>/dev/null || true)" = masked ] || sleep_bad="$sleep_bad $t"
done
if [ -z "$sleep_bad" ]; then row PASS "sleep targets masked" "all four masked"; else row WARN "sleep targets masked" "not masked:$sleep_bad (step 09 masks them)"; fi
wl_dev="$(nmcli -t -f DEVICE,TYPE device status 2>/dev/null | awk -F: '$2=="wifi" {print $1; exit}' || true)"
if [ -z "$wl_dev" ]; then
    row PASS "wifi power save" "no Wi-Fi device (nothing to check)"
elif command -v iw >/dev/null 2>&1; then
    ps_line="$(iw dev "$wl_dev" get power_save 2>&1 | head -n 1 | tr 'A-Z' 'a-z' || true)"
    case "$ps_line" in
    *"power save: off"*) row PASS "wifi power save" "off now (the real proof is a reboot test)" ;;
    *"power save: on"*) row WARN "wifi power save" "on (step 09 turns it off live and persistently)" ;;
    *) row WARN "wifi power save" "could not read the live value" ;;
    esac
else
    row WARN "wifi power save" "tool iw not installed (package iw; 00-bootstrap installs it)"
fi
def_dev="$(ip -4 route show default 2>/dev/null | awk '{for (i=1;i<NF;i++) if ($i=="dev") {print $(i+1); exit}}' || true)"
if [ -z "$def_dev" ]; then
    row WARN "default route" "none"
elif [ -d "/sys/class/net/$def_dev/wireless" ]; then
    row PASS "default route is" "Wi-Fi (lid-closed and Wi-Fi power settings matter; plan 09 and 07)"
else
    row PASS "default route is" "wired"
fi

# 10. egress filter (step 07)
nft_read=0
if command -v nft >/dev/null 2>&1; then
    if [ "$HAVE_SUDO" -eq 1 ]; then
        if sudo nft list table inet ra_runner >/dev/null 2>&1; then nft_read=1; else nft_read=2; fi
    elif [ "$NON_INTERACTIVE" -eq 1 ]; then
        if sudo -n /usr/sbin/nft list table inet ra_runner >/dev/null 2>&1; then nft_read=1; else nft_read=2; fi
    fi
fi
if [ "$nft_read" -eq 1 ]; then
    row PASS "egress filter loaded now" "table inet ra_runner is loaded"
elif [ "$nft_read" -eq 2 ]; then
    row WARN "egress filter loaded now" "not loaded (step 07 is RECOMMENDED on a shared VLAN)"
else
    row WARN "egress filter loaded now" "cannot read (nft missing or no sudo)"
fi
eg_state="$(systemctl is-enabled ra-runner-egress.service 2>/dev/null || true)"
if [ "$eg_state" = enabled ]; then
    row PASS "egress filter boot unit" "enabled (loads at every boot)"
else
    row WARN "egress filter boot unit" "${eg_state:-not installed} (without it the filter is gone after a reboot)"
fi

# 11. tools the scripts rely on
if command -v sensors >/dev/null 2>&1; then row PASS "tool sensors" "present"; else row WARN "tool sensors" "absent (optional; package lm-sensors)"; fi
for t in nft flock tar base64 timeout sha256sum systemctl systemd-analyze; do
    if command -v "$t" >/dev/null 2>&1; then row PASS "tool $t" "present"; else
        case "$t" in
        nft) row WARN "tool nft" "absent (only step 07 needs it)" ;;
        *) row FAIL "tool $t" "missing" ;;
        esac
    fi
done

say ""
say "----- BEGIN PASTE-BACK (no hostnames, addresses or rules inside) -----"
printf '%-5s | %-46s | %s\n' STATUS CHECK DETAIL
for r in "${ROWS[@]}"; do
    s="${r%%|*}"
    rest="${r#*|}"
    printf '%-5s | %-46s | %s\n' "$s" "${rest%%|*}" "${rest#*|}"
done
say "totals: PASS $n_pass, WARN $n_warn, FAIL $n_fail"
say "----- END PASTE-BACK -----"
say ""
# Screen only: never paste this back and never redirect it into a file.
if [ "$NON_INTERACTIVE" -eq 0 ]; then
    say "Current address (SCREEN ONLY, not part of the paste-back):"
    ip -4 -brief address show scope global 2>/dev/null | sed 's/^/  /' || true
    say ""
fi
say "Summary: $n_pass pass, $n_warn warn, $n_fail fail. Nothing was changed."
say "Undo: nothing to undo."
if [ "$n_fail" -gt 0 ]; then exit 4; fi
exit 0
