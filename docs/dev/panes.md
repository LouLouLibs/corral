# Rex panes and the agent bus

Status: v2, implemented for the Apptainer backend (`lib/panes.ml`). The v1 prototype (an srun
stdio relay, plus typing into the user's own shell panes) was dropped after
review. v2 was then reviewed by codex and by Claude, separately; their
findings shaped the [trust boundary](#trust-boundary) and are listed in
[What the reviews taught us](#what-the-reviews-taught-us).

## Goal

The user works in rex, a terminal multiplexer, on one
persistent node. Agents (Claude Code, Codex) run in a corral cage, usually a
Slurm job, often on another node. Two things are wanted:

1. **Panes.** An agent in the cage opens rex panes and tabs that hold new
   shells in the same cage. In them it runs long jobs the user can watch, or
   another agent. It can also read those panes and type into them.
2. **Conversation.** Agents in different panes message each other, whatever
   the harness (Claude to Codex and back).

The boundary does not move. Nothing the cage writes may run anything on the
host outside the cage.

## Shape

Two layers, kept separate on purpose. agentbus
([stianfro/agentbus](https://github.com/stianfro/agentbus)) separates them
the same way.

```
 rex host (acn01)                          cage node (any)
 ┌──────────────────────────┐              ┌───────────────────────────────┐
 │ corral panes-broker       │  $S/mbox/    │ cage (apptainer instance)      │
 │  · polls mbox/req/        │◄────NFS─────►│  /run/corral/panes/{req,rep}/  │
 │  · runs rex (timeouts)    │              │  /run/corral/bus/              │
 │  · rings doorbells        │              │  corral-pane (bash+curl+jq)    │
 │  · state in $S/panes/     │              │  hooks: claude / codex         │
 │    (host only)            │              │                                │
 │ rex server ── panes ──────┼── srun --pty ─►  bash -l  (one per pane)       │
 └──────────────────────────┘              └───────────────────────────────┘
```

**Layer 1: the bus (messages).** It lives entirely in the cage at
`/run/corral/bus/`, so it needs no host and no rex. Hooks deliver messages:
each harness's hooks drain the agent's inbox into its context. The host does
not take part in messaging, except to read the inbox to know when to ring a
doorbell.

**Layer 2: panes (presentation).** The host broker serves a short list of
pane verbs over a file mailbox, and rings a one-line doorbell in idle panes
that have unread mail. It never relays message bodies.

## Identities

| name | what | set by |
|---|---|---|
| `CORRAL_PANE` | the rex block id of the pane this shell runs in | broker (opened panes), `corral apptainer shell` (the user's pane) |
| `CORRAL_AGENT` | the bus address: an opaque id (`a<random>`), made by the first login shell and inherited below it | `profile.sh` |
| `CORRAL_LABEL` | a short name (`reviewer`, `tests`) | `--label` on open; else unset |

An agent registers at SessionStart as `bus/agents/<agent>.json`, with
`{v, id, label, harness, pane, started}`; every hook touches the file, so
its mtime is "last seen". A recipient is addressed by id or by label (a
label used twice means the agent seen most recently). The bus address is
not the pane: the registry's `pane` field is what ties an agent to a rex
pane, so the bus works the same with no rex, and in another backend.

## Bus layout (in the cage, `/run/corral/bus/`)

```
agents/<agent>.json          registry (hook SessionStart; refreshed on use)
inbox/<agent>/new/<msg>.json unread; written with mktemp + rename
inbox/<agent>/cur/<msg>.json delivered (kept: history)
inbox/<agent>/bad/<msg>.json unreadable, set aside
log.jsonl                    append-only: every message sent
```

A message: `{"v":1, "id", "from", "from_label", "to", "body", "sent_at"}`.
`<msg>` = `<unix-ns>-<random>`, so names sort by time.

The bus is in the cage's trust domain. Any agent in the cage can read any
inbox, as it can read `/work`. The bus orders and delivers messages. It does
not isolate agents from each other: they already share a filesystem.

## Delivery (hooks)

`corral-pane hook <harness> <event>` is the only hook command. It exits fast
when the inbox is empty: one glob, no jq. It prints at most 20 messages a
time, and moves a message to `cur/` only after it was printed; one that
does not parse goes to `bad/`.

| harness | installed by | events | injection |
|---|---|---|---|
| claude | `claude` shim: `--settings /etc/corral/claude-settings.json` | SessionStart, UserPromptSubmit, PostToolUse, Stop | JSON `hookSpecificOutput.additionalContext`; Stop with mail → `{"decision":"block","reason":…}` so the agent reads it before stopping |
| codex | `init.sh` merges into `$CODEX_HOME/hooks.json` (cage-owned; the user's entries kept) | SessionStart (startup), UserPromptSubmit | plain text on stdout |

Codex adds plain stdout to the context only for SessionStart and
UserPromptSubmit; it ignores it for PreToolUse and treats it as an error for
Stop. So codex gets mail when a turn starts, not mid-turn. (JSON
`additionalContext` for PreToolUse and a blocking Stop are the next step,
once checked against the codex in the image.)

Claude's Stop blocks once for mail: when `stop_hook_active` is set (it
already continued because of a Stop hook) the hook lets it stop, and the
mail waits for the next turn. Two agents that keep answering each other
cannot loop forever inside one turn.

Messages are framed as `<corral_messages>…</corral_messages>`: a line that
says they come from other agents, not from the user, then one JSON object a
line (`from`, `label`, `sent`, `body`) with every `<` escaped as `\u003c`, so
a body cannot close the frame.

Codex asks once to trust new hooks. corral does not pass
`--dangerously-bypass-hook-trust`.

## Doorbell (the only thing typed into a terminal unasked)

An agent that is idle runs no hooks, so it needs a wake-up. Each second,
while no request is waiting, the broker checks every pane it opened:

1. Which agents does the registry place in this pane, and has one of them
   a message newer than the last one rung here?
2. Does rex report the pane's `program_status` as `idle`? Not `done` (the
   harness may have exited, leaving bash), never `working` or `blocked`: a
   blocked agent is waiting on a permission prompt, and typed text would
   answer it. Claude Code reports this state natively over OSC 7501; codex
   does not, so a codex pane is never rung.
3. Is the pane's foreground still the broker's srun, with this pane's
   nonce?

If all three hold, it types one fixed line, then Enter:
`: corral - you have new messages from other agents - they are in your context, or run corral-pane inbox`.
It names no sender, so nothing the cage writes is typed. Should it land in
bash after all, `:` makes it a no-op. The pane counts as rung only when
both the text and the Enter went through. That prompt fires
UserPromptSubmit, which drains the inbox into context.

The user's own `corral apptainer shell` pane never gets a doorbell: it can
fall back to a host shell. An agent there still gets its mail through hooks,
on its next prompt or tool call.

## Pane verbs (the broker)

Transport: a file mailbox, `$S/mbox/{req,rep}` on the host,
`/run/corral/panes/{req,rep}` in the cage. The client writes
`req/<id>.json` by rename, then polls for `rep/<id>.json`. The broker polls
`req/` every 200 ms; NFS between nodes shows a rename in about 0.1–0.2 s,
measured on MSI. This works whatever node the cage is on, with no relay
and no socket. The broker's heartbeat is `rep/.alive`.

Requests: `{"v":1, "id", "deadline"?, "verb", ...}`, `id` = `<digits>-<digits>`.
Replies: `{"v":1, "id", "ok":true, ...}` or
`{"v":1, "id", "ok":false, "code", "error"}`, with `code` one of
`bad_request`, `not_found`, `ambiguous`, `limit`, `not_ours`, `rex`,
`expired`, `duplicate` (for scripts, and later MCP tools).

Each request is handled at most once: the broker claims it by renaming it
into its own `work/` dir, refuses an id it has answered in the last ten
minutes, and drops a request past its `deadline` (the client sets 25 s, a
little under how long it waits). `open` is never retried, so one request is
at most one pane.

Version 1 verbs:

| verb | args | does |
|---|---|---|
| `open` | `label?`, `place` (right, below, tab, float), `bounds?` (float: `[x, y, w, h]`, fractions of the window; default `[0.1, 0.1, 0.8, 0.8]`), `from?`, `command?` | a rex pane running `srun --overlap --jobid J --pty apptainer exec … bash -l [-c command; exec bash -l]`, with `--shell=none` and no `--keep-open`; returns its id |
| `ls` | | the panes this broker opened |
| `send` | `target`, `text`, `submit?` | `rex send -b ID -- TEXT` (+ Enter) |
| `key` | `target`, `keys[]` | `rex send-key -b ID -- KEY…` |
| `read` | `target`, `lines?` | `rex capture` |
| `close` | `target` | `rex block close` |
| `edit` | `text`, `name?`, `from?`, `bounds?` (default `[0.17, 0.08, 0.66, 0.84]`) | writes `text` to `$S/panes/edit/<random>/<name>` (host only; `name` a plain file name, else `edit.txt`) and opens a focused float **on the host**, over `from`'s window, running `sh -c 'exec $CORRAL_HOST_EDITOR "$1"' sh FILE`; returns its id |
| `check` | `target` | `{open: bool}`: whether rex still has a pane this broker opened (`rex block inspect`, exit 3 = gone); a gone pane is forgotten. A gone `edit` pane also returns `text`, the file as the editor left it; its dir is removed and the focus goes back to `from` |

Rules:

- **Targets** are only the panes this broker opened, recorded in
  `$S/panes/state.json`. `$S/panes` is never mounted in the cage. The
  user's panes are never targets; the broker's home pane is only a place to
  put new panes next to.
- **Every verb on a pane is guarded** (`send`, `key`, `read`, `close`,
  and Enter after `send --enter` again): the pane's foreground process
  (rex `process`, then `/proc/<pid>/cmdline`, since the broker runs where
  rex does) must be `srun --jobid J … instance://I` carrying the pane's
  own `CORRAL_PANE_NONCE`, a random value made at `open` and kept in
  `state.json`. The user's own `corral apptainer shell` pane is the same
  srun without a nonce, so a stale or reused block id cannot point the
  broker at it. A pane whose cage shell ended has already closed
  (`--shell=none`); the check covers what is left.
- **Arguments:** ids and labels match `[A-Za-z0-9][A-Za-z0-9._:-]{0,79}`;
  text and keys go after `--`; commands come from fixed templates; the only
  cage-supplied string that runs is the pane's `command`, and it runs in
  the cage.
- **Bounds:** a request is at most 80 KiB, a `command` at most 4 KiB, text
  at most 64 KiB, no NUL, at most `panes.maxPanes` open panes; requests
  older than 60 s are dropped; files that are symlinks, not regular, or not
  owned by the user are dropped. Every rex call runs under a 10 s timeout.
  Requests are served one at a time, and doorbells wait while any request
  is queued.

Floats use rex's API: `rex api call session.new_layer` with a
`com.superlogical.terminal.shell` block (`shell = "none"`, the same
`sh -c` program as a split), in the session and window of the anchor
(`rex block inspect`). The broker treats a float like any other pane: same
nonce, same checks; `close` closes its block, and the empty layer goes
with it.

`corral-pane edit FILE` is the cage's `$VISUAL` (through the one-word
`corral-edit`), for Ctrl-G in Claude and Codex. It sends `edit` with the
file's text (at most 60 KB) from `$CORRAL_PANE`, polls `check` every 0.4 s
until the float is gone, writes the returned `text` over the file (through
a private `mktemp` file), and exits 0. A text that cannot be read back (over
64 KB, or no longer a regular file) comes as `edit_error`: the client says
so and exits 1, the file is unchanged, and the broker moves the edit dir to
`$S/panes/edit-kept/` for 7 days, with its path in `broker.log`. No broker, no
`$CORRAL_PANE`, no such file, a big one or a refused `edit`: the cage's
`$EDITOR` in place.

The editor is the host's: `apptainer.panes.editor`, else `$EDITOR` of
the broker (the shell that ran `corral apptainer shell`), else `vi`. Rex
starts panes with its server's bare environment, so the float gets
`PATH`, `HOME`, `LANG`, `XDG_*_HOME` and a few more from the broker
(`editor_env_names`), plus `apptainer.panes.editorEnv`; rex keeps a
pane's environment, so never secrets. The editor command rides in
`CORRAL_HOST_EDITOR`, never in the script. An edit pane is never ours
for `send`, `key`, `read` or `close` (its foreground is no cage srun),
so the cage cannot type into a host editor. `prune` leaves edit panes
for the `check` that collects their text (ten minutes at most), and asks
`rex block inspect` about any pane missing from the home session's list
before forgetting it, so a float over a shell in another rex session is
not dropped early. A broker restart drops edit panes and their files.

## Trust boundary

The cage runs as the user, so it can rewrite anything it can see, and the
broker runs as the user on the host. What the broker must never do is let
the cage steer a host file operation. Rules:

- **The mailbox and the bus are mounts of their own.** `$S/mbox/req`,
  `$S/mbox/rep` and `$S/bus` are bound at `/run/corral/panes/{req,rep}` and
  `/run/corral/bus`, after `/run/corral` (`$S/run`). Their host parents are
  not visible in the cage, and a mount point cannot be swapped for a link.
  (v2 first put them under `$S/run`: the cage could replace `req/` with a
  link to any host dir, and the broker would list and delete there.)
  Staging recreates the mount points in `$S/run` as real dirs.
- **Inside them the broker only touches leaf names it checked:**
  `<digits>-<digits>.json` in `req/` and `rep/`; it claims a request with a
  rename (which moves a link as a link), reads it with `read_untrusted`
  (lstat, open, same inode, ours, size, age), and writes replies by
  creating an `O_EXCL` file in its host-only `work/` and renaming it over
  the target, so it never writes through a name the cage made.
- **In the bus it reads, never writes,** and checks every directory on
  the way (`inbox`, `inbox/<agent>`, `new`) with `lstat`. What it reads
  only decides whether to ring; nothing read is typed.
- **Host-only state** (`$S/panes`: `state.json`, the lock, the log; and
  `$S/mbox/work`) is never mounted in the cage.

- **Edited text reaches a host editor.** `edit` puts cage-written text
  in a host file and opens the host's editor on it. The cage chooses
  neither the editor, its arguments nor the path (a random dir under
  the host-only `$S/panes`, a checked file name); an editor that runs
  code from a file's contents (modelines, say) would be the risk to
  weigh in `apptainer.panes.editor`.

## Broker lifetime

- **Started by `corral apptainer shell`** when it runs in rex
  (`$REX_BLOCK` set) and the policy has `apptainer.panes.enable`. It runs
  detached on that host. That pane becomes its home pane.
- **One per session:** a `lockf` on `$S/panes/broker.lock`. A second start
  sees a live holder's heartbeat and does nothing; a lock left by a crashed
  host is replaced after 90 s (docs/dev/slurm.md, "One broker, and a crashed
  node").
- **Ends** when the Slurm job ends (checked every 30 s with `squeue`: a
  state outside RUNNING, PENDING, CONFIGURING, COMPLETING, SUSPENDED and
  RESIZING, or "Invalid job id", means ended), when `$S/job.id` names
  another job, after 20 squeue failures in a row, or on SIGTERM. Opened
  panes die with the job.
- **The lock is on NFS** with server-side locking (`local_lock=none` on
  MSI's `/users`), so it holds across hosts.
- **After a crash**, a new broker reloads `state.json` and drops only the
  panes rex says are no longer ours; a pane rex could not answer for is
  kept, and checked again on use.
- **Log:** `$S/panes/broker.log`.

## Policy

```nickel
apptainer.panes = {
  enable | Bool | default = false,
  maxPanes | Number | default = 8,
}
```

## Where to extend

- **Another harness** (opencode, …): one row in the hook table. That means
  a hook-output formatter in the client and an installer in staging. The
  bus and the broker do not change.
- **Native delivery:** `codex queue --thread` and Claude Code's own
  cross-session messages could deliver without hooks. Add them as an
  adapter behind the same `msg` verb.
- **Another backend:** the bus is backend-neutral (agent ids are not pane
  ids). Docker shares `Apptainer.binds`, so it gets the same mounts, and
  only needs a broker variant whose pane command is `docker exec -it`. The
  microVM would need a mailbox share. Keep the trust boundary above: the
  mailbox as its own mount, leaf names only.
- **A faster transport:** when the cage is on the rex host, the mailbox
  could become a unix socket. The verb set and the client stay as they are.
- **More verbs:** add a parser case, a handler, a client case and a test;
  bump `v` only for incompatible changes.
- **MCP:** the client's verbs map one to one onto MCP tools (`list_agents`,
  `send_message`, `read_messages`, `open_pane`, …) if an agent should see
  them as tools instead of commands.

## What v1 taught us

- **Do not type into the user's panes.** They return to a host shell when
  the cage shell ends. A lease checked before a send cannot rule out a
  keystroke that lands just after, and flushing input only narrows the
  window.
- **A persistent `srun` stdio relay** couples the lifetimes of three
  processes, and adds buffering and framing problems. The file mailbox has
  none of that.
- **Typing message bodies into a TUI** is fragile, because pasted text and
  Enter race. Deliver through hooks; type only the doorbell.
- **`rex send -b ID TEXT`** reads a TEXT that starts with `-` as a flag.
  Always put `--` before cage-supplied words.
- **NFS caches a failed lookup.** On the cage's node, `[ -f rep/<id>.json ]`
  kept failing for about 30 s after the broker wrote the file. A directory
  listing is re-read, so the client polls with a glob.
- **`/proc` files report size 0.** Read them with `Util.read_proc_opt`,
  not `read_file_opt`.

## What the reviews taught us

- **A per-file check is not a trust boundary.** `read_untrusted` guarded
  the last path component; the cage owned every directory above it.
- **"srun into this job" is not "a pane I opened".** The user's own shell
  is one too. Hence the nonce.
- **`done` is not idle.** It may be a harness that has exited, with bash
  behind it. Ring only on `idle`, and type nothing the cage wrote.
- **Check the hook contract of each harness.** Codex drops plain stdout on
  PreToolUse and fails on it at Stop; mail drained there was lost.
- **Mark read after delivery, not before.** A hook killed by its timeout
  had already moved the mail.
- **`squeue -j` prints ended jobs.** A non-empty answer is not "alive".

## Tests

Unit (`test/test_apptainer.ml`, `panes`): request parsing and bounds
(ids, NUL, deadline); leading-dash ids, labels and text; reply fields; argv
shape (`--` before text); the pane script with `bash -n` and its nonce;
`is_pane_argv` against the user's own shell, another nonce and another
job; job states from squeue; mailbox reads that reject symlinks, oversize
files, stale and foreign files; `publish` over a planted link; the bus as
the broker reads it, with a linked inbox; the doorbell through `bash -n`
and bash itself; hook output per harness for an empty inbox, one message,
Stop and `stop_hook_active`; a body that tries to close the frame; a
malformed message; the 20-message cap; the codex hooks merge; the mounts.

Live (by hand, documented in `docs/dev/testing.md`): open a pane in a
running session; `msg` from Claude to Codex and back; doorbell only when
idle; no doorbell while a permission prompt is up; restart the broker with
panes open; end the job and see the broker exit.
