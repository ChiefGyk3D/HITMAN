# Build your own Bladerunner runner

A guide for contributors who want to add a runner. Placeholders only:
`RUNNER_HOST`, `RUNNER_USER`. Read the
[failure log](image-recipe-and-failure-log.md) first; it saves hours.

## What a runner is

A Bladerunner runner is a dedicated machine that runs test and lint jobs for
public repositories without trusting the job.

- **Rootless podman.** No daemon, no root.
- **Forced-command SSH account with no shell.** `RUNNER_USER` can only run the
  launcher; the SSH key cannot open a shell or forward ports.
- **Two-phase job.**
  1. Phase 1 has network. It installs hash-pinned wheels (and `npm ci`) into
     the job directory.
  2. Phase 2 runs the command with NO network, a read-only root filesystem and
     all capabilities dropped.
- **Per-job directory**, removed after the job.
- **Public-repositories-only guard:** the sender refuses a worktree whose git
  remote is not a `github.com` URL. That host check alone is insufficient. The
  sender must also check repository visibility anonymously, without credentials,
  and fail closed when visibility cannot be confirmed. Private repositories are
  refused.

## Build order

1. Prepare a dedicated machine or VM (apt-family Linux). Nothing else runs on it.
2. Install rootless podman and create `RUNNER_USER` with no login shell
   privileges beyond the forced command.
3. Install the launcher and archive extractor; set the extractor trailer limit
   to `21 * 512` bytes.
4. Build the image from `bladerunner/runner/Containerfile.runner` (or per-job `bladerunner/runner/profiles/Containerfile.*`) using `bladerunner/runner/laptop/05-build-image.sh` or `11-install-profiles.sh` (see the failure log for background).
5. Run the image acceptance checklist below.
6. Add the forced command to the account's `authorized_keys` with
   `restrict`, no pty, no forwarding.
7. Complete the client-side checks described under Probe.
8. Add a read-only diagnostics account and the stale job sweep.
9. Run a real suite end to end and record the time.

## Image acceptance checklist

Every item must pass before the image is used.

- [ ] `python3.11`, `python3.12`, `python3.13` are links in `/usr/local/bin`.
- [ ] A `python3` wrapper exists in `/usr/bin`.
- [ ] `npm` and `npx` are at `/usr/bin`.
- [ ] The build-requirements parser is in `/usr/local/bin`.
- [ ] `curl` and `git` are present.
- [ ] No `USER` line (image inspect shows an empty user).
- [ ] The cache mount is writable by the job user.
- [ ] The phase 1 workdir is a writable tmpfs path (`/scratch`).

## Probe

Use `bladerunner/client/ra-remote-selftest` and `bladerunner/client/ra-remote --raw ping` to verify the runner transport and admission checks, then run a real suite end to end through `bladerunner/client/ra-remote` on a throwaway checkout of a small public repository. Confirm these results:

- `python3` reports 3.13.x, `ruff` and `pytest` report their pinned versions from `bladerunner/runner/tools.toml`
  (2026-11-25 baseline: 3.13.18, 0.17.5, 9.2.0).
- Phase 1 exit code 0.
- Phase 2 exit code 0.

## Troubleshooting

### Connectivity and unreachable runner (check the tunnel/connector first)

When `ssh` exits `255`, a probe reports `unreachable`, or a run times out before
starting, check whether the client tunnel/connector (for example, Twingate) is
up and able to reach that specific runner target FIRST before diagnosing the
runner host (`sshd`, firewall, `ra-login-gate`, or suspend state).

- Do not assume the tunnel/connector route to the runner works solely because
  another LAN or homelab service is reachable; separate targets can use
  different connectors or resources.
- Verify tunnel client status on the host (never trust status checked inside a
  restricted tool sandbox). If the client reports online while connections still
  time out, restart the tunnel service before deep host probing.

| Error | Fix |
| --- | --- |
| ssh exits 255 / runner unreachable | Check the client tunnel/connector (for example, Twingate) for that specific target first, before inspecting `sshd`, firewall rules, or suspend state on the runner host |
| `No interpreter found at path /usr/local/bin/python3.13` | Link uv Pythons into `/usr/local/bin` (log 1) |
| `Failed to initialize cache at /cache/uv: Permission denied` | Remove the `USER` line (log 2) |
| `cp: cannot create regular file /scratch/manifests/...` | Phase 1 workdir `/scratch` (log 3) |
| `/usr/local/bin/ra-build-requires: No such file` | Copy the parser into the image (log 4) |
| `/usr/bin/npm: No such file` | Symlink npm and npx into `/usr/bin` (log 5) |
| No `python3` on a clean PATH | Add the `/usr/bin/python3` wrapper (log 6) |
| `usage error: trusted curl is not available` | Install curl (log 7) |
| Extractor refuses archive for trailing padding | `tar -b 1` on the sender, limit `21 * 512` (log 8) |
| Sender refuses the folder | Use a real GitHub clone (log 9) |

### Tar end padding

GNU tar can pad an archive with up to 10752 bytes at the end. The first
extractor limit was 10240 bytes, so some archives failed. Fix both sides: the
sender uses a one-block tar (`tar -C "$stage" -b 1 -cf -`), and the extractor
limit is `21 * 512`.

## DevSecOps design points

- **Least privilege.** No shell, no root, no capabilities, read-only root,
  rootless podman.
- **No secrets** in the image, the archive or the job environment.
- **Pinned dependencies.** Hash-pinned wheels; pinned uv and base image digests.
- **No network while the command runs.** Only phase 1 has network.
- **Sweep.** A timer removes stale job directories.
- **Read-only diagnostics account** for inspecting a failed run without write
  access.
- **Public-remote guard.** Private code never goes to the runner.
- **Record the proof.** Keep the probe in the build script so a regression
  fails the build.
