# Runner toolkit

Sanitized, profile-driven setup for a remote job runner laptop: an unprivileged account whose ssh key is
locked to one forced command (`ra-runner-entrypoint`) that runs jobs in a rootless podman container.
Jobs are reusable: each `run` removes its host-only command file when the container finishes, so the
same uploaded job ID can be run again.
No site value lives here: addresses, account names, hostnames, key file names and image pins come from a
profile env file (`docs/runner-profile-keys.md`, example in `examples/runner.env.example`).

Status: source only. Nothing in this folder has been run against a machine. Do not run `setup-all.sh --apply`
until the open items below are decided.

## Admission settings

The installer writes `/etc/ra-runner/admission.conf`, a root-owned data file parsed strictly as `KEY=VALUE`
and never sourced as shell. Its settings and defaults are `RA_MAX_JOBS=10`, `RA_MEM_BUDGET_MB=81920`,
`RA_CPU_BUDGET=16`, `RA_LOAD_GUARD=0` (off), and `RA_TMPFS_MB=1024`. Memory admission counts requested job
memory plus the per-job tmpfs. Running-job records and all admission decisions are protected by one flock;
dead-process records are pruned before totals are calculated.

Uploads are admitted by the same file. Every key, its default and its accepted range:

| Key | Default | Range | Meaning |
| --- | --- | --- | --- |
| `RA_MAX_JOBS` | 10 | 1 to 100 | Jobs running at once. |
| `RA_MEM_BUDGET_MB` | 81920 | 1024 to 1048576 | Memory of all running jobs together. |
| `RA_CPU_BUDGET` | 16 | 1 to 1024 | CPUs of all running jobs together. |
| `RA_LOAD_GUARD` | 0 | 0 to 1000 | Refuse a run above this 1-minute load (0 is off). |
| `RA_TMPFS_MB` | 1024 | 1 to 65536 | Per-job scratch tmpfs. |
| `RA_MAX_ACTIVE_JOBS` | 32 | 1 to 1000 | Uploads in flight plus retained job directories. |
| `RA_MAX_ACTIVE_BYTES` | 85899345920 (80 GiB) | 134217728 to 1125899906842624 | Bytes of all job directories plus every upload reservation. |
| `RA_UPLOAD_CLAIM_BYTES` | 4294967296 (4 GiB) | 134217728 to 4294967296 | The most one upload may reserve (the ceiling). |

Unknown keys, duplicate keys, values that are not plain numbers and values outside the range are refused,
and the request fails with `refused: invalid admission config`. The per-job caps are fixed and are not
settings: a tar of at most 2 GiB and at most 2 GiB extracted.

How an upload is reserved: `put ID` reserves the ceiling, so the defaults admit ten uploads at once (ten
times 4 GiB is half of the 80 GiB aggregate cap; size the cap to the disk, 80 GiB suits a disk of 1 TB or
more). `put ID TAR_BYTES` declares the exact tar size; the upload must then send exactly that many bytes
and reserves only twice that size plus 64 MiB, so a 5 MB checkout holds about 74 MiB instead of 4 GiB. A
refused upload exits 75 and names the limit (`active-job cap` or `aggregate byte cap`). A run that cannot
take the admission lock within 10 seconds exits 75 with the reason `lock`.

A run names its CPUs and memory in canonical form only: `1` to `16` and `1g` to `64g`, with no leading
zero (`08`, `016` and `01g` are refused). Each running job has a record of four plain integers. A record
that cannot be read is removed only when no process stands behind it; while the process named by the
record is alive, new runs are refused with the reason `record` instead of guessing what it holds.

Older installs may still set `RA_MAX_ACTIVE_JOBS` and `RA_MAX_ACTIVE_BYTES` in `/etc/ra-runner.conf`; a key
in `admission.conf` wins.

These settings are read from `/etc/ra-runner.conf` only, never from the SSH or process environment (the entrypoint
clears them before sourcing the file): `RA_BASE`, `RA_IMAGE`, `RA_NET_MODE` (only `pasta` or
`slirp4netns:allow_host_loopback=false`), `RA_ARCHIVE_EXTRACT`, `RA_MAX_ACTIVE_JOBS`, `RA_MAX_ACTIVE_BYTES` and
the four below. The test harness alone may set them in the environment, through `RA_TEST_ALLOW_ENV=1`, which is
honored only for an entrypoint file the running user owns (the installed one is root-owned).

| Setting | Default | Range | Meaning |
| --- | --- | --- | --- |
| `RA_UPLOAD_IDLE_TIMEOUT` | 120 | 1 to 9999 seconds | An upload is cut off (exit 75, `busy`) after this long with no new data. Measured on system uptime, so a wall-clock change does not move it. |
| `RA_UPLOAD_TOTAL_TIMEOUT` | 7200 | 1 to 999999 seconds | Most time the upload may spend being read from the client, also when data keeps arriving. It bounds the read only: an upload that was fully read in time is still extracted and published after the deadline (the extractor has its own caps). Counted with the shell's `SECONDS`, which follows the wall clock (a clock step can move this bound; the idle bound still ends a stalled upload). |
| `RA_MAX_GET_BYTES` | 209715200 (200 MiB) | 1 and up | Largest result archive `get` sends. A larger result is refused (exit 2) before any byte is streamed; if the files grow while they are read, the stream stops with a nonzero exit. |
| `RA_GET_TIMEOUT` | 600 | 1 to 99999 seconds | Time limit for the whole of a `get`. |

`run`, `rm`, `get` and the sweep share one per-job lock (`locks/job-ID.lock`): `rm` and `get` are refused as
busy (exit 75) while a run holds the job, and the sweep skips it. A lock path that is a symlink is refused.

Uploads require procfs. The entrypoint measures upload progress from the reader's own `/proc/PID/io` read count
and the idle time from `/proc/uptime`, and there is no fallback for either: if `/proc/self/io` or `/proc/uptime`
is not readable by the runner user (a `hidepid` mount or a restricted `/proc`), every `put` is refused with
`refused: cannot measure upload progress` or `refused: cannot read system uptime`, before anything is reserved.
`ra-remote ping` shows `upload_progress=present` when both are readable and `upload_progress=missing` when not,
so check it after install. A start-time guard (the reader's start time is checked before it is signalled) prevents a recycled process id
from being signalled in the normal path. Residual: if the first stat read of the reader fails, no start time is
recorded (tracked in agent-47#44).

The entrypoint refuses the admission file unless it and every directory in its resolved parent chain are
root-owned and not group or other writable. A symlink in place of the file is refused, dangling or not,
before the defaults marker is considered. If the file is missing, admission fails closed unless the
installer-written `/etc/ra-runner/admission.defaults` marker is present; that marker records the deliberate
choice to use the compiled values above. The marker path is fixed, not selected from the environment. The
marker and every directory in its resolved parent chain must be root-owned and not group or other writable.

When dependencies are enabled, phase 1 has network access. If `package-lock.json` exists at the repository
root or under `worker/`, it runs `npm ci --ignore-scripts` using the matching copied `package.json` and
lockfile. Phase 2 can then run `npm test` without network access. Lifecycle scripts remain disabled during
installation.

## Layout

| Path | What |
| --- | --- |
| `laptop/lib.sh` | shared helpers, strict profile reader, ufw rule parser, address checks |
| `laptop/00-bootstrap.sh` | base system, key-only sshd hardening first, firewall |
| `laptop/01-readonly-checks.sh` | read-only survey (no `--apply`) |
| `laptop/02-user-and-key.sh` | runner account, restricted key, sshd Match block |
| `laptop/03-packages.sh` | podman, uidmap, network helper |
| `tools.toml`, `ra-tools` | the one manifest of every tool in the image, and its reader (docs/runner-tools.md) |
| `laptop/04-install-runner-tools.sh` | root-owned entrypoint and sweep, config, sweep timer, image pins |
| `laptop/05-build-image.sh` | rootless build with base images and selected direct packages pinned |
| `laptop/06-firewall.sh` | ssh from the connector only; stops on a session mismatch |
| `laptop/07-egress-filter.sh` | nftables egress filter, port-limited exceptions, `--print-rules` |
| `laptop/08-selftest-notes.sh` | prints the main-machine steps |
| `laptop/09-keep-awake.sh` | lid closed, no sleep, Wi-Fi power save off |
| `laptop/10-claude-readonly-account.sh`, `laptop/ra-claude-ro-entrypoint` | read-only diagnostics account |
| `laptop/99-uninstall.sh` | exact-path removal |
| `laptop/setup-all.sh` | the whole series, one confirmation |
| `ra-runner-entrypoint`, `ra-runner-sweep`, `Containerfile.runner` | the forced command, the sweeper, the image |
| `DESIGN.md` | threat model and failure modes |
| `../docs/runner-install-phase.md` | implemented Option A interim and Option B target for dependency installation |
| `../tests/runner/run.sh` | tests (plain bash; stubs `sudo`; changes nothing) |

## Conventions

Dry run by default, `--apply` to change, each change prints its exact command first. Exit codes: 0 ok,
1 a command failed, 2 usage error or bad pin or profile, 3 wrong user, precondition missing or refused for
safety, 4 declined or a check failed. `--profile FILE` or `RA_PROFILE_ENV=FILE` supplies the site values.

Without `--verify-sums`, step 04 reads the source folder again after it prints the hashes, so it refuses a
source that anyone but the installing admin or root could change: the folder, its `laptop` subfolder and the nine
files must be owned by the admin or root and not group or world writable, and so must every directory above the
folder up to `/` (a sticky world-writable directory such as `/tmp` counts only when the entry below it is owned
by the admin). The source path is resolved once. Use `--verify-sums` when the folder cannot meet this.

For an inspected install, pass `04-install-runner-tools.sh --verify-sums FILE`. The sha256sum-format
manifest must contain exactly these nine paths: `ra-runner-entrypoint`, `ra-runner-sweep`,
`ra-archive-extract`, `ra-build-requires`, `ra-tools`, `tools.toml`, `Containerfile.runner`, `laptop/lib.sh`, and
`laptop/05-build-image.sh`. The installer copies all nine through open descriptors into a private,
root-owned staging directory, verifies those copies, and installs or stages only those verified copies.

## Tests

```
bash tests/runner/run.sh
```

Needs only bash and coreutils. `shellcheck` is not required; run it over `runner/` if you have it.

## Fixes from the inspection (ai-hardening#13)

| Finding | State |
| --- | --- |
| 1 Critical: install phase has source and network | fixed interim: source read-only, command absent, npm scripts disabled, wheels only, project install moved to network-off phase; Option B tracked in `docs/runner-install-phase.md` |
| 2 Critical: unpinned images, Python, Chromium | fixed: digests, uv version, Python patch versions, Chromium, curl and git versions; no defaults; build fails unpinned |
| 3 High: `--ssh-port` never set sshd Port | fixed by removal (00 and 06): sshd stays on port 22 |
| 4 High: password ssh open until 06 | fixed: 00 refuses without a verified admin key, writes the key-only drop-in before ssh is installed, enabled or allowed through ufw |
| 5 High: 06 warned on a source mismatch | fixed: 06 stops (exit 3); broad ssh rules are deleted, other ssh rules refuse |
| 6 High: resolver and connector all-ports exceptions | fixed: resolver port 53 only; connector only as established replies from tcp source port 22 |
| minor: 99 deleted `20auto-upgrades` | fixed: never removed |
| minor: Chromium `--no-sandbox` | decided: kept, constrained to a no-network container, documented in `docs/runner-install-phase.md` |
