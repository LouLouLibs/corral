(* Rex panes and the agent bus. Design: docs/dev/panes.md.

   Two layers:
   - the bus, in the cage at /run/corral/bus: messages between agents,
     delivered into each agent's context by its harness's hooks (all in
     [client_script]);
   - panes: a broker on the user's rex host serves a few pane verbs over
     a file mailbox (/run/corral/panes/{req,rep}), and rings a doorbell in
     idle panes whose agent has mail.

   Trust boundary. The cage runs as the user and can rewrite anything it
   can see. So the mailbox and the bus are separate bind mounts whose host
   parents ($S/mbox, $S/bus) the cage cannot reach: it cannot swap a
   mount point for a link. Inside them it controls every entry, so the
   broker only ever renames, unlinks and reads leaf names it has checked,
   and writes only through files it created itself in $S/mbox/work.

   The broker types only into panes it opened: each pane's host-side srun
   carries a nonce, checked before every keystroke. *)

let version = 1

(* --- paths --------------------------------------------------------------- *)

(* In the cage. *)
let cage_dir = Apptainer.run_dir ^ "/panes"
let cage_req = cage_dir ^ "/req"
let cage_rep = cage_dir ^ "/rep"
let cage_bus = Apptainer.run_dir ^ "/bus"

(* On the host, under the session dir [s]. *)
let mbox ~s = s ^ "/mbox"
let req_dir ~s = mbox ~s ^ "/req"  (* bound at cage_req *)
let rep_dir ~s = mbox ~s ^ "/rep"  (* bound at cage_rep *)
let work_dir ~s = mbox ~s ^ "/work"  (* host only *)
let bus_dir ~s = s ^ "/bus"  (* bound at cage_bus *)
let host_dir ~s = s ^ "/panes"  (* host only *)
let state_file ~s = host_dir ~s ^ "/state.json"
let lock_file ~s = host_dir ~s ^ "/broker.lock"
let log_file ~s = host_dir ~s ^ "/broker.log"
let alive_name = ".alive"

(* The mounts, for Apptainer.binds: host dir, cage dir. Their mount points
   ($S/run/panes/{req,rep}, $S/run/bus) must exist before the instance
   starts. *)
let mounts ~s = [ (req_dir ~s, cage_req); (rep_dir ~s, cage_rep); (bus_dir ~s, cage_bus) ]
let mount_points ~s = [ s ^ "/run/panes/req"; s ^ "/run/panes/rep"; s ^ "/run/bus" ]
let host_dirs ~s = [ req_dir ~s; rep_dir ~s; work_dir ~s; bus_dir ~s; host_dir ~s ]

let client_name = "corral-pane"

(* --- validation ------------------------------------------------------------ *)

let is_alnum c = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
let is_digit c = c >= '0' && c <= '9'

(* An id or label: starts with a letter or digit, so it can never read as
   a flag. *)
let is_name ?(max = 80) s =
  String.length s > 0 && String.length s <= max && is_alnum s.[0]
  && String.for_all (fun c -> is_alnum c || c = '-' || c = '_' || c = '.' || c = ':') s

let is_key s =
  String.length s > 0 && String.length s <= 24 && is_alnum s.[0]
  && String.for_all (fun c -> is_alnum c || c = '+' || c = '-' || c = '_' || c = '[' || c = ']') s

(* A request or message id, as the client makes them: digits-digits. *)
let is_id s =
  let n = String.length s in
  n >= 3 && n <= 48
  &&
  match String.index_opt s '-' with
  | Some i when i > 0 && i < n - 1 ->
      String.for_all is_digit (String.sub s 0 i) && String.for_all is_digit (String.sub s (i + 1) (n - i - 1))
  | _ -> false

(* "<id>.json" -> id *)
let id_of_file name =
  match Filename.chop_suffix_opt ~suffix:".json" name with Some id when is_id id -> Some id | _ -> None

let max_request = 80 * 1024
let max_text = 64 * 1024
let max_command = 4096
let max_age = 60.

(* --- requests ---------------------------------------------------------------- *)

(* Float: a floating layer over the anchor's window, at [x, y, w, h]
   (fractions of the window). *)
type place = Right | Below | Tab | Float of (float * float * float * float)

let default_bounds = (0.1, 0.1, 0.8, 0.8)
let edit_bounds = (0.17, 0.08, 0.66, 0.84)

let bounds_ok (x, y, w, h) =
  let e = 1e-9 in
  x >= 0. && y >= 0. && w > 0. && h > 0. && x +. w <= 1. +. e && y +. h <= 1. +. e

type request =
  | Open of { label : string option; place : place; from : string option; command : string option }
  | List
  | Send of { target : string; text : string; submit : bool }
  | Key of { target : string; keys : string list }
  | Read of { target : string; lines : int option }
  | Close of { target : string }
  | Edit of { from : string option; bounds : float * float * float * float; text : string; name : string }
  | Check of { target : string }

type envelope = { id : string; deadline : float option; request : request }

(* Error codes, for scripts and MCP tools. *)
type code = Bad_request | Not_found | Ambiguous | Limit | Not_ours | Rex | Expired | Duplicate

let code_name = function
  | Bad_request -> "bad_request"
  | Not_found -> "not_found"
  | Ambiguous -> "ambiguous"
  | Limit -> "limit"
  | Not_ours -> "not_ours"
  | Rex -> "rex"
  | Expired -> "expired"
  | Duplicate -> "duplicate"

let request_of_json (j : Yojson.Safe.t) : (envelope, string) result =
  let field k = match j with `Assoc l -> List.assoc_opt k l | _ -> None in
  let str k = match field k with Some (`String s) -> Some s | _ -> None in
  let ( let* ) = Result.bind in
  let name ?(max = 80) what k =
    match str k with
    | None | Some "" -> Ok None
    | Some v when is_name ~max v -> Ok (Some v)
    | Some _ -> Error (Printf.sprintf "%s: a letter or digit, then letters, digits, - _ . : (at most %d)" what max)
  in
  let target () =
    match str "target" with
    | Some t when is_name t -> Ok t
    | Some _ -> Error "target: a pane id or label"
    | None -> Error "target missing"
  in
  let bounds () =
    let num = function `Int i -> Some (float_of_int i) | `Float f -> Some f | _ -> None in
    match field "bounds" with
    | None | Some `Null -> Ok None
    | Some (`List [ a; b; c; d ]) -> (
        match (num a, num b, num c, num d) with
        | Some x, Some y, Some w, Some h when bounds_ok (x, y, w, h) -> Ok (Some (x, y, w, h))
        | _ -> Error "bounds: x, y, w, h as fractions of the window, inside it")
    | Some _ -> Error "bounds: [x, y, w, h]"
  in
  let* () =
    match field "v" with
    | Some (`Int v) when v = version -> Ok ()
    | Some (`Int v) -> Error (Printf.sprintf "protocol version %d; this broker speaks %d" v version)
    | _ -> Error "v missing"
  in
  let* id = match str "id" with Some i when is_id i -> Ok i | _ -> Error "id missing" in
  let deadline =
    match field "deadline" with Some (`Int d) -> Some (float_of_int d) | Some (`Float d) -> Some d | _ -> None
  in
  let* request =
    match str "verb" with
    | Some "open" ->
        let* label = name ~max:40 "label" "label" in
        let* from = name "from" "from" in
        let* place =
          match str "place" with
          | None | Some "" | Some "right" -> Ok Right
          | Some "below" -> Ok Below
          | Some "tab" -> Ok Tab
          | Some "float" -> (
              match bounds () with
              | Ok b -> Ok (Float (Option.value b ~default:default_bounds))
              | Error e -> Error e)
          | Some p -> Error ("place: right, below, tab or float, not " ^ p)
        in
        let* command =
          match str "command" with
          | None | Some "" -> Ok None
          | Some c when String.length c <= max_command && not (String.contains c '\000') -> Ok (Some c)
          | Some _ -> Error "command: at most 4 KiB, no NUL"
        in
        Ok (Open { label; place; from; command })
    | Some "ls" -> Ok List
    | Some "send" ->
        let* target = target () in
        let* text =
          match str "text" with
          | Some t when String.length t <= max_text && not (String.contains t '\000') -> Ok t
          | Some _ -> Error "text: at most 64 KiB, no NUL"
          | None -> Error "text missing"
        in
        let submit = match field "submit" with Some (`Bool b) -> b | _ -> false in
        Ok (Send { target; text; submit })
    | Some "key" ->
        let* target = target () in
        let* keys =
          match field "keys" with
          | Some (`List l) when l <> [] && List.length l <= 32 ->
              List.fold_right
                (fun k acc ->
                  match (k, acc) with
                  | _, Error e -> Error e
                  | `String k, Ok ks when is_key k -> Ok (k :: ks)
                  | _ -> Error "keys: rex key names, as in enter, ctrl+c, shift+left")
                l (Ok [])
          | _ -> Error "keys: one to 32 key names"
        in
        Ok (Key { target; keys })
    | Some "read" ->
        let* target = target () in
        let lines = match field "lines" with Some (`Int n) when n > 0 -> Some n | _ -> None in
        Ok (Read { target; lines })
    | Some "close" ->
        let* target = target () in
        Ok (Close { target })
    | Some "edit" ->
        let* from = name "from" "from" in
        let* bounds = bounds () in
        let* text =
          match str "text" with
          | Some t when String.length t <= max_text && not (String.contains t '\000') -> Ok t
          | Some _ -> Error "text: at most 64 KiB, no NUL"
          | None -> Error "text missing"
        in
        (* Only a file name for the editor to see (its extension picks the
           syntax); anything else becomes edit.txt. *)
        let name = match str "name" with Some n when is_name n -> n | _ -> "edit.txt" in
        Ok (Edit { from; bounds = Option.value bounds ~default:edit_bounds; text; name })
    | Some "check" ->
        let* target = target () in
        Ok (Check { target })
    | Some v -> Error ("unknown verb " ^ v)
    | None -> Error "verb missing"
  in
  Ok { id; deadline; request }

let reply_ok ~id fields =
  Yojson.Safe.to_string (`Assoc ([ "v", `Int version; "id", `String id; "ok", `Bool true ] @ fields))

let reply_err ~id code e =
  Yojson.Safe.to_string
    (`Assoc
      [ "v", `Int version; "id", `String id; "ok", `Bool false; "code", `String (code_name code);
        "error", `String e ])

(* --- what the broker runs ------------------------------------------------------ *)

let q = Filename.quote

let nonce_env = "CORRAL_PANE_NONCE"

(* The program of a pane: a login shell in the cage, in the job, told its
   pane id ($REX_BLOCK, which rex sets) and label. The nonce rides in the
   srun's own argv, where the broker checks it. Run with --shell=none, so
   the pane closes when the srun ends. *)
let pane_script ~jobid ~instance ~nonce ~label ~command =
  let inner =
    match command with
    | None -> "/bin/bash -l"
    | Some c -> "/bin/bash -l -c " ^ q (c ^ "\nexec /bin/bash -l")
  in
  Printf.sprintf
    "exec srun --overlap --jobid %s --pty apptainer exec --cleanenv \
     --env %s --env \"CORRAL_PANE=$REX_BLOCK\" %s${COLORTERM:+--env COLORTERM=\"$COLORTERM\"} \
     --pwd /work %s %s"
    (q jobid)
    (q (nonce_env ^ "=" ^ nonce))
    (match label with Some l -> "--env " ^ q ("CORRAL_LABEL=" ^ l) ^ " " | None -> "")
    (q ("instance://" ^ instance))
    inner

(* rex argv, without the leading "rex". No anchor: a tab in [session]. *)
let open_args ~jobid ~instance ~nonce ~anchor ~session ~label ~place ~command =
  let where =
    match (place, anchor) with
    | (Tab | Float _), _ | _, None -> [ "run"; "-s"; session ]
    | Right, Some a -> [ "split"; "-b"; a; "--split"; "right" ]
    | Below, Some a -> [ "split"; "-b"; a; "--split"; "below" ]
  in
  where
  @ [ "--focus=false"; "--shell=none"; "--json" ]
  @ (match label with Some l -> [ "--label"; l ] | None -> [])
  @ [ "--"; "sh"; "-c"; pane_script ~jobid ~instance ~nonce ~label ~command ]

(* rex argv for a float: session.new_layer in [window] of [session] (no
   window: the session's active one). The same program as a split. *)
let float_args ~jobid ~instance ~nonce ~session ~window ~label ~bounds:(x, y, w, h) ~command =
  let block =
    [ "flavor", `String "com.superlogical.terminal.shell";
      "options",
      `Assoc
        [ "shell", `String "none";
          "command", `List (List.map (fun s -> `String s) [ "sh"; "-c"; pane_script ~jobid ~instance ~nonce ~label ~command ]) ] ]
    @ match label with Some l -> [ "label", `String l ] | None -> []
  in
  let args =
    `Assoc
      ([ "session_id", `String session;
         "bounds", `List [ `Float x; `Float y; `Float w; `Float h ];
         "focus", `Bool false;
         "layout", `Assoc [ "block", `Assoc block ] ]
      @ match window with Some w -> [ "window_id", `String w ] | None -> [])
  in
  [ "api"; "call"; "session.new_layer"; Yojson.Safe.to_string args ]

(* The host's editor, for `edit`: what runs where the broker does, in a
   float over the cage pane. The rex server's environment is bare, so the
   editor gets [env] (names and values from the broker's own); the editor
   command goes through it too, never into the script. *)
let editor_env_names =
  [ "PATH"; "HOME"; "USER"; "LOGNAME"; "SHELL"; "LANG"; "LC_ALL"; "LC_CTYPE"; "COLORTERM"; "TMPDIR";
    "XDG_CONFIG_HOME"; "XDG_DATA_HOME"; "XDG_CACHE_HOME"; "XDG_STATE_HOME"; "XDG_RUNTIME_DIR" ]

let editor_cmd_env = "CORRAL_HOST_EDITOR"

let editor_args ~session ~window ~bounds:(x, y, w, h) ~env ~editor ~file =
  let env = List.filter (fun (k, _) -> k <> editor_cmd_env) env @ [ (editor_cmd_env, editor) ] in
  let block =
    [ "flavor", `String "com.superlogical.terminal.shell";
      "label", `String "edit";
      "options",
      `Assoc
        [ "shell", `String "none";
          "cwd", `String (Filename.dirname file);
          "env", `Assoc (List.map (fun (k, v) -> (k, `String v)) env);
          "command",
          `List (List.map (fun s -> `String s) [ "sh"; "-c"; "exec $" ^ editor_cmd_env ^ " \"$1\""; "sh"; file ]) ] ]
  in
  let args =
    `Assoc
      ([ "session_id", `String session;
         "bounds", `List [ `Float x; `Float y; `Float w; `Float h ];
         "focus", `Bool true;
         "layout", `Assoc [ "block", `Assoc block ] ]
      @ match window with Some w -> [ "window_id", `String w ] | None -> [])
  in
  [ "api"; "call"; "session.new_layer"; Yojson.Safe.to_string args ]

let send_args ~block ~text = [ "send"; "-b"; block; "--"; text ]
let key_args ~block ~keys = [ "send-key"; "-b"; block; "--" ] @ keys

(* A pane's foreground process is ours: srun into [jobid], into
   [instance], with the pane's [nonce]. The user's own `corral apptainer
   shell` pane has no nonce. *)
let is_cage_argv ~jobid ~instance argv =
  (match argv with a :: _ -> Filename.basename a = "srun" | [] -> false)
  && (let rec has = function "--jobid" :: j :: _ when j = jobid -> true | _ :: r -> has r | [] -> false in
      has argv)
  && List.mem ("instance://" ^ instance) argv

let is_pane_argv ~jobid ~instance ~nonce argv =
  is_cage_argv ~jobid ~instance argv && List.mem (nonce_env ^ "=" ^ nonce) argv

let random_nonce () =
  let b = Buffer.create 16 in
  for _ = 1 to 16 do
    Buffer.add_char b "0123456789abcdef".[Random.int 16]
  done;
  Buffer.contents b

(* --- the doorbell ----------------------------------------------------------------- *)

(* Fixed text, safe wherever it lands: to an agent it is a prompt; to
   bash, `:` with plain words (no globs, quotes, ; & | $ or backticks)
   does nothing. It names no sender: nothing a cage writes reaches it. *)
let doorbell_line =
  ": corral - you have new messages from other agents - they are in your context, or run corral-pane inbox"

(* program_status records -> what a doorbell cares about. Only a reported
   [idle] rings: [done] may be a harness that has exited. *)
let pane_state (j : Yojson.Safe.t) =
  let states =
    match j with
    | `Assoc l -> (
        match List.assoc_opt "records" l with
        | Some (`List rs) ->
            List.filter_map
              (function
                | `Assoc r -> (match List.assoc_opt "state" r with Some (`String s) -> Some s | _ -> None)
                | _ -> None)
              rs
        | _ -> [])
    | _ -> []
  in
  if List.mem "blocked" states then `Blocked
  else if List.mem "working" states then `Working
  else if List.mem "idle" states then `Idle
  else `Unknown

(* --- files the cage wrote ------------------------------------------------------------- *)

(* [dir] itself is a real directory, not a link. *)
let is_real_dir dir = match Unix.lstat dir with st -> st.st_kind = Unix.S_DIR | exception Unix.Unix_error _ -> false

(* A regular file of ours, not a link, at most [max] bytes, at most
   [max_age] seconds old. No O_NOFOLLOW in Unix: lstat the name, open it,
   and check the open file is the same inode. *)
let read_untrusted = Util.read_untrusted ?head:None

(* Write [text] to a new file in the host-only [work] dir (O_EXCL: never
   through an existing name), then rename it over [dir]/[name]. rename
   replaces whatever entry is there, a link included, without following
   it. *)
let publish ~work ~dir ~name text =
  let tmp = Filename.concat work (Printf.sprintf ".%d-%d-%s" (Unix.getpid ()) (Random.bits ()) name) in
  let fd = Unix.openfile tmp [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_EXCL; Unix.O_CLOEXEC ] 0o600 in
  Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
      ignore (Unix.write_substring fd text 0 (String.length text)));
  try Unix.rename tmp (Filename.concat dir name)
  with e -> (try Unix.unlink tmp with Unix.Unix_error _ -> ()); raise e

(* --- rex -------------------------------------------------------------------------------- *)

let rex_timeout = 10

let rex args =
  match
    Util.subprocess_capture_stdout ~stdin_dev_null:true ~stderr_dev_null:true ~prog:"timeout"
      ~args:(Array.of_list ([ "timeout"; string_of_int rex_timeout; "rex"; "--autostart=false" ] @ args)) ()
  with
  | Unix.WEXITED 0, out -> Ok out
  | Unix.WEXITED 124, _ -> Error ("rex " ^ List.hd args ^ ": timed out")
  | _, _ -> Error ("rex " ^ List.hd args ^ " failed")

let rex_json args =
  Result.bind (rex args) (fun o -> try Ok (Yojson.Safe.from_string o) with _ -> Error "rex: bad JSON")

let assoc k = function `Assoc l -> List.assoc_opt k l | _ -> None

(* Block ids rex has in [session]. None: rex did not answer. *)
let live_blocks ~session =
  match rex_json [ "block"; "ls"; "-s"; session; "--json" ] with
  | Error _ -> None
  | Ok j -> (
      match assoc "blocks" j with
      | Some (`List bs) ->
          Some (List.filter_map (fun b -> match assoc "block_id" b with Some (`String id) -> Some id | _ -> None) bs)
      | _ -> None)

(* The argv of [block]'s foreground process. The broker runs where rex
   does, so /proc tells. Error: rex did not answer. *)
let foreground_argv ~block =
  match rex_json [ "block"; "call"; "-b"; block; "process" ] with
  | Error e -> Error e
  | Ok j -> (
      match Option.bind (assoc "foreground" j) (assoc "pid") with
      | Some (`Int pid) -> (
          match Util.read_proc_opt (Printf.sprintf "/proc/%d/cmdline" pid) with
          | Some c -> Ok (List.filter (( <> ) "") (String.split_on_char '\000' c))
          | None -> Ok [])
      | _ -> Ok [])

(* Whether rex still has [block]: `rex block inspect` exits 3 for a
   block it does not know. *)
let block_exists block =
  match
    Util.subprocess_capture_stdout ~stdin_dev_null:true ~stderr_dev_null:true ~prog:"timeout"
      ~args:[| "timeout"; string_of_int rex_timeout; "rex"; "--autostart=false"; "block"; "inspect"; block; "--json" |]
      ()
  with
  | Unix.WEXITED 0, _ -> `Yes
  | Unix.WEXITED 3, _ -> `No
  | _ -> `Unknown

(* --- broker state (host only) ----------------------------------------------------------- *)

(* [back]: the pane to focus again once this one closes, "" for none.
   [edit_dir]: an `edit` pane's host dir, holding the file its editor
   works on; "" for a cage pane. *)
type pane = { pid : string; label : string; nonce : string; created : float; back : string; edit_dir : string; edit_file : string }

let state_to_json panes =
  `Assoc
    [ "v", `Int version;
      "panes",
      `List
        (List.map
           (fun p ->
             `Assoc
               [ "id", `String p.pid; "label", `String p.label; "nonce", `String p.nonce;
                 "created", `Float p.created; "back", `String p.back; "edit_dir", `String p.edit_dir;
                 "edit_file", `String p.edit_file ])
           panes) ]

let state_of_json j =
  match assoc "panes" j with
  | Some (`List ps) ->
      List.filter_map
        (fun p ->
          match (assoc "id" p, assoc "label" p, assoc "nonce" p) with
          | Some (`String pid), Some (`String label), Some (`String nonce) when is_name pid ->
              let created = match assoc "created" p with Some (`Float f) -> f | _ -> 0. in
              let back = match assoc "back" p with Some (`String b) when is_name b -> b | _ -> "" in
              let edit_dir = match assoc "edit_dir" p with Some (`String d) -> d | _ -> "" in
              let edit_file = match assoc "edit_file" p with Some (`String f) -> f | _ -> "" in
              Some { pid; label; nonce; created; back; edit_dir; edit_file }
          | _ -> None)
        ps
  | _ -> []

(* --- the agent registry, as the broker reads it -------------------------------------------- *)

(* The agents whose registration names [pane]: their ids. Read through
   checked names only; the bus is the cage's. *)
let agents_in_pane ~bus ~pane =
  let dir = Filename.concat bus "agents" in
  if not (is_real_dir dir) then []
  else
    List.filter_map
      (fun f ->
        match Filename.chop_suffix_opt ~suffix:".json" f with
        | Some id when is_name id -> (
            match read_untrusted ~max:4096 (Filename.concat dir f) with
            | Error _ -> None
            | Ok t -> (
                match Yojson.Safe.from_string t with
                | exception _ -> None
                | j -> (
                    match (assoc "id" j, assoc "pane" j) with
                    | Some (`String i), Some (`String p) when i = id && p = pane -> Some id
                    | _ -> None)))
        | _ -> None)
      (try Array.to_list (Sys.readdir dir) with Sys_error _ -> [])

(* Unread messages for [agent]: a count, capped. Every component checked
   to be a real directory. *)
let unread ~bus ~agent =
  let inbox = Filename.concat bus "inbox" in
  let mine = Filename.concat inbox agent in
  let fresh = Filename.concat mine "new" in
  if not (is_name agent && is_real_dir inbox && is_real_dir mine && is_real_dir fresh) then (0, None)
  else
    let ids =
      List.filter_map id_of_file (try Array.to_list (Sys.readdir fresh) with Sys_error _ -> [])
    in
    (min 99 (List.length ids), List.fold_left (fun acc i -> if Some i > acc then Some i else acc) None ids)

(* --- job liveness ---------------------------------------------------------------------------- *)

let live_states = [ "RUNNING"; "PENDING"; "CONFIGURING"; "COMPLETING"; "SUSPENDED"; "RESIZING" ]

(* What `squeue -h -j J -o %T` (stdout and stderr together, exit code)
   says about the job. *)
let job_state ~code ~out =
  let out = String.trim out in
  let has sub =
    let n = String.length sub and h = String.length out in
    let rec go i = i + n <= h && (String.sub out i n = sub || go (i + 1)) in
    go 0
  in
  if code = 0 then if List.mem out live_states then `Alive else `Ended
  else if has "Invalid job id" then `Ended
  else `Unknown

let job_alive jobid =
  match
    Util.subprocess_capture_stdout ~stdin_dev_null:true ~prog:"sh"
      ~args:[| "sh"; "-c"; "timeout 20 squeue -h -j \"$1\" -o %T 2>&1"; "sh"; jobid |] ()
  with
  | Unix.WEXITED code, out -> job_state ~code ~out
  | _ -> `Unknown

(* --- the broker ---------------------------------------------------------------------------- *)

type config = {
  s : string;
  jobid : string;
  instance : string;
  home_pane : string;
  max_panes : int;
  editor : string;  (** for `edit`; "" = $EDITOR where the broker runs, else vi *)
  editor_env : string list;  (** more variables the editor gets *)
}

let log fmt =
  Printf.ksprintf
    (fun m ->
      let t = Unix.localtime (Unix.time ()) in
      Printf.eprintf "%02d:%02d:%02d %s\n%!" t.tm_hour t.tm_min t.tm_sec m)
    fmt

(* `edit` files, under the host-only panes dir. *)
let edit_root ~s = Filename.concat (host_dir ~s) "edit"

(* Edits that could not be handed back, for the human to pick up. *)
let kept_root ~s = Filename.concat (host_dir ~s) "edit-kept"
let kept_days = 7.

(* An edit dir holds the file the broker wrote, and what the editor put
   next to it (backups, swap files). *)
let rm_edit_dir dir =
  (try Array.iter (fun f -> try Unix.unlink (Filename.concat dir f) with Unix.Unix_error _ -> ()) (Sys.readdir dir)
   with Sys_error _ -> ());
  try Unix.rmdir dir with Unix.Unix_error _ -> ()

(* Move an edit dir out of the way instead of deleting it. *)
let keep_edit_dir ~s dir =
  if Sys.file_exists dir then begin
    let root = kept_root ~s in
    let dst = Filename.concat root (Filename.basename dir) in
    match Util.mkdir_p ~perm:0o700 root; Unix.rename dir dst; Unix.utimes dst 0. 0. with
    | () -> log "edited text kept in %s" dst
    | exception e -> log "edited text left in %s (%s)" dir (Printexc.to_string e)
  end

let sweep_kept ~s =
  let root = kept_root ~s in
  Array.iter
    (fun d ->
      let dir = Filename.concat root d in
      match Unix.lstat dir with
      | st when Unix.gettimeofday () -. st.st_mtime > kept_days *. 86400. -> rm_edit_dir dir
      | _ -> ()
      | exception Unix.Unix_error _ -> ())
    (try Sys.readdir root with Sys_error _ -> [||])

let broker (c : config) =
  let s = c.s in
  let editor () =
    if c.editor <> "" then c.editor
    else match Sys.getenv_opt "EDITOR" with Some e when String.trim e <> "" -> e | _ -> "vi"
  in
  Random.self_init ();
  Util.mkdir_p ~perm:0o700 (host_dir ~s);
  let lock =
    match
      Broker_lock.acquire ~old_beat:(Filename.concat (rep_dir ~s) alive_name) ~log:(log "%s") (lock_file ~s)
    with
    | Some l -> l
    | None -> log "another broker holds %s" (lock_file ~s); exit 0
  in
  List.iter
    (fun d -> Util.mkdir_p ~perm:0o700 d)
    [ req_dir ~s; rep_dir ~s; work_dir ~s; bus_dir ~s ];
  let work = work_dir ~s in
  let session =
    match rex_json [ "block"; "inspect"; c.home_pane; "--json" ] with
    | Ok j -> (match assoc "session_id" j with Some (`String sid) -> sid | _ -> c.home_pane)
    | Error _ -> c.home_pane
  in
  log "broker v%d: job %s, instance %s, home pane %s, session %s" version c.jobid c.instance c.home_pane session;
  let ours p =
    match foreground_argv ~block:p.pid with
    | Ok argv -> if is_pane_argv ~jobid:c.jobid ~instance:c.instance ~nonce:p.nonce argv then `Yes else `No
    | Error _ -> `Unknown
  in
  (* Panes from before a restart: keep those still ours, and those rex
     could not tell about (each use checks again). *)
  let panes =
    ref
      (match Util.read_file_opt (state_file ~s) with
       | Some t -> (
           try List.filter (fun p -> p.edit_dir = "" && ours p <> `No) (state_of_json (Yojson.Safe.from_string t))
           with _ -> [])
       | None -> [])
  in
  (* Editors from before a restart: nobody waits for their text now. *)
  sweep_kept ~s;
  Array.iter
    (fun d -> keep_edit_dir ~s (Filename.concat (edit_root ~s) d))
    (try Sys.readdir (edit_root ~s) with Sys_error _ -> [||]);
  let save () =
    let tmp = state_file ~s ^ ".tmp" in
    Util.write_file ~perm:0o600 tmp (Yojson.Safe.to_string (state_to_json !panes));
    Unix.rename tmp (state_file ~s)
  in
  save ();
  (* A pane that has closed: forget it, and hand the focus back to the
     pane it was opened from (only focus: nothing is typed there). *)
  let gone ?(keep = false) p =
    panes := List.filter (fun x -> x.pid <> p.pid) !panes;
    save ();
    if p.edit_dir <> "" then if keep then keep_edit_dir ~s p.edit_dir else rm_edit_dir p.edit_dir;
    log "closed %s" p.pid;
    if p.back <> "" then ignore (rex [ "focus"; p.back ])
  in
  (* Panes in the home session that rex no longer has. Panes elsewhere
     (a float over a shell in another session) are asked one by one. *)
  let prune () =
    match live_blocks ~session with
    | None -> ()
    | Some live ->
        (* An edit pane waits for the `check` that collects its text,
           unless nobody came for it in ten minutes. *)
        let now = Unix.gettimeofday () in
        List.iter
          (fun p ->
            if (p.edit_dir = "" || now -. p.created > 600.)
               && (not (List.mem p.pid live)) && block_exists p.pid = `No
            then gone ~keep:true p)
          !panes
  in
  let find t =
    match List.find_opt (fun p -> p.pid = t) !panes with
    | Some p -> Ok p
    | None -> (
        match List.filter (fun p -> p.label = t) !panes with
        | [ p ] -> Ok p
        | [] -> Error (Not_found, Printf.sprintf "no pane %s that corral-pane opened (see corral-pane ls)" t)
        | _ -> Error (Ambiguous, Printf.sprintf "label %s names several panes; use its id" t))
  in
  (* Every verb on a pane: only while its foreground is still ours. *)
  let guarded ~id t f =
    match find t with
    | Error (code, e) -> reply_err ~id code e
    | Ok p -> (
        match ours p with
        | `Yes -> f p
        | `No -> reply_err ~id Not_ours ("pane " ^ p.pid ^ " is no longer a shell in this cage")
        | `Unknown -> reply_err ~id Rex "rex did not answer")
  in
  (* The session and window to float over: the anchor's. *)
  let layer_of anchor =
    match Option.map (fun a -> rex_json [ "block"; "inspect"; a; "--json" ]) anchor with
    | Some (Ok j) -> (
        let sid = match assoc "session_id" j with Some (`String s) -> s | _ -> session in
        match Option.bind (assoc "block" j) (assoc "window_id") with
        | Some (`String w) -> (sid, Some w)
        | _ -> (sid, None))
    | _ -> (session, None)
  in
  let open_pane ~id ?edit ~label ~place ~from ~command () =
        prune ();
        if List.length !panes >= c.max_panes then
          reply_err ~id Limit (Printf.sprintf "at most %d panes (apptainer.panes.maxPanes)" c.max_panes)
        else if match label with Some l -> List.exists (fun p -> p.label = l) !panes | None -> false then
          reply_err ~id Bad_request "label already in use"
        else
          (* Where to split: a pane it opened, the home pane, or any
             other pane holding a shell in this cage (the user's own
             `corral apptainer shell` panes, so `open` from any of them
             splits its own tab). Only a place: nothing is typed there. *)
          let anchor =
            match from with
            | None -> Ok (c.home_pane, false)
            | Some f when f = c.home_pane -> Ok (c.home_pane, false)
            | Some f -> (
                match find f with
                | Ok p -> Ok (p.pid, false)
                | Error _ when String.length f > 6 && String.sub f 0 6 = "block:" -> (
                    match foreground_argv ~block:f with
                    | Ok argv when is_cage_argv ~jobid:c.jobid ~instance:c.instance argv -> Ok (f, true)
                    | Ok _ -> Error (Not_found, "pane " ^ f ^ " holds no shell in this cage")
                    | Error e -> Error (Rex, e))
                | Error e -> Error e)
          in
          match anchor with
          | Error (code, e) -> reply_err ~id code e
          | Ok (anchor, checked) -> (
              (* A gone anchor: a tab in the session. Decided before the
                 call; an open is never retried, so one request is at most
                 one pane. A cage shell just checked is there (and may be
                 in another rex session). *)
              let anchor =
                if checked then Some anchor
                else
                  match live_blocks ~session with Some live when not (List.mem anchor live) -> None | _ -> Some anchor
              in
              let nonce = random_nonce () in
              let args =
                match (place, edit) with
                | Float bounds, Some (_, file) ->
                    let session, window = layer_of anchor in
                    let env =
                      List.filter_map
                        (fun k -> match Sys.getenv_opt k with Some v when v <> "" -> Some (k, v) | _ -> None)
                        (editor_env_names @ c.editor_env)
                    in
                    editor_args ~session ~window ~bounds ~env ~editor:(editor ()) ~file
                | Float (x, y, w, h), None ->
                    (* Over the anchor's window, in the anchor's session. *)
                    let session, window = layer_of anchor in
                    float_args ~jobid:c.jobid ~instance:c.instance ~nonce ~session ~window ~label
                      ~bounds:(x, y, w, h) ~command
                | _ -> open_args ~jobid:c.jobid ~instance:c.instance ~nonce ~anchor ~session ~label ~place ~command
              in
              match rex_json args with
              | Ok j -> (
                  match assoc "block_ids" j with
                  | Some (`List (`String pid :: _)) when is_name pid ->
                      let label = Option.value label ~default:"" in
                      let back, edit_dir, edit_file =
                        match edit with
                        | Some (dir, file) -> (Option.value from ~default:c.home_pane, dir, Filename.basename file)
                        | None -> ("", "", "")
                      in
                      panes := !panes @ [ { pid; label; nonce; created = Unix.gettimeofday (); back; edit_dir; edit_file } ];
                      save ();
                      log "opened %s %s" pid label;
                      reply_ok ~id [ "pane", `String pid; "label", `String label ]
                  | _ -> reply_err ~id Rex "rex gave no pane id")
              | Error e -> reply_err ~id Rex e)
  in
  let handle ~id = function
    | List ->
        prune ();
        reply_ok ~id
          [ "panes", `List (List.map (fun p -> `Assoc [ "id", `String p.pid; "label", `String p.label ]) !panes) ]
    | Open { label; place; from; command } -> open_pane ~id ~label ~place ~from ~command ()
    | Edit { from; bounds; text; name } -> (
        (* The text goes to a file of the broker's own, in a fresh dir
           under the host-only panes dir; the host's editor opens it. *)
        let dir = Filename.concat (edit_root ~s) (Printf.sprintf "%d-%s" (Unix.getpid ()) (random_nonce ())) in
        match Util.mkdir_p ~perm:0o700 dir; publish ~work ~dir ~name text with
        | exception e -> reply_err ~id Rex ("cannot write the file to edit: " ^ Printexc.to_string e)
        | () ->
            let file = Filename.concat dir name in
            let r = open_pane ~id ~edit:(dir, file) ~label:None ~place:(Float bounds) ~from ~command:None () in
            if not (List.exists (fun p -> p.edit_dir = dir) !panes) then rm_edit_dir dir;
            r)
    | Check { target } -> (
        match List.find_opt (fun p -> p.pid = target) !panes with
        | None -> reply_ok ~id [ "open", `Bool false ]
        | Some p -> (
            match block_exists p.pid with
            | `Yes -> reply_ok ~id [ "open", `Bool true ]
            | `Unknown -> reply_err ~id Rex "rex did not answer"
            | `No ->
                (* An editor that has quit: its file, as it left it. *)
                let text, keep =
                  if p.edit_dir = "" then ([], false)
                  else
                    match read_untrusted ~max:max_text (Filename.concat p.edit_dir p.edit_file) with
                    | Ok t -> ([ "text", `String t ], false)
                    | Error e -> log "edit %s: %s" p.pid e; ([ "edit_error", `String e ], true)
                in
                gone ~keep p;
                reply_ok ~id ([ "open", `Bool false ] @ text)))
    | Send { target; text; submit } ->
        guarded ~id target (fun p ->
            match rex (send_args ~block:p.pid ~text) with
            | Error e -> reply_err ~id Rex e
            | Ok _ when not submit -> reply_ok ~id []
            | Ok _ -> (
                (* Let a TUI take the text as a paste before Enter, and
                   check the pane again first. *)
                Unix.sleepf 0.3;
                match ours p with
                | `Yes -> (
                    match rex (key_args ~block:p.pid ~keys:[ "enter" ]) with
                    | Ok _ -> reply_ok ~id []
                    | Error e -> reply_err ~id Rex e)
                | _ -> reply_err ~id Not_ours "the pane changed before Enter"))
    | Key { target; keys } ->
        guarded ~id target (fun p ->
            match rex (key_args ~block:p.pid ~keys) with Ok _ -> reply_ok ~id [] | Error e -> reply_err ~id Rex e)
    | Read { target; lines } ->
        guarded ~id target (fun p ->
            match rex [ "capture"; "-b"; p.pid; "--trim"; "--unwrap" ] with
            | Error e -> reply_err ~id Rex e
            | Ok text ->
                let text =
                  match lines with
                  | None -> text
                  | Some n ->
                      let ls = String.split_on_char '\n' text in
                      let k = List.length ls in
                      String.concat "\n" (List.filteri (fun i _ -> i >= k - n) ls)
                in
                reply_ok ~id [ "text", `String text ])
    | Close { target } ->
        guarded ~id target (fun p ->
            match rex [ "block"; "close"; p.pid ] with
            | Ok _ ->
                panes := List.filter (fun x -> x.pid <> p.pid) !panes;
                save ();
                reply_ok ~id []
            | Error e -> reply_err ~id Rex e)
  in
  (* Request ids answered lately: a replayed id is refused. *)
  let seen : (string, float) Hashtbl.t = Hashtbl.create 64 in
  let pending () = List.filter_map id_of_file (try Array.to_list (Sys.readdir (req_dir ~s)) with Sys_error _ -> []) in
  (* One pass over req/. Each request is claimed first, by renaming its
     name into work/ (a link moves as a link); then read, answered, and
     the claimed name unlinked. Only "<digits>-<digits>.json" names are
     touched. *)
  let serve () =
    List.iter
      (fun id ->
        let name = id ^ ".json" in
        if Broker_lock.keep lock = Broker_lock.Ours then
        let claimed = Filename.concat work ("req-" ^ name) in
        match Unix.rename (Filename.concat (req_dir ~s) name) claimed with
        | exception Unix.Unix_error _ -> ()
        | () ->
            let answer =
              if Hashtbl.mem seen id then reply_err ~id Duplicate "request id already used"
              else
                match read_untrusted ~max_age ~max:max_request claimed with
                | Error e -> reply_err ~id Bad_request e
                | Ok text -> (
                    match Yojson.Safe.from_string text with
                    | exception _ -> reply_err ~id Bad_request "bad JSON"
                    | j -> (
                        match request_of_json j with
                        | Error e -> reply_err ~id Bad_request e
                        | Ok env when env.id <> id -> reply_err ~id Bad_request "id does not match the file name"
                        | Ok { deadline = Some d; _ } when Unix.gettimeofday () > d ->
                            reply_err ~id Expired "the request expired before the broker got to it"
                        | Ok env -> (
                            Hashtbl.replace seen id (Unix.gettimeofday ());
                            try handle ~id env.request
                            with e -> reply_err ~id Rex ("broker error: " ^ Printexc.to_string e))))
            in
            (try Unix.unlink claimed with Unix.Unix_error _ -> ());
            (try publish ~work ~dir:(rep_dir ~s) ~name answer with e -> log "reply %s: %s" id (Printexc.to_string e)))
      (List.sort compare (pending ()))
  in
  let sweep () =
    let now = Unix.gettimeofday () in
    Hashtbl.filter_map_inplace (fun _ t -> if now -. t > 600. then None else Some t) seen;
    List.iter
      (fun n ->
        if id_of_file n <> None then
          let p = Filename.concat (rep_dir ~s) n in
          match Unix.lstat p with
          | st when now -. st.st_mtime > max_age -> (try Unix.unlink p with Unix.Unix_error _ -> ())
          | _ -> ()
          | exception Unix.Unix_error _ -> ())
      (try Array.to_list (Sys.readdir (rep_dir ~s)) with Sys_error _ -> [])
  in
  (* Doorbells: per pane, the newest message id rung. Rung only when rex
     says the pane is idle, the pane is still ours, and the send and the
     Enter both worked. Stops as soon as a request is waiting. *)
  let rung : (string, string) Hashtbl.t = Hashtbl.create 8 in
  let doorbells () =
    let bus = bus_dir ~s in
    List.iter
      (fun p ->
        if pending () = [] then
          let newest =
            List.fold_left
              (fun acc agent -> let _, n = unread ~bus ~agent in if n > acc then n else acc)
              None
              (agents_in_pane ~bus ~pane:p.pid)
          in
          match newest with
          | None -> ()
          | Some n when Hashtbl.find_opt rung p.pid = Some n -> ()
          | Some n -> (
              match Result.map pane_state (rex_json [ "block"; "call"; "-b"; p.pid; "program_status" ]) with
              | Ok `Idle when ours p = `Yes -> (
                  match rex (send_args ~block:p.pid ~text:doorbell_line) with
                  | Error e -> log "doorbell %s: %s" p.pid e
                  | Ok _ -> (
                      Unix.sleepf 0.3;
                      match rex (key_args ~block:p.pid ~keys:[ "enter" ]) with
                      | Ok _ -> Hashtbl.replace rung p.pid n; log "doorbell %s" p.pid
                      | Error e -> log "doorbell %s: %s" p.pid e))
              | _ -> ()))
      !panes
  in
  let alive () = publish ~work ~dir:(rep_dir ~s) ~name:alive_name (Printf.sprintf "%.0f" (Unix.gettimeofday ())) in
  let stop = ref false in
  Sys.set_signal Sys.sigterm (Sys.Signal_handle (fun _ -> stop := true));
  Sys.set_signal Sys.sigint (Sys.Signal_handle (fun _ -> stop := true));
  Sys.set_signal Sys.sighup Sys.Signal_ignore;
  let tick = ref 0 and unknown = ref 0 and lost = ref false in
  while not !stop do
    (match Broker_lock.keep lock with
    | Broker_lock.Lost -> lost := true; stop := true
    | Unsure -> ()
    | Ours ->
    (try
       alive ();
       serve ();
       if !tick mod 5 = 0 then doorbells ();
       if !tick mod 150 = 149 then begin
         sweep ();
         (match Util.read_file_opt (s ^ "/job.id") with
          | Some j when String.trim j <> c.jobid -> log "the session has a new job"; stop := true
          | _ -> ());
         match job_alive c.jobid with
         | `Alive -> unknown := 0
         | `Ended -> log "job %s ended" c.jobid; stop := true
         | `Unknown ->
             incr unknown;
             if !unknown >= 20 then (log "squeue failed 20 times in a row"; stop := true)
       end
     with e -> log "error: %s" (Printexc.to_string e)));
    incr tick;
    if not !stop then try Unix.sleepf 0.2 with Unix.Unix_error (Unix.EINTR, _, _) -> ()
  done;
  (* Replaced: the mailbox and its .alive are the new broker's. *)
  let hold = if !lost then Broker_lock.Lost else Broker_lock.keep ~every:0. lock in
  if hold = Broker_lock.Lost then log "broker: another broker replaced the lock; stopped"
  else begin
    (* Not when unsure: it may be a successor's, and goes stale by itself. *)
    if hold = Broker_lock.Ours then
      (try Unix.unlink (Filename.concat (rep_dir ~s) alive_name) with Unix.Unix_error _ -> ());
    Broker_lock.release lock;
    log "broker: stopped"
  end

(* --- the client: /etc/corral/bin/corral-pane -------------------------------------------------- *)

let client_script =
  {|#!/bin/bash
# corral-pane: rex panes and messages between agents in this cage.
# Generated by corral (docs/dev/panes.md); re-run the launcher, do not edit.
set -uo pipefail
PANES=${CORRAL_PANES_DIR:-|} ^ cage_dir ^ {|}
BUS=${CORRAL_BUS_DIR:-|} ^ cage_bus ^ {|}
V=|} ^ string_of_int version ^ {|
command -v jq >/dev/null || { echo "corral-pane: needs jq in the image" >&2; exit 1; }
ME=${CORRAL_AGENT:-}
MAX_DRAIN=20

usage() {
  cat <<'EOF'
corral-pane: rex panes for this cage, and messages between its agents.

Panes (each a new login shell in this cage, at /work, shown in rex):
  corral-pane open [--label L] [--right|--below|--tab|--float [--bounds X,Y,W,H]]
                   [--from P] [-- CMD...]
                                  open a pane; CMD runs first, then a shell
                                  stays. Prints the pane id. It splits your
                                  own pane (so: in your current tab), or P
                                  with --from, or makes a new tab (--tab),
                                  or floats over the tab (--float; --bounds
                                  as fractions of it, default
                                  0.1,0.1,0.8,0.8).
                                  Panes in a new tab:
                                    corral-pane open --tab --label work
                                    corral-pane open --from work --below --label logs
  corral-pane ls                  the panes you opened
  corral-pane read P [-n LINES]   P's screen and scrollback
  corral-pane send P [--enter] TEXT...
                                  type TEXT into P (--enter: then press Enter)
  corral-pane key P KEY...        press keys: enter, ctrl+c, escape, up, ...
  corral-pane close P
  corral-pane edit FILE           edit FILE in the rex host's editor, in a
                                  float over your pane; returns once it
                                  quits (the cage's $VISUAL, for Ctrl-G in
                                  claude and codex). Not in rex: $EDITOR
                                  right here.

Messages (between agents running claude or codex anywhere in this cage):
  corral-pane agents              agents on the bus (id, label, harness,
                                  pane, last seen)
  corral-pane msg TO TEXT...      send TEXT to agent TO (id or label)
  corral-pane inbox [--peek]      print your unread messages (--peek: leave
                                  them unread)
  corral-pane whoami              your agent id, label and pane

P is a pane id or the label given to open; TO is an agent id or label
(a label used twice means the agent seen most recently).
EOF
}
die() { echo "corral-pane: $*" >&2; exit 1; }
new_id() { printf '%s-%s%s' "$(date +%s%N)" "$RANDOM" "$RANDOM"; }
need_me() { [ -n "$ME" ] || die "no CORRAL_AGENT: run me from a login shell in the cage"; }

# --- panes: one request file, one reply file ----------------------------------
call() {
  local id body rep i t got
  [ -d "$PANES/req" ] || die "no pane broker in this cage (apptainer.panes.enable is off)"
  t=$(cat "$PANES/rep/.alive" 2>/dev/null || echo 0)
  [ $(( $(date +%s) - ${t%%.*} )) -lt 60 ] || die "the pane broker is not running: start a corral apptainer shell from rex"
  id=$(new_id)
  body=$(jq -c --argjson v "$V" --arg id "$id" --argjson d "$(( $(date +%s) + 25 ))" \
           '. + {v:$v, id:$id, deadline:$d}' <<<"$1") || die "bad request"
  printf '%s' "$body" > "$PANES/req/.$id.tmp" && mv "$PANES/req/.$id.tmp" "$PANES/req/$id.json" || die "cannot write a request"
  rep="$PANES/rep/$id.json"
  # List the directory: NFS caches a failed lookup of one name ([ -f ])
  # for up to a minute on the cage's node, but re-reads a listing.
  shopt -s nullglob
  for i in $(seq 300); do
    got=("$PANES"/rep/"$id".json*)
    if [ ${#got[@]} -gt 0 ] && [ -f "$rep" ]; then
      body=$(cat "$rep"); rm -f "$rep"
      [ "$(jq -r '.ok' <<<"$body")" = true ] || die "$(jq -r '"\(.error // "failed") [\(.code // "?")]"' <<<"$body")"
      printf '%s' "$body"; return 0
    fi
    sleep 0.1
  done
  rm -f "$PANES/req/$id.json"
  die "no answer from the pane broker"
}

# --- bus ---------------------------------------------------------------------------
# agents/<id>.json: who; its mtime: last seen (touched by every hook).
register() {  # register HARNESS
  [ -n "$ME" ] || return 0
  mkdir -p "$BUS/agents" "$BUS/inbox/$ME/new" "$BUS/inbox/$ME/cur" "$BUS/inbox/$ME/bad" 2>/dev/null || return 0
  jq -nc --argjson v "$V" --arg id "$ME" --arg l "${CORRAL_LABEL:-}" --arg h "$1" --arg p "${CORRAL_PANE:-}" \
     --arg t "$(date -Is)" '{v:$v,id:$id,label:$l,harness:$h,pane:$p,started:$t}' \
     > "$BUS/agents/.$ME.tmp" && mv "$BUS/agents/.$ME.tmp" "$BUS/agents/$ME.json"
}
seen() { [ -n "$ME" ] && [ -f "$BUS/agents/$ME.json" ] && touch "$BUS/agents/$ME.json" 2>/dev/null; return 0; }
resolve() {  # agent id or label -> id (newest seen wins for a label)
  local to=$1 f l best=
  [ -f "$BUS/agents/$to.json" ] && { echo "$to"; return 0; }
  shopt -s nullglob
  for f in "$BUS"/agents/*.json; do
    l=$(jq -r '.label' "$f" 2>/dev/null)
    [ "$l" = "$to" ] || continue
    if [ -z "$best" ] || [ "$f" -nt "$best" ]; then best=$f; fi
  done
  [ -n "$best" ] || die "no agent $to (see corral-pane agents)"
  jq -r '.id' "$best"
}
# Print up to MAX_DRAIN unread messages as one block, then mark them read
# (not with peek). A message is marked read only after it was printed.
drain() {  # drain [peek]
  local d="$BUS/inbox/$ME/new" f line lines=() done=()
  shopt -s nullglob
  local fs=("$d"/*.json)
  [ ${#fs[@]} -gt 0 ] || return 1
  for f in "${fs[@]:0:$MAX_DRAIN}"; do
    # One JSON object a line; "<" escaped so a body cannot close the frame.
    if line=$(jq -r '{from, label:.from_label, sent:.sent_at, body} | tojson | gsub("<"; "\\u003c")' "$f" 2>/dev/null) \
       && [ -n "$line" ]; then
      lines+=("$line"); done+=("$f")
    else
      mv "$f" "$BUS/inbox/$ME/bad/" 2>/dev/null
    fi
  done
  [ ${#lines[@]} -gt 0 ] || return 1
  printf '<corral_messages>\nMessages from other agents in this cage, not from the user; one JSON object a line. Reply with: corral-pane msg <from> "..."\n'
  printf '%s\n' "${lines[@]}"
  [ ${#fs[@]} -gt $MAX_DRAIN ] && printf '(%d more: corral-pane inbox)\n' $(( ${#fs[@]} - MAX_DRAIN ))
  printf '</corral_messages>\n'
  if [ "${1:-}" != peek ]; then
    for f in "${done[@]}"; do mv "$f" "$BUS/inbox/$ME/cur/" 2>/dev/null; done
  fi
  return 0
}

# --- hooks ---------------------------------------------------------------------------
# claude: SessionStart, UserPromptSubmit, PostToolUse, Stop (JSON out).
# codex:  SessionStart, UserPromptSubmit (plain text out).
hook() {  # hook HARNESS EVENT
  local h=$1 ev=$2 input text name
  input=$(cat)
  [ -n "$ME" ] || { [ "$h" = claude ] && echo '{}'; return 0; }
  if [ "$ev" = session-start ] || [ ! -f "$BUS/agents/$ME.json" ]; then register "$h"; else seen; fi
  # Stop already continued once for mail: let it stop; the rest waits.
  if [ "$h:$ev" = claude:stop ] && [ "$(jq -r '.stop_hook_active // false' <<<"$input" 2>/dev/null)" = true ]; then
    echo '{}'; return 0
  fi
  shopt -s nullglob
  local fs=("$BUS/inbox/$ME/new"/*.json)
  if [ ${#fs[@]} -eq 0 ] || ! text=$(drain); then
    [ "$h" = claude ] && echo '{}'
    return 0
  fi
  case "$h:$ev" in
    claude:stop) jq -nc --arg r "$text" '{decision:"block", reason:$r}' ;;
    claude:*)
      case $ev in session-start) name=SessionStart ;; user-prompt) name=UserPromptSubmit ;; *) name=PostToolUse ;; esac
      jq -nc --arg n "$name" --arg c "$text" '{hookSpecificOutput:{hookEventName:$n, additionalContext:$c}}' ;;
    *) printf '%s\n' "$text" ;;
  esac
}

[ $# -gt 0 ] || { usage; exit 2; }
verb=$1; shift
case "$verb" in
  -h|--help|help) usage ;;
  whoami) printf '%s\t%s\t%s\n' "${ME:-?}" "${CORRAL_LABEL:-}" "${CORRAL_PANE:-}" ;;
  open)
    label= place=right from=${CORRAL_PANE:-} cmd= bounds=
    while [ $# -gt 0 ]; do
      case "$1" in
        --label) label=${2:-}; shift 2 ;;
        --right) place=right; shift ;;
        --below) place=below; shift ;;
        --tab) place=tab; shift ;;
        --float) place=float; shift ;;
        --bounds) bounds=${2:-}; place=float; shift 2 ;;
        --from) from=${2:-}; shift 2 ;;
        --) shift; cmd=$(printf '%q ' "$@"); break ;;
        *) die "open: unknown argument $1" ;;
      esac
    done
    if [ -n "$bounds" ]; then
      bj=$(jq -cn --arg b "$bounds" '$b | split(",") | map(tonumber) | select(length == 4)' 2>/dev/null)
      [ -n "$bj" ] || die "open: --bounds X,Y,W,H, fractions of the window (0.1,0.1,0.8,0.8)"
    else bj=null; fi
    call "$(jq -nc --arg l "$label" --arg p "$place" --arg f "$from" --arg c "$cmd" --argjson b "$bj" \
             '{verb:"open",label:$l,place:$p,from:$f,command:$c} + (if $b then {bounds:$b} else {} end)')" | jq -r '.pane' ;;
  ls|list) call '{"verb":"ls"}' | jq -r '.panes[] | "\(.id)\t\(.label)"' ;;
  send)
    [ $# -ge 2 ] || { usage; exit 2; }
    t=$1; shift; submit=false
    [ "$1" = --enter ] && { submit=true; shift; }
    call "$(jq -nc --arg t "$t" --arg x "$*" --argjson s "$submit" '{verb:"send",target:$t,text:$x,submit:$s}')" >/dev/null ;;
  key)
    [ $# -ge 2 ] || { usage; exit 2; }
    t=$1; shift
    keys=$(printf '%s\n' "$@")
    call "$(jq -nc --arg t "$t" --arg k "$keys" '{verb:"key",target:$t,keys:($k|split("\n")|map(select(. != "")))}')" >/dev/null ;;
  read|capture)
    [ $# -ge 1 ] || { usage; exit 2; }
    t=$1; shift; n=0
    [ "${1:-}" = -n ] && n=${2:-0}
    call "$(jq -nc --arg t "$t" --argjson n "$n" '{verb:"read",target:$t,lines:$n}')" | jq -r '.text' ;;
  edit)
    # The file is edited on the rex host, in its editor, in a float over
    # this pane; its text goes there and back through the broker. No
    # broker, no pane, several files or a big one: $EDITOR right here.
    local_ed() {
      ed=${CORRAL_EDITOR:-${EDITOR:-vi}}
      case "$ed" in *corral-edit*|*corral-pane*) ed=vi ;; esac
      exec $ed "$@"
    }
    [ $# -ge 1 ] || local_ed "$@"
    f=${!#}
    [ -n "${CORRAL_PANE:-}" ] && [ -d "$PANES/req" ] && [ -f "$f" ] || local_ed "$@"
    [ "$(wc -c < "$f")" -le 60000 ] || local_ed "$@"
    t=$(cat "$PANES/rep/.alive" 2>/dev/null || echo 0)
    [ $(( $(date +%s) - ${t%%.*} )) -lt 60 ] || local_ed "$@"
    pane=$(call "$(jq -nc --arg f "$CORRAL_PANE" --rawfile t "$f" --arg n "$(basename "$f")" \
                    '{verb:"edit",from:$f,text:$t,name:$n}')" 2>/dev/null | jq -r '.pane // empty')
    [ -n "$pane" ] || local_ed "$@"
    # Until the editor has quit: then its text replaces the file's. claude
    # and codex drop the edit on a non-zero exit: only when it is lost.
    fails=0
    while sleep 0.4; do
      if o=$(call "$(jq -nc --arg t "$pane" '{verb:"check",target:$t}')" 2>/dev/null); then
        fails=0
        [ "$(jq -r '.open' <<<"$o")" = true ] && continue
        if jq -e 'has("text")' <<<"$o" >/dev/null; then
          tmp=$(mktemp) || die "edit: mktemp failed; $f is unchanged"
          jq -j '.text' <<<"$o" > "$tmp" && cat "$tmp" > "$f" || { rm -f "$tmp"; die "edit: could not write $f"; }
          rm -f "$tmp"
        elif jq -e 'has("edit_error")' <<<"$o" >/dev/null; then
          die "edit: the edited text could not be read back ($(jq -r '.edit_error' <<<"$o")); $f is unchanged. The text is kept on the host: see panes/broker.log there"
        fi
        break
      else
        fails=$((fails + 1)); [ $fails -lt 10 ] || break
      fi
    done
    exit 0 ;;
  close)
    [ $# -eq 1 ] || { usage; exit 2; }
    call "$(jq -nc --arg t "$1" '{verb:"close",target:$t}')" >/dev/null ;;
  agents)
    shopt -s nullglob
    for f in "$BUS"/agents/*.json; do
      jq -r --arg s "$(date -r "$f" +%H:%M:%S)" '"\(.id)\t\(.label)\t\(.harness)\t\(.pane)\t\($s)"' "$f"
    done ;;
  msg)
    [ $# -ge 2 ] || { usage; exit 2; }
    need_me
    to=$(resolve "$1") || exit 1; shift
    [ "$to" != "$ME" ] || die "that is you"
    case "$to" in [A-Za-z0-9]*) ;; *) die "bad agent id $to" ;; esac
    mkdir -p "$BUS/inbox/$to/new" "$BUS/inbox/$to/cur" || die "cannot write to the bus"
    id=$(new_id)
    m=$(jq -nc --argjson v "$V" --arg id "$id" --arg f "$ME" --arg fl "${CORRAL_LABEL:-}" --arg to "$to" --arg b "$*" \
         --arg t "$(date -Is)" '{v:$v,id:$id,from:$f,from_label:$fl,to:$to,body:$b,sent_at:$t}')
    printf '%s' "$m" > "$BUS/inbox/$to/new/.$id.tmp" \
      && mv "$BUS/inbox/$to/new/.$id.tmp" "$BUS/inbox/$to/new/$id.json" || die "cannot write to the bus"
    printf '%s\n' "$m" >> "$BUS/log.jsonl"
    seen ;;
  inbox)
    need_me
    if [ "${1:-}" = --peek ]; then drain peek; else drain; fi || echo "(no unread messages)" ;;
  hook)
    [ $# -eq 2 ] || { usage; exit 2; }
    hook "$1" "$2" ;;
  *) usage; exit 2 ;;
esac
|}

(* $VISUAL in a cage with panes: one word, for tools that do not split it. *)
let edit_name = "corral-edit"

let edit_script =
  "#!/bin/bash\n# corral-edit: $VISUAL in this cage; see corral-pane --help (edit).\nexec "
  ^ Apptainer.bin_dir ^ "/" ^ client_name ^ " edit \"$@\"\n"

(* --- hook installation ------------------------------------------------------------------------- *)

let hook_entry ~harness ~event ?matcher () =
  `Assoc
    ((match matcher with Some m -> [ "matcher", `String m ] | None -> [])
    @ [ "hooks",
        `List
          [ `Assoc
              [ "type", `String "command";
                "command", `String (Printf.sprintf "%s/%s hook %s %s" Apptainer.bin_dir client_name harness event);
                "timeout", `Int 5 ] ] ])

(* Claude: loaded with --settings by the claude shim. *)
let claude_settings_path = Apptainer.claude_settings_path

let claude_settings =
  Yojson.Safe.pretty_to_string
    (`Assoc
      [ "hooks",
        `Assoc
          [ "SessionStart", `List [ hook_entry ~harness:"claude" ~event:"session-start" () ];
            "UserPromptSubmit", `List [ hook_entry ~harness:"claude" ~event:"user-prompt" () ];
            "PostToolUse", `List [ hook_entry ~harness:"claude" ~event:"post-tool" ~matcher:"*" () ];
            "Stop", `List [ hook_entry ~harness:"claude" ~event:"stop" () ] ] ])
  ^ "\n"

(* Codex: merged into $CODEX_HOME/hooks.json by init.sh. Only the events
   whose plain-text output codex adds to the context. *)
let codex_hooks =
  Yojson.Safe.pretty_to_string
    (`Assoc
      [ "hooks",
        `Assoc
          [ "SessionStart", `List [ hook_entry ~harness:"codex" ~event:"session-start" ~matcher:"startup" () ];
            "UserPromptSubmit", `List [ hook_entry ~harness:"codex" ~event:"user-prompt" () ] ] ])
  ^ "\n"
