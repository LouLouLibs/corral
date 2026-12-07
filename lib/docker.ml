(* Docker / Podman backend (#24). Pure rendering; see docker.mli.

   The cage is the Apptainer backend's, run by a different runtime: the
   same staged etc/ (profile, gitconfig, init.sh, instructions, proxy CA),
   the same binds, the same fence. The allowlisting proxy is a second
   container with the host's network; the cage has none, and reaches the
   proxy through a unix socket in a shared directory. *)

type runtime = Docker | Podman

type opts = {
  runtime : runtime;
  runtime_args : string list;
  image : string;
  state_dir : string;
  name : string;
  project : string;
  as_root : bool;
  uid : int;
  gid : int;
  limits : bool;
  session : string option;
  extra_binds : Apptainer.bind list;
}

let base_dir ~state_dir = state_dir ^ "/docker"

let session_dir_of ~state_dir = function
  | None -> base_dir ~state_dir
  | Some n -> base_dir ~state_dir ^ "/sessions/" ^ n

let session_dir o = session_dir_of ~state_dir:o.state_dir o.session

(* One $HOME for every session of a project, as for Apptainer. *)
let home_dir o = base_dir ~state_dir:o.state_dir ^ "/home"

(* A session has run here once its etc/ was staged. *)
let sessions ~state_dir =
  let named =
    match Sys.readdir (base_dir ~state_dir ^ "/sessions") with
    | a -> List.sort compare (Array.to_list a)
    | exception Sys_error _ -> []
  in
  List.filter
    (fun n -> Sys.file_exists (session_dir_of ~state_dir n ^ "/etc"))
    (None :: List.map Option.some named)
let proxy_name o = o.name ^ "-proxy"

let runtime_name = function Docker -> "docker" | Podman -> "podman"

let rt o = runtime_name o.runtime :: o.runtime_args

let home p = "/home/" ^ Apptainer.guest_user p

let volume (b : Apptainer.bind) =
  [ "-v"; b.src ^ ":" ^ b.dst ^ if b.ro then ":ro" else "" ]

(* The Apptainer binds, plus $HOME, which Apptainer sets with --home and
   a container gets as a plain bind. In 'host mode, also a passwd and group
   that name the host uid, so whoami, ssh and git see a user. *)
let binds ?is_file (p : Policy.t) o =
  let s = session_dir o in
  let ao : Apptainer.opts =
    { image = o.image; state_dir = o.state_dir; instance = o.name; project = o.project;
      time = None; partition = None; account = None; gpu = None; exclude = []; job_name = None;
      session = None; extra_binds = [] }
  in
  let users =
    if o.as_root then []
    else
      [ { Apptainer.src = s ^ "/passwd"; dst = "/etc/passwd"; ro = true };
        { Apptainer.src = s ^ "/group"; dst = "/etc/group"; ro = true } ]
  in
  (* The proxy-only files are not under etc/ at all here (see
     [proxy_only]), so drop the binds that hide them in Apptainer: runc
     cannot create their mount points inside the read-only etc bind. *)
  let hides (b : Apptainer.bind) =
    b.dst = Apptainer.etc ^ "/proxy-ca-key.pem" || b.dst = Apptainer.etc ^ "/proxy-secrets"
  in
  List.filter (fun b -> not (hides b)) (Apptainer.binds ?is_file ~session:s p ao)
  @ [ { Apptainer.src = home_dir o; dst = home p; ro = false } ]
  @ users @ o.extra_binds

let passwd p o =
  let u = Apptainer.guest_user p in
  Printf.sprintf "root:x:0:0:root:/root:/bin/bash\n%s:x:%d:%d:%s:%s:/bin/bash\nnobody:x:65534:65534:nobody:/var/empty:/bin/false\n"
    u o.uid o.gid u (home p)

let group p o =
  Printf.sprintf "root:x:0:\n%s:x:%d:\nnogroup:x:65534:\n" (Apptainer.guest_user p) o.gid

let user_flags o =
  if o.as_root then
    (* Root in a rootless Podman container is the invoking user on the
       host. Claude Code refuses --dangerously-skip-permissions as root
       unless it is told it is in a sandbox, which it is. *)
    [ "-e"; "IS_SANDBOX=1" ]
  else [ "--user"; Printf.sprintf "%d:%d" o.uid o.gid ]

let hardening = [ "--cap-drop"; "ALL"; "--security-opt"; "no-new-privileges" ]

(* What only the proxy may read: the MITM CA's key and the proxy-scoped
   secrets. The launcher moves them from etc/ to proxy/ after staging; the
   proxy mounts proxy/ at /proxy, the cage never sees it. *)
let proxy_only = [ "proxy-ca-key.pem"; "proxy-secrets" ]
let proxy_dir = "/proxy"

let proxy_argv (p : Policy.t) o =
  let s = session_dir o in
  let moved a =
    List.fold_left
      (fun a f -> if a = Apptainer.etc ^ "/" ^ f then proxy_dir ^ "/" ^ f else a)
      a proxy_only
  in
  rt o
  @ [ "run"; "-d"; "--name"; proxy_name o; "--network"; "host" ]
  @ hardening @ user_flags o
  @ [ "-v"; s ^ "/etc:" ^ Apptainer.etc ^ ":ro"; "-v"; s ^ "/proxy:" ^ proxy_dir ^ ":ro";
      "-v"; s ^ "/run:" ^ Apptainer.run_dir; o.image; "corral-egress-proxy" ]
  @ List.map moved (Apptainer.proxy_args p)

let cage_argv ?is_file (p : Policy.t) o =
  let net =
    if Apptainer.fenced p || Apptainer.airgap p then [ "--network"; "none" ]
    else [ "--network"; "host" ]
  in
  let limits =
    if o.limits then
      [ "--cpus"; string_of_int p.resources.vcpu; "--memory"; Printf.sprintf "%dm" p.resources.mem_mb ]
    else []
  in
  (* Podman mounts tmpfs on /tmp, /var/tmp and /run of a --read-only
     container by itself; Docker needs them asked for. *)
  let tmpfs =
    match o.runtime with
    | Podman -> []
    | Docker -> [ "--tmpfs"; "/tmp:rw,exec,mode=1777"; "--tmpfs"; "/var/tmp:rw,exec,mode=1777"; "--tmpfs"; "/run" ]
  in
  rt o
  @ [ "run"; "-d"; "--name"; o.name; "--hostname"; Apptainer.guest_hostname p; "--init"; "--read-only" ]
  @ net @ hardening @ tmpfs @ limits @ user_flags o
  @ [ "-e"; "HOME=" ^ home p; "-e"; "USER=" ^ Apptainer.guest_user p; "-w"; "/work" ]
  @ List.concat_map volume (binds ?is_file p o)
  @ [ o.image; "/bin/bash"; Apptainer.etc ^ "/init.sh" ]

let shell_argv ~tty o =
  let pass v =
    match Sys.getenv_opt v with Some x when x <> "" -> [ "-e"; v ^ "=" ^ x ] | _ -> []
  in
  rt o @ [ "exec" ]
  @ (if tty then [ "-it" ] else [ "-i" ])
  @ pass "TERM" @ pass "COLORTERM"
  @ [ "-w"; "/work"; o.name; "/bin/bash"; "-l" ]

let down_argv o = rt o @ [ "rm"; "-f"; o.name; proxy_name o ]

let image_present_argv o = rt o @ [ "image"; "inspect"; "--format"; "{{.Id}}"; o.image ]

let load_argv o archive = rt o @ [ "load"; "-i"; archive ]

let manifest_argv o =
  rt o @ [ "run"; "--rm"; "--network"; "none"; o.image; "cat"; Apptainer.manifest_path ]

let running_argv o name =
  rt o @ [ "container"; "inspect"; "--format"; "{{.State.Running}}"; name ]

let script ?is_file (p : Policy.t) o =
  let b = Buffer.create 2048 in
  let line l = Buffer.add_string b l; Buffer.add_char b '\n' in
  (* One flag and its value per line; quote only what needs it. *)
  let shq a =
    if a <> "" && String.for_all (fun c -> match c with
         | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '-' | '_' | '.' | '/' | ':' | '=' | ',' | '@' | '+' -> true
         | _ -> false) a
    then a else Filename.quote a
  in
  let cmd argv =
    let groups =
      List.fold_left
        (fun acc a ->
          match acc with
          | cur :: rest when String.length a > 0 && a.[0] = '-' -> [ a ] :: List.rev cur :: rest |> fun l -> l
          | cur :: rest -> (a :: cur) :: rest
          | [] -> [ [ a ] ])
        [] argv
    in
    let groups = List.rev (match groups with cur :: rest -> List.rev cur :: rest | [] -> []) in
    line (String.concat " \\\n    " (List.map (fun g -> String.concat " " (List.map shq g)) groups))
  in
  line "#!/bin/bash";
  line (Printf.sprintf "# What `corral docker ... up` runs for %s, once it has" o.project);
  line (Printf.sprintf "# staged %s/etc.  `down` is: %s" (session_dir o)
          (String.concat " " (List.map Filename.quote (down_argv o))));
  line "set -euo pipefail";
  if Apptainer.fenced p then begin
    line "";
    line "# The host side of the fence: the allowlisting proxy, with the host's network.";
    cmd (proxy_argv p o);
    line (Printf.sprintf "until [ -S %s ]; do sleep 0.5; done"
            (Filename.quote (session_dir o ^ "/run/egress.sock")))
  end;
  line "";
  line "# The cage.";
  cmd (cage_argv ?is_file p o);
  Buffer.contents b
