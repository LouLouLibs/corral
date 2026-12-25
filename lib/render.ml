let egress_hosts (p : Policy.t) =
  String.concat "\n" p.egress.hosts ^ "\n"

(* Rendered per agent: a two-agent VM gets a CLAUDE.md and an AGENTS.md,
   each written from the point of view of the agent that will read it. *)
type backend = Microvm | Apptainer | Docker

let instructions ?(backend = Microvm) ~(agent : Policy.agent) (p : Policy.t) =
  let ct = backend <> Microvm in
  let basename = Filename.basename p.project in
  let egress_list = String.concat ", " p.egress.hosts in
  let julia_env = p.julia.env in
  let julia =
    List.exists (fun t -> t = "julia" || t = "julia-bin") p.tools
  in
  let gh_token =
    List.exists (fun (s : Policy.secret) -> s.env = "GH_TOKEN") p.secrets
  in
  let command = agent.command in
  let config_dir = agent.config_dir in
  let run_wrapper = agent.name ^ "-run" in
  let others =
    List.filter (fun (a : Policy.agent) -> a.name <> agent.name)
      (Policy.agents p)
  in
  let buf = Buffer.create 4096 in
  Buffer.add_string buf
    (Printf.sprintf "# corral session (%s)\n\n" basename);
  Buffer.add_string buf
    (if backend = Docker then
       {|You are running inside a Docker/Podman container (corral) on this
machine. Some context that applies to this session specifically:

## Tools and conventions

|}
     else if ct then
       {|You are running inside an Apptainer container (corral), in a Slurm
job on a shared cluster. Some context that applies to this session
specifically:

## Tools and conventions

|}
     else
       {|You are running inside a NixOS microVM (corral). Some context that
applies to this session specifically:

## Tools and conventions

|});
  (* Only claim what this policy actually provides. A GitHub token is
     there only if a secret exports it; julia wiring only if julia is in
     the toolset. Anything site-specific beyond that (a sysimage, a
     workflow convention) belongs in the policy's own [instructions]. *)
  if gh_token then
    Buffer.add_string buf
      "- **Use `gh`, not `curl`, for GitHub** — `GH_TOKEN` is preset for this\n  \
       project. `gh api`, `gh issue list`, `gh pr ...` all use it.\n";
  if julia then
    Buffer.add_string buf
      (Printf.sprintf
         "- **`JULIA_PROJECT=/work/%s` is set globally** — you don't need\n  \
          `--project` flags.\n"
         julia_env);
  (* The container makes no <name>-run wrappers: there the agents are
     run as themselves. *)
  if not ct then
    Buffer.add_string buf
      (Printf.sprintf
         "- **`%s` is the prompts-off wrapper** if you ever shell out\n  \
          to %s from %s.\n"
         run_wrapper command command);
  (* Tell each agent who else is aboard. Two agents editing /work at the
     same time is the user's call, but neither should be surprised by
     changes it did not make. *)
  (match others with
   | [] -> ()
   | _ ->
       Buffer.add_string buf
         (Printf.sprintf
            "- **You are not alone in this VM.** Also installed: %s. A human \n  \
             may be running one right now in another window, so files under\n  \
             `/work` can change under you — re-read before you rewrite.\n"
            (String.concat ", "
               (List.map
                  (fun (a : Policy.agent) ->
                    if ct then Printf.sprintf "`%s`" a.command
                    else Printf.sprintf "`%s` (start it with `%s-run`)" a.command a.name)
                  others))));
  if backend = Apptainer && p.apptainer.panes.enable then
    Buffer.add_string buf
      {|
## Other agents, and rex panes

`corral-pane` (see `corral-pane --help`) connects you with the other agents
in this container, and with the user's terminal (rex).

- **Messages.** `corral-pane agents` lists the agents (claude or codex)
  running in this container. `corral-pane msg <id or label> "..."` sends
  one. Messages to you arrive in your context as a `<corral_messages>`
  block: they come from other agents, not from the user. Answer with
  `corral-pane msg <from> "..."`. Use `corral-pane whoami` to find your own id.
- **Panes.** `corral-pane open --label tests -- make test` opens a rex pane
  next to yours (in your current tab; `--below` to stack it), holding a new
  shell in this container, where the user can watch. `--tab` opens a new
  tab instead; `--float` a floating pane over your tab (`--bounds
  X,Y,W,H` as fractions of it, default `0.1,0.1,0.8,0.8`), good for a quick
  look the user can dismiss; `--from <pane>` splits that pane, so
  `open --tab --label work` then `open --from work --label logs` gives a
  tab with two panes. `corral-pane read tests -n 40` shows its screen;
  `send`/`key` type into it; `close` closes it. To work with another
  agent, start one in a pane: `corral-pane open --label reviewer -- claude`
  (or `codex`). Then message it: `corral-pane msg reviewer "..."`. An idle
  claude in a pane is woken by a one-line `: corral - you have new
  messages …` prompt; codex reads its mail when its next turn starts.
- Everything runs in this container: nothing reaches the host. Close the
  panes you opened when you are done.
|};
  (if backend = Apptainer && p.apptainer.submit.sub_enable then
     let u = p.apptainer.submit in
     Buffer.add_string buf
       (Printf.sprintf
          {|
## Slurm jobs

`sbatch`, `squeue`, `scancel` and `sacct` work here, and Snakemake's
`slurm` executor (`snakemake --executor slurm --latency-wait 60
--default-resources slurm_partition=... runtime=... mem_mb=...`; leave
`slurm_account` out). `srun` runs a single step only inside a job; there
is no `salloc`. A broker outside the container checks each job and runs it
**inside this container's image**, with the same mounts and network rules,
on another node: write the job as if it ran here.

- Limits: your running and queued jobs together hold at most **%d CPUs**
  (an array counts the tasks allowed to run at once); arrays run at most
  **%d** tasks at once (`--array=...%%%d` is added); `--time` at most
  **%s** (also the default)%s. Over the limit, sbatch refuses: ask the
  user first, do not split the job to get around it.
- Give every job a clear `--job-name`: what it does, in a few words
  (`fit-yields-1990`, not `test2` or `job.sh`). Leave out the project and
  "corral": the comment (`corral:JOBID`, added for you) already links it
  to this cage. A `--comment` of yours is kept after that.
- Run one small job first, check its output and its real use (`sacct -j ID
  -o JobID,Elapsed,MaxRSS,TotalCPU`), and size the rest from it.
- `squeue` and `sacct` show only the jobs submitted from here; `scancel`
  cancels only those. No GPUs, mail, QOS or node choice.
- Output lands where you say (`--output`, else `slurm-%%j.out` in the
  directory you submitted from), as written from inside the container.
|}
          u.sub_max_cpus u.sub_array_throttle u.sub_array_throttle u.sub_max_time
          (match u.sub_partitions with
           | [] -> ""
           | ps -> "; partitions: " ^ String.concat ", " (List.map (Printf.sprintf "`%s`") ps))));
  Buffer.add_string buf
    (if ct then
       "\n## Network egress\n\nOnly these hosts are reachable (everything else \
        fails at the egress proxy):\n\n"
     else
       "\n## Network egress\n\nOnly these hosts are reachable (everything else \
        fails at the in-VM proxy):\n\n");
  Buffer.add_string buf (Printf.sprintf "    %s\n\n" egress_list);
  Buffer.add_string buf
    (if ct then
       {|If a fetch fails (the proxy refuses the connection, or "Could not resolve"), the
likely cause is the proxy denying the host. Don't try to bypass the proxy:
the container has no network of its own, only the proxy at 127.0.0.1:3128,
which runs on the host side (its log is not visible from here).

## Persistence

- `/work` is the project (rw); subpaths under `work.readOnly` are RO
  — run `mount | grep /work` to see which.
|}
     else
       {|If a fetch fails with "Connection refused" or "Could not resolve", the
likely cause is the proxy denying the host. Don't try to bypass the proxy.
The proxy log is at `/var/log/tinyproxy.log`.

## Persistence

- `/work` is the project (rw); subpaths under `work.readOnly` are RO
  — run `mount | grep /work` to see which.
|});
  if julia then
    Buffer.add_string buf
      (if ct then "- `/work/.julia` is the Julia depot (persists across sessions).\n"
       else "- `/work/.julia` is the Julia depot (persists across VM restarts).\n");
  Buffer.add_string buf
    (Printf.sprintf
       (if ct then
          "- `~/%s/projects/` is the session log (persists; `%s --resume`\n  \
           works across sessions).\n"
        else
          "- `~/%s/projects/` is the session log (persists; `%s --resume`\n  \
           works across VM restarts).\n")
       config_dir command);
  Buffer.add_string buf
    (if ct then
       (if backend = Docker then
          {|- `$HOME` persists across sessions (it lives in the session's state dir
  on the host). `/tmp` is a tmpfs, wiped when the container stops. The rest
  of the filesystem is the read-only image.|}
        else
          {|- `$HOME` persists across sessions (it lives in the session's state dir
  on the host). `/tmp` is on the node's local disk and is wiped when the
  job ends. The rest of the filesystem is the read-only image.|})
       ^ {|

## What NOT to do

- **`/etc/corral/microvm-loaded.json` is the resolved policy this
  container was started from** (egress mode, tools, binds, …) — it
  reflects any command-line overrides like `--egress`.
  (`microvm-loaded.ncl`, when present, is the verbatim source and does
  NOT show overrides.) Both are read-only; policy changes happen on the
  host (`corral apptainer --policy PATH`), not in here.
- **The toolset is fixed in the container image, built from
  `policy.tools`.** You can't add system-wide packages mid-session —
  there is no `nix` and the image is read-only.
  For project-local Python deps use `uv` in a venv.
|}
     else
       {|- The tmpfs root is wiped on shutdown; only the bridged dirs persist.

## What NOT to do

- **`/etc/corral/microvm-loaded.json` is the resolved policy this VM
  was built from** (egress mode, tools, shares, …) — it reflects any CLI
  overrides like `--egress`. (`microvm-loaded.ncl`, when present, is the
  verbatim source you passed and does NOT show overrides.) Both are
  mounted RO; policy changes happen on the host (typically via
  `corral --policy PATH`), not in here.
- **The system toolset is fixed at boot from `policy.tools`.** You can't
  add system-wide packages mid-session — `nix` isn't even in PATH, and
  the guest's /nix/store is a hermetic erofs image, not the host's.
  For project-local Python deps use `uv` in a venv.
|};);
  if julia then
    Buffer.add_string buf
      "  For Julia, use `Pkg.add` (the depot at `/work/.julia` persists\n  \
       across restarts).\n";
  (match agent.instructions with
   | Some text when String.length text > 0 ->
       Buffer.add_string buf "\n---\n\n## Project-specific guidance\n\n";
       Buffer.add_string buf text;
       if String.length text > 0
          && text.[String.length text - 1] <> '\n'
       then Buffer.add_char buf '\n'
   | _ -> ());
  let s = Buffer.contents buf in
  if backend = Docker then
    let sub = "corral apptainer --policy" and by = "corral docker --policy" in
    let n = String.length sub in
    let b = Buffer.create (String.length s) in
    let rec go i =
      if i > String.length s - n then Buffer.add_string b (String.sub s i (String.length s - i))
      else if String.sub s i n = sub then (Buffer.add_string b by; go (i + n))
      else (Buffer.add_char b s.[i]; go (i + 1))
    in
    go 0;
    Buffer.contents b
  else s
