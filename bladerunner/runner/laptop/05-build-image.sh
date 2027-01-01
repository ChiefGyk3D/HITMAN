#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# 05-build-image: build Containerfile.runner as the UNPRIVILEGED RUNNER USER, rootless,
# with base images and selected direct packages pinned, and record the image digest. Run AFTER steps 02, 03 and 04.
#
# Run it as the runner user (step 04 stages it and prints this command):
#   (cd / && sudo -u <RUNNER> -H bash /srv/ra-runner/build/laptop/05-build-image.sh \
#       --pins /srv/ra-runner/build/laptop/ra-pins.env --user <RUNNER> [--resolve | --apply])
# The cd / matters: the runner cannot read your current directory and podman fails with
# "cannot chdir ... Permission denied".
#
# usage: 05-build-image.sh --pins FILE --user NAME [--resolve] [--rebuild] [--apply]
#   --pins      the pins file written by step 04 (KEY=VALUE, read as data, never sourced). It holds only
#               RA_IMAGE_TAG. Every tool pin (base images and digests, uv, Pythons, apt packages, downloads,
#               Python tools) comes from the tool manifest tools.toml staged next to the Containerfile; the
#               script REFUSES to run (exit 2/3) unless `ra-tools validate` accepts that manifest.
#   --resolve   pulls the three image references listed in the manifest and PRINTS the registry digest
#               next to the digest the manifest pins, so you can verify a pin against the publisher
#               before you change it; builds nothing.
#   --rebuild   build even if the image tag already exists
#
# The earlier --auto-digests and --accept-current-curl modes are gone: they pulled by tag or
# took today's archive candidate, which is exactly the unpinned build ai-hardening#13 finding 2
# rejected. A pin is a value you reviewed.
#
# Fact status (INFERRED):
#   rootless podman works for this account only if user namespaces are allowed (01 shows the
#   AppArmor restriction); a user-namespace or AppArmor error STOPS here (its own approval).
#   `podman image inspect --format '{{.Digest}}'` prints the manifest digest of the pulled image.
#
# The build downloads from the internet (base images, Debian packages, Python builds by uv).
# That is allowed here and only here; jobs run with no network in phase 2.

set -Eeuo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"

PINS="" RESOLVE=0 REBUILD=0
usage() { echo "usage: $0 --pins FILE --user NAME [--resolve] [--rebuild] [--apply]"; }
while [ $# -gt 0 ]; do
    case "$1" in
    --apply) APPLY=1; shift ;;
    --pins) need_value "$1" $#; PINS="$2"; shift 2 ;;
    --resolve) RESOLVE=1; shift ;;
    --rebuild) REBUILD=1; shift ;;
    --user) need_value "$1" $#; set_user "$2"; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" 2 ;;
    esac
done
[ -n "$PINS" ] || { usage >&2; die "--pins is required" 2; }
PROFILE_FILE="$PINS"
load_profile

IMAGE_TAG="$(prof RA_IMAGE_TAG)"

BASE=/srv/ra-runner
BUILD_DIR="$BASE/build"
MANIFEST="$BUILD_DIR/tools.toml"
RA_TOOLS="$BUILD_DIR/ra-tools"

unset_pins=()
[[ $IMAGE_TAG =~ ^[a-z0-9./_:-]+$ ]] || unset_pins+=("RA_IMAGE_TAG (malformed or empty)")
if [ "${#unset_pins[@]}" -gt 0 ]; then
    err "refusing to run: these pins are unset or malformed:"
    for u in "${unset_pins[@]}"; do err "  - $u"; done
    exit 2
fi
resolve_user

banner "05 build image (runner user)" \
    "builds from the pinned tool manifest: pulls base images by digest and builds $IMAGE_TAG in the runner's rootless image store (a few GB), writes $BUILD_DIR/image-record.txt" \
    "podman rmi $IMAGE_TAG ; or 99-uninstall.sh (podman system reset)" \
    "the runner account, no sudo"
require_runner_user
# podman chdirs into the inherited working directory; an admin home is unreadable here.
cd -- "$BUILD_DIR" 2>/dev/null || cd -- / || die "cannot change to a readable working directory" 3
init_tmp
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
[ -d "$XDG_RUNTIME_DIR" ] || die "no $XDG_RUNTIME_DIR: linger is not enabled for the runner (step 02)" 3
command -v podman >/dev/null 2>&1 || die "podman not installed (step 03)" 3
[ -f "$BUILD_DIR/Containerfile.runner" ] || die "$BUILD_DIR/Containerfile.runner missing (step 04 stages it)" 3
[ -f "$MANIFEST" ] && [ -x "$RA_TOOLS" ] || die "$MANIFEST or $RA_TOOLS missing (step 04 stages them)" 3
"$RA_TOOLS" validate "$MANIFEST" || die "the tool manifest is not valid; nothing was built" 2
# The build inputs come from the manifest and nowhere else: no second list of pins.
mapfile -t BUILD_ARGS < <("$RA_TOOLS" build-args "$MANIFEST")
declare -A BA=()
for kv in "${BUILD_ARGS[@]}"; do BA["${kv%%=*}"]="${kv#*=}"; done
for k in DEBIAN_IMAGE NODE_IMAGE UV_IMAGE UV_VERSION PY311_VERSION PY312_VERSION PY313_VERSION; do
    [ -n "${BA[$k]:-}" ] || die "the manifest gave no $k" 2
done
PY311="${BA[PY311_VERSION]}" PY312="${BA[PY312_VERSION]}" PY313="${BA[PY313_VERSION]}"
export RA_TOOLS_MANIFEST="$MANIFEST" RA_TOOLS
free_gb="$(df --output=avail -BG "$BUILD_DIR" | tail -n 1 | tr -dc '0-9')"
[ "${free_gb:-0}" -ge 10 ] || die "less than 10 GB free at $BUILD_DIR" 3
say "Manifest accepted: uv ${BA[UV_VERSION]}, Python $PY311 $PY312 $PY313; free disk ${free_gb} GB."

if [ "$RESOLVE" -eq 1 ]; then
    say ""
    say "RESOLVE: pulls each image reference listed in the manifest and prints the registry digest next to"
    say "the digest the manifest pins. A difference means the tag moved or the pin is wrong; verify against the"
    say "publisher and your 7-day hold before you change tools.toml. Nothing is built."
    for k in DEBIAN_IMAGE NODE_IMAGE UV_IMAGE; do
        ref="${BA[$k]%@*}"
        run_change "pull $ref" podman pull "$ref"
        if [ "$LAST" = done ]; then
            say "  $ref"
            say "    registry: $(podman image inspect --format '{{.Digest}}' "$ref")"
            say "    manifest: ${BA[$k]#*@}"
        fi
        add_undo "podman rmi $ref   (only if you do not build)"
    done
    finish
fi

CAND="$(candidate_tag "$IMAGE_TAG")"
# Any exit (a failed check, a failed build, Ctrl-C) removes the candidate tag; the service tag is only ever
# moved by build_check_promote after every check passed.
trap 'discard_image "${RA_CANDIDATE:-}"; rm -rf -- "$RA_TMPDIR"' EXIT
build=(podman build -f "$BUILD_DIR/Containerfile.runner")
for kv in "${BUILD_ARGS[@]}"; do build+=(--build-arg "$kv"); done
build+=(-t "$CAND" "$BUILD_DIR")
build_check_promote "$IMAGE_TAG" "$CAND" "$REBUILD" "$PY311" "$PY312" "$PY313" "${build[@]}" || exit 1

if podman image exists "$IMAGE_TAG" 2>/dev/null; then
    img_id="$(podman image inspect --format '{{.Id}}' "$IMAGE_TAG")"
    img_dg="$(podman image inspect --format '{{.Digest}}' "$IMAGE_TAG" 2>/dev/null || true)"
    versions="$(podman run --rm --pull=never "$IMAGE_TAG" cat /etc/ra-image-versions 2>/dev/null || true)"
    write_file "record the image digest" "$BUILD_DIR/image-record.txt" "$RA_USER" "$RA_USER" 0600 <<EOF
tag: $IMAGE_TAG
image_id: $img_id
digest: ${img_dg:-none}
debian_pin: ${BA[DEBIAN_IMAGE]}
node_pin: ${BA[NODE_IMAGE]}
uv_pin: ${BA[UV_IMAGE]}
python_pins: $PY311 $PY312 $PY313
manifest_sha256: $(sha256sum -- "$MANIFEST" | cut -d' ' -f1)
versions:
$versions
EOF
    say ""
    say "Image id: $img_id"
    say "Record the contents of $BUILD_DIR/image-record.txt in the private inspection record."
else
    say ""
    say "(dry-run) after a build this step also runs two read-only container checks, the SMOKE CHECK, and writes $BUILD_DIR/image-record.txt."
fi
finish
