(* After a session's Slurm job ends under an open shell (scancel, time
   limit, preemption, node failure): why it ended, and what to type to
   carry on — the restart command, the directories the cage shells were
   in, and the agent sessions to resume. All read on the host, from
   Slurm and from the cage's $HOME, which outlives the job. *)

(* --- why the job ended ------------------------------------------------ *)

(* Slurm states in which the job still holds (or will hold) its cage.
   COMPLETING is not one: the cage is going away. *)
let live_states =
  [ "PENDING"; "RUNNING"; "CONFIGURING"; "SUSPENDED"; "REQUEUED"; "REQUEUE_HOLD";
    "REQUEUE_FED"; "RESIZING"; "SIGNALING"; "STAGE_OUT"; "RESV_DEL_HOLD" ]

let is_live_state st = List.mem (String.uppercase_ascii (String.trim st)) live_states

type ended = {
  state : string;  (** sacct's State, e.g. [TIMEOUT], [CANCELLED by 72727] *)
  elapsed : string;
  limit : string;
}

(* One line of `sacct -X -n -P -o State,Elapsed,Timelimit`. *)
let parse_sacct out =
  match List.filter (fun l -> String.trim l <> "") (String.split_on_char '\n' out) with
  | l :: _ -> (
      match String.split_on_char '|' (String.trim l) with
      | state :: elapsed :: limit :: _ when state <> "" -> Some { state; elapsed; limit }
      | [ state ] when state <> "" -> Some { state; elapsed = ""; limit = "" }
      | _ -> None)
  | [] -> None

(* A cancel by uid: name the user when the uid is known here. *)
let state_words st =
  match String.split_on_char ' ' st with
  | [ "CANCELLED"; "by"; uid ] -> (
      match int_of_string_opt uid with
      | Some n -> (
          match Unix.getpwuid n with
          | pw -> "CANCELLED by " ^ pw.Unix.pw_name
          | exception Not_found -> st)
      | None -> st)
  | _ -> st

let describe e =
  let st = state_words e.state in
  let first = List.hd (String.split_on_char ' ' e.state) in
  let extra =
    match first with
    | "TIMEOUT" when e.limit <> "" -> Printf.sprintf " (time limit %s)" e.limit
    | _ when e.elapsed <> "" -> Printf.sprintf " (after %s)" e.elapsed
    | _ -> ""
  in
  st ^ extra

(* --- where the shells were ------------------------------------------- *)

(* Each interactive cage shell writes its $PWD at every prompt to
   <home>/.corral/shells[-SESSION]/<pid> (see [bash_profile_hook]);
   init.sh empties the directory when a job starts, so what is there
   belongs to this job. *)
let shells_dir ~home ~session =
  Printf.sprintf "%s/.corral/shells%s" home
    (match session with Some n -> "-" ^ n | None -> "")

let mtime f = try (Unix.stat f).Unix.st_mtime with Unix.Unix_error _ -> 0.

(* The cage writes all of this, and the host prints it: only real
   directories and files, small reads, and names safe on a terminal. *)
let is_dir d = match Unix.lstat d with st -> st.Unix.st_kind = Unix.S_DIR | exception Unix.Unix_error _ -> false
let entries ~max d =
  if not (is_dir d) then []
  else (try Array.to_list (Sys.readdir d) with Sys_error _ -> []) |> List.filteri (fun i _ -> i < max)

let plain_dir p = if p <> "" && p.[0] = '/' && String.length p <= 4096 && Util.is_plain p then Some p else None

let read_first_line f =
  match Util.read_untrusted ~max:8192 f with
  | Error _ -> None
  | Ok t -> Some (String.trim (List.hd (String.split_on_char '\n' t)))

(* Distinct directories, most recently prompted first. *)
let shell_dirs ~home ~session =
  let d = shells_dir ~home ~session in
  let entries = if is_dir (home ^ "/.corral") then entries ~max:200 d else [] in
  let found =
    List.filter_map
      (fun e ->
        let f = Filename.concat d e in
        Option.map (fun p -> (mtime f, p)) (Option.bind (read_first_line f) plain_dir))
      entries
  in
  let sorted = List.sort (fun (a, _) (b, _) -> compare b a) found in
  List.fold_left (fun acc (_, p) -> if List.mem p acc then acc else acc @ [ p ]) [] sorted

(* Appended to the cage's ~/.bash_profile after ~/.bashrc, so a
   PROMPT_COMMAND the user's bashrc sets is kept, not replaced. *)
let bash_profile_hook =
  {|# corral: remember this shell's directory, so that after the job ends
# corral can say where you were.
case $- in *i*)
  __corral_pwdf="$HOME/.corral/shells${CORRAL_SESSION:+-$CORRAL_SESSION}/$$"
  mkdir -p "${__corral_pwdf%/*}" 2>/dev/null
  __corral_pwd() { [ "$PWD" = "${__corral_last:-}" ] || { printf '%s\n' "$PWD" > "$__corral_pwdf" 2>/dev/null && __corral_last=$PWD; }; }
  case ";${PROMPT_COMMAND:-};" in
    *";__corral_pwd;"*) ;;
    *) PROMPT_COMMAND="__corral_pwd${PROMPT_COMMAND:+;$PROMPT_COMMAND}" ;;
  esac
;; esac
|}

(* Run by init.sh at session start: the last job's shells are gone. *)
let init_clear = {|rm -rf "$HOME/.corral/shells${CORRAL_SESSION:+-$CORRAL_SESSION}"
|}

(* --- agent sessions ---------------------------------------------------- *)

type agent_session = {
  program : string;  (** claude / codex *)
  id : string;
  cwd : string option;  (** the directory to resume it from *)
  last : float;  (** mtime of its transcript *)
}

(* The first "cwd":"..." in the head of a JSONL transcript: the
   directory the agent started in, which is the one its resume looks
   sessions up by (Claude keys its projects/ folder on it). *)
let first_cwd f =
  match Util.read_untrusted ~head:true ~max:(256 * 1024) f with
  | Error _ -> None
  | Ok head ->
      let key = "\"cwd\":\"" in
      let kl = String.length key and hl = String.length head in
      let rec find i =
        if i + kl > hl then None
        else if String.sub head i kl = key then Some (i + kl)
        else find (i + 1)
      in
      Option.bind (find 0) (fun start ->
          let b = Buffer.create 64 in
          let rec go i =
            if i >= hl then None
            else
              match head.[i] with
              | '"' -> plain_dir (Buffer.contents b)
              | '\\' when i + 1 < hl ->
                  (match head.[i + 1] with
                   | 'n' -> Buffer.add_char b '\n'
                   | 't' -> Buffer.add_char b '\t'
                   | c -> Buffer.add_char b c);
                  go (i + 2)
              | c -> Buffer.add_char b c; go (i + 1)
          in
          go start)

let rec files_under ~depth dir =
  if depth < 0 then []
  else
    match entries ~max:5000 dir with
    | es ->
        List.concat_map
          (fun e ->
            let f = Filename.concat dir e in
            match (Unix.lstat f).Unix.st_kind with
            | Unix.S_DIR -> files_under ~depth:(depth - 1) f
            | Unix.S_REG -> [ f ]
            | _ -> []
            | exception Unix.Unix_error _ -> [])
          es

let is_uuidish s =
  String.length s >= 32
  && String.for_all (fun c -> (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || c = '-') s

(* Claude: <config>/projects/<dir>/<uuid>.jsonl, the uuid is the session. *)
let claude_sessions config =
  List.filter_map
    (fun f ->
      let b = Filename.basename f in
      if Filename.check_suffix b ".jsonl" then
        let id = Filename.chop_suffix b ".jsonl" in
        if is_uuidish id then Some { program = "claude"; id; cwd = first_cwd f; last = mtime f }
        else None
      else None)
    (files_under ~depth:1 (Filename.concat config "projects"))

(* Codex: <home>/sessions/YYYY/MM/DD/rollout-<time>-<uuid>.jsonl. *)
let codex_sessions config =
  List.filter_map
    (fun f ->
      let b = Filename.basename f in
      let n = String.length b in
      if n > 42 && String.starts_with ~prefix:"rollout-" b && Filename.check_suffix b ".jsonl" then
        let id = String.sub b (n - 6 - 36) 36 in
        if is_uuidish id then Some { program = "codex"; id; cwd = first_cwd f; last = mtime f }
        else None
      else None)
    (files_under ~depth:3 (Filename.concat config "sessions"))

(* Sessions written to since [since] (the job's start), newest first, at
   most [max] per program. *)
let agent_sessions ?(max = 3) ~home ~since (agents : (string * string) list) =
  List.concat_map
    (fun (preset, config_dir) ->
      let config = Filename.concat home config_dir in
      let all =
        match preset with
        | "claude" -> claude_sessions config
        | "codex" -> codex_sessions config
        | _ -> []
      in
      let recent = List.filter (fun s -> s.last >= since) all in
      let sorted = List.sort (fun a b -> compare b.last a.last) recent in
      List.filteri (fun i _ -> i < max) sorted)
    agents

let resume_command s =
  match s.program with
  | "claude" -> "claude --resume " ^ s.id
  | "codex" -> "codex resume " ^ s.id
  | p -> p

let shq w =
  if w <> ""
     && String.for_all
          (fun c ->
            (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
            || String.contains "/._-+=:,@%" c)
          w
  then w
  else Filename.quote w

let clock t =
  let tm = Unix.localtime t in
  Printf.sprintf "%02d:%02d" tm.Unix.tm_hour tm.Unix.tm_min

(* The note: sections, each a heading and its lines. *)
type item = Head of string | Text of string

let note ~restart ~dirs ~sessions =
  (Head "restart" :: List.map (fun l -> Text l) restart)
  @ (match dirs with [] -> [] | _ -> Head "you were in" :: List.map (fun d -> Text d) dirs)
  @ (match sessions with
     | [] -> []
     | _ ->
         Head "then, in the cage, resume"
         :: List.map
              (fun s ->
                let cd = match s.cwd with Some d -> "cd " ^ shq d ^ " && " | None -> "" in
                Text (Printf.sprintf "%s%s   # last active %s" cd (resume_command s) (clock s.last)))
              sessions)

(* Columns a string takes: UTF-8 code points. *)
let cols s =
  let n = ref 0 in
  String.iter (fun c -> if Char.code c land 0xC0 <> 0x80 then incr n) s;
  !n

let rep n s = String.concat "" (List.init (max 0 n) (fun _ -> s))

let box ?width ?(border = Fun.id) ?(head = Fun.id) ~title items =
  (* A blank line between sections, and around the inside. *)
  let body =
    List.concat
      (List.mapi
         (fun i it ->
           match it with
           | Head h -> (if i > 0 then [ ("", "") ] else []) @ [ ("  ", h) ]
           | Text t -> [ ("    ", t) ])
         items)
  in
  let body = (("", "") :: body) @ [ ("", "") ] in
  let paint (ind, t) =
    if ind = "  " then ind ^ head t else ind ^ t
  in
  let inner =
    List.fold_left (fun a (ind, t) -> max a (cols ind + cols t + 2)) (cols title + 5) body
  in
  let top w = border "╭─ " ^ head title ^ border (" " ^ rep (w - cols title - 3) "─") in
  match width with
  | Some w when inner + 2 > w ->
      (* Too wide to close: an open right side, so long commands are
         never cut or wrapped. *)
      let w = max (cols title + 6) (w - 1) in
      (top (w - 1) :: List.map (fun l -> border "│" ^ paint l) body)
      @ [ border ("╰" ^ rep (w - 1) "─") ]
  | _ ->
      ((top inner ^ border "╮")
       :: List.map
            (fun ((ind, t) as l) -> border "│" ^ paint l ^ String.make (inner - cols ind - cols t) ' ' ^ border "│")
            body)
      @ [ border ("╰" ^ rep inner "─" ^ "╯") ]
