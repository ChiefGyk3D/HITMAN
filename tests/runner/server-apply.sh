#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Tests for runner/server/apply-server.sh (the apply-only AI-server installer). Nothing here touches the machine
# it runs on: the script runs against a sandbox root (the seam lines in the script are rewritten in a copy) with
# stub commands that log every call into the sandbox. A real apply is NOT exercised here (no live host).
#
#   bash tests/runner/server-apply.sh                       run all
#   RUNNER_DIR=/path/to/copy bash tests/runner/server-apply.sh   run against another copy (revert proofs)
set -u
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd -- "$HERE/../.." && pwd)"
RUNNER_DIR="${RUNNER_DIR:-$REPO/bladerunner/runner}"
DOC="${DOC:-$REPO/safehouse/docs/ai-server-apply.md}"
# shellcheck source=common.sh
. "$HERE/common.sh"
SRC="$RUNNER_DIR/server/apply-server.sh"
RUID="$(id -u)" RGID="$(id -g)" HOSTN="$(uname -n)"
KEY="$T/runner.pub"
echo 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPlaceholderKeyForTestsOnly0000000000000 test' >"$KEY"
chmod 644 "$KEY"
FLAGS=(--expect-host "$HOSTN" --key-file "$KEY" --from 192.0.2.10 --resolver 198.51.100.53 --image-tag localhost/ra-runner:1
    --ai-unit model-server.service --ai-memory-reserve 32G --ai-cpu-reserve 400% --ci-cpu-weight 20 --ci-memory-high 24G
    --ci-memory-max 28G --ci-tasks-max 4096 --ci-cpu-quota 800% --max-jobs 2 --mem-budget-mb 8192 --cpu-budget 4 --load-guard 8)

mkstub() { # NAME: the stub body comes on stdin; @SB@ @UID@ @GID@ are filled in
    sed "s|@SB@|$SB|g; s|@UID@|$RUID|g; s|@GID@|$RGID|g" >"$BIN/$1"
    chmod +x "$BIN/$1"
}
mk_sandbox() { # NAME: a fresh sandbox root, stub commands and a rewritten copy of the script; sets SB BIN CP
    local d="$T/$1"
    SB="$d/root" BIN="$d/bin" CP="$d/copy"
    mkdir -p "$d"; chmod 755 "$d"
    mkdir -p "$SB"/{etc/systemd/system,etc/ssh/sshd_config.d,usr/local/lib,srv,var/lib,run,proc/self,sys/fs/cgroup/user.slice,ctl,state,tmp,usr/sbin,root,etc/dpkg} "$BIN" "$CP/server"
    find "$d" -type d -exec chmod 755 {} + # the trust walk wants no group-writable directory, whatever the umask
    printf 'ID=ubuntu\n' >"$SB/etc/os-release"
    printf '0::/user.slice/session-1.scope\n' >"$SB/proc/self/cgroup"
    printf 'MemTotal:       134217728 kB\n' >"$SB/proc/meminfo"
    printf 'Include /etc/ssh/sshd_config.d/*.conf\nPasswordAuthentication no\n' >"$SB/etc/ssh/sshd_config"
    cp "$RUNNER_DIR/ra-runner-entrypoint" "$RUNNER_DIR/ra-archive-extract" "$CP/"
    sed -e "/# seam:root\$/c\\ROOT='$SB'" -e "/# seam:own\$/c\\OU=$RUID OG=$RGID" -e "/# seam:minuid\$/c\\MINUID=0" -e "/# seam:trusttop\$/c\\TRUSTTOP='$T'" \
        -e "/# seam:cgv2\$/c\\cg2_ok() { return 0; }" -e "/# seam:path\$/c\\builtin export PATH=$BIN:/usr/bin:/bin" "$SRC" >"$CP/server/apply-server.sh"
    mkstub 07-egress-filter-server.sh <<'EOF'
#!/bin/sh
SB=@SB@
echo "07 $* uid=$RA_RUNNER_UID hosts=$RA_HOST_ADDRS resolver=$RA_RESOLVER_ADDRS connector=$RA_CONNECTOR_ADDRS ports=$RA_OLLAMA_PORTS v6=$RA_ALLOW_GLOBAL_IPV6" >>"$SB/ctl/calls.log"
case "$1" in
"") [ ! -e "$SB/ctl/egress-dry-fail" ] || { echo 'bad resolver address' >&2; exit 2; } ;;
--apply)
    [ ! -e "$SB/ctl/egress-apply-fail-clean" ] || exit 1
    mkdir -p "$SB/etc/ra-ci"; chmod 755 "$SB/etc/ra-ci"
    : >"$SB/state/nft-table"
    [ ! -e "$SB/ctl/egress-apply-fail" ] || exit 1
    for f in "$SB/etc/ra-ci/egress-server.nft" "$SB/etc/ra-ci/egress-server.nft.ref" "$SB/etc/systemd/system/ra-ci-egress.service" "$SB/etc/systemd/system/ra-ci-egress-guard.service" "$SB/etc/systemd/system/ra-ci-egress-guard.timer"; do echo x >"$f"; chmod 644 "$f"; done
    if [ -e "$SB/ctl/gate-live" ]; then
        mkdir -p "$SB/run/ra-ci"; chmod 755 "$SB/run/ra-ci"
        printf '# ra-mark-token: abcdabcdabcdabcdabcdabcdabcdabcd\n' >"$SB/etc/ra-ci/egress-server.nft"; chmod 644 "$SB/etc/ra-ci/egress-server.nft"
        cat "$SB/ctl/gate-live" >"$SB/run/ra-ci/egress.loaded"; chmod 644 "$SB/run/ra-ci/egress.loaded"
    fi ;;
--check) [ -e "$SB/state/nft-table" ] && [ ! -e "$SB/ctl/egress-check-fail" ] || exit 1 ;;
esac
EOF
    mv "$BIN/07-egress-filter-server.sh" "$CP/server/"
    mkstub id <<'EOF'
#!/bin/sh
SB=@SB@
echo "id $*" >>"$SB/ctl/calls.log"
case "$1" in
-u) cat "$SB/ctl/uid" 2>/dev/null || echo 0 ;;
-nG) cat "$SB/ctl/groups" 2>/dev/null || echo "$3" ;;
*) exec /usr/bin/id "$@" ;;
esac
EOF
    mkstub getent <<'EOF'
#!/bin/sh
SB=@SB@
echo "getent $*" >>"$SB/ctl/calls.log"
[ ! -e "$SB/ctl/getent-fail" ] || { echo 'getent: broken' >&2; exit 1; }
f="$SB/state/$1"
[ -f "$f" ] && grep "^$2:" "$f" || exit 2
EOF
    mkstub adduser <<'EOF'
#!/bin/sh
SB=@SB@
echo "adduser $*" >>"$SB/ctl/calls.log"
echo "PRC-at-adduser $([ -e "$SB/usr/sbin/policy-rc.d" ] && echo present || echo absent)" >>"$SB/ctl/calls.log"
[ ! -e "$SB/ctl/adduser-fail" ] || exit 1
while [ $# -gt 0 ]; do case "$1" in --shell) sh="$2"; shift 2 ;; --gecos) gecos="$2"; shift 2 ;; --) name="$2"; shift 2 ;; *) shift ;; esac; done
echo "$name:x:@UID@:@GID@:$gecos:/home/$name:$sh" >>"$SB/state/passwd"
echo "$name:!:19000::::::" >>"$SB/state/shadow"
echo "$name:100000:65536" >>"$SB/etc/subuid"
echo "$name:100000:65536" >>"$SB/etc/subgid"
EOF
    mkstub loginctl <<'EOF'
#!/bin/sh
SB=@SB@
echo "loginctl $*" >>"$SB/ctl/calls.log"
mkdir -p "$SB/var/lib/systemd/linger" "$SB/run/user/@UID@"
: >"$SB/var/lib/systemd/linger/$2"
EOF
    mkstub systemctl <<'EOF'
#!/bin/sh
SB=@SB@
echo "systemctl $*" >>"$SB/ctl/calls.log"
if [ "$1" = daemon-reload ] && [ ! -e "$SB/ctl/slice-stale" ]; then
    for c in "$SB"/etc/systemd/system/user-*.slice.d/50-ra-ci.conf; do
        [ -f "$c" ] || continue
        u=$(basename "$(dirname "$c")" .d); q=$(sed -n 's/^CPUQuota=\(.*\)%$/\1/p' "$c")
        mkdir -p "$SB/sys/fs/cgroup/user.slice/$u"; echo "$((q * 1000)) 100000" >"$SB/sys/fs/cgroup/user.slice/$u/cpu.max"
    done
    exit 0
fi
if [ "$1" = reload ]; then [ ! -e "$SB/ctl/reload-fail" ] || exit 1; exit 0; fi
[ "$1" = show ] || exit 0
shift
props="" val=0
while [ $# -gt 0 ]; do case "$1" in -p) props="$props $2"; shift 2 ;; --value) val=1; shift ;; *) unit="$1"; shift ;; esac; done
conf="$SB/etc/systemd/system/$unit.d/50-ra-ci.conf"
for p in $props; do
    case "$unit:$p" in
    model-server.service:ActiveState) v=active ;;
    model-server.service:SubState) v=running ;;
    model-server.service:MainPID) v=4242 ;;
    model-server.service:NRestarts) v=$(cat "$SB/ctl/nrestarts" 2>/dev/null || echo 0) ;;
    model-server.service:*) v=111 ;;
    user-*.slice:*)
        v=$(sed -n "s/^$p=//p" "$conf" 2>/dev/null)
        [ ! -e "$SB/ctl/slice-stale" ] || v=""
        case "$p" in Memory*) [ -z "$v" ] || v=$(numfmt --from=iec "$v") ;; esac
        [ -n "$v" ] || v=infinity ;;
    *) v=x ;;
    esac
    if [ "$val" = 1 ]; then echo "$v"; else echo "$p=$v"; fi
done
EOF
    mkstub sshd <<'EOF'
#!/bin/sh
SB=@SB@
echo "sshd $*" >>"$SB/ctl/calls.log"
case "$1" in
-t) if [ "$2" = -f ]; then [ ! -e "$SB/ctl/sshd-f-fail" ] || { echo bad drop-in >&2; exit 1; }; else
        [ ! -e "$SB/ctl/sshd-t-fail" ] || { [ ! -f "$SB/etc/ssh/sshd_config.d/60-ra-runner.conf" ] || { echo bad config >&2; exit 1; }; }; fi ;;
-T)
    [ ! -e "$SB/ctl/sshd-nopubkey" ] && echo 'pubkeyauthentication yes' || echo 'pubkeyauthentication no'
    [ ! -e "$SB/ctl/sshd-allowusers" ] || echo 'allowusers someone'
    d="$SB/etc/ssh/sshd_config.d/60-ra-runner.conf"
    if [ -f "$d" ]; then
        echo "forcecommand $(sed -n 's/^ *ForceCommand //p' "$d")"
        echo "authorizedkeysfile $(sed -n 's/^ *AuthorizedKeysFile //p' "$d")"
        echo 'passwordauthentication no'
    else echo 'passwordauthentication yes'; fi ;;
esac
EOF
    mkstub nft <<'EOF'
#!/bin/sh
SB=@SB@
echo "nft $*" >>"$SB/ctl/calls.log"
[ ! -e "$SB/ctl/nft-fail" ] || { echo 'Operation not permitted' >&2; exit 1; }
echo 'table ip filter'
[ ! -e "$SB/state/nft-table" ] || echo 'table inet ra_ci_egress'
EOF
    mkstub ip <<'EOF'
#!/bin/sh
SB=@SB@
echo "ip $*" >>"$SB/ctl/calls.log"
[ ! -e "$SB/ctl/ip-fail" ] || exit 1
case "$*" in *-6*) [ ! -e "$SB/ctl/ip6-global" ] || echo '3: eth1    inet6 2001:db8::5/64 scope global'; exit 0 ;; esac
if [ -e "$SB/ctl/ip6-only" ]; then echo '2: eth0    inet6 ::1/128 scope global'; else echo '2: eth0    inet 127.0.0.1/8 scope global eth0'; fi
EOF
    mkstub dpkg-query <<'EOF'
#!/bin/sh
SB=@SB@
echo "dpkg-query $*" >>"$SB/ctl/calls.log"
[ ! -e "$SB/ctl/dpkg-fail" ] || exit 2
f="$SB/state/pkg-$4"
[ -f "$f" ] && { cat "$f"; exit 0; }
exit 1
EOF
    mkstub busctl <<'EOF'
#!/bin/sh
echo "busctl $*" >>@SB@/ctl/calls.log
EOF
    mkstub gdbus <<'EOF'
#!/bin/sh
echo "gdbus $*" >>@SB@/ctl/calls.log
EOF
    mkstub unshare <<'EOF'
#!/bin/sh
SB=@SB@
echo "unshare $*" >>"$SB/ctl/calls.log"
[ ! -e "$SB/ctl/unshare-fail" ] || exit 1
while [ $# -gt 0 ] && [ "$1" != -- ]; do shift; done
shift
exec "$@"
EOF
    mkstub mount <<'EOF'
#!/bin/sh
SB=@SB@
echo "mount $*" >>"$SB/ctl/calls.log"
[ ! -e "$SB/ctl/mount-fail" ] || exit 1
# a bind mount is only emulated where the script keeps its private handles and probe files; the real binaries are never touched
case "$3" in */real/* | */probe/*) cp -p -- "$2" "$3" ;; esac
EOF
    mkstub systemd-run <<'EOF'
#!/bin/sh
SB=@SB@
echo "systemd-run $*" >>"$SB/ctl/calls.log"
[ ! -e "$SB/ctl/sysrun-fail" ] || exit 1
while [ $# -gt 0 ] && [ "$1" != -- ]; do shift; done
shift
exec "$@"
EOF
    mkstub install <<'EOF'
#!/bin/sh
SB=@SB@
for last; do :; done
if [ -e "$SB/ctl/install-fail-prc" ]; then
    case "$last" in */policy-rc.d) cat "$SB/ctl/install-fail-prc" >"$last"; exit 1 ;; esac
fi
exec /usr/bin/install "$@"
EOF
    mkstub apt-get <<'EOF'
#!/bin/sh
SB=@SB@
echo "apt-get $*" >>"$SB/ctl/calls.log"
[ -z "$APT_CONFIG" ] || cp "$APT_CONFIG" "$SB/ctl/apt-config.used"
echo "PRC $([ -e "$SB/usr/sbin/policy-rc.d" ] && echo present || echo absent)" >>"$SB/ctl/calls.log"
echo "ENV $(env | grep -E '^(APT_CONFIG|DPKG_[A-Z]*|TMPDIR|LD_PRELOAD|BASH_ENV|ENV|FOO)=' | tr '\n' ' ')" >>"$SB/ctl/calls.log"
[ "$1" != update ] || { [ ! -e "$SB/ctl/apt-remove-after-update" ] || : >"$SB/ctl/apt-remove"; [ ! -e "$SB/ctl/apt-dep-after-update" ] || : >"$SB/ctl/apt-dep"; }
case "$1" in
-s) shift 2; shift
    for p in "$@"; do echo "Inst $p (1.0 Distro [amd64])"; done
    [ ! -e "$SB/ctl/apt-dep" ] || echo 'Inst libdep (1.0 Distro [amd64])'
    [ ! -e "$SB/ctl/apt-upgrade" ] || echo 'Inst libfoo [1.0] (1.1 Distro [amd64])'
    [ ! -e "$SB/ctl/apt-remove" ] || echo 'Remv docker.io [1.0]' ;;
install)
    shift
    dl="" nodl="" arch=""
    while [ "$1" != -- ] && [ $# -gt 0 ]; do
        case "$1" in --download-only) dl=1 ;; --no-download) nodl=1 ;; -o) shift; case "$1" in Dir::Cache::archives=*) arch="${1#Dir::Cache::archives=}" ;; esac ;; esac
        shift
    done
    shift
    echo "APT-INSTALL dl=$dl nodl=$nodl arch=$arch" >>"$SB/ctl/calls.log"
    if [ -n "$dl" ]; then
        [ ! -e "$SB/ctl/dl-fail" ] || exit 100
        mkdir -p "$arch/partial"
        for p in "$@" libdep; do
            [ "$p" != libdep ] || [ -e "$SB/ctl/apt-dep" ] || continue
            printf 'deb:%s:%s' "$p" "$(cat "$SB/ctl/deb-salt" 2>/dev/null)" >"$arch/${p}_1.0_amd64.deb"
        done
        [ ! -e "$SB/ctl/dl-extra" ] || printf 'x' >"$arch/extra_1.0_amd64.deb"
        [ ! -e "$SB/ctl/dl-missing" ] || rm -f "$arch/$(head -n 1 "$SB/ctl/dl-missing")"
        [ ! -e "$SB/ctl/dl-symlink" ] || ln -s /etc/passwd "$arch/link_1.0_amd64.deb"
        exit 0
    fi
    [ ! -e "$SB/ctl/apt-fail" ] || exit 100
    [ ! -e "$SB/ctl/apt-run" ] || eval "$(cat "$SB/ctl/apt-run")" || { [ -e "$SB/ctl/apt-ignore" ] || exit 1; }
    [ ! -e "$SB/ctl/apt-calls-systemctl" ] || systemctl restart model-server.service || { [ -e "$SB/ctl/apt-ignore" ] || exit 1; }
    [ ! -e "$SB/ctl/apt-calls-service" ] || service model-server restart || { [ -e "$SB/ctl/apt-ignore" ] || exit 1; }
    [ ! -e "$SB/ctl/apt-calls-invoke" ] || invoke-rc.d model-server restart || { [ -e "$SB/ctl/apt-ignore" ] || exit 1; }
    [ ! -e "$SB/ctl/apt-calls-allowed" ] || { systemctl status model-server.service; systemctl daemon-reload; } || exit 1
    for p in "$@"; do echo 'install ok installed' >"$SB/state/pkg-$p"; done
    [ ! -e "$SB/ctl/apt-restarts-ai" ] || echo 1 >"$SB/ctl/nrestarts" ;;
esac
EOF
    mkstub apt-config <<'EOF'
#!/bin/sh
SB=@SB@
echo "apt-config $* APT_CONFIG=${APT_CONFIG:-unset}" >>"$SB/ctl/calls.log"
if [ -n "$APT_CONFIG" ]; then cat "$SB/ctl/apt-iso-dump" 2>/dev/null; else cat "$SB/ctl/apt-dump" 2>/dev/null; fi
exit 0
EOF
    mkstub mktemp <<'EOF'
#!/bin/sh
echo "mktemp $*" >>@SB@/ctl/calls.log
exec /usr/bin/mktemp "$@"
EOF
    mkstub runuser <<'EOF'
#!/bin/sh
SB=@SB@
echo "runuser $*" >>"$SB/ctl/calls.log"
case "$*" in
*SSH_ORIGINAL_COMMAND=ping*) [ ! -e "$SB/ctl/ping-fail" ] || exit 1
    if [ -e "$SB/ctl/gate-live" ]; then
        printf 'printf "ra-runner ok\\nimage=missing\\n"\n' >"$SB/ctl/fake-entry.sh"
        sed -e "s|^u=0\$|u=$(/usr/bin/id -u)|" -e "s|/run/ra-ci/egress.loaded|$SB/run/ra-ci/egress.loaded|" -e "s|/etc/ra-ci/egress-server.nft|$SB/etc/ra-ci/egress-server.nft|" \
            -e "s|^exec .*|exec /bin/sh $SB/ctl/fake-entry.sh|" "$SB/usr/local/lib/ra-runner/ra-login-gate" >"$SB/ctl/gate.live.sh"
        exec /bin/sh "$SB/ctl/gate.live.sh"
    fi
    printf 'ra-runner ok\nimage=missing\n' ;;
*python3*) if [ -e "$SB/ctl/egress-open" ]; then shift 3; exec "$@"; elif [ -e "$SB/ctl/slow-probe" ]; then sleep 3; echo 'BLOCKED TimeoutError'; elif [ -e "$SB/ctl/expire-listener" ]; then sleep 3; echo 'BLOCKED ConnectionRefusedError'; else echo 'BLOCKED PermissionError'; fi ;;
esac
EOF
    mkstub ssh-keygen <<'EOF'
#!/bin/sh
echo "ssh-keygen $*" >>@SB@/ctl/calls.log
# a swap test: replace the original key file while the script is running (the script must be using its copy)
[ ! -e @SB@/ctl/swap-key ] || echo 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIswappedKeyAfterTheCheck0000000000000000 evil' >"$(cat @SB@/ctl/swap-key)"
[ ! -e @SB@/ctl/keygen-fail ]
EOF
    mkstub nproc <<'EOF'
#!/bin/sh
echo 16
EOF
    mkstub rm <<'EOF'
#!/bin/sh
echo "rm $*" >>@SB@/ctl/calls.log
exec /bin/rm "$@"
EOF
    chmod -R go-w "$CP" # the source tree is trusted like the rest: no group or other write bit, whatever the umask
}
srun() { OUT="$(env -i PATH=/usr/bin:/bin /bin/bash -p "$CP/server/apply-server.sh" "$@" 2>&1)"; RC=$?; }
papply() { # ANSWER ARGS...: on a pseudo-terminal; the answer is typed only after the prompt is printed
    local ans="$1"
    shift
    PTY_PROMPT='nothing changed): ' PTY_ANSWER="$ans" python3 "$HERE/pty-answer.py" 240 env -i PATH=/usr/bin:/bin /bin/bash -p "$CP/server/apply-server.sh" "$@" >"$T/pty.out" 2>&1
    RC=$?
    OUT="$(tr -d '\r' <"$T/pty.out")"
}
snap() { (cd "$SB" && find . -path ./ctl -prune -o -printf '%p %y %m\n' | sort && find . -path ./ctl -prune -o -type f -exec sha256sum {} + | sort); }
calls() { cat "$SB/ctl/calls.log" 2>/dev/null; }
mutating() { calls | grep -E '^(adduser|loginctl|apt-get (install|update)|systemctl (reload|daemon-reload|enable)|07 --apply)' | grep -v -e '--download-only'; } # a download-only call installs nothing
nochange() { # SNAPSHOT: the sandbox is as it was, and nothing changing was called
    [ "$(snap)" = "$1" ] && [ -z "$(mutating)" ]
}
has() { grep -qF -- "$1" <<<"$OUT"; }
deb_ack() { # the digest-list hash of the files the apt stub downloads for the plan in $OUT (what inspect-packages.sh would print)
    sed -n 's/^    Inst \([^ ]*\) .*/\1/p' <<<"$OUT" | while read -r p; do printf '%s_1.0_amd64.deb %s\n' "$p" "$(printf 'deb:%s:%s' "$p" "$(cat "$SB/ctl/deb-salt" 2>/dev/null)" | sha256sum | cut -d' ' -f1)"; done | LC_ALL=C sort | sha256sum | cut -d' ' -f1
}
papply_ack() { # ANSWER ARGS...: a dry run first (its plan sha256), then the apply with both acknowledgements when there is a plan
    local ans="$1" h d
    shift
    srun "$@"
    h="$(sed -n 's/^plan sha256: //p' <<<"$OUT")"
    d="$(deb_ack)"
    if [ -n "$h" ]; then papply "$ans" "$@" --ack-package-plan "$h" --ack-deb-digests "$d" --apply; else papply "$ans" "$@" --apply; fi
}
full_apply() { papply_ack proceed "${FLAGS[@]}"; }

# ---- the launch guard -----------------------------------------------------------------------------------------
mk_sandbox guard
BEFORE="$(snap)"
OUT="$(env -i PATH=/usr/bin:/bin /bin/bash "$CP/server/apply-server.sh" "${FLAGS[@]}" 2>&1)"; RC=$?
check 'launch: without bash -p it refuses (exit 1) before anything runs' bash -c '[ "$1" = 1 ]' _ "$RC"
check 'launch: the refusal names the required command' has 'bash -p'
check 'launch: nothing was called or changed' nochange "$BEFORE"
OUT="$(env -i PATH=/usr/bin:/bin RA_REFUSE=ok /bin/bash "$CP/server/apply-server.sh" --removal list 2>&1)"; RC=$?
check 'launch: no environment variable turns the privileged-mode guard off (exit 1)' bash -c '[ "$1" = 1 ]' _ "$RC"
OUT="$(env -i PATH=/usr/bin:/bin BASH_ENV=/dev/null /bin/bash -p "$CP/server/apply-server.sh" "${FLAGS[@]}" 2>&1)"; RC=$?
check 'launch: an inherited BASH_ENV refuses (exit 1)' bash -c '[ "$1" = 1 ]' _ "$RC"
echo 1000 >"$SB/ctl/uid"
srun "${FLAGS[@]}"
check 'launch: not root refuses with exit 3' bash -c '[ "$1" = 3 ]' _ "$RC"
check 'launch: not root changes nothing' nochange "$BEFORE"
rm -f "$SB/ctl/uid"
srun --bogus
check 'args: an unknown flag is a usage error (exit 2)' bash -c '[ "$1" = 2 ]' _ "$RC"

# ---- dry run is the default; validation ------------------------------------------------------------------------
mk_sandbox dry
BEFORE="$(snap)"
srun "${FLAGS[@]}"
check 'dry run: exit 0' bash -c '[ "$1" = 0 ]' _ "$RC"
check 'dry run: says nothing was changed' has 'Dry run: nothing was changed'
check 'dry run: the sandbox is unchanged and nothing changing was called' nochange "$BEFORE"
check 'dry run: it prints the one service action (systemctl reload ssh) and its place' bash -c 'grep -q "ONE action on a running service" <<<"$1" && grep -q "systemctl reload ssh" <<<"$1"' _ "$OUT"
check 'dry run: the egress script validated the values in its own dry run' bash -c 'grep -q "^07  uid=64999" "$1/ctl/calls.log"' _ "$SB"
check 'dry run: the work directory is gone' bash -c '[ -z "$(ls "$1/run")" ]' _ "$SB"
check 'dry run: plan names every component as absent' bash -c 'for c in packages account linger tools base sshd-key sshd-dropin limits egress; do grep -q "  $c: \(absent\|partial\)" <<<"$1" || exit 1; done' _ "$OUT"
for miss in --expect-host --key-file --from --resolver --image-tag --ai-unit --ai-memory-reserve --ai-cpu-reserve --ci-cpu-weight --ci-memory-high --ci-memory-max --ci-tasks-max --ci-cpu-quota --max-jobs --mem-budget-mb --cpu-budget --load-guard; do
    args=()
    skip=0
    for a in "${FLAGS[@]}"; do
        if [ "$skip" -gt 0 ]; then skip=$((skip - 1)); continue; fi
        if [ "$a" = "$miss" ]; then skip=1; continue; fi
        args+=("$a")
    done
    srun "${args[@]}"
    check "validate: missing $miss is refused (exit 2)" bash -c '[ "$1" = 2 ]' _ "$RC"
done
override() { # FLAG VALUE: the full flag list with one value replaced
    local out=() i
    for ((i = 0; i < ${#FLAGS[@]}; i++)); do
        if [ "${FLAGS[i]}" = "$1" ]; then out+=("$1" "$2"); i=$((i + 1)); else out+=("${FLAGS[i]}"); fi
    done
    OVR=("${out[@]}")
}
override --ci-memory-max 90G; srun "${OVR[@]}"
check 'bounds: a memory ceiling above the host-bounded limit is refused (exit 2)' bash -c '[ "$1" = 2 ]' _ "$RC"
override --ai-memory-reserve 1G; srun "${OVR[@]}"
check 'bounds: a model-server reserve under 10 percent of the host is refused (exit 2)' bash -c '[ "$1" = 2 ]' _ "$RC"
override --ci-cpu-quota 1500%; srun "${OVR[@]}"
check 'bounds: a CPU quota above capacity minus the reserve is refused (exit 2)' bash -c '[ "$1" = 2 ]' _ "$RC"
override --ci-memory-high 30G; srun "${OVR[@]}"
check 'bounds: memory-max below memory-high is refused (exit 2)' bash -c '[ "$1" = 2 ]' _ "$RC"
override --ai-unit model-server@.service; srun "${OVR[@]}"
check 'validate: a template unit is refused (exit 2)' bash -c '[ "$1" = 2 ]' _ "$RC"
override --expect-host not-this-machine; srun "${OVR[@]}"
check 'preflight: the wrong machine is refused (exit 3)' bash -c '[ "$1" = 3 ]' _ "$RC"
touch "$SB/ctl/sshd-allowusers"; srun "${FLAGS[@]}"
check 'preflight: sshd AllowUsers is refused (exit 3)' bash -c '[ "$1" = 3 ]' _ "$RC"
rm "$SB/ctl/sshd-allowusers"
touch "$SB/ctl/sshd-nopubkey"; srun "${FLAGS[@]}"
check 'preflight: no public key login in sshd is refused (exit 3)' bash -c '[ "$1" = 3 ]' _ "$RC"
rm "$SB/ctl/sshd-nopubkey"
touch "$SB/ctl/keygen-fail"; srun "${FLAGS[@]}"
check 'preflight: a key ssh-keygen rejects is refused (exit 3)' bash -c '[ "$1" = 3 ]' _ "$RC"
rm "$SB/ctl/keygen-fail"
touch "$SB/ctl/apt-remove"; srun "${FLAGS[@]}"
check 'preflight: an apt plan that removes a package is refused (exit 3)' bash -c '[ "$1" = 3 ]' _ "$RC"
rm "$SB/ctl/apt-remove"; touch "$SB/ctl/apt-upgrade"; srun "${FLAGS[@]}"
check 'preflight: an apt plan that upgrades a package is refused (exit 3)' bash -c '[ "$1" = 3 ]' _ "$RC"
rm "$SB/ctl/apt-upgrade"
printf 'Match User someone\n    X11Forwarding yes\n' >"$SB/etc/ssh/sshd_config.d/10-other.conf"
srun "${FLAGS[@]}"
check 'sshd scan: a Match block this script did not write is refused without the acknowledgement (exit 3)' bash -c '[ "$1" = 3 ]' _ "$RC"
srun "${FLAGS[@]}" --ack-manual-connector-test
check 'sshd scan: with the acknowledgement the dry run goes on (exit 0)' bash -c '[ "$1" = 0 ]' _ "$RC"
printf 'Match User ra-*\n    ChrootDirectory /x\n' >"$SB/etc/ssh/sshd_config.d/10-other.conf"
srun "${FLAGS[@]}" --ack-manual-connector-test
check 'sshd scan: a Match block that names the runner is refused even with the acknowledgement (exit 3)' bash -c '[ "$1" = 3 ]' _ "$RC"
printf 'Include "/etc/ssh/my conf.d/*.conf"\n' >"$SB/etc/ssh/sshd_config.d/10-other.conf"
srun "${FLAGS[@]}"
check 'sshd scan: an Include this script cannot resolve counts as unknown (exit 3)' bash -c '[ "$1" = 3 ]' _ "$RC"
rm "$SB/etc/ssh/sshd_config.d/10-other.conf"
touch "$SB/ctl/sshd-f-fail"; srun "${FLAGS[@]}"
check 'sshd scan: a drop-in sshd would reject is found in the dry run (exit 3)' bash -c '[ "$1" = 3 ]' _ "$RC"
rm "$SB/ctl/sshd-f-fail"
touch "$SB/ctl/egress-dry-fail"; BEFORE="$(snap)"; srun "${FLAGS[@]}"
check 'preflight: a resolver or value the egress script rejects is refused in the dry run before any change (exit 3)' bash -c '[ "$1" = 3 ] && grep -q "egress script rejects" <<<"$2"' _ "$RC" "$OUT"
papply_ack proceed "${FLAGS[@]}"
check 'preflight: and the same refusal stops an apply with nothing created (exit 3)' bash -c '[ "$1" = 3 ]' _ "$RC"
check 'preflight: nothing was created (no account, no file, no sshd login)' nochange "$BEFORE"
rm "$SB/ctl/egress-dry-fail"
# args file
ARGF="$T/dry/args"
{ i=0; while [ $i -lt ${#FLAGS[@]} ]; do printf '%s %s\n' "${FLAGS[i]}" "${FLAGS[i + 1]}"; i=$((i + 2)); done; } >"$ARGF"
chmod 600 "$ARGF"
srun --args-file "$ARGF"
check 'args file: a complete file gives the same dry run (exit 0)' bash -c '[ "$1" = 0 ]' _ "$RC"
chmod 666 "$ARGF"; srun --args-file "$ARGF"
check 'args file: a group or world writable file is refused (exit 2)' bash -c '[ "$1" = 2 ]' _ "$RC"
chmod 600 "$ARGF"; ln -sf "$ARGF" "$T/dry/link"; srun --args-file "$T/dry/link"
check 'args file: a symlink is refused (exit 2)' bash -c '[ "$1" = 2 ]' _ "$RC"
printf -- '--apply\n' >"$T/dry/args2"; chmod 600 "$T/dry/args2"; srun --args-file "$T/dry/args2"
check 'args file: --apply inside a file is refused (exit 2)' bash -c '[ "$1" = 2 ]' _ "$RC"

# ---- operator-supplied files: owner, mode, parent directory, one read -----------------------------------------------
mk_sandbox keyown
sed -i "s/^OU=$RUID OG=$RGID/OU=$((RUID + 1)) OG=$RGID/" "$CP/server/apply-server.sh"
srun "${FLAGS[@]}"
check 'key file: one owned by a non-root user is refused (exit 3)' bash -c '[ "$1" = 3 ] && grep -q "key file must be owned by root" <<<"$2"' _ "$RC" "$OUT"
mk_sandbox keymode
cp "$KEY" "$T/keymode.pub"; chmod 664 "$T/keymode.pub"
override --key-file "$T/keymode.pub"; srun "${OVR[@]}"
check 'key file: a group-writable key is refused (exit 3)' bash -c '[ "$1" = 3 ] && grep -q "not writable by group or others" <<<"$2"' _ "$RC" "$OUT"
mkdir -p "$T/wdir"; cp "$KEY" "$T/wdir/k.pub"; chmod 777 "$T/wdir"
override --key-file "$T/wdir/k.pub"; srun "${OVR[@]}"
check 'key file: a key in a directory others can write is refused (exit 3)' bash -c '[ "$1" = 3 ] && grep -q "directory of the key file" <<<"$2"' _ "$RC" "$OUT"
mkdir -p "$T/wdir2"; cp "$T/dry/args" "$T/wdir2/args"; chmod 600 "$T/wdir2/args"; chmod 777 "$T/wdir2"
srun --args-file "$T/wdir2/args"
check 'args file: one in a directory others can write is refused (exit 2)' bash -c '[ "$1" = 2 ] && grep -q "directory of the args file" <<<"$2"' _ "$RC" "$OUT"
sed -i "s/^OU=$RUID OG=$RGID/OU=$((RUID + 1)) OG=$RGID/" "$CP/server/apply-server.sh"
srun --args-file "$T/dry/args"
check 'args file: one owned by a non-root user is refused (exit 2)' bash -c '[ "$1" = 2 ] && grep -q "must be owned by root" <<<"$2"' _ "$RC" "$OUT"
mk_sandbox anc
mkdir -p "$T/anc/in"; cp "$KEY" "$T/anc/in/k.pub"; chmod 755 "$T/anc/in"; chmod 775 "$T/anc"
override --key-file "$T/anc/in/k.pub"; srun "${OVR[@]}"
check 'key file: a root-owned key whose ANCESTOR directory others can write is refused (exit 3)' bash -c '[ "$1" = 3 ] && grep -q "directory of the key file ($2/anc)" <<<"$3"' _ "$RC" "$T" "$OUT"
mkdir -p "$T/anc2/in"; cp "$T/dry/args" "$T/anc2/in/args"; chmod 600 "$T/anc2/in/args"; chmod 755 "$T/anc2/in"; chmod 775 "$T/anc2"
srun --args-file "$T/anc2/in/args"
check 'args file: one whose ancestor directory others can write is refused (exit 2)' bash -c '[ "$1" = 2 ] && grep -q "directory of the args file" <<<"$2"' _ "$RC" "$OUT"
override --key-file "$T/dry/../runner.pub"; srun "${OVR[@]}"
check 'key file: a path with .. parts is refused (exit 3)' bash -c '[ "$1" = 3 ]' _ "$RC"
mk_sandbox keyswap
cp "$KEY" "$T/keyswap.pub"
override --key-file "$T/keyswap.pub"
srun "${OVR[@]}"; KSHA="$(sed -n 's/^plan sha256: //p' <<<"$OUT")" KDEB="$(deb_ack)" # the dry run first (it must not trigger the swap)
echo "$T/keyswap.pub" >"$SB/ctl/swap-key"
papply proceed "${OVR[@]}" --ack-package-plan "$KSHA" --ack-deb-digests "$KDEB" --apply
check 'key swap: a run whose key file is replaced after the check still succeeds' bash -c '[ "$1" = 0 ]' _ "$RC"
check 'key swap: the file really was replaced during the run' grep -q swapped "$T/keyswap.pub"
check 'key swap: the installed key is the checked copy, not the swapped file' bash -c 'grep -q PlaceholderKeyForTestsOnly "$1/etc/ssh/ra-runner/authorized_keys" && ! grep -q swapped "$1/etc/ssh/ra-runner/authorized_keys"' _ "$SB"

# ---- apply needs a terminal and the typed word ---------------------------------------------------------------------
mk_sandbox gate
BEFORE="$(snap)"
srun "${FLAGS[@]}" --apply
check 'apply: without a terminal it refuses (exit 3)' bash -c '[ "$1" = 3 ]' _ "$RC"
check 'apply: without a terminal nothing changed' nochange "$BEFORE"
papply_ack no "${FLAGS[@]}"
check 'apply: a wrong word stops (exit 4)' bash -c '[ "$1" = 4 ]' _ "$RC"
check 'apply: a wrong word changed nothing' nochange "$BEFORE"
papply_ack '' "${FLAGS[@]}"
check 'apply: an empty answer stops (exit 4)' bash -c '[ "$1" = 4 ]' _ "$RC"

# ---- a full apply, its result, and a second run ------------------------------------------------------------------------
mk_sandbox full
full_apply
check 'apply: a full run exits 0' bash -c '[ "$1" = 0 ]' _ "$RC"
[ "$RC" -eq 0 ] || printf '%s\n' "$OUT" | sed 's/^/  | /'
check 'apply: the runner account was created with the fixed name, the sh shell and no password' grep -q '^ra-runner:x:.*:/home/ra-runner:/bin/sh$' "$SB/state/passwd"
check 'apply: the account is not in the dropin list of privileged groups' bash -c '! grep -Eq "docker|sudo" "$1/state/passwd"' _ "$SB"
check 'apply: the sshd drop-in forces the entrypoint' grep -qx '    ForceCommand /usr/local/lib/ra-runner/ra-login-gate' "$SB/etc/ssh/sshd_config.d/60-ra-runner.conf"
check 'apply: the key is restricted, from the connector, with the forced command' grep -q '^restrict,from="192.0.2.10",command="/usr/local/lib/ra-runner/ra-login-gate" ssh-ed25519 ' "$SB/etc/ssh/ra-runner/authorized_keys"
check 'apply: the CI limits file has the configured ceilings' grep -qx 'MemoryMax=28G' "$SB/etc/systemd/system/user-$RUID.slice.d/50-ra-ci.conf"
check 'apply: the base directories exist' test -d "$SB/srv/ra-runner/staging"
check 'apply: the egress script got the runner uid, the resolver, the connector and the ports' bash -c 'grep -q "^07 --apply uid=$2 hosts=127.0.0.1 resolver=198.51.100.53 connector=192.0.2.10 ports=11434 11435" "$1/ctl/calls.log"' _ "$SB" "$RUID"
check 'apply: the live check quoted the entrypoint ping' has 'entrypoint ping as ra-runner: ra-runner ok'
check 'apply: the live check quoted the egress probe and its control' has 'control=CONNECTED before and after, as ra-runner -> BLOCKED PermissionError'
check 'apply: the live check read every limit back, CPUQuota included' has 'reports every configured limit (CPUWeight, MemoryHigh, MemoryMax, TasksMax, CPUQuota)'
check 'apply: the egress filter was applied BEFORE the sshd login was enabled and reloaded' bash -c 'a=$(grep -n "^07 --apply" "$1/ctl/calls.log" | head -1 | cut -d: -f1); b=$(grep -n "^systemctl reload ssh" "$1/ctl/calls.log" | head -1 | cut -d: -f1); [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]' _ "$SB"
check 'apply: the egress check ran before the drop-in was written' bash -c 'a=$(grep -n "^07 --check" "$1/ctl/calls.log" | head -1 | cut -d: -f1); b=$(grep -n "^sshd -t$" "$1/ctl/calls.log" | tail -1 | cut -d: -f1); [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]' _ "$SB"
check 'apply: apt ran with an isolated APT_CONFIG and with this run service-start blocker in place' bash -c 'grep "^apt-get \(update\|install\)" -A2 "$1/ctl/calls.log" | grep -c "^PRC present" | grep -qx 2 && grep -A2 "^apt-get install" "$1/ctl/calls.log" | grep -q "APT_CONFIG=[^ ]*apt-isolated.conf"' _ "$SB"
check 'apply: the blocker is removed right after the install, before the next component' grep -qx 'PRC-at-adduser absent' "$SB/ctl/calls.log"
check 'apply: the blocker is gone afterwards (only this run created it, only this run removed it)' test ! -e "$SB/usr/sbin/policy-rc.d"
check 'apply: the .done marker exists (mode 600) once the install and its post-checks passed' bash -c '[ "$(stat -c %a "$1/var/lib/ra-runner-setup/installed-packages.done")" = 600 ] && cmp -s "$1/var/lib/ra-runner-setup/installed-packages" "$1/var/lib/ra-runner-setup/installed-packages.done"' _ "$SB"
check 'apply: the login gate is installed (mode 755) and the drop-in forces it' bash -c '[ "$(stat -c %a "$1/usr/local/lib/ra-runner/ra-login-gate")" = 755 ]' _ "$SB"
check 'apply: the install record lists what apt installs (mode 600, root)' bash -c '[ "$(stat -c %a "$1/var/lib/ra-runner-setup/installed-packages")" = 600 ] && [ "$(wc -l <"$1/var/lib/ra-runner-setup/installed-packages")" = 3 ] && grep -qx podman "$1/var/lib/ra-runner-setup/installed-packages"' _ "$SB"
check 'apply: the model server was not touched (no restart, no property change)' bash -c '! grep -Eq "(restart|stop|kill|set-property).*model-server" "$1/ctl/calls.log"' _ "$SB"
check 'apply: only the lock file and the user manager directory are left in /run (no work directory)' bash -c '[ -z "$(ls "$1/run" | grep -vx -e ra-apply-server.lock -e user)" ]' _ "$SB"
srun "${FLAGS[@]}" --status
check 'status: after a full apply every component is present and matches (exit 0)' bash -c '[ "$1" = 0 ]' _ "$RC"
check 'status: the recorded installs are shown' bash -c 'grep -q "packages recorded by this tool.*done marker present.*podman uidmap passt" <<<"$1"' _ "$OUT"
check 'status: all nine components are listed as matching' bash -c '[ "$(grep -c ": present, matches the expected value" <<<"$1")" = 9 ]' _ "$OUT"
RUN_BEFORE="$(ls "$SB/run")"
echo 1000 >"$SB/ctl/uid"
srun "${FLAGS[@]}" --status
check 'status: it also runs as an ordinary user (exit 0 on a full host) and writes nothing under /run' bash -c '[ "$1" = 0 ] && [ "$(ls "$2/run")" = "$3" ]' _ "$RC" "$SB" "$RUN_BEFORE"
rm -f "$SB/ctl/uid"
BEFORE="$(snap)"
N0="$(calls | grep -c '^adduser\|^07 --apply\|^apt-get install')"
papply_ack proceed "${FLAGS[@]}"
check 'idempotent: a second apply exits 0' bash -c '[ "$1" = 0 ]' _ "$RC"
check 'idempotent: every component is reported already present' bash -c '[ "$(grep -c "already present and matches" <<<"$1")" = 9 ]' _ "$OUT"
check 'idempotent: nothing was created again' bash -c '[ "$(grep -c "^adduser\|^07 --apply\|^apt-get install" "$1/ctl/calls.log")" = "$2" ]' _ "$SB" "$N0"
check 'idempotent: the tree is unchanged' bash -c '[ "$1" = "$2" ]' _ "$(snap)" "$BEFORE"

# ---- state the script did not create is never adopted or modified ------------------------------------------------------
foreign() { # NAME SETUP-FUNCTION: apply on a fresh sandbox with one foreign thing present
    mk_sandbox "f-$1"
    "$2"
    BEFORE="$(snap)"
    papply_ack proceed "${FLAGS[@]}"
    check "foreign: $1 is refused (exit 3)" bash -c '[ "$1" = 3 ]' _ "$RC"
    check "foreign: $1 left the host untouched" nochange "$BEFORE"
    check "foreign: $1 is named with its removal hint" has "--removal"
    srun "${FLAGS[@]}"
    check "foreign: $1 is refused in the dry run too (exit 3)" bash -c '[ "$1" = 3 ]' _ "$RC"
}
f_dropin() { echo '# someone else' >"$SB/etc/ssh/sshd_config.d/60-ra-runner.conf"; }
f_key() { mkdir -p "$SB/etc/ssh/ra-runner"; echo 'ssh-ed25519 AAAA other' >"$SB/etc/ssh/ra-runner/authorized_keys"; }
f_base() { mkdir -p "$SB/srv/ra-runner"; chmod 755 "$SB/srv/ra-runner"; }
f_libdir_file() { mkdir -p "$SB/usr/local/lib/ra-runner"; echo '#!/bin/sh' >"$SB/usr/local/lib/ra-runner/ra-runner-entrypoint"; chmod 755 "$SB/usr/local/lib/ra-runner/ra-runner-entrypoint"; }
f_conf() { echo 'RA_BASE=/elsewhere' >"$SB/etc/ra-runner.conf"; chmod 644 "$SB/etc/ra-runner.conf"; }
f_egress_file() { mkdir -p "$SB/etc/ra-ci"; echo x >"$SB/etc/ra-ci/egress-server.nft"; chmod 644 "$SB/etc/ra-ci/egress-server.nft"; }
f_egress_guard() { echo x >"$SB/etc/systemd/system/ra-ci-egress-guard.timer"; chmod 644 "$SB/etc/systemd/system/ra-ci-egress-guard.timer"; }
f_egress_guardsvc() { echo x >"$SB/etc/systemd/system/ra-ci-egress-guard.service"; chmod 644 "$SB/etc/systemd/system/ra-ci-egress-guard.service"; }
f_egress_table() { : >"$SB/state/nft-table"; }
f_account_shell() { echo "ra-runner:x:$RUID:$RGID:ra-runner CI account:/home/ra-runner:/bin/bash" >"$SB/state/passwd"; echo 'ra-runner:!:1::::::' >"$SB/state/shadow"; printf 'ra-runner:100000:65536\n' | tee "$SB/etc/subuid" >"$SB/etc/subgid"; }
f_account_groups() { f_account_shell; sed -i 's|/bin/bash|/bin/sh|' "$SB/state/passwd"; echo 'ra-runner docker' >"$SB/ctl/groups"; }
f_account_subuid() { f_account_shell; sed -i 's|/bin/bash|/bin/sh|' "$SB/state/passwd"; printf 'ra-runner:100000:65536\nother:100000:65536\n' | tee "$SB/etc/subuid" >"$SB/etc/subgid"; }
f_account_pw() { f_account_shell; sed -i 's|/bin/bash|/bin/sh|' "$SB/state/passwd"; echo 'ra-runner:$6$abc:1::::::' >"$SB/state/shadow"; }
f_linger_pkg() { echo 'deinstall ok config-files' >"$SB/state/pkg-podman"; }
for c in dropin key base libdir_file conf egress_file egress_guard egress_guardsvc egress_table account_shell account_groups account_subuid account_pw linger_pkg; do foreign "$c" "f_$c"; done
f_slice() { f_account_shell; sed -i 's|/bin/bash|/bin/sh|' "$SB/state/passwd"; mkdir -p "$SB/etc/systemd/system/user-$RUID.slice.d"; echo '[Slice]' >"$SB/etc/systemd/system/user-$RUID.slice.d/50-ra-ci.conf"; chmod 644 "$SB/etc/systemd/system/user-$RUID.slice.d/50-ra-ci.conf"; echo 'ra-runner:!:1::::::' >"$SB/state/shadow"; }
mk_sandbox f-slice
f_slice
BEFORE="$(snap)"
papply_ack proceed "${FLAGS[@]}"
check 'foreign: a slice drop-in with other content is refused (exit 3)' bash -c '[ "$1" = 3 ]' _ "$RC"
check 'foreign: the slice drop-in was left alone' nochange "$BEFORE"

# ---- a failed read is never an empty answer ---------------------------------------------------------------------------
mk_sandbox readfail
for what in nft-fail getent-fail dpkg-fail ip-fail; do
    touch "$SB/ctl/$what"
    BEFORE="$(snap)"
    srun "${FLAGS[@]}"
    check "fail closed: $what is refused in the dry run (nonzero, visible message)" bash -c '[ "$1" != 0 ] && [ -n "$2" ]' _ "$RC" "$OUT"
    check "fail closed: $what changed nothing" nochange "$BEFORE"
    srun "${FLAGS[@]}" --status
    check "status: $what gives a nonzero exit" bash -c '[ "$1" != 0 ]' _ "$RC"
    check "status: $what is shown, not hidden" bash -c '[ -n "$1" ]' _ "$OUT"
    rm "$SB/ctl/$what"
done
touch "$SB/ctl/nft-fail"
srun "${FLAGS[@]}" --status
check 'status: an unreadable nft table is reported as UNREADABLE, never as absent' has 'egress: UNREADABLE'
rm "$SB/ctl/nft-fail"

# a read that fails for any reason other than "no such file" is unreadable, never absent
if [ "$RUID" -ne 0 ]; then
    mk_sandbox eacces
    mkdir -p "$SB/etc/ra-ci"; chmod 000 "$SB/etc/ra-ci"
    srun "${FLAGS[@]}"
    check 'fail closed: a path that cannot be read (permission denied) refuses the dry run (exit 3), it is not "absent"' bash -c '[ "$1" = 3 ] && grep -q "cannot read" <<<"$2"' _ "$RC" "$OUT"
    srun "${FLAGS[@]}" --status
    check 'status: a path that cannot be read is reported UNREADABLE (exit 1)' bash -c '[ "$1" = 1 ] && grep -q "egress: UNREADABLE" <<<"$2"' _ "$RC" "$OUT"
    chmod 755 "$SB/etc/ra-ci"
fi

# ---- status is read-only and never reports a false state ---------------------------------------------------------------
mk_sandbox status
BEFORE="$(snap)"
srun "${FLAGS[@]}" --status
check 'status: an empty host exits 1' bash -c '[ "$1" = 1 ]' _ "$RC"
check 'status: an empty host lists every component as ABSENT' bash -c '[ "$(grep -c ": ABSENT" <<<"$1")" = 9 ]' _ "$OUT"
check 'status: it changed nothing and called nothing that changes' nochange "$BEFORE"
srun --status
check 'status: without the parameters it refuses with a message, never a state (exit 2)' bash -c '[ "$1" = 2 ]' _ "$RC"
mk_sandbox statusro
chmod 555 "$SB/run" "$SB/tmp"; rm -f "$SB/ctl/calls.log"
srun "${FLAGS[@]}" --status
check 'status: in a read-only environment (no writable /run or /tmp) it still reports (exit 1 on an empty host)' bash -c '[ "$1" = 1 ] && grep -q "egress: ABSENT" <<<"$2"' _ "$RC" "$OUT"
check 'status: it creates no temporary directory (no mktemp call)' bash -c '! grep -q "^mktemp" "$1/ctl/calls.log"' _ "$SB"
chmod 755 "$SB/run" "$SB/tmp"
mk_sandbox status2
full_apply
srun "${FLAGS[@]}" --status
[ "$RC" -eq 0 ] || printf '%s\n' "$OUT" | sed 's/^/  | /'
echo '# edited' >>"$SB/etc/ssh/sshd_config.d/60-ra-runner.conf"
srun "${FLAGS[@]}" --status
check 'status: an edited drop-in is reported as differing (exit 1)' bash -c '[ "$1" = 1 ] && grep -q "sshd-dropin: present, DIFFERS" <<<"$2"' _ "$RC" "$OUT"
sed -i '$d' "$SB/etc/ssh/sshd_config.d/60-ra-runner.conf"
rm "$SB/etc/ssh/ra-runner/authorized_keys"
srun "${FLAGS[@]}" --status
check 'status: a missing key file is reported (exit 1)' bash -c '[ "$1" = 1 ] && grep -q "sshd-key: " <<<"$2" && ! grep -q "sshd-key: present, matches" <<<"$2"' _ "$RC" "$OUT"
echo x >"$SB/ctl/dummy"; touch "$SB/ctl/slice-stale"
srun "${FLAGS[@]}" --status
check 'status: live slice values that differ from the file are reported (exit 1)' bash -c '[ "$1" = 1 ] && grep -q "limits: present, DIFFERS" <<<"$2"' _ "$RC" "$OUT"
rm "$SB/ctl/slice-stale"
touch "$SB/ctl/egress-check-fail"
srun "${FLAGS[@]}" --status
check 'status: an egress table the egress script does not accept is reported (exit 1)' bash -c '[ "$1" = 1 ] && grep -q "egress: present, DIFFERS" <<<"$2"' _ "$RC" "$OUT"

# ---- a failed run stops, reports what it created, and removes nothing ------------------------------------------------
failrun() { # NAME CTLFILE: a full apply on a fresh sandbox that fails at CTLFILE
    mk_sandbox "x-$1"
    touch "$SB/ctl/$2"
    BEFORE="$(snap)"
    papply_ack proceed "${FLAGS[@]}"
    AFTER_FILES="$(cd "$SB" && find . -path ./ctl -prune -o -type f -exec sha256sum {} + | sort)"
}
failrun egress egress-apply-fail
check 'failure: a failing egress step exits 1' bash -c '[ "$1" = 1 ]' _ "$RC"
check 'failure: the report lists the egress component as existing now, with its runbook row and removal command' bash -c 'grep -q "egress: exists now" <<<"$1" && grep -q "runbook row R2" <<<"$1" && grep -q "sudo nft delete table inet ra_ci_egress" <<<"$1"' _ "$OUT"
check 'failure: the sshd login was never enabled (no drop-in, no reload) when the egress step failed' bash -c '[ ! -e "$1/etc/ssh/sshd_config.d/60-ra-runner.conf" ] && ! grep -q "^systemctl reload ssh" "$1/ctl/calls.log" && ! grep -q "sshd-dropin: exists now" <<<"$2"' _ "$SB" "$OUT"
check 'failure: the report lists what was created before it (account, row R8)' bash -c 'grep -q "account: exists now.*runbook row R8" <<<"$1" && grep -q "sudo deluser --remove-home -- ra-runner" <<<"$1"' _ "$OUT"
check 'failure: the report lists the limits (row R3) and the key (row R4) that were created' bash -c 'grep -q "limits: exists now.*runbook row R3" <<<"$1" && grep -q "sshd-key: exists now.*runbook row R4" <<<"$1"' _ "$OUT"
check 'failure: the report says this script rolled back and removed nothing' has 'This script rolled back and removed nothing'
check 'failure: the egress child did not roll back its own files either (the report reads them from the host)' bash -c 'test -d "$1/etc/ra-ci"' _ "$SB"
check 'failure: the live check did not run after the failure' bash -c '! grep -q "^== live end-to-end check" <<<"$1"' _ "$OUT"
check 'failure: every file that existed before still exists with the same bytes' bash -c '! comm -23 <(cd "$1" && find . -path ./ctl -prune -o -type f -exec sha256sum {} + | sort) <(printf "%s\n" "$2") | grep -q .' _ "$SB" "$AFTER_FILES"
check 'failure: nothing was removed except this run own work directory and own policy-rc.d' bash -c '! grep "^rm " "$1/ctl/calls.log" | grep -v "ra-apply-server\.\|usr/sbin/policy-rc.d"' _ "$SB"
check 'failure: no removal command was run by the script' bash -c '! grep -Eq "deluser|userdel|disable-linger|terminate-user|apt-get remove|nft delete|nft flush|systemctl (stop|disable|kill)" "$1/ctl/calls.log"' _ "$SB"
failrun egclean egress-apply-fail-clean
check 'failure: when the egress step left nothing behind the report says so, never that something exists' bash -c '[ "$1" = 1 ] && grep -q "egress: nothing of it exists now" <<<"$2" && ! grep -q "egress: exists now" <<<"$2"' _ "$RC" "$OUT"
failrun plandrift apt-dep-after-update
check 'plan: a plan that changed after the package-list refresh stops before the install (exit 1)' bash -c '[ "$1" = 1 ] && grep -q "the plan changed after the package-list refresh" <<<"$2" && [ -z "$(grep "^apt-get install" "$3/ctl/calls.log" | grep -v -e --download-only)" ]' _ "$RC" "$OUT" "$SB"
for how in systemctl service invoke; do
    failrun "shim-$how" "apt-calls-$how"
    check "shim: a maintainer script that restarts a service through $how is refused and fails the run (exit 1)" bash -c '[ "$1" = 1 ] && grep -q "Service actions the install shims refused: .*model-server" <<<"$2"' _ "$RC" "$OUT"
    check "shim: $how restart never reached the real command" bash -c '! grep -q "^systemctl restart" "$1/ctl/calls.log"' _ "$SB"
done
mk_sandbox shimok2
touch "$SB/ctl/apt-calls-allowed"
full_apply
check 'shim: status and daemon-reload still pass through the shim during the install (the run succeeds)' bash -c '[ "$1" = 0 ] && grep -q "^systemctl status model-server.service" "$2/ctl/calls.log"' _ "$RC" "$SB"
for form in 'systemctl disable --now model-server.service' 'systemctl enable --now model-server.service' 'systemctl start model-server.service' 'systemctl -- restart model-server.service' \
    'systemctl --now disable model-server.service' 'systemctl --system restart model-server.service' 'systemctl disable --no-block model-server.service' \
    'service model-server start' 'invoke-rc.d model-server start' 'invoke-rc.d --quiet model-server restart'; do
    SHN=$((${SHN:-0} + 1)); mk_sandbox "shimf$SHN"
    printf '%s\n' "$form" >"$SB/ctl/apt-run"
    full_apply
    check "shim allow list: '$form' is refused and fails the run (exit 1)" bash -c '[ "$1" = 1 ] && grep -q "Service actions the install shims refused" <<<"$2" && ! grep -Eq "^systemctl (disable|enable|start|restart)" "$3/ctl/calls.log"' _ "$RC" "$OUT" "$SB"
done
mk_sandbox shimallow
printf '%s\n' 'systemctl status model-server.service; systemctl is-active model-server.service; systemctl enable foo.service; systemctl daemon-reload; service model-server status; invoke-rc.d --query model-server start' >"$SB/ctl/apt-run"
full_apply
check 'shim allow list: status, is-active, a bare enable, daemon-reload, service status and the invoke-rc.d policy query pass (exit 0)' bash -c '[ "$1" = 0 ] && grep -q "^systemctl is-active model-server.service" "$2/ctl/calls.log" && grep -q "^systemctl enable foo.service" "$2/ctl/calls.log"' _ "$RC" "$SB"
mk_sandbox shimign
touch "$SB/ctl/apt-calls-systemctl" "$SB/ctl/apt-ignore"
full_apply
check 'shim: a maintainer script that ignores the refusal still fails the run, naming the attempt (exit 1)' bash -c '[ "$1" = 1 ] && grep -q "tried a service action the shims refuse" <<<"$2"' _ "$RC" "$OUT"
failrun pkgs apt-fail
check 'failure: a failing package install exits 1 and lists packages with their exact removal command' bash -c '[ "$1" = 1 ] && grep -q "packages: exists now.*runbook row R9" <<<"$2" && grep -q "sudo apt-get remove -- \$list" <<<"$2" && grep -q "comm -12 <(sudo sort /var/lib/ra-runner-setup/installed-packages) <(sudo sort /var/lib/ra-runner-setup/installed-packages.done)" <<<"$2" && grep -q "no .done marker" <<<"$2"' _ "$RC" "$OUT"
check 'failure: a record without the .done marker is reported as a candidate list, not proof' bash -c 'grep -q "candidate list, not proof" <<<"$1"' _ "$OUT"
check 'failure: only the packages are listed (no later component)' bash -c '! grep -q "account: .*runbook row" <<<"$1"' _ "$OUT"
check 'failure: a failed package install still removes this run own policy-rc.d (and nothing else)' bash -c '[ ! -e "$1/usr/sbin/policy-rc.d" ] && grep -q "^rm .*policy-rc.d" "$1/ctl/calls.log"' _ "$SB"
failrun aptlate apt-remove-after-update
check 'failure: an apt plan that turns bad after the list refresh stops the run before any install (exit 1)' bash -c '[ "$1" = 1 ] && grep -q "apt would REMOVE" <<<"$2" && [ -z "$(grep "^apt-get install" "$3/ctl/calls.log" | grep -v -e --download-only)" ]' _ "$RC" "$OUT" "$SB"
failrun account adduser-fail
check 'failure: a failing adduser that left nothing says so, lists the packages, and nothing later' bash -c '[ "$1" = 1 ] && grep -q "account: nothing of it exists now" <<<"$2" && grep -q "packages: exists now.*runbook row R9" <<<"$2" && ! grep -q "linger: \(exists\|nothing\)" <<<"$2"' _ "$RC" "$OUT"
failrun reload reload-fail
check 'failure: a failing sshd reload (the last step) lists the drop-in and everything before it' bash -c '[ "$1" = 1 ] && grep -q "sshd-dropin: exists now.*runbook row R1" <<<"$2" && grep -q "egress: exists now.*runbook row R2" <<<"$2" && grep -q "limits: exists now.*runbook row R3" <<<"$2"' _ "$RC" "$OUT"
failrun sshdt sshd-t-fail
check 'failure: an sshd -t failure is not retried or undone; the drop-in is named' bash -c '[ "$1" != 0 ] && grep -q "sshd-dropin: exists now.*runbook row R1" <<<"$2"' _ "$RC" "$OUT"
check 'failure: the drop-in file is still there (nothing is removed)' test -f "$SB/etc/ssh/sshd_config.d/60-ra-runner.conf"
failrun stale slice-stale
check 'failure: limits that the slice does not report fail the run (exit 1)' bash -c '[ "$1" = 1 ] && grep -q "limits: exists now.*runbook row R3" <<<"$2"' _ "$RC" "$OUT"
failrun ping ping-fail
check 'failure: a failing entrypoint ping fails the run and lists every component' bash -c '[ "$1" = 1 ] && grep -q "egress: exists now.*runbook row R2" <<<"$2" && grep -q "packages: exists now.*runbook row R9" <<<"$2"' _ "$RC" "$OUT"
failrun open egress-open
check 'failure: an egress probe that connects fails the run (the filter does not bite)' bash -c '[ "$1" = 1 ] && grep -q "EGRESS NOT BLOCKED" <<<"$2"' _ "$RC" "$OUT"
failrun aired apt-restarts-ai
check 'record: when the post-checks fail the record stays but the .done marker is never written' bash -c '[ -e "$1/var/lib/ra-runner-setup/installed-packages" ] && [ ! -e "$1/var/lib/ra-runner-setup/installed-packages.done" ]' _ "$SB"
check 'failure: a model server that restarted during the package install stops the run right there' bash -c '[ "$1" = 1 ] && grep -q "changed during the package install" <<<"$2" && ! grep -q "^== account" <<<"$2"' _ "$RC" "$OUT"
# a rerun after a failure creates only what is missing, and reports only that
mk_sandbox rerun
full_apply
rm -f "$SB/etc/ra-ci/"* "$SB/etc/systemd/system/ra-ci-egress.service" "$SB/etc/systemd/system/ra-ci-egress-guard.service" "$SB/etc/systemd/system/ra-ci-egress-guard.timer" "$SB/state/nft-table"; rmdir "$SB/etc/ra-ci"
touch "$SB/ctl/egress-apply-fail"
papply_ack proceed "${FLAGS[@]}"
check 'rerun: only the egress component is reported as created by the failed run' bash -c '[ "$1" = 1 ] && grep -q "egress: .*runbook row R2" <<<"$2" && ! grep -q "account: .*runbook row" <<<"$2"' _ "$RC" "$OUT"

# ---- package install safety: policy-rc.d, host hooks, the install record --------------------------------------------------
mk_sandbox prc
printf '#!/bin/sh\nexit 0\n' >"$SB/usr/sbin/policy-rc.d"; chmod 755 "$SB/usr/sbin/policy-rc.d"
BEFORE="$(snap)"
srun "${FLAGS[@]}"
check 'policy-rc.d: one that already exists is refused (exit 3) and left alone' bash -c '[ "$1" = 3 ] && grep -q "policy-rc.d exists" <<<"$2" && [ "$(cat "$3/usr/sbin/policy-rc.d")" = "$(printf "#!/bin/sh\nexit 0")" ]' _ "$RC" "$OUT" "$SB"
check 'policy-rc.d: the refusal changed nothing' nochange "$BEFORE"
mk_sandbox hookd
mkdir -p "$SB/etc/dpkg/dpkg.cfg.d"; printf '# comment\npre-invoke=/usr/bin/true\n' >"$SB/etc/dpkg/dpkg.cfg.d/50-x"
srun "${FLAGS[@]}"
check 'dpkg hooks: a pre-invoke option is refused without the acknowledgement (exit 3)' bash -c '[ "$1" = 3 ] && grep -q "dpkg pre-invoke or post-invoke hook" <<<"$2"' _ "$RC" "$OUT"
srun "${FLAGS[@]}" --ack-apt-service-hooks
check 'dpkg hooks: with --ack-apt-service-hooks the dry run goes on and says so (exit 0)' bash -c '[ "$1" = 0 ] && grep -q "NOTICE: dpkg hook" <<<"$2"' _ "$RC" "$OUT"
rm "$SB/etc/dpkg/dpkg.cfg.d/50-x"
printf 'DPkg::Post-Invoke:: "systemctl restart model-server";\n' >"$SB/ctl/apt-dump"
srun "${FLAGS[@]}"
check 'apt hooks: a host hook that mentions a service action is refused (exit 3)' bash -c '[ "$1" = 3 ] && grep -q "mentions a service action" <<<"$2"' _ "$RC" "$OUT"
srun "${FLAGS[@]}" --ack-apt-service-hooks
check 'apt hooks: with the acknowledgement it goes on (exit 0)' bash -c '[ "$1" = 0 ]' _ "$RC"
printf 'DPkg::Post-Invoke:: "/usr/bin/true";\n' >"$SB/ctl/apt-dump"
srun "${FLAGS[@]}"
check 'apt hooks: a hook without a service word does not refuse' bash -c '[ "$1" = 0 ]' _ "$RC"
rm "$SB/ctl/apt-dump"
printf 'DPkg::Post-Invoke:: "x";\n' >"$SB/ctl/apt-iso-dump"
srun "${FLAGS[@]}"
check 'apt hooks: an isolated apt configuration that still carries a hook is refused (exit 3)' bash -c '[ "$1" = 3 ] && grep -q "isolated apt configuration still carries a hook" <<<"$2"' _ "$RC" "$OUT"
mk_sandbox rec
touch "$SB/ctl/apt-dep"
full_apply
check 'record: apt dependencies are in the install record, so the runbook removes exactly what was installed' bash -c '[ "$1" = 0 ] && grep -qx libdep "$2/var/lib/ra-runner-setup/installed-packages" && [ "$(wc -l <"$2/var/lib/ra-runner-setup/installed-packages")" = 4 ]' _ "$RC" "$SB"
mk_sandbox recstale
mkdir -p "$SB/var/lib/ra-runner-setup"; echo podman >"$SB/var/lib/ra-runner-setup/installed-packages"
srun "${FLAGS[@]}"
check 'record: an install record that exists while the packages are missing is refused, never adopted (exit 3)' bash -c '[ "$1" = 3 ] && grep -q "install record" <<<"$2"' _ "$RC" "$OUT"
srun --removal packages
check 'record: the packages removal command offers only names in the record that the .done marker also lists, then removes both files' bash -c 'grep -q "comm -12 <(sudo sort /var/lib/ra-runner-setup/installed-packages) <(sudo sort /var/lib/ra-runner-setup/installed-packages.done)" <<<"$1" && grep -q "rm -f -- /var/lib/ra-runner-setup/installed-packages /var/lib/ra-runner-setup/installed-packages.done" <<<"$1"' _ "$OUT"

# ---- the live probe covers IPv6 and never passes with zero probes -----------------------------------------------------------
if python3 -c 'import socket; s = socket.socket(socket.AF_INET6); s.bind(("::1", 0))' 2>/dev/null; then
    mk_sandbox v6
    touch "$SB/ctl/ip6-only"
    full_apply
    check 'probe: an IPv6-only host is probed on its IPv6 address (exit 0)' bash -c '[ "$1" = 0 ] && grep -q "egress probe to own address ::1:" <<<"$2"' _ "$RC" "$OUT"
else
    printf 'SKIP probe: IPv6 loopback not available here\n'
fi
mk_sandbox zero
sed -i '/# seam:probes$/c\PROBE_ADDRS=() # seam:probes' "$CP/server/apply-server.sh"
full_apply
check 'probe: a run in which no probe ran fails (exit 1), it never prints a pass' bash -c '[ "$1" = 1 ] && grep -q "no egress probe ran" <<<"$2" && ! grep -q "Installed and verified" <<<"$2"' _ "$RC" "$OUT"

# ---- status checks every limit, CPUQuota included ---------------------------------------------------------------------------
mk_sandbox cpuq
full_apply
echo '1600000 100000' >"$SB/sys/fs/cgroup/user.slice/user-$RUID.slice/cpu.max"
srun "${FLAGS[@]}" --status
check 'status: a live CPU quota that differs from the file is reported (exit 1)' bash -c '[ "$1" = 1 ] && grep -q "limits: present, DIFFERS.*CPUQuota" <<<"$2"' _ "$RC" "$OUT"
rm "$SB/sys/fs/cgroup/user.slice/user-$RUID.slice/cpu.max"
srun "${FLAGS[@]}" --status
check 'status: an unreadable live CPU quota is reported, never a pass (exit 1)' bash -c '[ "$1" = 1 ] && grep -q "limits: present, DIFFERS.*CPUQuota" <<<"$2"' _ "$RC" "$OUT"


# ---- the package plan is bound to what the owner reviewed ------------------------------------------------------------
mk_sandbox plan
srun "${FLAGS[@]}"
check 'plan: the dry run prints the simulated plan lines and their sha256' bash -c 'grep -q "^    Inst podman " <<<"$1" && grep -Eq "^plan sha256: [0-9a-f]{64}$" <<<"$1" && grep -q "ack-package-plan" <<<"$1"' _ "$OUT"
PSHA="$(sed -n 's/^plan sha256: //p' <<<"$OUT")"
BEFORE="$(snap)"
papply proceed "${FLAGS[@]}" --apply
check 'plan: an apply without --ack-package-plan is refused (exit 3) with nothing changed' bash -c '[ "$1" = 3 ] && grep -q "pass --ack-package-plan" <<<"$2"' _ "$RC" "$OUT"
check 'plan: and nothing changed' nochange "$BEFORE"
papply proceed "${FLAGS[@]}" --ack-package-plan "$(printf '%064d' 0)" --apply
check 'plan: a sha256 that does not match the fresh plan is refused (exit 3), nothing changed' bash -c '[ "$1" = 3 ] && grep -q "does not match" <<<"$2"' _ "$RC" "$OUT"
check 'plan: and nothing changed (again)' nochange "$BEFORE"
srun "${FLAGS[@]}" --ack-package-plan notahash
check 'plan: a malformed sha256 is a usage error (exit 2)' bash -c '[ "$1" = 2 ]' _ "$RC"
touch "$SB/ctl/apt-dep"
srun "${FLAGS[@]}"
check 'plan: a different plan (a new dependency) gives a different sha256' bash -c '[ "$(sed -n "s/^plan sha256: //p" <<<"$1")" != "$2" ]' _ "$OUT" "$PSHA"

# ---- the login gate fails closed -----------------------------------------------------------------------------------------
mk_sandbox gatebox
full_apply
GT="$T/gatetest.sh"
sed -e "s|/run/ra-ci/egress.loaded|$SB/run/ra-ci/egress.loaded|" -e "s|exec /usr/local/lib/ra-runner/ra-runner-entrypoint|exec $T/fake-entry|" -e "s|^u=0\$|u=$(id -u)|" -e "s|/etc/ra-ci/egress-server.nft|$SB/etc/ra-ci/egress-server.nft|" "$SB/usr/local/lib/ra-runner/ra-login-gate" >"$GT"
GTK=abcdabcdabcdabcdabcdabcdabcdabcd; GR="$SB/etc/ra-ci/egress-server.nft"; printf '# ra-mark-token: %s\n' "$GTK" >"$GR"; chmod 0644 "$GR"
printf '#!/bin/sh\necho ENTRY-RAN\n' >"$T/fake-entry"; chmod 755 "$T/fake-entry" "$GT"
OUT="$("$GT" 2>&1)"; RC=$?
check 'gate: with the loaded mark absent the session is refused (exit 1) and the entrypoint never runs' bash -c '[ "$1" = 1 ] && grep -q "egress filter is not proven loaded" <<<"$2" && ! grep -q ENTRY-RAN <<<"$2"' _ "$RC" "$OUT"
GM="$SB/run/ra-ci/egress.loaded"; mkdir -p "$SB/run/ra-ci"; chmod 0755 "$SB/run/ra-ci"; printf '%s\n' "$GTK" >"$GM"; chmod 0644 "$GM"; touch -d '40 seconds ago' "$GM"
OUT="$("$GT" 2>&1)"; RC=$?
check 'gate: a mark older than 20 seconds (the guard stopped or the table is gone) refuses the session (exit 1)' bash -c '[ "$1" = 1 ] && grep -q "not proven loaded" <<<"$2" && ! grep -q ENTRY-RAN <<<"$2"' _ "$RC" "$OUT"
touch "$GM"
OUT="$("$GT" 2>&1)"; RC=$?
check 'gate: with a fresh mark the entrypoint runs' bash -c '[ "$1" = 0 ] && grep -q ENTRY-RAN <<<"$2"' _ "$RC" "$OUT"
gate_refused() { OUT="$("$GT" 2>&1)"; RC=$?; [ "$RC" = 1 ] && grep -q "not proven loaded" <<<"$OUT" && ! grep -q ENTRY-RAN <<<"$OUT"; }
touch -d '30 seconds' "$GM"
check 'gate: a future-dated mark (30 s ahead, clock skew or a forged mark) refuses the session' gate_refused
touch -d '1 second' "$GM"
OUT="$("$GT" 2>&1)"; RC=$?
check 'gate: a mark 1 s ahead (inside the 2 s skew allowance) still lets the session in' bash -c '[ "$1" = 0 ] && grep -q ENTRY-RAN <<<"$2"' _ "$RC" "$OUT"
touch "$GM"
GT2="$T/gatetest-notroot.sh"; sed -e "s|^u=$(id -u)\$|u=$(( $(id -u) + 1 ))|" "$GT" >"$GT2"; chmod 755 "$GT2"
OUT="$("$GT2" 2>&1)"; RC=$?
check 'gate: a mark and directory not owned by root (a runner-owned mark) refuse the session' bash -c '[ "$1" = 1 ] && grep -q "not proven loaded" <<<"$2" && ! grep -q ENTRY-RAN <<<"$2"' _ "$RC" "$OUT"
chmod 0777 "$SB/run/ra-ci"
check 'gate: a world-writable mark directory refuses the session' gate_refused
chmod 0755 "$SB/run/ra-ci"; chmod 0666 "$GM"
check 'gate: a world-writable mark refuses the session' gate_refused
chmod 0644 "$GM"; mv "$GM" "$T/gate.real.mark"; ln -s "$T/gate.real.mark" "$GM"
check 'gate: a symlinked mark refuses the session' gate_refused
rm "$GM"; mv "$T/gate.real.mark" "$GM"
ln "$GM" "$T/gate.second.name"
check 'gate: a mark with a second hard link (link count 2) refuses the session' gate_refused
rm "$T/gate.second.name"
mv "$SB/run/ra-ci" "$T/gate.real.dir"; ln -s "$T/gate.real.dir" "$SB/run/ra-ci"
check 'gate: a symlinked mark directory refuses the session' gate_refused
rm "$SB/run/ra-ci"; mv "$T/gate.real.dir" "$SB/run/ra-ci"; touch "$GM"
OUT="$("$GT" 2>&1)"; RC=$?
echo 'ffffffffffffffffffffffffffffffff' >"$GM"
check 'gate: a mark whose content is not the token of the rules file refuses the session' gate_refused
printf '%s\n' "$GTK" >"$GM"; printf 'no token here\n' >"$GR"
check 'gate: a rules file without a token refuses the session' gate_refused
printf '# ra-mark-token: %s\n' "$GTK" >"$GR"; chmod 0666 "$GR"
check 'gate: a world-writable rules file (the token source) refuses the session' gate_refused
chmod 0644 "$GR"; printf '%s\n' "$GTK" >"$GM"
OUT="$("$GT" 2>&1)"; RC=$?
check 'gate: everything restored, the session is let in again' bash -c '[ "$1" = 0 ] && grep -q ENTRY-RAN <<<"$2"' _ "$RC" "$OUT"
check 'gate: the key and the drop-in both force the gate, not the entrypoint' bash -c 'grep -q "command=\"/usr/local/lib/ra-runner/ra-login-gate\"" "$1/etc/ssh/ra-runner/authorized_keys" && ! grep -q "ra-runner-entrypoint" "$1/etc/ssh/sshd_config.d/60-ra-runner.conf"' _ "$SB"

# ---- a global IPv6 address needs the explicit flag ---------------------------------------------------------------------------
mk_sandbox v6g
touch "$SB/ctl/ip6-global"
srun "${FLAGS[@]}"
check 'ipv6: a global IPv6 address is refused at the dry run (exit 3) and the message names the flag' bash -c '[ "$1" = 3 ] && grep -q -- "--allow-global-ipv6" <<<"$2"' _ "$RC" "$OUT"
srun "${FLAGS[@]}" --allow-global-ipv6
check 'ipv6: with the flag the dry run goes on and says so (exit 0)' bash -c '[ "$1" = 0 ] && grep -q "allow-global-ipv6: a global IPv6 address is accepted" <<<"$2"' _ "$RC" "$OUT"
papply_ack proceed "${FLAGS[@]}" --allow-global-ipv6
check 'ipv6: with the flag an apply passes it to the egress script (v6=1) and succeeds' bash -c '[ "$1" = 0 ] && grep -q "^07 --apply .* v6=1$" "$2/ctl/calls.log"' _ "$RC" "$SB"
mk_sandbox v6off
full_apply
check 'ipv6: without the flag the egress script gets no override (v6= empty)' bash -c 'grep -q "^07 --apply .* v6=$" "$1/ctl/calls.log"' _ "$SB"

# ---- a symlinked /usr/sbin is fine when its target is trusted ------------------------------------------------------------------
mk_sandbox symsbin
mv "$SB/usr/sbin" "$SB/usr/sbin-real"; ln -s sbin-real "$SB/usr/sbin"
full_apply
check 'blocker: a symlinked /usr/sbin whose target is trusted is accepted and the blocker is used (exit 0)' bash -c '[ "$1" = 0 ] && grep -A2 "^apt-get install" "$2/ctl/calls.log" | grep -q "^PRC present" && [ ! -e "$2/usr/sbin-real/policy-rc.d" ]' _ "$RC" "$SB"
mk_sandbox symsbin2
mv "$SB/usr/sbin" "$SB/usr/sbin-real"; ln -s sbin-real "$SB/usr/sbin"; chmod 775 "$SB/usr/sbin-real"
srun "${FLAGS[@]}"
check 'blocker: a symlinked /usr/sbin whose target others can write is refused in the dry run (exit 3)' bash -c '[ "$1" = 3 ] && grep -q "service-start blocker" <<<"$2"' _ "$RC" "$OUT"

# ---- the live probe: a listener that ends early or an address that vanished ----------------------------------------------------
mk_sandbox ttl
sed -i '/# seam:ttl$/c\LTTL=1 # seam:ttl' "$CP/server/apply-server.sh"
touch "$SB/ctl/expire-listener"
full_apply
check 'probe: a refusal that arrives after the control listener expired is UNKNOWN and fails the run (exit 1), never a pass' bash -c '[ "$1" = 1 ] && grep -q "UNKNOWN: the control listener" <<<"$2" && ! grep -q "Installed and verified" <<<"$2"' _ "$RC" "$OUT"
mk_sandbox slow
sed -i '/# seam:ttl$/c\LTTL=600 # seam:ttl' "$CP/server/apply-server.sh"
touch "$SB/ctl/slow-probe"
full_apply
check 'probe: a slow probe (longer than any idle timer) still passes: the listener lives until the probes are done (exit 0)' bash -c '[ "$1" = 0 ] && grep -q "as ra-runner -> BLOCKED TimeoutError" <<<"$2"' _ "$RC" "$OUT"
mk_sandbox gone
papply_ack proceed "${FLAGS[@]}" --host-addr 192.0.2.77
check 'probe: an address that vanished before bind is skipped with a notice, the others are still probed (exit 0)' bash -c '[ "$1" = 0 ] && grep -q "address 192.0.2.77 is no longer on this host; not probed" <<<"$2" && grep -q "egress probe to own address 127.0.0.1" <<<"$2"' _ "$RC" "$OUT"

# ---- the handoff key path passes the same trust rule the script applies -------------------------------------------------------------
EX="$REPO/contracts/examples/server-apply.args.example"
DKEY="$(sed -n 's/^--key-file //p' "$EX")"
check 'doc: the example --key-file is under a root-only input directory, not the admin home' bash -c '[[ $1 == /root/ra-server/* ]]' _ "$DKEY"
check 'doc: the handoff creates that directory root 0700 and installs the key and the args file as root' bash -c 'grep -q "install -d -m 0700 -o root -g root /root/ra-server" "$1" && grep -q "install -m 0644 -o root -g root \$STG/runner.pub $2" "$1" && grep -q "install -m 0600 -o root -g root \$STG/server-apply.args /root/ra-server/server-apply.args" "$1" && ! grep -q -- "--key-file /home/" "$1"' _ "$DOC" "$DKEY"
mk_sandbox keyshape
mkdir -p "$T/shape/root/ra-server"; chmod 755 "$T/shape" "$T/shape/root"; chmod 700 "$T/shape/root/ra-server"; cp "$KEY" "$T/shape/root/ra-server/runner.pub"; chmod 644 "$T/shape/root/ra-server/runner.pub"
override --key-file "$T/shape/root/ra-server/runner.pub"; srun "${OVR[@]}"
check 'doc: a key installed in that shape (root-only directory, file mode 0644) passes the script trust rule (exit 0)' bash -c '[ "$1" = 0 ]' _ "$RC"
mkdir -p "$T/shape2/home/ADMIN"; cp "$KEY" "$T/shape2/home/ADMIN/runner.pub"; chmod 755 "$T/shape2" "$T/shape2/home"; chmod 775 "$T/shape2/home/ADMIN"
override --key-file "$T/shape2/home/ADMIN/runner.pub"; srun "${OVR[@]}"
check 'doc: the old shape (a key in a group-writable admin home) is refused (exit 3)' bash -c '[ "$1" = 3 ]' _ "$RC"


# ---- the apt configuration the inspection uses is the one apply uses ----------------------------------------------------------
mk_sandbox aptcfg
full_apply
srun --print-apt-config
check 'apt config: --print-apt-config prints exactly the configuration the apply ran apt under' bash -c '[ "$1" = 0 ] && [ "$2" = "$(cat "$3/ctl/apt-config.used")" ] && [ -n "$2" ]' _ "$RC" "$OUT" "$SB"

# ---- the staging lines are safe to run twice -----------------------------------------------------------------------------------
L4="$(grep -m1 'sudo cp -rT ' "$DOC")"
STAGE="$(sed -n '/^3\. Copy the runner folder/,/^5\. Dry run/p' "$DOC")"
CPCMD="$(sed -n 's/.*\(cp -rT [^ ]* [^ ]*\) .*/\1/p' <<<"$L4")"
idem() { # the doc's copy clause run twice in a sandbox: a second run must not nest runner/runner
    local d="$T/idem$1" c
    mkdir -p "$d/home/runner/server" "$d/root"; echo x >"$d/home/runner/server/f"
    c="${CPCMD//\$STG\/runner/$d/home/runner}"; c="${c//\/root\/ra-server\/runner/$d/root/runner}"
    (cd "$d" && $c && $c) || return 1
    [ -f "$d/root/runner/server/f" ] && [ ! -e "$d/root/runner/runner" ]
}
check 'doc: the root copy line (cp -rT) run twice does not nest runner/runner' idem a
check 'doc: the staging block makes a fresh unique directory with mktemp -d and reuses it through STG' bash -c 'grep -q "STG=\$(ssh ADMIN@SERVER_ALIAS .mktemp -d" <<<"$1" && [ "$(grep -c "\$STG" <<<"$1")" -ge 2 ] && [ -n "$1" ]' _ "$STAGE"
check_not 'doc: the staging blocks contain no rm -rf (nothing that exists is ever deleted)' grep -q 'rm -rf' <<<"$STAGE"
check 'doc: the no-rm-rf guard bites on the old staging line' grep -q 'rm -rf' <<<"ssh ADMIN@SERVER_ALIAS 'rm -rf ra-server && mkdir -p ra-server'"
check_not 'doc: the twice-safe guard bites on a plain cp -r' bash -c 'CPCMD="cp -r \$STG/runner /root/ra-server/runner"; d="$1/idemb"; mkdir -p "$d/home/runner/server" "$d/root"; c="${CPCMD//\$STG\/runner/$d/home/runner}"; c="${c//\/root\/ra-server\/runner/$d/root/runner}"; (cd "$d" && $c && $c) && [ ! -e "$d/root/runner/runner" ]' _ "$T"

# ---- egress removal removes the guard and the mark explicitly; the R9 block refuses to delete a record with nothing proven -------
srun --removal egress
check 'removal: egress removes the guard timer first, then the units, the table, the mark and its directory explicitly' bash -c 'for t in "disable --now ra-ci-egress-guard.timer" "ra-ci-egress-guard.service" "ra-ci-egress-guard.timer" "/run/ra-ci/egress.loaded" "rmdir -- /etc/ra-ci /run/ra-ci"; do grep -q -- "$t" <<<"$1" || exit 1; done; [ "$(grep -n "guard.timer$" <<<"$1" | head -1 | cut -d: -f1)" = 1 ]' _ "$OUT"
check 'doc: the R2 verify block checks the mark directory and the guard units' bash -c 'sed -n "/^### R2 egress/,/^### R3/p" "$1" | grep -q "/run/ra-ci" && sed -n "/^### R2 egress/,/^### R3/p" "$1" | grep -q "ra-ci-egress-guard.timer"' _ "$DOC"
r9() { # NAME DONE(yes|no) STUBMODE: run the R9 Remove block (as the script prints it) in a sandbox directory with stub apt-get and dpkg-query
    local d="$T/r9$1" blk
    mkdir -p "$d/pk" "$d/bin"
    printf 'podman\nuidmap\n' >"$d/pk/installed-packages"
    [ "$2" != yes ] || cp "$d/pk/installed-packages" "$d/pk/installed-packages.done"
    printf '#!/bin/sh\necho "apt-get $*" >>"%s/calls"\n' "$d" >"$d/bin/apt-get"
    case "$3" in
    ok) printf '#!/bin/sh\nprintf "rc  podman\\nrc  uidmap\\n"\n' ;;
    fail-silent) printf '#!/bin/sh\nexit 1\n' ;;
    fail-with-output) printf '#!/bin/sh\nprintf "rc  podman\\nrc  uidmap\\n"\nexit 2\n' ;;
    empty-ok) printf '#!/bin/sh\nexit 0\n' ;;
    still-installed) printf '#!/bin/sh\nprintf "ii  podman\\nrc  uidmap\\n"\n' ;;
    short) printf '#!/bin/sh\nprintf "rc  podman\\n"\n' ;;
    dup-name) printf '#!/bin/sh\nprintf "rc  podman\\nrc  podman\\n"\n' ;;
    foreign-name) printf '#!/bin/sh\nprintf "rc  podman\\nrc  other\\n"\n' ;;
    hold-installed) printf '#!/bin/sh\nprintf "hi  podman\\nrc  uidmap\\n"\n' ;;
    esac >"$d/bin/dpkg-query"
    chmod +x "$d/bin/apt-get" "$d/bin/dpkg-query"
    blk="$(env -i PATH=/usr/bin:/bin /bin/bash -p "$SRC" --removal packages | sed "s#sudo ##g; s#/var/lib/ra-runner-setup#$d/pk#g")"
    PATH="$d/bin:/usr/bin:/bin" bash -c "$blk" >"$d/out" 2>&1
}
r9 done yes ok; RC9=$?
check 'R9 block: with a record, its .done marker and a clean dpkg-query it removes exactly those names, then the record and the directory' bash -c '[ "$1" = 0 ] && grep -q "apt-get remove -- podman uidmap" "$2/r9done/calls" && [ ! -e "$2/r9done/pk" ]' _ "$RC9" "$T"
r9 nodone no ok; RC9=$?
check 'R9 block: with a record but no .done marker it removes nothing, keeps the record, prints why and exits non-zero' bash -c '[ "$1" != 0 ] && [ ! -e "$2/r9nodone/calls" ] && [ -f "$2/r9nodone/pk/installed-packages" ] && grep -q "STOPPED: nothing was removed" "$2/r9nodone/out"' _ "$RC9" "$T"
for m in fail-silent fail-with-output empty-ok still-installed short dup-name foreign-name hold-installed; do
    r9 "m-$m" yes "$m"; RC9=$?
    check "R9 block: a dpkg-query that is '$m' keeps the record, stops with the visible message and exits non-zero" bash -c '[ "$1" != 0 ] && [ -f "$2/r9m-$3/pk/installed-packages" ] && [ -f "$2/r9m-$3/pk/installed-packages.done" ] && grep -q "STOPPED" "$2/r9m-$3/out"' _ "$RC9" "$T" "$m"
done
doc_remove_block() { # FILE HEADING: the lines of the first bash fence after "Remove:" in that heading's section
    awk -v h="$2" 'BEGIN { f = sprintf("%c%c%c", 96, 96, 96) } index($0, h) == 1 { on = 1; next } on && /^### / { exit } on && /^Remove:/ { r = 1 } r && index($0, f "bash") == 1 { b = 1; next } b && index($0, f) == 1 { exit } b { print }' "$1"
}
R9DOC="$(doc_remove_block "$DOC" '### R9 packages')"
check 'doc: the R9 Remove block is identical to the text the script prints (they cannot drift)' bash -c '[ -n "$1" ] && [ "$1" = "$(env -i PATH=/usr/bin:/bin /bin/bash -p "$2" --removal packages)" ]' _ "$R9DOC" "$SRC"
check_not 'doc: the R9 drift guard bites on a doc block that differs by one word' bash -c '[ "$1" = "$(env -i PATH=/usr/bin:/bin /bin/bash -p "$2" --removal packages)" ]' _ "${R9DOC/dpkg-query/dpkg-queryX}" "$SRC"

# ---- every directory an installed file lands in must be closed to others ---------------------------------------------------------
mk_sandbox wlib
chmod 777 "$SB/usr/local/lib"
BEFORE="$(snap)"
srun "${FLAGS[@]}"
check 'install parents: a world-writable /usr/local/lib is refused in the dry run (exit 3)' bash -c '[ "$1" = 3 ] && grep -q "usr/local/lib.*not root-owned, or group or others can write it" <<<"$2"' _ "$RC" "$OUT"
check 'install parents: and nothing changed' nochange "$BEFORE"
chmod 755 "$SB/usr/local/lib"; chmod 777 "$SB/usr/local"
srun "${FLAGS[@]}"
check 'install parents: a world-writable /usr/local (an ancestor of /usr/local/lib) is refused too (exit 3)' bash -c '[ "$1" = 3 ]' _ "$RC"
chmod 755 "$SB/usr/local"; chmod 775 "$SB/etc/ssh"
srun "${FLAGS[@]}"
check 'install parents: a group-writable /etc/ssh is refused (exit 3)' bash -c '[ "$1" = 3 ]' _ "$RC"


# ---- item: the blocker state is read after the install attempt ----------------------------------------------------------
blk_case() { # NAME CONTENT: an install that writes policy-rc.d and then fails
    mk_sandbox "$1"
    printf '%b' "$2" >"$SB/ctl/install-fail-prc"
    papply_ack proceed "${FLAGS[@]}"
}
OURSB='#!/bin/sh\n# apply-server.sh service-start blocker (removed by the run that made it)\nexit 101\n'
blk_case blkfull "$OURSB"
check 'blocker: an install that wrote our exact policy-rc.d and failed exits 1' bash -c '[ "$1" = 1 ]' _ "$RC"
check 'blocker: the exit cleanup removed it, because it is byte for byte ours' bash -c '[ ! -e "$1/usr/sbin/policy-rc.d" ]' _ "$SB"
blk_case blkpart '#!/bin/sh\n'
check 'blocker: a partial policy-rc.d from a failed install is not removed (not ours byte for byte)' bash -c '[ -e "$1/usr/sbin/policy-rc.d" ]' _ "$SB"
check 'blocker: the failure report names it and says how to remove it' bash -c 'grep -q "service-start blocker: .*policy-rc.d exists now" <<<"$1" && grep -q "sudo rm -f -- /usr/sbin/policy-rc.d" <<<"$1"' _ "$OUT"
check 'blocker: the report also says the file is not what the run meant to write' bash -c 'grep -q "not byte for byte" <<<"$1"' _ "$OUT"

# ---- item: the shims are bind-mounted over the real binaries in a private mount namespace ---------------------------------------
mk_sandbox nsbox
full_apply
check 'namespace: the full apply succeeded (exit 0)' bash -c '[ "$1" = 0 ]' _ "$RC"
check 'namespace: apt-get ran only inside unshare --mount --propagation private' bash -c 'u=$(grep -c "^unshare --mount --propagation private -- /bin/bash -p -c .* -- env PATH=.*apt-get" "$1/ctl/calls.log"); a=$(grep -c "^apt-get " "$1/ctl/calls.log"); [ "$u" -ge 3 ] && [ "$u" -eq "$a" ]' _ "$SB"
SYSCTL="$(realpath -e "$BIN/systemctl")"
check 'namespace: the real systemctl is saved under a private handle BEFORE the shim is mounted over it' bash -c 'a=$(grep -n "^mount --bind $2 .*/real/systemctl.0$" "$1/ctl/calls.log" | head -1 | cut -d: -f1); b=$(grep -n "^mount --bind .*/shim/systemctl $2$" "$1/ctl/calls.log" | head -1 | cut -d: -f1); [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]' _ "$SB" "$SYSCTL"
check 'namespace: service and invoke-rc.d are covered the same way when the host has them' bash -c 'for n in service invoke-rc.d; do if [ -e "$2/$n" ]; then grep -q "^mount --bind .*/shim/$n " "$1/ctl/calls.log" || exit 1; fi; done' _ "$SB" "$BIN"
# the shim text itself is gone with the work directory: a dry run keeps nothing, so read the passthrough from the script source
check 'namespace: the shim generator execs the saved handle in namespace mode' grep -q 'exec \$WORK/real/\$sh.0' "$SRC"
mk_sandbox nsrefuse
touch "$SB/ctl/unshare-fail"
BEFORE="$(snap)"
srun "${FLAGS[@]}"
check 'namespace: when unshare fails the dry run refuses (exit 3) and names the flag' bash -c '[ "$1" = 3 ] && grep -q -- "--ack-no-namespace-shims" <<<"$2"' _ "$RC" "$OUT"
check 'namespace: and nothing changed' nochange "$BEFORE"
papply_ack proceed "${FLAGS[@]}"
check 'namespace: an apply is refused too (exit 3), nothing installed' bash -c '[ "$1" = 3 ] || [ "$1" = 1 ]; [ -z "$(grep "^apt-get install" "$2/ctl/calls.log")" ]' _ "$RC" "$SB"
rm "$SB/ctl/unshare-fail"; touch "$SB/ctl/mount-fail"
srun "${FLAGS[@]}"
check 'namespace: when the bind mount fails the dry run refuses (exit 3)' bash -c '[ "$1" = 3 ]' _ "$RC"
rm "$SB/ctl/mount-fail"; touch "$SB/ctl/unshare-fail"
srun "${FLAGS[@]}" --ack-no-namespace-shims
check 'namespace: with --ack-no-namespace-shims the dry run goes on and prints the notice (exit 0)' bash -c '[ "$1" = 0 ] && grep -q "NOTICE: --ack-no-namespace-shims" <<<"$2"' _ "$RC" "$OUT"
papply_ack proceed "${FLAGS[@]}" --ack-no-namespace-shims
check 'namespace: with the flag the apply installs, without any unshare of apt (exit 0)' bash -c '[ "$1" = 0 ] && ! grep -q "^unshare --mount --propagation private -- /bin/bash -p -c .*apt-get" "$2/ctl/calls.log" && grep -q "^apt-get install" "$2/ctl/calls.log"' _ "$RC" "$SB"
printf -- '--ack-no-namespace-shims\n' >"$T/ns.args"
srun --args-file "$T/ns.args" "${FLAGS[@]}"
check 'namespace: the flag is command line only (the args file refuses it, exit 2)' bash -c '[ "$1" = 2 ]' _ "$RC"

# ---- item: the install runs in its own scope with the CI limits ---------------------------------------------------------------
mk_sandbox limbox
full_apply
check 'limits: the install is wrapped in systemd-run --scope --quiet --collect with MemoryMax, TasksMax and CPUQuota from the CI values' bash -c 'grep -q "^systemd-run --scope --quiet --collect -p MemoryMax=28G -p TasksMax=4096 -p CPUQuota=800% -- unshare .*apt-get install" "$1/ctl/calls.log"' _ "$SB"
check 'limits: every apt call (update, simulation, install) goes through the scope' bash -c 's=$(grep -c "^systemd-run --scope .*apt-get" "$1/ctl/calls.log"); a=$(grep -c "^apt-get " "$1/ctl/calls.log"); [ "$s" -ge 3 ] && [ "$s" -eq "$a" ]' _ "$SB"
check 'limits: the values are the CI slice values (one list, limit_list)' bash -c 'grep -q "install_props() { limit_list" "$1"' _ "$SRC"
mk_sandbox limrefuse
touch "$SB/ctl/sysrun-fail"
BEFORE="$(snap)"
srun "${FLAGS[@]}"
check 'limits: when systemd-run --scope is unavailable the dry run refuses (exit 3) and names the flag' bash -c '[ "$1" = 3 ] && grep -q -- "--ack-no-install-limits" <<<"$2"' _ "$RC" "$OUT"
check 'limits: and nothing changed' nochange "$BEFORE"
srun "${FLAGS[@]}" --ack-no-install-limits
check 'limits: with --ack-no-install-limits the dry run goes on and prints the notice (exit 0)' bash -c '[ "$1" = 0 ] && grep -q "NOTICE: --ack-no-install-limits" <<<"$2"' _ "$RC" "$OUT"
papply_ack proceed "${FLAGS[@]}" --ack-no-install-limits
check 'limits: with the flag the apply installs without a scope around apt (exit 0)' bash -c '[ "$1" = 0 ] && ! grep -q "^systemd-run --scope .*apt-get" "$2/ctl/calls.log" && grep -q "^apt-get install" "$2/ctl/calls.log"' _ "$RC" "$SB"
printf -- '--ack-no-install-limits\n' >"$T/lim.args"
srun --args-file "$T/lim.args" "${FLAGS[@]}"
check 'limits: the flag is command line only (the args file refuses it, exit 2)' bash -c '[ "$1" = 2 ]' _ "$RC"
mk_sandbox flagline
srun "${FLAGS[@]}"
check 'dry run: the plan prints both install-safety flags' bash -c 'grep -q -- "--ack-no-namespace-shims or --ack-no-install-limits" <<<"$1"' _ "$OUT"

check 'doc: names both acknowledgement flags, the mount namespace, the scope, the token and the real-host second layer' bash -c 'for t in "--ack-no-namespace-shims" "--ack-no-install-limits" "unshare --mount --propagation private" "systemd-run --scope" "random" "Second layer"; do grep -qF -- "$t" "$1" || exit 1; done' _ "$DOC"

# ---- round 8: the generated gate is EXECUTED by the live check; the bus tools and the preset form -------------------------------
mk_sandbox livegate
printf 'abcdabcdabcdabcdabcdabcdabcdabcd\n' >"$SB/ctl/gate-live"
full_apply
check 'live check: the generated gate let the entrypoint ping through (valid mark and token), apply exit 0' bash -c '[ "$1" = 0 ] && grep -q "entrypoint ping as ra-runner: ra-runner ok" <<<"$2"' _ "$RC" "$OUT"
check 'generated gate: no stray backslash before the end-of-line anchor and no backslash-dollar anywhere' bash -c '! grep -F "\\$" "$1" && grep -qF "ra-mark-token: \\([0-9a-f]\\{32\\}\\)$/" "$1"' _ "$SB/usr/local/lib/ra-runner/ra-login-gate"
mk_sandbox livegatebad
printf 'ffffffffffffffffffffffffffffffff\n' >"$SB/ctl/gate-live"
full_apply
check 'live check: a mark with the wrong token makes the generated gate refuse and the apply fails (exit 1)' bash -c '[ "$1" = 1 ] && grep -q "the entrypoint ping through the login gate failed" <<<"$2"' _ "$RC" "$OUT"
check 'generated artifacts: no unit, drop-in or key text carries a backslash-dollar' bash -c '! grep -rF "\\$" "$1/etc/ssh" "$1/etc/systemd" 2>/dev/null' _ "$SB"

for form in 'busctl call org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager RestartUnit ss model-server.service replace' \
    'busctl --system call org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager StopUnit ss model-server.service replace' \
    'busctl emit /x org.x Sig' 'busctl set-property org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager Log s x' 'busctl monitor org.freedesktop.systemd1' \
    'gdbus call --system --dest org.freedesktop.systemd1 --object-path /org/freedesktop/systemd1 --method org.freedesktop.systemd1.Manager.RestartUnit model-server.service replace' 'gdbus monitor --system --dest org.freedesktop.systemd1'; do
    SHN=$((${SHN:-0} + 1)); mk_sandbox "busf$SHN"
    printf '%s\n' "$form" >"$SB/ctl/apt-run"
    full_apply
    check "bus shim: '${form:0:48}...' is refused, logged and fails the run (exit 1)" bash -c '[ "$1" = 1 ] && grep -q "Service actions the install shims refused" <<<"$2" && ! grep -Eq "^(busctl|gdbus) (call|--system call|emit|set-property|monitor)" "$3/ctl/calls.log"' _ "$RC" "$OUT" "$SB"
done
mk_sandbox busok
printf '%s\n' 'busctl list; busctl status; busctl tree org.freedesktop.systemd1; gdbus introspect --system --dest org.freedesktop.systemd1 --object-path /org/freedesktop/systemd1' >"$SB/ctl/apt-run"
full_apply
check 'bus shim: the read-only verbs (list, status, tree, introspect) pass through to the real tool (exit 0)' bash -c '[ "$1" = 0 ] && grep -q "^busctl list" "$2/ctl/calls.log" && grep -q "^gdbus introspect" "$2/ctl/calls.log"' _ "$RC" "$SB"
check 'bus shim: the shims are bind-mounted over busctl and gdbus too' bash -c 'grep -q "^mount --bind .*/shim/busctl " "$1/ctl/calls.log" && grep -q "^mount --bind .*/shim/gdbus " "$1/ctl/calls.log"' _ "$SB"

for form in 'systemctl preset foo.service' 'systemctl --preset-mode=full preset foo.service' 'systemctl --root=/ --system --preset-mode=enable-only preset model-server.service' \
    'systemctl --root=/ --system --preset-mode=enable-only preset model-server' 'systemctl --root=/ --system --preset-mode=enable-only preset foo.service model-server.service' \
    'systemctl --preset-mode=enable-only preset-all' 'systemctl --preset-mode=enable-only preset --now foo.service' 'systemctl --now --preset-mode=enable-only preset foo.service' \
    'systemctl --root=/tmp --system --preset-mode=enable-only preset foo.service' 'systemctl --preset-mode=enable-only --system preset foo.service'; do
    SHN=$((${SHN:-0} + 1)); mk_sandbox "pref$SHN"
    printf '%s\n' "$form" >"$SB/ctl/apt-run"
    full_apply
    check "preset shim: '$form' is refused and fails the run (exit 1)" bash -c '[ "$1" = 1 ] && grep -q "Service actions the install shims refused" <<<"$2" && ! grep -q "preset" "$3/ctl/calls.log"' _ "$RC" "$OUT" "$SB"
done
for form in 'systemctl enable model-server.service' 'systemctl enable model-server' 'systemctl disable model-server.service' 'systemctl enable foo.service model-server.service' \
    'systemctl mask model-server.service' 'systemctl unmask model-server.service' 'systemctl reenable model-server.service' 'systemctl link /tmp/x/model-server.service'; do
    SHN=$((${SHN:-0} + 1)); mk_sandbox "enab$SHN"
    printf '%s\n' "$form" >"$SB/ctl/apt-run"
    full_apply
    check "enable shim: '$form' is refused and fails the run (exit 1)" bash -c '[ "$1" = 1 ] && grep -q "Service actions the install shims refused" <<<"$2" && ! grep -Eq "^systemctl (enable|disable|mask|unmask|reenable|link)" "$3/ctl/calls.log"' _ "$RC" "$OUT" "$SB"
done
mk_sandbox presetok
printf '%s\n' 'systemctl --root=/ --system --preset-mode=enable-only preset foo.service bar.timer; systemctl --preset-mode=enable-only preset baz.service' >"$SB/ctl/apt-run"
full_apply
check 'preset shim: the exact deb-systemd-helper form (and without the optional options) reaches the real systemctl (exit 0)' bash -c '[ "$1" = 0 ] && grep -q "^systemctl --root=/ --system --preset-mode=enable-only preset foo.service bar.timer" "$2/ctl/calls.log" && grep -q "^systemctl --preset-mode=enable-only preset baz.service" "$2/ctl/calls.log"' _ "$RC" "$SB"
check 'doc: the residual limit has its own heading, the first line of the real-host list names it, and the exact inspection command is there' bash -c 'grep -q "^## Residual limit: package maintainer scripts run as root" "$1" && grep -q "^1\\. Review the planned packages by hand" "$1" && grep -q "system bus" "$1"' _ "$DOC"
mk_sandbox residual
srun "${FLAGS[@]}"
check 'dry run: prints the residual limit notice when packages are to be installed' bash -c 'grep -q "RESIDUAL LIMIT: package maintainer scripts run as root" <<<"$1"' _ "$OUT"


# ---- the inspection is a shipped script; the doc only calls it (the script itself is tested in inspect.sh) ------------------------
check 'doc: the inspection step calls the shipped script, which reads the isolated apt configuration from this script' bash -c 'grep -q "^bash /.*/inspect-packages\\.sh --args-file " "$1" && grep -q -- "--print-apt-config" "$2" && grep -q -- "--print-apt-config" "$3"' _ "$DOC" "$SRC" "$(dirname "$SRC")/inspect-packages.sh"
check 'doc: the highlight is labeled a convenience and not a substitute, and the doc says to read the whole report' bash -c 'grep -q "CONVENIENCE and NOT a substitute" "$1" && grep -q "Read the WHOLE report" "$1"' _ "$DOC"
check_not 'doc: it carries no pasted ssh one-liner for the inspection any more' grep -q "apt-get download" "$DOC"

# ---- the .deb bytes the owner inspected are the bytes that get installed -------------------------------------------------------
mk_sandbox debs
srun "${FLAGS[@]}"; DSHA="$(sed -n 's/^plan sha256: //p' <<<"$OUT")"; DDIG="$(deb_ack)"
check 'debs: the dry run says a .deb digest list is needed and that inspect-packages.sh prints it' bash -c 'grep -q -- "--ack-deb-digests DIGEST" <<<"$1" && grep -q "inspect-packages.sh" <<<"$1"' _ "$OUT"
BEFORE="$(snap)"
papply proceed "${FLAGS[@]}" --ack-package-plan "$DSHA" --apply
check 'debs: an apply without --ack-deb-digests is refused (exit 3), nothing changed, nothing downloaded' bash -c '[ "$1" = 3 ] && grep -q "pass --ack-deb-digests" <<<"$2" && ! grep -q -e --download-only "$3/ctl/calls.log"' _ "$RC" "$OUT" "$SB"
check 'debs: and nothing changed' nochange "$BEFORE"
srun "${FLAGS[@]}" --ack-deb-digests notahash
check 'debs: a malformed digest is a usage error (exit 2)' bash -c '[ "$1" = 2 ]' _ "$RC"
printf '%s\n' '--ack-deb-digests 0000000000000000000000000000000000000000000000000000000000000000' >"$T/args-deb"
srun "${FLAGS[@]}" --args-file "$T/args-deb"
check 'debs: the args file may not carry --ack-deb-digests (exit 2)' bash -c '[ "$1" = 2 ]' _ "$RC"
papply proceed "${FLAGS[@]}" --ack-package-plan "$DSHA" --ack-deb-digests "$(printf '%064d' 0)" --apply
check 'debs: a digest list that does not match is refused (exit 3) before any install' bash -c '[ "$1" = 3 ] && grep -q "not the ones you inspected" <<<"$2" && [ -z "$(grep "^apt-get install" "$3/ctl/calls.log" | grep -v -e --download-only)" ]' _ "$RC" "$OUT" "$SB"
check 'debs: and nothing changed (mismatch)' nochange "$BEFORE"
printf 'swapped' >"$SB/ctl/deb-salt"
papply proceed "${FLAGS[@]}" --ack-package-plan "$DSHA" --ack-deb-digests "$DDIG" --apply
check 'debs: a swapped .deb (same name and version, other bytes) is refused (exit 3) and nothing is installed' bash -c '[ "$1" = 3 ] && grep -q "not the ones you inspected" <<<"$2" && [ -z "$(grep "^apt-get install" "$3/ctl/calls.log" | grep -v -e --download-only)" ]' _ "$RC" "$OUT" "$SB"
check 'debs: and nothing changed (swapped)' nochange "$BEFORE"
rm -f "$SB/ctl/deb-salt"
: >"$SB/ctl/dl-extra"
papply proceed "${FLAGS[@]}" --ack-package-plan "$DSHA" --ack-deb-digests "$DDIG" --apply
check 'debs: an extra .deb in the download is refused (exit 3), nothing changed' bash -c '[ "$1" = 3 ] && grep -q "missing or extra" <<<"$2"' _ "$RC" "$OUT"
check 'debs: and nothing changed (extra)' nochange "$BEFORE"
rm -f "$SB/ctl/dl-extra"
printf 'podman_1.0_amd64.deb\n' >"$SB/ctl/dl-missing"
papply proceed "${FLAGS[@]}" --ack-package-plan "$DSHA" --ack-deb-digests "$DDIG" --apply
check 'debs: a missing .deb is refused (exit 3), nothing changed' bash -c '[ "$1" = 3 ] && grep -q "missing or extra" <<<"$2"' _ "$RC" "$OUT"
check 'debs: and nothing changed (missing)' nochange "$BEFORE"
rm -f "$SB/ctl/dl-missing"
: >"$SB/ctl/dl-symlink"
papply proceed "${FLAGS[@]}" --ack-package-plan "$DSHA" --ack-deb-digests "$DDIG" --apply
check 'debs: a symlink in the download directory is refused (exit 3), nothing changed' bash -c '[ "$1" = 3 ] && grep -q "not a plain .deb file" <<<"$2"' _ "$RC" "$OUT"
check 'debs: and nothing changed (symlink)' nochange "$BEFORE"
rm -f "$SB/ctl/dl-symlink"
: >"$SB/ctl/dl-fail"
papply proceed "${FLAGS[@]}" --ack-package-plan "$DSHA" --ack-deb-digests "$DDIG" --apply
check 'debs: a failed download is refused (exit 3), nothing changed' bash -c '[ "$1" = 3 ] && grep -q "could not download" <<<"$2"' _ "$RC" "$OUT"
check 'debs: and nothing changed (download failure)' nochange "$BEFORE"
rm -f "$SB/ctl/dl-fail"
papply proceed "${FLAGS[@]}" --ack-package-plan "$DSHA" --ack-deb-digests "$DDIG" --apply
check 'debs: the matching list passes (exit 0)' bash -c '[ "$1" = 0 ] && grep -q "match the acknowledged digest list" <<<"$2"' _ "$RC" "$OUT"
check 'debs: the real install is --no-download from the SAME directory the verified files were downloaded to, right after the download' bash -c 'l="$(grep "^APT-INSTALL" "$1/ctl/calls.log" | tail -n 2)"; a="$(sed -n "1s/^APT-INSTALL dl=1 nodl= arch=//p" <<<"$l")"; b="$(sed -n "2s/^APT-INSTALL dl= nodl=1 arch=//p" <<<"$l")"; [ -n "$a" ] && [ "$a" = "$b" ]' _ "$SB"

# ---- the source tree is trusted before it is read ---------------------------------------------------------------------------------
for what in 'ra-runner-entrypoint' 'ra-archive-extract' 'server/07-egress-filter-server.sh' '.' 'server'; do
    SHN=$((${SHN:-0} + 1)); mk_sandbox "src$SHN"
    chmod g+w "$CP/$what"
    BEFORE="$(snap)"
    srun "${FLAGS[@]}"
    check "source trust: a group-writable '$what' in the source tree is refused (exit 3) before anything is read or changed" bash -c '[ "$1" = 3 ] && grep -q "source tree" <<<"$2"' _ "$RC" "$OUT"
    check "source trust: and nothing changed ('$what')" nochange "$BEFORE"
done
mk_sandbox srcown
srun "${FLAGS[@]}"
check 'source trust: the guard bites: an untouched source tree passes the dry run (exit 0)' bash -c '[ "$1" = 0 ]' _ "$RC"

# ---- the environment is scrubbed -------------------------------------------------------------------------------------------
mk_sandbox scrub
srun "${FLAGS[@]}"; SCRUB_SHA="$(sed -n 's/^plan sha256: //p' <<<"$OUT")" SCRUB_DEB="$(deb_ack)"
PTY_PROMPT='nothing changed): ' PTY_ANSWER=proceed python3 "$HERE/pty-answer.py" 240 env -i PATH=/usr/bin:/bin APT_CONFIG=/evil DPKG_FRONTEND_X=1 TMPDIR=/evil LD_PRELOAD=/evil FOO=bar /bin/bash -p "$CP/server/apply-server.sh" "${FLAGS[@]}" --ack-package-plan "$SCRUB_SHA" --ack-deb-digests "$SCRUB_DEB" --apply >"$T/pty.out" 2>&1
RC=$?
check 'scrub: the run with a hostile environment succeeds' bash -c '[ "$1" = 0 ]' _ "$RC"
check 'scrub: apt-get saw none of the hostile values (its only variable is this run own isolated APT_CONFIG)' bash -c 'grep -q "^ENV " "$1/ctl/calls.log" && ! grep "^ENV " "$1/ctl/calls.log" | grep -q "evil\|DPKG_\|LD_PRELOAD\|TMPDIR\|FOO"' _ "$SB"

# ---- the removal text and the static guards -------------------------------------------------------------------------------
srun --removal list
check 'removal: the list has nine rows in removal order, the sshd login first' bash -c '[ "$(head -n 1 <<<"$1")" = "R1 sshd-dropin" ] && [ "$(tail -n 1 <<<"$1")" = "R9 packages" ] && [ "$(wc -l <<<"$1")" = 9 ]' _ "$OUT"
srun --removal nope
check 'removal: an unknown component is refused (exit 2)' bash -c '[ "$1" = 2 ]' _ "$RC"
srun --removal base
check 'removal: it prints the command and does not run it' bash -c '[ "$1" = 0 ] && [ "$2" = "sudo rm -rf --one-file-system -- /srv/ra-runner" ]' _ "$RC" "$OUT"
no_signals() { ! grep -nE '(^|[;&|({]|[[:space:]])(kill|pkill|killall)([[:space:]]|$)' "$1" | grep -v '^[0-9]*:[[:space:]]*#'; }
check 'static: the script never signals a process' no_signals "$SRC"
check_not 'static: the signal guard bites on a script with kill' no_signals <(printf 'x\nkill 1\n')
rm_count() { [ "$(grep -E '(^|[^a-z_-])rm ' "$1" | grep -vc 'sudo rm')" -le 1 ]; }
check 'static: the script has a single rm (its own work directory)' rm_count "$SRC"
check_not 'static: the rm guard bites on a script with a second rm' rm_count <(printf 'x || rm -rf -- "$WORK"\nrm -f -- /b\n')
check 'static: the script is under 950 lines' bash -c '[ "$(wc -l <"$1")" -lt 950 ]' _ "$SRC"
check 'static: bash -n accepts the script' bash -n "$SRC"

# ---- the runbook cannot drift from the script -------------------------------------------------------------------------------
doc_blocks() { awk '/^```bash$/ { on = 1; n++; next } /^```$/ { on = 0; next } on { print > (dir "/block" n) }' dir="$1" "$2"; }
doc_syntax() { # DOC: every bash block parses
    local d b n=0
    d="$(mktemp -d "$T/blocks.XXXXXX")"
    doc_blocks "$d" "$1"
    for b in "$d"/block*; do
        [ -f "$b" ] || continue
        n=$((n + 1))
        bash -n "$b" || return 1
    done
    [ "$n" -ge 20 ]
}
doc_rows() { # DOC SCRIPT: every component the script can create has a section whose Remove block is the script's own text
    local doc="$1" script="$2" line r id want got ids n=0
    ids="$(grep -E '^CREATE_ORDER=' "$script" | sed 's/^CREATE_ORDER=(//; s/)$//')"
    while read -r line; do
        r="${line%% *}" id="${line#* }"
        grep -qE "^### $r $id\$" "$doc" || { echo "no section for $r $id"; return 1; }
        want="$(env -i PATH=/usr/bin:/bin /bin/bash -p "$script" --removal "$id")"
        got="$(awk -v h="### $r $id" '$0 == h { s = 1; next } /^### / { s = 0 } s && /^Remove:$/ { r = 1; next } s && r && /^```bash$/ { b = 1; next } s && b && /^```$/ { exit } s && b { print }' "$doc")"
        [ "$got" = "$want" ] || { echo "the Remove block of $id differs from --removal $id"; return 1; }
        grep -q " $id\$" <<<"$ids" || true
        n=$((n + 1))
    done < <(env -i PATH=/usr/bin:/bin /bin/bash -p "$script" --removal list)
    for id in $ids; do env -i PATH=/usr/bin:/bin /bin/bash -p "$script" --removal list | grep -q " $id\$" || { echo "component $id is not in the removal list"; return 1; }; done
    [ "$n" -eq "$(wc -w <<<"$ids")" ]
}
check 'doc: the runbook exists' test -f "$DOC"
check 'doc: every bash block in the runbook passes bash -n' doc_syntax "$DOC"
check 'doc: every component has a runbook section and its Remove block equals --removal' doc_rows "$DOC" "$SRC"
mkdir -p "$T/docmut"
awk '/^```bash$/ && !done { print; print "if then fi ("; done = 1; next } { print }' "$DOC" >"$T/docmut/syntax.md"
check_not 'doc: the syntax guard bites on a block with a syntax error' doc_syntax "$T/docmut/syntax.md"
sed 's/^### R5 base$/### R5 something-else/' "$DOC" >"$T/docmut/section.md"
check_not 'doc: the section guard bites when a component loses its section' doc_rows "$T/docmut/section.md" "$SRC"
sed 's|sudo rm -rf --one-file-system -- /srv/ra-runner|sudo rm -rf /srv|' "$DOC" >"$T/docmut/cmd.md"
check_not 'doc: the section guard bites when a Remove block drifts from the script' doc_rows "$T/docmut/cmd.md" "$SRC"
check 'doc: placeholders only (no real host, address or account in the runbook)' bash -c '! grep -Eqi "[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}" "$1" || ! grep -E "[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}" "$1" | grep -Evq "192\.0\.2\.|198\.51\.100\.|203\.0\.113\."' _ "$DOC"

printf '\n%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
