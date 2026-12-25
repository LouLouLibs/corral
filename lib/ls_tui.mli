(** [corral ls] on a terminal: a live table of every session (microVM,
    Apptainer, Docker), refreshed every 5 s, in the manner of
    slurm-monitor. Keys: [enter] a shell in the selected session (the
    table comes back when it exits), [d] a shell on this host in the
    session's project dir (what the cage mounts at [/work]), [b] its
    Slurm jobs and budget (see {!slurm_view}), [x] stop it
    after a [y], [l] its
    Slurm log, [a] show ended sessions too, [r] refresh, [j]/[k] or the
    arrows to move, [q] quit. *)

type target = Vm of string | Cage_session of Cage.t

type row = {
  target : target;
  backend : string;
  project : string;
  session : string;
  state : string;
  where_ : string;  (** Slurm job[@node], or the container *)
  left : string;
  elapsed : string;
  cpus : string;
  mem : string;
  live : bool;
  dir : string option;  (** the host project dir, mounted at [/work] *)
}

val rows_of : vms:Ls.vm_row list -> cages:(Cage.t * Cage.status) list -> row list
(** Live rows first. *)

(** The Slurm view (key [b] on an Apptainer session with
    [apptainer.slurm.submit] on): the jobs its project's cages submitted,
    the budget they use, the limits, the last refusals. Keys: [a] approve
    a job held for approval (asks first), [n] cancel the selected job, [p] pause or
    resume the session's submissions, [X] cancel all its jobs, [q] back. *)
type slurm_confirm = Approve of { id : string; name : string; why : string } | Deny of string | Cancel_all

type slurm_view = {
  sv_row : row;
  sv_dir : string;  (** the session dir *)
  sv_status : Slurm_broker.status;
  sv_cursor : int;  (** -1: nothing selected *)
  sv_confirm : slurm_confirm option;
}

val cursor_after : before:Slurm_broker.job_row list -> after:Slurm_broker.job_row list -> int -> int
(** Where the cursor goes on a refresh: with its job; -1 when it is gone. *)

val budget_lines : Slurm_broker.status -> string list

val slurm_lines : width:int -> Slurm_broker.status -> string list
(** The Slurm view as plain lines ([corral apptainer slurm status]). *)

type mode = List | Confirm of row | Slurm of slurm_view

type view = {
  rows : row list;
  cursor : int;
  show_all : bool;
  mode : mode;
  message : string;
  updated : string;
  next_in : int;  (** seconds to the next refresh *)
}

val render : width:int -> height:int -> view -> string

type key = Up | Down | Enter | Char of char | Other

val parse_keys : string -> key list

val stop_command : row -> string list option

val run : self:string -> load:(unit -> row list) -> unit
(** The interactive loop; [self] is this binary, for [attach] and
    [down] of a microVM. *)

val print_plain : all:bool -> row list -> unit
(** A plain table of [rows] (live ones only unless [all]). *)
