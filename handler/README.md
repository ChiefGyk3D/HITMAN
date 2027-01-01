# Handler

Handler contains administrative utilities for bootstrapping external integrations without exposing credentials to logs, arguments, or process environments.

## Utilities

### `handler/github_app_manifest.py`

A standard-library-only helper that creates a personal-account GitHub App through GitHub's manifest conversion flow (intended for the Bladerunner pool GitHub App with least-privilege `Administration: write`, `Actions: read`, and `Metadata: read` permissions).

## Secret-Sink Streaming Model

`github_app_manifest.py` never writes returned credentials (`pem`, `webhook_secret`, or `client_secret`) to disk, command-line arguments, environment variables, stdout, or stderr:

- The operator provides a JSON file (`--sink-cmd`) containing a single-element list naming the exact allowed executable:
  ```json
  ["/usr/local/libexec/hitman/secret-sink"]
  ```
- **Path Rename Note:** During HITMAN consolidation, the allowed sink executable path was updated from the legacy `/usr/local/libexec/chatty-kathy/secret-sink` path to `/usr/local/libexec/hitman/secret-sink`.
- The helper verifies that the sink binary and every parent directory up to `/` are root-owned and not group- or world-writable, with no symlinks.
- For each secret field (`pem`, `webhook_secret`, `client_secret`), the helper invokes the sink with the field name as its sole argument, streams the secret bytes over stdin, runs with an empty environment and `/` as working directory, discards stdout and stderr, enforces a timeout, and requires exit status `0`.
- Only non-secret identity metadata (App ID, slug, client ID, and installation URL) is printed to the operator.

## Usage and Documentation

```bash
python3 -I handler/github_app_manifest.py \
  --name example-app \
  --url https://example.invalid/app \
  --sink-cmd /path/to/sink-command.json
```

For full setup instructions, permission boundaries, and failure handling, see [docs/deployment/github-app-setup.md](../docs/deployment/github-app-setup.md).

## Tests

```bash
python3 -I -m unittest tests/test_github_app_manifest.py
```
