(** Rex panes and the agent bus (docs/dev/panes.md).

    The bus lives in the cage ([/run/corral/bus]) and is driven by the
    [corral-pane] client and its harness hooks. The broker runs on the
    user's rex host and serves pane verbs over a file mailbox
    ([/run/corral/panes/{req,rep}]). The mailbox and the bus are bind
    mounts of their own, so the cage cannot swap them for links; the
    broker types only into panes it opened, checked by a nonce. *)

val version : int
(** Protocol version of requests, replies, the registry and messages
    ([v]). *)

(** {1 Paths} *)

val cage_dir : string
val cage_req : string
val cage_rep : string
val cage_bus : string
val mbox : s:string -> string
val req_dir : s:string -> string
val rep_dir : s:string -> string
val work_dir : s:string -> string
val bus_dir : s:string -> string
val host_dir : s:string -> string
val state_file : s:string -> string
val lock_file : s:string -> string
val log_file : s:string -> string

val alive_name : string
(** The broker's heartbeat, in [rep/]. *)

val mounts : s:string -> (string * string) list
(** (host dir, cage dir) of the mailbox and bus mounts. *)

val mount_points : s:string -> string list
(** Where those mounts land under [$S/run]: they must exist before the
    instance starts. *)

val host_dirs : s:string -> string list
(** Every host dir the broker and the mounts need. *)

val client_name : string

val edit_name : string
(** [corral-edit], the cage's [$VISUAL] when panes are on. *)

val edit_script : string

(** {1 Requests} *)

val is_name : ?max:int -> string -> bool
(** An id or label: starts with a letter or digit (never reads as a
    flag), then letters, digits, [- _ . :]. *)

val is_id : string -> bool
(** A request or message id: [digits-digits]. *)

val id_of_file : string -> string option
(** ["<id>.json"] to its id; None for any other name. *)

type place = Right | Below | Tab | Float of (float * float * float * float)
(** [Float (x, y, w, h)]: a floating layer over the anchor's window,
    as fractions of it. *)

val default_bounds : float * float * float * float
val edit_bounds : float * float * float * float
val bounds_ok : float * float * float * float -> bool

type request =
  | Open of { label : string option; place : place; from : string option; command : string option }
  | List
  | Send of { target : string; text : string; submit : bool }
  | Key of { target : string; keys : string list }
  | Read of { target : string; lines : int option }
  | Close of { target : string }
  | Edit of { from : string option; bounds : float * float * float * float; text : string; name : string }
      (** [text] in a file of the broker's (named [name]), opened in the
          host's editor in a focused float over [from]; [Check] returns
          the file's text once the editor has quit, and the focus goes
          back to [from]. *)
  | Check of { target : string }
      (** Whether a pane opened here is still open; for a closed [Edit]
          pane, also its text. *)

type envelope = { id : string; deadline : float option; request : request }

type code = Bad_request | Not_found | Ambiguous | Limit | Not_ours | Rex | Expired | Duplicate

val code_name : code -> string

val request_of_json : Yojson.Safe.t -> (envelope, string) result
(** Validates everything, [v] and [id] included. *)

val reply_ok : id:string -> (string * Yojson.Safe.t) list -> string
val reply_err : id:string -> code -> string -> string

(** {1 What the broker runs} *)

val nonce_env : string

val pane_script :
  jobid:string -> instance:string -> nonce:string -> label:string option -> command:string option -> string

val open_args :
  jobid:string ->
  instance:string ->
  nonce:string ->
  anchor:string option ->
  session:string ->
  label:string option ->
  place:place ->
  command:string option ->
  string list

val float_args :
  jobid:string ->
  instance:string ->
  nonce:string ->
  session:string ->
  window:string option ->
  label:string option ->
  bounds:float * float * float * float ->
  command:string option ->
  string list
(** [rex api call session.new_layer ARGS], running the same program as a
    split. *)

val editor_env_names : string list
(** Variables the host's editor gets from the broker's environment (rex
    starts panes with its own, bare one). *)

val editor_cmd_env : string

val editor_args :
  session:string ->
  window:string option ->
  bounds:float * float * float * float ->
  env:(string * string) list ->
  editor:string ->
  file:string ->
  string list
(** [rex api call session.new_layer ARGS] for [edit]: [editor] (through
    the environment, word-split by sh) on [file], focused, on the host. *)

val send_args : block:string -> text:string -> string list
val key_args : block:string -> keys:string list -> string list

val is_cage_argv : jobid:string -> instance:string -> string list -> bool
(** Any shell in this cage reached through srun: the user's own
    [corral apptainer shell] panes too. Enough to split next to, never to
    type into. *)

val is_pane_argv : jobid:string -> instance:string -> nonce:string -> string list -> bool
(** A pane's foreground argv is the broker's srun for this pane: right
    job, right instance, its nonce. *)

(** {1 The doorbell} *)

val doorbell_line : string
(** Fixed: names no sender, and does nothing if bash reads it. *)

val pane_state : Yojson.Safe.t -> [ `Blocked | `Working | `Idle | `Unknown ]
(** From rex's program_status. Only [`Idle] rings. *)

(** {1 Files the cage wrote} *)

val is_real_dir : string -> bool

val read_untrusted : ?max_age:float -> max:int -> string -> (string, string) result
(** A regular file of ours (no link), at most [max] bytes, younger than
    [max_age] seconds. *)

val publish : work:string -> dir:string -> name:string -> string -> unit
(** Write to a fresh O_EXCL file in [work], then rename it to
    [dir]/[name]. *)

val agents_in_pane : bus:string -> pane:string -> string list
val unread : bus:string -> agent:string -> int * string option

(** {1 Job liveness} *)

val job_state : code:int -> out:string -> [ `Alive | `Ended | `Unknown ]
(** What [squeue -h -j J -o %T] (exit code, stdout+stderr) says. *)

(** {1 The broker} *)

type config = {
  s : string;
  jobid : string;
  instance : string;
  home_pane : string;
  max_panes : int;
  editor : string;  (** for [edit]; "" = $EDITOR where the broker runs, else vi *)
  editor_env : string list;  (** more variables the editor gets *)
}

val broker : config -> unit
(** Runs until the job ends, the session gets another job, or a signal.
    Exits if another live broker holds the session's lock ({!Broker_lock}). *)

(** {1 Client and hooks} *)

val client_script : string
(** /etc/corral/bin/corral-pane. *)

val claude_settings_path : string
val claude_settings : string
val codex_hooks : string
