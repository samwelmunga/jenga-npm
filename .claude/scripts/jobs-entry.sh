#!/usr/bin/env bash
# jobs-entry.sh - list, show, add, edit and remove entries of the recurring-jobs registry (E107_S01_T03).
#
# The registry (project/configs/jobs.json, shipped default templates/jobs.json) lists what the system trigger may run
# unattended. This script is the ONLY writer of its `entries` list: every write builds a candidate, validates it with
# scripts/validate-jobs.sh and only then replaces the registry atomically, all under scripts/with-lock.sh. Nothing is
# asked of an agent beyond running it. Modelled on skills/j-checklist/scripts/checklist-entry.sh and
# scripts/tools-entry.sh; the registry schema and rules are documented in scripts/validate-jobs.sh.
#
# Usage:
#   jobs-entry.sh [--registry PATH] path                          print the registry in force
#   jobs-entry.sh [--registry PATH] list                          one line per entry: id, kind, ref, every_n (tab separated)
#   jobs-entry.sh [--registry PATH] show ID                       print one entry as JSON
#   jobs-entry.sh [--registry PATH] add --id ID --kind K --ref R --every-n N
#   jobs-entry.sh [--registry PATH] edit ID [--kind K] [--ref R] [--every-n N]
#   jobs-entry.sh [--registry PATH] remove ID
#   jobs-entry.sh --help                                          print this contract
#
# Option values are a separate argument (`--ref "..."`, not `--ref=...`). ID may also be given as `--id ID`.
# --registry may appear anywhere. K is script or workflow: kind skill and playbook are rejected by the validator with
# the v1-cut message (they would run a model unattended) and the registry is left untouched. N is an integer >= 1:
# the entry runs once per N ticks. `tick_minutes` is NOT editable here; use `jenga config set jobs.tick_minutes <n>`
# (`--tick-minutes` is refused with that hint).
#
# Registry in force, highest priority first: --registry PATH; JENGA_JOBS_FILE; "<configs>/jobs.json" with <configs>
# from scripts/resolve-root.sh get configs (JENGA_PROJECT_ROOT honoured). When none of these exists, the read-only
# subcommands (path, list, show) fall back to the shipped default (JENGA_JOBS_DEFAULT_FILE; else the package's
# templates/jobs.json), which has no entries. `edit` and `remove` never create a registry (exit 4, or 9 for the
# default project path, whose fallback has no such id). `add` creates it: the new file is the shipped default plus the
# new entry, and "creating <file> from the shipped default" goes to stderr BEFORE anything is written. A project
# instance replaces the shipped default whole, so seeding from the default (never from the entry alone) loses nothing.
#
# Write discipline (add, edit, remove): the argument syntax and every field are checked before the lock is taken, then
# under scripts/with-lock.sh on the registry the script re-reads it, writes a candidate "<registry>.candidate.<pid>" in
# the same directory (mode copied from the registry), validates the CANDIDATE with scripts/validate-jobs.sh and only on
# PASS `mv -f` it over the registry. On a validation FAIL the candidate is removed, the validator's lines go to stderr
# (naming the registry, not the candidate), the registry stays byte-identical and the exit code is 11. A success line
# is printed only after the replace has happened:
#   {"ok":true,"action":"add|edit|remove","id":"...","registry":"...","changed":true|false}
# Entries other than the one acted on keep their content and order; the file is written in jq's two-space form (a
# registry already in that form, as the shipped and the generated ones are, changes only where the entry changed).
# An `edit` that changes nothing writes nothing and reports "changed": false. Removing the last entry leaves
# "entries": [].
#
# Cost: validate-jobs.sh resolves every `workflow` entry against the workflow catalog (tens of seconds each on a slow
# machine), and it validates the whole candidate. The lock is therefore taken with a 600 s stale age and a 300 s wait
# unless WITH_LOCK_STALE_SECONDS / WITH_LOCK_TIMEOUT_SECONDS say otherwise.
#
# Environment (tests): JENGA_PROJECT_ROOT, JENGA_JOBS_FILE, JENGA_JOBS_DEFAULT_FILE, WITH_LOCK_*.
#
# Exit codes:
#   0   success (including an `edit` that changed nothing)
#   1   internal error: the candidate could not be written or moved into place
#   2   usage error: unknown subcommand or option, a missing required option, nothing to edit, --tick-minutes
#   3   jq is not installed, or a helper script (validate-jobs.sh, with-lock.sh, resolve-root.sh) is missing
#   4   the registry is unusable: not found, unreadable, not valid JSON, or not an object with an entries array
#   5   the project configs path could not be resolved (resolve-root.sh failed)
#   6   the lock could not be acquired; nothing was written
#   7   an input violates a field rule (id format, empty kind or ref, every-n not an integer >= 1); each is its own
#       stderr line
#   8   id collision: `add` named an id that already exists
#   9   unknown id: `show`, `edit` or `remove` named an id that is not in the registry
#   11  the candidate failed scripts/validate-jobs.sh; the registry was not changed
#   14  target unusable: the registry's directory does not exist, it is not a regular file, or the shipped default
#       needed as the seed was not found
#
# Compatible with macOS bash 3.2. Needs jq. Run it as `bash scripts/jobs-entry.sh` (the executable bit is optional).

set -u

SELF="jobs-entry.sh"
SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
SELF_PATH="$SCRIPT_DIR/$(basename "${BASH_SOURCE[0]}")"
RESOLVE_ROOT="$SCRIPT_DIR/resolve-root.sh"
VALIDATOR="$SCRIPT_DIR/validate-jobs.sh"
WITH_LOCK="$SCRIPT_DIR/with-lock.sh"

die() {
  local code="$1"
  shift
  printf '%s: %s\n' "$SELF" "$*" >&2
  exit "$code"
}

die_usage() {
  printf '%s: %s\n' "$SELF" "$*" >&2
  printf 'run "%s --help" for the contract\n' "$SELF" >&2
  exit 2
}

# The contract is this file's own header (its first comment block).
print_contract() {
  sed -n '2,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

# The shipped default registry: explicit override, else package-relative, else the dual-path idiom.
default_registry() {
  if [ -n "${JENGA_JOBS_DEFAULT_FILE:-}" ]; then
    printf '%s' "$JENGA_JOBS_DEFAULT_FILE"
  elif [ -f "$SCRIPT_DIR/../templates/jobs.json" ]; then
    printf '%s' "$SCRIPT_DIR/../templates/jobs.json"
  else
    printf '%s' "$([ -f templates/jobs.json ] && echo templates/jobs.json || echo node_modules/@jenga-ai/agent/templates/jobs.json)"
  fi
}

# --- argument parsing --------------------------------------------------------------------------------------------

REGISTRY_ARG=""
OP=""
ID=""
KIND=""; HAVE_KIND=0
REF=""; HAVE_REF=0
EVERY=""; HAVE_EVERY=0

parse_args() {
  local rest=() a
  while [ "$#" -gt 0 ]; do
    a="$1"
    case "$a" in
      --help|-h) print_contract; exit 0 ;;
      --registry)
        [ "$#" -ge 2 ] || die_usage "--registry needs a path"
        [ -n "$2" ] || die_usage "--registry needs a non-empty path"
        REGISTRY_ARG="$2"; shift 2 ;;
      *) rest+=("$a"); shift ;;
    esac
  done
  [ "${#rest[@]}" -gt 0 ] || { print_contract >&2; exit 2; }
  OP="${rest[0]}"
  set -- "${rest[@]:1}"
  case "$OP" in
    path|list)
      [ "$#" -eq 0 ] || die_usage "$OP takes no arguments" ;;
    show|remove|add|edit)
      # an optional positional ID first (not for add), then options
      if [ "$OP" != "add" ] && [ "$#" -gt 0 ]; then
        case "$1" in -*) ;; *) ID="$1"; shift ;; esac
      fi
      while [ "$#" -gt 0 ]; do
        a="$1"
        case "$a" in
          --id|--kind|--ref|--every-n)
            [ "$#" -ge 2 ] || die_usage "$a needs a value"
            case "$OP:$a" in
              show:--kind|show:--ref|show:--every-n|remove:--kind|remove:--ref|remove:--every-n)
                die_usage "$OP does not take $a" ;;
            esac
            case "$a" in
              --id)      ID="$2" ;;
              --kind)    KIND="$2"; HAVE_KIND=1 ;;
              --ref)     REF="$2"; HAVE_REF=1 ;;
              --every-n) EVERY="$2"; HAVE_EVERY=1 ;;
            esac
            shift 2 ;;
          --tick-minutes|--tick_minutes)
            die_usage "tick_minutes is not edited here; use: jenga config set jobs.tick_minutes <n>" ;;
          *) die_usage "unknown argument for $OP: $a" ;;
        esac
      done
      [ -n "$ID" ] || die_usage "$OP needs an id (positional, or --id ID)"
      case "$OP" in
        add)
          [ "$HAVE_KIND" -eq 1 ] && [ "$HAVE_REF" -eq 1 ] && [ "$HAVE_EVERY" -eq 1 ] ||
            die_usage "add needs --id, --kind, --ref and --every-n" ;;
        edit)
          [ $((HAVE_KIND + HAVE_REF + HAVE_EVERY)) -gt 0 ] ||
            die_usage "edit needs at least one of --kind, --ref, --every-n (nothing to edit)" ;;
      esac ;;
    *) die_usage "unknown subcommand: $OP" ;;
  esac
}

# check_fields: rule violations are exit 7, one stderr line each; nothing is written or locked yet.
check_fields() {
  local bad=0
  if [ "$OP" = "add" ] || [ "$OP" = "edit" ] || [ "$OP" = "remove" ] || [ "$OP" = "show" ]; then
    if ! printf '%s' "$ID" | grep -Eq '^[a-z0-9][a-z0-9-]*$'; then
      printf '%s: invalid id: "%s" must match ^[a-z0-9][a-z0-9-]*$\n' "$SELF" "$ID" >&2; bad=1
    fi
  fi
  if [ "$OP" = "add" ] || [ "$OP" = "edit" ]; then
    if [ "$HAVE_KIND" -eq 1 ] && [ -z "$KIND" ]; then
      printf '%s: invalid kind: must be a non-empty string (script or workflow)\n' "$SELF" >&2; bad=1
    fi
    if [ "$HAVE_REF" -eq 1 ]; then
      if [ -z "$REF" ]; then
        printf '%s: invalid ref: must be a non-empty string\n' "$SELF" >&2; bad=1
      elif [ "$(printf '%s' "$REF" | wc -l | tr -d ' ')" != "0" ]; then
        printf '%s: invalid ref: must be a single line\n' "$SELF" >&2; bad=1
      fi
    fi
    if [ "$HAVE_EVERY" -eq 1 ] && ! printf '%s' "$EVERY" | grep -Eq '^[1-9][0-9]{0,8}$'; then
      printf '%s: invalid every-n: "%s" must be an integer >= 1\n' "$SELF" "$EVERY" >&2; bad=1
    fi
  fi
  [ "$bad" -eq 0 ] || exit 7
}

# --- registry resolution -----------------------------------------------------------------------------------------

REG=""            # the registry in force (a write target)
EXPLICIT=0        # 1 when --registry or JENGA_JOBS_FILE named it
DEFAULT_PATH=""

resolve_registry() {
  local configs
  if [ -n "$REGISTRY_ARG" ]; then
    REG="$REGISTRY_ARG"; EXPLICIT=1
  elif [ -n "${JENGA_JOBS_FILE:-}" ]; then
    REG="$JENGA_JOBS_FILE"; EXPLICIT=1
  else
    [ -f "$RESOLVE_ROOT" ] || die 3 "helper script not found: $RESOLVE_ROOT"
    configs="$(bash "$RESOLVE_ROOT" get configs 2>/dev/null)" || die 5 "could not resolve the project configs path (resolve-root.sh get configs failed)"
    [ -n "$configs" ] || die 5 "could not resolve the project configs path (resolve-root.sh get configs printed nothing)"
    REG="$configs/jobs.json"
  fi
  DEFAULT_PATH="$(default_registry)"
}

# registry_ok <file>: a readable object with an entries array.
registry_ok() {
  jq -e 'type == "object" and (.entries | type == "array")' "$1" >/dev/null 2>&1
}

# read_file: the file read-only subcommands use; sets READ and FELL_BACK.
READ=""
FELL_BACK=0
pick_read_file() {
  if [ -e "$REG" ]; then
    [ -f "$REG" ] && [ -r "$REG" ] || die 4 "registry is not a readable regular file: $REG"
    READ="$REG"
  elif [ "$EXPLICIT" -eq 0 ] && [ -f "$DEFAULT_PATH" ]; then
    READ="$DEFAULT_PATH"; FELL_BACK=1
  else
    die 4 "registry not found: $REG"
  fi
  registry_ok "$READ" || die 4 "registry is not valid JSON with an entries array: $READ"
}

# --- read-only subcommands -----------------------------------------------------------------------------------------

do_path() {
  pick_read_file
  printf '%s\n' "$READ"
  if [ "$FELL_BACK" -eq 1 ]; then
    printf '%s: no project registry at %s; the shipped default is in force (add creates the project registry)\n' "$SELF" "$REG" >&2
  fi
}

do_list() {
  pick_read_file
  jq -r '.entries[] | [(.id // ""), (.kind // ""), (.ref // ""), (.every_n // "" | tostring)] | @tsv' "$READ"
}

do_show() {
  pick_read_file
  jq -e --arg id "$ID" '.entries[] | select(.id == $id)' "$READ" 2>/dev/null ||
    die 9 "unknown id: $ID (not in $READ)"
}

# --- writes ------------------------------------------------------------------------------------------------------

CAND=""
cleanup_cand() { [ -z "$CAND" ] || rm -f "$CAND"; }

# apply_locked <registry> <op> <id> <have_kind> <kind> <have_ref> <ref> <have_every> <every>: runs UNDER with-lock.sh.
# It never exits 2 (that is reserved for with-lock.sh's "lock not acquired").
apply_locked() {
  local registry="$1" op="$2" id="$3" hk="$4" kind="$5" hr="$6" ref="$7" he="$8" every="$9"
  local base errf rc dir created=0 before after line

  dir="$(dirname -- "$registry")"
  [ -d "$dir" ] || die 14 "the registry's directory does not exist: $dir"

  if [ -e "$registry" ]; then
    [ -f "$registry" ] && [ -r "$registry" ] || die 14 "registry is not a readable regular file: $registry"
    base="$registry"
    registry_ok "$base" || die 4 "registry is not valid JSON with an entries array: $registry"
  else
    [ "$op" = "add" ] || die 4 "registry not found: $registry"
    base="$DEFAULT_PATH"
    [ -f "$base" ] || die 14 "the shipped default registry needed as the seed was not found: $base"
    registry_ok "$base" || die 14 "the shipped default registry is not usable as the seed: $base"
    printf '%s: no registry at %s; creating it from the shipped default (%s) plus the new entry\n' "$SELF" "$registry" "$base" >&2
    created=1
  fi

  before="$(jq -c --arg id "$id" '[.entries[] | select(.id == $id)] | .[0] // empty' "$base")"
  case "$op" in
    add)    [ -z "$before" ] || die 8 "id collision: an entry with id $id already exists in $registry" ;;
    edit|remove) [ -n "$before" ] || die 9 "unknown id: $id (not in $registry)" ;;
  esac

  CAND="$registry.candidate.$$"
  trap cleanup_cand EXIT
  trap 'cleanup_cand; exit 1' INT TERM HUP
  # Same mode as the registry when it exists: copy it first, the redirect below only truncates it.
  if [ "$created" -eq 0 ]; then
    cp -p "$registry" "$CAND" 2>/dev/null || { CAND=""; die 1 "could not create the candidate file next to $registry"; }
  fi

  case "$op" in
    add)
      jq --arg id "$id" --arg kind "$kind" --arg ref "$ref" --argjson n "$every" \
        '.entries += [{id: $id, kind: $kind, ref: $ref, every_n: $n}]' "$base" > "$CAND" ;;
    edit)
      jq --arg id "$id" --argjson hk "$hk" --arg kind "$kind" --argjson hr "$hr" --arg ref "$ref" \
         --argjson he "$he" --arg n "${every:-0}" \
        '.entries |= map(if .id == $id
                         then (if $hk == 1 then .kind = $kind else . end)
                              | (if $hr == 1 then .ref = $ref else . end)
                              | (if $he == 1 then .every_n = ($n | tonumber) else . end)
                         else . end)' "$base" > "$CAND" ;;
    remove)
      jq --arg id "$id" '.entries |= map(select(.id != $id))' "$base" > "$CAND" ;;
  esac
  rc=$?
  if [ "$rc" -ne 0 ] || ! [ -s "$CAND" ]; then
    die 1 "could not build the candidate registry for $op $id"
  fi

  if [ "$op" = "edit" ]; then
    after="$(jq -c --arg id "$id" '[.entries[] | select(.id == $id)] | .[0]' "$CAND")"
    if [ "$after" = "$before" ]; then
      printf '{"ok":true,"action":"edit","id":%s,"registry":%s,"changed":false}\n' \
        "$(jq -n --arg v "$id" '$v')" "$(jq -n --arg v "$registry" '$v')"
      return 0
    fi
  fi

  errf="$CAND.err"
  bash "$VALIDATOR" "$CAND" >/dev/null 2>"$errf"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    if [ "$rc" -eq 3 ]; then
      cat "$errf" >&2; rm -f "$errf"
      die 3 "validate-jobs.sh could not run (jq or a helper script is missing)"
    fi
    while IFS= read -r line || [ -n "$line" ]; do
      printf '%s\n' "${line//$CAND/$registry}" >&2
    done < "$errf"
    rm -f "$errf"
    die 11 "candidate failed validate-jobs.sh; $registry was not changed"
  fi
  rm -f "$errf"

  if ! mv -f "$CAND" "$registry"; then
    die 1 "could not replace $registry with the validated candidate"
  fi
  CAND=""
  # Success is reported only now, after the replace.
  printf '{"ok":true,"action":"%s","id":%s,"registry":%s,"changed":true}\n' \
    "$op" "$(jq -n --arg v "$id" '$v')" "$(jq -n --arg v "$registry" '$v')"
}

locked_write() {
  local rc he hk hr
  resolve_registry
  # The seed file is only needed when the registry does not exist yet; checked under the lock.
  hk="$HAVE_KIND"; hr="$HAVE_REF"; he="$HAVE_EVERY"
  [ -f "$WITH_LOCK" ] || die 3 "helper script not found: $WITH_LOCK"
  [ -f "$VALIDATOR" ] || die 3 "helper script not found: $VALIDATOR"
  export WITH_LOCK_STALE_SECONDS="${WITH_LOCK_STALE_SECONDS:-600}"
  export WITH_LOCK_TIMEOUT_SECONDS="${WITH_LOCK_TIMEOUT_SECONDS:-300}"
  JENGA_JOBS_DEFAULT_FILE="$DEFAULT_PATH" \
    bash "$WITH_LOCK" "$REG" -- bash "$SELF_PATH" _apply "$REG" "$OP" "$ID" "$hk" "$KIND" "$hr" "$REF" "$he" "$EVERY"
  rc=$?
  # with-lock.sh exits 2 when the lock could not be acquired (the command never ran); nothing apply_locked
  # returns is 2, by construction.
  [ "$rc" -ne 2 ] || rc=6
  exit "$rc"
}

# --- main --------------------------------------------------------------------------------------------------------

command -v jq >/dev/null 2>&1 || die 3 "jq is required but was not found on PATH"

if [ "${1:-}" = "_apply" ]; then
  shift
  DEFAULT_PATH="$(default_registry)"
  apply_locked "$@"
  exit $?
fi

parse_args "$@"
check_fields
case "$OP" in
  path)   resolve_registry; do_path ;;
  list)   resolve_registry; do_list ;;
  show)   resolve_registry; do_show ;;
  add|edit|remove) locked_write ;;
esac
