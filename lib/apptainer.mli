(** Apptainer backend (#18): run a policy as an Apptainer instance on a
    Slurm cluster instead of as a microVM.

    Pure rendering only; {!Stage} still writes the [etc] files (egress
    hosts, instructions, secrets, env vars, proxy CA) and the CLI in
    [bin/main.ml] decides whether to print, [sbatch] or [srun] the job.

    The session lives in [<state_dir>/apptainer]:
    - [etc/]  the staged [/etc/corral] (bound read-only; its
      [proxy-secrets/] and [proxy-ca-key.pem] are shadowed in the cage),
    - [home/] the agent's [$HOME], persistent across sessions,
    - [run/]  mode-0700 dir holding the egress socket,
    - [job.sh] the rendered job, [job.id] the Slurm job it runs in.

    Differences from the microVM, by design: binds instead of virtiofs,
    user namespaces instead of a guest kernel, the host's Slurm cgroup
    instead of the VM's memory limit. *)

type opts = {
  image : string;  (** SIF path or [docker://...] reference (from [mkImage]). *)
  state_dir : string;  (** Host dir for this session; see the layout above. *)
  instance : string;  (** Apptainer instance name. *)
  project : string;  (** Host project dir bound at [/work]. *)
  time : string option;  (** [sbatch --time]; [None] = cluster default. *)
  partition : string option;
  account : string option;
  gpu : string option;
      (** [sbatch --gres] value (e.g. ["gpu:1"]). Also turns on [--nv]. *)
  exclude : string list;  (** [sbatch --exclude]; [[]] = none. *)
  job_name : string option;  (** [sbatch --job-name]; [None] = [instance]. *)
  session : string option;
      (** [--session NAME]: a second (third, ...) session of the same
          project, with its own job, instance, etc/ and run/ under
          [apptainer/sessions/NAME/]; [home/] stays shared. [None] = the
          unnamed session, in [apptainer/] itself. *)
  extra_binds : bind list;
      (** Site binds from [--bind], mounted last (e.g. the target of a
          symlink in the project that points outside it). *)
}

and bind = { src : string; dst : string; ro : bool }

val parse_bind : string -> (bind, string) result
(** [SRC], [SRC:DST] or [SRC:DST:ro]|[:rw], as Apptainer spells it.
    [SRC] must be absolute; [DST] defaults to [SRC]. *)

val fenced : Policy.t -> bool
(** Egress goes through the allowlisting proxy (mode [Allowlist] and not
    [egress.none]). *)

val home : Policy.t -> string
(** [/home/<guest.username>] — needs a resolved policy. *)

val skill_entries :
  ?list_dir:(string -> string list) -> ?is_dir:(string -> bool) -> string list -> string list
(** One host path per skill in the given dirs (first name wins). *)

val with_host_configs :
  ?list_dir:(string -> string list) -> ?is_dir:(string -> bool) -> home:string -> Policy.t -> Policy.t
(** For [auth = bind]: each agent's [config_host] as [home/<config_dir>],
    unless already set, without touching the disk ([--print]). The
    staging path uses [Boot.prepare_host_paths], which also creates the
    directories so their binds do not fail. Relative [skills_host] dirs
    are resolved against [home] too, then expanded by [skill_entries]. *)

val skill_binds : Policy.t -> Policy.agent -> (string * string) list
(** (host dir, cage dir) of an agent's resolved extra skill dirs. *)

val session_dir : opts -> string
(** Where this session's etc/, run/, job.sh and job.id live. *)

val session_dir_of : state_dir:string -> string option -> string

val home_dir : opts -> string
(** The agent's [$HOME] on the host, shared by every session. *)

val home_dir_of : state_dir:string -> string
(** The same, from the state dir alone. *)

val check_session_name : string -> (string, string) result
(** A [--session] name, lower-cased: 1-24 of [a-z0-9-], no leading or
    trailing ['-']. It suffixes the hostname, instance and job name. *)

val sessions : state_dir:string -> (string option * string) list
(** The sessions that have run (a [job.id]): the unnamed one first, then
    the named ones by name, each with its directory. *)

val binds :
  ?is_file:(string -> bool) -> ?session:string -> ?for_job:bool -> Policy.t -> opts -> bind list
(** Every bind of the cage, in mount order (a read-only carve-out comes
    after the share it narrows). [work.hidden] entries are covered by an
    empty read-only dir, or by [/dev/null] where [is_file] says the host
    path is a file (default: none are). *)

val profile : ?extra_env:(string * string) list -> Policy.t -> string
(** The login profile sourced by every shell in the cage
    ([/etc/corral/profile.sh]): agent-scoped secrets, then
    [policy.env], proxy and CA variables, git and Julia paths. *)

val gitconfig : Policy.t -> string
(** The cage's system gitconfig: identity, [safe.directory], and the
    [allowedGithubOrgs] rewrites — same text as the microVM guest's. *)

val bin_dir : string
(** [/etc/corral/bin], first on the cage's [PATH]. *)

val claude_settings_path : string
(** [/etc/corral/claude-settings.json]: the agent bus's hooks, which the
    [claude] shim loads with [--settings] when [apptainer.panes.enable]. *)

val codex_hooks_merge : string
(** The jq program ([jq -s] over the user's hooks.json and corral's) that
    [init.sh] uses to add the bus hooks to codex's: corral's old entries
    out, the user's kept. *)

val codex_hooks_path : string
(** [/etc/corral/codex-hooks.json]: copied by [init.sh] into codex's
    [CODEX_HOME/hooks.json], unless a hooks.json not of corral's is there. *)

val wrappers : Policy.t -> (string * string) list
(** Shims staged in {!bin_dir}, as (file name, script), named like a bare
    agent command that needs flags to start in the cage at all. codex:
    its own bubblewrap sandbox cannot nest in Apptainer's, so the shim
    turns it off and keeps the approval prompts. *)

val init_script : Policy.t -> string
(** Main process of the instance ([/etc/corral/init.sh]): starts
    the in-cage egress relay, builds each agent's config dir in [$HOME],
    runs [startup.commands], marks the session ready, then sleeps. *)

val job_comment : string
(** [sbatch --comment] of the jobs corral submits itself: ["corral"]. *)

val job_script : ?is_file:(string -> bool) -> ?corral:string -> Policy.t -> opts -> string
(** The Slurm job: [#SBATCH] header from [resources] and [opts], the
    host-side egress proxy, [apptainer instance run], then a wait that
    lasts as long as the instance (and stops it when the job ends). Runs
    unchanged under [srun --overlap] in an existing allocation, where the
    header is ignored.
    [corral]: this program's path, for the Slurm broker the job starts
    when [apptainer.slurm.submit] is on. *)

val job_runner : ?is_file:(string -> bool) -> Policy.t -> opts -> string
(** [$S/slurm/run-job.sh]: runs an agent's Slurm job in the cage's image
    (docs/dev/slurm.md). *)

val job_init : Policy.t -> string
(** [/etc/corral/job-init.sh]: the job's side in the image. *)

val shell_command : ?env:(string * string) list -> instance:string -> unit -> string list
(** argv that opens a login shell in the running instance (run on the
    job's node, e.g. via [srun --overlap --jobid <id> --pty]). *)

(** {2 The image's manifest}

    [mkImage] writes the tool names and R packages it was built from to
    {!manifest_path} in the image. Before a session starts, the launcher
    reads it and compares it with the policy, so a policy that lists a
    tool its image lacks is caught at once instead of inside the cage. *)

val manifest_path : string
(** [/etc/corral-image.json]: outside [/etc/corral], which the
    cage binds over. *)

val image_tools : Policy.t -> string list
(** What the image must provide: [tools] plus each declared agent's
    [package], without duplicates, in that order. This is what [mkImage]
    builds from a policy. *)

val image_gaps : Policy.t -> Yojson.Safe.t -> (string list * string list, string) result
(** [Ok (tools, r_packages)] the policy needs and the manifest lacks
    (both empty when the image is current); [Error] when the JSON is not
    a manifest. *)

(** {2 Shared with the docker backend} *)

val etc : string
(** [/etc/corral] in the cage. *)

val run_dir : string
(** [/run/corral]: the ready marker and the egress socket. *)

val sock : string
(** The egress proxy's socket, under {!run_dir}. *)

val guest_user : Policy.t -> string
val guest_hostname : Policy.t -> string
val airgap : Policy.t -> bool
val has_proxy_secrets : Policy.t -> bool

val proxy_args : Policy.t -> string list
(** [corral-egress-proxy]'s arguments on the host side of the fence: listen on
    {!sock}, the allowlist, the CA and proxy-auth files under {!etc}. *)
