# Box profile

One TOML file holds every site value for a box. Scripts and images hold none.
A real profile is private (addresses, names) and is never committed. Only
`contracts/examples/box.profile.example.toml`, which is placeholders, lives in this repo.

## Lint

```
python -I -m agentbox_profile.cli lint PATH
agentbox-profile lint PATH
```

Both forms work only after the package is installed (`pip install .` from a
checkout; the package has no dependencies). Before install, `python -I -m`
cannot find the package, because `-I` drops the current directory and
`PYTHONPATH`. The test suite uses a shim instead: `python -I -c` with `runpy`
and `src` added to `sys.path` by hand (see `test_isolated_interpreter_subprocess`
in `tests/test_loader.py`).

Exit codes: 0 no errors (warnings may print), 1 findings, 2 cannot read or
parse (or bad usage). Lines read `RULE key: message`; warnings start with
`warn `. Values are never printed, only key paths and rule names.

## Input handling

The profile is semi-trusted input. The reader opens it with `O_NOFOLLOW`,
requires a regular file, refuses more than 64 KiB, and decodes UTF-8 strictly.
The parser is the stdlib `tomllib`, which rejects duplicate keys and duplicate
tables. Hard caps, over which the file is refused (exit 2): nesting depth 6,
4096 values, 256 items per array, 512 characters per string, 64 per key. The
linter never opens a file or host the profile names; it checks the names only.

Limit of the lint: `O_NOFOLLOW` refuses a symlink as the last path component
only. A symlink in a parent directory is not detected, and a file can change
between lint and use. Provisioning must therefore not trust a past lint: it
must open the profile itself, hold the file descriptor, re-check it (regular
file, size, owner and mode) and parse and lint that same descriptor's bytes
before use.

Unknown key names are never printed. An unknown key shows as `?` under its
parent path (for example `runner.?`), so a secret pasted as a key name does not
reach the output.

## Sections

`box`, `accounts`, `network` (with `[[network.named_private_hosts]]`), `ssh`,
`disk`, `updates`, `runner`, `image.pins`, `claude`, `github`, `doppler`,
`safo`, `never_on_box`, `box_deny`, `local_model`, optional `kvm`, and
`observability`. See the examples for every key. Unknown keys are errors,
missing required keys are errors, and each finding names the key path.

`box.role_set` accepts `runner`, `agent`, `diag`, `local_model`, and
`kvm_host`. The `kvm_host` role is for optional KVM/QEMU libvirt workloads on
non-Proxmox machines, including VM test suites and podman tests. If and only if
that role is present, the profile must contain `[kvm]`. Every key below is
required except `allow_hostile_content`, which is optional and defaults to
false. `storage_pool` and `isolated_network_name` must use lowercase letters,
digits, and hyphens, start with a letter, and contain at most 63 characters.

| Key | Meaning |
| --- | --- |
| `libvirt_account` | Lowercase Unix-style account name, distinct from every account in `[accounts]` |
| `storage_pool` | Storage pool name |
| `isolated_network_name` | Isolated libvirt network name, never an address |
| `max_vms` | Maximum concurrent VMs, 1 through 64 |
| `memory_cap_gb` | VM memory cap in GiB, 1 through 1024 |
| `vcpu_cap` | VM virtual CPU cap, 1 through 256 |
| `allow_hostile_content` | Optional boolean, default false |
| `session_mode` | `system` or `user`; `system` warns because libvirtd runs as root |

Libvirt is installed only after an inspection record exists in the owner's
private hardening tracker.

## Rules

Structure: `UNKNOWN_KEY`, `MISSING_KEY`, `TYPE`, `ENUM`, `EMPTY_VALUE`,
`LIST_EMPTY`, `RANGE`, `FORMAT`.

Content (every string value): `PLACEHOLDER` (`<...>`, `{{...}}`, CHANGEME,
TODO, FIXME, REPLACEME, any case), `SECRET_SHAPE`, `SECRET_KEY_NAME`, `CHARS`
(control, invisible or non-ASCII space characters), `NEVER_ON_BOX`.

Owner decisions:

| Rule | Meaning |
| --- | --- |
| `GH_REPOS_EMPTY`, `GH_REPOS_WILDCARD`, `GH_REPO_FORMAT`, `GH_REPOS_DUPLICATE` | `github.repos` is non-empty, named `owner/name` only, no `*` or `?`, no `.` or `..` parts, no duplicates (compared without case) |
| `GH_PERMISSION_FORMAT`, `GH_PERMISSION_NOT_ALLOWED`, `GH_PERMISSION_DENIED` | every entry is exactly `name:read` or `name:write` in lowercase (so `workflows=write`, `workflows write`, `workflows/write` and `workflows :write` fail), and `name` must be on the allow list: metadata, contents, pull_requests, issues, checks, actions, statuses. Anything else fails closed. The named dangerous ones (administration, workflows, secrets, environments, pages, webhooks, repository_hooks, packages, anything starting `organization_`, `*`, `all`) report `GH_PERMISSION_DENIED` |
| `GH_MINT_REQUIRED`, `GH_MINT_FORBIDDEN` | `doppler_mint` needs `accounts.mint`; `broker` forbids it |
| `DOPPLER_PROJECT_EMPTY` | `doppler.project` must not be empty |
| `DOPPLER_PRD`, `DOPPLER_ENV` | `doppler.environment` must be `dev`. `prd` is refused unless `doppler.prd_confirmed_by_owner = true`. Any other value is refused |
| `DOPPLER_CONFIG` | `doppler.config` must be `dev` or match `dev(?:[_-][A-Za-z0-9_-]+)?`, unless `prd_confirmed_by_owner` is true. Without confirmation, any `_` or `-` separated `prd` segment is refused, as are path characters |
| `CLAUDE_SUBSCRIPTION` (WARN) | subscription login has the widest blast radius; accepted for the pilot, so it warns and does not fail |
| `CLAUDE_REMOTE_CONTROL` | `remote_control = true` needs `login_mode = "subscription"` |
| `CLAUDE_BUDGET` | `max_budget_usd` must be a finite number above 0; above 1000 reports `RANGE` |
| `UPDATES_AUTO_REBOOT` | `auto_reboot` must be false |
| `ALLOW_HOST_SCHEME`, `ALLOW_HOST_WILDCARD`, `ALLOW_HOST_IP`, `ALLOW_HOST_FORMAT` | `network.agent_allow_hosts` are bare hostnames: no scheme, no wildcard, no IP literal of any kind. A hostname has at least one dot, is all lowercase (never folded silently), is not `localhost` or `*.localhost`, and has no all-digit or `0x` label (those can spell an IP) |
| `HOST_FORMAT` | `named_private_hosts[].host` and `local_model.endpoint_host` are an IP address or a hostname under the same hostname rules, no wildcard |
| `NET_ADDR` | addresses, resolver and subnet parse as IP or CIDR (`box_address` may be `dhcp`) |
| `SSH_PATH`, `SSH_NOT_PUB` | ssh values are plain public-key file names ending `.pub`: no `/`, `\`, `..`, `~` |
| `ALERT_URL`, `ALERT_FORMAT` | `observability.alert_channel` is a name, never a URL |
| `ACCOUNT_NAME`, `ACCOUNT_DUPLICATE` | account names are lowercase unix-style and all different |
| `DIGEST_FORMAT` | `image.pins.base_image_digests` are `sha256:` plus 64 hex, optionally `name@` first |
| `SAFO_BUNDLE_REF` | `safo.mode = "bundle"` needs `bundle_ref` |
| `LOCAL_MODEL_INCOMPLETE` | enabled local model needs host, port and models |
| `KVM_REQUIRED` | `[kvm]` is required if and only if `kvm_host` is in `box.role_set` |
| `KVM_ACCOUNT_DUPLICATE` | `kvm.libvirt_account` must differ from every account name |
| `KVM_RANGE` | `max_vms`, `memory_cap_gb`, and `vcpu_cap` must stay within their documented limits |
| `KVM_HOSTILE_WITH_AGENT` | hostile-content VMs must not share a box with the credential-bearing agent or the runner |
| `KVM_HOSTILE_NEEDS_ISOLATION` | hostile-content VMs need a named isolated network and `box.placement = "own_vlan"` |
| `KVM_SYSTEM_SESSION_WARN` (WARN) | a system libvirt session runs as root; use a user session when possible |

The hostile-content rules reduce two separate risks. Keeping these VMs off a
box with credential-bearing roles limits the impact of a VM escape or test
mistake. Requiring both a named isolated libvirt network and an owner VLAN
keeps deliberately vulnerable guests away from shared-VLAN peers. These are
guardrails, not proof that a hostile VM is contained.

Each `named_private_hosts` entry needs `host`, `port` 1-65535 and a non-empty
`why` (`MISSING_KEY`, `RANGE`, `EMPTY_VALUE`).

## Secret shapes

Rejected in any value (the value is never echoed): PEM private key headers,
the five classic GitHub token prefixes, GitHub fine-grained personal access
token prefixes, AWS `AKIA` keys,
Doppler `dp.st` `dp.pt` `dp.sa` `dp.ct`, `xoxb-` `xoxp-`, `sk-ant-`, JWTs
(`eyJ` prefix, three parts), URLs with embedded credentials, and runs of 40 or
more hex characters or 40 or more base64-alphabet characters. Digests under
a key whose path contains `digest` may be long. Keys whose name contains
token, secret, password, passwd, credential, apikey or private_key are refused, since the profile
holds references, never values. Exempt by exact path: `doppler.token_max_age`
and `github.token_source`. Values under `never_on_box.patterns` skip the
secret-shape check, so the list can name token prefixes.

## What the linter cannot know

The linter has generic patterns only. It cannot recognize real-looking content
of these classes, so the profile owner lists them in `never_on_box.patterns`
and the linter applies each one, as a literal case-insensitive substring (no
regex, so no backtracking risk), to every string value except
`never_on_box.patterns` and `box_deny.paths`:

- private repository names and private folder names
- hostnames, machine serials and asset tags
- amateur radio callsigns and grid squares
- employer names and work account handles
- corpus file names and browser or password-manager profile names

A pattern match reports the pattern index, not the pattern or the value. An
empty or too-short pattern matches everything; the owner is responsible for
the list. Passing the lint is not proof a profile is safe to share.

## Placeholders and the example

The example uses `example.invalid` names and the documentation ranges
`192.0.2.0/24`, `198.51.100.0/24`, `203.0.113.0/24`. The placeholder rule
rejects unfilled templates (`<...>`, CHANGEME and friends); the documented
example values pass it by design. Replace them all in a real profile.

## Deviations from HANDOFF 7.1

The profile follows the owner's later decisions where they differ from the
key list in HANDOFF 7.1, and adds a few keys the rules need.

- `disk.unlock_method` is `manual`, `host`, `tpm` or `remote`. HANDOFF 7.1
  lists `passphrase | tpm | remote`. Reason: it follows the owner's decision
  D13.
- `github.token_source` is `broker`, `doppler_mint` or `manual`. HANDOFF 7.1
  lists `broker | doppler_mint`. Reason: it follows the owner's decision D5,
  option c.
- `doppler.prd_confirmed_by_owner` (optional, default false) is new. Reason:
  the owner decided that `prd` needs their explicit say-so, and the profile
  needs one explicit field that unlocks it. It is a self-attested speed bump,
  not an authority. Anyone who can edit the profile can set it. The real gate
  is the owner's own approval, which this lint cannot see or check.
- `image.pins` is a table holding `uv_version`, `base_image_digests` and
  `chromium_version`; HANDOFF 7.1 lists `image.chromium_version` beside
  `image.pins`. Reason: one table keeps the pins together.
- Added keys: `box.placement`, `claude.schedule_mode`, `safo.bundle_ref`,
  `doppler.prd_confirmed_by_owner`, and the optional `[kvm]` table. Added
  fail-closed checks that HANDOFF 7.1 does not ask for: hostname, account name,
  memory and duration formats, numeric ranges, the permission allow list, the
  dev-only config rule, and KVM hostile-content isolation.
