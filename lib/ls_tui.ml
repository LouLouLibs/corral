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

type mode = List | Confirm of row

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

let render ~width ~height v =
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
   | List -> add (if v.message <> "" then paint warn_st ("  " ^ v.message) else ""));
  let key k label = paint key_st k ^ paint dim_st (" " ^ label ^ "  ") in
  add
    (paint dim_st (Printf.sprintf "  Updated %s  \xc2\xb7  next in %ds  \xc2\xb7  " v.updated v.next_in)
    ^ key "j/k" "navigate" ^ key "r" "refresh" ^ key "a" (if v.show_all then "hide ended" else "show ended"));
  add
    ("  " ^ key "enter" "shell in the cage" ^ key "d" "host shell in its project dir" ^ key "l" "log"
   ^ key "x" "stop" ^ key "q" "quit");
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
    last := Unix.gettimeofday ();
    clamp ()
  in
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
