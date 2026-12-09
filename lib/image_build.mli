(** [corral apptainer build] (#33): make the policy's image from the
    policy itself, on this machine or as a Slurm job.

    Pure rendering, like {!Apptainer}: the CLI writes [policy.json] and
    the scripts below into {!work_dir}, then runs [build.sh] (or sbatches
    it). The steps:
    - [nix build --impure] of the flake's [mkImage] with
      [$CORRAL_IMAGE_POLICY_JSON] pointing at [policy.json], through [nix] on
      [PATH] or inside a writable Apptainer sandbox ([nix-build.sh]);
    - [apptainer build] of a SIF from the docker archive, on node-local
      disk;
    - a start of the new SIF, which also reads its manifest;
    - copy next to the image and rename over it, so a running session
      keeps the file it has open. *)

type opts = {
  image : string;  (** The SIF to write: the policy's [apptainer.image]. *)
  work : string;  (** {!work_dir}: policy.json, the scripts, logs. *)
  installable : string;  (** [flake#attr], from {!installable}. *)
  build : Policy.image_build;
  slurm : (string * string) list;
      (** Extra [#SBATCH] options for [--submit] (account, partition,
          exclude, job-name), in order; [[]] = run here. *)
  submit : bool;  (** Render the [#SBATCH] header. *)
  after : string option;
      (** A command run once the SIF is in place: [corral apptainer
          push], which writes the build manifest beside it and uploads
          both to the store. *)
}

val work_dir : state_dir:string -> string
(** [<state_dir>/apptainer/image-build]. *)

val installable :
  ?corral_flake:string -> version:string -> Policy.image_build -> string
(** The flake reference and attribute [nix build] gets. A site flake given
    as a directory becomes [path:<dir>] (so [policy.json] and other
    untracked files are seen), unless it is a git checkout, which Nix reads
    as one; any other reference is taken as it is. Without a site flake:
    [corral_flake] (from [$CORRAL_FLAKE]) else
    [github:LouLouLibs/corral/v<version>], attribute [policyImage]. *)

val sandbox_binds : opts -> string list
(** Host paths bound (at the same path) into the Nix sandbox: the work
    dir, a local flake's directory, [build.binds]. *)

val nix_script : opts -> string
(** [nix-build.sh LOCAL JOBS]: builds the installable and copies the
    archive to [LOCAL/image.tar.gz]. Inside the sandbox it also sets the
    unprivileged Nix settings and retries the derivations that a
    non-sandboxed build leaves [/homeless-shelter] behind for. *)

val script : opts -> string
(** [build.sh]: the whole build, with the [#SBATCH] header when [submit]:
    [slurm], one task, the log under [work]. CPUs, memory, time and disk
    are left to the options [build --submit OPTS] passes on sbatch's
    command line. *)

val manifest_copy : string
(** Where [build.sh] leaves the new image's manifest, under [work]. *)

val build_info : string
(** Under [work]: what [build.sh] knows of the build (time, mode, Slurm
    job, architecture, installable, policy sha256) and the new SIF's
    sha256, which ties it to that SIF. *)

val flake_metadata : string
(** Under [work]: [nix flake metadata --json] of the flake built from,
    when Nix could give it. *)

val flake_ref : string -> string
(** The flake part of [flake#attr]. *)
