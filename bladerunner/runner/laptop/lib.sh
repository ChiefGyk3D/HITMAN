# shellcheck shell=bash
# SPDX-License-Identifier: Apache-2.0
#
# lib.sh: shared helpers for the runner setup scripts. SOURCED by the numbered
# scripts, never run on its own.
#
# Contract every numbered script follows through this file:
#   - dry run by default; changes happen only with --apply
#   - each change prints its exact command, then asks y/N (apply mode)
#   - summary table, undo hints and an exit code at the end
#   - every site value (account names, addresses, pins, key file names) comes
#     from a profile env file (--profile FILE or RA_PROFILE_ENV), or from a flag
#     that overrides it. This repository holds no site value.
#
# Exit codes (all scripts):
#   0  finished; in dry-run this means "nothing was changed, plan printed"
#   1  a command failed (the script stops at the first failure)
#   2  usage error (bad or missing argument, unset pin, bad profile)
#   3  wrong user, missing precondition, refused for safety, or no terminal
#   4  you declined at least one change, or a check reported FAIL

RA_USER=""
PROFILE_FILE="${RA_PROFILE_ENV:-}"
APPLY=0
LAST=""
RESULTS=()
UNDO=()
N_FAILED=0
N_DECLINED=0
N_PLANNED=0
N_DONE=0
N_OK=0
N_SKIPPED=0
PRIV=(sudo)
RA_TMPDIR=""
declare -A PROF=()

say() { printf '%s\n' "$*"; }
err() { printf 'ERROR: %s\n' "$*" >&2; }
die() {
    err "$1"
    exit "${2:-1}"
}

fmt_cmd() { printf '%q ' "$@"; }

# Private temp dir (small files only), removed on exit.
init_tmp() {
    RA_TMPDIR="$(mktemp -d "${TMPDIR:-/tmp}/ra-setup.XXXXXX")"
    chmod 0700 "$RA_TMPDIR"
    trap 'rm -rf -- "$RA_TMPDIR"' EXIT
}

valid_account() { [[ ${1:-} =~ ^[a-z_][a-z0-9_-]{0,30}$ ]]; }

set_user() {
    valid_account "${1:-}" || die "bad account name" 2
    RA_USER="$1"
}

# ---- profile env file -----------------------------------------------------------
# A simple KEY=VALUE file generated from the box profile (see docs/runner-profile-keys.md).
# It is DATA: never sourced, never executed. Strict rules, all enforced here:
#   - a regular file, not a symlink, owned by the caller or root, not group/world writable,
#     at most 16 KiB
#   - every non-comment line is KEY=VALUE with KEY on the allow list below and a value from a
#     narrow character set; duplicates and unknown keys are refused (exit 2)
# Values are never echoed back in an error message, only key names.
PROFILE_KEYS=" RA_RUNNER_USER RA_ADMIN_USER RA_CLAUDE_RO_USER RA_HOSTNAME RA_CONNECTOR_ADDRS
 RA_RESOLVER_ADDRS RA_VLAN_SUBNETS RA_EGRESS_IPV6_POLICY RA_RUNNER_KEY_FILE RA_CLAUDE_RO_KEY_FILE RA_WIFI_CONNECTION
 RA_NET_HELPER RA_IMAGE_TAG "

load_profile() {
    [ -n "$PROFILE_FILE" ] || return 0
    local f="$PROFILE_FILE" line key val owner mode n=0 keys
    keys=" ${PROFILE_KEYS//$'\n'/ } "
    [ -e "$f" ] && [ ! -L "$f" ] && [ -f "$f" ] || die "profile env file is missing, a symlink, or not a regular file" 2
    [ "$(stat -c %s -- "$f")" -le 16384 ] || die "profile env file is over 16 KiB" 2
    owner="$(stat -c %u -- "$f")"
    { [ "$owner" = "$(id -u)" ] || [ "$owner" = 0 ]; } || die "profile env file is owned by neither you nor root" 2
    mode="$(stat -c %a -- "$f")"
    [ $((8#$mode & 8#022)) -eq 0 ] || die "profile env file is group or world writable (mode $mode)" 2
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n + 1))
        case "$line" in '' | \#*) continue ;; esac
        [[ $line =~ ^([A-Z][A-Z0-9_]*)=([A-Za-z0-9._:/@+~,\ -]*)$ ]] || die "profile line $n is not KEY=VALUE with a safe value" 2
        key="${BASH_REMATCH[1]}"
        val="${BASH_REMATCH[2]}"
        [[ $keys == *" $key "* ]] || die "profile line $n: key $key is not one the runner reads" 2
        [ -z "${PROF[$key]+x}" ] || die "profile line $n: duplicate key $key" 2
        PROF["$key"]="$val"
    done <"$f"
}

# prof KEY  -> value or empty
prof() { printf '%s' "${PROF[$1]:-}"; }

# prof_list KEY -> one item per line (comma separated in the file)
prof_list() {
    local v="${PROF[$1]:-}" item
    [ -n "$v" ] || return 0
    local IFS=,
    for item in $v; do
        item="${item#"${item%%[![:space:]]*}"}"
        item="${item%"${item##*[![:space:]]}"}"
        [ -z "$item" ] || printf '%s\n' "$item"
    done
}

# prof_subset KEY...  -> KEY=VALUE lines for the listed keys that are set (used to hand the
# runner account only the image pins, never an address or an account name).
prof_subset() {
    local k
    for k in "$@"; do
        [ -z "${PROF[$k]+x}" ] || printf '%s=%s\n' "$k" "${PROF[$k]}"
    done
}

# resolve_user: the runner account comes from --user, else the profile. No default.
resolve_user() {
    [ -n "$RA_USER" ] || RA_USER="$(prof RA_RUNNER_USER)"
    [ -n "$RA_USER" ] || die "no runner account: pass --user NAME or set RA_RUNNER_USER in the profile (--profile FILE or RA_PROFILE_ENV)" 2
    valid_account "$RA_USER" || die "bad runner account name" 2
}

# need_value FLAG COUNT_REMAINING
need_value() { [ "$2" -ge 2 ] || die "$1 needs a value" 2; }

# banner TITLE CHANGES UNDO RUNAS
banner() {
    say "================================================================"
    say "$1"
    say "================================================================"
    say "Runs as:        $4"
    say "What it changes: $2"
    say "Undo:           $3"
    if [ "$APPLY" -eq 1 ]; then
        say "Mode:           APPLY (each change shows its command and asks first)"
    else
        say "Mode:           DRY-RUN (nothing will change; add --apply to make changes)"
    fi
    say "Exit codes:     0 ok, 1 command failed, 2 usage, 3 wrong user, precondition or refused, 4 declined or check FAIL"
    say "Account name:   ${RA_USER:-(not used)}"
    say "----------------------------------------------------------------"
}

# record STATUS DESC
record() {
    RESULTS+=("$1|$2")
    case "$1" in
    OK) N_OK=$((N_OK + 1)) ;;
    DONE) N_DONE=$((N_DONE + 1)) ;;
    PLANNED) N_PLANNED=$((N_PLANNED + 1)) ;;
    DECLINED) N_DECLINED=$((N_DECLINED + 1)) ;;
    FAILED) N_FAILED=$((N_FAILED + 1)) ;;
    SKIPPED) N_SKIPPED=$((N_SKIPPED + 1)) ;;
    esac
}

add_undo() { UNDO+=("$1"); }

# finish: print the summary and exit with the right code.
finish() {
    local r st d
    say ""
    say "================ SUMMARY ================"
    for r in "${RESULTS[@]+"${RESULTS[@]}"}"; do
        st="${r%%|*}"
        d="${r#*|}"
        printf '  %-9s %s\n' "$st" "$d"
    done
    say "-----------------------------------------"
    say "already ok: $N_OK, done: $N_DONE, planned (dry-run): $N_PLANNED, declined: $N_DECLINED, skipped: $N_SKIPPED, failed: $N_FAILED"
    if [ "${#UNDO[@]}" -gt 0 ]; then
        say ""
        say "Undo hints:"
        for d in "${UNDO[@]}"; do say "  $d"; done
    fi
    if [ "$APPLY" -ne 1 ] && [ "$N_PLANNED" -gt 0 ]; then
        say ""
        say "This was a dry run. Re-run with --apply to make the planned changes."
    fi
    if [ "$N_FAILED" -gt 0 ]; then exit 1; fi
    if [ "$N_DECLINED" -gt 0 ]; then exit 4; fi
    exit 0
}

# ---- user and privilege checks --------------------------------------------

# Admin steps: run as your normal admin user, never as root; sudo does the rest.
require_admin() {
    [ "$(id -u)" -ne 0 ] || die "run this as your normal admin user, not root and not the runner account; it calls sudo for each change" 3
    [ "$(id -un)" != "$RA_USER" ] || die "run this as your admin user, not as the runner account" 3
    command -v sudo >/dev/null 2>&1 || die "sudo is not installed" 3
    PRIV=(sudo)
    if [ "$APPLY" -eq 1 ]; then
        need_tty
        say "sudo will ask for your password once so the changes can run."
        sudo -v || die "sudo failed" 3
    fi
}

# Runner-user steps: must run AS the runner account, no sudo.
require_runner_user() {
    [ "$(id -u)" -ne 0 ] || die "do not run this as root; run it as the runner account" 3
    [ "$(id -un)" = "$RA_USER" ] || die "run this as $RA_USER (from your admin account: cd / && sudo -u $RA_USER -H bash <script> ...), not as $(id -un)" 3
    PRIV=()
    if [ "$APPLY" -eq 1 ]; then need_tty; fi
}

# need_tty also keeps a copy of the terminal on its own descriptor. confirm reads the answer from that
# copy, never from the caller's standard input: write_file is called with its file content on standard
# input (a here-document), and a prompt that read from there got end-of-file, which counted as "no".
# Every write_file change was declined without waiting, and the answer typed for it went to the
# next prompt instead.
RA_CONFIRM_FD=""
need_tty() {
    [ -t 0 ] || die "apply mode needs a terminal for the confirmation prompts (use ssh -t if remote)" 3
    [ -n "$RA_CONFIRM_FD" ] || exec {RA_CONFIRM_FD}<&0
}

# ---- confirmation and change runners ---------------------------------------

confirm() {
    local ans
    # --yes mode (RA_YES=1, set by setup-all.sh after the plan was confirmed once): the
    # per-change y/N is suppressed, but only in apply mode. Every command is still printed
    # before it runs and every safety check in the scripts still runs.
    if [ "${RA_YES:-0}" = 1 ] && [ "$APPLY" -eq 1 ]; then
        printf '%s [y/N] y (--yes: the plan was confirmed once)\n' "$1"
        return 0
    fi
    printf '%s [y/N] ' "$1"
    read -r ans <&"${RA_CONFIRM_FD:-0}" || ans=""
    [ "$ans" = "y" ] || [ "$ans" = "yes" ]
}

# run_change DESC CMD ARGS...   shows the exact command, asks, runs it.
run_change() {
    local desc="$1"
    shift
    say ""
    say "CHANGE: $desc"
    say "  command: $(fmt_cmd "$@")"
    if [ "$APPLY" -ne 1 ]; then
        say "  [dry-run] not run"
        record PLANNED "$desc"
        LAST=planned
        return 0
    fi
    if ! confirm "  Run exactly this command?"; then
        record DECLINED "$desc"
        LAST=declined
        return 0
    fi
    local rc=0
    "$@" || rc=$?
    if [ "$rc" -eq 0 ]; then
        record DONE "$desc"
        LAST=done
    else
        err "command failed with exit $rc"
        record FAILED "$desc (exit $rc)"
        LAST=failed
        finish
    fi
}

already_ok() {
    say "OK (already in place): $1"
    record OK "$1"
    LAST=ok
}

skip_step() {
    say "SKIP: $1"
    record SKIPPED "$1"
    LAST=skipped
}

# True when the previous step is in place or would be (dry-run).
prev_ok() { [ "$LAST" = done ] || [ "$LAST" = planned ] || [ "$LAST" = ok ]; }

# meta_matches PATH OWNER GROUP MODE  (MODE like 0755)
meta_matches() {
    local want
    want="$(printf '%o' "$((8#$4))")"
    [ "$(stat -c '%U:%G:%a' -- "$1" 2>/dev/null || true)" = "$2:$3:$want" ]
}

# ensure_dir DESC PATH OWNER GROUP MODE   (uses PRIV)
ensure_dir() {
    local desc="$1" path="$2" owner="$3" group="$4" mode="$5"
    if [ -d "$path" ] && [ ! -L "$path" ] && meta_matches "$path" "$owner" "$group" "$mode"; then
        already_ok "$desc ($path)"
        return 0
    fi
    run_change "$desc" "${PRIV[@]}" install -d -o "$owner" -g "$group" -m "$mode" -- "$path"
}

# write_file DESC PATH OWNER GROUP MODE   content on stdin.
# WF_DISPLAY (optional env) replaces the content in the preview (keeps a key off the screen).
# Idempotent: same content and metadata is a no-op. A different existing file is kept as a
# numbered backup by install.
write_file() {
    local desc="$1" path="$2" owner="$3" group="$4" mode="$5" tmp
    tmp="$(mktemp "$RA_TMPDIR/wf.XXXXXX")"
    cat >"$tmp"
    if [ -f "$path" ] && [ ! -L "$path" ] && cmp -s -- "$tmp" "$path" && meta_matches "$path" "$owner" "$group" "$mode"; then
        already_ok "$desc ($path)"
        rm -f -- "$tmp"
        return 0
    fi
    say ""
    if [ -e "$path" ]; then
        say "NOTE: $path exists and differs; install will keep a numbered backup beside it."
    fi
    say "Content for $path (owner $owner:$group, mode $mode):"
    if [ -n "${WF_DISPLAY:-}" ]; then
        printf '%s\n' "$WF_DISPLAY" | sed 's/^/    | /'
    else
        sed 's/^/    | /' "$tmp"
    fi
    file_provenance_begin "$path"
    run_change "$desc" "${PRIV[@]}" install --backup=numbered -o "$owner" -g "$group" -m "$mode" -- "$tmp" "$path"
    file_provenance_finish "$path"
}

# managed_file_action MANIFEST PATH prints remove, restore|BACKUP, or leave.
# Records use base64 path fields so parsing never evaluates shell text.
managed_file_action() {
    local manifest="$1" path="$2" kind p64 b64 decoded backup
    [ -f "$manifest" ] || { echo leave; return; }
    while IFS=$'\t' read -r kind p64 b64; do
        decoded="$(printf '%s' "$p64" | base64 -d 2>/dev/null)" || continue
        [ "$decoded" = "$path" ] || continue
        case "$kind" in
        created) echo remove; return ;;
        replaced)
            backup="$(printf '%s' "$b64" | base64 -d 2>/dev/null)" || { echo leave; return; }
            printf 'restore|%s\n' "$backup"
            return
            ;;
        esac
    done <"$manifest"
    echo leave
}

file_provenance_begin() {
    local path="$1" action parent
    PROV_TRACK=0 PROV_EXISTED=0 PROV_BEFORE=""
    case "$path" in /var/lib/ra-runner-setup/*) return 0 ;; esac
    action="$(managed_file_action /var/lib/ra-runner-setup/files.tsv "$path")"
    # Already tracked (a file this toolkit created or replaced earlier): nothing new to record.
    # The explicit 0 matters: a bare return would pass on the failed test and, under set -e, end
    # the whole run without a message the second time a tracked file is installed.
    [ "$action" = leave ] || return 0
    PROV_TRACK=1
    if [ -e "$path" ] || [ -L "$path" ]; then PROV_EXISTED=1; fi
    parent="$(dirname -- "$path")"
    if [ -d "$parent" ]; then
        PROV_BEFORE="$(find "$parent" -maxdepth 1 -type f -name "$(basename -- "$path").~*~" -print 2>/dev/null | sort -V | tail -n 1)"
    fi
}

file_provenance_finish() {
    local path="$1" kind backup="" p64 b64 line
    [ "${PROV_TRACK:-0}" -eq 1 ] && [ "$LAST" = done ] || return 0
    kind=created
    if [ "${PROV_EXISTED:-0}" -eq 1 ]; then
        kind=replaced
        backup="$(find "$(dirname -- "$path")" -maxdepth 1 -type f -name "$(basename -- "$path").~*~" -print 2>/dev/null | sort -V | tail -n 1)"
        [ -n "$backup" ] && [ "$backup" != "${PROV_BEFORE:-}" ] || die "installer backup provenance could not be established" 1
    fi
    p64="$(printf '%s' "$path" | base64 -w0)"
    b64="$(printf '%s' "$backup" | base64 -w0)"
    line="${kind}"$'\t'"${p64}"$'\t'"${b64}"
    sudo install -d -o root -g root -m 0755 -- /var/lib/ra-runner-setup
    printf '%s\n' "$line" | sudo tee -a /var/lib/ra-runner-setup/files.tsv >/dev/null
    sudo chown root:root /var/lib/ra-runner-setup/files.tsv
    sudo chmod 0644 /var/lib/ra-runner-setup/files.tsv
}

# ---- validators ------------------------------------------------------------

# An address or CIDR for from= and firewall rules. Digits, hex, dots, colons,
# one optional slash prefix. No commas, spaces or quotes.
valid_addr() {
    local value="${1:-}" addr bits group colons
    [[ $value =~ ^[0-9A-Fa-f:.]{2,45}(/[0-9]{1,3})?$ ]] || return 1
    addr="${value%%/*}"; bits=""
    [[ $value == */* ]] && bits="${value#*/}"
    case "$addr" in
    *.*.*.*)
        [[ $addr =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
        _ip4_int "$addr" >/dev/null || return 1
        [ -z "$bits" ] || { [[ $bits =~ ^[0-9]{1,2}$ ]] && [ "$bits" -ge 1 ] && [ "$bits" -le 32 ]; } || return 1
        ;;
    *:*)
        [ -z "$bits" ] || { [[ $bits =~ ^[0-9]{1,3}$ ]] && [ "$bits" -ge 1 ] && [ "$bits" -le 128 ]; } || return 1
        [[ $addr != *::*::* ]] || return 1
        colons="${addr//[^:]/}"
        [ "${#colons}" -ge 2 ] && [ "${#colons}" -le 7 ] || return 1
        while IFS= read -r group; do [ -z "$group" ] || [[ $group =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1; done < <(tr ':' '\n' <<<"$addr")
        ;;
    *) return 1 ;;
    esac
    return 0
}

_ip4_int() {
    local a b c d
    IFS=. read -r a b c d <<<"$1"
    for o in "$a" "$b" "$c" "$d"; do
        [[ $o =~ ^[0-9]{1,3}$ ]] && [ "$o" -le 255 ] || return 1
    done
    printf '%s' $(((a << 24) | (b << 16) | (c << 8) | d))
}

# addr_in_cidr ADDR NET[/BITS]   exit 0 when ADDR is inside NET. IPv4 by range; IPv6 only by
# exact match (no prefix arithmetic: an IPv6 prefix other than /128 never matches, which fails closed).
addr_in_cidr() {
    local a="$1" net="${2%%/*}" bits=""
    [[ $2 == */* ]] && bits="${2#*/}"
    if [[ $a == *:* || $net == *:* ]]; then
        [ -z "$bits" ] || [ "$bits" = 128 ] || return 1
        [ "${a,,}" = "${net,,}" ]
        return
    fi
    [ -n "$bits" ] || bits=32
    [[ $bits =~ ^[0-9]{1,2}$ ]] && [ "$bits" -le 32 ] || return 1
    local ai ni mask
    ai="$(_ip4_int "$a")" || return 1
    ni="$(_ip4_int "$net")" || return 1
    if [ "$bits" -eq 0 ]; then mask=0; else mask=$(((0xFFFFFFFF << (32 - bits)) & 0xFFFFFFFF)); fi
    [ $((ai & mask)) -eq $((ni & mask)) ]
}

# valid_pubkey_name NAME: a plain file name ending .pub, no path parts.
valid_pubkey_name() { [[ ${1:-} =~ ^[A-Za-z0-9._-]{1,100}\.pub$ ]] && [[ $1 != *..* ]]; }

# ---- apt helpers -------------------------------------------------------------

pkg_installed() {
    local st
    st="$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null || true)"
    [[ $st == *"install ok installed"* ]]
}

# ---- ufw helpers ---------------------------------------------------------------

# ufw_ssh_rules PORT   reads `ufw status numbered` text on stdin and prints one line per rule
# that opens the ssh port: NUMBER|FROM|COMMENT. FROM is the source column ("Anywhere",
# "Anywhere (v6)" or an address). Rules for other ports are ignored.
ufw_ssh_rules() {
    local port="$1"
    sed -n -E 's/^\[ *([0-9]{1,4})\][[:space:]]+(.*)$/\1 \2/p' | awk -v port="$port" '
    {
        num = $1; rest = $0; sub(/^[0-9]+ +/, "", rest)
        comment = ""
        if (match(rest, /#.*/)) { comment = substr(rest, RSTART + 1); sub(/^ +/, "", comment); rest = substr(rest, 1, RSTART - 1) }
        n = split(rest, f, /[ ]+/)
        original = rest; to = f[1]; k = 2
        if (f[2] == "(v6)") { to = to " (v6)"; k = 3 }
        if (to !~ ("^(" port "(/tcp)?|OpenSSH|SSH)( \\(v6\\))?$")) next
        if (f[k] == "on" && k + 2 <= n) k += 2
        action = f[k]; direction = f[k+1]
        if (action == "DENY" || action == "REJECT" || direction == "OUT") next
        if (!((action == "ALLOW" || action == "LIMIT") && direction == "IN")) {
            print num "|ODD:" original "|" comment
            next
        }
        from = ""
        for (i = k + 2; i <= n; i++) from = from (from == "" ? "" : " ") f[i]
        sub(/ +$/, "", from)
        print num "|" from "|" comment
    }'
}

# ufw_has_exact_ssh_rule PORT SOURCE COMMENT: succeeds only when one numbered
# ALLOW IN rule simultaneously has the requested port, exact source, and exact comment.
ufw_has_exact_ssh_rule() {
    local port="$1" source="$2" comment="$3" num from cmt
    while IFS='|' read -r num from cmt; do
        [ -n "$num" ] || continue
        [ "$from" = "$source" ] && [ "$cmt" = "$comment" ] && return 0
    done < <(ufw_ssh_rules "$port")
    return 1
}

# ---- account groups ----------------------------------------------------------------

# extra_groups USER: prints the account's groups other than its own, space separated.
extra_groups() {
    local e
    e="$(id -nG "$1" 2>/dev/null | tr ' ' '\n' | grep -vx -- "$1" | tr '\n' ' ' || true)"
    printf '%s' "${e% }"
}

# fix_extra_groups USER: the account must end with only its own group. adduser may also add
# the 'users' group; it is removed with a confirmed gpasswd -d. Any OTHER extra group stops
# the script (exit 3): review by hand.
fix_extra_groups() {
    local u="$1" extra
    getent passwd "$u" >/dev/null || return 0
    extra="$(extra_groups "$u")"
    case "$extra" in
    "") already_ok "account $u has only its own group" ;;
    users)
        run_change "remove $u from the 'users' group (adduser adds it; removed so the account has only its own group)" \
            sudo gpasswd -d "$u" users
        ;;
    *) die "account $u exists with extra groups ($extra). Not touching it; review by hand." 3 ;;
    esac
}

# Account creation markers are root-owned proof that this toolkit created an
# account. The random nonce makes a marker an installation identity rather than
# a reusable username/uid assertion.
write_account_marker() {
    local kind="$1" user="$2" marker_dir="${3:-/var/lib/ra-runner-setup}" uid nonce
    uid="$(id -u "$user")" || die "cannot read uid for newly created account" 1
    nonce="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
    [[ $nonce =~ ^[0-9a-f]{32}$ ]] || die "could not create account marker nonce" 1
    ensure_dir "account marker directory" "$marker_dir" root root 0755
    write_file "account creation marker" "$marker_dir/$kind-account" root root 0644 <<EOF
user=$user
uid=$uid
nonce=$nonce
EOF
}

account_marker_matches() {
    local marker="$1" user="$2" uid got_user got_uid nonce extra
    [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
    [ "$(stat -c %u -- "$marker" 2>/dev/null)" = 0 ] || return 1
    uid="$(id -u "$user" 2>/dev/null)" || return 1
    IFS= read -r got_user <"$marker" || return 1
    IFS= read -r got_uid < <(sed -n '2p' "$marker") || return 1
    IFS= read -r nonce < <(sed -n '3p' "$marker") || return 1
    extra="$(sed -n '4p' "$marker")"
    [ "$got_user" = "user=$user" ] && [ "$got_uid" = "uid=$uid" ] &&
        [[ $nonce =~ ^nonce=[0-9a-f]{32}$ ]] && [ -z "$extra" ]
}

# ---- public key validation (never prints the key) --------------------------------------
# check_pubkey FILE COMMENT  -> sets KTYPE KB64 FP; writes $RA_TMPDIR/key.pub; dies (exit 2) on any problem.
check_pubkey() {
    local f="$1" comment="$2" re
    local -a klines
    [ -f "$f" ] && [ -r "$f" ] || die "key file not readable" 2
    [ "$(stat -c %s -- "$f")" -le 2048 ] || die "key file is over 2048 bytes; expected one public key line" 2
    if grep -q 'PRIVATE KEY' "$f"; then
        die "that file contains a PRIVATE key. Pass the .pub file. Stop." 2
    fi
    mapfile -t klines < <(grep -Ev '^[[:space:]]*(#|$)' "$f" || true)
    [ "${#klines[@]}" -eq 1 ] || die "key file must hold exactly one key line (found ${#klines[@]})" 2
    re='^(ssh-ed25519|sk-ssh-ed25519@openssh\.com|ecdsa-sha2-nistp256|ssh-rsa)[[:space:]]+([A-Za-z0-9+/]+={0,3})([[:space:]].*)?$'
    [[ ${klines[0]} =~ $re ]] || die "key line shape not recognized (expected: <type> <base64> [comment], no options)" 2
    KTYPE="$(printf '%s' "${klines[0]}" | awk '{print $1}')"
    KB64="${BASH_REMATCH[2]}"
    [ "${#KB64}" -ge 40 ] || die "key data too short" 2
    printf '%s %s %s\n' "$KTYPE" "$KB64" "$comment" >"$RA_TMPDIR/key.pub"
    chmod 0600 "$RA_TMPDIR/key.pub"
    FP="unavailable"
    if command -v ssh-keygen >/dev/null 2>&1; then
        FP="$(ssh-keygen -lf "$RA_TMPDIR/key.pub" 2>/dev/null | awk '{print $2}')" || FP=""
        [ -n "$FP" ] || die "ssh-keygen could not parse the key; refusing" 2
    fi
}

# smoke_python_links IMAGE V311 V312 V313
# Proves the image can build a venv from each /usr/local/bin/python3.NN link, the exact call the runner
# entrypoint makes in phase 1 (chatty-kathy#13). Runs the image read-only with no network and the same
# uv settings as phase 1. Prints one "Python X.Y.Z" line per link and returns 0 only when all three lines
# match the pinned versions; otherwise prints what went wrong (uv's own message included) and returns 1.
smoke_python_links() {
    local image="$1" want=("$2" "$3" "$4") out rc=0 i
    local script='
for mm in 3.11 3.12 3.13; do
  d="/tmp/ra-smoke-venv-$mm"
  if ! o="$(/usr/local/bin/uv venv --no-config -q --python "/usr/local/bin/python$mm" "$d" 2>&1)"; then
    echo "uv venv --python /usr/local/bin/python$mm failed: $o"
    exit 1
  fi
  "$d/bin/python" --version || exit 1
done'
    out="$(podman run --rm --pull=never --network none --read-only --cap-drop ALL         --tmpfs /tmp:rw,nosuid,nodev,size=64m,mode=1777 "$image"         env -i PATH=/usr/local/bin:/usr/bin:/bin HOME=/tmp TMPDIR=/tmp UV_CACHE_DIR=/tmp/uv-cache         UV_NO_CONFIG=1 UV_PYTHON_DOWNLOADS=never UV_PYTHON_PREFERENCE=only-system         sh -c "$script" 2>&1)" || rc=$?
    if [ "$rc" -ne 0 ]; then
        printf '%s\n' "$out"
        return 1
    fi
    local lines=()
    mapfile -t lines <<<"$out"
    if [ "${#lines[@]}" -ne 3 ]; then
        printf '%s\nexpected 3 lines, got %s\n' "$out" "${#lines[@]}"
        return 1
    fi
    for i in 0 1 2; do
        if [ "${lines[$i]}" != "Python ${want[$i]}" ]; then
            printf '%s\nlink %s: expected "Python %s", got "%s"\n' "$out" "$i" "${want[$i]}" "${lines[$i]}"
            return 1
        fi
    done
    printf '%s\n' "$out"
}

# smoke_tools IMAGE: run the version command of EVERY tool in the manifest ($RA_TOOLS_MANIFEST, read with
# $RA_TOOLS) inside the image, read-only, no network, under the entrypoint's PATH. A tool passes when its
# output contains the manifest's `expect` text. The command lines come from the validated manifest, whose
# character set has no quote, dollar sign, backtick, semicolon or newline, so they are safe inside the script.
# Prints one "ok NAME" line per tool; returns 1 with the failures when any tool is missing or reports another
# version, or when the number of passes differs from the number of tools.
smoke_tools() {
    local image="$1" list name check expect script="" out rc=0 n=0 oks
    [ -n "${RA_TOOLS_MANIFEST:-}" ] && [ -n "${RA_TOOLS:-}" ] || { echo "no tool manifest configured for the smoke check"; return 1; }
    list="$("$RA_TOOLS" smoke-list "$RA_TOOLS_MANIFEST")" || { echo "tool manifest refused"; return 1; }
    while IFS=$'\t' read -r name check expect; do
        [ -n "$name" ] || continue
        n=$((n + 1))
        script+="o=\$($check 2>&1); case \$o in *'$expect'*) echo 'ok $name';; *) echo 'FAIL $name: wanted [$expect], got:'; echo \"\$o\" | head -n 3; fail=1;; esac
"
    done <<<"$list"
    [ "$n" -gt 0 ] || { echo "the manifest lists no tools"; return 1; }
    script+='[ "${fail:-0}" = 0 ]'
    out="$(podman run --rm --pull=never --network none --read-only --cap-drop ALL --tmpfs /tmp:rw,nosuid,nodev,size=64m,mode=1777 "$image" \
        env -i PATH=/usr/local/bin:/usr/bin:/bin HOME=/tmp TMPDIR=/tmp LANG=C.UTF-8 CHECKPOINT_DISABLE=1 \
        ARDUINO_UPDATER_ENABLE_NOTIFICATION=false UV_NO_CONFIG=1 UV_PYTHON_DOWNLOADS=never \
        sh -c "$script" 2>&1)" || rc=$?
    oks="$(grep -c '^ok ' <<<"$out" || true)"
    if [ "$rc" -ne 0 ] || [ "$oks" -ne "$n" ]; then
        printf '%s\n%s of %s tools passed (exit %s)\n' "$out" "$oks" "$n" "$rc"
        return 1
    fi
    printf '%s\n' "$out"
}

# candidate_tag SERVICE_TAG: a unique temporary tag next to the service tag (this process id makes it unique).
candidate_tag() { printf '%s-candidate-%s\n' "$1" "$$"; }

# discard_image TAG: remove a candidate tag if it exists; never fails the caller.
discard_image() {
    [ -n "${1:-}" ] || return 0
    if podman image exists "$1" 2>/dev/null; then podman rmi "$1" >/dev/null 2>&1 || true; fi
}

# build_check_promote SERVICE CANDIDATE REBUILD V311 V312 V313 BUILD_CMD...
# Builds under the CANDIDATE tag (BUILD_CMD must tag its output CANDIDATE), runs every check on the candidate,
# and only after all of them pass retags it to SERVICE. On any failure the candidate tag is removed and the
# SERVICE tag is left exactly as it was, so the runner's RA_IMAGE (which names the service tag) never points at
# an image that failed a check. With an existing SERVICE image and REBUILD=0 nothing is built; that image is
# checked and kept. Dry run: prints the plan, builds and tags nothing. Returns 0, or 1 after cleaning up.
RA_CANDIDATE=""
build_check_promote() {
    local service="$1" cand="$2" rebuild="$3" v311="$4" v312="$5" v313="$6" check promote=0 out lines=() py_out tools_out
    shift 6
    RA_CANDIDATE=""
    if podman image exists "$service" 2>/dev/null && [ "$rebuild" -eq 0 ]; then
        already_ok "image $service already exists (use --rebuild to build again)"
        check="$service"
    else
        RA_CANDIDATE="$cand"
        say ""
        say "The build needs the network and takes several minutes. If it fails with a user-namespace"
        say "or AppArmor message, stop and report it."
        say "The image is built as $cand; $service is untouched until every check passes."
        run_change "build $cand from Containerfile.runner with the pinned inputs" "$@"
        add_undo "podman rmi $service"
        check="$cand"
        promote=1
    fi
    if ! podman image exists "$check" 2>/dev/null; then
        say ""
        say "(dry-run) after a build this step also runs two read-only container checks, the SMOKE CHECK, retags the candidate to $service only if all pass, and writes the image record."
        return 0
    fi
    say ""
    run_change "check: installed versions inside the image (read-only container run)" \
        podman run --rm --pull=never "$check" cat /etc/ra-image-versions
    run_change "check: no network, read-only root (expect: lo, then a read-only error)" \
        podman run --rm --pull=never --network none --read-only --cap-drop ALL "$check" bash -c 'ls /sys/class/net; touch /usr/x 2>&1 | head -1'
    say ""
    say "SMOKE CHECK: --network none --read-only, PATH=/usr/bin:/bin: curl path, Python $v313, 1"
    if [ "$APPLY" -ne 1 ]; then
        say "  (dry-run) not run."
        record PLANNED "smoke check for $check"
        return 0
    fi
    out="$(podman run --rm --pull=never --network none --read-only --cap-drop ALL "$check" \
        env -i PATH=/usr/bin:/bin sh -c 'command -v curl; python3 --version; python3 -c "print(1)"' 2>&1)" || {
        discard_image "$RA_CANDIDATE"
        err "SMOKE CHECK FAILED (the command exited non-zero). Output: $out"
        return 1
    }
    say "$out" | sed 's/^/  | /'
    mapfile -t lines <<<"$out"
    if [ "${#lines[@]}" -ne 3 ]; then
        discard_image "$RA_CANDIDATE"; err "SMOKE CHECK FAILED: expected 3 lines, got ${#lines[@]}"; return 1
    fi
    if ! [[ ${lines[0]} =~ ^/.*/curl$ ]]; then
        discard_image "$RA_CANDIDATE"; err "SMOKE CHECK FAILED: no curl path on PATH=/usr/bin:/bin"; return 1
    fi
    if [ "${lines[1]}" != "Python $v313" ]; then
        discard_image "$RA_CANDIDATE"; err "SMOKE CHECK FAILED: expected Python $v313 (got: ${lines[1]})"; return 1
    fi
    if [ "${lines[2]}" != "1" ]; then
        discard_image "$RA_CANDIDATE"; err "SMOKE CHECK FAILED: python3 -c 'print(1)' printed '${lines[2]}'"; return 1
    fi
    say "SMOKE CHECK: uv venv from /usr/local/bin/python3.11, 3.12 and 3.13 (the entrypoint's phase 1 call)"
    py_out="$(smoke_python_links "$check" "$v311" "$v312" "$v313")" || {
        discard_image "$RA_CANDIDATE"
        err "SMOKE CHECK FAILED (python3.NN links): $py_out"
        return 1
    }
    say "$py_out" | sed 's/^/  | /'
    say "SMOKE CHECK: every tool in the manifest reports its pinned version (read-only, no network, PATH=/usr/local/bin:/usr/bin:/bin)"
    tools_out="$(smoke_tools "$check")" || {
        discard_image "$RA_CANDIDATE"
        err "SMOKE CHECK FAILED (tool manifest): $tools_out"
        return 1
    }
    say "$tools_out" | sed 's/^/  | /'
    say "SMOKE CHECK PASSED."
    record DONE "smoke check passed for $check"
    if [ "$promote" -eq 1 ]; then
        if ! podman tag "$cand" "$service"; then
            discard_image "$RA_CANDIDATE"; err "could not retag $cand as $service; $service is unchanged"; return 1
        fi
        record DONE "promoted $cand to $service after every check passed"
        discard_image "$RA_CANDIDATE"
        RA_CANDIDATE=""
    fi
    return 0
}
