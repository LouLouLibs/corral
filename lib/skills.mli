(** Agent skills shipped with corral ([skills/] in the repo). *)

val inside : Render.backend -> string * string
(** The inside skill for a backend: its name and its SKILL.md. *)

val staged_dir : string
(** Where staging puts the cage's skills: /etc/corral/skills/<name>/SKILL.md. *)
