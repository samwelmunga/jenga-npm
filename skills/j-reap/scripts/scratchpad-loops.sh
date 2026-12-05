#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# skills/j-reap/scripts/scratchpad-loops.sh - find and classify forgotten wait loops started from a session
# scratchpad (E44_S13_T01)
#
# The read-only, deterministic half of j.reap's scratchpad path. A wait loop an agent starts with
# `until ...; do sleep N; done` from its session scratchpad lives outside every task worktree, so the task-worktree
# path (classify.sh) never sees it. This script enumerates such loops and labels each `reapable` or `retained`,
# with a reason code. It sends no signal to any process and writes no file (no temp file, no heredoc, no log
# line); running it twice on an unchanged process table gives the same output. Ending a process is reap.sh
# (E44_S13_T02), which consumes this script's output.
#
# ---------------------------------------------------------------------------
# USAGE
# ---------------------------------------------------------------------------
#   scratchpad-loops.sh [--project-dir <dir>] [--scratchpad-root <dir>] [--own-scratchpad <path>] [--min-age <s>]
#                       [--pgrep-model bsd|procps|auto]
#   scratchpad-loops.sh -h | --help          print this usage on stdout, exit 0
#
#   --project-dir <dir>      the project whose scratchpad tree is scanned (default: the current directory). The
#                            project slug is the resolved absolute path with every `/` replaced by `-`, e.g.
#                            /a/b/c -> -a-b-c.
#   --scratchpad-root <dir>  the directory holding one `<project-slug>/<session-id>/scratchpad` tree per project. When
#                            given it REPLACES the candidate list below (an override, so tests never touch the real
#                            tree); the directory need not exist (nothing is found then, as before).
#   --own-scratchpad <path>  the invoking session's own scratchpad (<root>/<slug>/<session-id>/scratchpad). Passed
#                            by the host, because a script cannot know it. A loop under this path is the invoker's
#                            own and may be reapable even while its session is alive (basis `own-session`).
#   --min-age <seconds>      the minimum age of a reapable loop, as the age `ps` reports (default 600). Chosen so
#                            that a freshly started, legitimate wait is never touched.
#   --pgrep-model <model>    how the local `pgrep` treats the processes around it, see THE TWO PGREP MODELS (default:
#                            $JENGA_PGREP_MODEL, else `auto`).
#
# ---------------------------------------------------------------------------
# THE SCRATCHPAD ROOT (E44_S15_T02)
# ---------------------------------------------------------------------------
# Without --scratchpad-root the root is not one hard-coded path but a candidate list, tried in this order:
#   /private/tmp/claude-<uid>      (macOS)
#   /tmp/claude-<uid>              (Linux; on macOS /tmp is a symlink to /private/tmp, so it is the same directory)
#   ${TMPDIR%/}/claude-<uid>       (only when TMPDIR is set)
# <uid> is `id -u`. Every candidate that exists is scanned. A candidate is resolved with `cd <dir> && pwd -P` (no
# `readlink -f`, which older BSD lacks) and candidates that resolve to the same directory are ONE scan root, so
# `/tmp/claude-501` and `/private/tmp/claude-501` are scanned once. Every spelling of a scan root (each candidate and its
# resolved path) is recognised in a loop's command line, so a loop started with a `/tmp/...` scratchpad path and one
# started with a `/private/tmp/...` path of the same directory are both found, and both report the same canonical
# `scratchpad` path (the first spelling of the scan root). `--own-scratchpad` is canonicalised the same way. When no
# candidate exists the first candidate is the (empty) root, as the single default used to be.
# Test seam: JENGA_SCRATCHPAD_ROOT_CANDIDATES (colon separated directories) replaces the three built-in candidates.
#
# ---------------------------------------------------------------------------
# THE TWO PGREP MODELS (E44_S15_T02)
# ---------------------------------------------------------------------------
# Whether a wait loop `until ! pgrep -f P` can be held up by nothing but its own text depends on how the local pgrep
# treats the processes around it, and the two families differ:
#   bsd      BSD/macOS pgrep skips ITSELF AND ITS ANCESTORS. The loop's own shell is an ancestor of the pgrep it runs, so
#            the loop never matches itself: a lone loop whose condition is otherwise true ends by itself at its next
#            poll (a stall needs two or more wait loops of the same pattern, each matching the others).
#   procps   procps/Linux pgrep skips only ITSELF. The loop's own shell, the parent of the pgrep, matches the pattern
#            its own command line carries: a single loop is held by itself, and siblings hold it as well.
# The evaluator (eval_condition) is a pure function of one process snapshot and this model, nothing else: it never reads
# `uname` or any platform name. In both models the loop's own shell, its ancestors below the live `claude`, its
# descendants and this script are set aside as "not the awaited process", so no loop is ever kept alive by a process that
# merely IS it; what differs is only whether the loop's own shell counts as a HOLDER of the pattern:
#   bsd      holders = the other scratchpad wait loops of this project that wait for the same pattern (at least one)
#   procps   holders = the loop's own shell (always) and those other wait loops
# A real, foreign process that matches the pattern makes the condition false under both models. The verdict for a
# single loop with nothing else matching is therefore `stalled` under procps and `false` (retained, the loop would end by
# itself) under bsd, and a group of two or more is stalled under both.
# A process row carries no information about how the local pgrep treats ancestors, so the model is an INPUT, not
# derived from the rows. It comes from --pgrep-model, else $JENGA_PGREP_MODEL, else `auto`. `auto` MEASURES the local
# pgrep once, lazily, the first time a loop's condition has to be evaluated: it starts one throw-away
# `bash -c 'pgrep -f "$0"' <unique token>` (no file, no signal) and reads whether pgrep reports its own parent shell. A hit
# means procps, anything else (no pgrep, a pgrep that cannot list processes, no hit) means bsd, the model that retains
# more. This is a measurement of the tool the loop really runs, not a platform test: `uname` is never consulted. The
# model used is printed as `pgrep_model` (null when no condition needed evaluating).
#
# ---------------------------------------------------------------------------
# EVIDENCE USED, AND EVIDENCE DELIBERATELY NOT USED
# ---------------------------------------------------------------------------
# A loop is attributed to a session from two facts in its OWN command line: the scratchpad path, which embeds the
# session id (`<root>/<project-slug>/<session-id>/scratchpad/...`), and the wait-loop shape. The `claude`
# process's own argv is never read for a session id: its `--resume` id differs from the scratchpad id on this
# machine, so a join on it would attribute a loop to the wrong session. `claude` processes are looked at for one
# thing only, whether one sits in a loop's ancestry.
#
# ---------------------------------------------------------------------------
# OUTPUT (stdout, one compact JSON object)
# ---------------------------------------------------------------------------
#   {"project_slug": "...", "scratchpad_root": "...", "scratchpad_roots": ["..."], "min_age_seconds": 600,
#    "pgrep_model": "bsd"|"procps"|null, "blind": false,
#    "candidates": [{"pid": 123, "session_id": "...", "scratchpad": "<root>/<slug>/<id>/scratchpad",
#                    "age_seconds": 4000, "command": "...",
#                    "classification": "reapable"|"retained",
#                    "basis": "own-session"|"orphaned-aged"|"self-matching-wait"|null,
#                    "reason": "ok"|"<code>",
#                    "awaited_pattern": ["<pgrep pattern>", ...]|null, "evidence": "<short text>"|null}]}
#
# `scratchpad_root` is the primary root (the first candidate that exists, else the first candidate, or the
# --scratchpad-root override); `scratchpad_roots` lists every scan root (one entry per distinct directory, see THE
# SCRATCHPAD ROOT), empty when none exists. `pgrep_model` is the model the evaluator used, null when no loop needed one.
#
# Only processes that matched condition (a) are listed. A reapable loop is called ORPHANED AND AGED, SESSION-OWNED
# (or, for `self-matching-wait`, PROVEN STALLED): `basis` says why it is the invoker's to end, `own-session` (its
# scratchpad is --own-scratchpad), `orphaned-aged` (no live `claude` process in its ancestry) or `self-matching-wait`
# (a live session's loop whose `until`/`while` condition can never end it, see below). `ps` cannot establish that a
# session is gone, so nothing here claims it; the claim is only "no live claude ancestor, and old enough", or the
# stalled proof. `basis` is null for a retained candidate; `reason` is "ok" for a reapable one.
#
# `awaited_pattern` and `evidence` are set only for a candidate whose loop condition was evaluated, which is a
# loop that would otherwise be retained as `live-owner` (another live session's loop); they are null for every other
# candidate. `awaited_pattern` lists the `pgrep -f` pattern(s) of the condition, null when it has none or could not be
# parsed. `evidence` is a short sentence: which clauses held, which process (if any) matched, or why the condition
# was not parseable.
#
# ---------------------------------------------------------------------------
# THE WAIT-LOOP CONDITION (E44_S14_T01, generalised by E44_S15_T01)
# ---------------------------------------------------------------------------
# A live session's loop is normally protected (`live-owner`). One kind of loop is not: a loop whose condition can never
# end it, because its own command line carries the pattern it waits to disappear. A loop of the shape
#   S=<scratchpad>; mkdir -p $S; touch $S/gate.rc; until [ -f $S/gate.rc ] && ! pgrep -f 'P' >/dev/null; do sleep 15; done
# whose awaited process is long gone is kept alive only by processes that merely CARRY `P`: its own command line and
# the command lines of other wait loops that wait for the same `P`. The script parses the condition and, only when
# the whole condition is proven true once those are set aside, calls the loop `self-matching-wait`. Evidence rule,
# deterministic string handling only (no text of a loop is ever eval'ed, sourced or run; a pattern is matched as data
# against the process table). The grammar is deliberately small and FAIL CLOSED: whatever it does not list is NOT
# parseable and the loop stays `retained` with `condition-unparsed`.
#   * Which text is read. The quoting a host adds around an `eval '...'` string (`'\''`, `'"'"'`) is undone first. The
#     first `until` or `while` word is the loop; the shell string that holds it starts after the LAST `eval ` or `-c `
#     word in front of it (or a `-lc`-style option cluster; plus its opening quote). Whatever stands before that (a harness wrapper such as `source
#     snapshot`, `setopt ...`, `unalias ...`) is not analysed: it can only remove facts (a variable then stays
#     unresolved, the working directory unknown), never add one. A second `until` or `while` anywhere after the loop
#     header (another loop, or a nested one) is NOT parseable: the process may already be past the first loop.
#   * Statements before the loop (separated by `;` or `&&`), only these, each read as data:
#       NAME=value ...        simple assignments, anywhere before the loop (bare, or single or double quoted; the
#                             value may use `$NAME` or `${NAME}` of an earlier assignment; a later assignment wins).
#                             A redirect on an assignment, an assignment followed by a command (`A=1 cmd`), a quoted
#                             name, `~`, backticks, `$(...)`, an unresolved `$NAME` are not parseable.
#       export NAME=value     the same, for each word
#       mkdir [-p] <paths>    touch <paths>    echo ...    :    true
#       cd <absolute dir>     the only way the working directory becomes known (the directory must exist now)
#     `>/dev/null`, `1>/dev/null`, `2>/dev/null`, `&>/dev/null`, `2>&1` (and `>`, `2>` followed by `/dev/null`) are
#     ignored on these commands. Every other command (`source`, `eval`, `cd` to a relative path or with no argument,
#     `rm`, `sleep`, `[ ... ]`, ...), every other redirect and every `||`, `|`, `(`, `{`, `<`, `*`, `?`, `#`, backtick
#     or backslash is NOT parseable.
#   * The loop is `until <condition>; do ... sleep N ...; done` (ends when the condition is true) or the inverse
#     `while <condition>; do ... sleep N ...; done` (ends when it is false). A `while` condition must be ONE clause
#     (`while A && B` becomes an OR when inverted, so it is not parseable); it is inverted internally, so
#     `while pgrep -f P` reads as `until ! pgrep -f P`, `while [ ! -f F ]` as `until [ -f F ]`, `while ! [ -f F ]` as
#     `until [ -f F ]`, `while true` as `until false`.
#   * The condition is an `&&` chain of ONLY these clauses: `[ -f P ]`, `[ -e P ]`, `[ ! -f P ]`, `[ ! -e P ]`, with an
#     optional leading `!` (`! [ -f P ]`); `pgrep <flags> P`, `! pgrep <flags> P`; and the shell constants `true` and
#     `false` (a constant keeps the existing `live-owner` of a loop such as `until false`; `:` is accepted as `true` in a
#     `while` header only, E44_S15_T02). A relative file path is
#     resolved against the working directory only when an earlier absolute `cd` of the same string set it, otherwise
#     the condition is not parseable. `pgrep` flags that do not change which processes match are accepted: clusters
#     made only of `f`, `l`, `a`, `q` (`-f`, `-fl`, `-lf`, `-fa`, `-af`, `-fq`, `-f -q`, ...) with at least one `f`
#     (without `-f` pgrep matches process names, not command lines, so the own-command-line proof would not hold),
#     and `--` before the pattern. Every other flag (`-x`, `-u`, `-U`, `-n`, `-o`, `-P`, `-g`, `-s`, `-t`, `-G`, `-i`,
#     `-v`, `-d`, ...), a missing or second pattern, a flag after the pattern, `||`, `|`, `;`, `$(...)`, backticks, an
#     unresolved variable, any other command or test operator (`[ -d P ]`), an invalid regular expression and an
#     unterminated quote are NOT parseable.
#   * File tests are evaluated against the filesystem. A `pgrep` clause is evaluated against the one process snapshot,
#     the pattern being the extended regular expression `pgrep -f` uses (bash `=~`), skipping the loop's own pid, its
#     ancestors (up to, not including, the first live `claude`), its descendants (the `sleep` child), this script's own
#     pid and descendants (these are set aside under BOTH pgrep models, see THE TWO PGREP MODELS), and every OTHER
#     scratchpad wait loop of this project whose own parseable condition has a `pgrep` clause with the same pattern
#     (it matches only because it waits for the same thing; these are the HOLDERS that keep two loops of one pattern
#     alive on every platform).
#   * Proven stalled = every clause true with those set aside AND at least one `! pgrep -f P` clause (after inverting a
#     `while`) that is HELD: the loop's own command line carries the pattern P, and a holder exists (the model decides
#     what counts: under `procps` the loop's own shell is one, under `bsd` only another wait loop of the same pattern is).
#     A lone loop under `bsd` is `false` (it would end by itself), evidence says so. The held-clause rule also keeps out
#     a loop whose condition has only just become true.
#   * A loop proven stalled is `reapable` with basis `self-matching-wait` once it passes (a), (b), (c) and (e); it
#     bypasses only (d), whether or not a live `claude` is in its ancestry. A loop whose condition is false (a real
#     matching process exists, a file test fails, or under `bsd` nothing holds it) keeps `live-owner`. A
#     parseable-but-unproven loop that is young reads `too-young`; one that is not parseable reads
#     `condition-unparsed`. A loop already `orphaned-aged` or in the invoker's own scratchpad is not evaluated and is
#     classified as before, EXCEPT a `while` loop (next section).
#
# ---------------------------------------------------------------------------
# `while` LOOPS ARE REAPABLE ONLY WHEN PROVEN STALLED (E44_S15_T02, correction to E44_S15_T01)
# ---------------------------------------------------------------------------
# E44_S15_T01 made the loop-shape check accept `while` as well as `until`. An orphaned and aged `while true; do ...;
# sleep N; done` is a legitimate polling monitor, infinite by design, and by the `until` rules it became `reapable` with
# basis `orphaned-aged`. The aim of this script is to end wait loops that can never finish, not monitors. So the keyword
# of the loop (the first standalone `until` or `while` word of its command line) now matters:
#   * `until` loop: unchanged. Orphaned and aged, or in the invoker's own scratchpad, is reapable by shape; a live
#     owner is evaluated as described above.
#   * `while` loop: evaluated in EVERY owner state (live session, no live claude ancestor, the invoker's own scratchpad).
#     It is `reapable` ONLY when its condition is parsed AND proven stalled (basis `self-matching-wait`, then (e)
#     applies as usual). Otherwise it is `retained` whatever its owner state:
#         condition-unparsed    the condition is not parseable (including `while A && B`)
#         not-wait-loop-shape   the condition is a constant (`while true`, `while :`, `while false`): a monitor, not a
#                               wait that can end
#         live-owner            a live `claude` is in its ancestry (and it is not the invoker's own) and the parsed
#                               condition is not proven stalled, as for `until`
#         not-stalled           anything else that was parsed and evaluated but is not proven stalled and has no live
#                               owner or is the invoker's own (a real matching process exists, a file test fails, ...)
#     `awaited_pattern` and `evidence` are set for these too, since their condition was evaluated.
#
# `reason` for a retained candidate is the FIRST failing condition's code, tested in this order:
#
#   (a) no-scratchpad-path   the command line has no `<root>/<slug>/<session-id>/scratchpad` path. Such a process
#                            is never listed (the output is only about scratchpad processes); the code is the
#                            contract for the condition.
#   (b) not-wait-loop-shape  the command line is not `until|while ...; do ... sleep N ...; done`
#   (c) own-session          the current process, any ancestor of it (walked up to pid 1), any descendant of it,
#                            or a process in its process group or session. Checked before (d) so the invoker's own
#                            shell is never a candidate, even when its command line carries the invoker's scratchpad.
#   (d) live-owner           a live `claude` process is in the loop's ancestry and its scratchpad is not
#                            --own-scratchpad: another live session's loop, whose `until` condition is not proven
#                            stalled. Two sub-cases replace it: the loop is proven stalled (basis
#                            `self-matching-wait`, no reason here, continue with (e)), or its condition cannot be
#                            parsed (reason `condition-unparsed`, see THE WAIT-LOOP CONDITION). A `while` loop adds
#                            `not-wait-loop-shape` (constant condition) and `not-stalled` here, in any owner state.
#   (e) too-young            its age is below --min-age
#
# `reapable` needs (a) to (e) all to hold; (d) is held, or bypassed by a proven-stalled `self-matching-wait` loop (for a
# `while` loop that proof is required in every owner state).
#
# BLIND CASE. When `ps` cannot be read, an ancestry walk breaks (a parent row is missing or the chain does not end
# at pid 1), or an age cannot be parsed, the output is ONE object with `blind: true` and no candidates, the
# message "nothing was classified" goes to stderr, and the exit status is 4. A blind run never prints an empty
# candidate list that reads as "clean".
#
# Elapsed time is read from `ps -o etime`, format [[dd-]hh:]mm:ss, and parsed as such; anything else is unparseable.
#
# ---------------------------------------------------------------------------
# EXIT CODES
# ---------------------------------------------------------------------------
#   0  classified (candidates may be empty: no scratchpad loop is running)
#   2  usage error: unknown flag, missing or bad value, --project-dir not a directory
#   3  tooling error: jq or ps missing
#   4  blind: the process table, an ancestry or an age could not be determined, nothing was classified
#
# Compatible with macOS bash 3.2 and bash 4+/5, with BSD and GNU (procps) userland: no associative arrays, mapfile,
# readlink -f, `${var,,}`, sed -i, GNU date or stat, and no flag that only one of the two `ps` families knows
# (`ps -ww -axo pid=,ppid=,pgid=,sess=,etime=,command=` and the etime format `[[dd-]hh:]mm:ss` are the same on both).
# ---------------------------------------------------------------------------

set -u

SELF="scratchpad-loops.sh"
TAB="$(printf '\t')"
DEFAULT_MIN_AGE=600

usage() {
  printf '%s\n' \
    "Usage: $SELF [--project-dir <dir>] [--scratchpad-root <dir>] [--own-scratchpad <path>] [--min-age <seconds>]" \
    "                          [--pgrep-model bsd|procps|auto]" \
    "       $SELF -h | --help" \
    "" \
    "Classify the wait loops started from a session scratchpad as reapable or retained." \
    "Default scratchpad root: every existing one of /private/tmp/claude-<uid>, /tmp/claude-<uid>, \${TMPDIR}/claude-<uid>." \
    "Read-only: sends no signal, writes no file. See the header of this script for the output contract."
}

die() { # die <code> <message>
  printf '%s: %s\n' "$SELF" "$2" >&2
  exit "$1"
}

# --- arguments ---------------------------------------------------------------------------------------------
PROJECT_DIR=""
SP_ROOT=""
OWN_SP=""
MIN_AGE="$DEFAULT_MIN_AGE"
PGREP_MODEL_ARG="${JENGA_PGREP_MODEL:-auto}"
need_value() { [ "$1" -ge 2 ] || die 2 "$2 needs an argument"; } # need_value <argc> <flag>
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --project-dir)      need_value "$#" "$1"; PROJECT_DIR="$2"; shift 2 ;;
    --project-dir=*)    PROJECT_DIR="${1#--project-dir=}"; shift ;;
    --scratchpad-root)  need_value "$#" "$1"; SP_ROOT="$2"; shift 2 ;;
    --scratchpad-root=*) SP_ROOT="${1#--scratchpad-root=}"; shift ;;
    --own-scratchpad)   need_value "$#" "$1"; OWN_SP="$2"; shift 2 ;;
    --own-scratchpad=*) OWN_SP="${1#--own-scratchpad=}"; shift ;;
    --min-age)          need_value "$#" "$1"; MIN_AGE="$2"; shift 2 ;;
    --min-age=*)        MIN_AGE="${1#--min-age=}"; shift ;;
    --pgrep-model)      need_value "$#" "$1"; PGREP_MODEL_ARG="$2"; shift 2 ;;
    --pgrep-model=*)    PGREP_MODEL_ARG="${1#--pgrep-model=}"; shift ;;
    *) usage >&2; die 2 "unknown argument '$1'" ;;
  esac
done

case "$MIN_AGE" in ''|*[!0-9]*) die 2 "--min-age must be a non-negative integer number of seconds, got '$MIN_AGE'" ;; esac
MIN_AGE=$((10#$MIN_AGE))
case "$PGREP_MODEL_ARG" in
  bsd|procps|auto) ;;
  *) die 2 "the pgrep model (--pgrep-model or JENGA_PGREP_MODEL) must be bsd, procps or auto, got '$PGREP_MODEL_ARG'" ;;
esac
# The model the evaluator uses: set now when given, measured lazily (resolve_pgrep_model) when `auto`.
PGREP_MODEL=""
[ "$PGREP_MODEL_ARG" = "auto" ] || PGREP_MODEL="$PGREP_MODEL_ARG"

[ -n "$PROJECT_DIR" ] || PROJECT_DIR="$PWD"
[ -d "$PROJECT_DIR" ] || die 2 "--project-dir '$PROJECT_DIR' is not a directory"
PROJECT_REAL="$(cd "$PROJECT_DIR" 2>/dev/null && pwd -P)" || die 2 "cannot resolve --project-dir '$PROJECT_DIR'"
PROJECT_SLUG="$(printf '%s' "$PROJECT_REAL" | tr '/' '-')"

# --- the scratchpad root: a candidate list, every existing candidate scanned once per directory (E44_S15_T02) ---
trim_slash() { # trim_slash <path>: drops trailing slashes (a lone `/` stays)
  local p="$1"
  while [ "${#p}" -gt 1 ] && [ "${p%/}" != "$p" ]; do p="${p%/}"; done
  printf '%s' "$p"
}
SP_SPELL=()        # every recognised spelling of a scan root (a candidate and its resolved path)
SP_SPELL_CANON=()  # the canonical spelling (the first one of that directory) for the spelling at the same index
GROUP_REAL=()      # resolved directory of each scan root
GROUP_FIRST=()     # canonical spelling of each scan root
add_spelling() { # add_spelling <spelling> <canonical spelling>
  local i
  for ((i = 0; i < ${#SP_SPELL[@]}; i++)); do
    [ "${SP_SPELL[$i]}" != "$1" ] || return 0
  done
  SP_SPELL[${#SP_SPELL[@]}]="$1"
  SP_SPELL_CANON[${#SP_SPELL_CANON[@]}]="$2"
}
register_root() { # register_root <existing directory>: one scan root per resolved directory, both spellings recognised
  local d real i canon=""
  d="$(trim_slash "$1")"
  real="$(cd "$d" 2>/dev/null && pwd -P)" || real=""
  if [ -z "$real" ]; then add_spelling "$d" "$d"; return 0; fi
  for ((i = 0; i < ${#GROUP_REAL[@]}; i++)); do
    if [ "${GROUP_REAL[$i]}" = "$real" ]; then canon="${GROUP_FIRST[$i]}"; break; fi
  done
  if [ -z "$canon" ]; then
    canon="$d"
    GROUP_REAL[${#GROUP_REAL[@]}]="$real"
    GROUP_FIRST[${#GROUP_FIRST[@]}]="$canon"
  fi
  add_spelling "$d" "$canon"
  add_spelling "$real" "$canon"
}

OWN_UID="$(id -u)"
ROOT_CANDIDATES=()
if [ -n "$SP_ROOT" ]; then
  ROOT_CANDIDATES[0]="$(trim_slash "$SP_ROOT")"          # the override replaces the candidate list
elif [ -n "${JENGA_SCRATCHPAD_ROOT_CANDIDATES:-}" ]; then # test seam
  _oldifs="$IFS"; IFS=':'; set -f
  for _c in $JENGA_SCRATCHPAD_ROOT_CANDIDATES; do
    [ -z "$_c" ] || ROOT_CANDIDATES[${#ROOT_CANDIDATES[@]}]="$(trim_slash "$_c")"
  done
  set +f; IFS="$_oldifs"
else
  ROOT_CANDIDATES[0]="/private/tmp/claude-$OWN_UID"
  ROOT_CANDIDATES[1]="/tmp/claude-$OWN_UID"
  if [ -n "${TMPDIR:-}" ]; then ROOT_CANDIDATES[2]="$(trim_slash "$TMPDIR")/claude-$OWN_UID"; fi
fi
[ "${#ROOT_CANDIDATES[@]}" -gt 0 ] || die 2 "JENGA_SCRATCHPAD_ROOT_CANDIDATES names no directory"
for _c in ${ROOT_CANDIDATES[@]+"${ROOT_CANDIDATES[@]}"}; do
  [ ! -d "$_c" ] || register_root "$_c"
done
SP_ROOT="${ROOT_CANDIDATES[0]}"
[ "${#GROUP_FIRST[@]}" -eq 0 ] || SP_ROOT="${GROUP_FIRST[0]}"          # the primary root: the first that exists
if [ -n "$SP_ROOT" ] && [ "${#SP_SPELL[@]}" -eq 0 ]; then add_spelling "$SP_ROOT" "$SP_ROOT"; fi   # none exists: as before
OWN_SP="$(trim_slash "$OWN_SP")"
# --own-scratchpad is compared with canonical paths, so a host that spells the root differently (/tmp or /private/tmp)
# still names the same scratchpad
if [ -n "$OWN_SP" ]; then
  for ((_i = 0; _i < ${#SP_SPELL[@]}; _i++)); do
    case "$OWN_SP" in
      "${SP_SPELL[$_i]}"/*) OWN_SP="${SP_SPELL_CANON[$_i]}${OWN_SP#"${SP_SPELL[$_i]}"}"; break ;;
    esac
  done
fi

command -v jq >/dev/null 2>&1 || die 3 "jq is required"
command -v ps >/dev/null 2>&1 || die 3 "ps is required"

emit() { # emit <blind true|false> <candidates json array>
  local roots
  roots="$(printf '%s\n' ${GROUP_FIRST[@]+"${GROUP_FIRST[@]}"} | jq -R . | jq -cs 'map(select(. != ""))')"
  jq -cn --arg slug "$PROJECT_SLUG" --arg root "$SP_ROOT" --argjson roots "$roots" --argjson age "$MIN_AGE" \
    --arg model "$PGREP_MODEL" --argjson blind "$1" --argjson cands "$2" \
    '{project_slug: $slug, scratchpad_root: $root, scratchpad_roots: $roots, min_age_seconds: $age,
      pgrep_model: (if $model == "" then null else $model end), blind: $blind, candidates: $cands}'
}

blind_exit() { # blind_exit <why>
  emit true '[]'
  printf '%s: %s; nothing was classified\n' "$SELF" "$1" >&2
  exit 4
}

# --- one snapshot of the process table ---------------------------------------------------------------------
# Rows: pid<TAB>ppid<TAB>pgid<TAB>sess<TAB>etime<TAB>command. Every later lookup reads this snapshot, so the
# ancestry walk and the candidate list agree with each other.
RAW="$(ps -ww -axo pid=,ppid=,pgid=,sess=,etime=,command= 2>/dev/null)" || blind_exit "ps could not be read"
SNAP="$(printf '%s\n' "$RAW" | sed -E "s/^ *([0-9]+) +([0-9]+) +([0-9]+) +([0-9]+) +([^ ]+) +/\\1${TAB}\\2${TAB}\\3${TAB}\\4${TAB}\\5${TAB}/" | grep -E "^[0-9]+${TAB}[0-9]+${TAB}[0-9]+${TAB}[0-9]+${TAB}[^${TAB}]+${TAB}")"
[ -n "$SNAP" ] || blind_exit "ps returned no readable process rows"

snap_row() { # snap_row <pid>: prints "ppid<TAB>command", nothing when the pid is not in the snapshot
  printf '%s\n' "$SNAP" | awk -F'\t' -v p="$1" '
    $1 == p { s = $0; for (i = 0; i < 5; i++) s = substr(s, index(s, "\t") + 1); print $2 "\t" s; exit }'
}

snap_field() { # snap_field <pid> <column number>
  printf '%s\n' "$SNAP" | awk -F'\t' -v p="$1" -v c="$2" '$1 == p { print $c; exit }'
}

# A live `claude` process: the program the command starts (its text before the first ` -` option) is named
# `claude`, or is the packaged @anthropic-ai/claude-code entry point. Anything that merely mentions claude in
# its arguments does not count. Over-matching only ever retains a loop.
CLAUDE_RE='(^|/)claude( |$)|@anthropic-ai/claude-code'
is_claude() { # is_claude <command>
  local head="${1%% -*}"
  [[ "$head" =~ $CLAUDE_RE ]]
}

WALK_LIST=" "
WALK_CLAUDE=0
WALK_BROKEN=0
walk() { # walk <pid>: sets WALK_LIST (ancestors, space delimited), WALK_CLAUDE, WALK_BROKEN
  local p="$1" row ppid cmd i=0
  WALK_LIST=" "; WALK_CLAUDE=0; WALK_BROKEN=0
  row="$(snap_row "$p")"
  [ -n "$row" ] || { WALK_BROKEN=1; return; }
  while :; do
    ppid="${row%%"$TAB"*}"
    case "$ppid" in ''|*[!0-9]*) WALK_BROKEN=1; return ;; esac
    [ "$ppid" -gt 1 ] || return                       # reached launchd/init: the chain is complete
    i=$((i + 1))
    [ "$i" -le 64 ] || { WALK_BROKEN=1; return; }
    row="$(snap_row "$ppid")"
    [ -n "$row" ] || { WALK_BROKEN=1; return; }       # the parent is not in the snapshot: cannot attribute
    WALK_LIST="$WALK_LIST$ppid "
    cmd="${row#*"$TAB"}"
    if is_claude "$cmd"; then WALK_CLAUDE=1; fi
  done
}

parse_etime() { # parse_etime <[[dd-]hh:]mm:ss>: prints seconds, or nothing when it does not parse
  local t="$1" d=0 h=0 m s
  case "$t" in
    *-*) d="${t%%-*}"; t="${t#*-}" ;;
  esac
  case "$d" in ''|*[!0-9]*) return 0 ;; esac
  case "$t" in
    [0-9]*:[0-9]*:[0-9]*) h="${t%%:*}"; t="${t#*:}"; m="${t%%:*}"; s="${t#*:}" ;;
    [0-9]*:[0-9]*)        m="${t%%:*}"; s="${t#*:}" ;;
    *) return 0 ;;
  esac
  case "$h$m$s" in ''|*[!0-9]*) return 0 ;; esac
  [ -n "$m" ] && [ -n "$s" ] && [ -n "$h" ] || return 0
  printf '%s' $(( 10#$d * 86400 + 10#$h * 3600 + 10#$m * 60 + 10#$s ))
}

# --- this process: ancestors, group, session ---------------------------------------------------------------
walk "$$"
[ "$WALK_BROKEN" -eq 0 ] || blind_exit "the ancestry of this process could not be walked"
OWN_LIST="$WALK_LIST $$ ${BASHPID:-$$} $PPID "
OWN_PGID="$(snap_field "$$" 3)"
OWN_SESS="$(snap_field "$$" 4)"
[ -n "$OWN_PGID" ] || blind_exit "this process is not in the process table snapshot"

# --- scratchpad path and wait-loop shape -------------------------------------------------------------------
SP_ID=""
SP_PATH=""
# find_scratchpad_in <command> <prefix> <canonical prefix>: the first valid `<prefix><session-id>/scratchpad` path of the
# command, where <prefix> is `<spelling>/<project slug>/`; sets SP_ID and SP_PATH (built with the canonical prefix). The
# text before a match must not end in a path character, so `/tmp/claude-1/...` is never read inside `/var/tmp/claude-1/...`.
find_scratchpad_in() {
  local rest="$1" prefix="$2" cprefix="$3" id after tail before
  while :; do
    case "$rest" in *"$prefix"*) ;; *) return 0 ;; esac
    before="${rest%%"$prefix"*}"
    rest="${rest#*"$prefix"}"
    case "${before: -1}" in [A-Za-z0-9._/-]) continue ;; esac
    id="${rest%%/*}"
    case "$id" in ''|*[!A-Za-z0-9._-]*) continue ;; esac
    after="${rest#"$id"}"
    case "$after" in /scratchpad*) ;; *) continue ;; esac
    tail="${after#/scratchpad}"
    case "$tail" in ''|/*|[!A-Za-z0-9_.-]*)
      SP_ID="$id"; SP_PATH="${cprefix}${id}/scratchpad"; return 0 ;;
    esac
  done
}
find_scratchpad() { # find_scratchpad <command>: sets SP_ID and SP_PATH from the first valid scratchpad path of any root spelling
  local j
  SP_ID=""; SP_PATH=""
  for ((j = 0; j < ${#SP_SPELL[@]}; j++)); do
    find_scratchpad_in "$1" "${SP_SPELL[$j]}/$PROJECT_SLUG/" "${SP_SPELL_CANON[$j]}/$PROJECT_SLUG/"
    [ -z "$SP_ID" ] || return 0
  done
}

# until|while ...; do ... sleep N ...; done
LOOP_RE='(^|[^A-Za-z0-9_])(until|while)[[:space:]].*[;[:space:]]do[[:space:]].*sleep[[:space:]]+[0-9].*[;[:space:]]done([^A-Za-z0-9_]|$)'
has_loop_shape() { [[ "$1" =~ $LOOP_RE ]]; }

# --- the wait-loop condition: parse and evaluate (E44_S14_T01, generalised by E44_S15_T01) ------------------------
# Deterministic string handling only. Nothing taken from a loop's command line is ever evaluated, sourced or run:
# the pgrep pattern is matched, as data, against the snapshot rows with bash's `=~` (the same regcomp extended
# regex `pgrep -f` uses). A loop's own ancestors, descendants and this script's own tree are skipped.
SQ="'"
DQ='"'
BT='`'
ENC1="${SQ}\\${SQ}${SQ}"       # '\''  how a quote is written inside a single-quoted eval string
ENC2="${SQ}${DQ}${SQ}${DQ}${SQ}" # '"'"'
KW_RE='(^|[^A-Za-z0-9_])(until|while)[[:space:]]'          # the loop keyword, as a word of its own
OPENER_RE='(^|[[:space:];&])(eval|-[A-Za-z]*c)[[:space:]]+' # where the shell string that holds the loop starts (eval, -c, -lc)
ASSIGN_WORD_RE='^[A-Za-z_][A-Za-z0-9_]*='
NAME_RE='^[A-Za-z_][A-Za-z0-9_]*$'

CERR=""                         # why the last parse step gave up
DEF_NAMES=" "                   # names of the AV_<name> variables currently set
CWD_KNOWN=""                    # the working directory, once an absolute `cd` earlier in the same string set it
LOOP_KW=""                      # until | while
TAIL=""                         # the text after the loop header's `; `, read only to refuse a second loop
W=(); WF=(); WQB=(); WQA=()     # words of the statement being read: text (quotes removed), meta flag (1 = holds an
                                # unquoted > [ ] &, 2 = the && separator of the condition), a quote before its first
                                # `=`, any quote
T=(); TQB=(); RDR=0             # the same words with the safe redirects removed; RDR=1 when one was removed
CK=(); CA=(); CN=()             # clauses: kind (file-f file-e pgrep const), argument, negated 0/1
EV_STATE="unparsed"             # stalled | false | unparsed
EV_PATS=""                      # pgrep patterns, tab separated
EV_TEXT=""                      # short evidence string
EV_CONST=0                      # 1 when the condition holds a constant clause (true / false)

cond_unset_vars() {
  local n
  for n in $DEF_NAMES; do unset "AV_$n"; done
  DEF_NAMES=" "
}

# define_var <NAME=value word>: record a variable; the name is validated first, a later definition replaces an earlier one
define_var() {
  local w="$1" name val
  name="${w%%=*}"; val="${w#*=}"
  [[ "$name" =~ $NAME_RE ]] || { CERR="bad variable name"; return 1; }
  printf -v "AV_$name" '%s' "$val"
  case "$DEF_NAMES" in *" $name "*) ;; *) DEF_NAMES="$DEF_NAMES$name " ;; esac
  return 0
}

# words_clean <from> <to>: T/TQB := W[from..to) without the safe redirects (>/dev/null, 1>/dev/null, 2>/dev/null,
# &>/dev/null, 2>&1, and > 1> 2> &> followed by a word /dev/null). Returns 1 (CERR set) for any other redirect or shell
# syntax. Only the bracket words `[` and `]` are kept among the words that hold a metacharacter.
words_clean() {
  local i="$1" end="$2" w f
  T=(); TQB=(); RDR=0
  while [ "$i" -lt "$end" ]; do
    w="${W[$i]}"; f="${WF[$i]}"
    if [ "$f" = "1" ]; then
      case "$w" in
        '>/dev/null'|'1>/dev/null'|'2>/dev/null'|'&>/dev/null'|'2>&1') RDR=1 ;;
        '>'|'1>'|'2>'|'&>')
          if [ $((i + 1)) -lt "$end" ] && [ "${W[$((i + 1))]}" = "/dev/null" ]; then RDR=1; i=$((i + 1)); else CERR="unsupported redirect"; return 1; fi ;;
        '['|']') T[${#T[@]}]="$w"; TQB[${#TQB[@]}]="${WQB[$i]}" ;;
        *) CERR="unsupported shell syntax '$w'"; return 1 ;;
      esac
    else
      T[${#T[@]}]="$w"; TQB[${#TQB[@]}]="${WQB[$i]}"
    fi
    i=$((i + 1))
  done
  return 0
}

# is_assign_word <index in T>: an unquoted-name NAME=value word
is_assign_word() {
  [[ "${T[$1]}" =~ $ASSIGN_WORD_RE ]] && [ "${TQB[$1]}" = "0" ]
}

# stmt_close: classify the statement collected in W/WF/WQB/WQA before the loop keyword; only a whitelist is accepted.
# Returns 1 (CERR set) for anything else, so the condition stays unparsed.
stmt_close() {
  local n="${#W[@]}" c k first
  [ "$n" -gt 0 ] || { CERR="empty statement before the loop"; return 1; }
  words_clean 0 "$n" || return 1
  c="${#T[@]}"
  [ "$c" -gt 0 ] || { CERR="redirect without a command before the loop"; return 1; }
  first="${T[0]}"
  if is_assign_word 0; then
    [ "$RDR" -eq 0 ] || { CERR="redirected assignment before the loop"; return 1; }
    for ((k = 0; k < c; k++)); do
      is_assign_word "$k" || { CERR="assignment mixed with a command before the loop"; return 1; }
    done
    for ((k = 0; k < c; k++)); do define_var "${T[$k]}" || return 1; done
  else
    case "$first" in
      mkdir|touch)
        k=1
        if [ "$first" = "mkdir" ] && [ "${T[1]:-}" = "-p" ]; then k=2; fi
        [ "$c" -gt "$k" ] || { CERR="$first without a path before the loop"; return 1; }
        for ((; k < c; k++)); do
          case "${T[$k]}" in -*) CERR="$first option '${T[$k]}' before the loop"; return 1 ;; esac
        done ;;
      echo|:|true) ;;
      export)
        [ "$c" -gt 1 ] || { CERR="export without an assignment before the loop"; return 1; }
        for ((k = 1; k < c; k++)); do
          is_assign_word "$k" || { CERR="export of something other than NAME=value before the loop"; return 1; }
        done
        for ((k = 1; k < c; k++)); do define_var "${T[$k]}" || return 1; done ;;
      cd)
        [ "$c" -eq 2 ] || { CERR="cd without exactly one directory before the loop"; return 1; }
        case "${T[1]}" in
          /*) ;;
          *) CERR="cd to a non-absolute path before the loop"; return 1 ;;
        esac
        [ -d "${T[1]}" ] || { CERR="cd target '${T[1]}' is not a directory"; return 1; }
        CWD_KNOWN="${T[1]}" ;;
      *) CERR="command '$first' before the loop is not on the whitelist"; return 1 ;;
    esac
  fi
  W=(); WF=(); WQB=(); WQA=()
  return 0
}

# cond_tokenize <text from the start of the shell string through the loop header>: a quote-aware pass that closes each
# statement before the loop keyword (stmt_close) and collects the header words (keyword first, then the condition, `&&`
# as a word with flag 2) in W/WF/WQB/WQA. Returns 1 (CERR set) when the text is outside the supported grammar.
cond_tokenize() {
  local s="$1" n="${#1}" i=0 c nx q="" cur="" has=0 meta=0 qb=0 qa=0 eqs=0 hdr=0 name val rest ref adv done_=0 prev
  W=(); WF=(); WQB=(); WQA=(); LOOP_KW=""; TAIL=""
  # tok_push: finish the word being read (dynamic scope: it changes this function's locals)
  tok_push() {
    [ "$has" -eq 1 ] || return 0
    if [ "$hdr" -eq 0 ] && [ "${#W[@]}" -eq 0 ] && [ "$meta" -eq 0 ] && [ "$qa" -eq 0 ]; then
      case "$cur" in until|while) hdr=1; LOOP_KW="$cur" ;; esac
    fi
    W[${#W[@]}]="$cur"; WF[${#WF[@]}]="$meta"; WQB[${#WQB[@]}]="$qb"; WQA[${#WQA[@]}]="$qa"
    cur=""; has=0; meta=0; qb=0; qa=0; eqs=0
  }
  while [ "$i" -lt "$n" ]; do
    c="${s:$i:1}"
    if [ "$q" = "$SQ" ]; then
      if [ "$c" = "$SQ" ]; then q=""; else cur="$cur$c"; fi
      i=$((i + 1)); continue
    fi
    if [ "$q" = "$DQ" ]; then
      case "$c" in
        "$DQ") q="" ; i=$((i + 1)); continue ;;
        "$BT"|'\') CERR="backtick or backslash in the shell string"; return 1 ;;
        '$') ;;
        *) cur="$cur$c"; i=$((i + 1)); continue ;;
      esac
    fi
    case "$c" in
      ' '|"$TAB") tok_push; i=$((i + 1)); continue ;;
      "$SQ") q="$SQ"; has=1; qa=1; [ "$eqs" -eq 1 ] || qb=1; i=$((i + 1)); continue ;;
      "$DQ") q="$DQ"; has=1; qa=1; [ "$eqs" -eq 1 ] || qb=1; i=$((i + 1)); continue ;;
      "$BT"|'\'|'|'|'('|')'|'{'|'}'|'<'|'*'|'?'|'#') CERR="unsupported character '$c' in the shell string"; return 1 ;;
      '~')
        prev="${cur: -1}"
        if [ "$has" -eq 0 ] || [ "$prev" = "=" ] || [ "$prev" = ":" ]; then CERR="tilde in the shell string"; return 1; fi
        cur="$cur$c"; has=1 ;;
      '&')
        if [ "${s:$((i + 1)):1}" = "&" ]; then
          tok_push
          if [ "$hdr" -eq 1 ]; then
            W[${#W[@]}]="&&"; WF[${#WF[@]}]=2; WQB[${#WQB[@]}]=0; WQA[${#WQA[@]}]=0
          else
            stmt_close || return 1
          fi
          i=$((i + 2)); continue
        fi
        cur="$cur$c"; has=1; meta=1 ;;
      '>'|'['|']') cur="$cur$c"; has=1; meta=1 ;;
      ';')
        tok_push
        if [ "$hdr" -eq 1 ]; then
          rest="${s:$((i + 1))}"
          if [[ "$rest" =~ ^[[:space:]]*do([[:space:];]|$) ]]; then done_=1; TAIL="$rest"; break; fi
          CERR="';' inside the condition"; return 1
        fi
        stmt_close || return 1
        i=$((i + 1)); continue ;;
      '$')
        nx="${s:$((i + 1)):1}"
        if [ "$nx" = "{" ]; then
          rest="${s:$((i + 2))}"
          case "$rest" in *"}"*) name="${rest%%\}*}"; adv=$(( ${#name} + 3 )) ;; *) CERR="unterminated \${...}"; return 1 ;; esac
        else
          rest="${s:$((i + 1))}"
          [[ "$rest" =~ ^([A-Za-z_][A-Za-z0-9_]*) ]] || { CERR="unsupported \$ expansion"; return 1; }
          name="${BASH_REMATCH[1]}"; adv=$(( ${#name} + 1 ))
        fi
        [[ "$name" =~ $NAME_RE ]] || { CERR="unsupported \${...} expansion"; return 1; }
        case "$DEF_NAMES" in *" $name "*) ;; *) CERR="unresolved variable \$$name"; return 1 ;; esac
        ref="AV_$name"; val="${!ref}"
        if [ "$q" != "$DQ" ]; then
          case "$val" in *[[:space:]]*|*"*"*|*"?"*|*"["*|*"]"*) CERR="unquoted \$$name would split or glob"; return 1 ;; esac
        fi
        [ "$eqs" -eq 1 ] || qb=1
        cur="$cur$val"; has=1; i=$((i + adv)); continue ;;
      '=') cur="$cur$c"; has=1; eqs=1 ;;
      *) cur="$cur$c"; has=1 ;;
    esac
    i=$((i + 1))
  done
  [ -z "$q" ] || { CERR="unterminated quote in the shell string"; return 1; }
  [ "$done_" -eq 1 ] || { CERR="no '; do' ends the loop header"; return 1; }
  [ -n "$LOOP_KW" ] || { CERR="no until or while loop header"; return 1; }
  return 0
}

# parse_clause: turn the clause in T/TQB (redirects already removed) into one CK/CA/CN entry; returns 1 (CERR set)
# outside the grammar. File tests: [ -f P ], [ -e P ], [ ! -f P ], [ ! -e P ] with an optional leading `!`; a relative P
# is resolved against CWD_KNOWN and is unparsed when the working directory is unknown. pgrep: flag clusters of f l a q
# (at least one f) and `--` before exactly one pattern. The constants true and false.
parse_clause() {
  local cnt="${#T[@]}" neg=0 off=0 c a0 a1 a2 a3 a4 k w letters hasf=0 pat path
  [ "$cnt" -gt 0 ] || { CERR="empty clause"; return 1; }
  if [ "${T[0]}" = "!" ]; then neg=1; off=1; fi
  c=$((cnt - off))
  a0="${T[$off]:-}"; a1="${T[$((off + 1))]:-}"; a2="${T[$((off + 2))]:-}"; a3="${T[$((off + 3))]:-}"; a4="${T[$((off + 4))]:-}"
  if [ "$a0" = "[" ] && [ "$c" -eq 5 ] && [ "$a1" = "!" ] && [ "$a4" = "]" ]; then
    neg=$((1 - neg)); a1="$a2"; a2="$a3"; a3="$a4"; c=4
  fi
  if [ "$a0" = "[" ] && [ "$c" -eq 4 ] && [ "$a3" = "]" ] && { [ "$a1" = "-f" ] || [ "$a1" = "-e" ]; }; then
    path="$a2"
    [ -n "$path" ] || { CERR="file test on an empty path"; return 1; }
    case "$path" in
      /*) ;;
      *)
        [ -n "$CWD_KNOWN" ] || { CERR="file test on a relative path with an unknown working directory"; return 1; }
        path="${CWD_KNOWN%/}/$path" ;;
    esac
    CK[${#CK[@]}]="file$a1"; CA[${#CA[@]}]="$path"; CN[${#CN[@]}]="$neg"
  elif [ "$a0" = "pgrep" ]; then
    k=$((off + 1))
    while [ "$k" -lt "$cnt" ]; do
      w="${T[$k]}"
      if [ "$w" = "--" ]; then k=$((k + 1)); break; fi
      case "$w" in
        -?*)
          letters="${w#-}"
          case "$letters" in *[!flaq]*) CERR="pgrep flag '$w' changes matching or is not supported"; return 1 ;; esac
          case "$letters" in *f*) hasf=1 ;; esac
          k=$((k + 1)) ;;
        *) break ;;
      esac
    done
    [ "$hasf" -eq 1 ] || { CERR="pgrep without -f matches process names, not command lines"; return 1; }
    [ $((cnt - k)) -eq 1 ] || { CERR="pgrep needs exactly one pattern"; return 1; }
    pat="${T[$k]}"
    [ -n "$pat" ] || { CERR="empty pgrep pattern"; return 1; }
    CK[${#CK[@]}]="pgrep"; CA[${#CA[@]}]="$pat"; CN[${#CN[@]}]="$neg"
  elif [ "$c" -eq 1 ] && [ "$neg" -eq 0 ] && { [ "$a0" = "true" ] || [ "$a0" = "false" ] || { [ "$a0" = ":" ] && [ "$LOOP_KW" = "while" ]; }; }; then
    [ "$a0" != ":" ] || a0="true"            # `while :` is the constant true; `until :` stays outside the grammar
    CK[${#CK[@]}]="const"; CA[${#CA[@]}]="$a0"; CN[${#CN[@]}]=0
  else
    CERR="unsupported clause '${T[0]:-}'"; return 1
  fi
  return 0
}

# cond_clauses: turn the header words W[1..] (W[0] is the keyword) into the clause arrays CK/CA/CN, one clause per `&&`
# separated run; returns 1 (CERR set) outside the grammar. A `while` condition must be a single clause and is inverted,
# so every later step reads "the condition must be true for the loop to end", as for `until`.
cond_clauses() {
  local n="${#W[@]}" start=1 end
  CK=(); CA=(); CN=()
  [ "$n" -gt 1 ] || { CERR="empty condition"; return 1; }
  while [ "$start" -le "$n" ]; do
    end="$start"
    while [ "$end" -lt "$n" ] && [ "${WF[$end]}" != "2" ]; do end=$((end + 1)); done
    [ "$end" -gt "$start" ] || { CERR="empty clause"; return 1; }
    words_clean "$start" "$end" || return 1
    parse_clause || return 1
    start=$((end + 1))
  done
  if [ "$LOOP_KW" = "while" ]; then
    [ "${#CK[@]}" -eq 1 ] || { CERR="a while condition with more than one clause is not inverted"; return 1; }
    if [ "${CK[0]}" = "const" ]; then
      if [ "${CA[0]}" = "true" ]; then CA[0]="false"; else CA[0]="true"; fi
    else
      CN[0]=$((1 - CN[0]))
    fi
  fi
  return 0
}

# descendants_of <pid>: " p1 p2 ... " (every descendant in the snapshot)
descendants_of() {
  printf '%s\n' "$SNAP" | awk -F'\t' -v root="$1" '
    { kids[$2] = kids[$2] " " $1 }
    END {
      top = 1; st[1] = root; out = " "
      while (top > 0) {
        p = st[top]; top--
        m = split(kids[p], ks, " ")
        for (i = 1; i <= m; i++) {
          if (ks[i] == p || (ks[i] in seen)) continue
          seen[ks[i]] = 1; out = out ks[i] " "; st[++top] = ks[i]
        }
      }
      print out
    }'
}

# ancestors_below_claude <pid>: " a b c " the ancestors above the pid, stopping before the first live claude process
ancestors_below_claude() {
  local p="$1" row ppid cmd out=" " i=0
  while :; do
    row="$(snap_row "$p")"; [ -n "$row" ] || break
    ppid="${row%%"$TAB"*}"
    case "$ppid" in ''|*[!0-9]*) break ;; esac
    [ "$ppid" -gt 1 ] || break
    row="$(snap_row "$ppid")"; [ -n "$row" ] || break
    cmd="${row#*"$TAB"}"
    if is_claude "$cmd"; then break; fi
    out="$out$ppid "
    p="$ppid"; i=$((i + 1)); [ "$i" -lt 64 ] || break
  done
  printf '%s' "$out"
}

# cond_parse_cmd <command line>: normalise, find the first `until`/`while`, take the shell string that holds it (the text
# after the LAST `eval ` or `-c ` word in front of it, so the harness wrapper in front is never analysed; dropping a
# prefix can only remove facts, never add one), read its statements and the loop header (cond_tokenize, stmt_close),
# and build the clauses (CK/CA/CN). Returns 1 with CERR set when the text is not parseable.
cond_parse_cmd() {
  local cmd="$1" norm m b kw pre after seg rest
  cond_unset_vars
  CWD_KNOWN=""
  norm="${cmd//"$ENC1"/$SQ}"; norm="${norm//"$ENC2"/$SQ}"
  [[ "$norm" =~ $KW_RE ]] || { CERR="no until or while keyword found"; return 1; }
  m="${BASH_REMATCH[0]}"; b="${BASH_REMATCH[1]}"; kw="${BASH_REMATCH[2]}"
  pre="${norm%%"$m"*}$b"
  after="${norm#*"$m"}"
  seg="$pre"
  rest="$pre"
  while [[ "$rest" =~ $OPENER_RE ]]; do
    m="${BASH_REMATCH[0]}"
    rest="${rest#*"$m"}"
    seg="$rest"
  done
  case "$seg" in "$SQ"*|"$DQ"*) seg="${seg#?}" ;; esac
  cond_tokenize "$seg$kw $after" || return 1
  # a second loop keyword after the header: the process may already be past the first loop, so its condition says
  # nothing about what the process waits for now
  if [[ "$TAIL" =~ $KW_RE ]]; then CERR="a second until or while follows the loop header"; return 1; fi
  cond_clauses || return 1
  return 0
}

# is_pattern_waiter <command line> <pattern>: true when the process is itself a wait loop of this project's
# scratchpads (a) that carries <pattern> as a pgrep pattern of its own parseable condition. Such a process matches
# the pattern only because it waits for the same thing; it is not the awaited process. Parsing here replaces the
# clause arrays, so the caller keeps its own copy.
is_pattern_waiter() {
  local cmd="$1" pat="$2" keep_id="$SP_ID" keep_path="$SP_PATH" ok=1 i
  has_loop_shape "$cmd" || return 1
  find_scratchpad "$cmd"
  [ -n "$SP_ID" ] || ok=0
  SP_ID="$keep_id"; SP_PATH="$keep_path"
  [ "$ok" -eq 1 ] || return 1
  cond_parse_cmd "$cmd" || return 1
  for ((i = 0; i < ${#CK[@]}; i++)); do
    if [ "${CK[$i]}" = "pgrep" ] && [ "${CA[$i]}" = "$pat" ]; then return 0; fi
  done
  return 1
}

# first_match <pattern> <excluded pids>: finds the first snapshot process whose command line matches the pattern
# and is not excluded; sets FM_HIT to its pid and FM_WAITERS to the pids of the other same-pattern wait loops that
# were skipped. Exit 0 found, 1 none, 2 the pattern is not a valid regular expression.
FM_HIT=""
FM_WAITERS=""
first_match() {
  local pat="$1" excl="$2" rpid rppid rpg rse ret rcmd rc
  FM_HIT=""; FM_WAITERS=""
  while IFS="$TAB" read -r rpid rppid rpg rse ret rcmd; do
    case "$excl" in *" $rpid "*) continue ;; esac
    [[ "$rcmd" =~ $pat ]]; rc=$?
    if [ "$rc" -eq 1 ]; then continue; fi
    [ "$rc" -eq 0 ] || return 2
    if is_pattern_waiter "$rcmd" "$pat"; then FM_WAITERS="$FM_WAITERS $rpid"; continue; fi
    FM_HIT="$rpid"; return 0
  done < <(printf '%s\n' "$SNAP")
  return 1
}

# resolve_pgrep_model: PGREP_MODEL is bsd or procps from here on. Given by --pgrep-model / JENGA_PGREP_MODEL, else measured
# once by a throw-away probe (see THE TWO PGREP MODELS): a `bash -c` whose command line carries a unique token runs
# `pgrep -f <token>`; a procps pgrep reports that shell (it skips only itself), a BSD pgrep does not (it skips its ancestors).
# Anything inconclusive (no pgrep, pgrep cannot list processes) is bsd, the model that retains more. No file, no signal.
resolve_pgrep_model() {
  local tok out
  [ -z "$PGREP_MODEL" ] || return 0
  PGREP_MODEL="bsd"
  command -v pgrep >/dev/null 2>&1 || return 0
  tok="zqpgrepprobe$$x${RANDOM}${RANDOM}"
  out="$("${BASH:-bash}" -c 'pgrep -f "$0" 2>/dev/null | grep -qx "$$" && printf procps; exit 0' "$tok" 2>/dev/null)"
  [ "$out" != "procps" ] || PGREP_MODEL="procps"
  return 0
}

# loop_keyword <command line>: until or while, the first standalone loop keyword of the command (after undoing the host
# quoting); empty when there is none.
loop_keyword() {
  local norm="$1"
  norm="${norm//"$ENC1"/$SQ}"; norm="${norm//"$ENC2"/$SQ}"
  if [[ "$norm" =~ $KW_RE ]]; then printf '%s' "${BASH_REMATCH[2]}"; fi
}

# eval_condition <pid> <command line>: sets EV_STATE (stalled|false|unparsed), EV_PATS and EV_TEXT
eval_condition() {
  local pid="$1" cmd="$2" k i n truth=1 selfproof=0 excl rc pat ev="" neg
  local PK PA PN
  EV_STATE="unparsed"; EV_PATS=""; EV_TEXT=""; EV_CONST=0
  if ! cond_parse_cmd "$cmd"; then EV_TEXT="condition not parseable: $CERR"; return 0; fi
  PK=("${CK[@]}"); PA=("${CA[@]}"); PN=("${CN[@]}")          # the sibling check in first_match reuses CK/CA/CN
  n="${#PK[@]}"
  for ((i = 0; i < n; i++)); do [ "${PK[$i]}" != "const" ] || EV_CONST=1; done

  excl="$(ancestors_below_claude "$pid")$pid $$ ${BASHPID:-$$} $(descendants_of "$pid")$(descendants_of "$$") "
  for ((i = 0; i < n; i++)); do
    k="${PK[$i]}"; pat="${PA[$i]}"; neg="${PN[$i]}"
    case "$k" in
      file-f|file-e)
        rc=1
        case "$k" in
          file-f) [ -f "$pat" ] && rc=0 ;;
          file-e) [ -e "$pat" ] && rc=0 ;;
        esac
        [ "$neg" -eq 1 ] && rc=$((1 - rc))
        if [ "$rc" -eq 0 ]; then
          if [ "$neg" -eq 1 ]; then ev="$ev; $pat does not exist"; else ev="$ev; $pat exists"; fi
        else
          truth=0
          if [ "$neg" -eq 1 ]; then ev="$ev; $pat exists (the condition needs it absent)"; else ev="$ev; $pat does not exist"; fi
        fi ;;
      pgrep)
        EV_PATS="$EV_PATS$pat$TAB"
        first_match "$pat" "$excl"; rc=$?
        if [ "$rc" -eq 2 ]; then
          EV_PATS=""; EV_TEXT="condition not parseable: '$pat' is not a valid regular expression"; return 0
        fi
        if [ "$neg" -eq 1 ]; then
          if [ "$rc" -eq 0 ]; then
            truth=0; ev="$ev; process $FM_HIT matches '$pat' (the condition needs none)"
          else
            ev="$ev; no process matches '$pat' other than the loop itself"
            if [ -n "$FM_WAITERS" ]; then ev="$ev and the wait loops of the same pattern (pid$FM_WAITERS)"; fi
            if [[ "$cmd" =~ $pat ]]; then
              # the loop's own text carries the pattern; whether that holds the loop is the pgrep model's call
              resolve_pgrep_model
              if [ -n "$FM_WAITERS" ] || [ "$PGREP_MODEL" = "procps" ]; then
                selfproof=1; ev="$ev; the loop's own command line carries the pattern (pgrep model $PGREP_MODEL)"
              else
                ev="$ev; the loop's own command line carries the pattern, but under pgrep model $PGREP_MODEL pgrep skips its own ancestors and no other wait loop of the pattern holds it, so the loop would end at its next poll"
              fi
            fi
          fi
        else
          if [ "$rc" -eq 0 ]; then ev="$ev; process $FM_HIT matches '$pat'"; else truth=0; ev="$ev; no process matches '$pat'"; fi
        fi ;;
      const)
        if [ "$pat" = "false" ]; then truth=0; ev="$ev; the condition contains false"; fi ;;
    esac
  done
  EV_TEXT="${ev#; }"
  if [ "$truth" -eq 1 ] && [ "$selfproof" -eq 1 ]; then EV_STATE="stalled"; else EV_STATE="false"; fi
  return 0
}

# --- classify ----------------------------------------------------------------------------------------------
# One `-e <spelling>/<slug>/` per recognised root spelling: a cheap pre-filter, find_scratchpad does the real match.
GREP_PFX=()
for ((_i = 0; _i < ${#SP_SPELL[@]}; _i++)); do
  GREP_PFX[${#GREP_PFX[@]}]="-e"; GREP_PFX[${#GREP_PFX[@]}]="${SP_SPELL[$_i]}/$PROJECT_SLUG/"
done
BLIND_WHY=""
CAND_LINES=""
while IFS="$TAB" read -r pid ppid pgid sess etime cmd; do
  [ -n "$pid" ] || continue
  find_scratchpad "$cmd"
  [ -n "$SP_ID" ] || continue                                                   # (a): not a scratchpad process

  age="$(parse_etime "$etime")"
  if [ -z "$age" ]; then BLIND_WHY="the age of pid $pid could not be parsed from etime '$etime'"; break; fi
  walk "$pid"
  if [ "$WALK_BROKEN" -ne 0 ]; then BLIND_WHY="the ancestry of pid $pid could not be walked"; break; fi
  if is_claude "$cmd"; then WALK_CLAUDE=1; fi          # the candidate is itself a live claude process

  classification="retained"; basis=""; reason=""; awaited=""; evidence=""
  if ! has_loop_shape "$cmd"; then
    reason="not-wait-loop-shape"                                                # (b)
  elif case "$OWN_LIST" in *" $pid "*) true ;; *) false ;; esac \
       || [ "$pgid" = "$OWN_PGID" ] \
       || { [ -n "$OWN_SESS" ] && [ "$OWN_SESS" != "0" ] && [ "$sess" = "$OWN_SESS" ]; } \
       || case "$WALK_LIST" in *" $$ "*) true ;; *) false ;; esac; then
    reason="own-session"                                                        # (c)
  else
    # (d) the invoker's own scratchpad, or no live claude process above the loop. An `until` loop is reapable by shape in
    # those two cases; a `while` loop (a monitor can look the same) is reapable only when its condition is proven
    # stalled, in every owner state (E44_S15_T02).
    own_sp=0
    if [ -n "$OWN_SP" ] && { [ "$SP_PATH" = "$OWN_SP" ] || case "$OWN_SP" in "$SP_PATH"/*) true ;; *) false ;; esac; }; then own_sp=1; fi
    kw="$(loop_keyword "$cmd")"
    need_eval=0
    if [ "$kw" != "until" ]; then
      need_eval=1                                      # while (or, defensively, anything not recognised as until)
    elif [ "$own_sp" -eq 1 ]; then
      basis="own-session"
    elif [ "$WALK_CLAUDE" -eq 0 ]; then
      basis="orphaned-aged"
    else
      need_eval=1                                      # another live session's loop: protected unless proven stalled (E44_S14_T01)
    fi
    if [ "$need_eval" -eq 1 ]; then
      eval_condition "$pid" "$cmd"
      awaited="$EV_PATS"; evidence="$EV_TEXT"
      case "$EV_STATE" in
        stalled)  basis="self-matching-wait" ;;
        unparsed) reason="condition-unparsed" ;;
        *)
          if [ "$kw" != "until" ] && [ "$EV_CONST" -eq 1 ]; then reason="not-wait-loop-shape"       # while true, while :
          elif [ "$WALK_CLAUDE" -eq 1 ] && [ "$own_sp" -eq 0 ]; then reason="live-owner"
          else reason="not-stalled"
          fi ;;
      esac
    fi
    if [ -z "$reason" ] && [ "$age" -lt "$MIN_AGE" ]; then
      reason="too-young"                                                        # (e)
    fi
    if [ -z "$reason" ]; then classification="reapable"; reason="ok"; else basis=""; fi
  fi

  CAND_LINES="${CAND_LINES}$(jq -cn --argjson pid "$pid" --arg sid "$SP_ID" --arg sp "$SP_PATH" --argjson age "$age" \
    --arg cmd "$cmd" --arg cls "$classification" --arg basis "$basis" --arg why "$reason" \
    --arg pats "$awaited" --arg ev "$evidence" \
    '{pid: $pid, session_id: $sid, scratchpad: $sp, age_seconds: $age, command: $cmd, classification: $cls,
      basis: (if $basis == "" then null else $basis end), reason: $why,
      awaited_pattern: (if $pats == "" then null else ($pats | split("\t") | map(select(. != ""))) end),
      evidence: (if $ev == "" then null else $ev end)}')
"
done < <(printf '%s\n' "$SNAP" | grep -F "${GREP_PFX[@]}")

[ -z "$BLIND_WHY" ] || blind_exit "$BLIND_WHY"

CANDIDATES="$(printf '%s' "$CAND_LINES" | jq -cs '.')" || die 3 "could not assemble the candidate list"
emit false "$CANDIDATES"
exit 0
