# agent-box

A profile-driven toolkit for always-on Claude agent machines on apt-family Linux
(Debian, Ubuntu and derivatives) or a Proxmox VM image. One profile file holds
every site value; scripts and images hold none.

Status: design stage. Nothing here is installed or run yet.

Placeholders only in this repository: no hostnames, addresses, keys, serials,
callsigns or employer names.

## Baseline image and acceptance checks

Proxmox runner images must start from the corrected runner image recipe and
pass the probe plus the image acceptance checklist before use. The recipe and
the nine failures behind it are in
[docs/runner/image-recipe-and-failure-log.md](docs/runner/image-recipe-and-failure-log.md);
the checklist, probe and build order are in
[docs/runner/build-your-own-runner.md](docs/runner/build-your-own-runner.md).
