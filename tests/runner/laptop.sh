#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Focused tests for the laptop scripts (agent-47#37 review threads):
#   - 04: the verified-source install path records file provenance like the normal path,
#   - 00: an authorized_keys entry with an options prefix counts as a key,
#   - 06: an IPv6 --main-addr with a prefix other than /128 is refused with a clear message,
#   - 10: the Match AllowUsers wording matches sshd_config(5) (Match overrides the global section).
# Plain bash, sudo and getent stubbed, nothing here changes the machine it runs on.
#
#   bash tests/runner/laptop.sh     (RUNNER_DIR=/path/to/copy to prove a revert)

set -u
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd -- "$HERE/../.." && pwd)"
RUNNER_DIR="${RUNNER_DIR:-$REPO/bladerunner/runner}"
L="$RUNNER_DIR/laptop"
# shellcheck source=common.sh
. "$HERE/common.sh"

# A failure prints the exit code of the script run last (LAST_RC) and its whole output, so a log from
# another machine shows why.
LAST_RC=""
outcase() { # NAME PATTERN: $OUT must contain the pattern
    case "$OUT" in *"$2"*) ok "$1" ;; *) bad "$1 (script exit ${LAST_RC:-?}; output follows)"; printf '%s\n' "$OUT" | sed 's/^/  | /' ;; esac
}
outnot() { # NAME PATTERN: $OUT must not contain the pattern
    case "$OUT" in *"$2"*) bad "$1 (script exit ${LAST_RC:-?}; output follows)"; printf '%s\n' "$OUT" | sed 's/^/  | /' ;; *) ok "$1" ;; esac
}

STUB="$T/stub"
mkdir -p "$STUB" "$T/home-opts/.ssh" "$T/home-comment/.ssh"
cat >"$STUB/sudo" <<EOF
#!/bin/sh
echo "\$*" >>"$T/sudo.log"
exit 1
EOF
cat >"$STUB/getent" <<EOF
#!/bin/sh
if [ "\$1" = passwd ] && [ "\$2" = optsadmin ]; then echo "optsadmin:x:4242:4242::$T/home-opts:/bin/bash"; exit 0; fi
if [ "\$1" = passwd ] && [ "\$2" = commentadmin ]; then echo "commentadmin:x:4243:4243::$T/home-comment:/bin/bash"; exit 0; fi
exec /usr/bin/getent "\$@"
EOF
# 00 refuses to run as root (require_admin) and needs apt-get; the runner runs these tests as root and
# may have no apt-get, so id reports an ordinary admin user and apt-get is a no-op stub.
cat >"$STUB/id" <<'EOF'
#!/bin/sh
case "$1" in
-u) echo 1000 ;;
-un) echo admin1 ;;
*) exec /usr/bin/id "$@" ;;
esac
EOF
printf '#!/bin/sh\nexit 0\n' >"$STUB/apt-get"
chmod +x "$STUB/sudo" "$STUB/getent" "$STUB/id" "$STUB/apt-get"
: >"$T/sudo.log"

# ======================= T9: 04 verified-source install records provenance ====================================
# install_file is cut out of the script and run with the helpers it calls replaced by loggers, so the test sees
# the order of the calls without a root-owned staging directory.
extract_install_file() { sed -n '/^install_file() {/,/^}/p' "$L/04-install-runner-tools.sh"; }
prov_log() { # DEST ; prints the call order for a verified-source install of one file
    local log="$T/prov.log"
    : >"$log"
    bash -c '
        log="$1"; dest="$2"; body="$3"
        run_change() { echo "change" >>"$log"; LAST=done; }
        file_provenance_begin() { echo "begin $1" >>"$log"; }
        file_provenance_finish() { echo "finish $1" >>"$log"; }
        already_ok() { echo "already" >>"$log"; }
        meta_matches() { return 1; }
        declare -A expected_sum=([ra-runner-sweep]=00)
        VERIFIED_SRC=/verified.stage
        eval "$body"
        install_file "desc" "/verified.stage/ra-runner-sweep" "$dest" root root 0755
    ' _ "$log" "$1" "$(extract_install_file)"
    cat "$log"
}
check "04: install_file was found in the script" test -n "$(extract_install_file)"
OUT="$(prov_log /usr/local/lib/ra-runner/ra-runner-sweep)"
want=$'begin /usr/local/lib/ra-runner/ra-runner-sweep\nchange\nfinish /usr/local/lib/ra-runner/ra-runner-sweep'
if [ "$OUT" = "$want" ]; then ok "04: the verified-source path begins and finishes provenance around the install"; else bad "04: the verified-source path begins and finishes provenance around the install ($OUT)"; fi

# ======================= T8: 00 counts a key that has an options prefix =======================================
K='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
printf 'from="192.0.2.1",command="echo a b",no-pty %s opts\n' "$K" >"$T/home-opts/.ssh/authorized_keys"
printf '# %s\n\n# from="192.0.2.1" %s\n' "$K" "$K" >"$T/home-comment/.ssh/authorized_keys"
: >"$T/sudo.log"
# No timeout(1) here: run.sh puts a stub timeout on PATH (it logs and exits 0 without running the
# command), and the script prints nothing at all through it. The dry run ends on its own.
OUT="$(env PATH="$STUB:$PATH" bash "$L/00-bootstrap.sh" --hostname testhost --user runner1 --admin-user optsadmin 2>&1)"
LAST_RC=$?
outnot "00: a key with an options prefix is not refused as missing" "has no public key"
outcase "00: the options-prefixed key is counted" "Admin key check: 1 key(s)"
: >"$T/sudo.log"
OUT="$(env PATH="$STUB:$PATH" bash "$L/00-bootstrap.sh" --hostname testhost --user runner1 --admin-user commentadmin 2>&1)"
LAST_RC=$?
outcase "00: only commented-out keys are still refused" "has no public key"
check "00: the refusal changed nothing (stub sudo never called)" test ! -s "$T/sudo.log"

# ======================= T7: 06 refuses an IPv6 prefix other than /128 =========================================
for addr in 2001:db8::/64 2001:db8::1/127 2001:db8::/1; do
    OUT="$(env PATH="$STUB:$PATH" bash "$L/06-firewall.sh" --main-addr "$addr" 2>&1)"
    rc=$?
    if [ "$rc" -eq 2 ]; then ok "06: IPv6 --main-addr $addr is refused (exit 2)"; else bad "06: IPv6 --main-addr $addr is refused (exit $rc, wanted 2)"; fi
    outcase "06: $addr refusal says why" "IPv6 prefix other than /128"
done
for addr in 2001:db8::1 2001:db8::1/128 198.51.100.0/28 198.51.100.7; do
    OUT="$(env PATH="$STUB:$PATH" SSH_CONNECTION="203.0.113.9 50000 192.0.2.1 22" bash "$L/06-firewall.sh" --main-addr "$addr" 2>&1)"
    outnot "06: --main-addr $addr is not refused for its prefix" "IPv6 prefix other than /128"
done
# valid_addr is not narrowed: it still accepts an IPv6 CIDR (other callers rely on it).
check "lib: valid_addr still accepts an IPv6 CIDR" bash -c '. "$1"; valid_addr 2001:db8::/32' _ "$L/lib.sh"

# ======================= comment fix: Match keywords override the global section ===============================
check "10: no wording says the Match AllowUsers adds to the global one" bash -c '! grep -Eiq "adds? to the global|in addition to the global|add(s|ed)? to the global" "$1"' _ "$L/10-claude-readonly-account.sh"
check "10: the wording cites sshd_config(5) Match override" grep -Eq 'override' "$L/10-claude-readonly-account.sh"

# ======================= R1-04: 04 refuses a source folder others can write, unless --verify-sums =============
printf 'RA_RUNNER_USER=runner1\nRA_IMAGE_TAG=localhost/test-image:1\n' >"$T/r104.env"
chmod 0600 "$T/r104.env"
# A PATH with the sudo and getent stubs and a stat stub, but not the id stub: the check compares file owners
# with the real uid. The stat stub makes every directory outside the test directory look like "this user,
# 755", so the walk up to / does not depend on the machine's layout; TEST_ROOT_PATH names one path that
# reports owner 0 (a root-owned entry), with its real mode.
S04="$T/s04-stub"
mkdir -p "$S04"
cp "$STUB/sudo" "$STUB/getent" "$S04/"
cat >"$S04/stat" <<EOF
#!/bin/sh
if [ "\$1" = -c ] && [ "\$2" = '%u %a' ]; then
  for last; do :; done
  case "\$last" in
  "\${TEST_ROOT_PATH:-/path/that/cannot/match}") echo "0 \$(/usr/bin/stat -c %a -- "\$last")"; exit 0 ;;
  "$T" | "$T"/*) ;;
  *) echo "\$(/usr/bin/id -u) 755"; exit 0 ;;
  esac
fi
exec /usr/bin/stat "\$@"
EOF
chmod +x "$S04/stat"
refused04() { # NAME: the last run04 was refused by the source-trust check itself (not by a later step)
    if [ "$LAST_RC" -eq 3 ] && [[ $OUT == *"refusing to install from"* ]]; then ok "$1"; else bad "$1 (script exit $LAST_RC; output follows)"; printf '%s\n' "$OUT" | sed 's/^/  | /'; fi
}
src04() { # NAME: a private copy of the toolkit as the source folder
    mkdir -p "$T/$1"
    cp -a -- "$RUNNER_DIR/." "$T/$1/"
    chmod -R go-w "$T/$1"
}
run04() { # SRC [extra args...]
    local src="$1"
    shift
    OUT="$(env PATH="$S04:$PATH" bash "$L/04-install-runner-tools.sh" --profile "$T/r104.env" --src "$src" "$@" 2>&1)"
    LAST_RC=$?
}
src04 s-clean
run04 "$T/s-clean"
outnot "04 src: a source folder only its owner can write is not refused for that" "refusing to install from"
src04 s-gw
chmod g+w "$T/s-gw/ra-runner-sweep"
run04 "$T/s-gw"
refused04 "04 src: a group-writable source file is refused (exit 3)"
outcase "04 src: the refusal names the cause and --verify-sums" "use --verify-sums"
src04 s-ow
chmod o+w "$T/s-ow"
run04 "$T/s-ow"
refused04 "04 src: a world-writable source folder is refused (exit 3)"
src04 s-lw
chmod g+w "$T/s-lw/laptop"
run04 "$T/s-lw"
refused04 "04 src: a group-writable laptop subfolder is refused (exit 3)"
# With --verify-sums the install reads root-owned verified copies, so the source folder's mode does not matter.
run04 "$T/s-gw" --verify-sums "$T/no-such-sums.txt"
outnot "04 src: --verify-sums is not refused for a writable source folder" "refusing to install from"
# Ancestors: the folder may be intact while a directory above it is open to others.
mkdir -p "$T/par-w" "$T/par-ok" "$T/par-sticky" "$T/par-sticky-root"
chmod 0700 "$T/par-ok"
chmod 0777 "$T/par-w"
chmod 1777 "$T/par-sticky" "$T/par-sticky-root"
for par in par-w par-ok par-sticky par-sticky-root; do
    mkdir -p "$T/$par/src"
    cp -a -- "$RUNNER_DIR/." "$T/$par/src/"
    chmod -R go-w "$T/$par/src"
done
run04 "$T/par-w/src"
refused04 "04 src: a world-writable parent directory is refused (exit 3)"
outcase "04 src: the parent refusal names the directory kind" "parent directory"
run04 "$T/par-ok/src"
outnot "04 src: a private parent directory is accepted" "refusing to install from"
run04 "$T/par-sticky/src"
outnot "04 src: a sticky world-writable parent with an entry I own is accepted" "refusing to install from"
if [ "$(id -u)" -ne 0 ]; then
    OUT="$(env TEST_ROOT_PATH="$T/par-sticky-root/src" PATH="$S04:$PATH" bash "$L/04-install-runner-tools.sh" --profile "$T/r104.env" --src "$T/par-sticky-root/src" 2>&1)"
    LAST_RC=$?
    refused04 "04 src: a sticky world-writable parent with a root-owned entry is refused (exit 3)"
else
    ok "04 src: (root run) the sticky root-owned case needs a non-root admin"
fi
# SRC is resolved once: a symlink to a folder under a writable parent is judged by where it really is.
ln -sfn "$T/par-w/src" "$T/link-to-writable"
run04 "$T/link-to-writable"
refused04 "04 src: a symlinked source path is judged by its real location (exit 3)"
check "04 src: the refusals changed nothing (stub sudo never called)" test ! -s "$T/sudo.log"

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
