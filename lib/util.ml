(* Internal grab-bag of file-IO + small process helpers shared across
   the library. Anything used by exactly one module stays in that
   module; promote here when the second copy appears. *)

let trim_trailing_newline s =
  let n = String.length s in
  if n > 0 && s.[n - 1] = '\n' then String.sub s 0 (n - 1) else s

let rec mkdir_p ?(perm = 0o755) path =
  if path = "" || path = "/" || path = "." then ()
  else if Sys.file_exists path then ()
  else begin
    mkdir_p ~perm (Filename.dirname path);
    try Unix.mkdir path perm
    with Unix.Unix_error (Unix.EEXIST, _, _) -> ()
  end

let rm_rf path =
  let cmd = Printf.sprintf "rm -rf -- %s" (Filename.quote path) in
  ignore (Sys.command cmd)

(* O_CLOEXEC keeps the fd from leaking into subprocesses the launcher
   forks (nix build, virtiofsd, git, ...). Critical for the CA-key +
   secret writes — without it, a concurrent shell-out could inherit
   the fd and read the secret bytes before close. *)
let write_file ?(perm = 0o644) path content =
  let fd =
    Unix.openfile path
      [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC; Unix.O_CLOEXEC ]
      perm
  in
  let oc = Unix.out_channel_of_descr fd in
  output_string oc content;
  close_out oc

let read_file path =
  let ic = open_in path in
  Fun.protect ~finally:(fun () -> close_in ic) (fun () ->
    let n = in_channel_length ic in
    really_input_string ic n)

let read_file_opt path =
  try Some (read_file path) with _ -> None

(* /proc files report st_size = 0, so [read_file]'s in_channel_length
   returns "" for every one of them. Anything probing /proc must read
   until EOF instead. This silently defeated Clean.pid_is_virtiofsd's
   recycled-pid guard (it never matched, so the reaper never fired). *)
let read_proc_opt path =
  try
    let ic = open_in_bin path in
    Fun.protect
      ~finally:(fun () -> close_in_noerr ic)
      (fun () ->
        let buf = Buffer.create 4096 in
        let chunk = Bytes.create 4096 in
        let rec loop () =
          let n = input ic chunk 0 4096 in
          if n > 0 then begin
            Buffer.add_subbytes buf chunk 0 n;
            loop ()
          end
        in
        (try loop () with End_of_file -> ());
        Some (Buffer.contents buf))
  with _ -> None

let read_file_trimmed path = trim_trailing_newline (read_file path)

let copy_file ?(perm = 0o644) src dst =
  write_file ~perm dst (read_file src)

let nixos_config_attr () =
  match Sys.getenv_opt "CORRAL_NIXOS_CONFIG" with
  | Some s when s <> "" -> s
  | _ -> "corral"

(* Spawn [prog args], capture stdout into a string. stderr is inherited
   so the user still sees diagnostics. [env] defaults to the current
   process env; [stdin_dev_null], when set, opens /dev/null on the
   child's stdin (vs the launcher's own stdin) — used by nix eval to
   prevent a stray prompt from blocking on the TTY. *)
let subprocess_capture_stdout
    ?env ?(stdin_dev_null = false) ?(stderr_dev_null = false) ~prog ~args
    () =
  let pipe_r, pipe_w = Unix.pipe ~cloexec:true () in
  let try_close fd = try Unix.close fd with Unix.Unix_error _ -> () in
  let stdin_fd, owned_stdin =
    if stdin_dev_null
    then Unix.openfile "/dev/null" [ Unix.O_RDONLY; Unix.O_CLOEXEC ] 0, true
    else Unix.stdin, false
  in
  let stderr_fd, owned_stderr =
    if stderr_dev_null
    then Unix.openfile "/dev/null" [ Unix.O_WRONLY; Unix.O_CLOEXEC ] 0, true
    else Unix.stderr, false
  in
  Fun.protect
    ~finally:(fun () ->
      try_close pipe_r;
      try_close pipe_w;
      if owned_stdin then try_close stdin_fd;
      if owned_stderr then try_close stderr_fd)
    (fun () ->
      let pid =
        match env with
        | None ->
            Unix.create_process prog args stdin_fd pipe_w stderr_fd
        | Some e ->
            Unix.create_process_env prog args e stdin_fd pipe_w stderr_fd
      in
      (* Close the write end NOW so the reader gets EOF when the
         child exits — the finally's [try_close] is idempotent. *)
      try_close pipe_w;
      let ic = Unix.in_channel_of_descr pipe_r in
      let b = Buffer.create 256 in
      Fun.protect
        (* close_in transfers ownership of pipe_r away from the channel
           — the outer finally's bare close then idempotently no-ops.
           Without close_in the fd is owned by the channel until GC and
           the finally races channel finalisation. *)
        ~finally:(fun () -> close_in ic)
        (fun () ->
          (try while true do Buffer.add_channel b ic 1024 done
           with End_of_file -> ());
          let _, st = Unix.waitpid [] pid in
          st, Buffer.contents b))

(* --- colored stderr logging --------------------------------------- *)

(* ANSI color on stderr, gated on it being a real terminal and the user
   not having opted out via NO_COLOR (https://no-color.org). Memoized —
   tty-ness is fixed for the process lifetime. Piped/redirected output
   (the test harness, the in-guest proxy whose stderr is a journal pipe)
   all get plain text, byte-identical to the un-colored prefix form. *)
let stderr_is_color =
  lazy (Unix.isatty Unix.stderr && Sys.getenv_opt "NO_COLOR" = None)

let ansi codes s =
  if codes = "" || not (Lazy.force stderr_is_color) then s
  else Printf.sprintf "\027[%sm%s\027[0m" codes s

(* Emit a "<name>: <message>" line to stderr (newline + flush). The tag
   is colored by severity; the body is tinted for warn/error so the
   whole line reads at a glance. With color disabled this is exactly
   ["<name>: " ^ message ^ "\n"], matching the historical prefix. *)
let log_line ~tag_codes ~body_codes ~name fmt =
  Printf.ksprintf
    (fun s ->
      prerr_string (ansi tag_codes (name ^ ":"));
      prerr_char ' ';
      prerr_string (ansi body_codes s);
      prerr_newline ();
      flush stderr)
    fmt

let log_info ?(name = "corral") fmt =
  log_line ~tag_codes:"1;36" ~body_codes:"" ~name fmt

let log_warn ?(name = "corral") fmt =
  log_line ~tag_codes:"1;33" ~body_codes:"33" ~name fmt

let log_error ?(name = "corral") fmt =
  log_line ~tag_codes:"1;31" ~body_codes:"31" ~name fmt

(* A phase marker — the ordered milestones of a launch (build, stage,
   boot). Bolded body + a ▶ glyph so the stages stand out among the
   run-of-the-mill info lines and demarcate where subprocess output
   (nix, cloud-hypervisor) begins. With color off it degrades to
   "<name>: ▶ <message>". *)
let log_phase ?(name = "corral") fmt =
  log_line ~tag_codes:"1;36" ~body_codes:"1" ~name ("\xe2\x96\xb6 " ^^ fmt)

(* --- terminal hand-back ------------------------------------------- *)

(* Modes a full-screen program may turn on and, when killed (a Slurm
   time limit, scancel), never turn off: mouse tracking and its
   encodings, focus events, bracketed paste, application cursor keys and
   keypad, kitty keyboard flags, xterm modifyOtherKeys. Left on, every
   mouse move reaches the shell as text like "35;93;47M". Also line
   wrapping (off, later lines are cut at the pane's width) and the
   scroll region (set, they are drawn over the old screen), then a fresh
   line with the rest of the screen cleared. Terminals ignore sequences
   they do not know, so this is safe to send to any. *)
let terminal_reset_sequence =
  String.concat ""
    [ "\027[?1000l"; "\027[?1002l"; "\027[?1003l"; "\027[?1005l"; "\027[?1006l";
      "\027[?1015l"; "\027[?1016l"; "\027[?1004l"; "\027[?2004l"; "\027[?1l"; "\027>";
      "\027[<u"; "\027[>4m"; "\027[?25h"; "\027[0m"; "\027[?7h"; "\027[r"; "\r\n\027[J" ]

(* Run [f], which hands the terminal to an interactive child and returns
   its exit code, then take the terminal back: the line settings saved
   before, and [terminal_reset_sequence]. After an unclean exit the
   restore also drops input still queued (mouse reports sent while the
   child was dying), so it does not land at the shell prompt. Does
   nothing to a stdin or stdout that is not a terminal. *)
let with_terminal_restored (f : unit -> int) : int =
  let saved = if Unix.isatty Unix.stdin then (try Some (Unix.tcgetattr Unix.stdin) with _ -> None) else None in
  let restore rc =
    if Unix.isatty Unix.stdout then begin
      (try ignore (Unix.write_substring Unix.stdout terminal_reset_sequence 0
                     (String.length terminal_reset_sequence))
       with Unix.Unix_error _ -> ())
    end;
    match saved with
    | Some t ->
        let when_ = if rc = 0 then Unix.TCSANOW else Unix.TCSAFLUSH in
        (try Unix.tcsetattr Unix.stdin when_ t with Unix.Unix_error _ -> ())
    | None -> ()
  in
  match f () with
  | rc -> restore rc; rc
  | exception e -> restore 255; raise e

(* Run [argv] in the foreground on this process's terminal and return
   its exit code (255 if a signal ended it), then take the terminal back
   with [with_terminal_restored]. SIGINT and SIGQUIT are ignored here
   while it runs: the child owns the terminal, so a stray Ctrl-C must
   not kill this process and skip what the caller does afterwards. *)
let run_interactive argv =
  with_terminal_restored @@ fun () ->
  match Unix.create_process (List.hd argv) (Array.of_list argv) Unix.stdin Unix.stdout Unix.stderr with
  | exception Unix.Unix_error _ -> log_error "cannot run %s" (List.hd argv); 127
  | pid ->
      let prev_int = Sys.signal Sys.sigint Sys.Signal_ignore in
      let prev_quit = Sys.signal Sys.sigquit Sys.Signal_ignore in
      let rec wait () =
        match Unix.waitpid [] pid with
        | _, Unix.WEXITED rc -> rc
        | _, (Unix.WSIGNALED _ | Unix.WSTOPPED _) -> 255
        | exception Unix.Unix_error (Unix.EINTR, _, _) -> wait ()
      in
      Fun.protect
        ~finally:(fun () ->
          Sys.set_signal Sys.sigint prev_int;
          Sys.set_signal Sys.sigquit prev_quit)
        wait

(* A file the cage may have written: never through a link, never a FIFO or
   a device, and at most [max] bytes ([head]: the first [max] of a longer
   one). lstat the name, open it, and check it is the same inode. *)
let read_untrusted ?(head = false) ?max_age:age ~max path =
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
          else if st.st_size > max && not head then Error "too large"
          else if match age with Some a -> Unix.gettimeofday () -. st.st_mtime > a | None -> false then
            Error "stale"
          else begin
            let size = min st.st_size max in
            let buf = Bytes.create size in
            let rec go off =
              if off < size then
                let n = Unix.read fd buf off (size - off) in
                if n = 0 then off else go (off + n)
              else off
            in
            Ok (Bytes.sub_string buf 0 (go 0))
          end)

(* Text that is safe to print: UTF-8 with no control characters (C0, DEL,
   C1), which a terminal would obey, nor marks that reorder the line. *)
let is_plain s =
  let n = String.length s in
  let rec go i =
    i >= n
    ||
    let d = String.get_utf_8_uchar s i in
    let c = Uchar.to_int (Uchar.utf_decode_uchar d) in
    Uchar.utf_decode_is_valid d
    && not (c < 0x20 || (c >= 0x7f && c <= 0x9f) || (c >= 0x200e && c <= 0x200f)
            || (c >= 0x2028 && c <= 0x202e) || (c >= 0x2066 && c <= 0x2069))
    && go (i + Uchar.utf_decode_length d)
  in
  go 0
