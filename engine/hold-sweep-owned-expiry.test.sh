#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/hold-sweep-owned-expiry"
mkdir -p "$fixture/land-queue/requests" "$AGENT_HOME/state"
export ZF_REPO=test/repo REPO=test/repo ZF_LAND_QUEUE_DIR="$fixture/land-queue"
source "$SCRIPT_DIR/lib.sh"
now_epoch="$(date -u +%s)"
created_at="$(date -u -d "@$((now_epoch - 3600))" +%Y-%m-%dT%H:%M:%SZ)"
expires_at="$(date -u -d "@$((now_epoch - 60))" +%Y-%m-%dT%H:%M:%SZ)"
jq -cn --arg created "$created_at" --arg expires "$expires_at" '{state:"on-hold",hold:{holder:"supervisor",kind:"recut-loop",created_at:$created,expires_at:$expires,stage_before:"ready-for-agent",durable_record:true,release_condition:"recut loop size ruling"}}' > "$AGENT_HOME/state/7968.json"
old_expiry_marker="$(hold_marker expired "issue=7968 expires=$expires_at")"
old_transition_marker="$(hold_marker expired "issue=7967 expires=$expires_at")"
gh() {
  case "$1:${2:-}" in
    issue:list)
      jq -cn '[7968,8076,7969,7967] | map({number:.,state:"OPEN",stateReason:null,closedAt:null,labels:[{name:"on-hold"}],title:"fixture",updatedAt:"2026-12-12T20:00:00Z"})' ;;
    issue:edit)
      [[ "${3:-}" != 7967 ]] ;;
    api:repos/test/repo/issues/7968|api:repos/test/repo/issues/7969|api:repos/test/repo/issues/8076|api:repos/test/repo/issues/7967)
      local n="${2##*/}"
      jq -cn --argjson n "$n" '{number:$n,state:"open",created_at:"2026-12-12T00:00:00Z",labels:[],assignees:[],body:""}' ;;
    api:repos/test/repo/issues/7968/comments*|api:repos/test/repo/issues/7969/comments*|api:repos/test/repo/issues/8076/comments*|api:repos/test/repo/issues/7967/comments*)
      if [[ "$2" == repos/test/repo/issues/7968/comments* ]]; then
        marker="$old_expiry_marker"
        stage=ready-for-agent
      elif [[ "$2" == repos/test/repo/issues/7967/comments* ]]; then
        marker="$old_transition_marker"
        stage=needs-advisor
      else
        printf '%s\n' '[]'
        return
      fi
      jq -cn --arg marker "$marker" --arg stage "$stage" --argjson n "$([[ "$2" == repos/test/repo/issues/7968/comments* ]] && printf 7968 || printf 7967)" \
        '[{id:1,body:("Hold expired. Resuming at stage " + $stage + ".\n" + $marker),created_at:"2026-12-12T00:00:00Z",html_url:("https://github.com/test/repo/issues/" + ($n|tostring) + "#issuecomment-1"),user:{login:"repo-owner"}}]' ;;
    *) return 1 ;;
  esac
}
guarded_issue_comment() { printf '%s\n' "$2" > "$(mktemp "$fixture/comment-$1.XXXXXX")"; }
gh_tick_attempt_timeout_sec() { printf '%s\n' 60; }
jq -cn --arg owned "7968 7969 8076" '{ticket:"00000000000000000001",owner:"land-agent",owned_issues:$owned,state:"queued"}' > "$ZF_LAND_QUEUE_DIR/requests/00000000000000000001.json"
jq -cn --arg created "$created_at" --arg expires "$expires_at" '{state:"on-hold",hold:{holder:"supervisor",kind:"external-deliverable",created_at:$created,expires_at:$expires,stage_before:"ready-for-agent",durable_record:true,release_condition:"deliverable received"}}' > "$AGENT_HOME/state/7969.json"
jq -cn --arg created "$created_at" --arg expires "$expires_at" '{state:"on-hold",hold:{holder:"supervisor",kind:"recut-loop",created_at:$created,expires_at:$expires,stage_before:"ready-for-agent",durable_record:true,release_condition:"recut loop: 3 recut rounds without delivered children (limit 3); supervisor rules the size"}}' > "$AGENT_HOME/state/8076.json"
jq -cn --arg created "$created_at" --arg expires "$expires_at" '{state:"on-hold",hold:{holder:"supervisor",kind:"recut-loop",created_at:$created,expires_at:$expires,stage_before:"needs-advisor",durable_record:true,release_condition:"recut loop size ruling"}}' > "$AGENT_HOME/state/7967.json"
status=0
hold_sweep > "$fixture/stdout.txt" 2> "$fixture/stderr.txt" || status=$?
[[ "$status" == 1 ]] || { printf 'FAIL: hold_sweep status=%s, expected 1\n' "$status" >&2; cat "$fixture/stdout.txt" "$fixture/stderr.txt" >&2; exit 1; }
[[ "$(grep -Fc 'scheduler requeue returned owned' "$fixture/stderr.txt")" == 3 ]] || { echo 'FAIL: all expired holds did not use the live land-queue owner result' >&2; cat "$fixture/stderr.txt" >&2; exit 1; }
grep -Fq 'could not release expired hold for #7967' "$fixture/stderr.txt" || { echo 'FAIL: the non-ready expiry release did not fail at its GitHub write boundary' >&2; cat "$fixture/stderr.txt" >&2; exit 1; }
jq -e '.state == "on-hold" and .hold.kind == "recut-loop" and .hold_sweep_refusal.reason == "scheduler-requeue-owned"' "$AGENT_HOME/state/7968.json" >/dev/null || { echo 'FAIL: refused expiry was not retained in issue state' >&2; cat "$AGENT_HOME/state/7968.json" >&2; exit 1; }
jq -e '.state == "on-hold" and .hold.kind == "external-deliverable" and .hold_sweep_refusal.reason == "scheduler-requeue-owned"' "$AGENT_HOME/state/7969.json" >/dev/null || { echo 'FAIL: refused special expiry was not retained in issue state' >&2; cat "$AGENT_HOME/state/7969.json" >&2; exit 1; }
jq -e '.state == "on-hold" and .hold.kind == "recut-loop" and .hold_sweep_refusal.reason == "scheduler-requeue-owned"' "$AGENT_HOME/state/8076.json" >/dev/null || { echo 'FAIL: refused issue 8076 expiry was not retained in issue state' >&2; cat "$AGENT_HOME/state/8076.json" >&2; exit 1; }
jq -e '.state == "on-hold" and .hold_sweep_refusal.reason == "release-failed"' "$AGENT_HOME/state/7967.json" >/dev/null || { echo 'FAIL: failed non-ready expiry transition was not retained in issue state' >&2; cat "$AGENT_HOME/state/7967.json" >&2; exit 1; }
grep -Fq 'scheduler requeue returned owned' "$fixture/stderr.txt" || { echo 'FAIL: owned requeue was not reported' >&2; cat "$fixture/stderr.txt" >&2; exit 1; }
grep -Fq 'Current issue state: on-hold. Result: owned; reason: scheduler-requeue-owned.' "$fixture"/comment-7968.* || { echo 'FAIL: a stale expiry marker was not corrected after the scheduler refused the requeue' >&2; exit 1; }
! grep -Fq 'Resuming at stage ready-for-agent' "$fixture"/comment-7968.* || { echo 'FAIL: the correction claimed the issue resumed' >&2; exit 1; }
grep -Fq 'Attempting to resume at stage ready-for-agent' "$fixture"/comment-8076.* || { echo 'FAIL: the expiry notice does not describe the attempted handoff' >&2; exit 1; }
grep -Fq 'Current issue state: on-hold. Result: owned; reason: scheduler-requeue-owned.' "$fixture"/comment-8076.* || { echo 'FAIL: refusal did not correct the expiry notice' >&2; exit 1; }
grep -Fq 'Current issue state: on-hold. Result: failed; reason: issue-transition-failed.' "$fixture"/comment-7967.* || { echo 'FAIL: failed non-ready expiry transition did not correct the stale notice' >&2; exit 1; }
export ZF_CONFIG_ROOT="$fixture/park-config"
mkdir -p "$ZF_CONFIG_ROOT"
printf '%s\n' '{"parked_issues":[7968]}' > "$ZF_CONFIG_ROOT/parked-issues.json"
cp "$AGENT_HOME/state/7968.json" "$fixture/parked-before.json"
hold_sweep > "$fixture/parked-stdout.txt" 2> "$fixture/parked-stderr.txt" || :
cmp -s "$fixture/parked-before.json" "$AGENT_HOME/state/7968.json" || { echo 'FAIL: expiry sweep changed configured parked issue' >&2; exit 1; }
printf '%s\n' 'ok - refused expired-hold releases record the result and correct stale resume notices'
