# Create the Bladerunner pool GitHub App

This is a one-time setup for the Bladerunner pool GitHub App owned by a personal
account. This pool App is a different GitHub App from the agent box App. The
helper creates the pool App through GitHub's manifest flow, sends returned
secrets directly to an operator-selected secret-manager command, and prints
only the App ID, slug, client ID, and installation URL.

The helper never puts the private key, webhook secret, or client secret in an
argument, environment variable, log, terminal stream, or file. It has no
default secret manager and refuses to start without an operator-supplied sink
command file.

## Before you start

Choose an App name and a public project URL. The examples below use
`example-app`, `https://example.invalid/app`, and
`example-owner/example-repo` only.

Prepare a regular JSON file containing exactly one sink executable and no
configured arguments. The only accepted path is
`/usr/local/libexec/hitman/secret-sink` (renamed from the legacy
`/usr/local/libexec/chatty-kathy/secret-sink` path during HITMAN consolidation),
with no symlink or alternate path.
The operator must install that file as a purpose-built, root-owned binary. The
binary and every directory above it must be root-owned and must not be group- or
world-writable. The binary must take the secret name as its only argument, read
the complete secret value from standard input, and never load user-controlled
code or configuration. Generic programs, interpreters, shells, and secret-manager
CLIs that load user configuration are not suitable.
For example:

```json
["/usr/local/libexec/hitman/secret-sink"]
```

For each returned secret, the helper starts that command with one additional,
non-secret final argument: `pem`, `webhook_secret`, or `client_secret`. The
secret value is the command's complete standard input. The helper discards the
command's standard output and standard error, supplies an empty environment,
uses `/` as its working directory, enforces a timeout, and requires exit status
zero. Configure the sink command so those three names map to separate entries
for the App.

Keep this command file free of credentials. Its path is the only sink-related
value passed on the helper command line. Unlike the executable, the command
file must be owned by the effective user and must not be group- or
world-writable. Remove the file when setup is complete if it is not part of an
approved operator configuration.

## Run the manifest flow

From the repository root, run:

```sh
python3 -I handler/github_app_manifest.py \
  --name example-app \
  --url https://example.invalid/app \
  --sink-cmd /path/to/example-sink-command.json
```

The helper opens a loopback page on a random `127.0.0.1` port. That page
automatically submits the manifest to GitHub. Review GitHub's page, make sure
the owner is your personal account, and click **Create GitHub App** once.

The local callback checks a random state value with a constant-time comparison,
accepts one code, and stops. It times out after 15 minutes. GitHub documents
that the conversion code expires after one hour, but this helper's shorter
listener limit applies.

The requested manifest is private and contains these permissions:

- Administration: write
- Actions: read
- Metadata: read

This is the pool App's complete ceiling. GitHub's REST page for
[self-hosted runners](https://docs.github.com/en/rest/actions/self-hosted-runners?apiVersion=2022-11-28),
read 2026-11-27, documents Administration write for creating a just-in-time
runner configuration at `POST /repos/{owner}/{repo}/actions/runners/generate-jitconfig`
and Actions read for the runner read operations used by the pool profile. The
pool App has no repository Contents or Pull requests write permission. Its
installation must use **Only select repositories** and be limited to the
selected private repositories that the pool serves. The agent box broker never
uses this App, its credentials, or its installation tokens. The separate agent
box App remains subject to the lower ceiling in `docs/architecture/broker-design.md`, which
denies Administration.

The webhook is inactive. **UNVERIFIED as of 2026-11-26:** GitHub may reject an
inactive webhook that has the placeholder URL
`https://example.invalid/inactive-webhook`. The helper treats that rejection as
a failure and does not weaken or retry the manifest.

After conversion, the helper prints the App ID, slug, client ID, and an install
URL. It does not print secret values. Open the install URL, choose **Only select
repositories**, and select only the private repositories that this pool serves,
such as `example-owner/example-repo`. Confirm the requested permissions before
installing.

## Failure handling

If the listener times out, the state does not match, GitHub redirects the
conversion request, the response is too large or malformed, or any sink command
fails, the helper stops. It does not retry the one-time conversion POST because
the outcome could be ambiguous. Run the complete manifest flow again with a new
state and code only after confirming that GitHub did not create the App.
