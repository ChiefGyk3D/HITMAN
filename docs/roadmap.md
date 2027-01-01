# Project HITMAN Roadmap

This roadmap tracks planned capabilities beyond the `v0.1.0` monorepo consolidation. Nothing listed under `v0.2` or later is shipped on `main` today; component maturity in [README.md](../README.md) always reflects verified code on disk.

## v0.2: Pool Orchestration, Unified CLI, and Runner Hardening

### 1. The Agency (Runner Pool Orchestration)

An empty `agency/` directory is intentionally omitted in `v0.1.0`. The Agency will land in `v0.2` once its core components are reviewed and verified:

- **Pool Controller and JIT Runner Lifecycle:** Ephemeral self-hosted runner provisioning using the least-privilege Bladerunner pool GitHub App (`handler/github_app_manifest.py`) and rootless Podman or VM-per-job isolation.
- **Health Checks, Heartbeats, and Fallback Switching:** Continuous runner health verification, heartbeat alerting, and deterministic failover when a backend degrades.
- **P1 Guardrails:** Explicit JIT runner group ID enforcement, fail-closed public-repository refusal on private pools, and VM-per-job isolation options.

### 2. Unified `hitman` CLI

- Provide a single top-level `hitman` CLI entrypoint that dispatches to `bladerunner` (`ra-remote`), `agent-47` (`agentbox-profile`), and `handler` subcommands while preserving standalone `ra-remote` and `agentbox-profile` compatibility shims.

### 3. `gyst-sec` Podman Profile and Automated Pin Sync

- Add a dedicated `gyst-sec` `run2` Podman profile for offline security scanning parity.
- Reconcile `zizmor` and `ruff` pins across `bladerunner/runner/tools.toml` and `ChiefGyk3D/git-your-ship-together` (GYST).
- Automate cross-repo pin drift checks and Debian `trixie` apt pin refreshes while preserving the 7-day supply-chain hold.

### 4. Option B: Runner Phase 1 Install Separation

- Complete the transition from Option A (read-only source mount + hash-pinned wheels + `npm ci --ignore-scripts`) to Option B as designed in [docs/architecture/runner-install-phase.md](architecture/runner-install-phase.md), eliminating any overlap between full repository source visibility and network access during dependency installation.

### 5. Generalizing Legacy Naming and Externalizing `DEV_ROOTS`

- **Externalize `DEV_ROOTS` in `ra-remote`:** Move the hardcoded personal development root directories out of `bladerunner/client/ra-remote` into a root-owned system policy file (for example, `/etc/ra-remote/roots`) with fail-closed validation.
- **Generalize Legacy Claude Naming:** Replace `10-claude-readonly-account.sh`, `ra-claude-ro-entrypoint`, and `RA_CLAUDE_RO_*` keys with provider-neutral diagnostics account names (shipping compatibility wrappers during the deprecation window).
- **Provider-Neutral Agent-47 Schema:** Expand `agent-47/src/agentbox_profile/` beyond the `[claude]` table to support arbitrary agent runtimes while keeping existing v0.1.0 profiles valid.

### 6. Host-Aware Per-Job CPU and Memory Auto-Sizing

- Dynamically size per-job container CPU and memory requests based on host capacity, active jobs in `admission.conf`, and load guard thresholds so single jobs can burst when the runner is idle and scale down cleanly under contention.

### 7. Expanded CI Shell Lint and Runner Test Coverage

- Expand the GYST `bash-ci` job in `.github/workflows/ci.yml` beyond `bladerunner/client` to cover `bladerunner/runner/` and run `tests/runner/run.sh` in CI once runner-script shellcheck directives and CI fixtures are aligned.

## v0.3+: Persistent Agent-47 Provisioning and Local Model Trials

- **Persistent Agent-47 Host Provisioning:** Automated, dry-run-by-default host builders driven by validated `agentbox-profile` TOML files (including optional `kvm_host` isolation).
- **Local Model Endpoint Trials:** Optional local inference runner profiles with strict egress and resource isolation for GPU-equipped nodes.
