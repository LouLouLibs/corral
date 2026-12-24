# Running on Slurm

## Start, reconnect, stop

```bash
corral apptainer --policy envs/vm/apptainer.ncl --submit            # sbatch, wait, open a shell
corral apptainer --policy envs/vm/apptainer.ncl --submit --detach   # sbatch and return
corral apptainer --policy envs/vm/apptainer.ncl shell               # a shell in the running cage
corral apptainer --policy envs/vm/apptainer.ncl --attach-to 123456  # inside an allocation you hold
corral apptainer --policy envs/vm/apptainer.ncl --print             # the job script; stages nothing
corral apptainer --policy envs/vm/apptainer.ncl sessions            # this project's sessions and their jobs
corral apptainer --policy envs/vm/apptainer.ncl build --submit "--cpus-per-task=8 --mem=32G"   # (re)build the image
scancel <jobid>                                                          # stop it
```

- **`--submit`** stages the session under `<stateDir>/apptainer/` and runs
  `sbatch`. CPUs and memory come from `resources`. On a terminal it waits,
  reporting the job's state (`PENDING (Priority)`, `RUNNING`), until the
  cage is ready, then opens a shell. Leaving that shell leaves the session
  running. corral then prints the command to get back in and the command to
  stop the session. For a submitted job that is `scancel JOBID`. For an
  `--attach-to` session it cancels only the session's step, because
  cancelling the job would end your whole allocation. The note is printed
  after every `shell` as well. If the job has ended (see
  [When the job ends under you](#when-the-job-ends-under-you)), it says why and how
  to pick up where you were.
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
- **`build`** makes the image from the policy, here (`--local`) or as a
  Slurm job (`--submit "SBATCH OPTIONS"`); see
  [building it with corral](index.md#building-it-with-corral).
- **With `apptainer.store`**, a start first fetches the build the store
  names if the image on disk is missing or a different build. `images`,
  `pull` and `push` manage the store; see
  [keeping built images](index.md#keeping-built-images-the-manifest-and-the-store).

Run one session per policy at a time: a second `--submit` shares the first
one's state dir and instance name. Wait until `squeue` no longer lists the
job (`slurm.jobName`, else the hostname) before starting the next.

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
      jobName = "myproject",  # as squeue shows it; "" = the hostname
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
  `sacct`; the default is `guest.hostname`. The job's comment
  (`squeue -o %k`) is `corral`, so the name need not say it. `exclude` and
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

## When the job ends under you

If the job ends while you are in a `shell` (time limit, `scancel`,
preemption, node failure), corral says why, from `sacct`, and what to type
to carry on:

```text
╭─ job 123456 has ended: TIMEOUT (time limit 08:00:00) ────────────────────────────╮
│                                                                                  │
│  restart                                                                         │
│    corral apptainer --policy /home/alice/myproject/apptainer.ncl --submit        │
│                                                                                  │
│  you were in                                                                     │
│    /work/worktree.main/analysis                                                  │
│    /work                                                                         │
│                                                                                  │
│  then, in the cage, resume                                                       │
│    cd /work/worktree.main && claude --resume 0f1e2d3c-...   # last active 15:48  │
│    cd /work && codex resume 01a2...   # last active 14:02                        │
│                                                                                  │
╰──────────────────────────────────────────────────────────────────────────────────╯
```

The box fits the terminal when it can. In a narrower one its right side
stays open, so no command is cut or wrapped.

- **you were in** lists the directories of the cage's shells, the most
  recently used first. Each interactive shell records its `$PWD` at every
  prompt, under `~/.corral/shells[-SESSION]/` in the cage home. A new job
  clears that directory.
- **resume** lists the Claude and Codex sessions written to during the job,
  up to three for each agent, newest first. Each one starts with a `cd` to the
  directory the agent was started in, which is where `claude --resume`
  looks the session up.

A job in `COMPLETING` counts as ended. When neither `squeue` nor `sacct`
answers, corral assumes the job is still running and prints the usual
note.

## Several sessions of one project

`--session NAME` runs another session of the same project in its own job,
for example one per worktree:

```bash
corral apptainer --policy envs/vm/apptainer.ncl --session east --submit
corral apptainer --policy envs/vm/apptainer.ncl --session west --submit
corral apptainer --policy envs/vm/apptainer.ncl --session east shell
corral apptainer --policy envs/vm/apptainer.ncl sessions
```

- **What is separate:** each named session has its own job (own CPUs,
  memory and time limit), instance, fence and `/etc/corral`, under
  `<stateDir>/apptainer/sessions/NAME/`. The hostname, instance and job
  name get `-NAME` (`slurm.jobName` too, unless `--job-name` is given or NAME only repeats it),
  and `$CORRAL_SESSION` is set inside.
- **What is shared:** `$HOME`, so one agent login serves every session.
  The startup log is per session: `~/.corral/startup-NAME.log`. Startup
  commands of sessions that start together run side by side in that home.
- **What is not narrowed:** every session still mounts the whole project
  at `/work`. Pick the worktree with `cd`.
- **Names:** 1 to 24 of `a-z`, `0-9` and `-`, lower-cased. Without
  `--session` you get the unnamed session, as before. `shell` needs the
  same `--session` as `--submit`; with none running it lists those that are.
- Each session is a separate job: count their CPUs together.
- `corral ls` shows every session of every project in one live table;
  `enter` opens a shell in the selected one. See
  [Listing sessions](../running.md#listing-sessions-ls).

## Rex: panes and agents talking to each other

When you work in rex (the terminal multiplexer) on a persistent node,
the agents in a cage can open rex panes and tabs that hold more shells in
the same cage, and can send each other messages (Claude to Codex and back).
There is no multiplexer inside the cage: the panes are rex's own, on your
screen.

**Turn it on** in the policy, then start (or restart) the session; the
mounts it needs are set up when the instance starts:

```nickel
apptainer.panes = { enable = true },   # maxPanes = 8 by default
```

**Use it from rex.** Run `corral apptainer ... shell` in a rex pane. When it
sees `$REX_BLOCK`, it starts a small broker on that host (the rex host), for
the life of the job. In the cage, the agent (or you) then uses
`corral-pane`:

```bash
corral-pane open --label tests -- make test      # split this pane: a pane in the current tab
corral-pane open --below --label logs            # the same, stacked under
corral-pane open --tab --label work              # a new tab
corral-pane open --float --label peek -- htop    # a floating pane over the current tab
corral-pane open --bounds 0.5,0,0.5,1 --label side   # a float on the right half (x,y,w,h fractions)
corral-pane open --from work --label rev -- claude   # split "work": a second pane in that tab
corral-pane ls                                   # the panes corral-pane opened
corral-pane read tests -n 40                     # a pane's screen
corral-pane send tests --enter "make check"      # type into it (key: press keys)
corral-pane close tests
corral-pane edit notes.md                        # edit it in the rex host's editor, in a float

corral-pane agents                               # claude/codex sessions in this cage
corral-pane msg rev "review /work/src/foo.jl"    # a message to an agent, by label or id
corral-pane inbox                                # your unread messages
```

- **Every pane is a new login shell in the cage,** at `/work`, run with
  `srun --overlap` in the session's job. When it ends, the pane closes.
  `-- CMD` runs CMD first and leaves a shell after it.
- **Messages reach an agent's context through its hooks:** Claude at each
  prompt, after each tool call and before it stops; Codex when a turn
  starts. An idle Claude in a pane is woken by one fixed line,
  `: corral - you have new messages …`. Codex asks once to trust the hooks
  corral adds to its `hooks.json`.
- **The broker types only into panes it opened,** checked by a nonce in each
  pane's `srun`; never into your own shell panes (they can fall back to a
  host shell). Your panes can still be split (`open` from them, or
  `--from <block id>`).
- **Ctrl-G edits on the rex host.** With panes on, the cage's `$VISUAL`
  is `corral-edit` (`corral-pane edit`): Ctrl-G in Claude or Codex sends
  the prompt to the broker, which opens it in the host's editor
  (`apptainer.panes.editor`, else `$EDITOR` of the shell that ran
  `corral apptainer shell`) in a focused float over your pane, with that
  host's config. When the editor quits, the text goes back into the
  cage's file and the focus returns. Nothing about the editor is needed
  in the image. Outside rex, with no broker, or for a file over 60 KB,
  the cage's own `$EDITOR` (`CORRAL_EDITOR` wins) runs in place. A
  policy `env.VISUAL` replaces `corral-edit`.
- **Several shells:** run `corral apptainer ... shell` in as many rex panes
  as you like; there is one broker per session, and `open` from any of them
  splits that pane.
- **Without rex** (a plain terminal), messages still work between agents;
  pane verbs say the broker is not running.
- **Troubleshooting:** the broker log is
  `<stateDir>/apptainer/panes/broker.log`. "the pane broker is not
  running" means no `shell` was started from rex since the job began, or
  the job ended. If `/run/corral/bus` is missing in the cage, the session
  was started before `panes.enable` was set: restart it.

How it works, and its limits: [docs/dev/panes.md](../dev/panes.md).

## Slurm jobs from the cage

Agents in a cage can start Slurm jobs of their own (a Snakemake pipeline,
an array of runs), within limits you set. Each job runs **inside the cage's
image**, with the same mounts, `$HOME` and network fence, on whatever node
Slurm picks: it can do nothing the cage could not, except use the CPUs it
was given.

**Turn it on** in the host file, then restart the session:

```nickel
apptainer.slurm.submit = {
  enable = true,
  maxCpus = 10,            # CPUs held at once by the cage's running and queued jobs
  arrayThrottle = 2,       # array tasks running at once (--array=...%2 is added)
  maxTime = "24:00:00",    # the longest --time, and the default
  # account = "",          # "" = slurm.account, else your default account
  # partitions = [],       # allowed, first = default; [] = slurm.partition
},
```

In the cage, `sbatch`, `squeue`, `scancel` and `sacct` then work as usual,
and so does Snakemake's `slurm` executor:

```bash
sbatch -c 4 --mem=8G -t 2:00:00 -o logs/%x-%j.out run.sh arg1
sbatch --array=0-99 --wrap "python step.py \$SLURM_ARRAY_TASK_ID"
squeue                      # only this cage's jobs
sacct -j 123 -o JobID,Elapsed,MaxRSS,TotalCPU
scancel 123                 # only this cage's jobs
```

- **A job over the budget is refused,** with a message telling the agent to
  ask you. So are other accounts or partitions, longer times, GPUs, QOS,
  mail, node lists and `--exclusive`. See [Guardrails](#guardrails) for
  the other limits, and for jobs that wait for your approval.
- **Output files are the cage's paths,** opened inside the cage
  (`--output`, else `slurm-%j.out` where sbatch ran).
- **A broker on the cage's node** does the work; the cage's job starts it,
  so it lives as long as the session, under `--submit` and `--attach-to`
  alike. Its log is `<stateDir>/apptainer/slurm/broker.log`; each job's
  files (the script, a host-side log of the runner) are under
  `<stateDir>/apptainer/slurm/jobs/`.
- The jobs outlive the cage: ending the session does not cancel them.

### Guardrails

Beyond `maxCpus`, the policy caps how much the cage's jobs may take, and
which jobs wait for you. Every count and sum covers all the sessions of the
project (`--session`), not one. `0` or `""` turns a limit off.

```nickel
apptainer.slurm.submit = {
  enable = true,
  maxCpus = 32,
  maxJobs = 20,             # live jobs at once: running, queued or held
  maxArrayTasks = 1000,     # tasks in one array
  maxSubmitsPerHour = 30,   # stops a retry loop
  maxMem = "256G",          # memory the live jobs hold at once
  maxMemPerJob = "64G",     # one job (one array task)
  defaultMem = "4G",        # --mem for a job that asks for none
  maxCpuHours = 500,        # within cpuHoursWindow
  cpuHoursWindow = "24:00:00",
  # Soft limits: the job is submitted held, and runs once you approve it.
  askAbove = { cpus = 16, tasks = 4, cpuHours = 50, mem = "64G" },
},
```

- **Hard limits refuse** the job before it reaches Slurm, with a message
  that tells the agent what to change (a shorter `--time`, an array instead
  of many jobs) or to ask you.
- **Checked twice:** the job is submitted held, and every limit is checked
  again with the CPUs Slurm really gives it and with what other sessions
  submitted meanwhile. Over a limit, it is cancelled.
- **CPU-hours** are charged at submit as the worst case: CPUs × tasks ×
  `--time`. Once a job has ended, it counts what `sacct` says it used. A job
  that gives no `--time` is charged the whole `maxTime`.
- **`--mem=0`** (the whole node, to Slurm) is always refused.
- **Memory:** with `maxMem` or `maxMemPerJob` set, a job must ask for memory
  (`--mem` or `--mem-per-cpu`) unless `defaultMem` gives it some.
- **`askAbove`:** a job over any threshold is submitted held. The agent is
  told it waits for you, and `squeue` shows it `PENDING (JobHeldUser)`. The
  cage cannot release it.

**From the host**, in `corral ls` press `b` on the session. It shows:

- the project's jobs from the cage, with the ones waiting for approval
  highlighted;
- the budget used against each limit;
- the broker's last refusals, and a warning when the broker itself is down.

Its keys are `a` approve (release; asks first), `n` cancel the job, `p` pause or resume
the session's submissions, and `X` cancel all its jobs. The same actions
work without the table:

```bash
corral apptainer --policy PATH [--session NAME] slurm status
corral apptainer --policy PATH slurm approve 123     # or: deny 123
corral apptainer --policy PATH slurm pause           # sbatch refused until: resume
corral apptainer --policy PATH slurm cancel-all
```

A pause can take a few seconds to reach the cage's node: the state dir is
on a shared file system.

**Snakemake:** its `slurm` executor works from the cage:

```bash
snakemake --executor slurm --jobs 4 --latency-wait 60 \
  --default-resources slurm_partition=msismall runtime=60 mem_mb=4000
```

- Each rule becomes a job that runs in the image; inside it, the executor's
  `srun -n1 ... CMD` runs the step in place (corral's `srun` takes one task
  on one node, no GPUs, and works only inside a job from the cage).
- Leave `slurm_account` out (the account is forced; Snakemake warns it
  cannot guess one, which is fine). `sinfo -o %P` answers with the allowed
  partitions, so `slurm_partition` is optional.
- `--latency-wait 60`: outputs written on another node take a few seconds
  to show up over NFS.
- Keep `--jobs` × threads within `maxCpus`: a job over the budget makes
  sbatch fail, and Snakemake stops.

How it works, and its limits: [docs/dev/slurm.md](../dev/slurm.md).
