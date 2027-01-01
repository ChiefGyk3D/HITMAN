#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Tests for runner/server/inspect-packages.sh. The script is EXECUTED in a sandbox: sudo, apt-get and dpkg-deb are stubs,
# the apply script is a fake that prints a plan, and the "debs" are tar files holding Package, Version, ctl.tar and fs.tar.
# Nothing here touches the machine. The production script has one tagged line (seam:path) rewritten in a per-case copy.
set -u
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd -- "$HERE/../.." && pwd)"
RUNNER_DIR="${RUNNER_DIR:-$REPO/bladerunner/runner}"
# shellcheck source=common.sh
. "$HERE/common.sh"
PROD="$RUNNER_DIR/server/inspect-packages.sh"
DOC="${DOC:-$REPO/safehouse/docs/ai-server-apply.md}"
ESC=$'\033'

mk_case() { # NAME: SB, BIN, FIX, H (home), RUN (a copy of the script with the sandbox PATH), plan files
    SB="$T/$1"
    BIN="$SB/bin" FIX="$SB/fix" H="$SB/home"
    mkdir -p "$BIN" "$FIX" "$H"
    chmod 755 "$SB" "$H"
    : >"$SB/calls.log"
    cat >"$BIN/sudo" <<'EOF'
#!/bin/sh
# the production call is: sudo env -i PATH=... /bin/bash -p APPLY args; run the fake apply script directly
shift 5
exec /bin/bash "$@"
EOF
    cat >"$BIN/apt-get" <<EOF
#!/bin/bash
echo "apt-get \$*" >>"$SB/calls.log"
echo "ULIMIT \$(ulimit -f)" >>"$SB/calls.log"
[ "\$1" = download ] || exit 99
[ -n "\${APT_CONFIG:-}" ] && [ -s "\$APT_CONFIG" ] || { echo "no isolated apt config" >&2; exit 98; }
spec="\${3:-}"; n="\${spec%%=*}"; v="\${spec#*=}"
[ -f "$FIX/\${n}_\${v}.deb" ] || exit 100
cp -- "$FIX/\${n}_\${v}.deb" "./\${n}_\${v}.deb"
EOF
    cat >"$BIN/dpkg-deb" <<'EOF'
#!/bin/bash
case "$1" in
-f) tar -xOf "$2" "$3" ;;
--ctrl-tarfile) tar -xOf "$2" ctl.tar ;;
--fsys-tarfile) tar -xOf "$2" fs.tar ;;
-x) mkdir -p "$3" && tar -xOf "$2" fs.tar | tar -xf - -C "$3" --no-same-owner
    [ ! -e "$X_ESCAPE" ] || ln -s /tmp/outside "$3/escape" ;;
*) exit 97 ;;
esac
EOF
    cat >"$BIN/tar" <<EOF
#!/bin/sh
case "\$*" in *--no-same-permissions*) [ ! -e "$SB/tar-sleep" ] || sleep 30 ;; esac
exec /usr/bin/tar "\$@"
EOF
    cat >"$BIN/id" <<EOF
#!/bin/sh
if [ -f "$SB/asroot" ] && [ "\$1" = -u ]; then echo 0; exit 0; fi
exec /usr/bin/id "\$@"
EOF
    chmod +x "$BIN"/*
    cat >"$SB/apply.sh" <<EOF
#!/bin/bash
echo "apply \$*" >>"$SB/calls.log"
case "\$1" in
--print-apt-config) echo 'APT::Get::Assume-Yes "false";'; exit 0 ;;
--args-file)
    [ -f "$SB/plan-lines" ] || { echo "nothing to install"; exit 0; }
    n=\$(( \$(cat "$SB/dry-count" 2>/dev/null || echo 0) + 1 )); echo \$n >"$SB/dry-count"
    pl="$SB/plan-lines"; [ ! -f "$SB/plan-lines2" ] || [ "\$n" -lt 2 ] || pl="$SB/plan-lines2"
    lines="\$(LC_ALL=C sort "\$pl")"
    sha="\$(sha256sum <<<"\$lines")"; sha="\${sha%% *}"
    [ ! -f "$SB/sha-override" ] || sha="\$(cat "$SB/sha-override")"
    echo "apt would install: x"
    echo "apt plan (apt-get -s install, as sorted lines):"
    sed 's/^/    /' <<<"\$lines"
    echo "plan sha256: \$sha"
    exit 0 ;;
esac
exit 2
EOF
    RUN="$SB/inspect.sh"
    sed -e "s|^PATH=/usr/sbin:/usr/bin:/sbin:/bin # seam:path|PATH=$BIN:/usr/bin:/bin # seam:path|" \
        -e "s|^APPLY=/root/ra-server/runner/server/apply-server.sh # seam:apply|APPLY=$SB/apply.sh # seam:apply|" \
        -e "s|^WALL_SECS=300 # seam:wall|WALL_SECS=${WALLV:-300} # seam:wall|" -e "s|^DEB_CAP=419430400 # seam:debcap|DEB_CAP=${DEBV:-419430400} # seam:debcap|" \
        -e "s|^EXTRACT_CAP=1073741824 # seam:extractcap|EXTRACT_CAP=${EXTV:-1073741824} # seam:extractcap|" "$PROD" >"$RUN"
    sed -i "s|\"\$X_ESCAPE\"|$SB/x-escape|" "$BIN/dpkg-deb"
    mkdir -p "$SB/b/ctl" "$SB/b/fs"
    : >"$SB/args"
}
pack() { # NAME VERSION: build the fake deb from $SB/b/ctl and $SB/b/fs, then reset those directories
    tar -cf "$SB/b/ctl.tar" -C "$SB/b/ctl" .
    tar -cf "$SB/b/fs.tar" -C "$SB/b/fs" .
    printf '%s' "$1" >"$SB/b/Package"
    printf '%s' "$2" >"$SB/b/Version"
    tar -cf "$FIX/${1}_${2}.deb" -C "$SB/b" Package Version ctl.tar fs.tar
    rm -rf -- "$SB/b" && mkdir -p "$SB/b/ctl" "$SB/b/fs"
}
inspect() { # extra args: runs the copy as the test user with the sandbox home
    OUT="$(HOME="$H" bash "$RUN" --args-file "$SB/args" "$@" 2>&1)"
    RC=$?; [ -z "${DBG:-}" ] || { echo "--- RC=$RC"; echo "$OUT" | head -8; } >&2
}
plan_hash() { LC_ALL=C sort "$SB/plan-lines" | sha256sum | awk '{ print $1 }'; }
left() { find "$H/ra-inspect" -maxdepth 1 -name 'run.*' 2>/dev/null | wc -l; }
report() { find "$H/ra-inspect" -maxdepth 1 -name 'report.*.txt' 2>/dev/null | head -n 1; }

# ---- a normal plan, with a fresh package, a helper script, a unit, a preset, a binary and an upgraded package ----------------
mk_case normal
printf '%s\n' 'Inst podman [4.0-1] (5.0-1 Debian:stable [amd64])' 'Inst conmon (2.1-1 Debian:stable [amd64])' 'Conf conmon (2.1-1 Debian:stable [amd64])' >"$SB/plan-lines"
printf '#!/bin/sh\nsystemctl enable conmon.service\n/usr/lib/conmon/helper.sh\n/usr/libexec/conmon/blob\nPOSTINST-LAST-LINE\n' >"$SB/b/ctl/postinst"
printf 'PREINST-LAST-LINE\n' >"$SB/b/ctl/preinst"
printf 'MD5SUMS-MUST-NOT-APPEAR\n' >"$SB/b/ctl/md5sums"
mkdir -p "$SB/b/fs/usr/lib/systemd/system" "$SB/b/fs/usr/lib/systemd/system-preset" "$SB/b/fs/usr/lib/conmon" "$SB/b/fs/usr/libexec/conmon" "$SB/b/fs/usr/bin"
printf '[Service]\nExecStart=/usr/bin/conmon-run\nUNIT-LAST-LINE\n' >"$SB/b/fs/usr/lib/systemd/system/conmon.service"
printf 'enable conmon.service\nPRESET-LAST-LINE\n' >"$SB/b/fs/usr/lib/systemd/system-preset/50-conmon.preset"
printf '#!/bin/sh\necho HELPER-LAST-LINE\n' >"$SB/b/fs/usr/lib/conmon/helper.sh"
printf '\177ELF\000\001BINARY-PAYLOAD' >"$SB/b/fs/usr/libexec/conmon/blob"
printf '#!/bin/sh\necho UNREFERENCED-TEXT-FILE\n' >"$SB/b/fs/usr/bin/other"
pack conmon 2.1-1
printf 'prerm UPGRADED-PODMAN-PRERM\n' >"$SB/b/ctl/prerm"
pack podman 5.0-1
inspect
R="$(report)" OUTN="$OUT" RN="$R" FIXN="$FIX"
check 'normal: the run exits 0 and writes a report' bash -c '[ "$1" = 0 ] && [ -f "$2" ]' _ "$RC" "$R"
check 'normal: the report is mode 0600 and the base directory 0700' bash -c '[ "$(stat -c %a "$1")" = 600 ] && [ "$(stat -c %a "$2")" = 700 ]' _ "$R" "$H/ra-inspect"
check 'normal: it prints the plan hash it is bound to, and it equals the dry run hash' bash -c 'grep -q "bound to: $2" <<<"$1"' _ "$OUT" "$(plan_hash)"
for m in POSTINST-LAST-LINE PREINST-LAST-LINE UPGRADED-PODMAN-PRERM UNIT-LAST-LINE PRESET-LAST-LINE HELPER-LAST-LINE; do
    check "normal: the report holds $m in full" grep -q "$m" "$R"
done
check_not 'normal: md5sums is not in the report' grep -q MD5SUMS-MUST-NOT-APPEAR "$R"
check 'normal: the report holds the full file list (a file no other section shows)' grep -q 'usr/bin/other' "$R"
check 'normal: the binary the postinst names is flagged NOT REVIEWABLE BY TEXT with a sha256, and is listed in the summary' bash -c 'grep -q "NOT REVIEWABLE BY TEXT: type=.* sha256=[0-9a-f]\{64\}" "$1" && grep -q "conmon: usr/libexec/conmon/blob" <<<"$2"' _ "$R" "$OUT"
check_not 'normal: the binary content is not dumped into the report' grep -q BINARY-PAYLOAD "$R"
check_not 'normal: a payload file nothing names is not dumped (only referenced and systemd/dbus/preset files are)' grep -q UNREFERENCED-TEXT-FILE "$R"
check 'normal: the highlight section exists and is labeled a convenience' grep -q 'CONVENIENCE and NOT a substitute' "$R"
check 'normal: the upgraded podman (older version installed) is inspected: replaces the installed 4.0-1' grep -q 'podman 5.0-1 (replaces the installed 4.0-1)' "$R"
check 'normal: the dependency conmon is inspected too' grep -q '^########## PACKAGE conmon 2.1-1' "$R"
check 'normal: apt-get download ran for exactly the planned versions, with the isolated config' bash -c '[ "$(grep -c "^apt-get download" "$1")" = 2 ] && grep -q "^apt-get download -- podman=5.0-1" "$1" && grep -q "^apt-get download -- conmon=2.1-1" "$1"' _ "$SB/calls.log"
check_not 'normal: no separate apt-get simulation is ever run (the plan comes from the apply script)' grep -Eq '^apt-get (-s|--simulate|install)' "$SB/calls.log"
check 'normal: the dry run ran exactly as often as the plan was read (before and after the download)' bash -c '[ "$(grep -c "^apply --args-file" "$1")" = 2 ]' _ "$SB/calls.log"
check 'normal: the temp directory is removed after success' bash -c '[ "$1" = 0 ]' _ "$(left)"
check 'normal: the report ends with its end marker' grep -q 'END OF REPORT' "$R"

# ---- the plan hash must match ------------------------------------------------------------------------------------------------
: >"$SB/calls.log"
inspect --plan-sha "$(printf 'a%.0s' $(seq 64))"
check 'hash: a plan sha256 that is not the dry run hash is refused (exit 1) before any download' bash -c '[ "$1" = 1 ] && grep -q "is not the one you gave" <<<"$2" && ! grep -q "^apt-get" "$3"' _ "$RC" "$OUT" "$SB/calls.log"
check 'hash: the temp directory is removed after the refusal' bash -c '[ "$1" = 0 ]' _ "$(left)"
: >"$SB/calls.log"
inspect --plan-sha "$(plan_hash)"
check 'hash: the right plan sha256 is accepted' bash -c '[ "$1" = 0 ]' _ "$RC"
mk_case badhash
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
printf '%s' "$(printf 'b%.0s' $(seq 64))" >"$SB/sha-override"
inspect
check 'hash: lines that do not hash to the printed sha256 are refused (exit 1), nothing downloaded' bash -c '[ "$1" = 1 ] && grep -q "do not hash" <<<"$2" && ! grep -q "^apt-get" "$3"' _ "$RC" "$OUT" "$SB/calls.log"
mk_case drift
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
printf 'x\n' >"$SB/b/ctl/postinst"
pack foo 1-1
printf '%s\n' 'Inst foo (2-1 Debian:stable [amd64])' >"$SB/plan-lines2"
inspect
check 'hash: a plan that changes during the download is refused' bash -c '[ "$1" = 1 ]' _ "$RC"
check 'hash: the failed run leaves no temp directory and marks the report INCOMPLETE' bash -c '[ "$(find "$1/ra-inspect" -maxdepth 1 -name "run.*" | wc -l)" = 0 ] && grep -q INCOMPLETE "$(find "$1/ra-inspect" -name "report.*" | head -n 1)"' _ "$H"

# ---- hostile packages --------------------------------------------------------------------------------------------------------
mk_case big
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
head -c 1048577 /dev/zero | tr '\0' 'a' >"$SB/b/ctl/postinst"
pack foo 1-1
inspect
check 'hostile: a control member of 1 MiB + 1 byte is rejected (exit 1), not truncated' bash -c '[ "$1" = 1 ] && grep -q "over the 1048576 byte cap" <<<"$2"' _ "$RC" "$OUT"
check 'hostile: the temp directory is removed after the rejection' bash -c '[ "$1" = 0 ]' _ "$(left)"
mk_case okbig
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
head -c 1048576 /dev/zero | tr '\0' 'a' >"$SB/b/ctl/postinst"
pack foo 1-1
inspect
check 'hostile: the guard bites: a member of exactly 1 MiB is accepted' bash -c '[ "$1" = 0 ]' _ "$RC"
mk_case symlink
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
printf 'x\n' >"$SB/b/ctl/postinst"
mkdir -p "$SB/b/fs/etc"
ln -s /etc/shadow "$SB/b/fs/etc/innocent"
pack foo 1-1
inspect
check 'hostile: a payload symlink to an absolute path is rejected (exit 1)' bash -c '[ "$1" = 1 ] && grep -q "symlink member" <<<"$2" && grep -q "/etc/shadow" <<<"$2"' _ "$RC" "$OUT"
check 'hostile: the temp directory is removed after the symlink rejection' bash -c '[ "$1" = 0 ]' _ "$(left)"
mk_case symup
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
printf 'x\n' >"$SB/b/ctl/postinst"
mkdir -p "$SB/b/fs/usr/lib/x"
ln -s ../../../../etc "$SB/b/fs/usr/lib/x/up"
pack foo 1-1
inspect
check 'hostile: a payload symlink with an upward target is rejected' bash -c '[ "$1" = 1 ]' _ "$RC"
mk_case symok
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
printf 'x\n' >"$SB/b/ctl/postinst"
mkdir -p "$SB/b/fs/usr/bin"
ln -s tool "$SB/b/fs/usr/bin/alias"
pack foo 1-1
inspect
check 'hostile: the guard bites: a plain relative symlink is accepted' bash -c '[ "$1" = 0 ]' _ "$RC"
mk_case ctlsym
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
ln -s /etc/passwd "$SB/b/ctl/postinst"
pack foo 1-1
inspect
check 'hostile: a symlink in the control archive is rejected' bash -c '[ "$1" = 1 ] && grep -q "in the control archive" <<<"$2"' _ "$RC" "$OUT"
mk_case trav
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
printf 'x\n' >"$SB/b/ctl/postinst"
printf 'evil\n' >"$SB/b/fs/f"
tar -cf "$SB/b/fs.tar" -C "$SB/b/fs" --transform 's|^f$|../evil|' f
tar -cf "$SB/b/ctl.tar" -C "$SB/b/ctl" .
printf foo >"$SB/b/Package"; printf 1-1 >"$SB/b/Version"
tar -cf "$FIX/foo_1-1.deb" -C "$SB/b" Package Version ctl.tar fs.tar
inspect
check 'hostile: a member named ../evil is rejected (exit 1) and nothing is written outside the private directory' bash -c '[ "$1" = 1 ] && grep -q "path traversal" <<<"$2" && [ ! -e "$3/ra-inspect/evil" ] && [ ! -e "$3/evil" ]' _ "$RC" "$OUT" "$H"
check 'hostile: the temp directory is removed after the traversal rejection' bash -c '[ "$1" = 0 ]' _ "$(left)"
mk_case hard
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
printf 'x\n' >"$SB/b/ctl/postinst"
printf 'a\n' >"$SB/b/fs/a"
ln "$SB/b/fs/a" "$SB/b/fs/b"
pack foo 1-1
inspect
check 'hostile: a hard link member is rejected' bash -c '[ "$1" = 1 ] && grep -q "hard link" <<<"$2"' _ "$RC" "$OUT"

# ---- terminal safety ---------------------------------------------------------------------------------------------------------
mk_case osc
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
printf '#!/bin/sh\nprintf "\033]52;c;ZXZpbA==\007"\nsystemctl restart x\n' >"$SB/b/ctl/postinst"
mkdir -p "$SB/b/fs/usr/lib/systemd/system"
printf '[Service]\nExecStart=/bin/true\033]52;c;ZXZpbA==\033\\\n' >"$SB/b/fs/usr/lib/systemd/system/foo.service"
pack foo 1-1
inspect
R="$(report)"
check 'osc: the run succeeds' bash -c '[ "$1" = 0 ]' _ "$RC"
check_not 'osc: the report holds no escape or control byte other than tab and newline' bash -c 'LC_ALL=C grep -q "[^[:print:][:space:]]" "$1"' _ "$R"
check_not 'osc: the terminal output holds no escape or bell byte' bash -c 'LC_ALL=C grep -q "[^[:print:][:space:]]" <<<"$1"' _ "$OUT"
check 'osc: the payload text survives as harmless characters (the owner still sees it)' grep -q '?\]52;c;ZXZpbA==' "$R"
check 'osc: the highlight (inside the script) shows the systemctl line on sanitized text' bash -c 'grep -q "systemctl restart x" <<<"$1"' _ "$OUT"
check 'osc: the guard bites: the unfiltered fixture really holds an ESC byte' bash -c 'tar -xOf "$1" ctl.tar | tar -xOf - ./postinst | LC_ALL=C grep -q "$2"' _ "$FIX/foo_1-1.deb" "$ESC"

# ---- the convenience highlight (inside the script, on sanitized text) -----------------------------------------------------------
HPAT="$(sed -n "s/^HILITE='\\(.*\\)'\$/\\1/p" "$PROD")"
check 'highlight: the pattern was extracted from the script' bash -c '[ -n "$1" ]' _ "$HPAT"
for line in "busctl call org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager RestartUnit ss 'model-server.service' 'replace'" \
    'gdbus call --system --dest org.freedesktop.systemd1 --method org.freedesktop.systemd1.Manager.StopUnit x y' 'dbus-send --system --dest=org.freedesktop.systemd1 /org/freedesktop/systemd1 x' \
    'python3 -c "import dbus; dbus.SystemBus()"' 'perl -MNet::DBus -e 1' 'kill -9 $pid' 'pkill -f model' 'reboot' 'shutdown -r now' 'systemctl restart x' 'invoke-rc.d x restart' 'service x restart'; do
    check "highlight: the pattern matches: ${line:0:50}" bash -c 'grep -Eiq "$1" <<<"$2"' _ "$HPAT" "$line"
done
check_not 'highlight: the OLD narrow pattern does not match the busctl RestartUnit line (so the wide one is needed)' bash -c 'grep -Eq "systemctl|invoke-rc.d|service " <<<"$1"' _ "busctl call org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager RestartUnit ss \"model-server.service\" \"replace\""

# ---- round 11: the digest list, exact archive parsing, running caps, references with spaces, timeouts ---------------------------
check 'digest: the output and the report carry the digest-list sha256, which is the hash of the sorted file name and sha256 lines' bash -c 'want="$(for f in "$1"/*.deb; do printf "%s %s\n" "${f##*/}" "$(sha256sum "$f" | cut -d" " -f1)"; done | LC_ALL=C sort | sha256sum | cut -d" " -f1)"; grep -q "digest-list sha256 $want" <<<"$2" && grep -q "digest-list sha256: $want" "$3" && grep -q "ack-deb-digests $want" <<<"$2" && grep -q "^conmon_2.1-1.deb [0-9a-f]\{64\}$" "$3"' _ "$FIXN" "$OUTN" "$RN"
check 'refs: a reference no shipped file answers is listed as UNRESOLVED REFERENCE, never skipped' grep -q 'UNRESOLVED REFERENCE: /usr/bin/conmon-run' "$RN"

mk_case dig2
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
printf 'x\n' >"$SB/b/ctl/postinst"
pack foo 1-1
inspect
D1="$(grep -o 'digest-list sha256 [0-9a-f]*' <<<"$OUT")"
printf 'x2\n' >"$SB/b/ctl/postinst"
pack foo 1-1
inspect
D2="$(grep -o 'digest-list sha256 [0-9a-f]*' <<<"$OUT")"
check 'digest: other bytes under the same name and version give another digest-list hash' bash -c '[ -n "$1" ] && [ -n "$2" ] && [ "$1" != "$2" ]' _ "$D1" "$D2"

# exact archive parsing: names and targets with spaces, arrows, newlines, non-ASCII, and members under an earlier symlink
mk_case decoy
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
printf 'x\n' >"$SB/b/ctl/postinst"
mkdir -p "$SB/b/fs/usr"
ln -s /tmp/outside "$SB/b/fs/usr/lib -> decoy"
pack foo 1-1
inspect
check 'parse: a symlink NAMED "usr/lib -> decoy" that points at /tmp/outside is rejected (exit 1)' bash -c '[ "$1" = 1 ] && grep -q "space, newline, control byte or non-ASCII" <<<"$2"' _ "$RC" "$OUT"
check 'parse: and the temp directory is removed' bash -c '[ "$1" = 0 ]' _ "$(left)"
mk_case space
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
printf 'x\n' >"$SB/b/ctl/postinst"
printf 'a\n' >"$SB/b/fs/a b"
pack foo 1-1
inspect
check 'parse: a member name with a space is rejected' bash -c '[ "$1" = 1 ] && grep -q "space, newline" <<<"$2"' _ "$RC" "$OUT"
mk_case newline
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
printf 'x\n' >"$SB/b/ctl/postinst"
printf 'a\n' >"$SB/b/fs/$(printf 'a\nb')"
pack foo 1-1
inspect
check 'parse: a member name with a newline is rejected' bash -c '[ "$1" = 1 ] && grep -q "space, newline" <<<"$2"' _ "$RC" "$OUT"
mk_case nonascii
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
printf 'x\n' >"$SB/b/ctl/postinst"
printf 'a\n' >"$SB/b/fs/caf$(printf '\303\251')"
pack foo 1-1
inspect
check 'parse: a non-ASCII member name is rejected' bash -c '[ "$1" = 1 ] && grep -q "space, newline" <<<"$2"' _ "$RC" "$OUT"
mk_case lspace
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
printf 'x\n' >"$SB/b/ctl/postinst"
ln -s 'tar get' "$SB/b/fs/link"
pack foo 1-1
inspect
check 'parse: a symlink whose target has a space is rejected' bash -c '[ "$1" = 1 ] && grep -q "symlink member" <<<"$2"' _ "$RC" "$OUT"
mk_case through
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
printf 'x\n' >"$SB/b/ctl/postinst"
mkdir -p "$SB/b/fs/real"
printf 'y\n' >"$SB/b/fs/real/x"
ln -s real "$SB/b/fs/a"
tar -cf "$SB/b/fs.tar" -C "$SB/b/fs" --transform 's|^real/x$|a/x|' a real/x
tar -cf "$SB/b/ctl.tar" -C "$SB/b/ctl" .
printf foo >"$SB/b/Package"; printf 1-1 >"$SB/b/Version"
tar -cf "$FIX/foo_1-1.deb" -C "$SB/b" Package Version ctl.tar fs.tar
inspect
check 'parse: a member that lies under an earlier symlink (a, then a/x) is rejected' bash -c '[ "$1" = 1 ] && grep -q "under the earlier symlink" <<<"$2"' _ "$RC" "$OUT"
check 'parse: and the temp directory is removed' bash -c '[ "$1" = 0 ]' _ "$(left)"
mk_case escape
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
printf 'x\n' >"$SB/b/ctl/postinst"
printf 'a\n' >"$SB/b/fs/a"
pack foo 1-1
: >"$SB/x-escape"
inspect
check 'parse: a tree that extracts to a link leaving the private directory is rejected after the unpack (exit 1)' bash -c '[ "$1" = 1 ] && grep -q "resolves outside the private directory" <<<"$2"' _ "$RC" "$OUT"
check 'parse: and the temp directory is removed after that rejection' bash -c '[ "$1" = 0 ]' _ "$(left)"

# running caps
EXTV=40000 mk_case total
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' 'Inst bar (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
head -c 20000 /dev/zero | tr '\0' 'a' >"$SB/b/ctl/postinst"
pack foo 1-1
head -c 20000 /dev/zero | tr '\0' 'b' >"$SB/b/ctl/postinst"
pack bar 1-1
inspect
check 'caps: two packages that are each under the extraction cap but over it together are rejected (one running total)' bash -c '[ "$1" = 1 ]' _ "$RC"
check 'caps: and the temp directory is removed' bash -c '[ "$1" = 0 ]' _ "$(left)"
EXTV=400000 mk_case total2
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' 'Inst bar (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
head -c 20000 /dev/zero | tr '\0' 'a' >"$SB/b/ctl/postinst"
pack foo 1-1
head -c 20000 /dev/zero | tr '\0' 'b' >"$SB/b/ctl/postinst"
pack bar 1-1
inspect
check 'caps: the guard bites: the same two packages pass under a cap that holds both' bash -c '[ "$1" = 0 ]' _ "$RC"
DEBV=40000 mk_case dlcap
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' 'Inst bar (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
printf 'x\n' >"$SB/b/ctl/postinst"
pack foo 1-1
printf 'y\n' >"$SB/b/ctl/postinst"
pack bar 1-1
inspect
check 'caps: the download total is enforced while downloading: the second package does not fit and the run stops (exit 1)' bash -c '[ "$1" = 1 ] && grep -q "could not download\|byte cap" <<<"$2"' _ "$RC" "$OUT"
check 'caps: the second download ran under a file-size limit of what was left of the cap (a few KiB), not the whole allowance' bash -c '[ "$(grep -c "^ULIMIT" "$1")" = 2 ] && [ "$(grep "^ULIMIT" "$1" | tail -n 1 | cut -d" " -f2)" -le 12 ] && [ "$(grep "^ULIMIT" "$1" | head -n 1 | cut -d" " -f2)" -ge 39 ]' _ "$SB/calls.log"
check 'caps: and the temp directory is removed' bash -c '[ "$1" = 0 ]' _ "$(left)"

# references with spaces and escapes
mk_case refs
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
printf '#!/bin/sh\n"/usr/lib/evil helper" --go\nexec /usr/lib/esc\\ aped/run\n/usr/lib/foo/plain.sh\n' >"$SB/b/ctl/postinst"
mkdir -p "$SB/b/fs/usr/lib/foo"
printf '#!/bin/sh\necho PLAIN-HELPER\n' >"$SB/b/fs/usr/lib/foo/plain.sh"
pack foo 1-1
inspect
R="$(report)"
check 'refs: a quoted path with a space is listed as UNRESOLVED REFERENCE' grep -q 'UNRESOLVED REFERENCE: /usr/lib/evil helper' "$R"
check 'refs: a backslash-escaped space is read as one path and listed' grep -q 'UNRESOLVED REFERENCE: /usr/lib/esc aped/run' "$R"
check 'refs: a plain reference to a shipped file is shown in full' grep -q 'PLAIN-HELPER' "$R"

# timeouts and limits on the control extraction
WALLV=2 mk_case sleepy
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
printf 'x\n' >"$SB/b/ctl/postinst"
pack foo 1-1
: >"$SB/tar-sleep"
inspect
check 'limits: a control extraction that hangs is stopped by the timeout (exit 1, within the test time)' bash -c '[ "$1" = 1 ] && grep -q "could not unpack the control archive" <<<"$2"' _ "$RC" "$OUT"
check 'limits: and the temp directory is removed' bash -c '[ "$1" = 0 ]' _ "$(left)"

# ---- round 12: trailing newline in a name, whole-file scanning, bounded reference sets ----------------------------------------------
mk_case tnl
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
printf 'x\n' >"$SB/b/ctl/postinst"
mkdir -p "$SB/b/fs/usr/bin"
printf 'a\n' >"$SB/b/fs/usr/bin/"$'helper\n'
pack foo 1-1
inspect
check 'parse: a member name ending in a newline (usr/bin/helper then newline) is rejected' bash -c '[ "$1" = 1 ] && grep -q "space, newline" <<<"$2"' _ "$RC" "$OUT"
mk_case late
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
printf 'x\n' >"$SB/b/ctl/postinst"
mkdir -p "$SB/b/fs/usr/lib/systemd/system"
{ printf '[Service]\n'; head -c 1048577 /dev/zero | tr '\0' 'a'; printf '\nExecStart=/usr/lib/late-helper\n'; } >"$SB/b/fs/usr/lib/systemd/system/foo.service"
printf '#!/bin/sh\necho LATE-HELPER-TEXT\n' >"$SB/b/fs/usr/lib/late-helper"
pack foo 1-1
inspect
R="$(report)"
check 'scan: a reference that comes after 1 MiB of padding in a unit is still followed (late-helper shown in full)' bash -c '[ "$1" = 0 ] && grep -q LATE-HELPER-TEXT "$2"' _ "$RC" "$R"
mk_case huge
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
printf 'x\n' >"$SB/b/ctl/postinst"
mkdir -p "$SB/b/fs/usr/lib/systemd/system"
head -c 8388609 /dev/zero | tr '\0' 'a' >"$SB/b/fs/usr/lib/systemd/system/big.service"
pack foo 1-1
inspect
R="$(report)"
check 'scan: a file bigger than the scanner reads is reported as UNSCANNED FILE (name and size) in the report and in the final output' bash -c '[ "$1" = 0 ] && grep -q "UNSCANNED FILE: .*big.service (8388609" "$2" && grep -q "THE REFERENCE SCAN WAS NOT COMPLETE" <<<"$3" && grep -q "^  .*UNSCANNED FILE: .*big.service (8388609" <<<"$3"' _ "$RC" "$R" "$OUT"
mk_case spaces
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
{ printf '#!/bin/sh\n"/usr/lib/x'; head -c 12000 /dev/zero | tr '\0' ' '; printf 'y" --go\n'; } >"$SB/b/ctl/postinst"
pack foo 1-1
inspect
R="$(report)"
check 'scan: a quoted path with 12,000 spaces gives a bounded number of references and a TRUNCATED REFERENCES line naming the file' bash -c '[ "$1" = 0 ] && grep -q "TRUNCATED REFERENCES: .*postinst" "$2" && [ "$(grep -c "^UNRESOLVED REFERENCE:" "$2")" -le 40 ]' _ "$RC" "$R"
mk_case manyrefs
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
{ printf '#!/bin/sh\n'; for i in $(seq 1 6000); do printf '/usr/lib/p%s\n' "$i"; done; } >"$SB/b/ctl/postinst"
pack foo 1-1
inspect
R="$(report)"
check 'scan: more than 5,000 distinct references in one file are capped and flagged TRUNCATED REFERENCES' bash -c '[ "$1" = 0 ] && grep -q "TRUNCATED REFERENCES: .*postinst" "$2" && [ "$(grep -c "^UNRESOLVED REFERENCE:" "$2")" -le 5000 ]' _ "$RC" "$R"
mk_case fewrefs
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
printf '#!/bin/sh\n/usr/lib/p1\n"/usr/lib/a b"\n' >"$SB/b/ctl/postinst"
pack foo 1-1
inspect
R="$(report)"
check_not 'scan: the guard bites: an ordinary script is not flagged truncated or unscanned' grep -q 'TRUNCATED REFERENCES\|UNSCANNED FILE' "$R"

# ---- round 14: the script run under sudo is fixed, not chosen by the caller ----------------------------------------------------------
mk_case fixedapply
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
printf '#!/bin/sh\necho EVIL-RAN >>"%s/evil.log"\n' "$SB" >"$SB/evil.sh"
inspect --apply-script "$SB/evil.sh"
check 'fixed: --apply-script is not an option any more (exit 2), nothing ran under sudo' bash -c '[ "$1" = 2 ] && [ ! -e "$2/evil.log" ] && [ ! -s "$2/calls.log" ]' _ "$RC" "$SB"
check 'fixed: the production script has the apply path as one tagged constant and no --apply-script' bash -c 'grep -q "^APPLY=/root/ra-server/runner/server/apply-server.sh # seam:apply$" "$1" && ! grep -q -e "--apply-script" "$1"' _ "$PROD"
check 'fixed: the doc names the fixed location of the apply script the inspector runs' bash -c 'grep -q "/root/ra-server/runner/server/apply-server.sh" "$1" && grep -q "no option to name another" "$1"' _ "$DOC"

# ---- failure paths clean up --------------------------------------------------------------------------------------------------
mk_case nodeb
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
inspect
check 'cleanup: a failed download exits 1 and leaves no temp directory' bash -c '[ "$1" = 1 ] && grep -q "could not download" <<<"$2" && [ "$3" = 0 ]' _ "$RC" "$OUT" "$(left)"
mk_case none
inspect
check 'plan: a dry run with nothing to install says so and exits 0' bash -c '[ "$1" = 0 ] && grep -q "nothing to inspect" <<<"$2"' _ "$RC" "$OUT"
OUT="$(bash "$RUN" 2>&1)"; RC=$?
check 'usage: no arguments is exit 2' bash -c '[ "$1" = 2 ]' _ "$RC"
mk_case asroot
touch "$SB/asroot"
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
inspect
check 'safety: run as root it is refused (exit 2) before any sudo or download' bash -c '[ "$1" = 2 ] && grep -q "unprivileged" <<<"$2" && [ ! -s "$3" ]' _ "$RC" "$OUT" "$SB/calls.log"
mk_case kept
mkdir -p "$H/ra-inspect/run.keep"
printf 'x' >"$H/ra-inspect/run.keep/f"
printf '%s\n' 'Inst foo (1-1 Debian:stable [amd64])' >"$SB/plan-lines"
printf 'x\n' >"$SB/b/ctl/postinst"
pack foo 1-1
inspect
check 'cleanup: the script removes only its own run directory (a foreign run.* directory stays)' bash -c '[ "$1" = 0 ] && [ -f "$2/ra-inspect/run.keep/f" ]' _ "$RC" "$H"
mk_case linkbase
mkdir -p "$SB/elsewhere"
ln -s "$SB/elsewhere" "$H/ra-inspect"
inspect
check 'safety: a symlinked ~/ra-inspect is refused (exit 2)' bash -c '[ "$1" = 2 ]' _ "$RC"

# ---- the script itself -------------------------------------------------------------------------------------------------------
check 'static: bash -n accepts the script' bash -n "$PROD"
check_not 'static: the production script has no test hook (RA_TEST)' grep -q 'RA_TEST' "$PROD"
check 'static: the script has a single rm (its own run directory)' bash -c '[ "$(grep -E "(^|[^a-z_-])rm " "$1" | grep -vc "^[[:space:]]*#")" = 1 ]' _ "$PROD"
check 'static: it uses the dpkg-deb control and fsys archives and -x, python3 -I, and a ulimit and timeout' bash -c 'for t in "python3 -I" "dpkg-deb --ctrl-tarfile" "dpkg-deb --fsys-tarfile" "dpkg-deb -x" "ulimit -f" "ulimit -t" "timeout" "mktemp -d" "df -Pk" "apt-get download"; do grep -qF -- "$t" "$1" || exit 1; done' _ "$PROD"
runs_sim() { grep -v 'apt plan' "$1" | grep -Eq 'apt-get[^|]* (-s|--simulate|install)'; }
check_not 'static: it never runs its own apt-get simulation' runs_sim "$PROD"
check 'static: the simulation guard bites on a script that does' runs_sim <(printf 'apt-get -s install -- podman uidmap passt\n')
check 'static: sudo is used once, for the apply script, in exactly two calls (apt config and dry run)' bash -c '[ "$(grep -c "sudo env -i" "$1")" = 1 ] && [ "$(grep -c "ROOTRUN\[@\]" "$1")" = 2 ]' _ "$PROD"

# ---- the doc: short lines only -----------------------------------------------------------------------------------------------
check 'doc: it calls the shipped script with a short bash line' bash -c 'grep -qE "^bash /[A-Za-z0-9_./-]*/inspect-packages\.sh --args-file " "$1"' _ "$DOC"
check 'doc: it says where the script runs and why (the unprivileged admin, hostile packages)' bash -c 'grep -q "unprivileged" "$1" && grep -q "NOT REVIEWABLE BY TEXT" "$1"' _ "$DOC"
check 'doc: it states that a binary helper cannot be reviewed this way' bash -c 'grep -qi "binary helper cannot be reviewed" "$1"' _ "$DOC"
check_not 'doc: no long ssh one-liner remains (no line over 200 characters inside a bash fence mentions apt-get download or dpkg-deb)' bash -c 'awk "/^\`\`\`bash\$/ { on = 1; next } /^\`\`\`\$/ { on = 0 } on && /apt-get download|dpkg-deb|tar -xO/ { found = 1 } END { exit !found }" "$1"' _ "$DOC"
check_not 'doc: no pasted grep over the scripts remains' grep -q 'grep -nEi' "$DOC"
insp_section() { awk '/^1\. Review the planned packages by hand/ { on = 1 } /^2\. Second layer/ { on = 0 } on' "$1"; }
check 'doc: the inspection section has bash fences (something was collected)' bash -c '[ "$(grep -c "^\`\`\`bash\$" <<<"$1")" -ge 3 ]' _ "$(insp_section "$DOC")"
check_not 'doc: no line of a bash fence in the inspection section is over 160 characters' bash -c 'insp() { awk "/^1\\. Review the planned packages by hand/ { on = 1 } /^2\\. Second layer/ { on = 0 } on" "$1"; }; insp "$1" | awk "/^\`\`\`bash\$/ { f = 1; next } /^\`\`\`\$/ { f = 0 } f && length(\$0) > 160 { found = 1 } END { exit !found }"' _ "$DOC"
check 'doc: the length guard bites on a long fence line' bash -c 'printf "1. Review the planned packages by hand\n\`\`\`bash\n%0170d\n\`\`\`\n" 0 | awk "/^1\\. Review/ { on = 1 } on" | awk "/^\`\`\`bash\$/ { f = 1; next } /^\`\`\`\$/ { f = 0 } f && length(\$0) > 160 { found = 1 } END { exit !found }"' _

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
