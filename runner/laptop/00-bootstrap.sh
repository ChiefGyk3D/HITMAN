#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# 00-bootstrap: first script on a freshly installed apt-family laptop. Brings the
# machine to the baseline the numbered scripts expect: updated, ssh server
# installed and hardened, firewall on (ssh allowed first), unattended security
# updates, hostname, time sync checked, address checked. Run FIRST, as your admin
# user, before 01.
#
# usage: 00-bootstrap.sh [--profile FILE] [--hostname NAME] [--admin-user NAME]
#                        [--user NAME] [--skip-upgrade] [--apply]
#   --profile       profile env file (docs/runner-profile-keys.md); or RA_PROFILE_ENV
#   --hostname      the machine's hostname (flag, else RA_HOSTNAME)
#   --admin-user    the admin account allowed to ssh in (default: you)
#   --user          the runner account name (flag, else RA_RUNNER_USER)
#   --skip-upgrade  skip apt update and full-upgrade
#
# There is no --ssh-port. The original flag opened the port in ufw but never set the
# sshd Port, so any value other than 22 locked the machine out (ai-hardening#13
# finding 3). Removed, not repaired: sshd stays on port 22, ufw and 06 use 22.
#
# SSH ORDER (ai-hardening#13 finding 4). Password ssh must never be reachable from
# the network. This script therefore:
#   1. checks FIRST, before any change, that the admin account already has a public
#      key in authorized_keys. No key: it REFUSES (exit 3, dry run included) and
#      prints how to install one. It does not fall back to leaving passwords on.
#   2. in apply mode asks you to confirm key login was tested; a no refuses (exit 3).
#   3. writes the hardening drop-in (key-only, no root login, AllowUsers) BEFORE the
#      openssh-server package is installed, the ssh service is enabled or reloaded,
#      and the ufw ssh rule is added. On Debian-family systems the packaged sshd_config
#      includes sshd_config.d/*.conf, so a first start already reads the drop-in.
#   4. runs `sshd -t` and reloads the service; only then opens the ufw rule.
#
# Fact status:
#   VERIFIED  sshd_config(5): the Debian openssh-server default includes
#             sshd_config.d/*.conf at the top, files are read first, and the FIRST
#             value of a keyword wins (so this file's 00- name sorts before others).
#   INFERRED  the packaged openssh-server starts sshd at install time with the packaged
#             defaults plus whatever is already in sshd_config.d (the point of step 3).
#   INFERRED  unattended-upgrades origins use ${distro_id}, which a derivative may report
#             differently, so an explicit "<Base>:<codename>-security" origin is written in
#             this script's own file; `unattended-upgrade --dry-run` shows what it matches.
#
# PRECONDITION (inspect-before-install): the base packages are recorded with a verdict
# in the private inspection record. Apply mode asks you to type the word recorded.

set -Eeuo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"

NEWHOST="" ADMIN="" SKIP_UPGRADE=0
usage() { echo "usage: $0 [--profile FILE] [--hostname NAME] [--admin-user NAME] [--user NAME] [--skip-upgrade] [--apply]"; }
while [ $# -gt 0 ]; do
    case "$1" in
    --apply) APPLY=1; shift ;;
    --profile) need_value "$1" $#; PROFILE_FILE="$2"; shift 2 ;;
    --hostname) need_value "$1" $#; NEWHOST="$2"; shift 2 ;;
    --admin-user) need_value "$1" $#; ADMIN="$2"; shift 2 ;;
    --user) need_value "$1" $#; set_user "$2"; shift 2 ;;
    --skip-upgrade) SKIP_UPGRADE=1; shift ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1 (note: --ssh-port was removed; sshd stays on port 22)" 2 ;;
    esac
done
load_profile
resolve_user
[ -n "$NEWHOST" ] || NEWHOST="$(prof RA_HOSTNAME)"
[ -n "$ADMIN" ] || ADMIN="$(prof RA_ADMIN_USER)"
[ -n "$NEWHOST" ] || { usage >&2; die "no hostname: pass --hostname or set RA_HOSTNAME in the profile" 2; }
[[ $NEWHOST =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "hostname must be lowercase letters, digits and hyphens" 2
[ -n "$ADMIN" ] || ADMIN="$(id -un)"
valid_account "$ADMIN" || die "--admin-user is not a valid account name" 2
[ "$ADMIN" != "$RA_USER" ] || die "the admin user and the runner user must differ" 2

PORT=22
DROPIN=/etc/ssh/sshd_config.d/00-ra-hardening.conf
APT_UU=/etc/apt/apt.conf.d/52ra-unattended
APT_AUTO=/etc/apt/apt.conf.d/20auto-upgrades
MARKER_DIR=/var/lib/ra-runner-setup
BOOT_COMMENT='ra-bootstrap ssh'
PKGS=(openssh-server ufw curl ca-certificates git unattended-upgrades nftables htop iw lm-sensors)
OPT_PKGS=" lm-sensors " # optional: thermal readout only

banner "00 bootstrap (fresh apt-family laptop)" \
    "sshd hardening drop-in FIRST, then apt update and full-upgrade; installs ${PKGS[*]}; sets hostname; enables ssh service; ufw rule for ssh then enables ufw; writes $APT_UU and enables the daily update timers" \
    "sudo rm -f $DROPIN $APT_UU (then sshd -t and reload); sudo ufw delete allow in $PORT/tcp ; sudo ufw disable ; hostnamectl set-hostname <old>" \
    "your admin user (sudo for each change)"
require_admin
init_tmp
getent passwd "$ADMIN" >/dev/null || die "admin account $ADMIN does not exist" 2
command -v apt-get >/dev/null 2>&1 || die "apt-get not found" 3

ROWS=()
n_pass=0 n_warn=0 n_fail=0
row() {
    ROWS+=("$1|$2|$3")
    case "$1" in PASS) n_pass=$((n_pass + 1)) ;; WARN) n_warn=$((n_warn + 1)) ;; FAIL) n_fail=$((n_fail + 1)) ;; esac
}

# ---- 0. KEY CHECK FIRST: refuse before any change if password ssh could stay open ----------
ADMIN_HOME="$(getent passwd "$ADMIN" | cut -d: -f6)"
AK="$ADMIN_HOME/.ssh/authorized_keys"
nkeys=0
if [ -f "$AK" ]; then # An entry may start with an options prefix (from="...",command="..." and so on) before the key type;
# a line whose first non-blank character is # is a comment and never counts.
nkeys="$(grep -Ec '^[[:space:]]*([^#[:space:]][^#]*[[:space:]])?(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|sk-ssh-ed25519@openssh\.com)[[:space:]]' "$AK" 2>/dev/null || true)"; fi
nkeys="${nkeys:-0}"
if [ "$nkeys" -eq 0 ]; then
    say "REFUSED: $ADMIN has no public key in authorized_keys, so password login could not be turned off."
    say "This script never leaves password ssh open to the network. Nothing was changed."
    say "From the machine you will log in from (password login may still work there), install a key first:"
    say "    ssh-copy-id -i <YOUR_ADMIN_KEY>.pub $ADMIN@<THIS_LAPTOP_ADDRESS>"
    say "Confirm key login works in a NEW terminal, then re-run this script."
    exit 3
fi
say "Admin key check: $nkeys key(s) in the admin account's authorized_keys (fingerprints below; the keys are not printed):"
if command -v ssh-keygen >/dev/null 2>&1; then
    ssh-keygen -lf "$AK" 2>/dev/null | awk '{print "    " $2 " " $NF}' || true
fi
say "Password login will be turned OFF: only these keys can log in. If you cannot log in with one of them,"
say "you are locked out and must fix it at this laptop's console."
if [ "$APPLY" -eq 1 ]; then
    if ! confirm "  I have tested key login for $ADMIN from another terminal. Turn password login OFF?"; then
        say "REFUSED: key login not confirmed, and this script does not leave password login on. Nothing was changed."
        exit 3
    fi
else
    say "(dry-run) apply mode asks you to confirm key login was tested; a no refuses and changes nothing."
fi

if [ -r /etc/os-release ]; then
    os_id="$(. /etc/os-release && printf '%s %s' "${NAME:-?}" "${VERSION_ID:-?}")"
    say "OS: $os_id (written for an Ubuntu 24.04 based system; re-check the INFERRED facts elsewhere)"
fi

# ---- precondition ---------------------------------------------------------------------
say "Base packages this script may install: ${PKGS[*]}"
say "PRECONDITION: these are recorded with a verdict in the private inspection record."
if [ "$APPLY" -eq 1 ] && [ "${RA_RECORDED:-0}" = 1 ]; then
    say "Precondition confirmed by the --recorded flag of setup-all.sh."
elif [ "$APPLY" -eq 1 ]; then
    printf 'Type the word recorded to confirm, anything else stops: '
    read -r ans || ans=""
    [ "$ans" = "recorded" ] || die "precondition not confirmed; nothing was changed" 3
else
    say "(dry-run) apply mode will ask you to type: recorded"
fi

# ---- 1. sshd hardening drop-in BEFORE the server package, service or firewall rule ------
say ""
say "---- sshd hardening (written before openssh-server is installed or reloaded) ----"
ensure_dir "sshd drop-in directory" /etc/ssh/sshd_config.d root root 0755
write_file "sshd hardening drop-in (key-only; sorts before every other drop-in; first value wins)" "$DROPIN" root root 0644 <<EOT
# Written by 00-bootstrap. Global settings only. Password login is OFF by design.
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
PermitRootLogin no
X11Forwarding no
MaxAuthTries 3
LoginGraceTime 30
AllowUsers $ADMIN $RA_USER
EOT
add_undo "sudo rm -f $DROPIN && sudo sshd -t && sudo systemctl reload ssh"
DROPIN_LAST="$LAST"
if [ "$DROPIN_LAST" = declined ]; then
    die "you declined the sshd hardening drop-in; the rest of this script would expose ssh without it. Nothing further was changed." 3
fi
if [ "$DROPIN_LAST" = done ] && command -v sshd >/dev/null 2>&1; then
    if ! sudo sshd -t; then
        err "sshd -t rejected the configuration. Removing the drop-in now (automatic rollback)."
        sudo rm -f -- "$DROPIN"
        record FAILED "sshd -t failed after writing $DROPIN; file removed"
        finish
    fi
    say "sshd -t: configuration OK"
fi

# ---- 2. update and upgrade -------------------------------------------------------------
if [ "$SKIP_UPGRADE" -eq 1 ]; then
    skip_step "apt update and full-upgrade (--skip-upgrade)"
else
    run_change "refresh package lists" sudo apt-get update
    up_n="$(apt-get -s full-upgrade 2>/dev/null | grep -c '^Inst ' || true)"
    say "  (simulation with the lists you have now: ${up_n:-0} package(s) would be installed or upgraded)"
    run_change "full upgrade of the installed system" sudo apt-get full-upgrade -y
fi

# ---- 3. base packages, one at a time ----------------------------------------------------------
for p in "${PKGS[@]}"; do
    if pkg_installed "$p"; then
        already_ok "package $p installed"
    else
        run_change "install package $p" sudo apt-get install -y "$p"
        add_undo "sudo apt-get remove -y $p"
    fi
done

# ---- 4. time sync (check; enable only if nothing syncs) -----------------------------------
ntp_sync="$(timedatectl show -p NTPSynchronized --value 2>/dev/null || echo unknown)"
ntp_on="$(timedatectl show -p NTP --value 2>/dev/null || echo unknown)"
if [ "$ntp_sync" = yes ]; then
    already_ok "clock is synchronized"
elif [ "$ntp_on" = yes ]; then
    say "NTP is enabled but not yet synchronized; check again in a minute (timedatectl status)."
    record SKIPPED "time sync enabled, not yet synchronized"
else
    run_change "enable network time sync (systemd-timesyncd)" sudo timedatectl set-ntp true
fi

# ---- 5. hostname ------------------------------------------------------------------------------
OLDHOST="$(hostnamectl hostname 2>/dev/null || hostname)"
if [ "$OLDHOST" = "$NEWHOST" ]; then
    already_ok "hostname is already set to the requested name"
else
    run_change "set the hostname" sudo hostnamectl set-hostname "$NEWHOST"
    add_undo "sudo hostnamectl set-hostname <old name>   (and restore /etc/hosts from /etc/hosts.ra-bak)"
fi
if grep -Eq "^127\.0\.1\.1[[:space:]].*\b$NEWHOST\b" /etc/hosts 2>/dev/null; then
    already_ok "/etc/hosts maps 127.0.1.1 to the hostname"
elif grep -Eq '^127\.0\.1\.1[[:space:]]' /etc/hosts 2>/dev/null; then
    run_change "point the 127.0.1.1 line of /etc/hosts at the new hostname (backup /etc/hosts.ra-bak)" \
        sudo sed -i.ra-bak -E "s/^127\.0\.1\.1[[:space:]].*/127.0.1.1 $NEWHOST/" /etc/hosts
else
    run_change "add a 127.0.1.1 line to /etc/hosts for the hostname (backup /etc/hosts.ra-bak)" \
        sudo sed -i.ra-bak "\$a 127.0.1.1 $NEWHOST" /etc/hosts
fi

# ---- 6. ssh service (the drop-in is already in place) ---------------------------------------------
if [ "$(systemctl is-enabled ssh 2>/dev/null || true)" = enabled ] && systemctl is-active --quiet ssh; then
    already_ok "ssh service enabled and active"
    if [ "$DROPIN_LAST" = done ]; then
        run_change "reload sshd so the hardening drop-in takes effect" sudo systemctl reload-or-restart ssh
        say "Keep THIS session open. After the reload, open a NEW session to confirm you can still log in."
    fi
else
    run_change "enable and start the ssh server" sudo systemctl enable --now ssh
fi

# ---- 7. firewall: allow ssh only after sshd is hardened; enable LAST -----------------------------
if command -v ufw >/dev/null 2>&1; then
    ufw_out="$(sudo ufw status 2>/dev/null || true)"
    ufw_active=0
    if grep -q '^Status: active' <<<"$ufw_out"; then ufw_active=1; fi
    if grep -qF "$BOOT_COMMENT" <<<"$ufw_out"; then
        already_ok "ufw rule '$BOOT_COMMENT' present"
        RULE_OK=1
    else
        say ""
        say "The next rule opens ssh (key-only, see above) to the network until step 06 replaces it with a connector-only rule."
        run_change "allow ssh in on port $PORT/tcp (before enabling ufw)" sudo ufw allow in "$PORT/tcp" comment "$BOOT_COMMENT"
        RULE_OK=0
        if prev_ok; then RULE_OK=1; fi
        add_undo "sudo ufw delete allow in $PORT/tcp"
    fi
    if [ "$ufw_active" -eq 1 ]; then
        skip_step "ufw already active; defaults and enable untouched"
    elif [ "$RULE_OK" -eq 1 ]; then
        run_change "set default: deny incoming" sudo ufw default deny incoming
        run_change "set default: allow outgoing" sudo ufw default allow outgoing
        run_change "ENABLE ufw (ssh is already allowed; everything else incoming is blocked)" sudo ufw --force enable
        if [ "$LAST" = done ]; then
            ensure_dir "setup marker directory" "$MARKER_DIR" root root 0755
            write_file "marker: ufw was enabled by this series (99-uninstall reads it)" "$MARKER_DIR/ufw-enabled-by-series" root root 0644 <<<"enabled"
            add_undo "sudo ufw disable"
        fi
    else
        skip_step "enable ufw (the ssh allow rule is not in place; enabling would lock ssh out)"
    fi
else
    skip_step "firewall (ufw is not installed in this dry run; the package step installs it)"
fi

# ---- 8. unattended security updates ---------------------------------------------------------
# 20auto-upgrades is only written when absent. It is a standard package-owned file; this series
# never replaces or removes it (99-uninstall leaves it alone, ai-hardening#13 minor note).
if [ -e "$APT_AUTO" ]; then
    already_ok "update timers file exists ($APT_AUTO); left untouched"
else
    write_file "enable the daily update timers" "$APT_AUTO" root root 0644 <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
fi
write_file "unattended-upgrades: security origin by name; no automatic reboot" "$APT_UU" root root 0644 <<'EOF'
// Written by 00-bootstrap. Security updates only, no automatic reboot.
Unattended-Upgrade::Allowed-Origins {
        "Ubuntu:${distro_codename}-security";
};
Unattended-Upgrade::Automatic-Reboot "false";
EOF
add_undo "sudo rm -f $APT_UU"
if pkg_installed unattended-upgrades; then
    say ""
    say "What unattended-upgrades would install right now (dry run, read-only, last lines):"
    sudo unattended-upgrade --dry-run -d 2>&1 | tail -n 12 | sed 's/^/  | /' || true
fi

# ---- 9. address check (printed on screen only) ----------------------------------------------
say ""
say "Address check (shown on this screen only; reserve it on your router):"
def_if="$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' || true)"
addr_kind="unknown"
if [ -n "$def_if" ]; then
    ip -4 -o addr show dev "$def_if" scope global 2>/dev/null | awk '{print "  interface " $2 "  address " $4}' || true
    addr_line="$(ip -4 -o addr show dev "$def_if" scope global 2>/dev/null || true)"
    if [[ $addr_line == *dynamic* ]]; then addr_kind="dynamic (DHCP lease)"; else addr_kind="static or reserved-looking"; fi
    say "  address type: $addr_kind"
    say "  Add a DHCP reservation on the router so the laptop keeps its address: the connector rule, the key's from= and the firewall rule depend on a stable path."
else
    say "  no default route found: the laptop is not on a network."
fi

# ---- 10. table ------------------------------------------------------------------------------------
for p in "${PKGS[@]}"; do
    if pkg_installed "$p"; then row PASS "package $p" "installed"
    elif [[ $OPT_PKGS == *" $p "* ]]; then row WARN "package $p" "not installed (optional: thermal readout)"
    else row FAIL "package $p" "not installed"; fi
done
if [ "$(systemctl is-active ssh 2>/dev/null || true)" = active ]; then row PASS "ssh service" "active"; else row FAIL "ssh service" "not active"; fi
eff="$(sudo sshd -T 2>/dev/null || true)"
pw="$(awk '$1=="passwordauthentication" {print $2}' <<<"$eff")"
rl="$(awk '$1=="permitrootlogin" {print $2}' <<<"$eff")"
au="$(awk '$1=="allowusers" {for (i = 2; i <= NF; i++) print $i}' <<<"$eff" | sort -u | tr '\n' ' ')"
au_want="$(printf '%s\n%s\n' "$ADMIN" "$RA_USER" | sort -u | tr '\n' ' ')"
if [ "$pw" = no ]; then row PASS "sshd password login" "off"; else row FAIL "sshd password login" "${pw:-unknown} (must be no)"; fi
if [ "$rl" = no ]; then row PASS "sshd root login" "off"; else row FAIL "sshd root login" "${rl:-unknown}"; fi
if [ "$au" = "$au_want" ]; then row PASS "sshd AllowUsers" "admin and runner accounts only"; else row FAIL "sshd AllowUsers" "unexpected set: ${au:-none}(expected: $au_want)"; fi
ufw_out="$(sudo ufw status 2>/dev/null || true)"
if grep -q '^Status: active' <<<"$ufw_out"; then row PASS "ufw" "active"; else row WARN "ufw" "not active"; fi
if grep -qF "$BOOT_COMMENT" <<<"$ufw_out" || grep -qF 'ra-runner ssh from main only' <<<"$ufw_out"; then row PASS "ufw ssh rule" "present"; else row WARN "ufw ssh rule" "absent"; fi
if [ -f "$APT_AUTO" ] && [ -f "$APT_UU" ] && pkg_installed unattended-upgrades; then row PASS "unattended security updates" "configured"; else row WARN "unattended security updates" "not configured"; fi
if [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null || echo no)" = yes ]; then row PASS "time sync" "synchronized"; else row WARN "time sync" "not synchronized yet"; fi
if [ "$(hostnamectl hostname 2>/dev/null || hostname)" = "$NEWHOST" ]; then row PASS "hostname" "set"; else row WARN "hostname" "differs from the requested name"; fi
case "$def_if" in
e*) row PASS "network" "wired interface" ;;
w*) row PASS "network" "Wi-Fi; keep power save off (step 09)" ;;
"") row FAIL "network" "no default route" ;;
*) row WARN "network" "interface type unclear" ;;
esac
case "$addr_kind" in
dynamic*) row WARN "stable address" "dynamic lease: reserve it on the router" ;;
static*) row PASS "stable address" "static or reserved-looking (confirm the router reservation)" ;;
*) row WARN "stable address" "could not tell" ;;
esac
if [ -f /var/run/reboot-required ]; then row WARN "reboot" "required (kernel or libc updated): reboot, then continue"; else row PASS "reboot" "not required"; fi

say ""
say "----- BEGIN PASTE-BACK (no hostnames, addresses or MACs inside) -----"
printf '%-5s | %-34s | %s\n' STATUS CHECK DETAIL
for r in "${ROWS[@]}"; do
    s="${r%%|*}"
    rest="${r#*|}"
    printf '%-5s | %-34s | %s\n' "$s" "${rest%%|*}" "${rest#*|}"
done
say "totals: PASS $n_pass, WARN $n_warn, FAIL $n_fail"
say "----- END PASTE-BACK -----"
say ""
say "Next: run 01-readonly-checks.sh, then continue with 02."
if [ "$n_fail" -gt 0 ] && [ "$APPLY" -eq 1 ]; then record FAILED "$n_fail check(s) FAIL in the table above"; fi
finish
