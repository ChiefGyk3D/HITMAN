#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -u
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd -- "$HERE/../.." && pwd)"
RUNNER_DIR="${RUNNER_DIR:-$REPO/runner}"
# shellcheck source=common.sh
. "$HERE/common.sh"
S="$RUNNER_DIR/server/07-egress-filter-server.sh"
REAL_NFT=$(command -v nft || :)
REAL_PATH=$PATH
mkdir "$T/bin"
cat >"$T/bin/ip" <<'STUB'
#!/bin/sh
exit 0
STUB
chmod +x "$T/bin/ip"
cat >"$T/bin/nft" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >>"$NFT_LOG"
exit 0
STUB
chmod +x "$T/bin/nft"
export NFT_LOG="$T/nft.log"
export RA_RUNNER_UID=4242 RA_HOST_ADDRS='8.8.8.8 2001:4860::7' RA_OLLAMA_PORTS='1234 5678' RA_RESOLVER_ADDRS='192.0.2.53'
OUT="$(PATH="$T/bin:$PATH" bash "$S" 2>&1)"; rc=$?
check 'dry run succeeds' test "$rc" -eq 0
check 'dry run invokes check only' grep -qx -- '-c -f -' "$NFT_LOG"
check 'no destructive global operations' bash -c '! grep -Eiq "flush ruleset|iptables|ip (nat|filter)" "$1"' _ "$S"
OUT2="$(RA_RUNNER_UID=4343 PATH="$T/bin:$PATH" bash "$S" 2>&1)"
check 'runner uid is configured' bash -c '[[ $1 == *"meta skuid 4242"* && $2 == *"meta skuid 4343"* ]]' _ "$OUT" "$OUT2"
check 'configured ports are used' grep -q 'th dport { 1234, 5678 } drop' <<<"$OUT"
check 'loopback drop precedes allow' bash -c '[[ "$1" == *"oifname \"lo\" drop"*" accept"* ]]' _ "$OUT"
check 'own IPv4 drop precedes allow' bash -c '[[ "$1" == *"ip daddr 8.8.8.8 drop"*" accept"* ]]' _ "$OUT"
check 'own IPv6 drop precedes allow' bash -c '[[ "$1" == *"ip6 daddr 2001:4860::7 drop"*" accept"* ]]' _ "$OUT"
check 'port drop precedes allow' bash -c '[[ "$1" == *"th dport { 1234, 5678 } drop"*" accept"* ]]' _ "$OUT"
# Simulate both nft failures without requiring network administration privileges.
cat >"$T/bin/nft" <<'STUB'
#!/bin/sh
case "${NFT_ERROR:-}" in
permission) echo 'src/mnl.c:64: Unable to initialize Netlink socket: Operation not permitted' >&2; exit 1 ;;
parse) echo 'syntax error, unexpected token' >&2; exit 1 ;;
esac
exit 0
STUB
chmod +x "$T/bin/nft"
NFT_ERROR=permission PATH="$T/bin:$PATH" bash "$S" >"$T/out" 2>"$T/err"; rc=$?
check 'dry run skips netlink permission error' bash -c '[ "$1" -eq 0 ] && grep -q "SKIP" "$2"' _ "$rc" "$T/err"
NFT_ERROR=parse PATH="$T/bin:$PATH" bash "$S" >"$T/out" 2>"$T/err"; rc=$?
check 'dry run fails on parse error' bash -c '[ "$1" -ne 0 ] && grep -q "syntax error" "$2"' _ "$rc" "$T/err"
# Permission failure is exercised below with isolated persistence paths.
LOOP_OUT="$(RA_RESOLVER_ADDRS='127.0.0.53 ::1 192.0.2.53' PATH="$T/bin:$PATH" bash "$S")"
check 'loopback DNS accepts precede loopback drop' bash -c '[[ $1 == *"ip daddr 127.0.0.53 udp dport 53 accept"*"ip daddr 127.0.0.53 tcp dport 53 accept"*"ip6 daddr ::1 udp dport 53 accept"*"ip6 daddr ::1 tcp dport 53 accept"*"oifname \"lo\" drop"* ]]' _ "$LOOP_OUT"
rules_scoped() { awk '/^    / && $0 !~ /^    type / && $0 !~ /^    meta skuid 4242 / { exit 1 }' <<<"$1"; }
table_scoped() { [ "$(grep -E '^table ' <<<"$1")" = 'table inet ra_ci_egress {' ]; }
check 'every rule starts with runner uid' rules_scoped "$LOOP_OUT"
check_not 'uid guard rejects unscoped rule' rules_scoped "$LOOP_OUT"$'\n    counter drop'
check 'only the dedicated table is declared' table_scoped "$LOOP_OUT"
check_not 'table guard rejects another table' table_scoped "$LOOP_OUT"$'\ntable inet other {'
if command -v nft >/dev/null 2>&1; then
    if printf '%s\n' "$OUT" | nft -c -f - >"$T/nft-check" 2>&1; then ok 'real nft parses rules'; elif grep -Fxq 'src/mnl.c:64: Unable to initialize Netlink socket: Operation not permitted' "$T/nft-check" && [ "$(wc -l <"$T/nft-check")" -eq 1 ] || { grep -Fxq 'netlink: Error: cache initialization failed: Operation not permitted' "$T/nft-check" && [ "$(wc -l <"$T/nft-check")" -eq 1 ]; };  then printf 'SKIP real nft check: netlink permission denied\n'; else bad 'real nft check failed'; cat "$T/nft-check"; fi
else
    printf 'SKIP real nft check: nft not installed\n'
fi
# Regression coverage uses only paths inside the test directory.
cat >"$T/bin/ip" <<'STUB'
#!/bin/sh
[ "${IP_GLOBAL:-0}" = 1 ] && echo 'global address'
exit 0
STUB
cat >"$T/bin/nft" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >>"$NFT_LOG"
[ "$1" = -n ] && { printf '%s\n' "$OUT_STUB"; exit "${NFT_LIST_RC:-0}"; }
[ "$1" = list ] && exit "${NFT_LIST_RC:-0}"
exit 0
STUB
cat >"$T/bin/chown" <<'STUB'
#!/bin/sh
exit 0
STUB
cat >"$T/bin/systemctl" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >>"$SYSTEMCTL_LOG"
STUB
chmod +x "$T/bin/ip" "$T/bin/nft" "$T/bin/systemctl" "$T/bin/chown"
export OUT_STUB="$OUT"
export PATH="$T/bin:$PATH" SYSTEMCTL_LOG="$T/systemctl.log"
export RA_NFT_FILE="$T/persist/rules.nft" RA_SYSTEMD_UNIT="$T/systemd/ra-egress.service"
export RA_TEST_TRUST_ANCHOR="$T" RA_TEST_ALLOW_NONROOT_OWNER=1
export RA_RUNNER_SERVICE=example-runner.service
mkdir -p "$T/persist" "$T/systemd"
chmod 0700 "$T" "$T/persist" "$T/systemd"
export RA_NFT_FILE="$T/persist/writable.nft" RA_SYSTEMD_UNIT="$T/systemd/writable.service"
chmod 0770 "$T/persist"
RA_TEST_ALLOW_NONROOT_OWNER=1 bash "$S" --apply >"$T/out" 2>"$T/err"; rc=$?
check 'writable persistence directory refuses apply without writes' bash -c '[ "$1" -eq 2 ] && [ ! -e "$2" ] && [ ! -e "$3" ]' _ "$rc" "$RA_NFT_FILE" "$RA_SYSTEMD_UNIT"
chmod 0700 "$T/persist"
export RA_NFT_FILE="$T/persist/owner.nft" RA_SYSTEMD_UNIT="$T/systemd/owner.service"
RA_TEST_ALLOW_NONROOT_OWNER=0 bash "$S" --apply >"$T/out" 2>"$T/err"; rc=$?
check 'untrusted owner refuses apply without writes' bash -c '[ "$1" -eq 2 ] && [ ! -e "$2" ] && [ ! -e "$3" ]' _ "$rc" "$RA_NFT_FILE" "$RA_SYSTEMD_UNIT"
mkdir -m 0700 "$T/ipv6"
export RA_NFT_FILE="$T/ipv6/rules.nft" RA_SYSTEMD_UNIT="$T/ipv6/ra-egress.service"
IP_GLOBAL=1 bash "$S" --apply >"$T/out" 2>"$T/err"; rc=$?
check 'global IPv6 refuses apply' bash -c '[ "$1" -eq 3 ] && grep -qi "global IPv6" "$2"' _ "$rc" "$T/err"
IP_GLOBAL=1 bash "$S" >"$T/out" 2>"$T/err"; rc=$?
check 'global IPv6 dry run warns only' bash -c '[ "$1" -eq 0 ] && grep -qi WARN "$2" && [ ! -e "$3" ]' _ "$rc" "$T/err" "$RA_NFT_FILE"
IP_GLOBAL=1 RA_ALLOW_GLOBAL_IPV6=1 bash "$S" --apply >"$T/out" 2>"$T/err"; rc=$?
check 'override applies and persists rules' bash -c '[ "$1" -eq 0 ] && grep -q "table inet ra_ci_egress" "$2" && [ "$(stat -c %a "$2")" = 644 ]' _ "$rc" "$RA_NFT_FILE"
check 'boot unit orders before network and runner' bash -c 'grep -qx "Before=network-online.target" "$1" && grep -qx "Before=example-runner.service" "$1" && grep -qx "RemainAfterExit=yes" "$1"' _ "$RA_SYSTEMD_UNIT"
check 'boot unit enabled' grep -q 'enable ' "$SYSTEMCTL_LOG"
check 'removal commands printed' grep -q 'systemctl disable' "$T/out"
NFT_LIST_RC=1 bash "$S" --check; rc=$?
check 'check fails when table missing' test "$rc" -ne 0
# Review regression cases: the list stub serves a captured live table.
cat >"$T/bin/nft" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >>"$NFT_LOG"
case "$1" in
-n) [ "${NFT_CAPTURE_FAIL:-0}" = 0 ] || exit 1; [ "${NFT_LIST_RC:-0}" = 0 ] && cat "$T_LIVE"; exit "${NFT_LIST_RC:-0}" ;;
list) exit "${NFT_LIST_RC:-0}" ;;
-c) cp "$3" "$T/checked-batch"; if [ "${NFT_REQUIRE_DELETE:-0}" = 1 ]; then grep -q "^delete table inet ra_ci_egress$" "$3" || exit 1; fi; [ "${NFT_CHECK_FAIL:-0}" = 0 ] || { echo 'nft permission error' >&2; exit 1; } ;;
-f) cmp -s "$2" "$T/checked-batch" || exit 1; [ "${NFT_LOAD_FAIL:-0}" = 0 ] || { echo 'nft permission error' >&2; exit 1; } ;;
esac
STUB
chmod +x "$T/bin/nft"
export T T_LIVE="$T/live"
printf '%s\n' "$OUT" >"$T_LIVE"
bash "$S" --apply >"$T/out" 2>"$T/err"
check 'matching live policy passes' bash "$S" --check
mv "$RA_NFT_FILE.ref" "$T/real.ref"
ln -s "$T/real.ref" "$RA_NFT_FILE.ref"
rc_is 'symlink reference refuses check' 1 bash "$S" --check
rm "$RA_NFT_FILE.ref"
mv "$T/real.ref" "$RA_NFT_FILE.ref"
cp "$T_LIVE" "$T/early-base"
sed -i '/type filter hook output/a\    meta skuid 4242 accept' "$T_LIVE"
{ head -n 1 "$RA_NFT_FILE.ref"; python3 -c 'import sys; print("\n".join(" ".join(l.split()) for l in sys.stdin if l.strip()))' <"$T_LIVE"; } >"$T/early.ref"
cp "$RA_NFT_FILE.ref" "$T/early-original.ref"
cp "$T/early.ref" "$RA_NFT_FILE.ref"
rc_is 'early runner accept with matching reference fails' 1 bash "$S" --check
cp "$T/early-original.ref" "$RA_NFT_FILE.ref"
cp "$T/early-base" "$T_LIVE"
# Keep each malformed policy otherwise valid so one --check guard decides it.
cp "$RA_NFT_FILE.ref" "$T/guard-base.ref"
cp "$T_LIVE" "$T/guard-base.live"
for guard in reference hash unscoped host hook port final; do
    cp "$T/guard-base.live" "$T_LIVE"
    case $guard in
        reference) ;;
        hash) ;;
        unscoped) sed -i '/meta skuid 4242 counter drop/i\    counter accept' "$T_LIVE" ;;
        host) sed -i '/daddr 8.8.8.8 drop/d' "$T_LIVE" ;;
        hook) sed -i '/type filter hook output/d' "$T_LIVE" ;;
        port) sed -i '/th dport/d' "$T_LIVE" ;;
        final) sed -i '/meta skuid 4242 counter drop/d' "$T_LIVE" ;;
    esac
    { head -n 1 "$T/guard-base.ref"; python3 -c 'import sys; print("\n".join(" ".join(l.split()) for l in sys.stdin if l.strip()))' <"$T_LIVE"; } >"$RA_NFT_FILE.ref"
    case $guard in
        reference) sed -i '/meta skuid 4242 counter drop/i meta skuid 4242 counter accept' "$RA_NFT_FILE.ref" ;;
        hash) sed -i '1s/.*/# config-sha256: 0000000000000000/' "$RA_NFT_FILE.ref" ;;
    esac
    rc_is "isolated $guard guard" 1 bash "$S" --check
done
cp "$T/guard-base.live" "$T_LIVE"
cp "$T/guard-base.ref" "$RA_NFT_FILE.ref"
OUT=$(cat "$T/guard-base.live")
rc_is 'stale configuration fails' 1 env RA_RUNNER_UID=4343 bash "$S" --check
mv "$RA_NFT_FILE.ref" "$T/saved.ref" 2>/dev/null || :
rc_is 'missing reference fails' 1 bash "$S" --check
mv "$T/saved.ref" "$RA_NFT_FILE.ref" 2>/dev/null || :
for mutation in empty nohook wronguid nohost noport stale; do
    printf '%s\n' "$OUT" >"$T_LIVE"
    case $mutation in
        empty) printf 'table inet ra_ci_egress { }\n' >"$T_LIVE" ;;
        nohook) sed -i '/type filter hook output/d' "$T_LIVE" ;;
        wronguid) sed -i 's/skuid 4242/skuid 4343/g' "$T_LIVE" ;;
        nohost) sed -i '/daddr 8.8.8.8 drop/d' "$T_LIVE" ;;
        noport) sed -i '/th dport/d' "$T_LIVE" ;;
        stale) sed -i 's/1234/1235/g' "$T_LIVE" ;;
    esac
    check_not "check rejects $mutation" bash "$S" --check
    if [ "$mutation" != stale ]; then
        { head -n 1 "$RA_NFT_FILE.ref"; python3 -c 'import sys; print("\n".join(" ".join(l.split()) for l in sys.stdin if l.strip()))' <"$T_LIVE"; } >"$T/mutated.ref"
        cp "$RA_NFT_FILE.ref" "$T/original.ref"
        cp "$T/mutated.ref" "$RA_NFT_FILE.ref"
        check_not "semantic guard rejects $mutation with matching reference" bash "$S" --check
        cp "$T/original.ref" "$RA_NFT_FILE.ref"
    fi
done
for var in RA_HOST_ADDRS RA_OLLAMA_PORTS RA_PRIVATE_RANGES; do
    for value in '' '   ' $'\t' $'\n'; do
        rc_is "$var rejects empty list" 2 env "$var=$value" bash "$S" --check
    done
done
for var in RA_RUNNER_UID RA_HOST_ADDRS; do rc_is "check requires $var" 2 env -u "$var" bash "$S" --check; done
for var in RA_NFT_FILE RA_SYSTEMD_UNIT RA_RUNNER_SERVICE; do
    for value in '/tmp/bad name.service' $'/tmp/bad\tname.service' $'/tmp/bad\nname.service' '/tmp/bad"name.service' 'relative.service' '/tmp/../bad.service' '/tmp/-bad.service'; do
        # Service is a basename rather than a path.
        if [ "$var" = RA_RUNNER_SERVICE ]; then
            case $value in relative.service|/tmp/../bad.service) value=-bad.service ;; esac
            value="${value##*/}"
        fi
        rc_is "$var rejects unsafe value" 2 env "$var=$value" bash "$S" --apply
    done
done
check 'unit wants network-pre' grep -qx 'Wants=network-pre.target' "$RA_SYSTEMD_UNIT"
check 'unit before network-pre' grep -qx 'Before=network-pre.target' "$RA_SYSTEMD_UNIT"
rm -f "$RA_NFT_FILE" "$RA_SYSTEMD_UNIT" "$SYSTEMCTL_LOG" "$NFT_LOG"
NFT_CHECK_FAIL=1 bash "$S" --apply >"$T/out" 2>"$T/err"; rc=$?
check 'failed preflight leaves state untouched' bash -c '[ "$1" -ne 0 ] && [ ! -e "$2" ] && [ ! -e "$3" ] && [ ! -e "$4" ] && ! grep -q "^-f" "$5"' _ "$rc" "$RA_NFT_FILE" "$RA_SYSTEMD_UNIT" "$SYSTEMCTL_LOG" "$NFT_LOG"
rm -f "$SYSTEMCTL_LOG" "$NFT_LOG"
NFT_LOAD_FAIL=1 bash "$S" --apply >"$T/out" 2>"$T/err"; rc=$?
check 'apply load permission error is exercised' bash -c '[ "$1" -ne 0 ] && grep -q "^-f /" "$2" && grep -q "nft permission error" "$3" && ! grep -q "^enable " "$4"' _ "$rc" "$NFT_LOG" "$T/err" "$SYSTEMCTL_LOG"
# Each transaction failure is isolated and compares all three persisted files.
transaction_case() {
    local mode=$1 dir="$T/transaction-$1" rc
    mkdir -m 0700 "$dir"
    RA_NFT_FILE="$dir/rules" RA_NFT_REF="$dir/ref" RA_SYSTEMD_UNIT="$dir/unit.service"
    export RA_NFT_FILE RA_NFT_REF RA_SYSTEMD_UNIT
    if [ "$mode" != first ]; then
        printf 'old rules\n' >"$RA_NFT_FILE"; printf 'old reference\n' >"$RA_NFT_REF"; printf 'old unit\n' >"$RA_SYSTEMD_UNIT"
        cp "$RA_NFT_FILE" "$dir/expected-rules"; cp "$RA_NFT_REF" "$dir/expected-ref"; cp "$RA_SYSTEMD_UNIT" "$dir/expected-unit"
    fi
    case $mode in
        exact) NFT_REQUIRE_DELETE=1 NFT_CHECK_FAIL=1 bash "$S" --apply >"$T/out" 2>"$T/err"; rc=$? ;;
        load|first) NFT_LOAD_FAIL=1 bash "$S" --apply >"$T/out" 2>"$T/err"; rc=$? ;;
        capture) NFT_CAPTURE_FAIL=1 bash "$S" --apply >"$T/out" 2>"$T/err"; rc=$? ;;
    esac
    [ "$rc" -ne 0 ] || return 1
    if [ "$mode" = exact ]; then grep -qx "delete table inet ra_ci_egress" "$T/checked-batch" || return 1; fi
    if [ "$mode" = first ]; then
        [ ! -e "$RA_NFT_FILE" ] && [ ! -e "$RA_NFT_REF" ] && [ ! -e "$RA_SYSTEMD_UNIT" ]
    else
        cmp -s "$RA_NFT_FILE" "$dir/expected-rules" && cmp -s "$RA_NFT_REF" "$dir/expected-ref" && cmp -s "$RA_SYSTEMD_UNIT" "$dir/expected-unit"
    fi
}
for mode in exact load capture first; do check "transaction $mode failure" transaction_case "$mode"; done
check 'acceptance test names required cases' bash -c 'for text in "ACCEPTANCE TEST" "host loopback" "host own address" "TCP and UDP" "private-range" "IPv6" "public address" "not accepted until all pass"; do grep -Fqi "$text" "$1" || exit 1; done' _ "$S"
# Exercise ordering independently of the reference and listing guards.
order_test() {
    local policy=$1
    eval "$(sed -n '/^check_order() {/,/^}/p' "$S")"
    RA_CONNECTOR_ADDRS='' RA_PRIVATE_RANGES='10.0.0.0/8 172.16.0.0/12 192.168.0.0/16' check_order "$(printf 'table inet ra_ci_egress {\n chain out {\n type filter hook output priority filter; policy accept;\n%s\n }\n}\n' "$policy")"
}
order_lo='meta skuid 4242 oifname "lo" counter packets 1 bytes 40 drop'
order_hosts=$'meta skuid 4242 ip daddr 8.8.8.8 counter packets 1 bytes 40 drop\nmeta skuid 4242 ip6 daddr 2001:4860::7 counter packets 1 bytes 40 drop'
order_ports='meta skuid 4242 meta l4proto { 6, 17 } th dport { 1234, 5678 } counter packets 1 bytes 40 drop'
order_private='meta skuid 4242 ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/3 } counter packets 4 bytes 80 drop'
order_extra='meta skuid 4242 ip6 daddr { ::/127, fc00::/7 } counter packets 1 bytes 40 drop'
order_accept='meta skuid 4242 ip daddr 0.0.0.0/0 accept'
order_full=$(printf '%s\n' "$order_lo" "$order_hosts" "$order_ports" "$order_private" "$order_extra" "$order_accept")
check 'normalized ordering passes' order_test "$order_full"
for verdict in return 'jump other' 'goto other' queue 'mystery'; do
    check_not "ordering rejects early $verdict" order_test "$(printf '%s\n%s' "meta skuid 4242 $verdict" "$order_full")"
done
check_not 'ordering rejects extra chain' order_test "$(printf '%s\n }\n chain other {\n%s' "$order_full" 'meta skuid 4242 accept')"
check_not 'ordering rejects missing loopback drop' order_test "$(printf '%s\n' "$order_hosts" "$order_ports" "$order_private" "$order_extra" "$order_accept")"
check_not 'ordering rejects missing host drop' order_test "$(printf '%s\n' "$order_lo" 'meta skuid 4242 ip daddr 8.8.8.8 counter packets 1 bytes 40 drop' "$order_ports" "$order_private" "$order_extra" "$order_accept")"
check_not 'ordering rejects missing Ollama port drop' order_test "$(printf '%s\n' "$order_lo" "$order_hosts" 'meta skuid 4242 meta l4proto { 6, 17 } th dport 1234 counter packets 1 bytes 40 drop' "$order_private" "$order_extra" "$order_accept")"
check 'ordering accepts restored loopback host and Ollama port drops' order_test "$order_full"
check_not 'ordering rejects first accept' order_test "$order_accept"
check_not 'ordering rejects accept before hosts' order_test "$(printf '%s\n' "$order_lo" "$order_accept")"
check_not 'ordering rejects accept before ports' order_test "$(printf '%s\n' "$order_lo" "$order_hosts" "$order_accept")"
check_not 'ordering rejects accept before private ranges' order_test "$(printf '%s\n' "$order_lo" "$order_hosts" "$order_ports" "$order_accept")"
check_not 'ordering rejects set missing one private range' order_test "$(printf '%s\n' "$order_lo" "$order_hosts" "$order_ports" 'meta skuid 4242 ip daddr { 10.0.0.0/8, 172.16.0.0/12 } drop' "$order_accept")"
# Exercise the actual kernel canonicalization when a private namespace is available.
if [ -n "$REAL_NFT" ] && unshare -Urn true >/dev/null 2>&1 && unshare -Urn "$REAL_NFT" list tables >/dev/null 2>&1; then
    mkdir -p "$T/real-bin"
    ln -s "$T/bin/systemctl" "$T/real-bin/systemctl"
    ln -s "$T/bin/ip" "$T/real-bin/ip"
    if unshare -Urn bash -c '
        set -e
        mkdir -m 0700 "$1/real"
        export RA_TEST_TRUST_ANCHOR="$1"
        export RA_NFT_FILE="$1/real/rules.nft" RA_SYSTEMD_UNIT="$1/real/test.service"
        export PATH="$1/real-bin:$4"
        bash "$2" --apply >/dev/null
        bash "$2" --check
        "$3" add rule inet ra_ci_egress out counter
        if bash "$2" --check; then exit 1; fi
        "$3" delete table inet ra_ci_egress
        bash "$2" --apply >/dev/null
        if RA_RUNNER_UID=4343 bash "$2" --check; then exit 1; fi
        "$3" insert rule inet ra_ci_egress out meta skuid 4242 accept
        if bash "$2" --check; then exit 1; fi
        bash "$2" --apply >/dev/null
        bash "$2" --check
    ' _ "$T" "$S" "$REAL_NFT" "$REAL_PATH"; then ok 'real nft apply and check'; else bad 'real nft apply and check'; fi
else
    printf 'SKIP real nft apply/check: unshare or netlink unavailable\n'
fi
printf '\n%s passed, %s failed\n'  "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
