---
name: corral-host
description: Use on the host to write or validate corral Nickel policies, manage or troubleshoot microVM, Slurm Apptainer and Docker/Podman sessions, rebuild images or enable the rex pane broker. For work inside a running cage use corral-inside.
---

# Run corral from the host

Run `corral ls --plain` first. Add `--all` for ended sessions. Match the
project, backend and session before starting another or stopping one.
Stopping ends the shells and agents in that session.

## Check the policy

Replace P with the project's policy path. Start from an existing
`envs/vm/*.ncl` or this minimal policy with an absolute host path.

```nickel
let c = import "/run/current-system/sw/share/corral/contract.ncl" in
{ project = "/path/to/project" } | c.Policy
```

Check `policy/contract.ncl` for types and defaults. Set `work.default` to
`'rw` or `'ro` and use project-relative paths for `work.readOnly` and
`work.hidden`. List domain suffixes in `egress.hosts` and nixpkgs attributes
in `tools`. Configure `agent` and `extraAgents` with a `preset` and optional
`instructions`. Set `resources.vcpu`, `resources.memMb` and, for Slurm,
`apptainer.slurm`. For example, a required startup check is
`startup.commands = [{ command = "test -d src", onFailure = 'block }]`.

- VM — run `corral --policy P --show`. Check resolved paths and egress.
- Containers — use `corral apptainer --policy P` or `corral docker --policy P`
  as the prefix for commands below. Append `--print-policy` for policy JSON
  before runtime overrides. If the installed contract is missing, point
  `CORRAL_CONTRACT` at an absolute copy of `policy/contract.ncl`.
  Run again with `--print` to inspect the image, mounts, network and limits.
  Verify the source of `/work`. A missing project path falls back to the
  current directory. Override with `--project DIR` on containers only.

## Start, enter and stop

**NixOS microVM.** Run `corral --policy P --detach` (requires
`session.ssh = true`), then `corral attach ID`. Logout leaves it running.
Use `corral down ID` to stop it. For `--console`, log out at the original
console. Busy slots queue automatically. If SSH fails, use the printed
`tail -f` command for `console.log`. Check `corral ls --plain --all` before
using `corral clean ID` for a stale VM.

**Containers.** Set `apptainer.image` or `docker.image`, or pass `--image REF`.
Append `sessions` to the appropriate prefix. For concurrent
sessions add `--session east` before the action and repeat it and any
`--project`, `--image` or `--runtime` overrides when reconnecting or stopping. Named sessions
share the backend's home and mount the same project.

| Backend | Start | Enter | Stop |
|---|---|---|---|
| Apptainer | `--submit --detach` | `shell` | Run `scancel JOBID` separately for this submitted job |
| Docker/Podman | `up --detach` | `shell` | `down` |

For an existing Slurm allocation use `--attach-to JOBID`. **Stop only the
step** with the printed stop command (`scancel JOBID.STEP` when known).
Cancelling JOBID ends the entire allocation.

## Verify and diagnose

Let S be `<stateDir>/apptainer` or `<stateDir>/docker`, plus `/sessions/NAME`
for a named session. The default stateDir is
`${XDG_STATE_HOME:-$HOME/.local/state}/microvm/<project-basename>`.

- A new Docker cage waits for readiness. Detached Slurm submission returns immediately.
  Check `sessions`, then `squeue -j JOBID`. Wait for `cat "$S/run/ready"`
  to print `ok` for the current job. For early Slurm exits read
  `$S/job-JOBID.log` or `$S/attach.log`. For `failed`, check `startup.logFile`
  or the backend's `home/.corral/startup.log` (`startup-NAME.log` if named).
- Enter and verify `pwd`, `/etc/corral/microvm-loaded.json` and
  `command -v TOOL`. For fenced fetch failures check `denied: CONNECT` in
  `$S/proxy.log` (Slurm), `podman logs CONTAINER-proxy` or
  `docker logs CONTAINER-proxy` (use the cage name from `sessions`)
  or `journalctl -u corral-egress-proxy` (inside VM). Check host and port
  before changing the allowlist.
- Stop the old session before changing its identity or state path.
  Restart after policy changes and repeat the checks. Wait for a submitted
  Slurm job to leave the queue before reusing its state.

## Rebuild missing tools

VM launches build from policy. For a container manifest mismatch, rebuild
and verify the tool inside a fresh session. An unchecked image warning
leaves tool coverage unknown.

- Apptainer needs an absolute SIF path. Append `build` to preview,
  `build --local` to run locally or `build --submit "$SBATCH_OPTS" --wait`
  with site-approved build options in one nonempty string. Add `--force`
  if the manifest already covers the names. Check
  `<stateDir>/apptainer/image-build/build-JOBID.log`. A configured
  `apptainer.store` can upload builds and replace the local image on start.
- Docker/Podman — regenerate the site flake's policy JSON with
  `--print-policy`, build its `mkImage` output and load the archive into
  the selected runtime (e.g. `podman load -i result`). Verify the tag
  matches `docker.image`. Automatic archive loading skips existing tags.

## Enable rex panes on Slurm

Set `apptainer.panes.enable = true`, restart the cage and run the session's
`shell` command in rex with `$REX_BLOCK` set. Inside, check
`test -d /run/corral/bus` and `corral-pane ls`. A missing bus calls for
checking the launch policy and mounts. For a missing broker check the job
and `$S/panes/broker.log`, then re-enter from rex.
