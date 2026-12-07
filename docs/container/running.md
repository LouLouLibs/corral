# Running on Slurm

## Start, reconnect, stop

```bash
corral apptainer --policy envs/vm/apptainer.ncl --submit            # sbatch, wait, open a shell
corral apptainer --policy envs/vm/apptainer.ncl --submit --detach   # sbatch and return
corral apptainer --policy envs/vm/apptainer.ncl shell               # a shell in the running cage
corral apptainer --policy envs/vm/apptainer.ncl --attach-to 123456  # inside an allocation you hold
corral apptainer --policy envs/vm/apptainer.ncl --print             # the job script; stages nothing
scancel <jobid>                                                          # stop it
```

- **`--submit`** stages the session under `<stateDir>/apptainer/` and runs
  `sbatch`. CPUs and memory come from `resources`. On a terminal it waits,
  reporting the job's state (`PENDING (Priority)`, `RUNNING`), until the
  cage is ready, then opens a shell. Leaving that shell leaves the session
  running and prints the `shell` command for later.
- **`--detach`** (or no terminal) returns as soon as the job is submitted.
- **`shell`** opens a login shell in the instance through `srun --overlap
  --pty` on the job's node. It works from any node, and you can open as
  many as you like; each is independent.
- **`--attach-to JOBID`** starts the same job as a step of an allocation you
  already hold (`srun --overlap`). Use it with a long-lived allocation, so
  the cage does not queue each time. That job's CPUs and memory apply, not
  `resources`.
- **`--print`** writes the job script to stdout and changes nothing. Read it
  before a first `--submit`.
- **Before `--submit` and `--attach-to`**, the image is checked against the
  policy; a tool the policy lists and the image lacks stops the start. See
  [the image check](index.md#the-image-checks-itself-against-the-policy).

Run one session per policy at a time: a second `--submit` shares the first
one's state dir and instance name. Wait until `squeue` no longer lists the
job (`slurm.jobName`, else `corral-<hostname>`) before starting the next.

## Host settings: the `apptainer` section

What only the cluster needs (the image, the sbatch account, partition and
time, nodes to avoid, binds of host caches, a few env values) goes in the
policy's `apptainer` section, which the microVM launcher ignores. Keep the
shared policy as it is and merge the section in from a host file next to it:

```nickel
# envs/vm/apptainer.ncl
(import "microvm.ncl") & {
  project | force = "/path/to/project/on/the/cluster",
  apptainer = {
    image = "/path/to/myproject-tools.sif",
    slurm = {
      account = "acct",
      partition = "small",
      time = "08:00:00",
      exclude = [],               # nodes to avoid, e.g. ["node07"]
      excludeLaunchNode = true,   # the default; see below
      jobName = "corral-myproject",  # as squeue shows it; "" = corral-<hostname>
    },
    binds = [
      { source = "/scratch/julia-depots" },
      # Built by a separate job; skipped while it does not exist.
      { source = "/scratch/sysimage/sys.so", target = "/var/lib/julia-sysimage.so",
        readOnly = true, optional = true },
    ],
    env = { JULIA_DEPOT_PATH = "/work/.julia:/opt/site-depot" },
  },
}
```

- **`image`**: else `--image`, else `$CORRAL_IMAGE`. `--image` wins.
- **`slurm`**: `account`, `partition`, `time`, `gpu` (`--gres`, also
  `--nv`). Empty means the cluster's default; each flag of the same name
  wins. `jobName` (and `--job-name`) names the job in `squeue` and
  `sacct`; the default is `corral-<guest.hostname>`. `exclude` and
  `excludeLaunchNode` are below.
- **`binds`**: absolute paths, `target` defaults to `source`. They come after
  the policy's own binds and before `--bind`. An `optional` bind whose
  source is missing is skipped with a note instead of failing the start.
- **`env`**: exported in the login profile after `env`, before `--env`.

One-off binds and env values still go on the command line: `--bind
/scratch/depot`, `--bind SRC:DST:ro`, `--env NAME=VALUE`.

## Which node it lands on

Slurm picks the node. Two settings steer it away from nodes you don't want:

- **`slurm.exclude`** (and `--exclude a,b`, which adds to it) become
  `#SBATCH --exclude=…`.
- **The launch node.** When you run `--submit` from inside a Slurm job (an
  interactive desktop session, say), the cage would often land on that same
  node and compete with it for CPUs and memory. So by default the launcher
  adds the node it runs on to `--exclude`, if Slurm knows it as a node:

  ```
  corral: excluding the launch node node07 (--no-exclude-launch-node to allow it)
  ```

  From a login node nothing is added, since a login node is not a Slurm
  node. Turn it off with `slurm.excludeLaunchNode = false` or
  `--no-exclude-launch-node`.

`--attach-to` runs inside an allocation you already have, so neither applies
there.

## How long a session lives

`--submit` is its own `sbatch` job; the job script waits for as long as
the instance lives. The session ends when:

- the job reaches its time limit (`slurm.time` or `--time`);
- you `scancel` it;
- the instance exits;
- the node fails.

Closing your terminal, logging out of the cluster, or ending the job you
launched it from does not end it. `shell` finds the job through
`<stateDir>/apptainer/job.id`.

`$HOME` (`<stateDir>/apptainer/home`) persists across sessions, so an
agent's login, history and shell config survive a new job; see
[Inside the container](inside.md#what-persists).
