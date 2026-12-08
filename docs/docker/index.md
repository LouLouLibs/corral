# The container: Docker or Podman

On a machine with neither KVM nor a Slurm cluster, such as a Linux laptop or
a workstation, `corral docker` runs the same policy as a Docker or Podman
container (#24). It is the [Apptainer](../container/index.md) cage run by a
different runtime: the same image, the same staged `/etc/corral`, the
same binds and the same egress fence.

## The image

Build it with `mkImage` from the policy, as for Apptainer (see
[the image](../container/index.md#the-two-halves)). The result is already a
docker archive. Load it once, or let the launcher load it on first use from
`docker.archive`:

```bash
corral docker --policy envs/vm/docker.ncl --print-policy > site/policy.json
nix build .#agent-image                  # result: a docker archive
podman load -i result                    # or docker load -i result
```

The image carries `/etc/corral-image.json`, and `up` checks it against
the policy before it starts anything, as `--submit` does for Apptainer.

## Host settings: the `docker` section

```nickel
# envs/vm/docker.ncl
(import "microvm.ncl") & {
  project | force = "/home/alice/src/myproject",
  docker = {
    image = "myproject-tools:latest",
    archive = "/home/alice/images/myproject-tools.tar.gz",   # loaded if missing
    runtime = 'auto,          # 'docker | 'podman; 'auto = podman if installed
    runtimeArgs = [],         # global flags, e.g. ["--root", "/local/containers"]
    user = 'auto,             # 'host | 'root; see below
    binds = [ { source = "/data/cache", readOnly = true, optional = true } ],
    env = { NAME = "value" },
  },
}
```

Each field has a flag of the same name (`--image`, `--archive`,
`--runtime`, `--user`, `--bind`, `--env`) that wins over it.

## Start, reconnect, stop

```bash
corral docker --policy envs/vm/docker.ncl --print          # the commands, nothing run
corral docker --policy envs/vm/docker.ncl up               # start, wait, open a shell
corral docker --policy envs/vm/docker.ncl up --detach      # start, wait, return
corral docker --policy envs/vm/docker.ncl shell            # another shell
corral docker --policy envs/vm/docker.ncl down             # stop and remove both containers
corral docker --policy envs/vm/docker.ncl sessions         # this project's sessions, running or not
```

`up` stages `<stateDir>/docker/`, starts the proxy, waits for its socket,
starts the cage, waits for its startup commands, then opens a login shell.
Leaving the shell leaves the cage running. Unlike a Slurm job, there is no
time limit: it lives until `down`, or until the runtime stops it.

### Several sessions of one project

`--session NAME` runs another session of the same project, with its own
cage and proxy, for example one per worktree:

```bash
corral docker --policy envs/vm/docker.ncl --session east up --detach
corral docker --policy envs/vm/docker.ncl --session west up --detach
corral docker --policy envs/vm/docker.ncl --session east shell
corral docker --policy envs/vm/docker.ncl --session east down
```

It works as for [Apptainer](../container/running.md#several-sessions-of-one-project):
the session's `etc/`, `run/` and `proxy/` live under
`<stateDir>/docker/sessions/NAME/`; the hostname and both container names
get `-NAME`; `$CORRAL_SESSION` is set inside; `$HOME`
(`<stateDir>/docker/home`) is shared, with a startup log per session.
`shell` and `down` need the same `--session` as `up`; `corral ls` lists
them all and opens a shell in any (see
[Listing sessions](../running.md#listing-sessions-ls)). The cages split this
machine's CPUs and memory, each up to `resources`.

## Two containers and the fence

| container | network | runs |
|---|---|---|
| `corral-<hostname>-proxy` | the host's (`--network host`) | `corral-egress-proxy`: the allowlist, the MITM CA, secret injection |
| `corral-<hostname>` | none (`--network none`) | the cage: `init.sh`, then `sleep`; your shells and agents |

They share `<stateDir>/docker/run`, where the proxy listens on a unix
socket. Inside the cage, `corral-egress-proxy --relay-from 127.0.0.1:3128`
forwards to it, and the login profile sets `HTTPS_PROXY`. The cage has
no other route out, so the allowlist is enforced, not advisory.
`--egress airgap` starts no proxy; `--egress unfenced` gives the cage
the host's network.

What only the proxy may read (the MITM CA's key, proxy-scoped secrets)
is moved out of the staged `etc/` into `<stateDir>/docker/proxy/`, which
only the proxy container mounts, at `/proxy`. The cage's
`/etc/corral` does not contain them at all.

Both containers run with `--cap-drop ALL` and `no-new-privileges`. The
cage's root filesystem is read-only, with tmpfs on `/tmp` and `/var/tmp`.

## Who the cage runs as

| `user` | flags | for |
|---|---|---|
| `'host` | `--user <uid>:<gid>`, and a passwd naming that uid | Docker, or Podman with subordinate ids |
| `'root` | none, plus `IS_SANDBOX=1` | rootless Podman: root in the container is you on the host |
| `'auto` | `'root` for rootless Podman, `'host` otherwise | |

Files the cage writes in `/work` are owned by you either way. Claude Code
refuses `--dangerously-skip-permissions` as root unless `IS_SANDBOX=1` is
set, which `'root` mode does.

## Rootless Podman without subordinate ids

Some machines (shared clusters, for example) let users run rootless Podman
but give them no `/etc/subuid` range and no `/dev/net/tun`. The backend
still works there:

- **Users:** only your own uid is mapped, so `'auto` picks `'root`.
- **Network:** only `none` and `host` work, which is all the backend uses.
- **Storage:** the default store under `$HOME` may sit on a network
  filesystem that rejects image layers (`lsetxattr ... operation not
  supported`). Put it on a local disk, and ignore the ownership of
  non-root files in layers, which a single uid cannot represent. Nix
  images own everything as root, so nothing is lost:

  ```nickel
  runtimeArgs = [ "--root", "/local/disk/containers", "--runroot", "/tmp/pr-1000",
                  "--storage-opt", "overlay.ignore_chown_errors=true" ],
  ```

  (`--runroot` must be shorter than 50 characters.)
- **Limits:** on cgroup v1, rootless Podman cannot set CPU or memory
  limits; the launcher leaves them out and says so.

## Differences from the other backends

- **Isolation:** namespaces and seccomp, not a guest kernel. This is weaker
  than the microVM. On a Mac, Docker itself runs in a Linux VM, which is a
  real boundary from the host, but the arm64 image is not built yet.
- **Lifetime:** until `down`, not a Slurm time limit.
- **Tools:** fixed in the image, as for Apptainer.
