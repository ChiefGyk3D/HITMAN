#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Automated GYST CI offline parity tests (ChiefGyk3D/agent-47#76).
# Verifies that runner/tools.toml lists every required offline GYST parity tool, pins the GYST-matched
# download binaries to their exact versions and sha256 digests, includes the baseline apt tools in the
# profile Containerfiles, and documents the two-tier offline vs networked scanner boundary.
#
#   bash tests/runner/gyst-parity.sh
#   GYST_DIR=/path/to/git-your-ship-together bash tests/runner/gyst-parity.sh
#   RUNNER_DIR=/path/to/copy bash tests/runner/gyst-parity.sh
#
# Plain bash; nothing here builds images, touches the network, or modifies the host.

set -u
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd -- "$HERE/../.." && pwd)"
RUNNER_DIR="${RUNNER_DIR:-$REPO/bladerunner/runner}"
RT="$RUNNER_DIR/ra-tools"
MF="$RUNNER_DIR/tools.toml"
PDIR="$RUNNER_DIR/profiles"
DOC="$REPO/docs/deployment/runner-tools.md"
# shellcheck source=common.sh
. "$HERE/common.sh"

# Parse the manifest once into a normalized dump so field lookups stay fast, while still exercising
# ra-tools validate and dry-run installs directly.
DUMP_FILE="$T/manifest.dump"
rc_is "gyst-parity: tools.toml passes ra-tools validate" 0 "$RT" validate "$MF"
rc_is "gyst-parity: ra-tools dump succeeds" 0 bash -c '"$1" dump "$2" >"$3"' _ "$RT" "$MF" "$DUMP_FILE"

dump_field() { # DUMP_FILE TOOL_NAME FIELD -> prints field value
    awk -F'\t' -v name="$2" -v key="$3" '
        $1 == "tool" && $3 == "name" && $4 == name { idx = $2 }
        $1 == "tool" && $3 == key { val[$2] = $4 }
        END {
            if (idx == "" || !(idx in val)) exit 1
            print val[idx]
        }
    ' "$1"
}

dump_tool_names() { # DUMP_FILE -> one tool name per line
    awk -F'\t' '$1 == "tool" && $3 == "name" { print $4 }' "$1"
}

# ======================= 1. required offline GYST parity toolset ===========================================
REQUIRED_OFFLINE_TOOLS=(
    actionlint
    zizmor
    shellcheck
    shfmt
    hadolint
    gitleaks
    opa
    ruff
    mypy
    pytest
    pytest-xdist
    openssh-client
    jq
    rsync
    gh
    uv
)

dump_has_all_parity_tools() { # DUMP_FILE
    local df="$1" listed t
    [ -s "$df" ] || return 1
    listed="$(dump_tool_names "$df")" || return 1
    for t in "${REQUIRED_OFFLINE_TOOLS[@]}"; do
        grep -Fxq -- "$t" <<<"$listed" || return 1
    done
}

LISTED_TOOLS="$(dump_tool_names "$DUMP_FILE")"
for t in "${REQUIRED_OFFLINE_TOOLS[@]}"; do
    check "gyst-parity: manifest includes offline parity tool $t" bash -c 'grep -Fxq -- "$1" <<<"$2"' _ "$t" "$LISTED_TOOLS"
done
check "gyst-parity: all 16 required offline GYST parity tools are present" dump_has_all_parity_tools "$DUMP_FILE"

# negative controls: verify each mutation applies cleanly before asserting the guard bites
mutate_manifest() { # OUT_NAME SED_EXPR -> writes mutated manifest and dump
    local out_mf="$T/$1.toml" out_dump="$T/$1.dump"
    sed -e "$2" "$MF" >"$out_mf" || return 1
    [ -s "$out_mf" ] && ! cmp -s "$MF" "$out_mf" || return 1
    "$RT" dump "$out_mf" >"$out_dump" || return 1
    [ -s "$out_dump" ]
}

for removed in gitleaks opa hadolint rsync; do
    check "gyst-parity: mutation removes $removed cleanly" mutate_manifest "mf-no-$removed" "s/^name = \"$removed\"\$/name = \"$removed-missing\"/"
    check_not "gyst-parity: guard bites when $removed is removed" dump_has_all_parity_tools "$T/mf-no-$removed.dump"
done

# ======================= 2. exact pins for newly added and GYST-matched tools ==============================
check_download_pin() { # DUMP_FILE NAME VER SHA ARCHIVE MEMBER DEST URL_SUBSTR EXPECT
    local df="$1" name="$2" want_ver="$3" want_sha="$4" want_arch="$5" want_member="$6" want_dest="$7" want_url="$8" want_exp="$9"
    local kind ver sha arch dest url exp member=""
    [ -s "$df" ] || return 1
    kind="$(dump_field "$df" "$name" kind)" || return 1
    ver="$(dump_field "$df" "$name" version)" || return 1
    sha="$(dump_field "$df" "$name" sha256)" || return 1
    arch="$(dump_field "$df" "$name" archive)" || return 1
    dest="$(dump_field "$df" "$name" dest)" || return 1
    url="$(dump_field "$df" "$name" url)" || return 1
    exp="$(dump_field "$df" "$name" expect)" || return 1
    if [ "$want_arch" != raw ]; then
        member="$(dump_field "$df" "$name" member)" || return 1
    elif dump_field "$df" "$name" member >/dev/null 2>&1; then
        return 1
    fi
    [ "$kind" = download ] &&
        [ "$ver" = "$want_ver" ] &&
        [ "$sha" = "$want_sha" ] &&
        [ "$arch" = "$want_arch" ] &&
        [ "$member" = "$want_member" ] &&
        [ "$dest" = "$want_dest" ] &&
        [[ "$url" == *"$want_url"* ]] &&
        [ "$exp" = "$want_exp" ]
}

check "gyst-parity: gitleaks 8.30.1 matches GYST security.yml tarball and sha256" \
    check_download_pin "$DUMP_FILE" gitleaks 8.30.1 \
    551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb \
    tar.gz gitleaks gitleaks "gitleaks_{version}_linux_x64.tar.gz" "8.30.1"

check "gyst-parity: opa 1.22.0 matches GYST tofu-ci.yml static binary and sha256" \
    check_download_pin "$DUMP_FILE" opa 1.22.0 \
    791790254c598a942eb140959bcec9a47f844535a632fd01d11d870ba2a47047 \
    raw "" opa "opa_linux_amd64_static" "Version: 1.22.0"

check "gyst-parity: hadolint 2.15.1 matches GYST container-release.yml static binary and sha256" \
    check_download_pin "$DUMP_FILE" hadolint 2.15.1 \
    c7187db94eeeeca956519a6af171adc31453941a1e777961f6e680f697c8c507 \
    raw "" hadolint "hadolint-linux-x86_64" "2.15.1"

check "gyst-parity: shellcheck 0.11.0 matches GYST bash-ci.yml sha256" \
    check_download_pin "$DUMP_FILE" shellcheck 0.11.0 \
    8c3be12b05d5c177a04c29e3c78ce89ac86f1595681cab149b65b97c4e227198 \
    tar.xz "shellcheck-v{version}/shellcheck" shellcheck "shellcheck-v{version}.linux.x86_64.tar.xz" "version: 0.11.0"

check "gyst-parity: shfmt 3.14.1 matches GYST bash-ci.yml sha256" \
    check_download_pin "$DUMP_FILE" shfmt 3.14.1 \
    76e77641faa025814b77f153b29796b8e6fa2fca03e0c76a691608b86c7ea7bf \
    raw "" shfmt "shfmt_v{version}_linux_amd64" "v3.14.1"

check "gyst-parity: tofu 1.13.2 matches GYST tofu-ci.yml sha256" \
    check_download_pin "$DUMP_FILE" tofu 1.13.2 \
    723bebb0df8411daff1e5fc3862e28ff5581fe5634087f4c29a9aa41d78208b5 \
    zip tofu tofu "tofu_{version}_linux_amd64.zip" "OpenTofu v1.13.2"

check "gyst-parity: tflint 0.65.0 matches GYST tofu-ci.yml sha256" \
    check_download_pin "$DUMP_FILE" tflint 0.65.0 \
    d4c545ed2e29d6338604b586f34f544f380f70f243aa72f7b484713835eaec61 \
    zip tflint tflint "tflint_linux_amd64.zip" "0.65.0"

check "gyst-parity: mutation changes gitleaks sha256 cleanly" \
    mutate_manifest "mf-badsha" 's/551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb/0000000000000000000000000000000000000000000000000000000000000000/'
check_not "gyst-parity: pin guard bites on a mutated gitleaks sha256" \
    check_download_pin "$T/mf-badsha.dump" gitleaks 8.30.1 \
    551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb \
    tar.gz gitleaks gitleaks "gitleaks_{version}_linux_x64.tar.gz" "8.30.1"

rsync_pinned() { # DUMP_FILE
    local df="$1" kind ver chk exp
    [ -s "$df" ] || return 1
    kind="$(dump_field "$df" rsync kind)" || return 1
    ver="$(dump_field "$df" rsync version)" || return 1
    chk="$(dump_field "$df" rsync check)" || return 1
    exp="$(dump_field "$df" rsync expect)" || return 1
    [ "$kind" = apt ] && [[ "$ver" == *+deb13u* ]] && [ "$chk" = "rsync --version" ] && [ "$exp" = "3.5.0" ]
}
check "gyst-parity: rsync is an apt tool pinned to Debian trixie with version check" rsync_pinned "$DUMP_FILE"
check_not "gyst-parity: rsync guard bites when rsync is missing" rsync_pinned "$T/mf-no-rsync.dump"

# ======================= 3. dry-run install plans include gitleaks, opa and rsync ==========================
rc_is "gyst-parity: install-downloads dry-run plans gitleaks and opa" 0 env RA_TOOLS_DRY=1 "$RT" install-downloads "$MF" "$T/bin"
check "gyst-parity: install-downloads dry-run fetches and unpacks gitleaks tar.gz" bash -c '
    grep -Fq "gitleaks_8.30.1_linux_x64.tar.gz" <<<"$1" &&
    grep -Fq "551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb" <<<"$1" &&
    grep -Fq "tar -xzf" <<<"$1" &&
    grep -Fq -- "-- gitleaks" <<<"$1" &&
    grep -Fq "/gitleaks" <<<"$1"' _ "$OUT"
check "gyst-parity: install-downloads dry-run fetches and installs opa raw binary" bash -c '
    grep -Fq "opa_linux_amd64_static" <<<"$1" &&
    grep -Fq "791790254c598a942eb140959bcec9a47f844535a632fd01d11d870ba2a47047" <<<"$1" &&
    grep -Fq "/opa" <<<"$1"' _ "$OUT"
check "gyst-parity: install-downloads dry-run fetches and installs hadolint raw binary" bash -c '
    grep -Fq "hadolint-linux-x86_64" <<<"$1" &&
    grep -Fq "c7187db94eeeeca956519a6af171adc31453941a1e777961f6e680f697c8c507" <<<"$1" &&
    grep -Fq "/hadolint" <<<"$1"' _ "$OUT"

rc_is "gyst-parity: install-apt dry-run includes rsync at pinned version" 0 env RA_TOOLS_DRY=1 "$RT" install-apt "$MF"
check "gyst-parity: install-apt dry-run names rsync=3.5.0+ds1-0+deb13u2" bash -c 'grep -Fq " rsync=3.5.0+ds1-0+deb13u2" <<<"$1"' _ "$OUT"

# ======================= 4. Containerfile profile coverage =================================================
for p in py311 py312 py313 gyst-sec; do
    cf="$PDIR/Containerfile.$p"
    check "gyst-parity: $p profile installs jq, openssh-client and rsync" bash -c '
        line="$(grep "^RUN ra-tools install-apt " "$1")"
        grep -qw jq <<<"$line" && grep -qw openssh-client <<<"$line" && grep -qw rsync <<<"$line"' _ "$cf"
    check "gyst-parity: $p profile installs manifest downloads (gitleaks, opa, hadolint, ...)" grep -Fq "ra-tools install-downloads /usr/share/ra-runner/tools.toml /usr/local/bin" "$cf"
done
check "gyst-parity: gyst-sec profile installs manifest pip tools and defaults ZIZMOR_OFFLINE=true without Node or Chromium" bash -c '
    grep -Fq "ra-tools install-pip /usr/share/ra-runner/tools.toml /opt/ra-tools /usr/local/bin" "$1" &&
    grep -Fq "ZIZMOR_OFFLINE=true" "$1" &&
    ! grep -Eqi "NODE_IMAGE|chromium|fonts-" "$1"' _ "$PDIR/Containerfile.gyst-sec"

check "gyst-parity: node profile installs jq, openssh-client and rsync without Python or Chromium" bash -c '
    line="$(grep "^RUN ra-tools install-apt " "$1")"
    grep -qw jq <<<"$line" && grep -qw openssh-client <<<"$line" && grep -qw rsync <<<"$line" &&
    ! grep -Eqi "uv python|python3\.1|UV_IMAGE|chromium|fonts-" "$1"' _ "$PDIR/Containerfile.node"

for cf in "$RUNNER_DIR/Containerfile.runner" "$PDIR/Containerfile.visual"; do
    check "gyst-parity: ${cf##*/} installs all manifest apt tools and downloads" bash -c '
        grep -Eq "^RUN ra-tools install-apt /usr/share/ra-runner/tools\.toml[[:space:]]*(\\\\)?$" "$1" &&
        grep -Fq "ra-tools install-downloads /usr/share/ra-runner/tools.toml /usr/local/bin" "$1"' _ "$cf"
done

# ======================= 5. docs cover parity additions and two-tier boundary ==============================
check "gyst-parity: docs/runner-tools.md documents gitleaks, opa, hadolint, rsync, gyst-sec and the two-tier boundary" bash -c '
    for token in gitleaks 8.30.1 opa 1.22.0 hadolint 2.15.1 rsync gyst-sec trivy 0.76.1 semgrep 1.190.0 pip-audit 2.10.1 "--network none"; do
        grep -Fq -- "$token" "$1" || { echo "missing doc token: $token"; exit 1; }
    done' _ "$DOC"

# ======================= 6. optional live cross-check against a sibling GYST checkout ======================
if [ -n "${GYST_DIR:-}" ]; then
    if [ ! -d "$GYST_DIR/.github/workflows" ]; then
        bad "gyst-live: GYST_DIR ($GYST_DIR) is missing .github/workflows directory"
    else
        gyst_wf_ok=1
        for req_wf in security.yml tofu-ci.yml bash-ci.yml container-release.yml ci.yml; do
            wf_path="$GYST_DIR/.github/workflows/$req_wf"
            if [ -f "$wf_path" ] && [ -r "$wf_path" ]; then
                ok "gyst-live: required workflow $req_wf is present and readable"
            else
                bad "gyst-live: GYST_DIR ($GYST_DIR) is missing readable workflow $req_wf"
                gyst_wf_ok=0
            fi
        done
        if [ "$gyst_wf_ok" -eq 1 ]; then
            gyst_input_default() { # WORKFLOW INPUT_NAME
                awk -v key="$2:" '
                    $1 == key { found = 1; next }
                    found && $1 == "default:" {
                        sub(/^[^:]*:[[:space:]]*/, "")
                        gsub(/^["'\'']|["'\'']$/, "")
                        print
                        exit
                    }
                    found && /^      [a-zA-Z0-9_-]+:/ { exit }
                ' "$GYST_DIR/.github/workflows/$1"
            }
            for spec in \
                "security.yml:gitleaks-version:gitleaks-sha256:gitleaks" \
                "tofu-ci.yml:opa-version:opa-sha256:opa" \
                "bash-ci.yml:shellcheck-version:shellcheck-sha256:shellcheck" \
                "bash-ci.yml:shfmt-version:shfmt-sha256:shfmt" \
                "container-release.yml:hadolint-version:hadolint-sha256-amd64:hadolint" \
                "tofu-ci.yml:tofu-version:tofu-sha256:tofu" \
                "tofu-ci.yml:tflint-version:tflint-sha256:tflint"; do
                IFS=: read -r wf ver_key sha_key tool_name <<<"$spec"
                gyst_ver="$(gyst_input_default "$wf" "$ver_key")"
                gyst_sha="$(gyst_input_default "$wf" "$sha_key")"
                mf_ver="$(dump_field "$DUMP_FILE" "$tool_name" version)"
                mf_sha="$(dump_field "$DUMP_FILE" "$tool_name" sha256)"
                check "gyst-live ($wf): $tool_name version matches GYST ($gyst_ver)" bash -c '[ -n "$1" ] && [ "$2" = "$1" ]' _ "$gyst_ver" "$mf_ver"
                check "gyst-live ($wf): $tool_name sha256 matches GYST" bash -c '[ -n "$1" ] && [ "$2" = "$1" ]' _ "$gyst_sha" "$mf_sha"
            done
            mf_zizmor="$(dump_field "$DUMP_FILE" zizmor version)"
            mf_ruff="$(dump_field "$DUMP_FILE" ruff version)"
            printf 'NOTE gyst-live: pip tool versions in tools.toml: zizmor=%s, ruff=%s (alignment plan in docs/runner-tools.md)\n' "$mf_zizmor" "$mf_ruff"
        fi
    fi
fi

# Negative controls for fail-closed GYST_DIR handling (guarded against recursion).
if [ -z "${_GYST_PARITY_NEG_CTRL:-}" ]; then
    rc_is "gyst-parity: mistyped or nonexistent GYST_DIR fails non-zero" 1 \
        env _GYST_PARITY_NEG_CTRL=1 GYST_DIR="$T/nonexistent-gyst" RUNNER_DIR="$RUNNER_DIR" bash "$HERE/gyst-parity.sh"
    check "gyst-parity: mistyped or nonexistent GYST_DIR prints FAIL line" bash -c 'grep -Eq "^FAIL gyst-live:.*missing \.github/workflows" <<<"$1"' _ "$OUT"

    mkdir -p "$T/incomplete-gyst/.github/workflows"
    : >"$T/incomplete-gyst/.github/workflows/security.yml"
    rc_is "gyst-parity: incomplete GYST_DIR (missing workflow files) fails non-zero" 1 \
        env _GYST_PARITY_NEG_CTRL=1 GYST_DIR="$T/incomplete-gyst" RUNNER_DIR="$RUNNER_DIR" bash "$HERE/gyst-parity.sh"
    check "gyst-parity: incomplete GYST_DIR prints FAIL lines for missing workflows" bash -c '
        grep -Eq "^FAIL gyst-live:.*missing readable workflow tofu-ci\.yml" <<<"$1" &&
        grep -Eq "^FAIL gyst-live:.*missing readable workflow bash-ci\.yml" <<<"$1" &&
        grep -Eq "^FAIL gyst-live:.*missing readable workflow ci\.yml" <<<"$1"' _ "$OUT"
fi

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
