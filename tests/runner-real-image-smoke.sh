#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Manual runner-laptop smoke test. UNTESTED in CI. Usage: script SSH_DESTINATION
set -euo pipefail

[ "$#" -eq 1 ] || { echo "usage: $0 SSH_DESTINATION" >&2; exit 2; }
destination="$1"
work="$(mktemp -d "${TMPDIR:-/tmp}/ra-real-smoke.XXXXXX")"
trap 'rm -rf -- "$work"' EXIT
job_id="$(printf '%s' "$work" | sha256sum | cut -c1-16)"
bad_archive_id="$(printf '%s-bad-archive' "$work" | sha256sum | cut -c1-16)"
bad_requirement_id="$(printf '%s-bad-requirement' "$work" | sha256sum | cut -c1-16)"
mkdir -p "$work/sample/samplepkg"
printf '%s\n' '[build-system]' 'requires = ["setuptools>=75", "wheel"]' 'build-backend = "setuptools.build_meta"' >"$work/sample/pyproject.toml"
printf '%s\n' '[project]' 'name = "runner-phase-smoke"' 'version = "0.0.1"' >>"$work/sample/pyproject.toml"
printf '%s\n' 'VALUE = "phase split ok"' >"$work/sample/samplepkg/__init__.py"
command_b64="$(printf '%s\n' 'python -c "import samplepkg; assert samplepkg.VALUE == '\''phase split ok'\''"' | base64 -w0)"

tar -C "$work/sample" -cf - . | ssh "$destination" "put $job_id"
ssh "$destination" "run $job_id 3.11 1 1g 300 0 1 $command_b64"
ssh "$destination" "rm $job_id"
if tar -C "$work/sample" -czf - . | ssh "$destination" "put $bad_archive_id"; then
    echo "compressed archive was unexpectedly accepted" >&2
    exit 1
fi
printf '%s\n' '[build-system]' 'requires = ["sample @ https://example.invalid/sample.whl"]' >"$work/sample/pyproject.toml"
tar -C "$work/sample" -cf - . | ssh "$destination" "put $bad_requirement_id"
if ssh "$destination" "run $bad_requirement_id 3.11 1 1g 300 0 1 $command_b64"; then
    echo "direct build requirement was unexpectedly accepted" >&2
    exit 1
fi
ssh "$destination" "rm $bad_requirement_id"
echo "real-image phase split smoke passed"
