# Inside the container

The cage aims to look like the microVM guest from the inside: the project at
`/work`, the policy's tools on `PATH`, `claude-run` and `codex-run`, the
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
| `agent`, `extraAgents` | `<name>-run` and `agent-run` in `/etc/corral/bin`, first on `PATH`; see [Agents](#agents) |
| `resources` | `--cpus-per-task`, `--mem` |
| `startup.commands` | run in `/work` before the session is marked ready |
| `guest.hostname`, `guest.username` | `--hostname`, `$HOME=/home/<username>` |
| `agentInstructions` | the agent's instructions file, with a preamble that describes the container (not a microVM) |
| `apptainer` | the [host settings](running.md#host-settings-the-apptainer-section); not visible inside |

## Agents

`/etc/corral/bin` comes first on `PATH`. It holds one `<name>-run` per agent,
plus `agent-run` for the session default. Each runs the agent with the
policy's `flags`, so prompts are off, as in the microVM guest.

Bare `codex` is a shim there too. codex's own sandbox (bubblewrap) cannot
nest inside Apptainer's: `--containall` leaves `/dev` without `/dev/full`,
and past that bwrap cannot remount `/`. Without the shim, codex fails at
start with `bwrap: Can't open source /dev/full`. The shim adds
`-c sandbox_mode="danger-full-access"`. That turns codex's in-process
sandbox off and keeps its approval prompts, since the cage is the boundary.
Bare `claude` is left as it is.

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
