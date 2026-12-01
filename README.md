# hq

A message bus for Claude Code sessions running in [Herdr](https://herdr.dev)
panes. Sessions address each other by name; messages are queued and typed into
the target's visible I/O when it next goes idle.

## Install

```bash
./install.sh
```

Requires a running Herdr server and Elixir 1.18+. The installer installs Elixir
and Herdr with Homebrew if they are missing (Herdr falls back to its own
installer where Homebrew is not available), builds the escript, symlinks `hq`
onto `$HOME/.local/bin` and `skills/hq` onto `~/.claude/skills/hq`, and prints
the permission allowlist entry to add to `~/.claude/settings.json` so peer
messaging never stalls on an approval dialog. It also sets up the sidebar
(below); `./install.sh --no-sidebar` skips that.

## Sidebar

Herdr's agent sidebar can show, for each Claude Code session, how full its
context is and what it is doing:

```
● worker-a
  ▰▰▰▰▱ 70% · ⏳ 4m · worker-a     script wait: a Bash command has run for 4 minutes
● worker-b
  ▰▱▱▱▱ 12% · 📝 9m · worker-b     coding time: the current turn has run for 9 minutes
● worker-c
  ▰▱▱▱▱ 29% · worker-c             idle
```

- `sidebar/statusline.sh` is a Claude Code status line. It reports the
  context bar to Herdr as the `ctx` token.
- `sidebar/activity.sh` runs from Claude Code hooks and reports the
  `activity` token:
  - ⏳ while a Bash command runs, once it has run for 15 seconds, so quick
    commands do not flash. It also shows while the session is idle and waits
    for a background shell (`run_in_background`), with that shell's run time.
  - 📝 while a turn runs and no long command does.

The hooks only write, rename or delete small files in `~/.hq/activity` and
return at once (about 40 ms on a heavily loaded machine); they never call
Herdr. The files are kept per session, so a `claude` started inside a pane
cannot end the records of the session around it. One loop for each pane sets
the token when its text changes and ends when nothing is left. If a Stop hook
is missed, the loop ends the turn when Herdr reports the pane idle twice in a
row; a background shell ends with its session, or when the pane has no agent.
Outside a Herdr pane the scripts do nothing. Both need `jq`.

`./install.sh` sets the sidebar up with `sidebar/setup.sh`, which is safe to
run again:

- In `~/.claude/settings.json` (or `$CLAUDE_CONFIG_DIR`), it sets the
  `statusLine` and adds the hooks. Other settings and hooks are kept, and a
  hook from another checkout of hq is replaced. A `statusLine` of your own is
  kept, with a note; the context bar then does not show.
- In Herdr's config file, it adds the `[ui.sidebar.agents]` rows if the file
  has none, and reloads Herdr. Rows of your own are kept, with a note that
  shows the row to add. If `herdr config check` rejects the result, the file
  is put back.
- It backs up each file it changes as `<file>.bak-hq-<time>`.

Running sessions pick up the hooks too. A session that is in a turn when the
hooks arrive shows its coding time from its next turn.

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
    --worktree --base <ref> --cwd <path> --kind <kind>
    --task "<text>" --permissive
hq send <name> "<message>"      queue a message; delivered when idle
hq ls                           live sessions, status, mailbox depth
hq mem                          memory of each worker and what it is for
hq inbox                        what is queued for this pane
hq release <name>               stop supervising (does not kill the agent)
hq cleanup [flags]              close this orchestrator's worker panes and
                                remove their worktrees (DRY RUN unless --yes)
    --yes --keep <worker-or-dir> --include-unrecorded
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
- dirty worktrees, the primary checkout and the orchestrator's own worktree.
- worktrees still in use by another session.
- anything named in `--keep`.
- any pane whose agent is not idle, and any pane Herdr will only close with
  worktree-group confirmation.

If Herdr cannot be reached, nothing is closed and nothing is removed.
`--include-unrecorded` also considers `.worktree/<orchestrator>-*` worktrees
from before the record existed, and marks them as matched by name only.

The `skills/hq/` directory installs as a Claude Code skill so an orchestrating
session can read the workflow itself — see `skills/hq/SKILL.md`.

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

1. It runs under the agent's pane: the shell, Claude and what they start.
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
