# Agent-47

Agent-47 provides the declarative profile schema and security linter (`agentbox-profile`) for managed agent hosts.

## Maturity and Scope

- **Implemented (`v0.1.0`):** Standard-library-only TOML profile loader, schema validator, and security linter (`agent-47/src/agentbox_profile/`). Zero third-party runtime dependencies (`dependencies = []` in [pyproject.toml](../pyproject.toml)).
- **Planned (`v0.2`):** Persistent agent host provisioning scripts and provider-neutral schema expansion. No persistent agent provisioning scripts exist on `main` yet; see [docs/roadmap.md](../docs/roadmap.md).
- **Compatibility Note:** The `[claude]` TOML table name is preserved in `v0.1.0` for backward compatibility with existing profiles and tests. Provider-neutral runtime configuration is tracked on the v0.2 roadmap.

## What the Linter Enforces

`agentbox-profile lint` validates a profile TOML file fail-closed without ever printing secret or site values in its diagnostics:

- Rejects unreadable files, symlinks, malformed TOML, unknown keys, and missing required sections.
- Enforces strict permission and isolation invariants (including optional `kvm_host` hostile-content isolation rules).
- Rejects embedded secrets and secret-shaped strings in profile files.
- Enforces Doppler dev-only gates for non-production environments and flags unreplaced placeholder values.

See [docs/deployment/PROFILE.md](../docs/deployment/PROFILE.md) for the complete schema reference and [docs/architecture/threat-model.md](../docs/architecture/threat-model.md) for the underlying threat model.

## Usage

Run directly from a checkout using Python 3.12+:

```bash
PYTHONPATH=agent-47/src python3 -m agentbox_profile.cli lint contracts/examples/box.profile.example.toml
```

Or install in editable mode (`pip install -e .`) and invoke either the isolated module or the console entrypoint:

```bash
python3 -I -m agentbox_profile.cli lint contracts/examples/box.profile.example.toml
agentbox-profile lint contracts/examples/box.profile.example.toml
```

### Exit Codes

| Exit Code | Meaning |
| --- | --- |
| `0` | Profile is valid with zero errors (warnings may still be printed with a `warn ` prefix). |
| `1` | One or more lint errors were found. |
| `2` | Usage error, or the profile file could not be read or parsed. |

There are deliberately no CLI flags to relax or bypass lint rules.

## Example Profiles and Tests

- Example standard profile: [contracts/examples/box.profile.example.toml](../contracts/examples/box.profile.example.toml)
- Example KVM host profile: [contracts/examples/box.profile.kvm.example.toml](../contracts/examples/box.profile.kvm.example.toml)
- Unit tests: `python3 -I -m unittest discover -s tests` (`tests/test_example.py`, `tests/test_loader.py`, `tests/test_rules.py`)
