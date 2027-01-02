# Bladerunner

Bladerunner is the remote job execution subsystem of Project HITMAN. It consists of two tightly coupled halves:

1. **Client (`bladerunner/client/`):** `ra-remote`, `ra-remote-deny.template`, and `ra-remote-selftest`, run on a developer workstation to stage, verify, upload, and execute jobs on a remote runner host.
2. **Runner Runtime (`bladerunner/runner/`):** `ra-runner-entrypoint`, `ra-runner-sweep`, `ra-archive-extract`, `ra-build-requires`, `ra-tools`, `tools.toml`, `Containerfile.runner`, per-job `profiles/Containerfile.*`, and host installers under `laptop/` and `server/`.

For deep runtime internals, admission tables, and `run2` storage verification details, see [bladerunner/runner/README.md](runner/README.md) and [bladerunner/runner/DESIGN.md](runner/DESIGN.md).

## Client Usage (`bladerunner/client/ra-remote`)

Invoke `ra-remote` directly as an executable so its `#!/bin/bash -p` shebang enforces privileged mode (do not invoke it via `bash bladerunner/client/ra-remote` or `source`):

```bash
bladerunner/client/ra-remote [OPTIONS] WORKTREE -- COMMAND [ARG...]
```

### Common Options

| Option | Default | Description |
| --- | --- | --- |
| `--timeout SECS` | `3600` | Command timeout in seconds (`5..7200`). |
| `--cpus N` | `8` | Container CPU limit (`1..16`). |
| `--memory Ng` | `32g` | Container memory limit (`1g..64g`). |
| `--profile NAME` | *(none)* | Run via the `run2` verb in a fixed allowlisted profile (`py311`, `py312`, `py313`, `node`, `visual`, or `gyst-sec`). Cannot be combined with `--py` or `--visual`. |
| `--py V` | `3.13` | Python version (`3.11`, `3.12`, or `3.13`) for the legacy `run` verb. |
| `--visual` | off | Expose the container's Chromium wrapper (`RA_CHROMIUM`) on the legacy `run` verb. |
| `--no-deps` | off | Skip Phase 1 dependency installation (`DEPS=0`). Cannot be combined with `--no-editable`. |
| `--no-editable` | off | Install dependencies in Phase 1 without an editable project install (`DEPS=2`). Allowed with `--profile` (including `--profile node`). Cannot be combined with `--no-deps` or repeated (exit `2`). Older runners that only accept `DEPS` in `0\|1` fail closed with exit `2` (no retry, failover, or fallback to `DEPS=1`). |
| `--with-uncommitted` | off | Include dirty and untracked files (verified by inode, device, size, mtime, and SHA-256) in addition to committed `HEAD` blobs. |
| `--snapshot-only` | off | Stage locally, print the `.ra-remote-manifest`, and make no network connection. |
| `--plan` | off | Print what would be staged and executed without connecting. |
| `--fetch RELPATH` | *(none)* | Copy a result path (relative to worktree) back after execution; repeatable. |
| `--fetch-to DIR` | per-job dir | Destination directory for fetched files. |
| `--backend NAME` | ordered list | Force one backend from `~/.config/ra-remote/backends/` and disable failover. |
| `--wait SECS` | `0` | Wait up to `SECS` (`0..3600`) in bounded steps and retry from the first backend when every reachable backend answers busy (exit `75`) before a job begins (on preflight or after confirmed upload cleanup). Never retries after an upload succeeds or after `cleanup-failed`. |

### Maintenance Flags

- `--probe`: Read-only, data-free availability check (`exists 0000000000000000`, 8s timeout) across configured backends in order (or the single runner labeled `default`, or only `NAME` when combined with `--backend NAME`), without creating local state directories, staging files, or echoing remote output. Prints one sanitized line per backend (`backend=NAME state=ready`, `backend=NAME state=busy exit=75`, or `backend=NAME state=unreachable exit=CODE`) and exits `0` if any backend is ready, `75` if none are ready and at least one is busy, or `255` if none are reachable.
- `--check-deny`: Validate `/etc/ra-remote/deny` (or fallback) and print entry counts.
- `--check-allow`: Validate `/etc/ra-remote/allow` (or fallback) and print entry counts (including `allow_paths`).
- `--job-exists ID`: Query the runner and print `present` or `gone`.
- `--raw "REQUEST"`: Send one raw forced-command request with stdin closed.

### Exit Codes

| Exit Code | Meaning |
| --- | --- |
| `0` | Remote command succeeded. |
| `2` | Usage error or local policy refusal (privacy gate, untrusted path, invalid option, or invalid profile). |
| `75` | Runner busy (admission cap, active-job cap, aggregate byte cap, load guard, lock contention, or upload timeout). |
| `124` | Remote command timed out. |
| `255` | SSH transport failure (runner unreachable; check VPN or zero-trust overlay connectivity first). |
| Other | The remote command's own non-zero exit code. |

## Policy and Runtime Paths

### Workstation (`/etc/ra-remote` and `~/.config/ra-remote`)

- `/etc/ra-remote/deny` (required; created from `bladerunner/client/ra-remote-deny.template`): Blocks disallowed folders and private or unlisted repositories. Falls back to `~/.config/ra-remote/deny` with a warning only when the system file is absent.
- `/etc/ra-remote/allow`: Explicitly permits listed local worktrees or exact repositories to skip the anonymous GitHub visibility lookup (all other client and runner controls remain enforced). Falls back to `~/.config/ra-remote/allow-private` with a warning only when the system file is absent.
- `~/.config/ra-remote/backends/order` and `~/.config/ra-remote/backends/NAME`: Optional ordered multi-backend failover list (`host ALIAS`, `user ACCOUNT`, `key PATH`). When absent, `RA_RUNNER_HOST`, `RA_RUNNER_KEY`, and `RA_RUNNER_USER` configure a single runner.
- `RA_REMOTE_STATE`: Local staging, logs, and fetched results (default: `~/.local/state/ra-remote` or `$XDG_STATE_HOME/ra-remote`).

### Runner Host (`/etc/ra-runner` and `/srv/ra-runner`)

- `/etc/ra-runner.conf`: Root-owned host configuration (`RA_BASE`, `RA_IMAGE`, `RA_NET_MODE`, timeouts, and `get` byte caps).
- `/etc/ra-runner/admission.conf`: Root-owned, strictly parsed `KEY=VALUE` resource and upload admission limits (or `/etc/ra-runner/admission.defaults` marker).
- `/etc/ra-runner/profile-images`, `/etc/ra-runner/storage.conf`, `/etc/ra-runner/containers.conf`, `/etc/ra-runner/registries.conf`, and `/etc/ra-runner/xdg-empty`: Root-owned configuration and digest pins for `run2`.
- `/var/lib/ra-runner/images`: Root-owned read-only additional Podman image store for `run2` profiles.
- `/srv/ra-runner`: Per-job working directories, locks, and staging, cleaned up by `ra-runner-sweep`.

## Two-Phase Isolation and `run2` Profiles

Every Bladerunner job runs inside rootless Podman in two distinct phases:

1. **Phase 1 (Networked Dependency Install):** Has network access (constrained by host nftables egress rules) and mounts the source tree read-only. Installs hash-pinned Python wheels or runs `npm ci --ignore-scripts` into the job's dependency directory. Never executes the user's job command. Over the forced-command wire protocol (`run` and `run2`), `DEPS=1` is the default full dependency install, `DEPS=0` (`--no-deps`) skips Phase 1, and `DEPS=2` (`--no-editable`) installs dependencies without an editable install of the project itself (older runners that only accept `0|1` reject `DEPS=2` fail-closed with exit `2`).
2. **Phase 2 (Offline Execution):** Runs the job command with `--network none`, `--read-only`, `--cap-drop ALL`, `--security-opt no-new-privileges`, `--userns=keep-id`, and configured CPU, memory, PID, and tmpfs limits.

The `run2` verb selects one of six root-built, digest-pinned profile images (`py311`, `py312`, `py313`, `node`, `visual`, `gyst-sec`) built by `bladerunner/runner/laptop/11-install-profiles.sh` from `bladerunner/runner/profiles/Containerfile.*` and `bladerunner/runner/tools.toml`.

## Self-Test and Verification

Run the client self-test against a configured runner:

```bash
bladerunner/client/ra-remote-selftest
```

Run the offline runner unit and shell suites without modifying your host:

```bash
bash tests/runner/run.sh
python3 -I -m unittest tests/test_ra_build_requires.py
```
