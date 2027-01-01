# Security Policy

## Reporting a Vulnerability

Do **not** open a public GitHub issue, pull request, or discussion for a security vulnerability or unfixed exploit detail.

Instead, use GitHub's **Private Vulnerability Reporting** feature on `ChiefGyk3D/HITMAN` (under the **Security** tab), or contact the maintainer privately through the GitHub profile. Include:

- Affected component and file paths
- Impact and trust boundary crossed
- Minimal reproduction steps or proof of concept (using placeholders, never real credentials or site data)
- Suggested mitigation, if known

## Supported Versions

Only the latest commit on the `main` branch and the most recent tagged release are supported with security fixes.

## Scope and Trust Boundaries

Security reports are welcomed across all Project HITMAN subsystems:

| Subsystem | Paths | Primary Security Concerns |
| --- | --- | --- |
| **Bladerunner Client** | `bladerunner/client/` | Privacy gate (`/etc/ra-remote/{deny,allow}`), anonymous visibility check fail-closed behavior, committed-snapshot staging integrity, `TRUSTED_PATH` checks, and job-data handling. |
| **Bladerunner Runner Runtime** | `bladerunner/runner/` | Forced-command (`ra-runner-entrypoint` / `ra-login-gate`) parsing, two-phase network isolation (`--network none`, `--read-only`, `--cap-drop ALL`), `ra-archive-extract` tar safety, flock admission limits, `run2` root-owned image store verification, and `tools.toml` hash/hold enforcement. |
| **Safehouse Host Installers** | `bladerunner/runner/laptop/`, `bladerunner/runner/server/`, `safehouse/docs/` | Privilege-drop staging (`setup-all.sh`, `04-install-runner-tools.sh`), key-only `sshd` ordering, UFW and nftables egress rules, AI-server mount-namespace service shims, and `.deb` inspection/digest verification. |
| **Agent-47 Profile Linter** | `agent-47/src/agentbox_profile/` | Fail-closed TOML parsing, secret-shape rejection, permission checks, Doppler dev-only gates, and KVM isolation validation. |
| **Handler Admin Utilities** | `handler/` | `github_app_manifest.py` redirect refusal, secret-sink executable trust walk, and zero secret leakage to logs, arguments, or environment variables. |

For detailed architecture threat modeling, see [docs/architecture/threat-model.md](docs/architecture/threat-model.md) and [bladerunner/runner/DESIGN.md](bladerunner/runner/DESIGN.md).

## Out of Scope

- A hostile process running as the **same local user** that modifies the workstation's own Git metadata or staging directories during an active `ra-remote` run (documented in `bladerunner/client/ra-remote` and `docs/architecture/threat-model.md`).
- Third-party upstream vulnerabilities in tools downloaded at container-build time via `tools.toml` (report those upstream; pin updates and hold waivers are tracked via pull requests).
