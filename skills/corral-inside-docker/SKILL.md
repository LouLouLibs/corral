---
name: corral-inside-docker
description: Use inside a corral cage whose generated /etc/corral/instructions files say Docker/Podman to check persistence, startup, tools, egress or rootless user identity.
---

# Inside a corral Docker/Podman cage

Read your file under `/etc/corral/instructions/<agent>/`. Its opening
names the backend. Both container backends have the following files.
Neither runs corral services under systemd.

```bash
cat /etc/corral/microvm-loaded.json
cat /run/corral/ready
tail -n 40 "$HOME/.corral/startup${CORRAL_SESSION:+-$CORRAL_SESSION}.log"
```

`ok` means initialization finished. A blocking command writes `failed`.
Check the log even after `ok` for warnings. Use `startup.logFile` instead
of the default above if set.

Save work in writable parts of `/work`, the mounted project. Sessions
under the same backend and state directory share a persistent `$HOME`,
including logins. Temporary files in `/tmp` and `/var/tmp` disappear when
the host removes the cage with `down`. Leaving a shell keeps it running.
The root filesystem is read-only and capabilities are dropped. Under
rootless Podman, UID 0 maps to the invoking host user.

Use configured agents by command name. For the Codex preset, corral puts
a shim in `/etc/corral/bin` first on PATH. It disables Codex's nested
sandbox. If an image tool is missing, report the command and the relevant
`tools` entry to the host operator for an image rebuild.

## Diagnose a fetch

In fenced mode, check `HTTPS_PROXY` (normally `http://127.0.0.1:3128`)
and `/etc/corral/egress-hosts`. Keep TLS verification on. `SSL_CERT_FILE`
includes the proxy CA. A CONNECT 403 can mean a disallowed host or a port
other than 443. Report the host and port. The operator can check the
proxy container's runtime logs. Airgapped and unfenced cages have no
corral proxy.

Docker has no rex broker. Shared staging can install `corral-pane` if
the policy enables Apptainer panes. Run `corral docker --policy P shell`
on the host with the same policy and session for a second terminal.
