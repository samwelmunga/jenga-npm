#!/usr/bin/env bash
# jobs-install.sh - opt-in system trigger for the recurring-jobs tick (E107_S03_T01 launchd backend, E107_S03_T02 cron backend).
#
# Installs, shows, reports on and removes the per-user system trigger that runs `scripts/jobs-tick.sh` every
# `tick_minutes` (project/configs/jobs.json) with no session open. Installing a launch agent or a crontab entry is a SYSTEM CHANGE that runs
# code on a schedule, outside any session and outside the permission system, with YOUR privileges. This script is
# therefore deliberately the most cautious one of the epic: it can show exactly what it would write, it never installs
# without a typed confirmation, and it removes exactly what it wrote and nothing else.
#
# Usage:
#   jobs-install.sh [--backend launchd|cron] [--dry-run]     print the plan (the DEFAULT when no mode is given)
#   jobs-install.sh [--backend launchd|cron] --install       print the plan, ask for confirmation, then install
#   jobs-install.sh [--backend launchd|cron] --uninstall     remove the trigger this script created
#   jobs-install.sh [--backend launchd|cron] --status        report installed or not, the baked interval and drift
#   jobs-install.sh --help
#
# Modes (exactly one; the last one given wins; a bare run is --dry-run):
#   --dry-run    Prints the file it would write and its path, the `launchctl` command that would load it, and the
#                entries the next ticks would run (read from the registry in force). Writes nothing, calls nothing
#                (not launchctl, not any other command that changes anything), exits 0.
#   --install    Prints the same plan, then asks `Install this launch agent? Type yes to continue:` on the terminal.
#                Only the literal answer `yes` continues; anything else (or end of input) aborts with nothing written.
#                On confirmation: back up a pre-existing plist with the same label, write the plist, run
#                `launchctl bootstrap gui/<uid> <plist>`, and report success ONLY after `launchctl print` shows the
#                label loaded. If the bootstrap or that check fails, the new plist is removed and the backup restored.
#   --uninstall  `launchctl bootout`, then delete the plist, but ONLY when the plist carries the Jenga-managed marker
#                AND its Label is this project's label. Anything else is refused (exit 7) before launchctl is called.
#                It does not ask for the install confirmation (removal returns the machine to its prior state) and
#                prints what it removed. Backups made by an earlier --install are left in place.
#   --status     Installed or not, loaded or not, label, plist path, the interval baked into the plist, the current
#                `tick_minutes`, and a `drift` line with the command that fixes it when they differ. Read-only
#                (it runs `launchctl print`, which changes nothing). Exits 0 whatever it finds.
# --backend values are a separate argument (`--backend cron`, not `--backend=cron`). Backend selection: `--backend`
# wins; otherwise launchd when `uname -s` is Darwin AND the launchctl command exists, else cron. Every mode above applies
# to both backends; the launchd wording is used for both unless the cron paragraph below says otherwise.
#
# CRON BACKEND (what differs): the trigger is a block in the user's crontab, delimited by two marker lines
#     # BEGIN jenga-jobs <hash>
#     */N * * * * cd <root> && /bin/bash <root>/scripts/jobs-tick.sh >> <root>/project/logs/jobs-tick.log 2>&1
#     # END jenga-jobs <hash>
# N = tick_minutes, <hash> = the same 8 hex digits as the launchd label. A path with characters the shell would split
# or expand is single-quoted; a path containing `%` is refused (exit 4: cron turns an unescaped % into a newline).
#   cadence      `*/N` is only right when N divides 60, so the cron backend refuses any other tick_minutes (exit 4, the
#                message lists the allowed values 1, 2, 3, 4, 5, 6, 10, 12, 15, 20, 30, 60) in --dry-run and --install,
#                before anything is read or written. (--status and --uninstall still work and report/ignore it.)
#   --dry-run    Prints the block, the commands that would run (`crontab -l`, `crontab -`) and the backup path. It does
#                not call crontab at all, not even to read.
#   --install    Same plan and the same typed `yes` on a terminal. Then: read `crontab -l` (an empty crontab, or "no
#                crontab for <user>", counts as empty; any other failure aborts with nothing changed), save a timestamped
#                backup copy of it (even when empty) to <backup dir>/crontab.<hash>.bak-<UTC stamp>, build the new content
#                (an existing block with these markers is REPLACED IN PLACE, otherwise the block is appended; every other
#                line is copied byte for byte), write it with `crontab -`, read it back and require exactly one block that
#                equals the one written. On a failed write or a failed check the previous content is written back.
#                Installing twice leaves exactly one block. If the existing crontab does not end in a newline, one is added
#                before the appended block (cron needs it); everything else is untouched.
#   --uninstall  Removes only the lines from this project's BEGIN marker to its END marker; every other line stays
#                byte-identical. A crontab left with no lines is written back EMPTY (it is never removed). A backup is saved
#                first when something is going to change. No block: "nothing to uninstall", nothing written. A BEGIN
#                without its END (or the reverse, or a marker twice) is refused (exit 7) with nothing changed.
#   --status     Installed or not, the label, the marker, the interval baked into the block (the `*/N` field) and the
#                same `drift` line as launchd; plus whether the current tick_minutes is allowed on cron. Exits 0.
#   Note: cron starts jobs with a bare PATH (usually /usr/bin:/bin). The tick needs jq; the plan warns when jq lives
#   elsewhere (e.g. /opt/homebrew/bin) and the block is NOT altered to compensate.
#
# NO SILENT INSTALL (the rule this script exists to keep): there is no --yes flag, no environment variable and no test
# seam that skips or answers the confirmation. --install needs a TERMINAL on BOTH stdin and stdout, because a prompt
# nobody can see or answer is not consent; without one it refuses (exit 5) and writes nothing. An agent or a pipe
# cannot give the confirmation on the user's behalf. Run it yourself, read the plan, then type yes.
#
# Label scheme: `ai.jenga.jobs.<hash>`, <hash> = the first 8 hex digits of the SHA-256 of the absolute (symlink-resolved)
# project root, so several projects on one machine never collide. The plist is `<plist dir>/<label>.plist`, plist dir
# `$HOME/Library/LaunchAgents`.
#
# The plist: Label; ProgramArguments `/bin/bash <project root>/scripts/jobs-tick.sh` (the tick file is not executable,
# so it is always run through bash); WorkingDirectory = the project root; StartInterval = tick_minutes * 60; RunAtLoad
# false; StandardOutPath and StandardErrorPath = `<logs dir>/jobs-tick.log` (project/logs/jobs-tick.log); an
# EnvironmentVariables PATH (launchd agents start with a bare PATH, and the tick needs jq, which usually lives in
# /opt/homebrew/bin or /usr/local/bin). The XML comment `Jenga-managed: scripts/jobs-install.sh` is the marker --uninstall
# requires. Every value is XML-escaped. The tick script is taken from `<project root>/scripts/`, else
# `<project root>/node_modules/@jenga-ai/agent/scripts/`, else next to this script.
# The interval is BAKED INTO the plist: changing `tick_minutes` later needs a reinstall (`--install` again); `--status`
# reports that drift.
#
# Registry and project root: `scripts/jobs-entry.sh path` (flag/JENGA_JOBS_FILE, else <configs>/jobs.json, else the shipped
# default) and `scripts/resolve-root.sh root` (JENGA_PROJECT_ROOT honoured, else the upward search from the current
# directory). `tick_minutes` must be an integer 1..60.
#
# Test seams (development and tests MUST use these and never touch the real LaunchAgents directory, launchctl or
# crontab; none of them skips the confirmation):
#   HOME                               honoured; the default plist directory is $HOME/Library/LaunchAgents
#   JENGA_JOBS_INSTALL_PLIST_DIR       directory the plist is written to (default $HOME/Library/LaunchAgents)
#   JENGA_JOBS_INSTALL_LAUNCHCTL       the command run instead of `launchctl`: a name or a path (which may be a stub
#                                      script that records its arguments), optionally with leading arguments, split on
#                                      whitespace with no quoting (so `bash /tmp/stub.sh` works for a stub that is not
#                                      executable; a path containing spaces does not)
#   JENGA_JOBS_INSTALL_UID             used instead of `id -u` for the `gui/<uid>` domain (digits only)
#   JENGA_JOBS_INSTALL_BACKUP_DIR      where a backup goes. launchd: a replaced plist (default: beside the plist, as
#                                      <label>.plist.bak-<UTC stamp>). cron: the crontab copy, as
#                                      crontab.<hash>.bak-<UTC stamp> (default: the project data dir, project/data)
#   JENGA_PROJECT_ROOT, JENGA_JOBS_FILE   the existing project-root and registry overrides of resolve-root.sh and
#                                      jobs-entry.sh
#   JENGA_JOBS_INSTALL_CRONTAB         the command run instead of `crontab`: a name or a path, optionally with leading
#                                      arguments, split on whitespace with no quoting (same rule as the launchctl seam).
#                                      The script only ever calls `<cmd> -l` (read: the crontab on stdout; exit non-zero
#                                      with "no crontab for ..." on stderr when there is none) and `<cmd> -` (write: the
#                                      new crontab on stdin; exit 0 on success). A bare run and --dry-run call neither.
#   JENGA_JOBS_INSTALL_UNAME           the value used instead of `uname -s` for backend selection (e.g. Linux, Darwin)
#
# Exit codes:
#   0   done: plan printed, installed, uninstalled (or nothing to uninstall), status reported
#   1   an operation failed (write, launchctl bootstrap/bootout, the loaded check after bootstrap, or for cron reading,
#       writing or verifying the crontab); an install was rolled back
#   2   usage error
#   3   jq, a helper script, or the launchctl / crontab command is missing
#   4   a path or value could not be resolved: project root, registry, tick_minutes (not a JSON integer 1..60; a string
#       such as "15" is refused), tick script, HOME or plist directory, uid; for cron also a tick_minutes that does not
#       divide 60 and a path containing `%`
#   5   --install refused: no terminal on stdin and stdout; nothing written
#   6   --install aborted: the answer was not `yes`; nothing written
#   7   refused, nothing changed: --uninstall found a plist without the Jenga-managed marker or with another label; or
#       (cron, install or uninstall) the crontab holds a malformed or duplicated marker block for this project
#   8   unused (it meant "cron not implemented" before E107_S03_T02); kept free so the exit codes stay stable
#
# Compatible with macOS bash 3.2. Needs jq. Run it as `bash scripts/jobs-install.sh` (the executable bit is optional).

set -u

SELF="jobs-install.sh"
SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
SELF_PATH="$SCRIPT_DIR/$(basename -- "${BASH_SOURCE[0]}")"
JOBS_ENTRY="$SCRIPT_DIR/jobs-entry.sh"
RESOLVE_ROOT="$SCRIPT_DIR/resolve-root.sh"

MARKER="Jenga-managed: scripts/jobs-install.sh"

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

print_contract() {
  sed -n '2,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

now_stamp() { date -u +%Y%m%dT%H%M%SZ; }

# --- arguments -----------------------------------------------------------------------------------------------------

MODE="dry-run"
BACKEND=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --help|-h) print_contract; exit 0 ;;
    --dry-run) MODE="dry-run"; shift ;;
    --install) MODE="install"; shift ;;
    --uninstall) MODE="uninstall"; shift ;;
    --status) MODE="status"; shift ;;
    --backend)
      [ "$#" -ge 2 ] || die_usage "--backend needs a value (launchd or cron)"
      BACKEND="$2"
      shift 2 ;;
    *) die_usage "unknown argument: $1" ;;
  esac
done

# Backend selection: --backend wins; else launchd on Darwin when the launchctl command exists, else cron.
BACKEND_WHY="--backend $BACKEND"
if [ -z "$BACKEND" ]; then
  UNAME_S="${JENGA_JOBS_INSTALL_UNAME:-$(uname -s 2>/dev/null)}"
  LC_WORDS="${JENGA_JOBS_INSTALL_LAUNCHCTL:-launchctl}"
  set -f
  # shellcheck disable=SC2086
  set -- $LC_WORDS
  set +f
  if [ "$UNAME_S" = "Darwin" ] && [ "$#" -gt 0 ] && command -v "$1" >/dev/null 2>&1; then
    BACKEND="launchd"
    BACKEND_WHY="automatic: $UNAME_S with $1 available"
  elif [ "$UNAME_S" = "Darwin" ]; then
    BACKEND="cron"
    BACKEND_WHY="automatic: Darwin but the launchctl command was not found"
  else
    BACKEND="cron"
    BACKEND_WHY="automatic: ${UNAME_S:-unknown platform} (launchd is only used on Darwin)"
  fi
fi
case "$BACKEND" in
  launchd|cron) ;;
  *) die_usage "unknown backend '$BACKEND' (use launchd or cron)" ;;
esac

# --- shared helpers ------------------------------------------------------------------------------------------------

is_uint() { case "$1" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }

hash8() {
  if command -v shasum >/dev/null 2>&1; then
    printf '%s' "$1" | shasum -a 256 | cut -c1-8
  elif command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$1" | sha256sum | cut -c1-8
  else
    printf '%08x' "$(printf '%s' "$1" | cksum | cut -d' ' -f1)"
  fi
}

xml_escape() {
  printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g' -e "s/'/\&apos;/g"
}

# Context shared by every backend. Sets ROOT, REGISTRY, TICK_MIN, INTERVAL, TICK_SCRIPT, LOGS_DIR, LOG_FILE, LABEL.
# Reads and resolves only; creates and changes nothing.
load_context() {
  command -v jq >/dev/null 2>&1 || die 3 "jq is not installed"
  local h
  for h in "$JOBS_ENTRY" "$RESOLVE_ROOT"; do
    [ -f "$h" ] || die 3 "helper script not found: $h"
  done

  ROOT="$(bash "$RESOLVE_ROOT" root 2>/dev/null)" || ROOT=""
  [ -n "$ROOT" ] && [ -d "$ROOT" ] || die 4 "cannot resolve the project root (resolve-root.sh root failed); set JENGA_PROJECT_ROOT or run from inside the project"
  ROOT="$(cd "$ROOT" && pwd -P)" || die 4 "cannot enter the project root: $ROOT"
  case "$ROOT" in
    /*) ;;
    *) die 4 "the project root is not absolute: $ROOT" ;;
  esac
  case "$ROOT" in
    *"
"*) die 4 "the project root contains a newline, which a plist cannot carry safely" ;;
  esac

  REGISTRY="$(bash "$JOBS_ENTRY" path 2>/dev/null)" || REGISTRY=""
  [ -n "$REGISTRY" ] && [ -f "$REGISTRY" ] || die 4 "cannot resolve the registry in force (jobs-entry.sh path failed)"
  # a JSON integer only: a string such as "15" or "08" is refused (bash would read 08 as a bad octal number)
  TICK_MIN="$(jq -r 'if type == "object" and (.tick_minutes | type) == "number" and ((.tick_minutes | floor) == .tick_minutes)
                     then (.tick_minutes | tostring) else "" end' "$REGISTRY" 2>/dev/null)" || TICK_MIN=""
  if ! is_uint "$TICK_MIN" || [ "${#TICK_MIN}" -gt 4 ] || [ "$((10#$TICK_MIN))" -lt 1 ] || [ "$((10#$TICK_MIN))" -gt 60 ]; then
    die 4 "tick_minutes in $REGISTRY must be an integer between 1 and 60 (got $(jq -c '.tick_minutes' "$REGISTRY" 2>/dev/null || printf 'unreadable'))"
  fi
  TICK_MIN=$((10#$TICK_MIN))
  INTERVAL=$(( TICK_MIN * 60 ))

  TICK_SCRIPT=""
  for h in "$ROOT/scripts/jobs-tick.sh" "$ROOT/node_modules/@jenga-ai/agent/scripts/jobs-tick.sh" "$SCRIPT_DIR/jobs-tick.sh"; do
    if [ -f "$h" ]; then TICK_SCRIPT="$h"; break; fi
  done
  [ -n "$TICK_SCRIPT" ] || die 4 "jobs-tick.sh not found under $ROOT/scripts, $ROOT/node_modules/@jenga-ai/agent/scripts or next to this script"

  LOGS_DIR="$(bash "$RESOLVE_ROOT" get logs 2>/dev/null)" || LOGS_DIR=""
  [ -n "$LOGS_DIR" ] || die 4 "cannot resolve the logs directory (resolve-root.sh get logs failed)"
  LOG_FILE="$LOGS_DIR/jobs-tick.log"

  LABEL="ai.jenga.jobs.$(hash8 "$ROOT")"
}

# print_entries : the entries the next ticks would run, from the registry in force. Read-only (jobs-entry.sh list).
print_entries() {
  local rows n=0 id kind ref every
  rows="$(bash "$JOBS_ENTRY" --registry "$REGISTRY" list 2>/dev/null)" || rows=""
  printf 'Entries the next ticks would run (registry %s; one tick every %s min):\n' "$REGISTRY" "$TICK_MIN"
  if [ -n "$rows" ]; then
    while IFS="$(printf '\t')" read -r id kind ref every; do
      [ -n "$id" ] || continue
      n=$((n + 1))
      case "$every" in ''|*[!0-9]*) every=1 ;; esac
      printf '  %s  (%s %s)  on every %s tick(s), about every %s min\n' "$id" "$kind" "$ref" "$every" "$(( every * TICK_MIN ))"
    done <<EOF
$rows
EOF
  fi
  [ "$n" -gt 0 ] || printf '  (none: the registry has no entries, so each tick would run nothing)\n'
  return 0
}

# ===================================================================================================================
# launchd backend: launchd_render, launchd_install, launchd_uninstall, launchd_status
# (a backend is these four functions; the cron backend below is the sibling set)
# ===================================================================================================================

launchd_context() {
  load_context
  [ -n "${HOME:-}" ] || [ -n "${JENGA_JOBS_INSTALL_PLIST_DIR:-}" ] || die 4 "HOME is not set and no plist directory was given"
  PLIST_DIR="${JENGA_JOBS_INSTALL_PLIST_DIR:-$HOME/Library/LaunchAgents}"
  PLIST_FILE="$PLIST_DIR/$LABEL.plist"
  BACKUP_DIR="${JENGA_JOBS_INSTALL_BACKUP_DIR:-$PLIST_DIR}"
  LAUNCHCTL="${JENGA_JOBS_INSTALL_LAUNCHCTL:-launchctl}"
  # split on whitespace, no quoting, no globbing: `launchctl`, a stub path, or `bash /path/to/stub.sh`
  set -f
  # shellcheck disable=SC2206
  LAUNCHCTL_CMD=($LAUNCHCTL)
  set +f
  [ "${#LAUNCHCTL_CMD[@]}" -gt 0 ] || die 4 "JENGA_JOBS_INSTALL_LAUNCHCTL is empty"
  LAUNCHD_UID="${JENGA_JOBS_INSTALL_UID:-}"
  if [ -z "$LAUNCHD_UID" ]; then LAUNCHD_UID="$(id -u 2>/dev/null)" || LAUNCHD_UID=""; fi
  is_uint "$LAUNCHD_UID" || die 4 "cannot determine the numeric uid for the gui/<uid> domain (got '${LAUNCHD_UID}')"
  DOMAIN="gui/$LAUNCHD_UID"

  # launchd agents start with a bare PATH; the tick needs jq (and git etc.)
  local jqdir
  AGENT_PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
  jqdir="$(dirname -- "$(command -v jq)")"
  case ":$AGENT_PATH:" in
    *":$jqdir:"*) ;;
    *) AGENT_PATH="$jqdir:$AGENT_PATH" ;;
  esac
}

launchd_require_launchctl() {
  command -v "${LAUNCHCTL_CMD[0]}" >/dev/null 2>&1 || die 3 "launchctl command not found: ${LAUNCHCTL_CMD[0]}"
}

# launchd_plist : the plist on stdout.
launchd_plist() {
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<!-- $MARKER (E107). Remove with: bash scripts/jobs-install.sh --uninstall -->
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$(xml_escape "$LABEL")</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$(xml_escape "$TICK_SCRIPT")</string>
  </array>
  <key>WorkingDirectory</key>
  <string>$(xml_escape "$ROOT")</string>
  <key>StartInterval</key>
  <integer>$INTERVAL</integer>
  <key>RunAtLoad</key>
  <false/>
  <key>StandardOutPath</key>
  <string>$(xml_escape "$LOG_FILE")</string>
  <key>StandardErrorPath</key>
  <string>$(xml_escape "$LOG_FILE")</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>$(xml_escape "$AGENT_PATH")</string>
  </dict>
</dict>
</plist>
EOF
}

# plist_value FILE KEY KIND : the value of a top-level key of a plist this script wrote (one key line, then one value
# line). Prints nothing when absent.
plist_value() {
  sed -n "/<key>$2<\/key>/{n;s/.*<$3>\(.*\)<\/$3>.*/\1/p;q;}" "$1" 2>/dev/null
}

plist_is_managed() { grep -q "$MARKER" "$1" 2>/dev/null; }

# launchd_loaded : 0 when `launchctl print` shows the label loaded. Read-only.
launchd_loaded() {
  "${LAUNCHCTL_CMD[@]}" print "$DOMAIN/$LABEL" >/dev/null 2>&1
}

# launchd_render : the plan, on stdout. Writes nothing and calls no command that changes anything (it does not even
# call launchctl): this is what --dry-run, a bare run and the first half of --install print.
launchd_render() {
  printf 'Backend:     launchd\n'
  printf 'Selected:    %s\n' "$BACKEND_WHY"
  printf 'Label:       %s\n' "$LABEL"
  printf 'Plist file:  %s\n' "$PLIST_FILE"
  if [ -e "$PLIST_FILE" ]; then
    printf 'On disk now: a file with this label exists; --install would back it up to %s/%s.plist.bak-<UTC stamp> first\n' "$BACKUP_DIR" "$LABEL"
  else
    printf 'On disk now: nothing at that path\n'
  fi
  printf 'Runs:        /bin/bash %s\n' "$TICK_SCRIPT"
  printf 'Every:       %s min (StartInterval %s s), working directory %s\n' "$TICK_MIN" "$INTERVAL" "$ROOT"
  printf 'Log:         %s\n' "$LOG_FILE"
  printf '\nThe plist that would be written:\n'
  printf -- '--------------------------------------------------------------------------\n'
  launchd_plist
  printf -- '--------------------------------------------------------------------------\n'
  printf '\nThe command that would load it:\n  %s bootstrap %s %s\n' "$LAUNCHCTL" "$DOMAIN" "$PLIST_FILE"
  printf '\n'
  print_entries
  printf '\nThe trigger runs these scripts with YOUR privileges, with no session open. Inspect the registry above first.\n'
  printf 'Remove it again with: bash %s --uninstall\n' "$SELF_PATH"
}

# launchd_install : terminal gate, plan, typed confirmation, then back up, write, bootstrap, verify.
launchd_install() {
  local answer tmp stamp n backup="" moved=0

  # 1. no terminal, no install: a prompt nobody can see or answer is not consent
  if [ ! -t 0 ] || [ ! -t 1 ]; then
    die 5 "--install needs a terminal on both stdin and stdout to ask for your confirmation; nothing was written. Run it yourself from a terminal (use --dry-run to see the plan)."
  fi
  launchd_require_launchctl

  # 2. the plan, then the typed confirmation
  launchd_render
  printf '\nInstall this launch agent? Type yes to continue: '
  answer=""
  IFS= read -r answer || answer=""
  if [ "$answer" != "yes" ]; then
    printf '\nAborted: the answer was not "yes". Nothing was written.\n'
    exit 6
  fi

  # 3. prepare the new plist beside the target (same filesystem, so the final mv is atomic)
  mkdir -p "$PLIST_DIR" 2>/dev/null || die 1 "cannot create the plist directory: $PLIST_DIR"
  mkdir -p "$LOGS_DIR" 2>/dev/null || die 1 "cannot create the logs directory: $LOGS_DIR"
  tmp="$PLIST_FILE.tmp.$$"
  INSTALL_TMP="$tmp"
  trap 'rm -f "${INSTALL_TMP:-}"' EXIT
  launchd_plist > "$tmp" || { rm -f "$tmp"; die 1 "cannot write $tmp"; }
  if command -v plutil >/dev/null 2>&1; then
    plutil -lint "$tmp" >/dev/null 2>&1 || { rm -f "$tmp"; die 1 "the generated plist failed plutil -lint; nothing was installed"; }
  fi

  # 4. back up a pre-existing file with this label, before anything replaces it
  if [ -e "$PLIST_FILE" ]; then
    mkdir -p "$BACKUP_DIR" 2>/dev/null || { rm -f "$tmp"; die 1 "cannot create the backup directory: $BACKUP_DIR"; }
    stamp="$(now_stamp)"
    backup="$BACKUP_DIR/$LABEL.plist.bak-$stamp"
    n=1
    while [ -e "$backup" ]; do backup="$BACKUP_DIR/$LABEL.plist.bak-$stamp-$n"; n=$((n + 1)); done
    cp -p "$PLIST_FILE" "$backup" 2>/dev/null && [ -f "$backup" ] || { rm -f "$tmp"; die 1 "cannot back up $PLIST_FILE to $backup; nothing was changed"; }
    printf 'Backed up the existing file to %s\n' "$backup"
  fi

  # 5. an agent that is already loaded must be unloaded before the new definition is bootstrapped
  if launchd_loaded; then
    "${LAUNCHCTL_CMD[@]}" bootout "$DOMAIN/$LABEL" >/dev/null 2>&1 ||
      { rm -f "$tmp"; die 1 "$LABEL is loaded and launchctl bootout failed; nothing was changed"; }
  fi

  # 6. put the new plist in place, load it, and only then report success
  mv -f "$tmp" "$PLIST_FILE" || { rm -f "$tmp"; die 1 "cannot move the plist into place: $PLIST_FILE"; }
  INSTALL_TMP=""
  moved=1
  if ! "${LAUNCHCTL_CMD[@]}" bootstrap "$DOMAIN" "$PLIST_FILE"; then
    launchd_rollback "$moved" "$backup" 0
    die 1 "launchctl bootstrap failed; the install was rolled back"
  fi
  if ! launchd_loaded; then
    launchd_rollback "$moved" "$backup" 1
    die 1 "launchctl print does not show $LABEL loaded after bootstrap; the install was rolled back"
  fi
  printf '\nInstalled and loaded: %s\n  plist: %s\n  runs /bin/bash %s every %s min\n  remove with: bash %s --uninstall\n' \
    "$LABEL" "$PLIST_FILE" "$TICK_SCRIPT" "$TICK_MIN" "$SELF_PATH"
}

# launchd_rollback MOVED BACKUP BOOTSTRAPPED : undo a failed install. When the bootstrap had succeeded the agent is
# unloaded first (deleting the plist of a loaded agent would leave it registered), then the new plist is removed and the
# backup put back.
launchd_rollback() {
  [ "$1" = 1 ] || return 0
  if [ "${3:-0}" = 1 ]; then
    "${LAUNCHCTL_CMD[@]}" bootout "$DOMAIN/$LABEL" >/dev/null 2>&1 ||
      printf 'Warning: launchctl bootout of %s failed during the rollback; check with: launchctl print %s/%s\n' "$LABEL" "$DOMAIN" "$LABEL" >&2
  fi
  rm -f "$PLIST_FILE"
  if [ -n "$2" ] && [ -f "$2" ]; then
    cp -p "$2" "$PLIST_FILE" && printf 'Restored the previous file from %s (it is not loaded; the old agent was unloaded for the install).\n' "$2" >&2
  fi
}

# launchd_uninstall : refuse anything that is not provably ours, then bootout, then delete.
launchd_uninstall() {
  local label_in_file
  launchd_require_launchctl

  if [ ! -e "$PLIST_FILE" ]; then
    if launchd_loaded; then
      "${LAUNCHCTL_CMD[@]}" bootout "$DOMAIN/$LABEL" >/dev/null 2>&1 || die 1 "$LABEL is loaded without a plist and launchctl bootout failed"
      printf 'No plist at %s, but %s was still loaded: unloaded it.\n' "$PLIST_FILE" "$LABEL"
    else
      printf 'Nothing to uninstall: no plist at %s and %s is not loaded.\n' "$PLIST_FILE" "$LABEL"
    fi
    return 0
  fi
  if [ ! -f "$PLIST_FILE" ] || [ -L "$PLIST_FILE" ]; then
    die 7 "refusing to remove $PLIST_FILE: it is not a regular file created by this script"
  fi
  if ! plist_is_managed "$PLIST_FILE"; then
    die 7 "refusing to remove $PLIST_FILE: it does not carry the marker '$MARKER', so this script did not create it. Remove it yourself if you are sure."
  fi
  label_in_file="$(plist_value "$PLIST_FILE" Label string)"
  if [ "$label_in_file" != "$LABEL" ]; then
    die 7 "refusing to remove $PLIST_FILE: its Label is '${label_in_file}', not this project's '$LABEL'"
  fi

  if launchd_loaded; then
    "${LAUNCHCTL_CMD[@]}" bootout "$DOMAIN/$LABEL" >/dev/null 2>&1 || die 1 "launchctl bootout failed; the plist was left in place"
    if launchd_loaded; then die 1 "$LABEL is still loaded after bootout; the plist was left in place"; fi
    printf 'Unloaded %s\n' "$LABEL"
  else
    printf '%s was not loaded\n' "$LABEL"
  fi
  rm -f "$PLIST_FILE" || die 1 "cannot delete $PLIST_FILE"
  printf 'Removed %s\n' "$PLIST_FILE"
  printf 'Backups of earlier installs, if any (%s/%s.plist.bak-*), were left in place.\n' "$BACKUP_DIR" "$LABEL"
}

# launchd_status : report only.
launchd_status() {
  local baked baked_min label_in_file installed loaded
  printf 'Backend:             launchd\n'
  printf 'Label:               %s\n' "$LABEL"
  printf 'Plist file:          %s\n' "$PLIST_FILE"

  if [ ! -e "$PLIST_FILE" ]; then
    installed="no"
  elif plist_is_managed "$PLIST_FILE" && [ "$(plist_value "$PLIST_FILE" Label string)" = "$LABEL" ]; then
    installed="yes"
  else
    installed="no (a file is at that path but it is not a Jenga-managed plist for this label; --uninstall would refuse it)"
  fi
  printf 'Installed:           %s\n' "$installed"

  if command -v "${LAUNCHCTL_CMD[0]}" >/dev/null 2>&1; then
    if launchd_loaded; then loaded="yes"; else loaded="no"; fi
  else
    loaded="unknown (launchctl command not found: ${LAUNCHCTL_CMD[0]})"
  fi
  printf 'Loaded in launchd:   %s\n' "$loaded"

  printf 'Current tick_minutes: %s (StartInterval would be %s s)\n' "$TICK_MIN" "$INTERVAL"
  if [ "$installed" = "yes" ]; then
    baked="$(plist_value "$PLIST_FILE" StartInterval integer)"
    if is_uint "$baked" && [ "$baked" -gt 0 ]; then
      baked_min=$(( baked / 60 ))
      printf 'Installed interval:  %s s (%s min)\n' "$baked" "$baked_min"
      if [ "$baked" -ne "$INTERVAL" ]; then
        printf 'drift: the installed trigger ticks every %s min but tick_minutes is now %s. Fix it with: bash %s --install --backend launchd\n' \
          "$baked_min" "$TICK_MIN" "$SELF_PATH"
      else
        printf 'drift: none (installed interval matches tick_minutes)\n'
      fi
    else
      printf 'Installed interval:  unreadable (no StartInterval integer in the plist)\n'
      printf 'drift: unknown. Fix it with: bash %s --install --backend launchd\n' "$SELF_PATH"
    fi
  else
    printf 'Installed interval:  n/a (not installed)\n'
  fi
  return 0
}

# ===================================================================================================================
# cron backend: cron_render, cron_install, cron_uninstall, cron_status (E107_S03_T02)
# The crontab is only ever touched through `<crontab cmd> -l` (read) and `<crontab cmd> -` (write). Content is copied with
# head/tail/cat/cp, never through $(...) or awk, so every line the user owns survives byte for byte.
# ===================================================================================================================

CRON_ALLOWED="1, 2, 3, 4, 5, 6, 10, 12, 15, 20, 30, 60"

cron_context() {
  load_context
  CRON_HASH="${LABEL##*.}"
  BEGIN_MARK="# BEGIN jenga-jobs $CRON_HASH"
  END_MARK="# END jenga-jobs $CRON_HASH"
  local p
  for p in "$ROOT" "$TICK_SCRIPT" "$LOG_FILE"; do
    case "$p" in
      *%*) die 4 "a path contains '%', which cron would turn into a newline: $p" ;;
    esac
  done
  CRON_DATA_DIR="$(bash "$RESOLVE_ROOT" get data 2>/dev/null)" || CRON_DATA_DIR=""
  CRON_BACKUP_DIR="${JENGA_JOBS_INSTALL_BACKUP_DIR:-$CRON_DATA_DIR}"
  [ -n "$CRON_BACKUP_DIR" ] || die 4 "cannot resolve the data directory for the crontab backup (resolve-root.sh get data failed)"
  CRONTAB="${JENGA_JOBS_INSTALL_CRONTAB:-crontab}"
  # split on whitespace, no quoting, no globbing (same rule as the launchctl seam)
  set -f
  # shellcheck disable=SC2206
  CRONTAB_CMD=($CRONTAB)
  set +f
  [ "${#CRONTAB_CMD[@]}" -gt 0 ] || die 4 "JENGA_JOBS_INSTALL_CRONTAB is empty"
  CRON_WORK=""
}

cron_require_crontab() {
  command -v "${CRONTAB_CMD[0]}" >/dev/null 2>&1 || die 3 "crontab command not found: ${CRONTAB_CMD[0]}"
}

# cron_check_cadence : `*/N` is only right when N divides 60; anything else is refused before anything is read or written.
cron_check_cadence() {
  case " ${CRON_ALLOWED//,/} " in
    *" $TICK_MIN "*) ;;
    *) die 4 "the cron backend cannot run every $TICK_MIN minutes: an */N entry only fires evenly when N divides 60. Allowed tick_minutes: $CRON_ALLOWED. Nothing was written. Change tick_minutes in $REGISTRY, or use --backend launchd." ;;
  esac
}

# cron_quote PATH : the path as one shell word (bare when it only holds safe characters, else single-quoted)
cron_quote() {
  case "$1" in
    ''|*[!A-Za-z0-9_./@:+,=-]*) printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")" ;;
    *) printf '%s' "$1" ;;
  esac
}

# cron_schedule : the five time fields. `*/N`; a 60-minute cadence is written `0 * * * *` (the same thing, and it avoids
# the step value 60, which some crons reject on a field that only runs 0-59).
cron_schedule() {
  if [ "$TICK_MIN" -eq 60 ]; then printf '0 * * * *'; else printf '*/%s * * * *' "$TICK_MIN"; fi
}

cron_line() {
  printf '%s cd %s && /bin/bash %s >> %s 2>&1' "$(cron_schedule)" "$(cron_quote "$ROOT")" "$(cron_quote "$TICK_SCRIPT")" "$(cron_quote "$LOG_FILE")"
}

# cron_block : the marker-delimited block on stdout
cron_block() {
  printf '%s\n%s\n%s\n' "$BEGIN_MARK" "$(cron_line)" "$END_MARK"
}

cron_workdir() {
  CRON_WORK="$(mktemp -d "${TMPDIR:-/tmp}/jenga-jobs-cron.XXXXXX" 2>/dev/null)" || die 1 "cannot create a temporary directory"
  trap 'rm -rf "${CRON_WORK:-}"' EXIT
}

# cron_read DEST : the current crontab into DEST. An empty crontab and "no crontab for <user>" both give an empty DEST.
# Returns 1 (message in CRON_ERR) for any other failure.
cron_read() {
  local rc
  "${CRONTAB_CMD[@]}" -l >"$1" 2>"$1.err"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    if grep -qi 'no crontab for' "$1.err" "$1" 2>/dev/null; then
      : > "$1"
      rm -f "$1.err"
      return 0
    fi
    CRON_ERR="$(cat "$1.err" 2>/dev/null)"
    rm -f "$1.err"
    return 1
  fi
  rm -f "$1.err"
  return 0
}

# cron_head N FILE : the first N lines (BSD head rejects -n 0, so N <= 0 prints nothing)
cron_head() { if [ "$1" -gt 0 ]; then head -n "$1" "$2"; fi; return 0; }

# cron_write FILE : replace the crontab with FILE (possibly empty)
cron_write() { "${CRONTAB_CMD[@]}" - < "$1"; }

# cron_scan FILE : sets B_COUNT, E_COUNT, B_LINE, E_LINE for this project's markers (whole-line, exact matches)
cron_scan() {
  B_COUNT="$(grep -c -x -F -e "$BEGIN_MARK" "$1" 2>/dev/null)" || true
  E_COUNT="$(grep -c -x -F -e "$END_MARK" "$1" 2>/dev/null)" || true
  B_LINE="$(grep -n -x -F -e "$BEGIN_MARK" "$1" 2>/dev/null | head -n 1 | cut -d: -f1)"
  E_LINE="$(grep -n -x -F -e "$END_MARK" "$1" 2>/dev/null | head -n 1 | cut -d: -f1)"
  : "${B_COUNT:=0}" "${E_COUNT:=0}"
}

# cron_block_state : absent | present | malformed (after cron_scan)
cron_block_state() {
  if [ "$B_COUNT" -eq 0 ] && [ "$E_COUNT" -eq 0 ]; then
    echo absent
  elif [ "$B_COUNT" -eq 1 ] && [ "$E_COUNT" -eq 1 ] && [ "$B_LINE" -lt "$E_LINE" ]; then
    echo present
  else
    echo malformed
  fi
}

cron_malformed_die() {
  die 7 "the crontab holds a malformed or duplicated '$BEGIN_MARK' / '$END_MARK' block (BEGIN x$B_COUNT, END x$E_COUNT). Nothing was changed; fix or remove those lines by hand with 'crontab -e'."
}

# cron_backup SRC : copy SRC to <backup dir>/crontab.<hash>.bak-<UTC stamp>[-n]; prints the path; returns 1 on failure
cron_backup() {
  local stamp n b
  mkdir -p "$CRON_BACKUP_DIR" 2>/dev/null || return 1
  stamp="$(now_stamp)"
  b="$CRON_BACKUP_DIR/crontab.$CRON_HASH.bak-$stamp"
  n=1
  while [ -e "$b" ]; do b="$CRON_BACKUP_DIR/crontab.$CRON_HASH.bak-$stamp-$n"; n=$((n + 1)); done
  cp "$1" "$b" 2>/dev/null && [ -f "$b" ] || return 1
  printf '%s' "$b"
}

# cron_verify_block FILE EXPECT : FILE holds exactly one block and it equals the block file EXPECT (EXPECT empty: no block)
cron_verify_block() {
  cron_scan "$1"
  if [ -z "$2" ]; then
    [ "$B_COUNT" -eq 0 ] && [ "$E_COUNT" -eq 0 ]
    return
  fi
  [ "$(cron_block_state)" = present ] || return 1
  awk -v b="$B_LINE" -v e="$E_LINE" 'NR >= b && NR <= e' "$1" | cmp -s - "$2"
}

cron_jq_warning() {
  local jqdir
  jqdir="$(dirname -- "$(command -v jq)")"
  case "$jqdir" in
    /usr/bin|/bin) ;;
    *) printf 'Warning: jq is at %s, which is not on the PATH cron normally gives a job (/usr/bin:/bin). The tick needs jq, so it\n         would fail to start unless your cron PATH includes that directory. The block is not altered to compensate.\n' "$jqdir" ;;
  esac
}

# cron_render : the plan, on stdout. Calls no command at all (not even `crontab -l`).
cron_render() {
  cron_check_cadence
  printf 'Backend:     cron\n'
  printf 'Selected:    %s\n' "$BACKEND_WHY"
  printf 'Label:       %s\n' "$LABEL"
  printf 'Crontab:     the current user'"'"'s crontab, read with `%s -l` and written with `%s -`\n' "$CRONTAB" "$CRONTAB"
  printf 'Markers:     %s ... %s\n' "$BEGIN_MARK" "$END_MARK"
  printf 'On disk now: not read (a dry run calls no command). --install reads it, saves a copy to %s/crontab.%s.bak-<UTC stamp>,\n' "$CRON_BACKUP_DIR" "$CRON_HASH"
  printf '             then replaces a block with these markers in place, or appends this one; every other line stays as it is\n'
  printf 'Runs:        /bin/bash %s\n' "$TICK_SCRIPT"
  printf 'Every:       %s min (%s), working directory %s\n' "$TICK_MIN" "$(cron_schedule)" "$ROOT"
  printf 'Log:         %s\n' "$LOG_FILE"
  printf '\nThe block that would be written:\n'
  printf -- '--------------------------------------------------------------------------\n'
  cron_block
  printf -- '--------------------------------------------------------------------------\n'
  printf '\nThe commands that would run:\n  %s -l\n  %s -   (new crontab on stdin)\n' "$CRONTAB" "$CRONTAB"
  printf '\n'
  print_entries
  printf '\n'
  cron_jq_warning
  printf '\nThe trigger runs these scripts with YOUR privileges, with no session open. Inspect the registry above first.\n'
  printf 'Remove it again with: bash %s --uninstall --backend cron\n' "$SELF_PATH"
}

# cron_install : cadence, terminal gate, plan, typed confirmation, then read, back up, write, verify (roll back on failure).
cron_install() {
  local answer prev new back block backup rbk

  cron_check_cadence
  if [ ! -t 0 ] || [ ! -t 1 ]; then
    die 5 "--install needs a terminal on both stdin and stdout to ask for your confirmation; nothing was written. Run it yourself from a terminal (use --dry-run to see the plan)."
  fi
  cron_require_crontab

  cron_render
  printf '\nInstall this crontab block? Type yes to continue: '
  answer=""
  IFS= read -r answer || answer=""
  if [ "$answer" != "yes" ]; then
    printf '\nAborted: the answer was not "yes". Nothing was written.\n'
    exit 6
  fi

  cron_workdir
  prev="$CRON_WORK/prev"; new="$CRON_WORK/new"; back="$CRON_WORK/back"; block="$CRON_WORK/block"
  mkdir -p "$LOGS_DIR" 2>/dev/null || die 1 "cannot create the logs directory: $LOGS_DIR"
  cron_read "$prev" || die 1 "cannot read the current crontab (${CRONTAB} -l failed: ${CRON_ERR:-no message}); nothing was changed"
  cron_scan "$prev"
  [ "$(cron_block_state)" != malformed ] || cron_malformed_die

  # the backup comes before any write, and even when the crontab was empty
  backup="$(cron_backup "$prev")" || die 1 "cannot save a backup of the crontab under $CRON_BACKUP_DIR; nothing was changed"
  printf 'Saved a copy of the current crontab to %s\n' "$backup"

  cron_block > "$block"
  if [ "$(cron_block_state)" = present ]; then
    { cron_head $((B_LINE - 1)) "$prev"; cat "$block"; tail -n +$((E_LINE + 1)) "$prev"; } > "$new"
  else
    { cat "$prev"; if [ -s "$prev" ] && [ -n "$(tail -c 1 "$prev")" ]; then printf '\n'; fi; cat "$block"; } > "$new"
  fi

  if ! cron_write "$new"; then
    cron_write "$prev" >/dev/null 2>&1
    die 1 "writing the crontab failed; the previous content was written back. The backup is $backup"
  fi
  if ! cron_read "$back" || ! cron_verify_block "$back" "$block"; then
    if cron_write "$prev"; then rbk="the previous crontab was written back"; else rbk="WRITING THE PREVIOUS CRONTAB BACK ALSO FAILED: restore it from the backup"; fi
    die 1 "the crontab read back after the write does not hold exactly the new block; $rbk. The backup is $backup"
  fi
  printf '\nInstalled in the crontab: %s\n  runs /bin/bash %s every %s min\n  backup: %s\n  remove with: bash %s --uninstall --backend cron\n' \
    "$BEGIN_MARK" "$TICK_SCRIPT" "$TICK_MIN" "$backup" "$SELF_PATH"
}

# cron_uninstall : remove this project's block and nothing else
cron_uninstall() {
  local prev new back backup state rbk removed
  cron_require_crontab
  cron_workdir
  prev="$CRON_WORK/prev"; new="$CRON_WORK/new"; back="$CRON_WORK/back"
  cron_read "$prev" || die 1 "cannot read the current crontab (${CRONTAB} -l failed: ${CRON_ERR:-no message}); nothing was changed"
  cron_scan "$prev"
  state="$(cron_block_state)"
  case "$state" in
    absent) printf 'Nothing to uninstall: the crontab has no %s block.\n' "$BEGIN_MARK"; return 0 ;;
    malformed) cron_malformed_die ;;
  esac

  backup="$(cron_backup "$prev")" || die 1 "cannot save a backup of the crontab under $CRON_BACKUP_DIR; nothing was changed"
  printf 'Saved a copy of the current crontab to %s\n' "$backup"
  removed=$((E_LINE - B_LINE + 1))
  { cron_head $((B_LINE - 1)) "$prev"; tail -n +$((E_LINE + 1)) "$prev"; } > "$new"

  if ! cron_write "$new"; then
    cron_write "$prev" >/dev/null 2>&1
    die 1 "writing the crontab failed; the previous content was written back. The backup is $backup"
  fi
  if ! cron_read "$back" || ! cron_verify_block "$back" ""; then
    if cron_write "$prev"; then rbk="the previous crontab was written back"; else rbk="WRITING THE PREVIOUS CRONTAB BACK ALSO FAILED: restore it from the backup"; fi
    die 1 "the block is still in the crontab after the write; $rbk. The backup is $backup"
  fi
  printf 'Removed the %s lines of the %s block; every other crontab line was left as it was.\n' "$removed" "$BEGIN_MARK"
  if [ ! -s "$new" ]; then printf 'The crontab is now empty; it was left in place (not removed).\n'; fi
  printf 'Backups of the crontab (%s/crontab.%s.bak-*) were left in place.\n' "$CRON_BACKUP_DIR" "$CRON_HASH"
}

# cron_status : report only
cron_status() {
  local prev installed baked baked_min line
  printf 'Backend:             cron\n'
  printf 'Label:               %s\n' "$LABEL"
  printf 'Markers:             %s ... %s\n' "$BEGIN_MARK" "$END_MARK"
  printf 'Crontab command:     %s\n' "$CRONTAB"

  installed="unknown"
  if command -v "${CRONTAB_CMD[0]}" >/dev/null 2>&1; then
    cron_workdir
    prev="$CRON_WORK/prev"
    if cron_read "$prev"; then
      cron_scan "$prev"
      case "$(cron_block_state)" in
        present) installed="yes" ;;
        absent) installed="no" ;;
        *) installed="no (the crontab holds a malformed or duplicated block for this project; --install and --uninstall would refuse it)" ;;
      esac
    else
      installed="unknown (${CRONTAB} -l failed: ${CRON_ERR:-no message})"
    fi
  else
    installed="unknown (crontab command not found: ${CRONTAB_CMD[0]})"
  fi
  printf 'Installed:           %s\n' "$installed"
  if [ "$installed" = "yes" ]; then
    printf 'Loaded:              yes (cron reads the crontab itself; there is nothing to load)\n'
  else
    printf 'Loaded:              no\n'
  fi

  printf 'Current tick_minutes: %s (the block would fire every %s min)\n' "$TICK_MIN" "$TICK_MIN"
  case " ${CRON_ALLOWED//,/} " in
    *" $TICK_MIN "*) ;;
    *) printf 'cadence: tick_minutes %s is not allowed by the cron backend (allowed: %s); --install would refuse it\n' "$TICK_MIN" "$CRON_ALLOWED" ;;
  esac
  if [ "$installed" = "yes" ]; then
    line="$(awk -v b="$B_LINE" -v e="$E_LINE" 'NR > b && NR < e && $0 !~ /^#/ { print; exit }' "$prev")"
    baked="$(printf '%s\n' "$line" | sed -n 's|^\*/\([0-9][0-9]*\) \* \* \* \* .*|\1|p')"
    if [ -z "$baked" ]; then
      case "$line" in "0 * * * * "*) baked=60 ;; esac
    fi
    if is_uint "$baked" && [ "$baked" -gt 0 ]; then
      baked=$((10#$baked))
      baked_min="$baked"
      printf 'Installed interval:  %s s (%s min)\n' "$((baked * 60))" "$baked_min"
      if [ "$baked" -ne "$TICK_MIN" ]; then
        printf 'drift: the installed trigger ticks every %s min but tick_minutes is now %s. Fix it with: bash %s --install --backend cron\n' \
          "$baked_min" "$TICK_MIN" "$SELF_PATH"
      else
        printf 'drift: none (installed interval matches tick_minutes)\n'
      fi
    else
      printf 'Installed interval:  unreadable (no */N or hourly schedule line inside the block)\n'
      printf 'drift: unknown. Fix it with: bash %s --install --backend cron\n' "$SELF_PATH"
    fi
  elif [ "$installed" = "no" ]; then
    printf 'Installed interval:  n/a (not installed)\n'
  else
    printf 'Installed interval:  unknown\n'
  fi
  return 0
}

# ===================================================================================================================
# dispatch
# ===================================================================================================================

case "$BACKEND" in
  launchd) launchd_context ;;
  cron) cron_context ;;
esac

case "$MODE" in
  dry-run)   "${BACKEND}_render" ;;
  install)   "${BACKEND}_install" ;;
  uninstall) "${BACKEND}_uninstall" ;;
  status)    "${BACKEND}_status" ;;
esac
