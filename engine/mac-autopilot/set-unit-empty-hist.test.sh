#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/set-unit-empty-hist"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor" MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
mkdir -p "$MAC_AUTOPILOT_ROOT" "$MAC_AUTOPILOT_RUNTIME_DIR/alerts"
cp "$script_dir/config.template.json" "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '%s\n' '{"units":[{"id":"issue-9114","stage":"review-pending","self_check_pid":913,"self_check_start":"2026-12-14T02:00:00Z","history":[]}]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$script_dir/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

fail() { echo "set-unit-empty-hist.test.sh: $*" >&2; exit 1; }

assert_issue_9114_ledger_unchanged() {
  local before="$1"
  cmp -s <(printf '%s\n' "$before") "$UNITS" || fail 'refusal changed the ledger'
  jq -e '.units | length == 1 and .[0].id == "issue-9114" and .[0].self_check_pid == 913 and .[0].history == []' "$UNITS" >/dev/null \
    || fail 'ledger was unreadable or the issue-9114 row changed after refusal'
}

empty_hist_update_is_refused_without_colliding_with_missing_id() {
  local before hist_output hist_rc=0 empty_hist_rc=0 missing_rc=0
  before="$(cat "$UNITS")"
  hist_output="$(hist x y '{')" || hist_rc=$?
  [[ "$hist_rc" != 0 ]] || fail 'hist returned success after jqf failed'
  [[ -z "$hist_output" ]] || fail 'failed hist unexpectedly emitted an update expression'

  set_unit issue-9114 "$(hist x y '{') | del(.a)" || empty_hist_rc=$?
  set_unit missing '.note="lost"' || missing_rc=$?

  [[ "$missing_rc" == 3 ]] || fail "missing id returned rc=$missing_rc, want 3"
  [[ "$empty_hist_rc" != "$missing_rc" ]] \
    || fail "empty hist update returned rc=$empty_hist_rc, same as missing id; $(grep -F 'jqf error (rc=3) in set_unit' "$LOG" | tail -1)"
  [[ "$empty_hist_rc" == "$SET_UNIT_INVALID_UPDATE_RC" ]] \
    || fail "empty hist update returned rc=$empty_hist_rc, want named refusal rc=$SET_UNIT_INVALID_UPDATE_RC"
  grep -Fq 'hist error stage=x reason=jqf-failed rc=' "$LOG" \
    || fail 'hist jqf failure was not made visible in the scheduler log'
  grep -Fq 'set-unit-refused unit=issue-9114 reason=update-expression-starts-with-pipe' "$LOG" \
    || fail 'leading-pipe refusal did not log its unit and reason'
  assert_issue_9114_ledger_unchanged "$before"
}

empty_hist_update_is_refused_without_colliding_with_missing_id

before="$(cat "$UNITS")"
empty_expr_rc=0
set_unit issue-9114 '  ' || empty_expr_rc=$?
[[ "$empty_expr_rc" == "$SET_UNIT_INVALID_UPDATE_RC" ]] || fail "empty expression returned rc=$empty_expr_rc"
grep -Fq 'set-unit-refused unit=issue-9114 reason=empty-update-expression' "$LOG" \
  || fail 'empty-expression refusal did not log its unit and reason'
assert_issue_9114_ledger_unchanged "$before"

compile_rc=0
set_unit issue-9114 '.stage |' || compile_rc=$?
[[ "$compile_rc" == "$SET_UNIT_INVALID_UPDATE_RC" ]] || fail "jq compile error returned rc=$compile_rc, want $SET_UNIT_INVALID_UPDATE_RC"
[[ "$compile_rc" != 3 ]] || fail 'jq compile error reused the missing-id rc'
grep -Fq 'set-unit-refused unit=issue-9114 reason=jq-compile-error' "$LOG" \
  || fail 'jq compile refusal did not log its unit and reason'
assert_issue_9114_ledger_unchanged "$before"

echo 'ok - empty hist updates are refused without colliding with missing-unit writes'
