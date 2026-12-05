#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# skills/j-tidy/scripts/auto-safe.sh - the unattended entry point behind `j.tidy --auto-safe`
# (E107_S05_T02)
#
# THIS SCRIPT DELETES THINGS, WITHOUT ANYONE WATCHING. It is deliberately a thin wrapper: it adds a
# lock, a time budget and an event around the existing classifier and the existing reap.sh --auto
# path, and it re-implements none of their safety logic.
#
# WHAT IT IS, AND IS NOT. The reversal of E56_S06's "no unwatched deletion" non-goal (decided by the
# user, 2026-11-30; see project/documentation/worktree-lifecycle.md section 6) is exactly this and
# nothing wider:
#   - classification WITHOUT a disk pass (classify.sh --no-disk), so the pass finishes in bounded
#     time (the measured full pass took about 11 minutes for 351 entries);
#   - removal ONLY of entries the classifier verdicts `reclaimable`, ONLY through reap.sh --auto,
#     which re-classifies each entry immediately before touching it and removes through
#     scripts/worktree-remove-guard.sh and `git branch -d`;
#   - the interactive confirm mode of reap.sh is never invoked and no flag here widens the filter.
# A `retained` entry is never removed by this script, under any flag. The primary checkout and the
# worktree this run stands in are the classifier's `excluded:` verdicts, refused by reap.sh in every
# mode; this script does not re-implement that, it simply never hands reap.sh such an entry.
#
# HOW THE BUDGET IS HONOURED. reap.sh --auto accepts a records file, and re-verifies every record in
# it. This script classifies once, keeps only the `reclaimable` non-excluded records, and then calls
# reap.sh --auto ONCE PER ENTRY, giving it a records file holding just that one record. Narrowing
# the candidate list to one entry cannot widen anything (reap.sh still applies its own filter and its
# own fresh re-check to that entry), and it makes the loop boundary a real entry boundary: the
# budget is checked BETWEEN entries, never during one, so a removal in flight is never interrupted.
#
# ---------------------------------------------------------------------------
# USAGE
# ---------------------------------------------------------------------------
#   auto-safe.sh [--repo <dir>] [--max-seconds <n>] [--dry-run] [--caller <name>]
#                [--lock-dir <dir>] [--stale-seconds <n>] [--events-file <path>]
#   auto-safe.sh -h | --help
#
#     --repo <dir>        act on this repository instead of the current directory
#     --max-seconds <n>   wall-clock budget, counted from script start (so it includes the
#                         classification pass). Default 300. Before each entry is started the
#                         elapsed time is compared with <n>; when it has been reached the run stops,
#                         reports what it did and what it left, and exits 0. 0 means "start no
#                         entry". A removal that has started always finishes.
#     --dry-run           list what would be removed (reap.sh --auto --dry-run per entry), remove
#                         nothing, take no lock and append NO event
#     --caller <name>     name recorded in the event (default j.tidy); letters, digits . _ : - only
#     --lock-dir <dir>    lock directory (default <repo>/project/data/tidy-auto-safe.lock.d)
#     --stale-seconds <n> a held lock older than this is reclaimed (default 3600)
#     --events-file <p>   forwarded to events-append.sh --file (default: its own resolution)
#
# LOCK. A non-blocking `mkdir` of the lock directory; it never waits. If the lock is held and not
# stale, the run prints `skipped: run-in-progress`, removes nothing, appends its single event
# (outcome skipped) and exits 0. A lock older than --stale-seconds is reclaimed by an atomic rename,
# so two racing runs cannot both reclaim it. The lock is released on every exit path (trap), but
# only when this run took it. A run killed with SIGKILL leaves its lock until it goes stale.
#
# EVENT. Exactly one `tidy_auto_safe` record per non-dry run, appended with scripts/events-append.sh
# on every exit path after argument validation. Fields: event, caller, outcome, reason, dry_run,
# candidates, removed, partial, branches_deleted, branches_kept, refused, failed, skipped, remaining,
# elapsed_seconds, max_seconds, date. `outcome` is the most significant of, in order:
#   failed          an attempted removal failed
#   budget-exceeded the budget ran out with entries left (`remaining` says how many)
#   refused         the remove guard blocked at least one entry (live processes); never retried
#   partial         a worktree was removed but `git branch -d` kept its branch
#                   (reap.sh: removed-worktree-branch-kept)
#   removed         at least one entry removed, none of the above
#   nothing-to-do   no reclaimable entry, or every candidate was skipped on re-verification
#   skipped         lock held and fresh (reason run-in-progress)
#   error           classification failed or the repository was unreadable (reason says which)
# The per-kind counts are always present, so a mixed run is fully described.
#
# EXIT CODES
#   0  the pass completed: includes nothing to do, lock held, budget exceeded, guard refusals and
#      branches git refused to delete (those are the safety layers working, reported, not errors)
#   1  at least one attempted removal failed
#   2  usage error
#   3  the classifier failed, a sibling script is missing, or the repository is unreadable;
#      nothing was removed
# ---------------------------------------------------------------------------
set -u

SELF_NAME="auto-safe.sh"
SELF_DIR="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P)"
# shellcheck source=/dev/null
if [ -f "$SELF_DIR/../../index/scripts/package-root.sh" ]; then . "$SELF_DIR/../../index/scripts/package-root.sh"; else jenga_package_root() { (cd "$1/../../.." && pwd); }; fi
PACKAGE_ROOT="$(jenga_package_root "$SELF_DIR" 2>/dev/null)" || true

die() { printf '%s: %s\n' "$SELF_NAME" "$1" >&2; exit 2; }
is_uint() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }

REPO=""; MAX_SECONDS=300; DRY_RUN=0; CALLER="j.tidy"; LOCK_DIR=""; STALE_SECONDS=3600; EVENTS_FILE=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help|help) sed -n '2,/^# ----*$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    --repo)          [ "$#" -ge 2 ] || die "--repo needs a directory"; REPO="$2"; shift 2 ;;
    --max-seconds)   [ "$#" -ge 2 ] || die "--max-seconds needs a number"; MAX_SECONDS="$2"; shift 2 ;;
    --dry-run)       DRY_RUN=1; shift ;;
    --caller)        [ "$#" -ge 2 ] || die "--caller needs a name"; CALLER="$2"; shift 2 ;;
    --lock-dir)      [ "$#" -ge 2 ] || die "--lock-dir needs a directory"; LOCK_DIR="$2"; shift 2 ;;
    --stale-seconds) [ "$#" -ge 2 ] || die "--stale-seconds needs a number"; STALE_SECONDS="$2"; shift 2 ;;
    --events-file)   [ "$#" -ge 2 ] || die "--events-file needs a path"; EVENTS_FILE="$2"; shift 2 ;;
    *) die "unknown argument '$1'" ;;
  esac
done
is_uint "$MAX_SECONDS" || die "--max-seconds takes a non-negative whole number, got '$MAX_SECONDS'"
is_uint "$STALE_SECONDS" || die "--stale-seconds takes a non-negative whole number, got '$STALE_SECONDS'"
case "$CALLER" in ''|*[!A-Za-z0-9._:-]*) die "--caller takes letters, digits and . _ : - only" ;; esac

# --- state for the single event; every exit path below goes through finish() ---------------------
OUTCOME=""; REASON=""; EVENT_DONE=0; LOCK_HELD=0; WORK=""
N_CAND=0; N_REMOVED=0; N_PARTIAL=0; N_BRANCH=0; N_BRANCH_KEPT=0; N_REFUSED=0; N_FAILED=0; N_SKIPPED=0; N_LEFT=0
[ "$DRY_RUN" -eq 1 ] && EVENT_DONE=1   # a dry run appends no event

find_events_append() {
  for c in "$PACKAGE_ROOT/scripts/events-append.sh" "scripts/events-append.sh" \
           "node_modules/@jenga-ai/agent/scripts/events-append.sh"; do
    [ -f "$c" ] && { printf '%s\n' "$c"; return 0; }
  done
  return 1
}

emit_event() {
  [ "$EVENT_DONE" -eq 0 ] || return 0
  EVENT_DONE=1
  local ea rec
  ea="$(find_events_append)" || { printf '%s: no events-append.sh found; event not recorded\n' "$SELF_NAME" >&2; return 0; }
  rec="$(printf '{"event":"tidy_auto_safe","caller":"%s","outcome":"%s","reason":"%s","dry_run":false,"candidates":%d,"removed":%d,"partial":%d,"branches_deleted":%d,"branches_kept":%d,"refused":%d,"failed":%d,"skipped":%d,"remaining":%d,"elapsed_seconds":%d,"max_seconds":%d,"date":"%s"}' \
    "$CALLER" "${OUTCOME:-error}" "${REASON:-}" "$N_CAND" "$N_REMOVED" "$N_PARTIAL" "$N_BRANCH" "$N_BRANCH_KEPT" \
    "$N_REFUSED" "$N_FAILED" "$N_SKIPPED" "$N_LEFT" "$SECONDS" "$MAX_SECONDS" "$(date -u +%Y-%m-%dT%H:%M:%SZ)")"
  if [ -n "$EVENTS_FILE" ]; then bash "$ea" --file "$EVENTS_FILE" "$rec" >/dev/null || printf '%s: event append failed\n' "$SELF_NAME" >&2
  else bash "$ea" "$rec" >/dev/null || printf '%s: event append failed\n' "$SELF_NAME" >&2; fi
}

finish() {
  emit_event
  [ "$LOCK_HELD" -eq 1 ] && rm -rf "$LOCK_DIR" 2>/dev/null
  [ -z "$WORK" ] || rm -rf "$WORK"
}
trap finish EXIT
trap 'exit 130' HUP INT
trap 'exit 143' TERM

fail_out() { OUTCOME=error; REASON="$1"; printf '%s: %s; nothing was removed.\n' "$SELF_NAME" "$1" >&2; exit 3; }

# --- repository and sibling scripts --------------------------------------------------------------
if [ -n "$REPO" ]; then
  [ -d "$REPO" ] || fail_out "--repo '$REPO' is not a directory"
  CDPATH='' cd -- "$REPO" 2>/dev/null || fail_out "cannot enter '$REPO'"
fi
TOP="$(git rev-parse --show-toplevel 2>/dev/null)" || fail_out "not inside a readable git repository"

find_sibling() {
  for d in "$SELF_DIR" "$PACKAGE_ROOT/skills/j-tidy/scripts" "node_modules/@jenga-ai/agent/skills/j-tidy/scripts"; do
    [ -f "$d/$1" ] && { printf '%s\n' "$d/$1"; return 0; }
  done
  return 1
}
CLASSIFY="$(find_sibling classify.sh)" || fail_out "cannot find classify.sh"
REAP="$(find_sibling reap.sh)" || fail_out "cannot find reap.sh"

# --- lock (skipped for a dry run, which writes nothing) ------------------------------------------
lock_age() {
  local t
  t="$(cat "$LOCK_DIR/started" 2>/dev/null)"
  is_uint "$t" || t="$(stat -f %m "$LOCK_DIR" 2>/dev/null || stat -c %Y "$LOCK_DIR" 2>/dev/null || echo 0)"
  printf '%d\n' $(( $(date +%s) - t ))
}
try_lock() {
  mkdir "$LOCK_DIR" 2>/dev/null && return 0
  # Held. Reclaim only a stale one, by atomic rename: of two racing reclaimers exactly one wins the
  # mv, and the loser's mkdir below then fails because the winner's fresh lock exists.
  [ -d "$LOCK_DIR" ] && [ "$(lock_age)" -gt "$STALE_SECONDS" ] || return 1
  mv "$LOCK_DIR" "$LOCK_DIR.stale.$$" 2>/dev/null || return 1
  rm -rf "$LOCK_DIR.stale.$$"
  mkdir "$LOCK_DIR" 2>/dev/null
}
if [ "$DRY_RUN" -eq 0 ]; then
  [ -n "$LOCK_DIR" ] || LOCK_DIR="$TOP/project/data/tidy-auto-safe.lock.d"
  mkdir -p "$(dirname "$LOCK_DIR")" 2>/dev/null
  if try_lock; then
    LOCK_HELD=1
    date +%s > "$LOCK_DIR/started" 2>/dev/null
    printf '%s\n' "$$" > "$LOCK_DIR/pid" 2>/dev/null
  else
    OUTCOME=skipped; REASON=run-in-progress
    printf 'skipped: run-in-progress\n'
    exit 0
  fi
fi

# --- classify without a disk pass, keep only provably reclaimable, non-excluded records ----------
WORK="$(mktemp -d "${TMPDIR:-/tmp}/tidy-auto-safe.XXXXXX")" || fail_out "cannot create a scratch directory"
RECORDS="$WORK/records"; CANDIDATES="$WORK/candidates"; ONE="$WORK/one"; OUT="$WORK/out"
bash "$CLASSIFY" --no-disk > "$RECORDS"
rc=$?
[ "$rc" -eq 0 ] || fail_out "classification failed (classify.sh exited $rc)"
awk -F'\t' '$6 == "reclaimable" && index($10, "excluded: ") != 1' "$RECORDS" > "$CANDIDATES"
N_CAND="$(wc -l < "$CANDIDATES" | tr -d ' ')"
N_LEFT="$N_CAND"

# --- one reap.sh --auto per entry; the budget is checked between entries -------------------------
REAP_FLAGS="--auto"
[ "$DRY_RUN" -eq 1 ] && REAP_FLAGS="--auto --dry-run"
N_WOULD=0; BUDGET_HIT=0
count() { awk -F'\t' -v k="$1" 'NF == 5 && $1 == k { n++ } END { print n + 0 }' "$OUT"; }
while IFS= read -r record; do
  [ -n "$record" ] || continue
  if [ "$SECONDS" -ge "$MAX_SECONDS" ]; then BUDGET_HIT=1; break; fi
  printf '%s\n' "$record" > "$ONE"
  # shellcheck disable=SC2086
  bash "$REAP" $REAP_FLAGS --records "$ONE" > "$OUT" 2>&1
  rc=$?
  N_LEFT=$((N_LEFT - 1))
  awk -F'\t' 'NF == 5 && $1 ~ /^(removed|removed-worktree-branch-kept|branch-deleted|branch-kept|refused|failed|skipped|would-remove)$/' "$OUT"
  if [ "$rc" -gt 1 ]; then
    N_FAILED=$((N_FAILED + 1))
    printf 'failed\t-\t-\t-\treap.sh exited %s\n' "$rc"
    continue
  fi
  N_REMOVED=$((N_REMOVED + $(count removed)))
  N_PARTIAL=$((N_PARTIAL + $(count removed-worktree-branch-kept)))
  N_BRANCH=$((N_BRANCH + $(count branch-deleted)))
  N_BRANCH_KEPT=$((N_BRANCH_KEPT + $(count branch-kept)))
  N_REFUSED=$((N_REFUSED + $(count refused)))
  N_FAILED=$((N_FAILED + $(count failed)))
  N_SKIPPED=$((N_SKIPPED + $(count skipped)))
  N_WOULD=$((N_WOULD + $(count would-remove)))
done < "$CANDIDATES"

# --- outcome, report, exit code ------------------------------------------------------------------
if   [ "$N_FAILED" -gt 0 ];                 then OUTCOME=failed
elif [ "$BUDGET_HIT" -eq 1 ];               then OUTCOME=budget-exceeded
elif [ "$N_REFUSED" -gt 0 ];                then OUTCOME=refused
elif [ "$N_PARTIAL" -gt 0 ];                then OUTCOME=partial
elif [ "$((N_REMOVED + N_BRANCH))" -gt 0 ]; then OUTCOME=removed
else OUTCOME=nothing-to-do; fi
[ "$DRY_RUN" -eq 1 ] && [ "$OUTCOME" = nothing-to-do ] && [ "$N_WOULD" -gt 0 ] && OUTCOME=dry-run   # display only; no event is appended

DRY_NOTE=""; [ "$DRY_RUN" -eq 1 ] && DRY_NOTE=", dry run - nothing was touched"
printf '\nAUTO-SAFE SUMMARY (caller: %s%s)\n' "$CALLER" "$DRY_NOTE"
printf '  outcome                        %s\n' "$OUTCOME"
printf '  reclaimable candidates         %d\n' "$N_CAND"
if [ "$DRY_RUN" -eq 1 ]; then
  printf '  would remove                   %d\n' "$N_WOULD"
else
  printf '  removed (worktree + branch)    %d\n' "$N_REMOVED"
  printf '  removed, branch kept           %d\n' "$N_PARTIAL"
  printf '  branches deleted (no worktree) %d\n' "$N_BRANCH"
  printf '  branches kept (git refused -d) %d\n' "$N_BRANCH_KEPT"
  printf '  refused by the remove guard    %d\n' "$N_REFUSED"
  printf '  FAILED                         %d\n' "$N_FAILED"
fi
printf '  skipped on re-verification     %d\n' "$N_SKIPPED"
printf '  left (budget %ss, elapsed %ss) %d\n' "$MAX_SECONDS" "$SECONDS" "$N_LEFT"
[ "$BUDGET_HIT" -eq 1 ] && printf '  budget reached: %d candidate(s) were not started and remain for the next run.\n' "$N_LEFT"
printf '  Retained entries are never considered here.\n'

[ "$N_FAILED" -eq 0 ] || exit 1
exit 0
