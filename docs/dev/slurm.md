# Slurm jobs from the cage

`apptainer.slurm.submit.enable = true` lets an agent in a `corral
apptainer` cage start Slurm jobs. `sbatch`, `squeue`, `scancel` and
`sacct` in the cage are shims (`/etc/corral/bin`, first on `PATH`), so
scripts and Snakemake's Slurm executor run unchanged. Code:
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

- **account**: forced to `submit.account`, else `slurm.account`, else none
  (the user's default). Another one is refused.
- **partition**: one of `submit.partitions` (the first is the default),
  else `slurm.partition`, else the cluster default only.
- **time**: at most `maxTime`, which is also the default.
- **array**: `%N` is added, or capped, to `arrayThrottle`.
- **dependency**: only on jobs in the ledger.
- **cost** = cpus-per-task × ntasks × min(array tasks, throttle). The job
  is refused if the cost plus what the ledger's live jobs hold (squeue
  `-u USER -o %F`, plus anything submitted in the last 10 s) is over
  `maxCpus`. squeue failing refuses the job too: the budget cannot be
  checked.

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

## The job's side

`run-job.sh` (staged per session, host-only) runs on the job's node:

1. a per-task run dir `$J/run-$SLURM_JOB_ID`, holding a copy of the script;
2. when fenced, an egress proxy on that dir's socket, as job.sh starts one
   for the cage (same image, same `$S/etc`);
3. `apptainer exec` with the cage's flags and binds minus the mailboxes,
   panes and bus, that run dir at `/run/corral`, `--workdir` on
   node-local disk, `SLURM_*` passed in as `APPTAINERENV_*`;
4. cleanup of the proxy, the run dir and the workdir.

`job-init.sh` sources `profile.sh` (PATH, proxy variables, the agent's
env), starts the loopback relay when fenced, opens the output files, and
runs the script, forwarding SIGTERM from scancel.

## Queries and scancel

`squeue` and `sacct` get the agent's options (from their own allowlists:
formats, names, states, noheader, parsable, ...; not `--iterate` or
sacct's `--file`) and a forced `--jobs=`: for squeue, the ledger's jobs
squeue still lists; for sacct, the whole ledger (the last 1000). Asked
`-j` lists are intersected with it. `scancel` takes ids whose base is in
the ledger (`123`, `123_4`, `123_[1-3]`), or `--name`, matched against
the ledger. The cage's own job is never in the ledger.

## Not yet

- GPUs (`--gres`), and memory caps (`--mem` is free).
- `srun` and `salloc` from the cage.
- `sacctmgr`, `sinfo`: Snakemake looks up the account with sacctmgr when
  `slurm_account` is not set; set it.
- Two sessions of one project each have their own budget.

## Tests

`dune test`: `test_apptainer.ml`, test `slurm` (time and array parsing,
the option table, `#SBATCH` lines, plans and refusals, the budget,
framing, the runner and job-init with `bash -n`, binds, instructions,
policy round trip). Live (2026-12-17, small fenced test cage on MSI):
submit from the cage with `-o logs/%x-%j.out`, an array with `--wrap`,
a refusal over budget; the jobs ran in the image on other nodes with
`/work`, `$HOME`, args, the egress fence (allowed host 200, other host
blocked); squeue showed only the cage's jobs, the array as `[0-3%2]`;
sacct by name; scancel of the cage's own job refused.
