#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# 06-firewall: ufw rule that allows ssh ONLY from the connector (or the main machine).
#
# usage: 06-firewall.sh [--profile FILE] [--main-addr ADDRESS] [--apply]
#   --main-addr  the address (or CIDR) that may reach ssh. Default: the single RA_CONNECTOR_ADDRS
#                entry of the profile. With a connector in between this is the CONNECTOR's
#                address, not the main machine's own: the laptop sees ssh arriving from the
#                connector. A wrong value cuts ssh off; the fix is the laptop console.
#
# There is no --ssh-port: sshd stays on port 22 (see 00-bootstrap.sh, ai-hardening#13 finding 3).
#
# SAFETY (ai-hardening#13 finding 5). This script STOPS, it does not warn:
#   1. If you are connected over ssh and your source address is not inside --main-addr, it
#      exits 3 before reading or changing anything. There is no override flag. Run it from the
#      laptop console, or from a session that arrives from the allowed address.
#   2. After the allow rule is in place it lists every OTHER ufw rule that opens the ssh port.
#      A broad one (source Anywhere, v4 or v6, including the bootstrap rule and OpenSSH
#      profiles) is deleted, one confirmed change at a time, highest number first. Any other
#      non-broad rule for the ssh port (a different source) is not touched by this script and
#      makes it exit 3: review it by hand, then re-run.
#
# Fact status (INFERRED; ufw behavior not read from vendor docs this session):
#   `ufw allow from A to any port P proto tcp comment 'text'` is valid; `ufw --force delete N`
#   removes rule N without a second prompt; `ufw --dry-run <rule>` previews on a best-effort basis.
#
# The rule's comment is the fixed text: ra-runner ssh from main only. 99-uninstall finds the rule
# by that comment, so no address has to be stored anywhere.

set -Eeuo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"

MAIN="" PORT=22
COMMENT='ra-runner ssh from main only'
MARKER_DIR=/var/lib/ra-runner-setup
usage() { echo "usage: $0 [--profile FILE] [--main-addr ADDRESS] [--apply]"; }
while [ $# -gt 0 ]; do
    case "$1" in
    --apply) APPLY=1; shift ;;
    --profile) need_value "$1" $#; PROFILE_FILE="$2"; shift 2 ;;
    --main-addr) need_value "$1" $#; MAIN="$2"; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1 (note: --ssh-port was removed; sshd stays on port 22)" 2 ;;
    esac
done
load_profile
if [ -z "$MAIN" ]; then
    mapfile -t _c < <(prof_list RA_CONNECTOR_ADDRS)
    [ "${#_c[@]}" -eq 1 ] || { usage >&2; die "pass --main-addr, or list exactly one RA_CONNECTOR_ADDRS entry in the profile (found ${#_c[@]})" 2; }
    MAIN="${_c[0]}"
fi
valid_addr "$MAIN" || die "--main-addr is not an address or CIDR shape" 2
# The session check matches an IPv6 address by exact value only (addr_in_cidr does no IPv6 prefix
# arithmetic), so a prefix other than /128 could lock out the very session that applies the rule.
case "$MAIN" in
*:*/*) [ "${MAIN#*/}" = 128 ] || die "--main-addr: an IPv6 prefix other than /128 is not supported (the session check matches IPv6 by exact address); give the single address or its /128" 2 ;;
esac
RA_USER="${RA_USER:-$(prof RA_RUNNER_USER)}"

banner "06 firewall (ufw)" \
    "adds ONE ufw rule (ssh from the given address only); deletes broad ssh rules; if ufw is inactive and you agree: sets default deny incoming, allow outgoing, and enables ufw" \
    "sudo ufw delete allow from <ADDRESS> to any port $PORT proto tcp ; sudo ufw disable (only if this script enabled it)" \
    "your admin user (sudo for each change)"
require_admin
init_tmp

# ---- session safety check (STOP, before anything is read or changed) ------------------
if [ -n "${SSH_CONNECTION:-}" ]; then
    cur="${SSH_CONNECTION%% *}"
    if ! addr_in_cidr "$cur" "$MAIN"; then
        err "REFUSED: you are connected over ssh from an address that is not inside --main-addr."
        err "Applying this firewall would cut off new logins from your current address, and a mistaken"
        err "value cannot be told from a deliberate one here. Nothing was changed."
        err "Run this from the laptop's own console, or from a session that arrives from the allowed address."
        exit 3
    fi
    say "Session check: your ssh session arrives from inside the allowed address."
else
    say "(no ssh session detected; a local console session is the safest place to enable a firewall)"
fi

command -v ufw >/dev/null 2>&1 || die "ufw is not installed (it is not in this series' package list; check 01)" 3

say "Current firewall state (read-only; this listing is for you, do not paste it back):"
sudo ufw status verbose 2>&1 | sed 's/^/  | /' || true
say ""
ufw_active=0
ufw_out="$(sudo ufw status 2>/dev/null || true)"
if grep -q '^Status: active' <<<"$ufw_out"; then ufw_active=1; fi
say "ufw active: $ufw_active"

# ---- 1. the allow rule ---------------------------------------------------------------
say ""
if [ "$APPLY" -ne 1 ]; then
    say "Preview of the rule as ufw would apply it (best effort):"
    sudo ufw --dry-run allow from "$MAIN" to any port "$PORT" proto tcp comment "$COMMENT" 2>&1 | sed 's/^/  | /' || true
fi
numbered="$(sudo ufw status numbered 2>/dev/null || true)"
if ufw_has_exact_ssh_rule "$PORT" "$MAIN" "$COMMENT" <<<"$numbered"; then
    already_ok "ufw rule '$COMMENT' present"
    RULE_OK=1
else
    run_change "allow ssh from $MAIN only" sudo ufw allow from "$MAIN" to any port "$PORT" proto tcp comment "$COMMENT"
    RULE_OK=0
    if prev_ok; then RULE_OK=1; fi
    add_undo "sudo ufw delete allow from $MAIN to any port $PORT proto tcp"
fi

# ---- 1b. every OTHER rule that opens ssh: delete the broad ones, refuse the rest -----------
if [ "$RULE_OK" -eq 1 ]; then
    # Re-read immediately before cleanup. Never remove a broad rule unless the
    # exact replacement rule is present in the same current snapshot.
    numbered="$(sudo ufw status numbered 2>/dev/null || true)"
    if ! ufw_has_exact_ssh_rule "$PORT" "$MAIN" "$COMMENT" <<<"$numbered"; then
        if [ "$APPLY" -eq 1 ]; then
            die "REFUSED: the exact source-restricted ssh rule is not present; broad rules were left alone" 3
        fi
        RULE_OK=0
    fi
fi
if [ "$RULE_OK" -eq 1 ]; then
    BROAD=() ODD=()
    while IFS='|' read -r num from cmt; do
        [ -n "$num" ] || continue
        if [ "$cmt" = "$COMMENT" ] && [ "$from" = "$MAIN" ]; then continue; fi
        case "$from" in
        Anywhere | "Anywhere (v6)") BROAD+=("$num|$from") ;;
        *) ODD+=("$num|$from") ;;
        esac
    done < <(ufw_ssh_rules "$PORT" <<<"$numbered")
    if [ "${#ODD[@]}" -gt 0 ]; then
        for o in "${ODD[@]}"; do err "ufw rule ${o%%|*} opens ssh from a different source (${o#*|}); not touched by this script."; done
        err "REFUSED: review those rules by hand (sudo ufw status numbered), then re-run."
        record FAILED "other non-broad ssh rule(s) present"
        finish
    fi
    if [ "${#BROAD[@]}" -eq 0 ]; then
        already_ok "no other broad ssh rule left"
    else
        say "WARNING: deleting the broad rule(s) means ONLY $MAIN can reach ssh from now on."
        mapfile -t sorted < <(printf '%s\n' "${BROAD[@]}" | sort -t'|' -k1,1nr)
        for b in "${sorted[@]}"; do
            n="${b%%|*}"
            say "ufw rule $n: $(grep -E "^\[ *$n\]" <<<"$numbered")"
            run_change "delete the broad ssh rule number $n" sudo ufw --force delete "$n"
        done
    fi
fi

# ---- 2. defaults and enable (only when inactive) -------------------------------------
if [ "$ufw_active" -eq 1 ]; then
    skip_step "ufw already active: defaults and enable untouched (only the allow rule was added)"
else
    say ""
    say "ufw is INACTIVE. Enabling it applies default deny incoming. Read the safety notes at the top of this script."
    if [ "$RULE_OK" -eq 1 ]; then
        run_change "set default: deny incoming" sudo ufw default deny incoming
        run_change "set default: allow outgoing" sudo ufw default allow outgoing
        add_undo "sudo ufw default allow incoming   (only if you want the old default back)"
        run_change "ENABLE ufw now (anything not allowed above is blocked)" sudo ufw --force enable
        if [ "$LAST" = done ]; then
            ensure_dir "setup marker directory" "$MARKER_DIR" root root 0755
            write_file "marker: ufw was enabled by this series (99-uninstall reads it)" "$MARKER_DIR/ufw-enabled-by-series" root root 0644 <<<"enabled"
            add_undo "sudo ufw disable   (this script enabled ufw)"
        fi
    else
        skip_step "enable ufw (the allow rule is not in place, so enabling would lock ssh out)"
    fi
fi

say ""
say "Verification (read-only):"
ufw_out="$(sudo ufw status numbered 2>/dev/null || true)"
if ufw_has_exact_ssh_rule "$PORT" "$MAIN" "$COMMENT" <<<"$ufw_out"; then
    record OK "verified: rule '$COMMENT' is listed"
else
    say "  rule not listed (expected in dry-run or if you declined)"
fi
say "  ufw: $(head -n 1 <<<"$ufw_out")"
finish
