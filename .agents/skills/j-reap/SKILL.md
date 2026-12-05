---
name: j.reap
description: End the processes a finished task left behind — forgotten wait loops, watchers, dev servers and hung test runs still rooted in its worktree. Report-only by default (what would be reaped, what is retained and why); reaping is the explicit --reap mode, SIGTERM then SIGKILL, with every outcome read back. Harness background tasks (run_in_background Bash, Monitor) are ended by the host session with TaskStop. Complements j.check-in, which reports the residue, and j.tidy, which then reclaims the worktree.
output_types: text
keywords:
  - reap processes
  - leftover processes
  - forgotten wait loop
  - stray background process
  - kill task residue
  - clean up after task
  - j-reap
  - scratchpad wait loop
examples:
  - "j-reap E44_S12_T01"
  - "j-reap E44_S12_T01 --reap"
  - "the finished task left a polling loop running, end it"
  - "check-in says the worktree still has live processes, clean them up"
  - "what would j-reap kill for this task?"
  - "j-reap --scratchpad"
---

# Reap — End the Processes a Finished Task Left Behind

`skills/j-reap/` is the **canonical, hand-edited** directory for this skill; the frontmatter name is `j.reap`, never
`j.j-reap` (CLAUDE.md, "The Canonical Naming Contract").

Every deterministic step — finding the task's worktree, enumerating its processes, classifying each one, sending
signals, reading the outcome back, writing the event — is a script under `skills/j-reap/scripts/`, and those scripts'
header comments are the contracts (`reap.sh` for flags, JSON shape and exit codes; `classify.sh` for the reason codes).
This file holds only what needs judgment: running `reap.sh`, interpreting its output, asking for the confirmation, and
handling the half a script cannot see. Do not restate or re-implement the scripts' logic here.

**Not `j.tidy`'s `reap.sh`.** `skills/j-tidy/scripts/reap.sh` reclaims stale worktrees and branches. It shares a file name
with this skill's script and nothing else. `j.reap` ends processes; it never removes a worktree or a branch.

## Boundaries

- **Bare invocation signals nothing and writes nothing.** Reaping is the separate, explicit `--reap` mode.
- **One task, one worktree.** In the task mode the only argument is a board task id; there is no story-level or glob
  mode. The scratchpad mode (below) is the one other mode and takes no task id.
- **It never writes board status.** A reap is a statement about processes, not about the task.
- **A process is ended only when it is provably the finished task's.** Anything the classifier cannot prove is
  `retained`, with the reason. Wrongly retained costs a stray loop; wrongly killed can end the user's own dev server,
  another session's agent or a sibling task. Never loosen that, and never kill a process by hand that the report
  retained.
- **The host session runs it.** `TaskStop` and the harness task list exist only in the host session (see the split
  below), and a delegated subagent cannot see its siblings (the same rule `j.check-in` states). This skill declares no
  preferred agent for that reason.

## The split: script-side and host-side

| Half | What it covers | Who ends it |
|---|---|---|
| **Script-side** | OS processes whose cwd or an open file is inside the task's worktree (found through `scripts/check-worktree-liveness.sh`, not a scanner of this skill's own) | `reap.sh --reap` |
| **Host-side** | Harness background work: `run_in_background` Bash calls and `Monitor` waits | the host session, with `TaskStop` |

A bash script cannot call a harness tool, so harness background tasks are invisible to `reap.sh` and cannot be signalled
from it (`E44_S05`'s finding). The host session therefore does three things:

1. **Names them by board id.** Every background Bash or `Monitor` call the host starts for a task puts the board id as a
   prefix of its `description`, for example `E44_S12_T01: waiting for bats` (the convention decided in `E44_S12_T01`,
   following `E44_S05_T03`'s naming by board id). A background task whose description does not start with the id cannot
   be attributed and is never ended by this skill.
2. **Passes them in.** It transcribes its own background-task list into a JSON file of `{id, description}` objects and
   passes it with `--harness-tasks <file>`, so one report shows both halves. Entries whose description starts with the
   task id come back as `host_side`; `reap.sh` only echoes them and never signals them.
3. **Ends them itself.** It calls `TaskStop` on each `host_side` entry. `TaskStop` is **host-session only**: never
   delegate it, and in interactive use call it only after the user confirms.

## Failed and Blocked tasks are kept by default

Only the settled-good terminal statuses allow `reapable` (`Passed`, `Passed with remarks`, `Merged`, `Publicized`,
`Privatized`, `Deployed to Stage`, `Deployed to Prod`). `Failed` and `Blocked` tasks are **retained**
(`status-kept-for-debugging`) because their processes may be the debugging evidence; `Rejected` and every non-terminal
status (`Pending`, `In Progress`, unknown) are retained too. `--include-failed` opts in `Failed` and `Blocked` only. It is
an explicit choice by the user for that task, **never implied by `--reap`** and never added on your own.

## Instructions

Resolve the scripts directory once. Shell variables do not survive between separate commands, so define it again in each
later command:

```bash
REAP_DIR="$([ -d skills/j-reap/scripts ] && echo skills/j-reap/scripts || echo node_modules/@jenga-ai/agent/skills/j-reap/scripts)"
```

### 1. Report first (the default, and the whole of a bare invocation)

If the host has harness background tasks for this board id, write them to a file first (a JSON list of
`{"id": "...", "description": "..."}`), then run:

```bash
bash "$REAP_DIR/reap.sh" <task_id> [--harness-tasks <file>] [--include-failed]
```

Add `--json` when you need to read fields rather than print the human report. Present `would reap` and `retained` (each
retained entry carries its reason code) and the `host_side` block, then say in one or two sentences what that means:
what is about to be ended, what is deliberately left and why, and whether anything retained needs a person. Do not
re-derive a verdict; the reasons come from the classifier.

**Cost.** `classify.sh` runs `lsof +D` over the task's worktree, which took about 35 s of wall time on this repo's
checkout, and a `--reap` run classifies twice. Where the wait matters, run the command in the background and read its
output when it finishes. A slow run is not a failed one: do not retry it, and do not start a second copy beside it.

### 2. Reap — only when the user asks for it

Interactive use: after the report, if anything is `would reap` or `host_side`, offer the next step as a numbered choice,
never silently:

```
<N> process(es) would be ended for <task_id>; <M> retained.
What would you like to do?
1. Reap them now (SIGTERM, then SIGKILL for survivors)
2. Leave them alone — report only
3. Other (describe below)
```

Only on answer 1 run:

```bash
bash "$REAP_DIR/reap.sh" <task_id> --reap [--grace <seconds>] [--harness-tasks <file>] [--include-failed]
```

`--reap` classifies again immediately before the first signal and signals only a pid that is reapable in both runs. It
sends SIGTERM, waits for the grace period (default 5 s), sends SIGKILL only to survivors, then reads every pid back, and
appends one `process_reap` event to `project/logs/events.json` for the run. When a calling path has already settled the
choice, the numbered prompt is skipped; the report is still printed.

### 3. Interpret the result

| Exit | Meaning | What to say |
|---|---|---|
| `0` | Report-only finished, or every target is `terminated` or `already_gone` | Report each pid's outcome as read back |
| `1` | A process **survived** SIGTERM and SIGKILL | Name the pid(s); this is not clean. Do not retry with other signals by hand |
| `2` | Usage error (bad flag or task id, unknown task, malformed `--harness-tasks`) | Show the message and fix the invocation |
| `3` | Tooling error (`jq` or `ps` missing, classifier failing, event not appended) | Show the message; say what could not be done |
| `4` | **Blind**: liveness could not be determined | See below |

**The blind case (exit `4`).** Nothing was killed and liveness could not be determined (no `lsof` and no `/proc`, so
`check-worktree-liveness.sh` could not answer). State exactly that. A blind run is **never** "clean" and never
"nothing to reap": the task may still have live processes, and nobody knows. In `--reap` mode the event is still
written, with `blind: true`.

**Own-session.** `reap.sh` itself retains any pid that is this process, an ancestor of it, or in its own process group or
session (reason `own-session`), so an invoker's own shell and pipeline partners are never signalled. On macOS `ps`
reports session id `0` for every process, so only the process-group rule applies there. **On Linux this has not been
verified**: if every tool call of a harness shares one session id, the session rule could retain everything and a reap
would end nothing. Say so as a known caveat when it matters; do not claim it works there.

### 4. The host-side half

For every `host_side` entry (a background task whose description starts with the board id), the host session calls
`TaskStop` on its `id` — after the user confirms, in interactive use. Report each one ended. A background task the host
cannot name by board id is not touched; say so rather than guessing.

### 5. Verify before saying the task is clean

After `--reap`, run `j.check-in`'s collector (`skills/j-check-in/scripts/collect-liveness.sh`) or
`scripts/check-worktree-liveness.sh <worktree>` and confirm the `F2` finding ("completed, but processes are still
rooted in its worktree") is gone. If it is still reported, the task is not clean; say which pids remain. Do not infer
cleanliness from the reap's own exit code.

## Scratchpad mode (`--scratchpad`)

The task path only sees processes rooted in a task worktree. A forgotten wait loop started from a session's scratchpad
(`until ...; do sleep N; done`, run from `<root>/<project-slug>/<session-id>/scratchpad`) is outside every worktree, so
`reap.sh --scratchpad` takes its candidates from `scripts/scratchpad-loops.sh` instead and runs the same termination
ladder. The root is not one hard-coded path: every existing one of `/private/tmp/claude-<uid>`, `/tmp/claude-<uid>` and
`${TMPDIR%/}/claude-<uid>` is scanned (a directory reached through two spellings is scanned once, and a loop named by
either spelling is found); `--scratchpad-root <dir>` replaces that list. Flags, exit codes, the event shape and the `--min-age`, `--own-scratchpad`, `--scratchpad-root` and
`--project-dir` pass-throughs are in the headers of `reap.sh` and `scratchpad-loops.sh`; do not restate them here.

- **Report-only until `--reap`**, exactly like the task mode: bare `reap.sh --scratchpad` signals nothing and writes no
  event. It is the **only** mode a scheduled job may call, and a scheduled job calls it for the report; ending
  anything is the explicit `--reap` run.
- **What qualifies.** Apart from the proven-stalled loop below, a loop is `reapable` only when it is **orphaned and aged, session-owned**: its own command line
  carries a scratchpad path and the wait-loop shape, no live `claude` process is in its ancestry (or it sits under
  the invoker's own `--own-scratchpad`), it is not the invoker's own process or an ancestor of it, and it is older
  than the minimum age (default 600 s, chosen so a freshly started legitimate wait is never touched). The scripts
  never say that a session is gone, because `ps` cannot establish that. The claim is only "no live `claude` ancestor,
  and old enough", so report it in those words and never as a verdict about the session.
- **A proven-stalled loop in a live session is also ended (`self-matching-wait`, `E44_S14`, generalised by `E44_S15`).**
  This reverses the `E44_S13` rule that a live session's loops are never reaped, for proven-stalled loops only. A loop
  qualifies when its whole `until` (or single-clause `while`) condition parses, is true once the loop's own process tree and
  the other scratchpad wait loops that carry the same `pgrep` pattern are set aside (loops waiting on one pattern keep each
  other alive), and has at least one `! pgrep -f` pattern that is held (its own command line carries it and a holder exists).
  A real matching process, a failing file test or an unparseable condition leaves it retained (`live-owner`,
  `condition-unparsed`). Only the live-owner rule is bypassed: the scratchpad path, the wait-loop shape, the invoker's own
  process and the minimum age still apply. Report-only lists such a loop as `would reap` with `basis: self-matching-wait`,
  the awaited pattern and the evidence. For **each** one `--reap` ends, the report carries one line that starts with
  `STALLED-LOOP-REAPED` (pid, session, pattern, evidence, then "ended because the condition was already true except for
  matching itself") and one `scratchpad_loop_stalled_reaped` event is appended to `project/logs/events.json`. **The host
  session reads those lines and tells the user** what was ended and why (pid, the awaited pattern, the evidence), in the
  same turn; the owning session may be alive and will not otherwise know its loop is gone. In `--json` they are `notices`
  and `stalled_loops_reaped`.
- **The supported grammar** (fail closed, everything else is `condition-unparsed`; the full list is in the header of
  `scratchpad-loops.sh` and in `project/documentation/recurring-jobs.md`, "Stalled wait loops in a live session"):
  `NAME=value` and `export NAME=value` anywhere before the loop; between them and the loop only `mkdir [-p]`, `touch`,
  `echo`, `:`, `true` and `cd <absolute existing directory>`; a relative file path only after such a `cd`; the condition is
  an `&&` chain of `[ -f P ]`, `[ -e P ]`, their `!` forms and `pgrep`/`! pgrep` with flag clusters of `f l a q` that include
  `-f` (`-q` only together with `-f`) and `--`; `while <single clause>` is the inverse form, `while A && B` is unparsed.
  `source`, `eval`, a relative `cd`, `$(...)`, backticks, `~`, a redirected assignment, `A=1 cmd`, a second loop after the
  header and the flags `-x -u -U -n -o -P -g -s -t -G -i -v` are unparsed.
- **`while` loops are reapable only when proven stalled**, in every owner state: an orphaned aged `while true` / `while :` is
  `not-wait-loop-shape` (a monitor, not a wait that can end), a parsed `while` that is not stalled is `live-owner` (live
  session) or `not-stalled`. An orphaned `until` loop stays reapable by shape (`orphaned-aged`).
- **The pgrep model is an input.** BSD/macOS `pgrep` skips its ancestors, so a lone loop does not hold itself (`retained`,
  `live-owner`, a stall needs two or more loops of one pattern); procps/Linux `pgrep` skips only itself, so a lone loop is
  stalled. The same snapshot can therefore verdict differently on another machine. The model is `--pgrep-model` on the
  classifier, else `JENGA_PGREP_MODEL` (the way to set it through `reap.sh`), else `auto`, which measures the local `pgrep`
  once (never `uname`) and falls back to bsd; the output field `pgrep_model` says which was used.
- **Non-goals (recorded, not built):** loops without a Claude scratchpad path (other harnesses), the `ps ... | grep P`
  idiom, `pgrep -x` and every other matching-changing flag, `kill -0` and pid waits, compound `A || B` conditions, and a
  time-based stability window (one snapshot plus the final re-classification before each signal is used; a candidate
  follow-up).
- **Reading the result.** Each retained loop carries its reason: `live-owner` is another live session's loop that is
  not proven stalled, `condition-unparsed` is a live session's loop whose `until`/`while` condition is outside the supported
  grammar, `too-young` is below the minimum age, `not-wait-loop-shape` carries the path but is not a wait loop (or is a
  `while` loop with a constant condition), `not-stalled` is a `while` loop that was parsed and evaluated but is not proven
  stalled and has no live owner, `own-session` is the invoker's. Exit `4` is blind: nothing was signalled and nothing is known, never "clean" and never "nothing
  to reap". Report it as in step 3 of the instructions.
- **Pass the invoker's scratchpad.** Give `--own-scratchpad` the session scratchpad the host knows; a script cannot
  know it.
- **The task-worktree path stays manual.** Nothing here ends a task's residue: that is still `j.reap <task_id>`, run
  by a person, never by a scheduled job.
- **A bare `j.reap` with no task id** (for example when reached from a playbook step, `E107_S04`) does not guess and
  does not default to `--scratchpad`. It asks:

  ```
  What would you like to reap?
  1. One task's residue (give the task id)
  2. The scratchpad wait loops
  3. Other (describe below)
  ```

  Answer 1 asks for the id and continues at step 1 of the instructions; answer 2 runs
  `bash "$REAP_DIR/reap.sh" --scratchpad --own-scratchpad <this session's scratchpad>` (report-only first), presents
  `would reap` and `retained`, and follows step 2's numbered choice before any `--reap`.

## Relationship to its siblings

`j.check-in` **reports** the residue (`F2`), `j.reap` **ends** it, and `j.tidy` then **reclaims** the worktree. `j.tidy`
refuses a worktree with a live process in it, so a leftover loop also blocks reclamation; reaping first is what lets it
qualify. `j.check-in` never kills anything itself, and `j.reap` never removes a worktree.

## Notes

- The termination ladder, the pid re-checks (start time, zombie, own-session) before each signal, and the event shape
  are documented in `reap.sh`'s header, not here.
- Exit `1` wins over a failed event append, so a survivor is never hidden behind a logging error.
