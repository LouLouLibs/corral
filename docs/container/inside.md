# Inside the container

The cage aims to look like the microVM guest from the inside: the project at
`/work`, the policy's tools on `PATH`, `claude` and `codex`, the
same env and secrets, and an egress allowlist. This page lists where it
comes from and where it differs.

## How each policy field maps

| policy | in the cage |
|---|---|
| `project` | bound at `/work`; `--project DIR` overrides a path that only exists on the NixOS host |
| `work.default`, `work.readOnly` | `/work` rw or ro; each expanded `readOnly` match re-bound `:ro` on top |
| `work.hidden` | an empty read-only dir over a directory, `/dev/null` over a file |
| `inputs`, `shares` | binds at `/inputs/<basename>` and at their `mountPoint` |
| `egress.hosts`, `proxyAuth` | see [Egress](#egress) |
| `secrets` (`'agent`), `env` | `/etc/corral/agent-secrets/`, `env-vars`, sourced by every login shell |
| `secrets` (`'proxy`) | read by the host-side proxy only; shadowed in the cage |
| `git` | `/etc/corral/gitconfig` (identity, `allowedGithubOrgs` rewrites) |
| `auth = 'bind`, agent profiles | config dir bound read-only; `~/<configDir>` built from it as in the guest |
| `agent`, `extraAgents` | the agents on `PATH`; see [Agents](#agents) |
| `resources` | `--cpus-per-task`, `--mem` |
| `startup.commands` | run in `/work` before the session is marked ready |
| `guest.hostname`, `guest.username` | `--hostname`, `$HOME=/home/<username>` |
| `agentInstructions` | the agent's instructions file, with a preamble that describes the container (not a microVM) |
| `apptainer` | the [host settings](running.md#host-settings-the-apptainer-section); not visible inside |

## Agents

Run the agents as `claude`, `codex` and `agy`. The microVM's `<name>-run` wrappers
are not made in the cage.

`codex` is a shim in `/etc/corral/bin`, which comes first on `PATH`.
codex's own sandbox (bubblewrap) cannot nest inside Apptainer's:
`--containall` leaves `/dev` without `/dev/full`, and past that bwrap
cannot remount `/`. Without the shim, codex fails at start with
`bwrap: Can't open source /dev/full`. The shim adds
`-c sandbox_mode="danger-full-access"`. That turns codex's in-process
sandbox off and keeps its approval prompts, since the cage is the boundary.

## Skills

At start, every agent in the cage (claude and codex alike) gets the
backend's inside skill, `corral-inside-apptainer` or
`corral-inside-docker` (from `skills/` in the corral repo): what persists,
how to diagnose a denied fetch, and how to use `corral-pane`. Corral stages
it in `/etc/corral/skills/`, and `init.sh` copies it into
`~/<configDir>/skills/` (for antigravity, `~/.gemini/config/skills/`, where
`agy` looks).

That dir is rebuilt at each start. It also links the skills in the host's
`~/<configDir>/skills` when the config is bound (`auth = 'bind`), so your
own skills come along, read-only. A skill the cage writes there itself is
kept. An agent's `skillsHost` adds more host dirs of skills (relative to
`$HOME`; missing ones are skipped). Each skill in them is bound
read-only on its own at `/var/lib/corral-skills/<agent>/<name>`, so a skill
that is a link to somewhere else on the host still arrives. For codex it defaults to
`[".codex/skills"]`, where codex keeps your skills even when `CODEX_HOME`
points elsewhere.

## Other agents and rex panes

With `apptainer.panes.enable = true`, `corral-pane` in the cage lets agents
message each other and open rex panes. `corral-pane --help` lists the
commands; the agent's instructions file explains them.

- **Messages:** `corral-pane msg <agent> "..."`. They are delivered into the
  receiving agent's context by its hooks. For claude, the `claude` shim loads
  `/etc/corral/claude-settings.json`. For codex, `init.sh` writes
  `$CODEX_HOME/hooks.json` (your own entries there are kept), and codex
  asks once to trust it. Codex gets its mail when a turn starts; claude
  also after each tool call and before it stops.
- **Panes:** `corral-pane open --label tests -- make test` opens a rex pane
  next to the user's, holding a new shell in the cage. This needs
  `corral apptainer shell` to have been run from rex: that starts a broker on
  the rex host (log: `<state dir>/apptainer/panes/broker.log`). The broker
  types only into panes it opened, each marked by a nonce in its `srun`.
  An idle claude in such a pane is woken by a fixed one-line prompt that
  bash would ignore (`: corral - you have new messages …`).

How to use it from rex: [Running on Slurm](running.md#rex-panes-and-agents-talking-to-each-other).
Design and limits: [docs/dev/panes.md](../dev/panes.md).

## Egress

The cage runs with `--net --network none`: it has loopback and nothing else.
The allowlisting proxy, `corral-egress-proxy`, runs from the same image on the
host side of the job, with the host's network. It listens on a socket in a
`0700` directory that is also bound into the cage. Inside, `corral-egress-proxy
--relay-from 127.0.0.1:3128 --relay-to unix:…` gives tools the usual
`HTTPS_PROXY=http://127.0.0.1:3128`. So the allowlist is enforced, not
advisory: a process that ignores the proxy variables has no route out.

The proxy's per-session CA is appended to the image's CA bundle at
`/tmp/vm-ca-bundle.crt`, and `SSL_CERT_FILE` and friends point there.
`--egress` modes map as: `fenced` (the default) as above; `airgap` is
`--network none` with no proxy; `unfenced` uses the host's network.

The proxy's log is `<stateDir>/apptainer/proxy.log` on the host.

## What persists

| Path in the cage | Lives in | Survives a new job |
|---|---|---|
| `/work` | the project on the cluster | yes |
| `$HOME` (`/home/<username>`) | `<stateDir>/apptainer/home` | yes: logins, history, `.bashrc`, `.gitconfig` |
| `/tmp` | the node's local disk | no |
| everything else | the read-only image | fixed in the image |

Because `$HOME` persists, files you put there (a prompt in `.bashrc`, a git
credential helper in `.gitconfig`) are there in every later session.

## Contract path

Policies import the contract from the NixOS host path
`/run/current-system/sw/share/corral/contract.ncl`. Where that path does
not exist, the launcher exports a sibling copy of the policy that imports
`$CORRAL_CONTRACT` instead (default:
`<prefix>/share/corral/contract.ncl` next to the binary). This applies
through imports too: a host file that imports `microvm.ncl`, which imports
the contract, works unchanged.
