(** Docker / Podman backend (#24): the Apptainer backend's cage, run by
    [docker] or [podman] on this machine instead of Apptainer under Slurm.

    Session layout, [<stateDir>/docker/]:
    - [etc/]: as for Apptainer (profile, gitconfig, init.sh, instructions,
      proxy CA and allowlist), bound read-only at [/etc/corral];
    - [run/]: the ready marker and the egress socket, shared by the proxy
      and the cage;
    - [home/]: the cage's [$HOME], persistent across sessions and shared
      by named ones;
    - [sessions/NAME/]: a [--session NAME]'s etc/, run/, proxy/, passwd
      and group;
    - [passwd], [group]: name the host uid in ['host] user mode.

    Fenced, the proxy container has the host's network ([--network host])
    and the cage has none ([--network none]): its only way out is the
    socket. Both run with [--cap-drop ALL] and [no-new-privileges]; the
    cage's root filesystem is read-only. *)

type runtime = Docker | Podman

type opts = {
  runtime : runtime;
  runtime_args : string list;  (** global flags, before the subcommand *)
  image : string;  (** image reference in the runtime's store *)
  state_dir : string;
  name : string;  (** the cage container; the proxy is [name ^ "-proxy"] *)
  project : string;  (** host dir bound at [/work] *)
  as_root : bool;
      (** root in the container (rootless Podman: you on the host), with
          [IS_SANDBOX=1]; otherwise [--user uid:gid] *)
  uid : int;
  gid : int;
  limits : bool;
      (** [--cpus] and [--memory] from [resources]; off where the runtime
          cannot set them (rootless Podman on cgroup v1) *)
  session : string option;
      (** [--session NAME]: its own etc/, run/ and containers under
          [docker/sessions/NAME/]; [home/] stays shared. *)
  extra_binds : Apptainer.bind list;
}

val session_dir : opts -> string
val session_dir_of : state_dir:string -> string option -> string

val home_dir : opts -> string
(** The cage's [$HOME] on the host, [<stateDir>/docker/home], shared by
    every session. *)

val sessions : state_dir:string -> string option list
(** Sessions staged here: the unnamed one first, then by name. *)

val proxy_name : opts -> string
val runtime_name : runtime -> string

val binds : ?is_file:(string -> bool) -> Policy.t -> opts -> Apptainer.bind list
(** {!Apptainer.binds}, then [$HOME], then (['host] mode) passwd and
    group, then [extra_binds]. *)

val passwd : Policy.t -> opts -> string
val group : Policy.t -> opts -> string

val proxy_only : string list
(** Files of etc/ that the launcher moves to [<session>/proxy/] after
    staging: only the proxy container mounts that, at {!proxy_dir}. *)

val proxy_dir : string

val proxy_argv : Policy.t -> opts -> string list
val cage_argv : ?is_file:(string -> bool) -> Policy.t -> opts -> string list
val shell_argv : tty:bool -> opts -> string list
val down_argv : opts -> string list
val image_present_argv : opts -> string list
val load_argv : opts -> string -> string list
val manifest_argv : opts -> string list
val running_argv : opts -> string -> string list

val script : ?is_file:(string -> bool) -> Policy.t -> opts -> string
(** The commands [up] runs after staging, as a shell script ([--print]). *)
