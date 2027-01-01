#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Tests for the runner toolkit. Plain bash, no dependencies, nothing here changes the machine it runs on:
# every script is run in its default dry-run mode (or fails before doing anything) with `sudo` replaced by a
# stub that logs the call and exits 1, so no privileged command can run. A test asserts that the stub log
# is empty where a script must refuse before changing anything.
#
#   bash tests/runner/run.sh                 run all tests against runner/ in this checkout
#   RUNNER_DIR=/path/to/copy bash tests/runner/run.sh   run against another copy (revert proofs)
#
# Exit 0 when every test passes, 1 otherwise.

set -u
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd -- "$HERE/../.." && pwd)"
RUNNER_DIR="${RUNNER_DIR:-$REPO/bladerunner/runner}"
L="$RUNNER_DIR/laptop"
# common.sh creates the private temp directory T (removed when this script ends, also on a signal),
# and defines ok, bad, check, check_not, rc_is, wait_until and wait_for_path.
# shellcheck source=common.sh
. "$HERE/common.sh"

# ---- stubs: sudo logs and fails; getent returns a fake admin with an empty home ---------------------
STUB="$T/stub"
mkdir -p "$STUB" "$T/home-nokey/.ssh" "$T/home-key/.ssh"
cat >"$STUB/sudo" <<EOF
#!/bin/sh
echo "\$*" >>"$T/sudo.log"
exit 1
EOF
cat >"$STUB/getent" <<EOF
#!/bin/sh
if [ "\$1" = passwd ] && [ "\$2" = fakeadmin ]; then echo "fakeadmin:x:4242:4242::$T/home-nokey:/bin/bash"; exit 0; fi
if [ "\$1" = passwd ] && [ "\$2" = fakeadmin2 ]; then echo "fakeadmin2:x:4243:4243::$T/home-key:/bin/bash"; exit 0; fi
exec /usr/bin/getent "\$@"
EOF
cat >"$STUB/stat" <<EOF
#!/bin/sh
# stat stub for the 04 source-trust check: a path outside the test directory reports "this user, 755" so
# the machine's own directory layout cannot fail the walk up to /. Everything else is the real stat.
if [ "\$1" = -c ] && [ "\$2" = '%u %a' ]; then
  for last; do :; done
  case "\$last" in
  "$T" | "$T"/*) ;;
  *) echo "\$(/usr/bin/id -u) 755"; exit 0 ;;
  esac
fi
exec /usr/bin/stat "\$@"
EOF
chmod +x "$STUB/sudo" "$STUB/getent" "$STUB/stat"
: >"$T/sudo.log"
# 80 characters of base64 for a syntactically valid key line (not a real key)
printf 'ssh-ed25519 %s test\n' "AAAAC3NzaC1lZDI1NTE5AAAAI$(printf 'A%.0s' $(seq 1 40))" >"$T/home-key/.ssh/authorized_keys"

PROFILE="$T/p.env"
write_profile() { # extra lines on stdin
    {
        echo "RA_RUNNER_USER=runner1"
        cat
    } >"$PROFILE"
    chmod 0600 "$PROFILE"
}
in_lib() { bash -c '. "$1"; shift; "$@"' _ "$L/lib.sh" "$@"; }

# ======================= profile loader =================================================================
write_profile <<<"RA_CONNECTOR_ADDRS=192.0.2.10, 198.51.100.0/28"
check "profile: valid file loads and returns a value" bash -c '. "$1"; PROFILE_FILE="$2"; load_profile; [ "$(prof RA_RUNNER_USER)" = runner1 ]' _ "$L/lib.sh" "$PROFILE"
check "profile: list splits on commas and trims" bash -c '. "$1"; PROFILE_FILE="$2"; load_profile; [ "$(prof_list RA_CONNECTOR_ADDRS | tr "\n" " ")" = "192.0.2.10 198.51.100.0/28 " ]' _ "$L/lib.sh" "$PROFILE"
write_profile <<<"RA_NOT_A_KEY=x"
rc_is "profile: unknown key refused" 2 bash -c '. "$1"; PROFILE_FILE="$2"; load_profile' _ "$L/lib.sh" "$PROFILE"
write_profile <<<"RA_RUNNER_USER=again"
rc_is "profile: duplicate key refused" 2 bash -c '. "$1"; PROFILE_FILE="$2"; load_profile' _ "$L/lib.sh" "$PROFILE"
write_profile <<<'RA_HOSTNAME=$(id)'
rc_is "profile: command substitution in a value refused" 2 bash -c '. "$1"; PROFILE_FILE="$2"; load_profile' _ "$L/lib.sh" "$PROFILE"
write_profile <<<"RA_HOSTNAME=ok"
chmod 0666 "$PROFILE"
rc_is "profile: world-writable file refused" 2 bash -c '. "$1"; PROFILE_FILE="$2"; load_profile' _ "$L/lib.sh" "$PROFILE"
write_profile <<<"RA_HOSTNAME=ok"
ln -sf "$PROFILE" "$T/link.env"
rc_is "profile: symlink refused" 2 bash -c '. "$1"; PROFILE_FILE="$2"; load_profile' _ "$L/lib.sh" "$T/link.env"
rc_is "profile: error text never echoes a value" 2 bash -c '. "$1"; PROFILE_FILE="$2"; load_profile' _ "$L/lib.sh" "$T/link.env"
case "$OUT" in *"$T"*) bad "profile: error leaks the path" ;; *) ok "profile: error does not echo the path" ;; esac

# ======================= address helpers ====================================================================
check "addr_in_cidr: inside a /28" in_lib addr_in_cidr 192.0.2.5 192.0.2.0/28
check_not "addr_in_cidr: outside a /28" in_lib addr_in_cidr 192.0.2.50 192.0.2.0/28
check "addr_in_cidr: exact host" in_lib addr_in_cidr 198.51.100.7 198.51.100.7
check_not "addr_in_cidr: bad octet fails closed" in_lib addr_in_cidr 192.0.2.999 192.0.2.0/24
check_not "addr_in_cidr: ipv6 prefix never matches (fails closed)" in_lib addr_in_cidr 2001:db8::1 2001:db8::/32
check "addr_in_cidr: ipv6 exact match" in_lib addr_in_cidr 2001:db8::1 2001:db8::1

# ======================= finding 3 and 4: 00-bootstrap ===================================================
rc_is "00: --ssh-port is gone (usage error)" 2 bash "$L/00-bootstrap.sh" --hostname testhost --user runner1 --ssh-port 2222
case "$OUT" in *"--ssh-port was removed"*) ok "00: error says --ssh-port was removed" ;; *) bad "00: error says --ssh-port was removed" ;; esac
: >"$T/sudo.log"
rc_is "00: refuses (exit 3) when the admin has no ssh key" 3 env PATH="$STUB:$PATH" bash "$L/00-bootstrap.sh" --hostname testhost --user runner1 --admin-user fakeadmin
case "$OUT" in *REFUSED*) ok "00: refusal message printed" ;; *) bad "00: refusal message printed" ;; esac
check "00: refusal changed nothing (stub sudo never called)" test ! -s "$T/sudo.log"

# order guard: the key refusal and the sshd drop-in come before package install, service enable and ufw rule.
order_ok() { # FILE
    local f="$1" a b c d e g
    a="$(grep -n 'nkeys" -eq 0' "$f" | head -n1 | cut -d: -f1)"
    b="$(grep -n 'write_file "sshd hardening drop-in' "$f" | head -n1 | cut -d: -f1)"
    c="$(grep -n 'run_change "install package' "$f" | head -n1 | cut -d: -f1)"
    d="$(grep -n 'enable and start the ssh server' "$f" | head -n1 | cut -d: -f1)"
    e="$(grep -n 'ufw allow in' "$f" | head -n1 | cut -d: -f1)"
    g="$(grep -n 'run_change "refresh package lists"' "$f" | head -n1 | cut -d: -f1)"
    [ -n "$a" ] && [ -n "$b" ] && [ -n "$c" ] && [ -n "$d" ] && [ -n "$e" ] && [ -n "$g" ] || return 1
    [ "$a" -lt "$b" ] && [ "$b" -lt "$g" ] && [ "$b" -lt "$c" ] && [ "$b" -lt "$d" ] && [ "$b" -lt "$e" ]
}
check "00: key check and sshd drop-in precede package install, ssh enable and ufw rule" order_ok "$L/00-bootstrap.sh"
# negative case: a copy with the drop-in moved after the ufw rule must fail the guard
BADORDER="$T/00-bad.sh"
{ grep -v 'write_file "sshd hardening drop-in' "$L/00-bootstrap.sh"; echo 'write_file "sshd hardening drop-in (late)" /x root root 0644 </dev/null'; } >"$BADORDER"
check_not "00: order guard bites on a mutated copy" order_ok "$BADORDER"
check "00: drop-in sets PasswordAuthentication no unconditionally" grep -q '^PasswordAuthentication no$' "$L/00-bootstrap.sh"

# ======================= finding 5: 06-firewall ==============================================================
: >"$T/sudo.log"
rc_is "06: STOPS (exit 3) when the ssh session is from another address" 3 env PATH="$STUB:$PATH" SSH_CONNECTION="203.0.113.9 50000 192.0.2.1 22" bash "$L/06-firewall.sh" --main-addr 198.51.100.7
case "$OUT" in *REFUSED*) ok "06: refusal message printed" ;; *) bad "06: refusal message printed" ;; esac
check "06: refusal happened before any ufw or sudo call" test ! -s "$T/sudo.log"
rc_is "06: --ssh-port is gone (usage error)" 2 bash "$L/06-firewall.sh" --main-addr 198.51.100.7 --ssh-port 2222
SESSION_STUB="$T/session-stub"
mkdir -p "$SESSION_STUB"
cat >"$SESSION_STUB/id" <<'EOF'
#!/bin/sh
case "$1" in
-u) echo 1000 ;;
-un) echo admin1 ;;
*) exec /usr/bin/id "$@" ;;
esac
EOF
cat >"$SESSION_STUB/sudo" <<'EOF'
#!/bin/sh
exit 0
EOF
cat >"$SESSION_STUB/ufw" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$SESSION_STUB/id" "$SESSION_STUB/sudo" "$SESSION_STUB/ufw"
rc_is "06: session inside the allowed CIDR passes the session check" 0 env PATH="$SESSION_STUB:$PATH" SSH_CONNECTION="198.51.100.9 50000 192.0.2.1 22" bash "$L/06-firewall.sh" --main-addr 198.51.100.0/28
case "$OUT" in *"arrives from inside the allowed address"*) ok "06: session check message printed" ;; *) bad "06: session check message printed" ;; esac
FIX='Status: active

     To                         Action      From
     --                         ------      ----
[ 1] 22/tcp                     ALLOW IN    Anywhere                   # ra-bootstrap ssh
[ 2] 22/tcp (v6)                ALLOW IN    Anywhere (v6)              # ra-bootstrap ssh
[ 3] 22/tcp                     ALLOW IN    198.51.100.7               # ra-runner ssh from main only
[ 4] OpenSSH                    ALLOW IN    Anywhere
[ 5] 80/tcp                     ALLOW IN    Anywhere
[ 6] 22/tcp                     ALLOW IN    203.0.113.0/24'
GOT="$(in_lib ufw_ssh_rules 22 <<<"$FIX" | tr '\n' ';')"
WANT='1|Anywhere|ra-bootstrap ssh;2|Anywhere (v6)|ra-bootstrap ssh;3|198.51.100.7|ra-runner ssh from main only;4|Anywhere|;6|203.0.113.0/24|;'
if [ "$GOT" = "$WANT" ]; then ok "06: ufw rule parser finds every ssh rule and ignores port 80"; else bad "06: ufw rule parser (got: $GOT)"; fi
NON_ALLOW='Status: active
[ 1] 22/tcp DENY IN Anywhere
[ 2] 22/tcp REJECT IN Anywhere
[ 3] 22/tcp ALLOW OUT Anywhere
[ 4] 22/tcp LIMIT IN Anywhere
[ 5] 22/tcp on eth0 ALLOW IN Anywhere
[ 6] 22/tcp (v6) LIMIT IN Anywhere (v6)
[ 7] 22/tcp MAYBE IN Anywhere'
GOT="$(in_lib ufw_ssh_rules 22 <<<"$NON_ALLOW" | tr '\n' ';')"
if [ "$GOT" = '4|Anywhere|;5|Anywhere|;6|Anywhere (v6)|;7|ODD:22/tcp MAYBE IN Anywhere|;' ]; then ok "06: parser classifies LIMIT, interface, v6, and odd ssh rules"; else bad "06: parser classifications (got: $GOT)"; fi
check "06: exact restricted rule is recognized" bash -c '. "$1"; ufw_has_exact_ssh_rule 22 198.51.100.7 "ra-runner ssh from main only" <<<"$2"' _ "$L/lib.sh" "$FIX"
for wrong in \
    '[ 1] 80/tcp ALLOW IN 198.51.100.7 # ra-runner ssh from main only' \
    '[ 1] 22/tcp ALLOW IN Anywhere # ra-runner ssh from main only' \
    '[ 1] 22/tcp ALLOW OUT 198.51.100.7 # ra-runner ssh from main only'; do
    check_not "06: comment cannot bless the wrong port, source, or direction" bash -c '. "$1"; ufw_has_exact_ssh_rule 22 198.51.100.7 "ra-runner ssh from main only" <<<"$2"' _ "$L/lib.sh" "$wrong"
done
FWCOPY="$T/firewall-copy"
mkdir -p "$FWCOPY"
cp "$L/lib.sh" "$FWCOPY/lib.sh"
sed 's/if ! ufw_has_exact_ssh_rule "$PORT" "$MAIN" "$COMMENT" <<<"$numbered"; then/if ! grep -Fq "$COMMENT" <<<"$numbered"; then/' "$L/06-firewall.sh" >"$FWCOPY/06-firewall.sh"
chmod +x "$FWCOPY/06-firewall.sh"
FWSTUB="$T/fw-stub"; mkdir -p "$FWSTUB"
cat >"$FWSTUB/sudo" <<'EOF'
#!/bin/sh
case "$*" in
  '-v') exit 0 ;;
  'ufw status numbered') echo '[ 1] 80/tcp ALLOW IN Anywhere # ra-runner ssh from main only'; exit 0 ;;
  'ufw status verbose') echo 'Status: active'; exit 0 ;;
esac
exit 0
EOF
chmod +x "$FWSTUB/sudo"
: >"$FWSTUB/ufw"; chmod +x "$FWSTUB/ufw"
rc_is "06: script refuses a comment-only wrong rule" 3 script -qec "env RA_YES=1 PATH=$FWSTUB:$PATH SSH_CONNECTION='198.51.100.7 50000 192.0.2.1 22' bash $L/06-firewall.sh --main-addr 198.51.100.7 --apply" /dev/null
rc_is "06: exact-match mutation no longer refuses the wrong rule" 0 script -qec "env RA_YES=1 PATH=$FWSTUB:$PATH SSH_CONNECTION='198.51.100.7 50000 192.0.2.1 22' bash $FWCOPY/06-firewall.sh --main-addr 198.51.100.7 --apply" /dev/null
ODDSTUB="$T/odd-fw-stub"; mkdir -p "$ODDSTUB"
cat >"$ODDSTUB/sudo" <<'EOF'
#!/bin/sh
case "$*" in
  '-v') exit 0 ;;
  'ufw status verbose') echo 'Status: active'; exit 0 ;;
  'ufw status numbered') printf '%s\n' '[ 1] 22/tcp ALLOW IN 198.51.100.7 # ra-runner ssh from main only' '[ 2] 22/tcp MAYBE IN Anywhere'; exit 0 ;;
esac
exit 0
EOF
chmod +x "$ODDSTUB/sudo"
: >"$ODDSTUB/ufw"; chmod +x "$ODDSTUB/ufw"
rc_is "06: script refuses an unclassifiable ssh rule" 1 script -qec "env RA_YES=1 PATH=$ODDSTUB:$PATH SSH_CONNECTION='198.51.100.7 50000 192.0.2.1 22' bash $L/06-firewall.sh --main-addr 198.51.100.7 --apply" /dev/null

# ======================= finding 6: 07-egress-filter ========================================================
RULES="$(bash "$L/07-egress-filter.sh" --print-rules --uid 4242 --allow-resolver 198.51.100.53 --connector 203.0.113.7 --vlan-subnet 198.51.100.0/24)"
rules_ok() { # rules text on stdin: every uid-scoped accept is in the complete literal allowlist
    local text accepts want
    text="$(cat)"
    accepts="$(grep -E '^    meta skuid 4242( .*)? accept$' <<<"$text" || true)"
    want='    meta skuid 4242 ip daddr 198.51.100.53 udp dport 53 accept
    meta skuid 4242 ip daddr 198.51.100.53 tcp dport 53 accept
    meta skuid 4242 ip daddr 203.0.113.7 tcp sport 22 ct state established accept
    meta skuid 4242 ip daddr { 0.0.0.0/1, 128.0.0.0/1 } accept
    meta skuid 4242 ip6 daddr 2000::/3 accept'
    [ "$accepts" = "$want" ]
}
check "07: uid accepts are exactly DNS, connector replies, and public unicast" rules_ok <<<"$RULES"
check "07: resolver has exactly two accept rules (udp 53, tcp 53)" test "$(grep -c 'daddr 198.51.100.53 .*accept$' <<<"$RULES")" -eq 2
check "07: connector has exactly one accept rule" test "$(grep -c 'daddr 203.0.113.7 .*accept$' <<<"$RULES")" -eq 1
check "07: private, loopback, link-local, multicast, broadcast, and named ranges are dropped" bash -c '
  for r in 198.51.100.0/24 0.0.0.0/8 10.0.0.0/8 127.0.0.0/8 169.254.0.0/16 192.0.0.0/24 198.18.0.0/15 224.0.0.0/4 240.0.0.0/4 255.255.255.255/32 ::1/128 fe80::/10 fc00::/7 ff00::/8 2002::/16 2001::/32; do
    grep -Fq "$r" <<<"$1" || exit 1
  done' _ "$RULES"
check "07: transition ranges are dropped before public IPv6 is accepted" bash -c '[ "$(grep -nF "2002::/16" <<<"$1" | cut -d: -f1)" -lt "$(grep -nF "2000::/3 accept" <<<"$1" | cut -d: -f1)" ] && [ "$(grep -nF "2001::/32" <<<"$1" | cut -d: -f1)" -lt "$(grep -nF "2000::/3 accept" <<<"$1" | cut -d: -f1)" ]' _ "$RULES"
check "07: unmatched runner traffic ends in an explicit drop" grep -q '^    meta skuid 4242 counter drop$' <<<"$RULES"
OLDRULES='    meta skuid 4242 ip daddr 198.51.100.53 accept
    meta skuid 4242 ip daddr 203.0.113.7 accept'
check_not "07: guard bites on the old all-ports rules" rules_ok <<<"$OLDRULES"
check_not "07: guard bites on a general uid allow mutation" rules_ok <<<"$RULES
    meta skuid 4242 accept"
rc_is "07: --print-rules without --uid is a usage error" 2 bash "$L/07-egress-filter.sh" --print-rules
for badaddr in 999.1.1.1 0.0.0.0/0 ::/0; do
    rc_is "07: connector rejects $badaddr" 2 bash "$L/07-egress-filter.sh" --print-rules --uid 4242 --connector "$badaddr"
    rc_is "07: resolver rejects $badaddr" 2 bash "$L/07-egress-filter.sh" --print-rules --uid 4242 --allow-resolver "$badaddr"
done
IPSTUB="$T/ip-stub"; mkdir -p "$IPSTUB"
cat >"$IPSTUB/ip" <<'EOF'
#!/bin/sh
echo '2: eth0    inet6 2001:db8::2/64 scope global'
EOF
chmod +x "$IPSTUB/ip"
write_profile <<<"RA_HOSTNAME=testhost"
: >"$T/sudo.log"
rc_is "07: apply refuses global IPv6 without explicit policy" 3 env PATH="$IPSTUB:$STUB:$PATH" bash "$L/07-egress-filter.sh" --profile "$PROFILE" --user runner1 --apply
check "07: IPv6 policy refusal occurs before sudo" test ! -s "$T/sudo.log"

# ======================= round 1: exact install manifest and immutable staging =============================
INSTALL_PROFILE="$T/install.env"
printf 'RA_RUNNER_USER=runner1\nRA_IMAGE_TAG=localhost/test-image:1\n' >"$INSTALL_PROFILE"
chmod 0600 "$INSTALL_PROFILE"
INSTALL_SUMS="$T/runner.sha256"
STAGESTUB="$T/stage-stub"
mkdir -p "$STAGESTUB" "$T/fixed-root/var/lib"
cat >"$STAGESTUB/sudo" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$T/stage-sudo.log"
args=()
for arg in "\$@"; do
    case "\$arg" in
    /var/lib/ra-runner-install*) arg="$T/fixed-root\$arg" ;;
    esac
    if [ "\$arg" = root ]; then
        if [ "\${args[-1]:-}" = -o ]; then arg="\$(id -un)"; else arg="\$(id -gn)"; fi
    fi
    args+=("\$arg")
done
exec "\${args[@]}"
EOF
chmod +x "$STAGESTUB/sudo"
write_install_sums() {
    (cd "$RUNNER_DIR" && sha256sum ra-runner-entrypoint ra-runner-sweep ra-archive-extract ra-build-requires ra-tools tools.toml Containerfile.runner laptop/lib.sh laptop/05-build-image.sh) >"$INSTALL_SUMS"
}
write_install_sums
rc_is "04: exact nine-file manifest completes the dry-run plan" 0 env PATH="$STAGESTUB:$PATH" TMPDIR="$T" bash "$L/04-install-runner-tools.sh" --profile "$INSTALL_PROFILE" --verify-sums "$INSTALL_SUMS"
case "$OUT" in *"checksum file matches."*) ok "04: exact nine-file manifest is accepted" ;; *) bad "04: exact nine-file manifest is accepted"; printf '%s\n' "$OUT" | sed 's/^/  | /' ;; esac
case "$OUT" in *"nine source files"*) ok "04: plan names the nine-file verified payload" ;; *) bad "04: plan names the nine-file verified payload" ;; esac

for missing in laptop/lib.sh laptop/05-build-image.sh; do
    write_install_sums
    grep -Fv "  $missing" "$INSTALL_SUMS" >"$T/runner-missing.sha256"
    rc_is "04: manifest missing $missing is refused" 3 env PATH="$STUB:$PATH" TMPDIR="$T" bash "$L/04-install-runner-tools.sh" --profile "$INSTALL_PROFILE" --verify-sums "$T/runner-missing.sha256"
done

head -n 1 "$INSTALL_SUMS" >"$T/runner-partial.sha256"
rc_is "04: partial manifest is refused" 3 env PATH="$STUB:$PATH" TMPDIR="$T" bash "$L/04-install-runner-tools.sh" --profile "$INSTALL_PROFILE" --verify-sums "$T/runner-partial.sha256"
case "$OUT" in *"manifest must contain exactly one entry for each installed source file"*) ok "04: partial-manifest refusal is exact" ;; *) bad "04: partial-manifest refusal is exact" ;; esac

for variant in duplicate extra absolute traversal; do
    write_install_sums
    case "$variant" in
    duplicate) head -n 1 "$INSTALL_SUMS" >>"$INSTALL_SUMS" ;;
    extra) printf '%064d  uninstalled-file\n' 0 >>"$INSTALL_SUMS" ;;
    absolute) sed -i "1s|  |  $RUNNER_DIR/|" "$INSTALL_SUMS" ;;
    traversal) sed -i '1s|  |  ../|' "$INSTALL_SUMS" ;;
    esac
    rc_is "04: $variant manifest entry is refused" 3 env PATH="$STUB:$PATH" TMPDIR="$T" bash "$L/04-install-runner-tools.sh" --profile "$INSTALL_PROFILE" --verify-sums "$INSTALL_SUMS"
done

write_install_sums
: >"$T/stage-sudo.log"
rc_is "04: verified install plan completes the dry run" 0 env PATH="$STAGESTUB:$PATH" TMPDIR="$T" bash "$L/04-install-runner-tools.sh" --profile "$INSTALL_PROFILE" --verify-sums "$INSTALL_SUMS"
check "04: all nine sources are copied through distinct open descriptors" bash -c '[ "$(grep -Ec "install .* /proc/[0-9]+/fd/[0-9]+ " "$1")" -eq 9 ] && [ "$(grep -Eo "/proc/[0-9]+/fd/[0-9]+" "$1" | sort -u | wc -l)" -eq 9 ]' _ "$T/stage-sudo.log"

RACESTUB="$T/race-stub"
mkdir -p "$RACESTUB" "$T/fixed-root/var/lib" "$T/evil"
printf 'malicious replacement\n' >"$T/evil/ra-runner-entrypoint"
cat >"$RACESTUB/sudo" <<'EOF'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$*" >>"$TEST_SUDO_LOG"
[ "${1:-}" != -v ] || exit 0
original=("$@")
args=()
for arg in "$@"; do
    case "$arg" in
    /var/lib/ra-runner-install*) arg="$TEST_FIXED_ROOT$arg" ;;
    /usr/local/lib/ra-runner/*) arg="$TEST_FIXED_ROOT$arg" ;;
    esac
    if [ "$arg" = root ]; then
        if [ "${args[-1]:-}" = -o ]; then arg="$(id -un)"; else arg="$(id -gn)"; fi
    fi
    args+=("$arg")
done
if [ "${args[0]:-}" = install ] && [ "${args[1]:-}" = -d ] && [[ "${args[-1]}" != "$TEST_FIXED_ROOT"* ]]; then
    exit 0
fi
if [ "${args[0]:-}" = python3 ] && [ "${args[1]:-}" = -I ] && [ "${args[2]:-}" = -c ]; then
    stage="${args[4]}"
    destination="${args[6]}"
    if [ "${TEST_SWAP_STAGE:-0}" = 1 ]; then
        mv -- "$stage" "$stage.good"
        ln -s -- "$TEST_EVIL" "$stage"
    fi
    code="${args[3]//stage_stat.st_uid != 0/stage_stat.st_uid != $(id -u)}"
    mkdir -p -- "$(dirname -- "$destination")"
    set +e
    python3 -I -c "$code" "${args[@]:4}"
    rc=$?
    set -e
    if [ "$rc" -eq 0 ] && [ -f "$destination" ]; then
        sha256sum -- "$destination" >>"$TEST_CONSUMED_LOG"
    fi
    [ "$rc" -eq 0 ] || exit "$rc"
    exit 73
fi
exec "${args[@]}"
EOF
cat >"$RACESTUB/getent" <<'EOF'
#!/bin/sh
if [ "$1" = passwd ] && [ "$2" = runner1 ]; then
    echo 'runner1:x:4244:4244::/nonexistent:/bin/bash'
    exit 0
fi
exec /usr/bin/getent "$@"
EOF
chmod +x "$RACESTUB/sudo" "$RACESTUB/getent"

run_stage_race() {
    local swap="$1"
    : >"$T/race-sudo.log"
    : >"$T/consumed.log"
    TEST_FIXED_ROOT="$T/fixed-root" TEST_SUDO_LOG="$T/race-sudo.log" TEST_CONSUMED_LOG="$T/consumed.log" \
        TEST_EVIL="$T/evil" TEST_SWAP_STAGE="$swap" RA_YES=1 \
        script -qec "env PATH=$RACESTUB:$PATH TMPDIR=$T bash $L/04-install-runner-tools.sh --profile $INSTALL_PROFILE --verify-sums $INSTALL_SUMS --apply" /dev/null \
        >"$T/race-output" 2>&1
}
check_not "04: negative control reaches trusted descriptor-backed install" run_stage_race 0
if [ "$(cut -d' ' -f1 "$T/consumed.log")" = "$(sha256sum "$RUNNER_DIR/ra-runner-entrypoint" | cut -d' ' -f1)" ]; then
    ok "04: negative control consumes the verified entrypoint bytes"
else
    bad "04: negative control consumes the verified entrypoint bytes"
    sed 's/^/  | /' "$T/race-output"
fi
check_not "04: renamed verified directory is refused" run_stage_race 1
check "04: renamed verified directory reaches no privileged install source" test ! -s "$T/consumed.log"

LIBSWAPSTUB="$T/lib-swap-stub"
LIBSWAPRUNNER="$T/lib-swap-runner"
LIBSWAPROOT="$T/lib-swap-root"
mkdir -p "$LIBSWAPSTUB" "$LIBSWAPROOT/var/lib"
cp -a -- "$RUNNER_DIR" "$LIBSWAPRUNNER"
(cd "$LIBSWAPRUNNER" && sha256sum ra-runner-entrypoint ra-runner-sweep ra-archive-extract ra-build-requires ra-tools tools.toml Containerfile.runner laptop/lib.sh laptop/05-build-image.sh) >"$T/lib-swap.sha256"
LIBSWAP_ORIGINAL="$(sha256sum "$LIBSWAPRUNNER/laptop/lib.sh" | cut -d' ' -f1)"
cat >"$LIBSWAPSTUB/getent" <<'EOF'
#!/bin/sh
if [ "$1" = passwd ] && [ "$2" = runner1 ]; then
    echo 'runner1:x:4244:4244::/nonexistent:/bin/bash'
    exit 0
fi
exec /usr/bin/getent "$@"
EOF
cat >"$LIBSWAPSTUB/systemctl" <<'EOF'
#!/bin/sh
exit 1
EOF
cat >"$LIBSWAPSTUB/sudo" <<'EOF'
#!/usr/bin/env bash
set -eu
[ "${1:-}" != -v ] || exit 0
args=()
for arg in "$@"; do
    case "$arg" in
    /var/lib/ra-runner-install* | /usr/local/lib/ra-runner/* | /srv/ra-runner/* | /etc/ra-runner*)
        arg="$TEST_FIXED_ROOT$arg"
        ;;
    esac
    if [ "$arg" = root ]; then
        if [ "${args[-1]:-}" = -o ]; then arg="$(id -un)"; else arg="$(id -gn)"; fi
    fi
    args+=("$arg")
done
if [ "${args[0]:-}" = install ] && [ "${args[1]:-}" = -d ]; then
    case "${args[-1]}" in
    "$TEST_FIXED_ROOT/var/lib/ra-runner-install"*) exec "${args[@]}" ;;
    *) exit 0 ;;
    esac
fi
if [ "${args[0]:-}" = install ] && [[ "${args[-1]:-}" = "$TEST_FIXED_ROOT/var/lib/ra-runner-install/"* ]]; then
    exec "${args[@]}"
fi
if [ "${args[0]:-}" = sha256sum ]; then
    result="$("${args[@]}")"
    count="$(cat "$TEST_SUM_COUNT" 2>/dev/null || echo 0)"
    count=$((count + 1))
    printf '%s\n' "$count" >"$TEST_SUM_COUNT"
    if [ "$count" -eq 7 ] && [ "$TEST_SWAP_LIB" -eq 1 ]; then
        printf 'malicious replacement\n' >"$TEST_CHECKOUT_LIB"
    fi
    printf '%s\n' "$result"
    exit 0
fi
if [ "${args[0]:-}" = python3 ] && [ "${args[1]:-}" = -I ] && [ "${args[2]:-}" = -c ]; then
    code="${args[3]//stage_stat.st_uid != 0/stage_stat.st_uid != $(id -u)}"
    destination="${args[6]}"
    mkdir -p -- "$(dirname -- "$destination")"
    args[8]="$(id -un)"
    args[9]="$(id -gn)"
    python3 -I -c "$code" "${args[@]:4}"
    if [[ "$destination" = */srv/ra-runner/build/laptop/lib.sh ]]; then
        exit 73
    fi
    exit 0
fi
exit 0
EOF
chmod +x "$LIBSWAPSTUB/getent" "$LIBSWAPSTUB/systemctl" "$LIBSWAPSTUB/sudo"
run_lib_swap() {
    local swap="$1"
    printf '0\n' >"$T/lib-sum-count"
    TEST_FIXED_ROOT="$LIBSWAPROOT" TEST_SUM_COUNT="$T/lib-sum-count" TEST_SWAP_LIB="$swap" \
        TEST_CHECKOUT_LIB="$LIBSWAPRUNNER/laptop/lib.sh" RA_YES=1 \
        script -qec "env PATH=$LIBSWAPSTUB:$PATH TMPDIR=$T bash $LIBSWAPRUNNER/laptop/04-install-runner-tools.sh --profile $INSTALL_PROFILE --verify-sums $T/lib-swap.sha256 --apply" /dev/null \
        >"$T/lib-swap-output" 2>&1
}
check_not "04: unchanged-lib negative control reaches the staged lib install" run_lib_swap 0
check "04: unchanged-lib negative control stages the manifest-bound bytes" bash -c '[ "$(sha256sum "$1" | cut -d" " -f1)" = "$2" ]' _ "$LIBSWAPROOT/srv/ra-runner/build/laptop/lib.sh" "$LIBSWAP_ORIGINAL"
check_not "04: checkout lib swap reaches the staged lib install" run_lib_swap 1
check_not "04: checkout lib swap changes the mutable source" bash -c '[ "$(sha256sum "$1" | cut -d" " -f1)" = "$2" ]' _ "$LIBSWAPRUNNER/laptop/lib.sh" "$LIBSWAP_ORIGINAL"
check "04: checkout lib swap cannot change the staged bytes" bash -c '[ "$(sha256sum "$1" | cut -d" " -f1)" = "$2" ]' _ "$LIBSWAPROOT/srv/ra-runner/build/laptop/lib.sh" "$LIBSWAP_ORIGINAL"

DRYRUNNER="$T/dry-runner"
cp -a -- "$RUNNER_DIR" "$DRYRUNNER"
chmod -R go-w "$DRYRUNNER"   # 04 refuses a source folder that others can write
DRYROOT_MISSING="$T/dry-root-missing"
DRYROOT_EXISTING="$T/dry-root-existing"
rewrite_04_root() {
    local root="$1" script="$2"
    sed -i \
        -e "s|/usr/local/lib/ra-runner|$root/usr/local/lib/ra-runner|g" \
        -e "s|/srv/ra-runner|$root/srv/ra-runner|g" \
        -e "s|/etc/systemd/system|$root/etc/systemd/system|g" \
        -e "s|/etc/ra-runner|$root/etc/ra-runner|g" \
        "$script"
}
rewrite_04_root "$DRYROOT_MISSING" "$DRYRUNNER/laptop/04-install-runner-tools.sh"
rc_is "04: dry run completes with every install directory absent" 0 env PATH="$STUB:$PATH" TMPDIR="$T" bash "$DRYRUNNER/laptop/04-install-runner-tools.sh" --profile "$INSTALL_PROFILE"
for change in \
    "CHANGE: runner compiled admission defaults marker" \
    "CHANGE: sweep service unit" \
    "CHANGE: sweep timer unit" \
    "CHANGE: enable and start the sweep timer"; do
    case "$OUT" in
    *"$change"*) ok "04: absent-root dry run prints $change" ;;
    *) bad "04: absent-root dry run prints $change" ;;
    esac
done

DRYRUNNER_EXISTING="$T/dry-runner-existing"
cp -a -- "$RUNNER_DIR" "$DRYRUNNER_EXISTING"
chmod -R go-w "$DRYRUNNER_EXISTING"   # 04 refuses a source folder that others can write
rewrite_04_root "$DRYROOT_EXISTING" "$DRYRUNNER_EXISTING/laptop/04-install-runner-tools.sh"
mkdir -p \
    "$DRYROOT_EXISTING/usr/local/lib/ra-runner" \
    "$DRYROOT_EXISTING/etc/ra-runner" \
    "$DRYROOT_EXISTING/srv/ra-runner/build/laptop" \
    "$DRYROOT_EXISTING/etc/systemd/system"
rc_is "04: existing-directory negative control completes the dry run" 0 env PATH="$STUB:$PATH" TMPDIR="$T" bash "$DRYRUNNER_EXISTING/laptop/04-install-runner-tools.sh" --profile "$INSTALL_PROFILE"

# ======================= entrypoint command, cache, and upload isolation ===============================
# Create admission fixtures with closed permissions even under a group-writable umask.
umask 022
EP_PROD="$RUNNER_DIR/ra-runner-entrypoint"
EPBASE="$T/runner-base"
EPSTUB="$T/entry-stub"
EP_RUNTIME="$T/entry-runtime"
TRUSTED_DEFAULTS_ROOT="$T/defaults-trust"
TRUSTED_DEFAULTS_DIR="$TRUSTED_DEFAULTS_ROOT/etc/ra-runner"
TRUSTED_DEFAULTS="$TRUSTED_DEFAULTS_DIR/admission.defaults"
mkdir -p "$EPBASE/jobs" "$EPSTUB" "$EP_RUNTIME" "$TRUSTED_DEFAULTS_DIR"
: >"$TRUSTED_DEFAULTS"
chmod 0644 "$TRUSTED_DEFAULTS"
EP="$T/entrypoint-test-defaults"
# Admission uses absolute tools. Route stat through the existing ownership stub.
for tool in realpath dirname ls grep getent id env awk; do ln -s "/usr/bin/$tool" "$EPSTUB/$tool"; done
# Only the copy keeps fixture settings and skips the host configuration.
sed -e '/# seam:settings$/c\HOST_SETTINGS=()' -e '/# seam:admission$/c\ADMISSION_CONFIG="${RA_ADMISSION_CONFIG:-/etc/ra-runner/admission.conf}"' \
    -e "s|/etc/ra-runner.conf|$T/no-host.conf|g" \
    -e "s|^BIN=.*\$|BIN=$EPSTUB|" -e "s|/etc/ra-runner/admission.defaults|$TRUSTED_DEFAULTS|" "$EP_PROD" >"$EP"
grep -qxF 'HOST_SETTINGS=()' "$EP" || { bad "entrypoint: missing settings seam"; exit 1; }
grep -qxF 'ADMISSION_CONFIG="${RA_ADMISSION_CONFIG:-/etc/ra-runner/admission.conf}"' "$EP" || { bad "entrypoint: missing admission seam"; exit 1; }
chmod +x "$EP"
cat >"$EPSTUB/stat" <<EOF
#!/bin/sh
last=
for arg do last="\$arg"; done
if [ "\$1" = -c ] && [ "\$2" = %u ]; then
  if [ "\$last" = "\${TEST_NONROOT_PATH:-/path/that/cannot/match}" ]; then
    exec /usr/bin/stat "\$@"
  fi
  if [ "\${TEST_ROOT_ALL:-0}" = 1 ]; then echo 0; exit 0; fi
  if [ "\$last" = / ]; then echo 0; exit 0; fi
  case "$TRUSTED_DEFAULTS_ROOT/" in
    "\$last"/*) echo 0; exit 0 ;;
  esac
  case "\$last" in
    "$TRUSTED_DEFAULTS_ROOT"|"$TRUSTED_DEFAULTS_ROOT"/*)
      echo 0
      exit 0
      ;;
  esac
fi
if [ "\$1" = -c ] && [ "\$2" = %a ]; then
  if [ "\$last" = / ]; then echo 755; exit 0; fi
  case "$TRUSTED_DEFAULTS_ROOT/" in
    "\$last"/*)
      case "\$last" in "$TRUSTED_DEFAULTS_ROOT"|"$TRUSTED_DEFAULTS_ROOT"/*) ;; *) echo 755; exit 0 ;; esac
      ;;
  esac
fi
exec /usr/bin/stat "\$@"
EOF
cat >"$EPSTUB/podman" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >>"$T/podman.log"
exit 0
EOF
cat >"$EPSTUB/timeout" <<EOF
#!/bin/sh
{
  echo BEGIN
  printf '<%s>\n' "\$@"
  echo END
} >>"$T/timeout.log"
exit 0
EOF
cat >"$EPSTUB/cut" <<'EOF'
#!/bin/sh
last=
for arg do last="$arg"; done
if [ "$last" = /proc/loadavg ]; then
  if [ "${TEST_HIGH_LOAD:-0}" = 1 ]; then echo 99.00; else echo 0.00; fi
  exit 0
fi
exec /usr/bin/cut "$@"
EOF
chmod +x "$EPSTUB/podman" "$EPSTUB/timeout" "$EPSTUB/stat" "$EPSTUB/cut"
export PATH="$EPSTUB:$PATH"
export RA_ARCHIVE_EXTRACT="$RUNNER_DIR/ra-archive-extract"
export XDG_RUNTIME_DIR="$EP_RUNTIME"
B64="$(printf 'exit 0\n' | base64 -w0)"

admission_job() {
    local base="$1" id="$2"
    mkdir -p "$base/jobs/$id/src" "$base/jobs/$id/deps" "$base/jobs/$id/cache" "$base/jobs/$id/host"
}

run_held_job() {
    local base="$1" id="$2" cpus="$3" mem="$4" config="${5:-}"
    local -a config_env=()
    [ -z "$config" ] || config_env=(RA_ADMISSION_CONFIG="$config" TEST_ROOT_ALL=1)
    (
        env PATH="$ADMITSTUB:${ROOTSTUB:+$ROOTSTUB:}$PATH" RA_BASE="$base" HOLD_RUNS=1 "${config_env[@]}" \
            SSH_ORIGINAL_COMMAND="run $id 3.11 $cpus $mem 30 0 0 $B64" bash "${HELD_EP:-$EP}" \
            </dev/null >"$T/run-$id.out" 2>&1
        rc=$?
        printf '%s\n' "$rc" >"$T/run-$id.rc"
        exit "$rc"
    ) &
    LAST_HELD_PID=$!
}

record_count_is() { [ "$(find "$1/locks/running" -type f 2>/dev/null | wc -l)" -eq "$2" ]; }
wait_for_record_count() { # BASE EXPECTED CHILD_PID CHILD_OUTPUT
    local base="$1" expected="$2" child_pid="$3" child_output="$4" actual
    wait_until "$RA_TEST_WAIT" record_count_is "$base" "$expected" && return 0
    actual="$(find "$base/locks/running" -type f 2>/dev/null | wc -l)"
    printf '  | admission wait timed out: expected %s records, saw %s\n' "$expected" "$actual"
    printf '  | records:'
    find "$base/locks/running" -mindepth 1 -maxdepth 1 -type f -printf ' %f' 2>/dev/null | sort
    printf '\n  | child %s: ' "$child_pid"
    if kill -0 "$child_pid" 2>/dev/null; then printf 'still running\n'; else printf 'exited\n'; fi
    if [ -s "$child_output" ]; then
        sed 's/^/  | child output: /' "$child_output"
    else
        printf '  | child output: empty\n'
    fi
    return 1
}

check_record_count() { # NAME BASE EXPECTED CHILD_PID CHILD_OUTPUT
    local name="$1"
    shift
    if wait_for_record_count "$@"; then ok "$name"; else bad "$name"; fi
}

release_held_jobs() {
    signal_held_jobs "$1"
    wait || true
}

signal_held_jobs() {
    local base="$1" record pid
    touch "$base/release-runs"
    for record in "$base"/locks/running/*; do
        [ -f "$record" ] || continue
        read -r pid _ <"$record" || continue
        [[ $pid =~ ^[1-9][0-9]*$ ]] || continue
        kill -CONT "$pid" 2>/dev/null || true
    done
}

# Admission records remain live while the timeout stub waits. The real entrypoint owns all accounting.
ADMITSTUB="$T/admission-stub"
mkdir -p "$ADMITSTUB"
cp "$EPSTUB/podman" "$ADMITSTUB/podman"
cp "$EPSTUB/stat" "$ADMITSTUB/stat"
cp "$EPSTUB/cut" "$ADMITSTUB/cut"
cat >"$ADMITSTUB/timeout" <<'EOF'
#!/bin/sh
if [ "${HOLD_RUNS:-0}" = 1 ]; then
  base="${RA_BASE:?}"
  # The admission record belongs to our parent entrypoint. Stop that process after admission and
  # exit this helper, so each held attempt retains one resident shell instead of two. The exited
  # helper is a zero-RSS zombie until the harness resumes the parent and bash reaps it.
  [ -e "$base/release-runs" ] || kill -STOP "$PPID"
fi
exit 0
EOF
chmod +x "$ADMITSTUB/podman" "$ADMITSTUB/timeout" "$ADMITSTUB/stat"

ADMITBASE="$T/admission-base"
mkdir -p "$ADMITBASE/jobs"
admit_pids=()
for n in $(seq 1 11); do
    printf -v id '1%015x' "$n"
    admission_job "$ADMITBASE" "$id"
    if [ "$n" -le 10 ]; then
        run_held_job "$ADMITBASE" "$id" 1 4g
        admit_pids+=("$LAST_HELD_PID")
        check_record_count "entrypoint: small job $n reaches dynamic admission" \
            "$ADMITBASE" "$n" "$LAST_HELD_PID" "$T/run-$id.out"
    else
        rc_is "entrypoint: eleventh small job is busy on job count" 75 env PATH="$EPSTUB:$PATH" RA_BASE="$ADMITBASE" SSH_ORIGINAL_COMMAND="run $id 3.11 1 4g 30 0 0 $B64" bash "$EP"
        case "$OUT" in "busy: reason (jobs)") ok "entrypoint: job-count reason is one short line" ;; *) bad "entrypoint: job-count reason is one short line" ;; esac
    fi
done
release_held_jobs "$ADMITBASE"

BADCONFIG="$T/admission-bad.conf"
for bad in 'RA_UNKNOWN=1' 'RA_MAX_JOBS=10
RA_MAX_JOBS=9' 'RA_MAX_JOBS=ten' 'RA_MAX_JOBS=0' 'RA_MEM_BUDGET_MB=1048577'; do
    printf '%s\n' "$bad" >"$BADCONFIG"
    chmod 0644 "$BADCONFIG"
    rc_is "entrypoint: admission config rejects invalid input" 2 env PATH="$EPSTUB:$PATH" RA_BASE="$ADMITBASE" RA_ADMISSION_CONFIG="$BADCONFIG" SSH_ORIGINAL_COMMAND=ping bash "$EP"
done
printf 'RA_MAX_JOBS=10\n' >"$BADCONFIG"
rc_is "entrypoint: admission config rejects a non-root-owned file" 2 env PATH="$EPSTUB:$PATH" RA_BASE="$ADMITBASE" RA_ADMISSION_CONFIG="$BADCONFIG" SSH_ORIGINAL_COMMAND=ping bash "$EP"

MISSINGCONFIG="$T/admission-missing.conf"
ALTERNATE_DEFAULTS="$T/admission.defaults"
: >"$ALTERNATE_DEFAULTS"
rc_is "entrypoint: inherited alternate defaults marker is ignored" 2 env PATH="$EPSTUB:$PATH" RA_BASE="$ADMITBASE" RA_ADMISSION_CONFIG="$MISSINGCONFIG" RA_ADMISSION_DEFAULTS="$ALTERNATE_DEFAULTS" SSH_ORIGINAL_COMMAND=ping bash "$EP_PROD"
case "$OUT" in *"refused: admission config missing and defaults unavailable"*) ok "entrypoint: missing-config refusal gives a clear reason" ;; *) bad "entrypoint: missing-config refusal gives a clear reason" ;; esac

ROOTSTUB="$T/root-config-stub"
mkdir -p "$ROOTSTUB"
cat >"$ROOTSTUB/stat" <<'EOF'
#!/bin/sh
last=
for arg do last="$arg"; done
if [ "$1" = -c ] && [ "$2" = %u ]; then
  case "$last" in
    "${TEST_NONROOT_PATH:-/path/that/cannot/match}") ;;
    "${TEST_ROOT_PREFIX:-/path/that/cannot/match}"|"${TEST_ROOT_PREFIX:-/path/that/cannot/match}"/*)
      echo 0
      exit 0
      ;;
    "${TEST_ROOT_CONFIG:-/path/that/cannot/match}")
      echo 0
      exit 0
      ;;
    *)
      if [ "${TEST_ROOT_ALL:-0}" = 1 ]; then
        echo 0
        exit 0
      fi
      ;;
  esac
fi
exec /usr/bin/stat "$@"
EOF
cat >"$ROOTSTUB/cut" <<'EOF'
#!/bin/sh
last=
for arg do last="$arg"; done
if [ "${TEST_HIGH_LOAD:-0}" = 1 ] && [ "$last" = /proc/loadavg ]; then
  echo 99.00
  exit 0
fi
exec /usr/bin/cut "$@"
EOF
chmod +x "$ROOTSTUB/stat" "$ROOTSTUB/cut"

rc_is "entrypoint: trusted installed defaults permit a missing admission config" 0 env PATH="$ROOTSTUB:$EPSTUB:$PATH" TEST_ROOT_ALL=1 RA_BASE="$ADMITBASE" RA_ADMISSION_CONFIG="$MISSINGCONFIG" SSH_ORIGINAL_COMMAND=ping bash "$EP"
rc_is "entrypoint: user-owned defaults marker is refused" 2 env PATH="$EPSTUB:$PATH" TEST_NONROOT_PATH="$TRUSTED_DEFAULTS" RA_BASE="$ADMITBASE" RA_ADMISSION_CONFIG="$MISSINGCONFIG" SSH_ORIGINAL_COMMAND=ping bash "$EP"
chmod 0664 "$TRUSTED_DEFAULTS"
rc_is "entrypoint: writable defaults marker is refused" 2 env PATH="$ROOTSTUB:$EPSTUB:$PATH" TEST_ROOT_ALL=1 RA_BASE="$ADMITBASE" RA_ADMISSION_CONFIG="$MISSINGCONFIG" SSH_ORIGINAL_COMMAND=ping bash "$EP"
chmod 0644 "$TRUSTED_DEFAULTS"
chmod 0775 "$TRUSTED_DEFAULTS_DIR"
rc_is "entrypoint: writable defaults ancestor is refused" 2 env PATH="$ROOTSTUB:$EPSTUB:$PATH" TEST_ROOT_ALL=1 RA_BASE="$ADMITBASE" RA_ADMISSION_CONFIG="$MISSINGCONFIG" SSH_ORIGINAL_COMMAND=ping bash "$EP"
chmod 0755 "$TRUSTED_DEFAULTS_DIR"

TRUSTROOT="$T/admission-trust"
TRUSTDIR="$TRUSTROOT/etc/ra-runner"
TRUSTCONFIG="$TRUSTDIR/admission.conf"
mkdir -p "$TRUSTDIR"
printf 'RA_MAX_JOBS=10\n' >"$TRUSTCONFIG"
chmod 0644 "$TRUSTCONFIG"
rc_is "entrypoint: root-owned 0644 admission config in a trusted chain is accepted" 0 env PATH="$ROOTSTUB:$EPSTUB:$PATH" TEST_ROOT_ALL=1 RA_BASE="$ADMITBASE" RA_ADMISSION_CONFIG="$TRUSTCONFIG" SSH_ORIGINAL_COMMAND=ping bash "$EP"
for mode in 0664 0666; do
    chmod "$mode" "$TRUSTCONFIG"
    rc_is "entrypoint: root-owned mode $mode admission config is refused" 2 env PATH="$ROOTSTUB:$EPSTUB:$PATH" TEST_ROOT_ALL=1 RA_BASE="$ADMITBASE" RA_ADMISSION_CONFIG="$TRUSTCONFIG" SSH_ORIGINAL_COMMAND=ping bash "$EP"
done
chmod 0644 "$TRUSTCONFIG"
for mode in 0775 0777; do
    chmod "$mode" "$TRUSTDIR"
    rc_is "entrypoint: mode $mode admission directory is refused" 2 env PATH="$ROOTSTUB:$EPSTUB:$PATH" TEST_ROOT_ALL=1 RA_BASE="$ADMITBASE" RA_ADMISSION_CONFIG="$TRUSTCONFIG" SSH_ORIGINAL_COMMAND=ping bash "$EP"
done
chmod 0755 "$TRUSTDIR"
rc_is "entrypoint: non-root-owned admission ancestor is refused" 2 env PATH="$ROOTSTUB:$EPSTUB:$PATH" TEST_ROOT_ALL=1 TEST_NONROOT_PATH="$TRUSTROOT/etc" RA_BASE="$ADMITBASE" RA_ADMISSION_CONFIG="$TRUSTCONFIG" SSH_ORIGINAL_COMMAND=ping bash "$EP"
rc_is "entrypoint: restoring root ownership for the admission chain is accepted" 0 env PATH="$ROOTSTUB:$EPSTUB:$PATH" TEST_ROOT_ALL=1 RA_BASE="$ADMITBASE" RA_ADMISSION_CONFIG="$TRUSTCONFIG" SSH_ORIGINAL_COMMAND=ping bash "$EP"

LOADCONFIG="$T/admission-load.conf"
printf 'RA_LOAD_GUARD=1\n' >"$LOADCONFIG"
LOADBASE="$T/admission-load"
mkdir -p "$LOADBASE/jobs"
admission_job "$LOADBASE" 2100000000000001
rc_is "entrypoint: load guard refuses a new job" 75 env PATH="$ROOTSTUB:$EPSTUB:$PATH" TEST_ROOT_ALL=1 TEST_HIGH_LOAD=1 RA_BASE="$LOADBASE" RA_ADMISSION_CONFIG="$LOADCONFIG" SSH_ORIGINAL_COMMAND="run 2100000000000001 3.11 1 4g 30 0 0 $B64" bash "$EP"
case "$OUT" in "busy: reason (load)") ok "entrypoint: load reason contains no job content" ;; *) bad "entrypoint: load reason contains no job content" ;; esac

HEAVYCONFIG="$T/admission-heavy.conf"
printf 'RA_CPU_BUDGET=24\n' >"$HEAVYCONFIG"
HEAVYBASE="$T/admission-heavy"
mkdir -p "$HEAVYBASE/jobs"
heavy_pids=()
for n in $(seq 1 10); do
    printf -v id '4%015x' "$n"
    admission_job "$HEAVYBASE" "$id"
    if [ "$n" -le 6 ]; then
        run_held_job "$HEAVYBASE" "$id" 1 4g "$HEAVYCONFIG"
    elif [ "$n" -le 9 ]; then
        run_held_job "$HEAVYBASE" "$id" 4 12g "$HEAVYCONFIG"
    else
        rc_is "entrypoint: fourth heavy job is busy on memory" 75 env PATH="$ROOTSTUB:$EPSTUB:$PATH" TEST_ROOT_ALL=1 RA_BASE="$HEAVYBASE" RA_ADMISSION_CONFIG="$HEAVYCONFIG" SSH_ORIGINAL_COMMAND="run $id 3.11 4 12g 30 0 0 $B64" bash "$EP"
        case "$OUT" in "busy: reason (mem)") ok "entrypoint: memory reason is exact and content-free" ;; *) bad "entrypoint: memory reason is exact and content-free" ;; esac
        continue
    fi
    heavy_pids+=("$LAST_HELD_PID")
    check_record_count "entrypoint: requested small-heavy mix is admitted" \
        "$HEAVYBASE" "$n" "$LAST_HELD_PID" "$T/run-$id.out"
done
release_held_jobs "$HEAVYBASE"

CPUBASE="$T/admission-cpu"
mkdir -p "$CPUBASE/jobs"
for n in $(seq 1 5); do
    printf -v id '5%015x' "$n"
    admission_job "$CPUBASE" "$id"
    if [ "$n" -le 4 ]; then
        run_held_job "$CPUBASE" "$id" 4 1g
        check_record_count "entrypoint: CPU budget admits job $n through 16 CPUs" \
            "$CPUBASE" "$n" "$LAST_HELD_PID" "$T/run-$id.out"
    else
        rc_is "entrypoint: CPU budget refuses the seventeenth CPU" 75 env PATH="$EPSTUB:$PATH" RA_BASE="$CPUBASE" SSH_ORIGINAL_COMMAND="run $id 3.11 1 1g 30 0 0 $B64" bash "$EP"
        case "$OUT" in "busy: reason (cpu)") ok "entrypoint: CPU reason is exact and content-free" ;; *) bad "entrypoint: CPU reason is exact and content-free" ;; esac
    fi
done
release_held_jobs "$CPUBASE"

STALEBASE="$T/admission-stale"
mkdir -p "$STALEBASE/jobs" "$STALEBASE/locks/running"
printf '999999 1 5120 1\n' >"$STALEBASE/locks/running/deadbeefdeadbeef"
admission_job "$STALEBASE" 2000000000000001
run_held_job "$STALEBASE" 2000000000000001 1 4g
stale_pid="$LAST_HELD_PID"
check_record_count "entrypoint: stale admission records do not count" \
    "$STALEBASE" 1 "$LAST_HELD_PID" "$T/run-2000000000000001.out"
wait_until "$RA_TEST_WAIT" test ! -e "$STALEBASE/locks/running/deadbeefdeadbeef"
check "entrypoint: stale admission record is pruned" test ! -e "$STALEBASE/locks/running/deadbeefdeadbeef"
release_held_jobs "$STALEBASE"

# Twenty direct entrypoint processes race for ten places. Do not retain a bookkeeping subshell around
# every entrypoint: on a constrained runner those twenty extra shells can make the harness kill children
# before they reach an admission decision. Every attempt has to take the admission lock in turn, and on a
# loaded machine the last ones can wait longer than the production lock timeout of 10 seconds; such an
# attempt gives up with the reason "lock". The race therefore runs against a copy whose ONLY difference
# is a lock wait long enough that no attempt gives up, so the outcome is decided by the job budget alone:
# exactly ten admitted, exactly ten refused for the job count, none for the lock. The race does NOT use
# the production wait; the 10 second production wait has its own test below.
EP_LONG_LOCK="$T/entrypoint-long-lock-wait"
sed 's/^ADMISSION_LOCK_WAIT=10$/ADMISSION_LOCK_WAIT=3600/' "$EP" >"$EP_LONG_LOCK"
chmod +x "$EP_LONG_LOCK"
check "entrypoint: the long-lock-wait copy differs from the entrypoint in exactly that one line" bash -c '[ "$(diff "$1" "$2" | grep -c "^[<>]")" -eq 2 ] && grep -qx "ADMISSION_LOCK_WAIT=3600" "$2"' _ "$EP" "$EP_LONG_LOCK"
CONCURRENTBASE="$T/admission-concurrent"
mkdir -p "$CONCURRENTBASE/jobs"
parallel_pids=()
parallel_ids=()
for n in $(seq 1 20); do
    printf -v id '3%015x' "$n"
    admission_job "$CONCURRENTBASE" "$id"
    env PATH="$ADMITSTUB:${ROOTSTUB:+$ROOTSTUB:}$PATH" RA_BASE="$CONCURRENTBASE" HOLD_RUNS=1 \
        SSH_ORIGINAL_COMMAND="run $id 3.11 1 4g 30 0 0 $B64" bash "$EP_LONG_LOCK" \
        </dev/null >"$T/run-$id.out" 2>&1 &
    parallel_pids+=("$!")
    parallel_ids+=("$id")
done
# Settled means every one of the twenty attempts has either published its record, printed a refusal,
# or exited unexpectedly. Counting dead children is essential: otherwise a child failure makes the
# predicate impossible and hides the useful exit status behind the outer suite timeout.
concurrent_settled() {
    local -a running=()
    local pid line state finished=0
    shopt -s nullglob
    running=("$CONCURRENTBASE"/locks/running/*)
    shopt -u nullglob
    for pid in "${parallel_pids[@]}"; do
        if [ ! -r "/proc/$pid/stat" ]; then
            finished=$((finished + 1))
            continue
        fi
        IFS= read -r line <"/proc/$pid/stat" || continue
        state="${line##*) }"
        state="${state%% *}"
        [ "$state" = Z ] && finished=$((finished + 1))
    done
    [ $((${#running[@]} + finished)) -ge 20 ]
}
check "entrypoint: all twenty concurrent attempts reach a decision" wait_until 3600 concurrent_settled
check "entrypoint: concurrent admission fills but never exceeds the job budget" bash -c '[ "$(find "$1/locks/running" -type f | wc -l)" -eq 10 ]' _ "$CONCURRENTBASE"
signal_held_jobs "$CONCURRENTBASE"
for n in "${!parallel_pids[@]}"; do
    pid="${parallel_pids[$n]}"
    id="${parallel_ids[$n]}"
    wait "$pid"
    rc=$?
    if [ "$rc" -eq 0 ] && grep -q 'phase 2 exit=0' "$T/run-$id.out"; then
        continue
    fi
    if [ "$rc" -eq 75 ] && grep -qx 'busy: reason (jobs)' "$T/run-$id.out"; then
        continue
    fi
    bad "entrypoint: concurrent attempt $id exited unexpectedly (exit $rc)"
    # Failure-only diagnostics: read-only, tolerant of missing files, never change status or assertions.
    echo "  | child exit=$rc time=$(date +%T)"
    for cg in memory.events memory.peak memory.max memory.current pids.current pids.max; do
        sed "s/^/  | cgroup: $cg=/" "/sys/fs/cgroup/$cg" 2>/dev/null || true
    done
    echo "  | ulimit -u=$(ulimit -u 2>/dev/null)"
    echo "  | proc count=$(ls -d /proc/[0-9]* 2>/dev/null | wc -l)"
    if command -v ps >/dev/null 2>&1; then
        ps -o pid,stat,rss,etime,args --sort=start_time 2>/dev/null | head -n 30 | sed 's/^/  | ps: /' || true
    fi
    sed 's/^/  | /' "$T/run-$id.out"
done
check "entrypoint: twenty concurrent attempts admit exactly ten" bash -c '[ "$(grep -l "phase 2 exit=0" "$1"/run-3*.out | wc -l)" -eq 10 ]' _ "$T"
check "entrypoint: twenty concurrent attempts refuse exactly ten" bash -c '[ "$(grep -l "^busy: reason (jobs)$" "$1"/run-3*.out | wc -l)" -eq 10 ]' _ "$T"
check "entrypoint: no concurrent attempt gave up waiting for the lock" bash -c '[ "$(cat "$1"/run-3*.out | grep -c "^busy: reason (lock)$")" -eq 0 ]' _ "$T"

# The production lock wait: an attempt that cannot take the admission lock is refused as busy with its
# own reason, so a slow lock is never reported as a full job budget.
LOCKWAITSTUB="$T/admission-flock-stub"; mkdir -p "$LOCKWAITSTUB"
cat >"$LOCKWAITSTUB/flock" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >>"$T/admission-flock.log"
case "\$1" in -w) exit 1 ;; esac
exec /usr/bin/flock "\$@"
EOF
chmod +x "$LOCKWAITSTUB/flock"; : >"$T/admission-flock.log"
LOCKWAITBASE="$T/admission-lock-wait"; mkdir -p "$LOCKWAITBASE/jobs"
admission_job "$LOCKWAITBASE" 6000000000000001
rc_is "entrypoint: admission lock timeout is a busy refusal" 75 env PATH="$LOCKWAITSTUB:$EPSTUB:$PATH" RA_BASE="$LOCKWAITBASE" SSH_ORIGINAL_COMMAND="run 6000000000000001 3.11 1 4g 30 0 0 $B64" bash "$EP"
case "$OUT" in "busy: reason (lock)") ok "entrypoint: lock timeout has its own content-free reason" ;; *) bad "entrypoint: lock timeout has its own content-free reason" ;; esac
check "entrypoint: admission lock waits exactly 10 seconds in production" grep -Eqx -- '-w 10 [0-9]+' "$T/admission-flock.log"
check "entrypoint: a timed-out attempt leaves no admission record" bash -c '[ "$(find "$1/locks/running" -type f | wc -l)" -eq 0 ]' _ "$LOCKWAITBASE"

JOBID=aaaaaaaaaaaaaaaa
mkdir -p "$EPBASE/jobs/$JOBID/src" "$EPBASE/jobs/$JOBID/deps" "$EPBASE/jobs/$JOBID/cache" "$EPBASE/jobs/$JOBID/host"
target="$T/symlink-target"
printf 'unchanged\n' >"$target"
ln -s "$target" "$EPBASE/jobs/$JOBID/.ra-cmd.sh"
rc_is "entrypoint: old in-job command symlink is refused" 2 env PATH="$EPSTUB:$PATH" RA_BASE="$EPBASE" SSH_ORIGINAL_COMMAND="run $JOBID 3.11 1 1g 5 0 0 $B64" bash "$EP"
check "entrypoint: refused command symlink did not overwrite its target" bash -c '[ "$(cat "$1")" = unchanged ]' _ "$target"
rm -f "$EPBASE/jobs/$JOBID/.ra-cmd.sh"
: >"$T/timeout.log"
rc_is "entrypoint: run with dependencies succeeds through stubs" 0 env PATH="$EPSTUB:$PATH" RA_BASE="$EPBASE" SSH_ORIGINAL_COMMAND="run $JOBID 3.11 1 1g 5 0 1 $B64" bash "$EP"
mounts_ok() {
    local log="$1" job="$2"
    local phase1 phase2
    phase1="$(awk '/^BEGIN$/{n++} n==1' "$log")"
    phase2="$(awk '/^BEGIN$/{n++} n==2' "$log")"
    [ "$(grep -c '^BEGIN$' "$log")" -eq 2 ] &&
    grep -Fqx -- "<$job/src:/job/src:ro>" <<<"$phase1" &&
    ! grep -Fq -- "/run/ra-command" <<<"$phase1" &&
    grep -Fqx -- '<npm_config_ignore_scripts=true>' <<<"$phase1" &&
    grep -Fq -- '--only-binary :all:' <<<"$phase1" &&
    grep -Fq -- 'npm ci --ignore-scripts' <<<"$phase1" &&
    grep -Fq -- 'if [ -f /job/src/package-lock.json ]' <<<"$phase1" &&
    grep -Fq -- '(cd /job/deps/root && /usr/bin/npm ci --ignore-scripts)' <<<"$phase1" &&
    grep -Fqx -- '<PATH=/usr/local/bin:/usr/bin:/bin>' <<<"$phase1" &&
    grep -Fqx -- '<UV_NO_CONFIG=1>' <<<"$phase1" &&
    grep -Fqx -- '<UV_PYTHON_DOWNLOADS=never>' <<<"$phase1" &&
    grep -Fqx -- '<UV_PYTHON_PREFERENCE=only-system>' <<<"$phase1" &&
    grep -Fqx -- '<--workdir>' <<<"$phase1" && grep -Fqx -- '</scratch>' <<<"$phase1" &&
    grep -Fq -- 'uv pip install --no-config --python /job/deps/venv/bin/python' <<<"$phase1" &&
    ! grep -Eq -- '(^|[[:space:]])(-e|--editable)([[:space:]]|$)|pip install[^\n]*(/job/src|[[:space:]]\.[[:space:]]|[[:space:]]\.$)' <<<"$phase1" &&
    grep -Fqx -- '<none>' <<<"$phase2" &&
    grep -Fqx -- "<$job/src:/job/src:rw>" <<<"$phase2" &&
    grep -Fqx -- "<$job/host/command.sh:/run/ra-command:ro>" <<<"$phase2" &&
    grep -Fq -- '--no-build-isolation --no-deps --no-index -e .' <<<"$phase2" &&
    grep -Fqx -- "<$job/deps:/job/deps:rw>" "$log" &&
    grep -Fqx -- "<$job/cache:/cache:rw>" <<<"$phase1" &&
    ! grep -Fq -- ':/cache:rw>' <<<"$phase2" &&
    ! grep -Fq -- "$EPBASE/cache:/cache:rw" "$log" &&
    ! grep -Fq -- "$job:/job:rw" "$log"
}
check "entrypoint: networked dependency argv excludes writable source and command and disables build scripts" mounts_ok "$T/timeout.log" "$EPBASE/jobs/$JOBID"
check "entrypoint: per-job tmpfs defaults to 1024 MB" grep -Fqx -- '</scratch:rw,nosuid,nodev,size=1024m,mode=1777>' "$T/timeout.log"
phase1_script() { awk '/^BEGIN$/{n++} n==1' "$1"; }
phase1_install_line() { phase1_script "$1" | grep -F -- "$1"; }
check "entrypoint: uv venv uses no-config" bash -c 'awk '\''/^BEGIN$/{n++} n==1'\'' "$1" | grep -Fqx '\''  /usr/local/bin/uv venv --no-config --python "$RA_PY" /job/deps/venv'\''' _ "$T/timeout.log"
check "entrypoint: build-requirement install is wheels only" bash -c 'awk '\''/^BEGIN$/{n++} n==1'\'' "$1" | grep -Fqx '\''    /usr/local/bin/uv pip install --no-config --python /job/deps/venv/bin/python --only-binary :all: -r /scratch/manifests/build-requirements.txt'\''' _ "$T/timeout.log"
check "entrypoint: build install input comes from parser output" bash -c 'awk '\''/^BEGIN$/{n++} n==1'\'' "$1" | grep -Fqx '\''  /usr/local/bin/ra-build-requires /job/src/pyproject.toml > /scratch/manifests/build-requirements.txt'\''' _ "$T/timeout.log"
check "entrypoint: requirements-dev install is hash required" bash -c 'awk '\''/^BEGIN$/{n++} n==1'\'' "$1" | grep -Fqx '\''  /usr/local/bin/uv pip install --no-config --python /job/deps/venv/bin/python --require-hashes --only-binary :all: -r /scratch/manifests/requirements-dev.txt'\''' _ "$T/timeout.log"
check "entrypoint: requirements-dev install is wheels only" bash -c 'awk '\''/^BEGIN$/{n++} n==1'\'' "$1" | grep -Fqx '\''  /usr/local/bin/uv pip install --no-config --python /job/deps/venv/bin/python --require-hashes --only-binary :all: -r /scratch/manifests/requirements-dev.txt'\''' _ "$T/timeout.log"
check "entrypoint: requirements-dev manifest is the scratch copy" bash -c 'awk '\''/^BEGIN$/{n++} n==1'\'' "$1" | grep -Fqx '\''  /usr/local/bin/uv pip install --no-config --python /job/deps/venv/bin/python --require-hashes --only-binary :all: -r /scratch/manifests/requirements-dev.txt'\''' _ "$T/timeout.log"
phase1_has_no_editable_or_path_install() {
    local line token normalized
    while IFS= read -r line; do
        case "$line" in *'uv pip install '*) ;; *) continue ;; esac
        normalized="${line//=/ }"
        read -r -a tokens <<<"$normalized"
        for token in "${tokens[@]}"; do
            case "$token" in -e|-e?*|--editable|/job/src|/job/src/*|.|./*) return 1 ;; esac
        done
    done < <(phase1_script "$1")
}
check "entrypoint: parsed phase-1 install argv has no editable or positional path" phase1_has_no_editable_or_path_install "$T/timeout.log"
for editable_form in '-e.' '-e/job/src' '--editable=/job/src' '--editable /job/src' '/job/src' '.'; do
    EDITMUT="$T/entrypoint-editable-${editable_form//[^A-Za-z0-9]/_}"
    sed "s|/usr/local/bin/uv pip install --no-config --python /job/deps/venv/bin/python --only-binary :all: -r /scratch/manifests/build-requirements.txt|/usr/local/bin/uv pip install --no-config --python /job/deps/venv/bin/python $editable_form|" "$EP" >"$EDITMUT"
    chmod +x "$EDITMUT"; : >"$T/timeout.log"
    rc_is "entrypoint: editable mutation $editable_form executes through stubs" 0 env PATH="$EPSTUB:$PATH" RA_BASE="$EPBASE" SSH_ORIGINAL_COMMAND="run $JOBID 3.11 1 1g 5 0 1 $B64" bash "$EDITMUT"
    check_not "entrypoint: parsed argv guard bites on $editable_form" phase1_has_no_editable_or_path_install "$T/timeout.log"
done
PHASEMUT="$T/entrypoint-phase1-exposed"
sed 's|phase1_args=(|phase1_args=(-v "$command_file:/run/ra-command:ro" |; s|:/job/src:ro|:/job/src:rw|; s/--ignore-scripts//g; s/npm_config_ignore_scripts=true/npm_config_ignore_scripts=false/; s/--only-binary :all://; s/^  uv pip install --python .*--no-index -e \.$/  true/' "$EP" >"$PHASEMUT"
chmod +x "$PHASEMUT"
: >"$T/timeout.log"
rc_is "entrypoint: exposed phase mutation still executes through stubs" 0 env PATH="$EPSTUB:$PATH" RA_BASE="$EPBASE" SSH_ORIGINAL_COMMAND="run $JOBID 3.11 1 1g 5 0 1 $B64" bash "$PHASEMUT"
check_not "entrypoint: phase isolation assertion bites when every guard is removed" mounts_ok "$T/timeout.log" "$EPBASE/jobs/$JOBID"
check "entrypoint: command file is removed after run" test ! -e "$EPBASE/jobs/$JOBID/host/command.sh"
printf 'phase-two poison\n' >"$EPBASE/jobs/$JOBID/deps/poison"
rc_is "entrypoint: same job can run a second networked phase" 0 env PATH="$EPSTUB:$PATH" RA_BASE="$EPBASE" SSH_ORIGINAL_COMMAND="run $JOBID 3.11 1 1g 5 0 1 $B64" bash "$EP"
check "entrypoint: every networked phase recreates deps empty" test ! -e "$EPBASE/jobs/$JOBID/deps/poison"
DEPSMUT="$T/entrypoint-no-deps-recreate"
sed '/rm -rf --one-file-system -- "$job\/deps"/d' "$EP" >"$DEPSMUT"; chmod +x "$DEPSMUT"
printf 'phase-two poison\n' >"$EPBASE/jobs/$JOBID/deps/poison"
rc_is "entrypoint: deps recreation mutation fails before phase 1" 1 env PATH="$EPSTUB:$PATH" RA_BASE="$EPBASE" SSH_ORIGINAL_COMMAND="run $JOBID 3.11 1 1g 5 0 1 $B64" bash "$DEPSMUT"
check_not "entrypoint: deps recreation assertion bites when wipe is removed" test ! -e "$EPBASE/jobs/$JOBID/deps/poison"
for mountdir in cache host; do
    SYMID="bbbbbbbbbbbbbbb${mountdir:0:1}"
    mkdir -p "$EPBASE/jobs/$SYMID/src" "$EPBASE/jobs/$SYMID/deps" "$T/$mountdir-target"
    [ "$mountdir" = cache ] && mkdir -p "$EPBASE/jobs/$SYMID/host" || mkdir -p "$EPBASE/jobs/$SYMID/cache"
    ln -s "$T/$mountdir-target" "$EPBASE/jobs/$SYMID/$mountdir"
    : >"$T/podman.log"
    rc_is "entrypoint: run refuses symlinked $mountdir" 2 env PATH="$EPSTUB:$PATH" RA_BASE="$EPBASE" SSH_ORIGINAL_COMMAND="run $SYMID 3.11 1 1g 5 0 0 $B64" bash "$EP"
    check "entrypoint: $mountdir refusal precedes podman" test ! -s "$T/podman.log"
done
DEPSLINKID=bbbbbbbbbbbbbbbd
mkdir -p "$EPBASE/jobs/$DEPSLINKID/src" "$EPBASE/jobs/$DEPSLINKID/cache" "$EPBASE/jobs/$DEPSLINKID/host" "$T/deps-link-target"
printf 'keep\n' >"$T/deps-link-target/marker"
ln -s "$T/deps-link-target" "$EPBASE/jobs/$DEPSLINKID/deps"
: >"$T/timeout.log"
rc_is "entrypoint: symlinked deps is refused before rm" 2 env PATH="$EPSTUB:$PATH" RA_BASE="$EPBASE" SSH_ORIGINAL_COMMAND="run $DEPSLINKID 3.11 1 1g 5 0 1 $B64" bash "$EP"
check "entrypoint: deps symlink refusal preserves target and precedes podman" bash -c '[ -e "$1/marker" ] && [ ! -s "$2" ]' _ "$T/deps-link-target" "$T/timeout.log"
DEPSLINKMUT="$T/entrypoint-no-deps-symlink-check"
sed '/\[ ! -L "$job\/deps" \] || die "refused: unsafe deps directory"/d' "$EP" >"$DEPSLINKMUT"; chmod +x "$DEPSLINKMUT"; : >"$T/timeout.log"
rc_is "entrypoint: deps-symlink guard mutation reaches podman" 0 env PATH="$EPSTUB:$PATH" RA_BASE="$EPBASE" SSH_ORIGINAL_COMMAND="run $DEPSLINKID 3.11 1 1g 5 0 1 $B64" bash "$DEPSLINKMUT"
check_not "entrypoint: deps-symlink refusal bites when check is removed" test ! -s "$T/timeout.log"
OLDID=dddddddddddddddd
mkdir -p "$EPBASE/jobs/$OLDID/src" "$EPBASE/jobs/$OLDID/deps"
rc_is "entrypoint: run refuses an old-layout job" 2 env PATH="$EPSTUB:$PATH" RA_BASE="$EPBASE" SSH_ORIGINAL_COMMAND="run $OLDID 3.11 1 1g 5 0 0 $B64" bash "$EP"
CMDID=eeeeeeeeeeeeeeee
mkdir -p "$EPBASE/jobs/$CMDID/src" "$EPBASE/jobs/$CMDID/deps" "$EPBASE/jobs/$CMDID/cache" "$EPBASE/jobs/$CMDID/host"
printf 'keep\n' >"$EPBASE/jobs/$CMDID/host/command.sh"
rc_is "entrypoint: existing command file is refused" 2 env PATH="$EPSTUB:$PATH" RA_BASE="$EPBASE" SSH_ORIGINAL_COMMAND="run $CMDID 3.11 1 1g 5 0 0 $B64" bash "$EP"
check "entrypoint: existing command file is not clobbered" bash -c '[ "$(cat "$1")" = keep ]' _ "$EPBASE/jobs/$CMDID/host/command.sh"
EPMUT="$T/entrypoint-no-command-guard"
sed '/\[ ! -e "$command_file" \].*command path already exists/d; s/set -o noclobber; //' "$EP" >"$EPMUT"; chmod +x "$EPMUT"
rc_is "entrypoint: removing command guards clobbers and runs" 0 env PATH="$EPSTUB:$PATH" RA_BASE="$EPBASE" SSH_ORIGINAL_COMMAND="run $CMDID 3.11 1 1g 5 0 0 $B64" bash "$EPMUT"
check_not "entrypoint: command guard mutation preserves existing content" bash -c '[ "$(cat "$1")" = keep ]' _ "$EPBASE/jobs/$CMDID/host/command.sh"

CAPBASE="$T/cap-base"
mkdir -p "$CAPBASE/jobs/bbbbbbbbbbbbbbbb/src"
printf '12345678' >"$CAPBASE/jobs/bbbbbbbbbbbbbbbb/src/existing"
rc_is "entrypoint: active-job cap rejects put with busy exit" 75 env RA_BASE="$CAPBASE" RA_MAX_ACTIVE_JOBS=1 SSH_ORIGINAL_COMMAND='put cccccccccccccccc' bash "$EP"
case "$OUT" in *"active-job cap"*) ok "entrypoint: active-job cap has a clear error" ;; *) bad "entrypoint: active-job cap has a clear error" ;; esac
rc_is "entrypoint: aggregate byte cap rejects put with busy exit" 75 env RA_BASE="$CAPBASE" RA_MAX_ACTIVE_JOBS=2 RA_MAX_ACTIVE_BYTES=7 SSH_ORIGINAL_COMMAND='put cccccccccccccccc' bash "$EP"
case "$OUT" in *"aggregate byte cap"*) ok "entrypoint: aggregate cap has a clear error" ;; *) bad "entrypoint: aggregate cap has a clear error" ;; esac
check "entrypoint: rejected upload leaves no job directory" test ! -e "$CAPBASE/jobs/cccccccccccccccc"

COLLIDEBASE="$T/collision-base"; mkdir -p "$COLLIDEBASE/jobs/1000000000000001" "$COLLIDEBASE/staging/1000000000000002" "$COLLIDEBASE/locks/reservations"
printf '4294967296\n' >"$COLLIDEBASE/locks/reservations/1000000000000003"
rc_is "entrypoint: put refuses an existing job id" 2 env RA_BASE="$COLLIDEBASE" RA_MAX_ACTIVE_JOBS=9 RA_MAX_ACTIVE_BYTES=20000000000 SSH_ORIGINAL_COMMAND='put 1000000000000001' bash "$EP" </dev/null
rc_is "entrypoint: put refuses an existing staging path" 2 env RA_BASE="$COLLIDEBASE" RA_MAX_ACTIVE_JOBS=9 RA_MAX_ACTIVE_BYTES=20000000000 SSH_ORIGINAL_COMMAND='put 1000000000000002' bash "$EP" </dev/null
rc_is "entrypoint: put refuses an existing reservation" 2 env RA_BASE="$COLLIDEBASE" RA_MAX_ACTIVE_JOBS=9 RA_MAX_ACTIVE_BYTES=20000000000 SSH_ORIGINAL_COMMAND='put 1000000000000003' bash "$EP" </dev/null
case "$OUT" in *"job is already reserved"*) ok "entrypoint: reservation-exists refusal is exact" ;; *) bad "entrypoint: reservation-exists refusal is exact" ;; esac
JOBMUT="$T/entrypoint-no-job-exists"
sed '/\[ ! -e "$job" \].*refused: job exists/d' "$EP" >"$JOBMUT"; chmod +x "$JOBMUT"
printf 'keep\n' >"$COLLIDEBASE/jobs/1000000000000001/marker"
rc_is "entrypoint: job-exists guard mutation reaches destructive cleanup" 2 env RA_BASE="$COLLIDEBASE" RA_MAX_ACTIVE_JOBS=9 RA_MAX_ACTIVE_BYTES=20000000000 SSH_ORIGINAL_COMMAND='put 1000000000000001' bash "$JOBMUT" </dev/null
check_not "entrypoint: job-exists guard preserves the existing marker when removed" test -e "$COLLIDEBASE/jobs/1000000000000001/marker"
RESMUT="$T/entrypoint-no-reservation-exists"
sed '/\[ ! -e "$reservation" \].*job is already reserved/d' "$EP" >"$RESMUT"; chmod +x "$RESMUT"
rc_is "entrypoint: reservation-exists guard mutation is still refused" 2 env RA_BASE="$COLLIDEBASE" RA_MAX_ACTIVE_JOBS=9 RA_MAX_ACTIVE_BYTES=20000000000 SSH_ORIGINAL_COMMAND='put 1000000000000003' bash "$RESMUT" </dev/null
case "$OUT" in *"job is already reserved"*) bad "entrypoint: reservation guard mutation keeps exact refusal" ;; *) ok "entrypoint: reservation guard mutation changes exact refusal" ;; esac

UNSAFEBASE="$T/unsafe-reservation-base"; mkdir -p "$UNSAFEBASE/jobs" "$UNSAFEBASE/locks/reservations"
printf '4294967296\n' >"$T/reservation-target"
ln -s "$T/reservation-target" "$UNSAFEBASE/locks/reservations/2000000000000000"
rc_is "entrypoint: unsafe reservation is refused" 2 env RA_BASE="$UNSAFEBASE" RA_MAX_ACTIVE_JOBS=9 RA_MAX_ACTIVE_BYTES=20000000000 SSH_ORIGINAL_COMMAND='put 2000000000000001' bash "$EP" </dev/null
case "$OUT" in *"unsafe upload reservation"*) ok "entrypoint: unsafe-reservation refusal is exact" ;; *) bad "entrypoint: unsafe-reservation refusal is exact" ;; esac
UNSAFEMUT="$T/entrypoint-no-unsafe-reservation"
sed 's/\[ -f "$r" \] && \[ ! -L "$r" \] || die "refused: unsafe upload reservation"/true/' "$EP" >"$UNSAFEMUT"; chmod +x "$UNSAFEMUT"
rc_is "entrypoint: unsafe-reservation guard mutation reaches later refusal" 2 env RA_BASE="$UNSAFEBASE" RA_MAX_ACTIVE_JOBS=9 RA_MAX_ACTIVE_BYTES=20000000000 SSH_ORIGINAL_COMMAND='put 2000000000000001' bash "$UNSAFEMUT" </dev/null
case "$OUT" in *"unsafe upload reservation"*) bad "entrypoint: unsafe reservation guard mutation keeps exact refusal" ;; *) ok "entrypoint: unsafe reservation guard mutation changes exact refusal" ;; esac

BADCLAIMBASE="$T/bad-claim-base"; mkdir -p "$BADCLAIMBASE/jobs" "$BADCLAIMBASE/locks/reservations"
: >"$BADCLAIMBASE/locks/reservations/2000000000000001"
printf 'not-a-number\n' >"$BADCLAIMBASE/locks/reservations/2000000000000002"
rc_is "entrypoint: malformed reservations count as full claims" 75 env RA_BASE="$BADCLAIMBASE" RA_MAX_ACTIVE_JOBS=9 RA_MAX_ACTIVE_BYTES=8589934592 SSH_ORIGINAL_COMMAND='put 2000000000000003' bash "$EP" </dev/null

FAILBASE="$T/failed-put-base"; mkdir -p "$FAILBASE/jobs"
printf 'not a tar\n' >"$T/not-a-tar"
rc_is "entrypoint: failed put reports refusal" 2 env RA_BASE="$FAILBASE" SSH_ORIGINAL_COMMAND='put 3000000000000001' bash "$EP" <"$T/not-a-tar"
check "entrypoint: failed put removes its reservation" test ! -e "$FAILBASE/locks/reservations/3000000000000001"
FAILMUT="$T/entrypoint-keeps-failed-reservation"
sed '/rm -f -- "\${reservation:-}"/d' "$EP" >"$FAILMUT"; chmod +x "$FAILMUT"
rc_is "entrypoint: failed-reservation cleanup mutation still refuses archive" 2 env RA_ARCHIVE_EXTRACT="$RUNNER_DIR/ra-archive-extract" RA_BASE="$FAILBASE" SSH_ORIGINAL_COMMAND='put 3000000000000002' bash "$FAILMUT" <"$T/not-a-tar"
check_not "entrypoint: failed-put cleanup assertion bites when removal is deleted" test ! -e "$FAILBASE/locks/reservations/3000000000000002"

PUTSTUB="$T/put-stub"; mkdir -p "$PUTSTUB"
cat >"$PUTSTUB/head" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >>"$T/head-requests.log"
if [ "\${STALL_HEAD:-0}" = 1 ]; then
  : >"$T/head-stalled"
  while [ ! -e "$T/head-release" ] && [ -d "$T" ]; do sleep 0.01; done
fi
exec /usr/bin/head "\$@"
EOF
cat >"$PUTSTUB/df" <<EOF
#!/bin/sh
if [ -n "\${DF_COUNTER:-}" ]; then
  count=0
  [ ! -f "\$DF_COUNTER" ] || count=\$(cat "\$DF_COUNTER")
  count=\$((count + 1))
  printf '%s\n' "\$count" >"\$DF_COUNTER"
  avail=100
  [ "\$count" -lt 3 ] || avail=9
  printf 'Avail\n%sG\n' "\$avail"
  exit 0
fi
exec /usr/bin/df "\$@"
EOF
chmod +x "$PUTSTUB/head" "$PUTSTUB/df"
mkdir -p "$T/archive-src"; printf 'payload\n' >"$T/archive-src/file"
tar -C "$T/archive-src" -cf "$T/input.tar" file
MVSTUB="$T/mv-stub"; mkdir -p "$MVSTUB"
cat >"$MVSTUB/mv" <<EOF
#!/bin/sh
last=
for arg do last="\$arg"; done
case "\$last" in */jobs/400000000000000*)
  : >"$T/mv-stalled"
  while [ ! -e "$T/mv-release" ] && [ -d "$T" ]; do sleep 0.01; done
esac
exec /usr/bin/mv "\$@"
EOF
chmod +x "$MVSTUB/mv"
LIFEBASE="$T/reservation-life-base"; mkdir -p "$LIFEBASE/jobs"
env PATH="$MVSTUB:$PATH" RA_BASE="$LIFEBASE" SSH_ORIGINAL_COMMAND='put 4000000000000001' bash "$EP" <"$T/input.tar" >"$T/life-put.out" 2>&1 &
life_put=$!
wait_for_path "$T/mv-stalled"
check "entrypoint: reservation remains held through final rename" test -f "$LIFEBASE/locks/reservations/4000000000000001"
touch "$T/mv-release"; wait "$life_put" || true
LIFEMUT="$T/entrypoint-drops-reservation-before-rename"
sed '/mv -- "$stage" "$job"/i\    rm -f -- "$reservation"' "$EP" >"$LIFEMUT"; chmod +x "$LIFEMUT"
rm -f "$T/mv-stalled" "$T/mv-release"; mkdir -p "$LIFEBASE/jobs"
env PATH="$MVSTUB:$PATH" RA_ARCHIVE_EXTRACT="$RUNNER_DIR/ra-archive-extract" RA_BASE="$LIFEBASE" SSH_ORIGINAL_COMMAND='put 4000000000000002' bash "$LIFEMUT" <"$T/input.tar" >"$T/life-mut.out" 2>&1 &
life_mut=$!
wait_for_path "$T/mv-stalled"
check_not "entrypoint: reservation lifetime assertion bites when claim is removed before rename" test -f "$LIFEBASE/locks/reservations/4000000000000002"
touch "$T/mv-release"; wait "$life_mut" || true
ARCHIVE_EXTRACT="$RUNNER_DIR/ra-archive-extract"
OUT="$(python3 - "$ARCHIVE_EXTRACT" <<'PY' 2>&1
import importlib.machinery, sys
module = importlib.machinery.SourceFileLoader("archive_extract", sys.argv[1]).load_module()
module.sys.version_info = (3, 11)
module.sys.argv = [sys.argv[1]]
raise SystemExit(module.main())
PY
)"; rc=$?
[ "$rc" -eq 2 ] && [ "$OUT" = 'ra-archive-extract: Python 3.12 or newer is required' ] && ok "entrypoint: archive extractor clearly refuses Python older than 3.12" || bad "entrypoint: archive extractor clearly refuses Python older than 3.12"
VERSIONMUT="$T/archive-extract-no-version-check"
awk 'BEGIN{skip=0} /if sys.version_info < \(3, 12\):/{skip=1; next} skip && /return 2/{skip=0; next} !skip{print}' "$ARCHIVE_EXTRACT" >"$VERSIONMUT"
OUT="$(python3 - "$VERSIONMUT" <<'PY' 2>&1
import importlib.machinery, sys
module = importlib.machinery.SourceFileLoader("archive_extract_mutated", sys.argv[1]).load_module()
module.sys.version_info = (3, 11)
module.sys.argv = [sys.argv[1]]
raise SystemExit(module.main())
PY
)"; rc=$?
[ "$rc" -eq 2 ] && [ "$OUT" != 'ra-archive-extract: Python 3.12 or newer is required' ] && ok "entrypoint: Python-version assertion bites when check is removed" || bad "entrypoint: Python-version assertion bites when check is removed"
python3 - "$T/archive-cases" <<'PY'
import gzip, io, pathlib, tarfile, sys
root = pathlib.Path(sys.argv[1]); root.mkdir()
cases = {
    "absolute": ("/outside", tarfile.REGTYPE, ""),
    "parent": ("../outside", tarfile.REGTYPE, ""),
    "hardlink": ("hard", tarfile.LNKTYPE, "file"),
    "device": ("device", tarfile.CHRTYPE, ""),
    "fifo": ("fifo", tarfile.FIFOTYPE, ""),
    "symlink-absolute": ("link", tarfile.SYMTYPE, "/outside"),
    "symlink-parent": ("link", tarfile.SYMTYPE, "../outside"),
    "setuid": ("setuid", tarfile.REGTYPE, ""),
    "symlink": ("link", tarfile.SYMTYPE, "file"),
}
for label, (name, kind, link) in cases.items():
    with tarfile.open(root / f"{label}.tar", "w") as archive:
        item = tarfile.TarInfo(name); item.type = kind; item.linkname = link
        item.mode = 0o4755 if label == "setuid" else 0o644
        archive.addfile(item, io.BytesIO())
with tarfile.open(root / "long-name.tar", "w") as archive:
    archive.addfile(tarfile.TarInfo("a" * 4097), io.BytesIO())
with tarfile.open(root / "member-count.tar", "w") as archive:
    for number in range(10001):
        archive.addfile(tarfile.TarInfo(f"f{number}"), io.BytesIO())
with tarfile.open(root / "duplicate.tar", "w") as archive:
    archive.addfile(tarfile.TarInfo("same"), io.BytesIO())
    archive.addfile(tarfile.TarInfo("same"), io.BytesIO())
with tarfile.open(root / "normal.tar", "w") as archive:
    directory = tarfile.TarInfo("dir"); directory.type = tarfile.DIRTYPE; directory.mode = 0o777
    regular = tarfile.TarInfo("dir/file"); regular.size = 7; regular.mode = 0o666
    archive.addfile(directory); archive.addfile(regular, io.BytesIO(b"payload"))
raw = (root / "normal.tar").read_bytes()
(root / "trailing.tar").write_bytes(raw + b"not-zero-trailing-data")
with tarfile.open(root / "normal.tar", "r:") as archive:
    list(archive)
    end_offset = archive.offset
(root / "trailer-at-cap.tar").write_bytes(raw[:end_offset] + bytes(10240))
(root / "trailer-over-cap.tar").write_bytes(raw[:end_offset] + bytes(10241))
(root / "trailer-short.tar").write_bytes(raw[:end_offset] + bytes(1023))
sparse_trailer = root / "trailer-sparse-far-nonzero.tar"
with sparse_trailer.open("wb") as stream:
    stream.write(raw[:end_offset])
    stream.seek(3 * 1024 * 1024 * 1024 - 1, io.SEEK_CUR)
    stream.write(b"\1")
(root / "corrupt.tar").write_bytes(b"x" * 10240)
with gzip.open(root / "compressed.tar.gz", "wb") as stream:
    stream.write(raw)
PY
ARCHIVE_TRUE="$T/archive-guard-true"
printf '#!/bin/sh\ntrue\n' >"$ARCHIVE_TRUE"; chmod +x "$ARCHIVE_TRUE"
for archive_case in absolute parent hardlink device fifo symlink symlink-absolute symlink-parent setuid long-name member-count duplicate trailing corrupt compressed; do
    rm -rf "$T/archive-output"; mkdir "$T/archive-output"
    suffix=.tar; [ "$archive_case" = compressed ] && suffix=.tar.gz
    rc_is "entrypoint: archive extractor rejects $archive_case input" 2 "$ARCHIVE_EXTRACT" "$T/archive-cases/$archive_case$suffix" "$T/archive-output"
    case "$OUT" in *Traceback*|*$'\n'*$'\n'*) bad "entrypoint: $archive_case refusal is fixed and one line" ;; *) ok "entrypoint: $archive_case refusal is fixed and one line" ;; esac
    rc_is "entrypoint: $archive_case guard mutation to true goes red" 0 "$ARCHIVE_TRUE" "$T/archive-cases/$archive_case$suffix" "$T/archive-output"
done
rm -rf "$T/archive-output"; mkdir "$T/archive-output"
OUT="$("$ARCHIVE_EXTRACT" "$T/archive-cases/normal.tar" "$T/archive-output")"; rc=$?
[ "$rc" -eq 0 ] && [ "$OUT" = $'2\n7' ] && [ "$(cat "$T/archive-output/dir/file")" = payload ] && [ "$(stat -c %a "$T/archive-output/dir")" = 700 ] && [ "$(stat -c %a "$T/archive-output/dir/file")" = 644 ] && ok "entrypoint: one parser validates and extracts normalized data" || bad "entrypoint: one parser validates and extracts normalized data"
rm -rf "$T/archive-output"; mkdir "$T/archive-output"
rc_is "entrypoint: GNU tar record-sized zero trailer is accepted" 0 "$ARCHIVE_EXTRACT" "$T/archive-cases/trailer-at-cap.tar" "$T/archive-output"
rm -rf "$T/archive-output"; mkdir "$T/archive-output"
rc_is "entrypoint: trailer over one GNU tar record is refused" 2 "$ARCHIVE_EXTRACT" "$T/archive-cases/trailer-over-cap.tar" "$T/archive-output"
TRAILERMUT="$T/archive-extract-no-trailer-cap"
sed 's/if any(chunk) or trailer_length > MAX_TRAILING_BYTES:/if any(chunk):/' "$ARCHIVE_EXTRACT" >"$TRAILERMUT"; chmod +x "$TRAILERMUT"
rm -rf "$T/archive-output"; mkdir "$T/archive-output"
rc_is "entrypoint: trailer-cap guard mutation accepts the over-cap archive" 0 "$TRAILERMUT" "$T/archive-cases/trailer-over-cap.tar" "$T/archive-output"
rm -rf "$T/archive-output"; mkdir "$T/archive-output"
rc_is "entrypoint: trailer shorter than two end blocks is refused" 2 "$ARCHIVE_EXTRACT" "$T/archive-cases/trailer-short.tar" "$T/archive-output"
check "entrypoint: sparse multi-gigabyte trailer is refused within bounded memory" python3 - "$ARCHIVE_EXTRACT" "$T/archive-cases/trailer-sparse-far-nonzero.tar" <<'PY'
import importlib.machinery, pathlib, resource, sys

module = importlib.machinery.SourceFileLoader("archive_extract_trailer", sys.argv[1]).load_module()
with module.tarfile.open(sys.argv[2], "r:") as archive:
    list(archive)
    offset = archive.offset
limit = 64 * 1024 * 1024
resource.setrlimit(resource.RLIMIT_AS, (limit, limit))
try:
    module.validate_trailing_data(pathlib.Path(sys.argv[2]), offset)
except module.Refused:
    raise SystemExit(0)
except MemoryError:
    raise SystemExit(1)
raise SystemExit(1)
PY
mkdir -p "$T/spaced-owner-src"
truncate -s 3221225472 "$T/spaced-owner-src/large"
tar -S --owner='a b c' --group='d e' -C "$T/spaced-owner-src" -cf "$T/spaced-owner.tar" large
rm -rf "$T/archive-output"; mkdir "$T/archive-output"
rc_is "entrypoint: per-member cap rejects sparse 3 GiB file" 2 "$ARCHIVE_EXTRACT" "$T/spaced-owner.tar" "$T/archive-output"
rc_is "entrypoint: per-member guard mutation to true accepts the sparse archive" 0 "$ARCHIVE_TRUE" "$T/spaced-owner.tar" "$T/archive-output"
mkdir -p "$T/aggregate-src"
truncate -s 1610612736 "$T/aggregate-src/one" "$T/aggregate-src/two"
tar -S -C "$T/aggregate-src" -cf "$T/aggregate.tar" one two
rm -rf "$T/archive-output"; mkdir "$T/archive-output"
rc_is "entrypoint: aggregate cap rejects two individually valid 1.5 GiB sparse members" 2 "$ARCHIVE_EXTRACT" "$T/aggregate.tar" "$T/archive-output"
rc_is "entrypoint: aggregate guard mutation to true accepts the sparse archive" 0 "$ARCHIVE_TRUE" "$T/aggregate.tar" "$T/archive-output"

cat >"$T/pyproject-good.toml" <<'EOF'
[build-system]
requires = ["setuptools==75.0.0", "wheel>=0.44"]
EOF
OUT="$("$RUNNER_DIR/ra-build-requires" "$T/pyproject-good.toml")"; rc=$?
[ "$rc" -eq 0 ] && [ "$OUT" = $'setuptools==75.0.0\nwheel>=0.44' ] && ok "entrypoint: build requirement helper prints only validated requirements" || bad "entrypoint: build requirement helper output"
cat >"$T/pyproject-marker.toml" <<'EOF'
[build-system]
requires = ["setuptools[core]>=75; python_version >= '3.12' and platform_system == 'Linux'"]
EOF
rc_is "entrypoint: safe PEP 508 requirement with marker is accepted" 0 "$RUNNER_DIR/ra-build-requires" "$T/pyproject-marker.toml"
for bad_requirement in \
    'name @ https://example.invalid/name.whl' \
    'https://example.invalid/name.whl' \
    'git+https://example.invalid/name.git' \
    '--index-url' \
    'name --hash=sha256:abcd' \
    'name; python_version >= "3.12" || touch /tmp/no'; do
    printf '[build-system]\nrequires = [%q]\n' "\"$bad_requirement\"" >"$T/pyproject-bad-requirement.toml"
    # Write TOML without shell interpolation ambiguity.
    BAD_REQUIREMENT="$bad_requirement" python3 - "$T/pyproject-bad-requirement.toml" <<'PY'
import json, os, pathlib, sys
pathlib.Path(sys.argv[1]).write_text("[build-system]\nrequires = [" + json.dumps(os.environ["BAD_REQUIREMENT"]) + "]\n")
PY
    rc_is "entrypoint: build requirement rejects $bad_requirement" 2 "$RUNNER_DIR/ra-build-requires" "$T/pyproject-bad-requirement.toml"
done
BAD_REQUIREMENT='name @ https://example.invalid/name.whl' python3 - "$T/pyproject-direct.toml" <<'PY'
import json, os, pathlib, sys
pathlib.Path(sys.argv[1]).write_text("[build-system]\nrequires = [" + json.dumps(os.environ["BAD_REQUIREMENT"]) + "]\n")
PY
python3 - "$T/pyproject-oversize.toml" "$T/pyproject-count.toml" <<'PY'
import json, pathlib, sys
pathlib.Path(sys.argv[1]).write_text("[build-system]\nrequires = [" + json.dumps("a" * 201) + "]\n")
items = ", ".join(json.dumps(f"pkg{n}") for n in range(65))
pathlib.Path(sys.argv[2]).write_text(f"[build-system]\nrequires = [{items}]\n")
PY
rc_is "entrypoint: build requirement rejects more than 200 characters" 2 "$RUNNER_DIR/ra-build-requires" "$T/pyproject-oversize.toml"
rc_is "entrypoint: build requirement rejects more than 64 entries" 2 "$RUNNER_DIR/ra-build-requires" "$T/pyproject-count.toml"
printf 'build-system = []\n' >"$T/pyproject-nontable.toml"
rc_is "entrypoint: non-table build-system is a fixed refusal" 2 "$RUNNER_DIR/ra-build-requires" "$T/pyproject-nontable.toml"
case "$OUT" in *Traceback*) bad "entrypoint: non-table build-system prints no traceback" ;; *) ok "entrypoint: non-table build-system prints no traceback" ;; esac
cat >"$T/pyproject-not-strings.toml" <<'EOF'
[build-system]
requires = [3]
EOF
rc_is "entrypoint: build requirements must be strings" 2 "$RUNNER_DIR/ra-build-requires" "$T/pyproject-not-strings.toml"
REQMUT="$T/ra-build-requires-unchecked"
sed 's/or "@" in requirement/or False/; s/or not REQ.fullmatch(requirement)/or False/' "$RUNNER_DIR/ra-build-requires" >"$REQMUT"; chmod +x "$REQMUT"
rc_is "entrypoint: parser guard mutation accepts a direct reference" 0 "$REQMUT" "$T/pyproject-direct.toml"
check_not "entrypoint: direct-reference refusal bites when parser guard is removed" bash -c '"$1" "$2" >/dev/null 2>&1' _ "$RUNNER_DIR/ra-build-requires" "$T/pyproject-direct.toml"
cat >"$T/pyproject-hostile.toml" <<EOF
__import__("os").system("touch $T/hostile-ran")
[build-system]
requires = []
EOF
rc_is "entrypoint: hostile pyproject is data and cannot execute code" 2 "$RUNNER_DIR/ra-build-requires" "$T/pyproject-hostile.toml"
check "entrypoint: hostile pyproject created no marker" test ! -e "$T/hostile-ran"

CAPEP="$T/entrypoint-small-archive-cap"
sed 's/MAX_TAR_BYTES=$((2 \* 1024 \* 1024 \* 1024))/MAX_TAR_BYTES=4096/' "$EP" >"$CAPEP"; chmod +x "$CAPEP"
CAPTESTBASE="$T/archive-cap-base"; mkdir -p "$CAPTESTBASE/jobs"
rc_is "entrypoint: archive over the byte cap is refused" 2 env RA_ARCHIVE_EXTRACT="$ARCHIVE_EXTRACT" RA_BASE="$CAPTESTBASE" SSH_ORIGINAL_COMMAND='put 5000000000000001' bash "$CAPEP" <"$T/input.tar"
CAPTRUE="$T/entrypoint-archive-cap-true"
sed 's/MAX_TAR_BYTES=$((2 \* 1024 \* 1024 \* 1024))/MAX_TAR_BYTES=4096/; s/\[ "$extra" -eq 0 \] || die "refused: archive over 2 GiB"/true/' "$EP" >"$CAPTRUE"; chmod +x "$CAPTRUE"
rc_is "entrypoint: archive-cap guard mutation to true accepts the same archive" 0 env RA_ARCHIVE_EXTRACT="$ARCHIVE_EXTRACT" RA_BASE="$CAPTESTBASE" SSH_ORIGINAL_COMMAND='put 5000000000000002' bash "$CAPTRUE" <"$T/input.tar"

CHUNKBASE="$T/chunk-contract-base"; mkdir -p "$CHUNKBASE/jobs"; : >"$T/head-requests.log"
rc_is "entrypoint: empty upload after one bounded read is refused" 2 env PATH="$PUTSTUB:$PATH" RA_BASE="$CHUNKBASE" SSH_ORIGINAL_COMMAND='put 5000000000000003' bash "$EP" </dev/null
check "entrypoint: upload chunk has the exact positive cap" awk 'NR == 1 { exit !($1 == "-c" && $2 == 16777216) }' "$T/head-requests.log"
EMPTYMUT="$T/entrypoint-no-empty-archive"
sed 's/\[ "$size" -gt 0 \] || die "refused: empty archive"/true/' "$EP" >"$EMPTYMUT"; chmod +x "$EMPTYMUT"
EMPTYEXTRACT="$T/empty-extractor-true"; printf '#!/bin/sh\nexit 0\n' >"$EMPTYEXTRACT"; chmod +x "$EMPTYEXTRACT"
rc_is "entrypoint: empty-archive guard mutation publishes an empty upload" 0 env PATH="$PUTSTUB:$PATH" RA_ARCHIVE_EXTRACT="$EMPTYEXTRACT" RA_BASE="$CHUNKBASE" SSH_ORIGINAL_COMMAND='put 5000000000000007' bash "$EMPTYMUT" </dev/null
check_not "entrypoint: empty-archive refusal bites when guard is removed" test ! -e "$CHUNKBASE/jobs/5000000000000007"
CHUNKMUT="$T/entrypoint-one-byte-chunk"
sed 's/UPLOAD_CHUNK_BYTES=$((16 \* 1024 \* 1024))/UPLOAD_CHUNK_BYTES=1/' "$EP" >"$CHUNKMUT"; chmod +x "$CHUNKMUT"; : >"$T/head-requests.log"
rc_is "entrypoint: chunk mutation still refuses empty upload" 2 env PATH="$PUTSTUB:$PATH" RA_BASE="$CHUNKBASE" SSH_ORIGINAL_COMMAND='put 5000000000000004' bash "$CHUNKMUT" </dev/null
check_not "entrypoint: chunk cap and minimum assertion bites on one-byte mutation" awk 'NR == 1 { exit !($1 == "-c" && $2 == 16777216) }' "$T/head-requests.log"

CLAMPEP="$T/entrypoint-clamp-cap"
sed 's/MAX_TAR_BYTES=$((2 \* 1024 \* 1024 \* 1024))/MAX_TAR_BYTES=20000000/' "$EP" >"$CLAMPEP"; chmod +x "$CLAMPEP"
CLAMPBASE="$T/chunk-clamp-base"; mkdir -p "$CLAMPBASE/jobs"; : >"$T/head-requests.log"
head -c 20000000 /dev/zero | env PATH="$PUTSTUB:$PATH" RA_BASE="$CLAMPBASE" SSH_ORIGINAL_COMMAND='put 5000000000000008' bash "$CLAMPEP" >/dev/null 2>&1; clamp_rc=$?
[ "$clamp_rc" -eq 2 ] && ok "entrypoint: clamped upload reaches archive refusal (exit 2)" || bad "entrypoint: clamped upload reaches archive refusal (exit $clamp_rc, wanted 2)"
check "entrypoint: first chunk invocation is asserted separately" awk 'NR == 1 { exit !($1 == "-c" && $2 == 16777216) }' "$T/head-requests.log"
check "entrypoint: final write clamps to exact remaining bytes" awk 'NR == 2 { exit !($1 == "-c" && $2 == 3222784) }' "$T/head-requests.log"
check "entrypoint: over-cap probe is separate from archive writes" awk 'NR == 3 { exit !($1 == "-c" && $2 == 1) }' "$T/head-requests.log"
check "entrypoint: requested archive writes never exceed the cap" awk 'NR <= 2 { total += $2 } END { exit !(total == 20000000) }' "$T/head-requests.log"
CLAMPMUT="$T/entrypoint-no-remaining-clamp"
sed 's/MAX_TAR_BYTES=$((2 \* 1024 \* 1024 \* 1024))/MAX_TAR_BYTES=20000000/; /\[ "$remaining" -lt "$chunk" \] && chunk=$remaining/d' "$EP" >"$CLAMPMUT"; chmod +x "$CLAMPMUT"; : >"$T/head-requests.log"
head -c 20000000 /dev/zero | env PATH="$PUTSTUB:$PATH" RA_BASE="$CLAMPBASE" SSH_ORIGINAL_COMMAND='put 5000000000000009' bash "$CLAMPMUT" >/dev/null 2>&1 || true
check_not "entrypoint: remaining-cap assertion bites when clamp is removed" awk 'NR <= 2 { total += $2 } END { exit !(total == 20000000) }' "$T/head-requests.log"

mkdir -p "$T/link-archive-src"; printf 'inside\n' >"$T/link-archive-src/file"; ln -s file "$T/link-archive-src/link"
tar -C "$T/link-archive-src" -cf "$T/link-archive.tar" file link
REALBASE="$T/realpath-base"; mkdir -p "$REALBASE/jobs"
rc_is "entrypoint: extractor refuses even an inward symlink" 2 env RA_BASE="$REALBASE" SSH_ORIGINAL_COMMAND='put 5000000000000005' bash "$EP" <"$T/link-archive.tar"
EXTRACTTRUE="$T/archive-extractor-true"
printf '#!/bin/sh\nexit 0\n' >"$EXTRACTTRUE"; chmod +x "$EXTRACTTRUE"
rc_is "entrypoint: removing the extractor policy admits the same symlink archive" 0 env RA_ARCHIVE_EXTRACT="$EXTRACTTRUE" RA_BASE="$REALBASE" SSH_ORIGINAL_COMMAND='put 5000000000000006' bash "$EP" <"$T/link-archive.tar"
check_not "entrypoint: symlink refusal bites when extractor policy is removed" test ! -e "$REALBASE/jobs/5000000000000006"
CONBASE="$T/concurrent-base"; mkdir -p "$CONBASE/jobs"
env PATH="$PUTSTUB:$PATH" STALL_HEAD=1 RA_BASE="$CONBASE" RA_MAX_ACTIVE_JOBS=2 SSH_ORIGINAL_COMMAND='put 1111111111111111' bash "$EP" </dev/null >"$T/put1.out" 2>&1 &
put1=$!
wait_for_path "$T/head-stalled"
check "entrypoint: stalled put remains private in staging" bash -c '[ -d "$1/staging/1111111111111111" ] && [ ! -e "$1/jobs/1111111111111111" ]' _ "$CONBASE"
: >"$T/timeout.log"
rc_is "entrypoint: run refuses an upload that has not been atomically published" 2 env PATH="$EPSTUB:$PATH" RA_BASE="$CONBASE" SSH_ORIGINAL_COMMAND="run 1111111111111111 3.11 1 1g 5 0 0 $B64" bash "$EP"
check "entrypoint: refused run during put writes nothing to a job" bash -c '[ ! -e "$1/jobs/1111111111111111" ] && [ ! -s "$2" ]' _ "$CONBASE" "$T/timeout.log"
rc_is "entrypoint: stalled upload does not block a second put" 0 env PATH="$PUTSTUB:$PATH" RA_BASE="$CONBASE" RA_MAX_ACTIVE_JOBS=2 SSH_ORIGINAL_COMMAND='put 2222222222222222' bash "$EP" <"$T/input.tar"
check "entrypoint: second put finishes while first remains stalled" kill -0 "$put1"
touch "$T/head-release"
wait "$put1" 2>/dev/null || true

STAGEMUT="$T/entrypoint-publishes-before-extract"
sed 's|stage="$BASE/staging/${argv\[1\]}"|stage="$job"|' "$EP" >"$STAGEMUT"
chmod +x "$STAGEMUT"
rm -f "$T/head-stalled" "$T/head-release"; STAGEMUTBASE="$T/stage-mutation-base"; mkdir -p "$STAGEMUTBASE/jobs"
env PATH="$PUTSTUB:$PATH" STALL_HEAD=1 RA_BASE="$STAGEMUTBASE" SSH_ORIGINAL_COMMAND='put 8888888888888888' bash "$STAGEMUT" </dev/null >"$T/put-stage-mut.out" 2>&1 &
putstagemut=$!
wait_for_path "$T/head-stalled"
: >"$T/timeout.log"
rc_is "entrypoint: early-publication mutation makes in-progress upload runnable" 0 env PATH="$EPSTUB:$PATH" RA_BASE="$STAGEMUTBASE" SSH_ORIGINAL_COMMAND="run 8888888888888888 3.11 1 1g 5 0 0 $B64" bash "$STAGEMUT"
check_not "entrypoint: staging guard mutation preserves run refusal and no writes" bash -c '[ ! -e "$1/jobs/8888888888888888" ] && [ ! -s "$2" ]' _ "$STAGEMUTBASE" "$T/timeout.log"
touch "$T/head-release"
wait "$putstagemut" 2>/dev/null || true

rm -f "$T/head-stalled" "$T/head-release"; CAPCON="$T/concurrent-cap"; mkdir -p "$CAPCON/jobs"
env PATH="$PUTSTUB:$PATH" STALL_HEAD=1 RA_BASE="$CAPCON" RA_MAX_ACTIVE_JOBS=1 SSH_ORIGINAL_COMMAND='put 3333333333333333' bash "$EP" </dev/null >"$T/put-cap.out" 2>&1 &
putcap=$!
wait_for_path "$T/head-stalled"
rc_is "entrypoint: active cap holds across concurrent puts" 75 env PATH="$PUTSTUB:$PATH" RA_BASE="$CAPCON" RA_MAX_ACTIVE_JOBS=1 SSH_ORIGINAL_COMMAND='put 4444444444444444' bash "$EP" <"$T/input.tar"
touch "$T/head-release"
wait "$putcap" 2>/dev/null || true

rm -f "$T/head-stalled" "$T/head-release"; BYTEBASE="$T/concurrent-byte-cap"; mkdir -p "$BYTEBASE/jobs"
env PATH="$PUTSTUB:$PATH" STALL_HEAD=1 RA_BASE="$BYTEBASE" RA_MAX_ACTIVE_JOBS=4 RA_MAX_ACTIVE_BYTES=4294967296 SSH_ORIGINAL_COMMAND='put 9999999999999999' bash "$EP" </dev/null >"$T/put-byte.out" 2>&1 &
putbyte=$!
wait_for_path "$T/head-stalled"
rc_is "entrypoint: outstanding byte claim rejects a concurrent put at the aggregate cap" 75 env PATH="$PUTSTUB:$PATH" RA_BASE="$BYTEBASE" RA_MAX_ACTIVE_JOBS=4 RA_MAX_ACTIVE_BYTES=4294967296 SSH_ORIGINAL_COMMAND='put aaaaaaaaaaaaaaa1' bash "$EP" <"$T/input.tar"
check "entrypoint: byte reservation contains the tar plus extraction allowance" bash -c '[ "$(cat "$1")" -eq 4294967296 ]' _ "$BYTEBASE/locks/reservations/9999999999999999"
touch "$T/head-release"
wait "$putbyte" 2>/dev/null || true

BYTEMUT="$T/entrypoint-no-byte-accounting"
sed 's/claims="$(reserved_bytes)"/claims=0/' "$EP" >"$BYTEMUT"
chmod +x "$BYTEMUT"
rm -f "$T/head-stalled" "$T/head-release"; BYTEMUTBASE="$T/byte-mutation-base"; mkdir -p "$BYTEMUTBASE/jobs"
env PATH="$PUTSTUB:$PATH" STALL_HEAD=1 RA_BASE="$BYTEMUTBASE" RA_MAX_ACTIVE_JOBS=4 RA_MAX_ACTIVE_BYTES=4294967296 SSH_ORIGINAL_COMMAND='put aaaaaaaaaaaaaaa2' bash "$BYTEMUT" </dev/null >"$T/put-byte-mut.out" 2>&1 &
putbytemut=$!
wait_for_path "$T/head-stalled"
rc_is "entrypoint: byte-accounting mutation admits a concurrent put" 0 env PATH="$PUTSTUB:$PATH" RA_ARCHIVE_EXTRACT="$RUNNER_DIR/ra-archive-extract" RA_BASE="$BYTEMUTBASE" RA_MAX_ACTIVE_JOBS=4 RA_MAX_ACTIVE_BYTES=4294967296 SSH_ORIGINAL_COMMAND='put aaaaaaaaaaaaaaa3' bash "$BYTEMUT" <"$T/input.tar"
touch "$T/head-release"
wait "$putbytemut" 2>/dev/null || true

STREAMBASE="$T/stream-space-base"; mkdir -p "$STREAMBASE/jobs"; : >"$T/head-requests.log"
rc_is "entrypoint: streaming recheck stops when free space falls below the floor" 75 env PATH="$PUTSTUB:$PATH" DF_COUNTER="$T/df-counter" RA_BASE="$STREAMBASE" SSH_ORIGINAL_COMMAND='put aaaaaaaaaaaaaaa4' bash "$EP" <"$T/input.tar"
bounded_stream_ok() {
    [ "$(cat "$1")" -ge 3 ] &&
    awk '$1 == "-c" && $2 <= 16777216 { good++ } END { exit !(good > 0 && good == NR) }' "$2" &&
    [ ! -e "$3/jobs/aaaaaaaaaaaaaaa4" ] && [ ! -e "$3/staging/aaaaaaaaaaaaaaa4" ]
}
check "entrypoint: streaming reads in bounded chunks and rechecks space" bounded_stream_ok "$T/df-counter" "$T/head-requests.log" "$STREAMBASE"

FLOCKSTUB="$T/flock-stub"; mkdir -p "$FLOCKSTUB"
cat >"$FLOCKSTUB/flock" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >>"$T/flock.log"
case "\$1" in -w) exit 1 ;; esac
exec /usr/bin/flock "\$@"
EOF
chmod +x "$FLOCKSTUB/flock"; : >"$T/flock.log"
LOCKBASE="$T/lock-base"; mkdir -p "$LOCKBASE/jobs"
rc_is "entrypoint: upload lock timeout returns temporary-failure exit" 75 env PATH="$FLOCKSTUB:$PATH" RA_BASE="$LOCKBASE" SSH_ORIGINAL_COMMAND='put 5555555555555555' bash "$EP" <"$T/input.tar"
check "entrypoint: upload lock uses a bounded wait" grep -Eq '^-w (10|[1-9]) ' "$T/flock.log"

DUPOST="$T/du-post-stub"; mkdir -p "$DUPOST"
cat >"$DUPOST/du" <<'EOF'
#!/bin/sh
case "$3" in */jobs/*) printf '5000000000\t%s\n' "$3" ;; *) exec /usr/bin/du "$@" ;; esac
EOF
chmod +x "$DUPOST/du"
POSTBASE="$T/post-cap-base"; mkdir -p "$POSTBASE/jobs"
rc_is "entrypoint: post-extraction aggregate cap alone removes an oversized published job" 75 env PATH="$DUPOST:$PATH" RA_BASE="$POSTBASE" RA_MAX_ACTIVE_BYTES=4294967296 SSH_ORIGINAL_COMMAND='put 6666666666666666' bash "$EP" <"$T/input.tar"
check "entrypoint: post-extraction cap leaves no job" test ! -e "$POSTBASE/jobs/6666666666666666"

DURES="$T/du-reservation-stub"; mkdir -p "$DURES"
cat >"$DURES/du" <<'EOF'
#!/bin/sh
case "$3" in */staging/*) printf '4294967297\t%s\n' "$3" ;; *) exec /usr/bin/du "$@" ;; esac
EOF
chmod +x "$DURES/du"
DURESBASE="$T/du-reservation-base"; mkdir -p "$DURESBASE/jobs"
rc_is "entrypoint: du-versus-reservation recheck alone rejects oversized staging" 75 env PATH="$DURES:$PATH" RA_BASE="$DURESBASE" RA_MAX_ACTIVE_BYTES=4294967296 SSH_ORIGINAL_COMMAND='put 6666666666666667' bash "$EP" <"$T/input.tar"
check "entrypoint: reservation recheck leaves no job" test ! -e "$DURESBASE/jobs/6666666666666667"

SWEEPBASE="$T/sweep-base"; mkdir -p "$SWEEPBASE/jobs" "$SWEEPBASE/locks/reservations"
: >"$SWEEPBASE/locks/reservations/7777777777777777"
touch -d '4 hours ago' "$SWEEPBASE/locks/reservations/7777777777777777"
mkdir -p "$SWEEPBASE/staging/7777777777777777/src" "$SWEEPBASE/staging/not-a-job/src"
touch -d '4 hours ago' "$SWEEPBASE/staging/7777777777777777"
touch -d '4 hours ago' "$SWEEPBASE/staging/not-a-job"
mkdir -p "$SWEEPBASE/staging/8888888888888888/src" "$SWEEPBASE/staging/9999999999999999/src"
printf '4294967296\n' >"$SWEEPBASE/locks/reservations/8888888888888888"
printf '4294967296\n' >"$SWEEPBASE/locks/reservations/9999999999999999"
touch -d '4 hours ago' "$SWEEPBASE/staging/8888888888888888" "$SWEEPBASE/staging/9999999999999999" "$SWEEPBASE/locks/reservations/8888888888888888"
exec {live_reservation_fd}<>"$SWEEPBASE/locks/reservations/8888888888888888"
flock -n "$live_reservation_fd"
rc_is "sweep: stale upload reservation cleanup succeeds" 0 env PATH="$EPSTUB:$PATH" RA_BASE="$SWEEPBASE" bash "$RUNNER_DIR/ra-runner-sweep" 3
check "sweep: stale upload reservation is removed" test ! -e "$SWEEPBASE/locks/reservations/7777777777777777"
check "sweep: stale exact staging job is removed" test ! -e "$SWEEPBASE/staging/7777777777777777"
check "sweep: staging cleanup refuses a non-job name" test -d "$SWEEPBASE/staging/not-a-job"
check "sweep: staging with a live reservation lock is retained" test -d "$SWEEPBASE/staging/8888888888888888"
check "sweep: staging with a young reservation is retained" test -d "$SWEEPBASE/staging/9999999999999999"
exec {live_reservation_fd}>&-

# ======================= finding 2: pins =====================================================================
H64="$(printf 'a%.0s' $(seq 1 64))"
write_pins() { # lines on stdin
    cat >"$T/pins.env"
    chmod 0600 "$T/pins.env"
}
# The pins file now holds only the image tag; every tool pin lives in runner/tools.toml (tests/runner/tools.sh).
GOODPINS="RA_IMAGE_TAG=localhost/test-image:1"
write_pins <<<"$GOODPINS"
rc_is "05: complete pins pass the pin gate (then stop at wrong user, exit 3)" 3 bash "$L/05-build-image.sh" --pins "$T/pins.env" --user runner1
: | write_pins
rc_is "05: missing RA_IMAGE_TAG refuses (exit 2)" 2 bash "$L/05-build-image.sh" --pins "$T/pins.env" --user runner1
for old in RA_UV_VERSION=1.2.3 RA_UV_DIGEST=sha256:$H64 RA_DEBIAN_IMAGE_DIGEST=sha256:$H64 RA_NODE_IMAGE_DIGEST=sha256:$H64 RA_PY311_VERSION=3.11.9 RA_PY313_VERSION=3.13.1 RA_CHROMIUM_VERSION=100.0.1-1 RA_CURL_VERSION=8.0.0-1 RA_GIT_VERSION=2.0.0-1; do
    { echo "$GOODPINS"; echo "$old"; } | write_pins
    rc_is "05: tool pin ${old%%=*} in the profile is refused, the manifest is the only list (exit 2)" 2 bash "$L/05-build-image.sh" --pins "$T/pins.env" --user runner1
done

CF="$RUNNER_DIR/Containerfile.runner"
containerfile_ok() { # FILE
    local f="$1"
    # no default on the three images and no tag-only default anywhere
    grep -Eq '^ARG (DEBIAN_IMAGE|NODE_IMAGE|UV_IMAGE)$' "$f" || return 1
    ! grep -Eq '^ARG [A-Z0-9_]+=' "$f" || return 1
    ! grep -Eq '^FROM .*:[A-Za-z0-9.-]+( |$)' "$f" || return 1
    # pin gate present for digests and all versions
    grep -q '@sha256:\[0-9a-f\]{64}' "$f" || return 1
    for v in UV_VERSION PY311_VERSION PY312_VERSION PY313_VERSION; do grep -Eq "^ARG $v\$" "$f" || return 1; done
    # the tool pins are not build arguments any more: they come from the manifest, and the gate checks it
    ! grep -Eq '^ARG (CHROMIUM|CURL|GIT)_VERSION$' "$f" || return 1
    grep -q 'ra-tools validate /usr/share/ra-runner/tools.toml' "$f" || return 1
    grep -q 'build argument differs from the manifest' "$f" || return 1
    grep -q 'ra-tools install-apt /usr/share/ra-runner/tools.toml' "$f" || return 1
    grep -q 'uv --version | grep -Fq "uv ${UV_VERSION}"' "$f"
}
check "Containerfile: configured base images and selected direct packages have pin gates" containerfile_ok "$CF"
sed 's/^ARG UV_IMAGE$/ARG UV_IMAGE=ghcr.io\/astral-sh\/uv:latest/' "$CF" >"$T/cf-bad1"
check_not "Containerfile: guard bites on a defaulted UV_IMAGE" containerfile_ok "$T/cf-bad1"
sed 's#^RUN ra-tools install-apt /usr/share/ra-runner/tools.toml#RUN apt-get install -y chromium#' "$CF" >"$T/cf-bad2"
check_not "Containerfile: guard bites on an apt install that bypasses the manifest" containerfile_ok "$T/cf-bad2"
sed 's/^ARG DEBIAN_IMAGE$/ARG DEBIAN_IMAGE=docker.io\/library\/debian:trixie-slim/' "$CF" >"$T/cf-bad3"
check_not "Containerfile: guard bites on a tag default for the Debian image" containerfile_ok "$T/cf-bad3"
pin_claim_ok() {
    local cf="$1" doc="$2" prose
    prose="$(tr '\n' ' ' <"$doc")"
    ! grep -Fq 'EVERY input is pinned' "$cf" &&
    grep -Fq 'Every tool listed in tools.toml is pinned' "$cf" &&
    grep -Fq 'transitive apt dependencies' <<<"$prose" &&
    grep -Fq 'uv Python artifact download is not verified by an owner-supplied digest' <<<"$prose"
}
check "pinning claim names the exact pinned boundary and both residual inputs" pin_claim_ok "$CF" "$REPO/docs/architecture/runner-install-phase.md"
STALE_PIN_CLAIM="every input"" pinned"
check "docs: stale every-input-pinned claim is absent" bash -c '! grep -rIFq "$1" "${@:2}"' _ "$STALE_PIN_CLAIM" "$REPO/bladerunner" "$REPO/agent-47" "$REPO/contracts" "$REPO/handler" "$REPO/safehouse" "$REPO/docs" "$REPO/tests/runner"

# ======================= minor: --no-sandbox constrained, 20auto-upgrades kept =============================
nosandbox_ok() { # FILE: --no-sandbox appears only in the wrapper, and the wrapper refuses with a network interface
    local f="$1"
    [ "$(grep -v '^#' "$f" | grep -c -- 'chromium --no-sandbox')" -eq 1 ] || return 1
    grep -q 'refusing --no-sandbox with a network interface present' "$f" || return 1
    grep -q 'exit 126' "$f"
}
check "Containerfile: --no-sandbox is confined to the wrapper that refuses with a network interface" nosandbox_ok "$CF"
sed '/refusing --no-sandbox/d' "$CF" >"$T/cf-bad4"
check_not "Containerfile: no-sandbox guard bites when the refusal is removed" nosandbox_ok "$T/cf-bad4"

write_profile <<<"RA_HOSTNAME=testhost"
: >"$T/sudo.log"
rc_is "99: --undo-bootstrap dry run completes" 0 env PATH="$STUB:$PATH" TMPDIR="$T" bash "$L/99-uninstall.sh" --profile "$PROFILE" --undo-bootstrap
if grep -Eq 'command: .*20auto-upgrades' <<<"$OUT"; then bad "99: --undo-bootstrap plans no removal of 20auto-upgrades"; else ok "99: --undo-bootstrap plans no removal of 20auto-upgrades"; fi
if grep -Eq 'rm_path[^#]*20auto-upgrades' "$L/99-uninstall.sh"; then bad "99: source has no rm_path for 20auto-upgrades"; else ok "99: source has no rm_path for 20auto-upgrades"; fi
sed 's|^    rm_path "remove the unattended-upgrades origin file from 00".*|&\n    rm_path "remove the update-timer setting from 00" /etc/apt/apt.conf.d/20auto-upgrades|' "$L/99-uninstall.sh" >"$T/99-bad.sh"
if grep -Eq 'rm_path[^#]*20auto-upgrades' "$T/99-bad.sh"; then ok "99: guard bites on a copy that re-adds the removal"; else bad "99: guard bites on a copy that re-adds the removal"; fi

LOOKSTUB="$T/look-stub"
mkdir -p "$LOOKSTUB"
cat >"$LOOKSTUB/getent" <<'EOF'
#!/bin/sh
case "$1:$2" in
  passwd:lookalike) echo 'lookalike:x:4244:4244::/nonexistent:/bin/bash'; exit 0 ;;
  passwd:observer) echo 'observer:x:4245:4245::/nonexistent:/bin/bash'; exit 0 ;;
esac
exec /usr/bin/getent "$@"
EOF
cat >"$LOOKSTUB/id" <<'EOF'
#!/bin/sh
case "$*" in
  '-u lookalike') echo 4244 ;;
  '-u observer') echo 4245 ;;
  '-nG lookalike') echo lookalike ;;
  '-nG observer') echo observer ;;
  *) exec /usr/bin/id "$@" ;;
esac
EOF
cat >"$LOOKSTUB/sudo" <<EOF
#!/bin/sh
echo "\$*" >>"$T/look-sudo.log"
exit 1
EOF
chmod +x "$LOOKSTUB/getent" "$LOOKSTUB/id" "$LOOKSTUB/sudo"
write_profile <<<'RA_CLAUDE_RO_USER=observer'
: >"$T/look-sudo.log"
rc_is "99: pre-existing look-alike runner account is refused without a marker" 3 env PATH="$LOOKSTUB:$PATH" bash "$L/99-uninstall.sh" --profile "$PROFILE" --user lookalike
case "$OUT" in *"matching creation marker"*) ok "99: runner refusal explains the missing provenance" ;; *) bad "99: runner refusal explains the missing provenance" ;; esac
check "99: runner refusal happens before any sudo mutation" test ! -s "$T/look-sudo.log"
: >"$T/look-sudo.log"
rc_is "99: pre-existing look-alike diagnostics account is refused without a marker" 3 env PATH="$LOOKSTUB:$PATH" bash "$L/99-uninstall.sh" --profile "$PROFILE" --user absentrunner --undo-claude-ro --claude-user observer
case "$OUT" in *"matching creation marker"*) ok "99: diagnostics refusal explains the missing provenance" ;; *) bad "99: diagnostics refusal explains the missing provenance" ;; esac
check "99: diagnostics refusal happens before any sudo mutation" test ! -s "$T/look-sudo.log"

MARKER="$T/account.marker"
cat >"$MARKER" <<'EOF'
user=runner1
uid=4242
nonce=0123456789abcdef0123456789abcdef
EOF
MARKSTUB="$T/marker-stub"; mkdir -p "$MARKSTUB"
cat >"$MARKSTUB/id" <<'EOF'
#!/bin/sh
[ "$*" = '-u runner1' ] && { echo 4242; exit 0; }
exec /usr/bin/id "$@"
EOF
cat >"$MARKSTUB/stat" <<'EOF'
#!/bin/sh
case "$*" in '-c %u -- '*) echo "${STAT_UID:-0}" ;; *) exec /usr/bin/stat "$@" ;; esac
EOF
chmod +x "$MARKSTUB/id" "$MARKSTUB/stat"
check "99: exact account marker is accepted" env PATH="$MARKSTUB:$PATH" bash -c '. "$1"; account_marker_matches "$2" runner1' _ "$L/lib.sh" "$MARKER"
for variant in \
    'uid=4243|nonce=0123456789abcdef0123456789abcdef' \
    'uid=4242|nonce=0123' \
    'uid=4242|nonce=ABCDEF0123456789ABCDEF0123456789' \
    'uid=4242|nonce=0123456789abcdef0123456789abcdef\nextra=yes'; do
    printf 'user=runner1\n%b\n' "${variant/|/$'\n'}" >"$MARKER"
    check_not "99: malformed account marker is refused ($variant)" env PATH="$MARKSTUB:$PATH" bash -c '. "$1"; account_marker_matches "$2" runner1' _ "$L/lib.sh" "$MARKER"
done
cat >"$MARKER" <<'EOF'
user=runner1
uid=4242
nonce=0123456789abcdef0123456789abcdef
EOF
check_not "99: non-root-owned marker is refused" env STAT_UID=1000 PATH="$MARKSTUB:$PATH" bash -c '. "$1"; account_marker_matches "$2" runner1' _ "$L/lib.sh" "$MARKER"
ln -sf "$MARKER" "$T/account-link"
check_not "99: symlinked marker is refused" env PATH="$MARKSTUB:$PATH" bash -c '. "$1"; account_marker_matches "$2" runner1' _ "$L/lib.sh" "$T/account-link"
MARKMUT="$T/lib-marker-mutant.sh"
awk '
  /^account_marker_matches\(\)/ { print; print "    [ -f \"$1\" ]"; skip=1; next }
  skip && /^}/ { print; skip=0; next }
  !skip { print }
' "$L/lib.sh" >"$MARKMUT"
cat >"$MARKER" <<'EOF'
user=runner1
uid=4243
nonce=0123456789abcdef0123456789abcdef
EOF
check "99: marker mutation wrongly accepts uid mismatch" env PATH="$MARKSTUB:$PATH" bash -c '. "$1"; account_marker_matches "$2" runner1' _ "$MARKMUT" "$MARKER"
check "99: marker mutation wrongly accepts symlink" env PATH="$MARKSTUB:$PATH" bash -c '. "$1"; account_marker_matches "$2" runner1' _ "$MARKMUT" "$T/account-link"

UNCOPY="$T/uninstall-copy"; mkdir -p "$UNCOPY/markers"
cp "$L/lib.sh" "$UNCOPY/lib.sh"
sed "s|^MARKER_DIR=.*|MARKER_DIR=$UNCOPY/markers|" "$L/99-uninstall.sh" >"$UNCOPY/99-uninstall.sh"
printf 'marker\n' >"$UNCOPY/markers/runner-account"; : >"$UNCOPY/markers/files.tsv"
rc_is "99: absent account still schedules marker cleanup" 0 env PATH="$STUB:$PATH" bash "$UNCOPY/99-uninstall.sh" --profile "$PROFILE" --user absentrunner
case "$OUT" in *"remove runner account creation marker"*"remove file provenance manifest"*) ok "99: absent-account cleanup includes both provenance files" ;; *) bad "99: absent-account cleanup includes both provenance files" ;; esac
UNMUT="$T/uninstall-no-absent-cleanup.sh"
sed '/^rm_marker "remove runner account creation marker"/d; /^rm_marker "remove file provenance manifest"/d' "$UNCOPY/99-uninstall.sh" >"$UNMUT"
OUT="$(env PATH="$STUB:$PATH" bash "$UNMUT" --profile "$PROFILE" --user absentrunner 2>&1 || true)"
case "$OUT" in *"remove runner account creation marker"*|*"remove file provenance manifest"*) bad "99: absent-account cleanup guard bites on mutation" ;; *) ok "99: absent-account cleanup guard bites on mutation" ;; esac
PROV="$T/files.tsv"
printf 'created\t%s\t\nreplaced\t%s\t%s\n' \
    "$(printf /etc/example-created | base64 -w0)" \
    "$(printf /etc/example-replaced | base64 -w0)" \
    "$(printf /etc/example-replaced.~1~ | base64 -w0)" >"$PROV"
GOT="$(in_lib managed_file_action "$PROV" /etc/example-created)"
[ "$GOT" = remove ] && ok "99: provenance says to remove an installer-created file" || bad "99: created-file provenance action (got: $GOT)"
GOT="$(in_lib managed_file_action "$PROV" /etc/example-replaced)"
[ "$GOT" = 'restore|/etc/example-replaced.~1~' ] && ok "99: provenance names the exact backup to restore" || bad "99: replaced-file provenance action (got: $GOT)"
GOT="$(in_lib managed_file_action "$PROV" /etc/example-untracked)"
[ "$GOT" = leave ] && ok "99: untracked familiar path is left alone" || bad "99: untracked-file provenance action (got: $GOT)"

# ======================= setup and docs =======================================================================
rc_is "setup-all: refuses without a profile (exit 2)" 2 env -u RA_PROFILE_ENV bash "$L/setup-all.sh"

SETUP_COPY="$T/setup-runner"
cp -a -- "$RUNNER_DIR" "$SETUP_COPY"
SETUP_L="$SETUP_COPY/laptop"
SETUP_PROFILE="$T/setup.env"
cat >"$SETUP_PROFILE" <<'EOF'
RA_RUNNER_USER=runner1
RA_ADMIN_USER=admin1
RA_CLAUDE_RO_USER=diag1
RA_HOSTNAME=runner-example
RA_CONNECTOR_ADDRS=192.0.2.10
RA_RESOLVER_ADDRS=192.0.2.53
RA_VLAN_SUBNETS=192.0.2.0/24
RA_RUNNER_KEY_FILE=runner.pub
RA_CLAUDE_RO_KEY_FILE=diag.pub
RA_WIFI_CONNECTION=example-wifi-profile
RA_NET_HELPER=pasta
RA_IMAGE_TAG=localhost/runner-image:1
EOF
chmod 0600 "$SETUP_PROFILE"
printf 'ssh-ed25519 %s example\n' "AAAAC3NzaC1lZDI1NTE5AAAAI$(printf 'A%.0s' $(seq 1 40))" >"$T/runner.pub"
cp "$T/runner.pub" "$T/diag.pub"
SETUP_STUB="$T/setup-stub"
mkdir -p "$SETUP_STUB"
cat >"$SETUP_STUB/sudo" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
-v) exit 0 ;;
-n) exit 0 ;;
esac
args=()
for arg in "$@"; do
    case "$arg" in
    /var/lib/ra-runner-setup* | /var/lib/ra-runner-stage*) arg="$SETUP_TEST_ROOT$arg" ;;
    esac
    if [ "$arg" = root ]; then
        if [ "${args[-1]:-}" = -o ]; then arg="$(id -un)"; else arg="$(id -gn)"; fi
    fi
    args+=("$arg")
done
exec "${args[@]}"
EOF
cat >"$SETUP_STUB/id" <<'EOF'
#!/usr/bin/env bash
[ "$*" = '-u runner1' ] && { echo 4242; exit 0; }
exec /usr/bin/id "$@"
EOF
chmod +x "$SETUP_STUB/sudo" "$SETUP_STUB/id"
cat >"$SETUP_L/06-firewall.sh" <<EOF
#!/usr/bin/env bash
printf '%s\n' original >"$T/setup-phase-result"
EOF
chmod +x "$SETUP_L/06-firewall.sh"
SETUP_FIFO="$T/setup-input"
mkfifo "$SETUP_FIFO"
mkdir -p "$T/setup-root/var/lib"
env PATH="$SETUP_STUB:$PATH" SETUP_TEST_ROOT="$T/setup-root" script -qefc "bash '$SETUP_L/setup-all.sh' --profile '$SETUP_PROFILE' --apply --recorded --resume-from firewall" "$T/setup.typescript" \
    <"$SETUP_FIFO" >"$T/setup.out" 2>&1 &
SETUP_PID=$!
exec {SETUP_INPUT}>"$SETUP_FIFO"
if wait_until 20 grep -Fq 'Type the word proceed' "$T/setup.typescript"; then
    cat >"$SETUP_L/06-firewall.sh" <<EOF
#!/usr/bin/env bash
printf '%s\n' swapped >"$T/setup-phase-result"
EOF
    chmod +x "$SETUP_L/06-firewall.sh"
    printf 'proceed\n' >&"$SETUP_INPUT"
    exec {SETUP_INPUT}>&-
    wait "$SETUP_PID"
    setup_rc=$?
    if [ "$setup_rc" -eq 0 ] && [ "$(cat "$T/setup-phase-result" 2>/dev/null)" = original ]; then
        ok "setup-all: confirmed firewall executes the staged original after its checkout path is swapped"
    else
        bad "setup-all: confirmed firewall executes the staged original after its checkout path is swapped (exit $setup_rc, result $(cat "$T/setup-phase-result" 2>/dev/null || echo missing))"
    fi
else
    exec {SETUP_INPUT}>&-
    wait "$SETUP_PID" || true
    bad "setup-all: reached its confirmation prompt for the staging race test"
fi
keys_in_lib="$(sed -n '/^PROFILE_KEYS=/,/"$/p' "$L/lib.sh" | grep -o 'RA_[A-Z0-9_]*' | sort -u)"
keys_in_doc="$(grep -o '^| `RA_[A-Z0-9_]*`' "$REPO/docs/deployment/runner-profile-keys.md" | grep -o 'RA_[A-Z0-9_]*' | sort -u)"
if [ -n "$keys_in_lib" ] && [ "$keys_in_lib" = "$keys_in_doc" ]; then ok "docs: runner-profile-keys.md lists exactly the keys lib.sh accepts"; else bad "docs: key list mismatch"; fi
check "docs: install-phase options document exists with three options and a recommendation" bash -c 'grep -c "^## Option" "$1" | grep -qx 3 && grep -q "^## Recommendation" "$1"' _ "$REPO/docs/architecture/runner-install-phase.md"

# ======================= privacy scan of everything this task added ==========================================
# Patterns are built from pieces so this file does not contain the strings it hunts for.
P1="203.0.113"".250"; P2="203.0.113"".25"; P3="runner.example"".invalid"; P4="id_ed25519_runner_""example"; P5="id_ed25519_admin_""example"; P6="example-pin-""placeholder"
scan_dirs=("$REPO/bladerunner" "$REPO/agent-47" "$REPO/contracts" "$REPO/handler" "$REPO/safehouse" "$REPO/docs" "$REPO/tests/runner" "$REPO/.github")
scan_root_files=()
while IFS= read -r -d '' f; do
    scan_root_files+=("$f")
done < <(find "$REPO" -maxdepth 1 -type f ! -name '.git' -print0)
scan_targets=("${scan_dirs[@]}" "${scan_root_files[@]}")
hits=0
for pat in "$P1" "$P2" "$P3" "$P4" "$P5" "$P6"; do
    n="$(grep -rIF -- "$pat" "${scan_targets[@]}" 2>/dev/null | wc -l)"
    [ "$n" -eq 0 ] || { hits=$((hits + n)); printf '  forbidden string hit (%s matches)\n' "$n"; }
done
if [ "$hits" -eq 0 ]; then ok "privacy: no original default or site string in source dirs, docs, root files, .github/, or tests/"; else bad "privacy: forbidden strings found"; fi
# IPv4 literals: allow only the three documentation ranges, the fixed range constants the egress filter
# needs, and loopback (127.0.0.0/8: a local callback page or a loopback listener is not a site address).
# The chromium_version "NNN.N.N.N-example" strings in the example profiles are version numbers, not
# addresses, and are removed before the scan. Anything else fails.
ipv4_unexpected() { # stdin: text; prints each IPv4 literal that is not allowed
    sed -E "s/chromium_version = \"[0-9.]+-example\"//; s#/dev/tcp/1\\.1\\.1\\.1/53##; s/RA_HOST_ADDRS='8\\.8\\.8\\.8 /RA_HOST_ADDRS='/; s/daddr 8\\.8\\.8\\.8 (drop|counter)/daddr DOC \\1/" |
        grep -oE '\b([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?\b' |
        grep -vE '^(192\.0\.2|198\.51\.100|203\.0\.113)\.' |
        grep -vE '^127\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}(/(8|32))?$' |
        grep -vxE '0\.0\.0\.0/(0|1|8|32)|10\.0\.0\.0/8|100\.64\.0\.0/10|128\.0\.0\.0/1|169\.254\.0\.0/16|172\.16\.0\.0/12|192\.0\.0\.0/24|192\.168\.0\.0/16|198\.18\.0\.0/15|224\.0\.0\.0/(3|4)|240\.0\.0\.0/4|255\.255\.255\.255/32|999\.1\.1\.1' || true
}
ipv4_hits="$(grep -rIh '' "${scan_targets[@]}" 2>/dev/null | ipv4_unexpected)"
# Negative case: the filter still catches a public address, a near-loopback one and a non-loopback /8.
ng_a=8.8; ng_b=128.0; ng_c=12.0; ng_d=100.0 # built from halves so this file holds no literal address of its own
NEG_HITS="$(printf '%s\n' 'ok 203.0.113.5 127.0.0.1 127.255.0.2/32' "bad $ng_a.8.8 $ng_b.0.1 $ng_c.0.1 $ng_d.0.1" "chromium_version = \"$ng_d.0.1-example\"" | ipv4_unexpected | tr '\n' ' ')"
if [ "$NEG_HITS" = "$ng_a.8.8 $ng_b.0.1 $ng_c.0.1 $ng_d.0.1 " ]; then ok "privacy: the IPv4 scan allows loopback and still catches other literals"; else bad "privacy: the IPv4 scan allows loopback and still catches other literals (got: $NEG_HITS)"; fi
if [ -z "$ipv4_hits" ]; then ok "privacy: IPv4 literals are documentation ranges or fixed RFC range constants only"; else bad "privacy: unexpected IPv4 literal: $ipv4_hits"; fi

# ======================= upload admission, realistic checkouts, installer apply ================================
# uploads.sh is a test script of its own (bash tests/runner/uploads.sh runs it alone). Its PASS and FAIL
# lines are printed here and counted into this run; a run that ends without its own summary line counts
# as one more failure.
UPLOADS_OUT="$(RUNNER_DIR="$RUNNER_DIR" bash "$HERE/uploads.sh" 2>&1)"
uploads_rc=$?
printf '%s\n' "$UPLOADS_OUT" | grep -v '^[0-9]* passed, [0-9]* failed$'
PASS=$((PASS + $(grep -c '^PASS ' <<<"$UPLOADS_OUT")))
FAIL=$((FAIL + $(grep -c '^FAIL ' <<<"$UPLOADS_OUT")))
if ! grep -Eq '^[0-9]+ passed, [0-9]+ failed$' <<<"$UPLOADS_OUT"; then bad "uploads.sh ran to its summary line (exit $uploads_rc)"; fi
if [ "$uploads_rc" -ne 0 ] && ! grep -q '^FAIL ' <<<"$UPLOADS_OUT"; then bad "uploads.sh exit code $uploads_rc without a FAIL line"; fi

# entrypoint.sh is a test script of its own (bash tests/runner/entrypoint.sh runs it alone), counted here like uploads.sh.
ENTRYPOINT_OUT="$(RUNNER_DIR="$RUNNER_DIR" bash "$HERE/entrypoint.sh" 2>&1)"
entrypoint_rc=$?
printf '%s\n' "$ENTRYPOINT_OUT" | grep -v '^[0-9]* passed, [0-9]* failed$'
PASS=$((PASS + $(grep -c '^PASS ' <<<"$ENTRYPOINT_OUT")))
FAIL=$((FAIL + $(grep -c '^FAIL ' <<<"$ENTRYPOINT_OUT")))
if ! grep -Eq '^[0-9]+ passed, [0-9]+ failed$' <<<"$ENTRYPOINT_OUT"; then bad "entrypoint.sh ran to its summary line (exit $entrypoint_rc)"; fi
if [ "$entrypoint_rc" -ne 0 ] && ! grep -q '^FAIL ' <<<"$ENTRYPOINT_OUT"; then bad "entrypoint.sh exit code $entrypoint_rc without a FAIL line"; fi

# laptop.sh is a test script of its own (bash tests/runner/laptop.sh runs it alone), counted here like entrypoint.sh.
LAPTOP_OUT="$(RUNNER_DIR="$RUNNER_DIR" bash "$HERE/laptop.sh" 2>&1)"
laptop_rc=$?
printf '%s\n' "$LAPTOP_OUT" | grep -v '^[0-9]* passed, [0-9]* failed$'
PASS=$((PASS + $(grep -c '^PASS ' <<<"$LAPTOP_OUT")))
FAIL=$((FAIL + $(grep -c '^FAIL ' <<<"$LAPTOP_OUT")))
if ! grep -Eq '^[0-9]+ passed, [0-9]+ failed$' <<<"$LAPTOP_OUT"; then bad "laptop.sh ran to its summary line (exit $laptop_rc)"; fi
if [ "$laptop_rc" -ne 0 ] && ! grep -q '^FAIL ' <<<"$LAPTOP_OUT"; then bad "laptop.sh exit code $laptop_rc without a FAIL line"; fi

# server.sh is a focused test script, counted like laptop.sh.
SERVER_OUT="$(RUNNER_DIR="$RUNNER_DIR" bash "$HERE/server.sh" 2>&1)"
server_rc=$?
printf '%s\n' "$SERVER_OUT" | grep -v '^[0-9]* passed, [0-9]* failed$'
PASS=$((PASS + $(grep -c '^PASS ' <<<"$SERVER_OUT")))
FAIL=$((FAIL + $(grep -c '^FAIL ' <<<"$SERVER_OUT")))
if ! grep -Eq '^[0-9]+ passed, [0-9]+ failed$' <<<"$SERVER_OUT"; then bad "server.sh ran to its summary line (exit $server_rc)"; fi
if [ "$server_rc" -ne 0 ] && ! grep -q '^FAIL ' <<<"$SERVER_OUT"; then bad "server.sh exit code $server_rc without a FAIL line"; fi

# ======================= python3.NN image links, smoke check, selftest mount allowlist ========================
# pylinks.sh is a test script of its own (bash tests/runner/pylinks.sh runs it alone), counted here like uploads.sh.
PYLINKS_OUT="$(RUNNER_DIR="$RUNNER_DIR" bash "$HERE/pylinks.sh" 2>&1)"
pylinks_rc=$?
printf '%s\n' "$PYLINKS_OUT" | grep -v '^[0-9]* passed, [0-9]* failed$'
PASS=$((PASS + $(grep -c '^PASS ' <<<"$PYLINKS_OUT")))
FAIL=$((FAIL + $(grep -c '^FAIL ' <<<"$PYLINKS_OUT")))
if ! grep -Eq '^[0-9]+ passed, [0-9]+ failed$' <<<"$PYLINKS_OUT"; then bad "pylinks.sh ran to its summary line (exit $pylinks_rc)"; fi
if [ "$pylinks_rc" -ne 0 ] && ! grep -q '^FAIL ' <<<"$PYLINKS_OUT"; then bad "pylinks.sh exit code $pylinks_rc without a FAIL line"; fi

# tools.sh is a test script of its own (bash tests/runner/tools.sh runs it alone), counted here like pylinks.sh.
TOOLS_OUT="$(RUNNER_DIR="$RUNNER_DIR" bash "$HERE/tools.sh" 2>&1)"
tools_rc=$?
printf '%s\n' "$TOOLS_OUT" | grep -v '^[0-9]* passed, [0-9]* failed$'
PASS=$((PASS + $(grep -c '^PASS ' <<<"$TOOLS_OUT")))
FAIL=$((FAIL + $(grep -c '^FAIL ' <<<"$TOOLS_OUT")))
if ! grep -Eq '^[0-9]+ passed, [0-9]+ failed$' <<<"$TOOLS_OUT"; then bad "tools.sh ran to its summary line (exit $tools_rc)"; fi
if [ "$tools_rc" -ne 0 ] && ! grep -q '^FAIL ' <<<"$TOOLS_OUT"; then bad "tools.sh exit code $tools_rc without a FAIL line"; fi

# gyst-parity.sh is a test script of its own (bash tests/runner/gyst-parity.sh runs it alone), counted here like tools.sh.
GYSTPARITY_OUT="$(RUNNER_DIR="$RUNNER_DIR" bash "$HERE/gyst-parity.sh" 2>&1)"
gystparity_rc=$?
printf '%s\n' "$GYSTPARITY_OUT" | grep -v '^[0-9]* passed, [0-9]* failed$'
PASS=$((PASS + $(grep -c '^PASS ' <<<"$GYSTPARITY_OUT")))
FAIL=$((FAIL + $(grep -c '^FAIL ' <<<"$GYSTPARITY_OUT")))
if ! grep -Eq '^[0-9]+ passed, [0-9]+ failed$' <<<"$GYSTPARITY_OUT"; then bad "gyst-parity.sh ran to its summary line (exit $gystparity_rc)"; fi
if [ "$gystparity_rc" -ne 0 ] && ! grep -q '^FAIL ' <<<"$GYSTPARITY_OUT"; then bad "gyst-parity.sh exit code $gystparity_rc without a FAIL line"; fi

# profiles.sh is a test script of its own (bash tests/runner/profiles.sh runs it alone), counted here like tools.sh.
PROFILES_OUT="$(RUNNER_DIR="$RUNNER_DIR" bash "$HERE/profiles.sh" 2>&1)"
profiles_rc=$?
printf '%s\n' "$PROFILES_OUT" | grep -v '^[0-9]* passed, [0-9]* failed$'
PASS=$((PASS + $(grep -c '^PASS ' <<<"$PROFILES_OUT")))
FAIL=$((FAIL + $(grep -c '^FAIL ' <<<"$PROFILES_OUT")))
if ! grep -Eq '^[0-9]+ passed, [0-9]+ failed$' <<<"$PROFILES_OUT"; then bad "profiles.sh ran to its summary line (exit $profiles_rc)"; fi
if [ "$profiles_rc" -ne 0 ] && ! grep -q '^FAIL ' <<<"$PROFILES_OUT"; then bad "profiles.sh exit code $profiles_rc without a FAIL line"; fi

# install-profiles.sh is a test script of its own (bash tests/runner/install-profiles.sh runs it alone), counted here like tools.sh.
INSTALLPROF_OUT="$(RUNNER_DIR="$RUNNER_DIR" bash "$HERE/install-profiles.sh" 2>&1)"
installprof_rc=$?
printf '%s\n' "$INSTALLPROF_OUT" | grep -v '^[0-9]* passed, [0-9]* failed$'
PASS=$((PASS + $(grep -c '^PASS ' <<<"$INSTALLPROF_OUT")))
FAIL=$((FAIL + $(grep -c '^FAIL ' <<<"$INSTALLPROF_OUT")))
if ! grep -Eq '^[0-9]+ passed, [0-9]+ failed$' <<<"$INSTALLPROF_OUT"; then bad "install-profiles.sh ran to its summary line (exit $installprof_rc)"; fi
if [ "$installprof_rc" -ne 0 ] && ! grep -q '^FAIL ' <<<"$INSTALLPROF_OUT"; then bad "install-profiles.sh exit code $installprof_rc without a FAIL line"; fi

# inspect.sh runs the package inspection script in a sandbox, counted like server.sh.
INSPECT_OUT="$(RUNNER_DIR="$RUNNER_DIR" bash "$HERE/inspect.sh" 2>&1)"
inspect_rc=$?
printf '%s\n' "$INSPECT_OUT" | grep -v '^[0-9]* passed, [0-9]* failed$'
PASS=$((PASS + $(grep -c '^PASS ' <<<"$INSPECT_OUT")))
FAIL=$((FAIL + $(grep -c '^FAIL ' <<<"$INSPECT_OUT")))
if ! grep -Eq '^[0-9]+ passed, [0-9]+ failed$' <<<"$INSPECT_OUT"; then bad "inspect.sh ran to its summary line (exit $inspect_rc)"; fi
if [ "$inspect_rc" -ne 0 ] && ! grep -q '^FAIL ' <<<"$INSPECT_OUT"; then bad "inspect.sh exit code $inspect_rc without a FAIL line"; fi

# server-apply.sh is a test script of its own (bash tests/runner/server-apply.sh runs it alone), counted here like tools.sh.
SERVERAPPLY_OUT="$(RUNNER_DIR="$RUNNER_DIR" bash "$HERE/server-apply.sh" 2>&1)"
serverapply_rc=$?
printf '%s\n' "$SERVERAPPLY_OUT" | grep -v '^[0-9]* passed, [0-9]* failed$'
PASS=$((PASS + $(grep -c '^PASS ' <<<"$SERVERAPPLY_OUT")))
FAIL=$((FAIL + $(grep -c '^FAIL ' <<<"$SERVERAPPLY_OUT")))
if ! grep -Eq '^[0-9]+ passed, [0-9]+ failed$' <<<"$SERVERAPPLY_OUT"; then bad "server-apply.sh ran to its summary line (exit $serverapply_rc)"; fi
if [ "$serverapply_rc" -ne 0 ] && ! grep -q '^FAIL ' <<<"$SERVERAPPLY_OUT"; then bad "server-apply.sh exit code $serverapply_rc without a FAIL line"; fi

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
