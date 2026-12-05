#!/usr/bin/env bats
# bats file_tags=tier:slow
#
# Coverage for the recurring-jobs registry tooling (E107_S01_T04): scripts/validate-jobs.sh (the validator, E107_S01_T02)
# and scripts/jobs-entry.sh (list/show/add/edit/remove, E107_S01_T03).
#
# Contract under test: the header comments of those two scripts and the "jobs.json" section of
# project/configs/README.md.
#
# Isolation. Every registry, project tree and script copy here is generated at test time under $BATS_TEST_TMPDIR,
# which bats creates beneath its own run directory and removes afterwards. setup() points the seams of the scripts at
# that directory so a forgotten argument cannot reach the real registry:
#   JENGA_PROJECT_ROOT            -> $PROJ, a temp tree (stub workflow.json, scripts/, project/.workflows/)
#   JENGA_JOBS_DEFAULT_FILE       -> $DEFAULT, a temp "shipped default" (the seed `add` copies)
#   JENGA_JOBS_FILE and WITH_LOCK_* are unset.
# Every writing case also names its registry with --registry. The real project/configs/jobs.json is never written;
# the last test checks its checksum against the one taken before the suite ran. The scripts are called as
# `bash scripts/...` and are never chmod-ed (they are mode 644 in git).
#
# Cost. Each `kind: workflow` entry makes the validator build the whole workflow catalog (tens of seconds on a slow
# machine), so only a handful of cases use one; everything else uses `kind: script` entries, which only run the
# allow-list resolver.
#
# Anti-vacuity (E50_S07_T07: a suite must not pass against a validator that accepts everything). The rejection
# checks are the two helpers `reject_check` (validator) and `entry_rejects` (entry tool). The "anti-vacuity" tests at
# the end run those SAME helpers against a validator stubbed to accept everything and assert they fail, and run them
# against the real one as the control that they can pass.

bats_require_minimum_version 1.5.0

load helpers/assertions

setup_file() {
  REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  if [ -f "$REPO/project/configs/jobs.json" ]; then
    shasum -a 256 "$REPO/project/configs/jobs.json" > "$BATS_FILE_TMPDIR/real-jobs.sha"
  else
    : > "$BATS_FILE_TMPDIR/real-jobs.sha"
  fi
}

setup() {
  unset JENGA_JOBS_FILE JENGA_JOBS_DEFAULT_FILE WITH_LOCK_STALE_SECONDS WITH_LOCK_TIMEOUT_SECONDS
  REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  VALIDATOR="$REPO/scripts/validate-jobs.sh"
  ENTRY="$REPO/scripts/jobs-entry.sh"
  [ -f "$VALIDATOR" ] || skip "scripts/validate-jobs.sh is not in this tree"
  [ -f "$ENTRY" ] || skip "scripts/jobs-entry.sh is not in this tree"
  [ -f "$REPO/project/configs/workflow.json" ] || skip "project/configs/workflow.json is not in this tree"

  T="$BATS_TEST_TMPDIR"
  PROJ="$T/proj"
  mkdir -p "$PROJ/project/configs" "$PROJ/project/.workflows/templates" "$PROJ/scripts" "$PROJ/other"
  cp "$REPO/project/configs/workflow.json" "$PROJ/project/configs/workflow.json"
  printf '#!/bin/sh\nexit 0\n' > "$PROJ/scripts/ok.sh"
  printf '#!/bin/sh\nexit 0\n' > "$PROJ/scripts/ok2.sh"
  printf '#!/bin/sh\nexit 0\n' > "$PROJ/scripts/plain.sh"
  printf '#!/bin/sh\nexit 0\n' > "$PROJ/other/outside.sh"
  chmod +x "$PROJ/scripts/ok.sh" "$PROJ/scripts/ok2.sh" "$PROJ/other/outside.sh"
  export JENGA_PROJECT_ROOT="$PROJ"

  DEFAULT="$T/default-jobs.json"
  printf '{\n  "config_version": 1,\n  "tick_minutes": 20,\n  "entries": []\n}\n' > "$DEFAULT"
  export JENGA_JOBS_DEFAULT_FILE="$DEFAULT"

  REG="$T/jobs.json"
}

# --- helpers -----------------------------------------------------------------------------------------------------

# ent ID KIND REF N: one entry as JSON.
ent() {
  jq -cn --arg id "$1" --arg kind "$2" --arg ref "$3" --argjson n "$4" '{id: $id, kind: $kind, ref: $ref, every_n: $n}'
}

# mkreg FILE ENTRY...: a registry with tick_minutes 15 holding the given entry objects.
mkreg() {
  local f="$1"
  shift
  local joined=""
  local e
  for e in "$@"; do
    if [ -n "$joined" ]; then joined="$joined,$e"; else joined="$e"; fi
  done
  printf '{"config_version":1,"tick_minutes":15,"entries":[%s]}\n' "$joined" | jq . > "$f"
}

sha() { shasum -a 256 "$1" | cut -d' ' -f1; }

# reject_check VALIDATOR FILE MESSAGE: succeeds only when the validator rejects FILE the way the rule says: exit 1,
# a FAIL verdict on stdout, exactly one finding on stderr, and that finding contains MESSAGE. Used by every rejection
# test and by the anti-vacuity probe.
reject_check() {
  local v="$1" f="$2" msg="$3"
  run --separate-stderr bash "$v" "$f"
  if [ "$status" -ne 1 ]; then
    printf 'reject_check: expected exit 1, got %s (stdout: %s; stderr: %s)\n' "$status" "$output" "$stderr"
    return 1
  fi
  case "$output" in
    "FAIL $f") ;;
    *) printf 'reject_check: expected a FAIL verdict, got: %s\n' "$output"; return 1 ;;
  esac
  if [ "${#stderr_lines[@]}" -ne 1 ]; then
    printf 'reject_check: expected exactly one finding, got %s: %s\n' "${#stderr_lines[@]}" "$stderr"
    return 1
  fi
  case "$stderr" in
    *"$f: "*"$msg"*) ;;
    *) printf 'reject_check: finding does not contain "%s": %s\n' "$msg" "$stderr"; return 1 ;;
  esac
  return 0
}

# entry_rejects ENTRY_SCRIPT REGISTRY ARGS...: runs `add`/`edit`/... with --registry REGISTRY and succeeds only when
# the tool refused with exit 11 and left REGISTRY byte-identical. Used by the rejection tests and the probe.
entry_rejects() {
  local script="$1" reg="$2" before after
  shift 2
  before="$(sha "$reg")"
  run --separate-stderr bash "$script" --registry "$reg" "$@"
  after="$(sha "$reg")"
  if [ "$status" -ne 11 ]; then
    printf 'entry_rejects: expected exit 11, got %s (stdout: %s; stderr: %s)\n' "$status" "$output" "$stderr"
    return 1
  fi
  if [ "$before" != "$after" ]; then
    printf 'entry_rejects: the registry changed (%s -> %s)\n' "$before" "$after"
    return 1
  fi
  return 0
}

# The real tests treat a helper failure as a test failure (a plain function call returning 1 aborts under bats).

# --- validator: the accepting side -------------------------------------------------------------------------------

@test "validator: a valid registry passes with exit 0, a PASS verdict and no stderr" {
  mkreg "$REG" "$(ent daily-a script scripts/ok.sh 1)" "$(ent nightly script scripts/ok2.sh 4)"
  run --separate-stderr bash "$VALIDATOR" "$REG"
  [ "$status" -eq 0 ]
  [ "$output" = "PASS $REG" ]
  [ -z "$stderr" ]
}

@test "validator: an empty entries list, tick_minutes 1 and tick_minutes 60 all pass" {
  local f
  for t in 1 60; do
    f="$T/tick-$t.json"
    printf '{"config_version":1,"tick_minutes":%s,"entries":[]}\n' "$t" > "$f"
    run --separate-stderr bash "$VALIDATOR" "$f"
    [ "$status" -eq 0 ]
    [ "$output" = "PASS $f" ]
  done
}

@test "validator: the shipped default registry templates/jobs.json passes (read only)" {
  [ -f "$REPO/templates/jobs.json" ] || skip "templates/jobs.json is not in this tree"
  run --separate-stderr bash "$VALIDATOR" "$REPO/templates/jobs.json"
  [ "$status" -eq 0 ]
}

@test "validator: several files are judged one by one and the exit is 1 when any is invalid" {
  mkreg "$T/good.json" "$(ent a script scripts/ok.sh 1)"
  mkreg "$T/bad.json" "$(ent a script scripts/ok.sh 0)"
  run --separate-stderr bash "$VALIDATOR" "$T/good.json" "$T/bad.json"
  [ "$status" -eq 1 ]
  assert_output_contains "PASS $T/good.json"
  assert_output_contains "FAIL $T/bad.json"
}

# --- validator: each rule fails with its own finding --------------------------------------------------------------

@test "validator rejects a bad tick_minutes (0, 61, a string, absent) with its own finding" {
  local f
  f="$T/t0.json";   printf '{"config_version":1,"tick_minutes":0,"entries":[]}\n' > "$f";    reject_check "$VALIDATOR" "$f" "bad tick_minutes"
  f="$T/t61.json";  printf '{"config_version":1,"tick_minutes":61,"entries":[]}\n' > "$f";   reject_check "$VALIDATOR" "$f" "bad tick_minutes"
  f="$T/tstr.json"; printf '{"config_version":1,"tick_minutes":"15","entries":[]}\n' > "$f"; reject_check "$VALIDATOR" "$f" "bad tick_minutes"
  f="$T/tabs.json"; printf '{"config_version":1,"entries":[]}\n' > "$f";                     reject_check "$VALIDATOR" "$f" "bad tick_minutes"
}

@test "validator rejects a bad every_n (0, negative, a string, a fraction, absent) with its own finding" {
  local f i=0 body
  for body in \
    '{"id":"a","kind":"script","ref":"scripts/ok.sh","every_n":0}' \
    '{"id":"a","kind":"script","ref":"scripts/ok.sh","every_n":-2}' \
    '{"id":"a","kind":"script","ref":"scripts/ok.sh","every_n":"1"}' \
    '{"id":"a","kind":"script","ref":"scripts/ok.sh","every_n":1.5}' \
    '{"id":"a","kind":"script","ref":"scripts/ok.sh"}'
  do
    i=$((i + 1))
    f="$T/n$i.json"
    mkreg "$f" "$body"
    reject_check "$VALIDATOR" "$f" "bad every_n"
  done
}

@test "validator rejects a duplicate entry id with its own finding" {
  mkreg "$REG" "$(ent same script scripts/ok.sh 1)" "$(ent same script scripts/ok2.sh 2)"
  reject_check "$VALIDATOR" "$REG" "duplicate entry id"
}

@test "validator rejects a malformed id (uppercase, underscore, leading dash, empty) with its own finding" {
  local f i=0 id
  for id in "Bad" "has_underscore" "-leading" ""; do
    i=$((i + 1))
    f="$T/id$i.json"
    mkreg "$f" "$(ent "$id" script scripts/ok.sh 1)"
    reject_check "$VALIDATOR" "$f" "malformed id"
  done
}

@test "validator rejects an unknown kind with its own 'unknown kind' finding, not the v1-cut one" {
  mkreg "$REG" "$(ent a cron scripts/ok.sh 1)"
  reject_check "$VALIDATOR" "$REG" "unknown kind"
  run --separate-stderr bash "$VALIDATOR" "$REG"
  assert_not_contains "$stderr" "unsupported kind"
}

@test "validator rejects kind skill with the v1-cut message, which differs from 'unknown kind'" {
  mkreg "$REG" "$(ent a skill j.status 1)"
  reject_check "$VALIDATOR" "$REG" "unsupported kind"
  run --separate-stderr bash "$VALIDATOR" "$REG"
  assert_contains "$stderr" "v1 cut"
  assert_not_contains "$stderr" "unknown kind"
}

@test "validator rejects kind playbook with the v1-cut message, which differs from 'unknown kind'" {
  mkreg "$REG" "$(ent a playbook some-playbook 1)"
  reject_check "$VALIDATOR" "$REG" "unsupported kind"
  run --separate-stderr bash "$VALIDATOR" "$REG"
  assert_contains "$stderr" "v1 cut"
  assert_not_contains "$stderr" "unknown kind"
}

@test "validator rejects a script ref that does not exist" {
  mkreg "$REG" "$(ent a script scripts/missing.sh 1)"
  reject_check "$VALIDATOR" "$REG" "script ref rejected"
  run --separate-stderr bash "$VALIDATOR" "$REG"
  assert_contains "$stderr" "scripts/missing.sh"
}

@test "validator rejects a script outside the allow-listed roots, even though it is executable" {
  [ -x "$PROJ/other/outside.sh" ]
  mkreg "$REG" "$(ent a script other/outside.sh 1)"
  reject_check "$VALIDATOR" "$REG" "script ref rejected"
  run --separate-stderr bash "$VALIDATOR" "$REG"
  assert_contains "$stderr" "other/outside.sh"
}

@test "validator rejects a script under an allow-listed root that is not executable" {
  [ ! -x "$PROJ/scripts/plain.sh" ]
  mkreg "$REG" "$(ent a script scripts/plain.sh 1)"
  reject_check "$VALIDATOR" "$REG" "script ref rejected"
}

@test "validator rejects a script ref with a parent-directory segment and one with shell metacharacters" {
  mkreg "$T/up.json" "$(ent a script scripts/../other/outside.sh 1)"
  reject_check "$VALIDATOR" "$T/up.json" "script ref rejected"
  mkreg "$T/meta.json" "$(ent a script 'scripts/ok.sh; echo hi' 1)"
  reject_check "$VALIDATOR" "$T/meta.json" "script ref rejected"
}

@test "validator reports every problem in a file, not only the first" {
  mkreg "$REG" "$(ent Bad cron scripts/ok.sh 0)" "$(ent a skill j.status 1)"
  run --separate-stderr bash "$VALIDATOR" "$REG"
  [ "$status" -eq 1 ]
  assert_contains "$stderr" "malformed id"
  assert_contains "$stderr" "unknown kind"
  assert_contains "$stderr" "bad every_n"
  assert_contains "$stderr" "unsupported kind"
}

@test "validator: usage error, unreadable file and malformed JSON have their own exit codes" {
  run --separate-stderr bash "$VALIDATOR"
  [ "$status" -eq 2 ]
  run --separate-stderr bash "$VALIDATOR" "$T/does-not-exist.json"
  [ "$status" -eq 1 ]
  assert_contains "$stderr" "cannot read file"
  printf '{ not json' > "$T/broken.json"
  run --separate-stderr bash "$VALIDATOR" "$T/broken.json"
  [ "$status" -eq 1 ]
  assert_contains "$stderr" "malformed JSON"
  printf '[]\n' > "$T/array.json"
  run --separate-stderr bash "$VALIDATOR" "$T/array.json"
  [ "$status" -eq 1 ]
  assert_contains "$stderr" "malformed JSON"
}

# --- validator: workflow refs (each costs a catalog build, so few and combined where it is safe) -------------------

# wf_define ID STEPS_JSON: write a workflow definition into the temp project.
wf_define() {
  jq -n --arg id "$1" --argjson steps "$2" '{id: $id, name: $id, description: "jobs-registry test fixture", steps: $steps}' \
    > "$PROJ/project/.workflows/$1.json"
}

COMPUTE_STEP='{"id":"a","type":"compute","command":"scripts/ok.sh"}'

@test "validator: a workflow whose steps are all compute passes" {
  wf_define wf-good "[$COMPUTE_STEP,{\"id\":\"b\",\"type\":\"compute\",\"command\":\"scripts/ok2.sh\"}]"
  mkreg "$REG" "$(ent good workflow wf-good 1)"
  run --separate-stderr bash "$VALIDATOR" "$REG"
  if [ "$status" -ne 0 ]; then
    printf 'stdout: %s\nstderr: %s\n' "$output" "$stderr"
  fi
  [ "$status" -eq 0 ]
  [ "$output" = "PASS $REG" ]
}

@test "validator rejects a workflow ref that does not resolve" {
  mkreg "$REG" "$(ent a workflow no-such-workflow 1)"
  reject_check "$VALIDATOR" "$REG" "workflow ref unresolved"
}

@test "validator rejects a workflow with a skill step even among compute steps" {
  wf_define wf-skill "[$COMPUTE_STEP,{\"id\":\"ask\",\"type\":\"skill\",\"skill\":\"j.status\"},$COMPUTE_STEP]"
  # The second compute step repeats id "a"; make the ids distinct so the definition itself stays valid.
  jq '.steps[2].id = "c"' "$PROJ/project/.workflows/wf-skill.json" > "$T/wf.tmp" && mv "$T/wf.tmp" "$PROJ/project/.workflows/wf-skill.json"
  mkreg "$REG" "$(ent a workflow wf-skill 1)"
  reject_check "$VALIDATOR" "$REG" "workflow step not compute"
  run --separate-stderr bash "$VALIDATOR" "$REG"
  assert_contains "$stderr" '"ask"'
}

@test "validator rejects a workflow with a render step even among compute steps" {
  printf 'report\n' > "$PROJ/project/.workflows/templates/r.md"
  wf_define wf-render "[$COMPUTE_STEP,{\"id\":\"out\",\"type\":\"render\",\"template\":\"project/.workflows/templates/r.md\",\"inputs\":{},\"outputs\":[{\"name\":\"report\",\"kind\":\"artifact\",\"type\":\"text\"}]}]"
  mkreg "$REG" "$(ent a workflow wf-render 1)"
  reject_check "$VALIDATOR" "$REG" "workflow step not compute"
  run --separate-stderr bash "$VALIDATOR" "$REG"
  assert_contains "$stderr" '"out"'
}

# --- entry tool: reading -----------------------------------------------------------------------------------------

@test "entry: list prints id, kind, ref and every_n tab separated; show prints one entry as JSON" {
  mkreg "$REG" "$(ent daily script scripts/ok.sh 1)" "$(ent weekly script scripts/ok2.sh 7)"
  run --separate-stderr bash "$ENTRY" --registry "$REG" list
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 2 ]
  [ "${lines[0]}" = "$(printf 'daily\tscript\tscripts/ok.sh\t1')" ]
  [ "${lines[1]}" = "$(printf 'weekly\tscript\tscripts/ok2.sh\t7')" ]
  run --separate-stderr bash "$ENTRY" --registry "$REG" show weekly
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '.every_n')" = "7" ]
  [ "$(printf '%s' "$output" | jq -r '.ref')" = "scripts/ok2.sh" ]
  run --separate-stderr bash "$ENTRY" --registry "$REG" show nope
  [ "$status" -eq 9 ]
}

@test "entry: path prints the registry in force; --registry beats JENGA_JOBS_FILE beats the project configs file" {
  mkreg "$T/flag.json" "$(ent a script scripts/ok.sh 1)"
  mkreg "$T/env.json" "$(ent b script scripts/ok.sh 1)"
  mkreg "$PROJ/project/configs/jobs.json" "$(ent c script scripts/ok.sh 1)"
  run --separate-stderr bash "$ENTRY" path
  [ "$output" = "$PROJ/project/configs/jobs.json" ]
  JENGA_JOBS_FILE="$T/env.json" run --separate-stderr bash "$ENTRY" path
  [ "$output" = "$T/env.json" ]
  JENGA_JOBS_FILE="$T/env.json" run --separate-stderr bash "$ENTRY" --registry "$T/flag.json" path
  [ "$output" = "$T/flag.json" ]
}

@test "entry: with no project registry the read-only subcommands fall back to the shipped default" {
  [ ! -e "$PROJ/project/configs/jobs.json" ]
  run --separate-stderr bash "$ENTRY" path
  [ "$status" -eq 0 ]
  [ "$output" = "$DEFAULT" ]
  assert_contains "$stderr" "shipped default"
  run --separate-stderr bash "$ENTRY" list
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$PROJ/project/configs/jobs.json" ]
}

@test "entry: an explicit --registry that does not exist is exit 4 for reads, with no fallback" {
  run --separate-stderr bash "$ENTRY" --registry "$T/nope.json" list
  [ "$status" -eq 4 ]
}

# --- entry tool: the write round trip ----------------------------------------------------------------------------

@test "entry: add, list, show, edit and remove round trip, each write validated and reported" {
  mkreg "$REG" "$(ent keep script scripts/ok2.sh 3)"

  run --separate-stderr bash "$ENTRY" --registry "$REG" add --id nightly --kind script --ref scripts/ok.sh --every-n 2
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '.ok')" = "true" ]
  [ "$(printf '%s' "$output" | jq -r '.action')" = "add" ]
  [ "$(printf '%s' "$output" | jq -r '.id')" = "nightly" ]
  [ "$(printf '%s' "$output" | jq -r '.changed')" = "true" ]
  [ "$(printf '%s' "$output" | jq -r '.registry')" = "$REG" ]
  run --separate-stderr bash "$ENTRY" --registry "$REG" list
  [ "${#lines[@]}" -eq 2 ]
  [ "${lines[0]}" = "$(printf 'keep\tscript\tscripts/ok2.sh\t3')" ]
  [ "${lines[1]}" = "$(printf 'nightly\tscript\tscripts/ok.sh\t2')" ]

  run --separate-stderr bash "$ENTRY" --registry "$REG" edit nightly --every-n 5 --ref scripts/ok2.sh
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '.action')" = "edit" ]
  [ "$(printf '%s' "$output" | jq -r '.changed')" = "true" ]
  run --separate-stderr bash "$ENTRY" --registry "$REG" show nightly
  [ "$(printf '%s' "$output" | jq -r '.every_n')" = "5" ]
  [ "$(printf '%s' "$output" | jq -r '.ref')" = "scripts/ok2.sh" ]
  [ "$(printf '%s' "$output" | jq -r '.kind')" = "script" ]

  run --separate-stderr bash "$ENTRY" --registry "$REG" remove nightly
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '.action')" = "remove" ]
  run --separate-stderr bash "$ENTRY" --registry "$REG" list
  [ "${#lines[@]}" -eq 1 ]
  [ "${lines[0]}" = "$(printf 'keep\tscript\tscripts/ok2.sh\t3')" ]

  run --separate-stderr bash "$VALIDATOR" "$REG"
  [ "$status" -eq 0 ]
}

@test "entry: add leaves the other entries and tick_minutes as they were" {
  mkreg "$REG" "$(ent first script scripts/ok.sh 1)" "$(ent second script scripts/ok2.sh 2)"
  jq '.tick_minutes = 42' "$REG" > "$T/r.tmp" && mv "$T/r.tmp" "$REG"
  run --separate-stderr bash "$ENTRY" --registry "$REG" add --id third --kind script --ref scripts/ok.sh --every-n 9
  [ "$status" -eq 0 ]
  [ "$(jq -r '.tick_minutes' "$REG")" = "42" ]
  [ "$(jq -c '.entries[0:2]' "$REG")" = "$(jq -cn '[{id:"first",kind:"script",ref:"scripts/ok.sh",every_n:1},{id:"second",kind:"script",ref:"scripts/ok2.sh",every_n:2}]')" ]
}

@test "entry: an edit that changes nothing writes nothing and reports changed false" {
  mkreg "$REG" "$(ent a script scripts/ok.sh 2)"
  local before
  before="$(sha "$REG")"
  run --separate-stderr bash "$ENTRY" --registry "$REG" edit a --every-n 2
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '.changed')" = "false" ]
  [ "$(sha "$REG")" = "$before" ]
}

@test "entry: removing the last entry leaves an empty entries list that still validates" {
  mkreg "$REG" "$(ent only script scripts/ok.sh 1)"
  run --separate-stderr bash "$ENTRY" --registry "$REG" remove only
  [ "$status" -eq 0 ]
  [ "$(jq -c '.entries' "$REG")" = "[]" ]
  [ "$(jq -r '.tick_minutes' "$REG")" = "15" ]
  run --separate-stderr bash "$VALIDATOR" "$REG"
  [ "$status" -eq 0 ]
  run --separate-stderr bash "$ENTRY" --registry "$REG" list
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "entry: an id collision is exit 8 and an unknown id is exit 9, both leaving the file as it was" {
  mkreg "$REG" "$(ent a script scripts/ok.sh 1)"
  local before
  before="$(sha "$REG")"
  run --separate-stderr bash "$ENTRY" --registry "$REG" add --id a --kind script --ref scripts/ok2.sh --every-n 1
  [ "$status" -eq 8 ]
  run --separate-stderr bash "$ENTRY" --registry "$REG" edit ghost --every-n 3
  [ "$status" -eq 9 ]
  run --separate-stderr bash "$ENTRY" --registry "$REG" remove ghost
  [ "$status" -eq 9 ]
  [ "$(sha "$REG")" = "$before" ]
}

@test "entry: field rule violations are exit 7 and usage errors are exit 2, before anything is written" {
  mkreg "$REG" "$(ent a script scripts/ok.sh 1)"
  local before
  before="$(sha "$REG")"
  run --separate-stderr bash "$ENTRY" --registry "$REG" add --id BAD --kind script --ref scripts/ok.sh --every-n 1
  [ "$status" -eq 7 ]
  run --separate-stderr bash "$ENTRY" --registry "$REG" add --id b --kind script --ref scripts/ok.sh --every-n 0
  [ "$status" -eq 7 ]
  run --separate-stderr bash "$ENTRY" --registry "$REG" add --id b --kind script --ref scripts/ok.sh --every-n x
  [ "$status" -eq 7 ]
  run --separate-stderr bash "$ENTRY" --registry "$REG" add --id b --kind "" --ref scripts/ok.sh --every-n 1
  [ "$status" -eq 7 ]
  run --separate-stderr bash "$ENTRY" --registry "$REG" add --id b --kind script --ref "" --every-n 1
  [ "$status" -eq 7 ]
  run --separate-stderr bash "$ENTRY" --registry "$REG" add --id b --kind script
  [ "$status" -eq 2 ]
  run --separate-stderr bash "$ENTRY" --registry "$REG" edit a
  [ "$status" -eq 2 ]
  run --separate-stderr bash "$ENTRY" --registry "$REG" frobnicate
  [ "$status" -eq 2 ]
  run --separate-stderr bash "$ENTRY" --registry "$REG" add --id b --kind script --ref scripts/ok.sh --every-n 1 --tick-minutes 5
  [ "$status" -eq 2 ]
  assert_contains "$stderr" "jenga config set jobs.tick_minutes"
  [ "$(sha "$REG")" = "$before" ]
}

# --- entry tool: a failed write leaves the registry byte-identical -----------------------------------------------

@test "entry: a rejected add leaves the registry byte-identical, names the registry and leaves no candidate file" {
  mkreg "$REG" "$(ent a script scripts/ok.sh 1)"

  entry_rejects "$ENTRY" "$REG" add --id b --kind skill --ref j.status --every-n 1
  assert_contains "$stderr" "unsupported kind"
  assert_contains "$stderr" "$REG: "
  assert_not_contains "$stderr" ".candidate."

  entry_rejects "$ENTRY" "$REG" add --id b --kind playbook --ref some-playbook --every-n 1
  assert_contains "$stderr" "unsupported kind"

  entry_rejects "$ENTRY" "$REG" add --id b --kind cron --ref scripts/ok.sh --every-n 1
  assert_contains "$stderr" "unknown kind"

  entry_rejects "$ENTRY" "$REG" add --id b --kind script --ref scripts/missing.sh --every-n 1
  assert_contains "$stderr" "script ref rejected"

  entry_rejects "$ENTRY" "$REG" add --id b --kind script --ref other/outside.sh --every-n 1
  assert_contains "$stderr" "script ref rejected"

  # No candidate file is left beside the registry (the lock bookkeeping file is not a candidate).
  [ -z "$(ls -A "$T" | grep candidate || true)" ]
}

@test "entry: a rejected edit leaves the registry byte-identical" {
  mkreg "$REG" "$(ent a script scripts/ok.sh 1)"
  entry_rejects "$ENTRY" "$REG" edit a --kind skill
  assert_contains "$stderr" "unsupported kind"
  entry_rejects "$ENTRY" "$REG" edit a --ref scripts/missing.sh
  assert_contains "$stderr" "script ref rejected"
}

@test "entry: control for the byte-identical checks, a valid add really does change the file" {
  mkreg "$REG" "$(ent a script scripts/ok.sh 1)"
  local before
  before="$(sha "$REG")"
  run --separate-stderr bash "$ENTRY" --registry "$REG" add --id b --kind script --ref scripts/ok2.sh --every-n 1
  [ "$status" -eq 0 ]
  [ "$(sha "$REG")" != "$before" ]
}

# --- entry tool: concurrency and first creation ------------------------------------------------------------------

@test "entry: two concurrent adds both land, the file validates and no candidate file is left" {
  mkreg "$REG" "$(ent base script scripts/ok.sh 1)"
  bash "$ENTRY" --registry "$REG" add --id par-one --kind script --ref scripts/ok.sh --every-n 1 > "$T/out1" 2> "$T/err1" &
  local p1=$!
  bash "$ENTRY" --registry "$REG" add --id par-two --kind script --ref scripts/ok2.sh --every-n 2 > "$T/out2" 2> "$T/err2" &
  local p2=$!
  local rc1=0 rc2=0
  wait "$p1" || rc1=$?
  wait "$p2" || rc2=$?
  if [ "$rc1" -ne 0 ] || [ "$rc2" -ne 0 ]; then
    printf 'rc1=%s rc2=%s\n--- err1\n%s\n--- err2\n%s\n' "$rc1" "$rc2" "$(cat "$T/err1")" "$(cat "$T/err2")"
  fi
  [ "$rc1" -eq 0 ]
  [ "$rc2" -eq 0 ]
  run --separate-stderr bash "$ENTRY" --registry "$REG" list
  [ "${#lines[@]}" -eq 3 ]
  assert_contains "$output" "par-one"
  assert_contains "$output" "par-two"
  assert_contains "$output" "base"
  run --separate-stderr bash "$VALIDATOR" "$REG"
  [ "$status" -eq 0 ]
  local leftovers
  leftovers="$(ls -A "$T" | grep -c 'candidate' || true)"
  [ "$leftovers" = "0" ]
}

@test "entry: the first add with no instance creates one from the shipped default and prints the notice" {
  [ ! -e "$REG" ]
  run --separate-stderr bash "$ENTRY" --registry "$REG" add --id first --kind script --ref scripts/ok.sh --every-n 3
  [ "$status" -eq 0 ]
  assert_contains "$stderr" "no registry at $REG; creating it from the shipped default"
  [ -f "$REG" ]
  # Seeded from the default, not from the entry alone: the default's tick_minutes (20) survived.
  [ "$(jq -r '.tick_minutes' "$REG")" = "20" ]
  [ "$(jq -r '.config_version' "$REG")" = "1" ]
  [ "$(jq -r '.entries | length' "$REG")" = "1" ]
  # The shipped default itself is untouched.
  [ "$(jq -c '.entries' "$DEFAULT")" = "[]" ]
  # A second add finds the instance and prints no notice.
  run --separate-stderr bash "$ENTRY" --registry "$REG" add --id second --kind script --ref scripts/ok2.sh --every-n 1
  [ "$status" -eq 0 ]
  assert_not_contains "$stderr" "shipped default"
}

@test "entry: the first add without --registry creates the project instance under the project configs directory" {
  [ ! -e "$PROJ/project/configs/jobs.json" ]
  run --separate-stderr bash "$ENTRY" add --id first --kind script --ref scripts/ok.sh --every-n 1
  [ "$status" -eq 0 ]
  assert_contains "$stderr" "from the shipped default"
  [ -f "$PROJ/project/configs/jobs.json" ]
  [ "$(jq -r '.entries[0].id' "$PROJ/project/configs/jobs.json")" = "first" ]
}

@test "entry: a rejected first add creates no registry; edit and remove never create one" {
  run --separate-stderr bash "$ENTRY" --registry "$REG" add --id first --kind skill --ref j.status --every-n 1
  [ "$status" -eq 11 ]
  [ ! -e "$REG" ]
  run --separate-stderr bash "$ENTRY" --registry "$REG" edit first --every-n 2
  [ "$status" -eq 4 ]
  run --separate-stderr bash "$ENTRY" --registry "$REG" remove first
  [ "$status" -eq 4 ]
  [ ! -e "$REG" ]
  [ -z "$(ls -A "$T" | grep candidate || true)" ]
}

@test "entry: a workflow entry is accepted when every step is compute and refused, registry untouched, when one is not" {
  wf_define wf-good "[$COMPUTE_STEP]"
  wf_define wf-skill "[$COMPUTE_STEP,{\"id\":\"ask\",\"type\":\"skill\",\"skill\":\"j.status\"}]"
  mkreg "$REG"
  run --separate-stderr bash "$ENTRY" --registry "$REG" add --id good --kind workflow --ref wf-good --every-n 1
  if [ "$status" -ne 0 ]; then
    printf 'stdout: %s\nstderr: %s\n' "$output" "$stderr"
  fi
  [ "$status" -eq 0 ]
  entry_rejects "$ENTRY" "$REG" add --id bad --kind workflow --ref wf-skill --every-n 1
  assert_contains "$stderr" "workflow step not compute"
}

# --- anti-vacuity probe -------------------------------------------------------------------------------------------
# These tests prove the rejection checks above cannot pass against a validator that accepts everything: the very
# same helpers are run against a stub that always says PASS, and must fail there.

# Rejection fixtures cheap enough to run twice (script kind only): file<TAB>message pairs written by mk_rejection_set.
mk_rejection_set() {
  REJECT_FILES=()
  REJECT_MSGS=()
  local f
  f="$T/rj-tick.json";   printf '{"config_version":1,"tick_minutes":0,"entries":[]}\n' > "$f"
  REJECT_FILES+=("$f"); REJECT_MSGS+=("bad tick_minutes")
  f="$T/rj-every.json";  mkreg "$f" "$(ent a script scripts/ok.sh 0)"
  REJECT_FILES+=("$f"); REJECT_MSGS+=("bad every_n")
  f="$T/rj-dup.json";    mkreg "$f" "$(ent a script scripts/ok.sh 1)" "$(ent a script scripts/ok2.sh 1)"
  REJECT_FILES+=("$f"); REJECT_MSGS+=("duplicate entry id")
  f="$T/rj-id.json";     mkreg "$f" "$(ent Bad script scripts/ok.sh 1)"
  REJECT_FILES+=("$f"); REJECT_MSGS+=("malformed id")
  f="$T/rj-kind.json";   mkreg "$f" "$(ent a cron scripts/ok.sh 1)"
  REJECT_FILES+=("$f"); REJECT_MSGS+=("unknown kind")
  f="$T/rj-skill.json";  mkreg "$f" "$(ent a skill j.status 1)"
  REJECT_FILES+=("$f"); REJECT_MSGS+=("unsupported kind")
  f="$T/rj-play.json";   mkreg "$f" "$(ent a playbook p 1)"
  REJECT_FILES+=("$f"); REJECT_MSGS+=("unsupported kind")
  f="$T/rj-missing.json"; mkreg "$f" "$(ent a script scripts/missing.sh 1)"
  REJECT_FILES+=("$f"); REJECT_MSGS+=("script ref rejected")
  f="$T/rj-outside.json"; mkreg "$f" "$(ent a script other/outside.sh 1)"
  REJECT_FILES+=("$f"); REJECT_MSGS+=("script ref rejected")
}

make_accept_all_validator() {
  STUB_VALIDATOR="$T/accept-all-validate-jobs.sh"
  cat > "$STUB_VALIDATOR" <<'EOF'
#!/usr/bin/env bash
# Stub: accepts everything.
for f in "$@"; do printf 'PASS %s\n' "$f"; done
exit 0
EOF
}

@test "anti-vacuity: against a validator stubbed to accept everything every rejection check fails" {
  mk_rejection_set
  make_accept_all_validator
  local i
  for i in "${!REJECT_FILES[@]}"; do
    if reject_check "$STUB_VALIDATOR" "${REJECT_FILES[$i]}" "${REJECT_MSGS[$i]}"; then
      printf 'the rejection check for "%s" passed against an accept-everything validator\n' "${REJECT_MSGS[$i]}"
      false
    fi
  done
}

@test "anti-vacuity control: the same rejection checks all pass against the real validator" {
  mk_rejection_set
  local i
  for i in "${!REJECT_FILES[@]}"; do
    reject_check "$VALIDATOR" "${REJECT_FILES[$i]}" "${REJECT_MSGS[$i]}"
  done
}

@test "anti-vacuity: with the validator stubbed to accept everything the entry tool's rejection check fails too" {
  local d="$T/stub-scripts"
  mkdir -p "$d"
  cp "$REPO/scripts/jobs-entry.sh" "$REPO/scripts/with-lock.sh" "$REPO/scripts/resolve-root.sh" "$d/"
  make_accept_all_validator
  cp "$STUB_VALIDATOR" "$d/validate-jobs.sh"
  mkreg "$REG" "$(ent a script scripts/ok.sh 1)"
  # Against the copy with the stub the invalid add is accepted (exit 0, file changed), so entry_rejects must fail.
  if entry_rejects "$d/jobs-entry.sh" "$REG" add --id b --kind skill --ref j.status --every-n 1; then
    printf 'entry_rejects passed although the validator accepts everything\n'
    false
  fi
  [ "$(jq -r '.entries | length' "$REG")" = "2" ]
  # Control: the same call against the real tool is a rejection.
  mkreg "$REG" "$(ent a script scripts/ok.sh 1)"
  entry_rejects "$ENTRY" "$REG" add --id b --kind skill --ref j.status --every-n 1
}

# --- last: the real registry was never touched ---------------------------------------------------------------------

@test "isolation: the real project/configs/jobs.json is byte-identical to its state before the suite" {
  if [ ! -s "$BATS_FILE_TMPDIR/real-jobs.sha" ]; then
    [ ! -f "$REPO/project/configs/jobs.json" ]
  else
    run shasum -a 256 -c "$BATS_FILE_TMPDIR/real-jobs.sha"
    [ "$status" -eq 0 ]
  fi
}
