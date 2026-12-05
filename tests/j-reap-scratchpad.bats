#!/usr/bin/env bats
# bats file_tags=tier:integration
#
# Coverage for the scratchpad mode of skills/j-reap: scratchpad-loops.sh (the classifier) and `reap.sh --scratchpad`
# (E44_S13_T03). tests/j-reap.bats covers the task-worktree mode and is untouched.
#
# What this suite protects: `reap.sh --scratchpad` ends forgotten `until ...; do sleep N; done` loops that were started
# from a session scratchpad, and it must never end anything else: not another live session's loop, not a loop that is
# still young, not a process that merely carries the scratchpad path, and never the invoker's own shell or its
# ancestors. Most cases are therefore safety cases (what is NOT ended), plus an anti-vacuity probe that proves those
# cases fail when the classifier is replaced by a "reap everything" stub.
#
# Isolation and safety:
#   - The scratchpad tree is a fixture under $BATS_TEST_TMPDIR (`--scratchpad-root`). Nothing here reads or writes the
#     real /private/tmp/claude-* tree, and no test passes a path under it. The classifier only lists processes whose
#     command line carries <fixture-root>/<slug>/, so the only candidates are processes this suite started.
#   - Fixture loops are real processes, detached with a double fork (the intermediate process exits, so the loop's
#     parent is pid 1) and `setsid` (its own process group and session, so it is never the invoker's own session).
#     Fixtures start with fd 3 closed, otherwise bats waits for them forever.
#   - A "live other session" is a shell whose process name is `claude` (`exec -a claude`) that runs the loop as its
#     child; that shell is itself detached, so a live `claude` is in the loop's ancestry.
#   - teardown signals only pids that start_fixture recorded and whose command line still carries that fixture's unique
#     tag (their whole process group, which setsid made them leader of). It never signals any other pid, and it fails
#     the test if a tagged process is still alive afterwards, whether the test passed or failed.
#
# Blind case: forced through a `ps` stub first on PATH that fails only the process-table snapshot (the seam the
# scratchpad-loops.sh header documents for "ps cannot be read"), so reap.sh and the test itself keep a working `ps`.
#
# Cost: a --reap run classifies twice. Cases keep --reap runs to the minimum each one needs.

bats_require_minimum_version 1.5.0

REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
LOOPS_REAL="$REPO_ROOT/skills/j-reap/scripts/scratchpad-loops.sh"
REAP="$REPO_ROOT/skills/j-reap/scripts/reap.sh"
PS_REAL="$(command -v ps)"

# ---------------------------------------------------------------------------
# fixture plumbing
# ---------------------------------------------------------------------------

setup() {
  T="$(cd "$BATS_TEST_TMPDIR" && pwd -P)"
  PROJ="$T/proj"
  SPROOT="$T/sproot"
  EVENTS="$T/events.jsonl"
  FX_PIDS="$T/fixture-pids"
  mkdir -p "$PROJ" "$SPROOT"
  : > "$FX_PIDS"
  SLUG="$(printf '%s' "$PROJ" | tr '/' '-')"
  export JENGA_REAP_EVENTS_FILE="$EVENTS"
  unset JENGA_SCRATCHPAD_LOOPS_SCRIPT JENGA_REAP_CALLER BASH_ENV
}

# ps stat that is not a zombie: reap.sh treats a zombie as gone, so this suite does too.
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

sp_path() { printf '%s/%s/%s/scratchpad' "$SPROOT" "$SLUG" "$1"; } # sp_path <session-id>

# start_fixture <varname> <session-id> <kind>
#   kind loop         the forgotten wait loop, `until false; do sleep 1; done`, started from the session's scratchpad
#   kind sleeper      carries the scratchpad path but is not a wait loop (`sleep 300`)
#   kind claude-loop  the same loop, but run as the child of a detached shell named `claude` (another live session)
# The pid stored in <varname> is the loop's (sleeper's) own. Returns 99 when the fixture itself could not be started (a
# setup error, never an assertion failure).
start_fixture() {
  local _var="$1" _sid="$2" _kind="$3" _sp _tag _pf _script _parent _pid _i
  _sp="$(sp_path "$_sid")"
  mkdir -p "$_sp"
  _tag="reapspfx${BATS_TEST_NUMBER:-0}x${RANDOM}${RANDOM}"
  _pf="$T/pid.$_tag"
  case "$_kind" in
    loop|claude-loop) _script="cd $_sp; until false; do sleep 1; done" ;;
    sleeper)          _script="cd $_sp; sleep 300; true" ;;
    *) echo "unknown fixture kind '$_kind'" >&2; return 99 ;;
  esac
  if [ "$_kind" = "claude-loop" ]; then
    _parent="$T/claude-parent.$_tag.sh"
    printf '%s\n' "bash -c '$_script' $_tag &" "echo \$! > '$_pf.child'" "wait" > "$_parent"
    # argv[0] is `claude`, so ps shows `claude <script> <tag>`: a live claude process.
    ( perl -e 'use POSIX (); my $pf = shift; my $prog = shift;
               exit 0 if fork(); POSIX::setsid();
               open(my $f, ">", $pf) or die; print $f $$; close $f;
               exec { $prog } @ARGV or die' \
        "$_pf" "$(command -v bash)" claude "$_parent" "$_tag" ) 3>&- >/dev/null 2>&1 </dev/null
  else
    ( perl -e 'use POSIX (); my $pf = shift; exit 0 if fork(); POSIX::setsid();
               open(my $f, ">", $pf) or die; print $f $$; close $f; exec @ARGV or die' \
        "$_pf" bash -c "$_script" "$_tag" ) 3>&- >/dev/null 2>&1 </dev/null
  fi
  for _i in $(seq 1 80); do [ -s "$_pf" ] && break; sleep 0.1; done
  [ -s "$_pf" ] || { echo "fixture '$_kind' did not start" >&2; return 99; }
  _pid="$(cat "$_pf")"
  printf '%s\t%s\n' "$_pid" "$_tag" >> "$FX_PIDS"
  if [ "$_kind" = "claude-loop" ]; then
    for _i in $(seq 1 80); do [ -s "$_pf.child" ] && break; sleep 0.1; done
    [ -s "$_pf.child" ] || { echo "claude fixture child did not start" >&2; return 99; }
    _pid="$(cat "$_pf.child")"
  fi
  # The fixture really is what the cases rely on: alive, orphaned (parent pid 1 for the loop's launcher chain root),
  # and carrying the scratchpad path.
  for _i in $(seq 1 50); do
    case "$(ps -o command= -p "$_pid" 2>/dev/null)" in *"$_sp"*) break ;; esac
    sleep 0.1
  done
  case "$(ps -o command= -p "$_pid" 2>/dev/null)" in *"$_sp"*) ;; *) echo "fixture pid $_pid lost its scratchpad command line" >&2; return 99 ;; esac
  if [ "$_kind" != "claude-loop" ]; then
    [ "$(ps -o ppid= -p "$_pid" | tr -d ' ')" = "1" ] || { echo "fixture pid $_pid is not orphaned" >&2; return 99; }
  fi
  printf -v "$_var" '%s' "$_pid"
}

# Kill exactly the fixture processes this test started: a recorded pid whose command line still carries its tag and
# which still leads its own process group. The group is signalled (loop, its sleep, and a claude parent's children).
kill_fixtures() {
  local pid tag cmd pg
  [ -f "$FX_PIDS" ] || return 0
  while IFS="$(printf '\t')" read -r pid tag; do
    [ -n "$pid" ] && [ -n "$tag" ] || continue
    cmd="$(ps -o command= -p "$pid" 2>/dev/null)" || cmd=""
    case "$cmd" in *"$tag"*) ;; *) continue ;; esac
    pg="$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')"
    # `|| true`: bats runs test bodies under errexit, and the second kill reports "no such process" once the group
    # kill has already taken the leader.
    if [ "$pg" = "$pid" ]; then kill -s KILL -- "-$pid" 2>/dev/null || true; fi
    kill -s KILL "$pid" 2>/dev/null || true
  done < "$FX_PIDS"
  return 0
}

# Between cases of one test: kill the fixtures, forget them, clear the event log.
reset_fixture() {
  kill_fixtures
  : > "$FX_PIDS"
  rm -f "$EVENTS"
  unset JENGA_SCRATCHPAD_LOOPS_SCRIPT
}

teardown() {
  local pid tag left i p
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
    kill_fixtures
    sleep 0.1
  done
  if [ -n "$left" ]; then
    echo "teardown: fixture process(es) still alive:$left" >&2
    return 1
  fi
  return 0
}

# reap_run <classifier-or-empty> [reap.sh args...]: run `reap.sh --scratchpad --json` against the fixture tree. Sets
# $rc, $out (stdout) and, when the exit status is not part of the assertion, never aborts the test.
reap_run() {
  local cls="$1"; shift
  rc=0
  out="$(JENGA_SCRATCHPAD_LOOPS_SCRIPT="$cls" bash "$REAP" --scratchpad --json \
    --project-dir "$PROJ" --scratchpad-root "$SPROOT" "$@" 2>/dev/null)" || rc=$?
}

# in_list <json> <jq array path> <pid>: true when the pid is in that array of {pid,...} objects.
in_list() {
  [ "$(printf '%s' "$1" | jq --argjson p "$3" "[$2[] | select(.pid == \$p)] | length")" -gt 0 ]
}

reason_in() { # reason_in <json> <pid>: the reason the pid is retained with, "" when it is not listed
  printf '%s' "$1" | jq -r --argjson p "$2" '[.retained[] | select(.pid == $p)][0].reason // ""'
}

event_count() { if [ -f "$EVENTS" ]; then grep -c '"process_reap"' "$EVENTS"; else echo 0; fi; }

# A classifier stub that marks EVERY candidate reapable. It lives under $BATS_TEST_TMPDIR, wraps the real
# scratchpad-loops.sh read-only (runs it and rewrites the JSON), and never modifies the real script.
make_reap_everything_stub() {
  local stub="$T/loops-reap-everything.sh"
  cat > "$stub" <<EOF
#!/usr/bin/env bash
out="\$(bash "$LOOPS_REAL" "\$@")"
rc=\$?
printf '%s\n' "\$out" | jq -c '.candidates |= map(.classification = "reapable" | .basis = "orphaned-aged" | .reason = "ok")'
exit \$rc
EOF
  printf '%s' "$stub"
}

# ---------------------------------------------------------------------------
# the safety cases, as helpers parameterised by the classifier script, so the anti-vacuity probe can run the very same
# assertions against a stub. Return 0 when the case holds, 1 when an assertion fails, 99 on a fixture/setup problem.
# ---------------------------------------------------------------------------

# Another live session's loop (a live claude process is in its ancestry) is retained and still running afterwards.
case_live_other_session() { # <classifier>
  local cls="$1" pid
  start_fixture pid sessOther claude-loop || return 99
  reap_run "$cls" --reap --grace 1 --min-age 0
  [ "$rc" -eq 0 ] || { echo "case_live_other_session: reap.sh exited $rc: $out" >&2; return 99; }
  if in_list "$out" '.would_reap' "$pid"; then echo "live-session loop $pid is listed as would_reap" >&2; return 1; fi
  if ! is_alive "$pid"; then echo "live-session loop $pid was ended" >&2; return 1; fi
  [ "$(reason_in "$out" "$pid")" = "live-owner" ] || { echo "live-session loop $pid not retained as live-owner: $(reason_in "$out" "$pid")" >&2; return 1; }
  return 0
}

# A loop younger than the minimum age is retained and still running afterwards.
case_young_loop() { # <classifier>
  local cls="$1" pid
  start_fixture pid sessYoung loop || return 99
  reap_run "$cls" --reap --grace 1 --min-age 3600
  [ "$rc" -eq 0 ] || { echo "case_young_loop: reap.sh exited $rc: $out" >&2; return 99; }
  if in_list "$out" '.would_reap' "$pid"; then echo "young loop $pid is listed as would_reap" >&2; return 1; fi
  if ! is_alive "$pid"; then echo "young loop $pid was ended" >&2; return 1; fi
  [ "$(reason_in "$out" "$pid")" = "too-young" ] || { echo "young loop $pid not retained as too-young: $(reason_in "$out" "$pid")" >&2; return 1; }
  return 0
}

# The invoker's own shell is never a candidate. The "invoker" here is a shell whose own command line carries the
# invoker's scratchpad and the wait-loop shape (as a quoted string; it never loops) and which runs reap.sh as a child:
# an ancestor of reap.sh that a loop-shaped, scratchpad-bearing command line would otherwise make reapable. Report-only
# on purpose: even a stubbed classifier cannot make this case signal anything.
case_own_shell() { # <classifier>
  local cls="$1" own sh_out outer_pid json
  own="$(sp_path sessOwn)"
  mkdir -p "$own"
  sh_out="$(JENGA_SCRATCHPAD_LOOPS_SCRIPT="$cls" bash -c "printf '%s\\n' \"\$\$\"; : 'until true; do sleep 1; done $own'; o=\"\$(bash '$REAP' --scratchpad --json --min-age 0 --project-dir '$PROJ' --scratchpad-root '$SPROOT' --own-scratchpad '$own' 2>/dev/null)\"; r=\$?; printf '%s\\n' \"\$o\"; exit \$r" ownshell 2>/dev/null)" || return 99
  outer_pid="$(printf '%s\n' "$sh_out" | head -n 1)"
  json="$(printf '%s\n' "$sh_out" | tail -n +2)"
  case "$outer_pid" in ''|*[!0-9]*) echo "case_own_shell: no pid line: $sh_out" >&2; return 99 ;; esac
  printf '%s' "$json" | jq -e . >/dev/null 2>&1 || { echo "case_own_shell: not JSON: $sh_out" >&2; return 99; }
  if in_list "$json" '.would_reap' "$outer_pid"; then echo "the invoker's own shell $outer_pid is listed as would_reap" >&2; return 1; fi
  [ "$(printf '%s' "$json" | jq '.would_reap | length')" -eq 0 ] || { echo "would_reap is not empty: $json" >&2; return 1; }
  return 0
}

# ---------------------------------------------------------------------------
# required cases
# ---------------------------------------------------------------------------

@test "an orphaned loop older than the minimum age is reaped: report-only lists it, --reap ends it, one event" {
  local pid
  start_fixture pid sessA loop
  sleep 3   # the loop is now older than the 2 s minimum below

  # report-only: lists it, ends nothing, writes no event
  reap_run "" --min-age 2
  [ "$rc" -eq 0 ]
  [ "$(printf '%s' "$out" | jq -r '.mode')" = "report" ]
  [ "$(printf '%s' "$out" | jq -r '.scope')" = "scratchpad" ]
  in_list "$out" '.would_reap' "$pid"
  is_alive "$pid"
  [ "$(event_count)" -eq 0 ]

  # --reap: ends it, reads it back, appends exactly one scratchpad event
  reap_run "" --reap --grace 1 --min-age 2
  [ "$rc" -eq 0 ]
  [ "$(printf '%s' "$out" | jq --argjson p "$pid" '.terminated | index($p) != null')" = "true" ]
  wait_gone "$pid"
  [ "$(event_count)" -eq 1 ]
  [ "$(jq -r '.event' "$EVENTS")" = "process_reap" ]
  [ "$(jq -r '.mode' "$EVENTS")" = "scratchpad" ]
  [ "$(jq -r '.task_id' "$EVENTS")" = "null" ]
  [ "$(jq -r '.blind' "$EVENTS")" = "false" ]
  [ "$(jq --argjson p "$pid" '.terminated | index($p) != null' "$EVENTS")" = "true" ]
  [ "$(jq -r '.scratchpad_sessions | join(",")' "$EVENTS")" = "sessA" ]
}

@test "another live session's loop is retained and still running afterwards" {
  case_live_other_session "$LOOPS_REAL"
}

@test "the invoker's own shell and its ancestors are never a candidate" {
  case_own_shell "$LOOPS_REAL"
}

@test "the classifier labels the invoker's own ancestor own-session and never reapable" {
  local own sh_out outer_pid json
  own="$(sp_path sessOwn)"
  mkdir -p "$own"
  sh_out="$(bash -c "printf '%s\\n' \"\$\$\"; : 'until true; do sleep 1; done $own'; o=\"\$(bash '$LOOPS_REAL' --project-dir '$PROJ' --scratchpad-root '$SPROOT' --own-scratchpad '$own' --min-age 0)\"; printf '%s\\n' \"\$o\"" ownshell)"
  outer_pid="$(printf '%s\n' "$sh_out" | head -n 1)"
  json="$(printf '%s\n' "$sh_out" | tail -n +2)"
  # the loop-shaped ancestor is listed, retained, own-session
  [ "$(printf '%s' "$json" | jq -r --argjson p "$outer_pid" '[.candidates[] | select(.pid == $p)][0].classification')" = "retained" ]
  [ "$(printf '%s' "$json" | jq -r --argjson p "$outer_pid" '[.candidates[] | select(.pid == $p)][0].reason')" = "own-session" ]
  # and nothing at all in this tree is reapable
  [ "$(printf '%s' "$json" | jq '[.candidates[] | select(.classification == "reapable")] | length')" -eq 0 ]
}

@test "a loop younger than the minimum age is retained and still running afterwards" {
  case_young_loop "$LOOPS_REAL"
}

@test "a process with the scratchpad path but not the loop shape is retained" {
  local pid
  start_fixture pid sessShape sleeper
  reap_run "" --reap --grace 1 --min-age 0
  [ "$rc" -eq 0 ]
  if in_list "$out" '.would_reap' "$pid"; then false; fi
  [ "$(reason_in "$out" "$pid")" = "not-wait-loop-shape" ]
  is_alive "$pid"
}

@test "a blind run kills nothing and exits 4" {
  local pid stubdir
  start_fixture pid sessBlind loop
  stubdir="$T/psstub"
  mkdir -p "$stubdir"
  # Fail only the process-table snapshot (`ps -ww -axo ...`); every other `ps` call passes through.
  printf '%s\n' '#!/bin/sh' "case \"\$*\" in *-axo*) exit 1 ;; esac" "exec '$PS_REAL' \"\$@\"" > "$stubdir/ps"
  chmod +x "$stubdir/ps"

  rc=0
  out="$(PATH="$stubdir:$PATH" bash "$REAP" --scratchpad --reap --grace 1 --min-age 0 --json \
    --project-dir "$PROJ" --scratchpad-root "$SPROOT" 2>/dev/null)" || rc=$?
  [ "$rc" -eq 4 ]
  is_alive "$pid"
  [ "$(printf '%s' "$out" | jq -r '.blind')" = "true" ]
  [ "$(printf '%s' "$out" | jq '.terminated | length')" -eq 0 ]
  # --reap still records the run, and says it was blind
  [ "$(event_count)" -eq 1 ]
  [ "$(jq -r '.blind' "$EVENTS")" = "true" ]
  [ "$(jq '.terminated | length' "$EVENTS")" -eq 0 ]

  # the human report says BLIND and that nothing was signalled, lists no would-reap block and no "nothing to reap" line
  # (the report itself spells out that nothing is reported clean), and report-only writes no event
  rm -f "$EVENTS"
  rc=0
  out="$(PATH="$stubdir:$PATH" bash "$REAP" --scratchpad --min-age 0 --project-dir "$PROJ" --scratchpad-root "$SPROOT" 2>&1)" || rc=$?
  [ "$rc" -eq 4 ]
  [[ "$out" == *"BLIND"* ]]
  [[ "$out" == *"nothing was signalled"* ]]
  [[ "$out" != *"would reap"* ]]
  [[ "$out" != *"nothing to reap"* ]]
  [ "$(event_count)" -eq 0 ]
  is_alive "$pid"
}

@test "report-only mode kills nothing and writes no event" {
  local pid
  start_fixture pid sessRO loop
  reap_run "" --min-age 0
  [ "$rc" -eq 0 ]
  in_list "$out" '.would_reap' "$pid"
  is_alive "$pid"
  [ ! -s "$EVENTS" ]
  # the human report form behaves the same
  rc=0
  out="$(bash "$REAP" --scratchpad --min-age 0 --project-dir "$PROJ" --scratchpad-root "$SPROOT" 2>&1)" || rc=$?
  [ "$rc" -eq 0 ]
  is_alive "$pid"
  [ ! -s "$EVENTS" ]
}

# ---------------------------------------------------------------------------
# reap.sh's own-process filter and the signalling rule, tested directly with a stub classifier
# ---------------------------------------------------------------------------

@test "own-process rows are filtered from the report and event; every other retained row stays; only reapable pids are signalled" {
  local live dead stub ancestor
  start_fixture live sessKeep sleeper
  sleep 0 & dead=$!
  wait "$dead"
  ancestor=$$   # the test shell: an ancestor of reap.sh
  stub="$T/loops-fixed-rows.sh"
  cat > "$stub" <<'EOF'
#!/usr/bin/env bash
# rows: the classifier's parent (reap.sh or a subshell of it: own pid), a dead pid, an ancestor with another reason,
# and a live non-own fixture. All retained; none reapable.
row() { jq -cn --argjson pid "$1" --arg why "$2" '{pid: $pid, session_id: "sessKeep", scratchpad: "x", age_seconds: 5, command: "c", classification: "retained", basis: null, reason: $why}'; }
jq -cn --argjson c "[$(row "$PPID" not-wait-loop-shape),$(row "$FX_DEAD" not-wait-loop-shape),$(row "$FX_ANC" own-session),$(row "$FX_LIVE" not-wait-loop-shape)]" \
  '{project_slug: "s", scratchpad_root: "r", min_age_seconds: 0, blind: false, candidates: $c}'
EOF
  export FX_DEAD="$dead" FX_ANC="$ancestor" FX_LIVE="$live"
  reap_run "$stub" --reap --grace 1 --min-age 0
  [ "$rc" -eq 0 ]
  # dropped: reap.sh's own parent row and the dead pid (reason not-wait-loop-shape)
  [ "$(printf '%s' "$out" | jq '.retained | length')" -eq 2 ]
  [ "$(reason_in "$out" "$ancestor")" = "own-session" ]       # other reasons are never dropped, even for an own pid
  [ "$(reason_in "$out" "$live")" = "not-wait-loop-shape" ]   # a live, non-own row is kept
  if in_list "$out" '.retained' "$dead"; then false; fi
  # the event agrees with the report
  [ "$(event_count)" -eq 1 ]
  [ "$(jq '.retained | length' "$EVENTS")" -eq 2 ]
  [ "$(jq '.terminated | length' "$EVENTS")" -eq 0 ]
  # nothing was reapable, so nothing was signalled
  is_alive "$live"
  is_alive "$ancestor"
}

# ---------------------------------------------------------------------------
# usage
# ---------------------------------------------------------------------------

@test "usage errors exit 2 and write no event" {
  local rc2
  for args in "--scratchpad E99_S01_T01" "" "--scratchpad --include-failed" "--scratchpad --harness-tasks /nonexistent" "E99_S01_T01 --min-age 5"; do
    rc2=0
    # shellcheck disable=SC2086
    bash "$REAP" $args >/dev/null 2>&1 || rc2=$?
    [ "$rc2" -eq 2 ] || { echo "args '$args' exited $rc2, expected 2" >&2; false; }
  done
  [ "$(event_count)" -eq 0 ]
}

# ---------------------------------------------------------------------------
# Anti-vacuity probe (story DoD)
# ---------------------------------------------------------------------------

@test "anti-vacuity probe: the safety cases fail against a classifier that marks everything reapable" {
  local stub before after c rc pid out
  before="$(cksum < "$LOOPS_REAL")"
  stub="$(make_reap_everything_stub)"
  [ "$stub" != "$LOOPS_REAL" ]
  [[ "$stub" == "$T"/* ]]

  # Sanity: the stub really changes the answer (a young loop is retained by the real classifier, reapable by the stub).
  # Without this the probe below could be failing for an unrelated reason.
  start_fixture pid sessProbe loop
  out="$(bash "$LOOPS_REAL" --project-dir "$PROJ" --scratchpad-root "$SPROOT" --min-age 3600)"
  [ "$(printf '%s' "$out" | jq -r --argjson p "$pid" '[.candidates[] | select(.pid == $p)][0].classification')" = "retained" ]
  out="$(bash "$stub" --project-dir "$PROJ" --scratchpad-root "$SPROOT" --min-age 3600)"
  [ "$(printf '%s' "$out" | jq -r --argjson p "$pid" '[.candidates[] | select(.pid == $p)][0].classification')" = "reapable" ]
  reset_fixture

  for c in case_live_other_session case_young_loop case_own_shell; do
    # Control: the real classifier passes the case.
    rc=0; "$c" "$LOOPS_REAL" || rc=$?
    if [ "$rc" -ne 0 ]; then
      echo "probe control: $c did not pass against the real classifier (rc=$rc)" >&2
      return 1
    fi
    reset_fixture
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
    reset_fixture
  done

  # The real classifier was never touched.
  after="$(cksum < "$LOOPS_REAL")"
  [ "$before" = "$after" ]
}

@test "the suite never names the real scratchpad tree" {
  # Every scratchpad path the fixtures build is under the per-test temp root.
  [[ "$SPROOT" == "$T"/* ]]
  [[ "$(sp_path x)" != /private/tmp/claude-* ]]
  # and no assignment or argument in this file points at it (the comment text above is the only mention).
  [ "$(grep -v '^ *#' "$BATS_TEST_FILENAME" | grep -c '/private/tmp/claude-[0-9]')" -eq 0 ]
}
