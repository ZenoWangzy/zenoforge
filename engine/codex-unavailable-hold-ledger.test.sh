#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
HOLD_HOME="$AGENT_HOME/codex-hold-ledger"
mkdir -p "$HOLD_HOME"
CODEX_UNAVAILABLE_MARKER_FILE="$HOLD_HOME/marker"
CODEX_UNAVAILABLE_HOLD_LEDGER="$HOLD_HOME/ledger"
CODEX_UNAVAILABLE_TICK_FILE="$HOLD_HOME/tick"
eval "$(sed -n '/^codex_unavailable_until() {/,/^}/p; /^codex_unavailable() {/p; /^codex_hold_overlap() {/,/^}/p' "$SCRIPT_DIR/lib.d/codex-budget.sh")"
eval "$(sed -n '/^advisor_hold_clock() {/,/^}/p' "$SCRIPT_DIR/lib.d/advisor-batch.sh")"

NOW=1000
date() {
  if [[ "${1:-}" == +%s ]]; then
    printf '%s\n' "$NOW"
  else
    command date "$@"
  fi
}

assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    printf 'ok - %s\n' "$label"
  else
    printf 'not ok - %s (expected [%s], got [%s])\n' "$label" "$expected" "$actual"
    exit 1
  fi
}

printf '%s\n' 100000 > "$CODEX_UNAVAILABLE_MARKER_FILE"
printf '%s 1\n' "$NOW" > "$CODEX_UNAVAILABLE_TICK_FILE"
legacy_ledger="$HOLD_HOME/uncoalesced"
for ((sample = 0; sample < 100; sample++)); do
  start=$((1000 + sample * 60))
  NOW=$((start + 60))
  printf '%s %s\n' "$start" "$NOW" >> "$legacy_ledger"
  advisor_hold_clock
done

assert_eq '100 held samples coalesce into one two-column interval' 1 "$(wc -l < "$CODEX_UNAVAILABLE_HOLD_LEDGER" | tr -d '[:space:]')"
assert_eq 'overlap at the hold start is zero' 0 "$(codex_hold_overlap 0 1000)"
assert_eq 'overlap during the hold matches the sampled interval' 3000 "$(codex_hold_overlap 1000 4000)"
assert_eq 'coalescing preserves the uncoalesced held seconds' \
  "$(CODEX_UNAVAILABLE_HOLD_LEDGER="$legacy_ledger" codex_hold_overlap 1000 7000)" \
  "$(codex_hold_overlap 1000 7000)"

NOW=7060
printf '%s\n' 7059 > "$CODEX_UNAVAILABLE_MARKER_FILE"
advisor_hold_clock
assert_eq 'the first unheld sample closes the interval' 6060 "$(codex_hold_overlap 1000 7060)"

NOW=7120
advisor_hold_clock
NOW=7180
printf '%s\n' 100000 > "$CODEX_UNAVAILABLE_MARKER_FILE"
advisor_hold_clock
NOW=7240
advisor_hold_clock
NOW=7300
printf '%s\n' 7299 > "$CODEX_UNAVAILABLE_MARKER_FILE"
advisor_hold_clock
assert_eq 'a later hold remains a separate interval' 2 "$(wc -l < "$CODEX_UNAVAILABLE_HOLD_LEDGER" | tr -d '[:space:]')"
assert_eq 'the later hold contributes only its own observed seconds' 180 "$(codex_hold_overlap 7060 8000)"

RESTART_HOME="$HOLD_HOME/restart"
mkdir -p "$RESTART_HOME"
CODEX_UNAVAILABLE_MARKER_FILE="$RESTART_HOME/marker"
CODEX_UNAVAILABLE_HOLD_LEDGER="$RESTART_HOME/ledger"
CODEX_UNAVAILABLE_TICK_FILE="$RESTART_HOME/tick"
printf '%s\n' 100000 > "$CODEX_UNAVAILABLE_MARKER_FILE"
NOW=1000
printf '%s 1\n' "$NOW" > "$CODEX_UNAVAILABLE_TICK_FILE"
NOW=1060
advisor_hold_clock
NOW=10000
NOW="$NOW" \
  CODEX_UNAVAILABLE_MARKER_FILE="$CODEX_UNAVAILABLE_MARKER_FILE" \
  CODEX_UNAVAILABLE_HOLD_LEDGER="$CODEX_UNAVAILABLE_HOLD_LEDGER" \
  CODEX_UNAVAILABLE_TICK_FILE="$CODEX_UNAVAILABLE_TICK_FILE" \
  bash -c '
    SCRIPT_DIR="$1"
    eval "$(sed -n "/^codex_unavailable_until() {/,/^}/p; /^codex_unavailable() {/p" "$SCRIPT_DIR/lib.d/codex-budget.sh")"
    eval "$(sed -n "/^advisor_hold_clock() {/,/^}/p" "$SCRIPT_DIR/lib.d/advisor-batch.sh")"
    date() { printf "%s\\n" "$NOW"; }
    advisor_hold_clock
  ' _ "$SCRIPT_DIR"
assert_eq 'a restart gap does not extend the last observed interval' 0 "$(codex_hold_overlap 1060 10000)"
NOW=10060
advisor_hold_clock
assert_eq 'sampling after restart resumes at the new observed endpoint' 60 "$(codex_hold_overlap 10000 10060)"
