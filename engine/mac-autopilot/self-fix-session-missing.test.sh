#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$script_dir/test-scheduler-gates-fixture.sh"

fail() { printf 'self-fix-session-missing: %s\n' "$*" >&2; exit 1; }
sid=11111111-2222-3333-4444-555555555555
branch=agent/issue-2022
session_dir="$fixture/sessions/2026/01/01"
session_file="$session_dir/rollout-$sid.jsonl"
out="$sup/self-check.out"
TAG=20261129T000000Z
MAX=4 IMPLEMENT_CAP=2 REPAIR_DISPATCH_CAP=2 FOCUS_MODE=all
LOOP_TOTAL_ROUNDS=4 LOOP_BREAKER_ROUNDS=4 ADVISOR_ROUNDS=4 STARTED_WIP_LIMIT=100
LUNA_PROC_MEMINFO="$fixture/no-meminfo"
CODEX_HOME="$fixture/codex-home"
export CODEX_HOME
mkdir -p "$CODEX_HOME"
mkdir -p "$session_dir"
printf 'incident report check failed: missing ## root-cause\n' > "$out"
printf '## how\nfixture report\n' > "$sup/impl-2022.md"
git -C "$fixture/repo" branch "$branch"
fixture_head="$(git -C "$fixture/repo" rev-parse HEAD)"
report_hash="$(sha256sum "$sup/impl-2022.md" | cut -d ' ' -f1)"
tick_pr_head() { printf '%s\n' "$fixture_head"; }
tick_pr_base() { printf 'main\n'; }
ensure_clone() { printf '%s' "$fixture/repo"; }
checkout_pr_head() { return 0; }
eval "$self_check_before_review_implementation"

dispatch_order() { printf 'WIP_COUNT=0\n%s\n' "$(jqf -c '.units[]' "$UNITS")"; }
dispatch_live_prime() { :; }
tick_prs_changed() { :; }
dispatch_capacity_free() { return 0; }
tick_prs_prime() { :; }
pr_branch_writer_gate() { return 0; }
ready_changes_requested_sweep() { :; }
dispatch_why_load() { :; }
advisor_harvest() { :; }
footprint_waiters_revalidate() { :; }
paused_midrun() { return 1; }
unit_blocked_run_dep() { return 1; }
token_spend_gate() { return 0; }
ticket_budget_reason() { :; }
room_for() { return 0; }
pick() { PICK_MODEL=gpt-6-luna; PICK_EFFORT=max; PICK_PROVIDER=codex; PICK_HARD=false; PICK_REASON=configured; PICK_ROUTE_PROVIDER=codex; }
matt_method_rule() { :; }
footprint_convoy_alert() { :; }
dispatch_if_room() {
  dispatch_calls=$((dispatch_calls + 1))
  build_codex_command "$3" "$6" "$7" "$1" "$8" "${12}" "${10}" "${15}" || return 1
  dispatch_mode="$CODEX_MODE"
  dispatch_session="$CODEX_SESSION_ID"
}
seed() {
  jq -n --arg sid "$sid" --arg branch "$branch" --arg dir "$fixture/repo" --arg out "$out" \
    --arg head "$fixture_head" --arg report_hash "$report_hash" \
    '{units:[{id:"issue-2022",issue:2022,pr:2022,stage:"review-pending",lane:"pr",branch:$branch,
      self_fix_pending:true,self_fix_active:false,self_check_status:"red",self_check_output:$out,
      self_check_workdir:$dir,self_check_return_stage:"review-pending",self_check_fixes:0,implementation_report:"impl-2022.md",
      self_check_sha:$head,self_check_lane:"pr",self_check_base:"main",self_check_report_hash:$report_hash,
      implement_model:"gpt-6-luna",implement_effort:"max",implement_provider:"codex",
      session_ids:{repair:$sid},sessions:{repair:{id:$sid,provider:"codex",model:"gpt-6-luna"}},history:[]}]}' > "$UNITS"
  dispatch_calls=0 dispatch_mode='' dispatch_session=''
}

seed
dispatch_pending
jq -e --arg sid "$sid" '.units[0] | .stage=="repair-pending" and .self_fix_pending==false and .self_fix_active==false
  and .self_check_status=="red" and (.repair_hint | contains("self-check failed"))
  and ([.history[] | select(.stage=="self-fix-session-missing" and (.result | contains($sid)))] | length)==1' "$UNITS" >/dev/null \
  || fail "missing session did not reach repair with one history event: $(jq -c '.units[0]' "$UNITS")"
[[ "$dispatch_calls" == 0 ]] || fail 'missing session started a self-fix'

seed
jq 'del(.units[0].sessions)' "$UNITS" > "$fixture/legacy-units.json"
mv "$fixture/legacy-units.json" "$UNITS"
dispatch_pending
jq -e --arg sid "$sid" '.units[0] | .stage=="repair-pending" and .self_fix_pending==false and .self_fix_active==false
  and .self_check_status=="red" and (.repair_hint | contains("self-check failed"))
  and ([.history[] | select(.stage=="self-fix-session-missing" and (.result | contains($sid)))] | length)==1' "$UNITS" >/dev/null \
  || fail "legacy missing session did not reach repair with one history event: $(jq -c '.units[0]' "$UNITS")"
[[ "$dispatch_calls" == 0 ]] || fail 'legacy missing session started a self-fix'

printf '%s\n' \
  '{"type":"event_msg","payload":{"type":"thread_settings_applied","thread_settings":{"service_tier":"priority"}}}' \
  '{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"cached_input_tokens":0,"output_tokens":100}}}}' \
  > "$session_file"
printf 'service_tier = "priority"\n' > "$CODEX_HOME/config.toml"
seed
dispatch_pending
[[ "$dispatch_calls" == 1 && "$dispatch_mode" == resume && "$dispatch_session" == "$sid" ]] \
  || fail "same-tier priority session did not resume: calls=$dispatch_calls mode=$dispatch_mode session=$dispatch_session"
jq -e '.units[0] | .self_fix_pending==false and .self_fix_active==true and .self_check_fixes==1
  and ([.history[] | select(.stage=="self-fix-dispatched")] | length)==1' "$UNITS" >/dev/null \
  || fail 'resumed self-fix did not clear its pending flag'

printf 'service_tier = "default"\n' > "$CODEX_HOME/config.toml"
seed
dispatch_pending
jq -e --arg sid "$sid" '.units[0] | .stage=="repair-pending" and .self_fix_pending==false and .self_fix_active==false
  and .self_check_status=="red" and (.repair_hint | contains("self-check failed"))
  and ([.history[] | select(.stage=="self-fix-session-missing" and (.result | contains("report-self-fix-stored-service-tier=priority")))] | length)==1' "$UNITS" >/dev/null \
  || fail "slower new thread did not route a stored priority session to repair: $(jq -c '.units[0]' "$UNITS")"
[[ "$dispatch_calls" == 0 ]] || fail 'slower new thread started a self-fix'
printf 'PASS missing session routes to repair; matching priority resumes; slower fresh tier routes to repair\n'
