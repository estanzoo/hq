---
name: hq
description: Use when coordinating several coding agent sessions (Claude Code, Antigravity CLI `agy`, or Gemini CLI `gemini`) as an orchestrator — running an epic across parallel worker agents, spawning workers in worktrees, or sending a message to another named session. Requires a running Herdr server and the hq daemon.
---

# hq — coordinating parallel sessions

`hq` lets coding agent sessions running in Herdr panes message each other.
Messages are queued and typed into the target session's visible I/O when it
next goes idle, so an arriving message is also the target's wakeup. A worker
that is still working 20 seconds later gets the message anyway, after its
current tool call. `hq`
autostarts its own daemon on first use — you never start it by hand.

`hq stop` and `hq restart` exist for the rare case the daemon itself needs to
come down (usually: picking up a new build after `./install.sh`, which does
NOT reload a daemon that is already running). `hq stop` asks the daemon to
shut itself down over its own control socket; never reach for `pkill` or
`killall` here — matching a running process by a command-line pattern across
the whole machine is exactly what has previously killed unrelated terminal
sessions and editor processes that merely shared a substring with the
daemon's own invocation.

## Check you can use it

```bash
test -n "${HERDR_PANE_ID:-}" && hq ls
```

If `HERDR_PANE_ID` is unset you are not in a Herdr-managed pane; say so and
stop.

## Naming: register yourself first

hq names are **global to the machine**, not per-orchestrator — one daemon is
shared by every session in every Herdr pane. Two orchestrators running at once
cannot share a name, and if you register one another live orchestrator holds,
`hq register` fails. The fix is to pick a different name, never to proceed
unregistered: an unregistered orchestrator is unaddressable, so its workers
cannot report back to it.

**The convention, which keeps every name in a run self-identifying:**

- **Orchestrator** — a shortened form of the epic you are running. Strip the
  `plan-` prefix and the random suffix, then shorten what is left until it is
  recognisable but brief.
- **Workers** — the orchestrator's name plus a suffix identifying which agent
  it is. Use the bead it implements when there is one, so a name says both
  which run it belongs to and which task it holds.

```
epic          plan-custom-actions-ingress-y2w
orchestrator  ca-ingress
workers       ca-ingress-1   ca-ingress-3   ca-ingress-4
```

```bash
hq register ca-ingress
hq spawn ca-ingress-1 --worktree --base <feature branch> --cwd "$PWD" --task "..."
```

Two constraints to respect when you shorten:

- A name must match `[a-z][a-z0-9_-]{0,31}` — **32 characters**. The suffix
  has to fit too, so keep the orchestrator name to roughly 20 characters or
  fewer. `ca-ingress` leaves plenty; `custom-actions-ingress` leaves almost
  none.
- Names must be unique among *live* agents only. A finished run frees its
  names, so you may reuse a slug once its sessions are gone.

Register before spawning anyone. If it fails with `name_taken`, the error
names what currently holds it — shorten differently and register again.

**When you are resumed, register again under your old name** before anything
else. hq then sends your workers' reports to this session, and the daemon
puts your workspace back in its first place at the top of Herdr's left
column (orchestrators are kept there in the order they first registered).

## Record yourself in the epic ledger

The user keeps a record of every epic in the local **hq Epic Ledger**, served
by the `hq` daemon (`hq ledger` prints the URL; `hq ledger open` opens it in
the browser, where updates appear live). It tracks each epic's orchestrator,
its workers, the command that reopens each conversation, and what waits on the
user. You keep your own epic's entry current, and you are its only writer.
Create it the moment you register.

Read and write with `hq ledger` (works identically from Claude Code, `agy`,
and `gemini`). Your document id is the epic's bead id:

```bash
hq ledger get <epic-id>                        # print current JSON (exits 1 if missing)
hq ledger set <epic-id> - <<'JSON'             # create or replace the epic document
{ ... }
JSON
hq ledger update <epic-id> - <<'JSON'          # deep-merge into the epic document
{ ... }
JSON
```

Inline JSON (`hq ledger update <epic-id> '{"status":"landed"}'`) and
`--file <path>` are also accepted. Each write appends a JSON line
(`{"doc_id": "...", "op": "set" | "update", "data": {...}}`) to
`~/.hq/ledger-pending.jsonl`, which the daemon replays in order on top of
`~/.hq/ledger-export/epics/*.json` and pushes to open browsers immediately.

**Rules for every write**

- **Write one entry at a time.** Workers live under `workers.<worker-name>`,
  your sessions under `sessions.<session-id>`, and what waits on the user
  under `questions.<id>`. An `update` deep-merges nested objects, so writing
  one worker, or one field of one worker, never touches the others. Never
  resend the whole `workers`, `sessions` or `questions` map — you would
  overwrite entries you did not mean to change. The one exception is the
  priorities in write 7.
- **Deleting a key:** pass `{"__delete__": true}` as that key's value in an
  `update` (used to remove `priority` on closed questions).
- **Time** is ISO 8601 UTC: `date -u +%Y-%m-%dT%H:%M:%SZ`.
- **Your session id and kind:**
  - Claude Code: `$CLAUDE_CODE_SESSION_ID`, `"kind": "claude"`
  - Antigravity CLI (`agy`): `$ANTIGRAVITY_CONVERSATION_ID`, `"kind": "agy"`
  - Gemini CLI (`gemini`): has no session id; omit the `sessions` entry (use
    `"sessions": {}` on `set`).
  Recording your session id and `kind` lets the ledger show the exact reopen
  command (`claude --resume <id>` or `agy --conversation <id>`).

**1. When you register.** Check `hq ledger get <epic>` first: an epic can be
resumed by a new orchestrator, and its entry may already exist.

- If it does not exist, run `hq ledger set <epic> - <<'JSON'`:

  ```json
  {
    "epic": "<epic bead id>",
    "title": "<epic title, from br show>",
    "orchestrator": "<the name you registered>",
    "repo": "<absolute path of the repository root>",
    "status": "running",
    "source": "self-reported",
    "started_at": "<now>",
    "updated_at": "<now>",
    "sessions": {
      "<your session id>": {
        "cwd": "<absolute $PWD>",
        "started_at": "<now>",
        "kind": "<claude or agy>"
      }
    },
    "workers": {}
  }
  ```

  (For a `gemini` orchestrator, set `"sessions": {}`.)

- If it exists, run `hq ledger update <epic> - <<'JSON'` with
  `"status": "running"`, `"orchestrator"`, `"updated_at"`, and your own entry
  under `sessions` (when you have a session id).

**2. When you set up the feature worktree** (step 2 below), `hq ledger update`
`feature_branch` and `feature_worktree` (absolute path).

**3. When you spawn a worker**, after `hq spawn` succeeds, `hq ledger update`:

```json
{
  "updated_at": "<now>",
  "workers": {
    "<worker name>": {
      "name": "<worker name>",
      "kind": "<claude, or the --kind you passed>",
      "bead": "<bead id>",
      "bead_title": "<bead title>",
      "branch": "<its branch, from git worktree list>",
      "base": "<the --base you passed>",
      "worktree": "<absolute worktree path>",
      "spawned_at": "<now>",
      "status": "running",
      "worktree_exists": true
    }
  }
}
```

Every worker's `--task` ends with the closing text in step 4 below. Its last
sentence asks `claude` and `agy` workers for their session id.

**4. When a worker reports it is done**, `hq ledger update` its entry with
`session_id` (from its `session:` line), `"status": "done"`, `finished_at`,
and the epic's `updated_at`. If a `claude` or `agy` worker's report has no
`session:` line, ask for it with `hq send` before you record it. Other kinds
(such as `gemini`) have no session id to echo: record them without one and do
not ask.

**5. When the work lands** (step 7 below), `hq ledger update`
`"status": "landed"`, `landed_at`, `landed_commits`, and `"landed": true` on
each worker whose branch is now inside the feature branch.

**6. At cleanup** (step 8 below), for each worktree `hq cleanup --yes`
removed, `hq ledger update` that worker's `"worktree_exists": false`. The
ledger then shows the command that recreates the worktree before reopening it.

**7. When you put something to the user**, write it to the ledger in the same
turn. This covers each numbered question and each action only the user can
do: a merge, a deploy, a command only they run, a hands-on check. The user
reads the open ones on the ledger page and answers in the chat.
`hq ledger update <epic> - <<'JSON'`:

```json
{
  "updated_at": "<now>",
  "questions": {
    "248": {
      "id": "248",
      "kind": "question",
      "text": "Merge PR 108 (fitto-hq: the ledger records open questions) into main?",
      "options": ["yes", "no"],
      "recommended": "yes",
      "status": "open",
      "priority": 1,
      "asked_at": "<now>"
    },
    "247": { "priority": 2 }
  }
}
```

- The key and `id` are the number you use in the chat, or a short slug for
  an action without one (`deploy-api`). Letters, digits and hyphens only.
- `kind` is `question` or `owner_action`. Leave out `options` when there are
  none, and `recommended` when you have no recommendation.
- Write `text` so it stands alone, without the chat around it. Name the PR,
  branch, worker or command it is about.
- When the user answers, in the same turn `hq ledger update` that entry's
  `answer` (their answer, in a few words), `answered_at` and
  `"status": "answered"`. An owner action they report done gets
  `"status": "done"` instead.
- An empty or unclear answer closes nothing. The entry stays `open`; ask again.
- When you drop a question, set `"status": "dropped"`. When you replace it,
  also set `replaced_by` to the new id, and give the new one its own entry.
- Never write secrets, keys, tokens or personal data (body measurements,
  health, addresses) into an entry. Say what is needed, not the value.
- `priority` is an integer, 1 = first, and only open entries have it. Each
  time you write a question entry (a new item, an answer, a dropped item),
  number every open entry again in the same `update`, 1 to n with no gap.
  This is the one write that names several entries: for the other open
  entries send only `priority`, never the whole map.
- Order: first what blocks a worker now, then what the owner's next step
  needs, then the rest; a deadline moves an item up.
- A closed entry loses its priority: `"priority": {"__delete__": true}`.

If `hq ledger` cannot be reached (for example, in a restricted environment),
append the same JSON line (`{"doc_id": "...", "op": "set" | "update", "data": {...}}`)
directly to `~/.hq/ledger-pending.jsonl`; the ledger picks it up automatically.

## Running an epic

You own all the policy. `hq` only moves messages and starts agents — it never
merges branches. Merging, when a task needs it, is your job.

### 1. Read the epic and its dependency graph

```bash
br --db ~/beads-planning/.beads/beads.db show <epic>       # what the epic is
br --db ~/beads-planning/.beads/beads.db dep tree <epic>   # which task waits on which
br --db ~/beads-planning/.beads/beads.db dep list <task>   # what one task waits on
```

Write `--db` in every `br` command. Do not put it in a shell variable: each
Bash call starts a new shell, so the variable is gone in the next call, and
zsh does not split `$VAR` into a command and its arguments.

The dependency graph decides everything below. Read it before spawning anyone.

**Check the beads before you spawn.** Load the `br` skill and run its section 6
("Before any worker starts") on the epic: `br lint` reports nothing, every
"every / all / never" list comes from a code search, every open decision is
settled. A gap in a bead becomes a fix round for its worker. Fix the beads
first, with a read-only research worker if a list is missing.

### 2. Set up your feature worktree

Every epic has exactly one **feature branch** — the branch its PR will come
from — checked out in a worktree named after you, `.worktree/<your-name>`. All
of the epic's work ends up there, so the finished result can be read in one
place instead of on whichever worker happened to run last.

- If the user names a feature branch, or the epic already has one (often the
  branch its spec was written on), use that.
- Check where it is checked out with `git worktree list`. If it is already at
  `.worktree/<your-name>`, use it. If it is not checked out anywhere, check it
  out there:

  ```bash
  git worktree add .worktree/<your-name> <feature branch>
  ```

  If it is checked out somewhere else — in the main checkout, say — stop and
  ask the user before going on.
- If there is no feature branch yet, create one from `main`:

  ```bash
  git worktree add -b feat/<your-name> .worktree/<your-name> main
  ```

This worktree is yours. Never spawn a worker into it, and `hq cleanup` never
removes it or stops anything in it. **Ledger:** record `feature_branch` and `feature_worktree` now.

### 3. One rule: every task gets its own worktree, based on its dependencies

**Each task runs in its own worktree, on its own branch, based on the merge of
the branches of the tasks it depends on.** One task per agent, always.
(Several agents for one task is a race, and needs the user's agreement: see
"A race" below.)
Batching several tasks into one agent carries each task's context into the
next and turns a single wedge into the loss of the whole chain; do it only for
a change that genuinely cannot be committed in pieces.

That one rule covers every shape of epic:

| a task's dependencies | its base |
|---|---|
| none | the feature branch |
| exactly one | that task's branch |
| several | the merge of their branches — which you build first (step 5) |

Because every task has its own worktree, each worker gets its own entry in the
Herdr sidebar, nested under the repo, and stays there after it finishes so the
user can review it.

A task can only start once **all** of its dependencies have finished and
committed. Tasks with no unfinished dependencies can run at the same time.

### 4. Spawning

Find a finished dependency's branch from its worktree — the worker may have
renamed it, so read it rather than assuming `agent/<name>`:

```bash
git worktree list          # every worktree, with the branch checked out in it
```

A bead that was a race has several worktrees. Its branch is the branch of the
worker the user selected: read it from the ledger, not from this list.

**End every `--task` with this closing text.** Workers never read this skill,
so the closing text is how they learn where to take their questions and how
their session id reaches you (ledger write 4):

> If you have a question, do not ask the user. Send it to me with
> `hq send <your-name> "<question>"`, then stop and wait. My answer arrives
> prefixed `[hq]`. End your final report with a line `session: ` followed by
> the output of `echo $CLAUDE_CODE_SESSION_ID`.

Put your own registered name in place of `<your-name>`. The examples below
leave the closing text out to stay short.

**No dependencies** — branch from the feature branch, never from `main`.
Starting every chain on the feature branch is what lets step 7 land all the
work there with a plain fast-forward:

```bash
hq spawn ev-limit-1 --worktree --base <feature branch> --cwd "$PWD" \
  --task "Implement <bead .1>. Commit to your branch. Do not push."
```

**One dependency** — branch from it, so the new task builds on its commits:

```bash
hq spawn ev-limit-2 --worktree --base <ev-limit-1's branch> --cwd "$PWD" \
  --task "Implement <bead .2>. Commit to your branch. Do not push."
```

Add `--kind <kind>` to pick a non-default agent kind, or `--permissive` to
skip that worker's permission prompts entirely — only when the user has asked
for an unattended run. Workers run the model in `$HQ_WORKER_MODEL` if it is
set, else the user's default model; add `--model <model>` only when the user
asks for a specific model for a worker. Likewise `$HQ_WORKER_SETTINGS`, if
set, is a Claude Code settings file layered on every worker (to turn off
plugins and connectors workers do not need); add `--settings <file>` only when
the user asks.

**Ledger:** after each spawn, add the worker to the ledger (write 3). Check
that its `--task` ends with the closing text above.

### 5. Several dependencies: merge them first, then spawn into the result

When a task depends on several others — say `.4` needs `.1`, `.2` and `.3` —
build its worktree yourself by merging their branches, and only then spawn the
agent into it. Do this from the repository root, never inside the primary
checkout's working tree:

```bash
# a new worktree + branch for .4, starting from the first dependency
git worktree add -b feat/ev-limit-4 .worktree/ev-limit-4 <branch of .1>

# merge the remaining dependencies into it
git -C .worktree/ev-limit-4 merge --no-edit <branch of .2> <branch of .3>
```

**If the merge conflicts, stop.** Run `git -C .worktree/ev-limit-4 merge
--abort` and do not spawn onto a conflicted tree. A conflict means those tasks
were not independent after all. Either resolve it yourself, or spawn a worker
whose only task is resolving it, or ask the user — but decide deliberately.

When the merge is clean, spawn the task into that worktree with `--cwd` and no
`--worktree`. hq opens it as its own workspace, so it still gets its own
sidebar entry:

```bash
hq spawn ev-limit-4 --cwd "$PWD/.worktree/ev-limit-4" \
  --task "Implement <bead .4>. Commit to this branch. Do not push."
```

Always give `--cwd` an **absolute** path, as above. hq hands it to its daemon,
which does not share your working directory — a relative path is resolved
against wherever the daemon happened to start, not where you are.

### A race: several workers for one bead

A bead is a race only when its notes hold a line such as
`arena: 3 (claude, claude, agy)`. The user agreed to it there: that many
workers build the bead, and the user selects one result (br skill, section 7).
Never start a race without that note, and never add a worker to one.

1. **Spawn every worker on the same base**, the base that step 3 gives the
   bead, each in its own worktree. Name them with the bead's suffix and a
   letter: `ca-ingress-3a`, `ca-ingress-3b`, `ca-ingress-3c`.
2. **Give each worker the whole bead.** When the bead names variants, add
   which one: "Build variant B only." When the race compares models, every
   worker gets the same task. Give each worker that starts a server its own
   port, from the bead.
3. **Kinds.** The note gives one kind for each worker. For a kind that is not
   `claude`, follow "Workers that are not Claude Code" below.
4. **Ledger:** write 3 for each worker, with two more fields: `"race"` (the
   bead id) and `"variant"` (the variant's letter, or the model).
5. **Wait for all of them.** Start no bead that depends on the race. When
   every worker has reported, or one has failed, put ONE item to the user
   (ledger write 7, `kind: question`, `options` = the worker names). For each
   candidate give the worker name, its variant or model, its worktree path,
   and how to look at the result. Give no recommendation. Do say which
   candidates fail the bead's acceptance criteria, with the failing check.
6. **When the user selects**, the selected worker is done (write 4), and its
   branch is the bead's branch for every bead that depends on it. For each
   other worker, `update` `"status": "discarded"`, and tell it with `hq send`
   that its result was not selected and it must stop. Do not merge a
   discarded branch. Leave its pane and its branch.
7. **A part of a discarded result that the user wants** goes to the selected
   worker as a follow-up task that names the branch and the files.
8. **Close the bead** with the selected worker's commits, and append a dated
   note: which worker the user selected, and the user's reason in their words.

### Workers that are not Claude Code

`hq spawn --kind <kind>` starts another agent program in the pane. For a
Gemini model use `--kind agy` (the Antigravity CLI) with
`--model gemini-4-neon-high`; `agy models` lists the models. Messages, `hq ls`
and worktrees work the same. These things differ:

- Each program has its own flags. `agy` takes `--model`, `--permissive` and
  `--settings` (a file of its own settings, not a Claude Code one). `gemini`
  takes `--model` and `--permissive`. Any other kind takes none of the three.
  hq refuses the spawn with `unsupported_option` and creates nothing.
- `$HQ_WORKER_MODEL` and `$HQ_WORKER_SETTINGS` do not apply. The worker runs
  its program's default model unless you pass `--model`.
- Without `--permissive` the worker asks for approvals, and only the user
  answers them. `--permissive` has the same rule as for a `claude` worker:
  only when the user asked for an unattended run.
- It does not load `CLAUDE.md` (`agy` and `gemini` read `GEMINI.md` and
  `AGENTS.md`, and discover skills installed under `~/.agents/skills/`). Put
  any project rules that live only in `CLAUDE.md`, plus the gate commands, in
  `--task`.
- For `agy` workers, replace `$CLAUDE_CODE_SESSION_ID` in the closing text
  with `$ANTIGRAVITY_CONVERSATION_ID`. For other non-`claude` kinds (such as
  `gemini`), leave the session-id sentence out of the closing text (see ledger
  write 4).
- If the spawn fails, tell the user. Do not put a `claude` worker in its place:
  the user agreed to the kinds in the note.

### 6. Watch, and let workers report

```bash
hq ls
```

Workers message you and each other as they go. Their mail is typed into your
session prefixed `[hq]`, which wakes you. Each worker is told its parent by the
spawn preamble, so you don't need to say "report to `<your-name>`" in `--task`,
and never tell a worker to message "orchestrator" by that literal name.

When a worker reports it is done, record its session id in the ledger
(write 4 above).

**Answer your workers' questions.** A worker sends its questions to you, not
to the user (the closing text in step 4 tells it to). Answer from what you
know: the bead and the epic, the spec, the code, the dependency graph, what
other workers reported, and what the user already told you. Reply with
`hq send <worker> "<answer>"`. If two workers could ask the same question,
send the answer to both.

Ask the user only when you are really unsure. That means:

- The answer is a product or scope decision that the bead, the spec and the
  user's earlier messages do not settle.
- Two sources disagree, and you cannot tell which one is right.
- The answer leads to an action that is hard to undo or that other people
  see, for example a push, a deploy, a migration, or a message outside hq.

When you ask the user, give the worker's name, its question, and what you
would answer, so the user can reply with one word. Then relay the user's
answer to the worker with `hq send`. Never guess on a question in this list
to keep a worker moving.

A worker's approval dialog (`blocked` in `hq ls`) is not a question. Only the
user answers it (see Rules).

**End every update to the user with an "Open with you" table.** Each time you
report to the user — a worker's report, a worker's question, a merge you
processed, a decision you relayed — the last thing in your message is a table
of everything that currently waits on the user, not only what this update
added. The user reads the latest message only, so an item that drops out of
the table is an item they will forget. Each row is also an entry in the
ledger (write 7), so the table and the ledger name the same open items.

- One row per item: a merge, a numbered question, a command only they run, a
  hands-on check, an approval. Give the PR number or question number, a few
  words on what it is, and your recommended answer where there is one.
- Put the items in the order they should be done, and mark any that must wait
  for another ("after #83 merges").
- Carry every unanswered question forward until the user answers or drops it.
  Remove a row only when the item is done.
- If nothing waits on the user, say so in one line instead of the table.

Leave finished workers open — they are the record the user reviews, and each
has its own sidebar entry. The user closes them when done, or asks you to
clean up (step 8).

### 7. When the epic is done: land the work in your feature worktree

Bring every task's work into the feature branch, so the user can read the
finished result in `.worktree/<your-name>`.

1. **Check your feature worktree is clean** — `git -C .worktree/<your-name>
   status --short` must print nothing. If it doesn't, stop and ask.
2. **Find the final tasks:** the ones nothing else depends on
   (`br --db ~/beads-planning/.beads/beads.db dep list <task> --direction up`
   prints nothing). Usually there is
   exactly one — the task that depends on everything else, directly or
   through the chain.
3. **One final task — fast-forward onto it:**

   ```bash
   git -C .worktree/<your-name> merge --ff-only <final task's branch>
   ```

   `--ff-only` either moves the feature branch forward onto that work or
   refuses, so it can never rewrite or lose anything. If it refuses, the
   feature branch changed after the epic began: stop and tell the user rather
   than merging.
4. **Several final tasks** (independent leaves) — merge each one in:

   ```bash
   git -C .worktree/<your-name> merge --no-edit <branch>
   ```

   On a conflict, `git -C .worktree/<your-name> merge --abort` and stop:
   resolve it yourself, spawn a worker to resolve it, or ask the user.
5. **Confirm nothing was missed.** Every task's branch must now be inside the
   feature branch. The branch of a `discarded` race worker is the exception:
   it must not be:

   ```bash
   git merge-base --is-ancestor <task branch> <feature branch> && echo landed
   ```

6. **Report** that the work is in `.worktree/<your-name>` on `<feature
   branch>`, with how many commits it gained. Do not push or open a PR — the
   user decides when it lands.
7. **Ledger:** mark the epic landed (write 5).

### 8. Ending a feature: cleanup

Only when the user asks you to clean up — never on your own — close your
workers' panes and remove their worktrees:

```bash
hq cleanup          # a DRY RUN: prints the plan, changes nothing
```

1. Run `hq cleanup` and show the user its plan **verbatim** — every line,
   including what it keeps and why. Do not summarise it.
2. Wait for the user's go-ahead.
3. Then run `hq cleanup --yes` and show the user that output too.

Never add `--yes`, `--include-unrecorded`, `--strays` or `--keep` on your
own initiative; pass each only when the user asks for it:

- `--keep <worker-or-dir>` protects something extra (repeatable).
- `--include-unrecorded` also considers `.worktree/<your-name>-*` worktrees
  from runs older than hq's spawn record. They are matched by name only, so
  they are marked as such in the plan for the user to check.
- `--strays` also stops leftover processes and containers of worktrees
  that no worker of yours covers.

Cleanup also stops the processes and containers your retired workers leave
running (a build daemon, a dev server, their own Compose project). The plan
lists each one, and what it keeps and why.

What it will and will not do:

- It only touches **your** workers — the ones you spawned. Another
  orchestrator's run is left alone.
- It **never closes your own pane**.
- It **never deletes a branch**. Removing a clean worktree loses nothing;
  every commit stays on its branch.
- It **keeps the PR worktree**: any worktree whose branch is on `origin`.
  Workers never push, so a branch on `origin` is one the user pushed for
  review.
- It keeps any worktree that is dirty, still has a working or blocked agent,
  is in use by another session, or is your own; and any pane whose close
  Herdr says needs worktree-group confirmation — it never forces one.
- If Herdr cannot be reached it does nothing at all.

**Ledger:** after `--yes`, mark each removed worktree in the ledger (write 6).

## Messaging

```bash
hq send ca-ingress-3 "the schema is frozen: users.id is uuid"
hq ls        # who is live, their status, how much mail is queued
hq inbox     # what is queued for you
hq mem       # how much memory each worker holds, and for what kind of work
```

When the user asks which worker holds memory, or why the Mac is slow, run
`hq mem` and show them its table verbatim. The user decides what to stop.
When memory runs out, the hq daemon alerts the user directly; a 🧠 in the
sidebar marks the workers that hold the most.

A message to a working agent is queued, not dropped. An orchestrator gets it
when it goes idle. A worker gets it when it goes idle, or, if it is still
working 20 seconds later, after its current tool call: Claude Code shows it as
"The user sent a new message while you were working", followed by the `[hq]`
message. Nothing is interrupted, so two busy workers can agree with each other
without waiting for either turn to end. Tell peers what you have decided
rather than waiting to be asked.

## Rules

- Only a registered session in a Herdr pane spawns workers. Outside Herdr,
  or before `hq register`, `hq spawn` refuses. Then stop and tell the user.
  Never work around it, for example with workers that write result files
  you merge yourself: their reports, cleanup and ledger entries would be lost.
- Names must match `[a-z][a-z0-9_-]{0,31}` and be unique among live agents.
  Orchestrator = shortened epic name; worker = that name plus a task suffix.
- `hq` never answers an approval dialog. If `hq ls` shows a worker `blocked`,
  look at it with `herdr agent read <name> --source detection` and ask the user.
- `--permissive` starts a worker with permissions skipped. Use it only when the
  user has asked for an unattended run.
- `hq release <name>` stops supervising a session; it does not kill the agent.
- `hq stop` / `hq restart` stop or restart the daemon itself -- never `pkill`
  or `killall` it. After `./install.sh`, `hq restart` is required for an
  already-running daemon to pick up the new build.
- One task per agent, each in its own worktree, based on the merge of its
  dependencies' branches.
- Several workers on one bead only for a race: the bead's notes hold
  `arena: N (...)`, and the user selects the result.
- `--model`, `--permissive` and `--settings` work only with the kinds
  `claude`, `agy` and `gemini` (`gemini` has no `--settings`).
- hq never merges. When a task has several dependencies you merge their
  branches into its worktree yourself, before spawning — and stop on a
  conflict rather than spawning onto it.
