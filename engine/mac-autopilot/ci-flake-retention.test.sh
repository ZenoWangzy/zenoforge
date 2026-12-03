#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/ci-flake-retention"
export AGENT_HOME="$fixture/agent"
export ZF_REPO_DIR="$MODEL_POLICY_TEST_REPO"
mkdir -p "$fixture/runtime/alerts" "$AGENT_HOME/logs"
A="$fixture/runtime"
LOG="$A/scheduler.log"
ledger="$AGENT_HOME/logs/ci-flakes.log"
appender_lock_attempted="$fixture/appender-lock-attempted"
source "$here/scheduler.d/cleanup.sh"

fail() { printf 'ci-flake-retention.test.sh: %s\n' "$*" >&2; exit 1; }

date_at() {
  date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ
}

shared_reader() {
  local reader="$1" since="$2"
  (
    source "$MODEL_POLICY_TEST_REPO/engine/night/main-ci-recovery.sh" handle pipeline-suites 0 0 queued none ""
    "$reader" "$test_name" "$since"
  )
}

shared_recent_run_count() { shared_reader main_ci_recent_run_count "$1"; }

shared_evidence() {
  shared_reader main_ci_test_evidence "$1"
}

shared_append() {
  (
    source "$MODEL_POLICY_TEST_REPO/engine/night/main-ci-recovery.sh" handle pipeline-suites 0 0 queued none ""
    CI_FLAKE_RETENTION_TEST_APPENDER=1
    main_ci_record_ledger_row "$inside" 'Pipeline suites' 'run-during-prune' 'unit-test-d' "$test_name"
  )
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
raced_row="$inside"$'\t''Pipeline suites'$'\t''run-during-prune'$'\t''unit-test-d'$'\t'"$test_name"
printf '%s\n' "$old_row" "$recent_row_a" "$recent_row_b" "$recent_row_c" > "$ledger"

before_count="$(shared_recent_run_count "$since")"
before_evidence="$(shared_evidence "$since")"
expected_evidence_before="$(printf -- '- %s | Pipeline suites | run run-1 | job unit-test-a\n- %s | Pipeline suites | run run-1 | job unit-test-b\n- %s | Pipeline suites | run run-2 | job unit-test-c' "$inside" "$inside" "$inside")"
expected_initial_rows="$(printf '%s\n%s\n%s\n%s' "$old_row" "$recent_row_a" "$recent_row_b" "$recent_row_c")"
expected_rows="$(printf '%s\n%s\n%s\n%s' "$recent_row_a" "$recent_row_b" "$recent_row_c" "$raced_row")"
[[ "$(cat "$ledger")" == "$expected_initial_rows" ]] || fail 'fixture rows do not match the retention case'
[[ "$before_count" == 2 ]] || fail 'fixture does not produce two recent runs'
[[ "$before_evidence" == "$expected_evidence_before" ]] || fail 'fixture evidence does not match the recent ledger rows'

real_awk="$(type -P awk)"
real_flock="$(type -P flock)"
awk_calls=0
appender_pid=''
flock() {
  [[ "${CI_FLAKE_RETENTION_TEST_APPENDER:-}" == 1 ]] && : > "$appender_lock_attempted"
  "$real_flock" "$@"
}
awk() {
  "$real_awk" "$@" || return $?
  awk_calls=$((awk_calls + 1))
  if (( awk_calls == 2 )); then
    flock -n "$ledger.lock" true && fail 'prune did not hold the ledger lock during its final snapshot'
    shared_append &
    appender_pid=$!
    for _ in {1..100}; do
      [[ -e "$appender_lock_attempted" ]] && break
      sleep 0.01
    done
    [[ -e "$appender_lock_attempted" ]] || fail 'appender did not attempt the ledger lock during the final prune snapshot'
  fi
}

rotate_logs
[[ -n "$appender_pid" ]] || fail 'prune did not start the concurrent appender'
wait "$appender_pid" || fail 'the concurrent appender failed'

after_count="$(shared_recent_run_count "$since")"
after_evidence="$(shared_evidence "$since")"
expected_evidence_after="$(printf -- '- %s | Pipeline suites | run run-1 | job unit-test-a\n- %s | Pipeline suites | run run-1 | job unit-test-b\n- %s | Pipeline suites | run run-2 | job unit-test-c\n- %s | Pipeline suites | run run-during-prune | job unit-test-d' "$inside" "$inside" "$inside" "$inside")"
[[ "$awk_calls" -ge 2 ]] || fail 'cleanup did not re-read the ledger after the concurrent append'
[[ "$after_count" == "$((before_count + 1))" ]] || fail 'cleanup lost the run appended after the prune snapshot'
[[ "$after_evidence" == "$expected_evidence_after" ]] || fail 'cleanup changed recent evidence rows or lost the concurrent append'
[[ "$(cat "$ledger")" == "$expected_rows" ]] || fail 'append after the prune snapshot did not survive cleanup'
