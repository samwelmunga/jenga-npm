#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# skills/j-reap/scripts/reap.sh - end the processes a finished task left behind (E44_S12_T02, E44_S13_T02)
#
# The entry point of j.reap. It runs classify.sh (E44_S12_T01), prints what would be reaped and what is retained,
# and ONLY in the explicit --reap mode terminates the `reapable` set. This mirrors j.tidy's report-then-reclaim
# shape. (j.tidy's own scripts/reap.sh reclaims worktrees and is unrelated to this file.)
#
# TWO MODES, one termination ladder. The task mode (positional <task_id>) takes its candidates from classify.sh,
# rooted in the task's worktree. The scratchpad mode (--scratchpad, E44_S13_T02) takes them from scratchpad-loops.sh
# (E44_S13_T01): forgotten `until ...; do sleep N; done` loops started from a session scratchpad, which no task
# worktree contains. In the scratchpad mode the candidate set comes ONLY from scratchpad-loops.sh; this script does
# no process-table scan of its own for discovery (it uses `ps -p <pid>` lookups of known pids, as the task mode does).
#
# ---------------------------------------------------------------------------
# USAGE
# ---------------------------------------------------------------------------
#   reap.sh <task_id> [--reap] [--json] [--grace <seconds>] [--include-failed] [--harness-tasks <file>]
#                     [--caller <name>]
#   reap.sh --scratchpad [--reap] [--json] [--grace <seconds>] [--caller <name>] [--min-age <seconds>]
#                        [--own-scratchpad <path>] [--scratchpad-root <dir>] [--project-dir <dir>]
#   reap.sh -h | --help          print this usage on stdout, exit 0
#
#   <task_id>             a board task id, E##_S##_T##
#   --scratchpad          the scratchpad mode (see SCRATCHPAD MODE below). Mutually exclusive with <task_id>:
#                         giving both, or neither, is a usage error (exit 2)
#   (no mode flag)        REPORT-ONLY: signals nothing, writes nothing (no event), exits 0. Prints `would reap`
#                         and `retained` with reasons.
#   --reap                terminate the reapable processes (ladder below) and append one `process_reap` event
#   --json                print one JSON object on stdout instead of the human report (for the SKILL and the
#                         close-task path); the exit code is the same
#   --grace <seconds>     how long to wait after SIGTERM before SIGKILL (default 5; 0 = SIGKILL at once;
#                         decimals allowed)
#   --include-failed      passed through to classify.sh unchanged (opts in Failed and Blocked tasks only)
#   --harness-tasks <f>   passed through to classify.sh unchanged; the matching entries are printed as a
#                         separate host-side block and are NEVER signalled here (a bash script cannot call the
#                         harness TaskStop tool; the host session ends them)
#   --caller <name>       the `agent` value of the event (default: $JENGA_REAP_CALLER, else "j.reap")
#
# ---------------------------------------------------------------------------
# SCRATCHPAD MODE (--scratchpad)
# ---------------------------------------------------------------------------
# Report-only by default, exactly like the task mode; --reap is the explicit signalling mode. These flags are
# forwarded to scratchpad-loops.sh UNCHANGED (only the ones given; its own defaults apply otherwise, and a bad value
# is its usage error, exit 2, propagated):
#   --min-age <seconds>        minimum age of a reapable loop (classifier default 600)
#   --own-scratchpad <path>    the invoker's own session scratchpad (a loop under it is the invoker's to end)
#   --scratchpad-root <dir>    the directory holding <project-slug>/<session-id>/scratchpad trees. Without it the
#                              classifier scans every existing one of /private/tmp/claude-<uid>, /tmp/claude-<uid> and
#                              ${TMPDIR%/}/claude-<uid> (a directory reached through two spellings is scanned once, and a
#                              loop named by either spelling is found); the flag replaces that list (E44_S15_T02)
#   --project-dir <dir>        the project whose scratchpad tree is scanned
# The classifier's pgrep model (how the local pgrep treats a loop's own shell: bsd/macOS skips ancestors, procps/Linux
# only itself) is not a flag here: it is read from the environment, JENGA_PGREP_MODEL=bsd|procps|auto (default auto,
# measured by the classifier). Both the classification and the final re-classification before a signal see the same value.
# The flags above are rejected with exit 2 when --scratchpad is not given, and --include-failed and
# --harness-tasks are rejected with exit 2 when it is (neither is meaningful there; nothing is silently ignored).
#
# The candidate set is scratchpad-loops.sh's `candidates`; only pids it classifies `reapable` are ever signalled, and
# the ladder below applies unchanged. Blind: when scratchpad-loops.sh exits 4 nothing is signalled, the report says
# liveness/ancestry could not be determined (never "clean"), and this script exits 4 (the task mode's blind code).
#
# Own-process rows (decision on the E44_S13_T01 rapport): with --own-scratchpad the classifier lists the invoker's own
# processes (this script, its command-substitution subshells) as `retained` with the reason `not-wait-loop-shape`,
# not `own-session`. In this mode a retained row is DROPPED from the report and the event when its reason is
# `not-wait-loop-shape` and its pid is this process, an ancestor, in this process's process group or session, or no
# longer alive when the row is read (a subshell that has exited). A row with any other reason (`own-session`,
# `live-owner`, `too-young`, a live non-loop process) is never dropped. Dropping only removes noise: it can never
# make a pid signalable, and the signal-time own-session guard below still applies to every target.
#
# ---------------------------------------------------------------------------
# TERMINATION LADDER (--reap, both modes)
# ---------------------------------------------------------------------------
#   1. classify.sh (scratchpad mode: scratchpad-loops.sh) is run again immediately before the first signal. Only a pid that is `reapable` in BOTH runs is
#      a target. A pid that has exited meanwhile is `already-gone`; one that is alive but no longer reapable is
#      retained (reason from the second run, else `no-longer-reapable`).
#   2. Immediately before EACH signal (SIGTERM and again SIGKILL) a pid must still exist (a zombie counts as
#      gone), still have the start time recorded at the re-check (a different start time means the pid was
#      reused), and must not be own-session. Anything else is skipped and never signalled.
#   3. own-session: this process, any ancestor of it, and any pid in this process's process group or session. The
#      group/session rule protects a pipeline partner of the invoker (for example the `jq` in `reap.sh ... | jq`),
#      which classify.sh cannot see as an ancestor or descendant. A session id of 0 or unavailable (macOS `ps`
#      reports 0 for every process) is ignored; the process-group rule always applies. Reported retained with the
#      reason `own-session`.
#   4. SIGTERM to every target, wait up to the grace period (polling every 0.2 s), SIGKILL only to the survivors.
#   5. Each pid is then read back, never assumed: gone is `terminated`, still there is `survived`. A pid that was
#      gone before any signal, and a pid classify.sh itself reported `already-gone`, is `already_gone`: nothing
#      to reap.
#
# BLIND CASE. When the classifier exits 4 (liveness could not be determined), nothing is signalled in either mode,
# the report says that liveness could not be determined (never "clean"), and the exit status is 4. In --reap mode
# the event is still written, with `blind: true` and empty lists.
#
# EVENT. Every --reap run that classified (including a blind one and one that finds nothing) appends exactly one
# line through scripts/events-append.sh, never by writing the log directly:
#   {"event": "process_reap", "agent": "<caller>", "task_id": "...", "mode": "task", "terminated": [pid...],
#    "already_gone": [pid...], "survived": [pid...], "retained": [{"pid": n, "reason": "..."}],
#    "blind": false, "date": "<ISO 8601 UTC>"}
# `mode` is "task" or "scratchpad". In the scratchpad mode `task_id` is null and one more field is present,
# `scratchpad_sessions`: the unique session ids (from the loops' scratchpad paths) of every pid listed in
# terminated, already_gone, survived or retained, [] when blind or nothing was found. Everything else is as in the
# task mode (`retained` carries only pid and reason). One event per --reap run in either mode.
# Report-only runs write no event. A usage or tooling failure (exit 2, 3 from classify) writes none: no run
# happened.
#
# ---------------------------------------------------------------------------
# STALLED-LOOP NOTICE AND EVENT (scratchpad mode, E44_S14_T02)
# ---------------------------------------------------------------------------
# A loop whose basis is `self-matching-wait` (E44_S14_T01: a live session's wait loop proven stalled, because the
# `! pgrep -f` pattern it waits on is carried only by its own command line and by other wait loops holding the same
# pattern) is ended by the same ladder as every other reapable loop. Because it may belong to a LIVE session, each such
# kill is also made visible. For every one of these loops that --reap ended (read back as `terminated`; a survivor and
# an already-gone pid get none):
#   * one NOTICE line in the report, always starting with the fixed prefix `STALLED-LOOP-REAPED` so the host session
#     can match it:
#       STALLED-LOOP-REAPED pid=<pid> session=<id> signal=<TERM|KILL> pattern=<JSON array> evidence=<JSON string>
#       ended because the condition was already true except for matching itself (its own command line, and other
#       wait loops that carry the same pattern and hold each other)
#     (printed as one line; pattern and evidence are JSON, so the line never breaks and control characters are escaped).
#     The host session reads these lines and TELLS THE USER what was ended and why.
#   * one `scratchpad_loop_stalled_reaped` event, appended through scripts/events-append.sh exactly like `process_reap`
#     (never by writing the log directly), in addition to that run's one `process_reap` event:
#       {"event": "scratchpad_loop_stalled_reaped", "agent": "<caller>", "session_id": "<scratchpad session id>",
#        "pid": n, "awaited_pattern": ["<pgrep pattern>", ...], "evidence": "<text>", "signal": "TERM"|"KILL",
#        "date": "<ISO 8601 UTC>"}
# Several loops of one stalled group give one notice and one event each. The stalled set is read ONLY from the final
# re-classification run immediately before the first signal; nothing here widens who is signalled. Report-only mode
# writes no notice and no event: it lists the loop under `would reap` with its basis, pattern and evidence.
# In --json the notice lines are `notices` and the records `stalled_loops_reaped` (scratchpad scope only).
#
# ---------------------------------------------------------------------------
# --json OUTPUT (one compact object)
# ---------------------------------------------------------------------------
#   {"task_id", "mode": "report"|"reap", "scope": "task"|"scratchpad", "worktree", "status", "blind",
#    "would_reap": [{pid, command}], "retained": [{pid, command, reason}],
#    "processes": [{pid, command, outcome: terminated|already-gone|survived, signal: TERM|KILL|null}],
#    "terminated": [pid], "already_gone": [pid], "survived": [pid], "host_side": [{id, description}], "exit": n}
#   `would_reap` is the first classification. `processes`, `terminated`, `survived` are empty in report mode.
#   (Here `mode` is the run kind, kept as it always was; the event's `mode` is the `scope` field.) In the
#   scratchpad scope `task_id`, `worktree` and `status` are null, `would_reap`, `retained` and `processes` entries
#   also carry `session_id`, and `scratchpad_sessions`, `scratchpad_root`, `scratchpad_roots` (every scanned root) and
#   `min_age_seconds` are added. A scratchpad
#   `would_reap` entry also carries `basis`, `awaited_pattern` and `evidence` (null where a loop has none), and
#   `notices` and `stalled_loops_reaped` are added (see STALLED-LOOP NOTICE AND EVENT above).
#
# ---------------------------------------------------------------------------
# EXIT CODES
# ---------------------------------------------------------------------------
#   0  ok: report-only finished, or every targeted process is terminated or already gone
#   1  a process survived the full ladder (wins over a failed event append)
#   2  usage error (also propagated from classify.sh)
#   3  tooling error (jq or ps missing, the classifier failing, the event could not be appended)
#   4  blind: liveness could not be determined, nothing was signalled (both modes)
#
# ---------------------------------------------------------------------------
# TEST SEAMS (never set in normal operation)
# ---------------------------------------------------------------------------
#   JENGA_CLASSIFY_SCRIPT      path to classify.sh, so a test can stub the classification (it is run twice in
#                              --reap mode, so a stub can change its answer between the runs)
#   JENGA_SCRATCHPAD_LOOPS_SCRIPT   the same for scratchpad-loops.sh in the scratchpad mode
#   JENGA_REAP_EVENTS_FILE     event log to append to instead of the project's events.json
#   JENGA_PGREP_MODEL, JENGA_SCRATCHPAD_ROOT_CANDIDATES   read by scratchpad-loops.sh (see its header); inherited as given
#   JENGA_LIVENESS_SCRIPT, JENGA_PROJECT_ROOT, JENGA_REAP_NOW_EPOCH   read by classify.sh; exported as given
#
# Compatible with macOS bash 3.2 and bash 4+/5, BSD and GNU userland (no associative arrays, mapfile, readlink -f, sed -i,
# GNU date or stat; `ps -o <key>=` keys and `date -u +%Y-%m-%dT%H:%M:%SZ` are the same on both).
# ---------------------------------------------------------------------------

set -u

SELF="reap.sh"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
TAB="$(printf '\t')"

usage() {
  printf '%s\n' \
    "Usage: $SELF <task_id> [--reap] [--json] [--grace <seconds>] [--include-failed] [--harness-tasks <file>] [--caller <name>]" \
    "       $SELF --scratchpad [--reap] [--json] [--grace <seconds>] [--caller <name>] [--min-age <seconds>]" \
    "                          [--own-scratchpad <path>] [--scratchpad-root <dir>] [--project-dir <dir>]" \
    "         (default scratchpad root: every existing /private/tmp/claude-<uid>, /tmp/claude-<uid>, \${TMPDIR}/claude-<uid>)" \
    "       $SELF -h | --help" \
    "" \
    "Report (default) or end (--reap) the processes a finished task left in its worktree, or (--scratchpad)" \
    "the forgotten wait loops left running from a session scratchpad. <task_id> and --scratchpad are exclusive." \
    "Report-only signals nothing. See the header of this script for the ladder, output and exit codes."
}

die() { # die <code> <message>
  printf '%s: %s\n' "$SELF" "$2" >&2
  exit "$1"
}

# --- arguments ---------------------------------------------------------------------------------------------
TASK_ID=""
DO_REAP=0
AS_JSON=0
GRACE="5"
CALLER="${JENGA_REAP_CALLER:-j.reap}"
PASS=()
SCRATCHPAD=0
GOT_INCLUDE_FAILED=0
GOT_HARNESS=0
SP_PASS=()     # --min-age / --own-scratchpad / --scratchpad-root / --project-dir, forwarded unchanged
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --reap) DO_REAP=1; shift ;;
    --json) AS_JSON=1; shift ;;
    --grace)
      [ "$#" -ge 2 ] || die 2 "--grace needs a number of seconds"
      GRACE="$2"; shift 2 ;;
    --grace=*) GRACE="${1#--grace=}"; shift ;;
    --scratchpad) SCRATCHPAD=1; shift ;;
    --min-age|--own-scratchpad|--scratchpad-root|--project-dir)
      [ "$#" -ge 2 ] || die 2 "$1 needs an argument"
      SP_PASS+=("$1" "$2"); shift 2 ;;
    --min-age=*|--own-scratchpad=*|--scratchpad-root=*|--project-dir=*) SP_PASS+=("${1%%=*}" "${1#*=}"); shift ;;
    --include-failed) GOT_INCLUDE_FAILED=1; PASS+=("--include-failed"); shift ;;
    --harness-tasks)
      [ "$#" -ge 2 ] || die 2 "--harness-tasks needs a file argument"
      GOT_HARNESS=1; PASS+=("--harness-tasks" "$2"); shift 2 ;;
    --harness-tasks=*) GOT_HARNESS=1; PASS+=("--harness-tasks" "${1#--harness-tasks=}"); shift ;;
    --caller)
      [ "$#" -ge 2 ] || die 2 "--caller needs a name"
      CALLER="$2"; shift 2 ;;
    --caller=*) CALLER="${1#--caller=}"; shift ;;
    -*) usage >&2; die 2 "unknown option '$1'" ;;
    *)
      [ -z "$TASK_ID" ] || { usage >&2; die 2 "more than one task id given"; }
      TASK_ID="$1"; shift ;;
  esac
done
if [ "$SCRATCHPAD" -eq 1 ]; then
  [ -z "$TASK_ID" ] || { usage >&2; die 2 "--scratchpad and a task id are mutually exclusive"; }
  [ "$GOT_INCLUDE_FAILED" -eq 0 ] || die 2 "--include-failed is not meaningful with --scratchpad"
  [ "$GOT_HARNESS" -eq 0 ] || die 2 "--harness-tasks is not meaningful with --scratchpad"
else
  [ -n "$TASK_ID" ] || { usage >&2; die 2 "a task id (or --scratchpad) is required"; }
  [ "${#SP_PASS[@]}" -eq 0 ] || die 2 "${SP_PASS[0]} is only meaningful with --scratchpad"
  printf '%s' "$TASK_ID" | grep -Eq '^E[0-9]+_S[0-9]+_T[0-9]+$' || die 2 "'$TASK_ID' is not a task id (expected E##_S##_T##)"
fi
printf '%s' "$GRACE" | grep -Eq '^[0-9]+(\.[0-9]+)?$' || die 2 "--grace '$GRACE' is not a non-negative number of seconds"
[ -n "$CALLER" ] || die 2 "--caller must not be empty"

command -v jq >/dev/null 2>&1 || die 3 "jq is required"
command -v ps >/dev/null 2>&1 || die 3 "ps is required"

# --- locate classify.sh and the event appender -------------------------------------------------------------
# shellcheck source=/dev/null
if [ -f "$SCRIPT_DIR/../../index/scripts/package-root.sh" ]; then . "$SCRIPT_DIR/../../index/scripts/package-root.sh"; else jenga_package_root() { (cd "$1/../../.." && pwd); }; fi
PACKAGE_ROOT="$(jenga_package_root "$SCRIPT_DIR" 2>/dev/null)" || true
if [ -n "${JENGA_PROJECT_ROOT:-}" ]; then
  ROOT="$JENGA_PROJECT_ROOT"
elif [ -f "$PACKAGE_ROOT/scripts/resolve-root.sh" ]; then
  ROOT="$(bash "$PACKAGE_ROOT/scripts/resolve-root.sh" root 2>/dev/null)" || ROOT=""
else
  ROOT=""
fi
[ -n "$ROOT" ] || ROOT="$PWD"

if [ "$SCRATCHPAD" -eq 1 ]; then
  CLASSIFY="${JENGA_SCRATCHPAD_LOOPS_SCRIPT:-$SCRIPT_DIR/scratchpad-loops.sh}"
  [ -f "$CLASSIFY" ] || die 3 "scratchpad-loops.sh not found at '$CLASSIFY'"
else
  CLASSIFY="${JENGA_CLASSIFY_SCRIPT:-$SCRIPT_DIR/classify.sh}"
  [ -f "$CLASSIFY" ] || die 3 "classify.sh not found at '$CLASSIFY'"
fi

resolve_helper() { # resolve_helper <repo-relative path>; prints the first existing candidate
  local rel="$1" candidate
  for candidate in "$ROOT/$rel" "$PACKAGE_ROOT/$rel" "$PACKAGE_ROOT/node_modules/@jenga-ai/agent/$rel"; do
    if [ -f "$candidate" ]; then printf '%s' "$candidate"; return 0; fi
  done
  return 0
}

# --- classification ----------------------------------------------------------------------------------------
C_OUT=""
C_RC=0
classify_run() { # sets C_OUT and C_RC; classify.sh's own stderr message (blind case) passes through
  if [ "$SCRATCHPAD" -eq 1 ]; then
    C_OUT="$(bash "$CLASSIFY" ${SP_PASS[@]+"${SP_PASS[@]}"})"
  else
    C_OUT="$(bash "$CLASSIFY" "$TASK_ID" ${PASS[@]+"${PASS[@]}"})"
  fi
  C_RC=$?
  case "$C_RC" in
    0|4) printf '%s' "$C_OUT" | jq -e '.candidates | type == "array"' >/dev/null 2>&1 \
           || die 3 "$(basename "$CLASSIFY") produced no usable classification (exit $C_RC)" ;;
    2) exit 2 ;;
    *) die 3 "$(basename "$CLASSIFY") failed with exit $C_RC; nothing was signalled" ;;
  esac
}

# --- process helpers ---------------------------------------------------------------------------------------
alive() { # alive <pid>: exists and is not a zombie (a killed child awaiting its parent still answers kill -0)
  local st
  st="$(ps -o stat= -p "$1" 2>/dev/null | tr -d ' ')"
  [ -n "$st" ] || return 1
  case "$st" in Z*) return 1 ;; esac
  return 0
}
start_of() { LC_ALL=C ps -o lstart= -p "$1" 2>/dev/null | sed -e 's/^ *//' -e 's/ *$//'; }
pgid_of() { ps -o pgid= -p "$1" 2>/dev/null | tr -d ' '; }
sid_of() { # the session id, or empty when this platform cannot say (macOS prints 0 for everything)
  local s
  s="$(ps -o sid= -p "$1" 2>/dev/null | tr -d ' ')"
  [ -n "$s" ] || s="$(ps -o sess= -p "$1" 2>/dev/null | tr -d ' ')"
  case "$s" in ''|0|*[!0-9]*) s="" ;; esac
  printf '%s' "$s"
}
ancestors_of() { # the pid and every ancestor up to (not including) 1, space separated
  local p="$1" i=0 out=""
  while [ -n "$p" ] && [ "$p" -gt 1 ] 2>/dev/null && [ "$i" -lt 64 ]; do
    out="$out $p"
    p="$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')"
    i=$((i + 1))
  done
  printf '%s ' "$out"
}

OWN_SET=""; OWN_PGID=""; OWN_SID=""
init_own() { # fails closed: without our own process group nothing may be signalled
  OWN_SET="$(ancestors_of "$$") $BASHPID $PPID "
  OWN_PGID="$(pgid_of "$$")"
  [ -n "$OWN_PGID" ] || die 3 "cannot determine this process's own process group; nothing was signalled"
  OWN_SID="$(sid_of "$$")"
}
own_pid() { # own_pid <pid>: true for this process, its ancestors, and anything in its process group or session
  local p s
  case " $OWN_SET " in *" $1 "*) return 0 ;; esac
  p="$(pgid_of "$1")"
  if [ -z "$p" ]; then alive "$1" && return 0; return 1; fi   # alive but unreadable: fail closed
  [ "$p" = "$OWN_PGID" ] && return 0
  if [ -n "$OWN_SID" ]; then
    s="$(sid_of "$1")"
    [ "$s" = "$OWN_SID" ] && return 0
  fi
  return 1
}
still_there() { # still_there <pid> <start>: the same process, not a reused pid
  alive "$1" && [ "$(start_of "$1")" = "$2" ]
}

# --- accumulators (compact JSON objects, one per line) -----------------------------------------------------
PROCS=""    # {pid, command, outcome, signal}
RETAINED="" # extra retained entries discovered while reaping
add_proc() { # add_proc <pid> <command> <outcome> <signal or empty>
  PROCS="${PROCS}$(jq -cn --argjson pid "$1" --arg c "$2" --arg o "$3" --arg s "$4" \
    '{pid: $pid, command: $c, outcome: $o, signal: (if $s == "" then null else $s end)}')
"
}
add_ret() { # add_ret <pid> <command> <reason>
  RETAINED="${RETAINED}$(jq -cn --argjson pid "$1" --arg c "$2" --arg r "$3" '{pid: $pid, command: $c, reason: $r}')
"
}

# --- first classification ----------------------------------------------------------------------------------
SESS_MAP='{}'   # pid -> scratchpad session id (scratchpad mode only)
sess_map_of() { printf '%s' "$1" | jq -c '[.candidates[] | {key: (.pid | tostring), value: .session_id}] | from_entries'; }
drop_own_noise() { # drop_own_noise <retained json array>: remove the invoker's own `not-wait-loop-shape` rows
  local keep="" pid reason cmd row
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    pid="$(printf '%s' "$row" | jq -r '.pid')"
    reason="$(printf '%s' "$row" | jq -r '.reason')"
    if [ "$reason" = "not-wait-loop-shape" ] && { own_pid "$pid" || ! alive "$pid"; }; then continue; fi
    keep="${keep}${row}
"
  done < <(printf '%s' "$1" | jq -c '.[]')
  printf '%s' "$keep" | jq -cs '.'
}

[ "$SCRATCHPAD" -eq 0 ] || init_own   # the own-process filter below needs the own pid set, report-only included
classify_run
FIRST="$C_OUT"
BLIND="$(printf '%s' "$FIRST" | jq -r '.blind // false')"
[ "$C_RC" -ne 4 ] || BLIND="true"
if [ "$SCRATCHPAD" -eq 1 ]; then
  WORKTREE="null"; STATUS=""; HOST_SIDE='[]'
  SP_ROOT_SEEN="$(printf '%s' "$FIRST" | jq -c '.scratchpad_root // null')"
  SP_ROOTS_SEEN="$(printf '%s' "$FIRST" | jq -c '.scratchpad_roots // []')"
  SP_MINAGE_SEEN="$(printf '%s' "$FIRST" | jq -c '.min_age_seconds // null')"
  SESS_MAP="$(sess_map_of "$FIRST")"
  WOULD="$(printf '%s' "$FIRST" | jq -c '[.candidates[] | select(.classification == "reapable")
    | {pid, command, session_id, basis: (.basis // null), awaited_pattern: (.awaited_pattern // null), evidence: (.evidence // null)}]')"
  RET_FIRST="$(printf '%s' "$FIRST" | jq -c '[.candidates[] | select(.classification != "reapable") | {pid, command, reason, session_id}]')"
  [ "$BLIND" = "true" ] || RET_FIRST="$(drop_own_noise "$RET_FIRST")"
  GONE_FIRST='[]'
else
  WORKTREE="$(printf '%s' "$FIRST" | jq -c '.worktree')"
  STATUS="$(printf '%s' "$FIRST" | jq -r '.status')"
  HOST_SIDE="$(printf '%s' "$FIRST" | jq -c '.host_side // []')"
  WOULD="$(printf '%s' "$FIRST" | jq -c '[.candidates[] | select(.classification == "reapable") | {pid, command}]')"
  RET_FIRST="$(printf '%s' "$FIRST" | jq -c '[.candidates[] | select(.classification != "reapable" and .reason != "already-gone") | {pid, command, reason}]')"
  GONE_FIRST="$(printf '%s' "$FIRST" | jq -c '[.candidates[] | select(.reason == "already-gone") | {pid, command}]')"
fi
if [ "$BLIND" = "true" ]; then WOULD='[]'; RET_FIRST='[]'; GONE_FIRST='[]'; fi

EXIT_CODE=0
[ "$BLIND" != "true" ] || EXIT_CODE=4
STALLED_SECOND='[]'   # self-matching-wait loops that are reapable in the final re-classification (scratchpad, --reap)

# --- the termination ladder --------------------------------------------------------------------------------
if [ "$DO_REAP" -eq 1 ] && [ "$BLIND" != "true" ]; then
  [ "$SCRATCHPAD" -eq 1 ] || init_own   # the scratchpad mode initialised it before the first classification

  # (1) re-check: classify again right before signalling; only pids reapable in both runs are targets.
  classify_run
  if [ "$C_RC" -eq 4 ]; then
    BLIND="true"; EXIT_CODE=4; WOULD='[]'; RET_FIRST='[]'; GONE_FIRST='[]'
  else
    SECOND="$C_OUT"
    if [ "$SCRATCHPAD" -eq 1 ]; then
      SESS_MAP="$(jq -cn --argjson a "$SESS_MAP" --argjson b "$(sess_map_of "$SECOND")" '$a + $b')"
      STALLED_SECOND="$(printf '%s' "$SECOND" | jq -c '[.candidates[]
        | select(.classification == "reapable" and .basis == "self-matching-wait")
        | {pid, session_id, awaited_pattern: (.awaited_pattern // []), evidence: (.evidence // "")}]')"
    fi
    READY=""
    while IFS="$TAB" read -r pid cmd; do
      [ -n "$pid" ] || continue
      reapable_now="$(printf '%s' "$SECOND" | jq -r --argjson p "$pid" \
        '[.candidates[] | select(.pid == $p and .classification == "reapable")] | length')"
      if [ "$reapable_now" -ge 1 ] 2>/dev/null; then
        st="$(start_of "$pid")"
        if [ -n "$st" ] && alive "$pid"; then
          READY="${READY}${pid}${TAB}${st}${TAB}${cmd}
"
        else
          add_proc "$pid" "$cmd" "already-gone" ""
        fi
      elif alive "$pid"; then
        why="$(printf '%s' "$SECOND" | jq -r --argjson p "$pid" \
          '[.candidates[] | select(.pid == $p) | .reason][0] // "no-longer-reapable"')"
        add_ret "$pid" "$cmd" "$why"
      else
        add_proc "$pid" "$cmd" "already-gone" ""
      fi
    done < <(printf '%s' "$WOULD" | jq -r '.[] | "\(.pid)\t\(.command)"')

    # (2) SIGTERM, each pid verified immediately before its own signal.
    SIGNALLED=""
    while IFS="$TAB" read -r pid st cmd; do
      [ -n "$pid" ] || continue
      if ! still_there "$pid" "$st"; then add_proc "$pid" "$cmd" "already-gone" ""; continue; fi
      if own_pid "$pid"; then add_ret "$pid" "$cmd" "own-session"; continue; fi
      kill -TERM "$pid" 2>/dev/null
      SIGNALLED="${SIGNALLED}${pid}${TAB}${st}${TAB}${cmd}
"
    done < <(printf '%s' "$READY")

    wait_dead() { # wait_dead <ticks of 0.2 s>: return as soon as no signalled pid remains
      local ticks="$1" t=0 any p s
      while [ "$t" -lt "$ticks" ]; do
        any=0
        while IFS="$TAB" read -r p s _; do
          [ -n "$p" ] || continue
          if still_there "$p" "$s"; then any=1; break; fi
        done < <(printf '%s' "$SIGNALLED")
        [ "$any" -eq 1 ] || return 0
        sleep 0.2
        t=$((t + 1))
      done
      return 0
    }
    TICKS="$(awk -v g="$GRACE" 'BEGIN { t = g * 5; printf "%d", (t == int(t)) ? t : int(t) + 1 }')"
    wait_dead "$TICKS"

    # (3) SIGKILL only the survivors, identity and own-session checked again.
    KILLED=" "
    while IFS="$TAB" read -r pid st cmd; do
      [ -n "$pid" ] || continue
      still_there "$pid" "$st" || continue
      own_pid "$pid" && continue
      kill -KILL "$pid" 2>/dev/null
      KILLED="${KILLED}${pid} "
    done < <(printf '%s' "$SIGNALLED")
    case "$KILLED" in " ") ;; *) wait_dead 10 ;; esac

    # (4) read every outcome back; nothing is assumed.
    while IFS="$TAB" read -r pid st cmd; do
      [ -n "$pid" ] || continue
      case "$KILLED" in *" $pid "*) sig="KILL" ;; *) sig="TERM" ;; esac
      if still_there "$pid" "$st"; then
        add_proc "$pid" "$cmd" "survived" "$sig"
      else
        add_proc "$pid" "$cmd" "terminated" "$sig"
      fi
    done < <(printf '%s' "$SIGNALLED")
  fi
fi

# --- assemble ----------------------------------------------------------------------------------------------
PROCS_JSON="$(printf '%s' "$PROCS" | jq -cs '.')"
RETAINED_JSON="$(printf '%s%s' "$RET_FIRST" "" | jq -c --argjson extra "$(printf '%s' "$RETAINED" | jq -cs '.')" '. + $extra')"
GONE_ALL="$(jq -cn --argjson a "$GONE_FIRST" --argjson p "$PROCS_JSON" \
  '($a | map(.pid)) + [$p[] | select(.outcome == "already-gone") | .pid]')"
TERMINATED="$(printf '%s' "$PROCS_JSON" | jq -c '[.[] | select(.outcome == "terminated") | .pid]')"
SURVIVED="$(printf '%s' "$PROCS_JSON" | jq -c '[.[] | select(.outcome == "survived") | .pid]')"
if [ "$(printf '%s' "$SURVIVED" | jq 'length')" -gt 0 ] && [ "$EXIT_CODE" -eq 0 ]; then EXIT_CODE=1; fi
if [ "$SCRATCHPAD" -eq 1 ]; then
  PROCS_JSON="$(printf '%s' "$PROCS_JSON" | jq -c --argjson m "$SESS_MAP" 'map(. + {session_id: $m[(.pid | tostring)]})')"
  RETAINED_JSON="$(printf '%s' "$RETAINED_JSON" | jq -c --argjson m "$SESS_MAP" 'map(. + {session_id: $m[(.pid | tostring)]})')"
fi
# Stalled loops this run ended (scratchpad --reap): a self-matching-wait loop of the final re-classification whose
# outcome was read back as terminated. A survivor or an already-gone pid is not "ended" and gets no notice or event.
STALLED_REAPED='[]'
NOTICES='[]'
if [ "$SCRATCHPAD" -eq 1 ] && [ "$DO_REAP" -eq 1 ] && [ "$BLIND" != "true" ]; then
  STALLED_REAPED="$(jq -cn --argjson st "$STALLED_SECOND" --argjson procs "$PROCS_JSON" \
    '[ $st[] as $s | ($procs[] | select(.pid == $s.pid and .outcome == "terminated")) as $p | $s + {signal: $p.signal} ]')"
  NOTICES="$(printf '%s' "$STALLED_REAPED" | jq -c '[.[] |
    "STALLED-LOOP-REAPED pid=\(.pid) session=\(.session_id // "unknown") signal=\(.signal // "TERM") pattern=\(.awaited_pattern | tojson) evidence=\(.evidence | tojson) "
    + "ended because the condition was already true except for matching itself (its own command line, and other wait loops that carry the same pattern and hold each other)"]')"
fi
MODE="report"; [ "$DO_REAP" -eq 0 ] || MODE="reap"
if [ "$SCRATCHPAD" -eq 1 ]; then SCOPE="scratchpad"; TASK_JSON="null"; else SCOPE="task"; TASK_JSON="$(jq -cn --arg t "$TASK_ID" '$t')"; fi
# scratchpad_sessions: every pid reported as terminated, already gone, survived or retained, mapped to its session id
SESSIONS='[]'
if [ "$SCRATCHPAD" -eq 1 ] && [ "$BLIND" != "true" ]; then
  SESSIONS="$(jq -cn --argjson m "$SESS_MAP" --argjson t "$TERMINATED" --argjson g "$GONE_ALL" --argjson s "$SURVIVED" \
    --argjson r "$RETAINED_JSON" --argjson w "$WOULD" '($t + $g + $s + [$r[].pid] + [$w[].pid]) | map($m[tostring]) | map(select(. != null)) | unique')"
fi

# --- the one event per --reap run --------------------------------------------------------------------------
if [ "$DO_REAP" -eq 1 ]; then
  EVENT="$(jq -cn --arg agent "$CALLER" --argjson task "$TASK_JSON" --arg scope "$SCOPE" --arg date "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      --argjson term "$TERMINATED" --argjson gone "$GONE_ALL" --argjson surv "$SURVIVED" \
      --argjson ret "$RETAINED_JSON" --argjson blind "$BLIND" --argjson sessions "$SESSIONS" \
      '{event: "process_reap", agent: $agent, task_id: $task, mode: $scope, terminated: $term, already_gone: $gone,
        survived: $surv, retained: [$ret[] | {pid, reason}], blind: $blind, date: $date}
       + (if $scope == "scratchpad" then {scratchpad_sessions: $sessions} else {} end)')"
  APPEND="$(resolve_helper scripts/events-append.sh)"
  append_event() { # append_event <json-record>: through scripts/events-append.sh, never to the log directly
    [ -n "$APPEND" ] || return 1
    if [ -n "${JENGA_REAP_EVENTS_FILE:-}" ]; then
      bash "$APPEND" --file "$JENGA_REAP_EVENTS_FILE" "$1" >/dev/null
    else
      (cd "$ROOT" && bash "$APPEND" "$1" >/dev/null)
    fi
  }
  if ! append_event "$EVENT"; then
    printf '%s: the process_reap event could not be appended through scripts/events-append.sh\n' "$SELF" >&2
    [ "$EXIT_CODE" -ne 0 ] || EXIT_CODE=3
  fi
  # One scratchpad_loop_stalled_reaped event per stalled loop that was ended (each kill has its own).
  while IFS= read -r srow; do
    [ -n "$srow" ] || continue
    SEVENT="$(printf '%s' "$srow" | jq -c --arg agent "$CALLER" --arg date "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      '{event: "scratchpad_loop_stalled_reaped", agent: $agent, session_id: .session_id, pid: .pid,
        awaited_pattern: .awaited_pattern, evidence: .evidence, signal: .signal, date: $date}')"
    if ! append_event "$SEVENT"; then
      printf '%s: the scratchpad_loop_stalled_reaped event for pid %s could not be appended through scripts/events-append.sh\n' \
        "$SELF" "$(printf '%s' "$srow" | jq -r '.pid')" >&2
      [ "$EXIT_CODE" -ne 0 ] || EXIT_CODE=3
    fi
  done < <(printf '%s' "$STALLED_REAPED" | jq -c '.[]')
fi

# --- output ------------------------------------------------------------------------------------------------
if [ "$SCRATCHPAD" -eq 1 ]; then STATUS_JSON="null"; else STATUS_JSON="$(jq -cn --arg s "$STATUS" '$s')"; fi
RESULT="$(jq -cn --argjson task "$TASK_JSON" --arg mode "$MODE" --arg scope "$SCOPE" --argjson wt "$WORKTREE" --argjson status "$STATUS_JSON" \
    --argjson blind "$BLIND" --argjson would "$WOULD" --argjson ret "$RETAINED_JSON" --argjson procs "$PROCS_JSON" \
    --argjson term "$TERMINATED" --argjson gone "$GONE_ALL" --argjson surv "$SURVIVED" --argjson host "$HOST_SIDE" \
    --argjson exit "$EXIT_CODE" \
    '{task_id: $task, mode: $mode, scope: $scope, worktree: $wt, status: $status, blind: $blind, would_reap: $would,
      retained: $ret, processes: $procs, terminated: $term, already_gone: $gone, survived: $surv,
      host_side: $host, exit: $exit}')"
if [ "$SCRATCHPAD" -eq 1 ]; then
  RESULT="$(printf '%s' "$RESULT" | jq -c --argjson sess "$SESSIONS" --argjson root "$SP_ROOT_SEEN" --argjson roots "$SP_ROOTS_SEEN" \
      --argjson age "$SP_MINAGE_SEEN" \
      '. + {scratchpad_sessions: $sess, scratchpad_root: $root, scratchpad_roots: $roots, min_age_seconds: $age}')"
  RESULT="$(printf '%s' "$RESULT" | jq -c --argjson n "$NOTICES" --argjson r "$STALLED_REAPED" '. + {notices: $n, stalled_loops_reaped: $r}')"
fi

if [ "$AS_JSON" -eq 1 ]; then
  printf '%s\n' "$RESULT"
else
  printf '%s' "$RESULT" | jq -r '
    def sess: (if .session_id then "  [session \(.session_id)]" else "" end);
    def basisnote: (if .basis == "self-matching-wait" then "\n      basis: self-matching-wait  awaiting \(.awaited_pattern | tojson)  \(.evidence // "")" else "" end);
    def line: "  pid \(.pid)  \(.command)" + sess;
    def wline: line + basisnote;
    ( (if .scope == "scratchpad" then "--scratchpad" else .task_id end) as $what
      | if .mode == "reap" then "j.reap \($what) (reap mode)" else "j.reap \($what) (report-only: no signal was sent)" end ),
    ( if .scope == "scratchpad" then "scratchpad root: \(if ((.scratchpad_roots // []) | length) > 0 then (.scratchpad_roots | join(", ")) else (.scratchpad_root // "none") end)   min age: \(.min_age_seconds // "?")s   sessions: \(.scratchpad_sessions | join(", "))"
      else "worktree: \(.worktree // "none")   status: \(.status)" end ),
    ( if .blind then "BLIND: liveness could not be determined on this platform; nothing was signalled and nothing is reported clean." else empty end ),
    ( if .blind then empty
      elif .mode == "report" then
        "would reap (\(.would_reap | length)):", (.would_reap[] | wline)
      else
        "reaped:", (.processes[] | "  pid \(.pid)  \(.outcome)" + (if .signal then " (SIG\(.signal))" else "" end) + "  \(.command)" + sess),
        ( if (.processes | length) == 0 then "  nothing to reap" else empty end ),
        ( (.notices // [])[] )
      end ),
    ( if .blind then empty else
        "retained (\(.retained | length)):", (.retained[] | "  pid \(.pid)  \(.reason)  \(.command)" + sess),
        ( if (.already_gone | length) > 0 and .mode == "report" then "already gone: \(.already_gone | map(tostring) | join(", "))" else empty end )
      end ),
    ( if (.host_side | length) > 0 then
        "to be ended by the host session with TaskStop (never signalled by this script) (\(.host_side | length)):",
        (.host_side[] | "  \(.id // "?")  \(.description)")
      else empty end ),
    ( if (.survived | length) > 0 then "SURVIVED: \(.survived | map(tostring) | join(", ")) did not end after SIGTERM and SIGKILL" else empty end )'
fi

exit "$EXIT_CODE"
