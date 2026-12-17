---
name: corral-apptainer
description: Use on a cluster host for corral apptainer commands to build or fetch SIF images, manage Slurm jobs and steps, inspect logs or start the rex broker. Inside the instance use corral-inside-apptainer.
---

# Manage an Apptainer cage under Slurm

Replace `P` with the policy path. Corral mounts the policy's project
if it exists here, otherwise the current directory. Use `--project DIR`
to select it explicitly. Keep the same project and session when reconnecting.

```bash
corral apptainer --policy P sessions
corral apptainer --policy P --print             # preview the job script
corral apptainer --policy P --submit --detach   # return after submission
corral apptainer --policy P shell               # reconnect from a cluster node
```

- For a new job, check `resources` and `apptainer.slurm`. Override with
  `--time`, `--partition`, `--account` or `--gpu gpu:1` as needed.
  Submission normally excludes the launch node. Use
  `--no-exclude-launch-node` to disable that automatic exclusion.
- `apptainer.slurm.submit.enable` lets agents in the cage submit their own
  jobs (run in the image, within `maxCpus`, `arrayThrottle`, `maxTime`).
  Its broker starts with the job: restart the session after turning it on.
  Broker log: `S/slurm/broker.log`; each job's files: `S/slurm/jobs/`.
  Cage jobs outlive the cage; cancel them separately if needed.
- To start a new step in an existing allocation, use
  `corral apptainer --policy P --attach-to JOBID`. Its resources come
  from the allocation. This starts an instance. Use `shell` to rejoin one.
- Both launch modes wait and open a shell on a terminal unless detached.
  Exiting the shell leaves the instance running. Repeat `--session NAME`
  on launch and shell for a separate named session.
- **Stop the right target.** Use `scancel JOBID` for a submitted job.
  For an attached step use the printed stop command, normally
  `scancel JOBID.STEP`. Cancelling the allocation ends unrelated work.
  Wait for the job or step to finish before reusing its session directory.

## State and logs

By default, `stateDir` is `$XDG_STATE_HOME/microvm/<project-basename>`.
The base defaults to `~/.local/state`.

Let `B` be `<stateDir>/apptainer`. The session directory `S` is `B`
or `B/sessions/NAME`. All sessions share the persistent `B/home`.

- Check `S/job.id`, `S/job.node` and `S/job.step` against Slurm.
  Inspect `S/job-JOBID.log` for submissions or `S/attach.log` for steps.
- `S/run/ready` reads `ok` after initialization. Check
  `B/home/.corral/startup.log` or `startup-NAME.log` unless
  `startup.logFile` overrides it.
- In fenced mode the proxy runs outside the instance on the compute node.
  Check `S/proxy.log` for denials. Restart to apply policy changes.

## Images and panes

```bash
corral apptainer --policy P build           # preview the build script
corral apptainer --policy P build --submit "--cpus-per-task=8 --mem=32G --time=2:00:00" --wait
corral apptainer --policy P images          # list builds in apptainer.store
```

If the manifest lacks required tools, rebuild or fetch a matching image
with `corral apptainer --policy P pull ID` from the configured store.
Use `--force` with `build` to rebuild despite matching tools. Check
`B/image-build/build-JOBID.log` for submitted builds.

Set `apptainer.panes.enable = true` before launch. Run the session's
`shell` command from a rex pane with `REX_BLOCK` set to start the broker.
Check `S/panes/broker.log` for pane failures. Agent messages use the
session bus independently of the broker.

See `docs/container/running.md`, `docs/container/index.md`, `docs/dev/panes.md` and `docs/dev/slurm.md`.
