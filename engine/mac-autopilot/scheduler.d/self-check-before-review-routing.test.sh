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
export GH_REPO=fixture-org/fixture-repo
export ZF_AGENT_GIT_USER_EMAIL=fixture-bot@users.noreply.github.com
export CODEX_SESSIONS_DIR="$fixture/sessions"
export HAND_PRIORITY_STATE="$engine_dir/state/hand-priority.json"
export REQUIRED_PR_CHECKS_FILE="$engine_dir/mac-autopilot/required-pr-checks.json"
jq '.max_workers=8 | .implement_cap=8' \
  "$engine_dir/mac-autopilot/config.template.json" > "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '%s\n' '{"units":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
git -C "$MAC_AUTOPILOT_ROOT" init -q -b main
git -C "$MAC_AUTOPILOT_ROOT" config user.name fixture-bot
git -C "$MAC_AUTOPILOT_ROOT" config user.email "$ZF_AGENT_GIT_USER_EMAIL"
printf '%s\n' base > "$MAC_AUTOPILOT_ROOT/source.txt"
git -C "$MAC_AUTOPILOT_ROOT" add source.txt
git -C "$MAC_AUTOPILOT_ROOT" commit -qm base
git -C "$MAC_AUTOPILOT_ROOT" switch -qc agent/issue-7904
printf '%s\n' change > "$MAC_AUTOPILOT_ROOT/source.txt"
git -C "$MAC_AUTOPILOT_ROOT" commit -qam change
FIXTURE_SHA="$(git -C "$MAC_AUTOPILOT_ROOT" rev-parse HEAD)"
git -C "$MAC_AUTOPILOT_ROOT" switch -q main
printf '%s\n' independent > "$MAC_AUTOPILOT_ROOT/main-only.txt"
git -C "$MAC_AUTOPILOT_ROOT" add main-only.txt
git -C "$MAC_AUTOPILOT_ROOT" commit -qm main-update
git -C "$MAC_AUTOPILOT_ROOT" update-ref refs/remotes/origin/main "$(git -C "$MAC_AUTOPILOT_ROOT" rev-parse HEAD)"
git -C "$MAC_AUTOPILOT_ROOT" switch -q agent/issue-7904
mkdir -p "$CODEX_SESSIONS_DIR/2026/01/01"
: > "$CODEX_SESSIONS_DIR/2026/01/01/rollout-11111111-2222-3333-4444-555555555555.jsonl"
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
DISPATCH_FIXTURE_HEAD="$FIXTURE_SHA"
SCHED_LOCK_HELD=true
DRY_RUN=0
FOCUS_MODE=all
SELF_FIX_CALLS=0
SELF_CHECK_RUNS="$fixture/self-check-runs"
: > "$SELF_CHECK_RUNS"
DISPATCH_CAPTURE="$fixture/worker-dispatch"
good_report="$SUP/impl-issue-7905.md"
printf '%s\n' '## decision-log' 'Tried the change and verified the test.' 'Next lever: none' '' '## how' 'The scheduler checks reports before review.' '' '## why' 'Commit 97ed8be added the report gate for issue #880.' > "$good_report"

fail() { printf 'self-check-before-review-routing.test.sh: %s\n' "$*" >&2; exit 1; }
field() { jqf -r --arg id "$1" ".units[] | select(.id==\$id) | $2" "$UNITS"; }
priority_admission_has_room() { return 0; }
gh() {
  case "${1:-} ${2:-}" in
    'api --paginate') printf '%s\n' '[{"author":{"login":"fixture-bot"},"commit":{"author":{"email":"fixture-bot@users.noreply.github.com"}}}]' ;;
    'api repos/{owner}/{repo}/pulls/'*) jqf -cn --arg sha "$DISPATCH_FIXTURE_HEAD" '{user:{login:"fixture-bot"},base:{repo:{owner:{login:"fixture-org"}}},head:{sha:$sha}}' ;;
    'issue view '*) printf '%s\n' '{"state":"OPEN","body":"","labels":[]}' ;;
    'pr view '*) [[ "$*" == *'--json files'* ]] || printf '%s\n' 'main' ;;
    *) printf '%s\n' '[]' ;;
  esac
}
dispatch() {
  [[ "$1" == repair ]] || fail "report self-fix started a $1 worker"
  SELF_FIX_CALLS=$((SELF_FIX_CALLS + 1))
  printf '%s\n' "$1" "$4" > "$DISPATCH_CAPTURE.meta"
  printf '%s' "${12-}" > "$DISPATCH_CAPTURE.provider"
  printf '%s' "$2" > "$DISPATCH_CAPTURE.model"
  printf '%s' "$3" > "$DISPATCH_CAPTURE.effort"
  printf '%s' "$7" > "$DISPATCH_CAPTURE.prompt"
  printf '%s' "${15-}" > "$DISPATCH_CAPTURE.context"
}
set_pr_census() {
  TICK_PRS="$(jqf -c --arg sha "$FIXTURE_SHA" \
    '[.units[] | select(.pr != null) | {number:.pr,headRefOid:$sha,headRefName:"agent/issue-7904",baseRefName:"main",title:"fixture",labels:[],isDraft:false,author:{login:"fixture-bot"}}] | unique_by(.number)' \
    "$UNITS")"
}
self_check_run() { printf 'run\n' >> "$SELF_CHECK_RUNS"; return 0; }
ensure_clone() { printf '%s' "$ROOT"; }
checkout_pr_head() { [[ "$3" == "$FIXTURE_SHA" ]]; }

infra_output="$fixture/self-check-infra.log"
printf '%s\n' 'self-check timed out while preparing the runner' > "$infra_output"
printf '%s\n' red > "$infra_output.result"
jqf -cn --arg output "$infra_output" --arg workdir "$ROOT" --arg sha "$FIXTURE_SHA" \
  '{units:[{id:"issue-7905",issue:7905,pr:9121,branch:"agent/issue-7905",lane:"pr",stage:"review-pending",
    self_check_pid:999999,self_check_start:"dead",self_check_sha:$sha,
    self_check_return_stage:"review-pending",self_check_output:$output,self_check_workdir:$workdir,
    implementation_report:"impl-issue-7905.md",self_check_fixes:0,history:[]}]}' \
  > "$UNITS"
self_check_harvest
[[ "$(field issue-7905 '.stage')" == review-pending ]] || fail 'infra self-check result left the review stage'
[[ "$(field issue-7905 '.self_check_status // empty')" == '' ]] || fail 'infra self-check result was retained as a verdict'
grep -Fq 'self-check infra red unit=issue-7905: retry scheduled before review' "$LOG" || fail 'infra self-check result was not logged for retry'
[[ "$(field issue-7905 '.self_check_infra_retries')" == 1 ]] || fail 'an infra retry was not counted'
set_pr_census
retry_unit="$(jqf -c '.units[0]' "$UNITS")"
rc=0
self_check_before_review issue-7905 "$FIXTURE_SHA" "$ROOT" "$retry_unit" || rc=$?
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

netcode_output="$fixture/self-check-netcode.log"
printf '%s\n' 'not ok 3 - parser keeps the header' '# fixture log: failed to connect to the mock server' > "$netcode_output"
printf '%s\n' red > "$netcode_output.result"
jqf -cn --arg output "$netcode_output" \
  '{units:[{id:"issue-7907",issue:7907,pr:9124,branch:"agent/issue-7907",lane:"pr",stage:"review-pending",
    self_check_pid:999997,self_check_start:"dead",self_check_sha:"4444444444444444444444444444444444444444",
    self_check_return_stage:"review-pending",self_check_output:$output,self_check_workdir:"fixture",history:[]}]}' > "$UNITS"
: > "$LOG"
self_check_harvest
[[ "$(field issue-7907 '.stage')" == repair-pending ]] || fail "a test failure that mentions the network stayed at $(field issue-7907 '.stage')"
if grep -Fq 'self-check infra red unit=issue-7907' "$LOG"; then fail 'a test failure that mentions the network was retried as infra'; fi

cap_output="$fixture/self-check-infra-cap.log"
printf '%s\n' 'self-check timed out while preparing the runner' > "$cap_output"
printf '%s\n' red > "$cap_output.result"
jqf -cn --arg output "$cap_output" \
  '{units:[{id:"issue-7908",issue:7908,pr:9125,branch:"agent/issue-7908",lane:"pr",stage:"review-pending",
    self_check_pid:999996,self_check_start:"dead",self_check_sha:"5555555555555555555555555555555555555555",
    self_check_return_stage:"review-pending",self_check_output:$output,self_check_workdir:"fixture",
    self_check_infra_retries:2,history:[]}]}' > "$UNITS"
: > "$LOG"
self_check_harvest
[[ "$(field issue-7908 '.stage')" == repair-pending ]] || fail "a third infra red on one head stayed at $(field issue-7908 '.stage')"
[[ "$(field issue-7908 '.self_check_infra_retries')" == 0 ]] || fail 'routing to repair did not reset the infra retry count'
grep -Fq 'self-check infra red unit=issue-7908: retry limit reached (retries=2); routed to repair' "$LOG" || fail 'the infra retry limit was not logged'

code_output="$fixture/self-check-code-red.log"
printf '%s\n' 'self-check: Judge red ticket=#7904 command=test -s implementation-output.md rc=1' > "$code_output"
jqf -cn --arg output "$code_output" --arg sha "$FIXTURE_SHA" \
  '{units:[{id:"issue-7904",issue:7904,pr:9120,branch:"agent/issue-7904",lane:"pr",stage:"review-pending",title:"fixture",
    implement_model:"gpt-6-luna",self_check_status:"red",self_check_sha:$sha,
    self_check_lane:"pr",self_check_base:"main",self_check_report_hash:"missing",
    self_check_return_stage:"review-pending",self_check_output:$output,self_check_workdir:"fixture",
    self_check_fixes:0,self_fix_pending:true,self_fix_active:false,
    session_ids:{repair:"11111111-2222-3333-4444-555555555555"},
    history:[{stage:"self-check-red",at:"2026-12-13T04:37:12Z",reason:"self-check: Judge red ticket=#7904 command=test -s implementation-output.md rc=1"}]}]}' > "$UNITS"
: > "$LOG"
set_pr_census
dispatch_pending true
[[ "$(field issue-7904 '.stage')" == repair-pending ]] || fail "code-red before-review row stayed at $(field issue-7904 '.stage') unit=$(jqf -c '.units[0] | {stage,self_check_sha,self_check_lane,self_check_base,self_check_report_hash,self_check_status,self_check_pid}' "$UNITS") log=$(tail -n 8 "$LOG")"
[[ "$(field issue-7904 '.self_fix_pending // false')" == false ]] || fail 'code-red before-review row remained queued for self-fix'
[[ "$SELF_FIX_CALLS" == 0 ]] || fail 'code-red before-review row was sent to self-fix'
if grep -Fq 'reason=self-check-before-review-failed' "$LOG"; then fail 'code-red before-review row emitted a hold'; fi

report_unit=''
if [[ -n "${SELF_CHECK_RUNTIME_COPY:-}" ]]; then
  report_unit="$(jq -c '.units[] | select(.id=="issue-7904")' "$SELF_CHECK_RUNTIME_COPY/units.json")"
  [[ -n "$report_unit" ]] || fail 'runtime copy has no issue-7904 report-red fixture'
else
  report_unit='{"id":"issue-7904","issue":7904,"pr":9120,"branch":"agent/issue-7904","lane":"pr","stage":"review-pending","implement_model":"gpt-6-luna","implement_effort":"high","implement_provider":"codex","self_check_status":"red","self_check_return_stage":"review-pending","self_check_workdir":"fixture","implementation_report":"impl-issue-7904-report.md","session_ids":{"repair":"11111111-2222-3333-4444-555555555555"},"sessions":{"repair":{"id":"11111111-2222-3333-4444-555555555555","provider":"codex","model":"gpt-6-luna"}},"history":[{"stage":"hard-escalation","result":"two failed repair rounds; next implementation uses the production identity"},{"stage":"self-check-red","reason":"acceptance-criteria coverage check failed"}]}'
fi
report_name="$(jqf -r '.implementation_report // .report // empty' <<<"$report_unit")"
[[ -n "$report_name" && "$report_name" != /* && "$report_name" != *..* ]] || fail 'report-red fixture has an unsafe or missing report path'
cp "$good_report" "$SUP/$report_name"
report_hash="$(self_check_report_fingerprint "$report_unit")"
for report_failure in \
  'acceptance-criteria coverage check failed: missing report row for criterion' \
  'incident report check failed: missing ## root-cause' \
  'decision-log check failed: missing ## decision-log' \
  'how/why check failed: missing ## how'; do
  report_output="$fixture/self-check-report-red.log"
  printf '%s\n' "$report_failure" > "$report_output"
  report_session="$(jqf -r '.session_ids.repair // empty' <<<"$report_unit")"
  report_test_unit="$report_unit"
  if [[ "$report_failure" == how/why* ]]; then
    report_test_unit="$(jqf '.implement_model="recorded-session-model" | .implement_effort="recorded-session-effort" | .implement_provider="claude"' <<<"$report_unit")"
  fi
  [[ -n "$report_session" ]] && : > "$CODEX_SESSIONS_DIR/2026/01/01/rollout-$report_session.jsonl"
  jqf -cn --argjson unit "$report_test_unit" --arg output "$report_output" --arg workdir "$ROOT" --arg sha "$FIXTURE_SHA" --arg report_hash "$report_hash" --arg report_failure "$report_failure" \
    '{units:[($unit | .stage="review-pending" | .self_check_status="red" | .self_check_return_stage="review-pending"
      | .branch="agent/issue-7904" | .self_check_sha=$sha | .self_check_lane="pr" | .self_check_base="main"
      | .self_check_report_hash=$report_hash | .self_check_output=$output | .self_check_workdir=$workdir | .self_fix_pending=false
      | if ($report_failure|startswith("acceptance-criteria coverage")) then del(.self_check_fixes,.self_fix_active,.sessions.repair)
        else .self_check_fixes=0 | .self_fix_active=false end)]}' > "$UNITS"
  : > "$LOG"
  SELF_FIX_CALLS=0
  set_pr_census
  dispatch_pending true
  [[ "$SELF_FIX_CALLS" == 1 ]] || fail "report-red before-review row did not dispatch one self-fix: $report_failure"
  [[ "$(field issue-7904 '.stage')" == review-pending && "$(field issue-7904 '.self_fix_active')" == true \
    && "$(field issue-7904 '.self_fix_pending')" == false && "$(field issue-7904 '.self_check_fixes')" == 1 ]] \
    || fail "report-red before-review row did not keep its bounded self-fix in review-pending: $report_failure unit=$(jqf -c '.units[0] | {id,stage,self_fix_pending,self_fix_active,self_check_fixes}' "$UNITS") log=$(tail -n 12 "$LOG")"
  if [[ "$report_failure" == acceptance-criteria* ]]; then
    grep -Fq 'self-check report red unit=issue-7904: initialized self-fix state' "$LOG" \
      && grep -Fq 'self-check report red unit=issue-7904: initialized self-check fix counter' "$LOG" \
      || fail 'missing legacy report self-fix fields were not initialized'
    jqf -e --arg session "$report_session" '.units[0].sessions.repair.id == $session
      and .units[0].sessions.repair.provider == "codex" and .units[0].sessions.repair.model == "gpt-6-luna"' "$UNITS" >/dev/null \
      || fail 'legacy repair session was not normalized for report-only resume'
  elif grep -Fq 'self-check report red unit=issue-7904: initialized self-fix state' "$LOG"; then
    fail "explicit false self-fix state was treated as missing: $report_failure"
  fi
  prompt_fragment=''
  case "$report_failure" in
    'acceptance-criteria coverage'*) prompt_fragment='Acceptance-criteria coverage failed' ;;
    'incident report'*) prompt_fragment='失败项是事故报告结构检查' ;;
    'decision-log'*) prompt_fragment='失败项是决策日志结构检查' ;;
    'how/why'*) prompt_fragment='失败项是 how/why 结构检查' ;;
  esac
  grep -Fq "$prompt_fragment" "$DISPATCH_CAPTURE.prompt" || fail "report-red before-review row missed its targeted prompt: $report_failure"
  grep -Fq '请在最终回答中输出完整替换报告，调度器会保存到' "$DISPATCH_CAPTURE.prompt" \
    && grep -Fq '不要修改源码、测试、配置或 Git 状态' "$DISPATCH_CAPTURE.prompt" \
    || fail "report-red before-review row did not keep its self-fix read-only: $report_failure"
  if [[ "$report_failure" == how/why* ]]; then
    [[ "$(cat "$DISPATCH_CAPTURE.provider")" == codex && "$(cat "$DISPATCH_CAPTURE.model")" == gpt-6-luna \
      && "$(cat "$DISPATCH_CAPTURE.effort")" == recorded-session-effort ]] \
      || fail 'report-only self-fix did not keep the original session provider, model, and effort'
  fi
  jqf -e --arg session "$report_session" '.incident_report_resume == true and .self_check_report_fix == true
    and .incident_report_resume_pending_stage == "review-pending" and .incident_report_resume_session_id == $session' \
    "$DISPATCH_CAPTURE.context" >/dev/null || fail "report-red before-review row did not resume its original session read-only: $report_failure"
  if grep -Fq 'reason=self-check-before-review-failed' "$LOG"; then fail "report-red before-review row emitted a hold: $report_failure"; fi
done

report_session="$(jqf -r '.session_ids.repair // empty' <<<"$report_unit")"
mkdir -p "$CODEX_SESSIONS_DIR/2026/01/01"
printf '%s\n' '{"type":"event_msg","payload":{"type":"thread_settings_applied","thread_settings":{"service_tier":"priority"}}}' \
  > "$CODEX_SESSIONS_DIR/2026/01/01/rollout-$report_session.jsonl"
jqf -cn --argjson unit "$report_unit" --arg output "$report_output" --arg workdir "$ROOT" --arg sha "$FIXTURE_SHA" --arg report_hash "$report_hash" \
  '{units:[($unit | .stage="review-pending" | .self_check_status="red" | .self_check_return_stage="review-pending"
    | .branch="agent/issue-7904" | .self_check_sha=$sha | .self_check_lane="pr" | .self_check_base="main"
    | .self_check_report_hash=$report_hash | .self_check_output=$output | .self_check_workdir=$workdir | .self_check_fixes=0 | .self_fix_pending=false | .self_fix_active=false)]}' \
  > "$UNITS"
: > "$LOG"
SELF_FIX_CALLS=0
set_pr_census
dispatch_pending true
[[ "$(field issue-7904 '.stage')" == repair-pending && "$SELF_FIX_CALLS" == 0 ]] \
  || fail 'report-only self-fix did not route an unresumable priority-tier session to repair'
if grep -Fq 'reason=self-check-before-review-failed' "$LOG"; then fail 'priority-tier fallback emitted a before-review hold'; fi

for invalid_field in active fixes; do
  if [[ "$invalid_field" == active ]]; then
    jqf -cn --arg output "$report_output" \
      '{units:[{id:"issue-7908",stage:"review-pending",self_check_status:"red",self_fix_active:"false",self_check_fixes:0,self_check_output:$output}]}' > "$UNITS"
  else
    jqf -cn --arg output "$report_output" \
      '{units:[{id:"issue-7908",stage:"review-pending",self_check_status:"red",self_fix_active:false,self_check_fixes:"1",self_check_output:$output}]}' > "$UNITS"
  fi
  rc=0
  self_check_before_review_recover_red issue-7908 "$report_output" || rc=$?
  [[ "$rc" == 3 && "$(field issue-7908 '.stage')" == repair-pending ]] \
    || fail "malformed $invalid_field state did not route to repair"
done

: > "$LOG"
SELF_FIX_CALLS=0
jqf -cn --arg output "$code_output" --arg sha "$FIXTURE_SHA" \
  '{units:[{id:"issue-7907",issue:7907,pr:9124,branch:"agent/issue-7907",lane:"pr",stage:"rereview-pending",
    self_check_status:"red",self_check_sha:$sha,
    self_check_lane:"pr",self_check_base:"main",self_check_report_hash:"missing",
    self_check_return_stage:"rereview-pending",self_check_output:$output,self_check_workdir:"fixture",
    self_check_fixes:0,self_fix_pending:true,self_fix_active:false,
    session_ids:{repair:"11111111-2222-3333-4444-555555555555"},
    history:[{stage:"self-check-red",at:"2026-12-13T04:37:12Z",reason:"self-check: Judge red ticket=#7904 command=test -s implementation-output.md rc=1"}]}]}' > "$UNITS"
set_pr_census
dispatch_pending true
[[ "$(field issue-7907 '.stage')" == repair-pending ]] || fail 'code-red before-rereview row did not route to repair'
[[ "$(field issue-7907 '.self_fix_pending // false')" == false ]] || fail 'code-red before-rereview row remained queued for self-fix'
[[ "$SELF_FIX_CALLS" == 0 ]] || fail 'code-red before-rereview row was sent to self-fix'

if [[ -n "${SELF_CHECK_RUNTIME_COPY:-}" ]]; then
  expected="$(jq '[.units[] | select(.stage=="review-pending" and .self_check_status=="red" and .self_check_return_stage=="review-pending")]|length' "$SELF_CHECK_RUNTIME_COPY/units.json")"
  runtime_report_output="$fixture/self-check-runtime-coverage-red.log"
  printf '%s\n' 'acceptance-criteria coverage check failed: missing report row for criterion' > "$runtime_report_output"
  while IFS= read -r runtime_report; do
    [[ -n "$runtime_report" ]] || continue
    [[ "$runtime_report" != /* && "$runtime_report" != *..* ]] || fail "runtime copy has an unsafe report path: $runtime_report"
    cp "$good_report" "$SUP/$runtime_report"
  done < <(jq -r '.units[] | select(.stage=="review-pending" and .self_check_status=="red" and .self_check_return_stage=="review-pending") | .implementation_report // .report // empty' "$SELF_CHECK_RUNTIME_COPY/units.json")
  while IFS= read -r runtime_session; do
    [[ -n "$runtime_session" ]] || continue
    : > "$CODEX_SESSIONS_DIR/2026/01/01/rollout-$runtime_session.jsonl"
  done < <(jq -r '.units[] | select(.stage=="review-pending" and .self_check_status=="red" and .self_check_return_stage=="review-pending") | .session_ids.repair // empty' "$SELF_CHECK_RUNTIME_COPY/units.json")
  jq --arg output "$runtime_report_output" --arg workdir "$ROOT" --arg branch 'agent/issue-7904' --arg sha "$FIXTURE_SHA" \
    '{units:[.units[] | select(.stage=="review-pending" and .self_check_status=="red" and .self_check_return_stage=="review-pending")
      | .branch=$branch | .self_check_sha=$sha | .self_check_lane="pr" | .self_check_base="main" | .self_check_workdir=$workdir
      | .self_check_output=$output | .self_fix_pending=false]}' \
    "$SELF_CHECK_RUNTIME_COPY/units.json" > "$UNITS"
  : > "$LOG"
  SELF_FIX_CALLS=0
  set_pr_census
  dispatch_pending true
  self_fixed="$SELF_FIX_CALLS"
  [[ "$self_fixed" == "$expected" ]] || fail "runtime copy dispatched $self_fixed of $expected report-red units to self-fix: $(jqf -c '[.units[] | {id,stage,self_fix_pending,self_fix_active,self_check_fixes}]' "$UNITS") log=$(tail -n 30 "$LOG")"
  if jq -e '.units[] | select(.stage!="review-pending" or .self_fix_active!=true or .self_fix_pending!=false or .self_check_fixes!=1)' "$UNITS" >/dev/null; then
    fail "runtime copy did not keep every report self-fix in review-pending: $(jqf -c '[.units[] | {id,stage,self_fix_pending,self_fix_active,self_check_fixes}]' "$UNITS")"
  fi
  if grep -Fq 'dispatch walk stopped at cap' "$LOG"; then fail 'runtime copy deferred report self-fixes to the next refill footprint cap'; fi
  if grep -Fq 'reason=self-check-before-review-failed' "$LOG"; then fail 'runtime copy emitted a before-review hold'; fi
fi

printf '%s\n' 'self-check-before-review-routing.test.sh: pass'
