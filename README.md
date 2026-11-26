# Bladerunner

Bladerunner is the family of self-hosted CI runners. This repository holds the
runner client: `client/ra-remote`, the command that asks a runner to take a job,
and `client/ra-remote-selftest`, its self-test.

## The client

`ra-remote` sends work to a self-hosted runner and returns the result. It runs
only the jobs it is allowed to run.

## The privacy gate and the allow file

Before a job leaves the machine, the client checks it against a privacy gate.
A repository passes only if GitHub reports it public, or if its exact slug is
named in the allow file. A repository with no git remote passes only if its
absolute path is named in the allow file. Anything else is refused, and a refused
job never reaches the runner. The allow file is local to each machine and is not
stored in this repository.

`client/ra-remote-deny.template` is the template for the deny file, which lists
what must never be sent to a runner. `ra-remote` refuses to run without a deny file.

The client reads its control files from fixed paths:

- `/etc/ra-remote/deny` and `/etc/ra-remote/allow` are read first.
- While a system file is absent, the client falls back to
  `~/.config/ra-remote/deny` or `~/.config/ra-remote/allow-private` and prints a warning.

There is no environment override for either control file.

## Worktrees and dev folders

The client sends only worktrees that lie strictly below one of two fixed dev
folders, after symlinks and `..` are resolved:

- `~/.local/share/reach-around-dev`
- `~/.local/share/safo-dev/agents`

A folder that does not exist is skipped. The client refuses to run if neither exists.
There is no `RA_DEV_ROOT` override.

## Design notes

The design, the host inventory and the operating runbook are kept in private
notes and are not part of this repository. Ask the maintainer for them.

## Running the self-test

```sh
client/ra-remote-selftest
```

## License

Apache-2.0. See `LICENSE`. Security reports: see `SECURITY.md`.
