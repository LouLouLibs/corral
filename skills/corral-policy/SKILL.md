---
name: corral-policy
description: Use on the host to write, review or validate corral Nickel policies shared by all backends. Check whether the launcher uses plain corral for a VM, corral apptainer for Slurm or corral docker for Docker and Podman.
---

# Edit a corral policy

Find the file passed to `--policy` and follow its imports. A policy can
contain settings for several backends. Check `policy/contract.ncl` for
types and defaults and `docs/contract.md` for field meanings.

A minimal NixOS policy uses an absolute host project path.

```nickel
let c = import "/run/current-system/sw/share/corral/contract.ncl" in
{ project = "/path/to/project" } | c.Policy
```

Keep site settings in the project's backend file when it imports a
shared base. Use `| force` to replace an explicit value.

```nickel
(import "microvm.ncl") & {
  apptainer.slurm.jobName | force = "myproj",
  apptainer.panes.enable = true,
}
```

## Choose the field

- `work.default` sets `'rw` or `'ro` for `/work`. Use project-relative
  paths in `work.readOnly` and `work.hidden`. Absolute `inputs` mount
  read-only at `/inputs/<basename>`. Entries in `shares` have `source`,
  `mountPoint` and optional `readOnly` (defaults to false).
- `egress.hosts` entries cover subdomains. Add the narrowest required
  name. CONNECT only allows port 443. Set `egress.none = true` for
  airgap. Only the operator can select unfenced mode at launch.
- Use `env` for nonsecret strings. Each `secrets` entry names a `source`
  and `env`. Scope defaults to `'agent`. Use `scope = 'proxy` with
  `proxyAuth` for proxy-injected credentials.
- Set `agent` and `extraAgents` with distinct names and presets
  `'claude`, `'codex` or `'antigravity`. Put per-agent guidance in `instructions`.
- `tools` lists nixpkgs attributes. Rebuild container images for new
  tools. Use `resources.vcpu` and `resources.memMb` for sizing.
- `startup.commands` runs in `/work`. Each entry has a `command` and
  optional `onFailure` (`'warn` by default or `'block` to fail startup).
  Set `startup.logFile` to a writable path for a custom log.

## Validate the target

Replace `P` with the policy path. Container previews need an image
reference. Export JSON first to check the policy without starting a cage.

```bash
corral --policy P --show
corral apptainer --policy P --print-policy
corral apptainer --policy P --print
corral docker --policy P --print-policy
corral docker --policy P --print
```

When the NixOS import is missing, both container commands can substitute
the installed contract next to the binary under `<prefix>/share/corral/`.
Set `CORRAL_CONTRACT` to an absolute contract path to override that fallback.
Relaunch the target session to apply changes.
