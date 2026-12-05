#!/usr/bin/env bats
# bats file_tags=tier:integration
#
# E107_S04 story-closing verification: the cleanup-session workflow, run end to end against a FIXTURE project, ends a
# planted orphaned scratchpad loop and leaves a fixture live-session loop running.
#
# Chain under test: workflow engine (run-state.sh / next-step.sh) -> scripts/cleanup-session-step.sh reap
# -> reap.sh --scratchpad --reap --json (the REAL one) -> scratchpad-loops.sh (the REAL classifier).
#
# Sandbox. The wrapper hard-codes no scratchpad root or project dir (it acts on the current directory and the real
# /private/tmp/claude-<uid> tree), so the only seam is JENGA_CLEANUP_REAP_SCRIPT. It points at a shim under
# $BATS_TEST_TMPDIR that runs the real reap.sh with `--scratchpad-root <fixture> --project-dir <fixture> --min-age 2`
# added. Nothing here names or reads the real scratchpad tree. The tidy step is a stub (auto-safe.sh is never run).
# Candidates are only processes whose command line carries <fixture-root>/<slug>/, i.e. processes this file starts.
# Fixture loops are detached (double fork, setsid) and torn down by tag in teardown, which fails the test if any
# tagged process is still alive. The live "other session" is a shell named `claude` whose child is the loop.

bats_require_minimum_version 1.5.0

setup() {
  unset JENGA_PROJECT_ROOT JENGA_CLEANUP_REAP_SCRIPT JENGA_CLEANUP_TIDY_SCRIPT JENGA_SCRATCHPAD_LOOPS_SCRIPT JENGA_REAP_CALLER BASH_ENV
  REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  T="$(cd "$BATS_TEST_TMPDIR" && pwd -P)"
  PROJ="$T/proj"
  PKG="$PROJ/node_modules/@jenga-ai/agent"
  SPROOT="$T/sproot"
  EVENTS="$T/events.jsonl"
  FX="$T/fixture-pids"
  mkdir -p "$PROJ" "$SPROOT"
  : > "$FX"
  SLUG="$(printf '%s' "$PROJ" | tr '/' '-')"
  export JENGA_REAP_EVENTS_FILE="$EVENTS"
}

is_alive() {
  local st
  st="$(ps -o stat= -p "$1" 2>/dev/null | tr -d ' ')"
  [ -n "$st" ] || return 1
  case "$st" in Z*) return 1 ;; esac
  return 0
}

wait_gone() {
  local i
  for i in $(seq 1 50); do is_alive "$1" || return 0; sleep 0.1; done
  return 1
}

# start_fixture <varname> <session-id> <loop|claude-loop>
start_fixture() {
  local _var="$1" _sid="$2" _kind="$3" _sp _tag _pf _parent _pid _i
  _sp="$SPROOT/$SLUG/$_sid/scratchpad"
  mkdir -p "$_sp"
  _tag="cleanupfx${BATS_TEST_NUMBER:-0}x${RANDOM}${RANDOM}"
  _pf="$T/pid.$_tag"
  if [ "$_kind" = "claude-loop" ]; then
    _parent="$T/claude-parent.$_tag.sh"
    printf '%s\n' "bash -c 'cd $_sp; until false; do sleep 1; done' $_tag &" "echo \$! > '$_pf.child'" "wait" > "$_parent"
    ( perl -e 'use POSIX (); my $pf = shift; my $prog = shift;
               exit 0 if fork(); POSIX::setsid();
               open(my $f, ">", $pf) or die; print $f $$; close $f;
               exec { $prog } @ARGV or die' \
        "$_pf" "$(command -v bash)" claude "$_parent" "$_tag" ) 3>&- >/dev/null 2>&1 </dev/null
  else
    ( perl -e 'use POSIX (); my $pf = shift; exit 0 if fork(); POSIX::setsid();
               open(my $f, ">", $pf) or die; print $f $$; close $f; exec @ARGV or die' \
        "$_pf" bash -c "cd $_sp; until false; do sleep 1; done" "$_tag" ) 3>&- >/dev/null 2>&1 </dev/null
  fi
  for _i in $(seq 1 80); do [ -s "$_pf" ] && break; sleep 0.1; done
  [ -s "$_pf" ] || { echo "fixture '$_kind' did not start" >&2; return 99; }
  _pid="$(cat "$_pf")"
  printf '%s\t%s\n' "$_pid" "$_tag" >> "$FX"
  if [ "$_kind" = "claude-loop" ]; then
    for _i in $(seq 1 80); do [ -s "$_pf.child" ] && break; sleep 0.1; done
    [ -s "$_pf.child" ] || { echo "claude fixture child did not start" >&2; return 99; }
    _pid="$(cat "$_pf.child")"
  fi
  for _i in $(seq 1 50); do
    case "$(ps -o command= -p "$_pid" 2>/dev/null)" in *"$_sp"*) break ;; esac
    sleep 0.1
  done
  case "$(ps -o command= -p "$_pid" 2>/dev/null)" in *"$_sp"*) ;; *) echo "fixture pid $_pid lost its command line" >&2; return 99 ;; esac
  printf -v "$_var" '%s' "$_pid"
}

kill_fixtures() {
  local pid tag cmd pg
  [ -f "$FX" ] || return 0
  while IFS="$(printf '\t')" read -r pid tag; do
    [ -n "$pid" ] && [ -n "$tag" ] || continue
    cmd="$(ps -o command= -p "$pid" 2>/dev/null)" || cmd=""
    case "$cmd" in *"$tag"*) ;; *) continue ;; esac
    pg="$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')"
    if [ "$pg" = "$pid" ]; then kill -s KILL -- "-$pid" 2>/dev/null || true; fi
    kill -s KILL "$pid" 2>/dev/null || true
  done < "$FX"
  return 0
}

teardown() {
  local pid tag left i p
  cd "$T" 2>/dev/null || cd /
  kill_fixtures
  left=""
  for i in $(seq 1 40); do
    left=""
    if [ -f "$FX" ]; then
      while IFS="$(printf '\t')" read -r pid tag; do
        [ -n "$tag" ] || continue
        for p in $(pgrep -f "$tag" 2>/dev/null); do is_alive "$p" && left="$left $p"; done
      done < "$FX"
    fi
    [ -z "$left" ] && break
    kill_fixtures
    sleep 0.1
  done
  if [ -n "$left" ]; then echo "teardown: fixture process(es) still alive:$left" >&2; return 1; fi
  return 0
}

# The consumer layout (what the package ships) plus the shim and the tidy stub.
make_consumer() {
  mkdir -p "$PROJ/project/configs" "$PKG/templates/workflows" "$PKG/skills/j-reap" "$PKG/skills/j-tidy"
  cp "$REPO/project/configs/workflow.json" "$PROJ/project/configs/workflow.json"
  cp -R "$REPO/scripts" "$PKG/scripts"
  cp "$REPO/templates/workflows/cleanup-session.json" "$PKG/templates/workflows/cleanup-session.json"
  cp "$REPO/templates/workflow-schema.json" "$REPO/templates/playbook-types.json" "$PKG/templates/"
  cp -R "$REPO/skills/j-reap/scripts" "$PKG/skills/j-reap/scripts"
  cp -R "$REPO/skills/j-tidy/scripts" "$PKG/skills/j-tidy/scripts"
  chmod +x "$PKG/scripts/cleanup-session-step.sh"
  cat > "$T/reap-shim.sh" <<EOF
#!/usr/bin/env bash
exec bash "$PKG/skills/j-reap/scripts/reap.sh" "\$@" --scratchpad-root "$SPROOT" --project-dir "$PROJ" --min-age 2 --grace 1
EOF
  printf '#!/bin/bash\necho tidy-stub-ran > "%s"\n' "$T/tidy-marker" > "$T/tidy-stub.sh"
  export JENGA_CLEANUP_REAP_SCRIPT="$T/reap-shim.sh" JENGA_CLEANUP_TIDY_SCRIPT="$T/tidy-stub.sh"
}

@test "the cleanup-session workflow ends a planted orphaned loop and leaves a live-session loop running" {
  local orphan live
  make_consumer
  start_fixture orphan sessOrphan loop
  start_fixture live sessLive claude-loop
  sleep 3   # older than the shim's 2 s minimum age

  export JENGA_PROJECT_ROOT="$PROJ"
  cd "$PROJ"
  rid="$(bash "$PKG/scripts/workflow/run-state.sh" start cleanup-session)"
  [ -n "$rid" ]
  sig=none
  n=0
  while [ "$n" -lt 10 ] && [ "$sig" != complete ] && [ "$sig" != halted ]; do
    n=$((n + 1))
    out="$(bash "$PKG/scripts/workflow/next-step.sh" "$rid" </dev/null)"
    sig="$(printf '%s' "$out" | jq -r '.signal // "none"')"
  done
  [ "$sig" = complete ]

  wait_gone "$orphan"                       # the planted orphaned loop was ended by the workflow
  is_alive "$live"                          # the live-session loop is still running
  [ -f "$T/tidy-marker" ]                   # step two ran after step one
  [ "$(grep -c '"process_reap"' "$EVENTS")" -eq 1 ]
  [ "$(jq -r '.mode' "$EVENTS")" = "scratchpad" ]
  [ "$(jq --argjson p "$orphan" '.terminated | index($p) != null' "$EVENTS")" = "true" ]
  [ "$(jq --argjson p "$live" '(.terminated // []) | index($p) == null' "$EVENTS")" = "true" ]
}

@test "the wrapper's reap step against the fixture prints the exit line and exits 0, with the same outcome" {
  local orphan live out
  make_consumer
  start_fixture orphan sessOrphan loop
  start_fixture live sessLive claude-loop
  sleep 3
  cd "$PROJ"
  out="$(bash "$PKG/scripts/cleanup-session-step.sh" reap </dev/null)"
  case "$out" in *"cleanup-session-step: reap exit=0"*) ;; *) echo "no exit line: $out" >&2; return 1 ;; esac
  wait_gone "$orphan"
  is_alive "$live"
}
