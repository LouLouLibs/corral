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

(** The guardrails beyond the CPU budget ([None] = no limit; memory in
    MB). The [max_*] are hard: the job is refused. The [ask_*] are soft:
    the job is submitted held, and runs once the human approves it on
    the host ([approve]). Counts and sums are over every session of the
    project. *)
type guard = {
  max_jobs : int option;  (** Live jobs: running, queued or held. *)
  max_array_tasks : int option;  (** Tasks in one array. *)
  max_submits_per_hour : int option;
  max_mem_mb : int option;  (** Memory held at once by the live jobs. *)
  max_mem_job_mb : int option;  (** One job's (one array task's) memory. *)
  default_mem : string option;  (** [--mem] for a job that asks for none. *)
  max_cpu_hours : float option;  (** Charged within [cpu_hours_window]. *)
  cpu_hours_window : int;  (** Seconds. *)
  ask_cpus : int option;
  ask_tasks : int option;
  ask_cpu_hours : float option;
  ask_mem_mb : int option;
}

val no_guard : guard

type config = {
  max_cpus : int;  (** Over the project's running and queued jobs. *)
  array_throttle : int;  (** Array tasks running at once. *)
  account : string option;  (** Forced; None = the user's default. *)
  partitions : string list;  (** Allowed; the first is the default. [] = the cluster's default only. *)
  max_time : int;  (** Seconds; also the default [--time]. *)
  runner : string;  (** The host script that runs a job in the image. *)
  guard : guard;
}

val config_to_json : config -> Yojson.Safe.t
val config_of_json : Yojson.Safe.t -> (config, string) result

(** {1 Parsing} *)

val parse_time : string -> int option
(** Slurm's [--time] formats, in seconds. *)

val show_time : int -> string

val mem_mb : string -> int option
(** A Slurm size ([4G], [4000], [512M]) in MB, rounded up. *)

val show_mem : int -> string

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

type entry = { id : string; name : string; at : float; cpuh : float }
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
  tasks : int;  (** Array tasks in all; 1 for a plain job. *)
  mem_mb : int option;  (** Per job (array task); None = the cluster's default. *)
  time : int;  (** Seconds. *)
  cpu_hours : float;  (** Worst case: every task runs its whole [--time]. *)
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

val child_comment : parent:string option -> string option -> string
(** [sbatch --comment] of a job from the cage: [corral:PARENT], the cage's
    own job id, then the comment it was given. *)

val plan :
  ?parent:string -> config -> known:string list -> cwd:string -> args:string list -> script:string option -> (plan, string) result
(** What to submit, or why not (an sbatch-style message). [known]: the
    cage's job ids, the only ones a dependency may name. [parent]: the
    cage's own job id, for {!child_comment}. *)

val over_budget : config -> used:int -> plan -> string option

(** {1 Guardrails} *)

val project_sessions : s:string -> string list
(** Every session dir of the project [s] belongs to, [s] included. *)

type held = { h_jobs : int; h_mem_mb : int; h_submits_hour : int; h_cpu_hours : float }
(** What the project's sessions hold and spent. *)

val guard_refusal : config -> paused:bool -> held -> plan -> string option
(** A hard limit the job breaks, as the message for the agent. *)

val ask_reasons : config -> plan -> string list
(** Each soft limit the job crosses; [[]] = it runs without asking. *)

val parse_cputime : string -> (string * int) list
(** [sacct -X -n -P -o JobID,CPUTimeRAW] to CPU-seconds per job base. *)

val cpu_hours_charged :
  sacct:(string list -> (string * int) list) ->
  now:float -> window:int -> live_bases:string list -> entry list -> float
(** Every live job's reserve, whenever it was submitted; within the
    window, a finished one's use ([sacct]), else its reserve. *)

val with_cpus : plan -> mine:int -> plan
(** The plan with the CPUs Slurm gives the job at once, when more than asked. *)

val held_now :
  ?before:int -> s:string -> sacct:(string list -> (string * int) list) -> window:int ->
  project_live:(string * int * string) list -> unit -> held
(** What the project holds and spent. [before]: count only jobs with a
    lower id. *)

(** {1 On the host} *)

type job_row = {
  j_id : string;
  j_session : string;  (** ["-"] for the unnamed session *)
  j_name : string;
  j_state : string;
  j_reason : string;
  j_cpus : int;
  j_mem_mb : int;
  j_running : int;
  j_elapsed : string;
  j_pending_approval : string option;  (** Why it waits for the human. *)
}

type status = {
  st_config : config option;
  st_paused : bool;
  st_jobs : job_row list;
  st_used_cpus : int;
  st_held : held;
  st_broker : Broker_lock.state;
  st_refusals : string list;
}

val parse_status_lines : sessions:string list -> string -> job_row list
(** [squeue -a -h -u USER -o "%F|%C|%T|%r|%M|%o"] to the project's jobs. *)

val status : s:string -> status
(** The project's jobs and budget, this session's limits and pause. *)

val approve : s:string -> string -> (unit, string) result
(** Release a job held for approval. *)

val deny : s:string -> string -> (unit, string) result
(** Cancel a job (held for approval, or any of the project's). *)

val set_paused : s:string -> bool -> unit
(** While paused, the session's sbatch is refused. *)

val cancel_all : s:string -> (string list, string) result
(** scancel every live job of this session; the ids. *)

val batch_script : runner:string -> jobdir:string -> plan -> string
(** What sbatch gets: the job's cage-side settings, then the runner. *)

(** {1 Mailbox} *)

type request = { cmd : string; cwd : string; args : string list; script : string option }

val decode : string -> (request, string) result
val encode_reply : rc:int -> out:string -> err:string -> string
val id_of_file : string -> string option

(** {1 The broker} *)

val broker : s:string -> unit
(** Serves the mailbox until a signal. While another live
    broker holds the session's lock it stands by ({!Broker_lock}). *)

val shim_script : string
(** /etc/corral/bin/{sbatch,squeue,scancel,sacct}. *)

val srun_script : string
(** /etc/corral/bin/srun: in a job from the cage, one task on one node,
    run in place (Snakemake's slurm-jobstep); elsewhere it refuses. *)

val local_shims : config -> (string * string) list
(** srun, sinfo (the allowed partitions, for [sinfo -o %P]) and sacctmgr
    (the forced account): answered in the cage, never reaching Slurm. *)
