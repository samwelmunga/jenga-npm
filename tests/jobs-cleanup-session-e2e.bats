#!/usr/bin/env bats
# bats file_tags=tier:slow
#
# E107_S04_T03: the `cleanup-session` job, end to end through the real tick runner.
#
# What runs for real: scripts/jobs-tick.sh, the registry validator, the run-time gate, the builtin workflow
# templates/workflows/cleanup-session.json, the workflow engine (run-state.sh, next-step.sh, run-compute.sh), the
# command resolver (including its source-checkout fallback) and scripts/cleanup-session-step.sh. What is stubbed:
# the two underlying scripts, reap.sh and auto-safe.sh, through the documented JENGA_CLEANUP_REAP_SCRIPT and
# JENGA_CLEANUP_TIDY_SCRIPT seams of the step wrapper, so nothing is ever reaped, tidied or removed.
#
# Layout. The fixture project is a miniature SOURCE CHECKOUT, like this repository: it holds its own copy of scripts/,
# the two skill script directories, the schema files and the builtin workflow, and has no node_modules/@jenga-ai/agent.
# The workflow's commands carry that prefix, so a tick can run them only through the resolver's source-checkout
# fallback; that is the situation of this repository. The tick is the fixture's own copy (`bash $PROJ/scripts/jobs-tick.sh`,
# never chmod-ed). The registry, state file, events file, lock directory and log file are all temp files passed with
# their own flags, so the real project/ is never touched and no real crontab or LaunchAgent is involved.
#
# Cost. Each tick validates the registry, which resolves the workflow against the catalog (tens of seconds on a slow
# machine). The first case therefore runs the four ticks the criterion asks for and the second starts from a state
# file that already holds the counter at 3 (the documented state shape) so it needs only the fourth tick.

bats_require_minimum_version 1.5.0

setup() {
  unset JENGA_JOBS_FILE JENGA_JOBS_STATE_FILE JENGA_JOBS_EVENTS_FILE JENGA_JOBS_LOCK_DIR JENGA_JOBS_LOG_FILE \
        JENGA_JOBS_ENTRY_TIMEOUT JENGA_JOBS_LOCK_STALE_SECONDS JENGA_WORKFLOWS_TEST_ROOT
  REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  [ -f "$REPO/scripts/jobs-tick.sh" ] || skip "scripts/jobs-tick.sh is not in this tree"
  [ -f "$REPO/templates/workflows/cleanup-session.json" ] || skip "the cleanup-session workflow is not in this tree"
  [ -f "$REPO/project/configs/workflow.json" ] || skip "project/configs/workflow.json is not in this tree"

  T="$BATS_TEST_TMPDIR"
  PROJ="$T/proj"
  MARKS="$T/marks"
  REG="$T/jobs.json"
  STATE="$T/state.json"
  EVENTS="$T/events.jsonl"
  LOCK="$T/tick.lock.d"
  LOG="$T/jobs-tick.log"
  mkdir -p "$PROJ/project/configs" "$PROJ/templates/workflows" "$PROJ/skills/j-reap" "$PROJ/skills/j-tidy" "$MARKS"
  cp "$REPO/project/configs/workflow.json" "$PROJ/project/configs/workflow.json"
  cp -R "$REPO/scripts" "$PROJ/scripts"
  cp "$REPO/templates/workflow-schema.json" "$REPO/templates/playbook-types.json" "$PROJ/templates/"
  cp "$REPO/templates/workflows/cleanup-session.json" "$PROJ/templates/workflows/cleanup-session.json"
  cp -R "$REPO/skills/j-reap/scripts" "$PROJ/skills/j-reap/scripts"
  cp -R "$REPO/skills/j-tidy/scripts" "$PROJ/skills/j-tidy/scripts"
  chmod +x "$PROJ/scripts/cleanup-session-step.sh"
  TICK="$PROJ/scripts/jobs-tick.sh"
  [ ! -e "$PROJ/node_modules" ]

  # The entry under test, exactly as the project registry holds it.
  printf '{"config_version":1,"tick_minutes":15,"entries":[{"id":"cleanup-session","kind":"workflow","ref":"cleanup-session","every_n":4}]}\n' \
    | jq . > "$REG"

  export JENGA_PROJECT_ROOT="$PROJ" JENGA_JOBS_KILL_GRACE=0.3
  export JENGA_CLEANUP_REAP_SCRIPT="$T/reap-stub.sh" JENGA_CLEANUP_TIDY_SCRIPT="$T/tidy-stub.sh"
  export MARKS
}

# stub PATH NAME EXIT : a recording stub of an underlying script. Each call appends its name and arguments to
# $MARKS/order and exits with EXIT.
stub() {
  { printf '#!/bin/bash\n'
    printf 'echo "%s $*" >> "%s/order"\n' "$2" "$MARKS"
    printf 'echo "%s-stub ran"\n' "$2"
    printf 'exit %s\n' "$3"; } > "$1"
}

# tick : one tick, everything redirected to the temp tree. Sets $status and $output.
tick() {
  run bash "$TICK" --registry "$REG" --state-file "$STATE" --events-file "$EVENTS" --lock-dir "$LOCK" \
    --log-file "$LOG" --timeout 600 "$@"
}

# runs_of NAME : how many times the stub NAME was called.
runs_of() {
  if [ -f "$MARKS/order" ]; then grep -c "^$1 " "$MARKS/order" || true; else echo 0; fi
}

@test "four ticks over the cleanup-session entry run the workflow once, on the fourth tick, steps in order" {
  stub "$T/reap-stub.sh" reap 0
  stub "$T/tidy-stub.sh" tidy 0
  local n
  for n in 1 2 3; do
    tick
    [ "$status" -eq 0 ] || { echo "tick $n: $output"; return 1; }
    [ "$(wc -l < "$EVENTS" | tr -d ' ')" = "$n" ]
    [ "$(tail -n 1 "$EVENTS" | jq -c '.ran')" = '[]' ]
    [ "$(tail -n 1 "$EVENTS" | jq -c '.due')" = '[]' ]
    [ "$(runs_of reap)" = 0 ]
    [ "$(runs_of tidy)" = 0 ]
    [ "$(jq -r '.entries["cleanup-session"].count' "$STATE")" = "$n" ]
  done
  tick
  [ "$status" -eq 0 ] || { echo "tick 4: $output"; return 1; }
  [ "$(wc -l < "$EVENTS" | tr -d ' ')" = 4 ]

  # The workflow ran exactly once, on the fourth tick: each step once, reap first.
  [ "$(runs_of reap)" = 1 ]
  [ "$(runs_of tidy)" = 1 ]
  [ "$(cut -d' ' -f1 "$MARKS/order" | tr '\n' ' ')" = "reap tidy " ]
  # The reap step gets the unattended scratchpad flags, the tidy step none.
  grep -q '^reap --scratchpad --reap --json$' "$MARKS/order"
  grep -q '^tidy $' "$MARKS/order"

  # The fourth tick event lists the entry as ok.
  [ "$(tail -n 1 "$EVENTS" | jq -c '.due')" = '["cleanup-session"]' ]
  [ "$(tail -n 1 "$EVENTS" | jq -c '.ran')" = '["cleanup-session"]' ]
  [ "$(tail -n 1 "$EVENTS" | jq -c '.failed')" = '[]' ]
  [ "$(tail -n 1 "$EVENTS" | jq -r '.results[] | select(.id == "cleanup-session") | .status')" = ok ]
  [ "$(tail -n 1 "$EVENTS" | jq -r '.results[] | select(.id == "cleanup-session") | .kind')" = workflow ]
  # Its counter reset and the run was driven to completion.
  [ "$(jq -r '.entries["cleanup-session"].count' "$STATE")" = 0 ]
  grep -q 'workflow cleanup-session complete' "$LOG"
}

@test "with the first step's stub exiting non-zero, the second step still runs and the tick records ok" {
  stub "$T/reap-stub.sh" reap 3
  stub "$T/tidy-stub.sh" tidy 0
  # Counter already at 3 (state shape documented in scripts/jobs-tick.sh): this tick is the fourth.
  printf '{"state_version":1,"entries":{"cleanup-session":{"count":3,"last_run":null,"last_status":null}}}\n' > "$STATE"
  tick
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(runs_of reap)" = 1 ]
  [ "$(runs_of tidy)" = 1 ]
  [ "$(cut -d' ' -f1 "$MARKS/order" | tr '\n' ' ')" = "reap tidy " ]
  grep -q 'workflow cleanup-session complete' "$LOG"
  [ "$(wc -l < "$EVENTS" | tr -d ' ')" = 1 ]
  [ "$(jq -c '.ran' "$EVENTS")" = '["cleanup-session"]' ]
  [ "$(jq -r '.results[] | select(.id == "cleanup-session") | .status' "$EVENTS")" = ok ]
  [ "$(jq -c '.failed' "$EVENTS")" = '[]' ]
}

# ---- the project's own entry (cheap: no tick) ---------------------------------------------------------------

@test "this project's registry holds exactly the cleanup-session entry and the shipped default stays empty" {
  [ -f "$REPO/project/configs/jobs.json" ] || skip "project/configs/jobs.json is not in this tree"
  [ "$(jq -c '.entries' "$REPO/project/configs/jobs.json")" = '[{"id":"cleanup-session","kind":"workflow","ref":"cleanup-session","every_n":4}]' ]
  [ "$(jq -c '.entries' "$REPO/templates/jobs.json")" = '[]' ]
}
