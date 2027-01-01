# Runner image recipe and failure log

This page records what a Bladerunner runner image needs and the nine failures
we hit while getting one to pass. Each entry has the error text, the cause and
a one-line fix. Use it with [build-your-own-runner.md](build-your-own-runner.md).

Placeholders only: `RUNNER_HOST`, `RUNNER_USER`. Date of the measurements:
2026-11-25.

## Corrected recipe (summary)

The image is built from `bladerunner/runner/Containerfile.runner` (with tool pins in `bladerunner/runner/tools.toml` and `bladerunner/runner/ra-tools`), incorporating all nine points that the first build missed:

- Python 3.11, 3.12 and 3.13 installed with uv at build time, each linked into
  `/usr/local/bin` as `python3.11`, `python3.12`, `python3.13`.
- A `python3` wrapper in `/usr/bin` (uses the job venv first, else the newest
  uv Python) so tests with a clean PATH still find an interpreter.
- `npm` and `npx` linked into `/usr/bin`.
- The build-requirements parser (`ra-build-requires`) copied into
  `/usr/local/bin`.
- `curl` and `git` installed.
- No `USER` line. `podman image inspect` must show an empty user.
- A cache directory the job user can write, supplied by the launcher mount.

## Observed result on the author's runner

These measurements were observed on the author's runner during initial bring-up (2026-11-25). The build recipe (`bladerunner/runner/Containerfile.runner`), launcher (`bladerunner/runner/ra-runner-entrypoint`), tool manifest (`bladerunner/runner/tools.toml`), and offline test suite (`tests/runner/run.sh`) are now committed in this repository; run `bladerunner/runner/laptop/05-build-image.sh` (or `11-install-profiles.sh`) and `tests/runner-real-image-smoke.sh` to reproduce and verify the image on your own host.

- The probe passes: phase 1 and phase 2 exit 0 (Python 3.13.18, ruff 0.17.5,
  pytest 9.2.0; mypy passes on the repository).
- After adding curl, all 149 tests of `tests/test_verify_support_redirect.py`
  passed on the runner in 24 seconds. There is no file ownership problem;
  an earlier guess that there was one was wrong.
- A real 456-test suite ran on the runner in about 5 minutes on 4 CPUs.

## Failure log

1. **Error:** `No interpreter found at path /usr/local/bin/python3.13`.
   **Cause:** the image had no Python at the paths the launcher uses
   (`/usr/local/bin/python$X.Y`); the Containerfile installs Python under
   `/opt/uv-python` without links.
   **Fix:** link each uv Python into `/usr/local/bin` as `pythonX.Y`, and
   `python3` to `python3.13`.

2. **Error:** `Failed to initialize cache at /cache/uv: Permission denied`.
   **Cause:** a `USER root` line in the derived image. The launcher runs with
   `--userns=keep-id`, `--cap-drop ALL` and a `0700` host cache folder, so the
   process must not be forced to another user.
   **Fix:** build with no `USER` line.

3. **Error:** `cp: cannot create regular file /scratch/manifests/requirements-dev.txt`.
   **Cause:** phase 1 used `--workdir /scratch/manifests`; podman creates a
   missing workdir as container root on a fresh tmpfs, so the job user cannot
   write in it.
   **Fix:** make the phase 1 workdir the tmpfs root `/scratch`; the script
   creates `manifests` itself.

4. **Error:** `/usr/local/bin/ra-build-requires: No such file`.
   **Cause:** the image predated the build-requirements parser.
   **Fix:** `COPY` the parser into `/usr/local/bin` and rebuild.

5. **Error:** `/usr/bin/npm: No such file`.
   **Cause:** the launcher calls `/usr/bin/npm`; the image installed it in
   `/usr/local/bin`.
   **Fix:** symlink `npm` and `npx` into `/usr/bin`.

6. **Error:** a test run with a clean PATH finds no `python3`. (Exact message
   INFERRED; it varies by test.)
   **Cause:** the image had no `python3` on the default path.
   **Fix:** add the `/usr/bin/python3` wrapper from `Containerfile.runner`.

7. **Error:** `usage error: trusted curl is not available` (about 30 tests that
   run real curl).
   **Cause:** the image had no curl; the Containerfile installs it but the
   first image was built before that line existed.
   **Fix:** `apt-get install curl` in a derived layer (still no `USER` line).
   After this, all 149 tests of `test_verify_support_redirect.py` passed.

8. **Error:** the archive extractor refuses a worktree archive (trailing
   padding too large; exact message INFERRED).
   **Cause:** GNU tar pads the end of an archive by up to 10752 bytes; the
   extractor allowed 10240.
   **Fix:** send with a one-block tar (`tar -b 1`), and set the extractor limit
   to `MAX_TRAILING_BYTES = 21 * 512`.

9. **Error:** the sender refuses the folder (public-check guard; exact message
   INFERRED).
   **Cause:** the git remote is not a `github.com` URL (for example a local
   clone).
   **Fix:** use a real clone of the public GitHub repository.

## Build-time verification

All nine fixes above are now integrated into `bladerunner/runner/Containerfile.runner`, `bladerunner/runner/ra-runner-entrypoint`, `bladerunner/runner/ra-archive-extract`, and `bladerunner/runner/laptop/05-build-image.sh`. The image build runs `smoke_tools` automatically via `bladerunner/runner/laptop/lib.sh` so a missing binary, broken link, or version drift fails the build before promotion.
