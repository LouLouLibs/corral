(* Slurm from the cage (docs/dev/slurm.md). See slurm_broker.mli. *)

let version = 1

(* --- paths ----------------------------------------------------------------------------------- *)

let cage_dir = Apptainer.run_dir ^ "/slurm"
let cage_req = cage_dir ^ "/req"
let cage_rep = cage_dir ^ "/rep"

let host_dir ~s = s ^ "/slurm" (* host only *)
let mbox ~s = host_dir ~s ^ "/mbox"
let req_dir ~s = mbox ~s ^ "/req" (* bound at cage_req *)
let rep_dir ~s = mbox ~s ^ "/rep" (* bound at cage_rep *)
let work_dir ~s = mbox ~s ^ "/work" (* host only *)
let jobs_dir ~s = host_dir ~s ^ "/jobs"
let config_file ~s = host_dir ~s ^ "/config.json"
let ledger_file ~s = host_dir ~s ^ "/ledger.json"
let lock_file ~s = host_dir ~s ^ "/broker.lock"
let log_file ~s = host_dir ~s ^ "/broker.log"
let runner_file ~s = host_dir ~s ^ "/run-job.sh"
let alive_name = ".alive"

let mounts ~s = [ (req_dir ~s, cage_req); (rep_dir ~s, cage_rep) ]
let mount_points ~s = [ s ^ "/run/slurm/req"; s ^ "/run/slurm/rep" ]
let host_dirs ~s = [ host_dir ~s; req_dir ~s; rep_dir ~s; work_dir ~s; jobs_dir ~s ]
let commands = [ "sbatch"; "squeue"; "scancel"; "sacct" ]

(* --- config: written at staging, read by the broker ------------------------------------------- *)

type config = {
  max_cpus : int;
  array_throttle : int;
  account : string option;
  partitions : string list;
  max_time : int; (* seconds *)
  runner : string;
}

let config_to_json c =
  `Assoc
    [ "v", `Int version; "maxCpus", `Int c.max_cpus; "arrayThrottle", `Int c.array_throttle;
      "account", (match c.account with Some a -> `String a | None -> `Null);
      "partitions", `List (List.map (fun p -> `String p) c.partitions);
      "maxTime", `Int c.max_time; "runner", `String c.runner ]

let config_of_json j =
  let open Yojson.Safe.Util in
  try
    Ok
      { max_cpus = j |> member "maxCpus" |> to_int;
        array_throttle = j |> member "arrayThrottle" |> to_int;
        account = j |> member "account" |> to_string_option;
        partitions = j |> member "partitions" |> to_list |> List.map to_string;
        max_time = j |> member "maxTime" |> to_int;
        runner = j |> member "runner" |> to_string }
  with e -> Error (Printexc.to_string e)

(* --- small parsers ------------------------------------------------------------------------- *)

let is_digit c = c >= '0' && c <= '9'
let alnum_c c = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || is_digit c
let all_digits s = s <> "" && String.for_all is_digit s
let int_opt s = if all_digits s && String.length s <= 9 then Some (int_of_string s) else None

(* Slurm's time formats: M, M:S, H:M:S, D-H, D-H:M, D-H:M:S. *)
let parse_time t =
  let ints l = List.map int_opt l in
  let ( let* ) = Option.bind in
  let hms = function
    | [ Some m ] -> Some (m * 60)
    | [ Some m; Some s ] -> Some ((m * 60) + s)
    | [ Some h; Some m; Some s ] -> Some ((h * 3600) + (m * 60) + s)
    | _ -> None
  in
  match String.split_on_char '-' t with
  | [ x ] -> hms (ints (String.split_on_char ':' x))
  | [ d; x ] -> (
      let* d = int_opt d in
      match ints (String.split_on_char ':' x) with
      | [ Some h ] -> Some ((d * 86400) + (h * 3600))
      | [ Some h; Some m ] -> Some ((d * 86400) + (h * 3600) + (m * 60))
      | [ Some h; Some m; Some s ] -> Some ((d * 86400) + (h * 3600) + (m * 60) + s)
      | _ -> None)
  | _ -> None

let show_time s =
  let d = s / 86400 and h = s mod 86400 / 3600 and m = s mod 3600 / 60 and x = s mod 60 in
  if d > 0 then Printf.sprintf "%d-%02d:%02d:%02d" d h m x else Printf.sprintf "%02d:%02d:%02d" h m x

(* An --array spec: "0-15", "1,3,5-9:2", with an optional "%N". Returns
   (ranges as given, task count, throttle). *)
let parse_array spec =
  let body, thr =
    match String.index_opt spec '%' with
    | None -> (spec, None)
    | Some i -> (String.sub spec 0 i, Some (String.sub spec (i + 1) (String.length spec - i - 1)))
  in
  let item it =
    match String.split_on_char ':' it with
    | [ r ] | [ r; _ ] as l -> (
        let step = match l with [ _; st ] -> int_opt st | _ -> Some 1 in
        match (String.split_on_char '-' r, step) with
        | [ a ], Some _ -> Option.map (fun _ -> 1) (int_opt a)
        | [ a; b ], Some st when st > 0 -> (
            match (int_opt a, int_opt b) with
            | Some a, Some b when b >= a -> Some (((b - a) / st) + 1)
            | _ -> None)
        | _ -> None)
    | _ -> None
  in
  let counts = List.map item (String.split_on_char ',' body) in
  if body = "" || List.mem None counts then None
  else
    let n = List.fold_left (fun acc c -> acc + Option.get c) 0 counts in
    match thr with
    | None -> Some (body, n, None)
    | Some t -> ( match int_opt t with Some k when k > 0 -> Some (body, n, Some k) | _ -> None)

(* A job id the agent names: 123, 123_4, 123_[1-3], 123.batch. Its base
   is what the ledger knows. *)
(* A job selector, strictly: DIGITS, then optionally _DIGITS or
   _[LIST] (digits , - % inside the brackets only), then optionally
   .STEP (letters, digits). Nothing else: scancel and friends split on a
   top-level comma, so "123_4,999" must not pass as job 123. *)
let job_base id =
  let n = String.length id in
  let rec span ok i = if i < n && ok id.[i] then span ok (i + 1) else i in
  let e = span is_digit 0 in
  let step i =
    if i = n then true
    else id.[i] = '.' && i + 1 < n && span alnum_c (i + 1) = n
  in
  let ok =
    e > 0 && e <= 12
    &&
    if e = n then true
    else if id.[e] = '.' then step e
    else if id.[e] <> '_' || e + 1 >= n then false
    else if id.[e + 1] = '[' then
      match String.index_from_opt id (e + 2) ']' with
      | Some j ->
          j > e + 2
          && span (fun c -> is_digit c || c = ',' || c = '-' || c = '%') (e + 2) = j
          && step (j + 1)
      | None -> false
    else
      let d = span is_digit (e + 1) in
      d > e + 1 && step d
  in
  if ok then Some (String.sub id 0 e) else None

let printable ?(max = 200) s =
  String.length s <= max && String.for_all (fun c -> c >= ' ' && c <> '\127') s

let charset ok ?(max = 200) s = s <> "" && String.length s <= max && String.for_all ok s

let alnum c = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || is_digit c

(* --- options ------------------------------------------------------------------------------- *)

type opt = { long : string; short : char option; arg : bool }

let o ?short ?(arg = true) long = { long; short; arg }
let flag ?short long = o ?short ~arg:false long

let sbatch_opts =
  [ o ~short:'J' "job-name"; o ~short:'o' "output"; o ~short:'e' "error"; o ~short:'i' "input";
    o ~short:'D' "chdir"; o ~short:'c' "cpus-per-task"; o ~short:'n' "ntasks";
    o "ntasks-per-node"; o ~short:'N' "nodes"; o "mem"; o "mem-per-cpu";
    o ~short:'t' "time"; o ~short:'p' "partition"; o ~short:'A' "account";
    o ~short:'a' "array"; o "wrap"; flag "parsable"; o "comment";
    o ~short:'d' "dependency"; o "kill-on-invalid-dep"; o "export"; o "open-mode";
    o ~short:'C' "constraint"; o "tmp"; o "signal"; o ~short:'b' "begin";
    flag ~short:'H' "hold"; o "nice"; flag "requeue"; flag "no-requeue";
    flag ~short:'Q' "quiet"; o "time-min"; o ~short:'M' "clusters";
    (* Refused with a reason, below; listed so the shim finds the script. *)
    o "gres"; o ~short:'G' "gpus"; o "gpus-per-node"; o "gpus-per-task"; o "cpus-per-gpu";
    o ~short:'q' "qos"; o "mail-type"; o "mail-user"; flag "exclusive"; flag ~short:'W' "wait";
    o ~short:'w' "nodelist"; o ~short:'x' "exclude"; o "uid"; o "gid"; o "reservation";
    o ~short:'L' "licenses"; o "wckey" ]

let refused =
  [ ("gres", "GPUs are not available to jobs from the cage");
    ("gpus", "GPUs are not available to jobs from the cage");
    ("gpus-per-node", "GPUs are not available to jobs from the cage");
    ("gpus-per-task", "GPUs are not available to jobs from the cage");
    ("cpus-per-gpu", "GPUs are not available to jobs from the cage");
    ("qos", "the QOS is the cluster default");
    ("mail-type", "jobs from the cage send no mail");
    ("mail-user", "jobs from the cage send no mail");
    ("exclusive", "a whole node is more than the CPU budget");
    ("wait", "the broker does not block; poll with squeue or sacct");
    ("nodelist", "node choice is not allowed");
    ("exclude", "node choice is not allowed");
    ("uid", "jobs run as you");
    ("gid", "jobs run as you");
    ("reservation", "reservations are not allowed");
    ("licenses", "licenses are not allowed");
    ("wckey", "wckeys are not allowed");
    ("clusters", "jobs from the cage run on this cluster") ]

let squeue_opts =
  [ flag ~short:'h' "noheader"; o ~short:'o' "format"; o ~short:'O' "Format"; o ~short:'j' "jobs";
    o ~short:'n' "name"; o ~short:'t' "states"; flag "me"; flag ~short:'r' "array";
    flag ~short:'l' "long"; o ~short:'S' "sort"; o ~short:'M' "clusters"; o ~short:'p' "partition";
    o ~short:'u' "user"; o ~short:'A' "account"; flag "json"; flag "yaml"; flag ~short:'a' "all";
    flag "start"; flag ~short:'s' "steps"; flag "noconvert" ]

let sacct_opts =
  [ flag ~short:'X' "allocations"; flag ~short:'P' "parsable2"; flag ~short:'p' "parsable";
    flag ~short:'n' "noheader"; o ~short:'o' "format"; o ~short:'j' "jobs"; o "name";
    o ~short:'S' "starttime"; o ~short:'E' "endtime"; o ~short:'s' "state"; flag ~short:'b' "brief";
    flag ~short:'l' "long"; flag ~short:'D' "duplicates"; o "units"; o ~short:'M' "clusters";
    flag ~short:'L' "allclusters"; flag "json"; flag "yaml"; o "delimiter"; o ~short:'u' "user";
    flag "noconvert"; flag "array" ]

let scancel_opts =
  [ flag ~short:'Q' "quiet"; o ~short:'s' "signal"; flag ~short:'b' "batch"; flag ~short:'f' "full";
    o ~short:'M' "clusters"; o ~short:'n' "name"; o ~short:'t' "state"; flag ~short:'v' "verbose" ]

let opts_of = function
  | "sbatch" -> sbatch_opts
  | "squeue" -> squeue_opts
  | "sacct" -> sacct_opts
  | _ -> scancel_opts

(* getopt_long, minus abbreviations: --long=v, --long v, -x v, -xv,
   bundled flags -Xn. For sbatch the first operand ends the options: it
   is the script, the rest its arguments. *)
let parse_args ~cmd args =
  let spec = opts_of cmd in
  let by_long l = List.find_opt (fun x -> x.long = l) spec in
  let by_short c = List.find_opt (fun x -> x.short = Some c) spec in
  let err fmt = Printf.ksprintf (fun m -> Error m) fmt in
  let rec go acc ops = function
    | [] -> Ok (List.rev acc, List.rev ops, [])
    | "--" :: rest -> Ok (List.rev acc, List.rev ops @ rest, [])
    | a :: rest when String.length a > 2 && String.sub a 0 2 = "--" -> (
        let body = String.sub a 2 (String.length a - 2) in
        let name, inline =
          match String.index_opt body '=' with
          | Some i -> (String.sub body 0 i, Some (String.sub body (i + 1) (String.length body - i - 1)))
          | None -> (body, None)
        in
        match (by_long name, inline, rest) with
        | None, _, _ -> err "%s: option --%s is not allowed from the cage" cmd name
        | Some { arg = false; _ }, Some _, _ -> err "%s: --%s takes no value" cmd name
        | Some { arg = false; _ }, None, _ -> go ((name, None) :: acc) ops rest
        | Some { arg = true; _ }, Some v, _ -> go ((name, Some v) :: acc) ops rest
        | Some { arg = true; _ }, None, v :: rest -> go ((name, Some v) :: acc) ops rest
        | Some { arg = true; _ }, None, [] -> err "%s: --%s needs a value" cmd name)
    | a :: rest when String.length a > 1 && a.[0] = '-' ->
        let n = String.length a in
        let rec shorts i acc =
          if i >= n then go acc ops rest
          else
            match by_short a.[i] with
            | None -> err "%s: option -%c is not allowed from the cage" cmd a.[i]
            | Some { arg = false; long; _ } -> shorts (i + 1) ((long, None) :: acc)
            | Some { arg = true; long; _ } ->
                if i + 1 < n then go ((long, Some (String.sub a (i + 1) (n - i - 1))) :: acc) ops rest
                else (
                  match rest with
                  | v :: rest -> go ((long, Some v) :: acc) ops rest
                  | [] -> err "%s: -%c needs a value" cmd a.[i])
        in
        shorts 1 acc
    | a :: rest when cmd = "sbatch" -> Ok (List.rev acc, [ a ], rest)
    | a :: rest -> go acc (a :: ops) rest
  in
  go [] [] args

(* #SBATCH lines: from the top, until the first line that is neither a
   comment nor blank, as sbatch reads them. Words split on blanks, with
   simple quotes. *)
let split_words line =
  let b = Buffer.create 16 and out = ref [] and q = ref None and any = ref false in
  String.iter
    (fun c ->
      match (!q, c) with
      | None, (' ' | '\t') ->
          if !any then (out := Buffer.contents b :: !out; Buffer.clear b; any := false)
      | None, ('"' | '\'') -> q := Some c; any := true
      | Some q', c when c = q' -> q := None
      | _, c -> Buffer.add_char b c; any := true)
    line;
  if !any then out := Buffer.contents b :: !out;
  List.rev !out

let directives script =
  let lines = String.split_on_char '\n' script in
  let lines = match lines with _shebang :: r -> r | [] -> [] in
  let rec go acc = function
    | [] -> List.rev acc
    | l :: r ->
        let t = String.trim l in
        if t = "" then go acc r
        else if String.length t >= 7 && String.sub t 0 7 = "#SBATCH" then
          let rest = String.sub t 7 (String.length t - 7) in
          let rest = match String.index_opt rest '#' with Some i when i > 0 -> String.sub rest 0 i | _ -> rest in
          go (List.rev_append (split_words rest) acc) r
        else if t.[0] = '#' then go acc r
        else List.rev acc
  in
  go [] lines

(* --- the ledger: jobs this session submitted ------------------------------------------------ *)

(* History only, for sacct, scancel and dependencies on finished jobs.
   What is running is never taken from here: see [usage]. *)
type entry = { id : string; name : string; at : float }

let ledger_keep = 1000

let ledger_of_json j =
  let open Yojson.Safe.Util in
  try
    j |> member "jobs" |> to_list
    |> List.map (fun e ->
           { id = e |> member "id" |> to_string; name = e |> member "name" |> to_string;
             at = e |> member "at" |> to_number })
  with _ -> []

let ledger_to_json l =
  `Assoc
    [ "v", `Int version;
      "jobs",
      `List (List.map (fun e -> `Assoc [ "id", `String e.id; "name", `String e.name; "at", `Float e.at ]) l) ]

(* Entries older than 30 days are dropped: Slurm reuses job ids only
   after wrapping, far later, but history should not name a stranger's job. *)
let history_days = 30.

let load_ledger ~s =
  let now = Unix.gettimeofday () in
  (match Util.read_file_opt (ledger_file ~s) with
   | Some t -> ( try ledger_of_json (Yojson.Safe.from_string t) with _ -> [])
   | None -> [])
  |> List.filter (fun e -> now -. e.at < history_days *. 86400.)

let save_ledger ~s l =
  let l = List.filteri (fun i _ -> i < ledger_keep) l in
  let tmp = ledger_file ~s ^ ".tmp" in
  Util.write_file ~perm:0o600 tmp (Yojson.Safe.to_string (ledger_to_json l));
  Unix.rename tmp (ledger_file ~s)

(* --- what the cage's jobs hold ---------------------------------------------------------------- *)

(* A live job is the cage's when its batch script is a batch.sh in this
   session's jobs dir: only the broker writes there, and Slurm keeps the
   path for the job's life (requeues included). So the count survives a
   broker crash between sbatch and the ledger, a lost ledger, and Slurm
   raising a job's CPUs (for its memory request): %C is what Slurm
   gives it. One line per job or pending array record, from
     squeue -a -h -u USER -o "%F|%C|%o"
   Returns (job base, CPUs per task, job dir). *)
let parse_live ~jobs_dir out =
  let prefix = jobs_dir ^ "/" in
  let pl = String.length prefix in
  String.split_on_char '\n' out
  |> List.filter_map (fun l ->
         match String.split_on_char '|' l with
         | base :: cpus :: (_ :: _ as rest) -> (
             let cmd = String.concat "|" rest |> String.trim in
             let n = String.length cmd in
             match (int_opt (String.trim cpus), job_base (String.trim base)) with
             | Some c, Some b
               when n > pl + 9
                    && String.sub cmd 0 pl = prefix
                    && String.sub cmd (n - 9) 9 = "/batch.sh"
                    && not (String.contains (String.sub cmd pl (n - pl - 9)) '/') ->
                 Some (b, c, String.sub cmd 0 (n - 9))
             | _ -> None)
         | _ -> None)

(* CPUs each live job holds at most at once: the most CPUs per task Slurm
   gives any of its records, times its tasks at once ([at_once], from
   the job dir; 1 for a plain job). *)
let usage ~at_once live =
  let bases = List.sort_uniq compare (List.map (fun (b, _, _) -> b) live) in
  List.fold_left
    (fun acc b ->
      Result.bind acc (fun acc ->
          let mine = List.filter (fun (b', _, _) -> b' = b) live in
          let cpus = List.fold_left (fun m (_, c, _) -> max m c) 0 mine in
          let _, _, dir = List.hd mine in
          match at_once dir with
          | Some k when k > 0 -> Ok ((b, cpus * k) :: acc)
          | _ -> Error (Printf.sprintf "job %s: its tasks-at-once file is missing or bad (%s)" b dir)))
    (Ok []) bases
  |> Result.map List.rev

let total u = List.fold_left (fun acc (_, c) -> acc + c) 0 u

(* --- sbatch: the plan -------------------------------------------------------------------- *)

type plan = {
  sbatch_args : string list; (* every option sbatch gets, before the batch script *)
  cpus : int;
  at_once : int;
  cost : int;
  job_name : string;
  script : string;
  script_args : string list;
  cage_cwd : string;
  out : string option;
  err : string option;
  input : string option;
  append : bool;
  parsable : bool;
  quiet : bool;
}

let ( let* ) = Result.bind

(* [cwd]: the cage directory sbatch ran in. [script]: the script's text
   (None: --wrap). *)
let plan (c : config) ~known ~cwd ~args ~script =
  let err fmt = Printf.ksprintf (fun m -> Error m) fmt in
  let* opts, ops, script_args = parse_args ~cmd:"sbatch" args in
  let* () =
    match List.find_opt (fun (k, _) -> List.mem_assoc k refused) opts with
    | Some (k, _) -> err "sbatch: --%s is not allowed from the cage: %s" k (List.assoc k refused)
    | None -> Ok ()
  in
  let wrap = List.assoc_opt "wrap" opts |> Option.join in
  let* script, script_name =
    match (wrap, script, ops) with
    | Some w, _, [] ->
        Ok ("#!/bin/sh\n# This script was created by sbatch --wrap.\n\n" ^ w ^ "\n", "wrap")
    | Some _, _, _ :: _ -> err "sbatch: --wrap and a script file both given"
    | None, Some text, ops ->
        Ok (text, match ops with p :: _ -> Filename.basename p | [] -> "sbatch")
    | None, None, _ -> err "sbatch: no batch script"
  in
  let* () =
    if String.length script >= 2 && String.sub script 0 2 = "#!" then Ok ()
    else
      err
        "sbatch: error: This does not look like a batch script.  The first\n\
         sbatch: error: line must start with #! followed by the path to an interpreter."
  in
  (* #SBATCH lines first, the command line after: later ones win. *)
  let* dopts =
    if wrap <> None then Ok []
    else
      match parse_args ~cmd:"sbatch" (directives script) with
      | Ok (o, [], _) -> Ok o
      | Ok (_, _ :: _, _) -> err "sbatch: a #SBATCH line has a stray word"
      | Error e -> Error ("#SBATCH line: " ^ e)
  in
  let* () =
    match List.find_opt (fun (k, _) -> List.mem_assoc k refused) dopts with
    | Some (k, _) -> err "sbatch: #SBATCH --%s is not allowed from the cage: %s" k (List.assoc k refused)
    | None -> Ok ()
  in
  let all = dopts @ opts in
  let last k = List.fold_left (fun acc (k', v) -> if k' = k then Some v else acc) None all in
  let value k = Option.join (last k) in
  let has k = last k <> None in
  let pos_int k ~default =
    match value k with
    | None -> Ok default
    | Some v -> ( match int_opt v with Some n when n > 0 -> Ok n | _ -> err "sbatch: --%s=%s: a positive number" k v)
  in
  let* cpt = pos_int "cpus-per-task" ~default:1 in
  let* ntpn = pos_int "ntasks-per-node" ~default:1 in
  let* ntasks = pos_int "ntasks" ~default:ntpn in
  let* () =
    match value "nodes" with
    | None | Some ("1" | "1-1") -> Ok ()
    | Some v -> err "sbatch: --nodes=%s: jobs from the cage run on one node" v
  in
  let cpus = cpt * ntasks in
  let* time =
    match value "time" with
    | None -> Ok c.max_time
    | Some t -> (
        match parse_time t with
        | Some s when s > 0 && s <= c.max_time -> Ok s
        | Some _ -> err "sbatch: --time=%s: the limit for jobs from the cage is %s" t (show_time c.max_time)
        | None -> err "sbatch: --time=%s: not a time (minutes, H:M:S or D-H:M:S)" t)
  in
  let* time_min =
    match value "time-min" with
    | None -> Ok None
    | Some t -> (
        match parse_time t with
        | Some s when s > 0 && s <= time -> Ok (Some t)
        | _ -> err "sbatch: --time-min=%s: a time no longer than --time" t)
  in
  let* partition =
    match (value "partition", c.partitions) with
    | None, [] -> Ok None
    | None, p :: _ -> Ok (Some p)
    | Some p, [] -> err "sbatch: --partition=%s: jobs from the cage use the cluster's default partition" p
    | Some p, ps ->
        if List.mem p ps then Ok (Some p)
        else err "sbatch: --partition=%s: allowed: %s" p (String.concat ", " ps)
  in
  let* () =
    match (value "account", c.account) with
    | None, _ -> Ok ()
    | Some a, Some a' when a = a' -> Ok ()
    | Some a, Some a' -> err "sbatch: --account=%s: jobs from the cage are charged to %s" a a'
    | Some a, None -> err "sbatch: --account=%s: jobs from the cage use your default account" a
  in
  let* array, tasks =
    match value "array" with
    | None -> Ok (None, 1)
    | Some spec -> (
        match parse_array spec with
        | None -> err "sbatch: --array=%s: not an array spec (e.g. 0-99, 1,3,5-9:2, 0-99%%2)" spec
        | Some (body, n, thr) ->
            let k = match thr with Some k -> min k c.array_throttle | None -> c.array_throttle in
            Ok (Some (Printf.sprintf "%s%%%d" body k), min n k))
  in
  let cost = cpus * tasks in
  let in_ledger id = List.mem id known in
  let* dependency =
    match value "dependency" with
    | None -> Ok None
    | Some d when String.length d >= 9 && String.sub d 0 9 = "singleton" ->
        err "sbatch: --dependency=singleton: it would wait on your other jobs of that name too; name the jobs instead (afterany:ID)"
    | Some d ->
        let types = [ "after"; "afterany"; "afterok"; "afternotok"; "aftercorr" ] in
        let sep = if String.contains d '?' then '?' else ',' in
        let check part =
          match String.split_on_char ':' part with
          | t :: (_ :: _ as ids) when List.mem t types ->
              List.for_all
                (fun i ->
                  let i = match String.index_opt i '+' with Some k -> String.sub i 0 k | None -> i in
                  match job_base i with Some b -> in_ledger b | None -> false)
                ids
          | _ -> false
        in
        if String.split_on_char sep d |> List.for_all check then Ok (Some d)
        else err "sbatch: --dependency=%s: only on jobs this cage submitted (after, afterany, afterok, afternotok, aftercorr)" d
  in
  let check k ok what =
    match value k with
    | None -> Ok None
    | Some v when ok v -> Ok (Some v)
    | Some v -> err "sbatch: --%s=%s: %s" k v what
  in
  let size v =
    let n = String.length v in
    n > 0 && n <= 16
    && String.for_all is_digit (String.sub v 0 (n - 1))
    && (is_digit v.[n - 1] || String.contains "KMGTkmgt" v.[n - 1])
  in
  let* mem = check "mem" size "a size, e.g. 4G or 4000M" in
  let* mem_per_cpu = check "mem-per-cpu" size "a size, e.g. 4G or 4000M" in
  let* tmp = check "tmp" size "a size, e.g. 10G" in
  let* constraint_ =
    check "constraint" (charset (fun c -> alnum c || String.contains "_&|,()[]*!:.-" c)) "a node feature list"
  in
  let* signal = check "signal" (charset (fun c -> alnum c || c = '@' || c = ':')) "e.g. B:USR1@60" in
  let* begin_ = check "begin" (charset (fun c -> alnum c || c = ':' || c = '+' || c = '-')) "a time, e.g. now+1hour" in
  let* nice = check "nice" all_digits "0 or more" in
  let* comment = check "comment" (printable ~max:1000) "printable, at most 1000 characters" in
  let* kill_dep = check "kill-on-invalid-dep" (fun v -> v = "yes" || v = "no") "yes or no" in
  let* open_mode = check "open-mode" (fun v -> v = "append" || v = "truncate") "append or truncate" in
  let* _export =
    check "export" (fun v -> List.mem (String.uppercase_ascii v) [ "ALL"; "NONE"; "NIL" ])
      "ALL or NONE (the job's environment is the cage's login profile)"
  in
  let path_ok v = v <> "" && printable ~max:4096 v in
  let* out = check "output" path_ok "a path in the cage" in
  let* errf = check "error" path_ok "a path in the cage" in
  let* input = check "input" path_ok "a path in the cage" in
  let* chdir = check "chdir" path_ok "a directory in the cage" in
  let* job_name = check "job-name" (fun v -> v <> "" && printable ~max:200 v) "printable, at most 200 characters" in
  let* () = if List.for_all (printable ~max:65536) script_args then Ok () else err "sbatch: a script argument is not printable" in
  let cage_cwd =
    match chdir with
    | None -> cwd
    | Some d when d.[0] = '/' -> d
    | Some d -> Filename.concat cwd d
  in
  let job_name = Option.value job_name ~default:script_name in
  let kv k v = Printf.sprintf "--%s=%s" k v in
  let opt k v = Option.to_list (Option.map (kv k) v) in
  let sbatch_args =
    [ kv "job-name" job_name; kv "cpus-per-task" (string_of_int cpt); kv "ntasks" (string_of_int ntasks);
      "--nodes=1"; kv "time" (show_time time) ]
    @ opt "partition" partition @ opt "account" c.account @ opt "array" array
    @ opt "mem" mem @ opt "mem-per-cpu" mem_per_cpu @ opt "tmp" tmp @ opt "constraint" constraint_
    @ opt "signal" signal @ opt "begin" begin_ @ opt "nice" nice @ opt "comment" comment
    @ opt "dependency" dependency @ opt "kill-on-invalid-dep" kill_dep @ opt "time-min" time_min
    @ (if has "hold" then [ "--hold" ] else [])
    @ (if has "requeue" then [ "--requeue" ] else [])
    @ (if has "no-requeue" then [ "--no-requeue" ] else [])
  in
  Ok
    { sbatch_args; cpus; at_once = tasks; cost; job_name; script; script_args; cage_cwd; out; err = errf; input;
      append = open_mode = Some "append"; parsable = has "parsable"; quiet = has "quiet" }

let over_budget (c : config) ~used (p : plan) =
  if p.cost > c.max_cpus || used + p.cost > c.max_cpus then
    Some
      (Printf.sprintf
         "sbatch: refused by corral: this job needs %d CPUs (%d per task%s), and this cage's running \
          and queued jobs already hold %d of the %d it may use. Ask your human before going over, or \
          wait for jobs to finish (squeue)."
         p.cost p.cpus
         (if p.cost > p.cpus then Printf.sprintf ", %d array tasks at once" (p.cost / p.cpus) else "")
         used c.max_cpus)
  else None

(* --- the job's files ----------------------------------------------------------------------- *)

let q = Filename.quote

(* What sbatch submits: the job's cage-side settings as plain variables
   (run-job.sh hands them to the image itself, after the job's proxy is
   up, and with --no-eval: Apptainer would otherwise expand $(...) in
   APPTAINERENV_* values), then the runner. *)
let batch_script ~runner ~jobdir (p : plan) =
  let env k v = Printf.sprintf "export %s=%s\n" k (q v) in
  String.concat ""
    ([ "#!/bin/bash\n";
       "# A job an agent submitted from a corral cage; it runs in the cage's image.\n";
       env "CORRAL_JOB_CWD" p.cage_cwd ]
    @ List.map (fun (k, v) -> match v with Some v -> env k v | None -> "")
        [ ("CORRAL_JOB_OUT", p.out); ("CORRAL_JOB_ERR", p.err); ("CORRAL_JOB_IN", p.input) ]
    @ [ env "CORRAL_JOB_APPEND" (if p.append then "1" else "0");
        Printf.sprintf "exec /bin/bash %s %s%s\n" (q runner) (q jobdir)
          (String.concat "" (List.map (fun a -> " " ^ q a) p.script_args)) ])

(* --- requests ------------------------------------------------------------------------------ *)

type request = { cmd : string; cwd : string; args : string list; script : string option }

let max_request = 2 * 1024 * 1024
let max_args = 512

(* Framing (LC_ALL=C in the shim, so lengths are bytes):
     corral-slurm 1\n
     KEY LEN\n<LEN bytes>\n      for KEY in cmd, cwd, arg (repeated), script
     end\n *)
let decode text =
  let n = String.length text in
  let err e = Error e in
  let line_at i =
    match String.index_from_opt text i '\n' with
    | Some j -> Some (String.sub text i (j - i), j + 1)
    | None -> None
  in
  match line_at 0 with
  | Some (h, i) when h = "corral-slurm " ^ string_of_int version ->
      let rec go i acc =
        match line_at i with
        | Some ("end", _) -> Ok (List.rev acc)
        | Some (l, j) -> (
            match String.split_on_char ' ' l with
            | [ k; len ] -> (
                match int_opt len with
                | Some len when j + len < n && text.[j + len] = '\n' ->
                    go (j + len + 1) ((k, String.sub text j len) :: acc)
                | _ -> err "bad field length")
            | _ -> err "bad field")
        | None -> err "truncated"
      in
      let* fields = go i [] in
      let one k = match List.filter (fun (k', _) -> k' = k) fields with [ (_, v) ] -> Some v | _ -> None in
      let args = List.filter_map (fun (k, v) -> if k = "arg" then Some v else None) fields in
      let* () =
        if List.for_all (fun (k, _) -> List.mem k [ "cmd"; "cwd"; "arg"; "script" ]) fields then Ok ()
        else err "unknown field"
      in
      let* cmd = match one "cmd" with Some c when List.mem c commands -> Ok c | _ -> err "bad cmd" in
      let* cwd =
        match one "cwd" with
        | Some d when d <> "" && d.[0] = '/' && printable ~max:4096 d -> Ok d
        | _ -> err "bad cwd"
      in
      if List.length args > max_args then err "too many arguments"
      else if List.exists (fun a -> String.contains a '\000') args then err "NUL in an argument"
      else Ok { cmd; cwd; args; script = one "script" }
  | _ -> err "not a corral-slurm request"

let encode_reply ~rc ~out ~err =
  Printf.sprintf "corral-slurm %d %d %d %d\n%s%s" version rc (String.length out) (String.length err) out err

let id_of_file name =
  if Filename.check_suffix name ".req" then
    let id = Filename.chop_suffix name ".req" in
    if Panes.is_id id then Some id else None
  else None

(* --- running the real commands ------------------------------------------------------------- *)

(* The broker runs inside the cage's own job: drop what Slurm set for it
   (SLURM_*, SBATCH_*, ...), so the commands act as if run at a login
   shell. SLURM_CONF stays. *)
let clean_env () =
  Unix.environment () |> Array.to_list
  |> List.filter (fun kv ->
         let k = match String.index_opt kv '=' with Some i -> String.sub kv 0 i | None -> kv in
         k = "SLURM_CONF"
         || not
              (List.exists
                 (fun p -> String.length k >= String.length p && String.sub k 0 (String.length p) = p)
                 [ "SLURM_"; "SBATCH_"; "SQUEUE_"; "SACCT_"; "SCANCEL_"; "SALLOC_"; "SRUN_" ]))
  |> Array.of_list

let max_output = 4 * 1024 * 1024

(* argv under `timeout 60`, stdout and stderr captured apart. *)
let run ?(exact = false) ~tmp argv =
  let out_f = tmp ^ ".out" and err_f = tmp ^ ".err" in
  let open_w f = Unix.openfile f [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_TRUNC; Unix.O_CLOEXEC ] 0o600 in
  let fo = open_w out_f and fe = open_w err_f in
  let null = Unix.openfile "/dev/null" [ Unix.O_RDONLY; Unix.O_CLOEXEC ] 0 in
  let argv = Array.of_list ("timeout" :: "60" :: argv) in
  let rc =
    match Unix.create_process_env "timeout" argv (clean_env ()) null fo fe with
    | pid -> (
        match snd (Unix.waitpid [] pid) with Unix.WEXITED c -> c | _ -> 1)
    | exception Unix.Unix_error (e, _, _) -> Printf.eprintf "run: %s\n%!" (Unix.error_message e); 127
  in
  List.iter Unix.close [ fo; fe; null ];
  (* At most max_output bytes; a read failure is a failure, not "". *)
  let read f =
    let r =
      match open_in_bin f with
      | ic ->
          Fun.protect ~finally:(fun () -> close_in_noerr ic) (fun () ->
              let len = in_channel_length ic in
              let t = really_input_string ic (min len max_output) in
              if len > max_output && exact then Error "output over 4 MiB"
              else Ok (if len > max_output then t ^ "\n[corral: output cut at 4 MiB]\n" else t))
      | exception Sys_error e -> Error e
    in
    (try Unix.unlink f with Unix.Unix_error _ -> ());
    r
  in
  match (read out_f, read err_f) with
  | Ok o, Ok e -> (rc, o, e)
  | Error e, _ | _, Error e -> (1, "", "corral: could not read the command's output: " ^ e ^ "\n")

let user () = try (Unix.getpwuid (Unix.getuid ())).pw_name with Not_found -> string_of_int (Unix.getuid ())

(* The cage's live jobs: (base, CPUs per task, job dir). All partitions
   (-a: hidden ones too) and all states squeue still lists. *)
let live ~s ~tmp =
  match run ~exact:true ~tmp [ "squeue"; "-a"; "-h"; "-u"; user (); "-o"; "%F|%C|%o" ] with
  | 0, out, _ -> Ok (parse_live ~jobs_dir:(jobs_dir ~s) out)
  | _, _, e -> Error (String.trim e)

let at_once dir =
  match Util.read_file_opt (dir ^ "/at_once") with
  | Some t -> int_opt (String.trim t)
  | None -> None

(* --- handling one request -------------------------------------------------------------------- *)

let opt_words opts =
  List.map (fun (k, v) -> match v with Some v -> Printf.sprintf "--%s=%s" k v | None -> "--" ^ k) opts

let take_jobs opts =
  let jobs, rest = List.partition (fun (k, _) -> k = "jobs") opts in
  let ids =
    List.concat_map (fun (_, v) -> match v with Some v -> String.split_on_char ',' v | None -> []) jobs
    |> List.map String.trim |> List.filter (( <> ) "")
  in
  (rest, if jobs = [] then None else Some ids)

let new_jobdir ~s =
  let rec go k =
    let d = Printf.sprintf "%s/%.0f-%d" (jobs_dir ~s) (Unix.gettimeofday () *. 1000.) (Random.bits () land 0xffff) in
    match Unix.mkdir d 0o700 with
    | () -> d
    | exception Unix.Unix_error (Unix.EEXIST, _, _) when k > 0 -> go (k - 1)
  in
  go 5

let handle ~s (c : config) ~tmp (r : request) =
  let fail e = (1, "", e ^ "\n") in
  let ledger = load_ledger ~s in
  let history = List.map (fun e -> e.id) ledger in
  match (live ~s ~tmp, r.cmd) with
  | Error e, _ -> fail (Printf.sprintf "%s: corral: squeue failed, so this cage's jobs cannot be checked: %s" r.cmd e)
  | Ok lv, "sbatch" -> (
      let bases = List.sort_uniq compare (List.map (fun (b, _, _) -> b) lv) in
      match (plan c ~known:(bases @ history) ~cwd:r.cwd ~args:r.args ~script:r.script, usage ~at_once lv) with
      | Error e, _ -> fail e
      | _, Error e -> fail ("sbatch: refused by corral: " ^ e)
      | Ok p, Ok u -> (
          match over_budget c ~used:(total u) p with
          | Some e -> fail e
          | None -> (
              (* The job dir, with what accounting needs, before sbatch:
                 a job Slurm takes is counted even if we die right after. *)
              let jobdir = new_jobdir ~s in
              Util.write_file ~perm:0o600 (jobdir ^ "/at_once") (string_of_int p.at_once ^ "\n");
              Util.write_file ~perm:0o700 (jobdir ^ "/script") p.script;
              let batch = jobdir ^ "/batch.sh" in
              Util.write_file ~perm:0o700 batch (batch_script ~runner:c.runner ~jobdir p);
              let arr = List.exists (fun a -> String.length a > 8 && String.sub a 0 8 = "--array=") p.sbatch_args in
              let host_out = jobdir ^ if arr then "/slurm-%A_%a.out" else "/slurm-%j.out" in
              (* Submitted held: it starts only once the check below has
                 seen what Slurm gave it (more CPUs than asked, for its
                 memory) and the whole cage is still within the budget.
                 Anything uncertain leaves it held, and counted. *)
              let argv =
                [ "sbatch"; "--parsable"; "--hold"; "--chdir=" ^ jobdir; "--output=" ^ host_out ]
                @ p.sbatch_args @ [ batch ]
              in
              match run ~tmp argv with
              | 0, out, e -> (
                  match job_base (String.trim out) with
                  | Some id when id = String.trim out -> (
                      (try save_ledger ~s ({ id; name = p.job_name; at = Unix.gettimeofday () } :: ledger)
                       with ex -> Printf.eprintf "ledger: %s\n%!" (Printexc.to_string ex));
                      (try Util.write_file ~perm:0o600 (jobdir ^ "/job.id") (id ^ "\n") with _ -> ());
                      let cancel why =
                        let rc, _, ce = run ~tmp [ "scancel"; id ] in
                        fail
                          (if rc = 0 then Printf.sprintf "sbatch: refused by corral: %s; job %s is cancelled." why id
                           else
                             Printf.sprintf
                               "sbatch: refused by corral: %s; job %s is held and could not be cancelled (%s): scancel it."
                               why id (String.trim ce))
                      in
                      let check =
                        match live ~s ~tmp with
                        | Error e -> Error ("squeue failed after submitting: " ^ e)
                        | Ok lv' -> (
                            if not (List.exists (fun (b, _, _) -> b = id) lv') then
                              Error "squeue does not list the new job"
                            else
                              match usage ~at_once lv' with
                              | Error e -> Error e
                              | Ok u' -> Ok (Option.value ~default:p.cost (List.assoc_opt id u'), total u'))
                      in
                      match check with
                      | Error why -> cancel ("the budget could not be checked: " ^ why)
                      | Ok (mine, all) when all > c.max_cpus ->
                          cancel
                            (Printf.sprintf
                               "Slurm gives this job %d CPUs (asked: %d; more usually means its memory per CPU), \
                                and the cage's jobs would hold %d of the %d it may use. Ask your human, or ask \
                                for less memory per CPU"
                               mine p.cost all c.max_cpus)
                      | Ok _ -> (
                          let released =
                            if List.mem "--hold" p.sbatch_args then Ok ()
                            else
                              match run ~tmp [ "scontrol"; "release"; id ] with
                              | 0, _, _ -> Ok ()
                              | _, _, re -> Error (String.trim re)
                          in
                          match released with
                          | Error re ->
                              (1, "",
                               Printf.sprintf
                                 "sbatch: corral submitted job %s but could not release it (%s); it stays held: scancel it and try again.\n"
                                 id re)
                          | Ok () ->
                              let out =
                                if p.parsable then id ^ "\n"
                                else if p.quiet then ""
                                else Printf.sprintf "Submitted batch job %s\n" id
                              in
                              (0, out, e)))
                  | _ -> (1, "", "sbatch: corral could not read the job id: " ^ out ^ e))
              | rc, out, e -> (rc, out, e))))
  | Ok lv, (("squeue" | "sacct") as cmd) -> (
      match parse_args ~cmd r.args with
      | Error e -> fail e
      | Ok (_, _ :: _, _) -> fail (cmd ^ ": takes no operands")
      | Ok (opts, [], _) -> (
          (* Cluster selectors are dropped: the cage's jobs are all here. *)
          let opts = List.filter (fun (k, _) -> k <> "clusters" && k <> "allclusters") opts in
          let opts, asked = take_jobs opts in
          let bases = List.sort_uniq compare (List.map (fun (b, _, _) -> b) lv) in
          let ours = if cmd = "sacct" then List.sort_uniq compare (bases @ history) else bases in
          let ids =
            match asked with
            | None -> ours
            | Some a -> List.filter (fun i -> match job_base i with Some b -> List.mem b ours | None -> false) a
          in
          match ids with
          | [] -> (0, "", "")
          | ids -> run ~tmp ([ cmd ] @ opt_words opts @ [ "--jobs=" ^ String.concat "," ids ])))
  | Ok lv, _ -> (
      match parse_args ~cmd:"scancel" r.args with
      | Error e -> fail e
      | Ok (opts, ops, _) -> (
          let opts = List.filter (fun (k, _) -> k <> "clusters") opts in
          (* Only live jobs can be cancelled, and only the cage's. *)
          let ours = List.sort_uniq compare (List.map (fun (b, _, _) -> b) lv) in
          let named, opts = List.partition (fun (k, _) -> k = "name") opts in
          let by_name =
            List.concat_map
              (fun (_, v) -> List.filter_map (fun e -> if Some e.name = v && List.mem e.id ours then Some e.id else None) ledger)
              named
          in
          let bad = List.filter (fun i -> match job_base i with Some b -> not (List.mem b ours) | None -> true) ops in
          match (bad, ops @ by_name) with
          | b :: _, _ -> fail (Printf.sprintf "scancel: refused by corral: %s is not a live job this cage submitted" b)
          | [], [] -> if named <> [] then (0, "", "") else fail "scancel: error: No job identification provided"
          | [], ids -> run ~tmp ([ "scancel" ] @ opt_words opts @ ids)))

(* --- the broker ------------------------------------------------------------------------------ *)

let log fmt =
  Printf.ksprintf
    (fun m ->
      let t = Unix.localtime (Unix.time ()) in
      Printf.eprintf "%02d:%02d:%02d %s\n%!" t.tm_hour t.tm_min t.tm_sec m)
    fmt

let take_lock ~s =
  let fd = Unix.openfile (lock_file ~s) [ Unix.O_RDWR; Unix.O_CREAT; Unix.O_CLOEXEC ] 0o600 in
  match Unix.lockf fd Unix.F_TLOCK 0 with
  | () -> Some fd
  | exception Unix.Unix_error ((Unix.EAGAIN | Unix.EACCES), _, _) -> Unix.close fd; None

let max_age = 120.

let broker ~s =
  Random.self_init ();
  List.iter (fun d -> Util.mkdir_p ~perm:0o700 d) (host_dirs ~s);
  (match take_lock ~s with Some _ -> () | None -> log "another broker holds %s" (lock_file ~s); exit 0);
  let c =
    match Option.map (fun t -> config_of_json (Yojson.Safe.from_string t)) (Util.read_file_opt (config_file ~s)) with
    | Some (Ok c) -> c
    | Some (Error e) -> log "bad %s: %s" (config_file ~s) e; exit 2
    | None -> log "no %s" (config_file ~s); exit 2
  in
  log "slurm broker v%d: up to %d CPUs, arrays %%%d, account %s, partitions %s, time %s" version c.max_cpus
    c.array_throttle (Option.value c.account ~default:"(default)")
    (if c.partitions = [] then "(default)" else String.concat "," c.partitions)
    (show_time c.max_time);
  let work = work_dir ~s in
  let tmp = Filename.concat work "run" in
  let pending () = List.filter_map id_of_file (try Array.to_list (Sys.readdir (req_dir ~s)) with Sys_error _ -> []) in
  let seen : (string, float) Hashtbl.t = Hashtbl.create 64 in
  let serve () =
    List.iter
      (fun id ->
        let claimed = Filename.concat work ("req-" ^ id) in
        match Unix.rename (Filename.concat (req_dir ~s) (id ^ ".req")) claimed with
        | exception Unix.Unix_error _ -> ()
        | () ->
            let rc, out, err =
              if Hashtbl.mem seen id then (1, "", "corral: request id already used\n")
              else
                match Panes.read_untrusted ~max_age ~max:max_request claimed with
                | Error e -> (1, "", "corral: bad request: " ^ e ^ "\n")
                | Ok text -> (
                    match decode text with
                    | Error e -> (1, "", "corral: bad request: " ^ e ^ "\n")
                    | Ok r -> (
                        Hashtbl.replace seen id (Unix.gettimeofday ());
                        log "%s %s" r.cmd (String.concat " " (List.map q r.args));
                        try
                          let (rc, _, e) as res = handle ~s c ~tmp r in
                          if rc <> 0 then log "  -> %d %s" rc (String.trim e);
                          res
                        with e -> (1, "", "corral: broker error: " ^ Printexc.to_string e ^ "\n")))
            in
            (try Unix.unlink claimed with Unix.Unix_error _ -> ());
            try Panes.publish ~work ~dir:(rep_dir ~s) ~name:(id ^ ".rep") (encode_reply ~rc ~out ~err)
            with e -> log "reply %s: %s" id (Printexc.to_string e))
      (List.sort compare (pending ()))
  in
  let sweep () =
    let now = Unix.gettimeofday () in
    Hashtbl.filter_map_inplace (fun _ t -> if now -. t > 600. then None else Some t) seen;
    List.iter
      (fun n ->
        if Filename.check_suffix n ".rep" then
          let p = Filename.concat (rep_dir ~s) n in
          match Unix.lstat p with
          | st when now -. st.st_mtime > 600. -> (try Unix.unlink p with Unix.Unix_error _ -> ())
          | _ -> ()
          | exception Unix.Unix_error _ -> ())
      (try Array.to_list (Sys.readdir (rep_dir ~s)) with Sys_error _ -> [])
  in
  let alive () = Panes.publish ~work ~dir:(rep_dir ~s) ~name:alive_name (Printf.sprintf "%.0f" (Unix.gettimeofday ())) in
  let stop = ref false in
  Sys.set_signal Sys.sigterm (Sys.Signal_handle (fun _ -> stop := true));
  Sys.set_signal Sys.sigint (Sys.Signal_handle (fun _ -> stop := true));
  Sys.set_signal Sys.sighup Sys.Signal_ignore;
  let tick = ref 0 in
  while not !stop do
    (try
       if !tick mod 25 = 0 then alive ();
       serve ();
       if !tick mod 1500 = 1499 then sweep ()
     with e -> log "error: %s" (Printexc.to_string e));
    incr tick;
    if not !stop then try Unix.sleepf 0.2 with Unix.Unix_error (Unix.EINTR, _, _) -> ()
  done;
  (try Unix.unlink (Filename.concat (rep_dir ~s) alive_name) with Unix.Unix_error _ -> ());
  log "slurm broker: stopped"

(* --- the shims: /etc/corral/bin/{sbatch,squeue,scancel,sacct} ---------------------------------- *)

(* The options that take a value, so the shim knows which word is the
   script (it sends the script's text; the broker cannot read the cage). *)
let value_opts =
  List.filter (fun x -> x.arg) sbatch_opts

let shim_script =
  let longs = String.concat "|" (List.map (fun x -> "--" ^ x.long) value_opts) in
  let shorts =
    String.concat "" (List.filter_map (fun x -> Option.map (String.make 1) x.short) value_opts)
  in
  {|#!/bin/bash
# sbatch, squeue, scancel and sacct in a corral cage: each asks the
# Slurm broker outside (docs/dev/slurm.md), which checks the request
# against the policy's limits, runs the real command, and runs every job
# inside this cage's image. Generated by corral; do not edit.
export LC_ALL=C
set -uo pipefail
cmd=$(basename "$0")
D=${CORRAL_SLURM_DIR:-|} ^ cage_dir ^ {|}
V=|} ^ string_of_int version ^ {|
die() { echo "$cmd: corral: $*" >&2; exit 1; }
[ -d "$D/req" ] || die "no Slurm broker for this cage (apptainer.slurm.submit.enable is off?)"
args=("$@")
script=
if [ "$cmd" = sbatch ]; then
  i=0; n=${#args[@]}; wrap=0
  while [ "$i" -lt "$n" ]; do
    a=${args[$i]}
    case $a in
      --) i=$((i + 1)); break ;;
      --wrap|--wrap=*) wrap=1; [ "$a" = --wrap ] && i=$((i + 1)) ;;
      --*=*) ;;
      |} ^ longs ^ {|) i=$((i + 1)) ;;
      --*) ;;
      -[|} ^ shorts ^ {|]) i=$((i + 1)) ;;
      -?*) ;;
      *) break ;;
    esac
    i=$((i + 1))
  done
  tmp=
  if [ "$i" -lt "$n" ] && [ "${args[$i]}" != /dev/stdin ] && [ "${args[$i]}" != - ]; then
    script=${args[$i]}
    [ -f "$script" ] && [ -r "$script" ] || die "cannot read batch script $script"
  elif [ "$wrap" = 0 ]; then
    tmp=$(mktemp) || die "mktemp failed"
    cat > "$tmp"; script=$tmp
  fi
fi
id="$(date +%s%N)-$RANDOM$RANDOM"
req="$D/req/.$id.tmp"
field() { printf '%s %d\n%s\n' "$1" "${#2}" "$2"; }
{
  printf 'corral-slurm %d\n' "$V"
  field cmd "$cmd"
  field cwd "$PWD"
  for a in "${args[@]}"; do field arg "$a"; done
  if [ -n "$script" ]; then
    printf 'script %d\n' "$(wc -c < "$script")"; cat "$script"; printf '\n'
  fi
  printf 'end\n'
} > "$req" || die "cannot write the request"
[ -n "${tmp:-}" ] && rm -f "$tmp"
mv "$req" "$D/req/$id.req" || die "cannot post the request"
rep="$D/rep/$id.rep"
for _ in $(seq 1500); do
  [ -f "$rep" ] && break
  sleep 0.2
done
if [ ! -f "$rep" ]; then
  rm -f "$D/req/$id.req"
  die "the Slurm broker did not answer in 5 minutes (is the cage's job still running? see $D/rep/.alive); check squeue before submitting again"
fi
# One open file for every read; every number checked before arithmetic.
exec 3< "$rep" || die "cannot read the reply"
rm -f "$rep"
IFS=' ' read -r magic v rc ol el <&3 || die "bad reply"
[ "$magic" = corral-slurm ] && [ "$v" = "$V" ] || die "bad reply"
# Canonical decimals only (a leading 0 would read as octal).
for x in "$rc" "$ol" "$el"; do [[ $x =~ ^(0|[1-9][0-9]{0,8})$ ]] || die "bad reply"; done
hl=$(( ${#magic} + ${#v} + ${#rc} + ${#ol} + ${#el} + 5 ))
f=/proc/self/fd/3
[ "$(stat -L -c %s "$f")" = "$((hl + ol + el))" ] || die "bad reply"
tail -c +$((hl + 1)) "$f" | head -c "$ol"
tail -c +$((hl + ol + 1)) "$f" | head -c "$el" >&2
exit "$((rc > 255 ? 1 : rc))"
|}

(* --- local stand-ins: srun, sinfo, sacctmgr --------------------------------------------------- *)

(* Snakemake's slurm executor (docs/dev/slurm.md) runs each job's step as
   `srun -n1 --cpu-bind=q --cpus-per-task=N [--gpus=G] --nodes=N CMD`
   (slurm-jobstep), and asks `sinfo -o %P` for a default partition and
   `sacctmgr` to check an account. None of these reach Slurm: srun, in a
   job from the cage, runs one task on this node in place (the job's
   cgroup already holds its CPUs); elsewhere it refuses. sinfo and
   sacctmgr answer from the policy. *)

let srun_script =
  {|#!/bin/bash
# srun in a corral cage (docs/dev/slurm.md). Generated by corral; do not edit.
# In a job submitted from the cage: runs one task on this node, in place.
# Anywhere else: refuses (no srun or salloc from the cage).
set -uo pipefail
die() { echo "srun: corral: $*" >&2; exit 1; }
[ "${CORRAL_IN_JOB:-}" = 1 ] && [ -n "${SLURM_JOB_ID:-}" ] ||
  die "srun is not available in the cage; submit with sbatch (it runs in a job's own step there)"
one() { [ "$1" = 1 ] || die "$2=$1: only one task on one node in a job from the cage"; }
while [ $# -gt 0 ]; do
  case $1 in
    --) shift; break ;;
    -n|--ntasks) one "${2:-}" "$1"; shift 2 ;;
    -n*) one "${1#-n}" -n; shift ;;
    --ntasks=*) one "${1#*=}" --ntasks; shift ;;
    -N|--nodes) one "${2:-}" "$1"; shift 2 ;;
    -N*) one "${1#-N}" -N; shift ;;
    --nodes=*) one "${1#*=}" --nodes; shift ;;
    -c|--cpus-per-task|-J|--job-name|--mem|--mem-per-cpu) shift 2 ;;
    -c*|--cpus-per-task=*|--cpu-bind=*|-J*|--job-name=*|--mem=*|--mem-per-cpu=*|--export=*|--exclusive|--overlap|-Q|--quiet) shift ;;
    --gpus=0|--gpus-per-task=0) shift ;;
    --gpus*|--gres*|-G*|--cpus-per-gpu*) die "$1: no GPUs in jobs from the cage" ;;
    -*) die "option $1 is not supported in a job from the cage" ;;
    *) break ;;
  esac
done
[ $# -gt 0 ] || die "no command"
exec "$@"
|}

let shell_quote = Filename.quote

let sinfo_script ~partitions =
  let lines =
    List.mapi (fun i p -> if i = 0 then p ^ "*" else p) partitions |> String.concat "\n"
  in
  Printf.sprintf
    {|#!/bin/bash
# sinfo in a corral cage (docs/dev/slurm.md): the partitions jobs from the
# cage may use, the default marked *. Only `sinfo -o %%P` (Snakemake's
# question). Generated by corral; do not edit.
case "$*" in
  "-o %%P"|"--format=%%P"|"-h -o %%P"|"-o %%P -h"|"--noheader --format=%%P")
    case "$*" in *-h*|*noheader*) ;; *) echo PARTITION ;; esac
    p=%s; [ -z "$p" ] || printf '%%s\n' "$p" ;;
  *) echo "sinfo: corral: only 'sinfo -o %%P' in the cage" >&2; exit 1 ;;
esac
|}
    (shell_quote lines)

let sacctmgr_script ~account =
  Printf.sprintf
    {|#!/bin/bash
# sacctmgr in a corral cage (docs/dev/slurm.md): the one account jobs
# from the cage are charged to (empty: your default). Answers only
# `sacctmgr ... list user ... format=account...`. Generated by corral.
case " $* " in
  *" list user "*format=account*|*" list user "*format=Account*) a=%s; [ -n "$a" ] && echo "$a"; exit 0 ;;
  *) echo "sacctmgr: corral: not available in the cage" >&2; exit 1 ;;
esac
|}
    (shell_quote (Option.value account ~default:""))

let local_shims (c : config) =
  [ ("srun", srun_script); ("sinfo", sinfo_script ~partitions:c.partitions);
    ("sacctmgr", sacctmgr_script ~account:c.account) ]
