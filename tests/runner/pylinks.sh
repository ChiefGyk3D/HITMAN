#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Tests for chatty-kathy#13: the image must carry /usr/local/bin/python3.11, python3.12 and python3.13
# (the entrypoint runs `uv venv --python /usr/local/bin/python3.NN`), the build's smoke check must prove it,
# and the client selftest must allow exactly the job mounts /job/src, /job/deps and /run/ra-command.
# Plain bash; nothing here builds an image, runs podman for real or talks to the runner.
#
#   bash tests/runner/pylinks.sh                          run these tests alone
#   RUNNER_DIR=/path/to/copy bash tests/runner/pylinks.sh  run against another copy (revert proofs)
#   SELFTEST=/path/to/file bash tests/runner/pylinks.sh    use another selftest file (revert proofs)
#
# tests/runner/run.sh runs this script too and counts its results. Exit 0 when every test passes.

set -u
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd -- "$HERE/../.." && pwd)"
RUNNER_DIR="${RUNNER_DIR:-$REPO/bladerunner/runner}"
SELFTEST="${SELFTEST:-$REPO/bladerunner/client/ra-remote-selftest}"
L="$RUNNER_DIR/laptop"
# shellcheck source=common.sh
. "$HERE/common.sh"

# ======================= (A) Containerfile creates the three links =====================================
CF="$RUNNER_DIR/Containerfile.runner"
# The links must be created in the image build from uv's own record of where each Python lives, and the
# build must refuse a link that does not run as the pinned version.
links_in_containerfile() { # FILE
    local f="$1"
    grep -Fq 'for v in "${PY311_VERSION}" "${PY312_VERSION}" "${PY313_VERSION}"; do' "$f" &&
        grep -Fq 'target="$(uv python find "$v")"' "$f" &&
        grep -Fq 'realpath -e -- "$target"' "$f" && grep -Fq 'case "$real" in /opt/uv-python/*) ;;' "$f" &&
        grep -Fq 'ln -s "$real" "/usr/local/bin/python$mm"' "$f" &&
        grep -Fq '[ "$("/usr/local/bin/python$mm" --version)" = "Python $v" ]' "$f"
}
check "Containerfile: python3.11, 3.12 and 3.13 links are created in /usr/local/bin from uv python find" links_in_containerfile "$CF"
grep -v 'ln -s "$real"' "$CF" >"$T/cf-nolinks"
check_not "Containerfile: link guard bites on a copy without the links" links_in_containerfile "$T/cf-nolinks"
sed 's/ "${PY312_VERSION}"//' "$CF" >"$T/cf-no312"
check_not "Containerfile: link guard bites when python3.12 is left out of the loop" links_in_containerfile "$T/cf-no312"
grep -v -- '--version)" = "Python' "$CF" >"$T/cf-nocheck"
check_not "Containerfile: link guard bites when the version check is removed" links_in_containerfile "$T/cf-nocheck"

# ======================= (A) smoke check runs uv venv for each link ====================================
# (Round 2: the smoke tests below are regression tests of the function's pass/fail behavior; flag and
# argument properties follow in the candidate-tag section.)
# A fake image root stands in for the container: `podman run ... sh -c SCRIPT` is emulated by running SCRIPT
# with /usr/local/bin and /tmp redirected into the fake root. The fake uv behaves like the real one for the
# only call that matters: `uv venv --python PATH DIR` fails with "No interpreter found at path" when PATH is
# not an executable, and otherwise creates DIR/bin/python that reports the interpreter's version.
FAKE_BIN="$T/stub-podman"
mkdir -p "$FAKE_BIN"
cat >"$FAKE_BIN/podman" <<'EOF2'
#!/bin/sh
# usage seen: podman run ... IMAGE env -i K=V ... sh -c SCRIPT
[ "$1" = run ] || exit 9
for last; do :; done
script="$(printf '%s' "$last" | sed "s#/usr/local/bin/#$FAKE_ROOT/usr/local/bin/#g; s#/tmp/#$FAKE_ROOT/tmp/#g")"
exec env -i PATH="$FAKE_ROOT/usr/local/bin:/usr/bin:/bin" sh -c "$script"
EOF2
chmod +x "$FAKE_BIN/podman"

make_fake_root() { # DIR MODE   MODE: links | nolinks | wronglink | brokenlink
    local r="$1" mode="$2" mm full
    mkdir -p "$r/usr/local/bin" "$r/tmp" "$r/opt/uv-python"
    cat >"$r/usr/local/bin/uv" <<'EOF3'
#!/bin/sh
# fake uv: only `uv venv [--no-config] [-q] --python PATH DIR`
[ "$1" = venv ] || exit 64
shift
py=""
while [ $# -gt 0 ]; do
  case "$1" in
    --python) py="$2"; shift 2 ;;
    -*) shift ;;
    *) dir="$1"; shift ;;
  esac
done
[ -x "$py" ] || { echo "error: No interpreter found at path $py" >&2; exit 2; }
mkdir -p "$dir/bin"
printf '#!/bin/sh\nexec %s "$@"\n' "$py" >"$dir/bin/python"
chmod +x "$dir/bin/python"
EOF3
    chmod +x "$r/usr/local/bin/uv"
    for mm in 3.11 3.12 3.13; do
        full="$mm.$(case $mm in 3.11) echo 9 ;; 3.12) echo 4 ;; 3.13) echo 1 ;; esac)"
        mkdir -p "$r/opt/uv-python/cpython-$full/bin"
        printf '#!/bin/sh\necho "Python %s"\n' "$full" >"$r/opt/uv-python/cpython-$full/bin/python$mm"
        chmod +x "$r/opt/uv-python/cpython-$full/bin/python$mm"
        case "$mode" in
            links) ln -s "$r/opt/uv-python/cpython-$full/bin/python$mm" "$r/usr/local/bin/python$mm" ;;
            wronglink) # python3.12 points at the 3.11 build
                if [ "$mm" = 3.12 ]; then ln -s "$r/opt/uv-python/cpython-3.11.9/bin/python3.11" "$r/usr/local/bin/python$mm"
                else ln -s "$r/opt/uv-python/cpython-$full/bin/python$mm" "$r/usr/local/bin/python$mm"; fi ;;
            brokenlink) # python3.13 is a dangling link
                if [ "$mm" = 3.13 ]; then ln -s "$r/opt/uv-python/gone/bin/python$mm" "$r/usr/local/bin/python$mm"
                else ln -s "$r/opt/uv-python/cpython-$full/bin/python$mm" "$r/usr/local/bin/python$mm"; fi ;;
            nolinks) ;;
        esac
    done
}
run_smoke() { # MODE -> runs smoke_python_links against a fake root; prints its output
    local mode="$1" r="$T/root-$1-$RANDOM"
    make_fake_root "$r" "$mode"
    FAKE_ROOT="$r" PATH="$FAKE_BIN:$PATH" bash -c '. "$1"; smoke_python_links localhost/fake:1 3.11.9 3.12.4 3.13.1' _ "$L/lib.sh"
}
rc_is "smoke: links present -> passes" 0 run_smoke links
check "smoke: the pass reports each interpreter version" bash -c 'grep -q "Python 3.11.9" <<<"$1" && grep -q "Python 3.12.4" <<<"$1" && grep -q "Python 3.13.1" <<<"$1"' _ "$OUT"
rc_is "smoke: links missing (the bug) -> fails" 1 run_smoke nolinks
check "smoke: the failure names the missing interpreter path" bash -c 'grep -q "No interpreter found at path .*/usr/local/bin/python3.11" <<<"$1"' _ "$OUT"
rc_is "smoke: a link that points at the wrong version -> fails" 1 run_smoke wronglink
rc_is "smoke: a dangling link -> fails" 1 run_smoke brokenlink

# the check is reached through build_check_promote (lib.sh), which 05-build-image.sh calls
smoke_wired() { grep -q 'smoke_python_links "\$check"' "$1"; }
check "lib: build_check_promote calls smoke_python_links on the image under test" smoke_wired "$L/lib.sh"
grep -v 'smoke_python_links' "$L/lib.sh" >"$T/lib-nocall"
check_not "lib: wiring guard bites on a copy without the call" smoke_wired "$T/lib-nocall"

# ======================= (B) selftest mount allowlist ===================================================
# Extract the isolation script's mount loop from the selftest and run it against a mountinfo fixture.
mount_block() { # SELFTEST-FILE -> the "# 3. mounts" loop, reading $MI instead of /proc/self/mountinfo
    awk '/^# 3\. mounts/ {on=1} on {print} on && /^# end 3\. mounts/ {exit}' "$1" |
        sed 's#</proc/self/mountinfo#<"$MI"#'
}
mi_line() { # MOUNTPOINT FSTYPE OPTS
    printf '%s %s 0:%s / %s %s - %s src rw\n' "$((RANDOM + 40))" 30 "$((RANDOM % 90 + 10))" "$1" "$3" "$2"
}
make_mountinfo() { # FILE EXTRA-MOUNTPOINT(optional, ext4)
    {
        mi_line / overlay ro,relatime
        mi_line /job/src ext4 rw,relatime
        mi_line /job/deps ext4 rw,relatime
        mi_line /run/ra-command ext4 ro,relatime
        mi_line /scratch tmpfs rw,nosuid,nodev
        mi_line /tmp tmpfs rw,nosuid,nodev
        mi_line /run tmpfs rw,nosuid,nodev
        mi_line /proc proc rw
        mi_line /sys sysfs ro
        mi_line /dev tmpfs rw
        mi_line /etc/hosts ext4 rw
        if [ -n "${2:-}" ]; then mi_line "$2" ext4 rw,relatime; fi
    } >"$1"
}
run_mounts() { # SELFTEST MOUNTINFO -> prints findings and "fail=N"
    local st="$1" mi="$2" blk
    blk="$(mount_block "$st")"
    [ -n "$blk" ] || { echo "no mount block found"; return 3; }
    MI="$mi" bash -c "$(printf 'fail=0\n%s\necho "fail=$fail"\n[ "$fail" -eq 0 ]\n' "$blk")"
}
make_mountinfo "$T/mi-good"
rc_is "selftest: the job mounts /job/src, /job/deps and /run/ra-command are allowed" 0 run_mounts "$SELFTEST" "$T/mi-good"
check "selftest: allowed run reports fail=0 and no unexpected mount" bash -c 'grep -qx "fail=0" <<<"$1" && ! grep -q "unexpected mount" <<<"$1"' _ "$OUT"
# REGRESSION tests (they also pass under the old allowlist; kept to prove exact matching stays strict, not
# to prove the new behavior): extra mount, lookalikes, the unchanged /job case.
make_mountinfo "$T/mi-extra" /srv/leak
rc_is "selftest: an unexpected extra mount still fails" 1 run_mounts "$SELFTEST" "$T/mi-extra"
check "selftest: the extra mount is named" bash -c 'grep -q "unexpected mount: /srv/leak" <<<"$1"' _ "$OUT"
for sneaky in /job/src/sub /job/deps/venv /job/other /run/ra-command/x /run/other /run/ra-command2 /job/srcx; do
    make_mountinfo "$T/mi-sneaky" "$sneaky"
    rc_is "selftest: lookalike mount $sneaky is not allowed" 1 run_mounts "$SELFTEST" "$T/mi-sneaky"
done
# the old single /job mount keeps working exactly as before (nothing loosened, nothing tightened)
make_mountinfo "$T/mi-job" /job
rc_is "selftest: /job is unchanged (still allowed)" 0 run_mounts "$SELFTEST" "$T/mi-job"
# EXTRACTOR guard only (tests this harness, not the runtime script): a selftest without the block is an error
echo '# nothing' >"$T/st-empty"
rc_is "selftest harness: extractor refuses a file without the mount block" 3 run_mounts "$T/st-empty" "$T/mi-good"


# ---- (B) round 2: fail closed on empty, unreadable or malformed mountinfo (RUNTIME script) ----------------------
: >"$T/mi-empty"
rc_is "selftest: empty mountinfo fails" 1 run_mounts "$SELFTEST" "$T/mi-empty"
check "selftest: empty mountinfo names the problem" bash -c 'grep -q "no valid mount records" <<<"$1"' _ "$OUT"
printf '   \n\t\n\n' >"$T/mi-ws"
rc_is "selftest: whitespace-only mountinfo fails" 1 run_mounts "$SELFTEST" "$T/mi-ws"
printf 'garbage\nnot a mount record at all\n1 2 3\n' >"$T/mi-bad"
rc_is "selftest: malformed mountinfo fails" 1 run_mounts "$SELFTEST" "$T/mi-bad"
check "selftest: malformed mountinfo reports malformed records" bash -c 'grep -q "malformed mount record" <<<"$1"' _ "$OUT"
rc_is "selftest: unreadable (missing) mountinfo fails" 1 run_mounts "$SELFTEST" "$T/does-not-exist"
{ cat "$T/mi-good"; printf 'garbage line\n'; } >"$T/mi-good-plus-garbage"
rc_is "selftest: one malformed record among good ones fails" 1 run_mounts "$SELFTEST" "$T/mi-good-plus-garbage"
{ mi_line / overlay ro,relatime; mi_line /job/src ext4 rw,relatime; mi_line /job/deps ext4 rw,relatime; mi_line /run/ra-command ext4 ro,relatime; } >"$T/mi-root-plus3"
rc_is "selftest: root plus the three allowed mounts passes" 0 run_mounts "$SELFTEST" "$T/mi-root-plus3"
{ mi_line /job/src ext4 rw,relatime; mi_line /job/deps ext4 rw,relatime; mi_line /run/ra-command ext4 ro,relatime; mi_line /proc proc rw; } >"$T/mi-noroot"
rc_is "selftest: the three allowed mounts without a root record fails" 1 run_mounts "$SELFTEST" "$T/mi-noroot"
check "selftest: missing root record is named" bash -c 'grep -q "no root mount record" <<<"$1"' _ "$OUT"
printf '%s' "$(cat "$T/mi-root-plus3")" >"$T/mi-unterminated"
rc_is "selftest: a final record without a newline is still read" 0 run_mounts "$SELFTEST" "$T/mi-unterminated"

# ---- (B) round 2: the three job mounts must have the options the entrypoint gives them --------------------------
# The entrypoint (runner/ra-runner-entrypoint) mounts, in phase 2 where the selftest job runs:
#   -v $job/src:/job/src:rw   -v $job/deps:/job/deps:rw   -v $command_file:/run/ra-command:ro
# (phase 1 mounts /job/src :ro, but no job command runs in phase 1.)
opts_case() { # NAME WANT_RC MOUNTPOINT OPTS
    {
        mi_line / overlay ro,relatime; mi_line /job/src ext4 rw,relatime; mi_line /job/deps ext4 rw,relatime
        mi_line /run/ra-command ext4 ro,relatime; mi_line /proc proc rw
    } | awk -v mp="$3" -v o="$4" '{ if ($5 == mp) $6 = o; print }' >"$T/mi-opts"
    rc_is "selftest: $1" "$2" run_mounts "$SELFTEST" "$T/mi-opts"
}
opts_case "/run/ra-command read-only passes" 0 /run/ra-command ro,nosuid,relatime
opts_case "/run/ra-command mounted rw fails" 1 /run/ra-command rw,relatime
check "selftest: the rw /run/ra-command is named" bash -c 'grep -q "/run/ra-command must be read-only" <<<"$1"' _ "$OUT"
opts_case "/run/ra-command with neither ro nor rw fails" 1 /run/ra-command relatime
opts_case "/job/src read-write passes" 0 /job/src rw,nosuid,relatime
opts_case "/job/src mounted ro fails" 1 /job/src ro,relatime
check "selftest: the ro /job/src is named" bash -c 'grep -q "/job/src must be read-write" <<<"$1"' _ "$OUT"
opts_case "/job/deps read-write passes" 0 /job/deps rw,relatime
opts_case "/job/deps mounted ro fails" 1 /job/deps ro,relatime
check "selftest: the ro /job/deps is named" bash -c 'grep -q "/job/deps must be read-write" <<<"$1"' _ "$OUT"
{
    mi_line / overlay ro,relatime; mi_line /job/src xfs rw,relatime; mi_line /job/deps btrfs rw,relatime
    mi_line /run/ra-command xfs ro,relatime; mi_line /proc proc rw
} >"$T/mi-fs"
rc_is "selftest: other filesystem types with the right options pass (no fstype check)" 0 run_mounts "$SELFTEST" "$T/mi-fs"

# ---- (B) round 3: each of the three job mounts must be PRESENT, named when absent ------------------------------
without_mount() { # MOUNTPOINT -> root plus the other two job mounts and /proc (4 valid records)
    {
        mi_line / overlay ro,relatime; mi_line /job/src ext4 rw,relatime; mi_line /job/deps ext4 rw,relatime
        mi_line /run/ra-command ext4 ro,relatime; mi_line /proc proc rw
    } | awk -v mp="$1" '$5 != mp' >"$T/mi-without"
}
for gone in /job/src /job/deps /run/ra-command; do
    without_mount "$gone"
    rc_is "selftest: no $gone mount fails" 1 run_mounts "$SELFTEST" "$T/mi-without"
    check "selftest: the absent $gone mount is named" bash -c 'grep -q "^$2 mount is missing" <<<"$1"' _ "$OUT" "$gone"
done
without_mount /nothing-removed
rc_is "selftest: all three job mounts present passes" 0 run_mounts "$SELFTEST" "$T/mi-without"
# optional fields (between the mount options and the " - " separator) are parsed correctly
{
    printf '%s\n' '30 25 0:50 / / ro,relatime shared:1 master:2 - overlay overlay ro'
    printf '%s\n' '31 30 8:1 /a /job/src rw,relatime shared:3 - ext4 /dev/sda1 rw'
    printf '%s\n' '32 30 8:1 /b /job/deps rw,relatime master:4 shared:5 - ext4 /dev/sda1 rw'
    printf '%s\n' '33 30 8:1 /c /run/ra-command ro,relatime shared:6 - ext4 /dev/sda1 rw'
    printf '%s\n' '34 30 0:6 / /proc rw - proc proc rw'
} >"$T/mi-optional"
rc_is "selftest: mountinfo with optional fields parses and passes" 0 run_mounts "$SELFTEST" "$T/mi-optional"
sed 's#^33 30 8:1 /c /run/ra-command ro,relatime shared:6#33 30 8:1 /c /run/ra-command rw,relatime shared:6#' "$T/mi-optional" >"$T/mi-optional-rw"
rc_is "selftest: optional fields do not hide a rw /run/ra-command" 1 run_mounts "$SELFTEST" "$T/mi-optional-rw"
# per-mount options decide, not the superblock options: superblock ro, per-mount rw is rejected
sed 's#^33 30 8:1 /c /run/ra-command ro,relatime shared:6 - ext4 /dev/sda1 rw#33 30 8:1 /c /run/ra-command rw,relatime shared:6 - ext4 /dev/sda1 ro#' "$T/mi-optional" >"$T/mi-sb"
rc_is "selftest: superblock ro with per-mount rw on /run/ra-command is rejected" 1 run_mounts "$SELFTEST" "$T/mi-sb"
check "selftest: that rejection names /run/ra-command" bash -c 'grep -q "/run/ra-command must be read-only" <<<"$1"' _ "$OUT"

# ======================= (A) round 2: link target must resolve beneath /opt/uv-python =====================
# Run the link layer's shell against a fake root: /opt/uv-python and /usr/local/bin are redirected into it.
# The fake uv answers `uv python find V` from a file, so each case controls what uv "found".
layer_text() { awk '/^RUN set -eu; \\$/ && prev ~ /chatty-kathy#13/ {on=1} {prev=$0} on {print} on && /^    done$/ {exit}' "$1"; }
run_block() { # KIND -> runs the Containerfile link layer in a fresh fake root; FAKE_ROOT is set for inspection
    local kind="$1" r="$T/lnk-$1-$RANDOM" blk v mm
    mkdir -p "$r/usr/local/bin" "$r/opt/uv-python" "$r/outside" "$r/find"
    for mm in 3.11 3.12 3.13; do
        v="$mm.$(case $mm in 3.11) echo 9 ;; 3.12) echo 4 ;; 3.13) echo 1 ;; esac)"
        mkdir -p "$r/opt/uv-python/cpython-$v/bin"
        printf '#!/bin/sh\necho "Python %s"\n' "$v" >"$r/opt/uv-python/cpython-$v/bin/python$mm"
        chmod +x "$r/opt/uv-python/cpython-$v/bin/python$mm"
        printf '%s\n' "$r/opt/uv-python/cpython-$v/bin/python$mm" >"$r/find/$v"
    done
    printf '#!/bin/sh\necho "Python 3.13.1"\n' >"$r/outside/python3.13"; chmod +x "$r/outside/python3.13"
    case "$kind" in
        outside) printf '%s\n' "$r/outside/python3.13" >"$r/find/3.13.1" ;;
        linkout)
            rm -f "$r/opt/uv-python/cpython-3.13.1/bin/python3.13"
            ln -s "$r/outside/python3.13" "$r/opt/uv-python/cpython-3.13.1/bin/python3.13" ;;
        dotdot) printf '%s\n' "$r/opt/uv-python/cpython-3.13.1/bin/../../../../outside/python3.13" >"$r/find/3.13.1" ;;
        notexec) chmod -x "$r/opt/uv-python/cpython-3.13.1/bin/python3.13" ;;
        directory) rm -f "$r/opt/uv-python/cpython-3.13.1/bin/python3.13"; mkdir "$r/opt/uv-python/cpython-3.13.1/bin/python3.13" ;;
        wrongver) printf '#!/bin/sh\necho "Python 3.13.2"\n' >"$r/opt/uv-python/cpython-3.13.1/bin/python3.13" ;;
        good) ;;
    esac
    cat >"$r/usr/local/bin/uv" <<EOF4
#!/bin/sh
[ "\$1 \$2" = "python find" ] || exit 64
cat "$r/find/\$3"
EOF4
    chmod +x "$r/usr/local/bin/uv"
    blk="$(layer_text "$CF" | sed -e 's/^RUN //' -e 's/\\$//' |
        sed "s#/opt/uv-python#$r/opt/uv-python#g; s#/usr/local/bin/#$r/usr/local/bin/#g")"
    [ -n "$blk" ] || { echo "no link layer found in $CF"; return 3; }
    printf '%s\n' "$r" >"$T/last-fake-root"
    snap_tree "$r" >"$r.before"
    PY311_VERSION=3.11.9 PY312_VERSION=3.12.4 PY313_VERSION=3.13.1 PATH="$r/usr/local/bin:/usr/bin:/bin" sh -c "$blk"
}
snap_tree() { # everything in the fake root except /usr/local/bin: path, mtime, size, type
    find "$1" -not -path "$1/usr/local/bin" -not -path "$1/usr/local/bin/*" -printf '%p %T@ %s %y\n' | sort
}
links_only_in() { # ROOT: bin holds uv plus exactly three symlinks, and nothing outside bin changed
    local r="$1"
    [ "$(cd "$r/usr/local/bin" && ls -A | sort | tr '\n' ' ')" = "python3.11 python3.12 python3.13 uv " ] &&
        [ -L "$r/usr/local/bin/python3.11" ] && [ -L "$r/usr/local/bin/python3.12" ] && [ -L "$r/usr/local/bin/python3.13" ] &&
        [ ! -L "$r/usr/local/bin/uv" ] &&
        [ "$(snap_tree "$r")" = "$(cat "$r.before")" ]
}
no_outside_links() { # ROOT: every python3.* in bin that is a link resolves inside /opt/uv-python
    local l
    for l in "$1"/usr/local/bin/python3.*; do
        [ -L "$l" ] || continue
        case "$(realpath -e -- "$l" 2>/dev/null)" in "$1"/opt/uv-python/*) ;; *) return 1 ;; esac
    done
}
rc_is "link layer: uv path inside /opt/uv-python passes" 0 run_block good
check "link layer: the layer created exactly the three symlinks and changed nothing else" links_only_in "$(cat "$T/last-fake-root")"
for kind in outside linkout dotdot notexec directory wrongver; do
    rc_is "link layer: $kind target fails the build" 1 run_block "$kind"
    check "link layer: $kind failure names the reason" bash -c 'grep -Eq "outside .*/opt/uv-python|not a regular executable|is not Python" <<<"$1"' _ "$OUT"
    check "link layer: $kind leaves no link that points outside /opt/uv-python" no_outside_links "$(cat "$T/last-fake-root")"
done
layer_is_links_only() { # FILE: no installer, network tool or file-changing command in the layer, one ln -s
    local t
    t="$(layer_text "$1" | sed 's/>&2//g')"
    [ -n "$t" ] || return 1
    ! grep -Eq '\b(apt|apt-get|dpkg|pip|curl|wget|git|npm|chmod|chown|mkdir|rm|cp|mv|install|touch|tee|sed|dd)\b|>' <<<"$t" &&
        [ "$(grep -c 'ln -s' <<<"$t")" -eq 1 ]
}
check "link layer: contains no command other than uv, ln, realpath and tests" layer_is_links_only "$CF"
sed 's#^      ln -s "$real"#      cp "$real"#' "$CF" >"$T/cf-cp"
check_not "link layer: guard bites if the layer starts copying instead of linking" layer_is_links_only "$T/cf-cp"
sed 's#^    done$#    done; chmod 4755 /usr/local/bin/uv#' "$CF" >"$T/cf-chmod"
check_not "link layer: guard bites if the layer changes a permission" layer_is_links_only "$T/cf-chmod"

# ======================= round 2: candidate tag, retag only after every check ===============================
# A stateful fake podman: images/<tag> holds an id, calls.log records every call. It also enforces the isolation
# flags on the smoke container (no --network none, --read-only, --cap-drop ALL, constrained --tmpfs /tmp or
# --pull=never -> rc 97) and refuses an image that does not exist.
ST="$T/podman-state"
cat >"$FAKE_BIN/podman" <<'EOF5'
#!/bin/bash
cd "$PSTATE" || exit 98
printf '%s\n' "$*" >>calls.log
safe() { printf '%s' "$1" | tr '/:' '__'; }
case "$1" in
  image)
    case "$2" in
      exists) [ -e "images/$(safe "$3")" ] ;;
      inspect) printf 'sha256:%s\n' "$(cat "images/$(safe "${@: -1}")" 2>/dev/null || echo none)" ;;
    esac ;;
  build)
    [ -z "${BUILD_FAIL:-}" ] || { echo "build failed" >&2; exit 1; }
    while [ $# -gt 0 ]; do [ "$1" = -t ] && { tag="$2"; break; }; shift; done
    echo "new-$RANDOM" >"images/$(safe "$tag")" ;;
  tag) [ -e "images/$(safe "$2")" ] || exit 1; cp "images/$(safe "$2")" "images/$(safe "$3")" ;;
  rmi) rm -f "images/$(safe "$2")" ;;
  run)
    args=" $* "
    img=""; prev=""
    for a in "$@"; do case "$a" in env|cat|bash) img="$prev"; break ;; esac; prev="$a"; done
    [ -e "images/$(safe "$img")" ] || { echo "no such image $img" >&2; exit 125; }
    echo "run-image $img" >>calls.log
    case "$*" in
      *UV_NO_CONFIG=1*)
        for want in "--network none" "--read-only" "--cap-drop ALL" "--tmpfs /tmp:rw,nosuid,nodev,size=64m,mode=1777" "--pull=never"; do
          case "$args" in *" $want "*) ;; *) echo "isolation flag missing: $want" >&2; exit 97 ;; esac
        done
        last="${@: -1}"
        script="$(printf '%s' "$last" | sed "s#/usr/local/bin/#$FAKE_ROOT/usr/local/bin/#g; s#/tmp/#$FAKE_ROOT/tmp/#g")"
        exec env -i PATH="$FAKE_ROOT/usr/local/bin:/usr/bin:/bin" sh -c "$script" ;;
      *"command -v curl"*) printf '/usr/bin/curl\nPython 3.13.1\n1\n' ;;
      *"cat /etc/ra-image-versions"*) echo "chromium 1" ;;
      *) printf 'lo\ntouch: cannot touch /usr/x: Read-only file system\n' ;;
    esac ;;
esac
EOF5
chmod +x "$FAKE_BIN/podman"
export PSTATE="$ST"
pod_reset() { rm -rf "$ST"; mkdir -p "$ST/images"; : >"$ST/calls.log"; }
imgf() { printf '%s/images/%s' "$ST" "$(printf '%s' "$1" | tr '/:' '__')"; }
seed() { echo "$2" >"$(imgf "$1")"; } # TAG ID
SVC=localhost/ra-runner:3
CAND="$SVC-candidate-777"
bcp() { # REBUILD -> build_check_promote against a fake root of mode $SMOKE_MODE
    local r="$T/bcp-root-$RANDOM"
    make_fake_root "$r" "$SMOKE_MODE"
    FAKE_ROOT="$r" PATH="$FAKE_BIN:$PATH" RA_YES=1 RA_TOOLS_MANIFEST="$HERE/tools-fixture.toml" RA_TOOLS="$RUNNER_DIR/ra-tools" bash -c '
        . "$1"; shift; APPLY=1
        build_check_promote "$@"' _ "$L/lib.sh" "$SVC" "$CAND" "$1" 3.11.9 3.12.4 3.13.1 podman build -t "$CAND" /ctx
}
smoke_with_lib() { # LIBFILE IMAGE V1 V2 V3 -> smoke_python_links from that lib against a fresh fake root
    local lib="$1" r="$T/sl-$RANDOM"
    shift
    make_fake_root "$r" links
    FAKE_ROOT="$r" PATH="$FAKE_BIN:$PATH" bash -c '. "$1"; shift; smoke_python_links "$@"' _ "$lib" "$@"
}
SMOKE_MODE=links
pod_reset; seed "$SVC" OLDID
rc_is "promote: every check passes -> candidate built, then retagged to the service tag" 0 bcp 1
check "promote: the service tag now holds the new image" bash -c '[ "$(cat "$1")" != OLDID ]' _ "$(imgf "$SVC")"
check "promote: the candidate tag is gone afterwards" test ! -e "$(imgf "$CAND")"
check "promote: build used the candidate tag, never the service tag" bash -c 'grep -q "^build -t $1 " "$3" && ! grep -q "^build .*-t $2 " "$3"' _ "$CAND" "$SVC" "$ST/calls.log"
check "promote: the retag came after the python smoke run" bash -c '[ "$(grep -n "UV_NO_CONFIG" "$1" | head -n1 | cut -d: -f1)" -lt "$(grep -n "^tag " "$1" | head -n1 | cut -d: -f1)" ]' _ "$ST/calls.log"
check "promote: the smoke container ran on the candidate image" bash -c 'grep -q "^run-image $1\$" "$2"' _ "$CAND" "$ST/calls.log"
check "promote: tag candidate->service and rmi candidate were both recorded" bash -c 'grep -q "^tag $1 $2\$" "$3" && grep -q "^rmi $1\$" "$3"' _ "$CAND" "$SVC" "$ST/calls.log"

SMOKE_MODE=nolinks
pod_reset; seed "$SVC" OLDID
rc_is "promote: python link smoke fails -> function fails" 1 bcp 1
check "promote: failure leaves the service tag on the old image" bash -c '[ "$(cat "$1")" = OLDID ]' _ "$(imgf "$SVC")"
check "promote: failure removes the candidate tag" test ! -e "$(imgf "$CAND")"
check "promote: failure never retags" bash -c '! grep -q "^tag " "$1"' _ "$ST/calls.log"
check "promote: failure removed the candidate with rmi" bash -c 'grep -q "^rmi $1\$" "$2"' _ "$CAND" "$ST/calls.log"
pod_reset
rc_is "promote: a first build (no service image) with a failing smoke check fails" 1 bcp 0
check "promote: no service or candidate tag exists after that failure" bash -c '! [ -e "$1" ] && ! [ -e "$2" ]' _ "$(imgf "$SVC")" "$(imgf "$CAND")"

SMOKE_MODE=links
pod_reset; seed "$SVC" OLDID
BUILD_FAIL=1 rc_is "promote: build failure -> function fails, service tag untouched" 1 bcp 1
check "promote: build failure leaves the old image, no candidate, no retag" bash -c '[ "$(cat "$1")" = OLDID ] && ! [ -e "$2" ] && ! grep -q "^tag " "$3"' _ "$(imgf "$SVC")" "$(imgf "$CAND")" "$ST/calls.log"
pod_reset; seed "$SVC" OLDID
rc_is "promote: an existing service image without --rebuild is checked, not rebuilt" 0 bcp 0
check "promote: nothing was built or retagged, and the service image was the one checked" bash -c '! grep -q "^build \|^tag " "$1" && grep -q "^run-image $2\$" "$1"' _ "$ST/calls.log" "$SVC"

# the smoke container keeps its isolation flags: the fake podman fails (97) when one is missing
pod_reset; seed "$SVC" OLDID
rc_is "smoke container: with every isolation flag present the check passes" 0 smoke_with_lib "$L/lib.sh" "$SVC" 3.11.9 3.12.4 3.13.1
for flag in '--network none' '--read-only' '--cap-drop ALL' '--tmpfs /tmp:rw,nosuid,nodev,size=64m,mode=1777' '--pull=never'; do
    mkdir -p "$T/libmut"
    sed "/^smoke_python_links()/,/^}/ s# $flag##" "$L/lib.sh" >"$T/libmut/lib.sh"
    if cmp -s "$L/lib.sh" "$T/libmut/lib.sh"; then bad "mutation for flag '$flag' did not change lib.sh"; continue; fi
    pod_reset; seed "$SVC" OLDID
    check_not "smoke container: guard bites when '$flag' is dropped" smoke_with_lib "$T/libmut/lib.sh" "$SVC" 3.11.9 3.12.4 3.13.1
done
# argument forwarding: the image and each version are used exactly as given
pod_reset; seed "$SVC" OLDID
rc_is "smoke args: versions in the wrong order fail" 1 smoke_with_lib "$L/lib.sh" "$SVC" 3.12.4 3.11.9 3.13.1
rc_is "smoke args: an image that does not exist is refused" 1 smoke_with_lib "$L/lib.sh" localhost/nope:1 3.11.9 3.12.4 3.13.1
pod_reset; seed "$SVC" OLDID; seed "localhost/other:9" OTHER
smoke_with_lib "$L/lib.sh" localhost/other:9 3.11.9 3.12.4 3.13.1 >/dev/null 2>&1
check "smoke args: the image named is the image run" bash -c 'grep -q "^run-image localhost/other:9\$" "$1" && ! grep -q "^run-image $2\$" "$1"' _ "$ST/calls.log" "$SVC"
# 05: builds under the candidate tag and goes through the function
wired_candidate() { grep -q 'build_check_promote "\$IMAGE_TAG" "\$CAND"' "$1" && grep -q -- '-t "\$CAND"' "$1" && ! grep -q -- '-t "\$IMAGE_TAG"' "$1"; }
check "05: builds under a candidate tag and promotes through build_check_promote" wired_candidate "$L/05-build-image.sh"
sed 's/-t "\$CAND"/-t "$IMAGE_TAG"/' "$L/05-build-image.sh" >"$T/05-direct"
check_not "05: guard bites on a copy that builds straight into the service tag" wired_candidate "$T/05-direct"

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
