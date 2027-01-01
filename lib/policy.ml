type rw_or_ro = Rw | Ro

type work = {
  default : rw_or_ro;
  read_only : string list;
  hidden : string list;
}

(* Effective network posture for the session. NOT a contract field —
   like [auth_home], it's launcher-injected (the operator-only [--egress]
   CLI flag), serialized into policy.json, and read by the guest. The
   project's microvm.ncl can never reach [Unrestricted] on its own: it's
   derived from [egress.none] at parse time ([none=true] → [Airgap], else
   [Allowlist]) and only the CLI flag can override to [Unrestricted]. So
   a (partly untrusted) policy can only make itself MORE restrictive.
   - [Allowlist]   : the default fence — in-guest MITM proxy + nftables
                     hostname allowlist.
   - [Unrestricted]: no proxy, open egress, direct NAT (operator-only).
   - [Airgap]      : no proxy, nftables drops all egress (no internet). *)
type egress_mode = Allowlist | Unrestricted | Airgap

type egress = {
  hosts : string list;
  none : bool;
  mode : egress_mode;
}

type auth = Bind | Ephemeral

type resources = {
  vcpu : int;
  mem_mb : int;
}

type console = Console_hvc0 | Console_ttys0

type secret_scope = Agent_env | Proxy_only

type secret = {
  env : string;
  source : string;
  scope : secret_scope;
}

type proxy_auth_rule = {
  host : string;
  header : string;
  value_template : string;
}

type share = {
  source : string;
  mount_point : string;
  read_only : bool;
}

type git_identity = {
  name : string option;
  email : string option;
  allowed_github_orgs : string list;
}

type julia = { env : string }
type r = { packages : string list }

type apptainer_bind = {
  src : string;
  dst : string;
  ro : bool;
  optional : bool;
}

type image_build = {
  b_flake : string option;
  b_attr : string option;
  b_nix_sandbox : string option;
  b_binds : string list;
}

let default_image_build =
  { b_flake = None; b_attr = None; b_nix_sandbox = None; b_binds = [] }

type image_store = {
  s_url : string option;
  s_endpoint : string option;
  s_name : string option;
  s_id : string option;
  s_credentials : string option;
}

let no_image_store =
  { s_url = None; s_endpoint = None; s_name = None; s_id = None; s_credentials = None }

type panes = { enable : bool; max_panes : int; editor : string; editor_env : string list }

type submit = {
  sub_enable : bool;
  sub_max_cpus : int;
  sub_array_throttle : int;
  sub_account : string option;
  sub_partitions : string list;
  sub_max_time : string;
  sub_max_jobs : int;
  sub_max_array_tasks : int;
  sub_max_submits_per_hour : int;
  sub_max_mem : string;
  sub_max_mem_per_job : string;
  sub_default_mem : string;
  sub_max_cpu_hours : float;
  sub_cpu_hours_window : string;
  sub_ask_cpus : int;
  sub_ask_tasks : int;
  sub_ask_cpu_hours : float;
  sub_ask_mem : string;
}

let no_submit =
  { sub_enable = false; sub_max_cpus = 10; sub_array_throttle = 2; sub_account = None;
    sub_partitions = []; sub_max_time = "24:00:00"; sub_max_jobs = 20; sub_max_array_tasks = 1000;
    sub_max_submits_per_hour = 30; sub_max_mem = ""; sub_max_mem_per_job = ""; sub_default_mem = "";
    sub_max_cpu_hours = 0.; sub_cpu_hours_window = "24:00:00"; sub_ask_cpus = 0; sub_ask_tasks = 0;
    sub_ask_cpu_hours = 0.; sub_ask_mem = "" }

let no_panes = { enable = false; max_panes = 8; editor = ""; editor_env = [] }

type apptainer = {
  image : string option;
  account : string option;
  partition : string option;
  time : string option;
  gpu : string option;
  exclude : string list;
  exclude_launch_node : bool;
  job_name : string option;
  binds : apptainer_bind list;
  site_env : (string * string) list;
  build : image_build;
  store : image_store;
  panes : panes;
  submit : submit;
}

let no_apptainer =
  { image = None; account = None; partition = None; time = None; gpu = None;
    exclude = []; exclude_launch_node = true; job_name = None; binds = []; site_env = [];
    build = default_image_build; store = no_image_store; panes = no_panes;
    submit = no_submit }

type docker_runtime = Runtime_auto | Runtime_docker | Runtime_podman
type docker_user = User_auto | User_host | User_root

type docker = {
  d_image : string option;
  d_archive : string option;
  d_runtime : docker_runtime;
  d_runtime_args : string list;
  d_user : docker_user;
  d_binds : apptainer_bind list;
  d_env : (string * string) list;
}

let no_docker =
  { d_image = None; d_archive = None; d_runtime = Runtime_auto; d_runtime_args = [];
    d_user = User_auto; d_binds = []; d_env = [] }

type guest = {
  hostname : string option;
  username : string option;
}

(* Terminal multiplexer on the guest console. [Multiplex_auto] resolves
   to tmux only when the session declares more than one agent, so
   single-agent VMs keep a plain login shell. *)
type multiplex = Multiplex_auto | Multiplex_tmux | Multiplex_none

type session = {
  multiplex : multiplex;
  ssh : bool;
      (* sshd in the guest on the slot address, for `corral attach`. *)
  headless : bool;
      (* Launcher-injected, not a contract field: set when the VM is
         booted detached. The guest then skips the console login session
         entirely — agetty on a non-tty would restart-loop, and its
         ExecStopPost=poweroff would kill the VM with the first shell
         that exits. *)
}

(* Neutral agent profile. The contract carries a [preset] ('claude |
   'codex | 'antigravity) that expands — in Nickel — into the concrete defaults below;
   the launcher reads them as plain data. The base guest is wired off
   these fields so it carries no literal agent name. *)
(* How the guest builds ~/<config_dir>. [Symlinks] is claude's model (a
   dir of links into the RO config bind, with an enumerated writable
   subset); [Writable] is codex's (the dir IS the agent's RW state, with
   [seed_files] copied in from the RO bind at boot). *)
type config_mode = Symlinks | Writable

type agent = {
  preset : string;
  name : string;             (* identity: <name>-run, state namespace, tmux window *)
  package : string;          (* nixpkgs attr added to the guest closure *)
  command : string;          (* binary the wrapper execs (on PATH via tools) *)
  flags : string list;       (* was claudeFlags *)
  instructions_file : string;(* rendered-instructions filename, e.g. CLAUDE.md *)
  instructions : string option; (* was claudeInstructions *)
  config_dir : string;       (* path relative to $HOME, e.g. .claude, .config/codex *)
  config_guest : string;     (* RO bind mountpoint in the guest, e.g. /var/lib/claude *)
  config_env : string;       (* env var pointing the agent at it ("" = none) *)
  config_mode : config_mode; (* how ~/<config_dir> is built in the guest *)
  seed_files : string list;  (* Writable only: files copied from the RO bind at boot *)
  task_dir : string;         (* RW task-tracker nest under config_guest ("" = none) *)
  state_dirs : string list;  (* writable subdirs redirected to the state bind *)
  state_files : string list; (* writable files inside config_dir *)
  home_state_files : string list; (* siblings of config_dir in $HOME *)
  sync_files : string list;
      (* Symlinks only: files the agent replaces atomically — copied in
         from the state namespace at boot, copied back on change *)
  skills_host : string list;
      (* Container backends, auth = Bind: more host skill dirs (relative
         to $HOME; absolute once [Apptainer.with_host_configs] resolved
         them, keeping only those that exist). *)
  config_host : string option;
      (* Host config dir ($HOME/<config_dir>), resolved by the launcher
         from $HOME when auth = Bind (None otherwise). Not a contract
         field — injected at boot time so the guest's config bind isn't
         hardcoded to one user's home. Formerly [auth_home]. *)
}

type on_failure = On_failure_warn | On_failure_block

type startup_command = {
  command : string;
  on_failure : on_failure;
}

type startup = {
  commands : startup_command list;
  tools : string list;
      (* Empty list is the documented sentinel for "inherit
         policy.tools" — the substitution happens at the
         guest-side _guest.nix. Non-empty list =
         exactly those nixpkgs attrs in the startup-hooks PATH. *)
  log_file : string option;
}

type t = {
  project : string;
  work : work;
  inputs : string list;
  egress : egress;
  auth : auth;
  agent : agent;
  extra_agents : agent list;
  session : session;
  tools : string list;
  resources : resources;
  console : console;
  secrets : secret list;
  env : (string * string) list;
  proxy_auth : proxy_auth_rule list;
  shares : share list;
  state_dir : string option;
  git : git_identity;
  julia : julia;
  r : r;
  login_message : string option;
  startup : startup;
  guest : guest;
  apptainer : apptainer;
  docker : docker;
}

(* Parser. Internal exception → top-level result; gives us cheap
   propagation through nested calls without sprinkling Result.bind. *)

exception Parse_error of string

let fail fmt = Printf.ksprintf (fun s -> raise (Parse_error s)) fmt

let must_string = function
  | `String s -> s
  | j -> fail "expected string, got %s" (Yojson.Safe.to_string j)

let must_int = function
  | `Int n -> n
  | j -> fail "expected int, got %s" (Yojson.Safe.to_string j)

let must_bool = function
  | `Bool b -> b
  | j -> fail "expected bool, got %s" (Yojson.Safe.to_string j)

let must_list = function
  | `List xs -> xs
  | j -> fail "expected list, got %s" (Yojson.Safe.to_string j)

let must_assoc = function
  | `Assoc kvs -> kvs
  | j -> fail "expected object, got %s" (Yojson.Safe.to_string j)

let field name j =
  match List.assoc_opt name (must_assoc j) with
  | Some v -> v
  | None -> fail "missing field: %s" name

let field_opt name j = List.assoc_opt name (must_assoc j)

let string_list j = List.map must_string (must_list j)

(* Agent name: becomes a command name (<name>-run), a path segment (the
   state namespace) and a tmux window name, so keep it to a bare word.
   Rejects empty, and anything outside [A-Za-z0-9_-]. *)
let valid_agent_name s =
  let len = String.length s in
  len > 0
  && (let rec ok i =
        if i >= len then true
        else
          let c = s.[i] in
          ((c >= 'a' && c <= 'z')
          || (c >= 'A' && c <= 'Z')
          || (c >= '0' && c <= '9')
          || c = '_' || c = '-')
          && ok (i + 1)
      in
      ok 0)

(* POSIX env-var name: leading letter or underscore (uppercase by
   convention; we enforce uppercase since policy.env is for shell
   exports and lowercase names trip a lot of tooling that
   greps for [A-Z_]+=), then [A-Z0-9_]*. Rejects empty too. *)
let valid_env_name s =
  let len = String.length s in
  if len = 0 then false
  else
    let head_ok =
      let c = s.[0] in
      (c >= 'A' && c <= 'Z') || c = '_'
    in
    let rec tail_ok i =
      if i >= len then true
      else
        let c = s.[i] in
        let ok =
          (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c = '_'
        in
        ok && tail_ok (i + 1)
    in
    head_ok && tail_ok 1

(* Prefix the field path onto inner errors so the user sees
   "work.readOnly[2]: expected string" instead of just "expected string". *)
let in_field name f j =
  try f (field name j)
  with Parse_error msg -> raise (Parse_error (name ^ "." ^ msg))

(* Optional field with a default. Treats both an absent key and an
   explicit [`Null] as "use the default" — the latter is what Nickel
   exports for fields whose contract says [| ... | _ : Dyn]. Same
   error-prefix wrapping as [in_field] so nested failures are
   attributed correctly. *)
let in_field_or name default f j =
  match field_opt name j with
  | None | Some `Null -> default
  | Some v ->
      (try f v
       with Parse_error msg -> raise (Parse_error (name ^ "." ^ msg)))

let opt_str = function "" -> None | s -> Some s

let parse_rw_or_ro j =
  match must_string j with
  | "rw" -> Rw
  | "ro" -> Ro
  | s -> fail {|expected "rw" or "ro", got %S|} s

let parse_work j =
  {
    default = in_field "default" parse_rw_or_ro j;
    read_only = in_field "readOnly" string_list j;
    hidden = in_field "hidden" string_list j;
  }

let egress_mode_of_string = function
  (* Both spellings parse. `fenced`/`unfenced`/`airgap` is the vocabulary
     the tool speaks everywhere else — the guest banner, the statusline,
     `corral ls` — while `allowlist`/`noblock`/`block` are what it
     used to accept. Keeping the old ones costs three lines and means no
     policy.json, script or muscle-memory breaks. *)
  | "fenced" | "allowlist" -> Allowlist
  | "unfenced" | "noblock" -> Unrestricted
  | "airgap" | "block" -> Airgap
  | s ->
      fail
        {|expected "fenced", "unfenced" or "airgap" (or the former allowlist/noblock/block), got %S|}
        s

let parse_egress j =
  let none = in_field "none" must_bool j in
  (* [mode] is launcher-injected, not a contract field — Nickel-exported
     policy JSON has no [mode] key, so default it from [none]
     ([none=true] → airgap, else allowlist). Read it back when present so
     [of_json (to_json p)] round-trips (tests rely on it). *)
  let mode =
    in_field_or "mode" (if none then Airgap else Allowlist)
      (fun j -> egress_mode_of_string (must_string j)) j
  in
  { hosts = in_field "hosts" string_list j; none; mode }

let parse_auth j =
  match must_string j with
  | "bind" -> Bind
  | "ephemeral" -> Ephemeral
  | s -> fail {|expected "bind" or "ephemeral", got %S|} s

let parse_resources j =
  { vcpu = in_field "vcpu" must_int j; mem_mb = in_field "memMb" must_int j }

let parse_console j =
  match must_string j with
  | "hvc0" -> Console_hvc0
  | "ttyS0" -> Console_ttys0
  | s -> fail {|expected "hvc0" or "ttyS0", got %S|} s

let parse_secret_scope j =
  match must_string j with
  | "agent" -> Agent_env
  | "proxy" -> Proxy_only
  | s -> fail {|expected "agent" or "proxy", got %S|} s

(* [scope] is optional on input for forward-compat with microvm.ncl files
   that predate the field. Default is [Agent_env] (the legacy behaviour);
   a future contract change will eventually flip this to required. *)
let parse_secret j =
  {
    env = in_field "env" must_string j;
    source = in_field "source" must_string j;
    scope = in_field_or "scope" Agent_env parse_secret_scope j;
  }

let parse_proxy_auth_rule j =
  {
    host = in_field "host" must_string j;
    header = in_field "header" must_string j;
    value_template = in_field "valueTemplate" must_string j;
  }

let parse_share j =
  {
    source = in_field "source" must_string j;
    mount_point = in_field "mountPoint" must_string j;
    read_only = in_field_or "readOnly" false must_bool j;
  }

let parse_git j =
  {
    name = opt_str (in_field "name" must_string j);
    email = opt_str (in_field "email" must_string j);
    allowed_github_orgs = in_field "allowedGithubOrgs" string_list j;
  }

let parse_julia j = { env = in_field "env" must_string j }
let parse_r j = { packages = in_field "packages" string_list j }

(* env-style object: NAME -> string, names checked like [env]. *)
let parse_env_object what j =
  match j with
  | `Null -> []
  | `Assoc kvs ->
      List.map
        (fun (k, v) ->
          if not (valid_env_name k) then
            fail "%s: invalid env-var name %S (must match [A-Z_][A-Z0-9_]*)" what k;
          (try (k, must_string v)
           with Parse_error msg -> fail "%s.%s: %s" what k msg))
        kvs
  | j' -> fail "%s: expected object, got %s" what (Yojson.Safe.to_string j')

let parse_apptainer_bind ?(section = "apptainer") j =
  let abs what x =
    if String.length x = 0 || x.[0] <> '/' then
      fail "%s.binds: %s must be an absolute path, got %S" section what x
  in
  let src = in_field "source" must_string j in
  abs "source" src;
  let dst =
    match opt_str (in_field_or "target" "" must_string j) with
    | Some d -> abs "target" d; d
    | None -> src
  in
  { src; dst; ro = in_field_or "readOnly" false must_bool j;
    optional = in_field_or "optional" false must_bool j }

let parse_image_build j =
  let str k = opt_str (in_field_or k "" must_string j) in
  let abs what x =
    if String.length x = 0 || x.[0] <> '/' then
      fail "apptainer.build.%s: must be an absolute path, got %S" what x
  in
  let nix_sandbox = str "nixSandbox" in
  Option.iter (abs "nixSandbox") nix_sandbox;
  let binds = List.filter (( <> ) "") (in_field_or "binds" [] string_list j) in
  List.iter (abs "binds") binds;
  {
    b_flake = str "flake";
    b_attr = str "attr";
    b_nix_sandbox = nix_sandbox;
    b_binds = binds;
  }

let parse_image_store j =
  let str k = opt_str (in_field_or k "" must_string j) in
  let url = str "url" in
  Option.iter
    (fun u ->
      if not (String.length u > 5 && String.sub u 0 5 = "s3://") then
        fail "apptainer.store.url: expected s3://bucket/prefix, got %S" u)
    url;
  let creds = str "credentialsFile" in
  Option.iter
    (fun f ->
      if f.[0] <> '/' then fail "apptainer.store.credentialsFile: must be an absolute path, got %S" f)
    creds;
  let name = str "name" in
  Option.iter
    (fun n ->
      if String.contains n '/' then fail "apptainer.store.name: no slashes, got %S" n)
    name;
  { s_url = url; s_endpoint = str "endpoint"; s_name = name; s_id = str "id"; s_credentials = creds }

let parse_panes j =
  { enable = in_field_or "enable" false must_bool j;
    max_panes = in_field_or "maxPanes" 8 (function `Int n -> n | `Float f -> int_of_float f | _ -> fail "apptainer.panes.maxPanes: a number") j;
    editor = in_field_or "editor" "" must_string j;
    editor_env = in_field_or "editorEnv" [] string_list j }

let parse_submit j =
  let nonneg k d =
    in_field_or k d (function
      | `Int n when n >= 0 -> n
      | `Float f when f >= 0. -> int_of_float f
      | _ -> fail "apptainer.slurm.submit.%s: 0 or more" k)
  in
  let nonneg_f k d =
    in_field_or k d (function
      | `Int n when n >= 0 -> float n
      | `Float f when f >= 0. -> f
      | _ -> fail "apptainer.slurm.submit.%s: 0 or more" k)
  in
  let num k d =
    in_field_or k d
      (function
        | `Int n when n > 0 -> n
        | `Float f when f >= 1. -> int_of_float f
        | _ -> fail "apptainer.slurm.submit.%s: a positive number" k)
      j
  in
  { sub_enable = in_field_or "enable" false must_bool j;
    sub_max_cpus = num "maxCpus" 10;
    sub_array_throttle = num "arrayThrottle" 2;
    sub_account = opt_str (in_field_or "account" "" must_string j);
    sub_partitions = List.filter (( <> ) "") (in_field_or "partitions" [] string_list j);
    sub_max_time = in_field_or "maxTime" "24:00:00" must_string j;
    sub_max_jobs = nonneg "maxJobs" 20 j;
    sub_max_array_tasks = nonneg "maxArrayTasks" 1000 j;
    sub_max_submits_per_hour = nonneg "maxSubmitsPerHour" 30 j;
    sub_max_mem = in_field_or "maxMem" "" must_string j;
    sub_max_mem_per_job = in_field_or "maxMemPerJob" "" must_string j;
    sub_default_mem = in_field_or "defaultMem" "" must_string j;
    sub_max_cpu_hours = nonneg_f "maxCpuHours" 0. j;
    sub_cpu_hours_window = in_field_or "cpuHoursWindow" "24:00:00" must_string j;
    sub_ask_cpus = in_field_or "askAbove" 0 (nonneg "cpus" 0) j;
    sub_ask_tasks = in_field_or "askAbove" 0 (nonneg "tasks" 0) j;
    sub_ask_cpu_hours = in_field_or "askAbove" 0. (nonneg_f "cpuHours" 0.) j;
    sub_ask_mem = in_field_or "askAbove" "" (in_field_or "mem" "" must_string) j }

let parse_apptainer j =
  let slurm k = in_field_or "slurm" None (fun s -> opt_str (in_field_or k "" must_string s)) j in
  {
    image = opt_str (in_field_or "image" "" must_string j);
    account = slurm "account";
    partition = slurm "partition";
    time = slurm "time";
    gpu = slurm "gpu";
    exclude =
      in_field_or "slurm" [] (fun s -> List.filter (( <> ) "") (in_field_or "exclude" [] string_list s)) j;
    exclude_launch_node =
      in_field_or "slurm" true (fun s -> in_field_or "excludeLaunchNode" true must_bool s) j;
    job_name = slurm "jobName";
    binds = in_field_or "binds" [] (fun j' -> List.map parse_apptainer_bind (must_list j')) j;
    site_env = in_field_or "env" [] (parse_env_object "apptainer.env") j;
    build = in_field_or "build" default_image_build parse_image_build j;
    store = in_field_or "store" no_image_store parse_image_store j;
    panes = in_field_or "panes" no_panes parse_panes j;
    submit = in_field_or "slurm" no_submit (fun s -> in_field_or "submit" no_submit parse_submit s) j;
  }

let parse_docker j =
  let enum what ok j' =
    let v = match j' with `String s -> s | _ -> fail "docker.%s: expected a string" what in
    match List.assoc_opt (if String.length v > 0 && v.[0] = '\'' then String.sub v 1 (String.length v - 1) else v) ok with
    | Some x -> x
    | None -> fail "docker.%s: unknown value %S" what v
  in
  {
    d_image = opt_str (in_field_or "image" "" must_string j);
    d_archive = opt_str (in_field_or "archive" "" must_string j);
    d_runtime =
      in_field_or "runtime" Runtime_auto
        (enum "runtime" [ "auto", Runtime_auto; "docker", Runtime_docker; "podman", Runtime_podman ]) j;
    d_runtime_args = in_field_or "runtimeArgs" [] string_list j;
    d_user = in_field_or "user" User_auto (enum "user" [ "auto", User_auto; "host", User_host; "root", User_root ]) j;
    d_binds =
      in_field_or "binds" [] (fun j' -> List.map (parse_apptainer_bind ~section:"docker") (must_list j')) j;
    d_env = in_field_or "env" [] (parse_env_object "docker.env") j;
  }

let parse_guest j =
  {
    hostname = opt_str (in_field "hostname" must_string j);
    username = opt_str (in_field "username" must_string j);
  }

let parse_config_mode j =
  match must_string j with
  | "symlinks" -> Symlinks
  | "writable" -> Writable
  | s -> fail {|expected "symlinks" or "writable", got %S|} s

(* Preset-derived fallbacks for the fields added after PR-A. Fixtures and
   hand-built JSON that predate them still parse: an older policy.json is
   a claude-shaped single agent. *)
let default_name_of_preset = function
  | "codex" -> "codex"
  | "antigravity" -> "agy"
  | _ -> "claude"
let default_package_of_preset = function
  | "codex" -> "codex"
  | "antigravity" -> "antigravity-cli"
  | _ -> "claude-code"
let default_config_env_of_preset = function "codex" -> "CODEX_HOME" | _ -> ""
let default_config_mode_of_preset = function "codex" | "antigravity" -> Writable | _ -> Symlinks

let parse_agent j =
  let preset = in_field "preset" must_string j in
  {
    preset;
    name = in_field_or "name" (default_name_of_preset preset) must_string j;
    package =
      in_field_or "package" (default_package_of_preset preset) must_string j;
    command = in_field "command" must_string j;
    flags = in_field "flags" string_list j;
    instructions_file = in_field "instructionsFile" must_string j;
    instructions = opt_str (in_field "instructions" must_string j);
    config_dir = in_field "configDir" must_string j;
    config_guest = in_field "configGuest" must_string j;
    config_env =
      in_field_or "configEnv" (default_config_env_of_preset preset) must_string j;
    config_mode =
      in_field_or "configMode"
        (default_config_mode_of_preset preset)
        parse_config_mode j;
    seed_files = in_field_or "seedFiles" [] string_list j;
    task_dir = in_field "taskDir" must_string j;
    state_dirs = in_field "stateDirs" string_list j;
    state_files = in_field "stateFiles" string_list j;
    home_state_files = in_field "homeStateFiles" string_list j;
    sync_files = in_field_or "syncFiles" [] string_list j;
    skills_host =
      in_field_or "skillsHost" (if preset = "codex" then [ ".codex/skills" ] else []) string_list j;
    (* configHost is launcher-injected, absent from the contract — default
       None so parsing a plain microvm.ncl export still succeeds. *)
    config_host =
      in_field_or "configHost" None (fun v -> opt_str (must_string v)) j;
  }

let parse_multiplex j =
  match must_string j with
  | "auto" -> Multiplex_auto
  | "tmux" -> Multiplex_tmux
  | "none" -> Multiplex_none
  | s -> fail {|expected "auto", "tmux" or "none", got %S|} s

let parse_session j =
  {
    (* Must match contract.ncl's default ('none) and _guest.nix's
       fallback. Three copies of one default is already a smell; three
       copies that DISAGREE meant any path not going through Nickel (a
       hand-written policy.json, an older launcher) silently got tmux. *)
    multiplex = in_field_or "multiplex" Multiplex_none parse_multiplex j;
    (* Forward-compat defaults: a policy.json written before these fields
       existed is a non-ssh, attached session. *)
    ssh = in_field_or "ssh" false must_bool j;
    headless = in_field_or "headless" false must_bool j;
  }

let parse_on_failure j =
  match must_string j with
  | "warn" -> On_failure_warn
  | "block" -> On_failure_block
  | s -> fail {|expected "warn" or "block", got %S|} s

let parse_startup_command j =
  {
    command = in_field "command" must_string j;
    on_failure = in_field_or "onFailure" On_failure_warn parse_on_failure j;
  }

let parse_startup j =
  let commands =
    in_field_or "commands" [] (fun j' -> List.map parse_startup_command (must_list j')) j
  in
  (* tools: forward-compat default for pre-field fixtures. Empty list
     is the documented sentinel for "inherit policy.tools" — the
     guest does the substitution. *)
  let tools = in_field_or "tools" [] string_list j in
  let log_file = in_field_or "logFile" None (fun v -> opt_str (must_string v)) j in
  { commands; tools; log_file }

(* Names must be unique across agent + extraAgents: they name the run
   wrapper, the state namespace and the tmux window, so a duplicate would
   silently give two agents one wrapper and one pile of state. *)
let check_agent_names (agents : agent list) =
  List.iter
    (fun a ->
      if not (valid_agent_name a.name) then
        fail "agent name %S is not a bare word (allowed: [A-Za-z0-9_-])" a.name)
    agents;
  let rec dup seen = function
    | [] -> ()
    | (a : agent) :: rest ->
        if List.mem a.name seen then
          fail "duplicate agent name %S (agent + extraAgents must be unique)"
            a.name
        else dup (a.name :: seen) rest
  in
  dup [] agents

let parse_policy j =
  let proxy_auth =
    in_field_or "proxyAuth" []
      (fun j' -> List.map parse_proxy_auth_rule (must_list j')) j
  in
  let secrets =
    in_field "secrets" (fun j' -> List.map parse_secret (must_list j')) j
  in
  (* env: literal NAME=value pairs. Validates names against POSIX
     env-var rules at parse time so a bad entry cannot slip into
     Stage.env_vars where the failure would be opaque. Empty-default
     + field_opt for forward-compat with pre-field fixtures. *)
  let env =
    match field_opt "env" j with
    | None | Some `Null -> []
    | Some (`Assoc kvs) ->
        List.iter
          (fun (k, _) ->
            if not (valid_env_name k) then
              raise (Parse_error
                (Printf.sprintf
                   "env: invalid env-var name %S (must match \
                    [A-Z_][A-Z0-9_]*)" k)))
          kvs;
        List.map
          (fun (k, v) ->
            try (k, must_string v)
            with Parse_error msg ->
              raise (Parse_error ("env." ^ k ^ ": " ^ msg)))
          kvs
    | Some j' ->
        raise (Parse_error
          (Printf.sprintf "env: expected object, got %s"
             (Yojson.Safe.to_string j')))
  in
  (* shares is optional in the parser: older fixtures pre-date the
     field. Same forward-compat pattern as proxyAuth. *)
  let shares =
    in_field_or "shares" [] (fun j' -> List.map parse_share (must_list j')) j
  in
  (* Agents are bound (and checked) before the record so a duplicate or
     malformed name fails at parse time, where the error names the field
     — not later, inside the guest, as two agents sharing one wrapper. *)
  let agent = in_field "agent" parse_agent j in
  (* extraAgents / session: forward-compat defaults. Every policy that
     predates the multi-agent contract is a single-agent, unmultiplexed
     session. *)
  let extra_agents =
    in_field_or "extraAgents" [] (fun j' -> List.map parse_agent (must_list j')) j
  in
  check_agent_names (agent :: extra_agents);
  {
    project = in_field "project" must_string j;
    work = in_field "work" parse_work j;
    inputs = in_field "inputs" string_list j;
    egress = in_field "egress" parse_egress j;
    auth = in_field "auth" parse_auth j;
    agent;
    extra_agents;
    (* A policy.json with no session block predates these fields, so it
       is an attached, non-ssh session — NOT the contract's defaults.
       Real policies always arrive through the contract, which fills
       session.ssh in itself. Defaulting to ssh = true here would make
       every legacy fixture try to mint keys. *)
    session =
      in_field_or "session"
        { multiplex = Multiplex_none; ssh = false; headless = false }
        parse_session j;
    tools = in_field "tools" string_list j;
    resources = in_field "resources" parse_resources j;
    (* console: forward-compat default. Older fixtures predate the
       field; current Nickel contract always writes it (default
       'hvc0 → "hvc0"). *)
    console = in_field_or "console" Console_hvc0 parse_console j;
    secrets;
    env;
    proxy_auth;
    shares;
    state_dir = opt_str (in_field "stateDir" must_string j);
    git = in_field "git" parse_git j;
    julia = in_field "julia" parse_julia j;
    r = in_field "r" parse_r j;
    (* loginMessage is parsed optionally — older fixtures predate the
       field. The serializer always writes it (default "") so the
       guest's _guest.nix never sees a missing key. *)
    login_message =
      in_field_or "loginMessage" None (fun v -> opt_str (must_string v)) j;
    startup =
      in_field_or "startup"
        { commands = []; tools = []; log_file = None } parse_startup j;
    guest =
      in_field_or "guest"
        { hostname = None; username = None } parse_guest j;
    (* Only the apptainer backend reads it; a microVM policy has none. *)
    apptainer = in_field_or "apptainer" no_apptainer parse_apptainer j;
    (* Only the docker backend reads it. *)
    docker = in_field_or "docker" no_docker parse_docker j;
  }

(* Every agent in the session, default first. The order is load-bearing:
   the default agent leads the MOTD, owns the `agent-run` alias, and is
   the first tmux window. *)
let agents (t : t) : agent list = t.agent :: t.extra_agents

let of_json j =
  try Ok (parse_policy j) with Parse_error msg -> Error msg

(* Serializer. Mirrors the on-disk JSON shape the launcher's bash version
   writes via `jq -n`; the guest's _guest.nix reads specific fields and
   ignores any extras. Empty optionals become "" to match the contract's
   defaults (so a roundtrip through the parser is structural-equality
   preserving). *)

let json_of_rw_or_ro = function Rw -> `String "rw" | Ro -> `String "ro"
let json_of_auth = function Bind -> `String "bind" | Ephemeral -> `String "ephemeral"

let json_of_secret_scope = function
  | Agent_env -> `String "agent"
  | Proxy_only -> `String "proxy"

let json_of_string_list xs = `List (List.map (fun s -> `String s) xs)
let json_of_opt_str = function Some s -> `String s | None -> `String ""

let json_of_work w =
  `Assoc
    [
      "default", json_of_rw_or_ro w.default;
      "readOnly", json_of_string_list w.read_only;
      "hidden", json_of_string_list w.hidden;
    ]

let string_of_egress_mode = function
  | Allowlist -> "fenced"
  | Unrestricted -> "unfenced"
  | Airgap -> "airgap"

let json_of_egress e =
  `Assoc
    [
      "hosts", json_of_string_list e.hosts;
      "none", `Bool e.none;
      "mode", `String (string_of_egress_mode e.mode);
    ]

let json_of_resources r =
  `Assoc [ "vcpu", `Int r.vcpu; "memMb", `Int r.mem_mb ]

let json_of_console = function
  | Console_hvc0 -> `String "hvc0"
  | Console_ttys0 -> `String "ttyS0"

let json_of_secret (s : secret) =
  `Assoc
    [
      "env", `String s.env;
      "source", `String s.source;
      "scope", json_of_secret_scope s.scope;
    ]

let json_of_proxy_auth_rule r =
  `Assoc
    [
      "host", `String r.host;
      "header", `String r.header;
      "valueTemplate", `String r.value_template;
    ]

let json_of_share (s : share) =
  `Assoc
    [
      "source", `String s.source;
      "mountPoint", `String s.mount_point;
      "readOnly", `Bool s.read_only;
    ]

(* Annotated: [agent] also has a [name] field, so field-based inference
   would otherwise resolve [g.name] to the wrong record. *)
let json_of_git (g : git_identity) =
  `Assoc
    [
      "name", json_of_opt_str g.name;
      "email", json_of_opt_str g.email;
      "allowedGithubOrgs", json_of_string_list g.allowed_github_orgs;
    ]

let json_of_julia (j : julia) = `Assoc [ "env", `String j.env ]
let json_of_r (r : r) = `Assoc [ "packages", json_of_string_list r.packages ]

let json_of_apptainer (a : apptainer) =
  let s = json_of_opt_str in
  `Assoc
    [
      "image", s a.image;
      "slurm",
      `Assoc
        [ "account", s a.account; "partition", s a.partition; "time", s a.time;
          "gpu", s a.gpu; "exclude", json_of_string_list a.exclude;
          "excludeLaunchNode", `Bool a.exclude_launch_node; "jobName", s a.job_name;
          "submit",
          (let u = a.submit in
           `Assoc
             [ "enable", `Bool u.sub_enable; "maxCpus", `Int u.sub_max_cpus;
               "arrayThrottle", `Int u.sub_array_throttle; "account", s u.sub_account;
               "partitions", json_of_string_list u.sub_partitions; "maxTime", `String u.sub_max_time;
               "maxJobs", `Int u.sub_max_jobs; "maxArrayTasks", `Int u.sub_max_array_tasks;
               "maxSubmitsPerHour", `Int u.sub_max_submits_per_hour; "maxMem", `String u.sub_max_mem;
               "maxMemPerJob", `String u.sub_max_mem_per_job; "defaultMem", `String u.sub_default_mem;
               "maxCpuHours", `Float u.sub_max_cpu_hours; "cpuHoursWindow", `String u.sub_cpu_hours_window;
               "askAbove",
               `Assoc
                 [ "cpus", `Int u.sub_ask_cpus; "tasks", `Int u.sub_ask_tasks;
                   "cpuHours", `Float u.sub_ask_cpu_hours; "mem", `String u.sub_ask_mem ] ]) ];
      "binds",
      `List
        (List.map
           (fun (b : apptainer_bind) ->
             `Assoc
               [ "source", `String b.src; "target", `String b.dst;
                 "readOnly", `Bool b.ro; "optional", `Bool b.optional ])
           a.binds);
      "env", `Assoc (List.map (fun (k, v) -> (k, `String v)) a.site_env);
      "panes",
      `Assoc
        [ "enable", `Bool a.panes.enable; "maxPanes", `Int a.panes.max_panes; "editor", `String a.panes.editor;
          "editorEnv", `List (List.map (fun v -> `String v) a.panes.editor_env) ];
      "build",
      (let b = a.build in
       `Assoc
         [ "flake", s b.b_flake; "attr", s b.b_attr; "nixSandbox", s b.b_nix_sandbox;
           "binds", json_of_string_list b.b_binds ]);
      "store",
      (let t = a.store in
       `Assoc
         [ "url", s t.s_url; "endpoint", s t.s_endpoint; "name", s t.s_name;
           "id", s t.s_id; "credentialsFile", s t.s_credentials ]);
    ]

let json_of_docker (d : docker) =
  let s = json_of_opt_str in
  `Assoc
    [
      "image", s d.d_image;
      "archive", s d.d_archive;
      "runtime",
      `String (match d.d_runtime with Runtime_auto -> "auto" | Runtime_docker -> "docker" | Runtime_podman -> "podman");
      "runtimeArgs", json_of_string_list d.d_runtime_args;
      "user", `String (match d.d_user with User_auto -> "auto" | User_host -> "host" | User_root -> "root");
      "binds",
      `List
        (List.map
           (fun (b : apptainer_bind) ->
             `Assoc
               [ "source", `String b.src; "target", `String b.dst;
                 "readOnly", `Bool b.ro; "optional", `Bool b.optional ])
           d.d_binds);
      "env", `Assoc (List.map (fun (k, v) -> (k, `String v)) d.d_env);
    ]

let json_of_on_failure = function
  | On_failure_warn -> `String "warn"
  | On_failure_block -> `String "block"

let json_of_startup_command (c : startup_command) =
  `Assoc
    [
      "command", `String c.command;
      "onFailure", json_of_on_failure c.on_failure;
    ]

let json_of_startup (s : startup) =
  `Assoc
    [
      "commands", `List (List.map json_of_startup_command s.commands);
      "tools", json_of_string_list s.tools;
      "logFile", json_of_opt_str s.log_file;
    ]

let json_of_guest (g : guest) =
  `Assoc
    [
      "hostname", json_of_opt_str g.hostname;
      "username", json_of_opt_str g.username;
    ]

let json_of_config_mode = function
  | Symlinks -> `String "symlinks"
  | Writable -> `String "writable"

let json_of_multiplex = function
  | Multiplex_auto -> `String "auto"
  | Multiplex_tmux -> `String "tmux"
  | Multiplex_none -> `String "none"

let json_of_session (s : session) =
  `Assoc
    [
      "multiplex", json_of_multiplex s.multiplex;
      "ssh", `Bool s.ssh;
      "headless", `Bool s.headless;
    ]

let json_of_agent (a : agent) =
  `Assoc
    [
      "preset", `String a.preset;
      "name", `String a.name;
      "package", `String a.package;
      "command", `String a.command;
      "flags", json_of_string_list a.flags;
      "instructionsFile", `String a.instructions_file;
      "instructions", json_of_opt_str a.instructions;
      "configDir", `String a.config_dir;
      "configGuest", `String a.config_guest;
      "configEnv", `String a.config_env;
      "configMode", json_of_config_mode a.config_mode;
      "seedFiles", json_of_string_list a.seed_files;
      "taskDir", `String a.task_dir;
      "stateDirs", json_of_string_list a.state_dirs;
      "stateFiles", json_of_string_list a.state_files;
      "homeStateFiles", json_of_string_list a.home_state_files;
      "syncFiles", json_of_string_list a.sync_files;
      "skillsHost", json_of_string_list a.skills_host;
      "configHost", json_of_opt_str a.config_host;
    ]

let to_json t =
  `Assoc
    ([
      "project", `String t.project;
      "work", json_of_work t.work;
      "inputs", json_of_string_list t.inputs;
      "egress", json_of_egress t.egress;
      "auth", json_of_auth t.auth;
      "agent", json_of_agent t.agent;
      "extraAgents", `List (List.map json_of_agent t.extra_agents);
      "session", json_of_session t.session;
      "tools", json_of_string_list t.tools;
      "resources", json_of_resources t.resources;
      "console", json_of_console t.console;
      "secrets", `List (List.map json_of_secret t.secrets);
      ("env",
       `Assoc (List.map (fun (k, v) -> (k, `String v)) t.env));
      "proxyAuth", `List (List.map json_of_proxy_auth_rule t.proxy_auth);
      "shares", `List (List.map json_of_share t.shares);
      "stateDir", json_of_opt_str t.state_dir;
      "git", json_of_git t.git;
      "julia", json_of_julia t.julia;
      "r", json_of_r t.r;
      "loginMessage", json_of_opt_str t.login_message;
      "startup", json_of_startup t.startup;
      "guest", json_of_guest t.guest;
    ]
    (* Left out when empty, so a microVM policy's JSON is unchanged. *)
    @ (if t.apptainer = no_apptainer then [] else [ "apptainer", json_of_apptainer t.apptainer ])
    @ (if t.docker = no_docker then [] else [ "docker", json_of_docker t.docker ]))
