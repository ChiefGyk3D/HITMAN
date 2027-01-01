# Monorepo Migration Record (`bladerunner` + `agent-47` -> `HITMAN`)

This document records the consolidation of `ChiefGyk3D/bladerunner` and `ChiefGyk3D/agent-47` into the public `ChiefGyk3D/HITMAN` monorepo on branch `feat/1-monorepo-consolidation`.

## 1. Source Repository Snapshot

| Source Repository | Visibility at Migration | Live `main` SHA | Commits on `main` | History Action |
| --- | --- | --- | --- | --- |
| `ChiefGyk3D/bladerunner` | Private | `33e90f5ed135a4f8b7d60c32a2738078223ad875` | 9 | Imported verbatim (100% original commit hashes preserved). |
| `ChiefGyk3D/agent-47` | Private | `469769770eb828df77bd6b415e75e8aa0adefc22` | 29 | Imported via isolated `git fast-export` / Python filter / `git fast-import` scrub of 6 homelab literals in `tests/runner/run.sh` (`b0f5442..4697697`). Commits 1-12 preserved verbatim; commits 13-29 deterministically rewritten. |

- **HITMAN Merge Commit:** `3d0f3e933c7ff17289f88b5d21b6060718ba6cc9` (39 total commits in base import: 9 `bladerunner` + 29 scrubbed `agent-47` + 1 unrelated-histories merge commit).
- **Source Repositories:** Both original repositories remain untouched.

## 2. Offline Backup Bundles

Before any history operation began, complete untouched `.bundle` backups of all refs were created and verified with `git bundle verify` under `~/.local/share/hitman-dev/migration-backups/` (stored outside the tracked repository):

| Bundle Filename | SHA-256 Checksum | Verification |
| --- | --- | --- |
| `bladerunner-local-untouched.bundle` | `4a962e4f392763345ff8a8309b8f97cfd1f1711a2ecbc0d6ab1798fede4a8e20` | `git bundle verify` passed |
| `bladerunner-live-main.bundle` | `4d4d3d1f237c67b503fc798617674595798b1bd0e310f16ddc976b26ce52b376` | `git bundle verify` passed |
| `agent-47-untouched.bundle` | `ed009156c79fa60280acd95be051159a87d14042735504c5d728f53bf05b85ec` | `git bundle verify` passed |

## 3. History Scrubbing and Branch Exclusion Policy

### What Was Scrubbed (By Category Only)

Prior to publishing to public `ChiefGyk3D/HITMAN`, commit `b0f5442` through `4697697` on `agent-47` `main` contained six real site values in `tests/runner/run.sh`:

1. One internal LAN IPv4 address
2. One internal LAN `/24` prefix
3. One internal runner hostname
4. Two internal SSH private-key filenames
5. One internal pin string

On an isolated migration clone of `agent-47` `main`, all six categories were replaced with RFC 5737 / RFC 2606 documentation placeholders via `git fast-export`, a deterministic Python stream filter, and `git fast-import`. All 29 commits, authors, timestamps, and parent relationships were preserved.

### Why Non-`main` `agent-47` Branches Were Excluded

Zero non-`main` branches from `agent-47` were imported into `HITMAN`:

- Older working branches (such as `runner-sanitized`) contained deleted temporary test directories, stub `authorized_keys` fixtures, and deleted internal security-findings planning notes.
- Host-specific draft branches (such as `feat/43-llm1-prep`) were explicitly excluded from public release.
- Unmerged pool orchestration drafts belong to the planned `v0.2` Agency milestone ([roadmap.md](roadmap.md)).
- All untouched refs from both source repositories remain archived in the offline `.bundle` backups above.

## 4. Complete Commit SHA Mapping

### Bladerunner (`ChiefGyk3D/bladerunner` `main`, 9 Commits, 100% Preserved)

| # | Original SHA | HITMAN SHA | Status | Subject |
| --- | --- | --- | --- | --- |
| 1 | `000caf13ccf3c4557cab9f64ca339095be261727` | `000caf13ccf3c4557cab9f64ca339095be261727` | preserved | Initial commit |
| 2 | `c9a0dc4bf41f5088af622c5f95b9fd880c4ae445` | `c9a0dc4bf41f5088af622c5f95b9fd880c4ae445` | preserved | Seed bladerunner: runner client, deny template, GYST CI caller (#1) |
| 3 | `21ba61d8eaf5890bfbb96a73916c51bb0796ad0d` | `21ba61d8eaf5890bfbb96a73916c51bb0796ad0d` | preserved | ra-remote: stage from a committed snapshot, optional uncommitted overlay (#5) (#7) |
| 4 | `3ec6696c17bdce04e7f42af98fec2f9f98ae203a` | `3ec6696c17bdce04e7f42af98fec2f9f98ae203a` | preserved | ra-remote: restore the four dev roots and the trimmed environment on main (#8) (#9) |
| 5 | `7a57856be24752713f4d74cc7da5a283c5db233b` | `7a57856be24752713f4d74cc7da5a283c5db233b` | preserved | ci: re-pin GYST callers to v1.41.0 and grant pull-requests: read (#471) (#10) |
| 6 | `893a8e5599eed182d7afc6ea5109ed89944d72df` | `893a8e5599eed182d7afc6ea5109ed89944d72df` | preserved | ra-remote: ordered backend list with failover before a job begins (#12) |
| 7 | `8047e727bfd936a20e7150a9c611f913d61c7436` | `8047e727bfd936a20e7150a9c611f913d61c7436` | preserved | ra-remote: add fafo-dev as a fixed dev root (#14) |
| 8 | `b1d08606d2e241487376d2d6713ad0459f62616c` | `b1d08606d2e241487376d2d6713ad0459f62616c` | preserved | ra-remote: add --profile NAME (run2 request, fixed allowlist) (#16) |
| 9 | `33e90f5ed135a4f8b7d60c32a2738078223ad875` | `33e90f5ed135a4f8b7d60c32a2738078223ad875` | preserved | docs(readme): add troubleshooting check for VPN/overlay connectivity (#19) |

### Agent-47 (`ChiefGyk3D/agent-47` `main`, 29 Commits)

| # | Original SHA | Rewritten SHA | Status | Subject |
| --- | --- | --- | --- | --- |
| 1 | `a8d74c3c28592935c5ca7888c0e7e5b0d3727381` | `a8d74c3c28592935c5ca7888c0e7e5b0d3727381` | preserved | docs: stub README for the agent box toolkit |
| 2 | `90de5b8e11142d963cdc146af4140d074243e46f` | `90de5b8e11142d963cdc146af4140d074243e46f` | preserved | ci: call GYST python-ci, security and CI green gate; Dependabot with 7-day cooldown (#2) |
| 3 | `c637c57e7a8a94dcb9ca5f3ec7e91607605af5ed` | `c637c57e7a8a94dcb9ca5f3ec7e91607605af5ed` | preserved | Phase 1: box profile schema and linter, with the optional kvm_host role (#1) |
| 4 | `9a098d172f226a8f2764ef83b786f9756024f270` | `9a098d172f226a8f2764ef83b786f9756024f270` | preserved | Threat model: markdown and Threat Dragon JSON (#3) |
| 5 | `9e43e77f47fc89e5d27d9c1f1bcc63841cf3a64d` | `9e43e77f47fc89e5d27d9c1f1bcc63841cf3a64d` | preserved | Broker design note and threat model (#4) |
| 6 | `724abe737bdfacef5697ba9d513255a13ffc5684` | `724abe737bdfacef5697ba9d513255a13ffc5684` | preserved | Re-pin GYST security and DAST workflows to v1.38.0 (Refs ChiefGyk3D/git-your-ship-together#451) (#15) |
| 7 | `2f0e2b2d7b2ac39d0342e69bb9d145654067bd30` | `2f0e2b2d7b2ac39d0342e69bb9d145654067bd30` | preserved | Re-pin every GYST caller to v1.38.0 (#19) |
| 8 | `61b648bb458a9ef27d1763ed487fe17f46ad6cae` | `61b648bb458a9ef27d1763ed487fe17f46ad6cae` | preserved | Runner build guide and image failure log (Bladerunner) (#21) |
| 9 | `cc44b24e5c2cad3693816640ffefff4f3e2db8be` | `cc44b24e5c2cad3693816640ffefff4f3e2db8be` | preserved | ci: cut private-repo minutes: docs-only skip, pull-request matrix (GYST#460) (#31) |
| 10 | `39528b02c29d83c8efd3cbda6978e805d18f6aa5` | `39528b02c29d83c8efd3cbda6978e805d18f6aa5` | preserved | GitHub App manifest tool (secrets only to an operator sink) (#27) |
| 11 | `89c86e816e17c9b5255ef673076494e3e40f75bc` | `89c86e816e17c9b5255ef673076494e3e40f75bc` | preserved | ci: re-pin GYST callers to v1.41.0 and grant pull-requests: read (#471) (#38) |
| 12 | `b7a1234f58c022583caeb5641c6512cd7b141b86` | `b7a1234f58c022583caeb5641c6512cd7b141b86` | preserved | ci: call the GYST Dependabot auto-merge workflow (#41) |
| 13 | `b0f5442821e3a19c3c4e25b69b96506d10fde6c6` | `bf8730d0115452da1c46a32a57f4129e0ccf15ea` | rewritten | Bladerunner runner: installer, admission, image and tests from the real-runner build (#25) |
| 14 | `72711b76653d963c49af54503ac53426869d127d` | `96a986b5f1b5f6ed154ddc325ffa1e93e3b8e923` | rewritten | Runner image: add openssh-client (ssh-keygen) pinned in tools.toml (#35) (#45) |
| 15 | `0a5d5c30835b908e0b678b4ab31d30be12fd8819` | `2decf8ec0f53e43e70b8c75730b18f43c341886a` | rewritten | setup-all: staged phases run as the admin user (stage dir 0711, dedicated parent) (#48) |
| 16 | `8cee510ec4f4c43cb4a506b69a75cba91ec97a3a` | `968ae1ef3229b2b481d50773fb9441d378a4e88e` | rewritten | 04: keep an inherited /proc/self/fd/N source as is (realpath fails after the drop to the admin) (#49) (#50) |
| 17 | `87aada5810604adc390b49252c933a8c8a879403` | `4e08e49deb9508e24d913ce9dba747479880099c` | rewritten | server: egress filter variant for the AI server runner account (#43) (#53) |
| 18 | `6e1e2413804438070b4b30fedbfec9dc6ebaf9fb` | `233bd864b6df23d0153bd0afd248694307ba87f8` | rewritten | gitleaks: ignore the scanner test fixture finding in an old commit (#39) (#56) |
| 19 | `9aa3bde1c8c1d151a4bfc6bdb7720f1279402531` | `8622c76526ab9a39864f0f4863eb304414846475` | rewritten | build(deps): Bump the actions group with 5 updates (#59) |
| 20 | `b07828e44461c2a652860ad552e290907a95742a` | `ac70b754efc5f534bdf5bd8ca05104ac3628b5ee` | rewritten | runner: run2 verb with per-job image profiles (#60) (#61) |
| 21 | `bcba5d25d1a0a745fc7d39cbb0e285b5614ced31` | `7ba2f0e3472e8d80e5c4bef06fd8406e2e65d23b` | rewritten | chore: ignore one fake test fixture finding in commit 90e9ce2 (Part of #64) (#67) |
| 22 | `d1a414abc510801a22aa5b0de3d94f2e6aad3159` | `3eef91c15583311809c92e2d2cd89be5723548cc` | rewritten | AI-server apply: minimal apply-only installer, package inspector, runbook (#64) (#66) |
| 23 | `70a48ee79b8af46a73b092149fa8e697955be690` | `c171db5d7723605b4fd76d2bee2aba5d43a8210a` | rewritten | runner: drop RA_TEST_ALLOW_ENV, use copy-and-substitute seams in tests (#65) (#68) |
| 24 | `d2e6eff22e12ff1c6d3066957bc0dface9340c4b` | `1c05d4d67e3e841ffb6b241a7fba35c7f4cb18cb` | rewritten | build(deps): Bump the actions group with 5 updates (#70) |
| 25 | `4dd4147fc6c6f680ed6f02234d778a71c864fbf3` | `3fd4364afde1f5c8c3fb07e8ace3161bbcb29704` | rewritten | fix: phase 1 workdir is /scratch so the job user can write manifests (#69) (#71) |
| 26 | `fa1f1b8a030d67c86c22f532449bdf9cf0bb598b` | `3af09c3bc4fdad53fae1811214addfe88f77d602` | rewritten | build(deps): Bump the actions group with 5 updates (#72) |
| 27 | `201bb6ddfb9d7538bb6c6ef73b2a9af4a5f4eb21` | `72c2a34540aed3acb3ecc46eccf953619f0581e4` | rewritten | docs(runner): check tunnel/connector before diagnosing unreachable runner (#74) |
| 28 | `1c3acdfe4d21222235153509e8ee81af3115af93` | `e0b38fe23581e00c7960670f1c5ca7a09334801d` | rewritten | feat(runner): align tools.toml and Podman profiles with GYST CI parity toolset (#78) |
| 29 | `469769770eb828df77bd6b415e75e8aa0adefc22` | `8713f7c9b9454f95e75b6a4134ea88a7fee83722` | rewritten | fix(runner): skip Phase 2 editable install on tool-only pyproject.toml repos (#79) |

*(Note: Commit #22's subject in the table above replaces a legacy 4-character host label with "AI-server" for public-doc hygiene; the underlying git commit hash and diff remain as recorded.)*

## 5. Directory Relocation Map and Conflict Resolutions

### Directory Relocations

| Previous Location | New HITMAN Location |
| --- | --- |
| `bladerunner`: `client/` | `bladerunner/client/` |
| `agent-47`: `runner/` | `bladerunner/runner/` (kept cohesive with `laptop/` and `server/` intact) |
| `agent-47`: `src/agentbox_profile/` | `agent-47/src/agentbox_profile/` |
| `agent-47`: `examples/` | `contracts/examples/` |
| `agent-47`: `tools/github_app_manifest.py` | `handler/github_app_manifest.py` |
| `agent-47`: `docs/runner/{build-your-own-runner,image-recipe-and-failure-log,ai-server-apply}.md` | `safehouse/docs/` |
| `agent-47`: `docs/{broker-design,threat-model,runner-install-phase}.md`, `docs/threat-model.threatdragon.json` | `docs/architecture/` |
| `agent-47`: `docs/{PROFILE,runner-profile-keys,runner-tools}.md`, `docs/runner/github-app-setup.md` | `docs/deployment/` |
| `agent-47`: `tests/` | `tests/` (with `RUNNER_DIR` and fixture paths updated) |

### Conflict Resolutions

1. **Duplicate `client/ra-remote-selftest`:** `agent-47` carried an older, diverged copy of `ra-remote-selftest`. Resolved by taking `bladerunner`'s canonical `bladerunner/client/ra-remote-selftest`.
2. **Cohesive `bladerunner/runner/`:** `laptop/` and `server/` installers compute relative sibling paths from `BASH_SOURCE[0]` and validate exact checksum manifests. Keeping them under `bladerunner/runner/` preserves every manifest hash check without fragile cross-tree rewrites.
3. **CI Workflows:** Merged separate `bladerunner` and `agent-47` workflows into unified GYST `v1.46.0` callers (`.github/workflows/ci.yml` and `.github/workflows/dependabot-auto-merge.yml`) with a single `CI green` gate.
4. **Handler Secret-Sink Path:** Renamed `ALLOWED_SINK_EXECUTABLES` in `handler/github_app_manifest.py` from `/usr/local/libexec/chatty-kathy/secret-sink` to `/usr/local/libexec/hitman/secret-sink`.

## 6. Verification Summary

- `bash -n tests/runner/run.sh` passed on all 17 rewritten `agent-47` commits.
- Full-object zero-leak scan across all 296 git objects in the scrubbed `agent-47` repository returned `0` hits.
- Non-`main` `agent-47` branches imported: `0`.
- Full test suites (`python3 -I -m unittest discover -s tests` and `bash tests/runner/run.sh`), `ruff check .`, `ruff format --check .`, and privacy scans are verified prior to merging `feat/1-monorepo-consolidation` into `main`.

## 7. Rollback Procedure

Because both source repositories remain untouched and complete offline `.bundle` backups exist, rolling back the consolidation requires zero destructive history recovery:

1. Verify bundle integrity:
   ```bash
   sha256sum ~/.local/share/hitman-dev/migration-backups/*.bundle
   git bundle verify ~/.local/share/hitman-dev/migration-backups/bladerunner-live-main.bundle
   git bundle verify ~/.local/share/hitman-dev/migration-backups/agent-47-untouched.bundle
   ```
2. Restore either source repository into a fresh directory from its bundle:
   ```bash
   git clone ~/.local/share/hitman-dev/migration-backups/bladerunner-live-main.bundle /path/to/restore-bladerunner
   git clone ~/.local/share/hitman-dev/migration-backups/agent-47-untouched.bundle /path/to/restore-agent-47
   ```
3. If `feat/1-monorepo-consolidation` has not been merged into `HITMAN` `main`, simply close the PR and delete the branch. If already merged, revert the consolidation PR or reset `HITMAN` to its pre-release state and continue operating from the untouched source repositories.
