(** Built images kept in S3 with their manifests (#35).

    The policy's [apptainer.store] names an S3 prefix. Under
    [<url>/<name>/] each build leaves [<id>.sif] and [<id>.json] (the
    build manifest: what is in the image, where it came from, the SIF's
    sha256), and [latest.json], a copy of the newest manifest. Nothing
    there is overwritten but [latest.json]. The [apptainer.image] on disk
    is a copy of one of them, with its manifest beside it
    ({!sidecar}); a start fetches the build the store names when the copy
    is missing or another build.

    Pure: keys, ids, the [aws] command lines and the manifest. The CLI
    runs them. *)

val name : Policy.image_store -> image:string -> string
(** [store.name], else the image file's name without [.sif]. *)

val dir : Policy.image_store -> image:string -> string
(** [<url>/<name>], no trailing slash. *)

val sif_key : Policy.image_store -> image:string -> string -> string
val json_key : Policy.image_store -> image:string -> string -> string
val latest_key : Policy.image_store -> image:string -> string

val sidecar : string -> string
(** The manifest kept beside a SIF on disk: [<image>.json]. *)

val make_id : time:float -> sha256:string -> string
(** [YYYYMMDDTHHMMSSZ-<first 12 of sha256>] (UTC). *)

val is_id : string -> bool
(** A build id as a command line may give it: no slashes or spaces. *)

val aws_argv : Policy.image_store -> string list -> string array
(** [aws [--endpoint-url E] ARGS], with [--only-show-errors] after
    [s3 cp]. *)

val aws_env : Policy.image_store -> string array
(** This environment, with [store.credentialsFile] as
    [AWS_SHARED_CREDENTIALS_FILE] and, for a non-AWS endpoint, checksums
    only where required (Ceph and MinIO reject the newer defaults). *)

val id_of : Yojson.Safe.t -> string option
val sha256_of : Yojson.Safe.t -> string option
val size_of : Yojson.Safe.t -> int option

val manifest :
  id:string ->
  image_manifest:Yojson.Safe.t ->
  sha256:string ->
  size:int ->
  corral:string * string ->
  ?build_info:Yojson.Safe.t ->
  ?flake_metadata:Yojson.Safe.t ->
  unit ->
  Yojson.Safe.t
(** The build manifest: [id], then the image's own manifest (name, tools,
    R packages, package versions), [sif] (sha256, size), [built] (from
    [build_info]: time, mode, Slurm job, architecture) and [source] (the
    installable, the flake's revision, narHash and locked inputs from
    [nix flake metadata --json], the policy's sha256, corral's
    version and revision). [build_info] and [flake_metadata] are left
    out when the image was not built by this build. *)

val summary : Yojson.Safe.t -> string
(** One line for [corral apptainer images]. *)
