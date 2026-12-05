#!/usr/bin/env bats
# bats file_tags=tier:integration
#
# Coverage for the `jenga config` descriptor layer (E68_S01_T05): the descriptor schema, the loader/validator
# (lib/config/descriptors.js via scripts/validate-config-descriptors.sh) and the ranked_list renderer
# (lib/config/render.js via scripts/render-config-list.sh).
#
# Contract under test: templates/config-descriptor-schema.json, project/documentation/config-descriptors.md, and the
# header comments of the two scripts.
#
# Isolation. Every case builds its own scratch tree under $BATS_TEST_TMPDIR (setup()):
#   $PROJ   a project root with project/configs/ holding COPIES of this repo's real configs, plus a workflow.json so
#           scripts/resolve-root.sh accepts it. JENGA_PROJECT_ROOT points at it.
#   $DESC   a descriptor directory for the cases that need their own descriptors (JENGA_CONFIG_DESCRIPTORS_DIR is
#           exported only by those cases; by default the shipped descriptors are used).
# This repo's own project/configs/ is only ever READ (to make the copies); one test snapshots it around a full flow
# and proves it is untouched. Fixtures live in tests/fixtures/config-descriptors/.
#
# The ranked_list per_line pattern is read out of templates/playbook-types.json with jq, never copied.
#
# Not tested, on purpose: running under Node 14 (the package engines floor). No Node 14 is available to the suite,
# so a static check (no post-14 APIs in lib/config/) stands in for it.

bats_require_minimum_version 1.5.0
load helpers/assertions

REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd -P)"
VALIDATE="$REPO_ROOT/scripts/validate-config-descriptors.sh"
RENDER="$REPO_ROOT/scripts/render-config-list.sh"
FIX="$REPO_ROOT/tests/fixtures/config-descriptors"
SHIPPED="$REPO_ROOT/templates/config-descriptors"

setup() {
  PROJ="$BATS_TEST_TMPDIR/proj"
  DESC="$BATS_TEST_TMPDIR/descriptors"
  mkdir -p "$PROJ/project/configs" "$DESC"
  cp "$REPO_ROOT"/project/configs/*.json "$PROJ/project/configs/"
  export JENGA_PROJECT_ROOT="$PROJ"
  unset JENGA_CONFIG_DESCRIPTORS_DIR
  PER_LINE="$(jq -r '.types.ranked_list.verify.per_line' "$REPO_ROOT/templates/playbook-types.json")"
}

# --- helpers ----------------------------------------------------------------------------------------------------

# demo_setup: install the demo descriptor (as $DESC/demo.json) and its config (as $PROJ/project/configs/demo.json).
demo_setup() {
  cp "$FIX/demo.json" "$DESC/demo.json"
  cp "${1:-$FIX/demo-config.json}" "$PROJ/project/configs/demo.json"
}

# mutate <jq filter>: write the demo descriptor with the filter applied to $DESC/demo.json, and the demo config.
mutate() {
  jq "$1" "$FIX/demo.json" > "$DESC/demo.json"
  cp "$FIX/demo-config.json" "$PROJ/project/configs/demo.json"
}

# rejects <jq filter> <message fragment>: the mutated descriptor must FAIL, naming the problem.
rejects() {
  mutate "$1"
  run bash "$VALIDATE" "$DESC/demo.json"
  [ "$status" -eq 1 ]
  assert_output_contains "FAIL $DESC/demo.json"
  assert_output_contains "$2"
}

# assert_ranked_list <expected line count>: every line of $output is `<n>. <id> — <text>` per the registry pattern,
# numbered 1..N in order, with exactly N lines (so no trailing menu or prompt line).
assert_ranked_list() {
  local expected="$1" n=0 line
  while IFS= read -r line; do
    n=$((n + 1))
    printf '%s\n' "$line" | grep -Eq -- "$PER_LINE" || { echo "line $n does not match $PER_LINE: $line" >&2; return 1; }
    case "$line" in "$n. "*) ;; *) echo "line $n is not numbered $n: $line" >&2; return 1 ;; esac
  done <<EOF
$output
EOF
  [ "$n" -eq "$expected" ] || { echo "expected $expected lines, got $n" >&2; return 1; }
}

# ================================================================================================================
# Schema and guide
# ================================================================================================================

@test "schema parses, enumerates the five types and the fields the guide documents" {
  run jq -r '.types | join(",")' "$REPO_ROOT/templates/config-descriptor-schema.json"
  [ "$status" -eq 0 ]
  [ "$output" = "integer,string,boolean,array,object" ]
  run jq -r '[.top_level | keys[]] | join(",")' "$REPO_ROOT/templates/config-descriptor-schema.json"
  [ "$output" = "description,descriptor_version,file,keys" ]
  run jq -r '[.key_fields | keys[]] | sort | join(",")' "$REPO_ROOT/templates/config-descriptor-schema.json"
  [ "$output" = "allowed,bump_on_change,default,description,editable,key,label,max,min,optional,pattern,pointer,type" ]
}

@test "the guide's exit-code table lists every code the schema defines" {
  local code
  for code in $(jq -r '.exit_codes | .[] | tostring' "$REPO_ROOT/templates/config-descriptor-schema.json"); do
    run grep -F "| \`$code\` |" "$REPO_ROOT/project/documentation/config-descriptors.md"
    [ "$status" -eq 0 ]
  done
}

# ================================================================================================================
# Validator: shipped descriptors
# ================================================================================================================

@test "the nine shipped descriptors validate against scratch copies of the real configs" {
  run bash "$VALIDATE" --all
  [ "$status" -eq 0 ]
  assert_output_not_contains "FAIL"
  [ "$(printf '%s\n' "$output" | grep -c '^PASS ')" -eq 9 ]
  for f in audit-config workflow scope-thresholds test-config playbook-config checklists conventions dashboard-config jobs; do
    assert_output_contains "PASS $SHIPPED/$f.json"
  done
}

@test "every key of every real config file is covered by exactly one editable-or-read-only entry" {
  local f key n
  for f in audit-config workflow scope-thresholds test-config playbook-config checklists dashboard-config jobs; do
    for key in $(jq -r 'keys[]' "$REPO_ROOT/project/configs/$f.json"); do
      n="$(jq --arg k "$key" '[.keys[] | select(.key == $k)] | length' "$SHIPPED/$f.json")"
      [ "$n" -eq 1 ] || { echo "$f.json key $key has $n descriptor entries" >&2; return 1; }
    done
  done
}

@test "only scalar keys are editable in the shipped descriptors" {
  run jq -s '[.[].keys[] | select(.editable == true) | .type] | unique' "$SHIPPED"/*.json
  [ "$status" -eq 0 ]
  # boolean: audit-config production_only; integer: the scope-thresholds and playbook-config settings; string: audit-config mode, severity_threshold and offline_behavior, test-config's two commit_* keys (E72_S01_T04) and three test_run_* keys (E72_S06_T01)
  [ "$(printf '%s' "$output" | jq -c .)" = '["boolean","integer","string"]' ]
  run jq -s '[.[].keys[] | select(.editable == true and .type == "string") | .key] | sort' "$SHIPPED"/*.json
  [ "$(printf '%s' "$output" | jq -c .)" = '["commit_prompt_default","commit_scope_map_file","mode","offline_behavior","progress_charset","progress_color","severity_threshold","test_default_suite_set","test_run_epic","test_run_story","test_run_task"]' ]
  run jq -s '[.[].keys[] | select(.type == "array" or .type == "object") | .editable] | unique' "$SHIPPED"/*.json
  [ "$(printf '%s' "$output" | jq -c .)" = '[false]' ]
}

@test "bump rules: nine scope-thresholds keys and max_composition_depth bump; checklists, workflow, test-config never" {
  run jq -r '[.keys[] | select(.editable == true) | .bump_on_change] | unique | join(",")' "$SHIPPED/scope-thresholds.json"
  [ "$output" = "threshold_version" ]
  run jq '[.keys[] | select(.editable == true)] | length' "$SHIPPED/scope-thresholds.json"
  [ "$output" -eq 9 ]
  run jq -r '.keys[] | select(.key == "max_composition_depth") | .bump_on_change' "$SHIPPED/playbook-config.json"
  [ "$output" = "config_version" ]
  run jq -r '.keys[] | select(.key == "tick_minutes") | .bump_on_change' "$SHIPPED/jobs.json"
  [ "$output" = "config_version" ]
  local f
  for f in checklists workflow test-config; do
    run jq '[.keys[] | select(has("bump_on_change"))] | length' "$SHIPPED/$f.json"
    [ "$output" -eq 0 ]
  done
  run jq '[.keys[] | select(.editable == true)] | length' "$SHIPPED/checklists.json"
  [ "$output" -eq 0 ]
}

# --- jobs.json: the recurring-jobs registry (E107_S01_T01) --------------------------------------------------------
# tick_minutes is the one editable key; entries is a read-only descriptor key (the validator requires every config key
# to be covered) whose pointer sends the user to the entry script instead of jenga config.

@test "jobs: tick_minutes is the only editable key, an integer 1-60 defaulting to 15 and bumping config_version" {
  local d="$SHIPPED/jobs.json"
  [ "$(jq -r '[.keys[].key] | join(",")' "$d")" = "config_version,tick_minutes,entries" ]
  [ "$(jq -c '[.keys[] | select(.editable == true) | .key]' "$d")" = '["tick_minutes"]' ]
  [ "$(jq -c '.keys[] | select(.key == "tick_minutes") | [.type, .default, .min, .max]' "$d")" = '["integer",15,1,60]' ]
  [ "$(jq -c '[.keys[] | select(.editable == false) | [.key, .pointer]]' "$d")" = '[["config_version","project/configs/README.md"],["entries","project/configs/README.md"]]' ]
}

@test "jobs: the shipped default has no entries; this project's instance differs only by the cleanup-session entry (E107_S04_T03)" {
  [ "$(jq -c '.' "$REPO_ROOT/templates/jobs.json")" = '{"config_version":1,"tick_minutes":15,"entries":[]}' ]
  [ "$(jq -c 'del(.entries)' "$REPO_ROOT/project/configs/jobs.json")" = "$(jq -c 'del(.entries)' "$REPO_ROOT/templates/jobs.json")" ]
  [ "$(jq -c '.entries' "$REPO_ROOT/project/configs/jobs.json")" = '[{"id":"cleanup-session","kind":"workflow","ref":"cleanup-session","every_n":4}]' ]
}

@test "jobs: the config-list line says one editable key and the key list shows entries read-only with its pointer" {
  run --separate-stderr bash "$RENDER"
  [ "$status" -eq 0 ]
  assert_output_contains "5. jobs — "
  run --separate-stderr bash "$RENDER" jobs
  [ "$status" -eq 0 ]
  assert_ranked_list 3
  assert_output_contains "entries — "
  assert_output_contains "[read-only; see project/configs/README.md]"
  assert_output_contains "tick_minutes — "
}

# --- dashboard-config.json: the optional terminal-progress settings (E92_S08_T03) ---------------------------------
# Decision of 2026-11-14 (E92_S08 "Decisions" 3): the two keys live in the EXISTING dashboard-config.json, are editable
# strings with an `allowed` list, and are `optional: true` because this repository's own file (and every existing
# project's) lacks them and the defaults apply: there is no migration.

@test "dashboard-config: progress_charset and progress_color are optional editable strings with allowed sets and the agreed defaults" {
  local d="$SHIPPED/dashboard-config.json"
  [ "$(jq -r '[.keys[].key] | join(",")' "$d")" = "dashboard_port,progress_charset,progress_color" ]
  run jq -c '.keys[] | select(.key == "progress_charset") | [.type, .editable, .default, .allowed, .optional, has("bump_on_change")]' "$d"
  [ "$output" = '["string",true,"utf8",["utf8","ascii"],true,false]' ]
  run jq -c '.keys[] | select(.key == "progress_color") | [.type, .editable, .default, .allowed, .optional, has("bump_on_change")]' "$d"
  [ "$output" = '["string",true,"auto",["auto","always","never"],true,false]' ]
  # the port key is unchanged and not optional
  [ "$(jq -c '.keys[0] | [.key, .optional]' "$d")" = '["dashboard_port",null]' ]
}

@test "dashboard-config: this repo's own file lacks both keys and the descriptor still validates against it" {
  [ "$(jq 'has("progress_charset") or has("progress_color")' "$REPO_ROOT/project/configs/dashboard-config.json")" = "false" ]
  run bash "$VALIDATE" "$SHIPPED/dashboard-config.json"
  [ "$status" -eq 0 ]
  assert_output_contains "PASS $SHIPPED/dashboard-config.json"
}

@test "optional: a descriptor key marked optional may be absent from the config file; an unmarked one may not" {
  mutate '.keys[3].optional = true'
  jq 'del(.flag)' "$FIX/demo-config.json" > "$PROJ/project/configs/demo.json"
  run bash "$VALIDATE" "$DESC/demo.json"
  [ "$status" -eq 0 ]
  # the same absence without the marker is still a problem
  demo_setup "$FIX/demo-config-missing-flag.json"
  run bash "$VALIDATE" "$DESC/demo.json"
  [ "$status" -eq 1 ]
  assert_output_contains 'key "flag": named by the descriptor but absent from demo.json'
}

@test "optional: a present optional key is still type-checked, and optional is rejected on a read-only key" {
  mutate '.keys[3].optional = true'
  jq '.flag = "yes"' "$FIX/demo-config.json" > "$PROJ/project/configs/demo.json"
  run bash "$VALIDATE" "$DESC/demo.json"
  [ "$status" -eq 1 ]
  assert_output_contains 'key "flag": declared type boolean'
  rejects '.keys[0].optional = true' 'field "optional" is only legal on editable keys'
  rejects '.keys[3].optional = "yes"' 'field "optional" must be a boolean'
}

# --- test-config.json: the editable commit options (E72_S01_T04) -------------------------------------------------
# Route 1 of the E72_S01_T04 decision: two FLAT editable string keys. The story's nested commit_options object is not
# expressible because editable: true is legal on scalar types only (lib/config/descriptors.js), so the schema is
# deliberately unchanged and these cases pin the flat shape.

@test "test-config: commit_prompt_default and commit_scope_map_file are editable strings with the agreed defaults and rules" {
  local d="$SHIPPED/test-config.json"
  [ "$(jq -r '[.keys[].key] | join(",")' "$d")" = "tools,commit_prompt_default,commit_scope_map_file,test_run_task,test_run_story,test_run_epic,test_default_suite_set,mirror_gate_threshold_seconds,manual_only_threshold_seconds,full_run_confirm_file_count,ask_before_run_seconds" ]
  run jq -c '.keys[] | select(.key == "commit_prompt_default") | [.type, .editable, .default, .allowed]' "$d"
  [ "$output" = '["string",true,"",["","skip","scoped","full"]]' ]
  run jq -c '.keys[] | select(.key == "commit_scope_map_file") | [.type, .editable, .default]' "$d"
  [ "$output" = '["string",true,"templates/test-scope-map.json"]' ]
  [ "$(jq '.keys[] | select(.key == "commit_scope_map_file") | has("pattern")' "$d")" = "true" ]
  # no nested commit_options object, and no bump rule on a file that has no version counter
  [ "$(jq '[.keys[] | select(.key == "commit_options")] | length' "$d")" -eq 0 ]
  [ "$(jq '[.keys[] | select(has("bump_on_change"))] | length' "$d")" -eq 0 ]
  [ "$(jq 'has("test_config_version")' "$REPO_ROOT/project/configs/test-config.json")" = "false" ]
}

@test "test-config: tools stays read-only with its original pointer, and the description no longer claims nothing is editable" {
  local d="$SHIPPED/test-config.json"
  [ "$(jq -r '.keys[] | select(.key == "tools") | .editable' "$d")" = "false" ]
  [ "$(jq -r '.keys[] | select(.key == "tools") | .pointer' "$d")" = "agents/tester.md (Tool Stack Management: tools are added only with user approval)" ]
  [ "$(jq '[.keys[] | select(.editable == false)] | length' "$d")" -eq 1 ]
  run jq -r '.description' "$d"
  assert_output_not_contains "nothing is editable"
  [ -f "$REPO_ROOT/agents/tester.md" ]
}

# The editable-default-equality loop was REMOVED on 2026-11-02 and is not to be reinstated. It
# asserted that this repository's live test-config.json holds every editable key at its SHIPPED
# descriptor default — false by construction, for the same reason the version-counter case below
# lost its own copy of this assertion.
#
# The removed loop's own comment was the proof: it had to exempt test_default_suite_set because
# "its descriptor default is \"\" while this repository configures a real membership, so the two are
# expected to differ." That is true of EVERY editable key the moment a project sets one — which is
# what editable means. commit_scope_map_file then reached the same state when E72_S07_T03 pointed it
# at project/configs/test-scope-map.json, and the case went red for a legitimate configuration
# change. Each new divergence would have needed another hand-written exemption.
#
# The tools-array assertions below are sound and are kept.
# See project/rapports/problems/E72_S08-removed-error-generating-guards.md.
@test "test-config: the live config carries a non-empty tools array" {
  local c="$REPO_ROOT/project/configs/test-config.json"
  [ "$(jq '.tools | type' "$c")" = '"array"' ]
  [ "$(jq '.tools | length' "$c")" -ge 1 ]
}

# --- test-config.json: the per-scope test-run policy keys (E72_S06_T01) ------------------------------------------
# Three FLAT editable string keys (the schema can only express an editable key as a scalar), same shape as
# commit_prompt_default but with no empty value: an absent key reads as its default, so "" is never needed.

@test "test-config: test_run_task, test_run_story and test_run_epic are editable strings defaulting to none, scoped and none, allowing none, scoped and full" {
  local d="$SHIPPED/test-config.json" key
  run jq -c '.keys[] | select(.key == "test_run_task") | [.type, .editable, .default, .allowed]' "$d"
  [ "$output" = '["string",true,"none",["none","scoped","full"]]' ]
  run jq -c '.keys[] | select(.key == "test_run_story") | [.type, .editable, .default, .allowed]' "$d"
  [ "$output" = '["string",true,"scoped",["none","scoped","full"]]' ]
  run jq -c '.keys[] | select(.key == "test_run_epic") | [.type, .editable, .default, .allowed]' "$d"
  [ "$output" = '["string",true,"none",["none","scoped","full"]]' ]
  for key in test_run_task test_run_story test_run_epic; do
    # each carries a label and a description, and no nested policy object or bump rule exists
    [ "$(jq -r --arg k "$key" '.keys[] | select(.key == $k) | (.label | length > 0) and (.description | length > 0)' "$d")" = "true" ]
    [ "$(jq --arg k "$key" '.keys[] | select(.key == $k) | has("bump_on_change")' "$d")" = "false" ]
  done
  [ "$(jq '[.keys[] | select(.key == "test_run")] | length' "$d")" -eq 0 ]
  # tools is untouched and still the only read-only key
  [ "$(jq -r '[.keys[] | select(.editable | not) | .key] | join(",")' "$d")" = "tools" ]
}

# --- test-config.json: the long-running test thresholds (E77_S06_T02) -------------------------------------------
# Two FLAT editable integer keys with no version counter (the file has none), read only through
# skills/j-test/scripts/test-thresholds.sh. Defaults 50 (pre-push gate) and 600 (manual-only, advisory).

@test "test-config: mirror_gate_threshold_seconds and manual_only_threshold_seconds are editable integers defaulting to 50 and 600, min 1, no bump rule" {
  local d="$SHIPPED/test-config.json" key
  run jq -c '.keys[] | select(.key == "mirror_gate_threshold_seconds") | [.type, .editable, .default, .min]' "$d"
  [ "$output" = '["integer",true,50,1]' ]
  run jq -c '.keys[] | select(.key == "manual_only_threshold_seconds") | [.type, .editable, .default, .min]' "$d"
  [ "$output" = '["integer",true,600,1]' ]
  for key in mirror_gate_threshold_seconds manual_only_threshold_seconds full_run_confirm_file_count ask_before_run_seconds; do
    [ "$(jq -r --arg k "$key" '.keys[] | select(.key == $k) | (.label | length > 0) and (.description | length > 0)' "$d")" = "true" ]
    [ "$(jq --arg k "$key" '.keys[] | select(.key == $k) | has("bump_on_change")' "$d")" = "false" ]
    # the live config carries the key at the descriptor default
    [ "$(jq -c --arg k "$key" '.[$k]' "$REPO_ROOT/project/configs/test-config.json")" = "$(jq -c --arg k "$key" '.keys[] | select(.key == $k) | .default' "$d")" ]
  done
  # tools is still the only read-only key
  [ "$(jq -r '[.keys[] | select(.editable | not) | .key] | join(",")' "$d")" = "tools" ]
}

@test "test-config: the live config and the init template carry the two long-running threshold keys at the descriptor defaults (E77_S06_T02)" {
  local c="$REPO_ROOT/project/configs/test-config.json" t="$REPO_ROOT/skills/j-init/assets/test-config_template.json"
  local f
  for f in "$c" "$t"; do
    run jq -c '[.mirror_gate_threshold_seconds, .manual_only_threshold_seconds]' "$f"
    [ "$output" = '[50,600]' ] || { echo "$f has the wrong threshold values: $output" >&2; return 1; }
  done
}

@test "test-config: the live config and the init template carry the three test_run_* keys at the descriptor defaults" {
  local c="$REPO_ROOT/project/configs/test-config.json" t="$REPO_ROOT/skills/j-init/assets/test-config_template.json"
  local f
  for f in "$c" "$t"; do
    run jq -c '[.test_run_task, .test_run_story, .test_run_epic]' "$f"
    [ "$output" = '["none","scoped","none"]' ] || { echo "$f has the wrong test_run_* values: $output" >&2; return 1; }
  done
}

@test "test-config: an empty commit_prompt_default is legal (always prompt) and skip, scoped, full are the only other legal values" {
  local d="$SHIPPED/test-config.json"
  run jq -r '.keys[] | select(.key == "commit_prompt_default") | .allowed | map(select(. == "")) | length' "$d"
  [ "$output" -eq 1 ]
  run jq -r '.keys[] | select(.key == "commit_prompt_default") | .allowed | map(select(. != "")) | sort | join(",")' "$d"
  [ "$output" = "full,scoped,skip" ]
}

@test "test-config: the commit_scope_map_file pattern accepts relative .json paths and rejects absolute paths, .. segments and non-.json paths" {
  local pattern
  pattern="$(jq -r '.keys[] | select(.key == "commit_scope_map_file") | .pattern' "$SHIPPED/test-config.json")"
  run node -e '
    const re = new RegExp(process.argv[1]);
    const good = ["templates/test-scope-map.json", "a.json", "a/b/c.json", "a..b/c.json", "project/configs/scope-map.json"];
    const bad = ["/abs.json", "/", "../x.json", "a/../x.json", "a/..", "a/../b", "C:/x.json", "a\\b.json", "x.txt", "x.json.txt", ".json", "", "a.json\n", "a\nb.json"];
    const wrongGood = good.filter((v) => !re.test(v));
    const wrongBad = bad.filter((v) => re.test(v));
    if (wrongGood.length || wrongBad.length) {
      console.error("accepted-but-should-reject: " + JSON.stringify(wrongBad) + " rejected-but-should-accept: " + JSON.stringify(wrongGood));
      process.exit(1);
    }
  ' "$pattern"
  [ "$status" -eq 0 ]
}

# The second half of this case — asserting that every EDITABLE descriptor default equals the value
# the live configs hold — was REMOVED on 2026-11-02 and is not to be reinstated.
# It was false by construction. An editable key exists precisely so a project can change it, and
# `jenga config set` bumps the file's counter when it does. So the assertion failed BECAUSE the
# feature worked: this repository raised max_concurrent_developers/testers from the shipped default
# 4 to 8 via the config command (threshold_version 6 -> 8), and the case went red for it.
# Worse, it made the verdict depend on working-tree state — the same branch was observed red by one
# agent and green by another, because the config change was uncommitted. A test whose result moves
# with the tree is a false signal in any gate.
# The read-only-counter assertion below is the half that was always sound and is kept.
# See project/rapports/problems/E72_S08-removed-error-generating-guards.md.
@test "the version counters are read-only" {
  run jq -r '.keys[] | select(.key == "threshold_version" or .key == "config_version" or .key == "checklist_version") | .editable' \
    "$SHIPPED/scope-thresholds.json" "$SHIPPED/playbook-config.json" "$SHIPPED/checklists.json"
  [ "$output" = "$(printf 'false\nfalse\nfalse')" ]
}

@test "every shipped pointer names something that exists (a repo path or a j.<skill>)" {
  local ptr tok found resolved
  while IFS= read -r ptr; do
    found=0
    for tok in $(printf '%s\n' "$ptr" | grep -oE '[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)+|j\.[a-z-]+' || true); do
      case "$tok" in
        j.*) resolved="$REPO_ROOT/skills/j-${tok#j.}/SKILL.md" ;;
        *) resolved="$REPO_ROOT/$tok" ;;
      esac
      [ -e "$resolved" ] || { echo "pointer token '$tok' (in: $ptr) does not resolve to $resolved" >&2; return 1; }
      found=$((found + 1))
    done
    [ "$found" -ge 1 ] || { echo "pointer has no resolvable path or skill: $ptr" >&2; return 1; }
  done <<EOF
$(jq -r '.keys[] | select(.editable == false) | .pointer' "$SHIPPED"/*.json)
EOF
}

# ================================================================================================================
# Validator: malformed descriptors (one case per rule class)
# ================================================================================================================

@test "the demo fixture descriptor is valid against its config" {
  demo_setup
  run bash "$VALIDATE" "$DESC/demo.json"
  [ "$status" -eq 0 ]
  assert_output_contains "PASS $DESC/demo.json"
}

@test "rejects a malformed (unparsable) descriptor file" {
  cp "$FIX/malformed.json" "$DESC/demo.json"
  run bash "$VALIDATE" "$DESC/demo.json"
  [ "$status" -eq 1 ]
  assert_output_contains "FAIL $DESC/demo.json"
  assert_output_contains "malformed JSON"
}

@test "rejects a missing descriptor file" {
  run bash "$VALIDATE" "$DESC/does-not-exist.json"
  [ "$status" -eq 1 ]
  assert_output_contains "cannot read descriptor"
}

@test "rejects a missing required top-level field" {
  rejects 'del(.description)' 'missing required field "description"'
  rejects 'del(.keys)' 'missing required field "keys"'
  rejects 'del(.file)' 'missing required field "file"'
}

@test "rejects a wrong descriptor_version" {
  rejects '.descriptor_version = 2' 'field "descriptor_version" must be 1'
}

@test "rejects an unknown top-level field and an unknown key field" {
  rejects '.bogus = 1' 'unknown top-level field "bogus"'
  rejects '.keys[1].bogus = 1' 'unknown field "bogus"'
}

@test "rejects a descriptor whose file field disagrees with its file name" {
  rejects '.file = "other.json"' 'is named demo.json'
}

@test "rejects a missing required key field" {
  rejects 'del(.keys[1].label)' 'missing required field "label"'
  rejects 'del(.keys[1].editable)' 'missing required field "editable"'
}

@test "rejects an unknown type" {
  rejects '.keys[1].type = "float"' 'field "type" must be one of integer, string, boolean, array, object'
}

@test "rejects editable: true on an array key and on an object key" {
  rejects '.keys[4].editable = true' 'editable: true is only legal for scalar types'
  rejects '.keys[5].editable = true' 'editable: true is only legal for scalar types'
}

@test "rejects an editable key with no default" {
  rejects 'del(.keys[1].default)' 'missing required field "default"'
}

@test "rejects a default that violates its own type, bounds or allowed set" {
  rejects '.keys[1].default = 99' 'default 99 is outside the declared min/max'
  rejects '.keys[1].default = "3"' "must be of the key's type (integer)"
  rejects '.keys[2].default = "medium"' 'is not in the allowed set'
}

@test "rejects min greater than max" {
  rejects '.keys[1].min = 20' 'min (20) is greater than max (10)'
}

@test "rejects a field that does not apply to the key's type or editability" {
  rejects '.keys[2].min = 1' 'field "min" does not apply to type string'
  rejects '.keys[1].pointer = "scripts/resolve-root.sh"' 'field "pointer" is only legal on read-only keys'
  rejects '.keys[4].default = 1' 'field "default" is only legal on editable keys'
}

@test "rejects a read-only key with no pointer or an empty pointer" {
  rejects 'del(.keys[4].pointer)' 'missing required field "pointer"'
  rejects '.keys[4].pointer = "  "' 'field "pointer" must not be empty'
}

@test "rejects a bump_on_change naming a missing key, a non-integer key, the key itself, or an editable key" {
  rejects '.keys[1].bump_on_change = "nope"' 'which is not a key in this descriptor'
  rejects '.keys[1].bump_on_change = "tags"' 'must have type integer'
  rejects '.keys[1].bump_on_change = "size"' 'names the key itself'
  rejects '.keys[2].bump_on_change = "size"' 'must be a read-only version counter'
}

@test "rejects a duplicate key entry" {
  rejects '.keys += [.keys[1]]' 'duplicate key entry'
}

@test "rejects a label, description or pointer containing a newline" {
  rejects '.keys[1].label = "two\nlines"' 'field "label" must be a single line'
  rejects '.keys[1].description = "two\nlines"' 'field "description" must be a single line'
  rejects '.keys[4].pointer = "two\nlines"' 'field "pointer" must be a single line'
  rejects '.description = "two\nlines"' 'field "description" must be a single line'
}

@test "rejects an uncompilable pattern" {
  rejects '.keys[2].pattern = "("' 'is not a valid regular expression'
}

@test "reports one message per problem, not just the first" {
  mutate '.keys[1].default = 99 | del(.keys[0].pointer) | del(.keys[4].pointer)'
  run --separate-stderr bash "$VALIDATE" "$DESC/demo.json"
  [ "$status" -eq 1 ]
  [ "$(printf '%s\n' "$stderr" | grep -c "demo.json: key ")" -eq 3 ]
}

# ================================================================================================================
# Validator: key mismatch against the real config
# ================================================================================================================

@test "rejects a descriptor naming a key that is absent from the config file" {
  demo_setup "$FIX/demo-config-missing-flag.json"
  run bash "$VALIDATE" "$DESC/demo.json"
  [ "$status" -eq 1 ]
  assert_output_contains 'key "flag": named by the descriptor but absent from demo.json'
}

@test "reports a config key that no descriptor entry covers" {
  demo_setup "$FIX/demo-config-extra-key.json"
  run bash "$VALIDATE" "$DESC/demo.json"
  [ "$status" -eq 1 ]
  assert_output_contains 'config key "surprise" in demo.json has no descriptor entry'
}

@test "rejects a key whose current value does not match its declared type" {
  demo_setup "$FIX/demo-config-wrong-type.json"
  run bash "$VALIDATE" "$DESC/demo.json"
  [ "$status" -eq 1 ]
  assert_output_contains 'key "size": declared type integer but the value in demo.json is string'
}

@test "an unreadable config file is a problem and a missing one is a skipped cross-check" {
  demo_setup
  printf '{bad' > "$PROJ/project/configs/demo.json"
  run bash "$VALIDATE" "$DESC/demo.json"
  [ "$status" -eq 1 ]
  assert_output_contains 'is unreadable'
  rm "$PROJ/project/configs/demo.json"
  run bash "$VALIDATE" "$DESC/demo.json"
  [ "$status" -eq 0 ]
  assert_output_contains 'cross-check skipped'
}

@test "a shipped config key added without a descriptor entry is caught (scratch copy)" {
  jq '. + {"brand_new_key": 1}' "$REPO_ROOT/project/configs/scope-thresholds.json" > "$PROJ/project/configs/scope-thresholds.json"
  run bash "$VALIDATE" --all
  [ "$status" -eq 1 ]
  assert_output_contains 'config key "brand_new_key" in scope-thresholds.json has no descriptor entry'
}

# ================================================================================================================
# Loader
# ================================================================================================================

@test "--all with no descriptors present fails loudly instead of passing" {
  JENGA_CONFIG_DESCRIPTORS_DIR="$DESC" run bash "$VALIDATE" --all
  [ "$status" -eq 1 ]
  assert_output_contains "no descriptors found"
  assert_output_contains "nothing was validated"
}

@test "--all reports an unreadable descriptor directory" {
  JENGA_CONFIG_DESCRIPTORS_DIR="$BATS_TEST_TMPDIR/nope" run bash "$VALIDATE" --all
  [ "$status" -eq 1 ]
  assert_output_contains "cannot read descriptor directory"
}

@test "the loader honours JENGA_CONFIG_DESCRIPTORS_DIR and ignores files starting with an underscore" {
  demo_setup
  cp "$FIX/_ignored.json" "$DESC/_ignored.json"
  JENGA_CONFIG_DESCRIPTORS_DIR="$DESC" run bash "$VALIDATE" --all
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | grep -c '^PASS ')" -eq 1 ]
  assert_output_contains "PASS $DESC/demo.json"
  assert_output_not_contains "_ignored"
}

@test "a directory holding only underscore files counts as no descriptors" {
  cp "$FIX/_ignored.json" "$DESC/_ignored.json"
  JENGA_CONFIG_DESCRIPTORS_DIR="$DESC" run bash "$VALIDATE" --all
  [ "$status" -eq 1 ]
  assert_output_contains "no descriptors found"
}

@test "usage errors exit 2" {
  run bash "$VALIDATE"
  [ "$status" -eq 2 ]
  run bash "$VALIDATE" --bogus
  [ "$status" -eq 2 ]
  run bash "$VALIDATE" --all "$DESC/demo.json"
  [ "$status" -eq 2 ]
}

@test "descriptors are found relative to the package root, from a simulated node_modules install" {
  local pkg="$BATS_TEST_TMPDIR/consumer/node_modules/@jenga-ai/agent"
  mkdir -p "$pkg/scripts" "$pkg/templates"
  cp -R "$REPO_ROOT/lib" "$pkg/lib"
  cp "$REPO_ROOT/package.json" "$pkg/package.json"
  cp "$REPO_ROOT/scripts/resolve-root.sh" "$VALIDATE" "$RENDER" "$pkg/scripts/"
  cp "$REPO_ROOT/templates/config-descriptor-schema.json" "$pkg/templates/"
  cp -R "$SHIPPED" "$pkg/templates/config-descriptors"
  cd "$PROJ"
  run bash "$pkg/scripts/validate-config-descriptors.sh" --all
  [ "$status" -eq 0 ]
  assert_output_contains "node_modules/@jenga-ai/agent/templates/config-descriptors/scope-thresholds.json"
  run --separate-stderr bash "$pkg/scripts/render-config-list.sh"
  [ "$status" -eq 0 ]
  assert_ranked_list 9
}

@test "lib/config has no project/ path literal outside comments, no post-Node-14 API and no non-built-in import" {
  run bash -c "grep -hvE '^[[:space:]]*(\\*|/\\*|//)' '$REPO_ROOT'/lib/config/*.js | grep 'project/'"
  [ "$status" -eq 1 ]
  run grep -nE 'Object\.hasOwn|\.at\(|replaceAll|structuredClone|\?\?=|\|\|=' "$REPO_ROOT"/lib/config/*.js
  [ "$status" -eq 1 ]
  run bash -c "grep -hoE 'from \"[^\"]+\"' '$REPO_ROOT'/lib/config/*.js | sort -u"
  [ "$status" -eq 0 ]
  local spec
  while IFS= read -r spec; do
    case "$spec" in
      'from "fs"' | 'from "path"' | 'from "url"' | 'from "child_process"' | 'from "readline"' | 'from "./'*) ;;
      *) echo "unexpected import: $spec" >&2; return 1 ;;
    esac
  done <<EOF
$output
EOF
}

@test "both wrappers are shellcheck clean" {
  command -v shellcheck >/dev/null 2>&1 || skip "shellcheck not installed"
  run shellcheck -S warning "$VALIDATE" "$RENDER"
  [ "$status" -eq 0 ]
}

# ================================================================================================================
# Renderer
# ================================================================================================================

@test "the file list is a ranked_list: one line per config file, 1-indexed, no trailing menu line" {
  run --separate-stderr bash "$RENDER"
  [ "$status" -eq 0 ]
  [ -z "$stderr" ]
  assert_ranked_list 9
  assert_starts_with "$output" "1. audit-config — "
  assert_starts_with "$(printf '%s\n' "$output" | sed -n 2p)" "2. checklists — "
  assert_starts_with "$(printf '%s\n' "$output" | sed -n 3p)" "3. conventions — "
  assert_output_contains "5. jobs — "
  assert_output_contains "7. scope-thresholds — "
  assert_output_contains "(9 editable keys)"
  assert_output_contains "(4 editable keys)"
  assert_output_contains "(1 editable key)"
  assert_output_contains "(0 editable keys)"
}

@test "each file's key list is a ranked_list with one line per descriptor key, in descriptor order" {
  local f n
  for f in audit-config workflow scope-thresholds test-config playbook-config checklists jobs; do
    n="$(jq '.keys | length' "$SHIPPED/$f.json")"
    run --separate-stderr bash "$RENDER" "$f"
    [ "$status" -eq 0 ]
    assert_ranked_list "$n"
    local i=0 key
    for key in $(jq -r '.keys[].key' "$SHIPPED/$f.json"); do
      i=$((i + 1))
      assert_output_contains "$i. $key — "
    done
  done
}

@test "no emitted line contains a newline inside its text, even for a multi-line string value" {
  demo_setup
  jq '.mode = "line1\nline2"' "$FIX/demo-config.json" > "$PROJ/project/configs/demo.json"
  export JENGA_CONFIG_DESCRIPTORS_DIR="$DESC"
  run --separate-stderr bash "$RENDER" demo
  [ "$status" -eq 0 ]
  assert_ranked_list 6
  assert_output_contains '"line1\nline2"'
}

@test "nested keys render read-only with their pointer and a summarised value; editable keys show the current value" {
  local f key ptr editable
  for f in audit-config workflow scope-thresholds test-config playbook-config checklists jobs; do
    run --separate-stderr bash "$RENDER" "$f"
    [ "$status" -eq 0 ]
    for key in $(jq -r '.keys[].key' "$SHIPPED/$f.json"); do
      editable="$(jq -r --arg k "$key" '.keys[] | select(.key == $k) | .editable' "$SHIPPED/$f.json")"
      if [ "$editable" = "false" ]; then
        ptr="$(jq -r --arg k "$key" '.keys[] | select(.key == $k) | .pointer' "$SHIPPED/$f.json")"
        assert_output_contains "$key — "
        assert_output_contains "[read-only; see $ptr]"
      fi
    done
  done
  run --separate-stderr bash "$RENDER" workflow
  assert_output_contains "Statuses: 14 items [read-only; see "
  assert_output_contains "Paths: 21 keys [read-only; see scripts/resolve-root.sh]"
  run --separate-stderr bash "$RENDER" scope-thresholds
  assert_output_contains "inline_max_files — Inline max files: 3 (integer, 1 to 50)"
  assert_output_contains "Threshold version: $(jq .threshold_version "$REPO_ROOT/project/configs/scope-thresholds.json") [read-only"
}

@test "the renderer reads values from the resolved project root, not from this repo" {
  jq '.inline_max_files = 7' "$REPO_ROOT/project/configs/scope-thresholds.json" > "$PROJ/project/configs/scope-thresholds.json"
  run --separate-stderr bash "$RENDER" scope-thresholds
  assert_output_contains "Inline max files: 7 (integer"
}

@test "the configs directory resolves through resolve-root.sh: .project trees and the upward search both work" {
  # A registry that does not list paths.configs in a relocated tree falls back to the .project default.
  mv "$PROJ/project" "$PROJ/.project"
  printf '{}' > "$PROJ/.project/configs/workflow.json"
  run --separate-stderr bash "$RENDER" playbook-config
  [ "$status" -eq 0 ]
  assert_output_contains "Config version: 1 [read-only"
  unset JENGA_PROJECT_ROOT
  mkdir -p "$PROJ/deep/er"
  cd "$PROJ/deep/er"
  run --separate-stderr bash "$RENDER" playbook-config
  [ "$status" -eq 0 ]
  assert_output_contains "Max composition depth: 3 (integer, 1 to 10)"
}

@test "an unresolvable project root is reported with the resolver's message and exit 6" {
  JENGA_PROJECT_ROOT="$BATS_TEST_TMPDIR/no-such-root" run --separate-stderr bash "$RENDER"
  [ "$status" -eq 6 ]
  [ -z "$output" ]
  assert_contains "$stderr" "has no registry"
}

@test "a missing config file is listed [not present] and a malformed one [unreadable], without aborting the listing" {
  rm "$PROJ/project/configs/test-config.json"
  printf '{bad' > "$PROJ/project/configs/playbook-config.json"
  run --separate-stderr bash "$RENDER"
  [ "$status" -eq 0 ]
  assert_ranked_list 9
  # test-config (removed here) and conventions (no instance in this repo) are both not present
  [ "$(printf '%s\n' "$output" | grep -c '\[not present\]$')" -eq 2 ]
  [ "$(printf '%s\n' "$output" | grep -c '\[unreadable\]$')" -eq 1 ]
  assert_contains "$(printf '%s\n' "$output" | grep '^8\. ')" "[not present]"
  assert_contains "$(printf '%s\n' "$output" | grep '^6\. ')" "[unreadable]"
}

@test "conventions.json is listed read-only with both keys non-editable, no bump rule, and [not present] when the project has no instance" {
  [ ! -e "$PROJ/project/configs/conventions.json" ]
  run --separate-stderr bash "$RENDER"
  [ "$status" -eq 0 ]
  assert_contains "$(printf '%s\n' "$output" | grep '^3\. ')" "conventions — "
  assert_contains "$(printf '%s\n' "$output" | grep '^3\. ')" "(0 editable keys) [not present]"
  [ "$(jq '[.keys[].key] | sort | join(",")' "$SHIPPED/conventions.json")" = '"categories,conventions_version"' ]
  [ "$(jq '[.keys[] | select(.editable == true)] | length' "$SHIPPED/conventions.json")" -eq 0 ]
  [ "$(jq '[.keys[] | select(has("bump_on_change"))] | length' "$SHIPPED/conventions.json")" -eq 0 ]
  [ "$(jq -r '[.keys[].pointer] | unique | join(",")' "$SHIPPED/conventions.json")" = "scripts/validate-conventions.sh" ]
  [ -f "$REPO_ROOT/scripts/validate-conventions.sh" ]
}

@test "listing the keys of a missing or malformed config file is refused with exit 6" {
  rm "$PROJ/project/configs/test-config.json"
  run --separate-stderr bash "$RENDER" test-config
  [ "$status" -eq 6 ]
  [ -z "$output" ]
  assert_contains "$stderr" "is not present"
  printf '[]' > "$PROJ/project/configs/playbook-config.json"
  run --separate-stderr bash "$RENDER" playbook-config
  [ "$status" -eq 6 ]
  assert_contains "$stderr" "is unreadable"
}

@test "an unknown file id exits 3 and names the known ids; surplus arguments or flags exit 2" {
  run --separate-stderr bash "$RENDER" nope
  [ "$status" -eq 3 ]
  assert_contains "$stderr" 'unknown config file "nope"; known: audit-config, checklists, conventions, dashboard-config, jobs, playbook-config, scope-thresholds, test-config, workflow'
  run --separate-stderr bash "$RENDER" a b
  [ "$status" -eq 2 ]
  run --separate-stderr bash "$RENDER" --bogus
  [ "$status" -eq 2 ]
}

@test "the renderer refuses to list from invalid descriptors (exit 1)" {
  demo_setup
  jq 'del(.description)' "$FIX/demo.json" > "$DESC/demo.json"
  JENGA_CONFIG_DESCRIPTORS_DIR="$DESC" run --separate-stderr bash "$RENDER"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  assert_contains "$stderr" "invalid descriptors"
}

@test "the demo descriptor renders every field kind" {
  demo_setup
  export JENGA_CONFIG_DESCRIPTORS_DIR="$DESC"
  run --separate-stderr bash "$RENDER"
  [ "$status" -eq 0 ]
  assert_ranked_list 1
  run --separate-stderr bash "$RENDER" demo
  [ "$status" -eq 0 ]
  assert_ranked_list 6
  assert_output_contains '3. mode — Mode: "fast" (string, one of "fast", "slow")'
  assert_output_contains "4. flag — Flag: true (boolean)"
  assert_output_contains "5. tags — Tags: 2 items [read-only; see scripts/resolve-root.sh]"
  assert_output_contains "6. nested — Nested: 1 key [read-only; see j.tools]"
}

@test "this repo's own project/configs/ is never touched by a full validate and render flow" {
  local before after
  before="$(cd "$REPO_ROOT/project/configs" && find . -type f | sort | xargs shasum)"
  bash "$VALIDATE" --all > /dev/null
  bash "$RENDER" > /dev/null
  bash "$RENDER" scope-thresholds > /dev/null
  after="$(cd "$REPO_ROOT/project/configs" && find . -type f | sort | xargs shasum)"
  [ "$before" = "$after" ]
}
