(** Slurm from the cage (docs/dev/slurm.md).

    [sbatch], [squeue], [scancel] and [sacct] in the cage are shims that
    post a request to a file mailbox ([/run/corral/slurm/{req,rep}], bind
    mounts of their own). The broker, started by the cage's job script on
    the host side, checks each request against the policy
    ([apptainer.slurm.submit]): allowed options only, the account and
    partitions forced, a time limit, arrays throttled, and a CPU budget
    over this cage's running and queued jobs. It runs the real command,
    and every job runs inside the cage's image with the cage's binds and
    fence. Queries and cancels see only the jobs this cage submitted. *)

val version : int

(** {1 Paths} *)

val cage_dir : string
val cage_req : string
val cage_rep : string
val host_dir : s:string -> string
val req_dir : s:string -> string
val rep_dir : s:string -> string
val work_dir : s:string -> string
val jobs_dir : s:string -> string
val config_file : s:string -> string
val ledger_file : s:string -> string
val log_file : s:string -> string
val runner_file : s:string -> string
val alive_name : string

val mounts : s:string -> (string * string) list
(** (host dir, cage dir) of the mailbox mounts. *)

val mount_points : s:string -> string list
(** Where those mounts land under [$S/run]. *)

val host_dirs : s:string -> string list
val commands : string list
(** The shims' names. *)

(** {1 Limits} *)

type config = {
  max_cpus : int;  (** Over this cage's running and queued jobs. *)
  array_throttle : int;  (** Array tasks running at once. *)
  account : string option;  (** Forced; None = the user's default. *)
  partitions : string list;  (** Allowed; the first is the default. [] = the cluster's default only. *)
  max_time : int;  (** Seconds; also the default [--time]. *)
  runner : string;  (** The host script that runs a job in the image. *)
}

val config_to_json : config -> Yojson.Safe.t
val config_of_json : Yojson.Safe.t -> (config, string) result

(** {1 Parsing} *)

val parse_time : string -> int option
(** Slurm's [--time] formats, in seconds. *)

val show_time : int -> string

val parse_array : string -> (string * int * int option) option
(** [--array] spec: its ranges without [%N], the task count, [N]. *)

val job_base : string -> string option
(** [123], [123_4], [123_[1-3]], [123.batch] to [123]. *)

val parse_args :
  cmd:string -> string list -> ((string * string option) list * string list * string list, string) result
(** Options (long name, value), operands, and for [sbatch] the script's
    arguments. Options outside the command's allowlist are an error. *)

val directives : string -> string list
(** The words of a script's [#SBATCH] lines. *)

(** {1 sbatch} *)

type entry = { id : string; name : string; at : float }
(** A job this cage submitted (history: sacct, dependencies). *)

val parse_live : jobs_dir:string -> string -> (string * int * string) list
(** [squeue -a -h -u USER -o "%F|%C|%o"] to the cage's live jobs: those
    whose batch script is a [batch.sh] in [jobs_dir]. (base id, CPUs per
    task, job dir). *)

val usage :
  at_once:(string -> int option) -> (string * int * string) list -> ((string * int) list, string) result
(** CPUs each live job holds at most at once. An error when a job's
    tasks-at-once is unknown: never guess low. *)

val total : (string * int) list -> int

type plan = {
  sbatch_args : string list;
  cpus : int;
  at_once : int;
  cost : int;
  job_name : string;
  script : string;
  script_args : string list;
  cage_cwd : string;
  out : string option;
  err : string option;
  input : string option;
  append : bool;
  parsable : bool;
  quiet : bool;
}

val plan :
  config -> known:string list -> cwd:string -> args:string list -> script:string option -> (plan, string) result
(** What to submit, or why not (an sbatch-style message). [known]: the
    cage's job ids, the only ones a dependency may name. *)

val over_budget : config -> used:int -> plan -> string option

val batch_script : runner:string -> jobdir:string -> plan -> string
(** What sbatch gets: the job's cage-side settings, then the runner. *)

(** {1 Mailbox} *)

type request = { cmd : string; cwd : string; args : string list; script : string option }

val decode : string -> (request, string) result
val encode_reply : rc:int -> out:string -> err:string -> string
val id_of_file : string -> string option

(** {1 The broker} *)

val broker : s:string -> unit
(** Serves the mailbox until a signal. Exits at once if another broker
    holds the session's lock. *)

val shim_script : string
(** /etc/corral/bin/{sbatch,squeue,scancel,sacct}. *)

val srun_script : string
(** /etc/corral/bin/srun: in a job from the cage, one task on one node,
    run in place (Snakemake's slurm-jobstep); elsewhere it refuses. *)

val local_shims : config -> (string * string) list
(** srun, sinfo (the allowed partitions, for [sinfo -o %P]) and sacctmgr
    (the forced account): answered in the cage, never reaching Slurm. *)
