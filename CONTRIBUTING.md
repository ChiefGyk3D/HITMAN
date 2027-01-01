# Contributing to Project HITMAN

Thank you for contributing to Project HITMAN. Every change must preserve the repository's fail-closed security posture, zero-dependency Python design, and offline test coverage.

## Development Workflow

1. Fork or branch from `main` using a descriptive branch name (for example, `feat/<issue>-short-description` or `fix/<issue>-short-description`).
2. Keep pull requests focused and linked to an open issue.
3. Run all applicable verification suites locally (or on a remote runner) before requesting review.
4. Ensure the required GitHub Actions gate (`CI green`, powered by [ChiefGyk3D/git-your-ship-together](https://github.com/ChiefGyk3D/git-your-ship-together)) passes on your pull request.

## Running Verification Locally

### Python Unit Tests

All Python components (`agent-47/`, `handler/`, and `bladerunner/runner/ra-build-requires`) use the Python standard library only (Python 3.11+) and must pass under isolated mode (`-I`):

```bash
python3 -I -m unittest discover -s tests
```

### Runner Toolkit and Installer Tests

The Bash test suite exercises the runner entrypoint, admission limits, tool manifest, profile images, laptop installers, AI-server apply script, and package inspector using stubs without modifying your host:

```bash
bash tests/runner/run.sh
```

### Client Self-Test

When you have a configured Bladerunner backend, run the client self-test:

```bash
bladerunner/client/ra-remote-selftest
```

### Linting and Formatting

```bash
ruff check .
ruff format --check .
shellcheck bladerunner/client/ra-remote bladerunner/client/ra-remote-selftest \
  bladerunner/runner/ra-runner-entrypoint bladerunner/runner/ra-runner-sweep \
  bladerunner/runner/ra-tools bladerunner/runner/laptop/*.sh \
  bladerunner/runner/server/*.sh tests/runner/*.sh
```

## Coding, Licensing, and Documentation Standards

- **License Header:** Every new source file (Python, shell, Containerfile, or script) must include the SPDX header near the top of the file:
  ```text
  # SPDX-License-Identifier: Apache-2.0
  ```
- **Standard Library Only (Python):** Do not add third-party runtime dependencies to `pyproject.toml` (`dependencies = []`).
- **Pinned Tooling:** Any tool added to `bladerunner/runner/tools.toml` must be pinned by exact version, SHA-256 checksum (or digest), and release date honoring the 7-day supply-chain hold.
- **No Site or Personal Data:** Never commit real IP addresses, private subnets, hostnames, machine serials, asset tags, or credentials. Use RFC 5737 (`192.0.2.0/24`, `198.51.100.0/24`, `203.0.113.0/24`) and RFC 2606 (`*.example.invalid`) placeholders only. Note that `tests/runner/run.sh` enforces a privacy scan across all source and documentation trees.
- **Writing Style:** Use American English with Oxford commas. Do not use em dashes anywhere in documentation, comments, or user-facing output; use commas, colons, parentheses, or hyphens (`-`) instead.
- **CI Workflows:** GitHub Actions workflows in `.github/workflows/` must call pinned reusable workflows from `ChiefGyk3D/git-your-ship-together` by full 40-character commit SHA with a `# vX.Y.Z` comment, terminating in the `CI green` gate.
