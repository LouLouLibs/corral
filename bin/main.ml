open Corral_lib

let show_only = ref false
let detach = ref false
(* --console: the old foreground mode — this terminal IS the guest's
   console, and logging out of it powers the VM off. *)
let console = ref false
(* Set when a plain launch on a terminal boots detached and then attaches
   this terminal over ssh, so logging out leaves the VM running. *)
let auto_attach = ref false
let keep_state = ref false
let fast = ref false
let policy_override : string option ref = ref None

(* Operator-only network-posture override. The checked-in microvm.ncl
   can never reach [Unrestricted] on its own (see Policy.egress_mode) —
   only this CLI flag can lift the fence, so a partly-untrusted project
   policy can't silently turn egress filtering off. [None] = honor the
   policy's own posture (Allowlist, or Airgap when egress.none=true). *)
let egress_override : Policy.egress_mode option ref = ref None

(* Per-session state base. /run/corral in production (an
   user-owned tmpfile rule in the host's NixOS configuration); overridable
   via CORRAL_STATE_BASE so the CLI test suite can point at a
   tempdir without root. *)
let state_base =
  match Sys.getenv_opt "CORRAL_STATE_BASE" with
  | Some s when s <> "" -> s
  | _ -> "/run/corral"

let help_text =
  {|corral: run coding agents inside a per-session NixOS microVM.

Usage:
  corral [--policy PATH] [--detach | --console] [--egress MODE] [--show]
              [--keep-state] [--fast]
                            launch a VM (default). --detach leaves it
                            running and hands the terminal back.
  corral attach [ID]   open a shell in a running detached VM (ssh over
                            the host-only tap network). Without ID: the
                            running VM for this project, or the only one.
  corral down [ID]     power off a detached VM and release its slot
  corral ls [--all] [--plain]
                       every session (microVM, apptainer, docker); on a
                       terminal a live table: enter opens a shell, x
                       stops, l shows the log, q quits. --plain (or no
                       terminal): print the tables instead
  corral clean ID...   delete finished sessions by ID (registry
                            entry, per-project symlink, and any stale
                            /run state dir + orphaned virtiofsds);
                            refuses running sessions
  corral apptainer ...
                            run the policy as an Apptainer instance under
                            Slurm, for hosts without KVM (see
                            `corral apptainer --help`)
  corral docker ...
                            run the policy as a Docker or Podman container
                            on this machine (see `corral docker --help`)
  corral clean --exited
                            delete every session that is not running
                            (states "exited" and "stale")

Flags (launch only):
  --policy PATH read the Nickel contract from PATH. PATH may live anywhere
                — the binary makes no assumption about layout. Without
                --policy the launcher auto-discovers a policy under the
                project root (envs/vm/microvm.ncl, then env/, environments/,
                environment/ variants; then any *.ncl in those dirs). If
                none exists a built-in default policy is used. The resolved
                policy is exposed to the guest at
                /etc/corral/microvm-loaded.{ncl,json}.
  --egress MODE override the network posture (operator-only; a project
                policy can never lift the fence itself):
                  fenced     (default) in-guest MITM proxy + nftables
                             allowlist. The guest reaches only the hosts in
                             egress.hosts. Shown as 🛡 everywhere.
                  unfenced   NO fence: direct internet via NAT, no proxy,
                             no allowlist, no MITM CA. For a trusted job,
                             to bisect the proxy, or a plain VM. 🌐
                  airgap     no network egress at all. ⛔
                The former spellings (allowlist / noblock / block) are
                still accepted.
  (default)     on a terminal: boot the VM detached, then attach this terminal
                to it over ssh. Logging out (Ctrl-D) leaves the VM running
                and prints how to reattach or stop it. Without a terminal
                (scripts, CI) the launcher owns the VM as before.
  --console     make this terminal the VM's console instead (the older
                foreground mode): logging out of it powers the VM off.
  --detach      boot the VM and return to the prompt instead of taking over
                the terminal. The guest runs headless (no console login) and
                you reach it with `corral attach`, from as many
                terminals as you like; it lives until `corral down`.
                Implies --keep-state: the session dir holds the ssh keys
                and the virtiofsd sockets the VM is still using.
  --show        print the resolved policy + egress posture; exit
  --keep-state  preserve /run/corral/session-<pid>/ after exit (debugging)
  --version     print the version; exit
  --version-long
                print the version and the commit it was built from
                (short hash, "-dirty" for uncommitted changes); exit
  --fast        drop mkfs.erofs's single-threaded -Efragments/-Ededupe
                flags so the guest store-disk build uses all cores.
                ~10-30% larger image, but the build runs ~2-4x faster
                on a multi-core box. Fast and non-fast images don't
                share Nix cache (different env -> different drv hash).

Environment:
  CORRAL_FLAKE  path to the flake exporting
                   nixosConfigurations.corral (this repo, or a
                   site flake built with mkGuest). Required for boot; unused
                   for --show.
|}

let print_help_and_exit () =
  print_string help_text;
  exit 0

(* --version is the release; --version-long adds the commit it was
   built from, which is what tells two builds of the same release apart
   (and what VERSION can't, until it is bumped on every release). *)
let print_version_and_exit () =
  Printf.printf "corral %s\n" Build_info.version;
  exit 0

let print_version_long_and_exit () =
  Printf.printf "corral %s (%s)\n" Build_info.version Build_info.rev;
  exit 0

let speclist =
  [
    "--show", Arg.Set show_only, " print the resolved policy + egress allowlist; exit";
    "--keep-state", Arg.Set keep_state, " preserve the session state dir after exit";
    "--detach", Arg.Set detach,
      " boot headless and return to the prompt; reach it with `corral attach`";
    "--console", Arg.Set console,
      " this terminal is the VM's console; logging out powers it off";
    "--fast", Arg.Set fast, " multi-threaded mkfs.erofs (faster build, ~10-30% larger image)";
    "--policy",
      Arg.String (fun p -> policy_override := Some p),
      "PATH read the Nickel contract from PATH";
    "--egress",
      Arg.String (fun v ->
        let m =
          match v with
          | "fenced" | "allowlist" -> Policy.Allowlist
          | "unfenced" | "noblock" -> Policy.Unrestricted
          | "airgap" | "block" -> Policy.Airgap
          | _ ->
              Util.log_error
                "--egress: expected 'fenced', 'unfenced' or 'airgap' \
                 (or the former allowlist/noblock/block), got %S" v;
              exit 2
        in
        egress_override := Some m),
      "MODE override egress posture: fenced (default) | unfenced \
       (UNFENCED — direct internet) | airgap (no network)";
    "--help", Arg.Unit print_help_and_exit, " show this help and exit";
    "--version", Arg.Unit print_version_and_exit,
      " print the version and exit";
    "--version-long", Arg.Unit print_version_long_and_exit,
      " print the version and the commit it was built from, and exit";
    "-h", Arg.Unit print_help_and_exit, " show this help and exit";
  ]

let xdg_state_home () =
  try Sys.getenv "XDG_STATE_HOME"
  with Not_found -> (
    try Sys.getenv "HOME" ^ "/.local/state" with Not_found -> "/tmp")

let fully_resolve (p : Policy.t) : Policy.t =
  (* Derive the state_dir basename from policy.project (what the guest
     will mount as /work), NOT the auto-detected git root. With
     [corral --policy /elsewhere/foo.ncl] run from inside repo
     [bar], the policy may set [project = /elsewhere/foo]; sessions /
     todos / history must scope to /foo, not /bar. *)
  let state_dir =
    Resolver.resolve_state_dir
      ~policy_state_dir:p.state_dir
      ~xdg_state_home:(xdg_state_home ())
      ~project_basename:(Filename.basename p.project)
  in
  let host_name, host_email = Resolver.host_git_identity () in
  let git =
    Resolver.resolve_git_identity ~policy_git:p.git ~host_name ~host_email
  in
  let host_user =
    match Sys.getenv_opt "USER" with
    | Some s when s <> "" -> Some s
    | _ -> None
  in
  let guest =
    Resolver.resolve_guest ~policy_guest:p.guest ~project:p.project ~host_user
  in
  (* work.readOnly patterns ([*/data]) become concrete subpaths here, so
     everything downstream (share tags, the guest build, --show) sees
     plain directories. *)
  let work : Policy.work =
    { p.work with
      Policy.read_only =
        Resolver.expand_read_only ~project:p.project p.work.Policy.read_only }
  in
  let p = { p with state_dir = Some state_dir; git; guest; work } in
  (* shares: validate sources exist + tilde-expand so the JSON the
     guest reads has absolute paths microvm.nix can hand straight to
     virtiofsd. Stage-time failure is much louder than a virtiofsd
     happily exporting an empty dir. *)
  Stage.resolve_shares p

let do_show ~session (policy : Policy.t) =
  print_endline "## corral: resolved policy";
  print_endline (Yojson.Safe.pretty_to_string (Policy.to_json policy));
  print_endline "";
  Printf.printf "## egress posture: %s\n"
    (match policy.egress.mode with
     | Policy.Allowlist -> "fenced (in-guest proxy + nftables allowlist)"
     | Policy.Unrestricted -> "unfenced (direct internet, no proxy)"
     | Policy.Airgap -> "airgap (no network egress)");
  print_endline "";
  print_endline "## egress allowlist (one per line; applies in allowlist mode)";
  print_string (Render.egress_hosts policy);
  print_endline "";
  print_endline "## state dir";
  print_endline (Session.state_dir session);
  print_endline "";
  print_endline "## staged files under <state>/etc/";
  Sys.readdir (Session.etc_dir session)
  |> Array.iter (fun n -> print_endline ("  " ^ n))

let flake_from_env_or_die () =
  try Sys.getenv "CORRAL_FLAKE"
  with Not_found ->
    (* Installed builds are wrapped to default CORRAL_FLAKE to this
       flake's own store path (flake.nix, makeWrapper --set-default), which
       carries nixosConfigurations.corral — so it's never unset
       there. Only the raw dev binary (_build/.../main.exe) reaches here. *)
    failwith
      "CORRAL_FLAKE env var not set \xe2\x80\x94 installed builds default \
       it to the bundled flake; for a dev binary point it at a flake that \
       exports nixosConfigurations.corral (this repo, or a working tree)"

(* argv after the subcommand word. *)
let subcommand_args () =
  Array.to_list (Array.sub Sys.argv 2 (Array.length Sys.argv - 2))

let do_ls args =
  let all = ref false and plain = ref false in
  List.iter
    (fun a ->
      match a with
      | "--all" -> all := true
      | "--plain" -> plain := true
      | s ->
          Util.log_error "ls: unknown arg '%s'" s;
          exit 2)
    args;
  let xdg_state_home = xdg_state_home () in
  let cage_rows () =
    Ls_tui.rows_of ~vms:[] ~cages:(Cage.statuses (Cage.discover ~xdg_state_home))
  in
  if (not !plain) && Unix.isatty Unix.stdin && Unix.isatty Unix.stdout then
    Ls_tui.run ~self:Sys.executable_name ~load:(fun () ->
        Ls_tui.rows_of ~vms:(Ls.vm_rows ~xdg_state_home ~state_base)
          ~cages:(Cage.statuses (Cage.discover ~xdg_state_home)))
  else begin
    (* Plain: the microVM table as before, then the containers. *)
    let vms = Ls.vm_rows ~xdg_state_home ~state_base <> [] in
    if vms then Ls.run ~all:!all ~xdg_state_home ~state_base ();
    let cages = cage_rows () in
    let shown = List.filter (fun (r : Ls_tui.row) -> !all || r.live) cages in
    if shown <> [] then begin
      if vms then print_newline ();
      Ls_tui.print_plain ~all:!all cages
    end;
    let ended = List.length cages - List.length shown in
    if ended > 0 then Printf.printf "... %d ended container session(s) (corral ls --all)\n" ended;
    if (not vms) && cages = [] then print_endline "no sessions found"
  end;
  exit 0

let do_clean args =
  let exited = ref false in
  let ids = ref [] in
  List.iter
    (fun a ->
      match a with
      | "--exited" -> exited := true
      | s when String.length s > 0 && s.[0] = '-' ->
          Util.log_error "clean: unknown flag '%s'" s;
          exit 2
      | id -> ids := id :: !ids)
    args;
  let ids = List.rev !ids in
  if !exited && ids <> [] then begin
    Util.log_error "clean: pass session IDs or --exited, not both";
    exit 2
  end;
  if (not !exited) && ids = [] then begin
    Util.log_error
      "clean: nothing to do — pass session IDs (see 'corral ls') \
       or --exited";
    exit 2
  end;
  exit
    (Clean.run ~xdg_state_home:(xdg_state_home ()) ~state_base
       ~ids ~exited:!exited)

(* --- attach / down -----------------------------------------------

   A detached session outlives its launcher, so it is found by walking
   the live state dirs for an attach.json whose runner is still alive —
   the same registry `ls` reads, filtered to VMs that can actually be
   reached. *)

(* The state dir is named for the launcher pid — session-<pid>. *)
let launcher_pid_of state_dir =
  match int_of_string_opt (Filename.basename state_dir |> fun b ->
        match String.index_opt b '-' with
        | Some i -> String.sub b (i + 1) (String.length b - i - 1)
        | None -> "") with
  | Some p -> p
  | None -> 0

let running_attachables () =
  Ls.live_sessions state_base
  |> List.filter_map (fun (pid, id) ->
       let state_dir = Printf.sprintf "%s/session-%d" state_base pid in
       match Ssh.read ~state_dir with
       (* Attachable = the VM is alive, judged by its runner. True for
          both modes: sshd runs whenever session.ssh is set, so a
          foreground VM takes a second shell just as happily as a
          detached one. Ownership (who may `down` it) is a separate
          question, answered by a.detached. *)
       | Some a when Ls.runner_alive ~state_base ~pid -> Some (id, state_dir, a)
       | _ -> None)

(* Print each candidate AS THE COMMAND that acts on it. An id alone
   leaves the reader to assemble `corral attach <id>` from a
   sentence above; these lines can be copied straight back into the
   shell, which is the whole point of printing them. *)
let describe_candidates ~verb cands =
  List.iter
    (fun (id, _, (a : Ssh.attach_info)) ->
      Printf.eprintf "    corral %s %s   # slot %d  %s\n" verb id a.slot
        (Ls.short_project a.project))
    cands

(* Pick the session to act on: an explicit ID (prefix match, as
   elsewhere in the CLI), else the one for the current project, else
   the only one. Ambiguity is reported rather than guessed at — the
   wrong guess here powers off someone's work. *)
let select_session ~verb args =
  let cands = running_attachables () in
  match cands with
  | [] ->
      Util.log_error
        "no VM is running to %s (boot one with `corral`, or \
         `corral --detach` to leave it running)" verb;
      exit 1
  | _ -> (
      let by_id id =
        List.filter (fun (sid, _, _) ->
          sid = id
          || (String.length id > 0
              && String.length sid >= String.length id
              && String.sub sid 0 (String.length id) = id)) cands
      in
      match args with
      | id :: _ -> (
          match by_id id with
          | [ one ] -> one
          | [] ->
              Util.log_error "no running VM matches %S" id;
              describe_candidates ~verb cands;
              exit 1
          | many ->
              Util.log_error "%S matches several sessions:" id;
              describe_candidates ~verb many;
              exit 1)
      | [] -> (
          (* THIS PROJECT first, always. The old order asked "is there
             exactly one VM anywhere?" before it asked "is one of them
             mine", so standing in a project with its own VM running
             could attach you to a different project's VM — or, with
             `down`, stop it. Being in a directory is the whole context
             for a bare `attach`/`down`; a VM belonging to another
             project must be named explicitly. *)
          let here = try Resolver.find_project_root () with _ -> "" in
          let mine =
            List.filter
              (fun (_, _, (a : Ssh.attach_info)) -> here <> "" && a.project = here)
              cands
          in
          match mine with
          | [ one ] -> one
          | _ :: _ ->
              Util.log_error
                "several VMs are running for this project — run one of these:";
              describe_candidates ~verb mine;
              exit 1
          | [] ->
              Util.log_error
                "no VM is running for this project (%s)."
                (if here = "" then "no project root found" else here);
              Util.log_error
                "%d running elsewhere — name it explicitly, e.g.:"
                (List.length cands);
              describe_candidates ~verb cands;
              exit 1))

(* What to run next, after leaving a guest shell: the VM is still up
   (that is the point), so say how to get back and how to end it. *)
let print_leave_note (a : Ssh.attach_info) =
  if Ssh.runner_alive a.runner_pid then begin
    Util.log_info "left VM %s running (slot %d)" a.id a.slot;
    Util.log_info "  reattach: corral attach %s" a.id;
    if a.detached then
      Util.log_info "  stop:     corral down %s" a.id
    else
      Util.log_info
        "  stop:     log out of its console, in the terminal that launched it"
  end
  else Util.log_info "VM %s is no longer running" a.id

(* Spawned, not exec'd: once ssh returns we still have to say how to get
   back in or end the session. ssh's exit code is passed through. *)
let attach_here (a : Ssh.attach_info) =
  let rc =
    try Ssh.run_interactive a
    with Failure msg -> Util.log_error "%s" msg; exit 127
  in
  print_leave_note a;
  exit rc

let do_attach args =
  let id, state_dir, (a : Ssh.attach_info) = select_session ~verb:"attach" args in
  (* A VM `ls` shows as booting is a valid target: wait for its sshd
     rather than handing the user ssh's "connection refused". *)
  if not (Ssh.sshd_up a) then begin
    Util.log_info "%s is still booting; waiting for its sshd" id;
    if not (Ssh.wait_ready a) then begin
      Util.log_error "could not reach the guest's sshd";
      Util.log_info "  console:  tail -f %s/console.log" state_dir;
      exit 1
    end
  end;
  attach_here a

let do_down args =
  let id, state_dir, (a : Ssh.attach_info) = select_session ~verb:"down" args in
  if (not a.detached) && Ls.process_alive (launcher_pid_of state_dir) then begin
    (* Foreground with its launcher still alive: that launcher owns the
       VM's lifetime and tears down its own children on exit. Killing
       the VM from here would leave it waiting on a dead child. (A
       foreground VM whose launcher has died IS stoppable here — that is
       the "orphaned" case, and `down` is the only way to reap it.) *)
    Util.log_error
      "%s is running in the FOREGROUND — stop it from its own terminal \
       (log out of its console, or Ctrl-C), or re-launch without \
       --console to make it stoppable from here"
      id;
    exit 1
  end;
  if not (Ls.pid_is_runner a.runner_pid) then begin
    (* The recorded pid is alive but is no longer cloud-hypervisor — it
       was recycled. Signalling it would hit an unrelated process. *)
    Util.log_error
      "%s: recorded runner pid %d is not a VM any more (pid recycled); \
       the VM is already gone — `corral clean %s` to tidy up"
      id a.runner_pid id;
    exit 1
  end;
  Util.log_info "powering off %s (runner pid %d)" id a.runner_pid;
  (* SIGTERM lets cloud-hypervisor shut the guest down cleanly — vmm
     state flushed, tap and vhost sockets released — the same courtesy
     an attached session gets on Ctrl-C. *)
  (try Unix.kill a.runner_pid Sys.sigterm with Unix.Unix_error _ -> ());
  let deadline = Unix.gettimeofday () +. 20.0 in
  let rec wait () =
    if Ls.process_alive a.runner_pid then
      if Unix.gettimeofday () >= deadline then begin
        Util.log_warn "runner did not exit in 20s; sending SIGKILL";
        (try Unix.kill a.runner_pid Sys.sigkill with Unix.Unix_error _ -> ())
      end
      else (Unix.sleepf 0.3; wait ())
  in
  wait ();
  (* SIGKILL is not instant: give the kernel a moment to reap before
     deciding the VM is gone. Judged by /proc identity, not bare pid
     existence, so a recycled pid can't hold the teardown hostage. *)
  let deadline = Unix.gettimeofday () +. 5.0 in
  let rec gone () =
    if not (Ls.pid_is_runner a.runner_pid) then true
    else if Unix.gettimeofday () >= deadline then false
    else (Unix.sleepf 0.2; gone ())
  in
  if not (gone ()) then begin
    Util.log_error
      "%s: runner pid %d survived SIGKILL; slot and state dir %s left in        place" id a.runner_pid state_dir;
    exit 1
  end;
  (* The slot marker and the state dir (virtiofsd sockets, ssh keys) are
     only safe to drop once the VM is actually gone — and once it is,
     nothing else will drop them: a detached session has no launcher
     left to run its teardown. Leaving the dir for `clean` made every
     stopped session read "stale" in `ls`. The manifest stays, so it
     lists as "exited". *)
  (try Sys.remove (Printf.sprintf "%s/slot-%d.detached" state_base a.slot)
   with Sys_error _ -> ());
  Clean.remove_state_dir ~state_base state_dir;
  Util.log_info "stopped %s" id;
  exit 0

(* --- bare `corral`, on a terminal ----------------------------

   With no arguments the old behavior was to boot a foreground VM, and —
   if no policy was found — to boot a BUILT-IN one around whatever
   directory you happened to be standing in, a 10-20 minute build nobody
   asked for. It also ignored the likeliest intent: when this project
   already has a VM up, you almost certainly want a shell in it, not a
   second VM competing for a slot.

   So with no arguments AND a terminal, offer what the directory implies.
   Any explicit argument, or a non-tty stdin (scripts, CI, the e2e
   suite), keeps the old behavior untouched. *)

let ask prompt =
  print_string prompt;
  flush stdout;
  match input_line stdin with
  | line -> String.trim (String.lowercase_ascii line)
  | exception End_of_file -> ""

(* Returns true when the caller should go on to boot a VM; the chooser
   may also exec (attach) or exit on its own. *)
let interactive_default () =
  let project = try Resolver.find_project_root () with _ -> Sys.getcwd () in
  let source = Resolver.resolve_source ~project ~override:None in
  let mine =
    List.filter
      (fun (_, _, (a : Ssh.attach_info)) -> a.project = project)
      (running_attachables ())
  in
  Printf.printf "\n  %s\n" project;
  (match source with
   | Resolver.Override path ->
       Printf.printf "  policy   %s\n" path
   | Resolver.Default ->
       Printf.printf "  policy   none found under this project\n");
  (match mine with
   | [] -> Printf.printf "  running  nothing for this project\n"
   | l ->
       List.iter
         (fun (id, _, (a : Ssh.attach_info)) ->
           Printf.printf "  running  %s (slot %d)%s\n" id a.slot
             (if a.detached then " detached" else " in another terminal"))
         l);
  print_newline ();
  match (mine, source) with
  | (_ :: _), _ ->
      (* A VM is up. Attaching is the overwhelmingly likely intent. *)
      let ans =
        ask "  [a] attach  [n] new VM  [s] stop it  [q] quit   (a): "
      in
      if ans = "" || ans = "a" then do_attach []
      else if ans = "s" then do_down []
      else if ans = "n" then true
      else exit 0
  | [], Resolver.Override _ ->
      let ans =
        ask "  [d] start detached  [f] start here  [s] show policy  [q] quit   (d): "
      in
      if ans = "" || ans = "d" then (detach := true; true)
      else if ans = "f" then true
      else if ans = "s" then (show_only := true; true)
      else exit 0
  | [], Resolver.Default ->
      (* No policy: booting the built-in default shares THIS directory
         with an agent and costs a full guest build. Never the silent
         default — make it a decision. *)
      Util.log_warn
        "no policy under %s — a VM here would use the built-in default: \
         this whole directory shared read-write, egress limited to \
         api.anthropic.com"
        project;
      let ans =
        ask "  [y] boot it anyway  [q] quit   (q): "
      in
      if ans = "y" then true else exit 0

(* --- apptainer backend (#18) ---------------------------------------- *)

let apptainer_usage =
  {|usage:
  corral apptainer --policy PATH [OPTIONS] [--print]
  corral apptainer --policy PATH [OPTIONS] --submit [--detach]
  corral apptainer --policy PATH [OPTIONS] --attach-to JOBID [--detach]
  corral apptainer --policy PATH [--project DIR] [--session NAME] shell
  corral apptainer --policy PATH [--project DIR] sessions
  corral apptainer --policy PATH [--session NAME] slurm [status | approve JOBID | deny JOBID | pause | resume | cancel-all]
  corral apptainer --policy PATH --print-policy
  corral apptainer --policy PATH [OPTIONS] build [--local | --submit SBATCH_OPTS [--wait]] [--force]
  corral apptainer --policy PATH [OPTIONS] (push | pull [ID] | images [ID])

Run a policy as an Apptainer instance under Slurm instead of a microVM.
  --print            print the job script; stage nothing (default)
  --submit           stage the session and sbatch the job
  --attach-to JOBID  stage the session and run it inside an existing
                     allocation (srun --overlap); that job's CPUs and
                     memory apply, not policy.resources
  shell              open a login shell in the running instance (from
                     any node: it goes through srun --overlap)
  sessions           list this project's sessions: name, job, node, state
  slurm              jobs from the cage (apptainer.slurm.submit): status
                     shows the project's jobs, budget and limits (as key b
                     in corral ls); approve/deny a job held for approval
                     (askAbove); pause/resume the session's sbatch;
                     cancel-all its jobs
  --session NAME     a further session of the same project, in its own
                     job (e.g. one per worktree). Hostname, instance and
                     job name get -NAME (the job name not when NAME
                     only repeats it); $HOME is shared, so one agent
                     login serves all. Give it to shell too.
  --print-policy     print the policy as JSON, exported through this
                     binary's contract: what mkImage { policy = ...; }
                     builds an image from
  build              make the policy's image (apptainer.image, a SIF) from
                     the policy: nix build of mkImage, then apptainer build,
                     then the new SIF renamed over the old one. Alone it
                     prints the script; --local runs it here.
                     --submit SBATCH_OPTS sbatches it, with SBATCH_OPTS (one
                     string, required) on sbatch's command line as you
                     would type them there, e.g.
                       build --submit "--cpus-per-task=8 --mem=32G --time=4:00:00"
                     They win over the job's account, partition and exclude
                     (from apptainer.slurm). --wait waits for the job. An
                     image whose manifest already covers the policy is left
                     alone unless --force. Once the SIF is in place the build
                     writes its build manifest beside it (IMAGE.json: tool
                     versions, flake revision and inputs, sha256) and, with
                     apptainer.store, uploads both (push).
  push               write the image's build manifest beside it and upload
                     both to apptainer.store as a new build (s3://.../NAME/
                     ID.sif and ID.json, then latest.json). An image the
                     store already has is not sent again.
  pull [ID]          fetch build ID (default: apptainer.store.id, else the
                     newest) from the store over the image
  images [ID]        list the store's builds (* newest, = the image here);
                     with ID, print that build's manifest

With apptainer.store, --submit and --attach-to first fetch the build the
store names (store.id, else the newest) when the image here is missing or
another build; when the store cannot be read they start from the image
here, as it is. The `aws` CLI does the transfers.

Before --submit and --attach-to, the image's manifest (written by mkImage)
is compared with the policy: a tool or R package the policy lists and the
image lacks stops the start, with what to rebuild. --ignore-image-mismatch
starts anyway; `build` makes a new one.

--submit and --attach-to wait for the session to be ready, then open its
shell; leaving that shell leaves the session running, and prints how to
get back in and how to stop it (scancel JOBID; for --attach-to, only the
session's step). `shell` prints the same note. If the job has ended
(time limit, scancel, ...), the note says why and what to type to carry
on: the restart command, the directories the cage's shells were in, and
the Claude/Codex sessions to resume. With --detach (or when stdin is not
a terminal) they return at once instead.

The policy's `apptainer` section carries what only this host needs:
image, slurm account/partition/time/gpu/exclude, extra binds (optional ones are
skipped when missing) and env. Keep the shared policy as it is and put
them in a host file that merges into it:

  (import "microvm.ncl") & {
    project | force = "/path/to/project/here",
    apptainer = {
      image = "/path/to/tools.sif",
      slurm = { account = "acct", partition = "small", time = "08:00:00",
                exclude = ["node07"] },
      binds = [ { source = "/scratch/cache", readOnly = true, optional = true } ],
      env = { NAME = "value" },
      # for `build`: a site flake whose `default` calls mkImage (overlays,
      # extraTools); Nix from a writable Apptainer sandbox
      build = { flake = "/path/to/site-image", nixSandbox = "/scratch/nix-sandbox" },
    },
  }

Options (each overrides the policy's apptainer section):
  --image REF        SIF path or docker://... built by mkImage
                     (else apptainer.image, else $CORRAL_IMAGE)
  --project DIR      host dir bound at /work (default: the policy's project
                     if it exists here, else the current directory)
  --time T  --partition P  --account A
                     passed to sbatch
  --gpu GRES         sbatch --gres (e.g. gpu:1); also adds --nv
  --job-name NAME    sbatch --job-name (else slurm.jobName, else
                     guest.hostname); the job's comment is "corral"
  --exclude NODES    sbatch --exclude, comma-separated; added to the
                     policy's slurm.exclude
  --no-exclude-launch-node
                     let the job land on the node --submit runs on (by
                     default it is excluded when it is a Slurm node, e.g.
                     an interactive desktop job's; slurm.excludeLaunchNode)
  --egress MODE      fenced (default), unfenced or airgap, as for a VM
  --bind SRC[:DST[:ro]]
                     extra bind, repeatable, after the policy's
  --env NAME=VALUE   exported in the cage's login profile after the
                     policy's env and apptainer.env, repeatable

A policy that imports the contract from the NixOS host path (directly
or through an imported .ncl) is exported against $CORRAL_CONTRACT
(or <prefix>/share/corral/contract.ncl next to this binary) when
that path does not exist.
|}

let installed_contract = "/run/current-system/sw/share/corral/contract.ncl"

let replace_all ~sub ~by s =
  let n = String.length sub in
  let b = Buffer.create (String.length s) in
  let rec go i =
    if i > String.length s - n then Buffer.add_string b (String.sub s i (String.length s - i))
    else if String.sub s i n = sub then (Buffer.add_string b by; go (i + n))
    else (Buffer.add_char b s.[i]; go (i + 1))
  in
  go 0;
  Buffer.contents b

let local_contract () =
  match Sys.getenv_opt "CORRAL_CONTRACT" with
  | Some p when p <> "" -> Some p
  | _ ->
      let prefix = Filename.dirname (Filename.dirname Sys.executable_name) in
      let c = Filename.concat prefix "share/corral/contract.ncl" in
      if Sys.file_exists c then Some c else None

(* Every [import "X"] string in a Nickel source, in order. *)
let ncl_imports text =
  let key = "import \"" in
  let k = String.length key and n = String.length text in
  let rec go i acc =
    if i > n - k then List.rev acc
    else if String.sub text i k = key then
      match String.index_from_opt text (i + k) '"' with
      | Some j -> go (j + 1) (String.sub text (i + k) (j - i - k) :: acc)
      | None -> List.rev acc
    else go (i + 1) acc
  in
  go 0 []

(* Export a policy whose contract import names the NixOS host path, on a
   host that has no such path: a sibling copy imports the local contract
   instead. The same goes for any .ncl it imports that does (a host file
   built on the shared policy, `(import "microvm.ncl") & { ... }`): that
   one gets a rewritten sibling copy too, and the importer names the copy
   by its absolute path. Sibling copies keep the other relative imports
   resolving. *)
let export_policy path =
  if Sys.file_exists installed_contract then Resolver.nickel_export path
  else begin
    let tmps = ref [] in
    let cleanup () = List.iter (fun f -> try Sys.remove f with Sys_error _ -> ()) !tmps in
    let contract =
      lazy
        (match local_contract () with
         | Some c -> c
         | None ->
             cleanup ();
             Util.log_error
               "%s imports %s, which is not on this host; set CORRAL_CONTRACT \
                to a copy of policy/contract.ncl"
               path installed_contract;
             exit 2)
    in
    (* [Some copy] when [file] (or something it imports) needed the
       rewrite; [None] to use it as it is. *)
    let rec rewrite seen file =
      if List.mem file seen || not (Sys.file_exists file) then None
      else
        let text = Util.read_file file in
        let dir = Filename.dirname file in
        let text' =
          List.fold_left
            (fun t imp ->
              if imp = installed_contract then
                replace_all ~sub:("import \"" ^ imp ^ "\"")
                  ~by:("import \"" ^ Lazy.force contract ^ "\"") t
              else if Filename.check_suffix imp ".ncl" then
                let target = if Filename.is_relative imp then Filename.concat dir imp else imp in
                match rewrite (file :: seen) target with
                | Some copy -> replace_all ~sub:("import \"" ^ imp ^ "\"") ~by:("import \"" ^ copy ^ "\"") t
                | None -> t
              else t)
            text (ncl_imports text)
        in
        if text' = text then None
        else begin
          let dir = if Filename.is_relative dir then Filename.concat (Sys.getcwd ()) dir else dir in
          let tmp =
            Filename.concat dir
              (Printf.sprintf ".%s.corral-%d.ncl"
                 (Filename.remove_extension (Filename.basename file)) (Unix.getpid ()))
          in
          Util.write_file tmp text';
          tmps := tmp :: !tmps;
          Some tmp
        end
    in
    match rewrite [] path with
    | None -> Resolver.nickel_export path
    | Some tmp -> Fun.protect ~finally:cleanup (fun () -> Resolver.nickel_export tmp)
  end

let is_file f = Sys.file_exists f && not (Sys.is_directory f)

(* etc/, home/, run/ and empty/ of a container session (Apptainer or
   Docker): the same cage either way. *)
let stage_cage ?(extra_env = []) ?home ~backend ~source ~s (p : Policy.t) =
  let etc_dir = s ^ "/etc" in
  let home_dir = match home with Some h -> h | None -> s ^ "/home" in
  Util.rm_rf etc_dir;
  List.iter
    (fun (d, perm) -> Util.mkdir_p ~perm d)
    [ (s, 0o700); (etc_dir, 0o700); (home_dir, 0o700); (s ^ "/run", 0o700);
      (s ^ "/empty", 0o500) ];
  Stage.all ~backend ~etc_dir ~source p;
  Mirage_crypto_rng_unix.use_default ();
  if Apptainer.fenced p then begin
    Stage.proxy_ca ~etc_dir (Proxy_ca.generate_ca ());
    Stage.proxy_auth_config ~etc_dir p.proxy_auth
  end;
  Stage.session_id ~etc_dir (Session_manifest.generate_id ());
  Util.write_file ~perm:0o644 (etc_dir ^ "/profile.sh") (Apptainer.profile ~extra_env p);
  Util.write_file ~perm:0o644 (etc_dir ^ "/gitconfig") (Apptainer.gitconfig p);
  Util.write_file ~perm:0o755 (etc_dir ^ "/init.sh") (Apptainer.init_script p);
  Util.mkdir_p ~perm:0o755 (etc_dir ^ "/bin");
  List.iter
    (fun (name, script) -> Util.write_file ~perm:0o755 (etc_dir ^ "/bin/" ^ name) script)
    (Apptainer.wrappers p);
  (* The backend's inside skill, installed for every agent by init.sh. *)
  (let name, text = Skills.inside backend in
   let dir = etc_dir ^ "/skills/" ^ name in
   Util.mkdir_p ~perm:0o755 dir;
   Util.write_file ~perm:0o644 (dir ^ "/SKILL.md") text);
  (* The agent bus and rex panes (docs/dev/panes.md). *)
  if p.apptainer.panes.enable then begin
    Util.write_file ~perm:0o755 (etc_dir ^ "/bin/" ^ Panes.client_name) Panes.client_script;
    Util.write_file ~perm:0o755 (etc_dir ^ "/bin/" ^ Panes.edit_name) Panes.edit_script;
    Util.write_file ~perm:0o644 (etc_dir ^ "/claude-settings.json") Panes.claude_settings;
    Util.write_file ~perm:0o644 (etc_dir ^ "/codex-hooks.json") Panes.codex_hooks;
    (* Host dirs for the mailbox and bus mounts, and their mount points
       in $S/run (cage-writable: whatever the cage left there, a link
       included, is replaced by a real directory). *)
    List.iter (fun d -> Util.mkdir_p ~perm:0o700 d) (Panes.host_dirs ~s);
    List.iter
      (fun d ->
        (match Unix.lstat d with
         | st when st.st_kind = Unix.S_DIR -> ()
         | _ -> Unix.unlink d
         | exception Unix.Unix_error (Unix.ENOENT, _, _) -> ());
        Util.mkdir_p ~perm:0o700 d)
      ((s ^ "/run/panes") :: Panes.mount_points ~s)
  end;
  (* Home-state files (e.g. an agent's login state next to its config
     dir): seeded once from the host's $HOME, as the microVM launcher
     does; after that the cage's own copy persists in home/. *)
  (if p.auth = Policy.Bind then
     match Sys.getenv_opt "HOME" with
     | None -> ()
     | Some host_home ->
         List.iter
           (fun (a : Policy.agent) ->
             List.iter
               (fun f ->
                 let src = Filename.concat host_home f
                 and dst = Filename.concat home_dir f in
                 if Sys.file_exists src && not (Sys.file_exists dst) then
                   Util.copy_file ~perm:0o600 src dst)
               a.home_state_files)
           (Policy.agents p))

(* A mount point under $S/run (cage-writable): whatever the cage left
   there, a link included, becomes a real directory. *)
let real_dir d =
  (match Unix.lstat d with
   | st when st.st_kind = Unix.S_DIR -> ()
   | _ -> Unix.unlink d
   | exception Unix.Unix_error (Unix.ENOENT, _, _) -> ());
  Util.mkdir_p ~perm:0o700 d

let self_path () = try Unix.realpath Sys.executable_name with _ -> Sys.executable_name

(* The policy's guardrails (apptainer.slurm.submit) for the broker: 0 and
   "" are no limit; a bad size or time stops the staging. *)
let slurm_guard (u : Policy.submit) =
  let pos n = if n > 0 then Some n else None in
  let posf x = if x > 0. then Some x else None in
  let mem k v =
    if v = "" then None
    else
      match Slurm_broker.mem_mb v with
      | Some m when m > 0 -> Some m
      | _ -> Util.log_error "apptainer.slurm.submit.%s: %S is not a size (e.g. 64G)" k v; exit 2
  in
  ignore (mem "defaultMem" u.sub_default_mem);
  { Slurm_broker.max_jobs = pos u.sub_max_jobs;
    max_array_tasks = pos u.sub_max_array_tasks;
    max_submits_per_hour = pos u.sub_max_submits_per_hour;
    max_mem_mb = mem "maxMem" u.sub_max_mem;
    max_mem_job_mb = mem "maxMemPerJob" u.sub_max_mem_per_job;
    default_mem = (if u.sub_default_mem = "" then None else Some u.sub_default_mem);
    max_cpu_hours = posf u.sub_max_cpu_hours;
    cpu_hours_window =
      (match Slurm_broker.parse_time u.sub_cpu_hours_window with
       | Some t when t > 0 -> t
       | _ ->
           Util.log_error "apptainer.slurm.submit.cpuHoursWindow: %S is not a time (H:M:S or D-H:M:S)"
             u.sub_cpu_hours_window;
           exit 2);
    ask_cpus = pos u.sub_ask_cpus;
    ask_tasks = pos u.sub_ask_tasks;
    ask_cpu_hours = posf u.sub_ask_cpu_hours;
    ask_mem_mb = mem "askAbove.mem" u.sub_ask_mem }

(* Slurm from the cage (docs/dev/slurm.md): the shims and job-init.sh in
   etc/, the broker's host-only dir, its limits, the job runner. *)
let stage_slurm ~s (p : Policy.t) (o : Apptainer.opts) =
  let u = p.apptainer.submit in
  let max_time =
    match Slurm_broker.parse_time u.sub_max_time with
    | Some t when t > 0 -> t
    | _ ->
        Util.log_error "apptainer.slurm.submit.maxTime: %S is not a time (H:M:S or D-H:M:S)" u.sub_max_time;
        exit 2
  in
  let etc_dir = s ^ "/etc" in
  List.iter
    (fun n -> Util.write_file ~perm:0o755 (etc_dir ^ "/bin/" ^ n) Slurm_broker.shim_script)
    Slurm_broker.commands;
  Util.write_file ~perm:0o644 (etc_dir ^ "/job-init.sh") (Apptainer.job_init p);
  List.iter (fun d -> Util.mkdir_p ~perm:0o700 d) (Slurm_broker.host_dirs ~s);
  List.iter real_dir ((s ^ "/run/slurm") :: Slurm_broker.mount_points ~s);
  let runner = Slurm_broker.runner_file ~s in
  Util.write_file ~perm:0o700 runner (Apptainer.job_runner ~is_file p o);
  let c =
    { Slurm_broker.max_cpus = u.sub_max_cpus;
      array_throttle = u.sub_array_throttle;
      account = (match u.sub_account with Some a -> Some a | None -> o.account);
      partitions =
        (match (u.sub_partitions, o.partition) with [], Some pt -> [ pt ] | ps, _ -> ps);
      max_time;
      runner;
      guard = slurm_guard u }
  in
  Util.write_file ~perm:0o600 (Slurm_broker.config_file ~s)
    (Yojson.Safe.pretty_to_string (Slurm_broker.config_to_json c));
  (* srun, sinfo, sacctmgr: answered in the cage (Snakemake's slurm executor). *)
  List.iter
    (fun (n, script) -> Util.write_file ~perm:0o755 (etc_dir ^ "/bin/" ^ n) script)
    (Slurm_broker.local_shims c)

let stage_apptainer ?(extra_env = []) ~source (p : Policy.t) (o : Apptainer.opts) =
  let s = Apptainer.session_dir o in
  stage_cage ~extra_env ~home:(Apptainer.home_dir o) ~backend:Render.Apptainer ~source ~s p;
  if p.apptainer.submit.sub_enable then stage_slurm ~s p o;
  Util.write_file ~perm:0o700 (s ^ "/job.sh") (Apptainer.job_script ~is_file ~corral:(self_path ()) p o);
  s ^ "/job.sh"

let do_apptainer args =
  let policy = ref None and image = ref None
  and project = ref None and time = ref None and partition = ref None
  and account = ref None and gpu = ref None and extra = ref []
  and mode = ref `Print and egress = ref None and detach = ref false
  and extra_env = ref [] and exclude = ref [] and exclude_launch_node = ref None
  and ignore_mismatch = ref false and job_name = ref None and session = ref None
  and build = ref (List.mem "build" args) and force = ref false and wait = ref false
  and sbatch_opts = ref "" and store_cmd = ref None in
  let bad fmt =
    Printf.ksprintf (fun s -> Util.log_error "%s" s; prerr_string apptainer_usage; exit 2) fmt
  in
  (* What `build --submit` must not take for its sbatch options: a word
     of this command line, not of sbatch's. *)
  let corral_flags =
    [ "--wait"; "--force"; "--local"; "--print"; "--detach"; "--print-policy";
      "--ignore-image-mismatch"; "--no-exclude-launch-node"; "--submit"; "build" ]
  in
  let rec parse = function
    | [] -> ()
    | ("-h" | "--help") :: _ -> print_string apptainer_usage; exit 0
    | "--policy" :: v :: r -> policy := Some v; parse r
    | "--image" :: v :: r -> image := Some v; parse r
    | "--project" :: v :: r -> project := Some v; parse r
    | "--time" :: v :: r -> time := Some v; parse r
    | "--partition" :: v :: r -> partition := Some v; parse r
    | "--account" :: v :: r -> account := Some v; parse r
    | "--gpu" :: v :: r -> gpu := Some v; parse r
    | "--exclude" :: v :: r ->
        exclude := !exclude @ List.filter (( <> ) "") (String.split_on_char ',' v);
        parse r
    | "--no-exclude-launch-node" :: r -> exclude_launch_node := Some false; parse r
    | "--job-name" :: v :: r -> job_name := Some v; parse r
    | "--session" :: v :: r ->
        (match Apptainer.check_session_name v with
         | Ok n -> session := Some n
         | Error e -> bad "apptainer: %s" e);
        parse r
    | "--egress" :: v :: r ->
        (egress :=
           match v with
           | "fenced" | "allowlist" -> Some Policy.Allowlist
           | "unfenced" | "noblock" -> Some Policy.Unrestricted
           | "airgap" | "block" -> Some Policy.Airgap
           | _ -> bad "apptainer: --egress expects fenced, unfenced or airgap");
        parse r
    | "--bind" :: v :: r ->
        (match Apptainer.parse_bind v with
         | Ok b -> extra := !extra @ [ b ]
         | Error e -> bad "%s" e);
        parse r
    | "--env" :: v :: r ->
        (match String.index_opt v '=' with
         | Some i when i > 0
                       && String.for_all
                            (fun c -> c = '_' || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')
                                      || (c >= '0' && c <= '9'))
                            (String.sub v 0 i) ->
             extra_env := !extra_env @ [ (String.sub v 0 i, String.sub v (i + 1) (String.length v - i - 1)) ]
         | _ -> bad "apptainer: --env expects NAME=VALUE");
        parse r
    | "--print" :: r -> mode := `Print; parse r
    | "--print-policy" :: r -> mode := `Print_policy; parse r
    | "--ignore-image-mismatch" :: r -> ignore_mismatch := true; parse r
    (* For build, --submit takes the job's sbatch options (#33): the size
       of a build is the cluster's business, not the policy's. *)
    | "--submit" :: v :: r
      when !build && String.trim v <> "" && not (List.mem v corral_flags) ->
        sbatch_opts := v; mode := `Submit; parse r
    | "--submit" :: _ when !build ->
        bad "apptainer: build --submit needs the job's sbatch options as one string, e.g.\n  \
             build --submit \"--cpus-per-task=8 --mem=32G --time=4:00:00\""
    | "--submit" :: r -> mode := `Submit; parse r
    | "--detach" :: r -> detach := true; parse r
    | "--attach-to" :: v :: r -> mode := `Attach v; parse r
    | "shell" :: r -> mode := `Shell; parse r
    | "sessions" :: r -> mode := `Sessions; parse r
    | "slurm" :: ("status" | "pause" | "resume" | "cancel-all" as c) :: r -> mode := `Slurm (c, None); parse r
    | "slurm" :: ("approve" | "deny" as c) :: id :: r -> mode := `Slurm (c, Some id); parse r
    | [ "slurm" ] -> mode := `Slurm ("status", None)
    | "slurm" :: w :: _ ->
        bad "apptainer slurm: %S: one of status, approve JOBID, deny JOBID, pause, resume, cancel-all" w
    (* Started by `shell` itself, on the user's rex host. *)
    | "panes-broker" :: "--pane" :: v :: r -> mode := `Panes_broker v; parse r
    | "build" :: r -> build := true; parse r
    | "push" :: r -> store_cmd := Some `Push; parse r
    | ("pull" | "images" as c) :: r ->
        let id, r =
          match r with
          | v :: r' when String.length v > 0 && v.[0] <> '-' ->
              if not (Image_store.is_id v) then bad "apptainer: %s: not a build id: %S" c v;
              (Some v, r')
          | _ -> (None, r)
        in
        store_cmd := Some (if c = "pull" then `Pull id else `Images id);
        parse r
    | "--local" :: r -> mode := `Local; parse r
    | "--force" :: r -> force := true; parse r
    | "--wait" :: r -> wait := true; parse r
    | a :: _ -> bad "apptainer: unknown argument %S" a
  in
  parse args;
  (match !build, !mode with
   | true, (`Print | `Local | `Submit) -> ()
   | true, _ -> bad "apptainer: build takes --print, --local or --submit"
   | false, `Local -> bad "apptainer: --local is for build"
   | false, _ -> if !force || !wait then bad "apptainer: --force and --wait are for build");
  if !store_cmd <> None && (!build || !mode <> `Print) then
    bad "apptainer: push, pull and images take no build, --submit, --attach-to or --local";
  let path =
    match !policy with
    | Some p -> p
    | None -> (
        let root = try Resolver.find_project_root () with _ -> Sys.getcwd () in
        match Resolver.resolve_source ~project:root ~override:None with
        | Resolver.Override p -> p
        | Resolver.Default -> bad "apptainer: no policy found; pass --policy")
  in
  let p =
    match Policy.of_json (export_policy path) with
    | Ok p -> p
    | Error m -> Util.log_error "parse %s: %s" path m; exit 2
  in
  let policy_json = Yojson.Safe.pretty_to_string (Policy.to_json p) in
  if !mode = `Print_policy then begin
    print_endline policy_json;
    exit 0
  end;
  let policy_project = p.project in
  let project =
    match !project with
    | Some d -> d
    | None -> if Sys.file_exists p.project then p.project else Sys.getcwd ()
  in
  let p =
    match !egress with
    | None -> p
    | Some m ->
        if m = Policy.Unrestricted then
          Util.log_warn "WARNING \xe2\x80\x94 --egress unfenced: the cage uses the host's network, no allowlist";
        { p with egress = { p.egress with mode = m } }
  in
  let p = fully_resolve { p with project } in
  let base_hostname = p.guest.hostname in
  (* A named session is told apart everywhere it shows: the prompt's
     hostname, the instance, the job name. *)
  let p =
    match !session with
    | None -> p
    | Some n ->
        let h = Option.value p.guest.hostname ~default:"corral" in
        { p with guest = { p.guest with hostname = Some (h ^ "-" ^ n) } }
  in
  let state_dir = Option.get p.state_dir in
  let instance =
    "corral-" ^ (match p.guest.hostname with Some h -> h | None -> "session")
  in
  (* The command line wins over the policy's apptainer section, which wins
     over $CORRAL_IMAGE. *)
  let a = p.apptainer in
  let ( |? ) x y = match x with Some _ -> x | None -> y in
  (* What the job is, without "corral": the job's comment says that.
     --job-name is taken as given; otherwise a session adds its name,
     unless that only repeats the job's. *)
  let base_job_name =
    Option.value (!job_name |? a.job_name |? base_hostname) ~default:"corral"
  in
  let session_job_name =
    match !job_name, !session with
    | None, Some n when String.lowercase_ascii n <> String.lowercase_ascii base_job_name ->
        base_job_name ^ "-" ^ n
    | _ -> base_job_name
  in
  let image_or_die () =
    match !image |? a.image |? Sys.getenv_opt "CORRAL_IMAGE" with
    | Some i when i <> "" -> i
    | _ -> bad "apptainer: no image: set apptainer.image in the policy, --image or $CORRAL_IMAGE"
  in
  let policy_binds =
    List.filter_map
      (fun (b : Policy.apptainer_bind) ->
        if b.optional && not (Sys.file_exists b.src) then begin
          Util.log_info "optional bind %s: not on this host, skipped" b.src;
          None
        end
        else Some { Apptainer.src = b.src; dst = b.dst; ro = b.ro })
      a.binds
  in
  let extra_env =
    a.site_env @ !extra_env
    @ match !session with Some n -> [ ("CORRAL_SESSION", n) ] | None -> []
  in
  (* The node this runs on, if Slurm knows it as a node: --submit from an
     interactive job (a desktop session, say) would otherwise often land
     the cage on that same node. A login node is not a Slurm node, and
     without sinfo there is nothing to exclude. *)
  let launch_node () =
    let host = List.hd (String.split_on_char '.' (Unix.gethostname ())) in
    match
      Util.subprocess_capture_stdout ~stdin_dev_null:true ~stderr_dev_null:true
        ~prog:"sinfo" ~args:[| "sinfo"; "-h"; "-N"; "-n"; host; "-o"; "%N" |] ()
    with
    | Unix.WEXITED 0, out when String.trim out <> "" -> Some host
    | _ -> None
    | exception _ -> None
  in
  let exclude =
    lazy
    (let base = a.exclude @ !exclude in
    let self =
      if Option.value !exclude_launch_node ~default:a.exclude_launch_node then
        match launch_node () with
        | Some h when not (List.mem h base) ->
            Util.log_info "excluding the launch node %s (--no-exclude-launch-node to allow it)" h;
            [ h ]
        | _ -> []
      else []
    in
    base @ self)
  in
  let opts () : Apptainer.opts =
    { image = image_or_die (); state_dir; instance; project;
      time = !time |? a.time; partition = !partition |? a.partition;
      account = !account |? a.account; gpu = !gpu |? a.gpu;
      exclude =
        (match !mode with
         | `Attach _ | `Shell | `Sessions | `Slurm _ | `Print_policy | `Local -> []
         | _ -> Lazy.force exclude);
      job_name = Some session_job_name;
      session = !session;
      extra_binds = policy_binds @ !extra }
  in
  let s = Apptainer.session_dir_of ~state_dir !session in
  (* How to reconnect, as the user would type it: a wrapper script sets
     CORRAL_SHELL_HINT; otherwise this binary's own path, which works
     whether or not it is on PATH. *)
  let hint_with last =
    match Sys.getenv_opt "CORRAL_SHELL_HINT" with
    | Some h when h <> "" ->
        (* The wrapper's command for `shell`; the same with [last] in its place. *)
        if String.ends_with ~suffix:" shell" h then
          String.sub h 0 (String.length h - 6) ^ " " ^ last
        else h
    | _ ->
        let abs f = if Filename.is_relative f then Filename.concat (Sys.getcwd ()) f else f in
        (* Quoted only where the shell needs it. *)
        let shq w =
          if w <> ""
             && String.for_all
                  (fun c ->
                    (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
                    || String.contains "/._-+=:,@%" c)
                  w
          then w
          else Filename.quote w
        in
        (* `corral` when that is this binary on PATH. *)
        let self =
          let me = try Unix.realpath Sys.executable_name with _ -> Sys.executable_name in
          let on_path =
            List.exists
              (fun d ->
                d <> ""
                && (try Unix.realpath (Filename.concat d "corral") = me with _ -> false))
              (String.split_on_char ':' (Option.value (Sys.getenv_opt "PATH") ~default:""))
          in
          if on_path then "corral" else Sys.executable_name
        in
        String.concat " "
          (List.map shq
             ([ self; "apptainer"; "--policy"; abs path ]
              @ (if project = policy_project then [] else [ "--project"; project ])
              @ (match !session with Some n -> [ "--session"; n ] | None -> [])
              @ [ last ]))
  in
  let shell_hint = hint_with "shell" in
  (* The pane broker (docs/dev/panes.md) runs on this host, the user's
     rex host, for the session's whole job. Started detached; a broker
     that finds a live one holding the session's lock exits, so starting one
     per `shell` is harmless. *)
  let abs_policy = if Filename.is_relative path then Filename.concat (Sys.getcwd ()) path else path in
  let start_broker ~pane =
    let argv =
      [ self_path (); "apptainer"; "--policy"; abs_policy ]
      @ (if project = policy_project then [] else [ "--project"; project ])
      @ (match !session with Some n -> [ "--session"; n ] | None -> [])
      @ [ "panes-broker"; "--pane"; pane ]
    in
    Util.mkdir_p ~perm:0o700 (Panes.host_dir ~s);
    match Unix.fork () with
    | 0 -> (
        ignore (Unix.setsid ());
        match Unix.fork () with
        | 0 ->
            (try
               let log =
                 Unix.openfile (Panes.log_file ~s) [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_APPEND ] 0o600
               in
               let null = Unix.openfile "/dev/null" [ Unix.O_RDONLY ] 0 in
               Unix.dup2 null Unix.stdin;
               Unix.dup2 log Unix.stdout;
               Unix.dup2 log Unix.stderr;
               Unix.execv (List.hd argv) (Array.of_list argv)
             with _ -> ());
            Unix._exit 127
        | _ -> Unix._exit 0)
    | child -> ignore (Unix.waitpid [] child)
  in
  (* How to end the session's job [id]. A session started with --attach-to
     runs as one step of someone else's allocation: scancel of the job
     would end all of it. *)
  let stop_command id =
    let read f = Option.map String.trim (Util.read_file_opt (s ^ "/" ^ f)) in
    if id = "none" then Printf.sprintf "apptainer instance stop %s" instance
    else if Sys.file_exists (s ^ "/attached") then
      match read "job.step" with
      | Some st when st <> "" -> Printf.sprintf "scancel %s.%s   (its step: scancel %s would end the whole allocation)" id st id
      | _ -> Printf.sprintf "srun --overlap --jobid %s apptainer instance stop %s" id instance
    else Printf.sprintf "scancel %s" id
  in
  let open_shell () =
    let id =
      match Util.read_file_opt (s ^ "/job.id") with
      | Some id -> String.trim id
      | None ->
          let others =
            List.map
              (fun (n, _) -> match n with Some n -> "--session " ^ n | None -> "(unnamed)")
              (Apptainer.sessions ~state_dir)
          in
          Util.log_error "apptainer: no session under %s (start one with --submit or --attach-to)%s" s
            (if others = [] then "" else "; this project has: " ^ String.concat ", " others);
          exit 2
    in
    (* In rex, with the agent bus on: make sure the pane broker runs,
       and tell the cage shell its pane id (the registry's [pane]). The
       broker never types into this pane: it can return to a host shell,
       and it has no nonce. *)
    let pane =
      match Sys.getenv_opt "REX_BLOCK" with
      | Some b when p.apptainer.panes.enable && b <> "" && Panes.is_name b -> Some b
      | _ -> None
    in
    (match pane with Some b when id <> "none" -> start_broker ~pane:b | _ -> ());
    let inner =
      Apptainer.shell_command
        ~env:(match pane with Some b -> [ ("CORRAL_PANE", b) ] | None -> [])
        ~instance ()
    in
    let argv =
      if id = "none" then inner
      else [ "srun"; "--overlap"; "--jobid"; id; "--pty" ] @ inner
    in
    (* Spawned, not exec'd, as for a VM: once the shell returns, take
       the terminal back (a TUI killed with the job leaves it in its
       modes), then say how to get back in and how to end the session.
       Its exit code is passed through. *)
    let rc = Util.run_interactive argv in
    let read f = Option.map String.trim (Util.read_file_opt (s ^ "/" ^ f)) in
    let capture prog args =
      match
        Util.subprocess_capture_stdout ~stdin_dev_null:true ~stderr_dev_null:true ~prog
          ~args:(Array.of_list (prog :: args)) ()
      with
      | Unix.WEXITED 0, out -> Some out
      | _ -> None
      | exception _ -> None
    in
    (* How the job ended, from sacct; None while sacct calls it live. *)
    let sacct () =
      match capture "sacct" [ "-j"; id; "-X"; "-n"; "-P"; "-o"; "State,Elapsed,Timelimit" ] with
      | None -> `Unknown
      | Some out -> (
          match Resume.parse_sacct out with
          | Some e when Resume.is_live_state (List.hd (String.split_on_char ' ' e.state)) -> `Live
          | Some e -> `Ended (Some e)
          | None -> `Unknown)
    in
    (* COMPLETING (just after scancel or a time limit) counts as ended:
       the cage is going away. squeue that no longer knows the job: ask
       sacct; both unreachable: assume it is still there. *)
    let status_now () =
      if id = "none" then `Running
      else
        match capture "squeue" [ "-h"; "-j"; id; "-o"; "%T" ] with
        | Some out when String.trim out <> "" ->
            if Resume.is_live_state out then `Running
            else (match sacct () with `Ended e -> `Ended e | `Live | `Unknown -> `Ended None)
        | Some _ | None -> ( match sacct () with `Ended e -> `Ended e | `Live | `Unknown -> `Running)
    in
    (* A shell killed by a signal (its step ended at a time limit
       or by scancel) may beat Slurm to marking the job: look again for a
       few seconds before calling it running. *)
    let status =
      let rec go n =
        match status_now () with
        | `Running when rc >= 128 && n > 0 -> Unix.sleepf 2.; go (n - 1)
        | st -> st
      in
      go 5
    in
    match status with
    | `Ended e ->
        let home = Apptainer.home_dir_of ~state_dir in
        (* The job's start: job.node is written when it starts running. *)
        let since =
          try (Unix.stat (s ^ "/job.node")).Unix.st_mtime -. 60. with Unix.Unix_error _ -> 0.
        in
        let sessions =
          Resume.agent_sessions ~home ~since
            (List.map (fun (a : Policy.agent) -> (a.preset, a.config_dir)) (Policy.agents p))
        in
        let restart =
          hint_with "--submit"
          ::
          (match read "attached" with
          | Some j when j <> "" -> [ Printf.sprintf "(or --attach-to a live allocation; it ran in %s)" j ]
          | _ -> [])
        in
        let title =
          Printf.sprintf "job %s has ended%s" id (match e with Some e -> ": " ^ Resume.describe e | None -> "")
        in
        (* The terminal's width, so a box too wide for it stays open on
           the right instead of wrapping. *)
        let width =
          if not (Unix.isatty Unix.stderr) then None
          else
            match
              Util.subprocess_capture_stdout ~stderr_dev_null:true ~prog:"stty" ~args:[| "stty"; "size" |] ()
            with
            | Unix.WEXITED 0, out -> (
                match String.split_on_char ' ' (String.trim out) with
                | [ _; w ] -> Option.bind (int_of_string_opt w) (fun w -> if w > 0 then Some w else None)
                | _ -> None)
            | _ -> None
            | exception _ -> None
        in
        let lines =
          Resume.box ?width ~border:(Util.ansi "36") ~head:(Util.ansi "1") ~title
            (Resume.note ~restart ~dirs:(Resume.shell_dirs ~home ~session:!session) ~sessions)
        in
        List.iter prerr_endline lines;
        flush stderr;
        exit rc
    | `Running ->
      let node = match read "job.node" with Some n when n <> "" -> " on " ^ n | _ -> "" in
      Util.log_info "left the session running (%s%s)"
        (if id = "none" then "instance " ^ instance else "job " ^ id) node;
      Util.log_info "  back in: %s" shell_hint;
      Util.log_info "  stop:    %s" (stop_command id);
      exit rc
  in
  (* What `corral ls` reads to list this session without the policy. *)
  let register_cage () =
    Cage.register ~xdg_state_home:(xdg_state_home ())
      { Cage.backend = Cage.Apptainer; dir = s; project; session = !session; instance;
        runtime = []; job_id = None; node = None }
  in
  let ready_file = s ^ "/run/ready" in
  (* A marker from an earlier session would read as this one being ready. *)
  let clear_ready () = try Sys.remove ready_file with Sys_error _ -> () in
  (* Wait for init.sh's ready marker while the job lives; report each
     change of the job's state (PENDING with its reason, RUNNING). *)
  let wait_ready jobid =
    let squeue () =
      match
        Util.subprocess_capture_stdout ~stdin_dev_null:true ~stderr_dev_null:true
          ~prog:"squeue" ~args:[| "squeue"; "-h"; "-j"; jobid; "-o"; "%T %R" |] ()
      with
      | Unix.WEXITED 0, out -> Some (String.trim out)
      | _ -> None
    in
    let last = ref "" in
    let rec loop () =
      match Util.read_file_opt ready_file with
      | Some r when String.trim r = "ok" -> ()
      | Some _ ->
          Util.log_error "session startup failed; see the startup log in the cage's ~/.corral/";
          exit 1
      | None -> (
          match squeue () with
          | Some "" ->
              Util.log_error "job %s ended before the session was ready; see %s/job-%s.log" jobid s jobid;
              exit 1
          | Some st ->
              if st <> !last then (Util.log_info "job %s: %s" jobid st; last := st);
              Unix.sleepf 3.;
              loop ()
          | None -> Unix.sleepf 3.; loop ())
    in
    loop ()
  in
  let interactive = (not !detach) && Unix.isatty Unix.stdin in
  let then_shell jobid =
    if interactive then begin
      Util.log_info "waiting for the session (Ctrl-C stops waiting; the job keeps going)";
      wait_ready jobid;
      Util.log_info "session ready; leaving this shell leaves it running. Later: %s" shell_hint;
      open_shell ()
    end
    else Util.log_info "  %s" shell_hint
  in
  (* #22: a policy that lists a tool its image lacks fails here, not as a
     missing command inside the cage. Only a local SIF is read (a
     docker:// reference would be pulled for it). *)
  let says_gaps (tools, rpk) =
    let says what l = if l = [] then [] else [ Printf.sprintf "%s %s" what (String.concat ", " l) ] in
    String.concat "; " (says "tools" tools @ says "R packages" rpk)
  in
  let read_image_manifest image =
    match
      Util.subprocess_capture_stdout ~stdin_dev_null:true ~stderr_dev_null:true ~prog:"apptainer"
        ~args:[| "apptainer"; "exec"; "--cleanenv"; "--containall"; image; "cat"; Apptainer.manifest_path |] ()
    with
    | exception _ -> Error "could not run apptainer"
    | Unix.WEXITED 0, out -> (
        try Ok (Yojson.Safe.from_string out) with Yojson.Json_error _ -> Error "unreadable manifest")
    | _ -> Error ("no " ^ Apptainer.manifest_path ^ " (built before corral 0.4.0?)")
  in
  let image_status image =
    if not (Sys.file_exists image) then `Missing
    else
      match read_image_manifest image with
      | Error e -> `Unchecked e
      | Ok j -> (
          match Apptainer.image_gaps p j with
          | Error _ -> `Unchecked "unreadable manifest"
          | Ok ([], []) -> `Current
          | Ok g -> `Gaps g)
  in
  (* #35: built images kept in S3, the image here a copy. *)
  let st = a.store in
  let has_store = st.s_url <> None in
  let no_aws = "no `aws` on PATH: the store needs the AWS CLI" in
  let aws ?(quiet = false) args =
    match
      Util.subprocess_capture_stdout ~env:(Image_store.aws_env st) ~stdin_dev_null:true
        ~stderr_dev_null:quiet ~prog:"aws" ~args:(Image_store.aws_argv st args) ()
    with
    | exception Unix.Unix_error (Unix.ENOENT, _, _) -> Error no_aws
    | Unix.WEXITED 0, out -> Ok out
    | Unix.WEXITED 127, _ -> Error no_aws
    | _ -> Error ("aws s3 " ^ String.concat " " (List.tl args) ^ " failed")
  in
  let read_key key =
    match aws ~quiet:true [ "s3"; "cp"; key; "-" ] with
    | Error e -> Error (if e = no_aws then e else "cannot read " ^ key)
    | Ok out -> (
        try Ok (Yojson.Safe.from_string out)
        with Yojson.Json_error _ -> Error ("unreadable " ^ key))
  in
  let sha256_file f =
    match
      Util.subprocess_capture_stdout ~stdin_dev_null:true ~prog:"sha256sum" ~args:[| "sha256sum"; f |] ()
    with
    | Unix.WEXITED 0, out -> List.hd (String.split_on_char ' ' (String.trim out))
    | _ -> Util.log_error "sha256sum %s failed" f; exit 1
  in
  let read_json f =
    Option.bind (Util.read_file_opt f) (fun s ->
        try Some (Yojson.Safe.from_string s) with Yojson.Json_error _ -> None)
  in
  let write_json f j =
    let tmp = Printf.sprintf "%s.new.%d" f (Unix.getpid ()) in
    Util.write_file ~perm:0o644 tmp (Yojson.Safe.pretty_to_string j ^ "\n");
    Unix.rename tmp f
  in
  let store_dir image = Image_store.dir st ~image in
  (* The build the store names: [id], else store.id, else latest.json. *)
  let store_target ?id image =
    let key =
      match id |? st.s_id with
      | Some i -> Image_store.json_key st ~image i
      | None -> Image_store.latest_key st ~image
    in
    read_key key
  in
  let is_copy_of image m =
    Sys.file_exists image
    && Image_store.id_of m <> None
    &&
    match read_json (Image_store.sidecar image) with
    | Some sc ->
        Image_store.id_of sc = Image_store.id_of m
        && Image_store.size_of m = Some (Unix.stat image).Unix.st_size
    | None -> false
  in
  (* Download next to the image, check the sha256, rename over it. *)
  let fetch image m =
    let id = Option.get (Image_store.id_of m) in
    let tmp = Printf.sprintf "%s.new.%d" image (Unix.getpid ()) in
    let drop () = try Sys.remove tmp with Sys_error _ -> () in
    Util.mkdir_p (Filename.dirname image);
    Util.log_info "fetching build %s from %s to %s" id (store_dir image) image;
    match aws [ "s3"; "cp"; Image_store.sif_key st ~image id; tmp ] with
    | Error e -> drop (); Error e
    | Ok _ ->
        let sha = sha256_file tmp in
        if Some sha <> Image_store.sha256_of m then begin
          drop ();
          Error (Printf.sprintf "build %s: the SIF's sha256 is %s, its manifest says %s" id sha
                   (Option.value (Image_store.sha256_of m) ~default:"nothing"))
        end
        else begin
          Unix.chmod tmp 0o755;
          (* Keep the old file as IMAGE.prev: on NFS, sessions on other
             nodes still read it (see Image_build's install step). *)
          if Sys.file_exists image then begin
            let prev = image ^ ".prev" in
            (try Sys.remove prev with Sys_error _ -> ());
            try Unix.link image prev
            with Unix.Unix_error (e, _, _) ->
              Util.log_warn "could not keep %s (%s): running sessions on other nodes may break" prev
                (Unix.error_message e)
          end;
          Unix.rename tmp image;
          write_json (Image_store.sidecar image) m;
          Util.log_info "%s is now build %s" image id;
          Ok ()
        end
  in
  (* Before a start: the image here is the build the store names. A store
     that cannot be read leaves the image here as it is. *)
  let sync_image image =
    if has_store && not (Filename.is_relative image || String.contains image ':') then
      let keep why =
        if Sys.file_exists image then
          Util.log_warn "image store: %s; starting from %s as it is" why image
        else begin
          Util.log_error "no image at %s, and from the store: %s" image why;
          exit 1
        end
      in
      match store_target image with
      | Error e -> keep (e ^ " (no build pushed yet? `corral apptainer push` sends this one)")
      | Ok m when is_copy_of image m -> ()
      | Ok m -> ( match fetch image m with Ok () -> () | Error e -> keep e)
  in
  (* The build manifest, beside the image and (with a store) in it. *)
  let push image =
    if not (Sys.file_exists image) then (Util.log_error "no image at %s" image; exit 1);
    let sha = sha256_file image in
    let st_ = Unix.stat image in
    let m =
      match read_json (Image_store.sidecar image) with
      | Some sc when Image_store.sha256_of sc = Some sha && Image_store.id_of sc <> None -> sc
      | _ ->
          let image_manifest =
            match read_image_manifest image with
            | Ok j -> j
            | Error e -> Util.log_warn "%s: %s; the build manifest will not list its tools" image e; `Assoc []
          in
          let work = Image_build.work_dir ~state_dir in
          let build_info =
            match read_json (Filename.concat work Image_build.build_info) with
            | Some (`Assoc l as b) when List.assoc_opt "sha256" l = Some (`String sha) -> Some b
            | _ -> None
          in
          let flake_metadata =
            if build_info = None then None
            else read_json (Filename.concat work Image_build.flake_metadata)
          in
          if build_info = None then
            Util.log_warn "%s was not made by the last build here: its manifest cannot say how it was built" image;
          Image_store.manifest
            ~id:(Image_store.make_id ~time:st_.Unix.st_mtime ~sha256:sha)
            ~image_manifest ~sha256:sha ~size:st_.Unix.st_size
            ~corral:(Build_info.version, Build_info.rev)
            ?build_info ?flake_metadata ()
    in
    let id = Option.get (Image_store.id_of m) in
    let side = Image_store.sidecar image in
    write_json side m;
    Util.log_info "build manifest %s (build %s)" side id;
    if not has_store then
      Util.log_info "no apptainer.store: the manifest stays beside the image only"
    else begin
      let die e = Util.log_error "push to %s: %s" (store_dir image) e; exit 1 in
      let ok = function Ok _ -> () | Error e -> die e in
      (match aws ~quiet:true [ "s3"; "ls"; Image_store.sif_key st ~image id ] with
       | Ok out when String.trim out <> "" ->
           Util.log_info "the store has build %s already" id
       | Error e when e = no_aws -> die e
       | _ ->
           Util.log_info "uploading %s to %s" image (Image_store.sif_key st ~image id);
           ok (aws [ "s3"; "cp"; image; Image_store.sif_key st ~image id ]));
      ok (aws [ "s3"; "cp"; side; Image_store.json_key st ~image id ]);
      ok (aws [ "s3"; "cp"; side; Image_store.latest_key st ~image ]);
      Util.log_info "%s/latest.json is build %s" (store_dir image) id
    end
  in
  let list_images image =
    let dir = store_dir image in
    match aws [ "s3"; "ls"; dir ^ "/" ] with
    | Error e -> Util.log_error "%s: %s" dir e; exit 1
    | Ok out ->
        let ids =
          String.split_on_char '\n' out
          |> List.filter_map (fun l ->
                 match List.rev (String.split_on_char ' ' (String.trim l)) with
                 | f :: _ when Filename.check_suffix f ".json" && f <> "latest.json" ->
                     Some (Filename.chop_suffix f ".json")
                 | _ -> None)
          |> List.sort compare
        in
        let latest = Result.fold ~ok:Image_store.id_of ~error:(fun _ -> None) (read_key (Image_store.latest_key st ~image)) in
        let here = Option.bind (read_json (Image_store.sidecar image)) Image_store.id_of in
        if ids = [] then Util.log_info "no builds in %s yet" dir
        else begin
          Printf.printf "%s/  (* newest, = the image at %s)\n" dir image;
          List.iter
            (fun id ->
              let mark = (if Some id = latest then "*" else " ") ^ if Some id = here then "=" else " " in
              match read_key (Image_store.json_key st ~image id) with
              | Ok j -> Printf.printf "%s %s\n" mark (Image_store.summary j)
              | Error e -> Printf.printf "%s %s  (%s)\n" mark id e)
            ids
        end
  in
  let build_hint =
    Printf.sprintf "corral apptainer --policy %s build --submit \"SBATCH OPTIONS\"" (Filename.quote path)
  in
  let check_image () =
    let image = image_or_die () in
    sync_image image;
    match image_status image with
    | `Missing when not (Filename.is_relative image) ->
        Util.log_error "no image at %s; make it with\n  %s" image build_hint;
        exit 1
    | `Missing | `Current -> ()
    | `Unchecked why -> Util.log_warn "image check: %s: %s; tools not checked" image why
    | `Gaps g ->
        if !ignore_mismatch then
          Util.log_warn "WARNING \xe2\x80\x94 the image lacks what the policy lists (%s); starting anyway"
            (says_gaps g)
        else begin
          Util.log_error
            "the image %s lacks what the policy lists: %s.\n\
             Rebuild it from this policy:\n  %s\n\
             or pass --ignore-image-mismatch to start without them."
            image (says_gaps g) build_hint;
          exit 1
        end
  in
  (* #33: the image from the policy, here or as a Slurm job. *)
  let run_build () =
    let image = image_or_die () in
    if Filename.is_relative image || String.contains image ':' then
      bad "apptainer: build writes a SIF: the image must be an absolute path, not %S" image;
    (* A site flake given as a relative directory is taken from here. *)
    let abs f =
      if Filename.is_relative f && not (String.contains f ':') then Filename.concat (Sys.getcwd ()) f
      else f
    in
    let b = a.build in
    let b = { b with b_flake = Option.map abs b.b_flake } in
    let work = Image_build.work_dir ~state_dir in
    let installable =
      Image_build.installable ?corral_flake:(Sys.getenv_opt "CORRAL_FLAKE")
        ~version:Build_info.version b
    in
    let submit = !mode = `Submit in
    let slurm =
      let o k v = Option.to_list (Option.map (fun v -> (k, v)) v) in
      [ ("job-name", base_job_name ^ "-image"); ("comment", Apptainer.job_comment) ]
      @ o "account" (!account |? a.account)
      @ o "partition" (!partition |? a.partition)
      @ (match (if submit then Lazy.force exclude else []) with [] -> [] | l -> [ ("exclude", String.concat "," l) ])
    in
    (* Then the build manifest, and the upload with a store: this binary,
       this policy, on the node that built it. *)
    let after =
      Some
        (String.concat " "
           [ Filename.quote Sys.executable_name; "apptainer"; "--policy"; Filename.quote (abs path);
             "--image"; Filename.quote image; "push" ])
    in
    let o : Image_build.opts = { image; work; installable; build = b; slurm; submit; after } in
    if !mode = `Print then begin
      print_string (Image_build.script o);
      print_string "\n# ---- nix-build.sh ----\n";
      print_string (Image_build.nix_script o);
      exit 0
    end;
    (if not !force then
       match image_status image with
       | `Current ->
           Util.log_info "%s already has every tool the policy lists; --force rebuilds it" image;
           exit 0
       | `Gaps g -> Util.log_info "%s lacks %s: building" image (says_gaps g)
       | `Missing -> Util.log_info "no image at %s yet: building" image
       | `Unchecked why -> Util.log_info "%s: %s: building" image why);
    Util.mkdir_p ~perm:0o700 work;
    Util.write_file ~perm:0o600 (Filename.concat work "policy.json") (policy_json ^ "\n");
    Util.write_file ~perm:0o700 (Filename.concat work "nix-build.sh") (Image_build.nix_script o);
    let script = Filename.concat work "build.sh" in
    Util.write_file ~perm:0o700 script (Image_build.script o);
    let manifest = Filename.concat work Image_build.manifest_copy in
    List.iter
      (fun f -> try Sys.remove (Filename.concat work f) with Sys_error _ -> ())
      [ Image_build.manifest_copy; Image_build.build_info; Image_build.flake_metadata ];
    Util.log_info "building %s (in %s)" installable work;
    if submit then begin
      (* Through the shell, so the options split and quote as they would
         typed after `sbatch`. *)
      let cmd =
        String.concat " "
          ([ "exec sbatch --parsable" ] @ (if !wait then [ "--wait" ] else [])
           @ [ !sbatch_opts; Filename.quote script ])
      in
      Util.log_info "sbatch %s" (String.trim (!sbatch_opts ^ " " ^ script));
      match Util.subprocess_capture_stdout ~prog:"sh" ~args:[| "sh"; "-c"; cmd |] () with
      | Unix.WEXITED 0, out ->
          let id = List.hd (String.split_on_char ';' (String.trim out)) in
          let log = Filename.concat work ("build-" ^ id ^ ".log") in
          if !wait then Util.log_info "job %s finished; log %s" id log
          else Util.log_info "submitted job %s; log %s" id log
      | _ ->
          Util.log_error "sbatch %s failed%s" script
            (if !wait then " (with --wait, the job itself may have failed: see its log)" else "");
          exit 1
    end
    else if Sys.command ("bash " ^ Filename.quote script) <> 0 then begin
      Util.log_error "image build failed; the script is %s" script;
      exit 1
    end;
    (* Built here, or waited for: does the new image cover the policy? A
       site flake that still passes a stale policy = ./policy.json shows up
       here. *)
    if (not submit) || !wait then
      match Util.read_file_opt manifest with
      | None -> ()
      | Some m -> (
          match Apptainer.image_gaps p (Yojson.Safe.from_string m) with
          | exception Yojson.Json_error _ ->
              Util.log_warn "could not read the new image's manifest %s" manifest
          | Error _ -> Util.log_warn "could not read the new image's manifest %s" manifest
          | Ok ([], []) -> Util.log_info "%s is current with the policy" image
          | Ok g ->
              Util.log_error
                "the new image still lacks %s: does the flake's mkImage take the policy \
                 from $CORRAL_IMAGE_POLICY_JSON (no `policy = ...`)?"
                (says_gaps g);
              exit 1)
  in
  if !build then (run_build (); exit 0);
  (match !store_cmd with
   | None -> ()
   | Some cmd ->
       let image = image_or_die () in
       if Filename.is_relative image || String.contains image ':' then
         bad "apptainer: the store keeps SIFs: the image must be an absolute path, not %S" image;
       let need_store () =
         if not has_store then begin
           Util.log_error "no apptainer.store in the policy: set store.url (s3://bucket/prefix)";
           exit 2
         end
       in
       (match cmd with
        | `Push -> push image
        | `Pull id -> (
            need_store ();
            match store_target ?id image with
            | Error e -> Util.log_error "%s" e; exit 1
            | Ok m when is_copy_of image m ->
                Util.log_info "%s is build %s already" image (Option.get (Image_store.id_of m))
            | Ok m -> ( match fetch image m with Ok () -> () | Error e -> Util.log_error "%s" e; exit 1))
        | `Images None -> need_store (); list_images image
        | `Images (Some id) -> (
            need_store ();
            match read_key (Image_store.json_key st ~image id) with
            | Ok j -> print_endline (Yojson.Safe.pretty_to_string j)
            | Error e -> Util.log_error "%s" e; exit 1));
       exit 0);
  match !mode with
  | `Print_policy | `Local -> assert false
  | `Print ->
      let home = Option.value ~default:"" (Sys.getenv_opt "HOME") in
      print_string
        (Apptainer.job_script ~is_file ~corral:(self_path ()) (Apptainer.with_host_configs ~home p) (opts ()))
  | `Submit ->
      (* The session already has a job queued or running: a second one
         would share its home and session files. Ask first; without a
         terminal to ask on, refuse. *)
      (match Option.map String.trim (Util.read_file_opt (s ^ "/job.id")) with
       | Some id when id <> "" && id <> "none" -> (
           match
             Util.subprocess_capture_stdout ~stdin_dev_null:true ~stderr_dev_null:true ~prog:"squeue"
               ~args:[| "squeue"; "-h"; "-j"; id; "-o"; "%T %N" |] ()
           with
           | Unix.WEXITED 0, out when Resume.is_live_state (List.hd (String.split_on_char ' ' (String.trim out))) ->
               let st = String.trim out in
               Util.log_warn "session %s already has job %s (%s)" (Option.value !session ~default:"default") id st;
               Util.log_warn "  into it:  %s" shell_hint;
               if not (Unix.isatty Unix.stdin) then (
                 Util.log_error "not submitting a second job; stop this one first: %s" (stop_command id);
                 exit 1);
               prerr_string "Submit a second job for this session anyway? [y/N] ";
               flush stderr;
               let answer = try String.lowercase_ascii (String.trim (input_line stdin)) with End_of_file -> "" in
               if answer <> "y" && answer <> "yes" then (Util.log_info "not submitted"; exit 0)
           | _ | (exception _) -> ())
       | _ -> ());
      check_image ();
      let job = stage_apptainer ~extra_env ~source:(Resolver.Override path) (Boot.prepare_host_paths p) (opts ()) in
      register_cage ();
      clear_ready ();
      (match Util.subprocess_capture_stdout ~prog:"sbatch" ~args:[| "sbatch"; "--parsable"; job |] () with
       | Unix.WEXITED 0, out ->
           (* --parsable prints "id" or "id;cluster". *)
           let id = List.hd (String.split_on_char ';' (String.trim out)) in
           (* Now, not when the job starts: `sessions` and `shell` know a
              queued session; the job writes the same id when it runs. *)
           Util.write_file ~perm:0o600 (s ^ "/job.id") (id ^ "\n");
           List.iter (fun f -> try Sys.remove (s ^ "/" ^ f) with Sys_error _ -> ()) [ "job.node"; "job.step"; "attached" ];
           Util.log_info "submitted job %s (%s)%s" id job
             (if interactive then "" else "; when it runs:");
           then_shell id
       | _ -> Util.log_error "sbatch failed for %s" job; exit 1)
  | `Attach jobid ->
      check_image ();
      let job = stage_apptainer ~extra_env ~source:(Resolver.Override path) (Boot.prepare_host_paths p) (opts ()) in
      register_cage ();
      let log = s ^ "/attach.log" in
      (* So the note after its shell does not say `scancel JOBID`: the
         allocation is not this session's own. *)
      Util.write_file ~perm:0o600 (s ^ "/attached") (jobid ^ "\n");
      (try Sys.remove (s ^ "/job.step") with Sys_error _ -> ());
      (* Detached step: it holds the instance for as long as the
         allocation lives, independent of this terminal. *)
      let cmd =
        Printf.sprintf
          "setsid nohup srun --overlap --jobid %s --nodes=1 --ntasks=1 bash %s > %s 2>&1 < /dev/null &"
          (Filename.quote jobid) (Filename.quote job) (Filename.quote log)
      in
      clear_ready ();
      if Sys.command cmd <> 0 then (Util.log_error "srun failed; see %s" log; exit 1);
      Util.log_info "started in job %s (log %s)%s" jobid log
        (if interactive then "" else "; then:");
      then_shell jobid
  | `Shell -> open_shell ()
  | `Panes_broker pane ->
      let jobid =
        match Util.read_file_opt (s ^ "/job.id") with
        | Some id when String.trim id <> "none" -> String.trim id
        | _ -> Util.log_error "panes-broker: no Slurm job for this session"; exit 2
      in
      if not (Panes.is_name pane) then (Util.log_error "panes-broker: bad pane id %S" pane; exit 2);
      Panes.broker
        { Panes.s; jobid; instance; home_pane = pane; max_panes = max 1 p.apptainer.panes.max_panes;
          editor = p.apptainer.panes.editor; editor_env = p.apptainer.panes.editor_env };
      exit 0
  | `Slurm (cmd, id) -> (
      let s = Apptainer.session_dir_of ~state_dir !session in
      let or_die = function Ok x -> x | Error e -> Util.log_error "%s" e; exit 1 in
      match (cmd, id) with
      | "approve", Some id -> or_die (Slurm_broker.approve ~s id); Util.log_info "job %s approved and released" id
      | "deny", Some id -> or_die (Slurm_broker.deny ~s id); Util.log_info "job %s cancelled" id
      | "pause", _ -> Slurm_broker.set_paused ~s true; Util.log_info "submissions from this session are paused"
      | "resume", _ -> Slurm_broker.set_paused ~s false; Util.log_info "submissions from this session resumed"
      | "cancel-all", _ ->
          let ids = or_die (Slurm_broker.cancel_all ~s) in
          Util.log_info "cancelled: %s" (if ids = [] then "nothing" else String.concat " " ids)
      | _ ->
          let st = Slurm_broker.status ~s in
          List.iter print_endline (Ls_tui.slurm_lines ~width:200 st))
  | `Sessions ->
      let read d f = Option.map String.trim (Util.read_file_opt (d ^ "/" ^ f)) in
      let state id =
        if id = "none" then "-"
        else
          match
            Util.subprocess_capture_stdout ~stdin_dev_null:true ~stderr_dev_null:true
              ~prog:"squeue" ~args:[| "squeue"; "-h"; "-j"; id; "-o"; "%T" |] ()
          with
          | Unix.WEXITED 0, out when String.trim out <> "" -> String.trim out
          | Unix.WEXITED _, _ -> "ended"
          | _ -> "?"
          | exception _ -> "?"
      in
      (match Apptainer.sessions ~state_dir with
       | [] -> Util.log_info "no sessions under %s" (Apptainer.session_dir_of ~state_dir None)
       | l ->
           Printf.printf "%-26s %-10s %-10s %s\n" "SESSION" "JOB" "NODE" "STATE";
           List.iter
             (fun (n, d) ->
               let id = Option.value (read d "job.id") ~default:"?" in
               Printf.printf "%-26s %-10s %-10s %s\n"
                 (match n with Some n -> n | None -> "(unnamed)")
                 id (Option.value (read d "job.node") ~default:"?") (state id))
             l)

(* Subcommand dispatch. The first non-flag argv (if any) selects a
   subcommand; otherwise we fall through to the legacy flag-only
   launch path. Keep this minimal — Arg.parse handles the launch
   flags after we strip the subcommand. *)
(* --- docker backend (#24) ------------------------------------------- *)

let docker_usage =
  {|usage:
  corral docker --policy PATH [OPTIONS] [--print]
  corral docker --policy PATH [OPTIONS] up [--detach]
  corral docker --policy PATH [--session NAME] shell
  corral docker --policy PATH [--session NAME] down
  corral docker --policy PATH sessions
  corral docker --policy PATH --print-policy

Run a policy as a Docker or Podman container on this machine.
  --print            print the commands `up` runs; stage nothing (default)
  up                 stage the session, start the egress proxy and the
                     cage, wait until it is ready, open a shell in it;
                     leaving the shell leaves it running
  --detach           with up: return once it is ready
  shell              a login shell in the running cage
  down               stop and remove the cage and its proxy
  sessions           list this project's sessions and whether they run
  --session NAME     a further session of the same project, with its own
                     containers (e.g. one per worktree). Hostname and
                     container names get -NAME; $HOME is shared. Give it
                     to shell and down too.
  --print-policy     the policy as JSON (what mkImage builds from)

The policy's `docker` section carries what only this machine needs:

  (import "microvm.ncl") & {
    project | force = "/path/to/project/here",
    docker = {
      image = "myproject-tools:latest",
      archive = "/path/to/myproject-tools.tar.gz",   # loaded if missing
      runtime = 'auto,                               # 'docker | 'podman
      runtimeArgs = [],                              # e.g. podman --root DIR
      user = 'auto,                                  # 'host | 'root
      binds = [ { source = "/data/cache", readOnly = true, optional = true } ],
      env = { NAME = "value" },
    },
  }

Options (each overrides the policy's docker section):
  --image REF        image reference (else docker.image, else
                     $CORRAL_IMAGE)
  --archive PATH     docker archive loaded when the image is missing
  --runtime R        docker or podman
  --user MODE        host (--user uid:gid) or root (rootless Podman: you)
  --project DIR      host dir bound at /work
  --egress MODE      fenced (default), unfenced or airgap
  --bind SRC[:DST[:ro]]   extra bind, repeatable
  --env NAME=VALUE   exported in the login profile, repeatable
  --ignore-image-mismatch
                     start even if the image lacks a tool the policy lists
|}

let do_docker args =
  let policy = ref None and image = ref None and archive = ref None
  and runtime = ref None and user = ref None and project = ref None
  and extra = ref [] and extra_env = ref [] and egress = ref None
  and mode = ref `Print and detach = ref false and ignore_mismatch = ref false
  and session = ref None in
  let bad fmt =
    Printf.ksprintf (fun s -> Util.log_error "%s" s; prerr_string docker_usage; exit 2) fmt
  in
  let rec parse = function
    | [] -> ()
    | ("-h" | "--help") :: _ -> print_string docker_usage; exit 0
    | "--policy" :: v :: r -> policy := Some v; parse r
    | "--image" :: v :: r -> image := Some v; parse r
    | "--archive" :: v :: r -> archive := Some v; parse r
    | "--runtime" :: v :: r ->
        (runtime :=
           match v with
           | "docker" -> Some Policy.Runtime_docker
           | "podman" -> Some Policy.Runtime_podman
           | _ -> bad "docker: --runtime expects docker or podman");
        parse r
    | "--user" :: v :: r ->
        (user :=
           match v with
           | "host" -> Some Policy.User_host
           | "root" -> Some Policy.User_root
           | _ -> bad "docker: --user expects host or root");
        parse r
    | "--project" :: v :: r -> project := Some v; parse r
    | "--egress" :: v :: r ->
        (egress :=
           match v with
           | "fenced" | "allowlist" -> Some Policy.Allowlist
           | "unfenced" | "noblock" -> Some Policy.Unrestricted
           | "airgap" | "block" -> Some Policy.Airgap
           | _ -> bad "docker: --egress expects fenced, unfenced or airgap");
        parse r
    | "--bind" :: v :: r ->
        (match Apptainer.parse_bind v with
         | Ok b -> extra := !extra @ [ b ]
         | Error e -> bad "%s" e);
        parse r
    | "--env" :: v :: r ->
        (match String.index_opt v '=' with
         | Some i when i > 0 ->
             extra_env := !extra_env @ [ (String.sub v 0 i, String.sub v (i + 1) (String.length v - i - 1)) ]
         | _ -> bad "docker: --env expects NAME=VALUE");
        parse r
    | "--ignore-image-mismatch" :: r -> ignore_mismatch := true; parse r
    | "--session" :: v :: r ->
        (match Apptainer.check_session_name v with
         | Ok n -> session := Some n
         | Error e -> bad "docker: %s" e);
        parse r
    | "--print" :: r -> mode := `Print; parse r
    | "--print-policy" :: r -> mode := `Print_policy; parse r
    | "--detach" :: r -> detach := true; parse r
    | "sessions" :: r -> mode := `Sessions; parse r
    | "up" :: r -> mode := `Up; parse r
    | "shell" :: r -> mode := `Shell; parse r
    | "down" :: r -> mode := `Down; parse r
    | a :: _ -> bad "docker: unknown argument %S" a
  in
  parse args;
  let path =
    match !policy with
    | Some p -> p
    | None -> (
        let root = try Resolver.find_project_root () with _ -> Sys.getcwd () in
        match Resolver.resolve_source ~project:root ~override:None with
        | Resolver.Override p -> p
        | Resolver.Default -> bad "docker: no policy found; pass --policy")
  in
  let p =
    match Policy.of_json (export_policy path) with
    | Ok p -> p
    | Error m -> Util.log_error "parse %s: %s" path m; exit 2
  in
  if !mode = `Print_policy then begin
    print_endline (Yojson.Safe.pretty_to_string (Policy.to_json p));
    exit 0
  end;
  let project =
    match !project with
    | Some d -> d
    | None -> if Sys.file_exists p.project then p.project else Sys.getcwd ()
  in
  let p =
    match !egress with
    | None -> p
    | Some m ->
        if m = Policy.Unrestricted then
          Util.log_warn "WARNING \xe2\x80\x94 --egress unfenced: the cage uses the host's network, no allowlist";
        { p with egress = { p.egress with mode = m } }
  in
  let p = fully_resolve { p with project } in
  let base_hostname = Option.value p.guest.hostname ~default:"session" in
  let with_session n = match n with Some n -> base_hostname ^ "-" ^ n | None -> base_hostname in
  let p = { p with guest = { p.guest with hostname = Some (with_session !session) } } in
  let d = p.docker in
  let ( |? ) x y = match x with Some _ -> x | None -> y in
  let on_path prog =
    List.exists
      (fun dir -> dir <> "" && Sys.file_exists (Filename.concat dir prog))
      (String.split_on_char ':' (Option.value ~default:"" (Sys.getenv_opt "PATH")))
  in
  let runtime =
    match Option.value !runtime ~default:d.d_runtime with
    | Policy.Runtime_docker -> Docker.Docker
    | Policy.Runtime_podman -> Docker.Podman
    | Policy.Runtime_auto -> if on_path "podman" then Docker.Podman else Docker.Docker
  in
  let rt = Docker.runtime_name runtime in
  let capture argv =
    match
      Util.subprocess_capture_stdout ~stdin_dev_null:true ~stderr_dev_null:true ~prog:(List.hd argv)
        ~args:(Array.of_list argv) ()
    with
    | Unix.WEXITED 0, out -> Some (String.trim out)
    | _ -> None
    | exception _ -> None
  in
  (* Rootless Podman: root in the container is the invoking user, and on
     cgroup v1 it cannot set CPU or memory limits. *)
  let rootless, cgroup_v1 =
    match runtime with
    | Docker.Docker -> (false, false)
    | Docker.Podman -> (
        match
          capture (rt :: d.d_runtime_args @ [ "info"; "--format"; "{{.Host.Security.Rootless}} {{.Host.CgroupsVersion}}" ])
        with
        | Some s -> (
            match String.split_on_char ' ' s with
            | [ r; v ] -> (r = "true", v = "v1")
            | _ -> (true, false))
        | None -> (true, false))
  in
  let as_root =
    match Option.value !user ~default:d.d_user with
    | Policy.User_root -> true
    | Policy.User_host -> false
    | Policy.User_auto -> runtime = Docker.Podman && rootless
  in
  let image_or_die () =
    match !image |? d.d_image |? Sys.getenv_opt "CORRAL_IMAGE" with
    | Some i when i <> "" -> i
    | _ -> bad "docker: no image: set docker.image in the policy, --image or $CORRAL_IMAGE"
  in
  let policy_binds =
    List.filter_map
      (fun (b : Policy.apptainer_bind) ->
        if b.optional && not (Sys.file_exists b.src) then begin
          Util.log_info "optional bind %s: not on this host, skipped" b.src;
          None
        end
        else Some { Apptainer.src = b.src; dst = b.dst; ro = b.ro })
      d.d_binds
  in
  let name = "corral-" ^ (match p.guest.hostname with Some h -> h | None -> "session") in
  let opts () : Docker.opts =
    { runtime; runtime_args = d.d_runtime_args; image = image_or_die ();
      state_dir = Option.get p.state_dir; name; project; as_root;
      uid = Unix.getuid (); gid = Unix.getgid ();
      limits = not (rootless && cgroup_v1); session = !session;
      extra_binds = policy_binds @ !extra }
  in
  let run argv =
    Sys.command (String.concat " " (List.map Filename.quote argv))
  in
  let quiet argv =
    Sys.command (String.concat " " (List.map Filename.quote argv) ^ " >/dev/null 2>&1")
  in
  (* `run -d` prints the container id; keep stderr for the reason it failed. *)
  let run_noout argv =
    Sys.command (String.concat " " (List.map Filename.quote argv) ^ " >/dev/null")
  in
  let running o n = capture (Docker.running_argv o n) = Some "true" in
  let state_dir = Option.get p.state_dir in
  let session_flag = match !session with Some n -> " --session " ^ n | None -> "" in
  let open_shell o =
    if not (running o o.name) then begin
      let others =
        List.filter_map
          (fun n ->
            if running o ("corral-" ^ with_session n) then
              Some (match n with Some n -> "--session " ^ n | None -> "(unnamed)")
            else None)
          (Docker.sessions ~state_dir)
      in
      Util.log_error "no running cage %s (start it with `up`)%s" o.name
        (if others = [] then "" else "; running: " ^ String.concat ", " others);
      exit 1
    end;
    (* Spawned, not exec'd: a TUI cut off when the container stops
       leaves the terminal in its modes, so take it back afterwards. *)
    exit (Util.run_interactive (Docker.shell_argv ~tty:(Unix.isatty Unix.stdin) o))
  in
  let ensure_image o =
    if quiet (Docker.image_present_argv o) <> 0 then
      match !archive |? d.d_archive with
      | Some a when a <> "" && Sys.file_exists a ->
          Util.log_info "loading %s into %s (once)" a rt;
          if run (Docker.load_argv o a) <> 0 then (Util.log_error "%s load %s failed" rt a; exit 1)
      | Some a when a <> "" -> Util.log_error "image %s is not loaded and %s does not exist" o.image a; exit 1
      | _ -> Util.log_error "image %s is not in %s's store (set docker.archive, or load it)" o.image rt; exit 1
  in
  let check_image o =
    match capture (Docker.manifest_argv o) with
    | None ->
        Util.log_warn "image check: %s has no %s (built before corral 0.4.0?); tools not checked"
          o.image Apptainer.manifest_path
    | Some out -> (
        match Apptainer.image_gaps p (Yojson.Safe.from_string out) with
        | exception Yojson.Json_error _ | Error _ ->
            Util.log_warn "image check: %s has an unreadable manifest; not checked" o.image
        | Ok ([], []) -> ()
        | Ok (tools, rpk) ->
            let says what l = if l = [] then [] else [ Printf.sprintf "%s %s" what (String.concat ", " l) ] in
            let gaps = String.concat "; " (says "tools" tools @ says "R packages" rpk) in
            if !ignore_mismatch then
              Util.log_warn "WARNING \xe2\x80\x94 the image lacks what the policy lists (%s); starting anyway" gaps
            else begin
              Util.log_error
                "the image %s lacks what the policy lists: %s.\n\
                 Rebuild it from this policy (mkImage { policy = ...; }, with the JSON from\n\
                 `corral docker --policy %s --print-policy`), or pass\n\
                 --ignore-image-mismatch to start without them."
                o.image gaps path;
              exit 1
            end)
  in
  let wait_for what ~cond ~alive ~secs ~on_fail =
    let deadline = Unix.gettimeofday () +. secs in
    let rec loop () =
      if cond () then ()
      else if not (alive ()) then (Util.log_error "%s stopped before it was ready" what; on_fail (); exit 1)
      else if Unix.gettimeofday () > deadline then (Util.log_error "%s not ready after %.0fs" what secs; on_fail (); exit 1)
      else (Unix.sleepf 0.5; loop ())
    in
    loop ()
  in
  match !mode with
  | `Print_policy -> assert false
  | `Print -> print_string (Docker.script ~is_file p (opts ()))
  | `Shell -> open_shell (opts ())
  | `Sessions ->
      (* Needs no image: only container names and states. *)
      let o =
        { Docker.runtime; runtime_args = d.d_runtime_args; image = ""; state_dir; name; project;
          as_root; uid = 0; gid = 0; limits = false; session = None; extra_binds = [] }
      in
      (match Docker.sessions ~state_dir with
       | [] -> Util.log_info "no sessions under %s" (Docker.session_dir_of ~state_dir None)
       | l ->
           Printf.printf "%-26s %-40s %s\n" "SESSION" "CONTAINER" "STATE";
           List.iter
             (fun n ->
               let c = "corral-" ^ with_session n in
               Printf.printf "%-26s %-40s %s\n"
                 (match n with Some n -> n | None -> "(unnamed)")
                 c (if running o c then "running" else "stopped"))
             l)
  | `Down ->
      let o = opts () in
      ignore (quiet (Docker.down_argv o));
      Util.log_info "removed %s and %s" o.name (Docker.proxy_name o)
  | `Up ->
      let o = opts () in
      if running o o.name then begin
        Util.log_info "%s is already running" o.name;
        if !detach || not (Unix.isatty Unix.stdin) then exit 0 else open_shell o
      end;
      ensure_image o;
      check_image o;
      (* A stopped cage or proxy from an earlier session holds the names. *)
      ignore (quiet (Docker.down_argv o));
      let p = Boot.prepare_host_paths p in
      let s = Docker.session_dir o in
      let session_env = match !session with Some n -> [ ("CORRAL_SESSION", n) ] | None -> [] in
      stage_cage ~extra_env:(d.d_env @ !extra_env @ session_env) ~home:(Docker.home_dir o)
        ~backend:Render.Docker ~source:(Resolver.Override path) ~s p;
      (* Proxy-only files out of the cage's etc/; see Docker.proxy_only. *)
      Util.rm_rf (s ^ "/proxy");
      Util.mkdir_p ~perm:0o700 (s ^ "/proxy");
      List.iter
        (fun f ->
          let src = s ^ "/etc/" ^ f in
          if Sys.file_exists src then Sys.rename src (s ^ "/proxy/" ^ f))
        Docker.proxy_only;
      Cage.register ~xdg_state_home:(xdg_state_home ())
        { Cage.backend = Cage.Docker; dir = s; project; session = !session; instance = o.name;
          runtime = rt :: o.runtime_args; job_id = None; node = None };
      if not as_root then begin
        Util.write_file ~perm:0o644 (s ^ "/passwd") (Docker.passwd p o);
        Util.write_file ~perm:0o644 (s ^ "/group") (Docker.group p o)
      end;
      List.iter (fun f -> try Sys.remove (s ^ "/run/" ^ f) with Sys_error _ -> ()) [ "ready"; "egress.sock" ];
      if not o.limits then
        Util.log_info "rootless %s on cgroup v1: no CPU or memory limits for the cage" rt;
      let logs n () = ignore (run ((rt :: o.runtime_args) @ [ "logs"; "--tail"; "20"; n ])) in
      let fail_down () = ignore (quiet (Docker.down_argv o)) in
      if Apptainer.fenced p then begin
        if run_noout (Docker.proxy_argv p o) <> 0 then begin
          Util.log_error "could not start the egress proxy (%s's error above)" rt;
          fail_down ();
          exit 1
        end;
        wait_for "the egress proxy"
          ~cond:(fun () -> Sys.file_exists (s ^ "/run/egress.sock"))
          ~alive:(fun () -> running o (Docker.proxy_name o))
          ~secs:30. ~on_fail:(fun () -> logs (Docker.proxy_name o) (); fail_down ())
      end;
      if run_noout (Docker.cage_argv ~is_file p o) <> 0 then begin
        Util.log_error "could not start the cage (%s's error above)" rt;
        fail_down ();
        exit 1
      end;
      Util.log_info "%s: waiting for the session (startup commands run first)" o.name;
      wait_for "the cage"
        ~cond:(fun () -> Sys.file_exists (s ^ "/run/ready"))
        ~alive:(fun () -> running o o.name)
        ~secs:3600. ~on_fail:(fun () -> logs o.name ());
      (match Util.read_file_opt (s ^ "/run/ready") with
       | Some r when String.trim r = "ok" -> ()
       | _ ->
           Util.log_error "session startup failed; see ~/.corral/startup%s.log in %s"
             (match !session with Some n -> "-" ^ n | None -> "") (Docker.home_dir o);
           exit 1);
      let hint =
        Printf.sprintf "%s docker --policy %s%s shell" Sys.executable_name (Filename.quote path) session_flag
      in
      if !detach || not (Unix.isatty Unix.stdin) then begin
        Util.log_info "%s is ready. Shell: %s" o.name hint;
        Util.log_info "  stop: %s docker --policy %s%s down" Sys.executable_name (Filename.quote path)
          session_flag
      end
      else begin
        Util.log_info "%s is ready; leaving this shell leaves it running. Later: %s" o.name hint;
        open_shell o
      end

let dispatch_subcommand () =
  if Array.length Sys.argv >= 2 then
    let arg1 = Sys.argv.(1) in
    if String.length arg1 = 0 || arg1.[0] = '-' then ()
    else
      match arg1 with
      | "attach" -> do_attach (subcommand_args ())
      | "down" -> do_down (subcommand_args ())
      | "ls" -> do_ls (subcommand_args ())
      | "ids" ->
          (* Undocumented in the usage block on purpose: this exists for
             shell completion, not for people. *)
          exit
            (Ls.ids ~live_only:(List.mem "--live" (subcommand_args ()))
               ~xdg_state_home:(xdg_state_home ()) ~state_base ())
      | "clean" -> do_clean (subcommand_args ())
      | "apptainer" -> do_apptainer (subcommand_args ()); exit 0
      | "apptainer-slurm-broker" -> (
          (* Started by a cage's job.sh (docs/dev/slurm.md); not for people. *)
          match subcommand_args () with
          | [ s ] when not (Filename.is_relative s) -> Slurm_broker.broker ~s; exit 0
          | _ -> Util.log_error "apptainer-slurm-broker: expected the session dir"; exit 2)
      | "docker" -> do_docker (subcommand_args ()); exit 0
      | "help" | "h" -> print_help_and_exit ()
      | s ->
          Util.log_error
            "unknown subcommand %S (try 'corral --help')" s;
          exit 2

let main () =
  dispatch_subcommand ();
  (* Bare invocation on a terminal: ask before doing anything expensive
     or irreversible. Guarded on argc so any flag keeps the old path, and
     on isatty so nothing scripted ever blocks on a prompt. *)
  if Array.length Sys.argv = 1 && Unix.isatty Unix.stdin then
    ignore (interactive_default ());
  Arg.parse speclist
    (fun s ->
      Util.log_error "unknown arg '%s'" s;
      exit 2)
    help_text;

  let project = Resolver.find_project_root () in
  let source = Resolver.resolve_source ~project ~override:!policy_override in
  (match source, !policy_override with
   | Default, _ ->
       Util.log_info
         "no --policy supplied \xe2\x80\x94 using built-in default rooted at %s"
         project
   | Override path, None ->
       Util.log_info
         "no --policy supplied \xe2\x80\x94 auto-discovered %s" path
   | Override _, Some _ -> ());
  let policy = Resolver.load ~project source in
  let policy =
    match !egress_override with
    | None -> policy
    | Some mode -> { policy with egress = { policy.egress with mode } }
  in
  (* Loud, conspicuous notice when the operator has lifted or dropped the
     fence — this disables the launcher's core protection, so it should
     never be silent (it's also recorded in the session manifest via the
     embedded policy). *)
  (match policy.egress.mode with
   | Policy.Allowlist -> ()
   | Policy.Unrestricted ->
       Util.log_warn
         "WARNING \xe2\x80\x94 --egress unfenced: this session runs UNFENCED \
          (no egress proxy, no allowlist, direct internet)"
   | Policy.Airgap ->
       Util.log_warn
         "--egress airgap: this session has NO network egress");
  let policy = fully_resolve policy in
  (* --detach implies keeping the state dir: it holds the session's ssh
     keys and the virtiofsd sockets the running VM is still using, and
     Session.with_state would otherwise delete both on the way out.
     headless goes into the policy so the guest skips its console login
     session — see Policy.session. *)
  if !detach && !console then begin
    Util.log_error "--detach and --console are mutually exclusive";
    exit 2
  end;
  (* A plain launch on a terminal: boot detached and attach over ssh, so
     the VM outlives a logout. Needs the attach path (session.ssh);
     without it the console is the only way in, so keep that. Never
     without a terminal — scripts and the e2e suite keep the launcher-
     owns-the-VM behavior. *)
  if (not !detach) && (not !console) && (not !show_only)
     && Unix.isatty Unix.stdin && Unix.isatty Unix.stdout
  then begin
    if policy.Policy.session.ssh then begin
      auto_attach := true;
      detach := true
    end
    else
      Util.log_info
        "session.ssh = false: no attach path, so this terminal is the \
         console (logging out powers the VM off)"
  end;
  let policy =
    if !detach then begin
      keep_state := true;
      Policy.{ policy with session = { policy.session with headless = true } }
    end
    else policy
  in
  if !detach && not policy.Policy.session.ssh then begin
    Util.log_error
      "--detach needs session.ssh = true: headless means ssh is the only \
       way in, and this policy turns it off";
    exit 2
  end;

  (* Capture VM exit code + state-dir path OUT of the with_state lambda:
     calling exit from inside would terminate before Fun.protect's
     finally runs, orphaning virtiofsds + microvm-run and leaking the
     state dir. The state_dir ref is also how the final-status hint
     below knows where to point the user for --keep-state inspection. *)
  let exit_code = ref 0 in
  let state_dir_seen = ref "" in
  Session.with_state
    ~state_base
    ~keep_state:!keep_state
    ~f:(fun session ->
      state_dir_seen := Session.state_dir session;
      (* Stage before symlinking current-session: a concurrent reader
         that resolves through the link sees a fully populated etc/,
         not a half-written one. *)
      Stage.all ~etc_dir:(Session.etc_dir session) ~source policy;
      (* RNG init is needed regardless of egress mode — the session ID
         pulls from it below. Idempotent; never persists across runs. *)
      Mirage_crypto_rng_unix.use_default ();
      (* Per-VM MITM CA + proxy-auth rules are only meaningful in the
         default (Allowlist) posture — the unfenced/airgap modes run no
         egress proxy, so staging a CA or auth rules would be dead
         weight (and the guest builds no runtime CA bundle in those
         modes). Skip them, and warn loudly if the policy carries proxy
         config that this session will silently NOT apply. *)
      (match policy.egress.mode with
       | Policy.Allowlist ->
           let ca = Proxy_ca.generate_ca () in
           Stage.proxy_ca ~etc_dir:(Session.etc_dir session) ca;
           Stage.proxy_auth_config
             ~etc_dir:(Session.etc_dir session) policy.proxy_auth
       | Policy.Unrestricted | Policy.Airgap ->
           let has_proxy_secrets =
             List.exists
               (fun (s : Policy.secret) -> s.scope = Policy.Proxy_only)
               policy.secrets
           in
           if policy.proxy_auth <> [] || has_proxy_secrets then
             Util.log_warn
               "WARNING \xe2\x80\x94 no egress proxy in this mode; proxyAuth \
                rules and proxy-scoped secrets will NOT be applied");
      (* Session ID + manifest: write the ID into etc/ for the guest
         to read, write the canonical manifest to the global registry
         (and symlink it into the per-project state dir). *)
      let session_id = Session_manifest.generate_id () in
      Stage.session_id ~etc_dir:(Session.etc_dir session) session_id;
      (* Boot path only: --show neither holds a network slot nor
         touches a current-session-<i> symlink, so it stays usable —
         and harmless — while real sessions are running. Slot before
         manifest so the manifest records which identity this
         session booted with. *)
      let slot =
        if !show_only then None
        else Some (Session.acquire_slot session)
      in
      let manifest =
        Session_manifest.build
          ~id:session_id
          ~launch_cwd:(Sys.getcwd ())
          ~slot
          ~source
          ~policy
      in
      (* Only a real launch is a session. --show used to register here
         too, so every dry run left an "exited" row in `ls`. *)
      if not !show_only then
        Session_manifest.write
          ~xdg_state_home:(xdg_state_home ())
          ~project_state_dir:policy.state_dir
          manifest;
      if !show_only then do_show ~session policy
      else begin
        let flake = flake_from_env_or_die () in
        let slot_n = match slot with Some i -> i | None -> 0 in
        let guest_user =
          Option.value policy.Policy.guest.username ~default:"corral"
        in
        (* Per-session ssh material, staged for the guest. Needs the
           slot (the guest address goes into known_hosts), so it runs
           after acquire_slot rather than with the rest of Stage. *)
        if policy.Policy.session.ssh then begin
          Ssh.generate
            ~state_dir:(Session.state_dir session)
            ~etc_dir:(Session.etc_dir session)
            ~slot:slot_n;
        end;
        exit_code :=
          Boot.run ~fast:!fast ~detach:!detach
            ~on_vm_pid:(fun ~pid ->
              (* Written for EVERY boot, not just detached: a foreground
                 VM runs sshd too, so `attach` can open a second shell
                 into it — and, more importantly, this file is where
                 `ls`/`clean` learn the VM's real liveness. Keying that
                 on the launcher pid is what let `clean` kill the shares
                 of a foreground VM whose launcher had been killed. *)
              if policy.Policy.session.ssh then
                Ssh.write ~state_dir:(Session.state_dir session)
                  Ssh.
                    {
                      id = session_id;
                      project = policy.Policy.project;
                      slot = slot_n;
                      guest_ip = Ssh.guest_ip ~slot:slot_n;
                      user = guest_user;
                      key = Session.state_dir session ^ "/id_ed25519";
                      known_hosts = Session.state_dir session ^ "/known_hosts";
                      runner_pid = pid;
                      detached = !detach;
                    };
              if not !detach then ()
              else begin
              (* Hand the virtiofsds over to init. They are registered
                 for kill-on-exit, and this launcher is about to exit —
                 without this the shares vanish the instant we return
                 and cloud-hypervisor dies with "vhost-user: can't
                 connect to peer". The runner itself was never
                 registered. *)
              Session.disown_children session;
              (* Claim the slot for the VM rather than for this
                 launcher, which is about to exit. *)
              Session.mark_slot_detached ~state_base ~slot:slot_n ~pid;
              (* One statement about the VM's state, then a block of
                 copy-pasteable commands — never mix the two (a path is
                 not a command; label it or make it one). *)
              if !auto_attach then
                Util.log_info
                  "VM running (session %s, slot %d); attaching this \
                   terminal once its sshd is up"
                  session_id slot_n
              else begin
                Util.log_info
                  "VM running detached (session %s, slot %d); state in %s"
                  session_id slot_n (Session.state_dir session);
                Util.log_info "  attach:   corral attach %s" session_id;
                Util.log_info "  stop:     corral down %s" session_id;
                Util.log_info "  console:  tail -f %s/console.log"
                  (Session.state_dir session)
              end
              end)
            ~on_runner:(fun ~store_path ~closure_bytes ->
              Session_manifest.record_runner
                ~xdg_state_home:(xdg_state_home ())
                ~id:session_id ~store_path ~closure_bytes)
            ~session ~policy ~flake ()
      end);
  if !exit_code <> 0 then begin
    if !keep_state then
      Util.log_error
        "session exited with rc=%d; state preserved at %s"
        !exit_code !state_dir_seen
    else
      Util.log_error
        "session exited with rc=%d (re-run with --keep-state to \
         preserve the session dir for debugging)"
        !exit_code;
    exit !exit_code
  end
  else if !keep_state && (not !detach) && !state_dir_seen <> "" then
    (* Clean exit, but --keep-state was set so Session.with_state did
       NOT rm the state dir. Surface the path so the user doesn't
       have to remember it. Not on --detach: the session has NOT
       ended — only this launcher — and the detach block above
       already named the state dir. *)
    Util.log_info
      "session ended cleanly; state preserved at %s" !state_dir_seen;
  if !auto_attach then begin
    match Ssh.read ~state_dir:!state_dir_seen with
    | None ->
        Util.log_error
          "VM booted but its attach.json is missing (%s); \
           try `corral attach`" !state_dir_seen;
        exit 1
    | Some a ->
        if Ssh.wait_ready a then attach_here a
        else begin
          Util.log_error "could not reach the guest's sshd";
          print_leave_note a;
          Util.log_info "  console:  tail -f %s/console.log" !state_dir_seen;
          exit 1
        end
  end

let () =
  try main () with
  | Failure msg ->
      Util.log_error "%s" msg;
      (* Any real failure (not user-initiated Ctrl-C, which the signal
         handler exits 130 directly) surfaces --keep-state for triage. *)
      if not !keep_state then
        Util.log_info
          "(re-run with --keep-state to preserve the session dir for \
           debugging)";
      exit 1
  | Sys_error msg ->
      Util.log_error "%s" msg;
      if not !keep_state then
        Util.log_info
          "(re-run with --keep-state to preserve the session dir for \
           debugging)";
      exit 1
