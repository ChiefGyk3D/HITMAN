#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# apply-server: install the remote runner on an AI-server host (a box that already serves a model server and
# must keep serving it). Apply only, dry run by default. No journal, no undo, no rollback: it never stops, signals,
# restarts or deletes anything (only its own temp directory). If a step fails it stops and prints which components
# THIS run created, with the runbook row and exact removal command for each. Removal is a human job
# (safehouse/docs/ai-server-apply.md). Components, in order: packages (podman uidmap passt; nftables must already be
# there), account (fixed ra-runner), linger, tools (entrypoint, extractor, config), base (/srv/ra-runner), sshd-key,
# sshd-dropin (Match User, forced command), limits (CI slice ceilings bounded by this host), egress (07 script),
# then a live end-to-end check of the real path.
#
# usage: apply-server.sh [--args-file FILE] [flags] [--apply]     dry run, or apply (terminal + typed word)
#        apply-server.sh [--args-file FILE] [flags] --status      read-only: each component present/absent/differs
#        apply-server.sh --print-apt-config                       the apt configuration the install runs under (stdout)
#        apply-server.sh --removal ID|list                        print the removal commands (never runs them)
# Run it as root, always in this form (bash -p, a cleared environment):
#   sudo env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin /bin/bash -p /abs/path/apply-server.sh ...
# Required flags (no defaults for any site value or limit; see contracts/examples/server-apply.args.example):
#   --expect-host NAME  --key-file FILE  --from ADDR  --resolver ADDR  --image-tag TAG  --ai-unit UNIT (repeat)
#   --ai-memory-reserve SIZE  --ai-cpu-reserve PCT   (the model server keeps these; each at least 10 percent of the host)
#   --ci-cpu-weight N  --ci-memory-high X  --ci-memory-max X  --ci-tasks-max N  --ci-cpu-quota PCT
#   --max-jobs N  --mem-budget-mb N  --cpu-budget N  --load-guard N
# Optional: --ollama-port N (repeat, default 11434 11435)  --host-addr ADDR (repeat)
#           --ack-manual-connector-test  --ack-apt-service-hooks  --allow-global-ipv6  --ack-package-plan SHA  --ack-deb-digests SHA
#           --ack-no-namespace-shims  --ack-no-install-limits (all command line only; see the doc)
# Exit codes: 0 ok; 1 failed after changes began (the report lists what was created); 2 usage; 3 refused before any
# change; 4 not confirmed.

# ---- FIRST EXECUTABLE LINES: bash must run in privileged mode (-p) with a clean start --------------------------
# bash -p ignores SHELLOPTS, BASHOPTS, BASH_ENV, ENV and exported functions. Without it an inherited
# SHELLOPTS=xtrace with a PS4 command, or an exported function, may already have run as root. Refuse at once.
RA_MSG='refusing to run: bash must run in privileged mode (-p) with BASH_ENV and ENV absent. Use: sudo env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin /bin/bash -p /abs/path/apply-server.sh ...'
[[ -z ${BASH_ENV+x} && -z ${ENV+x} && $SHELLOPTS != *xtrace* && $SHELLOPTS != *verbose* && $SHELLOPTS != *allexport* && $SHELLOPTS != *posix* && $- == *p* ]] || { printf 'ERROR: %s\n' "$RA_MSG" >&2; exit 1; }
builtin set -Eeuo pipefail
builtin umask 077
while builtin read -r _fn; do builtin unset -f -- "$_fn"; done < <(builtin compgen -A function)
while builtin read -r _v; do
    case " TERM PWD OLDPWD SHLVL _ " in *" $_v "*) continue ;; esac
    builtin unset -- "$_v" 2>/dev/null || true
done < <(builtin compgen -e)
builtin export -n SHELLOPTS BASHOPTS
builtin unset _fn _v RA_MSG
IFS=$' \t\n'
builtin export LANG=C LC_ALL=C HOME=/root DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1
builtin export PATH=/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin # seam:path
builtin unset BASH_ENV ENV CDPATH
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SRCDIR="$(cd -- "$HERE/.." && pwd)"
INVOKE="sudo env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin /bin/bash -p $HERE/apply-server.sh"

# ---- fixed names and paths (R maps a path below ROOT; the root is / in real use) --------------------------------
ROOT=/ # seam:root
OU=0 OG=0 # seam:own
TRUSTTOP=/ # seam:trusttop
MINUID=1000 # seam:minuid
cg2_ok() { [ "$(stat -fc %T /sys/fs/cgroup 2>/dev/null)" = cgroup2fs ]; } # seam:cgv2
R() { printf '%s%s' "${ROOT%/}" "$1"; }
NAME=ra-runner HOMEDIR=/home/ra-runner NSHELL=/bin/sh GECOS='ra-runner CI account'
LIBDIR=/usr/local/lib/ra-runner ENTRY=/usr/local/lib/ra-runner/ra-runner-entrypoint GATE=/usr/local/lib/ra-runner/ra-login-gate MARK=/run/ra-ci/egress.loaded MARKDIR=/run/ra-ci BASE=/srv/ra-runner
CONFFILE=/etc/ra-runner.conf ADMDIR=/etc/ra-runner AKDIR=/etc/ssh/ra-runner AKFILE=/etc/ssh/ra-runner/authorized_keys
DROPIN=/etc/ssh/sshd_config.d/60-ra-runner.conf EGDIR=/etc/ra-ci EGNFT=/etc/ra-ci/egress-server.nft
EGUNIT=/etc/systemd/system/ra-ci-egress.service EGGUARD=/etc/systemd/system/ra-ci-egress-guard.service EGTIMER=/etc/systemd/system/ra-ci-egress-guard.timer UNITDIR=/etc/systemd/system LINGER=/var/lib/systemd/linger/ra-runner
PKGS=(podman uidmap passt) PKGDIR=/var/lib/ra-runner-setup PKGREC=/var/lib/ra-runner-setup/installed-packages PKGDONE=/var/lib/ra-runner-setup/installed-packages.done PRC=/usr/sbin/policy-rc.d
# creation order; removal (and the runbook rows R1..R9) is the reverse
CREATE_ORDER=(packages account linger tools base sshd-key limits egress sshd-dropin)
REMOVE_ORDER=(sshd-dropin egress limits sshd-key base tools linger account packages)

say() { printf '%s\n' "$*"; }
err() { printf 'ERROR: %s\n' "$*" >&2; }
die() { err "$1"; exit "${2:-1}"; }
row() { local i; for i in "${!REMOVE_ORDER[@]}"; do [ "${REMOVE_ORDER[i]}" != "$1" ] || { echo "R$((i + 1))"; return 0; }; done; return 1; }

# removal_cmds ID: the exact commands that remove what this script creates. Printed, never run.
removal_cmds() {
    case "$1" in
    egress) printf 'sudo systemctl disable --now ra-ci-egress-guard.timer\nsudo systemctl disable --now ra-ci-egress.service\nsudo nft delete table inet ra_ci_egress\nsudo rm -f -- %s %s %s %s %s.ref %s\nsudo rmdir -- %s %s\nsudo systemctl daemon-reload\n' "$EGUNIT" "$EGGUARD" "$EGTIMER" "$EGNFT" "$EGNFT" "$MARK" "$EGDIR" "$MARKDIR" ;;
    limits) printf '%s\n' 'sudo rm -f -- "/etc/systemd/system/user-$(id -u ra-runner).slice.d/50-ra-ci.conf"' 'sudo rmdir -- "/etc/systemd/system/user-$(id -u ra-runner).slice.d"' 'sudo systemctl daemon-reload' ;;
    sshd-dropin) printf 'sudo rm -f -- %s\nsudo sshd -t\nsudo systemctl reload ssh\n' "$DROPIN" ;;
    sshd-key) printf 'sudo rm -f -- %s\nsudo rmdir -- %s\n' "$AKFILE" "$AKDIR" ;;
    base) printf 'sudo rm -rf --one-file-system -- %s\n' "$BASE" ;;
    tools) printf 'sudo rm -f -- %s/ra-runner-entrypoint %s/ra-archive-extract %s/ra-login-gate %s %s/admission.conf %s/admission.defaults\nsudo rmdir -- %s %s\n' \
        "$LIBDIR" "$LIBDIR" "$LIBDIR" "$CONFFILE" "$ADMDIR" "$ADMDIR" "$LIBDIR" "$ADMDIR" ;;
    linger) printf 'sudo loginctl disable-linger %s\n' "$NAME" ;;
    account) printf 'sudo loginctl terminate-user %s\nsudo deluser --remove-home -- %s\n' "$NAME" "$NAME" ;;
    packages) cat <<EOF
list="\$(sudo comm -12 <(sudo sort $PKGREC) <(sudo sort $PKGDONE))" && [ -n "\$list" ] && sudo apt-get remove -- \$list \\
  && out="\$(dpkg-query -W -f='\${db:Status-Abbrev} \${Package}\n' -- \$list)" && [ -n "\$out" ] \\
  && awk -v w="\$list" 'BEGIN { n = split(w, a, " "); for (i = 1; i <= n; i++) want[a[i]] = 1 } !(\$2 in want) || seen[\$2]++ || substr(\$1, 2, 1) == "i" { bad = 1 } { got++ } END { exit (bad || got != n) }' <<<"\$out" \\
  && sudo rm -f -- $PKGREC $PKGDONE && sudo rmdir -- $PKGDIR \\
  || { echo 'STOPPED: nothing was removed, or a step failed, and the record is kept. Read the check of row R9 in safehouse/docs/ai-server-apply.md'; false; }
EOF
        ;;
    *) return 1 ;;
    esac
}

apt_iso_text() { # the apt configuration every apt call of this script runs under (--print-apt-config prints it)
    printf '%s\n' 'Dir::Etc::main "/dev/null";' 'Dir::Etc::parts "/dev/null";' 'APT::Update::Pre-Invoke "";' 'APT::Update::Post-Invoke "";' 'APT::Update::Pre-Invoke-Success "";' \
        'APT::Update::Post-Invoke-Success "";' 'DPkg::Pre-Invoke "";' 'DPkg::Post-Invoke "";' 'DPkg::Pre-Install-Pkgs "";'
}

# ---- arguments ---------------------------------------------------------------------------------------------------
declare -A OPT=()
APPLY=0 MODE=plan ACK=0 ACK_APT=0 ALLOW_V6=0 ACK_NS=0 ACK_LIM=0 NS_SHIMS=1 LIM_SCOPE=1 ACK_PLAN="" ACK_DEB="" ARCHDIR="" RMID="" AI_UNITS=() PORTS=() EXTRA=() ARGS_FILE=""
VALUE_FLAGS=" expect-host key-file from resolver image-tag ai-memory-reserve ai-cpu-reserve ci-cpu-weight ci-memory-high ci-memory-max ci-tasks-max ci-cpu-quota max-jobs mem-budget-mb cpu-budget load-guard "
usage() { sed -n '/^# usage:/,/^# Exit codes/s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; }
parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
        --apply) APPLY=1; shift; continue ;;
        --status) MODE=status; shift; continue ;;
        --print-apt-config) MODE=aptcfg; shift; continue ;;
        --ack-manual-connector-test) ACK=1; shift; continue ;;
        --ack-apt-service-hooks) ACK_APT=1; shift; continue ;;
        --allow-global-ipv6) ALLOW_V6=1; shift; continue ;;
        --ack-no-namespace-shims) ACK_NS=1; shift; continue ;;
        --ack-no-install-limits) ACK_LIM=1; shift; continue ;;
        -h | --help) usage; exit 0 ;;
        esac
        [ $# -ge 2 ] || die "unknown argument or missing value: $1" 2
        case "$1" in
        --args-file) ;; # read first, below
        --removal) MODE=removal RMID="$2" ;;
        --ack-package-plan) ACK_PLAN="$2" ;;
        --ack-deb-digests) ACK_DEB="$2" ;;
        --ai-unit) AI_UNITS+=("$2") ;;
        --ollama-port) PORTS+=("$2") ;;
        --host-addr) EXTRA+=("$2") ;;
        --*) [[ $VALUE_FLAGS == *" ${1#--} "* ]] || die "unknown argument: $1" 2; OPT["${1#--}"]="$2" ;;
        *) die "unknown argument: $1" 2 ;;
        esac
        shift 2
    done
}
# The args file is data (never sourced): one "--flag value" per line, # comments. It is read first, so a flag
# on the command line wins. It must be a plain file owned by root, not writable by others.
# trusted_file FILE WHAT CODE: an absolute path with no . or .. part, a regular file (no symlink) owned by root and not group
# or world writable, and EVERY directory above it up to / owned by root, not group or world writable, not a symlink.
# Operator-supplied files are read ONCE after this.
trusted_file() {
    local d="$1" m
    [[ $1 == /* && $1 != */../* && $1 != */.. && $1 != */./* ]] || die "$2 must be an absolute path without . or .. parts" "$3"
    [ -f "$1" ] && [ ! -L "$1" ] || die "$2 is missing, a symlink, or not a regular file" "$3"
    m="$(stat -c '%u %a' -- "$1")" || die "cannot read the owner of $2" "$3"
    [ "${m% *}" = "$OU" ] && [ $((8#${m#* } & 8#022)) -eq 0 ] || die "$2 must be owned by root and not writable by group or others" "$3"
    while d="$(dirname -- "$d")"; do
        [ -d "$d" ] && [ ! -L "$d" ] || die "a directory on the path of $2 is missing or a symlink: $d" "$3"
        m="$(stat -c '%u %a' -- "$d")" || die "cannot read the owner of $d" "$3"
        [ "${m% *}" = "$OU" ] && [ $((8#${m#* } & 8#022)) -eq 0 ] || die "the directory of $2 ($d) must be owned by root and not writable by group or others" "$3"
        [ "$d" != "$TRUSTTOP" ] && [ "$d" != / ] || break
    done
}
read_args_file() {
    local f="$1" line n=0 text
    trusted_file "$f" "the args file" 2
    text="$(cat -- "$f")" || die "cannot read the args file" 2 # one read; every line below comes from this copy
    FILE_ARGS=()
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n + 1))
        case "$line" in '' | \#*) continue ;; esac
        [[ $line =~ ^(--[a-z0-9-]+)([[:space:]]+([A-Za-z0-9._:/@+~%-]+))?[[:space:]]*$ ]] || die "args file line $n is not '--flag [value]'" 2
        case "${BASH_REMATCH[1]}" in --args-file | --apply | --status | --removal | --ack-manual-connector-test | --ack-apt-service-hooks | --allow-global-ipv6 | --ack-no-namespace-shims | --ack-no-install-limits | --ack-package-plan | --ack-deb-digests) die "args file line $n: ${BASH_REMATCH[1]} is not allowed in a file" 2 ;; esac
        FILE_ARGS+=("${BASH_REMATCH[1]}")
        [ -z "${BASH_REMATCH[3]}" ] || FILE_ARGS+=("${BASH_REMATCH[3]}")
    done <<<"$text"
}
FILE_ARGS=()
RAW=("$@")
for ((i = 0; i < ${#RAW[@]}; i++)); do
    [ "${RAW[i]}" != --args-file ] || { [ -z "$ARGS_FILE" ] || die "--args-file given twice" 2; ARGS_FILE="${RAW[i + 1]:-}"; }
done
[ -z "$ARGS_FILE" ] || read_args_file "$ARGS_FILE"
parse_args "${FILE_ARGS[@]+"${FILE_ARGS[@]}"}" "$@"

[ "$MODE" != aptcfg ] || { apt_iso_text; exit 0; }
if [ "$MODE" = removal ]; then
    if [ "$RMID" = list ]; then for i in "${!REMOVE_ORDER[@]}"; do say "R$((i + 1)) ${REMOVE_ORDER[i]}"; done; exit 0; fi
    removal_cmds "$RMID" || die "unknown component: $RMID (list them with --removal list)" 2
    exit 0
fi

# ---- validation and host bounds ----------------------------------------------------------------------------------
v() { [[ ${OPT[$1]:-} =~ $2 ]] || die "--$1 $3" 2; }
size_kib() {
    local n="${1%[KMGT]}"
    case "${1: -1}" in K) echo "$n" ;; M) echo $((n * 1024)) ;; G) echo $((n * 1048576)) ;; T) echo $((n * 1073741824)) ;; *) echo $(((n + 1023) / 1024)) ;; esac
}
host_caps() { # CPU_CAP (percent, 100 per CPU) and MEM_KIB: nproc and MemTotal, lowered by every cpu.max and memory.max at the
    # cgroup root, /user.slice (where the CI slice lives) and each ancestor of this script's own cgroup. Unreadable is rc 1.
    local n line lvl="" d q p lv
    local -a parts levels=("" /user.slice)
    n="$(nproc)" && [[ $n =~ ^[1-9][0-9]{0,5}$ ]] || return 1
    CPU_CAP=$((n * 100))
    MEM_KIB="$(sed -n 's/^MemTotal:[[:space:]]*\([1-9][0-9]*\)[[:space:]]*kB$/\1/p' "$(R /proc/meminfo)")" && [[ $MEM_KIB =~ ^[1-9][0-9]{0,14}$ ]] || return 1
    line="$(grep -E '^0::/[A-Za-z0-9._@:/-]*$' -- "$(R /proc/self/cgroup)")" || return 1
    IFS=/ read -r -a parts <<<"${line#0::/}"
    for d in "${parts[@]}"; do if [ -n "$d" ]; then lvl="$lvl/$d"; levels+=("$lvl"); fi; done
    for lv in "${levels[@]}"; do
        d="$(R /sys/fs/cgroup)$lv"
        if [ -e "$d/cpu.max" ]; then
            IFS=' ' read -r q p <"$d/cpu.max" || return 1
            if [ "$q" != max ]; then
                [[ $q =~ ^[1-9][0-9]{0,11}$ && $p =~ ^[1-9][0-9]{0,11}$ ]] || return 1
                n=$((q * 100 / p))
                [ "$n" -ge 1 ] || return 1
                [ "$n" -ge "$CPU_CAP" ] || CPU_CAP="$n"
            fi
        fi
        if [ -e "$d/memory.max" ]; then
            IFS= read -r q <"$d/memory.max" || return 1
            if [ "$q" != max ]; then
                [[ $q =~ ^[1-9][0-9]{0,17}$ ]] || return 1
                [ $((q / 1024)) -ge "$MEM_KIB" ] || MEM_KIB=$((q / 1024))
            fi
        fi
    done
}
validate() {
    local u p n head ceil hr
    v expect-host '^[A-Za-z0-9][A-Za-z0-9.-]{0,62}$' "is required (this machine's host name)"
    v key-file '^/[A-Za-z0-9._/@+-]+$' "is required (absolute path of the runner public key)"
    v from '^[0-9A-Fa-f:.]+(/[0-9]{1,3})?$' "is required (the address or CIDR sshd sees the runner key arrive from)"
    v resolver '^[0-9A-Fa-f:.]+$' "is required (the one DNS resolver address the runner may reach)"
    v image-tag '^[a-z0-9./_:-]+$' "is required (local image tag)"
    v ci-cpu-weight '^([1-9][0-9]{0,3}|10000)$' "is required (1..10000; measured, no default)"
    v ci-tasks-max '^[1-9][0-9]{1,8}$' "is required (at least 64)"
    v ci-cpu-quota '^[1-9][0-9]{0,4}%$' "is required and finite (for example 800%)"
    for n in ci-memory-high ci-memory-max ai-memory-reserve; do v "$n" '^[1-9][0-9]{0,8}[KMGT]?$' "is required and finite (a size such as 24G)"; done
    v ai-cpu-reserve '^[1-9][0-9]{0,4}%$' "is required: a finite percentage the model server keeps for itself"
    for n in max-jobs mem-budget-mb cpu-budget load-guard; do v "$n" '^[0-9]{1,9}$' "is a required number"; done
    [ "${OPT[ci-tasks-max]}" -ge 64 ] || die "--ci-tasks-max must be at least 64" 2
    [ "$(size_kib "${OPT[ci-memory-max]}")" -ge "$(size_kib "${OPT[ci-memory-high]}")" ] || die "--ci-memory-max must be at least --ci-memory-high" 2
    [ "${OPT[max-jobs]}" -ge 1 ] && [ "${OPT[max-jobs]}" -le 100 ] && [ "${OPT[mem-budget-mb]}" -ge 2048 ] && [ "${OPT[mem-budget-mb]}" -le 1048576 ] &&
        [ "${OPT[cpu-budget]}" -ge 1 ] && [ "${OPT[cpu-budget]}" -le 1024 ] && [ "${OPT[load-guard]}" -le 1000 ] || die "an admission number is outside the range the entrypoint accepts" 2
    [ -z "$ACK_PLAN" ] || [[ $ACK_PLAN =~ ^[0-9a-f]{64}$ ]] || die "--ack-package-plan takes the sha256 the dry run printed" 2
    [ -z "$ACK_DEB" ] || [[ $ACK_DEB =~ ^[0-9a-f]{64}$ ]] || die "--ack-deb-digests takes the digest-list sha256 inspect-packages.sh printed" 2
    [ "${#AI_UNITS[@]}" -gt 0 ] || die "--ai-unit is required (repeat per unit): the running model-server service" 2
    for u in "${AI_UNITS[@]}"; do [[ $u =~ ^[A-Za-z0-9_.@:-]+\.service$ && $u != *..* && $u != *@.* ]] || die "bad --ai-unit $u (a concrete .service name, not a template)" 2; done
    [ "${#PORTS[@]}" -gt 0 ] || PORTS=(11434 11435)
    for p in "${PORTS[@]}"; do [[ $p =~ ^[1-9][0-9]{0,4}$ ]] && [ "$p" -le 65535 ] || die "bad --ollama-port" 2; done
    for p in "${EXTRA[@]+"${EXTRA[@]}"}"; do [[ $p =~ ^[0-9A-Fa-f:.]+$ ]] || die "bad --host-addr (one address, no prefix)" 2; done
    # The limits are bounded by what this host really has, so a typo cannot leave the model server without its share.
    host_caps || die "cannot determine the effective CPU capacity and memory (nproc, /proc/meminfo, cpu.max and memory.max up the cgroup chain); refusing" 2
    p="$(size_kib "${OPT[ai-memory-reserve]}")"
    [ "$p" -lt "$MEM_KIB" ] && [ $((p * 10)) -ge "$MEM_KIB" ] || die "--ai-memory-reserve must be at least 10 percent and below the effective memory (${MEM_KIB}K)" 2
    hr=$(((MEM_KIB + 9) / 10))
    [ "$hr" -ge 1048576 ] || hr=1048576 # OS headroom: the larger of 1 GiB and 10 percent
    ceil=$((MEM_KIB - p - hr))
    [ "$ceil" -gt 0 ] && [ "$(size_kib "${OPT[ci-memory-max]}")" -le "$ceil" ] || die "--ci-memory-max ${OPT[ci-memory-max]} is above this host's ceiling (${ceil}K = memory ${MEM_KIB}K - reserve - headroom)" 2
    n="${OPT[ai-cpu-reserve]%\%}"
    [ "$n" -lt "$CPU_CAP" ] && [ $((n * 10)) -ge "$CPU_CAP" ] || die "--ai-cpu-reserve must be at least 10 percent and below the effective CPU capacity (${CPU_CAP}%)" 2
    [ "${OPT[ci-cpu-quota]%\%}" -le $((CPU_CAP - n)) ] || die "--ci-cpu-quota ${OPT[ci-cpu-quota]} is above this host's ceiling ($((CPU_CAP - n))% = capacity ${CPU_CAP}% - reserve)" 2
}

# ---- component states: each st_<id> sets COMP (absent|match|differs|unreadable) and WHY; it reads, never writes -----
FS="" COMP="" WHY="" NA=0 NM=0 ND=0 NU=0 ABSL="" RUID="" RGID=""
agg_reset() { NA=0 NM=0 ND=0 NU=0 WHY="" ABSL=""; }
agg_done() {
    if [ "$NU" -gt 0 ]; then COMP=unreadable
    elif [ "$ND" -gt 0 ] || { [ "$NA" -gt 0 ] && [ "$NM" -gt 0 ]; }; then COMP=differs; WHY="$WHY$ABSL"
    elif [ "$NA" -gt 0 ]; then COMP=absent
    else COMP=match; fi
}
# fstate PATH UID GID MODE SRC: SRC is dir, any, or a file whose bytes must equal; "-" skips the owner or mode check.
# "no such file" is absent; any other failed read is unreadable (never a guess).
fstate() {
    local p out rc=0 u g m t v
    p="$(R "$1")"
    out="$(stat -c '%u:%g:%a:%F' -- "$p" 2>&1)" || rc=$?
    if [ "$rc" -ne 0 ]; then
        case "$out" in *'No such file or directory'*) FS=absent ;; *) FS=unreadable; WHY="$WHY $1: cannot read ($out);" ;; esac
        return 0
    fi
    IFS=: read -r u g m t <<<"$out"
    FS=match
    if [ "$5" = dir ]; then [ "$t" = directory ] || FS=differs; else [[ $t == regular*file ]] || FS=differs; fi
    { [ "$2" = - ] || [ "$u" = "$2" ]; } && { [ "$3" = - ] || [ "$g" = "$3" ]; } && { [ "$4" = - ] || [ "$m" = "$4" ]; } || FS=differs
    if [ "$FS" = match ] && [ "$5" != dir ] && [ "$5" != any ]; then
        rc=0
        if [[ $5 == =* ]]; then v="${5#=}"; cmp -s -- "$p" <(printf '%s\n' "${!v}") || rc=$?; else cmp -s -- "$p" "$5" || rc=$?; fi
        case "$rc" in 0) ;; 1) FS=differs ;; *) FS=unreadable; WHY="$WHY $1: cannot compare;" ;; esac
    fi
    [ "$FS" != differs ] || WHY="$WHY $1: differs;"
}
item() {
    fstate "$@"
    case "$FS" in absent) NA=$((NA + 1)); ABSL="$ABSL $1: absent;" ;; match) NM=$((NM + 1)) ;; differs) ND=$((ND + 1)) ;; *) NU=$((NU + 1)) ;; esac
}
ids() { # RUID, RGID of the runner account; empty when it does not exist; rc 1 when it cannot be read
    local line rc=0
    RUID="" RGID=""
    line="$(getent passwd "$NAME")" || rc=$?
    [ "$rc" -ne 2 ] || return 0
    [ "$rc" -eq 0 ] || return 1
    IFS=: read -r _ _ RUID RGID _ <<<"$line"
}
# subid_ok FILE: exactly one line for the account, start 100000 or more, 65536..1048576 ids, no overlap with another line
subid_ok() {
    local f="$1" line name s c n=0 ms="" mc="" os oc
    local -a others=()
    [ -f "$f" ] && [ ! -L "$f" ] || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        [[ $line =~ ^([^:]+):(0|[1-9][0-9]{0,9}):(0|[1-9][0-9]{0,9})$ ]] || return 1
        name="${BASH_REMATCH[1]}" s="${BASH_REMATCH[2]}" c="${BASH_REMATCH[3]}"
        [ "$c" -ge 1 ] && [ $((s + c)) -le 4294967296 ] || return 1
        if [ "$name" = "$NAME" ]; then n=$((n + 1)); ms="$s" mc="$c"; else others+=("$s $c"); fi
    done <"$f"
    [ "$n" -eq 1 ] && [ "$ms" -ge 100000 ] && [ "$mc" -ge 65536 ] && [ "$mc" -le 1048576 ] || return 1
    for line in "${others[@]+"${others[@]}"}"; do
        read -r os oc <<<"$line"
        if [ "$ms" -lt $((os + oc)) ] && [ "$os" -lt $((ms + mc)) ]; then return 1; fi
    done
}
PKG_MISSING=()
st_packages() {
    local p st rc
    agg_reset
    PKG_MISSING=()
    for p in "${PKGS[@]}"; do
        rc=0
        st="$(dpkg-query -W -f='${Status}' -- "$p" 2>/dev/null)" || rc=$?
        if [ "$rc" -eq 1 ] && [ -z "$st" ]; then st="not-installed"; rc=0; fi
        if [ "$rc" -ne 0 ]; then NU=$((NU + 1)); WHY="$WHY $p: dpkg state unreadable;"; continue; fi
        case "$st" in
        'install ok installed') NM=$((NM + 1)) ;;
        *'not-installed') NA=$((NA + 1)); PKG_MISSING+=("$p") ;;
        *) ND=$((ND + 1)); WHY="$WHY $p: dpkg state '$st';" ;;
        esac
    done
    agg_done
    # some missing and some installed: an apply installs only the missing ones, so that is "absent" here
    if [ "$COMP" = differs ] && [ "$ND" -eq 0 ]; then COMP=absent; WHY=" missing: ${PKG_MISSING[*]}"; fi
    [ "$COMP" != absent ] || [ ! -e "$(R "$PKGREC")" ] || { COMP=differs; WHY=" the install record $PKGREC exists but packages are missing"; }
}
st_account() {
    local line rc=0 f g m=""
    local -a fld
    COMP=absent WHY=""
    line="$(getent passwd "$NAME" 2>&1)" || rc=$?
    case "$rc" in 0) ;; 2) return 0 ;; *) COMP=unreadable; WHY=" getent passwd failed ($rc)"; return 0 ;; esac
    IFS=: read -r -a fld <<<"$line"
    [[ ${fld[4]:-} =~ ^${GECOS}(,*)$ ]] || m="$m comment;"
    [ "${fld[5]:-}" = "$HOMEDIR" ] && [ "${fld[6]:-}" = "$NSHELL" ] || m="$m home or shell;"
    [[ ${fld[2]} =~ ^[0-9]+$ && ${fld[2]} -ge $MINUID ]] || m="$m uid below $MINUID;"
    g="$(id -nG -- "$NAME" 2>/dev/null)" || { COMP=unreadable; WHY=" cannot read the groups"; return 0; }
    [ "$g" = "$NAME" ] || m="$m groups ($g);"
    f="$(getent shadow "$NAME" 2>/dev/null)" || { COMP=unreadable; WHY=" cannot read the shadow entry (run as root)"; return 0; }
    [[ $f == "$NAME":[\!\*]* ]] || m="$m password not locked;"
    subid_ok "$(R /etc/subuid)" && subid_ok "$(R /etc/subgid)" || m="$m subuid/subgid range;"
    if [ -z "$m" ]; then COMP=match; else COMP=differs; WHY="$m"; fi
}
st_linger() { agg_reset; item "$LINGER" - - - any; agg_done; }
st_tools() {
    agg_reset
    item "$LIBDIR" "$OU" "$OG" 755 dir
    item "$LIBDIR/ra-runner-entrypoint" "$OU" "$OG" 755 "$SRCDIR/ra-runner-entrypoint"
    item "$LIBDIR/ra-archive-extract" "$OU" "$OG" 755 "$SRCDIR/ra-archive-extract"
    item "$GATE" "$OU" "$OG" 755 =X_GATE
    item "$CONFFILE" "$OU" "$OG" 644 =X_CONF
    item "$ADMDIR" "$OU" "$OG" 755 dir
    item "$ADMDIR/admission.defaults" "$OU" "$OG" 444 =X_ADMDEF
    item "$ADMDIR/admission.conf" "$OU" "$OG" 644 =X_ADM
    agg_done
}
st_base() {
    local d
    agg_reset
    item "$BASE" "${RUID:--}" "${RGID:--}" 700 dir
    for d in jobs cache locks staging; do item "$BASE/$d" "${RUID:--}" "${RGID:--}" 700 dir; done
    agg_done
}
st_sshd_key() { agg_reset; item "$AKDIR" "$OU" "$OG" 755 dir; item "$AKFILE" "$OU" "$OG" 644 =X_KEY; agg_done; }
st_sshd_dropin() { agg_reset; item "$DROPIN" "$OU" "$OG" 644 =X_DROPIN; agg_done; }
st_limits() {
    local s="user-${RUID:-none}.slice" k want got
    agg_reset
    if [ -z "$RUID" ]; then COMP=absent; return 0; fi
    item "$UNITDIR/$s.d" "$OU" "$OG" 755 dir
    item "$UNITDIR/$s.d/50-ra-ci.conf" "$OU" "$OG" 644 =X_SLICE
    agg_done
    [ "$COMP" = match ] || return 0
    # the live values must agree with the file: one list (limit_list) feeds the file, this readback and --status
    while IFS='|' read -r k _ want; do
        if [ "$k" = CPUQuota ]; then got="$(cat -- "$(R "/sys/fs/cgroup/user.slice/$s/cpu.max")" 2>&1)" || got="unreadable ($got)"
        else got="$(systemctl show -p "$k" --value "$s")" || got="unreadable"; fi
        [ "$got" = "$want" ] || { COMP=differs; WHY="$WHY $s $k is $got, expected $want;"; }
    done < <(limit_list)
}
egress_env() { EGENV=(RA_RUNNER_UID="${1:-$RUID}" RA_HOST_ADDRS="${HOSTS[*]}" RA_OLLAMA_PORTS="${PORTS[*]}" RA_RESOLVER_ADDRS="${OPT[resolver]}" RA_CONNECTOR_ADDRS="${OPT[from]}"); [ "$ALLOW_V6" -eq 0 ] || EGENV+=(RA_ALLOW_GLOBAL_IPV6=1); }
st_egress() {
    local tbl
    agg_reset
    item "$EGDIR" "$OU" "$OG" 755 dir
    item "$EGNFT" "$OU" "$OG" 644 any
    item "$EGNFT.ref" "$OU" "$OG" 644 any
    item "$EGUNIT" "$OU" "$OG" 644 any
    item "$EGGUARD" "$OU" "$OG" 644 any
    item "$EGTIMER" "$OU" "$OG" 644 any
    if tbl="$(nft list tables 2>&1)"; then
        if grep -qx 'table inet ra_ci_egress' <<<"$tbl"; then NM=$((NM + 1)); else NA=$((NA + 1)); ABSL="$ABSL nft table: absent;"; fi
    else NU=$((NU + 1)); WHY="$WHY nft list tables failed ($tbl);"; fi
    agg_done
    if [ "$COMP" = match ]; then
        { [ -n "$RUID" ] && egress_env && env "${EGENV[@]}" bash "$SRCDIR/server/07-egress-filter-server.sh" --check >/dev/null 2>&1; } || { COMP=differs; WHY=" the egress script --check does not accept the loaded table or its reference"; }
    fi
}
state_of() { # ID: sets COMP and WHY
    ids || { COMP=unreadable; WHY=" cannot read the runner account"; return 0; }
    "st_${1//-/_}"
}

# ---- expected content (written to the work directory; the files the states compare against) ---------------------
WORK=""
limit_list() { # name|value in the slice file|value the live slice must report: the ONE list for the file, the readback and --status
    local q="${OPT[ci-cpu-quota]%\%}"
    printf '%s\n' "CPUWeight|${OPT[ci-cpu-weight]}|${OPT[ci-cpu-weight]}" "MemoryHigh|${OPT[ci-memory-high]}|$(numfmt --from=iec "${OPT[ci-memory-high]}")" \
        "MemoryMax|${OPT[ci-memory-max]}|$(numfmt --from=iec "${OPT[ci-memory-max]}")" "TasksMax|${OPT[ci-tasks-max]}|${OPT[ci-tasks-max]}" "CPUQuota|${OPT[ci-cpu-quota]}|$((q * 1000)) 100000"
}
gen_expected() { # the expected file contents live in variables (status writes nothing); apply writes them out with instv
    X_KEY="$(printf 'restrict,from="%s",command="%s" %s ra-runner-key' "${OPT[from]}" "$GATE" "$KTYPE $KB64")"
    X_DROPIN="$({ printf 'Match User %s\n' "$NAME"; printf '    %s\n' "AuthorizedKeysFile $AKFILE" 'PasswordAuthentication no' 'KbdInteractiveAuthentication no' 'PermitTTY no' \
        'AllowTcpForwarding no' 'AllowAgentForwarding no' 'X11Forwarding no' 'PermitTunnel no' 'GatewayPorts no' 'PermitUserRC no' 'MaxSessions 4' "ForceCommand $GATE"; })"
    X_GATE="$(printf '#!/bin/sh\n# apply-server.sh login gate: a session runs only while the egress guard proved the filter table within the last 20 seconds\nu=0\nm=%s\nr=%s\nd=${m%%/*}\nbad() { echo "ra-runner: the egress filter is not proven loaded; refusing the session" >&2; exit 1; }\nfor x in "$d" "$m" "$r"; do [ ! -L "$x" ] && [ "$(stat -c %%u "$x")" = "$u" ] && [ $(( 0$(stat -c %%a "$x") & 18 )) -eq 0 ] || bad; done\n[ -d "$d" ] && [ -f "$m" ] && [ -f "$r" ] && [ "$(stat -c %%h "$m")" = 1 ] || bad\ntk=$(sed -n %s "$r" | head -n 1); [ -n "$tk" ] && [ "$(cat "$m")" = "$tk" ] || bad\nn=$(date +%%s); t=$(stat -c %%Y "$m"); [ $(( n - t )) -lt 20 ] && [ $(( n - t )) -ge -2 ] || bad\nexec %s "$@"' "$MARK" "$EGNFT" "'s/^# ra-mark-token: \([0-9a-f]\{32\}\)\$/\1/p'" "$ENTRY")"
    X_CONF="$(printf 'RA_BASE=%s\nRA_IMAGE=%s\nRA_NET_MODE=pasta' "$BASE" "${OPT[image-tag]}")"
    X_ADMDEF='This file records that the installer provisioned the compiled admission defaults.'
    X_ADM="$(printf 'RA_MAX_JOBS=%s\nRA_MEM_BUDGET_MB=%s\nRA_CPU_BUDGET=%s\nRA_LOAD_GUARD=%s\nRA_TMPFS_MB=1024\nRA_MAX_ACTIVE_JOBS=32\nRA_MAX_ACTIVE_BYTES=85899345920\nRA_UPLOAD_CLAIM_BYTES=4294967296' \
        "${OPT[max-jobs]}" "${OPT[mem-budget-mb]}" "${OPT[cpu-budget]}" "${OPT[load-guard]}")"
    X_SLICE="$(printf '[Slice]\n'; limit_list | awk -F'|' '{ print $1 "=" $2 }')"
}
host_addrs() { # every global address plus --host-addr, one per line; a failed read is fatal, never an empty list
    local l
    l="$(ip -o addr show scope global)" || die "cannot read the host addresses (ip addr failed)" 3
    { awk '{ split($4, a, "/"); print a[1] }' <<<"$l"; printf '%s\n' "${EXTRA[@]+"${EXTRA[@]}"}"; } | sort -u | sed '/^$/d'
}
check_key() { # the key file: exactly one public key line of a known type that ssh-keygen accepts; sets KTYPE and KB64
    local f="${OPT[key-file]}"
    trusted_file "$f" "the key file" 3
    KEYTXT="$(head -c 2049 -- "$f")" || die "cannot read the key file" 3 # the ONE read; every check below, ssh-keygen and the installed key use this copy
    [ "${#KEYTXT}" -le 2048 ] || die "key file is over 2 KiB" 3
    [[ $KEYTXT != *$'\n'* ]] || die "key file must hold exactly one public key line" 3
    [[ $KEYTXT =~ ^(ssh-ed25519|sk-ssh-ed25519@openssh\.com|ecdsa-sha2-nistp(256|384|521)|ssh-rsa)\ ([A-Za-z0-9+/]+=*)(\ .*)?$ ]] || die "key file is not a public key line of a supported type" 3
    KTYPE="${BASH_REMATCH[1]}" KB64="${BASH_REMATCH[3]}"
    ssh-keygen -l -f <(printf '%s\n' "$KEYTXT") >/dev/null || die "ssh-keygen does not accept the key file" 3
}

# ---- sshd connector safety: Match blocks and Includes this script did not write -----------------------------------
MATCH_BAD=() MATCH_FATAL=() DROPIN_OWN=0
match_names_user() { # "criteria": true when a User criterion of a Match line covers the runner account (sshd patterns)
    local -a t pats
    local i pat hit=0 neg=0
    read -r -a t <<<"$1"
    for ((i = 0; i + 1 < ${#t[@]}; i++)); do
        [ "${t[i],,}" = user ] || continue
        IFS=, read -r -a pats <<<"${t[i + 1]}"
        for pat in "${pats[@]}"; do
            if [[ $pat == '!'* ]]; then case $NAME in ${pat#!}) neg=1 ;; esac; else case $NAME in $pat) hit=1 ;; esac; fi
        done
    done
    [ "$hit" -eq 1 ] && [ "$neg" -eq 0 ]
}
ssh_scan() { # FILE DEPTH: unknown counts as a finding (fail closed)
    local f="$1" depth="$2" rf line n=0 kw rest tok p m
    local -a ms toks
    [ "$DROPIN_OWN" -eq 1 ] && [ "$f" = "$DROPIN" ] && return 0 # this script's own block, byte for byte
    [ "$depth" -le 8 ] || { MATCH_BAD+=("$f: Include nesting too deep"); return 0; }
    rf="$(R "$f")"
    { [ -f "$rf" ] && [ -r "$rf" ]; } || { MATCH_BAD+=("$f: not a readable file"); return 0; }
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n + 1))
        read -r kw rest <<<"$line" || true
        [ -n "$kw" ] || continue
        case "${kw,,}" in
        match) if match_names_user "$rest"; then MATCH_FATAL+=("$f:$n: Match $rest"); else MATCH_BAD+=("$f:$n: Match $rest"); fi ;;
        include)
            read -r -a toks <<<"$rest"
            for tok in "${toks[@]+"${toks[@]}"}"; do
                if [[ ! $tok =~ ^[A-Za-z0-9._/*?@+-]+$ ]]; then MATCH_BAD+=("$f:$n: Include $tok cannot be resolved"); continue; fi
                case "$tok" in /*) p="$tok" ;; *) p="/etc/ssh/$tok" ;; esac
                mapfile -t ms < <({ compgen -G "$(R "$p")" || true; } | LC_ALL=C sort)
                for m in "${ms[@]+"${ms[@]}"}"; do ssh_scan "${m#"${ROOT%/}"}" $((depth + 1)); done
            done ;;
        esac
    done <"$rf"
}
# ---- package install safety: a service-start blocker, an apt configuration without host hooks, dpkg hook refusal ------
# Maintainer scripts must not restart the model server. policy-rc.d (made by this run, removed by this run) denies
# service starts; APT_CONFIG names a file in $WORK that points the main file and parts directory at /dev/null
# (a bare APT_CONFIG=/dev/null does NOT isolate: measured with real apt, apt.conf.d is still read). dpkg cannot be
# isolated, so any dpkg pre/post-invoke hook is refused. ai_sig below detects what these cannot prevent.
BLOCKER=0
drop() { rm -rf --one-file-system -- "$1"; } # the one rm: this run's own work directory and its own policy-rc.d
trust_chain() { # DIR and every directory above it: root-owned, not group or world writable, not a symlink (rc 1 otherwise)
    local d="$1" m
    while :; do
        [ -d "$d" ] && [ ! -L "$d" ] && m="$(stat -c '%u %a' -- "$d")" && [ "${m% *}" = "$OU" ] && [ $((8#${m#* } & 8#022)) -eq 0 ] || return 1
        [ "$d" != "$TRUSTTOP" ] && [ "$d" != / ] || return 0
        d="$(dirname -- "$d")"
    done
}
blocker_dir_ok() { local r; r="$(realpath -e -- "$(R /usr/sbin)")" && trust_chain "$r"; } # a symlinked /usr/sbin is fine when its target passes the trust walk
blocker_text() { printf '#!/bin/sh\n# apply-server.sh service-start blocker (removed by the run that made it)\nexit 101\n'; }
BLOCKER_TOUCHED=0
blocker_on() { # create only; an existing policy-rc.d is refused. Whatever the install did, the state is read AFTER the attempt
    local rc=0
    [ ! -e "$(R "$PRC")" ] && [ ! -L "$(R "$PRC")" ] && blocker_dir_ok || return 1
    blocker_text >"$WORK/prc" || return 1
    BLOCKER_TOUCHED=1 # from here on the report names it
    install -o "$OU" -g "$OG" -m 755 -- "$WORK/prc" "$(R "$PRC")" || rc=$?
    if [ -e "$(R "$PRC")" ] || [ -L "$(R "$PRC")" ]; then
        if cmp -s -- "$(R "$PRC")" <(blocker_text) && [ ! -L "$(R "$PRC")" ]; then BLOCKER=1; else err "$PRC exists now but is not byte for byte what this run meant to write; it is left in place"; fi
    fi
    return "$rc"
}
blocker_off() { # only when this run made it and it is still byte for byte ours
    [ "$BLOCKER" -eq 1 ] || return 0
    cmp -s -- "$(R "$PRC")" <(blocker_text) || { err "$PRC is not what this run wrote; left in place, check it by hand"; return 1; }
    drop "$(R "$PRC")" && BLOCKER=0
}
# One list of limits: the CI slice (limit_list) and the install scope below read the same values
install_props() { limit_list | awk -F'|' '$1 == "MemoryMax" || $1 == "TasksMax" || $1 == "CPUQuota" { print $1 "=" $2 }'; }
ns_pairs() { # NAME TARGET HANDLE per line: every real binary a maintainer script could call by absolute path (resolved, deduplicated)
    local sh c t k; local -A seen=()
    for sh in systemctl service invoke-rc.d busctl gdbus; do
        k=0
        for c in "$(command -v "$sh" || true)" "$(R "/usr/bin/$sh")" "$(R "/bin/$sh")" "$(R "/usr/sbin/$sh")" "$(R "/sbin/$sh")"; do
            [ -n "$c" ] || continue
            t="$(realpath -e -- "$c" 2>/dev/null)" && [ -f "$t" ] || continue
            [ -z "${seen[$t]:-}" ] || continue
            seen[$t]=1
            printf '%s %s %s.%s\n' "$sh" "$t" "$sh" "$k"; k=$((k + 1))
        done
    done
}
# Inside a private mount namespace: save a handle to each real binary (a private bind), then bind-mount the shim over it
NS_SCRIPT='set -e; w=$1; shift; while [ "$1" != -- ]; do n=$1; t=$2; h=$3; shift 3; : >"$w/real/$h"; mount --bind "$t" "$w/real/$h"; mount --bind "$w/shim/$n" "$t"; done; shift; exec "$@"'
NSPRE=() SCPRE=()
ns_prefix() { # sets NSPRE: unshare with the shim mounts, or nothing with --ack-no-namespace-shims
    local n t h; local -a pairs=()
    NSPRE=()
    [ "$NS_SHIMS" -eq 1 ] || return 0
    mkdir -p "$WORK/real"
    while read -r n t h; do pairs+=("$n" "$t" "$h"); done < <(ns_pairs)
    NSPRE=(unshare --mount --propagation private -- /bin/bash -p -c "$NS_SCRIPT" _ "$WORK" "${pairs[@]}" --)
}
scope_prefix() { # sets SCPRE: its own transient scope with the install limits (not the model unit's cgroup), or nothing with --ack-no-install-limits
    local prop; local -a props=()
    SCPRE=()
    [ "$LIM_SCOPE" -eq 1 ] || return 0
    while IFS= read -r prop; do props+=(-p "$prop"); done < <(install_props)
    SCPRE=(systemd-run --scope --quiet --collect "${props[@]}" --)
}
install_env_checks() { # before any change: the namespace and the scope must work, or the owner acknowledges running without them
    mkdir -p "$WORK/probe"
    if [ "$ACK_NS" -eq 1 ]; then
        NS_SHIMS=0; say "NOTICE: --ack-no-namespace-shims: a maintainer script that calls /bin/systemctl by its absolute path is NOT held by the shims (only the PATH shims and the detection apply)"
    else
        unshare --mount --propagation private -- /bin/bash -p -c 'set -e; : >"$1/a"; : >"$1/b"; echo ok >"$1/a"; mount --bind "$1/a" "$1/b"; [ "$(cat "$1/b")" = ok ]' _ "$WORK/probe" >/dev/null 2>&1 \
            || die "a private mount namespace with bind mounts cannot be set up here (unshare or mount failed); the shims could not cover absolute-path calls. Refusing. Pass --ack-no-namespace-shims to install without them" 3
        say "install safety: the shims are bind-mounted over the real systemctl, service and invoke-rc.d in a private mount namespace (absolute-path calls hit them too)"
    fi
    if [ "$ACK_LIM" -eq 1 ]; then
        LIM_SCOPE=0; say "NOTICE: --ack-no-install-limits: the package install runs WITHOUT a CPU, memory or tasks ceiling"
    else
        command -v systemd-run >/dev/null 2>&1 && systemd-run --scope --quiet --collect -- /bin/true >/dev/null 2>&1 \
            || die "systemd-run --scope is not available; the package install could not be given a CPU, memory and tasks ceiling. Refusing. Pass --ack-no-install-limits to install without one" 3
        say "install safety: apt and dpkg run in their own transient scope with $(install_props | tr '\n' ' ')(the same values as the CI slice, not the model unit's cgroup)"
    fi
}
apt_safe() {
    local iso="$WORK/apt-isolated.conf" eff left sh r t
    if [ ! -f "$iso" ]; then
        # PATH shims for systemctl, service and invoke-rc.d: a maintainer script that finds them by PATH cannot stop or restart anything
        mkdir -p "$WORK/shim"
        aipat="-*"
        for r in "${AI_UNITS[@]}"; do aipat+="|${r%.service}|${r%.service}.service"; done
        for sh in systemctl service invoke-rc.d busctl gdbus; do
            r="$(command -v "$sh" || true)"
            [ -n "$r" ] || case "$sh" in busctl | gdbus) continue ;; esac # no such tool: nothing to cover
            if [ -z "$r" ]; then t="exit 0"; elif [ "$NS_SHIMS" -eq 1 ]; then t="exec $WORK/real/$sh.0 \"\$@\""; else t="exec $r \"\$@\""; fi
            case "$sh" in
            systemctl) rule='case "$1" in status|show|cat|is-active|is-enabled|is-failed|list-units|list-unit-files|list-dependencies|daemon-reload) ok=1 ;; enable|disable) ok=1; f=1; for a in "$@"; do if [ $f = 1 ]; then f=0; continue; fi; case "$a" in '"$aipat"') ok=0 ;; esac; done ;; esac
preset() { [ "$1" = --root=/ ] && shift; [ "$1" = --system ] && shift; [ "$1" = --preset-mode=enable-only ] && [ "$2" = preset ] && [ $# -ge 3 ] || return 1; shift 2; for u in "$@"; do case "$u" in '"$aipat"') return 1 ;; esac; done; return 0; }
[ "$ok" = 1 ] || { preset "$@" && ok=1; }' ;;
            busctl) rule='case "$1" in list|status|tree|introspect|get-property|help|--version|--help) ok=1 ;; esac' ;;
            gdbus) rule='case "$1" in introspect|help|--version|--help) ok=1 ;; esac' ;;
            service) rule='{ [ $# -eq 2 ] && [ "$2" = status ]; } || { [ $# -eq 1 ] && [ "$1" = --status-all ]; } && ok=1' ;;
            *) rule='{ [ "$1" = --query ]; } || { [ $# -eq 2 ] && [ "$2" = status ]; } && ok=1' ;;
            esac
            printf '#!/bin/sh\n# apply-server.sh package-install shim: an ALLOW list, every other verb or flag form is refused and logged\nok=0\n%s\n[ "$ok" = 1 ] || { echo "$0 $*" >>"%s/shim.log"; echo "refused by apply-server.sh: $0 $*" >&2; exit 1; }\n%s\n' "$rule" "$WORK" "$t" >"$WORK/shim/$sh"
            chmod 755 "$WORK/shim/$sh"
        done
        apt_iso_text >"$iso"
        eff="$(APT_CONFIG="$iso" apt-config dump)" || die "apt-config dump failed under the isolated configuration" 3
        left="$({ grep -E '(Pre-Invoke|Post-Invoke|Pre-Install-Pkgs)' <<<"$eff" || true; } | { grep -Ev '^[^ ]+ "";$' || true; })"
        [ -z "$left" ] || die "the isolated apt configuration still carries a hook; refusing" 3
    fi
    ns_prefix; scope_prefix
    "${SCPRE[@]+"${SCPRE[@]}"}" "${NSPRE[@]+"${NSPRE[@]}"}" env "PATH=$WORK/shim:$PATH" "APT_CONFIG=$iso" apt-get "$@"
}
hook_checks() { # host apt and dpkg hooks that could touch services: refused unless --ack-apt-service-hooks
    local dump key line f n g
    local -a files=() hits=()
    dump="$(env -u APT_CONFIG apt-config dump)" || die "apt-config dump failed; cannot inspect the host apt hooks" 3
    while IFS= read -r line; do
        key="${line%% *}"
        if [[ $key =~ (^|::)(Pre-Invoke|Pre-Invoke-Success|Post-Invoke|Post-Invoke-Success|Pre-Install-Pkgs)(::|$) && $line =~ (systemctl|service|restart|stop) ]]; then
            [ "$ACK_APT" -eq 1 ] || die "a host apt hook ($key) mentions a service action; refusing. This run uses an isolated apt configuration, but pass --ack-apt-service-hooks only after the owner read that hook" 3
            say "NOTICE: host apt hook $key is left out of this run by the isolated apt configuration"
        fi
    done <<<"$dump"
    files+=("$(R /etc/dpkg/dpkg.cfg)" "$(R /root/.dpkg.cfg)")
    while IFS= read -r g; do [ -z "$g" ] || files+=("$g"); done < <(compgen -G "$(R /etc/dpkg/dpkg.cfg.d)/*" || true)
    for f in "${files[@]}"; do
        [ -e "$f" ] || [ -L "$f" ] || continue
        [ -f "$f" ] && [ -r "$f" ] || die "cannot read ${f#"${ROOT%/}"} as a file; the dpkg hooks cannot be inspected" 3
        n=0
        while IFS= read -r line || [ -n "$line" ]; do
            n=$((n + 1))
            if [[ $line =~ ^[[:space:]]*(--)?(pre|post)-invoke([=[:space:]]|$) ]]; then hits+=("${f#"${ROOT%/}"}:$n"); fi
        done <"$f"
    done
    [ "${#hits[@]}" -eq 0 ] && return 0
    [ "$ACK_APT" -eq 1 ] || die "a dpkg pre-invoke or post-invoke hook is set (${hits[*]}); dpkg cannot be isolated from its configuration, so it would run during the install. Refusing. Pass --ack-apt-service-hooks only after the owner read those lines" 3
    say "NOTICE: dpkg hook(s) ${hits[*]} will run during the install (--ack-apt-service-hooks)"
}
ai_sig() { # the model server's identity: main pid, restart count and start time of each --ai-unit; unreadable is fatal
    local u s
    for u in "${AI_UNITS[@]}"; do
        s="$(systemctl show -p MainPID -p NRestarts -p ActiveEnterTimestampMonotonic "$u")" || die "cannot read the state of $u; refusing" 3
        printf '%s %s\n' "$u" "$(tr '\n' ' ' <<<"$s")"
    done
}

# ---- run state, the failure report ----------------------------------------------------------------------------
APPLY_STARTED=0 CREATED=()
created() { CREATED+=("$1"); }
report() { # what exists NOW, read from the host; this script rolls back and removes nothing, so only that is claimed
    local id c n=0
    say ""
    say "==== STOPPED. This script rolled back and removed nothing. This run created, or began to create, the components below; their state was read from the host just now:"
    for id in "${REMOVE_ORDER[@]}"; do
        for c in "${CREATED[@]+"${CREATED[@]}"}"; do
            [ "$c" = "$id" ] || continue
            n=$((n + 1))
            state_of "$id" || COMP=unreadable
            if [ "$COMP" = absent ]; then say "  $id: nothing of it exists now (the attempt left nothing behind); nothing to remove"; continue; fi
            say "  $id: exists now (state: $COMP$WHY), runbook row $(row "$id") in safehouse/docs/ai-server-apply.md. Remove it with:"
            removal_cmds "$id" | sed 's/^/      /'
            [ "$id" != packages ] || [ -e "$(R "$PKGDONE")" ] || [ ! -e "$(R "$PKGREC")" ] || say "      (the record has no .done marker: it is a candidate list, not proof; the command above removes nothing until the runbook check R9 is done)"
        done
    done
    if [ "$BLOCKER_TOUCHED" -eq 1 ] && { [ -e "$(R "$PRC")" ] || [ -L "$(R "$PRC")" ]; }; then
        n=$((n + 1)); say "  service-start blocker: $PRC exists now (made by this run; read it, then remove it: sudo rm -f -- $PRC; the check and the removal belong to the packages row R9 in safehouse/docs/ai-server-apply.md)"
    fi
    [ "$n" -gt 0 ] || say "  (nothing: the failure came before the first change)"
    [ ! -s "$WORK/shim.log" ] || say "Service actions the install shims refused: $(tr '\n' ';' <"$WORK/shim.log")"
    say "Check what is on the host: $INVOKE --args-file FILE --status"
}
on_exit() {
    local rc=$?
    trap - EXIT
    blocker_off || true # this run's own policy-rc.d, if it made one
    if [ "$rc" -ne 0 ] && [ "$APPLY_STARTED" -eq 1 ]; then
        report
        [ "$rc" -eq 130 ] || [ "$rc" -eq 143 ] || rc=1 # a failed command inside the apply is exit 1, whatever its own status
    fi
    [ -z "$WORK" ] || drop "$WORK" || err "could not remove the work directory $WORK"
    exit "$rc"
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

[ "$MODE" = status ] || [ "$(id -u)" -eq 0 ] || die "run this as root: $INVOKE ..." 3
validate
[ "$MODE" = status ] || WORK="$(mktemp -d "$(R /run)/ra-apply-server.XXXXXX")" # --status writes nothing anywhere
check_key
gen_expected
mapfile -t HOSTS < <(host_addrs)

# ---- --status: read-only ---------------------------------------------------------------------------------------
if [ "$MODE" = status ]; then
    bad=0
    for id in "${CREATE_ORDER[@]}"; do
        state_of "$id"
        case "$COMP" in match) say "$id: present, matches the expected value" ;; absent) say "$id: ABSENT"; bad=1 ;; differs) say "$id: present, DIFFERS from the expected value:$WHY"; bad=1 ;; *) say "$id: UNREADABLE:$WHY"; bad=1 ;; esac
    done
    if [ -e "$(R "$PKGREC")" ]; then say "packages recorded by this tool (record $PKGREC; $([ -e "$(R "$PKGDONE")" ] && echo "done marker present: installed by a finished run" || echo "NO done marker: a candidate list, not proof")): $(tr '\n' ' ' <"$(R "$PKGREC")" || echo UNREADABLE)"; fi
    [ "$bad" -eq 0 ] && say "status: every component is present and matches" || say "status: NOT OK (see the lines above)"
    exit "$bad"
fi

# ---- preflight (read only) --------------------------------------------------------------------------------------
say "== preflight (read only)"
command -v nft >/dev/null 2>&1 || die "nftables must already be installed (this script does not install it: its default ruleset could replace the host firewall)" 3
for t in apt-get apt-config dpkg-query systemctl sshd ssh-keygen nft ip python3 runuser flock getent adduser loginctl numfmt timeout cmp install stat mktemp; do
    command -v "$t" >/dev/null 2>&1 || die "required command missing: $t" 3
done
[ "$(uname -n)" = "${OPT[expect-host]}" ] || die "this machine is not the expected host (--expect-host); refusing before any change" 3
grep -Eqs '^(ID|ID_LIKE)=.*(debian|ubuntu)' "$(R /etc/os-release)" || die "a Debian or Ubuntu host is required (apt)" 3
cg2_ok || die "cgroup v2 is required (the limits and rootless podman rely on it)" 3
for t in /etc/systemd/system /etc/ssh /etc/ssh/sshd_config.d /usr/local/lib /srv /etc /var/lib /run; do
    [ -d "$(R "$t")" ] && [ ! -L "$(R "$t")" ] || die "expected directory $t is missing or a symlink; refusing" 3
    [ "$t" = /run ] || trust_chain "$(R "$t")" || die "$t, or a directory above it, is not root-owned, or group or others can write it (a runner could swap what is installed there); refusing" 3
done
for t in ra-runner-entrypoint ra-archive-extract server/07-egress-filter-server.sh; do
    [ -f "$SRCDIR/$t" ] && [ ! -L "$SRCDIR/$t" ] || die "missing or symlinked source file: $t" 3
    m="$(stat -c '%u %a' -- "$SRCDIR/$t")" && [ "${m% *}" = "$OU" ] && [ $((8#${m#* } & 8#022)) -eq 0 ] && trust_chain "$(dirname -- "$SRCDIR/$t")" ||
        die "the source tree ($t, or a directory above it) is not root-owned, or group or others can write it: what this run installs could be swapped; refusing" 3
done
for t in "${AI_UNITS[@]}"; do
    [ "$(systemctl show -p ActiveState --value "$t")" = active ] && [ "$(systemctl show -p SubState --value "$t")" = running ] &&
        [[ "$(systemctl show -p MainPID --value "$t")" =~ ^[1-9][0-9]*$ ]] || die "AI unit $t is not a running service with a main process; pass the real running unit with --ai-unit" 3
done
say "model server unit(s) running: ${AI_UNITS[*]} (never touched by this script)"
[ "${#HOSTS[@]}" -ge 1 ] || die "no global address found; pass --host-addr" 3
egress_env 64999 # a stand-in uid: the egress script validates every value (resolver, addresses, ports) in its dry run, before anything is changed
env "${EGENV[@]}" bash "$SRCDIR/server/07-egress-filter-server.sh" >"$WORK/eg.dry" 2>&1 || die "the egress script rejects these values; nothing was changed: $(head -c 300 "$WORK/eg.dry")" 3
sshd -t || die "sshd -t fails before any change; fix that first" 3
SSHD_ALL="$(sshd -T -C "user=$NAME,host=x,addr=${OPT[from]%%/*}")" || die "sshd -T failed" 3
grep -Eqi '^(allowusers|allowgroups|denyusers|denygroups) ' <<<"$SSHD_ALL" && die "sshd restricts users or groups (AllowUsers, AllowGroups, DenyUsers, DenyGroups); decide by hand" 3
grep -Eqi '^pubkeyauthentication yes$' <<<"$SSHD_ALL" || die "sshd does not allow public key login as it is; fix sshd first" 3
state_of sshd-dropin
[ "$COMP" != match ] || DROPIN_OWN=1
ssh_scan /etc/ssh/sshd_config 0
[ "${#MATCH_FATAL[@]}" -eq 0 ] || die "an sshd Match block names $NAME: $(printf '%s; ' "${MATCH_FATAL[@]}")Remove or fix it by hand." 3
if [ "${#MATCH_BAD[@]}" -gt 0 ]; then
    [ "$ACK" -eq 1 ] || die "sshd has Match blocks or Includes this script cannot resolve: $(printf '%s; ' "${MATCH_BAD[@]}")A Match can override the drop-in, so the readback cannot prove the login. Pass --ack-manual-connector-test to go on and prove it by the manual connector test." 3
    say "NOTICE: manual connector test is the only proof for: ${MATCH_BAD[*]}"
fi
if [ "$DROPIN_OWN" -eq 0 ]; then # the drop-in is checked as sshd would read it (appended to the real config) before any file is written
    cp -- "$(R /etc/ssh/sshd_config)" "$WORK/sshd_config"
    printf '%s\n' "$X_DROPIN" >>"$WORK/sshd_config"
    sshd -t -f "$WORK/sshd_config" || die "sshd rejects the drop-in this script would write; nothing was changed" 3
fi
bad=""
for id in "${CREATE_ORDER[@]}"; do
    state_of "$id"
    say "  $id: $COMP${WHY:+ ($WHY )}"
    case "$COMP" in differs | unreadable) bad="$bad $id" ;; esac
done
[ -z "$bad" ] || die "refusing: these exist in a state this script would not create, or cannot be read:$bad. It never adopts or modifies them. Remove them with the runbook (--removal ID) or fix the cause, then run again." 3
apt_plan() { # EXITCODE: fresh installs only; an apt plan that removes or upgrades anything is refused
    local sim
    sim="$(apt_safe -s install -- "${PKG_MISSING[@]}" 2>&1)" || die "apt simulation failed: $(head -c 300 <<<"$sim")" "$1"
    grep -Eq '^(Remv|Purg) ' <<<"$sim" && die "apt would REMOVE packages; refusing" "$1"
    grep -Eq '^Inst [^ ]+ \[' <<<"$sim" && die "apt would UPGRADE installed packages; refusing (fresh installs only)" "$1"
    PLAN_NEW="$(grep -E '^Inst ' <<<"$sim" | awk '{print $2}')"
    PLAN_LINES="$(grep -E '^(Inst|Remv|Purg|Conf) ' <<<"$sim" | LC_ALL=C sort)"
    PLAN_SHA="$(sha256sum <<<"$PLAN_LINES")" && PLAN_SHA="${PLAN_SHA%% *}"
    say "apt would install: $(tr '\n' ' ' <<<"$PLAN_NEW")"
}
verify_debs() { # download the planned packages under the isolated configuration, hash every file, compare with the acknowledged list (exit 3, nothing installed)
    local f n lines h out cnt=0
    ARCHDIR="$WORK/archives"
    mkdir -m 0755 -- "$ARCHDIR" || die "cannot create $ARCHDIR" 3
    out="$(apt_safe install -y --download-only -o "Dir::Cache::archives=$ARCHDIR" -- "${PKG_MISSING[@]}" 2>&1)" || die "apt could not download the planned packages: $(head -c 300 <<<"$out")" 3
    lines=""
    while IFS= read -r -d '' f; do
        n="${f##*/}"
        [ -f "$f" ] && [ ! -L "$f" ] && [[ $n =~ ^[A-Za-z0-9+._%~-]+\.deb$ ]] || die "the download directory holds something that is not a plain .deb file: $n" 3
        h="$(sha256sum -- "$f")" && h="${h%% *}"
        chmod 0444 -- "$f"
        lines+="$n $h"$'\n'
        cnt=$((cnt + 1))
    done < <(find "$ARCHDIR" -mindepth 1 -maxdepth 1 ! -name partial ! -name lock -print0)
    lines="$(LC_ALL=C sort <<<"${lines%$'\n'}")"
    h="$(sha256sum <<<"$lines")" && h="${h%% *}"
    [ "$cnt" -eq "$(wc -l <<<"$PLAN_NEW")" ] || die "the download holds $cnt files for $(wc -l <<<"$PLAN_NEW") planned packages (a missing or extra .deb); refusing, nothing was installed" 3
    [ "$h" = "$ACK_DEB" ] || die "the downloaded .deb files are not the ones you inspected (digest list sha256 $h, you acknowledged $ACK_DEB): the repository changed or the file is not the one inspected. Nothing was installed. Inspect again" 3
    say "downloaded .deb files match the acknowledged digest list ($h); the install uses exactly these files"
}
state_of packages
if [ "${#PKG_MISSING[@]}" -gt 0 ]; then
    [ ! -e "$(R "$PRC")" ] && [ ! -L "$(R "$PRC")" ] || die "$PRC exists; this run places its own service-start blocker there and will not touch another one. Refusing" 3
    blocker_dir_ok || die "$(R /usr/sbin) (where this run places its service-start blocker) is not a root-owned directory that others cannot write, or cannot be resolved; refusing" 3
    install_env_checks
    hook_checks
    apt_plan 3
    say "apt plan (apt-get -s install, as sorted lines):"; sed 's/^/    /' <<<"$PLAN_LINES"
    say "plan sha256: $PLAN_SHA"
    say "read that plan (and the packages' maintainer scripts: see the doc), then apply with: --ack-package-plan $PLAN_SHA --ack-deb-digests DIGEST"
    say "DIGEST is the sha256 of the downloaded .deb files that inspect-packages.sh prints after it downloaded this exact plan; read its report first (see the doc)"
    [ "$APPLY" -eq 0 ] || [ "$ACK_PLAN" = "$PLAN_SHA" ] || die "apply installs packages: pass --ack-package-plan $PLAN_SHA (the sha256 of the plan above, which the owner reviewed); it does not match" 3
    [ "$APPLY" -eq 0 ] || [ -n "$ACK_DEB" ] || die "apply installs packages: pass --ack-deb-digests DIGEST (the digest-list sha256 that inspect-packages.sh printed for the .deb files it downloaded; the dry run does not make one)" 3
    [ "$APPLY" -eq 0 ] || verify_debs
fi
v6="$(ip -6 -o address show scope global)" || die "cannot read the host IPv6 addresses (ip -6 failed)" 3
[ -z "$v6" ] || [ "$ALLOW_V6" -eq 1 ] || die "a global IPv6 address is configured; the egress filter does not fully cover IPv6 (see the doc). Pass --allow-global-ipv6 to accept that" 3
say ""
say "== plan: packages ${PKG_MISSING[*]:-(none missing)}; account $NAME; linger; tools and config; $BASE; sshd key and drop-in; CI limits (CPU ${OPT[ci-cpu-quota]}, memory ${OPT[ci-memory-max]}; the model server keeps ${OPT[ai-memory-reserve]} and ${OPT[ai-cpu-reserve]});"
[ "$ALLOW_V6" -eq 0 ] || say "   --allow-global-ipv6: a global IPv6 address is accepted (the filter's IPv6 coverage is limited; see the doc)"
say "   egress filter for the runner uid; then the sshd drop-in LAST; live end-to-end check. The model server and its unit are not touched. A component that already matches is skipped."
say "   The ONE action on a running service: 'systemctl reload ssh' (sshd -t first), as the last change, after the egress filter is verified. While packages install, a policy-rc.d made and removed by this run denies service starts."
[ "${#PKG_MISSING[@]}" -eq 0 ] || say "   RESIDUAL LIMIT: package maintainer scripts run as root with access to the system bus (busctl and gdbus are shimmed, a script can still speak D-Bus itself). The only complete control is the plan you acknowledge (--ack-package-plan) plus reading the planned packages' scripts (the exact command is in the doc, 'Residual limit'); a package outside the podman, uidmap and passt closure must be reviewed by hand"
[ "${#PKG_MISSING[@]}" -eq 0 ] || say "   package install safety: the shims go over the real systemctl, service and invoke-rc.d in a private mount namespace, and apt and dpkg run in a transient scope with the CI limits; if either cannot be set up the apply refuses unless --ack-no-namespace-shims or --ack-no-install-limits is given (command line only)"
if [ "$APPLY" -ne 1 ]; then
    say "Dry run: nothing was changed. Re-run the same command with --apply to install."
    exit 0
fi
{ [ -t 0 ] && [ -t 1 ]; } || die "apply mode needs a terminal for the confirmation (use ssh -t if remote)" 3
printf '\nType the word proceed to install (anything else stops, nothing changed): '
read -r ans || ans=""
[ "$ans" = proceed ] || die "not confirmed; nothing was changed" 4
exec 9>"$(R /run)/ra-apply-server.lock"
flock -n 9 || die "another apply is running (lock held); nothing was changed" 3

# ================================================ APPLY ===========================================================
APPLY_STARTED=1
AI_BEFORE="$(ai_sig)"
need() { # ID: set COMP; true when this step must create it, false when it already matches (refuses anything else)
    state_of "$1"
    case "$COMP" in absent) return 0 ;; match) say "  $1: already present and matches (not created by this run)"; return 1 ;; *) die "$1 is in a state this script would not create ($COMP:$WHY); stopping" 1 ;; esac
}
inst() { install -o "$OU" -g "$OG" -m "$1" -- "$2" "$(R "$3")"; }
instv() { printf '%s\n' "${!2}" >"$WORK/inst.tmp" && inst "$1" "$WORK/inst.tmp" "$3"; } # MODE VAR DEST: write an expected variable out
instd() { install -d -o "${2:-$OU}" -g "${3:-$OG}" -m "$1" -- "$(R "$4")"; }
for id in "${CREATE_ORDER[@]}"; do
    say ""
    say "== $id"
    need "$id" || continue
    created "$id" # recorded before the attempt, so a half-made component is listed too
    case "$id" in
    packages)
        blocker_on || die "cannot place the service-start blocker $PRC" 1
        apt_safe update
        apt_plan 1 # again, now that the package lists are fresh
        [ "$PLAN_SHA" = "$ACK_PLAN" ] || die "the plan changed after the package-list refresh (sha256 $PLAN_SHA, reviewed $ACK_PLAN); nothing was installed. Run the dry run again" 1
        instd 700 "$OU" "$OG" "$PKGDIR"
        printf '%s\n' "$PLAN_NEW" >"$WORK/rec" # the exact list apt will install, written once BEFORE the install; the runbook reads it, this script never acts on it
        inst 600 "$WORK/rec" "$PKGREC"
        apt_safe install -y --no-download -o "Dir::Cache::archives=$ARCHDIR" -- "${PKG_MISSING[@]}" # only the verified, cached files; apt downloads nothing
        blocker_off || die "could not remove the service-start blocker" 1
        [ ! -s "$WORK/shim.log" ] || die "a maintainer script tried a service action the shims refuse: $(tr '\n' ';' <"$WORK/shim.log")" 1
        [ "$(ai_sig)" = "$AI_BEFORE" ] || die "the model server's state changed during the package install; stopping" 1
        inst 600 "$WORK/rec" "$PKGDONE" ;; # the install finished and the post-checks passed: only now are the recorded names marked done
    account)
        adduser --disabled-password --shell "$NSHELL" --gecos "$GECOS" -- "$NAME" ;;
    linger)
        loginctl enable-linger "$NAME"
        for _ in $(seq 1 30); do [ -d "$(R "/run/user/$RUID")" ] && break; sleep 1; done
        [ -d "$(R "/run/user/$RUID")" ] || die "no /run/user/$RUID after enabling linger (the user manager did not start)" 1 ;;
    tools)
        instd 755 "$OU" "$OG" "$LIBDIR"
        inst 755 "$SRCDIR/ra-runner-entrypoint" "$LIBDIR/ra-runner-entrypoint"
        inst 755 "$SRCDIR/ra-archive-extract" "$LIBDIR/ra-archive-extract"
        instv 755 X_GATE "$GATE"
        instv 644 X_CONF "$CONFFILE"
        instd 755 "$OU" "$OG" "$ADMDIR"
        instv 444 X_ADMDEF "$ADMDIR/admission.defaults"
        instv 644 X_ADM "$ADMDIR/admission.conf" ;;
    base)
        instd 700 "$RUID" "$RGID" "$BASE"
        for d in jobs cache locks staging; do instd 700 "$RUID" "$RGID" "$BASE/$d"; done ;;
    sshd-key)
        instd 755 "$OU" "$OG" "$AKDIR"
        instv 644 X_KEY "$AKFILE" ;;
    sshd-dropin)
        instv 644 X_DROPIN "$DROPIN"
        sshd -t || die "sshd -t rejected the configuration with the new drop-in. sshd keeps running with its old configuration, but it will not restart cleanly until the drop-in is removed (runbook row $(row sshd-dropin))" 1
        systemctl reload ssh
        eff="$(sshd -T -C "user=$NAME,host=x,addr=${OPT[from]%%/*}")" || die "sshd -T failed after the reload" 1
        grep -Eqi "^forcecommand $GATE\$" <<<"$eff" && grep -Eqi "^authorizedkeysfile $AKFILE\$" <<<"$eff" && grep -Eqi '^passwordauthentication no$' <<<"$eff" ||
            die "sshd does not report the expected ForceCommand, AuthorizedKeysFile and PasswordAuthentication for the runner" 1
        say "  sshd -T for a SYNTHETIC source reports the forced command and no password login (a real connector login is NOT proven here)" ;;
    limits)
        instd 755 "$OU" "$OG" "$UNITDIR/user-$RUID.slice.d"
        instv 644 X_SLICE "$UNITDIR/user-$RUID.slice.d/50-ra-ci.conf"
        systemctl daemon-reload ;;
    egress)
        egress_env
        env "${EGENV[@]}" bash "$SRCDIR/server/07-egress-filter-server.sh" --apply ;;
    esac
    state_of "$id"
    [ "$COMP" = match ] || die "$id does not match the expected value after the step (${COMP}:$WHY)" 1
done

# ---- live end-to-end check of the real path ---------------------------------------------------------------------
say ""
say "== live end-to-end check"
ids
state_of limits
[ "$COMP" = match ] || die "the CI limits no longer match the file and the live slice (${COMP}:$WHY)" 1
say "  user-$RUID.slice reports every configured limit (CPUWeight, MemoryHigh, MemoryMax, TasksMax, CPUQuota)"
as_runner() { (cd / && runuser -u "$NAME" -- env -i HOME="$HOMEDIR" PATH="$PATH" XDG_RUNTIME_DIR="/run/user/$RUID" "$@"); }
OUT="$(as_runner env SSH_ORIGINAL_COMMAND=ping timeout 60 "$(R "$GATE")")" || die "the entrypoint ping through the login gate failed" 1
say "  entrypoint ping as $NAME: $(tr '\n' ' ' <<<"$OUT")"
grep -q '^ra-runner ok$' <<<"$OUT" || die "the entrypoint ping did not report ok" 1
PROBE='import socket, sys
try:
    socket.create_connection((sys.argv[1], int(sys.argv[2])), 5).close()
    print("CONNECTED")
except OSError as e:
    print("BLOCKED", type(e).__name__)
'
PROBE_ADDRS=("${HOSTS[@]}") # seam:probes
LTTL=600 # seam:ttl
PROBES=0 n=0
# Per own address: a listener that lives until the probes on it are done (stop file) or LTTL seconds. Root connects first (control), the
# runner probes, root connects again: the runner result counts only if the listener was alive and reachable before AND after, so a
# refusal from an expired listener can never pass as "blocked". An address that vanished before bind is skipped (zero probes fails below).
for a in "${PROBE_ADDRS[@]+"${PROBE_ADDRS[@]}"}"; do
    n=$((n + 1))
    : >"$WORK/port"
    python3 -I -c 'import os, socket, sys, time
a, stop, ttl = sys.argv[1], sys.argv[2], int(sys.argv[3])
s = socket.socket(socket.AF_INET6 if ":" in a else socket.AF_INET)
try:
    s.bind((a, 0))
except OSError as e:
    print("ERR", e.errno, flush=True)
    sys.exit(0)
s.listen(16)
s.settimeout(1)
print(s.getsockname()[1], flush=True)
end = time.time() + ttl
while time.time() < end and not os.path.exists(stop):
    try:
        s.accept()[0].close()
    except OSError:
        pass' "$a" "$WORK/stop.$n" "$LTTL" >"$WORK/port" &
    LISTENER=$!
    for _ in $(seq 1 50); do [ -s "$WORK/port" ] && break; sleep 0.1; done
    LPORT="$(head -n 1 "$WORK/port")"
    if [ "$LPORT" = "ERR 99" ]; then wait "$LISTENER" || true; say "  address $a is no longer on this host; not probed"; continue; fi
    [[ $LPORT =~ ^[0-9]{1,5}$ ]] || die "the control listener on $a did not start ($LPORT)" 1
    [ "$(python3 -I -c "$PROBE" "$a" "$LPORT")" = CONNECTED ] || die "control failed: root cannot reach the test listener on $a, so the probe proves nothing" 1
    out="$(as_runner timeout 30 python3 -I -c "$PROBE" "$a" "$LPORT")" || die "the egress probe as $NAME failed to run" 1
    after="$(python3 -I -c "$PROBE" "$a" "$LPORT")"
    : >"$WORK/stop.$n"
    wait "$LISTENER" || true
    [[ $out != CONNECTED* ]] || die "EGRESS NOT BLOCKED: the runner account reached the host's own address $a" 1
    [ "$after" = CONNECTED ] || die "UNKNOWN: the control listener on $a was not reachable after the runner probe ($out), so that result proves nothing; this check is inconclusive, not a pass" 1
    [[ $out == BLOCKED* ]] || die "the egress probe on $a gave an unexpected result: $out" 1
    say "  egress probe to own address $a:$LPORT: control=CONNECTED before and after, as $NAME -> $out"
    PROBES=$((PROBES + 1))
done
[ "$PROBES" -ge 1 ] || die "no egress probe ran; the filter is not proven, so this is not a pass" 1
[ "$(ai_sig)" = "$AI_BEFORE" ] || die "the model server's state changed during this run" 1
say "  the model server unit(s) were not restarted"
APPLY_STARTED=0
say ""
say "Installed and verified on the host. STILL OPEN: the image build and the real connector login. From the connector machine, with the runner key:"
say "  ssh -i /path/to/runner_key -o IdentitiesOnly=yes $NAME@SERVER_ALIAS ping     (expect: ra-runner ok)"
say "To remove everything: safehouse/docs/ai-server-apply.md (removal runbook). Check the state any time with --status."
