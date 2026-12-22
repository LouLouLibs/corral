(* corral apptainer build (#33); see image_build.mli. *)

type opts = {
  image : string;
  work : string;
  installable : string;
  build : Policy.image_build;
  slurm : (string * string) list;
  submit : bool;
  after : string option;
}

let q = Filename.quote
let work_dir ~state_dir = Filename.concat state_dir "apptainer/image-build"
let manifest_copy = "image-manifest.json"
let build_info = "build-info.json"
let flake_metadata = "flake-metadata.json"

let starts_with ~prefix s =
  String.length s >= String.length prefix
  && String.sub s 0 (String.length prefix) = prefix

(* A directory as a flake reference: Nix reads a git checkout as git (only
   tracked files), anything else through path: (every file). *)
let local_ref dir =
  if Sys.file_exists (Filename.concat dir ".git") then dir else "path:" ^ dir

let installable ?corral_flake ~version (b : Policy.image_build) =
  let as_ref f = if starts_with ~prefix:"/" f then local_ref f else f in
  match b.b_flake with
  | Some f -> as_ref f ^ "#" ^ Option.value b.b_attr ~default:"default"
  | None ->
      let f =
        match corral_flake with
        | Some f when f <> "" -> as_ref f
        | _ -> "github:LouLouLibs/corral/v" ^ version
      in
      f ^ "#" ^ Option.value b.b_attr ~default:"policyImage"

let flake_ref installable =
  match String.index_opt installable '#' with
  | Some i -> String.sub installable 0 i
  | None -> installable

(* The local directory of a flake reference, if it has one. *)
let flake_dir installable =
  let r = flake_ref installable in
  let r =
    if starts_with ~prefix:"path:" r then String.sub r 5 (String.length r - 5) else r
  in
  if starts_with ~prefix:"/" r then
    Some (match String.index_opt r '?' with Some i -> String.sub r 0 i | None -> r)
  else None

let sandbox_binds o =
  let l = (o.work :: Option.to_list (flake_dir o.installable)) @ o.build.b_binds in
  List.fold_left (fun acc d -> if List.mem d acc then acc else acc @ [ d ]) [] l

let sandboxed o = o.build.b_nix_sandbox <> None

let nix_script o =
  let b = Buffer.create 2048 in
  let p fmt = Printf.bprintf b fmt in
  p "#!/bin/bash\n";
  p "# nix-build.sh LOCAL JOBS, written by `corral apptainer build`: builds\n";
  p "# %s and copies the image archive to LOCAL/image.tar.gz.\n" o.installable;
  p "set -uo pipefail\n";
  p "LOCAL=$1 JOBS=$2\n";
  p "LOG=%s\n" (q (Filename.concat o.work "nix-build.log"));
  p "export CORRAL_IMAGE_POLICY_JSON=%s\n" (q (Filename.concat o.work "policy.json"));
  if sandboxed o then begin
    (* Unprivileged Nix in a writable sandbox: no build users, no seccomp,
       no build sandbox. *)
    p "export HOME=/root USER=root\n";
    p "export NIX_CONFIG=\"extra-experimental-features = nix-command flakes\n";
    p "sandbox = false\nbuild-users-group =\nfilter-syscalls = false\n";
    p "max-jobs = $JOBS\ncores = $JOBS\"\n";
    p "git config --global --add safe.directory '*' 2>/dev/null || true\n"
  end
  else
    p "export NIX_CONFIG=\"${NIX_CONFIG:+$NIX_CONFIG\n}extra-experimental-features = nix-command flakes\"\n";
  p "echo \"nix build log: $LOG\"\n";
  (* Without the build sandbox, a derivation that writes to $HOME leaves
     /homeless-shelter behind and the next one refuses to start. Finished
     derivations are kept, so each round gets further. *)
  p "for i in $(seq %d); do\n" (if sandboxed o then 40 else 1);
  if sandboxed o then p "  rm -rf /homeless-shelter\n";
  p "  if nix build --impure -L --keep-going %s -o \"$LOCAL/result\" > \"$LOG\" 2>&1; then\n"
    (q o.installable);
  p "    nix flake metadata --json %s > \"$LOCAL/%s\" 2>/dev/null || rm -f \"$LOCAL/%s\"\n"
    (q (flake_ref o.installable)) flake_metadata flake_metadata;
  p "    cp -L \"$LOCAL/result\" \"$LOCAL/image.tar.gz\" && rm -f \"$LOCAL/result\" && exit 0\n";
  p "    echo \"could not copy the image out of the store\"; exit 1\n";
  p "  fi\n";
  if sandboxed o then
    p "  if grep -q homeless-shelter \"$LOG\"; then echo \"round $i: /homeless-shelter left behind; again\"; continue; fi\n";
  p "  grep -E '^error' \"$LOG\" | head -20; tail -20 \"$LOG\"; exit 1\n";
  p "done\n";
  p "echo \"nix build: still failing; see $LOG\"; exit 1\n";
  Buffer.contents b

let script o =
  let b = Buffer.create 4096 in
  let p fmt = Printf.bprintf b fmt in
  p "#!/bin/bash\n";
  if o.submit then begin
    List.iter (fun (k, v) -> p "#SBATCH --%s=%s\n" k v) o.slurm;
    p "#SBATCH --ntasks=1\n";
    p "#SBATCH --output=%s\n" (Filename.concat o.work "build-%j.log")
  end;
  p "# Written by `corral apptainer build` (#33): %s -> %s\n" o.installable o.image;
  p "set -euo pipefail\n";
  p "W=%s\n" (q o.work);
  p "IMAGE=%s\n" (q o.image);
  p "JOBS=${SLURM_CPUS_PER_TASK:-$(nproc)}\n";
  (* Archive, tar and SIF on node-local disk; mksquashfs is much faster
     there than on a network filesystem. *)
  p "LOCAL=$(mktemp -d \"${TMPDIR:-/tmp}/corral-image.XXXXXX\")\n";
  p "trap 'rm -rf \"$LOCAL\"; rm -f \"$IMAGE.new.$$\"' EXIT\n";
  p "mkdir -p \"$LOCAL/tmp\"\n";
  p "export APPTAINER_TMPDIR=\"$LOCAL/tmp\"\n";
  p "step() { echo \"== $(date +%%H:%%M:%%S) $*\"; }\n";
  p "step %s\n" (q ("nix build " ^ o.installable));
  (match o.build.b_nix_sandbox with
   | None -> p "bash \"$W/nix-build.sh\" \"$LOCAL\" \"$JOBS\"\n"
   | Some sb ->
       (* Apptainer binds onto a path only if it exists in the container:
          make each mount point in the (writable, user-owned) sandbox. *)
       p "SB=%s\n" (q sb);
       p "for d in \"$LOCAL\"%s; do mkdir -p \"$SB$d\"; done\n"
         (String.concat "" (List.map (fun d -> " " ^ q d) (sandbox_binds o)));
       p "trap 'rm -rf \"$LOCAL\"; rm -f \"$IMAGE.new.$$\"; rmdir \"$SB$LOCAL\" 2>/dev/null' EXIT\n";
       p "apptainer exec --writable --no-home --cleanenv --bind \"$LOCAL\"%s \\\n  \"$SB\" bash \"$W/nix-build.sh\" \"$LOCAL\" \"$JOBS\" 2>&1 | { grep -v '^WARNING:' || true; }\n"
         (String.concat "" (List.map (fun d -> " --bind " ^ q d) (sandbox_binds o)));
       p "[ -s \"$LOCAL/image.tar.gz\" ] || { echo \"nix build failed\"; exit 1; }\n");
  (* Apptainer's docker-archive reader wants the outer tar uncompressed. *)
  p "step 'SIF from the docker archive'\n";
  p "if gzip -t \"$LOCAL/image.tar.gz\" 2>/dev/null; then gunzip -c \"$LOCAL/image.tar.gz\" > \"$LOCAL/image.tar\"; else mv \"$LOCAL/image.tar.gz\" \"$LOCAL/image.tar\"; fi\n";
  p "rm -f \"$LOCAL/image.tar.gz\"\n";
  p "apptainer build --force \"$LOCAL/image.sif\" \"docker-archive://$LOCAL/image.tar\"\n";
  p "rm -f \"$LOCAL/image.tar\"\n";
  p "step 'start the new image and read its manifest'\n";
  p "apptainer exec --cleanenv --containall \"$LOCAL/image.sif\" cat %s > \"$W/%s\"\n"
    Apptainer.manifest_path manifest_copy;
  (* What only the build knows, for the build manifest (#35); tied to
     this SIF by its sha256. *)
  p "sum() { sha256sum \"$1\" | cut -d' ' -f1; }\n";
  p "printf '{\"time\":\"%%s\",\"mode\":\"%s\",\"slurmJob\":\"%%s\",\"arch\":\"%%s\",\"installable\":%%s,\"policySha256\":\"%%s\",\"sha256\":\"%%s\"}\\n' \\\n"
    (if o.submit then "submit" else "local");
  p "  \"$(date -u +%%Y-%%m-%%dT%%H:%%M:%%SZ)\" \"${SLURM_JOB_ID:-}\" \"$(uname -m)\" %s \"$(sum \"$W/policy.json\")\" \"$(sum \"$LOCAL/image.sif\")\" > \"$W/%s\"\n"
    (q (Yojson.Safe.to_string (`String o.installable))) build_info;
  p "if [ -s \"$LOCAL/%s\" ]; then cp \"$LOCAL/%s\" \"$W/%s\"; else rm -f \"$W/%s\"; fi\n"
    flake_metadata flake_metadata flake_metadata flake_metadata;
  (* Copy beside the image, then rename: a running session keeps the old
     file open, where overwriting it in place would pull it from under it.
     On NFS an open file only survives the rename for the node that has
     it open: a session on another node gets a bus error at its next
     page-in. A hard link, IMAGE.prev, keeps the old file on the server
     until the next install. *)
  p "step \"install $IMAGE\"\n";
  p "mkdir -p \"$(dirname \"$IMAGE\")\"\n";
  p "cp \"$LOCAL/image.sif\" \"$IMAGE.new.$$\"\n";
  p "if [ -e \"$IMAGE\" ]; then ln -f \"$IMAGE\" \"$IMAGE.prev\" || echo \"could not keep $IMAGE.prev: running sessions on other nodes may break\"; fi\n";
  p "mv -f \"$IMAGE.new.$$\" \"$IMAGE\"\n";
  p "ls -la \"$IMAGE\"\n";
  Option.iter
    (fun cmd ->
      p "step 'record the build manifest (and upload to the store)'\n";
      p "%s\n" cmd)
    o.after;
  p "step done\n";
  Buffer.contents b
