#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# scripts/cleanup-session-step.sh - one step of the builtin `cleanup-session` workflow (E107_S04_T01)
#
# The workflow engine halts a run when a compute step exits non-zero (run-compute.sh: step `failed`, run
# `failed`, no later step runs). The two cleanup steps must be independent, so the workflow never calls the
# underlying scripts directly: each step calls this wrapper, which runs the underlying command, prints its
# output, records the command's exit code on a final line, and ALWAYS exits 0. A failing step one therefore
# cannot skip step two, and the exit code still shows in the step output (and so in the tick log).
#
# It is also the reason the steps are possible at all: a compute `command` must be one executable file, and
# skills/j-tidy/scripts/auto-safe.sh is not executable, so the wrapper invokes both underlying scripts through
# `bash`.
#
# ---------------------------------------------------------------------------
# USAGE
# ---------------------------------------------------------------------------
#   cleanup-session-step.sh reap     bash skills/j-reap/scripts/reap.sh --scratchpad --reap --json
#   cleanup-session-step.sh tidy     bash skills/j-tidy/scripts/auto-safe.sh
#   cleanup-session-step.sh -h | --help      print this usage on stdout, exit 0
#
# Both underlying scripts act on the CURRENT directory (the project anchor, where run-compute.sh starts a step):
# reap.sh's --project-dir and auto-safe.sh's --repo both default to it, so neither is passed. `--own-scratchpad`
# is never passed: unattended there is no invoking session whose own loops must be spared.
#
# The scripts are taken from this file's own package (the directory above scripts/), so the wrapper works from a
# checkout of the framework and from node_modules/@jenga-ai/agent/ alike.
#
# STDOUT   the underlying command's stdout, then one last line:  cleanup-session-step: <reap|tidy> exit=<n>
# STDERR   the underlying command's stderr, unchanged
# EXIT     0 always, for a recognised step name; 2 for a usage error (no step, an unknown step, extra arguments),
#          which is a mistake in the workflow definition and is meant to fail the run
#
# TEST SEAMS  JENGA_CLEANUP_REAP_SCRIPT and JENGA_CLEANUP_TIDY_SCRIPT replace the underlying script path
# (tests/cleanup-session-workflow.bats uses them to force a failing step one). Never set them for a real run.
# ---------------------------------------------------------------------------

set -u

SELF="cleanup-session-step.sh"
HERE="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
PKG="$HERE/.."

usage() {
  printf '%s\n' "Usage: $SELF reap | tidy" \
    "  reap  bash skills/j-reap/scripts/reap.sh --scratchpad --reap --json" \
    "  tidy  bash skills/j-tidy/scripts/auto-safe.sh" \
    "Runs the command, prints its output and a final 'cleanup-session-step: <step> exit=<n>' line, always exits 0."
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

if [ "$#" -ne 1 ]; then
  usage >&2
  exit 2
fi

step="$1"
case "$step" in
  reap)
    script="${JENGA_CLEANUP_REAP_SCRIPT:-$PKG/skills/j-reap/scripts/reap.sh}"
    set -- --scratchpad --reap --json
    ;;
  tidy)
    script="${JENGA_CLEANUP_TIDY_SCRIPT:-$PKG/skills/j-tidy/scripts/auto-safe.sh}"
    set --
    ;;
  *)
    usage >&2
    printf '%s\n' "Error: unknown step '$step' (expected reap or tidy)" >&2
    exit 2
    ;;
esac

rc=0
if [ -f "$script" ]; then
  bash "$script" "$@" </dev/null
  rc=$?
else
  printf '%s\n' "Error: $script not found" >&2
  rc=127
fi

printf 'cleanup-session-step: %s exit=%s\n' "$step" "$rc"
exit 0
