#!/usr/bin/env bash
# validate-jobs.sh - validate recurring-jobs registry files (E107_S01_T02)
#
# The jobs registry (project/configs/jobs.json, shipped default templates/jobs.json) lists what the system
# trigger may run unattended. This script is the single place its shape is checked: jobs-entry.sh validates a
# candidate with it before every write, and the tick runner trusts a file that passes. Modelled on
# scripts/validate-checklists.sh.
#
# Usage: ./scripts/validate-jobs.sh <path-to-jobs.json> [more-files...]
#
# Each file is validated on its own. For every file the script prints one verdict line on stdout:
#   PASS <file>
#   FAIL <file>
# and, for a failing file, one line per problem on stderr, in the form "<file>: <message>". Every problem in a
# file is reported, not just the first. The script is read-only: it writes no file, makes no network call and
# never runs a model or any job.
#
# Exit codes:
#   0  every file given is valid
#   1  at least one file is invalid, malformed, or could not be read
#   2  usage error (no arguments, or an empty or option-looking argument)
#   3  jq is not installed, or a helper script this validator delegates to is missing
#
# Schema: {"config_version": <integer>, "tick_minutes": <integer 1..60>, "entries": [ ... ]}, each entry
# {"id", "kind", "ref", "every_n"}.
#
# Finding classes. Each has its own message; entry-level messages name the entry as  entry "<id>"  (or
# entries[<index>] when it has no usable id).
#
#   malformed JSON            the file does not parse, or its top level is not an object
#   bad config_version        absent or not an integer
#   bad tick_minutes          absent, not an integer, or outside 1..60
#   bad entries               absent or not an array
#   bad entry                 an entries[] element is not an object
#   malformed id              id absent, not a string, or not matching ^[a-z0-9][a-z0-9-]*$
#   duplicate entry id        two entries share an id
#   unsupported kind          kind is "skill" or "playbook". These would run the model unattended, so the v1
#                             cut (E107 Purpose, Q2) allows only "script" and "workflow". This message is
#                             deliberately different from the one below.
#   unknown kind              kind is absent, or anything other than script, workflow, skill, playbook
#   bad ref                   ref absent, not a string, or empty
#   bad every_n               absent, not an integer, or below 1
#   script ref rejected       kind "script": the ref is not an existing executable file under an allow-listed
#                             root. The rule is NOT implemented here: it is delegated to
#                             scripts/workflow/resolve-compute-command.sh, whose own reason is quoted.
#   workflow ref unresolved   kind "workflow": scripts/workflow/load-workflows.sh lookup <ref> finds no valid
#                             definition with that id
#   workflow step not compute kind "workflow": a step of the resolved definition is not type "compute". Only
#                             compute steps run with no model and no user; one finding per offending step. A
#                             definition with no steps is reported too.
#
# Anchoring: the delegated helpers resolve paths from the project anchor (scripts/resolve-root.sh root, which
# honours JENGA_PROJECT_ROOT), not from the directory of the file being validated. Compatible with macOS bash
# 3.2.

_VJ_DIR="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
_VJ_RESOLVE="$_VJ_DIR/workflow/resolve-compute-command.sh"
_VJ_LOAD="$_VJ_DIR/workflow/load-workflows.sh"

_vj_usage() {
  printf 'Usage: validate-jobs.sh <path-to-jobs.json> [more-files...]\n' >&2
}

if [ "$#" -eq 0 ]; then
  _vj_usage
  exit 2
fi
for _a in "$@"; do
  case "$_a" in
    ''|-*) _vj_usage; exit 2 ;;
  esac
done

if ! command -v jq >/dev/null 2>&1; then
  printf 'validate-jobs.sh: jq is required but was not found on PATH\n' >&2
  exit 3
fi
for _h in "$_VJ_RESOLVE" "$_VJ_LOAD"; do
  if [ ! -f "$_h" ]; then
    printf 'validate-jobs.sh: helper script not found: %s\n' "$_h" >&2
    exit 3
  fi
done

# The structural checks. Prints "F<TAB>message" per finding and "S<TAB>index" / "W<TAB>index" for each entry
# whose filesystem-dependent checks bash still has to run. User-supplied values are shown through tojson so a
# stray tab or newline can never break the line format.
_VJ_JQ='
def isint: type == "number" and (tojson | test("^-?[0-9]+$"));
def okid: type == "string" and test("^[a-z0-9][a-z0-9-]*$");
def lbl($i): if (.id | okid) then "entry \(.id | tojson)" else "entries[\($i)]" end;
def f($m): "F\t" + $m;
if type != "object" then f("malformed JSON: top level is not an object")
else
  (if (.config_version | isint) then empty else f("bad config_version: must be present and an integer") end),
  (if (.tick_minutes | isint) and .tick_minutes >= 1 and .tick_minutes <= 60 then empty
   else f("bad tick_minutes: must be present and an integer between 1 and 60") end),
  (if (.entries | type) != "array" then f("bad entries: must be present and an array")
   else
     (.entries | to_entries[] | .key as $i | .value as $e |
       if ($e | type) != "object" then f("bad entry: entries[\($i)] is not an object")
       else
         ($e | lbl($i)) as $l |
         (if ($e.id | okid) then empty
          else f("malformed id: \($l) id \($e.id | tojson) must be a string matching ^[a-z0-9][a-z0-9-]*$") end),
         (if $e.kind == "skill" or $e.kind == "playbook" then
            f("unsupported kind: \($l) kind \($e.kind | tojson) would run the model unattended; the v1 cut (E107 Purpose, Q2) allows only \"script\" and \"workflow\"")
          elif $e.kind == "script" or $e.kind == "workflow" then empty
          else f("unknown kind: \($l) kind \($e.kind | tojson) must be \"script\" or \"workflow\"") end),
         (if ($e.ref | type) == "string" and ($e.ref | length) > 0 then empty
          else f("bad ref: \($l) ref must be a non-empty string") end),
         (if ($e.every_n | isint) and $e.every_n >= 1 then empty
          else f("bad every_n: \($l) every_n must be present and an integer of at least 1") end),
         (if ($e.ref | type) == "string" and ($e.ref | length) > 0 then
            (if $e.kind == "script" then "S\t\($i)" elif $e.kind == "workflow" then "W\t\($i)" else empty end)
          else empty end)
       end),
     ([.entries[] | select(type == "object") | .id | select(okid)]
       | group_by(.) | .[] | select(length > 1) | f("duplicate entry id: \(.[0] | tojson) appears \(length) times"))
   end)
end
'

# Prints the exact string value of .entries[$1].ref of file $2 (no trailing-newline loss).
_vj_ref() {
  local out
  out=$(jq -j --argjson i "$1" '.entries[$i].ref, "x"' "$2") || return 1
  printf '%s' "${out%x}"
}

# Prints the label used in findings for entries[$1] of file $2.
_vj_label() {
  jq -r --argjson i "$1" '.entries[$i] | if (.id | type) == "string" and (.id | test("^[a-z0-9][a-z0-9-]*$")) then "entry \(.id | tojson)" else "entries[\($i)]" end' "$2"
}

_vj_one() {
  local file="$1" lines line kind idx ref label res def rc stepmsgs nsteps qref rc_all=0

  if [ ! -f "$file" ] || [ ! -r "$file" ]; then
    printf '%s: cannot read file\n' "$file" >&2
    return 1
  fi
  if ! jq -e . "$file" >/dev/null 2>&1; then
    printf '%s: malformed JSON: the file does not parse\n' "$file" >&2
    return 1
  fi

  if ! lines=$(jq -r "$_VJ_JQ" "$file" 2>&1); then
    printf '%s: malformed JSON: could not be checked (%s)\n' "$file" "$(printf '%s' "$lines" | head -n 1)" >&2
    return 1
  fi

  while IFS= read -r line; do
    [ -n "$line" ] || continue
    kind="${line%%$'\t'*}"
    case "$kind" in
      F)
        printf '%s: %s\n' "$file" "${line#*$'\t'}" >&2
        rc_all=1
        ;;
      S)
        idx="${line#*$'\t'}"
        ref=$(_vj_ref "$idx" "$file")
        label=$(_vj_label "$idx" "$file")
        qref=$(printf '%s' "$ref" | jq -Rs .)
        if ! res=$(bash "$_VJ_RESOLVE" "$ref" 2>&1 >/dev/null); then
          printf '%s: script ref rejected: %s ref %s: %s\n' "$file" "$label" "$qref" "$(printf '%s' "$res" | head -n 1 | sed 's/^Error: //')" >&2
          rc_all=1
        fi
        ;;
      W)
        idx="${line#*$'\t'}"
        ref=$(_vj_ref "$idx" "$file")
        label=$(_vj_label "$idx" "$file")
        qref=$(printf '%s' "$ref" | jq -Rs .)
        def=$(bash "$_VJ_LOAD" lookup "$ref" 2>/dev/null)
        rc=$?
        if [ "$rc" -ne 0 ] || [ -z "$def" ]; then
          printf '%s: workflow ref unresolved: %s ref %s does not resolve through load-workflows.sh lookup (exit %s)\n' "$file" "$label" "$qref" "$rc" >&2
          rc_all=1
        else
          nsteps=$(printf '%s' "$def" | jq -r '(.steps // []) | if type == "array" then length else 0 end' 2>/dev/null)
          if [ "${nsteps:-0}" -eq 0 ]; then
            printf '%s: workflow step not compute: %s workflow %s has no steps\n' "$file" "$label" "$qref" >&2
            rc_all=1
          else
            stepmsgs=$(printf '%s' "$def" | jq -r '.steps | to_entries[] | select((.value | type) != "object" or .value.type != "compute") | "step \(if (.value | type) == "object" then (.value.id | tojson) else "[\(.key)]" end) has type \(if (.value | type) == "object" then (.value.type | tojson) else "null" end)"' 2>/dev/null)
            if [ -n "$stepmsgs" ]; then
              while IFS= read -r line; do
                printf '%s: workflow step not compute: %s workflow %s %s; only compute steps run with no model and no user\n' "$file" "$label" "$qref" "$line" >&2
              done <<EOF
$stepmsgs
EOF
              rc_all=1
            fi
          fi
        fi
        ;;
    esac
  done <<EOF
$lines
EOF

  return "$rc_all"
}

STATUS=0
for _f in "$@"; do
  if _vj_one "$_f"; then
    printf 'PASS %s\n' "$_f"
  else
    printf 'FAIL %s\n' "$_f"
    STATUS=1
  fi
done
exit "$STATUS"
