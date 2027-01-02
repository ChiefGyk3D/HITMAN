# Runner tools: one manifest

`bladerunner/runner/tools.toml` is the only list of what the runner image contains.
Nothing else in this repository names a tool, a version or a checksum: not the Containerfile, not
`05-build-image.sh`, not the profile. The image build installs from it, the smoke check runs every entry, and
the Proxmox builder reads the same file unchanged.

`bladerunner/runner/ra-tools` is the reader. It is bash and awk only, so it runs in the bare Debian base image, on the
runner laptop and on a Proxmox build host. It parses a strict TOML subset (below), checks every value against a
narrow character set, and then acts.

## The format

A manifest is the key `schema_version` set to `"1"` (`schema_version = "1"`), then `[[tool]]` entries, then `[[pip_dep]]` entries. Only these lines
are accepted: comments, blank lines, table headers, `key = "string"` and a one-line `key = ["a", "b"]`. No
escapes, inline tables, multi-line values or other tables; `ra-tools validate` refuses them with the line
number. Any TOML parser reads the file, and a test checks that `ra-tools` and Python's `tomllib` agree on every
key and value.

Every `[[tool]]` carries these keys:

| Key | Meaning |
| --- | --- |
| `name` | unique, lowercase; the name smoke output and errors use |
| `kind` | how it gets into the image: `apt`, `image`, `uv-python`, `download` or `pip` |
| `version` | the exact pinned version; never `latest` |
| `purpose` | one line: which CI job or runner function needs it |
| `check` | the version command, run by the smoke check under `PATH=/usr/local/bin:/usr/bin:/bin` |
| `expect` | text the output of `check` must contain |

Two more keys may appear on any `[[tool]]`:

| Key | Meaning |
| --- | --- |
| `released` | the publisher's release date, `YYYY-MM-DD` (UTC), checked against the publisher page, release API or package index. Required for every kind except `apt`. |
| `hold_waiver` | a recorded reason of 12 or more characters. The only way to pin an entry released less than 7 days ago, for a Critical or High security fix. |

Kind-specific keys, all required for their kind and refused on any other:

| Kind | Extra keys | Installed by |
| --- | --- | --- |
| `apt` | none (`name` is the Debian package, `version` its exact version) | `ra-tools install-apt` |
| `image` | `ref` (image name and tag, no digest), `digest` (`sha256:` and 64 hex) | `COPY --from` in the Containerfile; `ref@digest` is a build argument |
| `uv-python` | none (`version` is the full `3.X.Y`) | `uv python install`, then the `/usr/local/bin/python3.X` links |
| `download` | `url` (https, contains `{version}`), `sha256`, `archive` (`tar.gz`, `tar.xz`, `zip` or `raw`), `member` (path inside the archive, not for `raw`), `dest` (file name in `/usr/local/bin`) | `ra-tools install-downloads`: fetch, check the sha256, unpack, install |
| `pip` | none (the closure is in the `pip_dep` entries) | `ra-tools install-pip` into `/opt/ra-tools`, linked into `/usr/local/bin` |

Every `[[pip_dep]]` carries `name`, `version`, `released`, `sha256` and, when it needs other packages, `requires` (the names of the locked packages it requires, taken from the `# via` lines of `uv pip compile`), and `sha256` is a one-line array holding every wheel hash `uv`
accepts for that release. The set is the full closure of the `pip` tools; `install-pip` installs it with
`--require-hashes --no-deps --only-binary :all:`, so nothing outside the lock can be installed and nothing is
resolved at build time. Two checks keep the lock closed: `ra-tools validate` refuses a `pip_dep` whose `requires` names a
package that is not itself locked, and after the install `uv pip check` runs inside the target environment and fails
the build on any missing or conflicting dependency. `ra-tools validate` refuses a `pip` tool that has no matching `pip_dep`, a `download`
that needs `unzip` or `xz-utils` when the manifest does not install them, and a manifest without `debian`,
`node`, `uv`, `python3.11`, `python3.12`, `python3.13` and `curl`.

## What reads it

| Command | Used by |
| --- | --- |
| `ra-tools validate FILE` | 05 before any build, and the Containerfile pin gate |
| `ra-tools build-args FILE` | 05: the `--build-arg` list (three image references with digests, uv and the three Python versions) |
| `ra-tools install-apt FILE` | Containerfile: one `apt-get install` of every `apt` tool at its exact version |
| `ra-tools install-downloads FILE [BINDIR]` | Containerfile |
| `ra-tools install-pip FILE VENV [BINDIR]` | Containerfile |
| `ra-tools record FILE` | Containerfile: writes `/etc/ra-image-versions` |
| `ra-tools smoke-list FILE` | `smoke_tools` in `laptop/lib.sh`: the smoke check |
| `ra-tools get FILE NAME FIELD`, `dump FILE` | other builders, tests |

The Containerfile refuses the build when a build argument differs from the manifest it carries, so the two
cannot drift. `RA_TOOLS_DRY=1` makes the `install-*` commands print what they would run.

The smoke check (`smoke_tools`, called from `build_check_promote` after the Python-link check) runs, in the
candidate image with `--network none --read-only --cap-drop ALL`, the `check` of every entry and demands its
`expect` text. A tool that is missing, prints another version or prints nothing fails the build, and the
service tag does not move.

## The Proxmox builder

The Proxmox golden-image builder consumes this same file unchanged: copy `bladerunner/runner/ra-tools` and
`bladerunner/runner/tools.toml` next to its build, run `ra-tools validate`, then `build-args`, `install-apt`,
`install-downloads` and `install-pip` (the venv interpreter is `/usr/local/bin/python3.13`, so run it after the
`uv-python` step), and `smoke-list` for the post-build check. The `debian`, `node` and `uv` entries carry image references and digests; how a VM build turns those into a base system stays in the builder. It adds no list of its own. If it
needs a tool the laptop image does not, that tool goes into `tools.toml`, where the laptop build and its smoke
check pick it up too.

## The 7-day hold, enforced

`ra-tools validate` (and so 05 and the Containerfile gate) refuses an entry whose `released` date is less than 7 days
before today's UTC date (`date -u`), a date in the future, an impossible date, and a missing `released` on any
`image`, `uv-python`, `download` or `pip` tool or any `pip_dep`. A release exactly 7 days old passes. The only override
is `hold_waiver = "<reason>"` on that entry (12 or more characters, for a Critical or High security fix); validate
prints every waived entry, and refuses a waiver on an entry that already passes the hold. Nothing else (no
environment variable) changes the date or the window.

Manual-review class: `apt` packages have no release date a program can read from the Debian archive, so they carry no
`released` key and the hold cannot be enforced for them. `ra-tools validate` lists them by name on every run, and a
human checks each one against the Debian changelog or security tracker when a pin changes; the tracking item for this
class is the dated pin comment in `tools.toml`.

## Changing a pin

1. Pick a release that is at least 7 days old; if the newest is younger, take the previous one. (2026-11-25: uv
   0.13.10 was one day old, so `uv` is 0.13.8; gh 2.105.0 was exactly seven days old, so `gh` is 2.104.0.)
2. Download artifacts, compute or compare the sha256 against the publisher's checksum file, and put the new
   `version`, `url`/`sha256` and `expect` in the entry. For Python tools change the `version`, then regenerate the lock:
   `uv pip compile in.txt --generate-hashes --python-version 3.13 --python-platform x86_64-manylinux_2_28 --exclude-newer <date 7 days back>`
   and replace the `[[pip_dep]]` entries.
3. `05-build-image.sh --resolve` prints the registry digest of each image next to the pinned one.
4. `bash tests/runner/tools.sh`, then the full runner tests; the next image build runs the smoke check.
5. A change to `tools.toml` is a change to the installed payload: it needs the same inspection record and
   `--verify-sums` entry as any staged source file.

Debian package versions are the trixie and trixie-security archive state on the pin date. The archive publishes
no release date, so they are the manual-review class above and the 7-day hold cannot be proven for them; a pinned version that leaves the archive makes
the build fail loudly rather than install something else.

## What the audit of the GYST workflows found

Read from `git-your-ship-together` `python-ci`, `bash-ci`, `tofu-ci`, `security`, and `arduino-ci` (2026-11-25,
updated 2026-12-23 for `agent-47#76`): Python matrix jobs need `git`, `uv`, the three Pythons, `ruff`, `mypy`,
`pytest`, `pytest-xdist`; bash jobs need `shellcheck`, `shfmt`, `bats`, `yamllint`, `jq`, `yq`; every workflow
lints workflows with `actionlint` and `zizmor`; secret scans need `gitleaks`; tofu jobs need `tofu`, `tflint`,
and `opa`; Arduino jobs need `arduino-cli`; runner and SAFO jobs need `curl`, `gh`, `openssh-client`, `rsync`,
`node`, and Chromium.

### GYST CI parity additions (`agent-47#76`)

Added on 2026-12-23 to close the offline GYST parity gap:

- `rsync` (`kind = "apt"`, Debian trixie `3.5.0+ds1-0+deb13u2`, manual-review apt class): installed in the base
  runner image, `visual`, `py311`, `py312`, `py313`, and `node` profiles.
- `gitleaks` (`kind = "download"`, `8.30.1`, released `2026-03-21`, `tar.gz`, sha256 matching GYST `security.yml`):
  installed into `/usr/local/bin/gitleaks` for offline commit and working-tree secret scans.
- `opa` (`kind = "download"`, `1.22.0`, released `2026-10-29`, raw static binary, sha256 matching GYST `tofu-ci.yml`):
  installed into `/usr/local/bin/opa` for offline `opa fmt`, `opa check --strict`, and `opa test`.
- `Containerfile.node` adds `jq`, `openssh-client`, and `rsync` (about 2 MB total, keeping Python, `uv`, and
  Chromium out of the Node image) so `ssh-keygen`, `jq`, and `rsync` are present during `safo-suite --check`
  and Node test helper steps.

### GYST v1.47.0 reconciliation and `gyst-sec` profile (`HITMAN#2`)

Added on 2027-01-02 against GYST `v1.47.0` (`@e85dfdb8`, enforcing the 7-day release hold):

- `hadolint` (`kind = "download"`, `2.15.1`, released `2026-07-31`, raw static binary, sha256 matching GYST
  `container-release.yml`): installed into `/usr/local/bin/hadolint` for offline Dockerfile linting under
  `--network none`.
- `gyst-sec` profile (`bladerunner/runner/profiles/Containerfile.gyst-sec`): dedicated offline security and lint
  `run2` profile carrying Python 3.13, `ZIZMOR_OFFLINE=true`, and the full Tier 1 offline toolset (`gitleaks`,
  `zizmor`, `actionlint`, `shellcheck`, `shfmt`, `hadolint`, `yamllint`, `ruff`, `mypy`, `opa`, `tofu`, `tflint`,
  `jq`, `yq`, `openssh-client`, `rsync`, `uv`), without Node or Chromium. Consumed by `ra-remote --profile gyst-sec`
  and SAFO `--preset sec-sweep`.

### Version alignment plan (`zizmor`, `ruff`, and `pytest-xdist`)

Three Python-installed (`kind = "pip"`) tools in `tools.toml` currently sit slightly ahead of or behind GYST v1.47.0 pins:

- `zizmor`: `tools.toml` pins `1.32.0` (`2026-11-02`), while GYST v1.47.0 workflows pin `1.30.1` via
  `zizmor-action`. `tools.toml` intentionally keeps `1.32.0` rather than downgrading a security linter.
- `ruff`: `tools.toml` pins `0.17.5` (`2026-11-12`), while GYST v1.47.0 `python-ci.yml` still defaults to `0.17.3`
  and GYST's `requirements-dev.txt` bumped to `0.17.8` on `2026-12-28` (inside the 7-day release hold relative to
  `2027-01-02`; eligible on or after `2027-01-04`). Reconcile in a scheduled `uv pip compile` lock bump once
  `python-ci.yml` and `tools.toml` target the same 7-day-held release.
- `pytest-xdist`: `tools.toml` pins `3.8.0` (`2025-07-01`), while GYST v1.47.0 `.github/requirements/pytest-xdist.txt`
  pins `3.9.0`. Reconcile in the same scheduled `uv pip compile` lock bump once its upstream PyPI release date is
  verified against the 7-day hold.

`tests/runner/gyst-parity.sh` checks that `tools.toml` carries every required offline GYST parity tool, verifies
the exact GYST-matched download pins (`gitleaks`, `opa`, `hadolint`, `shellcheck`, `shfmt`, `actionlint`, `tofu`,
`tflint`), checks profile Containerfile coverage (including `Containerfile.gyst-sec`), and supports optional live
comparison against a GYST checkout (`GYST_DIR`).

### Two-tier offline vs networked scanner boundary

Phase 2 of every BladeRunner job runs strictly with `--network none`, `--read-only`, and `--cap-drop ALL`.
To preserve that zero-egress guarantee, CI scanners are split into two tiers:

- **Tier 1 (Offline Phase 2, baked into `tools.toml` and `gyst-sec`/`py311`/`py312`/`py313`/`visual` profiles)**:
  - **Offline local tools** that operate purely on the checked-out tree with no network access: `ruff`, `mypy`,
    `pytest`, `pytest-xdist`, `shellcheck`, `shfmt`, `hadolint`, `bats`, `yamllint`, `actionlint`,
    `zizmor --offline` (`ZIZMOR_OFFLINE=true` in `gyst-sec`), `gitleaks`, `opa`, `tofu fmt`/`validate`, `tflint`
    offline rules, `jq`, `yq`, `openssh-client`, `rsync`, and `uv` (operating on pre-installed or cached
    environments only).
  - **Local CLI-only presence (`gh`)**: `gh` is installed solely for local CLI flag verification, `--help`
    checks, and stub/mock tests. It cannot perform live GitHub API calls in Phase 2: `--network none` refuses
    all network egress and zero GitHub credentials exist in the container.
- **Tier 2 (Networked / DB-backed scanners, kept OUT of Phase 2 `--network none` and `gyst-sec`)**:
  - `trivy 0.76.1`: requires OCI vulnerability databases (`ghcr.io/aquasecurity/trivy-db:2`) and IaC check
    bundles (`check.trivy.dev`). Image-baked DBs go stale within hours and have no reproducible upstream SHA-256
    manifest pin without an out-of-band read-only DB refresh mount.
  - `semgrep 1.190.0`: GYST `security.yml` fetches remote registry packs (`p/github-actions`, `p/secrets`,
    `p/python`, `p/dockerfile`, `p/terraform`) live from `semgrep.dev:443` and pulls a 50+ package Python closure
    with no hash-pinned offline community ruleset artifact in GYST v1.47.0.
  - `pip-audit 2.10.1`: queries live advisory APIs (`api.osv.dev`, `pypi.org`) at scan time with no official
    hash-pinnable standalone offline database bundle; fails immediately under `--network none`.

GitHub Actions-only steps (`actions/checkout`, `actions/cache`, `step-security/harden-runner`) and Doppler secret
fetches also stay out of the runner images because jobs never receive secrets here. Tier 2 scanners continue to
run in GYST `security.yml`, `tofu-ci.yml`, `container-release.yml`, and `verify-published.yml` under
`harden-runner` block mode; adding any Tier 2 scanner to `gyst-sec` later requires a hash-pinned offline bundle
or a separate read-only refresh mount outside Phase 2, never enabling networking during Phase 2.

## The OpenSSH client (`openssh-client`, chatty-kathy#35)

The image installs the Debian `openssh-client` package, which carries `ssh-keygen`. The SAFO test suites run
`ssh-keygen` to make throwaway ed25519 keys and to sign and verify; without it a SAFO run on the runner ends in
thousands of setup errors (SAFO#720). It is an `apt` entry like `git` and `curl`: `1:10.0p1-7+deb13u4`, the trixie
version read from the Debian source data (`https://sources.debian.org/api/src/openssh/` and
`https://security-tracker.debian.org/tracker/source-package/openssh`) on 2026-11-29. `ra-tools install-apt` installs
it at that exact version, `/etc/ra-image-versions` records it, and the smoke check runs `dpkg-query -W openssh-client`
and demands the pinned version. Residual: the packages `openssh-client` depends on (for example `libedit2`,
`libfido2-1`, `libgssapi-krb5-2`) are resolved from the archive at build time and are not pinned; their versions are
recorded after the build, like every other apt dependency (see the residual note in `Containerfile.runner`).

At run time `ssh-keygen` needs no network and no root. It needs a writable directory for the key files (`/tmp` or
`/scratch`, both tmpfs under the entrypoint) and a passwd entry for the running uid (INFERRED: podman adds one for
`--userns=keep-id`; verify with the runbook below). The tests do not use the `ssh` binary against any host.

Rebuild and verify, run ON THE RUNNER LAPTOP (the build and every `podman` line run as the unprivileged runner user;
only the `sudo -u` wrapper needs elevated rights; the `cd /` matters because the runner cannot read your current
directory). `<RUNNER>` is the runner account, `<IMAGE_TAG>` the tag in the pins file (`RA_IMAGE_TAG`):

```
(cd / && sudo -u <RUNNER> -H bash /srv/ra-runner/build/laptop/05-build-image.sh \
    --pins /srv/ra-runner/build/laptop/ra-pins.env --user <RUNNER> --rebuild --apply)
```

That script builds a candidate tag, runs the smoke check (which now includes `openssh-client` at the pinned
version), and moves the service tag only when everything passes. The same command works as the runner user itself
without the `sudo -u <RUNNER> -H` part. Then prove `ssh-keygen` inside the image, read-only, no network, as the
entrypoint runs it (run as the runner user, or through `sudo -u <RUNNER> -H`):

```
(cd / && sudo -u <RUNNER> -H podman run --rm --pull=never --network none --read-only --userns=keep-id \
    --cap-drop ALL --security-opt no-new-privileges --tmpfs /tmp:rw,nosuid,nodev,size=64m,mode=1777 <IMAGE_TAG> \
    sh -c 'dpkg-query -W openssh-client; ssh-keygen -q -t ed25519 -N "" -f /tmp/k && ssh-keygen -l -f /tmp/k.pub')
```

Expected: `openssh-client` and `1:10.0p1-7+deb13u4` on the first line, then a `256 SHA256:... (ED25519)` line, exit 0.

## Known limits

- The 7-day hold trusts the build host's clock: `ra-tools` reads `date -u` on the machine that builds, so a host that controls its own clock controls the build.
- A `hold_waiver` is a recorded, human-reviewed reason, not a validated one: the validator checks only that it is present and 12 or more characters.
