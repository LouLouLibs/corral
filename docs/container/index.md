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

Or let corral do all of it: `corral apptainer build` (below) runs these
steps from the policy, on the cluster or as a Slurm job.

### Building it with corral

```bash
corral apptainer --policy envs/vm/apptainer.ncl build            # print the build script
corral apptainer --policy envs/vm/apptainer.ncl build --local    # run it here
corral apptainer --policy envs/vm/apptainer.ncl build --submit "--cpus-per-task=8 --mem=32G --time=4:00:00 --tmp=60G"
                                                                  # sbatch it (--wait to wait)
```

`build` writes the policy's JSON to `<stateDir>/apptainer/image-build/`,
runs `nix build --impure` of `mkImage` with `$CORRAL_IMAGE_POLICY_JSON` pointing
at it, turns the archive into a SIF on node-local disk, starts it once, and
renames it over `apptainer.image`. The image it replaces stays beside it as
`<image>.prev`, a hard link, until the next install: a running session keeps
reading the old file, also from another node on NFS, where a rename alone
would leave it with a bus error. If the image's manifest already covers the policy, it does nothing;
`--force` rebuilds anyway (say, after a site overlay changed a package).

`--submit` takes the job's sbatch options as one string, as you would type
them after `sbatch`; it is required. Its size is left to you and the
cluster: those options go on sbatch's command line, so they win over the
job's own `#SBATCH` lines (the job name `<jobName>-image`, the log, and the
account, partition and exclude of `apptainer.slurm`).

Which flake and which Nix come from `apptainer.build`:

```nickel
apptainer = {
  image = "/path/to/myproject-tools.sif",
  build = {
    # A flake whose `default` calls mkImage with the site's overlays and
    # extraTools. "" = corral's own `policyImage` (stock nixpkgs).
    flake = "/path/to/site-image",
    # No Nix on the cluster: a writable Apptainer sandbox that has it
    # (built with `sandbox = false`). "" = nix on PATH.
    nixSandbox = "/scratch/nix-sandbox",
    binds = [ "/path/to/a/local/flake/input" ],  # what the sandbox must see
  },
},
```

A site flake for `build` leaves `policy` out of `mkImage`: given no
`policy`, an impure build takes it from `$CORRAL_IMAGE_POLICY_JSON`.

```nix
packages.x86_64-linux.default = inputs.corral.mkImage {
  name = "myproject-tools";
  extraTools = [ "mint-gh-token" ];
  extraModules = [ ./my-site-guest.nix ];
};
```

A build whose new image still lacks something the policy lists (a flake
that passes its own `policy = ./policy.json`, say) fails with what is
missing. A submitted build's log is
`<stateDir>/apptainer/image-build/build-<jobid>.log`.

The tool list is part of the image, so changing `tools` means a new image.
Write `policy.json` in the same step as the build, every time, and never by
hand: a copy kept beside the flake goes stale without telling anyone.
(`mkImage { tools = [ ... ]; rPackages = [ ... ]; }` without a policy still
works, for an image that is not tied to one.)

### Keeping built images: the manifest and the store

Each build leaves a **build manifest** beside the SIF, `<image>.json`.
It records what is in the image and where it came from:

- the image's own manifest: tool names, and for each the Nix package,
  version and store path (`versions`, `rVersions`);
- `sif`: the SIF's sha256 and size;
- `built`: UTC time, `local` or `submit`, the Slurm job, the architecture;
- `source`: the installable, the flake's revision (or dirty revision),
  narHash and every locked input, the policy's sha256, and corral's
  version and revision.

With `apptainer.store`, the build also uploads the SIF and its manifest to
S3. Every build is kept, and the SIF on disk becomes only a copy:

```nickel
apptainer = {
  image = "/scratch/images/myproject-tools.sif",   # the copy sessions run from
  store = {
    url = "s3://bucket/APPTAINER-IMAGES",          # builds go under <url>/myproject-tools/
    endpoint = "https://s3.example.edu",           # an S3-compatible store; "" = AWS
    credentialsFile = "/home/me/.config/aws/credentials",   # "" = the AWS CLI's lookup
    # id = "20261209T094609Z-5201783d2415",        # pin a build; "" = the newest
  },
},
```

Under `<url>/<name>/` (`name` is `store.name`, else the SIF's file name
without `.sif`), each build is `<id>.sif` and `<id>.json`. `latest.json` is
a copy of the newest manifest. An id is the build's UTC time and the start
of the SIF's sha256, and no build is ever overwritten.

```bash
corral apptainer --policy envs/vm/apptainer.ncl images        # the store's builds
corral apptainer --policy envs/vm/apptainer.ncl images ID     # one build's manifest
corral apptainer --policy envs/vm/apptainer.ncl pull [ID]     # fetch a build over the image
corral apptainer --policy envs/vm/apptainer.ncl push          # record and upload the image here
```

Before `--submit` and `--attach-to`, corral reads `latest.json` (or the
pinned `id`). If the image on disk is missing, or is a different build, it
downloads that build next to the image, checks its sha256 and renames it
into place, keeping the old one as `<image>.prev`. A scratch purge therefore costs one download instead of a
rebuild. When the store cannot be read, the session starts from the image
on disk, with a warning. To roll back, pin `store.id`, or run `pull ID` as
a one-off.

The transfers go through the `aws` CLI. For an endpoint other than AWS,
corral asks it to send checksums only where required, since Ceph and MinIO
reject the newer defaults. Credentials stay in the credentials file and
are never written into the policy.

`push` is also how an existing image gets into the store. If the image was
not made by the last build in this state directory, its manifest lists its
tools but cannot say how it was built.

### The image checks itself against the policy

The image carries `/etc/corral-image.json`, the tool names and R
packages it was built from. Before `--submit` and `--attach-to`, the
launcher reads it from the SIF and compares it with the policy. If the
policy lists something the image lacks, the start stops before anything is
queued:

```
corral: the image /path/to/myproject-tools.sif lacks what the policy lists: tools gawk, util-linux.
Rebuild it from this policy:
  corral apptainer --policy envs/vm/apptainer.ncl build --submit "SBATCH OPTIONS"
or pass --ignore-image-mismatch to start without them.
```

A missing image stops the start the same way.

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
