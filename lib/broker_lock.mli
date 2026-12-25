(** The lock of a session's broker (Slurm or panes): one broker at a
    time, across hosts, and a lock left by a dead host is replaced.

    The state dir is on NFS, where the server keeps the lock. When a node
    crashes its lock stays held for as long as the node is down, so the
    lock alone cannot tell a live broker from a dead one. The holder
    therefore rewrites a heartbeat in the lock file; a broker that finds
    the lock taken watches it, and replaces the file if nothing moves for
    {!stale_after} seconds.

    What this cannot promise: a holder frozen in the middle of a request
    (a node that hangs, then recovers) finishes that request before it
    finds out that it was replaced. It takes no other: ask {!keep} before
    each one. *)

type t

val stale_after : float
(** 90 s: more than NFS caches attributes for (60 s), and less than the
    120 s a request waits before it is too old to serve. A holder that
    writes no heartbeat (corral <= 0.18.0) gets four times as long: it
    would not notice that it was replaced. *)

val acquire :
  ?stale_after:float ->
  ?poll:float ->
  ?old_beat:string ->
  ?wait:bool ->
  log:(string -> unit) ->
  string ->
  t option
(** [acquire ~log path]: the lock, or [None] when a live broker holds it.
    At once when the lock is free; else within a few heartbeats for a
    live holder, after [stale_after] for a dead one. A holder that is
    shutting down is waited for.
    [wait] (default false): do not give up on a live holder, stand by
    until it stops or dies; never [None].
    [old_beat]: a file the brokers of corral <= 0.18.0 replace while they
    run (they write no heartbeat in the lock); never opened, only stat'd. *)

type hold =
  | Ours
  | Unsure  (** the file cannot be checked or written now: serve nothing, ask again *)
  | Lost  (** another broker replaced the lock: stop, and leave its files alone *)

val keep : ?every:float -> t -> hold
(** Call it before each piece of work. Checks the lock and writes the
    heartbeat when one is due ([every], 5 s); [Ours] without a check in
    between. *)

val release : t -> unit
(** Mark the broker stopped and drop the lock. *)

type state =
  | Beating of float  (** seconds since the last heartbeat *)
  | Stopped
  | Unknown  (** no lock file, or one from corral <= 0.18.0 *)

val state : ?old_beat:string -> string -> state
(** For display. Not from the process that holds the lock: closing any
    descriptor of the file would drop it. [old_beat] as in {!acquire}: a
    broker of corral <= 0.18.0 may hold a lock file whose last record is
    from a newer one. *)
