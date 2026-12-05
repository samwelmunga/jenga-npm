#!/usr/bin/env bats
# bats file_tags=tier:integration
#
# Coverage for the stalled-wait-loop reaping of skills/j-reap (E44_S14_T03): scratchpad-loops.sh classifies a live
# session's wait loop as `reapable` with basis `self-matching-wait` when its `until` condition can never become true
# because the only things matching the awaited `! pgrep -f P` pattern are other wait loops carrying the same pattern,
# and `reap.sh --scratchpad --reap` ends it with a marked notice and a `scratchpad_loop_stalled_reaped` event.
# tests/j-reap-scratchpad.bats (E44_S13) and tests/j-reap.bats cover the rest of j.reap and are untouched.
#
# What the fixture is. On macOS `pgrep` skips its own ancestors, so a SINGLE loop `until ! pgrep -f P` ends by itself.
# What really stalls (the three E107_S01 tester loops of 2026-12-01) is several loops that share one pattern and each
# see the others as a match. Every stalled fixture here is therefore a group of at least two, three where it mirrors the
# real case: a real matcher process carrying P is started first, the loops start while it is alive, then it is ended.
# From then on the loops hold each other. The poll interval is 5 s (the real loops use 15 s); a shorter one once lost a
# loop by itself within minutes (a transient pgrep -f read failure), so the positive assertions tolerate a loop that
# ended on its own (`already-gone`) as long as at least two loops were alive when classified and one is read back
# `terminated`.
#
# Layers:
#   1. real-process cases, written as case functions parameterised by the classifier script so the anti-vacuity probe
#      can run the very same assertions against a stub or a patched copy (rc 0 holds, 1 an assertion fails, 99 a fixture
#      problem). Every positive has a paired negative.
#   2. parser unit cases through a `ps` stub that appends synthetic rows (fake pids, a fake `claude` parent, fake matcher
#      rows) to the process-table snapshot only, so one classifier run classifies a whole table without a real process.
#   3. the anti-vacuity probe: against copies in $BATS_TEST_TMPDIR (never an edit of the real scripts) the negatives must
#      fail when the classifier is a reap-everything stub or never sees a matching process, and the positive must fail
#      when the same-pattern-sibling exclusion is removed.
#   4. E44_S15_T03 (generalised detection): the grammar rows of E44_S15_T01 (assignments anywhere, the whitelist, relative
#      paths with a known working directory, the `while` form, the pgrep flag clusters) and the `while` correction of
#      E44_S15_T02 in the same unit table; dedicated synthetic tables for the story's reproduction command line (through
#      reap.sh --scratchpad, report-only), the original E107 shape, both pgrep models (and the `auto` probe) and the
#      portable scratchpad root; real loops with a `mkdir -p`/`touch` prefix; a bash-syntax and portability check; and one
#      probe per relaxed grammar rule, per broken model, per removed exclusion.
#      The platform is an INPUT of the evaluator: the unit table pins JENGA_PGREP_MODEL=procps (a single synthetic loop
#      holds itself), the model tests pass --pgrep-model explicitly, so no verdict here depends on this machine's pgrep.
#
# Isolation and safety:
#   - The scratchpad tree is a fixture under $BATS_TEST_TMPDIR (`--scratchpad-root`). Nothing here reads or writes the
#     real scratchpad tree, and no test passes a path under it.
#   - Fixture processes are detached with a double fork and `setsid` (own process group and session, never the invoker's).
#     Fixtures start with fd 3 closed, otherwise bats waits for them forever.
#   - teardown signals only pids that a start function recorded and whose command line still carries that fixture's
#     unique tag (their whole process group). It never signals any other pid and fails the test if a tagged process is
#     still alive afterwards, whether the test passed or failed.
#   - The unit cases signal nothing: their rows are text in a stubbed `ps` answer.

bats_require_minimum_version 1.5.0

REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)"
LOOPS_REAL="$REPO_ROOT/skills/j-reap/scripts/scratchpad-loops.sh"
REAP="$REPO_ROOT/skills/j-reap/scripts/reap.sh"
PS_REAL="$(command -v ps)"
POLL=5          # poll interval of the fixture loops, seconds
SETTLE=7        # how long a stalled group is left alone after its matcher ended, so every loop polled at least once

# ---------------------------------------------------------------------------
# fixture plumbing
# ---------------------------------------------------------------------------

setup() {
  T="$(cd "$BATS_TEST_TMPDIR" && pwd -P)"
  PROJ="$T/proj"
  SPROOT="$T/sproot"
  EVENTS="$T/events.jsonl"
  FX_PIDS="$T/fixture-pids"
  mkdir -p "$PROJ" "$SPROOT"
  : > "$FX_PIDS"
  SLUG="$(printf '%s' "$PROJ" | tr '/' '-')"
  export JENGA_REAP_EVENTS_FILE="$EVENTS"
  unset JENGA_SCRATCHPAD_LOOPS_SCRIPT JENGA_REAP_CALLER BASH_ENV JENGA_SCRATCHPAD_ROOT_CANDIDATES
  # E44_S15_T02: the evaluator takes the local pgrep model as an input (bsd: a lone loop ends by itself, procps: it holds
  # itself). The parser unit table below uses single synthetic loops and must not depend on which pgrep this machine has,
  # so it pins the procps model; the model cases themselves (E44_S15_T03) pass --pgrep-model explicitly.
  export JENGA_PGREP_MODEL=procps
  LOOP_PREFIX=""
  SYN_DROP=""
}

is_alive() { # a zombie counts as gone, as in reap.sh
  local st
  st="$(ps -o stat= -p "$1" 2>/dev/null | tr -d ' ')"
  [ -n "$st" ] || return 1
  case "$st" in Z*) return 1 ;; esac
  return 0
}

wait_gone() { # wait_gone <pid> [tenths of a second]
  local i
  for i in $(seq 1 "${2:-50}"); do
    is_alive "$1" || return 0
    sleep 0.1
  done
  return 1
}

sp_path() { printf '%s/%s/%s/scratchpad' "$SPROOT" "$SLUG" "$1"; } # sp_path <session-id>

unique_tag() { printf 'stalltag%sx%s%s' "${BATS_TEST_NUMBER:-0}" "$RANDOM" "$RANDOM"; }

# start_loop <varname> <session-id> <condition> <poll> <claude|orphan>
#   Starts `cd <sp>; S=<sp>; ${LOOP_PREFIX}until <condition>; do sleep <poll>; done` as a real process, detached, and stores the loop's
#   own pid in <varname>. `claude` runs it as the child of a detached shell named `claude` (a live session); `orphan`
#   has no claude ancestor. $LOOP_PREFIX (E44_S15_T03, default empty) is text put between the assignment and `until`, for
#   example 'mkdir -p $S; touch $S/gate.rc; ', the shape the E44_S15 reproduction had. Returns 99 when the fixture itself
#   could not be started.
start_loop() {
  local _var="$1" _sid="$2" _cond="$3" _poll="$4" _kind="$5" _sp _tag _pf _script _esc _parent _pid _i
  _sp="$(sp_path "$_sid")"
  mkdir -p "$_sp"
  _tag="$(unique_tag)"
  _pf="$T/pid.$_tag"
  _script="cd $_sp; S=$_sp; ${LOOP_PREFIX:-}until $_cond; do sleep $_poll; done"
  if [ "$_kind" = "claude" ]; then
    _esc="$(printf '%s' "$_script" | sed "s/'/'\\\\''/g")"
    _parent="$T/claude-parent.$_tag.sh"
    printf '%s\n' "bash -c '$_esc' $_tag &" "echo \$! > '$_pf.child'" "wait" > "$_parent"
    # argv[0] is `claude`, so ps shows `claude <script> <tag>`: a live claude process in the loop's ancestry.
    ( perl -e 'use POSIX (); my $pf = shift; my $prog = shift;
               exit 0 if fork(); POSIX::setsid();
               open(my $f, ">", $pf) or die; print $f $$; close $f;
               exec { $prog } @ARGV or die' \
        "$_pf" "$(command -v bash)" claude "$_parent" "$_tag" ) 3>&- >/dev/null 2>&1 </dev/null
  else
    ( perl -e 'use POSIX (); my $pf = shift; exit 0 if fork(); POSIX::setsid();
               open(my $f, ">", $pf) or die; print $f $$; close $f; exec @ARGV or die' \
        "$_pf" bash -c "$_script" "$_tag" ) 3>&- >/dev/null 2>&1 </dev/null
  fi
  for _i in $(seq 1 80); do [ -s "$_pf" ] && break; sleep 0.1; done
  [ -s "$_pf" ] || { echo "fixture loop did not start" >&2; return 99; }
  _pid="$(cat "$_pf")"
  printf '%s\t%s\n' "$_pid" "$_tag" >> "$FX_PIDS"      # the group leader: the claude parent, or the loop itself
  if [ "$_kind" = "claude" ]; then
    for _i in $(seq 1 80); do [ -s "$_pf.child" ] && break; sleep 0.1; done
    [ -s "$_pf.child" ] || { echo "claude fixture child did not start" >&2; return 99; }
    _pid="$(cat "$_pf.child")"
  fi
  for _i in $(seq 1 50); do
    case "$(ps -o command= -p "$_pid" 2>/dev/null)" in *"$_sp"*) break ;; esac
    sleep 0.1
  done
  case "$(ps -o command= -p "$_pid" 2>/dev/null)" in *"$_sp"*) ;; *) echo "fixture pid $_pid lost its scratchpad command line" >&2; return 99 ;; esac
  printf -v "$_var" '%s' "$_pid"
}

# start_matcher <varname> <pattern>...: a real process (not a wait loop) whose command line carries every pattern.
# Stores the group leader's pid; stop it with stop_matcher.
start_matcher() {
  local _var="$1" _tag _pf _pid _i
  shift
  _tag="$(unique_tag)"
  _pf="$T/pid.$_tag"
  ( perl -e 'use POSIX (); my $pf = shift; exit 0 if fork(); POSIX::setsid();
             open(my $f, ">", $pf) or die; print $f $$; close $f; exec @ARGV or die' \
      "$_pf" bash -c 'sleep 300; true' "$@" "$_tag" ) 3>&- >/dev/null 2>&1 </dev/null
  for _i in $(seq 1 80); do [ -s "$_pf" ] && break; sleep 0.1; done
  [ -s "$_pf" ] || { echo "fixture matcher did not start" >&2; return 99; }
  _pid="$(cat "$_pf")"
  printf '%s\t%s\n' "$_pid" "$_tag" >> "$FX_PIDS"
  for _i in $(seq 1 50); do
    case "$(ps -o command= -p "$_pid" 2>/dev/null)" in *"$_tag"*) break ;; esac
    sleep 0.1
  done
  printf -v "$_var" '%s' "$_pid"
}

stop_matcher() { # stop_matcher <pid>: ends the matcher's process group (a fixture this test started)
  kill -s KILL -- "-$1" 2>/dev/null || true
  kill -s KILL "$1" 2>/dev/null || true
  wait_gone "$1" 50 || { echo "fixture matcher $1 did not end" >&2; return 99; }
}

kill_fixtures() {
  local pid tag cmd pg
  [ -f "$FX_PIDS" ] || return 0
  while IFS="$(printf '\t')" read -r pid tag; do
    [ -n "$pid" ] && [ -n "$tag" ] || continue
    cmd="$(ps -o command= -p "$pid" 2>/dev/null)" || cmd=""
    case "$cmd" in *"$tag"*) ;; *) continue ;; esac
    pg="$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')"
    if [ "$pg" = "$pid" ]; then kill -s KILL -- "-$pid" 2>/dev/null || true; fi
    kill -s KILL "$pid" 2>/dev/null || true
  done < "$FX_PIDS"
  return 0
}

reset_fixture() { # between cases of one test
  kill_fixtures
  : > "$FX_PIDS"
  rm -f "$EVENTS"
  unset JENGA_SCRATCHPAD_LOOPS_SCRIPT
}

teardown() {
  local pid tag left i p
  cd "$T" 2>/dev/null || cd /
  kill_fixtures
  left=""
  for i in $(seq 1 40); do
    left=""
    if [ -f "$FX_PIDS" ]; then
      while IFS="$(printf '\t')" read -r pid tag; do
        [ -n "$tag" ] || continue
        for p in $(pgrep -f "$tag" 2>/dev/null); do
          is_alive "$p" && left="$left $p"
        done
      done < "$FX_PIDS"
    fi
    [ -z "$left" ] && break
    kill_fixtures
    sleep 0.1
  done
  if [ -n "$left" ]; then
    echo "teardown: fixture process(es) still alive:$left" >&2
    return 1
  fi
  return 0
}

# reap_run <classifier-or-empty> [reap.sh args...]: `reap.sh --scratchpad --json` against the fixture tree.
reap_run() {
  local cls="$1"; shift
  rc=0
  out="$(JENGA_SCRATCHPAD_LOOPS_SCRIPT="$cls" bash "$REAP" --scratchpad --json \
    --project-dir "$PROJ" --scratchpad-root "$SPROOT" "$@" 2>/dev/null)" || rc=$?
}

# reap_text <classifier-or-empty> [reap.sh args...]: the human report, as a person (and the host session) reads it.
reap_text() {
  local cls="$1"; shift
  rc=0
  out="$(JENGA_SCRATCHPAD_LOOPS_SCRIPT="$cls" bash "$REAP" --scratchpad \
    --project-dir "$PROJ" --scratchpad-root "$SPROOT" "$@" 2>/dev/null)" || rc=$?
}

in_list() { # in_list <json> <jq array path> <pid>
  [ "$(printf '%s' "$1" | jq --argjson p "$3" "[$2[] | select(.pid == \$p)] | length")" -gt 0 ]
}

reason_in() { # reason_in <json> <pid>: the reason the pid is retained with, "" when it is not listed
  printf '%s' "$1" | jq -r --argjson p "$2" '[.retained[] | select(.pid == $p)][0].reason // ""'
}

would_field() { # would_field <json> <pid> <jq field expression>
  printf '%s' "$1" | jq -c --argjson p "$2" "[.would_reap[] | select(.pid == \$p)][0] | $3"
}

stalled_event_count() { if [ -f "$EVENTS" ]; then grep -c '"scratchpad_loop_stalled_reaped"' "$EVENTS"; else echo 0; fi; }
reap_event_count()    { if [ -f "$EVENTS" ]; then grep -c '"process_reap"' "$EVENTS"; else echo 0; fi; }

# A classifier stub that marks EVERY candidate reapable (wraps the real script read-only, rewrites its JSON).
make_reap_everything_stub() {
  local stub="$T/loops-reap-everything.sh"
  cat > "$stub" <<EOF
#!/usr/bin/env bash
out="\$(bash "$LOOPS_REAL" "\$@")"
rc=\$?
printf '%s\n' "\$out" | jq -c '.candidates |= map(.classification = "reapable" | .basis = "self-matching-wait" | .reason = "ok")'
exit \$rc
EOF
  printf '%s' "$stub"
}

# patch_loops <name> <sed expression>: a patched COPY of scratchpad-loops.sh under $T; fails unless the patch changed it.
patch_loops() {
  local copy="$T/loops-$1.sh"
  sed -E "$2" "$LOOPS_REAL" > "$copy" || return 1
  if cmp -s "$LOOPS_REAL" "$copy"; then echo "patch '$1' did not change the script" >&2; return 1; fi
  printf '%s' "$copy"
}

# write_ps_stub: a `ps` stub in $T/psstub that answers only the snapshot call (`ps -ww -axo ...`) with the real table plus
# the synthetic rows in $T/synth-rows; every other call (`ps -o stat= -p <pid>` ...) goes to the real ps. When $SYN_DROP
# (an extended regular expression) is set, real rows matching it are left out of the answer: a synthetic fixture that uses
# a pattern a REAL process on this machine also carries (the user's leftover test loops carry `zz-jenga-stuck-test`) must
# not be influenced by it. The stub never signals or starts anything.
write_ps_stub() {
  mkdir -p "$T/psstub"
  [ -f "$T/synth-rows" ] || : > "$T/synth-rows"
  cat > "$T/psstub/ps" <<EOF
#!/bin/sh
case "\$*" in
  *-axo*)
    out="\$('$PS_REAL' "\$@")" || exit \$?
    if [ -n '${SYN_DROP:-}' ]; then printf '%s\n' "\$out" | grep -v -E -e '${SYN_DROP:-}' || true; else printf '%s\n' "\$out"; fi
    cat '$T/synth-rows' ;;
  *) exec '$PS_REAL' "\$@" ;;
esac
EOF
  chmod +x "$T/psstub/ps"
}

# ---------------------------------------------------------------------------
# the stalled group
# ---------------------------------------------------------------------------

# stalled_cond <pattern> <gate: yes|no>: the loop condition of the real E107_S01 loops.
stalled_cond() { printf "[ -f \$S/gate.rc ] && ! pgrep -f '%s' >/dev/null" "$1"; }

# start_group <session-id> <pattern> <count> <settle seconds> <keep matcher: 0|1> [gate: yes|no]
# Sets GP (the loop pids), GPAT, GSID and MPID. With keep-matcher 0 the matcher is ended after the loops started and the
# group is left alone for <settle> seconds; at least two loops must still be alive after that, otherwise the fixture is
# not the stuck situation it claims to be (rc 99).
start_group() {
  local sid="$1" pat="$2" n="$3" settle="$4" keep="$5" gate="${6:-yes}" i pid sp alive
  GP=(); GPAT="$pat"; GSID="$sid"; MPID=""
  sp="$(sp_path "$sid")"
  mkdir -p "$sp"
  if [ "$gate" = "yes" ]; then : > "$sp/gate.rc"; else rm -f "$sp/gate.rc"; fi
  start_matcher MPID "$pat" || return 99
  i=0
  while [ "$i" -lt "$n" ]; do
    start_loop pid "$sid" "$(stalled_cond "$pat")" "$POLL" claude || return 99
    GP[${#GP[@]}]="$pid"
    i=$((i + 1))
  done
  if [ "$keep" -eq 0 ]; then
    stop_matcher "$MPID" || return 99
    [ "$settle" -le 0 ] || sleep "$settle"
    alive=0
    for pid in "${GP[@]}"; do is_alive "$pid" && alive=$((alive + 1)); done
    [ "$alive" -ge 2 ] || { echo "only $alive of $n fixture loops are alive after settling" >&2; return 99; }
  fi
  return 0
}

alive_pids() { # alive_pids <pid>...: the pids that are alive, space separated
  local p r=""
  for p in "$@"; do is_alive "$p" && r="$r $p"; done
  printf '%s' "${r# }"
}

# --- case: the positive, report-only -----------------------------------------------------------------------
# A stalled trio under a live claude is reapable with basis self-matching-wait; report-only ends nothing, writes no
# event and no notice.
case_stalled_report() { # <classifier>
  local cls="$1" pat live pid
  pat="stallpat${BATS_TEST_NUMBER:-0}x${RANDOM}"
  start_group sessStall "$pat" 3 "$SETTLE" 0 yes || return 99
  reap_run "$cls" --min-age 1
  [ "$rc" -eq 0 ] || { echo "case_stalled_report: reap.sh exited $rc: $out" >&2; return 99; }
  # a loop may end by itself (see the header): only loops still alive after the run were alive during it
  live="$(alive_pids "${GP[@]}")"
  [ "$(printf '%s\n' $live | grep -c .)" -ge 2 ] || { echo "fewer than two fixture loops are alive: '$live'" >&2; return 99; }
  for pid in $live; do
    in_list "$out" '.would_reap' "$pid" || { echo "stalled loop $pid is not listed as would_reap: $out" >&2; return 1; }
    [ "$(would_field "$out" "$pid" '.basis')" = '"self-matching-wait"' ] || { echo "loop $pid basis: $(would_field "$out" "$pid" '.basis')" >&2; return 1; }
    [ "$(would_field "$out" "$pid" '.awaited_pattern')" = "[\"$pat\"]" ] || { echo "loop $pid pattern: $(would_field "$out" "$pid" '.awaited_pattern')" >&2; return 1; }
    [ "$(would_field "$out" "$pid" '.evidence | type')" = '"string"' ] || { echo "loop $pid has no evidence" >&2; return 1; }
    is_alive "$pid" || { echo "report-only ended loop $pid" >&2; return 1; }
  done
  # the human report says would reap, names the basis, and carries no notice
  reap_text "$cls" --min-age 1
  [ "$rc" -eq 0 ] || { echo "case_stalled_report: human report exited $rc" >&2; return 99; }
  case "$out" in *"would reap ("*) ;; *) echo "no 'would reap' block: $out" >&2; return 1 ;; esac
  case "$out" in *"basis: self-matching-wait"*) ;; *) echo "no basis line: $out" >&2; return 1 ;; esac
  case "$out" in *STALLED-LOOP-REAPED*) echo "report-only printed a notice: $out" >&2; return 1 ;; esac
  for pid in $live; do is_alive "$pid" || { echo "a loop ended during the report-only runs: $pid" >&2; return 1; }; done
  [ ! -s "$EVENTS" ] || { echo "report-only wrote an event: $(cat "$EVENTS")" >&2; return 1; }
  return 0
}

# --- case: the positive, --reap ----------------------------------------------------------------------------
case_stalled_reap() { # <classifier>
  local cls="$1" pat live pid nterm n line lines ev
  pat="stallpat${BATS_TEST_NUMBER:-0}x${RANDOM}"
  start_group sessStall "$pat" 3 "$SETTLE" 0 yes || return 99
  live="$(alive_pids "${GP[@]}")"
  reap_text "$cls" --reap --grace 1 --min-age 1
  [ "$rc" -eq 0 ] || { echo "case_stalled_reap: reap.sh exited $rc: $out" >&2; return 99; }
  # one process_reap event; its terminated list is the authority for which loops were ended
  [ "$(reap_event_count)" -eq 1 ] || { echo "expected one process_reap event: $(cat "$EVENTS" 2>/dev/null)" >&2; return 1; }
  ev="$(grep '"process_reap"' "$EVENTS")"
  nterm="$(printf '%s' "$ev" | jq '.terminated | length')"
  [ "$nterm" -ge 1 ] || { echo "no loop was read back terminated: $out" >&2; return 1; }
  # every loop that was alive was ended (terminated, or gone by itself in the meantime), none is left
  for pid in $live; do
    wait_gone "$pid" 50 || { echo "stalled loop $pid is still alive" >&2; return 1; }
    printf '%s' "$ev" | jq -e --argjson p "$pid" '((.terminated + .already_gone) | index($p)) != null' >/dev/null \
      || { echo "loop $pid is neither terminated nor already_gone: $ev" >&2; return 1; }
  done
  # the notice: one marked line per terminated loop, with pid, session, pattern, evidence and the sentence
  lines="$(printf '%s\n' "$out" | grep -c '^STALLED-LOOP-REAPED ')" || lines=0
  [ "$lines" -eq "$nterm" ] || { echo "expected $nterm notice lines, found $lines: $out" >&2; return 1; }
  for pid in $(printf '%s' "$ev" | jq -r '.terminated[]'); do
    line="$(printf '%s\n' "$out" | grep "^STALLED-LOOP-REAPED pid=$pid ")" || { echo "no notice for pid $pid: $out" >&2; return 1; }
    case "$line" in *" session=sessStall "*) ;; *) echo "notice lacks the session: $line" >&2; return 1 ;; esac
    case "$line" in *" signal=TERM "*|*" signal=KILL "*) ;; *) echo "notice lacks the signal: $line" >&2; return 1 ;; esac
    case "$line" in *" pattern=[\"$pat\"] "*) ;; *) echo "notice lacks the pattern: $line" >&2; return 1 ;; esac
    case "$line" in *" evidence=\""*"$pat"*) ;; *) echo "notice lacks the evidence: $line" >&2; return 1 ;; esac
    case "$line" in *"ended because the condition was already true except for matching itself"*) ;; *) echo "notice lacks the sentence: $line" >&2; return 1 ;; esac
  done
  # the event: one scratchpad_loop_stalled_reaped per terminated loop, with pid, session id, pattern, evidence
  n="$(stalled_event_count)"
  [ "$n" -eq "$nterm" ] || { echo "expected $nterm scratchpad_loop_stalled_reaped events, found $n" >&2; return 1; }
  for pid in $(printf '%s' "$ev" | jq -r '.terminated[]'); do
    grep '"scratchpad_loop_stalled_reaped"' "$EVENTS" | jq -e --argjson p "$pid" --arg pat "$pat" \
      'select(.pid == $p) | .session_id == "sessStall" and .awaited_pattern == [$pat] and .agent == "j.reap"
       and (.evidence | type == "string" and contains($pat)) and (.signal == "TERM" or .signal == "KILL")
       and (.date | type == "string")' >/dev/null \
      || { echo "no well-formed scratchpad_loop_stalled_reaped event for pid $pid: $(cat "$EVENTS")" >&2; return 1; }
  done
  return 0
}

# --- paired negative: a genuinely running matching process ------------------------------------------------
# The same loops, but a real process matching P is alive: the condition is false, so the loops are a legitimate wait.
case_real_matcher() { # <classifier>
  local cls="$1" pat pid
  pat="stallpat${BATS_TEST_NUMBER:-0}x${RANDOM}"
  start_group sessMatch "$pat" 2 0 1 yes || return 99          # keep the matcher alive
  reap_run "$cls" --reap --grace 1 --min-age 1
  [ "$rc" -eq 0 ] || { echo "case_real_matcher: reap.sh exited $rc: $out" >&2; return 99; }
  for pid in "${GP[@]}"; do
    if in_list "$out" '.would_reap' "$pid"; then echo "loop $pid is listed as would_reap although a real process matches" >&2; return 1; fi
    is_alive "$pid" || { echo "loop $pid was ended although a real process matches" >&2; return 1; }
    [ "$(reason_in "$out" "$pid")" = "live-owner" ] || { echo "loop $pid reason: $(reason_in "$out" "$pid")" >&2; return 1; }
  done
  [ "$(stalled_event_count)" -eq 0 ] || { echo "a stalled event was written" >&2; return 1; }
  is_alive "$MPID" || { echo "the matcher itself was ended" >&2; return 1; }
  return 0
}

# --- paired negative: a false file test --------------------------------------------------------------------
# The same loops, no real matcher either, but gate.rc is absent: the loops wait on a file, not on a stalled pattern.
case_gate_absent() { # <classifier>
  local cls="$1" pat pid
  pat="stallpat${BATS_TEST_NUMBER:-0}x${RANDOM}"
  start_group sessGate "$pat" 2 0 0 no || return 99
  reap_run "$cls" --reap --grace 1 --min-age 1
  [ "$rc" -eq 0 ] || { echo "case_gate_absent: reap.sh exited $rc: $out" >&2; return 99; }
  for pid in "${GP[@]}"; do
    if in_list "$out" '.would_reap' "$pid"; then echo "loop $pid is listed as would_reap although gate.rc is absent" >&2; return 1; fi
    is_alive "$pid" || { echo "loop $pid was ended although gate.rc is absent" >&2; return 1; }
    [ "$(reason_in "$out" "$pid")" = "live-owner" ] || { echo "loop $pid reason: $(reason_in "$out" "$pid")" >&2; return 1; }
  done
  [ "$(stalled_event_count)" -eq 0 ] || { echo "a stalled event was written" >&2; return 1; }
  return 0
}

# --- paired negative: an unparseable condition ------------------------------------------------------------
# Two real stalled pairs hold each other exactly like the positive group, but their conditions use shell syntax the
# parser does not accept (command substitution; `||`), so neither pair may be touched.
case_unparsed() { # <classifier>
  local cls="$1" p1 p2 pid sp k
  p1="stallpat${BATS_TEST_NUMBER:-0}a${RANDOM}"
  p2="stallpat${BATS_TEST_NUMBER:-0}b${RANDOM}"
  sp="$(sp_path sessUnparsed)"
  mkdir -p "$sp"; : > "$sp/gate.rc"
  start_matcher MPID "$p1" "$p2" || return 99
  GP=()
  for k in 1 2; do
    start_loop pid sessUnparsed "[ -f \$S/gate.rc ] && ! pgrep -f \$(echo $p1) >/dev/null" "$POLL" claude || return 99
    GP[${#GP[@]}]="$pid"
  done
  for k in 3 4; do
    start_loop pid sessUnparsed "[ -f \$S/gate.rc ] && ! pgrep -f $p2 >/dev/null || [ -f \$S/never.rc ]" "$POLL" claude || return 99
    GP[${#GP[@]}]="$pid"
  done
  stop_matcher "$MPID" || return 99
  reap_run "$cls" --reap --grace 1 --min-age 1
  [ "$rc" -eq 0 ] || { echo "case_unparsed: reap.sh exited $rc: $out" >&2; return 99; }
  for pid in "${GP[@]}"; do
    if in_list "$out" '.would_reap' "$pid"; then echo "unparseable loop $pid is listed as would_reap" >&2; return 1; fi
    is_alive "$pid" || { echo "unparseable loop $pid was ended" >&2; return 1; }
    [ "$(reason_in "$out" "$pid")" = "condition-unparsed" ] || { echo "loop $pid reason: $(reason_in "$out" "$pid")" >&2; return 1; }
  done
  [ "$(stalled_event_count)" -eq 0 ] || { echo "a stalled event was written" >&2; return 1; }
  return 0
}

# --- paired negative: a young loop -------------------------------------------------------------------------
# The same stalled trio (proven stalled by evidence), but below the minimum age: retained as too-young.
case_young() { # <classifier>
  local cls="$1" pat pid
  pat="stallpat${BATS_TEST_NUMBER:-0}x${RANDOM}"
  start_group sessYoung "$pat" 3 0 0 yes || return 99
  reap_run "$cls" --reap --grace 1 --min-age 3600
  [ "$rc" -eq 0 ] || { echo "case_young: reap.sh exited $rc: $out" >&2; return 99; }
  for pid in "${GP[@]}"; do
    if in_list "$out" '.would_reap' "$pid"; then echo "young loop $pid is listed as would_reap" >&2; return 1; fi
    is_alive "$pid" || { echo "young loop $pid was ended" >&2; return 1; }
    [ "$(reason_in "$out" "$pid")" = "too-young" ] || { echo "young loop $pid reason: $(reason_in "$out" "$pid")" >&2; return 1; }
  done
  [ "$(stalled_event_count)" -eq 0 ] || { echo "a stalled event was written" >&2; return 1; }
  return 0
}

# --- paired negative: the invoker's own shell --------------------------------------------------------------
# A shell whose own command line carries the invoker's scratchpad and a stalled-looking wait-loop condition (as a quoted
# string; it never loops) and which runs reap.sh as a child. It is an ancestor of reap.sh, so it may never be reapable
# even though its text is exactly what a stalled loop looks like. Report-only: even a reap-everything stub cannot make
# this case signal anything.
case_own_loop() { # <classifier>
  local cls="$1" own sh_out outer_pid json pat
  own="$(sp_path sessOwn)"
  mkdir -p "$own"; : > "$own/gate.rc"
  pat="stallpat${BATS_TEST_NUMBER:-0}own${RANDOM}"
  sh_out="$(JENGA_SCRATCHPAD_LOOPS_SCRIPT="$cls" bash -c "printf '%s\\n' \"\$\$\"; : 'S=$own; until [ -f \$S/gate.rc ] && ! pgrep -f $pat >/dev/null; do sleep 5; done'; o=\"\$(bash '$REAP' --scratchpad --json --min-age 0 --project-dir '$PROJ' --scratchpad-root '$SPROOT' --own-scratchpad '$own' 2>/dev/null)\"; r=\$?; printf '%s\\n' \"\$o\"; exit \$r" ownshell 2>/dev/null)" || return 99
  outer_pid="$(printf '%s\n' "$sh_out" | head -n 1)"
  json="$(printf '%s\n' "$sh_out" | tail -n +2)"
  case "$outer_pid" in ''|*[!0-9]*) echo "case_own_loop: no pid line: $sh_out" >&2; return 99 ;; esac
  printf '%s' "$json" | jq -e . >/dev/null 2>&1 || { echo "case_own_loop: not JSON: $sh_out" >&2; return 99; }
  if in_list "$json" '.would_reap' "$outer_pid"; then echo "the invoker's own shell $outer_pid is listed as would_reap" >&2; return 1; fi
  [ "$(printf '%s' "$json" | jq '.would_reap | length')" -eq 0 ] || { echo "would_reap is not empty: $json" >&2; return 1; }
  return 0
}

# ---------------------------------------------------------------------------
# real-process tests
# ---------------------------------------------------------------------------

@test "a stalled trio under a live claude is reapable with basis self-matching-wait; report-only ends nothing and writes nothing" {
  case_stalled_report "$LOOPS_REAL"
}

@test "--reap ends the stalled trio, prints one marked notice per loop and appends one scratchpad_loop_stalled_reaped event per loop" {
  case_stalled_reap "$LOOPS_REAL"
}

@test "paired negative: a genuinely running process matching the pattern keeps the loops (live-owner)" {
  case_real_matcher "$LOOPS_REAL"
}

@test "paired negative: a false file test (gate.rc absent) keeps the loops" {
  case_gate_absent "$LOOPS_REAL"
}

@test "paired negative: unparseable conditions ('\$(...)' and '||') keep stalled pairs (condition-unparsed)" {
  case_unparsed "$LOOPS_REAL"
}

@test "paired negative: a young stalled trio is retained as too-young" {
  case_young "$LOOPS_REAL"
}

@test "paired negative: the invoker's own shell is never reapable even when it looks like a stalled loop" {
  case_own_loop "$LOOPS_REAL"
}

@test "an orphaned-aged loop is ended as before: no stalled notice and no stalled event" {
  local pid pat sp _i
  pat="stallpat${BATS_TEST_NUMBER:-0}x${RANDOM}"
  sp="$(sp_path sessOrphan)"
  mkdir -p "$sp"; : > "$sp/gate.rc"
  start_matcher MPID "$pat"
  # A long poll (30 s): a lone loop has no sibling to hold it and ends by itself at its next poll once the matcher is
  # gone, so it must still be asleep when reap.sh runs.
  start_loop pid sessOrphan "$(stalled_cond "$pat")" 30 orphan
  # start_loop returns as soon as the loop's command line is visible, which is before bash has run the first evaluation of
  # the `until` condition. Wait until the loop is asleep in its `sleep` child (first evaluation done, matcher seen alive),
  # otherwise a slow start evaluates the condition after the matcher is gone and the lone loop ends by itself at once.
  for _i in $(seq 1 100); do [ -n "$(pgrep -P "$pid" 2>/dev/null)" ] && break; sleep 0.1; done
  [ -n "$(pgrep -P "$pid" 2>/dev/null)" ]
  stop_matcher "$MPID"
  sleep 2   # older than the 1 s minimum age below
  is_alive "$pid"
  reap_text "" --reap --grace 1 --min-age 1
  [ "$rc" -eq 0 ]
  # ended as an orphaned-aged loop (the existing path), with neither a stalled notice nor a stalled event
  [ "$(jq --argjson p "$pid" '.terminated | index($p) != null' "$EVENTS")" = "true" ]
  [[ "$out" != *STALLED-LOOP-REAPED* ]]
  [ "$(stalled_event_count)" -eq 0 ]
  [ "$(reap_event_count)" -eq 1 ]
  wait_gone "$pid"
}

# ---------------------------------------------------------------------------
# parser unit cases: a stubbed `ps` appends synthetic rows to the snapshot; nothing real is signalled or even started
# ---------------------------------------------------------------------------

UCASES=()       # triples: name, expectation, command body (with @S@ @P@ @Q@ @I@)
UEXTRA=()       # per case: ""  matcher-q  matcher-p  sibling-same  sibling-other
ucase() { UCASES[${#UCASES[@]}]="$1"; UCASES[${#UCASES[@]}]="$2"; UCASES[${#UCASES[@]}]="$3"; UEXTRA[${#UEXTRA[@]}]="${4:-}"; }

# stalled = reapable/self-matching-wait; false = retained/live-owner; unparsed = retained/condition-unparsed
define_unit_cases() {
  UCASES=(); UEXTRA=()
  local SQ="'"
  # --- accepted grammar: each clause kind, quoting, redirects, chains, variables
  ucase "file -f, quoted pattern"          stalled "S=@S@; until [ -f \$S/gate.rc ] && ! pgrep -f '@P@' >/dev/null; do sleep 15; done"
  ucase "bare pattern"                     stalled "S=@S@; until [ -f \$S/gate.rc ] && ! pgrep -f @P@ >/dev/null; do sleep 15; done"
  ucase "double-quoted pattern"            stalled "S=@S@; until [ -f \$S/gate.rc ] && ! pgrep -f \"@P@\" >/dev/null; do sleep 15; done"
  ucase "file -e"                          stalled "S=@S@; until [ -e \$S/gate.rc ] && ! pgrep -f @P@ >/dev/null; do sleep 15; done"
  ucase "file ! -f (absent)"               stalled "S=@S@; until [ ! -f \$S/absent.rc ] && ! pgrep -f @P@ >/dev/null; do sleep 15; done"
  ucase "file ! -e (absent)"               stalled "S=@S@; until [ ! -e \$S/absent.rc ] && ! pgrep -f @P@ >/dev/null; do sleep 15; done"
  ucase "positive pgrep with a matcher"    stalled "S=@S@; until pgrep -f @Q@ >/dev/null && ! pgrep -f @P@ >/dev/null; do sleep 15; done" matcher-q
  ucase "only ! pgrep, no assignment"      stalled "cd @S@; until ! pgrep -f @P@; do sleep 15; done"
  ucase "redirect 2>/dev/null"             stalled "S=@S@; until ! pgrep -f @P@ 2>/dev/null; do sleep 15; done"
  ucase "redirect &>/dev/null"             stalled "S=@S@; until ! pgrep -f @P@ &>/dev/null; do sleep 15; done"
  ucase "redirect >/dev/null 2>&1"         stalled "S=@S@; until ! pgrep -f @P@ >/dev/null 2>&1; do sleep 15; done"
  ucase "chain of three clauses"           stalled "S=@S@; until [ -f \$S/gate.rc ] && [ ! -e \$S/absent.rc ] && ! pgrep -f @P@ >/dev/null; do sleep 15; done"
  ucase "\${S} form"                       stalled "S=@S@; until [ -f \${S}/gate.rc ] && ! pgrep -f @P@ >/dev/null; do sleep 15; done"
  ucase "double-quoted assignment"         stalled "S=\"@S@\"; until [ -f \$S/gate.rc ] && ! pgrep -f @P@ >/dev/null; do sleep 15; done"
  ucase "two assignments"                  stalled "G=gate.rc; S=@S@; until [ -f \$S/\$G ] && ! pgrep -f @P@ >/dev/null; do sleep 15; done"
  ucase "eval '...' quoting"               stalled "eval 'S=@S@; until [ -f \$S/gate.rc ] && ! pgrep -f ${SQ}\\${SQ}${SQ}@P@${SQ}\\${SQ}${SQ} >/dev/null; do sleep 15; done'"
  ucase "a sibling loop with the same pattern" stalled "S=@S@; until [ -f \$S/gate.rc ] && ! pgrep -f @P@ >/dev/null; do sleep 15; done" sibling-same
  # --- evaluated false: legitimate waits stay live-owner
  ucase "false file test"                  false   "S=@S@; until [ -f \$S/absent.rc ] && ! pgrep -f @P@ >/dev/null; do sleep 15; done"
  ucase "! -f on a present file"           false   "S=@S@; until [ ! -f \$S/gate.rc ] && ! pgrep -f @P@ >/dev/null; do sleep 15; done"
  ucase "a real process matches the pattern" false "S=@S@; until [ -f \$S/gate.rc ] && ! pgrep -f @P@ >/dev/null; do sleep 15; done" matcher-p
  ucase "positive pgrep with no process"   false   "S=@S@; until pgrep -f @Q@ >/dev/null && ! pgrep -f @P@ >/dev/null; do sleep 15; done"
  ucase "until false"                      false   "cd @S@; until false; do sleep 15; done"
  ucase "no ! pgrep clause (no self proof)" false  "S=@S@; until [ -f \$S/gate.rc ]; do sleep 15; done"
  ucase "regex that does not match its own text" false "S=@S@; until [ -f \$S/gate.rc ] && ! pgrep -f 'zqbrk[a]t@I@' >/dev/null; do sleep 15; done"
  ucase "a wait loop that does not wait on the pattern still counts" false "S=@S@; until [ -f \$S/gate.rc ] && ! pgrep -f @P@ >/dev/null; do sleep 15; done" sibling-other
  # --- rejects: condition-unparsed
  ucase "reject ||"                        unparsed "S=@S@; until [ -f \$S/gate.rc ] && ! pgrep -f @P@ || [ -f \$S/other ]; do sleep 15; done"
  ucase "reject \$(...)"                   unparsed "S=@S@; until ! pgrep -f \$(echo @P@); do sleep 15; done"
  ucase "reject backticks"                 unparsed "S=@S@; until ! pgrep -f \`echo @P@\`; do sleep 15; done"
  ucase "reject an unresolved variable"    unparsed "S=@S@; until [ -f \$S/gate.rc ] && ! pgrep -f \$NOPE@I@ >/dev/null; do sleep 15; done"
  ucase "reject an unknown command"        unparsed "S=@S@; until ls \$S >/dev/null && ! pgrep -f @P@; do sleep 15; done"
  ucase "reject an unterminated quote"     unparsed "S=@S@; until ! pgrep -f '@P@ >/dev/null; do sleep 15; done"
  ucase "reject a relative path"           unparsed "S=@S@; until [ -f gate.rc ] && ! pgrep -f @P@ >/dev/null; do sleep 15; done"
  ucase "reject a pipe"                    unparsed "S=@S@; until pgrep -f @P@ | grep x; do sleep 15; done"
  ucase "reject ; inside the condition"    unparsed "S=@S@; until [ -f \$S/gate.rc ]; ! pgrep -f @P@; do sleep 15; done"
  ucase "reject another pgrep flag"        unparsed "S=@S@; until ! pgrep -x @P@; do sleep 15; done"
  ucase "reject another test operator"     unparsed "S=@S@; until [ -d \$S ] && ! pgrep -f @P@; do sleep 15; done"
  ucase "reject an invalid regex"          unparsed "S=@S@; until [ -f \$S/gate.rc ] && ! pgrep -f 'zq(@I@' >/dev/null; do sleep 15; done"
  define_grammar_cases
}

# E44_S15_T03: the grammar of E44_S15_T01 and the `while` correction of E44_S15_T02. Extra expectation words:
#   orphaned = reapable / orphaned-aged     shape = retained / not-wait-loop-shape     notstalled = retained / not-stalled
# Extra words of the 4th column (space separated): orphan = no live claude above the loop, matcher-p = a real matching process.
# The name of every NEGATIVE row that exists only to show one grammar rule carries a tag `neg[<tag>]`; the anti-vacuity probe
# relaxes exactly that rule in a patched copy and requires every row of that tag to fail.
define_grammar_cases() {
  local LP='until [ -f $S/gate.rc ] && ! pgrep -f @P@ >/dev/null; do sleep 15; done' f fl
  # --- assignments anywhere, whitelisted commands in between, each with its paired negative
  ucase "ok: mkdir -p between the assignment and the loop"   stalled  "S=@S@; mkdir -p \$S; $LP"
  ucase "ok: mkdir without -p"                               stalled  "S=@S@; mkdir \$S/sub; $LP"
  ucase "ok: touch"                                          stalled  "S=@S@; touch \$S/gate.rc; $LP"
  ucase "ok: mkdir -p and touch (the reproduction body)"     stalled  "S=@S@; mkdir -p \$S; touch \$S/gate.rc; $LP; echo done"
  ucase "ok: echo"                                           stalled  "S=@S@; echo ready; $LP"
  ucase "ok: :"                                              stalled  "S=@S@; :; $LP"
  ucase "ok: true"                                           stalled  "S=@S@; true; $LP"
  ucase "ok: export NAME=value"                              stalled  "export S=@S@; $LP"
  ucase "ok: export between assignments"                     stalled  "S=@S@; export G=gate.rc; until [ -f \$S/\$G ] && ! pgrep -f @P@ >/dev/null; do sleep 15; done"
  ucase "ok: an assignment after a whitelisted command"      stalled  "mkdir -p @S@; S=@S@; $LP"
  ucase "ok: && between the statements"                      stalled  "S=@S@ && mkdir -p \$S && $LP"
  ucase "ok: redirects on whitelisted commands"              stalled  "S=@S@; mkdir -p \$S >/dev/null 2>&1; touch \$S/gate.rc 2>/dev/null; $LP"
  ucase "ok: a trailing echo after the loop"                 stalled  "S=@S@; $LP; echo done"
  ucase "neg[wl]: ls before the loop"                        unparsed "S=@S@; ls \$S; $LP"
  ucase "neg[wl]: rm before the loop"                        unparsed "S=@S@; rm -f \$S/x; $LP"
  ucase "neg[wl]: sleep before the loop"                     unparsed "S=@S@; sleep 1; $LP"
  ucase "neg[wl]: source before the loop"                    unparsed "S=@S@; source /dev/null; $LP"
  ucase "neg: eval before the loop"                          unparsed "S=@S@; eval \"true\"; $LP"
  ucase "neg[opt]: mkdir -m"                                 unparsed "S=@S@; mkdir -m 700 \$S; $LP"
  ucase "neg[opt]: touch -t"                                 unparsed "S=@S@; touch -t 202001010000 \$S/x; $LP"
  ucase "neg: mkdir without a path"                          unparsed "S=@S@; mkdir; $LP"
  ucase "neg: export of a name without a value"              unparsed "S=@S@; export S; $LP"
  ucase "neg: command substitution in an assignment"        unparsed "S=\$(echo @S@); $LP"
  ucase "neg: backticks in an assignment"                    unparsed "S=\`echo @S@\`; $LP"
  ucase "neg: command substitution in a mkdir path"          unparsed "S=@S@; mkdir -p \$(echo x); $LP"
  ucase "neg[redir]: a redirected assignment"                unparsed "S=@S@ >/dev/null; $LP"
  ucase "neg[redir]: a redirected assignment (2>/dev/null)"  unparsed "S=@S@ 2>/dev/null; $LP"
  ucase "neg: a redirect to a real file"                     unparsed "S=@S@; echo x > \$S/out; $LP"
  ucase "neg[mixed]: an assignment in front of a command"    unparsed "S=@S@; A=1 true; $LP"
  ucase "neg: an assignment in front of mkdir"               unparsed "S=@S@; A=1 mkdir -p \$S; $LP"
  ucase "neg: a tilde in an assignment"                      unparsed "S=~/zq@I@; $LP; echo @S@"
  ucase "neg[loop2]: a second loop after the header"         unparsed "S=@S@; $LP; until false; do sleep 1; done"
  ucase "neg[loop2]: a while loop after the header"          unparsed "S=@S@; $LP; while true; do sleep 1; done"
  # --- a relative file path only with a known working directory
  ucase "ok: an absolute cd, then a relative path"           stalled  "cd @S@; until [ -f gate.rc ] && ! pgrep -f @P@ >/dev/null; do sleep 15; done"
  ucase "ok: an absolute cd, then a relative ! -e path"      stalled  "cd @S@; until [ ! -e absent.rc ] && ! pgrep -f @P@ >/dev/null; do sleep 15; done"
  ucase "ok: an absolute cd after the assignment"            stalled  "S=@S@; cd \$S; until [ -f gate.rc ] && ! pgrep -f @P@ >/dev/null; do sleep 15; done"
  ucase "ok: an absolute cd, a relative path that is absent" false    "cd @S@; until [ -f absent.rc ] && ! pgrep -f @P@ >/dev/null; do sleep 15; done"
  ucase "neg[rel]: a relative path, no cd"                   unparsed "S=@S@; until [ -f gate.rc ] && ! pgrep -f @P@ >/dev/null; do sleep 15; done"
  ucase "neg[rel]: a relative ! -e path, no cd"              unparsed "S=@S@; until [ ! -e absent.rc ] && ! pgrep -f @P@ >/dev/null; do sleep 15; done"
  ucase "neg[cd]: cd to a relative directory, then a relative path" unparsed "cd .; until [ -f gate.rc ] && ! pgrep -f @P@ >/dev/null; do sleep 15; done; echo @S@"
  ucase "neg[cd]: cd .., then a relative path"               unparsed "cd ..; until [ -f gate.rc ] && ! pgrep -f @P@ >/dev/null; do sleep 15; done; echo @S@"
  ucase "neg: cd without a directory"                        unparsed "cd; until [ -f gate.rc ] && ! pgrep -f @P@ >/dev/null; do sleep 15; done; echo @S@"
  ucase "neg[cdmissing]: cd to an absolute directory that does not exist" unparsed "cd /nonexistent-zq@I@; until [ -f gate.rc ] && ! pgrep -f @P@ >/dev/null; do sleep 15; done; echo @S@"
  # --- the while form (inverse of until) and its single clause
  ucase "ok: while pgrep -f P"                               stalled  "S=@S@; while pgrep -f @P@; do sleep 15; done"
  ucase "ok: while pgrep -f P with redirects"                stalled  "S=@S@; while pgrep -f @P@ >/dev/null 2>&1; do sleep 15; done"
  ucase "ok: while pgrep -f P with a real matching process"  false    "S=@S@; while pgrep -f @P@; do sleep 15; done" matcher-p
  ucase "ok: while [ ! -f F ] is parsed"                     false    "S=@S@; while [ ! -f \$S/absent.rc ]; do sleep 15; done"
  ucase "ok: while ! [ -f F ] is parsed"                     false    "S=@S@; while ! [ -f \$S/gate.rc ]; do sleep 15; done"
  ucase "neg[while]: while A && B (file test and pgrep)"     unparsed "S=@S@; while [ -f \$S/gate.rc ] && pgrep -f @P@; do sleep 15; done"
  ucase "neg[while]: while A && B (two file tests)"          unparsed "S=@S@; while [ -f \$S/gate.rc ] && [ ! -e \$S/absent.rc ]; do sleep 15; done"
  ucase "neg: while with a command substitution"             unparsed "S=@S@; while pgrep -f \$(echo @P@); do sleep 15; done"
  # --- the `while` correction: a while loop is reapable only when proven stalled, in every owner state
  ucase "while: orphaned aged while true is not a wait loop"   shape  "S=@S@; while true; do sleep 15; done" orphan
  ucase "while: orphaned aged while : is not a wait loop"      shape  "S=@S@; while :; do sleep 15; done" orphan
  ucase "while: orphaned aged while false is not a wait loop"  shape  "S=@S@; while false; do sleep 15; done" orphan
  ucase "while: while true under a live claude is not a wait loop" shape "S=@S@; while true; do sleep 15; done"
  ucase "while: while : under a live claude is not a wait loop"    shape "S=@S@; while :; do sleep 15; done"
  ucase "while: orphaned while pgrep -f P, real matcher: not-stalled" notstalled "S=@S@; while pgrep -f @P@; do sleep 15; done" "orphan matcher-p"
  ucase "while: orphaned while pgrep -f P, nothing matches: stalled" stalled "S=@S@; while pgrep -f @P@; do sleep 15; done" orphan
  ucase "while: orphaned while [ ! -f absent ] is parsed, not stalled" notstalled "S=@S@; while [ ! -f \$S/absent.rc ]; do sleep 15; done" orphan
  ucase "neg[while]: orphaned while A && B is unparsed"        unparsed "S=@S@; while [ -f \$S/gate.rc ] && pgrep -f @P@; do sleep 15; done" orphan
  ucase "while: orphaned while with a command substitution is unparsed" unparsed "S=@S@; while pgrep -f \$(echo @P@); do sleep 15; done" orphan
  ucase "until twin: orphaned until false keeps orphaned-aged"        orphaned "S=@S@; until false; do sleep 15; done" orphan
  ucase "until twin: orphaned until true keeps orphaned-aged"         orphaned "S=@S@; until true; do sleep 15; done" orphan
  ucase "until twin: orphaned until ! pgrep, real matcher, keeps orphaned-aged" orphaned "S=@S@; until ! pgrep -f @P@; do sleep 15; done" "orphan matcher-p"
  ucase "until twin: orphaned until with a command substitution keeps orphaned-aged" orphaned "S=@S@; until \$(echo x); do sleep 15; done" orphan
  # --- pgrep flags: each accepted form with its refusals
  for f in "-f" "-fl" "-lf" "-fa" "-af" "-fq" "-qf" "-q -f" "-f -q" "-f -l" "-f --" "-fq --"; do
    ucase "ok: pgrep $f"                                     stalled  "S=@S@; until [ -f \$S/gate.rc ] && ! pgrep $f @P@ >/dev/null; do sleep 15; done"
  done
  ucase "ok: pgrep -f with 2>/dev/null"                      stalled  "S=@S@; until [ -f \$S/gate.rc ] && ! pgrep -f @P@ 2>/dev/null; do sleep 15; done"
  ucase "ok: pgrep -f with >/dev/null"                       stalled  "S=@S@; until [ -f \$S/gate.rc ] && ! pgrep -f @P@ >/dev/null; do sleep 15; done"
  for f in "-q" "-l" "-a" "-la" "-lq" "-aq"; do
    ucase "neg[noF]: pgrep $f without -f"                    unparsed "S=@S@; until [ -f \$S/gate.rc ] && ! pgrep $f @P@ >/dev/null; do sleep 15; done"
  done
  ucase "neg[noF]: pgrep with no flag"                       unparsed "S=@S@; until [ -f \$S/gate.rc ] && ! pgrep @P@ >/dev/null; do sleep 15; done"
  for fl in x u U n o P g s t G i v; do
    ucase "neg[flags]: pgrep -f -$fl"                        unparsed "S=@S@; until [ -f \$S/gate.rc ] && ! pgrep -f -$fl @P@ >/dev/null; do sleep 15; done"
    ucase "neg[flags]: pgrep -f$fl"                          unparsed "S=@S@; until [ -f \$S/gate.rc ] && ! pgrep -f$fl @P@ >/dev/null; do sleep 15; done"
  done
  ucase "neg: a pgrep flag after the pattern"                unparsed "S=@S@; until [ -f \$S/gate.rc ] && ! pgrep -f @P@ -x >/dev/null; do sleep 15; done"
  ucase "neg: two pgrep patterns"                            unparsed "S=@S@; until [ -f \$S/gate.rc ] && ! pgrep -f @P@ other >/dev/null; do sleep 15; done"
}

# run_unit_table <classifier>: one classifier run over all unit cases; fills RES (one jq-able JSON object per line) and
# NCASES. Returns 99 when the run itself failed.
SYNTH_BASE=700000
run_unit_table() {
  local cls="$1" i n=0 name expect body sp sid pat qpat pid claude_pid extra rows="" stubdir out_json
  define_unit_cases
  mkdir -p "$T/psstub"
  : > "$T/synth-rows"
  i=0
  while [ "$i" -lt "${#UCASES[@]}" ]; do
    name="${UCASES[$i]}"; expect="${UCASES[$((i + 1))]}"; body="${UCASES[$((i + 2))]}"
    extra="${UEXTRA[$n]}"
    sid="u$n"; sp="$(sp_path "$sid")"; mkdir -p "$sp"; : > "$sp/gate.rc"
    pat="zqpat${n}x"; qpat="zqmatch${n}x"
    body="${body//@S@/$sp}"; body="${body//@P@/$pat}"; body="${body//@Q@/$qpat}"; body="${body//@I@/$n}"
    claude_pid=$((SYNTH_BASE + n * 10)); pid=$((claude_pid + 1))
    # `extra` is a space separated list of words: orphan (no live claude above the loop), matcher-q, matcher-p,
    # sibling-same, sibling-other
    case " $extra " in
      *" orphan "*) printf '%7d %7d %7d %7d %12s %s\n' "$pid" 1 "$pid" 0 "05:00:00" "bash -c $body unit$n" >> "$T/synth-rows" ;;
      *)
        printf '%7d %7d %7d %7d %12s %s\n' "$claude_pid" 1 "$claude_pid" 0 "05:00:00" "claude" >> "$T/synth-rows"
        printf '%7d %7d %7d %7d %12s %s\n' "$pid" "$claude_pid" "$claude_pid" 0 "05:00:00" "bash -c $body unit$n" >> "$T/synth-rows" ;;
    esac
    case " $extra " in *" matcher-q "*)
      printf '%7d %7d %7d %7d %12s %s\n' $((claude_pid + 2)) 1 $((claude_pid + 2)) 0 "05:00:00" "sleep 300 $qpat" >> "$T/synth-rows" ;; esac
    case " $extra " in *" matcher-p "*)
      printf '%7d %7d %7d %7d %12s %s\n' $((claude_pid + 2)) 1 $((claude_pid + 2)) 0 "05:00:00" "sleep 300 $pat" >> "$T/synth-rows" ;; esac
    case " $extra " in *" sibling-same "*)
      printf '%7d %7d %7d %7d %12s %s\n' $((claude_pid + 2)) "$claude_pid" "$claude_pid" 0 "05:00:00" "bash -c ${body} sibling$n" >> "$T/synth-rows" ;; esac
    case " $extra " in *" sibling-other "*)
      printf '%7d %7d %7d %7d %12s %s\n' $((claude_pid + 2)) "$claude_pid" "$claude_pid" 0 "05:00:00" \
        "bash -c S=$sp; until [ -f \$S/never.rc ]; do sleep 15; done; echo $pat sibling$n" >> "$T/synth-rows" ;; esac
    n=$((n + 1)); i=$((i + 3))
  done
  NCASES="$n"
  write_ps_stub
  RC=0
  out_json="$(PATH="$T/psstub:$PATH" bash "$cls" --project-dir "$PROJ" --scratchpad-root "$SPROOT" --min-age 1 2>"$T/unit.err")" || RC=$?
  [ "$RC" -eq 0 ] || { echo "classifier exited $RC: $(cat "$T/unit.err")" >&2; return 99; }
  UNIT_JSON="$out_json"
  return 0
}

# check_unit_table: compares every case with its expectation. Prints one line per mismatch; returns the mismatch count.
check_unit_table() {
  local i=0 n=0 name expect pid claude_pid bad=0 cls rsn basis pats ev pat
  while [ "$i" -lt "${#UCASES[@]}" ]; do
    name="${UCASES[$i]}"; expect="${UCASES[$((i + 1))]}"
    claude_pid=$((SYNTH_BASE + n * 10)); pid=$((claude_pid + 1)); pat="zqpat${n}x"
    row="$(printf '%s' "$UNIT_JSON" | jq -c --argjson p "$pid" '[.candidates[] | select(.pid == $p)][0] // {}')"
    cls="$(printf '%s' "$row" | jq -r '.classification // "missing"')"
    rsn="$(printf '%s' "$row" | jq -r '.reason // ""')"
    basis="$(printf '%s' "$row" | jq -r '.basis // "null"')"
    ev="$(printf '%s' "$row" | jq -r '.evidence // ""')"
    pats="$(printf '%s' "$row" | jq -c '.awaited_pattern')"
    case "$expect" in
      stalled)  { [ "$cls" = "reapable" ] && [ "$basis" = "self-matching-wait" ] && [ "$rsn" = "ok" ] \
                  && [ "$ev" != "" ] && case "$pats" in *"$pat"*) true ;; *) false ;; esac; } \
                || { echo "unit case '$name': expected stalled, got $cls/$basis/$rsn pats=$pats ev=$ev" >&2; bad=$((bad + 1)); } ;;
      false)    { [ "$cls" = "retained" ] && [ "$rsn" = "live-owner" ] && [ "$basis" = "null" ]; } \
                || { echo "unit case '$name': expected live-owner, got $cls/$basis/$rsn ev=$ev" >&2; bad=$((bad + 1)); } ;;
      unparsed) { [ "$cls" = "retained" ] && [ "$rsn" = "condition-unparsed" ] && [ "$basis" = "null" ] \
                  && case "$ev" in *"not parseable"*) true ;; *) false ;; esac; } \
                || { echo "unit case '$name': expected condition-unparsed, got $cls/$basis/$rsn ev=$ev" >&2; bad=$((bad + 1)); } ;;
      # E44_S15_T02 `while` correction and the orphaned until twin
      orphaned) { [ "$cls" = "reapable" ] && [ "$basis" = "orphaned-aged" ] && [ "$rsn" = "ok" ]; } \
                || { echo "unit case '$name': expected orphaned-aged, got $cls/$basis/$rsn ev=$ev" >&2; bad=$((bad + 1)); } ;;
      shape)    { [ "$cls" = "retained" ] && [ "$rsn" = "not-wait-loop-shape" ] && [ "$basis" = "null" ]; } \
                || { echo "unit case '$name': expected not-wait-loop-shape, got $cls/$basis/$rsn ev=$ev" >&2; bad=$((bad + 1)); } ;;
      notstalled) { [ "$cls" = "retained" ] && [ "$rsn" = "not-stalled" ] && [ "$basis" = "null" ]; } \
                || { echo "unit case '$name': expected not-stalled, got $cls/$basis/$rsn ev=$ev" >&2; bad=$((bad + 1)); } ;;
    esac
    n=$((n + 1)); i=$((i + 3))
  done
  return "$bad"
}

@test "parser unit cases: every accepted clause kind, chain, variable form and quoting is evaluated; stalled loops are reapable" {
  run_unit_table "$LOOPS_REAL"
  local bad=0
  check_unit_table || bad=$?
  [ "$NCASES" -ge 30 ]
  [ "$bad" -eq 0 ]
}

@test "parser unit cases: every reject is condition-unparsed with no pattern and no basis, and no unit case is missing from the output" {
  run_unit_table "$LOOPS_REAL"
  # every synthetic loop is a candidate: 1 per case plus the sibling rows
  [ "$(printf '%s' "$UNIT_JSON" | jq '[.candidates[] | select(.pid >= 700000)] | length')" -ge "$NCASES" ]
  # the unparsed rows carry no awaited pattern
  [ "$(printf '%s' "$UNIT_JSON" | jq '[.candidates[] | select(.reason == "condition-unparsed" and .awaited_pattern != null)] | length')" -eq 0 ]
  # and nothing unparseable is reapable
  [ "$(printf '%s' "$UNIT_JSON" | jq '[.candidates[] | select(.reason == "condition-unparsed" and .classification == "reapable")] | length')" -eq 0 ]
  [ "$(printf '%s' "$UNIT_JSON" | jq '[.candidates[] | select(.reason == "condition-unparsed")] | length')" -ge 12 ]
}

@test "parser unit cases: the classifier is deterministic and writes no file" {
  local before after
  run_unit_table "$LOOPS_REAL"
  # the table builder wrote its own files (synth-rows, psstub/ps, unit.err, the gate.rc files); a second classifier run
  # must change nothing further and give the same candidates
  before="$(find "$T" -type f | wc -l | tr -d ' ')"
  PATH="$T/psstub:$PATH" bash "$LOOPS_REAL" --project-dir "$PROJ" --scratchpad-root "$SPROOT" --min-age 1 >"$T/second.json" 2>/dev/null
  after="$(find "$T" -type f | grep -v '/second.json$' | wc -l | tr -d ' ')"
  [ "$before" = "$after" ]
  [ "$(jq -c '.candidates' "$T/second.json")" = "$(printf '%s' "$UNIT_JSON" | jq -c '.candidates')" ]
}

# ---------------------------------------------------------------------------
# E44_S15_T03: dedicated synthetic fixtures (the `ps` stub appends rows to the snapshot; nothing real is started or signalled)
# ---------------------------------------------------------------------------
# One table per question: the reproduction command line of the story, the original E107 shape, the two pgrep models, the
# portable scratchpad root. Verdicts are read as `reapable:<basis>` or `retained:<reason>`.

SYN_BASE=800000
SYN_N=0
EXP=()                       # expectation rows "label|pid|expected for the first column|expected for the second column"

syn_reset() { SYN_N=0; : > "$T/synth-rows"; EXP=(); SYN_ROOT_FLAG=(--scratchpad-root "$SPROOT"); }
syn_pid() { printf -v "$1" '%s' $((SYN_BASE + SYN_N * 10)); SYN_N=$((SYN_N + 1)); }   # syn_pid <var>: a fresh fake pid
syn_row() { printf '%7d %7d %7d %7d %12s %s\n' "$1" "$2" "$3" 0 "${5:-05:00:00}" "$4" >> "$T/synth-rows"; } # pid ppid pgid command [etime]
syn_claude() { local _cl; syn_pid _cl; syn_row "$_cl" 1 "$_cl" claude; printf -v "$1" '%s' "$_cl"; }   # syn_claude <var>: a live claude
syn_loop() { # syn_loop <var> <parent pid, 1 = no live claude above it> <command line>
  local _lp
  syn_pid _lp
  if [ "$2" = "1" ]; then syn_row "$_lp" 1 "$_lp" "$3"; else syn_row "$_lp" "$2" "$2" "$3"; fi
  printf -v "$1" '%s' "$_lp"
}
syn_matcher() { local _mp; syn_pid _mp; syn_row "$_mp" 1 "$_mp" "sleep 300 $1"; }                          # a real process that carries <text>
syn_sp() { mkdir -p "$(sp_path "$1")"; : > "$(sp_path "$1")/gate.rc"; sp_path "$1"; }              # a session scratchpad with gate.rc
exp_add() { EXP[${#EXP[@]}]="$1|$2|$3|${4:-$3}"; }                                                  # label pid expected [expected for column 2]

# syn_run <classifier> [args]: scratchpad-loops.sh over the real table plus the synthetic rows. Fills SJ, SRC; 99 on a failed run.
syn_run() {
  local cls="$1"; shift
  write_ps_stub
  SRC=0
  SJ="$(PATH="$T/psstub:$PATH" bash "$cls" --project-dir "$PROJ" ${SYN_ROOT_FLAG[@]+"${SYN_ROOT_FLAG[@]}"} --min-age 1 "$@" 2>"$T/syn.err")" || SRC=$?
  [ "$SRC" -eq 0 ] || { echo "classifier exited $SRC: $(cat "$T/syn.err")" >&2; return 99; }
}
# syn_reap [args]: the same through reap.sh --scratchpad --json (report-only). $SYN_CLS names a classifier ("" = the real one),
# $SYN_MODEL the pgrep model (JENGA_PGREP_MODEL).
syn_reap() {
  write_ps_stub
  SRC=0
  SJ="$(env JENGA_PGREP_MODEL="${SYN_MODEL:-procps}" JENGA_SCRATCHPAD_LOOPS_SCRIPT="${SYN_CLS:-}" PATH="$T/psstub:$PATH" \
        bash "$REAP" --scratchpad --json --project-dir "$PROJ" --scratchpad-root "$SPROOT" --min-age 1 "$@" 2>"$T/syn.err")" || SRC=$?
  [ "$SRC" -eq 0 ] || { echo "reap.sh exited $SRC: $(cat "$T/syn.err")" >&2; return 99; }
}
syn_verdict() { # syn_verdict <pid>: from a scratchpad-loops.sh answer in SJ
  printf '%s' "$SJ" | jq -r --argjson p "$1" '[.candidates[] | select(.pid == $p)][0]
    | if . == null then "absent" elif .classification == "reapable" then "reapable:" + .basis else "retained:" + .reason end'
}
syn_reap_verdict() { # syn_reap_verdict <pid>: from a reap.sh --json answer in SJ
  printf '%s' "$SJ" | jq -r --argjson p "$1" '([.would_reap[] | select(.pid == $p)][0]) as $w | ([.retained[] | select(.pid == $p)][0]) as $r
    | if $w != null then "reapable:" + $w.basis elif $r != null then "retained:" + $r.reason else "absent" end'
}
# exp_check <reap|cls> <column 1|2>: compares every EXP row with the verdict; prints one line per mismatch, returns the count
exp_check() {
  local e label pid exp1 exp2 want got bad=0
  for e in ${EXP[@]+"${EXP[@]}"}; do
    IFS='|' read -r label pid exp1 exp2 <<EOF
$e
EOF
    if [ "$2" = "1" ]; then want="$exp1"; else want="$exp2"; fi
    if [ "$1" = "reap" ]; then got="$(syn_reap_verdict "$pid")"; else got="$(syn_verdict "$pid")"; fi
    [ "$got" = "$want" ] || { echo "$label: expected $want, got $got" >&2; bad=$((bad + 1)); }
  done
  return "$bad"
}

# --- the reproduction command line of the story (Context), verbatim apart from the scratchpad path and the user's names ----
SQ="'"
repro_cmd() { # repro_cmd <scratchpad> <pattern>
  local enc="${SQ}\"${SQ}\"${SQ}"          # '"'"'  how the harness writes a quote inside the eval string
  printf '%s' "/bin/zsh -c source /Users/someone/.claude/shell-snapshots/snapshot-zsh-1764600000000-zq1abc.sh 2>/dev/null || true && setopt NO_EXTENDED_GLOB NO_BARE_GLOB_QUAL 2>/dev/null || true && { \\builtin unalias -- ${SQ}which${SQ}; \\builtin unset -f -- ${SQ}which${SQ}; } >/dev/null 2>&1 || true && { \\builtin unalias -- ${SQ}unsetenv${SQ}; \\builtin unset -f -- ${SQ}unsetenv${SQ}; } >/dev/null 2>&1 || true && eval ${SQ}S=$1; mkdir -p \$S; touch \$S/gate.rc; until [ -f \$S/gate.rc ] && ! pgrep -f ${enc}$2${enc} >/dev/null; do sleep 15; done; echo done${SQ} < /dev/null && pwd -P >| /tmp/claude-4663-cwd"
}
# the original E107 shape: the assignment directly in front of `until`, a pattern with a space in it
e107_cmd() { printf '%s' "bash -c S=$1; until [ -f \$S/gate.rc ] && ! pgrep -f ${SQ}$2${SQ} >/dev/null; do sleep 15; done"; }

# build_regression_table <repro|e107> <0|1>: three stalled loops of one session under a live claude (the stuck trio), and with
# 1 a real process that carries the awaited pattern. The expectations are the same under both pgrep models.
build_regression_table() {
  local shape="$1" matcher="$2" sp pat c l k cmd
  syn_reset
  SYN_DROP=""
  if [ "$shape" = "repro" ]; then
    pat="zz-jenga-stuck-test"
    # the user's three leftover test loops carry exactly this pattern in the REAL table: leave real rows that carry it out
    SYN_DROP="$pat"
    sp="$(syn_sp regrepro)"
  else
    pat="bats tests/zzcfgdesc-regression"
    sp="$(syn_sp regE107)/E107_S01_tester"
    mkdir -p "$sp"; : > "$sp/gate.rc"
  fi
  syn_claude c
  for k in 1 2 3; do
    if [ "$shape" = "repro" ]; then cmd="$(repro_cmd "$sp" "$pat")"; else cmd="$(e107_cmd "$sp" "$pat")"; fi
    syn_loop l "$c" "$cmd"
    if [ "$matcher" = "1" ]; then exp_add "$shape trio loop $k with a real matching process" "$l" "retained:live-owner"
    else exp_add "$shape trio loop $k" "$l" "reapable:self-matching-wait"; fi
  done
  if [ "$matcher" = "1" ]; then syn_matcher "bash -c sleep 240; true $pat"; fi
}

# check_regression <classifier or empty> [models]: report-only reap.sh --scratchpad over both shapes, with and without a real
# matcher, under each pgrep model. Returns the mismatch count (99: a run failed).
check_regression() {
  local cls="$1" models="${2:-bsd procps}" model shape mt bad=0 b
  for model in $models; do
    for shape in repro e107; do
      for mt in 0 1; do
        build_regression_table "$shape" "$mt"
        SYN_CLS="$cls" SYN_MODEL="$model" syn_reap || return 99
        b=0; exp_check reap 1 || b=$?
        bad=$((bad + b))
      done
    done
  done
  SYN_DROP=""
  return "$bad"
}

@test "regression: the reproduction command line of the story (zsh -c, eval, mkdir -p, touch, until) is reapable with basis self-matching-wait, report-only, under both pgrep models" {
  local model sp
  for model in bsd procps; do
    build_regression_table repro 0
    SYN_MODEL="$model" syn_reap
    [ "$SRC" -eq 0 ]
    exp_check reap 1
    # report-only: it says would reap, names the pattern and the basis, and the three loops are the only candidates of the project
    [ "$(printf '%s' "$SJ" | jq '.would_reap | length')" -eq 3 ]
    [ "$(printf '%s' "$SJ" | jq -r '[.would_reap[].awaited_pattern[0]] | unique | join(",")')" = "zz-jenga-stuck-test" ]
    [ "$(printf '%s' "$SJ" | jq -r '[.would_reap[].basis] | unique | join(",")')" = "self-matching-wait" ]
    [ "$(printf '%s' "$SJ" | jq -r '.retained | length')" -eq 0 ]
    # nothing was ended and no event was written (the pids are synthetic; report-only signals nothing by definition)
    [ ! -s "$EVENTS" ]
  done
  sp="$(sp_path regrepro)"
  [ -f "$sp/gate.rc" ]
}

@test "regression, paired negative: with a real process carrying zz-jenga-stuck-test the same three loops are retained as live-owner under both models" {
  local model
  for model in bsd procps; do
    build_regression_table repro 1
    SYN_MODEL="$model" syn_reap
    exp_check reap 1
    [ "$(printf '%s' "$SJ" | jq '.would_reap | length')" -eq 0 ]
  done
}

@test "the original E107 shape (assignment directly in front of until, a multi-word quoted pattern): three loops reapable, retained with a real matcher" {
  local model
  for model in bsd procps; do
    build_regression_table e107 0
    SYN_MODEL="$model" syn_reap
    exp_check reap 1
    [ "$(printf '%s' "$SJ" | jq '.would_reap | length')" -eq 3 ]
    build_regression_table e107 1
    SYN_MODEL="$model" syn_reap
    exp_check reap 1
    [ "$(printf '%s' "$SJ" | jq '.would_reap | length')" -eq 0 ]
  done
}

@test "anti-vacuity probe: the pre-fix scratchpad-loops.sh (8d0239e79^1) fails the reproduction, and a matcher-blind classifier fails the negative" {
  local old copy bad=0
  old="$T/loops-prefix.sh"
  if ! git -C "$REPO_ROOT" show '8d0239e79^1:skills/j-reap/scripts/scratchpad-loops.sh' > "$old" 2>/dev/null || [ ! -s "$old" ]; then
    skip "the pre-fix script is not in this checkout's history"
  fi
  # the old script is the user's reported bug: the trio is not reaped
  check_regression "$old" bsd || bad=$?
  [ "$bad" -gt 0 ]
  [ "$bad" -ne 99 ]
  # a classifier that never sees a matching process keeps no loop alive: the with-matcher rows fail
  copy="$(patch_loops sees-no-matcher-regression 's/^    \[\[ "\$rcmd" =~ \$pat \]\]; rc=\$\?$/    rc=1/')"
  bad=0
  check_regression "$copy" bsd || bad=$?
  [ "$bad" -gt 0 ]
  [ "$bad" -ne 99 ]
}

# --- the two pgrep models ---------------------------------------------------------------------------------------
# One table, run once per model. Columns: procps, bsd.
build_model_table() {
  local c l sp pat
  syn_reset
  loopcmd() { printf '%s' "bash -c S=$1; until [ -f \$S/gate.rc ] && ! pgrep -f ${SQ}$2${SQ} >/dev/null; do sleep 15; done $3"; }
  # a lone loop: stalled under procps (its own shell holds it), ends by itself under bsd
  syn_claude c; sp="$(syn_sp mmalone)"; syn_loop l "$c" "$(loopcmd "$sp" zqalpha mmalone)"
  exp_add "lone loop" "$l" "reapable:self-matching-wait" "retained:live-owner"
  # a pair of loops of one pattern: they hold each other under both models
  syn_claude c; sp="$(syn_sp mmbpair)"
  syn_loop l "$c" "$(loopcmd "$sp" zqbravo mmbpair1)"; exp_add "pair, loop 1" "$l" "reapable:self-matching-wait"
  syn_loop l "$c" "$(loopcmd "$sp" zqbravo mmbpair2)"; exp_add "pair, loop 2" "$l" "reapable:self-matching-wait"
  # a lone loop with a real matching process: false under both models
  syn_claude c; sp="$(syn_sp mmccharlie)"; syn_loop l "$c" "$(loopcmd "$sp" zqcharlie mmccharlie)"
  syn_matcher "bash -c sleep 240 zqcharlie"
  exp_add "lone loop, real matcher" "$l" "retained:live-owner"
  # a pair with a real matching process: false under both models
  syn_claude c; sp="$(syn_sp mmddelta)"
  syn_loop l "$c" "$(loopcmd "$sp" zqdelta mmddelta1)"; exp_add "pair, real matcher, loop 1" "$l" "retained:live-owner"
  syn_loop l "$c" "$(loopcmd "$sp" zqdelta mmddelta2)"; exp_add "pair, real matcher, loop 2" "$l" "retained:live-owner"
  syn_matcher "bash -c sleep 240 zqdelta"
  # a lone while loop (live session): the same difference as the lone until loop
  syn_claude c; sp="$(syn_sp mmewhile)"
  syn_loop l "$c" "bash -c S=$sp; while pgrep -f zqecho; do sleep 15; done mmewhile"
  exp_add "lone while loop" "$l" "reapable:self-matching-wait" "retained:live-owner"
  # a lone ORPHANED until loop: reapable by shape under both models (a lone loop under bsd is not always retained)
  sp="$(syn_sp mmforphan)"; syn_loop l 1 "$(loopcmd "$sp" zqfoxtrot mmforphan)"
  exp_add "lone orphaned until loop" "$l" "reapable:orphaned-aged"
  # a lone ORPHANED while loop: proven stalled under procps, not stalled under bsd
  sp="$(syn_sp mmgorphan)"; syn_loop l 1 "bash -c S=$sp; while pgrep -f zqgolf; do sleep 15; done mmgorphan"
  exp_add "lone orphaned while loop" "$l" "reapable:self-matching-wait" "retained:not-stalled"
}

# check_model_matrix <classifier>: one run per model; returns the mismatch count (99: a run failed)
check_model_matrix() {
  local m col bad=0 b
  build_model_table
  for m in procps bsd; do
    if [ "$m" = "procps" ]; then col=1; else col=2; fi
    syn_run "$1" --pgrep-model "$m" || return 99
    [ "$(printf '%s' "$SJ" | jq -r '.pgrep_model')" = "$m" ] || { echo "pgrep_model is not $m: $(printf '%s' "$SJ" | jq -c '.pgrep_model')" >&2; bad=$((bad + 1)); }
    b=0; exp_check cls "$col" || b=$?
    bad=$((bad + b))
  done
  return "$bad"
}

@test "pgrep models: a lone loop is reapable under procps and retained under bsd; a pair is reapable under both; a real matching process makes both retained" {
  local bad=0
  check_model_matrix "$LOOPS_REAL" || bad=$?
  [ "$bad" -eq 0 ]
}

@test "pgrep models: under bsd the retained lone loop says why in its evidence, under procps the evidence names the model" {
  local lone
  build_model_table
  lone="$(echo "${EXP[0]}" | cut -d'|' -f2)"
  syn_run "$LOOPS_REAL" --pgrep-model bsd
  [[ "$(printf '%s' "$SJ" | jq -r --argjson p "$lone" '.candidates[] | select(.pid == $p) | .evidence')" == *"would end at its next poll"* ]]
  syn_run "$LOOPS_REAL" --pgrep-model procps
  [[ "$(printf '%s' "$SJ" | jq -r --argjson p "$lone" '.candidates[] | select(.pid == $p) | .evidence')" == *"pgrep model procps"* ]]
}

@test "pgrep models: JENGA_PGREP_MODEL is read, --pgrep-model overrides it, an unknown model is a usage error (exit 2)" {
  local lone rc
  build_model_table
  lone="$(echo "${EXP[0]}" | cut -d'|' -f2)"
  write_ps_stub
  # the environment alone
  SJ="$(JENGA_PGREP_MODEL=bsd PATH="$T/psstub:$PATH" bash "$LOOPS_REAL" --project-dir "$PROJ" --scratchpad-root "$SPROOT" --min-age 1 2>/dev/null)"
  [ "$(printf '%s' "$SJ" | jq -r '.pgrep_model')" = "bsd" ]
  [ "$(syn_verdict "$lone")" = "retained:live-owner" ]
  # the flag wins over the environment
  SJ="$(JENGA_PGREP_MODEL=bsd PATH="$T/psstub:$PATH" bash "$LOOPS_REAL" --project-dir "$PROJ" --scratchpad-root "$SPROOT" --min-age 1 --pgrep-model procps 2>/dev/null)"
  [ "$(printf '%s' "$SJ" | jq -r '.pgrep_model')" = "procps" ]
  [ "$(syn_verdict "$lone")" = "reapable:self-matching-wait" ]
  # an unknown model, from either source
  rc=0; JENGA_PGREP_MODEL=bsd bash "$LOOPS_REAL" --project-dir "$PROJ" --scratchpad-root "$SPROOT" --pgrep-model linux >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ]
  rc=0; JENGA_PGREP_MODEL=linux bash "$LOOPS_REAL" --project-dir "$PROJ" --scratchpad-root "$SPROOT" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 2 ]
  # reap.sh reads the model from the environment only and hands the same value to both of its classifier runs
  SYN_CLS="" SYN_MODEL=bsd syn_reap
  [ "$(syn_reap_verdict "$lone")" = "retained:live-owner" ]
  SYN_CLS="" SYN_MODEL=procps syn_reap
  [ "$(syn_reap_verdict "$lone")" = "reapable:self-matching-wait" ]
}

@test "pgrep models: auto measures the local pgrep (a pgrep that reports its parent shell is procps, anything else is bsd) and never reads uname" {
  local lone sd
  build_model_table
  lone="$(echo "${EXP[0]}" | cut -d'|' -f2)"
  write_ps_stub
  sd="$T/psstub"
  : > "$T/uname.log"
  printf '%s\n' '#!/bin/sh' "echo called >> '$T/uname.log'" 'echo Linux' > "$sd/uname"
  chmod +x "$sd/uname"
  unset JENGA_PGREP_MODEL
  # a procps-like pgrep: it reports the shell that started it
  printf '%s\n' '#!/bin/sh' 'echo "$PPID"' > "$sd/pgrep"; chmod +x "$sd/pgrep"
  SJ="$(PATH="$sd:$PATH" bash "$LOOPS_REAL" --project-dir "$PROJ" --scratchpad-root "$SPROOT" --min-age 1 2>/dev/null)"
  [ "$(printf '%s' "$SJ" | jq -r '.pgrep_model')" = "procps" ]
  [ "$(syn_verdict "$lone")" = "reapable:self-matching-wait" ]
  # a bsd-like pgrep (skips its ancestors): reports nothing
  printf '%s\n' '#!/bin/sh' 'exit 1' > "$sd/pgrep"
  SJ="$(PATH="$sd:$PATH" bash "$LOOPS_REAL" --project-dir "$PROJ" --scratchpad-root "$SPROOT" --min-age 1 2>/dev/null)"
  [ "$(printf '%s' "$SJ" | jq -r '.pgrep_model')" = "bsd" ]
  [ "$(syn_verdict "$lone")" = "retained:live-owner" ]
  # an inconclusive probe (pgrep cannot list processes) falls back to bsd, the model that retains more
  printf '%s\n' '#!/bin/sh' 'echo "pgrep: cannot get process list" >&2' 'exit 3' > "$sd/pgrep"
  SJ="$(PATH="$sd:$PATH" bash "$LOOPS_REAL" --project-dir "$PROJ" --scratchpad-root "$SPROOT" --min-age 1 2>/dev/null)"
  [ "$(printf '%s' "$SJ" | jq -r '.pgrep_model')" = "bsd" ]
  [ "$(syn_verdict "$lone")" = "retained:live-owner" ]
  # the platform name was never asked: no run called uname, and the script's own code does not mention it
  [ ! -s "$T/uname.log" ]
  [ "$(grep -v '^[[:space:]]*#' "$LOOPS_REAL" | grep -c 'uname')" -eq 0 ]
  # a table with no loop to evaluate needs no model: pgrep_model is null and the probe never ran
  syn_reset
  SJ="$(PATH="$sd:$PATH" bash "$LOOPS_REAL" --project-dir "$PROJ" --scratchpad-root "$SPROOT" --min-age 1 2>/dev/null)"
  [ "$(printf '%s' "$SJ" | jq -r '.pgrep_model')" = "null" ]
}

# --- the portable scratchpad root ------------------------------------------------------------------------------
# A symlink stands in for /tmp -> /private/tmp: one directory reached through two spellings. Nothing here names the real
# scratchpad tree; the candidate seam JENGA_SCRATCHPAD_ROOT_CANDIDATES (colon separated) replaces the three built-in candidates.

@test "portable root: two spellings of one directory are both found, scanned once, and reported with one canonical path" {
  local a b c link real
  syn_reset
  mkdir -p "$T/rr/real/claude-4242" "$T/rr/other/claude-4242"
  ln -s "$T/rr/real" "$T/rr/link"
  link="$T/rr/link/claude-4242"; real="$T/rr/real/claude-4242"
  syn_claude c
  syn_loop a "$c" "bash -c S=$link/$SLUG/sessA/scratchpad; until false; do sleep 15; done tagA"
  syn_loop b "$c" "bash -c S=$real/$SLUG/sessB/scratchpad; until false; do sleep 15; done tagB"
  export JENGA_SCRATCHPAD_ROOT_CANDIDATES="$link:$real"
  SYN_ROOT_FLAG=()
  syn_run "$LOOPS_REAL"
  # both loops are found, whichever spelling their command line uses
  [ "$(syn_verdict "$a")" = "retained:live-owner" ]
  [ "$(syn_verdict "$b")" = "retained:live-owner" ]
  # scanned once, and both report the first spelling of the directory
  [ "$(printf '%s' "$SJ" | jq -c '.scratchpad_roots')" = "[\"$link\"]" ]
  [ "$(printf '%s' "$SJ" | jq -r '.scratchpad_root')" = "$link" ]
  [ "$(printf '%s' "$SJ" | jq -r --argjson p "$a" '.candidates[] | select(.pid == $p) | .scratchpad')" = "$link/$SLUG/sessA/scratchpad" ]
  [ "$(printf '%s' "$SJ" | jq -r --argjson p "$b" '.candidates[] | select(.pid == $p) | .scratchpad')" = "$link/$SLUG/sessB/scratchpad" ]
}

@test "portable root, paired negatives: a spelling that is not a candidate, another directory, and a path inside a longer path are not found" {
  local a b c d link real
  syn_reset
  mkdir -p "$T/rr/real/claude-4242" "$T/rr/other/claude-4242"
  ln -s "$T/rr/real" "$T/rr/link"
  link="$T/rr/link/claude-4242"; real="$T/rr/real/claude-4242"
  syn_claude c
  syn_loop a "$c" "bash -c S=$link/$SLUG/sessA/scratchpad; until false; do sleep 15; done tagA"      # the symlinked spelling
  syn_loop b "$c" "bash -c S=$real/$SLUG/sessB/scratchpad; until false; do sleep 15; done tagB"      # the resolved spelling
  syn_loop d "$c" "bash -c S=$T/rr/other/claude-4242/$SLUG/sessD/scratchpad; until false; do sleep 15; done tagD"   # another root
  syn_loop c "$c" "bash -c S=/opt$real/$SLUG/sessC/scratchpad; until false; do sleep 15; done tagC"                  # inside a longer path
  # only the resolved spelling is a candidate: its loop is found, the other spelling's loop is not named by it
  export JENGA_SCRATCHPAD_ROOT_CANDIDATES="$real"
  SYN_ROOT_FLAG=()
  syn_run "$LOOPS_REAL"
  [ "$(syn_verdict "$b")" = "retained:live-owner" ]
  [ "$(syn_verdict "$a")" = "absent" ]
  [ "$(syn_verdict "$d")" = "absent" ]
  [ "$(syn_verdict "$c")" = "absent" ]
  # and the directory that does not exist is not scanned at all: an empty root list
  export JENGA_SCRATCHPAD_ROOT_CANDIDATES="$T/rr/missing"
  syn_run "$LOOPS_REAL"
  [ "$(printf '%s' "$SJ" | jq -c '.scratchpad_roots')" = "[]" ]
  [ "$(printf '%s' "$SJ" | jq '.candidates | length')" -eq 0 ]
}

@test "portable root: the TMPDIR candidate claude-<uid> is scanned (trailing slash trimmed); without TMPDIR its loop is not found" {
  local a c uid
  uid="$(id -u)"
  syn_reset
  mkdir -p "$T/tmpd/claude-$uid"
  syn_claude c
  syn_loop a "$c" "bash -c S=$T/tmpd/claude-$uid/$SLUG/sessT/scratchpad; until false; do sleep 15; done tagT"
  unset JENGA_SCRATCHPAD_ROOT_CANDIDATES
  SYN_ROOT_FLAG=()
  export TMPDIR="$T/tmpd/"
  syn_run "$LOOPS_REAL"
  [ "$(syn_verdict "$a")" = "retained:live-owner" ]
  [ "$(printf '%s' "$SJ" | jq -r --arg r "$T/tmpd/claude-$uid" '.scratchpad_roots | index($r) != null')" = "true" ]
  [ "$(printf '%s' "$SJ" | jq -r '[.scratchpad_roots[] | select(test("//"))] | length')" -eq 0 ]
  unset TMPDIR
  syn_run "$LOOPS_REAL"
  [ "$(syn_verdict "$a")" = "absent" ]
  [ "$(printf '%s' "$SJ" | jq -r --arg r "$T/tmpd/claude-$uid" '.scratchpad_roots | index($r) == null')" = "true" ]
}

@test "portable root: --scratchpad-root replaces the candidate list (an override), and a root that does not exist finds nothing" {
  local a o c uid
  uid="$(id -u)"
  syn_reset
  mkdir -p "$T/tmpd/claude-$uid" "$T/ov"
  syn_claude c
  syn_loop a "$c" "bash -c S=$T/tmpd/claude-$uid/$SLUG/sessT/scratchpad; until false; do sleep 15; done tagT"
  syn_loop o "$c" "bash -c S=$T/ov/$SLUG/sessO/scratchpad; until false; do sleep 15; done tagO"
  unset JENGA_SCRATCHPAD_ROOT_CANDIDATES
  export TMPDIR="$T/tmpd/"
  SYN_ROOT_FLAG=(--scratchpad-root "$T/ov")
  syn_run "$LOOPS_REAL"
  [ "$(syn_verdict "$o")" = "retained:live-owner" ]
  [ "$(syn_verdict "$a")" = "absent" ]
  [ "$(printf '%s' "$SJ" | jq -c '.scratchpad_roots')" = "[\"$T/ov\"]" ]
  SYN_ROOT_FLAG=(--scratchpad-root "$T/nonexistent-root")
  syn_run "$LOOPS_REAL"
  [ "$(printf '%s' "$SJ" | jq -c '.scratchpad_roots')" = "[]" ]
  [ "$(printf '%s' "$SJ" | jq '.candidates | length')" -eq 0 ]
}

@test "portable root: --own-scratchpad is canonicalised, so a host that spells the root differently still names the invoker's own loop" {
  local a c link real
  syn_reset
  mkdir -p "$T/rr/real/claude-4242"
  ln -s "$T/rr/real" "$T/rr/link"
  link="$T/rr/link/claude-4242"; real="$T/rr/real/claude-4242"
  syn_claude c
  syn_loop a "$c" "bash -c S=$link/$SLUG/sessO/scratchpad; until false; do sleep 15; done tagO"
  export JENGA_SCRATCHPAD_ROOT_CANDIDATES="$link:$real"
  SYN_ROOT_FLAG=()
  # the same session named through the other spelling: the invoker's own loop (its own to end)
  syn_run "$LOOPS_REAL" --own-scratchpad "$real/$SLUG/sessO/scratchpad"
  [ "$(syn_verdict "$a")" = "reapable:own-session" ]
  # another session's scratchpad: the loop is a live session's, protected
  syn_run "$LOOPS_REAL" --own-scratchpad "$real/$SLUG/sessOther/scratchpad"
  [ "$(syn_verdict "$a")" = "retained:live-owner" ]
}

@test "portable root: the built-in candidate list is the private tmp, the tmp and the TMPDIR directory of claude-<uid>, in that order" {
  # the order is part of the contract (the primary root is the first that exists); read it from the script, never from a real tree
  grep -q 'ROOT_CANDIDATES\[0\]="/private/tmp/claude-\$OWN_UID"' "$LOOPS_REAL"
  grep -q 'ROOT_CANDIDATES\[1\]="/tmp/claude-\$OWN_UID"' "$LOOPS_REAL"
  grep -q 'ROOT_CANDIDATES\[2\]="$(trim_slash "$TMPDIR")/claude-\$OWN_UID"' "$LOOPS_REAL"
}

# ---------------------------------------------------------------------------
# E44_S15_T03: real processes whose command line carries a `mkdir -p` / `touch` prefix (the shape of the story's reproduction)
# ---------------------------------------------------------------------------
# The same case functions as above, with $LOOP_PREFIX between the assignment and `until`: the loops are real, detached, under a
# fake live `claude`, with a matcher started first and ended after the loops started (see the header of this file).

@test "real loops with a mkdir/touch prefix: a stalled trio is reapable (self-matching-wait); report-only ends nothing and writes nothing" {
  LOOP_PREFIX='mkdir -p $S; touch $S/gate.rc; '
  case_stalled_report "$LOOPS_REAL"
}

@test "real loops with a mkdir/touch prefix: --reap ends the stalled trio, one STALLED-LOOP-REAPED notice and one scratchpad_loop_stalled_reaped event per loop" {
  LOOP_PREFIX='mkdir -p $S; touch $S/gate.rc; '
  case_stalled_reap "$LOOPS_REAL"
}

@test "real loops with a mkdir/touch prefix, paired negative: a genuinely running matching process keeps them (live-owner), nothing is ended" {
  LOOP_PREFIX='mkdir -p $S; touch $S/gate.rc; '
  case_real_matcher "$LOOPS_REAL"
}

# ---------------------------------------------------------------------------
# E44_S15_T03: bash syntax and portability of both scripts
# ---------------------------------------------------------------------------

@test "both scripts pass bash -n (also under the system bash) and use no construct only one userland knows" {
  local f hits
  for f in "$LOOPS_REAL" "$REAP"; do
    bash -n "$f"
    if [ -x /bin/bash ]; then /bin/bash -n "$f"; fi
    # code lines only (full-line comments dropped): no readlink -f, mapfile/readarray, ${var,,} / ${var^^}, associative
    # arrays, sed -i, GNU date -d / stat -c, grep -P, xargs -r, long ps options
    hits="$(grep -v '^[[:space:]]*#' "$f" | grep -nE '(^|[^A-Za-z_-])(readlink -f|mapfile|readarray)|\$\{[A-Za-z_][A-Za-z0-9_]*(,,|\^\^)|(declare|local|typeset) -A |sed -i|date -d|stat -c|grep -[A-Za-z]*P|xargs -r|ps --' || true)"
    [ -z "$hits" ] || { echo "$f: $hits" >&2; false; }
  done
}

# ---------------------------------------------------------------------------
# anti-vacuity probe (story DoD): the cases above fail when their guard is removed
# ---------------------------------------------------------------------------
# The standalone tests above are the controls: each case function passes against the real classifier there. Here the
# same functions run against a broken classifier and must fail BY ASSERTION (rc 1); rc 99 would be a fixture problem and
# rc 0 a vacuous case.

probe_expect_assertion_failure() { # <case function> <classifier> <label>
  local c="$1" cls="$2" label="$3" prc=0
  "$c" "$cls" || prc=$?
  reset_fixture
  if [ "$prc" -eq 0 ]; then echo "probe ($label): $c STILL PASSES: its assertions are vacuous" >&2; return 1; fi
  if [ "$prc" -ne 1 ]; then echo "probe ($label): $c failed with rc=$prc (a fixture problem, not an assertion)" >&2; return 1; fi
  return 0
}

@test "anti-vacuity probe: every negative case fails against a classifier that marks everything reapable" {
  local before after stub c
  before="$(cksum < "$LOOPS_REAL")"
  stub="$(make_reap_everything_stub)"
  [[ "$stub" == "$T"/* ]]
  for c in case_real_matcher case_gate_absent case_unparsed case_young case_own_loop; do
    probe_expect_assertion_failure "$c" "$stub" "reap-everything stub"
  done
  after="$(cksum < "$LOOPS_REAL")"
  [ "$before" = "$after" ]
}

@test "anti-vacuity probe: with the same-pattern-sibling exclusion removed the stalled trio is no longer reapable" {
  local before after copy
  before="$(cksum < "$LOOPS_REAL")"
  # is_pattern_waiter never says yes: the loops now count each other as the awaited process, exactly the mutual hold.
  copy="$(patch_loops no-sibling-exclusion 's/^  has_loop_shape "\$cmd" \|\| return 1$/  return 1/')"
  [[ "$copy" == "$T"/* ]]
  probe_expect_assertion_failure case_stalled_report "$copy" "sibling exclusion removed"
  after="$(cksum < "$LOOPS_REAL")"
  [ "$before" = "$after" ]
}

@test "anti-vacuity probe: a classifier that never sees a matching process reaps a legitimate wait, and the negative catches it" {
  local before after copy
  before="$(cksum < "$LOOPS_REAL")"
  # first_match: every snapshot row is treated as not matching, so a real matcher can no longer keep a loop alive.
  copy="$(patch_loops sees-no-matcher 's/^    \[\[ "\$rcmd" =~ \$pat \]\]; rc=\$\?$/    rc=1/')"
  [[ "$copy" == "$T"/* ]]
  probe_expect_assertion_failure case_real_matcher "$copy" "matching process not seen"
  after="$(cksum < "$LOOPS_REAL")"
  [ "$before" = "$after" ]
}

@test "anti-vacuity probe: the unit table fails against a reap-everything stub (the reject and false cases are not vacuous)" {
  local stub bad=0
  stub="$(make_reap_everything_stub)"
  run_unit_table "$stub"
  check_unit_table 2>/dev/null || bad=$?
  # every false and unparsed expectation must mismatch under the stub
  [ "$bad" -ge 20 ]
}

# --- E44_S15_T03: probes for the new code paths ---------------------------------------------------------------------

# tag_rows <tag>: how many unit rows carry the tag `neg[<tag>]` in their name
tag_rows() { local i=0 n=0; while [ "$i" -lt "${#UCASES[@]}" ]; do case "${UCASES[$i]}" in "neg[$1]"*) n=$((n + 1)) ;; esac; i=$((i + 3)); done; echo "$n"; }

@test "anti-vacuity probe: every non-positive unit row (reject, live-owner, shape, not-stalled) fails against a classifier that marks everything reapable" {
  local stub i=0 name expect missing=""
  stub="$(make_reap_everything_stub)"
  run_unit_table "$stub"
  check_unit_table 2>"$T/mm.stub" || true
  while [ "$i" -lt "${#UCASES[@]}" ]; do
    name="${UCASES[$i]}"; expect="${UCASES[$((i + 1))]}"
    case "$expect" in
      unparsed|false|shape|notstalled) grep -qF "unit case '$name'" "$T/mm.stub" || missing="$missing [$name]" ;;
    esac
    i=$((i + 3))
  done
  [ -z "$missing" ] || { echo "rows that did not fail against the reap-everything stub:$missing" >&2; false; }
}

# One patched copy per grammar rule (a sed expression per line, "tag|expression"): relaxing exactly that rule must make
# every row tagged neg[<tag>] fail. The patches never touch the real script; patch_loops refuses a patch that changed nothing.
GRAMMAR_PROBES='wl|s/^([[:space:]]*)\*\) CERR="command [^"]*"; return 1 ;;$/\1*) ;;/
opt|s/case "\$\{T\[\$k\]\}" in -\*\) CERR="[^"]*"; return 1 ;; esac/:/
cd|s/^([[:space:]]*)\*\) CERR="cd to a non-absolute path before the loop"; return 1 ;;$/\1*) ;;/
cdmissing|s/^([[:space:]]*)\[ -d "\$\{T\[1\]\}" \] \|\| \{ CERR="[^"]*"; return 1; \}$/\1:/
rel|s/^([[:space:]]*)\[ -n "\$CWD_KNOWN" \] \|\| \{ CERR="[^"]*"; return 1; \}$/\1:/
loop2|s/^([[:space:]]*)if \[\[ "\$TAIL" =~ \$KW_RE \]\]; then CERR="[^"]*"; return 1; fi$/\1:/
redir|s/^([[:space:]]*)\[ "\$RDR" -eq 0 \] \|\| \{ CERR="redirected assignment[^"]*"; return 1; \}$/\1:/
mixed|s/^([[:space:]]*)is_assign_word "\$k" \|\| \{ CERR="assignment mixed[^"]*"; return 1; \}$/\1:/
while|s/^([[:space:]]*)\[ "\$\{#CK\[@\]\}" -eq 1 \] \|\| \{ CERR="[^"]*"; return 1; \}$/\1:/
noF|s/^([[:space:]]*)\[ "\$hasf" -eq 1 \] \|\| \{ CERR="[^"]*"; return 1; \}$/\1:/
flags|s/^([[:space:]]*)case "\$letters" in \*\[!flaq\]\*\) CERR="[^"]*"; return 1 ;; esac$/\1:/'

@test "anti-vacuity probe: relaxing any one grammar rule makes its paired negative rows fail (whitelist, option, cd, missing cd, relative path, second loop, redirect, mixed, while, -f, flags)" {
  local before after tag expr copy want got line probe_lines
  before="$(cksum < "$LOOPS_REAL")"
  IFS=$'\n' read -d '' -r -a probe_lines <<< "$GRAMMAR_PROBES" || true
  for line in "${probe_lines[@]}"; do
    tag="${line%%|*}"; expr="${line#*|}"
    [ -n "$tag" ] || continue
    copy="$(patch_loops "relax-$tag" "$expr")"
    [[ "$copy" == "$T"/* ]]
    run_unit_table "$copy"
    check_unit_table 2>"$T/mm.$tag" || true
    want="$(tag_rows "$tag")"
    got="$(grep -cF "unit case 'neg[$tag]" "$T/mm.$tag" || true)"
    [ "$want" -ge 1 ] || { echo "no unit row is tagged neg[$tag]" >&2; false; }
    [ "$got" -eq "$want" ] || { echo "relaxing '$tag': $got of $want neg[$tag] rows failed (they must all fail)" >&2; cat "$T/mm.$tag" >&2; false; }
  done
  after="$(cksum < "$LOOPS_REAL")"
  [ "$before" = "$after" ]
}

@test "anti-vacuity probe: a bsd model that behaves like procps, a procps model that behaves like bsd, and a matcher-blind classifier all fail the model matrix" {
  local before after copy bad
  before="$(cksum < "$LOOPS_REAL")"
  bad=0; check_model_matrix "$LOOPS_REAL" || bad=$?
  [ "$bad" -eq 0 ]                                             # the control: the real classifier passes
  copy="$(patch_loops bsd-as-procps 's/if \[ -n "\$FM_WAITERS" \] \|\| \[ "\$PGREP_MODEL" = "procps" \]; then/if true; then/')"
  bad=0; check_model_matrix "$copy" 2>/dev/null || bad=$?
  [ "$bad" -gt 0 ]; [ "$bad" -ne 99 ]
  copy="$(patch_loops procps-as-bsd 's/\[ "\$PGREP_MODEL" = "procps" \]; then/false; then/')"
  bad=0; check_model_matrix "$copy" 2>/dev/null || bad=$?
  [ "$bad" -gt 0 ]; [ "$bad" -ne 99 ]
  copy="$(patch_loops sees-no-matcher-models 's/^    \[\[ "\$rcmd" =~ \$pat \]\]; rc=\$\?$/    rc=1/')"
  bad=0; check_model_matrix "$copy" 2>/dev/null || bad=$?
  [ "$bad" -gt 0 ]; [ "$bad" -ne 99 ]
  after="$(cksum < "$LOOPS_REAL")"
  [ "$before" = "$after" ]
}

@test "anti-vacuity probe: with the own-session exclusion removed the invoker's own loop becomes reapable, and the negative catches it" {
  local before after copy
  before="$(cksum < "$LOOPS_REAL")"
  copy="$T/loops-no-own-session.sh"
  sed -E -e 's/^OWN_LIST=.*$/OWN_LIST=" "/' \
         -e 's/\|\| \[ "\$pgid" = "\$OWN_PGID" \] \\$/|| false \\/' \
         -e 's/\|\| \{ \[ -n "\$OWN_SESS" \].*; \} \\$/|| false \\/' \
         -e 's/\|\| case "\$WALK_LIST" in \*" \$\$ "\*\) true ;; \*\) false ;; esac; then/|| false; then/' \
         "$LOOPS_REAL" > "$copy"
  [ "$(diff "$LOOPS_REAL" "$copy" | grep -c '^>')" -eq 4 ]
  probe_expect_assertion_failure case_own_loop "$copy" "own-session exclusion removed"
  after="$(cksum < "$LOOPS_REAL")"
  [ "$before" = "$after" ]
}

# ---------------------------------------------------------------------------
# the suite never touches the real tree
# ---------------------------------------------------------------------------

@test "the suite never names the real scratchpad tree" {
  [[ "$SPROOT" == "$T"/* ]]
  [[ "$(sp_path x)" != /private/tmp/claude-* ]]
  [ "$(grep -v '^ *#' "$BATS_TEST_FILENAME" | grep -c '/private/tmp/claude-[0-9]')" -eq 0 ]
}
