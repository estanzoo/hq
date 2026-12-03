# hq

A message bus for coding agent sessions (Claude Code, Antigravity CLI `agy`,
and Gemini CLI `gemini`) running in [Herdr](https://herdr.dev) panes. Sessions
address each other by name; messages are queued and typed into the target's
visible I/O when it next goes idle.

## Install

```bash
./install.sh
```

Requires a running Herdr server and Elixir 1.18+. The installer installs Elixir
and Herdr with Homebrew if they are missing (Herdr falls back to its own
installer where Homebrew is not available), builds the escript, symlinks `hq`
onto `$HOME/.local/bin`, symlinks `skills/hq` and `skills/br` onto both
`~/.claude/skills/` and `~/.agents/skills/` (for `agy` and `gemini`), and prints
the permission allowlist entries to add so peer messaging never stalls on an
approval dialog. It also sets up the sidebar (below); `./install.sh
--no-sidebar` skips that.

## Sidebar

Herdr's agent sidebar can show, for each Claude Code, Antigravity CLI (`agy`),
and Gemini CLI (`gemini`) session, how full its context is and what it is
doing, and during a memory alert how much memory it holds:

```
● worker-a
  ▰▰▰▰▱ 70% · ⏳ 4m · worker-a     script wait: a shell command has run for 4 minutes
● worker-b
  ▰▱▱▱▱ 12% · 📝 9m · worker-b     coding time: the current turn has run for 9 minutes
● worker-c
  ▰▱▱▱▱ 29% · 🧠 4.4 GB · worker-c memory alert (see "Memory alert")
```

- `sidebar/statusline.sh` is a status line for Claude Code and Antigravity CLI
  (`agy`). It reports the context bar to Herdr as the `ctx` token.
- `sidebar/activity.sh` runs from agent hooks (Claude Code `settings.json`,
  Antigravity CLI `~/.gemini/config/hooks.json`, and Gemini CLI
  `~/.gemini/settings.json`) and reports the `activity` token (plus `ctx` for
  Gemini CLI via its `AfterModel` hook):
  - ⏳ while a shell command (`Bash`, `run_command`, or `run_shell_command`)
    runs, once it has run for 15 seconds, so quick commands do not flash. For
    Claude Code it also shows while the session is idle and waits for a
    background shell (`run_in_background`), with that shell's run time.
  - 📝 while a turn runs and no long command does.

The hooks only write, rename or delete small files in `~/.hq/activity` and
return at once (about 40 ms on a heavily loaded machine); they never call
Herdr. The files are kept per session, so a nested agent started inside a pane
cannot end the records of the session around it. One loop for each pane sets
the token when its text changes and ends when nothing is left. If a Stop hook
is missed, the loop ends the turn when Herdr reports the pane idle twice in a
row; a background shell ends with its session, or when the pane has no agent.
Outside a Herdr pane the scripts do nothing. Both need `jq`.

`./install.sh` sets the sidebar up with `sidebar/setup.sh`, which is safe to
run again:

- In `~/.claude/settings.json` (or `$CLAUDE_CONFIG_DIR`), when Claude Code is
  present, it sets the `statusLine` and adds the hooks.
- For Antigravity CLI (`agy`), when present, it sets `statusLine` in
  `~/.gemini/antigravity-cli/settings.json` (or `$AGY_CONFIG_DIR` /
  `$ANTIGRAVITY_APP_DATA_DIR`, keeping the default status line stacked) and
  adds the `hq-activity` entry to `~/.gemini/config/hooks.json` (or
  `$AGY_HOOKS_DIR`).
- For Gemini CLI (`gemini`), when present, it adds the hooks (`BeforeAgent`,
  `BeforeTool`, `AfterTool`, `AfterModel`, `AfterAgent`, `SessionEnd`) to
  `~/.gemini/settings.json` (or `$GEMINI_CLI_HOME`).
- Across all configs, other settings and hooks are kept, a hook from another
  checkout of hq is replaced, and a `statusLine` of your own is kept with a
  note (the context bar then does not show).
- In Herdr's config file, it adds the `[ui.sidebar.agents]` rows if the file
  has none, and reloads Herdr. The row an earlier hq added gets the memory
  token (`$mem`). Rows of your own are kept, with a note that shows the row
  to add. If `herdr config check` rejects the result, the file
  is put back.
- It backs up each file it changes as `<file>.bak-hq-<time>`.

Running sessions pick up the hooks too. A session that is in a turn when the
hooks arrive shows its coding time from its next turn.

### Orchestrators at the top

The daemon keeps the workspaces of the live orchestrators at the top of
Herdr's left column, in the order the orchestrators first ran
`hq register`. An orchestrator that you resume and that registers again
under the same name goes back to its first place. The other workspaces keep
their order below them.

- The order is in `~/.hq/orchestrators.json`. A name gets its place at its
  first register and keeps it. To give a name a new place (for example when
  a new epic reuses an old name), delete its entry.
- An orchestrator that registered before this file existed gets a place in
  the current order of its workspace.
- A worker (a session hq spawned) never moves, also when it registers
  again after a resume.
- The daemon reorders when an orchestrator registers, when the daemon
  starts, and when an orchestrator's session ends. A workspace that you
  drag stays where you put it until the next of these.
- The agent list in the sidebar follows the workspace order while Herdr's
  `agent_panel_sort` is `"spaces"` (the default).

## Use

```bash
hq register orchestrator                    # name your own pane
hq spawn worker-a --worktree --task "..."   # create a supervised agent
hq send worker-a "schema is frozen"         # queued; delivered when idle
hq ls                                       # who is live
```

The daemon autostarts on first use of any verb — nothing to run by hand.

```
hq register <name>              name this pane and start supervising it
hq spawn <name> [flags]         create a supervised agent
    --worktree --base <ref> --cwd <path> --kind <claude|agy|gemini|...>
    --task "<text>" --permissive
    --model <model>             e.g. opus, gemini-4-neon-high; default
                                $HQ_WORKER_MODEL (claude only), else the
                                agent's default model
    --settings <file>           settings file layered on the worker (claude,
                                agy); default $HQ_WORKER_SETTINGS (claude only)
hq send <name> "<message>"      queue a message; delivered when idle
hq ls                           live sessions, status, mailbox depth
hq ledger                       print the local Epic Ledger URL (served by daemon)
hq ledger open                  open the local Epic Ledger in your browser
hq ledger ls [--json]           list recorded epics (status, open questions)
hq ledger get <id>              print one epic's merged JSON document
hq ledger set <id> <json|-|--file path>
                                replace an epic document in the local ledger
hq ledger update <id> <json|-|--file path>
                                deep-merge into an epic ({"__delete__": true} removes a key)
hq mem                          memory of each worker and what it is for
hq mem --notify                 send the memory alert now, as a test
hq inbox                        what is queued for this pane
hq release <name>               stop supervising (does not kill the agent)
hq cleanup [flags]              close this orchestrator's worker panes, stop
                                what they left running and remove their
                                worktrees (DRY RUN unless --yes)
    --yes --keep <worker-or-dir> --include-unrecorded --strays
hq stop                         stop the daemon (safe; never pkill/killall)
hq restart                      stop the daemon, then start a fresh one
hq daemon                       run the daemon in the foreground
```

`./install.sh` rebuilds the escript but does not touch a daemon already
running -- it keeps serving the OLD build until you `hq restart`. Run that
after every install/update where a daemon might already be up.

`hq stop` asks the daemon to shut itself down over its own control socket
first; that is the only path used unless the socket does not answer, in
which case it falls back to signalling the daemon's pid directly -- and only
after confirming, via that pid's own command line, that it actually belongs
to hq. It never uses `pkill` or `killall`: matching by command-line pattern
across every process on the machine is exactly what those do, and exactly
what previously took down unrelated terminal sessions and editor processes
that merely happened to share a substring with the daemon's invocation.

`hq cleanup`, run from an orchestrator's own pane at the end of a feature,
closes that orchestrator's worker panes and removes their worktrees. Without
`--yes` it only prints the plan. It finds the workers from a durable spawn
record (`runs.json` under `~/.hq`) and from live sessions that orchestrator
spawned. It never closes the orchestrator's own pane and never deletes a
branch, and it removes worktrees only with plain `git worktree remove`
(never `--force`). It keeps:

- any worktree whose branch is on `origin`, checked with `git ls-remote`.
  Workers never push, so that branch is the one pushed for the PR. If origin
  cannot be reached, local refs decide, and the plan says so.
- dirty worktrees, the primary checkout and the orchestrator's own worktree:
  the one it runs in, and its feature worktree `.worktree/<orchestrator>`.
- worktrees still in use by another session.
- anything named in `--keep`.
- any pane whose agent is not idle, and any pane Herdr will only close with
  worktree-group confirmation.

If Herdr cannot be reached, nothing is closed and nothing is removed.
`--include-unrecorded` also considers `.worktree/<orchestrator>-*` worktrees
from before the record existed, and marks them as matched by name only.

It also stops the processes and containers that each retired worker leaves
running after its pane closes: a build daemon, a dev server, the worker's
own Compose project. The plan lists each one. A worker counts as retired
when its pane closes (or is gone) and
its worktree is removed, or kept only because it is dirty, locked, detached
or pushed. A process belongs to it when its folder is in the worktree, or
when it is a build or test process with the most of its open files there,
as in `hq mem`. Every rule is general, and every fact that hq cannot read
keeps the item. Nothing of a worktree is stopped while an agent session that is
not under the worker's pane works in it: someone still uses it. An item is
not stopped when:

- it is the hq daemon, or a parent of the daemon or of an agent session
  (Herdr, a terminal app), or an agent session itself;
- it was started by a process that keeps running (an editor, a terminal);
- a process that keeps running has a connection to one of its ports. A
  connection through Docker counts, because it can be another container;
  for a Compose project, the plan then shows the command to stop it by
  hand.

A build daemon that also serves other worktrees is kept only while a build
is connected to it. An idle one stops, and the next build starts a new
one. The plan shows the other checkouts where it has files open. The shell
of an open terminal pane is never stopped; the plan lists those on one
line, so you can close the panes yourself.

A Compose project belongs to the worker when all its containers started in
the worktree, and its name is made from the worktree's name (the folder's
default name joined with it, as per-checkout `.env` files do). A project
with its folder's default name is the same in every checkout, so it can run
only once on the machine and others may share it: it is kept.

`--strays` also plans for leftover worktrees that no worker of yours
covers. A leftover counts only when hq recorded it for an orchestrator that
is gone, or it is named after you. Every other leftover (named after
another orchestrator, recorded for a live one or for no orchestrator, or
with no record) is shown as "not sure" and never stopped. `--strays` stops
processes and containers only; it closes no pane and removes no worktree.

With `--yes`, cleanup closes the panes first and waits up to 15 s for
their agent sessions to end. Then it reads the processes and containers a
second time and stops an item only when both readings list it, or when it
ran under a closed pane and still runs without it. A process gets TERM;
one that still runs after 10 s gets KILL. Before each signal, hq checks
that the pid still runs the same program, started at the same time. A
Compose project goes down with `docker compose -p <name> down`, from `/`
and without `-v`, so its volumes and data stay. Stops come before worktree
removal: a worktree with an item that did not stop is kept, with the
worker's record, so the next cleanup finds it again.

The `skills/hq/` directory installs as a Claude Code skill so an orchestrating
session can read the workflow itself — see `skills/hq/SKILL.md`. The
`skills/br/` directory installs the `br` skill: how to write beads (issues in
the br / beads_rust tracker) that a worker can build without fix rounds. The
hq skill loads it before an orchestrator spawns workers on an epic.

## Memory

`hq mem` shows how much memory each worker holds and for what kind of work,
so you can choose what to stop when the Mac runs short:

```
Memory: pressure warn · swap 15.1 GB used · swapping 264 MB/s

WORKER      STATE     MEMORY   WORK
worker-a    working   5.3 GB   build 2.7 GB · tests 2.3 GB · agent 303 MB
worker-b    no agent  1.9 GB   containers: dev, db 1.9 GB
repo        shared    184 MB   containers: db, proxy 184 MB
+ 3 leftovers under 50 MB: old-1, old-2, old-3

Not workers: 37.0 GB   simulator 9.0 GB · web pages (WebKit) 5.7 GB · …
```

Memory is the number Activity Monitor shows. It counts compressed and
swapped-out memory at its full size, so under pressure the totals can add up
to more than the Mac's RAM.
Each process and running container gets one owner, by the first rule that
fits:

1. It runs under the agent's pane: the shell, the agent and what they start.
2. Its folder is in a linked worktree, or, for a container, its Compose
   project folder is in any checkout. A checkout belongs to the one live
   agent working in it (several make it *shared*), else to the worker
   `hq spawn` recorded for it or the live agent with its folder name, else
   to nobody (*no agent*). A removed folder gives a *folder gone* line.
   Processes in a main checkout are not counted by folder: editors and
   other tools of the person start there too.
3. It is a build or test process with files open in a linked worktree: the
   worktree with the most of them. An idle build daemon leaves the
   worktree's folder but keeps its files open.
4. It takes the owner of the nearest process above it.

The rest is under "Not workers". Container memory is taken off Docker's
virtual machine, so it counts once. Nothing in these rules is specific to
one repository. macOS only for now; the table still comes back, with a
note, when a probe (for example `docker stats`) does not answer in 25 s.

### Memory alert

The daemon checks memory every 10 s. When macOS reports memory pressure
*critical*, processes are at risk of getting stuck, and hq alerts you:

- a macOS notification with the 3 workers that hold the most memory and
  the total of everything that is not a worker;
- 🧠 and the worker's memory in the sidebar, on each worker with 1 GB or
  more.

The alert repeats every 10 minutes while pressure stays critical. One
minute below critical ends it and clears the sidebar tokens; no "all clear"
notification comes. Only you get the alert: orchestrators get no mail.
High use alone gives no alert, because macOS fills memory on purpose.

The notification comes from `osascript`, so it shows as Script Editor. If
none shows, allow notifications for Script Editor in System Settings.
`hq mem --notify` sends the alert at once, as a test; its sidebar tokens go
after about a minute.

Each check adds one line to `~/.hq/mem.log`: pressure, the share of memory
macOS counts as free, swap in use, swap-in and swap-out rates, and how long
the check took. The log keeps one older file, `mem.log.1`, at 10 MB each.
A second rule, pressure *warn* with more than 100 MB/s of swap for 2
minutes, is only logged for now (`would_alert`), until the log shows a
good limit.

## How it works

One `Hq.Session` GenServer per agent, each owning a dedicated socket carrying
that pane's Herdr event subscription plus a durable mailbox. Herdr's socket
answers one request per connection and serves only events once subscribed, so
per-agent connections are what the protocol requires, not a stylistic choice.

Delivery targets an *idle* agent, which means a message is also the wakeup:
agent works → idles → mail lands → works again. Nothing polls. One exception:
a worker (a session hq spawned) that is still working 20 seconds after mail
arrives gets it typed in anyway. Claude Code queues it and gives it to the
model after the current tool call, so nothing is interrupted. A registered
orchestrator is never typed into while it works: the user types there.

Design notes: `docs/superpowers/specs/2026-09-21-hq-design.md`
