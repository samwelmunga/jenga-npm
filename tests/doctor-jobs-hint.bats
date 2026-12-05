#!/usr/bin/env bats
# bats file_tags=tier:integration
#
# E107_S06_T05: the `jenga doctor` recurring-job hint (E107_S06_T03; lib/commands/doctor.js `reportJobsHint`, state from
# `getJobsState` in lib/commands/jobs.js).
#
# Contract under test: doctor prints
#     Recurring jobs are configured but the trigger is not installed.
#     Run `jenga jobs` to set it up.
# when, and only when, the registry has at least one entry and the trigger is known to be missing. In every other state
# (no registry, empty registry, trigger installed, state unknown, getter failing) it prints nothing at all, its exit code
# is the exit code of a doctor run with no jobs configuration, and it writes nothing (with and without --dry-run).
#
# Layout (the real doctor suites are tests/settings-doctor.bats and tests/postinstall-doctor-cleanup.bats; the stub seams
# are those of tests/jobs-install.bats):
#   * The real cases run the real CLI, `node bin/jenga.js doctor`, from a temp project ($PROJ) with a non-TTY stdin.
#   * The project is a copy of the five jobs scripts plus a stub jobs-tick.sh, so getJobsState resolves them from the
#     project (project-first lookup) and never from the repository.
#   * Nothing here can touch the machine: HOME is $T/home, `launchctl` and `crontab` are STUBS reached by PATH and by
#     JENGA_JOBS_INSTALL_LAUNCHCTL / _CRONTAB, the plist directory is $T/la, the registry is $T/jobs.json
#     (JENGA_JOBS_FILE) and the project root is $PROJ (JENGA_PROJECT_ROOT). The suite never installs or uninstalls: the
#     "trigger installed" state is a hand-written plist fixture plus the launchctl stub's "loaded" flag. A stub that is
#     reached with another HOME records a VIOLATION that teardown turns into a failure. The real ~/Library/LaunchAgents
#     listing of ai.jenga.jobs.* files is compared before and after, read only.
#   * Cases that need a getter the real scripts cannot produce (it throws, it returns junk) drive `runDoctor` through the
#     documented `jobsStateFn` test seam, with a tiny runner script ($T/runner.mjs).
#   * Case 7 (anti-vacuity) builds patched COPIES of lib/commands/doctor.js in a probe tree (a layout of symlinks to the
#     real tree, only doctor.js is a copy) and shows the checks the real cases rely on FAIL against a doctor with the hint
#     removed, with the getter forced silent, and with the "installed" test removed.
#
# Note on assertions: bats runs a case under `set -e`, which does not trip on `!` or `[[ ]]`. Negative assertions below use
# `[ ... ]`, the helpers of tests/helpers/assertions.bash, or an explicit `if ...; then false; fi`.

load helpers/assertions

bats_require_minimum_version 1.5.0

HINT1='Recurring jobs are configured but the trigger is not installed.'
HINT2='Run `jenga jobs` to set it up.'
ENTRY='{"id":"tidy-up","kind":"script","ref":"scripts/jobs-tick.sh","every_n":4}'

setup() {
  command -v jq >/dev/null 2>&1 || skip "jq is not installed"
  command -v node >/dev/null 2>&1 || skip "node is not installed"
  REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd -P)"
  [ -f "$REPO/lib/commands/doctor.js" ] || skip "lib/commands/doctor.js is not in this tree"
  [ -f "$REPO/scripts/jobs-install.sh" ] || skip "scripts/jobs-install.sh is not in this tree"
  [ -f "$REPO/project/configs/workflow.json" ] || skip "project/configs/workflow.json is not in this tree"

  REAL_HOME="$HOME"
  T="$(cd "$BATS_TEST_TMPDIR" && pwd -P)"
  HOME_DIR="$T/home"
  STUB="$T/stub"
  LA="$T/la"
  REG="$T/jobs.json"
  PROJ="$T/proj"
  mkdir -p "$HOME_DIR" "$STUB/bin" "$PROJ/project/configs" "$PROJ/project/logs" "$PROJ/scripts"
  PROJ="$(cd "$PROJ" && pwd -P)"

  cp "$REPO/project/configs/workflow.json" "$PROJ/project/configs/workflow.json"
  install_scripts
  printf '{"event":"fixture","agent":"tester"}\n' > "$PROJ/project/logs/events.json"

  # the label the installer derives for this project (ai.jenga.jobs.<first 8 hex of sha256 of the physical root>)
  LABEL="ai.jenga.jobs.$(printf '%s' "$PROJ" | shasum -a 256 | cut -c1-8)"

  CALLS="$STUB/calls.log"
  : > "$CALLS"
  cat > "$STUB/bin/launchctl" <<STUBEOF
#!/bin/bash
if [ "\$HOME" != "$HOME_DIR" ]; then echo "VIOLATION launchctl called with HOME=\$HOME" >> "$CALLS"; exit 99; fi
echo "launchctl \$*" >> "$CALLS"
case "\$1" in
  print) [ -f "$STUB/lc.loaded" ] ;;
esac
STUBEOF
  cat > "$STUB/bin/crontab" <<STUBEOF
#!/bin/bash
if [ "\$HOME" != "$HOME_DIR" ]; then echo "VIOLATION crontab called with HOME=\$HOME" >> "$CALLS"; exit 99; fi
echo "crontab \$*" >> "$CALLS"
case "\$1" in
  -l) if [ -f "$STUB/cron.state" ]; then cat "$STUB/cron.state"; else echo "crontab: no crontab for tester" >&2; exit 1; fi ;;
  -) cat > "$STUB/cron.state" ;;
  *) echo "crontab: stub: unexpected arguments: \$*" >&2; exit 2 ;;
esac
STUBEOF
  chmod +x "$STUB/bin/launchctl" "$STUB/bin/crontab"

  export HOME="$HOME_DIR"
  export PATH="$STUB/bin:$PATH"
  export JENGA_JOBS_INSTALL_LAUNCHCTL="$STUB/bin/launchctl"
  export JENGA_JOBS_INSTALL_CRONTAB="$STUB/bin/crontab"
  export JENGA_JOBS_INSTALL_UID=4242
  export JENGA_JOBS_INSTALL_UNAME=Darwin
  export JENGA_JOBS_INSTALL_PLIST_DIR="$LA"
  export JENGA_JOBS_INSTALL_BACKUP_DIR="$T/backup"
  export JENGA_PROJECT_ROOT="$PROJ"
  export JENGA_JOBS_FILE="$REG"

  # the runner: drives runDoctor of the doctor.js named by RUNNER_DOCTOR, with a getter picked by RUNNER_GETTER
  cat > "$T/runner.mjs" <<'JSEOF'
import fs from 'node:fs';
import { pathToFileURL } from 'node:url';

const { runDoctor } = await import(pathToFileURL(process.env.RUNNER_DOCTOR).href);
const getters = {
  throw: () => { throw new Error('getter exploded'); },
  undef: () => undefined,
  notok: () => ({ ok: false, code: 4, message: 'unresolved' }),
  noarray: () => ({ ok: true, entries: 'tidy-up', triggerInstalled: false }),
  unknown: () => ({ ok: true, entries: [{ id: 'tidy-up' }], triggerInstalled: null }),
  stringy: () => ({ ok: true, entries: [{ id: 'tidy-up' }], triggerInstalled: 'no' }),
  empty: () => ({ ok: true, entries: [], triggerInstalled: false }),
  installed: () => ({ ok: true, entries: [{ id: 'tidy-up' }], triggerInstalled: true }),
  hint: () => ({ ok: true, entries: [{ id: 'tidy-up' }], triggerInstalled: false }),
};
const mode = process.env.RUNNER_GETTER || 'real';
const opts = { targetRoot: process.cwd(), isInteractive: false };
if (mode !== 'real') {
  if (!getters[mode]) throw new Error(`unknown RUNNER_GETTER ${mode}`);
  opts.jobsStateFn = getters[mode];
}
const res = await runDoctor(process.argv.slice(2), opts);
if (process.env.RUNNER_RESULT) fs.writeFileSync(process.env.RUNNER_RESULT, JSON.stringify(res.jobsHint ?? null));
JSEOF
}

teardown() {
  if [ -f "${CALLS:-/nonexistent}" ] && grep -q '^VIOLATION' "$CALLS"; then
    echo "a stub was reached outside the temp HOME:" >&2
    cat "$CALLS" >&2
    return 1
  fi
}

# --- helpers -------------------------------------------------------------------------------------------------------

# install_scripts : the jobs scripts the project needs, copied from the repository, plus a stub tick script
install_scripts() {
  local f
  mkdir -p "$PROJ/scripts"
  for f in jobs-entry.sh jobs-install.sh validate-jobs.sh resolve-root.sh with-lock.sh; do
    cp "$REPO/scripts/$f" "$PROJ/scripts/$f"
  done
  printf '#!/bin/sh\nexit 0\n' > "$PROJ/scripts/jobs-tick.sh"
}

write_registry() { printf '{"config_version":1,"tick_minutes":15,"entries":[%s]}\n' "${1:-}" > "$REG"; }

# write_plist : the plist the installer would have written, as far as `jobs-install.sh --status` reads it (the managed
# marker, the label, the baked interval). Written by hand: this suite never runs --install.
write_plist() {
  mkdir -p "$LA"
  cat > "$LA/$LABEL.plist" <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!-- Jenga-managed: scripts/jobs-install.sh (E107 test fixture) -->
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$LABEL</string>
  <key>StartInterval</key>
  <integer>900</integer>
</dict>
</plist>
PLISTEOF
}

# apply_state NAME : put the fixture into one of the states under test
#   entries-notrigger  one registry entry, launchd backend, no plist                       -> hint
#   entries-cron       one registry entry, cron backend (uname Linux), no crontab block     -> hint
#   entries-installed  one registry entry, plist fixture, launchctl stub reports it loaded  -> silent
#   empty              registry with no entries                                             -> silent
#   absent             JENGA_JOBS_FILE names a file that does not exist                     -> silent
apply_state() {
  rm -rf "$LA"
  rm -f "$STUB/cron.state" "$STUB/lc.loaded" "$REG"
  export JENGA_JOBS_FILE="$REG" JENGA_JOBS_INSTALL_UNAME=Darwin
  case "$1" in
    entries-notrigger) write_registry "$ENTRY" ;;
    entries-cron) write_registry "$ENTRY"; export JENGA_JOBS_INSTALL_UNAME=Linux ;;
    entries-installed) write_registry "$ENTRY"; write_plist; : > "$STUB/lc.loaded" ;;
    empty) write_registry "" ;;
    absent) export JENGA_JOBS_FILE="$T/absent.json"; rm -f "$T/absent.json" ;;
    *) echo "apply_state: unknown state $1" >&2; return 1 ;;
  esac
  : > "$CALLS"
}

# doctor_cli OUTFILE [ARGS...] : the real CLI from the project directory, stdin not a terminal. Sets RC and OUT.
doctor_cli() {
  local f="$1"
  shift
  RC=0
  ( cd "$PROJ" && node "$REPO/bin/jenga.js" doctor "$@" < /dev/null > "$f" 2>&1 ) || RC=$?
  OUT="$(cat "$f")"
}

# runner_out DOCTOR_JS GETTER [ARGS...] : runDoctor of that doctor.js through the runner. Sets RC, OUT and, in
# $T/runner.result, the `jobsHint` field of the return value.
runner_out() {
  local doc="$1" getter="$2"
  shift 2
  RC=0
  rm -f "$T/runner.result"
  OUT="$( cd "$PROJ" && RUNNER_DOCTOR="$doc" RUNNER_GETTER="$getter" RUNNER_RESULT="$T/runner.result" node "$T/runner.mjs" "$@" < /dev/null 2>&1 )" || RC=$?
}

# snap DIR... : every path and every file checksum under the given directories (a missing directory is "absent")
snap() {
  local d
  for d in "$@"; do
    if [ -e "$d" ]; then
      (cd "$d" && find . -print | LC_ALL=C sort && find . -type f -exec shasum -a 256 {} + | LC_ALL=C sort)
    else
      echo "absent: $d"
    fi
  done
}

# snap_all : everything a doctor run could change: the project, the temp HOME, the plist directory, the registry, the
# crontab stub's state. The stub call log is not part of it (a launchctl print is meant to land there).
snap_all() {
  snap "$PROJ" "$HOME_DIR" "$LA" "$T/backup"
  if [ -e "$REG" ]; then cksum < "$REG"; else echo "registry absent"; fi
  if [ -e "$STUB/cron.state" ]; then echo "crontab state exists"; else echo "crontab state absent"; fi
}

# no_mutating_calls : the stubs recorded no call that would change anything (bootstrap, bootout, a crontab write)
no_mutating_calls() {
  if grep -E '^launchctl (bootstrap|bootout|load|unload|kickstart)|^crontab -$|^VIOLATION' "$CALLS"; then
    echo "no_mutating_calls: a stub was asked to change something (see above)"
    return 1
  fi
  return 0
}

# real_la : the real LaunchAgents directory, listing of our files only. Read only.
real_la() {
  { ls -1A "$REAL_HOME/Library/LaunchAgents" 2>/dev/null || true; } | { grep '^ai\.jenga\.jobs\.' || true; } | LC_ALL=C sort
}

# hint_check DOCTOR_JS : the "hint printed" check (case 1) against any doctor.js. Returns 1 with a reason when it fails.
hint_check() {
  apply_state entries-notrigger
  runner_out "$1" real
  if [ "$RC" -ne 0 ]; then echo "hint_check: doctor exited $RC: $OUT"; return 1; fi
  case "$OUT" in
    *"$HINT1"*'`jenga jobs`'*) return 0 ;;
  esac
  echo "hint_check: hint missing from: $OUT"
  return 1
}

# silent_check DOCTOR_JS : the "trigger installed, so silent" check (case 2) against any doctor.js.
silent_check() {
  apply_state entries-installed
  if ! bash "$PROJ/scripts/jobs-install.sh" --status --backend launchd < /dev/null 2>&1 | grep -q '^Installed: *yes'; then
    echo "silent_check: the installed fixture is not seen as installed"
    return 1
  fi
  runner_out "$1" real
  if [ "$RC" -ne 0 ]; then echo "silent_check: doctor exited $RC: $OUT"; return 1; fi
  case "$OUT" in
    *"jenga jobs"*|*"Recurring jobs"*) echo "silent_check: hint printed: $OUT"; return 1 ;;
  esac
  return 0
}

# build_probe NAME PATTERN REPLACEMENT : $T/probe/NAME is a copy of the repository layout in which only
# lib/commands/doctor.js is a real file (a copy), PATTERN replaced by REPLACEMENT (exactly one occurrence, asserted).
# Everything else is a symlink to the real tree, so doctor.js finds its imports. Empty PATTERN: an UNPATCHED copy (the
# control that shows the probe layout itself works). Sets PROBE_DOCTOR.
build_probe() {
  local name="$1" pat="$2" rep="$3" dir e base
  dir="$T/probe/$name"
  mkdir -p "$dir/lib/commands"
  for e in "$REPO"/*; do
    base="$(basename "$e")"
    [ "$base" = lib ] || ln -s "$e" "$dir/$base"
  done
  for e in "$REPO"/lib/*; do
    base="$(basename "$e")"
    [ "$base" = commands ] || ln -s "$e" "$dir/lib/$base"
  done
  for e in "$REPO"/lib/commands/*; do
    base="$(basename "$e")"
    [ "$base" = doctor.js ] || ln -s "$e" "$dir/lib/commands/$base"
  done
  PROBE_DOCTOR="$dir/lib/commands/doctor.js"
  if [ -z "$pat" ]; then
    cp "$REPO/lib/commands/doctor.js" "$PROBE_DOCTOR"
    return 0
  fi
  PAT="$pat" REP="$rep" SRC="$REPO/lib/commands/doctor.js" DST="$PROBE_DOCTOR" node -e '
    const fs = require("node:fs");
    const src = fs.readFileSync(process.env.SRC, "utf8");
    const parts = src.split(process.env.PAT);
    if (parts.length !== 2) { console.error("build_probe: expected exactly 1 occurrence, found " + (parts.length - 1)); process.exit(3); }
    fs.writeFileSync(process.env.DST, parts.join(process.env.REP));
  '
  if cmp -s "$REPO/lib/commands/doctor.js" "$PROBE_DOCTOR"; then echo "build_probe: the copy is unchanged"; return 1; fi
  return 0
}

# =====================================================================================================================
# Case 1 to 4: when the hint is printed and when it is silent
# =====================================================================================================================

@test "case 1: one entry and no trigger installed prints the hint once and names jenga jobs (launchd and cron backends)" {
  local st
  for st in entries-notrigger entries-cron; do
    apply_state "$st"
    doctor_cli "$T/out.txt"
    [ "$RC" -eq 0 ]
    assert_contains "$OUT" "$HINT1"
    assert_contains "$OUT" "$HINT2"
    assert_contains "$OUT" 'jenga jobs'
    [ "$(grep -c -F -e "$HINT1" "$T/out.txt")" -eq 1 ]
    [ "$(grep -c -F -e "$HINT2" "$T/out.txt")" -eq 1 ]
    # the stub the backend asked was consulted, so the state was really read and not guessed
    if [ "$st" = entries-cron ]; then
      grep -q -x -F 'crontab -l' "$CALLS"
    else
      grep -q '^launchctl print ' "$CALLS"
    fi
    no_mutating_calls
  done
}

@test "case 2: one entry and the trigger installed (plist fixture, stubbed launchctl) prints no hint" {
  apply_state entries-installed
  # the fixture really is "installed" as the installer's own --status sees it
  run bash "$PROJ/scripts/jobs-install.sh" --status --backend launchd
  [ "$status" -eq 0 ]
  assert_output_contains "Installed:           yes"
  assert_output_contains "Loaded in launchd:   yes"

  doctor_cli "$T/out.txt"
  [ "$RC" -eq 0 ]
  assert_contains "$OUT" "jenga doctor"
  assert_not_contains "$OUT" "Recurring jobs"
  assert_not_contains "$OUT" "jenga jobs"
  no_mutating_calls
}

@test "case 3: an empty registry prints nothing extra: output is byte-identical to a run with no registry at all" {
  local args
  for args in "" "--dry-run"; do
    apply_state empty
    doctor_cli "$T/empty.txt" $args
    local rc_empty="$RC"
    apply_state absent
    doctor_cli "$T/absent.txt" $args
    [ "$RC" -eq "$rc_empty" ]
    # the doctor really ran to the end in both, so the comparison is not between two crashes
    assert_contains "$(cat "$T/absent.txt")" "No orphan candidates found"
    if ! cmp -s "$T/empty.txt" "$T/absent.txt"; then
      echo "output differs (flags: '$args'):"
      diff "$T/empty.txt" "$T/absent.txt" || true
      false
    fi
    assert_not_contains "$(cat "$T/empty.txt")" "Recurring jobs"
    assert_not_contains "$(cat "$T/empty.txt")" "jenga jobs"
  done
}

@test "case 4: no registry file at all is silent" {
  apply_state absent
  [ ! -e "$JENGA_JOBS_FILE" ]
  doctor_cli "$T/out.txt"
  [ "$RC" -eq 0 ]
  assert_contains "$OUT" "No orphan candidates found"
  assert_not_contains "$OUT" "Recurring jobs"
  assert_not_contains "$OUT" "jenga jobs"
  # and nothing was created for it
  [ ! -e "$JENGA_JOBS_FILE" ]
  [ ! -e "$LA" ]
  no_mutating_calls
}

# =====================================================================================================================
# Case 5 and 6: exit code unchanged, nothing written
# =====================================================================================================================

@test "case 5: the exit code is the same in every state, with and without --dry-run, and equals a run with no jobs configuration" {
  local st flag base_plain base_dry
  # the baseline: no jobs configuration at all
  apply_state absent
  doctor_cli "$T/base.txt"
  base_plain="$RC"
  assert_contains "$OUT" "No orphan candidates found"
  doctor_cli "$T/base-dry.txt" --dry-run
  base_dry="$RC"
  assert_contains "$OUT" "No orphan candidates found"
  [ "$base_plain" -eq "$base_dry" ]

  for st in entries-notrigger entries-cron entries-installed empty absent; do
    for flag in "" "--dry-run"; do
      apply_state "$st"
      doctor_cli "$T/out.txt" $flag
      if [ "$RC" -ne "$base_plain" ]; then
        echo "exit code $RC in state $st (flags '$flag'), baseline $base_plain"
        echo "$OUT"
        false
      fi
      assert_contains "$OUT" "No orphan candidates found"
      # the hint comes with --dry-run too, and only where it comes without it
      case "$st" in
        entries-notrigger|entries-cron) assert_contains "$OUT" "$HINT1" ;;
        *) assert_not_contains "$OUT" "$HINT1" ;;
      esac
    done
  done
}

@test "case 6: read only: the project, HOME, plist directory, registry, crontab and event log are unchanged, with and without --dry-run" {
  local st flag before after real_before real_after
  real_before="$(real_la)"
  for st in entries-notrigger entries-cron entries-installed empty absent; do
    for flag in "" "--dry-run"; do
      apply_state "$st"
      before="$(snap_all)"
      doctor_cli "$T/out.txt" $flag
      after="$(snap_all)"
      if [ "$before" != "$after" ]; then
        echo "something changed in state $st (flags '$flag'):"
        diff <(printf '%s\n' "$before") <(printf '%s\n' "$after") || true
        false
      fi
      no_mutating_calls
    done
  done
  # the registry and the event log, named, byte for byte
  apply_state entries-notrigger
  cp "$REG" "$T/reg.before"
  cp "$PROJ/project/logs/events.json" "$T/events.before"
  doctor_cli "$T/out.txt"
  assert_contains "$OUT" "$HINT1"
  cmp "$REG" "$T/reg.before"
  cmp "$PROJ/project/logs/events.json" "$T/events.before"
  [ ! -e "$LA" ]
  [ ! -e "$STUB/cron.state" ]
  [ ! -e "$T/backup" ]
  # the real LaunchAgents directory was never in play
  real_after="$(real_la)"
  [ "$real_before" = "$real_after" ]
}

# =====================================================================================================================
# State that cannot be determined, and a getter that fails
# =====================================================================================================================

@test "undeterminable state is silent, does not crash doctor and changes nothing: scripts missing or failing, corrupt registry, throwing getter" {
  local base before after v
  apply_state absent
  doctor_cli "$T/base.txt"
  base="$RC"

  # --- real scripts that cannot give an answer ---
  for v in no-installer failing-installer no-status-line corrupt-registry no-scripts; do
    apply_state entries-notrigger
    install_scripts
    case "$v" in
      no-installer) rm -f "$PROJ/scripts/jobs-install.sh" ;;
      failing-installer) printf '#!/bin/bash\nexit 9\n' > "$PROJ/scripts/jobs-install.sh" ;;
      no-status-line) printf '#!/bin/bash\necho "Backend:             launchd"\n' > "$PROJ/scripts/jobs-install.sh" ;;
      corrupt-registry) printf '{ this is not json\n' > "$REG" ;;
      no-scripts) rm -f "$PROJ/scripts/jobs-entry.sh" "$PROJ/scripts/jobs-install.sh" "$PROJ/scripts/validate-jobs.sh" ;;
    esac
    before="$(snap_all)"
    doctor_cli "$T/out.txt"
    after="$(snap_all)"
    if [ "$RC" -ne "$base" ]; then echo "variant $v: exit $RC, baseline $base: $OUT"; false; fi
    assert_contains "$OUT" "No orphan candidates found"
    assert_not_contains "$OUT" "Recurring jobs"
    assert_not_contains "$OUT" "jenga jobs"
    [ "$before" = "$after" ]
    no_mutating_calls
  done
  install_scripts

  # --- a getter through the documented seam ---
  # the control: a getter that reports entries and no trigger prints the hint and says so in the return value
  apply_state entries-notrigger
  runner_out "$REPO/lib/commands/doctor.js" hint
  [ "$RC" -eq 0 ]
  assert_contains "$OUT" "$HINT1"
  assert_contains "$(cat "$T/runner.result")" '"state":"hint"'

  for v in throw undef notok noarray unknown stringy empty installed; do
    apply_state entries-notrigger
    before="$(snap_all)"
    runner_out "$REPO/lib/commands/doctor.js" "$v"
    after="$(snap_all)"
    if [ "$RC" -ne 0 ]; then echo "getter $v: runDoctor exited $RC: $OUT"; false; fi
    assert_contains "$OUT" "No orphan candidates found"
    assert_not_contains "$OUT" "Recurring jobs"
    assert_not_contains "$OUT" "jenga jobs"
    assert_contains "$(cat "$T/runner.result")" '"state":"silent"'
    assert_contains "$(cat "$T/runner.result")" '"printed":false'
    [ "$before" = "$after" ]
  done
}

# =====================================================================================================================
# Case 7: anti-vacuity
# =====================================================================================================================

@test "case 7 anti-vacuity: the hint check fails against a doctor with the hint removed or the getter forced silent, the silent check fails against a doctor that always hints" {
  # the checks hold against the real doctor
  hint_check "$REPO/lib/commands/doctor.js"
  silent_check "$REPO/lib/commands/doctor.js"

  # the harness control: an UNPATCHED copy in the probe layout behaves like the real one, so a failure below is the patch
  build_probe control "" ""
  hint_check "$PROBE_DOCTOR"
  silent_check "$PROBE_DOCTOR"

  # (a) the hint code removed
  build_probe nohint 'for (const line of JOBS_HINT_LINES) log(line);' '/* hint removed */'
  run hint_check "$PROBE_DOCTOR"
  [ "$status" -eq 1 ]
  assert_output_contains "hint_check: hint missing"

  # (b) the getter forced silent
  build_probe nogetter 'const state = getState({ root: targetRoot });' 'const state = null;'
  run hint_check "$PROBE_DOCTOR"
  [ "$status" -eq 1 ]
  assert_output_contains "hint_check: hint missing"

  # (c) the "trigger installed" test removed: it hints even when the trigger is installed
  build_probe alwayshint "if (state.triggerInstalled !== false) return { state: 'silent', printed: false }; // true, null or anything else" '/* installed check removed */'
  run silent_check "$PROBE_DOCTOR"
  [ "$status" -eq 1 ]
  assert_output_contains "silent_check: hint printed"
  # and the same patch leaves case 1 true, so the two checks catch different breakages
  hint_check "$PROBE_DOCTOR"
}
