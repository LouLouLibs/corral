---
name: corral-docker
description: Use on the host for corral docker commands to load images, manage local Docker or Podman containers and diagnose runtime or proxy failures. Inside the cage use corral-inside-docker.
---

# Manage a Docker or Podman cage

Replace `P` with the policy path. Check the project mount in the preview.
Corral uses the policy's project if it exists here, otherwise the current
directory. Override with `--project DIR`.

```bash
corral docker --policy P sessions
corral docker --policy P --print       # preview without staging
corral docker --policy P up --detach   # wait for readiness and return
corral docker --policy P shell
corral docker --policy P down          # remove the cage and any proxy
```

- Exiting a shell leaves the cage running. There is no Slurm time limit.
  `down` ends every agent in the session. Restart to apply policy edits.
- Repeat `--session NAME` and any project, runtime or image overrides
  with `shell` and `down`. Named sessions append `-NAME` to the hostname.
- The read-only cage drops all capabilities. Fenced mode pairs it
  (`--network none`) with a host-network proxy over `/run/corral/egress.sock`.
  Airgap uses no network or proxy. Unfenced uses host networking directly.
- Automatic runtime selection prefers Podman. Automatic user selection
  runs as root for rootless Podman and as the host UID/GID otherwise.

## Images and logs

By default, `stateDir` is `$XDG_STATE_HOME/microvm/<project-basename>`.
The base defaults to `~/.local/state`.

Set `docker.image` or pass `--image TAG`. Corral loads `docker.archive`
only if the tag is missing. For changed tools, feed the output of
`corral docker --policy P --print-policy` to the site's `mkImage` build.
Load the new archive explicitly with `podman load -i ARCHIVE` or
`docker load -i ARCHIVE` before restarting an existing tag.

- Use the runtime and container names from `--print`. For example,
  run `podman logs corral-HOSTNAME-proxy` for fenced denials. Include
  `docker.runtimeArgs` before `logs` if configured.
- Sessions share `<stateDir>/docker/home`. Check its `.corral/startup.log`
  or `.corral/startup-NAME.log` unless `startup.logFile` overrides it.
  Session files live under `<stateDir>/docker/` or its `sessions/NAME/`.
- For Podman storage errors on a network home, configure a local
  `--root` in `docker.runtimeArgs`. Rootless Podman on cgroup v1
  skips CPU and memory limits.

See `docs/docker/index.md` for image and storage examples.
