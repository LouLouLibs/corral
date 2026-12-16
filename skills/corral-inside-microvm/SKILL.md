---
name: corral-inside-microvm
description: Use inside a corral NixOS microVM to check persistence, agents, startup or network failures. Look for vm-agents and the NixOS microVM opening line in the generated instructions.
---

# Inside a corral microVM

Read your file under `/etc/corral/instructions/<agent>/`. Run `vm-agents`
for the login banner and `cat /etc/corral/microvm-loaded.json` for the
resolved policy. Match `/etc/corral/session-id` to the host's VM listing.

- Save files in writable parts of `/work` or persistent writable shares.
  The root is tmpfs. Expect ordinary home files and `/tmp` to disappear.
  With bind auth, check the agent's config mode, state lists and
  `syncFiles` to see which history and credentials survive.
- Use `tmux` for work that must survive an SSH disconnect. Corral
  supplies no rex pane client or container readiness file here.
- `agent-run` starts the default agent. Each `<name>-run` wrapper adds
  policy flags that can disable prompts. Plain commands omit those flags.
  There is no sudo. Request missing tools through the host policy.

## Diagnose startup and egress

```bash
journalctl -b -u agent-home-init          # bind auth
systemctl status agent-sync.path         # when syncing files
journalctl -b -u corral-startup-hooks    # when commands are configured
systemctl status corral-egress-proxy     # fenced only
journalctl -b -u corral-egress-proxy | grep denied
```

Check the startup log shown at login, normally
`/var/lib/corral-state/startup.log`. The policy can override it with
`startup.logFile`.

In fenced mode use the configured HTTPS proxy on `127.0.0.1:3128` and
system CA bundle. Compare the destination with `/etc/corral/egress-hosts`.
CONNECT permits only port 443. Report the denied host and port to the
operator. Airgapped and unfenced VMs have no corral proxy.
