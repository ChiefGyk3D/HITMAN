# Runner profile keys

The runner scripts hold no site value. Every address, account name, file name and pin comes from a
simple `KEY=VALUE` env file generated from the box profile (see `docs/deployment/PROFILE.md`). Give it to a script with `--profile FILE` or `RA_PROFILE_ENV=FILE`; a
flag on the script overrides the file.

This file is a contract, not a linter. The schema linter in the profile branch is the place that
validates the profile itself; this repository does not import it. `bladerunner/runner/laptop/lib.sh` only reads the
env file and applies its own strict reader (below). Generate the env file from the already linted profile,
keep it private, and never commit it.

## Reader rules (enforced in `lib.sh`, `load_profile`)

- Data, never sourced: the file is parsed line by line, never executed.
- A regular file, not a symlink, owned by you or root, not group or world writable, at most 16 KiB.
- Each non-comment line is `KEY=VALUE`. `KEY` must be on the list below. Duplicates and unknown keys are
  refused with exit 2.
- A value uses only letters, digits, space and `. _ : / @ + ~ , -`. No quotes, `$`, backticks or
  semicolons.
- Errors name the line number or the key, never the value or the path.
- List values (`*_ADDRS`, `*_SUBNETS`) are comma separated.
- Key file names (`*_KEY_FILE`) are plain file names ending `.pub`. The script looks them up in the same
  folder as the env file, so a name can never point at another directory.

## Keys

The right column gives the matching key in the schema branch where one exists. The keys marked
"not in the schema yet" are consumed here and need adding to the schema in `phase1-profile-schema`
(a follow-up for that branch; nothing here depends on it being merged).

| Key | Meaning | Used by | Schema key |
| --- | --- | --- | --- |
| `RA_RUNNER_USER` | runner account name | 00 02 04 07 09 99 setup-all | `accounts.runner` |
| `RA_ADMIN_USER` | admin account allowed to ssh in (default: the user running the script) | 00 | `accounts.admin` |
| `RA_CLAUDE_RO_USER` | read-only diagnostics account name | 10 99 setup-all | `accounts.diag` |
| `RA_HOSTNAME` | hostname for the laptop | 00 setup-all | `box.hostname` (not in the schema yet) |
| `RA_CONNECTOR_ADDRS` | connector address or CIDR the laptop sees ssh arriving from; 02, 06, 10 and setup-all take exactly one entry, 07 takes any number | 02 06 07 10 setup-all | `network.connector_addresses` |
| `RA_RESOLVER_ADDRS` | the DNS resolver(s) the runner account may reach, port 53 only | 07 setup-all | `network.dns_resolver` |
| `RA_VLAN_SUBNETS` | the VLAN subnet(s) to drop by name in the egress filter | 07 | `network.vlan_subnet` |
| `RA_EGRESS_IPV6_POLICY` | explicit `allow-global` acknowledgement when the laptop has global IPv6 | 07 | none |
| `RA_RUNNER_KEY_FILE` | runner public key file name (`*.pub`), next to the env file | 02 setup-all | `ssh.runner_pubkey_file` |
| `RA_CLAUDE_RO_KEY_FILE` | diagnostics public key file name (`*.pub`), next to the env file | 10 setup-all | `ssh.diag_pubkey_file` |
| `RA_WIFI_CONNECTION` | NetworkManager Wi-Fi connection name to check (default: the active one) | 09 | `box.wifi_connection` (not in the schema yet) |
| `RA_NET_HELPER` | rootless network helper, `pasta` or `slirp4netns` (default `pasta`) | 03 04 setup-all | `runner.net_helper` (the example value there is a placeholder; the scripts need one of the two names) |
| `RA_IMAGE_TAG` | local tag for the built image | 04 05 setup-all | `image.pins.image_tag` (not in the schema yet) |

Tool pins are not profile keys. The base image digests, uv, the Pythons, Chromium, curl, git and every other
tool are pinned in `bladerunner/runner/tools.toml` (see `docs/deployment/runner-tools.md`); an old profile that still carries the
RA_UV_*, digest, Python, Chromium, curl or git keys is refused as an unknown key.

## What the runner account sees

Step 04 writes a pins file for the runner account with only `RA_IMAGE_TAG`. No address, account name or
hostname is copied into it. Step 05 reads that file with the same reader and refuses (exit 2) unless the tag
is well formed, and reads every tool pin from the staged `tools.toml`, which it refuses unless `ra-tools
validate` accepts it.

## Not site values (fixed in the scripts)

Paths (`/srv/ra-runner`, `/usr/local/lib/ra-runner`, `/etc/ra-runner.conf`), unit and table names, the ssh
port (22), the public base image names and tags used by `--resolve`, and the rule comment texts. These do
not identify a site.

## Example

`contracts/examples/runner.env.example` is a placeholder file with documentation addresses only.
