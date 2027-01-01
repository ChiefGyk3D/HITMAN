#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# 08-selftest-notes: print what to run on the MAIN machine to prove the runner works, and what a
# pass looks like. READ-ONLY; runs nothing remote.
#
# usage: 08-selftest-notes.sh [--profile FILE] [-h]
#
# Placeholders in angle brackets are values only you know; nothing here holds a real hostname,
# address or key. The only thing read locally is this laptop's PUBLIC ssh host key fingerprint, so
# you can compare it by eye on the main machine the first time you connect.

set -Eeuo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"

while [ $# -gt 0 ]; do
    case "$1" in
    --profile) need_value "$1" $#; PROFILE_FILE="$2"; shift 2 ;;
    -h | --help) echo "usage: $0 [--profile FILE]   (prints text; changes nothing)"; exit 0 ;;
    *) die "unknown argument: $1" 2 ;;
    esac
done
load_profile
RUNNER_NAME="$(prof RA_RUNNER_USER)"
[ -n "$RUNNER_NAME" ] || RUNNER_NAME="<RUNNER_ACCOUNT>"

banner "08 selftest notes" "nothing (prints commands)" "nothing to undo" "any user, on the laptop"

if [ -r /etc/ssh/ssh_host_ed25519_key.pub ] && command -v ssh-keygen >/dev/null 2>&1; then
    say "This laptop's ssh host key fingerprint (public). On the main machine, the fingerprint"
    say "you accept the first time must be exactly this one:"
    ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub | sed 's/^/  /'
    say ""
fi

cat <<EOF
ON THE MAIN MACHINE (not here). Replace the angle-bracket values.

A. ssh alias, one block in ~/.ssh/config (you pick <ALIAS>):

    Host <ALIAS>
        HostName <RUNNER_ADDRESS>
        User $RUNNER_NAME
        IdentityFile ~/.ssh/<RUNNER_KEY_FILE>
        IdentitiesOnly yes
        StrictHostKeyChecking yes

B. Accept the host key once, comparing against the fingerprint printed above:

    ssh-keyscan -t ed25519 <RUNNER_ADDRESS> 2>/dev/null | ssh-keygen -lf -

   If it matches, record it:

    ssh-keyscan -t ed25519 <RUNNER_ADDRESS> 2>/dev/null >> ~/.ssh/known_hosts

C. The three settings the tools read:

    export RA_RUNNER_HOST=<ALIAS> RA_RUNNER_KEY="\$HOME/.ssh/<RUNNER_KEY_FILE>" RA_RUNNER_USER=$RUNNER_NAME

D. Ping. A pass prints exactly these five kinds of lines:

    ra-remote --raw ping

    ra-runner ok
    free_gb=<a number, 10 or more>
    jobs=0
    image=present
    upload_progress=present

   image=missing means step 05 has not built the image. free_gb under 10 means jobs are refused.
   upload_progress=missing means the runner cannot read the procfs io file of its own process or the system uptime, so every
   upload is refused ("cannot measure upload progress"); fix procfs access (hidepid, a restricted /proc).

E. The self-test. A pass is every line PASS and a last line of this shape:

    ra-remote-selftest

    selftest: <N> passed, 0 failed

   Any FAIL line: stop and paste the whole output back to the lead.

   Its dynamic-admission check starts ten held jobs with --memory 4g --cpus 1. All ten must report
   admitted. An eleventh identical request must exit 75 and print exactly:

    busy: reason (jobs)

   The check then releases the ten jobs. No real job content may appear in the refusal line.

Exit codes you may see from ra-remote: 255 runner unreachable (nothing ran), 75 busy or disk low,
124 command timed out, 2 refused request.
EOF
say ""
say "Summary: printed commands only. Nothing was changed."
say "Undo: nothing to undo."
exit 0
