#!/usr/bin/env bash
# Scheduler -> fake Codex: repair prompt, explicit session selection and cold fallback.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/mac-autopilot/test-env.sh"
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/resume"
mkdir -p "$fixture/sup/autopi" "$fixture/sessions/2026/10/24" "$fixture/repo"
git init -q -b fixture "$fixture/repo"
git -C "$fixture/repo" -c user.name=Test -c user.email=test@example.invalid commit -q --allow-empty -m base
git -C "$fixture/repo" update-ref refs/remotes/origin/main HEAD
cp "$script_dir/mac-autopilot/config.template.json" "$fixture/sup/autopi/config.json"
printf '{"units":[]}' > "$fixture/sup/autopi/units.json"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/sup"
export CODEX_SESSIONS_DIR="$fixture/sessions" AUTOPI_TEST_LIBRARY_ONLY=true
source "$script_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
fail() { echo "repair-resume: $*" >&2; exit 1; }
sid=11111111-2222-3333-4444-555555555555
new_sid=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee
export CALLS="$fixture/calls" NEW_SID="$new_sid" FAKE_MODE=ok
cat > "$test_env_bin/codex" <<'SH'
#!/usr/bin/env bash
python3 - "$@" <<'PY'
import json, os, sys
with open(os.environ['CALLS'], 'a') as f:
    f.write(json.dumps(sys.argv[1:]) + '\n')
PY
if [[ "$FAKE_MODE" == empty ]]; then
  printf '{"type":"thread.started","thread_id":"%s"}\n' "$NEW_SID"; exit 1
fi
if [[ " $* " == *' resume '* ]]; then
  case "$FAKE_MODE" in
    startup) echo '{"type":"thread.started","thread_id":"11111111-2222-3333-4444-555555555555"}'; echo '{"type":"turn.started"}'; exit 2 ;;
    worked) echo '{"type":"item.started","item":{"type":"command_execution"}}'; exit 3 ;;
  esac
fi
printf '{"type":"thread.started","thread_id":"%s"}\n' "$NEW_SID"
echo '{"type":"turn.started"}'
echo '{"type":"turn.completed","usage":{"input_tokens":10,"cached_input_tokens":0,"output_tokens":2}}'
echo '{"type":"item.completed","item":{"type":"agent_message","text":"repair done"}}'
SH
chmod +x "$test_env_bin/codex"
counters() { # input cached output -> one cumulative Codex token_count line
  printf '{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":%s,"cached_input_tokens":%s,"output_tokens":%s}}}}\n' "$1" "$2" "$3"
}
alive() { return 1; }
harvest_completed() {
  harvest_workers || fail "harvest failed"
  coord_reconcile_scheduler_workers || fail "claim reconciliation failed"
}
seed() {
  jq -n --arg sid "$sid" '{units:[{id:"u",stage:"repair-pending",lane:"pr",history:[],
    session_ids:{repair:$sid,review:"bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"},
    sessions:{repair:{id:$sid,provider:"codex",model:"gpt-6-luna"}}}]}' > "$UNITS"
  echo '{"workers":[]}' > "$WORKERS"
  counters 1000 0 100 > "$fixture/sessions/2026/10/24/rollout-$sid.jsonl"
  echo '{"version":1,"provider":"codex","sessions":{}}' > "$BUDGET_EVENTS"
  : > "$CALLS"
}
seed
dispatch repair gpt-6-luna max u run.log run.md 'FULL ORIGINAL BRIEF' '' "$fixture/repo" '' 'NEW REVIEW FAILURE'
wait "$!"
python3 - "$CALLS" "$sid" <<'PY'
import json, sys
calls=[json.loads(s) for s in open(sys.argv[1])]
assert len(calls)==1, calls
assert 'resume' in calls[0] and sys.argv[2] in calls[0], calls
assert calls[0][-1].startswith('NEW REVIEW FAILURE'), calls
assert '--last' not in calls[0] and '--ephemeral' not in calls[0], calls
PY
echo 'PASS repair resumes with only new failure'
harvest_completed
# A settled claim is marked once and never re-released on later ticks (11-19: 48 settled claims cost ~1000 forks a tick).
jq -e '[.workers[] | select(.harvested == true and .claim_key)] | length > 0 and all(.claim_released == true)' "$WORKERS" >/dev/null \
  || fail "a released claim was not marked settled: $(jq -c '.workers' "$WORKERS")"
eval "$(declare -f coord_release | sed '1s/^coord_release/coord_release_real/')"
coord_release() { echo "$1" >> "$fixture/releases"; coord_release_real "$@"; }
coord_reconcile_scheduler_workers || fail "claim reconciliation failed on the settled ledger"
[[ ! -s "$fixture/releases" ]] || fail "a settled claim was released again: $(cat "$fixture/releases")"
eval "$(declare -f coord_release_real | sed '1s/^coord_release_real/coord_release/')"

assert_call() { # expected mode, prompt, optional session id
  python3 - "$CALLS" "$1" "$2" "${3:-}" <<'PY'
import json, sys
calls=[json.loads(s) for s in open(sys.argv[1])]
assert len(calls)==1, calls
assert ('resume' in calls[0]) == (sys.argv[2]=='resume'), calls
assert calls[0][-1].startswith(sys.argv[3]), calls
if sys.argv[4]: assert sys.argv[4] in calls[0], calls
assert '--last' not in calls[0] and '--ephemeral' not in calls[0], calls
PY
}
export NEW_SID="$sid"
for continuation in self-fix report-only; do
  seed
  context='{}'
  if [[ "$continuation" == self-fix ]]; then
    set_unit u '.self_fix_active=true | .self_check_return_stage="review-pending"'
  else
    context="$(jq -cn --arg sid "$sid" '{incident_report_resume:true,incident_report_resume_session_id:$sid,incident_report_resume_source_type:"implement",incident_report_resume_pending_stage:"review-pending"}')"
  fi
  CODEX_MODEL=gpt-6.1-terra dispatch repair gpt-6.1-terra max u prior-model.log prior-model.md 'RECOVERY CONTINUATION' '' "$fixture/repo" '' 'RECOVERY CONTINUATION' codex false configured "$context"
  wait "$!"
  assert_call resume 'RECOVERY CONTINUATION' "$sid"
  python3 - "$CALLS" "$continuation" <<'PY'
import json, sys
args=json.loads(open(sys.argv[1]).readline())
assert args[args.index('-m')+1]=='gpt-6-luna', args
if sys.argv[2]=='report-only': assert args[args.index('-s')+1]=='read-only', args
PY
  jq -e '.workers[0].mode=="resume" and .workers[0].model=="gpt-6-luna"' "$WORKERS" >/dev/null \
    || fail "$continuation recorded the configured model instead of the session model"
  grep -q 'mode=resume reason=resume-prior-model .*type=repair unit=u model=gpt-6-luna model_source=recorded-session' "$LOG" \
    || fail "$continuation did not log the prior-model resume"
  jq -Rse 'split("\n") | any(.[] | fromjson?; .type=="pipeline.execution" and .mode=="resume" and .reason=="resume-prior-model")' "$SUP/prior-model.log" >/dev/null \
    || fail "$continuation did not record the prior-model execution"
  harvest_completed
  jq -e --arg sid "$sid" '.units[0].sessions.repair == {id:$sid,provider:"codex",model:"gpt-6-luna"}' "$UNITS" >/dev/null \
    || fail "$continuation did not retain the session model after harvest"
done
export NEW_SID="$new_sid"
build_codex_command implement gpt-6.1-terra max u 'FRESH IMPLEMENT'
[[ "$CODEX_MODE" == fresh && " ${CODEX_COMMAND[*]} " == *' -m gpt-6.1-terra '* ]] \
  || fail 'fresh implement did not use the configured model'

seed
set_unit u '.self_fix_active=true'
export FAKE_MODE=startup
dispatch repair gpt-6.1-terra max u prior-model-startup.log prior-model-startup.md 'COLD BRIEF' '' "$fixture/repo" '' 'SELF FIX FAILURE'
wait "$!" && fail 'a failed prior-model self-fix started fresh'
assert_call resume 'SELF FIX FAILURE' "$sid"
harvest_completed
export FAKE_MODE=ok

for blocked in provider-changed session-files-missing; do
  seed
  set_unit u '.self_fix_active=true'
  if [[ "$blocked" == provider-changed ]]; then
    set_unit u '.sessions.repair.provider="claude"'
  else
    mv "$fixture/sessions/2026/10/24/rollout-$sid.jsonl" "$fixture/sessions/2026/10/24/missing.jsonl"
  fi
  if build_codex_command repair gpt-6.1-terra max u 'COLD BRIEF' 'SELF FIX FAILURE'; then
    fail "self-fix with $blocked and a model change started"
  fi
done
seed
counters 20950000 20700000 50000 > "$fixture/sessions/2026/10/24/rollout-$sid.jsonl"
if build_codex_command repair gpt-6.1-terra max u 'REPORT ONLY' '' "$fixture/repo" codex true "$sid"; then
  fail 'report-only with an oversized session and a model change resumed'
fi
set_unit u '.self_fix_active=true'
build_codex_command repair gpt-6.1-terra max u 'COLD BRIEF' 'SELF FIX FAILURE' \
  || fail 'self-fix with a model change lost its size-cutoff exemption'
[[ "$CODEX_MODE" == resume && "$CODEX_PATH_REASON" == resume-prior-model ]] \
  || fail 'self-fix with an oversized session did not resume the prior model'
seed
set_unit u '.self_fix_active=true | del(.sessions.repair.model)'
if build_codex_command repair gpt-6.1-terra max u 'COLD BRIEF' 'SELF FIX FAILURE'; then
  fail 'self-fix without a recorded model started'
fi
seed
printf '{"type":"event_msg","payload":{"type":"thread_settings_applied","thread_settings":{"service_tier":"priority"}}}\n' >> "$fixture/sessions/2026/10/24/rollout-$sid.jsonl"
set_unit u '.self_fix_active=true'
if build_codex_command repair gpt-6.1-terra max u 'COLD BRIEF' 'SELF FIX FAILURE'; then
  fail 'self-fix with a stored priority tier and a model change started'
fi

run_repair() {
  dispatch repair gpt-6-luna max u run.log run.md 'FULL ORIGINAL BRIEF' '' "$fixture/repo" '' 'NEW REVIEW FAILURE'
  wait "$!"
}
for reason in no-recorded-session provider-changed model-changed session-files-missing; do
  seed
  case "$reason" in
    no-recorded-session) set_unit u '.sessions={}' ;;
    provider-changed) set_unit u '.sessions.repair.provider="claude"' ;;
    model-changed) set_unit u '.sessions.repair.model="other-model"' ;;
    session-files-missing) rm "$fixture/sessions/2026/10/24/rollout-$sid.jsonl" ;;
  esac
  run_repair
  assert_call fresh 'FULL ORIGINAL BRIEF'
  jq -Rse --arg reason "$reason" 'split("\n") | any(.[] | fromjson?; .type=="pipeline.execution" and .mode=="fresh" and .reason==$reason)' "$SUP/run.log" >/dev/null
  echo "PASS cold fallback: $reason"
  harvest_completed
done

seed
export FAKE_MODE=startup
run_repair
python3 - "$CALLS" <<'PY'
import json, sys
calls=[json.loads(s) for s in open(sys.argv[1])]
assert len(calls)==2, calls
assert 'resume' in calls[0] and calls[0][-1].startswith('NEW REVIEW FAILURE'), calls
assert 'resume' not in calls[1] and calls[1][-1].startswith('FULL ORIGINAL BRIEF'), calls
PY
jq -Rse 'split("\n") | any(.[] | fromjson?; .type=="pipeline.execution" and .mode=="fresh" and .reason=="resume-startup-failed" and .resume_exit==2)' "$SUP/run.log" >/dev/null
# Harvest uses the cold run's identity, mode and counters; the aborted turn
# must not poison completion or accidentally restore the old session.
harvest_completed
jq -e --arg sid "$new_sid" --arg old "$sid" '.workers[0] | .session_id==$sid and .resume_session_id==$old and .mode=="fresh" and .execution_reason=="resume-startup-failed" and .harvested==true' "$WORKERS" >/dev/null
jq -e --arg sid "$new_sid" '.units[0].sessions.repair == {id:$sid,provider:"codex",model:"gpt-6-luna"}' "$UNITS" >/dev/null
echo 'PASS startup fallback and durable session metadata'

seed
export FAKE_MODE=worked
status=0
run_repair || status=$?
[[ "$status" == 3 ]] || fail "resume work failure status=$status"
assert_call resume 'NEW REVIEW FAILURE' "$sid"
echo 'PASS no cold replay after resume does work'
harvest_completed

# A fresh implementer emits a session id even if it fails before a final
# report. It must still be recorded with the model that actually ran.
seed
export FAKE_MODE=empty
dispatch implement gpt-6-luna high u initial.log initial.md 'FULL ORIGINAL BRIEF' '' "$fixture/repo"
wait "$!" || true
harvest_completed
jq -e --arg sid "$new_sid" '.units[0] | .sessions.repair=={id:$sid,provider:"codex",model:"gpt-6-luna"} and .session_ids.repair==$sid and .session_ids.review=="bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"' "$UNITS" >/dev/null
jq -e --arg sid "$new_sid" '.workers[0].session_id==$sid' "$WORKERS" >/dev/null
echo 'PASS fresh implementer records id independently of review and final report'
# The next dispatch reads the id just harvested, never the unrelated review id.
counters 1000 0 100 > "$fixture/sessions/2026/10/24/rollout-$new_sid.jsonl"
export FAKE_MODE=ok
: > "$CALLS"
run_repair
assert_call resume 'NEW REVIEW FAILURE' "$new_sid"
echo 'PASS next repair reads the recorded implementer session'
harvest_completed


seed
export FAKE_MODE=ok
printf 'NEW REVIEW FINDINGS\n' > "$SUP/prior.md"
failure="$(repair_failure_prompt '{"review_report":"prior.md"}' prior.md)"
dispatch repair gpt-6-luna max u review.log review.md 'FULL ORIGINAL BRIEF' '' "$fixture/repo" '' "$failure"
wait "$!"
assert_call resume 'NEW REVIEW FINDINGS' "$sid"
harvest_completed
# CI repair sends the failed step and tail, without the previous review.
cat > "$test_env_bin/gh" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  'pr checks') echo '[{"name":"Test suite","bucket":"fail","link":"https://example.invalid/actions/runs/1/job/42"}]'; exit 1 ;;
  'api --allow-escape-sequences') printf 'post-job output\nAssertionError: expected true\n' ;;
  'api repos/{owner}/{repo}/actions/jobs/42') echo '{"status":"completed","steps":[{"name":"Run affected regression tests","conclusion":"failure"}]}' ;;
  api*) echo 'Run affected regression tests' ;;
  *) exit 99 ;;
esac
SH
chmod +x "$test_env_bin/gh"
: > "$CALLS"
failure="$(repair_failure_prompt '{"pr":1,"repair_hint":"NEW CI FAILURE","history":[{"stage":"ci-test-red"}]}' prior.md)"
dispatch repair gpt-6-luna max u ci.log ci.md 'FULL ORIGINAL BRIEF' '' "$fixture/repo" '' "$failure"
wait "$!"
python3 - "$CALLS" <<'PY'
import json, sys
prompt=json.loads(open(sys.argv[1]).readline())[-1]
assert 'NEW CI FAILURE' in prompt and 'Test suite' in prompt and 'AssertionError: expected true' in prompt, prompt
assert 'Run affected regression tests' in prompt, prompt
assert 'FULL ORIGINAL BRIEF' not in prompt and 'NEW REVIEW FINDINGS' not in prompt, prompt
PY
echo 'PASS review and CI prompts contain only new failure evidence'
harvest_completed

# Direct-main (non-product) repair: the lander failure and its log tail, never CI logs or a test or self-check request.
printf 'LANDER LOG LINE 1\nLANDER FAILED: pre-land check\n' > "$SUP/prior.md.land.log"
land_unit='{"lane":"direct-main","land_log":"prior.md.land.log","repair_hint":"直落 main 失败：FAILED x。检查失败或卡死就修复根因。","history":[{"stage":"land-failed","result":"FAILED x"}]}'
failure="$(repair_failure_prompt "$land_unit" prior.md)" || fail "direct-main lander failure rejected"
[[ "$failure" == *'FAILED x'* && "$failure" == *'LANDER FAILED: pre-land check'* ]] || fail "direct-main prompt lost the lander failure: $failure"
[[ "$failure" != *'Test suite'* && "$failure" != *'Run affected regression tests'* && "$failure" != *'Failing CI check'* ]] || fail "direct-main prompt carried CI logs: $failure"
[[ "$failure" != *'测试'* && "$failure" != *'自检'* && "$failure" != *'self-check'* && "$failure" != *'run the tests'* && "$failure" != *'started=0'* ]] || fail "direct-main prompt asked for a test or self-check: $failure"
echo 'PASS direct-main repair gets the lander failure, no CI logs or test request'
# Direct-main with no land evidence (empty history, no land log) falls through to the review report.
printf 'DIRECT MAIN REVIEW FINDINGS\n' > "$SUP/direct-review.md"
failure="$(repair_failure_prompt '{"lane":"direct-main","history":[{"stage":"ci-test-red"}],"pr":1}' direct-review.md)" || fail "direct-main review report rejected without land evidence"
[[ "$failure" == *'DIRECT MAIN REVIEW FINDINGS'* ]] || fail "direct-main review report lost: $failure"
[[ "$failure" != *'Failing CI'* && "$failure" != *'Test suite'* && "$failure" != *'Run affected regression tests'* ]] || fail "direct-main fall-through carried CI logs: $failure"
for banned in 'self-check' 'Self-check' 'run the tests' 'Run the tests' '跑测试' '自检'; do [[ "$failure" != *"$banned"* ]] || fail "direct-main fall-through asked for '$banned': $failure"; done
echo 'PASS direct-main without land evidence falls back to the review report, no CI logs or test request'
# A hint-carrying unit (hotpatch) that then gets REQUEST-CHANGES: the findings travel with the hint.
printf 'HOTPATCH FINDINGS\n' > "$SUP/hot.md"
failure="$(repair_failure_prompt '{"repair_hint":"HOTPATCH HINT","history":[{"stage":"review-request-changes"}]}' hot.md)"
[[ "$failure" == *'HOTPATCH HINT'* && "$failure" == *'HOTPATCH FINDINGS'* ]] || fail "hint plus review lost the findings: $failure"
# A hint with no report yet (first repair of a hotpatch) is the whole failure, not an error.
failure="$(repair_failure_prompt '{"repair_hint":"HOTPATCH HINT","history":[]}' '')" || fail "hint without report failed"
[[ "$failure" == 'HOTPATCH HINT' ]] || fail "hint-only prompt: $failure"
# No hint and no readable report is an error the caller escalates, never an empty prompt.
if repair_failure_prompt '{"history":[]}' missing.md >/dev/null 2>&1; then fail "missing report accepted"; fi
echo 'PASS hint plus review, hint only, missing report'

# Cumulative-raw cutoff applies to repair; a self-fix is exempt and never goes cold.
seed
counters 20950000 20700000 50000 > "$fixture/sessions/2026/10/24/rollout-$sid.jsonl"
build_codex_command repair gpt-6-luna max u 'COLD BRIEF' 'NEW REVIEW FAILURE'
[[ "$CODEX_MODE" == fresh && "$CODEX_PATH_REASON" == session-too-large ]] || fail "21M raw repair resumed (mode=$CODEX_MODE reason=$CODEX_PATH_REASON)"
counters 7800000 7500000 100000 > "$fixture/sessions/2026/10/24/rollout-$sid.jsonl"
build_codex_command repair gpt-6-luna max u 'COLD BRIEF' 'NEW REVIEW FAILURE'
[[ "$CODEX_MODE" == resume ]] || fail "7.9M raw repair did not resume (reason=$CODEX_PATH_REASON)"
counters 20950000 20700000 50000 > "$fixture/sessions/2026/10/24/rollout-$sid.jsonl"
set_unit u '.self_fix_active=true'
build_codex_command repair gpt-6-luna max u 'COLD BRIEF' 'SELF FIX FAILURE'
[[ "$CODEX_MODE" == resume ]] || fail "self-fix over the cutoff did not resume"
set_unit u '.sessions.repair.provider="other-provider"'
if build_codex_command repair gpt-6-luna max u 'COLD BRIEF' 'SELF FIX FAILURE'; then fail "self-fix without a resumable session went cold"; fi
set_unit u '.sessions={}'
if build_codex_command repair gpt-6-luna max u 'COLD BRIEF' 'SELF FIX FAILURE'; then fail "self-fix with no recorded session went cold"; fi
echo 'PASS repair cutoff and self-fix guard'
