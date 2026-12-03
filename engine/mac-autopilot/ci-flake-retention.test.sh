#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/ci-flake-retention"
export AGENT_HOME="$fixture/agent"
mkdir -p "$fixture/runtime/alerts" "$AGENT_HOME/logs"
A="$fixture/runtime"
LOG="$A/scheduler.log"
ledger="$AGENT_HOME/logs/ci-flakes.log"
source "$here/scheduler.d/cleanup.sh"

fail() { printf 'ci-flake-retention.test.sh: %s\n' "$*" >&2; exit 1; }

date_at() {
  date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ
}

recent_run_count() {
  awk -F '\t' -v since="$1" -v test="$2" \
    '$1 >= since && $5 == test {seen[$2 FS $3]=1} END {for (run in seen) count++; print count+0}' \
    "$ledger"
}

recent_evidence() {
  awk -F '\t' -v since="$1" -v test="$2" \
    '$1 >= since && $5 == test {printf "- %s | %s | run %s | job %s\n", $1, $2, $3, $4}' \
    "$ledger"
}

test_name='engine/mac-autopilot/scheduler-gates.test.sh'
now="$(date -u +%s)"
cutoff_epoch=$((now - 604800))
since="$(ci_flake_retention_cutoff)"
outside="$(date_at "$((cutoff_epoch - 60))")"
inside="$(date_at "$((cutoff_epoch + 60))")"
old_row="$outside"$'\t''Pipeline suites'$'\t''old-run'$'\t''unit-test'$'\t'"$test_name"
recent_row_a="$inside"$'\t''Pipeline suites'$'\t''run-1'$'\t''unit-test-a'$'\t'"$test_name"
recent_row_b="$inside"$'\t''Pipeline suites'$'\t''run-1'$'\t''unit-test-b'$'\t'"$test_name"
recent_row_c="$inside"$'\t''Pipeline suites'$'\t''run-2'$'\t''unit-test-c'$'\t'"$test_name"
printf '%s\n' "$old_row" "$recent_row_a" "$recent_row_b" "$recent_row_c" > "$ledger"

before_count="$(recent_run_count "$since" "$test_name")"
before_evidence="$(recent_evidence "$since" "$test_name")"
expected_rows="$(printf '%s\n%s\n%s\n' "$recent_row_a" "$recent_row_b" "$recent_row_c")"
expected_evidence="$(printf -- '- %s | Pipeline suites | run run-1 | job unit-test-a\n- %s | Pipeline suites | run run-1 | job unit-test-b\n- %s | Pipeline suites | run run-2 | job unit-test-c' "$inside" "$inside" "$inside")"

[[ "$before_count" == 2 ]] || fail 'fixture does not produce two recent runs'
[[ "$before_evidence" == "$expected_evidence" ]] || fail 'fixture evidence does not match the recent ledger rows'

rotate_logs

after_count="$(recent_run_count "$since" "$test_name")"
after_evidence="$(recent_evidence "$since" "$test_name")"
[[ "$after_count" == "$before_count" ]] || fail 'cleanup changed the recent run count'
[[ "$after_evidence" == "$before_evidence" ]] || fail 'cleanup changed recent evidence rows'
[[ "$(cat "$ledger")" == "$expected_rows" ]] || fail 'cleanup did not remove only the out-of-window row'
