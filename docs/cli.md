# Command line

```
corral [--policy PATH] [--detach | --console] [--egress MODE] [--show]
            [--keep-state] [--fast]
corral attach [ID]
corral down [ID]
corral ls [--all] [--plain]
corral clean ID… | --exited
corral --version | --version-long
corral apptainer --policy PATH [OPTIONS] (--print | --submit [--detach] | --attach-to JOBID | shell | sessions | --print-policy)
corral apptainer --policy PATH [OPTIONS] build [--local | --submit SBATCH_OPTS [--wait]] [--force]
corral apptainer --policy PATH [OPTIONS] (push | pull [ID] | images [ID])
corral docker --policy PATH [OPTIONS] (--print | up [--detach] | shell | down | sessions | --print-policy)
```

## Launching

| Flag | Effect |
|---|---|
| *(none)* | On a terminal: boot detached, then attach this terminal over ssh. `Ctrl-D` leaves the VM running. Without a terminal, the launcher owns the VM until it exits. |
| `--policy PATH` | Read the policy from `PATH`. Without it, auto-discover under the project root; see [Writing a policy](policies.md#where-the-launcher-looks). Fields: [policy contract](contract.md). |
| `--detach` | Boot headless and return to the prompt. Reach it with `attach`; it lives until `down`. Implies `--keep-state`. Needs [`session.ssh`](contract.md#boot-and-session). |
| `--console` | Make this terminal the VM's console (the old foreground mode). Logging out powers the VM off. Device: [`console`](contract.md#boot-and-session). |
| `--egress MODE` | Override the network posture: `fenced` (default), `unfenced`, `airgap`. Operator-only; the policy side is [`egress.hosts` / `egress.none`](contract.md#network). See [Network and egress](network.md). |
| `--show` | Validate the policy, print it resolved with the egress posture, and exit. Takes no slot. |
| `--keep-state` | Keep `/run/corral/session-<pid>/` after exit, for debugging. |
| `--fast` | Build the guest image with multi-threaded `mkfs.erofs`: 2–4× faster, 10–30% larger, not cache-shared with a normal build. |

`corral --version` prints the release version, e.g. `corral 0.2.5-dev`, taken from the repo's `VERSION` file. `--version-long` adds the commit the binary was built from, e.g. `corral 0.2.5-dev (82ff80b)`; a build from a tree with uncommitted changes reads `<hash>-dirty`.

## Subcommands

| Command | Effect |
|---|---|
| `attach [ID]` | Open an independent shell in a running VM over ssh. Without `ID`: this project's VM, or the only one. Prints the reattach/stop commands on exit. |
| `down [ID]` | Power off a detached (or orphaned) VM, release its slot and remove its state dir (the session then lists as `exited`). Refuses a VM still owned by its launching terminal. |
| `ls [--all] [--plain]` | Every session, microVM and container. On a terminal, a live table: `enter` opens a shell, `d` a host shell in the project dir, `x` stops, `l` shows the log, `q` quits. `--plain` (or no terminal) prints tables; `--all` adds exited sessions. See [Running VMs](running.md#listing-sessions-ls). |
| `clean ID…` / `clean --exited` | Delete finished sessions: registry entry, per-project link, stale `/run` state, orphaned `virtiofsd`s. Refuses running sessions. |

## The container: `apptainer`

`corral apptainer` runs the policy as an Apptainer instance in a Slurm
job; see [Running on Slurm](container/running.md). `corral apptainer
--help` prints the full list.

| Flag | Effect |
|---|---|
| `--print` | Print the job script and stage nothing (the default). |
| `--submit` | Stage the session, `sbatch` it, wait until it is ready and open a shell. |
| `--detach` | With `--submit` or `--attach-to`: return at once instead of opening a shell. |
| `--attach-to JOBID` | Run the session as a step of an allocation you hold (`srun --overlap`). |
| `shell` | A login shell in the running instance, from any node. |
| `sessions` | This project's sessions: name, job, node, Slurm state. |
| `--session NAME` | Another session of the project in its own job; hostname, instance and job name get `-NAME`, `$HOME` is shared. Give it to `shell` too. |
| `--image REF` | SIF path or `docker://…`; else `apptainer.image`, else `$CORRAL_IMAGE`. |
| `--project DIR` | Host dir bound at `/work`; default the policy's `project` if it exists here. |
| `--time`, `--partition`, `--account` | Passed to `sbatch`; override `apptainer.slurm`. |
| `--gpu GRES` | `sbatch --gres`; also adds `--nv`. |
| `--job-name NAME` | `sbatch --job-name`; overrides `apptainer.slurm.jobName` (default `corral-<guest.hostname>`). |
| `--exclude NODES` | `sbatch --exclude`, comma-separated; added to `apptainer.slurm.exclude`. |
| `--no-exclude-launch-node` | Allow the node `--submit` runs on; see [which node it lands on](container/running.md#which-node-it-lands-on). |
| `--print-policy` | Print the policy as JSON, exported through this binary's contract: what `mkImage { policy = …; }` builds from. |
| `build` | Make `apptainer.image` from the policy: alone it prints the script, `--local` runs it here, `--submit "SBATCH_OPTS"` sbatches it with those options on sbatch's command line (one string, required; `--wait` waits). Skipped when the image already covers the policy, unless `--force`. See [building it with corral](container/index.md#building-it-with-corral). |
| `push` | Write the image's build manifest beside it (`<image>.json`) and upload both to `apptainer.store`. A build the store has already is not sent again. See [keeping built images](container/index.md#keeping-built-images-the-manifest-and-the-store). |
| `pull [ID]` | Fetch build `ID` (default: `store.id`, else the newest) from the store over the image, after checking its sha256. |
| `images [ID]` | List the store's builds (`*` marks the newest, `=` the image here). With `ID`, print that build's manifest. |
| `--ignore-image-mismatch` | Start even if the image's manifest lacks a tool or R package the policy lists; see [the image check](container/index.md#the-image-checks-itself-against-the-policy). |
| `--egress MODE` | `fenced` (default), `unfenced` or `airgap`, as for a VM. |
| `--bind SRC[:DST[:ro]]` | Extra bind, repeatable, after the policy's. |
| `--env NAME=VALUE` | Exported in the login profile after the policy's `env` and `apptainer.env`. |

## The container: `docker`

`corral docker` runs the policy as a Docker or Podman container on
this machine; see [Docker or Podman](docker/index.md). `corral docker
--help` prints the full list.

| Flag | Effect |
|---|---|
| `--print` | Print the commands `up` runs; stage nothing (the default). |
| `up` | Stage the session, start the proxy and the cage, wait until ready, open a shell. |
| `--detach` | With `up`: return once the cage is ready. |
| `shell` | A login shell in the running cage. |
| `down` | Stop and remove the cage and its proxy. |
| `sessions` | This project's sessions and whether each runs. |
| `--session NAME` | Another session of the project, with its own cage and proxy; as for `apptainer`. Give it to `shell` and `down` too. |
| `--print-policy` | As for `apptainer`. |
| `--image REF`, `--archive PATH` | Override `docker.image` / `docker.archive`. |
| `--runtime docker\|podman` | Override `docker.runtime`. |
| `--user host\|root` | Override `docker.user`. |
| `--project`, `--egress`, `--bind`, `--env`, `--ignore-image-mismatch` | As for `apptainer`. |

## Environment

| Variable | Use |
|---|---|
| `CORRAL_FLAKE` | Path of the flake exporting `nixosConfigurations.corral` (the host config). Set by the installed wrapper; required to boot, unused by `--show`. |
| `XDG_STATE_HOME` | Base of the per-project state dirs (default `~/.local/state`). |
| `CORRAL_IMAGE` | `apptainer`: the image when neither `--image` nor `apptainer.image` gives one. |
| `CORRAL_CONTRACT` | `apptainer`: the contract a policy is exported against where the NixOS host path does not exist (default: `<prefix>/share/corral/contract.ncl` next to the binary). |
