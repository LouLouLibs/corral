(* Apptainer backend (#18). Pure rendering; see apptainer.mli. *)

type opts = {
  image : string;
  state_dir : string;
  instance : string;
  project : string;
  time : string option;
  partition : string option;
  account : string option;
  gpu : string option;
  exclude : string list;
  job_name : string option;
  session : string option;
  extra_binds : bind list;
}

and bind = { src : string; dst : string; ro : bool }

let parse_bind s =
  let abs x = String.length x > 0 && x.[0] = '/' in
  let mk src dst ro =
    if not (abs src) then Error (Printf.sprintf "--bind %s: source must be absolute" s)
    else if not (abs dst) then Error (Printf.sprintf "--bind %s: target must be absolute" s)
    else Ok { src; dst; ro }
  in
  match String.split_on_char ':' s with
  | [ src ] -> mk src src false
  | [ src; dst ] -> mk src dst false
  | [ src; dst; "ro" ] -> mk src dst true
  | [ src; dst; "rw" ] -> mk src dst false
  | _ -> Error (Printf.sprintf "--bind %s: expected SRC[:DST[:ro|rw]]" s)

let q = Filename.quote

(* Inside the cage. The etc dir mirrors the microVM's /etc/corral so
   the staged files (and the instructions that name them) keep their
   paths; run/ carries the egress socket. *)
let etc = "/etc/corral"
let bin_dir = etc ^ "/bin"
let run_dir = "/run/corral"
let sock = run_dir ^ "/egress.sock"
let proxy_port = 3128
let ca_bundle = "/tmp/vm-ca-bundle.crt"

let base_dir ~state_dir = state_dir ^ "/apptainer"

let session_dir_of ~state_dir = function
  | None -> base_dir ~state_dir
  | Some n -> base_dir ~state_dir ^ "/sessions/" ^ n

let session_dir o = session_dir_of ~state_dir:o.state_dir o.session

(* One $HOME for every session of a project: one agent login, one
   history, whichever session it runs in. *)
let home_dir_of ~state_dir = base_dir ~state_dir ^ "/home"
let home_dir o = home_dir_of ~state_dir:o.state_dir

let check_session_name n =
  let ok_char c = (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c = '-' in
  let n = String.lowercase_ascii n in
  if n = "" || String.length n > 24 then Error "--session: 1 to 24 characters"
  else if not (String.for_all ok_char n) then
    Error "--session: letters, digits and '-' only"
  else if n.[0] = '-' || n.[String.length n - 1] = '-' then
    Error "--session: must not start or end with '-'"
  else Ok n

let sessions ~state_dir =
  let base = base_dir ~state_dir in
  let named =
    match Sys.readdir (base ^ "/sessions") with
    | a -> List.sort compare (Array.to_list a)
    | exception Sys_error _ -> []
  in
  List.filter_map
    (fun n ->
      let d = session_dir_of ~state_dir n in
      if Sys.file_exists (d ^ "/job.id") then Some (n, d) else None)
    (None :: List.map Option.some named)

let guest_user (p : Policy.t) =
  match p.guest.username with Some u -> u | None -> "corral"

let guest_hostname (p : Policy.t) =
  match p.guest.hostname with Some h -> h | None -> "corral"

let home p = "/home/" ^ guest_user p

let fenced (p : Policy.t) =
  (not p.egress.none) && p.egress.mode = Policy.Allowlist

let airgap (p : Policy.t) = p.egress.none || p.egress.mode = Policy.Airgap

let has_proxy_secrets (p : Policy.t) =
  List.exists (fun (s : Policy.secret) -> s.scope = Policy.Proxy_only) p.secrets

let julia_in_tools (p : Policy.t) =
  List.exists (fun t -> t = "julia" || t = "julia-bin") p.tools

(* --- binds --------------------------------------------------------- *)

(* An agent's extra host skills (skillsHost, resolved to one path per
   skill), each bound read-only at /var/lib/corral-skills/<agent>/<name>. *)
let skills_mount (a : Policy.agent) = "/var/lib/corral-skills/" ^ a.name

let skill_binds (p : Policy.t) (a : Policy.agent) =
  if p.auth <> Policy.Bind then []
  else
    List.map
      (fun src -> (src, skills_mount a ^ "/" ^ Filename.basename src))
      (List.filter (fun d -> not (Filename.is_relative d)) a.skills_host)

let binds ?(is_file = fun _ -> false) ?session ?(for_job = false) (p : Policy.t) o =
  let s = match session with Some s -> s | None -> session_dir o in
  let work_ro = p.work.default = Policy.Ro in
  let work = { src = o.project; dst = "/work"; ro = work_ro } in
  let carve =
    List.map
      (fun rel -> { src = o.project ^ "/" ^ rel; dst = "/work/" ^ rel; ro = true })
      p.work.read_only
  in
  (* Hidden paths: an empty read-only dir over a directory, /dev/null
     over a file (a dir cannot be bound onto a file). *)
  let hidden =
    List.map
      (fun rel ->
        let src = if is_file (o.project ^ "/" ^ rel) then "/dev/null" else s ^ "/empty" in
        { src; dst = "/work/" ^ rel; ro = true })
      p.work.hidden
  in
  let inputs =
    List.map
      (fun i -> { src = i; dst = "/inputs/" ^ Filename.basename i; ro = true })
      p.inputs
  in
  let shares =
    List.map
      (fun (sh : Policy.share) ->
        { src = sh.source; dst = sh.mount_point; ro = sh.read_only })
      p.shares
  in
  let configs =
    if p.auth <> Policy.Bind then []
    else
      List.filter_map
        (fun (a : Policy.agent) ->
          match a.config_host with
          | Some h -> Some { src = h; dst = a.config_guest; ro = true }
          | None -> None)
        (Policy.agents p)
      @ List.concat_map
          (fun a -> List.map (fun (src, dst) -> { src; dst; ro = true }) (skill_binds p a))
          (Policy.agents p)
  in
  let etc_binds =
    [ { src = s ^ "/etc"; dst = etc; ro = true } ]
    (* The cage must never read what only the host-side proxy needs. *)
    @ (if fenced p then
         [ { src = "/dev/null"; dst = etc ^ "/proxy-ca-key.pem"; ro = true } ]
       else [])
    @ (if has_proxy_secrets p then
         [ { src = s ^ "/empty"; dst = etc ^ "/proxy-secrets"; ro = true } ]
       else [])
  in
  (* Always bound: the ready marker lives here, and when fenced the
     egress socket too. *)
  let run = [ { src = s ^ "/run"; dst = run_dir; ro = false } ] in
  (* The agent bus and the pane mailbox (docs/dev/panes.md): mounts of
     their own, after /run/corral, so the cage cannot swap them for links.
     Same paths as Panes.mounts. *)
  let run = if for_job then [] else run in
  (* The Slurm mailbox (docs/dev/slurm.md), the same way. Same paths as
     Slurm_broker.mounts. *)
  let slurm =
    if for_job || not p.apptainer.submit.sub_enable then []
    else
      [ { src = s ^ "/slurm/mbox/req"; dst = run_dir ^ "/slurm/req"; ro = false };
        { src = s ^ "/slurm/mbox/rep"; dst = run_dir ^ "/slurm/rep"; ro = false } ]
  in
  let panes =
    if for_job || not p.apptainer.panes.enable then []
    else
      [ { src = s ^ "/mbox/req"; dst = run_dir ^ "/panes/req"; ro = false };
        { src = s ^ "/mbox/rep"; dst = run_dir ^ "/panes/rep"; ro = false };
        { src = s ^ "/bus"; dst = run_dir ^ "/bus"; ro = false } ]
  in
  (work :: carve) @ hidden @ inputs @ shares @ configs @ etc_binds @ run @ slurm @ panes
  @ o.extra_binds

let bind_flag b =
  Printf.sprintf "--bind %s" (q (b.src ^ ":" ^ b.dst ^ if b.ro then ":ro" else ""))

(* --- profile --------------------------------------------------------- *)

let profile ?(extra_env = []) (p : Policy.t) =
  let b = Buffer.create 1024 in
  let add = Buffer.add_string b in
  add "# /etc/corral/profile.sh: generated by corral apptainer.\n";
  add "# Sourced by every login shell and by init.sh before startup commands.\n";
  (* bin/ first: its shims must shadow the image's own binaries. *)
  add (Printf.sprintf "export PATH=%s:/bin:/usr/bin\n" bin_dir);
  (* The agent bus address: the rex pane, else this shell. *)
  if p.apptainer.panes.enable then
    add "export CORRAL_AGENT=\"${CORRAL_AGENT:-a$RANDOM$RANDOM$RANDOM}\"\n";
  (* Ctrl-G in claude and codex: the editor in a rex float (corral-pane
     edit). Before env, so a policy's VISUAL wins. *)
  if p.apptainer.panes.enable then add (Printf.sprintf "export VISUAL=%s/corral-edit\n" bin_dir);
  add (Printf.sprintf "export GIT_CONFIG_SYSTEM=%s/gitconfig\n" etc);
  if fenced p then begin
    let url = Printf.sprintf "http://127.0.0.1:%d" proxy_port in
    List.iter
      (fun v -> add (Printf.sprintf "export %s=%s\n" v url))
      [ "HTTPS_PROXY"; "https_proxy"; "HTTP_PROXY"; "http_proxy" ];
    add "export NO_PROXY=localhost,127.0.0.1 no_proxy=localhost,127.0.0.1\n";
    (* The proxy MITMs; trust its per-session CA on top of the image's. *)
    List.iter
      (fun v -> add (Printf.sprintf "export %s=%s\n" v ca_bundle))
      [ "SSL_CERT_FILE"; "NIX_SSL_CERT_FILE"; "CURL_CA_BUNDLE"; "REQUESTS_CA_BUNDLE" ];
    add (Printf.sprintf "export NODE_EXTRA_CA_CERTS=%s/proxy-ca.pem\n" etc)
  end;
  if julia_in_tools p then begin
    add "export JULIA_DEPOT_PATH=/work/.julia\n";
    if p.julia.env <> "" then
      add (Printf.sprintf "export JULIA_PROJECT=%s\n" (q ("/work/" ^ p.julia.env)))
  end;
  List.iter
    (fun (a : Policy.agent) ->
      if a.config_env <> "" then
        add (Printf.sprintf "export %s=\"$HOME\"/%s\n" a.config_env (q a.config_dir)))
    (Policy.agents p);
  (* Same order as the guest's loginShellInit: secrets, then env (a name
     in both resolves to the env value). *)
  add
    {|if [ -d /etc/corral/agent-secrets ]; then
  for _vm_f in /etc/corral/agent-secrets/*; do
    [ -f "$_vm_f" ] || continue
    export "$(basename "$_vm_f")=$(cat "$_vm_f")"
  done
  unset _vm_f
fi
[ -f /etc/corral/env-vars ] && . /etc/corral/env-vars
|};
  (* Site values from --env, last so they win over the policy's: what this
     host needs that the policy (shared with the microVM) does not say, e.g.
     a Julia depot the site provides after /work/.julia. *)
  List.iter (fun (k, v) -> add (Printf.sprintf "export %s=%s\n" k (q v))) extra_env;
  Buffer.contents b

(* --- agent wrappers -------------------------------------------------- *)

(* Run [command] from the image's PATH, never a shim of bin/ (a shim
   named like the command would otherwise exec itself). *)
let exec_real command args =
  Printf.sprintf
    "#!/bin/bash\nreal=\"$(PATH=/bin:/usr/bin command -v %s)\" || { echo %s >&2; exit 127; }\nexec \"$real\" %s\"$@\"\n"
    (q command)
    (q (command ^ ": not in the image"))
    (String.concat "" (List.map (fun a -> q a ^ " ") args))

(* Flags a bare agent command needs in the cage. codex's own sandbox
   (bubblewrap) cannot nest in Apptainer's: --containall gives a minimal
   /dev without /dev/full, and past that bwrap cannot remount /. Turn the
   in-process sandbox off and keep the approval prompts; the cage is the
   boundary. *)
let claude_settings_path = etc ^ "/claude-settings.json"

(* jq -s over [user's hooks.json; corral's]: drop the user's entries that
   run corral-pane hook (an older corral's), then add corral's. *)
let codex_hooks_merge =
  {|.[0] as $u | .[1] as $c
| ($u.hooks // {} | with_entries(.value |= map(select(tostring | contains("corral-pane hook") | not)))
   | with_entries(select(.value | length > 0))) as $kept
| $u + {hooks: (reduce ($c.hooks | to_entries[]) as $e ($kept; .[$e.key] = ((.[$e.key] // []) + $e.value)))}|}
let codex_hooks_path = etc ^ "/codex-hooks.json"

(* With the agent bus (apptainer.panes), claude also loads the bus hooks
   from a settings file of corral's; the user's own settings still apply. *)
let bare_flags (p : Policy.t) (a : Policy.agent) =
  match a.preset with
  | "codex" -> [ "-c"; "sandbox_mode=\"danger-full-access\"" ]
  | "claude" when p.apptainer.panes.enable -> [ "--settings"; claude_settings_path ]
  | _ -> []

let wrappers (p : Policy.t) =
  List.filter_map
    (fun (a : Policy.agent) ->
      match bare_flags p a with
      | [] -> None
      | fl -> Some (a.command, exec_real a.command fl))
    (Policy.agents p)
  |> List.sort_uniq (fun (x, _) (y, _) -> compare x y)

(* --- gitconfig ------------------------------------------------------- *)

let gitconfig (p : Policy.t) =
  let b = Buffer.create 512 in
  let add = Buffer.add_string b in
  let opt = function Some s -> s | None -> "" in
  add (Printf.sprintf "[user]\n    name = %s\n    email = %s\n" (opt p.git.name) (opt p.git.email));
  add "[safe]\n    directory = /work\n    directory = /work/*\n";
  if p.git.allowed_github_orgs <> [] then begin
    add "[url \"https://blocked.invalid/\"]\n    insteadOf = https://github.com/\n";
    List.iter
      (fun e ->
        add
          (Printf.sprintf "[url \"https://github.com/%s/\"]\n    insteadOf = https://github.com/%s/\n" e e);
        if String.contains e '/' then
          add
            (Printf.sprintf
               "[url \"https://github.com/%s.git\"]\n    insteadOf = https://github.com/%s.git\n" e e))
      p.git.allowed_github_orgs
  end;
  Buffer.contents b

(* --- init.sh --------------------------------------------------------- *)

let words l = String.concat " " (List.map q l)

(* The skills in the host dirs [dirs]: one path per skill (an entry that
   is, or links to, a directory), first name wins. A path may be a link:
   its bind follows it, so a skill that links outside its dir still
   arrives whole. *)
let skill_entries ?(list_dir = fun d -> try Array.to_list (Sys.readdir d) with Sys_error _ -> [])
    ?(is_dir = fun p -> try Sys.is_directory p with Sys_error _ -> false) dirs =
  let seen = Hashtbl.create 8 in
  List.concat_map
    (fun d ->
      List.filter_map
        (fun n ->
          let path = Filename.concat d n in
          if n = "" || n.[0] = '.' || Hashtbl.mem seen n || not (is_dir path) then None
          else (Hashtbl.add seen n (); Some path))
        (List.sort compare (list_dir d)))
    dirs

let with_host_configs ?list_dir ?is_dir ~home (p : Policy.t) : Policy.t =
  if p.auth <> Policy.Bind || home = "" then p
  else
    let set (a : Policy.agent) =
      let a =
        match a.config_host with
        | Some _ -> a
        | None -> { a with config_host = Some (Filename.concat home a.config_dir) }
      in
      let skills_host =
        skill_entries ?list_dir ?is_dir
          (List.map (fun d -> if Filename.is_relative d then Filename.concat home d else d) a.skills_host)
      in
      { a with skills_host }
    in
    { p with agent = set p.agent; extra_agents = List.map set p.extra_agents }

(* Where the agent looks for user-level skills, under its config dir. *)
let skills_subdir (a : Policy.agent) =
  match a.preset with "antigravity" -> "config/skills" | _ -> "skills"

let agent_init (p : Policy.t) (a : Policy.agent) =
  let b = Buffer.create 1024 in
  let add = Buffer.add_string b in
  add (Printf.sprintf "\n# ---- %s (%s) ----\n" a.name a.command);
  add (Printf.sprintf "config_dir=\"$HOME\"/%s\n" (q a.config_dir));
  add (Printf.sprintf "ro_bind=%s\n" (q a.config_guest));
  add (Printf.sprintf "instructions=%s\n" (q a.instructions_file));
  add
    (Printf.sprintf "staged=%s\n"
       (q (Printf.sprintf "%s/instructions/%s/%s" etc a.name a.instructions_file)));
  add "mkdir -p \"$config_dir\"\n";
  (* The agent bus's codex hooks, merged into the cage-owned CODEX_HOME's
     hooks.json: the user's own entries are kept, corral's replaced. *)
  if p.apptainer.panes.enable && a.preset = "codex" then
    add
      (Printf.sprintf
         {|f="$config_dir/hooks.json"
if [ -L "$f" ] || { [ -e "$f" ] && [ ! -f "$f" ]; }; then
  echo "== $f is not a regular file: codex gets no agent-bus hooks" >> "$log"
elif [ -f "$f" ]; then
  if jq -s %s "$f" %s > "$f.corral" 2>>"$log"; then mv "$f.corral" "$f"; else
    rm -f "$f.corral"; echo "== $f: could not merge the agent-bus hooks" >> "$log"; fi
else
  install -m 600 %s "$f"
fi
|}
         (q codex_hooks_merge) codex_hooks_path codex_hooks_path);
  let bind = p.auth = Policy.Bind in
  (match a.config_mode with
   | Policy.Writable ->
       (* $HOME persists, so the config dir is the state namespace;
          seed files are re-copied every launch (host copy wins). *)
       if bind then
         List.iter
           (fun f ->
             add
               (Printf.sprintf
                  "[ -f \"$ro_bind\"/%s ] && install -m 600 \"$ro_bind\"/%s \"$config_dir\"/%s\n"
                  (q f) (q f) (q f)))
           a.seed_files
   | Policy.Symlinks ->
       (* Link every top-level entry of the RO bind, except what must be
          a real (writable, persistent) path here. *)
       let keep = a.state_dirs @ a.state_files @ a.sync_files @ [ a.instructions_file; List.hd (String.split_on_char '/' (skills_subdir a)) ] in
       if bind then begin
         add (Printf.sprintf "keep=(%s)\n" (words keep));
         add
           {|for src in "$ro_bind"/* "$ro_bind"/.[!.]* "$ro_bind"/..?*; do
  [ -e "$src" ] || continue
  base="$(basename "$src")"
  skip=0; for k in "${keep[@]}"; do [ "$base" = "$k" ] && skip=1; done
  [ "$skip" = 1 ] && continue
  ln -sfn "$src" "$config_dir/$base"
done
|}
       end;
       List.iter
         (fun d ->
           add
             (Printf.sprintf
                "[ -L \"$config_dir\"/%s ] && rm -f \"$config_dir\"/%s; mkdir -p \"$config_dir\"/%s\n"
                (q d) (q d) (q d)))
         a.state_dirs;
       List.iter
         (fun f ->
           add
             (Printf.sprintf
                "[ -L \"$config_dir\"/%s ] && rm -f \"$config_dir\"/%s; [ -e \"$config_dir\"/%s ] || : > \"$config_dir\"/%s\n"
                (q f) (q f) (q f) (q f)))
         a.state_files;
       (* sync files: a link into the RO bind would run the cage on the
          host's credentials. Drop links; a regular file persists. *)
       List.iter
         (fun f ->
           add (Printf.sprintf "[ -L \"$config_dir\"/%s ] && rm -f \"$config_dir\"/%s\n" (q f) (q f)))
         a.sync_files);
  (* Skills: a real dir in the agent's config, holding links to the
     user's own (the host's <configDir>/skills, when bound) and a copy of
     what corral staged (the backend's inside skill). Rebuilt each start:
     a skill the host dropped goes, one the cage made itself stays. *)
  add
    (Printf.sprintf
       {|sk="$config_dir/%s"
[ -L "$sk" ] && rm -f "$sk"
mkdir -p "$sk"
for e in "$sk"/*; do [ -L "$e" ] && rm -f "$e"; done
for src in "$ro_bind/%s" %s; do
  [ -d "$src" ] || continue
  for e in "$src"/*; do [ -e "$e" ] && ln -sfn "$e" "$sk/$(basename "$e")"; done
done
for d in %s/*/; do
  [ -f "$d/SKILL.md" ] || continue
  n="$(basename "$d")"; rm -rf "${sk:?}/$n"; cp -r "$d" "$sk/$n"; chmod -R u+w "$sk/$n"
done
|}
       (skills_subdir a) (skills_subdir a)
       (if skill_binds p a = [] then "" else q (skills_mount a))
       (q (etc ^ "/skills")));
  add
    {|out="$config_dir/$instructions"
rm -f "$out"
if [ -f "$ro_bind/$instructions" ]; then
  cat "$ro_bind/$instructions" > "$out"
  printf '\n\n---\n\n' >> "$out"
fi
[ -f "$staged" ] && cat "$staged" >> "$out"
|};
  Buffer.contents b

let init_script (p : Policy.t) =
  let b = Buffer.create 4096 in
  let add = Buffer.add_string b in
  add "#!/bin/bash\n";
  add "# /etc/corral/init.sh: main process of the instance. Generated by\n";
  add "# corral apptainer; re-run the launcher instead of editing.\n";
  add "set -u\numask 077\n";
  add (Printf.sprintf ". %s/profile.sh\n" etc);
  add "mkdir -p \"$HOME/.corral\"\n";
  let log =
    match p.startup.log_file with
    | Some f -> q f
    | None -> "\"$HOME/.corral/startup${CORRAL_SESSION:+-$CORRAL_SESSION}.log\""
  in
  add (Printf.sprintf "log=%s\n" log);
  add "echo \"== $(date -Is) session start\" >> \"$log\"\n";
  if fenced p then begin
    add
      (Printf.sprintf "cat /etc/ssl/certs/ca-bundle.crt %s/proxy-ca.pem > %s\n" etc ca_bundle);
    (* The only way out of the cage: loopback :3128 -> the host proxy's
       unix socket. *)
    add
      (Printf.sprintf "corral-egress-proxy --relay-from 127.0.0.1:%d --relay-to unix:%s >> \"$log\" 2>&1 &\n"
         proxy_port sock)
  end;
  (* This job's shells record their directories afresh (Resume). *)
  add Resume.init_clear;
  add
    {|cat > "$HOME/.bash_profile" <<'EOF'
. /etc/corral/profile.sh
[ -f ~/.bashrc ] && . ~/.bashrc
|};
  add Resume.bash_profile_hook;
  add "EOF\n";
  List.iter (fun a -> add (agent_init p a)) (Policy.agents p);
  add "\ncd /work\n";
  List.iteri
    (fun i (c : Policy.startup_command) ->
      add (Printf.sprintf "echo \"== startup %d: \"%s >> \"$log\"\n" i (q c.command));
      add (Printf.sprintf "if ! bash -c %s >> \"$log\" 2>&1; then\n" (q c.command));
      match c.on_failure with
      | Policy.On_failure_warn ->
          add (Printf.sprintf "  echo \"== startup %d failed (warn)\" >> \"$log\"\nfi\n" i)
      | Policy.On_failure_block ->
          add
            (Printf.sprintf
               "  echo \"== startup %d failed (block): stopping\" >> \"$log\"\n  echo failed > %s/ready\n  exit 1\nfi\n"
               i run_dir))
    p.startup.commands;
  add (Printf.sprintf "echo ok > %s/ready\n" run_dir);
  add "echo \"== $(date -Is) ready\" >> \"$log\"\n";
  add "exec sleep infinity\n";
  Buffer.contents b

(* --- job.sh ---------------------------------------------------------- *)

let proxy_args p =
  [ "--listen"; "unix:" ^ sock;
    "--egress-hosts"; etc ^ "/egress-hosts";
    "--proxy-ca-cert"; etc ^ "/proxy-ca.pem";
    "--proxy-ca-key"; etc ^ "/proxy-ca-key.pem";
    "--proxy-auth-config"; etc ^ "/proxy-auth.conf" ]
  @ if has_proxy_secrets p then [ "--secret-dir"; etc ^ "/proxy-secrets" ] else []

let common_flags =
  [ "--containall"; "--cleanenv"; "--no-mount"; "bind-paths,cwd" ]

let job_comment = "corral"

let job_script ?is_file ?(corral = "corral") (p : Policy.t) o =
  let b = Buffer.create 4096 in
  let add = Buffer.add_string b in
  let line fmt = Printf.ksprintf (fun s -> add s; add "\n") fmt in
  let s = session_dir o in
  line "#!/bin/bash";
  line "#SBATCH --job-name=%s" (Option.value o.job_name ~default:o.instance);
  line "#SBATCH --comment=%s" job_comment;
  line "#SBATCH --nodes=1 --ntasks=1 --cpus-per-task=%d" p.resources.vcpu;
  line "#SBATCH --mem=%dM" p.resources.mem_mb;
  Option.iter (line "#SBATCH --time=%s") o.time;
  Option.iter (line "#SBATCH --partition=%s") o.partition;
  Option.iter (line "#SBATCH --account=%s") o.account;
  Option.iter (line "#SBATCH --gres=%s") o.gpu;
  if o.exclude <> [] then line "#SBATCH --exclude=%s" (String.concat "," o.exclude);
  line "#SBATCH --output=%s/job-%%j.log" s;
  line "# Generated by corral apptainer from the policy for %s." o.project;
  line "# Re-run the launcher instead of editing: it restages etc/ every launch.";
  line "set -euo pipefail";
  line "S=%s" (q s);
  line "IMAGE=%s" (q o.image);
  line "NAME=%s" (q o.instance);
  line "echo \"${SLURM_JOB_ID:-none}\" > \"$S/job.id\"";
  line "hostname > \"$S/job.node\"";
  line "echo \"${SLURM_STEP_ID:-}\" > \"$S/job.step\"";
  line "rm -f \"$S/run/ready\" \"$S/run/egress.sock\"";
  line "PROXY= TMPW= SLURMB=";
  line "cleanup() {";
  line "  apptainer instance stop \"$NAME\" >/dev/null 2>&1 || true";
  line "  [ -n \"$PROXY\" ] && kill \"$PROXY\" 2>/dev/null || true";
  line "  [ -n \"$SLURMB\" ] && kill \"$SLURMB\" 2>/dev/null || true";
  line "  [ -n \"$TMPW\" ] && rm -rf \"$TMPW\" || true";
  line "}";
  line "trap cleanup EXIT INT TERM";
  if fenced p then begin
    line "";
    line "# Host side of the fence: the allowlisting proxy, with the host's";
    line "# network, reachable only through a socket in a 0700 dir.";
    let proxy_args = proxy_args p in
    (* --no-mount bind-paths also drops the site's resolv.conf and hosts
       (they come in as configured bind paths), which leaves the proxy
       unable to resolve anything: bind the host's own. *)
    line "apptainer exec %s \\" (words common_flags);
    line "    --bind /etc/resolv.conf:/etc/resolv.conf:ro --bind /etc/hosts:/etc/hosts:ro \\";
    line "    --bind \"$S/etc:%s:ro\" --bind \"$S/run:%s\" \\" etc run_dir;
    line "    \"$IMAGE\" corral-egress-proxy %s \\" (words proxy_args);
    line "    > \"$S/proxy.log\" 2>&1 &";
    line "PROXY=$!";
    line "for _ in $(seq 60); do [ -S \"$S/run/egress.sock\" ] && break; sleep 0.5; done";
    line "[ -S \"$S/run/egress.sock\" ] || { echo 'egress proxy did not start:' >&2; tail -20 \"$S/proxy.log\" >&2; exit 1; }"
  end;
  if p.apptainer.submit.sub_enable then begin
    line "";
    line "# Slurm from the cage (docs/dev/slurm.md): the broker, on this side.";
    line "%s apptainer-slurm-broker \"$S\" >> \"$S/slurm/broker.log\" 2>&1 < /dev/null &" (q corral);
    line "SLURMB=$!"
  end;
  line "";
  line "# The cage.";
  let net =
    if fenced p || airgap p then [ "--net"; "--network"; "none" ] else []
  in
  let flags =
    common_flags @ net
    @ (if o.gpu <> None then [ "--nv" ] else [])
    @ [ "--hostname"; guest_hostname p;
        "--home"; home_dir o ^ ":" ^ home p ]
    (* No --pwd: `instance run` rejects it; init.sh does `cd /work`. *)
  in
  (* /tmp: with --containall Apptainer gives the cage a tmpfs capped by the
     site's sessiondir size (64 MB is common), too small for a Python or
     Julia download. --workdir puts /tmp and /var/tmp on node-local disk. *)
  line "TMPW=\"${TMPDIR:-/tmp}/$NAME-${SLURM_JOB_ID:-$$}\"";
  line "mkdir -p -m 700 \"$TMPW\"";
  line "apptainer instance run %s \\" (words flags);
  line "    --workdir \"$TMPW\" \\";
  List.iter (fun bd -> line "    %s \\" (bind_flag bd)) (binds ?is_file p o);
  (* Unfenced, the cage has the host's network but, as for the proxy
     above, --no-mount bind-paths took the site's resolv.conf and hosts
     away: without them it can reach an address and resolve no name. *)
  if not (fenced p || airgap p) then
    List.iter
      (fun f -> line "    %s \\" (bind_flag { src = f; dst = f; ro = true }))
      [ "/etc/resolv.conf"; "/etc/hosts" ];
  line "    \"$IMAGE\" \"$NAME\" /bin/bash %s/init.sh" etc;
  line "";
  line "# Hold the allocation while the instance lives.";
  line "while apptainer instance list \"$NAME\" 2>/dev/null | grep -q \"^$NAME[[:space:]]\"; do";
  line "  sleep 30";
  line "done";
  Buffer.contents b

(* --- jobs from the cage (docs/dev/slurm.md) ------------------------------ *)

(* $S/slurm/run-job.sh JOBDIR ARGS...: run by an agent's Slurm job, on
   its node. Starts the job's own egress proxy when fenced, then runs
   the script in the cage's image with the cage's binds (no mailboxes),
   through /etc/corral/job-init.sh. *)
let job_runner ?is_file (p : Policy.t) o =
  let b = Buffer.create 4096 in
  let add = Buffer.add_string b in
  let line fmt = Printf.ksprintf (fun s -> add s; add "\n") fmt in
  let s = session_dir o in
  line "#!/bin/bash";
  line "# Generated by corral apptainer: runs an agent's Slurm job in the cage's";
  line "# image. Re-run the launcher instead of editing.";
  line "set -euo pipefail";
  line "S=%s" (q s);
  line "IMAGE=%s" (q o.image);
  line "J=\"$1\"; shift";
  line "T=\"${SLURM_JOB_ID:-$$}\"";
  line "PROXY= TMPW= R= CHILD= STARTING= TERMED=";
  line "cleanup() {";
  line "  [ -n \"$PROXY\" ] && kill \"$PROXY\" 2>/dev/null || true";
  line "  [ -n \"$TMPW\" ] && rm -rf \"$TMPW\" || true";
  line "  [ -n \"$R\" ] && rm -rf \"$R\" || true";
  line "}";
  line "trap cleanup EXIT";
  (* Before the job's apptainer starts: just exit. While it starts: note
     it, and pass it on once its pid is known. After: pass it on. *)
  line "trap 'if [ -n \"$CHILD\" ]; then kill -TERM \"$CHILD\" 2>/dev/null; elif [ -n \"$STARTING\" ]; then TERMED=1; else exit 143; fi' TERM INT";
  (* Fresh dirs every attempt: the job can write in its run dir (it is
     /run/corral there), and a requeue after a crash that skipped the
     cleanup must not find, and follow, what it left. *)
  line "R=$(mktemp -d \"$J/run-$T.XXXXXX\")";
  line "mkdir -m 700 \"$R/job\"";
  line "cp \"$J/script\" \"$R/job/script\"";
  line "chmod 700 \"$R/job/script\"";
  if fenced p then begin
    line "apptainer exec %s --no-eval \\" (words common_flags);
    line "    --bind /etc/resolv.conf:/etc/resolv.conf:ro --bind /etc/hosts:/etc/hosts:ro \\";
    line "    --bind \"$S/etc:%s:ro\" --bind \"$R:%s\" \\" etc run_dir;
    line "    \"$IMAGE\" corral-egress-proxy %s \\" (words (proxy_args p));
    line "    > \"$J/proxy-$T.log\" 2>&1 &";
    line "PROXY=$!";
    line "for _ in $(seq 60); do [ -S \"$R/egress.sock\" ] && break; sleep 0.5; done";
    line "[ -S \"$R/egress.sock\" ] || { echo 'corral: egress proxy did not start:' >&2; tail -20 \"$J/proxy-$T.log\" >&2; exit 1; }"
  end;
  line "# Only now, after the proxy started: the job's Slurm variables and its";
  line "# settings (cage values), into the image; --no-eval keeps them literal.";
  line "for v in ${!SLURM_@} ${!CORRAL_JOB_@}; do export \"APPTAINERENV_$v=${!v}\"; done";
  line "TMPW=$(mktemp -d \"${TMPDIR:-/tmp}/corral-job-$T.XXXXXX\")";
  let net = if fenced p || airgap p then [ "--net"; "--network"; "none" ] else [] in
  let flags =
    common_flags @ net @ [ "--hostname"; guest_hostname p; "--home"; home_dir o ^ ":" ^ home p ]
  in
  line "STARTING=1";
  line "apptainer exec %s --no-eval \\" (words flags);
  line "    --workdir \"$TMPW\" \\";
  List.iter (fun bd -> line "    %s \\" (bind_flag bd)) (binds ?is_file ~for_job:true p o);
  line "    --bind \"$R:%s\" \\" run_dir;
  if not (fenced p || airgap p) then
    List.iter
      (fun f -> line "    %s \\" (bind_flag { src = f; dst = f; ro = true }))
      [ "/etc/resolv.conf"; "/etc/hosts" ];
  line "    \"$IMAGE\" /bin/bash %s/job-init.sh \"$@\" &" etc;
  (* In the background, so a TERM (scancel) is handled at once and
     passed on; wait again until it is really gone. *)
  line "CHILD=$!";
  line "[ -n \"$TERMED\" ] && kill -TERM \"$CHILD\" 2>/dev/null";
  line "set +e";
  line "wait \"$CHILD\"; rc=$?";
  line "while kill -0 \"$CHILD\" 2>/dev/null; do wait \"$CHILD\"; rc=$?; done";
  line "exit $rc";
  Buffer.contents b

(* /etc/corral/job-init.sh: in the image, for a job. The output paths
   are opened here, in the cage, as sbatch would open them. *)
let job_init (p : Policy.t) =
  let b = Buffer.create 2048 in
  let add = Buffer.add_string b in
  add "#!/bin/bash\n";
  add "# /etc/corral/job-init.sh: runs an agent's Slurm job in the cage. Generated by corral.\n";
  add "set -u\n";
  add (Printf.sprintf ". %s/profile.sh\n" etc);
  add "RELAY=\n";
  if fenced p then begin
    add (Printf.sprintf "cat /etc/ssl/certs/ca-bundle.crt %s/proxy-ca.pem > %s\n" etc ca_bundle);
    add
      (Printf.sprintf
         "corral-egress-proxy --relay-from 127.0.0.1:%d --relay-to unix:%s > /dev/null 2>&1 &\nRELAY=$!\n"
         proxy_port sock)
  end;
  add
    {|# sbatch's filename patterns: %j %A %a %x %u %N %n %t %s %%.
expand() {
  local in=$1 out= c
  while [ -n "$in" ]; do
    c=${in:0:1}; in=${in:1}
    if [ "$c" != % ] || [ -z "$in" ]; then out+=$c; continue; fi
    c=${in:0:1}; in=${in:1}
    case $c in
      j) out+=${SLURM_JOB_ID:-0} ;;
      A) out+=${SLURM_ARRAY_JOB_ID:-${SLURM_JOB_ID:-0}} ;;
      a) out+=${SLURM_ARRAY_TASK_ID:-4294967294} ;;
      x) out+=${SLURM_JOB_NAME:-job} ;;
      u) out+=${USER:-$(id -un)} ;;
      N) out+=$(hostname -s 2>/dev/null || hostname) ;;
      n|t) out+=0 ;;
      s) out+=batch ;;
      %) out+=% ;;
      *) out+=%$c ;;
    esac
  done
  printf '%s' "$out"
}
cd "${CORRAL_JOB_CWD:-/work}" 2>/dev/null || { echo "corral: no directory ${CORRAL_JOB_CWD:-}; running in /work" >&2; cd /work; }
if [ -n "${SLURM_ARRAY_JOB_ID:-}" ]; then def=slurm-%A_%a.out; else def=slurm-%j.out; fi
out=$(expand "${CORRAL_JOB_OUT:-$def}")
if [ "${CORRAL_JOB_APPEND:-0}" = 1 ]; then exec >> "$out"; else exec > "$out"; fi || exit 1
if [ -n "${CORRAL_JOB_ERR:-}" ]; then
  err=$(expand "$CORRAL_JOB_ERR")
  if [ "${CORRAL_JOB_APPEND:-0}" = 1 ]; then exec 2>> "$err"; else exec 2> "$err"; fi || exit 1
else
  exec 2>&1
fi
if [ -n "${CORRAL_JOB_IN:-}" ]; then exec < "$(expand "$CORRAL_JOB_IN")" || exit 1; else exec < /dev/null; fi
unset CORRAL_JOB_CWD CORRAL_JOB_OUT CORRAL_JOB_ERR CORRAL_JOB_IN CORRAL_JOB_APPEND
# srun (/etc/corral/bin/srun) runs a step in place only inside such a job.
export CORRAL_IN_JOB=1
# Explicit stdin: a background job in a script gets /dev/null otherwise.
/run/corral/job/script "$@" <&0 &
child=$!
trap 'kill -TERM "$child" 2>/dev/null' TERM INT
wait "$child"; rc=$?
# A signal interrupts the first wait: wait for the script itself.
while kill -0 "$child" 2>/dev/null; do wait "$child"; rc=$?; done
[ -n "$RELAY" ] && kill "$RELAY" 2>/dev/null
exit "$rc"
|};
  Buffer.contents b

(* --cleanenv: without it the caller's whole environment (UV_CACHE_DIR,
   XDG_*_HOME, ... pointing at host paths that are not mounted) leaks into
   the cage; the login shell's profile.sh sets what the cage needs. TERM
   survives --cleanenv; COLORTERM does not, so pass it on. *)
let shell_command ?(env = []) ~instance () =
  let colorterm =
    match Sys.getenv_opt "COLORTERM" with
    | Some v when v <> "" -> [ "--env"; "COLORTERM=" ^ v ]
    | _ -> []
  in
  [ "apptainer"; "exec"; "--cleanenv" ] @ colorterm
  @ List.concat_map (fun (k, v) -> [ "--env"; k ^ "=" ^ v ]) env
  @ [ "--pwd"; "/work"; "instance://" ^ instance; "/bin/bash"; "-l" ]

(* --- the image's manifest (#22) ------------------------------------- *)

let manifest_path = "/etc/corral-image.json"

let image_tools (p : Policy.t) =
  let seen = Hashtbl.create 32 in
  List.filter
    (fun n -> if Hashtbl.mem seen n then false else (Hashtbl.add seen n (); true))
    (p.tools @ List.map (fun (a : Policy.agent) -> a.package) (Policy.agents p))

let image_gaps (p : Policy.t) manifest =
  let names k =
    match manifest with
    | `Assoc kvs -> (
        match List.assoc_opt k kvs with
        | Some (`List l) -> Some (List.filter_map (function `String s -> Some s | _ -> None) l)
        | _ -> None)
    | _ -> None
  in
  match names "tools", names "rPackages" with
  | Some tools, Some rpk ->
      let missing want have = List.filter (fun n -> not (List.mem n have)) want in
      Ok (missing (image_tools p) tools, missing p.r.packages rpk)
  | _ -> Error "not a corral image manifest (no tools / rPackages lists)"
