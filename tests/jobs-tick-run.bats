#!/usr/bin/env bats
# bats file_tags=tier:slow
#
# Coverage for running due entries in scripts/jobs-tick.sh (E107_S02_T02): `run_entry`, its run-time kind check, the
# per-entry timeout with process-group termination, failure isolation, the log file and stdin from /dev/null.
#
# Contract under test: the "RUNNING AN ENTRY" and "Log" paragraphs in the header comment of scripts/jobs-tick.sh.
# The counters, the lock, --dry-run and the event shape are E107_S02_T03's suite, not this one.
#
# Isolation. Everything lives under $BATS_TEST_TMPDIR: the project root (JENGA_PROJECT_ROOT -> $PROJ, with the
# scripts/ fixtures the allow-list requires and a project/.workflows/ for the workflow cases), the registry, state
# file, events file, lock directory and log file, each passed with its own flag so the real project/ is never touched.
# Fixture scripts are chmod-ed inside that temp tree only. scripts/jobs-tick.sh itself is called as `bash ...` and is
# never chmod-ed. Every entry has every_n 1, so it is due on the first tick.
#
# Cost. A `kind: workflow` entry makes the registry validator, the run-time gate and `run-state.sh start` each build the
# workflow catalog (tens of seconds on a slow machine), so only two cases use one; everything else runs scripts.
# JENGA_JOBS_KILL_GRACE is lowered so the timeout cases do not wait out the default two seconds.

bats_require_minimum_version 1.5.0

setup() {
  unset JENGA_JOBS_FILE JENGA_JOBS_STATE_FILE JENGA_JOBS_EVENTS_FILE JENGA_JOBS_LOCK_DIR JENGA_JOBS_LOG_FILE \
        JENGA_JOBS_ENTRY_TIMEOUT JENGA_JOBS_LOCK_STALE_SECONDS
  REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  TICK="$REPO/scripts/jobs-tick.sh"
  [ -f "$TICK" ] || skip "scripts/jobs-tick.sh is not in this tree"
  [ -f "$REPO/project/configs/workflow.json" ] || skip "project/configs/workflow.json is not in this tree"

  T="$BATS_TEST_TMPDIR"
  PROJ="$T/proj"
  MARKS="$T/marks"
  mkdir -p "$PROJ/project/configs" "$PROJ/project/.workflows" "$PROJ/scripts" "$MARKS"
  cp "$REPO/project/configs/workflow.json" "$PROJ/project/configs/workflow.json"

  REG="$T/jobs.json"
  STATE="$T/state.json"
  EVENTS="$T/events.jsonl"
  LOCK="$T/tick.lock.d"
  LOG="$T/jobs-tick.log"
  export JENGA_PROJECT_ROOT="$PROJ" PROJ MARKS REG
  export JENGA_JOBS_KILL_GRACE=0.3
}

# --- helpers -----------------------------------------------------------------------------------------------------

# mkscript NAME : a fixture under $PROJ/scripts/ with the body from stdin, executable.
mkscript() {
  { printf '#!/bin/bash\n'; cat; } > "$PROJ/scripts/$1"
  chmod +x "$PROJ/scripts/$1"
}

# ent ID KIND REF : one every_n 1 entry as JSON.
ent() {
  jq -cn --arg id "$1" --arg kind "$2" --arg ref "$3" '{id: $id, kind: $kind, ref: $ref, every_n: 1}'
}

# mkreg ENTRY... : the registry at $REG holding the given entry objects.
mkreg() {
  local joined="" e
  for e in "$@"; do
    if [ -n "$joined" ]; then joined="$joined,$e"; else joined="$e"; fi
  done
  printf '{"config_version":1,"tick_minutes":15,"entries":[%s]}\n' "$joined" | jq . > "$REG"
}

# tick [ARGS...] : one tick, everything redirected to the temp tree. Sets $status and $output (stdout and stderr).
tick() {
  run bash "$TICK" --registry "$REG" --state-file "$STATE" --events-file "$EVENTS" --lock-dir "$LOCK" \
    --log-file "$LOG" "$@"
}

# res ID FIELD : a field of one entry's result in the (single) tick event.
res() {
  jq -r --arg id "$1" ".results[] | select(.id == \$id) | $2" "$EVENTS"
}

# gone PID : succeeds once the process no longer exists (waits up to 4 s for it to be reaped).
gone() {
  local i=0
  while [ "$i" -lt 20 ]; do
    kill -0 "$1" 2>/dev/null || return 0
    sleep 0.2
    i=$((i + 1))
  done
  return 1
}

# tick_open_stdin [ARGS...] : like tick, but the tick's own stdin is a pipe that stays open and never delivers a byte, so
# an entry that inherited it would block (a read would time out, not see end of file). The pipe is closed afterwards.
tick_open_stdin() {
  mkfifo "$T/blockin"
  sleep 600 > "$T/blockin" &
  HOLDER=$!
  run bash "$TICK" --registry "$REG" --state-file "$STATE" --events-file "$EVENTS" --lock-dir "$LOCK" \
    --log-file "$LOG" "$@" < "$T/blockin"
  kill "$HOLDER" 2>/dev/null
  wait "$HOLDER" 2>/dev/null || true
}

# a script that records a marker and exits with the given code
ok_script() { mkscript "$1.sh" <<EOF
echo ran > "\$MARKS/$1"
exit ${2:-0}
EOF
}

# --- the run itself ------------------------------------------------------------------------------------------------

@test "a due script entry runs and its outcome is in the single tick event" {
  ok_script one 0
  mkreg "$(ent one script scripts/one.sh)"
  tick
  [ "$status" -eq 0 ]
  [ -f "$MARKS/one" ]
  [ "$(wc -l < "$EVENTS" | tr -d ' ')" = 1 ]
  [ "$(jq -r '.event' "$EVENTS")" = jobs_tick ]
  [ "$(jq -c '.ran' "$EVENTS")" = '["one"]' ]
  [ "$(jq -c '.failed' "$EVENTS")" = '[]' ]
  [ "$(res one .status)" = ok ]
  [ "$(res one .exit_code)" = 0 ]
  [ "$(res one '.duration_ms | type')" = number ]
}

@test "a failing entry is recorded failed and does not stop the next due entry" {
  ok_script bad 3
  ok_script after 0
  mkreg "$(ent bad script scripts/bad.sh)" "$(ent after script scripts/after.sh)"
  tick
  [ "$status" -eq 0 ]
  [ -f "$MARKS/bad" ]
  [ -f "$MARKS/after" ]
  [ "$(res bad .status)" = failed ]
  [ "$(res bad .exit_code)" = 3 ]
  [ "$(res after .status)" = ok ]
  [ "$(jq -c '.failed' "$EVENTS")" = '["bad"]' ]
  [ "$(jq -c '.ran' "$EVENTS")" = '["after"]' ]
}

@test "a timing-out entry is killed with its whole process group and the next entry still runs" {
  mkscript hang.sh <<'EOF'
sleep 300 &
echo $! > "$MARKS/grandchild.pid"
bash -c 'sleep 300' &
echo $! > "$MARKS/grandchild2.pid"
echo $$ > "$MARKS/leader.pid"
wait
EOF
  ok_script after 0
  mkreg "$(ent hang script scripts/hang.sh)" "$(ent after script scripts/after.sh)"
  tick --timeout 1
  [ "$status" -eq 0 ]
  [ "$(res hang .status)" = timeout ]
  [ "$(res hang '.duration_ms >= 1000')" = true ]
  [ "$(res after .status)" = ok ]
  [ -f "$MARKS/after" ]
  [ "$(jq -c '.failed' "$EVENTS")" = '["hang"]' ]
  gone "$(cat "$MARKS/leader.pid")"
  gone "$(cat "$MARKS/grandchild.pid")"
  gone "$(cat "$MARKS/grandchild2.pid")"
}

@test "a background process an entry leaves behind after exiting 0 does not outlive the tick" {
  mkscript leaver.sh <<'EOF'
sleep 300 > /dev/null 2>&1 &
echo $! > "$MARKS/left.pid"
exit 0
EOF
  mkreg "$(ent leaver script scripts/leaver.sh)"
  tick
  [ "$status" -eq 0 ]
  [ "$(res leaver .status)" = ok ]
  gone "$(cat "$MARKS/left.pid")"
}

@test "the entry's stdin is /dev/null: not a terminal and at end of file at once" {
  mkscript stdin.sh <<'EOF'
if [ -t 0 ]; then tty=tty; else tty=notty; fi
IFS= read -r -t 3 line
echo "$tty rc=$?" > "$MARKS/stdin"
EOF
  mkreg "$(ent stdin script scripts/stdin.sh)"
  tick_open_stdin
  [ "$status" -eq 0 ]
  [ "$(cat "$MARKS/stdin")" = "notty rc=1" ]
  [ "$(res stdin .status)" = ok ]
}

@test "entry stdout and stderr go to the log under a header with the entry id, not into the event or the tick's output" {
  mkscript talk.sh <<'EOF'
echo "hello-from-stdout"
echo "hello-from-stderr" >&2
EOF
  mkreg "$(ent talk script scripts/talk.sh)"
  tick
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  grep -q 'hello-from-stdout' "$LOG"
  grep -q 'hello-from-stderr' "$LOG"
  grep -Eq '^=== [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z talk \(script scripts/talk\.sh\) ===$' "$LOG"
  ! grep -q 'hello-from' "$EVENTS"
  # a second tick appends a second block rather than replacing the first
  tick
  [ "$(grep -c '^=== ' "$LOG")" = 2 ]
}

@test "the log defaults to the project's logs directory when no --log-file is given" {
  ok_script one 0
  mkreg "$(ent one script scripts/one.sh)"
  mkdir -p "$PROJ/project/logs"
  run bash "$TICK" --registry "$REG" --state-file "$STATE" --events-file "$EVENTS" --lock-dir "$LOCK"
  [ "$status" -eq 0 ]
  grep -q '^=== .* one (script scripts/one.sh) ===$' "$PROJ/project/logs/jobs-tick.log"
}

# --- the run-time check ------------------------------------------------------------------------------------------

@test "an entry the registry gains a bad kind for after tick start is refused and never run; a deleted script is missing" {
  mkscript editor.sh <<'EOF'
echo ran > "$MARKS/editor"
jq '(.entries[] | select(.id == "late") | .kind) = "shell"' "$REG" > "$REG.new" && mv "$REG.new" "$REG"
rm -f "$PROJ/scripts/gone.sh"
EOF
  ok_script late 0
  ok_script gone 0
  ok_script last 0
  mkreg "$(ent editor script scripts/editor.sh)" "$(ent late script scripts/late.sh)" \
        "$(ent gone script scripts/gone.sh)" "$(ent last script scripts/last.sh)"
  tick
  [ "$status" -eq 0 ]
  [ -f "$MARKS/editor" ]
  [ ! -e "$MARKS/late" ]
  [ ! -e "$MARKS/gone" ]
  [ -f "$MARKS/last" ]
  [ "$(res late .status)" = refused ]
  [ "$(res late .exit_code)" = null ]
  res late .note | grep -q 'kind "shell" is not allowed'
  [ "$(res gone .status)" = missing ]
  [ "$(res last .status)" = ok ]
  [ "$(jq -c '.failed' "$EVENTS")" = '["late","gone"]' ]
}

@test "an entry whose ref is edited after tick start is refused rather than run under either meaning" {
  mkscript editor.sh <<'EOF'
jq '(.entries[] | select(.id == "swap") | .ref) = "scripts/other.sh"' "$REG" > "$REG.new" && mv "$REG.new" "$REG"
EOF
  ok_script swap 0
  ok_script other 0
  mkreg "$(ent editor script scripts/editor.sh)" "$(ent swap script scripts/swap.sh)"
  tick
  [ "$status" -eq 0 ]
  [ ! -e "$MARKS/swap" ]
  [ ! -e "$MARKS/other" ]
  [ "$(res swap .status)" = refused ]
  res swap .note | grep -q 'changed after the tick started'
}

@test "an entry removed from the registry after tick start is refused" {
  mkscript editor.sh <<'EOF'
jq '.entries |= map(select(.id != "vanish"))' "$REG" > "$REG.new" && mv "$REG.new" "$REG"
EOF
  ok_script vanish 0
  mkreg "$(ent editor script scripts/editor.sh)" "$(ent vanish script scripts/vanish.sh)"
  tick
  [ "$status" -eq 0 ]
  [ ! -e "$MARKS/vanish" ]
  [ "$(res vanish .status)" = refused ]
}

# --- workflows ---------------------------------------------------------------------------------------------------

@test "a due compute-only workflow runs unattended (no terminal, no prompt, no model) and shows in the tick event" {
  mkscript wf-step.sh <<'EOF'
if [ -t 0 ]; then tty=tty; else tty=notty; fi
IFS= read -r -t 3 line
echo "$tty rc=$?" > "$MARKS/wf-stdin"
echo ran > "$MARKS/wf-ran"
EOF
  printf '%s\n' '{"id":"cw","name":"Compute only","description":"compute-only fixture","steps":[{"id":"a","type":"compute","command":"scripts/wf-step.sh"}]}' \
    > "$PROJ/project/.workflows/cw.json"
  ok_script plain 0
  mkreg "$(ent plain script scripts/plain.sh)" "$(ent wf workflow cw)"
  tick_open_stdin --timeout 300
  [ "$status" -eq 0 ]
  [ -f "$MARKS/wf-ran" ]
  [ "$(cat "$MARKS/wf-stdin")" = "notty rc=1" ]
  [ "$(wc -l < "$EVENTS" | tr -d ' ')" = 1 ]
  [ "$(jq -c '.ran' "$EVENTS")" = '["plain","wf"]' ]
  [ "$(res wf .kind)" = workflow ]
  [ "$(res wf .status)" = ok ]
  runs="$(bash "$REPO/scripts/resolve-root.sh" get workflow_runs)"
  [ "$(ls "$runs"/*.json | wc -l | tr -d ' ')" = 1 ]
  [ "$(jq -r '.status' "$runs"/*.json)" = completed ]
  [ "$(jq -r '.workflow_id' "$runs"/*.json)" = cw ]
  grep -q 'workflow cw complete' "$LOG"
}

@test "a workflow whose definition gains a non-compute step after tick start is refused and never started" {
  mkscript editor.sh <<'EOF'
printf '%s\n' '{"id":"cw","name":"Compute only","description":"now with a skill step","steps":[{"id":"a","type":"compute","command":"scripts/wf-step.sh"},{"id":"b","type":"skill","skill":"j.commit"}]}' \
  > "$PROJ/project/.workflows/cw.json"
EOF
  mkscript wf-step.sh <<'EOF'
echo ran > "$MARKS/wf-ran"
EOF
  printf '%s\n' '{"id":"cw","name":"Compute only","description":"compute-only fixture","steps":[{"id":"a","type":"compute","command":"scripts/wf-step.sh"}]}' \
    > "$PROJ/project/.workflows/cw.json"
  ok_script after 0
  mkreg "$(ent editor script scripts/editor.sh)" "$(ent wf workflow cw)" "$(ent after script scripts/after.sh)"
  tick --timeout 300
  [ "$status" -eq 0 ]
  [ ! -e "$MARKS/wf-ran" ]
  [ "$(res wf .status)" = refused ]
  res wf .note | grep -q 'b:skill'
  [ "$(res after .status)" = ok ]
  runs="$(bash "$REPO/scripts/resolve-root.sh" get workflow_runs)"
  [ -z "$(ls "$runs"/*.json 2>/dev/null)" ]
}

# --- the tick itself being stopped -------------------------------------------------------------------------------

@test "a TERM sent to the tick kills the running entry's process group and releases the lock" {
  mkscript long.sh <<'EOF'
sleep 300 &
echo $! > "$MARKS/long-child.pid"
echo $$ > "$MARKS/long.pid"
wait
EOF
  mkreg "$(ent long script scripts/long.sh)"
  bash "$TICK" --registry "$REG" --state-file "$STATE" --events-file "$EVENTS" --lock-dir "$LOCK" --log-file "$LOG" \
    --timeout 200 > /dev/null 2>&1 &
  tickpid=$!
  i=0
  while [ ! -s "$MARKS/long.pid" ] && [ "$i" -lt 100 ]; do sleep 0.2; i=$((i + 1)); done
  [ -s "$MARKS/long.pid" ]
  [ -d "$LOCK" ]
  kill -TERM "$tickpid"
  wait "$tickpid" || true
  gone "$(cat "$MARKS/long.pid")"
  gone "$(cat "$MARKS/long-child.pid")"
  [ ! -d "$LOCK" ]
}
