(* Rex panes and the agent bus. Design: docs/dev/panes.md.

   Two layers:
   - the bus, in the cage at /run/corral/bus: messages between agents,
     delivered by each harness's hooks (all in [client_script]);
   - panes: a broker on the user's rex host serves a few pane verbs over
     a file mailbox in /run/corral/panes, and rings a doorbell in idle
     panes that have mail.

   The broker types only into panes it opened itself, whose program is a
   shell in the cage; never into the user's panes. *)

let version = 1

(* --- paths --------------------------------------------------------------- *)

(* In the cage. /run/corral is $S/run on the host. *)
let cage_dir = Apptainer.run_dir ^ "/panes"
let cage_bus = Apptainer.run_dir ^ "/bus"

(* On the host, under the session dir [s]. [run_dir] is what the cage sees;
   [host_dir] is the broker's own, never mounted in the cage. *)
let run_dir ~s = s ^ "/run/panes"
let req_dir ~s = run_dir ~s ^ "/req"
let rep_dir ~s = run_dir ~s ^ "/rep"
let alive_file ~s = run_dir ~s ^ "/broker.alive"
let bus_dir ~s = s ^ "/run/bus"
let host_dir ~s = s ^ "/panes"
let state_file ~s = host_dir ~s ^ "/state.json"
let lock_file ~s = host_dir ~s ^ "/broker.lock"
let log_file ~s = host_dir ~s ^ "/broker.log"

let client_name = "corral-pane"

(* --- validation ------------------------------------------------------------ *)

let is_alnum c = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')

(* An id or label: starts with a letter or digit, so it can never read as
   a flag. *)
let is_name ?(max = 80) s =
  String.length s > 0 && String.length s <= max && is_alnum s.[0]
  && String.for_all (fun c -> is_alnum c || c = '-' || c = '_' || c = '.' || c = ':') s

let is_key s =
  String.length s > 0 && String.length s <= 24 && is_alnum s.[0]
  && String.for_all (fun c -> is_alnum c || c = '+' || c = '-' || c = '_' || c = '[' || c = ']') s

let max_request = 80 * 1024
let max_text = 64 * 1024
let max_command = 4096
let max_age = 60.

(* --- requests ---------------------------------------------------------------- *)

type place = Right | Below | Tab

type request =
  | Open of { label : string option; place : place; from : string option; command : string option }
  | List
  | Send of { target : string; text : string; submit : bool }
  | Key of { target : string; keys : string list }
  | Read of { target : string; lines : int option }
  | Close of { target : string }

let request_of_json (j : Yojson.Safe.t) : (string * request, string) result =
  let field k = match j with `Assoc l -> List.assoc_opt k l | _ -> None in
  let str k = match field k with Some (`String s) -> Some s | _ -> None in
  let ( let* ) = Result.bind in
  let opt_name what k =
    match str k with
    | None | Some "" -> Ok None
    | Some v when is_name ~max:80 v -> Ok (Some v)
    | Some _ -> Error (what ^ ": a letter or digit, then letters, digits, - _ . :")
  in
  let target () =
    match str "target" with
    | Some t when is_name t -> Ok t
    | Some _ -> Error "target: a pane id or label"
    | None -> Error "target missing"
  in
  let* () =
    match field "v" with
    | Some (`Int v) when v = version -> Ok ()
    | Some (`Int v) -> Error (Printf.sprintf "protocol version %d; this broker speaks %d" v version)
    | _ -> Error "v missing"
  in
  let* id =
    match str "id" with
    | Some i when is_name ~max:64 i -> Ok i
    | _ -> Error "id missing"
  in
  let* r =
    match str "verb" with
    | Some "open" ->
        let* label =
          match str "label" with
          | None | Some "" -> Ok None
          | Some v when is_name ~max:40 v -> Ok (Some v)
          | Some _ -> Error "label: a letter or digit, then letters, digits, - _ . : (at most 40)"
        in
        let* from = opt_name "from" "from" in
        let* place =
          match str "place" with
          | None | Some "" | Some "right" -> Ok Right
          | Some "below" -> Ok Below
          | Some "tab" -> Ok Tab
          | Some p -> Error ("place: right, below or tab, not " ^ p)
        in
        let* command =
          match str "command" with
          | None | Some "" -> Ok None
          | Some c when String.length c <= max_command -> Ok (Some c)
          | Some _ -> Error "command: at most 4 KiB"
        in
        Ok (Open { label; place; from; command })
    | Some "ls" -> Ok List
    | Some "send" ->
        let* target = target () in
        let* text =
          match str "text" with
          | Some t when String.length t <= max_text -> Ok t
          | Some _ -> Error "text: at most 64 KiB"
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
    | Some v -> Error ("unknown verb " ^ v)
    | None -> Error "verb missing"
  in
  Ok (id, r)

(* --- what the broker runs ------------------------------------------------------ *)

let q = Filename.quote

(* The program of a pane: a login shell in the cage, in the job, told its
   own pane id ($REX_BLOCK, which rex sets) and label. Run with
   --shell=none, so the pane closes when it ends. *)
let pane_script ~jobid ~instance ~label ~command =
  let inner =
    match command with
    | None -> "/bin/bash -l"
    | Some c -> "/bin/bash -l -c " ^ q (c ^ "\nexec /bin/bash -l")
  in
  Printf.sprintf
    "exec srun --overlap --jobid %s --pty apptainer exec --cleanenv \
     --env \"CORRAL_PANE=$REX_BLOCK\" %s${COLORTERM:+--env COLORTERM=\"$COLORTERM\"} \
     --pwd /work %s %s"
    (q jobid)
    (match label with Some l -> "--env " ^ q ("CORRAL_LABEL=" ^ l) ^ " " | None -> "")
    (q ("instance://" ^ instance))
    inner

(* rex argv, without the leading "rex". *)
let open_args ~jobid ~instance ~anchor ~session ~label ~place ~command =
  let where =
    match (place, anchor) with
    | Tab, _ | _, None -> [ "run"; "-s"; session ]
    | Right, Some a -> [ "split"; "-b"; a; "--split"; "right" ]
    | Below, Some a -> [ "split"; "-b"; a; "--split"; "below" ]
  in
  where
  @ [ "--focus=false"; "--shell=none"; "--json" ]
  @ (match label with Some l -> [ "--label"; l ] | None -> [])
  @ [ "--"; "sh"; "-c"; pane_script ~jobid ~instance ~label ~command ]

let send_args ~block ~text = [ "send"; "-b"; block; "--"; text ]
let key_args ~block ~keys = [ "send-key"; "-b"; block; "--" ] @ keys

(* --- the doorbell ----------------------------------------------------------------- *)

let sanitize ?(max = 40) s =
  let b = Buffer.create (String.length s) in
  String.iter (fun c -> if Buffer.length b < max && c >= ' ' && c <= '~' then Buffer.add_char b c) s;
  Buffer.contents b

let doorbell_line ~count ~senders =
  let senders = List.filter (( <> ) "") (List.sort_uniq compare (List.map (fun s -> sanitize s) senders)) in
  let from =
    match senders with
    | [] -> ""
    | l when List.length l <= 3 -> " from " ^ String.concat ", " l
    | l ->
        Printf.sprintf " from %s and %d more"
          (String.concat ", " (List.filteri (fun i _ -> i < 2) l))
          (List.length l - 2)
  in
  Printf.sprintf "[corral] %d new message%s%s. They are in your context; if not, run corral-pane inbox."
    count (if count = 1 then "" else "s") from

(* program_status records -> the state a doorbell cares about. blocked
   and working win over the rest, as in agentbus. *)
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
  else if List.exists (fun s -> s = "idle" || s = "done") states then `Idle
  else `Unknown

(* --- reading files the cage wrote --------------------------------------------------- *)

(* A regular file of ours, not a link, at most [max] bytes, younger than
   [max_age] seconds when given. *)
let read_untrusted ?max_age:age ~max path =
  (* No O_NOFOLLOW in Unix: lstat the name, open it, and check that the
     open file is the same inode, so a link swapped in between is caught. *)
  match Unix.lstat path with
  | exception Unix.Unix_error _ -> Error "unreadable"
  | lst when lst.st_kind <> Unix.S_REG -> Error "not a regular file"
  | lst -> (
  match Unix.openfile path [ Unix.O_RDONLY; Unix.O_NONBLOCK; Unix.O_CLOEXEC ] 0 with
  | exception Unix.Unix_error _ -> Error "unreadable"
  | fd ->
      Fun.protect ~finally:(fun () -> Unix.close fd) @@ fun () ->
      let st = Unix.fstat fd in
      if st.st_kind <> Unix.S_REG || st.st_ino <> lst.st_ino || st.st_dev <> lst.st_dev then
        Error "not a regular file"
      else if st.st_uid <> Unix.getuid () then Error "not ours"
      else if st.st_size > max then Error "too large"
      else if (match age with Some a -> Unix.gettimeofday () -. st.st_mtime > a | None -> false) then Error "stale"
      else begin
        let buf = Bytes.create st.st_size in
        let rec go off =
          if off < st.st_size then
            let n = Unix.read fd buf off (st.st_size - off) in
            if n = 0 then off else go (off + n)
          else off
        in
        let n = go 0 in
        Ok (Bytes.sub_string buf 0 n)
      end)

let write_atomic ~dir ~name text =
  let tmp = Filename.concat dir ("." ^ name ^ ".tmp") in
  Util.write_file ~perm:0o600 tmp text;
  Unix.rename tmp (Filename.concat dir name)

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

(* Block ids rex still has in [session]. None: rex did not answer. *)
let live_blocks ~session =
  match rex_json [ "block"; "ls"; "-s"; session; "--json" ] with
  | Error _ -> None
  | Ok j -> (
      match assoc "blocks" j with
      | Some (`List bs) ->
          Some (List.filter_map (fun b -> match assoc "block_id" b with Some (`String id) -> Some id | _ -> None) bs)
      | _ -> None)

(* [argv] is an srun into [jobid]. *)
let is_srun_into ~jobid argv =
  (match argv with a :: _ -> Filename.basename a = "srun" | [] -> false)
  &&
  let rec has = function "--jobid" :: j :: _ when j = jobid -> true | _ :: r -> has r | [] -> false in
  has argv

(* Is [block]'s foreground process our srun into [jobid]? The broker runs
   where rex does, so /proc tells. *)
let is_ours ~jobid ~block =
  match rex_json [ "block"; "call"; "-b"; block; "process" ] with
  | Error _ -> false
  | Ok j -> (
      match Option.bind (assoc "foreground" j) (assoc "pid") with
      | Some (`Int pid) -> (
          match Util.read_proc_opt (Printf.sprintf "/proc/%d/cmdline" pid) with
          | Some c -> is_srun_into ~jobid (List.filter (( <> ) "") (String.split_on_char '\000' c))
          | None -> false)
      | _ -> false)

(* --- broker state (host only) ----------------------------------------------------------- *)

type pane = { id : string; label : string; created : float }

let state_to_json panes =
  `Assoc
    [ "panes",
      `List
        (List.map
           (fun p -> `Assoc [ "id", `String p.id; "label", `String p.label; "created", `Float p.created ])
           panes) ]

let state_of_json j =
  match assoc "panes" j with
  | Some (`List ps) ->
      List.filter_map
        (fun p ->
          match (assoc "id" p, assoc "label" p) with
          | Some (`String id), Some (`String label) ->
              let created = match assoc "created" p with Some (`Float f) -> f | _ -> 0. in
              Some { id; label; created }
          | _ -> None)
        ps
  | _ -> []

(* --- the broker ---------------------------------------------------------------------------- *)

type config = {
  s : string;
  jobid : string;
  instance : string;
  home_pane : string;
  max_panes : int;
}

let ok fields = Yojson.Safe.to_string (`Assoc (("ok", `Bool true) :: fields))
let err e = Yojson.Safe.to_string (`Assoc [ "ok", `Bool false; "error", `String e ])

let log fmt =
  Printf.ksprintf
    (fun m ->
      let t = Unix.localtime (Unix.time ()) in
      Printf.eprintf "%02d:%02d:%02d %s\n%!" t.tm_hour t.tm_min t.tm_sec m)
    fmt

let list_dir d = try Array.to_list (Sys.readdir d) with Sys_error _ -> []
let visible names = List.sort compare (List.filter (fun n -> n <> "" && n.[0] <> '.') names)

let job_alive jobid =
  match
    Util.subprocess_capture_stdout ~stdin_dev_null:true ~stderr_dev_null:true ~prog:"squeue"
      ~args:[| "squeue"; "-h"; "-j"; jobid; "-o"; "%T" |] ()
  with
  | Unix.WEXITED 0, out -> String.trim out <> ""
  | _ -> true (* squeue unreachable: keep going *)

(* Take the session's broker lock, or None when another broker holds it. *)
let take_lock ~s =
  Util.mkdir_p ~perm:0o700 (host_dir ~s);
  let fd = Unix.openfile (lock_file ~s) [ Unix.O_RDWR; Unix.O_CREAT; Unix.O_CLOEXEC ] 0o600 in
  match Unix.lockf fd Unix.F_TLOCK 0 with
  | () ->
      let me = Printf.sprintf "%s %d\n" (Unix.gethostname ()) (Unix.getpid ()) in
      Unix.ftruncate fd 0;
      ignore (Unix.write_substring fd me 0 (String.length me));
      Some fd
  | exception Unix.Unix_error _ -> Unix.close fd; None

let broker (c : config) =
  let s = c.s in
  (match take_lock ~s with Some _ -> () | None -> log "another broker holds %s" (lock_file ~s); exit 0);
  List.iter (fun d -> Util.mkdir_p ~perm:0o700 d) [ req_dir ~s; rep_dir ~s ];
  let session =
    match rex_json [ "block"; "inspect"; c.home_pane; "--json" ] with
    | Ok j -> (match assoc "session_id" j with Some (`String sid) -> sid | _ -> c.home_pane)
    | Error _ -> c.home_pane
  in
  log "broker: job %s, instance %s, home pane %s, session %s" c.jobid c.instance c.home_pane session;
  (* Panes from before a restart: only those still ours. *)
  let panes =
    ref
      (match Util.read_file_opt (state_file ~s) with
       | Some t -> (
           try List.filter (fun p -> is_ours ~jobid:c.jobid ~block:p.id) (state_of_json (Yojson.Safe.from_string t))
           with _ -> [])
       | None -> [])
  in
  let save () = Util.write_file ~perm:0o600 (state_file ~s) (Yojson.Safe.to_string (state_to_json !panes)) in
  save ();
  let prune () =
    match live_blocks ~session with
    | None -> ()
    | Some live ->
        let before = List.length !panes in
        panes := List.filter (fun p -> List.mem p.id live) !panes;
        if List.length !panes <> before then save ()
  in
  let find t =
    match List.find_opt (fun p -> p.id = t) !panes with
    | Some p -> Ok p
    | None -> (
        match List.filter (fun p -> p.label = t) !panes with
        | [ p ] -> Ok p
        | [] -> Error (Printf.sprintf "no pane %s that corral-pane opened (see corral-pane ls)" t)
        | _ -> Error (Printf.sprintf "label %s names several panes; use its id" t))
  in
  (* Every keystroke: only into a pane whose foreground is still our srun. *)
  let guarded t f =
    match find t with
    | Error e -> err e
    | Ok p ->
        if is_ours ~jobid:c.jobid ~block:p.id then f p
        else err ("pane " ^ p.id ^ " is no longer a shell in this cage")
  in
  let handle = function
    | List ->
        prune ();
        ok [ "panes", `List (List.map (fun p -> `Assoc [ "id", `String p.id; "label", `String p.label ]) !panes) ]
    | Open { label; place; from; command } -> (
        prune ();
        if List.length !panes >= c.max_panes then
          err (Printf.sprintf "at most %d panes (apptainer.panes.maxPanes)" c.max_panes)
        else if match label with Some l -> List.exists (fun p -> p.label = l) !panes | None -> false then
          err "label already in use"
        else
          let anchor =
            match from with
            | None -> Ok (Some c.home_pane)
            | Some f when f = c.home_pane -> Ok (Some c.home_pane)
            | Some f -> Result.map (fun p -> Some p.id) (find f)
          in
          match anchor with
          | Error e -> err e
          | Ok anchor -> (
              let run anchor =
                rex_json (open_args ~jobid:c.jobid ~instance:c.instance ~anchor ~session ~label ~place ~command)
              in
              (* The anchor may be gone: then a tab in the session. *)
              let r = match run anchor with Error _ when anchor <> None && place <> Tab -> run None | r -> r in
              match Result.map (assoc "block_ids") r with
              | Ok (Some (`List (`String id :: _))) ->
                  let label = Option.value label ~default:"" in
                  panes := !panes @ [ { id; label; created = Unix.gettimeofday () } ];
                  save ();
                  log "opened %s %s" id label;
                  ok [ "id", `String id; "label", `String label ]
              | Ok _ -> err "rex gave no pane id"
              | Error e -> err e))
    | Send { target; text; submit } ->
        guarded target (fun p ->
            match rex (send_args ~block:p.id ~text) with
            | Error e -> err e
            | Ok _ when not submit -> ok []
            | Ok _ -> (
                (* Let a TUI take the text as a paste before Enter. *)
                Unix.sleepf 0.3;
                match rex (key_args ~block:p.id ~keys:[ "enter" ]) with Ok _ -> ok [] | Error e -> err e))
    | Key { target; keys } ->
        guarded target (fun p -> match rex (key_args ~block:p.id ~keys) with Ok _ -> ok [] | Error e -> err e)
    | Read { target; lines } -> (
        match find target with
        | Error e -> err e
        | Ok p -> (
            match rex [ "capture"; "-b"; p.id; "--trim"; "--unwrap" ] with
            | Error e -> err e
            | Ok text ->
                let text =
                  match lines with
                  | None -> text
                  | Some n ->
                      let ls = String.split_on_char '\n' text in
                      let k = List.length ls in
                      String.concat "\n" (List.filteri (fun i _ -> i >= k - n) ls)
                in
                ok [ "text", `String text ]))
    | Close { target } -> (
        match find target with
        | Error e -> err e
        | Ok p -> (
            match rex [ "block"; "close"; p.id ] with
            | Ok _ ->
                panes := List.filter (fun x -> x.id <> p.id) !panes;
                save ();
                ok []
            | Error e -> err e))
  in
  (* One pass over req/: answer each request, oldest first. A reply goes
     to rep/<id>.json, where <id> must be the request's own file name. *)
  let serve () =
    List.iter
      (fun name ->
        let path = Filename.concat (req_dir ~s) name in
        let body = read_untrusted ~max_age ~max:max_request path in
        (try Sys.remove path with Sys_error _ -> ());
        let reply_to, answer =
          match body with
          | Error e -> (None, err e)
          | Ok text -> (
              match Yojson.Safe.from_string text with
              | exception _ -> (None, err "bad JSON")
              | j -> (
                  match request_of_json j with
                  | Error e -> ((match assoc "id" j with Some (`String i) when is_name ~max:64 i -> Some i | _ -> None), err e)
                  | Ok (id, r) -> (Some id, handle r)))
        in
        match reply_to with
        | Some id when Filename.chop_suffix_opt ~suffix:".json" name = Some id ->
            (try write_atomic ~dir:(rep_dir ~s) ~name:(id ^ ".json") answer with _ -> ())
        | _ -> log "dropped %s: %s" name answer)
      (visible (list_dir (req_dir ~s)))
  in
  let sweep_replies () =
    List.iter
      (fun n ->
        let p = Filename.concat (rep_dir ~s) n in
        match Unix.lstat p with
        | st when Unix.gettimeofday () -. st.st_mtime > max_age -> (try Sys.remove p with Sys_error _ -> ())
        | _ -> ()
        | exception Unix.Unix_error _ -> ())
      (list_dir (rep_dir ~s))
  in
  (* Doorbells: the newest message rung, per pane. *)
  let rung : (string, string) Hashtbl.t = Hashtbl.create 8 in
  let doorbells () =
    List.iter
      (fun p ->
        let dir = Printf.sprintf "%s/inbox/%s/new" (bus_dir ~s) p.id in
        let msgs = visible (list_dir dir) in
        match List.rev msgs with
        | [] -> ()
        | newest :: _ when Hashtbl.find_opt rung p.id = Some newest -> ()
        | newest :: _ -> (
            match Result.map pane_state (rex_json [ "block"; "call"; "-b"; p.id; "program_status" ]) with
            | Ok `Idle when is_ours ~jobid:c.jobid ~block:p.id ->
                let senders =
                  List.filter_map
                    (fun n ->
                      match read_untrusted ~max:max_request (Filename.concat dir n) with
                      | Error _ -> None
                      | Ok t -> (
                          match Yojson.Safe.from_string t with
                          | exception _ -> None
                          | j -> (
                              match (assoc "from_label" j, assoc "from" j) with
                              | Some (`String l), _ when l <> "" -> Some l
                              | _, Some (`String f) -> Some f
                              | _ -> None)))
                    msgs
                in
                let line = doorbell_line ~count:(List.length msgs) ~senders in
                (match rex (send_args ~block:p.id ~text:line) with
                 | Ok _ ->
                     Unix.sleepf 0.3;
                     ignore (rex (key_args ~block:p.id ~keys:[ "enter" ]));
                     log "doorbell %s: %d" p.id (List.length msgs)
                 | Error e -> log "doorbell %s: %s" p.id e);
                Hashtbl.replace rung p.id newest
            | _ -> ()))
      !panes
  in
  let stop = ref false in
  Sys.set_signal Sys.sigterm (Sys.Signal_handle (fun _ -> stop := true));
  Sys.set_signal Sys.sigint (Sys.Signal_handle (fun _ -> stop := true));
  Sys.set_signal Sys.sighup Sys.Signal_ignore;
  let tick = ref 0 in
  while not !stop do
    (try
       if !tick mod 5 = 0 then
         write_atomic ~dir:(run_dir ~s) ~name:"broker.alive" (Printf.sprintf "%.0f" (Unix.gettimeofday ()));
       serve ();
       if !tick mod 5 = 0 then doorbells ();
       if !tick mod 150 = 149 then begin
         sweep_replies ();
         if not (job_alive c.jobid) then (log "job %s ended" c.jobid; stop := true)
       end
     with e -> log "error: %s" (Printexc.to_string e));
    incr tick;
    if not !stop then try Unix.sleepf 0.2 with Unix.Unix_error (Unix.EINTR, _, _) -> ()
  done;
  (try Sys.remove (alive_file ~s) with Sys_error _ -> ());
  log "broker: stopped"

(* --- the client: /etc/corral/bin/corral-pane -------------------------------------------------- *)

let client_script =
  {|#!/bin/bash
# corral-pane: rex panes and messages between agents in this cage.
# Generated by corral (docs/dev/panes.md); re-run the launcher, do not edit.
set -uo pipefail
PANES=${CORRAL_PANES_DIR:-|} ^ cage_dir ^ {|}
BUS=${CORRAL_BUS_DIR:-|} ^ cage_bus ^ {|}
command -v jq >/dev/null || { echo "corral-pane: needs jq in the image" >&2; exit 1; }
V=|} ^ string_of_int version ^ {|
ME=${CORRAL_AGENT:-${CORRAL_PANE:-sh-$PPID}}

usage() {
  cat <<'EOF'
corral-pane: rex panes for this cage, and messages between its agents.

Panes (each a new login shell in this cage, at /work, shown in rex):
  corral-pane open [--label L] [--right|--below|--tab] [--from P] [-- CMD...]
                                  open a pane; CMD runs first, then a shell
                                  stays. Prints the pane id.
  corral-pane ls                  the panes you opened
  corral-pane read P [-n LINES]   P's screen and scrollback
  corral-pane send P [--enter] TEXT...
                                  type TEXT into P (--enter: then press Enter)
  corral-pane key P KEY...        press keys: enter, ctrl+c, escape, up, ...
  corral-pane close P

Messages (between agents running claude or codex anywhere in this cage):
  corral-pane agents              agents on the bus (id, label, harness)
  corral-pane msg TO TEXT...      send TEXT to agent TO (id or label)
  corral-pane inbox [--peek]      print your unread messages (--peek: leave
                                  them unread)
  corral-pane whoami              your bus id and label

P is a pane id or the label given to open; TO is an agent id or label.
EOF
}
die() { echo "corral-pane: $*" >&2; exit 1; }
new_id() { printf '%s-%s%s' "$(date +%s%N)" "$RANDOM" "$RANDOM"; }

# --- panes: one request file, one reply file ---------------------------------
call() {
  local id body rep i t
  [ -d "$PANES/req" ] || die "no pane broker for this cage (needs apptainer.panes.enable and a corral apptainer shell started from rex)"
  t=$(cat "$PANES/broker.alive" 2>/dev/null || echo 0); t=${t%%.*}
  [ $(( $(date +%s) - ${t:-0} )) -lt 15 ] || die "the pane broker is not running (start a corral apptainer shell from rex)"
  id=$(new_id)
  body=$(jq -c --argjson v "$V" --arg id "$id" '. + {v:$v, id:$id}' <<<"$1") || die "bad request"
  printf '%s' "$body" > "$PANES/req/.$id.tmp" && mv "$PANES/req/.$id.tmp" "$PANES/req/$id.json" || die "cannot write a request"
  rep="$PANES/rep/$id.json"
  # List the directory: NFS caches a failed lookup of one name ([ -f ])
  # for up to a minute on the cage's node, but re-reads a listing.
  shopt -s nullglob
  local got
  for i in $(seq 300); do
    got=("$PANES"/rep/"$id".json*)
    if [ ${#got[@]} -gt 0 ] && [ -f "$rep" ]; then
      body=$(cat "$rep"); rm -f "$rep"
      [ "$(jq -r '.ok' <<<"$body")" = true ] || die "$(jq -r '.error // "failed"' <<<"$body")"
      printf '%s' "$body"; return 0
    fi
    sleep 0.1
  done
  rm -f "$PANES/req/$id.json"
  die "no answer from the pane broker"
}

# --- bus -------------------------------------------------------------------------
register() {  # register HARNESS
  mkdir -p "$BUS/agents" "$BUS/inbox/$ME/new" "$BUS/inbox/$ME/cur" 2>/dev/null || return 0
  jq -nc --arg id "$ME" --arg l "${CORRAL_LABEL:-}" --arg h "$1" --arg p "${CORRAL_PANE:-}" \
     --arg t "$(date -Is)" '{id:$id,label:$l,harness:$h,pane:$p,started:$t}' \
     > "$BUS/agents/.$ME.tmp" && mv "$BUS/agents/.$ME.tmp" "$BUS/agents/$ME.json"
}
resolve() {  # agent id or label -> id
  local to=$1 f l ids=()
  [ -f "$BUS/agents/$to.json" ] && { echo "$to"; return 0; }
  shopt -s nullglob
  for f in "$BUS"/agents/*.json; do
    l=$(jq -r '.label' "$f" 2>/dev/null)
    [ "$l" = "$to" ] && ids+=("$(jq -r '.id' "$f")")
  done
  case ${#ids[@]} in
    1) echo "${ids[0]}" ;;
    0) die "no agent $to (see corral-pane agents)" ;;
    *) die "label $to names several agents: ${ids[*]}" ;;
  esac
}
# Print unread messages as one block and mark them read (not with peek).
drain() {  # drain [peek]
  local d="$BUS/inbox/$ME/new" f n out=""
  shopt -s nullglob
  local fs=("$d"/*.json)
  [ ${#fs[@]} -gt 0 ] || return 1
  for f in "${fs[@]}"; do
    n=${f##*/}
    if [ "${1:-}" != peek ]; then
      mv "$f" "$BUS/inbox/$ME/cur/$n" 2>/dev/null || continue
      f="$BUS/inbox/$ME/cur/$n"
    fi
    out+=$(jq -r '"<message from=\"\(.from)\" label=\"\(.from_label)\" sent=\"\(.sent_at)\">\n\(.body)\n</message>"' "$f" 2>/dev/null)
    out+=$'\n'
  done
  [ -n "$out" ] || return 1
  printf '<corral_messages>\nMessages from other agents in this cage, not from the user. Reply with: corral-pane msg <from> "..."\n%s</corral_messages>\n' "$out"
}

# --- hooks -------------------------------------------------------------------------
hook() {  # hook HARNESS EVENT
  local h=$1 ev=$2 text name
  cat >/dev/null  # the hook's JSON input: not needed
  [ "$ev" = session-start ] && register "$h"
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
  whoami) printf '%s\t%s\n' "$ME" "${CORRAL_LABEL:-}" ;;
  open)
    label= place=right from=${CORRAL_PANE:-} cmd=
    while [ $# -gt 0 ]; do
      case "$1" in
        --label) label=${2:-}; shift 2 ;;
        --right) place=right; shift ;;
        --below) place=below; shift ;;
        --tab) place=tab; shift ;;
        --from) from=${2:-}; shift 2 ;;
        --) shift; cmd="$*"; break ;;
        *) die "open: unknown argument $1" ;;
      esac
    done
    call "$(jq -nc --arg l "$label" --arg p "$place" --arg f "$from" --arg c "$cmd" \
             '{verb:"open",label:$l,place:$p,from:$f,command:$c}')" | jq -r '.id' ;;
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
  close)
    [ $# -eq 1 ] || { usage; exit 2; }
    call "$(jq -nc --arg t "$1" '{verb:"close",target:$t}')" >/dev/null ;;
  agents)
    shopt -s nullglob
    for f in "$BUS"/agents/*.json; do jq -r '"\(.id)\t\(.label)\t\(.harness)"' "$f"; done ;;
  msg)
    [ $# -ge 2 ] || { usage; exit 2; }
    to=$(resolve "$1") || exit 1; shift
    [ "$to" != "$ME" ] || die "that is you"
    mkdir -p "$BUS/inbox/$to/new" "$BUS/inbox/$to/cur" || die "cannot write to the bus"
    id=$(new_id)
    m=$(jq -nc --arg id "$id" --arg f "$ME" --arg fl "${CORRAL_LABEL:-}" --arg to "$to" --arg b "$*" \
         --arg t "$(date -Is)" '{v:1,id:$id,from:$f,from_label:$fl,to:$to,body:$b,sent_at:$t}')
    printf '%s' "$m" > "$BUS/inbox/$to/new/.$id.tmp" \
      && mv "$BUS/inbox/$to/new/.$id.tmp" "$BUS/inbox/$to/new/$id.json" || die "cannot write to the bus"
    printf '%s\n' "$m" >> "$BUS/log.jsonl" ;;
  inbox)
    if [ "${1:-}" = --peek ]; then drain peek; else drain; fi || echo "(no unread messages)" ;;
  hook)
    [ $# -eq 2 ] || { usage; exit 2; }
    hook "$1" "$2" ;;
  *) usage; exit 2 ;;
esac
|}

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

(* Codex: $CODEX_HOME/hooks.json, written by init.sh. *)
let codex_hooks =
  Yojson.Safe.pretty_to_string
    (`Assoc
      [ "hooks",
        `Assoc
          [ "SessionStart", `List [ hook_entry ~harness:"codex" ~event:"session-start" ~matcher:"startup" () ];
            "UserPromptSubmit", `List [ hook_entry ~harness:"codex" ~event:"user-prompt" () ];
            "PreToolUse", `List [ hook_entry ~harness:"codex" ~event:"pre-tool" ~matcher:"*" () ];
            "Stop", `List [ hook_entry ~harness:"codex" ~event:"stop" () ] ] ])
  ^ "\n"
