#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/supervisor-requeue-breaker"
supervisor="$fixture/supervisor"
mkdir -p "$supervisor/autopi/alerts" "$fixture/repo"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$supervisor" MAC_AUTOPILOT_RUNTIME_DIR="$supervisor/autopi"
export REQUIRED_PR_CHECKS_FILE="$fixture/required-pr-checks.json"
printf '%s\n' '{"required":[],"current_regression":"","legacy_regression":[]}' > "$REQUIRED_PR_CHECKS_FILE"
jq '.auto_merge = false | .advisor = false | .precheck = false | .supervisor_arbiter.enabled = true' \
  "$script_dir/../config.template.json" > "$supervisor/autopi/config.json"
printf '%s\n' '{"units":[]}' > "$supervisor/autopi/units.json"
printf '%s\n' '{"workers":[]}' > "$supervisor/autopi/workers.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$script_dir/../scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
SCHED_LOCK_HELD=true
LOG="$MAC_AUTOPILOT_RUNTIME_DIR/scheduler.log"
UNITS="$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
STAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
head_a=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
head_b=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
failures=0

expect_equal() {
  if [[ "$2" != "$3" ]]; then
    printf 'not ok - %s: expected %s, got %s\n' "$1" "$2" "$3" >&2
    failures=$((failures + 1))
  fi
}

write_breaker_unit() {
  jq -cn --arg head "$1" --arg id "$2" --argjson pr "${3:-null}" '{units:[{
    id:$id,stage:"supervisor-review",pr:$pr,lane:"direct-main",branch:"agent/issue-7769",task:"repair the issue",
    self_check_status:"red",parked_reason:"repair-breaker",unpark_condition:"a supervisor decision",
    parked_from_stage:"repair-pending",stop_loss_park_head:$head,repair_breaker_pending:true,repair_breaker_head:$head,
    history:[
      {stage:"review-request-changes",result:$head,at:"2026-12-14T12:00:00Z"},
      {stage:"repair-no-push",result:("head "+$head+" unchanged after repair"),at:"2026-12-14T13:00:00Z"},
      {stage:"repair-no-push",result:("head "+$head+" unchanged after repair"),at:"2026-12-14T14:00:00Z"},
      {stage:"repair-breaker",result:("head "+$head+": 2 consecutive repair runs ended on it without a push"),at:"2026-12-14T14:01:00Z"}
    ]}]}' > "$UNITS"
}

tick_pr_state() { printf 'OPEN\n'; }
CURRENT_PR_HEAD="$head_a"
tick_pr_head() { printf '%s\n' "$CURRENT_PR_HEAD"; }

write_breaker_unit "$head_a" issue-7769
supervisor_requeue_unit issue-7769 requeue 'resume the repair' \
  '{"decision":"Supervisor arbitration: requeue","why":"resume work","evidence":"fixture","owner":"supervisor"}' || :
expect_equal 'a generic requeue cannot cross a fired same-head breaker' parked "$(jq -r '.units[0].stage' "$UNITS")"
expect_equal 'a blocked requeue does not record a requeue event' 0 "$(jq -r '[.units[0].history[] | select(.stage=="supervisor-requeue")] | length' "$UNITS")"
expect_equal 'a blocked repair-breaker park stays eligible for a new ruling' 1 "$(supervisor_arbiter_candidates | jq -s '[.[] | select(.id=="issue-7769")] | length')"
expect_equal 'the blocked unit waits for new evidence' true "$(jq -r '.units[0].repair_breaker_waiting_for_evidence // false' "$UNITS")"

supervisor_requeue_unit issue-7769 requeue 'resume the repair' \
  '{"decision":"Supervisor arbitration: requeue","why":"backend failed","evidence":"repair-breaker backend failure","owner":"supervisor"}' || :
expect_equal 'backend failure alone does not waive the same-head breaker' parked "$(jq -r '.units[0].stage' "$UNITS")"
expect_equal 'backend failure alone cannot record another requeue' 0 "$(jq -r '[.units[0].history[] | select(.stage=="supervisor-requeue")] | length' "$UNITS")"

supervisor_requeue_unit issue-7769 requeue \
  'New fix: change the target lookup to use the configured registry before retrying the self-check.' \
  '{"decision":"Supervisor arbitration: requeue","why":"new fix","evidence":"fixture","owner":"supervisor"}' || :
expect_equal 'a ruling that names a new fix can requeue' repair-pending "$(jq -r '.units[0].stage' "$UNITS")"
expect_equal 'the new fix is recorded as breaker evidence' 1 "$(jq -r '[.units[0].history[] | select(.stage=="repair-breaker-evidence")] | length' "$UNITS")"
expect_equal 'the new fix consumes the old breaker marker' false "$(jq -r '.units[0].repair_breaker_pending // false' "$UNITS")"
jq --arg head "$head_a" '.units[0].history += [{stage:"repair-no-push",result:("head "+$head+" unchanged after repair"),at:"2026-12-14T15:00:00Z"}]' "$UNITS" > "$UNITS.next" && mv "$UNITS.next" "$UNITS"
repair_breaker issue-7769 "$fixture/missing-report.md" || :
expect_equal 'the new-fix round starts a fresh same-head budget' repair-pending "$(jq -r '.units[0].stage' "$UNITS")"

write_breaker_unit "$head_a" issue-7769 779
CURRENT_PR_HEAD="$head_b"
supervisor_requeue_unit issue-7769 requeue 'resume the repair' \
  '{"decision":"Supervisor arbitration: requeue","why":"head moved","evidence":"fixture","owner":"supervisor"}' || :
expect_equal 'a changed PR head can requeue' repair-pending "$(jq -r '.units[0].stage' "$UNITS")"
expect_equal 'a changed head clears the old breaker marker' false "$(jq -r '.units[0].repair_breaker_pending // false' "$UNITS")"
expect_equal 'the changed head is recorded as breaker evidence' 1 "$(jq -r '[.units[0].history[] | select(.stage=="repair-breaker-evidence")] | length' "$UNITS")"

write_breaker_unit "$head_a" issue-7769
supervisor_requeue_unit issue-7769 requeue 'resume the repair' \
  '{"decision":"Supervisor arbitration: requeue","why":"explicit waiver","evidence":"fixture","owner":"supervisor","repair_breaker_waiver":true}' || :
expect_equal 'an explicit breaker waiver can requeue' repair-pending "$(jq -r '.units[0].stage' "$UNITS")"
expect_equal 'the waiver consumes the old breaker marker' false "$(jq -r '.units[0].repair_breaker_pending // false' "$UNITS")"

if (( failures > 0 )); then
  printf 'supervisor-requeue-breaker.test.sh: %s failure(s)\n' "$failures" >&2
  exit 1
fi
printf '%s\n' 'supervisor-requeue-breaker.test.sh: pass'
