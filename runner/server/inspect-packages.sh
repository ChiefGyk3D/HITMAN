#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# inspect-packages.sh: write ONE report the owner reads in full before applying the package plan.
#
# usage: bash inspect-packages.sh --args-file FILE [--plan-sha SHA]
#
# Run it on the server as the UNPRIVILEGED admin (never root): the packages are untrusted input, so the downloading and
# the unpacking happen without privilege, in a private directory, with size, CPU and time limits. Only two commands use sudo, and
# both are the root-owned copy of apply-server.sh: --print-apt-config (the isolated apt configuration the apply uses) and
# the dry run (the plan the apply would install). The plan is read from that dry run's own output, never from a second
# simulation: this script inspects exactly the packages and versions named there, with their dependencies and upgrades.
#
# The report (kept in ~/ra-inspect, mode 0600) holds, for each package: every control-directory file except md5sums in full, the
# full file list, the full text of every systemd, dbus, init and preset file, and every payload file that a script or unit names
# by absolute path. Binaries cannot be reviewed as text: they are listed with their type and sha256 and flagged NOT REVIEWABLE BY
# TEXT; the owner accepts or rejects them by hand. It also prints the sha256 of the list of downloaded .deb files (the digest list); the apply
# downloads the plan again and refuses unless its files hash to that list (--ack-deb-digests). A convenience highlight comes last and is NOT a substitute for reading it all.
# Everything shown or written passes through a filter that replaces every byte except tab, newline and printable ASCII with '?',
# so a hostile package cannot send escape sequences (OSC 52 and the like) to the owner's terminal.
# Exit codes: 0 report written; 1 refused or failed (the temp dir is removed, the report says INCOMPLETE); 2 usage.
set -Eeuo pipefail
PATH=/usr/sbin:/usr/bin:/sbin:/bin # seam:path
umask 077
MEMBER_CAP=1048576 # seam:membercap bytes: the largest control member or review file; a bigger one is rejected, never truncated
PAYLOAD_MEMBER_CAP=268435456 # seam:payloadcap bytes: the largest member of a package payload
DEB_CAP=419430400 # seam:debcap bytes: all downloaded .deb files together
EXTRACT_CAP=1073741824 # seam:extractcap bytes: all extracted members of all packages together
CPU_SECS=120 # seam:cpu seconds of CPU for any one download or unpack step
WALL_SECS=300 # seam:wall seconds of wall time for any one download or unpack step
HILITE='systemctl|invoke-rc\.d|service |busctl|gdbus|dbus|systemd1|RestartUnit|StopUnit|org\.freedesktop|kill|reboot|shutdown|python|perl'

san() { LC_ALL=C tr -c '\11\12\40-\176' '?'; }
say() { printf '%s\n' "$*" | san; }
die() { say "ERROR: $1" >&2; exit "${2:-1}"; }
rep() { san >>"$REPORT"; }
sec() { printf '\n===== %s =====\n' "$1" | rep; }

WORKD="" BASE="" REPORT=""
cleanup() {
    local rc=$?
    trap - EXIT
    if [ "$rc" -ne 0 ] && [ -n "$REPORT" ] && [ -f "$REPORT" ]; then printf '\nINCOMPLETE: this run failed (exit %s); do not rely on this report.\n' "$rc" >>"$REPORT"; fi
    if [ -n "$WORKD" ] && [ -n "$BASE" ] && [[ $WORKD == "$BASE"/run.* ]] && [ -d "$WORKD" ] && [ ! -L "$WORKD" ]; then
        chmod -R u+rwX -- "$WORKD" 2>/dev/null || true
        rm -rf --one-file-system -- "$WORKD" # the one rm: this run's own private directory, by its exact path
    fi
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

# The script run under sudo is this fixed, root-owned file, never one the caller names (there is no option for it).
APPLY=/root/ra-server/runner/server/apply-server.sh # seam:apply
ARGS="" WANT_SHA=""
while [ $# -gt 0 ]; do
    case "$1" in
    --args-file | --plan-sha) [ $# -ge 2 ] || die "missing value for $1" 2
        case "$1" in --args-file) ARGS="$2" ;; --plan-sha) WANT_SHA="$2" ;; esac
        shift 2 ;;
    *) die "usage: bash inspect-packages.sh --args-file FILE [--plan-sha SHA]" 2 ;;
    esac
done
[ -n "$ARGS" ] || die "usage: bash inspect-packages.sh --args-file FILE [--plan-sha SHA]" 2
[ -z "$WANT_SHA" ] || [[ $WANT_SHA =~ ^[0-9a-f]{64}$ ]] || die "--plan-sha takes the 64 hex digits the dry run printed" 2
[ "$(id -u)" -ne 0 ] || die "run this as the unprivileged admin, not as root: the packages are untrusted input" 2
for t in sudo apt-get dpkg-deb tar df timeout sha256sum find awk stat mktemp; do command -v "$t" >/dev/null 2>&1 || die "$t is needed and was not found" 2; done

[ -n "${HOME:-}" ] && [ -d "$HOME" ] || die "no home directory" 2
BASE="$HOME/ra-inspect"
if [ -e "$BASE" ] || [ -L "$BASE" ]; then
    [ -d "$BASE" ] && [ ! -L "$BASE" ] && [ "$(stat -c %u -- "$BASE")" = "$(id -u)" ] || die "$BASE exists and is not a real directory of yours; refusing" 2
else
    mkdir -m 0700 -- "$BASE"
fi
chmod 0700 -- "$BASE"
avail="$(df -Pk -- "$BASE" | awk 'NR == 2 { print $4 }')"
[[ $avail =~ ^[0-9]+$ ]] || die "cannot read the free space of $BASE" 1
need=$(((DEB_CAP + 2 * EXTRACT_CAP) / 1024))
[ "$avail" -ge "$need" ] || die "not enough free space in $BASE ($avail KiB free, $need KiB needed for the worst case); nothing was downloaded" 1
WORKD="$(mktemp -d "$BASE/run.XXXXXX")"
REPORT="$BASE/report.$(date +%Y%m%d-%H%M%S).$$.txt"
: >"$REPORT"
chmod 0600 -- "$REPORT"
FLIM_KB=$((EXTRACT_CAP / 1024 + 1))
limited() { # CMD...: one download or unpack step with file-size (FLIM_KB), CPU and wall-time limits
    ( ulimit -f "$FLIM_KB"; ulimit -t "$CPU_SECS"; exec timeout "$WALL_SECS" "$@" )
}
need_space() { # BYTES: free space for BYTES of extracted files plus the archive that holds them, with a margin; checked before every step
    local av
    av="$(df -Pk -- "$BASE" | awk 'NR == 2 { print $4 }')"
    [[ $av =~ ^[0-9]+$ ]] || die "cannot read the free space of $BASE"
    [ "$av" -ge $((($1 * 2) / 1024 + 65536)) ] || die "not enough free space in $BASE ($av KiB free) for the next step; stopped, nothing more was written"
}

# The archive validator and the reference scanner run under python3 -I (isolated: no environment, no current directory on the path).
# They never extract anything: they read headers and text only.
VALIDATOR="$(
    cat <<'PY'
import re, sys, tarfile
kind, path, mcap, pcap = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
OK = re.compile(r"[\x21-\x7e]+")
def rej(m):
    print("REJECT " + m)
    sys.exit(0)
total = 0
links = []
out = []
try:
    tf = tarfile.open(path, "r:")
    for m in tf:
        n = m.name
        if not OK.fullmatch(n):
            rej("a member name has a space, newline, control byte or non-ASCII character: " + ascii(n))
        if n.startswith("/"):
            rej("absolute member name: " + n)
        parts = n.split("/")
        if ".." in parts:
            rej("path traversal member: " + n)
        p = "/".join(x for x in parts if x not in ("", "."))
        for l in links:
            if p == l or p.startswith(l + "/"):
                rej("member " + n + " lies at or under the earlier symlink " + l)
        if m.isdir():
            out.append("d 0 " + n)
        elif m.isreg():
            lim = mcap if kind == "ctl" else pcap
            if m.size > lim:
                rej("member " + n + " is " + str(m.size) + " bytes, over the " + str(lim) + " byte cap")
            total += m.size
            out.append("f " + str(m.size) + " " + n)
        elif m.issym() and kind == "fs":
            t = m.linkname
            if not OK.fullmatch(t) or t.startswith("/") or ".." in t.split("/"):
                rej("symlink member " + n + " points at " + ascii(t) + " (absolute, upward and odd targets are rejected)")
            links.append(p)
            out.append("l 0 " + n + " -> " + t)
        elif kind == "ctl":
            rej("member of a kind other than file or directory in the control archive: " + n)
        else:
            rej("member " + n + " is a hard link, device or fifo, which a package here may not ship")
except Exception as e:
    rej("unreadable archive: " + ascii(str(e)))
print("\n".join("OK " + x for x in out))
print("TOTAL " + str(total))
PY
)"
SCANNER="$(
    cat <<'PY'
import os, re, sys
ctl, fs, review = sys.argv[1:4]
R = r"(?:usr|lib|lib32|lib64|bin|sbin|etc|opt|var|run|srv)"
tok = re.compile(r"(?<![A-Za-z0-9_.~-])/" + R + r"(?:/(?:\\ |[^\s\"'`;|&<>()$\\])+)*")
quo = re.compile(r"\"([^\"\n]*)\"|'([^'\n]*)'")
inner = re.compile(r"/" + R + r"(?:/[^\"'`;|&<>()$\n]*)?")
CAP = 8388608
MAXREF = 5000
MAXSP = 32
warn = []
texts = []
def rd(p, name):
    try:
        size = os.path.getsize(p)
        with open(p, "rb") as f:
            data = f.read(CAP)
    except OSError:
        return
    if size > CAP:
        warn.append("S " + str(size) + " " + name)
    texts.append((name, data.decode("utf-8", "replace")))
for r, d, fl in os.walk(ctl):
    for n in fl:
        if n != "md5sums":
            rd(os.path.join(r, n), "control/" + n)
shown = set()
try:
    with open(review, "r", errors="replace") as f:
        lines = f.read().splitlines()
except OSError:
    lines = []
for line in lines:
    if line:
        shown.add("/" + line)
        if os.path.isfile(os.path.join(fs, line)) and not os.path.islink(os.path.join(fs, line)):
            rd(os.path.join(fs, line), line)
c = set(shown)
for name, t in texts:
    fc = set()
    cut = [False]
    def add(v):
        if len(fc) >= MAXREF:
            cut[0] = True
        else:
            fc.add(v)
    for m in tok.finditer(t):
        add(m.group(0).replace("\\ ", " "))
    for q in quo.finditer(t):
        s = q.group(1) or q.group(2) or ""
        for m in inner.finditer(s):
            v = m.group(0).strip()
            add(v)
            sp = 0
            for i, ch in enumerate(v):
                if ch == " ":
                    sp += 1
                    if sp > MAXSP:
                        cut[0] = True
                        break
                    add(v[:i])
    c |= fc
    if cut[0]:
        warn.append("T 0 " + name)
for w in warn:
    print(w)
root = os.path.realpath(fs)
for v in sorted(c):
    rel = os.path.normpath(v.lstrip("/"))
    p = os.path.join(fs, rel)
    if rel.startswith("..") or not os.path.realpath(os.path.dirname(p)).startswith(root):
        print("U " + v)
    elif os.path.islink(p):
        print("L " + rel)
    elif os.path.isfile(p):
        print("F " + rel)
    elif os.path.isdir(p):
        print("D " + rel)
    else:
        print("U " + v)
PY
)"
val_check() { # KIND TARFILE: sets VLIST (the file list lines) and VTOTAL; dies on a rejected archive
    local out
    out="$(limited python3 -I -c "$VALIDATOR" "$1" "$2" "$MEMBER_CAP" "$PAYLOAD_MEMBER_CAP")" || die "could not validate the archive $2"
    if grep -q '^REJECT ' <<<"$out"; then die "package rejected: $(grep -m1 '^REJECT ' <<<"$out" | sed 's/^REJECT //')"; fi
    VTOTAL="$(sed -n 's/^TOTAL \([0-9]\{1,\}\)$/\1/p' <<<"$out")"
    [[ $VTOTAL =~ ^[0-9]+$ ]] || die "the validator gave no total"
    VLIST="$(sed -n 's/^OK //p' <<<"$out")"
}
inside_check() { # DIR: after extraction, every path stays under DIR and nothing but files, directories and links exists
    local d="$1" top r
    top="$(realpath -e -- "$d")"
    [ -z "$(find "$d" -mindepth 1 ! -type f ! -type d ! -type l -print -quit)" ] || die "the unpacked tree holds a device or fifo; rejected"
    while IFS= read -r -d '' r; do
        case "$r" in "$top" | "$top"/*) ;; *) die "an unpacked path resolves outside the private directory; rejected" ;; esac
    done < <(find "$d" -mindepth 1 -print0 | xargs -0 -r realpath -m -z --)
}

# ---- the plan: from the apply script's own dry run ---------------------------------------------------------------
ROOTRUN=(sudo env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin /bin/bash -p "$APPLY")
"${ROOTRUN[@]}" --print-apt-config >"$WORKD/apt.conf" || die "could not read the isolated apt configuration from $APPLY"
[ -s "$WORKD/apt.conf" ] || die "the isolated apt configuration is empty; refusing"
PLAN_SHA="" PLAN_LINES="" DRY=""
get_plan() { # one dry run: sets DRY, PLAN_SHA, PLAN_LINES; the printed hash must match the printed lines
    DRY="$("${ROOTRUN[@]}" --args-file "$ARGS" 2>&1)" || { say "$(head -c 600 <<<"$DRY")" >&2; die "the dry run failed; fix what it names first"; }
    PLAN_SHA="$(sed -n 's/^plan sha256: \([0-9a-f]\{64\}\)$/\1/p' <<<"$DRY" | head -n 1)"
    PLAN_LINES="$(awk '/^apt plan \(apt-get -s install, as sorted lines\):$/ { f = 1; next } /^plan sha256: / { f = 0 } f { sub(/^    /, ""); print }' <<<"$DRY")"
    [ -z "$PLAN_SHA" ] || [ "$(sha256sum <<<"$PLAN_LINES" | awk '{ print $1 }')" = "$PLAN_SHA" ] || die "the plan lines of the dry run do not hash to the sha256 it printed; refusing"
}
get_plan
if [ -z "$PLAN_SHA" ]; then say "The dry run names no packages to install: nothing to inspect."; exit 0; fi
say "plan sha256 this inspection is bound to: $PLAN_SHA"
[ -z "$WANT_SHA" ] || [ "$WANT_SHA" = "$PLAN_SHA" ] || die "the plan sha256 ($PLAN_SHA) is not the one you gave (--plan-sha $WANT_SHA); refusing"

NAMES=() VERS=() OLDS=()
INST_RE='^Inst ([^ ]+) (\[([^]]+)\] )?\(([^ ]+) '
while IFS= read -r l; do
    case "$l" in
    Inst\ *) [[ $l =~ $INST_RE ]] || die "cannot read this plan line: $l"
        n="${BASH_REMATCH[1]}" o="${BASH_REMATCH[3]}" v="${BASH_REMATCH[4]}"
        [[ $n =~ ^[a-z0-9][a-z0-9+.-]*$ ]] && [[ $v =~ ^[A-Za-z0-9.+~:_-]+$ ]] && { [ -z "$o" ] || [[ $o =~ ^[A-Za-z0-9.+~:_-]+$ ]]; } || die "an unusual package name or version in the plan: $l"
        NAMES+=("$n") VERS+=("$v") OLDS+=("$o") ;;
    Remv\ * | Purg\ *) say "NOTE: the plan also removes: $l (the apply refuses a plan that removes anything)" ;;
    esac
done <<<"$PLAN_LINES"
[ "${#NAMES[@]}" -gt 0 ] || die "the plan has no Inst line"
{
    printf 'PACKAGE REVIEW REPORT\nplan sha256: %s\nplanned packages (dependencies and upgrades included):\n' "$PLAN_SHA"
    for i in "${!NAMES[@]}"; do printf '  %s %s%s\n' "${NAMES[i]}" "${VERS[i]}" "${OLDS[i]:+ (replaces the installed ${OLDS[i]})}"; done
} | rep

# ---- download exactly those versions, one at a time, with a running cap -------------------------------------------------
mkdir -m 0700 -- "$WORKD/debs"
DEB_TOTAL=0
for i in "${!NAMES[@]}"; do
    left=$((DEB_CAP - DEB_TOTAL))
    [ "$left" -gt 0 ] || die "the downloaded packages reached the $DEB_CAP byte cap before ${NAMES[i]}; stopped, nothing was unpacked"
    need_space "$left"
    # a file bigger than what is left of the cap cannot be written at all (ulimit -f), so the cap holds while the download runs
    (cd "$WORKD/debs" && FLIM_KB=$((left / 1024 + 1)) APT_CONFIG="$WORKD/apt.conf" limited apt-get download -- "${NAMES[i]}=${VERS[i]}" >/dev/null) || die "could not download ${NAMES[i]}=${VERS[i]} (or it is over what is left of the $DEB_CAP byte cap)"
    DEB_TOTAL=$(($(find "$WORKD/debs" -maxdepth 1 -type f -printf '%s\n' | awk '{ s += $1 } END { print s + 0 }')))
    [ "$DEB_TOTAL" -le "$DEB_CAP" ] || die "the downloaded packages are $DEB_TOTAL bytes together, over the $DEB_CAP byte cap; rejected, nothing was unpacked"
done
shopt -s nullglob
DEBS=("$WORKD"/debs/*.deb)
shopt -u nullglob
[ "${#DEBS[@]}" -eq "${#NAMES[@]}" ] || die "the download gave ${#DEBS[@]} files for ${#NAMES[@]} planned packages; refusing"
for f in "${DEBS[@]}"; do [ -f "$f" ] && [ ! -L "$f" ] || die "a downloaded file is not a regular file: ${f##*/}"; done
BOUND="$PLAN_SHA"
get_plan # the plan again after the download: the apt lists must not have moved under us
[ "$PLAN_SHA" = "$BOUND" ] || die "the plan changed while the packages were downloading ($BOUND -> $PLAN_SHA); refusing, start again"
# The digest list: the sha256 of every downloaded .deb. The apply downloads the same plan again and refuses unless its files hash to this list.
DEBLINES="$(for f in "${DEBS[@]}"; do printf '%s %s\n' "${f##*/}" "$(sha256sum -- "$f" | awk '{ print $1 }')"; done | LC_ALL=C sort)"
DEBSHA="$(sha256sum <<<"$DEBLINES" | awk '{ print $1 }')"
{
    printf '\nDEB DIGEST LIST (file name and sha256 of each downloaded .deb; the apply refuses files that do not hash to this):\n'
    printf '%s\n' "$DEBLINES"
    printf 'digest-list sha256: %s\n' "$DEBSHA"
} | rep

EXTRACT_TOTAL=0
account() { # BYTES: add to the ONE running total over every archive of every package, and check it against the cap and the free space
    EXTRACT_TOTAL=$((EXTRACT_TOTAL + $1))
    [ "$EXTRACT_TOTAL" -le "$EXTRACT_CAP" ] || die "the unpacked members of all packages together are over the $EXTRACT_CAP byte cap ($EXTRACT_TOTAL); rejected"
    need_space "$1"
}
for i in "${!NAMES[@]}"; do
    n="${NAMES[i]}" v="${VERS[i]}"
    deb=""
    for f in "${DEBS[@]}"; do
        [ "$(dpkg-deb -f "$f" Package)" = "$n" ] && [ "$(dpkg-deb -f "$f" Version)" = "$v" ] && deb="$f" && break
    done
    [ -n "$deb" ] || die "no downloaded file is $n $v: the download does not match the plan"
    d="$WORKD/x/$n"
    mkdir -p -m 0700 -- "$d/ctl" "$d/fs"
    FLIM_KB=$(((EXTRACT_CAP - EXTRACT_TOTAL) / 1024 + 1)) limited dpkg-deb --ctrl-tarfile "$deb" >"$d/ctl.tar" || die "could not read the control archive of $n"
    val_check ctl "$d/ctl.tar"
    account "$VTOTAL"
    limited tar -xf "$d/ctl.tar" -C "$d/ctl" --no-same-owner --no-same-permissions || die "could not unpack the control archive of $n"
    FLIM_KB=$(((EXTRACT_CAP - EXTRACT_TOTAL) / 1024 + 1)) limited dpkg-deb --fsys-tarfile "$deb" >"$d/fs.tar" || die "could not read the payload of $n"
    val_check fs "$d/fs.tar"
    printf '%s\n' "$VLIST" >"$d/fs.list"
    account "$VTOTAL"
    FLIM_KB=$(((EXTRACT_CAP - EXTRACT_TOTAL) / 1024 + 1)) limited dpkg-deb -x "$deb" "$d/fs" || die "could not unpack the payload of $n"
    : >"$d/fs.tar" && : >"$d/ctl.tar" # the archives are not needed any more; their space is given back
    chmod -R u+rwX -- "$d/fs" "$d/ctl" || die "cannot make the unpacked files readable"
    inside_check "$d/fs"
    inside_check "$d/ctl"

    printf '\n########## PACKAGE %s %s ##########\n' "$n" "$v" | rep
    while IFS= read -r f; do
        [ "${f##*/}" != md5sums ] || continue
        sec "$n / control / ${f#"$d/ctl/"} (in full)"
        rep <"$f"
    done < <(find "$d/ctl" -type f | LC_ALL=C sort)
    sec "$n / full file list"
    rep <"$d/fs.list"

    # the payload files to read: systemd, dbus, init and preset files, and anything a script or unit names by absolute path
    : >"$d/review.txt"
    for dir in usr/lib/systemd lib/systemd etc/systemd usr/share/dbus-1 etc/dbus-1 etc/init.d; do
        [ -d "$d/fs/$dir" ] && [ ! -L "$d/fs/$dir" ] && find "$d/fs/$dir" \( -type f -o -type l \) -printf '%P\n' | sed "s|^|$dir/|" >>"$d/review.txt"
    done
    find "$d/fs" -iname '*preset*' \( -type f -o -type l \) -printf '%P\n' >>"$d/review.txt"
    limited python3 -I -c "$SCANNER" "$d/ctl" "$d/fs" "$d/review.txt" >"$d/refs.txt" || die "the reference scan of $n failed"
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        kind="${line%% *}" r="${line#* }"
        p="$d/fs/$r"
        case "$kind" in
        S) sec "$n / UNSCANNED FILE"; printf 'UNSCANNED FILE: %s (%s bytes): only its first 8388608 bytes were scanned for references\n' "${r#* }" "${r%% *}" | rep
            printf '%s: UNSCANNED FILE: %s (%s bytes)\n' "$n" "${r#* }" "${r%% *}" >>"$WORKD/scanwarn.txt" ;;
        T) sec "$n / TRUNCATED REFERENCES"; printf 'TRUNCATED REFERENCES: %s: more references than the scanner keeps (5000 per file, 32 space positions per quoted path); the rest were not followed\n' "${r#* }" | rep
            printf '%s: TRUNCATED REFERENCES: %s\n' "$n" "${r#* }" >>"$WORKD/scanwarn.txt" ;;
        U) sec "$n / UNRESOLVED REFERENCE"; printf 'UNRESOLVED REFERENCE: %s\nA script or unit names this path and this package does not ship a file there (a system file, a file another package ships, or a name this scan cannot place). Nothing about it is reviewed here.\n' "$r" | rep ;;
        D) sec "$n / referenced directory $r"; printf 'DIRECTORY: its contents are in the file list above, not expanded here.\n' | rep ;;
        L) sec "$n / payload $r"; printf 'SYMLINK -> %s (not followed; its target is not reviewed here)\n' "$(readlink -- "$p")" | rep ;;
        F)
            size="$(stat -c %s -- "$p")"
            if [ "$size" -le "$MEMBER_CAP" ] && { [ "$size" -eq 0 ] || grep -Iq . "$p"; }; then
                sec "$n / payload $r (full text)"
                rep <"$p"
            else
                sec "$n / payload $r"
                printf 'NOT REVIEWABLE BY TEXT: type=%s size=%s sha256=%s\nAccept or reject this file by hand: this report cannot show what it does.\n' \
                    "$({ command -v file >/dev/null 2>&1 && file -b -- "$p"; } || echo unknown)" "$size" "$(sha256sum -- "$p" | awk '{ print $1 }')" | rep
                printf '%s: %s\n' "$n" "$r" >>"$WORKD/notreviewable.txt"
            fi ;;
        esac
    done <"$d/refs.txt"
done

sec "HIGHLIGHT (a CONVENIENCE and NOT a substitute for reading the whole report; an empty result proves nothing)"
grep -nEi -- "$HILITE" "$REPORT" 2>/dev/null | head -n 400 | rep || true
printf '\n===== END OF REPORT =====\n' | rep

say ""
say "Report: $REPORT ($(wc -l <"$REPORT") lines, sha256 $(sha256sum -- "$REPORT" | awk '{ print $1 }'))"
say "Read ALL of it:  less -- $REPORT"
if [ -s "$WORKD/notreviewable.txt" ]; then
    say "NOT REVIEWABLE BY TEXT (accept or reject each by hand; a binary cannot be reviewed this way):"
    sed 's/^/  /' "$WORKD/notreviewable.txt" | san
fi
if [ -s "$WORKD/scanwarn.txt" ]; then
    say "THE REFERENCE SCAN WAS NOT COMPLETE for:"
    sed 's/^/  /' "$WORKD/scanwarn.txt" | san
fi
say "The plan this report is bound to: sha256 $BOUND"
say "The .deb files it inspected: digest-list sha256 $DEBSHA"
say "After you have read the report, apply with: --ack-package-plan $BOUND --ack-deb-digests $DEBSHA"
say "Highlighted lines (convenience only, the full report above is what counts):"
grep -nEi -- "$HILITE" "$REPORT" 2>/dev/null | head -n 40 | san || true
