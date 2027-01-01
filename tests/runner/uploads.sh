#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Tests for upload admission, realistic checkout archives, the admission settings file and the
# installer's apply mode. Plain bash; nothing here changes the machine it runs on: the entrypoint runs
# against a private base directory with stubs first on PATH, and the installer runs against a private
# root directory with a `sudo` stub that only ever touches that directory.
#
#   bash tests/runner/uploads.sh                     run these tests alone
#   RUNNER_DIR=/path/to/copy bash tests/runner/uploads.sh    run against another copy (revert proofs)
#
# tests/runner/run.sh runs this script too and counts its results. Exit 0 when every test passes.

set -u
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd -- "$HERE/../.." && pwd)"
RUNNER_DIR="${RUNNER_DIR:-$REPO/bladerunner/runner}"
L="$RUNNER_DIR/laptop"
# shellcheck source=common.sh
. "$HERE/common.sh"

EXTRACT="$RUNNER_DIR/ra-archive-extract"
EP_PROD="$RUNNER_DIR/ra-runner-entrypoint"
GIB=$((1024 * 1024 * 1024))
CEILING=$((4 * GIB))

# ---- the entrypoint under test -------------------------------------------------------------------------
# The entrypoint trusts its settings only when root owns them. The copy redirects the defaults marker
# and keeps fixture settings from the environment. A `stat` stub reports root as the owner
# of everything (TEST_NONROOT_PATH names the one path that keeps its real owner). Directories outside
# the temp directory report mode 755 so the machine's own layout cannot fail the trust check.
TRUST="$T/trust/etc/ra-runner"
mkdir -p "$TRUST" "$T/stub"
chmod 0755 "$T" "$T/trust" "$T/trust/etc" "$TRUST"
: >"$TRUST/admission.defaults"
chmod 0644 "$TRUST/admission.defaults"
EP="$T/entrypoint"
# Admission uses absolute tools. Route stat through the existing ownership stub.
for tool in realpath dirname ls grep getent id env awk cut; do ln -s "/usr/bin/$tool" "$T/stub/$tool"; done
# Only the copy keeps fixture settings and skips the host configuration.
sed -e '/# seam:settings$/c\HOST_SETTINGS=()' -e '/# seam:admission$/c\ADMISSION_CONFIG="${RA_ADMISSION_CONFIG:-/etc/ra-runner/admission.conf}"' \
    -e "s|/etc/ra-runner.conf|$T/no-host.conf|g" \
    -e "s|^BIN=.*\$|BIN=$T/stub|" -e "s|/etc/ra-runner/admission.defaults|$TRUST/admission.defaults|" "$EP_PROD" >"$EP"
grep -qxF 'HOST_SETTINGS=()' "$EP" || { bad "entrypoint: missing settings seam"; exit 1; }
grep -qxF 'ADMISSION_CONFIG="${RA_ADMISSION_CONFIG:-/etc/ra-runner/admission.conf}"' "$EP" || { bad "entrypoint: missing admission seam"; exit 1; }
chmod +x "$EP"
cat >"$T/stub/stat" <<EOF
#!/bin/sh
last=
for arg do last="\$arg"; done
# The 04 source-trust check reads owner and mode together; outside the temp directory that is this user, 755.
if [ "\$1" = -c ] && [ "\$2" = '%u %a' ]; then
  case "\$last" in "$T"|"$T"/*) ;; *) echo "\$(/usr/bin/id -u) 755"; exit 0 ;; esac
fi
if [ "\$1" = -c ] && [ "\$2" = %u ]; then
  [ "\$last" = "\${TEST_NONROOT_PATH:-/path/that/cannot/match}" ] || { echo 0; exit 0; }
fi
if [ "\$1" = -c ] && [ "\$2" = %a ]; then
  case "\$last" in "$T"|"$T"/*) ;; *) echo 755; exit 0 ;; esac
fi
exec /usr/bin/stat "\$@"
EOF
# Uploads read their archive with `head`. With STALL_HEAD=1 the stub waits for a release file first,
# which holds an upload open after it was admitted and reserved. The loop also ends when the temp
# directory is removed, so a killed test run leaves no helper behind.
cat >"$T/stub/head" <<EOF
#!/bin/sh
[ -z "\${HEAD_LOG:-}" ] || printf '%s\n' "\$*" >>"\$HEAD_LOG"
if [ "\${STALL_HEAD:-0}" = 1 ]; then
  while [ ! -e "\${STALL_RELEASE:?}" ] && [ -d "$T" ]; do sleep 0.05; done
fi
exec /usr/bin/head "\$@"
EOF
# podman: logs each call. With STALL_PODMAN=1 a `run` call waits for a release file, which keeps a job
# (and its admission record) alive.
cat >"$T/stub/podman" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >>"$T/podman.log"
if [ "\${STALL_PODMAN:-0}" = 1 ] && [ "\$1" = run ]; then
  while [ ! -e "\${STALL_RELEASE:?}" ] && [ -d "$T" ]; do sleep 0.05; done
fi
exit 0
EOF
: >"$T/podman.log"
# The real timeout, named here so that a stub earlier on an inherited PATH cannot stand in for it.
printf '#!/bin/sh\nexec /usr/bin/timeout "$@"\n' >"$T/stub/timeout"
chmod +x "$T/stub/stat" "$T/stub/head" "$T/stub/podman" "$T/stub/timeout"
export PATH="$T/stub:$PATH"
export RA_ARCHIVE_EXTRACT="$EXTRACT"
# Nothing inherited may set the caps: every test below names its own settings.
unset RA_MAX_ACTIVE_JOBS RA_MAX_ACTIVE_BYTES RA_BASE RA_ADMISSION_CONFIG

NOCONFIG="$T/no-such-admission.conf"
# ep BASE CONFIG REQUEST...   run one request; CONFIG is a settings file or $NOCONFIG for the defaults
ep() {
    local base="$1" config="$2"
    shift 2
    env RA_BASE="$base" RA_ADMISSION_CONFIG="$config" SSH_ORIGINAL_COMMAND="$*" bash "$EP"
}
new_base() { mkdir -p "$T/$1/jobs"; printf '%s\n' "$T/$1"; }
write_config() { # FILE, lines on stdin
    cat >"$1"
    chmod 0644 "$1"
}

# ======================= a normal checkout must be accepted ===============================================
# Shaped like a real repository worktree: a .git FILE (what `git worktree add` leaves), dot
# directories, nested source, an executable, an empty file, a name with a space, and files on both sides
# of the extractor's 1 MiB copy chunk. The live runner refused every checkout holding one file larger
# than 1 MiB.
CHECKOUT="$T/checkout"
mkdir -p "$CHECKOUT/.github/workflows" "$CHECKOUT/src/pkg/sub" "$CHECKOUT/media" "$CHECKOUT/docs/empty-dir" "$CHECKOUT/scripts"
printf 'gitdir: /srv/example/repo/.git/worktrees/checkout\n' >"$CHECKOUT/.git"
printf 'name: ci\non: [push]\n' >"$CHECKOUT/.github/workflows/ci.yml"
printf '*.pyc\n' >"$CHECKOUT/.gitignore"
printf '# Example\n' >"$CHECKOUT/README.md"
printf '"""Example package."""\n' >"$CHECKOUT/src/pkg/__init__.py"
: >"$CHECKOUT/src/pkg/sub/py.typed"
printf 'notes\n' >"$CHECKOUT/docs/release notes.md"
printf '#!/bin/sh\necho ok\n' >"$CHECKOUT/scripts/check.sh"
chmod 0755 "$CHECKOUT/scripts/check.sh"
python3 -I - "$CHECKOUT/media" <<'PY'
import pathlib, sys
media = pathlib.Path(sys.argv[1])
chunk = 1024 * 1024
for name, size in (("one-chunk.bin", chunk), ("one-chunk-plus-one.bin", chunk + 1),
                   ("screenshot.png", 3 * chunk + 12345), ("just-under.bin", chunk - 1)):
    (media / name).write_bytes(bytes((n * 31 + size) % 251 for n in range(4096)) * (size // 4096) + b"x" * (size % 4096))
PY
# The client stages the tree without the top-level .git entry and sends `tar -C STAGE -cf - .`.
CLIENT_STAGE="$T/client-stage"
mkdir "$CLIENT_STAGE"
(cd "$CHECKOUT" && tar -cf - --exclude=./.git .) | tar -C "$CLIENT_STAGE" -xf -
tar -C "$CLIENT_STAGE" -cf "$T/checkout-client.tar" .
# The same tree with the .git file left in, as a plain `tar -cf - .` of the worktree would send it.
tar -C "$CHECKOUT" -cf "$T/checkout-with-git-file.tar" .
CHECKOUT_BYTES="$(find "$CHECKOUT" -type f ! -path "$CHECKOUT/.git" -printf '%s\n' | awk '{ total += $1 } END { print total }')"

for kind in client with-git-file; do
    rm -rf "$T/extracted"; mkdir "$T/extracted"
    rc_is "extract: a normal checkout ($kind) is accepted" 0 "$EXTRACT" "$T/checkout-$kind.tar" "$T/extracted"
    case "$kind" in
    client) check "extract: the client checkout comes out identical" diff -r "$CLIENT_STAGE" "$T/extracted" ;;
    *) check "extract: the checkout with its .git file comes out identical" diff -r "$CHECKOUT" "$T/extracted" ;;
    esac
done
check "extract: the .git file is an ordinary regular file after extraction" bash -c '[ -f "$1/.git" ] && [ ! -L "$1/.git" ] && grep -q "^gitdir: " "$1/.git"' _ "$T/extracted"
check "extract: files of 1 MiB and more keep every byte" cmp "$CHECKOUT/media/screenshot.png" "$T/extracted/media/screenshot.png"
check "extract: an executable stays executable and nothing else becomes one" bash -c '[ "$(stat -c %a "$1/scripts/check.sh")" = 755 ] && [ "$(stat -c %a "$1/README.md")" = 644 ]' _ "$T/extracted"
# Directories are 0700: the job container runs as the same uid (--userns=keep-id, no USER line), so the owner
# alone needs access. Every extracted directory, explicit or created on the way, has exactly this mode.
check "extract: every extracted directory is exactly mode 700" bash -c 'n=0; while IFS= read -r d; do n=$((n+1)); [ "$(stat -c %a "$d")" = 700 ] || exit 1; done < <(find "$1" -mindepth 1 -type d); [ "$n" -ge 2 ]' _ "$T/extracted"
check "extract: an empty directory and an empty file survive" bash -c '[ -d "$1/docs/empty-dir" ] && [ -f "$1/src/pkg/sub/py.typed" ] && [ ! -s "$1/src/pkg/sub/py.typed" ]' _ "$T/extracted"
rm -rf "$T/extracted"; mkdir "$T/extracted"
OUT="$("$EXTRACT" "$T/checkout-client.tar" "$T/extracted" 2>&1)"
if [ "$(sed -n 2p <<<"$OUT")" = "$CHECKOUT_BYTES" ]; then ok "extract: reported byte count is the checkout's real size"; else bad "extract: reported byte count is the checkout's real size (got: $OUT, wanted $CHECKOUT_BYTES)"; fi

# The optional third argument lowers the total cap and can never raise it.
rm -rf "$T/extracted"; mkdir "$T/extracted"
rc_is "extract: a limit of exactly the checkout size is enough" 0 "$EXTRACT" "$T/checkout-client.tar" "$T/extracted" "$CHECKOUT_BYTES"
rm -rf "$T/extracted"; mkdir "$T/extracted"
rc_is "extract: a limit one byte under the checkout size is refused" 2 "$EXTRACT" "$T/checkout-client.tar" "$T/extracted" "$((CHECKOUT_BYTES - 1))"

# A pre-existing non-empty destination directory must be refused without deleting its contents.
NONEMPTY="$T/nonempty-dest"
mkdir -p "$NONEMPTY/nested"
printf 'keep-me\n' >"$NONEMPTY/sentinel.txt"
printf 'keep-nested\n' >"$NONEMPTY/nested/data.txt"
rc_is "extract: pre-existing non-empty destination is refused" 2 "$EXTRACT" "$T/checkout-client.tar" "$NONEMPTY"
check "extract: refused non-empty destination and sentinel survive untouched" bash -c '[ -d "$1" ] && [ -f "$1/sentinel.txt" ] && [ "$(cat "$1/sentinel.txt")" = keep-me ] && [ "$(cat "$1/nested/data.txt")" = keep-nested ]' _ "$NONEMPTY"
check "extract: a refused checkout leaves nothing behind" test ! -e "$T/extracted"
for badlimit in -1 1e9 0x10 '' ' 5' 1234567890123; do
    rm -rf "$T/extracted"; mkdir "$T/extracted"
    rc_is "extract: limit argument '$badlimit' is refused" 2 "$EXTRACT" "$T/checkout-client.tar" "$T/extracted" "$badlimit"
done
check "extract: a huge limit argument cannot raise the fixed cap" python3 -I -B - "$EXTRACT" "$T/checkout-client.tar" "$T/extracted-capped" <<'PY'
import importlib.machinery, importlib.util, os, sys
loader = importlib.machinery.SourceFileLoader("archive_extract_cap", sys.argv[1])
module = importlib.util.module_from_spec(importlib.util.spec_from_loader("archive_extract_cap", loader))
loader.exec_module(module)
module.MAX_TOTAL = 1000
os.mkdir(sys.argv[3])
module.sys.argv = [sys.argv[1], sys.argv[2], sys.argv[3], "99999999999"]
sys.stderr = open(os.devnull, "w")
raise SystemExit(0 if module.main() == 2 else 1)
PY

# Hostile members inside the same realistic tree are still refused, and the whole upload with them.
python3 -I - "$CLIENT_STAGE" "$T/hostile" <<'PY'
import io, pathlib, sys, tarfile
stage, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
out.mkdir()
def build(label, extra):
    with tarfile.open(out / f"{label}.tar", "w") as archive:
        archive.add(stage, arcname=".")
        item = tarfile.TarInfo(extra["name"])
        item.type = extra.get("type", tarfile.REGTYPE)
        item.linkname = extra.get("link", "")
        item.mode = extra.get("mode", 0o644)
        data = extra.get("data", b"")
        item.size = len(data)
        archive.addfile(item, io.BytesIO(data))
build("symlink-out", {"name": "./src/pkg/escape", "type": tarfile.SYMTYPE, "link": "../../../../etc/passwd"})
build("symlink-absolute", {"name": "./media/link", "type": tarfile.SYMTYPE, "link": "/etc/passwd"})
build("symlink-inward", {"name": "./media/link", "type": tarfile.SYMTYPE, "link": "screenshot.png"})
build("hardlink", {"name": "./media/hard", "type": tarfile.LNKTYPE, "link": "./README.md"})
build("absolute-path", {"name": "/tmp/ra-absolute", "data": b"x"})
build("dotdot-path", {"name": "./src/../../ra-dotdot", "data": b"x"})
build("char-device", {"name": "./media/null", "type": tarfile.CHRTYPE})
build("block-device", {"name": "./media/disk", "type": tarfile.BLKTYPE})
build("fifo", {"name": "./media/pipe", "type": tarfile.FIFOTYPE})
build("setuid", {"name": "./scripts/suid", "mode": 0o4755, "data": b"x"})
build("replaces-a-file", {"name": "./README.md", "data": b"second copy"})
PY
for hostile in symlink-out symlink-absolute symlink-inward hardlink absolute-path dotdot-path char-device block-device fifo setuid replaces-a-file; do
    rm -rf "$T/extracted"; mkdir "$T/extracted"
    rc_is "extract: checkout with a hostile member ($hostile) is refused" 2 "$EXTRACT" "$T/hostile/$hostile.tar" "$T/extracted"
    check "extract: nothing of the $hostile upload is left" test ! -e "$T/extracted"
done
check "extract: no hostile member wrote outside the destination" bash -c '[ ! -e /tmp/ra-absolute ] && [ ! -e "$1/ra-dotdot" ] && [ ! -e "$1/../ra-dotdot" ]' _ "$T"
# A sparse member claims a huge size in a tiny archive; the size caps still catch it next to big files.
mkdir "$T/sparse-src"
cp "$CHECKOUT/media/screenshot.png" "$T/sparse-src/screenshot.png"
truncate -s $((3 * GIB)) "$T/sparse-src/huge"
tar -S -C "$T/sparse-src" -cf "$T/hostile/sparse-3g.tar" screenshot.png huge
rm -rf "$T/extracted"; mkdir "$T/extracted"
rc_is "extract: a 3 GiB sparse member beside a normal large file is refused" 2 "$EXTRACT" "$T/hostile/sparse-3g.tar" "$T/extracted"

# ======================= uploads through the entrypoint ====================================================
PUTBASE="$(new_base put-base)"
rc_is "put: a normal checkout upload is accepted" 0 ep "$PUTBASE" "$NOCONFIG" put a000000000000001 <"$T/checkout-client.tar"
check "put: the published job holds the identical checkout" diff -r "$CLIENT_STAGE" "$PUTBASE/jobs/a000000000000001/src"
check "put: a finished upload leaves no reservation and no staging" bash -c '[ -z "$(ls -A "$1/locks/reservations")" ] && [ -z "$(ls -A "$1/staging")" ]' _ "$PUTBASE"

TAR_BYTES="$(stat -c %s "$T/checkout-client.tar")"
rc_is "put: an upload that declares its exact size is accepted" 0 ep "$PUTBASE" "$NOCONFIG" put a000000000000002 "$TAR_BYTES" <"$T/checkout-client.tar"
check "put: the declared upload holds the identical checkout" diff -r "$CLIENT_STAGE" "$PUTBASE/jobs/a000000000000002/src"
rc_is "put: more bytes than declared is refused" 2 ep "$PUTBASE" "$NOCONFIG" put a000000000000003 "$((TAR_BYTES - 1))" <"$T/checkout-client.tar"
case "$OUT" in *"larger than its declared size"*) ok "put: the over-declared refusal says why" ;; *) bad "put: the over-declared refusal says why ($OUT)" ;; esac
rc_is "put: fewer bytes than declared is refused" 2 ep "$PUTBASE" "$NOCONFIG" put a000000000000004 "$((TAR_BYTES + 1))" <"$T/checkout-client.tar"
case "$OUT" in *"smaller than its declared size"*) ok "put: the under-declared refusal says why" ;; *) bad "put: the under-declared refusal says why ($OUT)" ;; esac
for baddecl in 0 007 12ab 2147483649 99999999999999999999 '5 6'; do
    rc_is "put: declared size '$baddecl' is refused" 2 ep "$PUTBASE" "$NOCONFIG" put a000000000000005 $baddecl <"$T/checkout-client.tar"
done
check "put: refused uploads leave no job, staging or reservation" bash -c 'for id in 3 4 5; do for d in jobs staging locks/reservations; do [ ! -e "$1/$d/a00000000000000$id" ] || exit 1; done; done' _ "$PUTBASE"

# A declared size buys a smaller reservation, so it is binding. Declared 1 MiB, sent about 6 MiB: the
# upload is refused, never more than the declared bytes (plus the one-byte probe that detects the
# excess) are read from the client, and the small reservation is released.
LIEBASE="$(new_base lie-base)"
: >"$T/lie-head.log"
rc_is "put: declaring 1 MiB and sending a larger archive is refused" 2 env HEAD_LOG="$T/lie-head.log" RA_BASE="$LIEBASE" RA_ADMISSION_CONFIG="$NOCONFIG" SSH_ORIGINAL_COMMAND='put a100000000000001 1048576' bash "$EP" <"$T/checkout-client.tar"
case "$OUT" in "ra-runner: refused: archive is larger than its declared size") ok "put: the refusal names the declared size" ;; *) bad "put: the refusal names the declared size ($OUT)" ;; esac
check "put: the archive really is larger than 3 MiB" test "$TAR_BYTES" -gt 3145728
check "put: streaming read exactly the declared bytes and then one probe byte" bash -c '[ "$(awk "{ total += \$2 } END { print total }" "$1")" -eq 1048577 ] && [ "$(tail -n 1 "$1")" = "-c 1" ]' _ "$T/lie-head.log"
check "put: the refused upload released its reservation and left no staging or job" bash -c '[ -z "$(ls -A "$1/locks/reservations")" ] && [ -z "$(ls -A "$1/staging")" ] && [ -z "$(ls -A "$1/jobs")" ]' _ "$LIEBASE"
rc_is "put: the honest size passes on the same base" 0 ep "$LIEBASE" "$NOCONFIG" put a100000000000001 "$TAR_BYTES" <"$T/checkout-client.tar"
# A small archive can also hold a sparse member that expands far past its reservation: extraction may
# write only what the reservation has left after the tar itself.
mkdir "$T/sparse-small"; truncate -s $((200 * 1024 * 1024)) "$T/sparse-small/hole"
tar -S -C "$T/sparse-small" -cf "$T/sparse-small.tar" hole
SPARSE_BYTES="$(stat -c %s "$T/sparse-small.tar")"
check "put: the sparse archive is small and its member is not" bash -c '[ "$1" -lt 1048576 ]' _ "$SPARSE_BYTES"
rc_is "put: a declared small archive that expands past its reservation is refused" 2 ep "$LIEBASE" "$NOCONFIG" put a100000000000002 "$SPARSE_BYTES" <"$T/sparse-small.tar"
check "put: the expanding upload left no reservation, staging or job" bash -c '[ -z "$(ls -A "$1/locks/reservations")" ] && [ -z "$(ls -A "$1/staging")" ] && [ ! -e "$1/jobs/a100000000000002" ]' _ "$LIEBASE"
rc_is "put: the same sparse archive without a declared size fits the ceiling" 0 ep "$LIEBASE" "$NOCONFIG" put a100000000000002 <"$T/sparse-small.tar"
# The guard bites: a copy that streams up to the fixed cap whatever was declared accepts the lie.
NOBIND="$T/entrypoint-declared-not-binding"
sed 's/^        tar_limit=\$declared$/        :/; s/\[ -z "\$declared" \] || \[ "\$size" -eq "\$declared" \] || die "refused: archive is smaller than its declared size"/true/' "$EP" >"$NOBIND"; chmod +x "$NOBIND"
check "put: the not-binding copy differs from the entrypoint in exactly two lines" bash -c '[ "$(diff "$1" "$2" | grep -c "^<")" -eq 2 ]' _ "$EP" "$NOBIND"
rc_is "put: without the binding the same lie is accepted" 0 env RA_BASE="$LIEBASE" RA_ADMISSION_CONFIG="$NOCONFIG" SSH_ORIGINAL_COMMAND='put a100000000000003 1048576' bash "$NOBIND" <"$T/checkout-client.tar"
check "put: without the binding a job several times its declared size is published" bash -c '[ "$(du -sb "$1" | cut -f1)" -gt 3145728 ]' _ "$LIEBASE/jobs/a100000000000003"

# A held upload shows what it reserved. Undeclared: the ceiling. Declared: twice the tar plus 64 MiB.
hold_put() { # BASE CONFIG RELEASE OUTFILE ID [BYTES]   starts a put that stays open until RELEASE exists
    local base="$1" config="$2" release="$3" outfile="$4"
    shift 4
    env STALL_HEAD=1 STALL_RELEASE="$release" RA_BASE="$base" RA_ADMISSION_CONFIG="$config" \
        SSH_ORIGINAL_COMMAND="put $*" bash "$EP" <"$T/checkout-client.tar" >"$outfile" 2>&1 &
    HELD_PID=$!
}
# held_or_done FILE PID: the reservation exists, or the upload already ended (so a refusal is noticed
# at once instead of after the whole wait).
held_or_done() { [ -s "$1" ] || ! kill -0 "$2" 2>/dev/null; }
CLAIMBASE="$(new_base claim-base)"
hold_put "$CLAIMBASE" "$NOCONFIG" "$T/claim-release" "$T/claim-1.out" b000000000000001
wait_until "$RA_TEST_WAIT" held_or_done "$CLAIMBASE/locks/reservations/b000000000000001" "$HELD_PID"
check "put: an upload without a declared size reserves the ceiling" bash -c '[ "$(cat "$1")" = "$2" ]' _ "$CLAIMBASE/locks/reservations/b000000000000001" "$CEILING"
hold_put "$CLAIMBASE" "$NOCONFIG" "$T/claim-release" "$T/claim-2.out" b000000000000002 "$TAR_BYTES"
wait_until "$RA_TEST_WAIT" held_or_done "$CLAIMBASE/locks/reservations/b000000000000002" "$HELD_PID"
check "put: a declared upload reserves twice its size plus 64 MiB" bash -c '[ "$(cat "$1")" = "$2" ]' _ "$CLAIMBASE/locks/reservations/b000000000000002" "$((2 * TAR_BYTES + 64 * 1024 * 1024))"
# With a cap far below one ceiling, only uploads that declare their size fit.
write_config "$T/small-cap.conf" <<<"RA_MAX_ACTIVE_BYTES=$((5 * GIB))"
rc_is "put: under a cap of ceiling plus 1 GiB a second undeclared upload is refused" 75 ep "$CLAIMBASE" "$T/small-cap.conf" put b000000000000003 <"$T/checkout-client.tar"
case "$OUT" in "ra-runner: busy: aggregate byte cap of $((5 * GIB)) reached") ok "put: the refusal names the aggregate byte cap" ;; *) bad "put: the refusal names the aggregate byte cap ($OUT)" ;; esac
rc_is "put: under the same cap a declared upload still fits" 0 ep "$CLAIMBASE" "$T/small-cap.conf" put b000000000000004 "$TAR_BYTES" <"$T/checkout-client.tar"
touch "$T/claim-release"
wait

# ======================= ten uploads at once ===============================================================
# The live runner admitted two uploads and refused the third: each reserved 4 GiB of an 8 GiB cap.
# Ten uploads are held open here, each admitted while all earlier ones are still in flight, with the
# compiled defaults and nothing else. They start one after another so that no upload waits on the
# others for the short reservation lock; all ten are in flight together before any is released.
TENBASE="$(new_base ten-base)"
ten_pids=()
for n in 1 2 3 4 5 6 7 8 9 10; do
    printf -v id 'c%015x' "$n"
    hold_put "$TENBASE" "$NOCONFIG" "$T/ten-release" "$T/ten-$n.out" "$id"
    ten_pids+=("$HELD_PID")
    wait_until "$RA_TEST_WAIT" held_or_done "$TENBASE/locks/reservations/$id" "$HELD_PID"
done
ten_state() { # prints "RESERVATIONS ALIVE STAGED"
    local alive=0 pid
    for pid in "${ten_pids[@]}"; do if kill -0 "$pid" 2>/dev/null; then alive=$((alive + 1)); fi; done
    printf '%s %s %s\n' "$(find "$TENBASE/locks/reservations" -mindepth 1 -type f | wc -l)" "$alive" \
        "$(find "$TENBASE/staging" -mindepth 1 -maxdepth 1 -type d | wc -l)"
}
# The staging directory appears a moment after the reservation; wait for the tenth one (or for an
# upload to end early, which the assertion below then reports).
ten_settled() { local state; state="$(ten_state)"; [ "$state" = "10 10 10" ] || [ "${state#* }" != "10 ${state##* }" ]; }
wait_until "$RA_TEST_WAIT" ten_settled
STATE="$(ten_state)"
if [ "$STATE" = "10 10 10" ]; then ok "admission: ten simultaneous uploads are admitted with the default settings"; else
    bad "admission: ten simultaneous uploads are admitted with the default settings (reservations, running, staged: $STATE)"
    cat "$T"/ten-*.out | sort | uniq -c | sed 's/^/  | /'
fi
check "admission: each of the ten holds one ceiling-sized reservation" bash -c '[ "$(cat "$1"/locks/reservations/* | sort -u)" = "$2" ] && [ "$(cat "$1"/locks/reservations/* | wc -l)" -eq 10 ]' _ "$TENBASE" "$CEILING"
check "admission: none of the ten is published while it is still uploading" bash -c '[ -z "$(ls -A "$1/jobs")" ]' _ "$TENBASE"

# The eleventh, three ways, all while the ten are still held.
# 1. An aggregate cap of exactly ten ceilings is full: refused, and the refusal names that cap.
write_config "$T/ten-ceilings.conf" <<<"RA_MAX_ACTIVE_BYTES=$((10 * CEILING))"
rc_is "admission: the eleventh upload is refused when ten ceilings fill the aggregate cap" 75 ep "$TENBASE" "$T/ten-ceilings.conf" put c00000000000000b <"$T/checkout-client.tar"
case "$OUT" in "ra-runner: busy: aggregate byte cap of $((10 * CEILING)) reached") ok "admission: the eleventh is refused for the aggregate byte cap, by name and value" ;; *) bad "admission: the eleventh is refused for the aggregate byte cap, by name and value ($OUT)" ;; esac
# One more byte of cap than ten ceilings plus one more ceiling, and the same request is admitted: the
# refusal above came from the cap arithmetic and nothing else.
write_config "$T/eleven-ceilings.conf" <<<"RA_MAX_ACTIVE_BYTES=$((11 * CEILING))"
rc_is "admission: with room for an eleventh ceiling the same upload is admitted" 0 ep "$TENBASE" "$T/eleven-ceilings.conf" put c00000000000000b <"$T/checkout-client.tar"
rc_is "admission: the admitted eleventh is removed again" 0 ep "$TENBASE" "$NOCONFIG" rm c00000000000000b
# 2. An active-job cap of ten is full: refused, and the refusal names that cap instead.
write_config "$T/ten-jobs.conf" <<<"RA_MAX_ACTIVE_JOBS=10"
rc_is "admission: the eleventh upload is refused when the active-job cap is ten" 75 ep "$TENBASE" "$T/ten-jobs.conf" put c00000000000000c <"$T/checkout-client.tar"
case "$OUT" in "ra-runner: busy: active-job cap of 10 reached") ok "admission: the eleventh is refused for the active-job cap, by name and value" ;; *) bad "admission: the eleventh is refused for the active-job cap, by name and value ($OUT)" ;; esac
# 3. The old compiled default of 8 GiB refuses it too. This is the guard for the default itself: a copy
# of the entrypoint with the old value is refused where the real one, just above, admitted.
OLD_DEFAULT="$T/entrypoint-old-byte-default"
sed 's/RA_MAX_ACTIVE_BYTES:-85899345920/RA_MAX_ACTIVE_BYTES:-8589934592/' "$EP" >"$OLD_DEFAULT"; chmod +x "$OLD_DEFAULT"
check "admission: the old-default copy really carries the old default" grep -q 'RA_MAX_ACTIVE_BYTES:-8589934592}' "$OLD_DEFAULT"
rc_is "admission: the old 8 GiB default refuses an upload beside ten held ones" 75 env RA_BASE="$TENBASE" RA_ADMISSION_CONFIG="$NOCONFIG" SSH_ORIGINAL_COMMAND='put c00000000000000d' bash "$OLD_DEFAULT" <"$T/checkout-client.tar"
check "admission: all ten uploads are still held after the refusals" bash -c '[ "$1" = "10 10 10" ]' _ "$(ten_state)"
touch "$T/ten-release"
ten_failed=0
for pid in "${ten_pids[@]}"; do wait "$pid" || ten_failed=$((ten_failed + 1)); done
if [ "$ten_failed" -eq 0 ]; then ok "admission: all ten uploads finish successfully once released"; else bad "admission: all ten uploads finish successfully once released ($ten_failed failed)"; cat "$T"/ten-*.out | sort | uniq -c | sed 's/^/  | /'; fi
check "admission: ten jobs are published and every reservation is returned" bash -c '[ "$(find "$1/jobs" -mindepth 1 -maxdepth 1 -type d | wc -l)" -eq 10 ] && [ -z "$(ls -A "$1/locks/reservations")" ] && [ -z "$(ls -A "$1/staging")" ]' _ "$TENBASE"
check "admission: a published job holds the identical checkout" diff -r "$CLIENT_STAGE" "$TENBASE/jobs/c000000000000007/src"

# ======================= the settings file ==================================================================
CONFBASE="$(new_base conf-base)"
write_config "$T/full.conf" <<'EOF'
RA_MAX_JOBS=10
RA_MEM_BUDGET_MB=81920
RA_CPU_BUDGET=16
RA_LOAD_GUARD=0
RA_TMPFS_MB=1024
RA_MAX_ACTIVE_JOBS=32
RA_MAX_ACTIVE_BYTES=85899345920
RA_UPLOAD_CLAIM_BYTES=4294967296
EOF
rc_is "config: a file with every key at its default is accepted" 0 ep "$CONFBASE" "$T/full.conf" ping
for good in RA_MAX_ACTIVE_JOBS=1 RA_MAX_ACTIVE_JOBS=1000 RA_MAX_ACTIVE_BYTES=134217728 RA_MAX_ACTIVE_BYTES=1125899906842624 RA_UPLOAD_CLAIM_BYTES=134217728 RA_UPLOAD_CLAIM_BYTES=4294967296; do
    write_config "$T/edge.conf" <<<"$good"
    rc_is "config: $good is inside the range" 0 ep "$CONFBASE" "$T/edge.conf" ping
done
for badline in RA_MAX_ACTIVE_JOBS=0 RA_MAX_ACTIVE_JOBS=1001 RA_MAX_ACTIVE_JOBS=05 RA_MAX_ACTIVE_JOBS=1.5 RA_MAX_ACTIVE_JOBS= \
    RA_MAX_ACTIVE_BYTES=134217727 RA_MAX_ACTIVE_BYTES=1125899906842625 RA_MAX_ACTIVE_BYTES=0134217728 RA_MAX_ACTIVE_BYTES=99999999999999999999 \
    RA_UPLOAD_CLAIM_BYTES=134217727 RA_UPLOAD_CLAIM_BYTES=4294967297 RA_UPLOAD_CLAIM_BYTES=04294967296 RA_UPLOAD_CLAIM_BYTES=4g \
    RA_UPLOAD_CLAIM=4294967296 RA_MAX_ACTIVE=5 'RA_MAX_ACTIVE_JOBS = 5' 'ra_max_active_jobs=5' '# RA_MAX_ACTIVE_JOBS=5' \
    $'RA_MAX_ACTIVE_JOBS=5\nRA_MAX_ACTIVE_JOBS=5' $'RA_MAX_ACTIVE_BYTES=134217728\nRA_MAX_ACTIVE_BYTES=134217729' $'RA_UPLOAD_CLAIM_BYTES=134217728\n\nRA_MAX_JOBS=10'; do
    write_config "$T/bad.conf" <<<"$badline"
    rc_is "config: '${badline//$'\n'/ + }' is refused" 2 ep "$CONFBASE" "$T/bad.conf" ping
    case "$OUT" in "ra-runner: refused: invalid admission config") ;; *) bad "config: the refusal of '${badline//$'\n'/ + }' is the one fixed line ($OUT)" ;; esac
done

# Each key takes effect, and the settings file wins over a value inherited from /etc/ra-runner.conf.
mkdir -p "$CONFBASE/jobs/d000000000000001/src"
write_config "$T/one-job.conf" <<<"RA_MAX_ACTIVE_JOBS=1"
rc_is "config: RA_MAX_ACTIVE_JOBS=1 refuses an upload beside one retained job" 75 env RA_MAX_ACTIVE_JOBS=9 RA_BASE="$CONFBASE" RA_ADMISSION_CONFIG="$T/one-job.conf" SSH_ORIGINAL_COMMAND='put d000000000000002' bash "$EP" <"$T/checkout-client.tar"
case "$OUT" in "ra-runner: busy: active-job cap of 1 reached") ok "config: the settings file wins over the inherited active-job cap" ;; *) bad "config: the settings file wins over the inherited active-job cap ($OUT)" ;; esac
write_config "$T/two-jobs.conf" <<<"RA_MAX_ACTIVE_JOBS=2"
rc_is "config: RA_MAX_ACTIVE_JOBS=2 admits the same upload" 0 env RA_MAX_ACTIVE_JOBS=1 RA_BASE="$CONFBASE" RA_ADMISSION_CONFIG="$T/two-jobs.conf" SSH_ORIGINAL_COMMAND='put d000000000000002' bash "$EP" <"$T/checkout-client.tar"
write_config "$T/low-ceiling.conf" <<<"RA_UPLOAD_CLAIM_BYTES=134217728"
LOWBASE="$(new_base low-ceiling-base)"
hold_put "$LOWBASE" "$T/low-ceiling.conf" "$T/low-release" "$T/low.out" d000000000000003
wait_until "$RA_TEST_WAIT" held_or_done "$LOWBASE/locks/reservations/d000000000000003" "$HELD_PID"
check "config: RA_UPLOAD_CLAIM_BYTES sets what an undeclared upload reserves" bash -c '[ "$(cat "$1")" = 134217728 ]' _ "$LOWBASE/locks/reservations/d000000000000003"
touch "$T/low-release"; wait
check "config: the upload under the lowered ceiling is published" test -d "$LOWBASE/jobs/d000000000000003/src"
rc_is "config: a declared size above the lowered ceiling is refused" 2 ep "$LOWBASE" "$T/low-ceiling.conf" put d000000000000004 134217729 <"$T/checkout-client.tar"

# ======================= a symlink is never a missing settings file ========================================
LINKBASE="$(new_base link-base)"
rc_is "config: no settings file at all falls back to the trusted defaults" 0 ep "$LINKBASE" "$NOCONFIG" ping
ln -s "$T/no-such-target.conf" "$T/dangling.conf"
check "config: the dangling link is a symlink whose target does not exist" bash -c '[ -L "$1" ] && [ ! -e "$1" ]' _ "$T/dangling.conf"
rc_is "config: a dangling settings symlink is refused" 2 ep "$LINKBASE" "$T/dangling.conf" ping
case "$OUT" in "ra-runner: refused: invalid admission config") ok "config: the dangling symlink is refused as an invalid settings file, not as a missing one" ;; *) bad "config: the dangling symlink is refused as an invalid settings file, not as a missing one ($OUT)" ;; esac
ln -s "$T/full.conf" "$T/live-link.conf"
rc_is "config: a settings symlink to a valid file is refused too" 2 ep "$LINKBASE" "$T/live-link.conf" ping
mkdir "$T/dangling-dir"; ln -s "$T/no-such-directory/admission.conf" "$T/dangling-dir/admission.conf"
rc_is "config: a dangling settings symlink is refused before a put reserves anything" 2 ep "$LINKBASE" "$T/dangling-dir/admission.conf" put e000000000000001 <"$T/checkout-client.tar"
check "config: the refused put created nothing" bash -c '[ ! -e "$1/locks" ] && [ ! -e "$1/staging" ] && [ -z "$(ls -A "$1/jobs")" ]' _ "$LINKBASE"
# The guard bites: with the symlink test taken out, the same dangling link is accepted as "missing".
NOLINK="$T/entrypoint-no-symlink-test"
sed 's/if \[ ! -e "\$ADMISSION_CONFIG" \] && \[ ! -L "\$ADMISSION_CONFIG" \]; then/if [ ! -e "$ADMISSION_CONFIG" ]; then/' "$EP" >"$NOLINK"; chmod +x "$NOLINK"
check_not "config: the copy without the symlink test differs from the entrypoint" cmp -s "$EP" "$NOLINK"
rc_is "config: without the symlink test a dangling link passes as missing" 0 env RA_BASE="$LINKBASE" RA_ADMISSION_CONFIG="$T/dangling.conf" SSH_ORIGINAL_COMMAND=ping bash "$NOLINK"

# ======================= run requests: canonical CPUs and memory, readable records =========================
RUNB64="$(printf 'exit 0\n' | base64 -w0)"
RUNBASE="$(new_base run-base)"
run_job_dirs() { mkdir -p "$1/jobs/$2/src" "$1/jobs/$2/deps" "$1/jobs/$2/cache" "$1/jobs/$2/host"; }
run_job_dirs "$RUNBASE" f000000000000001
: >"$T/podman.log"
for badcpus in 08 016 00 0 01 17 99; do
    rc_is "run: cpus '$badcpus' is refused" 2 ep "$RUNBASE" "$NOCONFIG" run f000000000000001 3.11 "$badcpus" 4g 30 0 0 "$RUNB64"
    case "$OUT" in "ra-runner: refused: cpus 1..16") ;; *) bad "run: cpus '$badcpus' is refused for its form ($OUT)" ;; esac
done
for badmem in 01g 08g 00g 0g 064g 65g 99g; do
    rc_is "run: memory '$badmem' is refused" 2 ep "$RUNBASE" "$NOCONFIG" run f000000000000001 3.11 1 "$badmem" 30 0 0 "$RUNB64"
    case "$OUT" in "ra-runner: refused: memory 1g..64g") ;; *) bad "run: memory '$badmem' is refused for its form ($OUT)" ;; esac
done
check "run: a refused request reaches neither podman nor the admission records" bash -c '[ ! -s "$1" ] && [ ! -e "$2/locks/running" ]' _ "$T/podman.log" "$RUNBASE"
rc_is "run: the smallest canonical request is admitted" 0 ep "$RUNBASE" "$NOCONFIG" run f000000000000001 3.11 1 1g 30 0 0 "$RUNB64"
rc_is "run: the largest canonical request is admitted" 0 ep "$RUNBASE" "$NOCONFIG" run f000000000000001 3.11 16 64g 30 0 0 "$RUNB64"
check "run: a finished job leaves no admission record" bash -c '[ -z "$(ls -A "$1/locks/running")" ]' _ "$RUNBASE"

# The record of a running job is four plain integers: process id, start time, memory in MB, CPUs.
env STALL_PODMAN=1 STALL_RELEASE="$T/run-release" RA_BASE="$RUNBASE" RA_ADMISSION_CONFIG="$NOCONFIG" \
    SSH_ORIGINAL_COMMAND="run f000000000000001 3.11 4 8g 30 0 0 $RUNB64" bash "$EP" >"$T/run-held.out" 2>&1 &
run_held=$!
# The record is written under a temporary dot name and renamed; wait for the final name.
one_record() { [ -f "$RUNBASE/locks/running/f000000000000001.$run_held" ] || ! kill -0 "$run_held" 2>/dev/null; }
wait_until "$RA_TEST_WAIT" one_record
check "run: the admission record is named for its job and process" test -f "$RUNBASE/locks/running/f000000000000001.$run_held"
check "run: the admission record holds four canonical integers with the normalized budget" bash -c '[[ "$(cat "$1")" =~ ^'"$run_held"'\ [1-9][0-9]*\ 9216\ 4$ ]] && [ "$(wc -l <"$1")" -eq 1 ]' _ "$RUNBASE/locks/running/f000000000000001.$run_held"
touch "$T/run-release"; wait "$run_held"

# A record that cannot be read. Alive process behind it: the budget it holds is unknown, so a new run is
# refused as busy and the record stays. No process behind it: it is pruned and the run is admitted.
sleep 3600 &
live_pid=$!
true &
dead_pid=$!
wait "$dead_pid"
check_not "run: the process chosen as dead is really gone" kill -0 "$dead_pid"
garbled=('garbage' '' "$live_pid 12345 05120 1" "$live_pid 12345 5120 08" "$live_pid 12345 5120 1 extra" "$live_pid -5 5120 1" "0x10 12345 5120 1" '99999999999999999999 1 1 1')
for content in "${garbled[@]}"; do
    GARBASE="$(new_base "garbled-$PASS-$FAIL")"
    run_job_dirs "$GARBASE" f000000000000002
    mkdir -p "$GARBASE/locks/running"
    printf '%s\n' "$content" >"$GARBASE/locks/running/f000000000000009.$live_pid"
    rc_is "run: unreadable record '$content' of a live process refuses a new run" 75 ep "$GARBASE" "$NOCONFIG" run f000000000000002 3.11 1 1g 30 0 0 "$RUNB64"
    case "$OUT" in "busy: reason (record)") ok "run: the refusal for '$content' is the one content-free line" ;; *) bad "run: the refusal for '$content' is the one content-free line ($OUT)" ;; esac
    check "run: the unreadable live record '$content' is kept" test -f "$GARBASE/locks/running/f000000000000009.$live_pid"
    printf '%s\n' "$content" >"$GARBASE/locks/running/f000000000000008.$dead_pid"
    rm -f "$GARBASE/locks/running/f000000000000009.$live_pid"
    case "$content" in "$live_pid "*) want=75 ;; *) want=0 ;; esac
    rc_is "run: unreadable record '$content' named for a dead process (expected exit $want)" "$want" ep "$GARBASE" "$NOCONFIG" run f000000000000002 3.11 1 1g 30 0 0 "$RUNB64"
    if [ "$want" -eq 0 ]; then
        check "run: the unreadable dead record '$content' is pruned" test ! -e "$GARBASE/locks/running/f000000000000008.$dead_pid"
    else
        check "run: a record whose content names a live process is kept whatever its file name" test -f "$GARBASE/locks/running/f000000000000008.$dead_pid"
    fi
done
kill "$live_pid" 2>/dev/null; wait "$live_pid" 2>/dev/null

# ======================= installer: dry run and apply against a private root ===============================
# A copy of the toolkit with every installed path moved under a private root, and a `sudo` stub that
# maps root (and the runner account) to the current user and runs the command. No real privileged
# command exists in this test.
SANDBOX="$T/sandbox"
SROOT="$SANDBOX/root"
mkdir -p "$SANDBOX/stub" "$SANDBOX/tmp" "$SROOT/usr/local/lib" "$SROOT/srv/ra-runner" "$SROOT/etc/systemd/system" "$SROOT/var/lib"
cp -a -- "$RUNNER_DIR" "$SANDBOX/runner"
chmod -R go-w "$SANDBOX" "$SANDBOX/runner"   # 04 refuses a source folder (and parents) that others can write
sed -i \
    -e "s|/usr/local/lib/ra-runner|$SROOT/usr/local/lib/ra-runner|g" \
    -e "s|/srv/ra-runner|$SROOT/srv/ra-runner|g" \
    -e "s|/etc/systemd/system|$SROOT/etc/systemd/system|g" \
    -e "s|/etc/ra-runner|$SROOT/etc/ra-runner|g" \
    "$SANDBOX/runner/laptop/04-install-runner-tools.sh"
sed -i -e "s|/var/lib/ra-runner-setup|$SROOT/var/lib/ra-runner-setup|g" "$SANDBOX/runner/laptop/lib.sh"
cat >"$SANDBOX/stub/sudo" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$SANDBOX/sudo.log"
[ "\${1:-}" != -v ] || exit 0
args=()
for arg in "\$@"; do
    case "\$arg" in
    root | runner1) if [ "\${args[-1]:-}" = -o ]; then arg="\$(id -un)"; elif [ "\${args[-1]:-}" = -g ]; then arg="\$(id -gn)"; fi ;;
    root:root) arg="\$(id -un):\$(id -gn)" ;;
    esac
    args+=("\$arg")
done
case "\${args[0]}" in
install | tee | chown | chmod) ;;
systemctl) exit 0 ;;
*) echo "sudo stub: unexpected command \${args[0]}" >&2; exit 97 ;;
esac
# Every path a privileged command names must be inside the private root or the private temp directory.
for arg in "\${args[@]}"; do
    case "\$arg" in /*) case "\$arg" in "$SANDBOX"/*) ;; *) echo "sudo stub: path outside the private root" >&2; exit 98 ;; esac ;; esac
done
exec "\${args[@]}"
EOF
cat >"$SANDBOX/stub/getent" <<'EOF'
#!/bin/sh
if [ "$1" = passwd ] && [ "$2" = runner1 ]; then echo 'runner1:x:4244:4244::/nonexistent:/bin/bash'; exit 0; fi
exec /usr/bin/getent "$@"
EOF
printf '#!/bin/sh\nexit 1\n' >"$SANDBOX/stub/systemctl"
printf '#!/bin/sh\nexit 0\n' >"$SANDBOX/stub/systemd-analyze"
chmod +x "$SANDBOX/stub/sudo" "$SANDBOX/stub/getent" "$SANDBOX/stub/systemctl" "$SANDBOX/stub/systemd-analyze"
printf 'RA_RUNNER_USER=runner1\nRA_IMAGE_TAG=localhost/test-image:1\nRA_NET_HELPER=pasta\n' >"$SANDBOX/profile.env"
chmod 0600 "$SANDBOX/profile.env"
: >"$SANDBOX/sudo.log"
WANT_ADMISSION='RA_MAX_JOBS=10
RA_MEM_BUDGET_MB=81920
RA_CPU_BUDGET=16
RA_LOAD_GUARD=0
RA_TMPFS_MB=1024
RA_MAX_ACTIVE_JOBS=32
RA_MAX_ACTIVE_BYTES=85899345920
RA_UPLOAD_CLAIM_BYTES=4294967296'
install_04() { env PATH="$SANDBOX/stub:$PATH" TMPDIR="$SANDBOX/tmp" bash "$SANDBOX/runner/laptop/04-install-runner-tools.sh" --profile "$SANDBOX/profile.env" "$@"; }

rc_is "04: the dry run completes" 0 install_04
DRY="$OUT"
check "04: the dry run called no privileged command" test ! -s "$SANDBOX/sudo.log"
check "04: the dry run wrote nothing under the root" bash -c '[ -z "$(find "$1" -type f)" ]' _ "$SROOT"
SHOWN="$(awk '/^Content for .*\/admission\.conf /{on=1; next} on && /^    \| /{sub(/^    \| /, ""); print; next} on{exit}' <<<"$DRY")"
if [ "$SHOWN" = "$WANT_ADMISSION" ]; then ok "04: the dry run prints the admission settings with the three upload keys"; else bad "04: the dry run prints the admission settings with the three upload keys"; printf '%s\n' "$SHOWN" | sed 's/^/  | /'; fi
# The settings the installer writes are accepted by the entrypoint it installs.
write_config "$T/installed-shape.conf" <<<"$SHOWN"
rc_is "04: the entrypoint accepts exactly the settings file the installer prints" 0 ep "$CONFBASE" "$T/installed-shape.conf" ping

# Apply, with no --yes: each change asks, and the helper answers y only after the prompt appears. The
# live apply created /etc/ra-runner and then wrote neither file in it: the prompt of a change whose
# content arrives on standard input read that (already empty) input instead of the terminal, took
# end-of-file as "no", and went on without waiting.
apply_04() { python3 -I "$HERE/pty-answer.py" 600 env PATH="$SANDBOX/stub:$PATH" TMPDIR="$SANDBOX/tmp" bash "$SANDBOX/runner/laptop/04-install-runner-tools.sh" --profile "$SANDBOX/profile.env" --apply; }
rc_is "04: apply with every prompt answered y finishes with exit 0" 0 apply_04
APPLY1="$(tr -d '\r' <<<"$OUT")"
if grep -q 'DECLINED' <<<"$APPLY1"; then bad "04: no change is declined when every prompt is answered y"; grep 'DECLINED' <<<"$APPLY1" | sed 's/^/  | /'; else ok "04: no change is declined when every prompt is answered y"; fi
check "04: apply asked at least once and got one answer per prompt" bash -c 'line="$(grep "^pty-answer: prompts=" <<<"$1")"; [[ $line =~ ^pty-answer:\ prompts=([0-9]+)\ answers=([0-9]+)$ ]] && [ "${BASH_REMATCH[1]}" -ge 10 ] && [ "${BASH_REMATCH[1]}" = "${BASH_REMATCH[2]}" ]' _ "$APPLY1"
check "04: apply wrote the admission settings file" bash -c '[ "$(cat "$1")" = "$2" ]' _ "$SROOT/etc/ra-runner/admission.conf" "$WANT_ADMISSION"
check "04: apply wrote the defaults marker with mode 0444" bash -c '[ -s "$1" ] && [ "$(stat -c %a "$1")" = 444 ]' _ "$SROOT/etc/ra-runner/admission.defaults"
check "04: apply wrote the runner configuration and both units" bash -c '[ -s "$1/etc/ra-runner.conf" ] && [ -s "$1/etc/systemd/system/ra-runner-sweep.service" ] && [ -s "$1/etc/systemd/system/ra-runner-sweep.timer" ]' _ "$SROOT"
check "04: apply installed the three tools" bash -c 'for f in ra-runner-entrypoint ra-runner-sweep ra-archive-extract; do cmp -s "$2/$f" "$1/usr/local/lib/ra-runner/$f" || exit 1; done' _ "$SROOT" "$RUNNER_DIR"
check "04: the provenance manifest records the settings file as created" bash -c 'grep -q "^created	$(printf %s "$1/etc/ra-runner/admission.conf" | base64 -w0)	$" "$1/var/lib/ra-runner-setup/files.tsv"' _ "$SROOT"

# A second apply replaces files the first one recorded. It must finish and say so, not end silently.
printf 'RA_MAX_JOBS=3\n' >"$SROOT/etc/ra-runner/admission.conf"
rc_is "04: a second apply over an edited settings file finishes with exit 0" 0 apply_04
APPLY2="$(tr -d '\r' <<<"$OUT")"
check "04: the second apply reaches its summary" grep -q '^================ SUMMARY ================$' <<<"$APPLY2"
check "04: the second apply restores the installer's settings" bash -c '[ "$(cat "$1")" = "$2" ]' _ "$SROOT/etc/ra-runner/admission.conf" "$WANT_ADMISSION"
check "04: the edited file is kept as a numbered backup" bash -c '[ "$(cat "$1")" = RA_MAX_JOBS=3 ]' _ "$SROOT/etc/ra-runner/admission.conf.~1~"
check "04: every privileged command stayed inside the private root" bash -c '! grep -q "sudo stub:" <<<"$1$2"' _ "$APPLY1" "$APPLY2"

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
