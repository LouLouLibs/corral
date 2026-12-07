(* Docker backend (#24): the argv lists and the policy section. Pure:
   nothing here runs docker or podman. *)

open Vm_launcher_lib

let read_file path =
  let ic = open_in path in
  let s = really_input_string ic (in_channel_length ic) in
  close_in ic;
  s

let check label cond = if not cond then failwith ("assertion failed: " ^ label)

let rec sublist sub l =
  match l with
  | [] -> sub = []
  | _ :: t ->
      let rec prefix a b = match a, b with [], _ -> true | x :: a', y :: b' -> x = y && prefix a' b' | _ -> false in
      prefix sub l || sublist sub t

let policy ?(mode = Policy.Allowlist) () =
  let json = Yojson.Safe.from_string (read_file "fixtures/vm-testing.json") in
  let p = match Policy.of_json json with Ok p -> p | Error e -> failwith e in
  { p with
    project = "/data/myproject";
    state_dir = Some "/state/myproject";
    guest = { hostname = Some "myhost"; username = Some "alice-vm" };
    egress = { p.egress with mode } }

let opts ?(runtime = Docker.Podman) ?(as_root = true) ?(limits = true) () : Docker.opts =
  { runtime; runtime_args = [ "--root"; "/local/c" ]; image = "tools:latest";
    state_dir = "/state/myproject"; name = "vml-myhost"; project = "/data/myproject";
    as_root; uid = 1000; gid = 100; limits; extra_binds = [] }

let test_cage_fenced () =
  let p = policy () and o = opts () in
  let a = Docker.cage_argv p o in
  check "runtime and its global flags first" (sublist [ "podman"; "--root"; "/local/c"; "run"; "-d" ] a);
  check "no network" (sublist [ "--network"; "none" ] a);
  check "hardened" (sublist [ "--cap-drop"; "ALL" ] a && sublist [ "--security-opt"; "no-new-privileges" ] a);
  check "read-only root" (List.mem "--read-only" a);
  check "rootless podman: root + IS_SANDBOX" (sublist [ "-e"; "IS_SANDBOX=1" ] a && not (List.mem "--user" a));
  check "home bound" (sublist [ "-v"; "/state/myproject/docker/home:/home/alice-vm" ] a);
  check "etc bound ro" (sublist [ "-v"; "/state/myproject/docker/etc:/etc/vm-launcher:ro" ] a);
  check "project at /work" (sublist [ "-v"; "/data/myproject:/work" ] a);
  check "limits" (sublist [ "--cpus" ] a && sublist [ "--memory" ] a);
  check "init.sh last" (sublist [ "tools:latest"; "/bin/bash"; "/etc/vm-launcher/init.sh" ] a);
  let px = Docker.proxy_argv p o in
  check "proxy: host network" (sublist [ "--name"; "vml-myhost-proxy"; "--network"; "host" ] px);
  check "proxy: listens on the shared socket" (sublist [ "--listen"; "unix:/run/vm-launcher/egress.sock" ] px);
  check "proxy: run dir shared" (sublist [ "-v"; "/state/myproject/docker/run:/run/vm-launcher" ] px);
  check "proxy: key from /proxy" (sublist [ "--proxy-ca-key"; "/proxy/proxy-ca-key.pem" ] px);
  check "proxy: proxy dir ro" (sublist [ "-v"; "/state/myproject/docker/proxy:/proxy:ro" ] px);
  check "cage: no proxy dir, no key overlay"
    (not (List.exists (fun x -> x = "/state/myproject/docker/proxy:/proxy:ro") a)
     && not (List.exists (fun x -> x = "/dev/null:/etc/vm-launcher/proxy-ca-key.pem:ro") a))

let test_cage_docker_host_user () =
  let p = policy () and o = opts ~runtime:Docker.Docker ~as_root:false ~limits:false () in
  let a = Docker.cage_argv p o in
  check "docker" (List.hd a = "docker");
  check "--user uid:gid" (sublist [ "--user"; "1000:100" ] a);
  check "passwd bound" (sublist [ "-v"; "/state/myproject/docker/passwd:/etc/passwd:ro" ] a);
  check "docker gets tmpfs" (sublist [ "--tmpfs"; "/tmp:rw,exec,mode=1777" ] a);
  check "no limits" (not (List.mem "--cpus" a));
  check "passwd names the uid" (let s = Docker.passwd p o in String.length s > 0
                                 && List.exists (fun l -> l = "alice-vm:x:1000:100:alice-vm:/home/alice-vm:/bin/bash")
                                      (String.split_on_char '\n' s))

let test_unfenced_airgap () =
  let a = Docker.cage_argv (policy ~mode:Policy.Unrestricted ()) (opts ()) in
  check "unfenced: host network" (sublist [ "--network"; "host" ] a);
  let a = Docker.cage_argv (policy ~mode:Policy.Airgap ()) (opts ()) in
  check "airgap: none" (sublist [ "--network"; "none" ] a);
  let sc = Docker.script (policy ~mode:Policy.Airgap ()) (opts ()) in
  let contains needle hay =
    let n = String.length needle and h = String.length hay in
    let rec go i = i + n <= h && (String.sub hay i n = needle || go (i + 1)) in
    go 0
  in
  check "airgap: no proxy in the script" (not (contains "vm-egress-proxy" sc));
  check "fenced: proxy in the script" (contains "vm-egress-proxy" (Docker.script (policy ()) (opts ())))

let test_shell_down () =
  let o = opts () in
  check "shell" (sublist [ "exec"; "-it" ] (Docker.shell_argv ~tty:true o)
                 && sublist [ "-w"; "/work"; "vml-myhost"; "/bin/bash"; "-l" ] (Docker.shell_argv ~tty:true o));
  check "down removes both" (sublist [ "rm"; "-f"; "vml-myhost"; "vml-myhost-proxy" ] (Docker.down_argv o))

let test_policy_section () =
  let base = Yojson.Safe.from_string (read_file "fixtures/vm-testing.json") in
  let with_section sec =
    match base with
    | `Assoc kvs -> `Assoc (("docker", Yojson.Safe.from_string sec) :: List.remove_assoc "docker" kvs)
    | _ -> failwith "fixture"
  in
  let p = match Policy.of_json base with Ok p -> p | Error e -> failwith e in
  check "none: default" (p.docker = Policy.no_docker);
  let j =
    with_section
      {|{ "image": "t:1", "archive": "/a.tar.gz", "runtime": "podman", "runtimeArgs": ["--root", "/x"],
          "user": "root", "binds": [ { "source": "/c", "target": "", "readOnly": true, "optional": false } ],
          "env": { "A": "1" } }|}
  in
  let p = match Policy.of_json j with Ok p -> p | Error e -> failwith e in
  let d = p.docker in
  check "fields"
    (d.d_image = Some "t:1" && d.d_archive = Some "/a.tar.gz" && d.d_runtime = Policy.Runtime_podman
     && d.d_runtime_args = [ "--root"; "/x" ] && d.d_user = Policy.User_root && d.d_env = [ ("A", "1") ]
     && (match d.d_binds with [ b ] -> b.dst = "/c" && b.ro | _ -> false));
  check "round-trip"
    (match Policy.of_json (Policy.to_json p) with Ok p' -> p'.docker = d | Error _ -> false);
  check "bad runtime rejected"
    (match Policy.of_json (with_section {|{ "runtime": "lxc" }|}) with Ok _ -> false | Error _ -> true)

let cases =
  [ "cage-fenced", test_cage_fenced;
    "cage-docker-host-user", test_cage_docker_host_user;
    "unfenced-airgap", test_unfenced_airgap;
    "shell-down", test_shell_down;
    "policy-section", test_policy_section ]

let () =
  let failed = ref 0 in
  List.iter
    (fun (name, f) ->
      (try f (); Printf.printf "ok    docker-%s\n" name with
       | Failure msg -> incr failed; Printf.printf "FAIL  docker-%s: %s\n" name msg
       | e -> incr failed; Printf.printf "FAIL  docker-%s: %s\n" name (Printexc.to_string e));
      flush stdout)
    cases;
  if !failed > 0 then (Printf.printf "\n%d test(s) failed\n" !failed; exit 1)
