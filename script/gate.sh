#!/usr/bin/env bash
# The release gate: everything this Mac can check about the code by itself.
#
#   script/gate.sh          build, full suite, barrages, eval thresholds
#   script/gate.sh --fast   build and barrages (the pre-push hook)
#
#   MACBRAIN_GATE_STRICT=1        eval results measured on other code fail
#   MACBRAIN_EVAL_RESULTS_DIR     default: eval/results
#   MACBRAIN_EVAL_SNAPSHOTS_DIR   default: eval/snapshots
#
# Every step runs even when an earlier one failed (except after a failed
# build); the end lists what failed, and the exit status is 1.
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/bundle.sh
source "$ROOT_DIR/script/lib/bundle.sh"
cd "$ROOT_DIR" || exit 1

FAST=0
case "${1:-}" in
  --fast) FAST=1 ;;
  "") ;;
  *) echo "usage: $0 [--fast]" >&2; exit 2 ;;
esac

LOG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/macbrain-gate.XXXXXX")" || exit 1
FAILED=()
SKIPPED=()

# The suites that ask what must never happen: another source's or an
# irrelevant record's content in an answer.
BARRAGES=(ProductionPromptBarrageTests PublicQuestionLeakBarrageTests ConnectorAdversarialE2ETests)

# run <name> <log file name> <command…>
run() {
  local name="$1" log="$LOG_DIR/$2" started=$SECONDS
  shift 2
  echo "==> $name"
  if "$@" >"$log" 2>&1; then
    echo "    passed in $((SECONDS - started))s"
    return 0
  fi
  echo "    FAILED after $((SECONDS - started))s; the log is $log"
  # What failed, without the output of the thousand tests that passed.
  grep -E 'error: |✘ |Fatal error' "$log" | head -n 40 | cut -c1-300 | sed 's/^/    /'
  FAILED+=("$name")
  return 1
}

if run "Build" build.log swift_package build --disable-sandbox --build-tests; then
  if [[ $FAST = 0 ]]; then
    run "Full test suite" tests.log swift_package test --disable-sandbox --skip-build
  fi
  for barrage in "${BARRAGES[@]}"; do
    if run "Barrage: $barrage" "$barrage.log" swift_package test --disable-sandbox --skip-build --filter "MacBrainTests.$barrage"; then
      # A filter for a renamed suite matches nothing and "passes".
      if ! grep -qE 'Executed [1-9][0-9]* test|Test run with [1-9][0-9]* test' "$LOG_DIR/$barrage.log"; then
        echo "    FAILED: no test of that name ran"
        FAILED+=("Barrage: $barrage (no test of that name ran)")
      fi
    fi
  done
else
  SKIPPED+=("every test: the build failed")
fi

if [[ $FAST = 0 ]]; then
  RESULTS="${MACBRAIN_EVAL_RESULTS_DIR:-$ROOT_DIR/eval/results}"
  SNAPSHOTS="${MACBRAIN_EVAL_SNAPSHOTS_DIR:-$ROOT_DIR/eval/snapshots}"
  echo "==> Eval thresholds"
  if [[ -n "$(ls -A "$SNAPSHOTS" 2>/dev/null)" ]]; then
    CHECK=(python3 -I "$ROOT_DIR/script/check_eval_thresholds.py" "$ROOT_DIR/eval/thresholds.json" "$RESULTS")
    [[ "${MACBRAIN_GATE_STRICT:-0}" = 1 ]] && CHECK+=(--strict)
    "${CHECK[@]}" || FAILED+=("Eval thresholds")
  else
    echo "    skipped: no snapshot in $SNAPSHOTS"
    SKIPPED+=("answer accuracy: no eval snapshot on this Mac")
  fi
fi

echo
echo "Logs: $LOG_DIR"
for item in ${SKIPPED[@]+"${SKIPPED[@]}"}; do echo "NOT CHECKED: $item"; done
if [[ ${#FAILED[@]} -gt 0 ]]; then
  echo "GATE FAILED:"
  printf '  - %s\n' "${FAILED[@]}"
  exit 1
fi
if [[ ${#SKIPPED[@]} -gt 0 ]]; then
  echo "GATE PASSED, except for what was not checked"
else
  echo "GATE PASSED"
fi
