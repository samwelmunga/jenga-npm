# Scrum Board Schema

This document is the authoritative reference for all scrum board files. Every agent that creates, reads, or updates board items must follow this schema exactly.

---

## Directory Layout

```
project/
  board/
    epics/          Epic files: E##_<slug>.md
    stories/        Story files: E##_S##_<slug>.md
    tasks/          Task files: E##_S##_T##_<slug>.md
  instructions/     User-action prerequisite files: E##_S##_T##_INSTRUCTIONS.md
                    (created on first use — not pre-provisioned)
  configs/
    workflow.json   Shared constants (statuses, paths, rapport types)
  data/
    baselines.json  Analytics baselines (owned by tester)
  documentation/
    plans/          Pre-execution plans: E##_S##_T##-plan.md (written by developer before implementation)
    summaries/      Post-execution summaries: E##_S##_T##-summary.md (written by developer before invoking tester)
  queue/
    scrum_triggers.jsonl         Trigger queue for scrum master
    developer_triggers.jsonl     Trigger queue for developer agent
    tester_triggers.jsonl        Trigger queue for tester agent
    project_summary_updates.jsonl Proposed PROJECT_SUMMARY.md edits
    handoffs/                    Per-session transient handoffs (written by agent, consumed by on_session_end.sh) — see `handoffs/` below
    .break_request.json          Transient break signal: stop at the next task boundary — see `.break_request.json` below
  rapports/
    problems/       Problem rapports from developer and tester
    analysis/       Analysis rapports from tester
  logs/
    events.json     Append-only inter-agent event log (JSONL: one JSON record per line)
```

> **`events.json` format (E75_S01_T02).** Despite the `.json` suffix, the file is **JSONL**, not a JSON array:
> each line is one complete, self-contained JSON object (an event), terminated by `\n`. The file is never a
> single top-level array and is never re-serialised as a whole. Writers append exactly one line per event,
> under `scripts/with-lock.sh project/logs/events.json -- ...`, so two writers on one checkout never interleave.
> Readers parse line by line; a torn final line (no trailing `\n`, mid-append) is not yet a record.
> The file is listed in the project's `.gitattributes` as `project/logs/events.json merge=union`, so when two
> branches each append events, git keeps the lines from both sides and the merge is clean. That rule is only
> safe because the format is line-oriented; it would corrupt a JSON array. The `.json` suffix is kept
> deliberately so existing paths, globs and tooling keep matching. The rationale, rejected options and
> migration record are in `project/documentation/event-log-merge-strategy.md`.

> **Note:** `project/epics/` and `project/stories/` and `project/tasks/` are legacy paths from earlier skills. All new board items are written under `project/board/`. Skills and agents that reference the legacy paths should migrate to `project/board/` when next touched.

> **Note:** The `project/` paths shown here are the conventional defaults. See "Working-File Path Resolution" below for how scripts locate the working-file tree and resolve each path when it is not at `./project/`.

---

## Working-File Path Resolution

`project/configs/workflow.json` carries a `paths` map naming every working-file location. Scripts must not
hardcode `project/...` literals; they resolve paths through the shared resolver, `scripts/resolve-root.sh`
(introduced by E34_S01). This section is the single place agents and scripts learn how resolution works.

> Agent and skill **prose** (the `project/...` strings inside `skills/*.md` and `agents/*.md`) is out of scope
> here: that convention is E34_S04's. This section governs scripts and hooks.

### Anchor semantics

The resolver finds an **anchor directory** (normally the repo root). Every `paths` value is relative to the
anchor, because the values already carry their own `project/` prefix (for example `"board": "project/board"`).
The anchor is **not** the `project/` directory itself. Reason: it keeps every registry value valid as written,
so a registry needs no rewriting to be resolved.

### Resolution order

Highest priority first. The first layer that applies decides; a failing layer never falls through to a lower one
unless stated.

1. **`JENGA_PROJECT_ROOT` environment variable**, naming the anchor directly. If it is set and non-empty but no
   registry file is found under it, that is a hard error (exit `3`). It never falls through silently, because a
   caller that names a root and gets a different one has been given a wrong answer with a success code.
2. **Upward search** from the current working directory, checking `project/configs/workflow.json` and then
   `.project/configs/workflow.json` in each directory, starting at the working directory and continuing through
   at most 25 ancestors or the filesystem root, whichever comes first. The nearest directory wins; within one
   directory `project/` beats `.project/`. `.project/` is the relocation target the epic's motivating `hidden`
   mode used. **Limitation:** only these two candidate locations are searched, so a tree relocated anywhere else
   is not discoverable by search, and is reachable through the environment variable only if it still matches one
   of the two candidates under the named anchor.
3. **Conventional default**: anchor is the current working directory, tree is `./project/`, and every key takes
   its built-in default from the table below. This preserves today's behavior for every project that has not
   relocated, including a project with no `workflow.json` at all.

### Provenance and strict mode

The resolver reports which layer won: `env`, `search`, or `default` (`resolve-root.sh source`), and which tree
name matched: `project` or `.project` (`resolve-root.sh tree`). `--strict` makes layer 3 an error: the resolver
exits `3` instead of using the default. This lets a migrated consumer hard-fail on an unresolvable registry
while callers that have not migrated keep the backward-compatible default.

### Keys and conventional defaults

All 21 keys in `workflow.json`'s `paths` map. A key absent from a given registry (or an absent registry in
default mode) falls back to the default below, so a partially populated registry still works. When the matched
tree is `.project`, a default's leading `project/` is rewritten to `.project/`, so a partial registry in a
relocated tree never points back at `./project/`. `strategy` was added by E34_S06; since E34_S07 it defaults to `project/documentation/STRATEGY.md`, so the relocated-tree rewrite applies to it like every other default.

| Key | Conventional default |
|---|---|
| `board` | `project/board` |
| `epics` | `project/board/epics` |
| `stories` | `project/board/stories` |
| `tasks` | `project/board/tasks` |
| `rapports_problems` | `project/rapports/problems` |
| `rapports_analysis` | `project/rapports/analysis` |
| `queue` | `project/queue` |
| `scrum_triggers` | `project/queue/scrum_triggers.jsonl` |
| `developer_triggers` | `project/queue/developer_triggers.jsonl` |
| `tester_triggers` | `project/queue/tester_triggers.jsonl` |
| `session_handoff` | `project/queue/handoffs` |
| `logs` | `project/logs` |
| `data` | `project/data` |
| `configs` | `project/configs` |
| `documentation` | `project/documentation` |
| `documentation_plans` | `project/documentation/plans` |
| `documentation_summaries` | `project/documentation/summaries` |
| `strategy` | `project/documentation/STRATEGY.md` |
| `workflows` | `project/.workflows` |
| `workflow_runs` | `project/data/workflow-runs` |
| `workflow_artifacts` | `project/data/workflow-artifacts` |

`workflows` holds project-local workflow definitions (E80_S01). `workflow_runs` is private operational state (run records), git-ignored by default (E80_S02_T02), so it is never committed or mirrored.

`workflow_artifacts` is where workflow runs write their output artifacts (E80_S04); this key only registers the location, its git treatment is `E80_S04_T11`.

### Output contract

- `get <key>` prints an **absolute** path by default (anchor joined with the registry value); `--relative`
  prints the path relative to the anchor, as stored. `list` prints every `key=path` pair, one per line, in the
  table's order, honouring `--relative`. A registry value that is already absolute is printed unchanged.
- No trailing slash, ever. `session_handoff` is stored in the registry as `project/queue/handoffs/` and is
  normalized. A caller that wants a trailing slash (such as `board_resolver.sh`) appends it itself.
- `root` prints the anchor (absolute, no trailing slash).

| Exit code | Meaning |
|---|---|
| `0` | Success |
| `1` | The registry file is malformed JSON (`Error: <file> contains malformed JSON` on stderr) |
| `2` | Unknown key, missing argument, or other usage error |
| `3` | Unresolvable in `--strict` mode, or `JENGA_PROJECT_ROOT` names a root that holds no registry |

Without `jq`, malformed-JSON detection is limited to checking that the file starts with `{` or `[`, the same
check `scripts/board_resolver.sh` has always used.

### No-`jq` behavior

The resolver works when `jq` is absent, using the same grep/sed fallback pattern `scripts/board_resolver.sh`
uses, restricted to the `paths` object so a same-named key elsewhere in the file cannot be picked up.

### Usage

Executed:

```bash
scripts/resolve-root.sh root                    # anchor directory
scripts/resolve-root.sh source                  # env | search | default
scripts/resolve-root.sh tree                    # project | .project
scripts/resolve-root.sh get queue               # absolute path
scripts/resolve-root.sh get queue --relative    # project/queue
scripts/resolve-root.sh list                    # key=path, all 21 keys
scripts/resolve-root.sh --strict get board      # exit 3 rather than use the default
```

Sourced (sourcing prints nothing, exits nothing, and creates nothing):

```bash
. scripts/resolve-root.sh
jenga_resolve_root                # anchor on stdout
jenga_resolve_path queue          # same as `get queue`
```

The script is compatible with macOS `bash` 3.2 and is safe under `set -u`. It never creates a file or directory.

---

## ID & Filename Conventions

| Type  | ID Format     | Filename                          |
|-------|---------------|-----------------------------------|
| Epic  | `E##`         | `E##_<slug>.md`                   |
| Story | `E##_S##`     | `E##_S##_<slug>.md`               |
| Task  | `E##_S##_T##` | `E##_S##_T##_<slug>.md`           |

- **Width: minimum two digits, no maximum.** `E07`, `E99`, `E100`, `E1001`; a number is never pre-padded beyond its
  own digits (`E100`, not `E0100`). Stories and tasks follow the same rule (`S03`, `S100`, `T07`, `T100`).
- Existing two-digit IDs are never renamed, and there is no migration. Parsing accepts any width.
- **Comparison is numeric, never filename text.** `E99` sorts before `E100`, and `E01` and `E1001` may coexist.
- Look an item up by its ID with the trailing underscore (`<id>_*.md`), so `E10_*.md` never matches `E100_x.md`.
- Allocate a new ID with `scripts/next-board-id.sh` (numeric maximum plus one), not by counting or sorting file names.
- `<slug>` is a short lowercase kebab-case title derived from the item title
- Example: `E02_S04_T01_add-jwt-middleware.md`

---

## Status Values

All status fields must use one of the following exact strings:

| Status               | Meaning                                                    |
|----------------------|------------------------------------------------------------|
| `Pending`            | Created, not yet started                                   |
| `In Progress`        | Actively being worked on                                   |
| `Passed`             | All tests passed, no findings                              |
| `Passed with remarks`| Tests passed but non-blocking findings exist               |
| `Failed`             | Tests did not pass                                         |
| `Rejected`           | Deliberately rejected — not a test failure                 |
| `Blocked`            | Cannot proceed; human intervention required                |
| `Backlog`            | Epic-level only; queued but not yet prioritized for work    |
| `Done`               | Epic-level only; all child stories/tasks closed out          |
| `Merged`             | Set after a successful `/self-sync` run's file diff shows the ticket's recorded files were touched |
| `Publicized`         | Set after a successful `/mirror-public` run's file diff shows the ticket's recorded files were touched |
| `Privatized`         | Set at ticket-close time via a static `.publicignore` blocklist membership check (no run dependency) |
| `Deployed to Stage`  | Set when the public `jenga-npm` repo's CI tags a `vX.Y.Z-stage` tag that resolves back (via the `Source-Commit:` trailer) to this ticket's commit |
| `Deployed to Prod`   | Set when the public `jenga-npm` repo's CI tags a `vX.Y.Z` (prod) tag that resolves back to this ticket's commit |

**Mid-story pass status (`E17_S08`):** when the tester verifies a task that is not the last non-terminal task of its story, it writes `In Progress` (not `Pending`, which means "not yet started") to the parent story and leaves any DoD items gated on still-outstanding sibling tasks unticked. The existing `In Progress` value covers this case, so no status row is added or redefined here. See `agents/tester.md` step 6c-6e.

### Status Writers (authoritative rule)

This section is the single home of the status-writer rule. `CLAUDE.md` and `agents/tester.md` refer here and do not restate it.

- **Judged statuses** (`Pending`, `In Progress`, `Passed`, `Passed with remarks`, `Failed`, `Rejected`, `Blocked`): only the **tester agent** may write these to story and task files. Only the **scrum master** may write status values to epic files and may update story status as part of rollup.
- **Script-set statuses** (`Merged`, `Publicized`, `Privatized`, `Deployed to Stage`, `Deployed to Prod`): **script-set, never agent-judged**. No agent, the tester included, decides when a ticket becomes one of these; a deterministic script observation sets them, per the mechanisms described below. A script writing one (for example `mark-merged.sh` writing `Merged` after a `/self-sync` run) is the designed behaviour, not a breach of the tester-only rule above, and needs no tester in the loop. Agents still must not write these five values by hand.

**Encountering an unexpected script-set write.** If a script-set status appears on tickets you did not expect (for example `/self-sync` auto-invoking `mark-merged.sh` and moving many board files to `Merged`), the default is **accept or escalate, never revert**:

1. **Accept** when the write is plausibly legitimate: the affected tickets were in a terminal state (`Passed`, `Passed with remarks`, `Done`) beforehand and none were in flight. Isolate the board-file changes in their own commit, never folded into unrelated implementation work, and note it in your report.
2. **Escalate** (problem rapport, committed per the usual rapport rule) when anything looks wrong, such as a ticket that was in flight, or the count or set of tickets is unexplained. Report the evidence and stop touching those files.
3. **Do not revert** unless a human or the owning task explicitly instructs it. Reverting is destructive: the script's bookkeeping marker has usually already advanced (in `E50_S07_T05` the `last-self-sync` tag had already moved), so a re-run computes an empty diff and the status bookkeeping is lost permanently, with nothing to regenerate it from.

### Static vs. Reactive Status Setting

`Privatized` is set **statically**: at ticket-close time, a script checks whether the ticket's recorded files match the `.publicignore` blocklist. This check has no dependency on any particular run having occurred — it is a pure membership test.

The other four — `Merged`, `Publicized`, `Deployed to Stage`, `Deployed to Prod` — are set **reactively**: a script observes the outcome of a specific run (a `/self-sync` or `/mirror-public` file diff, or a public-repo CI tag event) and sets the status only when that run's evidence confirms the ticket was affected. Absent a qualifying run, the status is not set.

### Publicized / Privatized / Deployed Lifecycle Relationship

`Publicized` and `Privatized` are **mutually exclusive** — a ticket is one or the other, never both. A ticket's files either pass the `.publicignore` blocklist check (making it eligible for `Publicized`) or match it (making it `Privatized`); it cannot satisfy both conditions at once.

Only **`Publicized`** tickets are eligible to progress further down the deploy lifecycle, from `Deployed to Stage` to `Deployed to Prod`. A `Privatized` ticket's files never reach the public `jenga-npm` repo, so it can never acquire a CI tag there and therefore can never reach either deploy status.

---

## File Formats

### Epic — `E##_<slug>.md`

```markdown
---
id: E##
title: <Title>
status: Pending
date_created: YYYY-MM-DD
date_started:
date_completed:
dates_previously_completed:  # comma-separated list, e.g. 2026-01-15, 2026-03-22
reopened_on:                 # comma-separated list, e.g. 2026-02-01, 2026-04-10
reopened_reason:             # YAML list, one entry per reopen cycle; see Reopen Tracking Fields
  - "Scope expanded"
  - "Bug found post-release"
docs: []                     # optional list of repo-relative documentation paths, e.g. ["README.md", "docs/API.md"]
epic_scope_approval: false     # set to true by the human operator only when any task in this epic has execution_scope: epic
provenance:                  # optional; only valid value is `backfilled` (epic reverse-engineered from pre-existing code by `/uncharted onboard`). Omit for normally-authored epics.
supersedes:                  # optional; an epic id this epic replaces (for example E57 supersedes E19); absence means it replaces nothing
superseded_by:               # optional; the epic id that replaced this one (for example E19 is superseded_by E57); absence means it is still current
external_refs:               # optional; list of links to external systems (Jira, Confluence, Bitbucket); absence means no external links; see External Refs Fields
  - system: jira
    kind: issue
    key: PROJ-123
    linked_on: YYYY-MM-DD
external_refs_declined:      # optional; true only; absence means no skip is on record; see Declined External Refs Fields
external_refs_declined_note: # required when external_refs_declined: true; free-text: date and that the user skipped the link prompt
stories:
  - E##_S##
  - E##_S##
---

# Epic: <Title>

## Purpose
<What this epic achieves and why.>

## Definition of Done
- <Concrete, testable criterion>
- <Concrete, testable criterion>
```

> **`epic_scope_approval`** — This field is **set by the human operator only**. Neither the scrum-master nor the developer agent may set it to `true`. It must be `true` before any task with `execution_scope: epic` can be executed. Its absence is equivalent to `false`.

### Story — `E##_S##_<slug>.md`

```markdown
---
id: E##_S##
epic_id: E##
title: <Title>
status: Pending
date_created: YYYY-MM-DD
date_started:
date_completed:
dates_previously_completed:  # comma-separated list, e.g. 2026-01-15, 2026-03-22
reopened_on:                 # comma-separated list, e.g. 2026-02-01, 2026-04-10
reopened_reason:             # YAML list, one entry per reopen cycle; see Reopen Tracking Fields
  - "Scope expanded"
  - "Bug found post-release"
docs: []                     # optional list of repo-relative documentation paths, e.g. ["README.md", "docs/API.md"]
crucial_level:                # optional; advisory | gated | locked; absence means no elevated caution
crucial_set_by:                # required when crucial_level is set; user | scrum-master | <agent>-escalation
crucial_note:                  # required when crucial_level is set; free-text justification
crucial_declined:              # optional; true only; absence means no declined proposal is on record
crucial_declined_note:         # required when crucial_declined: true; free-text: heuristic matched, proposed tier, date declined
external_refs:                 # optional; list of links to external systems (Jira, Confluence, Bitbucket); absence means no external links; see External Refs Fields
  - system: confluence
    kind: page
    url: https://example.atlassian.net/wiki/spaces/PROJ/pages/123456
    linked_on: YYYY-MM-DD
external_refs_declined:        # optional; true only; absence means no skip is on record; see Declined External Refs Fields
external_refs_declined_note:   # required when external_refs_declined: true; free-text: date and that the user skipped the link prompt
tasks:
  - E##_S##_T##
  - E##_S##_T##
---

# Story: <Title>

As a [type of user], I want [goal] so that [reason/value].

## Acceptance Criteria
- [ ] <Verifiable criterion — specific enough for a tester to check without asking>

## Definition of Done
- [ ] <Concrete, testable criterion>
- [ ] <Concrete, testable criterion>
```

### Task — `E##_S##_T##_<slug>.md`

```markdown
---
id: E##_S##_T##
story_id: E##_S##
epic_id: E##
title: <Title>
status: Pending
date_created: YYYY-MM-DD
date_started:
date_completed:
dates_previously_completed:  # comma-separated list, e.g. 2026-01-15, 2026-03-22
reopened_on:                 # comma-separated list, e.g. 2026-02-01, 2026-04-10
reopened_reason:             # YAML list, one entry per reopen cycle; see Reopen Tracking Fields
  - "Scope expanded"
  - "Bug found post-release"
assigned_to: developer | tester | scrum-master
docs: []                     # optional list of repo-relative documentation paths, e.g. ["README.md", "docs/API.md"]
execution_scope: task          # task | story | epic | inline | light; omit for legacy tasks (defaults to task)
needs_docs: true               # boolean; omit for legacy tasks (defaults to true)
scope_rationale: ""            # required when execution_scope is set; must contain a numeric/file-count claim
jenga_assigned: true           # boolean; true = machine-assigned, false = human override
override_justification: ""     # required when jenga_assigned: false
epic_scope_approval: false     # required (as true) when execution_scope: epic; set by human operator only
crucial_level:                  # optional; advisory | gated | locked; absence means no elevated caution
crucial_set_by:                  # required when crucial_level is set; user | scrum-master | <agent>-escalation
crucial_note:                    # required when crucial_level is set; free-text justification
crucial_declined:                # optional; true only; absence means no declined proposal is on record
crucial_declined_note:           # required when crucial_declined: true; free-text: heuristic matched, proposed tier, date declined
external_refs:                   # optional; list of links to external systems (Jira, Confluence, Bitbucket); absence means no external links; see External Refs Fields
  - system: bitbucket
    kind: pull-request
    url: https://bitbucket.org/workspace/repo/pull-requests/42
    linked_on: YYYY-MM-DD
external_refs_declined:          # optional; true only; absence means no skip is on record; see Declined External Refs Fields
external_refs_declined_note:     # required when external_refs_declined: true; free-text: date and that the user skipped the link prompt
---

# Task: <Title>

## Description
<What needs to be done and why.>

## Prerequisites
<List any actions the user must take outside agent scope before or during implementation (e.g. creating accounts, configuring OAuth, provisioning services). Leave blank if none. If prerequisites exist, the developer must create an `_INSTRUCTIONS.md` file at `project/instructions/<E##_S##_T##>_INSTRUCTIONS.md`.>

## Acceptance Criteria
- [ ] <Verifiable criterion>
```

> **Backward compatibility:** Tasks that omit all six new fields (`execution_scope`, `needs_docs`, `scope_rationale`, `jenga_assigned`, `override_justification`, `epic_scope_approval`) are treated as `execution_scope: task` / `needs_docs: true` and are processed without error. Agents must not reject board files that lack these fields.

### Runtime-written task fields

These five fields are **not authored by hand**. They are appended to a task's frontmatter after execution and are absent from any task that has not yet run. They are listed here so that tooling — in particular `scripts/validate-board.sh` — recognises them as valid rather than unknown.

| Field | Written by | Meaning |
|---|---|---|
| `actual_files_changed` | `/close-story` | Count of files changed by the task, extracted from its EST-tagged commits |
| `actual_lines_delta` | `/close-story` | Net line delta for the task, from the same extraction |
| `scope_divergence_flag` | `/close-story` | Set when actual diff stats exceed the thresholds that justified the assigned `execution_scope` |
| `divergence_flag` | `/do` | Set to `true` by the intent-vs-diff check when a `needs_docs: false` task touched unregistered files |
| `date_deployed_prod` | `scripts/mark-deployed.sh` | ISO 8601 date (e.g. `2026-09-12`) written in the same locked write window a ticket is set to `status: Deployed to Prod`. Never written on a `Deployed to Stage`-only write. |

All five are advisory and non-blocking — they record evidence for later review and never change a task's Passed/Failed outcome. `date_deployed_prod` is allow-listed in `scripts/validate-board.sh`'s `ALLOWED_KEYS` for `epic`, `story`, and `task` (a new `DEPLOY_KEYS` group), even though in practice only tasks (and occasionally stories) are expected to ever carry it — `mark-deployed.sh` only ever writes it to a task/story board file, never to an epic.

### Usage fields (per-task token accounting)

Nine further task fields record how many tokens the task consumed. Like the runtime-written fields above they are **never authored by hand**: they are written by `/close-story` and by `scripts/task-usage.sh --persist`, and these nine are task-only (`scripts/validate-board.sh` allow-lists them in a `USAGE_KEYS` group for tasks, not for epics or stories). Stories carry their own, separate set, defined under "Usage fields on stories" below. All token values are non-negative integers written as plain decimal digits, with no separators.

| Field | Type | Written by | Meaning |
|---|---|---|---|
| `usage_input_tokens` | integer | `/close-story`, `task-usage.sh --persist` | Fresh input tokens (`input_tokens`), summed over every transcript attributed to the task |
| `usage_output_tokens` | integer | same | Output tokens (`output_tokens`), summed; see the thinking-token note below |
| `usage_cache_write_tokens` | integer | same | `cache_creation_input_tokens`, summed. The 1h/5m cache split is collapsed into this one number |
| `usage_cache_read_tokens` | integer | same | `cache_read_input_tokens`, summed |
| `usage_total_tokens` | integer | same | Defined as the **sum of the four fields above**, nothing else |
| `usage_transcripts` | integer | same | Count of distinct transcripts that were summed (rework transcripts for the same task each count once) |
| `usage_measured_on` | ISO 8601 date, e.g. `2026-10-25` | same | Date of the latest write of these fields |
| `usage_possibly_incomplete` | the literal `true` only | `task-usage.sh --persist` | Set when the transcripts that were summed looked partly pruned, so the numbers are a **lower bound**. Absent means no known gap; it is never written as `false` |
| `usage_cost_units` | non-negative whole number | `task-usage.sh --persist`, `/close-story` | The task's cost-equivalent units: a labelled derived view computed from the four token counts and the dated per-model ratios, rounded once to whole units. Absent for a task with an unpriced transcript |

Rules:

- **Absence means "not measured", not zero.** A task without these fields has not been measured (or its transcripts were gone); readers must never display a missing field as `0`. An explicit `0` means a measured zero.
- **Advisory.** The fields record evidence for budgeting and never change a task's Passed/Failed outcome.
- **Thinking tokens** are counted only to the extent they appear in `output_tokens`. Verified 2026-10-25 against 16,239 real `message.usage` objects from Claude Code subagent transcripts that carried `output_tokens_details.thinking_tokens`: in every one, `thinking_tokens <= output_tokens`, so thinking is a **subset of** `output_tokens` and is already inside `usage_output_tokens`. It is not a separate field and must not be added on top. Thinking tokens are not broken out into a field of their own: many usage lines (more than half in a 400-transcript sample) carry no `output_tokens_details` at all, so no reliable separate thinking figure exists.
- **1h/5m cache split.** In the same sample, `cache_creation.ephemeral_1h_input_tokens + cache_creation.ephemeral_5m_input_tokens` equalled `cache_creation_input_tokens` on every line (36,711 of 36,711), which is why summing `cache_creation_input_tokens` alone loses nothing.
- **The cost-equivalent unit is a labelled derived view, not a currency amount.** `usage_cost_units` sits beside the four raw token counts and replaces none of them. No dollar (or other currency) figure is stored; the ratios live in the dated per-model config `project/configs/token-price-ratios.json`. The value is a non-negative whole number, digits only, and `scripts/validate-board.sh` rejects a negative, decimal or non-numeric value. Formula and rounding: `project/documentation/task-usage.md`, "The cost-equivalent unit".

> `task_changed_files` is **not** a frontmatter field despite the similar name. It lives in the bundle manifest at `project/queue/bundle-<E##_S##>.json`, keyed by task ID.

### Usage fields on stories (per-story token accounting)

Sixteen story fields record the tokens a story consumed, as two separate parts and their sum. Like the task fields above they are **runtime-written and never authored by hand**: they are written by `/close-story` and by `scripts/task-usage.sh --persist`. They are **story-only**: `scripts/validate-board.sh` allow-lists them in a `STORY_USAGE_KEYS` group for stories, and **epics do not carry them** (nor do tasks, which have their own `usage_*` set above). Token values are non-negative integers written as plain decimal digits, with no separators.

| Field | Type | Written by | Meaning |
|---|---|---|---|
| `usage_tasks_input_tokens` | integer | `/close-story`, `task-usage.sh --persist` | Sum of the story's tasks' `usage_input_tokens` |
| `usage_tasks_output_tokens` | integer | same | Sum of the story's tasks' `usage_output_tokens` |
| `usage_tasks_cache_write_tokens` | integer | same | Sum of the story's tasks' `usage_cache_write_tokens` |
| `usage_tasks_cache_read_tokens` | integer | same | Sum of the story's tasks' `usage_cache_read_tokens` |
| `usage_tasks_total_tokens` | integer | same | Sum of the four `usage_tasks_*` fields above, i.e. the task part of the story's usage |
| `usage_overhead_input_tokens` | integer | same | The story's allocated share of Scrum Master and orchestrator overhead, fresh input tokens |
| `usage_overhead_output_tokens` | integer | same | The same share, output tokens |
| `usage_overhead_cache_write_tokens` | integer | same | The same share, cache-write tokens |
| `usage_overhead_cache_read_tokens` | integer | same | The same share, cache-read tokens |
| `usage_overhead_total_tokens` | integer | same | Sum of the four `usage_overhead_*` fields above, i.e. the overhead part of the story's usage |
| `usage_total_tokens` | integer | same | `usage_tasks_total_tokens` plus `usage_overhead_total_tokens`, nothing else |
| `usage_measured_on` | ISO 8601 date, e.g. `2026-10-25` | same | Date of the latest write of these fields |
| `usage_possibly_incomplete` | the literal `true` only | same | Set on the story when **any of its tasks** carries `usage_possibly_incomplete: true`, so the story's numbers are a **lower bound**. Absent means no known gap; it is never written as `false` |
| `usage_tasks_cost_units` | non-negative whole number | same | Sum of the story's tasks' cost-equivalent units (the task part). Derived view, not a currency amount |
| `usage_overhead_cost_units` | non-negative whole number | same | The story's allocated share of overhead, in cost-equivalent units |
| `usage_cost_units` | non-negative whole number | same | `usage_tasks_cost_units` plus `usage_overhead_cost_units`, nothing else |

Rules:

- **Absence means "not measured", not zero.** A story without these fields has not been measured; readers must never display a missing field as `0`. An explicit `0` means a measured zero.
- **The two parts are separate.** The task part (`usage_tasks_*`) and the allocated overhead part (`usage_overhead_*`) are kept as distinct numbers, so neither is hidden inside the other; `usage_total_tokens` is only their sum.
- **The allocation rule is not defined here.** How overhead is split across stories is owned by `project/documentation/task-usage.md`; this schema records only the resulting numbers.
- **Advisory.** The fields record evidence for budgeting and never change a story's status or a task's Passed/Failed outcome.
- **The cost-equivalent fields are a labelled derived view, not a currency amount**, as for tasks. No dollar figure is stored; the ratios live in the dated per-model config. Like the token fields they follow the absence rule above (absent means not measured, an explicit `0` is a measured zero), a partial story (one with an unpriced task) carries none of the three, and the validator rejects a negative, decimal or non-numeric value.

---

## Story Format Standards

## Reopen Tracking Fields

**`dates_previously_completed`, `reopened_on`, `reopened_reason`** — These fields are **only populated when a previously completed item is being reopened and modified**. Leave them blank on first-run items. All three support multiple reopen cycles, but they are **not written the same way**:

- `dates_previously_completed` and `reopened_on` hold a plain comma-separated string, e.g. `reopened_on: 2026-02-01, 2026-04-10`. Bare dates need no quoting, so this parses fine.
- `reopened_reason` **must be a YAML list** (a block sequence, one `- "reason"` per line). It cannot be comma-separated, because reopen reasons are free text that routinely contains colons and commas and therefore has to be quoted — and a run of comma-separated quoted strings (`reopened_reason: "A", "B"`) is not valid YAML. This schema previously documented exactly that invalid form, and every board file that followed it became unparseable: the board parser skipped those files silently, so the board under-reported itself with no error surfaced anywhere. 14 files were repaired on 2026-09-13; do not reintroduce the comma-separated form here.

Note the resulting asymmetry is deliberate and load-bearing, not an oversight: the first two fields stay strings because migrating them would churn every existing file for no parsing benefit.

## Planning Fields

**`priority`** (stories, optional) — Relative planning priority, e.g. `P0`, `P2`, or a range such as `P0-P1`. Advisory only; no agent behaviour keys off it.

**`depends_on`** (stories and tasks, optional) — Board IDs this item depends on, e.g. `E19_S02`. Advisory only.

> **Deprecated spellings.** `epic:`, `story:`, `date_added:`, `dependencies:`, and `reopens:` were used on older board files and are **not** valid. Use `epic_id`, `story_id`, `date_created`, `depends_on`, and the reopen tracking fields respectively. All existing files were normalised on 2026-08-19; `scripts/validate-board.sh` rejects the old spellings so the drift cannot reappear.

## Documentation Provenance Field

**`docs`** — Optional YAML list of documentation files affected by the board item. Use repo-relative paths such as `README.md` or `docs/API.md`.

- Purpose: lets documentation workflows such as `/doc` trace which board items most recently affected a documentation file.
- Scope: may appear on epics, stories, or tasks.
- Optionality: existing board files remain valid when `docs` is omitted.
- Format: use a YAML list. Inline (`docs: ["README.md"]`) and expanded list styles are both valid.

## Epic Provenance Field

**`provenance`** (epics only, optional) — Records how the epic came to exist: whether it was
planned through the normal Jenga workflow or reverse-engineered from code that already existed.

- **Valid values:** `backfilled` — the only recognised value.
- **`provenance: backfilled`** means the epic was generated by `/uncharted onboard` from a
  pre-existing codebase, rather than authored through the normal planning flow (`/pi-plan`,
  `/brainstorm`, `/todo`, or the Scrum Master breaking down a user request).
- **Absence means normally-authored.** An epic with no `provenance` field was authored through
  the standard planning flow. There is no explicit value for this — omission *is* the signal.
- **Optional and backward compatible.** Every existing epic omits `provenance` and remains valid.
  `scripts/validate-board.sh` accepts the key when present and never requires it.
- **Scope:** epics only. Stories and tasks do not carry `provenance`; a backfilled epic's children
  are identified by their parent, not by a marker of their own.

### What `backfilled` implies

A backfilled epic describes **code that already exists**. Its Purpose section documents a
subsystem that was discovered, not a capability to be built. Consequently its stories and tasks
describe **understanding and integration work** — documenting behaviour, adding missing tests,
identifying risk areas, bringing the subsystem under board provenance — and **not original
construction**. Agents and humans reading the board should not treat a backfilled epic's
Definition of Done as a build plan, and should not assume that an incomplete-looking backfilled
epic represents unbuilt functionality.

## Board Item Tag Conventions

Two bracketed title-tag conventions mark board items whose nature differs from ordinary delivery
work: `[SPIKE]` (bounded research) and `[ARCH]` (durable architectural inventory). Both are
**title-text conventions, not frontmatter fields** — there is no `tag:` key; the tag is written
directly into the item's `title` (e.g. `title: "[SPIKE] Security Section"`) and is not validated or
enforced by `scripts/validate-board.sh`, which treats `title` as free text. Using either tag is
advisory: it signals intent to readers of the board, `/status` output, and rollup logic, but nothing
currently gates on its presence.

### `[SPIKE]` — Bounded Research

**Scope:** story and task level, **and rapports** (extended by `E35_S03_T01`, see below).

**Meaning:** a time-boxed research or exploration effort whose output is a decision, a design note,
or an answered question — **not** shippable implementation code. Existing usage (`E06_S03_spike-editable-board.md`,
`E08_S02_spike-security-section.md`) follows a consistent shape:

- Bracketed title: `title: "[SPIKE] <Topic>"`.
- A `## Spike Questions to Answer` section (or equivalent) in place of, or alongside, ordinary
  Acceptance Criteria.
- A Definition of Done line stating that no implementation code is produced by the spike itself —
  only findings, a design note, or a recommendation that a follow-up story/task will act on.

`[SPIKE]` predates this document; this section formalizes an existing informal convention rather
than introducing new behavior.

**Rapport scope extension (`E35_S03_T01`):** `[SPIKE]` also applies to a problem rapport (see
`project/rapports/problems/`) via the same title-text convention — a `[SPIKE] <Topic>` prefix on
the rapport's own title/header field, not a frontmatter key (rapports don't carry board
frontmatter at all). This marks a rapport as itself surfacing a bounded research question or a
distinct idea worth tracking, independent of whatever problem the rapport was originally filed
to report. In practice this happens as part of the idea-lifecycle outcome-record mechanism
(`E35_S03`): when a `project/ideas.md` entry that originated from a rapport (see
`skills/idea/SKILL.md`'s "Source-Rapport Link Convention") is later promoted or rejected, the
outcome-record step updates that rapport with the decision and prefixes its title `[SPIKE]` if
it isn't already tagged. As with the story/task usage above, this is advisory only — nothing
validates or enforces the prefix's presence, and a rapport's normal `Type:`/`Related
Epic/Story/Task` fields (per `templates/PROBLEM_RAPPORT_TEMPLATE.md`) are unaffected by it.

### `[ARCH]` — Durable Architectural Inventory

**Scope:** epic, story, and task level. This is the **first tag extended to epic level** — `[SPIKE]`
has never applied above story/task.

**Meaning:** durable architectural-inventory record-keeping — capturing how existing or
newly-understood code is structured, so the record persists as a lasting reference — as distinct
from `[SPIKE]`'s bounded, time-boxed research meaning. `[ARCH]`-tagged items are not "temporary
until answered" the way a spike is; they are the durable output itself (e.g. graph nodes/edges,
architecture documentation) and are not expected to be superseded by a subsequent non-`[ARCH]` item
the way a spike's findings feed into a normal follow-up.

Introduced for E20_S08's conversational architecture elicitation flow (`/uncharted` integration),
where generated board items record architectural understanding of code rather than proposing new
delivery work, at a scale (potentially a whole investigated subsystem) that can reach epic level.

**Explicitly distinct from `[SPIKE]`:**

| | `[SPIKE]` | `[ARCH]` |
|---|---|---|
| Nature | Bounded, time-boxed research | Durable architectural record |
| Valid levels | Story, task | Epic, story, task |
| Typical DoD | "No implementation code produced" | Graph nodes/edges written, or architecture documented |
| Lifecycle | Findings feed a follow-up item | The record itself is the lasting artifact |

Do not use `[ARCH]` and `[SPIKE]` interchangeably or on the same item — pick whichever meaning
actually applies. An epic can only ever be `[ARCH]` (or untagged); `[SPIKE]` is not valid at epic
level.

## Execution Scope Fields (Task)

These six fields control the execution footprint of a task within the `/jenga` and `/do` workflows. They are **optional** — omitting all six is valid and equivalent to `execution_scope: task` / `needs_docs: true`.

**`execution_scope`**
- Valid values: `task` | `story` | `epic` | `inline` | `light`
- When required: optional; omit for legacy tasks (runtime default: `task`)
- Description: defines how broadly this task's implementation touches the codebase.
  - `task` — standard single-task scope (default)
  - `story` — task may touch files across multiple tasks in the same story
  - `epic` — task may touch files across stories; requires `epic_scope_approval: true` on the parent epic
  - `inline` — trivial change (e.g. config tweak, comment, schema doc); no execution plan or summary document is needed
  - `light` — sits between `inline` and `task` in scope: a single developer subagent pass with no worktree, self-verified via `scripts/smoke-harness.sh` in lieu of a separate tester invocation. The self-check runs only `scripts/smoke.sh` or the test files the project's own scope map selects for the change (never the whole suite) and may verify nothing (exit 3); if the smoke harness fails or verifies nothing, execution falls back to `task` scope and the Tester judges the task

**`needs_docs`**
- Valid values: `true` | `false`
- When required: optional; omit for legacy tasks (runtime default: `true`)
- Description: when `false`, the developer agent skips writing an execution plan and execution summary for this task. Automatically implied as `false` when `execution_scope: inline`.

**`scope_rationale`**
- Valid values: any non-empty string; must include a measurable claim (e.g. a file count or line count)
- When required: required when `execution_scope` is explicitly set to any value
- Description: a brief justification explaining why the chosen scope is appropriate. Validators reject a blank value when `execution_scope` is present.

**`jenga_assigned`**
- Valid values: `true` | `false`
- When required: optional; omit for legacy tasks (runtime default: `true`)
- Description: indicates whether the execution scope was assigned by the `/jenga` orchestrator (`true`) or overridden by a human (`false`). When `false`, `override_justification` is required.

**`override_justification`**
- Valid values: any non-empty string
- When required: required when `jenga_assigned: false`
- Description: explains why the human operator overrode the machine-assigned scope. Must be non-empty when present.
- **Mechanically enforced** by `scripts/validate-board.sh` — unlike the equivalent `crucial_level` and
  `scope_rationale` pairing rules, which are authoring discipline only. The reason for the difference is
  that `skills/j-do/SKILL.md`'s step 4.1 *halts dispatch* on `jenga_assigned: false` with an empty
  `override_justification`, so a violation makes the task unworkable rather than merely untidy. 35 task
  files accumulated the invalid pairing before the check existed (found 2026-10-04 when `/do E28_S18_T01`
  halted); all 35 were repaired to `jenga_assigned: true`, since an empty justification means no human
  override was ever actually recorded. Regression coverage: `tests/validate-board-override-pairing.bats`.

**`epic_scope_approval`**
- Valid values: `true` | `false`
- When required: required on the **epic** frontmatter (as `true`) before any task with `execution_scope: epic` may be executed; the task frontmatter carries this field for reference only
- Description: the authoritative value is always read from the **epic** frontmatter, not the task. This field is **set by the human operator only** — neither the scrum-master nor the developer agent may set it to `true`. Its absence on the epic is equivalent to `false`.

These rules apply to every story file written or amended by the **Scrum Master**. They are enforced at write time by `scripts/validate-story-format.sh`.

## Crucial Flag Fields (Story, Task)

These three fields let a story or task declare an elevated caution tier — a signal that the item carries more risk than usual and should be handled with extra care during execution and review. They are **optional** — omitting all three is valid and means no elevated caution applies.

**`crucial_level`**
- Valid values: `advisory` | `gated` | `locked`
- When required: optional; absence means no elevated caution (same "absence is the signal" convention used by `provenance` and the execution-scope fields)
- Description: declares the item's caution tier.
  - `advisory` — proceed as normal but flag the elevated risk for reviewers
  - `gated` — requires explicit confirmation before execution proceeds
  - `locked` — execution is blocked until the tier is downgraded or cleared by an authorised party

**`crucial_set_by`**
- Valid values: `user` | `scrum-master` | `<agent>-escalation` (e.g. `developer-escalation`, `tester-escalation`)
- When required: required when `crucial_level` is set
- Description: records who or what set the caution tier — a human operator, the scrum-master during planning, or an agent escalating mid-execution.

**`crucial_note`**
- Valid values: any non-empty string
- When required: required whenever `crucial_level` is set (same required-when-present pattern as `scope_rationale`)
- Description: a free-text justification explaining why the item was assigned this caution tier. Validators reject a blank value when `crucial_level` is present.

**Scope: stories and tasks only.** Epics do not carry these fields — an epic's risk gating is already handled by `epic_scope_approval` (see Execution Scope Fields above). A story or task's `crucial_level` is independent of any execution-scope value on the same item.

**Backward compatibility.** Existing board files that omit all three fields (`crucial_level`, `crucial_set_by`, `crucial_note`) remain valid, exactly like the `docs` field and the execution-scope fields. Agents must not reject board files that lack them.

## Declined Crucial Proposal Fields (Story, Task)

These two fields record that a scrum-master heuristic proposed a `crucial_level` for this specific item (per the "Crucial Level Heuristic Proposal" step in `agents/scrum-master.md`) and the user explicitly declined it in-session. This is the **authoritative decline-tracking mechanism** — `agents/scrum-master.md`'s breakdown step checks it before evaluating the heuristic list again, so a declined proposal is not silently re-surfaced on a later breakdown pass over the same item. They follow the same "optional field, absence is the signal, backward compatible" convention already used by `docs`, `provenance`, and the execution-scope fields, and the same required-when-present pairing already used by `crucial_level`/`crucial_note`.

**`crucial_declined`**
- Valid values: `true` (the only recognised value)
- When required: optional; absence means no declined proposal is on record for this item — same "absence is the signal" convention used by `provenance`. There is no `false` state to write: an item either has a recorded decline or it doesn't.
- Description: a boolean marker, deliberately separate from free text, so the scrum-master breakdown step can check a single unambiguous field before re-proposing rather than parsing prose for intent.

**`crucial_declined_note`**
- Valid values: any non-empty string
- When required: required when `crucial_declined: true` (same required-when-present pattern as `crucial_note`)
- Description: free-text record of which heuristic(s) matched (from the fixed list in `agents/scrum-master.md`'s "Crucial Level Heuristic Proposal" section), the `crucial_level` tier that was proposed, and the date the user declined it — e.g. `"Declined 2026-08-27: matched 'schema/frontmatter contracts' heuristic, proposed advisory tier; user declined without further reason."` Validators reject a blank value when `crucial_declined` is present.

**Scope: stories and tasks only** — same scope as the Crucial Flag Fields above.

**Relationship to `crucial_level`.** `crucial_declined` and `crucial_level` are mutually exclusive in the normal flow: if the user *confirms* a proposal, the item gets `crucial_level`/`crucial_set_by: scrum-master`/`crucial_note` and no decline is recorded; if the user *declines*, the item gets `crucial_declined: true`/`crucial_declined_note` and none of the three `crucial_level` fields are set. A human operator may still set `crucial_level` directly on an item that also carries a recorded decline (e.g. deciding later, independent of the scrum-master's proposal, that the item should be flagged) — the fields are not validated as exclusive, only documented as normally following one path or the other.

**Backward compatibility.** Existing board files that omit both fields remain valid — no item has ever had a decline recorded before this convention existed, so every pre-existing file is trivially compliant.

## External Refs Fields (Epic, Story, Task)

`external_refs` gives a board item one documented home for its links to items in external systems: a Jira issue, a Confluence page, a Bitbucket repo or pull request. It is **one list field** on epics, stories and tasks, deliberately not separate `jira_key` / `confluence_url` / `bitbucket_repo` fields: a new system adds a new `system` value, never a new frontmatter key. It follows the same "optional field, absence is the signal, backward compatible" convention already used by `docs`, `provenance`, and the `crucial_*` fields.

**`external_refs`**
- Valid values: a YAML list; each entry is a mapping with the keys below
- When required: optional; **absence means "no external links"**. An empty list (`external_refs: []`) carries the same meaning.
- Description: the external items this board item is linked to.

Entry keys (every entry):

| Key | Required | Valid values |
|---|---|---|
| `system` | yes | `jira` \| `confluence` \| `bitbucket` |
| `kind` | yes | one of the kinds valid for that `system` (table below) |
| `key` **or** `url` | yes, exactly one of the two | `key`: a Jira issue key such as `PROJ-123` (only meaningful for `system: jira`); `url`: the URL of the item. Both present, or neither, is malformed. |
| `linked_on` | yes | ISO date `YYYY-MM-DD`: the day the link was recorded |

Valid `kind` per `system`:

| `system` | Valid `kind` values |
|---|---|
| `jira` | `issue` |
| `confluence` | `page` |
| `bitbucket` | `repo`, `pull-request` |

Adding a system later means adding a row to both tables here and to the validator's value lists; it never means adding a frontmatter key.

**On-disk shape.** A block list of mappings, one entry per `- system:` line, the remaining keys of the entry indented to align under `system`:

```yaml
external_refs:
  - system: jira
    kind: issue
    key: PROJ-123
    linked_on: 2026-10-06
  - system: confluence
    kind: page
    url: https://example.atlassian.net/wiki/spaces/PROJ/pages/123456
    linked_on: 2026-10-06
```

*Parser constraint and why this shape.* `scripts/validate-board.sh`'s hand-rolled `parse_frontmatter()` understands only scalar values, `[a, b]` flow lists and `  - item` lists of plain strings. It cannot read a block list of mappings, and without a change it would report `system`, `kind`, `key`, `url` and `linked_on` lines as unknown top-level keys. The block list of mappings is nonetheless the chosen shape: it is the form humans expect to read and edit as YAML, it is parsed correctly by PyYAML (which `assert_parses_as_yaml` in the same script already uses as its real-YAML check), and it keeps each entry self-describing. The alternative, a flow mapping per line (`  - {system: jira, kind: issue, key: PROJ-123, linked_on: 2026-10-06}`), would have slipped past the existing string-list branch of `parse_frontmatter()` but was rejected: it would be read as one opaque string, so no per-entry check (missing `system`, both or neither of `key` / `url`, non-date `linked_on`) could run, and it wraps badly for long URLs. `E71_S03_T02` therefore extends the validator to read the block-list-of-mappings shape and to enforce the entry rules above; until that task lands, the validator does not yet know the field.

**Ownership.** Only the **scrum-master** writes `external_refs` (and the skip marker below), and only through the link script delivered by `E71_S04`, so every write goes through the same lock and validation path as other board writes. The **developer** and **tester** agents may read `external_refs` and surface it in their context (for example to name the Jira key a task belongs to), but never write, add, edit or remove it. The read-only reader is `scripts/read-external-refs.sh <item-id> [--system jira] [--kind issue]` (it prints the validated Jira `key` of each matching entry, one per line, and never writes).

**Scope: epics, stories and tasks.** Unlike the Crucial Flag Fields, epics carry these fields too.

**Backward compatibility.** Board files that omit `external_refs` (every file on the board before this convention existed) remain valid unchanged. Agents and board tools must not reject a file for lacking it, and must not drop, reorder or rewrite it when it is present.

## Declined External Refs Fields (Epic, Story, Task)

These two fields record that the user was offered the chance to link this item to an external system (the link prompt in `E71_S05` / `E71_S06`) and explicitly chose to skip it. They are the **authoritative skip-tracking mechanism**: `E71_S05` and `E71_S06` check `external_refs_declined` before prompting, so an item that was skipped is not re-asked on a later pass. The shape deliberately mirrors `crucial_declined` / `crucial_declined_note` above.

**`external_refs_declined`**
- Valid values: `true` (the only recognised value)
- When required: optional; absence means no skip is on record for this item. There is no `false` state to write: an item either has a recorded skip or it doesn't.
- Description: a boolean marker, deliberately separate from free text, so the link-prompt flows can check a single unambiguous field instead of parsing prose.

**`external_refs_declined_note`**
- Valid values: any non-empty string
- When required: required when `external_refs_declined: true` (same required-when-present pattern as `crucial_declined_note`)
- Description: free-text record naming the date and that the user skipped the link prompt, e.g. `"Skipped 2026-10-06: user chose not to link this item to Jira/Confluence/Bitbucket."` Validators reject a blank value when `external_refs_declined` is present.

**Ownership.** Written only by the scrum-master through the `E71_S04` link script; developer and tester never write it.

**Relationship to `external_refs`.** `external_refs_declined` and a non-empty `external_refs` list are mutually exclusive in the normal flow: if the user links the item, it gets `external_refs` entries and no skip is recorded; if the user skips, it gets `external_refs_declined: true` / `external_refs_declined_note` and no entries. Linking an item that carries a recorded skip later is allowed (the user changed their mind); the fields are not validated as exclusive, only documented as normally following one path or the other.

**Scope: epics, stories and tasks.**

**Backward compatibility.** Existing board files that omit both fields remain valid; no item has ever had a skip recorded before this convention existed. Agents must not reject board files that lack them.

### Acceptance Criteria (`## Acceptance Criteria`)

- **Required** — the section must exist in every story file.
- **Format-agnostic** — may be prose, a numbered list, or checkboxes (`- [ ]`). No structural requirement beyond the section being present.
- **Owner: Scrum Master** writes the AC when creating or amending the story.

### Definition of Done (`## Definition of Done`)

- **Required** — the section must exist in every story file.
- **Must use `- [ ]` checkboxes** — plain bullet points (`- text`) are **not** valid. Each criterion must be written as an unchecked checkbox so the Tester can tick it during verification.
- **Owner: Scrum Master** writes the DoD checkboxes when creating or amending the story. **Tester** ticks each `- [ ]` to `- [x]` during the test run, and on the story-closing pass (every task in the story's `tasks:` list terminal) every box must be ticked before it writes any `Passed` or `Passed with remarks` status. On a mid-story pass, boxes gated on a still-outstanding sibling task are legitimately left unticked and the story is set to `In Progress`, never `Passed` (see `agents/tester.md` step 6c-6e).

### Validation script

Run `scripts/validate-story-format.sh <path-to-story-file>` to verify a story file meets these requirements. The script exits 0 on success and non-zero with a descriptive error message on failure.

Run `scripts/validate-board.sh <path-to-board-file>` to validate epic, story, or task frontmatter keys. The helper accepts optional `docs` and (on epics) `provenance` annotations, and remains backward compatible with existing board files that omit them. Validator support for `external_refs` and the `external_refs_declined*` marker (see External Refs Fields) is delivered by `E71_S03_T02`.

---

## Criterion Verify Links (Task)

A task criterion may say how it is checked, in a trailing parenthesised clause written once, on the board side
(`project/documentation/test-first-rules.md`, section 7: no annotation in the test file, `test-links.json` is not the store).

**The two forms.**

| Form | Meaning | Example |
|---|---|---|
| `(verify: test <file>::<name>)` | the criterion is checked by the named test | `- [ ] The script exits 2 on an unknown flag (verify: test tests/foo.bats::"unknown flag exits 2")` |
| `(verify: diff)` | the criterion is checked by reading the diff; no test is named; it takes no arguments | `- [ ] The skill text names the new flag (verify: diff)` |

- `<file>` is a repo-relative path with no spaces. `<name>` is the test's name, written in double quotes when it
  contains a space (`tests/foo.bats::"unknown flag exits 2"`); without a space the quotes are optional. A quoted name
  may not itself contain a double quote.
- **The value set is closed.** The accepted kinds are `test` and `diff`. A later story widens the set (`E101` plans the
  same marker with a larger set); the validator holds the kinds in one list, `VERIFY_KINDS` in `scripts/validate-board.sh`,
  and its unknown-kind error prints that list.

**Where it counts.** Only on a criterion line (`- [ ]` or `- [x]`) inside the `## Acceptance Criteria` section of a
**task** file, as the last thing on the criterion's last line (a wrapped criterion carries it on its last wrapped line).
The word `verify:` anywhere else (description prose, story or epic files, fenced code blocks) is not a link and is never
validated. Text inside backtick spans is ignored, so a criterion that talks about `(verify: diff)` in code formatting is
not a link.

**What `scripts/validate-board.sh` checks: form only.** A malformed clause (an unknown kind, `test` without `::<name>`,
an empty file or name, arguments after `diff`, an unterminated quote) is an error that names the file and the line. **A
task with no `verify:` clause at all is valid, and so is every task written before this section existed**: the validator
is the pre-commit `block` item `board-frontmatter-valid`, so a presence rule there would refuse the commit of every
existing behaviour task.

**Behaviour tasks (enforced by the checker, not by the validator).** Whether a behaviour task carries a link is checked
by `scripts/check-criterion-links.sh` (`E104_S02_T02`). This section is its one definition:

- A **behaviour criterion** is a criterion line that names a path which the `behaviour` rows of the path-to-class table in
  `scripts/classify-task-behaviour.sh` match. That table is the one source; this schema names it and does not copy it.
- A **behaviour task** is a task whose `execution_scope` is written explicitly as `task` or `story` and that has at least
  one behaviour criterion. A task with no `execution_scope` (a legacy task) is never a behaviour task, so legacy tasks are
  not flagged. Tasks of scope `inline` and `light` are excluded (`test-first-rules.md`, section 9).
- A behaviour task must carry `verify: test` or `verify: diff` on at least one criterion. Documentation and skill-text
  tasks declare `verify: diff` (`test-first-rules.md`, section 9). Interface-line eligibility (`test-first-rules.md`,
  section 8) is unchanged and not part of this rule.
- **This is a proxy.** It reads a path named in a criterion, which exists before any work is done. The real
  classification of finished work is `scripts/classify-task-behaviour.sh`, which classifies the files a task's commits
  actually changed. The two differ because a criterion can name a path the task never touches, and a task can change
  behaviour files its criteria never name; the proxy is what is knowable at breakdown and review time, the measurement is
  what is knowable afterwards.

**Backward compatibility.** Absence of `verify:` is valid, always. Agents and validators must not reject a task file
because it lacks the clause.

---

## Linking Convention

- Every story file must list its parent epic ID in the `epic_id` frontmatter field.
- Every task file must list both `story_id` and `epic_id`.
- Every epic file must list all of its constituent story IDs in the `stories` array.
- Every story file must list all of its constituent task IDs in the `tasks` array.
- These lists are the authoritative index. The scrum master maintains them; other agents must not modify them.

---

## File Locking (Concurrency Control)

Board file writes (task/story/epic frontmatter updates) are enforced through `scripts/with-lock.sh`, not through agents manually implementing a check-wait-retry convention. The earlier prose-only protocol ("check for a `<filename>.lock` file, wait, retry, then create/delete it yourself") was purely advisory — nothing stopped two writers from both deciding the lock was free at the same instant. `scripts/with-lock.sh` closes that gap with a real mutual-exclusion primitive.

**Usage:**

```bash
scripts/with-lock.sh <target-file> -- <command> [args...]
```

The script acquires an exclusive lock keyed to `<target-file>`, runs `<command> [args...]` only once the lock is held, and always releases the lock afterward — on success, on failure, and on `INT`/`TERM` signals. Agents (scrum-master, tester) MUST wrap every board file write through this script rather than reading/writing a `.lock` file by hand.

**Lock primitive.** The script uses `mkdir "<target-file>.lock.d"` as the exclusivity check, not `flock`. `flock` is a Linux-only (`util-linux`) utility and is not available by default on macOS/BSD — this repo runs on Darwin, so a `flock`-only implementation would silently not work for every contributor on macOS. `mkdir` is atomic on every POSIX platform this project targets: when multiple processes race to create the same directory, exactly one succeeds and every other caller fails immediately (`EEXIST`) — there is no window where two callers can both believe they hold the lock.

**Waiting and failure behavior.** If the lock is already held, the script polls (default every 0.2s, `WITH_LOCK_POLL_SECONDS`) until either the lock is released or a timeout elapses (default 30s, `WITH_LOCK_TIMEOUT_SECONDS`). If the timeout elapses first, the script exits `2` **without ever running the wrapped command** — a fail-safe abort, never a silent overwrite. A lock still held after `WITH_LOCK_STALE_SECONDS` (default 60s) is treated as abandoned (e.g. a crashed holder) and reclaimed; reclamation only clears the lock directory, it does not itself grant the lock, so simultaneous reclaim attempts by multiple waiters still cannot let more than one of them proceed — the next `mkdir` in each waiter's loop remains the sole arbiter.

**Example — a status write wrapped in the lock:**

```bash
scripts/with-lock.sh project/board/tasks/E01_S02_T03_example.md -- \
  bash -c 'update_task_status project/board/tasks/E01_S02_T03_example.md Passed'
```

If a caller cannot acquire the lock within the timeout, treat it the same as the old protocol's "still locked after retry" case: abort the write and write a problem rapport rather than bypassing the script.

---

## Rapport Types

| Type                    | Used by            | Location                                        |
|-------------------------|--------------------|-------------------------------------------------|
| `conflict`              | developer          | `project/rapports/problems/`                    |
| `implementation_blocker`| developer          | `project/rapports/problems/`                    |
| `security_concern`      | developer          | `project/rapports/problems/`                    |
| `test_failure`          | tester             | `project/rapports/problems/`                    |
| `analysis`              | tester             | `project/rapports/analysis/`                    |
| `crucial_escalation`    | developer, tester  | `project/rapports/problems/`                    |

### `crucial_escalation` — concrete-reason requirement

A `crucial_escalation` rapport is filed mid-task when developer or tester discovers something that changes an item's risk profile and warrants raising its `crucial_level` (see E39 — Crucial Flag). It is routed through the same rapport/trigger queue as every other rapport type (`on_session_end.sh` → `scrum_triggers.jsonl`), since no synchronous interrupt exists for a backgrounded subagent.

The rapport's reason **must include at least one concrete, checkable fact** — a specific file/path, an exact error message, a reproduction count, or a quantifiable impact (e.g. "affects 12 downstream tasks", "data loss observed on 2 of 2 reproduction attempts"). A subjective statement alone (e.g. "this seems risky", "this feels important") is **not** acceptable.

This is the same numeric-claim bar already established for `scope_rationale` in `agents/scrum-master.md` (see its "scope_rationale — Mandatory Population Rules" section) — reused here deliberately so the concrete-reason standard is consistent across the codebase rather than a new one-off rule invented for this rapport type. Enforcing this rule (rejecting generic text) is scrum-master's responsibility when it reviews the rapport, not something checked at write time.

A `crucial_escalation` rapport must also name the target item's ID (`E##`, `E##_S##`, or `E##_S##_T##`) whose `crucial_level` is being escalated. No new field is introduced for this — it uses the rapport's existing "Related Epic" / "Related Story" / "Related Task" header fields (see `templates/PROBLEM_RAPPORT_TEMPLATE.md`).

---

## Queue Trigger Types

### `scrum_triggers.jsonl` — processed by scrum master at session start

| Type             | Written by  | Purpose                                                |
|------------------|-------------|--------------------------------------------------------|
| `rapport_review` | on_session_end.sh | New problem rapport(s) detected; create backlog items or mark Failed |
| `status_review`  | on_session_end.sh | Session ended; review board for stale statuses        |
| `story_rollup`   | tester / on_session_end.sh | All tasks under story complete; check rollup |
| `elicitation_resume` | on_session_end.sh (from a scrum-master `elicitation_paused` handoff) | A `/uncharted` conversational architecture elicitation (E20_S08_T03) paused mid-run; resume it from the state file persisted by `skills/uncharted/scripts/elicitation-state.sh` |

### `developer_triggers.jsonl` — processed by developer at session start

| Type                     | Written by          | Purpose                                       |
|--------------------------|---------------------|-----------------------------------------------|
| `implementation_assignment` | on_session_end.sh (from scrum-master handoff) | New tasks ready for implementation |
| `rework_assignment`      | on_session_end.sh (from tester handoff) | Tests failed; address rapport and re-implement |

### `tester_triggers.jsonl` — processed by tester at session start

| Type              | Written by          | Purpose                                         |
|-------------------|---------------------|-------------------------------------------------|
| `test_assignment` | on_session_end.sh (from developer handoff) | Implementation complete; run tests against worktree |

### `.break_request.json` — the break signal, consumed by the loop that honours it

**File:** `project/queue/.break_request.json`

A **transient runtime signal**, like the handoff files below it — not a board item. It carries no board
status value, is not subject to the board status vocabulary, and is never a thing to roll up or report on.
Its absence is the normal steady state.

It exists because a slash command cannot reach a running loop. `/jenga` Phase 4, `/do`'s step 8 loop and
`/dooo`'s fan-out all keep advancing on their own, and a background sub-agent has no channel to receive a
command typed by the operator. So `/break` does not interrupt anything: it writes this file, and every
orchestration loop checks for it at its own task boundary. That indirection is the whole design.

#### Fields

| Field | Type | Meaning |
|---|---|---|
| `mode` | `"soft"` \| `"hard"` | `soft` is consumed by the first loop that honours it; `hard` persists until `/break clear` |
| `with_status` | boolean | Whether the halting loop should also print the scoped execution rapport |
| `requested_at` | ISO-8601 UTC string | When the break was requested |
| `requested_by` | string | Origin of the request, e.g. `"/break"` — for the event log and the halt message |

All four are required. A file missing any of them, or carrying a `mode` outside the two allowed values, is
malformed and is treated exactly as described under "Unparseable" below.

#### Lifecycle — who deletes the file, which is the entire behavioural contract

- **A `soft` flag is deleted by the loop that consumes it.** One-shot: the first loop to reach a task
  boundary reports the break, halts, and removes the flag as part of the same step. The next `/do` or
  `/jenga` run proceeds normally. This is "let me look at this one thing".
- **A `hard` flag is never deleted by a loop.** It survives consumption and session end, so every
  subsequent orchestration keeps refusing to advance. Only `/break clear` removes it. This is "nobody runs
  the board until I say so".

Consumption is implemented in exactly one place, `skills/j-break/scripts/check-break.sh`. No orchestrator
parses this file itself; a loop that reads `.break_request.json` directly is a bug, because the
consume-and-clear rule would then exist in more than one place and the two would drift.

**Escalation is one-way.** A bare `/break` issued while a `hard` flag is standing leaves the mode `hard` —
a weaker request never silently downgrades a standing hard break. A `soft` flag given `--hard` does become
`hard`. In both directions `requested_at` and `with_status` are refreshed, because the operator has just
restated their intent.

#### Missing, and unparseable

- **Missing file = no break.** This is the overwhelmingly common case and the normal steady state. The
  check is a single existence test with no JSON parsing and no board read, because it runs at every task
  boundary of every loop.
- **Present but unparseable = no break, reported, non-fatal.** A corrupt or malformed flag is ignored with
  a warning on stderr, and the checker exits as though no break existed. Two deliberate choices: exiting
  non-zero would let one bad write wedge every orchestration on the board, and the file is **not** deleted
  because the operator needs to see the evidence. Clearing it is `/break clear`'s job, not the loop's.

### `handoffs/` — per-session transient handoffs, consumed by on_session_end.sh

**Directory:** `project/queue/handoffs/`

Replaces the earlier single-slot `project/queue/.session_handoff.json` file (E37_S01_T01). The single fixed path allowed two sessions ending close together — an in-session tester invocation, or concurrent `/jenga` dispatch running multiple developer/tester pairs at once — to both write the same file before either write was consumed; the second write silently clobbered the first, and the loser's handoff (and, in the worst case, the task it represented) was lost with no error. Live incidents are recorded in `PROJECT_SUMMARY.md`'s E37 section.

**Filename convention:** `project/queue/handoffs/<agent>-<session_id>-<task_id>.json`

- `<agent>` — `scrum-master`, `developer`, or `tester` (matches the handoff body's own `agent` field).
- `<session_id>` — the writing session's id, verbatim. This alone already makes the path collision-free, since each session has a unique id and writes its terminal handoff exactly once (the "last action of its session").
- `<task_id>` — the primary task ID (`E##_S##_T##`) this handoff concerns, included for human-readability/debugging. For the scrum-master's batched `task_ids` array, use the first entry, or the literal string `batch` if the array is empty.

Each file is written by an agent as the **last action** of its session, and is single-use: consumed and deleted by `on_session_end.sh` (per-file, immediately after routing — see `hooks/on_session_end.sh` section 4) once that session's `SessionEnd` hook fires. A file must not persist once it has been consumed. `project/queue/handoffs/*.json` is git-ignored (E37_S01_T02) precisely to enforce this structurally — the directory itself is kept via `.gitkeep`, but individual handoff files must never become durable git artifacts, since a committed one can no longer be told apart from a live pending signal by inspection alone.

**Staleness guard (E37_S01_T02):** before routing a `developer` or `tester` handoff, `on_session_end.sh` checks whether the file's `task_id` is already in a terminal board status (`Passed`, `Passed with remarks`, `Rejected`, `Done`, or `Blocked`). If so, the file is deleted without routing — it is treated as a stale leftover (e.g. one that predates this consumer logic, or one that slipped past the git-ignore rule above) rather than a live signal for already-completed work. This closed a real regression found during testing: `project/queue/handoffs/` had accumulated ~25 committed files for already-`Passed` work before this consumer logic existed to clean them up, and a bare generic glob would have resurrected all of them as fresh `test_assignment`/`story_rollup` triggers on the first `SessionEnd` run after this feature landed. The check is not applied to `scrum-master`'s batched `task_ids` handoffs (a `planning_complete` handoff's tasks are freshly created and cannot already be terminal in practice).

| Field         | Required by          | Notes                                    |
|---------------|----------------------|------------------------------------------|
| `agent`       | all                  | `scrum-master`, `developer`, or `tester` |
| `status`      | all                  | See per-agent values below               |
| `session_id`  | all                  |                                          |
| `task_ids`    | scrum-master only    | Array of task IDs assigned for implementation |
| `task_id`     | developer, tester    | Single task ID                           |
| `story_id`    | all                  |                                          |
| `epic_id`     | all                  |                                          |
| `worktree`    | developer, tester    | Absolute path                            |
| `paths`       | developer, tester    | Commit SHAs                              |
| `rapport_file`| tester only          | Path to rapport if status is failed/error |
| `resolved_context` | all, optional   | Digest of context the sending agent already resolved; see below |
| `date`        | all                  | ISO 8601 UTC                             |

**Status values per agent:**
- `scrum-master`: `planning_complete`
- `developer`: `implementation_complete`
- `tester`: `passed`, `passed_with_remarks`, `failed`, `error`

**`resolved_context` — digest, not a dump (E49).** An optional field a sending agent populates with a short digest of conclusions it already reached while navigating source documents (e.g. which schema fields apply, which skill precedent governs, which decisions are already made) — so the receiving subagent doesn't have to cold-re-read the same files from scratch. It must stay under a size cap of roughly 100 lines (a few hundred tokens), mirroring `scope_rationale`'s "must contain a measurable claim" discipline: a `resolved_context` value that is a raw file dump or exceeds the cap is not valid. The digest is a starting point only — it never restricts the receiving agent from reading full source files when the digest is insufficient or needs verification. The digest body itself lives in a per-task file at `project/queue/context/<agent>-<session_id>-<task_id>.json`, following the same unique-path, single-use, session-scoped convention as `handoffs/` above (not a shared, clobber-prone slot); this handoff's `resolved_context` field holds a reference to (or the inline content of) that file.

**`project/queue/context/` — physical digest files (E49_S01_T02).** The directory itself is kept via `.gitkeep`; individual digest files (`*.json`) are git-ignored for the same reason `handoffs/*.json` is — a committed one can no longer be told apart from a live pending digest by inspection alone. Three scripts implement the convention end to end:

- `scripts/write-context-digest.sh` — the sending agent's write path. Takes `--agent`, `--session-id`, `--task-id`, and digest content (`--content`, `--content-file`, or stdin); enforces the ~100-line cap above by **rejecting** (not truncating) an oversized digest, since a silently-truncated digest could cut off mid-thought and mislead the receiver — the sender is the only party that actually knows what's safe to cut. Writes atomically (tmp file in the same directory, then `mv`) and prints the resulting absolute path to stdout for the caller to place in the handoff's `resolved_context` field.
- `scripts/consume-context-digest.sh <path>` — the receiving agent's read path. Atomically claims the file (rename to a `.claimed.$$` sibling, same TOCTOU-safe pattern `on_session_end.sh` section 4 uses for `handoffs/`), prints its content (full JSON envelope, or just the `digest` field with `--raw`), and deletes it — single-use, like `handoffs/`.
- `scripts/sweep-stale-context-digests.sh` — an age-based backstop (default 24h, overridable), invoked from `hooks/on_session_end.sh` on every session end regardless of agent, for a digest whose intended receiver never calls the consume script (abandoned dispatch, or a receiver that read the raw file directly and forgot to clean up). Age-based rather than routed-and-deleted-immediately like `handoffs/`, because a digest's consumer is a later session that may not have started yet when some unrelated session's `SessionEnd` hook fires.

Populating `resolved_context` when dispatching (scrum-master → developer, developer → tester) is wired into both `agents/scrum-master.md`'s dispatch-to-developer step and `agents/developer.md`'s call-to-tester step (E49_S01_T03).



Located at `project/configs/workflow.json`. Scaffolded by `/init` and owned by the scrum master.

```json
{
  "statuses": ["Pending", "In Progress", "Passed", "Passed with remarks", "Failed", "Rejected", "Blocked", "Backlog", "Done"],
  "rapport_types": ["conflict", "implementation_blocker", "security_concern", "test_failure", "analysis"],
  "paths": {
    "board": "project/board",
    "epics": "project/board/epics",
    "stories": "project/board/stories",
    "tasks": "project/board/tasks",
    "instructions": "project/instructions",
    "rapports_problems": "project/rapports/problems",
    "rapports_analysis": "project/rapports/analysis",
    "queue": "project/queue",
    "logs": "project/logs",
    "data": "project/data",
    "configs": "project/configs",
    "documentation": "project/documentation",
    "documentation_plans": "project/documentation/plans",
    "documentation_summaries": "project/documentation/summaries",
    "strategy": "project/documentation/STRATEGY.md"
  },
  "agents": ["developer", "tester", "scrum-master"]
}
```
