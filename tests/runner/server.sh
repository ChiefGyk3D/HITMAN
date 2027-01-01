#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -u
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd -- "$HERE/../.." && pwd)"
RUNNER_DIR="${RUNNER_DIR:-$REPO/bladerunner/runner}"
# shellcheck source=common.sh
. "$HERE/common.sh"
SPROD="$RUNNER_DIR/server/07-egress-filter-server.sh"
REAL_NFT=$(command -v nft || :)
REAL_PATH=$PATH
mkdir "$T/bin"
# The production script reads no test variable. A test runs a COPY whose tagged "seam:" lines are rewritten.
mkdir "$T/seam"
mkseam() { # NAME TRUST_OWNER_EXPR MARK_OWNER_EXPR: a copy of the production script with the anchor at $T and the named owners
    sed -e "s|^trust_anchor=/ # seam:anchor|trust_anchor=$T # seam:anchor|" -e "s|^TRUST_OWNER=0 # seam:owner|TRUST_OWNER=$2 # seam:owner|" \
        -e "s|^MARK_OWNER=0 # seam:markowner|MARK_OWNER=$3 # seam:markowner|" "$SPROD" >"$T/seam/$1.sh"
    echo "$T/seam/$1.sh"
}
S="$(mkseam main '$(id -u)' '$(id -u)')"           # owners are the running (non-root) user
SROOTOWN="$(mkseam rootowner 0 0)"                  # files must be owned by uid 0: a non-root test user is untrusted
SMARKOWN="$(mkseam markowner '$(id -u)' '$(( $(id -u) + 1 ))')" # the mark and its directory belong to someone else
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
[ "$1" = list ] && { [ "${NFT_TABLE_EXISTS:-0}" = 1 ]; exit; }
exit 0
STUB
cat >"$T/bin/chown" <<'STUB'
#!/bin/sh
[ -z "${RACE_CREATE:-}" ] || : >"$RACE_CREATE" # a test makes a destination appear between the checks and the move
exit 0
STUB
cat >"$T/bin/systemctl" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >>"$SYSTEMCTL_LOG"
[ "$1" != is-enabled ] || echo "${SYSTEMCTL_ENABLED:-enabled}"
STUB
chmod +x "$T/bin/ip" "$T/bin/nft" "$T/bin/systemctl" "$T/bin/chown"
rmstate() { rm -f "$RA_LOADED_MARK" "$RA_NFT_FILE" "$RA_NFT_FILE.ref" "${RA_NFT_REF:-/nonexistent}" "$RA_SYSTEMD_UNIT" "${RA_SYSTEMD_UNIT%.service}-guard.service" "${RA_SYSTEMD_UNIT%.service}-guard.timer"; }
tok() { sed -n 's/^# ra-mark-token: //p' "$RA_NFT_FILE" | head -n 1; } # this apply's token, as the persisted rules file carries it
fresh_mark() { tok >"$RA_LOADED_MARK"; chmod 0644 "$RA_LOADED_MARK"; } # the test umask is 002: the mark must look like the one apply writes
export OUT_STUB="$OUT"
export PATH="$T/bin:$PATH" SYSTEMCTL_LOG="$T/systemctl.log"
export RA_NFT_FILE="$T/persist/rules.nft" RA_SYSTEMD_UNIT="$T/systemd/ra-egress.service"
export RA_LOADED_MARK="$T/mark/egress.loaded"
mkdir -p "$T/persist" "$T/systemd"
chmod 0700 "$T" "$T/persist" "$T/systemd"
export RA_NFT_FILE="$T/persist/writable.nft" RA_SYSTEMD_UNIT="$T/systemd/writable.service"
chmod 0770 "$T/persist"
bash "$S" --apply >"$T/out" 2>"$T/err"; rc=$?
check 'writable persistence directory refuses apply without writes' bash -c '[ "$1" -eq 2 ] && [ ! -e "$2" ] && [ ! -e "$3" ]' _ "$rc" "$RA_NFT_FILE" "$RA_SYSTEMD_UNIT"
chmod 0700 "$T/persist"
export RA_NFT_FILE="$T/persist/owner.nft" RA_SYSTEMD_UNIT="$T/systemd/owner.service"
bash "$SROOTOWN" --apply >"$T/out" 2>"$T/err"; rc=$?
check 'untrusted owner refuses apply without writes' bash -c '[ "$1" -eq 2 ] && [ ! -e "$2" ] && [ ! -e "$3" ]' _ "$rc" "$RA_NFT_FILE" "$RA_SYSTEMD_UNIT"
mkdir -m 0700 "$T/ipv6"
export RA_NFT_FILE="$T/ipv6/rules.nft" RA_SYSTEMD_UNIT="$T/ipv6/ra-egress.service"
IP_GLOBAL=1 bash "$S" --apply >"$T/out" 2>"$T/err"; rc=$?
check 'global IPv6 refuses apply' bash -c '[ "$1" -eq 3 ] && grep -qi "global IPv6" "$2"' _ "$rc" "$T/err"
IP_GLOBAL=1 bash "$S" >"$T/out" 2>"$T/err"; rc=$?
check 'global IPv6 dry run warns only' bash -c '[ "$1" -eq 0 ] && grep -qi WARN "$2" && [ ! -e "$3" ]' _ "$rc" "$T/err" "$RA_NFT_FILE"
IP_GLOBAL=1 RA_ALLOW_GLOBAL_IPV6=1 bash "$S" --apply >"$T/out" 2>"$T/err"; rc=$?
check 'override applies and persists rules' bash -c '[ "$1" -eq 0 ] && grep -q "table inet ra_ci_egress" "$2" && [ "$(stat -c %a "$2")" = 644 ]' _ "$rc" "$RA_NFT_FILE"
check 'boot unit orders before network and ssh, not before a runner service it does not create' bash -c 'grep -qx "Before=network-online.target" "$1" && grep -qx "Before=ssh.service sshd.service" "$1" && grep -qx "RemainAfterExit=yes" "$1" && ! grep -q "ra-runner.service\|Before=example-runner" "$1"' _ "$RA_SYSTEMD_UNIT"
TK="$(tok)"; M="$RA_LOADED_MARK"
OURS="find $M -maxdepth 0 -type f -user 0 -links 1 -exec grep -lxF $TK {} + | grep -q ."
printf '%s\n' "ExecStartPre=/bin/sh -c 'if [ -e $M ] || [ -L $M ]; then $OURS && rm -f -- $M; fi'" \
    "ExecStartPost=/bin/sh -c '[ -d ${M%/*} ] || install -d -m 0755 -o root -g root ${M%/*}; set -C; echo $TK >$M'" \
    "ExecStopPost=/bin/sh -c 'if [ -e $M ] || [ -L $M ]; then $OURS && rm -f -- $M; fi'" >"$T/unit.expected"
check 'boot unit: the mark is made only after the rules loaded, exclusively, with the token; it is removed only when it is ours' bash -c '[ "$(grep -cxF -f "$1" "$2")" = 3 ] && [ -n "$3" ]' _ "$T/unit.expected" "$RA_SYSTEMD_UNIT" "$TK"
check 'the token is 32 hex digits, written in the persisted rules file and in the unit texts' bash -c 'grep -q "^# ra-mark-token: [0-9a-f]\{32\}$" "$1" && grep -q "$2" "$3" && grep -q "$2" "$4" && [ "$(cat "$5")" = "$2" ]' _ "$RA_NFT_FILE" "$TK" "$RA_SYSTEMD_UNIT" "${RA_SYSTEMD_UNIT%.service}-guard.service" "$RA_LOADED_MARK"
check 'apply creates the loaded mark (and its directory)' test -f "$RA_LOADED_MARK"
GU="${RA_SYSTEMD_UNIT%.service}-guard.service"; GT="${RA_SYSTEMD_UNIT%.service}-guard.timer"
check 'guard timer runs every 5 seconds, is installed to timers.target and enabled with --now' bash -c 'grep -qx "OnUnitActiveSec=5s" "$1" && grep -qx "WantedBy=timers.target" "$1" && grep -q "^enable --now .*-guard.timer" "$2"' _ "$GT" "$SYSTEMCTL_LOG"
check 'guard service compares the live table with the persisted reference, then the root-owned closed directory and mark, before it touches the mark' bash -c 'l="$(grep "^ExecStart=/bin/sh -c" "$1")"; for t in " -n list table inet ra_ci_egress 2>/dev/null | python3 -c " "n(sys.stdin.read())==n(open(p).read())[1:]" " $4 counter packets && find ${2%/*} -maxdepth 0 -user 0 -not -perm /022 -type d | wc -l | grep -qx 1 && find $2 -maxdepth 0 -user 0 -links 1 -not -perm /022 -type f -exec grep -lxF $3 {} + | grep -q . && touch -- $2" ; do grep -qF -- "$t" <<<"$l" || exit 1; done; ! grep -q "[$%\\]" <<<"${l#*packets}" || true' _ "$GU" "$RA_LOADED_MARK" "$TK" "$RA_NFT_FILE.ref"
check 'guard service: the python program holds no quote, dollar, percent or backslash (systemd and sh would rewrite them)' bash -c 'p="$(sed -n "s/.*python3 -c \"\(.*\)\" .*counter packets.*/\1/p" "$1")"; [ -n "$p" ] && ! grep -q "[%\\'"'"'\$\"]" <<<"$p"' _ "$GU"
check 'apply creates the mark directory fresh: root-owned (stub chown), mode 0755, and the mark 0644' bash -c '[ "$(stat -c %a "${1%/*}")" = 755 ] && [ "$(stat -c %a "$1")" = 644 ]' _ "$RA_LOADED_MARK"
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
list) [ "${NFT_TABLE_EXISTS:-0}" = 1 ]; exit ;;
-c) cp "$3" "$T/checked-batch"; [ "${NFT_CHECK_FAIL:-0}" = 0 ] || { echo 'nft permission error' >&2; exit 1; } ;;
-f) cmp -s "$2" "$T/checked-batch" || exit 1; [ "${NFT_TABLE_APPEARS:-0}" = 0 ] || { echo 'Error: Could not process rule: File exists' >&2; exit 1; }; [ "${NFT_LOAD_FAIL:-0}" = 0 ] || { echo 'nft permission error' >&2; exit 1; } ;;
esac
STUB
chmod +x "$T/bin/nft"
export T T_LIVE="$T/live"
printf '%s\n' "$OUT" >"$T_LIVE"
rmstate # the earlier apply made them; apply never replaces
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
for var in RA_NFT_FILE RA_SYSTEMD_UNIT RA_LOADED_MARK; do
    for value in '/tmp/bad name.service' $'/tmp/bad\tname.service' $'/tmp/bad\nname.service' '/tmp/bad"name.service' 'relative.service' '/tmp/../bad.service' '/tmp/-bad.service'; do
        rc_is "$var rejects unsafe value" 2 env "$var=$value" bash "$S" --apply
    done
done
check 'unit wants network-pre' grep -qx 'Wants=network-pre.target' "$RA_SYSTEMD_UNIT"
check 'unit before network-pre' grep -qx 'Before=network-pre.target' "$RA_SYSTEMD_UNIT"
rmstate; rm -f "$SYSTEMCTL_LOG" "$NFT_LOG"
NFT_CHECK_FAIL=1 bash "$S" --apply >"$T/out" 2>"$T/err"; rc=$?
check 'failed preflight leaves state untouched' bash -c '[ "$1" -ne 0 ] && [ ! -e "$2" ] && [ ! -e "$3" ] && [ ! -e "$4" ] && ! grep -q "^-f" "$5"' _ "$rc" "$RA_NFT_FILE" "$RA_SYSTEMD_UNIT" "$SYSTEMCTL_LOG" "$NFT_LOG"
rm -f "$SYSTEMCTL_LOG" "$NFT_LOG"
NFT_LOAD_FAIL=1 bash "$S" --apply >"$T/out" 2>"$T/err"; rc=$?
check 'apply load permission error is exercised' bash -c '[ "$1" -ne 0 ] && grep -q "^-f /" "$2" && grep -q "nft permission error" "$3" && ! grep -q "^enable " "$4"' _ "$rc" "$NFT_LOG" "$T/err" "$SYSTEMCTL_LOG"
# Creation is create-only: an existing file or table refuses, a failure is reported and nothing is rolled back.
transaction_case() {
    local mode=$1 dir="$T/transaction-$1" rc
    mkdir -m 0700 "$dir"
    RA_NFT_FILE="$dir/rules" RA_NFT_REF="$dir/ref" RA_SYSTEMD_UNIT="$dir/unit.service"
    export RA_NFT_FILE RA_NFT_REF RA_SYSTEMD_UNIT
    rm -f "$NFT_LOG" "$T/checked-batch"
    case $mode in
        exists) printf 'old rules\n' >"$RA_NFT_FILE"; bash "$S" --apply >"$T/out" 2>"$T/err"; rc=$? ;;
        table) NFT_TABLE_EXISTS=1 bash "$S" --apply >"$T/out" 2>"$T/err"; rc=$? ;;
        race) NFT_TABLE_APPEARS=1 bash "$S" --apply >"$T/out" 2>"$T/err"; rc=$? ;;
        load) NFT_LOAD_FAIL=1 bash "$S" --apply >"$T/out" 2>"$T/err"; rc=$? ;;
        capture) NFT_CAPTURE_FAIL=1 bash "$S" --apply >"$T/out" 2>"$T/err"; rc=$? ;;
    esac
    [ "$rc" -ne 0 ] || return 1
    case $mode in
        exists) [ "$rc" -eq 3 ] && [ "$(cat "$RA_NFT_FILE")" = 'old rules' ] && [ ! -e "$RA_SYSTEMD_UNIT" ] && ! grep -q '^-f' "$NFT_LOG" ;;
        table) [ "$rc" -eq 3 ] && [ ! -e "$RA_NFT_FILE" ] && ! grep -q '^-f' "$NFT_LOG" ;;
        race) head -n 1 "$T/checked-batch" | grep -qx 'create table inet ra_ci_egress' && ! grep -Eq '^(delete|flush)' "$T/checked-batch" &&
            [ -f "$RA_NFT_FILE" ] && [ -f "$RA_SYSTEMD_UNIT" ] && grep -q 'nothing was rolled back or removed' "$T/err" ;;
        load | capture) [ -f "$RA_NFT_FILE" ] && [ -f "$RA_SYSTEMD_UNIT" ] && grep -q 'nothing was rolled back or removed' "$T/err" ;;
    esac
}
for mode in exists table race load capture; do check "transaction $mode" transaction_case "$mode"; done
# --check also compares the persisted rules and the boot unit with what --apply writes, and wants the unit enabled
rm -f "$RA_NFT_FILE" "$RA_NFT_REF" "$RA_SYSTEMD_UNIT"
export RA_NFT_FILE="$T/persist/exact.nft" RA_SYSTEMD_UNIT="$T/systemd/exact.service"; unset RA_NFT_REF
cp "$T/guard-base.live" "$T_LIVE"
bash "$S" --apply >/dev/null 2>&1
check 'a fresh apply passes --check' bash "$S" --check
cp "$RA_NFT_FILE" "$T/exact.nft.orig"; echo '    meta skuid 4242 accept' >>"$RA_NFT_FILE"
rc_is 'check rejects persisted rules that differ from what apply writes' 1 bash "$S" --check
cp "$T/exact.nft.orig" "$RA_NFT_FILE"
cp "$RA_SYSTEMD_UNIT" "$T/exact.unit.orig"; echo '# inert' >>"$RA_SYSTEMD_UNIT"
rc_is 'check rejects a boot unit that differs from what apply writes' 1 bash "$S" --check
cp "$T/exact.unit.orig" "$RA_SYSTEMD_UNIT"
rc_is 'check rejects a boot unit that is not enabled' 1 env SYSTEMCTL_ENABLED=disabled bash "$S" --check
if command -v systemd-analyze >/dev/null 2>&1; then check 'systemd-analyze verify accepts the generated boot unit, guard service and guard timer' systemd-analyze verify "$RA_SYSTEMD_UNIT" "$GU" "$GT"; else printf 'SKIP systemd-analyze verify: not installed\n'; fi
touch -d '40 seconds ago' "$RA_LOADED_MARK"
rc_is 'check rejects a stale mark (older than 20 s: the guard is not running or the table is gone)' 1 bash "$S" --check
fresh_mark
GU="${RA_SYSTEMD_UNIT%.service}-guard.service"; GT="${RA_SYSTEMD_UNIT%.service}-guard.timer"
cp "$GU" "$T/guard.orig"; echo '# x' >>"$GU"
rc_is 'check rejects a guard service that differs from what apply writes' 1 bash "$S" --check
cp "$T/guard.orig" "$GU"
cp "$GT" "$T/timer.orig"; echo '# x' >>"$GT"
rc_is 'check rejects a guard timer that differs from what apply writes' 1 bash "$S" --check
cp "$T/timer.orig" "$GT"
for f in "$RA_NFT_FILE" "$RA_SYSTEMD_UNIT" "$GU" "$GT" "$RA_NFT_FILE.ref"; do
    chmod 0664 "$f"
    rc_is "check rejects a group-writable persisted file (${f##*/})" 1 bash "$S" --check
    chmod 0646 "$f"
    rc_is "check rejects an other-writable persisted file (${f##*/})" 1 bash "$S" --check
    chmod 0644 "$f"
done
rc_is 'check passes again with every persisted file closed to group and others' 0 bash "$S" --check
rc_is 'check rejects persisted files not owned by the expected uid (root-owned expected, test user owns them)' 1 bash "$SROOTOWN" --check
# the guard command itself: it touches the mark only while the table with the runner rule is listed, and never removes anything
mkdir -p "$T/gbin"
GCMD0="$(sed -n 's/^ExecStart=\/bin\/sh -c .\(.*\).$/\1/p' "$GU" | sed "s#^[^ ]* -n list#$T/gbin/nft -n list#")"
GCMD="${GCMD0//-user 0/-user $(id -u)}" # the guard checks for uid 0; a test runs as another user, so it names its own uid
GCMD="${GCMD//st_uid==0/st_uid==$(id -u)}"
chmod 0644 "$RA_NFT_FILE.ref"; tail -n +2 "$RA_NFT_FILE.ref" >"$T/guard-live" # the live table the guard sees: exactly the reference body
cp "$RA_NFT_FILE.ref" "$T/guard-ref.keep"
printf '#!/bin/sh\ncat "%s/guard-live"\n' "$T" >"$T/gbin/nft"; chmod +x "$T/gbin/nft"
rm -f "$RA_LOADED_MARK"; sh -c "$GCMD"
check_not 'guard: with the table listed but the mark missing it does not create one (fail closed)' test -e "$RA_LOADED_MARK"
fresh_mark
touch -d '40 seconds ago' "$RA_LOADED_MARK"; sh -c "$GCMD"
check 'guard: with the table listed it refreshes a stale mark' bash -c '[ $(( $(date +%s) - $(stat -c %Y "$1") )) -lt 20 ]' _ "$RA_LOADED_MARK"
printf '#!/bin/sh\nexit 1\n' >"$T/gbin/nft"
touch -d '40 seconds ago' "$RA_LOADED_MARK"; sh -c "$GCMD"; grc=$?
check 'guard: with the table gone it fails, leaves the mark alone (still stale, not removed)' bash -c '[ "$1" != 0 ] && [ -f "$2" ] && [ $(( $(date +%s) - $(stat -c %Y "$2") )) -ge 20 ]' _ "$grc" "$RA_LOADED_MARK"
printf '#!/bin/sh\necho "chain out { meta skuid 9999 counter drop }"\n' >"$T/gbin/nft"
touch -d '40 seconds ago' "$RA_LOADED_MARK"; sh -c "$GCMD"; grc=$?
check 'guard: a table without the runner uid rule does not refresh the mark' bash -c '[ "$1" != 0 ] && [ $(( $(date +%s) - $(stat -c %Y "$2") )) -ge 20 ]' _ "$grc" "$RA_LOADED_MARK"
printf '#!/bin/sh\ncat "%s/guard-live"\n' "$T" >"$T/gbin/nft"
printf '%s\n' 'meta skuid 4242 counter drop' >"$T/guard-live" # an altered table: only a runner-uid rule is left, the drops are gone
touch -d '40 seconds ago' "$RA_LOADED_MARK"; sh -c "$GCMD"; grc=$?
check 'guard: a table that keeps only a runner uid rule (the drops removed) does not refresh the mark' bash -c '[ "$1" != 0 ] && [ $(( $(date +%s) - $(stat -c %Y "$2") )) -ge 20 ]' _ "$grc" "$RA_LOADED_MARK"
tail -n +2 "$T/guard-ref.keep" | sed 's/counter/counter packets 7 bytes 99/' >"$T/guard-live" # the same table with live counters
touch -d '40 seconds ago' "$RA_LOADED_MARK"; sh -c "$GCMD"; grc=$?
check 'guard: the unchanged table (live counters ignored) refreshes the mark' bash -c '[ "$1" = 0 ] && [ $(( $(date +%s) - $(stat -c %Y "$2") )) -lt 20 ]' _ "$grc" "$RA_LOADED_MARK"
tail -n +2 "$T/guard-ref.keep" >"$T/guard-live"
GCMD_ROOTREF="${GCMD0//-user 0/-user $(id -u)}" # every check but the reference owner passes with this test user, so only that one can refuse
touch -d '40 seconds ago' "$RA_LOADED_MARK"; sh -c "$GCMD_ROOTREF"; grc=$?
check 'guard: a reference file not owned by uid 0 is not trusted: the mark is not refreshed' bash -c '[ "$1" != 0 ] && [ $(( $(date +%s) - $(stat -c %Y "$2") )) -ge 20 ]' _ "$grc" "$RA_LOADED_MARK"
chmod 0666 "$RA_NFT_FILE.ref"; touch -d '40 seconds ago' "$RA_LOADED_MARK"; sh -c "$GCMD"; grc=$?
check 'guard: a reference file others can write is not trusted: the mark is not refreshed' bash -c '[ "$1" != 0 ] && [ $(( $(date +%s) - $(stat -c %Y "$2") )) -ge 20 ]' _ "$grc" "$RA_LOADED_MARK"
chmod 0644 "$RA_NFT_FILE.ref"
stale() { touch -d '40 seconds ago' "$RA_LOADED_MARK"; }
stale; sh -c "$GCMD0"; grc=$?
check 'guard: a mark not owned by uid 0 (a runner-owned mark) is not refreshed' bash -c '[ "$1" != 0 ] && [ $(( $(date +%s) - $(stat -c %Y "$2") )) -ge 20 ]' _ "$grc" "$RA_LOADED_MARK"
chmod 0777 "${RA_LOADED_MARK%/*}"; stale; sh -c "$GCMD"; grc=$?
check 'guard: a world-writable mark directory is not trusted: the mark is not refreshed' bash -c '[ "$1" != 0 ] && [ $(( $(date +%s) - $(stat -c %Y "$2") )) -ge 20 ]' _ "$grc" "$RA_LOADED_MARK"
chmod 0755 "${RA_LOADED_MARK%/*}"
chmod 0666 "$RA_LOADED_MARK"; stale; sh -c "$GCMD"; grc=$?
check 'guard: a world-writable mark is not refreshed' bash -c '[ "$1" != 0 ] && [ $(( $(date +%s) - $(stat -c %Y "$2") )) -ge 20 ]' _ "$grc" "$RA_LOADED_MARK"
chmod 0644 "$RA_LOADED_MARK"
mv "$RA_LOADED_MARK" "$T/real.mark"; ln -s "$T/real.mark" "$RA_LOADED_MARK"; touch -d '40 seconds ago' "$T/real.mark"; sh -c "$GCMD"; grc=$?
check 'guard: a symlinked mark is not refreshed' bash -c '[ "$1" != 0 ] && [ $(( $(date +%s) - $(stat -c %Y "$2") )) -ge 20 ]' _ "$grc" "$T/real.mark"
rm "$RA_LOADED_MARK"; mv "$T/real.mark" "$RA_LOADED_MARK"; fresh_mark
mv "${RA_LOADED_MARK%/*}" "$T/real.markdir"; ln -s "$T/real.markdir" "${RA_LOADED_MARK%/*}"; touch -d '40 seconds ago' "$T/real.markdir/egress.loaded"; sh -c "$GCMD"; grc=$?
check 'guard: a symlinked mark directory is not refreshed' bash -c '[ "$1" != 0 ] && [ $(( $(date +%s) - $(stat -c %Y "$2") )) -ge 20 ]' _ "$grc" "$T/real.markdir/egress.loaded"
touch "$T/real.markdir/egress.loaded"
rc_is 'check rejects a symlinked mark directory' 1 bash "$S" --check
rm "${RA_LOADED_MARK%/*}"; mv "$T/real.markdir" "${RA_LOADED_MARK%/*}"; fresh_mark
chmod 0777 "${RA_LOADED_MARK%/*}"
rc_is 'check rejects a world-writable mark directory (mode changed after apply)' 1 bash "$S" --check
chmod 0755 "${RA_LOADED_MARK%/*}"
chmod 0666 "$RA_LOADED_MARK"
rc_is 'check rejects a world-writable mark (mode changed after apply)' 1 bash "$S" --check
chmod 0644 "$RA_LOADED_MARK"
ln "$RA_LOADED_MARK" "$T/other.name"
stale() { touch -d '40 seconds ago' "$RA_LOADED_MARK"; }
stale; sh -c "$GCMD"; grc=$?
check 'guard: a mark with a second hard link is not refreshed' bash -c '[ "$1" != 0 ] && [ $(( $(date +%s) - $(stat -c %Y "$2") )) -ge 20 ]' _ "$grc" "$RA_LOADED_MARK"
touch "$RA_LOADED_MARK" # fresh, so only the link count can reject it
rc_is 'check rejects a mark with a second hard link (link count 2)' 1 bash "$S" --check
rm "$T/other.name"; fresh_mark
# the unit's own mark handling (the commands as written in the unit, run with this test user's uid in place of 0)
unit_cmd() { sed -n "s/^$1=\/bin\/sh -c '\(.*\)'\$/\1/p" "$RA_SYSTEMD_UNIT" | sed "s/-user 0/-user $(id -u)/"; }
STOPC="$(unit_cmd ExecStopPost)"; PREC="$(unit_cmd ExecStartPre)"
fresh_mark; sh -c "$STOPC"; src=$?
check 'unit stop: our own mark (root-owned, one link, the token) is removed' bash -c '[ "$1" = 0 ] && [ ! -e "$2" ]' _ "$src" "$RA_LOADED_MARK"
echo 'someone-elses-file' >"$RA_LOADED_MARK"; sh -c "$STOPC"; src=$?
check 'unit stop: a separate file at the mark path (other content) survives and the stop reports failure' bash -c '[ "$1" != 0 ] && [ "$(cat "$2")" = someone-elses-file ]' _ "$src" "$RA_LOADED_MARK"
sh -c "$PREC"; src=$?
check 'unit start: a foreign file at the mark path is not deleted and the start fails (fail closed)' bash -c '[ "$1" != 0 ] && [ "$(cat "$2")" = someone-elses-file ]' _ "$src" "$RA_LOADED_MARK"
rm "$RA_LOADED_MARK"; sh -c "$PREC"; src=$?
check 'unit start: with no mark at all the start check passes' bash -c '[ "$1" = 0 ]' _ "$src"
STARTC="$(unit_cmd ExecStartPost)"
rm -f "$RA_LOADED_MARK"; sh -c "$STARTC"; src=$?
check 'unit start (post): the shell snippet as written in the unit creates the mark with the token (exit 0)' bash -c '[ "$1" = 0 ] && [ "$(cat "$2")" = "$3" ]' _ "$src" "$RA_LOADED_MARK" "$(tok)"
echo 'left-alone' >"$RA_LOADED_MARK"; sh -c "$STARTC"; src=$?
check 'unit start (post): an existing file at the mark path is never truncated (exclusive create fails, exit non-zero)' bash -c '[ "$1" != 0 ] && [ "$(cat "$2")" = left-alone ]' _ "$src" "$RA_LOADED_MARK"
rm "$RA_LOADED_MARK"
check_not 'generated units, guard and persisted rules carry no backslash-dollar (the escaping class of the gate pattern)' grep -F '\$' "$RA_SYSTEMD_UNIT" "$GU" "$GT" "$RA_NFT_FILE"
fresh_mark; ln "$RA_LOADED_MARK" "$T/stop.second.name"; sh -c "$STOPC"; src=$?
check 'unit stop: our token but a second hard link is left alone (not deleted)' bash -c '[ "$1" != 0 ] && [ -e "$2" ]' _ "$src" "$RA_LOADED_MARK"
rm "$T/stop.second.name"
echo 'wrong-token' >"$RA_LOADED_MARK"; chmod 0644 "$RA_LOADED_MARK"; touch "$RA_LOADED_MARK"
rc_is 'check rejects a mark whose content is not this apply token' 1 bash "$S" --check
touch -d '40 seconds ago' "$RA_LOADED_MARK"; sh -c "$GCMD"; grc=$?
check 'guard: a mark with the wrong token is not refreshed' bash -c '[ "$1" != 0 ] && [ $(( $(date +%s) - $(stat -c %Y "$2") )) -ge 20 ]' _ "$grc" "$RA_LOADED_MARK"
fresh_mark
rc_is 'check rejects a mark and directory not owned by the expected uid (a runner-owned mark)' 1 bash "$SMARKOWN" --check
mv "$RA_LOADED_MARK" "$T/real.mark"; ln -s "$T/real.mark" "$RA_LOADED_MARK"; tok >"$T/real.mark"; chmod 0644 "$T/real.mark"
rc_is 'check rejects a symlinked mark' 1 bash "$S" --check
rm "$RA_LOADED_MARK"; mv "$T/real.mark" "$RA_LOADED_MARK"
touch -d '30 seconds' "$RA_LOADED_MARK"
rc_is 'check rejects a future-dated mark (30 s ahead: clock skew, or a forged mark)' 1 bash "$S" --check
touch -d '1 second' "$RA_LOADED_MARK"
rc_is 'check accepts a mark 1 s ahead (small clock skew inside the 2 s allowance)' 0 bash "$S" --check
fresh_mark
rm "$RA_LOADED_MARK"
rc_is 'check rejects a missing loaded mark (the boot load did not happen)' 1 bash "$S" --check
fresh_mark
check 'check passes again with everything restored' bash "$S" --check
check 'check passes only while the mark is fresh: a mark made 30 s ago fails' bash -c 'touch -d "30 seconds ago" "$1"; ! bash "$2" --check; rc=$?; : >"$1"; exit $rc' _ "$RA_LOADED_MARK" "$S"
rmstate; rm -f "$SYSTEMCTL_LOG" "$NFT_LOG"
MD="${RA_LOADED_MARK%/*}"
mv "$MD" "$T/saved.markdir"
mkdir -m 0777 "$MD"; chmod 0777 "$MD"
bash "$S" --apply >"$T/out" 2>"$T/err"; rc=$?
check 'apply refuses an existing world-writable mark directory (exit 3) and changes nothing' bash -c '[ "$1" -eq 3 ] && grep -q REFUSED "$2" && [ ! -e "$3" ] && [ ! -e "$4" ]' _ "$rc" "$T/err" "$RA_NFT_FILE" "$RA_SYSTEMD_UNIT"
rmdir "$MD"; ln -s "$T/saved.markdir" "$MD"
bash "$S" --apply >"$T/out" 2>"$T/err"; rc=$?
check 'apply refuses a symlinked mark directory (exit 3) and changes nothing' bash -c '[ "$1" -eq 3 ] && [ ! -e "$2" ]' _ "$rc" "$RA_NFT_FILE"
rm "$MD"; mkdir -m 0755 "$MD"; : >"$MD/other-file"
bash "$S" --apply >"$T/out" 2>"$T/err"; rc=$?
check 'apply refuses an existing mark directory that holds a file this script did not create (exit 3)' bash -c '[ "$1" -eq 3 ] && [ ! -e "$2" ]' _ "$rc" "$RA_NFT_FILE"
rm "$MD/other-file"; rmdir "$MD"
rmstate; rm -f "$SYSTEMCTL_LOG" "$NFT_LOG"
mkdir -m 0755 "$MD"; echo "victim-content" >"$T/victim"; ln "$T/victim" "$MD/egress.loaded"
bash "$S" --apply >"$T/out" 2>"$T/err"; rc=$?
check 'apply refuses an existing mark that is a hard link to another file (exit 3), nothing changed' bash -c '[ "$1" -eq 3 ] && grep -q "already exists" "$2" && [ ! -e "$3" ]' _ "$rc" "$T/err" "$RA_NFT_FILE"
check 'the hard-linked victim file was not truncated or modified' bash -c '[ "$(cat "$1")" = victim-content ] && [ "$(stat -c %h "$1")" = 2 ]' _ "$T/victim"
rm "$MD/egress.loaded" "$T/victim"; rmdir "$MD"; mv "$T/saved.markdir" "$MD"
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
        export RA_NFT_FILE="$1/real/rules.nft" RA_SYSTEMD_UNIT="$1/real/test.service"
        export PATH="$1/real-bin:$4"
        bash "$2" --apply >/dev/null
        bash "$2" --check
        "$3" add rule inet ra_ci_egress out counter
        if bash "$2" --check; then exit 1; fi
        "$3" delete table inet ra_ci_egress; rm -f "$1/real/rules.nft" "$1/real/rules.nft.ref" "$1/real/test.service" "$1/real/test-guard.service" "$1/real/test-guard.timer" "$RA_LOADED_MARK"
        bash "$2" --apply >/dev/null
        if RA_RUNNER_UID=4343 bash "$2" --check; then exit 1; fi
        "$3" insert rule inet ra_ci_egress out meta skuid 4242 accept
        if bash "$2" --check; then exit 1; fi
        "$3" delete table inet ra_ci_egress; rm -f "$1/real/rules.nft" "$1/real/rules.nft.ref" "$1/real/test.service" "$1/real/test-guard.service" "$1/real/test-guard.timer" "$RA_LOADED_MARK"
        bash "$2" --apply >/dev/null
        bash "$2" --check
    ' _ "$T" "$S" "$REAL_NFT" "$REAL_PATH"; then ok 'real nft apply and check'; else bad 'real nft apply and check'; fi
else
    printf 'SKIP real nft apply/check: unshare or netlink unavailable\n'
fi
# ---- the production scripts read no test variable and no environment-controlled owner, anchor or trust setting ----------------
prod_files=("$RUNNER_DIR"/server/*.sh)
check 'production guard: the server scripts were collected' bash -c '[ "$#" -ge 2 ]' _ "${prod_files[@]}"
check_not 'production guard: no RA_TEST_ string in any server script' grep -n 'RA_TEST_' "${prod_files[@]}"
check_not 'production guard: no owner, anchor or trust setting comes from the environment' grep -nE '\$\{?RA_[A-Z_]*(OWNER|ANCHOR|TRUST)' "${prod_files[@]}"
check 'production guard: the three seam lines are constants' bash -c 'for p in "^trust_anchor=/ # seam:anchor" "^TRUST_OWNER=0 # seam:owner" "^MARK_OWNER=0 # seam:markowner"; do grep -q -- "$p" "$1" || exit 1; done' _ "$SPROD"
mkdir "$T/prodneg"; { cat "$SPROD"; echo 'TRUST_OWNER=${RA_TEST_ALLOW_NONROOT_OWNER:-0}'; } >"$T/prodneg/07.sh"
check 'production guard: bites when an environment read is added to a copy' grep -q 'RA_TEST_' "$T/prodneg/07.sh"
# ---- persisted paths use a conservative grammar (they are written into root shell lines) ----------------------------------------------------
mkdir -m 0700 "$T/pathg"
for bad in 'a;b' 'a$(id)b' 'a`id`b' 'a&b' 'a|b' 'a b' 'a>b' 'a<b' 'a*b' 'a(b' 'a\\b' 'a!b' 'a#b' 'a~b' 'a%b'; do
    export RA_NFT_FILE="$T/pathg/rules.nft" RA_SYSTEMD_UNIT="$T/pathg/${bad}.service"
    bash "$S" --apply >"$T/out" 2>"$T/err"; rc=$?
    check "path grammar: a unit path containing '$bad' refuses apply (exit 2) with nothing written" bash -c '[ "$1" = 2 ] && grep -q "invalid unit path" "$2" && [ -z "$(ls -A "$3")" ]' _ "$rc" "$T/err" "$T/pathg"
done
export RA_NFT_FILE="$T/pathg/rules;x.nft" RA_SYSTEMD_UNIT="$T/pathg/ok.service"
bash "$S" --apply >"$T/out" 2>"$T/err"; rc=$?
check 'path grammar: the rules path is held to the same grammar' bash -c '[ "$1" = 2 ] && [ -z "$(ls -A "$2")" ]' _ "$rc" "$T/pathg"
export RA_NFT_FILE="$T/pathg/rules.nft" RA_SYSTEMD_UNIT="$T/pathg/ok_1-2.service"
rm -f "$RA_LOADED_MARK" "${RA_NFT_REF:-$RA_NFT_FILE.ref}"
bash "$S" --apply >"$T/out" 2>"$T/err"; rc=$?
check 'path grammar: the guard bites: letters, digits, underscore, dash, dot and slash are accepted' bash -c '[ "$1" = 0 ]' _ "$rc"

# ---- a destination that appears after the checks refuses the install before anything is loaded -------------------------------------------
rmstate
unset RA_NFT_REF
mkdir -m 0700 "$T/race2"
export RA_NFT_FILE="$T/race2/rules.nft" RA_SYSTEMD_UNIT="$T/race2/ra.service"
for dest in "$T/race2/ra.service" "$T/race2/ra-guard.service" "$T/race2/ra-guard.timer" "$RA_NFT_FILE"; do
    rm -f "$T/race2"/* "$RA_LOADED_MARK"; : >"$NFT_LOG"
    RACE_CREATE="$dest" bash "$S" --apply >"$T/out" 2>"$T/err"; rc=$?
    check "race: '${dest##*/}' appearing after the checks refuses (exit 3), loads no table, creates no mark, reports the unconsumed temp file" bash -c '[ "$1" = 3 ] && grep -q "was not moved into place" "$2" && ! grep -q "^-f " "$3" && [ ! -e "$4" ]' _ "$rc" "$T/err" "$NFT_LOG" "$RA_LOADED_MARK"
done
rm -f "$T/race2"/* "$RA_LOADED_MARK"; : >"$NFT_LOG"
RACE_CREATE="$RA_NFT_FILE.ref" bash "$S" --apply >"$T/out" 2>"$T/err"; rc=$?
check 'race: the reference file appearing after the checks refuses (exit 3) and the unconsumed temp file is reported, no mark is created' bash -c '[ "$1" = 3 ] && grep -q "was not moved into place" "$2" && [ ! -e "$3" ]' _ "$rc" "$T/err" "$RA_LOADED_MARK"
rm -f "$T/race2"/*

printf '\n%s passed, %s failed\n'  "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
