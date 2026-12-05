#!/usr/bin/env bats
# bats file_tags=tier:slow
#
# Coverage for the opt-in system trigger installer scripts/jobs-install.sh (E107_S03_T03): the launchd backend
# (E107_S03_T01) and the cron backend (E107_S03_T02), driven only through their documented modes (--dry-run, --install,
# --uninstall, --status, --backend) and their documented test seams.
#
# Contract under test: the header comment of scripts/jobs-install.sh.
#
# SAFETY. Installing a launch agent or a crontab entry is a system change, so this suite must never be able to make one:
#   * HOME is a temp directory ($T/home); the plist directory is $HOME/Library/LaunchAgents, so a plist can only ever
#     land in the temp tree.
#   * `launchctl` and `crontab` are STUBS in $T/bin. They are reached two ways at once: $T/bin comes first on PATH, and
#     JENGA_JOBS_INSTALL_LAUNCHCTL / JENGA_JOBS_INSTALL_CRONTAB name them by absolute path. Neither stub touches
#     anything outside $T: launchctl keeps one "loaded" flag file, crontab keeps its crontab in one state file. Every
#     call is appended to $CALLS, and a stub that finds a HOME other than the temp one records a VIOLATION line and exits
#     99, which teardown turns into a failing test.
#   * The last test asserts the real ~/Library/LaunchAgents listing is what it was before the suite started, that the
#     script names no absolute crontab/launchctl path that could bypass PATH and the seams, and that the stubs are what
#     `launchctl` and `crontab` resolve to. The real crontab is never read or written by any test here (reading it would
#     itself be a touch), so "untouched" is shown by the stub call log being the only place a call can land.
#   * Registry: JENGA_JOBS_FILE -> $T/jobs.json. Project root: JENGA_PROJECT_ROOT -> $PROJ, a temp tree. The scripts are
#     run as `bash scripts/...` and never chmod-ed; only files under $BATS_TEST_TMPDIR are chmod-ed.
#
# THE CONFIRMATION. `--install` needs a terminal on stdin AND stdout and the literal answer `yes`; there is no flag or
# variable that skips it. The suite reaches the prompt only through a pseudo-terminal (a small python3 helper written to
# $BATS_FILE_TMPDIR, which answers once the prompt text appears). Cases that need a terminal skip when python3 is missing;
# the refusal cases need none and always run.
#
# THE ANTI-VACUITY PROBE. The "refuses without a terminal" case only means something if it would FAIL against an
# installer that does not enforce the rule. The probe builds a COPY of the script in $T/probe in which the terminal
# check is replaced by `if false`, in a scripts/ directory that symlinks every other file of the real scripts/ (so its
# SCRIPT_DIR-relative helpers resolve). The same check function (`nt_check`) runs against (a) the real script, (b) an
# UNPATCHED copy in that same layout, which proves the harness itself works, and (c) the patched copy, which must make
# the check fail with "expected exit 5, got 0" (it installed silently). A second probe does the same for the typed `yes`
# answer check. Each patch is asserted to have applied (the pattern is gone, the replacement is there), so the probe cannot
# pass vacuously by patching nothing.
#
# Note on assertions: bats runs a case under `set -e`, which does NOT trip on a command negated with `!`. Negative
# assertions here use `[ ! ... ]` or an explicit `if ...; then false; fi`, never a bare `! cmd`.

bats_require_minimum_version 1.5.0

setup_file() {
  REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  # snapshot of the real LaunchAgents directory (names plus checksums of any ai.jenga.jobs.* file); compared by the last test
  real_la_snapshot > "$BATS_FILE_TMPDIR/real-la.before"

  # the pseudo-terminal driver: runs CMD on a pty, types ANSWER when the prompt ends in "to continue:" ("@EOF" sends
  # end-of-input, "-" never answers), writes everything the command printed to OUTFILE, exits with the command's status
  cat > "$BATS_FILE_TMPDIR/pty-run.py" <<'PYEOF'
import os, pty, select, signal, sys, time
answer, outfile, cmd = sys.argv[1], sys.argv[2], sys.argv[3:]
pid, fd = pty.fork()
if pid == 0:
    os.execvp(cmd[0], cmd)
buf = b""
sent = False
deadline = time.time() + float(os.environ.get("PTY_TIMEOUT", "180"))
timed_out = False
while True:
    if time.time() > deadline:
        timed_out = True
        os.kill(pid, signal.SIGKILL)
        break
    ready, _, _ = select.select([fd], [], [], 0.5)
    if not ready:
        continue
    try:
        data = os.read(fd, 4096)
    except OSError:
        break
    if not data:
        break
    buf += data
    if not sent and answer != "-" and b"to continue:" in buf:
        os.write(fd, b"\x04" if answer == "@EOF" else answer.encode() + b"\n")
        sent = True
_, st = os.waitpid(pid, 0)
with open(outfile, "w") as f:
    f.write(buf.decode(errors="replace").replace("\r\n", "\n").replace("\r", ""))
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
  unset JENGA_JOBS_INSTALL_PLIST_DIR JENGA_JOBS_INSTALL_BACKUP_DIR JENGA_JOBS_INSTALL_UID \
        STUB_WRITE_FAIL_ONCE STUB_WRITE_DROP_ONCE STUB_LC_BOOTSTRAP_FAIL STUB_LC_PRINT_FAIL
  REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  INSTALL="$REPO/scripts/jobs-install.sh"
  [ -f "$INSTALL" ] || skip "scripts/jobs-install.sh is not in this tree"
  [ -f "$REPO/project/configs/workflow.json" ] || skip "project/configs/workflow.json is not in this tree"
  command -v jq >/dev/null 2>&1 || skip "jq is not installed"
  PTYRUN="$BATS_FILE_TMPDIR/pty-run.py"

  T="$BATS_TEST_TMPDIR"
  REAL_HOME="$HOME"
  export REAL_HOME
  export HOME="$T/home"
  mkdir -p "$HOME" "$T/bin"
  LA="$HOME/Library/LaunchAgents"

  # a temp project: workflow.json (so resolve-root finds the layout), the tick script the plist/crontab will name
  PROJ="$T/proj"
  mkdir -p "$PROJ/project/configs" "$PROJ/scripts"
  cp "$REPO/project/configs/workflow.json" "$PROJ/project/configs/workflow.json"
  printf '#!/bin/sh\nexit 0\n' > "$PROJ/scripts/jobs-tick.sh"
  PROJ_REAL="$(cd "$PROJ" && pwd -P)"
  HASH="$(printf '%s' "$PROJ_REAL" | shasum -a 256 | cut -c1-8)"
  LABEL="ai.jenga.jobs.$HASH"
  # the script resolves the project root with `pwd -P` but takes the logs directory from resolve-root.sh unresolved, so the
  # log path is built from the raw $PROJ (the two only differ where the temp directory sits behind a symlink, as on macOS)
  LOG_FILE="$PROJ/project/logs/jobs-tick.log"
  PLIST="$LA/$LABEL.plist"

  REG="$T/jobs.json"
  set_registry 15
  export JENGA_PROJECT_ROOT="$PROJ" JENGA_JOBS_FILE="$REG"

  # the stubs: one shared call log, one state file each
  CALLS="$T/calls.log"
  LC_STATE="$T/lc.loaded"
  CRON_STATE="$T/cron.state"
  : > "$CALLS"
  cat > "$T/bin/launchctl" <<STUBEOF
#!/bin/bash
if [ "\$HOME" != "$T/home" ]; then echo "VIOLATION launchctl called with HOME=\$HOME" >> "$CALLS"; exit 99; fi
echo "launchctl \$*" >> "$CALLS"
case "\$1" in
  print) [ "\${STUB_LC_PRINT_FAIL:-0}" = 1 ] && exit 1; [ -f "$LC_STATE" ] ;;
  bootstrap)
    [ "\${STUB_LC_BOOTSTRAP_FAIL:-0}" = 1 ] && exit 5
    # record that the plist was already in place when launchd was asked to load it
    if [ -f "\$3" ]; then cp "\$3" "$T/bootstrapped.plist"; else echo "VIOLATION bootstrap without a plist at \$3" >> "$CALLS"; exit 7; fi
    touch "$LC_STATE" ;;
  bootout) rm -f "$LC_STATE" ;;
esac
STUBEOF
  cat > "$T/bin/crontab" <<STUBEOF
#!/bin/bash
if [ "\$HOME" != "$T/home" ]; then echo "VIOLATION crontab called with HOME=\$HOME" >> "$CALLS"; exit 99; fi
echo "crontab \$*" >> "$CALLS"
case "\$1" in
  -l) if [ -f "$CRON_STATE" ]; then cat "$CRON_STATE"; else echo "crontab: no crontab for tester" >&2; exit 1; fi ;;
  -)
    if [ "\${STUB_WRITE_FAIL_ONCE:-0}" = 1 ] && [ ! -f "$T/write-failed" ]; then touch "$T/write-failed"; cat > /dev/null; exit 1; fi
    cat > "$CRON_STATE.new"
    if [ "\${STUB_WRITE_DROP_ONCE:-0}" = 1 ] && [ ! -f "$T/write-dropped" ]; then touch "$T/write-dropped"; rm -f "$CRON_STATE.new"; exit 0; fi
    mv "$CRON_STATE.new" "$CRON_STATE" ;;
  *) echo "crontab: stub: unexpected arguments: \$*" >&2; exit 2 ;;
esac
STUBEOF
  chmod +x "$T/bin/launchctl" "$T/bin/crontab"
  export PATH="$T/bin:$PATH"
  export JENGA_JOBS_INSTALL_LAUNCHCTL="$T/bin/launchctl"
  export JENGA_JOBS_INSTALL_CRONTAB="$T/bin/crontab"
  export JENGA_JOBS_INSTALL_UID=4242
  export JENGA_JOBS_INSTALL_UNAME=Darwin
}

teardown() {
  if [ -f "${CALLS:-/nonexistent}" ] && grep -q '^VIOLATION' "$CALLS"; then
    echo "a stub was reached outside the temp HOME:" >&2
    cat "$CALLS" >&2
    return 1
  fi
}

# --- helpers -----------------------------------------------------------------------------------------------------

# set_registry N [ENTRY_JSON] : the registry in force, tick_minutes N (a JSON number; use set_registry_raw for others)
set_registry() {
  local entries=""
  [ -n "${2:-}" ] && entries="$2"
  printf '{"config_version":1,"tick_minutes":%s,"entries":[%s]}\n' "$1" "$entries" > "$REG"
}

need_pty() { command -v python3 >/dev/null 2>&1 || skip "python3 is not installed, so there is no pseudo-terminal to answer the prompt on"; }

# pty ANSWER ARGS... : run the installer on a pseudo-terminal, answering ANSWER at the prompt. Sets status, output, PTY_OUT.
pty() {
  local ans="$1"
  shift
  rm -f "$T/pty.out"
  run python3 "$PTYRUN" "$ans" "$T/pty.out" bash "$INSTALL" "$@"
  PTY_OUT="$(cat "$T/pty.out" 2>/dev/null)"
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

count_calls() { grep -c -E "$1" "$CALLS" 2>/dev/null || true; }

# plist_line PLIST KEY : the value line that follows <key>KEY</key>
plist_line() { sed -n "/<key>$2<\/key>/{n;p;q;}" "$1" | sed 's/^ *//'; }

# the block the cron backend writes for the temp project, tick_minutes N (default 15), optional schedule override
cron_block_for() {
  local sched="*/${1:-15} * * * *"
  [ -n "${2:-}" ] && sched="$2"
  printf '# BEGIN jenga-jobs %s\n%s cd %s && /bin/bash %s/scripts/jobs-tick.sh >> %s 2>&1\n# END jenga-jobs %s\n' \
    "$HASH" "$sched" "$PROJ_REAL" "$PROJ_REAL" "$LOG_FILE" "$HASH"
}

# a crontab with the awkward lines a user's crontab really has: comments, an env line, blank lines, a tab, trailing spaces
cron_user_lines() {
  printf '# my own crontab\nMAILTO=me@example.com\n\n0 3 * * * /usr/bin/true\t# tab before a comment\n  \n*/5 * * * * echo "a  b"  \n'
}

block_count() { grep -c -x -F "# BEGIN jenga-jobs $HASH" "$1" 2>/dev/null || true; }

# --- the confirmation: no terminal -------------------------------------------------------------------------------

# nt_check SCRIPT BACKEND : the "refuses without a terminal" rule, as a function that RETURNS 1 (with a reason on stdout)
# when the rule does not hold. stdin is a pipe that even holds `yes`, so an installer that skipped its terminal check
# would read the answer and install. Used by the real cases AND by the anti-vacuity probe.
nt_check() {
  local script="$1" backend="$2" before after out rc
  rm -rf "$HOME/Library" "$CRON_STATE" "$LC_STATE" "$PROJ/project/logs" "$PROJ/project/data"
  : > "$CALLS"
  before="$(snap "$HOME" "$PROJ")"
  out="$(printf 'yes\n' | bash "$script" --install --backend "$backend" 2>&1)"
  rc=$?
  if [ "$rc" -ne 5 ]; then echo "nt_check: expected exit 5, got $rc"; return 1; fi
  case "$out" in *"needs a terminal"*) ;; *) echo "nt_check: no terminal message in: $out"; return 1 ;; esac
  if [ -s "$CALLS" ]; then echo "nt_check: the stubs were called: $(cat "$CALLS")"; return 1; fi
  after="$(snap "$HOME" "$PROJ")"
  if [ "$before" != "$after" ]; then echo "nt_check: files changed"; return 1; fi
  if [ -e "$CRON_STATE" ] || [ -e "$LC_STATE" ]; then echo "nt_check: stub state was created"; return 1; fi
  return 0
}

# nonyes_check SCRIPT BACKEND ANSWER : a typed answer other than `yes` writes nothing and calls nothing that changes it.
# Needs a pty; returns 1 with a reason on stdout when the rule does not hold.
nonyes_check() {
  local script="$1" backend="$2" ans="$3" before after rc
  rm -rf "$HOME/Library" "$CRON_STATE" "$LC_STATE" "$PROJ/project/logs" "$PROJ/project/data" "$T/pty.out"
  : > "$CALLS"
  before="$(snap "$HOME" "$PROJ")"
  python3 "$PTYRUN" "$ans" "$T/pty.out" bash "$script" --install --backend "$backend" >/dev/null 2>&1
  rc=$?
  if [ "$rc" -ne 6 ]; then echo "nonyes_check: expected exit 6, got $rc"; return 1; fi
  if grep -q -E '^launchctl (bootstrap|bootout)|^crontab -$' "$CALLS"; then echo "nonyes_check: a mutating call was made: $(cat "$CALLS")"; return 1; fi
  after="$(snap "$HOME" "$PROJ")"
  if [ "$before" != "$after" ]; then echo "nonyes_check: files changed"; return 1; fi
  if [ -e "$CRON_STATE" ] || [ -e "$LC_STATE" ]; then echo "nonyes_check: stub state was created"; return 1; fi
  return 0
}

# build_probe NAME SED_PATTERN SED_REPLACEMENT COUNT : a copy of the installer in $T/probe/NAME/scripts with the pattern
# replaced, sitting beside symlinks to every other real script and every other top-level entry. Sets PROBE_SCRIPT. With an
# empty pattern the copy is left UNPATCHED (the harness control).
build_probe() {
  local name="$1" pat="$2" rep="$3" want="$4" e base
  local dir="$T/probe/$name"
  mkdir -p "$dir/scripts"
  for e in "$REPO"/*; do
    base="$(basename "$e")"
    [ "$base" = scripts ] || ln -s "$e" "$dir/$base"
  done
  for e in "$REPO"/scripts/*; do
    base="$(basename "$e")"
    [ "$base" = jobs-install.sh ] || ln -s "$e" "$dir/scripts/$base"
  done
  PROBE_SCRIPT="$dir/scripts/jobs-install.sh"
  if [ -z "$pat" ]; then
    cp "$INSTALL" "$PROBE_SCRIPT"
    return 0
  fi
  [ "$(grep -c -F -e "$pat" "$INSTALL")" -eq "$want" ] || { echo "build_probe: the real script no longer has $want line(s) with: $pat"; return 1; }
  sed "s|$(printf '%s' "$pat" | sed 's/[][\.*^$|]/\\&/g')|$rep|" "$INSTALL" > "$PROBE_SCRIPT"
  [ "$(grep -c -F -e "$pat" "$PROBE_SCRIPT")" -eq 0 ] || { echo "build_probe: the pattern is still in the copy"; return 1; }
  [ "$(grep -c -F -e "$rep" "$PROBE_SCRIPT")" -ge "$want" ] || { echo "build_probe: the replacement is not in the copy"; return 1; }
  ! cmp -s "$INSTALL" "$PROBE_SCRIPT"
}

# =====================================================================================================================
# launchd: plan and dry run
# =====================================================================================================================

@test "launchd: a bare run prints the plan, calls no command and writes no file" {
  before="$(snap "$HOME" "$PROJ")"
  run bash "$INSTALL" --backend launchd < /dev/null
  [ "$status" -eq 0 ]
  after="$(snap "$HOME" "$PROJ")"
  [ "$before" = "$after" ]
  [ ! -s "$CALLS" ]
  [ ! -e "$PLIST" ]
  [ ! -e "$LA" ]
  case "$output" in *"Backend:     launchd"*) ;; *) false ;; esac
  case "$output" in *"Label:       $LABEL"*) ;; *) false ;; esac
  case "$output" in *"Plist file:  $LA/$LABEL.plist"*) ;; *) false ;; esac
  case "$output" in *"StartInterval 900 s"*) ;; *) false ;; esac
  case "$output" in *"bootstrap gui/4242 $LA/$LABEL.plist"*) ;; *) false ;; esac
  case "$output" in *"<integer>900</integer>"*) ;; *) false ;; esac
}

@test "launchd: --dry-run is the same plan, lists the registry entries and records zero stub calls" {
  set_registry 15 '{"id":"tidy-up","kind":"script","ref":"scripts/jobs-tick.sh","every_n":4}'
  before="$(snap "$HOME" "$PROJ")"
  run bash "$INSTALL" --dry-run --backend launchd < /dev/null
  [ "$status" -eq 0 ]
  [ "$before" = "$(snap "$HOME" "$PROJ")" ]
  [ ! -s "$CALLS" ]
  case "$output" in *"tidy-up"*"on every 4 tick(s), about every 60 min"*) ;; *) false ;; esac
  case "$output" in *"Remove it again with"*) ;; *) false ;; esac
}

@test "launchd: --install with stdin not a terminal refuses (exit 5), writes nothing, calls nothing" {
  run nt_check "$INSTALL" launchd
  [ "$status" -eq 0 ]
}

@test "launchd: --install with a terminal on stdin only (stdout captured) still refuses" {
  need_pty
  # stdin is a pty but stdout is a pipe: the script must still refuse, because a prompt nobody can see is not consent
  run python3 - "$INSTALL" <<'PYEOF'
import os, pty, subprocess, sys
master, slave = pty.openpty()
p = subprocess.run(["bash", sys.argv[1], "--install", "--backend", "launchd"], stdin=slave, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=120)
sys.stdout.write(p.stdout.decode())
sys.exit(p.returncode)
PYEOF
  [ "$status" -eq 5 ]
  [ ! -s "$CALLS" ]
  [ ! -e "$PLIST" ]
}

# =====================================================================================================================
# launchd: install, answers, uninstall
# =====================================================================================================================

@test "launchd: --install on a pty with yes writes the plist (label, path, StartInterval) and bootstraps exactly once" {
  need_pty
  pty yes --install --backend launchd
  [ "$status" -eq 0 ]
  [ -f "$PLIST" ]
  [ "$(plist_line "$PLIST" Label)" = "<string>$LABEL</string>" ]
  [ "$(plist_line "$PLIST" StartInterval)" = "<integer>900</integer>" ]
  [ "$(plist_line "$PLIST" WorkingDirectory)" = "<string>$PROJ_REAL</string>" ]
  grep -q "<string>$PROJ_REAL/scripts/jobs-tick.sh</string>" "$PLIST"
  grep -q "<string>$LOG_FILE</string>" "$PLIST"
  grep -q 'Jenga-managed: scripts/jobs-install.sh' "$PLIST"
  # exactly one load, into the temp uid's gui domain, with the plist already in place when it was asked for
  [ "$(count_calls '^launchctl bootstrap ')" -eq 1 ]
  grep -q -x "launchctl bootstrap gui/4242 $PLIST" "$CALLS"
  [ "$(count_calls '^launchctl bootout ')" -eq 0 ]
  cmp "$PLIST" "$T/bootstrapped.plist"
  [ -f "$LC_STATE" ]
  case "$PTY_OUT" in *"Installed and loaded: $LABEL"*) ;; *) false ;; esac
  # the install went into the temp HOME and nowhere else
  case "$PLIST" in "$T/home/"*) ;; *) false ;; esac
  [ ! -e "$PROJ/project/data" ]
}

@test "launchd: any answer other than yes writes nothing and calls nothing that changes anything" {
  need_pty
  for ans in no y YES "yes please" ""; do
    run nonyes_check "$INSTALL" launchd "$ans"
    if [ "$status" -ne 0 ]; then
      printf 'answer [%s]: %s\n' "$ans" "$output"
      false
    fi
  done
}

@test "launchd: end of input at the prompt is not a yes" {
  need_pty
  run nonyes_check "$INSTALL" launchd "@EOF"
  if [ "$status" -ne 0 ]; then printf '%s\n' "$output"; false; fi
}

@test "launchd: install then --uninstall restores the LaunchAgents directory exactly" {
  need_pty
  mkdir -p "$LA"
  printf '<plist>somebody else</plist>\n' > "$LA/com.example.other.plist"
  before="$(snap "$HOME")"
  pty yes --install --backend launchd
  [ "$status" -eq 0 ]
  [ -f "$PLIST" ]
  [ "$before" != "$(snap "$HOME")" ]
  : > "$CALLS"
  run bash "$INSTALL" --uninstall --backend launchd < /dev/null
  [ "$status" -eq 0 ]
  [ "$before" = "$(snap "$HOME")" ]
  [ ! -e "$PLIST" ]
  [ ! -e "$LC_STATE" ]
  [ "$(count_calls '^launchctl bootout gui/4242/')" -eq 1 ]
  case "$output" in *"Removed $PLIST"*) ;; *) false ;; esac
}

@test "launchd: --uninstall with nothing installed says so and changes nothing" {
  before="$(snap "$HOME" "$PROJ")"
  run bash "$INSTALL" --uninstall --backend launchd < /dev/null
  [ "$status" -eq 0 ]
  case "$output" in *"Nothing to uninstall"*) ;; *) false ;; esac
  [ "$before" = "$(snap "$HOME" "$PROJ")" ]
  [ "$(count_calls '^launchctl bootout')" -eq 0 ]
}

@test "launchd: --uninstall refuses a plist without the managed marker (exit 7) before calling launchctl" {
  mkdir -p "$LA"
  printf '<plist>not ours, no marker</plist>\n' > "$PLIST"
  before="$(snap "$HOME")"
  run bash "$INSTALL" --uninstall --backend launchd < /dev/null
  [ "$status" -eq 7 ]
  case "$output" in *"does not carry the marker"*) ;; *) false ;; esac
  [ "$before" = "$(snap "$HOME")" ]
  [ ! -s "$CALLS" ]
}

@test "launchd: --uninstall refuses a marked plist whose Label is another project's (exit 7)" {
  mkdir -p "$LA"
  {
    printf '<?xml version="1.0"?>\n<!-- Jenga-managed: scripts/jobs-install.sh (E107). -->\n<plist version="1.0"><dict>\n'
    printf '  <key>Label</key>\n  <string>ai.jenga.jobs.deadbeef</string>\n</dict></plist>\n'
  } > "$PLIST"
  before="$(snap "$HOME")"
  run bash "$INSTALL" --uninstall --backend launchd < /dev/null
  [ "$status" -eq 7 ]
  case "$output" in *"not this project's"*) ;; *) false ;; esac
  [ "$before" = "$(snap "$HOME")" ]
  [ ! -s "$CALLS" ]
}

@test "launchd: a pre-existing file at the plist path is backed up byte for byte before it is replaced" {
  need_pty
  mkdir -p "$LA"
  printf '<plist>a foreign file with this very label</plist>\n' > "$PLIST"
  cp "$PLIST" "$T/foreign.copy"
  pty yes --install --backend launchd
  [ "$status" -eq 0 ]
  n=0
  for b in "$LA/$LABEL.plist.bak-"*; do
    [ -f "$b" ] || continue
    n=$((n + 1))
    cmp "$b" "$T/foreign.copy"
  done
  [ "$n" -eq 1 ]
  grep -q 'Jenga-managed: scripts/jobs-install.sh' "$PLIST"
  case "$PTY_OUT" in *"Backed up the existing file to"*) ;; *) false ;; esac
}

@test "launchd: a backup goes to JENGA_JOBS_INSTALL_BACKUP_DIR when it is set" {
  need_pty
  mkdir -p "$LA"
  printf 'old\n' > "$PLIST"
  export JENGA_JOBS_INSTALL_BACKUP_DIR="$T/backups"
  pty yes --install --backend launchd
  [ "$status" -eq 0 ]
  [ -f "$(ls "$T/backups/$LABEL.plist.bak-"* | head -n 1)" ]
  [ "$(ls "$LA" | grep -c 'bak-')" -eq 0 ]
}

@test "launchd: a failed bootstrap rolls the install back and puts the previous file back (exit 1)" {
  need_pty
  mkdir -p "$LA"
  printf '<plist>previous</plist>\n' > "$PLIST"
  cp "$PLIST" "$T/previous.copy"
  export STUB_LC_BOOTSTRAP_FAIL=1
  pty yes --install --backend launchd
  [ "$status" -eq 1 ]
  cmp "$PLIST" "$T/previous.copy"
  [ ! -e "$LC_STATE" ]
  case "$PTY_OUT" in *"rolled back"*) ;; *) false ;; esac
}

@test "launchd: --install does not leave a plist when the loaded check fails after bootstrap (exit 1)" {
  need_pty
  export STUB_LC_PRINT_FAIL=1
  pty yes --install --backend launchd
  [ "$status" -eq 1 ]
  [ ! -e "$PLIST" ]
  case "$PTY_OUT" in *"does not show $LABEL loaded"*) ;; *) false ;; esac
}

# =====================================================================================================================
# launchd: status and drift
# =====================================================================================================================

@test "launchd: --status reports not installed on a clean machine, read only, exit 0" {
  before="$(snap "$HOME" "$PROJ")"
  run bash "$INSTALL" --status --backend launchd < /dev/null
  [ "$status" -eq 0 ]
  case "$output" in *"Installed:           no"*) ;; *) false ;; esac
  case "$output" in *"Loaded in launchd:   no"*) ;; *) false ;; esac
  [ "$before" = "$(snap "$HOME" "$PROJ")" ]
  [ "$(count_calls '^launchctl (bootstrap|bootout)')" -eq 0 ]
}

@test "launchd: --status reports drift after tick_minutes changes, and a reinstall clears it" {
  need_pty
  pty yes --install --backend launchd
  [ "$status" -eq 0 ]
  run bash "$INSTALL" --status --backend launchd < /dev/null
  [ "$status" -eq 0 ]
  case "$output" in *"Installed:           yes"*) ;; *) false ;; esac
  case "$output" in *"Loaded in launchd:   yes"*) ;; *) false ;; esac
  case "$output" in *"drift: none"*) ;; *) false ;; esac

  set_registry 30
  run bash "$INSTALL" --status --backend launchd < /dev/null
  [ "$status" -eq 0 ]
  case "$output" in *"Installed interval:  900 s (15 min)"*) ;; *) false ;; esac
  case "$output" in *"drift: the installed trigger ticks every 15 min but tick_minutes is now 30. Fix it with: bash "*" --install --backend launchd"*) ;; *) false ;; esac
  # the plist on disk was not changed by a status call
  [ "$(plist_line "$PLIST" StartInterval)" = "<integer>900</integer>" ]

  # the fix the drift line names: install again; the loaded agent is unloaded first, the old plist is backed up
  : > "$CALLS"
  pty yes --install --backend launchd
  [ "$status" -eq 0 ]
  [ "$(plist_line "$PLIST" StartInterval)" = "<integer>1800</integer>" ]
  [ "$(count_calls '^launchctl bootout ')" -eq 1 ]
  [ "$(count_calls '^launchctl bootstrap ')" -eq 1 ]
  [ "$(plist_line "$(ls "$LA/$LABEL.plist.bak-"* | head -n 1)" StartInterval)" = "<integer>900</integer>" ]
  run bash "$INSTALL" --status --backend launchd < /dev/null
  case "$output" in *"drift: none"*) ;; *) false ;; esac
}

@test "launchd: --status says a file that is not a Jenga plist is not installed" {
  mkdir -p "$LA"
  printf '<plist>foreign</plist>\n' > "$PLIST"
  run bash "$INSTALL" --status --backend launchd < /dev/null
  [ "$status" -eq 0 ]
  case "$output" in *"Installed:           no (a file is at that path but it is not a Jenga-managed plist"*) ;; *) false ;; esac
}

# =====================================================================================================================
# tick_minutes and backend selection
# =====================================================================================================================

@test "tick_minutes: 7 is fine for launchd (StartInterval 420) but refused by cron in dry-run and install (exit 4, zero calls)" {
  set_registry 7
  run bash "$INSTALL" --dry-run --backend launchd < /dev/null
  [ "$status" -eq 0 ]
  case "$output" in *"StartInterval 420 s"*) ;; *) false ;; esac

  run bash "$INSTALL" --dry-run --backend cron < /dev/null
  [ "$status" -eq 4 ]
  case "$output" in *"every 7 minutes"*"1, 2, 3, 4, 5, 6, 10, 12, 15, 20, 30, 60"*) ;; *) false ;; esac

  # the cadence check comes before the terminal check, so even a no-terminal install reports exit 4, not 5
  run bash "$INSTALL" --install --backend cron < /dev/null
  [ "$status" -eq 4 ]
  [ ! -s "$CALLS" ]
  [ ! -e "$CRON_STATE" ]
}

@test "tick_minutes: 7 on a pty with yes still writes nothing to the crontab (exit 4)" {
  need_pty
  set_registry 7
  pty yes --install --backend cron
  [ "$status" -eq 4 ]
  [ ! -s "$CALLS" ]
  [ ! -e "$CRON_STATE" ]
}

@test "tick_minutes: --status on cron reports the disallowed cadence and still exits 0" {
  set_registry 7
  run bash "$INSTALL" --status --backend cron < /dev/null
  [ "$status" -eq 0 ]
  case "$output" in *"tick_minutes 7 is not allowed by the cron backend"*) ;; *) false ;; esac
}

@test "tick_minutes: a string, 0, 61 and a fraction are refused (exit 4) with nothing written" {
  for v in '"15"' 0 61 7.5; do
    set_registry "$v"
    run bash "$INSTALL" --dry-run --backend launchd < /dev/null
    if [ "$status" -ne 4 ]; then printf 'tick_minutes %s gave exit %s: %s\n' "$v" "$status" "$output"; false; fi
  done
  [ ! -s "$CALLS" ]
}

@test "backend selection: --backend wins, Darwin with launchctl is launchd, Darwin without it and any other platform is cron" {
  run bash "$INSTALL" --dry-run < /dev/null
  [ "$status" -eq 0 ]
  case "$output" in *"Backend:     launchd"*) ;; *) false ;; esac

  JENGA_JOBS_INSTALL_UNAME=Linux run bash "$INSTALL" --dry-run < /dev/null
  [ "$status" -eq 0 ]
  case "$output" in *"Backend:     cron"*"automatic: Linux"*) ;; *) false ;; esac

  JENGA_JOBS_INSTALL_LAUNCHCTL="$T/bin/no-such-launchctl" run bash "$INSTALL" --dry-run < /dev/null
  [ "$status" -eq 0 ]
  case "$output" in *"Backend:     cron"*"the launchctl command was not found"*) ;; *) false ;; esac

  run bash "$INSTALL" --dry-run --backend cron < /dev/null
  [ "$status" -eq 0 ]
  case "$output" in *"Backend:     cron"*"--backend cron"*) ;; *) false ;; esac

  JENGA_JOBS_INSTALL_UNAME=Linux run bash "$INSTALL" --dry-run --backend launchd < /dev/null
  [ "$status" -eq 0 ]
  case "$output" in *"Backend:     launchd"*) ;; *) false ;; esac
  [ ! -s "$CALLS" ]
}

@test "usage: an unknown argument and an unknown backend exit 2 and change nothing" {
  run bash "$INSTALL" --frobnicate < /dev/null
  [ "$status" -eq 2 ]
  run bash "$INSTALL" --backend < /dev/null
  [ "$status" -eq 2 ]
  run bash "$INSTALL" --backend systemd < /dev/null
  [ "$status" -eq 2 ]
  [ ! -s "$CALLS" ]
}

# =====================================================================================================================
# cron: plan, refusals
# =====================================================================================================================

@test "cron: a bare run and --dry-run print the block and the commands but make zero crontab calls" {
  cron_user_lines > "$CRON_STATE"
  before="$(snap "$HOME" "$PROJ" "$T/bin")"
  cp "$CRON_STATE" "$T/cron.before"
  run bash "$INSTALL" --backend cron < /dev/null
  [ "$status" -eq 0 ]
  [ ! -s "$CALLS" ]
  run bash "$INSTALL" --dry-run --backend cron < /dev/null
  [ "$status" -eq 0 ]
  [ ! -s "$CALLS" ]
  [ "$before" = "$(snap "$HOME" "$PROJ" "$T/bin")" ]
  cmp "$CRON_STATE" "$T/cron.before"
  case "$output" in *"Backend:     cron"*) ;; *) false ;; esac
  case "$output" in *"$(cron_block_for 15)"*) ;; *) false ;; esac
  case "$output" in *"$T/bin/crontab -l"*) ;; *) false ;; esac
  case "$output" in *"crontab.$HASH.bak-<UTC stamp>"*) ;; *) false ;; esac
}

@test "cron: --install with stdin not a terminal refuses (exit 5), makes zero crontab calls and writes nothing" {
  cron_user_lines > "$CRON_STATE"
  cp "$CRON_STATE" "$T/cron.before"
  run nt_check "$INSTALL" cron
  [ "$status" -eq 0 ]
  # nt_check clears the state to prove nothing is created; the pre-existing crontab case is checked separately here
  cron_user_lines > "$CRON_STATE"
  : > "$CALLS"
  run bash -c 'printf "yes\n" | bash "$0" --install --backend cron' "$INSTALL"
  [ "$status" -eq 5 ]
  [ ! -s "$CALLS" ]
  cmp "$CRON_STATE" "$T/cron.before"
}

@test "cron: any answer other than yes makes zero crontab calls and writes nothing" {
  need_pty
  for ans in no y "" "@EOF"; do
    run nonyes_check "$INSTALL" cron "$ans"
    if [ "$status" -ne 0 ]; then
      printf 'answer [%s]: %s\n' "$ans" "$output"
      false
    fi
  done
  [ ! -s "$CALLS" ]
}

@test "cron: a project path containing % is refused (exit 4), because cron would turn it into a newline" {
  mkdir -p "$T/pct%dir/project/configs" "$T/pct%dir/scripts"
  cp "$REPO/project/configs/workflow.json" "$T/pct%dir/project/configs/workflow.json"
  printf '#!/bin/sh\n' > "$T/pct%dir/scripts/jobs-tick.sh"
  JENGA_PROJECT_ROOT="$T/pct%dir" run bash "$INSTALL" --dry-run --backend cron < /dev/null
  [ "$status" -eq 4 ]
  case "$output" in *"'%'"*) ;; *) false ;; esac
  [ ! -s "$CALLS" ]
}

@test "cron: a project path with a space is single-quoted in the block" {
  mkdir -p "$T/sp ace/project/configs" "$T/sp ace/scripts"
  cp "$REPO/project/configs/workflow.json" "$T/sp ace/project/configs/workflow.json"
  printf '#!/bin/sh\n' > "$T/sp ace/scripts/jobs-tick.sh"
  JENGA_PROJECT_ROOT="$T/sp ace" run bash "$INSTALL" --dry-run --backend cron < /dev/null
  [ "$status" -eq 0 ]
  real="$(cd "$T/sp ace" && pwd -P)"
  case "$output" in *"cd '$real' && /bin/bash '$real/scripts/jobs-tick.sh' >> '$T/sp ace/project/logs/jobs-tick.log' 2>&1"*) ;; *) false ;; esac
}

@test "cron: tick_minutes 60 is written as 0 * * * *" {
  set_registry 60
  run bash "$INSTALL" --dry-run --backend cron < /dev/null
  [ "$status" -eq 0 ]
  case "$output" in *"$(cron_block_for 60 '0 * * * *')"*) ;; *) false ;; esac
}

# =====================================================================================================================
# cron: install, uninstall
# =====================================================================================================================

@test "cron: --install on a pty writes the block once, keeps every other line byte for byte, and installing twice leaves one block" {
  need_pty
  cron_user_lines > "$CRON_STATE"
  cp "$CRON_STATE" "$T/cron.orig"
  pty yes --install --backend cron
  [ "$status" -eq 0 ]
  # the original bytes, then the block, and nothing else
  { cat "$T/cron.orig"; cron_block_for 15; } > "$T/cron.expected"
  cmp "$CRON_STATE" "$T/cron.expected"
  [ "$(block_count "$CRON_STATE")" -eq 1 ]
  cp "$CRON_STATE" "$T/cron.after-first"
  # the calls: read, write, read back
  [ "$(sed -n 1,3p "$CALLS" | tr '\n' '|')" = "crontab -l|crontab -|crontab -l|" ]

  : > "$CALLS"
  pty yes --install --backend cron
  [ "$status" -eq 0 ]
  cmp "$CRON_STATE" "$T/cron.after-first"
  [ "$(block_count "$CRON_STATE")" -eq 1 ]
  [ "$(grep -c -x -F "# END jenga-jobs $HASH" "$CRON_STATE")" -eq 1 ]
  [ "$(grep -c 'jobs-tick.sh' "$CRON_STATE")" -eq 1 ]
}

@test "cron: install then --uninstall returns the crontab to its exact original bytes" {
  need_pty
  cron_user_lines > "$CRON_STATE"
  cp "$CRON_STATE" "$T/cron.orig"
  pty yes --install --backend cron
  [ "$status" -eq 0 ]
  [ "$(block_count "$CRON_STATE")" -eq 1 ]
  : > "$CALLS"
  run bash "$INSTALL" --uninstall --backend cron < /dev/null
  [ "$status" -eq 0 ]
  cmp "$CRON_STATE" "$T/cron.orig"
  [ "$(block_count "$CRON_STATE")" -eq 0 ]
  case "$output" in *"Removed the 3 lines"*) ;; *) false ;; esac
  [ "$(sed -n 1,3p "$CALLS" | tr '\n' '|')" = "crontab -l|crontab -|crontab -l|" ]
}

@test "cron: a crontab with no final newline gets one before the appended block, and loses only that on uninstall" {
  need_pty
  printf '0 1 * * * /usr/bin/true' > "$CRON_STATE"
  pty yes --install --backend cron
  [ "$status" -eq 0 ]
  { printf '0 1 * * * /usr/bin/true\n'; cron_block_for 15; } > "$T/cron.expected"
  cmp "$CRON_STATE" "$T/cron.expected"
  run bash "$INSTALL" --uninstall --backend cron < /dev/null
  [ "$status" -eq 0 ]
  printf '0 1 * * * /usr/bin/true\n' > "$T/cron.expected"
  cmp "$CRON_STATE" "$T/cron.expected"
}

@test "cron: --install saves a byte-identical backup of the crontab it read, under the project data directory" {
  need_pty
  cron_user_lines > "$CRON_STATE"
  cp "$CRON_STATE" "$T/cron.orig"
  pty yes --install --backend cron
  [ "$status" -eq 0 ]
  n=0
  for b in "$PROJ_REAL/project/data/crontab.$HASH.bak-"*; do
    [ -f "$b" ] || continue
    n=$((n + 1))
    cmp "$b" "$T/cron.orig"
  done
  [ "$n" -eq 1 ]
  case "$PTY_OUT" in *"Saved a copy of the current crontab to"*) ;; *) false ;; esac
}

@test "cron: JENGA_JOBS_INSTALL_BACKUP_DIR redirects the crontab backup" {
  need_pty
  cron_user_lines > "$CRON_STATE"
  export JENGA_JOBS_INSTALL_BACKUP_DIR="$T/cron-backups"
  pty yes --install --backend cron
  [ "$status" -eq 0 ]
  [ -f "$(ls "$T/cron-backups/crontab.$HASH.bak-"* | head -n 1)" ]
  [ ! -e "$PROJ/project/data" ]
}

@test "cron: with no crontab at all, install works (an empty backup is saved) and uninstall leaves an EMPTY crontab, not none" {
  need_pty
  [ ! -e "$CRON_STATE" ]
  pty yes --install --backend cron
  [ "$status" -eq 0 ]
  cron_block_for 15 > "$T/cron.expected"
  cmp "$CRON_STATE" "$T/cron.expected"
  [ ! -s "$(ls "$PROJ_REAL/project/data/crontab.$HASH.bak-"* | head -n 1)" ]
  run bash "$INSTALL" --uninstall --backend cron < /dev/null
  [ "$status" -eq 0 ]
  [ -f "$CRON_STATE" ]
  [ ! -s "$CRON_STATE" ]
  case "$output" in *"now empty"*) ;; *) false ;; esac
}

@test "cron: an existing block is replaced in place when tick_minutes changes; the lines around it are untouched" {
  need_pty
  { printf 'LINE-A\n# note\n'; cron_block_for 15; printf 'LINE-C\nLINE-D\n'; } > "$CRON_STATE"
  set_registry 30
  pty yes --install --backend cron
  [ "$status" -eq 0 ]
  { printf 'LINE-A\n# note\n'; cron_block_for 30; printf 'LINE-C\nLINE-D\n'; } > "$T/cron.expected"
  cmp "$CRON_STATE" "$T/cron.expected"
  [ "$(block_count "$CRON_STATE")" -eq 1 ]
}

@test "cron: --uninstall with no block says so, writes nothing and saves no backup" {
  cron_user_lines > "$CRON_STATE"
  cp "$CRON_STATE" "$T/cron.orig"
  run bash "$INSTALL" --uninstall --backend cron < /dev/null
  [ "$status" -eq 0 ]
  case "$output" in *"Nothing to uninstall"*) ;; *) false ;; esac
  cmp "$CRON_STATE" "$T/cron.orig"
  [ "$(count_calls '^crontab -$')" -eq 0 ]
  [ ! -e "$PROJ/project/data" ]
}

@test "cron: a BEGIN without its END, or a duplicated block, is refused by install and uninstall (exit 7) with no write" {
  need_pty
  { printf 'LINE-A\n# BEGIN jenga-jobs %s\n*/15 * * * * something\nLINE-B\n' "$HASH"; } > "$CRON_STATE"
  cp "$CRON_STATE" "$T/cron.malformed"
  run bash "$INSTALL" --uninstall --backend cron < /dev/null
  [ "$status" -eq 7 ]
  pty yes --install --backend cron
  [ "$status" -eq 7 ]
  cmp "$CRON_STATE" "$T/cron.malformed"
  [ "$(count_calls '^crontab -$')" -eq 0 ]

  { cron_block_for 15; cron_block_for 15; } > "$CRON_STATE"
  cp "$CRON_STATE" "$T/cron.dup"
  run bash "$INSTALL" --uninstall --backend cron < /dev/null
  [ "$status" -eq 7 ]
  pty yes --install --backend cron
  [ "$status" -eq 7 ]
  cmp "$CRON_STATE" "$T/cron.dup"
  [ "$(count_calls '^crontab -$')" -eq 0 ]
}

@test "cron: a write that crontab reports as failed is undone by writing the previous content back (exit 1)" {
  need_pty
  cron_user_lines > "$CRON_STATE"
  cp "$CRON_STATE" "$T/cron.orig"
  export STUB_WRITE_FAIL_ONCE=1
  pty yes --install --backend cron
  [ "$status" -eq 1 ]
  cmp "$CRON_STATE" "$T/cron.orig"
  case "$PTY_OUT" in *"writing the crontab failed; the previous content was written back"*) ;; *) false ;; esac
}

@test "cron: a write that is silently lost is caught by the read-back and rolled back (exit 1)" {
  need_pty
  cron_user_lines > "$CRON_STATE"
  cp "$CRON_STATE" "$T/cron.orig"
  export STUB_WRITE_DROP_ONCE=1
  pty yes --install --backend cron
  [ "$status" -eq 1 ]
  cmp "$CRON_STATE" "$T/cron.orig"
  case "$PTY_OUT" in *"does not hold exactly the new block; the previous crontab was written back"*) ;; *) false ;; esac
  [ "$(sed -n 1,4p "$CALLS" | tr '\n' '|')" = "crontab -l|crontab -|crontab -l|crontab -|" ]
}

@test "cron: --install does nothing when the crontab cannot be read for a reason other than 'no crontab'" {
  need_pty
  printf '#!/bin/bash\necho "crontab $*" >> "%s"\necho "crontab: permission denied" >&2\nexit 1\n' "$CALLS" > "$T/bin/crontab-broken"
  chmod +x "$T/bin/crontab-broken"
  JENGA_JOBS_INSTALL_CRONTAB="$T/bin/crontab-broken" pty yes --install --backend cron
  [ "$status" -eq 1 ]
  case "$PTY_OUT" in *"cannot read the current crontab"*) ;; *) false ;; esac
  [ "$(count_calls '^crontab -$')" -eq 0 ]
  [ ! -e "$PROJ/project/data" ]
}

# =====================================================================================================================
# cron: status and drift
# =====================================================================================================================

@test "cron: --status reports not installed, then installed, then drift after tick_minutes changes" {
  need_pty
  run bash "$INSTALL" --status --backend cron < /dev/null
  [ "$status" -eq 0 ]
  case "$output" in *"Installed:           no"*) ;; *) false ;; esac
  [ ! -e "$CRON_STATE" ]

  pty yes --install --backend cron
  [ "$status" -eq 0 ]
  run bash "$INSTALL" --status --backend cron < /dev/null
  [ "$status" -eq 0 ]
  case "$output" in *"Installed:           yes"*) ;; *) false ;; esac
  case "$output" in *"drift: none"*) ;; *) false ;; esac

  set_registry 30
  cp "$CRON_STATE" "$T/cron.before-status"
  run bash "$INSTALL" --status --backend cron < /dev/null
  [ "$status" -eq 0 ]
  case "$output" in *"Installed interval:  900 s (15 min)"*) ;; *) false ;; esac
  case "$output" in *"drift: the installed trigger ticks every 15 min but tick_minutes is now 30. Fix it with: bash "*" --install --backend cron"*) ;; *) false ;; esac
  # a status call reads the crontab and never writes it
  cmp "$CRON_STATE" "$T/cron.before-status"
  [ "$(count_calls '^crontab -$')" -eq 1 ]
}

@test "cron: --status on an hourly block reports 60 min and no drift" {
  need_pty
  set_registry 60
  pty yes --install --backend cron
  [ "$status" -eq 0 ]
  grep -q -x '0 \* \* \* \* cd .*' "$CRON_STATE" || grep -q '^0 \* \* \* \* cd ' "$CRON_STATE"
  run bash "$INSTALL" --status --backend cron < /dev/null
  [ "$status" -eq 0 ]
  case "$output" in *"Installed interval:  3600 s (60 min)"*) ;; *) false ;; esac
  case "$output" in *"drift: none"*) ;; *) false ;; esac
}

# =====================================================================================================================
# the anti-vacuity probe
# =====================================================================================================================

@test "anti-vacuity: the no-terminal refusal check passes against the real script and an unpatched copy, and FAILS against a copy whose terminal check is bypassed" {
  # (a) the real script: the control that the check can pass
  run nt_check "$INSTALL" launchd
  [ "$status" -eq 0 ]
  run nt_check "$INSTALL" cron
  [ "$status" -eq 0 ]

  # (b) an UNPATCHED copy in the probe layout: proves the layout works, so a failure below is down to the patch alone
  build_probe control "" "" 0
  run nt_check "$PROBE_SCRIPT" launchd
  [ "$status" -eq 0 ]
  run nt_check "$PROBE_SCRIPT" cron
  [ "$status" -eq 0 ]

  # (c) the same copy with the terminal check replaced by `if false`: both backends carry that check, so both must change
  build_probe tty '[ ! -t 0 ] || [ ! -t 1 ]' 'false' 2
  [ "$(grep -c 'if false; then' "$PROBE_SCRIPT")" -eq 2 ]
  run nt_check "$PROBE_SCRIPT" launchd
  [ "$status" -ne 0 ]
  case "$output" in *"nt_check: expected exit 5, got 0"*) ;; *) printf 'unexpected failure reason: %s\n' "$output"; false ;; esac
  run nt_check "$PROBE_SCRIPT" cron
  [ "$status" -ne 0 ]
  case "$output" in *"nt_check: expected exit 5, got 0"*) ;; *) printf 'unexpected failure reason: %s\n' "$output"; false ;; esac
  # and the silent install the patched copy performed really did happen (the probe is catching a real install, not an error)
  [ -f "$CRON_STATE" ]
  grep -q "jenga-jobs $HASH" "$CRON_STATE"
}

@test "anti-vacuity: the typed-answer check passes against the real script and FAILS against a copy whose answer check always passes" {
  need_pty
  run nonyes_check "$INSTALL" launchd no
  [ "$status" -eq 0 ]
  run nonyes_check "$INSTALL" cron no
  [ "$status" -eq 0 ]

  build_probe answer-control "" "" 0
  run nonyes_check "$PROBE_SCRIPT" launchd no
  [ "$status" -eq 0 ]

  build_probe answer '[ "$answer" != "yes" ]' 'false' 2
  run nonyes_check "$PROBE_SCRIPT" launchd no
  [ "$status" -ne 0 ]
  case "$output" in *"nonyes_check: expected exit 6, got 0"*) ;; *) printf 'unexpected failure reason: %s\n' "$output"; false ;; esac
  run nonyes_check "$PROBE_SCRIPT" cron no
  [ "$status" -ne 0 ]
  case "$output" in *"nonyes_check: expected exit 6, got 0"*) ;; *) printf 'unexpected failure reason: %s\n' "$output"; false ;; esac
}

@test "anti-vacuity: the probe refuses to run when its patch does not apply" {
  run build_probe broken '[ ! -t 7 ] || [ ! -t 8 ]' 'false' 2
  [ "$status" -ne 0 ]
  case "$output" in *"no longer has 2 line(s) with"*) ;; *) false ;; esac
}

# =====================================================================================================================
# safety: nothing outside the temp tree was touched
# =====================================================================================================================

@test "safety: the real LaunchAgents directory is unchanged, and launchctl and crontab here are only the stubs" {
  # what `launchctl` and `crontab` resolve to for the script, by name and by the seam
  [ "$(command -v launchctl)" = "$T/bin/launchctl" ]
  [ "$(command -v crontab)" = "$T/bin/crontab" ]
  [ "$JENGA_JOBS_INSTALL_LAUNCHCTL" = "$T/bin/launchctl" ]
  [ "$JENGA_JOBS_INSTALL_CRONTAB" = "$T/bin/crontab" ]
  [ "$HOME" = "$T/home" ]
  [ "$HOME" != "$REAL_HOME" ]

  # the script names neither real binary by absolute path, so PATH and the seams are the only way to reach them
  if grep -n -E '(/usr/bin|/bin|/usr/sbin|/sbin|/usr/local/bin|/opt/homebrew/bin)/(crontab|launchctl)' "$INSTALL"; then
    false
  fi

  # an install and an uninstall from this very test land in the temp tree only
  if command -v python3 >/dev/null 2>&1; then
    pty yes --install --backend launchd
    [ "$status" -eq 0 ]
    case "$PLIST" in "$T/home/"*) ;; *) false ;; esac
    [ -f "$PLIST" ]
    run bash "$INSTALL" --uninstall --backend launchd < /dev/null
    [ "$status" -eq 0 ]
    [ "$(count_calls '^launchctl ')" -ge 3 ]
  fi
  if grep -q '^VIOLATION' "$CALLS"; then false; fi

  # the real LaunchAgents directory is what it was before the suite began (read only comparison)
  REAL_HOME="$REAL_HOME" real_la_snapshot > "$T/real-la.after"
  cmp "$BATS_FILE_TMPDIR/real-la.before" "$T/real-la.after"
  [ ! -e "$REAL_HOME/Library/LaunchAgents/$LABEL.plist" ]
}
