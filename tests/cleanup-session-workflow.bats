#!/usr/bin/env bats
# bats file_tags=tier:integration
#
# E107_S04_T01: the builtin workflow templates/workflows/cleanup-session.json and its step wrapper
# scripts/cleanup-session-step.sh.
#
# Isolation. Nothing here signals a process or removes a worktree. The two underlying scripts are never run for
# real: the wrapper's test seams (JENGA_CLEANUP_REAP_SCRIPT / JENGA_CLEANUP_TIDY_SCRIPT) point at stubs under
# $BATS_TEST_TMPDIR. The "consumer layout" is a copy of just what the package ships, placed at
# $PROJ/node_modules/@jenga-ai/agent/ in a temp project; the "repository layout" is the repository itself reached
# through a temp project whose node_modules/@jenga-ai/agent is a symlink to it. Fixture modes are set inside the
# temp tree only; no file of the repository is chmod-ed.
#
# Why the commands carry the node_modules/@jenga-ai/agent/ prefix: a compute `command` resolves relative to the
# project anchor with no package fallback (project/documentation/workflows.md, "Known limits"), so a builtin that
# ships to consumers must name it that way, like the shipped epic-wrap-up.

bats_require_minimum_version 1.5.0

setup() {
  unset JENGA_PROJECT_ROOT JENGA_WORKFLOWS_TEST_ROOT JENGA_CLEANUP_REAP_SCRIPT JENGA_CLEANUP_TIDY_SCRIPT
  REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  WF="$REPO/templates/workflows/cleanup-session.json"
  WRAP="$REPO/scripts/cleanup-session-step.sh"
  CMD="node_modules/@jenga-ai/agent/scripts/cleanup-session-step.sh"
  PROJ="$BATS_TEST_TMPDIR/proj"
  PKG="$PROJ/node_modules/@jenga-ai/agent"
}

# The consumer layout: what the package ships, copied into a temp project, plus the project's own registry.
make_consumer() {
  mkdir -p "$PROJ/project/configs" "$PKG/templates/workflows" "$PKG/skills/j-reap" "$PKG/skills/j-tidy"
  cp "$REPO/project/configs/workflow.json" "$PROJ/project/configs/workflow.json"
  cp -R "$REPO/scripts" "$PKG/scripts"
  cp "$WF" "$PKG/templates/workflows/cleanup-session.json"
  cp "$REPO/templates/workflow-schema.json" "$REPO/templates/playbook-types.json" "$PKG/templates/"
  cp -R "$REPO/skills/j-reap/scripts" "$PKG/skills/j-reap/scripts"
  cp -R "$REPO/skills/j-tidy/scripts" "$PKG/skills/j-tidy/scripts"
  chmod +x "$PKG/scripts/cleanup-session-step.sh"
}

# The repository layout: the temp project sees the repository as its package directory.
make_repo_layout() {
  mkdir -p "$PROJ/project/configs" "$PROJ/node_modules/@jenga-ai"
  cp "$REPO/project/configs/workflow.json" "$PROJ/project/configs/workflow.json"
  ln -s "$REPO" "$PKG"
}

resolve_cmd() { # <command>
  run --separate-stderr env JENGA_PROJECT_ROOT="$PROJ" bash "$REPO/scripts/workflow/resolve-compute-command.sh" "$1"
}

# ---- the definition -----------------------------------------------------------------------------------------

@test "the definition passes validate-workflow.sh" {
  run bash "$REPO/scripts/workflow/validate-workflow.sh" "$WF"
  [ "$status" -eq 0 ]
}

@test "it has exactly two steps, both compute" {
  [ "$(jq '.steps | length' "$WF")" -eq 2 ]
  [ "$(jq '[.steps[] | select(.type == "compute")] | length' "$WF")" -eq 2 ]
  [ "$(jq -r '.steps[0].args[0]' "$WF")" = "reap" ]
  [ "$(jq -r '.steps[1].args[0]' "$WF")" = "tidy" ]
}

@test "the description states the step-independence route and the unattended --own-scratchpad omission" {
  desc="$(jq -r '.description' "$WF")"
  [[ "$desc" == *"Step independence"* ]]
  [[ "$desc" == *"scripts/cleanup-session-step.sh"* ]]
  [[ "$desc" == *"always exits 0"* ]]
  [[ "$desc" == *"--own-scratchpad is omitted"* ]]
  [[ "$desc" == *"unattended"* ]]
}

@test "the steps run the unattended scratchpad reap and the auto-safe tidy through the wrapper" {
  grep -q 'skills/j-reap/scripts/reap.sh' "$WRAP"
  grep -q -- '--scratchpad --reap --json' "$WRAP"
  grep -q 'skills/j-tidy/scripts/auto-safe.sh' "$WRAP"
  ! grep -q -- '--own-scratchpad' <(grep -v '^#' "$WRAP")
}

@test "load-workflows.sh lists cleanup-session as builtin and no project-local file shadows it" {
  run bash "$REPO/scripts/workflow/load-workflows.sh"
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '.[] | select(.id == "cleanup-session") | .source')" = "builtin" ]
  [ ! -e "$REPO/project/.workflows/cleanup-session.json" ]
}

# ---- the wrapper --------------------------------------------------------------------------------------------

@test "the wrapper parses and prints usage" {
  bash -n "$WRAP"
  run bash "$WRAP" --help
  [ "$status" -eq 0 ]
  [[ "$output" == Usage:* ]]
}

@test "the wrapper rejects an unknown or missing step with exit 2" {
  run bash "$WRAP" bogus
  [ "$status" -eq 2 ]
  run bash "$WRAP"
  [ "$status" -eq 2 ]
}

@test "the wrapper exits 0 and records the exit code when the underlying command fails" {
  printf '#!/bin/bash\necho reap-ran\nexit 4\n' > "$BATS_TEST_TMPDIR/reap-stub.sh"
  JENGA_CLEANUP_REAP_SCRIPT="$BATS_TEST_TMPDIR/reap-stub.sh" run bash "$WRAP" reap
  [ "$status" -eq 0 ]
  [[ "$output" == *"reap-ran"* ]]
  [ "${lines[${#lines[@]}-1]}" = "cleanup-session-step: reap exit=4" ]
}

@test "the wrapper passes the unattended flags to reap.sh and none to auto-safe.sh" {
  printf '#!/bin/bash\necho "args:$*"\n' > "$BATS_TEST_TMPDIR/echo-stub.sh"
  JENGA_CLEANUP_REAP_SCRIPT="$BATS_TEST_TMPDIR/echo-stub.sh" run bash "$WRAP" reap
  [[ "$output" == *"args:--scratchpad --reap --json"* ]]
  JENGA_CLEANUP_TIDY_SCRIPT="$BATS_TEST_TMPDIR/echo-stub.sh" run bash "$WRAP" tidy
  [ "${lines[0]}" = "args:" ]
}

@test "a missing underlying script is reported as exit 127, still exit 0" {
  JENGA_CLEANUP_TIDY_SCRIPT="$BATS_TEST_TMPDIR/nope.sh" run --separate-stderr bash "$WRAP" tidy
  [ "$status" -eq 0 ]
  [ "$output" = "cleanup-session-step: tidy exit=127" ]
}

# ---- resolution, consumer layout and repository layout ------------------------------------------------------

@test "consumer layout: the wrapper command of both steps resolves" {
  make_consumer
  [ "$(jq -r '.steps[0].command' "$WF")" = "$CMD" ]
  [ "$(jq -r '.steps[1].command' "$WF")" = "$CMD" ]
  resolve_cmd "$CMD"
  [ "$status" -eq 0 ]
  [ "$output" = "$(cd -P "$PKG" && pwd -P)/scripts/cleanup-session-step.sh" ]
}

@test "consumer layout: both underlying scripts ship in the package the wrapper reads them from" {
  make_consumer
  [ -f "$PKG/skills/j-reap/scripts/reap.sh" ]
  [ -f "$PKG/skills/j-tidy/scripts/auto-safe.sh" ]
}

@test "consumer layout: load-workflows.sh run from the installed package lists cleanup-session as builtin" {
  make_consumer
  cd "$PROJ"
  run env JENGA_PROJECT_ROOT="$PROJ" bash "$PKG/scripts/workflow/load-workflows.sh"
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '.[] | select(.id == "cleanup-session") | .source')" = "builtin" ]
}

@test "repository layout: the wrapper command resolves (the wrapper is executable in the repository)" {
  make_repo_layout
  resolve_cmd "$CMD"
  [ "$status" -eq 0 ]
  [ "$output" = "$(cd -P "$REPO" && pwd -P)/scripts/cleanup-session-step.sh" ]
}

@test "source checkout: both step commands resolve with the repository itself as the anchor (no package directory)" {
  if [ -e "$REPO/node_modules/@jenga-ai/agent" ] || [ -L "$REPO/node_modules/@jenga-ai/agent" ]; then
    skip "this checkout has a consumer package directory, so the fallback is (rightly) not in play"
  fi
  run --separate-stderr env JENGA_PROJECT_ROOT="$REPO" bash "$REPO/scripts/workflow/resolve-compute-command.sh" "$(jq -r '.steps[0].command' "$WF")"
  [ "$status" -eq 0 ] || { echo "stderr=[$stderr]"; return 1; }
  [ "$output" = "$(cd -P "$REPO" && pwd -P)/scripts/cleanup-session-step.sh" ]
  run --separate-stderr env JENGA_PROJECT_ROOT="$REPO" bash "$REPO/scripts/workflow/resolve-compute-command.sh" "$(jq -r '.steps[1].command' "$WF")"
  [ "$status" -eq 0 ]
}

@test "repository layout: both underlying scripts exist where the wrapper reads them" {
  [ -f "$REPO/skills/j-reap/scripts/reap.sh" ]
  [ -f "$REPO/skills/j-tidy/scripts/auto-safe.sh" ]
}

# ---- the engine: step independence --------------------------------------------------------------------------

@test "with step one forced to a non-zero exit, step two still runs and the run completes" {
  make_consumer
  printf '#!/bin/bash\necho reap-failed\nexit 3\n' > "$BATS_TEST_TMPDIR/reap-stub.sh"
  printf '#!/bin/bash\necho tidy-ran > "%s"\n' "$BATS_TEST_TMPDIR/tidy-marker" > "$BATS_TEST_TMPDIR/tidy-stub.sh"
  export JENGA_CLEANUP_REAP_SCRIPT="$BATS_TEST_TMPDIR/reap-stub.sh" JENGA_CLEANUP_TIDY_SCRIPT="$BATS_TEST_TMPDIR/tidy-stub.sh"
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
  [ -f "$BATS_TEST_TMPDIR/tidy-marker" ]
}
