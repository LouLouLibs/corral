---
name: corral-microvm
description: Use on the NixOS host to launch, attach to, stop or troubleshoot a KVM guest. A launch without a backend subcommand, corral attach, down and clean target VMs. The ls command also lists containers.
---

# Manage a corral microVM

Replace `P` with the policy path and `ID` with a VM session ID.

```bash
corral ls --plain
corral --policy P --show       # resolve without taking a network slot
corral --policy P --detach     # boot headless and print connection details
corral attach ID               # SSH login, Ctrl-D leaves the VM running
corral down ID                 # stop a detached VM and release its slot
corral clean ID                # remove a finished VM's registry entry
```

- Without an ID, `attach` and `down` require exactly one eligible VM
  for the current project. Use an unambiguous ID prefix elsewhere.
- Bare `corral` on a terminal offers choices based on the project.
  A terminal launch with SSH enabled normally detaches and attaches.
  Scripts own the VM's lifetime unless you pass `--detach`.
- For `--console`, log out or press Ctrl-C in the launching terminal.
  A live foreground launcher refuses `down`. With `session.ssh = false`,
  use the console. Neither `--detach` nor SSH attach works.
- When slots are busy, launches queue. Check the holders before starting
  another VM. Stopping one ends all its agents. Use `corral ls --all --plain`
  to review records before cleaning all finished VMs with `corral clean --exited`.

## Troubleshooting

- Check `CORRAL_FLAKE` for build failures. The installed wrapper defaults
  it to the flake exporting `nixosConfigurations.corral`.
- For SSH failures, follow the printed `console.log` path. Use `--keep-state`
  on a foreground retry to retain `/run/corral/session-<pid>/etc/`.
  This staging directory is separate from persistent project state.
- Check `<stateDir>/startup.log` for startup commands unless overridden
  and `<stateDir>/bootstrap.log` for fenced proxy setup. The usual state
  directory is `~/.local/state/microvm/<project-basename>`.
- In a fenced guest run `journalctl -u corral-egress-proxy | grep denied`.
  Check the host and port before changing policy. Relaunch to apply edits.

See `docs/running.md` and `docs/troubleshooting.md`.
