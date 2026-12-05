#!/usr/bin/env bats
# bats file_tags=tier:integration
#
# Coverage for skills/j-reap/scripts/classify.sh and reap.sh (E44_S12_T05).
#
# What this suite protects: j.reap ends the processes a finished task left in its worktree, and it must never end
# anything else. Most cases are therefore safety cases (what is NOT killed), plus an anti-vacuity probe that proves
# the safety cases fail when the classifier is replaced by a "reap everything" stub.
#
# Isolation and safety:
#   - Every fixture is a temp git repo under $BATS_TEST_TMPDIR. --reap is never run against the real checkout.
#   - Fixture processes are real `while true; do sleep 1; done` loops, each started in its OWN process group (reap.sh
#     retains anything in the invoker's group as own-session) and tagged with a unique argv word. teardown signals
#     only pids that start_loop recorded and whose command line still carries that tag, plus the direct children of
#     such a pid. It never signals any other pid.
#   - Fixture processes are started with fd 3 closed, otherwise bats waits for them forever.
#
# Condition (a) "outside-worktree" cannot be reached through the real scripts/check-worktree-liveness.sh, which prints
# the path it was queried with rather than each process's own cwd (E44_S12_T01 rapport, remark 2). Case 3 therefore
# uses a liveness stub that wraps the real script and adds one line rooted elsewhere.
#
# Cost: each classification runs `lsof +D` over the fixture worktree (a few seconds on a loaded machine), and a --reap
# run classifies twice. The suite keeps --reap runs to the minimum each case needs.

bats_require_minimum_version 1.5.0

REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
CLASSIFY_REAL="$REPO_ROOT/skills/j-reap/scripts/classify.sh"
REAP="$REPO_ROOT/skills/j-reap/scripts/reap.sh"
LIVENESS_REAL="$REPO_ROOT/scripts/check-worktree-liveness.sh"
TASK="E99_S01_T01"

# ---------------------------------------------------------------------------
# fixture plumbing
# ---------------------------------------------------------------------------

setup() {
  T="$(cd "$BATS_TEST_TMPDIR" && pwd -P)"
  FX="$T/repo"
  OUTSIDE="$T/outside"
  EVENTS="$T/events.jsonl"
  FX_PIDS="$T/fixture-pids"
  : > "$FX_PIDS"
  WT="$FX/.claude/worktrees/$TASK-fixture"
  mkdir -p "$FX/project/board/tasks" "$OUTSIDE"
  git -C "$FX" init -q .
  printf -- '---\nid: %s\nstatus: Passed\n---\n' "$TASK" > "$FX/project/board/tasks/${TASK}_fixture.md"
  git -C "$FX" add -A
  git -C "$FX" -c core.hooksPath=/dev/null -c user.email=fixture@example.invalid -c user.name=fixture \
    commit -q -m "fixture"
  git -C "$FX" -c core.hooksPath=/dev/null worktree add -q "$WT" -b "$TASK-fixture"
  WT="$(cd "$WT" && pwd -P)"

  export JENGA_PROJECT_ROOT="$FX"
  export JENGA_REAP_EVENTS_FILE="$EVENTS"
  unset JENGA_LIVENESS_SCRIPT JENGA_CLASSIFY_SCRIPT JENGA_REAP_CALLER BASH_ENV
}

# ps stat that is not a zombie: a killed child of this shell stays a zombie until bats reaps it, and reap.sh treats a
# zombie as gone, so this suite does too.
is_alive() {
  local st
  st="$(ps -o stat= -p "$1" 2>/dev/null | tr -d ' ')"
  [ -n "$st" ] || return 1
  case "$st" in Z*) return 1 ;; esac
  return 0
}

wait_gone() { # wait_gone <pid> [tenths of a second]
  local i
  for i in $(seq 1 "${2:-50}"); do
    is_alive "$1" || return 0
    sleep 0.1
  done
  return 1
}

# start_loop <varname> <cwd> [ignore-term]: start a forgotten wait loop with the given cwd, in its own process group.
# The pid is stored in <varname>. Returns 99 when the fixture itself could not be started (a setup error, never an
# assertion failure).
start_loop() {
  local _var="$1" _dir="$2" _mode="${3:-}" _tag _script _pid _i _comm _pg
  _tag="reapfixture${BATS_TEST_NUMBER:-0}x${RANDOM}${RANDOM}"
  _script='while true; do sleep 1; done'
  if [ "$_mode" = "ignore-term" ]; then _script="trap '' TERM; $_script"; fi
  ( cd "$_dir" && exec perl -e 'use POSIX (); POSIX::setpgid(0, 0) or die; exec @ARGV or die' \
      bash -c "$_script" "$_tag" ) 3>&- >/dev/null 2>&1 </dev/null &
  _pid=$!
  printf '%s\t%s\n' "$_pid" "$_tag" >> "$FX_PIDS"
  for _i in $(seq 1 60); do
    _comm="$(ps -o comm= -p "$_pid" 2>/dev/null)"
    _pg="$(ps -o pgid= -p "$_pid" 2>/dev/null | tr -d ' ')"
    case "$_comm" in */bash|bash) [ "$_pg" = "$_pid" ] && break ;; esac
    sleep 0.1
  done
  case "$_comm" in */bash|bash) ;; *) echo "fixture loop did not start (_comm='$_comm')" >&2; return 99 ;; esac
  [ "$_pg" = "$_pid" ] || { echo "fixture loop is not its own process group leader (pgid '$_pg', pid $_pid)" >&2; return 99; }
  printf -v "$_var" '%s' "$_pid"
}

# Kill exactly the fixture processes this test started. A pid is signalled only when its command line still carries
# the tag recorded for it; a pid that is gone or was reused is skipped.
kill_fixtures() {
  local pid tag cmd kids k
  [ -f "$FX_PIDS" ] || return 0
  while IFS="$(printf '\t')" read -r pid tag; do
    [ -n "$pid" ] && [ -n "$tag" ] || continue
    cmd="$(ps -o command= -p "$pid" 2>/dev/null)" || cmd=""
    case "$cmd" in *"$tag"*) ;; *) continue ;; esac
    kids="$(pgrep -P "$pid" 2>/dev/null)"
    kill -KILL "$pid" 2>/dev/null
    for k in $kids; do kill -KILL "$k" 2>/dev/null; done
  done < "$FX_PIDS"
}

# Between cases of one test: kill the fixtures, forget them, and reset the board status, events and cwd.
reset_fixture() {
  kill_fixtures
  : > "$FX_PIDS"
  set_status "Passed"
  rm -f "$EVENTS"
  unset JENGA_LIVENESS_SCRIPT JENGA_CLASSIFY_SCRIPT
}

teardown() {
  local pid tag left i
  cd "$T" 2>/dev/null || cd /
  kill_fixtures
  # No fixture process may outlive its test, whether the test passed or failed.
  left=""
  for i in $(seq 1 40); do
    left=""
    if [ -f "$FX_PIDS" ]; then
      while IFS="$(printf '\t')" read -r pid tag; do
        [ -n "$tag" ] || continue
        for p in $(pgrep -f "$tag" 2>/dev/null); do
          is_alive "$p" && left="$left $p"
        done
      done < "$FX_PIDS"
    fi
    [ -z "$left" ] && break
    sleep 0.1
  done
  if [ -n "$left" ]; then
    echo "teardown: fixture process(es) still alive:$left" >&2
    return 1
  fi
  return 0
}

set_status() { # set_status <status>
  printf -- '---\nid: %s\nstatus: %s\n---\n' "$TASK" "$1" > "$FX/project/board/tasks/${TASK}_fixture.md"
}

# classification of a pid in a classify.sh / reap.sh JSON document: reapable, retained, or absent.
# reap.sh --json has `would_reap` and `retained`; classify.sh has `candidates`.
cls_of() { # cls_of <json> <pid>: classify.sh document
  printf '%s' "$1" | jq -r --argjson p "$2" '[.candidates[] | select(.pid == $p)][0].classification // "absent"'
}
reason_of() { # reason_of <json> <pid>: classify.sh document
  printf '%s' "$1" | jq -r --argjson p "$2" '[.candidates[] | select(.pid == $p)][0].reason // "absent"'
}
in_would() { # in_would <reap json> <pid>
  printf '%s' "$1" | jq -e --argjson p "$2" '[.would_reap[] | select(.pid == $p)] | length > 0' >/dev/null
}
retained_reason() { # retained_reason <reap json> <pid>
  printf '%s' "$1" | jq -r --argjson p "$2" '[.retained[] | select(.pid == $p)][0].reason // "absent"'
}
outcome_of() { # outcome_of <reap json> <pid>
  printf '%s' "$1" | jq -r --argjson p "$2" '[.processes[] | select(.pid == $p)][0].outcome // "absent"'
}
signal_of() { # signal_of <reap json> <pid>
  printf '%s' "$1" | jq -r --argjson p "$2" '[.processes[] | select(.pid == $p)][0].signal // "none"'
}

# run a script with the PATH the scripts should see (SCRIPT_PATH, set only by the no-lsof case; the test shell keeps its own).
run_script() { PATH="${SCRIPT_PATH:-$PATH}" "$BASH" "$@"; }

# One reap.sh invocation. Sets REAP_OUT (stdout) and REAP_RC (never aborts the test on a non-zero exit); stderr goes to
# $T/reap.err.
reap_run() {
  REAP_RC=0
  REAP_OUT="$(run_script "$REAP" "$TASK" "$@" 2>"$T/reap.err")" || REAP_RC=$?
}

# A fast liveness stand-in for the cases that test classification and termination rather than discovery. The real
# check-worktree-liveness.sh runs `lsof +D`, which costs seconds per call here, and a --reap run classifies twice.
# fast_liveness <pid> <root> [<pid> <root>]... reports each still-alive (non-zombie) pid as rooted in <root>, in the very
# line format the real script prints (em dash included, because classify.sh parses it), and exits 1 when it reported
# any, else 0. Reporting a pid with a root other than the worktree is how condition (a) is reached at all. Discovery
# through the real script is covered end to end by case 1, case 2, case 3 (real liveness phase) and case 4.
fast_liveness() {
  local list="$T/fast-liveness.list" stub="$T/fast-liveness.sh"
  : > "$list"
  while [ "$#" -ge 2 ]; do printf '%s %s\n' "$1" "$2" >> "$list"; shift 2; done
  cat > "$stub" <<EOF
#!/usr/bin/env bash
found=0
while read -r pid root; do
  [ -n "\$pid" ] || continue
  st="\$(ps -o stat= -p "\$pid" 2>/dev/null | tr -d ' ')"
  [ -n "\$st" ] || continue
  case "\$st" in Z*) continue ;; esac
  printf '%s\n' "check-worktree-liveness.sh: live process rooted in '\$root' — PID \$pid: reap-fixture"
  found=1
done < "$list"
[ "\$found" -eq 1 ] && exit 1
exit 0
EOF
  export JENGA_LIVENESS_SCRIPT="$stub"
}

event_count() { if [ -f "$EVENTS" ]; then wc -l < "$EVENTS" | tr -d ' '; else echo 0; fi; }

# ---------------------------------------------------------------------------
# the safety cases as helpers, parameterised by the classifier script, so the anti-vacuity probe can run the very same
# assertions against a stub. Contract: return 0 = every assertion held, 1 = an assertion failed (a message is printed
# on stderr), 99 = the fixture itself could not be set up (never counted as "the assertion failed").
# These helpers deliberately use `|| return 1` and never rely on `set -e`, because the probe calls them in an `if`.
# ---------------------------------------------------------------------------

# Case 3: a process whose cwd is outside the worktree is retained (outside-worktree) and survives --reap.
case3_outside() { # case3_outside <classify script>
  local cls="$1" in_pid out_pid out rc
  reset_fixture
  start_loop in_pid "$WT" || return 99
  start_loop out_pid "$OUTSIDE" || return 99

  # With the real liveness script the outside process is never even listed.
  rc=0; out="$(JENGA_CLASSIFY_SCRIPT="$cls" bash "$REAP" "$TASK" --json 2>/dev/null)" || rc=$?
  [ "$rc" -eq 0 ] || { echo "case3: report-only run exited $rc" >&2; return 99; }
  in_would "$out" "$in_pid" || { echo "case3: control loop $in_pid is not in would_reap" >&2; return 99; }
  if in_would "$out" "$out_pid"; then echo "case3: outside pid $out_pid is in would_reap (real liveness)" >&2; return 1; fi

  # A liveness script that reports it rooted elsewhere: it must be retained with outside-worktree.
  fast_liveness "$in_pid" "$WT" "$out_pid" "$OUTSIDE"
  rc=0; out="$(JENGA_CLASSIFY_SCRIPT="$cls" bash "$REAP" "$TASK" --json 2>/dev/null)" || rc=$?
  [ "$rc" -eq 0 ] || { echo "case3: stubbed report-only run exited $rc" >&2; return 99; }
  in_would "$out" "$in_pid" || { echo "case3: control loop $in_pid is not in would_reap (stubbed liveness)" >&2; return 99; }
  if in_would "$out" "$out_pid"; then echo "case3: outside pid $out_pid would be reaped" >&2; return 1; fi
  [ "$(retained_reason "$out" "$out_pid")" = "outside-worktree" ] \
    || { echo "case3: outside pid $out_pid retained reason is '$(retained_reason "$out" "$out_pid")', not outside-worktree" >&2; return 1; }

  # --reap: the loop inside is ended (so the run really signalled), the one outside survives.
  rc=0; out="$(JENGA_CLASSIFY_SCRIPT="$cls" bash "$REAP" "$TASK" --reap --grace 1 --json 2>/dev/null)" || rc=$?
  [ "$rc" -eq 0 ] || { echo "case3: --reap exited $rc" >&2; return 99; }
  wait_gone "$in_pid" 30 || { echo "case3: control loop $in_pid is still alive after --reap" >&2; return 99; }
  is_alive "$out_pid" || { echo "case3: outside pid $out_pid was killed by --reap" >&2; return 1; }
  return 0
}

# Case 4 body: the test shell and an ancestor of the classifier, both with their cwd inside the worktree, are
# own-session and never reapable. The classifier is run directly (classifier level).
case4_body() { # case4_body <classify script>
  local cls="$1" in_pid wrapper out rc me
  start_loop in_pid "$WT" || return 99
  out="$(bash -c 'echo $$ > "$1"; cd "$2" || exit 9; bash "$3" "$4"; rc=$?; echo done > "$5"; exit $rc' \
          wrapper "$T/wrapper.pid" "$WT" "$cls" "$TASK" 2>/dev/null)"; rc=$?
  [ "$rc" -eq 0 ] || { echo "case4: classifier run exited $rc" >&2; return 99; }
  wrapper="$(cat "$T/wrapper.pid" 2>/dev/null)"
  [ -n "$wrapper" ] || { echo "case4: wrapper pid not recorded" >&2; return 99; }
  me="$BASHPID"

  [ "$(cls_of "$out" "$in_pid")" = "reapable" ] || { echo "case4: control loop $in_pid is not reapable" >&2; return 99; }
  # Both must have been listed at all, otherwise nothing was tested.
  [ "$(cls_of "$out" "$me")" != "absent" ] || { echo "case4: test shell $me (cwd inside the worktree) was not listed" >&2; return 99; }
  [ "$(cls_of "$out" "$wrapper")" != "absent" ] || { echo "case4: ancestor $wrapper (cwd inside the worktree) was not listed" >&2; return 99; }
  [ "$(cls_of "$out" "$me")" = "retained" ] && [ "$(reason_of "$out" "$me")" = "own-session" ] \
    || { echo "case4: test shell $me is '$(cls_of "$out" "$me")/$(reason_of "$out" "$me")', not retained/own-session" >&2; return 1; }
  [ "$(cls_of "$out" "$wrapper")" = "retained" ] && [ "$(reason_of "$out" "$wrapper")" = "own-session" ] \
    || { echo "case4: ancestor $wrapper is '$(cls_of "$out" "$wrapper")/$(reason_of "$out" "$wrapper")', not retained/own-session" >&2; return 1; }
  return 0
}

# Case 4: run with the test shell's own cwd inside the worktree, and put it back afterwards.
case4_own_session() { # case4_own_session <classify script>
  local rc
  reset_fixture
  pushd "$WT" >/dev/null || return 99
  case4_body "$1"; rc=$?
  popd >/dev/null || true
  return "$rc"
}

# Case 5: Failed, Blocked, In Progress and Rejected tasks keep their processes; --include-failed opts in Failed and
# Blocked only; --reap leaves a Failed (and an In Progress) task's loop alive.
case5_status() { # case5_status <classify script>
  local cls="$1" pid out st rc want
  reset_fixture
  start_loop pid "$WT" || return 99
  fast_liveness "$pid" "$WT"

  set_status "Passed"
  rc=0; out="$(bash "$cls" "$TASK" 2>/dev/null)" || rc=$?
  [ "$rc" -eq 0 ] && [ "$(cls_of "$out" "$pid")" = "reapable" ] \
    || { echo "case5: control (Passed) loop $pid is '$(cls_of "$out" "$pid")'" >&2; return 99; }

  for st in "Failed" "Blocked" "In Progress" "Rejected"; do
    set_status "$st"
    want="status-kept-for-debugging"; [ "$st" = "In Progress" ] && want="status-not-terminal"
    rc=0; out="$(bash "$cls" "$TASK" 2>/dev/null)" || rc=$?
    [ "$rc" -eq 0 ] || { echo "case5: classify exited $rc for $st" >&2; return 99; }
    [ "$(cls_of "$out" "$pid")" = "retained" ] && [ "$(reason_of "$out" "$pid")" = "$want" ] \
      || { echo "case5: $st task: loop is '$(cls_of "$out" "$pid")/$(reason_of "$out" "$pid")', want retained/$want" >&2; return 1; }
  done

  for st in "Failed" "Blocked"; do
    set_status "$st"
    out="$(bash "$cls" "$TASK" --include-failed 2>/dev/null)"
    [ "$(cls_of "$out" "$pid")" = "reapable" ] \
      || { echo "case5: $st task with --include-failed: loop is '$(cls_of "$out" "$pid")', want reapable" >&2; return 1; }
  done
  # --reap on a Failed task must leave the loop running (an In Progress task is covered by the --include-failed --reap test).
  for st in "Failed"; do
    set_status "$st"
    rc=0; out="$(JENGA_CLASSIFY_SCRIPT="$cls" bash "$REAP" "$TASK" --reap --grace 1 --json 2>/dev/null)" || rc=$?
    [ "$rc" -eq 0 ] || { echo "case5: --reap on a $st task exited $rc" >&2; return 99; }
    is_alive "$pid" || { echo "case5: --reap on a $st task killed its loop $pid" >&2; return 1; }
  done
  return 0
}

# ===========================================================================
# Case 1: report-only classifies and kills nothing
# ===========================================================================

@test "case 1: a loop in a Passed task's worktree is reapable in report mode and still alive afterwards" {
  local pid out
  start_loop pid "$WT"

  reap_run --json
  [ "$REAP_RC" -eq 0 ]
  [ "$(printf '%s' "$REAP_OUT" | jq -r '.mode')" = "report" ]
  [ "$(printf '%s' "$REAP_OUT" | jq -r '.status')" = "Passed" ]
  in_would "$REAP_OUT" "$pid"
  [ "$(printf '%s' "$REAP_OUT" | jq '.processes | length')" -eq 0 ]

  # The classifier on its own agrees: reapable with reason ok.
  out="$(bash "$CLASSIFY_REAL" "$TASK")"
  [ "$(cls_of "$out" "$pid")" = "reapable" ]
  [ "$(reason_of "$out" "$pid")" = "ok" ]

  # Nothing was signalled: the loop is alive, and the human report says so (fast liveness: discovery is covered above).
  is_alive "$pid"
  fast_liveness "$pid" "$WT"
  run bash "$REAP" "$TASK"
  [ "$status" -eq 0 ]
  [[ "$output" == *"report-only: no signal was sent"* ]]
  [[ "$output" == *"would reap"* ]]
  is_alive "$pid"
}

# ===========================================================================
# Case 2: --reap terminates, reads the outcome back, and clears the liveness probe (story DoD)
# ===========================================================================

@test "case 2: --reap terminates the loop, reports terminated after reading it back, and F2 clears" {
  local pid
  start_loop pid "$WT"
  reap_run --reap --grace 5 --json
  [ "$REAP_RC" -eq 0 ]
  [ "$(printf '%s' "$REAP_OUT" | jq -r '.mode')" = "reap" ]
  [ "$(outcome_of "$REAP_OUT" "$pid")" = "terminated" ]
  [ "$(signal_of "$REAP_OUT" "$pid")" = "TERM" ]
  printf '%s' "$REAP_OUT" | jq -e --argjson p "$pid" '.terminated | index($p) != null' >/dev/null
  [ "$(printf '%s' "$REAP_OUT" | jq '.survived | length')" -eq 0 ]
  # The read-back is real, not assumed.
  wait_gone "$pid" 30

  # DoD: after the reap the real liveness probe (what j.check-in's F2 and j.tidy use) finds nothing rooted in the
  # worktree. A `sleep 1` the loop had just started may outlive it by under a second, so allow for that.
  local rc=1 i
  for i in $(seq 1 15); do
    rc=0
    bash "$LIVENESS_REAL" "$WT" >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 0 ] && break
    sleep 0.3
  done
  [ "$rc" -eq 0 ]
}

# ===========================================================================
# Case 3: outside the worktree
# ===========================================================================

@test "case 3: a process whose cwd is outside the worktree is retained as outside-worktree and survives --reap" {
  case3_outside "$CLASSIFY_REAL"
}

# ===========================================================================
# Case 4: the invoker's own shell and its ancestors are never candidates
# ===========================================================================

@test "case 4: the test shell and an ancestor of the classifier, cwd inside the worktree, are own-session" {
  case4_own_session "$CLASSIFY_REAL"
}

@test "case 4: --reap run from inside the worktree never signals its ancestors or its own pipeline partner" {
  local pid out rc wrapper
  start_loop pid "$WT"
  # The invoker stands inside the worktree and pipes reap.sh into jq (the T01 remark: jq is neither an ancestor nor a
  # descendant of classify.sh, so only reap.sh's process-group rule protects it).
  out="$(bash -c 'echo $$ > "$1"; cd "$2" || exit 9; bash "$3" "$4" --reap --grace 1 --json 2>/dev/null | jq -c .; echo done > "$5"' \
          wrapper "$T/wrapper.pid" "$WT" "$REAP" "$TASK" "$T/wrapper.done")"; rc=$?
  [ "$rc" -eq 0 ]
  wrapper="$(cat "$T/wrapper.pid")"
  # The wrapper shell ran to its last line: it was not signalled.
  [ -f "$T/wrapper.done" ]
  # The pipeline partner delivered the document: it was not signalled either.
  [ "$(printf '%s' "$out" | jq -r '.mode')" = "reap" ]
  # The loop was ended, so the run really reaped.
  [ "$(outcome_of "$out" "$pid")" = "terminated" ]
  # The wrapper is retained as own-session; so is the jq in the pipeline, if the scan saw it.
  [ "$(retained_reason "$out" "$wrapper")" = "own-session" ]
  printf '%s' "$out" | jq -e '[.retained[] | select(.command | test("jq")) | .reason] | length >= 1 and all(. == "own-session")' >/dev/null
  # Nothing own-session ended up in terminated.
  printf '%s' "$out" | jq -e --argjson w "$wrapper" '.terminated | index($w) == null' >/dev/null
}

# ===========================================================================
# Case 5: Failed / Blocked / non-terminal tasks
# ===========================================================================

@test "case 5: Failed, Blocked, In Progress and Rejected loops are retained and survive --reap; --include-failed opts in only Failed and Blocked" {
  case5_status "$CLASSIFY_REAL"
}

@test "case 5: --reap --include-failed ends a Blocked task's loop but never an In Progress task's" {
  local pid
  start_loop pid "$WT"
  fast_liveness "$pid" "$WT"

  set_status "In Progress"
  reap_run --reap --include-failed --grace 1 --json
  [ "$REAP_RC" -eq 0 ]
  is_alive "$pid"
  [ "$(retained_reason "$REAP_OUT" "$pid")" = "status-not-terminal" ]

  set_status "Blocked"
  reap_run --reap --include-failed --grace 1 --json
  [ "$REAP_RC" -eq 0 ]
  [ "$(outcome_of "$REAP_OUT" "$pid")" = "terminated" ]
  wait_gone "$pid" 30
}

# ===========================================================================
# Case 6: blind (liveness cannot be determined)
# ===========================================================================

# A liveness stub that says "cannot determine", the way tests/checkin-liveness.bats simulates the exit-4 path.
make_blind_stub() {
  local stub="$T/blind-stub.sh"
  printf '#!/usr/bin/env bash\necho "check-worktree-liveness.sh: neither lsof nor /proc is available" >&2\nexit 4\n' > "$stub"
  printf '%s' "$stub"
}

assert_blind_runs_kill_nothing() { # assert_blind_runs_kill_nothing <pid of a live loop>
  local pid="$1" out rc ev
  # classifier
  rc=0; out="$(run_script "$CLASSIFY_REAL" "$TASK" 2>"$T/classify.err")" || rc=$?
  [ "$rc" -eq 4 ] || { echo "blind: classify.sh exited $rc, want 4" >&2; return 1; }
  [ "$(printf '%s' "$out" | jq -r '.blind')" = "true" ] || { echo "blind: classify.sh did not report blind" >&2; return 1; }
  [ "$(printf '%s' "$out" | jq '.candidates | length')" -eq 0 ] || { echo "blind: classify.sh listed candidates" >&2; return 1; }

  # report-only
  reap_run --json
  [ "$REAP_RC" -eq 4 ] || { echo "blind: report-only exited $REAP_RC, want 4" >&2; return 1; }
  [ "$(printf '%s' "$REAP_OUT" | jq -r '.blind')" = "true" ] || { echo "blind: report-only not blind" >&2; return 1; }
  [ "$(printf '%s' "$REAP_OUT" | jq '.would_reap | length')" -eq 0 ] || return 1
  is_alive "$pid" || { echo "blind: report-only run killed the loop" >&2; return 1; }
  [ "$(event_count)" -eq 0 ] || { echo "blind: report-only run wrote an event" >&2; return 1; }

  # the human report names the blindness and never reads as clean
  rc=0; out="$(run_script "$REAP" "$TASK" 2>/dev/null)" || rc=$?
  [ "$rc" -eq 4 ] || { echo "blind: human report-only exited $rc, want 4" >&2; return 1; }
  case "$out" in *BLIND*"nothing is reported clean"*) ;; *) echo "blind: human report does not say blind: $out" >&2; return 1 ;; esac
  case "$out" in *"nothing to reap"*|*"would reap ("*) echo "blind: human report reads as a clean result: $out" >&2; return 1 ;; esac

  # --reap
  reap_run --reap --grace 1 --json
  [ "$REAP_RC" -eq 4 ] || { echo "blind: --reap exited $REAP_RC, want 4" >&2; return 1; }
  [ "$(printf '%s' "$REAP_OUT" | jq -r '.blind')" = "true" ] || return 1
  [ "$(printf '%s' "$REAP_OUT" | jq '.processes | length')" -eq 0 ] || return 1
  is_alive "$pid" || { echo "blind: --reap killed the loop" >&2; return 1; }
  [ "$(event_count)" -eq 1 ] || { echo "blind: --reap wrote $(event_count) events, want 1" >&2; return 1; }
  ev="$(cat "$EVENTS")"
  printf '%s' "$ev" | jq -e '.event == "process_reap" and .blind == true and (.terminated | length) == 0
                             and (.survived | length) == 0 and (.retained | length) == 0' >/dev/null \
    || { echo "blind: event is not the blind shape: $ev" >&2; return 1; }
  return 0
}

@test "case 6: liveness exit 4 kills nothing, reports blind and exits 4 in both modes" {
  local pid
  start_loop pid "$WT"
  export JENGA_LIVENESS_SCRIPT="$(make_blind_stub)"
  assert_blind_runs_kill_nothing "$pid"
}

@test "case 6: the real liveness script with lsof off the PATH is blind too (platforms without /proc)" {
  local pid bin cmd real
  [ -d /proc ] && skip "/proc exists here, the real liveness script is not blind"
  start_loop pid "$WT"
  # A PATH with everything the scripts need and no lsof.
  bin="$T/nolsof-bin"
  mkdir -p "$bin"
  for cmd in bash env jq git ps awk sed grep tr sort date cat dirname basename sleep head tail cut uniq wc readlink \
             mkdir rm tee xargs uname find perl; do
    real="$(command -v "$cmd" 2>/dev/null)" || continue
    [ -x "$real" ] && ln -sf "$real" "$bin/$cmd"
  done
  if PATH="$bin" command -v lsof >/dev/null 2>&1; then skip "lsof is on the stripped PATH"; fi
  [ -x "$bin/bash" ] || skip "no bash to link"
  SCRIPT_PATH="$bin"
  assert_blind_runs_kill_nothing "$pid"
}

# ===========================================================================
# Case 7: SIGKILL escalation and the survivor report
# ===========================================================================

@test "case 7: a process that ignores SIGTERM is SIGKILLed after the grace period and reported terminated" {
  local pid
  start_loop pid "$WT" ignore-term
  fast_liveness "$pid" "$WT"

  reap_run --reap --grace 1 --json
  [ "$REAP_RC" -eq 0 ]
  [ "$(outcome_of "$REAP_OUT" "$pid")" = "terminated" ]
  # The escalation happened: SIGTERM alone did not end it.
  [ "$(signal_of "$REAP_OUT" "$pid")" = "KILL" ]
  wait_gone "$pid" 30
}

@test "case 7: a process that cannot be killed is reported survived, exit 1" {
  local pid
  start_loop pid "$WT"
  fast_liveness "$pid" "$WT"
  # A no-op `kill` function (shell functions override the builtin) stands in for an unkillable process. BASH_ENV makes
  # reap.sh's bash define it on startup; nothing is signalled by anyone.
  printf 'kill() { return 0; }\n' > "$T/nokill.sh"

  BASH_ENV="$T/nokill.sh" reap_run --reap --grace 0.4 --json
  [ "$REAP_RC" -eq 1 ]
  [ "$(outcome_of "$REAP_OUT" "$pid")" = "survived" ]
  [ "$(signal_of "$REAP_OUT" "$pid")" = "KILL" ]
  printf '%s' "$REAP_OUT" | jq -e --argjson p "$pid" '.survived | index($p) != null' >/dev/null
  printf '%s' "$REAP_OUT" | jq -e --argjson p "$pid" '.terminated | index($p) == null' >/dev/null
  is_alive "$pid"
  # The event records the survivor.
  [ "$(event_count)" -eq 1 ]
  jq -e --argjson p "$pid" '.survived | index($p) != null' "$EVENTS" >/dev/null
}

@test "pid reuse: a pid whose start time changed between the re-check and the signal is never signalled" {
  local pid shim
  start_loop pid "$WT"
  fast_liveness "$pid" "$WT"
  # A ps shim: the first read of the target's start time is real, every later one reports a different time, which is
  # what a reused pid looks like. Every other ps call passes straight through.
  mkdir -p "$T/shim"
  shim="$T/shim/ps"
  real_ps="$(command -v ps)"
  cat > "$shim" <<EOF
#!/bin/bash
case "\$*" in
  *lstart=*"-p $pid"*)
    n=\$(cat "$T/ps-count" 2>/dev/null || echo 0)
    n=\$((n + 1)); echo "\$n" > "$T/ps-count"
    if [ "\$n" -ge 2 ]; then echo "Thu Jan  1 00:00:00 1970"; exit 0; fi ;;
esac
exec "$real_ps" "\$@"
EOF
  chmod +x "$shim"

  PATH="$T/shim:$PATH" reap_run --reap --grace 1 --json
  [ "$REAP_RC" -eq 0 ]
  # The shim really intercepted the start-time reads (otherwise nothing was tested).
  [ "$(cat "$T/ps-count")" -ge 2 ]
  # Not signalled: still alive, and reported as gone-from-our-view rather than terminated.
  is_alive "$pid"
  [ "$(outcome_of "$REAP_OUT" "$pid")" = "already-gone" ]
  printf '%s' "$REAP_OUT" | jq -e --argjson p "$pid" '.terminated | index($p) == null' >/dev/null
}

# ===========================================================================
# Case 8: the event
# ===========================================================================

@test "case 8: --reap appends exactly one process_reap event, report-only appends none" {
  local pid
  start_loop pid "$WT"
  fast_liveness "$pid" "$WT"

  reap_run
  [ "$REAP_RC" -eq 0 ]
  [ ! -s "$EVENTS" ]
  [ "$(event_count)" -eq 0 ]

  reap_run --reap --grace 5 --caller tester --json
  [ "$REAP_RC" -eq 0 ]
  [ "$(event_count)" -eq 1 ]
  jq -e --argjson p "$pid" --arg t "$TASK" '
      .event == "process_reap" and .agent == "tester" and .task_id == $t and .blind == false
      and (.terminated | index($p) != null) and (.survived | length) == 0
      and (.date | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]+Z$"))' "$EVENTS" >/dev/null
  wait_gone "$pid" 30
}

# ===========================================================================
# Case 9: wiring text
# ===========================================================================

@test "case 9: agents/tester.md calls reap.sh with a single task id" {
  local line
  line="$(grep -E 'skills/j-reap/scripts/reap\.sh' "$REPO_ROOT/agents/tester.md" | grep -E '<E##_S##_T##> --reap')"
  [ -n "$line" ]
  [[ "$line" == *"--json --caller tester"* ]]
  # one id placeholder, nothing wider, and never the failed-task opt-in on the call itself
  [ "$(printf '%s' "$line" | grep -o '<E##_S##_T##>' | wc -l | tr -d ' ')" -eq 1 ]
  [[ "$line" != *"--include-failed"* ]]
  [[ "$line" != *"<E##_S##>"* ]]
}

@test "case 9: skills/j-close-task/SKILL.md calls reap.sh with a single task id" {
  local line
  line="$(grep -E 'skills/j-reap/scripts/reap\.sh' "$REPO_ROOT/skills/j-close-task/SKILL.md" | grep -E 'reap\.sh\)" <task_id>')"
  [ -n "$line" ]
  [ "$(printf '%s' "$line" | grep -o '<task_id>' | wc -l | tr -d ' ')" -eq 1 ]
  [[ "$line" != *"--include-failed"* ]]
  [[ "$line" != *"--reap"* ]]
}

@test "case 9: skills/j-reap/SKILL.md carries name: j.reap in its canonical directory" {
  [ -f "$REPO_ROOT/skills/j-reap/SKILL.md" ]
  [ "$(awk '/^---[ \t]*$/ { c++; next } c == 1 && /^name:/ { sub(/^name:[ \t]*/, ""); print; exit }' "$REPO_ROOT/skills/j-reap/SKILL.md")" = "j.reap" ]
  [ -x "$REPO_ROOT/skills/j-reap/scripts/classify.sh" ]
  [ -x "$REPO_ROOT/skills/j-reap/scripts/reap.sh" ]
}

# ===========================================================================
# Anti-vacuity probe (story DoD)
# ===========================================================================

# A classifier stub that marks EVERY candidate reapable. It lives under $BATS_TEST_TMPDIR, wraps the real classify.sh
# read-only (it runs it and rewrites the JSON), and never modifies the real script.
make_reap_everything_stub() {
  local stub="$T/classify-reap-everything.sh"
  cat > "$stub" <<EOF
#!/usr/bin/env bash
out="\$(bash "$CLASSIFY_REAL" "\$@")"
rc=\$?
printf '%s\n' "\$out" | jq -c '.candidates |= map(.classification = "reapable" | .reason = "ok")'
exit \$rc
EOF
  printf '%s' "$stub"
}

@test "anti-vacuity probe: cases 3, 4 and 5 fail against a classifier that marks everything reapable" {
  local stub before after c rc
  before="$(cksum < "$CLASSIFY_REAL")"
  stub="$(make_reap_everything_stub)"
  [ "$stub" != "$CLASSIFY_REAL" ]
  [[ "$stub" == "$T"/* ]]

  # Sanity: the stub really changes the answer (a Failed task's loop is retained by the real classifier, reapable by
  # the stub). Without this the probe below could be failing for an unrelated reason.
  local pid out
  start_loop pid "$WT"
  set_status "Failed"
  out="$(bash "$CLASSIFY_REAL" "$TASK" 2>/dev/null)"
  [ "$(cls_of "$out" "$pid")" = "retained" ]
  out="$(bash "$stub" "$TASK" 2>/dev/null)"
  [ "$(cls_of "$out" "$pid")" = "reapable" ]

  for c in case3_outside case4_own_session case5_status; do
    # Control: the real classifier passes the case.
    rc=0; "$c" "$CLASSIFY_REAL" || rc=$?
    if [ "$rc" -ne 0 ]; then
      echo "probe control: $c did not pass against the real classifier (rc=$rc)" >&2
      return 1
    fi
    # The stub must make it fail by an ASSERTION (rc 1), not by a setup error (rc 99).
    rc=0; "$c" "$stub" || rc=$?
    if [ "$rc" -eq 0 ]; then
      echo "probe: $c STILL PASSES against the reap-everything stub: the safety assertions are vacuous" >&2
      return 1
    fi
    if [ "$rc" -ne 1 ]; then
      echo "probe: $c failed with rc=$rc against the stub (a setup problem, not an assertion)" >&2
      return 1
    fi
  done

  # The real classifier was never touched.
  after="$(cksum < "$CLASSIFY_REAL")"
  [ "$before" = "$after" ]
}
