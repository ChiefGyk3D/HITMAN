# Changelog

All notable changes to Project HITMAN are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- **Monorepo Consolidation (`v0.1.0`):** Combined `ChiefGyk3D/bladerunner` (`main`, 9 commits preserved verbatim) and `ChiefGyk3D/agent-47` (`main`, 29 commits with targeted history scrub of `tests/runner/run.sh`) into `ChiefGyk3D/HITMAN`. See [docs/migration.md](docs/migration.md) for the complete SHA map, bundle checksums, and rollback instructions.
- **Unified Monorepo Layout:** Organized components into `agent-47/`, `bladerunner/client/`, `bladerunner/runner/`, `contracts/examples/`, `handler/`, `safehouse/docs/`, `docs/architecture/`, `docs/deployment/`, `docs/troubleshooting/`, and `tests/`.
- **Documentation Suite:** Added unified root [README.md](README.md) with Mermaid architecture diagram, component READMEs (`agent-47/`, `bladerunner/`, `contracts/`, `handler/`, `safehouse/`), [CONTRIBUTING.md](CONTRIBUTING.md), unified [SECURITY.md](SECURITY.md), [docs/roadmap.md](docs/roadmap.md), [docs/migration.md](docs/migration.md), and [docs/troubleshooting/README.md](docs/troubleshooting/README.md).
- **Licensing and SPDX Hygiene:** Added Apache License 2.0 [LICENSE](LICENSE), [NOTICE](NOTICE) (covering third-party build-time tools in `tools.toml`), and `# SPDX-License-Identifier: Apache-2.0` headers across all source and test files.
- **Unified CI/CD:** Pinned `.github/workflows/ci.yml` and `.github/workflows/dependabot-auto-merge.yml` to `ChiefGyk3D/git-your-ship-together` `v1.46.0` with a unified `CI green` gate and 7-day Dependabot cooldown.

### Changed

- **Canonical Client Self-Test:** Replaced `agent-47`'s older diverged copy of `ra-remote-selftest` with `bladerunner`'s canonical `bladerunner/client/ra-remote-selftest`.
- **Handler Secret-Sink Path:** Updated `handler/github_app_manifest.py` allowed executable path from `/usr/local/libexec/chatty-kathy/secret-sink` to `/usr/local/libexec/hitman/secret-sink`.
- **Internal Path Wiring:** Updated `pyproject.toml` (`where = ["agent-47/src"]`) and test harnesses (`tests/runner/`, `tests/test_*.py`) to match the consolidated directory structure while keeping all external CLI flags, exit codes, `/etc/ra-remote`, and `/etc/ra-runner` host paths 100% compatible.
- **Documentation Accuracy:** Corrected outdated status claims in `bladerunner/runner/README.md`, `safehouse/docs/build-your-own-runner.md`, `safehouse/docs/image-recipe-and-failure-log.md`, and `docs/deployment/github-app-setup.md`.

### Compatibility Notes

- All `ra-remote` CLI flags, exit codes (`0, 2, 75, 124, 255`), `/etc/ra-remote/{deny,allow}`, `~/.config/ra-remote/*`, and `/etc/ra-runner/*` host runtime contracts remain unchanged.
- `agentbox-profile` CLI entrypoint and `[claude]` TOML table name remain preserved in `v0.1.0`.
