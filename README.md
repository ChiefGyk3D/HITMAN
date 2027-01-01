# Project HITMAN

**Host Isolation, Tooling, and Managed Agent Nodes**

Project HITMAN consolidates the Bladerunner remote execution client and runner runtime, Safehouse host provisioning guides and recipes, the Agent-47 profile schema and security linter, and Handler administrative utilities into one Apache-2.0 monorepo.

HITMAN is built to run untrusted or heavy CI, test, lint, and agent workloads off a primary workstation while enforcing strict, fail-closed isolation boundaries between the workstation, the runner host, the container execution environment, and local networks.

## Architecture

```mermaid
flowchart LR
    WS["Workstation (bladerunner/client/ra-remote)"]
    GATE["Privacy & Policy Gate (/etc/ra-remote/deny, allow)"]
    SSH["SSH Forced-Command Boundary (restrict, no-pty, command=)"]
    HOST["Ephemeral Runner Host (provisioned via safehouse/ & bladerunner/runner/)"]
    P1["Phase 1 Container (Rootless Podman, network on, hash-pinned wheels / npm ci --ignore-scripts)"]
    P2["Phase 2 Container (Rootless Podman, --network none, --read-only, --cap-drop ALL)"]
    A47["Agent-47 (agentbox-profile linter)"]
    CTR["Contracts (contracts/examples/ schemas & env templates)"]
    HND["Handler (handler/github_app_manifest.py -> secret-sink)"]

    WS --> GATE
    GATE --> SSH
    SSH --> HOST
    HOST --> P1
    P1 --> P2
    A47 -. "validates" .-> CTR
    CTR -. "configures" .-> HOST
    HND -. "streams App secrets" .-> HOST
```

## Component Inventory and Maturity

Every component status below reflects the code currently verified on disk in this repository. Planned v0.2 components (such as The Agency pool orchestration and a unified `hitman` CLI) are intentionally omitted from the tree until implemented and are tracked in [docs/roadmap.md](docs/roadmap.md).

| Component | Path | Maturity | Summary |
| --- | --- | --- | --- |
| **Bladerunner Client (`ra-remote`)** | [bladerunner/README.md](bladerunner/README.md) (`bladerunner/client/`) | **Production-active** | Privileged-bash (`bash -p`) remote runner client with fail-closed privacy gate, `/etc/ra-remote/{deny,allow}` precedence, ordered multi-backend failover, committed-snapshot staging, and `run2` profile selection. |
| **Bladerunner Runner Runtime** | [bladerunner/runner/README.md](bladerunner/runner/README.md) (`bladerunner/runner/`) | **Production-active** | Rootless Podman two-phase runner (`ra-runner-entrypoint`), flock-based dynamic admission (`admission.conf`), strict Python `tarfile` extractor (`ra-archive-extract`), single-manifest pinned tool installer (`tools.toml`, `ra-tools`), and 5 `run2` image profiles. |
| **Safehouse (Provisioning and Recipes)** | [safehouse/README.md](safehouse/README.md) (`safehouse/`, `bladerunner/runner/{laptop,server}/`) | **Implemented and tested** (laptop deployed; AI-server tested via stubs) | Dry-run-by-default apt-family host installers, key-only `sshd` bootstrap, UFW and nftables egress filtering, systemd sweep units, apply-only AI-server installer with mount-namespace service shims, and image build failure log. |
| **Agent-47 (Profile Schema and Linter)** | [agent-47/README.md](agent-47/README.md) (`agent-47/src/agentbox_profile/`) | **Implemented library / design-stage provisioning** | Standard-library-only TOML schema and security linter (`agentbox-profile lint`) enforcing fail-closed permissions, secret-shape rejection, Doppler dev-only gates, and KVM hostile-content isolation. Persistent agent host provisioning is planned for v0.2. |
| **Contracts** | [contracts/README.md](contracts/README.md) (`contracts/examples/`) | **Implemented** | Example profile TOMLs, runner environment templates, and server-apply argument templates defining operator-to-tool boundaries. |
| **Handler (Admin Utilities)** | [handler/README.md](handler/README.md) (`handler/`) | **Implemented utility** | Standard-library-only GitHub App manifest creation helper (`github_app_manifest.py`) that streams returned credentials directly to a root-owned operator `secret-sink` binary without logging or environment exposure. |
| **The Agency (Pool Orchestration)** | [docs/roadmap.md](docs/roadmap.md) | **Planned (v0.2)** | Multi-runner pool controller, health checks, heartbeats, and fallback switching. No placeholder directory exists in v0.1.0. |

## Quickstart

### 1. Lint an Agent-47 Profile

`agentbox-profile` uses only the Python standard library (Python 3.12+):

```bash
PYTHONPATH=agent-47/src python3 -m agentbox_profile.cli lint contracts/examples/box.profile.example.toml
```

Or install in editable mode (`pip install -e .`) and run in Python isolated mode (`-I`):

```bash
python3 -I -m agentbox_profile.cli lint contracts/examples/box.profile.example.toml
```

### 2. Run the Verification Suites

Run the Python unit tests and the Bash runner test suite locally (no privileged changes are made to your host):

```bash
python3 -I -m unittest discover -s tests
bash tests/runner/run.sh
```

### 3. Run a Remote Job with `ra-remote`

Configure `/etc/ra-remote/deny` (from `bladerunner/client/ra-remote-deny.template`) and your backend credentials (`~/.config/ra-remote/backends/` or `RA_RUNNER_HOST`, `RA_RUNNER_KEY`, `RA_RUNNER_USER`), then preview or run a job:

```bash
# Preview what would be staged and executed without connecting
bladerunner/client/ra-remote --plan /path/to/worktree -- pytest -q

# Execute inside a named run2 profile with no network during Phase 2
bladerunner/client/ra-remote --profile py313 /path/to/worktree -- pytest -q
```

See [bladerunner/README.md](bladerunner/README.md) for all flags, exit codes, and self-test usage, and [docs/troubleshooting/README.md](docs/troubleshooting/README.md) for connectivity, permission, and archive checks.

## Security Model Summary

HITMAN enforces defense in depth across four trust boundaries:

1. **Client Privacy Gate (`/etc/ra-remote/{deny,allow}`):** `ra-remote` runs in privileged bash mode (`bash -p`), stages committed snapshots by default, verifies repository visibility anonymously, and refuses private or unlisted worktrees fail-closed.
2. **SSH Forced-Command Boundary:** Runner accounts have no interactive shell access beyond their forced command (`ra-runner-entrypoint` or `ra-login-gate`), restricted keys (`restrict,from=...`), and port-limited nftables egress filtering.
3. **Two-Phase Rootless Podman Isolation:** Phase 1 runs with network access only to install hash-pinned wheels or `npm ci --ignore-scripts` (never executing user job commands). Phase 2 runs the job command with `--network none`, `--read-only`, `--cap-drop ALL`, `--security-opt no-new-privileges`, and explicit CPU, memory, and PID limits.
4. **Root-Owned Policy and Image Verification:** Runner admission settings (`/etc/ra-runner/admission.conf`), `run2` profile image digests (`/etc/ra-runner/profile-images`), and root-owned additional image stores (`/var/lib/ra-runner/images`) are validated up to `/` before every run.

For vulnerability reporting and full threat modeling, see [SECURITY.md](SECURITY.md) and [docs/architecture/threat-model.md](docs/architecture/threat-model.md).

## Documentation Map

- **Architecture:** [docs/architecture/threat-model.md](docs/architecture/threat-model.md), [docs/architecture/broker-design.md](docs/architecture/broker-design.md), [docs/architecture/runner-install-phase.md](docs/architecture/runner-install-phase.md)
- **Deployment:** [docs/deployment/PROFILE.md](docs/deployment/PROFILE.md), [docs/deployment/runner-profile-keys.md](docs/deployment/runner-profile-keys.md), [docs/deployment/runner-tools.md](docs/deployment/runner-tools.md), [docs/deployment/github-app-setup.md](docs/deployment/github-app-setup.md)
- **Troubleshooting:** [docs/troubleshooting/README.md](docs/troubleshooting/README.md)
- **Governance and Planning:** [CONTRIBUTING.md](CONTRIBUTING.md), [SECURITY.md](SECURITY.md), [CHANGELOG.md](CHANGELOG.md), [docs/roadmap.md](docs/roadmap.md), [docs/migration.md](docs/migration.md)

## License and Notice

Project HITMAN is licensed under the **Apache License 2.0**. See [LICENSE](LICENSE) and [NOTICE](NOTICE) for copyright and third-party build-time tool notices.
