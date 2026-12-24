# Slurm jobs from the cage

`apptainer.slurm.submit.enable = true` lets an agent in a `corral
apptainer` cage start Slurm jobs. `sbatch`, `squeue`, `scancel` and
`sacct` in the cage are shims (`/etc/corral/bin`, first on `PATH`), so
scripts that call them run unchanged. Code:
`lib/slurm_broker.ml`. Job runner and job side: `Apptainer.job_runner`,
`Apptainer.job_init`.

## Goal

A job an agent submits can do no more than the cage can, except use the
CPUs it asked for, within a budget:

- every job runs **inside the cage's image**, with the cage's binds, the
  same `$HOME`, and (when fenced) its own egress proxy with the same
  allowlist;
- options outside an allowlist are refused; the account is forced; the
  partition, time limit and array throttle are capped;
- the cage's running and queued jobs together hold at most `maxCpus`;
- `squeue`, `sacct` and `scancel` see only the jobs this cage submitted.

## Shape

```
cage (agent)                          host side of the cage's job (same node)
/etc/corral/bin/sbatch ─┐
  squeue/scancel/sacct  │ request file           corral apptainer-slurm-broker $S
                        ├──> /run/corral/slurm/req ──> claim, check, run real sbatch/...
                        │                               ledger.json (jobs it submitted)
                        └──< /run/corral/slurm/rep <── reply file (rc, stdout, stderr)

sbatch ... $S/slurm/jobs/<n>/batch.sh  ──> Slurm ──> node X:
   batch.sh: exports for the job's cage side, then $S/slurm/run-job.sh
   run-job.sh: [egress proxy for this task] + apptainer exec IMAGE
               /etc/corral/job-init.sh  ->  the agent's script
```

The broker is started by the cage's `job.sh`, next to the egress proxy,
so it lives exactly as long as the cage and works the same under
`--submit` and `--attach-to`. It runs on the host side (Slurm's client
and munge are there, not in the image), with Slurm's per-job variables
(`SLURM_*`, `SBATCH_*`, ...) removed from the commands' environment;
`SLURM_CONF` stays.

## One broker, and a crashed node

`$S/slurm/broker.lock` (`lib/broker_lock.ml`, shared with the pane broker)
allows one broker per session, across hosts: the lock is kept by the NFS
server. That also means that when a node crashes, its lock stays held
while the node is down, and every later broker (the job Slurm requeued, or
the next session) would find it taken. So:

- the holder writes `HOST PID JOB` and `beat EPOCH` in the lock file, again
  every 5 s;
- a broker that finds the lock taken watches the file. A new heartbeat
  means a live holder: the Slurm broker then stands by until that one
  stops (a job starts its broker only once), the pane broker exits. After
  90 s without one it deletes the file, locks a new one, and says so in
  `broker.log`. Only changes count, so the hosts' clocks need not agree.
  A `stopped` record or an unreadable file is neither life nor death: it
  looks again;
- the file is checked again and replaced under a second lock
  (`broker.lock.takeover`), so two brokers cannot both replace it;
- a holder checks before each request that the file is still its own, and
  serves nothing while it cannot tell. One that was only stalled, not
  dead, stops there. A request it was in the middle of when it froze is
  still finished: that overlap cannot be excluded without help from Slurm;
- a broker of corral 0.18.0 or older writes nothing in the lock and would
  not notice being replaced; its `rep/.alive` is watched instead, for six
  minutes.

Deleting `broker.lock` by hand therefore stops the running broker.

`corral apptainer slurm status` and the Slurm view of `corral ls` warn when
the heartbeat is over a minute old. In the cage, a request nobody has
claimed after 130 s is withdrawn, and the agent told that nothing was
submitted (a broker would by then refuse it).

## The mailbox

As for panes (docs/dev/panes.md): `$S/slurm/mbox/{req,rep}` are bind
mounts of their own at `/run/corral/slurm/{req,rep}`, mounted after
`/run/corral`, so the cage cannot swap them for links. The broker claims
`<id>.req` by renaming it into the host-only `work/`, reads it with
`Panes.read_untrusted` (a regular file, ours, not a link, size-capped,
under 2 minutes old), and publishes `<id>.rep` through an `O_EXCL` file
plus rename. Ids are `digits-digits`; a replayed id is refused.

No JSON, so the shim needs only bash and coreutils (`LC_ALL=C`: lengths
are bytes):

```
corral-slurm 1
cmd 6
sbatch
cwd 5
/work
arg 2           (repeated, in order)
-c
script 42       (sbatch: the script's text; the broker cannot read the cage)
#!/bin/bash ...
end
```

The reply is `corral-slurm 1 RC OUTLEN ERRLEN\n`, then stdout, then
stderr. The shim knows which word is the script from the list of options
that take a value, generated from the broker's own table; the broker
parses again and uses its own result.

## sbatch

The broker parses the `#SBATCH` lines (from the top, until the first
line that is not a comment or blank), then the command line, which wins.
getopt-style: `--opt=v`, `--opt v`, `-c4`, `-c 4`, bundled flags; no
abbreviations. Anything outside the table is refused with its name.

| | |
|---|---|
| allowed | job-name, output, error, input, chdir, cpus-per-task, ntasks, ntasks-per-node, nodes (1), mem, mem-per-cpu, time, time-min, partition, account, array, wrap, parsable, quiet, comment, dependency, kill-on-invalid-dep, export (ALL/NONE), open-mode, constraint, tmp, signal, begin, hold, nice, requeue, no-requeue, clusters |
| refused, with a reason | gres, gpus*, cpus-per-gpu, qos, mail-*, exclusive, wait, nodelist, exclude, uid, gid, reservation, licenses, wckey |

- **comment**: always `corral:<job id of the cage>`, then the one given, so
  `squeue -o "%i %j %k"` on the host shows which cage a job came from.
- **account**: forced to `submit.account`, else `slurm.account`, else none
  (the user's default). Another one is refused.
- **partition**: one of `submit.partitions` (the first is the default),
  else `slurm.partition`, else the cluster default only.
- **time**: at most `maxTime`, which is also the default.
- **array**: `%N` is added, or capped, to `arrayThrottle`.
- **dependency**: only on jobs in the ledger.
- **dependency**: only on the cage's jobs; `singleton` is refused (it
  would wait on the user's other jobs of that name).
- **clusters**: refused for sbatch, dropped from squeue, sacct, scancel.

## The budget

A live job is the cage's when its batch script, as squeue reports it
(`squeue -a -h -u USER -o "%F|%C|%o"`), is a `batch.sh` directly in
`$S/slurm/jobs/`. Only the broker writes there, and Slurm keeps that path
for the job's life, requeues included. So the count does not depend on
the broker's own state: a crash between sbatch and the ledger, a lost
ledger, a broker restart all leave it right. `-a` includes hidden
partitions.

Each live job holds its most CPUs per task across its squeue records
(`%C`: what Slurm gives it, which can be more than asked, e.g. to cover
`--mem-per-cpu` under a MaxMemPerCPU) times its tasks at once (1, or the
array's throttle, written to the job dir before sbatch runs). A new job
is refused if its cost (cpus-per-task × ntasks × tasks at once) plus
that sum is over `maxCpus`. The job is submitted **held** (`--hold`):
the broker then reads squeue again, with what Slurm gave the new job, and
releases it (`scontrol release`) only if the cage's whole total is within
the budget. Otherwise, or if anything is uncertain (squeue fails, the new
job is not listed, a job's tasks-at-once file is missing), the job is
cancelled before it ever ran, and the agent told why; if even the
cancel fails, it stays held and counted. A job the agent itself asked to
`--hold` is left held. A listing over 4 MiB, or a live job whose
tasks-at-once file is missing, refuses everything: the budget is never
guessed low.

The ledger (`ledger.json`, the last 1000 submissions, at most 30 days
old) is history only: sacct, dependencies and scancel `--name` use it.

Job selectors (`-j`, scancel's operands, dependencies) are parsed
strictly: `DIGITS[_DIGITS|_[LIST]][.STEP]`, commas only inside the
brackets. Slurm's tools split a top-level comma into another job, so
`123_4,999` would otherwise pass as job 123 and cancel 999.

Real sbatch gets `--parsable --chdir=$J --output=$J/slurm-%j.out` (a
host-only log for the runner: proxy start-up and apptainer errors), the
checked options, and `$J/batch.sh`, where `$J = $S/slurm/jobs/<n>` holds
the agent's script. The agent's `--output/--error/--input/--chdir` are
**not** given to Slurm: they are cage paths, opened by `job-init.sh`
inside the image. So a link the agent planted under `/work` resolves in
the cage's view, never the host's (Slurm, running as the user, would
follow it anywhere). `job-init.sh` expands sbatch's patterns (`%j %A %a
%x %u %N %n %t %s %%`), defaults to `slurm-%j.out` (`slurm-%A_%a.out`
for arrays) in the submit directory, and runs the script by its `#!`.

## Guardrails

`guard_refusal` runs before the CPU budget. Its reasons say more than
"over the budget", and it returns the first one that applies:

1. paused (`$S/slurm/paused`, written by the host only, and read as a
   directory listing because NFS caches a name's existence);
2. the array's task count;
3. memory: required when capped, and per job;
4. live jobs across the project;
5. submissions in the last hour (ledger entries);
6. CPU-hours within the window;
7. memory held at once.

What the project holds is read like the CPU budget: one `squeue`, with
each session's `jobs/` dir as a prefix (`project_sessions`: the unnamed
session and `sessions/*`). Memory held is `$J/mem` (MB × tasks at once,
written before sbatch); a job without one counts 0. The ledgers of every
session give the submissions and the CPU-hours. Each entry's `cpuh` is
the reserve at submit (CPUs × tasks × `--time`). One `sacct -X -o
JobID,CPUTimeRAW` replaces it with the real use for jobs no longer live,
and the reserve stands when sacct cannot say.

`ask_reasons` are the soft limits. A job over them passes every check,
including the post-hold one, and then is simply not released: `$J/approval`
holds `pending` and the reasons. The agent gets the usual output, plus a
line on stderr. `approve` (host only: the cage can neither write `$J` nor
reach `scontrol`) releases it and stamps the file; `deny` cancels it.

## The job's side

`run-job.sh` (staged per session, host-only) runs on the job's node:

1. a fresh run dir (`mktemp -d $J/run-$SLURM_JOB_ID.XXXXXX`, new on every
   attempt: the job writes there, and a requeue must not follow a link it
   left), holding a copy of the script;
2. when fenced, an egress proxy on that dir's socket, as job.sh starts one
   for the cage (same image, same `$S/etc`, `--no-eval`), before any of
   the job's values are in the environment;
3. `apptainer exec --no-eval` with the cage's flags and binds minus the
   mailboxes, panes and bus, that run dir at `/run/corral`, `--workdir`
   on a fresh node-local dir, `SLURM_*` and the job's settings
   (`CORRAL_JOB_*`, which batch.sh exports plainly) passed in as
   `APPTAINERENV_*`. `--no-eval` matters: Apptainer otherwise expands
   `$(...)` in those values;
4. the exec runs in the background, so a TERM is passed on at once;
5. cleanup of the proxy, the run dir and the workdir.

`job-init.sh` sources `profile.sh` (PATH, proxy variables, the agent's
env), starts the loopback relay when fenced, opens the output files, and
runs the script, forwarding SIGTERM from scancel.

## Queries and scancel

`squeue` and `sacct` get the agent's options (from their own allowlists:
formats, names, states, noheader, parsable, ...; not `--iterate` or
sacct's `--file`) and a forced `--jobs=`: for squeue, the cage's live
jobs; for sacct, those and the ledger. Asked `-j` lists are intersected
with it. `scancel` takes only live jobs of the cage (`123`, `123_4`,
`123_[1-3]`), or `--name`, matched against the ledger. The cage's own
job is never one of them.

## Snakemake's slurm executor

Tested with snakemake 9.22, executor-plugin-slurm 2.7.1, slurm-jobstep
0.6.1 (the munishome image). What it runs, and what answers:

| it runs | in the cage |
|---|---|
| `sbatch --parsable --job-name UUID --output LOG --export=ALL --comment C -p P -t T --mem M --wrap=...` (or `/dev/stdin`) | the broker (comment up to 1000 characters) |
| `sacct -X --parsable2 --clusters all ... --name UUID` | the broker (`--clusters` dropped) |
| `scancel IDS --clusters=all` | the broker |
| `sinfo -o %P` (no `slurm_partition`) | a local stand-in: the allowed partitions, the first marked `*` |
| `sacctmgr -n -s list user U format=account%256` (with `slurm_account`) | a local stand-in: the forced account |
| `sacct -nu U -o Account%256 \| tail -1` (no shell) | refused; Snakemake warns and goes on without `-A` |
| `scontrol show config` | absent; Snakemake handles it |
| in the job: `srun -n1 --cpu-bind=q --cpus-per-task=N [--gpus=G] --nodes=1 CMD` (or `sh -s`) | `/etc/corral/bin/srun` |

corral's `srun` runs only where `CORRAL_IN_JOB=1` (set by job-init.sh)
and `SLURM_JOB_ID` are set: it checks one task, one node, no GPUs, drops
the CPU binding and count (the job's cgroup holds its CPUs), refuses any
other option, and execs the command. Setting `CORRAL_IN_JOB=1` by hand in
the cage only makes srun run a command in place, which the cage can do
anyway. Live (2026-12-17): a two-rule workflow from the test cage ran
both jobs in the image on other nodes, 3 of 3 steps; without
`--latency-wait`, one output was "missing" for 5 s over NFS.

## Not yet

- GPUs (`--gres`).
- `salloc` and `srun` outside a job (multi-task or multi-node steps).
- GPU steps in Snakemake's executor (`--gpus=N` to srun is refused).
- `sacctmgr`, `sinfo`.
- Notifying the human of a job that waits for approval outside
  `corral ls` (a rex pane, say).

## What the review taught us

Codex reviewed the first version (PR #45). The budget then came from the
ledger plus `squeue -u USER` without `-a`: entries aged out of a
1000-long ledger while still running, a crash between sbatch and the
ledger left a job uncounted, hidden partitions hid jobs, and Slurm raising
CPUs for memory went unseen. Now the budget is read from Slurm, keyed by
the batch script's path. Also fixed: `APPTAINERENV_*` values set before
the job's proxy started (expanded by Apptainer, in the proxy's
environment); a reused run dir on requeue; `--clusters`; `singleton`;
stdin of the job; TERM while Apptainer ran in the foreground; the shim
trusting the reply's numbers.

The second pass (on the fixes) found: the comma in job selectors (above);
a budget still checked after the job could start (now: submitted held);
truncated or incomplete listings and a missing tasks-at-once file
counted low (now: refused); history kept forever (now 30 days); a TERM
during the job's apptainer start-up not passed on; octal in the shim's
reply check.

## Tests

`dune test`: `test_apptainer.ml`, test `slurm` (time and array parsing,
the option table, `#SBATCH` lines, plans and refusals, squeue parsing
and the budget,
framing, the runner and job-init with `bash -n`, binds, instructions,
policy round trip). Live (2026-12-17, small fenced test cage on MSI):
submit from the cage with `-o logs/%x-%j.out`, an array with `--wrap`,
a refusal over budget; the jobs ran in the image on other nodes with
`/work`, `$HOME`, args, the egress fence (allowed host 200, other host
blocked); squeue showed only the cage's jobs, the array as `[0-3%2]`;
sacct by name; scancel of the cage's own job refused.
