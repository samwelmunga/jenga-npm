#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# skills/j-reap/scripts/classify.sh - classify the processes a finished task left behind (E44_S12_T01)
#
# The read-only, deterministic half of j.reap. Given one board task id it finds the processes still rooted in
# that task's worktree and labels each one `reapable` or `retained`, with a reason code. It sends no signal to
# any process and writes no file (no temp file, no heredoc, no log line); running it twice is idempotent.
# Ending a process is skills/j-reap/scripts/reap.sh (E44_S12_T02), which consumes this script's output.
#
# ---------------------------------------------------------------------------
# USAGE
# ---------------------------------------------------------------------------
#   classify.sh <task_id> [--include-failed] [--harness-tasks <file>]
#   classify.sh -h | --help          print this usage on stdout, exit 0
#
#   <task_id>             a board task id, E##_S##_T##
#   --include-failed      opt a `Failed` or `Blocked` task in. Nothing else is opted in: `Rejected` and every
#                         non-terminal status stay retained. Never implied by any mode of j.reap.
#   --harness-tasks <f>   a JSON list of {id, description} objects the HOST session transcribed from its own
#                         background Bash and Monitor tasks. Entries whose description starts with the task id
#                         are echoed back in `host_side`. This script cannot see those tasks (a bash script
#                         cannot call a harness tool) and never touches them: the host session ends them.
#                         Convention (decided in E44_S12, after E44_S05_T03's precedent of naming by board id):
#                         the host puts the board id as a prefix of the `description` of every background Bash
#                         or Monitor call it starts for a task, e.g. "E44_S12_T01: waiting for bats".
#
# ---------------------------------------------------------------------------
# OUTPUT (stdout, one compact JSON object)
# ---------------------------------------------------------------------------
#   {"task_id": "...", "worktree": "<abs path>" | null, "status": "<board status>", "blind": false,
#    "candidates": [{"pid": 123, "command": "...", "classification": "reapable"|"retained", "reason": "..."}],
#    "host_side": [{"id": "...", "description": "..."}]}
#
# `reason` is "ok" for a reapable candidate, and otherwise the FIRST failing condition's code, tested in the
# order a, b, c, d:
#
#   (a) outside-worktree              the cwd the liveness script reported is not inside the task's worktree
#   (b) own-session                   the current process, any ancestor of it (walked up to pid 1), or any
#                                     descendant of it, which covers the invoking session's own shell
#   (c) other-session-or-active-task  the worktree name or branch also carries an `In Progress` board id, a live
#                                     project/queue/concurrency-slots-*.json holder names this task id, or an
#                                     unexpired checklist-marker frame (this session's via
#                                     scripts/checklist-marker.sh read, and every other session's marker file)
#                                     mentions this task id
#   (d) status-not-terminal           the task is not in a terminal state (Pending, In Progress, anything unknown)
#       status-kept-for-debugging     Failed, Blocked (unless --include-failed) or Rejected: the processes may
#                                     be debugging evidence, so they are kept
#       The settled-good terminal set is Passed, Passed with remarks, Merged, Publicized, Privatized,
#       Deployed to Stage and Deployed to Prod; only these allow `reapable`.
#
#   One additive code, not in the four-condition table: `already-gone` (retained) for a pid that had exited by
#   the time it could be inspected. It is not a safety verdict and there is nothing left to end.
#
# A task whose worktree no longer exists has no residue rooted in it: worktree is null, candidates is empty and
# the exit status is 0. That is a real "nothing there", distinct from the blind case below.
#
# ---------------------------------------------------------------------------
# CANDIDATE DISCOVERY - REUSE, NOT A SECOND SCANNER
# ---------------------------------------------------------------------------
# The worktree path comes from `git worktree list --porcelain` (the source collect-liveness.sh joins on): the
# directory must exist and its name is the task id or `<task id>-<slug>`. More than one match is a tooling error,
# never a guess. The pids come from scripts/check-worktree-liveness.sh, whose output this parses exactly:
# `... live process rooted in '<path>' - PID <n>: <command>` lines, exit 0 clear / 1 live found / 2 usage /
# 3 not a directory / 4 cannot determine. This script adds no process or file-descriptor enumeration of its own.
#
# BLIND CASE. Liveness exit 4, or exit 1 with no line it can parse, means liveness cannot be determined here. The
# output is then ONE object with `blind: true` and no candidates, the message "nothing was classified" goes to
# stderr, and the exit status is 4. A blind run never prints an empty candidate list that reads as "clean".
#
# ---------------------------------------------------------------------------
# EXIT CODES
# ---------------------------------------------------------------------------
#   0  classified (candidates may be empty: liveness said clear, or the worktree is gone)
#   2  usage error: bad flag or task id, unknown task, unreadable or malformed --harness-tasks file
#   3  tooling error: jq or git missing, liveness script missing or failing, ambiguous worktree
#   4  blind: liveness could not be determined, nothing was classified
#
# ---------------------------------------------------------------------------
# TEST SEAMS (never set in normal operation)
# ---------------------------------------------------------------------------
#   JENGA_PROJECT_ROOT       the tree to read the board, queue and config from (default: resolve-root.sh root)
#   JENGA_LIVENESS_SCRIPT    path to check-worktree-liveness.sh, so a test can stub its output and exit codes
#   JENGA_REAP_NOW_EPOCH     fixed "now" in epoch seconds for slot-TTL arithmetic
#
# Compatible with macOS bash 3.2 (no associative arrays, no mapfile).
# ---------------------------------------------------------------------------

set -u

SELF="classify.sh"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  printf '%s\n' \
    "Usage: $SELF <task_id> [--include-failed] [--harness-tasks <file>]" \
    "       $SELF -h | --help" \
    "" \
    "Classify the processes rooted in a finished task's worktree as reapable or retained." \
    "Read-only: sends no signal, writes no file. See the header of this script for the output contract."
}

die() { # die <code> <message>
  printf '%s: %s\n' "$SELF" "$2" >&2
  exit "$1"
}

# --- arguments ---------------------------------------------------------------------------------------------
TASK_ID=""
INCLUDE_FAILED=0
HARNESS_FILE=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --include-failed) INCLUDE_FAILED=1; shift ;;
    --harness-tasks)
      [ "$#" -ge 2 ] || die 2 "--harness-tasks needs a file argument"
      HARNESS_FILE="$2"; shift 2 ;;
    --harness-tasks=*) HARNESS_FILE="${1#--harness-tasks=}"; shift ;;
    -*) usage >&2; die 2 "unknown option '$1'" ;;
    *)
      [ -z "$TASK_ID" ] || { usage >&2; die 2 "more than one task id given"; }
      TASK_ID="$1"; shift ;;
  esac
done
[ -n "$TASK_ID" ] || { usage >&2; die 2 "a task id is required"; }
case "$TASK_ID" in
  E[0-9]*_S[0-9]*_T[0-9]*) ;;
  *) die 2 "'$TASK_ID' is not a task id (expected E##_S##_T##)" ;;
esac
printf '%s' "$TASK_ID" | grep -Eq '^E[0-9]+_S[0-9]+_T[0-9]+$' || die 2 "'$TASK_ID' is not a task id (expected E##_S##_T##)"

command -v jq >/dev/null 2>&1 || die 3 "jq is required"
command -v git >/dev/null 2>&1 || die 3 "git is required"

# --- roots and helpers -------------------------------------------------------------------------------------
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
TREE="project"
if [ ! -d "$ROOT/project" ] && [ -d "$ROOT/.project" ]; then TREE=".project"; fi
TASKS_DIR="$ROOT/$TREE/board/tasks"
STORIES_DIR="$ROOT/$TREE/board/stories"
EPICS_DIR="$ROOT/$TREE/board/epics"
QUEUE_DIR="$ROOT/$TREE/queue"
THRESHOLDS="$ROOT/$TREE/configs/scope-thresholds.json"

resolve_helper() { # resolve_helper <repo-relative path>; prints the first existing candidate
  local rel="$1" candidate
  for candidate in "$ROOT/$rel" "$PACKAGE_ROOT/$rel" "$PACKAGE_ROOT/node_modules/@jenga-ai/agent/$rel"; do
    if [ -f "$candidate" ]; then printf '%s' "$candidate"; return 0; fi
  done
  return 0
}

LIVENESS="${JENGA_LIVENESS_SCRIPT:-$(resolve_helper scripts/check-worktree-liveness.sh)}"
MARKER_SCRIPT="$(resolve_helper scripts/checklist-marker.sh)"
NOW_EPOCH="${JENGA_REAP_NOW_EPOCH:-$(date -u +%s)}"
NOW_ISO="$(date -u -r "$NOW_EPOCH" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$NOW_EPOCH" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u +%Y-%m-%dT%H:%M:%SZ)"

# --- host-side echo (independent of liveness, so computed first) -------------------------------------------
HOST_SIDE='[]'
if [ -n "$HARNESS_FILE" ]; then
  [ -f "$HARNESS_FILE" ] && [ -r "$HARNESS_FILE" ] || die 2 "--harness-tasks file '$HARNESS_FILE' is not a readable file"
  HOST_SIDE="$(jq -c --arg id "$TASK_ID" '
      if type == "array" then
        [ .[] | select(type == "object" and (.description | type) == "string"
                       and (.description | test("^" + $id + "([^A-Za-z0-9_]|$)")))
              | {id: (.id // null), description: .description} ]
      else error("not a list") end' "$HARNESS_FILE" 2>/dev/null)" \
    || die 2 "--harness-tasks file '$HARNESS_FILE' is not a JSON list of {id, description} objects"
fi

# --- task status -------------------------------------------------------------------------------------------
TASK_FILE=""
for f in "$TASKS_DIR/${TASK_ID}_"*.md "$TASKS_DIR/${TASK_ID}.md"; do
  if [ -f "$f" ]; then TASK_FILE="$f"; break; fi
done
[ -n "$TASK_FILE" ] || die 2 "no board task file for '$TASK_ID' under $TASKS_DIR"

status_of() { # status_of <board file>: the frontmatter `status:` value, unquoted
  awk '/^---[ \t]*$/ { c++; next } c == 1 && /^status:/ { sub(/^status:[ \t]*/, ""); print; exit }' "$1" 2>/dev/null \
    | tr -d '\r' | sed -e 's/^["'\'']//' -e 's/["'\'']*[ \t]*$//'
}
STATUS="$(status_of "$TASK_FILE")"
[ -n "$STATUS" ] || STATUS="unknown"

# --- the task's worktree -----------------------------------------------------------------------------------
WORKTREE=""
WT_BRANCH=""
MATCHES=0
wt_path=""; wt_branch=""
check_entry() {
  [ -n "$wt_path" ] || return 0
  local base="${wt_path##*/}"
  case "$base" in
    "$TASK_ID"|"$TASK_ID"-*)
      if [ -d "$wt_path" ]; then
        MATCHES=$((MATCHES + 1))
        WORKTREE="$wt_path"; WT_BRANCH="$wt_branch"
      fi ;;
  esac
}
while IFS= read -r line; do
  case "$line" in
    "worktree "*) wt_path="${line#worktree }"; wt_branch="" ;;
    "branch "*)   wt_branch="${line#branch refs/heads/}" ;;
    "")           check_entry; wt_path=""; wt_branch="" ;;
  esac
done < <(git -C "$ROOT" worktree list --porcelain 2>/dev/null; printf '\n')
[ "$MATCHES" -le 1 ] || die 3 "$MATCHES worktrees match '$TASK_ID'; refusing to guess which one to classify"

emit() { # emit <blind true|false> <candidates json array>
  jq -cn --arg task "$TASK_ID" --arg wt "$WORKTREE" --arg status "$STATUS" \
    --argjson blind "$1" --argjson cands "$2" --argjson host "$HOST_SIDE" \
    '{task_id: $task, worktree: (if $wt == "" then null else $wt end), status: $status,
      blind: $blind, candidates: $cands, host_side: $host}'
}

if [ -z "$WORKTREE" ]; then
  emit false '[]'
  exit 0
fi
WORKTREE_REAL="$(cd "$WORKTREE" 2>/dev/null && pwd -P)" || die 3 "cannot resolve worktree '$WORKTREE'"

# --- candidate discovery: the existing liveness script, parsed exactly -------------------------------------
[ -n "$LIVENESS" ] && [ -f "$LIVENESS" ] || die 3 "scripts/check-worktree-liveness.sh not found; cannot discover candidates"
LIVE_OUT="$(bash "$LIVENESS" "$WORKTREE_REAL" 2>/dev/null)"
LIVE_RC=$?
case "$LIVE_RC" in
  0|1) ;;
  4)
    emit true '[]'
    printf '%s: liveness could not be determined on this platform (check-worktree-liveness.sh exit 4); nothing was classified\n' "$SELF" >&2
    exit 4 ;;
  *) die 3 "check-worktree-liveness.sh failed with exit $LIVE_RC; nothing was classified" ;;
esac

TAB="$(printf '\t')"
PARSED_PIDS=""   # newline-separated "pid<TAB>root<TAB>command"
if [ "$LIVE_RC" -eq 1 ]; then
  while IFS= read -r line; do
    case "$line" in
      *"rooted in '"*"' — PID "*) ;;
      *) continue ;;
    esac
    rest="${line#*rooted in \'}"
    root_path="${rest%%\' — PID *}"
    after="${rest#*\' — PID }"
    pid="${after%%:*}"
    cmd="${after#*: }"
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    PARSED_PIDS="${PARSED_PIDS}${pid}${TAB}${root_path}${TAB}${cmd}
"
  done < <(printf '%s\n' "$LIVE_OUT")
  if [ -z "$PARSED_PIDS" ]; then
    emit true '[]'
    printf '%s: check-worktree-liveness.sh reported live processes but none could be parsed; nothing was classified\n' "$SELF" >&2
    exit 4
  fi
fi

# --- own-session set (condition b) -------------------------------------------------------------------------
ancestors_of() { # ancestors_of <pid>: the pid and every ancestor up to (not including) 1, space separated
  local p="$1" i=0 out=""
  while [ -n "$p" ] && [ "$p" -gt 1 ] 2>/dev/null && [ "$i" -lt 64 ]; do
    out="$out $p"
    p="$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')"
    i=$((i + 1))
  done
  printf '%s ' "$out"
}
OWN_SET="$(ancestors_of "$$") $BASHPID $PPID "

# --- task-wide gates (conditions c and d) ------------------------------------------------------------------
# (c) attribution to another live session or an In Progress task. Fails closed: anything unreadable counts as
# attributed, because wrongly retained is cheap and wrongly reapable ends someone else's process.
C_REASON=""

# (c1) another board id carried by the worktree name or its branch is In Progress (a bundle or story worktree).
ids_in() { printf '%s\n' "$1" | grep -Eo 'E[0-9]+(_S[0-9]+(_T[0-9]+)?)?' | sort -u; }
for token in $(ids_in "${WORKTREE##*/} $WT_BRANCH"); do
  [ "$token" != "$TASK_ID" ] || continue
  for dir in "$TASKS_DIR" "$STORIES_DIR" "$EPICS_DIR"; do
    for f in "$dir/${token}_"*.md "$dir/${token}.md"; do
      [ -f "$f" ] || continue
      if [ "$(status_of "$f")" = "In Progress" ]; then C_REASON="other-session-or-active-task"; fi
      break
    done
  done
done

# (c2) a live concurrency slot holder naming this task id.
if [ -z "$C_REASON" ] && [ -d "$QUEUE_DIR" ]; then
  TTL_MIN="$(jq -r '.slot_ttl_minutes // 45' "$THRESHOLDS" 2>/dev/null)"
  case "$TTL_MIN" in ''|*[!0-9]*) TTL_MIN=45 ;; esac
  for slot_file in "$QUEUE_DIR"/concurrency-slots-*.json; do
    [ -f "$slot_file" ] || continue
    live="$(jq -r --arg id "$TASK_ID" --argjson now "$NOW_EPOCH" --argjson ttl "$TTL_MIN" '
        [ .[]? | objects | (.holders // {}) | to_entries[]
          | select(.key | startswith($id))
          | select( ((.value | tostring | try fromdateiso8601 catch $now) > ($now - $ttl * 60)) ) ] | length' \
        "$slot_file" 2>/dev/null)" || live=""
    case "$live" in
      0) ;;
      *) C_REASON="other-session-or-active-task"; break ;;   # a live holder, or unreadable: fail closed
    esac
  done
fi

# (c3) an open checklist-marker frame naming this task id: this session's (through the marker script, which owns
# the keying and expiry rules) and every other session's marker file.
if [ -z "$C_REASON" ] && [ -n "$MARKER_SCRIPT" ]; then
  marker_out="$(bash "$MARKER_SCRIPT" read 2>/dev/null)" || marker_out=""
  case "$marker_out" in *"$TASK_ID"*) C_REASON="other-session-or-active-task" ;; esac
fi
if [ -z "$C_REASON" ] && [ -d "$QUEUE_DIR/checklist-markers" ]; then
  for marker_file in "$QUEUE_DIR/checklist-markers/"*.json; do
    [ -f "$marker_file" ] || continue
    hit="$(jq -r --arg id "$TASK_ID" --arg now "$NOW_ISO" '
        [ .stack[]? | select((.expires_at // "") > $now) | tostring | select(contains($id)) ] | length' \
        "$marker_file" 2>/dev/null)" || hit=""
    case "$hit" in
      0) ;;
      *) C_REASON="other-session-or-active-task"; break ;;
    esac
  done
fi

# (d) the task status.
D_REASON=""
case "$STATUS" in
  "Passed"|"Passed with remarks"|"Merged"|"Publicized"|"Privatized"|"Deployed to Stage"|"Deployed to Prod") ;;
  "Failed"|"Blocked")
    [ "$INCLUDE_FAILED" -eq 1 ] || D_REASON="status-kept-for-debugging" ;;
  "Rejected") D_REASON="status-kept-for-debugging" ;;
  *) D_REASON="status-not-terminal" ;;
esac

# --- classify each candidate: first failing condition wins -------------------------------------------------
CAND_LINES=""
while IFS="$TAB" read -r pid reported_root cmd; do
  [ -n "$pid" ] || continue
  classification="retained"
  reason=""
  if [ "$reported_root" != "$WORKTREE_REAL" ]; then
    reason="outside-worktree"                                              # (a)
  elif case "$OWN_SET" in *" $pid "*) true ;; *) false ;; esac; then
    reason="own-session"                                                   # (b) the current process or an ancestor
  elif ! ps -p "$pid" >/dev/null 2>&1; then
    reason="already-gone"
  elif case " $(ancestors_of "$pid") " in *" $$ "*) true ;; *) false ;; esac; then
    reason="own-session"                                                   # (b) a descendant of this process
  elif [ -n "$C_REASON" ]; then
    reason="$C_REASON"                                                     # (c)
  elif [ -n "$D_REASON" ]; then
    reason="$D_REASON"                                                     # (d)
  else
    classification="reapable"; reason="ok"
  fi
  CAND_LINES="${CAND_LINES}$(jq -cn --argjson pid "$pid" --arg cmd "$cmd" --arg cls "$classification" --arg why "$reason" \
    '{pid: $pid, command: $cmd, classification: $cls, reason: $why}')
"
done < <(printf '%s' "$PARSED_PIDS")

CANDIDATES="$(printf '%s' "$CAND_LINES" | jq -cs '.')" || die 3 "could not assemble the candidate list"
emit false "$CANDIDATES"
exit 0
