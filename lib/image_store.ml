(* Built images kept in S3 with their manifests (#35); see image_store.mli. *)

let ends_with ~suffix s =
  let n = String.length s and k = String.length suffix in
  n >= k && String.sub s (n - k) k = suffix

let strip_slash s =
  let rec go s = if ends_with ~suffix:"/" s then go (String.sub s 0 (String.length s - 1)) else s in
  go s

let name (s : Policy.image_store) ~image =
  match s.s_name with
  | Some n -> n
  | None ->
      let b = Filename.basename image in
      if ends_with ~suffix:".sif" b then Filename.chop_suffix b ".sif" else b

let dir (s : Policy.image_store) ~image =
  strip_slash (Option.value s.s_url ~default:"") ^ "/" ^ name s ~image

let sif_key s ~image id = dir s ~image ^ "/" ^ id ^ ".sif"
let json_key s ~image id = dir s ~image ^ "/" ^ id ^ ".json"
let latest_key s ~image = dir s ~image ^ "/latest.json"
let sidecar image = image ^ ".json"

let make_id ~time ~sha256 =
  let t = Unix.gmtime time in
  Printf.sprintf "%04d%02d%02dT%02d%02d%02dZ-%s" (t.tm_year + 1900) (t.tm_mon + 1) t.tm_mday
    t.tm_hour t.tm_min t.tm_sec
    (String.sub sha256 0 (min 12 (String.length sha256)))

let is_id s =
  s <> "" && s <> "latest"
  && String.for_all
       (fun c -> (c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c = '-' || c = '_' || c = '.')
       s

(* --only-show-errors is cp's (no progress meter), not every command's. *)
let aws_argv (s : Policy.image_store) args =
  let args = match args with "s3" :: "cp" :: r -> "s3" :: "cp" :: "--only-show-errors" :: r | a -> a in
  Array.of_list
    ([ "aws" ] @ (match s.s_endpoint with Some e -> [ "--endpoint-url"; e ] | None -> []) @ args)

let aws_env (s : Policy.image_store) =
  let keep =
    List.filter
      (fun kv ->
        not
          (List.exists
             (fun p -> String.length kv > String.length p && String.sub kv 0 (String.length p) = p)
             [ "AWS_SHARED_CREDENTIALS_FILE="; "AWS_REQUEST_CHECKSUM_CALCULATION=";
               "AWS_RESPONSE_CHECKSUM_VALIDATION=" ]))
      (Array.to_list (Unix.environment ()))
  in
  let creds =
    match s.s_credentials with
    | Some f -> [ "AWS_SHARED_CREDENTIALS_FILE=" ^ f ]
    | None -> (
        match Sys.getenv_opt "AWS_SHARED_CREDENTIALS_FILE" with
        | Some f -> [ "AWS_SHARED_CREDENTIALS_FILE=" ^ f ]
        | None -> [])
  in
  (* S3-compatible stores (Ceph, MinIO) often reject the checksum headers
     newer AWS CLIs send by default. *)
  let checksums =
    match s.s_endpoint with
    | Some _ ->
        [ "AWS_REQUEST_CHECKSUM_CALCULATION=when_required";
          "AWS_RESPONSE_CHECKSUM_VALIDATION=when_required" ]
    | None -> []
  in
  Array.of_list (keep @ creds @ checksums)

let member k = function `Assoc l -> List.assoc_opt k l | _ -> None
let str k j = match member k j with Some (`String s) -> Some s | _ -> None

let id_of j = str "id" j
let sha256_of j = Option.bind (member "sif" j) (str "sha256")
let size_of j = match Option.bind (member "sif" j) (member "size") with Some (`Int n) -> Some n | _ -> None

(* What of `nix flake metadata --json` says where the image came from. *)
let flake_source md =
  let pick ks = List.filter_map (fun k -> Option.map (fun v -> (k, v)) (member k md)) ks in
  let inputs =
    match Option.bind (member "locks" md) (member "nodes") with
    | Some (`Assoc nodes) ->
        List.filter_map
          (fun (n, node) ->
            if n = "root" then None
            else
              match member "locked" node with
              | Some locked ->
                  let f = List.filter_map (fun k -> Option.map (fun v -> (k, v)) (member k locked)) in
                  Some (n, `Assoc (f [ "type"; "owner"; "repo"; "url"; "path"; "rev"; "narHash"; "lastModified" ]))
              | None -> None)
          nodes
    | _ -> []
  in
  `Assoc
    (pick [ "originalUrl"; "resolvedUrl"; "url"; "revision"; "dirtyRevision"; "lastModified" ]
    @ (match Option.bind (member "locked" md) (str "narHash") with
       | Some h -> [ ("narHash", `String h) ]
       | None -> [])
    @ [ ("inputs", `Assoc inputs) ])

let manifest ~id ~image_manifest ~sha256 ~size ~corral ?build_info ?flake_metadata () =
  let base = match image_manifest with `Assoc l -> l | _ -> [] in
  let base = List.filter (fun (k, _) -> not (List.mem k [ "id"; "sif"; "built"; "source" ])) base in
  let built =
    match build_info with
    | Some (`Assoc l) -> [ ("built", `Assoc (List.filter (fun (k, _) -> k <> "sha256" && k <> "installable" && k <> "policySha256") l)) ]
    | _ -> []
  in
  let source =
    let bi k = Option.bind build_info (fun b -> Option.map (fun v -> (k, v)) (member k b)) in
    let version, rev = corral in
    `Assoc
      (Option.to_list (bi "installable")
      @ Option.to_list (Option.map (fun m -> ("flake", flake_source m)) flake_metadata)
      @ Option.to_list (bi "policySha256")
      @ [ ("corral", `Assoc [ ("version", `String version); ("rev", `String rev) ]) ])
  in
  `Assoc
    ([ ("id", `String id) ] @ base
    @ [ ("sif", `Assoc [ ("sha256", `String sha256); ("size", `Int size) ]) ]
    @ built @ [ ("source", source) ])

let summary j =
  let built = member "built" j in
  let b k = Option.bind built (str k) in
  let src = member "source" j in
  let flake = Option.bind src (member "flake") in
  let rev =
    match Option.bind flake (str "revision") with
    | Some r -> String.sub r 0 (min 12 (String.length r))
    | None -> (
        match Option.bind flake (str "dirtyRevision") with
        | Some r -> String.sub r 0 (min 12 (String.length r)) ^ "(dirty)"
        | None -> "-")
  in
  let size =
    match size_of j with
    | Some n -> Printf.sprintf "%.1fG" (float_of_int n /. 1073741824.)
    | None -> "-"
  in
  let corral = Option.bind (Option.bind src (member "corral")) (str "version") in
  Printf.sprintf "%-32s %-20s %6s  flake %-19s corral %s"
    (Option.value (id_of j) ~default:"?")
    (Option.value (b "time") ~default:"-")
    size rev
    (Option.value corral ~default:"-")
