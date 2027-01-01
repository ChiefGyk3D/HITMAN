#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# 09-keep-awake: keep the runner laptop ON and reachable with the LID CLOSED. Run it after 00.
#
# usage: 09-keep-awake.sh [--profile FILE] [--wifi-connection NAME] [--battery-threshold PERCENT] [--apply]
#   --wifi-connection   the NetworkManager Wi-Fi connection NAME to check for system-wide
#                       autoconnect (default: RA_WIFI_CONNECTION from the profile, else the active one)
#   --battery-threshold OFF BY DEFAULT. Only if the hardware exposes a charge limit: stop charging
#                       at PERCENT (50..100). Read-only detection always runs and is printed.
#
# What it does (each change shows its exact command and asks y/N):
#   1. logind drop-in: lid close does nothing on battery, external power or docked; idle action ignore.
#   2. masks sleep.target, suspend.target, hibernate.target, hybrid-sleep.target
#   3. NetworkManager drop-in turning Wi-Fi power saving off (wifi.powersave = 2), named zz- so it
#      sorts after distribution files (later files win), plus the live value and the per-connection value
#   4. checks the Wi-Fi profile is a SYSTEM profile that autoconnects before login (no password is ever
#      read, printed or written by this script)
#   5. optional battery charge threshold
#   6. prints thermal, airflow and reboot warnings
#
# WHAT A ROOT SCRIPT CANNOT CHANGE: the desktop keeps its idle, screen-off and suspend timers in the
# logged-in USER's session. This script prints what it can read; set them to Never by hand. Masking the
# sleep targets is what stops the desktop from sleeping the machine meanwhile.
#
# Fact status:
#   VERIFIED  logind.conf(5): HandleLidSwitch*, IdleAction accept "ignore"; drop-ins in
#             /etc/systemd/logind.conf.d, later files win.
#   VERIFIED  nm-settings-nmcli(5): 802-11-wireless.powersave 0 default, 1 ignore, 2 disable, 3 enable;
#             psk-flags 0 means the system stores the secret, 1 a user-session agent (keyring).
#   VERIFIED  NetworkManager.conf(5): conf.d files are read in name order across usr/lib, run and etc,
#             later files override earlier ones.
#   INFERRED  a distribution drop-in sorting after a "60-" name can silently win, which is why this uses
#             a zz- name and also sets the per-connection value.
#   INFERRED  SIGHUP to systemd-logind makes it re-read logind.conf; a masked suspend.target makes
#             suspend requests fail; sysfs charge_control_end_threshold limits the charge.
#
# Exit codes: 0 ok, 1 a command failed, 2 usage, 3 wrong user or precondition, 4 declined or a verification FAIL.

set -Eeuo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"

WIFI_CONN="" BAT_PCT=""
usage() { echo "usage: $0 [--profile FILE] [--wifi-connection NAME] [--battery-threshold PERCENT] [--user NAME] [--apply]"; }
while [ $# -gt 0 ]; do
    case "$1" in
    --apply) APPLY=1; shift ;;
    --profile) need_value "$1" $#; PROFILE_FILE="$2"; shift 2 ;;
    --wifi-connection) need_value "$1" $#; WIFI_CONN="$2"; shift 2 ;;
    --battery-threshold) need_value "$1" $#; BAT_PCT="$2"; shift 2 ;;
    --user) need_value "$1" $#; set_user "$2"; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" 2 ;;
    esac
done
load_profile
resolve_user
[ -n "$WIFI_CONN" ] || WIFI_CONN="$(prof RA_WIFI_CONNECTION)"
if [ -n "$BAT_PCT" ]; then
    [[ $BAT_PCT =~ ^[0-9]{2,3}$ ]] && [ "$BAT_PCT" -ge 50 ] && [ "$BAT_PCT" -le 100 ] || die "--battery-threshold must be a whole number 50..100" 2
fi
if [ -n "$WIFI_CONN" ]; then
    [[ $WIFI_CONN =~ ^[A-Za-z0-9._\ -]{1,64}$ ]] || die "the Wi-Fi connection name has characters outside letters, digits, space . _ -" 2
fi

LOGIND_DROPIN=/etc/systemd/logind.conf.d/60-ra-keep-awake.conf
NM_DROPIN=/etc/NetworkManager/conf.d/zz-ra-wifi-powersave.conf
NM_DROPIN_OLD=/etc/NetworkManager/conf.d/60-ra-wifi-powersave.conf
TMPFILES=/etc/tmpfiles.d/ra-battery-threshold.conf
TARGETS=(sleep.target suspend.target hibernate.target hybrid-sleep.target)

banner "09 keep awake with the lid closed" \
    "writes $LOGIND_DROPIN and $NM_DROPIN; masks ${TARGETS[*]}; may adjust one Wi-Fi profile's autoconnect and permissions; optionally writes $TMPFILES. Never touches a Wi-Fi password." \
    "sudo rm -f $LOGIND_DROPIN $NM_DROPIN $TMPFILES ; sudo systemctl unmask ${TARGETS[*]} ; or 99-uninstall.sh --undo-keep-awake" \
    "your admin user (sudo for each change)"
require_admin
init_tmp
VERIFY_FAIL=0
fail_check() {
    say "  FAIL: $1"
    record DECLINED "CHECK FAIL: $1"
    VERIFY_FAIL=1
}
MANUAL=()
warn_check() { # only needs a later reconnect or reboot: a WARN, never exit 4
    say "  WARN: $1"
    record SKIPPED "WARN: $1"
    MANUAL+=("$1")
}

say ""
say "---- READ-ONLY: what is set now (nothing below changes anything) ----"
say ""
say "logind lid and idle policy in effect (last value wins across drop-ins):"
if command -v systemd-analyze >/dev/null 2>&1; then
    merged="$(systemd-analyze cat-config systemd/logind.conf 2>/dev/null || true)"
    for k in HandleLidSwitch HandleLidSwitchExternalPower HandleLidSwitchDocked IdleAction LidSwitchIgnoreInhibited; do
        v="$(printf '%s\n' "$merged" | sed -n "s/^[[:space:]]*$k=[[:space:]]*//p" | tail -n 1)"
        printf '  %-30s %s\n' "$k" "${v:-(unset: built-in default)}"
    done
else
    say "  systemd-analyze not found; skipped"
fi
say ""
say "sleep targets (masked is what we want):"
for t in "${TARGETS[@]}"; do printf '  %-22s %s\n' "$t" "$(systemctl is-enabled "$t" 2>&1 || true)"; done
say ""
say "sleep or idle inhibitors held right now (read-only):"
systemd-inhibit --list --no-pager 2>/dev/null | sed 's/^/  | /' || say "  (could not list)"

say ""
say "Desktop power settings of THIS admin account (read-only; INFERRED locations):"
if command -v gsettings >/dev/null 2>&1; then
    for k in sleep-inactive-ac-type sleep-inactive-battery-type; do
        val="$(gsettings get org.gnome.settings-daemon.plugins.power "$k" 2>/dev/null || true)"
        [ -z "$val" ] || say "  gsettings $k = $val"
    done
fi
say "  CANNOT BE CHANGED BY THIS SCRIPT: the idle, screen-off and suspend timers belong to the logged-in user's session."

say ""
say "Wi-Fi power save, live (read-only):"
WIFI_DEV="$(nmcli -t -f DEVICE,TYPE device status 2>/dev/null | awk -F: '$2=="wifi" {print $1; exit}' || true)"
if [ -n "$WIFI_DEV" ]; then
    if command -v iw >/dev/null 2>&1; then
        say "  $WIFI_DEV: $(iw dev "$WIFI_DEV" get power_save 2>&1 | head -n 1)"
    else
        say "  $WIFI_DEV: tool iw is not installed (package iw; 00-bootstrap installs it)"
    fi
else
    say "  no Wi-Fi device found by nmcli"
fi
say "  NetworkManager powersave settings on disk, in read order (usr/lib, run, etc; later wins):"
for d in /usr/lib/NetworkManager/conf.d /run/NetworkManager/conf.d /etc/NetworkManager/conf.d; do
    [ -d "$d" ] || continue
    grep -Hs 'powersave' "$d"/*.conf 2>/dev/null | sed 's/^/    | /' || true
done
grep -Hs 'powersave' /etc/NetworkManager/NetworkManager.conf 2>/dev/null | sed 's/^/    | /' || true
for u in tlp.service power-profiles-daemon.service system76-power.service; do
    st="$(systemctl is-active "$u" 2>/dev/null || true)"
    [ "$st" = active ] && say "    $u is ACTIVE (may change power save; check its configuration)"
done

say ""
say "Battery charge limit hardware (read-only):"
BAT_FILE=""
for f in /sys/class/power_supply/BAT*/charge_control_end_threshold; do
    [ -e "$f" ] && { BAT_FILE="$f"; break; }
done
if [ -n "$BAT_FILE" ]; then
    say "  sysfs charge limit present: ${BAT_FILE}, current value $(cat "$BAT_FILE" 2>/dev/null || echo '?')"
else
    say "  no sysfs charge limit exposed by this hardware"
fi

say ""
say "---- CHANGES ----"
if [ -d /etc/systemd/logind.conf.d ] && [ ! -L /etc/systemd/logind.conf.d ]; then
    already_ok "directory /etc/systemd/logind.conf.d"
else
    run_change "create /etc/systemd/logind.conf.d" sudo install -d -o root -g root -m 0755 -- /etc/systemd/logind.conf.d
fi
write_file "logind: closing the lid does nothing (battery, external power, docked); idle action ignore" "$LOGIND_DROPIN" root root 0644 <<'EOF'
# Written by 09-keep-awake. The runner stays on with the lid closed.
[Login]
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
HandleLidSwitchDocked=ignore
IdleAction=ignore
EOF
LOGIND_LAST="$LAST"
add_undo "sudo rm -f $LOGIND_DROPIN && sudo systemctl kill -s HUP systemd-logind.service"
if [ "$LOGIND_LAST" = done ]; then
    run_change "ask systemd-logind to re-read its configuration (SIGHUP; sessions stay)" sudo systemctl kill -s HUP systemd-logind.service
fi

for t in "${TARGETS[@]}"; do
    st="$(systemctl is-enabled "$t" 2>/dev/null || true)"
    if [ "$st" = masked ]; then
        already_ok "$t is masked"
    else
        run_change "mask $t (nothing can put the machine to sleep through it)" sudo systemctl mask "$t"
    fi
done
add_undo "sudo systemctl unmask ${TARGETS[*]}"

if [ -d /etc/NetworkManager/conf.d ]; then
    if [ -e "$NM_DROPIN_OLD" ]; then
        run_change "remove the old drop-in name that a later-sorting file can override" sudo rm -f -- "$NM_DROPIN_OLD"
    fi
    write_file "NetworkManager: Wi-Fi power saving off (wifi.powersave = 2 = disable; sorts after distribution files)" "$NM_DROPIN" root root 0644 <<'EOF'
# Written by 09-keep-awake. 2 = disable Wi-Fi power saving.
# Named zz- so it is read after any distribution file in this directory (later files win).
[connection]
wifi.powersave = 2
EOF
    NM_LAST="$LAST"
    add_undo "sudo rm -f $NM_DROPIN && sudo systemctl reload NetworkManager"
    if [ "$NM_LAST" = done ]; then
        run_change "ask NetworkManager to re-read its configuration" sudo systemctl reload NetworkManager
        say "  The new default applies when a connection is next activated. If the live check at the end"
        say "  still shows power save on, reconnect from the laptop console (not over ssh) or reboot."
    fi
else
    skip_step "Wi-Fi power save drop-in (/etc/NetworkManager/conf.d not found; is NetworkManager installed?)"
fi

LIVE_DEV=""
def_dev="$(ip -4 route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i+1); exit}}' || true)"
if [ -n "$def_dev" ] && [ -d "/sys/class/net/$def_dev/wireless" ]; then LIVE_DEV="$def_dev"; elif [ -n "${WIFI_DEV:-}" ]; then LIVE_DEV="$WIFI_DEV"; fi
if [ -n "$LIVE_DEV" ] && command -v iw >/dev/null 2>&1; then
    live_now="$(iw dev "$LIVE_DEV" get power_save 2>&1 | head -n 1 | tr 'A-Z' 'a-z')"
    case "$live_now" in
    *"power save: off"*) already_ok "live Wi-Fi power save already off on $LIVE_DEV" ;;
    *) run_change "turn Wi-Fi power save off on $LIVE_DEV right now (no disconnect; the drop-in keeps it off after reconnects and boots)" sudo iw dev "$LIVE_DEV" set power_save off ;;
    esac
    add_undo "sudo iw dev $LIVE_DEV set power_save on   (the live setting only)"
elif [ -n "$LIVE_DEV" ]; then
    say "  live power save not set: tool iw is not installed (package iw, installed by 00-bootstrap)."
fi

say ""
say "Wi-Fi profile check: a SYSTEM profile (secret stored by the system, not the user keyring) that autoconnects at boot before anyone logs in."
if ! command -v nmcli >/dev/null 2>&1; then
    skip_step "Wi-Fi profile check (nmcli not found)"
else
    if [ -z "$WIFI_CONN" ]; then
        WIFI_CONN="$(nmcli -t -f NAME,TYPE,DEVICE connection show --active 2>/dev/null | awk -F: '$2=="802-11-wireless" {print $1; exit}' || true)"
    fi
    if [ -z "$WIFI_CONN" ]; then
        say "  no active Wi-Fi connection found. Pass --wifi-connection NAME or set RA_WIFI_CONNECTION (list: nmcli -t -f NAME,TYPE connection show)."
        skip_step "Wi-Fi profile check (no connection named)"
    else
        say "  connection: $WIFI_CONN"
        ac="$(nmcli -g connection.autoconnect connection show "$WIFI_CONN" 2>/dev/null || echo '?')"
        perms="$(nmcli -g connection.permissions connection show "$WIFI_CONN" 2>/dev/null || echo '?')"
        pskf="$(nmcli -g 802-11-wireless-security.psk-flags connection show "$WIFI_CONN" 2>/dev/null || echo '?')"
        say "  connection.autoconnect = $ac"
        say "  connection.permissions = ${perms:-(empty: all users)}"
        say "  psk-flags              = $pskf   (0 = system stores the password; 1 = a user keyring does)"
        if [ "$ac" = "yes" ]; then already_ok "connection.autoconnect is yes"; else
            run_change "set the Wi-Fi profile to autoconnect" sudo nmcli connection modify "$WIFI_CONN" connection.autoconnect yes
        fi
        if [ -z "$perms" ]; then already_ok "connection.permissions is empty (not tied to one user)"; else
            run_change "make the Wi-Fi profile available to all users (clear permissions)" sudo nmcli connection modify "$WIFI_CONN" connection.permissions ""
        fi
        pps="$(nmcli -g 802-11-wireless.powersave connection show "$WIFI_CONN" 2>/dev/null || echo '?')"
        say "  802-11-wireless.powersave = $pps   (0 default, 1 ignore, 2 disable, 3 enable)"
        pps_w="$(printf '%s' "$pps" | head -n 1 | tr 'A-Z' 'a-z' | awk '{print $1}')"
        if [ "$pps_w" = "2" ] || [ "$pps_w" = "disable" ] || [ "$pps_w" = "disabled" ]; then already_ok "per-connection Wi-Fi power save is already 2 (disable)"; else
            run_change "set the Wi-Fi profile power save to disable (802-11-wireless.powersave 2; applies at the next activation, no disconnect)" sudo nmcli connection modify "$WIFI_CONN" 802-11-wireless.powersave 2
            add_undo "sudo nmcli connection modify <WIFI_CONNECTION> 802-11-wireless.powersave 0   (back to the global default)"
        fi
        if [ "$APPLY" -eq 1 ]; then perms="$(nmcli -g connection.permissions connection show "$WIFI_CONN" 2>/dev/null || echo '?')"; fi
        if [ "$pskf" = "0" ] && [ -z "$perms" ]; then
            already_ok "Wi-Fi secret is system-owned (psk-flags 0, permissions empty): no manual step needed"
        else
            say ""
            say "  ACTION FOR YOU (this script never reads, prints or writes a Wi-Fi password):"
            say "  WHY: the profile's secret is not system-owned yet (psk-flags $pskf, permissions '${perms:-empty}'). After ANY reboot"
            say "  this headless runner must rejoin Wi-Fi with nobody logged in; a per-user keyring secret is not available until that"
            say "  user logs in. Do these IN ORDER at the laptop CONSOLE, not over ssh (they drop Wi-Fi for a moment). nmcli asks for the"
            say "  password at its own prompt; you type it there:"
            say "    sudo nmcli connection delete \"<WIFI_CONNECTION>\""
            say "    sudo nmcli --ask device wifi connect \"<SSID>\" name \"<WIFI_CONNECTION>\""
            say "    sudo nmcli connection modify \"<WIFI_CONNECTION>\" connection.autoconnect yes connection.permissions \"\" 802-11-wireless-security.psk-flags 0 802-11-wireless.powersave 2"
            say "    sudo nmcli -g connection.autoconnect,connection.permissions,802-11-wireless-security.psk-flags,802-11-wireless.powersave connection show \"<WIFI_CONNECTION>\""
            say "  The last command shows four values (no password): yes, an empty line, 0 and 2. Then re-run this script."
            say "  An enterprise (802.1x) network needs its own steps; this script does not cover it."
            record SKIPPED "Wi-Fi system-wide secret: the owner types the password at the nmcli prompt (commands printed above)"
            MANUAL+=("Wi-Fi secret is not system-owned yet: run the four nmcli commands above in order at the laptop console")
        fi
    fi
fi

if [ -n "$BAT_PCT" ]; then
    if [ -z "$BAT_FILE" ]; then
        skip_step "battery charge threshold (this hardware exposes no sysfs charge limit; nothing written)"
    else
        write_file "boot-time charge limit of $BAT_PCT percent via tmpfiles.d" "$TMPFILES" root root 0644 <<EOF
# Written by 09-keep-awake. Stop charging at $BAT_PCT percent.
w $BAT_FILE - - - - $BAT_PCT
EOF
        run_change "apply the charge limit now" sudo systemd-tmpfiles --create "$TMPFILES"
        add_undo "sudo rm -f $TMPFILES ; then write 100 to $BAT_FILE (sudo tee) or reboot"
    fi
else
    say ""
    say "Battery charge threshold: not requested (off by default). Pass --battery-threshold 80 to set it if the hardware allows."
fi

say ""
say "---- VERIFY (read-only) ----"
if [ "$APPLY" -eq 1 ]; then
    merged="$(systemd-analyze cat-config systemd/logind.conf 2>/dev/null || true)"
    for k in HandleLidSwitch HandleLidSwitchExternalPower HandleLidSwitchDocked IdleAction; do
        v="$(printf '%s\n' "$merged" | sed -n "s/^[[:space:]]*$k=[[:space:]]*//p" | tail -n 1)"
        if [ "$v" = ignore ]; then say "  $k = ignore"; else fail_check "$k is '${v:-unset}', expected ignore (a later drop-in may override ours)"; fi
    done
    for t in "${TARGETS[@]}"; do
        st="$(systemctl is-enabled "$t" 2>/dev/null || true)"
        if [ "$st" = masked ]; then say "  $t masked"; else fail_check "$t is '$st', expected masked"; fi
    done
    last_file="" last_val=""
    for d in /usr/lib/NetworkManager/conf.d /run/NetworkManager/conf.d /etc/NetworkManager/conf.d; do
        [ -d "$d" ] || continue
        for f in "$d"/*.conf; do
            [ -f "$f" ] || continue
            v="$(sed -n 's/^[[:space:]]*wifi\.powersave[[:space:]]*=[[:space:]]*\([0-9]\).*/\1/p' "$f" | tail -n 1)"
            if [ -n "$v" ]; then last_file="$f" last_val="$v"; fi
        done
    done
    say "  global wifi.powersave from files: ${last_val:-unset} (last set by ${last_file:-nothing})"
    if [ "$last_val" = 2 ]; then record OK "verified: the last file setting wifi.powersave sets 2"; else
        warn_check "a file read after ours sets wifi.powersave to '${last_val:-unset}' (${last_file:-none}); check that file or NetworkManager.conf"
    fi
    VDEV="${LIVE_DEV:-${WIFI_DEV:-}}"
    if [ -n "$VDEV" ] && command -v iw >/dev/null 2>&1; then
        ps="$(iw dev "$VDEV" get power_save 2>&1 | head -n 1 | tr 'A-Z' 'a-z')"
        say "  live Wi-Fi: $ps"
        case "$ps" in
        *"power save: off"*) record OK "verified: Wi-Fi power save is off (live)" ;;
        *) warn_check "Wi-Fi power save still reads on or unreadable on $VDEV (reconnect at the laptop console: sudo iw dev $VDEV set power_save off)" ;;
        esac
    else
        say "  live Wi-Fi power save not verifiable here (no Wi-Fi device, or tool iw missing)"
    fi
    say "  The REAL proof is a reboot test: after the next reboot run 'iw dev <interface> get power_save'; it must read off."
    say "  The decisive test: with the main machine connected, close the lid and ssh in again after a minute."
else
    say "  (dry run: nothing changed, so nothing to verify; apply mode verifies the live state)"
fi

say ""
say "================ READ THIS: lid-closed operation ================"
say "THERMAL AND AIRFLOW: a closed laptop under sustained load runs hot. Use a stand or a vertical dock so air reaches the"
say "vents, keep it off soft surfaces. Check temperatures (read-only):"
say "    for z in /sys/class/thermal/thermal_zone*; do printf '%s %s C\\n' \"\$(cat \$z/type)\" \"\$((\$(cat \$z/temp)/1000))\"; done"
say "Fewer CPUs per job, or a pause between big jobs, is the fix if it throttles (sustained readings above about 90 C; INFERRED threshold)."
say ""
say "REBOOTS: with full-disk encryption the laptop waits at the passphrase prompt after ANY reboot, power cut or crash,"
say "and stays offline until someone types it at the keyboard. Avoid unplanned reboots:"
auto="$(apt-config dump 2>/dev/null | sed -n 's/^Unattended-Upgrade::Automatic-Reboot "\(.*\)";/\1/p' | head -n 1)"
say "  - unattended-upgrades Automatic-Reboot is currently: ${auto:-unset (default false)}. It must be false."
say "  - kernel and libc updates install but only take effect at the next reboot; check /var/run/reboot-required and reboot when you are at the laptop."
if [ "${#MANUAL[@]}" -gt 0 ]; then
    say ""
    say "MANUAL STEPS (warnings, not failures; the run continues):"
    for m in "${MANUAL[@]}"; do say "MANUAL-STEP: $m"; done
fi
finish
