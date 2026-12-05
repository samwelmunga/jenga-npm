#!/usr/bin/env bash
# jobs-tick.sh - one tick of the recurring-jobs runner (E107_S02_T01, run_entry E107_S02_T02).
#
# The system trigger (E107_S03) calls this script every `tick_minutes`. Each call is one TICK. Every registered entry
# has a counter in the state file; each tick increments every counter, and an entry whose counter has reached its
# `every_n` is DUE: it runs and its counter resets to 0. An entry with `every_n: 4` therefore first runs on the 4th tick
# after it was added. Due entries are run one after the other by `run_entry` (below), each with a timeout, its own
# process group and failure isolation: nothing an entry does can stop the entries after it.
#
# Usage:
#   jobs-tick.sh [--dry-run] [--registry PATH] [--state-file PATH] [--events-file PATH] [--lock-dir DIR]
#                [--stale-seconds N] [--timeout N] [--log-file PATH]
#   jobs-tick.sh --help
#
# Option values are a separate argument. Every option also has an environment variable, used when the flag is absent:
#   --registry       JENGA_JOBS_FILE                  registry in force (resolved by `jobs-entry.sh path`: flag, env,
#                                                     "<configs>/jobs.json", then the shipped templates/jobs.json)
#   --state-file     JENGA_JOBS_STATE_FILE            default "<data>/jobs-state.json" (`resolve-root.sh get data`)
#   --events-file    JENGA_JOBS_EVENTS_FILE           passed to events-append.sh --file; default is the project event log
#   --lock-dir       JENGA_JOBS_LOCK_DIR              default "<dir of the state file>/jobs-tick.lock.d"
#   --stale-seconds  JENGA_JOBS_LOCK_STALE_SECONDS    age at which a held lock is treated as abandoned. Default 3600
#   --timeout        JENGA_JOBS_ENTRY_TIMEOUT         per-entry timeout in seconds (integer >= 1). Default 600
#   --log-file       JENGA_JOBS_LOG_FILE              where entry output is appended. Default "<logs>/jobs-tick.log"
#                                                     (`resolve-root.sh get logs`, i.e. project/logs/jobs-tick.log)
# Also read from the environment only: JENGA_JOBS_KILL_GRACE, seconds between SIGTERM and SIGKILL on a timeout (a
# number, default 2).
#
# State file (`project/data/jobs-state.json`, written atomically: temp file in the same directory, then mv):
#   {"state_version": 1, "entries": {"<id>": {"count": N, "last_run": "<UTC ISO 8601>"|null, "last_status": "..."|null}}}
# A missing file is an empty state. An unparseable one, or one of another shape, is treated as empty and reported as
# "state_reset": "unparseable" in the event; it is never fatal. Ids no longer in the registry are pruned on the next
# tick. `every_n` is read from the registry on every tick and compared with the stored count (`count >= every_n`), so a
# lowered value takes effect on the next tick and a raised one defers the entry.
#
# Lock: `mkdir <lock-dir>`, then the pid is claimed with an O_EXCL redirect (the primitive scripts/with-lock.sh uses;
# macOS has no flock). Unlike with-lock.sh this NEVER WAITS: a tick that finds a fresh lock held appends one
# jobs_tick event with "skipped": "tick-in-progress", leaves the state untouched, runs nothing and exits 0. A held lock
# older than the stale threshold (default 3600 s) is reclaimed; a lock whose age cannot be established is never
# reclaimed. The lock is released on normal exit and on INT and TERM, and only while the pid file still names this
# process. --dry-run takes no lock. The reclaim is a check-then-remove, so two ticks that both see the same stale lock
# in the same instant can race; the threshold (an hour against a tick of minutes) makes that a non-event in practice.
#
# Event (exactly one jobs_tick event per tick, via scripts/events-append.sh; --dry-run writes none):
#   {"event":"jobs_tick","agent":"jobs-tick","date":...,"registry":...,"skipped":null|"tick-in-progress"|"invalid-registry",
#    "state_reset":null|"unparseable","entries":N,"due":[ids],"ran":[ids],"failed":[ids],"not_run":[ids],
#    "pruned":[ids],"results":[{"id","kind","ref","status","exit_code","duration_ms","note"}], ...}
# `skipped` is set only when the whole tick did nothing (then due/ran/failed are empty). Per-entry result status:
# "ok" -> ran; "failed", "timeout", "refused", "missing" -> failed; "not-run" -> not_run.
#
# --dry-run: prints, per registered entry, whether it would run on this tick (counter as it would be after the
# increment), the ids that would be pruned, and a summary line. It runs nothing, advances no counter, takes no lock
# and appends no event. It still resolves and validates the registry, so an invalid one exits 1 here too.
#
# RUNNING AN ENTRY (`run_entry ID KIND REF`; sets RESULT_STATUS, RESULT_EXIT, RESULT_MS, RESULT_NOTE; never exits the
# script). In order, for each due entry, one after the other:
#   1. Run-time gate (defence in depth: the registry may have been hand-edited after the validation at tick start).
#      The registry file and the entry are read AGAIN. The entry is "refused" and never executed when: its kind is not
#      "script" or "workflow"; it is no longer in the registry; its kind or ref differ from what the tick planned from
#      (a changed entry is never run under its old or its new meaning); the registry cannot be read. For a workflow the
#      definition is looked up again (load-workflows.sh lookup): not found or invalid -> "missing"; no steps, or any
#      step whose type is not "compute" -> "refused". There is a window of a few milliseconds between that read and
#      the run itself; it is not closed.
#   2. kind "script": ref is resolved by scripts/workflow/resolve-compute-command.sh (allow-listed roots, an executable
#      regular file). Exit 1 with "does not exist" -> "missing"; any other rejection or resolver failure -> "refused",
#      the resolver's own reason in the note. It runs from the project root (`resolve-root.sh root`) with no arguments.
#   3. kind "workflow": `run-state.sh start <id>`, then `next-step.sh <run_id>` until it signals `complete` (the step
#      scripts workflow-cli.sh and the j.workflow skill use; workflow-cli.sh itself only lists and renders, it has no
#      `run`). Exit 0 only on `complete`; `halted` (a failed step) is "failed"; any other signal (a step the agent
#      would have to perform, a gate, pause, error) cancels the run and is "failed". A timed-out run is cancelled too.
#      UNATTENDED, VERIFIED (E107_S02_T02): next-step.sh executes every consecutive `compute` step itself through
#      run-compute.sh, which gives the command stdin from /dev/null and a per-step timeout, and returns `complete`
#      with no agent in the loop. A `confirm` step is the only one that waits for a person and `skill`/`playbook`
#      steps need a model; the gate in 1 refuses any workflow that has one, so none can be reached. tests/jobs-tick-run.bats
#      runs a compute-only workflow through this path with stdin from /dev/null, no terminal and no model, and asserts
#      the run ends `completed`. LIMIT: this holds for compute-only definitions only, which is all the registry allows.
#   Every child gets stdin from /dev/null and runs in its OWN PROCESS GROUP (bash `set -m`; macOS has no setsid(1)),
#   its stdout and stderr appended to the log file below, never to the event or to this script's stdout. The child is
#   waited on in the background (`wait`), so INT and TERM reach the traps at once. When the timeout expires a watcher
#   sends SIGTERM to the child's whole process group and to every descendant it can find with ps (run-compute.sh puts
#   a compute step in a group of its own, which the first alone would miss), waits JENGA_JOBS_KILL_GRACE seconds, then
#   sends SIGKILL; the entry is "timeout" and the run, for a workflow, is cancelled. Whatever the outcome, the child's
#   group gets one last SIGKILL afterwards, so a background process the entry left behind does not survive the tick.
#   LIMIT: a descendant that moved to a session or group of its own AND had already been detached from its parent
#   before the timeout is out of reach. If the tick itself gets INT or TERM, the running child is killed the same way
#   before the lock is released.
#   Result per entry: "ok" (exit 0), "failed" (non-zero exit), "timeout", "refused", "missing". Every one of them is
#   recorded and the loop goes on; the tick's own exit code is not affected. Durations are milliseconds (perl
#   Time::HiRes when perl has it, else whole seconds * 1000).
#   Divergence from the board text of E107_S02_T02, kept on purpose: the board says `timed_out` and seconds; the
#   event shape shipped by T01 uses `timeout` and `duration_ms`, so those are unchanged.
#
# Log (--log-file): one block per due entry, appended: a header "=== <UTC timestamp> <id> (<kind> <ref>) ===", the
# entry's stdout and stderr, then "--- <status> exit=<code> <ms> ms ---". The log directory is created when needed.
#
# Exit codes:
#   0   the tick completed (entries failing does not change this) or was skipped as tick-in-progress
#   1   the registry is invalid or unreadable (one "invalid-registry" event is appended; nothing ran)
#   2   usage error
#   3   jq or a helper script (validate-jobs.sh, jobs-entry.sh, events-append.sh, resolve-root.sh) is missing
#   4   a path could not be resolved or the data directory could not be created
#   5   the state file could not be written
#   6   the tick event could not be appended (the tick itself completed)
#
# Compatible with macOS bash 3.2. Needs jq. Run it as `bash scripts/jobs-tick.sh` (the executable bit is optional).

set -u

SELF="jobs-tick.sh"
SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
JOBS_ENTRY="$SCRIPT_DIR/jobs-entry.sh"
VALIDATOR="$SCRIPT_DIR/validate-jobs.sh"
EVENTS_APPEND="$SCRIPT_DIR/events-append.sh"
RESOLVE_ROOT="$SCRIPT_DIR/resolve-root.sh"

die() {
  local code="$1"
  shift
  printf '%s: %s\n' "$SELF" "$*" >&2
  exit "$code"
}

die_usage() {
  printf '%s: %s\n' "$SELF" "$*" >&2
  printf 'run "%s --help" for the contract\n' "$SELF" >&2
  exit 2
}

print_contract() {
  sed -n '2,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

now_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }
now_epoch() { date +%s; }

is_posint() { case "$1" in ''|*[!0-9]*|0) return 1 ;; *) return 0 ;; esac; }

# --- arguments -----------------------------------------------------------------------------------------------------

DRY_RUN=0
REGISTRY_ARG=""
STATE_FILE="${JENGA_JOBS_STATE_FILE:-}"
EVENTS_FILE="${JENGA_JOBS_EVENTS_FILE:-}"
LOCK_DIR="${JENGA_JOBS_LOCK_DIR:-}"
STALE_SECONDS="${JENGA_JOBS_LOCK_STALE_SECONDS:-3600}"
ENTRY_TIMEOUT="${JENGA_JOBS_ENTRY_TIMEOUT:-600}"
LOG_FILE="${JENGA_JOBS_LOG_FILE:-}"
KILL_GRACE="${JENGA_JOBS_KILL_GRACE:-2}"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --help|-h) print_contract; exit 0 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --registry|--state-file|--events-file|--lock-dir|--stale-seconds|--timeout|--log-file)
      [ "$#" -ge 2 ] || die_usage "$1 needs a value"
      [ -n "$2" ] || die_usage "$1 needs a non-empty value"
      case "$1" in
        --registry) REGISTRY_ARG="$2" ;;
        --state-file) STATE_FILE="$2" ;;
        --events-file) EVENTS_FILE="$2" ;;
        --lock-dir) LOCK_DIR="$2" ;;
        --stale-seconds) STALE_SECONDS="$2" ;;
        --timeout) ENTRY_TIMEOUT="$2" ;;
        --log-file) LOG_FILE="$2" ;;
      esac
      shift 2 ;;
    *) die_usage "unknown argument: $1" ;;
  esac
done
is_posint "$STALE_SECONDS" || die_usage "stale seconds must be an integer >= 1 (got '$STALE_SECONDS')"
is_posint "$ENTRY_TIMEOUT" || die_usage "timeout must be an integer >= 1 (got '$ENTRY_TIMEOUT')"
case "$KILL_GRACE" in ''|*[!0-9.]*|*.*.*|.|*.) KILL_GRACE=2 ;; esac

command -v jq >/dev/null 2>&1 || die 3 "jq is not installed"
for _h in "$JOBS_ENTRY" "$VALIDATOR" "$EVENTS_APPEND" "$RESOLVE_ROOT"; do
  [ -f "$_h" ] || die 3 "helper script not found: $_h"
done

# --- paths ---------------------------------------------------------------------------------------------------------

if [ -z "$STATE_FILE" ]; then
  _data="$(bash "$RESOLVE_ROOT" get data 2>/dev/null)" || _data=""
  [ -n "$_data" ] || die 4 "cannot resolve the data directory (resolve-root.sh get data failed); pass --state-file"
  STATE_FILE="$_data/jobs-state.json"
fi
DATA_DIR="$(dirname -- "$STATE_FILE")"
[ -n "$LOCK_DIR" ] || LOCK_DIR="$DATA_DIR/jobs-tick.lock.d"
LOCK_PID_FILE="$LOCK_DIR/pid"

resolve_registry() {
  local reg
  if [ -n "$REGISTRY_ARG" ]; then
    reg="$(bash "$JOBS_ENTRY" --registry "$REGISTRY_ARG" path 2>/dev/null)" || return 1
  else
    reg="$(bash "$JOBS_ENTRY" path 2>/dev/null)" || return 1
  fi
  [ -n "$reg" ] || return 1
  printf '%s' "$reg"
}

# --- event ---------------------------------------------------------------------------------------------------------

EVENT_RC=0
# append_event JSON : exactly one call per tick. A failure is reported, never fatal to the tick itself.
append_event() {
  local rc
  if [ -n "$EVENTS_FILE" ]; then
    bash "$EVENTS_APPEND" --file "$EVENTS_FILE" "$1" >/dev/null
  else
    bash "$EVENTS_APPEND" "$1" >/dev/null
  fi
  rc=$?
  if [ "$rc" -ne 0 ]; then
    printf '%s: could not append the jobs_tick event (events-append.sh exit %s)\n' "$SELF" "$rc" >&2
    EVENT_RC=6
  fi
}

# skip_event REASON REGISTRY [ERRORS_JSON] [EXTRA_JSON_OBJECT]
skip_event() {
  local errors="${3:-[]}" extra="${4:-}"
  [ -n "$extra" ] || extra='{}'
  jq -nc --arg reason "$1" --arg reg "$2" --arg date "$(now_utc)" \
    --argjson errors "$errors" --argjson extra "$extra" \
    '{event: "jobs_tick", agent: "jobs-tick", date: $date, registry: $reg, skipped: $reason, state_reset: null,
      entries: 0, due: [], ran: [], failed: [], not_run: [], pruned: [], results: [], errors: $errors} + $extra'
}

# --- lock (non-blocking) -------------------------------------------------------------------------------------------

LOCK_HELD=0

lock_age_seconds() {
  local mtime now
  mtime="$(stat -c %Y "$LOCK_DIR" 2>/dev/null || stat -f %m "$LOCK_DIR" 2>/dev/null)" || return 1
  now="$(now_epoch)"
  case "$mtime" in ''|*[!0-9]*) return 1 ;; esac
  case "$now" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' $(( now - mtime ))
}

try_mkdir_claim() {
  if mkdir "$LOCK_DIR" 2>/dev/null; then
    # mkdir's exit status is not proof of ownership (see with-lock.sh): claim with an O_EXCL create.
    if ( set -C; echo "$$" > "$LOCK_PID_FILE" ) 2>/dev/null; then
      LOCK_HELD=1
      return 0
    fi
  fi
  return 1
}

LOCK_AGE=""
# acquire_lock: 0 acquired, 1 held and fresh (LOCK_AGE set when known). Never waits.
acquire_lock() {
  try_mkdir_claim && return 0
  LOCK_AGE="$(lock_age_seconds)" || LOCK_AGE=""
  if [ -n "$LOCK_AGE" ] && [ "$LOCK_AGE" -ge "$STALE_SECONDS" ]; then
    printf '%s: reclaiming stale lock %s (age %ss >= %ss)\n' "$SELF" "$LOCK_DIR" "$LOCK_AGE" "$STALE_SECONDS" >&2
    rm -rf "$LOCK_DIR" 2>/dev/null
    try_mkdir_claim && return 0
    LOCK_AGE=""
  fi
  return 1
}

release_lock() {
  [ "$LOCK_HELD" = 1 ] || return 0
  LOCK_HELD=0
  # only remove a lock that still names this process (a reclaimed lock belongs to someone else now)
  if [ "$(cat "$LOCK_PID_FILE" 2>/dev/null)" = "$$" ]; then
    rm -rf "$LOCK_DIR" 2>/dev/null
  fi
}

# --- run one due entry (E107_S02_T02) ------------------------------------------------------------------------------

WF_DIR="$SCRIPT_DIR/workflow"
RESOLVE_COMPUTE="$WF_DIR/resolve-compute-command.sh"
LOAD_WORKFLOWS="$WF_DIR/load-workflows.sh"
RUN_STATE="$WF_DIR/run-state.sh"
NEXT_STEP="$WF_DIR/next-step.sh"

RESULT_STATUS=""
RESULT_EXIT=""
RESULT_MS=0
RESULT_NOTE=""

PROJECT_ROOT=""     # resolved once, on the first due entry
ENTRY_TMP=""        # per-entry temp dir (timeout flag, workflow run id); removed after the entry and on exit
CHILD_PID=""        # leader of the running entry's process group (empty when nothing is running)
WATCHER_PID=""      # leader of the watcher's process group
T0_MS=0
LOG_READY=0

now_ms() {
  if [ -z "${HAVE_HIRES:-}" ]; then
    if command -v perl >/dev/null 2>&1 && perl -MTime::HiRes -e 1 >/dev/null 2>&1; then HAVE_HIRES=1; else HAVE_HIRES=0; fi
  fi
  if [ "$HAVE_HIRES" = 1 ]; then
    perl -MTime::HiRes=time -e 'printf "%d", time() * 1000'
  else
    printf '%s' $(( $(now_epoch) * 1000 ))
  fi
}

# log_line TEXT... : append one line to the log (a no-op when the log could not be prepared).
log_line() { [ "$LOG_READY" = 1 ] || return 0; printf '%s\n' "$*" >> "$LOG_FILE" 2>/dev/null; return 0; }

# prepare_log : resolve the default path, create the directory. A failure is reported once; entries then run with their
# output discarded rather than not at all.
prepare_log() {
  [ "$LOG_READY" = 0 ] || return 0
  if [ -z "$LOG_FILE" ]; then
    local logs
    logs="$(bash "$RESOLVE_ROOT" get logs 2>/dev/null)" || logs=""
    [ -n "$logs" ] && LOG_FILE="$logs/jobs-tick.log"
  fi
  if [ -n "$LOG_FILE" ] && mkdir -p "$(dirname -- "$LOG_FILE")" 2>/dev/null && : >> "$LOG_FILE" 2>/dev/null; then
    LOG_READY=1
  else
    printf '%s: cannot prepare the log file "%s"; entry output is discarded\n' "$SELF" "$LOG_FILE" >&2
    LOG_FILE=/dev/null
    LOG_READY=2
  fi
}

# finish STATUS EXIT NOTE : record the result of run_entry, with the elapsed time since T0_MS.
finish() {
  local end
  RESULT_STATUS="$1"; RESULT_EXIT="$2"; RESULT_NOTE="$3"
  end="$(now_ms)"
  case "$end" in ''|*[!0-9]*) end="$T0_MS" ;; esac
  RESULT_MS=$(( end - T0_MS ))
  [ "$RESULT_MS" -ge 0 ] || RESULT_MS=0
  log_line "--- $RESULT_STATUS exit=${RESULT_EXIT:-none} ${RESULT_MS} ms${RESULT_NOTE:+ ($RESULT_NOTE)} ---"
  return 0
}

# descendants_of PID : every descendant pid, one per line (from one ps snapshot).
descendants_of() {
  ps -A -o pid= -o ppid= 2>/dev/null | awk -v root="$1" '
    { kids[$2] = kids[$2] " " $1 }
    END {
      n = 1; q[1] = root
      for (i = 1; i <= n; i++) {
        m = split(kids[q[i]], a, " ")
        for (j = 1; j <= m; j++) { q[++n] = a[j]; print a[j] }
      }
    }'
}

# signal_tree SIGNAL PGID "DESCENDANT PIDS" : the whole group, then every listed descendant.
signal_tree() {
  local d
  kill -s "$1" -- "-$2" 2>/dev/null
  kill -s "$1" "$2" 2>/dev/null
  for d in $3; do kill -s "$1" "$d" 2>/dev/null; done
  return 0
}

# kill_running : stop whatever entry is running (the tick got INT or TERM, or is exiting), watcher included.
kill_running() {
  local tree
  if [ -n "$WATCHER_PID" ]; then
    kill -s KILL -- "-$WATCHER_PID" 2>/dev/null
    kill -s KILL "$WATCHER_PID" 2>/dev/null
    WATCHER_PID=""
  fi
  if [ -n "$CHILD_PID" ]; then
    tree="$(descendants_of "$CHILD_PID")"
    signal_tree TERM "$CHILD_PID" "$tree"
    sleep "$KILL_GRACE"
    signal_tree KILL "$CHILD_PID" "$tree"
    CHILD_PID=""
  fi
  if [ -n "$ENTRY_TMP" ]; then rm -rf "$ENTRY_TMP" 2>/dev/null; ENTRY_TMP=""; fi
  return 0
}

cleanup_exit() { kill_running; release_lock; }

# entry_gate ID KIND REF : the run-time check (see the header). Returns 0 to run. Otherwise it has recorded the result
# with finish() and returns 1.
entry_gate() {
  local id="$1" kind="$2" ref="$3" cur cur_kind cur_ref def rc bad nsteps
  case "$kind" in
    script|workflow) ;;
    *) finish refused "" "kind \"$kind\" is not allowed (only script and workflow run unattended)"; return 1 ;;
  esac
  cur="$(jq -c --arg id "$id" '[.entries[]? | select(.id == $id)] | first // null' "$REGISTRY" 2>/dev/null)" \
    || { finish refused "" "the registry could not be read at run time"; return 1; }
  if [ -z "$cur" ] || [ "$cur" = "null" ]; then
    finish refused "" "the entry is no longer in the registry (changed after the tick started)"; return 1
  fi
  cur_kind="$(printf '%s' "$cur" | jq -r '.kind // "" | if type == "string" then . else "" end')"
  cur_ref="$(printf '%s' "$cur" | jq -r '.ref // "" | if type == "string" then . else "" end')"
  case "$cur_kind" in
    script|workflow) ;;
    *) finish refused "" "kind \"$cur_kind\" is not allowed (the registry changed after the tick started)"; return 1 ;;
  esac
  if [ "$cur_kind" != "$kind" ] || [ "$cur_ref" != "$ref" ]; then
    finish refused "" "the entry changed after the tick started (planned $kind $ref, registry now $cur_kind $cur_ref)"; return 1
  fi
  if [ "$kind" = workflow ]; then
    def="$(cd "$PROJECT_ROOT" 2>/dev/null && bash "$LOAD_WORKFLOWS" lookup "$ref" 2>/dev/null)"; rc=$?
    if [ "$rc" -ne 0 ] || [ -z "$def" ]; then
      finish missing "" "workflow \"$ref\" was not found or is invalid (load-workflows.sh lookup exit $rc)"; return 1
    fi
    nsteps="$(printf '%s' "$def" | jq -r '(.steps // []) | if type == "array" then length else 0 end' 2>/dev/null)"
    if [ "${nsteps:-0}" -eq 0 ]; then
      finish refused "" "workflow \"$ref\" has no steps"; return 1
    fi
    bad="$(printf '%s' "$def" | jq -r '[.steps[] | select((type != "object") or .type != "compute") | (if type == "object" then (.id // "?") + ":" + ((.type // "null") | tostring) else "?" end)] | join(", ")' 2>/dev/null)"
    if [ -n "$bad" ]; then
      finish refused "" "workflow \"$ref\" has non-compute steps ($bad); only compute steps run with no model and no user"; return 1
    fi
  fi
  return 0
}

# drive_workflow ID : run a compute-only workflow to the end (the body of a workflow child; its exit code is the result).
drive_workflow() {
  local rid out sig n=0 note
  rid="$(bash "$RUN_STATE" start "$1")" || { echo "run-state.sh start failed for workflow $1"; return 1; }
  printf '%s\n' "$rid" > "$ENTRY_TMP/run_id"
  echo "workflow run $rid"
  while [ "$n" -lt 100 ]; do
    n=$((n + 1))
    out="$(bash "$NEXT_STEP" "$rid")" || { echo "next-step.sh failed"; return 1; }
    sig="$(printf '%s' "$out" | jq -r '.signal // "none"' 2>/dev/null)"
    case "$sig" in
      complete) echo "workflow $1 complete"; return 0 ;;
      halted)
        note="$(printf '%s' "$out" | jq -r '"step " + (.step_id // "?" | tostring) + ": " + (.payload.note // "" | tostring)' 2>/dev/null)"
        echo "workflow $1 halted ($note)"; return 1 ;;
      *)
        echo "workflow $1 needs an agent or a person (signal $sig); cancelling run $rid"
        bash "$RUN_STATE" cancel "$rid" >/dev/null 2>&1
        return 3 ;;
    esac
  done
  echo "workflow $1 did not finish within 100 next-step calls; cancelling run $rid"
  bash "$RUN_STATE" cancel "$rid" >/dev/null 2>&1
  return 3
}

# run_entry ID KIND REF : sets RESULT_STATUS, RESULT_EXIT, RESULT_MS, RESULT_NOTE. Never exits the script.
run_entry() {
  local id="$1" kind="$2" ref="$3" target="" msg rc flag tree rid
  T0_MS="$(now_ms)"; case "$T0_MS" in ''|*[!0-9]*) T0_MS=0 ;; esac
  RESULT_STATUS="not-run"; RESULT_EXIT=""; RESULT_MS=0; RESULT_NOTE=""
  prepare_log
  log_line "=== $(now_utc) $id ($kind $ref) ==="

  if [ -z "$PROJECT_ROOT" ]; then
    PROJECT_ROOT="$(bash "$RESOLVE_ROOT" root 2>/dev/null)" || PROJECT_ROOT=""
  fi
  if [ -z "$PROJECT_ROOT" ] || [ ! -d "$PROJECT_ROOT" ]; then
    finish refused "" "the project root could not be resolved"; return 0
  fi

  entry_gate "$id" "$kind" "$ref" || return 0

  if [ "$kind" = script ]; then
    msg="$(cd "$PROJECT_ROOT" && bash "$RESOLVE_COMPUTE" "$ref" 2>&1)"; rc=$?
    if [ "$rc" -ne 0 ] || [ -z "$msg" ]; then
      msg="$(printf '%s' "$msg" | head -n 1 | sed 's/^Error: //')"
      case "$msg" in
        *"does not exist"*) finish missing "" "${msg:-script not found}" ;;
        *) finish refused "" "${msg:-the script was rejected} (resolve-compute-command.sh exit $rc)" ;;
      esac
      return 0
    fi
    target="$msg"
  else
    target="$ref"
  fi

  ENTRY_TMP="$(mktemp -d "${TMPDIR:-/tmp}/jobs-tick-run.XXXXXX" 2>/dev/null)" || ENTRY_TMP=""
  if [ -z "$ENTRY_TMP" ]; then finish refused "" "could not create a temporary directory"; return 0; fi
  flag="$ENTRY_TMP/timed_out"

  # The child: own process group (set -m), stdin /dev/null, output to the log. The subshell drops the parent's traps.
  set -m
  if [ "$kind" = script ]; then
    ( trap - EXIT INT TERM; cd "$PROJECT_ROOT" 2>/dev/null || exit 126; exec "$target" ) </dev/null >>"$LOG_FILE" 2>&1 &
  else
    ( trap - EXIT INT TERM; cd "$PROJECT_ROOT" 2>/dev/null || exit 126; drive_workflow "$target" ) </dev/null >>"$LOG_FILE" 2>&1 &
  fi
  CHILD_PID=$!
  # The watcher: also a group of its own, so it can be killed whole when the child finishes first.
  (
    trap - EXIT INT TERM
    sleep "$ENTRY_TIMEOUT"
    # The parent kills this group when the entry finishes first; a `sleep` that dies that way must not look like an
    # expired timeout (this subshell can outlive its sleep by a moment). The entry's pid is gone by then.
    kill -0 "$CHILD_PID" 2>/dev/null || exit 0
    : > "$flag"
    tree="$(descendants_of "$CHILD_PID")"
    printf '%s\n' "$tree" > "$ENTRY_TMP/tree"
    signal_tree TERM "$CHILD_PID" "$tree"
    sleep "$KILL_GRACE"
    signal_tree KILL "$CHILD_PID" "$tree"
  ) </dev/null >/dev/null 2>&1 &
  WATCHER_PID=$!
  set +m

  wait "$CHILD_PID" 2>/dev/null; rc=$?

  kill -s KILL -- "-$WATCHER_PID" 2>/dev/null; kill -s KILL "$WATCHER_PID" 2>/dev/null
  wait "$WATCHER_PID" 2>/dev/null
  WATCHER_PID=""
  # The group's last SIGKILL: leftovers of the entry's group (background jobs it left behind). When the watcher fired,
  # its descendant snapshot gets the SIGKILL too (the watcher was stopped above, possibly before its own SIGKILL phase).
  tree=""
  if [ -e "$flag" ] && [ -r "$ENTRY_TMP/tree" ]; then tree="$(tr '\n' ' ' < "$ENTRY_TMP/tree")"; fi
  signal_tree KILL "$CHILD_PID" "$tree"

  # A fired watcher means the timeout expired, whatever the status says: a leader that was in the middle of `wait`
  # can swallow the SIGTERM and fall through with 0 once its children are gone.
  if [ -e "$flag" ]; then
    if [ "$kind" = workflow ] && [ -s "$ENTRY_TMP/run_id" ]; then
      rid="$(head -n 1 "$ENTRY_TMP/run_id")"
      bash "$RUN_STATE" cancel "$rid" </dev/null >>"$LOG_FILE" 2>&1
    fi
    CHILD_PID=""; rm -rf "$ENTRY_TMP" 2>/dev/null; ENTRY_TMP=""
    finish timeout "$rc" "timed out after ${ENTRY_TIMEOUT}s; process group terminated"
    return 0
  fi
  CHILD_PID=""; rm -rf "$ENTRY_TMP" 2>/dev/null; ENTRY_TMP=""
  if [ "$rc" -eq 0 ]; then finish ok 0 ""; else finish failed "$rc" "exited with code $rc"; fi
  return 0
}

# --- state ---------------------------------------------------------------------------------------------------------

STATE_RESET=""
# load_state : prints the state as one JSON object (empty entries when missing or unusable); sets STATE_RESET.
# Called without command substitution so STATE_RESET survives.
load_state() {
  STATE_RESET=""
  STATE_JSON='{"state_version":1,"entries":{}}'
  [ -e "$STATE_FILE" ] || return 0
  if jq -e 'type == "object" and .state_version == 1 and (.entries | type) == "object"' "$STATE_FILE" >/dev/null 2>&1; then
    STATE_JSON="$(jq -c . "$STATE_FILE")"
  else
    STATE_RESET="unparseable"
  fi
}

# Plan: increment every registered entry's counter, mark due ones, list pruned ids.
PLAN_JQ='
  def cnt: if type == "number" and . >= 0 and (. | floor) == . then . else 0 end;
  ($state.entries) as $st
  | {
      entries: [ .entries[] | {id, kind, ref, every_n,
                 count: ((($st[.id].count? // 0) | cnt) + 1)}
               | . + {due: (.count >= .every_n)} ],
      pruned: [ $st | keys[] | select(. as $k | ($reg_ids | index($k)) == null) ]
    }'

make_plan() { # $1 registry file, $2 state json
  jq -c --argjson state "$2" --argjson reg_ids "$(jq -c '[.entries[].id]' "$1")" "$PLAN_JQ" "$1"
}

# --- main ----------------------------------------------------------------------------------------------------------

if [ "$DRY_RUN" = 0 ]; then
  mkdir -p "$DATA_DIR" 2>/dev/null || die 4 "cannot create the data directory: $DATA_DIR"
  trap cleanup_exit EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  if ! acquire_lock; then
    reg_for_event="$(resolve_registry)" || reg_for_event=""
    extra="$(jq -nc --arg age "${LOCK_AGE:-}" --arg dir "$LOCK_DIR" \
      '{lock_dir: $dir, lock_age_seconds: (if $age == "" then null else ($age | tonumber) end)}')"
    append_event "$(skip_event "tick-in-progress" "$reg_for_event" '[]' "$extra")"
    printf '%s: skipped, another tick holds %s\n' "$SELF" "$LOCK_DIR" >&2
    exit "$EVENT_RC"
  fi
fi

REGISTRY="$(resolve_registry)" || {
  if [ "$DRY_RUN" = 0 ]; then
    append_event "$(skip_event "invalid-registry" "" '["registry could not be resolved"]')"
  fi
  die 1 "the registry could not be resolved"
}

VAL_ERRORS="$(bash "$VALIDATOR" "$REGISTRY" 2>&1 >/dev/null)"
VAL_RC=$?
if [ "$VAL_RC" -ne 0 ]; then
  [ -z "$VAL_ERRORS" ] || printf '%s\n' "$VAL_ERRORS" >&2
  if [ "$VAL_RC" -eq 3 ]; then
    die 3 "validate-jobs.sh could not run (jq or a helper is missing)"
  fi
  if [ "$DRY_RUN" = 0 ]; then
    errs_json="$(printf '%s\n' "$VAL_ERRORS" | jq -Rsc '[split("\n")[] | select(length > 0)]')"
    append_event "$(skip_event "invalid-registry" "$REGISTRY" "$errs_json")"
  fi
  printf '%s: the registry is invalid: %s\n' "$SELF" "$REGISTRY" >&2
  exit 1
fi

load_state
PLAN="$(make_plan "$REGISTRY" "$STATE_JSON")" || die 1 "could not compute the tick plan from $REGISTRY"
TICK_MIN="$(jq -r '.tick_minutes' "$REGISTRY")"

if [ "$DRY_RUN" = 1 ]; then
  printf 'jobs-tick (dry run): registry %s, tick_minutes %s\n' "$REGISTRY" "$TICK_MIN"
  [ "$STATE_RESET" != "unparseable" ] || printf 'state file %s is unparseable: counters would start from zero\n' "$STATE_FILE"
  printf '%s' "$PLAN" | jq -r '.entries[]
    | (if .due then "would run" else "not due  " end)
      + "\t" + .id + "\t" + .kind + "\t" + .ref + "\t(count " + (.count | tostring) + "/" + (.every_n | tostring) + ")"'
  printf '%s' "$PLAN" | jq -r '.pruned[] | "would prune\t" + .'
  printf '%s' "$PLAN" | jq -r '"summary: " + ([.entries[] | select(.due)] | length | tostring) + " of "
    + (.entries | length | tostring) + " due; nothing was run, no counter advanced, no event written"'
  exit 0
fi

# Run every due entry one after the other (run_entry never exits and a failing entry never stops the next), collecting results.
RESULTS='[]'
DUE_ROWS="$(printf '%s' "$PLAN" | jq -r '.entries[] | select(.due) | [.id, .kind, .ref] | @tsv')"
if [ -n "$DUE_ROWS" ]; then
  while IFS="$(printf '\t')" read -r e_id e_kind e_ref; do
    [ -n "$e_id" ] || continue
    RESULT_STATUS="not-run"; RESULT_EXIT=""; RESULT_MS=0; RESULT_NOTE=""
    run_entry "$e_id" "$e_kind" "$e_ref"
    RESULTS="$(printf '%s' "$RESULTS" | jq -c --arg id "$e_id" --arg kind "$e_kind" --arg ref "$e_ref" \
      --arg status "$RESULT_STATUS" --arg ec "$RESULT_EXIT" --arg ms "${RESULT_MS:-0}" --arg note "$RESULT_NOTE" \
      '. + [{id: $id, kind: $kind, ref: $ref, status: $status,
             exit_code: (if $ec == "" then null else ($ec | tonumber) end),
             duration_ms: ($ms | tonumber), note: $note}]')"
  done <<< "$DUE_ROWS"
fi

NOW="$(now_utc)"
NEW_STATE="$(jq -nc --argjson plan "$PLAN" --argjson results "$RESULTS" --argjson old "$STATE_JSON" --arg now "$NOW" '
  def ran: . == "ok" or . == "failed" or . == "timeout";
  {state_version: 1,
   entries: ([ $plan.entries[] as $e
     | ([$results[] | select(.id == $e.id)] | first) as $r
     | {key: $e.id,
        value: (if $e.due
                then {count: 0,
                      last_run: (if ($r.status | ran) then $now else ($old.entries[$e.id].last_run? // null) end),
                      last_status: $r.status}
                else {count: $e.count,
                      last_run: ($old.entries[$e.id].last_run? // null),
                      last_status: ($old.entries[$e.id].last_status? // null)} end)} ] | from_entries)}')" \
  || die 1 "could not build the new state"

TMP_STATE="$STATE_FILE.tmp.$$"
if ! { printf '%s\n' "$NEW_STATE" | jq . > "$TMP_STATE" && mv -f "$TMP_STATE" "$STATE_FILE"; } 2>/dev/null; then
  rm -f "$TMP_STATE" 2>/dev/null
  die 5 "could not write the state file: $STATE_FILE"
fi

EVENT="$(jq -nc --argjson plan "$PLAN" --argjson results "$RESULTS" --arg reg "$REGISTRY" --arg date "$NOW" \
  --arg reset "$STATE_RESET" --arg state "$STATE_FILE" '
  {event: "jobs_tick", agent: "jobs-tick", date: $date, registry: $reg, state_file: $state, skipped: null,
   state_reset: (if $reset == "" then null else $reset end),
   entries: ($plan.entries | length),
   due: [$plan.entries[] | select(.due) | .id],
   ran: [$results[] | select(.status == "ok") | .id],
   failed: [$results[] | select(.status == "failed" or .status == "timeout" or .status == "refused" or .status == "missing") | .id],
   not_run: [$results[] | select(.status == "not-run") | .id],
   pruned: $plan.pruned,
   results: $results}')"
append_event "$EVENT"
exit "$EVENT_RC"
