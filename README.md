# Bladerunner

Bladerunner is the family of self-hosted CI runners. This repository holds the
runner client: `client/ra-remote`, the command that asks a runner to take a job,
and `client/ra-remote-selftest`, its self-test.

## The client

`ra-remote` sends work to a self-hosted runner and returns the result. It runs
only the jobs it is allowed to run.

## The privacy gate and the allow file

Before a job leaves the machine, the client checks it against a privacy gate.
A repository passes only if GitHub reports it public, or if its exact slug is
named in the allow file. A repository with no git remote passes only if its
absolute path is named in the allow file. Anything else is refused, and a refused
job never reaches the runner. The allow file is local to each machine and is not
stored in this repository.

`client/ra-remote-deny.template` is the template for the deny file, which lists
what must never be sent to a runner. `ra-remote` refuses to run without a deny file.

The client reads its control files from fixed paths:

- `/etc/ra-remote/deny` and `/etc/ra-remote/allow` are read first.
- While a system file is absent, the client falls back to
  `~/.config/ra-remote/deny` or `~/.config/ra-remote/allow-private` and prints a warning.

There is no environment override for either control file. `~` in every path here is the
home directory from the account database for your uid (it must be an absolute directory
you own), never the `HOME` variable, so a caller cannot redirect the control files, the
backend list, the dev folders or a `~/` key path by setting `HOME`.

## Backends

By default the client uses one runner, set by `RA_RUNNER_HOST`, `RA_RUNNER_KEY` and
`RA_RUNNER_USER`. To use several runners in a fixed order, for example a primary and
a secondary, create the backend list. When the list exists, the three variables are
ignored.

- `~/.config/ra-remote/backends/order` names the backends, one per line, first is
  tried first (1 to 8 names of `a-z`, `0-9` and `-`).
- `~/.config/ra-remote/backends/NAME` is one profile per backend, three lines:

  ```
  host backend-a
  user runner-account
  key ~/.ssh/backend-a-key
  ```

  `host` is an ssh config alias, `user` an account name and `key` an absolute path
  (or `~/...`) to a private key with mode 600 or 400. The key must be a regular file
  you own, reached through no symbolic link and no `.` or `..` component. Every
  directory on the way is checked, and for a key under your home that includes the
  home directory itself: each must be owned by you (by you or root for keys outside
  your home) and not group- or world-writable unless sticky. The profile uses the
  same checks as the single runner.

  Every profile and the order file must be a regular file you own, mode 0600 or
  tighter. The directories above them (your home, `~/.config`, `~/.config/ra-remote`
  and the backend directory) must be owned by you and not group- or world-writable.
  Symbolic links are refused for the files; for those directories the owner and mode
  of what they point to are checked.

There is no environment override for the list, the profiles, the deny file, the
allow file or the dev folders (see the home directory note above). The privacy gate, deny file, allow file and dev
folder rules apply to every backend unchanged.

A job goes to the first backend that takes the upload. A backend controls its own exit
code and its own error text, so neither is trusted to say that nothing was kept. The
client therefore decides by what it did, not by what the backend said:

1. Before any source byte goes to a backend in the list, the client makes one data-free
   call (`exists JOB`, the call behind `--job-exists`). If it does not answer `gone`
   with exit 0 (255, 75, a timeout, anything else), nothing was sent to that backend
   and the job goes to the next one.
2. Once that preflight passed and the upload has started, an upload that ends in exit
   255 or 75 goes to the next backend only after the client removed the job directory
   and read back that it is gone. If that cleanup cannot be confirmed, the run stops
   with the upload's exit code, writes `cleanup-failed from=NAME` to the job log and
   does not send the source anywhere else.

Each backend is tried once. Once the upload has succeeded the job has begun and is never
sent again: any exit code from the run, including 255 and 75, is returned as is. No
health state is kept between jobs and nothing balances load.

`--backend NAME` forces one backend and never fails over. An unknown name, or
`--backend` with no list, refuses with exit 2 (a forced backend gets no preflight and
never fails over). The job log gets one line, `backend=NAME`, or `backend=NAME forced`.
A backend skipped before a failover is logged as `failover from=NAME exit=CODE`. Text a
backend prints is never written as is: control characters are removed and every line is
prefixed `remote: `, so it cannot forge `backend=`, `failover from=` or
`cleanup-failed from=` lines.

Known limit: ssh opens the key file by name when it connects, so a process of the same
user that can write the key's directory could swap the file between the client's checks
and that open. This is the same same-user limit the privacy gate already accepts; the
ancestor checks above remove every other writer.

## Worktrees and dev folders

The client sends only worktrees that lie strictly below one of the fixed dev
folders, after symlinks and `..` are resolved. Each folder must also be where its
name says: after resolution its path must equal its lexical path (with the account
home resolved), so no folder may be a symbolic link or lie below one:

- `~/.local/share/reach-around-dev`
- `~/.local/share/safo-dev/agents`
- `~/.local/share/chatty-kathy-dev`
- `~/.local/share/homelab-identity-dev`
- `~/.local/share/fafo-dev`

Each existing folder, and every folder above it up to and including the account home, must
be owned by you (or by root outside the home) and must not be world-writable. The sticky bit
gives no exemption here: a sticky folder (for example mode 1777 or 1770) is checked like any
other, because a sticky folder still lets another user add an entry of their own and swap it
for a symlink later. (Only the backend key and control-file checks described above accept
sticky folders, as before.) A group-writable folder is accepted only when you own it and
its group is your own user-private group. That means: the group is your primary group and is
named like your account; exactly one group entry has that gid and exactly one has that name;
no other account has it as its primary group (the group's member list does not show those, so
every passwd entry is checked); its member list holds at most you; and the folder has no
extended ACL (the group bit can be the ACL mask), checked with `getfacl` or, if that is
missing, a trailing `+` in `ls -ld`. All lookups use `getent` and fixed tools, never the
environment. If a lookup fails, is empty or looks truncated, or the ACL cannot be decided, the
folder is refused. Any other group-writable folder is refused. A refusal names the folder. This
stops another local user from swapping a checked folder for a symlink. A race by the same
user (swapping a path between the check and its use) is accepted under the existing
threat model, and no descriptor or inode binding is done.

A folder that does not exist is skipped. A folder that is a symbolic link, or lies below one, is refused with an error (the client stops; it does not skip, so tampering is not hidden). The client refuses to run if none of them exists.
There is no `RA_DEV_ROOT` override.

## Profiles

`--profile NAME` runs the job in a named profile. The only names are `py311`,
`py312`, `py313`, `node` and `visual`, matched exactly (no case folding, no
trimming). Any other value, including an empty, over-long, path-like or
control-character name, refuses with exit 2 before any connection, staging or
backend preflight. A profile already implies the Python version and the visual
setting, so `--profile` with `--py` or `--visual` also refuses with exit 2.

With a profile the client sends the `run2` request (`run2 ID PROFILE CPUS MEM
SECS DEPS CMD_B64`). Without one it sends the `run` request exactly as before.
A runner that does not know `run2` refuses it, so a job never silently runs
under the wrong profile. `--plan` prints the profile and leaves out `python=`
and `visual=` from the limits line, since the profile decides them. The job log
gets one line, `profile=NAME`, written before the upload so a failed upload
still records it.

## Troubleshooting

When `ra-remote` reports that a runner is unreachable or not answering, or exits
`255` before a job starts (or a direct SSH connectivity check times out), check
the local VPN, overlay tunnel, or zero-trust connector (such as Twingate,
Tailscale, or WireGuard) and the route to that specific runner target first,
before diagnosing the runner host (`sshd`, firewall rules, or suspend state):

- Do not assume the tunnel or connector route to a runner backend is healthy
  just because another network host or service responds. Separate targets can
  traverse different connectors, routes, or access policies.
- Check the tunnel client status directly on the client machine, not from inside
  a restricted sandbox where daemon sockets may be hidden.
- If the tunnel client reports online while SSH to the runner still times out,
  restart the tunnel client or service before deeper host debugging.

## Design notes

The design, the host inventory and the operating runbook are kept in private
notes and are not part of this repository. Ask the maintainer for them.

## Running the self-test

```sh
client/ra-remote-selftest
```

## License

Apache-2.0. See `LICENSE`. Security reports: see `SECURITY.md`.
