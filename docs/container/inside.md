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
| `secrets` (`'agent`), `env` | `/etc/vm-launcher/agent-secrets/`, `env-vars`, sourced by every login shell |
| `secrets` (`'proxy`) | read by the host-side proxy only; shadowed in the cage |
| `git` | `/etc/vm-launcher/gitconfig` (identity, `allowedGithubOrgs` rewrites) |
| `auth = 'bind`, agent profiles | config dir bound read-only; `~/<configDir>` built from it as in the guest |
| `resources` | `--cpus-per-task`, `--mem` |
| `startup.commands` | run in `/work` before the session is marked ready |
| `guest.hostname`, `guest.username` | `--hostname`, `$HOME=/home/<username>` |
| `agentInstructions` | the agent's instructions file, with a preamble that describes the container (not a microVM) |
| `apptainer` | the [host settings](running.md#host-settings-the-apptainer-section); not visible inside |

## Egress

The cage runs with `--net --network none`: it has loopback and nothing else.
The allowlisting proxy, `vm-egress-proxy`, runs from the same image on the
host side of the job, with the host's network. It listens on a socket in a
`0700` directory that is also bound into the cage. Inside, `vm-egress-proxy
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
`/run/current-system/sw/share/vm-launcher/contract.ncl`. Where that path does
not exist, the launcher exports a sibling copy of the policy that imports
`$VM_LAUNCHER_CONTRACT` instead (default:
`<prefix>/share/vm-launcher/contract.ncl` next to the binary). This applies
through imports too: a host file that imports `microvm.ncl`, which imports
the contract, works unchanged.
