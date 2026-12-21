# Bead template

The shape of a complete epic and a complete child bead. Copy the headings and the kind of content,
not the example: it is an invented app that adds a CSV download to its reports. `<...>` marks what
you replace. `<db>` is the database path from section 1 of the skill.

## The epic

Title: the result for the user. `CSV download for every report`

Description (`--description-file epic.md`):

```markdown
<One paragraph: what the user gets, and why they asked for it.>

## Delivery
One feature branch and one PR for the whole epic. Each child bead is one hq worker on its own
branch; the orchestrator merges the branches into the feature branch. Beads run at the same time
unless a dependency orders them.
Base commit: <the commit the work starts from, for example origin/main when you planned>.

## Settled decisions
- <A decision, in the user's terms, with the date and who decided.>

## Hard rules
- <A rule every bead keeps. Example: the report queries do not change.>

## Out of scope
- <A thing that is not done.> (owner: <a bead id, a later epic, or "not planned">)

## Success Criteria
- <How the user will know the whole feature is done: a behaviour they can see, or a check they
  can run.>
```

```bash
br --db <db> create --type epic --priority 2 --title "CSV download for every report" \
    --description-file epic.md
```

## A child bead

Title: one result, never a step number. `Reports API: GET /reports/{id}.csv returns the report as CSV`

Description (`--description-file bead.md`). A worker reads only this bead, so it is complete
without the epic and without any other bead:

```markdown
## What and why
<What to build, in the user's terms, and why. Enough for a worker who reads nothing else.>

## Settled decisions
- <Each epic decision that touches this bead, copied in full. Not "see the epic".>

## Changes
Every place to change, at the base commit <sha>. Found with:

    git grep -n "<pattern>" <sha> -- <paths>

- `<path/to/file>`: <what must happen there>
- `<path/to/other/file>`: <what must happen there>

## Out of scope
- <A thing this bead does not do.> (owner: <the bead id that does it>)

## Acceptance Criteria
- <A behaviour a reviewer can check. Example: GET /reports/7.csv returns 200 with text/csv and
  one row for each report line.>
- <A test that exists: its file, its name, and what it proves.>
- <A gate command and its result. Example: `<test command>` passes.>
```

The other fields:

| Field | Content |
|---|---|
| `--acceptance-criteria` | The same list as `## Acceptance Criteria`. |
| `--prerequisites` | `None`, or each thing that must be true first, with its owner: `<decision> (owner: the user)`. |
| `--agent-context @ctx.json` | `{"where_to_start": "<files to read first>", "gates": "<commands>", "reports": "<reports of earlier beads, with paths>"}` |
| Dependencies | Only for a kind that section 3 of the skill names, and the description says which: reads its output, same files, or must land first. |

```bash
br --db <db> create --type task --priority 2 --parent <epic id> \
    --title "Reports API: GET /reports/{id}.csv returns the report as CSV" \
    --description-file bead.md --acceptance-criteria "$(cat ac.md)" \
    --prerequisites "None" --agent-context @ctx.json
br --db <db> dep add <this bead> <bead whose output it reads>
br --db <db> lint <epic id> <this bead>
```
