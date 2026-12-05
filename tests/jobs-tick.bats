#!/usr/bin/env bats
# bats file_tags=tier:slow
#
# Coverage for the tick itself in scripts/jobs-tick.sh (E107_S02_T03): the per-entry counters and their schedule, the
# non-blocking lock, --dry-run, the one-event-per-tick rule, failure isolation across entries and the refusals that stop
# a registry from running anything it should not.
#
# Contract under test: the header comment of scripts/jobs-tick.sh ("State file", "Lock", "Event", "--dry-run" and
# "RUNNING AN ENTRY"). tests/jobs-tick-run.bats owns how a single entry is run (run-time gate, timeout and process-group
# kill, log file, stdin, workflow path, TERM to the tick); the cases here are chosen not to repeat those.
#
# Marker files. Every fixture entry appends one line to $MARKS/<name> each time it runs, so "ran exactly once" is a line
# count (`runs NAME`), never an inference from the event.
#
# Isolation. Everything lives under $BATS_TEST_TMPDIR: the project root (JENGA_PROJECT_ROOT -> $PROJ, with the scripts/
# fixtures the allow-list requires), the registry, state file, events file, lock directory and log file, each passed with
# its own flag, so neither the real project/data/ nor project/logs/events.json is ever read or written. Fixture scripts
# are chmod-ed inside that temp tree only. scripts/jobs-tick.sh is run as `bash ...` and never chmod-ed. Every background
# tick is recorded in $T/bgpids and `teardown` kills it, so a failing case cannot leave a runaway tick behind; the temp
# tree itself is bats' own and is removed by bats.
#
# Cost. No `kind: workflow` entry appears anywhere in this file (each costs tens of seconds on a slow machine). Every
# entry is a script, so a tick costs a second or so; the long cases are the six-tick schedule case and the two-simultaneous-
# ticks pair. JENGA_JOBS_KILL_GRACE is lowered so the timeout case does not wait out the default two seconds.
#
# THE ANTI-VACUITY PROBE. The overlap case ("two simultaneous ticks ... exactly once") only means something if it would
# FAIL without the lock. scripts/jobs-tick.sh has no environment seam that turns the lock off (and none is added: a
# switch that disables mutual exclusion has no business in a production script), so the probe builds a COPY of the
# script in $T/probe in which `acquire_lock` is replaced by a function that always succeeds and takes no lock. The copy
# sits in a scripts/ directory that symlinks every other file of the real scripts/ (so SCRIPT_DIR-relative lookups of
# validate-jobs.sh, events-append.sh, workflow/* and so on still resolve) next to symlinks for the repo's other top-level
# entries (jobs-entry.sh looks at ../templates). The patch is asserted to have applied (grep for the replacement, and the
# copy differs from the original), so the probe cannot pass vacuously by failing to patch. Both the real script (the
# positive control: one run, one tick-in-progress) and the patched copy (two runs, no tick-in-progress) go through the
# same `overlap_scenario` helper, so they run identical steps and only the lock differs.
#
# Note on assertions: bats runs a case under `set -e`, which does NOT trip on a command negated with `!`. Negative
# assertions here therefore use `[ ! ... ]`, or an explicit `if ...; then false; fi`, never a bare `! cmd`.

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
  mkdir -p "$PROJ/project/configs" "$PROJ/scripts" "$MARKS"
  cp "$REPO/project/configs/workflow.json" "$PROJ/project/configs/workflow.json"
  : > "$T/bgpids"

  REG="$T/jobs.json"
  STATE="$T/state.json"
  EVENTS="$T/events.jsonl"
  LOCK="$T/tick.lock.d"
  LOG="$T/jobs-tick.log"
  export JENGA_PROJECT_ROOT="$PROJ" PROJ MARKS REG
  export JENGA_JOBS_KILL_GRACE=0.3
}

teardown() {
  # Kill every background tick this case started (the tick's own TERM trap kills its running entry's group), then make
  # sure nothing is left; the temp tree is bats' to remove.
  local pid
  if [ -s "${T:-/nonexistent}/bgpids" ]; then
    while read -r pid; do
      [ -n "$pid" ] || continue
      kill -TERM "$pid" 2>/dev/null || true
    done < "$T/bgpids"
    sleep 0.3
    while read -r pid; do
      [ -n "$pid" ] || continue
      kill -KILL "$pid" 2>/dev/null || true
    done < "$T/bgpids"
  fi
  return 0
}

# --- helpers -----------------------------------------------------------------------------------------------------

# cscript NAME [EXTRA] : a fixture under $PROJ/scripts/ that appends one line to $MARKS/NAME and then runs EXTRA.
cscript() {
  {
    printf '#!/bin/bash\n'
    printf 'echo run >> "$MARKS/%s"\n' "$1"
    printf '%s\n' "${2:-:}"
  } > "$PROJ/scripts/$1.sh"
  chmod +x "$PROJ/scripts/$1.sh"
}

# runs NAME : how many times the fixture NAME ran (0 when it never did).
runs() {
  if [ -f "$MARKS/$1" ]; then wc -l < "$MARKS/$1" | tr -d ' '; else echo 0; fi
}

# entn ID REF N : one script entry with every_n N as JSON.
entn() {
  jq -cn --arg id "$1" --arg ref "$2" --argjson n "$3" '{id: $id, kind: "script", ref: $ref, every_n: $n}'
}

# mkreg ENTRY... : the registry at $REG holding the given entry objects.
mkreg() {
  local joined="" e
  for e in "$@"; do
    if [ -n "$joined" ]; then joined="$joined,$e"; else joined="$e"; fi
  done
  printf '{"config_version":1,"tick_minutes":15,"entries":[%s]}\n' "$joined" | jq . > "$REG"
}

# tick_with SCRIPT [ARGS...] : one tick of SCRIPT, everything redirected to the temp tree. Sets $status and $output.
tick_with() {
  local script="$1"
  shift
  run bash "$script" --registry "$REG" --state-file "$STATE" --events-file "$EVENTS" --lock-dir "$LOCK" \
    --log-file "$LOG" "$@"
}

# tick [ARGS...] : one tick of the real script.
tick() { tick_with "$TICK" "$@"; }

# nevents : the number of lines in the events file (0 when there is none).
nevents() {
  if [ -f "$EVENTS" ]; then wc -l < "$EVENTS" | tr -d ' '; else echo 0; fi
}

# ran_seq : the "ran" list of every tick event, one compact JSON array per line, in tick order.
ran_seq() { jq -c '.ran' "$EVENTS"; }

# state_count ID : the stored counter of one entry.
state_count() { jq -r --arg id "$1" '.entries[$id].count' "$STATE"; }

# overlap_scenario SCRIPT : two ticks of SCRIPT started in the background together against one registry holding a single
# entry that sleeps for two seconds, so the second tick's start falls inside the first's run for certain. Waits for both.
# Sets SLEEPY_RUNS (lines in the entry's marker), SKIPPED_N (events with skipped tick-in-progress) and RAN_N (events that
# ran the entry). Identical for the real script and for the probe copy: only SCRIPT differs.
overlap_scenario() {
  local script="$1" pa pb
  cscript sleepy 'sleep 2'
  mkreg "$(entn sleepy scripts/sleepy.sh 1)"
  bash "$script" --registry "$REG" --state-file "$STATE" --events-file "$EVENTS" --lock-dir "$LOCK" --log-file "$LOG" \
    > "$T/tick-a.out" 2>&1 3>&- &
  pa=$!
  echo "$pa" >> "$T/bgpids"
  bash "$script" --registry "$REG" --state-file "$STATE" --events-file "$EVENTS" --lock-dir "$LOCK" --log-file "$LOG" \
    > "$T/tick-b.out" 2>&1 3>&- &
  pb=$!
  echo "$pb" >> "$T/bgpids"
  wait "$pa" || true
  wait "$pb" || true
  SLEEPY_RUNS="$(runs sleepy)"
  SKIPPED_N="$(jq -s '[.[] | select(.skipped == "tick-in-progress")] | length' "$EVENTS")"
  RAN_N="$(jq -s '[.[] | select(.ran == ["sleepy"])] | length' "$EVENTS")"
}

# make_probe_copy : sets $PROBE_TICK, a copy of scripts/jobs-tick.sh whose acquire_lock always succeeds and takes no lock.
make_probe_copy() {
  local root="$T/probe" f base
  mkdir -p "$root/scripts"
  # the repo's other top-level entries, so ../templates and friends resolve exactly as they do from the real scripts/
  for f in "$REPO"/*; do
    base="$(basename "$f")"
    [ "$base" = scripts ] || ln -s "$f" "$root/$base"
  done
  for f in "$REPO"/scripts/*; do
    base="$(basename "$f")"
    [ "$base" = jobs-tick.sh ] || ln -s "$f" "$root/scripts/$base"
  done
  PROBE_TICK="$root/scripts/jobs-tick.sh"
  sed 's/^acquire_lock() {$/acquire_lock() { return 0; }\nacquire_lock_real_unused() {/' "$TICK" > "$PROBE_TICK"
  # the patch must have applied, or the probe proves nothing
  grep -q '^acquire_lock() { return 0; }$' "$PROBE_TICK"
  if cmp -s "$TICK" "$PROBE_TICK"; then false; fi
  bash -n "$PROBE_TICK"
  # and the symlinked layout must resolve: the patched copy finds its siblings through SCRIPT_DIR
  [ -f "$root/scripts/validate-jobs.sh" ]
  [ -f "$root/scripts/events-append.sh" ]
  [ -d "$root/scripts/workflow" ]
}

# --- the schedule: counters and every_n ----------------------------------------------------------------------------

@test "four ticks over every_n 4 run the entry once, on the fourth" {
  cscript slow4
  mkreg "$(entn slow4 scripts/slow4.sh 4)"
  tick; [ "$status" -eq 0 ]; [ "$(runs slow4)" = 0 ]
  tick; [ "$status" -eq 0 ]; [ "$(runs slow4)" = 0 ]
  tick; [ "$status" -eq 0 ]; [ "$(runs slow4)" = 0 ]
  [ "$(state_count slow4)" = 3 ]
  tick; [ "$status" -eq 0 ]; [ "$(runs slow4)" = 1 ]
  [ "$(state_count slow4)" = 0 ]
  [ "$(jq -r '.entries.slow4.last_status' "$STATE")" = ok ]
  [ "$(ran_seq | tr '\n' ' ')" = '[] [] [] ["slow4"] ' ]
}

@test "every_n 1 runs the entry on every tick" {
  cscript each
  mkreg "$(entn each scripts/each.sh 1)"
  tick; [ "$status" -eq 0 ]
  tick; [ "$status" -eq 0 ]
  tick; [ "$status" -eq 0 ]
  [ "$(runs each)" = 3 ]
  [ "$(ran_seq | tr '\n' ' ')" = '["each"] ["each"] ["each"] ' ]
}

@test "two entries with different every_n run on their own schedules" {
  cscript a
  cscript b
  mkreg "$(entn a scripts/a.sh 2)" "$(entn b scripts/b.sh 3)"
  local i
  for i in 1 2 3 4 5 6; do
    tick
    [ "$status" -eq 0 ]
  done
  # a is due on ticks 2, 4 and 6; b on ticks 3 and 6
  [ "$(runs a)" = 3 ]
  [ "$(runs b)" = 2 ]
  [ "$(ran_seq | tr '\n' ' ')" = '[] ["a"] ["b"] ["a"] [] ["a","b"] ' ]
}

@test "removing an entry between ticks stops it and prunes its state" {
  cscript keep
  cscript drop
  mkreg "$(entn keep scripts/keep.sh 1)" "$(entn drop scripts/drop.sh 1)"
  tick; [ "$status" -eq 0 ]
  [ "$(jq -c '.entries | keys' "$STATE")" = '["drop","keep"]' ]
  mkreg "$(entn keep scripts/keep.sh 1)"
  tick; [ "$status" -eq 0 ]
  [ "$(runs keep)" = 2 ]
  [ "$(runs drop)" = 1 ]
  [ "$(jq -c '.entries | keys' "$STATE")" = '["keep"]' ]
  [ "$(jq -c '.pruned' <<< "$(tail -n 1 "$EVENTS")")" = '["drop"]' ]
  [ "$(jq -c '.pruned' <<< "$(head -n 1 "$EVENTS")")" = '[]' ]
}

@test "lowering every_n between ticks makes the entry due on the next tick" {
  cscript lowered
  mkreg "$(entn lowered scripts/lowered.sh 10)"
  tick; [ "$status" -eq 0 ]
  tick; [ "$status" -eq 0 ]
  [ "$(runs lowered)" = 0 ]
  [ "$(state_count lowered)" = 2 ]
  mkreg "$(entn lowered scripts/lowered.sh 3)"
  tick; [ "$status" -eq 0 ]
  [ "$(runs lowered)" = 1 ]
  [ "$(state_count lowered)" = 0 ]
}

# --- the lock -------------------------------------------------------------------------------------------------------

@test "two simultaneous ticks run the entry exactly once between them and the other records tick-in-progress" {
  overlap_scenario "$TICK"
  [ "$SLEEPY_RUNS" = 1 ]
  [ "$(nevents)" = 2 ]
  [ "$SKIPPED_N" = 1 ]
  [ "$RAN_N" = 1 ]
  # the skipped tick did nothing: no due entries, no run, and its event says why
  [ "$(jq -s -c '[.[] | select(.skipped == "tick-in-progress") | .due, .ran]' "$EVENTS")" = '[[],[]]' ]
  # the lock is gone once both ticks are done
  [ ! -d "$LOCK" ]
}

@test "ANTI-VACUITY PROBE: with the lock disabled the same two simultaneous ticks run the entry twice" {
  make_probe_copy
  overlap_scenario "$PROBE_TICK"
  # the overlap case would fail here: both ticks ran the entry and neither saw a held lock
  [ "$SLEEPY_RUNS" = 2 ]
  [ "$SKIPPED_N" = 0 ]
  [ "$RAN_N" = 2 ]
  [ "$(nevents)" = 2 ]
  # the probe copy is otherwise the real script: neither tick reported a held lock, and none was ever taken
  if grep -q 'another tick holds' "$T/tick-a.out" "$T/tick-b.out"; then false; fi
  [ ! -d "$LOCK" ]
}

@test "a fresh lock held by someone else skips the tick: tick-in-progress, nothing runs, state untouched, lock left alone" {
  cscript held
  mkreg "$(entn held scripts/held.sh 1)"
  mkdir "$LOCK"
  echo 99999999 > "$LOCK/pid"
  tick
  [ "$status" -eq 0 ]
  [ "$(runs held)" = 0 ]
  [ ! -e "$STATE" ]
  [ "$(nevents)" = 1 ]
  [ "$(jq -r '.event' "$EVENTS")" = jobs_tick ]
  [ "$(jq -r '.skipped' "$EVENTS")" = tick-in-progress ]
  [ "$(jq -c '[.due, .ran, .failed]' "$EVENTS")" = '[[],[],[]]' ]
  [ "$(jq -r '.lock_age_seconds | type' "$EVENTS")" = number ]
  # the foreign lock is not the skipped tick's to release
  [ -d "$LOCK" ]
  [ "$(cat "$LOCK/pid")" = 99999999 ]
}

@test "a stale lock is reclaimed: the tick runs, says so, and releases the lock" {
  cscript reclaimed
  mkreg "$(entn reclaimed scripts/reclaimed.sh 1)"
  mkdir "$LOCK"
  echo 99999999 > "$LOCK/pid"
  touch -t 200001010000 "$LOCK"
  tick --stale-seconds 60
  [ "$status" -eq 0 ]
  [ "$(runs reclaimed)" = 1 ]
  [[ "$output" == *"reclaiming stale lock"* ]]
  [ "$(nevents)" = 1 ]
  [ "$(jq -r '.skipped' "$EVENTS")" = null ]
  [ "$(jq -c '.ran' "$EVENTS")" = '["reclaimed"]' ]
  [ ! -d "$LOCK" ]
}

# --- failure isolation ---------------------------------------------------------------------------------------------

@test "a failing entry, a timing-out entry and a missing script each leave the later entry running" {
  # "gone" passes the registry validation (its script exists at tick start); the failing entry ahead of it deletes the
  # script, so by the time the tick reaches "gone" it is missing
  cscript bad 'rm -f "$PROJ/scripts/gone.sh"; exit 7'
  cscript slow 'sleep 60'
  cscript gone
  cscript after
  mkreg "$(entn bad scripts/bad.sh 1)" "$(entn slow scripts/slow.sh 1)" "$(entn gone scripts/gone.sh 1)" \
        "$(entn after scripts/after.sh 1)"
  # a generous 3 s so a slow machine cannot time out the entries that are meant to finish; only "slow" (60 s) can
  tick --timeout 3
  [ "$status" -eq 0 ]
  [ "$(runs bad)" = 1 ]
  [ "$(runs slow)" = 1 ]
  [ "$(runs gone)" = 0 ]
  [ "$(runs after)" = 1 ]
  [ "$(jq -r '.results[] | select(.id == "bad") | .status' "$EVENTS")" = failed ]
  [ "$(jq -r '.results[] | select(.id == "slow") | .status' "$EVENTS")" = timeout ]
  [ "$(jq -r '.results[] | select(.id == "gone") | .status' "$EVENTS")" = missing ]
  [ "$(jq -r '.results[] | select(.id == "after") | .status' "$EVENTS")" = ok ]
  [ "$(jq -c '.failed' "$EVENTS")" = '["bad","slow","gone"]' ]
  [ "$(jq -c '.ran' "$EVENTS")" = '["after"]' ]
  # every outcome reset its counter and was recorded; only entries that really ran got a last_run
  [ "$(jq -r '.entries.bad.last_status' "$STATE")" = failed ]
  [ "$(jq -r '.entries.slow.last_status' "$STATE")" = timeout ]
  [ "$(jq -r '.entries.gone.last_status' "$STATE")" = missing ]
  [ "$(jq -r '.entries.gone.last_run' "$STATE")" = null ]
  [ "$(jq -r '.entries.after.last_run | type' "$STATE")" = string ]
  [ "$(state_count bad)" = 0 ]
  [ "$(state_count gone)" = 0 ]
}

# --- registries the tick must not run ------------------------------------------------------------------------------

@test "a registry that already holds a skill kind when the tick starts is invalid: nothing runs, one invalid-registry event" {
  cscript innocent
  mkreg "$(entn innocent scripts/innocent.sh 1)" \
        "$(jq -cn '{id: "model", kind: "skill", ref: "j.commit", every_n: 1}')"
  tick
  [ "$status" -eq 1 ]
  [ "$(runs innocent)" = 0 ]
  [ ! -e "$STATE" ]
  [ "$(nevents)" = 1 ]
  [ "$(jq -r '.skipped' "$EVENTS")" = invalid-registry ]
  [ "$(jq -c '[.due, .ran]' "$EVENTS")" = '[[],[]]' ]
  jq -r '.errors | join(" ")' "$EVENTS" | grep -q 'kind "skill"'
}

@test "a skill kind hand-edited into the registry while a tick runs is refused at run time and the later entry still runs" {
  # the same window as the "bad kind after tick start" case of jobs-tick-run.bats, but for the kind this epic rules out
  # most firmly (a skill would run the model unattended), and with the entry after it checked for isolation
  cscript editor "jq '(.entries[] | select(.id == \"sneaky\") | .kind) = \"skill\"' \"\$REG\" > \"\$REG.new\" && mv \"\$REG.new\" \"\$REG\""
  cscript sneaky
  cscript later
  mkreg "$(entn editor scripts/editor.sh 1)" "$(entn sneaky scripts/sneaky.sh 1)" "$(entn later scripts/later.sh 1)"
  tick
  [ "$status" -eq 0 ]
  [ "$(runs editor)" = 1 ]
  [ "$(runs sneaky)" = 0 ]
  [ "$(runs later)" = 1 ]
  [ "$(jq -r '.results[] | select(.id == "sneaky") | .status' "$EVENTS")" = refused ]
  jq -r '.results[] | select(.id == "sneaky") | .note' "$EVENTS" | grep -q 'kind "skill" is not allowed'
  [ "$(jq -c '.failed' "$EVENTS")" = '["sneaky"]' ]
}

@test "an invalid registry runs nothing: invalid-registry event, exit 1, no state, no marker" {
  cscript never
  printf '{"config_version":1,"tick_minutes":15,"entries":[{"id":"never","kind":"script","ref":"scripts/never.sh"' > "$REG"
  tick
  [ "$status" -eq 1 ]
  [ "$(runs never)" = 0 ]
  [ ! -e "$MARKS/never" ]
  [ ! -e "$STATE" ]
  [ "$(nevents)" = 1 ]
  [ "$(jq -r '.event' "$EVENTS")" = jobs_tick ]
  [ "$(jq -r '.skipped' "$EVENTS")" = invalid-registry ]
  [ "$(jq -c '[.due, .ran, .failed]' "$EVENTS")" = '[[],[],[]]' ]
  [ ! -d "$LOCK" ]
}

# --- --dry-run and the event count ---------------------------------------------------------------------------------

@test "--dry-run runs nothing, advances no counter, takes no lock and writes no event" {
  cscript wouldrun
  cscript wouldwait
  mkreg "$(entn wouldrun scripts/wouldrun.sh 1)" "$(entn wouldwait scripts/wouldwait.sh 9)"
  # a real tick first, so there is a state file whose bytes can be compared; then a lock held by someone else, which a
  # dry run must neither wait for nor remove
  tick; [ "$status" -eq 0 ]
  [ "$(runs wouldrun)" = 1 ]
  before="$(cksum < "$STATE")"
  nbefore="$(nevents)"
  mkdir "$LOCK"
  echo 99999999 > "$LOCK/pid"
  tick --dry-run
  [ "$status" -eq 0 ]
  [ "$(runs wouldrun)" = 1 ]
  [ "$(runs wouldwait)" = 0 ]
  [ "$(cksum < "$STATE")" = "$before" ]
  [ "$(nevents)" = "$nbefore" ]
  [[ "$output" == *"would run"*wouldrun* ]]
  [[ "$output" == *"not due"*wouldwait* ]]
  [[ "$output" == *"no event written"* ]]
  [ -d "$LOCK" ]
  # and with no state file at all it creates none
  rm -f "$STATE"
  tick --dry-run
  [ "$status" -eq 0 ]
  [ ! -e "$STATE" ]
  [ "$(runs wouldrun)" = 1 ]
}

@test "--dry-run on an invalid registry exits 1 and still writes no event" {
  cscript wouldrun
  printf 'this is not json\n' > "$REG"
  tick --dry-run
  [ "$status" -eq 1 ]
  [ "$(runs wouldrun)" = 0 ]
  [ ! -e "$EVENTS" ]
  [ ! -e "$STATE" ]
}

@test "exactly one event per tick, whatever the tick did: ran, failed, nothing due" {
  cscript fine
  cscript broken 'exit 1'
  cscript idle
  mkreg "$(entn fine scripts/fine.sh 1)" "$(entn broken scripts/broken.sh 1)" "$(entn idle scripts/idle.sh 5)"
  [ "$(nevents)" = 0 ]
  tick; [ "$status" -eq 0 ]; [ "$(nevents)" = 1 ]
  tick; [ "$status" -eq 0 ]; [ "$(nevents)" = 2 ]
  # a tick with nothing due still writes its event
  mkreg "$(entn idle scripts/idle.sh 5)"
  tick; [ "$status" -eq 0 ]; [ "$(nevents)" = 3 ]
  [ "$(jq -c '.due' <<< "$(tail -n 1 "$EVENTS")")" = '[]' ]
  # every line is one compact jobs_tick event
  [ "$(jq -s -c '[.[] | .event] | unique' "$EVENTS")" = '["jobs_tick"]' ]
  [ "$(jq -c '.failed' <<< "$(sed -n 1p "$EVENTS")")" = '["broken"]' ]
}
