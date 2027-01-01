# Runner dependency-install phase

Status: Option A is implemented as the interim control. Option B is the target tracked on the
HITMAN roadmap (`docs/roadmap.md`), originating from the initial security inspection (finding 1, Critical).

## Image pinning boundary

Every tool in the runner image is listed in `bladerunner/runner/tools.toml` and pinned there: the three base images by
digest, uv by version and image digest, the three Python release numbers, every apt package by exact Debian
version, every download by sha256, and the Python tools by a hash-locked closure. This is not a fully
reproducible build. The apt dependencies pulled in beside the pinned packages are transitive apt dependencies
resolved at build time, and `apt-get update` resolves mutable repository metadata. The uv
Python artifact download is not verified by an owner-supplied digest. Recording installed versions
afterward does not verify those inputs; the smoke check does confirm that every tool reports the pinned version.

## The original problem

In phase 1 of a job with dependencies (`DEPS=1`), `ra-runner-entrypoint` runs a container with:

- the whole job directory mounted read/write at `/job` (the full source tree under `/job/src`),
- network on (`RA_NET_MODE`, default `pasta`), and, with the egress filter (07), default-allow to
  public hosts (the filter blocks private ranges only),
- installers that can run code: `npm ci` runs package lifecycle scripts, `uv pip install -e .` runs the
  project's own build backend, and a source distribution (sdist) of a Python dependency runs its build
  code. A compromised dependency can therefore read the source and send it to any public host, or
  modify the source before phase 2 runs.

Hash pinning (`--require-hashes`, `package-lock.json` integrity) limits WHICH artifact is installed. It
does not limit what an installed artifact does while it installs. This is the accepted residual risk the
design notes name; the finding is that the accepted risk is larger than the notes say.

## What the entrypoint does today

```
phase 1 (only with deps): podman run --network <pasta|slirp4netns>
    -v job/src:/job/src:ro -v job/deps:/job/deps:rw -v job/cache:/cache:rw
    PATH=/usr/local/bin:/usr/bin:/bin; workdir /scratch (the script creates /scratch/manifests); fresh empty job/deps
    UV_NO_CONFIG=1; UV_PYTHON_DOWNLOADS=never; UV_PYTHON_PREFERENCE=only-system
    no /run/ra-command mount
    copy requirements-dev.txt to scratch; uv --no-config with an explicit system interpreter
    parse only `build-system.requires` with `python3 -I`; accept PEP 508 names, optional extras,
    version specifiers, and markers from a strict safe character set; install those requirements as wheels
    uv venv; uv pip install --require-hashes --only-binary :all: -r requirements-dev.txt
    copy package manifests to job/deps/worker; npm ci --ignore-scripts
    npm_config_ignore_scripts=true
phase 2: podman run --network none with writable source and dependency mounts, but no cache mount
    if pyproject.toml declares [build-system] or [project] (`ra-build-requires --is-package`), run
    uv pip install --no-build-isolation --no-deps --no-index -e .; pyproject.toml files with neither (tool-config-only files) skip editable install
    run the host-only command file mounted read-only at /run/ra-command
```

The cache is per job and deleted with that job, so no writable cache is shared across jobs.
Phase 2 cannot alter it. Phase 1 recreates the dependency directory before every networked run, so a
previous offline phase cannot plant a program that a later networked phase executes.
`--no-deps` skips phase 1 and needs dependencies already present in that job.

Build requirements are deliberately unpinned and unhashed. The parser rejects direct references, URLs,
VCS references, options, and oversized input, but it does not require exact versions or hashes. Phase 1
installs the declared requirements as wheels with network access. Phase 2 then executes the project build
backend with no network. This is accepted risk because the runner receives public-only code and holds no
secrets or private source. A compromised or replaced build-requirement wheel can poison that job's
dependency directory during phase 1, but code from it does not run with network access after the source
becomes writable in phase 2. This is a containment decision, not supply-chain verification.

The manual real-image proof is `tests/runner-real-image-smoke.sh`. It is intentionally UNTESTED in CI
because it requires the built image, runner account, egress policy, and SSH forced command on the owner's
runner laptop.

## Option A: install hardening (implemented interim)

Keep the two-phase shape and harden the networked phase:

- `npm ci --ignore-scripts` (no lifecycle code),
- `uv pip install --only-binary :all:` (no sdist build code), and move `-e .` to phase 2 (no network),
- mount `/job/src` read-only in phase 1, write the venv and npm installation under `/job/deps`, and do
  not mount `/run/ra-command` until phase 2.

Trade-offs:

- Smallest change, almost no new code, easy to review.
- Networked package tools can still read the read-only source. Option A removes writable-source and
  command exposure and disables the known install-time execution paths, but it is not the structural
  no-source boundary provided by Option B.
- Packages that need a lifecycle script to work (native add-ons, browser downloaders) break and need an
  explicit allow step; sdist-only dependencies need a wheel or an exception.
- A hostile wheel's import-time code can still run when the command imports it in phase 2. That code has
  access to the job source but phase 2 has `--network none`.
- A compromised phase-1 tool or artifact can poison the writable dependency or cache directories. The
  cache is per job now, so poisoning is contained to that job rather than shared across jobs.

## Option B: fetch dependencies with no source mounted, install offline

Split phase 1 in two:

1. **Fetch** in a container that gets only the lock files (`requirements-dev.txt`, `worker/package.json`,
   `worker/package-lock.json`) copied into a scratch directory. Network on, no source mounted, scripts
   disabled. It writes wheels and the npm cache to `/cache` (or to `/job/deps`).
2. **Install** in a second container with `--network none` and the source mounted: `uv pip install
   --offline --require-hashes`, `npm ci --offline`, then lifecycle scripts only if the owner allows them
   (`npm rebuild`). Lifecycle code now runs with the source present but with no network, so it cannot
   send the source anywhere.

Trade-offs:

- Closes the exfiltration path: code that runs with the source has no network; code that has network has
  no source.
- Needs entrypoint changes and two container runs per job; build dependencies of sdists must also be
  fetched in step 1 (or require wheels only).
- Integrity risk drops but remains for step 2 (a hostile package can still modify the source in the job
  directory, same trust level as phase 2 today).
- No shared state beyond the per-job cache, so no cross-job poisoning.

## Option C: a separate no-source dependency-cache container

A dedicated fetch container (long-lived or started per lock-file hash) with network and never any job
source. It is given only the lock-file contents, builds a cache keyed by the sha256 of those files, and
exports it. Jobs mount the cache read-only and install offline in `--network none`.

Trade-offs:

- Strongest separation and fastest repeat jobs (a cache hit does no download at all).
- Most infrastructure: a cache lifecycle, eviction, a second image or entry point, and a fetch container
  that itself runs untrusted install code with network (it holds only lock files, which for a public repo
  are public).
- Cache poisoning across jobs becomes the new risk. Mitigations: key by the lock-file hash, mount
  read-only, verify artifact hashes when the cache is read, never share a cache between repositories of
  different trust.
- Needs more design and tests than A or B.

## Recommendation

1. **Interim: Option A, implemented.** It removes npm lifecycle execution and Python source builds from
   the networked phase, makes source read-only there, omits the command, and moves the project build
   backend to the network-off phase.
2. **Target: Option B, ChiefGyk3D/Reach-Around#851.** It gives a structural guarantee that networked
   dependency tools receive lockfiles but no source, and avoids the cache-sharing risk of C.
3. **Option C only if** repeated downloads become the bottleneck.

## Decision record

Owner decision: Option A interim with Option B as the target (ChiefGyk3D/Reach-Around#851),
2026-11-24.

# Related decisions taken in the same inspection fixes

## Chromium `--no-sandbox` (inspection minor note)

Decision: keep the flag, constrain it, document it. Chromium's own sandbox needs user namespaces or
`CAP_SYS_ADMIN`, which the job container deliberately lacks (rootless, `--cap-drop ALL`, default seccomp,
`no-new-privileges`), so removing the flag would break `--visual` runs and the only way to restore the
sandbox would be to weaken the container. The container is the sandbox: read-only root, no capabilities,
memory and pid limits, only the job directory mounted, and no network in phase 2.

Constraint added: the `ra-chromium` wrapper refuses to start (exit 126) unless loopback is the only
network interface, so `--no-sandbox` cannot run in the networked dependency phase. This is a guard against
misuse, not a boundary against hostile job code, which could call `/usr/bin/chromium` directly; the
container limits above are the boundary. The wrapper also drops extensions and background networking.

## 20auto-upgrades (inspection minor note)

`99-uninstall.sh --undo-bootstrap` no longer removes `/etc/apt/apt.conf.d/20auto-upgrades`. It is the
standard package-owned switch for the daily update timers and may predate this series; `00-bootstrap.sh`
writes it only when it is absent and never replaces an existing one.
