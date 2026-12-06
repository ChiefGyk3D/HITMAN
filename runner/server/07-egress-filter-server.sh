#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Configure through environment variables (space-separated lists):
# RA_RUNNER_UID: required numeric UID of the dedicated runner account.
# RA_HOST_ADDRS: required complete list of host IPv4/IPv6 addresses (no CIDRs).
# RA_OLLAMA_PORTS: TCP/UDP ports, default 11434 11435.
# RA_PRIVATE_RANGES: additional blocked ranges, default RFC1918.
# RA_RESOLVER_ADDRS: DNS servers allowed only on TCP/UDP port 53 (default empty).
# RA_CONNECTOR_ADDRS: established TCP source-port 22 replies (default empty).
# The laptop policy permits public unicast generally, including package and GitHub endpoints.
# --apply loads and persists the filter; --check verifies that its table is loaded.
# ACCEPTANCE TEST: after --apply, as the runner account in rootless podman on
# the real host, verify connections fail to host loopback, the host own address
# on Ollama ports using TCP and UDP, a private-range address, and IPv6 variants
# of these cases. Verify a connection to a public address works. The filter is
# not accepted until all pass.
# Configure the runner unit with ExecStartPre=<this script> --check.
# RA_NFT_FILE, RA_SYSTEMD_UNIT, RA_RUNNER_SERVICE and RA_IP_CMD override paths or commands.
# Tests only: RA_TEST_TRUST_ANCHOR limits the directory walk in a non-root or
# user namespace; RA_TEST_ALLOW_NONROOT_OWNER=1 permits the current owner only
# when the process is non-root.
set -Eeuo pipefail
apply=0 check=0
case "${1:-}" in '') ;; --apply) apply=1 ;; --check) check=1 ;; *) echo 'usage: 07-egress-filter-server.sh [--apply|--check]' >&2; exit 2 ;; esac
[ "$#" -le 1 ] || exit 2
RA_IP_CMD=${RA_IP_CMD:-ip}
RA_NFT_FILE=${RA_NFT_FILE:-/etc/ra-ci/egress-server.nft}
RA_SYSTEMD_UNIT=${RA_SYSTEMD_UNIT:-/etc/systemd/system/ra-ci-egress.service}
RA_NFT_REF=${RA_NFT_REF:-${RA_NFT_FILE}.ref}
RA_RUNNER_SERVICE=${RA_RUNNER_SERVICE:-ra-runner.service}
[[ $RA_RUNNER_SERVICE =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.@:-]*\.service$ && $RA_RUNNER_SERVICE != *..* ]] || { echo 'invalid runner service name' >&2; exit 2; }
if [ "$check" -eq 0 ] && ! ipv6_global=$("$RA_IP_CMD" -6 -o address show scope global); then
    echo 'ERROR: could not inspect global IPv6 addresses' >&2
    [ "$apply" -eq 0 ] || exit 3
elif [ "$check" -eq 0 ] && [ -n "$ipv6_global" ] && [ "${RA_ALLOW_GLOBAL_IPV6:-0}" != 1 ]; then
    if [ "$apply" -eq 1 ]; then
        echo 'REFUSED: a global IPv6 address is configured; set RA_ALLOW_GLOBAL_IPV6=1 to override' >&2
        exit 3
    fi
    echo 'WARN: a global IPv6 address is configured; apply will refuse without RA_ALLOW_GLOBAL_IPV6=1' >&2
fi
[ -n "${RA_RUNNER_UID:-}" ] || { echo "RA_RUNNER_UID is required" >&2; exit 2; }
[ -n "${RA_HOST_ADDRS:-}" ] || { echo "RA_HOST_ADDRS is required" >&2; exit 2; }
RA_OLLAMA_PORTS=${RA_OLLAMA_PORTS-'11434 11435'}
RA_PRIVATE_RANGES=${RA_PRIVATE_RANGES-'10.0.0.0/8 172.16.0.0/12 192.168.0.0/16'}
RA_RESOLVER_ADDRS=${RA_RESOLVER_ADDRS:-}
RA_CONNECTOR_ADDRS=${RA_CONNECTOR_ADDRS:-}
# Validate before interpolating any configuration into nft input.
python3 - "$RA_RUNNER_UID" "$RA_HOST_ADDRS" "$RA_OLLAMA_PORTS" "$RA_PRIVATE_RANGES" "$RA_RESOLVER_ADDRS" "$RA_CONNECTOR_ADDRS" <<'PY' || exit 2
import ipaddress, sys
try:
    uid, hosts, ports, private, resolvers, connectors = sys.argv[1:]
    if not uid.isascii() or not uid.isdecimal() or not 0 < int(uid) < 4294967295:
        raise ValueError('invalid runner UID')
    for name, value in (('RA_HOST_ADDRS', hosts), ('RA_OLLAMA_PORTS', ports), ('RA_PRIVATE_RANGES', private)):
        if not value.split(): raise ValueError(f'{name} must contain at least one entry')
    for host in hosts.split(): ipaddress.ip_address(host)
    for port in ports.split():
        if not port.isascii() or not port.isdecimal() or not 1 <= int(port) <= 65535: raise ValueError('invalid port')
    for group in (private, resolvers, connectors):
        for addr in group.split(): ipaddress.ip_network(addr, strict=False)
except ValueError as exc:
    print(f'invalid configuration: {exc}', file=sys.stderr)
    sys.exit(2)
PY
read -r -a hosts <<< "${RA_HOST_ADDRS//$'\n'/ }"
read -r -a ports <<< "${RA_OLLAMA_PORTS//$'\n'/ }"
read -r -a ranges <<< "${RA_PRIVATE_RANGES//$'\n'/ }"
read -r -a resolvers <<< "${RA_RESOLVER_ADDRS//$'\n'/ }"
read -r -a connectors <<< "${RA_CONNECTOR_ADDRS//$'\n'/ }"
family() { if [[ $1 == *:* ]]; then printf ip6; else printf ip; fi; }
emit_rules() {
    local r joined
    printf 'table inet ra_ci_egress {\n  chain out {\n    type filter hook output priority 0; policy accept;\n'
    # Only exact loopback addresses may bypass the loopback drop for DNS.
    for r in "${resolvers[@]}"; do
        if python3 - "$r" <<'PYADDR'
import ipaddress, sys
try:
    addr = ipaddress.ip_address(sys.argv[1])
    sys.exit(0 if addr.is_loopback else 1)
except ValueError:
    sys.exit(1)
PYADDR
        then
            printf '    meta skuid %s %s daddr %s udp dport 53 accept\n' "$RA_RUNNER_UID" "$(family "$r")" "$r"
            printf '    meta skuid %s %s daddr %s tcp dport 53 accept\n' "$RA_RUNNER_UID" "$(family "$r")" "$r"
        fi
    done
    printf '    meta skuid %s oifname "lo" drop\n' "$RA_RUNNER_UID"
    for r in "${hosts[@]}"; do printf '    meta skuid %s %s daddr %s drop\n' "$RA_RUNNER_UID" "$(family "$r")" "$r"; done
    joined=$(IFS=', '; echo "${ports[*]// /, }")
    # IFS joins with its first character; add spaces for readable nft syntax.
    joined=${joined//,/", "}
    printf '    meta skuid %s meta l4proto { tcp, udp } th dport { %s } drop\n' "$RA_RUNNER_UID" "$joined"
    for r in "${resolvers[@]}"; do
        printf '    meta skuid %s %s daddr %s udp dport 53 accept\n' "$RA_RUNNER_UID" "$(family "$r")" "$r"
        printf '    meta skuid %s %s daddr %s tcp dport 53 accept\n' "$RA_RUNNER_UID" "$(family "$r")" "$r"
    done
    for r in "${connectors[@]}"; do printf '    meta skuid %s %s daddr %s tcp sport 22 ct state established accept\n' "$RA_RUNNER_UID" "$(family "$r")" "$r"; done
    for r in "${ranges[@]}"; do printf '    meta skuid %s %s daddr %s counter drop\n' "$RA_RUNNER_UID" "$(family "$r")" "$r"; done
    printf '    meta skuid %s ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.168.0.0/16, 198.18.0.0/15, 224.0.0.0/4, 240.0.0.0/4, 255.255.255.255/32 } counter drop\n' "$RA_RUNNER_UID"
    printf '    meta skuid %s ip6 daddr { ::/128, ::1/128, 2001::/32, 2002::/16, fc00::/7, fe80::/10, ff00::/8 } counter drop\n' "$RA_RUNNER_UID"
    printf '    meta skuid %s ip daddr { 0.0.0.0/1, 128.0.0.0/1 } accept\n' "$RA_RUNNER_UID"
    printf '    meta skuid %s ip6 daddr 2000::/3 accept\n' "$RA_RUNNER_UID"
    printf '    meta skuid %s counter drop\n  }\n}\n' "$RA_RUNNER_UID"
}
rules=$(emit_rules)
config_hash=$(python3 - "$RA_RUNNER_UID" "$RA_HOST_ADDRS" "$RA_OLLAMA_PORTS" "$RA_PRIVATE_RANGES" "$RA_RESOLVER_ADDRS" "$RA_CONNECTOR_ADDRS" <<'PYHASH'
import hashlib, json, sys
print(hashlib.sha256(json.dumps([v.split() for v in sys.argv[1:]], separators=(',', ':')).encode()).hexdigest()[:16])
PYHASH
)
normalize_listing() {
    python3 -c 'import re,sys; s=sys.stdin.read(); s=re.sub(r"counter packets [0-9]+ bytes [0-9]+", "counter", s); print("\n".join(" ".join(line.split()) for line in s.splitlines() if line.strip()))'
}
# Host root must always validate all ancestors. Do not trust an environment
# override when the initial user namespace has the identity UID map.
trust_anchor=/
if [ -n "${RA_TEST_TRUST_ANCHOR:-}" ]; then
    if [ "$(id -u)" -ne 0 ] || ! awk 'NR == 1 { exit !($1 == 0 && $2 == 0 && $3 == 4294967295) }' /proc/self/uid_map; then
        trust_anchor=$RA_TEST_TRUST_ANCHOR
    else
        echo 'WARN: RA_TEST_TRUST_ANCHOR ignored for host root' >&2
    fi
fi
trusted_paths() {
    python3 - "$trust_anchor" "${RA_TEST_ALLOW_NONROOT_OWNER:-0}" "$@" <<'PYTRUST'
import os, stat, subprocess, sys
anchor, allow, mode, *paths = sys.argv[1:]
try:
    if not os.path.isabs(anchor) or os.path.normpath(anchor) != anchor:
        raise ValueError('invalid trust anchor')
    owner = os.geteuid() if allow == '1' and os.geteuid() != 0 else 0
    for path in paths:
        if not os.path.isabs(path) or os.path.normpath(path) != path:
            raise ValueError('invalid persistence path')
        directory = os.path.dirname(path)
        if os.path.commonpath((anchor, directory)) != anchor:
            raise ValueError('path outside trust anchor')
        parts = []
        while True:
            parts.append(directory)
            if directory == anchor: break
            directory = os.path.dirname(directory)
        for directory in reversed(parts):
            try: info = os.lstat(directory)
            except FileNotFoundError:
                if mode != 'apply': raise
                subprocess.run(['install', '-d', '-o', 'root', '-g', 'root', '-m', '0755', directory], check=True)
                info = os.lstat(directory)
            if not stat.S_ISDIR(info.st_mode) or info.st_uid != owner or info.st_mode & 0o022:
                raise ValueError('untrusted directory: ' + directory)
        if mode == 'apply':
            try: info = os.lstat(path)
            except FileNotFoundError: continue
            if not stat.S_ISREG(info.st_mode) or info.st_uid != owner:
                raise ValueError('untrusted target: ' + path)
except (OSError, ValueError, subprocess.CalledProcessError) as exc:
    print('untrusted persistence path: ' + str(exc), file=sys.stderr)
    sys.exit(1)
PYTRUST
}
# Compare each accept against the required drops generated from this configuration.
# Explicit resolver and connector exceptions are the only early accepts allowed.
check_order() {
    python3 - "$RA_RUNNER_UID" "$RA_HOST_ADDRS" "$RA_OLLAMA_PORTS" "$RA_PRIVATE_RANGES" "$RA_RESOLVER_ADDRS" "$RA_CONNECTOR_ADDRS" "$1" <<'PYORDER'
import ipaddress, re, sys
uid, hosts, ports, private, resolvers, connectors, candidate = sys.argv[1:]
allowed = set()
for addr in resolvers.split():
    family = 'ip6' if ':' in addr else 'ip'
    for proto in ('udp', 'tcp'):
        allowed.add(f'meta skuid {uid} {family} daddr {addr} {proto} dport 53 accept')
for addr in connectors.split():
    family = 'ip6' if ':' in addr else 'ip'
    allowed.add(f'meta skuid {uid} {family} daddr {addr} tcp sport 22 ct state established accept')

def entries(text):
    text = text.strip()
    return [x.strip() for x in text[1:-1].split(',')] if text.startswith('{') and text.endswith('}') else [text]

def networks(value):
    result = []
    for item in entries(value):
        if '-' in item:
            first, last = (ipaddress.ip_address(x.strip()) for x in item.split('-', 1))
            result.extend(ipaddress.summarize_address_range(first, last))
        else:
            result.append(ipaddress.ip_network(item, strict=False))
    return result

# Validate the complete structure before considering rule semantics.
lines = [' '.join(line.split()) for line in candidate.splitlines() if line.strip()]
if (len(lines) < 5 or lines[0] != 'table inet ra_ci_egress {'
        or lines[1] != 'chain out {'
        or lines[2] not in ('type filter hook output priority 0; policy accept;',
                            'type filter hook output priority filter; policy accept;')
        or lines[-2:] != ['}', '}']
        or any(re.match(r'chain\s', line) for line in lines[3:])):
    print('unsafe egress chain structure', file=sys.stderr)
    sys.exit(1)

value = r'(\{[^}]*\}|[^ ]+)'
prefix = f'meta skuid {uid} '
dropped = {4: [], 6: []}
dropped_ports = set()
loopback = False
for raw in candidate.splitlines():
    line = ' '.join(raw.split())
    line = re.sub(r'counter packets [0-9]+ bytes [0-9]+', 'counter', line)
    if not line.startswith(prefix):
        continue
    body = line[len(prefix):]
    recognized_drop = False
    if body.endswith(' drop'):
        body = body[:-5].removesuffix(' counter')
        if body == 'oifname "lo"':
            loopback = True
            recognized_drop = True
        match = re.fullmatch(r'(ip6?) daddr ' + value, body)
        if match:
            try:
                parsed = networks(match.group(2))
                if all(network.version == (6 if match.group(1) == 'ip6' else 4) for network in parsed):
                    recognized_drop = True
                for network in parsed:
                    if network.version == (6 if match.group(1) == 'ip6' else 4):
                        dropped[network.version].append(network)
            except ValueError:
                pass
        match = re.fullmatch(r'meta l4proto ' + value + r' th dport ' + value, body)
        if match and set(entries(match.group(1))) in ({'tcp', 'udp'}, {'6', '17'}):
            try:
                parsed_ports = [int(x) for x in entries(match.group(2))]
                if all(0 <= port <= 65535 for port in parsed_ports):
                    dropped_ports.update(parsed_ports)
                    recognized_drop = True
            except ValueError:
                pass
    if not recognized_drop and line not in allowed:
        collapsed = {v: list(ipaddress.collapse_addresses(nets)) for v, nets in dropped.items()}
        def covered(net):
            return any(net.subnet_of(n) for n in collapsed[net.version])
        if not (loopback and all(covered(ipaddress.ip_network(x, strict=False)) for x in hosts.split())
                and set(map(int, ports.split())) <= dropped_ports
                and all(covered(ipaddress.ip_network(x, strict=False)) for x in private.split())):
            print('unsafe early runner rule: ' + line, file=sys.stderr)
            sys.exit(1)
PYORDER
}
if [ "$check" -eq 1 ]; then
    trusted_paths check "$RA_NFT_REF" || exit 1
    live=$(nft -n list table inet ra_ci_egress | normalize_listing) || exit 1
    check_order "$rules" && check_order "$live" || exit 1
    python3 - "$RA_NFT_REF" "$config_hash" "$RA_RUNNER_UID" "$RA_HOST_ADDRS" "$RA_OLLAMA_PORTS" "$live" <<'PYCOMPARE'
import ipaddress, os, stat, re, sys
path, digest, uid, hosts, ports, live = sys.argv[1:]
try:
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    info = os.fstat(fd)
    owner = os.geteuid() if os.environ.get('RA_TEST_ALLOW_NONROOT_OWNER') == '1' and os.geteuid() != 0 else 0
    if not stat.S_ISREG(info.st_mode) or info.st_uid != owner or info.st_mode & 0o022:
        os.close(fd)
        raise ValueError('untrusted reference')
    with os.fdopen(fd, encoding='utf-8') as f:
        header = f.readline().rstrip('\n')
        reference = f.read().rstrip('\n')
    lines = live.splitlines()
    rules = [line for line in lines if line not in ('}',) and not line.startswith(('table ', 'chain ', 'type '))]
    if header != '# config-sha256: ' + digest or reference != live:
        raise ValueError('reference mismatch')
    if not any(re.search(r'\btype filter hook output\b', line) for line in lines):
        raise ValueError('missing output hook')
    if not rules or any(not re.search(r'\bmeta skuid ' + re.escape(uid) + r'\b', line) for line in rules):
        raise ValueError('unscoped rule')
    if not re.fullmatch(r'meta skuid ' + re.escape(uid) + r'(?: counter(?: packets [0-9]+ bytes [0-9]+)?)? drop', rules[-1]):
        raise ValueError('missing final drop')
    drops = [line for line in rules if re.search(r'\bdrop$', line)]
    for host in hosts.split():
        addr = ipaddress.ip_address(host)
        found = False
        for line in drops:
            m = re.search(r'\b(?:ip|ip6) daddr (\{[^}]+\}|[^ ]+)', line)
            if m:
                for token in m.group(1).strip('{} ').split(','):
                    try:
                        if addr in ipaddress.ip_network(token.strip(), strict=False): found = True
                    except ValueError: pass
        if not found: raise ValueError('missing host drop')
    for port in ports.split():
        if not any(re.search(r'\bdport (?:\{[^}]*\b' + re.escape(port) + r'\b[^}]*\}|' + re.escape(port) + r'\b)', line) for line in drops):
            raise ValueError('missing port drop')
except (OSError, UnicodeError, ValueError):
    sys.exit(1)
PYCOMPARE
    exit $?
fi
printf '%s\n' "$rules"
if command -v nft >/dev/null 2>&1; then
    if [ "$apply" -eq 1 ]; then
        nft_bin=$(command -v nft)
        for path in "$RA_NFT_FILE" "$RA_NFT_REF" "$RA_SYSTEMD_UNIT" "$nft_bin"; do
            [[ $path == /* && $path != *[[:space:][:cntrl:]\"\']* && /$path/ != */../* && ${path##*/} != -* ]] || { echo 'invalid unit path' >&2; exit 2; }
        done
        [[ ${RA_SYSTEMD_UNIT##*/} == *.service ]] || { echo 'invalid unit filename' >&2; exit 2; }
        check_order "$rules" || exit 2
        trusted_paths apply "$RA_NFT_FILE" "$RA_NFT_REF" "$RA_SYSTEMD_UNIT" || exit 2
        # Persist a reloadable ruleset and boot unit using same-directory renames.
        tmp_rules=$(mktemp "${RA_NFT_FILE}.XXXXXX")
        tmp_unit=$(mktemp "${RA_SYSTEMD_UNIT}.XXXXXX")
        tmp_batch=$(mktemp "${RA_NFT_FILE}.XXXXXX")
        tmp_ref=$(mktemp "${RA_NFT_REF}.XXXXXX")
        trap 'rm -f -- "$tmp_rules" "$tmp_unit" "$tmp_batch" "$tmp_ref"' EXIT
        { printf 'table inet ra_ci_egress\nflush table inet ra_ci_egress\n'; printf '%s\n' "$rules"; } >"$tmp_rules"
        if nft list table inet ra_ci_egress >/dev/null 2>&1; then
            printf 'delete table inet ra_ci_egress\n' >"$tmp_batch"
        fi
        printf '%s\n' "$rules" >>"$tmp_batch"
        nft -c -f "$tmp_batch"
        cat >"$tmp_unit" <<EOF
[Unit]
Description=Load the runner egress filter
Wants=network-pre.target
Before=network-pre.target
After=nftables.service
Before=network-online.target
Before=$RA_RUNNER_SERVICE

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$nft_bin -f $RA_NFT_FILE

[Install]
WantedBy=multi-user.target
EOF
        chmod 0644 "$tmp_rules" "$tmp_unit"
        chown root:root "$tmp_rules" "$tmp_unit"
        # Preserve each existing file in its trusted directory until capture succeeds.
        backup_rules=$(mktemp "${RA_NFT_FILE}.XXXXXX")
        backup_ref=$(mktemp "${RA_NFT_REF}.XXXXXX")
        backup_unit=$(mktemp "${RA_SYSTEMD_UNIT}.XXXXXX")
        rm -f -- "$backup_rules" "$backup_ref" "$backup_unit"
        had_rules=0 had_ref=0 had_unit=0 installed_rules=0 installed_unit=0 installed_ref=0
        rollback() {
            [ "$had_rules" = 0 ] || mv -f -- "$backup_rules" "$RA_NFT_FILE"
            [ "$had_ref" = 0 ] || mv -f -- "$backup_ref" "$RA_NFT_REF"
            [ "$had_unit" = 0 ] || mv -f -- "$backup_unit" "$RA_SYSTEMD_UNIT"
            [ "$had_rules" = 1 ] || [ "$installed_rules" = 0 ] || rm -f -- "$RA_NFT_FILE"
            [ "$had_ref" = 1 ] || [ "$installed_ref" = 0 ] || rm -f -- "$RA_NFT_REF"
            [ "$had_unit" = 1 ] || [ "$installed_unit" = 0 ] || rm -f -- "$RA_SYSTEMD_UNIT"
        }
        # ERR catches failed renames and reference preparation as well as nft.
        transaction_failed() {
            trap - ERR
            echo 'Apply failed; restoring previous persisted files' >&2
            rollback || echo 'ERROR: failed to restore previous persisted files' >&2
            exit 1
        }
        # Record absence separately, so an interrupted backup cannot erase a file.
        trap transaction_failed ERR
        [ ! -e "$RA_NFT_FILE" ] || { mv -- "$RA_NFT_FILE" "$backup_rules"; had_rules=1; }
        [ ! -e "$RA_NFT_REF" ] || { mv -- "$RA_NFT_REF" "$backup_ref"; had_ref=1; }
        [ ! -e "$RA_SYSTEMD_UNIT" ] || { mv -- "$RA_SYSTEMD_UNIT" "$backup_unit"; had_unit=1; }
        mv -f -- "$tmp_rules" "$RA_NFT_FILE"
        installed_rules=1
        mv -f -- "$tmp_unit" "$RA_SYSTEMD_UNIT"
        installed_unit=1
        nft -f "$tmp_batch"
        { printf '# config-sha256: %s\n' "$config_hash"; nft -n list table inet ra_ci_egress | normalize_listing; } >"$tmp_ref"
        chmod 0644 "$tmp_ref"
        chown root:root "$tmp_ref"
        mv -f -- "$tmp_ref" "$RA_NFT_REF"
        installed_ref=1
        trap - ERR
        rm -f -- "$backup_rules" "$backup_ref" "$backup_unit"
        printf 'Removal: sudo systemctl disable --now %q; sudo rm -f -- %q; sudo systemctl daemon-reload; sudo nft delete table inet ra_ci_egress; sudo rm -f -- %q\n' "$(basename -- "$RA_SYSTEMD_UNIT")" "$RA_SYSTEMD_UNIT" "$RA_NFT_FILE"
        systemctl daemon-reload
        systemctl enable "$(basename -- "$RA_SYSTEMD_UNIT")"
    else
        if nft_error=$(printf '%s\n' "$rules" | nft -c -f - 2>&1); then
            [ -z "$nft_error" ] || printf '%s\n' "$nft_error" >&2
        else
            nft_rc=$?
            if [[ $nft_error == 'netlink: Error: cache initialization failed: Operation not permitted' || $nft_error == 'src/mnl.c:64: Unable to initialize Netlink socket: Operation not permitted' ]]; then
                echo 'SKIP nft check: netlink permission denied' >&2
            else
                printf '%s\n' "$nft_error" >&2
                exit "$nft_rc"
            fi
        fi
    fi
elif [ "$apply" -eq 1 ]; then
    echo 'nft is required for --apply' >&2; exit 3
else
    echo 'SKIP nft check: nft not installed' >&2
fi
