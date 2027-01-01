# Troubleshooting

Common operational issues when running Bladerunner jobs and how to resolve them cleanly.

## 1. SSH Exit `255` or Unreachable Runner (Check VPN / Zero-Trust Overlay First)

When `ra-remote` exits `255`, reports `unreachable`, or times out before the job starts, verify your client VPN or zero-trust overlay (for example, Twingate) for that specific runner target **before** debugging `sshd`, UFW/nftables rules, `ra-login-gate`, or host suspend state.

- **Check status on the host, never inside a restricted tool sandbox:** A sandboxed shell often cannot reach the overlay daemon socket and may falsely report the client as `not-running`.
- **Do not infer route health from another service:** Reachability to a different LAN or homelab service does not prove that the overlay connector or resource serving the runner host is healthy.
- **Online-but-timing-out state:** If the overlay client reports online on the host while SSH connections to the runner still time out, restart the overlay client service (for example, `sudo systemctl restart twingate`) and retest `ra-remote --raw ping` before deeper host diagnostics.

## 2. `BypassSandbox` and `TRUSTED_PATH` Permission Refusals

`bladerunner/client/ra-remote` and the runner-side scripts perform strict ancestor directory trust walks (`TRUSTED_PATH`) up to `/` on policy files (`/etc/ra-remote/deny`, `/etc/ra-remote/allow`), state directories (`RA_REMOTE_STATE`), and runner configuration (`/etc/ra-runner/*`).

### Common Causes and Fixes

- **Group- or world-writable ancestor directory:** Every directory from `/` down to a root-owned policy file must be owned by `root` and have no group or world write bits (`0755` or stricter, such as `0700` for `/root/ra-server`). Fix permissions on the offending directory rather than loosening any check.
- **Symlink in path:** Symlinks in policy file paths or state directories are refused fail-closed. Use canonical real paths.
- **Sandboxed execution environments:** If you invoke `ra-remote` from an AI agent or containerized command sandbox that restricts access to `/etc/ra-remote`, `~/.ssh`, or the overlay network socket, `ra-remote` will fail its `TRUSTED_PATH` or SSH transport check. Run `ra-remote` directly on the host (or with sandbox bypass enabled only for the single command that needs host SSH and `/etc/ra-remote` access).
- **Non-privileged shell invocation:** `ra-remote` requires `#!/bin/bash -p` (privileged mode) and refuses execution via `bash bladerunner/client/ra-remote` or `source`. Invoke it directly as an executable:
  ```bash
  bladerunner/client/ra-remote --plan /path/to/worktree -- pytest -q
  ```

## 3. Tar Archive End Padding, Sparse Files, and Declared Upload Size Mismatches

The runner's `ra-archive-extract` helper uses a strict Python `tarfile` reader that rejects malformed, oversized, or unexpectedly padded uploads.

### Tar End Padding

- GNU `tar` uses a 20-block (`10240`-byte) default blocking factor and can pad the end of an archive with up to `10752` bytes (`21 * 512`).
- `ra-remote` sends archives with a single-block factor (`tar -b 1 -cf -`), and `ra-archive-extract` enforces `MAX_TRAILING_BYTES = 21 * 512`.
- If a custom sender fails with a trailing-padding refusal, pass `-b 1` to GNU `tar`.

### Sparse Files and Special Entries

- `ra-remote` stages only regular files (`100644` or `100755`) from committed `HEAD` blobs (plus verified regular files under `--with-uncommitted`).
- Symlinks, submodules, FIFOs, device nodes, hard links, paths containing `..`, and paths with control characters are refused fail-closed before upload. Remove or exclude non-regular files from the staged tree (or via `RA_EXTRA_EXCLUDES`) rather than bypassing extraction checks.

### Declared Upload Size Mismatches (`put ID TAR_BYTES`)

- When a client uses `put ID TAR_BYTES` to reserve exact disk space (`2 * TAR_BYTES + 64 MiB` instead of the `4 GiB` ceiling), the runner requires the uploaded stream to contain **exact** `TAR_BYTES` bytes.
- If a file changes between manifest hashing and streaming, or if a transport interrupts mid-stream, the runner rejects the upload and cleans up the staging reservation.
- Ensure no background process modifies files inside the stage directory during upload, and check `ra-remote --raw ping` to verify `upload_progress=present` (readable `/proc/self/io` and `/proc/uptime` on the runner host).
