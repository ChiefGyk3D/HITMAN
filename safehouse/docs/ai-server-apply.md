# AI-server runner: apply and removal

Installs the remote runner on a host that already serves a model server and must keep serving it.
Placeholders: `ADMIN` (your admin account on the server) and `SERVER_ALIAS` (the server's ssh name).
The script is `bladerunner/runner/server/apply-server.sh`. This page is the handoff (what to run, in order) and the
removal runbook (how to take every component out again).

## What it does and what it never does

- Apply only. The dry run is the default. Apply needs a terminal and the typed word `proceed`.
- It never stops, restarts or signals the model server or any other service, never deletes anything it
  did not create seconds earlier, and has no journal, undo or rollback. The only things it removes are its own
  temporary work directory and its own service-start blocker (below).
- The ONE action on a running service is `systemctl reload ssh`. It is the last change of the apply (after
  `sshd -t`, and only after the egress filter is installed and verified), so the runner's login does not exist
  before the filter does. The dry run prints it. Nothing else is reloaded or restarted.
- While packages install, it places its own `/usr/sbin/policy-rc.d` (denies every service start), runs apt
  with a private apt configuration that leaves out the host's apt hooks, and removes the blocker afterwards.
  It refuses to run if a `policy-rc.d` already exists, or if a dpkg pre-invoke or post-invoke hook is set
  (dpkg cannot be isolated), or if a host apt hook mentions a service action. `--ack-apt-service-hooks` goes on
  anyway; use it only after reading those hooks. A private PATH directory holds `systemctl`, `service` and
  `invoke-rc.d` shims on an ALLOW list: `systemctl` passes only status, show, cat, is-active, is-enabled, is-failed,
  list-units, list-unit-files, list-dependencies, daemon-reload and enable or disable with no option at all (so never
  `--now`), and exactly `[--root=/] [--system] --preset-mode=enable-only preset UNIT...` (the first-install form of `deb-systemd-helper`; enable-only never starts anything) when no UNIT is a model server unit; `service` passes only `NAME status`; `invoke-rc.d` passes only `NAME status` and `--query`. Every other verb
  or flag form (a start, a restart, `disable --now`, an option before the verb, `--`) is refused and logged, which fails the
  run. A package whose scripts start a service therefore fails this install by design.
  A maintainer script that calls `/usr/bin/systemctl`, `/bin/systemctl`, `service` or `invoke-rc.d` by its absolute path is held too:
  apt and dpkg run inside a private mount namespace (`unshare --mount --propagation private`) in which the same shims are
  bind-mounted over the real binaries, after a private bind of each real binary has been saved for the shim's own passthrough.
  If the namespace or a bind mount cannot be set up, the apply refuses (exit 3, nothing changed) unless
  `--ack-no-namespace-shims` is given (command line only; the dry run prints it). Apt and dpkg also run in their own transient
  `systemd-run --scope` (not the model unit's cgroup) with `MemoryMax`, `TasksMax` and `CPUQuota` taken from the SAME values as the CI
  slice (one list in the script), so an install cannot starve the model server; without `systemd-run --scope` the apply refuses
  (exit 3) unless `--ack-no-install-limits` is given. The values are deliberately the CI ceilings: the install never needs more than
  a job. On the real host, watch the model unit's latency while the install runs (for example `journalctl -u UNIT -f` and a test
  request) to confirm it stays unaffected. Detection, not prevention: the model server's main pid,
  restart count and start time are recorded before and compared after the install and at the end of the run;
  any change fails the run.
- Each component is created only if it is absent. A component that already exists exactly as this
  script would create it is skipped. A component that exists in any other state is refused (exit 3,
  before any change): the script never adopts or modifies what it did not create.
- If a step fails it stops, reads the host, prints which of the components this run created exist now,
  with the runbook row (R1 to R9) and the exact removal command for each, and exits 1. It changes nothing else.
  The egress script it calls does not roll back either: it creates only (an existing file or table is refused,
  nothing is replaced or flushed) and reports.
- The sshd login is gated twice. The forced command is a small gate script (`ra-login-gate`) that refuses every
  session unless the liveness mark `/run/ra-ci/egress.loaded` (root-owned, one link, in a root-owned directory, with the content equal to the
  random token that each apply writes into the mark, the rules file and the unit texts) is younger than
  20 seconds. The boot unit `ra-ci-egress.service` is ordered before `ssh.service` and writes the first mark only after the rules
  loaded. A root timer, `ra-ci-egress-guard.timer` (every 5 seconds), runs `nft list table inet ra_ci_egress` as root and
  touches the mark only while the table with the runner's rule is there. So a failed load at boot, a table deleted by hand
  and a dead guard all lock the runner out (fail closed); the administrators' own logins are unaffected. The bounded
  window: after the table is deleted a runner login can still get in for up to 20 seconds (the age of the last mark); jobs
  already running are not stopped by the gate. The mark directory is created fresh (root, mode 0755) by the egress script; an
  existing one is accepted only if it is a real directory owned by root, closed to group and others, holding nothing but the
  script's own mark, and otherwise the apply refuses (exit 3) before it changes anything. The guard (every tick), the gate (every
  login) and the `--check` re-verify that the directory and the mark are not symlinks, are owned by root and have no group or
  other write bit, and any violation refuses fail closed. A mark dated in the future by more than 2 seconds is refused as clock
  skew.
- The order is: packages, account, linger, tools, base, key, limits, egress, then the sshd drop-in last.
  Every operator value, including the resolver, is checked by the egress script's own dry run before any
  change. The key file and the parameter file must be owned by root, not writable by group or others, with every
  directory above them root-owned and not writable by others and no symlinks; each is read once and the checks and
  the installed key come from that one copy.

| Row | Component | What it is |
| --- | --- | --- |
| R1 | sshd-dropin | `Match User ra-runner` drop-in with a forced command (created last, removed first) |
| R2 | egress | nft table `ra_ci_egress` (runner uid only) plus its persisted files and boot unit |
| R3 | limits | CPU and memory ceilings for the runner's user slice, bounded by this host |
| R4 | sshd-key | restricted `authorized_keys` file (`from=`, `command=`) |
| R5 | base | the runner's job directories under `/srv/ra-runner` |
| R6 | tools | entrypoint, archive extractor, login gate, host config and admission config |
| R7 | linger | the account's user manager (rootless podman needs it) |
| R8 | account | the fixed runner account `ra-runner` (shell `/bin/sh`, no password) |
| R9 | packages | podman, uidmap, passt and what apt pulls in with them (nftables must already be installed). The exact list is recorded in `/var/lib/ra-runner-setup/installed-packages` (root, mode 0600, written once before the install); a second file `installed-packages.done` is written only after the install and its post-checks passed. Both are read by the runbook and `--status` and never acted on by the script |

The account's shell is `/bin/sh`, not `nologin`: sshd runs a forced command through the account's login shell, so a
`nologin` shell would refuse every job. Login is still limited to the restricted key, the forced command and the
`Match` block (no tty, no forwarding).

Not done by this script: the container image build, the stale-job sweep timer, the per-job image profiles,
the real connector login test, and any model-server change.

## Handoff: run these in order

1. Read the files you are about to run as root: `bladerunner/runner/server/apply-server.sh`,
   `bladerunner/runner/server/07-egress-filter-server.sh`, `bladerunner/runner/ra-runner-entrypoint`, `bladerunner/runner/ra-archive-extract`.

2. On your machine, copy the example parameters and replace every value with your measured ones
   (host name, connector address, resolver, model-server unit, reserves, CI ceilings, admission numbers).
   Put the runner public key next to it as `runner.pub` (one line).

```bash
cp contracts/examples/server-apply.args.example server-apply.args
```

3. Copy the runner folder, the parameters and the key to your home on the server (a staging copy only, in a fresh
   directory that `mktemp -d` makes, so nothing that already exists is deleted or overwritten; the
   script refuses a key or parameter file that is not root-owned, so these copies are never used).

```bash
STG=$(ssh ADMIN@SERVER_ALIAS 'mktemp -d "$HOME/ra-server.XXXXXX"') && scp -r bladerunner/runner server-apply.args runner.pub "ADMIN@SERVER_ALIAS:$STG/"
```

4. Install everything the script reads under one root-only directory, `/root/ra-server` (root, mode 0700). The
   key and the parameter file must be owned by root, not writable by group or others, with every directory above
   them root-owned and not writable by others; this layout satisfies that and the example parameter file already
   points at `/root/ra-server/runner.pub`.

Run this in the same shell as step 3 (it reads the `STG` variable that step 3 set):

```bash
ssh -t ADMIN@SERVER_ALIAS "sudo install -d -m 0700 -o root -g root /root/ra-server && sudo cp -rT $STG/runner /root/ra-server/runner && sudo chown -R root:root /root/ra-server/runner && sudo install -m 0644 -o root -g root $STG/runner.pub /root/ra-server/runner.pub && sudo install -m 0600 -o root -g root $STG/server-apply.args /root/ra-server/server-apply.args"
```

5. Dry run. It reads the host, prints every component's state and the plan, and changes nothing.
   Fix anything it refuses (exit 2 or 3) and run it again. When packages are to be installed it prints the
   simulated apt plan and its sha256 (the `--ack-package-plan` argument) and says that the apply also needs `--ack-deb-digests`, which only the inspection script
   in the residual-limit section below can give you.

```bash
ssh -t ADMIN@SERVER_ALIAS \
  'sudo env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin /bin/bash -p \
  /root/ra-server/runner/server/apply-server.sh --args-file /root/ra-server/server-apply.args'
```

6. Review the package plan and the packages themselves: run the inspection script (step 1 of the residual-limit section below), read its whole
   report, then apply with the same line plus `--apply --ack-package-plan SHA256 --ack-deb-digests DIGEST`. SHA256 is the plan hash the dry run printed;
   DIGEST is the digest-list hash the inspection script printed for the exact `.deb` files it downloaded and you read (the last lines of its output give both
   arguments ready to paste). The apply refuses a plan that does not match a fresh simulation. Before it installs anything it downloads the same plan
   again under the same isolated apt configuration, hashes every file, and refuses (exit 3, nothing installed) if they do not hash to your list, if a file
   is missing or extra, or if the repository republished a version with other bytes since you read it. It then installs from exactly those verified files
   (`apt-get install --no-download` with the package archive directory locked to the verified directory), so the bytes you read are the bytes that run as root. It asks you to type `proceed`. If sshd has `Match` blocks this
   script did not write it refuses until you add `--ack-manual-connector-test` (then step 9 is the only
   proof of the login). If the host has apt or dpkg hooks that touch services it refuses until you add
   `--ack-apt-service-hooks`. If the host has a global IPv6 address it refuses until you add
   `--allow-global-ipv6` (see the IPv6 note below).

```bash
ssh -t ADMIN@SERVER_ALIAS \
  'sudo env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin /bin/bash -p \
  /root/ra-server/runner/server/apply-server.sh --args-file /root/ra-server/server-apply.args --apply --ack-package-plan SHA256 --ack-deb-digests DIGEST'
```

7. Read the live check it prints (entrypoint ping as the runner, the egress probe from the runner
   account to the host's own address with its control, the slice readback, and the model server
   unchanged). Quote it in the change record.

8. Check the state any time. It is read-only and exits 0 only when every component is present and
   matches. A failed read prints an error and exits non-zero, never an empty answer.

```bash
ssh -t ADMIN@SERVER_ALIAS \
  'sudo env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin /bin/bash -p \
  /root/ra-server/runner/server/apply-server.sh --args-file /root/ra-server/server-apply.args --status'
```

9. Prove the real login from the connector machine, with the runner key. Expect `ra-runner ok`.

```bash
ssh -i runner_key -o IdentitiesOnly=yes ra-runner@SERVER_ALIAS ping
```

## Residual limit: package maintainer scripts run as root

Package maintainer scripts run as root, and root can reach systemd over the system bus (for example `busctl call ... RestartUnit`)
without touching `systemctl`. The apply puts allow-list shims over `busctl` and `gdbus` as well (inside the same mount
namespace; only list, status, tree, introspect and get-property style reads pass), and a script can still speak D-Bus itself. This
cannot be fully closed in code without breaking legitimate installs. The only complete control is the reviewed plan
(`--ack-package-plan`, which pins exactly which packages install) plus reading the planned packages' scripts before you apply. A package
outside the podman, uidmap and passt closure must be reviewed by hand. Read the WHOLE report the inspection script writes (step 1 below), not a filtered view: a
maintainer script can reach the bus in ways no search pattern lists, and a highlight grep that finds nothing proves nothing. The dry run prints this limit
whenever packages are to be installed.

Real-host verification before the apply, in this order:

1. Review the planned packages by hand. This is the residual limit above, and no shim replaces it. The shipped script
   `bladerunner/runner/server/inspect-packages.sh` does the downloading and unpacking and writes ONE report for you to read in full. Run it ON THE SERVER as
   the unprivileged ADMIN (log in with `ssh -t ADMIN@SERVER_ALIAS`), never as root: the packages are untrusted input, and a hostile package must
   meet only an account with no privilege, a private directory under `~/ra-inspect`, file-size and CPU limits, a timeout, a free-space check and
   size caps that reject (never truncate) an oversized member, a link or a path that climbs out. The copy to run is the one in your
   staging directory `ra-server.RANDOM` that step 3 created (the root-owned copy under `/root/ra-server` is not readable by ADMIN):

```bash
bash /home/ADMIN/ra-server.RANDOM/runner/server/inspect-packages.sh --args-file /root/ra-server/server-apply.args
```

   It takes the plan from the SAME place the apply does: it runs the apply script's own dry run (through `sudo`, the only privileged step) and
   reads the package list and the sha256 from that output; it never makes a plan of its own. The script it runs under `sudo` is the fixed, root-owned
   `/root/ra-server/runner/server/apply-server.sh`; there is no option to name another, so a caller cannot get a different script run as root. It prints the sha256 it is bound to. Pass the one
   you acknowledged from the dry run, and it refuses if they differ:

```bash
bash /home/ADMIN/ra-server.RANDOM/runner/server/inspect-packages.sh --args-file /root/ra-server/server-apply.args --plan-sha SHA256
```

   It inspects exactly the packages and versions in that plan, dependencies and upgrades included, downloaded one at a time with the apply's isolated apt
   configuration (`--print-apt-config`) under a running size cap, and checks again after the download that the plan did not move. It hashes every
   downloaded `.deb`, writes the list (file name and sha256) into the report, and prints the sha256 of that list as the DIGEST for `--ack-deb-digests`
   together with the plan hash for `--ack-package-plan`: after you read the report, those two lines are what you paste into the apply. Archives are parsed
   with an exact validator (`python3 -I`, never text scraping); a member or link name with a space, newline, control byte or non-ASCII character is rejected, as is
   a link that leaves the tree, a member lying under an earlier symlink, a hard link or a device, and every unpacked path is checked again to stay inside
   the private directory. One running size total covers every archive of every package. The report (`~/ra-inspect/report.*.txt`,
   mode 0600) holds, per package: every file of the control directory except the checksum list, IN FULL; the full file list; the FULL text of
   every systemd, dbus, init and preset file; and the full text of every payload file that a maintainer script or unit names by absolute path (quoted paths and backslash-escaped spaces
   included). Every absolute path a script names that this package does not ship a file for is listed as UNRESOLVED REFERENCE, so nothing is skipped silently
   (most are system files; a path with a space can never resolve, because such a name is rejected). Read the WHOLE report, top to bottom, with a pager:

```bash
less -- /home/ADMIN/ra-inspect/report.TIMESTAMP.PID.txt
```

   A binary helper cannot be reviewed this way. Any shipped file that a script or unit names and that is not text is listed in the report with its type
   and sha256 and flagged NOT REVIEWABLE BY TEXT, and the script repeats the list at the end. Accept or reject each one by hand (or refuse the package);
   there is nothing in the report that tells you what it does. Everything shown or written passes through a filter that turns every byte except
   tab, newline and printable ASCII into `?`, so a package cannot send escape sequences (OSC 52 and the like) to your terminal.

   Read all of it and do not stop at a search hit: a script can reach systemd with a tool, a language or a spelling that no pattern knows
   (`busctl call ... RestartUnit ss 'model-server.service' 'replace'` has no `systemctl` in it). The script ends with a highlight of the lines that
   most often matter, computed inside it on the sanitized text. It is a CONVENIENCE and NOT a substitute for reading the whole report; an empty
   result proves nothing.

2. Second layer, already in place when you apply: the shims catch a maintainer script that finds `systemctl`, `service` or `invoke-rc.d` through PATH,
   the mount namespace extends them to absolute paths, and `busctl` and `gdbus` are shimmed too. The namespace is skipped under
   `--ack-no-namespace-shims`, and a script can still speak D-Bus itself, which is why step 1 is the one that counts.

IPv6 note: the egress filter drops the runner's traffic to this host's own addresses and the private ranges that it
was given, but its IPv6 coverage is narrower than IPv4. A host with a global IPv6 address is refused unless you pass
`--allow-global-ipv6`; by passing it you accept that a runner job may reach other hosts over IPv6 as it can over IPv4, and
that the live check probes only this host's own addresses.

Detection stays as well: the model server's main pid, restart count and start time are compared after the install and at the end.

## If the apply stops

Read the `STOPPED` block at the end of the output. This script rolled back and removed nothing. The block
lists the components this run created or began to create (a component is listed before its attempt, so a
half-made one is not missed) and says, from a fresh read of the host, whether each exists now. Run `--status`
to see the real state, fix the cause, and either run the apply again (components that match are skipped) or
remove what exists with the commands below, in row order. If a component exists but differs, the apply
refuses it by name; remove it with its row.

If `/usr/sbin/policy-rc.d` is named in the `STOPPED` block as existing, it came from this run's install of the service-start
blocker (a failed `install` can leave it behind, whole or partial). It is removed automatically when it is byte for byte what this
run wrote; otherwise read it, then remove it with `sudo rm -f -- /usr/sbin/policy-rc.d` before anything else installs packages.

An sshd drop-in that fails `sshd -t` does not affect the running sshd, but sshd would not restart
cleanly with it in place. Remove it first (R1) before you do anything else with sshd.

## Removal runbook

Remove in row order, R1 first (the login goes first, then the filter). Every row has a check, the removal commands, and a verify command.
The commands are exactly what `apply-server.sh --removal ID` prints and what the failure report shows.
Stop after any row you want to keep (for example keep the packages).

Check first, once, before R1: no CI job may be running, and the model server stays as it is.

```bash
ssh ADMIN@SERVER_ALIAS 'ps -u ra-runner -o pid,etime,args'
```

Expect only the user manager or nothing. A running podman or entrypoint process is a job: wait for
it to finish, or ask the sender to stop it. Run each row's commands on the server (`ssh -t ADMIN@SERVER_ALIAS`).

### R1 sshd-dropin

Check first: keep a second ssh session open to the server while you do this. This is the one row that reloads sshd.

Remove:

```bash
sudo rm -f -- /etc/ssh/sshd_config.d/60-ra-runner.conf
sudo sshd -t
sudo systemctl reload ssh
```

Verify:

```bash
sudo sshd -T -C user=ra-runner,host=x,addr=192.0.2.1 | grep -i -e forcecommand -e authorizedkeysfile
```

Expect `forcecommand none` and the default `authorizedkeysfile`.

### R2 egress

Check first: R1 is done (the login is gone) and the runner has no job running (above). The filter only applies to the runner uid.
The commands remove the guard timer first (so nothing touches the mark again), then the boot unit, the table, all unit and
rules files and the mark itself. `disable --now` does not run a stop hook for a unit that never started, so the mark and its
directory are removed explicitly, not left to the unit.

Remove:

```bash
sudo systemctl disable --now ra-ci-egress-guard.timer
sudo systemctl disable --now ra-ci-egress.service
sudo nft delete table inet ra_ci_egress
sudo rm -f -- /etc/systemd/system/ra-ci-egress.service /etc/systemd/system/ra-ci-egress-guard.service /etc/systemd/system/ra-ci-egress-guard.timer /etc/ra-ci/egress-server.nft /etc/ra-ci/egress-server.nft.ref /run/ra-ci/egress.loaded
sudo rmdir -- /etc/ra-ci /run/ra-ci
sudo systemctl daemon-reload
```

Verify:

```bash
if sudo nft list tables | grep -q ra_ci_egress; then echo STILL-PRESENT; else echo ok; fi
systemctl list-unit-files 'ra-ci-egress*'
ls /etc/ra-ci /run/ra-ci /etc/systemd/system/ra-ci-egress.service /etc/systemd/system/ra-ci-egress-guard.service /etc/systemd/system/ra-ci-egress-guard.timer
```

Expect `ok`, "0 unit files listed" and "No such file" errors for every path.

### R3 limits

Check first: do this before R8 (it needs the account to find the slice). R1 and R2 are done.

Remove:

```bash
sudo rm -f -- "/etc/systemd/system/user-$(id -u ra-runner).slice.d/50-ra-ci.conf"
sudo rmdir -- "/etc/systemd/system/user-$(id -u ra-runner).slice.d"
sudo systemctl daemon-reload
```

Verify:

```bash
systemctl show -p MemoryMax -p CPUWeight "user-$(id -u ra-runner).slice"
```

Expect `MemoryMax=infinity` and `CPUWeight=` the system default.

### R4 sshd-key

Check first: R1 is done, so no login uses this file.

Remove:

```bash
sudo rm -f -- /etc/ssh/ra-runner/authorized_keys
sudo rmdir -- /etc/ssh/ra-runner
```

Verify:

```bash
ls /etc/ssh/ra-runner
```

Expect "No such file or directory".

### R5 base

Check first: no job is running (above). This deletes the runner's job and cache directories.

Remove:

```bash
sudo rm -rf --one-file-system -- /srv/ra-runner
```

Verify:

```bash
ls /srv/ra-runner
```

Expect "No such file or directory".

### R6 tools

Check first: R1 and R4 are done, so nothing can start the entrypoint.

Remove:

```bash
sudo rm -f -- /usr/local/lib/ra-runner/ra-runner-entrypoint /usr/local/lib/ra-runner/ra-archive-extract /usr/local/lib/ra-runner/ra-login-gate /etc/ra-runner.conf /etc/ra-runner/admission.conf /etc/ra-runner/admission.defaults
sudo rmdir -- /usr/local/lib/ra-runner /etc/ra-runner
```

Verify:

```bash
ls /usr/local/lib/ra-runner /etc/ra-runner /etc/ra-runner.conf
```

Expect three "No such file or directory" errors.

### R7 linger

Check first: nothing else on the host relies on this account's user manager.

Remove:

```bash
sudo loginctl disable-linger ra-runner
```

Verify:

```bash
ls /var/lib/systemd/linger/ra-runner
```

Expect "No such file or directory".

### R8 account

Check first: no process runs as `ra-runner` (above). This deletes the account's home, which holds its rootless
podman storage and any image built there. Row R3 comes first.

Remove:

```bash
sudo loginctl terminate-user ra-runner
sudo deluser --remove-home -- ra-runner
```

Verify:

```bash
getent passwd ra-runner; grep ra-runner /etc/subuid /etc/subgid
```

Expect no output from either command.

### R9 packages

Check first: the removal below offers only the names that are in the record AND in the `.done` marker (written only
after the install finished and its post-checks passed). A record without a `.done` marker is a candidate list from a run that
failed, not proof that this run installed them (a name may have been installed by someone else since). For such a record the
removal command does nothing: the list is empty, it stops with a non-zero status and keeps the record. Read this, decide by
hand, and remove only packages you can show were not there before:

```bash
sudo ls -l /var/lib/ra-runner-setup
for p in $(sudo cat /var/lib/ra-runner-setup/installed-packages); do printf '%s: ' "$p"; dpkg -s "$p" 2>/dev/null | sed -n 's/^Status: //p'; if apt-mark showmanual | grep -qx "$p"; then echo manual; else echo auto; fi; done
```

Packages that other software needs would be removed too: read the simulation first.

```bash
sudo apt-get -s remove -- $(sudo comm -12 <(sudo sort /var/lib/ra-runner-setup/installed-packages) <(sudo sort /var/lib/ra-runner-setup/installed-packages.done))
```

The next block is one command: it deletes the record only after the removal worked and `dpkg-query` itself ran successfully, listed every requested package name exactly once (and no other name), and showed none of them with the installed state (`ii`, `hi` and the like). A repeated name is not enough to stand in for a missing one. A failing `dpkg-query`, an empty answer or a missing name stops with a visible message and keeps the record.

Remove:

```bash
list="$(sudo comm -12 <(sudo sort /var/lib/ra-runner-setup/installed-packages) <(sudo sort /var/lib/ra-runner-setup/installed-packages.done))" && [ -n "$list" ] && sudo apt-get remove -- $list \
  && out="$(dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' -- $list)" && [ -n "$out" ] \
  && awk -v w="$list" 'BEGIN { n = split(w, a, " "); for (i = 1; i <= n; i++) want[a[i]] = 1 } !($2 in want) || seen[$2]++ || substr($1, 2, 1) == "i" { bad = 1 } { got++ } END { exit (bad || got != n) }' <<<"$out" \
  && sudo rm -f -- /var/lib/ra-runner-setup/installed-packages /var/lib/ra-runner-setup/installed-packages.done && sudo rmdir -- /var/lib/ra-runner-setup \
  || { echo 'STOPPED: nothing was removed, or a step failed, and the record is kept. Read the check of row R9 in safehouse/docs/ai-server-apply.md'; false; }
```

Verify:

```bash
ls /var/lib/ra-runner-setup
dpkg-query -W -f='${Status}\n' podman uidmap passt
```

Expect "No such file or directory" and `deinstall ok config-files` or "no packages found" for each package removed.
