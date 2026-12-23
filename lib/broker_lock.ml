(* See broker_lock.mli. *)

type t = { path : string; fd : Unix.file_descr; ino : int * int; who : string; mutable last : float }

let stale_after = 90.
let old_factor = 4.

(* Seconds that no clock change moves (Linux: time since boot). *)
let mono () =
  match open_in "/proc/uptime" with
  | exception Sys_error _ -> Unix.gettimeofday ()
  | ic ->
      let l = try input_line ic with End_of_file | Sys_error _ -> "" in
      close_in_noerr ic;
      (match float_of_string_opt (List.hd (String.split_on_char ' ' l)) with
       | Some t -> t
       | None -> Unix.gettimeofday ())

(* POSIX locks: closing any descriptor of a file drops the process's locks
   on it, so nothing here opens [path] again once the lock is held. *)

let id (st : Unix.stats) = (st.st_dev, st.st_ino)

(* First line "HOST PID JOB" (JOB "-" outside Slurm), then "beat EPOCH"
   or "stopped EPOCH". *)
let write t word =
  let text = Printf.sprintf "%s\n%s %.3f\n" t.who word (Unix.gettimeofday ()) in
  ignore (Unix.lseek t.fd 0 Unix.SEEK_SET);
  ignore (Unix.write_substring t.fd text 0 (String.length text));
  Unix.ftruncate t.fd (String.length text);
  (* Out to the server, where the other hosts read it. *)
  Unix.fsync t.fd

type hold = Ours | Unsure | Lost

let estale = 116 (* Linux; not in Unix.error: the server has deleted the file *)

(* The name first (another file there: replaced), then the write, which
   the server refuses (ESTALE) once the file is deleted, whatever this
   host still has cached. *)
let check t word =
  match Unix.stat t.path with
  | exception Unix.Unix_error (Unix.ENOENT, _, _) -> Lost
  | exception Unix.Unix_error _ -> Unsure
  | st when id st <> t.ino -> Lost
  | _ -> (
      match write t word with
      | () -> Ours
      | exception Unix.Unix_error (Unix.EUNKNOWNERR n, _, _) when n = estale -> Lost
      | exception Unix.Unix_error _ -> Unsure)

let keep ?(every = 5.) t =
  let now = mono () in
  if now -. t.last < every then Ours
  else
    let r = check t "beat" in
    if r = Ours then t.last <- now;
    r

let release t =
  ignore (check t "stopped");
  try Unix.close t.fd with Unix.Unix_error _ -> ()

let try_lock path =
  let fd = Unix.openfile path [ Unix.O_RDWR; Unix.O_CREAT; Unix.O_CLOEXEC ] 0o600 in
  match Unix.lockf fd Unix.F_TLOCK 0 with
  | () -> (
      let who =
        Printf.sprintf "%s %d %s" (Unix.gethostname ()) (Unix.getpid ())
          (Option.value (Sys.getenv_opt "SLURM_JOB_ID") ~default:"-")
      in
      let t = { path; fd; ino = id (Unix.fstat fd); who; last = mono () } in
      (* Not ours unless the first heartbeat is out and the name still
         leads to this file. *)
      match check t "beat" with
      | Ours -> Some t
      | Unsure | Lost -> Unix.close fd; None)
  | exception Unix.Unix_error ((Unix.EAGAIN | Unix.EACCES), _, _) -> Unix.close fd; None
  | exception e -> Unix.close fd; raise e

type record = Beat of string | Stop | Old

(* The file at [path] now: which one, and its record. An open, not a
   stat: NFS asks the server on open. None: it could not be read. *)
let look path =
  match Unix.openfile path [ Unix.O_RDONLY; Unix.O_CLOEXEC ] 0 with
  | exception Unix.Unix_error _ -> None
  | fd ->
      Fun.protect ~finally:(fun () -> try Unix.close fd with Unix.Unix_error _ -> ()) @@ fun () ->
      (match
         let b = Bytes.create 512 in
         let n = Unix.read fd b 0 512 in
         (id (Unix.fstat fd), Bytes.sub_string b 0 n)
       with
       | exception Unix.Unix_error _ -> None
       | ino, text ->
           let who, rest =
             match String.split_on_char '\n' text with w :: l :: _ -> (w, l) | [ w ] -> (w, "") | [] -> ("", "")
           in
           let r =
             match String.split_on_char ' ' rest with
             | [ "beat"; t ] -> Beat t
             | "stopped" :: _ -> Stop
             | _ -> Old
           in
           Some (ino, who, r))

let old_look = function
  | None -> None
  | Some f -> (
      match Unix.lstat f with
      | st -> Some (st.Unix.st_ino, st.st_mtime)
      | exception Unix.Unix_error _ -> None)

(* One replacement at a time, across hosts: the file is checked again and
   replaced under a second lock, so nobody deletes a lock that somebody
   else has just made. Held for an instant; its file is never deleted. *)
let replace ~path ~ino =
  let g = Unix.openfile (path ^ ".takeover") [ Unix.O_RDWR; Unix.O_CREAT; Unix.O_CLOEXEC ] 0o600 in
  Fun.protect ~finally:(fun () -> try Unix.close g with Unix.Unix_error _ -> ()) @@ fun () ->
  match Unix.lockf g Unix.F_TLOCK 0 with
  | exception Unix.Unix_error _ -> None
  | () -> (
      match look path with
      | Some (i, _, _) when i = ino -> (
          (* Deleted, not renamed: a stalled holder's next write then
             fails, whatever its host has cached. *)
          match Unix.unlink path with () -> try_lock path | exception Unix.Unix_error _ -> None)
      | _ -> None)

let acquire ?(stale_after = stale_after) ?(poll = 5.) ?old_beat ?(wait = false) ~log path =
  let said = ref false in
  let rec start () =
    match try_lock path with
    | Some t -> Some t
    | None -> watch (look path) (old_look old_beat) 0 (mono ())
  (* [seen], [old]: what was there at [since]; [moves]: how often the old
     brokers' file has been replaced since. *)
  and watch seen old moves since =
    Unix.sleepf poll;
    match try_lock path with
    | Some t -> Some t
    | None -> (
        let now = look path and old' = old_look old_beat in
        (* One change of the old file can be a stale cache catching up
           with what a dead broker did last; two are a live one. *)
        let moves = if old' <> None && old <> None && old' <> old then moves + 1 else moves in
        match (seen, now) with
        | Some (i, _, Beat a), Some (j, _, Beat b) when i = j && a <> b -> live ()
        | _ when moves >= 2 -> live ()
        | Some (i, who, r), Some (j, _, r') when i = j && r = r' ->
            let limit = match r with Beat _ -> stale_after | Stop | Old -> stale_after *. old_factor in
            if mono () -. since < limit then watch seen old' moves since
            else begin
              log
                (Printf.sprintf "no heartbeat for %.0f s: replacing the lock left by %s" limit
                   (if String.trim who = "" then "an older broker" else who));
              match replace ~path ~ino:i with
              | Some t -> Some t
              | None -> start ()
            end
        (* Unreadable, replaced, or its holder is stopping: not a sign of
           life, nor of death. Look afresh. *)
        | _ -> watch now old' 0 (mono ()))
  and live () =
    if not wait then None
    else begin
      if not !said then log "another broker is alive; standing by until it stops";
      said := true;
      start ()
    end
  in
  start ()

type state = Beating of float | Stopped | Unknown

let state ?old_beat path =
  let age t = Float.max 0. (Unix.gettimeofday () -. t) in
  let s =
    match look path with
    | Some (_, _, Beat t) -> (
        match float_of_string_opt t with Some t -> Beating (age t) | None -> Unknown)
    | Some (_, _, Stop) -> Stopped
    | _ -> Unknown
  in
  match (s, old_look old_beat) with
  | (Stopped | Beating _), Some (_, m) when age m < 60. -> Beating (age m)
  | _ -> s
