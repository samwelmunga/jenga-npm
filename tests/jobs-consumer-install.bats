#!/usr/bin/env bats
# bats file_tags=tier:slow
#
# Packaging and consumer-install verification for `jenga jobs` (E107_S06_T07).
#
# Story criterion under test (E107_S06): "The new files are in the npm tarball and not blocked by `.publicignore` or the
# mirror rules, proved by a test", and "`jenga jobs status` runs from an extracted consumer install". Proved
# mechanically, not by reading package.json or .publicignore:
#
#   1. a REAL `npm pack` of this checkout produces a tarball containing everything `jenga jobs` and the scripts it calls
#      read at run time: lib/commands/jobs.js, bin/jenga.js, scripts/jobs-entry.sh, jobs-install.sh, jobs-tick.sh,
#      validate-jobs.sh, resolve-root.sh and templates/jobs.json, plus what those scripts call in turn (with-lock.sh,
#      events-append.sh, the whole scripts/workflow/ engine, the config descriptor) and what the `cleanup-session` entry the
#      wizard offers needs (its workflow, its step wrapper, the j-reap and j-tidy scripts it runs, the playbook);
#   2. that tarball, extracted into <consumer>/node_modules/@jenga-ai/agent/, runs `jenga --help`, `jenga jobs status`,
#      `jenga jobs --dry-run` and the wizard with NO terminal from a consumer project that has no scripts/ of its own: the
#      scripts come from node_modules, the registry falls back to the package's templates/jobs.json, and nothing is
#      written anywhere;
#   3. lib/commands/jobs.js imports Node built-ins only (the extraction has no third-party dependency installed);
#   4. none of the shipped files, and none of the tests that exercise them, is matched by .publicignore, evaluated with the
#      same rsync filter mirror.sh uses, against a control that proves the filter is live.
#
# The consumer layout is the real one (see tests/config-consumer-install.bats, which this file is modelled on): the package
# under node_modules/@jenga-ai/agent/, and NO templates/, lib/, scripts/ or skills/ at the consumer root. The package is
# installed by extracting the tarball, not by `npm install`: that keeps the suite offline, and it is stricter, because
# the command must work with none of the package's third-party dependencies installed. `--ignore-scripts` keeps `prepack`
# (a dashboard UI build, irrelevant here) out of the pack. JENGA_PROJECT_ROOT is unset, so the project root is found by
# scripts/resolve-root.sh's real upward search.
#
# WHAT THIS DOES NOT VERIFY (also recorded in project/documentation/consumer-smoke-test.md, "Known limits"). `launchctl`
# and `crontab` are STUBS here, so that an installed trigger registered with the REAL launchctl/crontab of a user's machine,
# from a consumer install, is not exercised; nor is the interactive wizard on a real terminal (this suite has no pty).
# Whether the stage smoke test covers `jenga jobs` was read and found NOT to (see that document).
#
# SAFETY. This suite cannot install anything:
#   * HOME is a temp directory; the plist directory is under it.
#   * `launchctl` and `crontab` are stubs in $STUBS/bin, reached two ways at once: that directory is first on PATH, and
#     JENGA_JOBS_INSTALL_LAUNCHCTL / JENGA_JOBS_INSTALL_CRONTAB name them by absolute path. The launchctl stub answers
#     `print` only (not loaded) and records anything else as a VIOLATION; the crontab stub is never expected to be
#     called on the launchd backend and records any call; every call is appended to $CALLS, and teardown fails the test
#     on a VIOLATION line.
#   * The suite never runs jobs-install.sh --install or --uninstall, the tick without --dry-run, reap.sh --reap or auto-safe.sh.
#   * The consumer, the stubs and every output live under $BATS_FILE_TMPDIR / $BATS_TEST_TMPDIR. This checkout is only read.
#
# Note on assertions: bats runs a case under `set -e`, which does NOT trip on a command negated with `!`, and a bare
# `[[ ]]` does not trip it either; negative assertions here use `[ ! ... ]` or an explicit `if ...; then false; fi`.

bats_require_minimum_version 1.5.0
load helpers/assertions

REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd -P)"
PKG_REL="node_modules/@jenga-ai/agent"

setup_file() {
  local out
  mkdir -p "$BATS_FILE_TMPDIR/pack" "$BATS_FILE_TMPDIR/consumer/$PKG_REL" "$BATS_FILE_TMPDIR/consumer/project/configs" \
    "$BATS_FILE_TMPDIR/stubs/bin" "$BATS_FILE_TMPDIR/stubs/home"
  out=$(cd "$REPO_ROOT" && npm pack --ignore-scripts --json --pack-destination "$BATS_FILE_TMPDIR/pack" 2>/dev/null) || {
    echo "npm pack failed" >&2
    return 1
  }
  TARBALL="$BATS_FILE_TMPDIR/pack/$(printf '%s' "$out" | jq -r '.[0].filename')"
  [ -f "$TARBALL" ]
  tar -tzf "$TARBALL" | sed 's#^package/##' | sort > "$BATS_FILE_TMPDIR/tarball-files.txt"
  # the long listing, for the file modes
  tar -tvzf "$TARBALL" | sed 's#  *package/# package/#' > "$BATS_FILE_TMPDIR/tarball-long.txt"
  tar -xzf "$TARBALL" -C "$BATS_FILE_TMPDIR/consumer/$PKG_REL" --strip-components=1
  # the consumer project: only the registry file resolve-root.sh searches for, and no scripts/ of its own
  cp "$REPO_ROOT/project/configs/workflow.json" "$BATS_FILE_TMPDIR/consumer/project/configs/workflow.json"

  # stubs. launchctl: `print` answers "not loaded" (113); anything else is a violation. crontab: any call is recorded;
  # `-l` answers "no crontab", anything else is a violation. Neither touches anything but $CALLS.
  cat > "$BATS_FILE_TMPDIR/stubs/bin/launchctl" <<'STUB'
#!/bin/bash
echo "launchctl $*" >> "$CALLS"
case "$1" in
  print) exit 113 ;;
  *) echo "VIOLATION launchctl $*" >> "$CALLS"; exit 99 ;;
esac
STUB
  cat > "$BATS_FILE_TMPDIR/stubs/bin/crontab" <<'STUB'
#!/bin/bash
echo "crontab $*" >> "$CALLS"
case "$1" in
  -l) echo "no crontab for stub" >&2; exit 1 ;;
  *) echo "VIOLATION crontab $*" >> "$CALLS"; exit 99 ;;
esac
STUB
  chmod +x "$BATS_FILE_TMPDIR/stubs/bin/launchctl" "$BATS_FILE_TMPDIR/stubs/bin/crontab"
  # what the user's real LaunchAgents directory held before the suite; compared by the last test
  printf '%s\n' "$HOME" > "$BATS_FILE_TMPDIR/real-home"
  real_la_snapshot > "$BATS_FILE_TMPDIR/real-la.before"
}

setup() {
  unset JENGA_PROJECT_ROOT JENGA_PROJECT_DIR CLAUDE_PROJECT_DIR JENGA_JOBS_FILE JENGA_JOBS_DEFAULT_FILE
  # physical paths (pwd -P): the TMPDIR of macOS is under the /var symlink, and the command prints the resolved path
  STUBS="$(cd "$BATS_FILE_TMPDIR/stubs" && pwd -P)"
  CONSUMER="$(cd "$BATS_FILE_TMPDIR/consumer" && pwd -P)"
  PKG="$CONSUMER/$PKG_REL"
  JENGA="$PKG/bin/jenga.js"
  CALLS="$BATS_TEST_TMPDIR/calls.log"
  : > "$CALLS"
  export CALLS
  export HOME="$STUBS/home"
  export PATH="$STUBS/bin:$PATH"
  export JENGA_JOBS_INSTALL_PLIST_DIR="$HOME/Library/LaunchAgents"
  export JENGA_JOBS_INSTALL_LAUNCHCTL="$STUBS/bin/launchctl"
  export JENGA_JOBS_INSTALL_CRONTAB="$STUBS/bin/crontab"
  export JENGA_JOBS_INSTALL_UNAME="Darwin"
  export JENGA_JOBS_INSTALL_UID="501"
  export JENGA_JOBS_INSTALL_BACKUP_DIR="$STUBS/backup"
  MARK="$BATS_TEST_TMPDIR/mark"
  : > "$MARK"
  cd "$CONSUMER"
}

teardown() {
  if [ -f "$CALLS" ] && grep -q '^VIOLATION' "$CALLS"; then
    echo "a stub was called in a way no test may reach: $(grep '^VIOLATION' "$CALLS")" >&2
    return 1
  fi
}

# --- helpers ----------------------------------------------------------------------------------------------------

# real_la_snapshot: the names and checksums of the Jenga launch agents in the user's REAL LaunchAgents directory. Run
# in setup_file before HOME is replaced; read-only.
real_la_snapshot() {
  local d="${HOME:-/nonexistent}/Library/LaunchAgents"
  if [ -d "$d" ]; then
    (cd "$d" && ls -1 2>/dev/null | grep '^ai\.jenga\.jobs\.' | sort | while read -r f; do shasum "$f"; done) || true
  fi
}

# jj <args...>: run the INSTALLED `jenga jobs` from the consumer project directory, with no terminal on stdin.
# stdout in $output, stderr in $stderr. bats itself pipes stdout, so the command has no terminal on either.
jj() {
  run --separate-stderr node "$JENGA" jobs "$@" < /dev/null
}

# tree_names: every path under the consumer, the stub home and the stub backup/plist directories, sorted. A created,
# renamed or removed file or directory changes this listing.
tree_names() {
  find "$CONSUMER" "$STUBS/home" "$STUBS/backup" -print 2>/dev/null | sort
}

# changed_files: regular files under the same places modified after this test began (marker file in setup()).
changed_files() {
  find "$CONSUMER" "$STUBS/home" "$STUBS/backup" -type f -newer "$MARK" -print 2>/dev/null | sort
}

# assert_nothing_installed: no plist, no backup, no crontab call, no launchctl call other than `print`, nothing changed
# under the consumer since the marker. Returns 1 and says why when any of these fails.
assert_nothing_installed() {
  local rc=0
  if [ -e "$JENGA_JOBS_INSTALL_PLIST_DIR" ] && [ -n "$(ls -A "$JENGA_JOBS_INSTALL_PLIST_DIR" 2>/dev/null)" ]; then
    echo "a plist exists: $(ls -A "$JENGA_JOBS_INSTALL_PLIST_DIR")"; rc=1
  fi
  if [ -e "$JENGA_JOBS_INSTALL_BACKUP_DIR" ]; then echo "a backup directory exists"; rc=1; fi
  if grep -q '^crontab' "$CALLS"; then echo "crontab was called: $(grep '^crontab' "$CALLS")"; rc=1; fi
  if grep -v '^launchctl print ' "$CALLS" | grep -q '^launchctl'; then
    echo "launchctl was called with something other than print: $(grep -v '^launchctl print ' "$CALLS" | grep '^launchctl')"; rc=1
  fi
  if grep -q '^VIOLATION' "$CALLS"; then echo "a stub recorded a violation"; rc=1; fi
  return "$rc"
}

# snapshot_before / assert_unchanged: the tree listing and the modified-file list must be what they were.
snapshot_before() { tree_names > "$BATS_TEST_TMPDIR/names.before"; }
assert_unchanged() {
  tree_names > "$BATS_TEST_TMPDIR/names.after"
  cmp "$BATS_TEST_TMPDIR/names.before" "$BATS_TEST_TMPDIR/names.after" || { diff "$BATS_TEST_TMPDIR/names.before" "$BATS_TEST_TMPDIR/names.after" >&2; return 1; }
  local c
  c="$(changed_files)"
  [ -z "$c" ] || { echo "modified since the marker: $c" >&2; return 1; }
  assert_nothing_installed
}

# missing_from_tarball: reads repo-relative paths on stdin, prints those the tarball does not hold.
missing_from_tarball() {
  local p
  while read -r p; do
    [ -n "$p" ] || continue
    grep -qxF -- "$p" "$BATS_FILE_TMPDIR/tarball-files.txt" || printf '%s\n' "$p"
  done
}

# named_files: the eight files the task names, the files they call, and what the cleanup-session entry needs. The lists
# are written out (derived once from the scripts' own header comments and a transitive scan of the scripts they name);
# the scripts/workflow/ engine is taken from the working tree so a later addition is covered too.
core_files() {
  printf '%s\n' lib/commands/jobs.js bin/jenga.js scripts/jobs-entry.sh scripts/jobs-install.sh scripts/jobs-tick.sh \
    scripts/validate-jobs.sh scripts/resolve-root.sh templates/jobs.json
}
runtime_files() {
  printf '%s\n' scripts/with-lock.sh scripts/events-append.sh scripts/events-log-migrate.sh scripts/validate-typed-object.sh \
    templates/config-descriptors/jobs.json
  (cd "$REPO_ROOT" && ls scripts/workflow/*.sh)
}
cleanup_files() {
  printf '%s\n' templates/workflows/cleanup-session.json skills/jenga/playbooks/cleanup-session.json \
    scripts/cleanup-session-step.sh scripts/check-worktree-liveness.sh scripts/worktree-remove-guard.sh scripts/checklist-marker.sh \
    skills/index/scripts/package-root.sh templates/tidy-config.json \
    skills/j-reap/scripts/reap.sh skills/j-reap/scripts/classify.sh skills/j-reap/scripts/scratchpad-loops.sh \
    skills/j-tidy/scripts/auto-safe.sh skills/j-tidy/scripts/classify.sh skills/j-tidy/scripts/reap.sh skills/j-tidy/scripts/target-ref.sh
}

# ================================================================================================================
# 1. The tarball ships what the command reads
# ================================================================================================================

@test "the packed tarball contains the eight files the task names" {
  local missing
  missing="$(core_files | missing_from_tarball | tr '\n' ' ')"
  [ -z "$missing" ] || { echo "missing from the tarball: $missing"; false; }
}

@test "the packed tarball contains everything the scripts call in turn: the lock, the event log, the whole workflow engine, the descriptor" {
  local missing
  missing="$(runtime_files | missing_from_tarball | tr '\n' ' ')"
  [ -z "$missing" ] || { echo "missing from the tarball: $missing"; false; }
  # the engine is taken from the working tree: the tarball holds as many scripts/workflow/**/*.sh (subdirectories included) as the checkout
  [ "$(grep -c '^scripts/workflow/.*\.sh$' "$BATS_FILE_TMPDIR/tarball-files.txt")" -eq "$(find "$REPO_ROOT/scripts/workflow" -name '*.sh' | wc -l | tr -d ' ')" ]
}

@test "the packed tarball contains the cleanup-session entry's workflow, its step wrapper, the j-reap and j-tidy scripts it runs, and the playbook" {
  local missing
  missing="$(cleanup_files | missing_from_tarball | tr '\n' ' ')"
  [ -z "$missing" ] || { echo "missing from the tarball: $missing"; false; }
}

@test "the shipped list is checked against the working tree, so a file that does not exist cannot be listed" {
  local f
  for f in $( { core_files; runtime_files; cleanup_files; } ); do
    [ -f "$REPO_ROOT/$f" ] || { echo "listed but not in the checkout: $f"; false; }
  done
}

@test "the missing-file check is live: a path the tarball does not hold is reported" {
  [ "$(printf '%s\n' lib/commands/jobs.js lib/commands/no-such-command.js scripts/no-such.sh | missing_from_tarball | tr '\n' ' ')" = "lib/commands/no-such-command.js scripts/no-such.sh " ]
}

@test "every shipped file of the feature is byte-identical to the checkout's, so what ships is what was validated" {
  local f
  for f in $( { core_files; runtime_files; cleanup_files; } ); do
    cmp "$REPO_ROOT/$f" "$PKG/$f"
  done
}

@test "the cleanup-session step wrapper keeps its executable bit in the tarball (a workflow compute command must be an executable file)" {
  local line
  line="$(grep ' package/scripts/cleanup-session-step\.sh$' "$BATS_FILE_TMPDIR/tarball-long.txt")"
  [ -n "$line" ]
  case "$line" in
    -rwx*) true ;;
    *) echo "scripts/cleanup-session-step.sh is not executable in the tarball: $line"; false ;;
  esac
  [ -x "$PKG/scripts/cleanup-session-step.sh" ]
}

@test "the shipped package.json declares the bin entry and a files list that covers bin, lib, scripts, templates and skills" {
  [ "$(jq -r '.bin.jenga' "$PKG/package.json")" = "bin/jenga.js" ]
  for dir in "bin/" "lib/" "scripts/" "templates/" "skills/"; do
    jq -e --arg d "$dir" '.files | index($d) != null' "$PKG/package.json" >/dev/null
  done
}

@test "the shipped default registry is valid JSON with no entries, so a consumer starts empty on purpose" {
  jq -e '.entries == [] and (.tick_minutes | type) == "number" and (.config_version | type) == "number"' "$PKG/templates/jobs.json" >/dev/null
}

# ================================================================================================================
# 2. The consumer layout is real, and the command works from it
# ================================================================================================================

@test "the consumer layout is the real one: the package under node_modules, nothing framework-shaped at the consumer root, no scripts/ of its own" {
  [ -f "$PKG/lib/commands/jobs.js" ]
  local d
  for d in templates lib scripts skills agents bin; do
    [ ! -e "$CONSUMER/$d" ]
  done
  [ "$(ls -A "$CONSUMER" | tr '\n' ' ')" = "node_modules project " ]
  [ "$(ls "$CONSUMER/project/configs" | tr '\n' ' ')" = "workflow.json " ]
  # no dependencies installed: the package's own node_modules does not exist
  [ ! -e "$PKG/node_modules" ]
  [ "$(ls "$CONSUMER/node_modules" | tr '\n' ' ')" = "@jenga-ai " ]
}

@test "jenga --help from the consumer install lists jobs with a one-line description" {
  snapshot_before
  run --separate-stderr node "$JENGA" --help < /dev/null
  [ "$status" -eq 0 ]
  assert_output_contains "jenga jobs"
  assert_output_contains "Guided setup of the recurring job"
  [ "$(printf '%s\n' "$output" | grep -c 'jenga jobs.*Guided setup of the recurring job')" -eq 1 ]
  assert_unchanged
}

@test "jenga jobs --help from the install prints the usage and the exit-code table" {
  jj --help
  [ "$status" -eq 0 ]
  assert_output_contains "jenga jobs status"
  assert_output_contains "jenga jobs [setup] --dry-run"
  assert_output_contains "Exit codes:"
  assert_output_contains "a script step failed"
  [ -z "$stderr" ]
}

@test "jenga jobs status exits 0 from the install, reports the empty registry from the package's templates/jobs.json, and writes nothing" {
  snapshot_before
  jj status
  [ "$status" -eq 0 ]
  assert_output_contains "Recurring jobs"
  assert_output_contains "Entries:        none"
  assert_output_contains "tick_minutes:   15"
  assert_output_contains "Trigger:        not installed (launchd)"
  # the registry in force is the package's shipped default: the consumer has no project/configs/jobs.json
  assert_output_contains "$PKG_REL/scripts/../templates/jobs.json"
  [ ! -e "$CONSUMER/project/configs/jobs.json" ]
  # the project root is the consumer, found by the real upward search
  assert_output_contains "Project root:   $CONSUMER"
  [ -z "$stderr" ]
  assert_unchanged
  # the only system call is the read-only `launchctl print` of the installer's status
  [ "$(grep -c '^launchctl print ' "$CALLS")" -ge 1 ]
}

@test "jenga jobs status finds the project root from a nested directory of the consumer" {
  snapshot_before
  mkdir -p "$CONSUMER/src/deep/er"
  cd "$CONSUMER/src/deep/er"
  jj status
  [ "$status" -eq 0 ]
  assert_output_contains "Project root:   $CONSUMER"
  assert_output_contains "Entries:        none"
  # the directory made for this case is the only change; remove it so the next case sees the real layout
  rmdir "$CONSUMER/src/deep/er" "$CONSUMER/src/deep" "$CONSUMER/src"
  assert_unchanged
}

@test "jenga jobs --dry-run exits 0 from the install, names the package's installer command, prints the installer's plan, and writes nothing" {
  snapshot_before
  jj --dry-run
  [ "$status" -eq 0 ]
  assert_output_contains "jenga jobs --dry-run: nothing will be written"
  assert_output_contains "Steps the wizard will take"
  assert_output_contains "$PKG_REL/scripts/jobs-entry.sh add --id cleanup-session --kind workflow --ref cleanup-session --every-n 4"
  assert_output_contains "$PKG_REL/scripts/jobs-install.sh --install"
  assert_output_contains "Installer plan (scripts/jobs-install.sh --dry-run):"
  assert_output_contains "$PKG_REL/scripts/jobs-tick.sh"
  [ -z "$stderr" ]
  assert_unchanged
}

@test "the wizard with no terminal prints the plan and the exact node_modules/@jenga-ai/agent/scripts/ commands, and installs nothing" {
  snapshot_before
  jj
  [ "$status" -eq 0 ]
  assert_output_contains "No terminal on stdin and stdout: the wizard asks nothing and changes nothing."
  assert_output_contains "bash $CONSUMER/$PKG_REL/scripts/jobs-entry.sh add --id cleanup-session --kind workflow --ref cleanup-session --every-n 4"
  assert_output_contains "bash $CONSUMER/$PKG_REL/scripts/jobs-install.sh --install"
  assert_output_contains "the installer asks you to confirm on the terminal"
  assert_output_contains "$PKG_REL/scripts/jobs-tick.sh"
  # nothing was typed for the installer, and the wizard never says it installed anything
  assert_output_not_contains "Install this launch agent? Type yes"
  assert_output_not_contains "Installed:           yes"
  assert_unchanged
  [ ! -e "$CONSUMER/project/configs/jobs.json" ]
}

@test "the wizard with piped input and piped output is also no terminal: it does not read the pipe as an answer" {
  snapshot_before
  run --separate-stderr node "$JENGA" jobs <<<$'1\n1\nyes\nyes\n'
  [ "$status" -eq 0 ]
  assert_output_contains "No terminal on stdin and stdout"
  assert_output_not_contains "Add the entry now?"
  assert_unchanged
  [ ! -e "$CONSUMER/project/configs/jobs.json" ]
}

@test "an unknown subcommand exits 2 from the install with the usage on stderr, and writes nothing" {
  snapshot_before
  jj frobnicate
  [ "$status" -eq 2 ]
  assert_contains "$stderr" "unknown sub-command"
  assert_contains "$stderr" "Exit codes:"
  assert_unchanged
}

@test "the scripts the wizard needs are the package's: status needs jobs-tick.sh, so a package without it fails with exit 5 naming it" {
  # jobs-install.sh --status looks for the tick script and refuses without it (exit 4), which `jenga jobs status` reports
  # as a failed script step (exit 5). A copy of the install without jobs-tick.sh proves the file has to ship, and that the
  # happy-path case above is not vacuous.
  local c2="$BATS_TEST_TMPDIR/consumer2"
  mkdir -p "$c2/project/configs"
  cp -R "$CONSUMER/node_modules" "$c2/node_modules"
  cp "$CONSUMER/project/configs/workflow.json" "$c2/project/configs/workflow.json"
  rm -f "$c2/$PKG_REL/scripts/jobs-tick.sh"
  cd "$c2"
  run --separate-stderr node "$c2/$PKG_REL/bin/jenga.js" jobs status < /dev/null
  [ "$status" -eq 5 ]
  assert_contains "$stderr" "jobs-tick.sh"
  # and the same copy with the file restored passes, so the failure is that file and nothing else
  cp "$PKG/scripts/jobs-tick.sh" "$c2/$PKG_REL/scripts/jobs-tick.sh"
  run --separate-stderr node "$c2/$PKG_REL/bin/jenga.js" jobs status < /dev/null
  [ "$status" -eq 0 ]
}

@test "the registry the wizard builds from the install validates: jobs-entry.sh add of cleanup-session into a temp registry, from node_modules" {
  # Same call the wizard makes (E107_S06_T02), pointed at a registry file in the test's own temp directory so the consumer
  # stays untouched. It runs scripts/validate-jobs.sh on the candidate, which resolves the cleanup-session workflow and
  # checks every step's command with the workflow engine, all from the package.
  local reg="$BATS_TEST_TMPDIR/jobs-registry.json"
  snapshot_before
  run --separate-stderr bash "$PKG/scripts/jobs-entry.sh" --registry "$reg" add --id cleanup-session --kind workflow --ref cleanup-session --every-n 4
  [ "$status" -eq 0 ]
  assert_contains "$output" '"ok":true'
  [ "$(jq -r '.entries | length' "$reg")" -eq 1 ]
  [ "$(jq -r '.entries[0].id' "$reg")" = "cleanup-session" ]
  [ "$(jq -r '.tick_minutes' "$reg")" = "$(jq -r '.tick_minutes' "$PKG/templates/jobs.json")" ]
  run --separate-stderr bash "$PKG/scripts/validate-jobs.sh" "$reg"
  [ "$status" -eq 0 ]
  assert_output_contains "PASS"
  assert_unchanged
}

@test "the tick resolves the cleanup-session entry from the install: jobs-tick.sh --dry-run lists it, runs nothing, writes nothing" {
  local reg="$BATS_TEST_TMPDIR/jobs-registry.json"
  printf '{"config_version":1,"tick_minutes":15,"entries":[{"id":"cleanup-session","kind":"workflow","ref":"cleanup-session","every_n":4}]}\n' > "$reg"
  snapshot_before
  # --dry-run only: the tick without it would run the cleanup workflow
  run --separate-stderr bash "$PKG/scripts/jobs-tick.sh" --dry-run --registry "$reg"
  [ "$status" -eq 0 ]
  assert_output_contains "cleanup-session"
  assert_output_contains "nothing was run, no counter advanced, no event written"
  assert_unchanged
}

# ================================================================================================================
# 3. Node built-ins only
# ================================================================================================================

# import_specifiers <file>: every module specifier the file imports or requires, one per line (static import and export
# from, bare import, import() and require()), whole-line comments removed.
import_specifiers() {
  grep -vE '^[[:space:]]*(\*|//|/\*)' "$1" \
    | sed -nE "s/^.*(from|import|require)[[:space:]]*\(?[[:space:]]*[\"']([^\"']+)[\"'].*\$/\2/p"
}

@test "static: lib/commands/jobs.js (as extracted into the install) imports Node built-ins only" {
  local builtins spec n=0
  builtins=" $(node -p "require('module').builtinModules.join(' ')") "
  while read -r spec; do
    [ -n "$spec" ] || continue
    case "$spec" in
      node:*) true ;;
      ./*|../*) echo "unexpected relative import \"$spec\" (jobs.js is expected to be self-contained)"; false ;;
      *) case "$builtins" in *" $spec "*) true ;; *) echo "not a Node built-in: \"$spec\""; false ;; esac ;;
    esac
    n=$((n + 1))
  done < <(import_specifiers "$PKG/lib/commands/jobs.js")
  # the scan found imports at all (an empty result would pass vacuously)
  [ "$n" -ge 4 ]
}

@test "static: the built-in scan is live, because it does flag a third-party and a relative import" {
  local f="$BATS_TEST_TMPDIR/bad.js" builtins spec bad=0
  printf 'import fs from "node:fs";\nimport chalk from "chalk";\nconst x = require("left-pad");\nimport "./other.js";\n// import nope from "nope";\n' > "$f"
  builtins=" $(node -p "require('module').builtinModules.join(' ')") "
  while read -r spec; do
    case "$spec" in
      node:*) true ;;
      ./*|../*) bad=$((bad + 1)) ;;
      *) case "$builtins" in *" $spec "*) true ;; *) bad=$((bad + 1)) ;; esac ;;
    esac
  done < <(import_specifiers "$f")
  [ "$bad" -eq 3 ]
}

# ================================================================================================================
# 4. The mirror rules: .publicignore blocks none of the shipped files, nor the tests that exercise them
# ================================================================================================================

# publicignore_shipped: reads repo-relative paths on stdin and prints those the public mirror would carry. It builds a tree
# of empty files at those paths and runs the rsync filter exactly as skills/j-mirror-public/scripts/mirror.sh does
# (`rsync -a --exclude-from=.publicignore`, dry run, itemized): a path rsync would transfer is shipped, one it would not is
# blocked. The mirror skill itself is never public, so this does not call it.
publicignore_shipped() {
  local tree="$BATS_TEST_TMPDIR/ship-src" dest="$BATS_TEST_TMPDIR/ship-dst" p
  rm -rf "$tree" "$dest"
  mkdir -p "$tree" "$dest"
  while read -r p; do
    [ -n "$p" ] || continue
    mkdir -p "$tree/$(dirname "$p")"
    : > "$tree/$p"
  done
  rsync -a --exclude-from="$REPO_ROOT/.publicignore" --exclude=.git --dry-run --itemize-changes --out-format='%i %n' "$tree/" "$dest/" \
    | awk '$1 ~ /^[<>]f/ { sub(/^[^ ]+ /, ""); print }' | LC_ALL=C sort
}

# this story's own tests, as they exist in the checkout (the siblings are written by other tasks of the story)
story_tests() {
  local t
  for t in tests/jobs-consumer-install.bats tests/jobs-command.bats tests/doctor-jobs-hint.bats \
    tests/jobs-install.bats tests/jobs-registry.bats tests/jobs-tick.bats tests/jobs-tick-run.bats tests/jobs-cleanup-session-e2e.bats \
    tests/cleanup-session-workflow.bats tests/cleanup-session-playbook.bats tests/cleanup-session-fixture-loop.bats \
    tests/helpers/assertions.bash; do
    [ -f "$REPO_ROOT/$t" ] && printf '%s\n' "$t"
  done
  return 0
}

setup_mirror() {
  command -v rsync >/dev/null 2>&1 || skip "rsync is not installed"
}

@test "mirror: the filter is live, because it blocks the private board, the queue and the mirror skill and lets the ledger and a command through" {
  setup_mirror
  local got
  got="$(printf '%s\n' project/board/epics/E1.md project/queue/q.jsonl project/rapports/r.md project/todo.md skills/j-mirror-public/SKILL.md \
    project/logs/events.json project/logs/publish-history.json lib/commands/config.js scripts/jobs-tick.sh | publicignore_shipped | tr '\n' ' ')"
  [ "$got" = "lib/commands/config.js project/logs/publish-history.json scripts/jobs-tick.sh " ]
}

@test "mirror: .publicignore matches none of the files jenga jobs ships (the eight, what they call, and the cleanup-session entry's files)" {
  setup_mirror
  local want got
  want="$( { core_files; runtime_files; cleanup_files; echo project/configs/workflow.json; } | LC_ALL=C sort -u)"
  got="$(printf '%s\n' "$want" | publicignore_shipped)"
  [ -n "$got" ]
  [ "$got" = "$want" ] || { echo "blocked by .publicignore:"; comm -23 <(printf '%s\n' "$want") <(printf '%s\n' "$got"); false; }
}

@test "mirror: a test may never outlive its subject: every test of this story ships, and so does every subject it exercises" {
  setup_mirror
  local tests subjects want got
  tests="$(story_tests)"
  # the subjects are the shipped files above (all ship, per the previous case); with them, the tests may ship
  subjects="$( { core_files; runtime_files; cleanup_files; } | LC_ALL=C sort -u)"
  want="$(printf '%s\n%s\n' "$tests" "$subjects" | LC_ALL=C sort -u)"
  got="$(printf '%s\n' "$want" | publicignore_shipped)"
  [ "$got" = "$want" ] || { echo "blocked by .publicignore (a stranded test or subject):"; comm -23 <(printf '%s\n' "$want") <(printf '%s\n' "$got"); false; }
  # this very file is one of them
  printf '%s\n' "$tests" | grep -qx 'tests/jobs-consumer-install.bats'
}

# ================================================================================================================
# 5. Nothing outside the temp directories was touched
# ================================================================================================================

@test "the nothing-installed check is live: a plist, a backup, a crontab call or a launchctl bootstrap makes it fail" {
  assert_nothing_installed
  mkdir -p "$JENGA_JOBS_INSTALL_PLIST_DIR"
  : > "$JENGA_JOBS_INSTALL_PLIST_DIR/ai.jenga.jobs.deadbeef.plist"
  run assert_nothing_installed
  [ "$status" -ne 0 ]
  rm -f "$JENGA_JOBS_INSTALL_PLIST_DIR/ai.jenga.jobs.deadbeef.plist"
  rmdir "$JENGA_JOBS_INSTALL_PLIST_DIR" "$HOME/Library"
  run assert_nothing_installed
  [ "$status" -eq 0 ]
  echo "launchctl bootstrap gui/501 x.plist" >> "$CALLS"
  run assert_nothing_installed
  [ "$status" -ne 0 ]
  : > "$CALLS"
  echo "crontab -l" >> "$CALLS"
  run assert_nothing_installed
  [ "$status" -ne 0 ]
  : > "$CALLS"
  mkdir -p "$JENGA_JOBS_INSTALL_BACKUP_DIR"
  run assert_nothing_installed
  [ "$status" -ne 0 ]
  rmdir "$JENGA_JOBS_INSTALL_BACKUP_DIR"
  [ -z "$(changed_files)" ]
  [ ! -e "$HOME/Library" ]
}

@test "the stubs are what launchctl and crontab resolve to, and the suite never names a real one" {
  [ "$(command -v launchctl)" = "$STUBS/bin/launchctl" ]
  [ "$(command -v crontab)" = "$STUBS/bin/crontab" ]
  # the stub refuses anything but print, and records it
  run "$STUBS/bin/launchctl" bootstrap gui/501 x
  [ "$status" -eq 99 ]
  : > "$CALLS"
  # this file never runs the installer itself (only `jenga jobs` does, with no terminal): no line of it starts a run or a bash
  # of jobs-install.sh
  if grep -nE '^[[:space:]]*(run|bash)[^#]*jobs-install\.sh' "$BATS_TEST_FILENAME"; then
    echo "the suite runs the installer directly"
    false
  fi
}

@test "the user's real LaunchAgents directory holds what it held before the suite (read-only listing, Jenga agents only)" {
  # HOME is the stub here; the snapshot was taken in setup_file, before it was replaced, and the real HOME was saved there.
  local real_home
  real_home="$(cat "$BATS_FILE_TMPDIR/real-home")"
  [ -n "$real_home" ]
  [ "$real_home" != "$HOME" ]
  HOME="$real_home" real_la_snapshot > "$BATS_TEST_TMPDIR/real-la.after" || true
  cmp "$BATS_FILE_TMPDIR/real-la.before" "$BATS_TEST_TMPDIR/real-la.after"
}
