(** Rex panes and the agent bus (docs/dev/panes.md).

    The bus lives in the cage ([/run/corral/bus]) and is driven by the
    [corral-pane] client and its harness hooks. The broker runs on the
    user's rex host and serves pane verbs over a file mailbox
    ([/run/corral/panes]); it types only into panes it opened. *)

val version : int
(** Protocol version of pane requests ([v]). *)

(** {1 Paths} *)

val cage_dir : string
val cage_bus : string
val run_dir : s:string -> string
val req_dir : s:string -> string
val rep_dir : s:string -> string
val alive_file : s:string -> string
val bus_dir : s:string -> string
val host_dir : s:string -> string
val state_file : s:string -> string
val lock_file : s:string -> string
val log_file : s:string -> string
val client_name : string

(** {1 Requests} *)

val is_name : ?max:int -> string -> bool
(** An id or label: starts with a letter or digit (never reads as a
    flag), then letters, digits, [- _ . :]. *)

type place = Right | Below | Tab

type request =
  | Open of { label : string option; place : place; from : string option; command : string option }
  | List
  | Send of { target : string; text : string; submit : bool }
  | Key of { target : string; keys : string list }
  | Read of { target : string; lines : int option }
  | Close of { target : string }

val request_of_json : Yojson.Safe.t -> (string * request, string) result
(** [(id, request)], checked: protocol version, names, key names, sizes. *)

(** {1 What the broker runs} *)

val pane_script : jobid:string -> instance:string -> label:string option -> command:string option -> string
val open_args :
  jobid:string -> instance:string -> anchor:string option -> session:string -> label:string option ->
  place:place -> command:string option -> string list
val send_args : block:string -> text:string -> string list
val key_args : block:string -> keys:string list -> string list
val is_srun_into : jobid:string -> string list -> bool

(** {1 Doorbell} *)

val sanitize : ?max:int -> string -> string
val doorbell_line : count:int -> senders:string list -> string
val pane_state : Yojson.Safe.t -> [ `Blocked | `Working | `Idle | `Unknown ]

(** {1 Files from the cage} *)

val read_untrusted : ?max_age:float -> max:int -> string -> (string, string) result
(** A regular file of this user, opened without following links, at most
    [max] bytes, at most [max_age] seconds old. *)

(** {1 The broker} *)

type config = {
  s : string;  (** the session dir *)
  jobid : string;
  instance : string;
  home_pane : string;  (** the user's pane that started it: an anchor, never a target *)
  max_panes : int;
}

val take_lock : s:string -> Unix.file_descr option
val broker : config -> unit

(** {1 In the cage} *)

val client_script : string
val claude_settings_path : string
val claude_settings : string
val codex_hooks : string
