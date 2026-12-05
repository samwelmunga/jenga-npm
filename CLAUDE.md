# Workflow Rules

> ⚠️ **CRITICAL — Source of Truth for All Features**
>
> All features — **skills, agents, hooks, scripts, and any other implementation** — **MUST be created and edited in the root directories** (`skills/`, `agents/`, `hooks/`, `scripts/`, etc.).
>
> The **`.agents/`** and **`.claude/`** directories are **generated build outputs**. They are populated automatically by the `j.distribute` skill and must **never** be used as the primary location for new or updated features. Any change made only inside `.agents/` or `.claude/` will be overwritten on the next distribution run.
>
> **Rule:** If you add or modify a skill, agent, hook, or script, the canonical file lives in the root directory. `.agents/` and `.claude/` are read-only artifacts.

---

## Workflow Lifecycle

> **Invocation convention (`E50_S01`, separator revised by `E50_S07`, bare-form policy reversed by the
> `E50` reopening of 2026-09-09):** `skills/j-<name>/` is the **sole canonical form** of a skill
> directory, and `name: j.<name>` (e.g. `j.init`, `j.commit`) is its canonical frontmatter identifier.
> Those are two separable identifiers, and only the directory changed: a skill is invoked as
> **`j.<name>`** — the form these docs have always taught, which survives untouched — or as the
> directory-resolved slash form **`/j-<name>`**.
>
> The old bare `/<name>` form is **hard-broken: no redirect, no alias, no deprecation shim, no
> warning.** Its directory is deleted, and since Claude Code resolves skills by literal directory
> name, the command simply stops resolving — no Jenga skill runs and nothing points the user at
> `/j-<name>`. The earlier policy, which guaranteed the bare form would keep resolving indefinitely on
> every routing surface, was reversed on 2026-09-09 and is retained in `project/documentation/skill-authoring.md` only
> as superseded history.
>
> **Four permanent exceptions** keep their bare directory names and are never renamed, deleted, or
> twinned: `skills/jenga/`, `skills/jenga-permission-level/` and `skills/jenga-config/` (main skills,
> deliberately excluded from twin generation; `E50_S06` for the first two, `E68_S04` for the third)
> and `skills/index/` (not a skill — no `SKILL.md`, not part of routing).
> Consequently `/jenga`, `/jenga-permission-level` and `/jenga-config` do keep working — they are the
> only surviving bare slash forms, and they survive because those directories were always the
> canonical ones, not because any alias was kept.
>
> Full contract in `project/documentation/skill-authoring.md`'s "The Canonical Naming Contract" section; the mechanical
> cutover (directory renames, frontmatter rewrites, reference updates) is owned by `E50_S11`–`E50_S18`.

1. **`j.init`** — Scaffold the project: git init, directories, `workflow.json`, `PROJECT_SUMMARY.md` stub.
2. **`j.jenga`** — Interactive-by-default board orchestrator: bare shows a picker + confirmation tree, `<ids>` scopes and confirms, `*` runs the original fully automated pipeline with no prompts.
3. **`j.todo`** (or Scrum Master directly) — Translate requirements into board items (epics → stories → tasks).
4. **`j.do`** — Pick a task from `project/todo.md`, invoke the Developer agent with full scrum board context and a sender object.
5. **Developer** — Reads task, creates a worktree, implements, commits, and calls the Tester.
6. **Tester** — Validates sender object, runs tests, writes status to the board, triggers rollup if all tasks pass.
7. **`SessionEnd` hook** — `on_session_end.sh` detects new rapports and writes triggers to the queue.
8. **Scrum Master** (next session) — Processes the queue: rapport review, status review, story/epic rollup.

---

## Agents

### Scrum Master (`agents/scrum-master.md`)

- **Owns** `project/PROJECT_SUMMARY.md` — sole writer.
- Processes `project/queue/scrum_triggers.jsonl` at every session start.
- Creates and amends epics, stories, and tasks using the scrum board schema.
- Handles story and epic rollup when all child items pass.
- Applies advisory file locks before writing any board file.

### Developer (`agents/developer.md`)

- Creates an isolated git worktree per task (`<E##_S##_T##-slug>`).
- Logs all incoming sender objects to `project/logs/events.json` before doing any work.
- Commits at meaningful milestones (not every line, not only at the end).
- Calls the Tester with a full sender object including commit SHAs.
- Never runs tests — that is the Tester's exclusive responsibility.
- After three failed conflict resolutions, writes a rapport, sets status to `Blocked`, and halts.
- Never commits `.env` files or credentials.

### Tester (`agents/tester.md`)

- **Sole agent** permitted to write the *judged* task and story statuses on the board. The five lifecycle statuses (`Merged`, `Publicized`, `Privatized`, `Deployed to Stage`, `Deployed to Prod`) are script-set and are the exception; the rule, including what to do about an unexpected script-set write, lives in `templates/SCRUM_BOARD_SCHEMA.md` (Status Values, "Status Writers").
- Validates all required sender fields before proceeding (rejects with `"error"` if any are missing).
- Manages the full testing lifecycle: unit, integration, e2e, SAST, vulnerability, performance, coverage.
- Test tool configuration lives in `project/configs/test-config.json` (user-approved).
- Before a task, story or epic closes, runs the configured scope test policy (`test_run_task` / `test_run_story` / `test_run_epic` in `project/configs/test-config.json`; defaults none, scoped, none) via `skills/j-test/scripts/scope-test-gate.sh`; see `project/documentation/test-runner.md`.
- SAST/vulnerability scans are opt-in and require explicit user approval, logged to `events.json`.
- Writes `Rejected` status only after notifying the user and receiving confirmation.
- After every status update, checks for story/epic rollup and writes a trigger to the queue if warranted.
- Maintains analytics baselines in `project/data/baselines.json` across sessions.

---

## Skills (Slash Commands)

Skills are stored in `skills/j-<name>/SKILL.md`. Invoke them with `j.<name>` in a Claude Code session,
or as the directory-resolved slash form `/j-<name>`. The bare `/<name>` form does not resolve (see the
Invocation Convention note under Workflow Lifecycle above).

> ✅ **Cutover landed.** The bare-name directories have been deleted and the `j.j-<name>` →
> `j.<name>` frontmatter rewrite has landed, both in the single `E50_S15_T04` commit. This block and
> the Invocation Convention note above now describe the actual current directory listing — only
> `skills/j-<name>/` directories (plus the four permanent exceptions) remain under `skills/`.
> Provenance: `E50_S15_T04` (deletion + rewrite), verified end-to-end by `E50_S15_T05` (full test
> suite, allow-list/mirror resync, doc cleanup).

> **`skills/j-<name>/` is the canonical skill directory (`E50_S05`, promoted from twin to sole
> canonical form by the `E50` reopening of 2026-09-09):** it is the hand-edited source of truth — the
> directory you create, edit, and commit — not a generated duplicate of a bare-name directory. Now that
> `E50_S15` has landed, no bare-name directory remains to generate it from or keep it in lockstep
> with. Its `j-` prefix
> exists for collision safety: a real directory under a distinct name, rather than a
> routing/frontmatter alias, for cases where a host tool ships its own same-named built-in command
> (e.g. GitHub Copilot's own `/init`, which motivated `j-init` in the first place) and would otherwise
> shadow a bare `/<name>` form. Note the directory name (`j-<name>`) and the frontmatter `name:`
> (`j.<name>`) are deliberately different — see the Skill Frontmatter table below.
>
> `skills/jenga/`, `skills/jenga-permission-level/`, `skills/jenga-config/`, and `skills/index/` are the
> four permanent exceptions that keep their bare directory names (see the Invocation Convention note above).
> `skills/init/` is **not** an exception — `skills/j-init/` is simply already at its canonical name.
>
> `scripts/generate-j-alias.sh`'s bare-name-source → `j-<name>`-twin generation relationship no longer
> applied once this contract landed, since both ends of it were invalidated by it — `E50_S14` retired
> the script outright (deleted, not hardened) rather than inverting it. `scripts/apply-j-prefix.sh` was
> kept, fixed to accept the settled `j-<name>` directory / `j.<name>` frontmatter pairing instead of
> requiring exact string equality. Full contract, including both decisions and their reasoning, in
> `project/documentation/skill-authoring.md`'s "The Canonical Naming Contract" section (see its "Generation" subsection).

| Command | Description |
|---|---|
| `j.init` | Scaffold project directories, `workflow.json`, `PROJECT_SUMMARY.md`, initial commit. |
| `j.jenga` | Interactive-by-default board orchestrator with a fully automated escape hatch: bare `j.jenga` renders a picker + confirmation tree, `j.jenga <ids>` resolves an explicit scope + confirms, `j.jenga *` reproduces the original zero-prompt, fully automated run. |
| `j.playbook <id>` | Invoke a specific `/jenga` playbook directly by ID — skips natural-language matching entirely and goes straight to chain confirmation and execution, reusing `/jenga`'s own playbook confirmation/runner scripts. |
| `j.playbook-new` | Guided wizard that walks you through authoring a new project-local playbook (`project/.playbooks/<id>.json`) — id, name, description, keywords, examples, and an ordered list of skills, each validated against the real playbook and skill catalogs, self-validated via `load-playbooks.sh lookup` before success is ever reported. |
| `j.workflow` | Run and manage declarative multi-step workflows defined in `project/.workflows/<id>.json`. Sub-commands: `run`, `status`, `resume`, `pause`, `cancel`, `list`; bare `j.workflow` lists the available workflows as a numbered picker. Run state is durable and persists across sessions, so a paused or interrupted run can be resumed later. See [project/documentation/workflows.md](project/documentation/workflows.md). |
| `j.workflow-recorder` | Record a working session as it happens into a continuously-appended `_RECORDING.md` document, so a process performed once by hand becomes a document and, later, a replayable workflow definition. Sub-commands: `start`, `status`, `stop`; bare `j.workflow-recorder` starts a recording or reports the one already running. |
| `j.workflow-capture` | Build a workflow from a process that is already finished (the current session, another session, or external instructions) into the same `_RECORDING.md` document `j.workflow-recorder` produces, with its `source` recorded. Bare, it asks for the source as a numbered list (current session, another session, external instructions, start a live recording instead, other); option 4 hands off to `j.workflow-recorder`. A source whose implementing story has not landed is reported as not yet available, naming that story. Never makes a captured recording the session's active recording. Sub-commands `export <id>` (one verified package: definition, wrapper scripts, templates, sha256 manifest) and `import <package>` (verifies every hash, shows every file verbatim, writes nothing without confirmation, rename/replace/cancel on an id collision with a builtin always winning, success only after `validate-workflow.sh` and `resolve-compute-command.sh` pass, rolled back otherwise) move a workflow between projects. Source catalog: `skills/j-workflow-capture/scripts/capture-sources.sh`. |
| `j.jbp` | Scaffold the project using the [JengaBasePlate](https://github.com/samwelmunga/JengaBasePlate.git) boilerplate. |
| `j.brainstorm` | Focused planning session with the Scrum Master to define and refine features before committing to the board. |
| `j.btw` | Capture a mid-flow mission, classify into epic/story structure, implement now or defer. |
| `j.todo` | Add missions to `project/todo.md` linked to epics and stories. Loops until done, then optionally runs `j.do`. |
| `j.redo` | Rework a previous implementation by commit SHA or Epic/Story number. Includes scope assessment, plan, and doc updates. |
| `j.publish` | Configure, validate, and orchestrate scaffolded release workflows (`setup`, `deploy`, `stage`, `history`, `release-notes`) across `mobile-ios`, `npm`, `npm-ci`, and `droplet` targets. `stage` (`npm`/`npm-ci` only) rehearses and smoke-tests a release before it goes live. |
| `j.uncharted` | Entry point for code with no board provenance — four modes: `segment` (a file or directory), `import` (an external source), `onboard` (a whole pre-existing codebase), `refresh` (incremental re-scan of an already-onboarded codebase since its last baseline, skipping unchanged subsystems). |
| `j.do` | Execute tasks from the scrum board. Resolves each entry to full board context and drives the Developer agent. |
| `j.test` | Discover the project's test suites, list them numbered, run the ones you pick (blank means all) in order, and print a pass/fail summary; exit code 0 when all passed, 1 otherwise. Answering `probe` only checks whether the machine is slow; when it is, `j.test` offers continue anyway, cancel, return to selection, change what counts as slow, or other. Never writes board status. See [project/documentation/test-runner.md](project/documentation/test-runner.md). |
| `j.smoke-test` | Structural smoke test of every skill in the catalog: frontmatter parses, `name` matches the directory, `metadata.prefered_agent` resolves, referenced scripts and assets exist and scripts pass `bash -n`. Classifies findings as critical or minor, prints a pass/fail summary, and exits 1 when any critical finding exists. Structural only (it does not replace `tests/*.bats`) and read-only. |
| `j.dashboard` | Launch the local project dashboard (API + UI) by delegating to `project/app`'s existing `dashboard:start`/`dashboard:open` npm scripts — `--port <n>` is forwarded unchanged. `--snapshot [--out <path>]` captures a point-in-time data snapshot and bundles the UI into a single self-contained HTML file (e.g. `jenga.html`), viewable via `file://` with no running server. `--data-url` is an additive delivery mode for `--snapshot`: it base64-encodes that self-contained file into a `data:text/html;base64,...` URI the user can open directly, for sessions with no shared filesystem (e.g. a remote/cloud session that cannot hand over a local path). |
| `j.dashboard-share` | Snapshot the project dashboard and upload it to a configured cloud storage remote in one step, by sequencing `j.dashboard`'s snapshot script and a templated-path `rclone copyto` upload script — upload only, never creates a share link. |
| `j.cloud-connect` | Guided cloud storage setup wizard — installs `rclone` if missing, presents a backend menu sourced live from rclone's own provider list, runs that backend's own config/auth flow (surfacing any auth URL directly), and independently verifies the resulting remote works. |
| `j.connect` | Guided service setup — lists the service descriptors on disk, detects your platform, then installs the service's CLI (opt-in), authenticates, registers its MCP server where one exists, and independently verifies the result, skipping whatever is already done and never handling a secret value. |
| `j.tools` | Guided wizard for the preferred-tools registry — choose the user or project layer, then add, edit, remove or suppress an entry (name, category, `required`/`recommended`, rationale, alternatives, version constraint, install hint linked to a real `j-connect` descriptor) with every input validated as it is given, or show the effective merged list. Writes go through `skills/j-tools/scripts/tools-entry.sh`, which validates before an atomic replace, preserves hand-edited entries, and never reports success on a failed validation. |
| `j.conventions` | Guided wizard that records the project's conventions in `project/configs/conventions.json` (project layer only) across 9 categories: commit format, branching, naming, code comments, formatting and linting, testing, file layout, language and tooling, documentation placement. For each category it shows the standard the project already follows (detected, with evidence and confidence), 2-3 general-standard presets, skip and custom, validates every input as it is given, shows a review summary, then writes atomically and regenerates the managed advisory/`confirm` (never `block`) `conv-` pre-flight checklist items, self-validating both files before reporting success. EST naming stays mandatory for board commits; a recorded commit format applies to non-board commits only. Writes go through `skills/j-conventions/scripts/conventions-entry.sh`. |
| `j.checklist` | Guided front end for the pre-flight checklist registry: bare `j.checklist` prints the registry (every situation grouped, or one) and offers print, add, edit, remove, copy and move as a numbered list with free text last; items are picked by the number the printer shows, every input is validated as it is given, and `remove`, `move` and any write to `templates/checklists.json` confirm first, showing the exact item. It says before writing when an action creates the project's first registry (a project instance replaces the shipped default whole, so it is seeded with every shipped item) and when an item is set to `block` (the hook refuses that phase's irreversible operation at every permission level, including 5). Managed `conv-` items are refused (change them with `j.conventions`). Writes go through `skills/j-checklist/scripts/checklist-entry.sh`; printing is `checklist-print.sh`. See `project/documentation/preflight-checklists.md`. |
| `j.check-in` | Report whether the agents this session dispatched are actually alive right now — which are running, which have gone silent past the stall threshold, and which finished but left live processes behind — then hand anything actionable to the skill or agent that owns it. Answers the axis `j.status` (declared board state) and `j.reconcile` (board-versus-git) do not: is the item the board calls `In Progress` alive at the OS and harness level? Read-only apart from one appended `checkin` event and a twice-confirmed `TaskStop`; collection runs in the host session and is never delegated, because a delegated subagent cannot see its siblings. |
| `j.tidy` | Report, and then reclaim, stale worktrees and branches. Enumerates every registered worktree and every local branch from git and the filesystem (not from the board, which is how it sees the `agent-<hash>` population `j.reconcile`'s task-ID matching cannot reach), tags each `board-task`/`bundle`/`agent`/`other`, and classifies it `reclaimable` only when all four safety conditions hold: carries no content not already in its target ref (**content-based, not an ancestry check** — a squash-merged entry still qualifies), clean tree (untracked counts as dirty), and `scripts/check-worktree-liveness.sh` clear. Bare invocation is report-only; reclaiming removes the provably-safe entries and offers every other one for an explicit decision; `--auto-safe` is the one unattended mode (used by the `E107` `cleanup-session` job), removing only `reclaimable` entries and never using `--confirm`; always through `scripts/worktree-remove-guard.sh` and `git branch -d` (never `-D`). Thresholds come from `project/configs/tidy-config.json` at run time. Also run as a step by `j.reconcile`, after its orphaned-branch merge. |
| `j.reap` | End the processes a finished task left behind (forgotten wait loops, watchers, dev servers, hung test runs still rooted in its worktree). Bare `j.reap <task_id>` is report-only: it prints `would reap` and `retained` with reasons and signals nothing; `--reap` is the explicit mode (SIGTERM, then SIGKILL for survivors, every outcome read back, one `process_reap` event per run). Reaps only what is provably the task's: `Failed`/`Blocked`/`Rejected` and non-terminal tasks are retained by default (`--include-failed` is an explicit opt-in), and a blind run (liveness undeterminable) kills nothing and is never reported clean. Harness background tasks (`run_in_background` Bash, `Monitor`) are invisible to scripts: the host session names them with the board id, passes them via `--harness-tasks` and ends them with `TaskStop`. `j.reap --scratchpad` is the second mode: it takes no task id and reports (and, with `--reap`, ends) forgotten `until ...; do sleep N; done` loops started from a session scratchpad, only when they are orphaned and aged (no live `claude` ancestor, older than `--min-age`, default 600 s), never another live session's, a younger, or the invoker's own; it is the only mode a scheduled job may call (report-only), and the task-worktree path stays manual; a bare `j.reap` with no task id asks which of the two to run. `j.check-in` reports the residue, `j.reap` ends it, `j.tidy` then reclaims the worktree; unrelated to `j.tidy`'s internal `scripts/reap.sh`. |
| `j.status` | Overview of epics, stories, and tasks with statuses, open rapports, and queue depth. |
| `j.jenga-permission-level` | Report or switch the current session's 5-tier permission level (Locked/Guarded/Standard/Elevated/Unrestricted) without hand-editing settings.json. |
| `j.checkout` | Set, show or clear this session's perceived branch: `j.checkout <branch>` makes task worktrees start from that branch (asking before creating it if it does not exist), bare `j.checkout` shows the perceived and the real branch together, `j.checkout --clear` drops it. The real checkout does not move, and board status writes and board commits stay on the real branch. |
| `j.commit` | Commit completed work using the EST naming convention (`epic(...)`, `story(...)`). Has a test gate before the commit: scoped, full or skip, with a remembered default (`--tests` overrides it) and a documented failure choice (fix first, commit anyway, abort); skipped, never self-certified, for non-interactive callers. See `project/documentation/test-runner.md`. |
| `j.close-task` | Close one already-implemented task: the Tester verifies it and writes its status, then the Scrum Master drains the trigger queue so the story and epic roll up when everything beneath is complete. Reports whether the task, story and epic actually closed, or whether the rollup is only queued. Read-only helper `skills/j-close-task/scripts/close-task-context.sh`. |
| `j.verify` | Verify one already-built task by dispatching the Tester against evidence you supply — commit SHAs or repo-relative paths — and stop at the verdict. For work registered on the board *after* it was built, which therefore has no EST-tagged commits for `j.close-task` to derive SHAs from. A story or epic id expands to the tasks beneath it as a numbered picker; the task is the unit of work. Writes no status and no trigger, never dispatches the Scrum Master, and names `j.close-task` for rollup rather than rolling up. Read-only helper `skills/j-verify/scripts/verify-context.sh`. |
| `j.lgtm` | Approve current work, commit, and continue. Chains `j.commit` + `j.continue`; forwards `--tests` to `j.commit`'s test gate and stops, without continuing, when the gate halts or nothing was committed. |
| `j.dev-done` | Commit current work and sync the `.claude/`/`.agents/` mirrors. Chains `j.commit` + `j.self-sync`; forwards `--tests` to `j.commit`'s test gate and skips the sync when the gate halts (the follow-up `chore(self-sync)` commit is not gated). |
| `j.continue` | Pick up the next incomplete item across `PROJECT_SUMMARY.md`, epics, and stories. |
| `j.proceed` | Resume execution from where it left off. |
| `j.break` | Stop an orchestration at the next safe task boundary: the current task finishes and records its status, then execution halts before the next one starts — nothing is aborted mid-flight. Soft by default (one-shot); `hard` persists until `j.break clear`; append `status` for a progress rapport on the current scope of execution. |
| `j.error` | Guided troubleshooting — gathers context about an error and investigates a fix. |
| `j.gitignore` | Retroactively repair an already-scaffolded project's Jenga gitignore state — strips the stray heredoc `EOF` line left by pre-fix `/init` scaffolds, adds (or removes) the Jenga-owned path entries via a managed block, and untracks those paths from git and from `origin` while leaving every file on disk. `/init` cannot do this: it hard-stops on `already-scaffolded`, and its template fix is forward-only. |
| `j.help` | List all available skills with descriptions. |

---

## `jenga config` — terminal command, not a skill

`jenga config` (`lib/commands/config.js`, behind the `jenga` bin) lists and edits the settings in `project/configs/*.json`
(interactively, or with `jenga config get|set <file-id>.<key>`). It is deterministic and agentless: no model call, **zero
token cost**, so it never appears in the skills table above and is not invoked as `j.config`. A successful `set` also
increments the file's version counter (`threshold_version`, `config_version`). Usage, exit codes and the editable versus
read-only split are in `project/configs/README.md`.

## `jenga jobs` — terminal command, not a skill

`jenga jobs` (`lib/commands/jobs.js`, behind the `jenga` bin) is the guided setup of the recurring job (epic `E107`): it
shows the registry entries, `tick_minutes` and the trigger state, offers to add the `cleanup-session` entry and offers
to install the launchd/cron trigger (also `jenga jobs status` and `jenga jobs --dry-run`). Like `jenga config` it is
deterministic and agentless: no model call, **zero token cost**, so it never appears in the skills table above and is
never invoked as `j.jobs`. It is a thin orchestrator over `jobs-entry.sh`, `jobs-install.sh` and
`validate-jobs.sh`, and it never answers the installer's own typed confirmation. `jenga doctor` does not host it;
it only prints a read-only, warning-only hint that points at `jenga jobs`. Modes, exit codes and the no-terminal
behaviour are in `project/documentation/recurring-jobs.md` (section "Guided setup").

---

## Skill Frontmatter

Each `SKILL.md` starts with a YAML frontmatter block. Supported fields:

```yaml
---
name: j.<skill-name>
description: <one-sentence description>
metadata:
  prefered_agent: <agent_name>   # optional
keywords:                        # optional
  - "<short phrase>"
examples:                        # optional
  - "<natural-language prompt>"
---
```

| Field | Required | Purpose |
|---|---|---|
| `name` | ✅ | Canonical skill identifier — `j.` + the skill's bare name (e.g. `j.commit`). **Not** a mechanical derivation of the directory name: the canonical directory is `skills/j-<name>/`, so `skills/j-commit/SKILL.md` carries `name: j.commit`, never `j.j-commit` (see `project/documentation/skill-authoring.md`'s "The Canonical Naming Contract"). |
| `description` | ✅ | Shown in `j.help` listings and the skill registry. |
| `metadata.prefered_agent` | ❌ | Sub-agent to delegate to (`scrum-master`, `developer`, `tester`). |
| `keywords` | ❌ | Short phrases (1–3 words) for Jenga Router keyword matching. |
| `examples` | ❌ | Natural-language prompts for Jenga Router semantic matching. |

See `project/documentation/skill-authoring.md` for the full authoring guide.

### `prefered_agent`

When a `SKILL.md` file contains a `prefered_agent` property in its YAML frontmatter, it indicates which sub-agent should be used to **execute** the skill. When invoking the skill, delegate execution to that agent by loading its definition from `agents/<agent_name>.md` and passing it the skill's instructions along with all relevant context.

Valid values match the agent definitions in the `agents/` directory: `scrum-master`, `developer`, `tester`.

Skills without this property are executed directly without delegating to a sub-agent.

---

## Skill Implementation Principle — Scripts Over Inline Logic

When implementing or authoring a skill, **offload deterministic, repeatable steps to shell scripts or other static tooling** (e.g., bash scripts in `skills/j-<name>/scripts/`, shared scripts in `scripts/`) rather than encoding them as agent instructions inside `SKILL.md`.

**Why:**
- Scripts execute consistently regardless of model, context length, or session state
- Moving logic out of `SKILL.md` reduces token consumption on every invocation
- Scripts are version-controlled, testable, and reusable across skills

**Apply this principle when a step:**
- Runs a fixed sequence of shell commands (git operations, file manipulation, validation)
- Produces structured output that the agent then reads and acts on
- Would be identical across every invocation (no dynamic reasoning required)

**Keep in `SKILL.md` what requires agent judgment:** interpreting output, making decisions based on context, presenting results to the user, and handling edge cases that cannot be enumerated in advance.

---

## Documentation Placement — `docs/` versus `project/documentation/` versus `site/`

> Rule (`E34_S06`, revised by `E70_S02`): **`docs/` belongs to the project; Jenga scaffolds it but never
> puts Jenga content in it; Jenga's internal documents live in `project/documentation/`, the published
> site source lives in `site/`.**
> Maintainer-internal documentation — design notes, mirror and distribution rules, protocol and parity
> docs, decision records, execution plans and summaries — lives under **`project/documentation/`**, the
> `documentation` path in [`project/configs/workflow.json`](project/configs/workflow.json).
>
> One-line test: *would someone who only installed the package want to read this?* If not, it is internal.
>
> Skills and agents that create documentation resolve the destination from `workflow.json`'s
> `paths.documentation`; they never default to `docs/`. The strategy brief is not an exception: it is an
> ordinary `project/documentation/STRATEGY.md` file (resolved via `paths.strategy`). The site's decision
> record is `project/documentation/site-decisions.md`.

---

## Interaction Pattern

When presenting options to the user, ALWAYS use this format instead of open-ended questions if possible:

    What would you like to do?
    1. Option A
    2. Option B  
    3. Option C
    4. Other (describe below)

Avoid ask open-ended questions where a list of options would serve better.
Free-text input must always appear as the final numbered option.

---

## MCP Tools

### `mcp/help`

Discovers available skills by scanning `.agents/skills/`. `help(path?)` returns skill folder names.

```bash
cd mcp/help && npm install
node index.js
```

### `mcp/execute-ticket`

Planned: creates a sub-agent, initialises a git worktree, and names the session after the task ID. See `mcp/execute-ticket/index.js`.

---

## Hooks

Hooks are configured in `settings.json` and fire automatically during a Claude Code session.

| Hook | Trigger | Action |
|---|---|---|
| `WorktreeCreate` | Developer creates a worktree | Runs `git worktree add` and echoes the worktree path. |
| `WorktreeRemove` | Developer removes a worktree | Runs `git worktree remove --force` on the given path. |
| `SessionEnd` | Any session ends | Runs `hooks/on_session_end.sh` asynchronously. |
| `PreToolUse` | Every `Bash`, `Task` or `Agent` tool call | Runs `hooks/on_preflight_check.sh` — the pre-flight checklist backstop. Reads the situation marker; with no active lifecycle phase it is a silent no-op, and with one it refuses the phase's gated operation when a `block`-enforcement checklist item is unsatisfied. |

### `hooks/on_session_end.sh`

Runs at the end of every Developer or Tester session: logs a session-end event to `events.json`, compares `rapports/problems/` against `.rapport_manifest.json` (skipping `*.IGNORE.md` files) and writes a `rapport_review` trigger if new rapports are found, then always appends a `status_review` trigger for the next Scrum Master session.

### `hooks/on_preflight_check.sh`

The enforcing layer of the pre-flight checklist feature (`E67_S04`). Fires on `PreToolUse` for `Bash`, `Task` and `Agent` calls, reads the situation marker (`scripts/checklist-marker.sh`) to learn which lifecycle phase is active, runs `scripts/checklist.sh check <phase>` with the run id from the marker frame, and **refuses the tool call** when a `block`-enforcement item is unsatisfied. It exists so that enforcement does not ultimately depend on an agent choosing to call the checker.

- **No marker, no effect.** With no lifecycle phase active it exits 0 with no output and no subprocess — measured at 11.0 ms/call against a 9.9 ms bare-`bash` floor.
- **It gates each phase's own irreversible operation, not every tool call** (`pre-commit` → `git commit`, `pre-task` → subagent dispatch and `git worktree add`, `pre-release`/`pre-publish` → `npm publish` / `gh release` / `git push` / `git tag`, `pre-mirror` → `git push` / `mirror.sh`, `pre-reconcile` → `git merge` / `git worktree remove`). Gating everything would wedge the session, because satisfying a failed item is itself a tool call.
- **It matches command text, not intent.** Measured in `project/documentation/preflight-guard-bypass-routes.md` (`E89_S06_T14`): plain `git commit`, `git commit-tree`, `git hash-object -t commit`, and git-level flags (`--no-verify`, `core.hooksPath`, which never reach a harness hook) are all refused, but a nested script or interpreter that runs git internally, a git alias, runtime-built command strings, commit-creating commands outside the gate set (`cherry-pick`, `revert`, `fast-import`), and deleting the marker or editing the registry are not. It is a backstop against forgetting, not a control against a subagent set on bypassing it; bypassing needs the user's explicit authorization. Residual risk is the user's to accept or reject.
- **It holds at every permission level, including 5 (Unrestricted).** Its decision never consults permission state, and there is no environment variable that disables it.
- **It is registered once, in the root `settings.json`, and reaches a client through the settings merge.** `scripts/jenga-permission-level-switch.sh` owns only the level policy keys (`defaultMode`, `permissions.deny`, `permissions.ask`, `autoMode`) and merges them key by key into `.claude/settings.json` and `.agents/settings.json`; it never writes `hooks`, `permissions.allow` or `env`, so a `/jenga-permission-level` switch cannot drop the `PreToolUse` entry (before `E100_S04` the switch overwrote those files whole from five complete templates, which is why the block had to be byte-identical in six files, the same bug `E15_S04_T01` fixed for the `WorktreeCreate` commit guard). The five `templates/permission-levels/level-*.json` files carry no hooks. To change the registration, edit the `PreToolUse` block in the root `settings.json` (and the settings fragment the `E100_S03` merge reads, if it carries one); the merge delivers it to `.claude/` and `.agents/`. `tests/permission-level-template-commit-guard.bats` (`E100_S04_T03`) guards this: the root registers the entry, no template carries `hooks`, and after a switch to each level 1 to 5 both settings files still hold the `PreToolUse` and `WorktreeCreate` entries. A `PreToolUse` registration that is lost at any level is a bug.

Full contract: the script's own header comment, and section 9 of `project/documentation/preflight-checklists.md`.

---

## Subject Divergence Detection

### What Counts as Divergence
A subject has diverged when the user introduces any of the following mid-session:
- A **new feature request** unrelated to the task or story currently in focus
- An **unrelated suggestion** (tooling change, refactor, workflow idea) that would require separate planning
- A **scope-expanding idea** that goes beyond the current story's Acceptance Criteria or Definition of Done

Clarifying questions, follow-up details, or edge cases that directly serve the current topic are **not** divergence.

### Detection & Prompt
When divergence is detected, immediately pause the current line of work and present the following structured choice:

    It looks like we're moving into a new topic. How would you like to handle it?
    1. Capture the **new topic** as a `j.todo` (I'll return to what we were doing)
    2. Capture the **current topic** as a `j.todo` (I'll continue with the new topic)
    3. Capture **both** as `j.todo` items (you choose which to continue first)
    4. Ignore it — tell me which topic to continue with

### Option A — Capture the Diverging Topic
1. Summarise the diverging topic using context gathered so far and create a `j.todo` with that summary as the description.
2. Offer `j.brainstorm` to fill in any missing Prerequisites before finalising the `j.todo`.
3. Once the `j.todo` is saved, return to the primary topic exactly where it was paused.

### Option B — Capture the Primary Topic
1. Summarise the primary topic using context gathered so far and create a `j.todo` with that summary as the description.
2. Offer `j.brainstorm` to fill in any missing Prerequisites before finalising the `j.todo`.
3. Once the `j.todo` is saved, continue with the diverging topic.

### Option C — Capture Both
1. Create a `j.todo` for the diverging topic (with context summary and a `j.brainstorm` offer for Prerequisites).
2. Create a `j.todo` for the primary topic (with context summary and a `j.brainstorm` offer for Prerequisites).
3. Ask the user which topic to continue first.

### Context Surfacing
In every `j.todo` description created through this flow, include:
- A one-sentence summary of the topic
- Key details, constraints, or decisions already discussed
- Any open questions or unknowns raised so far

This ensures no context is lost regardless of which option the user chooses.

### Edge Cases
- **User declines both options (selects "Ignore it")**: Acknowledge the choice without creating any `j.todo` items, then ask the user to explicitly state which topic to continue. Follow their direction.
- **User wants to pursue both in parallel**: Treat this as Option C — capture both as `j.todo` items with full context summaries, then ask the user which to continue first.
