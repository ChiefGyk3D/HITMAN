# Runner design

Opt-in. Nothing here runs until the owner completes the setup and approves the inspection record.

## What it is

A client tool on the main machine sends a filtered copy of one worktree to the runner laptop, runs one
command there in a rootless podman container, streams the output back, returns the exit code, and deletes
the job. The runner's ssh key is locked to a single forced command, `ra-runner-entrypoint`, which accepts
eight request shapes (`ping`, `put`, `run`, `get`, `exists`, `rm`, and the selftest-only `canary` and
`canary-rm`) and nothing else. Two phases per job: phase 1 installs hash-pinned development requirements
and restricted but deliberately unpinned build requirements into the job directory with network on. For a
repository with `package-lock.json` at its root or under `worker/`, phase 1 runs `npm ci --ignore-scripts`
against a copied `package.json` and lockfile, so the lockfile pins the install and no package lifecycle script
runs. Phase 2 runs the command with `--network none`. `--no-deps` skips
phase 1. The implemented interim and Option B target are documented in `docs/architecture/runner-install-phase.md`.

Limits per job (client defaults, adjustable): 8 CPUs, 32 GB memory (swap equal), 3600 s, and 4096 processes.
The runner defaults to a 1,024 MB per-job tmpfs, read-only root, all capabilities dropped, and
`no-new-privileges`. Admission defaults are 10 running jobs, 81,920 MB total requested memory including each
job's tmpfs, and 16 requested CPUs. A load guard is available and defaults off. The runner also requires 10 GB
free disk. The environment is a fixed list. No host variable is passed in; no secret exists on either side of
the boundary.

## Dynamic admission

`/etc/ra-runner/admission.conf` is the one admission settings file. It is root-owned and parsed as strict
`KEY=VALUE` data with no shell evaluation. The file and its resolved directory chain must be root-owned and
not group or other writable. A missing file refuses admission unless the installer-written
`/etc/ra-runner/admission.defaults` marker is present. The allowlisted settings are `RA_MAX_JOBS`,
`RA_MEM_BUDGET_MB`, `RA_CPU_BUDGET`, `RA_LOAD_GUARD`, and `RA_TMPFS_MB`. Defaults are 10, 81920, 16, 0,
and 1024 respectively. Upload admission uses three more keys of the same file: `RA_MAX_ACTIVE_JOBS` (32),
`RA_MAX_ACTIVE_BYTES` (85899345920) and `RA_UPLOAD_CLAIM_BYTES` (4294967296, the most one upload may
reserve). An upload that declares its tar size (`put ID TAR_BYTES`) reserves twice that size plus 64 MiB
instead of the ceiling, must send exactly that many bytes, and may extract only what its reservation has
left. A symlink in place of the configuration file is refused whether or not its target exists; only a
path with no entry at all counts as missing. README.md lists every range. The marker path is fixed, and the marker has the same root ownership, mode, symlink,
and trusted parent-chain requirements as the configuration file. A positive `RA_LOAD_GUARD` refuses
admission when the 1-minute load average exceeds the setting.

Admission accounting is serialized by one flock. Each admitted process atomically publishes a record with
its process identity, requested memory plus tmpfs, and requested CPUs. Under the lock, a new request prunes
records whose process is no longer the recorded process, totals the live records, and checks memory, CPU,
job-count, and load budgets. A budget refusal exits 75 with one content-free reason line.

## Threat model

Assets: the main machine (code, credentials, keys), the owner's accounts, the LAN. The runner holds nothing
of value: no secrets, no personal data, only copies of public code.

| Case | Control |
| --- | --- |
| Test code or a dependency turns hostile | Rootless container: no network in phase 2, no capabilities, read-only root, memory and pid limits. Phase 1 uses a fixed system-only PATH, isolated uv configuration, a scratch workdir (the job creates its manifest folder itself), and a freshly recreated dependency directory. It mounts source read-only without the command, disables npm lifecycle scripts, and accepts Python wheels only. Declared build requirements are restricted to PEP 508 names, extras, specifiers, and safe markers, but remain unpinned and unhashed by accepted design. They are installed as wheels in phase 1. The project build backend and wheel import-time code run with no network and no build isolation in phase 2. Phase 2 has no cache mount. Option B will remove source from the networked phase entirely. |
| The runner is fully compromised | Trust is one way. The main machine never accepts a connection from the runner, forwards no agent or port to it, and never mounts or pulls from it. Only stdout/stderr (control characters stripped) and allowlisted result files flow back. |
| The runner key is stolen | `restrict`, `from=` the connector address, forced command with strict character sets. It cannot open a shell, forward a port, or run an arbitrary command. Worst case: running jobs on the runner. |
| The read-only diagnostics key leaks | Forced command with seven argument-free subcommands; no shell, no forwarding; sudo allows exactly four read-only command lines. It exposes firewall rules, unit logs, policy state, and the source address of recent ssh logins. Revoke with `99-uninstall.sh --undo-claude-ro`. |
| A forged request escapes the job directory | Job ids are 16 hex characters; every path is built from the id, checked against the base directory and resolved. One Python 3.12-or-newer `tarfile` parser opens only uncompressed tar archives, applies the `data` filter, rejects trailing data, invalid headers, duplicate names, every link and special file, absolute and parent paths, long names, excessive members, setuid/setgid bits, and per-member or aggregate byte excess. It extracts with no-follow exclusive opens while counting bytes actually written, normalizes modes to 0644 or 0755, and never invokes GNU tar. Removal and the sweep act only on exact paths; staging is retained while its reservation lock is live or young. |
| The runner is a lateral-movement path on a shared VLAN | The nftables egress filter (07, recommended): no new connections from the runner account to private ranges, except the resolver on port 53 and the established ssh reply path to the connector. Network-side rules are suggestions for the owner and are applied by nothing here. |
| Hostile output | Display is filtered to printable text plus tab and newline; the full raw log goes to a local file. |

Out of scope: a kernel or CPU side-channel attack from a container on the same laptop.

## Placement

The laptop joins the VLAN that holds other hosts. It does not run the connector client; the main machine does,
and reaches the laptop through a connector in that VLAN, so the laptop sees ssh arriving from the connector's
address. `from=` in the runner key and the ufw rule use that address, never the main machine's own. A wrong
value locks the key out; recovery is at the laptop console. The connector's resources and policies are the
owner's to configure; no script touches them. With the lid closed (09) the laptop stays up; a reboot under
full-disk encryption leaves it offline until the passphrase is typed (so unattended reboots stay off).

## sshd baseline (script 00)

Root login off, key-only, only the admin and runner accounts may log in. The script refuses (exit 3) when the
admin account has no key, and writes the hardening before the ssh package is installed, the service enabled,
or the firewall rule added. sshd stays on port 22.

## Failure modes

| Failure | What happens |
| --- | --- |
| Runner down, asleep, unreachable | ssh exits 255 within 10 s; nothing was sent. The caller falls back to local and says so. An exit 255 before job start can also come from a down or stale client tunnel/connector (for example, Twingate), so verify tunnel/connector connectivity to that specific runner target before diagnosing the runner host, even if another homelab service responds. |
| Disk low | `put` and `run` refuse at under 10 GB free (exit 75); the 30-minute sweep removes anything older than 6 hours. |
| Hung job | Killed at the timeout (SIGTERM, then SIGKILL 30 s later), exit 124; the container is force-removed. Max 7200 s. |
| Partial sync | `put` streams no more than 2 GiB into a private staging path, validates and extracts there with one parser, then atomically renames it into `jobs`; other verbs cannot resolve an in-progress upload. The extractor requires Python 3.12 or newer and fails closed with one refusal line. |
| ssh drops mid-run | The client tries removal once; `rm` and the sweep finish the cleanup; the container ends at its timeout. |
| Runner busy | Dynamic admission refuses with exit 75 and identifies the memory, CPU, job-count, or load budget, a lock wait that ran out (`lock`), or an unreadable admission record whose process is still alive (`record`). CPU and memory requests must be canonical (`1` to `16`, `1g` to `64g`, no leading zero). An upload over the active-job or aggregate byte cap is refused the same way and names the cap. |
| Visual tests differ from CI | The image has Debian's Chromium and fonts. Treat a visual diff as a lead to confirm in CI (INFERRED risk). |

## Private work stays off the runner

Private repositories and private work folders must NOT be synced to the runner unless the owner decides the
runner is encrypted and trusted. The client refuses, before anything is sent, any worktree under a listed path,
with a listed repo or owner remote, or (strict mode, the default) whose remote is not reported public.
