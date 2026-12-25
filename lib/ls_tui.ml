(* `corral ls` on a terminal: a live table of every session, microVM and
   container alike, with keys to open a shell, stop or read the log. In
   the manner of slurm-monitor. See ls_tui.mli. *)

type target = Vm of string | Cage_session of Cage.t

type row = {
  target : target;
  backend : string;
  project : string;
  session : string;
  state : string;
  where_ : string;
  left : string;
  elapsed : string;
  cpus : string;
  mem : string;
  live : bool;
  dir : string option;
}

let rows_of ~vms ~cages =
  let cage_rows =
    List.map
      (fun ((c : Cage.t), (st : Cage.status)) ->
        { target = Cage_session c;
          backend = Cage.backend_name c.backend;
          project = Filename.basename c.project;
          session = Option.value c.session ~default:"-";
          state = st.state;
          where_ =
            (match c.backend with
             | Cage.Apptainer ->
                 (match c.job_id with Some j -> j | None -> "-")
                 ^ (match c.node with Some n when Cage.live st -> "@" ^ n | _ -> "")
             | Cage.Docker -> c.instance);
          left = st.time_left; elapsed = st.elapsed; cpus = st.cpus; mem = st.mem;
          live = Cage.live st; dir = Some c.project })
      cages
  in
  let vm_rows =
    List.map
      (fun (v : Ls.vm_row) ->
        { target = Vm v.vm_id; backend = "microvm"; project = v.vm_project; session = v.vm_id;
          state = String.uppercase_ascii v.vm_state; where_ = "-"; left = "-"; elapsed = v.vm_up;
          cpus = "-"; mem = "-"; live = v.vm_live; dir = v.vm_project_dir })
      vms
  in
  (* Live first; within each group, as found. *)
  let all = cage_rows @ vm_rows in
  List.filter (fun r -> r.live) all @ List.filter (fun r -> not r.live) all

(* --- rendering (pure) ------------------------------------------------ *)

let sgr code s = "\027[" ^ code ^ "m" ^ s ^ "\027[0m"

(* slurm-monitor's palette (xterm-256 colours). *)
type style = { fg : int option; bg : int option; bold : bool }

let style ?fg ?bg ?(bold = false) () = { fg; bg; bold }

let paint st s =
  let codes =
    (if st.bold then [ "1" ] else [])
    @ (match st.fg with Some c -> [ "38;5;" ^ string_of_int c ] | None -> [])
    @ match st.bg with Some c -> [ "48;5;" ^ string_of_int c ] | None -> []
  in
  if codes = [] then s else sgr (String.concat ";" codes) s

let title_st = style ~fg:215 ~bold:true ()
let count_st = style ~fg:117 ()
let dim_st = style ~fg:243 ()
let key_st = style ~fg:215 ~bold:true ()
let warn_st = style ~fg:214 ()
let danger_st = style ~fg:203 ~bold:true ()
let header_st = style ~fg:230 ~bg:236 ~bold:true ()
let even_st = style ~fg:254 ()
let odd_st = style ~fg:250 ~bg:234 ()
let selected_st = style ~fg:230 ~bg:62 ()
let ended_header_st = style ~fg:243 ~bg:235 ~bold:true ()
let ended_st = style ~fg:243 ()
let ended_alt_st = style ~fg:240 ~bg:233 ()
let ended_selected_st = style ~fg:254 ~bg:238 ()

let state_colour = function
  | "RUNNING" -> 114
  | "PENDING" | "BOOTING" | "BUILDING" -> 221
  | "COMPLETING" | "CONFIGURING" | "DETACHED" -> 75
  | "ENDED" | "STOPPED" | "EXITED" -> 243
  | _ -> 203

let fit w s =
  let n = String.length s in
  if n <= w then s ^ String.make (w - n) ' '
  else if w <= 1 then String.sub s 0 w
  else String.sub s 0 (w - 1) ^ "~"

let all_columns =
  [ ("BACKEND", 9, fun r -> r.backend);
    ("PROJECT", 24, fun r -> r.project);
    ("SESSION", 16, fun r -> r.session);
    ("STATE", 11, fun r -> r.state);
    ("JOB/WHERE", 24, fun r -> r.where_);
    ("LEFT", 11, fun r -> r.left);
    ("ELAPSED", 11, fun r -> r.elapsed);
    ("CPUS", 5, fun r -> r.cpus);
    ("MEM", 8, fun r -> r.mem) ]

(* The plain table keeps fixed widths, for grep and eyes alike. *)
let columns = all_columns

(* On a narrow terminal, columns go in this order until the rest fit. *)
let drop_order = [ "ELAPSED"; "MEM"; "CPUS"; "BACKEND"; "LEFT"; "JOB/WHERE" ]

let pad = 2 (* after each cell *)
let margin = 2 (* before the first, inside the row's colour *)

(* Each column as wide as its widest cell (capped), then dropped in
   [drop_order] until the table fits [width]. *)
let layout ~width rows =
  let sized =
    List.map
      (fun (h, cap, f) ->
        let w = List.fold_left (fun a r -> max a (String.length (f r))) (String.length h) rows in
        (h, min cap w, f))
      all_columns
  in
  let total cols = List.fold_left (fun a (_, w, _) -> a + w + pad) margin cols in
  let rec go cols = function
    | [] -> cols
    | d :: rest -> if total cols <= width then cols else go (List.filter (fun (h, _, _) -> h <> d) cols) rest
  in
  go sized drop_order

let header_line st cols =
  paint st (String.make margin ' ' ^ String.concat "" (List.map (fun (h, w, _) -> fit (w + pad) h) cols))

let row_line st cols r =
  paint st (String.make margin ' ')
  ^ String.concat ""
      (List.map
         (fun (h, w, f) ->
           let cell = fit (w + pad) (fit w (f r)) in
           if h = "STATE" then
             (* The state's colour over the row's background. *)
             paint { st with fg = Some (state_colour r.state); bold = true } (fit w (f r))
             ^ paint st (String.make pad ' ')
           else paint st cell)
         cols)

(* --- the Slurm view: jobs from a cage, its budget, approvals ---------- *)

module B = Slurm_broker

type slurm_confirm = Approve of { id : string; name : string; why : string } | Deny of string | Cancel_all

type slurm_view = {
  sv_row : row;
  sv_dir : string;  (* the session dir *)
  sv_status : B.status;
  sv_cursor : int;
  sv_confirm : slurm_confirm option;
}

let opt_i = function Some n -> string_of_int n | None -> "-"

(* "6/32": used of the limit, or just used. *)
let of_ used lim = match lim with Some l -> Printf.sprintf "%s/%s" used l | None -> used

let budget_lines (st : B.status) =
  let h = st.st_held in
  match st.st_config with
  | None -> [ "no Slurm config for this session (apptainer.slurm.submit.enable is off?)" ]
  | Some c ->
      let g = c.guard in
      let asks =
        List.filter_map Fun.id
          [ Option.map (Printf.sprintf "%d CPUs") g.ask_cpus;
            Option.map (Printf.sprintf "%d tasks") g.ask_tasks;
            Option.map (Printf.sprintf "%.0f CPU-h") g.ask_cpu_hours;
            Option.map B.show_mem g.ask_mem_mb ]
      in
      [ Printf.sprintf "CPUs %s   mem %s   jobs %s   submits/h %s   CPU-h %s per %s"
          (of_ (string_of_int st.st_used_cpus) (Some (string_of_int c.max_cpus)))
          (of_ (B.show_mem h.h_mem_mb) (Option.map B.show_mem g.max_mem_mb))
          (of_ (string_of_int h.h_jobs) (Option.map string_of_int g.max_jobs))
          (of_ (string_of_int h.h_submits_hour) (Option.map string_of_int g.max_submits_per_hour))
          (of_ (Printf.sprintf "%.1f" h.h_cpu_hours) (Option.map (Printf.sprintf "%.0f") g.max_cpu_hours))
          (B.show_time g.cpu_hours_window);
        Printf.sprintf "per job: time %s   mem %s   array tasks %s (%d at once)   ask above: %s"
          (B.show_time c.max_time)
          (match g.max_mem_job_mb with Some m -> B.show_mem m | None -> "-")
          (opt_i g.max_array_tasks) c.array_throttle
          (if asks = [] then "never" else String.concat ", " asks) ]

(* Only when something is wrong: a broker that crashed with its node, or
   that ended while the session's record remains. *)
let broker_warning (st : B.status) =
  match st.st_broker with
  | Broker_lock.Beating age when age > 60. ->
      Some
        (Printf.sprintf "BROKER NOT ANSWERING: last heartbeat %s ago; sbatch and squeue in the cage fail (see slurm/broker.log)"
           (B.show_time (int_of_float age)))
  | Stopped -> Some "Broker stopped: sbatch and squeue in the cage do not work until the session's job runs again"
  | Beating _ | Unknown -> None

let job_columns : (string * int * (B.job_row -> string)) list =
  [ ("JOB", 10, fun j -> j.B.j_id);
    ("SESSION", 12, fun j -> j.B.j_session);
    ("NAME", 20, fun j -> j.B.j_name);
    ("STATE", 18, fun j -> j.B.j_state);
    ("REASON", 16, fun j -> j.B.j_reason);
    ("CPUS", 5, fun j -> string_of_int j.B.j_cpus);
    ("MEM", 7, fun j -> if j.B.j_mem_mb = 0 then "-" else B.show_mem j.B.j_mem_mb);
    ("RUN", 4, fun j -> string_of_int j.B.j_running);
    ("ELAPSED", 11, fun j -> j.B.j_elapsed);
    ("APPROVAL", 60, fun j -> match j.B.j_pending_approval with Some w -> "WAITING: " ^ w | None -> "") ]

let job_cell w f j = fit (w + pad) (fit w (f j))

(* Plain lines (`corral apptainer slurm status`). *)
let slurm_lines ~width (st : B.status) =
  let hdr = String.concat "" (List.map (fun (h, w, _) -> fit (w + pad) h) job_columns) in
  [ (if st.st_paused then "PAUSED: sbatch from this session is refused (resume to allow)" else "") ]
  @ Option.to_list (broker_warning st)
  @ budget_lines st @ [ "" ]
  @ (if st.st_jobs = [] then [ "no live jobs" ]
     else
       fit width hdr
       :: List.map
            (fun j -> fit width (String.concat "" (List.map (fun (_, w, f) -> job_cell w f j) job_columns)))
            st.st_jobs)
  @ if st.st_refusals = [] then [] else "" :: "last refusals:" :: List.map (fun l -> "  " ^ l) st.st_refusals

type mode = List | Confirm of row | Slurm of slurm_view

type view = {
  rows : row list;
  cursor : int;
  show_all : bool;
  mode : mode;
  message : string;
  updated : string;
  next_in : int;
}

let visible v = if v.show_all then v.rows else List.filter (fun r -> r.live) v.rows

let describe r =
  match r.target with
  | Vm id -> "microVM " ^ id
  | Cage_session c ->
      Printf.sprintf "%s %s%s" (Cage.backend_name c.backend) r.project
        (match c.session with Some s -> " (session " ^ s ^ ")" | None -> "")

let stop_command r =
  match r.target with
  | Vm id -> Some [ "corral"; "down"; id ]
  | Cage_session c -> Cage.stop_argv c

(* The cursor stays on its job, not on its row: a refresh between looking
   and pressing a key must not put another job under it. -1 (nothing)
   when that job is gone; the first job when there was none before. *)
let cursor_after ~(before : B.job_row list) ~(after : B.job_row list) cursor =
  if before = [] then 0
  else
    match if cursor < 0 then None else List.nth_opt before cursor with
    | None -> -1
    | Some j -> Option.value (List.find_index (fun k -> k.B.j_id = j.B.j_id) after) ~default:(-1)

let render_slurm ~width ~height (sv : slurm_view) message =
  let b = Buffer.create 8192 in
  let add s = Buffer.add_string b s; Buffer.add_string b "\027[K\r\n" in
  let st = sv.sv_status in
  add "";
  add
    (paint title_st ("  \xe2\x97\x86 slurm \xc2\xb7 " ^ describe sv.sv_row)
    ^ (if st.st_paused then "   " ^ paint danger_st "PAUSED" else "")
    ^ paint dim_st "   budget shared by the project's sessions");
  add "";
  Option.iter (fun w -> add (paint danger_st ("  " ^ fit (width - 2) w))) (broker_warning st);
  List.iter (fun l -> add (paint count_st ("  " ^ l))) (budget_lines st);
  add "";
  let room = max 1 (height - 17) in
  if st.st_jobs = [] then add (paint dim_st "  No live jobs from this project's cages.")
  else begin
    add
      (paint header_st
         (String.make margin ' ' ^ fit (width - margin) (String.concat "" (List.map (fun (h, w, _) -> fit (w + pad) h) job_columns))));
    let first = if sv.sv_cursor >= room then sv.sv_cursor - room + 1 else 0 in
    List.iteri
      (fun i j ->
        if i >= first && i < first + room then
          let base =
            if i = sv.sv_cursor then selected_st
            else if j.B.j_pending_approval <> None then warn_st
            else if i mod 2 = 0 then even_st
            else odd_st
          in
          add
            (paint base
               (String.make margin ' '
               ^ fit (width - margin) (String.concat "" (List.map (fun (_, w, f) -> job_cell w f j) job_columns)))))
      st.st_jobs
  end;
  if st.st_refusals <> [] then begin
    add "";
    add (paint dim_st "  Last refusals");
    List.iter (fun l -> add (paint dim_st ("    " ^ fit (width - 4) l))) st.st_refusals
  end;
  add "";
  (match sv.sv_confirm with
   | Some (Approve { id; name; why }) ->
       add (paint warn_st ("  " ^ fit (width - 2) (Printf.sprintf "Approve job %s (%s: %s)? It starts when Slurm has room." id name why)));
       add ("  " ^ paint key_st "y" ^ paint dim_st " approve it   any other key: leave it held")
   | Some (Deny id) ->
       add (paint danger_st (Printf.sprintf "  Cancel job %s? This runs: scancel %s" id id));
       add ("  " ^ paint key_st "y" ^ paint dim_st " cancel it   any other key: keep")
   | Some Cancel_all ->
       add (paint danger_st "  Cancel every live job of this session (scancel)?");
       add ("  " ^ paint key_st "y" ^ paint dim_st " cancel them all   any other key: keep")
   | None -> add (if message <> "" then paint warn_st ("  " ^ message) else ""));
  let key k label = paint key_st k ^ paint dim_st (" " ^ label ^ "  ") in
  add
    ("  " ^ key "j/k" "navigate" ^ key "a" "approve" ^ key "n" "cancel job"
    ^ key "p" (if st.st_paused then "resume submissions" else "pause submissions")
    ^ key "X" "cancel all" ^ key "r" "refresh" ^ key "q" "back");
  Buffer.contents b

let render ~width ~height v =
  match v.mode with
  | Slurm sv -> render_slurm ~width ~height sv v.message
  | List | Confirm _ ->
  let b = Buffer.create 8192 in
  let add s = Buffer.add_string b s; Buffer.add_string b "\027[K\r\n" in
  let rows = visible v in
  let live_rows = List.filter (fun r -> r.live) rows
  and ended_rows = List.filter (fun r -> not r.live) rows in
  let n_live = List.length (List.filter (fun r -> r.live) v.rows) in
  let hidden = List.length v.rows - List.length rows in
  add "";
  add
    (paint title_st "  \xe2\x97\x86 corral sessions" ^ "  " ^ paint count_st (string_of_int n_live)
    ^ paint dim_st " live"
    ^ (if hidden > 0 then paint dim_st (Printf.sprintf "   \xc2\xb7 %d ended hidden (a)" hidden) else ""));
  add (paint dim_st "  \xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80\xe2\x94\x80");
  add "";
  let cols = layout ~width rows in
  (* Rows that fit: the window follows the cursor over live then ended. *)
  let room = max 1 (height - 12) in
  let first = if v.cursor >= room then v.cursor - room + 1 else 0 in
  let in_window i = i >= first && i < first + room in
  let n_live_vis = List.length live_rows in
  if live_rows = [] then add (paint dim_st "  No live sessions.")
  else begin
    add (header_line header_st cols);
    List.iteri
      (fun i r ->
        if in_window i then
          add (row_line (if i = v.cursor then selected_st else if i mod 2 = 0 then even_st else odd_st) cols r))
      live_rows
  end;
  if ended_rows <> [] then begin
    add "";
    add (paint dim_st "  Ended");
    add (header_line ended_header_st cols);
    List.iteri
      (fun j r ->
        let i = n_live_vis + j in
        if in_window i then
          add
            (row_line
               (if i = v.cursor then ended_selected_st else if j mod 2 = 0 then ended_st else ended_alt_st)
               cols r))
      ended_rows
  end;
  add "";
  (match v.mode with
   | Confirm r ->
       add
         (paint danger_st
            (Printf.sprintf "  Stop %s? This runs: %s" (describe r)
               (match stop_command r with Some a -> String.concat " " a | None -> "-")));
       add ("  " ^ paint key_st "y" ^ paint dim_st " stop   any other key: keep")
   | List | Slurm _ -> add (if v.message <> "" then paint warn_st ("  " ^ v.message) else ""));
  let key k label = paint key_st k ^ paint dim_st (" " ^ label ^ "  ") in
  add
    (paint dim_st (Printf.sprintf "  Updated %s  \xc2\xb7  next in %ds  \xc2\xb7  " v.updated v.next_in)
    ^ key "j/k" "navigate" ^ key "r" "refresh" ^ key "a" (if v.show_all then "hide ended" else "show ended"));
  add
    ("  " ^ key "enter" "shell in the cage" ^ key "d" "host shell in its project dir" ^ key "l" "log"
   ^ key "b" "slurm jobs & budget" ^ key "x" "stop" ^ key "q" "quit");
  Buffer.contents b

(* Plain-table header (no colour), as wide as [columns]. *)
let header ~width =
  fit width (String.concat " " (List.map (fun (h, w, _) -> fit w h) columns))

(* --- keys (pure) ----------------------------------------------------- *)

type key = Up | Down | Enter | Char of char | Other

let parse_keys s =
  let n = String.length s in
  let rec go i acc =
    if i >= n then List.rev acc
    else if s.[i] = '\027' && i + 2 < n && s.[i + 1] = '[' then
      go (i + 3) ((match s.[i + 2] with 'A' -> Up | 'B' -> Down | _ -> Other) :: acc)
    else if s.[i] = '\r' || s.[i] = '\n' then go (i + 1) (Enter :: acc)
    else if s.[i] = '\027' then go (i + 1) (Char 'q' :: acc)
    else go (i + 1) (Char s.[i] :: acc)
  in
  go 0 []

(* --- the terminal ---------------------------------------------------- *)

let term_size () =
  match
    Util.subprocess_capture_stdout ~stderr_dev_null:true ~prog:"stty" ~args:[| "stty"; "size" |] ()
  with
  | Unix.WEXITED 0, out -> (
      match String.split_on_char ' ' (String.trim out) with
      | [ h; w ] -> (
          match int_of_string_opt h, int_of_string_opt w with
          | Some h, Some w when h > 0 && w > 0 -> (w, h)
          | _ -> (100, 30))
      | _ -> (100, 30))
  | _ -> (100, 30)
  | exception _ -> (100, 30)

let enter_screen () = print_string "\027[?1049h\027[?25l"; flush stdout
let leave_screen () = print_string "\027[?25h\027[?1049l"; flush stdout

let with_raw f =
  let fd = Unix.stdin in
  let saved = Unix.tcgetattr fd in
  let raw = { saved with Unix.c_icanon = false; c_echo = false; c_vmin = 1; c_vtime = 0 } in
  let restore () = (try Unix.tcsetattr fd Unix.TCSANOW saved with _ -> ()); leave_screen () in
  let set () = Unix.tcsetattr fd Unix.TCSANOW raw; enter_screen () in
  set ();
  Fun.protect ~finally:restore (fun () -> f ~suspend:(fun g -> restore (); let x = g () in set (); x))

let run_child ?cwd argv =
  match Unix.fork () with
  | 0 -> (
      try
        Option.iter Unix.chdir cwd;
        Unix.execvp (List.hd argv) (Array.of_list argv)
      with _ -> exit 127)
  | pid ->
      let rec wait () =
        try snd (Unix.waitpid [] pid) with Unix.Unix_error (Unix.EINTR, _, _) -> wait ()
      in
      (* The child owns the terminal: Ctrl-C is for it, not for us. *)
      let old = Sys.signal Sys.sigint Sys.Signal_ignore in
      let st = wait () in
      Sys.set_signal Sys.sigint old;
      st

let now () =
  let t = Unix.localtime (Unix.time ()) in
  Printf.sprintf "%02d:%02d:%02d" t.tm_hour t.tm_min t.tm_sec

let run ~self ~load =
  let every = 5.0 in
  let v =
    ref { rows = load (); cursor = 0; show_all = false; mode = List; message = ""; updated = now ();
          next_in = int_of_float every }
  in
  let last = ref (Unix.gettimeofday ()) in
  let clamp () =
    let n = List.length (visible !v) in
    v := { !v with cursor = max 0 (min !v.cursor (n - 1)) }
  in
  let refresh () =
    v := { !v with rows = load (); updated = now () };
    (match !v.mode with
     | Slurm sv ->
         let st = B.status ~s:sv.sv_dir in
         let c = cursor_after ~before:sv.sv_status.st_jobs ~after:st.st_jobs sv.sv_cursor in
         if c < 0 && sv.sv_cursor >= 0 && sv.sv_status.st_jobs <> [] then
           v := { !v with message = "the selected job is gone; j/k to select another" };
         v := { !v with mode = Slurm { sv with sv_status = st; sv_cursor = c } }
     | _ -> ());
    last := Unix.gettimeofday ();
    clamp ()
  in
  let slurm_do sv what f =
    let msg = match f () with Ok m -> m | Error e -> what ^ ": " ^ e in
    v := { !v with mode = Slurm { sv with sv_confirm = None }; message = msg };
    refresh ()
  in
  let selected_job sv = if sv.sv_cursor < 0 then None else List.nth_opt sv.sv_status.st_jobs sv.sv_cursor in
  let selected () = List.nth_opt (visible !v) !v.cursor in
  let draw () =
    let width, height = term_size () in
    print_string "\027[H";
    print_string (render ~width ~height !v);
    print_string "\027[J";
    flush stdout
  in
  with_raw @@ fun ~suspend ->
  let child ?cwd ?(note = "") what argv =
    let st =
      suspend (fun () ->
          Printf.printf "\027[1mcorral ls:\027[0m %s (%s)%s\n%!" what (String.concat " " argv) note;
          let st = run_child ?cwd argv in
          st)
    in
    let msg =
      match st with
      | Unix.WEXITED 0 -> what ^ ": done"
      | Unix.WEXITED n -> Printf.sprintf "%s: exited %d" what n
      | _ -> what ^ ": stopped by a signal"
    in
    v := { !v with message = msg };
    refresh ()
  in
  let pager f = child ("log " ^ f) [ "less"; "+G"; f ] in
  let fix_self argv = match argv with "corral" :: r -> self :: r | a -> a in
  let quit = ref false in
  let buf = Bytes.create 64 in
  while not !quit do
    let left = every -. (Unix.gettimeofday () -. !last) in
    v := { !v with next_in = max 0 (int_of_float (Float.round left)) };
    draw ();
    match Unix.select [ Unix.stdin ] [] [] (Float.min 1.0 (Float.max 0.05 left)) with
    | [], _, _ -> if Unix.gettimeofday () -. !last >= every then refresh ()
    | _ ->
        let n = try Unix.read Unix.stdin buf 0 64 with Unix.Unix_error (Unix.EINTR, _, _) -> 0 in
        if n = 0 then ()
        else
          List.iter
            (fun k ->
              match !v.mode, k with
              | Slurm ({ sv_confirm = Some c; _ } as sv), Char ('y' | 'Y') -> (
                  match c with
                  | Approve { id; _ } ->
                      slurm_do sv ("approve " ^ id) (fun () ->
                          Result.map (fun () -> "job " ^ id ^ " approved and released") (B.approve ~s:sv.sv_dir id))
                  | Deny id ->
                      slurm_do sv ("cancel " ^ id) (fun () ->
                          Result.map (fun () -> "job " ^ id ^ " cancelled") (B.deny ~s:sv.sv_dir id))
                  | Cancel_all ->
                      slurm_do sv "cancel all" (fun () ->
                          Result.map
                            (fun ids -> if ids = [] then "nothing to cancel" else "cancelled " ^ String.concat " " ids)
                            (B.cancel_all ~s:sv.sv_dir)))
              | Slurm ({ sv_confirm = Some _; _ } as sv), _ ->
                  v := { !v with mode = Slurm { sv with sv_confirm = None }; message = "kept" }
              | Slurm _, (Char 'q' | Char 'b') -> v := { !v with mode = List; message = "" }
              | Slurm _, Char '\003' -> quit := true
              | Slurm sv, (Down | Char 'j') ->
                  let n = List.length sv.sv_status.st_jobs in
                  v := { !v with mode = Slurm { sv with sv_cursor = max 0 (min (sv.sv_cursor + 1) (n - 1)) }; message = "" }
              | Slurm sv, (Up | Char 'k') ->
                  v := { !v with mode = Slurm { sv with sv_cursor = max 0 (sv.sv_cursor - 1) }; message = "" }
              | Slurm _, Char 'r' -> refresh ()
              | Slurm sv, Char 'a' -> (
                  match selected_job sv with
                  | Some { B.j_id; j_name; j_pending_approval = Some why; _ } ->
                      v := { !v with mode = Slurm { sv with sv_confirm = Some (Approve { id = j_id; name = j_name; why }) } }
                  | Some j -> v := { !v with message = "job " ^ j.B.j_id ^ " is not waiting for approval" }
                  | None -> ())
              | Slurm sv, Char 'n' -> (
                  match selected_job sv with
                  | Some j -> v := { !v with mode = Slurm { sv with sv_confirm = Some (Deny j.B.j_id) } }
                  | None -> ())
              | Slurm sv, Char 'X' -> v := { !v with mode = Slurm { sv with sv_confirm = Some Cancel_all } }
              | Slurm sv, Char 'p' ->
                  let on = not sv.sv_status.st_paused in
                  slurm_do sv "pause" (fun () ->
                      B.set_paused ~s:sv.sv_dir on;
                      Ok (if on then "submissions from this session paused" else "submissions resumed"))
              | Slurm _, _ -> ()
              | List, Char 'b' -> (
                  match selected () with
                  | Some ({ target = Cage_session ({ backend = Cage.Apptainer; _ } as c); _ } as r)
                    when Sys.file_exists (B.config_file ~s:c.dir) ->
                      v :=
                        { !v with
                          mode =
                            Slurm
                              { sv_row = r; sv_dir = c.dir; sv_status = B.status ~s:c.dir; sv_cursor = 0;
                                sv_confirm = None };
                          message = "" }
                  | Some r -> v := { !v with message = describe r ^ ": no Slurm jobs from this cage (submit is off)" }
                  | None -> ())
              | Confirm r, Char ('y' | 'Y') ->
                  v := { !v with mode = List };
                  (match stop_command r with
                   | Some argv -> child ("stop " ^ describe r) (fix_self argv)
                   | None -> v := { !v with message = "nothing to stop: " ^ describe r })
              | Confirm _, _ -> v := { !v with mode = List; message = "kept" }
              | List, (Char 'q' | Char '\003') -> quit := true
              | List, (Down | Char 'j') -> v := { !v with cursor = !v.cursor + 1; message = "" }; clamp ()
              | List, (Up | Char 'k') -> v := { !v with cursor = !v.cursor - 1; message = "" }; clamp ()
              | List, Char 'a' -> v := { !v with show_all = not !v.show_all; cursor = 0 }; clamp ()
              | List, Char 'r' -> refresh ()
              | List, (Enter | Char 's') -> (
                  match selected () with
                  | None -> ()
                  | Some r when not r.live -> v := { !v with message = describe r ^ " is not running" }
                  | Some r when r.state = "PENDING" ->
                      v := { !v with message = describe r ^ " is still queued; enter again once it runs" }
                  | Some ({ target = Vm id; _ } as r) -> child ("shell in " ^ describe r) [ self; "attach"; id ]
                  | Some ({ target = Cage_session c; _ } as r) ->
                      child ("shell in " ^ describe r) (Cage.shell_argv ~tty:true c))
              | List, Char 'x' -> (
                  match selected () with
                  | Some r when r.live -> v := { !v with mode = Confirm r }
                  | Some r -> v := { !v with message = describe r ^ " is not running" }
                  | None -> ())
              | List, Char 'd' -> (
                  match selected () with
                  | Some { dir = Some d; _ } when Sys.file_exists d ->
                      let sh = match Sys.getenv_opt "SHELL" with Some s when s <> "" -> s | _ -> "/bin/bash" in
                      child ~cwd:d ~note:"\n  on this host, not in the cage; exit to return"
                        ("host shell in " ^ d) [ sh ]
                  | Some { dir = Some d; _ } -> v := { !v with message = d ^ " is not on this host" }
                  | Some _ -> v := { !v with message = "no project dir recorded for this session" }
                  | None -> ())
              | List, Char 'l' -> (
                  match selected () with
                  | Some { target = Cage_session c; _ } -> (
                      match Cage.log_file c with
                      | Some f when Sys.file_exists f -> pager f
                      | _ -> v := { !v with message = "no log file for this session" })
                  | Some { target = Vm _; _ } ->
                      v := { !v with message = "microVM logs: corral attach, then journalctl" }
                  | None -> ())
              | _ -> ())
            (parse_keys (Bytes.sub_string buf 0 n))
  done

(* --- plain output ---------------------------------------------------- *)

let print_plain ~all rows =
  let rows = if all then rows else List.filter (fun r -> r.live) rows in
  print_endline (String.trim (header ~width:200));
  List.iter
    (fun r ->
      print_endline
        (String.concat " " (List.map (fun (_, w, f) -> fit w (f r)) columns) |> String.trim))
    rows
