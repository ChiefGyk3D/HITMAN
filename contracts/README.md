# Contracts

The `contracts/` directory holds the canonical example configuration files and operator-to-tool contract templates for Project HITMAN. Every file uses RFC 5737 / RFC 2606 documentation placeholders only and contains zero live credentials or site-specific values.

## Example Files (`contracts/examples/`)

| File | Consumer | Purpose |
| --- | --- | --- |
| [examples/box.profile.example.toml](examples/box.profile.example.toml) | `agentbox-profile lint` (`agent-47/`) | Standard managed agent box profile demonstrating required sections, fail-closed permissions, and placeholder hygiene. |
| [examples/box.profile.kvm.example.toml](examples/box.profile.kvm.example.toml) | `agentbox-profile lint` (`agent-47/`) | Extended profile enabling the optional `kvm_host` role for hostile-content VM isolation. |
| [examples/runner.env.example](examples/runner.env.example) | `bladerunner/runner/laptop/*.sh` | Site profile template supplying runner usernames, connector CIDRs, DNS resolvers, SSH public key filenames, and image tags to the laptop installer scripts. |
| [examples/server-apply.args.example](examples/server-apply.args.example) | `bladerunner/runner/server/apply-server.sh` | Root-owned parameter file template for applying the runner onto an existing AI model-server host with strict resource reserves and cgroup ceilings. |

## Schema and Key References

- Agent-47 profile schema and lint rules: [docs/deployment/PROFILE.md](../docs/deployment/PROFILE.md)
- Bladerunner laptop profile keys (`RA_*`): [docs/deployment/runner-profile-keys.md](../docs/deployment/runner-profile-keys.md)
- AI-server apply handoff and removal runbook: [safehouse/docs/ai-server-apply.md](../safehouse/docs/ai-server-apply.md)

## Validation

Changes to example profiles and runner profile keys are verified automatically by:

```bash
python3 -I -m unittest tests/test_example.py
bash tests/runner/run.sh
```
