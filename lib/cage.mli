(** Container sessions (Apptainer under Slurm, Docker / Podman) as
    [corral ls] sees them, without their policy.

    A launch leaves [session.json] in its session dir (backend, project,
    session name, instance or container name, the runtime command for
    Docker) and registers the dir under
    [<xdg_state_home>/microvm/cages/], so a [stateDir] outside the
    default place is found too. Apptainer sessions from before the
    record (corral 0.8 and older) are read from their [job.sh]. *)

type backend = Apptainer | Docker

type t = {
  backend : backend;
  dir : string;  (** the session dir *)
  project : string;  (** host project path *)
  session : string option;  (** [--session NAME]; [None] = unnamed *)
  instance : string;  (** Apptainer instance / Docker cage container *)
  runtime : string list;  (** Docker: runtime and its global flags *)
  job_id : string option;  (** Apptainer: the Slurm job ([job.id]) *)
  node : string option;  (** Apptainer: where it runs ([job.node]) *)
}

type status = {
  state : string;  (** Slurm state, [ENDED], or [RUNNING]/[STOPPED] *)
  time_left : string;
  elapsed : string;
  cpus : string;
  mem : string;
}

val backend_name : backend -> string

val register : xdg_state_home:string -> t -> unit
(** Write [session.json] and the registry entry; registry errors are
    ignored (the default place is scanned anyway). *)

val read : dir:string -> session:string option -> t option
val of_job_script : dir:string -> session:string option -> string -> t option

val discover : xdg_state_home:string -> t list
(** Every session dir under [<xdg_state_home>/microvm/*/{apptainer,docker}]
    and in the registry, each once. *)

val parse_squeue : string -> (string * status) list
(** [squeue -o "%i|%T|%L|%M|%C|%m"] output, by job id. *)

val statuses : t list -> (t * status) list
(** One [squeue] for all Slurm jobs; a job it no longer lists is
    [ENDED]. Docker cages are inspected one by one. *)

val live : status -> bool

val shell_argv : tty:bool -> t -> string list
val stop_argv : t -> string list option
(** [scancel JOB], or removing the cage and its proxy. *)

val log_file : t -> string option
