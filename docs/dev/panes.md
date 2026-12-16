# Rex panes and the agent bus

Status: v2, implemented for the Apptainer backend (`lib/panes.ml`). The v1 prototype (an srun
stdio relay, plus typing into the user's own shell panes) was dropped after
review. See [What v1 taught us](#what-v1-taught-us).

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
 │ corral panes-broker       │  $S/run/     │ cage (apptainer instance)      │
 │  · polls panes/req/       │◄────NFS─────►│  /run/corral/panes/{req,rep}/  │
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
| `CORRAL_AGENT` | the bus address: `$CORRAL_PANE`, or `sh-<pid>` when a shell has no pane | `profile.sh` |
| `CORRAL_LABEL` | a short name (`reviewer`, `tests`) | `--label` on open; else unset |

An agent registers at SessionStart as `bus/agents/<agent>.json`, with
`{id, label, harness, pane, started}`. A recipient is addressed by id or by
a unique label.

## Bus layout (in the cage, `/run/corral/bus/`)

```
agents/<agent>.json          registry (hook SessionStart; refreshed on use)
inbox/<agent>/new/<msg>.json unread; written with mktemp + rename
inbox/<agent>/cur/<msg>.json delivered (kept: history)
log.jsonl                    append-only: every message sent
```

A message: `{"v":1, "id", "from", "from_label", "to", "body", "sent_at"}`.
`<msg>` = `<unix-ns>-<random>`, so names sort by time.

The bus is in the cage's trust domain. Any agent in the cage can read any
inbox, as it can read `/work`. The bus orders and delivers messages. It does
not isolate agents from each other: they already share a filesystem.

## Delivery (hooks)

`corral-pane hook <harness> <event>` is the only hook command. It exits fast
when the inbox is empty: one `ls`, no jq.

| harness | installed by | events | injection |
|---|---|---|---|
| claude | `claude` shim: `--settings /etc/corral/claude-settings.json` | SessionStart, UserPromptSubmit, PostToolUse, Stop | JSON `hookSpecificOutput.additionalContext`; Stop with mail → `{"decision":"block","reason":…}` so the agent reads it before stopping |
| codex | `init.sh` writes `$CODEX_HOME/hooks.json` (cage-owned) | SessionStart, UserPromptSubmit, PreToolUse, Stop | plain text on stdout |

Messages are wrapped as `<corral_messages>…</corral_messages>`, one block
per message with sender id and label. The text tells the agent the messages
come from other agents, not from the user.

Codex asks once to trust new hooks. corral does not pass
`--dangerously-bypass-hook-trust`.

## Doorbell (the only thing typed into a terminal unasked)

An agent that is idle runs no hooks, so it needs a wake-up. Each second the
broker checks every pane it opened:

1. Is there anything in `bus/inbox/<pane>/new/` that has not been rung yet?
2. Does rex report the pane's `program_status` as `idle` or `done`? Never
   `working` or `blocked`: a blocked agent is waiting on a permission
   prompt, and typed text would answer it. Claude Code reports this state
   natively over OSC 7501.
3. Is the pane's foreground process still our `srun --jobid J`?

If all three hold, it types one fixed ASCII line plus Enter, for example:
`[corral] 2 new messages from reviewer. They are in your context; if not, run corral-pane inbox.`
Senders' labels are sanitized: printable ASCII only, at most 40 characters.
That prompt fires UserPromptSubmit, which drains the inbox into context.

The user's own `corral apptainer shell` pane never gets a doorbell: it can
fall back to a host shell. An agent there still gets its mail through hooks,
on its next prompt or tool call.

## Pane verbs (the broker)

Transport: a file mailbox in `$S/run/panes/` (`/run/corral/panes/` in the
cage). The client writes `req/<id>.json` with mktemp + rename, then polls
for `rep/<id>.json`. The broker polls `req/` every 200 ms; NFS between
nodes shows a rename in about 0.1–0.2 s, measured on MSI. This works
whatever node the cage is on, with no relay and no socket.

Requests: `{"v":1, "id", "verb", ...}`. Version 1 verbs:

| verb | args | does |
|---|---|---|
| `open` | `label?`, `place` (right, below, tab), `from?`, `command?` | a rex pane running `srun --overlap --jobid J --pty apptainer exec … bash -l [-c command; exec bash -l]`, with `--shell=none` and no `--keep-open`; returns its id |
| `ls` | | the panes this broker opened |
| `send` | `target`, `text`, `submit?` | `rex send -b ID -- TEXT` (+ Enter) |
| `key` | `target`, `keys[]` | `rex send-key -b ID -- KEY…` |
| `read` | `target`, `lines?` | `rex capture` |
| `close` | `target` | `rex block close` |

Rules:

- **Targets** are only the panes this broker opened, recorded in
  `$S/panes/state.json`. `$S/panes` is never mounted in the cage. The
  user's panes are never targets; the broker's home pane is only a place to
  put new panes next to.
- **Every keystroke is guarded:** before `send`/`key`, the pane's
  foreground process (rex `process`) must be `srun` with our job id. A
  pane whose cage shell ended has already closed (`--shell=none`). The
  check covers what is left.
- **Arguments:** ids and labels match `[A-Za-z0-9][A-Za-z0-9._:-]{0,79}`;
  text and keys go after `--`; commands come from fixed templates; the only
  cage-supplied string that runs is the pane's `command`, and it runs in
  the cage.
- **Bounds:** a request is at most 80 KiB, a `command` at most 4 KiB, text
  at most 64 KiB, at most `panes.maxPanes` open panes; requests older than
  60 s are dropped; files that are symlinks, not regular, or not owned by
  the user are dropped. Every rex call runs under a 10 s timeout. Requests
  are served one at a time, so a slow rex call delays the next request by
  at most that much.

## Broker lifetime

- **Started by `corral apptainer shell`** when it runs in rex
  (`$REX_BLOCK` set) and the policy has `apptainer.panes.enable`. It runs
  detached on that host. That pane becomes its home pane.
- **One per session:** a `lockf` on `$S/panes/broker.lock`. A second start
  sees the lock and does nothing.
- **Ends** when the Slurm job ends (checked every 30 s with `squeue`), or on
  SIGTERM. Opened panes die with the job.
- **After a crash**, a new broker reloads `state.json` and keeps only panes
  rex still lists whose foreground is still our srun.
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
- **Another backend:** the bus is backend-neutral (any cage with a shared
  `/run/corral`). Docker only needs a broker variant whose pane command is
  `docker exec -it`. The microVM would need a mailbox share.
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

## Tests

Unit (`test/test_apptainer.ml`, `panes`): request parsing and bounds;
leading-dash ids, labels and text; argv shape (`--` before text); the pane
script with `bash -n`; mailbox reads that reject symlinks, oversize files,
stale and foreign files; doorbell sanitizing; hook output per harness for
an empty inbox, one message and Stop.

Live (by hand, documented in `docs/dev/testing.md`): open a pane in a
running session; `msg` from Claude to Codex and back; doorbell only when
idle; no doorbell while a permission prompt is up; restart the broker with
panes open; end the job and see the broker exit.
