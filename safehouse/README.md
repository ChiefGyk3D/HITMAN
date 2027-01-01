# Safehouse

Safehouse covers host provisioning, hardening guides, image build recipes, and operational runbooks for Bladerunner runner nodes.

## Where Provisioning Scripts Live

To preserve relative path cohesion and manifest checksum verification (scripts compute sibling paths from `BASH_SOURCE[0]` when staging `ra-runner-entrypoint`, `tools.toml`, `Containerfile.runner`, and `profiles/`), the executable host installers live directly alongside the runner runtime under `bladerunner/runner/`:

- **Dedicated Laptop / VM Installer (`bladerunner/runner/laptop/`):** Profile-driven, dry-run-by-default apt-family scripts (`00-bootstrap.sh` through `11-install-profiles.sh`, `99-uninstall.sh`, and `setup-all.sh`) covering key-only `sshd` bootstrap, UFW firewalling, nftables egress filtering, systemd stale-job sweep units, and root-owned `run2` profile image builds. **Status:** deployed and production-active on a dedicated runner laptop.
- **Co-Located AI-Server Installer (`bladerunner/runner/server/`):** Minimal apply-only installer (`apply-server.sh`), server egress filter (`07-egress-filter-server.sh`), and unprivileged `.deb` package inspector (`inspect-packages.sh`) using private mount-namespace service shims (`unshare --mount --propagation private`) and `systemd-run --scope` limits so an existing model server is never restarted or starved. **Status:** implemented and thoroughly tested via sandboxed stub suites (`tests/runner/server-apply.sh` and `tests/runner/inspect.sh`).

## Guides and Runbooks (`safehouse/docs/`)

| Document | Contents |
| --- | --- |
| [docs/build-your-own-runner.md](docs/build-your-own-runner.md) | Contributor guide, build order, image acceptance checklist, probe criteria, and DevSecOps design points. |
| [docs/image-recipe-and-failure-log.md](docs/image-recipe-and-failure-log.md) | Runner image recipe summary and the nine build/runtime failures encountered and fixed during initial bring-up. |
| [docs/ai-server-apply.md](docs/ai-server-apply.md) | Step-by-step handoff, unprivileged package inspection workflow, and exact `R1`-`R9` removal runbook for co-located AI-server hosts. |

## Related References

- Runner runtime and `run2` profile details: [bladerunner/runner/README.md](../bladerunner/runner/README.md)
- Tool manifest and GYST CI parity pins: [docs/deployment/runner-tools.md](../docs/deployment/runner-tools.md)
- Profile environment keys: [docs/deployment/runner-profile-keys.md](../docs/deployment/runner-profile-keys.md)
- Example site files: [contracts/examples/runner.env.example](../contracts/examples/runner.env.example) and [contracts/examples/server-apply.args.example](../contracts/examples/server-apply.args.example)
