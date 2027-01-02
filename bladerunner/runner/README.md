# Runner toolkit

Sanitized, profile-driven setup for a remote job runner laptop: an unprivileged account whose ssh key is
locked to one forced command (`ra-runner-entrypoint`) that runs jobs in a rootless podman container.
Jobs are reusable: each `run` removes its host-only command file when the container finishes, so the
same uploaded job ID can be run again.
No site value lives here: addresses, account names, hostnames, key file names, and image pins come from a
profile env file (`docs/deployment/runner-profile-keys.md`, example in `contracts/examples/runner.env.example`).

Status: production-active on a dedicated runner laptop (`laptop/` installers deployed and verified);
the co-located AI-server apply installer (`server/`) is implemented and tested via sandboxed stubs
(`tests/runner/server-apply.sh`, `tests/runner/inspect.sh`). Dry-run is the default; review the plan
before running `setup-all.sh --apply`.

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
the four below. There is no environment switch for tests: the suites run a private copy of the entrypoint with the
`# seam:` lines rewritten.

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

When dependencies are enabled (`DEPS=1` or `DEPS=2` on `run` or `run2`), phase 1 has network access. If
`package-lock.json` exists at the repository root or under `worker/`, it runs `npm ci --ignore-scripts`
using the matching copied `package.json` and lockfile. Phase 2 can then run `npm test` without network
access. Lifecycle scripts remain disabled during installation.

The `DEPS` flag on both `run` and `run2` accepts `0`, `1`, or `2` and fails closed with exit 2 on any other
value (older runners accepting only `0|1` likewise fail closed with exit 2 when sent `2`):

- `DEPS=0`: skip phase 1 and run phase 2 only.
- `DEPS=1`: phase 1 creates the venv, installs `requirements-dev.txt` (hash-pinned wheels), resolves and
  installs `[build-system]` requirements via `ra-build-requires`, and installs npm lockfiles where applicable;
  phase 2 runs an editable install (`uv pip install --no-build-isolation --no-deps --no-index -e .`) when
  `ra-build-requires --is-package` reports a Python package.
- `DEPS=2`: phase 1 creates the venv and installs `requirements-dev.txt` (and npm lockfiles where applicable)
  just like `DEPS=1`, but skips `ra-build-requires`; phase 2 skips the editable install unconditionally, even
  when the repository has `[build-system]`, `[project]`, or `setup.py`.

## Layout

| Path | What |
| --- | --- |
| `laptop/lib.sh` | shared helpers, strict profile reader, ufw rule parser, address checks |
| `laptop/00-bootstrap.sh` | base system, key-only sshd hardening first, firewall |
| `laptop/01-readonly-checks.sh` | read-only survey (no `--apply`) |
| `laptop/02-user-and-key.sh` | runner account, restricted key, sshd Match block |
| `laptop/03-packages.sh` | podman, uidmap, network helper |
| `tools.toml`, `ra-tools` | the one manifest of every tool in the image, and its reader (`docs/deployment/runner-tools.md`) |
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
| `profiles/Containerfile.*`, `laptop/11-install-profiles.sh` | the six `run2` profile images and the script that builds, installs and proves them |
| `DESIGN.md` | threat model and failure modes |
| `../../docs/architecture/runner-install-phase.md` | implemented Option A interim and Option B target for dependency installation |
| `../../tests/runner/run.sh` | tests (plain bash; stubs `sudo`; changes nothing); it also runs `profiles.sh` and `install-profiles.sh` |

## Image profiles: the `run2` verb (agent-47#60)

`run2 ID PROFILE CPUS MEM SECS DEPS B64` runs the same two phases as `run` (phase 1 with the network and no job
command, phase 2 with no network) in a per-profile image. `PROFILE` is exactly one of `py311 py312 py313 node
visual gyst-sec`; the entrypoint matches it as an exact string, refuses anything else with exit 2 before it looks at the
job, takes a lock, writes a file or calls podman, and never trusts the client's choice beyond that. The old `run`
verb is unchanged (a golden test pins its podman arguments).

| Profile | Image holds | Phase 1 installs | Phase 2 |
| --- | --- | --- | --- |
| `py311`, `py312`, `py313` | that one uv Python and the CI tools of `tools.toml` | `requirements-dev.txt` with hashes, wheels only, and build requirements | the project install, then the command |
| `node` | Node from the pinned node image, no Python | `npm ci --ignore-scripts` | the command |
| `visual` | Python 3.13, Node, Chromium and the `ra-chromium` wrapper (what `--visual` used) | both of the above | the command, with `RA_CHROMIUM` set |
| `gyst-sec` | Python 3.13 and the offline GYST security and lint toolset (`gitleaks`, `zizmor` with `ZIZMOR_OFFLINE=true`, `actionlint`, `shellcheck`, `shfmt`, `hadolint`, `yamllint`, `ruff`, `mypy`, `opa`, `tofu`, `tflint`); no Node or Chromium | `requirements-dev.txt` with hashes, wheels only, and build requirements (or skipped with `DEPS=0`; no editable install with `DEPS=2`) | the command under `--network none` |

The image of a profile is never named by the caller. `profiles/Containerfile.PROFILE` pins every base image by
digest (from `tools.toml`, checked in the build). `laptop/11-install-profiles.sh` copies the sources into a fresh
root-owned stage and builds each image from the stage AS ROOT into a root-owned image store
(`/var/lib/ra-runner/images`, 0755; always built, an existing tag is never trusted). It tags the image
`localhost/ra-runner-PROFILE:<16 hex of the hash of its Containerfile, tools.toml, ra-tools and ra-build-requires>`
and records tag AND the full image ID the build reported in the root-owned `/etc/ra-runner/profile-images` (one
`profile=tag <64 hex image ID>` line per profile). The installer refuses the tag if it resolves to a different ID
than its own build made. The entrypoint checks that file as a whole on every `run2` (trusted owner and mode, six
lines, no duplicate, each image name tied to its own profile, a 16 hex tag, a 64 hex ID) and runs the image BY ID
with `--pull=never`. A runner without that file refuses `run2` and keeps serving `run`.

The root-owned additional image store. The installer also writes the root-owned
`/etc/ra-runner/storage.conf` (the runner's own `graphroot` and `runroot`, read from the runner's `podman info`,
plus `additionalimagestores = ["/var/lib/ra-runner/images"]`). For `run2` only, the entrypoint sets
`CONTAINERS_STORAGE_CONF` to that file (after the same trust check as the profile list) and, before it starts
anything, runs `podman images --all --no-trunc --format '{{.ID}} {{.ReadOnly}}'` (`--all` also lists intermediate and dangling images, so a same-ID shadow in the runner's own store cannot hide; measured on podman 5.4.2 that it still prints the full `sha256:` ID and the ReadOnly column; ReadOnly is NOT a field of
`podman image inspect`: measured on podman 5.4.2 that template fails with "can't evaluate field ReadOnly"; the
`images` command prints one `sha256:<64 hex> <true|false>` line per image) and requires EXACTLY ONE line whose ID
(after removing the `sha256:` prefix) is the recorded ID and whose value is exactly `true`. podman reports an image
of an additional store as read-only. No line, two lines (the same ID also in the runner's own store, which lists it
as `false`) or any other value makes `run2` refuse (exit 2, no container, no job file). The environment of the caller is
cleared of `CONTAINERS_STORAGE_CONF` on every request, so a forged value never reaches podman. The old `run` verb
does not use this store or file.

The runner's own podman configuration cannot reach `run2`. The runner account can write
`~/.config/containers/containers.conf`, and podman applies it to every run (mounts, env, volumes, devices,
`cap_add`, sysctls, seccomp profile). Measured on podman 5.4.2 on a laptop: a user `containers.conf` (and a file under
`containers.conf.d`) with `mounts=[...]` IS applied to a created container; with `CONTAINERS_CONF` naming another file it
is NOT applied; `CONTAINERS_CONF_OVERRIDE` is applied even on top of `CONTAINERS_CONF`, so the entrypoint unsets it (and
the other `CONTAINERS_*` variables) on every request. For `run2` the entrypoint sets `CONTAINERS_CONF`,
`CONTAINERS_REGISTRIES_CONF` and `XDG_CONFIG_HOME` to root-owned files and an EMPTY root-owned directory that the installer
writes (`/etc/ra-runner/containers.conf`, `registries.conf`, `xdg-empty`), and refuses when any of them is missing, not
root-owned, writable by group or others, or (the directory) not empty. A real `podman run` with the minimal
configuration, the empty config home and the flags of the entrypoint worked on that laptop. Every security setting is
still an explicit flag (`--cap-drop ALL`, `--security-opt no-new-privileges`, `--read-only`, `--pids-limit`, the memory
and cpu limits, `--userns=keep-id`, the tmpfs mounts); none relies on a default of a configuration file.

podman itself cannot be substituted or redirected for `run2`. Every `run2` podman call is an absolute, root-owned binary
(`/usr/bin/podman` or `/bin/podman`; the file and every directory above it must be root-owned and closed; a symlink must
resolve to such a file), run as `env -i` with ONLY a fixed `PATH` (`/usr/bin:/bin`), `LANG=C`, the runner's `HOME` and
`/run/user/UID`, and the four root-owned configuration variables, plus `--remote=false`; every other variable of the caller
(`CONTAINER_HOST`, `CONTAINER_CONNECTION`, `DOCKER_*`, `LD_*`, `TMPDIR`, `XDG_*`) is dropped, and the entrypoint also
refuses when `podman info --format '{{.Host.ServiceIsRemote}}'` is not `false`. Measured on podman 5.4.2: with
`CONTAINER_HOST` pointing at a missing socket `podman images` fails to connect (remote mode); with `--remote=false` the
same call lists the local images and ignores the variable; `CONTAINER_CONNECTION=nosuch` fails the same way and
`--remote=false` overrides it. Measured helper lookup: with `PATH=/nonexistent` a `run --network pasta` fails
("could not find pasta") unless the root-owned `containers.conf` pins `helper_binaries_dir`; with the pin it works, so the
installer writes `helper_binaries_dir = ["/usr/libexec/podman", "/usr/lib/podman", "/usr/bin"]` (the list of the
entrypoint, which also checks that these directories are root-owned and closed). The old `run` verb is not changed at all:
it still runs `podman` through the inherited PATH and environment, as before this work (a test pins its environment).

The whole path of the image store is trusted, not only the directory. The installer checks every component from `/` to the
store, to `/etc/ra-runner` and to the lib folder (no symlink, root-owned, closed to group and others), creates missing
parents root-owned 0755 itself, refuses a pre-existing parent that fails, and checks the store path again after every
build. The entrypoint repeats the walk on every `run2` (the path resolves to itself, every component is root-owned and
closed) and requires `storage.conf` to name exactly that store, so a runner-writable parent cannot swap the store for
a symlink to a writable one.

The rollback never forces anything. A listing of the images that fails is never read as an empty list: a failed listing before a build refuses the build, and a failed listing after it ends the rollback with exit 5 (the new images are unknown and are said to be possibly left). It records the image IDs before and after each build (`podman images --all
--no-trunc`, as root, in the root store), so an image a build committed without a tag, or a build that died after the
commit, is found and removed; it removes only images that no container (any state, `podman ps -a --filter ancestor=ID`)
references, children first, never with `-f`. An image that is still there or in use gives exit 5 and is named.

What the offline tests prove and what they do not. The stubbed tests prove that the installer builds with
`--root` against the store path and never as the runner, that the store and the files are checked, that the
entrypoint passes the root-owned configuration to every podman call of `run2` (and to none of `run`), and that it
refuses `run2` unless the inspect answer is exactly `true`. They do not prove podman's own behavior. NOT verified on
a real host (and so this does NOT claim the residual is closed): that podman resolves the ID from the additional
store with the runner's configuration, that the `images` listing shows such an image as `true` (the output FORMAT was measured on a real podman 5.4.2, the
additional-store behavior was not), that rootless podman runs an image
from an additional store whose layers it cannot write, that a copy of the same ID in the runner's own store is
listed as a second, `false` line (the check relies on this), and that a real layer tree passes the full-depth
store check (a real base image may hold entries the check flags; the installer then refuses and names them).
The installer checks the store at full depth: nothing the runner could change (owned by the runner, writable by other,
or writable by a group of the runner), and ZERO sticky or world-writable directories, with no exemption. After each
build the installer, as root, clears the world-write and sticky bits (`chmod go-w,-t`) on every root-owned directory
of the store (`find -xdev -type d`, symlinks are never followed), then scans; a directory it could not clear (or a
file a process created there in between, which is runner-owned) refuses the install. Why that costs nothing at run
time: every container gets `--tmpfs /tmp` and `--tmpfs /scratch` (mode 1777) over the image, so the mode of a
layer's own `/tmp` never reaches a job. Measured on this laptop (podman 5.4.2): an image whose `/tmp` is mode 0755
runs under `--read-only --tmpfs /tmp:rw,nosuid,nodev,size=64m,mode=1777 --userns=keep-id --cap-drop ALL
--security-opt no-new-privileges`; `/tmp` is 1777 inside and a write there works. Residual, as defense in depth: a
read-only bind mount of the store for the runner (`mount --bind STORE STORE`, then `mount -o remount,ro,bind STORE`)
is still recommended; this script does not do it.

The installer is a root script and scrubs its own environment: the shebang is `bash -p`, a live run is refused unless
it is `bash -p` (or `--env-checked` says the caller scrubbed), aliases and shell functions are removed, `CONTAINER*`,
`DOCKER*`, `PODMAN*`, `BUILDAH*`, `LD_*`, `XDG_*` and similar variables are unset, and PATH is fixed to
`/usr/sbin:/usr/bin:/sbin:/bin` after every directory in it passed a root-owned, closed walk to `/`. podman is taken
from those directories only, resolved, and must itself be a root-owned regular file closed to group and others.
Invocation: `sudo env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin /bin/bash -p bladerunner/runner/laptop/11-install-profiles.sh --user RUNNER --apply`.

Why run2 does not give the runner a graph root of its own that cannot resolve the ID: rootless podman needs a
writable graph root to create containers and layers, so a root-owned empty graph root is not usable for running
jobs, and I did not adopt it (not proven on a real host). The protection is the `--all` single-match refusal
above: a same-ID image anywhere in the runner's own store, intermediate or not, adds a second line and refuses the
run. Until those are observed on a real host with the apply
script, treat the corruption of image layers by the runner account as a residual risk, narrowed but not closed.

`11-install-profiles.sh --user RUNNER [--apply]` (root) refuses a source path that has a symlink in any component
(it must be the resolved absolute path, checked before the copy and again after it) or is not root-owned and closed
to group and others (every directory up to `/`, `profiles/` and every file). It checks free disk space (the install
files, the filesystem that holds the image store, the build context), builds the images, smoke-checks them as the
runner through the additional store, installs the files, runs one real `run2` per profile through the installed
entrypoint (version, loopback only), checks that hostile profile names are refused and that the old verb still
works, and rolls everything back by itself when any step fails. The rollback proves each file restore by hash and
mode, puts every tag that existed before back on its old image ID (read back), removes the images this run made
and checks that they are gone. If any of that cannot be proved it exits 5, lists the leftover files and images and
keeps the backup for manual recovery. A failed cleanup of the backup or the stage after a verified install exits 4
(nothing is undone). It is a dry run without `--apply`. Rehearse it with `bash tests/runner/install-profiles.sh`
(a copy and a stub podman; no image is built).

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

Needs only bash and coreutils. `shellcheck` is not required; run it over `bladerunner/runner/` if you have it.

## Fixes from the security inspection

| Finding | State |
| --- | --- |
| 1 Critical: install phase has source and network | fixed interim: source read-only, command absent, npm scripts disabled, wheels only, project install moved to network-off phase; Option B tracked in `docs/architecture/runner-install-phase.md` |
| 2 Critical: unpinned images, Python, Chromium | fixed: digests, uv version, Python patch versions, Chromium, curl and git versions; no defaults; build fails unpinned |
| 3 High: `--ssh-port` never set sshd Port | fixed by removal (00 and 06): sshd stays on port 22 |
| 4 High: password ssh open until 06 | fixed: 00 refuses without a verified admin key, writes the key-only drop-in before ssh is installed, enabled or allowed through ufw |
| 5 High: 06 warned on a source mismatch | fixed: 06 stops (exit 3); broad ssh rules are deleted, other ssh rules refuse |
| 6 High: resolver and connector all-ports exceptions | fixed: resolver port 53 only; connector only as established replies from tcp source port 22 |
| minor: 99 deleted `20auto-upgrades` | fixed: never removed |
| minor: Chromium `--no-sandbox` | decided: kept, constrained to a no-network container, documented in `docs/architecture/runner-install-phase.md` |
