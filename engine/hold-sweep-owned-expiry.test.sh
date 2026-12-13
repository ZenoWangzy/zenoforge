#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/hold-sweep-owned-expiry"
mkdir -p "$fixture" "$AGENT_HOME/state"
export ZF_REPO=test/repo REPO=test/repo
source "$SCRIPT_DIR/lib.sh"
now_epoch="$(date -u +%s)"
created_at="$(date -u -d "@$((now_epoch - 3600))" +%Y-%m-%dT%H:%M:%SZ)"
expires_at="$(date -u -d "@$((now_epoch - 60))" +%Y-%m-%dT%H:%M:%SZ)"
jq -cn --arg created "$created_at" --arg expires "$expires_at" '{state:"on-hold",hold:{holder:"supervisor",kind:"recut-loop",created_at:$created,expires_at:$expires,stage_before:"ready-for-agent",durable_record:true,release_condition:"recut loop size ruling"}}' > "$AGENT_HOME/state/7968.json"
gh() {
  [[ "$1:${2:-}" == issue:list ]] || return 1
  jq -cn '[7968,8076,7969] | map({number:.,state:"OPEN",stateReason:null,closedAt:null,labels:[{name:"on-hold"}],title:"fixture",updatedAt:"2026-12-12T20:00:00Z"})'
}
hold_sweep_comments() { printf '%s\n' '[]'; }
guarded_issue_comment() { printf '%s\n' "$2" > "$fixture/expiry-comment.txt"; }
gh_tick_attempt_timeout_sec() { printf '%s\n' 60; }
scheduler_requeue_issue() {
  local n="$1"
  SUPERVISOR_HOLD_OWNER_STATE=running
  SCHEDULER_REQUEUE_RESULT=owned
  printf '%s\t%s\t%s\t%s\n' "$n" 0 "$SCHEDULER_REQUEUE_RESULT" "$SUPERVISOR_HOLD_OWNER_STATE" >> "$fixture/requeue-result.txt"
  return 0
}
jq -cn --arg created "$created_at" --arg expires "$expires_at" '{state:"on-hold",hold:{holder:"supervisor",kind:"external-deliverable",created_at:$created,expires_at:$expires,stage_before:"ready-for-agent",durable_record:true,release_condition:"deliverable received"}}' > "$AGENT_HOME/state/7969.json"
jq -cn --arg created "$created_at" --arg expires "$expires_at" '{state:"on-hold",hold:{holder:"supervisor",kind:"recut-loop",created_at:$created,expires_at:$expires,stage_before:"ready-for-agent",durable_record:true,release_condition:"recut loop: 3 recut rounds without delivered children (limit 3); supervisor rules the size"}}' > "$AGENT_HOME/state/8076.json"
status=0
hold_sweep > "$fixture/stdout.txt" 2> "$fixture/stderr.txt" || status=$?
[[ "$status" == 1 ]] || { printf 'FAIL: hold_sweep status=%s, expected 1\n' "$status" >&2; cat "$fixture/stdout.txt" "$fixture/stderr.txt" >&2; exit 1; }
grep -Fxq $'7968\t0\towned\trunning' "$fixture/requeue-result.txt" || { echo 'FAIL: ordinary expiry did not reproduce the owned success-status handoff' >&2; exit 1; }
grep -Fxq $'8076\t0\towned\trunning' "$fixture/requeue-result.txt" || { echo 'FAIL: issue 8076 recut-loop expiry did not reproduce the owned success-status handoff' >&2; exit 1; }
grep -Fxq $'7969\t0\towned\trunning' "$fixture/requeue-result.txt" || { echo 'FAIL: special expiry did not reproduce the owned success-status handoff' >&2; exit 1; }
jq -e '.state == "on-hold" and .hold.kind == "recut-loop" and .hold_sweep_refusal.reason == "scheduler-requeue-owned"' "$AGENT_HOME/state/7968.json" >/dev/null || { echo 'FAIL: refused expiry was not retained in issue state' >&2; cat "$AGENT_HOME/state/7968.json" >&2; exit 1; }
jq -e '.state == "on-hold" and .hold.kind == "external-deliverable" and .hold_sweep_refusal.reason == "scheduler-requeue-owned"' "$AGENT_HOME/state/7969.json" >/dev/null || { echo 'FAIL: refused special expiry was not retained in issue state' >&2; cat "$AGENT_HOME/state/7969.json" >&2; exit 1; }
jq -e '.state == "on-hold" and .hold.kind == "recut-loop" and .hold_sweep_refusal.reason == "scheduler-requeue-owned"' "$AGENT_HOME/state/8076.json" >/dev/null || { echo 'FAIL: refused issue 8076 expiry was not retained in issue state' >&2; cat "$AGENT_HOME/state/8076.json" >&2; exit 1; }
grep -Fq 'scheduler requeue returned owned' "$fixture/stderr.txt" || { echo 'FAIL: owned requeue was not reported' >&2; cat "$fixture/stderr.txt" >&2; exit 1; }
grep -Fq 'Attempting to resume at stage ready-for-agent' "$fixture/expiry-comment.txt" || { echo 'FAIL: expiry comment does not describe an attempted handoff' >&2; cat "$fixture/expiry-comment.txt" >&2; exit 1; }
! grep -Fq 'Resuming at stage ready-for-agent' "$fixture/expiry-comment.txt" || { echo 'FAIL: expiry comment claimed the issue resumed before the handoff succeeded' >&2; exit 1; }
printf '%s\n' 'ok - an owned expired-hold requeue records refusal and does not claim the issue resumed'
