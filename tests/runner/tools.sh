#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Tests for the runner tool manifest (bladerunner/runner/tools.toml), its reader (bladerunner/runner/ra-tools), the
# image build that installs FROM it (Containerfile.runner, 05-build-image.sh), and the smoke check that runs every
# listed tool (lib.sh smoke_tools). Plain bash; nothing here builds an image, runs podman for real, installs a
# package or touches the network (curl is a stub that copies local files).
#
#   bash tests/runner/tools.sh                           run these tests alone
#   RUNNER_DIR=/path/to/copy bash tests/runner/tools.sh  run against another copy (revert proofs)
#
# tests/runner/run.sh runs this script too and counts its results. Exit 0 when every test passes.

set -u
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd -- "$HERE/../.." && pwd)"
RUNNER_DIR="${RUNNER_DIR:-$REPO/bladerunner/runner}"
L="$RUNNER_DIR/laptop"
RT="$RUNNER_DIR/ra-tools"
MF="$RUNNER_DIR/tools.toml"
# shellcheck source=common.sh
. "$HERE/common.sh"

# ======================= (A) the real manifest ============================================================
rc_is "manifest: the real tools.toml validates" 0 "$RT" validate "$MF"
check "manifest: it was collected (a non-trivial number of tools and locked packages)" bash -c '[ "$("$1" smoke-list "$2" | wc -l)" -ge 25 ] && [ "$("$1" dump "$2" | grep -c "^pip_dep.*name")" -ge 10 ]' _ "$RT" "$MF"

# every tool the brief named, plus what the audit of python-ci, bash-ci, tofu-ci and arduino-ci found
have_tool() { "$RT" smoke-list "$MF" | cut -f1 | grep -Fxq -- "$1"; }
for t in git curl uv python3.11 python3.12 python3.13 node ruff mypy pytest gh shellcheck bats jq yq \
    pytest-xdist yamllint shfmt actionlint zizmor tofu tflint arduino-cli chromium openssh-client rsync gitleaks opa hadolint; do
    check "manifest: lists $t" have_tool "$t"
done
check_not "manifest: guard bites on a tool that is not listed" have_tool "no-such-tool"

# openssh-client carries ssh-keygen, which the SAFO test suites call (chatty-kathy#35). It is an apt tool pinned to an
# exact Debian version, and its smoke check (dpkg-query, the same form as the other library packages) must demand
# exactly that pinned version.
ssh_pinned() { # $1 = manifest
    local v kind chk exp
    kind="$("$RT" record "$1" | awk '$2 == "openssh-client" { print $1 }')"
    v="$("$RT" record "$1" | awk '$2 == "openssh-client" { print $3 }')"
    IFS=$'\t' read -r _ chk exp < <("$RT" smoke-list "$1" | awk -F'\t' '$1 == "openssh-client"')
    [ "$kind" = apt ] && [[ $v == 1:*+deb13u* ]] && [ "$chk" = "dpkg-query -W openssh-client" ] && [ "$exp" = "$v" ]
}
check "manifest: openssh-client is an apt tool at an exact trixie version and its smoke check expects that version" ssh_pinned "$MF"
sed 's/^name = "openssh-client"$/name = "openssh-clientx"/' "$MF" >"$T/mf-nossh"
check_not "manifest: the openssh-client guard bites on a manifest that no longer lists it" ssh_pinned "$T/mf-nossh"
check "docs/runner-tools.md names openssh-client and ssh-keygen" bash -c 'grep -Fq "openssh-client" "$1" && grep -Fq "ssh-keygen" "$1"' _ "$REPO/docs/deployment/runner-tools.md"

# the parser must agree with a real TOML parser on every key and value
parity() {
    python3 -I - "$1" "$2" <<'PYEOF'
import subprocess, sys, tomllib
rt, mf = sys.argv[1:3]
data = tomllib.load(open(mf, "rb"))
rows = subprocess.run([rt, "dump", mf], capture_output=True, text=True, check=True).stdout.splitlines()
got = {}
for r in rows:
    t, i, k, v = r.split("\t", 3)
    got[(t, int(i), k)] = v
want = {}
for t in ("tool", "pip_dep"):
    for n, rec in enumerate(data.get(t, []), 1):
        for k, v in rec.items():
            want[(t, n, k)] = ",".join(v) if isinstance(v, list) else v
want[("top", 0, "schema_version")] = data["schema_version"]
sys.exit(0 if got == want and len(want) > 100 else 1)
PYEOF
}
check "manifest: ra-tools parses exactly what python tomllib parses" parity "$RT" "$MF"
printf 'schema_version = "1"\nx = { a = "b" }\n' >"$T/inline.toml"
check_not "manifest: the parity guard bites on a file python reads but ra-tools refuses" parity "$RT" "$T/inline.toml"

# the pins that matter, read from the manifest itself
check "manifest: every download has a 64-hex sha256 and an https url with {version}" bash -c '
    n=0; while IFS=$'"'"'\t'"'"' read -r t i k v; do
        [ "$t" = tool ] || continue
        case "$k" in sha256) [[ $v =~ ^[0-9a-f]{64}$ ]] || exit 1; n=$((n+1)) ;; url) [[ $v == https://*"{version}"* ]] || exit 1 ;; esac
    done < <("$1" dump "$2"); [ "$n" -ge 8 ]' _ "$RT" "$MF"
apt_pinned() { "$RT" record "$MF" | awk '$1 == "apt" { if ($3 !~ /[-+]/) bad = 1; n++ } END { exit (bad || n < 10) }'; }
check "manifest: every apt tool is pinned to an exact Debian version" apt_pinned
check "manifest: the Python entries check the absolute /usr/local/bin path the entrypoint uses" bash -c '
    for m in 3.11 3.12 3.13; do "$1" smoke-list "$2" | grep -Fq "python$m"$'"'"'\t'"'"'"/usr/local/bin/python$m --version"$'"'"'\t'"'"'"Python $m." || exit 1; done' _ "$RT" "$MF"
check "manifest: no download or apt version is the word latest" bash -c '! "$1" record "$2" | grep -qiw latest' _ "$RT" "$MF"

# ======================= (B) the validator refuses what it must ===========================================
mut() { # NAME SED-EXPRESSION -> mutated copy of the manifest at $T/NAME.toml
    sed -e "$2" "$MF" >"$T/$1.toml"
    if cmp -s "$MF" "$T/$1.toml"; then echo "mutation $1 changed nothing" >&2; return 1; fi
}
refused() { # NAME SED -> passes when the mutated manifest is refused with exit 2
    mut "$1" "$2" || { bad "validator: $1 (mutation did not apply)"; return; }
    rc_is "validator: refuses $1" 2 "$RT" validate "$T/$1.toml"
}
refused "a bad schema version" 's/^schema_version = "1"/schema_version = "2"/'
refused "version latest" '0,/^version = "[0-9][^"]*"/s//version = "latest"/'
refused "a short sha256" '0,/^sha256 = "[0-9a-f]\{64\}"/s//sha256 = "abc"/'
refused "an uppercase sha256" 's/^sha256 = "8c3be12b/sha256 = "8C3BE12B/'
refused "an http download url" '0,/^url = "https:/s//url = "http:/'
refused "a download url without {version}" '0,/^url = "https:/s/{version}/x/g'
refused "a shell metacharacter in a check" '0,/^check = "node --version"/s//check = "node --version; id"/'
refused "a quote in an expected string" "0,/^expect = \"v24.22.3\"/s//expect = \"v24'.22.3\"/"
refused "a dollar sign in a check" '0,/^check = "uv --version"/s//check = "uv $HOME"/'
refused "an unknown kind" '0,/^kind = "apt"/s//kind = "snap"/'
refused "an unknown key" '0,/^purpose = /s//extra = "x"\npurpose = /'
refused "a duplicated tool name" '0,/^name = "git"/s//name = "curl"/'
refused "a member with .." '0,/^member = "actionlint"/s//member = "..\/actionlint"/'
refused "an image digest that is not a sha256" '0,/^digest = "sha256:[0-9a-f]\{64\}"/s//digest = "sha256:abc"/'
refused "a missing required tool (python3.12)" '/^name = "python3.12"/s/python3.12/pythonX.12/'
refused "a zip download without unzip" 's/^name = "unzip"/name = "unzipx"/'
refused "a pip tool whose lock entry is gone" '/^\[\[pip_dep\]\]/,$ s/^name = "zizmor"/name = "zizmor-gone"/'
refused "an inline table" '0,/^purpose = /s//inline = { a = "b" }\npurpose = /'
refused "a multi-line array" '0,/^sha256 = \[/s//sha256 = [\n/'
refused "a string escape" '0,/^purpose = "/s//purpose = "a\\\\n/'
refused "a stray table header" '0,/^\[\[pip_dep\]\]/s//[other]\n[[pip_dep]]/'
printf '' >"$T/empty.toml"
rc_is "validator: refuses an empty manifest" 2 "$RT" validate "$T/empty.toml"
ln -s "$MF" "$T/link.toml"
rc_is "validator: refuses a symlink" 2 "$RT" validate "$T/link.toml"
rc_is "validator: refuses a missing file" 2 "$RT" validate "$T/does-not-exist.toml"
rc_is "validator: an unknown command is refused" 2 "$RT" frobnicate "$MF"

# ---- the 7-day hold (Daybreak round 1 (f)) ----------------------------------------------------------------
TODAY="$(date -u +%F)"
day_ago() { date -u -d "$TODAY - $1 days" +%F; }
# rel_of NAME DATE: $T/hold.toml is the manifest with that date as the released date of the first tool NAME
rel_of() {
    awk -v n="$1" -v d="$2" 'BEGIN { RS = ""; ORS = "\n\n" } { if ($0 ~ ("(^|\n)name = \"" n "\"\n") && $0 !~ /pip_dep/ && !done) { sub(/released = "[^"]*"/, "released = \"" d "\""); done = 1 } print }' "$MF" >"$T/hold.toml"
    grep -Fq "released = \"$2\"" "$T/hold.toml"
}
rel_of gh "$(day_ago 0)"
rc_is "hold: a release published today is refused" 2 "$RT" validate "$T/hold.toml"
check "hold: the refusal names the tool and the rule" bash -c 'grep -q "tool gh: released .* less than 7 days" <<<"$1"' _ "$OUT"
rel_of gh "$(day_ago 6)"
rc_is "hold: a release 6 days old is refused" 2 "$RT" validate "$T/hold.toml"
rel_of gh "$(day_ago 7)"
rc_is "hold: a release exactly 7 days old passes" 0 "$RT" validate "$T/hold.toml"
rel_of gh "$(date -u -d "$TODAY + 2 days" +%F)"
rc_is "hold: a release dated in the future is refused" 2 "$RT" validate "$T/hold.toml"
rel_of gh "2026-02-30"
rc_is "hold: an impossible date is refused" 2 "$RT" validate "$T/hold.toml"
rel_of ruff "$(day_ago 1)"
rc_is "hold: a too-new pip tool is refused" 2 "$RT" validate "$T/hold.toml"
rel_of node "$(day_ago 1)"
rc_is "hold: a too-new image is refused" 2 "$RT" validate "$T/hold.toml"
rel_of python3.13 "$(day_ago 1)"
rc_is "hold: a too-new uv Python is refused" 2 "$RT" validate "$T/hold.toml"
awk -v d="$(day_ago 2)" 'BEGIN { RS = ""; ORS = "\n\n" } /name = "pluggy"/ && /pip_dep/ { sub(/released = "[^"]*"/, "released = \"" d "\"") } { print }' "$MF" >"$T/hold-dep.toml"
rc_is "hold: a too-new locked dependency is refused" 2 "$RT" validate "$T/hold-dep.toml"
# waive NAME DATE REASON: that date plus a hold_waiver line (none when REASON is empty)
waive() {
    awk -v n="$1" -v d="$2" -v w="$3" 'BEGIN { RS = ""; ORS = "\n\n" } { if ($0 ~ ("(^|\n)name = \"" n "\"\n") && $0 !~ /pip_dep/ && !done) { sub(/released = "[^"]*"/, "released = \"" d "\""); if (w != "") sub(/\nreleased/, "\nhold_waiver = \"" w "\"\nreleased"); done = 1 } print }' "$MF" >"$T/waive.toml"
}
waive gh "$(day_ago 1)" "Critical fix for a token leak in the CLI"
rc_is "hold: a too-new entry with a recorded waiver passes" 0 "$RT" validate "$T/waive.toml"
check "hold: validate names the waived entry" bash -c 'grep -q "hold waived for: tool gh" <<<"$1"' _ "$OUT"
waive gh "$(day_ago 1)" "short"
rc_is "hold: a waiver under 12 characters is refused" 2 "$RT" validate "$T/waive.toml"
waive gh "$(day_ago 30)" "Critical fix for a token leak in the CLI"
rc_is "hold: a waiver on an entry that already passes is refused as stale" 2 "$RT" validate "$T/waive.toml"
# norelease NAME: $T/norel.toml without the released line of the first tool NAME
norelease() {
    awk -v n="$1" 'BEGIN { RS = ""; ORS = "\n\n" } { if ($0 ~ ("(^|\n)name = \"" n "\"\n") && $0 !~ /pip_dep/ && !done) { sub(/\nreleased = "[^"]*"/, ""); done = 1 } print }' "$MF" >"$T/norel.toml"
    ! cmp -s "$MF" "$T/norel.toml"
}
for n in gh shellcheck ruff node python3.12; do
    norelease "$n" || bad "hold: mutation for $n did not apply"
    rc_is "hold: $n without a released key is refused" 2 "$RT" validate "$T/norel.toml"
done
awk 'BEGIN { RS = ""; ORS = "\n\n" } /name = "pluggy"/ && /pip_dep/ { sub(/\nreleased = "[^"]*"/, "") } { print }' "$MF" >"$T/norel-dep.toml"
rc_is "hold: a locked dependency without a released key is refused" 2 "$RT" validate "$T/norel-dep.toml"
rc_is "hold: validate passes the real manifest" 0 "$RT" validate "$MF"
check "hold: the apt tools are named as the manual-review class" bash -c 'grep -q "manual review (apt" <<<"$1" && grep -q " git " <<<"$1" && grep -q "chromium" <<<"$1"' _ "$OUT"
every_dated() { # every non-apt tool and every locked package of the real manifest carries released
    "$RT" dump "$MF" | awk -F'\t' '
        $1 == "tool" { if ($3 == "kind") kind[$2] = $4; if ($3 == "released") rel[$2] = 1 }
        $1 == "pip_dep" { dep[$2] = 1; if ($3 == "released") drel[$2] = 1 }
        END { for (i in kind) if (kind[i] != "apt" && !(i in rel)) bad = 1
              for (i in dep) if (!(i in drel)) bad = 1
              exit bad }'
}
check "hold: every non-apt entry of the real manifest carries a released date" every_dated
check "docs: runner-tools.md documents released, hold_waiver, requires and the apt manual-review class" bash -c 'for w in "\`released\`" "\`hold_waiver\`" "manual-review" "\`requires\`"; do grep -Fq -- "$w" "$1" || exit 1; done' _ "$REPO/docs/deployment/runner-tools.md"

# ---- the pip closure (Daybreak round 1 (d)) ----------------------------------------------------------------
drop_dep() { # NAME: $T/nodep.toml without that [[pip_dep]]
    awk -v n="$1" 'BEGIN { RS = ""; ORS = "\n\n" } !($0 ~ ("(^|\n)name = \"" n "\"\n") && $0 ~ /pip_dep/)' "$MF" >"$T/nodep.toml"
    ! cmp -s "$MF" "$T/nodep.toml"
}
for d in typing-extensions librt pluggy execnet pyyaml; do
    drop_dep "$d" || bad "closure: mutation for $d did not apply"
    rc_is "closure: deleting the transitive-only lock entry $d fails validation" 2 "$RT" validate "$T/nodep.toml"
    check "closure: the failure for $d names the package that needs it" bash -c 'grep -q "requires $1, which is not in the lock" <<<"$2"' _ "$d" "$OUT"
done
# the build step: `uv pip check` runs after the hashed install, and a failure stops the build before any link is made
UVB="$T/uvstub"
mkdir -p "$UVB/bin" "$UVB/links"
cat >"$UVB/bin/uv" <<'EOUV'
#!/bin/sh
echo "$*" >>"$UVLOG"
case "$1 $2" in
    "venv "*) for a in "$@"; do d="$a"; done; mkdir -p "$d/bin"; for e in python ruff mypy pytest yamllint zizmor; do : >"$d/bin/$e"; chmod +x "$d/bin/$e"; done ;;
    "pip install") exit 0 ;;
    "pip check") [ -z "${UV_CHECK_FAIL:-}" ] || { echo "Found 1 incompatibility" >&2; exit 1; } ;;
esac
EOUV
chmod +x "$UVB/bin/uv"
: >"$UVB/uv.log"
rc_is "closure: install-pip with a consistent environment succeeds" 0 env UVLOG="$UVB/uv.log" PATH="$UVB/bin:$PATH" "$RT" install-pip "$MF" "$UVB/venv" "$UVB/links"
check "closure: uv pip check runs after the hashed install and before the links" bash -c '
    i="$(grep -n "^pip install" "$1" | head -n1 | cut -d: -f1)"; c="$(grep -n "^pip check" "$1" | head -n1 | cut -d: -f1)"
    [ -n "$i" ] && [ -n "$c" ] && [ "$i" -lt "$c" ] && [ "$(ls "$2" | wc -l)" -eq 5 ]' _ "$UVB/uv.log" "$UVB/links"
rm -rf "$UVB/venv" "$UVB/links"
mkdir -p "$UVB/links"
rc_is "closure: a failing uv pip check stops the build (exit 2)" 2 env UV_CHECK_FAIL=1 UVLOG="$UVB/uv.log" PATH="$UVB/bin:$PATH" "$RT" install-pip "$MF" "$UVB/venv" "$UVB/links"
check "closure: no tool link was made after the failed check, and the failure says why" bash -c '[ -z "$(ls "$1")" ] && grep -q "pip check failed" <<<"$2"' _ "$UVB/links" "$OUT"

# ======================= (C) the build installs FROM the manifest ========================================
CF="$RUNNER_DIR/Containerfile.runner"
RAW_VERSIONS() { "$RT" record "$MF" | awk '$1=="apt" || $1=="pip" || $1=="download" { print $3 }'; }
no_second_list() { # FILE: no tool pin of the manifest is written down in another file
    local f="$1" v
    while IFS= read -r v; do
        [ -n "$v" ] || continue
        grep -Fq -- "$v" "$f" && { echo "second list: $v is in $f"; return 1; }
    done < <(RAW_VERSIONS)
    return 0
}
check "Containerfile: holds no tool version of its own (the manifest is the only list)" no_second_list "$CF"
{ cat "$CF"; echo '# chromium=156.0.8078.108-1~deb13u1'; } >"$T/cf-second"
check_not "Containerfile: second-list guard bites when a pinned version is copied into it" no_second_list "$T/cf-second"
check "05: holds no tool version of its own" no_second_list "$L/05-build-image.sh"
check "lib.sh: holds no tool version of its own" no_second_list "$L/lib.sh"

installs_from_manifest() { # FILE
    local f="$1"
    grep -Fq 'COPY --chmod=0755 ra-tools /usr/local/bin/ra-tools' "$f" &&
        grep -Fq 'COPY --chmod=0444 tools.toml /usr/share/ra-runner/tools.toml' "$f" &&
        grep -Fq 'ra-tools install-apt /usr/share/ra-runner/tools.toml' "$f" &&
        grep -Fq 'ra-tools install-downloads /usr/share/ra-runner/tools.toml /usr/local/bin' "$f" &&
        grep -Fq 'ra-tools install-pip /usr/share/ra-runner/tools.toml /opt/ra-tools /usr/local/bin' "$f" &&
        grep -Fq 'ra-tools record /usr/share/ra-runner/tools.toml' "$f" &&
        ! grep -Eq 'apt-get install|pip install|uv pip install|npm (i|install)' <(grep -v '^#' "$f") &&
        ! grep -Eq '^(RUN|\s).*\bcurl\b.*https?://' <(grep -v '^#' "$f")
}
check "Containerfile: installs apt, downloads and Python tools through ra-tools, and runs no install of its own" installs_from_manifest "$CF"
grep -v 'ra-tools install-pip' "$CF" >"$T/cf-nopip"
check_not "Containerfile: guard bites when the Python tool step is removed" installs_from_manifest "$T/cf-nopip"
{ cat "$CF"; echo 'RUN apt-get install -y --no-install-recommends vim'; } >"$T/cf-aptget"
check_not "Containerfile: guard bites on an unpinned apt-get install added beside the manifest" installs_from_manifest "$T/cf-aptget"
{ cat "$CF"; echo 'RUN curl -fsSL https://example.invalid/tool -o /usr/local/bin/tool'; } >"$T/cf-curl"
check_not "Containerfile: guard bites on a download added beside the manifest" installs_from_manifest "$T/cf-curl"

wired_05() { # FILE
    local f="$1"
    grep -Fq '"$RA_TOOLS" validate "$MANIFEST"' "$f" &&
        grep -Fq 'mapfile -t BUILD_ARGS < <("$RA_TOOLS" build-args "$MANIFEST")' "$f" &&
        grep -Fq 'for kv in "${BUILD_ARGS[@]}"; do build+=(--build-arg "$kv"); done' "$f" &&
        grep -Fq 'export RA_TOOLS_MANIFEST="$MANIFEST" RA_TOOLS' "$f"
}
check "05: validates the manifest and takes every build argument from it" wired_05 "$L/05-build-image.sh"
grep -v '"$RA_TOOLS" validate' "$L/05-build-image.sh" >"$T/05-novalidate"
check_not "05: guard bites on a copy that does not validate the manifest" wired_05 "$T/05-novalidate"
check "04: stages ra-tools and tools.toml for the runner user and verifies them with the other source files" bash -c '
    grep -Fq "ra-build-requires ra-tools tools.toml Containerfile.runner" "$1" && grep -Fq "\"\$BASE/build/tools.toml\"" "$1" && grep -Fq "\"\$BASE/build/ra-tools\"" "$1"' _ "$L/04-install-runner-tools.sh"
check "setup-all: lists ra-tools and tools.toml in its checks and its record gate" bash -c '[ "$(grep -c "ra-tools\" \"\$SRC_PARENT/tools.toml" "$1")" -eq 2 ]' _ "$L/setup-all.sh"

# build arguments agree with the manifest
check "build-args: every Containerfile ARG that 05 passes is produced by the manifest" bash -c '
    args="$("$1" build-args "$2" | cut -d= -f1 | sort | tr "\n" " ")"
    want="DEBIAN_IMAGE NODE_IMAGE PY311_VERSION PY312_VERSION PY313_VERSION UV_IMAGE UV_VERSION "
    [ "$args" = "$want" ] && for a in $want; do grep -Eq "^ARG $a\$" "$3" || exit 1; done' _ "$RT" "$MF" "$CF"
check "build-args: the images are pinned by digest" bash -c '"$1" build-args "$2" | grep -E "_IMAGE=" | grep -Ec "@sha256:[0-9a-f]{64}$" | grep -qx 3' _ "$RT" "$MF"

# ======================= (D) the install commands ===========================================================
DRY() { RA_TOOLS_DRY=1 "$RT" "$@"; }
rc_is "install-apt (dry): prints one apt-get install" 0 env RA_TOOLS_DRY=1 "$RT" install-apt "$MF"
apt_ok() { # every apt tool at its exact version, nothing else on the install line
    local line n=0 name ver kind
    line="$(grep '^+ apt-get install' <<<"$1")"
    while read -r kind name ver; do
        [ "$kind" = apt ] || continue
        grep -Fq -- " $name=$ver" <<<"$line" || return 1
        n=$((n + 1))
    done < <("$RT" record "$MF")
    [ "$n" -ge 10 ] && [ "$(grep -o ' [a-z0-9.+-]*=' <<<"$line" | wc -l)" -eq "$n" ]
}
check "install-apt: every apt tool of the manifest is installed at its exact version, and nothing else" apt_ok "$OUT"
check_not "install-apt: guard bites when one pin is missing from the line" apt_ok "${OUT//git=/gitx}"
dl_ok() {
    local out="$1" name ver sha n=0
    while IFS=$'\t' read -r t i k v; do
        case "$t.$k" in tool.sha256) grep -Fq -- "$v" <<<"$out" || return 1; n=$((n + 1)) ;; esac
    done < <("$RT" dump "$MF")
    [ "$n" -ge 8 ] && [ "$(grep -c '^+ install -m 0755' <<<"$out")" -eq "$n" ] && [ "$(grep -c 'tlsv1.2' <<<"$out")" -eq "$n" ]
}
rc_is "install-downloads (dry): plans every download" 0 env RA_TOOLS_DRY=1 "$RT" install-downloads "$MF" "$T/dry-bin"
check "install-downloads: each download is fetched over https and checked against its manifest sha256, and installed" dl_ok "$OUT"
check_not "install-downloads: guard bites when a checksum line is missing" dl_ok "$(grep -v 'shellcheck' <<<"$OUT")"
rc_is "install-pip (dry): plans the venv, the hashed install and the links" 0 env RA_TOOLS_DRY=1 "$RT" install-pip "$MF" /opt/ra-tools "$T/dry-bin"
pip_ok() {
    local out="$1"
    grep -Fq -- '--require-hashes --no-deps --only-binary :all:' <<<"$out" &&
        grep -Fq -- '--python /usr/local/bin/python3.13' <<<"$out" &&
        [ "$(grep -c '^+ ln -s /opt/ra-tools/bin/' <<<"$out")" -eq 5 ]
}
check "install-pip: hashes required, wheels only, no dependency resolution, five tool links" pip_ok "$OUT"
check_not "install-pip: guard bites when --require-hashes is dropped" pip_ok "${OUT//--require-hashes/}"
check "install-pip: the lock written for uv carries a hash for every package" bash -c '
    RA_TOOLS_DRY=1 "$1" install-pip "$2" /opt/ra-tools "$3" >/dev/null
    n="$("$1" dump "$2" | grep -c "^pip_dep.*name")"; h="$("$1" dump "$2" | awk -F"\t" "\$1==\"pip_dep\" && \$3==\"sha256\" { c += split(\$4, a, \",\") } END { print c }")"
    [ "$n" -ge 10 ] && [ "$h" -ge "$n" ]' _ "$RT" "$MF" "$T/dry-bin"

# the real download step, with a stub curl that serves local files: verify, unpack, install; refuse a wrong checksum
dlroot="$T/dl"
mkdir -p "$dlroot/srv" "$dlroot/stub" "$dlroot/bin"
cat >"$dlroot/stub/xz" <<'EOF'
#!/bin/sh
# Test-only compressor/decompressor: tar still exercises its -J path, while the fixture stays independent of host xz.
while [ $# -gt 0 ]; do shift; done
exec cat
EOF
cat >"$dlroot/stub/gzip" <<'EOF'
#!/bin/sh
# Keep the tar.gz fixture independent of the host gzip package, as the xz fixture is above.
while [ $# -gt 0 ]; do shift; done
exec cat
EOF
cat >"$dlroot/stub/unzip" <<'EOF'
#!/usr/bin/env python3
import pathlib
import sys
import zipfile

archive = pathlib.Path(sys.argv[-4])
member = sys.argv[-3]
dest = pathlib.Path(sys.argv[-1])
dest.mkdir(parents=True, exist_ok=True)
with zipfile.ZipFile(archive) as source:
    (dest / pathlib.Path(member).name).write_bytes(source.read(member))
EOF
chmod +x "$dlroot/stub/gzip" "$dlroot/stub/xz" "$dlroot/stub/unzip"
printf '#!/bin/sh\necho rawtool 1.0\n' >"$dlroot/srv/rawtool_1.0"
mkdir -p "$dlroot/pk/tool-1.0" && printf '#!/bin/sh\necho tgz 1.0\n' >"$dlroot/pk/tool-1.0/tgztool" && chmod +x "$dlroot/pk/tool-1.0/tgztool"
PATH="$dlroot/stub:$PATH" tar -C "$dlroot/pk" -czf "$dlroot/srv/tgz-1.0.tar.gz" tool-1.0/tgztool
PATH="$dlroot/stub:$PATH" tar -C "$dlroot/pk" -cJf "$dlroot/srv/xz-1.0.tar.xz" tool-1.0/tgztool
python3 -I - "$dlroot" <<'PYEOF'
import sys, zipfile
r = sys.argv[1]
with zipfile.ZipFile(r + "/srv/zz_1.0.zip", "w") as z:
    z.writestr("ziptool", "#!/bin/sh\necho zip 1.0\n")
PYEOF
cat >"$dlroot/stub/curl" <<'EOF'
#!/bin/sh
# stub curl: the last https argument names a file in $SRV; -o names the output
while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift 2 ;; https://*) url="$1"; shift ;; *) shift ;; esac; done
case "$url" in https://example.invalid/*) cp "$SRV/${url##*/}" "$out" ;; *) echo "stub curl: refused $url" >&2; exit 22 ;; esac
EOF
chmod +x "$dlroot/stub/curl"
sha() { sha256sum "$1" | cut -d' ' -f1; }
H="$(printf 'a%.0s' $(seq 1 64))"
dltoml() { # BADSHA -> a manifest with four download kinds (raw, tar.gz, tar.xz, zip) and the helpers they need
    local bad="${1:-}" file="$dlroot/dl.toml" s1 s2 s3 s4
    s1="$(sha "$dlroot/srv/rawtool_1.0")"; s2="$(sha "$dlroot/srv/tgz-1.0.tar.gz")"; s3="$(sha "$dlroot/srv/xz-1.0.tar.xz")"; s4="$(sha "$dlroot/srv/zz_1.0.zip")"
    [ -z "$bad" ] || s2="$H"
    {
        cat "$HERE/tools-fixture.toml"
        for r in "raw|rawtool|raw||$s1|https://example.invalid/rawtool_{version}" "tgz|tgztool|tar.gz|tool-{version}/tgztool|$s2|https://example.invalid/tgz-{version}.tar.gz" \
            "xzt|xztool|tar.xz|tool-{version}/tgztool|$s3|https://example.invalid/xz-{version}.tar.xz" "zipt|ziptool|zip|ziptool|$s4|https://example.invalid/zz_{version}.zip"; do
            IFS='|' read -r n d a m s u <<<"$r"
            printf '\n[[tool]]\nname = "%s"\nkind = "download"\nversion = "1.0"\nreleased = "2020-01-01"\nurl = "%s"\nsha256 = "%s"\narchive = "%s"\n' "$n" "$u" "$s" "$a"
            [ -z "$m" ] || printf 'member = "%s"\n' "$m"
            printf 'dest = "%s"\npurpose = "download test"\ncheck = "echo %s"\nexpect = "%s"\n' "$d" "$n" "$n"
        done
        printf '\n[[tool]]\nname = "unzip"\nkind = "apt"\nversion = "6.0-1"\npurpose = "helper"\ncheck = "echo unzip"\nexpect = "unzip"\n'
        printf '\n[[tool]]\nname = "xz-utils"\nkind = "apt"\nversion = "5.0-1"\npurpose = "helper"\ncheck = "echo xz"\nexpect = "xz"\n'
    } >"$file"
}
dltoml
rc_is "download test manifest validates" 0 "$RT" validate "$dlroot/dl.toml"
rc_is "install-downloads (real, stub curl): verifies, unpacks and installs all four archive kinds" 0 env PATH="$dlroot/stub:$PATH" SRV="$dlroot/srv" "$RT" install-downloads "$dlroot/dl.toml" "$dlroot/bin"
check "install-downloads: the four binaries are installed executable and run" bash -c 'for b in rawtool tgztool xztool ziptool; do [ -x "$1/$b" ] || exit 1; done; [ "$("$1/rawtool")" = "rawtool 1.0" ] && [ "$("$1/ziptool")" = "zip 1.0" ] && [ "$("$1/xztool")" = "tgz 1.0" ]' _ "$dlroot/bin"
rm -rf "$dlroot/bin" && mkdir "$dlroot/bin"
dltoml bad
rc_is "install-downloads: a wrong sha256 stops the install (exit 2)" 2 env PATH="$dlroot/stub:$PATH" SRV="$dlroot/srv" "$RT" install-downloads "$dlroot/dl.toml" "$dlroot/bin"
check "install-downloads: nothing from the bad download is installed" bash -c '[ ! -e "$1/tgztool" ]' _ "$dlroot/bin"
check "install-downloads: the failure names the tool" bash -c 'grep -q "tgz: sha256 mismatch" <<<"$1"' _ "$OUT"

# ======================= (E) the smoke check runs every tool ================================================
# A fake podman runs the generated script with a stub for every tool of the manifest (each prints its `expect`),
# after checking the isolation flags. FAKE_ROOT stands in for the image's /usr/local/bin.
SB="$T/smoke"
mkdir -p "$SB/bin"
cat >"$SB/bin/podman" <<'EOF'
#!/bin/bash
[ "$1" = run ] || exit 9
args=" $* "
for want in "--network none" "--read-only" "--cap-drop ALL" "--pull=never"; do
    case "$args" in *" $want "*) ;; *) echo "isolation flag missing: $want" >&2; exit 97 ;; esac
done
case "$args" in *" PATH=/usr/local/bin:/usr/bin:/bin "*) ;; *) echo "wrong PATH for the tools" >&2; exit 98 ;; esac
last="${@: -1}"
echo "$last" >"$SMOKE_SCRIPT_LOG"
script="$(printf '%s' "$last" | sed "s#/usr/local/bin/#$FAKE_ROOT/usr/local/bin/#g")"
exec env -i PATH="$FAKE_ROOT/usr/local/bin:/usr/bin:/bin" sh -c "$script"
EOF
chmod +x "$SB/bin/podman"
make_tool_root() { # DIR MANIFEST [MODE name] -> stubs for every tool; MODE wrong|missing breaks one tool
    local r="$1" mf="$2" mode="${3:-}" which="${4:-}" name check expect exe
    mkdir -p "$r/usr/local/bin"
    while IFS=$'\t' read -r name check expect; do
        exe="${check%% *}"; exe="${exe##*/}"
        [ "$name" != "$which" ] || { [ "$mode" != missing ] || continue; }
        if [ "$name" = "$which" ] && [ "$mode" = wrong ]; then expect="0.0.0-wrong"; fi
        # tools that share an executable (dpkg-query) print every expected string, one per line
        printf '%s\n' "$expect" >>"$r/usr/local/bin/.out.$exe"
        printf '#!/bin/sh\n/bin/cat "$(dirname "$0")/.out.%s"\n' "$exe" >"$r/usr/local/bin/$exe"
        chmod +x "$r/usr/local/bin/$exe"
    done < <("$RT" smoke-list "$mf")
}
smoke() { # MANIFEST ROOT -> smoke_tools through the fake podman
    FAKE_ROOT="$2" SMOKE_SCRIPT_LOG="$SB/script.log" PATH="$SB/bin:$PATH" RA_TOOLS_MANIFEST="$1" RA_TOOLS="$RT" \
        bash -c '. "$1"; smoke_tools localhost/fake:1' _ "$L/lib.sh"
}
make_tool_root "$SB/ok" "$MF"
rc_is "smoke_tools: every tool reports its pinned version -> passes" 0 smoke "$MF" "$SB/ok"
check "smoke_tools: one ok line per tool in the manifest" bash -c '[ "$(grep -c "^ok " <<<"$1")" -eq "$("$2" smoke-list "$3" | wc -l)" ]' _ "$OUT" "$RT" "$MF"
check "smoke_tools: the script runs the manifest's own check for the python links and for gh" bash -c 'grep -Fq "/usr/local/bin/python3.13 --version" "$1" && grep -Fq "gh --version" "$1"' _ "$SB/script.log"
make_tool_root "$SB/wrong" "$MF" wrong ruff
rc_is "smoke_tools: a tool with another version -> fails" 1 smoke "$MF" "$SB/wrong"
check "smoke_tools: the failure names the tool and the wanted version" bash -c 'grep -q "FAIL ruff: wanted \[ruff 0.17.5\]" <<<"$1"' _ "$OUT"
make_tool_root "$SB/missing" "$MF" missing shellcheck
rc_is "smoke_tools: a tool that is not installed -> fails" 1 smoke "$MF" "$SB/missing"
check "smoke_tools: the failure names the missing tool" bash -c 'grep -q "FAIL shellcheck" <<<"$1"' _ "$OUT"
make_tool_root "$SB/py" "$MF" missing python3.12
rc_is "smoke_tools: a missing /usr/local/bin/python3.12 link -> fails" 1 smoke "$MF" "$SB/py"
check "smoke_tools: the failure names python3.12" bash -c 'grep -q "FAIL python3.12" <<<"$1"' _ "$OUT"
rc_is "smoke_tools: refuses to run without a manifest" 1 env FAKE_ROOT="$SB/ok" PATH="$SB/bin:$PATH" RA_TOOLS="$RT" bash -c '. "$1"; smoke_tools localhost/fake:1' _ "$L/lib.sh"
# a podman that exits 0 and prints nothing (a swallowed run) must not pass as "all tools ok"
mkdir -p "$SB/quiet"
printf '#!/bin/sh\nexit 0\n' >"$SB/quiet/podman"
chmod +x "$SB/quiet/podman"
rc_is "smoke_tools: a run that exits 0 but reports no tool -> fails" 1 env PATH="$SB/quiet:$PATH" RA_TOOLS_MANIFEST="$MF" RA_TOOLS="$RT" bash -c '. "$1"; smoke_tools localhost/fake:1' _ "$L/lib.sh"
check "smoke_tools: that failure says how many tools passed" bash -c 'grep -q "^0 of [0-9]* tools passed" <<<"$1"' _ "$OUT"
# the function is reached from build_check_promote, and a copy that skips it is caught
smoke_tools_wired() { grep -q 'tools_out="$(smoke_tools "$check")"' "$1" && grep -q 'SMOKE CHECK FAILED (tool manifest)' "$1"; }
check "lib: build_check_promote runs smoke_tools on the image under test and fails the build with it" smoke_tools_wired "$L/lib.sh"
grep -v 'smoke_tools "$check"' "$L/lib.sh" >"$T/lib-notools"
check_not "lib: guard bites on a copy that never calls smoke_tools" smoke_tools_wired "$T/lib-notools"
# a smoke check that only counted exit codes would pass this one: the stub prints nothing for ruff
mkdir -p "$SB/silent/usr/local/bin"
cp "$SB/ok/usr/local/bin/"* "$SB/silent/usr/local/bin/"
printf '#!/bin/sh\nexit 0\n' >"$SB/silent/usr/local/bin/ruff"
rc_is "smoke_tools: a tool that exits 0 but prints no version -> fails" 1 smoke "$MF" "$SB/silent"

# ======================= (G) setup-all binds the install to the recorded hashes ==============================
# Daybreak round 1 (h): setup-all printed the nine payload hashes and then ran step 04 WITHOUT --verify-sums, so
# bytes changed after the display were installed unverified. Here setup-all really runs with --apply on a pty
# (needs a terminal), in a copy where phases 00, 02 and 03 are stubs and step 04 is a recorder that does what the
# real --verify-sums does with the file it is given (every sum must match). The real 04 refusal is covered
# by run.sh ("04: ... manifest ... is refused").
SA="$T/sa"
mkdir -p "$SA/stub" "$SA/tmp"
cp -a -- "$RUNNER_DIR" "$SA/runner"
for ph in 00-bootstrap 02-user-and-key 03-packages; do printf '#!/bin/sh\necho "stub phase %s"\n[ "%s" != 03-packages ] || [ ! -e "$RA_TAMPER" ] || printf "x" >>"$RA_TAMPER_FILE"\n' "$ph" "$ph" >"$SA/runner/laptop/$ph.sh"; done
cat >"$SA/runner/laptop/04-install-runner-tools.sh" <<'EOF2'
#!/bin/sh
# recorder standing in for step 04: what it was given, and the check --verify-sums performs
echo "04 args: $*"
sums=""
while [ $# -gt 0 ]; do [ "$1" = --verify-sums ] && sums="$2"; shift; done
[ -n "$sums" ] || { echo "04 stub: no --verify-sums"; exit 0; }
sed 's/^/04 sum: /' "$sums"
here="$(cd "$(dirname "$0")/.." && pwd)"
(cd "$here" && sha256sum -c --quiet "$sums") || { echo "the source files do not match $sums"; exit 3; }
echo "04 stub: sums verified"
EOF2
printf 'echo "stage dir mode: $(stat -Lc %%a "$(dirname "$0")/..") owner: $(stat -Lc %%U "$(dirname "$0")/..") parent mode: $(stat -Lc %%a "$(dirname "$0")/../..") parent owner: $(stat -Lc %%U "$(dirname "$0")/../..")"\n' >>"$SA/runner/laptop/00-bootstrap.sh"
chmod +x "$SA/runner/laptop/"*.sh
cat >"$SA/stub/sudo" <<'EOF2'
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
EOF2
chmod +x "$SA/stub/sudo"
mkdir -p "$SA/root/var/lib"
printf 'ssh-ed25519 %s test\n' "AAAAC3NzaC1lZDI1NTE5AAAAI$(printf 'A%.0s' $(seq 1 40))" >"$SA/runner.pub"
cp "$SA/runner.pub" "$SA/diag.pub"
printf 'RA_RUNNER_USER=runner1\nRA_ADMIN_USER=admin1\nRA_CLAUDE_RO_USER=diag1\nRA_HOSTNAME=runner-example\nRA_CONNECTOR_ADDRS=192.0.2.10\nRA_RESOLVER_ADDRS=198.51.100.53\nRA_VLAN_SUBNETS=198.51.100.0/24\nRA_RUNNER_KEY_FILE=runner.pub\nRA_CLAUDE_RO_KEY_FILE=diag.pub\nRA_NET_HELPER=pasta\nRA_IMAGE_TAG=localhost/test-image:1\n' >"$SA/profile.env"
chmod 0600 "$SA/profile.env"
setup_apply() { # [TAMPER] -> runs setup-all --apply --recorded on a pty, typing the confirmation word
    local tamper="${1:-}"
    rm -f "$SA/tamper"
    [ -z "$tamper" ] || : >"$SA/tamper"
    PTY_PROMPT="Type the word proceed to run every phase above, anything else stops: " PTY_ANSWER=proceed \
        python3 -I "$HERE/pty-answer.py" 60 env PATH="$SA/stub:$PATH" TMPDIR="$SA/tmp" SETUP_TEST_ROOT="$SA/root" \
        RA_TAMPER="$SA/tamper" RA_TAMPER_FILE="$SA/runner/tools.toml" \
        bash "$SA/runner/laptop/setup-all.sh" --profile "$SA/profile.env" --apply --recorded --skip-upgrade
}
SETUP_OUT="$(tr -d '\r' < <(setup_apply) 2>&1)"
phase_tools() { sed -n '/PHASE tools ====/,/PHASE image ====/p' <<<"$SETUP_OUT"; }
check "setup-all: the tools phase runs step 04 with --verify-sums" bash -c 'grep -Eq "^04 args: .*--verify-sums /[^ ]+/payload.sha256" <<<"$1"' _ "$(phase_tools)"
check "setup-all: the sums step 04 verified are the nine files whose hashes were displayed" bash -c '
    sums="$(sed -n "s/^04 sum: //p" <<<"$1")"
    [ "$(wc -l <<<"$sums")" -eq 9 ] || exit 1
    while read -r h f; do grep -Fq "  $h  $f" <<<"$1" || exit 1; done <<<"$sums"' _ "$SETUP_OUT"
check "setup-all: stage_apply_sources creates the stage dir 0711 (execute-only for the phase account)" bash -c 'grep -Eq "^stage dir mode: 711 " <<<"$1"' _ "$SETUP_OUT"
check "setup-all: the stage parent is 0700 and owned by the (stub) root, and is not the marker directory" bash -c 'grep -Eq "^stage dir mode: 711 owner: ([^ ]+) parent mode: 700 parent owner: \1$" <<<"$1"' _ "$SETUP_OUT"
check "setup-all: with untouched files the verified install passes" bash -c 'grep -q "04 stub: sums verified" <<<"$1"' _ "$(phase_tools)"
SETUP_OUT="$(tr -d '\r' < <(setup_apply tamper) 2>&1)"
check "setup-all: a checkout payload changed after confirmation does not replace the staged bytes" bash -c 'grep -q "04 stub: sums verified" <<<"$1" && ! grep -q "do not match" <<<"$1"' _ "$SETUP_OUT"
check "setup-all: the tools phase remains DONE after a post-confirmation checkout change" bash -c 'grep -Eq "tools +DONE" <<<"$1"' _ "$SETUP_OUT"
# negative control: a copy of setup-all that does not pass --verify-sums is caught by the same tests
sed 's/"${VERIFY_ARG\[@\]}" //' "$SA/runner/laptop/setup-all.sh" >"$SA/setup-noverify.sh"
cp "$SA/setup-noverify.sh" "$SA/runner/laptop/setup-all.sh"
SETUP_OUT="$(tr -d '\r' < <(setup_apply tamper) 2>&1)"
check_not "setup-all: guard bites when the tools phase is run without --verify-sums (args show the flag)" bash -c 'grep -Eq "^04 args: .*--verify-sums" <<<"$1"' _ "$SETUP_OUT"

# ======================= (H) staged phases drop to a NON-root account (agent-47#46) ==========================
# The suite normally runs as one user, so the real drop to the admin or runner account never ran: the staging
# directory was root-only 0700, and after setuid() the phase account could not traverse /proc/self/fd/N/..., so
# the first real run died with "Permission denied", exit 126. Here the real launcher python (cut out of
# run_staged_as) runs as namespace root in a user namespace (or as real root) and setuid()s to a different,
# unprivileged uid. The stage directory is owned by the namespace root, so the account is "other" on it.
LA="$T/la"
mkdir -p "$LA"
awk -v q="'" '
    index($0, "python3 -I -c " q) && substr($0, length($0)) == q { grab = 1; next }
    index($0, q " \"$VERIFIED_STAGE\"") == 1 { grab = 0 }
    grab' "$L/setup-all.sh" >"$LA/launcher.py"
cat >"$LA/inner.sh" <<'EOF2'
#!/usr/bin/env bash
# MODE USER LAUNCHER [chown-uid]: build a stage dir like stage_apply_sources, then run the launcher against it
# Env: PARENT_MODE (default 0700), PARENT_OWNER (chown the stage parent to this uid)
set -eu
mode="$1" user="$2" launcher="$3" owner="${4:-}"
pdir="$(mktemp -d "$LA_DIR/parent.XXXXXX")"
chmod "${PARENT_MODE:-0700}" "$pdir"
s="$(mktemp -d "$pdir/verified.XXXXXX")"
chmod "$mode" "$s"
[ -z "${PARENT_OWNER:-}" ] || chown "$PARENT_OWNER" "$pdir"
mkdir -m 0755 "$s/laptop"
printf 'LIB_OK=1\n' >"$s/laptop/lib.sh"
printf 'x = 1\n' >"$s/tools.toml"
printf '%s\n' '. "$(dirname "$0")/lib.sh"' 'cat "$(dirname "$0")/../tools.toml" >/dev/null' 'echo "probe uid=$(id -u) lib=$LIB_OK"' >"$s/laptop/probe.sh"
chmod 0555 "$s/laptop/lib.sh" "$s/tools.toml" "$s/laptop/probe.sh"
[ -z "$owner" ] || chown "$owner" "$s"
digest="$(sha256sum "$s/laptop/probe.sh")"
exec python3 -I "$launcher" "$s" laptop/probe.sh "${digest%% *}" "$user"
EOF2
if [ "$(id -u)" -eq 0 ]; then
    NSRUN=(env)
else
    NSRUN=(unshare --user --map-root-user --map-users=auto --map-groups=auto)
fi
# Without a user namespace mapping (a container with no newuidmap or --map-users) the drop test cannot run:
# that prints a loud SKIP and is not a failure, unless RA_TEST_REQUIRE_NONROOT=1 asks for it to be one.
stage_ns_unavailable() { # prints SKIP, or counts a failure when the capability is required
    if [ "${RA_TEST_REQUIRE_NONROOT:-0}" = 1 ]; then
        bad "stage: the non-root drop test could not run here (needs unshare --map-users=auto or root) and RA_TEST_REQUIRE_NONROOT=1"
    else
        printf 'SKIP: *** stage non-root drop tests NOT RUN: need real root or a working unshare --map-users=auto (newuidmap and /etc/subuid); set RA_TEST_REQUIRE_NONROOT=1 to fail instead ***\n'
    fi
}
SKIP_OUT="$( (PASS=0 FAIL=0; RA_TEST_REQUIRE_NONROOT=0 stage_ns_unavailable; echo "fail-count=$FAIL") 2>&1)"
case "$SKIP_OUT" in *"SKIP: ***"*"fail-count=0"*) ok "stage: an unavailable namespace prints SKIP and counts no failure" ;; *) bad "stage: an unavailable namespace prints SKIP and counts no failure ($SKIP_OUT)" ;; esac
SKIP_OUT="$( (PASS=0 FAIL=0; RA_TEST_REQUIRE_NONROOT=1 stage_ns_unavailable; echo "fail-count=$FAIL") 2>&1)"
case "$SKIP_OUT" in *"FAIL stage:"*"fail-count=1"*) ok "stage: with RA_TEST_REQUIRE_NONROOT=1 an unavailable namespace is a failure" ;; *) bad "stage: with RA_TEST_REQUIRE_NONROOT=1 an unavailable namespace is a failure ($SKIP_OUT)" ;; esac
if "${NSRUN[@]}" python3 -I -c 'import os; os.setuid(65534)' >/dev/null 2>&1; then
    launch() { LA_DIR="$LA" "${NSRUN[@]}" bash "$LA/inner.sh" "$@"; }
    check "stage: the launcher was extracted from setup-all" test -s "$LA/launcher.py"
    rc_is "stage: an unprivileged account (uid 65534, the admin case) runs a phase from the stage dir" 0 launch 0711 nobody "$LA/launcher.py"
    case "$OUT" in *"probe uid=65534 lib=1"*) ok "stage: the phase ran as the unprivileged uid and read its lib and sibling file" ;; *) bad "stage: the phase ran as the unprivileged uid and read its lib and sibling file ($OUT)" ;; esac
    rc_is "stage: a second account (daemon, the runner-user case) runs a phase from the stage dir" 0 launch 0711 daemon "$LA/launcher.py"
    case "$OUT" in *"probe uid=1 lib=1"*) ok "stage: the second account ran as its own uid" ;; *) bad "stage: the second account ran as its own uid ($OUT)" ;; esac
    for bad_mode in 0700 0755 0775 0717 0777 0710 0751; do
        rc_is "stage: launcher refuses stage dir mode $bad_mode" 1 launch "$bad_mode" nobody "$LA/launcher.py"
        case "$OUT" in *"refused: verified setup staging directory changed"*) ok "stage: mode $bad_mode refusal names the staging directory" ;; *) bad "stage: mode $bad_mode refusal names the staging directory ($OUT)" ;; esac
    done
    rc_is "stage: launcher refuses a stage dir owned by another account" 1 launch 0711 nobody "$LA/launcher.py" 65534
    case "$OUT" in *"refused: verified setup staging directory changed"*) ok "stage: wrong-owner refusal names the staging directory" ;; *) bad "stage: wrong-owner refusal names the staging directory ($OUT)" ;; esac
    for pmode in 0755 0750 0705 0777; do
        PARENT_MODE="$pmode" rc_is "stage: launcher refuses a stage parent with mode $pmode" 1 launch 0711 nobody "$LA/launcher.py"
        case "$OUT" in *"refused: verified setup staging parent changed"*) ok "stage: parent mode $pmode refusal names the staging parent" ;; *) bad "stage: parent mode $pmode refusal names the staging parent ($OUT)" ;; esac
    done
    PARENT_OWNER=65534 rc_is "stage: launcher refuses a stage parent owned by another account" 1 launch 0711 nobody "$LA/launcher.py"
    case "$OUT" in *"refused: verified setup staging parent changed"*) ok "stage: wrong-owner parent refusal names the staging parent" ;; *) bad "stage: wrong-owner parent refusal names the staging parent ($OUT)" ;; esac
    # negative control: a launcher that accepts only the old 0700 meets a 0700 dir, reaches bash and dies with 126
    sed 's/ != 0o[0-7]*:/ != 0o700:/' "$LA/launcher.py" >"$LA/launcher-old.py"
    check "stage: negative control rewrote the mode check" bash -c '! cmp -s "$1" "$2"' _ "$LA/launcher.py" "$LA/launcher-old.py"
    rc_is "stage: guard bites: a 0700 stage dir fails for the unprivileged account with exit 126" 126 launch 0700 nobody "$LA/launcher-old.py"
    # ---- agent-47#49: the REAL 04 as the unprivileged admin, with --src @STAGE@ (= /proc/self/fd/N) and --verify-sums.
    # After setuid() the process is non-dumpable, so it cannot readlink /proc/self/fd/N and realpath -e fails there
    # (exit 2, "source folder not found"). A wrapper phase puts a stub sudo first on PATH (it maps root to the current
    # user and runs the command), and a sed'd copy of 04 keeps its verified staging directory under the temp dir;
    # the SRC handling under test is untouched. Dry-run, so nothing else is changed.
    cat >"$LA/inner2.sh" <<'EOF2'
#!/usr/bin/env bash
# LAUNCHER SRCARG SUMSMODE: SRCARG is the --src value (or "none"), SUMSMODE is sums or nosums
# Env: LA_DIR, RUNNER_SRC (the runner folder to copy the files from)
set -eu
launcher="$1" srcarg="$2" sumsmode="$3"
w="$(mktemp -d "$LA_DIR/p49.XXXXXX")"
chmod 0777 "$w"   # the unprivileged account creates the verified staging directory (vb) in here
mkdir -m 0755 "$w/stub"
cat >"$w/stub/sudo" <<'EOF3'
#!/usr/bin/env bash
args=()
for arg in "$@"; do
    case "$arg" in
    root) if [ "${args[-1]:-}" = -o ]; then arg="$(id -un)"; else arg="$(id -gn)"; fi ;;
    esac
    args+=("$arg")
done
exec "${args[@]}"
EOF3
chmod 0755 "$w/stub/sudo"
pdir="$w/parent"; mkdir -m 0700 "$pdir"
s="$pdir/verified.0123456789abcdef0123456789abcdef"; mkdir -m 0711 "$s"; mkdir -m 0755 "$s/laptop"
for f in ra-runner-entrypoint ra-runner-sweep ra-archive-extract ra-build-requires ra-tools tools.toml Containerfile.runner laptop/lib.sh laptop/05-build-image.sh; do
    cp "$RUNNER_SRC/$f" "$s/$f"
done
sed -e "s|VERIFIED_BASE=/var/lib/ra-runner-install|VERIFIED_BASE=$w/vb|" \
    -e "s|\^/var/lib/ra-runner-install/|^$w/vb/|" "$RUNNER_SRC/laptop/04-install-runner-tools.sh" >"$s/laptop/04-install-runner-tools.sh"
printf '%s\n' "export PATH=\"$w/stub:\$PATH\"" 'exec bash "$(dirname -- "$0")/04-install-runner-tools.sh" "$@"' >"$s/laptop/wrap.sh"
(cd "$s" && sha256sum ra-runner-entrypoint ra-runner-sweep ra-archive-extract ra-build-requires ra-tools tools.toml Containerfile.runner laptop/lib.sh laptop/05-build-image.sh) >"$w/payload.sha256"
printf '%s\n' RA_IMAGE_TAG=ra-runner:test RA_RUNNER_USER=daemon >"$w/profile.env"
chmod 0644 "$w/payload.sha256" "$w/profile.env"
chmod 0555 "$s"/laptop/* "$s"/ra-* "$s/tools.toml" "$s/Containerfile.runner"
args=(--profile "$w/profile.env")
case "$srcarg" in none) ;; *) args+=(--src "$srcarg") ;; esac
[ "$sumsmode" = nosums ] || args+=(--verify-sums "$w/payload.sha256")
digest="$(sha256sum "$s/laptop/wrap.sh")"
exec python3 -I "$launcher" "$s" laptop/wrap.sh "${digest%% *}" nobody "${args[@]}"
EOF2
    # the profile and the sums file are read by name, and $T sits under a home directory the unprivileged account cannot
    # traverse, so this block works in its own small directory under /tmp (removed by its exact path below)
    W49="$(mktemp -d /tmp/ra-test-49.XXXXXX)"
    chmod 0755 "$W49"
    launch49() { LA_DIR="$W49" RUNNER_SRC="${RUNNER_SRC_OVERRIDE:-$RUNNER_DIR}" "${NSRUN[@]}" bash "$LA/inner2.sh" "$@"; }
    rc_is "agent-47#49: the real 04 as the unprivileged admin accepts --src @STAGE@ with --verify-sums (dry-run)" 0 launch49 "$LA/launcher.py" @STAGE@ sums
    case "$OUT" in *"checksum file matches"*) ok "agent-47#49: the staged source bytes were verified through the fd path" ;; *) bad "agent-47#49: the staged source bytes were verified through the fd path ($OUT)" ;; esac
    case "$OUT" in *"Source folder: /proc/self/fd/"*) ok "agent-47#49: the source folder stays the fd path (not resolved)" ;; *) bad "agent-47#49: the source folder stays the fd path ($OUT)" ;; esac
    rc_is "agent-47#49: with no --src the default source (the stage dir) works as well" 0 launch49 "$LA/launcher.py" none sums
    rc_is "agent-47#49: an fd path without --verify-sums is refused (nothing binds the bytes)" 3 launch49 "$LA/launcher.py" @STAGE@ nosums
    case "$OUT" in *"an inherited directory handle is not bound"*"pass --verify-sums"*) ok "agent-47#49: the refusal names the fd path and tells the admin to use --verify-sums" ;; *) bad "agent-47#49: the refusal names the fd path and tells the admin to use --verify-sums ($OUT)" ;; esac
    rc_is "agent-47#49: a path that only starts like an fd path is not treated as one" 2 launch49 "$LA/launcher.py" /proc/self/fd/4/../../x sums
    "${NSRUN[@]}" rm -rf --one-file-system -- "$W49" || true
    # the wrong-owner case left a directory owned by a mapped uid: remove it from inside the namespace (exact path)
    "${NSRUN[@]}" rm -rf --one-file-system -- "$LA" || true
else
    stage_ns_unavailable
fi

# ---- the lib.sh helpers that create /var/lib/ra-runner-setup must leave the stage parent alone -------------------
# file_provenance_finish and write_account_marker (ensure_dir) run install -d -m 0755 on the marker directory. If the
# stage lived under it, its parent would become world-listable (Daybreak F-01). The helpers run for real on a temp
# prefix (paths rewritten like uploads.sh does); the stage parent path is read from setup-all.sh.
HP="$T/helpers"
mkdir -p "$HP/stub" "$HP/tmp" "$HP/root/var/lib"
sed -e "s|/var/lib/ra-runner-setup|$HP/root/var/lib/ra-runner-setup|g" "$L/lib.sh" >"$HP/lib.sh"
cat >"$HP/stub/sudo" <<'EOF2'
#!/usr/bin/env bash
args=()
for arg in "$@"; do
    case "$arg" in
    root) if [ "${args[-1]:-}" = -o ]; then arg="$(id -un)"; else arg="$(id -gn)"; fi ;;
    root:root) arg="$(id -un):$(id -gn)" ;;
    esac
    args+=("$arg")
done
exec "${args[@]}"
EOF2
chmod +x "$HP/stub/sudo"
stage_parent_mode_after_helpers() { # PARENT-PATH -> prints the mode of that directory after the helpers ran
    local parent="$1"
    rm -rf -- "$HP/root/var/lib/ra-runner-setup" "$HP/root/var/lib/ra-runner-stage"
    mkdir -p -m 0700 -- "$HP/root$parent"
    chmod 0700 "$HP/root$parent"
    PATH="$HP/stub:$PATH" HP="$HP" bash -c '
        . "$HP/lib.sh"
        APPLY=1 RA_YES=1 PRIV=(sudo) RA_TMPDIR="$HP/tmp"
        write_account_marker runner "$(id -un)" >/dev/null
        PROV_TRACK=1 PROV_EXISTED=0 LAST=done
        file_provenance_finish /usr/local/lib/ra-test-file >/dev/null
    ' >"$HP/helpers.out" 2>&1 || { cat "$HP/helpers.out"; return 1; }
    stat -c %a -- "$HP/root$parent"
}
STAGE_PARENT_PATH="$(sed -n 's/^STAGE_PARENT=//p' "$L/setup-all.sh")"
check "stage: setup-all names a stage parent" test -n "$STAGE_PARENT_PATH"
check "stage: the stage parent is not the marker directory the helpers manage" test "$STAGE_PARENT_PATH" != /var/lib/ra-runner-setup
if [ -n "$STAGE_PARENT_PATH" ]; then
    rc_is "stage: the lib.sh helpers run on the temp prefix" 0 stage_parent_mode_after_helpers "$STAGE_PARENT_PATH"
    [ "$OUT" = 700 ] && ok "stage: the stage parent is still 0700 after file_provenance_finish and write_account_marker" || bad "stage: the stage parent is still 0700 after file_provenance_finish and write_account_marker (mode $OUT)"
fi
# negative control: pointed at the old parent, the same helpers turn it 0755, so the assertion bites
OUT="$(stage_parent_mode_after_helpers /var/lib/ra-runner-setup 2>&1)" || true
[ "$OUT" = 755 ] && ok "stage: guard bites: the old parent (/var/lib/ra-runner-setup) ends 0755 after the helpers" || bad "stage: guard bites: the old parent ends 0755 after the helpers (mode $OUT)"

# ======================= (F) the docs and the example ======================================================
DOC="$REPO/docs/deployment/runner-tools.md"
check "docs/runner-tools.md exists and explains every key a tool entry may carry" bash -c '
    [ -f "$1" ] && for k in name kind version purpose check expect ref digest url sha256 archive member dest schema_version pip_dep; do grep -Fq "\`$k\`" "$1" || { echo "undocumented: $k"; exit 1; }; done' _ "$DOC"
check "docs/runner-tools.md names every kind and the commands of ra-tools" bash -c '
    for w in apt image uv-python download pip validate build-args smoke-list record install-apt install-downloads install-pip; do grep -Fq "$w" "$1" || exit 1; done' _ "$DOC"
check "docs/runner-tools.md says the Proxmox builder reads the same file unchanged" bash -c 'grep -Fq "Proxmox" "$1" && grep -Fq "unchanged" "$1"' _ "$DOC"
sed 's/`sha256`//g' "$DOC" >"$T/doc-nosha"
check_not "docs guard bites on a copy that no longer documents sha256" bash -c 'grep -Fq "\`sha256\`" "$1"' _ "$T/doc-nosha"
check "example profile carries no tool pin" bash -c '! grep -Eq "^RA_(UV|PY3|CHROMIUM|CURL|GIT|DEBIAN|NODE)" "$1"' _ "$REPO/contracts/examples/runner.env.example"

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
