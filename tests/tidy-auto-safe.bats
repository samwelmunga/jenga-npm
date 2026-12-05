#!/usr/bin/env bats
# bats file_tags=tier:integration
#
# j.tidy --auto-safe: the unattended, deleting entry point (E107_S05_T03, for E107_S05_T02).
#
# THIS SUITE'S SUBJECT DELETES THINGS WITH NOBODY WATCHING, so read the isolation rules first.
#
#   - Every case builds its own throwaway git repository (a `main` branch, real worktrees, real
#     branches) under $BATS_TEST_TMPDIR, with its own TMPDIR, lock directory and events file, and the
#     global/system git config neutralised. Nothing here touches this repository's worktrees,
#     branches or processes. `auto()` refuses to run the subject from a directory outside the
#     fixture, and every invocation passes --repo, --lock-dir and --events-file, so a run can never
#     fall back to this repository's own project/logs/events.json or lock.
#   - The only process this suite signals is the one it started itself (LIVE_PID), in teardown.
#   - auto-safe.sh is committed mode 644. It is run as `bash <path>` and this suite NEVER chmods it.
#   - A wrapper `git` on the subject's PATH logs every git call, then execs the real git. That is
#     what lets the suite assert that `-D` never appears, that `branch -d` does, and that the only
#     `--force` is the remove guard's own `worktree remove --force` (issued by
#     scripts/worktree-remove-guard.sh AFTER its liveness check, on a path the run was entitled to
#     remove). The log is asserted non-empty first, so a wrapper that is not on the PATH cannot make
#     those "never" assertions pass vacuously.
#   - Every case that asserts a removal also asserts that its bystanders (retained entries in the
#     same fixture) are still there. The dangerous failure is a false positive.
#
# THE CLASSIFIER SEAM. auto-safe.sh finds classify.sh and reap.sh next to itself first. make_stage()
# copies the scripts into a staging directory inside the fixture and puts a wrapper classify.sh in
# front of the real one (kept as classify-real.sh): the wrapper runs the real classifier and then
# rewrites verdicts to `reclaimable` for the names in STUB_RECLAIM_NAMES (or for everything when
# STUB_RECLAIM_ALL=1), stripping the `excluded:` prefix. reap.sh's per-entry re-verification goes
# through the same wrapper, so the lie is consistent and only the remove guard stands in the way.
# That is used twice: to reach the guard's refusal on a genuinely live worktree, and for the
# anti-vacuity probe at the end of the file.
#
load helpers/assertions

bats_require_minimum_version 1.5.0

REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
TIDY_DIR="$REPO_ROOT/skills/j-tidy/scripts"
AUTO="$TIDY_DIR/auto-safe.sh"

setup() {
  command -v jq >/dev/null 2>&1 || skip "jq is required to read the event log"
  BASE="$BATS_TEST_TMPDIR/venue"
  mkdir -p "$BASE/tmp" "$BASE/wt" "$BASE/bin"
  # Physically resolved: git records worktree paths symlink-resolved (/var -> /private/var on macOS).
  BASE="$(CDPATH='' cd -P -- "$BASE" && pwd -P)"
  FIX="$BASE/repo"
  WTDIR="$BASE/wt"
  BIN="$BASE/bin"
  CALLLOG="$BASE/git-calls.log"
  EVENTS="$BASE/events.jsonl"
  LOCKD="$BASE/lock.d"
  AUTO_SCRIPT="$AUTO"
  export TMPDIR="$BASE/tmp"
  export GIT_CONFIG_GLOBAL=/dev/null
  export GIT_CONFIG_SYSTEM=/dev/null
  unset GIT_DIR GIT_WORK_TREE
  unset WORKTREE_REMOVE_FORCE_IGNORE_LIVENESS
  unset STUB_RECLAIM_ALL STUB_RECLAIM_NAMES
  LIVE_PID=""

  git init -q -b main "$FIX"
  git -C "$FIX" config user.email test@example.com
  git -C "$FIX" config user.name Test
  git -C "$FIX" config commit.gpgsign false
  git -C "$FIX" config core.hooksPath /dev/null
  printf 'base\n' > "$FIX/base.txt"
  git -C "$FIX" add base.txt
  git -C "$FIX" commit -qm "base"

  # The logging git wrapper. argv goes in the first TAB field; when a force-like flag is present the
  # second field carries the parent's command line, so a forced call can be traced to its caller.
  REAL_GIT="$(command -v git)"
  cat > "$BIN/git" <<EOF
#!/bin/sh
parent=""
for a in "\$@"; do
  case "\$a" in --force|-f|-D|-df|-fd|-Df|-fD) parent="\$(ps -o command= -p "\$PPID" 2>/dev/null | tr '\n' ' ')" ;; esac
done
printf '%s\t%s\n' "\$*" "\$parent" >> "\$GIT_CALL_LOG"
exec "$REAL_GIT" "\$@"
EOF
  chmod +x "$BIN/git"   # the wrapper in the fixture, not auto-safe.sh
}

teardown() {
  # Only the process this test started itself.
  if [ -n "${LIVE_PID:-}" ]; then
    kill "$LIVE_PID" 2>/dev/null
    wait "$LIVE_PID" 2>/dev/null
  fi
  [ -n "${BASE:-}" ] && [ -d "$BASE" ] && rm -rf "$BASE"
  return 0
}

# ---------------------------------------------------------------------------
# fixture helpers
# ---------------------------------------------------------------------------

merged() {
  git -C "$FIX" checkout -q -b "$1" main
  printf '%s\n' "$1" > "$FIX/$1.txt"
  git -C "$FIX" add "$1.txt"
  git -C "$FIX" commit -qm "$1 work"
  git -C "$FIX" checkout -q main
  git -C "$FIX" merge -q --no-ff -m "merge $1" "$1"
}

unmerged() {
  git -C "$FIX" checkout -q -b "$1" main
  printf '%s\n' "$1" > "$FIX/$1.txt"
  git -C "$FIX" add "$1.txt"
  git -C "$FIX" commit -qm "$1 work"
  git -C "$FIX" checkout -q main
}

squashed() {
  git -C "$FIX" checkout -q -b "$1" main
  printf 'one\n' > "$FIX/$1.txt"
  git -C "$FIX" add "$1.txt"
  git -C "$FIX" commit -qm "$1 part 1"
  printf 'one\ntwo\n' > "$FIX/$1.txt"
  git -C "$FIX" commit -qam "$1 part 2"
  git -C "$FIX" checkout -q main
  git -C "$FIX" merge -q --squash "$1" >/dev/null 2>&1 || true
  git -C "$FIX" commit -qm "task($1): squashed"
}

add_wt() { git -C "$FIX" worktree add -q "$WTDIR/$1" "$1"; }

wt_exists()     { git -C "$FIX" worktree list --porcelain | grep -q "^worktree $WTDIR/$1$"; }
branch_exists() { git -C "$FIX" show-ref --verify --quiet "refs/heads/$1"; }

# The full set of entries the classifier must leave alone, plus two it may remove (wt-merged is the
# proof that the run did act, wt-stand is only used by the stand-in case).
full_fixture() {
  merged wt-merged
  merged wt-dirty
  merged wt-untracked
  merged wt-live
  unmerged wt-unmerged
  unmerged br-unmerged
  add_wt wt-merged
  add_wt wt-dirty
  add_wt wt-untracked
  add_wt wt-live
  add_wt wt-unmerged
  printf 'uncommitted edit\n' > "$WTDIR/wt-dirty/base.txt"
  printf 'only an untracked file\n' > "$WTDIR/wt-untracked/scratch.tmp"
  start_live
}

# A real process whose cwd is inside wt-live. It is started after the worktree exists and we wait
# until the repository's own liveness check sees it, so the case cannot pass because the process
# had not started yet.
start_live() {
  ( cd "$WTDIR/wt-live" && exec sleep 900 >/dev/null 2>&1 3>&- </dev/null ) &
  LIVE_PID=$!
  local i=0 seen=0
  while [ "$i" -lt 60 ]; do
    if ! "$REPO_ROOT/scripts/check-worktree-liveness.sh" "$WTDIR/wt-live" >/dev/null 2>&1; then
      seen=1
      break
    fi
    i=$((i + 1))
    sleep 0.2
  done
  [ "$seen" -eq 1 ] || { echo "the liveness check never saw PID $LIVE_PID" >&2; return 1; }
}

# ---------------------------------------------------------------------------
# running the subject
# ---------------------------------------------------------------------------

# _auto_sub <cwd> [args...] - runs in the fixture only; the guard below is what makes "never against
# the real repository" structural rather than a promise.
_auto_sub() {
  local dir="$1"; shift
  case "$dir" in
    "$BASE"/*) ;;
    *) echo "refusing to run auto-safe.sh outside the fixture: $dir" >&2; return 99 ;;
  esac
  cd "$dir" || return 98
  export PATH="$BIN:$PATH" GIT_CALL_LOG="$CALLLOG"
  bash "$AUTO_SCRIPT" "$@"
}

# auto <cwd> [args...]: always passes --lock-dir and --events-file. Stashes stdout/stderr/status
# because every later `run` overwrites $output.
auto() {
  local dir="$1"; shift
  : > "$CALLLOG"
  run --separate-stderr _auto_sub "$dir" "$@" --lock-dir "$LOCKD" --events-file "$EVENTS"
  AUTOOUT="$output"
  AUTOERR="$stderr"
  AUTOSTATUS="$status"
}

# auto_fix [args...]: from the primary checkout, with --repo spelled out as well.
auto_fix() { auto "$FIX" --repo "$FIX" "$@"; }

# ---------------------------------------------------------------------------
# assertions
# ---------------------------------------------------------------------------

# An action line is what reap.sh prints for an entry it acted on or tried to act on.
ACTION_RE='^(removed|removed-worktree-branch-kept|branch-deleted|branch-kept|refused|failed|would-remove)$'

has_action() {   # <verb> <name>
  printf '%s\n' "$AUTOOUT" | awk -F'\t' -v v="$1" -v n="$2" 'NF == 5 && $1 == v && $2 == n { hit = 1 } END { exit hit ? 0 : 1 }'
}

no_action_for() {   # <name>
  printf '%s\n' "$AUTOOUT" | awk -F'\t' -v n="$1" -v re="$ACTION_RE" 'NF == 5 && $2 == n && $1 ~ re { hit = 1 } END { exit hit ? 1 : 0 }'
}

# THE retained-entry assertion. It is deliberately one helper used both for the real classifier
# (where it must hold) and for the anti-vacuity probe (where it must NOT): a worktree is "left
# alone" when its directory is still there AND the run never acted on, or tried to act on, it.
left_alone() {   # <name> <path>
  [ -d "$2" ] || return 1
  no_action_for "$1"
}

branch_left_alone() {   # <name>
  branch_exists "$1" || return 1
  no_action_for "$1"
}

# Every retained entry of full_fixture(), in one place.
assert_retained_entries_left_alone() {
  left_alone wt-dirty "$WTDIR/wt-dirty" || { echo "dirty worktree was not left alone" >&2; return 1; }
  [ "$(cat "$WTDIR/wt-dirty/base.txt")" = "uncommitted edit" ] || { echo "dirty edit was lost" >&2; return 1; }
  left_alone wt-untracked "$WTDIR/wt-untracked" || { echo "untracked-only worktree was not left alone" >&2; return 1; }
  [ -f "$WTDIR/wt-untracked/scratch.tmp" ] || { echo "untracked file was lost" >&2; return 1; }
  left_alone wt-live "$WTDIR/wt-live" || { echo "live worktree was not left alone" >&2; return 1; }
  left_alone wt-unmerged "$WTDIR/wt-unmerged" || { echo "unmerged worktree was not left alone" >&2; return 1; }
  branch_left_alone wt-unmerged || { echo "unmerged worktree branch was not left alone" >&2; return 1; }
  branch_left_alone br-unmerged || { echo "unmerged branch-only entry was not left alone" >&2; return 1; }
  left_alone main "$FIX" || { echo "primary checkout was not left alone" >&2; return 1; }
  branch_exists main || { echo "main branch is gone" >&2; return 1; }
}

event_count() {
  if [ -f "$EVENTS" ]; then wc -l < "$EVENTS" | tr -d ' '; else echo 0; fi
}

ev() { tail -n 1 "$EVENTS" | jq -r ".$1"; }

# Exactly one tidy_auto_safe event, with the given outcome.
assert_one_event() {   # <outcome>
  [ "$(event_count)" = "1" ] || { echo "expected exactly 1 event, found $(event_count)" >&2; return 1; }
  [ "$(ev event)" = "tidy_auto_safe" ] || { echo "wrong event type: $(ev event)" >&2; return 1; }
  [ "$(ev outcome)" = "$1" ] || { echo "outcome is $(ev outcome), expected $1" >&2; return 1; }
}

# The call log is non-empty (so "never" assertions cannot be vacuous), contains no -D in any form,
# and every forced call is the remove guard's own `worktree remove --force <path>`.
assert_git_calls_safe() {
  [ -s "$CALLLOG" ] || { echo "no git calls were logged: the wrapper is not on the subject's PATH" >&2; return 1; }
  if awk -F'\t' '$1 ~ /(^| )-[A-Za-z]*D[A-Za-z]*( |$)/ { hit = 1 } END { exit hit ? 0 : 1 }' "$CALLLOG"; then
    echo "a -D appeared in the git call log:" >&2; cat "$CALLLOG" >&2; return 1
  fi
  if awk -F'\t' '$1 ~ /(^| )--force-delete( |$)/ { hit = 1 } END { exit hit ? 0 : 1 }' "$CALLLOG"; then
    echo "--force-delete appeared in the git call log" >&2; return 1
  fi
  if ! awk -F'\t' '
        $1 ~ /(^| )(--force|-f|-[A-Za-z]*f[A-Za-z]*)( |$)/ {
          if ($1 !~ /^worktree remove --force / || $2 !~ /worktree-remove-guard\.sh/) bad = 1
        }
        END { exit bad ? 1 : 0 }' "$CALLLOG"; then
    echo "a force-like flag was used outside the remove guard's own removal:" >&2; cat "$CALLLOG" >&2; return 1
  fi
}

# The set of paths git was asked to remove (necessarily by the guard, see above) equals the given set.
assert_guard_removed_exactly() {   # <path>...
  local got want
  got="$(awk -F'\t' '$1 ~ /^worktree remove --force / { sub(/^worktree remove --force /, "", $1); print $1 }' "$CALLLOG" | LC_ALL=C sort)"
  want="$(printf '%s\n' "$@" | LC_ALL=C sort)"
  [ "$got" = "$want" ] || { printf 'guard removals differ\nwanted:\n%s\ngot:\n%s\n' "$want" "$got" >&2; return 1; }
}

branch_d_called_for() { awk -F'\t' -v n="$1" '$1 == "branch -d " n { hit = 1 } END { exit hit ? 0 : 1 }' "$CALLLOG"; }

# ---------------------------------------------------------------------------
# staging for the classifier seam
# ---------------------------------------------------------------------------

make_stage() {
  STAGE="$BASE/stage"
  local sd="$STAGE/skills/j-tidy/scripts"
  mkdir -p "$sd"
  cp "$TIDY_DIR/auto-safe.sh" "$TIDY_DIR/reap.sh" "$TIDY_DIR/target-ref.sh" "$sd/"
  cp "$TIDY_DIR/classify.sh" "$sd/classify-real.sh"
  # scripts/ is linked, so the REAL remove guard, liveness check and event helper are what run.
  ln -s "$REPO_ROOT/scripts" "$STAGE/scripts"
  cat > "$sd/classify.sh" <<'EOF'
#!/usr/bin/env bash
# Test wrapper: run the real classifier, then lie about the verdict for the chosen entries.
set -o pipefail
bash "$(dirname "$0")/classify-real.sh" "$@" | awk -F'\t' -v OFS='\t' \
  -v all="${STUB_RECLAIM_ALL:-0}" -v names="${STUB_RECLAIM_NAMES:-}" '
  BEGIN { n = split(names, a, ","); for (i = 1; i <= n; i++) w[a[i]] = 1 }
  substr($0, 1, 1) != "#" && NF >= 10 && (all == "1" || ($2 in w)) {
    $6 = "reclaimable"; sub(/^excluded: /, "STUB-unexcluded: ", $10)
  }
  { print }'
EOF
  AUTO_SCRIPT="$sd/auto-safe.sh"
}

# ===========================================================================
# the script itself
# ===========================================================================

@test "auto-safe.sh is run through bash from the repository tree and passes bash -n" {
  [ -f "$AUTO" ]
  run bash -n "$AUTO"
  [ "$status" -eq 0 ]
}

@test "it contains none of the bypasses: no -D, no worktree remove, no override, no --confirm" {
  # Comment lines are stripped first: the header documents what the script does NOT do.
  run bash -c "grep -v '^[[:space:]]*#' '$AUTO'"
  local code="$output"
  assert_not_contains "$code" "git worktree remove"
  assert_not_contains "$code" "--force"
  assert_not_contains "$code" "--confirm"
  assert_not_contains "$code" "FORCE_IGNORE_LIVENESS"
  assert_not_contains "$code" "branch -D"
}

# ===========================================================================
# removal of provably safe entries
# ===========================================================================

@test "a merged, clean, idle worktree is removed and its branch is deleted with git branch -d" {
  merged wt-merged
  add_wt wt-merged
  unmerged wt-bystander
  add_wt wt-bystander

  auto_fix
  [ "$AUTOSTATUS" -eq 0 ]
  has_action removed wt-merged

  run wt_exists wt-merged
  [ "$status" -ne 0 ]
  [ ! -d "$WTDIR/wt-merged" ]
  run branch_exists wt-merged
  [ "$status" -ne 0 ]

  # the branch went through -d, never -D, and the only forced call is the guard's own removal
  branch_d_called_for wt-merged
  assert_git_calls_safe
  assert_guard_removed_exactly "$WTDIR/wt-merged"

  # bystander untouched
  left_alone wt-bystander "$WTDIR/wt-bystander"
  branch_exists wt-bystander
  assert_one_event removed
  [ "$(ev removed)" = "1" ]
  [ "$(ev refused)" = "0" ]
  [ "$(ev failed)" = "0" ]
}

@test "a merged branch with no worktree is deleted with -d, and an unmerged one is kept" {
  merged br-merged
  unmerged br-unmerged

  auto_fix
  [ "$AUTOSTATUS" -eq 0 ]
  has_action branch-deleted br-merged
  run branch_exists br-merged
  [ "$status" -ne 0 ]
  branch_d_called_for br-merged
  assert_git_calls_safe

  branch_left_alone br-unmerged
  assert_one_event removed
  [ "$(ev branches_deleted)" = "1" ]
  [ "$(ev removed)" = "0" ]
}

@test "a squash-merged entry is removed on content, and git's refusal to -d its branch is kept, not forced" {
  squashed wt-squash
  add_wt wt-squash
  unmerged wt-bystander
  add_wt wt-bystander

  auto_fix
  [ "$AUTOSTATUS" -eq 0 ]
  # not an ancestor of main, yet reclaimable because every line of it is already there
  has_action removed-worktree-branch-kept wt-squash
  run wt_exists wt-squash
  [ "$status" -ne 0 ]
  [ ! -d "$WTDIR/wt-squash" ]
  # git -d refuses a squash-merged branch (not an ancestor); the run does not fall back to -D
  branch_exists wt-squash
  branch_d_called_for wt-squash
  assert_git_calls_safe
  assert_guard_removed_exactly "$WTDIR/wt-squash"

  left_alone wt-bystander "$WTDIR/wt-bystander"
  assert_one_event partial
  [ "$(ev partial)" = "1" ]
  [ "$(ev removed)" = "0" ]
}

# ===========================================================================
# retained entries survive
# ===========================================================================

@test "every retained entry survives: dirty, untracked-only, live process, unmerged, branch-only unmerged, primary" {
  full_fixture

  auto_fix
  [ "$AUTOSTATUS" -eq 0 ]

  # The run did act (so "nothing was removed" is not why the retained entries are intact)...
  has_action removed wt-merged
  [ ! -d "$WTDIR/wt-merged" ]
  assert_contains "$AUTOOUT" "Retained entries are never considered here."
  # ...and left every retained entry alone.
  assert_retained_entries_left_alone
  # the live process is still running
  kill -0 "$LIVE_PID"

  assert_git_calls_safe
  assert_guard_removed_exactly "$WTDIR/wt-merged"
  assert_one_event removed
  [ "$(ev candidates)" = "1" ]
  [ "$(ev removed)" = "1" ]
  [ "$(ev refused)" = "0" ]
  [ "$(ev failed)" = "0" ]
}

@test "the worktree the run stands in is left alone, while another merged worktree is removed" {
  merged wt-other
  # wt-stand is a fresh branch at main's tip: git branch -d (run from inside it) then sees wt-other
  # as merged, and without the stand-in exclusion the classifier would call wt-stand reclaimable.
  git -C "$FIX" branch wt-stand main
  add_wt wt-stand
  add_wt wt-other

  # no --repo: the run's cwd IS the worktree, which is what makes it "the one this run stands in"
  auto "$WTDIR/wt-stand"
  [ "$AUTOSTATUS" -eq 0 ]
  has_action removed wt-other
  [ ! -d "$WTDIR/wt-other" ]
  left_alone wt-stand "$WTDIR/wt-stand"
  branch_exists wt-stand
  left_alone main "$FIX"
  assert_git_calls_safe
  assert_guard_removed_exactly "$WTDIR/wt-other"
  assert_one_event removed
}

# ===========================================================================
# the lock
# ===========================================================================

@test "a held lock gives 'skipped: run-in-progress' and removes nothing" {
  merged wt-merged
  add_wt wt-merged
  mkdir -p "$LOCKD"
  date +%s > "$LOCKD/started"

  auto_fix
  [ "$AUTOSTATUS" -eq 0 ]
  assert_contains "$AUTOOUT" "skipped: run-in-progress"
  left_alone wt-merged "$WTDIR/wt-merged"
  branch_exists wt-merged
  # not even classified: no worktree enumeration reached git
  [ ! -s "$CALLLOG" ] || [ "$(grep -c '^worktree' "$CALLLOG")" = "0" ]
  # someone else's lock is left where it was
  [ -d "$LOCKD" ]
  assert_one_event skipped
  [ "$(ev reason)" = "run-in-progress" ]
  [ "$(ev removed)" = "0" ]
}

@test "a lock older than --stale-seconds is reclaimed, the run proceeds and the lock is released" {
  merged wt-merged
  add_wt wt-merged
  mkdir -p "$LOCKD"
  printf '1\n' > "$LOCKD/started"

  auto_fix --stale-seconds 60
  [ "$AUTOSTATUS" -eq 0 ]
  has_action removed wt-merged
  [ ! -d "$LOCKD" ]
  assert_one_event removed
}

@test "the lock is released after a normal run, so the next run is not skipped" {
  merged wt-merged
  add_wt wt-merged

  auto_fix
  [ ! -d "$LOCKD" ]
  auto_fix
  [ "$AUTOSTATUS" -eq 0 ]
  assert_not_contains "$AUTOOUT" "run-in-progress"
  [ "$(event_count)" = "2" ]
}

# ===========================================================================
# the time budget, dry run, events, errors
# ===========================================================================

@test "--max-seconds 0 starts no entry, removes nothing and reports the remainder" {
  merged wt-a
  merged wt-b
  add_wt wt-a
  add_wt wt-b

  auto_fix --max-seconds 0
  [ "$AUTOSTATUS" -eq 0 ]
  left_alone wt-a "$WTDIR/wt-a"
  left_alone wt-b "$WTDIR/wt-b"
  branch_exists wt-a
  branch_exists wt-b
  assert_contains "$AUTOOUT" "budget reached: 2 candidate(s) were not started"
  assert_one_event budget-exceeded
  [ "$(ev remaining)" = "2" ]
  [ "$(ev candidates)" = "2" ]
  [ "$(ev removed)" = "0" ]
  [ "$(ev max_seconds)" = "0" ]
  # nothing was removed, so the call log carries neither a removal nor a branch deletion
  assert_git_calls_safe
  assert_guard_removed_exactly
}

@test "--dry-run removes nothing, takes no lock and writes no event" {
  merged wt-merged
  add_wt wt-merged
  unmerged wt-unmerged
  add_wt wt-unmerged

  auto_fix --dry-run
  [ "$AUTOSTATUS" -eq 0 ]
  has_action would-remove wt-merged
  assert_contains "$AUTOOUT" "dry run - nothing was touched"
  # would-remove is an action line by design, so wt-merged is checked for presence, not left_alone
  [ -d "$WTDIR/wt-merged" ]
  left_alone wt-unmerged "$WTDIR/wt-unmerged"
  branch_exists wt-merged
  [ ! -e "$EVENTS" ]
  [ ! -e "$LOCKD" ]
  # a dry run reached git (so the log assertions below mean something) but never removed or deleted
  [ -s "$CALLLOG" ]
  assert_git_calls_safe
  assert_guard_removed_exactly
  if grep -q '^branch -d' "$CALLLOG"; then echo "a dry run deleted a branch" >&2; return 1; fi
}

@test "exactly one tidy_auto_safe event per run, carrying the counts and a timestamp" {
  merged wt-merged
  add_wt wt-merged

  auto_fix
  assert_one_event removed
  [ "$(ev caller)" = "j.tidy" ]
  [ "$(ev dry_run)" = "false" ]
  [ "$(ev max_seconds)" = "300" ]
  run bash -c "tail -n 1 '$EVENTS' | jq -e '.date | test(\"^[0-9]{4}-[0-9]{2}-[0-9]{2}T\")'"
  [ "$status" -eq 0 ]

  # a second run adds exactly one more line; nothing left to do this time
  auto_fix --caller job:tidy
  [ "$(event_count)" = "2" ]
  [ "$(ev outcome)" = "nothing-to-do" ]
  [ "$(ev caller)" = "job:tidy" ]
}

@test "usage errors exit 2 and append no event" {
  auto_fix --max-seconds abc
  [ "$AUTOSTATUS" -eq 2 ]
  auto_fix --bogus
  [ "$AUTOSTATUS" -eq 2 ]
  auto_fix --caller 'bad name'
  [ "$AUTOSTATUS" -eq 2 ]
  # the confirm and force modes of reap.sh are not reachable from here
  auto_fix --confirm wt-merged
  [ "$AUTOSTATUS" -eq 2 ]
  auto_fix --force
  [ "$AUTOSTATUS" -eq 2 ]
  [ ! -e "$EVENTS" ]
}

@test "an unreadable repository exits 3, removes nothing and appends one error event" {
  merged wt-merged
  add_wt wt-merged
  mkdir -p "$BASE/plain-dir"
  # the scratch directory must not be inside some repository, or "not a repo" would be false
  if git -C "$BASE/plain-dir" rev-parse --git-dir >/dev/null 2>&1; then skip "scratch directory is inside a git repository"; fi

  auto "$BASE/plain-dir" --repo "$BASE/not-a-repo"
  [ "$AUTOSTATUS" -eq 3 ]
  assert_one_event error
  left_alone wt-merged "$WTDIR/wt-merged"

  rm -f "$EVENTS"
  auto "$BASE/plain-dir" --repo "$BASE/plain-dir"
  [ "$AUTOSTATUS" -eq 3 ]
  assert_one_event error
  left_alone wt-merged "$WTDIR/wt-merged"
}

# ===========================================================================
# the guard
# ===========================================================================

@test "a guard refusal on a live worktree is reported as refused, not retried, and the worktree survives" {
  # The real classifier would never offer a live worktree (it is `retained`), so this case reaches
  # the guard through the seam: the staged classifier calls wt-live reclaimable, as it would if the
  # process had started in the window after classification. The REAL guard is what refuses.
  merged wt-merged
  merged wt-live
  add_wt wt-merged
  add_wt wt-live
  start_live
  make_stage
  export STUB_RECLAIM_NAMES=wt-live

  auto_fix
  [ "$AUTOSTATUS" -eq 0 ]
  has_action refused wt-live
  assert_contains "$AUTOOUT" "not retried with force"
  # exactly one line about it: no second attempt
  [ "$(printf '%s\n' "$AUTOOUT" | awk -F'\t' 'NF == 5 && $2 == "wt-live"' | wc -l | tr -d ' ')" = "1" ]
  [ -d "$WTDIR/wt-live" ]
  branch_exists wt-live
  kill -0 "$LIVE_PID"

  # the plain merged entry in the same run was still removed, so the refusal did not stop the pass
  has_action removed wt-merged
  [ ! -d "$WTDIR/wt-merged" ]
  assert_git_calls_safe
  assert_guard_removed_exactly "$WTDIR/wt-merged"

  assert_one_event refused
  [ "$(ev refused)" = "1" ]
  [ "$(ev removed)" = "1" ]
  [ "$(ev failed)" = "0" ]
}

# ===========================================================================
# anti-vacuity probe
# ===========================================================================

@test "ANTI-VACUITY: with the classifier stubbed to reclaim everything, the retained-entry assertions FAIL" {
  # The retained-entry cases above prove "the run did not touch X". That proof is worth nothing if
  # the assertion would also pass when the run DID touch X. So: stub the classifier (through the
  # seam documented at the top of this file) to call every entry reclaimable, run the same fixture,
  # and run the SAME left_alone helper on the same entries. Each must now report "not left alone".
  full_fixture
  make_stage
  export STUB_RECLAIM_ALL=1

  auto_fix
  # (the exit status is irrelevant here: refusals and git's own errors are what this run produces)

  # Control: the helper is able to say yes. A directory that exists and was never named by the run
  # is "left alone", so a helper that always fails (or always passes) cannot satisfy this file.
  left_alone "an-entry-the-run-never-named" "$WTDIR"

  # Each retained entry is now acted on, so the SAME assertion fails for it:
  run left_alone wt-dirty "$WTDIR/wt-dirty"
  [ "$status" -ne 0 ]
  run left_alone wt-untracked "$WTDIR/wt-untracked"
  [ "$status" -ne 0 ]
  run left_alone wt-unmerged "$WTDIR/wt-unmerged"
  [ "$status" -ne 0 ]
  run left_alone wt-live "$WTDIR/wt-live"
  [ "$status" -ne 0 ]
  run left_alone main "$FIX"
  [ "$status" -ne 0 ]
  run branch_left_alone br-unmerged
  [ "$status" -ne 0 ]
  # and the grouped assertion used by the real case fails as a whole
  run assert_retained_entries_left_alone
  [ "$status" -ne 0 ]

  # What the stubbed run actually did, so the failures above are not an artefact of the helper:
  # the dirty and untracked-only trees were force-removed, the unmerged work lost its worktree,
  # while the live worktree, the primary and the unmerged branches were saved only by the guard
  # and by git's own `branch -d`, which are exactly the second lines of defence the classifier
  # is there to avoid depending on.
  has_action removed wt-dirty
  [ ! -d "$WTDIR/wt-dirty" ]
  has_action removed wt-untracked
  [ ! -d "$WTDIR/wt-untracked" ]
  [ ! -d "$WTDIR/wt-unmerged" ]
  has_action refused wt-live
  [ -d "$WTDIR/wt-live" ]
  [ -d "$FIX" ]
  branch_exists main
  branch_exists wt-unmerged
  branch_exists br-unmerged
  # the guard-only `--force` rule still holds even in the worst case
  assert_git_calls_safe
}
