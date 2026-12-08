(* Apptainer backend (#18): the rendered binds, profile, gitconfig,
   init.sh and job.sh for a resolved policy. Pure rendering — nothing
   here runs apptainer or Slurm; the scripts are only syntax-checked
   with [bash -n]. *)

open Corral_lib

let read_file path =
  let ic = open_in path in
  let s = really_input_string ic (in_channel_length ic) in
  close_in ic;
  s

let contains needle hay =
  let n = String.length needle and h = String.length hay in
  let rec go i = i + n <= h && (String.sub hay i n = needle || go (i + 1)) in
  go 0

let index_of needle hay =
  let n = String.length needle and h = String.length hay in
  let rec go i =
    if i + n > h then -1 else if String.sub hay i n = needle then i else go (i + 1)
  in
  go 0

let check label cond = if not cond then failwith ("assertion failed: " ^ label)

(* The vm-testing fixture, resolved the way main.ml would: guest names
   filled in, project and state dir set. *)
let policy ?(mode = Policy.Allowlist) () =
  let json = Yojson.Safe.from_string (read_file "fixtures/vm-testing.json") in
  let p = match Policy.of_json json with Ok p -> p | Error e -> failwith e in
  { p with
    project = "/data/myproject";
    state_dir = Some "/state/myproject";
    guest = { hostname = Some "myhost"; username = Some "alice-vm" };
    egress = { p.egress with mode };
    agent = { p.agent with config_host = Some "/home/alice/.claude" } }

let opts ?gpu ?(exclude = []) ?(extra_binds = []) ?session () : Apptainer.opts =
  { image = "/images/tools.sif"; state_dir = "/state/myproject";
    instance = "corral-myhost"; project = "/data/myproject"; time = Some "1-00:00:00";
    partition = Some "small"; account = None; gpu; exclude; job_name = None; session; extra_binds }

let bash_n label script =
  let f = Filename.temp_file "apptainer-test" ".sh" in
  let oc = open_out f in
  output_string oc script;
  close_out oc;
  let rc = Sys.command (Printf.sprintf "bash -n %s" (Filename.quote f)) in
  Sys.remove f;
  check (label ^ ": bash -n") (rc = 0)

let test_binds_order () =
  let p = policy () in
  let bs = Apptainer.binds p (opts ()) in
  let dsts = List.map (fun (b : Apptainer.bind) -> b.dst) bs in
  check "work first" (List.hd dsts = "/work");
  let work = List.hd bs in
  check "work rw" (not work.ro);
  let carve = List.find (fun (b : Apptainer.bind) -> b.dst = "/work/env/vm") bs in
  check "readOnly carve-out is ro" carve.ro;
  check "carve-out source under project" (carve.src = "/data/myproject/env/vm");
  let cfg = List.find (fun (b : Apptainer.bind) -> b.src = "/home/alice/.claude") bs in
  check "agent config bound ro" cfg.ro;
  check "etc bound ro"
    (List.exists (fun (b : Apptainer.bind) -> b.dst = "/etc/corral" && b.ro) bs);
  check "proxy CA key shadowed when fenced"
    (List.exists
       (fun (b : Apptainer.bind) ->
         b.dst = "/etc/corral/proxy-ca-key.pem" && b.src = "/dev/null")
       bs);
  check "run dir rw"
    (List.exists (fun (b : Apptainer.bind) -> b.dst = "/run/corral" && not b.ro) bs)

let test_binds_hidden_and_extra () =
  let p = policy () in
  let p = { p with work = { p.work with hidden = [ ".env"; "secrets" ] } } in
  let extra = { Apptainer.src = "/scratch/depot"; dst = "/scratch/depot"; ro = false } in
  let bs =
    Apptainer.binds ~is_file:(fun f -> Filename.basename f = ".env") p
      (opts ~extra_binds:[ extra ] ())
  in
  let find d = List.find (fun (b : Apptainer.bind) -> b.dst = d) bs in
  check "hidden file -> /dev/null" ((find "/work/.env").src = "/dev/null");
  check "hidden dir -> empty dir"
    ((find "/work/secrets").src = "/state/myproject/apptainer/empty");
  check "extra bind last" (List.nth bs (List.length bs - 1) = extra)

let test_parse_bind () =
  let ok s = match Apptainer.parse_bind s with Ok b -> b | Error e -> failwith e in
  check "src only" (ok "/a" = { src = "/a"; dst = "/a"; ro = false });
  check "src:dst" (ok "/a:/b" = { src = "/a"; dst = "/b"; ro = false });
  check "src:dst:ro" (ok "/a:/b:ro" = { src = "/a"; dst = "/b"; ro = true });
  check "relative rejected" (Result.is_error (Apptainer.parse_bind "a:/b"));
  check "bad mode rejected" (Result.is_error (Apptainer.parse_bind "/a:/b:xx"))

let test_job_fenced () =
  let p = policy () in
  let j = Apptainer.job_script p (opts ()) in
  bash_n "job fenced" j;
  check "cpus from resources" (contains "--cpus-per-task=2" j);
  check "mem from resources" (contains "--mem=2048M" j);
  check "time" (contains "#SBATCH --time=1-00:00:00" j);
  check "no account line" (not (contains "--account" j));
  check "cage has no network" (contains "'--net' '--network' 'none'" j);
  check "host proxy on a unix socket"
    (contains "corral-egress-proxy '--listen' 'unix:/run/corral/egress.sock'" j);
  check "proxy gets the host's DNS"
    (contains "--bind /etc/resolv.conf:/etc/resolv.conf:ro" j
     && index_of "/etc/resolv.conf" j < index_of "apptainer instance run" j);
  check "fenced: the cage itself gets no resolver"
    (not (contains "--bind '/etc/resolv.conf" j));
  check "proxy before the cage"
    (index_of "corral-egress-proxy" j < index_of "apptainer instance run" j);
  check "hostname" (contains "'--hostname' 'myhost'" j);
  check "home" (contains "'/state/myproject/apptainer/home:/home/alice-vm'" j);
  check "no GPU" (not (contains "--nv" j));
  (* `apptainer instance run` has no --pwd flag and exits with its usage. *)
  check "no --pwd for instance run" (not (contains "--pwd" j));
  (* The site's 64 MB sessiondir tmpfs is too small for /tmp. *)
  check "/tmp on node-local disk" (contains "--workdir \"$TMPW\"" j);
  check "tmp dir removed on exit" (contains "rm -rf \"$TMPW\"" j);
  (* The caller's environment must not leak into the cage. *)
  check "site env exported last"
    (let pr = Apptainer.profile ~extra_env:[ ("JULIA_DEPOT_PATH", "/work/.julia:/opt/d") ] p in
     contains "export JULIA_DEPOT_PATH='/work/.julia:/opt/d'" pr
     && index_of "env-vars" pr < index_of "/opt/d" pr);
  check "shell is cleanenv"
    (List.mem "--cleanenv" (Apptainer.shell_command ~instance:"i"))

let test_job_unfenced_gpu () =
  let p = policy ~mode:Policy.Unrestricted () in
  let j = Apptainer.job_script p (opts ~gpu:"gpu:1" ()) in
  bash_n "job unfenced" j;
  check "no proxy" (not (contains "corral-egress-proxy" j));
  check "host network" (not (contains "'--network' 'none'" j));
  check "and the host's DNS, in the cage"
    (contains "--bind '/etc/resolv.conf:/etc/resolv.conf:ro'" j
     && contains "--bind '/etc/hosts:/etc/hosts:ro'" j);
  check "gres" (contains "#SBATCH --gres=gpu:1" j);
  check "nv" (contains "'--nv'" j)

let test_job_airgap () =
  let p = policy ~mode:Policy.Airgap () in
  let j = Apptainer.job_script p (opts ()) in
  check "airgap: no network" (contains "'--network' 'none'" j);
  check "airgap: no proxy" (not (contains "corral-egress-proxy" j));
  check "airgap: no resolver" (not (contains "/etc/resolv.conf" j))

let test_profile () =
  let p = policy () in
  let pr = Apptainer.profile p in
  bash_n "profile" pr;
  check "proxy env when fenced" (contains "HTTPS_PROXY=http://127.0.0.1:3128" pr);
  check "CA bundle" (contains "SSL_CERT_FILE=/tmp/vm-ca-bundle.crt" pr);
  check "env after secrets"
    (index_of "agent-secrets" pr < index_of "env-vars" pr);
  check "system gitconfig" (contains "GIT_CONFIG_SYSTEM=/etc/corral/gitconfig" pr);
  let pu = Apptainer.profile (policy ~mode:Policy.Unrestricted ()) in
  check "no proxy env unfenced" (not (contains "HTTPS_PROXY" pu));
  let pj = Apptainer.profile { p with tools = "julia-bin" :: p.tools } in
  check "julia project" (contains "JULIA_PROJECT='/work/env/julia'" pj);
  check "julia depot" (contains "JULIA_DEPOT_PATH=/work/.julia" pj)

let test_gitconfig () =
  let g = Apptainer.gitconfig (policy ()) in
  check "catch-all blocked" (contains "[url \"https://blocked.invalid/\"]" g);
  check "org allowed" (contains "insteadOf = https://github.com/LouLouLibs/" g);
  check "repo .git rule" (contains "insteadOf = https://github.com/alice/myproject.git" g);
  check "safe dir" (contains "directory = /work" g)

let test_init () =
  let p = policy () in
  let p =
    { p with
      startup =
        { p.startup with
          commands =
            [ { command = "echo 'hi'"; on_failure = Policy.On_failure_warn };
              { command = "make setup"; on_failure = Policy.On_failure_block } ] } }
  in
  let i = Apptainer.init_script p in
  bash_n "init" i;
  check "relay to the host socket"
    (contains "--relay-to unix:/run/corral/egress.sock" i);
  check "startup quoted" (contains "bash -c 'echo '\\''hi'\\'''" i);
  check "block exits" (contains "exit 1" i);
  check "ready after startup" (index_of "make setup" i < index_of "echo ok > /run/corral/ready" i);
  check "instructions assembled" (contains "/etc/corral/instructions/claude/CLAUDE.md" i);
  check "sleeps last" (contains "exec sleep infinity" i)

(* --print never runs Boot.prepare_host_paths, which is what fills in
   config_host for the microVM: without this the agents' config dirs
   were silently not bound. *)
let test_host_configs () =
  let p = policy () in
  let p = { p with agent = { p.agent with config_host = None } } in
  let has_config p =
    List.exists
      (fun (b : Apptainer.bind) -> b.dst = p.Policy.agent.config_guest && b.ro)
      (Apptainer.binds p (opts ()))
  in
  check "unresolved: no config bind" (not (has_config p));
  let r = Apptainer.with_host_configs ~home:"/home/alice" p in
  check "resolved from home"
    (r.agent.config_host = Some ("/home/alice/" ^ p.agent.config_dir));
  check "config bound ro" (has_config r);
  let set = { p with agent = { p.agent with config_host = Some "/elsewhere" } } in
  check "explicit kept"
    ((Apptainer.with_host_configs ~home:"/home/alice" set).agent.config_host
     = Some "/elsewhere");
  check "no home: unchanged"
    ((Apptainer.with_host_configs ~home:"" p).agent.config_host = None)

(* The policy's apptainer section: parsed, defaults filled, round-trips
   through to_json, absent from a policy that has none. *)
let test_policy_section () =
  let base = Yojson.Safe.from_string (read_file "fixtures/vm-testing.json") in
  let with_section sec =
    match base with
    | `Assoc kvs -> `Assoc (("apptainer", Yojson.Safe.from_string sec) :: List.remove_assoc "apptainer" kvs)
    | _ -> failwith "fixture is not an object"
  in
  let p = match Policy.of_json base with Ok p -> p | Error e -> failwith e in
  check "none: default" (p.apptainer = Policy.no_apptainer);
  check "none: not serialized"
    (match Policy.to_json p with `Assoc kvs -> not (List.mem_assoc "apptainer" kvs) | _ -> false);
  let j =
    with_section
      {|{ "image": "/i.sif", "slurm": { "account": "a", "partition": "", "time": "1:00:00", "gpu": "",
                                    "exclude": [ "n1", "" ], "excludeLaunchNode": false,
                                    "jobName": "corral-myproj" },
          "binds": [ { "source": "/c", "target": "", "readOnly": true, "optional": false },
                     { "source": "/s", "target": "/opt/s", "readOnly": false, "optional": true } ],
          "env": { "SITE": "x" } }|}
  in
  let p = match Policy.of_json j with Ok p -> p | Error e -> failwith e in
  let a = p.apptainer in
  check "image" (a.image = Some "/i.sif");
  check "slurm" (a.account = Some "a" && a.partition = None && a.time = Some "1:00:00" && a.gpu = None);
  check "target defaults to source"
    (match a.binds with
     | [ b1; b2 ] -> b1.dst = "/c" && b1.ro && (not b1.optional) && b2.dst = "/opt/s" && b2.optional
     | _ -> false);
  check "env" (a.site_env = [ ("SITE", "x") ]);
  check "exclude, empty names dropped" (a.exclude = [ "n1" ] && not a.exclude_launch_node);
  check "job name" (a.job_name = Some "corral-myproj");
  check "job name in the header, else the instance"
    (contains "#SBATCH --job-name=corral-myproj\n" (Apptainer.job_script p { (opts ()) with job_name = Some "corral-myproj" })
     && contains "#SBATCH --job-name=corral-myhost\n" (Apptainer.job_script p (opts ())));
  check "exclude in the job header"
    (let j = Apptainer.job_script p (opts ~exclude:[ "n1"; "n2" ] ()) in
     contains "#SBATCH --exclude=n1,n2" j
     && not (contains "--exclude" (Apptainer.job_script p (opts ()))));
  check "round-trip"
    (match Policy.of_json (Policy.to_json p) with Ok p' -> p'.apptainer = a | Error _ -> false);
  let rejects sec = match Policy.of_json (with_section sec) with Ok _ -> false | Error _ -> true in
  check "relative source rejected" (rejects {|{ "binds": [ { "source": "rel" } ] }|});
  check "bad env name rejected" (rejects {|{ "env": { "not-a-name": "x" } }|})

(* #22: what the image must provide, and the comparison with a manifest. *)
let test_image_manifest () =
  let p = policy () in
  let p = { p with tools = [ "git"; "jq"; "git" ]; r = { packages = [ "readxl" ] } } in
  let want = Apptainer.image_tools p in
  check "tools first, deduplicated" (List.filteri (fun i _ -> i < 2) want = [ "git"; "jq" ]);
  check "agent package added" (List.mem p.agent.package want);
  check "no duplicates"
    (List.length want = List.length (List.sort_uniq compare want));
  let manifest tools rpk =
    `Assoc [ "name", `String "x";
             "tools", `List (List.map (fun s -> `String s) tools);
             "rPackages", `List (List.map (fun s -> `String s) rpk) ]
  in
  check "current image: no gaps"
    (Apptainer.image_gaps p (manifest (want @ [ "extra" ]) [ "readxl" ]) = Ok ([], []));
  check "stale image: the missing names"
    (Apptainer.image_gaps p (manifest [ "git" ] []) = Ok (List.tl want, [ "readxl" ]));
  check "not a manifest"
    (match Apptainer.image_gaps p (`Assoc [ "tools", `String "git" ]) with Error _ -> true | Ok _ -> false)

(* --session: its own etc/, run/ and job files; $HOME stays shared. *)
let test_session () =
  let p = policy () in
  let o = opts ~session:"east" () in
  check "session dir" (Apptainer.session_dir o = "/state/myproject/apptainer/sessions/east");
  check "unnamed session dir" (Apptainer.session_dir (opts ()) = "/state/myproject/apptainer");
  check "home shared" (Apptainer.home_dir o = Apptainer.home_dir (opts ()));
  let j = Apptainer.job_script p o in
  check "job state in the session dir"
    (contains "S='/state/myproject/apptainer/sessions/east'\n" j
     && contains "#SBATCH --output=/state/myproject/apptainer/sessions/east/job-%j.log" j);
  check "home from the shared dir" (contains "/state/myproject/apptainer/home:/home/" j);
  check "etc and run from the session dir"
    (contains "/apptainer/sessions/east/etc:/etc/corral:ro" j
     && contains "/apptainer/sessions/east/run:/run/corral" j);
  check "startup log per session" (contains "startup${CORRAL_SESSION:+-$CORRAL_SESSION}.log" (Apptainer.init_script p));
  let ok n = Apptainer.check_session_name n in
  check "names" (ok "EAST" = Ok "east" && ok "w-2" = Ok "w-2");
  check "bad names"
    (List.for_all (fun n -> Result.is_error (ok n))
       [ ""; "-a"; "a-"; "a b"; "a/b"; "a_b"; String.make 25 'a' ])

let test_sessions_listing () =
  let d = Filename.temp_dir "corral-sessions" "" in
  let mk sub = let x = d ^ "/apptainer" ^ sub in
    ignore (Sys.command ("mkdir -p " ^ Filename.quote x));
    let oc = open_out (x ^ "/job.id") in output_string oc "1\n"; close_out oc in
  check "none yet" (Apptainer.sessions ~state_dir:d = []);
  mk "/sessions/we"; mk ""; mk "/sessions/ea";
  ignore (Sys.command ("mkdir -p " ^ Filename.quote (d ^ "/apptainer/sessions/never")));
  let names = List.map fst (Apptainer.sessions ~state_dir:d) in
  check "unnamed first, then by name, only those that ran"
    (names = [ None; Some "ea"; Some "we" ]);
  ignore (Sys.command ("rm -rf " ^ Filename.quote d))

let cases =
  [ "image-manifest", test_image_manifest;
    "session", test_session;
    "sessions-listing", test_sessions_listing;
 "binds-order", test_binds_order;
    "binds-hidden-and-extra", test_binds_hidden_and_extra;
    "parse-bind", test_parse_bind;
    "job-fenced", test_job_fenced;
    "job-unfenced-gpu", test_job_unfenced_gpu;
    "job-airgap", test_job_airgap;
    "profile", test_profile;
    "gitconfig", test_gitconfig;
    "init", test_init;
    "host-configs", test_host_configs;
    "policy-section", test_policy_section ]

let () =
  let failed = ref 0 in
  List.iter
    (fun (name, f) ->
      (try f (); Printf.printf "ok    %s\n" name with
       | Failure msg -> incr failed; Printf.printf "FAIL  %s: %s\n" name msg
       | e -> incr failed; Printf.printf "FAIL  %s: %s\n" name (Printexc.to_string e));
      flush stdout)
    cases;
  if !failed > 0 then (Printf.printf "\n%d test(s) failed\n" !failed; exit 1)
