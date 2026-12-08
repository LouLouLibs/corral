# The container: Apptainer on Slurm

A shared HPC cluster has no KVM, no tap pool and no root, but it usually has
Slurm and Apptainer with unprivileged user namespaces. `corral apptainer`
runs the same policy there, as an Apptainer instance inside a Slurm job (#18).
The agent gets the same tools, the same `/work` with its read-only and hidden
carve-outs, and the same egress fence as in the microVM.

This part covers:

- this page: the two halves (an image and a transcriber), and what is
  different from the microVM;
- [Running on Slurm](running.md): starting a session, the host file with the
  `apptainer` section, which node it lands on, how long it lives;
- [Inside the container](inside.md): how each policy field maps, egress,
  what persists.

## The two halves

**1. An image of the policy's tools, built by Nix.** `mkImage` resolves tool
names the way the microVM guest does (`pkgs.${name}`, through the same module
evaluation), so a site's overlays apply unchanged. It builds from the policy
itself: `--print-policy` exports it as JSON, through the launcher's own
contract, and `mkImage` takes `tools`, each agent's `package` and
`r.packages` from that. Build it wherever Nix runs, usually the site's CI,
and push it to a registry:

```nix
# in the site flake
packages.x86_64-linux.agent-image = inputs.corral.mkImage {
  name = "myproject-tools";
  policy = ./policy.json;                    # from --print-policy, at build time
  extraTools = [ "mint-gh-token" ];          # what the site adds beyond the policy
  extraModules = [ ./my-site-guest.nix ];    # the overlays mkGuest uses
};
```

```bash
corral apptainer --policy envs/vm/apptainer.ncl --print-policy > site/policy.json
nix build .#agent-image                     # a docker archive
skopeo copy docker-archive:result docker://ghcr.io/myorg/myproject-tools:latest
```

On the cluster, nothing is built; you only pull:

```bash
apptainer pull myproject-tools.sif docker://ghcr.io/myorg/myproject-tools:latest
```

Or build it on the cluster itself, if Nix runs there (for example in an
unprivileged `nixos/nix` Apptainer sandbox with `sandbox = false`), and
convert the archive directly. Apptainer's `docker-archive:` reader wants the
outer tar uncompressed, and mksquashfs is much faster with a node-local
temp dir:

```bash
nix build .#agent-image && gunzip -c result > image.tar
APPTAINER_TMPDIR=$TMPDIR apptainer build myproject-tools.sif docker-archive://image.tar
```

The tool list is part of the image, so changing `tools` means a new image.
Write `policy.json` in the same step as the build, every time, and never by
hand: a copy kept beside the flake goes stale without telling anyone.
(`mkImage { tools = [ ... ]; rPackages = [ ... ]; }` without a policy still
works, for an image that is not tied to one.)

### The image checks itself against the policy

The image carries `/etc/corral-image.json`, the tool names and R
packages it was built from. Before `--submit` and `--attach-to`, the
launcher reads it from the SIF and compares it with the policy. If the
policy lists something the image lacks, the start stops before anything is
queued:

```
corral: the image /path/to/myproject-tools.sif lacks what the policy lists: tools gawk, util-linux.
Rebuild it from this policy (mkImage { policy = ...; }, with the JSON from
`corral apptainer --policy envs/vm/apptainer.ncl --print-policy`), or pass
--ignore-image-mismatch to start without them.
```

An image built before the manifest existed gets a warning instead. A
`docker://` reference is not checked, since reading it would mean pulling
it.

**2. The transcriber.** `corral apptainer` reads the policy and writes a
Slurm job that runs the image. With the cluster's settings in a host file
(see [Running on Slurm](running.md#host-settings-the-apptainer-section)),
a session is:

```bash
corral apptainer --policy envs/vm/apptainer.ncl --print    # show the job, change nothing
corral apptainer --policy envs/vm/apptainer.ncl --submit   # sbatch it, wait, open a shell
corral apptainer --policy envs/vm/apptainer.ncl shell      # another shell, from any node
```

The binary needs no Nix on the cluster: put it anywhere on `PATH`, with a
copy of `policy/contract.ncl` (see
[the contract path](inside.md#contract-path)).

## Differences from the microVM

- **Isolation:** namespaces, not a guest kernel. This is weaker than a VM.
  The fence holds, but a kernel bug is shared with the host.
- **Shares:** binds, not virtiofs.
- **Memory:** Slurm's cgroup sets the limit; there is no balloon and no OOM
  bookkeeping in `corral ls`.
- **Packages:** the tool set is fixed in the image, and `nix` is not
  available inside the cage.
- **Lifetime:** the session is a Slurm job, so it ends at the job's time
  limit, not at `corral down`. See
  [how long a session lives](running.md#how-long-a-session-lives).
- **No `attach` or `down`:** `corral apptainer … shell` opens a shell and
  `scancel` stops the job. `corral ls` lists the session, and from its
  live table `enter` opens a shell and `x` stops it; see
  [Listing sessions](../running.md#listing-sessions-ls).
