(** After a session's Slurm job ends under an open shell: why it ended,
    and what to type to carry on (restart command, the cage shells'
    directories, agent sessions to resume). *)

val is_live_state : string -> bool
(** [true] for squeue states in which the job still holds its cage
    (PENDING, RUNNING, ...). COMPLETING is not live. *)

type ended = { state : string; elapsed : string; limit : string }

val parse_sacct : string -> ended option
(** The first line of [sacct -X -n -P -o State,Elapsed,Timelimit]. *)

val describe : ended -> string
(** e.g. ["TIMEOUT (time limit 08:00:00)"], ["CANCELLED by alice (after 01:02:03)"]. *)

val shells_dir : home:string -> session:string option -> string
(** Where each interactive cage shell keeps its last [$PWD], one file per shell. *)

val shell_dirs : home:string -> session:string option -> string list
(** Distinct directories of the cage's shells, most recent first. *)

val bash_profile_hook : string
(** Shell code appended to the cage's [~/.bash_profile]: records [$PWD] at each prompt. *)

val init_clear : string
(** Shell code for init.sh: forget the previous job's shells. *)

type agent_session = { program : string; id : string; cwd : string option; last : float }

val first_cwd : string -> string option
(** The first ["cwd":"..."] in the head of a JSONL transcript. *)

val agent_sessions :
  ?max:int -> home:string -> since:float -> (string * string) list -> agent_session list
(** [(preset, config_dir)] for each agent; sessions written to since
    [since], newest first, at most [max] (default 3) per agent. Knows
    the claude and codex layouts. *)

val resume_command : agent_session -> string

type item = Head of string | Text of string

val note : restart:string list -> dirs:string list -> sessions:agent_session list -> item list
(** What to print: a section each for the restart command, the
    directories the shells were in and the agents to resume. *)

val cols : string -> int
(** Columns a string takes in a terminal (UTF-8 code points). *)

val box :
  ?width:int -> ?border:(string -> string) -> ?head:(string -> string) -> title:string -> item list -> string list
(** [items] drawn in a rounded box with [title] in its top edge.
    When the box is wider than [width] its right side stays open,
    so no line is cut. [border] and [head] paint the frame and the
    headings (the title too); widths are measured before painting. *)
