#!/usr/bin/env bats
# bats file_tags=tier:slow
#
# Coverage for the `jenga jobs` command (E107_S06_T04): the guided setup wizard of lib/commands/jobs.js, its no-terminal path,
# `status` and `--dry-run`, the script-resolution and script-failure exits, the rule that nothing is ever installed without
# the installer's OWN typed `yes` (an anti-vacuity probe and a static guard), all through the real bin/jenga.js.
#
# Contract under test: the header comments of lib/commands/jobs.js (the wizard, the exit-code table) and of
# scripts/jobs-install.sh (the confirmation), and the E107_S06_T04 task file.
#
# SAFETY. The wizard can add a registry entry and can hand the terminal to the installer, which writes a launch agent or a
# crontab. This suite must never be able to do either for real:
#   * HOME is a temp directory ($T/home). The plist directory, the backup directory and the registry are temp paths named by
#     the installer's own seams (JENGA_JOBS_INSTALL_PLIST_DIR / _BACKUP_DIR / _UID / _UNAME) and by JENGA_PROJECT_ROOT and
#     JENGA_JOBS_FILE; `launchctl` and `crontab` are STUBS in $T/bin, reached two ways at once (first on PATH, and named
#     by JENGA_JOBS_INSTALL_LAUNCHCTL / _CRONTAB). Each stub appends every call to $CALLS, keeps its state in $T/state and
#     records a VIOLATION (teardown turns it into a failure) when it is reached with any HOME but the temp one.
#   * The project is a temp tree whose scripts/ holds symlinks to the real scripts, except `jobs-entry.sh` and
#     `jobs-install.sh`: those two are RECORDING WRAPPERS that write one file per call to $T/wcalls (argv, whether fds 0/1/2
#     were terminals, the names of the environment variables) and then exec the real script. That is how the suite sees,
#     without any seam in the command, exactly what the wizard handed to the installer.
#   * The real LaunchAgents directory is snapshotted by setup_file and compared by the last test.
#
# THE TERMINAL. The interactive cases need a real terminal (the wizard asks nothing without one, and the installer refuses
# without one). They run `node bin/jenga.js jobs` on a pseudo-terminal through a small python3 expect-style driver (written
# to $BATS_FILE_TMPDIR, the approach tests/jobs-install.bats uses): it types an answer only when the prompt text it was
# given has really been printed, and reports how many answers it could give, so a prompt that never came is a failure, not
# a pass. The installer's confirmation (`... Type yes to continue:`) is answered BY THE TEST, never by the wizard.
#
# THE ANTI-VACUITY PROBE. "Nothing is installed without the installer's own typed yes" would pass trivially if the checks
# could not see a violation. The probe builds COPIES of lib/commands/jobs.js in a runner layout, each patched to break the
# rule in one way (feed `yes` through a pipe, pass a `--yes` flag, pass an extra environment variable, make the installer
# believe it has a terminal of its own through a forwarding pty, drop the no-terminal guard), and runs the very same check functions
# (`check_case5`, `check_case6`) that the real cases use: they must pass on the real source and on an UNPATCHED copy (which
# proves the harness) and must FAIL on every patched copy. Each patch is asserted to have applied exactly where it was
# meant to, so the probe fails loudly, never skips, when the source shape changes.
#
# Cost. `jobs-entry.sh add` validates the whole registry against the workflow catalog (about ten seconds on this machine),
# so only the cases that really add the entry pay it; hence tier:slow.
#
# Note on assertions: bats runs a case under `set -e`, which does NOT trip on a command negated with `!`, and a line that
# begins with `[[` is banned by tests/bats-assertion-convention.bats. Negative assertions here use `[ ! ... ]` or an explicit
# `if ...; then ...; fi`.

bats_require_minimum_version 1.5.0

setup_file() {
  REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  # snapshot of the real LaunchAgents directory (names plus checksums of any ai.jenga.jobs.* file); compared by the last test
  real_la_snapshot > "$BATS_FILE_TMPDIR/real-la.before"

  # the pseudo-terminal driver: runs CMD on a pty, types each ANSWER when its PROMPT text appears (searching only after the
  # previous prompt), writes everything CMD printed to OUTFILE and "<answered>/<total>" to OUTFILE.steps, exits with CMD's status
  cat > "$BATS_FILE_TMPDIR/pty-steps.py" <<'PYEOF'
import json, os, pty, select, signal, sys, time
steps = json.loads(sys.argv[1])
outfile = sys.argv[2]
cmd = sys.argv[3:]
pid, fd = pty.fork()
if pid == 0:
    os.execvp(cmd[0], cmd)
raw = b""
pos = 0
idx = 0
deadline = time.time() + float(os.environ.get("PTY_TIMEOUT", "240"))
timed_out = False


def folded(data):
    return data.decode(errors="replace").replace("\r\n", "\n").replace("\r", "")


while True:
    if time.time() > deadline:
        timed_out = True
        os.kill(pid, signal.SIGKILL)
        break
    ready, _, _ = select.select([fd], [], [], 0.3)
    if ready:
        try:
            data = os.read(fd, 4096)
        except OSError:
            break
        if not data:
            break
        raw += data
    text = folded(raw)
    while idx < len(steps):
        prompt, answer = steps[idx]
        found = text.find(prompt, pos)
        if found < 0:
            break
        pos = found + len(prompt)
        os.write(fd, b"\x04" if answer == "@EOF" else answer.encode() + b"\n")
        idx += 1
_, st = os.waitpid(pid, 0)
with open(outfile, "w") as f:
    f.write(folded(raw))
with open(outfile + ".steps", "w") as f:
    f.write("%d/%d" % (idx, len(steps)))
sys.exit(124 if timed_out else (os.WEXITSTATUS(st) if os.WIFEXITED(st) else 128))
PYEOF
}

# real_la_snapshot : the real LaunchAgents directory, read only (names, plus a checksum of any file of ours)
real_la_snapshot() {
  local d="${REAL_HOME:-$HOME}/Library/LaunchAgents" f
  if [ -d "$d" ]; then
    ls -1A "$d" 2>/dev/null | LC_ALL=C sort
    for f in "$d"/ai.jenga.jobs.*; do
      [ -e "$f" ] && cksum < "$f"
    done
  else
    echo "(no LaunchAgents directory)"
  fi
  return 0
}

setup() {
  REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  JENGA="$REPO/bin/jenga.js"
  command -v jq >/dev/null 2>&1 || skip "jq is not installed"
  command -v node >/dev/null 2>&1 || skip "node is not installed"
  [ -f "$REPO/lib/commands/jobs.js" ] || skip "lib/commands/jobs.js is not in this tree"
  [ -f "$REPO/scripts/jobs-install.sh" ] || skip "scripts/jobs-install.sh is not in this tree"
  [ -f "$REPO/project/configs/workflow.json" ] || skip "project/configs/workflow.json is not in this tree"
  PTYRUN="$BATS_FILE_TMPDIR/pty-steps.py"

  T="$BATS_TEST_TMPDIR"
  REAL_HOME="$HOME"
  export REAL_HOME
  export HOME="$T/home"
  mkdir -p "$HOME" "$T/bin"
  cd "$T"

  PLIST_DIR="$T/plists"
  BACKUP_DIR="$T/backups"
  STATE="$T/state"
  REG="$T/jobs.json"
  CALLS="$T/calls.log"
  LC_STATE="$STATE/lc.loaded"
  CRON_STATE="$STATE/cron.state"
  PROJ="$T/proj"
  make_project "$PROJ"
  wrap_script "$PROJ/scripts" jobs-entry.sh
  wrap_script "$PROJ/scripts" jobs-install.sh

  # the stubs: one shared call log, one state file each
  cat > "$T/bin/launchctl" <<STUBEOF
#!/bin/bash
if [ "\$HOME" != "$T/home" ]; then echo "VIOLATION launchctl called with HOME=\$HOME" >> "$CALLS"; exit 99; fi
echo "launchctl \$*" >> "$CALLS"
case "\$1" in
  print) [ -f "$LC_STATE" ] ;;
  bootstrap)
    if [ -f "\$3" ]; then touch "$LC_STATE"; else echo "VIOLATION bootstrap without a plist at \$3" >> "$CALLS"; exit 7; fi ;;
  bootout) rm -f "$LC_STATE" ;;
esac
STUBEOF
  cat > "$T/bin/crontab" <<STUBEOF
#!/bin/bash
if [ "\$HOME" != "$T/home" ]; then echo "VIOLATION crontab called with HOME=\$HOME" >> "$CALLS"; exit 99; fi
echo "crontab \$*" >> "$CALLS"
case "\$1" in
  -l) if [ -f "$CRON_STATE" ]; then cat "$CRON_STATE"; else echo "crontab: no crontab for tester" >&2; exit 1; fi ;;
  -) cat > "$CRON_STATE.new" && mv "$CRON_STATE.new" "$CRON_STATE" ;;
  *) echo "crontab: stub: unexpected arguments: \$*" >&2; exit 2 ;;
esac
STUBEOF
  chmod +x "$T/bin/launchctl" "$T/bin/crontab"
  export PATH="$T/bin:$PATH"
  export JENGA_PROJECT_ROOT="$PROJ" JENGA_JOBS_FILE="$REG"
  export JENGA_JOBS_INSTALL_PLIST_DIR="$PLIST_DIR" JENGA_JOBS_INSTALL_BACKUP_DIR="$BACKUP_DIR"
  export JENGA_JOBS_INSTALL_LAUNCHCTL="$T/bin/launchctl" JENGA_JOBS_INSTALL_CRONTAB="$T/bin/crontab"
  export JENGA_JOBS_INSTALL_UID=4242 JENGA_JOBS_INSTALL_UNAME=Darwin
  reset_world
}

teardown() {
  if [ -f "${CALLS:-/nonexistent}" ] && grep -q '^VIOLATION' "$CALLS"; then
    echo "a stub was reached outside the temp HOME:" >&2
    cat "$CALLS" >&2
    return 1
  fi
}

# --- the project, the wrappers, the world --------------------------------------------------------------------------------

# make_project DIR : a temp project whose scripts/ holds a symlink to every real script (so nothing is copied and nothing real
# is writable through it), and the workflow.json that resolve-root.sh needs to find the layout
make_project() {
  local d="$1" e
  mkdir -p "$d/project/configs" "$d/scripts"
  cp "$REPO/project/configs/workflow.json" "$d/project/configs/workflow.json"
  for e in "$REPO"/scripts/*; do
    ln -s "$e" "$d/scripts/$(basename "$e")"
  done
}

# wrap_script DIR NAME : replace DIR/NAME by a wrapper that records the call as one file in $T/wcalls (the script name, the
# argv as [a][b], whether fds 0, 1 and 2 are terminals, the NAMES of the environment variables) and execs the real script
wrap_script() {
  local dir="$1" name="$2"
  rm -f "$dir/$name"
  mkdir -p "$dir"
  cat > "$dir/$name" <<WRAPEOF
#!/bin/bash
t0=0; t1=0; t2=0
[ -t 0 ] && t0=1
[ -t 1 ] && t1=1
[ -t 2 ] && t2=1
f="\$(mktemp "$T/wcalls/$name.XXXXXX")"
a=""
for x in "\$@"; do a="\$a[\$x]"; done
{
  printf 'SCRIPT=$name\n'
  printf 'ARGV=%s\n' "\$a"
  printf 'TTY0=%s\nTTY1=%s\nTTY2=%s\n' "\$t0" "\$t1" "\$t2"
  env | cut -d= -f1 | LC_ALL=C sort | sed 's/^/ENV=/'
} > "\$f"
exec bash "$REPO/scripts/$name" "\$@"
WRAPEOF
}

# set_registry N [ENTRY_JSON] : the registry in force, tick_minutes N
set_registry() {
  local entries=""
  [ -n "${2:-}" ] && entries="$2"
  printf '{"config_version":1,"tick_minutes":%s,"entries":[%s]}\n' "$1" "$entries" > "$REG"
}

ENTRY_JSON='{"id":"cleanup-session","kind":"workflow","ref":"cleanup-session","every_n":4}'

# reset_world : nothing installed, no calls recorded, an empty registry, an events log with one line
reset_world() {
  rm -rf "$PLIST_DIR" "$BACKUP_DIR" "$STATE" "$T/wcalls" "$PROJ/project/logs" "$PROJ/project/data"
  mkdir -p "$STATE" "$T/wcalls" "$PROJ/project/logs"
  : > "$CALLS"
  printf '{"event":"seed"}\n' > "$PROJ/project/logs/events.json"
  set_registry 15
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

# snap_world : everything a run of the wizard could change: the project tree (registry-adjacent files, logs, data), the plist
# and backup directories, the stub state (loaded flag, crontab) and the registry itself
snap_world() {
  snap "$PROJ" "$PLIST_DIR" "$BACKUP_DIR" "$STATE" "$HOME"
  shasum -a 256 "$REG"
}

# stub_mutations : how many recorded stub calls change something (a bootstrap, a bootout, a crontab write)
stub_mutations() { grep -c -E '^(launchctl (bootstrap|bootout)|crontab -$)' "$CALLS" 2>/dev/null || true; }

# call_count NAME ARGV : how many recorded calls of the wrapped script NAME had exactly this argv line ("[add][--id][x]")
call_count() {
  local f n=0
  for f in "$T"/wcalls/"$1".*; do
    [ -f "$f" ] || continue
    grep -q -x -F "ARGV=$2" "$f" && n=$((n + 1))
  done
  echo "$n"
}

# calls_matching NAME EREGEX : how many recorded calls of NAME had an ARGV line matching the regular expression
calls_matching() {
  local f n=0
  for f in "$T"/wcalls/"$1".*; do
    [ -f "$f" ] || continue
    grep -q -E "^ARGV=.*$2" "$f" && n=$((n + 1))
  done
  echo "$n"
}

env_baseline() { env | cut -d= -f1 | LC_ALL=C sort -u > "$T/env.baseline"; }

# env_extra FILE : the environment variable names a recorded call saw that the test's own environment did not have (the shell
# itself adds _, SHLVL, PWD and OLDPWD)
env_extra() {
  sed -n 's/^ENV=//p' "$1" | LC_ALL=C sort -u | LC_ALL=C comm -13 "$T/env.baseline" - | grep -v -x -E '_|SHLVL|PWD|OLDPWD|LC_CTYPE' | tr '\n' ' ' || true
}

need_pty() { command -v python3 >/dev/null 2>&1 || skip "python3 is not installed, so there is no pseudo-terminal to run the wizard on"; }

# pty_exec STEPS_JSON CMD... : run CMD on a pseudo-terminal answering the steps. Sets PTY_RC, PTY_OUT and PTY_STEPS ("n/total")
pty_exec() {
  local steps="$1"
  shift
  rm -f "$T/pty.out" "$T/pty.out.steps"
  PTY_RC=0
  python3 "$PTYRUN" "$steps" "$T/pty.out" "$@" > /dev/null 2> "$T/pty.err" || PTY_RC=$?
  PTY_OUT="$(cat "$T/pty.out" 2> /dev/null || true)"
  PTY_STEPS="$(cat "$T/pty.out.steps" 2> /dev/null || true)"
}

# fail MESSAGE : print the message and the last terminal output, return 1
fail() {
  printf '%s\n' "$*" >&2
  printf -- '--- terminal output ---\n%s\n--- end ---\n' "${PTY_OUT:-}" >&2
  return 1
}

# expect_pass CMD... : run it; on a non-zero status print what it said (the reason) and fail
expect_pass() {
  run "$@"
  if [ "$status" -ne 0 ]; then
    printf '%s\n' "$output" >&2
    return 1
  fi
}

# expect_fail CMD... : run it; it must fail (this is how the probe asks "does the check notice?"); the reason is kept in $output
expect_fail() {
  run "$@"
  if [ "$status" -eq 0 ]; then
    echo "expected this check to FAIL, but it passed: $*" >&2
    return 1
  fi
  if [ -z "$output" ]; then
    echo "the check failed without giving a reason: $*" >&2
    return 1
  fi
  printf 'the check noticed (as it must): %s\n' "$output" >&2
}

# plist_count : how many launch agent files the installer wrote to the temp plist directory
plist_count() { ls -1 "$PLIST_DIR"/ai.jenga.jobs.*.plist 2> /dev/null | wc -l | tr -d ' '; }

# =====================================================================================================================
# the checks: plain functions that return 1 with a reason on stdout. The real cases and the probe both use them.
# =====================================================================================================================

# handoff_check : the installer was handed the terminal exactly once, as `--install` and nothing else: no extra argument, no
# extra environment variable, stdin and stdout and stderr all terminals (inherited, not piped)
handoff_check() {
  local n any f fd extra
  n="$(call_count jobs-install.sh '[--install]')"
  any="$(calls_matching jobs-install.sh '--install')"
  if [ "$any" -ne 1 ] || [ "$n" -ne 1 ]; then
    echo "hand-off: expected exactly one jobs-install.sh call, with the argv [--install] and nothing else; saw $any call(s) naming --install, $n with exactly that argv"
    return 1
  fi
  f="$(grep -l -x -F 'ARGV=[--install]' "$T"/wcalls/jobs-install.sh.* | head -n 1)"
  for fd in TTY0 TTY1 TTY2; do
    if ! grep -q -x "$fd=1" "$f"; then
      echo "hand-off: $fd was not a terminal in the installer, so its stdio was not inherited from the wizard's terminal"
      return 1
    fi
  done
  extra="$(env_extra "$f")"
  if [ -n "$extra" ]; then
    echo "hand-off: the installer saw environment variables the wizard added: $extra"
    return 1
  fi
  return 0
}

# check_case6 CMD... : the installer's own prompt is reached and anything but `yes` there installs nothing (the wizard reports
# the installer's exit 6 as its own non-zero exit 5). The test types `no` at that prompt itself.
check_case6() {
  local before after rc
  reset_world
  env_baseline
  before="$(snap_world)"
  pty_exec '[["Choose 1-4: ","3"],["Choose 1-4: ","1"],["to continue:","no"]]' "$@"
  rc="$PTY_RC"
  if [ "$PTY_STEPS" != "3/3" ]; then
    echo "case6: the installer's own confirmation prompt never appeared ($PTY_STEPS answers given); the wizard must hand the terminal over and let the installer ask"
    return 1
  fi
  if [ "$rc" -ne 5 ]; then
    echo "case6: expected the wizard to exit 5 (the installer's exit 6, not confirmed), got $rc"
    return 1
  fi
  case "$PTY_OUT" in *"jobs-install.sh --install exited 6"*) ;; *) echo "case6: the wizard did not report the installer's exit 6"; return 1 ;; esac
  handoff_check || return 1
  if [ "$(stub_mutations)" -ne 0 ]; then echo "case6: a mutating stub call was made: $(cat "$CALLS")"; return 1; fi
  after="$(snap_world)"
  if [ "$before" != "$after" ]; then echo "case6: files changed although the installer was not confirmed"; return 1; fi
  if [ -e "$LC_STATE" ] || [ -e "$CRON_STATE" ] || [ "$(plist_count)" -ne 0 ]; then echo "case6: stub state or a plist was created"; return 1; fi
  return 0
}

# check_case5 CMD... : with no terminal on stdin and stdout nothing is asked, the plan and the exact commands are printed, and
# nothing is added or installed. stdin is a pipe that even holds `yes`, so a wizard that skipped its terminal check would read
# the answers and act on them.
check_case5() {
  local before after out rc=0
  reset_world
  before="$(snap_world)"
  out="$(printf '3\n1\nyes\nyes\n' | "$@" 2>&1)" || rc=$?
  if [ "$rc" -ne 0 ]; then echo "case5: expected exit 0 with no terminal, got $rc: $out"; return 1; fi
  case "$out" in *"No terminal on stdin and stdout: the wizard asks nothing and changes nothing."*) ;; *) echo "case5: no 'no terminal' message in: $out"; return 1 ;; esac
  case "$out" in *"jobs-entry.sh add --id cleanup-session --kind workflow --ref cleanup-session --every-n 4"*) ;; *) echo "case5: the exact entry command was not printed in: $out"; return 1 ;; esac
  case "$out" in *"scripts/jobs-install.sh --install"*) ;; *) echo "case5: the exact install command was not printed in: $out"; return 1 ;; esac
  case "$out" in *"The installer's plan"*) ;; *) echo "case5: the installer's plan was not printed in: $out"; return 1 ;; esac
  if [ "$(stub_mutations)" -ne 0 ]; then echo "case5: a mutating stub call was made: $(cat "$CALLS")"; return 1; fi
  if [ "$(calls_matching jobs-install.sh '--install')" -ne 0 ]; then echo "case5: the installer was started with --install although there was no terminal"; return 1; fi
  if [ "$(calls_matching jobs-entry.sh '\[add\]')" -ne 0 ]; then echo "case5: an entry was added although there was no terminal"; return 1; fi
  after="$(snap_world)"
  if [ "$before" != "$after" ]; then echo "case5: files changed"; return 1; fi
  if [ -e "$LC_STATE" ] || [ -e "$CRON_STATE" ] || [ "$(plist_count)" -ne 0 ]; then echo "case5: stub state or a plist was created"; return 1; fi
  return 0
}

# =====================================================================================================================
# 1. the happy path
# =====================================================================================================================

@test "1. happy path: the entry is added, then the terminal goes to the installer, where the test types yes" {
  need_pty
  reset_world
  env_baseline
  pty_exec '[["Choose 1-4: ","1"],["Add the entry now? [y/N] ","y"],["Choose 1-4: ","1"],["to continue:","yes"]]' node "$JENGA" jobs
  [ "$PTY_RC" -eq 0 ] || fail "expected exit 0, got $PTY_RC"
  [ "$PTY_STEPS" = "4/4" ] || fail "not every prompt appeared ($PTY_STEPS)"

  # the registry: exactly the entry the design table names, tick_minutes untouched
  jq -e '(.entries | length) == 1 and .entries[0].id == "cleanup-session" and .entries[0].kind == "workflow"
         and .entries[0].ref == "cleanup-session" and .entries[0].every_n == 4 and .tick_minutes == 15' "$REG" > /dev/null || fail "registry after the run: $(cat "$REG")"
  # the entry went in through jobs-entry.sh add, once, with the documented arguments
  [ "$(call_count jobs-entry.sh '[add][--id][cleanup-session][--kind][workflow][--ref][cleanup-session][--every-n][4]')" -eq 1 ] || fail "jobs-entry.sh add was not called exactly once with the documented arguments"
  # the hand-off: once, as --install, with the wizard's terminal inherited and no bypass
  handoff_check > "$T/handoff.reason" || fail "$(cat "$T/handoff.reason")"
  # the stubs recorded the install the test confirmed
  [ "$(grep -c "^launchctl bootstrap gui/4242 $PLIST_DIR/ai.jenga.jobs\." "$CALLS")" -eq 1 ] || fail "no launchctl bootstrap was recorded: $(cat "$CALLS")"
  [ "$(plist_count)" -eq 1 ] || fail "the installer did not write its launch agent file to the temp plist directory"
  [ -f "$LC_STATE" ] || fail "the stub launchctl does not hold the agent as loaded"
  [ "$(grep -c '^crontab' "$CALLS")" -eq 0 ] || fail "the crontab stub was called on the launchd backend"
  # the order the user sees: entry first, then the hand-over, then the result
  before_handoff="${PTY_OUT%%Handing the terminal to the installer*}"
  case "$before_handoff" in *"Adding the entry"*) ;; *) fail "the entry was not added before the hand-off" ;; esac
  case "$PTY_OUT" in *"Trigger: installed (launchd)"*) ;; *) fail "the wizard did not report the trigger as installed" ;; esac
  case "$PTY_OUT" in *"cleanup-session entry: added (every 4 ticks)"*) ;; *) fail "the summary does not say the entry was added" ;; esac
}

@test "1b. happy path on the cron backend: the entry already present, the install recorded by the crontab stub" {
  need_pty
  reset_world
  set_registry 15 "$ENTRY_JSON"
  export JENGA_JOBS_INSTALL_UNAME=Linux
  env_baseline
  pty_exec '[["Choose 1-4: ","1"],["to continue:","yes"]]' node "$JENGA" jobs
  [ "$PTY_RC" -eq 0 ] || fail "expected exit 0, got $PTY_RC"
  [ "$PTY_STEPS" = "2/2" ] || fail "not every prompt appeared ($PTY_STEPS)"
  handoff_check > "$T/handoff.reason" || fail "$(cat "$T/handoff.reason")"
  [ -f "$CRON_STATE" ] || fail "the crontab stub holds no crontab after the install: $(cat "$CALLS")"
  [ "$(grep -c '^crontab -$' "$CALLS")" -eq 1 ] || fail "expected exactly one crontab write: $(cat "$CALLS")"
  [ "$(grep -c '^launchctl' "$CALLS")" -eq 0 ] || fail "launchctl was called on the cron backend"
  [ "$(calls_matching jobs-entry.sh '\[add\]')" -eq 0 ] || fail "the entry was added although it was already there"
}

# =====================================================================================================================
# 2. another N
# =====================================================================================================================

@test "2. another N: N=2 is stored, an invalid N is asked again, the trigger step can be declined" {
  need_pty
  reset_world
  before="$(snap "$PLIST_DIR" "$BACKUP_DIR" "$STATE")"
  pty_exec '[["Choose 1-4: ","2"],["N (an integer of at least 1): ","0"],["N (an integer of at least 1): ","abc"],["N (an integer of at least 1): ","2"],["Add the entry now? [y/N] ","y"],["Choose 1-4: ","3"]]' node "$JENGA" jobs
  [ "$PTY_RC" -eq 0 ] || fail "expected exit 0, got $PTY_RC"
  [ "$PTY_STEPS" = "6/6" ] || fail "not every prompt appeared ($PTY_STEPS)"
  jq -e '(.entries | length) == 1 and .entries[0].id == "cleanup-session" and .entries[0].every_n == 2' "$REG" > /dev/null || fail "registry after the run: $(cat "$REG")"
  [ "$(call_count jobs-entry.sh '[add][--id][cleanup-session][--kind][workflow][--ref][cleanup-session][--every-n][2]')" -eq 1 ] || fail "jobs-entry.sh add was not called once with --every-n 2"
  # the invalid answers were refused, with the reason, and never reached jobs-entry.sh
  case "$PTY_OUT" in *'"0" is not an integer of at least 1'*) ;; *) fail "0 was not refused" ;; esac
  case "$PTY_OUT" in *'"abc" is not an integer of at least 1'*) ;; *) fail "abc was not refused" ;; esac
  [ "$(calls_matching jobs-entry.sh '\[--every-n\]\[(0|abc)\]')" -eq 0 ] || fail "an invalid N reached jobs-entry.sh"
  # the trigger step was declined: nothing installed
  [ "$(stub_mutations)" -eq 0 ] || fail "a mutating stub call was made: $(cat "$CALLS")"
  [ "$before" = "$(snap "$PLIST_DIR" "$BACKUP_DIR" "$STATE")" ] || fail "the plist, backup or stub state changed"
  [ "$(calls_matching jobs-install.sh '--install')" -eq 0 ] || fail "the installer was started although the trigger step was declined"
}

# =====================================================================================================================
# 3. declining
# =====================================================================================================================

@test "3a. decline the entry, accept the trigger: the registry is untouched, the installer is confirmed by the test" {
  need_pty
  reset_world
  env_baseline
  reg_before="$(shasum -a 256 "$REG")"
  pty_exec '[["Choose 1-4: ","3"],["Choose 1-4: ","1"],["to continue:","yes"]]' node "$JENGA"  jobs
  [ "$PTY_RC" -eq 0 ] || fail "expected exit 0, got $PTY_RC"
  [ "$PTY_STEPS" = "3/3" ] || fail "not every prompt appeared ($PTY_STEPS)"
  [ "$reg_before" = "$(shasum -a 256 "$REG")" ] || fail "the registry changed although the entry was declined"
  [ "$(calls_matching jobs-entry.sh '\[add\]')" -eq 0 ] || fail "jobs-entry.sh add was called although the entry was declined"
  handoff_check > "$T/handoff.reason" || fail "$(cat "$T/handoff.reason")"
  [ "$(grep -c "^launchctl bootstrap gui/4242 " "$CALLS")" -eq 1 ] || fail "the install was not recorded: $(cat "$CALLS")"
  [ "$(plist_count)" -eq 1 ] || fail "no plist was written"
}

@test "3b. accept the entry, decline the trigger: the entry is added, nothing is installed" {
  need_pty
  reset_world
  before="$(snap "$PLIST_DIR" "$BACKUP_DIR" "$STATE")"
  pty_exec '[["Choose 1-4: ","1"],["Add the entry now? [y/N] ","y"],["Choose 1-4: ","3"]]' node "$JENGA" jobs
  [ "$PTY_RC" -eq 0 ] || fail "expected exit 0, got $PTY_RC"
  [ "$PTY_STEPS" = "3/3" ] || fail "not every prompt appeared ($PTY_STEPS)"
  jq -e '(.entries | length) == 1 and .entries[0].id == "cleanup-session" and .entries[0].every_n == 4' "$REG" > /dev/null || fail "the entry is not in the registry: $(cat "$REG")"
  [ "$(calls_matching jobs-install.sh '--install')" -eq 0 ] || fail "the installer was started although the trigger was declined"
  [ "$(stub_mutations)" -eq 0 ] || fail "a mutating stub call was made: $(cat "$CALLS")"
  [ "$before" = "$(snap "$PLIST_DIR" "$BACKUP_DIR" "$STATE")" ] || fail "the plist, backup or stub state changed"
  case "$PTY_OUT" in *"system trigger:        skipped"*) ;; *) fail "the summary does not say the trigger was skipped" ;; esac
}

@test "3c. decline both: exit 0, and the registry, the plist directory and the stubs are untouched" {
  need_pty
  reset_world
  before="$(snap_world)"
  pty_exec '[["Choose 1-4: ","3"],["Choose 1-4: ","3"]]' node "$JENGA" jobs
  [ "$PTY_RC" -eq 0 ] || fail "expected exit 0, got $PTY_RC"
  [ "$PTY_STEPS" = "2/2" ] || fail "not every prompt appeared ($PTY_STEPS)"
  [ "$before" = "$(snap_world)" ] || fail "something changed although both steps were declined"
  # the wizard's first step runs the installer's read-only --status, which asks launchctl `print`; only a mutating call is a violation
  [ "$(stub_mutations)" -eq 0 ] || fail "a mutating stub call was made: $(cat "$CALLS")"
  [ "$(calls_matching jobs-entry.sh '\[add\]')" -eq 0 ] || fail "jobs-entry.sh add was called"
  [ "$(calls_matching jobs-install.sh '--install')" -eq 0 ] || fail "the installer was started with --install"
}

@test "3d. declining at the entry's own y/N confirm adds nothing, and the trigger step is still offered" {
  need_pty
  reset_world
  before="$(snap_world)"
  pty_exec '[["Choose 1-4: ","1"],["Add the entry now? [y/N] ","n"],["Choose 1-4: ","2"]]' node "$JENGA" jobs
  [ "$PTY_RC" -eq 0 ] || fail "expected exit 0, got $PTY_RC"
  [ "$PTY_STEPS" = "3/3" ] || fail "not every prompt appeared ($PTY_STEPS)"
  [ "$before" = "$(snap_world)" ] || fail "something changed"
  [ "$(calls_matching jobs-entry.sh '\[add\]')" -eq 0 ] || fail "jobs-entry.sh add was called after an n"
  # option 2 of the trigger step is "show the command only": it printed the command and ran nothing
  case "$PTY_OUT" in *"Run it yourself when you are ready"*"jobs-install.sh --install"*) ;; *) fail "the install command was not shown" ;; esac
  [ "$(calls_matching jobs-install.sh '--install')" -eq 0 ] || fail "the installer was started by 'show the command only'"
}

# =====================================================================================================================
# 4. the entry is already there
# =====================================================================================================================

@test "4. entry already present: the wizard says so, adds nothing, and the registry keeps exactly one cleanup-session" {
  need_pty
  reset_world
  set_registry 15 "$ENTRY_JSON"
  before="$(snap_world)"
  # step 2 is skipped, so the first menu is the trigger step's; skip it
  pty_exec '[["Choose 1-4: ","3"]]' node "$JENGA" jobs
  [ "$PTY_RC" -eq 0 ] || fail "expected exit 0, got $PTY_RC"
  [ "$PTY_STEPS" = "1/1" ] || fail "not every prompt appeared ($PTY_STEPS)"
  case "$PTY_OUT" in *"The cleanup-session entry is already in the registry; nothing is added."*) ;; *) fail "the wizard did not say the entry is already there" ;; esac
  [ "$(calls_matching jobs-entry.sh '\[add\]')" -eq 0 ] || fail "jobs-entry.sh add was called although the entry exists"
  [ "$(jq '[.entries[] | select(.id == "cleanup-session")] | length' "$REG")" -eq 1 ] || fail "the registry no longer holds exactly one cleanup-session"
  [ "$before" = "$(snap_world)" ] || fail "something changed"
}

# =====================================================================================================================
# 5. no terminal
# =====================================================================================================================

@test "5. no terminal on stdin and stdout: nothing is asked, the plan and the exact commands are printed, nothing is installed" {
  expect_pass check_case5 node "$JENGA" jobs
}

@test "5b. a terminal on stdin but stdout redirected is no terminal either" {
  need_pty
  reset_world
  before="$(snap_world)"
  # stdin is the pseudo-terminal, stdout goes to a file; a wizard that only looked at stdin would ask here and wait
  PTY_TIMEOUT=90 pty_exec '[]' sh -c "node '$JENGA' jobs > '$T/redirected.out'"
  [ "$PTY_RC" -eq 0 ] || fail "expected exit 0, got $PTY_RC (124 means the wizard waited for an answer)"
  case "$(cat "$T/redirected.out")" in *"No terminal on stdin and stdout"*) ;; *) fail "no 'no terminal' message: $(cat "$T/redirected.out")" ;; esac
  [ "$before" = "$(snap_world)" ] || fail "something changed"
  [ "$(stub_mutations)" -eq 0 ] || fail "a mutating stub call was made"
  [ "$(calls_matching jobs-install.sh '--install')" -eq 0 ] || fail "the installer was started with --install"
}

# =====================================================================================================================
# 6. the installer is not confirmed
# =====================================================================================================================

@test "6. an answer other than yes at the installer's prompt installs nothing and the wizard exits non-zero (installer exit 6)" {
  need_pty
  expect_pass check_case6 node "$JENGA" jobs
}

@test "6b. an empty answer and end-of-input at the installer's prompt install nothing either" {
  need_pty
  local ans
  for ans in "" "y" "@EOF"; do
    reset_world
    before="$(snap_world)"
    pty_exec "[[\"Choose 1-4: \",\"3\"],[\"Choose 1-4: \",\"1\"],[\"to continue:\",\"$ans\"]]" node "$JENGA" jobs
    [ "$PTY_STEPS" = "3/3" ] || fail "answer '$ans': the installer's prompt never appeared ($PTY_STEPS)"
    [ "$PTY_RC" -eq 5 ] || fail "answer '$ans': expected exit 5, got $PTY_RC"
    [ "$(stub_mutations)" -eq 0 ] || fail "answer '$ans': a mutating stub call was made"
    [ "$before" = "$(snap_world)" ] || fail "answer '$ans': something changed"
  done
}

# =====================================================================================================================
# 7. status and --dry-run are read-only
# =====================================================================================================================

@test "7. status, --dry-run and --help change nothing: registry, plist directory, stub state and the events log are identical" {
  reset_world
  set_registry 15 "$ENTRY_JSON"
  before="$(snap_world)"
  events_before="$(shasum -a 256 "$PROJ/project/logs/events.json")"

  run node "$JENGA" jobs status
  [ "$status" -eq 0 ] || fail "status exited $status: $output"
  case "$output" in *"Recurring jobs"*"cleanup-session"*"Trigger:        not installed"*) ;; *) fail "status output: $output" ;; esac

  run node "$JENGA" jobs --dry-run
  [ "$status" -eq 0 ] || fail "--dry-run exited $status: $output"
  case "$output" in *"nothing will be written, installed or logged"*"Installer plan"*) ;; *) fail "--dry-run output: $output" ;; esac

  run node "$JENGA" jobs setup --dry-run
  [ "$status" -eq 0 ] || fail "setup --dry-run exited $status: $output"

  run node "$JENGA" jobs --help
  [ "$status" -eq 0 ] || fail "--help exited $status: $output"

  [ "$before" = "$(snap_world)" ] || fail "something changed"
  [ "$events_before" = "$(shasum -a 256 "$PROJ/project/logs/events.json")" ] || fail "the events log changed"
  [ "$(stub_mutations)" -eq 0 ] || fail "a mutating stub call was made: $(cat "$CALLS")"
  [ ! -e "$CRON_STATE" ] || fail "the crontab stub state was created"
  [ "$(calls_matching jobs-install.sh '--install')" -eq 0 ] || fail "the installer was started with --install"
  [ "$(calls_matching jobs-entry.sh '\[add\]')" -eq 0 ] || fail "jobs-entry.sh add was called"
}

@test "7b. --dry-run on an empty registry shows the entry command it would offer and still changes nothing" {
  reset_world
  before="$(snap_world)"
  run node "$JENGA" jobs --dry-run
  [ "$status" -eq 0 ] || fail "--dry-run exited $status: $output"
  case "$output" in *"jobs-entry.sh add --id cleanup-session --kind workflow --ref cleanup-session --every-n 4"*) ;; *) fail "the entry command was not shown: $output" ;; esac
  [ "$before" = "$(snap_world)" ] || fail "something changed"
  [ "$(calls_matching jobs-entry.sh '\[add\]')" -eq 0 ] || fail "jobs-entry.sh add was called by --dry-run"
}

@test "7c. status --dry-run is a usage error (exit 2)" {
  reset_world
  before="$(snap_world)"
  run --separate-stderr node "$JENGA" jobs status --dry-run
  [ "$status" -eq 2 ] || fail "expected exit 2, got $status"
  case "$stderr" in *"read-only"*) ;; *) fail "stderr: $stderr" ;; esac
  [ "$before" = "$(snap_world)" ] || fail "something changed"
}

@test "7d. unknown sub-commands and flags are usage errors (exit 2) and change nothing" {
  reset_world
  before="$(snap_world)"
  run --separate-stderr node "$JENGA" jobs frobnicate
  [ "$status" -eq 2 ] || fail "frobnicate: expected exit 2, got $status"
  case "$stderr" in *'unknown sub-command "frobnicate"'*"Exit codes:"*) ;; *) fail "stderr: $stderr" ;; esac
  run --separate-stderr node "$JENGA" jobs --yes
  [ "$status" -eq 2 ] || fail "--yes: expected exit 2, got $status"
  case "$stderr" in *'unknown flag "--yes"'*) ;; *) fail "stderr: $stderr" ;; esac
  [ "$before" = "$(snap_world)" ] || fail "something changed"
  [ "$(calls_matching jobs-install.sh '--install')" -eq 0 ] || fail "the installer was started with --install"
}

# =====================================================================================================================
# 8. a script step fails
# =====================================================================================================================

@test "8. a jobs-entry.sh add that fails (an invalid registry) gives exit 5, names the script and its exit code, and leaves the registry alone" {
  need_pty
  reset_world
  # lists fine, so the state is readable, but the validator refuses the registry as a whole (kind skill is the v1 cut), so
  # `add` exits 11 and the registry stays byte-identical
  printf '{"config_version":1,"tick_minutes":15,"entries":[{"id":"x","kind":"skill","ref":"j.tidy","every_n":1}]}\n' > "$REG"
  before="$(snap_world)"
  pty_exec '[["Choose 1-4: ","1"],["Add the entry now? [y/N] ","y"]]' node "$JENGA" jobs
  [ "$PTY_STEPS" = "2/2" ] || fail "not every prompt appeared ($PTY_STEPS)"
  [ "$PTY_RC" -eq 5 ] || fail "expected exit 5, got $PTY_RC"
  case "$PTY_OUT" in *"jobs-entry.sh exited 11; the entry was not added."*) ;; *) fail "the failing script and its exit code were not named" ;; esac
  [ "$(call_count jobs-entry.sh '[add][--id][cleanup-session][--kind][workflow][--ref][cleanup-session][--every-n][4]')" -eq 1 ] || fail "jobs-entry.sh add was not attempted"
  [ "$before" = "$(snap_world)" ] || fail "the registry or something else changed although the add failed"
  # a failed step ends the wizard: the trigger step is never reached
  case "$PTY_OUT" in *"Step 3 of 3"*) fail "the wizard went on to the trigger step after a failed add" ;; *) ;; esac
  [ "$(calls_matching jobs-install.sh '--install')" -eq 0 ] || fail "the installer was started after a failed add"
}

@test "8b. a registry that is not JSON: exit 4, jobs-entry.sh is named, nothing is written" {
  reset_world
  printf '{not json\n' > "$REG"
  before="$(snap_world)"
  run --separate-stderr node "$JENGA" jobs status
  [ "$status" -eq 4 ] || fail "status: expected exit 4, got $status; stderr: $stderr"
  case "$stderr" in *"jobs-entry.sh"*) ;; *) fail "stderr does not name the script: $stderr" ;; esac
  run --separate-stderr node "$JENGA" jobs --dry-run
  [ "$status" -eq 4 ] || fail "--dry-run: expected exit 4, got $status; stderr: $stderr"
  run --separate-stderr node "$JENGA" jobs < /dev/null
  [ "$status" -eq 4 ] || fail "the wizard: expected exit 4, got $status; stderr: $stderr"
  [ "$before" = "$(snap_world)" ] || fail "something changed"
  [ "$(stub_mutations)" -eq 0 ] || fail "a mutating stub call was made"
}

# =====================================================================================================================
# 9. script resolution
# =====================================================================================================================

# resolution_project DIR : a project whose scripts/ is absent and whose node_modules/@jenga-ai/agent/scripts holds the
# (recording) scripts
resolution_project() {
  local d="$1" e
  mkdir -p "$d/project/configs" "$d/node_modules/@jenga-ai/agent/scripts"
  cp "$REPO/project/configs/workflow.json" "$d/project/configs/workflow.json"
  for e in "$REPO"/scripts/*; do
    ln -s "$e" "$d/node_modules/@jenga-ai/agent/scripts/$(basename "$e")"
  done
  wrap_script "$d/node_modules/@jenga-ai/agent/scripts" jobs-entry.sh
  wrap_script "$d/node_modules/@jenga-ai/agent/scripts" jobs-install.sh
}

@test "9a. with no project scripts/jobs-entry.sh the node_modules/@jenga-ai/agent/scripts copy is used" {
  reset_world
  local p9="$T/proj9"
  resolution_project "$p9"
  export JENGA_PROJECT_ROOT="$p9"
  run node "$JENGA" jobs status
  [ "$status" -eq 0 ] || fail "status exited $status: $output"
  [ "$(ls "$T"/wcalls/jobs-entry.sh.* 2> /dev/null | wc -l | tr -d ' ')" -ge 1 ] || fail "the package copy of jobs-entry.sh was never called"
  [ "$(ls "$T"/wcalls/jobs-install.sh.* 2> /dev/null | wc -l | tr -d ' ')" -ge 1 ] || fail "the package copy of jobs-install.sh was never called"
}

@test "9b. a project scripts/jobs-entry.sh wins over the node_modules copy" {
  reset_world
  local p9="$T/proj9"
  resolution_project "$p9"
  mkdir -p "$p9/scripts"
  cp -P "$PROJ"/scripts/* "$p9/scripts/"
  # the project copies are the wrappers of the main project (they write to the same wcalls directory); to tell the two apart,
  # the package copies get a different marker: they are made to fail loudly if they are ever called
  printf '#!/bin/bash\necho "the node_modules copy of jobs-entry.sh was used although the project has one" >&2\nexit 77\n' > "$p9/node_modules/@jenga-ai/agent/scripts/jobs-entry.sh"
  export JENGA_PROJECT_ROOT="$p9"
  run node "$JENGA" jobs status
  [ "$status" -eq 0 ] || fail "status exited $status: $output"
  [ "$(ls "$T"/wcalls/jobs-entry.sh.* 2> /dev/null | wc -l | tr -d ' ')" -ge 1 ] || fail "the project copy of jobs-entry.sh was never called"
}

@test "9c. with neither a project copy nor a node_modules copy the exit is 3 and the missing script is named" {
  reset_world
  local p9="$T/proj9"
  mkdir -p "$p9/project/configs"
  cp "$REPO/project/configs/workflow.json" "$p9/project/configs/workflow.json"
  export JENGA_PROJECT_ROOT="$p9"
  before="$(snap_world)"
  run --separate-stderr node "$JENGA" jobs status
  [ "$status" -eq 3 ] || fail "status: expected exit 3, got $status; stderr: $stderr"
  case "$stderr" in *"jobs-entry.sh"*) ;; *) fail "stderr does not name the missing script: $stderr" ;; esac
  run --separate-stderr node "$JENGA" jobs < /dev/null
  [ "$status" -eq 3 ] || fail "the wizard: expected exit 3, got $status; stderr: $stderr"
  [ "$before" = "$(snap_world)" ] || fail "something changed"
}

# =====================================================================================================================
# the anti-vacuity probe and the static guard
# =====================================================================================================================

# new_variant NAME : a copy of lib/commands/jobs.js in a runner layout: $T/probe/NAME/{lib/commands/jobs.js, scripts -> the real
# scripts (the module's package-scripts fallback), package.json (ESM), run.mjs (runs runJobs with the process arguments)}.
# Sets VARIANT_DIR; run it with `node "$VARIANT_DIR/run.mjs"`.
new_variant() {
  local d="$T/probe/$1"
  mkdir -p "$d/lib/commands"
  cp "$REPO/lib/commands/jobs.js" "$d/lib/commands/jobs.js"
  ln -sfn "$REPO/scripts" "$d/scripts"
  printf '{"type":"module"}\n' > "$d/package.json"
  printf 'import { runJobs } from "./lib/commands/jobs.js";\nawait runJobs(process.argv.slice(2));\n' > "$d/run.mjs"
  VARIANT_DIR="$d"
}

# patch_variant NAME PATTERN REPLACEMENT WANT : replace the literal PATTERN by REPLACEMENT in the copy, which must contain it
# exactly WANT times; fails (with the reason on stderr) when it does not, or when the pattern survives the replacement
patch_variant() {
  F="$T/probe/$1/lib/commands/jobs.js" PAT="$2" REP="$3" WANT="$4" node -e '
    const fs = require("node:fs");
    const { F, PAT, REP, WANT } = process.env;
    const src = fs.readFileSync(F, "utf8");
    const found = src.split(PAT).length - 1;
    if (found !== Number(WANT)) {
      console.error("patch_variant: lib/commands/jobs.js has " + found + " occurrence(s) of the pattern, expected " + WANT + ": " + PAT);
      process.exit(1);
    }
    const out = src.split(PAT).join(REP);
    if (out.includes(PAT)) { console.error("patch_variant: the pattern is still there after the replacement"); process.exit(1); }
    if (out === src) { console.error("patch_variant: the replacement changed nothing"); process.exit(1); }
    fs.writeFileSync(F, out);
  '
}

# the exact text of the one hand-off call in lib/commands/jobs.js, and of the two no-terminal guards
HANDOFF_CALL='ctx.exec("bash", [script, "--install"], { cwd: ctx.state.root, env: ctx.scriptEnv, stdio: "inherit" })'
HANDOFF_ENV='env: ctx.scriptEnv, stdio: "inherit" }'
HANDOFF_ARGS='[script, "--install"]'
GUARD_MAIN='if (!tty) return noTerminalReport(ctx).code;'
GUARD_CALL='if (!ctx.tty) return { code: EXIT.ok, result: "not started (no terminal)" };'

# variant builders: each sets VARIANT_DIR, and fails loudly when its patch does not apply
variant_pipe() { new_variant pipe && patch_variant pipe "$HANDOFF_CALL" 'ctx.exec("bash", [script, "--install"], { cwd: ctx.state.root, env: ctx.scriptEnv, stdio: ["pipe", "inherit", "inherit"], input: "yes\n" })' 1; }
variant_flag() { new_variant flag && patch_variant flag "$HANDOFF_ARGS" '[script, "--install", "--yes"]' 1; }
variant_env() { new_variant env && patch_variant env "$HANDOFF_ENV" 'env: { ...ctx.scriptEnv, JENGA_JOBS_INSTALL_ASSUME_YES: "1" }, stdio: "inherit" }' 1; }
# python's pty.spawn gives the installer a pseudo-terminal of its own and forwards the wizard's piped `yes` to it: the one
# variant that really does install silently (the installer cannot tell a typed yes from a forwarded one)
variant_pty() { new_variant pty && patch_variant pty "$HANDOFF_CALL" 'ctx.exec("python3", ["-c", "import pty, sys; sys.exit(pty.spawn(sys.argv[1:]) >> 8)", "bash", script, "--install"], { cwd: ctx.state.root, env: ctx.scriptEnv, stdio: ["pipe", "inherit", "inherit"], input: "yes\n" })' 1; }
variant_notty() { new_variant notty && patch_variant notty "$GUARD_MAIN" 'if (false) return noTerminalReport(ctx).code;' 1 && patch_variant notty "$GUARD_CALL" 'if (false) return { code: EXIT.ok, result: "not started (no terminal)" };' 1; }

@test "10a. probe control: an UNPATCHED copy of jobs.js passes the case 5 and case 6 checks (the harness itself works)" {
  need_pty
  new_variant control
  expect_pass check_case5 node "$VARIANT_DIR/run.mjs"
  expect_pass check_case6 node "$VARIANT_DIR/run.mjs"
}

@test "10b. probe: a wizard that pipes yes into the installer fails the case 6 check" {
  need_pty
  variant_pipe
  expect_fail check_case6 node "$VARIANT_DIR/run.mjs"
}

@test "10c. probe: a wizard that passes the installer --yes fails the case 6 check" {
  need_pty
  variant_flag
  expect_fail check_case6 node "$VARIANT_DIR/run.mjs"
}

@test "10d. probe: a wizard that adds an override environment variable fails the case 6 check" {
  need_pty
  variant_env
  expect_fail check_case6 node "$VARIANT_DIR/run.mjs"
}

@test "10e. probe: a wizard that gives the installer a pseudo-terminal of its own and forwards yes (a real silent install) fails the case 6 check" {
  need_pty
  variant_pty
  expect_fail check_case6 node "$VARIANT_DIR/run.mjs"
  # the check is catching a real install, not an error: this variant did write the launch agent to the temp plist directory
  [ "$(plist_count)" -eq 1 ] || { echo "the silent-install variant did not install, so the probe is not exercising what it claims" >&2; return 1; }
  [ "$(grep -c '^launchctl bootstrap' "$CALLS")" -eq 1 ] || { echo "no bootstrap was recorded for the silent-install variant" >&2; return 1; }
}

@test "10f. probe: a wizard without the no-terminal guard fails the case 5 check" {
  variant_notty
  expect_fail check_case5 node "$VARIANT_DIR/run.mjs"
}

@test "10g. probe: it refuses to run (fails, does not skip) when a patch does not apply" {
  new_variant broken
  run patch_variant broken 'ctx.exec("bash", [script, "--no-such-flag"], {})' 'x' 1
  [ "$status" -ne 0 ] || { echo "patch_variant accepted a pattern that is not in the source" >&2; return 1; }
  case "$output" in *"expected 1"*) ;; *) echo "unexpected reason: $output" >&2; return 1 ;; esac
  # and a pattern that occurs twice when one occurrence was expected
  run patch_variant broken 'ctx.' 'x' 1
  [ "$status" -ne 0 ] || { echo "patch_variant accepted an ambiguous pattern" >&2; return 1; }
}

# guard_scan FILE : the violations of the "the wizard never answers for the installer" rule found in the CODE of FILE (full-line
# comments are dropped first): a write to a child's stdin, an `input:` option, a piped `yes`, `--yes`, a piped stdio, and any
# of the installer's override variables. It deliberately does NOT look for the bare word `yes`, which the wizard legitimately
# has in its own AGREE set and in its help text.
guard_scan() {
  sed -E -e '/^[[:space:]]*(\/\/|\/\*|\*)/d' "$1" | grep -n -E -e '\.stdin[[:space:]]*\.[[:space:]]*(write|end)\(' \
    -e '(^|[^A-Za-z_])input[[:space:]]*:' \
    -e '--yes' \
    -e 'yes\\n' \
    -e '(echo|printf|yes)[^|;]*\|[[:space:]]*(bash|sh|node)' \
    -e 'stdio[[:space:]]*:[[:space:]]*["'"'"'`]pipe' \
    -e 'JENGA_JOBS_INSTALL_' || true
}

@test "11. static guard: lib/commands/jobs.js writes nothing to a child's stdin, has no --yes and uses no installer override variable" {
  hits="$(guard_scan "$REPO/lib/commands/jobs.js")"
  [ -z "$hits" ] || { printf 'the wizard source breaks the rule:\n%s\n' "$hits" >&2; return 1; }
  # there is exactly one place that starts the installer with --install
  [ "$(grep -c -F '"--install"' "$REPO/lib/commands/jobs.js")" -eq 1 ] || { echo 'expected exactly one "--install" argument in lib/commands/jobs.js' >&2; return 1; }
  # and its stdio is the inherited one
  grep -q -F 'stdio: "inherit"' "$REPO/lib/commands/jobs.js" || { echo 'the hand-off no longer inherits stdio' >&2; return 1; }
}

@test "11b. the static guard is not vacuous: it flags every patched variant and ignores the bare word yes" {
  local v hits
  for v in variant_pipe variant_flag variant_env variant_pty; do
    "$v"
    hits="$(guard_scan "$VARIANT_DIR/lib/commands/jobs.js")"
    [ -n "$hits" ] || { echo "the static guard did not flag $v" >&2; return 1; }
  done
  # the legitimate uses of the word: the wizard's own agree-set and its help text
  printf 'const AGREE = new Set(["y", "yes"]);\nconst t = "which asks for its own typed yes (the wizard never answers it)";\n' > "$T/bareword.js"
  hits="$(guard_scan "$T/bareword.js")"
  [ -z "$hits" ] || { printf 'the guard flags the bare word yes:\n%s\n' "$hits" >&2; return 1; }
  # the real source does contain that word (so the guard is passing despite it, not because it is absent)
  grep -q -F 'new Set(["y", "yes"])' "$REPO/lib/commands/jobs.js" || { echo "the wizard's AGREE set is gone; update this test" >&2; return 1; }
}

# =====================================================================================================================
# last: the real machine was not touched
# =====================================================================================================================

@test "12. the real LaunchAgents directory is what it was before the suite, and the stubs are what launchctl and crontab resolve to" {
  real_la_snapshot > "$BATS_TEST_TMPDIR/real-la.after"
  if [ -f "$BATS_FILE_TMPDIR/real-la.before" ]; then
    cmp "$BATS_FILE_TMPDIR/real-la.before" "$BATS_TEST_TMPDIR/real-la.after"
  fi
  [ "$(command -v launchctl)" = "$T/bin/launchctl" ]
  [ "$(command -v crontab)" = "$T/bin/crontab" ]
  # the command source names no absolute launchctl or crontab path that could bypass PATH and the installer's seams
  if grep -n -E '/(usr/)?bin/(launchctl|crontab)|Library/LaunchAgents' "$REPO/lib/commands/jobs.js"; then
    echo "lib/commands/jobs.js names an absolute launchctl/crontab path or the LaunchAgents directory" >&2
    return 1
  fi
}
