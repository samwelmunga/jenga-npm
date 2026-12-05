# Recurring jobs

Internal documentation for epic `E107` (Recurring Jobs). It is written against the implementation: the registry, the
tick runner and the system trigger exist and are described below; the `cleanup-session` job entry that uses them is
documented in its own section below. Like the workflow documentation (see `project/documentation/workflows.md`),
this page does not restate what a script's own header comment already documents. The header is the reference for
flags, exit codes and environment variables; this page explains how the pieces fit, what decisions were taken, and
where to look.

## Purpose and the one-tick mental model

Jenga cannot run anything on its own: every skill needs an open session. The recurring-jobs feature adds one
project-level mechanism that does: a **registry** of entries, a **tick script** that runs the entries that are due,
and an opt-in **system trigger** (launchd or cron) that calls the tick on a fixed interval. No model is involved at
any point, so a tick costs zero tokens and works with no session open.

The mental model is a single beat:

1. The trigger fires every `tick_minutes` (default 15) and runs `bash scripts/jobs-tick.sh`. That call is one **tick**.
2. Each registered entry has a counter in the state file. Every tick increments every counter.
3. An entry whose counter has reached its `every_n` is **due**: it runs, and its counter resets to 0.

So an entry with `every_n: 4` and a 15-minute tick runs once an hour, and first runs on the 4th tick after it was
added. Everything else (locking, timeouts, isolation) exists to keep that beat safe when nobody is watching.

| What | Where |
|------|-------|
| Registry (project instance) | `project/configs/jobs.json` |
| Shipped default (no entries) | `templates/jobs.json` |
| Validator | [`validate-jobs.sh`](../../scripts/validate-jobs.sh) |
| Registry editor | [`jobs-entry.sh`](../../scripts/jobs-entry.sh) |
| Tick runner | [`jobs-tick.sh`](../../scripts/jobs-tick.sh) |
| System trigger installer | [`jobs-install.sh`](../../scripts/jobs-install.sh) |
| Guided setup command (`jenga jobs`) | `lib/commands/jobs.js`, dispatched from `bin/jenga.js` |
| Tick state, event log, entry log | `project/data/jobs-state.json`, `project/logs/events.json`, `project/logs/jobs-tick.log` <!-- check-doc-refs: ignore --> |
| Bats suites | `tests/jobs-registry.bats`, `tests/jobs-tick.bats`, `tests/jobs-tick-run.bats`, `tests/jobs-install.bats` |

All four scripts are mode 644, so they are run as `bash scripts/<name>.sh` (the executable bit is optional). Because
the doc-reference checker flags a backticked `scripts/` path that is not executable, this page names them in the
table above as links, which are checked for existence, and by bare file name elsewhere.

## The registry

`project/configs/jobs.json` is `{config_version, tick_minutes, entries}`, each entry `{id, kind, ref, every_n}`.
The field-by-field description, with an example entry, is the "jobs.json" section of `project/configs/README.md`;
the finding classes the validator reports are listed in the header of `validate-jobs.sh`. Two things are
worth knowing here:

- **Replace-whole rule.** The project file replaces the shipped `templates/jobs.json` whole; the two are never
  merged. A project with no jobs keeps `"entries": []`. This is why `jobs-entry.sh add` seeds a missing registry
  from the shipped default plus the new entry, and says so on stderr before writing.
- **`tick_minutes` is a setting, not an entry field.** It is a JSON integer 1..60 (a string such as `"15"` is
  refused) and is changed with `jenga config set jobs.tick_minutes <n>`, which also bumps `config_version`. The
  entries list is shown read-only by `jenga config`.

## `jobs-entry.sh`

The only writer of the `entries` list: `list`, `show`, `add`, `edit`, `remove` and `path`. Every write builds a
candidate file, runs `validate-jobs.sh` on it and only then replaces the registry atomically, all under
`scripts/with-lock.sh`. On a failed validation the registry is left byte-identical and the exit code is 11; a
success line is printed only after the replace happened. Usage, the registry-in-force order and every exit code are
in its header. A practical note: validation resolves each `workflow` entry against the workflow catalog, which takes
tens of seconds per entry on a slow machine, so a write can be slow without being stuck.

## `jobs-tick.sh`

One tick: read the registry (validating it first), advance the counters, run the due entries one after the other,
and append exactly one `jobs_tick` event. The header documents the full contract; the parts that matter operationally:

- **Counters.** Kept in `project/data/jobs-state.json`, written atomically. <!-- check-doc-refs: ignore -->
  A missing or unparseable file is an empty state (the event reports `state_reset`), never fatal. Ids no longer in
  the registry are pruned. `every_n` is read on every tick, so lowering it takes effect on the next tick and
  raising it defers the entry.
- **Lock.** A tick never waits. If a fresh lock is held it appends one event with `"skipped": "tick-in-progress"`,
  touches nothing and exits 0; a lock older than 3600 s is reclaimed. A registry that fails validation produces one
  event with `"skipped": "invalid-registry"` and exit 1; nothing runs.
- **Events.** One `jobs_tick` event per tick (`--dry-run` writes none), carrying `due`, `ran`, `failed`,
  `not_run`, `pruned` and a `results` list. Per-entry status is `ok`, `failed`, `timeout`, `refused` or `missing`,
  with `duration_ms` in milliseconds. The board text of `E107_S02_T02` said `timed_out` and seconds; the shipped
  names are `timeout` and `duration_ms`, kept on purpose.
- **Log.** Entry stdout and stderr go to `project/logs/jobs-tick.log`, one block per due entry, <!-- check-doc-refs: ignore -->
  never into the event or the tick's own stdout.
- **Timeouts and isolation.** Each entry gets stdin from `/dev/null`, its own process group and a timeout (default
  600 s, `--timeout`). On expiry the whole group and its descendants get SIGTERM, then SIGKILL after a short grace,
  and a workflow run is cancelled. A failing entry never stops the entries after it, and the tick's own exit code is
  unaffected. Before an entry runs, the registry and the entry are read again (the run-time gate): an entry whose
  kind is not `script`/`workflow`, whose definition changed since the tick planned it, or whose workflow holds a
  non-`compute` step is `refused` and never executed.
- **`--dry-run`** prints which entries would run on this tick and what would be pruned. It runs nothing, advances no
  counter, takes no lock and appends no event.

## `jobs-install.sh`

Installs, reports on and removes the per-user system trigger. **Installing it is a system change: it runs code on a
schedule, outside any session and outside the permission system, with your own privileges.** The script is the most
cautious of the epic for that reason. Everything below is in its header; this is the summary.

- **Backends.** launchd (a plist in `~/Library/LaunchAgents`, label `ai.jenga.jobs.<hash>`) when on macOS with
  `launchctl` present, else cron (a marker-delimited block in the user's crontab). `--backend launchd|cron` overrides.
- **Modes.** A bare run is `--dry-run`: it prints the plan and writes and calls nothing. `--install` prints the same
  plan and asks for confirmation. `--uninstall` removes exactly what the script wrote and only when the Jenga-managed
  marker and this project's label match (otherwise exit 7). `--status` reports installed or not and any drift.
- **Confirmation.** `--install` needs a terminal on both stdin and stdout and the literal answer `yes`. There is no
  `--yes`, no environment variable and no test seam that skips it; without a terminal it refuses (exit 5) and writes
  nothing. An agent or a pipe cannot consent on the user's behalf: run it yourself.
- **What to inspect before typing `yes`.** The plan lists the file that would be written (the plist, or the crontab
  block) and its path, the command that would load it, the interval, and the entries the next ticks would run. Read
  the command line that will run unattended (a `bash scripts/jobs-tick.sh` call from the project root) and the
  entry list, because every registered entry runs with your privileges every time its turn comes.
- **Drift.** The interval is baked into the plist or cron line. Changing `tick_minutes` later needs `--install`
  again; `--status` prints a `drift` line with the command that fixes it.
- **Cron operational notes.** Cron starts jobs with a bare `PATH` (usually `/usr/bin:/bin`) and the tick needs `jq`.
  If `jq` lives elsewhere (for example `/opt/homebrew/bin`) the cron line needs a `PATH=` prefix; the plan warns
  about it but does not alter the block. The cron backend also refuses a `tick_minutes` that does not divide 60 (the
  allowed values are 1, 2, 3, 4, 5, 6, 10, 12, 15, 20, 30, 60). The launchd plist sets its own `PATH`.
- **Backups and rollback.** A replaced plist and every crontab change are backed up first; a failed install is
  rolled back.

## The v1 cut: script and workflow entries only

The registry accepts entries of kind `script` and `workflow` only, and a `workflow` entry may contain `compute`
steps only. Entries of kind `skill` or `playbook` are **rejected at validation** with a message naming the v1 cut,
and the registry is left untouched.

**This deviates from the original request**, which asked for a job that can list "skills, playbooks or workflows".
It is a deliberate decision taken by the user on 2026-11-30 (epic `E107`, Q2). A `skill` or `playbook` step runs a
model, and a model is neither safe nor free to run unattended and unwatched: it spends tokens on every tick it is
due, with no person to read the output, answer a prompt or stop it. A `confirm` step has the same problem (it waits
for a person), which is why a workflow entry is held to `compute` steps, a rule enforced twice: by the validator
when the entry is accepted and by the run-time gate in the tick.

What a follow-up needs before `skill` and `playbook` entries can be allowed:

- **Token cost shown before an entry is accepted.** The user sees an estimate of what the entry will cost per day at
  the configured cadence, and confirms it, at the moment the entry is added.
- A decision on model, budget and failure behaviour for an unattended model call, which none of the existing
  scripts has an answer to.
- Relaxing the validator and the tick's run-time gate together, with tests that prove the unattended path still
  cannot reach a prompt.

`jobs-entry.sh`'s header names the same cut; the validator's `unsupported kind` finding is where it is enforced.

## `cleanup-session`

One cleanup with two front doors, deliberately kept separate:

| Front door | File | Who runs it | What it is |
|---|---|---|---|
| The workflow | `templates/workflows/cleanup-session.json` (a framework-owned builtin) | the job, once an hour | Two `compute` steps, no model, no user. |
| The playbook | `skills/jenga/playbooks/cleanup-session.json` (steps `j-reap`, then `j-tidy`) | a person, `j.playbook cleanup-session` | The same two skills run in a session, where you see the reports and decide. The job never runs it. |

Both use the id `cleanup-session` and the same two underlying skills, `j.reap` and `j.tidy`.

### What each step does

The workflow calls `scripts/cleanup-session-step.sh` twice (arguments `reap`, then `tidy`). The workflow engine fails a
run, and skips every later step, when a compute step exits non-zero; the wrapper runs the underlying command, prints its
output, records its exit code on a last `cleanup-session-step: <step> exit=<n>` line and always exits 0, so a failing
step one (including `reap.sh`'s blind exit 4) cannot skip step two.

1. **`reap`** runs `skills/j-reap/scripts/reap.sh --scratchpad --reap --json`. It ends forgotten
   `until ...; do sleep N; done` wait loops that earlier sessions started from a session scratchpad. It reaps **only**
   loops that are both **orphaned** (no live `claude` process in their ancestry) and **aged** (older than `--min-age`,
   600 s by default). A loop of a session that is still alive, a younger loop and anything that is not clearly a
   scratchpad wait loop are retained, with one exception for a loop **proven stalled** (see
   [Stalled wait loops](#stalled-wait-loops-in-a-live-session) below). `--own-scratchpad` is not passed: an unattended
   run has no invoking session whose own loops must be spared.
2. **`tidy`** runs `skills/j-tidy/scripts/auto-safe.sh` (the `j.tidy --auto-safe` entry point). It removes only the
   worktrees and branches that `j.tidy` classifies `reclaimable` (content already in the target ref, clean tree, no live
   process), always through `scripts/worktree-remove-guard.sh` and `git branch -d` (never `-D`), and leaves everything
   else for a person.

**The task-worktree reap path stays manual.** Ending the processes a finished *task* left behind (`j.reap <task_id>`
without `--scratchpad`) is never done by the job: it needs a task id, and a `Failed` or `Blocked` task's processes may
be the evidence you want. Run it by hand, or let `j.check-in` report the residue first.

### Stalled wait loops in a live session

`E44_S13` decided that a live session's wait loops are never reaped: a loop with a live `claude` process in its ancestry
is `live-owner`, and the job could not touch it. `E44_S14` **reverses that protection for proven-stalled loops only**.
The `reap` step now also ends, unattended, a wait loop of a session that is still alive when its `until` condition can
never become true, and then tells that session what it ended and why.

**What "stalled" means here.** A loop such as

```
S=<scratchpad>/E107_S01_tester; until [ -f $S/gate.rc ] && ! pgrep -f 'bats tests/config-descriptors' >/dev/null; do sleep 15; done
```

waits for the awaited process to disappear. It does not end when nothing awaited is left, if something else still
matches the `pgrep -f` pattern. What matches is the loops themselves: each loop's command line contains `P`. Whether
that is enough to hold a loop depends on how the local `pgrep` treats the processes around it (see
[Platform notes](#platform-notes-and-the-pgrep-model)):

- **BSD/macOS `pgrep` skips itself and its ancestors.** A loop's own shell is an ancestor of the `pgrep` it runs, so a
  **single** loop does not stall itself: a lone `until ! pgrep -f P` ends on its own once the awaited process is gone.
  What stalls is **two or more wait loops that carry the same pattern**: each one's command line contains `P`, each sees
  the others as a match, and none can ever finish. This is how three Tester loops of `E107_S01` stayed alive for about
  18 hours after their bats run had ended.
- **procps/Linux `pgrep` skips only itself.** The loop's own shell, the parent of the `pgrep`, matches the pattern its own
  command line carries, so even a single loop holds itself forever.

The basis name stays `self-matching-wait`; it means "stalled on pattern-holders that are themselves only wait loops (or,
under procps, on the loop's own shell)".

**Safety conditions.** A live session's loop is ended only when all of these hold:

1. The whole condition parses (see [Supported grammar](#supported-grammar)). Anything outside the grammar is
   `condition-unparsed` and retained.
2. The condition is **true** once the loop's own process tree, this script's tree and the other wait loops of the
   project that carry the same `pgrep` pattern are set aside, and at least one `! pgrep -f P` pattern is **held**: the
   loop's own command line carries it and a holder exists (under bsd another wait loop of the same pattern, under procps
   the loop's own shell is one). A real process matching `P`, or a failing file test, makes the condition false: the loop
   is a legitimate wait and stays `live-owner`.
3. The existing checks still hold: the loop is under a scratchpad, has the wait-loop shape, is never the invoker's own
   process, and is at least `--min-age` old. Only the live-owner protection is bypassed.
4. A process table that cannot be read stays blind: exit 4, nothing is signalled.

**Every kill is announced.** `reap.sh` prints one notice line per ended loop, starting with the fixed prefix
`STALLED-LOOP-REAPED` (pid, session, signal, awaited pattern, evidence, and the sentence "ended because the condition
was already true except for matching itself"), and appends one `scratchpad_loop_stalled_reaped` event (pid, session id,
awaited pattern, evidence, signal) to `project/logs/events.json`, in addition to the run's one `process_reap` event. In
the unattended job these lines are in the step's output; in a session the host reads the notice and tells the user.
Report-only mode lists the loop under `would reap` with the basis and writes neither. Everything not proven stalled
stays retained exactly as before. Rules and fields: the headers of `skills/j-reap/scripts/scratchpad-loops.sh` and
`skills/j-reap/scripts/reap.sh`, and the `j.reap` skill.

#### Supported grammar

`E44_S15_T01` widened the first grammar, which was fitted to one command shape and left the first independent
reproduction `condition-unparsed`. Detection is still **fail closed**: whatever is not listed here is
`condition-unparsed` and the loop is retained. Nothing taken from a command line is ever evaluated or executed; a
pattern is matched as data against the process snapshot.

- **Which text is read.** The quoting a harness adds around an `eval '...'` string (`'\''`, `'"'"'`) is undone. The
  first standalone `until` or `while` is the loop; the shell string that holds it starts after the **last** `eval ` or
  `-c ` word in front of it, so the harness wrapper (`source snapshot`, `setopt`, `unalias`, ...) is never analysed.
  Dropping a prefix only removes facts (a variable stays unresolved, the working directory unknown), never adds one.
- **Statements before the loop** (separated by `;` or `&&`), only these:
  - `NAME=value` assignments **anywhere** before the loop (bare, single or double quoted; a value may use `$NAME` or
    `${NAME}` of an earlier assignment; a later assignment wins), and `export NAME=value`;
  - `mkdir [-p] <paths>`, `touch <paths>`, `echo ...`, `:`, `true` (no other option of `mkdir` or `touch`);
  - `cd <absolute existing directory>`, the only way the working directory becomes known.

  The redirects `>/dev/null`, `1>/dev/null`, `2>/dev/null`, `&>/dev/null` and `2>&1` are ignored on these commands.
- **Unparsed before the loop:** `source`, `.`, `eval`, `rm`, `sleep`, any other command, `cd` to a relative path or with
  no argument or to a directory that does not exist, `$(...)`, backticks, `~` after `=`, a redirected assignment
  (`S=x >/dev/null`), an assignment in front of a command (`A=1 cmd`), a quoted variable name, an unresolved `$NAME`,
  `||`, `|`, `<`, `*`, `?`, `#`, `{`, `(` and a redirect to anything but `/dev/null`. A **second** `until` or `while`
  after the loop header (another loop, or a nested one) is unparsed too: the process may already be past the first loop.
- **The loop header** is `until <condition>` (ends when the condition is true) or `while <condition>` (ends when it is
  false, so it is inverted internally: `while pgrep -f P` reads as `until ! pgrep -f P`, `while [ ! -f F ]` as
  `until [ -f F ]`, `while ! [ -f F ]` as `until [ -f F ]`). A `while` condition must be **one** clause: `while A && B`
  becomes an OR when inverted and is unparsed.
- **The condition** is an `&&` chain of only: `[ -f P ]`, `[ -e P ]`, `[ ! -f P ]`, `[ ! -e P ]` (optional leading `!`),
  `pgrep <flags> P`, `! pgrep <flags> P`, and the constants `true` and `false` (`:` counts as `true` in a `while` header
  only). A **relative** file path is resolved only after an absolute `cd` of the same string; with no known working
  directory it is unparsed.
- **`pgrep` flags that do not change which processes match** are accepted: clusters made only of `f`, `l`, `a` and `q`
  with **at least one `f`** (`-f`, `-fl`, `-lf`, `-fa`, `-af`, `-fq`, `-qf`, `-f -q`, `-f -l`), and `--` before the
  pattern. `-q` is accepted **together with `-f`**, not alone: without `-f` `pgrep` matches process *names*, not command
  lines, so the proof that the loop's own command line carries the pattern would not hold (a bare `pgrep -q P`, `pgrep -l P`
  and `pgrep P` are unparsed; this narrows the first wording of the story, see the rapport `E44_S15_T01`). The matching
  flags `-x -u -U -n -o -P -g -s -t -G -i -v` (and any other letter), a flag after the pattern, a missing or a second
  pattern and an invalid regular expression are unparsed.

#### `while` loops are reapable only when proven stalled

An orphaned, aged `while true; do ...; sleep N; done` is a polling monitor, infinite by design; it must not be reaped
by shape the way an orphaned `until` loop is (`E44_S15_T02` corrected the first draft of `E44_S15_T01`, which let it
through). The keyword of the loop now matters:

- **`until` loop: unchanged.** Orphaned (no live `claude` in its ancestry) and aged, or in the invoker's own scratchpad,
  it is reapable by shape (`orphaned-aged` / `own-session`); a live session's loop is evaluated as above.
- **`while` loop:** evaluated in **every** owner state and reapable **only** when its condition parses **and** is proven
  stalled (`self-matching-wait`). Otherwise it is retained with `condition-unparsed` (including `while A && B` and
  `while $(...)`), `not-wait-loop-shape` (a constant condition: `while true`, `while :`, `while false`, in any owner
  state), `live-owner` (a live session owns it) or the new `not-stalled` (parsed and evaluated, not stalled, no live
  owner: a real matching process exists, a file test fails, or under bsd nothing holds it).

#### Platform notes and the pgrep model

- **Scratchpad root.** Without `--scratchpad-root` the classifier scans every existing one of
  `/private/tmp/claude-<uid>` (macOS), `/tmp/claude-<uid>` (Linux) and `${TMPDIR%/}/claude-<uid>` (only when `TMPDIR` is
  set). `/tmp` is a symlink to `/private/tmp` on macOS, so candidates are resolved with `cd <dir> && pwd -P` (no
  `readlink -f`) and a directory reached through two spellings is **one** scan root. Every spelling is recognised in a
  loop's command line, so a loop started with `/tmp/claude-<uid>/...` and one started with
  `/private/tmp/claude-<uid>/...` are both found, and both report the same canonical `scratchpad` path;
  `--own-scratchpad` is canonicalised the same way. `--scratchpad-root <dir>` **replaces** the list (an override; a root
  that does not exist finds nothing). The JSON adds `scratchpad_roots`.
- **The pgrep model is an input, not read from the snapshot.** A process row says nothing about how the local `pgrep`
  treats ancestors, so the same snapshot can verdict differently on a different machine: with `--pgrep-model bsd` a lone
  loop is `retained` (`live-owner`, evidence "would end at its next poll"), with `--pgrep-model procps` it is `reapable`
  (`self-matching-wait`); a pair of loops of one pattern is reapable under both; a real foreign process that matches the
  pattern keeps every loop under both. The model comes from `--pgrep-model bsd|procps|auto` on `scratchpad-loops.sh`,
  else `JENGA_PGREP_MODEL` (the only way to set it through `reap.sh`, which hands the same value to both of its
  classifier runs), else `auto`.
- **`auto` measures, it never asks the platform.** It runs one throw-away `bash -c 'pgrep -f "$0"' <unique token>` and
  reads whether that `pgrep` reports its own parent shell: a hit means procps, anything else (no `pgrep`, a `pgrep` that
  cannot list processes, no hit) means **bsd**, the model that retains more. `uname` is never consulted. The model used is
  printed as `pgrep_model` (null when no loop needed evaluating). A report-only run on one machine is therefore only a
  prediction for a different machine; pass the model explicitly when you want the other verdict.
- **A lone loop under bsd is not always retained.** The retention is about the *condition proof*. An orphaned, aged
  `until` loop is still reapable **by shape** under bsd (`orphaned-aged`, nothing is evaluated); a lone orphaned `while`
  loop is retained as `not-stalled` under bsd and reapable under procps.
- **Tools.** `ps -ww -axo pid=,ppid=,pgid=,sess=,etime=,command=` and the etime format `[[dd-]hh:]mm:ss` are the same on BSD
  and GNU; there is no `readlink -f`, `mapfile`, `${var,,}`, associative array, `sed -i`, GNU `date -d`/`stat -c`,
  `grep -P` or `xargs -r`; both scripts run under macOS bash 3.2 and bash 4+ (`tests/j-reap-stalled-loops.bats` checks
  syntax and these constructs).

#### Known limits

These are non-goals of `E44_S15`, recorded rather than built. Each leaves a loop **retained**, never reaped by mistake.

- **Loops without a scratchpad path.** Only loops whose command line carries `<root>/<project-slug>/<session-id>/scratchpad`
  are candidates; the scratchpad conventions of other harnesses are not understood.
- **The `ps ... | grep P` self-match idiom** (`until ! ps aux | grep P | grep -v grep`) is a pipe and is unparsed.
- **`pgrep -x` and every other matching-changing flag** (`-u -U -n -o -P -g -s -t -G -i -v`), and `pgrep` without `-f`.
- **`kill -0 <pid>` and pid waits** (`while kill -0 $PID`, `wait`): the condition is not a `pgrep` pattern, so there is no
  proof of a self-match.
- **Compound `A || B` conditions** (and `|`, `;` inside the condition, `$(...)`, backticks): unparsed.
- **No stability window.** The decision uses one process snapshot plus the existing final re-classification immediately
  before any signal; two snapshots some seconds apart are not required. This is judged enough for now because a loop is
  proven stalled only when it is held by processes that are themselves only wait loops, the snapshot is re-read before each
  signal, and the pid, its start time and its own-session status are re-checked immediately before each signal. A
  time-based stability window (two snapshots, a kill only when both agree) is a candidate follow-up, not scheduled.

#### Manual reproduction recipe (an independent session)

Use this to test the fix in a session that is not the one that built it. The recipe starts three loops **in the same
turn as a matcher**; the loops are only stalled once the matcher has ended and nothing but the loops carries the pattern.

1. In your own scratchpad, in one turn, create the gate: `mkdir -p <scratchpad>; touch <scratchpad>/gate.rc`. (A separate turn
   from step 2, as in the original reproduction.)
2. In **one** turn, start the matcher and then, directly after it, three background commands of exactly this form (the
   scratchpad path is your session's own; `S=` directly in front of `until` is no longer required, it is kept here as the
   simplest form):

   ```
   bash -c 'sleep 240; true' zz-jenga-stuck-test
   S=<scratchpad>; until [ -f $S/gate.rc ] && ! pgrep -f 'zz-jenga-stuck-test' >/dev/null; do sleep 15; done; echo done
   S=<scratchpad>; until [ -f $S/gate.rc ] && ! pgrep -f 'zz-jenga-stuck-test' >/dev/null; do sleep 15; done; echo done
   S=<scratchpad>; until [ -f $S/gate.rc ] && ! pgrep -f 'zz-jenga-stuck-test' >/dev/null; do sleep 15; done; echo done
   ```

   (A variant with `mkdir -p $S; touch $S/gate.rc;` between `S=...;` and `until` is the shape the harness produced.)
3. Wait for the matcher to end (about 240 s). The three loops now hold each other and never finish.
4. Compare the old and the new classifier on the same table, from the repository root, report-only. Do **not** pass
   `--own-scratchpad` of the session that started the loops (a loop in the invoker's own scratchpad is reapable by shape,
   which would not exercise the stalled proof), and give `--min-age 60` so the loops, which are only a few minutes old, are
   not `too-young` (the default is 600 s):

   ```
   git show 8d0239e79^1:skills/j-reap/scripts/scratchpad-loops.sh > <your scratchpad>/scratchpad-loops-prefix.sh
   bash <your scratchpad>/scratchpad-loops-prefix.sh --min-age 60
   bash skills/j-reap/scripts/scratchpad-loops.sh --min-age 60
   ```

   The old script classifies the loops as the original bug did (retained, `live-owner`, or `condition-unparsed` once a
   `mkdir`/`touch` stands in front of `until`); the new one lists the three as `reapable`, basis `self-matching-wait`
   (`pgrep_model` in its output says which model produced the verdict; on macOS a trio is stalled under both).
5. `bash skills/j-reap/scripts/reap.sh --scratchpad --min-age 60` (report-only) prints `would reap` with the basis, the
   awaited pattern and the evidence and ends nothing. Then the same command with `--reap` ends them and prints one
   `STALLED-LOOP-REAPED` line per loop and appends one `scratchpad_loop_stalled_reaped` event each.
6. Clean up anything left over: `pkill -f zz-jenga-stuck-test`. Do this only in your own throw-away session, never as part of
   a scheduled job.

Tests: `tests/j-reap-stalled-loops.bats` runs real fixture loops (a stalled trio under a fake live `claude`, also with a
`mkdir -p`/`touch` prefix, a real matching process, an absent `gate.rc`, unparseable conditions, a young loop, the
invoker's own shell), a parser unit table (every grammar form with a paired negative, the `while` forms and the
`while` correction), synthetic tables for the story's reproduction command line, the original `E107` shape, both pgrep
models and the portable scratchpad root, a bash-syntax and portability check, and anti-vacuity probes (a reap-everything
classifier, one relaxed grammar rule at a time, a broken model, a removed exclusion, the pre-fix script).
`j.check-in` does not yet surface the events (a documented follow-up).

### The entry

The job entry is `{id: cleanup-session, kind: workflow, ref: cleanup-session, every_n: 4}` in this project's
`project/configs/jobs.json`; with `tick_minutes: 15` that is once an hour, on every fourth tick. It was added with
`jobs-entry.sh add`, not by editing the file.

- **Change the frequency:** `bash scripts/jobs-entry.sh edit cleanup-session --every-n N` (an integer of at least 1;
  with a 15-minute tick, `2` is every half hour and `8` every two hours). The new value takes effect on the next tick.
- **Remove the entry:** `bash scripts/jobs-entry.sh remove cleanup-session`. The tick prunes its counter on the next run.
- **Check what a tick would do without running anything:** `bash scripts/jobs-tick.sh --dry-run` lists the entry with
  its counter (`count 4/4` means due on that tick); it runs nothing, advances no counter, takes no lock and writes no
  event.
- **Consumers add the entry themselves.** The entry is in this project's instance, **not** in the shipped
  `templates/jobs.json`, whose `entries` list stays empty. Installing the trigger therefore does not start deleting
  things on a consumer's machine; a consumer who wants the hourly cleanup adds it deliberately. The guided route is the
  `jenga jobs` wizard (see [Guided setup](#guided-setup)), where the entry is offered and added only if the consumer
  chooses it; the by-hand route is
  `bash scripts/jobs-entry.sh add --id cleanup-session --kind workflow --ref cleanup-session --every-n 4`.

### How the command resolves, in a consumer install and in this checkout

The workflow's commands carry the consumer-install prefix, `node_modules/@jenga-ai/agent/scripts/cleanup-session-step.sh`,
like the shipped `epic-wrap-up` workflow, so one definition works for every consumer. In a consumer install that path
exists and resolves as is. This framework checkout has no `node_modules/@jenga-ai/agent`, so
`scripts/workflow/resolve-compute-command.sh` carries a bounded **source-checkout fallback** (`E107_S04_T03`): it maps
the prefix onto the anchor only when the command carries the prefix, the anchor has no consumer package directory
and the anchor is the very checkout the resolver lives in. The remapped file then passes the same existence, symlink and
allow-list checks, and no allow-listed root was added, so `node_modules/@jenga-ai/agent/templates/x.sh` or a symlink
that leaves `scripts/` and `skills/*/scripts/` is still rejected. You do not need to do anything for it; it matters only
if you are debugging a "command does not exist" refusal in a source checkout. The same fallback also makes the shipped
`epic-wrap-up` commands resolve in a source checkout.

### Tests

`tests/jobs-cleanup-session-e2e.bats` runs four real ticks over a registry holding the entry, with recording stubs for
`reap.sh` and `auto-safe.sh` (through `JENGA_CLEANUP_REAP_SCRIPT` and `JENGA_CLEANUP_TIDY_SCRIPT`) in a source-checkout
fixture: the workflow runs once, on the fourth tick, steps in order, and the tick event lists the entry as `ok`; with the
first step's stub exiting non-zero the second step still runs. `tests/cleanup-session-workflow.bats` covers the
definition, the wrapper and both layouts; `tests/workflow-compute-allowlist.bats` covers the fallback.

Further links: unattended `j.tidy --auto-safe` (the reversal of the earlier "no unwatched deletion" non-goal is
recorded in section 6 of `project/documentation/worktree-lifecycle.md`), and scratchpad wait-loop reaping
(`skills/j-reap/scripts/reap.sh` with `--scratchpad`).

## Guided setup

`jenga jobs` (`lib/commands/jobs.js`, behind the `jenga` bin) puts the three scripts above behind one guided terminal
command, so that switching the recurring job on does not mean knowing three scripts, their flags and the order to run
them in. Like `jenga config`, it is a terminal command and **not** a skill: deterministic code, no model call, zero
token cost, never invoked as `j.jobs`. The epic's earlier exclusion of a guided `j.jobs` skill was about a
model-driven skill and still stands; this command makes no model call. `jenga doctor` is deliberately not where the
wizard lives (it is a repair and orphan-cleanup command); it only prints a hint, described below.

### Modes

| Command | What it does |
|---|---|
| `jenga jobs` / `jenga jobs setup` | The wizard (below). |
| `jenga jobs status` | Prints the project root, the registry in force, `tick_minutes`, the entries and whether the trigger is installed (with the installer's own status text, drift included). Read-only; exit 0 whether or not the trigger is installed. |
| `jenga jobs [setup] --dry-run` | Prints the same state, the steps the wizard would take with the exact script calls, and the installer's own `--dry-run` plan. Writes nothing. `jenga jobs status --dry-run` is a usage error (status is already read-only). |
| `jenga jobs --help` (also `-h`, `help`) | Usage and the exit-code table. |

`status` and `--dry-run` write nothing: not the registry, not a plist or crontab, not the event log.

### A thin orchestrator

The command re-implements nothing. It calls [`jobs-entry.sh`](../../scripts/jobs-entry.sh) (`path`, `list`, and
`add` for the `cleanup-session` entry), [`jobs-install.sh`](../../scripts/jobs-install.sh) (`--status`, `--dry-run`,
and `--install` handed the terminal) and, only through `jobs-entry.sh`, [`validate-jobs.sh`](../../scripts/validate-jobs.sh).
Backend choice (launchd or cron) stays the installer's.

- **Project root.** `scripts/resolve-root.sh --strict root`: an upward search, `JENGA_PROJECT_ROOT` honoured. That
  script has to be found before the root is known, so it is looked for in `$JENGA_PROJECT_ROOT/scripts`, the current
  directory's `scripts/`, its `node_modules/@jenga-ai/agent/scripts/`, and last the package's own `scripts/`.
- **The three job scripts.** `<root>/scripts/` first, else `<root>/node_modules/@jenga-ai/agent/scripts/` (the order
  the installer uses for its own helpers). A missing one is exit 3 and the message names it; the command never guesses.
  A missing `jq` is also exit 3.

### Consumer usage

In a consumer install the command runs from the installed package:

    npx jenga jobs
    npx jenga jobs status
    npx jenga jobs --dry-run

The scripts then resolve from `node_modules/@jenga-ai/agent/scripts/`. **A consumer gets the `cleanup-session` entry
only by choosing it in the wizard.** The shipped `templates/jobs.json` stays empty on purpose (see "Consumers add the
entry themselves" under [The entry](#the-entry)), so the wizard is the one place the entry is offered; a consumer who
skips that step has a registry with no entries and an installed trigger would tick over nothing.

### The wizard, step by step

Each step is a numbered menu with free text as the last option. Invalid answers are re-asked up to three times and
then the step is skipped. End of input or Ctrl-C at a prompt stops the wizard there (exit 0, nothing further changed).

1. **Show the state.** Registry entries, `tick_minutes` and whether the trigger is installed. Read-only.
2. **Offer the `cleanup-session` entry**, only when no entry with that id exists (a second run adds no duplicate).
   The wizard explains in plain words what the job does unattended: it ends orphaned, aged scratchpad wait loops
   only, and removes provably-safe worktrees and branches through `j.tidy --auto-safe`. Menu: add it at the default
   `every_n` 4 (hourly at the default 15-minute tick), add it with another N (an integer of at least 1), skip, or
   other. Before anything is written, an explicit `y/N` question shows the exact `jobs-entry.sh add` command; the
   entry is added only through that script, so the validator and its atomic replace apply as always. This `y/N` is the
   wizard's own question about the registry. It is never given to the installer.
3. **Offer the system trigger**, skipped when it is already installed. The installer's own `--dry-run` plan is printed
   unchanged, then a menu: install now, show the command only, skip, or other. "Install now" hands the terminal to
   `jobs-install.sh --install` (stdio inherited). The installer prints its plan again, which is expected, and asks for
   its own typed `yes`.

**The installer's own typed `yes` is the only consent to installing the trigger, and the wizard never answers it.**
It writes nothing to the installer's stdin, passes no `--yes`, no override variable and no other bypass, and anything
other than the installer's exact confirmation word cancels the install. Installing runs code on a schedule as you,
outside any session and outside the permission system; read the plan before typing it (see `jobs-install.sh` above).

Declining one step leaves the other available, and declining both exits 0 with nothing changed.

### No terminal

When stdin or stdout is not a terminal (a pipe, CI, a script, an agent), the wizard asks nothing and changes nothing:
it prints the state, the plain-words explanation of the entry, the installer's plan and the exact commands to run
yourself in a terminal (the `jobs-entry.sh add ...` call when the entry is absent, and `jobs-install.sh --install`
when the trigger is not installed), and exits 0. The terminal check is also repeated at the single point where the
installer is started, so a path that skips the menu still cannot install without one.

### Exit codes

From the single table in `lib/commands/jobs.js`, which also renders `jenga jobs --help`:

| Code | Meaning |
|---|---|
| 0 | ok. Also: no terminal, so only the plan and the commands were printed; also: every step declined. |
| 2 | usage error (unknown subcommand or flag; `status --dry-run`). |
| 3 | a required script or `jq` is missing (the missing one is named). |
| 4 | the project root or the registry could not be resolved. |
| 5 | a script step failed. The failing script's name and exit code are printed; for the installer a reason is added: its 5 no terminal, 6 not confirmed, 7 refused, 1 failed. |

Declining the installer's confirmation therefore ends `jenga jobs` with exit 5 (installer exit 6), with nothing
installed.

### The `jenga doctor` hint

`jenga doctor` prints two advisory lines, and only when the registry has at least one entry and the trigger is known
not to be installed:

    ⚠  Recurring jobs are configured but the trigger is not installed.
       Run `jenga jobs` to set it up.

In every other case it prints nothing, not even a blank line: no registry, an empty registry, an installed or unknown
trigger, a missing script, or any failure while reading the state. The hint is read-only and warning-only. It writes
nothing and does not change doctor's exit code. `doctor.js` itself calls no job script; it reuses the read-only state
helper that `jenga jobs` exports (`getJobsState`).

### What is not verified locally

The wizard's file-level behaviour (state, entry add, plan, the no-terminal refusal, declining) can be exercised with the
installer's stub seams (`JENGA_JOBS_INSTALL_PLIST_DIR`, `JENGA_JOBS_INSTALL_LAUNCHCTL`, `JENGA_JOBS_INSTALL_CRONTAB`,
`JENGA_JOBS_INSTALL_UNAME`, `JENGA_JOBS_INSTALL_UID`, `JENGA_JOBS_INSTALL_BACKUP_DIR`, plus `JENGA_PROJECT_ROOT`), so no
test needs to touch the real `LaunchAgents` directory or crontab. What is **not** verified here:

- **A real install.** That the interactive install registers a trigger with the real `launchctl` or `crontab` on a
  user's machine, with a person typing the confirmation. The wizard has only been run against stubs here.
- **The cron backend through the wizard.** The cron path of the installer is covered by its own script tests; it has not
  been driven through `jenga jobs`.
- **The consumer path in practice.** Whether `npx jenga jobs` works from a published install is covered, at most, by
  the consumer stage smoke test (`project/documentation/consumer-smoke-test.md`), not by anything run in this checkout.

## Open operational caveats

1. **The tidy time budget can be spent on classification.** `auto-safe.sh --max-seconds` defaults to 300 and counts
   from script start, so it includes the classification pass. On a heavily loaded machine that pass took about
   1100 s, so an unattended tidy run there can list and remove nothing. It then stops cleanly (exit 0) and reports
   what it left. Raise `--max-seconds` for such a machine, or accept that housekeeping resumes when the machine is idle.
2. **The workflow's command path is a consumer-install path.** The `cleanup-session` workflow calls
   `node_modules/@jenga-ai/agent/scripts/cleanup-session-step.sh`. It resolves in a consumer install, and in this
   source checkout only through the resolver's bounded fallback (see the `cleanup-session` section). A different
   layout, for example a project that uses the framework through some other mechanism than the installed package, has
   neither, and a tick there ends the entry as `missing` or `failed` with the resolver's reason in the log.
3. **Timing limits.** A descendant that detached itself into a session or group of its own before a timeout is out
   of reach of the tick's kill; and a few milliseconds separate the run-time gate's read from the run itself (both
   are stated in the `jobs-tick.sh` header).
