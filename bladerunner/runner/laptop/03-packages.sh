#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# 03-packages: install ONLY the host packages the runner needs: podman, uidmap, and
# one rootless network helper (passt by default).
#
# usage: 03-packages.sh [--profile FILE] [--net-helper pasta|slirp4netns] [--with-nftables] [--apply]
#   --net-helper    pasta (package passt) or slirp4netns (install one, not both);
#                   default RA_NET_HELPER from the profile, else pasta
#   --with-nftables also offer nftables (only step 07 needs it)
#
# Never installed here, by design: uv, chromium, git, node, rsync (they live in the
# container image only), ufw (step 06 only checks for it).
#
# Fact status:
#   INFERRED  podman, uidmap and passt come from the distribution archive and podman pulls
#             in conmon, crun, netavark, aardvark-dns and containers-common. This script prints
#             the real dependency set from `apt-get -s` first; that output wins over this comment.
#   INFERRED  passt provides `pasta`, uidmap provides newuidmap and newgidmap (checked by
#             `command -v` after install).
#
# PRECONDITION (inspect-before-install): the packages are recorded with a verdict in the
# private inspection record. Apply mode asks you to type the word recorded.

set -Eeuo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"

NET_HELPER=""
WITH_NFT=0
usage() { echo "usage: $0 [--profile FILE] [--net-helper pasta|slirp4netns] [--with-nftables] [--apply]"; }
while [ $# -gt 0 ]; do
    case "$1" in
    --apply) APPLY=1; shift ;;
    --profile) need_value "$1" $#; PROFILE_FILE="$2"; shift 2 ;;
    --net-helper) need_value "$1" $#; NET_HELPER="$2"; shift 2 ;;
    --with-nftables) WITH_NFT=1; shift ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" 2 ;;
    esac
done
load_profile
[ -n "$NET_HELPER" ] || NET_HELPER="$(prof RA_NET_HELPER)"
[ -n "$NET_HELPER" ] || NET_HELPER=pasta
case "$NET_HELPER" in pasta | slirp4netns) ;; *) die "net helper must be pasta or slirp4netns" 2 ;; esac

PKGS=(podman uidmap)
if [ "$NET_HELPER" = pasta ]; then PKGS+=(passt); else PKGS+=(slirp4netns); fi
if [ "$WITH_NFT" -eq 1 ]; then PKGS+=(nftables); fi

banner "03 packages" \
    "installs system packages: ${PKGS[*]} (plus whatever apt adds as dependencies, shown first)" \
    "sudo apt-get remove -y ${PKGS[*]} ; then read: sudo apt-get autoremove --dry-run" \
    "your admin user (sudo for each change)"
require_admin
init_tmp
command -v apt-get >/dev/null 2>&1 || die "apt-get not found" 3

say "Packages this script may install, in this order:"
for p in "${PKGS[@]}"; do
    if pkg_installed "$p"; then say "  $p  (already installed)"; else say "  $p"; fi
done
say ""
say "Not installed by this series on purpose: uv, chromium, git, node, rsync, ufw."
say ""

say "PRECONDITION: these packages are recorded with a verdict (approved or approved with conditions)"
say "in the private inspection record."
if [ "$APPLY" -eq 1 ] && [ "${RA_RECORDED:-0}" = 1 ]; then
    say "Precondition confirmed by the --recorded flag of setup-all.sh."
elif [ "$APPLY" -eq 1 ]; then
    printf 'Type the word recorded to confirm, anything else stops: '
    read -r ans || ans=""
    [ "$ans" = "recorded" ] || die "precondition not confirmed; nothing was installed" 3
    say "Precondition confirmed by you."
else
    say "(dry-run) apply mode will ask you to type: recorded"
fi

say ""
say "apt simulation for the whole set (read-only, uses the current package lists):"
need=()
for p in "${PKGS[@]}"; do pkg_installed "$p" || need+=("$p"); done
if [ "${#need[@]}" -eq 0 ]; then
    say "  everything is already installed; nothing to simulate."
else
    sim="$(apt-get -s install "${need[@]}" 2>&1 || true)"
    printf '%s\n' "$sim" | sed -n '1,80p' | sed 's/^/  | /'
    say "  (paste this into the inspection record if you have not yet)"
fi

if [ "${#need[@]}" -gt 0 ]; then
    run_change "refresh package lists" sudo apt-get update
    if [ "$LAST" = declined ]; then
        say "Package lists not refreshed; installing from the lists you have."
    fi
fi

for p in "${PKGS[@]}"; do
    if pkg_installed "$p"; then
        already_ok "package $p installed"
        continue
    fi
    say ""
    say "Dependencies apt would add for $p right now (read-only):"
    apt-get -s install "$p" 2>/dev/null | awk '/^Inst / {print "    " $2 " " $3}' | sed -n '1,40p' || true
    run_change "install package $p" sudo apt-get install -y "$p"
    add_undo "sudo apt-get remove -y $p"
done

if [ "$APPLY" -eq 1 ]; then
    say ""
    say "Verification (read-only):"
    for t in podman newuidmap newgidmap; do
        if command -v "$t" >/dev/null 2>&1; then say "  $t: $(command -v "$t")"; else say "  $t: MISSING"; record FAILED "$t missing after install"; fi
    done
    if [ "$NET_HELPER" = pasta ]; then
        if command -v pasta >/dev/null 2>&1; then say "  pasta: $(command -v pasta)"; else say "  pasta: MISSING"; record FAILED "pasta missing after install"; fi
    fi
    if command -v podman >/dev/null 2>&1; then say "  $(podman --version)"; fi
fi
add_undo "afterwards: sudo apt-get autoremove --dry-run   (read it before running it for real)"
if [ "$NET_HELPER" = slirp4netns ]; then
    add_undo "NOTE: step 04 --net-mode slirp4netns writes RA_NET_MODE=slirp4netns:allow_host_loopback=false into /etc/ra-runner.conf"
fi
finish
