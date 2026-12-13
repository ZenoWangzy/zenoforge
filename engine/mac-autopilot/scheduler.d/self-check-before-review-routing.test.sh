#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/../.." && pwd -P)"
fixture="$test_env_root/self-check-before-review-routing"
mkdir -p "$fixture/repo" "$fixture/supervisor/autopi/alerts" "$fixture/supervisor"
export MAC_AUTOPILOT_ROOT="$fixture/repo"
export MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor"
export MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
export REQUIRED_PR_CHECKS_FILE="$engine_dir/mac-autopilot/required-pr-checks.json"
jq '.max_workers=8 | .implement_cap=8' \
  "$engine_dir/mac-autopilot/config.template.json" > "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '%s\n' '{"units":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

A="$MAC_AUTOPILOT_RUNTIME_DIR"
UNITS="$A/units.json"
WORKERS="$A/workers.json"
LOG="$A/scheduler.log"
SUP="$MAC_AUTOPILOT_SUPERVISOR_DIR"
ROOT="$MAC_AUTOPILOT_ROOT"
REPO=fixture-org/fixture-repo
STAMP=20261213T000000Z
TAG=20261213T000000Z
SCHED_LOCK_HELD=true
DRY_RUN=0
FOCUS_MODE=all
SELF_FIX_CALLS=0
SELF_CHECK_RUNS="$fixture/self-check-runs"
: > "$SELF_CHECK_RUNS"

fail() { printf 'self-check-before-review-routing.test.sh: %s\n' "$*" >&2; exit 1; }
field() { jqf -r --arg id "$1" ".units[] | select(.id==\$id) | $2" "$UNITS"; }
dispatch_live_prime() { :; }
dispatch_capacity_free() { return 0; }
priority_admission_has_room() { return 0; }
dispatch_candidate_runnable() { return 0; }
footprint_waiters_revalidate() { return 0; }
migrate_direct_main_units_to_pr() { return 0; }
token_spend_gate() { return 0; }
ticket_budget_reason() { return 0; }
self_fix_dispatch() { SELF_FIX_CALLS=$((SELF_FIX_CALLS + 1)); }
tick_pr_base() { printf 'main'; }
self_check_report_fingerprint() { printf '%s' "$(jqf -r '.self_check_report_hash // empty' <<<"$1")"; }
self_check_main_fresh() { return 1; }
pid_start() { printf 'fixture-start'; }
decision_log_gate_reason() { return 0; }
how_why_gate_reason() { return 0; }
incident_report_gate_reason() { return 0; }
acceptance_criteria_coverage_check() { return 0; }
self_check_run() { printf 'run\n' >> "$SELF_CHECK_RUNS"; return 0; }

infra_output="$fixture/self-check-infra.log"
printf '%s\n' 'self-check timed out while preparing the runner' > "$infra_output"
printf '%s\n' red > "$infra_output.result"
jqf -cn --arg output "$infra_output" \
  '{units:[{id:"issue-7905",issue:7905,pr:9121,branch:"agent/issue-7905",lane:"pr",stage:"review-pending",
    self_check_pid:999999,self_check_start:"dead",self_check_sha:"2222222222222222222222222222222222222222",
    self_check_return_stage:"review-pending",self_check_output:$output,self_check_workdir:"fixture",self_check_fixes:0,history:[]}]}' > "$UNITS"
self_check_harvest
[[ "$(field issue-7905 '.stage')" == review-pending ]] || fail 'infra self-check result left the review stage'
[[ "$(field issue-7905 '.self_check_status // empty')" == '' ]] || fail 'infra self-check result was retained as a verdict'
grep -Fq 'self-check infra red unit=issue-7905: retry scheduled before review' "$LOG" || fail 'infra self-check result was not logged for retry'
retry_unit="$(jqf -c '.units[0]' "$UNITS")"
rc=0
self_check_before_review issue-7905 2222222222222222222222222222222222222222 "$ROOT" "$retry_unit" || rc=$?
[[ "$rc" != 0 ]] || fail 'infra self-check retry did not wait for its new check'
[[ "$(field issue-7905 '.self_check_pid // empty')" =~ ^[0-9]+$ ]] || fail 'infra self-check retry did not start a new check'
wait "$(field issue-7905 '.self_check_pid')" || :
self_check_harvest
[[ "$(field issue-7905 '.self_check_status')" == pass ]] || fail 'infra self-check retry did not harvest a passing result'
[[ "$(wc -l < "$SELF_CHECK_RUNS" | tr -d ' ')" == 1 ]] || fail 'infra self-check retry did not run exactly once'

empty_output="$fixture/self-check-empty.log"
: > "$empty_output"
jqf -cn --arg output "$empty_output" \
  '{units:[{id:"issue-7906",issue:7906,pr:9122,branch:"agent/issue-7906",lane:"pr",stage:"review-pending",
    self_check_pid:999998,self_check_start:"dead",self_check_sha:"3333333333333333333333333333333333333333",
    self_check_return_stage:"review-pending",self_check_output:$output,self_check_workdir:"fixture",history:[]}]}' > "$UNITS"
printf '%s\n' red > "$empty_output.result"
self_check_harvest
[[ "$(field issue-7906 '.stage')" == review-pending ]] || fail 'empty infrastructure output left the review stage'
[[ "$(field issue-7906 '.self_check_status // empty')" == '' ]] || fail 'empty infrastructure output was retained as a verdict'
grep -Fq 'self-check infra red unit=issue-7906: retry scheduled before review' "$LOG" || fail 'empty infrastructure output did not schedule a retry'

code_output="$fixture/self-check-code-red.log"
printf '%s\n' 'acceptance-criteria coverage check failed: criterion has no production call site' > "$code_output"
jqf -cn --arg output "$code_output" \
  '{units:[{id:"issue-7904",issue:7904,pr:9120,branch:"agent/issue-7904",lane:"pr",stage:"review-pending",title:"fixture",
    implement_model:"gpt-6-luna",self_check_status:"red",self_check_sha:"24675b41b2dcb9a4c63726f65bc2fb5be85ef2e1",
    self_check_lane:"pr",self_check_base:"main",self_check_report_hash:"61d52fceb69324c61952262f5a2eb128a033fa103aadccfc1c60c48964aafda9",
    self_check_return_stage:"review-pending",self_check_output:$output,self_check_workdir:"fixture",
    self_check_fixes:0,self_fix_pending:true,self_fix_active:false,
    session_ids:{repair:"11111111-2222-3333-4444-555555555555"},
    history:[{stage:"self-check-red",at:"2026-12-13T04:37:12Z",reason:"acceptance-criteria coverage check failed"}]}]}' > "$UNITS"
: > "$LOG"
dispatch_pending true
[[ "$(field issue-7904 '.stage')" == repair-pending ]] || fail "code-red before-review row stayed at $(field issue-7904 '.stage')"
[[ "$(field issue-7904 '.self_fix_pending // false')" == false ]] || fail 'code-red before-review row remained queued for self-fix'
[[ "$SELF_FIX_CALLS" == 0 ]] || fail 'code-red before-review row was sent to self-fix'
if grep -Fq 'reason=self-check-before-review-failed' "$LOG"; then fail 'code-red before-review row emitted a hold'; fi

: > "$LOG"
jqf -cn --arg output "$code_output" \
  '{units:[{id:"issue-7907",issue:7907,pr:9124,branch:"agent/issue-7907",lane:"pr",stage:"rereview-pending",
    self_check_status:"red",self_check_sha:"4444444444444444444444444444444444444444",
    self_check_lane:"pr",self_check_base:"main",self_check_report_hash:"61d52fceb69324c61952262f5a2eb128a033fa103aadccfc1c60c48964aafda9",
    self_check_return_stage:"rereview-pending",self_check_output:$output,self_check_workdir:"fixture",
    self_check_fixes:0,self_fix_pending:true,self_fix_active:false,
    session_ids:{repair:"11111111-2222-3333-4444-555555555555"},
    history:[{stage:"self-check-red",at:"2026-12-13T04:37:12Z",reason:"acceptance-criteria coverage check failed"}]}]}' > "$UNITS"
dispatch_pending true
[[ "$(field issue-7907 '.stage')" == repair-pending ]] || fail 'code-red before-rereview row did not route to repair'
[[ "$(field issue-7907 '.self_fix_pending // false')" == false ]] || fail 'code-red before-rereview row remained queued for self-fix'
[[ "$SELF_FIX_CALLS" == 0 ]] || fail 'code-red before-rereview row was sent to self-fix'

if [[ -n "${ZF_SELF_CHECK_RUNTIME_COPY:-}" ]]; then
  expected="$(jq '[.units[] | select(.stage=="review-pending" and .self_check_status=="red" and .self_check_return_stage=="review-pending")]|length' "$ZF_SELF_CHECK_RUNTIME_COPY/units.json")"
  jq --arg output "$code_output" \
    '{units:[.units[] | select(.stage=="review-pending" and .self_check_status=="red" and .self_check_return_stage=="review-pending") | .self_check_output=$output]}' \
    "$ZF_SELF_CHECK_RUNTIME_COPY/units.json" > "$UNITS"
  : > "$LOG"
  dispatch_pending true
  routed="$(jq '[.units[] | select(.stage=="repair-pending")]|length' "$UNITS")"
  [[ "$expected" == 13 && "$routed" == "$expected" ]] || fail "runtime copy dispatched $routed of $expected held red units to repair"
  if grep -Fq 'reason=self-check-before-review-failed' "$LOG"; then fail 'runtime copy emitted a before-review hold'; fi
fi

printf '%s\n' 'self-check-before-review-routing.test.sh: pass'
