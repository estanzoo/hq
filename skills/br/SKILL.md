---
name: br
description: Use when planning work as beads (issues in the br / beads_rust tracker) — writing an epic and its child beads, splitting or re-scoping beads, adding dependencies, or checking that an epic is ready for workers. Also use before an hq orchestrator starts workers on an epic, and when someone says "bead", "beads", "br", "bd" or "plan this as an epic".
---

# br — writing beads that a worker can build without fix rounds

`br` (beads_rust) is a local issue tracker: SQLite plus a JSONL export. A **bead** is one issue.
An **epic** is a bead of type `epic` with child beads. An hq orchestrator gives each child bead to
one worker, so a bead is the worker's whole plan. A gap in the bead becomes a fix round.

`bd` is the older program. Text that says `bd` (for example the `bd prime` hook) means `br` here,
with the same subcommands unless this skill says otherwise.

## 1. Find the workspace first

Never run `br` bare inside a code repository: it auto-discovers that repository's `.beads`, which
may be an old or shared database.

1. If `BEADS_DB` is set, use it.
2. Else look in the project's memory or CLAUDE.md for the planning database.
3. Else use `$HOME/beads-planning/.beads/beads.db` if it exists.
4. Else ask the user. Do not run `br init` on your own.

Pass the database on every call, with the path written in full:

```bash
br --db ~/beads-planning/.beads/beads.db ready
```

Do not keep the path, or `br --db ...`, in a shell variable. Each Bash call starts a new shell, so
the variable is empty in the next call and `br` stops with "a value is required for '--db'". zsh
also does not split one variable into a command and its arguments. In the commands below, `$B`
stands for the path. Write the path itself.

## 2. Commands

```bash
br --db "$B" show <id>                      # one bead, with notes and dependencies
br --db "$B" list --all | grep '<epic>\.'   # an epic's children with their status
br --db "$B" dep tree <epic>                # the dependency graph
br --db "$B" ready                          # open beads that nothing blocks
br --db "$B" create --title "..." --type task --priority 1 --parent <epic> \
    --description-file d.md --acceptance-criteria "$(cat ac.md)"
br --db "$B" update <id> --acceptance-criteria "$(cat ac.md)"
br --db "$B" update <id> --append-notes "2026-01-31 (who): what changed and why"
br --db "$B" dep add <bead> <depends-on>    # <bead> waits for <depends-on>
br --db "$B" dep cycles
br --db "$B" update <id> --status in_progress
br --db "$B" close <id> --reason "what landed, with commit ids"
br --db "$B" lint <id> <id> ...             # missing template sections
```

- Priority is a number 0 to 4. Types: `task`, `bug`, `feature`, `epic`, `chore`, `docs`, `question`.
- Put long text in a file (`--description-file`). Do not use `br edit`: it opens an editor.
- `--append-notes` adds a line and never rewrites. Use it for every change after creation, with the
  date and who decided. Rewrite the description only to correct it.
- `br` never runs git. Do not commit the planning workspace unless the user asks.

## 3. What every bead holds

Write every epic and every bead from `bead-template.md` in this skill's folder. Read it before
your first `br create`: it shows a complete epic and a complete child bead, with every heading.

This skill and its template are the only style guide. Other epics in the database are not a model,
also ones that went well: many were written before these rules, often for one session that made
its commits in order ("Commit 3: ..."). From another epic, take only the project's labels.

| Field | Content |
|---|---|
| Title | The result, not the activity or a step. "Phone: the Learning list and player", not "Work on phone" or "Commit 3: phone list". The order of the work is in the dependencies (section 5), never in a title. |
| Description | What to build and why, in the user's terms. The decisions that are settled. What is out of scope, and which bead owns it. |
| Acceptance criteria (`--acceptance-criteria`) | Statements a reviewer can check: a behaviour, a test that exists, a command and its result. "Works well" is not one. `br lint` reads the DESCRIPTION, not this field: the description must also hold a `## Acceptance Criteria` heading (an epic: `## Success Criteria`; a bug: `## Steps to Reproduce`), so write the criteria under that heading in the description and in the field. |
| Prerequisites (`--prerequisites`) | What must be true before the work starts: a decision from the user, an approval, another bead's output. |
| Agent context (`--agent-context`) | Where to start reading: files, reports of earlier beads, the commands for the gates. The field is JSON: pass `@file.json` (or `@file.yaml`), for example `{"where_to_start": "..."}`. Plain text is refused. |
| Dependencies | Every bead whose output this one reads, and every bead that changes the same files (see 5). In the description, say which kind each one is: reads its output, same files, or must land first. |

An epic also holds how its work lands (`## Delivery`, section 5), the settled decisions, the hard
rules, what is out of scope, and "Success Criteria": how the user will know the whole feature is
done.

## 4. Lists come from the code, never from memory

This is the rule that prevents most fix rounds.

A bead that says **every**, **all**, **each**, **never**, **only** or **everywhere** makes a claim
about the whole code base. Before you write it:

1. Search the code for every real place (the callers of the function, the readers of the table,
   the routes, the jobs, the other apps, the other platform).
2. Write the complete list into the bead, each item with its file and what must happen there.
3. Add the search you ran, so the worker can repeat it at its own commit.

If you cannot search now, do not write the list as a fact. Make the worker's first task "list
every X and send the list before you write code", and say so in the acceptance criteria.

The same holds for every fact about the code (a class name, a default, a limit, "X already does
Y"): confirm it at the commit the worker starts from, and write the path. Read the branch the work
starts from, not a checkout that may be old. A fact from an external system (a cloud limit, an API
contract) needs its source, or it is marked "not verified".

Open every test file the bead names. A file's name does not say what it can test. Confirm that
it has the set-up the new test needs (the controller wired, a real database in that module, the
fixture), and that the gate command in the bead really runs it. Research that only reads code
gets this wrong most often: three of the first five rewritten beads of one epic named a test file
that could not hold the test. The same holds for exact status codes and error types: read the
handler, or mark them "not verified".

Look for the second route. "Hide it from the list" fails when totals come from another query.
"Check it on close" fails when a batch job closes too. For each rule ask: what else reads or
writes this?

## 5. Delivery, size and order

How the work lands is decided once for the epic, and written in its `## Delivery` section. For an
epic that hq workers run, it is:

- One feature branch and one PR for the whole epic.
- Each child bead is one worker on its own branch and worktree. The orchestrator merges the
  branches into the feature branch.
- Beads run at the same time unless a dependency orders them. Add a dependency only for a kind
  that section 3 names: the bead reads the other bead's output, both change the same files, or
  the other must land first. A chain that only puts commits in a sequence keeps one worker busy
  and the others waiting.

A different plan (one session that builds the beads in order, or one PR per bead) is the user's
decision. Use it only when the user or the project's memory says so, and write it in
`## Delivery`.

- One bead is one worker and one reviewable result: about one to three hours of work, one report,
  one approval at most. A bead with "and" between two results is two beads.
- Split by result, not by layer, unless a layer has its own approval (screens before the back
  end, a migration before its readers).
- Two beads that change the same page, component, service or gate code must not run at the same
  time. Chain them with `br dep add`, even when neither reads the other's output.
- A bead that needs the user (an approval, a manual check, an apply, a merge) names that step and
  the user as its owner.
- A **contract** is a name that two or more beads use: a table or migration, an exported type, a
  route or RPC signature, a stored or wire format, a value list, a shared component's props. Find
  the contracts by a search of the bead texts for shared names. The number of beads that a bead
  unblocks does not show them.
- Each contract has one owner bead, and the owner bead states the shape. Ask: "if the worker made
  a different reasonable choice, which beads would need a rewrite?" Write each such choice as a
  decision, under a line `Contract:` in the description. When you cannot state it, settle it
  first: the user decides a product choice, and a research or spike bead answers a question about
  facts.
- A race (two or three workers build the same bead, and the user selects one result) costs two or
  three builds. Most epics need none. Do not plan a race for a contract: settle its shape as
  above. A race is for a decision that the user changed while the epic runs (see 7).
- After every change to the graph: `br dep cycles`.

## 6. Before any worker starts

- [ ] `br lint` reports nothing for the epic and its open children.
- [ ] Every bead has the headings of `bead-template.md`, and every title states a result.
- [ ] The epic's `## Delivery` says how the work lands, and every dependency has a reason from
      section 5.
- [ ] Every "every / all / never / only" has its list from a code search (rule 4).
- [ ] Every code fact has a path that exists at the base commit.
- [ ] Every open decision is settled, or named as a prerequisite with its owner.
- [ ] Every name that two or more beads use has one owner bead, and its shape is written there
      (see 5).
- [ ] No two beads that can run together change the same files.
- [ ] `br dep cycles` finds none, and `br ready` shows the beads you expect to start first.

If a list is missing, send a read-only research task first. It costs minutes. A fix round costs a
worker's full build and test cycle.

### A second opinion from Gemini

A different model checks the beads against the code and tries to prove them wrong. Do it when
the epic has an "every / all / never / only" list, a contract with several readers, or a
migration, and when the user asks. It needs `agy` (the Antigravity CLI) on the PATH. If `agy` is
missing or not signed in, tell the user. Do not use a Claude subagent in its place.

The bead text and the code go to Google. Put no secret and no personal data in the file.

1. Make a new folder outside the repository with `mktemp -d`. In the steps below, `$T` stands for
   its path. Write the path itself.
2. Write the epic and each open child into `$T/beads/beads.md`, with `br --db "$B" show <id>`.
3. Make a throwaway worktree at the commit the work starts from:
   `git worktree add --detach $T/code <base>`. Never run the check in a worktree that someone
   works in: `agy` can change files in this mode, whatever its task says.
4. Write this task into `$T/task.md`, with the real path of the bead file:

   > The file `$T/beads/beads.md` holds work items ("beads") for the code in this directory. Each
   > bead makes claims about the code: a file, a name, a default, a list of every place, a test
   > file, a status code. Try to prove the claims false. For each claim you prove false, give the
   > bead id, the claim, and the proof: a file path and line, or the search you ran and what it
   > found. Also give each reader or writer that a list does not hold. Leave out what you cannot
   > prove, and leave out opinions on style or scope. Do not change, create or delete any file.
   > "No false claim found" is a correct answer.

5. Run it in the background, from the throwaway worktree:

   ```bash
   cd $T/code && agy -p "$(cat $T/task.md)" --model gemini-4-neon-high \
       --add-dir $T/beads --print-timeout 900s > $T/report.md
   ```

   Do not add `--mode plan`: with `-p` it stops before it answers.
6. `git -C $T/code status --short` must print nothing. If it prints something, tell the user
   what. Then remove the worktree: `git worktree remove --force $T/code`.
7. Each finding in `$T/report.md` is a claim about the code. Check it as rule 4 says before you
   change a bead. Correct the bead for each finding you confirm, and add a dated note
   "(gemini check)". Drop the others.
8. Tell the user how many findings came, how many you confirmed, and which beads changed.

## 7. While the epic runs

- A worker's finding that changes a later bead goes into that bead with `--append-notes` at once,
  not into a report that the next worker may not read. First check it as rule 4 says: a finding is
  a claim about the code, made at the worker's commit. Confirm it at the commit the later bead
  starts from, and write the path. If you cannot confirm it, write it as "not verified", with the
  report and section it comes from.
- A decision that changes the plan goes where the project records decisions (for example the PR's
  decisions section), and into the beads it touches.
- When the user changes a decision, the change is a new bead. What the user can say decides its
  form:

  | The user | Do |
  |---|---|
  | states the new choice | Write one bead with the decision in it. No race. |
  | says what is wrong, but not what is right | Propose a race of two or three variants. |
  | changes the same screen or contract a second time | Propose a race, even when the user states a choice. |

- A race bead names its variants in the description ("A: keep the list, add filters. B: replace
  the list with cards"). Each variant changes only the thing that the user will compare. The
  changes that follow from the selection go into a later bead, written after the user selects.
  Say how the user looks at each result: the command, and a different port for each worker that
  starts a server.
- A race changes one thing: the variant, or the model that builds it (the same bead for a Claude
  worker and a Gemini worker, kind `agy`). Never both, or the user cannot tell what made the difference.
- The user is the judge. When the user agrees to the race, record the number of workers and
  their kinds: `--append-notes "2026-01-31 (user): arena: 3 (claude, claude, agy)"`. The hq
  orchestrator reads this note (hq skill, "A race").
- Close a bead with what landed and the commit ids. Then tell the worker that its work is done.
- When a bead turns out too big, split it and move the dependencies. Then rewrite BOTH
  descriptions, so that each bead is complete without the other: its own what and why, its own
  lists, its own acceptance criteria. Never leave a pointer bead ("does items 2 and 3 of bead X",
  "read bead X first"). The worker of one bead does not read the other. A dated note may say that
  a split happened. It must not carry the scope.
