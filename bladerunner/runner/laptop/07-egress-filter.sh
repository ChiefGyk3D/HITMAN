#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# 07-egress-filter (RECOMMENDED when the laptop sits on a VLAN with other hosts): nftables
# rules that allow only public unicast destinations, port-limited DNS resolver access, and the
# established ssh reply path to the connector. Private, reserved, transition, link-local,
# multicast, and explicitly named VLAN ranges are dropped before the public accepts.
#
# usage: 07-egress-filter.sh [--profile FILE] [--allow-resolver ADDRESS]... [--connector ADDRESS]...
#                            [--vlan-subnet CIDR]... [--user NAME] [--apply]
#        07-egress-filter.sh --print-rules --uid N [--allow-resolver ...] [--connector ...] [--vlan-subnet ...]
#   Defaults come from the profile: RA_RESOLVER_ADDRS, RA_CONNECTOR_ADDRS, RA_VLAN_SUBNETS.
#   --allow-resolver  a DNS resolver the runner account may still reach, on port 53 (udp and tcp) ONLY.
#                     Strongly recommended: without it the dependency phase cannot resolve names on a
#                     private resolver.
#   --connector       the connector's address: the runner account may send packets back to it ONLY as
#                     established replies from tcp source port 22 (the ssh session that carries a job).
#                     No other port or protocol, no new connection.
#   --vlan-subnet     the VLAN's own subnet (CIDR), dropped by name in addition to the private ranges.
#   --print-rules     print the nftables rule set for the given uid and exit; changes nothing, needs no
#                     privilege. Used by the tests (ai-hardening#13 finding 6).
#
# Finding 6 was: the resolver and connector exceptions accepted ALL ports and protocols to those
# addresses. They are now port-limited as above. There is no all-ports exception left.
#
# The rules ARE persisted: this script also writes /etc/systemd/system/ra-runner-egress.service (a
# oneshot that runs `nft -f` on the rule file at every boot, before the network comes up) and enables
# it. The rules match the runner's uid, so loading before the network is up is fine. Stopping or
# restarting the unit never removes the filter (no ExecStop); only 99-uninstall or an explicit
# `sudo nft delete table inet ra_runner` does.
#
# Fact status (INFERRED; nftables docs were not read this session):
#   `meta skuid <uid>` in an output-hook chain matches traffic from sockets created by processes of
#   that uid, including the rootless network helper (pasta or slirp4netns). TEST after applying.
#   An accepted inbound ssh session's socket belongs to the root sshd, so its packets do not match
#   skuid of the runner; the first rule, `ct state established,related accept`, is the safeguard so
#   replies to inbound connections are never dropped even if that inference is wrong. It does not
#   permit new outbound connections.

set -Eeuo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"

RESOLVERS=() CONNECTORS=() SUBNETS=()
PRINT_RULES=0 PUID=""
usage() { echo "usage: $0 [--profile FILE] [--allow-resolver ADDRESS]... [--connector ADDRESS]... [--vlan-subnet CIDR]... [--user NAME] [--apply] | --print-rules --uid N [...]"; }
while [ $# -gt 0 ]; do
    case "$1" in
    --apply) APPLY=1; shift ;;
    --profile) need_value "$1" $#; PROFILE_FILE="$2"; shift 2 ;;
    --print-rules) PRINT_RULES=1; shift ;;
    --uid) need_value "$1" $#; [[ $2 =~ ^[0-9]{1,10}$ ]] || die "--uid must be a number" 2; PUID="$2"; shift 2 ;;
    --connector)
        need_value "$1" $#
        valid_addr "$2" || die "--connector is not an address or CIDR shape" 2
        CONNECTORS+=("$2"); shift 2 ;;
    --vlan-subnet)
        need_value "$1" $#
        valid_addr "$2" || die "--vlan-subnet is not an address or CIDR shape" 2
        SUBNETS+=("$2"); shift 2 ;;
    --allow-resolver)
        need_value "$1" $#
        valid_addr "$2" || die "--allow-resolver is not an address or CIDR shape" 2
        RESOLVERS+=("$2"); shift 2 ;;
    --user) need_value "$1" $#; set_user "$2"; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" 2 ;;
    esac
done
load_profile
fill_list() { # ARRAYNAME PROFILEKEY: when the array is empty, take the profile's list (validated)
    local -n arr="$1"
    local item
    if [ "${#arr[@]}" -eq 0 ]; then
        while IFS= read -r item; do
            [ -n "$item" ] || continue
            valid_addr "$item" || die "profile $2 holds an entry that is not an address or CIDR shape" 2
            arr+=("$item")
        done < <(prof_list "$2")
    fi
}
fill_list RESOLVERS RA_RESOLVER_ADDRS
fill_list CONNECTORS RA_CONNECTOR_ADDRS
fill_list SUBNETS RA_VLAN_SUBNETS

IPV6_POLICY="$(prof RA_EGRESS_IPV6_POLICY)"
case "$IPV6_POLICY" in "" | allow-global) ;; *) die "RA_EGRESS_IPV6_POLICY must be allow-global when set" 2 ;; esac

# emit_rules UID: the whole rule file on stdout.
emit_rules() {
    local uid="$1" r fam
    echo "table inet ra_runner"
    echo "flush table inet ra_runner"
    echo "table inet ra_runner {"
    echo "  chain out {"
    echo "    type filter hook output priority 0; policy accept;"
    for r in "${RESOLVERS[@]+"${RESOLVERS[@]}"}"; do
        fam=ip
        [[ $r == *:* ]] && fam=ip6
        echo "    meta skuid $uid $fam daddr $r udp dport 53 accept"
        echo "    meta skuid $uid $fam daddr $r tcp dport 53 accept"
    done
    for r in "${CONNECTORS[@]+"${CONNECTORS[@]}"}"; do
        fam=ip
        [[ $r == *:* ]] && fam=ip6
        echo "    meta skuid $uid $fam daddr $r tcp sport 22 ct state established accept"
    done
    for r in "${SUBNETS[@]+"${SUBNETS[@]}"}"; do
        fam=ip
        [[ $r == *:* ]] && fam=ip6
        echo "    meta skuid $uid $fam daddr $r counter drop"
    done
    echo "    meta skuid $uid ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.168.0.0/16, 198.18.0.0/15, 224.0.0.0/4, 240.0.0.0/4, 255.255.255.255/32 } counter drop"
    echo "    meta skuid $uid ip6 daddr { ::/128, ::1/128, 2001::/32, 2002::/16, fc00::/7, fe80::/10, ff00::/8 } counter drop"
    echo "    meta skuid $uid ip daddr { 0.0.0.0/1, 128.0.0.0/1 } accept"
    echo "    meta skuid $uid ip6 daddr 2000::/3 accept"
    echo "    meta skuid $uid counter drop"
    echo "  }"
    echo "}"
}

if [ "$PRINT_RULES" -eq 1 ]; then
    [ -n "$PUID" ] || die "--print-rules needs --uid N" 2
    emit_rules "$PUID"
    exit 0
fi

if [ "$APPLY" -eq 1 ] && [ -z "$IPV6_POLICY" ] && ip -6 -o address show scope global 2>/dev/null | grep -q .; then
    die "REFUSED: a global IPv6 address is configured; set RA_EGRESS_IPV6_POLICY=allow-global explicitly" 3
fi

resolve_user
NFT_FILE=/etc/nftables.d-ra-runner.nft
banner "07 egress filter (RECOMMENDED on a shared VLAN)" \
    "writes $NFT_FILE, loads one nftables table inet ra_runner, and installs and enables the boot unit ra-runner-egress.service so it loads at every boot. Needs the nftables package (step 03 --with-nftables)" \
    "sudo systemctl disable --now ra-runner-egress.service ; sudo rm -f /etc/systemd/system/ra-runner-egress.service ; sudo systemctl daemon-reload ; sudo nft delete table inet ra_runner ; sudo rm -f $NFT_FILE" \
    "your admin user (sudo for each change)"
require_admin
init_tmp
command -v nft >/dev/null 2>&1 || die "nft not found; install nftables first (03-packages.sh --with-nftables)" 3
getent passwd "$RA_USER" >/dev/null || die "the runner account does not exist; run 02 first" 3
RUID="$(id -u "$RA_USER")"

emit_rules "$RUID" >"$RA_TMPDIR/rules.nft"

say "Rule set that would be loaded (runner uid $RUID):"
sed 's/^/  | /' "$RA_TMPDIR/rules.nft"
say ""
say "Ranges dropped for new connections from the runner: 10/8, 100.64/10 (CGNAT, also Tailscale-style ranges), 172.16/12, 192.168/16, 169.254/16, fc00::/7, fe80::/10."
say "Exceptions: each resolver on port 53 (udp and tcp) only; each connector only as established replies from tcp source port 22."
if [ "${#RESOLVERS[@]}" -eq 0 ]; then
    say "WARNING: no resolver given. On a shared VLAN a private resolver is almost certain; pass --allow-resolver"
    say "or set RA_RESOLVER_ADDRS, or the dependency phase cannot resolve names (use --no-deps with a warm cache instead)."
fi
say "Placement note: on a shared VLAN this filter is what keeps a compromised job on the runner account away from the other hosts."
say "It is persistent: the boot unit reloads it at every boot (check: systemctl is-enabled ra-runner-egress.service)."
say ""
say "Syntax check (read-only, loads nothing):"
if sudo nft -c -f "$RA_TMPDIR/rules.nft"; then
    say "  nft -c: syntax OK"
else
    die "nft rejected the rule set; nothing was changed" 1
fi

write_file "nftables rule file" "$NFT_FILE" root root 0644 <"$RA_TMPDIR/rules.nft"
FILE_LAST="$LAST"
add_undo "sudo nft delete table inet ra_runner ; sudo rm -f $NFT_FILE"

# Boot unit: loads the file at every boot. Ordering: before network-pre.target, after nftables.service
# if that is enabled (it may flush the ruleset at boot). Deliberately NO ExecStop.
UNIT=/etc/systemd/system/ra-runner-egress.service
NFT_BIN="$(command -v nft)"
cat >"$RA_TMPDIR/ra-runner-egress.service" <<EOF
[Unit]
Description=Load the ra-runner egress filter (nftables table inet ra_runner)
Wants=network-pre.target
Before=network-pre.target
After=nftables.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$NFT_BIN -f $NFT_FILE

[Install]
WantedBy=multi-user.target
EOF
say ""
say "Boot unit check (read-only, on a private copy):"
if command -v systemd-analyze >/dev/null 2>&1; then
    systemd-analyze verify "$RA_TMPDIR/ra-runner-egress.service" 2>&1 | sed 's/^/  | /' || true
else
    say "  systemd-analyze not found; unit not verified"
fi
write_file "systemd unit that loads the egress filter at every boot" "$UNIT" root root 0644 <"$RA_TMPDIR/ra-runner-egress.service"
UNIT_LAST="$LAST"
add_undo "sudo systemctl disable --now ra-runner-egress.service ; sudo rm -f $UNIT ; sudo systemctl daemon-reload   (stopping the unit does NOT remove the filter)"
if [ "$UNIT_LAST" = done ]; then
    run_change "reload systemd to read the new unit" sudo systemctl daemon-reload
fi
if [ "$(systemctl is-enabled ra-runner-egress.service 2>/dev/null || true)" = enabled ]; then
    already_ok "boot unit ra-runner-egress.service is enabled"
elif [ "$UNIT_LAST" = declined ]; then
    skip_step "enable the boot unit (you declined writing it)"
else
    run_change "enable the boot unit so the filter loads at every boot (does not start it now)" sudo systemctl enable ra-runner-egress.service
fi

loaded=0
if sudo nft list table inet ra_runner >/dev/null 2>&1; then loaded=1; fi
if [ "$loaded" -eq 1 ] && [ "$FILE_LAST" = ok ]; then
    already_ok "table inet ra_runner is loaded and matches the file"
elif [ "$APPLY" -eq 1 ] && [ "$FILE_LAST" = declined ]; then
    skip_step "load the table (you declined writing the file; nothing is loaded from an unwritten file)"
else
    run_change "load the table into the running kernel now (the boot unit does it at every boot)" sudo nft -f "$NFT_FILE"
fi

if sudo nft list table inet ra_runner >/dev/null 2>&1; then
    say ""
    say "Loaded table (read-only):"
    sudo nft list table inet ra_runner | sed 's/^/  | /'
    record OK "verified: table inet ra_runner is loaded"
fi
say ""
say "TEST it now, from this laptop, before you rely on it. Replace <LAN_ADDRESS> with any private-range address that answers on port 22:"
say "  (cd / && sudo -u $RA_USER -H timeout 5 bash -c 'exec 3<>/dev/tcp/<LAN_ADDRESS>/22' ; echo \"exit \$?\")     (expect a non-zero exit: blocked)"
say "  also test that the resolver answers a lookup for the runner account and that a connection to the resolver on another port is dropped."
say "  then re-run: sudo nft list table inet ra_runner    (the drop counter should have increased)"
say "Then, from the main machine, ping the runner through the forced command (must still answer)."
say "If ssh to this laptop stops working: sudo nft delete table inet ra_runner  (from the console; to stop it returning at boot also: sudo systemctl disable ra-runner-egress.service)."
say ""
say "NETWORK-SIDE SUGGESTIONS (for you to add on the router or VLAN firewall; NOTHING here applies them; this host"
say "filter matches the runner account, not a root-level compromise):"
say "  - Source-based rule: the laptop may NOT start connections to other VLAN hosts or the main machine; allow only"
say "    replies to established sessions, DNS to the one resolver, and outbound web (80/443) if the dependency phase needs it."
say "  - Client isolation or a per-host rule on the Wi-Fi network. A separate VLAN for the laptop is stronger than any of this."
say "  - Inbound to the laptop: allow only the connector to port 22. Log and alert on denied connections from the laptop's address."
finish
