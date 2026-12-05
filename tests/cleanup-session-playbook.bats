#!/usr/bin/env bats
# bats file_tags=tier:unit
#
# Coverage for the cleanup-session playbook (E107_S04_T02): the INTERACTIVE counterpart of the
# hourly cleanup job. The job runs the cleanup-session WORKFLOW (templates/workflows/cleanup-session.json);
# this playbook is what a person runs by hand.
#
# Runs against the REAL committed playbook and the real j-reap skill file, because the claim under
# test is "does THIS shipped playbook load and read right", which a fixture copy cannot answer.
# Nothing here executes a skill step or touches the process table.

load helpers/assertions

REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
LOADER="$REPO_ROOT/skills/jenga/scripts/load-playbooks.sh"
PLAYBOOK="$REPO_ROOT/skills/jenga/playbooks/cleanup-session.json"
REAP_SKILL="$REPO_ROOT/skills/j-reap/SKILL.md"
WORKFLOW="$REPO_ROOT/templates/workflows/cleanup-session.json"

@test "cleanup-session playbook file exists and its id equals its filename" {
  [ -f "$PLAYBOOK" ]
  run python3 - "$PLAYBOOK" <<'PY'
import json, os, sys
pb = json.load(open(sys.argv[1], encoding="utf-8"))
assert pb["id"] == os.path.basename(sys.argv[1])[: -len(".json")], pb["id"]
print("id matches basename")
PY
  [ "$status" -eq 0 ]
  assert_output_contains "id matches basename"
}

@test "lookup reports cleanup-session as a valid builtin playbook" {
  run bash "$LOADER" lookup cleanup-session
  [ "$status" -eq 0 ]
  assert_output_contains '"status": "valid"'
  assert_output_contains '"id": "cleanup-session"'
  assert_output_contains '"source": "builtin"'
}

@test "the real catalog lists cleanup-session with no warning naming it" {
  # stderr to its own file: the description itself names templates/workflows/cleanup-session.json,
  # so "no mention of the filename" cannot be asserted against merged output.
  local stderr_file="$BATS_TEST_TMPDIR/catalog.err"
  run bash -c "'$LOADER' 2> '$stderr_file'"
  [ "$status" -eq 0 ]
  assert_output_contains '"id": "cleanup-session"'
  ! grep -q 'cleanup-session' "$stderr_file"
}

@test "steps are exactly j-reap then j-tidy, as bare skill-directory strings" {
  run python3 - "$PLAYBOOK" <<'PY'
import json, sys
pb = json.load(open(sys.argv[1], encoding="utf-8"))
assert pb["steps"] == ["j-reap", "j-tidy"], pb["steps"]
print("steps ok")
PY
  [ "$status" -eq 0 ]
  assert_output_contains "steps ok"
}

@test "carries 3 to 5 keywords and exactly 3 examples, one spanning both steps" {
  run python3 - "$PLAYBOOK" <<'PY'
import json, sys
pb = json.load(open(sys.argv[1], encoding="utf-8"))
assert 3 <= len(pb["keywords"]) <= 5, pb["keywords"]
assert len(pb["examples"]) == 3, pb["examples"]
both = [e for e in pb["examples"]
        if any(w in e for w in ("process", "loop", "reap")) and any(w in e for w in ("worktree", "branch", "tidy"))]
assert both, pb["examples"]
print("shape ok")
PY
  [ "$status" -eq 0 ]
  assert_output_contains "shape ok"
}

@test "description says interactive and that the job runs the workflow, not this playbook" {
  run python3 - "$PLAYBOOK" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))["description"].lower()
assert "interactive" in d, d
assert "by hand" in d, d
assert "job" in d, d
assert "workflow" in d, d
assert "templates/workflows/cleanup-session.json" in d, d
assert "does not run this playbook" in d, d
print("description ok")
PY
  [ "$status" -eq 0 ]
  assert_output_contains "description ok"
}

@test "no playbook keyword collides with the workflow's keywords" {
  [ -f "$WORKFLOW" ] || skip "templates/workflows/cleanup-session.json is absent here"
  run python3 - "$PLAYBOOK" "$WORKFLOW" <<'PY'
import json, sys
pb = {k.lower() for k in json.load(open(sys.argv[1], encoding="utf-8"))["keywords"]}
wf = {k.lower() for k in json.load(open(sys.argv[2], encoding="utf-8"))["keywords"]}
assert wf, "workflow declares no keywords (anti-vacuity)"
assert not (pb & wf), pb & wf
print("no collision")
PY
  [ "$status" -eq 0 ]
  assert_output_contains "no collision"
}

@test "j-reap SKILL.md defines bare j.reap as a numbered choice, report-only first" {
  run python3 - "$REAP_SKILL" <<'PY'
import re, sys
t = open(sys.argv[1], encoding="utf-8").read()
i = t.index("A bare `j.reap` with no task id")
sec = t[i:i + 1600]
assert "playbook step" in sec, sec
assert "does not guess" in sec, sec
for n in ("1. One task's residue", "2. The scratchpad wait loops", "3. Other"):
    assert n in sec, n
assert "report-only first" in sec, sec
print("bare behaviour documented")
PY
  [ "$status" -eq 0 ]
  assert_output_contains "bare behaviour documented"
}

# Anti-vacuity: the section checks above must be able to fail. Run the same predicate against a
# copy of the skill with the bare-j.reap section removed and require it to be rejected.
@test "anti-vacuity: the bare-behaviour check fails on a skill file without the section" {
  stripped="$BATS_TEST_TMPDIR/SKILL.stripped.md"
  python3 - "$REAP_SKILL" "$stripped" <<'PY'
import sys
t = open(sys.argv[1], encoding="utf-8").read()
i = t.index("- **A bare `j.reap` with no task id**")
j = t.index("## Relationship to its siblings")
open(sys.argv[2], "w", encoding="utf-8").write(t[:i] + t[j:])
PY
  run python3 - "$stripped" <<'PY'
import sys
t = open(sys.argv[1], encoding="utf-8").read()
t.index("A bare `j.reap` with no task id")
PY
  [ "$status" -ne 0 ]
}

@test "anti-vacuity: lookup of a non-existent playbook id is not reported valid" {
  run bash "$LOADER" lookup cleanup-session-does-not-exist
  assert_output_not_contains '"status": "valid"'
}
