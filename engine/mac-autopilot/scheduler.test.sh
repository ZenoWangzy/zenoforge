#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
# Output contract (#4480): a green run prints one summary line; a failing run
# prints the failing check's message, or the ERR trap's "not ok - ... line N"
# naming the failing command. Run one case with SCHED_TEST_CASE=<case> (names:
# the sched_run_case calls below); the shared prelude always runs. The default
# run executes partition 0; scheduler-part-*.test.sh execute partitions 1–7.
set -E
trap 'printf "not ok - scheduler.test.sh line %s: %s\n" "$LINENO" "$BASH_COMMAND" >&2' ERR

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
repo_root="$(cd "$script_dir/../.." && pwd -P)"
scheduler="$script_dir/scheduler.sh"
merge_lane="$script_dir/scheduler.d/merge-lane.sh"
merge_lane_external="$script_dir/scheduler.d/merge-lane-external.sh"
worker_command="$script_dir/scheduler.d/worker-command.sh"
worker_harvest="$script_dir/scheduler.d/harvest-workers.sh"
harvest_collect="$script_dir/scheduler.d/harvest-collect.sh"
dispatch_lane="$script_dir/scheduler.d/dispatch.sh"
scheduler_sources=("$scheduler")
for scheduler_src in "$script_dir"/scheduler.d/*.sh; do [[ $scheduler_src == *.test.sh ]] || scheduler_sources+=("$scheduler_src"); done
template="$script_dir/config.template.json"
tick_template="$test_env_root/tick-config.template.json"
jq '.engine.worker_tasks_max=0' "$template" > "$tick_template"
# Tick fixtures use synthetic ci/Pipeline suites rows; the adopted-PR case below
# runs the real aggregate check policy through gh-shim and the unit ledger.
export REQUIRED_PR_CHECKS_FILE="$test_env_root/required-pr-checks.json"
printf '%s\n' '{"required":[],"current_regression":"","legacy_regression":[]}' > "$REQUIRED_PR_CHECKS_FILE"
POLICY_FIXTURE="$test_env_root/branch-delivery-policy.fixture.mjs"
cat > "$POLICY_FIXTURE" <<'JS'
import { readFileSync } from 'node:fs';
const paths = JSON.parse(process.argv[3] === '-' ? readFileSync(0, 'utf8') : process.argv[3]);
console.log(paths.every((p) => !p.startsWith('packages/') && !p.startsWith('.github/')) ? 'eligible' : 'not-eligible');
JS

bash -n "$scheduler"
unsafe_update_pattern='|= '
unsafe_update_pattern+='(select'
if grep -nF "$unsafe_update_pattern" "$scheduler"; then
  echo 'not ok - scheduler.test.sh: jq select update can delete unmatched units' >&2
  exit 1
fi
grep -Fq 'land_merge_pr "$pr" "$approved"' "$merge_lane_external" || { echo 'scheduler.test.sh: merge lane bypasses shared landing admission' >&2; exit 1; }; ! grep -Fq 'gh pr merge "$pr" --squash' "$merge_lane" "$merge_lane_external" || { echo 'scheduler.test.sh: merge lane bypasses shared landing admission' >&2; exit 1; }
grep -Fq 'resume "$session_id" -m "$model"' "$worker_command"
grep -Fq 'focus_mode' "$scheduler"
grep -Fq 'session id: ' "$harvest_collect"
grep -Fq 'mode=$CODEX_MODE' "$dispatch_lane"
if grep -Eq '^[[:space:]]*spent\(\)' "${scheduler_sources[@]}"; then
  echo 'not ok - scheduler.test.sh: the old worker-log spend heuristic must stay removed' >&2
  exit 1
fi
if grep -Fq 'BUDGET-STOP' "${scheduler_sources[@]}" || grep -Fq 'workorder_spend_runner' "${scheduler_sources[@]}" || grep -Fq 'workorder_budget' "${scheduler_sources[@]}"; then
  echo 'not ok - scheduler.test.sh: token hard stops must stay removed; the stop-loss is rounds+wall only (#4486)' >&2
  exit 1
fi
if grep -Eq 'gh pr merge .*--auto' "${scheduler_sources[@]}"; then
  echo 'not ok - scheduler.test.sh: native auto-merge must stay disabled' >&2
  exit 1
fi
jq -e '.focus_mode == "all" and .budget_meter == "sessions_dir"' "$template" >/dev/null
jq -e '.max_workers == 10 and .auto_merge == true and .implement_cap == 8
  and .release_train.enabled == false and .supervisor_arbiter.enabled == true
  and .models.review == ["gpt-6-luna", "max"]
  and .models.review_cross == ["claude-haiku-5-5", "high"]
  and .models.implement == ["gpt-6-luna", "max"]
  and .models.implement_share == {"claude":50,"codex":50,"zcode":0}
  and .models.triage == ["gpt-6-luna", "max"]
  and .models.review_fallback == ["claude-haiku-5-5", "high"]
  and .supervisor_arbiter.cap_triage == true
  and .supervisor_arbiter.cap_triage_per_tick == 3
  and .models.implement_hotfix == ["gpt-6.1-terra", "high"]' "$template" >/dev/null
jq -e '.size_admission.exempt_hotpatch == true' "$template" >/dev/null
jq -e '.issue_intake.ready_buffer == null and .issue_intake.refill_max == 2' "$template" >/dev/null
jq -e '.incident.labels == ["bug", "incident", "production-anomaly"] and .incident.file_min_severity == "medium"' "$template" >/dev/null \
  || { echo 'not ok - scheduler.test.sh: incident labels defaults or auto-filed anomaly severity were lost' >&2; exit 1; }

sample='{"units":[{"id":"pr-1","stage":"ready-to-merge"},{"id":"pr-2","stage":"ready-to-merge"},{"id":"pr-3","stage":"merged"}]}'
updated="$(jq --arg id pr-2 \
  --arg merge_sha 0123456789abcdef0123456789abcdef01234567 \
  --arg pre_merge_sha abcdef0123456789abcdef0123456789abcdef01 \
  '(.units[] |= (if .id==$id then (.stage="merged" | .merge_sha=$merge_sha | .pre_merge_sha=$pre_merge_sha) else . end))' \
  <<<"$sample")"
jq -e '
  (.units | length) == 3
  and ([.units[] | select(.id=="pr-1")][0].stage == "ready-to-merge")
  and ([.units[] | select(.id=="pr-2")][0].stage == "merged")
  and ([.units[] | select(.id=="pr-2")][0].merge_sha == "0123456789abcdef0123456789abcdef01234567")
  and ([.units[] | select(.id=="pr-2")][0].pre_merge_sha == "abcdef0123456789abcdef0123456789abcdef01")
  and ([.units[] | select(.id=="pr-3")][0].stage == "merged")
' <<<"$updated" >/dev/null

fixture="$test_env_root/roi-fixture"
fixture_supervisor="$fixture/supervisor"
fixture_sessions="$fixture/sessions"
mkdir -p "$fixture_supervisor/autopi/alerts" "$fixture_sessions" "$fixture/repo"
mkdir -p "$HOME/.claude/projects"
cp "$template" "$fixture_supervisor/autopi/config.json"
jq '.focus_mode = "release"' "$template" > "$fixture_supervisor/autopi/config.json"
cat > "$fixture_supervisor/autopi/units.json" <<'JSON'
{"units":[
  {"id":"pr-critical","stage":"review-pending","critical":true},
  {"id":"pr-regular","stage":"review-pending","critical":false},
  {"id":"pr-resume","stage":"repair-pending","critical":true,"sessions":{"repair":{"id":"11111111-2222-3333-4444-555555555555","provider":"codex","model":"model"}},"session_ids":{"repair":"11111111-2222-3333-4444-555555555555"}},
  {"id":"pr-fresh","stage":"repair-pending","critical":true,"session_ids":{"review":"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"}},
  {"id":"pr-budget","stage":"review-pending","critical":true},
  {"id":"pr-merged","stage":"merged","history":[{"stage":"merged","at":"2026-10-17T00:00:00Z"}]},
  {"id":"pr-mixed","stage":"repair-pending"}
]}
JSON
echo '{"workers":[]}' > "$fixture_supervisor/autopi/workers.json"
export MAC_AUTOPILOT_ROOT="$fixture/repo"
export MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture_supervisor"
export CODEX_SESSIONS_DIR="$fixture_sessions"
# Force a date boundary mismatch so the dashboard must use the scheduler's session timezone.
export SESSION_TZ=Pacific/Kiritimati
export TZ=Etc/GMT+12
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$scheduler"
unset AUTOPI_TEST_LIBRARY_ONLY

bug_unit_json='{"id":"incident-bug","issue":71001,"labels":["bug"]}'
unlabelled_unit_json='{"id":"ordinary","issue":71002,"labels":[]}'
grep -Fq 'incident_worker_prompt "$3" "$unit_json" "$prompt"' "$script_dir/scheduler.d/self-check.sh" \
  || { echo 'not ok - scheduler.test.sh: incident prompt rule is not injected by the shared dispatch path' >&2; exit 1; }
bug_implement_prompt="$(incident_worker_prompt implement "$bug_unit_json" 'base implement prompt')"
[[ "$bug_implement_prompt" == *'INCIDENT_RULE'* && "$bug_implement_prompt" == *'## root-cause'* \
  && "$bug_implement_prompt" == *"$(pstack_skill_md principle-fix-root-causes)"* \
  && "$bug_implement_prompt" == *"$(pstack_skill_md correct)"* ]] \
  || { echo 'not ok - scheduler.test.sh: bug-labelled issue implement prompt lacks INCIDENT_RULE and pstack skills' >&2; exit 1; }
unlabelled_implement_prompt="$(incident_worker_prompt implement "$unlabelled_unit_json" 'base implement prompt')"
[[ "$unlabelled_implement_prompt" == 'base implement prompt' ]] \
  || { echo 'not ok - scheduler.test.sh: unlabelled issue received INCIDENT_RULE' >&2; exit 1; }
missing_guard_report="$test_env_root/incident-missing-guard.md"
printf '## decision-log\nTried the report check, preserved the incident guard, and verified the result.\nNext lever: none\n\n## how\nThe scheduler checks implementation reports before review.\n\n## why\nCommit 97ed8be added this report gate for issue #880.\n\n## root-cause\nworker input selected the wrong state\n' > "$missing_guard_report"
gate_reason="$(incident_report_gate_reason "$bug_unit_json" "$missing_guard_report")"
gate_verdict="$(incident_review_verdict "$bug_unit_json" READY "$missing_guard_report")"
[[ "$gate_verdict" == NOT_READY && "$gate_reason" == *'missing ## recurrence-guard'* ]] \
  || { echo "not ok - scheduler.test.sh: missing recurrence-guard did not request changes (verdict=$gate_verdict reason=$gate_reason)" >&2; exit 1; }
prose_guard_report="$test_env_root/incident-prose-guard.md"
printf '## decision-log\nTried the report check, preserved the incident guard, and verified the result.\nNext lever: none\n\n## how\nThe scheduler checks implementation reports before review.\n\n## why\nCommit 97ed8be added this report gate for issue #880.\n\n## root-cause\nworker input selected the wrong state\n## recurrence-guard\nkind: prose\n## prior-art\nSource: https://example.invalid/reference\n' > "$prose_guard_report"
gate_reason="$(incident_report_gate_reason "$bug_unit_json" "$prose_guard_report")"
gate_verdict="$(incident_review_verdict "$bug_unit_json" READY "$prose_guard_report")"
[[ "$gate_verdict" == NOT_READY && "$gate_reason" == *'guard kind prose is not allowed'* ]] \
  || { echo "not ok - scheduler.test.sh: prose recurrence guard did not request changes (verdict=$gate_verdict reason=$gate_reason)" >&2; exit 1; }
grep -Fq 'incident_rule_for_unit "$u"' "$script_dir/scheduler.d/supervisor-arbiter.sh" \
  || { echo 'not ok - scheduler.test.sh: supervisor arbiter prompt does not reuse INCIDENT_RULE' >&2; exit 1; }

# Parent admission signals: ADR/spec pilots, open child links in task lists,
# and GitHub's native sub-issue relation. An ordinary related-issue mention is
# not a task-list child; closed children do not retire an implementation leaf.
gh() {
  case "$*" in
    'issue view 6201 --json state --jq .state') echo OPEN ;;
    'issue view 6202 --json state --jq .state') echo CLOSED ;;
    'issue view 6207 --json state --jq .state') return 1 ;;
    'api repos/example-maintainer/example-repo/issues/6200/sub_issues?per_page=100'|\
    'api repos/example-maintainer/example-repo/issues/6203/sub_issues?per_page=100'|\
    'api repos/example-maintainer/example-repo/issues/6211/sub_issues?per_page=100') echo '[]' ;;
    'api repos/example-maintainer/example-repo/issues/6210/sub_issues?per_page=100'|\
    'api repos/example-maintainer/example-repo/issues/6210/sub_issues?per_page=100 --paginate') return 1 ;;
    'api repos/example-maintainer/example-repo/issues/6205/sub_issues?per_page=100') echo '[{"number":6206,"state":"open"}]' ;;
    'api repos/example-maintainer/example-repo/issues/6204/sub_issues?per_page=100') return 1 ;;
    *) echo "unexpected parent-admission gh call: $*" >&2; return 97 ;;
  esac
}
task_parent_json="$(jq -cn --arg body $'Migration tasks:\n\n- [ ] Implement child #6201' '{number:6200,title:"Migration tasks",body:$body,labels:[]}')"
[[ "$(scheduler_issue_intake_parent_reason 6200 "$task_parent_json")" == 'task list references open child #6201' ]] || {
  echo 'scheduler.test.sh: open child in a task list was not classified as a parent' >&2; exit 1;
}
adr_parent_json="$(jq -cn '{number:6199,title:"ADR-4 pilot",body:"Evaluate the scheduler pilot",labels:[]}')"
[[ "$(scheduler_issue_intake_parent_reason 6199 "$adr_parent_json")" == 'spec/ADR pilot' ]] || {
  echo 'scheduler.test.sh: ADR pilot was not classified as a parent' >&2; exit 1;
}
spec_parent_json="$(jq -cn --arg body $'Migration overview.\n\nSpec: migration plan' '{number:6198,title:"Migration design",body:$body,labels:[]}')"
[[ "$(scheduler_issue_intake_parent_reason 6198 "$spec_parent_json")" == 'spec/ADR pilot' ]] || {
  echo 'scheduler.test.sh: a second-line Spec: marker was not classified as a parent' >&2; exit 1;
}
spec_leaf_json="$(jq -cn '{number:6210,title:"Fix spec-compliance check",body:"Update the spec-compliance guard",labels:[],subIssuesSummary:{total:0}}')"
leaf_status=0
TICK_INTAKE_GH_INVOKE=scheduler_gh scheduler_issue_intake_parent_reason 6210 "$spec_leaf_json" >/dev/null || leaf_status=$?
[[ "$leaf_status" == 1 ]] || { echo 'scheduler.test.sh: a leaf mentioning spec without a Spec: marker was treated as a parent' >&2; exit 1; }
spec_title_parent_json="$(jq -cn '{number:6197,title:"Runtime pilot spec, ADR-1",body:"Prepare the pilot",labels:[]}')"
[[ "$(scheduler_issue_intake_parent_reason 6197 "$spec_title_parent_json")" == 'spec/ADR pilot' ]] || {
  echo 'scheduler.test.sh: the #4472 title-form spec marker was not classified as a parent' >&2; exit 1;
}
adr_title_parent_json="$(jq -cn '{number:4279,title:"运行时试点：后台任务迁移（ADR-2）",body:"Migrate the background runtime",labels:[]}')"
[[ "$(scheduler_issue_intake_parent_reason 4279 "$adr_title_parent_json")" == 'spec/ADR pilot' ]] || {
  echo 'scheduler.test.sh: the #4279 title-form ADR pilot marker was not classified as a parent' >&2; exit 1;
}
heading_spec_parent_json="$(jq -cn --arg body $'## Spec\nMigration plan' '{number:6196,title:"Migration design",body:$body,labels:[]}')"
[[ "$(scheduler_issue_intake_parent_reason 6196 "$heading_spec_parent_json")" == 'spec/ADR pilot' ]] || {
  echo 'scheduler.test.sh: a Spec heading was not classified as a parent' >&2; exit 1;
}
bare_spec_parent_json="$(jq -cn --arg body $'Spec\nMigration plan' '{number:6195,title:"Migration design",body:$body,labels:[]}')"
[[ "$(scheduler_issue_intake_parent_reason 6195 "$bare_spec_parent_json")" == 'spec/ADR pilot' ]] || {
  echo 'scheduler.test.sh: a bare Spec line was not classified as a parent' >&2; exit 1;
}
explicit_spec_parent_json="$(jq -cn --arg body 'This issue is a specification for the migration.' '{number:6194,title:"Migration design",body:$body,labels:[]}')"
[[ "$(scheduler_issue_intake_parent_reason 6194 "$explicit_spec_parent_json")" == 'spec/ADR pilot' ]] || {
  echo 'scheduler.test.sh: an explicit spec declaration was not classified as a parent' >&2; exit 1;
}
body_adr_parent_json="$(jq -cn --arg body $'## ADR-3 pilot\nMigration decision' '{number:6193,title:"Migration design",body:$body,labels:[]}')"
[[ "$(scheduler_issue_intake_parent_reason 6193 "$body_adr_parent_json")" == 'spec/ADR pilot' ]] || {
  echo 'scheduler.test.sh: a line-start ADR pilot marker was not classified as a parent' >&2; exit 1;
}
native_parent_json="$(jq -cn '{number:6205,title:"Scheduler migration",body:"Migrate the background runtime",labels:[]}')"
[[ "$(scheduler_issue_intake_parent_reason 6205 "$native_parent_json")" == 'has GitHub sub-issues' ]] || {
  echo 'scheduler.test.sh: native GitHub sub-issues were not classified as a parent' >&2; exit 1;
}
leaf_json="$(jq -cn '{number:6203,title:"Fix scheduler",body:"- Related issue #6201",labels:[]}')"
leaf_status=0
scheduler_issue_intake_parent_reason 6203 "$leaf_json" >/dev/null || leaf_status=$?
[[ "$leaf_status" == 1 ]] || { echo 'scheduler.test.sh: a related issue bullet was treated as a task-list child' >&2; exit 1; }
leaf_json="$(jq -cn '{number:6200,title:"Migration tasks",body:"- [ ] Implement child #6202",labels:[]}')"
leaf_status=0
scheduler_issue_intake_parent_reason 6200 "$leaf_json" >/dev/null || leaf_status=$?
[[ "$leaf_status" == 1 ]] || { echo 'scheduler.test.sh: a closed task-list child was treated as an open parent' >&2; exit 1; }
self_task_json="$(jq -cn --arg body $'Migration tasks:\n- [ ] Continue work in #6211' '{number:6211,title:"Migration tasks",body:$body,labels:[]}')"
leaf_status=0
scheduler_issue_intake_parent_reason 6211 "$self_task_json" >/dev/null || leaf_status=$?
[[ "$leaf_status" == 1 ]] || { echo 'scheduler.test.sh: a self-reference in a task list was treated as an open child' >&2; exit 1; }
unavailable_child_json="$(jq -cn '{number:6208,title:"Migration tasks",body:"- [ ] Implement child #6207",labels:[]}')"
leaf_status=0
scheduler_issue_intake_parent_reason 6208 "$unavailable_child_json" >/dev/null || leaf_status=$?
[[ "$leaf_status" == 2 ]] || { echo 'scheduler.test.sh: unreadable task-list child was treated as a leaf' >&2; exit 1; }
unavailable_json="$(jq -cn '{number:6204,title:"Fix scheduler",body:"Implement the retry",labels:[]}')"
leaf_status=0
scheduler_issue_intake_parent_reason 6204 "$unavailable_json" >/dev/null || leaf_status=$?
[[ "$leaf_status" == 2 ]] || { echo 'scheduler.test.sh: unavailable native-child lookup was not reported' >&2; exit 1; }
original_agent_lib="$SCHEDULER_AGENT_LIB"
failed_agent_lib="$(mktemp)"
printf 'return 1\n' > "$failed_agent_lib"
SCHEDULER_AGENT_LIB="$failed_agent_lib"
leaf_status=0
scheduler_issue_intake_parent_reason 6203 "$leaf_json" >/dev/null 2>&1 || leaf_status=$?
SCHEDULER_AGENT_LIB="$original_agent_lib"
rm -f "$failed_agent_lib"
[[ "$leaf_status" == 2 ]] || { echo 'scheduler.test.sh: failed shared-library load was treated as a verified leaf' >&2; exit 1; }
unset -f gh
# Gate orchestration has a real-tree fixture in scheduler-self-check.test.sh.
self_check_before_review_implementation="$(declare -f self_check_before_review)"
self_check_before_review() { return 0; }

live_workers() { echo 0; }
live_by_type() { echo 0; }
dispatched=()
dispatch() { dispatched+=("$4"); }
if dispatch_if_room pr-regular review review regular.log regular.md model max prompt; then
  echo 'not ok - scheduler.test.sh: release focus dispatched a non-critical unit' >&2
  exit 1
fi
[[ "$(jq -r '.units[] | select(.id=="pr-regular") | .stage' "$UNITS")" == "review-pending" ]]
[[ "${#dispatched[@]}" == 0 && "${FOCUS_SKIPPED[0]}" == "pr-regular" ]]
dispatch_if_room pr-critical review review critical.log critical.md model max prompt
[[ "$(jq -r '.units[] | select(.id=="pr-critical") | .stage' "$UNITS")" == "review" ]]
[[ "${dispatched[0]}" == "pr-critical" ]]
BUDGET=1
printf '{"date":"%s","fresh":101,"bound":{"unhealthy":100}}\n' "$TODAY" > "$A/budget.json"
budget_alert_if_needed
[[ "$(grep -c 'BUDGET-ALERT' "$A/alerts/waste.md")" == 1 ]]
dispatch_if_room pr-budget review review budget.log budget.md model max prompt
[[ "${dispatched[1]}" == "pr-budget" ]]
# Regression (size_admission_write_start): a multi-line issue state must parse as one JSON value; the old ${state:-{}} default left a stray "}" after any non-empty state.
(
  set -u
  LOG="$(mktemp)"; STAMP=size-test
  SIZE_ADMISSION_LINES=800; TICK_DISPATCH_LOCAL_REFILL=false
  scheduler_issue_state() { printf '{\n  "issue": 7,\n  "estimated_changed_lines": 900\n}\n'; }
  size_admission_reject() { echo "rejected $2"; return 1; }
  out="$(size_admission_write_start unit-7 "" '{"id":"unit-7","issue":7}')" && rc=0 || rc=$?
  # set -e is off inside a subshell tested by ||, so every assertion ends in an explicit exit.
  [[ "$rc" == 1 && "$out" == 'rejected 900' ]] || exit 1
  [[ "$(grep -c 'jqf error' "$LOG")" == 0 ]] || exit 1
  rm -f "$LOG"
) || { echo 'not ok - scheduler.test.sh: size admission misread a multi-line issue state' >&2; exit 1; }
# Regression (dispatch_if_room): the same-tick footprint fold passes a JSON object to --argjson; the old unquoted {id:...} literal failed with rc=2 on every implement dispatch.
(
  set -u
  LOG="$(mktemp)"; STAMP=fold-test
  room_for() { return 0; }
  size_admission_write_start() { return 0; }
  footprint_recurrence_brief() { :; }
  dispatch() { :; }
  set_unit() { :; }
  footprint_refresh_conflicts() { echo refreshed; }
  declare -A TICK_FOOTPRINT_CACHE=([unit-9]='["src/x.ts"]')
  TICK_ACTIVE_FOOTPRINTS_VALID=true
  TICK_ACTIVE_FOOTPRINTS='[{"id":"other","footprint":["a.ts"]}]'
  dispatch_if_room unit-9 implement implement log.log report.md model max prompt "" "" "" "" '{"id":"unit-9"}' || exit 1
  [[ "$(jq -c 'map(.id)' <<<"$TICK_ACTIVE_FOOTPRINTS")" == '["other","unit-9"]' ]] || exit 1
  [[ "$(jq -c '.[] | select(.id=="unit-9") | .footprint' <<<"$TICK_ACTIVE_FOOTPRINTS")" == '["src/x.ts"]' ]] || exit 1
  [[ "$(grep -c 'jqf error' "$LOG")" == 0 ]] || exit 1
  rm -f "$LOG"
) || { echo 'not ok - scheduler.test.sh: footprint fold failed on implement dispatch' >&2; exit 1; }
BUDGET=30000000
has_critical_label '["bug","CRITICAL"]'
if has_critical_label '["critical-ish"]'; then
  echo 'not ok - scheduler.test.sh: partial label match was treated as critical' >&2
  exit 1
fi

STAMP=TEST
FOCUS_SKIPPED=(pr-z pr-a pr-z)
NOW_EPOCH=1000
flush_focus_alert
NOW_EPOCH=2500
FOCUS_SKIPPED=(pr-a pr-z)
flush_focus_alert
[[ "$(wc -l < "$A/alerts/focus.md" | tr -d ' ')" == 1 ]]
grep -Fq '[TEST] focus: 2 units queued (pr-a,pr-z)' "$A/alerts/focus.md"
NOW_EPOCH=2801
flush_focus_alert
[[ "$(wc -l < "$A/alerts/focus.md" | tr -d ' ')" == 2 ]]

yesterday_text="$(TODAY="$TODAY" python3 -c 'from datetime import date, timedelta; import os; print((date.fromisoformat(os.environ["TODAY"]) - timedelta(days=1)).isoformat())')"
session_day="${TODAY//-//}"
yesterday_session_day="${yesterday_text//-//}"
mkdir -p "$fixture_sessions/$session_day"
mkdir -p "$fixture_sessions/$yesterday_session_day"
cat > "$fixture_sessions/$session_day/rollout-small-11111111-2222-3333-4444-555555555555.jsonl" <<'JSONL'
{"type":"turn_context","payload":{"model":"gpt-6-luna"}}
{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":9,"cached_input_tokens":1,"output_tokens":2}}}}
{"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":1000000,"cached_input_tokens":0,"output_tokens":2000,"total_tokens":1002000},"total_token_usage":{"input_tokens":2000000,"cached_input_tokens":1000000,"output_tokens":2000000,"total_tokens":4000000}}}}
JSONL
cat > "$fixture_sessions/$session_day/rollout-large-aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.jsonl" <<'JSONL'
{"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":8000000,"cached_input_tokens":1000000,"output_tokens":0,"total_tokens":8000000},"total_token_usage":{"input_tokens":8000000,"cached_input_tokens":1000000,"output_tokens":0,"total_tokens":8000000}}}}
JSONL
cat > "$fixture_sessions/$session_day/rollout-mixed-99999999-aaaa-bbbb-cccc-dddddddddddd.jsonl" <<'JSONL'
{"type":"turn_context","payload":{"model":"gpt-6-luna"}}
{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000000,"cached_input_tokens":0,"output_tokens":0,"total_tokens":1000000}}}}
{"type":"turn_context","payload":{"model":"gpt-5.6-terra"}}
{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":3000000,"cached_input_tokens":1000000,"output_tokens":1000000,"total_tokens":5000000}}}}
JSONL
cat > "$fixture_sessions/$yesterday_session_day/rollout-terra-77777777-aaaa-bbbb-cccc-dddddddddddd.jsonl" <<'JSONL'
{"type":"turn_context","payload":{"model":"gpt-5.6-terra"}}
{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":2000000,"cached_input_tokens":1000000,"output_tokens":1000000,"total_tokens":4000000}}}}
JSONL
cat > "$fixture_sessions/$yesterday_session_day/rollout-unknown-88888888-aaaa-bbbb-cccc-dddddddddddd.jsonl" <<'JSONL'
{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000000,"cached_input_tokens":0,"output_tokens":1000000,"total_tokens":2000000}}}}
JSONL
printf 'session id: 11111111-2222-3333-4444-555555555555\n' > "$fixture_supervisor/impl-pr-resume.worker.log"
printf 'session id: 99999999-aaaa-bbbb-cccc-dddddddddddd\n' > "$fixture_supervisor/impl-pr-mixed.worker.log"
build_codex_command repair model max pr-resume 'incremental repair'
[[ "$CODEX_MODE" == resume && "${CODEX_COMMAND[0]} ${CODEX_COMMAND[1]}" == 'codex exec' \
  && " ${CODEX_COMMAND[*]} " == *' -s danger-full-access resume '* ]]
[[ "${CODEX_COMMAND[*]}" == *'11111111-2222-3333-4444-555555555555'* ]]
[[ "$(session_last_tokens_for_id 11111111-2222-3333-4444-555555555555)" == 1002000 ]]
fallback_session_id=cccccccc-dddd-eeee-ffff-000000000001
fallback_session_dir="$fixture_sessions/1999/01/01"
mkdir -p "$fallback_session_dir"
cat > "$fallback_session_dir/rollout-fallback-$fallback_session_id.jsonl" <<'JSONL'
{"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":9,"cached_input_tokens":7,"output_tokens":2},"total_token_usage":{"input_tokens":90,"cached_input_tokens":70,"output_tokens":20}}}}
JSONL
[[ "$(session_last_tokens_for_id "$fallback_session_id")" == 11 ]] || {
  echo 'not ok - scheduler.test.sh: last-token fallback counted cached input twice' >&2; exit 1;
}
[[ "$(session_tokens_for_id "$fallback_session_id")" == 110 ]] || {
  echo 'not ok - scheduler.test.sh: cumulative-token fallback counted cached input twice' >&2; exit 1;
}
build_codex_command rereview model max pr-fresh 'incremental review'
[[ "$CODEX_MODE" == fresh ]]
build_codex_command rereview model max pr-resume 'incremental review'
[[ "$CODEX_MODE" == fresh && "${CODEX_COMMAND[0]} ${CODEX_COMMAND[1]}" == 'codex exec' \
  && " ${CODEX_COMMAND[*]} " == *' -m model '* ]]

# Attribute usage by event timestamp, including files created on prior days.
SESSION_FIXTURE_ROOT="$fixture_sessions" python3 - <<'PY'
import json, os
from pathlib import Path
from datetime import datetime, timezone
from zoneinfo import ZoneInfo
for path in Path(os.environ["SESSION_FIXTURE_ROOT"]).glob("*/*/*/*.jsonl"):
    day = "-".join(path.parts[-4:-1])
    stamp = datetime.fromisoformat(day).replace(hour=12, tzinfo=ZoneInfo(os.environ["SESSION_TZ"]))
    at = stamp.astimezone(timezone.utc).isoformat().replace("+00:00", "Z")
    events = [dict(json.loads(line), timestamp=at) for line in path.read_text().splitlines()]
    path.write_text("".join(json.dumps(event) + "\n" for event in events))
PY
SESSIONS_DIR="$fixture_sessions"
budget_result="$(update_budget)"
# codex input_tokens 已含 cached：total = in + out（cached 不重复计）
jq -e --arg today "$TODAY" '
  .date == $today and .status == "measured"
  and .total == 16000000 and .in == 13000000 and .cached == 3000000 and .out == 3000000
  and .fresh == 13000000 and .raw == 16000000
  and .providers.codex.fresh == 13000000 and .providers.claude.fresh == 0 and .bound == null
' <<<"$budget_result" >/dev/null
[[ "$(jq -cS . "$A/budget.json")" == "$(jq -cS . <<<"$budget_result")" ]]
mkdir -p "$fixture/bin"
merged_pr_fixture="$fixture/merged-prs.json"
TODAY="$TODAY" SESSION_TZ="$SESSION_TZ" python3 - "$merged_pr_fixture" <<'PY'
import json
import os
import sys
from datetime import date, datetime, time, timedelta, timezone
from zoneinfo import ZoneInfo

today = date.fromisoformat(os.environ["TODAY"])
session_tz = ZoneInfo(os.environ["SESSION_TZ"])

def merged_at(day, hour):
    local = datetime.combine(day, time(hour=hour), tzinfo=session_tz)
    return local.astimezone(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")

prs = [
    {"number": 501, "mergedAt": merged_at(today, 1)},
    {"number": 502, "mergedAt": merged_at(today, 13)},
    {"number": 503, "mergedAt": merged_at(today + timedelta(days=1), 1)},
]
assert [pr["mergedAt"][:10] for pr in prs] == [
    (today - timedelta(days=1)).isoformat(),
    (today - timedelta(days=1)).isoformat(),
    today.isoformat(),
]
with open(sys.argv[1], "w", encoding="utf-8") as output:
    output.writelines(json.dumps(pr) + "\n" for pr in prs)
PY
export MERGED_PR_FIXTURE="$merged_pr_fixture"
tick_gh_pr_rest_payload() {
  local pr_number="$1" pr_row='' fixture pr_sha pr_branch state=open merged_at='' merge_commit='' repo_owner="${GH_REPO:-${ZF_REPO:-example-maintainer/example-repo}}"
  repo_owner="${repo_owner%%/*}"
  for fixture in "$TF/handoff-pr-view.json" "$TF/handoff-lookup.json"; do
    [[ -f "$fixture" ]] || continue
    pr_row="$(command jq -c --argjson n "$pr_number" '[.[] | select(.number==$n)][0] // empty' "$fixture")" || return 1
    [[ -n "$pr_row" ]] && break
  done
  [[ ! -f "$TF/handoff-lookup-fail" || -n "$pr_row" ]] || return 1
  if [[ -z "$pr_row" ]]; then
    pr_sha="$(cat "$TF/pr-head-$pr_number" 2>/dev/null || printf '%040x' "$pr_number")"
    pr_branch="$(command jq -r --argjson n "$pr_number" '[.units[] | select(.pr==$n) | .branch // empty][0] // "fix/token-fixture"' "$TF/supervisor/autopi/units.json" 2>/dev/null || echo fix/token-fixture)"
    if [[ -f "$TF/closed-prs" ]] && grep -Fxq "$pr_number" "$TF/closed-prs"; then state=closed; fi
    if [[ -f "$TF/main-sha" && "$(cat "$TF/main-sha")" == "$pr_sha" ]]; then
      state=closed; merged_at='2026-10-29T00:00:00Z'; merge_commit="$pr_sha"
    fi
    command jq -cn --argjson n "$pr_number" --arg oid "$pr_sha" --arg branch "$pr_branch" --arg state "$state" --arg owner "$repo_owner" \
      --arg merged_at "$merged_at" --arg merge_commit "$merge_commit" \
      '{number:$n,state:$state,merged:($state == "closed" and $merged_at != ""),draft:false,head:{ref:$branch,sha:$oid},base:{ref:"main",repo:{owner:{login:$owner}}},user:{login:"factory-bot"},title:"fixture",body:"",labels:[],mergeable:null,
        merge_commit_sha:(if $merge_commit == "" then null else $merge_commit end),merged_at:(if $merged_at == "" then null else $merged_at end)}'
    return
  fi
  pr_sha="$(cat "$TF/pr-head-$pr_number" 2>/dev/null || printf '%040x' "$pr_number")"
  command jq -cn --argjson p "$pr_row" --argjson n "$pr_number" --arg sha "$pr_sha" --arg owner "$repo_owner" '
    $p as $p | {number:($p.number // $n),
      state:(if ($p.mergedAt // $p.merged_at // null) != null or $p.state == "MERGED" then "closed" else (($p.state // "OPEN") | ascii_downcase) end),
      draft:($p.draft // $p.isDraft // false), head:{ref:($p.head.ref // $p.headRefName // ""),sha:($p.head.sha // $p.headRefOid // $sha)},
      base:{ref:($p.base.ref // $p.baseRefName // "main"),sha:($p.base.sha // $p.baseRefOid // null),repo:{owner:{login:$owner}}},
      user:{login:($p.user.login // $p.author.login // "factory-bot")}, title:($p.title // ""), body:($p.body // ""),
      labels:($p.labels // []), mergeable:(if $p.mergeable == true or $p.mergeable == "MERGEABLE" then true elif $p.mergeable == false or $p.mergeable == "CONFLICTING" then false else null end),
      merge_commit_sha:($p.merge_commit_sha // $p.mergeCommit.oid // null),
      merged_at:($p.mergedAt // $p.merged_at // (if $p.state == "MERGED" then "2026-10-29T00:00:00Z" else null end))}'
}
cat > "$fixture/bin/gh" <<'SH'
#!/usr/bin/env bash
if [[ "$*" == 'api repos/example-maintainer/example-repo/deployments?environment=production&per_page=20' && -n "${DEPLOYMENT_FIXTURE:-}" ]]; then
  cat "$DEPLOYMENT_FIXTURE"
elif [[ "$*" == 'api repos/example-maintainer/example-repo/deployments/1/statuses' && -n "${DEPLOYMENT_FIXTURE:-}" ]]; then
  printf '%s\n' '[{"state":"success","created_at":"2026-10-24T00:00:00Z"}]'
elif [[ "$*" == 'api --paginate '*'/actions/runners?per_page=100'* ]]; then
  # 看板 60ba960cf 起按 runner 池展示 CI 现状：PR 池一个在线且忙，Mac 池一个离线
  printf '%s\n' '{"runners":[{"name":"cihost-ci-1","status":"online","busy":true,"labels":[{"name":"cihost-ci"}]},{"name":"zf-mac-2","status":"offline","busy":false,"labels":[{"name":"other"}]}]}'
elif [[ "$1 $2" == 'api search/issues' && "$*" == *'merged:>='* ]]; then
  cat "$MERGED_PR_FIXTURE"
elif [[ "$1 $2" == 'api search/issues' && "$*" == *'is:pr is:merged'* && "$*" == *'Refs #'* ]]; then
  if [[ -n "${MERGED_REFS_PR_FIXTURE:-}" ]]; then cat "$MERGED_REFS_PR_FIXTURE"; else printf '%s\n' '{"items":[]}'; fi
else
  echo '[]'
fi
SH
cat > "$fixture/bin/ssh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
chmod +x "$fixture/bin/gh" "$fixture/bin/ssh"
# A v2 cache has the same file stamps but the old cached-token total; it must be re-read.
python3 - "$fixture_sessions/$session_day/rollout-small-11111111-2222-3333-4444-555555555555.jsonl" \
  "$fixture_sessions/$session_day/rollout-mixed-99999999-aaaa-bbbb-cccc-dddddddddddd.jsonl" \
  "$fixture_supervisor/.cost_cache.json" <<'PY'
import json
import os
import sys

small_path, mixed_path, cache_path = sys.argv[1:]
files = {}
for session_path, usage in (
    (small_path, {
        "model": "gpt-6-luna", "models": ["gpt-6-luna"], "mixed_model": False,
        "in": 1000000, "cached": 1000000, "out": 2000000, "tokens_total": 5000000,
    }),
    (mixed_path, {
        "model": "mixed", "models": ["gpt-6-luna", "gpt-5.6-terra"], "mixed_model": True,
        "in": 2000000, "cached": 1000000, "out": 1000000, "tokens_total": 5000000,
    }),
):
    stat = os.stat(session_path)
    files[session_path] = {"mtime_ns": stat.st_mtime_ns, "size": stat.st_size, "usage": usage}
with open(cache_path, "w", encoding="utf-8") as output:
    json.dump({"version": 2, "files": files}, output)
PY
PATH="$fixture/bin:$PATH" python3 "$script_dir/gen_dashboard.py"
dashboard_data="$(sed 's/^window.DASH=//; s/;$//' "$A/dashboard.data.js")"
# 看板的 CI 现状与控制旋钮：没有 GitHub 数据时数值为空（显示"无数据"），不报错；旋钮列出当前值。
# 60ba960cf 起 CI 现状按 runner 池展示（wip_limit 与 ci_wip 旋钮已删，名额由 runner 算出）。
jq -e '(.ci_live.values | has("runners_online") and has("queued_runs") and has("wip_waiting"))
  and .ci_live.pools.PR == {"total":1,"online":1,"busy":1}
  and .ci_live.values.runners_online == 1
  and (.ci_live | has("wip_limit") | not)
  and ([.knobs[].key] | index("ci_wip") == null) and ([.knobs[] | select(.key == "focus_mode")][0].value == "release")' <<<"$dashboard_data" >/dev/null \
  || { echo "dashboard lacks the CI runner pools or control knobs: $(jq -c '{ci_live, knobs}' <<<"$dashboard_data")" >&2; exit 1; }
jq -e '.summary.focus_mode == "release"
  and .summary.real_daily_tokens == 16000000
  and .summary.tokens_per_merged == .summary.token_efficiency.fresh_tokens_per_merged
  and .totals.merged_today == [501,502]
  and .summary.dollars_per_merged > 0.90999 and .summary.dollars_per_merged < 0.91001
  and .cost.today.tokens == 16000000
  and .cost.today.dollars > 1.8199 and .cost.today.dollars < 1.8201
  and .cost.today.unestimated_sessions == 1
  and .cost.yesterday.tokens == 5000000
  and .cost.yesterday.dollars > 14.7999 and .cost.yesterday.dollars < 14.8001
  and .cost.yesterday.unestimated_sessions == 0
  and .cost.unestimated_sessions == 1
  and .cost.budget_tokens == 16000000 and .cost.budget_tokens_match == true
  and ([.cost.per_unit[] | select(.unit == "pr-resume")][0].dollars == 1.11)
  and ([.cost.top_sessions[] | select(.session_id == "11111111-2222-3333-4444-555555555555")][0]
       | .model == "gpt-6-luna" and .tokens == 4000000 and .dollars > 1.1099 and .dollars < 1.1101 and (.unpriced_model | not))
  and ([.cost.top_sessions[] | select(.session_id == "99999999-aaaa-bbbb-cccc-dddddddddddd")][0]
       | .model == "mixed" and .mixed_model and .tokens == 4000000 and .dollars == null and .unpriced_model)
  and ([.cost.by_model[] | select(.model == "mixed")][0]
       | .dollars == null and .unestimated_sessions == 1)
  and ([.cost.per_unit[] | select(.unit == "pr-mixed")][0]
       | .dollars == null and .unestimated_sessions == 1)
  and (.cost.pricing_note | contains("OpenAI API 标准文本 token 公价"))
  and (.cost.pricing_note | contains("1 个混合模型 session"))
  and ([.alerts_tail[] | select(contains("bottleneck"))] | length) == 1' \
  <<<"$dashboard_data" >/dev/null
jq -e '.version == 3
  and ([.files[].usage | select(.mixed_model == true)] | length) == 1
  and ([.files[] | select(.usage.tokens_total == 5000000)] | length) == 0' \
  "$fixture_supervisor/.cost_cache.json" >/dev/null

jq -e '.pricing["gpt-6-luna"] == {"in":0.1,"cached":0.01,"out":0.5}
  and .pricing["gpt-5.6-terra"] == {"in":2,"cached":0.2,"out":12}
  and .pricing.default == {"in":0.1,"cached":0.01,"out":0.5}
  and (.pricing_note | contains("不是 Codex/ChatGPT 订阅账单"))' "$template" >/dev/null

# Removing pricing config exercises the generator's built-in per-model and default rates.
cp "$A/config.json" "$fixture/config.with-pricing.json"
jq 'del(.pricing)' "$A/config.json" > "$A/config.without-pricing.json"
mv "$A/config.without-pricing.json" "$A/config.json"
PATH="$fixture/bin:$PATH" TZ=Etc/GMT+12 python3 "$script_dir/gen_dashboard.py"
dashboard_fallback="$(sed 's/^window.DASH=//; s/;$//' "$A/dashboard.data.js")"
jq -e '.cost.today.dollars > 1.8199 and .cost.today.dollars < 1.8201
  and .cost.yesterday.dollars > 14.7999 and .cost.yesterday.dollars < 14.8001
  and (.cost.pricing_note | contains("混合模型 session"))' \
  <<<"$dashboard_fallback" >/dev/null
mv "$fixture/config.with-pricing.json" "$A/config.json"

# 非缓存计费用量单独展示；日预算仍含全部 input + output，不重复加 cached。
# 看板不用 emoji（WSL Chrome 无彩色 emoji 字体，显示成方框）。
jq -e '.summary.billable_daily_tokens == .cost.today.billable and .cost.today.billable <= .cost.today.tokens' <<<"$dashboard_data" >/dev/null \
  || { echo 'not ok - scheduler.test.sh: billable daily tokens missing or above the cached total' >&2; exit 1; }
python3 - "$script_dir/dashboard.html" <<'PY'
import pathlib, re, sys
assert not re.search("[\U0001F300-\U0001FAFF\u2600-\u26FF\u2700-\u27BF]", pathlib.Path(sys.argv[1]).read_text()), "dashboard.html uses emoji glyphs"
PY
grep -Fq 'key:["landing"]' "$script_dir/dashboard.html" || { echo 'not ok - scheduler.test.sh: landing units have no pipeline column' >&2; exit 1; }
override_output="$fixture_supervisor/dashboard.override.js"
journey_deployment_fixture="$fixture/journey-deployments.json"
printf '[{"id":1,"sha":"0000000000000000000000000000000000000001","payload":{}}]\n' > "$journey_deployment_fixture"
MAC_AUTOPILOT_DASHBOARD_OUTPUT="$override_output" PATH="$fixture/bin:$PATH" TZ=Etc/GMT+12 python3 "$script_dir/gen_dashboard.py"
[[ -s "$override_output" ]] || { echo 'not ok - scheduler.test.sh: dashboard output override was ignored' >&2; exit 1; }
# 工作单旅程：时间按干活 / 等合并 / 等主管拆分，合并后未进生产的是"待发布"
cp "$A/units.json" "$fixture/units.saved.json"
cat > "$A/units.json" <<'JSON'
{"units":[{"id":"pr-j","pr":1,"stage":"merged","merge_sha":"0000000000000000000000000000000000000001","history":[
  {"stage":"review","at":"2020-01-01T00:00:00Z"},{"stage":"review-approve","at":"2020-01-01T01:00:00Z"},
  {"stage":"supervisor-escalated","at":"2020-01-01T03:00:00Z"},{"ev":"supervisor-requeue","at":"2020-01-01T04:00:00Z"},
  {"stage":"merged","at":"2020-01-01T05:00:00Z"}]},
 {"id":"pr-k","stage":"closed","history":[]}]}
JSON
DEPLOYMENT_FIXTURE="$journey_deployment_fixture" MAC_AUTOPILOT_DASHBOARD_OUTPUT="$override_output" PATH="$fixture/bin:$PATH" python3 "$script_dir/gen_dashboard.py"
sed 's/^window.DASH=//; s/;$//' "$override_output" | jq -e '(.units[0].journey | .status == "awaiting-release" and .age_min == 300 and .split_min == {work:120, ready:120, supervisor:60} and .rounds == 0) and .units[1].journey.status == "closed"' >/dev/null \
  || { echo 'not ok - scheduler.test.sh: unit journey split/status wrong' >&2; exit 1; }
# 上线按改动碰到的镜像判：example 改动在 example 镜像发布前不算上线，哪怕别的镜像已发布到更新的提交
rel="$fixture/rel-repo"; mkdir -p "$rel/packages/example-pack/src" "$rel/packages/example-admin/src"
git -C "$rel" init -q && git -C "$rel" config user.email t@t && git -C "$rel" config user.name t
echo 0 > "$rel/README"; git -C "$rel" add -A; git -C "$rel" commit -qm base; rel_base="$(git -C "$rel" rev-parse HEAD)"
echo 1 > "$rel/packages/example-pack/src/a.ts"; git -C "$rel" add -A; git -C "$rel" commit -qm example; rel_example="$(git -C "$rel" rev-parse HEAD)"
echo 2 > "$rel/packages/example-admin/src/b.ts"; git -C "$rel" add -A; git -C "$rel" commit -qm admin; rel_admin="$(git -C "$rel" rev-parse HEAD)"
# The dashboard resolves release status through the authoritative image selector.
# Keep its boundary isolated while exercising real commit ancestry and replica evidence.
mkdir -p "$rel/scripts" "$rel/engine"
cat > "$rel/scripts/production-image-contract.json" <<'JSON'
{"images":[{"name":"example-pack"},{"name":"example-admin"}]}
JSON
cat > "$rel/engine/changed-images.mjs" <<JS
const images = {
  "$rel_example": ["example-pack"],
  "$rel_admin": ["example-admin"],
};
const touched = images[process.argv[3]];
if (process.argv.length !== 4 || !touched) process.exit(1);
process.stdout.write(touched.join("\\n") + "\\n");
JS
cat > "$fixture/bin/ssh" <<SH
#!/usr/bin/env bash
echo "reg/example-pack:live /srv/app/releases/main-${rel_base:0:12}/compose.yml"
echo "reg/example-admin:live /srv/app/releases/main-${rel_admin:0:12}/compose.yml"
SH
deployment_fixture="$fixture/deployments.json"
printf '[]\n' > "$deployment_fixture"
cat > "$A/units.json" <<JSON
{"units":[{"id":"pr-example","pr":2,"stage":"merged","merge_sha":"$rel_example","history":[]},
 {"id":"pr-admin","pr":3,"stage":"merged","merge_sha":"$rel_admin","history":[]},
 {"id":"pr-wait","pr":4,"stage":"blocked-external","blocked_on":9,"history":[]},{"id":"pr-sup","pr":5,"stage":"supervisor-review","history":[]}]}
JSON
DEPLOYMENT_FIXTURE="$deployment_fixture" MAC_AUTOPILOT_ROOT="$rel" MAC_AUTOPILOT_DASHBOARD_OUTPUT="$override_output" PATH="$fixture/bin:$PATH" python3 "$script_dir/gen_dashboard.py"
sed 's/^window.DASH=//; s/;$//' "$override_output" | jq -e '([.units[] | select(.stage == "merged") | .journey.status] == ["release-unknown","release-unknown"]) and .front.release.prod_sha == null' >/dev/null \
  || { echo "not ok - scheduler.test.sh: unreadable deployment state was not unknown ($(sed 's/^window.DASH=//; s/;$//' "$override_output" | jq -c '{units: [.units[] | select(.stage == "merged") | .journey.status], prod_sha: .front.release.prod_sha}'))" >&2; exit 1; }
cat > "$deployment_fixture" <<JSON
[{"id":1,"sha":"$rel_admin","payload":{"images":{"example-pack":"sha256:example","example-admin":"sha256:admin"},"image_shas":{"example-pack":"$rel_base","example-admin":"$rel_admin"}}}]
JSON
DEPLOYMENT_FIXTURE="$deployment_fixture" MAC_AUTOPILOT_ROOT="$rel" MAC_AUTOPILOT_DASHBOARD_OUTPUT="$override_output" PATH="$fixture/bin:$PATH" python3 "$script_dir/gen_dashboard.py"
sed 's/^window.DASH=//; s/;$//' "$override_output" | jq -e '([.units[] | {(.id): .journey.status}] | add) == {"pr-example":"awaiting-release","pr-admin":"released","pr-wait":"blocked","pr-sup":"waiting"}' >/dev/null \
  || { echo "not ok - scheduler.test.sh: release status ignores the touched image ($(sed 's/^window.DASH=//; s/;$//' "$override_output" | jq -c '[.units[] | {(.id): .journey.status}]'))" >&2; exit 1; }
printf '#!/usr/bin/env bash\nexit 0\n' > "$fixture/bin/ssh"
mv "$fixture/units.saved.json" "$A/units.json"
grep -Fq '(u.journey||{}).status)).length' "$script_dir/dashboard.html" || { echo 'not ok - scheduler.test.sh: in-flight card counts closed/done units' >&2; exit 1; }

[[ "$(grep -h '${INTEGRATION_RULE}' "$script_dir/scheduler.sh" "$script_dir"/scheduler.d/*.sh | wc -l)" -ge 2 ]] || { echo 'not ok - scheduler.test.sh: repair/implement prompts lack the local integration-test rule' >&2; exit 1; }
grep -Fq 'INTEGRATION_RULE="涉及集成测试（*.integration.test.*、tests/integration/ 或迁移）时也不在本机或测试 runner 执行，交给 PR CI 验证。"' "$script_dir/scheduler.sh" \
  || { echo 'not ok - scheduler.test.sh: integration rule must send tests to PR CI' >&2; exit 1; }
# 优化类 ticket 先核实前提（#4370）：两条车道的 implement prompt 都带测量规则。
[[ "$(grep -h 'OPT_PREMISE_RULE}' "$script_dir/scheduler.sh" "$script_dir"/scheduler.d/*.sh | wc -l)" -ge 2 ]] || { echo 'not ok - scheduler.test.sh: implement prompts lack the optimization-premise rule' >&2; exit 1; }
[[ "$(grep -h 'BLAST_RADIUS_RULE}' "$script_dir"/scheduler.d/*.sh | wc -l)" -ge 2 ]] && grep -A2 '^BLAST_RADIUS_RULE=' "$script_dir/scheduler.sh" | grep -q 'pstack_skill_md blast-radius' || { echo 'not ok - scheduler.test.sh: implement prompts lack the blast-radius rule' >&2; exit 1; }
grep -A3 "^OPT_PREMISE_RULE=" "$script_dir/scheduler.sh" | grep -q "测量窗口从被测机制最后一次改动之后开始" \
  || { echo 'not ok - scheduler.test.sh: the optimization-premise rule must bound the measurement window by the mechanism last change' >&2; exit 1; }
# Exercise the actual tick with external commands isolated from GitHub, git and Codex.
# Fake commands cover only the fixture repository; unexpected external calls fail.
export TZ=UTC SESSION_TZ=UTC
TODAY="$(date -u +%Y-%m-%d)"
session_day="${TODAY//-//}"
tick_gh_unstubbed() { printf 'fixture reached real gh: %s\n' "$*" >> "$TF/unstubbed-gh"; }
tick_gh_empty_api_re='^(repos/[^/]+/[^/]+($|/(actions/|branches/|compare/|commits/|deployments|git/|issues([/?]|$)|labels($|\?)|pulls([/?]|$)|statuses/))|user$)'
export tick_gh_empty_api_re
tick_gh() {
  printf 'gh %s\n' "$*" >> "$TF/calls"
  if [[ "${SCHED_TEST_UNSTUBBED_GH_CALL:-}" == "${1:-} ${2:-}" ]]; then tick_gh_unstubbed "$@"; return 127; fi
  if [[ "${1:-}" == api && ( "${2:-}" == 'repos/{owner}/{repo}/pulls/'* || "${2:-}" == 'repos/example-maintainer/example-repo/pulls/'* ) ]]; then
    local pr_number="${2##*/pulls/}"
    [[ "$pr_number" =~ ^[1-9][0-9]*$ ]] && { tick_gh_pr_rest_payload "$pr_number"; return $?; }
  fi
  case "$1 $2" in
    'api rate_limit') command jq -cn --argjson reset "$(($(date +%s) + 3600))" \
      '{resources:{graphql:{used:100,remaining:4900,reset:$reset},core:{used:0,remaining:5000,reset:$reset}}}' ;;
    # #4725 条件请求包装（gh_api_cached）发出的 `gh api -i [-H …] …`：剥掉 -i/-H 后按原样
    # 递归分发到下面的既有分支（会多记一行去掉 -i 的调用），再用 200 + ETag 头信封包一层。
    'api -i')
      local rest=() skip_next=0 arg body
      for arg in "$@"; do
        (( skip_next )) && { skip_next=0; continue; }
        case "$arg" in
          -i) ;;
          -H) skip_next=1 ;;
          *) rest+=("$arg") ;;
        esac
      done
      body="$(tick_gh "${rest[@]}")" || return $?
      printf 'HTTP/2.0 200 OK\nEtag: "stub"\n\n%s\n' "$body"
      return 0 ;;
    # 轻量 census 后的检查行：按 head SHA 读 check-runs。优先用 pr-census.json 里该 head 的 statusCheckRollup
    # （fixture 原样保留）；真实 head（夹具仓库的 git SHA，记录在 pr-head-<n>）按文件反查 PR 号；%040x 的
    # head 本身就是 PR 号；main 的两个 run head 由 main-check-runs.json 回答（原 api * 分支的行为）。
    'api repos/{owner}/{repo}/commits/'*'/check-runs'*)
      local cr_sha="$2" cr_jq="" cr_prev="" cr_rows cr_n cr_f
      cr_sha="${cr_sha#*commits/}"; cr_sha="${cr_sha%%/*}"
      for arg in "$@"; do [[ "$cr_prev" == --jq ]] && cr_jq="$arg"; cr_prev="$arg"; done
      if [[ -f "$TF/pr-census.json" ]] && command jq -e --arg sha "$cr_sha" 'any(.[]; .headRefOid == $sha and ((.statusCheckRollup // []) | length > 0))' "$TF/pr-census.json" >/dev/null 2>&1; then
        cr_rows="$(command jq -c --arg sha "$cr_sha" '[.[] | select(.headRefOid == $sha)][0].statusCheckRollup' "$TF/pr-census.json")"
        command jq -c '{total_count: length, check_runs: map({name: (.name // ""), details_url: (.detailsUrl // ""), started_at: (.startedAt // null),
            status: ((.status // "completed") | ascii_downcase), conclusion: (if (.conclusion // null) == null then null else (.conclusion | ascii_downcase) end)})}' <<<"$cr_rows" | command jq -r "${cr_jq:-.}"
      elif [[ -f "$TF/main-check-runs.json" ]]; then
        command jq -r "${cr_jq:-.}" < "$TF/main-check-runs.json"
      else
        cr_n=""
        for cr_f in "$TF"/pr-head-*; do
          [[ -f "$cr_f" && "$(cat "$cr_f" 2>/dev/null)" == "$cr_sha" ]] || continue
          cr_n="${cr_f##*-}"; break
        done
        [[ "$cr_n" =~ ^[0-9]+$ ]] || cr_n="$(printf '%d' "0x$cr_sha" 2>/dev/null)" || cr_n=""
        cr_rows='[]'
        [[ "$cr_n" =~ ^[0-9]+$ ]] && cr_rows="$(tick_gh pr checks "$cr_n" --json name,bucket,link 2>/dev/null || printf '[]')"
        command jq -c '{total_count: length, check_runs: map({name: .name, details_url: (.link // ""), started_at: (.started_at // null),
            status: (if .bucket == "pending" then "in_progress" else "completed" end),
            conclusion: ({pass: "success", fail: "failure", skipping: "skipped", cancel: "cancelled"}[.bucket] // null)})}' <<<"$cr_rows" | command jq -r "${cr_jq:-.}"
      fi
      ;;
    'run list')
      if [[ -f "$TF/ci-admission-runs.json" && "$*" == *'--limit 300 --json databaseId,status,event,headBranch,headSha,workflowName'* ]]; then
        cat "$TF/ci-admission-runs.json"
        return 0
      fi
      if [[ "$*" == *'--jq'* ]]; then
        [[ "$*" == *'.[0].databaseId'* ]] && echo 701
        return 0
      fi
      local sha="" previous="" arg n
      for arg in "$@"; do [[ "$previous" == --commit ]] && sha="$arg"; previous="$arg"; done
      if [[ "$*" == *'--workflow'* && -z "$sha" ]]; then
        if [[ "$*" == *'Pipeline suites'* && -f "$TF/main-suites.json" ]]; then
          cat "$TF/main-suites.json"
          return 0
        fi
        # The per-tick listing of main's runs: the fixture run attached to the main tip and to every merge commit a PR number maps to.
        local -a shas=("$(cat "$TF/main-sha")")
        for n in $(seq 1 300); do shas+=("$(printf '%040x' "$n")"); done
        command jq -n --slurpfile r "$TF/run.json" '[$ARGS.positional[] as $s | $r[0] + {headSha:$s}]' --args "${shas[@]}"
        return
      fi
      [[ -n "$sha" ]] || { echo '[]'; return; }
      command jq --arg sha "$sha" '[. + {headSha:$sha}]' "$TF/run.json"
      ;;
    'run view') [[ ! -f "$TF/log-unavailable" ]] || return 1; cat "$TF/failed.log" ;;
    'run rerun') echo "rerun $3" >> "$TF/actions"; [[ ! -f "$TF/rerun-unconfirmed" ]] ;;
    'issue list') [[ "$*" == *'--label on-hold'* ]] && echo '[]' || { tick_gh_unstubbed "$@"; return 127; } ;;
    'issue view')
      if [[ "$*" == *'--json comments'* ]]; then
        printf '%s\n' '{"comments":[]}'
        return 0
      fi
      if [[ "$*" == *'--json number,body,state,labels'* ]]; then
        command jq -cn --argjson number "$3" \
          '{number:$number,body:"Affected files: engine/eval/decision-stages.sh",state:"OPEN",labels:[{name:"ready-for-agent"}]}'
        return 0
      fi
      if [[ "$*" == *'--json state'* ]]; then
        [[ -f "$TF/issues/$3.json" ]] || { echo "missing issue fixture #$3" >&2; return 97; }
        command jq -r '.state // empty' "$TF/issues/$3.json"
        return 0
      fi
      if [[ -f "$TF/size-recut-mode" && "$*" == *'--json number,labels'* ]]; then
        command jq -cn --argjson n "$3" '{number:$n,labels:[{name:"ready-for-agent"}]}'
        return 0
      fi
      if [[ "$*" == *'--json number,title,state,labels'* || "$*" == *'--json number,title,body,state,labels'* ]]; then
        if [[ -f "$TF/issues/$3.json" ]]; then
          cat "$TF/issues/$3.json"
        elif [[ -f "$TF/intake-issue.json" ]]; then
          command jq '.state = (.state // "OPEN")' "$TF/intake-issue.json"
        else
          echo "missing issue fixture #$3" >&2
          return 97
        fi
        return 0
      fi
      if [[ -f "$TF/intake-issue.json" && ( "$*" == *'--json state,title,body'* || "$*" == *'--json number,title,body'* ) ]]; then
        command jq '.state = (.state // "OPEN")' "$TF/intake-issue.json"
        return 0
      fi
      [[ "$*" == *'--json labels -q .labels[].name'* ]] || {
        echo "unexpected gh call: $*" >&2
        return 97
      }
      [[ ! -f "$TF/size-recut-mode" ]] || echo ready-for-agent
      return 0
      ;;
    'pr checks')
      if [[ -f "$TF/pipeline-ci-adoption" ]]; then
        local started_at adopt_epoch
        adopt_epoch="$(command date -u -d "$(command jq -r '.units[0].ci_adopt_at' "$TF/supervisor/autopi/units.json")" +%s)"
        case "$(cat "$TF/pipeline-ci-adoption")" in
          old) started_at="$(command date -u -d "@$((adopt_epoch - 60))" +%Y-%m-%dT%H:%M:%SZ)" ;;
          fresh) started_at="$(command date -u -d "@$((adopt_epoch + 60))" +%Y-%m-%dT%H:%M:%SZ)" ;;
          *) echo "unexpected adoption phase: $(cat "$TF/pipeline-ci-adoption")" >&2; return 97 ;;
        esac
        command jq -cn --arg started_at "$started_at" '[
          {name:"Enforce branch delivery policy",bucket:"pass",started_at:$started_at},
          {name:"Required CI gates",bucket:"pass",started_at:$started_at},
          {name:"Required contract gates",bucket:"pass",started_at:$started_at},
          {name:"Example pack PR gate",bucket:"pass",started_at:$started_at},
          {name:"Touched packages PR gate",bucket:"pass",started_at:$started_at},
          {name:"Repo-path regression PR gate",bucket:"pass",started_at:$started_at}
        ]'
        return
      fi
      local check_name=ci
      if [[ -f "$TF/pipeline-prs" ]] && command grep -Fxq "$3" "$TF/pipeline-prs"; then check_name='Pipeline suites'; fi
      if [[ "$3" -gt "$(cat "$TF/dead-through")" ]]; then
        printf '[{"name":"%s","bucket":"pass"}]\n' "$check_name"
      else
        printf '[{"name":"%s","bucket":"pending"}]\n' "$check_name"
      fi ;;
    'pr merge')
      # Real-head fixtures (rule-lane) keep main on a commit the real rule git knows;
      # printf SHAs stay for fixtures that never run real git against main.
      if [[ -f "$TF/pr-head-$3" ]]; then cat "$TF/pr-head-$3" > "$TF/main-sha"; else printf '%040x\n' "$3" > "$TF/main-sha"; fi
      echo "merge $3" >> "$TF/actions" ;;
    'pr edit') echo "pr edit ${*:3}" >> "$TF/actions" ;;
    'issue comment')
      local -a recorded=()
      local body_file
      while (($#)); do
        if [[ "$1" == --body-file ]]; then
          body_file="$2"
          shift 2
          recorded+=(--body "$(cat "$body_file")")
        else
          recorded+=("$1")
          shift
        fi
      done
      printf '%s\n' "${recorded[*]}" >> "$TF/actions"
      ;;
    'issue edit')
      if [[ -f "$TF/fail-issue-edit" && "$3" == "$(cat "$TF/fail-issue-edit")" ]]; then
        echo "issue edit failed for #$3" >&2
        return 1
      fi
      echo "$1 $2 ${*:3}" >> "$TF/actions" ;;
    'pr comment')
      echo "$1 $2 ${*:3}" >> "$TF/actions"
      [[ ! -f "$TF/fail-pr-comment" || "$3" != "$(cat "$TF/fail-pr-comment")" ]] ;;
    'issue close'|'pr close'|'pr ready') echo "$1 $2 ${*:3}" >> "$TF/actions" ;;
    'pr view')
      case "$*" in
        *'--json number,headRefName,title,body,state'*)
          local view_fixture="$TF/handoff-lookup.json" fixture_branch
          [[ ! -f "$TF/handoff-pr-view.json" ]] || view_fixture="$TF/handoff-pr-view.json"
          if [[ -f "$view_fixture" ]]; then
            command jq -ce --argjson n "$3" '.[] | select(.number==$n) | .state = (.state // "OPEN") | if has("labels") then . else . + {labels:[]} end' "$view_fixture"
          elif [[ -f "$TF/handoff-lookup-fail" ]]; then
            return 1
          else
            fixture_branch="$(command jq -r --argjson n "$3" '[.units[] | select(.pr==$n) | .branch // empty][0] // empty' "$TF/supervisor/autopi/units.json")"
            [[ -n "$fixture_branch" || ! -f "$TF/agent-home/state/$3.json" ]] || fixture_branch="$(command jq -r '.scheduler_handoff.open_branch // empty' "$TF/agent-home/state/$3.json")"
            command jq -cn --argjson n "$3" --arg branch "${fixture_branch:-agent/issue-$3}" '{number:$n,headRefName:$branch,title:"fixture",body:"",state:"OPEN",labels:[]}'
          fi ;;
        *files*) printf 'packages/fixture/src/index.ts\n' ;;
        *mergeCommit*)
          if [[ -f "$TF/no-merge-sha" ]]; then echo ''
          elif [[ -f "$TF/pr-head-$3" ]]; then cat "$TF/pr-head-$3"
          else printf '%040x\n' "$3"; fi ;;
        *headRefOid*)
          if [[ -f "$TF/pr-head-$3" ]]; then cat "$TF/pr-head-$3"
          elif [[ -f "$TF/eval-pr" && "$3" == "$(cat "$TF/eval-pr")" ]]; then cat "$TF/eval-pr-head"
          else printf '%040x\n' "$3"; fi ;;
        *mergedAt*) echo '2026-10-17T00:00:00Z' ;;
        *state*) if [[ -f "$TF/closed-prs" ]] && grep -Fxq "$3" "$TF/closed-prs"; then echo CLOSED; else echo OPEN; fi ;;
        *headRefName*) echo fix/token-fixture ;;
        *baseRefName*) echo main ;;
      esac ;;
    'pr list')
      if [[ "$*" == *'--json number,body,author'* ]]; then
        if [[ -f "$TF/teammate-pr-census.json" ]]; then cat "$TF/teammate-pr-census.json"; else echo '[]'; fi
        return 0
      fi
      # The tick census is the open-PR census (948e839b2), so a failing handoff lookup fails that listing too.
      if [[ -f "$TF/handoff-lookup-fail" && "$*" == *'--json number,headRefOid,headRefName,baseRefName,isDraft'* ]]; then return 1; fi
      if [[ -f "$TF/handoff-lookup-fail" && "$*" == *'--json number,headRefName,title,body'* ]]; then return 1; fi
      if [[ -f "$TF/aged-prs.json" && "$*" == *'--json number,headRefOid,headRefName,baseRefName,isDraft,title,body,labels,mergeable,createdAt,updatedAt'* ]]; then
        if [[ -f "$TF/handoff-lookup.json" ]]; then
          command jq -c --slurpfile RU "$TF/handoff-lookup.json" 'map(. as $r | . + (([$RU[0][] | select(.number == $r.number)][0] // {}) | {title,body,labels} | with_entries(select(.value != null))))' "$TF/aged-prs.json"
        else cat "$TF/aged-prs.json"; fi
        return
      fi
      if [[ -f "$TF/handoff-lookup.json" && "$*" == *'--json number,headRefName,title,body'* ]]; then
        if [[ "$*" == *'--head '* ]]; then
          command jq -c '[.[] | select(.headRefName=="agent/issue-779") | if has("labels") then . else . + {labels:[]} end]' "$TF/handoff-lookup.json"
        else
          command jq -c 'map(if has("labels") then . else . + {labels:[]} end)' "$TF/handoff-lookup.json"
        fi
        return
      fi
      if [[ -f "$TF/pr-census.json" && "$*" == *'--json number,headRefOid,headRefName,baseRefName,isDraft'* ]]; then
        # The census carries the PR body (the handoff finds a PR through its "Refs #N" line); take it from the lookup fixture when the row has none.
        if [[ -f "$TF/handoff-lookup.json" ]]; then
          command jq -c --slurpfile RU "$TF/handoff-lookup.json" 'map(. as $r | . + {body: ($r.body // (first($RU[0][] | select(.number == $r.number) | .body) // ""))})' "$TF/pr-census.json"
        else cat "$TF/pr-census.json"; fi
        return
      fi
      if [[ -f "$TF/busy-pr" && "$*" == *'--json headRefName,title,body'* ]]; then
        cat "$TF/busy-pr"
        return
      fi
      if [[ "$*" == *'--json number,headRefOid,headRefName,baseRefName,isDraft'* ]]; then
        # The light census: heads come from the `pr view` fixture; check rows now arrive per head SHA via the
        # check-runs branch below (the per-PR `pr checks` fixture feeds it).
        local query="." rows='[]' n c previous="" arg
        for arg in "$@"; do [[ "$previous" == --jq ]] && query="$arg"; previous="$arg"; done
        for n in $(command jq -r '.units[] | select(.stage == "ready-to-merge" and .pr != null) | .pr' "$TF/supervisor/autopi/units.json"); do
          c="$(tick_gh pr checks "$n" --json name,bucket,link)"
          rows="$(command jq -c --argjson n "$n" --arg head "$(tick_gh pr view "$n" --json headRefOid --jq .headRefOid)" --argjson c "${c:-[]}" 'if any(.[]; .number == $n) then . else . + [{number: $n, headRefOid: $head, isDraft: false, title: "", labels: [], statusCheckRollup: ($c | map({__typename: "CheckRun", name: .name, detailsUrl: (.link // ""), startedAt: (.started_at // null), status: (if .bucket == "pending" then "IN_PROGRESS" else "COMPLETED" end), conclusion: ({pass: "SUCCESS", fail: "FAILURE", skipping: "SKIPPED", cancel: "CANCELLED"}[.bucket] // null)}))}] end' <<<"$rows")"
        done
        # handoff 夹具的 open PR 也在 census 里（948e839b2 起 handoff 复用 tick census），但只补
        # 没有检查行的 PR，不覆盖 ready-to-merge 单元的 checks。
        if [[ -f "$TF/handoff-lookup.json" ]]; then
          rows="$(command jq -c --slurpfile RU "$TF/handoff-lookup.json" '
            . as $rows
            | ($rows | map(. as $r | . + (([$RU[0][] | select(.number == $r.number)][0] // {}) | {headRefName, title, body} | with_entries(select(.value != null)))))
              + [$RU[0][] | select(.number as $n | ($rows | map(.number) | index($n)) == null)
                   | {number, headRefName, title: (.title // ""), body: (.body // ""), headRefOid: null, isDraft: false, labels: (.labels // []), statusCheckRollup: []}]' <<<"$rows")"
        fi
        command jq -cr "$query" <<<"$rows"
      else
        echo '[]'
      fi ;;
    'label list') printf '%s\n' needs-triage needs-info ready-for-agent ready-for-human needs-owner checks-blocked duplicate finish-first wontfix needs-advisor needs-recut awaiting-release awaiting-pipeline-sync awaiting-pipeline-health released concluded ;;
    'label create') return 0 ;;
    'api repos/example-maintainer/example-repo/issues/'*'/sub_issues?per_page=100')
      issue_number="${2#repos/example-maintainer/example-repo/issues/}"
      issue_number="${issue_number%%/*}"
      [[ -f "$TF/sub-issues-$issue_number.json" ]] || { echo "missing sub-issue fixture #$issue_number" >&2; return 97; }
      cat "$TF/sub-issues-$issue_number.json"
      ;;
    'api repos/{owner}/{repo}/pulls?state=open&per_page=100'|'api repos/example-maintainer/example-repo/pulls?state=open&per_page=100')
      local pr_rows
      pr_rows="$(tick_gh pr list --state open --limit 300 --json number,headRefOid,headRefName,baseRefName,isDraft,title,body,labels,mergeable,createdAt,updatedAt)" || return $?
      command jq -c '[.[] | {number, state:"open", draft:(.isDraft // false), head:{ref:.headRefName,sha:.headRefOid}, base:{ref:.baseRefName}, title, body,
        labels:(.labels // []), mergeable:(if .mergeable == true or .mergeable == "MERGEABLE" then true elif .mergeable == false or .mergeable == "CONFLICTING" then false else null end),
        created_at:.createdAt, updated_at:.updatedAt}]' <<<"$pr_rows"
      ;;
    'api graphql')
      if [[ "$*" == *'i9901:'* ]]; then
        if [[ -f "$TF/dependency-closed" ]]; then printf '9901\tCLOSED\tbug\n'; else printf '9901\tOPEN\tbug\n'; fi
      elif [[ "$*" == *'REOPENED_EVENT'* ]]; then
        cat "$TF/reopen-events.json" 2>/dev/null || echo '{}'
      elif [[ "$*" == *'labels(first: 100)'* && "$*" == *'blockedBy(first: 50)'* ]]; then
        local pred_n pred_resp='{}'
        for pred_n in $(grep -oE 'issue\(number: [0-9]+\)' <<<"$*" | grep -oE '[0-9]+'); do
          [[ -f "$TF/issues/$pred_n.json" ]] || continue
          pred_resp="$(command jq -c --argjson r "$pred_resp" '$r + {("i" + (.number | tostring)): {number, title, body: (.body // ""), state: (.state // "OPEN"), labels: {nodes: (.labels // [])}, blockedBy: (.blockedBy // {nodes:[]})}}' "$TF/issues/$pred_n.json")"
        done
        command jq -cn --argjson r "$pred_resp" '{data: {repository: $r}}'
      elif [[ "$*" == *'blockedBy(first: 50)'* ]]; then
        local context_n context_result='{}' context_source="$TF/intake-issues.json" context_with_subissues=false
        [[ "$*" != *'subIssues(first: 100)'* ]] || context_with_subissues=true
        [[ -f "$TF/intake-issue.json" ]] && context_source="$TF/intake-issue.json"
        [[ -f "$TF/intake-issue-context.json" ]] && context_source="$TF/intake-issue-context.json"
        while IFS=' ' read -r context_alias context_n; do
          [[ "$context_n" =~ ^[1-9][0-9]*$ ]] || continue
          context_result="$(command jq -c --argjson result "$context_result" --argjson n "$context_n" --argjson with_subissues "$context_with_subissues" '
            (if type == "array" then . else [.] end) as $issues
            | reduce $issues[] as $issue ($result; if $issue.number == $n then . + {
                ("i" + ($n | tostring)): ({number:$n,blockedBy:($issue.blockedBy // {nodes:[]})}
                  + (if $with_subissues then {subIssues:($issue.subIssues // {totalCount:0,nodes:[]}),
                      subIssuesSummary:($issue.subIssuesSummary // {total:0,completed:0})} else {} end))
              } else . end)' "$context_source")" || return 1
        done < <(grep -oE 'i[0-9]+: issue\(number: [0-9]+\)' <<<"$*" | sed -E 's/^i([0-9]+): issue\(number: ([0-9]+)\)$/\1 \2/')
        command jq -cn --argjson result "$context_result" '{data:{repository:$result}}'
      elif [[ "$*" == *'assignees(first: 100)'* ]]; then
        local claim_n claim_result='{}'
        while IFS= read -r claim_n; do
          [[ "$claim_n" =~ ^[1-9][0-9]*$ ]] || continue
          if [[ -f "$TF/issues/$claim_n.json" ]]; then
            claim_result="$(command jq -c --argjson result "$claim_result" --argjson n "$claim_n" '
              . as $issue | $result + {("i" + ($n | tostring)):{number:$n,state:($issue.state // "OPEN"),
                assignees:{nodes:($issue.assignees // [])},labels:{nodes:($issue.labels // [])}}}' "$TF/issues/$claim_n.json")" || return 1
          else
            claim_result="$(command jq -cn --argjson result "$claim_result" --argjson n "$claim_n" \
              '$result + {("i" + ($n | tostring)):{number:$n,state:"OPEN",assignees:{nodes:[]},labels:{nodes:[]}}}')" || return 1
          fi
        done < <(grep -oE 'issue\(number: [0-9]+\)' <<<"$*" | grep -oE '[0-9]+')
        command jq -cn --argjson result "$claim_result" \
          '$result | to_entries | map({key:(.key[1:]),value:{number:.value.number,state:.value.state,
            assignees:[.value.assignees.nodes[]?.login],labels:[.value.labels.nodes[]?.name]}}) | from_entries'
      elif [[ "$*" == *'labels(first: 100)'* ]]; then
        # predecessor_candidates batches the blocking issues into one GraphQL call; answer from the issue fixtures.
        local pred_n pred_resp='{}'
        for pred_n in $(grep -oE 'issue\(number: [0-9]+\)' <<<"$*" | grep -oE '[0-9]+'); do
          [[ -f "$TF/issues/$pred_n.json" ]] || continue
          pred_resp="$(command jq -c --argjson r "$pred_resp" '$r + {("i" + (.number | tostring)): {number, title, body: (.body // ""), state: (.state // "OPEN"), labels: {nodes: (.labels // [])}}}' "$TF/issues/$pred_n.json")"
        done
        if [[ "$*" == *'--jq .data.repository | to_entries'* ]]; then
          command jq -cn --argjson r "$pred_resp" '$r | to_entries | map({key:(.key[1:]),value:{state:.value.state,labels:[.value.labels.nodes[]?.name]}}) | from_entries'
        else
          command jq -cn --argjson r "$pred_resp" '{data: {repository: $r}}'
        fi
      else
        echo '{}'
      fi ;;
    'api search/issues')
      [[ "$*" == *'is:merged'* && "$*" == *'Refs #'* ]] || { echo "unexpected gh search: $*" >&2; return 97; }
      printf '%s\n' '{"items":[]}' ;;
    'api '*)
      if [[ "$1 $2" == 'api search/issues' && "$*" == *'is:pr is:merged'* && "$*" == *'Refs #'* ]]; then
        if [[ -n "${MERGED_REFS_PR_FIXTURE:-}" ]]; then cat "$MERGED_REFS_PR_FIXTURE"; else printf '%s\n' '{"items":[]}'; fi
      elif [[ "${2:-}" == repos/example-maintainer/example-repo/issues\?* ]]; then
        local issues_file="$TF/intake-issues.json" issues_label='' issues_page=1 issues_url="$2"
        [[ -f "$TF/intake-issue.json" ]] && issues_file="$TF/intake-issue.json"
        [[ "$issues_url" == *'labels='* ]] && issues_label="${issues_url#*labels=}" && issues_label="${issues_label%%&*}"
        [[ "$issues_url" =~ (^|\&)page=([0-9]+) ]] && issues_page="${BASH_REMATCH[2]}"
        if [[ -f "$issues_file" ]]; then
          command jq -c --arg label "$issues_label" --argjson page "$issues_page" '
            (if type == "array" then . else [.] end)
            | map(select(($label == "") or any(.labels[]?; .name == $label)))
            | .[((($page - 1) * 100)):($page * 100)]
            | map({number,title,body:(.body // ""),state:((.state // "OPEN") | ascii_downcase),
                created_at:(.createdAt // .created_at // "2026-01-01T00:00:00Z"),
                updated_at:(.updatedAt // .updated_at // "2026-01-01T00:00:00Z"),labels:(.labels // []),
                user:{login:(.author.login // .user.login // "fixture")}})
          ' "$issues_file"
        else
          echo '[]'
        fi
      elif [[ "${2:-}" =~ ^repos/example-maintainer/example-repo/issues/([0-9]+)$ ]]; then test_issue_rest_payload "$TF" "${BASH_REMATCH[1]}"
      elif [[ "$*" == *'/commits/'*'/check-runs?per_page=100'* && -f "$TF/main-check-runs.json" ]]; then
        cat "$TF/main-check-runs.json"
      elif [[ "$*" == *'actions/runners?per_page=100'* ]]; then
        # PR CI 名额按在线 PR runner 算（60ba960cf）；无夹具时默认一个在线 PR runner
        if [[ -f "$TF/ci-runners.json" ]]; then
          local runners_q="" runners_prev="" arg
          for arg in "$@"; do [[ "$runners_prev" == --jq ]] && runners_q="$arg"; runners_prev="$arg"; done
          command jq -r "${runners_q:-.}" < "$TF/ci-runners.json"
        else
          printf '%s\n' '{"runners":[{"status":"online","busy":false,"labels":[{"name":"cihost-ci"}]}]}'
        fi
      elif [[ "$*" =~ actions/runs/([0-9]+)/jobs ]] && [[ -f "$TF/ci-admission-jobs.json" ]]; then
        command jq -c --arg id "${BASH_REMATCH[1]}" '.[$id] // []' "$TF/ci-admission-jobs.json"
      elif [[ "$*" == *'actions/runs?status='* && -f "$TF/ci-admission-runs.json" ]]; then
        command jq -c '.[]' "$TF/ci-admission-runs.json"
      elif [[ "$*" == *'actions/runs?status=queued'* && -f "$TF/queued-pr-runs.json" ]]; then
        command jq -c '.[]' "$TF/queued-pr-runs.json"
      elif [[ "$*" == *'--paginate'* && "$*" == *'/pulls/'*'/files?per_page=100'* ]]; then
        [[ ! -f "$TF/pr-files-fail" ]] || return 1
        if [[ -f "$TF/pr-files" ]]; then command jq -Rn '[inputs | select(length > 0) | {filename:.}]' < "$TF/pr-files"; else echo '[{"filename":"packages/fixture/src/index.ts"}]'; fi
      elif [[ "$*" == *'/pulls/'*'/files'* ]]; then
        [[ ! -f "$TF/pr-files-fail" ]] || return 1
        local files_jq='' files_prev='' files_json
        for arg in "$@"; do [[ "$files_prev" == --jq ]] && files_jq="$arg"; files_prev="$arg"; done
        if [[ -f "$TF/pr-files" ]]; then
          files_json="$(command jq -Rsc '[split("\n")[] | select(length > 0) | {filename:.,status:"modified",additions:1,deletions:0}]' "$TF/pr-files")"
        else
          files_json='[{"filename":"packages/fixture/src/index.ts","status":"modified","additions":1,"deletions":0}]'
        fi
        if [[ -n "$files_jq" ]]; then command jq -r "$files_jq" <<<"$files_json"; else printf '%s\n' "$files_json"; fi
      elif [[ "$*" == *'/pulls/'*'/commits?per_page=100'* ]]; then echo '[{"author":{"login":"factory-bot"},"commit":{"author":{"email":"zenoforge-agent@users.noreply.github.com"}}}]'
      elif [[ "$*" == *'commits/'*'/status'* ]]; then echo 1
      elif [[ "$*" == *'/comments'* ]]; then echo '[]'
      elif [[ "$*" == *'/pulls/'*'/reviews?per_page=100'* || "$*" == *'/pulls/'*'/reviews' ]]; then echo '[]'
      elif [[ "$*" =~ ' repos/{owner}/{repo}/issues/'[0-9]+$ ]]; then echo '{"author_association":"OWNER","user":{"login":"fixture"}}' # the intake author gate (#114); its own test is intake-author.test.sh
      elif [[ "${2:-}" =~ $tick_gh_empty_api_re ]]; then echo '{}'
      else
        [[ "${2:-}" == -* ]] || tick_gh_unstubbed "$@"
        return 127
      fi ;;
    *) tick_gh_unstubbed "$@"; return 127 ;;
  esac
}
tick_intake_gh() {
  if [[ "$1 $2" == 'api search/issues' && "$*" == *'is:pr is:merged'* && "$*" == *'Refs #'* ]]; then
    printf '%s\n' '{"items":[]}'
  else
    tick_gh "$@"
  fi
}
tick_git() {
  if [[ "${1:-}" == --no-replace-objects && "${2:-}" == -C && "${3:-}" == "$TF/repo" && -f "$TF/real-rule-git" ]]; then
    if [[ $# == 5 && $4 == rev-parse && $5 == --is-shallow-repository ]] ||
      [[ $# == 6 && $4 == rev-parse && $5 == --verify && $6 =~ ^[0-9a-f]{40}'^1'$ ]] ||
      [[ $# == 6 && $4 == cat-file && $5 == -e && $6 =~ ^[0-9a-f]{40}'^{commit}'$ ]] ||
      [[ $# == 9 && $4 == log && $5 == -1 && $6 == --format=%H && $7 =~ ^[0-9a-f]{40}$ && $8 == -- &&
        $9 =~ ^\.zenoforge/evidence/guarded-review/[1-9][0-9]*/2/supplement\.sha256$ ]]; then
      command git "$@"
      return
    fi
  fi
  if [[ "${1:-}" == -C && -f "$TF/real-prompt-git" && "${2:-}" == "$TF/repo" ]] \
    && [[ "${3:-}" == ls-files || "${3:-}" == diff ]]; then
    command git "$@"
    return
  fi
  if [[ "${1:-}" == -C && -f "$TF/real-clone-git" && "${2:-}" == "$TF/clones/"* ]]; then
    command git "$@"
    return
  fi
  [[ "${1:-}" != -C ]] || shift 2
  case "$*" in
    'config --bool --get extensions.worktreeConfig'|'config --get user.name'|'config --get user.email') ;;
    *) printf 'git %s\n' "$*" >> "$TF/calls" ;;
  esac
  case "${1:-}" in
    -c) shift 2; tick_git "$@" ;;
    ls-remote)
      [[ "$*" != *--heads* ]] || return 0
      local ref="${!#}" pr="${!#}"
      if [[ "$ref" == refs/pull/*/head ]]; then
        pr="${pr#refs/pull/}"
        if [[ -f "$TF/fetched-head" ]]; then
          printf '%s\t%s\n' "$(cat "$TF/fetched-head")" "$ref"
        else
          printf '%s\t%s\n' "$(tick_gh pr view "${pr%/head}" --json headRefOid --jq .headRefOid)" "$ref"
        fi
      else
        printf '%s\trefs/heads/main\n' "$(cat "$TF/main-sha")"
      fi ;;
    remote) [[ "${2:-}" != get-url ]] || echo "$TF/origin" ;;
    clone) local destination="${!#}"; mkdir -p "$destination/.git" ;;
    config)
      case "$*" in
        *'--bool --get extensions.worktreeConfig'*) return 1 ;;
        *'--get user.name'*) printf '%s\n' "$ZF_AGENT_GIT_USER_NAME" ;;
        *'--get user.email'*) printf '%s\n' "$ZF_AGENT_GIT_USER_EMAIL" ;;
        *) return 0 ;;
      esac ;;
    rev-parse)
      case "$*" in
        *--show-toplevel*) echo "$TF/repo" ;;
        *FETCH_HEAD*|*refs/autopi/merge-candidates/*)
          if [[ -f "$TF/real-rule-git" ]]; then command git -C "$TF/repo" "$@"
          elif [[ -f "$TF/fetched-head" ]]; then cat "$TF/fetched-head"
          else cat "$TF/main-sha"; fi ;;
        *--is-shallow-repository*) echo false ;;
        *refs/remotes/origin/main*|*HEAD*) cat "$TF/main-sha" ;;
        *--verify*) [[ -f "$TF/aged-head-readable" ]] && cat "$TF/main-sha" || return 1 ;;
        *) return 1 ;;
      esac ;;
    status) return 0 ;;
    log)
      [[ "$*" != *'--format=%H refs/remotes/origin/main'* ]] || { cat "$TF/main-sha"; return; }
      [[ "$*" != *'--format=%B'* ]] || { echo 'fixture product commit'; return; }
      local arg sha
      for arg in "$@"; do
        if [[ "$arg" == --grep=* ]]; then
          sha="${arg#--grep=This reverts commit }"; sha="${sha%%\\.*}"
          command grep -Fx "$sha" "$TF/reverted" || true
        fi
      done ;;
    revert)
      echo "revert $3" >> "$TF/actions"
      [[ ! -f "$TF/fail-revert" || "$3" != "$(cat "$TF/fail-revert")" ]] || return 1
      printf '%s\n' "$3" > "$TF/pending-revert" ;;
    push) cat "$TF/pending-revert" >> "$TF/reverted" ;;
    merge-base)
      if [[ "${2:-}" == --is-ancestor && -f "$TF/ancestry.tsv" ]]; then
        command grep -Fxq "${3:-} ${4:-}" "$TF/ancestry.tsv"
        return
      fi
      return 0 ;;
    merge) [[ "$*" == *--abort* ]] || [[ ! -f "$TF/handoff-conflict" ]] ;;
    cat-file)
      if [[ -f "$TF/real-rule-git" ]]; then command git -C "$TF/repo" "$@"; else return 0; fi ;;
    merge-tree)
      if [[ -f "$TF/real-rule-git" ]]; then command git -C "$TF/repo" "$@"; else printf '%040x\n' 1; fi ;;
    show)
      if [[ -f "$TF/real-rule-git" ]]; then command git -C "$TF/repo" "$@"; else return 1; fi ;;
    diff|diff-tree)
      if [[ -f "$TF/real-rule-git" ]]; then command git -C "$TF/repo" "$@"; else return 1; fi ;;
    rev-list)
      if [[ -f "$TF/real-rule-git" ]]; then command git -C "$TF/repo" "$@"
      elif [[ -f "$TF/aged-head-readable" ]]; then echo 400
      fi ;;
    cherry) [[ ! -f "$TF/aged-head-readable" ]] || printf '%s\n' '- 0000000000000000000000000000000000000001' ;;
    fetch)
      if [[ -f "$TF/real-rule-git" && "${!#}" == +refs/pull/*/head:refs/autopi/merge-candidates/* ]]; then
        command git -C "$TF/repo" "$@"
      elif [[ -f "$TF/real-rule-git" && "${!#}" == refs/pull/*/head ]]; then
        command git -C "$TF/repo" fetch -q origin "${!#}"
      else
        return 0
      fi ;;
    update-ref) if [[ -f "$TF/real-rule-git" ]]; then command git -C "$TF/repo" "$@"; else return 0; fi ;;
    init|checkout|for-each-ref|branch|sparse-checkout) return 0 ;;
    *) echo "unexpected git call: $*" >&2; return 97 ;;
  esac
}
tick_jq() {
  if [[ -f "$TF/corrupt-write" && "$*" == *'.stage="review-pending"'* ]]; then
    case "$(cat "$TF/corrupt-write")" in
      shape) echo '{}' ;;
      drop) command jq "$@" | command jq '.units = .units[1:]' ;;
      concat) command jq "$@" | tee /dev/stdout ;;
    esac
  else
    command jq "$@"
  fi
}
# The shipped policy has roadmap-order on: a stage label only lands on an issue that sits on the roadmap tree.
seed_roadmap_tree() {
  command jq -cn '{roots:[{number:9000,title:"Roadmap",state:"OPEN",labels:["roadmap"],children:[$ARGS.positional[] | {number:tonumber,title:"Issue",state:"OPEN",labels:[],children:[]}]}]}' \
    --args "$@" > "$TF/roadmap-tree.json"
}

new_tick_fixture() {
  TF="$test_env_root/tick-$1"; export TF
  export ZF_AGENT_GIT_USER_NAME=zenoforge-agent
  export ZF_AGENT_GIT_USER_EMAIL=zenoforge-agent@users.noreply.github.com
  mkdir -p "$TF/repo" "$TF/supervisor/autopi/alerts" "$TF/sessions" "$TF/bin" "$TF/agent-home"
  export CODEX_PROBE_MARKER="$TF/agent-home/codex-probe-passed"
  export CODEX_EXHAUSTED_MARKER_FILE="$TF/agent-home/codex-exhausted-until"
  export CODEX_PROVIDER_PROBE_REQUIRED_FILE="$TF/agent-home/codex-exhausted-until.probe-required"
  export ZCODE_EXHAUSTED_MARKER_FILE="$TF/agent-home/zcode-exhausted-until"
  export ZCODE_PROVIDER_CONFIG_FILE="$TF/zcode-provider.json" ZCODE_QUOTA_SNAPSHOT_FILE="$TF/zcode-quota.json"
  export MODEL_POLICY_FILE="$TF/agent-home/model-policy.json"
  touch "$CODEX_PROBE_MARKER"
  command jq -n '{config:{defaultModelSelection:{modelId:"GLM-5.3"}}}' > "$ZCODE_PROVIDER_CONFIG_FILE"
  command jq -n --argjson now "$(date +%s)" '{five_h_pct:1,week_pct:1,cap_5h:85,max_age_seconds:900,freshness:"fresh",read_at:$now}' > "$ZCODE_QUOTA_SNAPSHOT_FILE"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$TF/bin/zcode"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$TF/bin/claude"
  command jq --arg wt "$TF/clones" '.engine.worker_tasks_max=0 | .release_train.enabled=false | .max_workers=0 | .auto_merge=false | .auto_dispatch_new_prs=false | .issue_intake.enabled=false | .focus_mode="all" | .models.implement_share={"claude":0,"codex":100,"zcode":0} | .worktree_root=$wt' "$tick_template" > "$TF/supervisor/autopi/config.json"
  echo '{"units":[]}' > "$TF/supervisor/autopi/units.json"
  echo '{"workers":[]}' > "$TF/supervisor/autopi/workers.json"
  echo '{"databaseId":701,"attempt":1,"status":"completed","conclusion":"failure","createdAt":"2026-10-18T00:00:00Z"}' > "$TF/run.json"
  printf '%040x\n' 100 > "$TF/main-sha"
  echo 0 > "$TF/dead-through"
  : > "$TF/failed.log"; : > "$TF/actions"; : > "$TF/calls"; : > "$TF/reverted"
  cat > "$TF/bin/codex" <<'SH'
#!/usr/bin/env bash
[[ -f "$TF/allow-dispatch" ]] || { echo 'unexpected worker dispatch' >&2; exit 97; }
# supervisor 裁决 worker（#4369）：按 $TF/supervise-action 写六动作报告。
if [[ "$*" == *"--output-last-message"* && "$*" == *" -p "* ]]; then
  echo "codex $*" >> "$TF/codex.calls"
  out="" prev=""
  for a in "$@"; do [[ "$prev" == --output-last-message ]] && out="$a"; prev="$a"; done
  input="$(cat)"
  if grep -q '"capTriage":true' <<<"$input"; then
    unit="$(sed -n 's/^.*"unitId":"\([^"]*\)".*$/\1/p' <<<"$input" | tail -n 1)"
    printf '%s\n' "$input" > "$TF/cap-q-$unit.md"
    # 复问轮（prompt 带 Re-ask 段）可配独立答案 cap-report-reask-<unit>；缺省沿用原答案（继续无效）。
    rep="$TF/cap-report-$unit"
    if grep -q '^## Re-ask:' <<<"$input" && [[ -s "$TF/cap-report-reask-$unit" ]]; then
      rep="$TF/cap-report-reask-$unit"
    fi
    if [[ -s "$rep" ]]; then
      # 事件复刻（incident-pstack-root-cause-2026-11-03）：按普通仲裁六动作作答的终局裁决报告原样落盘。
      cat "$rep" > "$out"
    else
    verdict="$(cat "$TF/cap-verdict-$unit" 2>/dev/null || echo RULE)"
    case "$verdict" in
      CLOSE) printf 'REASON: the requested outcome is already delivered\nEVIDENCE: unit history records a completed delivery\n' > "$out" ;;
      RECUT) printf 'REASON: the remaining scope must be split before work can continue\nEVIDENCE: repeated review entries show the unit combines separate deliverables\n' > "$out" ;;
      RULE) printf 'REASON: one disputed rule settles the remaining work\nEVIDENCE: supervisor history records the same dispute twice\n' > "$out" ;;
      FOUNDER) printf 'REASON: the product direction is missing from the record\nEVIDENCE: unit history contains no owner decision\n' > "$out" ;;
      *) printf 'REASON: invalid fixture verdict\nEVIDENCE: invalid fixture verdict\n' > "$out" ;;
    esac
    [[ "$verdict" != FOUNDER ]] || printf 'QUESTION: Which product behavior should this unit follow?\n' >> "$out"
    printf 'VERDICT: %s\n' "$verdict" >> "$out"
    fi
  else
    action="$(cat "$TF/supervise-action" 2>/dev/null || echo requeue)"
    printf 'ACTION: %s\n' "$action" > "$out"
    [[ "$action" != needs-info ]] || printf 'QUESTION: 这批单据要对接哪个外部系统？\n' >> "$out"
    [[ "$action" != requeue ]] || printf 'REASON: 报告缺行\nGUIDANCE: 先 git merge origin/main 再按类别修复\n' >> "$out"
  fi
fi
echo 'session id: 11111111-2222-3333-4444-555555555555'
SH
  cat > "$TF/bin/gh-real" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
tick_gh "$@"
SH
  for tool in systemctl systemd-run; do
    printf '#!/usr/bin/env bash\nprintf "%%s %%s\\n" "%s" "$*" > "$TF/unexpected-host"\nexit 97\n' "$tool" > "$TF/bin/$tool"
  done
  cat > "$TF/bin/systemctl" <<'SH'
#!/usr/bin/env bash
if [[ "$*" =~ zf-recut-([0-9]+) ]]; then
  [[ ! -e "$TF/recut-inactive-${BASH_REMATCH[1]}" ]]
  exit $?
fi
echo 'unexpected host command in tick fixture' > "$TF/unexpected-host"
exit 97
SH
  chmod +x "$TF/bin/"*
  mkdir -p "$TF/repo/engine/bin"
  cp -a "$script_dir" "$TF/repo/engine/mac-autopilot"
  cp "$repo_root/engine/bin/luna-capacity.sh" "$TF/repo/engine/bin/luna-capacity.sh"
  copy_agent_library "$TF/repo/engine" lib.d/codex-mcp.sh lib.d/model-not-found-cache.bash lib.d/teammate-claims.sh lib.d/teammate-claims.jq intake-priority-policy.jq
  cp "$TF/supervisor/autopi/config.json" "$TF/repo/engine/mac-autopilot/config.template.json"
  # merge_candidates 每拍经 $HERE/../../ci/ 调 pr-required-aggregate.mjs（16e097913 起按 run/时间
  # 取同 head 最新检查行）；夹具 repo 是 engine 子集，需一并带上。
  mkdir -p "$TF/repo/engine/ci"
  cp "$repo_root/engine/ci/pr-required-aggregate.mjs" "$TF/repo/engine/ci/pr-required-aggregate.mjs"
  echo '# fixture: dashboard has its own integration test' > "$TF/repo/engine/mac-autopilot/gen_dashboard.py"
  # These tick fixtures exercise the state machine; health/spend have their own suites.
  rm "$TF/repo/engine/mac-autopilot/node_health.py" "$TF/repo/engine/mac-autopilot/ci_spend.py"
  mkdir -p "$TF/repo/engine/eval"
  cp "$repo_root/engine/eval/decision-stages.sh" "$TF/repo/engine/eval/decision-stages.sh"
  command git -C "$TF/repo" init -q -b main
  command git -C "$TF/repo" config user.name fixture
  command git -C "$TF/repo" config user.email fixture@example.invalid
  command git -C "$TF/repo" add engine/eval/decision-stages.sh
  command git -C "$TF/repo" commit -qm fixture
  command git -C "$TF/repo" update-ref refs/remotes/origin/main HEAD
}
enable_rule_lane_fixture() {
  cp "$repo_root/engine/rule-lane.sh" "$TF/repo/engine/rule-lane.sh"
  mkdir -p "$TF/repo/engine/state"
  cp "$repo_root/engine/state/rule-files.json" "$TF/repo/engine/state/rule-files.json"
  [[ -d "$TF/repo/.git" ]] || command git -C "$TF/repo" init -q -b main
  command git -C "$TF/repo" config user.name fixture
  command git -C "$TF/repo" config user.email fixture@example.invalid
  command git -C "$TF/repo" add engine/state/rule-files.json engine/mac-autopilot/config.template.json
  command git -C "$TF/repo" commit -qm 'rule-lane fixture main'
  command git init -q --bare "$TF/origin.git"
  command git -C "$TF/repo" remote add origin "$TF/origin.git"
  command git -C "$TF/repo" push -q origin main:refs/heads/main
  command git -C "$TF/repo" rev-parse HEAD > "$TF/main-sha"
  touch "$TF/real-rule-git"
}
prepare_tick_config() {
  [[ -f "$TF/config-drift" ]] || cp "$TF/supervisor/autopi/config.json" "$TF/repo/engine/mac-autopilot/config.template.json"
}
tick() (
  unset AUTOPI_TEST_LIBRARY_ONLY
  unset GH_TOKEN
  unset GH_KEY_CACHE_DIR GH_KEY_CACHE_REPO
  [[ "${TYPESAFE_TEST_MOCK:-0}" == 1 ]] || unset TYPESAFE_API_KEY
  prepare_tick_config
  export MAC_AUTOPILOT_ROOT="$TF/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$TF/supervisor" MAC_AUTOPILOT_RUNTIME_DIR="$TF/supervisor/autopi" CODEX_SESSIONS_DIR="$TF/sessions" ZF_REPO_DIR="$TF/repo"
  export AGENT_HOME="$TF/agent-home" AUTOPILOT_PAUSE_FILE="$TF/pause"
  export REPO=example-maintainer/example-repo ZF_REPO=example-maintainer/example-repo
  export UNIT_RETIRE_DISABLED="${UNIT_RETIRE_DISABLED:-true}"
  export AUTOPILOT_POLICY_SCRIPT="${AUTOPILOT_POLICY_SCRIPT:-$POLICY_FIXTURE}"
  export AP_SYSTEM_TMP="$TF/tmp" AP_SYSTEM_TMP_FS=fixture
  export ZF_GH_REAL_CLI="$TF/bin/gh-real" ZF_TEST_EVIDENCE_LEDGER="$TF/supervisor/test-evidence.jsonl"
  # The host gate reads live memory, PSI and CPU; pin ample readings so a busy test host cannot refuse starts.
  printf 'MemAvailable: 16777216 kB\n' > "$TF/meminfo"; printf 'full avg10=0.00 avg60=0.00 avg300=0.00 total=0\n' > "$TF/psi"
  export LUNA_PROC_MEMINFO="${LUNA_PROC_MEMINFO:-$TF/meminfo}" LUNA_PROC_PSI_MEMORY="${LUNA_PROC_PSI_MEMORY:-$TF/psi}" LUNA_CPU_TARGET="${LUNA_CPU_TARGET:-100}"
  [[ ! -f "$TF/roadmap-tree.json" ]] || export ZF_ROADMAP_TREE_CACHE_FILE="$TF/roadmap-tree.json"
  git() { tick_git "$@"; }; jq() { tick_jq "$@"; }
  # A dispatched fixture worker stays alive across intra-tick refills until its output is ready.
  ps() {
    if [[ "${TF_REAL_PS:-0}" == 1 ]]; then command ps "$@"; return; fi
    [[ -f "$TF/worker-alive" ]] || return 1
    echo 'codex fixture worker'
  }
  node() {
    if [[ "${TYPESAFE_TEST_MOCK:-0}" == 1 && "$1" == "$TF/repo/engine/ts-judge.mjs" ]]; then
      case "${2:-}" in
        f12) command node "$TYPESAFE_TEST_DRIVER" f12 ;;
        record|record-adoption) command node "$TYPESAFE_JUDGE_SCRIPT" "$2" "${@:3}" ;;
        *) command node "$@" ;;
      esac
    else
      command node "$@"
    fi
  }
  mkdir -p "$TF/tick-bin"
  if [[ "${SCHED_TEST_TRACE_REFILL:-}" == 1 ]]; then
    export TF_REAL_TIMEOUT="$(command -v timeout)"
    cat > "$TF/tick-bin/timeout" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
args=("$@")
while [[ "${1:-}" == -k || "${1:-}" == --kill-after || "${1:-}" == -s || "${1:-}" == --signal ]]; do shift 2; done
while [[ "${1:-}" == --kill-after=* || "${1:-}" == --signal=* || "${1:-}" == --foreground || "${1:-}" == --preserve-status || "${1:-}" == --verbose ]]; do shift; done
[[ $# -ge 2 ]] || exec "$TF_REAL_TIMEOUT" "${args[@]}"
shift
if [[ "${1:-}" == gh ]]; then
  shift
  printf 'gh %s %s\n' "${1:-}" "${2:-}" >> "$TF/refill.trace"
  command gh "$@"
  exit $?
fi
exec "$TF_REAL_TIMEOUT" "${args[@]}"
SH
    chmod +x "$TF/tick-bin/timeout"
  fi
  ln -sf "$TF/repo/engine/mac-autopilot/test-gh-shim.sh" "$TF/tick-bin/gh"
  export PATH="$TF/tick-bin:$repo_root/engine/gh-shim:$TF/bin:$PATH" AUTOPI_VIEWS_INLINE=true
  export -f git jq node ps test_issue_rest_payload tick_gh tick_gh_unstubbed tick_gh_pr_rest_payload tick_git tick_intake_gh tick_jq
  # 额外参数原样传给 scheduler.sh（如 --refill）；不带参数就是一整拍慢 tick。
  local rc=0
  # Fixture ticks assert step effects before exit; keep the production step lock but run them inline here.
  if [[ "${SCHED_TEST_TRACE_REFILL:-}" == 1 ]]; then
    AUTOPI_TEST_INLINE_TICK_STEPS=true bash "$TF/repo/engine/mac-autopilot/scheduler.sh" "$@" > "$TF/tick.out" 2>&1 || rc=$?
  else
    AUTOPI_TEST_INLINE_TICK_STEPS=true bash "$TF/repo/engine/mac-autopilot/scheduler.sh" "$@" > "$TF/tick.out" 2>&1 || rc=$?
  fi
  if (( rc != 0 && rc != 75 )) || grep -Fq 'fixture reached real gh:' "$TF/tick.out" || [[ -s "$TF/unstubbed-gh" ]]; then
    cat "$TF/tick.out" >&2
    [[ ! -s "$TF/unstubbed-gh" ]] || cat "$TF/unstubbed-gh" >&2
    if [[ -s "$TF/refill.trace" ]]; then
      awk '/[[:space:]]gh / { command=$0; sub(/^.*[[:space:]]gh /,"gh ",command); split(command, words, /[[:space:]]+/); if (words[1] == "gh") print words[1], words[2], words[3] }' "$TF/refill.trace" | tail -n 30 >&2
    fi
    return 1
  fi
  [[ ! -e "$TF/unexpected-host" ]] || { cat "$TF/unexpected-host" >&2; return 1; }
  return "$rc"
)

# Single-case filter (#4480): SCHED_TEST_CASE=<case> runs only that case and
# prints one summary line; otherwise this partition runs its cases in file order.
# The prelude above (shared fixtures, helpers, static checks) always runs.
sched_case_names=""
sched_case_index=0
sched_run_case() {
  local name="$1"
  sched_case_names="$sched_case_names ${name//_/-}"
  local index=$sched_case_index
  sched_case_index=$((sched_case_index + 1))
  if [ -z "${SCHED_TEST_CASE:-}" ] && (( index % 8 != ${SCHED_TEST_PART:-0} )); then return 0; fi
  if [ -n "${SCHED_TEST_CASE:-}" ] && [ "${SCHED_TEST_CASE//-/_}" != "$name" ]; then return 0; fi
  sched_case_$name
  if [ -n "${SCHED_TEST_CASE:-}" ]; then
    echo "scheduler.test.sh: case ${name//_/-} PASS"
    exit 0
  fi
}

sched_case_gh_timeout() (
  local timeout_fixture="$test_env_root/gh-timeout" start_ns end_ns elapsed_ms rc stub_pid
  unset -f tick_pr_cli_list tick_pr_cli_view 2>/dev/null || :
  source "$script_dir/scheduler.d/core.sh"
  mkdir -p "$timeout_fixture/bin"
  cat > "$timeout_fixture/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$BASHPID" > "$GH_TIMEOUT_STUB_PID_FILE"
exec sleep 5
SH
  chmod +x "$timeout_fixture/bin/gh"
  export GH_TIMEOUT_STUB_PID_FILE="$timeout_fixture/stub.pid"
  export PATH="$timeout_fixture/bin:$PATH"
  AUTOPI_GH_TIMEOUT_SECONDS=2
  GH_TICK_CALLS_FILE="$timeout_fixture/gh-calls"
  LOG="$timeout_fixture/scheduler.log"; STAMP=GH-TIMEOUT-TEST; id=unit-timeout
  start_ns="$(python3 -c 'import time; print(time.monotonic_ns())')"
  if gh pr list --state open; then
    echo 'not ok - scheduler.test.sh: timed-out gh call returned success' >&2
    exit 1
  else
    rc=$?
  fi
  end_ns="$(python3 -c 'import time; print(time.monotonic_ns())')"
  elapsed_ms=$(((end_ns - start_ns) / 1000000))
  [[ "$rc" != 0 ]] || { echo 'not ok - scheduler.test.sh: timed-out gh call returned zero' >&2; exit 1; }
  (( elapsed_ms <= 4500 )) || { echo "not ok - scheduler.test.sh: gh timeout took ${elapsed_ms}ms" >&2; exit 1; }
  [[ -s "$GH_TIMEOUT_STUB_PID_FILE" ]] || { echo 'not ok - scheduler.test.sh: gh stub did not start' >&2; exit 1; }
  stub_pid="$(cat "$GH_TIMEOUT_STUB_PID_FILE")"
  if kill -0 "$stub_pid" 2>/dev/null; then
    echo 'not ok - scheduler.test.sh: timed-out gh stub process is still alive' >&2
    exit 1
  fi
  [[ "$(grep -Fc 'gh timeout op=pr list unit=unit-timeout after=2s' "$LOG")" == 1 ]] \
    || { echo 'not ok - scheduler.test.sh: timeout was not logged exactly once with op and unit' >&2; exit 1; }
  [[ "$(wc -l < "$GH_TICK_CALLS_FILE" | tr -d ' ')" == 1 ]] \
    || { echo 'not ok - scheduler.test.sh: gh call counter changed for a timeout' >&2; exit 1; }
)
sched_run_case gh_timeout

sched_case_ci_suites_lane() (
  local config_root="$test_env_root/ci-suites-lane-config"
  mkdir -p "$config_root"
  printf '{}\n' > "$config_root/config.json"
  export ZF_CONFIG_ROOT="$config_root" ENGINE_ROOT="$repo_root"
  unset ZF_ENGINE_DIR
  ci_suites_lane_slots() (
    local expected="$1" configured_lane="$2" slots
    unset CI_TARGET_SUITES_LANE
    if [[ "$configured_lane" == unset ]]; then export ZF_CI_SUITES_LANE=fixture-suites; else export ZF_CI_SUITES_LANE="$configured_lane"; fi
    source "$script_dir/scheduler.d/ci-status.sh"
    scheduler_scope_lib() { return 0; }
    gh_runners_cached() { printf '%s\n' '{"runners":[{"id":1,"status":"online","busy":false,"labels":[{"name":"lane-x"}]}]}'; }
    say() { :; }
    slots="$(ci_pr_free_slots)"
    [[ "$slots" == "$expected" ]] || {
      printf 'scheduler.test.sh: suites lane %s expected %s slot(s), found %s\n' "$configured_lane" "$expected" "$slots" >&2
      return 1
    }
  )
  ci_suites_lane_slots 1 lane-x
  ci_suites_lane_slots 0 unset
)
sched_run_case ci_suites_lane

sched_case_ci_admission_priority() {
new_tick_fixture ci-admission-priority
command jq '.precheck=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
hotfix_sha="$(printf '%040x' 901)"
normal_sha="$(printf '%040x' 902)"
review_sha="$(printf '%040x' 903)"
command jq -n --arg hot "$hotfix_sha" --arg normal "$normal_sha" --arg review "$review_sha" \
  '{units:[
    {id:"normal-active",pr:901,branch:"agent/issue-901",stage:"ready-to-merge",approved_sha:$normal,ci_wip_wait:$normal,ready_since:1,product_paths:true,history:[]},
    {id:"normal-review",pr:902,branch:"agent/issue-902",stage:"review-pending",history:[]}
  ]}' > "$TF/supervisor/autopi/units.json"
command jq -n --arg hot "$hotfix_sha" --arg normal "$normal_sha" \
  '[
    {number:900,headRefName:"agent/issue-hf-900",headRefOid:$hot,isDraft:false,title:"hotfix",labels:[{name:"hotfix"}],statusCheckRollup:[]},
    {number:901,headRefName:"agent/issue-901",headRefOid:$normal,isDraft:false,title:"normal",labels:[],statusCheckRollup:[]}
  ]' > "$TF/pr-census.json"
# 名额按在线 PR runner 折算（60ba960cf）：这一拍 PR runner 全离线（postsubmit 池不算）→ 0 个空槽
command jq -n '{"runners":[{"id":3,"status":"online","labels":[{"name":"cihost-ci-postsubmit"}]},{"id":4,"status":"offline","labels":[{"name":"cihost-ci"}]}]}' > "$TF/ci-runners.json"
command jq -n --arg hot "$hotfix_sha" --arg normal "$normal_sha" --arg review "$review_sha" \
  '[
    {databaseId:901,status:"queued",event:"pull_request",headBranch:"agent/issue-hf-900",headSha:$hot,workflowName:"CI"},
    {databaseId:902,status:"in_progress",event:"pull_request",headBranch:"agent/issue-901",headSha:$normal,workflowName:"CI"},
    {databaseId:903,status:"queued",event:"pull_request",headBranch:"agent/issue-902",headSha:$review,workflowName:"CI"}
  ]' > "$TF/ci-admission-runs.json"
command jq -n '{"902":[{"status":"queued"}]}' > "$TF/ci-admission-jobs.json"
mkdir -p "$TF/repo/engine/night"
cat > "$TF/repo/engine/night/main-ci-recovery.sh" <<'SH'
#!/usr/bin/env bash
[[ "$1" == cancel-run ]] || exit 97
printf '%s %s\n' "$2" "${ZF_CANCEL_REASON:-}" >> "$TF/ci-cancellations"
SH
tick
[[ "$(sort "$TF/ci-cancellations")" == $'902 ci wip\n903 ci deferred' ]] \
  || { echo "scheduler.test.sh: controller cancelled the wrong CI runs: $(cat "$TF/ci-cancellations" 2>/dev/null)" >&2; exit 1; }
command jq -e --arg hot "$hotfix_sha" --arg normal "$normal_sha" --arg review "$review_sha" '
  .units as $units
  | ([$units[] | select(.pr == 900)] | length == 0)
  and ([$units[] | select(.id == "normal-active")][0] | .ci_held_sha == null and .ci_wip_wait == $normal)
  and ([$units[] | select(.id == "normal-review")][0] | .ci_deferred_sha == $review)
' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo 'scheduler.test.sh: hotfix admission state or lower-priority cancellation was wrong' >&2; exit 1; }
! grep -Fq 'ci hold' "$TF/supervisor/autopi/scheduler.log" \
  || { echo 'scheduler.test.sh: priority hold fired after retirement (#4625)' >&2; exit 1; }
# 第二拍：PR runner 恢复在线（2 个），热修 run 已在 runner 1 上跑（busy=true，6adc3ba00 起按
# runner busy 折算名额）→ 名额 = 2 − 1 = 1，等名额的 normal-active 补进空槽起跑 CI；
# 名额算术由日志与 slot 1/1 钉住。
command jq -n --arg suites "$ZF_CI_SUITES_LANE" '{"runners":[{"id":1,"status":"online","busy":true,"labels":[{"name":"cihost-ci"}]},{"id":2,"status":"online","busy":false,"labels":[{"name":$suites}]},{"id":3,"status":"online","busy":false,"labels":[{"name":"cihost-ci-postsubmit"}]}]}' > "$TF/ci-runners.json"
command jq -n --arg hot "$hotfix_sha" --arg normal "$normal_sha" --arg review "$review_sha" \
  '[
    {databaseId:901,status:"in_progress",event:"pull_request",headBranch:"agent/issue-hf-900",headSha:$hot,workflowName:"CI"},
    {databaseId:902,status:"queued",event:"pull_request",headBranch:"agent/issue-901",headSha:$normal,workflowName:"CI"},
    {databaseId:903,status:"queued",event:"pull_request",headBranch:"agent/issue-902",headSha:$review,workflowName:"CI"}
  ]' > "$TF/ci-admission-runs.json"
command jq -n '{"901":[{"status":"in_progress","runner_id":1}]}' > "$TF/ci-admission-jobs.json"
GH_KEY_CACHE_DIR="$TF/agent-home/state/gh-key-cache" \
  GH_KEY_CACHE_REPO=example-maintainer/example-repo \
  gh_key_cache_invalidate 'runners:example-maintainer/example-repo'
tick
command jq -e --arg normal "$normal_sha" '
  ([.units[] | select(.id == "normal-active")][0]
    | .ci_wip_wait == null and .approved_sha == $normal
    and ([.history[] | select(.stage == "ci-wip-start" and .result == "slot 1/1")] | length == 1))
' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo 'scheduler.test.sh: a freed runner slot did not start the waiting unit CI' >&2; exit 1; }
grep -Fq 'ci wip: 1 free PR runner slot(s)' "$TF/supervisor/autopi/scheduler.log" \
  || { echo 'scheduler.test.sh: the CI slot count was not sized from free PR runners' >&2; exit 1; }
}
sched_run_case ci_admission_priority

sched_ci_slot_sync_case() (
  local carry_valid="$1" test_name="$2" test_dir old_head new_head branch
  local update_calls=0 carry_calls=0 ready_calls=0
  test_dir="$test_env_root/$test_name"
  mkdir -p "$test_dir"
  old_head="$(printf '%040x' 880)"; new_head="$(printf '%040x' 881)"
  branch=agent/issue-880
  UNITS="$test_dir/units.json"; WORKERS="$test_dir/workers.json"
  A="$test_dir"; LOG="$test_dir/scheduler.log"; : > "$LOG"
  CFG='{"precheck":false}'; STAMP=ci-admission-test; SCHED_LOCK_HELD=true
  GATED_LABEL=agent/ci-gated; CI_HOTFIX_BRANCHES='[]'; GATED_CENSUS_LOADED=true
  tick_prs_changed
  GATED_OF=(); GATED_OF["$branch"]="80 true $old_head"; GATED_SLOT=(); READIED_PRS=()
  SLOT_SYNC_CARRIED_HEAD=""
  command jq -cn --arg old "$old_head" --arg branch "$branch" '{units:[{
    id:"slot-gated",pr:80,branch:$branch,lane:"pr",stage:"ready-to-merge",
    approved_sha:$old,product_paths:true,ready_since:1,history:[]} ]}' > "$UNITS"
  echo '{"workers":[]}' > "$WORKERS"
  pr_behind_main() { [[ "$1" == 80 && "$2" == "$old_head" ]]; }
  tick_pr_mergeable() { echo MERGEABLE; }
  ci_update_branch() {
    [[ "$1" == 80 && "$2" == "$old_head" ]] || return 1
    update_calls=$((update_calls + 1))
  }
  pr_view() { [[ "$1" == 80 && "$2" == headRefOid ]] && echo "$new_head"; }
  approval_carries() {
    carry_calls=$((carry_calls + 1))
    [[ "$update_calls" == 1 && "$1" == 80 && "$2" == "$old_head" && "$3" == "$new_head" && "$carry_valid" == true ]]
  }
  post_approved_status() { :; }
  ci_pr_free_slots() { echo 1; }
  tick_prs_prime() { :; }
  approved_status_on() { return 0; }
  gated_status() { :; }
  unfinished_runs() { echo '[]'; }
  ci_jobs_prefetch() { :; }
  gh() {
    [[ "$*" == 'pr ready 80' ]] || { echo "unexpected slot-sync gh call: $*" >&2; return 97; }
    ready_calls=$((ready_calls + 1))
  }
  ci_assign_wip
  if [[ "$carry_valid" == true ]]; then
    command jq -e --arg new "$new_head" '
      .units[0].approved_sha == $new
      and .units[0].ci_ready_sha == $new
      and .units[0].ci_wip_wait == null
      and any(.units[0].history[]; .stage == "approval-carried")
    ' "$UNITS" >/dev/null && [[ "$ready_calls" == 1 && "$carry_calls" == 1 ]]
  else
    command jq -e --arg old "$old_head" '
      .units[0].approved_sha == $old
      and .units[0].ci_ready_sha == null
      and .units[0].ci_wip_wait == null
    ' "$UNITS" >/dev/null && [[ "$ready_calls" == 0 && "$carry_calls" == 1 ]]
  fi
)

sched_case_ci_slot_sync_clean_carry() {
  sched_ci_slot_sync_case true ci-slot-sync-clean-carry || {
    echo 'scheduler.test.sh: a gated draft with a clean update-branch carry was not readied in the same pass' >&2; exit 1;
  }
}
sched_run_case ci_slot_sync_clean_carry

sched_case_ci_slot_sync_unclean_carry() {
  sched_ci_slot_sync_case false ci-slot-sync-unclean-carry || {
    echo 'scheduler.test.sh: an unclean carry did not run the carry check and defer the gated draft' >&2; exit 1;
  }
}
sched_run_case ci_slot_sync_unclean_carry

sched_case_ci_admission_census_retry() (
  local test_dir calls_file sleeps_file n
  test_dir="$test_env_root/ci-admission-census-retry"
  mkdir -p "$test_dir"
  calls_file="$test_dir/census-calls"; sleeps_file="$test_dir/sleeps"
  echo 0 > "$calls_file"; : > "$sleeps_file"
  CFG='{"hotfix_lane":{"label":"hotfix","branch_prefixes":[]}}'
  LOG="$test_dir/scheduler.log"; : > "$LOG"; STAMP=ci-census-test
tick_prs_changed; TICK_HOTFIX_ISSUES_LOADED=true; TICK_HOTFIX_ISSUES='[]'
  tick_prs_prime() { :; }
  sleep() { printf '%s\n' "$*" >> "$sleeps_file"; }
  tick_prs() {
    n="$(cat "$calls_file")"; n=$((n + 1)); echo "$n" > "$calls_file"
    if (( n == 1 )); then return 1; fi
    echo '[{"number":99,"headRefName":"agent/issue-99","headRefOid":"9999999999999999999999999999999999999999","isDraft":true,"body":"","labels":[]}]'
  }
  hotfix_issue_numbers() { TICK_HOTFIX_ISSUES='[]'; return 0; }
  ci_ready_hotfix_gated() { [[ "$CI_HOTFIX_BRANCHES" == '[]' ]]; }
  ci_defer_unapproved() { :; }
  admission_runs=0
  ci_assign_wip() { admission_runs=$((admission_runs + 1)); }
  ci_admission
  [[ "$(cat "$calls_file")" == 2 && "$(cat "$sleeps_file")" == 1 && "$admission_runs" == 1 ]]
)
sched_run_case ci_admission_census_retry

sched_case_pipeline_ci_adoption() {
local -x TICK_INTAKE_GH_INVOKE=tick_intake_gh
# A full scheduler tick adopts a ready-to-merge non-agent branch, rejects checks
# older than the label event, then merges only after fresh aggregate passes.
new_tick_fixture pipeline-ci-adoption
enable_rule_lane_fixture
command git -C "$TF/repo" checkout -qb pr-adopt
mkdir -p "$TF/repo/packages/fixture/src"
printf 'export const adopted = true\n' > "$TF/repo/packages/fixture/src/index.ts"
command git -C "$TF/repo" add packages/fixture/src/index.ts
command git -C "$TF/repo" commit -qm 'adopted ordinary source'
adopted_head="$(command git -C "$TF/repo" rev-parse HEAD)"
command git -C "$TF/repo" push -q origin "$adopted_head:refs/pull/50/head"
printf '%s\n' "$adopted_head" > "$TF/pr-head-50"
command git -C "$TF/repo" checkout -q main
command jq -n --arg created_at "$(command date -u -d '5 minutes ago' +%Y-%m-%dT%H:%M:%SZ)" '{databaseId:701,attempt:1,status:"completed",conclusion:"success",createdAt:$created_at}' > "$TF/run.json"
printf '%s\n' '{"required":["Enforce branch delivery policy","Required CI gates","Required contract gates"]}' > "$TF/required-pr-checks.json"
export REQUIRED_PR_CHECKS_FILE="$TF/required-pr-checks.json"
command jq '.auto_merge=true' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
command jq --arg sha "$adopted_head" \
  '.units=[{id:"pr-adopt",pr:50,lane:"pr",branch:"fix/dispatch-unique-sku-unit",stage:"ready-to-merge",approved_sha:$sha,history:[]}]' \
  "$TF/supervisor/autopi/units.json" > "$TF/units.tmp"
mv "$TF/units.tmp" "$TF/supervisor/autopi/units.json"
tick
grep -Fq 'gh pr edit 50 --add-label pipeline-ci' "$TF/calls" \
  || { echo 'scheduler.test.sh: tick did not label the adopted non-agent PR' >&2; exit 1; }
command jq -e --arg sha "$adopted_head" \
  '.units[0].ci_adopt_head == $sha and (.units[0].ci_adopt_at | type == "string") and .units[0].stage == "ready-to-merge"' \
  "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo 'scheduler.test.sh: adoption was not recorded or merged before CI ran' >&2; exit 1; }
if grep -q '^merge 50$' "$TF/actions"; then
  echo 'scheduler.test.sh: tick merged before the adopted branch had post-label checks' >&2; exit 1
fi
printf 'old\n' > "$TF/pipeline-ci-adoption"
tick
if grep -q '^merge 50$' "$TF/actions"; then
  echo 'scheduler.test.sh: tick reused pre-adoption aggregate passes' >&2; exit 1
fi
grep -Fq 'required checks without a real pass:' "$TF/supervisor/autopi/scheduler.log" \
  || { echo "scheduler.test.sh: stale adopted checks did not hold the merge" >&2; echo "--- scheduler.log ---" >&2; tail -20 "$TF/supervisor/autopi/scheduler.log" >&2; echo "--- actions ---" >&2; cat "$TF/actions" >&2; exit 1; }
printf 'fresh\n' > "$TF/pipeline-ci-adoption"
AGENT_HOME="$TF/agent-home" gh_commit_check_runs_invalidate "$adopted_head"
tick
[[ "$(command jq -r '.units[0].stage' "$TF/supervisor/autopi/units.json")" == merged ]] \
  || { echo 'scheduler.test.sh: fresh aggregate passes did not release the adopted PR' >&2; exit 1; }
grep -q '^merge 50$' "$TF/actions" \
  || { echo 'scheduler.test.sh: merge action for the adopted PR was not observed' >&2; exit 1; }
[[ "$(grep -c '^gh pr edit 50 --add-label pipeline-ci$' "$TF/calls")" == 1 ]] \
  || { echo 'scheduler.test.sh: repeated ticks re-applied the adoption label' >&2; exit 1; }
export REQUIRED_PR_CHECKS_FILE="$test_env_root/required-pr-checks.json"
}
sched_run_case pipeline_ci_adoption

sched_case_supervisor_owned_marking() {
# hotfix_lane.supervisor_owned on: one tick marks already-registered hotfix-lane
# units (branch classifier or the orphan hotpatch marker) with no hand edit to
# units.json; a non-hotfix unit is untouched; the switch off marks nothing new
# while existing marks stay.
new_tick_fixture supervisor-owned-marking
command jq '.hotfix_lane.supervisor_owned=true | .max_workers=0' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
hot_sha="$(printf '%040x' 4894)"
command jq -n --arg sha "$hot_sha" '{units:[
  {id:"pr-4894",pr:4894,branch:"hotfix/4894",stage:"ready-to-merge",approved_sha:$sha,history:[]},
  {id:"pr-4895",pr:4895,branch:"agent/issue-4900-fix",stage:"review-pending",hotpatch:true,history:[]},
  {id:"pr-ctrl",pr:6,branch:"fix/plain",stage:"review-pending",history:[]}
]}' > "$TF/supervisor/autopi/units.json"
command jq -n --arg sha "$hot_sha" '[
  {number:4894,headRefName:"hotfix/4894",headRefOid:$sha,isDraft:false,title:"hotfix lane",labels:[],statusCheckRollup:[]},
  {number:4895,headRefName:"agent/issue-4900-fix",headRefOid:$sha,isDraft:false,title:"carried hot patch",labels:[],statusCheckRollup:[]},
  {number:4896,headRefName:"hotfix/4896",headRefOid:$sha,isDraft:false,title:"later",labels:[],statusCheckRollup:[]},
  {number:6,headRefName:"fix/plain",headRefOid:$sha,isDraft:false,title:"plain",labels:[],statusCheckRollup:[]}
]' > "$TF/pr-census.json"
tick
command jq -e '
  ([.units[] | select(.id=="pr-4894")][0].supervisor_owned == true)
  and ([.units[] | select(.id=="pr-4895")][0].supervisor_owned == true)
  and ([.units[] | select(.id=="pr-ctrl")][0].supervisor_owned == null)
  and ([.units[] | select(.id=="pr-4894")][0].stage == "ready-to-merge")
' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo "scheduler.test.sh: supervisor-owned marking missed a hotfix-lane unit ($(command jq -c '.units[] | {id,supervisor_owned}' "$TF/supervisor/autopi/units.json"))" >&2; exit 1; }
grep -Fq 'unit=pr-4894 supervisor-owned: counted for census only' "$TF/supervisor/autopi/scheduler.log" \
  || { echo 'scheduler.test.sh: supervisor-owned marking logged nothing' >&2; exit 1; }
# The switch off must not mark new hotfix-lane units; marks already written stay.
command jq '.hotfix_lane.supervisor_owned=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
command jq '.units += [{id:"pr-4896",pr:4896,branch:"hotfix/4896",stage:"review-pending",history:[]}]' \
  "$TF/supervisor/autopi/units.json" > "$TF/units.tmp"
mv "$TF/units.tmp" "$TF/supervisor/autopi/units.json"
tick
command jq -e '
  ([.units[] | select(.id=="pr-4896")][0].supervisor_owned == null)
  and ([.units[] | select(.id=="pr-4894")][0].supervisor_owned == true)
' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo "scheduler.test.sh: supervisor-owned marking did not follow the switch ($(command jq -c '.units[] | {id,supervisor_owned}' "$TF/supervisor/autopi/units.json"))" >&2; exit 1; }
}
sched_run_case supervisor_owned_marking

sched_case_supervisor_owned_dispatch() {
# A supervisor-owned hotfix-lane unit never gets a review/repair/rereview worker:
# the hotfix supervisor session reviews and repairs it. Same fixture shape as the
# high-cache repair case, which proves a worker is dispatched without the skip.
new_tick_fixture supervisor-owned-dispatch
command jq '.max_workers=1 | .hotfix_lane.supervisor_owned=true' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
write_started="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
printf 'VERDICT: REQUEST-CHANGES\nF1 fixture repair\n' > "$TF/supervisor/prior.md"
command jq -cn --arg at "$write_started" '{units:[{
  id:"pr-4894",pr:4894,lane:"pr",title:"supervisor hotfix",branch:"hotfix/4894",
  stage:"repair-pending",review_report:"prior.md",hotpatch:true,
  history:[{stage:"write-start",at:$at}]}]}' > "$TF/supervisor/autopi/units.json"
touch "$TF/allow-dispatch" "$TF/worker-alive"
tick
command jq -e '.units[0].supervisor_owned == true and .units[0].stage == "repair-pending"
  and (.units[0].history | length) == 1' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo "scheduler.test.sh: the supervisor-owned unit left repair-pending or was not marked" >&2; exit 1; }
command jq -e '(.workers | length) == 0' "$TF/supervisor/autopi/workers.json" >/dev/null \
  || { echo "scheduler.test.sh: a worker was dispatched for a supervisor-owned hotfix unit" >&2; exit 1; }
if grep -q 'dispatch mode=.*unit=pr-4894' "$TF/supervisor/autopi/scheduler.log"; then
  echo 'scheduler.test.sh: a supervisor-owned hotfix unit was dispatched' >&2; exit 1
fi
}
sched_run_case supervisor_owned_dispatch

sched_case_supervisor_owned_deferred() {
# ci_hotfix_branches fails (open-PR census unavailable): the deferred branch still marks
# .hotpatch units (they need no classification), the branch-classified hotfix-lane unit
# stays unmarked, and the tick holds every acting phase — no worker is dispatched on a
# unit it could not classify. The next tick, census back, marks the remaining unit.
# Without the fail-closed hold this exact fixture dispatches (the high-cache case proves
# the dispatch path through these mocks).
new_tick_fixture supervisor-owned-deferred
command jq '.max_workers=1 | .hotfix_lane.supervisor_owned=true' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
write_started="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
printf 'VERDICT: REQUEST-CHANGES\nF1 fixture repair\n' > "$TF/supervisor/prior.md"
hot_sha="$(printf '%040x' 4894)"
command jq -cn --arg at "$write_started" '{units:[
  {id:"pr-4894",pr:4894,lane:"pr",title:"carried hot patch",branch:"hotfix/4894",
   stage:"repair-pending",review_report:"prior.md",hotpatch:true,history:[{stage:"write-start",at:$at}]},
  {id:"pr-4895",pr:4895,lane:"pr",title:"branch hotfix",branch:"agent/issue-hf-4900",
   stage:"review-pending",history:[]}]} ' > "$TF/supervisor/autopi/units.json"
touch "$TF/allow-dispatch" "$TF/worker-alive" "$TF/handoff-lookup-fail"
tick
command jq -e '
  ([.units[] | select(.id=="pr-4894")][0].supervisor_owned == true)
  and ([.units[] | select(.id=="pr-4895")][0].supervisor_owned == null)
  and ([.units[] | select(.id=="pr-4894")][0].stage == "repair-pending")
  and ([.units[] | select(.id=="pr-4895")][0].stage == "review-pending")
' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo "scheduler.test.sh: deferred marking marked the wrong units ($(command jq -c '.units[] | {id,supervisor_owned,stage}' "$TF/supervisor/autopi/units.json"))" >&2; exit 1; }
grep -Fq 'supervisor-owned marking deferred: hotfix classification unavailable' "$TF/supervisor/autopi/scheduler.log" \
  || { cat "$TF/tick.out" >&2; grep -F 'pulls?state=open' "$TF/calls" >&2 || :; echo 'scheduler.test.sh: deferred marking was not announced in the log' >&2; exit 1; }
grep -Fq 'unit=pr-4894 supervisor-owned: counted for census only' "$TF/supervisor/autopi/scheduler.log" \
  || { echo 'scheduler.test.sh: the hotpatch unit was not marked in the deferred branch' >&2; exit 1; }
command jq -e '(.workers | length) == 0' "$TF/supervisor/autopi/workers.json" >/dev/null \
  || { echo 'scheduler.test.sh: a worker was dispatched on a tick that deferred supervisor-owned marking' >&2; exit 1; }
if grep -q 'dispatch mode=' "$TF/supervisor/autopi/scheduler.log"; then
  echo 'scheduler.test.sh: an acting phase dispatched while marking was deferred' >&2; exit 1
fi
# 分类恢复的下一拍：branch 分类的热修车道单元补上标记；两个单元都 supervisor-owned，仍不派发。
rm "$TF/handoff-lookup-fail"
command jq -n --arg sha "$hot_sha" '[
  {number:4894,headRefName:"hotfix/4894",headRefOid:$sha,isDraft:false,title:"carried hot patch",labels:[],statusCheckRollup:[]},
  {number:4895,headRefName:"agent/issue-hf-4900",headRefOid:$sha,isDraft:false,title:"branch hotfix",labels:[],statusCheckRollup:[]}]' > "$TF/pr-census.json"
tick
command jq -e '
  ([.units[] | select(.id=="pr-4895")][0].supervisor_owned == true)
  and ([.units[] | select(.id=="pr-4894")][0].stage == "repair-pending")
  and ([.units[] | select(.id=="pr-4895")][0].stage == "review-pending")
' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo "scheduler.test.sh: recovered census did not complete marking ($(command jq -c '.units[] | {id,supervisor_owned}' "$TF/supervisor/autopi/units.json"))" >&2; exit 1; }
command jq -e '(.workers | length) == 0' "$TF/supervisor/autopi/workers.json" >/dev/null \
  || { echo 'scheduler.test.sh: a worker was dispatched for a supervisor-owned unit after recovery' >&2; exit 1; }
}
sched_run_case supervisor_owned_deferred

sched_case_supervisor_owned_deferred_refill() {
# The refill controller cannot see the slow tick's marking result: it runs the marking
# phase itself before dispatch, and when classification fails it dispatches nothing —
# an unmarked hotfix-lane implement unit must not be taken by a refill worker. Without
# the refill hold this exact fixture dispatches the unit (refill-entry proves the path).
new_tick_fixture supervisor-owned-refill
command jq '.max_workers=1 | .implement_cap=1 | .hotfix_lane.supervisor_owned=true' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
command jq -n '{units:[
  {id:"issue-hf-8901",lane:"direct-main",branch:"agent/issue-hf-8901",task:"deferred refill fixture task",footprint:[],stage:"implement-pending",history:[]}]}' \
  > "$TF/supervisor/autopi/units.json"
touch "$TF/allow-dispatch" "$TF/handoff-lookup-fail"
TF_REAL_PS=1 tick --refill
command jq -e '.units[0].stage=="implement-pending" and .units[0].supervisor_owned==null' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo "scheduler.test.sh: deferred refill moved or marked the unit ($(command jq -c '.units[0] | {stage,supervisor_owned}' "$TF/supervisor/autopi/units.json"))" >&2; exit 1; }
command jq -e '(.workers | length) == 0' "$TF/supervisor/autopi/workers.json" >/dev/null \
  || { echo 'scheduler.test.sh: refill dispatched a hotfix-lane unit it could not classify' >&2; exit 1; }
grep -Fq 'supervisor-owned marking deferred: hotfix classification unavailable' "$TF/supervisor/autopi/scheduler.log" \
  || { echo 'scheduler.test.sh: refill did not run the supervisor-owned marking phase' >&2; exit 1; }
grep -Fq 'refill dispatch held: supervisor-owned marking deferred' "$TF/supervisor/autopi/scheduler.log" \
  || { echo 'scheduler.test.sh: refill did not announce holding dispatch' >&2; exit 1; }
}
sched_run_case supervisor_owned_deferred_refill

sched_case_supervisor_owned_update_branch() {
# ci_update_branch is the single choke point every server-side update-branch goes
# through (merge-lane conflict clear and workflow refresh, CI-red stale base,
# stale-base hop, admission slot sync): a supervisor-owned PR is refused there.
local saved_units="$UNITS" owned_rc plain_rc
printf '%s\n' '{"units":[
  {"id":"pr-4894","pr":4894,"branch":"hotfix/4894","stage":"ready-to-merge","supervisor_owned":true,"history":[]},
  {"id":"pr-9","pr":9,"branch":"fix/plain","stage":"ready-to-merge","history":[]}]}' > "$fixture/ub-units.test.json"
UNITS="$fixture/ub-units.test.json"
: > "$fixture/update-branch.calls"
gh() { local owner="${GH_REPO:-example-maintainer}"; owner="${owner%%/*}"; case "$*" in *'/commits?per_page=100'*) echo '[{"author":{"login":"factory-bot"},"commit":{"author":{"email":"zenoforge-agent@users.noreply.github.com"}}}]' ;; *'/pulls/4894') jq -cn --arg owner "$owner" --arg head 0000000000000000000000000000000000000001 '{user:{login:"factory-bot"},base:{repo:{owner:{login:$owner}}},head:{sha:$head}}' ;; *'/pulls/9') jq -cn --arg owner "$owner" --arg head 0000000000000000000000000000000000000002 '{user:{login:"factory-bot"},base:{repo:{owner:{login:$owner}}},head:{sha:$head}}' ;; *'/update-branch'*) printf '%s\n' "$*" >> "$fixture/update-branch.calls" ;; *) echo "unexpected gh call: $*" >&2; return 97 ;; esac; }
owned_rc=0; ci_update_branch 4894 0000000000000000000000000000000000000001 || owned_rc=$?
plain_rc=0; ci_update_branch 9 0000000000000000000000000000000000000002 || plain_rc=$?
unset -f gh
UNITS="$saved_units"
[[ "$(grep -c update-branch "$fixture/update-branch.calls")" == 1 && "$(cat "$fixture/update-branch.calls")" == *'pulls/9/update-branch'* ]] \
  || { echo "scheduler.test.sh: update-branch calls were $(tr '\n' '|' < "$fixture/update-branch.calls")" >&2; exit 1; }
(( owned_rc != 0 )) || { echo 'scheduler.test.sh: update-branch refusal returned success' >&2; exit 1; }
(( plain_rc == 0 )) || { echo 'scheduler.test.sh: an ordinary update-branch failed' >&2; exit 1; }
grep -Fq 'update-branch refused PR#4894: supervisor-owned hotfix lane' "$LOG" \
  || { echo 'scheduler.test.sh: update-branch refusal was not logged' >&2; exit 1; }
}
sched_run_case supervisor_owned_update_branch

sched_case_supervisor_owned_adopt() {
# A supervisor-owned ready-to-merge hotfix PR on a non-agent branch is never
# adopted: no pipeline-ci label event, no ci_adopt_head, approval kept. Without
# the skip this exact fixture adopts (see pipeline-ci-adoption).
new_tick_fixture supervisor-owned-adopt
enable_rule_lane_fixture
command git -C "$TF/repo" checkout -qb pr-hotfix-adopt
mkdir -p "$TF/repo/packages/fixture/src"
printf 'export const hotfixAdopted = true\n' > "$TF/repo/packages/fixture/src/index.ts"
command git -C "$TF/repo" add packages/fixture/src/index.ts
command git -C "$TF/repo" commit -qm 'hotfix lane source change'
adopt_head="$(command git -C "$TF/repo" rev-parse HEAD)"
command git -C "$TF/repo" push -q origin "$adopt_head:refs/pull/60/head"
printf '%s\n' "$adopt_head" > "$TF/pr-head-60"
command git -C "$TF/repo" checkout -q main
printf '%s\n' '{"databaseId":701,"attempt":1,"status":"completed","conclusion":"success","createdAt":"2026-10-29T00:00:00Z"}' > "$TF/run.json"
printf '%s\n' '{"required":["Enforce branch delivery policy","Required CI gates","Required contract gates"]}' > "$TF/required-pr-checks.json"
export REQUIRED_PR_CHECKS_FILE="$TF/required-pr-checks.json"
command jq '.auto_merge=true | .hotfix_lane.supervisor_owned=true' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
command jq --arg sha "$adopt_head" \
  '.units=[{id:"pr-4894",pr:60,lane:"pr",branch:"hotfix/4894",stage:"ready-to-merge",approved_sha:$sha,hotpatch:true,ready_since:1,history:[]}]' \
  "$TF/supervisor/autopi/units.json" > "$TF/units.tmp"
mv "$TF/units.tmp" "$TF/supervisor/autopi/units.json"
tick
if grep -Fq 'gh pr edit 60' "$TF/calls"; then
  echo 'scheduler.test.sh: the scheduler adopted a supervisor-owned hotfix PR' >&2; exit 1
fi
if grep -Fq 'update-branch' "$TF/calls"; then
  echo 'scheduler.test.sh: the scheduler updated the branch of a supervisor-owned hotfix PR' >&2; exit 1
fi
command jq -e --arg sha "$adopt_head" '
  .units[0].supervisor_owned == true and .units[0].ci_adopt_head == null
  and .units[0].stage == "ready-to-merge" and .units[0].approved_sha == $sha' \
  "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo "scheduler.test.sh: the supervisor-owned unit was modified by the merge lane ($(command jq -c '.units[0]' "$TF/supervisor/autopi/units.json"))" >&2; exit 1; }
export REQUIRED_PR_CHECKS_FILE="$test_env_root/required-pr-checks.json"
}
sched_run_case supervisor_owned_adopt

sched_case_supervisor_owned_merge() {
# Fresh post-adoption aggregate passes never release a supervisor-owned hotfix PR:
# the hotfix supervisor session merges it. Without the skip this exact fixture
# merges (see pipeline-ci-adoption's final tick).
new_tick_fixture supervisor-owned-merge
enable_rule_lane_fixture
command git -C "$TF/repo" checkout -qb pr-hotfix-merge
mkdir -p "$TF/repo/packages/fixture/src"
printf 'export const hotfixMerged = true\n' > "$TF/repo/packages/fixture/src/index.ts"
command git -C "$TF/repo" add packages/fixture/src/index.ts
command git -C "$TF/repo" commit -qm 'hotfix lane merge candidate'
merge_head="$(command git -C "$TF/repo" rev-parse HEAD)"
command git -C "$TF/repo" push -q origin "$merge_head:refs/pull/61/head"
printf '%s\n' "$merge_head" > "$TF/pr-head-61"
command git -C "$TF/repo" checkout -q main
printf '%s\n' '{"databaseId":701,"attempt":1,"status":"completed","conclusion":"success","createdAt":"2026-10-29T00:00:00Z"}' > "$TF/run.json"
printf '%s\n' '{"required":["Enforce branch delivery policy","Required CI gates","Required contract gates"]}' > "$TF/required-pr-checks.json"
export REQUIRED_PR_CHECKS_FILE="$TF/required-pr-checks.json"
printf 'fresh\n' > "$TF/pipeline-ci-adoption"
command jq '.auto_merge=true | .hotfix_lane.supervisor_owned=true' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
command jq --arg sha "$merge_head" \
  '.units=[{id:"pr-4894",pr:61,lane:"pr",branch:"hotfix/4894",stage:"ready-to-merge",approved_sha:$sha,hotpatch:true,ci_adopt_head:$sha,ci_adopt_at:"2026-10-29T00:00:00Z",ready_since:1,history:[]}]' \
  "$TF/supervisor/autopi/units.json" > "$TF/units.tmp"
mv "$TF/units.tmp" "$TF/supervisor/autopi/units.json"
tick
if grep -q '^merge 61$' "$TF/actions"; then
  echo 'scheduler.test.sh: the scheduler merged a supervisor-owned hotfix PR' >&2; exit 1
fi
if grep -Fq 'gh pr merge 61' "$TF/calls"; then
  echo 'scheduler.test.sh: a merge was attempted for a supervisor-owned hotfix PR' >&2; exit 1
fi
command jq -e --arg sha "$merge_head" '.units[0].supervisor_owned == true and .units[0].stage == "ready-to-merge" and .units[0].approved_sha == $sha' \
  "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo "scheduler.test.sh: the supervisor-owned unit left ready-to-merge ($(command jq -c '.units[0]' "$TF/supervisor/autopi/units.json"))" >&2; exit 1; }
export REQUIRED_PR_CHECKS_FILE="$test_env_root/required-pr-checks.json"
}
sched_run_case supervisor_owned_merge

sched_case_rule_lane() {
# One supervisor tick: unit rule-file diffs remain blocked, while supervisor rule-file
# diffs pass on syntax alone regardless of Rule-Replay trailers or report contents.
# Unavailable diffs and failed repair comments keep holding.
new_tick_fixture rule-lane
enable_rule_lane_fixture
touch "$TF/supervisor/test-evidence.jsonl"
command jq '.auto_merge=true | .batch_max=5' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
command git -C "$TF/repo" checkout -qb pr-rule-report
command jq '.auto_merge=true' "$TF/repo/engine/mac-autopilot/config.template.json" > "$TF/config.tmp"
mv "$TF/config.tmp" "$TF/repo/engine/mac-autopilot/config.template.json"
mkdir -p "$TF/repo/docs/agents/rule-replays"
printf '%s\n' '{"schema":"zf-control-rule-replay/v1","falseStops":[]}' > "$TF/repo/docs/agents/rule-replays/zero.json"
command git -C "$TF/repo" add engine/mac-autopilot/config.template.json docs/agents/rule-replays/zero.json
command git -C "$TF/repo" commit -qm 'adjust scheduler rule' -m 'Rule-Replay: docs/agents/rule-replays/zero.json'
rule_head="$(command git -C "$TF/repo" rev-parse HEAD)"
command git -C "$TF/repo" push -q origin "$rule_head:refs/pull/51/head"
command git -C "$TF/repo" show -s --format=%B "$rule_head" | grep -Fq 'Rule-Replay: docs/agents/rule-replays/zero.json'
printf '%s\n' "$rule_head" > "$TF/pr-head-51"
command git -C "$TF/repo" checkout -q main
command git -C "$TF/repo" push -q origin "$rule_head:refs/pull/53/head"
printf '%s\n' "$rule_head" > "$TF/pr-head-53"
# The same committed diff offered as the supervisor's own PR (#4548: let the diff through, then read the report).
command git -C "$TF/repo" push -q origin "$rule_head:refs/pull/55/head"
printf '%s\n' "$rule_head" > "$TF/pr-head-55"
printf '53\n' > "$TF/fail-pr-comment"

command git -C "$TF/repo" checkout -qb pr-rule-missing
command jq '.auto_merge=true' "$TF/repo/engine/mac-autopilot/config.template.json" > "$TF/config.tmp"
mv "$TF/config.tmp" "$TF/repo/engine/mac-autopilot/config.template.json"
command git -C "$TF/repo" add engine/mac-autopilot/config.template.json
command git -C "$TF/repo" commit -qm 'adjust scheduler rule without a report'
missing_head="$(command git -C "$TF/repo" rev-parse HEAD)"
command git -C "$TF/repo" push -q origin "$missing_head:refs/pull/56/head"
printf '%s\n' "$missing_head" > "$TF/pr-head-56"
command git -C "$TF/repo" checkout -q main

command git -C "$TF/repo" checkout -qb pr-rule-invalid
command jq '.auto_merge=true' "$TF/repo/engine/mac-autopilot/config.template.json" > "$TF/config.tmp"
mv "$TF/config.tmp" "$TF/repo/engine/mac-autopilot/config.template.json"
mkdir -p "$TF/repo/docs/agents/rule-replays"
printf '%s\n' '{"schema":"zf-control-rule-replay/v2","falseStops":[]}' > "$TF/repo/docs/agents/rule-replays/bad.json"
command git -C "$TF/repo" add engine/mac-autopilot/config.template.json docs/agents/rule-replays/bad.json
command git -C "$TF/repo" commit -qm 'adjust scheduler rule' -m 'Rule-Replay: docs/agents/rule-replays/bad.json'
invalid_head="$(command git -C "$TF/repo" rev-parse HEAD)"
command git -C "$TF/repo" push -q origin "$invalid_head:refs/pull/57/head"
printf '%s\n' "$invalid_head" > "$TF/pr-head-57"
command git -C "$TF/repo" checkout -q main

command git -C "$TF/repo" checkout -qb pr-rule-newstop
command jq '.auto_merge=true' "$TF/repo/engine/mac-autopilot/config.template.json" > "$TF/config.tmp"
mv "$TF/config.tmp" "$TF/repo/engine/mac-autopilot/config.template.json"
mkdir -p "$TF/repo/docs/agents/rule-replays"
printf '%s\n' '{"schema":"zf-control-rule-replay/v1","falseStops":[{"id":"a"},{"id":"b"},{"id":"c"}],"baseline":{"revision":"fixture"},"changedDecisions":[],"newFalseStops":[{"id":"n1"}]}' > "$TF/repo/docs/agents/rule-replays/newstop.json"
command git -C "$TF/repo" add engine/mac-autopilot/config.template.json docs/agents/rule-replays/newstop.json
command git -C "$TF/repo" commit -qm 'adjust scheduler rule' -m 'Rule-Replay: docs/agents/rule-replays/newstop.json'
newstop_head="$(command git -C "$TF/repo" rev-parse HEAD)"
command git -C "$TF/repo" push -q origin "$newstop_head:refs/pull/58/head"
printf '%s\n' "$newstop_head" > "$TF/pr-head-58"
command git -C "$TF/repo" checkout -q main

command git -C "$TF/repo" checkout -qb pr-rule-free
mkdir -p "$TF/repo/packages/fixture/src"
printf 'export const changed = true\n' > "$TF/repo/packages/fixture/src/index.ts"
command git -C "$TF/repo" add packages/fixture/src/index.ts
command git -C "$TF/repo" commit -qm 'change ordinary source'
clean_head="$(command git -C "$TF/repo" rev-parse HEAD)"
command git -C "$TF/repo" push -q origin "$clean_head:refs/pull/54/head"
printf '%s\n' "$clean_head" > "$TF/pr-head-54"
command git -C "$TF/repo" checkout -q main
base_main_sha="$(command git -C "$TF/repo" rev-parse HEAD)"
command jq '.batch_max=5' "$TF/repo/engine/mac-autopilot/config.template.json" > "$TF/config.tmp"
mv "$TF/config.tmp" "$TF/repo/engine/mac-autopilot/config.template.json"
command git -C "$TF/repo" add engine/mac-autopilot/config.template.json
command git -C "$TF/repo" commit -qm 'advance main with a rule path update'
advanced_main_sha="$(command git -C "$TF/repo" rev-parse HEAD)"
command git -C "$TF/repo" push -q origin "$advanced_main_sha:refs/heads/main"
printf '%s\n' "$advanced_main_sha" > "$TF/main-sha"
[[ "$(command git -C "$TF/repo" merge-base "$advanced_main_sha" "$clean_head")" == "$base_main_sha" ]] \
  || { echo 'scheduler.test.sh: rule-free PR branch point is not the expected pre-advance main' >&2; exit 1; }
command git -C "$TF/repo" diff --name-only "$advanced_main_sha" "$clean_head" \
  | grep -Fxq 'engine/mac-autopilot/config.template.json' \
  || { echo 'scheduler.test.sh: fixture does not expose main drift in a two-point diff' >&2; exit 1; }

command jq -cn --arg bad "$rule_head" --arg clean "$clean_head" --arg missing "$(printf '%040x' 52)" \
  --arg no_report "$missing_head" --arg bad_report "$invalid_head" --arg newstop "$newstop_head" '{units:[
  {id:"pr-4548",issue:4548,pr:51,lane:"pr",branch:"agent/issue-4548",stage:"ready-to-merge",approved_sha:$bad,ready_since:1,history:[]},
  {id:"pr-4550",issue:4550,pr:52,lane:"pr",branch:"agent/issue-4550",stage:"ready-to-merge",approved_sha:$missing,ready_since:2,history:[]},
  {id:"pr-4551",issue:4551,pr:53,lane:"pr",branch:"agent/issue-4551",stage:"ready-to-merge",approved_sha:$bad,ready_since:3,history:[]},
  {id:"pr-4552",issue:4552,pr:54,lane:"pr",branch:"agent/issue-4552",stage:"ready-to-merge",approved_sha:$clean,ready_since:4,history:[]},
  {id:"pr-4553",issue:4553,pr:55,lane:"pr",branch:"supervisor/rule-4484",stage:"ready-to-merge",approved_sha:$bad,ready_since:5,history:[],ci_adopt_head:$bad,ci_adopt_at:"2026-10-29T00:00:00Z"},
  {id:"pr-4554",issue:4554,pr:56,lane:"pr",branch:"supervisor/miss-4548",stage:"ready-to-merge",approved_sha:$no_report,ready_since:6,history:[],ci_adopt_head:$no_report,ci_adopt_at:"2026-10-29T00:00:00Z"},
  {id:"pr-4555",issue:4555,pr:57,lane:"pr",branch:"supervisor/bad-4548",stage:"ready-to-merge",approved_sha:$bad_report,ready_since:7,history:[],ci_adopt_head:$bad_report,ci_adopt_at:"2026-10-29T00:00:00Z"},
  {id:"pr-4556",issue:4556,pr:58,lane:"pr",branch:"supervisor/newstop-4548",stage:"ready-to-merge",approved_sha:$newstop,ready_since:8,history:[],ci_adopt_head:$newstop,ci_adopt_at:"2026-10-29T00:00:00Z"}
]}' > "$TF/supervisor/autopi/units.json"
ZF_AGENT_NAME=supervisor tick

command jq -e --arg bad "$rule_head" --arg clean "$clean_head" --arg no_report "$missing_head" \
  --arg bad_report "$invalid_head" --arg newstop "$newstop_head" '
  ([.units[] | select(.pr==51)][0] | .stage=="supervisor-review" and .approved_sha==$bad and .rule_lane_commented_sha==$bad)
  and ([.units[] | select(.pr==52)][0] | .stage=="ready-to-merge")
  and ([.units[] | select(.pr==53)][0] | .stage=="supervisor-review" and (.rule_lane_commented_sha // null)==null)
  and ([.units[] | select(.pr==54)][0] | .stage=="merged" and .approved_sha==$clean)
  and ([.units[] | select(.pr==55)][0] | .stage=="merged" and .approved_sha==$bad)
  and ([.units[] | select(.pr==56)][0] | .stage=="merged" and .approved_sha==$no_report)
  and ([.units[] | select(.pr==57)][0] | .stage=="merged" and .approved_sha==$bad_report)
  and ([.units[] | select(.pr==58)][0] | .stage=="merged" and .approved_sha==$newstop)
' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo 'scheduler.test.sh: rule-lane did not route each PR per the CTO ruling' >&2; exit 1; }
for rejected_pr in 51 52 53; do
  if grep -q "^merge $rejected_pr$" "$TF/actions"; then
    echo "scheduler.test.sh: scheduler merged blocked PR $rejected_pr" >&2; exit 1
  fi
done
grep -q '^merge 54$' "$TF/actions" \
  || { echo 'scheduler.test.sh: scheduler did not merge the rule-free PR' >&2; exit 1; }
grep -q '^merge 55$' "$TF/actions" \
  || { echo 'scheduler.test.sh: scheduler did not merge the supervisor rule PR with a valid report' >&2; exit 1; }
for accepted_pr in 56 57 58; do
  grep -q "^merge $accepted_pr$" "$TF/actions" \
    || { echo "scheduler.test.sh: syntax-valid supervisor rule PR $accepted_pr did not merge without report validation" >&2; exit 1; }
done
grep -Fq 'pr comment 51 --body 规则改动由 supervisor 落地并通过语法检查；unit PR 即使带回放报告也会拒绝。' "$TF/actions" \
  || { echo 'scheduler.test.sh: rejected rule PR did not receive the direct-main repair explanation' >&2; exit 1; }
grep -Fq 'rule-lane: repair comment failed PR#53' "$TF/supervisor/autopi/scheduler.log" \
  || { echo 'scheduler.test.sh: failed repair comment was not logged while the PR stayed held' >&2; exit 1; }
grep -Fq 'supervisor-review unit=pr-4548: PR#51 改到规则文件' "$TF/supervisor/autopi/scheduler.log" \
  || { echo 'scheduler.test.sh: unit rule rejection did not move the unit to the supervisor queue' >&2; exit 1; }
grep -Fq 'supervisor-review unit=pr-4551: PR#53 改到规则文件' "$TF/supervisor/autopi/scheduler.log" \
  || { echo 'scheduler.test.sh: comment-failure rejection did not move the unit to the supervisor queue' >&2; exit 1; }
grep -Fq 'merge skipped PR#52 (rule diff unavailable)' "$TF/supervisor/autopi/scheduler.log" \
  || { echo 'scheduler.test.sh: unavailable PR diff did not keep the candidate out of merge' >&2; exit 1; }
grep -Eq 'git fetch -q --no-tags origin .*\+refs/pull/51/head:refs/autopi/merge-candidates/' "$TF/calls" \
  || { echo 'scheduler.test.sh: merge lane did not fetch the exact PR head for rule-lane' >&2; exit 1; }
grep -Eq 'git fetch -q --no-tags origin .*\+refs/pull/52/head:refs/autopi/merge-candidates/' "$TF/calls" \
  || { echo 'scheduler.test.sh: merge lane did not observe the unavailable PR head' >&2; exit 1; }
grep -Eq 'gh pr merge 54 --squash --repo [^ ]+ --match-head-commit' "$TF/calls" \
  || { echo 'scheduler.test.sh: ordinary merge did not pass through gh-shim' >&2; exit 1; }
grep -Eq 'gh pr merge 55 --squash --repo [^ ]+ --match-head-commit' "$TF/calls" \
  || { echo 'scheduler.test.sh: supervisor rule merge did not pass through gh-shim' >&2; exit 1; }
grep -Fq 'rule-lane: decision=unit-reject refused=rule-files actor=unit:agent/issue-4548 touched=1 files=engine/mac-autopilot/config.template.json' \
  "$TF/supervisor/autopi/scheduler.log" \
  || { echo 'scheduler.test.sh: scheduler log omitted the unit rule rejection event' >&2; exit 1; }
grep -Fq 'rule-lane: decision=unit-reject refused=rule-files actor=unit:agent/issue-4551 touched=1 files=engine/mac-autopilot/config.template.json' \
  "$TF/supervisor/autopi/scheduler.log" \
  || { echo 'scheduler.test.sh: scheduler log omitted the comment-failure rejection event' >&2; exit 1; }
grep -Fq 'rule-lane: decision=pass actor=unit touched=0' "$TF/supervisor/autopi/scheduler.log" \
  || { echo 'scheduler.test.sh: a unit branch did not keep its unit actor under the supervisor tick' >&2; exit 1; }
grep -Fq 'rule-lane: decision=rule-lane actor=supervisor touched=1 check=syntax' "$TF/supervisor/autopi/scheduler.log" \
  || { echo 'scheduler.test.sh: supervisor rule PR did not pass the syntax-only rule lane' >&2; exit 1; }
}
sched_run_case rule_lane

sched_case_high_cache_lifetime() {
# A real scheduler tick dispatches a high-cache unit while its rounds and wall
# clock are within #4363's stop-loss. Lifetime raw tokens remain a metric, not a
# budget hold (#4486).
new_tick_fixture high-cache-lifetime
command jq '.max_workers=1' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
write_started="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
spend_log_started="$(date -u -d '5 minutes ago' +%Y%m%dT%H%M%SZ)"
printf 'VERDICT: NOT_READY\nF1 fixture repair\n' > "$TF/supervisor/prior.md"
command jq -cn --arg at "$write_started" '{units:[{
  id:"pr-9701",issue:9701,pr:9701,lane:"pr",title:"high cached token reads",
  branch:"fix/token-fixture",stage:"repair-pending",review_report:"prior.md",
  history:[{stage:"write-start",at:$at}]}]}' > "$TF/supervisor/autopi/units.json"
cat > "$TF/supervisor/impl-pr-9701-$spend_log_started.worker.log" <<'JSONL'
{"type":"pipeline.execution","mode":"fresh"}
{"type":"turn.completed","usage":{"input_tokens":40000000,"cached_input_tokens":38963245,"output_tokens":0}}
JSONL
touch "$TF/allow-dispatch" "$TF/worker-alive"
tick
command jq -e '
  .units[0].stage == "repair"
  and ([.units[0].history[] | select(.stage=="supervisor-budget-park")] | length) == 0
  and ((.units[0].note // "") | contains("budget") | not)
' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo 'not ok - scheduler.test.sh: tick parked or budget-noted a high-cache unit inside the rounds+wall limit' >&2; exit 1; }
command jq -e 'any(.workers[]; .unit=="pr-9701" and .type=="repair" and .harvested!=true)' \
  "$TF/supervisor/autopi/workers.json" >/dev/null \
  || { echo 'not ok - scheduler.test.sh: tick did not dispatch the high-cache repair through its worker lane' >&2; exit 1; }
if grep -Eq 'BUDGET-STOP|BUDGET-DEFER' "$TF/supervisor/autopi/scheduler.log"; then
  echo 'not ok - scheduler.test.sh: token accounting emitted a stop/defer event for an in-budget unit' >&2; exit 1
fi
if grep -Fq 'issue comment 9701' "$TF/actions"; then
  echo 'not ok - scheduler.test.sh: tick emitted a budget comment for an in-budget unit' >&2; exit 1
fi
grep -Eq 'repos/\{owner\}/\{repo\}/pulls/9701( |$)' "$TF/calls" \
  || { echo 'not ok - scheduler.test.sh: high-cache tick bypassed the guarded gh-shim' >&2; exit 1; }
}
sched_run_case high_cache_lifetime

sched_case_config_reconcile() {
# A real paused tick reports a runtime drift before replacing it. The next
# matching tick neither re-emits the event nor changes the selected config.
new_tick_fixture config-reconcile
touch "$TF/pause"
tick
[[ ! -e "$TF/agent-home/supervisor-inbox" ]] || { echo 'scheduler.test.sh: matching config emitted a drift event' >&2; exit 1; }
touch "$TF/config-drift"
command jq '.max_workers=6' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
tick
command jq -e '.max_workers == 0' "$TF/supervisor/autopi/config.json" >/dev/null || { echo 'scheduler.test.sh: tick did not restore the repository config' >&2; exit 1; }
grep -Fq 'config-reconcile keys=max_workers' "$TF/supervisor/autopi/scheduler.log" || { echo 'scheduler.test.sh: tick log omitted the drift event' >&2; exit 1; }
grep -Fq 'config-reconcile' "$TF/agent-home/supervisor-inbox" || { echo 'scheduler.test.sh: tick did not report drift to the supervisor inbox' >&2; exit 1; }
grep -Fq 'max_workers' "$TF/agent-home/supervisor-inbox" || { echo 'scheduler.test.sh: inbox event omitted the config diff' >&2; exit 1; }
[[ "$(grep -c 'config-reconcile' "$TF/agent-home/supervisor-inbox")" == 1 ]] || { echo 'scheduler.test.sh: tick repeated an already reconciled drift event' >&2; exit 1; }
printf '{invalid json' > "$TF/supervisor/autopi/config.json"
tick
command jq -e '.max_workers == 0' "$TF/supervisor/autopi/config.json" >/dev/null || { echo 'scheduler.test.sh: tick did not replace invalid runtime JSON' >&2; exit 1; }
grep -Fq 'config-reconcile keys=invalid-json' "$TF/supervisor/autopi/scheduler.log" || { echo 'scheduler.test.sh: invalid config was not logged as drift' >&2; exit 1; }
[[ "$(grep -c 'config-reconcile' "$TF/agent-home/supervisor-inbox")" == 2 ]] || { echo 'scheduler.test.sh: invalid config drift event missing' >&2; exit 1; }
rm -rf "$TF/agent-home/logs"
touch "$TF/agent-home/logs"
command jq '.max_workers=6' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
if tick; then
  echo 'scheduler.test.sh: tick overwrote drift without an inbox event' >&2
  exit 1
fi
command jq -e '.max_workers == 6' "$TF/supervisor/autopi/config.json" >/dev/null || { echo 'scheduler.test.sh: failed inbox append still changed runtime config' >&2; exit 1; }
rm "$TF/agent-home/logs"
mkdir "$TF/agent-home/logs"
tick
command jq -e '.max_workers == 0' "$TF/supervisor/autopi/config.json" >/dev/null || { echo 'scheduler.test.sh: tick did not retry config reconciliation' >&2; exit 1; }
[[ "$(grep -c 'config-reconcile' "$TF/agent-home/supervisor-inbox")" == 3 ]] || { echo 'scheduler.test.sh: drift retry did not emit its event' >&2; exit 1; }
tick
[[ "$(grep -c 'config-reconcile' "$TF/agent-home/supervisor-inbox")" == 3 ]] || { echo 'scheduler.test.sh: unchanged config emitted a duplicate drift event' >&2; exit 1; }
}
sched_run_case config_reconcile

sched_case_main_red_superseded() {
# A green descendant main SHA supersedes an unstarted main-red unit before dispatch.
new_tick_fixture main-red-superseded
main_red_failed_sha="$(printf '%040x' 99)"
main_red_green_sha="$(cat "$TF/main-sha")"
main_red_id="main-red-${main_red_failed_sha:0:9}"
echo '{"databaseId":701,"attempt":1,"status":"completed","conclusion":"success","createdAt":"2026-10-29T00:00:00Z"}' > "$TF/run.json"
command jq -n --arg sha "$main_red_green_sha" \
  '[{headSha:$sha,status:"completed",conclusion:"success",createdAt:"2026-10-29T00:00:00Z"}]' \
  > "$TF/main-suites.json"
printf '%s %s\n' "$main_red_failed_sha" "$main_red_green_sha" > "$TF/ancestry.tsv"
printf '%s %s\n' "$main_red_green_sha" "$main_red_green_sha" >> "$TF/ancestry.tsv"
command jq '.max_workers=1' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
command jq -n --arg id "$main_red_id" --arg failed "$main_red_failed_sha" \
  '{units:[{id:$id,main_red:true,critical:true,ci_sha:$failed,lane:"direct-main",branch:("agent/"+$id),task:"fix the red Pipeline suite",footprint:[],stage:"implement-pending",history:[]}]}' \
  > "$TF/supervisor/autopi/units.json"
tick
command jq -e --arg id "$main_red_id" --arg sha "$main_red_green_sha" '
  any(.units[]; .id==$id and .stage=="closed"
    and any(.history[]; .stage=="superseded" and (.result | contains($sha))))
' "$TF/supervisor/autopi/units.json" >/dev/null || {
  cat "$TF/tick.out" >&2; echo 'scheduler.test.sh: green descendant main SHA did not supersede the pending main-red unit' >&2
  cat "$TF/supervisor/autopi/units.json" "$TF/supervisor/autopi/workers.json" "$TF/main-suites.json" "$TF/ancestry.tsv" >&2
  cat "$TF/supervisor/autopi/scheduler.log" "$TF/calls" >&2
  exit 1
}
command jq -e --arg id "$main_red_id" 'all(.workers[]; .unit!=$id)' "$TF/supervisor/autopi/workers.json" >/dev/null
! grep -Fq "unit=$main_red_id" "$TF/tick.out" || { cat "$TF/tick.out" >&2; echo 'scheduler.test.sh: superseded main-red unit was dispatched' >&2; exit 1; }

# An in-progress fixer is untouched even when main later has a green Pipeline suites run.
new_tick_fixture main-red-running
main_red_failed_sha="$(printf '%040x' 99)"
main_red_id="main-red-${main_red_failed_sha:0:9}"
main_red_pending_worker_id="${main_red_id}-pending-worker"
echo '{"databaseId":701,"attempt":1,"status":"completed","conclusion":"success","createdAt":"2026-10-29T00:00:00Z"}' > "$TF/run.json"
main_red_green_sha="$(cat "$TF/main-sha")"
command jq -n --arg sha "$main_red_green_sha" \
  '[{headSha:$sha,status:"completed",conclusion:"success",createdAt:"2026-10-29T00:00:00Z"}]' \
  > "$TF/main-suites.json"
touch "$TF/worker-alive"
command jq -n --arg id "$main_red_id" --arg failed "$main_red_failed_sha" \
  --arg pending "$main_red_pending_worker_id" \
  '{units:[
    {id:$id,main_red:true,ci_sha:$failed,lane:"direct-main",branch:("agent/"+$id),task:"fix the red Pipeline suite",footprint:[],stage:"implement",history:[]},
    {id:$pending,main_red:true,ci_sha:$failed,lane:"direct-main",branch:("agent/"+$pending),task:"fix the red Pipeline suite",footprint:[],stage:"implement-pending",history:[]}
  ]}' \
  > "$TF/supervisor/autopi/units.json"
command jq -n --arg id "$main_red_id" --arg pending "$main_red_pending_worker_id" \
  '{workers:[
    {pid:999999999,unit:$id,type:"implement",log:"running.log",report:"running.md",started:"2026-10-29T00:00:00Z",harvested:false},
    {pid:999999998,unit:$pending,type:"implement",log:"pending-worker.log",report:"pending-worker.md",started:"2026-10-29T00:00:00Z",harvested:false}
  ]}' \
  > "$TF/supervisor/autopi/workers.json"
tick
command jq -e --arg id "$main_red_id" --arg pending "$main_red_pending_worker_id" '
  any(.units[]; .id==$id and .stage=="implement" and all(.history[]?; .stage!="superseded"))
  and any(.units[]; .id==$pending and .stage=="implement-pending" and all(.history[]?; .stage!="superseded"))
' "$TF/supervisor/autopi/units.json" >/dev/null
command jq -e --arg id "$main_red_id" --arg pending "$main_red_pending_worker_id" '
  [.workers[] | select((.unit==$id or .unit==$pending) and .harvested==false)] | length==2
' "$TF/supervisor/autopi/workers.json" >/dev/null

# The latest Pipeline suites attempt for a SHA controls its result; the older green rerun and
# the failing SHA's own green rerun are not newer green main evidence.
new_tick_fixture main-red-no-green
main_red_failed_sha="$(printf '%040x' 99)"
main_red_id="main-red-${main_red_failed_sha:0:9}"
echo '{"databaseId":701,"attempt":1,"status":"in_progress","conclusion":null,"createdAt":"2026-10-29T00:00:00Z"}' > "$TF/run.json"
command jq -n --arg failed "$main_red_failed_sha" --arg main "$(cat "$TF/main-sha")" \
  '[
    {headSha:$failed,status:"completed",conclusion:"success",createdAt:"2026-10-29T00:00:00Z"},
    {headSha:$main,status:"completed",conclusion:"success",createdAt:"2026-10-29T00:00:00Z"},
    {headSha:$main,status:"in_progress",conclusion:null,createdAt:"2026-10-29T00:01:00Z"}
  ]' > "$TF/main-suites.json"
command jq -n --arg id "$main_red_id" --arg failed "$main_red_failed_sha" \
  '{units:[{id:$id,main_red:true,ci_sha:$failed,lane:"direct-main",branch:("agent/"+$id),task:"fix the red Pipeline suite",footprint:[],stage:"implement-pending",history:[]}]}' \
  > "$TF/supervisor/autopi/units.json"
tick
command jq -e --arg id "$main_red_id" '
  any(.units[]; .id==$id and .stage=="implement-pending" and all(.history[]?; .stage!="superseded"))
' "$TF/supervisor/autopi/units.json" >/dev/null

# A green run from a commit outside the current main history cannot supersede the unit.
new_tick_fixture main-red-detached-green
main_red_failed_sha="$(printf '%040x' 99)"
main_red_detached_sha="$(printf '%040x' 101)"
main_red_id="main-red-${main_red_failed_sha:0:9}"
command jq -n --arg id "$main_red_id" --arg failed "$main_red_failed_sha" \
  '{units:[{id:$id,main_red:true,ci_sha:$failed,lane:"direct-main",branch:("agent/"+$id),task:"fix the red Pipeline suite",footprint:[],stage:"implement-pending",history:[]}]}' \
  > "$TF/supervisor/autopi/units.json"
command jq -n --arg sha "$main_red_detached_sha" \
  '[{headSha:$sha,status:"completed",conclusion:"success",createdAt:"2026-10-29T00:00:00Z"}]' \
  > "$TF/main-suites.json"
printf '%s %s\n' "$main_red_failed_sha" "$main_red_detached_sha" > "$TF/ancestry.tsv"
tick
command jq -e --arg id "$main_red_id" '
  any(.units[]; .id==$id and .stage=="implement-pending" and all(.history[]?; .stage!="superseded"))
' "$TF/supervisor/autopi/units.json" >/dev/null

}
sched_run_case main_red_superseded

sched_case_main_red_ci_unpark() {
# A PR red on check names that also failed on main is held without invalidating
# its approval, then resumed with a fresh update-branch request after main is fixed.
new_tick_fixture main-red-ci-unpark
command jq '.auto_merge=true | .batch_max=1' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
main_red_failed_sha="$(printf '%040x' 99)"
main_red_green_sha="$(printf '%040x' 100)"
main_red_pr_head="$(printf '%040x' 77)"
main_red_id="main-red-${main_red_failed_sha:0:9}"
printf '%s\n' "$main_red_failed_sha" > "$TF/main-sha"
printf '%s\n' "$main_red_pr_head" > "$TF/pr-head-77"
printf '%s\n' "$main_red_pr_head" > "$TF/fetched-head"
printf '{"check_runs":[{"name":"Touched packages PR gate","conclusion":"failure"},{"name":"Repo-path regression PR gate","conclusion":"failure"}]}' > "$TF/main-check-runs.json"
printf '%s\n' '{"databaseId":701,"attempt":1,"status":"completed","conclusion":"failure","createdAt":"2026-11-02T11:17:00Z"}' > "$TF/run.json"
command jq -n --arg sha "$main_red_failed_sha" \
  '[{headSha:$sha,status:"completed",conclusion:"failure",createdAt:"2026-11-02T11:17:00Z",databaseId:700,attempt:1}]' \
  > "$TF/main-suites.json"
printf '%s %s\n%s %s\n' "$main_red_failed_sha" "$main_red_green_sha" "$main_red_green_sha" "$main_red_green_sha" > "$TF/ancestry.tsv"
command jq -n --arg head "$main_red_pr_head" \
  '[{number:77,headRefName:"feature/77",headRefOid:$head,isDraft:false,mergeable:"MERGEABLE",title:"fixture",body:"",labels:[],statusCheckRollup:[
    {__typename:"CheckRun",name:"Touched packages PR gate",detailsUrl:"",startedAt:"2026-11-02T11:17:00Z",status:"COMPLETED",conclusion:"FAILURE"},
    {__typename:"CheckRun",name:"Repo-path regression PR gate",detailsUrl:"",startedAt:"2026-11-02T11:17:00Z",status:"COMPLETED",conclusion:"FAILURE"}
  ]}]' > "$TF/pr-census.json"
command jq -n --arg redid "$main_red_id" --arg red "$main_red_failed_sha" --arg head "$main_red_pr_head" \
  '{units:[
    {id:$redid,main_red:true,ci_sha:$red,lane:"direct-main",task:"fix the red main checks",stage:"implement-pending",history:[]},
    {id:"pr-77",pr:77,branch:"agent/issue-77",lane:"pr",lane_policy:"unknown",stage:"ready-to-merge",approved_sha:$head,ready_since:1,history:[]}
  ]}' > "$TF/supervisor/autopi/units.json"
tick
command jq -e --arg red "$main_red_failed_sha" --arg head "$main_red_pr_head" '
  ([.units[] | select(.id=="pr-77")][0]
    | .stage=="parked" and .parked_reason=="main-red" and .parked_main_red_sha==$red
      and .parked_from_stage=="ready-to-merge" and .approved_sha==$head)
  and ([.units[] | select(.id=="pr-77")][0].history | any(.[]; .stage=="ci-main-red-park"))
' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { cat "$TF/tick.out" >&2; echo 'scheduler.test.sh: matching main-red CI was treated as a PR failure' >&2; exit 1; }
if grep -Fq 'rerun 701' "$TF/actions"; then
  echo 'scheduler.test.sh: PR CI was rerun while its matching main check was still red' >&2; exit 1
fi

# Only a newer green descendant resolves main red. The unit returns to its prior
# stage and the merge lane asks GitHub to update the branch, which starts fresh CI.
printf '%s\n' "$main_red_green_sha" > "$TF/main-sha"
command jq -n --arg sha "$main_red_green_sha" \
  '[{headSha:$sha,status:"completed",conclusion:"success",createdAt:"2026-11-02T12:00:00Z",databaseId:702,attempt:1}]' \
  > "$TF/main-suites.json"
tick
command jq -e --arg id "$main_red_id" --arg sha "$main_red_green_sha" --arg head "$main_red_pr_head" '
  any(.units[]; .id==$id and .stage=="closed" and .resolved_main_sha==$sha)
  and ([.units[] | select(.id=="pr-77")][0]
    | .stage=="ready-to-merge" and .approved_sha==$head and .parked_reason==null
      and .parked_main_red_sha==null and .ci_rerun_sha==$head
      and any(.history[]; .stage=="main-red-unpark"))
' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { cat "$TF/tick.out" >&2; echo 'scheduler.test.sh: green main did not resume the parked PR at its prior stage' >&2; exit 1; }
grep -Fq 'pulls/77/update-branch' "$TF/calls" \
  || { cat "$TF/calls" >&2; echo 'scheduler.test.sh: resumed PR did not request a fresh CI run through update-branch' >&2; exit 1; }

# A red unit parked as its own CI failure stays parked when main is green; only
# the explicit main-red cause is eligible for automatic resumption.
new_tick_fixture main-green-own-ci-stays-parked
same_red_sha="$(printf '%040x' 99)"
same_green_sha="$(printf '%040x' 100)"
same_red_id="main-red-${same_red_sha:0:9}"
printf '%s\n' "$same_green_sha" > "$TF/main-sha"
command jq -n --arg sha "$same_green_sha" \
  '[{headSha:$sha,status:"completed",conclusion:"success",createdAt:"2026-11-02T12:00:00Z",databaseId:702,attempt:2}]' \
  > "$TF/main-suites.json"
printf '%s %s\n%s %s\n' "$same_red_sha" "$same_green_sha" "$same_green_sha" "$same_green_sha" > "$TF/ancestry.tsv"
command jq -n --arg id "$same_red_id" --arg red "$same_red_sha" --arg green "$same_green_sha" \
  '{units:[
    {id:$id,main_red:true,ci_sha:$red,lane:"direct-main",task:"fix the red main checks",stage:"closed",history:[]},
    {id:"pr-own-red",pr:78,lane:"pr",stage:"parked",parked_reason:"ci-red",parked_from_stage:"ready-to-merge",history:[{stage:"ci-test-red",result:"Touched packages PR gate"}]}
  ]}' > "$TF/supervisor/autopi/units.json"
tick
command jq -e --arg id "$same_red_id" --arg green "$same_green_sha" '
  any(.units[]; .id==$id and .stage=="closed" and .resolved_main_sha==$green and .resolved_main_at=="2026-11-02T12:00:00Z")
  and any(.units[]; .id=="pr-own-red" and .stage=="parked" and .parked_reason=="ci-red")
' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo 'scheduler.test.sh: legacy main-red close was not backfilled or main green released a unit parked for its own CI red' >&2; exit 1; }

# A PR result processed after main is green only belongs to the old main-red
# event when its failing checks started before the recorded green run.
new_tick_fixture main-green-ci-started-after-resolution
command jq '.auto_merge=true | .batch_max=1' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
late_red_sha="$(printf '%040x' 99)"
late_green_sha="$(printf '%040x' 100)"
late_pr_head="$(printf '%040x' 77)"
late_red_id="main-red-${late_red_sha:0:9}"
printf '%s\n' "$late_green_sha" > "$TF/main-sha"
printf '%s\n' "$late_pr_head" > "$TF/pr-head-77"
printf '%s\n' "$late_pr_head" > "$TF/fetched-head"
late_failed_names='Repo-path regression PR gate,Touched packages PR gate'
late_checked="${late_pr_head}:${late_failed_names}"
printf '{"check_runs":[{"name":"Touched packages PR gate","conclusion":"failure"},{"name":"Repo-path regression PR gate","conclusion":"failure"}]}' > "$TF/main-check-runs.json"
command jq -n --arg sha "$late_green_sha" \
  '[{headSha:$sha,status:"completed",conclusion:"success",createdAt:"2026-11-02T12:00:00Z",databaseId:702,attempt:1}]' \
  > "$TF/main-suites.json"
printf '%s %s\n%s %s\n' "$late_red_sha" "$late_green_sha" "$late_green_sha" "$late_green_sha" > "$TF/ancestry.tsv"
printf '%s\n' '{"databaseId":701,"attempt":1,"status":"completed","conclusion":"failure","createdAt":"2026-11-02T12:20:00Z"}' > "$TF/run.json"
command jq -n '{"701":[
  {name:"Touched packages PR gate",status:"completed",conclusion:"failure",steps:[{name:"Run touched package tests",status:"completed",conclusion:"failure"}]},
  {name:"Repo-path regression PR gate",status:"completed",conclusion:"failure",steps:[{name:"Run repo-path regression tests",status:"completed",conclusion:"failure"}]}]}' \
  > "$TF/ci-admission-jobs.json"
command jq -n --arg id "$late_red_id" --arg red "$late_red_sha" --arg green "$late_green_sha" --arg head "$late_pr_head" --arg checked "$late_checked" \
  '{units:[{id:$id,main_red:true,ci_sha:$red,resolved_main_sha:$green,resolved_main_at:"2026-11-02T12:00:00Z",lane:"direct-main",stage:"closed",history:[]},
    {id:"pr-late-red",pr:77,branch:"agent/issue-77",lane:"pr",lane_policy:"unknown",stage:"ready-to-merge",approved_sha:$head,ci_rerun_sha:$head,ci_test_checked:$checked,stale_base_hop_used:true,ready_since:1,history:[]}]}' \
  > "$TF/supervisor/autopi/units.json"
command jq -n --arg head "$late_pr_head" \
  '[{number:77,headRefName:"feature/77",headRefOid:$head,isDraft:false,mergeable:"MERGEABLE",title:"fixture",body:"",labels:[],statusCheckRollup:[
    {__typename:"CheckRun",name:"Touched packages PR gate",detailsUrl:"",startedAt:"2026-11-02T12:20:00Z",status:"COMPLETED",conclusion:"FAILURE"},
    {__typename:"CheckRun",name:"Repo-path regression PR gate",detailsUrl:"",startedAt:"2026-11-02T12:20:00Z",status:"COMPLETED",conclusion:"FAILURE"}
  ]}]' > "$TF/pr-census.json"
tick
command jq -e --arg id "$late_red_id" '
  any(.units[]; .id==$id and .stage=="closed" and .resolved_main_sha!=null)
  and any(.units[]; .id=="pr-late-red" and .stage=="repair-pending" and .parked_reason==null)
' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { cat "$TF/tick.out" >&2; echo 'scheduler.test.sh: a CI red started after main was green was attributed to main-red' >&2; exit 1; }

# Main-red recovery must leave every other parked reason alone.
new_tick_fixture main-red-unpark-preserves-other-reasons
other_red_sha="$(printf '%040x' 99)"
other_green_sha="$(printf '%040x' 100)"
other_red_id="main-red-${other_red_sha:0:9}"
command jq -n --arg sha "$other_green_sha" \
  '[{headSha:$sha,status:"completed",conclusion:"success",createdAt:"2026-11-02T12:00:00Z",databaseId:702,attempt:1}]' \
  > "$TF/main-suites.json"
printf '%s %s\n%s %s\n' "$other_red_sha" "$other_green_sha" "$other_green_sha" "$other_green_sha" > "$TF/ancestry.tsv"
command jq -n --arg id "$other_red_id" --arg red "$other_red_sha" --arg green "$other_green_sha" \
  '{units:[
    {id:$id,main_red:true,ci_sha:$red,lane:"direct-main",task:"fix the red main checks",stage:"implement-pending",history:[]},
    {id:"pr-supervisor-park",pr:79,stage:"parked",parked_reason:"supervisor",parked_main_red_sha:$red,parked_from_stage:"repair-pending",history:[]}
  ]}' > "$TF/supervisor/autopi/units.json"
tick
command jq -e --arg id "$other_red_id" --arg green "$other_green_sha" '
  any(.units[]; .id==$id and .stage=="closed" and .resolved_main_sha==$green)
  and any(.units[]; .id=="pr-supervisor-park" and .stage=="parked" and .parked_reason=="supervisor" and .parked_from_stage=="repair-pending")
' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo 'scheduler.test.sh: resolving main red changed a unit parked for another reason' >&2; exit 1; }

# Refill no more than the merge lane's batch_max*3 candidate window in one tick;
# the persisted resolved SHA lets the remaining units resume on the next tick.
new_tick_fixture main-red-ci-unpark-cap
command jq '.batch_max=1' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
cap_red_sha="$(printf '%040x' 99)"
cap_green_sha="$(printf '%040x' 100)"
cap_red_id="main-red-${cap_red_sha:0:9}"
printf '%s\n' "$cap_green_sha" > "$TF/main-sha"
command jq -n --arg sha "$cap_green_sha" \
  '[{headSha:$sha,status:"completed",conclusion:"success",createdAt:"2026-11-02T12:00:00Z",databaseId:702,attempt:1}]' \
  > "$TF/main-suites.json"
printf '%s %s\n%s %s\n' "$cap_red_sha" "$cap_green_sha" "$cap_green_sha" "$cap_green_sha" > "$TF/ancestry.tsv"
command jq -n --arg id "$cap_red_id" --arg red "$cap_red_sha" --arg green "$cap_green_sha" \
  '{units:([{id:$id,main_red:true,ci_sha:$red,resolved_main_sha:$green,lane:"direct-main",stage:"closed",history:[]}]
    + [range(1;5) as $n | {id:("pr-cap-"+($n|tostring)),pr:$n,stage:"parked",parked_reason:"main-red",parked_main_red_sha:$red,parked_from_stage:"ready-to-merge",history:[]}])}' \
  > "$TF/supervisor/autopi/units.json"
tick
command jq -e '[.units[] | select(.stage=="ready-to-merge" and (.id|startswith("pr-cap-")))] | length==3' \
  "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo 'scheduler.test.sh: main-red recovery exceeded or missed the merge lane per-tick cap' >&2; exit 1; }
tick
command jq -e '[.units[] | select(.parked_reason==null and .stage=="ready-to-merge" and (.id|startswith("pr-cap-")))] | length==4' \
  "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo 'scheduler.test.sh: remaining main-red units did not resume on the next bounded tick' >&2; exit 1; }
}
sched_run_case main_red_ci_unpark

sched_case_body_blocked() {
# A real scheduler tick reads the issue's Blocked by section, parks an open
# predecessor before write-start, and reuses the DEP_CHECK_SECONDS state cache.
new_tick_fixture body-blocked
export DEP_CHECK_SECONDS=600
command jq '.max_workers=1' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
touch "$TF/allow-dispatch"
body_task='implement issue #9902

--- issue 正文（任务数据）---
正文背景提到 #9900。

## Blocked by
- #9901

## 验收
另一个引用 #9903。
--- 正文结束 ---'
command jq -cn --arg task "$body_task" '{units:[{id:"issue-9902",issue:9902,lane:"direct-main",branch:"agent/auto-issue-9902",stage:"implement-pending",task:$task,body_blocked_by:[9901],history:[]}]}' \
  > "$TF/supervisor/autopi/units.json"
tick
tick
command jq -e '.units[0].stage=="blocked-external" and .units[0].blocked_on==9901 and ([.units[0].history[].stage] | index("write-start") | not)' \
  "$TF/supervisor/autopi/units.json" >/dev/null || { cat "$TF/tick.out" >&2; echo 'scheduler.test.sh: open Blocked by predecessor reached implement dispatch' >&2; exit 1; }
[[ "$(grep -Fc 'issueOrPullRequest(number: 9901)' "$TF/calls")" == 1 ]] || { cat "$TF/calls" >&2; echo 'scheduler.test.sh: body dependency did not reuse its throttled GraphQL cache' >&2; exit 1; }
[[ ! -e "$TF/codex.calls" ]] || { cat "$TF/codex.calls" >&2; echo 'scheduler.test.sh: body-blocked issue launched a worker' >&2; exit 1; }
unset DEP_CHECK_SECONDS
}
sched_run_case body_blocked

sched_case_size_admission_repair() {
  # One real tick harvests repairs and self-fixes against a real fixture Git
  # remote. PRs 901/903 grew past admission; 902/904 remain admissible.
  new_tick_fixture size-admission-repair
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
  local remote="$TF/origin.git" source="$TF/source" n clone
  command git init -q --bare -b main "$remote"
  command git init -q -b main "$source"
  seq 1 901 > "$source/base.ts"
  command git -C "$source" add -A
  command git -C "$source" commit -qm base
  command git -C "$source" remote add origin "$remote"
  command git -C "$source" push -q origin main
  command git -C "$source" checkout -q -b agent/issue-900
  seq 1 500 > "$source/parent.ts"
  command git -C "$source" add -A
  command git -C "$source" commit -qm parent
  command git -C "$source" push -q origin agent/issue-900
  for n in 901 902 903 904 906 907; do
    if (( n >= 906 )); then
      command git -C "$source" checkout -q -B "agent/issue-$n" agent/issue-900
    else
      command git -C "$source" checkout -q -B "agent/issue-$n" origin/main
    fi
    case "$n" in
      901) seq 1 801 > "$source/added.ts" ;;
      902) seq 1 800 > "$source/added.ts" ;;
      903) seq 1 100 > "$source/base.ts" ;;
      904) seq 1 800 > "$source/added.ts"; seq 1 1000 > "$source/pnpm-lock.yaml" ;;
      906) seq 1 301 > "$source/added.ts" ;;
      907) seq 1 801 > "$source/added.ts" ;;
    esac
    command git -C "$source" add -A
    command git -C "$source" commit -qm "repair $n"
    command git -C "$source" push -q origin "agent/issue-$n"
    clone="$TF/clones/size-$n"
    command git clone -q "$remote" "$clone"
    printf 'repair delivered\n' > "$TF/supervisor/repair-$n.md"
  done
  touch "$TF/real-clone-git"
  printf 'repair delivered\n' > "$TF/supervisor/repair-905.md"
  local parent_head other_parent_head
  parent_head="$(printf '%040x' 900)"; other_parent_head="$(printf '%040x' 908)"
  command jq -n --arg parent "$parent_head" --arg other "$other_parent_head" '{units:[
    {id:"issue-900",issue:900,pr:900,lane:"pr",branch:"agent/issue-900",stage:"ready-to-merge",approved_sha:$parent,reviewed_pr_head:$parent,history:[]},
    {id:"issue-908",issue:908,pr:908,lane:"pr",branch:"agent/issue-900",stage:"review-pending",history:[]},
    {id:"issue-901",issue:901,pr:901,lane:"pr",branch:"agent/issue-901",stage:"repair",history:[]},
    {id:"issue-902",issue:902,pr:902,lane:"pr",branch:"agent/issue-902",stage:"repair",history:[]},
    {id:"issue-903",issue:903,pr:903,lane:"pr",branch:"agent/issue-903",stage:"repair",self_fix_active:true,self_check_return_stage:"review-pending",history:[]},
    {id:"issue-904",issue:904,pr:904,lane:"pr",branch:"agent/issue-904",stage:"repair",self_fix_active:true,self_check_return_stage:"review-pending",history:[]},
    {id:"issue-905",issue:905,pr:905,lane:"pr",branch:"agent/issue-905",stage:"repair",history:[]},
    {id:"issue-906",issue:906,pr:906,lane:"pr",branch:"agent/issue-906",stage:"repair",history:[],blocked_on:900,stacked_on:"issue-900",stacked_on_unit:"issue-900",stacked_on_branch:"agent/issue-900",stacked_on_sha:$parent},
    {id:"issue-907",issue:907,pr:907,lane:"pr",branch:"agent/issue-907",stage:"repair",history:[],blocked_on:908,stacked_on:"issue-908",stacked_on_unit:"issue-908",stacked_on_branch:"agent/issue-900",stacked_on_sha:$other},
    {id:"issue-919",issue:919,pr:901,lane:"direct-main",branch:"agent/issue-901",stage:"repair",history:[]}
  ]}' > "$TF/supervisor/autopi/units.json"
  command jq -n --arg clones "$TF/clones" '{workers:([range(901;908) | select(.!=900)] | map(. as $n |
    {pid:(9000000+$n),unit:("issue-"+($n|tostring)),type:"repair",log:"missing.log",
     report:("repair-"+($n|tostring)+".md"),workdir:($clones+"/size-"+($n|tostring))}))}' \
    > "$TF/supervisor/autopi/workers.json"
  printf 'direct-main repair delivered\n' > "$TF/supervisor/repair-919.md"
  command jq --arg dir "$TF/clones/size-901" '.workers += [{pid:9000919,unit:"issue-919",type:"repair",log:"missing.log",report:"repair-919.md",workdir:$dir}]' "$TF/supervisor/autopi/workers.json" > "$TF/workers.tmp"; mv "$TF/workers.tmp" "$TF/supervisor/autopi/workers.json"
  tick
  command jq -e '
    ([.units[] | select(.id=="issue-901")][0] | .stage=="supervisor-review" and (.note | contains("801 changed lines"))) and
    ([.units[] | select(.id=="issue-902")][0].stage=="rereview-pending") and
    ([.units[] | select(.id=="issue-903")][0] | .stage=="supervisor-review" and (.note | contains("801 changed lines"))) and
    ([.units[] | select(.id=="issue-904")][0].stage=="review-pending") and
    ([.units[] | select(.id=="issue-905")][0].stage=="rereview-pending") and
    ([.units[] | select(.id=="issue-906")][0].stage=="rereview-pending") and
    ([.units[] | select(.id=="issue-907")][0] | .stage=="supervisor-review" and (.note | contains("801 changed lines"))) and
    ([.units[] | select(.id=="issue-919")][0].stage=="rereview-pending")
  ' "$TF/supervisor/autopi/units.json" >/dev/null || {
    echo 'not ok - scheduler.test.sh: repair size admission returned the wrong stages' >&2
    command jq '[.units[] | {id,stage,note}]' "$TF/supervisor/autopi/units.json" >&2
    exit 1
  }
  grep -Eq 'repos/\{owner\}/\{repo\}/pulls/901( |$)' "$TF/calls" || {
    echo 'not ok - scheduler.test.sh: size escalation bypassed gh-shim' >&2; exit 1;
  }

  # Initial oversize goes to the existing recut queue, with atomic issue state
  # and label writes. A failed label write remains at supervisor-review.
  new_tick_fixture size-recut-route
  local AGENT_HOME="$TF/agent-home"
  touch "$TF/size-recut-mode"
  echo 912 > "$TF/fail-issue-edit"
  cat > "$TF/roadmap-tree.json" <<'JSON'
{"roots":[{"number":9000,"title":"Roadmap","state":"OPEN","labels":["roadmap"],"children":[{"number":9001,"title":"Epic","state":"OPEN","labels":["roadmap-epic"],"children":[{"number":909,"title":"Issue 909","state":"OPEN","labels":[],"children":[]},{"number":912,"title":"Issue 912","state":"OPEN","labels":[],"children":[]}]}]}]}
JSON
  remote="$TF/origin.git"; source="$TF/source"
  command git init -q --bare -b main "$remote"
  command git init -q -b main "$source"
  echo base > "$source/base.ts"
  command git -C "$source" add -A; command git -C "$source" commit -qm base
  command git -C "$source" remote add origin "$remote"; command git -C "$source" push -q origin main
  for n in 909 912; do
    command git -C "$source" checkout -q -B "agent/issue-$n" origin/main
    seq 1 801 > "$source/change.ts"
    command git -C "$source" add -A; command git -C "$source" commit -qm oversized
    command git -C "$source" push -q origin "agent/issue-$n"
    command git clone -q "$remote" "$TF/clones/wt-issue-$n"
    printf 'implementation delivered\n' > "$TF/supervisor/implement-$n.md"
  done
  touch "$TF/real-clone-git"
  mkdir -p "$AGENT_HOME/state"
  printf '%s\n' '{"state":"ready-for-agent"}' > "$AGENT_HOME/state/909.json"
  printf '%s\n' '{"state":"ready-for-agent"}' > "$AGENT_HOME/state/912.json"
  command jq -n '{units:[909,912] | map({id:("issue-"+tostring),issue:.,lane:"pr",branch:("agent/issue-"+tostring),stage:"implement",task:"implement",history:[]})}' \
    > "$TF/supervisor/autopi/units.json"
  command jq -n --arg clones "$TF/clones" '{workers:[909,912] | map({pid:(9000000+.),unit:("issue-"+tostring),type:"implement",log:"missing.log",report:("implement-"+tostring+".md"),workdir:($clones+"/wt-issue-"+tostring)})}' \
    > "$TF/supervisor/autopi/workers.json"
  tick
  command jq -e '([.units[] | select(.id=="issue-909")][0] | .stage == "blocked-external" and .size_recut_pending == true) and ([.units[] | select(.id=="issue-912")][0].stage == "supervisor-review")' \
    "$TF/supervisor/autopi/units.json" >/dev/null || {
      echo 'not ok - scheduler.test.sh: initial oversized implementations did not route correctly' >&2
      command jq '[.units[] | {id,stage,note,size_recut_pending,history}]' "$TF/supervisor/autopi/units.json" >&2
      command cat "$TF/tick.out" "$TF/actions" >&2
      exit 1
    }
  command jq -e '.state == "needs-recut" and .size_admission.lines == 801 and .size_admission.limit == 800 and (.size_admission.head | length == 40)' \
    "$AGENT_HOME/state/909.json" >/dev/null || { echo 'not ok - scheduler.test.sh: measured size evidence was not recorded' >&2; exit 1; }
  grep -Eq '^issue edit 909 .*--add-label needs-recut' "$TF/actions" || { echo 'not ok - scheduler.test.sh: no recut label action through gh-shim' >&2; exit 1; }
  ! grep -Fq 'gh pr create' "$TF/calls" || { echo 'not ok - scheduler.test.sh: an oversized implementation opened a PR' >&2; exit 1; }
  command jq '. + {recut_children:[991]}' "$AGENT_HOME/state/909.json" > "$TF/state.tmp"; mv "$TF/state.tmp" "$AGENT_HOME/state/909.json"
  tick
  [[ "$(command jq -r '.units[] | select(.id=="issue-909") | .stage' "$TF/supervisor/autopi/units.json")" == blocked-external ]] \
    || { echo 'not ok - scheduler.test.sh: incomplete recut retired the unit early' >&2; exit 1; }
  # State can temporarily say tracker before the label write fails and rolls
  # back. A tick must defer while the transition's per-issue lock is held.
  local state_lock
  exec {state_lock}>"$AGENT_HOME/state/909.json.lock"
  flock -x "$state_lock"
  command jq '.state="tracker"' "$AGENT_HOME/state/909.json" > "$TF/state.tmp"; mv "$TF/state.tmp" "$AGENT_HOME/state/909.json"
  tick
  [[ "$(command jq -r '.units[] | select(.id=="issue-909") | .stage' "$TF/supervisor/autopi/units.json")" == blocked-external ]] \
    || { echo 'not ok - scheduler.test.sh: observed an uncommitted issue transition' >&2; exit 1; }
  command jq '.state="needs-recut"' "$AGENT_HOME/state/909.json" > "$TF/state.tmp"; mv "$TF/state.tmp" "$AGENT_HOME/state/909.json"
  flock -u "$state_lock"; exec {state_lock}>&-
  tick
  [[ "$(command jq -r '.units[] | select(.id=="issue-909") | .stage' "$TF/supervisor/autopi/units.json")" == blocked-external ]] \
    || { echo 'not ok - scheduler.test.sh: rolled-back transition retired the unit' >&2; exit 1; }
  command jq '.state="tracker"' "$AGENT_HOME/state/909.json" > "$TF/state.tmp"; mv "$TF/state.tmp" "$AGENT_HOME/state/909.json"
  tick
  [[ "$(command jq -r '.units[] | select(.id=="issue-909") | .stage' "$TF/supervisor/autopi/units.json")" == closed ]] \
    || { echo 'not ok - scheduler.test.sh: completed child issue recut did not retire the parent unit' >&2; exit 1; }
  local prior_head
  prior_head="$(command git -C "$source" rev-parse origin/agent/issue-909)"
  command git clone -q "$remote" "$TF/clones/wt-issue-910"
  command jq --arg head "$prior_head" '.units += [{id:"issue-910",issue:910,lane:"pr",branch:"agent/issue-909",task:"implement",stage:"blocked-external",size_recut_pending:true,history:[{stage:"size-recut",result:("head="+$head)}]},{id:"issue-911",issue:911,stage:"blocked-external",size_recut_pending:true,history:[]},{id:"issue-913",issue:913,stage:"blocked-external",size_recut_pending:true,history:[]},{id:"issue-914",issue:914,stage:"blocked-external",size_recut_pending:true,history:[]},{id:"issue-915",issue:915,stage:"blocked-external",size_recut_pending:true,history:[]},{id:"issue-916",issue:916,stage:"blocked-external",size_recut_pending:true,history:[]},{id:"issue-917",issue:917,stage:"blocked-external",size_recut_pending:true,history:[]},{id:"issue-918",issue:918,stage:"blocked-external",size_recut_pending:true,history:[]},{id:"issue-920",issue:920,stage:"blocked-external",size_recut_pending:true,history:[]},{id:"issue-921",issue:921,stage:"blocked-external",size_recut_pending:true,history:[]},{id:"issue-922",issue:922,stage:"blocked-external",size_recut_pending:true,history:[]}]' \
    "$TF/supervisor/autopi/units.json" > "$TF/units.tmp"; mv "$TF/units.tmp" "$TF/supervisor/autopi/units.json"
  printf '%s\n' '{"state":"needs-recut","recut_refused_at":"now"}' > "$AGENT_HOME/state/910.json"
  printf '%s\n' '{"state":"on-hold","hold":{"kind":"production-access"},"recut_refused_at":"now"}' > "$AGENT_HOME/state/911.json"
  printf '%s\n' '{"state":"needs-advisor"}' > "$AGENT_HOME/state/913.json"
  printf '%s\n' '{"state":"needs-recut"}' > "$AGENT_HOME/state/914.json"
  printf '%s\n' '{"state":"tracker","tracker_parent":true,"recut_children":[995]}' > "$AGENT_HOME/state/915.json"
  printf '%s\n' '{"state":"released","recut_children":[996]}' > "$AGENT_HOME/state/916.json"
  printf '%s\n' '{"state":"needs-recut","recut_children":[997]}' > "$AGENT_HOME/state/917.json"
  printf '%s\n' '{"state":"needs-recut","recut_refused_at":"now","recut_refused_reason":"cannot split"}' > "$AGENT_HOME/state/918.json"
  printf '%s\n' '{"state":"concluded","run":{"outcome":"duplicate"},"closed_by_pipeline":true}' > "$AGENT_HOME/state/920.json"
  printf '%s\n' '{"state":"needs-info","recut_refused_at":"now"}' > "$AGENT_HOME/state/921.json"
  printf '%s\n' '{"state":"on-hold","hold":{"kind":"production-access"},"recut_refused_at":"now"}' > "$AGENT_HOME/state/922.json"
  touch "$TF/recut-inactive-917" "$TF/recut-inactive-918"
  tick
  command jq -e '([.units[] | select(.id=="issue-910")][0].stage == "blocked-external") and ([.units[] | select(.id=="issue-911")][0].stage == "parked") and ([.units[] | select(.id=="issue-914")][0].stage == "blocked-external")' \
    "$TF/supervisor/autopi/units.json" >/dev/null || { echo 'not ok - scheduler.test.sh: refused recut ignored its in-progress or held state' >&2; exit 1; }
  command jq -e '[.units[] | select(.id=="issue-913")][0] | .stage == "closed" and .size_recut_pending == null and .history[-1].stage == "size-recut-advisor-handoff"' \
    "$TF/supervisor/autopi/units.json" >/dev/null || { echo 'not ok - scheduler.test.sh: needs-advisor size recut did not hand off in one tick' >&2; exit 1; }
  [[ "$(command jq -r '.units[] | select(.id=="issue-915") | .stage' "$TF/supervisor/autopi/units.json")" == closed ]] \
    || { echo 'not ok - scheduler.test.sh: advisor tracker did not retire the unit' >&2; exit 1; }
  [[ "$(command jq -r '.units[] | select(.id=="issue-916") | .stage' "$TF/supervisor/autopi/units.json")" == closed ]] \
    || { echo 'not ok - scheduler.test.sh: released recut parent did not retire the unit' >&2; exit 1; }
  command jq -e '([.units[] | select(.id=="issue-920")][0].stage == "closed") and ([.units[] | select(.id=="issue-921")][0].stage == "blocked-external")' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: duplicate or needs-info advisor outcome was mishandled' >&2; exit 1; }
  command jq -e '[.units[] | select(.id=="issue-917" or .id=="issue-918")] | all(.stage == "parked" and .size_recut_pending == true and (.note | contains("reconciliation")))' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: stranded recut markers were not safely parked' >&2; exit 1; }
  command jq -e '.recut_children == [997] and .state == "needs-recut"' "$AGENT_HOME/state/917.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: stranded child marker changed while parked' >&2; exit 1; }
  [[ "$(command jq -r '.units[] | select(.id=="issue-922") | .stage' "$TF/supervisor/autopi/units.json")" == parked ]] \
    || { echo 'not ok - scheduler.test.sh: refused recut did not remain on hold' >&2; exit 1; }
  printf '%s\n' '{"state":"needs-recut","hold":null,"recut_refused_at":"now"}' > "$AGENT_HOME/state/922.json"
  touch "$TF/recut-inactive-922"
  tick
  command jq -e '[.units[] | select(.id=="issue-917" or .id=="issue-918")] | all(.stage == "parked" and .size_recut_pending == true)' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: unreconciled recut resumed on a later tick' >&2; exit 1; }
  [[ "$(command jq -r '.units[] | select(.id=="issue-921") | .stage' "$TF/supervisor/autopi/units.json")" == blocked-external ]] \
    || { echo 'not ok - scheduler.test.sh: needs-info resumed before its answer' >&2; exit 1; }
  command jq -e '[.units[] | select(.id=="issue-922")][0] | .stage == "parked" and .size_recut_pending == true and (.note | contains("reconciliation"))' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: expired recut hold did not request reconciliation' >&2; exit 1; }
  [[ "$(grep -c 'size-recut issue=#922 action=parked' "$TF/supervisor/autopi/alerts/events.md")" == 1 ]] \
    || { echo 'not ok - scheduler.test.sh: expired hold did not emit one reconciliation event' >&2; exit 1; }
  tick
  [[ "$(grep -c 'size-recut issue=#922 action=parked' "$TF/supervisor/autopi/alerts/events.md")" == 1 ]] \
    || { echo 'not ok - scheduler.test.sh: expired hold emitted duplicate reconciliation events' >&2; exit 1; }
  ! grep -Fq 'gh pr create' "$TF/calls" || { echo 'not ok - scheduler.test.sh: unreconciled parent opened a PR' >&2; exit 1; }
  printf '%s\n' '{"state":"tracker","recut_children":[997]}' > "$AGENT_HOME/state/917.json"
  printf '%s\n' '{"state":"ready-for-agent","guarded":true,"recut_refused_at":"now"}' > "$AGENT_HOME/state/918.json"
  printf '%s\n' '{"state":"ready-for-agent","recut_refused_at":"now"}' > "$AGENT_HOME/state/921.json"
  printf '%s\n' '{"state":"ready-for-agent","recut_refused_at":"now"}' > "$AGENT_HOME/state/922.json"
  tick
  command jq -e '([.units[] | select(.id=="issue-917")][0].stage == "closed") and ([.units[] | select(.id=="issue-918")][0].stage == "implement-pending") and ([.units[] | select(.id=="issue-921")][0].stage == "implement-pending") and ([.units[] | select(.id=="issue-922")][0].stage == "implement-pending")' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: reconciled recut did not resume safely' >&2; exit 1; }
  printf '%s\n' '{"state":"ready-for-agent","hold":null,"hold_released_at":"now","recut_refused_at":"now"}' > "$AGENT_HOME/state/911.json"
  printf '%s\n' '{"state":"ready-for-agent"}' > "$AGENT_HOME/state/913.json"
  tick
  [[ "$(command jq -r '.units[] | select(.id=="issue-911") | .stage' "$TF/supervisor/autopi/units.json")" == implement-pending ]] \
    || { echo 'not ok - scheduler.test.sh: released hold did not resume the parked recut' >&2; exit 1; }
  command jq -e '[.units[] | select(.id=="issue-913")][0] | .stage == "closed" and .size_recut_pending == null and ([.history[] | select(.stage=="size-recut-advisor-handoff")] | length) == 1' \
    "$TF/supervisor/autopi/units.json" >/dev/null || { echo 'not ok - scheduler.test.sh: advisor requeue reopened the terminal size-recut unit' >&2; exit 1; }
  printf '%s\n' '{"state":"ready-for-agent","guarded":true,"recut_refused_at":"now"}' > "$AGENT_HOME/state/910.json"
  tick
  [[ "$(command jq -r '.units[] | select(.id=="issue-910") | .stage' "$TF/supervisor/autopi/units.json")" == implement-pending ]] \
    || { echo 'not ok - scheduler.test.sh: guarded refusal did not restore the original unit' >&2; exit 1; }
  printf 'same oversized head\n' > "$TF/supervisor/implement-910.md"
  command jq '(.units[] | select(.id=="issue-910").stage)="implement"' "$TF/supervisor/autopi/units.json" > "$TF/units.tmp"; mv "$TF/units.tmp" "$TF/supervisor/autopi/units.json"
  command jq --arg dir "$TF/clones/wt-issue-910" '.workers += [{pid:9000910,unit:"issue-910",type:"implement",log:"missing.log",report:"implement-910.md",workdir:$dir}]' "$TF/supervisor/autopi/workers.json" > "$TF/workers.tmp"; mv "$TF/workers.tmp" "$TF/supervisor/autopi/workers.json"
  tick
  [[ "$(command jq -r '.units[] | select(.id=="issue-910") | .stage' "$TF/supervisor/autopi/units.json")" == supervisor-review ]] \
    || { echo 'not ok - scheduler.test.sh: refused unchanged head was sent back to recut' >&2; exit 1; }
  ! grep -Eq '^issue edit 910 .*--add-label needs-recut' "$TF/actions" \
    || { echo 'not ok - scheduler.test.sh: refused unchanged head reopened recut' >&2; exit 1; }
}
sched_run_case size_admission_repair

sched_case_size_admission_hotpatch() {
  (
    TF="$test_env_root/size-admission-hotpatch"
    mkdir -p "$TF"
    UNITS="$TF/units.json"
    CFG='{"size_admission":{"exempt_hotpatch":true}}'
    SIZE_ADMISSION_LINES=800
    TICK_DISPATCH_LOCAL_REFILL=false
    command jq -n '{units:[{id:"hotpatch",hotpatch:true}]}' > "$UNITS"
    unit_json='{"id":"hotpatch","hotpatch":true,"estimated_changed_lines":900}'
    rejects=0
    changed_lines_of() { echo 900; }
    changed_files_of() { echo '[]'; }
    set_unit() { :; }
    size_admission_reject() { rejects=$((rejects + 1)); return 1; }

    write_status=0
    size_admission_write_start hotpatch "" "$unit_json" || write_status=$?
    recheck_status=0
    size_admission_recheck_impl hotpatch "$TF" hotpatch "fixture" "" || recheck_status=$?
    [[ "$write_status" == 0 && "$recheck_status" == 0 && "$rejects" == 0 ]] || exit 1

    CFG='{}'
    write_status=0
    size_admission_write_start hotpatch "" "$unit_json" || write_status=$?
    recheck_status=0
    size_admission_recheck_impl hotpatch "$TF" hotpatch "fixture" "" || recheck_status=$?
    [[ "$write_status" == 0 && "$recheck_status" == 0 && "$rejects" == 0 ]] || exit 1

    CFG='{"size_admission":{"exempt_hotpatch":false}}'
    write_status=0
    size_admission_write_start hotpatch "" "$unit_json" || write_status=$?
    recheck_status=0
    size_admission_recheck_impl hotpatch "$TF" hotpatch "fixture" "" || recheck_status=$?
    [[ "$write_status" == 1 && "$recheck_status" == 1 && "$rejects" == 2 ]] || exit 1
  ) || { echo 'not ok - scheduler.test.sh: hotpatch size exemption ignored the configured switch' >&2; exit 1; }
}
sched_run_case size_admission_hotpatch

sched_case_size_admission_waiver() {
  (
    TF="$test_env_root/size-admission-waiver"
    mkdir -p "$TF"
    UNITS="$TF/units.json"
    CFG='{}'
    SIZE_ADMISSION_LINES=800
    TICK_DISPATCH_LOCAL_REFILL=false
    command jq -n '{units:[{id:"waived",size_waiver:{max_lines:1000,by:"supervisor",at:"2026-11-04T00:00:00Z",reason:"recut and arbitration cap exhausted"}}]}' > "$UNITS"
    unit_json='{"id":"waived","size_waiver":{"max_lines":1000,"by":"supervisor","at":"2026-11-04T00:00:00Z","reason":"recut and arbitration cap exhausted"},"estimated_changed_lines":1000}'
    rejects=0 rejected_lines='' rejected_limit=''
    counted=1000
    changed_lines_of() { echo "$counted"; }
    changed_files_of() { echo '[]'; }
    set_unit() { :; }
    size_admission_reject() { rejects=$((rejects + 1)); rejected_lines="$2"; rejected_limit="${9:-}"; return 1; }

    # At the waived max_lines both admission paths pass without a reject.
    write_status=0
    size_admission_write_start waived "" "$unit_json" || write_status=$?
    recheck_status=0
    size_admission_recheck_impl waived "$TF" waived "fixture" "" || recheck_status=$?
    [[ "$write_status" == 0 && "$recheck_status" == 0 && "$rejects" == 0 ]] || exit 1

    # One more line on the same head and both paths reject at the waived limit, not the configured floor.
    counted=1001
    unit_json="$(command jq '.estimated_changed_lines=1001' <<<"$unit_json")"
    write_status=0
    size_admission_write_start waived "" "$unit_json" || write_status=$?
    recheck_status=0
    size_admission_recheck_impl waived "$TF" waived "fixture" "" || recheck_status=$?
    [[ "$write_status" == 1 && "$recheck_status" == 1 && "$rejects" == 2 ]] || exit 1
    [[ "$rejected_lines" == 1001 && "$rejected_limit" == 1000 ]] || exit 1
  ) || { echo 'not ok - scheduler.test.sh: supervisor size waiver not honoured at the counted-lines check' >&2; exit 1; }
}
sched_run_case size_admission_waiver

sched_case_oversized_repair_pre_dispatch_recut() {
  new_tick_fixture oversized-repair-pre-dispatch
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
  command jq '.max_workers=8 | .implement_cap=8' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
  mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  local remote="$TF/origin" source="$TF/source" clone="$TF/clones/wt-issue-930"
  command git init -q --bare "$remote"
  command git init -q -b main "$source"
  mkdir -p "$source/packages/example/src"
  printf 'base\n' > "$source/packages/example/src/base.ts"
  command git -C "$source" add -A
  command git -C "$source" commit -qm base
  command git -C "$source" remote add origin "$remote"
  command git -C "$source" push -q origin main
  command git -C "$source" checkout -q -b agent/issue-930
  seq 1 801 > "$source/packages/example/src/large.ts"
  printf 'small diff\n' > "$source/packages/example/src/other.ts"
  command git -C "$source" add -A
  command git -C "$source" commit -qm oversized
  command git -C "$source" push -q origin agent/issue-930
  command git clone -q "$remote" "$clone"
  touch "$TF/real-clone-git" "$TF/size-recut-mode" "$TF/allow-dispatch"
  mkdir -p "$TF/agent-home/state"
  printf '%s\n' '{"state":"ready-for-agent"}' > "$TF/agent-home/state/930.json"
  seed_roadmap_tree 930
  printf 'VERDICT: REQUEST-CHANGES\nexisting review failure\n' > "$TF/supervisor/review-930.md"
  command jq -n '{units:[{id:"issue-930",issue:930,pr:930,lane:"pr",branch:"agent/issue-930",title:"oversized repair",stage:"repair-pending",review_report:"review-930.md",repair_hint:"review failure",footprint:["packages/example"],history:[]}]}' \
    > "$TF/supervisor/autopi/units.json"
  tick
  command jq -e '
    ([.units[] | select(.id=="issue-930")][0] | .stage=="blocked-external" and .size_recut_pending==true
      and .footprint_source=="pr-diff"
      and .footprint==["packages/fixture/src/index.ts"]
      and any(.history[]; .stage=="size-recut"))
  ' "$TF/supervisor/autopi/units.json" >/dev/null || {
    echo 'not ok - scheduler.test.sh: oversized repair did not enter recut with its actual PR footprint' >&2
    command jq '[.units[] | {id,stage,size_recut_pending,footprint,footprint_source,history}]' "$TF/supervisor/autopi/units.json" >&2
    cat "$TF/tick.out" "$TF/actions" >&2
    exit 1
  }
  grep -Eq 'repos/\{owner\}/\{repo\}/pulls/930/files' "$TF/calls" \
    || { echo 'not ok - scheduler.test.sh: footprint did not come from the PR file list' >&2; exit 1; }
  command jq -e '.state=="needs-recut" and .size_admission.lines==802 and .size_admission.limit==800' \
    "$TF/agent-home/state/930.json" >/dev/null || { echo 'not ok - scheduler.test.sh: repair preflight size evidence was not recorded' >&2; exit 1; }
  command jq -e '.workers | length==0' "$TF/supervisor/autopi/workers.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: oversized repair occupied a worker' >&2; exit 1; }
  grep -Eq '^issue edit 930 .*--add-label needs-recut' "$TF/actions" \
    || { echo 'not ok - scheduler.test.sh: repair preflight did not use the existing recut label transition' >&2; exit 1; }
  grep -Fq 'unit issue-930 size admission routed issue #930 to recut' "$TF/supervisor/autopi/scheduler.log" \
    || { echo 'not ok - scheduler.test.sh: repair recut event was not emitted' >&2; exit 1; }
  grep -Eq 'repos/\{owner\}/\{repo\}/pulls/930( |$)' "$TF/calls" \
    || { echo 'not ok - scheduler.test.sh: repair size preflight bypassed gh-shim' >&2; exit 1; }
}
sched_run_case oversized_repair_pre_dispatch_recut

tick_with_gh_shim() (
  unset GH_TOKEN GITHUB_TOKEN
  unset AUTOPI_TEST_LIBRARY_ONLY
  prepare_tick_config
  export MAC_AUTOPILOT_ROOT="$TF/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$TF/supervisor" MAC_AUTOPILOT_RUNTIME_DIR="$TF/supervisor/autopi" CODEX_SESSIONS_DIR="$TF/sessions"
  export AGENT_HOME="$TF/agent-home" AUTOPILOT_PAUSE_FILE="$TF/pause"
  export ZF_GH_REAL_CLI="$TF/bin/gh-real"
  git() {
    case " $* " in *" $TF/clones/eval-pr "*) command git "$@" ;; *) tick_git "$@" ;; esac
  }
  jq() { tick_jq "$@"; }
  unset -f gh 2>/dev/null || true
  export PATH="$script_dir/../gh-shim:$TF/bin:$PATH" AUTOPI_VIEWS_INLINE=true
  export -f git jq tick_gh tick_jq
  bash "$TF/repo/engine/mac-autopilot/scheduler.sh" > "$TF/tick.out" 2>&1 || { cat "$TF/tick.out" >&2; return 1; }
  [[ ! -e "$TF/unexpected-host" ]] || { cat "$TF/unexpected-host" >&2; return 1; }
)

sched_case_stuck_worker_disposition() {
# A real scheduler tick consumes the f8 scorecard, stops the stale worker group,
# records the event and requeues; its second stuck episode takes the existing f6 hold route.
new_tick_fixture stuck-worker-disposition
export TF_REAL_PS=1
tick_worker_dir="$TF/no-git-worktree"
mkdir -p "$tick_worker_dir"
tick_worker_log="$TF/supervisor/stuck-worker.log"
printf 'event line\n' > "$tick_worker_log"
start_tick_worker() {
  local label="$1" backend="$TF/$1-backend.pid"
  setsid bash -c 'sleep 600 & echo $! > "$1"; exec -a codex-worker sleep 600' _ "$backend" \
    < /dev/null > /dev/null 2>&1 &
  local pid=$!
  printf '%s\n' "$pid" > "$TF/$1-worker.pid"
  for _ in {1..500}; do [[ -s "$backend" ]] && break; sleep 0.01; done
  [[ -s "$backend" ]] || { echo 'not ok - scheduler.test.sh: timed out waiting for backend pid file' >&2; return 1; }
  printf '%s' "$pid"
}
worker_stopped() {
  local pid="$1" backend="$2" state
  for _ in {1..50}; do
    state="$(command ps -p "$pid" -o stat= 2>/dev/null | tr -d ' ')"
    [[ -z "$state" || "$state" == Z* ]] && break
    sleep 0.02
  done
  state="$(command ps -p "$pid" -o stat= 2>/dev/null | tr -d ' ')"
  [[ -z "$state" || "$state" == Z* ]] || return 1
  state="$(command ps -p "$backend" -o stat= 2>/dev/null | tr -d ' ')"
  [[ -z "$state" || "$state" == Z* ]]
}
write_tick_stuck_state() {
  local pid="$1" probe_at="$2" old_episode="$3" log=stuck-worker.log workdir="$tick_worker_dir"
  local probe_fp="$(stat -c %s "$tick_worker_log")|nogit|nogit"
  command jq -cn --arg id pr-4371-worker --arg log stuck-worker.log --arg workdir "$tick_worker_dir" \
    --arg at "$(date -u -d "@$(( $(date -u +%s) - 1200 ))" +%Y-%m-%dT%H:%M:%SZ)" \
    --arg probe_at "$probe_at" --arg probe_fp "$probe_fp" --argjson pid "$pid" --argjson old "$old_episode" \
    '{units:[{id:$id,issue:4371,pr:4371,stage:"review",history:([{stage:"review-request-changes",at:$at}] + (if $old then [{stage:"stuck-killed",result:"episode 1",at:$at}] else [] end)),stuck_probe:{at:$probe_at,fp:$probe_fp}}]}' \
    > "$TF/supervisor/autopi/units.json"
  command jq -cn --arg log "$log" --arg workdir "$workdir" --arg at "$(date -u -d '@0' +%Y-%m-%dT%H:%M:%SZ)" \
    --argjson pid "$pid" '{workers:[{pid:$pid,unit:"pr-4371-worker",type:"review",log:$log,report:"stuck.md",started:$at,workdir:$workdir,model:"fixture"}]}' \
    > "$TF/supervisor/autopi/workers.json"
  command jq -cn '{metrics:[{id:"flow.wip_age_stage_p90_hours",status:"UNHEALTHY",unhealthy:12}],flow:{wip_age:[{stage:"review",p90_hours:13.5,oldest:[{id:"pr-4371-worker",age_hours:14}]}]}}' \
    > "$TF/supervisor/autopi/node-health.json"
}
issue_hold_calls="$TF/hold.calls"
cat > "$TF/repo/engine/hold.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$TF/hold.calls"
SH
chmod +x "$TF/repo/engine/hold.sh"
stuck_pid="$(start_tick_worker stuck-first)"
stuck_backend="$(cat "$TF/stuck-first-backend.pid")"
stale_probe_at="$(date -u -d "@$(( $(date -u +%s) - 90 * 60 ))" +%Y-%m-%dT%H:%M:%SZ)"
write_tick_stuck_state "$stuck_pid" "$stale_probe_at" false
tick
command jq -e '.units[0].stage == "review-pending" and any(.units[0].history[]; .stage=="stuck-killed")' \
  "$TF/supervisor/autopi/units.json" >/dev/null || { echo 'not ok - scheduler.test.sh: first stuck tick did not requeue' >&2; exit 1; }
command jq -e --argjson pid "$stuck_pid" '.workers[] | select(.pid==$pid) | .harvested == true and .stuck_killed == true' \
  "$TF/supervisor/autopi/workers.json" >/dev/null || { echo 'not ok - scheduler.test.sh: stuck tick did not harvest the worker' >&2; exit 1; }
grep -Fq 'STUCK-KILL unit=pr-4371-worker' "$TF/supervisor/autopi/alerts/events.md" \
  || { echo 'not ok - scheduler.test.sh: stuck tick emitted no STUCK-KILL event' >&2; exit 1; }
worker_stopped "$stuck_pid" "$stuck_backend" || { echo 'not ok - scheduler.test.sh: stuck tick left the worker backend alive' >&2; exit 1; }

stuck_pid="$(start_tick_worker stuck-second)"
stuck_backend="$(cat "$TF/stuck-second-backend.pid")"
printf 'event line\n' > "$tick_worker_log"
write_tick_stuck_state "$stuck_pid" "$stale_probe_at" true
tick
command jq -e '.units[0].stage == "supervisor-review" and any(.units[0].history[]; .stage=="stuck-stoploss")' \
  "$TF/supervisor/autopi/units.json" >/dev/null || { echo 'not ok - scheduler.test.sh: second stuck tick did not route to supervisor' >&2; exit 1; }
grep -Fq -- '--hold 4371 --holder scheduler-stop-loss' "$issue_hold_calls" \
  || { echo 'not ok - scheduler.test.sh: second stuck tick did not select the f6 hold action' >&2; exit 1; }
grep -Fq 'issue comment 4371' "$TF/actions" \
  || { echo 'not ok - scheduler.test.sh: second stuck tick did not comment through gh-shim' >&2; exit 1; }
worker_stopped "$stuck_pid" "$stuck_backend" || { echo 'not ok - scheduler.test.sh: second stuck tick left the worker backend alive' >&2; exit 1; }
for worker_pid_file in "$TF"/*-worker.pid; do
  worker_pid="$(cat "$worker_pid_file")"
  kill -TERM -- "-$worker_pid" 2>/dev/null || true
done
unset TF_REAL_PS
}
sched_run_case stuck_worker_disposition

[[ "$(decision_eval_stages_for_paths 'engine/prompts/triage.md')" == 'triage end-to-end ' ]] || {
  echo 'not ok - scheduler.test.sh: triage prompt did not select triage and end-to-end evals' >&2; exit 1;
}
[[ "$(decision_eval_stages_for_paths 'engine/prompts/advisor-batch.md')" == 'advisor end-to-end ' ]] || {
  echo 'not ok - scheduler.test.sh: advisor batch prompt did not select advisor and end-to-end evals' >&2; exit 1;
}
[[ "$(decision_eval_stages_for_paths 'engine/prompts/recut.md')" == 'end-to-end ' ]] || {
  echo 'not ok - scheduler.test.sh: recut prompt did not select end-to-end evals' >&2; exit 1;
}
[[ "$(decision_eval_stages_for_paths '.agents/skills/code-review/SKILL.md')" == 'review end-to-end ' ]] || {
  echo 'not ok - scheduler.test.sh: review contract did not select review and end-to-end evals' >&2; exit 1;
}
[[ "$(decision_eval_stages_for_paths '.agents/skills/tdd/SKILL.md')" == 'implement end-to-end ' ]] || {
  echo 'not ok - scheduler.test.sh: a Matt implement-side skill did not select implement and end-to-end evals' >&2; exit 1;
}
[[ "$(decision_eval_stages_for_paths 'engine/model-policy.default.json')" == 'triage advisor implement review end-to-end ' ]] || {
  echo 'not ok - scheduler.test.sh: model policy did not select every eval stage' >&2; exit 1;
}
[[ "$(decision_eval_stages_for_paths '.zenoforge/prompts/triage.md')" == 'triage end-to-end ' ]] || {
  echo 'not ok - scheduler.test.sh: target triage prompt did not select triage and end-to-end evals' >&2; exit 1;
}
[[ "$(decision_eval_stages_for_paths '.zenoforge/model-policy.default.json')" == 'triage advisor implement review end-to-end ' ]] || {
  echo 'not ok - scheduler.test.sh: target model policy did not select every eval stage' >&2; exit 1;
}
[[ "$(decision_eval_stages_for_paths 'engine/prompts/supervisor-arbiter.md')" == 'supervisor ' ]] || {
  echo 'not ok - scheduler.test.sh: supervisor arbiter prompt did not select only supervisor' >&2; exit 1;
}
[[ "$(decision_eval_stages_for_paths 'engine/prompts/supervisor-cap-triage.md')" == '' ]] || {
  echo 'not ok - scheduler.test.sh: unmeasured supervisor cap-triage prompt was assigned eval stages' >&2; exit 1;
}
[[ "$(decision_eval_stages_for_paths 'engine/lib.d/model-calls.sh')" == '' ]] || {
  echo 'not ok - scheduler.test.sh: stage execution code selected eval stages for prompt dispatch' >&2; exit 1;
}
# The shared mapping also feeds the engine-pin eval gate (engine-sync.sh): stage execution
# code gates the product set there, while a diff with no decision surface still selects none.
[[ "$(bash "$repo_root/engine/eval/decision-stages.sh" --pin <<<'engine/lib.d/model-calls.sh')" == 'triage advisor implement review end-to-end ' ]] || {
  echo 'not ok - scheduler.test.sh: pin mapping did not gate stage code on the product stages' >&2; exit 1;
}
[[ "$(bash "$repo_root/engine/eval/decision-stages.sh" --pin <<<'engine/eval/stage-call.sh')" == 'triage advisor implement review end-to-end ' ]] || {
  echo 'not ok - scheduler.test.sh: pin mapping did not gate the stage seam on the product stages' >&2; exit 1;
}
[[ "$(bash "$repo_root/engine/eval/decision-stages.sh" --pin <<<$'docs/note.md\nengine/engine-sync.test.sh')" == '' ]] || {
  echo 'not ok - scheduler.test.sh: pin mapping selected stages for a doc/test-only diff' >&2; exit 1;
}
[[ "$(bash "$repo_root/engine/eval/decision-stages.sh" --pin <<<'engine/prompts/supervisor-arbiter.md')" == 'supervisor ' ]] || {
  echo 'not ok - scheduler.test.sh: pin mapping spent supervisor on more than its own prompt' >&2; exit 1;
}
[[ "$(bash "$repo_root/engine/eval/decision-stages.sh" --pin <<<'engine/mac-autopilot/scheduler.d/evals-arbiter.sh')" == 'supervisor ' ]] || {
  echo 'not ok - scheduler.test.sh: pin mapping missed supervisor arbiter decision code' >&2; exit 1;
}

set_pipeline_gate_probe() {
  local pr_sha
  pr_sha="$(printf '%040x' 86)"
  command jq -cn --arg sha "$pr_sha" '{units:[{id:"pr-pipeline-probe",pr:86,branch:"agent/pipeline-probe",lane:"pr",product_paths:false,stage:"ready-to-merge",approved_sha:$sha,history:[]}]}' \
    > "$TF/supervisor/autopi/units.json"
  printf '86\n' > "$TF/pipeline-prs"
  echo 100 > "$TF/dead-through"
}

sched_case_gate_network() {
new_tick_fixture gate-network
command jq '.auto_merge=true' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
set_pipeline_gate_probe
echo 'fatal: gnutls_handshake() failed: connection reset' > "$TF/failed.log"
tick; tick
[[ "$(command grep -c '^rerun ' "$TF/actions")" == 1 ]] || {
  echo 'scheduler.test.sh: runner infrastructure failure did not rerun exactly once' >&2
  echo '--- actions ---' >&2; cat "$TF/actions" >&2
  echo '--- relevant GitHub calls ---' >&2
  grep -E 'check-runs|run list|run view|run rerun|pulls/86|pr checks|pr view' "$TF/calls" >&2 || :
  echo '--- unit ---' >&2; command jq -c '.units[0]' "$TF/supervisor/autopi/units.json" >&2
  echo '--- scheduler log ---' >&2; tail -n 30 "$TF/supervisor/autopi/scheduler.log" >&2
  return 1
}
[[ ! -s "$TF/reverted" ]]
command jq -e '.units | length==1 and .[0].id=="pr-pipeline-probe" and .[0].stage=="ready-to-merge"' \
  "$TF/supervisor/autopi/units.json" >/dev/null
}
sched_run_case gate_network

sched_case_gate_suite_timeout() {
new_tick_fixture gate-suite-timeout
command jq '.auto_merge=true' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
set_pipeline_gate_probe
echo '[pipeline suites] FAILED suite=engine/land-queue.test.sh exit_code=137 first_error=suite engine/land-queue.test.sh timed out after 492s' > "$TF/failed.log"
tick; tick
[[ "$(command grep -c '^rerun ' "$TF/actions")" == 1 ]]
[[ ! -s "$TF/reverted" ]]
command jq -e '.units | length==1 and .[0].id=="pr-pipeline-probe" and .[0].stage=="ready-to-merge"' \
  "$TF/supervisor/autopi/units.json" >/dev/null
}
sched_run_case gate_suite_timeout

sched_case_ready_starvation() {
local pr starve_sha
new_tick_fixture ready-starvation
enable_rule_lane_fixture
command jq '.auto_merge=true' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
command jq '.conclusion="success"' "$TF/run.json" > "$TF/run.tmp"; mv "$TF/run.tmp" "$TF/run.json"
command jq -n '{units:[range(1;18) | {id:("pr-"+tostring),pr:.,stage:"ready-to-merge",lane:"pr",ready_since:.,history:[]}]}' > "$TF/supervisor/autopi/units.json"
for pr in $(seq 1 17); do
  command git -C "$TF/repo" checkout -qb "starve-$pr"
  mkdir -p "$TF/repo/packages/fixture/src"
  printf 'export const pr = %s\n' "$pr" > "$TF/repo/packages/fixture/src/index.ts"
  command git -C "$TF/repo" add packages/fixture/src/index.ts
  command git -C "$TF/repo" commit -qm "starvation candidate $pr"
  starve_sha="$(command git -C "$TF/repo" rev-parse HEAD)"
  command git -C "$TF/repo" push -q origin "$starve_sha:refs/pull/$pr/head"
  printf '%s\n' "$starve_sha" > "$TF/pr-head-$pr"
  command git -C "$TF/repo" checkout -q main
  command jq --argjson pr "$pr" --arg sha "$starve_sha" '(.units[] | select(.pr==$pr)).approved_sha=$sha' "$TF/supervisor/autopi/units.json" > "$TF/units.tmp"
  mv "$TF/units.tmp" "$TF/supervisor/autopi/units.json"
done
echo 12 > "$TF/dead-through"
printf '%s\n' 13 14 15 16 17 > "$TF/pipeline-prs"
tick; tick
[[ "$(command grep -c '^merge ' "$TF/actions")" == 5 ]]
command jq -e '[.units[] | select(.stage=="merged")] | length==5' "$TF/supervisor/autopi/units.json" >/dev/null
}
sched_run_case ready_starvation

sched_case_pipeline_conflict_before_hold() {
new_tick_fixture pipeline-conflict-before-hold
command jq '.auto_merge=true' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
conflict_sha="$(printf '%040x' 57001)"
clean_sha="$(printf '%040x' 57002)"
command jq -cn --arg conflict "$conflict_sha" --arg clean "$clean_sha" '{units:[
  {id:"pr-pipeline-conflict",pr:57001,lane:"pr",branch:"agent/issue-57001",stage:"ready-to-merge",approved_sha:$conflict,ready_since:1,history:[]},
  {id:"pr-pipeline-clean",pr:57002,lane:"pr",branch:"agent/issue-57002",stage:"ready-to-merge",approved_sha:$clean,ready_since:2,history:[]}
]}' > "$TF/supervisor/autopi/units.json"
command jq -cn --arg conflict "$conflict_sha" --arg clean "$clean_sha" '[
  {number:57001,headRefName:"agent/issue-57001",headRefOid:$conflict,isDraft:false,mergeable:"CONFLICTING",title:"conflicting pipeline change",labels:[],statusCheckRollup:[{__typename:"CheckRun",name:"Pipeline suites",status:"COMPLETED",conclusion:"SUCCESS"}]},
  {number:57002,headRefName:"agent/issue-57002",headRefOid:$clean,isDraft:false,mergeable:"MERGEABLE",title:"clean pipeline change",labels:[],statusCheckRollup:[{__typename:"CheckRun",name:"Pipeline suites",status:"COMPLETED",conclusion:"SUCCESS"}]}
]' > "$TF/pr-census.json"
tick
command jq -e '
  ([.units[] | select(.pr==57001)][0] | .stage=="repair-pending" and .approved_sha==null
    and any(.history[]; .stage=="merge-conflict")
    and (.repair_hint | contains("Rebase this PR branch onto origin/main")))
  and ([.units[] | select(.pr==57002)][0] | .stage=="ready-to-merge" and .approved_sha!=null)
' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo 'scheduler.test.sh: conflicting pipeline PR was not routed to repair while the clean pipeline PR stayed ready' >&2; exit 1; }
grep -Fq 'merge skipped PR#57001 (conflicts with main; pipeline-path changes include files deleted from main) -> repair-pending' "$TF/supervisor/autopi/scheduler.log" \
  || { echo 'scheduler.test.sh: conflicting pipeline PR repair was not logged' >&2; exit 1; }
grep -Fq 'merge skipped PR#57002 (touches pipeline paths; pipeline merges held)' "$TF/supervisor/autopi/scheduler.log" \
  || { echo 'scheduler.test.sh: clean pipeline PR did not remain held' >&2; exit 1; }
if grep -Eq '^merge (57001|57002)$' "$TF/actions"; then
  echo 'scheduler.test.sh: a pipeline-dependent PR merged while main suites were red' >&2; exit 1
fi
}
sched_run_case pipeline_conflict_before_hold

# #4515 发布状态单一事实源：合入 lane 在合并当时直接写 awaiting-release，
# 依据是台账 unit→issue 关系；fixture 的 PR census 根本不带 body，等价于
# "PR 正文里没有任何 issue 引用"，发布状态不再能从正文反推。
sched_case_merge_release_state() {
new_tick_fixture merge-release-state
enable_rule_lane_fixture
command jq '.auto_merge=true' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
command jq '.conclusion="success"' "$TF/run.json" > "$TF/run.tmp"; mv "$TF/run.tmp" "$TF/run.json"
# awaiting-release 转换要求 issue 已在 roadmap 树上（同 supervisor-arbiter case 的 fixture 模式）。
export ZF_ROADMAP_TREE_CACHE_FILE="$TF/roadmap-tree.json"
command jq -cn '{roots:[4470] | map({number:.,title:("fixture issue " + tostring),state:"open",labels:[],children:[]})}' \
  > "$ZF_ROADMAP_TREE_CACHE_FILE"
command git -C "$TF/repo" checkout -qb release-state-77
mkdir -p "$TF/repo/packages/fixture/src"
printf 'export const release = true\n' > "$TF/repo/packages/fixture/src/index.ts"
command git -C "$TF/repo" add packages/fixture/src/index.ts
command git -C "$TF/repo" commit -qm 'release state source'
sha="$(command git -C "$TF/repo" rev-parse HEAD)"
command git -C "$TF/repo" push -q origin "$sha:refs/pull/77/head"
printf '%s\n' "$sha" > "$TF/pr-head-77"
command git -C "$TF/repo" checkout -q main
command jq -n --arg sha "$sha" '{units:[{id:"pr-77",pr:77,issue:4470,lane:"pr",branch:"agent/issue-4470",stage:"ready-to-merge",approved_sha:$sha,ready_since:1,history:[]}]}' > "$TF/supervisor/autopi/units.json"
tick
command grep -q '^merge 77' "$TF/actions"
command grep -Fq 'gh api repos/example-maintainer/example-repo/pulls/77' "$TF/calls" \
  || { cat "$TF/calls" >&2; echo 'scheduler.test.sh: merged PR release evidence did not use the REST endpoint' >&2; exit 1; }
command jq -e '.state=="awaiting-release" and .run.outcome=="merged"
  and .run.evidence.pr_number=="77" and .deploy_state=="pending"' \
  "$TF/agent-home/state/4470.json" >/dev/null
command grep -q 'issue edit 4470 .*--add-label awaiting-release' "$TF/actions"
command grep -q 'issue comment 4470 ' "$TF/actions"
command grep -q 'entered awaiting-release at merge of PR#77' "$TF/supervisor/autopi/scheduler.log"

# A tracker with an open recut child records the merge but remains a tracker;
# the merge lane must report its state instead of claiming release handoff.
new_tick_fixture merge-release-tracker-child
enable_rule_lane_fixture
command jq '.auto_merge=true' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
command jq '.conclusion="success"' "$TF/run.json" > "$TF/run.tmp"; mv "$TF/run.tmp" "$TF/run.json"
unset ZF_ROADMAP_TREE_CACHE_FILE
command git -C "$TF/repo" checkout -qb release-tracker-child-79
mkdir -p "$TF/repo/packages/fixture/src"
printf 'export const trackerChild = true\n' > "$TF/repo/packages/fixture/src/index.ts"
command git -C "$TF/repo" add packages/fixture/src/index.ts
command git -C "$TF/repo" commit -qm 'tracker child merge fixture'
tracker_child_sha="$(command git -C "$TF/repo" rev-parse HEAD)"
command git -C "$TF/repo" push -q origin "$tracker_child_sha:refs/pull/79/head"
printf '%s\n' "$tracker_child_sha" > "$TF/pr-head-79"
command git -C "$TF/repo" checkout -q main
mkdir -p "$TF/issues" "$TF/agent-home/state"
command jq -n '{state:"tracker",tracker_parent:true,recut_children:[4472],run:{outcome:"not-completed",evidence:{}}}' \
  > "$TF/agent-home/state/4471.json"
command jq -n '{number:4472,state:"OPEN",title:"tracker child",body:"",labels:[]}' > "$TF/issues/4472.json"
command jq -n --arg sha "$tracker_child_sha" \
  '{units:[{id:"pr-79",pr:79,issue:4471,lane:"pr",branch:"agent/issue-4471",stage:"ready-to-merge",approved_sha:$sha,ready_since:1,history:[]}]}' \
  > "$TF/supervisor/autopi/units.json"
tick
command grep -q '^merge 79' "$TF/actions"
command jq -e '.state=="tracker" and .tracker_parent==true
  and .run.evidence.pr_number=="79" and .deploy_state==null' "$TF/agent-home/state/4471.json" >/dev/null
if command grep -q 'entered awaiting-release at merge of PR#79' "$TF/supervisor/autopi/scheduler.log"; then
  echo 'scheduler.test.sh: open-child tracker was falsely logged as entering awaiting-release' >&2
  exit 1
fi
command grep -Fq 'issue #4471 release handoff state=tracker (previous=tracker) after merge of PR#79' \
  "$TF/supervisor/autopi/scheduler.log"
if command grep -q 'issue edit 4471 .*--add-label awaiting-release' "$TF/actions"; then
  echo 'scheduler.test.sh: open-child tracker received awaiting-release label' >&2
  exit 1
fi
# 无 issue 的单元合入时无事可写，也不产生告警。
new_tick_fixture merge-release-unlinked
enable_rule_lane_fixture
command jq '.auto_merge=true' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
command jq '.conclusion="success"' "$TF/run.json" > "$TF/run.tmp"; mv "$TF/run.tmp" "$TF/run.json"
unset ZF_ROADMAP_TREE_CACHE_FILE
printf '%s\n' '{"required":["Enforce branch delivery policy","Required CI gates","Required contract gates"]}' \
  > "$TF/required-pr-checks.json"
export REQUIRED_PR_CHECKS_FILE="$TF/required-pr-checks.json"
command git -C "$TF/repo" checkout -qb feature/unlinked-src
mkdir -p "$TF/repo/packages/fixture/src"
printf 'export const unlinked = true\n' > "$TF/repo/packages/fixture/src/index.ts"
command git -C "$TF/repo" add packages/fixture/src/index.ts
command git -C "$TF/repo" commit -qm 'unlinked external source'
unlinked_sha="$(command git -C "$TF/repo" rev-parse HEAD)"
command git -C "$TF/repo" push -q origin "$unlinked_sha:refs/pull/78/head"
printf '%s\n' "$unlinked_sha" > "$TF/pr-head-78"
command git -C "$TF/repo" checkout -q main
command jq -n --arg sha "$unlinked_sha" \
  '{units:[{id:"pr-78",pr:78,lane:"pr",branch:"feature/unlinked",stage:"ready-to-merge",approved_sha:$sha,ready_since:1,history:[]}]}' \
  > "$TF/supervisor/autopi/units.json"
tick
command grep -q '^pr edit 78 --add-label pipeline-ci$' "$TF/actions"
command jq -e '.units[0].ci_adopt_head==.units[0].approved_sha and .units[0].stage=="ready-to-merge"' \
  "$TF/supervisor/autopi/units.json" >/dev/null
if command grep -q '^merge 78$' "$TF/actions"; then
  echo 'scheduler.test.sh: external PR merged before post-adoption checks ran' >&2
  exit 1
fi
printf 'old\n' > "$TF/pipeline-ci-adoption"
tick
if command grep -q '^merge 78$' "$TF/actions"; then
  echo 'scheduler.test.sh: external PR reused pre-adoption checks' >&2
  exit 1
fi
command grep -q 'required checks without a real pass:' "$TF/supervisor/autopi/scheduler.log"
printf 'fresh\n' > "$TF/pipeline-ci-adoption"
AGENT_HOME="$TF/agent-home" gh_commit_check_runs_invalidate "$unlinked_sha"
tick
command grep -q '^merge 78$' "$TF/actions" || { tail -n 60 "$TF/calls" >&2; exit 1; }
if command grep -Eq '^issue (edit|comment) ' "$TF/actions"; then
  echo 'scheduler.test.sh: unlinked PR produced an issue write' >&2
  exit 1
fi
[[ ! -e "$TF/agent-home/state/78.json" ]]
if [[ -e "$TF/supervisor/autopi/alerts/merge.md" ]] \
  && command grep -q 'awaiting-release write failed' "$TF/supervisor/autopi/alerts/merge.md"; then
  echo 'unexpected merge alert for an unlinked unit' >&2
  exit 1
fi
export REQUIRED_PR_CHECKS_FILE="$test_env_root/required-pr-checks.json"
}
sched_run_case merge_release_state

sched_case_merge_release_write_failure() {
new_tick_fixture merge-release-write-failure
enable_rule_lane_fixture
command git -C "$TF/repo" checkout -qb release-write-77
mkdir -p "$TF/repo/packages/fixture/src"
printf 'export const release = true\n' > "$TF/repo/packages/fixture/src/index.ts"
command git -C "$TF/repo" add packages/fixture/src/index.ts
command git -C "$TF/repo" commit -qm 'release state source'
sha="$(command git -C "$TF/repo" rev-parse HEAD)"
command git -C "$TF/repo" push -q origin "$sha:refs/pull/77/head"
printf '%s\n' "$sha" > "$TF/pr-head-77"
command git -C "$TF/repo" checkout -q main
command jq '.auto_merge=true' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
command jq '.conclusion="success"' "$TF/run.json" > "$TF/run.tmp"; mv "$TF/run.tmp" "$TF/run.json"
export ZF_ROADMAP_TREE_CACHE_FILE="$TF/roadmap-tree.json"
command jq -cn '{roots:[4470] | map({number:.,title:("fixture issue " + tostring),state:"open",labels:[],children:[]})}' \
  > "$ZF_ROADMAP_TREE_CACHE_FILE"
command jq -n --arg sha "$sha" '{units:[{id:"pr-77",pr:77,issue:4470,lane:"pr",branch:"agent/issue-4470",stage:"ready-to-merge",approved_sha:$sha,ready_since:1,history:[]}]}' \
  > "$TF/supervisor/autopi/units.json"
echo 4470 > "$TF/fail-issue-edit"
tick
command grep -q '^merge 77' "$TF/actions"
command jq -e '.units[0].stage=="merged"' "$TF/supervisor/autopi/units.json" >/dev/null
command grep -q 'merged PR#77 but the awaiting-release write for issue #4470 failed' "$TF/supervisor/autopi/alerts/merge.md"
}
sched_run_case merge_release_write_failure

sched_case_merge_release_missing_sha() {
new_tick_fixture merge-release-missing-sha
enable_rule_lane_fixture
command git -C "$TF/repo" checkout -qb release-missing-77
mkdir -p "$TF/repo/packages/fixture/src"
printf 'export const release = true\n' > "$TF/repo/packages/fixture/src/index.ts"
command git -C "$TF/repo" add packages/fixture/src/index.ts
command git -C "$TF/repo" commit -qm 'release state source'
sha="$(command git -C "$TF/repo" rev-parse HEAD)"
command git -C "$TF/repo" push -q origin "$sha:refs/pull/77/head"
printf '%s\n' "$sha" > "$TF/pr-head-77"
command git -C "$TF/repo" checkout -q main
command jq '.auto_merge=true' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
command jq '.conclusion="success"' "$TF/run.json" > "$TF/run.tmp"; mv "$TF/run.tmp" "$TF/run.json"
export ZF_ROADMAP_TREE_CACHE_FILE="$TF/roadmap-tree.json"
command jq -cn '{roots:[4470] | map({number:.,title:("fixture issue " + tostring),state:"open",labels:[],children:[]})}' \
  > "$ZF_ROADMAP_TREE_CACHE_FILE"
command jq -n --arg sha "$sha" '{units:[{id:"pr-77",pr:77,issue:4470,lane:"pr",branch:"agent/issue-4470",stage:"ready-to-merge",approved_sha:$sha,ready_since:1,history:[]}]}' \
  > "$TF/supervisor/autopi/units.json"
touch "$TF/no-merge-sha"
tick
command grep -q '^merge 77' "$TF/actions"
command jq -e '.state=="awaiting-release" and .run.outcome=="merged"
  and .run.evidence.pr_number=="77" and .deploy_state=="pending"' \
  "$TF/agent-home/state/4470.json" >/dev/null
command grep -q 'entered awaiting-release at merge of PR#77' "$TF/supervisor/autopi/scheduler.log"
}
sched_run_case merge_release_missing_sha

sched_case_state_corruption() {
for corruption in shape drop concat; do
  new_tick_fixture "state-$corruption"
  echo '{"units":[{"id":"pr-one","stage":"review"},{"id":"pr-two","stage":"review"}]}' > "$TF/supervisor/autopi/units.json"
  echo "$corruption" > "$TF/corrupt-write"
  tick
  command jq -e -s 'length==1 and (.[0] | [.units[].id] == ["pr-one","pr-two"])' "$TF/supervisor/autopi/units.json" >/dev/null
  command grep -q 'write_state guard' "$TF/supervisor/autopi/scheduler.log"
done
}
sched_run_case state_corruption

sched_case_invalid_initial_state() {
new_tick_fixture invalid-initial-state
echo '{"units":{}}' > "$TF/supervisor/autopi/units.json"
if tick; then echo 'not ok - scheduler.test.sh: invalid initial schema was accepted' >&2; exit 1; fi
[[ ! -s "$TF/calls" ]]
}
sched_run_case invalid_initial_state

sched_case_worker_trim() {
new_tick_fixture worker-trim
command jq -n '{workers:[range(1;62) | {pid:.,unit:"pr-old",type:"review",harvested:true,started:("2026-10-17T00:00:"+tostring+"Z"),log:"unused",report:"unused"}]}' > "$TF/supervisor/autopi/workers.json"
tick
command jq -e '.workers | length==60' "$TF/supervisor/autopi/workers.json" >/dev/null
}
sched_run_case worker_trim

token_event() { # actual Codex JSONL protocol, with cumulative and latest-increment counters deliberately different
  command jq -cn --arg at "$1" --argjson input "$2" --argjson cached "$3" --argjson output "$4" \
    '{timestamp:$at,type:"event_msg",payload:{type:"token_count",info:{last_token_usage:{input_tokens:1,cached_input_tokens:0,output_tokens:1,total_tokens:2},total_token_usage:{input_tokens:$input,cached_input_tokens:$cached,output_tokens:$output,total_tokens:($input+$output)}}}}'
}
sched_case_cross_day_budget() {
new_tick_fixture cross-day-budget
yesterday="$(python3 -c 'from datetime import datetime,timedelta,timezone; print((datetime.now(timezone.utc)-timedelta(days=1)).date())')"
mkdir -p "$TF/sessions/${yesterday//-/\/}"
budget_session="$TF/sessions/${yesterday//-/\/}/rollout-11111111-2222-3333-4444-555555555555.jsonl"
token_event "${yesterday}T23:59:00Z" 100 30 20 > "$budget_session"
token_event "${TODAY}T00:01:00Z" 150 50 35 >> "$budget_session"
token_event "${TODAY}T00:02:00Z" 150 50 35 >> "$budget_session"
token_event "${TODAY}T00:03:00Z" 180 60 40 >> "$budget_session"
tick; tick
command jq -e '.total==100 and .in==80 and .cached==30 and .out==20' "$TF/supervisor/autopi/budget.json" >/dev/null
token_event "${TODAY}T00:04:00Z" 190 65 45 >> "$budget_session"
tick
command jq -e '.total==115 and .cached==35' "$TF/supervisor/autopi/budget.json" >/dev/null
# A same-day scanner failure must invalidate a previously measured total.
token_event "${TODAY}T00:05:00Z" 90 30 20 >> "$budget_session"
tick
command jq -e '.status=="unavailable" and .total==null' "$TF/supervisor/autopi/budget.json" >/dev/null
}
sched_run_case cross_day_budget

sched_case_dispatch_mode() {
for mode in resume fresh; do
  new_tick_fixture "dispatch-$mode"
  touch "$TF/allow-dispatch" "$TF/worker-alive"
  printf "NEW REVIEW FAILURE\n" > "$TF/supervisor/prior.md"
  # pr-201 hashes into the Claude share bucket; a host with the claude CLI then routed it off Codex sessions (row 619, red locally since 11-16).
  command jq '.max_workers=1 | .models.implement_share={claude:0,codex:100,zcode:0}' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  command jq -n --arg mode "$mode" '{units:[{id:"pr-201",pr:201,lane:"pr",stage:"repair-pending",footprint:[],title:"token accounting",branch:"fix/token-fixture",review_report:"prior.md",history:[],sessions:(if $mode=="resume" then {repair:{id:"11111111-2222-3333-4444-555555555555",provider:"codex",model:"gpt-6-luna"}} else {} end),session_ids:{repair:(if $mode=="resume" then "11111111-2222-3333-4444-555555555555" else null end)}}]}' > "$TF/supervisor/autopi/units.json"
  mkdir -p "$TF/sessions/$session_day"
  dispatch_session="$TF/sessions/$session_day/rollout-11111111-2222-3333-4444-555555555555.jsonl"
  if [[ "$mode" == resume ]]; then token_event "${TODAY}T00:00:00Z" 100 30 20 > "$dispatch_session"; fi
  tick
  command jq -e --arg mode "$mode" '(.workers | length)==1 and (.workers[0] | .harvested!=true and .mode==$mode and .token_usage_start.input_tokens==(if $mode=="resume" then 100 else 0 end))' "$TF/supervisor/autopi/workers.json" >/dev/null
  token_event "${TODAY}T00:01:00Z" 120 40 30 >> "$dispatch_session"
  token_event "${TODAY}T00:02:00Z" 150 50 35 >> "$dispatch_session"
  worker_log="$(command jq -r '.workers[0].log' "$TF/supervisor/autopi/workers.json")"
  worker_report="$(command jq -r '.workers[0].report' "$TF/supervisor/autopi/workers.json")"
  echo 'session id: 11111111-2222-3333-4444-555555555555' > "$TF/supervisor/$worker_log"
  echo 'DELIVERED' > "$TF/supervisor/$worker_report"
  rm "$TF/worker-alive"
  command jq '.max_workers=0' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  tick; tick
  expected=65; [[ "$mode" == resume ]] || expected=185
  command jq -e --argjson expected "$expected" '.workers[0] | .harvested==true and .dispatch_tokens==$expected and .token_accounting=="measured" and (.finished_at|type)=="string"' "$TF/supervisor/autopi/workers.json" >/dev/null
  command jq -e --argjson expected "$expected" '.units[0].tokens==$expected' "$TF/supervisor/autopi/units.json" >/dev/null
done
}
sched_run_case dispatch_mode

sched_case_refill_entry() {
local -x TICK_INTAKE_GH_INVOKE=tick_intake_gh
# #4628：worker 退出后 --refill 本地收割 direct-main 实现结果并派发等待中的实现；其他报告 harvest 留给慢 tick。
# 实现专用的补派不跑登记/门禁/合并车道、不查询 GitHub 或远端（hotfix_lane.supervisor_owned 关时成立；开着时补派
# 先跑 supervisor-owned 标记，见 supervisor_owned_deferred 的补派用例）。
# 共享台账锁被慢 tick 占住时返回 75、状态不动；PAUSE 下不派发。
new_tick_fixture refill-entry
local priority_state="$TF/priority-state.json"
jq '. + {"reporter_label":"reporter:example"}' "$repo_root/engine/state/hand-priority.json" > "$priority_state"
local -x HAND_PRIORITY_STATE="$priority_state"
command jq '.max_workers=1 | .implement_cap=1 | .hotfix_lane.supervisor_owned=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
true & refill_dead_pid=$!; wait "$refill_dead_pid"
command jq -n '{units:[
  {id:"issue-8802",lane:"direct-main",branch:"agent/issue-8802",task:"refill fixture task",footprint:[],stage:"implement-pending",history:[]},
  {id:"issue-8801",issue:8801,lane:"direct-main",branch:"agent/issue-8801",task:"refill completed fixture task",stage:"implement",labels:["reporter:example"],history:[]},
  {id:"issue-8804",lane:"direct-main",branch:"agent/issue-8804",task:"blocked refill fixture",body_blocked_by:[4321],stage:"implement-pending",history:[]},
  {id:"issue-8805",lane:"direct-main",branch:"agent/issue-8805",task:"handoff refill fixture",handoff_start_ref:"rescue",handoff_start_sha:"0123456789abcdef0123456789abcdef01234567",stage:"implement-pending",history:[]},
  {id:"issue-8806",lane:"direct-main",branch:"agent/issue-8806",task:"budget refill fixture",stage:"implement-pending",history:[
    {stage:"write-start",at:"2026-10-29T00:00:00Z"},{stage:"write-start",at:"2026-10-29T00:00:00Z"},{stage:"write-start",at:"2026-10-29T00:00:00Z"}]}]}' > "$TF/supervisor/autopi/units.json"
dep_cache_epoch="$(command date +%s)"
command jq -n --argjson epoch "$dep_cache_epoch" '{epoch:$epoch,states:{"4321":{state:"OPEN",labels:""}}}' > "$TF/supervisor/autopi/dep-check.cache.json"
printf '%s\n' "$dep_cache_epoch" > "$TF/supervisor/autopi/dep-check.epoch"
command jq -n --argjson pid "$refill_dead_pid" \
  '{workers:[{pid:$pid,unit:"issue-8801",type:"implement",log:"impl-8801.log",report:"impl-8801.md",started:"2026-10-29T00:00:00Z",harvested:false}]}' > "$TF/supervisor/autopi/workers.json"
printf 'NEEDS-PR: fixture touches a product path\n' > "$TF/supervisor/impl-8801.md"
: > "$TF/supervisor/impl-8801.log"
cat > "$TF/bin/codex" <<'SH'
#!/usr/bin/env bash
[[ -f "$TF/allow-dispatch" ]] || { echo 'unexpected worker dispatch' >&2; exit 97; }
# Hold the worker slot for the whole refill tick: a loaded host stretches the
# tick past a short sleep, and the worker exiting early frees max_workers
# capacity mid-tick (11-03 full local run). The case kills this process group
# right after its tick assertions.
sleep 300
SH
chmod +x "$TF/bin/codex"
touch "$TF/allow-dispatch"
budget_sample_epoch="$(date +%s)"
budget_sample_reset=$((budget_sample_epoch + 3600))
budget_sampled_at="$(date -u +%FT%TZ)"
mkdir -p "$TF/agent-home/state" "$TF/issues"
command jq -n '{number:8801,state:"OPEN",labels:[]}' > "$TF/issues/8801.json"
budget_sample_minute="$((budget_sample_epoch / 60))"
mkdir -p "$TF/agent-home/state/gh-budget-minute-$budget_sample_minute" \
  "$TF/agent-home/state/gh-budget-minute-$((budget_sample_minute + 1))"
command jq -cn --arg sampled_at "$budget_sampled_at" --argjson sampled_epoch "$budget_sample_epoch" \
  --argjson reset "$budget_sample_reset" \
  '{sampled_at:$sampled_at,sampled_epoch:$sampled_epoch,resources:{graphql:{used:100,remaining:4900,reset:$reset},core:{used:0,remaining:5000,reset:$reset}}}' \
  > "$TF/agent-home/state/gh-budget.latest.json"
calls_before="$(wc -l < "$TF/calls")"; printf '%s\n%s' "$(date +%s)" '[]' > "$TF/supervisor/autopi/.tick-prs-census.json"
SCHED_TEST_TRACE_REFILL=1 ZF_AGENT_TEST_MODE=0 TF_REAL_PS=1 tick --refill
command jq -e '.units | length==5
  and any(.[]; .id=="issue-8802" and .stage=="implement")
  and any(.[]; .id=="issue-8801" and .lane=="pr" and .stage=="implement-pending")
  and any(.[]; .id=="issue-8804" and .stage=="blocked-external" and .blocked_on==4321)
  and any(.[]; .id=="issue-8805" and .stage=="implement-pending")
  and any(.[]; .id=="issue-8806" and .stage=="implement-pending")' "$TF/supervisor/autopi/units.json" >/dev/null \
  || {
    cat "$TF/tick.out" >&2
    if [[ -s "$TF/supervisor/autopi/scheduler.log" ]]; then
      printf '%s\n' 'scheduler.test.sh: refill fixture scheduler log:' >&2
      tail -n 80 "$TF/supervisor/autopi/scheduler.log" >&2
    fi
    printf '%s\n' 'scheduler.test.sh: refill fixture GitHub calls:' >&2
    command grep -E '^gh |^fixture graphql ' "$TF/calls" | tail -n 30 >&2 || :
    if [[ -s "$TF/refill.trace" ]]; then
      awk '/[[:space:]]gh / { command=$0; sub(/^.*[[:space:]]gh /,"gh ",command); split(command, words, /[[:space:]]+/); if (words[1] == "gh") print words[1], words[2], words[3] }' "$TF/refill.trace" | tail -n 30 >&2
    fi
    command jq -c '.units[] | {id,lane,stage,issue,pr}' "$TF/supervisor/autopi/units.json" >&2 || :
    command jq -c '.workers[] | {unit,type,harvested}' "$TF/supervisor/autopi/workers.json" >&2 || :
    echo 'scheduler.test.sh: refill tick did not dispatch the waiting unit without harvesting the worker report' >&2
    exit 1
  }
command jq -e 'any(.units[]; .id=="issue-8801" and ((.labels // []) | index("reporter:example")) == null)' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo 'scheduler.test.sh: refill did not persist the removed reporter label' >&2; exit 1; }
command jq -e 'any(.workers[]; .unit=="issue-8802" and .type=="implement" and .harvested!=true)' "$TF/supervisor/autopi/workers.json" >/dev/null \
  || { cat "$TF/tick.out" >&2; echo 'scheduler.test.sh: refill tick did not record the dispatched worker' >&2; exit 1; }
command jq -e 'any(.workers[]; .unit=="issue-8801" and .harvested==true)' "$TF/supervisor/autopi/workers.json" >/dev/null \
  || { cat "$TF/tick.out" >&2; echo 'scheduler.test.sh: refill tick did not locally harvest the direct-main implementation result' >&2; exit 1; }
grep -Eq 'refill done .*rest_used=0([[:space:]]|$)' "$TF/supervisor/autopi/scheduler.log" || { cat "$TF/supervisor/autopi/scheduler.log" >&2; echo 'scheduler.test.sh: refill tick omitted its REST usage completion field' >&2; exit 1; }
if grep -Fq 'tick done' "$TF/supervisor/autopi/scheduler.log"; then
  echo 'scheduler.test.sh: refill entry ran the slow tick' >&2; exit 1
fi
refill_calls="$(tail -n +$((calls_before + 1)) "$TF/calls")"
[[ "$(grep -Fc 'gh api rate_limit' <<<"$refill_calls" || true)" == 0 ]] \
  || { echo 'scheduler.test.sh: refill tick did not reuse its fresh rate-limit sample' >&2; exit 1; }
refill_gh_calls="$(grep '^gh ' <<<"$refill_calls" || true)"
if [[ "$(grep -c '^gh api graphql ' <<<"$refill_gh_calls" || true)" != 1 || "$refill_gh_calls" == *$'\n'* \
  || "$refill_gh_calls" != *'i8801: issue(number: 8801) { number state assignees(first: 100) { nodes { login } } labels(first: 100) { nodes { name } } }'* ]] \
  || grep -Eq '^git fetch .* origin([[:space:]]|$)' <<<"$refill_calls"; then
  printf '%s\n' "$refill_calls" >&2; echo 'scheduler.test.sh: refill made an unexpected GitHub read or remote fetch' >&2; exit 1
fi
refill_worker_pid="$(command jq -r '.workers[] | select(.unit=="issue-8802" and .harvested!=true) | .pid' "$TF/supervisor/autopi/workers.json")"
[[ "$refill_worker_pid" =~ ^[1-9][0-9]*$ ]] && kill -- "-$refill_worker_pid" 2>/dev/null || :
# 慢 tick 占着台账锁：补派静默跳过，台账不动。
refill_units_before="$(cat "$TF/supervisor/autopi/units.json")"
mkdir "$TF/supervisor/autopi/.scheduler.lock"; printf '%s\n' "$$" > "$TF/supervisor/autopi/.scheduler.lock/pid"
lock_rc=0; tick --refill || lock_rc=$?
[[ "$lock_rc" == 75 ]] || { echo "scheduler.test.sh: refill did not signal a busy shared lock (rc=$lock_rc)" >&2; exit 1; }
[[ "$(cat "$TF/supervisor/autopi/units.json")" == "$refill_units_before" ]] || { echo 'scheduler.test.sh: refill tick mutated state while the slow tick held the lock' >&2; exit 1; }
[[ "$(grep -c 'refill done' "$TF/supervisor/autopi/scheduler.log")" == 1 ]] || { echo 'scheduler.test.sh: refill tick did not skip while the lock was held' >&2; exit 1; }

# PAUSE：补派不派发；worker report 由慢 tick harvest。
new_tick_fixture refill-pause
command jq '.max_workers=2 | .implement_cap=2' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
true & refill_dead_pid=$!; wait "$refill_dead_pid"
command jq -n '{units:[
  {id:"pr-8801",lane:"pr",branch:"agent/pr-8801",stage:"implement",history:[]},
  {id:"issue-8802",lane:"direct-main",branch:"agent/issue-8802",task:"refill fixture task",footprint:[],stage:"implement-pending",history:[]}]}' > "$TF/supervisor/autopi/units.json"
command jq -n --argjson pid "$refill_dead_pid" \
  '{workers:[{pid:$pid,unit:"pr-8801",type:"implement",log:"impl-8801.log",report:"impl-8801.md",started:"2026-10-29T00:00:00Z",harvested:false}]}' > "$TF/supervisor/autopi/workers.json"
printf 'OBSOLETE: refill fixture\n' > "$TF/supervisor/impl-8801.md"
: > "$TF/supervisor/impl-8801.log"
touch "$TF/pause"
TF_REAL_PS=1 tick --refill
command jq -e '.units | length==2
  and any(.[]; .id=="pr-8801" and .stage=="implement")
  and any(.[]; .id=="issue-8802" and .stage=="implement-pending")' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { cat "$TF/tick.out" >&2; echo 'scheduler.test.sh: paused refill tick dispatched a pending unit' >&2; exit 1; }
command jq -e 'all(.workers[]; .harvested!=true)' "$TF/supervisor/autopi/workers.json" >/dev/null \
  || { echo 'scheduler.test.sh: paused refill tick harvested a worker report' >&2; exit 1; }
}
sched_run_case refill_entry

sched_case_refill_pending_stages() (
# The refill dispatcher reuses the shared per-stage gates: PR stages use one
# cached census, supervisor-owned work stays put, and oversized implementation
# work is refused before a worker is started.
new_tick_fixture refill-pending-stages
ROOT="$TF/repo"; SUP="$TF/supervisor"; A="$SUP/autopi"
UNITS="$A/units.json"; WORKERS="$A/workers.json"; LOG="$A/scheduler.log"
WT_ROOT="$TF/clones"; LUNA_SLOTS="$TF/luna-slots"
mkdir -p "$WT_ROOT/wt-repair" "$TF/clone" "$A/alerts" "$LUNA_SLOTS"
touch "$LOG"
SCHED_LOCK_HELD=true
CFG='{"advisor":false,"max_workers":4,"implement_cap":2,"size_admission_lines":800,"issue_intake":{"enabled":false},"models":{"review":["gpt-6-luna","max","fast"],"review_cross":["GLM-5.3","max"],"review_fallback":["claude-sonnet-4-5","high"]}}'
MAX=4; IMPLEMENT_CAP=2; SIZE_ADMISSION_LINES=800; FOCUS_MODE=all
LOOP_TOTAL_ROUNDS=4; LOOP_BREAKER_ROUNDS=4; ADVISOR_ROUNDS=4
NOW_EPOCH=1793577600; STAMP=refill-pending-stages; TAG=refill-test
TICK_DISPATCH_LOCAL_REFILL=true; TICK_FOOTPRINT_CACHE=(); TICK_ACTIVE_FOOTPRINTS_VALID=false; TICK_ACTIVE_FOOTPRINTS='[]'
DISPATCH_PRIORITY_ORDER='["hotfix","opt","normal"]'
declare -A TICK_FOOTPRINT_CACHE=()
command jq -n '{units:[
  {id:"repair-one",pr:8811,lane:"pr",branch:"agent/issue-8811",stage:"repair-pending",repair_hint:"fixture repair",footprint:[],history:[]},
  {id:"review-one",pr:8812,lane:"pr",branch:"agent/issue-8812",stage:"review-pending",implement_identity:"codex:gpt-6-luna:max",footprint:[],history:[]},
  {id:"rereview-one",pr:8813,lane:"pr",branch:"agent/issue-8813",stage:"rereview-pending",implement_identity:"codex:gpt-6-luna:max",reviewed_sha:"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",review_report:"prior-rereview.md",footprint:[],history:[]},
  {id:"owned-review",pr:8814,lane:"pr",branch:"agent/issue-8814",stage:"review-pending",supervisor_owned:true,footprint:[],history:[]},
  {id:"size-refused",lane:"direct-main",branch:"agent/issue-8815",task:"fixture implementation",estimated_changed_lines:801,stage:"implement-pending",footprint:[],history:[]}
]}' > "$UNITS"
echo '{"workers":[]}' > "$WORKERS"
printf 'VERDICT: NOT_READY\n' > "$SUP/review-8811-fixture.md"
printf 'VERDICT: NOT_READY\n' > "$SUP/prior-rereview.md"
dispatched=(); census_primes=0
live_workers() { echo "${#dispatched[@]}"; }
live_by_type() {
  local n=0 item
  for item in "${dispatched[@]}"; do [[ "$item" != implement:* && "$item" != repair:* ]] || n=$((n + 1)); done
  echo "$n"
}
git() {
  [[ "$*" != *'merge-base --is-ancestor'* ]] || return 0
  [[ "$*" != *'rev-parse'*'refs/remotes/origin/main'* ]] || { printf '%s\n' 0123456789abcdef0123456789abcdef01234567; return 0; }
  command git "$@"
}
dispatch() { dispatched+=("$1:$4"); }
tick_prs_prime() { census_primes=$((census_primes + 1)); TICK_PRS='[]'; }; pr_branch_writer_gate_for_branch() { return 0; }
tick_pr_head() { printf '%s\n' 0123456789abcdef0123456789abcdef01234567; }
pick() { PICK_MODEL=fixture-model; PICK_EFFORT=high; }
# This suite checks scheduler behavior; family availability is covered by
# review-family.test.sh.
pick_review_for_unit() { PICK_MODEL=fixture-model; PICK_EFFORT=high; return 0; }
human_feedback_block() { :; } # human PR feedback (#957) has its own tests; the fixture has no gh
footprint_room() { return 0; }
unit_review_target() { printf '%s %s' 0123456789abcdef0123456789abcdef01234567 0123456789abcdef0123456789abcdef01234567; }
verify_handoff_delivery() { return 0; }
ensure_clone() { printf '%s' "$TF/clone"; }
checkout_pr_head() { return 0; }
pre_dispatch_pr_admission() { printf '%s' "$TF/clone"; }
repair_failure_prompt() { printf 'fixture failure evidence'; }
repair_demote() { :; }
self_check_before_review() { return 0; }
review_prompt() { printf 'fixture review prompt'; }
review_dispositions_context() { :; }
risk_class_safety_rule() { :; }
lane_rule() { :; }
review_contract_rule() { :; }
subject_of() { printf 'fixture PR %s' "$1"; }
matt_method_rule() { :; }
verification_plan_for_state() { printf '{}'; }
verification_plan_brief() { :; }
decision_scope() { :; }
sweep_rule() { :; }
arbiter_rule() { :; }
hotpatch_rule() { :; }
supervisor_rule() { :; }
acquire_scheduler_lock() { return 0; }
state_schema_ok() { return 0; }
phase() {
  case "$1" in
    harvest_workers|self_check_harvest|precheck_harvest|recover_orphans|mark_supervisor_owned_units|release_session_pr_units) return 0 ;;
    register_new_issues) shift; register_new_issues "$@" ;;
    dispatch_pending) shift; dispatch_pending "$@" ;;
    refill_merge_pass) return 0 ;;
    *) return 1 ;;
  esac
}
coord_reap_expired() { return 0; }
coord_reconcile_systemd_workers() { return 0; }
coord_reconcile_scheduler_workers() { return 0; }
supervisor_marking_deferred() { return 1; }
tick_gh_calls_begin() { GH_TICK_CALLS_FILE="$TF/gh-calls"; : > "$GH_TICK_CALLS_FILE"; }
tick_gh_calls_count() { echo 0; }
PAUSE_FILE="$TF/pause"
refill_tick
command jq -e '
  ([.units[] | select(.id=="repair-one")][0].stage == "repair")
  and ([.units[] | select(.id=="review-one")][0].stage == "review")
  and ([.units[] | select(.id=="rereview-one")][0].stage == "rereview")
  and ([.units[] | select(.id=="owned-review")][0].stage == "review-pending")
  and ([.units[] | select(.id=="size-refused")][0].stage == "implement-pending")
' "$UNITS" >/dev/null \
  || { echo "scheduler.test.sh: refill stage dispatch or admission result was wrong ($(command jq -c '.units | map({id,stage})' "$UNITS"))" >&2; cat "$LOG" >&2; exit 1; }
[[ "${dispatched[*]}" == 'rereview:rereview-one repair:repair-one review:review-one' ]] \
  || { echo "scheduler.test.sh: refill dispatched unexpected stages (${dispatched[*]})" >&2; exit 1; }
[[ "$census_primes" == 1 ]] \
  || { echo "scheduler.test.sh: refill did not share one PR census ($census_primes)" >&2; exit 1; }
)
sched_run_case refill_pending_stages

sched_case_refill_self_check_harvest() (
new_tick_fixture refill-self-check
ROOT="$TF/repo"; SUP="$TF/supervisor"; A="$SUP/autopi"
UNITS="$A/units.json"; WORKERS="$A/workers.json"; LOG="$A/scheduler.log"
WT_ROOT="$TF/clones"; LUNA_SLOTS="$TF/luna-slots"
mkdir -p "$WT_ROOT" "$TF/luna-slots" "$A/alerts"
touch "$LOG"
SCHED_LOCK_HELD=true
CFG='{"advisor":false,"max_workers":4,"implement_cap":2,"issue_intake":{"enabled":false}}'
MAX=4; IMPLEMENT_CAP=2; FOCUS_MODE=all
LOOP_TOTAL_ROUNDS=4; LOOP_BREAKER_ROUNDS=4; ADVISOR_ROUNDS=4
NOW_EPOCH=1793577600; STAMP=refill-self-check; TAG=refill-test
TICK_DISPATCH_LOCAL_REFILL=true; TICK_FOOTPRINT_CACHE=(); TICK_ACTIVE_FOOTPRINTS_VALID=false; TICK_ACTIVE_FOOTPRINTS='[]'
DISPATCH_PRIORITY_ORDER='["hotfix","opt","normal"]'
declare -A TICK_FOOTPRINT_CACHE=()
true & harvest_dead_pid=$!; wait "$harvest_dead_pid"
self_check_out="$SUP/self-check-pr-8821.log"
printf 'self-check head=0123456789abcdef0123456789abcdef01234567\n' > "$self_check_out"
printf 'pass\n' > "$self_check_out.result"
command jq -n --argjson pid "$harvest_dead_pid" --arg out "$self_check_out" '{units:[
  {id:"pr-8821",pr:8821,lane:"pr",branch:"agent/issue-8821",stage:"review-pending",footprint:[],history:[],
   self_check_pid:$pid,self_check_start:1,self_check_sha:"0123456789abcdef0123456789abcdef01234567",
   self_check_lane:"pr",self_check_base:"main",self_check_status:null,self_check_output:$out,
   self_check_workdir:"$TF/clones/wt-pr-8821",self_check_return_stage:"review-pending"}]}' > "$UNITS"
echo '{"workers":[]}' > "$WORKERS"
dispatched=()
live_workers() { echo "${#dispatched[@]}"; }
live_by_type() { echo 0; }
tick_prs_prime() { :; }
tick_pr_base() { printf 'main\n'; }
dispatch() { dispatched+=("$1:$4"); }
pick() { PICK_MODEL=fixture-model; PICK_EFFORT=high; }
pick_review_for_unit() { PICK_MODEL=fixture-model; PICK_EFFORT=high; return 0; }
unit_review_target() { printf '%s %s' 0123456789abcdef0123456789abcdef01234567 0123456789abcdef0123456789abcdef01234567; }
verify_handoff_delivery() { return 0; }
ensure_clone() { printf '%s' "$TF/clone"; }
checkout_pr_head() { return 0; }
review_prompt() { printf 'fixture review prompt'; }
subject_of() { printf 'fixture PR %s' "$1"; }
matt_method_rule() { :; }
decision_scope() { :; }
sweep_rule() { :; }
arbiter_rule() { :; }
hotpatch_rule() { :; }
supervisor_rule() { :; }
risk_class_safety_rule() { :; }
lane_rule() { :; }
review_contract_rule() { :; }
gh() { echo "refill self-check path made a gh call: $*" >&2; exit 97; }
git() {
  [[ "$*" != *'rev-parse'*'refs/remotes/origin/main'* ]] || { printf '%s\n' 0123456789abcdef0123456789abcdef01234567; return 0; }
  return 0
}
acquire_scheduler_lock() { return 0; }
state_schema_ok() { return 0; }
phase() {
  case "$1" in
    harvest_workers|precheck_harvest|recover_orphans|mark_supervisor_owned_units|release_session_pr_units) return 0 ;;
    self_check_harvest) self_check_harvest ;;
    register_new_issues) return 0 ;;
    dispatch_pending) shift; dispatch_pending "$@" ;;
    refill_merge_pass) return 0 ;;
    *) return 1 ;;
  esac
}
coord_reap_expired() { return 0; }
coord_reconcile_systemd_workers() { return 0; }
coord_reconcile_scheduler_workers() { return 0; }
supervisor_marking_deferred() { return 1; }
tick_gh_calls_begin() { GH_TICK_CALLS_FILE="$TF/gh-calls"; : > "$GH_TICK_CALLS_FILE"; }
tick_gh_calls_count() { echo 0; }
PAUSE_FILE="$TF/pause"
refill_tick
command jq -e '.units[0] | .stage=="review" and .self_check_pid==null and .self_check_status=="pass"
  and any(.history[]; .stage=="self-check-pass")' "$UNITS" >/dev/null \
  || { echo "scheduler.test.sh: refill did not harvest the finished self-check ($(command jq -c '.units[0]' "$UNITS"))" >&2; cat "$LOG" >&2; exit 1; }
[[ "${dispatched[*]}" == 'review:pr-8821' ]] \
  || { echo "scheduler.test.sh: refill did not dispatch the review in the same pass (${dispatched[*]:-none})" >&2; cat "$LOG" >&2; exit 1; }
)
sched_run_case refill_self_check_harvest

sched_case_refill_self_check_cache_key() (
new_tick_fixture refill-self-check-cache-key
ROOT="$TF/repo"; SUP="$TF/supervisor"; A="$SUP/autopi"
UNITS="$A/units.json"; WORKERS="$A/workers.json"; LOG="$A/scheduler.log"
WT_ROOT="$TF/clones"; LUNA_SLOTS="$TF/luna-slots"
SCHED_LOCK="$A/.scheduler.lock"
mkdir -p "$WT_ROOT" "$TF/luna-slots" "$A/alerts"
touch "$LOG"
SCHED_LOCK_HELD=true
CFG='{"advisor":false,"max_workers":4,"implement_cap":2,"issue_intake":{"enabled":false}}'
MAX=4; IMPLEMENT_CAP=2; FOCUS_MODE=all
LOOP_TOTAL_ROUNDS=4; LOOP_BREAKER_ROUNDS=4; ADVISOR_ROUNDS=4
NOW_EPOCH=1793577600; STAMP=refill-self-check-cache-key; TAG=refill-test
TICK_DISPATCH_LOCAL_REFILL=true; TICK_FOOTPRINT_CACHE=(); TICK_ACTIVE_FOOTPRINTS_VALID=false; TICK_ACTIVE_FOOTPRINTS='[]'
DISPATCH_PRIORITY_ORDER='["hotfix","opt","normal"]'
declare -A TICK_FOOTPRINT_CACHE=()
HEAD_A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
HEAD_B=0123456789abcdef0123456789abcdef01234567
report="$SUP/pr-8821-report.md"
red_output="$SUP/self-check-pr-8821-red.log"
report_output="$SUP/self-check-pr-8821-report-red.log"
printf 'restored report\n' > "$report"
printf 'FAIL fixture code red\n' > "$red_output"
printf 'decision-log check failed: missing report\n' > "$report_output"
eval "$self_check_before_review_implementation"
seed_red_unit() {
  local unit_stage="$1" cached_sha="$2" report_path="$3" report_hash="$4" output="$5"
  command jq -n --arg stage "$unit_stage" --arg sha "$cached_sha" --arg report "$report_path" --arg hash "$report_hash" --arg out "$output" '{units:[
    {id:"pr-8821",pr:8821,lane:"pr",branch:"agent/issue-8821",stage:$stage,footprint:[],history:[],
     implementation_report:$report,self_check_sha:$sha,self_check_lane:"pr",self_check_base:"main",
     self_check_report_hash:$hash,self_check_status:"red",self_check_output:$out,
     self_check_return_stage:$stage}]}' > "$UNITS"
}
seed_red_unit rereview-pending "$HEAD_A" "$SUP/missing-report.md" missing "$red_output"
echo '{"workers":[]}' > "$WORKERS"
dispatched=()
live_workers() { echo "${#dispatched[@]}"; }
live_by_type() { echo 0; }
tick_prs_prime() { :; }
tick_pr_base() { printf 'main\n'; }
dispatch() { dispatched+=("$1:$4"); }
pick() { PICK_MODEL=fixture-model; PICK_EFFORT=high; }
pick_review_for_unit() { PICK_MODEL=fixture-model; PICK_EFFORT=high; return 0; }
unit_review_target() { printf '%s %s' "$HEAD_B" "$HEAD_B"; }
verify_handoff_delivery() { return 0; }
review_conflict_to_repair() { return 1; }
ensure_clone() { printf '%s' "$TF/clone"; }
checkout_pr_head() { return 0; }
review_prompt() { printf 'fixture review prompt'; }
subject_of() { printf 'fixture PR %s' "$1"; }
matt_method_rule() { :; }
decision_scope() { :; }
sweep_rule() { :; }
arbiter_rule() { :; }
hotpatch_rule() { :; }
supervisor_rule() { :; }
risk_class_safety_rule() { :; }
lane_rule() { :; }
review_contract_rule() { :; }
gh() { echo "refill self-check cache path made a gh call: $*" >&2; exit 97; }
git() {
  [[ "$*" != *'rev-parse'*'refs/remotes/origin/main'* ]] || { printf '%s\n' "$HEAD_B"; return 0; }
  return 0
}
acquire_scheduler_lock() { return 0; }
state_schema_ok() { return 0; }
phase() {
  case "$1" in
    harvest_workers|precheck_harvest|recover_orphans|mark_supervisor_owned_units|release_session_pr_units) return 0 ;;
    self_check_harvest) self_check_harvest ;;
    register_new_issues) return 0 ;;
    dispatch_pending) shift; dispatch_pending "$@" ;;
    refill_merge_pass) return 0 ;;
    *) return 1 ;;
  esac
}
coord_reap_expired() { return 0; }
coord_reconcile_systemd_workers() { return 0; }
coord_reconcile_scheduler_workers() { return 0; }
supervisor_marking_deferred() { return 1; }
tick_gh_calls_begin() { GH_TICK_CALLS_FILE="$TF/gh-calls"; : > "$GH_TICK_CALLS_FILE"; }
tick_gh_calls_count() { echo 0; }
PAUSE_FILE="$TF/pause"
refill_tick_and_release_lock() { refill_tick; release_scheduler_lock; }

refill_tick_and_release_lock
command jq -e --arg head "$HEAD_B" '.units[0] | .stage=="rereview-pending" and .self_check_sha==$head
  and .self_check_pid!=null and .self_check_status==null' "$UNITS" >/dev/null \
  || { echo "scheduler.test.sh: stale red self-check did not start on the current rereview head ($(command jq -c '.units[0]' "$UNITS"))" >&2; cat "$LOG" >&2; exit 1; }
[[ "${#dispatched[@]}" == 0 ]] \
  || { echo "scheduler.test.sh: stale red self-check dispatched review or repair (${dispatched[*]})" >&2; exit 1; }
check_pid="$(command jq -r '.units[0].self_check_pid' "$UNITS")"
wait "$check_pid" || true

seed_red_unit review-pending "$HEAD_B" "$report" "" "$red_output"
dispatched=()
refill_tick_and_release_lock
command jq -e --arg head "$HEAD_B" '.units[0] | .stage=="review-pending" and .self_check_sha==$head
  and .self_check_pid!=null and .self_check_status==null and .self_check_report_hash=="a826b76497094c1d56e3d6962a423ab089a6ba34d4bfaa1656bc7e1530e17e9a"' "$UNITS" >/dev/null \
  || { echo "scheduler.test.sh: restored report fingerprint did not rerun self-check ($(command jq -c '.units[0]' "$UNITS"))" >&2; cat "$LOG" >&2; exit 1; }
[[ "${#dispatched[@]}" == 0 ]] \
  || { echo "scheduler.test.sh: changed report fingerprint dispatched review or repair (${dispatched[*]})" >&2; exit 1; }
check_pid="$(command jq -r '.units[0].self_check_pid' "$UNITS")"
wait "$check_pid" || true

rm -f "$report"
seed_red_unit review-pending "$HEAD_B" "$report" "" "$report_output"
command jq 'del(.units[0].self_check_sha,.units[0].self_check_lane,.units[0].self_check_base,
  .units[0].self_check_report_hash,.units[0].self_check_status,.units[0].self_check_output)' \
  "$UNITS" > "$UNITS.next"
mv "$UNITS.next" "$UNITS"
u="$(command jq -c '.units[0]' "$UNITS")"
route_rc=0
self_check_before_review pr-8821 "$HEAD_B" "$TF/clone" "$u" || route_rc=$?
[[ "$route_rc" == 1 ]] \
  || { echo "scheduler.test.sh: missing-report self-check did not start (rc=$route_rc)" >&2; exit 1; }
command jq -e --arg head "$HEAD_B" '.units[0] | .stage=="review-pending" and .self_check_sha==$head
  and .self_check_pid!=null and .self_check_status==null and .self_check_report_hash=="missing"' "$UNITS" >/dev/null \
  || { echo "scheduler.test.sh: missing implementation report did not store the fixed fingerprint ($(command jq -c '.units[0]' "$UNITS"))" >&2; cat "$LOG" >&2; exit 1; }
check_pid="$(command jq -r '.units[0].self_check_pid' "$UNITS")"
wait "$check_pid" || true
self_check_harvest
command jq -e '.units[0] | .stage=="repair-pending" and .self_check_status=="red"
  and .self_check_report_hash=="missing"' "$UNITS" >/dev/null \
  || { echo "scheduler.test.sh: missing-report red did not take the repair route ($(command jq -c '.units[0]' "$UNITS"))" >&2; cat "$LOG" >&2; exit 1; }

printf 'restored report\n' > "$report"
command jq '.units[0].stage="review-pending"' "$UNITS" > "$UNITS.next"
mv "$UNITS.next" "$UNITS"
dispatched=()
refill_tick_and_release_lock
command jq -e --arg head "$HEAD_B" '.units[0] | .stage=="review-pending" and .self_check_sha==$head
  and .self_check_pid!=null and .self_check_status==null and .self_check_report_hash=="a826b76497094c1d56e3d6962a423ab089a6ba34d4bfaa1656bc7e1530e17e9a"' "$UNITS" >/dev/null \
  || { echo "scheduler.test.sh: restored report after missing-report red did not rerun self-check ($(command jq -c '.units[0]' "$UNITS"))" >&2; cat "$LOG" >&2; exit 1; }
[[ "${#dispatched[@]}" == 0 ]] \
  || { echo "scheduler.test.sh: restored missing report dispatched review or repair (${dispatched[*]})" >&2; exit 1; }
check_pid="$(command jq -r '.units[0].self_check_pid' "$UNITS")"
wait "$check_pid" || true
)
sched_run_case refill_self_check_cache_key

sched_case_refill_precheck_harvest() (
# precheck 同一类缺口：预检进程已退出、结论已写盘，补派不收割的话 red 单元要等慢拍才转
# repair-pending。补派在 dispatch_pending 之前收割：FAIL 转修复，PASS 记 precheck_sha；MAX=0
# 证明收割与派发解耦（修复派发走 refill_pending_stages 已覆盖的共享路径）。
new_tick_fixture refill-precheck
ROOT="$TF/repo"; SUP="$TF/supervisor"; A="$SUP/autopi"
UNITS="$A/units.json"; WORKERS="$A/workers.json"; LOG="$A/scheduler.log"
LUNA_SLOTS="$TF/luna-slots"
mkdir -p "$TF/luna-slots" "$A/alerts"
touch "$LOG"
SCHED_LOCK_HELD=true
CFG='{"advisor":false,"max_workers":4,"implement_cap":2,"issue_intake":{"enabled":false}}'
MAX=0; IMPLEMENT_CAP=2; FOCUS_MODE=all
NOW_EPOCH=1793577600; STAMP=refill-precheck; TAG=refill-test
TICK_DISPATCH_LOCAL_REFILL=true; TICK_FOOTPRINT_CACHE=(); TICK_ACTIVE_FOOTPRINTS_VALID=false; TICK_ACTIVE_FOOTPRINTS='[]'
DISPATCH_PRIORITY_ORDER='["hotfix","opt","normal"]'
declare -A TICK_FOOTPRINT_CACHE=()
true & precheck_dead_pid=$!; wait "$precheck_dead_pid"
printf 'PRECHECK: FAIL fixture failing test\nfixture detail\n' > "$SUP/precheck-pr-8831.out"
printf 'PRECHECK: PASS\n' > "$SUP/precheck-pr-8832.out"
command jq -n --argjson pid "$precheck_dead_pid" '{units:[
  {id:"pr-8831",pr:8831,lane:"pr",branch:"agent/issue-8831",stage:"ready-to-merge",approved_sha:"0123456789abcdef0123456789abcdef01234567",footprint:[],history:[],precheck_pid:$pid,precheck_head:"0123456789abcdef0123456789abcdef01234567"},
  {id:"pr-8832",pr:8832,lane:"pr",branch:"agent/issue-8832",stage:"ready-to-merge",approved_sha:"abcdef0123456789abcdef0123456789abcdef01234501",footprint:[],history:[],precheck_pid:$pid,precheck_head:"abcdef0123456789abcdef0123456789abcdef01234501"}]}' > "$UNITS"
echo '{"workers":[]}' > "$WORKERS"
live_workers() { echo 0; }
live_by_type() { echo 0; }
tick_prs_prime() { :; }
git() {
  [[ "$*" != *'rev-parse'*'refs/remotes/origin/main'* ]] || { printf '%s\n' 0123456789abcdef0123456789abcdef01234567; return 0; }
  return 0
}
gh() { echo "refill precheck path made a gh call: $*" >&2; exit 97; }
acquire_scheduler_lock() { return 0; }
state_schema_ok() { return 0; }
phase() {
  case "$1" in
    harvest_workers|self_check_harvest|recover_orphans|mark_supervisor_owned_units|release_session_pr_units) return 0 ;;
    precheck_harvest) precheck_harvest ;;
    register_new_issues) return 0 ;;
    dispatch_pending) shift; dispatch_pending "$@" ;;
    refill_merge_pass) return 0 ;;
    *) return 1 ;;
  esac
}
coord_reap_expired() { return 0; }
coord_reconcile_systemd_workers() { return 0; }
coord_reconcile_scheduler_workers() { return 0; }
supervisor_marking_deferred() { return 1; }
tick_gh_calls_begin() { GH_TICK_CALLS_FILE="$TF/gh-calls"; : > "$GH_TICK_CALLS_FILE"; }
tick_gh_calls_count() { echo 0; }
PAUSE_FILE="$TF/pause"
refill_tick
command jq -e '([.units[] | select(.id=="pr-8831")][0] | .stage=="repair-pending" and .precheck_pid==null
  and (.repair_hint | contains("fixture detail")) and any(.history[]; .stage=="precheck-red"))
  and ([.units[] | select(.id=="pr-8832")][0] | .stage=="ready-to-merge" and .precheck_pid==null
  and .precheck_sha=="abcdef0123456789abcdef0123456789abcdef01234501")' "$UNITS" >/dev/null \
  || { echo "scheduler.test.sh: refill did not harvest finished prechecks ($(command jq -c '.units | map({id,stage,precheck_pid})' "$UNITS"))" >&2; cat "$LOG" >&2; exit 1; }
)
sched_run_case refill_precheck_harvest

sched_case_refill_harvest_coverage() (
slow_only_harvest=''
coverage_failures() { # scheduler-file → 未覆盖且无理由的 harvest phase 列表
  local f="$1" p entry
  local main_phases refill_phases
  main_phases="$(command sed -n '/^main() {/,/^}/p' "$f" | command grep -oE 'phase [a-z_0-9]+' | awk '{print $2}' | sort -u)"
  refill_phases="$(command sed -n '/^refill_tick() {/,/^}/p' "$f" | command grep -oE 'phase [a-z_0-9]+' | awk '{print $2}' | sort -u)"
  for p in $main_phases; do
    [[ "$p" == *harvest* ]] || continue
    command grep -Fxq "$p" <<<"$refill_phases" && continue
    entry="$(command grep -E "^$p\|" <<<"$slow_only_harvest" || true)"
    [[ -n "$entry" && -n "${entry#*|}" ]] || printf '%s\n' "$p"
  done
}
missing="$(coverage_failures "$scheduler")"
[[ -z "$missing" ]] \
  || { echo "scheduler.test.sh: slow-tick harvest phase(s) missing from refill_tick with no slow-only reason: $(echo $missing)" >&2; exit 1; }
# 守卫自身要有牙齿：往 main() 塞一个只在慢拍跑的假 harvest phase，必须被抓到（stuck_worker_disposition 只在 main 出现）。
guard_dir="$(mktemp -d)"
command sed 's/^    phase stuck_worker_disposition$/    phase example_harvest\n    phase stuck_worker_disposition/' "$scheduler" > "$guard_dir/scheduler.sh"
missing="$(coverage_failures "$guard_dir/scheduler.sh")"
command grep -Fxq example_harvest <<<"$missing" \
  || { echo 'scheduler.test.sh: refill harvest coverage guard cannot detect a slow-only harvest phase' >&2; exit 1; }
rm -rf "$guard_dir"
)
sched_run_case refill_harvest_coverage

sched_case_refill_yields_shared_lock() {
# A slow GitHub phase gives the independent refill entry a chance to acquire the existing ledger lock.
local old_lock="$SCHED_LOCK" lock_root probe
lock_root="$(mktemp -d)"; SCHED_LOCK="$lock_root/.scheduler.lock"; SCHED_LOCK_HELD=false
acquire_scheduler_lock || { echo 'scheduler.test.sh: could not acquire fixture scheduler lock' >&2; exit 1; }
probe() {
  [[ ! -e "$SCHED_LOCK" ]] || return 1
  mkdir "$SCHED_LOCK" || return 1
  printf '%s\n' "$BASHPID" > "$SCHED_LOCK/pid"
  rm -rf -- "$SCHED_LOCK"
}
phase_yield_lock probe || { echo 'scheduler.test.sh: slow phase did not yield the shared scheduler lock' >&2; exit 1; }
[[ "$SCHED_LOCK_HELD" == true && "$(cat "$SCHED_LOCK/pid")" == "$BASHPID" ]] \
  || { echo 'scheduler.test.sh: slow phase did not reacquire the shared scheduler lock' >&2; exit 1; }
release_scheduler_lock
SCHED_LOCK="$old_lock"; rm -rf -- "$lock_root"
}
sched_run_case refill_yields_shared_lock

sched_case_lock_wait_recorded() {
# A refill holds the ledger lock while the slow phase runs, so re-acquiring it waits; that wait must reach tick-phases lock_wait=.
local old_lock="$SCHED_LOCK" lock_root holder
lock_root="$(mktemp -d)"; SCHED_LOCK="$lock_root/.scheduler.lock"; SCHED_LOCK_HELD=false; TICK_LOCK_WAIT=0
acquire_scheduler_lock || { echo 'scheduler.test.sh: could not acquire fixture scheduler lock' >&2; exit 1; }
holder_probe() {
  sleep 2 >/dev/null 2>&1 & holder=$!
  mkdir "$SCHED_LOCK" || return 1
  printf '%s\n' "$holder" > "$SCHED_LOCK/pid"
}
phase_yield_lock holder_probe || { echo 'scheduler.test.sh: slow phase did not re-acquire the lock after the holder exited' >&2; exit 1; }
[[ "$TICK_LOCK_WAIT" -ge 1 ]] || { echo 'scheduler.test.sh: the wait to re-acquire the scheduler lock was not recorded in lock_wait' >&2; exit 1; }
release_scheduler_lock
SCHED_LOCK="$old_lock"; rm -rf -- "$lock_root"
}
sched_run_case lock_wait_recorded

sched_case_accounting() {
for missing in missing-baseline missing-end session-changed counter-reset; do
  new_tick_fixture "accounting-$missing"
  echo '{"units":[{"id":"pr-301","stage":"review","tokens":42,"history":[]}]}' > "$TF/supervisor/autopi/units.json"
  command jq -n --arg missing "$missing" '{workers:[{pid:999999999,unit:"pr-301",type:"review",mode:"resume",session_id:"11111111-2222-3333-4444-555555555555",started:"2026-10-17T00:00:00Z",log:"review.log",report:"review.md",token_usage_start:(if $missing=="missing-baseline" then null else {input_tokens:100,cached_input_tokens:30,output_tokens:20} end)}]}' > "$TF/supervisor/autopi/workers.json"
  actual_session=11111111-2222-3333-4444-555555555555
  [[ "$missing" != session-changed ]] || actual_session=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee
  echo "session id: $actual_session" > "$TF/supervisor/review.log"
  echo APPROVE > "$TF/supervisor/review.md"
  mkdir -p "$TF/sessions/$session_day"
  if [[ "$missing" != missing-end ]]; then
    input=150; [[ "$missing" != counter-reset ]] || input=90
    token_event "${TODAY}T00:01:00Z" "$input" 40 35 > "$TF/sessions/$session_day/rollout-$actual_session.jsonl"
  fi
  tick
  command jq -e --arg missing "$missing" '.workers[0].dispatch_tokens==null and .workers[0].token_accounting==$missing' "$TF/supervisor/autopi/workers.json" >/dev/null
  command jq -e '.units[0].tokens==42' "$TF/supervisor/autopi/units.json" >/dev/null
done
}
sched_run_case accounting

sched_case_pause_phases() {
# PAUSE keeps dispatch/merge phases stopped while the release train still runs.
# live_event_watch stays on under pause (#4501): closing an already-landed
# ticket on an observed production event is harvest/verification, not dispatch.
(
  pause_dir="$(mktemp -d)"
  ROOT="$pause_dir" A="$pause_dir" LOG="$pause_dir/log" STAMP=test SCHED_LOCK="$pause_dir/lock"
  UNITS="$pause_dir/units.json" WORKERS="$pause_dir/workers.json" PAUSE_FILE="$pause_dir/PAUSE"
  echo '{"units":[]}' > "$UNITS"; echo '{"workers":[]}' > "$WORKERS"; touch "$PAUSE_FILE"
  acquire_scheduler_lock() { return 0; }
  jqf() { command jq "$@"; }
  git() { return 1; }
  say() { :; }
  phase() { echo "$1" >> "$pause_dir/phases"; }
  for stub in rotate_logs update_budget budget_alert_if_needed cleanup_tick flush_focus_alert publish_pr_run_snapshot launch_views live_event_watch live_workers; do
    eval "$stub() { :; }"
  done
  eval "$(command sed -n '/^main() {/,/^}/p' "$scheduler")"
  main
  # #186 wraps the open-PR census prime in phase_yield_lock, so it records as a
  # phase before the pause branch; the census itself predates that wrapping.
  [[ "$(command cat "$pause_dir/phases")" == $'tick_prs_prime\nharvest_workers\nreconcile_size_recuts\nself_check_harvest\nprecheck_harvest\nrecover_orphans\nrecover_orphan_landing\nlive_event_watch\nrun_release_train' ]] \
    || { echo 'PAUSE must allow harvest and release train phases only' >&2; exit 1; }
)
}
sched_run_case pause_phases

sched_case_release_train_proxy() {
# 发布列车单元转发与 triage 批次相同的整套代理变量（含小写与 NODE_USE_ENV_PROXY）
train_dir="$(mktemp -d)"
(
  A="$train_dir" HERE="$train_dir/code" ROOT=/fixture/root HOME=/fixture/home CFG='{}' ZF_COORD=on
  mkdir -p "$HERE"
  unset http_proxy https_proxy no_proxy
  export HTTPS_PROXY=http://bridge:1 HTTP_PROXY=http://bridge:1 NO_PROXY=localhost
  touch "$HERE/release_train.sh"; ZF_RELEASE_TRAIN_SCRIPT="$HERE/release_train.sh"
  jqf() { command jq "$@"; }
  say() { :; }
  systemctl() { return 3; }
  systemd-run() { printf '%s\n' "$@" "lower=${https_proxy-unset}|${http_proxy-unset}|${no_proxy-unset}" > "$train_dir/args"; }
  eval "$(command sed -n '/^run_release_train() {/,/^}/p' "$scheduler")"
  CFG='{"release_train":{"enabled":false}}'
  run_release_train
  [[ ! -e "$train_dir/args" ]] || { echo 'release_train_proxy: explicit disabled config started the train' >&2; exit 1; }
  CFG='{}'
  run_release_train
)
for v in HTTPS_PROXY https_proxy HTTP_PROXY http_proxy NO_PROXY no_proxy ALL_PROXY NODE_USE_ENV_PROXY; do
  command grep -qxF "$v" "$train_dir/args"
done
command grep -qxF "ZF_ENGINE_DIR=$train_dir/code/.." "$train_dir/args"
command grep -qxF 'ZF_REPO_DIR=/fixture/root' "$train_dir/args"
command grep -qxF 'ZF_CONFIG_ROOT=/fixture/root/.zenoforge' "$train_dir/args"
command grep -qxF 'ZF_COORD=on' "$train_dir/args"
command grep -qxF "ZF_CDP_BROWSER_LEASE_SCRIPT=$train_dir/code/../cdp-browser-lease.sh" "$train_dir/args"
# 已启用但脚本缺失：不启动，并向 inbox 报警（静默 return 曾把丢失的列车藏了几天）
(
  A="$train_dir" HERE="$train_dir/code" ROOT=/fixture/root HOME=/fixture/home CFG='{}'
  ZF_RELEASE_TRAIN_SCRIPT="$train_dir/missing/release_train.sh"
  printf 'supervisor_inbox_append_once() { printf "%%s\\n" "$1" "$2" > "%s/inbox"; }\n' "$train_dir" > "$train_dir/lib.sh"
  SCHEDULER_AGENT_LIB="$train_dir/lib.sh"
  jqf() { command jq "$@"; }
  say() { :; }
  systemd-run() { touch "$train_dir/missing-started"; }
  eval "$(command sed -n '/^run_release_train() {/,/^}/p' "$scheduler")"
  run_release_train
)
[[ ! -e "$train_dir/missing-started" ]] || { echo 'release_train_proxy: missing script still started the train' >&2; exit 1; }
command grep -qxF "release-train-missing:$train_dir/missing/release_train.sh" "$train_dir/inbox" \
  || { echo 'release_train_proxy: missing script raised no inbox alert' >&2; exit 1; }
# 空的小写 https_proxy 让 git 直连被墙的 GitHub：只有大写时，列车拿到的小写必须是大写的值
command grep -qxF 'lower=http://bridge:1|http://bridge:1|localhost' "$train_dir/args" || { echo 'train gets empty lowercase proxy vars' >&2; exit 1; }
rm -rf "$train_dir"
}
sched_run_case release_train_proxy

sched_case_classify_lane() {
# 车道分类：gh 不接受 --slurp 与 --jq 同用（10-20 起每次都失败、没有单元拿到车道）；按页 --jq 后本地合并
lane_dir="$(mktemp -d)"
classify_case() ( # files... → classify_lane 的输出或 FAIL
  printf '%s\n' "$@" > "$lane_dir/files"
  ROOT="$script_dir/../.."; POLICY_SCRIPT="$POLICY_FIXTURE"
  GH_KEY_CACHE_DIR="$lane_dir/cache"
  rm -rf -- "$GH_KEY_CACHE_DIR"
  tick_pr_head() { printf '%s\n' aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; }
  gh() {
    [[ " $* " == *" --slurp "* && " $* " == *" --jq "* ]] && { echo 'the `--slurp` option is not supported with `--jq` or `--template`' >&2; return 1; }
    [[ "$1 $2" == "api --paginate" && "$3" == "repos/{owner}/{repo}/pulls/77/files?per_page=100" ]] || return 1
    command jq -Rn '[inputs | select(length > 0) | {filename:.}]' < "$lane_dir/files"
  }
  eval "$(command sed -n '/^classify_lane() {/,/^}/p' "$scheduler")"
  classify_lane 77 || echo FAIL
)
[[ "$(classify_case engine/lib.sh docs/agents/issue-pipeline.md)" == pr ]] || { echo 'non-product PR not classified for the PR lane' >&2; exit 1; }
[[ "$(classify_case engine/lib.sh packages/example-service/src/app.ts)" == pr ]] || { echo 'product PR not classified pr' >&2; exit 1; }
[[ "$(classify_case)" == pr ]] || { echo 'an empty file list did not stay on the PR lane' >&2; exit 1; }
rm -rf "$lane_dir"
}
sched_run_case classify_lane

sched_case_footprint_main_paths() (
# Dead predictions release waiters, while tracked paths keep their mutex.
  local repo candidate_unit
  TICK_FOOTPRINT_DEFER=true # the walk's first pass asks for a verdict; other callers always start
  repo="$(mktemp -d)"
  ROOT="$repo"
  command git -C "$repo" init -q -b main
  command git -C "$repo" config user.name test
  command git -C "$repo" config user.email t@example.invalid
  mkdir -p "$repo/packages/example"
  printf 'export const shared = true\n' > "$repo/packages/example/shared.ts"
  command git -C "$repo" add packages/example/shared.ts
  command git -C "$repo" commit -q -m 'main footprint fixture'
  command git -C "$repo" update-ref refs/remotes/origin/main HEAD

  UNITS="$fixture_supervisor/autopi/footprint-main-units.json"
  WORKERS="$fixture_supervisor/autopi/footprint-main-workers.json"
  echo '{"units":[
    {"id":"active","stage":"implement","footprint":["scripts/agent/night/prod-errors-assess.py"]},
    {"id":"dead-waiter","stage":"implement-pending","footprint":["scripts/agent/night/prod-errors-assess.py"],"footprint_wait_owner":"active"}]}' > "$UNITS"
  echo '{"workers":[{"pid":123,"unit":"active","type":"implement"}]}' > "$WORKERS"
  TICK_ACTIVE_FOOTPRINTS_VALID=false; TICK_FOOTPRINT_CONFLICT_VALID=false
  TICK_FOOTPRINT_CACHE=(); TICK_CHECK_SCOPE_SOURCE=(); TICK_CHECK_SCOPE=()
  HOTSPOT_LOG_LOADED=false
  candidate_unit="$(jqf -c '.units[] | select(.id=="dead-waiter")' "$UNITS")"
  footprint_room dead-waiter "$candidate_unit" true || {
    echo 'dead main path still blocked its waiter' >&2; exit 1;
  }
  jqf -e '.units[] | select(.id=="dead-waiter") | .footprint==[] and (has("footprint_wait_owner")|not)' "$UNITS" >/dev/null || {
    echo 'dead main path was not removed or its waiter was not released' >&2; exit 1;
  }

  echo '{"units":[
    {"id":"active","stage":"implement","footprint":["packages/example/shared.ts"]},
    {"id":"real-waiter","stage":"implement-pending","footprint":["packages/example/shared.ts"]}]}' > "$UNITS"
  TICK_ACTIVE_FOOTPRINTS_VALID=false; TICK_FOOTPRINT_CONFLICT_VALID=false
  TICK_FOOTPRINT_CACHE=(); TICK_CHECK_SCOPE_SOURCE=(); TICK_CHECK_SCOPE=()
  HOTSPOT_LOG_LOADED=false
  candidate_unit="$(jqf -c '.units[] | select(.id=="real-waiter")' "$UNITS")"
  if footprint_room real-waiter "$candidate_unit" true; then
    echo 'tracked shared path did not block its waiter' >&2; exit 1
  fi
  [[ "$(jqf -r '.units[] | select(.id=="real-waiter") | .footprint_wait_owner' "$UNITS")" == active ]] || {
    echo 'tracked shared path did not record its owner' >&2; exit 1;
  }
  [[ "$(scheduler_footprint '{"footprint":["packages/example/new.ts"],"history":[{"stage":"write-end","result":["packages/example/new.ts"]}]}')" == '["packages/example/new.ts"]' ]] || {
    echo 'a path created by the unit was removed from its actual footprint' >&2; exit 1;
  }
  rm -rf -- "$repo"
)
sched_run_case footprint_main_paths

sched_case_footprint_mutex() {
# #4190/#4192/#4193: same-file writers wait; sibling files still run.
(
  # #4488 二轮起派发检查会读 ROOT 的共同修改历史；空目录没有 git 历史，
  # 热点扩展退回原足迹，下面的用例只受声明的足迹影响。
  ROOT="$(mktemp -d)"
  # The active-footprint snapshot is cached for the length of a tick; this case rewrites the workers between checks, so each check
  # starts from a fresh snapshot.
  footprint_room_each_tick() {
    TICK_FOOTPRINT_DEFER=true # the walk's first pass asks for a verdict; other callers always start
    TICK_ACTIVE_FOOTPRINTS_VALID=false
    TICK_FOOTPRINT_CONFLICT_VALID=false
    footprint_room "$@"
  }
  UNITS="$fixture_supervisor/autopi/footprint-units.json"
  WORKERS="$fixture_supervisor/autopi/footprint-workers.json"
  cat > "$UNITS" <<'JSON'
{"units":[
 {"id":"a","stage":"implement","footprint":["packages/example/hooks/__init__.py"]},
 {"id":"b","stage":"implement-pending","footprint":["packages/example/hooks/__init__.py"]},
 {"id":"c","stage":"implement-pending","footprint":["packages/example/hooks/other.py"]},
 {"id":"d","stage":"implement-pending","footprint":["packages/example/hooks"]},
 {"id":"repair-active","stage":"repair","footprint":["packages/example/hooks/__init__.py"]},
 {"id":"repair-candidate","stage":"repair-pending","footprint":["packages/example/hooks/__init__.py"],"footprint_wait_owner":"repair-active"},
 {"id":"rereview-candidate","stage":"rereview-pending","footprint":["packages/example/hooks/__init__.py"],"footprint_wait_owner":"repair-active"},
 {"id":"implement-candidate","stage":"implement-pending","footprint":["packages/example/hooks/__init__.py"],"footprint_wait_owner":"repair-active"}]}
JSON
  echo '{"workers":[{"pid":123,"unit":"a","type":"implement"}]}' > "$WORKERS"
  if footprint_room_each_tick b; then echo 'same-file implement admitted' >&2; exit 1; fi
  footprint_room_each_tick c
  if footprint_room_each_tick d; then echo 'directory/file implement overlap admitted' >&2; exit 1; fi
  # 写候选（implement/repair）派发前一律对照活单元重查——释放过足迹又恢复的单元不能越界
  # 踩掉等待裁决期间启动的 worker；只读复审不写文件，仍放行。
  echo '{"workers":[{"pid":124,"unit":"repair-active","type":"repair"}]}' > "$WORKERS"
  footprint_failures=0
  candidate_unit="$(jqf -c --arg id "repair-candidate" '.units[] | select(.id==$id)' "$UNITS")"
  if footprint_room_each_tick repair-candidate "$candidate_unit" true; then
    echo 'repair candidate overran the active repair footprint' >&2
    footprint_failures=$((footprint_failures + 1))
  fi
  [[ "$(jqf -r '.units[] | select(.id=="repair-candidate") | .footprint_wait_owner' "$UNITS")" == repair-active ]] || {
    echo 'repair candidate did not record the active repair owner while waiting' >&2
    footprint_failures=$((footprint_failures + 1))
  }
  candidate_unit="$(jqf -c --arg id "rereview-candidate" '.units[] | select(.id==$id)' "$UNITS")"
  if ! footprint_room_each_tick rereview-candidate "$candidate_unit" true; then
    echo "rereview candidate should bypass the active repair footprint" >&2
    footprint_failures=$((footprint_failures + 1))
  fi
  if jqf -e --arg id "rereview-candidate" '.units[] | select(.id==$id) | has("footprint_wait_owner")' "$UNITS" >/dev/null; then
    echo "rereview candidate kept its footprint_wait_owner after admission" >&2
    footprint_failures=$((footprint_failures + 1))
  fi
  candidate_unit="$(jqf -c '.units[] | select(.id=="implement-candidate")' "$UNITS")"
  if footprint_room_each_tick implement-candidate "$candidate_unit" true; then
    echo 'overlapping implement-pending candidate admitted' >&2
    footprint_failures=$((footprint_failures + 1))
  fi
  [[ "$(jqf -r '.units[] | select(.id=="implement-candidate") | .footprint_wait_owner' "$UNITS")" == repair-active ]] || {
    echo 'overlapping implement-pending candidate did not retain the active repair owner' >&2
    footprint_failures=$((footprint_failures + 1))
  }
  (( footprint_failures == 0 )) || exit 1
  echo '{"workers":[{"pid":123,"unit":"a","type":"implement"}]}' > "$WORKERS"
  # Completed workers release ownership; a review never reserves write scope.
  echo '{"workers":[{"pid":123,"unit":"a","type":"implement","harvested":true},{"pid":124,"unit":"a","type":"review"}]}' > "$WORKERS"
  footprint_room_each_tick b
  # M2 故障注入接缝（#4498）：config footprint_mutex.enabled=false 跳过互斥——冲突单元放行，不再记 footprint wait
  echo '{"workers":[{"pid":123,"unit":"a","type":"implement"}]}' > "$WORKERS"
  : >> "$LOG"; before_lines="$(wc -l < "$LOG")"
  CFG='{"footprint_mutex":{"enabled":false}}'
  footprint_room_each_tick b
  [[ "$(wc -l < "$LOG")" == "$before_lines" ]] || { echo 'kill switch still logged a footprint wait' >&2; exit 1; }
  CFG='{}'
  if footprint_room_each_tick b; then echo 'same-file implement admitted without the kill switch' >&2; exit 1; fi
  # #4488: 在跑 unit 实际改过（预测之外）的文件挡住新派发；workdir 不可读时退回预测足迹。
  wdir="$(mktemp -d)"
  git -C "$wdir" init -q -b main
  git -C "$wdir" -c user.email=t@example.invalid -c user.name=test commit -q --allow-empty -m base
  git -C "$wdir" update-ref refs/remotes/origin/main HEAD
  mkdir -p "$wdir/tests/contract"
  printf 'x\n' > "$wdir/tests/contract/v4-mcp-tools.test.ts"
  git -C "$wdir" add -A
  git -C "$wdir" -c user.email=t@example.invalid -c user.name=test commit -q -m 'shared test edit'
  cat > "$UNITS" <<'JSON'
{"units":[
 {"id":"a","stage":"implement","footprint":["packages/example/hooks/__init__.py"]},
 {"id":"e","stage":"implement-pending","footprint":["tests/contract/v4-mcp-tools.test.ts"]}]}
JSON
  echo "{\"workers\":[{\"pid\":125,\"unit\":\"a\",\"type\":\"implement\",\"workdir\":\"$wdir\"}]}" > "$WORKERS"
  if footprint_room_each_tick e; then echo 'committed live write beyond prediction admitted' >&2; exit 1; fi
  printf 'y\n' > "$wdir/tests/contract/untracked-yet.test.ts"
  cat > "$UNITS" <<'JSON'
{"units":[
 {"id":"a","stage":"implement","footprint":["packages/example/hooks/__init__.py"]},
 {"id":"f","stage":"implement-pending","footprint":["tests/contract/untracked-yet.test.ts"]}]}
JSON
  if footprint_room_each_tick f; then echo 'untracked live write beyond prediction admitted' >&2; exit 1; fi
  cat > "$UNITS" <<'JSON'
{"units":[
 {"id":"a","stage":"implement","footprint":["packages/example/hooks/__init__.py"]},
 {"id":"g","stage":"implement-pending","footprint":["packages/example/hooks/other.py"]}]}
JSON
  echo '{"workers":[{"pid":125,"unit":"a","type":"implement","workdir":"/nonexistent/live-writes"}]}' > "$WORKERS"
  footprint_room_each_tick g
  rm -rf -- "$wdir"
  local ZF_FOOTPRINT_HOTSPOT_MIN=1
  # #4488 二轮：与预测文件在 git log 里反复共同修改的热点文件并入待派发 unit
  # 的检查范围，预测范围不相交但历史耦合的候选先排队；扩展不写回 .footprint。
  hdir="$(mktemp -d)"
  git -C "$hdir" init -q -b main
  hseq=0
  hcommit() { # file... -> 一次共同修改提交（序号保证内容各不相同）
    local f
    for f in "$@"; do mkdir -p "$hdir/$(dirname "$f")"; printf 'v%s\n' "$((++hseq))" > "$hdir/$f"; done
    git -C "$hdir" add -A
    git -C "$hdir" -c user.email=t@example.invalid -c user.name=test commit -q -m "co-mod $*"
  }
  qrt='packages/example-pack/src/v4/query-runtime.ts'
  hooks='packages/example-pack/runtime/agent/example-hooks/__init__.py'
  hcommit "$qrt" "$hooks"
  hcommit "$qrt" "$hooks"
  hcommit "$qrt" docs/only-once.md
  ROOT="$hdir"
  # hotspot_log is cached per scheduler process; this fixture changed ROOT above.
  HOTSPOT_LOG_LOADED=false
  [[ "$(hotspot_expand "[\"$qrt\"]")" == "[\"$hooks\",\"$qrt\"]" ]]
  [[ "$(hotspot_expand '["packages/example-pack/src/v4"]')" == "[\"$hooks\",\"packages/example-pack/src/v4\"]" ]]
  cat > "$UNITS" <<'JSON'
{"units":[
 {"id":"a","stage":"implement","footprint":["packages/example-pack/runtime/agent/example-hooks/__init__.py"]},
 {"id":"h","stage":"implement-pending","footprint":["packages/example-pack/src/v4/query-runtime.ts"]},
 {"id":"i","stage":"implement-pending","footprint":["packages/nobody/touched-this.ts"]}]}
JSON
  echo '{"workers":[{"pid":126,"unit":"a","type":"implement"}]}' > "$WORKERS"
  if footprint_room_each_tick h; then echo 'co-modification hotspot beyond prediction admitted' >&2; exit 1; fi
  [[ "$(jqf -r '.units[] | select(.id=="h") | (.footprint // []) | join(",")' "$UNITS")" == "$qrt" ]]
  footprint_room_each_tick i
  echo '{"workers":[{"pid":126,"unit":"a","type":"implement","harvested":true}]}' > "$WORKERS"
  footprint_room_each_tick h
  rm -rf -- "$hdir"
  selection_root="$(mktemp -d)"
  git -C "$selection_root" init -q -b main
  git -C "$selection_root" config user.name test
  git -C "$selection_root" config user.email t@example.invalid
  mkdir -p "$selection_root/packages/example/hooks"
  printf 'export const hooks = true\n' > "$selection_root/packages/example/hooks/__init__.py"
  git -C "$selection_root" add packages/example/hooks/__init__.py
  git -C "$selection_root" commit -q -m 'footprint selection fixture'
  git -C "$selection_root" update-ref refs/remotes/origin/main HEAD
  ROOT="$selection_root"
  mkdir -p "$AGENT_HOME/state"
  echo '{"expected_paths":["packages/example/hooks/__init__.py"],"expected_packages":["packages/example"]}' > "$AGENT_HOME/state/4190.json"
  [[ "$(scheduler_footprint '{"issue":4190}')" == '["packages/example/hooks/__init__.py"]' ]]
  echo '{"expected_packages":["packages/example/hooks/__init__.py"]}' > "$AGENT_HOME/state/4190.json"
  [[ "$(scheduler_footprint '{"issue":4190}')" == '["packages/example"]' ]]
  rm -rf -- "$selection_root"
)
}
sched_run_case footprint_mutex

sched_case_live_writes_union() {
# A clean worktree keeps existing behavior; a stopped merge excludes incoming main files.
(
  local merge_dir expected actual file merge_output
  merge_dir="$test_env_root/live-writes-merge"
  mkdir -p "$merge_dir"
  git -C "$merge_dir" init -q -b main
  git -C "$merge_dir" config user.name test
  git -C "$merge_dir" config user.email t@example.invalid
  printf 'base\n' > "$merge_dir/conflict.txt"
  git -C "$merge_dir" add conflict.txt
  git -C "$merge_dir" -c user.email=t@example.invalid -c user.name=test commit -q -m base
  git -C "$merge_dir" update-ref refs/remotes/origin/main HEAD
  git -C "$merge_dir" checkout -q -b worker
  printf 'branch\n' > "$merge_dir/branch.txt"
  git -C "$merge_dir" add branch.txt
  git -C "$merge_dir" -c user.email=t@example.invalid -c user.name=test commit -q -m 'branch file'
  expected='["branch.txt"]'
  actual="$(live_writes_union "$merge_dir" '[]')"
  [[ "$actual" == "$expected" ]] || { echo "live-writes clean worktree: expected $expected, got $actual" >&2; exit 1; }

  git -C "$merge_dir" checkout -q main
  for file in main-1.txt main-2.txt main-3.txt main-4.txt main-5.txt; do
    printf 'incoming\n' > "$merge_dir/$file"
  done
  printf 'main\n' > "$merge_dir/conflict.txt"
  git -C "$merge_dir" add -A
  git -C "$merge_dir" -c user.email=t@example.invalid -c user.name=test commit -q -m 'main files'
  git -C "$merge_dir" update-ref refs/remotes/origin/main HEAD
  git -C "$merge_dir" checkout -q worker
  printf 'branch conflict\n' > "$merge_dir/conflict.txt"
  git -C "$merge_dir" add conflict.txt
  git -C "$merge_dir" -c user.email=t@example.invalid -c user.name=test commit -q -m 'branch conflict'
  merge_output="$(git -C "$merge_dir" merge --no-ff -q main 2>&1)" || :
  if ! git -C "$merge_dir" rev-parse -q --verify MERGE_HEAD >/dev/null; then
    printf '%s\n' "$merge_output" >&2
    echo 'live-writes merge fixture did not stop on a conflict' >&2; exit 1
  fi
  expected='["branch.txt","conflict.txt"]'
  actual="$(live_writes_union "$merge_dir" '[]')"
  [[ "$actual" == "$expected" ]] || { echo "live-writes merge conflict: expected $expected, got $actual" >&2; exit 1; }

  # A merge of the branch's own old tip is not main coming in: main's files must not read as this worker's writes.
  git -C "$merge_dir" merge --abort
  git -C "$merge_dir" checkout -q -b old-tip worker~2
  printf 'old\n' > "$merge_dir/conflict.txt"
  git -C "$merge_dir" add conflict.txt
  git -C "$merge_dir" -c user.email=t@example.invalid -c user.name=test commit -q -m 'old tip'
  git -C "$merge_dir" checkout -q -B fresh origin/main
  printf 'fresh\n' > "$merge_dir/conflict.txt"
  git -C "$merge_dir" add conflict.txt
  git -C "$merge_dir" -c user.email=t@example.invalid -c user.name=test commit -q -m 'fresh'
  git -C "$merge_dir" merge --no-ff -q old-tip >/dev/null 2>&1 || :
  git -C "$merge_dir" rev-parse -q --verify MERGE_HEAD >/dev/null || { echo 'live-writes old-tip fixture did not stop on a conflict' >&2; exit 1; }
  expected='["conflict.txt"]'
  actual="$(live_writes_union "$merge_dir" '[]')"
  [[ "$actual" == "$expected" ]] || { echo "live-writes old tip merge: expected $expected, got $actual" >&2; exit 1; }
)
}
sched_run_case live_writes_union

sched_case_live_writes_rebase() {
# A stopped rebase diffs from its recorded onto commit, even with a stale origin/main ref.
(
  local rebase_dir expected actual file
  rebase_dir="$test_env_root/live-writes-rebase"
  mkdir -p "$rebase_dir"
  git -C "$rebase_dir" init -q -b main
  git -C "$rebase_dir" config user.name test
  git -C "$rebase_dir" config user.email t@example.invalid
  printf 'base\n' > "$rebase_dir/conflict.txt"
  git -C "$rebase_dir" add conflict.txt
  git -C "$rebase_dir" -c user.email=t@example.invalid -c user.name=test commit -q -m base
  git -C "$rebase_dir" update-ref refs/remotes/origin/main HEAD
  git -C "$rebase_dir" checkout -q -b worker
  printf 'branch\n' > "$rebase_dir/branch.txt"
  git -C "$rebase_dir" add branch.txt
  git -C "$rebase_dir" -c user.email=t@example.invalid -c user.name=test commit -q -m 'branch file'
  printf 'branch conflict\n' > "$rebase_dir/conflict.txt"
  git -C "$rebase_dir" add conflict.txt
  git -C "$rebase_dir" -c user.email=t@example.invalid -c user.name=test commit -q -m 'branch conflict'
  git -C "$rebase_dir" checkout -q main
  for file in main-1.txt main-2.txt main-3.txt main-4.txt main-5.txt; do
    printf 'incoming\n' > "$rebase_dir/$file"
  done
  printf 'main\n' > "$rebase_dir/conflict.txt"
  git -C "$rebase_dir" add -A
  git -C "$rebase_dir" -c user.email=t@example.invalid -c user.name=test commit -q -m 'main files'
  git -C "$rebase_dir" checkout -q worker
  if git -C "$rebase_dir" rebase -q main >/dev/null 2>&1; then
    echo 'live-writes rebase fixture did not stop on a conflict' >&2; exit 1
  fi
  git -C "$rebase_dir" rev-parse -q --verify REBASE_HEAD >/dev/null \
    || { echo 'live-writes rebase fixture has no stopped rebase' >&2; exit 1; }
  expected='["branch.txt","conflict.txt"]'
  actual="$(live_writes_union "$rebase_dir" '[]')"
  [[ "$actual" == "$expected" ]] || { echo "live-writes rebase conflict: expected $expected, got $actual" >&2; exit 1; }
)
}
sched_run_case live_writes_rebase

sched_case_footprint_hog_alert() {
# A worker past footprint_mutex.hog_alert_minutes that blocks >hog_alert_blocked pending units gets one inbox line, however many ticks run; a 1h-old worker with the same blockers stays silent.
(
  hog_dir="$(mktemp -d)"
  export AGENT_HOME="$hog_dir/agent-home" DRY_RUN=0
  mkdir -p "$AGENT_HOME"
  LOG="$hog_dir/log"; : > "$LOG"
  alive() { return 0; }
  CFG='{}'
  NOW_EPOCH="$(date +%s)"
  UNITS="$hog_dir/units.json"; WORKERS="$hog_dir/workers.json"
  cat > "$UNITS" <<JSON
{"units":[
 {"id":"issue-3015","stage":"implement"},
 {"id":"w1","stage":"implement-pending","footprint_wait_owner":"issue-3015"},
 {"id":"w2","stage":"implement-pending","footprint_wait_owner":"issue-3015"},
 {"id":"w3","stage":"repair-pending","footprint_wait_owner":"issue-3015"},
 {"id":"w4","stage":"review-pending","footprint_wait_owner":"issue-3015"},
 {"id":"issue-4280","stage":"implement"},
 {"id":"x1","stage":"implement-pending","footprint_wait_owner":"issue-4280"},
 {"id":"x2","stage":"implement-pending","footprint_wait_owner":"issue-4280"},
 {"id":"x3","stage":"implement-pending","footprint_wait_owner":"issue-4280"},
 {"id":"x4","stage":"implement-pending","footprint_wait_owner":"issue-4280"},
 {"id":"free","stage":"implement-pending"}]}
JSON
  cat > "$WORKERS" <<JSON
{"workers":[
 {"pid":4242,"unit":"issue-3015","type":"implement","started":"$(date -u -d "@$((NOW_EPOCH - 10800))" +%Y-%m-%dT%H:%M:%SZ)"},
 {"pid":4343,"unit":"issue-4280","type":"implement","started":"$(date -u -d "@$((NOW_EPOCH - 3600))" +%Y-%m-%dT%H:%M:%SZ)"}]}
JSON
  footprint_hog_alert
  [[ "$(grep -c 'footprint-hog unit=issue-3015 type=implement age_min=180 blocks=4 units=w1,w2,w3,w4$' "$AGENT_HOME/supervisor-inbox")" == 1 ]] \
    || { echo 'footprint-hog: 3h worker with 4 blocked units did not raise exactly one inbox line' >&2; exit 1; }
  footprint_hog_alert
  [[ "$(grep -c 'footprint-hog' "$AGENT_HOME/supervisor-inbox")" == 1 ]] \
    || { echo 'footprint-hog: second tick duplicated the inbox line' >&2; exit 1; }
  grep -Fq 'footprint-hog unit=issue-3015' "$LOG" || { echo 'footprint-hog: alert missing from scheduler.log' >&2; exit 1; }
  grep -Fq 'issue-4280' "$AGENT_HOME/supervisor-inbox" && { echo 'footprint-hog: 1h worker alerted' >&2; exit 1; }
  grep -Fq 'footprint-hog unit=issue-4280' "$LOG" && { echo 'footprint-hog: 1h worker logged' >&2; exit 1; }
  rm -rf -- "$hog_dir"
)
}
sched_run_case footprint_hog_alert

sched_case_intake_owned_pending() {
  new_tick_fixture intake-owned-pending
  mkdir -p "$TF/agent-home/state"
  command jq '.max_workers=1 | .implement_cap=0 | .supervisor_arbiter.enabled=false | .issue_intake={enabled:true,max_upstream:2,max_ready:30,labels:["pipeline-system"],product_labels:["ready-for-agent"]}' \
    "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
  mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  command jq -n '{number:779,title:"resume ordinary work",body:"finish the work",state:"OPEN",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
  printf '%s\n' '[]' > "$TF/sub-issues-779.json"
  command jq -n '{units:[{id:"owned-pending",stage:"repair-pending",supervisor_owned:true,history:[]}]}' > "$TF/supervisor/autopi/units.json"
  tick
  command jq -e 'any(.units[]; .issue==779 and .stage=="implement-pending")' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: supervisor-owned pending work blocked intake' >&2; exit 1; }
}
sched_run_case intake_owned_pending

sched_case_intake_size_refused_pending() {
  new_tick_fixture intake-size-refused-pending
  mkdir -p "$TF/agent-home/state"
  command jq '.max_workers=1 | .implement_cap=0 | .supervisor_arbiter.enabled=false | .issue_intake={enabled:true,max_upstream:2,max_ready:30,labels:["pipeline-system"],product_labels:["ready-for-agent"]}' \
    "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
  mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  command jq -n '{number:779,title:"resume ordinary work",body:"finish the work",state:"OPEN",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
  printf '%s\n' '[]' > "$TF/sub-issues-779.json"
  command jq -n '{units:[{id:"size-refused-pending",stage:"repair-pending",history:[{stage:"supervisor-escalated",result:"size admission: 2032 changed lines before dispatch exceed the 800-line limit"}]}]}' \
    > "$TF/supervisor/autopi/units.json"
  tick
  command jq -e 'any(.units[]; .issue==779 and .stage=="implement-pending")' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: size-refused pending work blocked intake' >&2; exit 1; }
}
sched_run_case intake_size_refused_pending

sched_case_intake_ready_buffer() {
# A full worker pool still keeps one MAX-sized ready buffer. Without ready_buffer,
# the old MAX-live-pending calculation holds intake at zero here.
  new_tick_fixture intake-ready-buffer
  mkdir -p "$TF/agent-home/state"
  command jq '.max_workers=2 | .implement_cap=0 | .hotfix_lane.supervisor_owned=false
    | .supervisor_arbiter.enabled=false
    | .issue_intake={enabled:true,max_upstream:8,max_ready:30,labels:[],product_labels:["ready-for-agent"]}' \
    "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
  mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  command jq -n '{units:[
    {id:"review-live-1",stage:"review",history:[]},
    {id:"review-live-2",stage:"review",history:[]}]}' > "$TF/supervisor/autopi/units.json"
  command jq -n '{workers:[
    {pid:123,unit:"review-live-1",type:"review",log:"review-live-1.log",report:"review-live-1.md",started:"2026-11-02T00:00:00Z",harvested:false},
    {pid:124,unit:"review-live-2",type:"review",log:"review-live-2.log",report:"review-live-2.md",started:"2026-11-02T00:00:00Z",harvested:false}]}' \
    > "$TF/supervisor/autopi/workers.json"
  command jq -n '[
    {number:9101,title:"buffer candidate one",body:"Implement fixture one.",state:"OPEN",labels:[{name:"ready-for-agent"}]},
    {number:9102,title:"buffer candidate two",body:"Implement fixture two.",state:"OPEN",labels:[{name:"ready-for-agent"}]},
    {number:9103,title:"buffer candidate three",body:"Implement fixture three.",state:"OPEN",labels:[{name:"ready-for-agent"}]}
  ]' > "$TF/intake-issues.json"
  printf '%s\n' '[]' > "$TF/sub-issues-9101.json"
  printf '%s\n' '[]' > "$TF/sub-issues-9102.json"
  printf '%s\n' '[]' > "$TF/sub-issues-9103.json"
  seed_roadmap_tree 9101 9102 9103
  touch "$TF/worker-alive"
  tick
  command jq -e '([.units[] | select(.issue == 9102 or .issue == 9103)] | length) == 2
    and all(.units[]; .issue != 9101)' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { cat "$TF/tick.out" >&2; echo 'scheduler.test.sh: full slots did not retain exactly MAX startable units in the intake buffer' >&2; exit 1; }
}
sched_run_case intake_ready_buffer

sched_case_refill_intake_cap() {
# A refill fills free slots from intake, but admits at most issue_intake.refill_max.
  new_tick_fixture refill-intake-cap
  mkdir -p "$TF/agent-home/state"
  command jq '.max_workers=3 | .implement_cap=0 | .hotfix_lane.supervisor_owned=false
    | .issue_intake={enabled:true,max_upstream:8,max_ready:30,labels:[],product_labels:["ready-for-agent"],refill_max:1}' \
    "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
  mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  command jq -n '[
    {number:9201,title:"refill candidate one",body:"Implement fixture one.",state:"OPEN",labels:[{name:"ready-for-agent"}]},
    {number:9202,title:"refill candidate two",body:"Implement fixture two.",state:"OPEN",labels:[{name:"ready-for-agent"}]},
    {number:9203,title:"refill candidate three",body:"Implement fixture three.",state:"OPEN",labels:[{name:"ready-for-agent"}]}
  ]' > "$TF/intake-issues.json"
  printf '%s\n' '[]' > "$TF/sub-issues-9201.json"
  printf '%s\n' '[]' > "$TF/sub-issues-9202.json"
  printf '%s\n' '[]' > "$TF/sub-issues-9203.json"
  seed_roadmap_tree 9201 9202 9203
  tick --refill
  command jq -e '([.units[] | select(.issue == 9201 or .issue == 9202 or .issue == 9203)] | length) == 1' \
    "$TF/supervisor/autopi/units.json" >/dev/null \
    || { cat "$TF/tick.out" >&2; echo 'scheduler.test.sh: refill ignored issue_intake.refill_max=1' >&2; exit 1; }
  [[ "$(grep -c '^gh api repos/example-maintainer/example-repo/issues?' "$TF/calls" || true)" == 1 ]] \
    || { cat "$TF/calls" >&2; echo 'scheduler.test.sh: refill made more than one fresh issue-list call' >&2; exit 1; }
}
sched_run_case refill_intake_cap

sched_case_refill_handoff_lookup_dispatch() {
# A refill intake handoff lookup may fail independently of dispatch. The candidate
# has a recorded PR outside any refill census; dispatch must still start existing work.
  new_tick_fixture refill-handoff-lookup-dispatch
  mkdir -p "$TF/agent-home/state"
  command jq '.max_workers=2 | .implement_cap=2 | .hotfix_lane.supervisor_owned=false
    | .issue_intake={enabled:true,max_upstream:8,max_ready:30,labels:[],product_labels:["ready-for-agent"],refill_max:1}' \
    "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
  mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  command jq -n '{units:[{id:"existing-startable",issue:9300,lane:"direct-main",branch:"agent/auto-issue-9300",
    task:"existing refill task",footprint:[],stage:"implement-pending",history:[]}]}' > "$TF/supervisor/autopi/units.json"
  command jq -n '{number:9301,title:"refill handoff candidate",body:"Resume held work.",state:"OPEN",labels:[{name:"ready-for-agent"}]}' \
    > "$TF/intake-issue.json"
  command jq -n '{state:"ready-for-agent",scheduler_handoff:{episode:"hold-9301",open_pr:9302,open_branch:"agent/issue-9301"}}' \
    > "$TF/agent-home/state/9301.json"
  command jq -n '[{number:9302,headRefName:"agent/issue-9301",title:"recovered candidate",body:"Refs #9301",state:"OPEN",labels:[]}]' \
    > "$TF/handoff-pr-view.json"
  cat > "$TF/bin/codex" <<'SH'
#!/usr/bin/env bash
[[ -f "$TF/allow-dispatch" ]] || { echo 'unexpected worker dispatch' >&2; exit 97; }
echo 'session id: 11111111-2222-3333-4444-555555555555'
sleep 3
SH
  chmod +x "$TF/bin/codex"
  touch "$TF/allow-dispatch"
  TF_REAL_PS=1 tick --refill
  if grep -Fq 'HANDOFF_PR_CENSUS: unbound variable' "$TF/tick.out"; then
    cat "$TF/tick.out" >&2
    echo 'scheduler.test.sh: refill handoff lookup read an uninitialized PR census' >&2
    exit 1
  fi
  grep -Eq 'repos/\{owner\}/\{repo\}/pulls/9302( |$)' "$TF/calls" \
    || { cat "$TF/calls" >&2; echo 'scheduler.test.sh: refill candidate did not reach handoff_include_pr' >&2; exit 1; }
  grep -Fq 'refill done' "$TF/supervisor/autopi/scheduler.log" \
    || { cat "$TF/tick.out" >&2; echo 'scheduler.test.sh: refill intake failure omitted its completion log line' >&2; exit 1; }
  command jq -e 'any(.units[]; .id=="existing-startable" and .stage=="implement")' \
    "$TF/supervisor/autopi/units.json" >/dev/null \
    || { cat "$TF/tick.out" >&2; echo 'scheduler.test.sh: refill intake failure prevented dispatch of existing startable work' >&2; exit 1; }
  command jq -e 'any(.workers[]; .unit=="existing-startable" and .harvested!=true)' \
    "$TF/supervisor/autopi/workers.json" >/dev/null \
    || { cat "$TF/tick.out" >&2; echo 'scheduler.test.sh: refill did not record the existing unit dispatch' >&2; exit 1; }
  [[ "$(grep -c '^gh api repos/example-maintainer/example-repo/issues?' "$TF/calls" || true)" == 1 ]] \
    || { cat "$TF/calls" >&2; echo 'scheduler.test.sh: refill made more than one fresh issue-list call' >&2; exit 1; }
  worker_pid="$(command jq -r '.workers[] | select(.unit=="existing-startable" and .harvested!=true) | .pid' "$TF/supervisor/autopi/workers.json")"
  [[ "$worker_pid" =~ ^[1-9][0-9]*$ ]] && kill -- "-$worker_pid" 2>/dev/null || :
}
sched_run_case refill_handoff_lookup_dispatch

sched_case_intake_cache_large_rows() {
# A cache write must stream large candidate rows through stdin, not jq argv.
  new_tick_fixture intake-cache-large-rows
  command jq '.issue_intake={enabled:true,max_upstream:8,max_ready:30,labels:[],product_labels:["ready-for-agent"],refill_max:2}' \
    "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
  mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  command jq -cn '[range(1;301) as $i | {number:(10000+$i),title:("large candidate "+($i|tostring)),body:("x"*16384),state:"OPEN",labels:[{name:"ready-for-agent"}]}]' \
    > "$TF/intake-issues.json"
  A="$TF/supervisor/autopi"; CFG="$(cat "$A/config.json")"; LOG="$A/scheduler.log"; STAMP=intake-cache-test; GH_PARALLEL=1; REPO=example-maintainer/example-repo
  : > "$LOG"
  gh() {
    if [[ "$1 $2" == 'api repos/example-maintainer/example-repo/issues?'* ]]; then
      local page=1 endpoint="$2"
      [[ "$endpoint" =~ (^|\&)page=([0-9]+) ]] && page="${BASH_REMATCH[2]}"
      command jq -c --argjson page "$page" '
        .[((($page - 1) * 100)):($page * 100)]
        | map({number,title,body,state:(.state | ascii_downcase),created_at:"2026-01-01T00:00:00Z",
            updated_at:"2026-01-01T00:00:00Z",labels,user:{login:"fixture"}})
      ' "$TF/intake-issues.json"
    elif [[ "$1 $2" == 'api graphql' ]]; then
      local context='{}' issue_number
      while IFS= read -r issue_number; do
        [[ "$issue_number" =~ ^[1-9][0-9]*$ ]] || continue
        context="$(command jq -cn --argjson context "$context" --argjson number "$issue_number" \
          '$context + {("i" + ($number | tostring)):{number:$number,blockedBy:{nodes:[]},subIssues:{totalCount:0,nodes:[]},subIssuesSummary:{total:0,completed:0}}}')"
      done < <(grep -oE 'issue\(number: [0-9]+\)' <<<"$*" | grep -oE '[0-9]+')
      command jq -cn --argjson context "$context" '{data:{repository:$context}}'
    else
      return 97
    fi
  }
  intake_candidates true > "$TF/printed-rows"
  [[ -f "$A/intake-candidates.json" ]] \
    || { echo 'not ok - scheduler.test.sh: large intake candidates were not cached' >&2; exit 1; }
  command jq -r '.rows' "$A/intake-candidates.json" > "$TF/cached-rows"
  cmp -s "$TF/printed-rows" "$TF/cached-rows" \
    || { echo 'not ok - scheduler.test.sh: cached rows differ from printed intake rows' >&2; exit 1; }
  [[ "$(wc -c < "$TF/printed-rows")" -gt 2097152 ]] \
    || { echo 'not ok - scheduler.test.sh: intake fixture rows did not exceed 2 MiB' >&2; exit 1; }
  if grep -Fq 'jqf error' "$LOG"; then
    cat "$LOG" >&2
    echo 'not ok - scheduler.test.sh: large intake cache write logged a jqf error' >&2
    exit 1
  fi
}
sched_run_case intake_cache_large_rows

sched_case_refill_intake_footprint_wait() {
# A waiter on a live footprint owner is not startable pending work, so it cannot suppress refill intake.
  new_tick_fixture refill-intake-footprint-wait
  mkdir -p "$TF/agent-home/state"
  command jq '.max_workers=1 | .implement_cap=0 | .hotfix_lane.supervisor_owned=false
    | .issue_intake={enabled:true,max_upstream:8,max_ready:30,labels:[],product_labels:["ready-for-agent"],ready_buffer:0,refill_max:2}' \
    "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
  mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  command jq -n '{units:[
    {id:"issue-9299",stage:"implement",footprint:[],history:[]},
    {id:"footprint-waiter",stage:"implement-pending",task:"waiting fixture",
      footprint:[],footprint_wait_owner:"issue-9299",history:[]}]}' > "$TF/supervisor/autopi/units.json"
  printf '%s\n' '{"workers":[{"pid":999999,"unit":"issue-9299","type":"implement"}]}' \
    > "$TF/supervisor/autopi/workers.json"
  command jq -n '{number:9301,title:"independent refill candidate",body:"Implement an independent fixture.",state:"OPEN",labels:[{name:"ready-for-agent"}]}' \
    > "$TF/intake-issue.json"
  command jq -n '{expected_paths:[]}' > "$TF/agent-home/state/9301.json"
  printf '%s\n' '[]' > "$TF/sub-issues-9301.json"
  seed_roadmap_tree 9301
  tick --refill
  command jq -e 'any(.units[]; .id=="footprint-waiter" and .footprint_wait_owner=="issue-9299")
    and any(.units[]; .issue==9301 and .stage=="implement-pending")' \
    "$TF/supervisor/autopi/units.json" >/dev/null \
    || { cat "$TF/tick.out" >&2; echo 'scheduler.test.sh: footprint-waiting work was counted as startable and blocked refill intake' >&2; exit 1; }
}
sched_run_case refill_intake_footprint_wait

sched_case_intake_footprint_selection() {
  new_tick_fixture intake-footprint-selection
  mkdir -p "$TF/agent-home/state" "$TF/repo/packages/fixture"
  command jq '.max_workers=5 | .implement_cap=0 | .supervisor_arbiter.enabled=false
    | .issue_intake={enabled:true,max_upstream:10,max_ready:30,labels:[],product_labels:["ready-for-agent"]}' \
    "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
  mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  printf 'export const shared = true\n' > "$TF/repo/packages/fixture/shared.ts"
  printf 'export const pending = true\n' > "$TF/repo/packages/fixture/pending.ts"
  printf 'export const free = true\n' > "$TF/repo/packages/fixture/free.ts"
  command git -C "$TF/repo" init -q -b main
  command git -C "$TF/repo" config user.name test
  command git -C "$TF/repo" config user.email t@example.invalid
  command git -C "$TF/repo" add packages/fixture/shared.ts packages/fixture/pending.ts packages/fixture/free.ts
  command git -C "$TF/repo" commit -q -m 'intake footprint fixture'
  command git -C "$TF/repo" update-ref refs/remotes/origin/main HEAD
  touch "$TF/real-rule-git"
  command jq -n '{units:[
    {id:"issue-700",issue:700,stage:"implement",task:"live fixture",footprint:["packages/fixture/shared.ts"],history:[]},
    {id:"issue-701",issue:701,stage:"implement-pending",task:"pending fixture",footprint:["packages/fixture/pending.ts"],history:[]}
  ]}' \
    > "$TF/supervisor/autopi/units.json"
  command jq -n '[{
    "number":779,"title":"colliding candidate","body":"fix shared surface","state":"OPEN","labels":[{"name":"ready-for-agent"}]
  },{
    "number":778,"title":"pending collision candidate","body":"fix pending surface","state":"OPEN","labels":[{"name":"ready-for-agent"}]
  },{
    "number":777,"title":"independent candidate","body":"fix free surface","state":"OPEN","labels":[{"name":"ready-for-agent"}]
  }]' > "$TF/intake-issues.json"
  command jq -n '{expected_paths:["packages/fixture/shared.ts"]}' > "$TF/agent-home/state/779.json"
  command jq -n '{expected_paths:["packages/fixture/pending.ts"]}' > "$TF/agent-home/state/778.json"
  command jq -n '{expected_paths:["packages/fixture/free.ts"]}' > "$TF/agent-home/state/777.json"
  printf '[]\n' > "$TF/sub-issues-779.json"
  printf '[]\n' > "$TF/sub-issues-778.json"
  printf '[]\n' > "$TF/sub-issues-777.json"
  command jq -n '{workers:[{pid:123,unit:"issue-700",type:"implement",started:"2026-11-02T00:00:00Z"}]}' \
    > "$TF/supervisor/autopi/workers.json"
  touch "$TF/worker-alive"
  tick
  command jq -e '[777, 778, 779] | all(. as $n | any($units[0].units[]; .issue == $n and .stage == "implement-pending"))' \
    --slurpfile units "$TF/supervisor/autopi/units.json" <<<null >/dev/null \
    || { cat "$TF/tick.out" >&2; echo 'not ok - scheduler.test.sh: intake refused a footprint collision (footprint only orders)' >&2; exit 1; }
  grep -Fq 'intake order issue #779: footprint overlaps unit=issue-700' "$TF/supervisor/autopi/scheduler.log" \
    || { cat "$TF/supervisor/autopi/scheduler.log" >&2; echo 'not ok - scheduler.test.sh: intake did not record the overlap it admitted' >&2; exit 1; }
  grep -Fq 'intake order issue #778: footprint overlaps unit=issue-701' "$TF/supervisor/autopi/scheduler.log" \
    || { cat "$TF/supervisor/autopi/scheduler.log" >&2; echo 'not ok - scheduler.test.sh: intake did not record the overlap with pending work' >&2; exit 1; }
  ! grep -Fq 'intake skip issue' "$TF/supervisor/autopi/scheduler.log" \
    || { cat "$TF/supervisor/autopi/scheduler.log" >&2; echo 'not ok - scheduler.test.sh: intake still skipped an issue on footprint' >&2; exit 1; }
}
sched_run_case intake_footprint_selection

sched_case_footprint_holder_stages() (
  local -A expected_decision=(
    [implement]=live [repair]=live
    [implement-pending]=queued [repair-pending]=queued [landing]=queued
    [supervisor-review]=released [parked]=released [waiting-candidate]=released [needs-human]=released [blocked-external]=released
    [review]=released [rereview]=released [review-pending]=released [rereview-pending]=released [ready-to-merge]=released
    [merged]=released [landed]=released [closed]=released [awaiting-live-event]=released
    [done]=released [wontfix]=released [duplicate]=released
  )
  all_stages="$(jqf -cn --argjson live "$FOOTPRINT_LIVE_WRITER_STAGES" --argjson queued "$FOOTPRINT_QUEUED_WRITER_STAGES" \
    --argjson released "$FOOTPRINT_RELEASED_STAGES" '$live + $queued + $released')"
  holds() { jqf -e --arg s "$1" 'index($s) != null' <<<"$all_stages" >/dev/null; }
  guard_failures=0
  for stage in $(jqf -r '.[]' <<<"$all_stages"); do
    [[ -n "${expected_decision[$stage]+decided}" ]] || {
      echo "stage $stage is classified in footprint.sh but absent from the test's decision table" >&2
      guard_failures=$((guard_failures + 1)); continue; }
    case "${expected_decision[$stage]}" in
      live) set_name=FOOTPRINT_LIVE_WRITER_STAGES ;;
      queued) set_name=FOOTPRINT_QUEUED_WRITER_STAGES ;;
      released) set_name=FOOTPRINT_RELEASED_STAGES ;;
    esac
    jqf -e --arg s "$stage" 'index($s) != null' <<<"${!set_name}" >/dev/null \
      || { echo "stage $stage sits in the wrong footprint set (expected ${expected_decision[$stage]})" >&2; guard_failures=$((guard_failures + 1)); }
  done
  for stage in "${!expected_decision[@]}"; do
    holds "$stage" \
      || { echo "stage $stage has a decision in the test table but is registered in no footprint set" >&2; guard_failures=$((guard_failures + 1)); }
  done
  # 台账上能写进 .stage 的每个字面量（含 dispatch_if_room 的阶段参数）都必须已登记。
  while IFS= read -r stage; do
    [[ -n "$stage" ]] || continue
    holds "$stage" \
      || { echo "unregistered unit stage written by the scheduler: $stage" >&2; guard_failures=$((guard_failures + 1)); }
  done < <( { grep -hoE '\.stage=\\?"[a-z-]+' "${scheduler_sources[@]}"; \
               grep -hoE 'dispatch_if_room "\$id" "[a-z]+"' "$script_dir/scheduler.d/dispatch-queue.sh" | grep -oE '"[a-z]+"' | tr -d '"'; } \
             | grep -oE '[a-z-]+$' | sort -u )
  (( guard_failures == 0 )) || exit 1
)
sched_run_case footprint_holder_stages

sched_case_footprint_verdict_wait_release() (
  UNITS="$fixture_supervisor/autopi/verdict-units.json"
  WORKERS="$fixture_supervisor/autopi/verdict-workers.json"
  cat > "$UNITS" <<'JSON'
{"units":[
 {"id":"issue-2628","stage":"supervisor-review","footprint":["packages/example/hooks/__init__.py"],
  "history":[{"stage":"supervisor-escalated","result":"size admission: 956 changed lines after repair exceed the 800-line limit","at":"2026-11-03T03:31:37Z"}]},
 {"id":"issue-8600","stage":"parked","footprint":["packages/example/hooks/parked.py"]},
 {"id":"issue-8602","stage":"implement","footprint":["packages/example/hooks/live.py"]},
 {"id":"issue-8601","stage":"implement-pending","task":"queued writer","footprint":["packages/example/hooks/queued.py"]}]}
JSON
  cat > "$WORKERS" <<'JSON'
{"workers":[
 {"pid":123,"unit":"issue-2628","type":"implement"},
 {"pid":125,"unit":"issue-8602","type":"implement"}]}
JSON
  owners="$(intake_footprint_snapshot)" || { echo 'not ok - intake footprint snapshot failed' >&2; exit 1; }
  release_failures=0
  for holder in issue-2628 issue-8600; do
    jqf -e --arg id "$holder" 'any(.[]; .id==$id)' <<<"$owners" >/dev/null \
      && { echo "not ok - verdict-waiting unit $holder still holds its footprint in the intake snapshot" >&2; release_failures=$((release_failures + 1)); }
  done
  for holder in issue-8601 issue-8602; do
    jqf -e --arg id "$holder" 'any(.[]; .id==$id)' <<<"$owners" >/dev/null \
      || { echo "not ok - writer unit $holder is missing from the intake footprint snapshot" >&2; release_failures=$((release_failures + 1)); }
  done
  (( release_failures == 0 )) || exit 1
)
sched_run_case footprint_verdict_wait_release

sched_case_intake_verdict_wait_admission() {
  # 端到端：等待裁决单元（supervisor-review，还有 open 分支）的足迹不再挡住重叠 issue 的收单；
  # 升级瞬间 worker 记录还没被收割时也一样（判定在 stage，不在台账）。
  new_tick_fixture intake-verdict-wait-admission
  mkdir -p "$TF/agent-home/state" "$TF/repo/packages/fixture"
  command jq '.max_workers=5 | .implement_cap=0 | .supervisor_arbiter.enabled=false
    | .issue_intake={enabled:true,max_upstream:10,max_ready:30,labels:[],product_labels:["ready-for-agent"]}' \
    "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
  mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  printf 'export const held = true\n' > "$TF/repo/packages/fixture/held.ts"
  command git -C "$TF/repo" init -q -b main
  command git -C "$TF/repo" config user.name test
  command git -C "$TF/repo" config user.email t@example.invalid
  command git -C "$TF/repo" add packages/fixture/held.ts
  command git -C "$TF/repo" commit -q -m 'verdict footprint fixture'
  command git -C "$TF/repo" update-ref refs/remotes/origin/main HEAD
  touch "$TF/real-rule-git"
  command jq -n '{units:[
    {id:"issue-700",issue:700,stage:"supervisor-review",branch:"agent/issue-700",task:"escalated fixture",
     footprint:["packages/fixture/held.ts"],
     history:[{stage:"supervisor-escalated",result:"size admission: 956 changed lines on agent/issue-700 after repair exceed the 800-line limit",at:"2026-11-03T03:31:37Z"}]}
  ]}' > "$TF/supervisor/autopi/units.json"
  command jq -n '{workers:[{pid:123,unit:"issue-700",type:"implement",started:"2026-11-03T03:31:00Z"}]}' \
    > "$TF/supervisor/autopi/workers.json"
  touch "$TF/worker-alive"
  command jq -n '[{number:777,title:"colliding candidate","body":"fix held surface",state:"OPEN",labels:[{name:"ready-for-agent"}]}]' \
    > "$TF/intake-issues.json"
  command jq -n '{expected_paths:["packages/fixture/held.ts"]}' > "$TF/agent-home/state/777.json"
  printf '[]\n' > "$TF/sub-issues-777.json"
  seed_roadmap_tree 777
  tick
  command jq -e 'any(.units[]; .issue==777 and .stage=="implement-pending")' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { cat "$TF/tick.out" >&2; cat "$TF/supervisor/autopi/scheduler.log" >&2; echo 'not ok - scheduler.test.sh: a supervisor-review unit still blocked intake with its footprint' >&2; exit 1; }
  if grep -Fq 'intake order issue #777: footprint overlaps unit=issue-700' "$TF/supervisor/autopi/scheduler.log"; then
    cat "$TF/supervisor/autopi/scheduler.log" >&2
    echo 'not ok - scheduler.test.sh: intake still counted a verdict-waiting unit as a footprint holder' >&2
    exit 1
  fi
}
sched_run_case intake_verdict_wait_admission

sched_case_footprint_resume_recheck() (
  # 释放过足迹的单元恢复（裁决 requeue → repair-pending）后，派发前必须对照活单元重查：
  # 等待裁决期间在其足迹内启动的 implement worker 不能被恢复派发越界覆盖。
  UNITS="$fixture_supervisor/autopi/resume-units.json"
  WORKERS="$fixture_supervisor/autopi/resume-workers.json"
  cat > "$UNITS" <<'JSON'
{"units":[
 {"id":"live-writer","stage":"implement","footprint":["packages/example/hooks/__init__.py"]},
 {"id":"resumed","stage":"supervisor-review","footprint":["packages/example/hooks/__init__.py"],
  "supervisor_cap_return_stage":"repair-pending"}]}
JSON
  echo '{"workers":[{"pid":123,"unit":"live-writer","type":"implement"}]}' > "$WORKERS"
  owners="$(active_footprint_snapshot)" || { echo 'not ok - active footprint snapshot failed' >&2; exit 1; }
  jqf -e --arg id "live-writer" 'any(.[]; .id==$id)' <<<"$owners" >/dev/null \
    || { echo 'not ok - live implement writer is not an active footprint holder' >&2; exit 1; }
  # 裁决 requeue（evals-arbiter 的 supervisor-requeue 路径）把单元放回 repair-pending。
  command jq '(.units[] | select(.id=="resumed") | .stage) = "repair-pending"' "$UNITS" > "$UNITS.tmp"
  mv "$UNITS.tmp" "$UNITS"
  TICK_ACTIVE_FOOTPRINTS_VALID=false
  TICK_FOOTPRINT_CONFLICT_VALID=false
  resumed_unit="$(jqf -c --arg id "resumed" '.units[] | select(.id==$id)' "$UNITS")"
  TICK_FOOTPRINT_DEFER=true
  if footprint_room resumed "$resumed_unit" true; then
    echo 'not ok - resumed repair candidate overran the live writer started while it waited for a verdict' >&2
    exit 1
  fi
  [[ "$(jqf -r '.units[] | select(.id=="resumed") | .footprint_wait_owner // empty' "$UNITS")" == live-writer ]] \
    || { echo 'not ok - resumed candidate did not record the live-writer owner while waiting' >&2; exit 1; }
)
sched_run_case footprint_resume_recheck

sched_case_hold_handoff_resume() {
  new_tick_fixture hold-handoff-resume
  export AGENT_HOME="$TF/agent-home"
  mkdir -p "$AGENT_HOME/state"
  source_repo="$TF/resume-source"; remote="$TF/resume-origin.git"
  command git init -q --bare "$remote"
  command git init -q -b main "$source_repo"
  command git -C "$source_repo" config user.name test
  command git -C "$source_repo" config user.email test@example.invalid
  command git -C "$source_repo" commit -q --allow-empty -m base
  command git -C "$source_repo" remote add origin "$remote"
  command git -C "$source_repo" push -q origin main
  command git --git-dir="$remote" symbolic-ref HEAD refs/heads/main
  main_sha="$(command git -C "$source_repo" rev-parse HEAD)"
  command git -C "$source_repo" checkout -q -b agent/issue-777
  command git -C "$source_repo" commit -q --allow-empty -m old-branch
  command git -C "$source_repo" push -q origin agent/issue-777
  command git -C "$source_repo" checkout -q -b agent/auto-issue-777 "$main_sha"
  command git -C "$source_repo" commit -q --allow-empty -m old-direct-branch
  command git -C "$source_repo" push -q origin agent/auto-issue-777
  command git -C "$source_repo" checkout -q -b rescued/issue-777-new "$main_sha"
  command git -C "$source_repo" commit -q --allow-empty -m recovered-work
  rescue_sha="$(command git -C "$source_repo" rev-parse HEAD)"
  command git -C "$source_repo" push -q origin rescued/issue-777-new
  command git -C "$source_repo" checkout -q main
  command git -C "$source_repo" fetch -q origin '+refs/heads/rescued/issue-777-new:refs/remotes/origin/rescued/issue-777-new'
  old_worktree="$TF/hand-777"
  command git -C "$source_repo" worktree add -q -b hand/issue-777 "$old_worktree" "$rescue_sha"
  printf 'committed work\n' > "$old_worktree/prior.txt"
  command git -C "$old_worktree" add prior.txt
  command git -C "$old_worktree" commit -q -m 'prior local work'
  old_head="$(command git -C "$old_worktree" rev-parse HEAD)"
  printf 'uncommitted change\n' >> "$old_worktree/prior.txt"
  printf 'untracked work\n' > "$old_worktree/untracked.txt"
  mkdir -p "$old_worktree/output"
  printf 'untracked report\n' > "$old_worktree/output/report.txt"
  command jq -n --arg sha "$rescue_sha" '{state:"ready-for-agent",scheduler_handoff:{episode:"hold-777",start_ref:"rescued/issue-777-new",start_sha:$sha}}' > "$AGENT_HOME/state/777.json"
  command jq -n '{number:777,title:"recovered work",body:"finish the prior change",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
  command jq '.max_workers=1 | .implement_cap=0 | .issue_intake.enabled=true' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
  mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  tick
  recovered_branch="agent/issue-777-recovered-${rescue_sha:0:12}"
  command jq -e --arg sha "$rescue_sha" --arg branch "$recovered_branch" 'any(.units[]; .issue==777 and .stage=="implement-pending" and .branch==$branch and .handoff_start_ref=="rescued/issue-777-new" and .handoff_start_sha==$sha)' \
    "$TF/supervisor/autopi/units.json" >/dev/null || { echo 'not ok - scheduler tick lost the held issue or its rescued commit' >&2; exit 1; }
  (
    ROOT="$source_repo"; WT_ROOT="$TF/real-clones"; MAIN_HEAD="$main_sha"; UNITS="$TF/supervisor/autopi/units.json"
    # Use a full fixture checkout so the test can inspect its exact commit.
    command jq '.units[0].lane="direct-main"' "$UNITS" > "$TF/units.tmp"; mv "$TF/units.tmp" "$UNITS"
    wt="$(ensure_clone issue-777 "$recovered_branch" 0 '' rescued/issue-777-new "$rescue_sha")"
    [[ "$(command git -C "$wt" rev-parse HEAD)" == "$rescue_sha" ]] || { echo 'not ok - scheduler checkout did not resume the rescued commit' >&2; exit 1; }
    command git -C "$wt" push -q origin "HEAD:refs/heads/$recovered_branch" || { echo 'not ok - recovered branch could not be pushed without force' >&2; exit 1; }
    direct_branch="agent/auto-issue-777-recovered-${rescue_sha:0:12}"
    wt="$(ensure_clone issue-778 "$direct_branch" 0 '' rescued/issue-777-new "$rescue_sha")"
    [[ "$(command git -C "$wt" rev-parse HEAD)" == "$rescue_sha" ]] || { echo 'not ok - direct-main recovery used its older branch instead of the rescue' >&2; exit 1; }
    wt="$(handoff_worktree_clone issue-779 agent/issue-777-preserved "$old_worktree" "$old_head" true)"
    command git -C "$wt" merge-base --is-ancestor "$old_head" HEAD || { echo 'not ok - handoff lost the prior local commit' >&2; exit 1; }
    cmp "$old_worktree/prior.txt" "$wt/prior.txt" && cmp "$old_worktree/untracked.txt" "$wt/untracked.txt" \
      || { echo 'not ok - handoff lost uncommitted or untracked work' >&2; exit 1; }
    [[ "$(command git -C "$wt" show HEAD:prior.txt)" == $'committed work\nuncommitted change' && "$(command git -C "$wt" show HEAD:untracked.txt)" == 'untracked work' ]] \
      || { echo 'not ok - the exact dirty work was not anchored in the handoff commit' >&2; exit 1; }
    [[ -n "$(command git -C "$old_worktree" status --porcelain)" ]] || { echo 'not ok - handoff changed the original worktree' >&2; exit 1; }
    pr_head="$(command git -C "$source_repo" rev-parse refs/remotes/origin/agent/issue-777)"
    wt="$(handoff_worktree_clone issue-780 agent/issue-777 "$old_worktree" "$old_head" true 1)"
    command git -C "$wt" merge-base --is-ancestor "$pr_head" HEAD && command git -C "$wt" merge-base --is-ancestor "$old_head" HEAD \
      || { echo 'not ok - handoff lost the existing PR or local commit history' >&2; exit 1; }
    cmp "$old_worktree/prior.txt" "$wt/prior.txt" && cmp "$old_worktree/untracked.txt" "$wt/untracked.txt" \
      || { echo 'not ok - PR handoff lost dirty work' >&2; exit 1; }
    snapshot_sha="$(command git -C "$wt" rev-parse HEAD)"
    command jq -n --arg sha "$old_head" '{units:[{id:"issue-780",issue:780,stage:"implement",lane:"direct-main",branch:"agent/issue-777",history:[],handoff_worktree_sha:$sha,handoff_start_ref:"rescued/issue-777-new"}]}' > "$UNITS"
    record_handoff_integration issue-780 "$wt" "$pr_head"
    command jq -e --arg sha "$snapshot_sha" '.units[0].handoff_worktree_applied==true and .units[0].handoff_start_applied==true and .units[0].handoff_integration_sha==$sha' "$UNITS" >/dev/null \
      || { echo 'not ok - preserved work was not recorded before the worker could wait for capacity' >&2; exit 1; }
    wt="$(ensure_clone issue-780 agent/issue-777 1)"
    resume_handoff_integration issue-780 "$wt"
    [[ "$(command git -C "$wt" rev-parse HEAD)" == "$snapshot_sha" ]] \
      || { echo 'not ok - retry lost or reapplied the preserved work' >&2; exit 1; }
    printf 'NEEDS-PR: product files required\n' > "$TF/needs-pr.report"
    if ! harvest_prless_implement issue-780 "$TF/needs-pr.report"; then
      echo 'not ok - direct-main NEEDS-PR report was not harvested' >&2; exit 1
    fi
    command jq -e '.units[0].stage=="implement-pending" and .units[0].lane=="pr" and .units[0].branch=="agent/issue-780"' "$UNITS" >/dev/null \
      || { echo 'not ok - direct-main handoff did not switch to PR implementation' >&2; exit 1; }
    wt="$(ensure_clone issue-780 agent/issue-780 0)"
    resume_handoff_integration issue-780 "$wt"
    command git -C "$wt" merge-base --is-ancestor "$snapshot_sha" HEAD \
      || { echo 'not ok - direct-main to PR conversion lost the preserved work' >&2; exit 1; }
    wt="$(handoff_worktree_clone issue-784 agent/issue-777 "" "$rescue_sha" false 1 rescued/issue-777-new)"
    command git -C "$wt" merge-base --is-ancestor "$pr_head" HEAD && command git -C "$wt" merge-base --is-ancestor "$rescue_sha" HEAD \
      || { echo 'not ok - later PR did not retain both its head and the rescued commit' >&2; exit 1; }
    command git -C "$source_repo" checkout -q -b rescued/issue-777-separate "$main_sha"
    printf 'separate rescue\n' > "$source_repo/rescue.txt"
    command git -C "$source_repo" add rescue.txt
    command git -C "$source_repo" commit -q -m 'independent rescue'
    separate_sha="$(command git -C "$source_repo" rev-parse HEAD)"
    command git -C "$source_repo" push -q origin rescued/issue-777-separate
    command git -C "$source_repo" checkout -q main
    wt="$(handoff_worktree_clone issue-785 agent/issue-777 "$old_worktree" "$old_head" true 1 rescued/issue-777-separate "$separate_sha")"
    command git -C "$wt" merge-base --is-ancestor "$pr_head" HEAD && command git -C "$wt" merge-base --is-ancestor "$old_head" HEAD && command git -C "$wt" merge-base --is-ancestor "$separate_sha" HEAD \
      && cmp "$old_worktree/prior.txt" "$wt/prior.txt" \
      || { echo 'not ok - PR, owner and separate rescue were not all preserved' >&2; exit 1; }
    command git -C "$source_repo" checkout -q -b agent/stacked-base "$main_sha"
    printf 'stacked prerequisite\n' > "$source_repo/stack.txt"
    command git -C "$source_repo" add stack.txt
    command git -C "$source_repo" commit -q -m 'stacked prerequisite'
    stack_sha="$(command git -C "$source_repo" rev-parse HEAD)"
    command git -C "$source_repo" push -q origin agent/stacked-base
    command git -C "$source_repo" checkout -q main
    wt="$(handoff_worktree_clone issue-787 agent/issue-777 "$old_worktree" "$old_head" true 1 rescued/issue-777-separate "$separate_sha" agent/stacked-base "$stack_sha")"
    command git -C "$wt" merge-base --is-ancestor "$old_head" HEAD && command git -C "$wt" merge-base --is-ancestor "$separate_sha" HEAD && command git -C "$wt" merge-base --is-ancestor "$stack_sha" HEAD \
      || { echo 'not ok - stacked prerequisite displaced prior handoff work' >&2; exit 1; }
    wt="$(ensure_clone issue-786 agent/issue-777 1)"
    command git -C "$source_repo" checkout -q -b hand/late-777 "$old_head"
    printf 'late local work\n' > "$source_repo/late.txt"
    command git -C "$source_repo" add late.txt
    command git -C "$source_repo" commit -q -m 'late local work'
    late_sha="$(command git -C "$source_repo" rev-parse HEAD)"
    command git -C "$source_repo" checkout -q main
    if command git -C "$wt" cat-file -e "$late_sha^{commit}" 2>/dev/null; then echo 'not ok - fixture clone already had late local commit' >&2; exit 1; fi
    wt="$(handoff_worktree_clone issue-786 agent/issue-777 "" "$late_sha" false 1 rescued/issue-777-separate "$separate_sha")"
    command git -C "$wt" merge-base --is-ancestor "$late_sha" HEAD && command git -C "$wt" merge-base --is-ancestor "$separate_sha" HEAD \
      || { echo 'not ok - existing clone lost the later local commit or the rescue' >&2; exit 1; }
    status=0
    handoff_worktree_clone issue-788 agent/issue-777 "$TF/missing-old-worktree" "$old_head" true 1 >/dev/null 2>&1 || status=$?
    [[ "$status" == 73 ]] || { echo 'not ok - missing dirty worktree was not surfaced for recovery' >&2; exit 1; }
    command git -C "$source_repo" checkout -q agent/issue-777
    printf 'output/\n' > "$source_repo/.gitignore"
    command git -C "$source_repo" add .gitignore
    command git -C "$source_repo" commit -q -m 'ignore generated output'
    command git -C "$source_repo" push -q origin agent/issue-777
    command git -C "$source_repo" checkout -q main
    wt="$(handoff_worktree_clone issue-789 agent/issue-777 "$old_worktree" "$old_head" true 1)"
    [[ "$(command git -C "$wt" show HEAD:output/report.txt)" == 'untracked report' ]] \
      || { echo 'not ok - new PR ignore rule omitted the old untracked work' >&2; exit 1; }
    command git -C "$source_repo" checkout -q agent/issue-777
    printf 'PR version\n' > "$source_repo/untracked.txt"
    command git -C "$source_repo" add untracked.txt
    command git -C "$source_repo" commit -q -m 'PR added same path'
    command git -C "$source_repo" push -q origin agent/issue-777
    command git -C "$source_repo" checkout -q main
    status=0
    handoff_worktree_clone issue-781 agent/issue-777 "$old_worktree" "$old_head" true 1 >/dev/null || status=$?
    [[ "$status" == 73 && "$(cat "$old_worktree/untracked.txt")" == 'untracked work' && "$(cat "$WT_ROOT/wt-issue-781/untracked.txt")" == 'PR version' ]] \
      || { echo 'not ok - same-path untracked work overwrote the PR version' >&2; exit 1; }
    command git -C "$source_repo" checkout -q -b agent/patch-test "$old_head"
    printf 'PR changed prior line\n' > "$source_repo/prior.txt"
    command git -C "$source_repo" add prior.txt
    command git -C "$source_repo" commit -q -m 'PR changed dirty path'
    command git -C "$source_repo" push -q origin agent/patch-test
    command git -C "$source_repo" checkout -q main
    status=0
    handoff_worktree_clone issue-782 agent/patch-test "$old_worktree" "$old_head" true 1 >/dev/null 2>&1 || status=$?
    [[ "$status" == 73 && "$(cat "$old_worktree/prior.txt")" == $'committed work\nuncommitted change' && "$(cat "$WT_ROOT/wt-issue-782/prior.txt")" == 'PR changed prior line' ]] \
      || { echo 'not ok - conflicting dirty patch did not preserve both versions' >&2; exit 1; }
    command git -C "$source_repo" checkout -q -b agent/merge-test "$main_sha"
    printf 'PR added prior file\n' > "$source_repo/prior.txt"
    command git -C "$source_repo" add prior.txt
    command git -C "$source_repo" commit -q -m 'PR added prior path'
    command git -C "$source_repo" push -q origin agent/merge-test
    command git -C "$source_repo" checkout -q main
    status=0
    handoff_worktree_clone issue-783 agent/merge-test "$old_worktree" "$old_head" true 1 >/dev/null 2>&1 || status=$?
    [[ "$status" == 73 && "$(cat "$old_worktree/prior.txt")" == $'committed work\nuncommitted change' && "$(cat "$WT_ROOT/wt-issue-783/prior.txt")" == 'PR added prior file' ]] \
      || { echo 'not ok - conflicting commits did not preserve both versions' >&2; exit 1; }
    # A supervisor ruling newer than the rescued commit: a conflicting rescue stays unapplied, not escalated (#1073); without one it still returns 73.
    command git -C "$source_repo" checkout -q -b rescued/issue-790-old "$main_sha"
    printf 'rescued\n' > "$source_repo/clash-790.txt"
    command git -C "$source_repo" add clash-790.txt
    command git -C "$source_repo" commit -q -m 'rescued work'
    clash_rescue="$(command git -C "$source_repo" rev-parse HEAD)"
    command git -C "$source_repo" push -q origin rescued/issue-790-old
    command git -C "$source_repo" checkout -q -b main-moved "$main_sha"
    printf 'main moved on\n' > "$source_repo/clash-790.txt"
    command git -C "$source_repo" add clash-790.txt
    command git -C "$source_repo" commit -q -m 'main moved'
    moved_main="$(command git -C "$source_repo" rev-parse HEAD)"
    command git -C "$source_repo" push -q origin main-moved:refs/heads/main
    command git -C "$source_repo" checkout -q main
    command git -C "$source_repo" fetch -q origin '+refs/heads/main:refs/remotes/origin/main' '+refs/heads/rescued/issue-790-old:refs/remotes/origin/rescued/issue-790-old'
    (
      MAIN_HEAD="$moved_main"; say() { printf '%s\n' "$*" >> "$TF/say-790.log"; }
      unit_json='{"hold_handoff_episode":"2026-11-12T20:02:50Z","history":[{"stage":"hold-handoff","at":"2026-11-12T12:15:02Z"},{"stage":"supervisor-recut","result":"supervisor ruling: https://github.com/o/r/issues/6396#issuecomment-1","at":"2099-01-01T00:00:00Z"},{"stage":"hold-handoff","at":"2099-01-01T00:20:00Z"}]}'
      ruled="$(handoff_ruling_epoch "$unit_json")"
      [[ "$ruled" == 4070908800 ]] || { echo 'not ok - the comment ruling event was not read from the unit history' >&2; exit 1; }
      status=0
      wt="$(handoff_worktree_clone issue-790 agent/issue-790 "" "$clash_rescue" false 0 rescued/issue-790-old "$clash_rescue" "" "" "$ruled")" || status=$?
      [[ "$status" == 0 && "$(command git -C "$wt" rev-parse HEAD)" == "$moved_main" && "$(cat "$wt/clash-790.txt")" == 'main moved on' && -z "$(command git -C "$wt" status --porcelain)" ]] \
        || { echo 'not ok - a conflicting rescue did not leave the branch as it was after a newer ruling' >&2; exit 1; }
      [[ "$(grep -c 'kept, not applied' "$TF/say-790.log")" == 1 ]] && grep -Fq "rescued ref rescued/issue-790-old ($clash_rescue) kept, not applied" "$TF/say-790.log" \
        || { echo 'not ok - the kept rescue was not logged once by name' >&2; exit 1; }
      [[ "$(command git --git-dir="$remote" rev-parse refs/heads/rescued/issue-790-old)" == "$clash_rescue" ]] \
        || { echo 'not ok - the rescued ref did not stay on the remote' >&2; exit 1; }
      ruled="$(handoff_ruling_epoch '{"hold_handoff_episode":"ruling-2099-01-01T00:00:00Z","history":[]}')"
      status=0
      handoff_worktree_clone issue-792 agent/issue-792-ruling-2099-01-01T000000Z "" "$clash_rescue" false 0 rescued/issue-790-old "$clash_rescue" "" "" "$ruled" >/dev/null 2>&1 || status=$?
      [[ "$status" == 0 ]] || { echo 'not ok - a ruling episode did not keep the conflicting rescue unapplied' >&2; exit 1; }
      # Controls: no ruling, an older ruling, and a requeue that is no ruling all still reach the supervisor.
      for control in '{"history":[{"stage":"hold-handoff","at":"2026-11-12T20:03:34Z"}]}' \
        '{"history":[{"stage":"supervisor-recut","result":"supervisor ruling: u","at":"2000-01-01T00:00:00Z"}]}' \
        '{"history":[{"stage":"supervisor-requeue","result":"stop-loss hold expired; resumed once with a refilled budget","at":"2099-01-01T00:00:00Z"}]}'; do
        status=0
        handoff_worktree_clone issue-791 agent/issue-791 "" "$clash_rescue" false 0 rescued/issue-790-old "$clash_rescue" "" "" "$(handoff_ruling_epoch "$control")" >/dev/null 2>&1 || status=$?
        [[ "$status" == 73 ]] || { echo "not ok - a rescue conflict without a newer ruling no longer reaches the supervisor: $control" >&2; exit 1; }
      done
    )
    command git -C "$source_repo" push -q -f origin "$main_sha:refs/heads/main"
    command git -C "$source_repo" fetch -q origin '+refs/heads/main:refs/remotes/origin/main'
    if ensure_clone issue-778 agent/issue-778 0 '' rescued/issue-777-new 0000000000000000000000000000000000000000 >/dev/null; then
      echo 'not ok - scheduler accepted a changed rescued commit' >&2; exit 1
    fi
  )
  new_tick_fixture hold-handoff-direct
  mkdir -p "$TF/agent-home/state"
  command jq -n --arg sha "$rescue_sha" '{state:"ready-for-agent",scheduler_handoff:{episode:"hold-777",start_ref:"rescued/issue-777-new",start_sha:$sha}}' > "$TF/agent-home/state/777.json"
  command jq -n '{number:777,title:"direct recovered work",body:"finish",labels:[{name:"ready-for-agent"},{name:"pipeline-system"}]}' > "$TF/intake-issue.json"
  command jq '.max_workers=1 | .implement_cap=0 | .issue_intake.enabled=true | .issue_intake.labels=["pipeline-system"]' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  tick
  command jq -e --arg branch "agent/issue-777-recovered-${rescue_sha:0:12}" '.units[0].lane=="pr" and .units[0].branch==$branch' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - PR intake did not select a fresh rescue branch' >&2; exit 1; }
}
sched_run_case hold_handoff_resume

# A handoff to a retired unit keeps its lane: read before the unit is hot, it comes back empty and takes the PR lane.
sched_case_hold_handoff_retired_unit() {
  new_tick_fixture hold-handoff-retired
  mkdir -p "$TF/agent-home/state"
  command jq -n '{state:"ready-for-agent",scheduler_handoff:{episode:"hold-779"}}' > "$TF/agent-home/state/779.json"
  command jq -n '{number:779,title:"resume retired work",body:"finish the work",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
  command jq '.max_workers=2 | .implement_cap=0 | .issue_intake.enabled=true | .supervisor_arbiter.enabled=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
  mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  printf '%s\n' '{"units":[]}' > "$TF/supervisor/autopi/units.json"
  printf '%s\n' '{"units":[{"id":"retired","issue":779,"title":"resume retired work","task":"prior work","lane":"direct-main","branch":"agent/auto-issue-779","history":[],"stage":"closed"}]}' > "$TF/supervisor/autopi/units-archive.json"
  tick
  command jq -e '(.units|length)==1 and .units[0].id=="retired" and .units[0].stage=="implement-pending" and .units[0].lane=="pr" and .units[0].hold_handoff_episode=="hold-779"' \
    "$TF/supervisor/autopi/units.json" >/dev/null || { echo 'not ok - a handoff to a retired unit lost its lane or never resumed it' >&2; exit 1; }
}
sched_run_case hold_handoff_retired_unit

sched_case_hold_handoff_recut_refused() {
  new_tick_fixture hold-handoff-recut-refused
  mkdir -p "$TF/agent-home/state"
  command jq -n '{state:"ready-for-agent",scheduler_handoff:{episode:"hold-780"}}' > "$TF/agent-home/state/780.json"
  command jq -n '{number:780,title:"recut refused work",body:"finish the work",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
  command jq '.max_workers=2 | .implement_cap=0 | .issue_intake.enabled=true | .supervisor_arbiter.enabled=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
  mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  printf '%s\n' '{"units":[]}' > "$TF/supervisor/autopi/units.json"
  printf '%s\n' '{"units":[{"id":"refused","issue":780,"title":"recut refused work","task":"prior work","lane":"pr","branch":"agent/issue-780","history":[],"stage":"closed","recut_reopen_refused":true}]}' > "$TF/supervisor/autopi/units-archive.json"
  tick
  command jq -e '(.units|length)==0' "$TF/supervisor/autopi/units.json" >/dev/null || { echo 'not ok - a handoff reopened a unit whose recut reopen is spent' >&2; exit 1; }
  grep -q 'unit=refused stays closed' "$TF/supervisor/autopi/scheduler.log" || { echo 'not ok - the stop must be visible in the log' >&2; exit 1; }
}
sched_run_case hold_handoff_recut_refused

sched_case_reopened_issue_episode() {
  local mode stage reopened
  for mode in reopened stayed-open delivered; do
    new_tick_fixture "reopened-issue-$mode"
    mkdir -p "$TF/agent-home/state"
    stage=closed reopened=2026-11-06T17:02:47Z
    [[ "$mode" != stayed-open ]] || reopened=2026-11-01T00:00:00Z
    [[ "$mode" != delivered ]] || stage=merged
    command jq -n '{state:"ready-for-agent"}' > "$TF/agent-home/state/781.json"
    command jq -n '{number:781,title:"reopened work",body:"do the work again",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
    command jq -n --arg at "$reopened" '{data:{repository:{i781:{number:781,timelineItems:{nodes:[{createdAt:$at}]}}}}}' > "$TF/reopen-events.json"
    command jq '.max_workers=2 | .implement_cap=0 | .issue_intake.enabled=true | .supervisor_arbiter.enabled=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
    mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
    printf '%s\n' '{"units":[]}' > "$TF/supervisor/autopi/units.json"
    command jq -n --arg stage "$stage" '{units:[{id:"reopened",issue:781,title:"reopened work",task:"prior work",lane:"pr",branch:"agent/issue-781",stage:$stage,history:[{stage:"obsolete",at:"2026-11-06T14:58:02Z"}]}]}' > "$TF/supervisor/autopi/units-archive.json"
    tick
    case "$mode" in
      reopened)
        command jq -e '.scheduler_handoff.episode == "reopen-2026-11-06T17:02:47Z"' "$TF/agent-home/state/781.json" >/dev/null || { echo 'not ok - a reopen did not register an episode' >&2; exit 1; }
        grep -q 'intake reopened issue #781 at 2026-11-06T17:02:47Z: new episode' "$TF/supervisor/autopi/scheduler.log" || { echo 'not ok - the reopen must log a line' >&2; exit 1; }
        tick
        command jq -e 'any(.units[]; .id == "reopened" and .stage == "implement-pending" and .hold_handoff_episode == "reopen-2026-11-06T17:02:47Z")' "$TF/supervisor/autopi/units.json" >/dev/null || { echo 'not ok - the episode did not restore the closed unit' >&2; exit 1; } ;;
      stayed-open)
        command jq -e 'has("scheduler_handoff") | not' "$TF/agent-home/state/781.json" >/dev/null || { echo 'not ok - an old reopen registered an episode for a later close' >&2; exit 1; }
        ! grep -q 'intake reopened issue' "$TF/supervisor/autopi/scheduler.log" || { echo 'not ok - no reopen, no line' >&2; exit 1; }
        grep -q 'intake closed units under open issues count=1 ids=781' "$TF/supervisor/autopi/scheduler.log" || { echo 'not ok - the class must log one line' >&2; exit 1; } ;;
      delivered)
        command jq -e 'has("scheduler_handoff") | not' "$TF/agent-home/state/781.json" >/dev/null || { echo 'not ok - a delivered unit took an episode' >&2; exit 1; }
        grep -q 'intake reopened issue #781 at 2026-11-06T17:02:47Z: skipped, its units ended merged' "$TF/supervisor/autopi/scheduler.log" || { echo 'not ok - a skipped reopen must log a line' >&2; exit 1; } ;;
    esac
  done
}
sched_run_case reopened_issue_episode

sched_case_ruling_restore() {
  local mode log="supervisor/autopi/scheduler.log" ruled=2026-11-06T22:44:55Z closed_at=2026-11-03T14:39:00Z episode='' history
  for mode in ruled closed-again external sized; do
    new_tick_fixture "ruling-restore-$mode"
    mkdir -p "$TF/agent-home/state"
    [[ "$mode" != closed-again ]] || closed_at=2026-11-06T23:00:00Z
    [[ "$mode" == closed-again ]] || closed_at=2026-11-03T14:39:00Z
    command jq -n --arg at "$ruled" --argjson ext "$([[ "$mode" == external ]] && echo true || echo false)" \
      '{state:"ready-for-agent",state_changed_from:"needs-advisor",state_changed_at:$at,external_deliverable:{required:$ext,location:"",reason:""}}' > "$TF/agent-home/state/782.json"
    command jq -n '{number:782,title:"ruled work",body:"do the work",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
    printf '%s\n' '{"data":{"repository":{}}}' > "$TF/reopen-events.json"
    command jq '.max_workers=2 | .implement_cap=0 | .issue_intake.enabled=true | .supervisor_arbiter.enabled=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
    mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
    printf '%s\n' '{"units":[]}' > "$TF/supervisor/autopi/units.json"
    episode=''; history='[{stage:"pr-closed",at:$at}]'
    if [[ "$mode" == sized ]]; then
      episode=ruling-2026-11-01T00:00:00Z
      history='[{stage:"hold-handoff",at:"2026-11-01T01:00:00Z"},{stage:"supervisor-escalated",result:"size admission: 968 changed lines",at:$at}]'
    fi
    command jq -n --arg at "$closed_at" --arg episode "$episode" "{units:[{id:\"ruled\",issue:782,title:\"ruled work\",task:\"prior work\",lane:\"pr\",branch:\"agent/issue-782\",stage:\"closed\",history:$history} + (if \$episode == \"\" then {} else {hold_handoff_episode:\$episode} end)]}" > "$TF/supervisor/autopi/units-archive.json"
    tick
    case "$mode" in
      ruled)
        command jq -e '.scheduler_handoff.episode == "ruling-2026-11-06T22:44:55Z"' "$TF/agent-home/state/782.json" >/dev/null || { echo 'not ok - a ruling did not register an episode' >&2; exit 1; }
        tick
        command jq -e 'any(.units[]; .id == "ruled" and .stage == "implement-pending" and .branch == "agent/issue-782-ruling-2026-11-06T224455Z"
          and .hold_handoff_episode == "ruling-2026-11-06T22:44:55Z" and (.task | contains("只有能从当前 main 复现")))' "$TF/supervisor/autopi/units.json" >/dev/null || { echo 'not ok - a ruling must restore on a fresh branch with the brief' >&2; exit 1; } ;;
      closed-again)
        command jq -e 'has("scheduler_handoff") | not' "$TF/agent-home/state/782.json" >/dev/null || { echo 'not ok - one ruling restored twice' >&2; exit 1; } ;;
      external)
        command jq -e 'has("scheduler_handoff") | not' "$TF/agent-home/state/782.json" >/dev/null || { echo 'not ok - a worker was sent at an external deliverable' >&2; exit 1; } ;;
      sized)
        command jq -e 'has("scheduler_handoff") | not' "$TF/agent-home/state/782.json" >/dev/null || { echo 'not ok - size failure looped advisor to restore' >&2; exit 1; }
        grep -q 'intake ruling issue #782 at 2026-11-06T22:44:55Z: not restored, its last ruling restore failed size admission' "$TF/$log" || { echo 'not ok - the size refusal must log a line' >&2; exit 1; } ;;
    esac
  done
}
sched_run_case ruling_restore

sched_case_intake_budget() {
  new_tick_fixture intake-budget
  command jq -n '{number:782,title:"waits a tick",body:"do the work",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
  command jq '.max_workers=2 | .implement_cap=0 | .issue_intake.enabled=true | .supervisor_arbiter.enabled=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
  mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  ISSUE_INTAKE_BUDGET_SECONDS=0 tick
  grep -q 'intake budget spent after 0s: rows from #782 wait for the next tick' "$TF/supervisor/autopi/scheduler.log" || { echo 'not ok - a spent budget must log a line' >&2; exit 1; }
  command jq -e '(.units|length)==0' "$TF/supervisor/autopi/units.json" >/dev/null || { echo 'not ok - a spent budget still admitted a row' >&2; exit 1; }
}
sched_run_case intake_budget

sched_case_hold_handoff_existing_unit() {
  local mode n
  for mode in implement repair active live; do
    new_tick_fixture "hold-handoff-existing-$mode"
    mkdir -p "$TF/agent-home/state"
    n=778
    command jq -n '{state:"ready-for-agent",scheduler_handoff:{episode:"hold-778"}}' > "$TF/agent-home/state/$n.json"
    command jq -n --argjson n "$n" '{number:$n,title:"resume held work",body:"finish the work",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
    command jq '.max_workers=2 | .implement_cap=0 | .issue_intake.enabled=true | .supervisor_arbiter.enabled=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
    mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
    command jq -n --arg mode "$mode" --argjson n "$n" '{units:[{id:"existing",issue:$n,title:"resume held work",task:"prior work",lane:"pr",branch:"agent/issue-778",history:[],stage:(if $mode=="active" then "implement-pending" elif $mode=="live" then "implement" else "parked" end)} + (if $mode=="repair" then {pr:778} else {} end)]}' > "$TF/supervisor/autopi/units.json"
    if [[ "$mode" == live ]]; then
      touch "$TF/worker-alive"
      command jq -n '{workers:[{pid:99999998,unit:"existing",type:"implement",harvested:false}]}' > "$TF/supervisor/autopi/workers.json"
    fi
    tick
    if [[ "$mode" == live ]]; then
      command jq -e '.units[0].stage=="implement" and (.units[0].hold_handoff_episode // "")==""' "$TF/supervisor/autopi/units.json" >/dev/null \
        || { echo 'not ok - a live worker consumed an unread handoff' >&2; exit 1; }
      rm "$TF/worker-alive"
      command jq '.workers[0].harvested=true' "$TF/supervisor/autopi/workers.json" > "$TF/workers.tmp"; mv "$TF/workers.tmp" "$TF/supervisor/autopi/workers.json"
      command jq '.units[0].stage="supervisor-review"' "$TF/supervisor/autopi/units.json" > "$TF/units.tmp"; mv "$TF/units.tmp" "$TF/supervisor/autopi/units.json"
      tick
    fi
    case "$mode" in
      implement) expected=implement-pending ;;
      repair) expected=repair-pending ;;
      active) expected=implement-pending ;;
      live) expected=implement-pending ;;
    esac
    command jq -e --arg stage "$expected" '(.units|length)==1 and .units[0].stage==$stage and .units[0].hold_handoff_episode=="hold-778"' \
      "$TF/supervisor/autopi/units.json" >/dev/null || { echo "not ok - $mode existing unit did not consume the hold handoff" >&2; exit 1; }
    tick
    command jq -e --arg stage "$expected" '(.units|length)==1 and .units[0].stage==$stage and ([.units[0].history[] | select(.stage=="supervisor-requeue")] | length) <= 1' \
      "$TF/supervisor/autopi/units.json" >/dev/null || { echo "not ok - $mode hold handoff was repeated" >&2; exit 1; }
    if [[ "$mode" == implement ]]; then
      cat > "$TF/bin/claude" <<'SH'
#!/usr/bin/env bash
[[ -f "$TF/allow-dispatch" ]] || exit 97
printf x >> "$TF/claude-starts"
while [[ -f "$TF/worker-alive" ]]; do sleep 0.1; done
SH
      chmod +x "$TF/bin/claude"
      for p in codex zcode; do ln -sf "$TF/bin/claude" "$TF/bin/$p"; done
      touch "$TF/allow-dispatch" "$TF/worker-alive"
      command jq '.implement_cap=1' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
      mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
      rm -f "$TF/supervisor/autopi/.dispatch-station-epoch"
      tick
      command jq -e '([.workers[] | select(.unit=="existing" and .type=="implement" and .harvested!=true)] | length)==1' \
        "$TF/supervisor/autopi/workers.json" >/dev/null || { echo 'not ok - resumed existing unit was not dispatched' >&2; exit 1; }
      tick
      command jq -e '([.workers[] | select(.unit=="existing" and .type=="implement" and .harvested!=true)] | length)==1' \
        "$TF/supervisor/autopi/workers.json" >/dev/null || { echo 'not ok - hold handoff dispatched a duplicate worker' >&2; exit 1; }
      for _ in $(seq 600); do [[ -s "$TF/claude-starts" ]] && break; sleep 0.1; done
      starts="$(wc -c < "$TF/claude-starts" 2>/dev/null || echo 0)"; starts="${starts//[[:space:]]/}"
      [[ "$starts" != 0 ]] || { jq -c '.workers' "$TF/supervisor/autopi/workers.json" >&2; echo 'not ok - hold handoff worker did not start' >&2; exit 1; }
      [[ "$starts" == 1 ]] || { echo "not ok - hold handoff launched $starts workers, expected 1" >&2; exit 1; }
    fi
  done
}
sched_run_case hold_handoff_existing_unit

sched_case_hold_handoff_new_pr_contract() {
  local mode previous_pr previous_lane expected_lane sha cache_file cache_json
  for mode in product nonproduct closed absent same same-changed; do
    new_tick_fixture "hold-handoff-new-pr-$mode"
    enable_rule_lane_fixture
    mkdir -p "$TF/agent-home/state"
    # The replacement PR needs a real head: the merge lane rule-checks the exact approved SHA.
    command git -C "$TF/repo" checkout -qb fix/replacement
    mkdir -p "$TF/repo/packages/fixture/src"
    printf 'export const replacement = true\n' > "$TF/repo/packages/fixture/src/index.ts"
    command git -C "$TF/repo" add packages/fixture/src/index.ts
    command git -C "$TF/repo" commit -qm 'replacement work'
    sha="$(command git -C "$TF/repo" rev-parse HEAD)"
    command git -C "$TF/repo" push -q origin "$sha:refs/pull/779/head"
    printf '%s\n' "$sha" > "$TF/pr-head-779"
    command git -C "$TF/repo" checkout -q main
    previous_pr=778; previous_lane=direct-main; expected_lane=pr
    [[ "$mode" != nonproduct ]] || previous_lane=pr
    [[ "$mode" != absent ]] || { previous_pr=null; previous_lane=pr; expected_lane=pr; }
    [[ "$mode" != same ]] || { previous_pr=779; previous_lane=pr; expected_lane=pr; }
    [[ "$mode" != same-changed ]] || { previous_pr=779; previous_lane=direct-main; expected_lane=pr; }
    command jq -n --arg mode "$mode" '{state:"ready-for-agent",scheduler_handoff:({episode:"hold-779"} + (if $mode=="closed" or $mode=="absent" then {} else {open_pr:779,open_branch:"fix/replacement"} end))}' > "$TF/agent-home/state/779.json"
    command jq -n '{number:779,title:"resume held work",body:"finish",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
    command jq -n --arg mode "$mode" 'if $mode=="closed" or $mode=="absent" then [] else [{number:779,headRefName:"fix/replacement",title:"replacement",body:"Refs #779",labels:[]}] end' > "$TF/handoff-lookup.json"
    command jq -n '[{number:778,headRefName:"fix/old",title:"old",body:"",state:"CLOSED",labels:[]}]' > "$TF/handoff-pr-view.json"
    echo 778 > "$TF/closed-prs"
    if [[ "$mode" == nonproduct ]]; then echo 'docs/agents/issue-pipeline.md' > "$TF/pr-files"; else echo 'packages/fixture/src/index.ts' > "$TF/pr-files"; fi
    command jq '.max_workers=2 | .implement_cap=0 | .auto_merge=false | .issue_intake.enabled=true | .supervisor_arbiter.enabled=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
    command jq -n --argjson pr "$previous_pr" --arg lane "$previous_lane" --arg sha "$sha" '{units:[{id:"existing",issue:779,pr:$pr,branch:"fix/old",lane:$lane,stage:"supervisor-review",history:[],ci_adopt_head:$sha,ci_adopt_at:"2026-10-01T00:00:00Z",ci_sync_head:$sha,ci_ready_sha:$sha,ci_ready_at:"2026-10-01T00:00:00Z",ci_held_sha:$sha,ci_wip_wait:$sha,gated:true,lane_policy:"old",product_paths:false}]}' > "$TF/supervisor/autopi/units.json"
    if [[ "$mode" == product ]]; then
      touch "$TF/pr-files-fail"
      tick
      command jq -e '.units[0].stage=="supervisor-review" and .units[0].pr==778 and .units[0].hold_handoff_waiting==true' "$TF/supervisor/autopi/units.json" >/dev/null \
        || { echo 'not ok - unreadable replacement PR files did not keep the old unit waiting' >&2; exit 1; }
      ! grep -q '^merge ' "$TF/actions" || { echo 'not ok - unreadable replacement PR was merged' >&2; exit 1; }
      rm "$TF/pr-files-fail"
    fi
    tick
    if [[ "$mode" == same || "$mode" == same-changed ]]; then
      command jq -e --arg lane "$expected_lane" '.units[0].pr==779 and .units[0].stage=="repair-pending" and .units[0].lane==$lane and .units[0].ci_adopt_at=="2026-10-01T00:00:00Z" and .units[0].product_paths==null and .units[0].lane_policy!="old"' "$TF/supervisor/autopi/units.json" >/dev/null \
        || { echo 'not ok - same PR lost reusable adoption evidence' >&2; exit 1; }
    else
      command jq -e --arg mode "$mode" --arg lane "$expected_lane" '.units[0] | .lane==$lane and .stage==(if $mode=="closed" or $mode=="absent" then "implement-pending" else "repair-pending" end) and (if $mode=="closed" or $mode=="absent" then .pr==null and .lane_policy==null else .pr==779 and (.lane_policy | type)=="string" and .lane_policy!="old" end) and .ci_adopt_head==null and .ci_adopt_at==null and .ci_sync_head==null and .ci_ready_sha==null and .ci_ready_at==null and .ci_held_sha==null and .ci_wip_wait==null and .gated==null and .product_paths==null' "$TF/supervisor/autopi/units.json" >/dev/null \
        || { echo "not ok - $mode handoff reused the previous PR lane or CI evidence" >&2; exit 1; }
    fi
    if [[ "$mode" == product ]]; then
      printf '%s\n' '{"databaseId":701,"attempt":1,"status":"completed","conclusion":"success","createdAt":"2026-10-29T00:00:00Z"}' > "$TF/run.json"
      printf '%s\n' '{"required":["Enforce branch delivery policy","Required CI gates","Required contract gates"]}' > "$TF/required-pr-checks.json"
      export REQUIRED_PR_CHECKS_FILE="$TF/required-pr-checks.json"
      command jq '.auto_merge=true' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
      command jq --arg sha "$sha" '.units[0].stage="ready-to-merge" | .units[0].approved_sha=$sha' "$TF/supervisor/autopi/units.json" > "$TF/units.tmp"; mv "$TF/units.tmp" "$TF/supervisor/autopi/units.json"
      printf 'old\n' > "$TF/pipeline-ci-adoption"
      tick
      grep -Fq 'gh pr edit 779 --add-label pipeline-ci' "$TF/calls" \
        || { echo 'not ok - replacement PR did not start its own CI adoption' >&2; exit 1; }
      ! grep -q '^merge 779$' "$TF/actions" || { echo 'not ok - replacement PR merged before its own CI' >&2; exit 1; }
      tick
      ! grep -q '^merge 779$' "$TF/actions" || { echo 'not ok - replacement PR accepted old CI checks' >&2; exit 1; }
      printf 'fresh\n' > "$TF/pipeline-ci-adoption"
      for cache_file in "$TF/agent-home/state/gh-key-cache/"*.json; do
        [[ -f "$cache_file" ]] || continue
        cache_json="$(tail -n +2 "$cache_file")"
        jq -e 'type == "object" and (.check_runs | type == "array")' <<<"$cache_json" >/dev/null 2>&1 || continue
        sed -i '1s/.*/0/' "$cache_file"
      done
      tick
      grep -q '^merge 779$' "$TF/actions" || { echo 'not ok - replacement PR did not merge after fresh CI' >&2; exit 1; }
      export REQUIRED_PR_CHECKS_FILE="$test_env_root/required-pr-checks.json"
    fi
  done
}
sched_run_case hold_handoff_new_pr_contract

sched_case_hold_handoff_auto_registered_pr() {
  local sha
  sha="$(printf '%040x' 779)"
  new_tick_fixture hold-handoff-auto-registered-pr
  mkdir -p "$TF/agent-home/state"
  command jq -n '{state:"ready-for-agent",scheduler_handoff:{episode:"hold-779",open_pr:779,open_branch:"fix/replacement"}}' > "$TF/agent-home/state/779.json"
  command jq -n '{number:779,title:"resume held work",body:"finish",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
  command jq -n '[{number:779,headRefName:"fix/replacement",title:"replacement",body:"Refs #779",labels:[]}]' > "$TF/handoff-lookup.json"
  command jq -n --arg sha "$sha" '[{number:779,headRefName:"fix/replacement",headRefOid:$sha,isDraft:false,title:"replacement",labels:[],statusCheckRollup:[]}]' > "$TF/pr-census.json"
  echo 'docs/agents/issue-pipeline.md' > "$TF/pr-files"
  command jq '.max_workers=0 | .auto_dispatch_new_prs=true | .issue_intake.enabled=false | .supervisor_arbiter.enabled=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  touch "$TF/pr-files-fail"
  tick
  command jq -e '.units | length==1 and .[0].id=="pr-779" and .[0].stage=="review-pending" and .[0].hold_handoff_waiting==true and .[0].hold_handoff_episode==null' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { cat "$TF/supervisor/autopi/units.json" >&2; tail -n 40 "$TF/supervisor/autopi/scheduler.log" >&2; cat "$TF/tick.out" >&2; echo 'not ok - automatically registered PR bypassed an unreadable handoff classification' >&2; exit 1; }
  ! grep -q 'dispatch mode=.*unit=pr-779' "$TF/supervisor/autopi/scheduler.log" || { echo 'not ok - unclassified handoff was dispatched' >&2; exit 1; }
  rm "$TF/pr-files-fail"
  tick
      command jq -e '.units | length==1 and .[0].issue==779 and .[0].stage=="repair-pending" and .[0].lane=="pr" and .[0].hold_handoff_episode=="hold-779"' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - automatically registered PR did not resume on its classified lane' >&2; exit 1; }
}
sched_run_case hold_handoff_auto_registered_pr

# A clone with work the remote can take: the work moves to a rescued/ ref and the handoff starts from it.
sched_case_hold_handoff_rescued_clone() {
  local clone origin old_sha
  new_tick_fixture hold-handoff-rescued-clone
  clone="$TF/clones/wt-issue-780"; origin="$TF/origin-780.git"
  mkdir -p "$TF/agent-home/state" "$TF/clones"
  command git init -q --bare "$origin"
  command git init -q -b main "$clone"
  command git -C "$clone" config user.name test
  command git -C "$clone" config user.email test@example.invalid
  command git -C "$clone" commit -q --allow-empty -m base
  command git -C "$clone" remote add origin "$origin"
  command git -C "$clone" push -q origin main
  command git -C "$clone" fetch -q origin
  command git -C "$clone" checkout -q -b agent/issue-780
  command git -C "$clone" commit -q --allow-empty -m 'unpublished hand resolution'
  old_sha="$(command git -C "$clone" rev-parse HEAD)"
  touch "$TF/real-clone-git"
  mkdir -p "$TF/bin"; printf '#!/usr/bin/env bash\nexit 0\n' > "$TF/bin/gitleaks"; chmod +x "$TF/bin/gitleaks"
  mkdir -p "$TF/repo/scripts/hooks"; printf '#!/usr/bin/env bash\nexit 0\n' > "$TF/repo/scripts/hooks/pre-push"; chmod +x "$TF/repo/scripts/hooks/pre-push"
  command jq -n '{state:"ready-for-agent",scheduler_handoff:{episode:"hold-780"}}' > "$TF/agent-home/state/780.json"
  command jq -n '{number:780,title:"resume held work",body:"finish",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
  command jq '.max_workers=1 | .implement_cap=0 | .issue_intake.enabled=true | .supervisor_arbiter.enabled=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  command jq -n '{units:[{id:"issue-780",issue:780,branch:"agent/issue-780",lane:"pr",stage:"closed",history:[]}]}' > "$TF/supervisor/autopi/units.json"
  PATH="$TF/bin:$PATH" tick
  command jq -e --arg ref "rescued/agent-issue-780-$old_sha" --arg sha "$old_sha" '.units[0].stage=="implement-pending" and .units[0].hold_handoff_episode=="hold-780" and .units[0].handoff_start_ref==$ref and .units[0].handoff_start_sha==$sha' \
    "$TF/supervisor/autopi/units.json" >/dev/null || { echo 'not ok - the handoff did not start from the rescue ref' >&2; exit 1; }
  [[ "$(command git --git-dir="$origin" rev-parse "refs/heads/rescued/agent-issue-780-$old_sha")" == "$old_sha" ]] \
    || { echo 'not ok - the rescue ref is not on the remote' >&2; exit 1; }
  command jq -e --arg sha "$old_sha" '.scheduler_handoff.start_sha==$sha' "$TF/agent-home/state/780.json" >/dev/null \
    || { echo 'not ok - the rescue ref was not recorded on the issue' >&2; exit 1; }
}
sched_run_case hold_handoff_rescued_clone

# A clone the secret scan refuses is set aside (mode 700) and the same pass resumes the handoff; no stash content reaches a log or the inbox.
sched_case_hold_handoff_scan_refused_clone() {
  local clone origin aside
  new_tick_fixture hold-handoff-scan-refused-clone
  clone="$TF/clones/wt-issue-781"; origin="$TF/origin-781.git"
  mkdir -p "$TF/agent-home/state" "$TF/clones"
  command git init -q --bare "$origin"
  command git init -q -b main "$clone"
  command git -C "$clone" config user.name test
  command git -C "$clone" config user.email test@example.invalid
  printf 'one\n' > "$clone/a.txt"; command git -C "$clone" add a.txt; command git -C "$clone" commit -q -m base
  command git -C "$clone" remote add origin "$origin"
  command git -C "$clone" push -q origin main
  command git -C "$clone" fetch -q origin
  command git -C "$clone" checkout -q -b agent/issue-781
  printf 'key=AKIAFAKEFIXTURE\n' >> "$clone/a.txt"; command git -C "$clone" stash -q
  touch "$TF/real-clone-git"
  mkdir -p "$TF/bin"; printf '#!/usr/bin/env bash\n[[ "${1:-}" == stdin ]] || exit 2\ngrep -qF "AKIAFAKEFIXTURE" && exit 3\nexit 0\n' > "$TF/bin/gitleaks"; chmod +x "$TF/bin/gitleaks"
  mkdir -p "$TF/repo/scripts/hooks"; printf '#!/usr/bin/env bash\nexit 0\n' > "$TF/repo/scripts/hooks/pre-push"; chmod +x "$TF/repo/scripts/hooks/pre-push"
  command jq -n '{state:"ready-for-agent",scheduler_handoff:{episode:"hold-781"}}' > "$TF/agent-home/state/781.json"
  command jq -n '{number:781,title:"resume held work",body:"finish",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
  command jq '.max_workers=1 | .implement_cap=0 | .issue_intake.enabled=true | .supervisor_arbiter.enabled=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  command jq -n '{units:[{id:"issue-781",issue:781,branch:"agent/issue-781",lane:"pr",stage:"closed",history:[]}]}' > "$TF/supervisor/autopi/units.json"
  PATH="$TF/bin:$PATH" tick
  command jq -e '.units[0].stage=="implement-pending" and .units[0].hold_handoff_episode=="hold-781"' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - the handoff stayed blocked by a clone the secret scan refused' >&2; exit 1; }
  [[ ! -e "$clone" ]] || { echo 'not ok - the refused clone stayed in place' >&2; exit 1; }
  aside=("$TF"/clones/wt-issue-781.preserved-*)
  [[ ${#aside[@]} == 1 && -d "${aside[0]}" && "$(stat -c %a "${aside[0]}")" == 700 ]] || { echo 'not ok - the refused clone is not one mode-700 preserved dir' >&2; exit 1; }
  grep -Fq "handoff-preserved-clone-aside unit=issue-781 path=${aside[0]}" "$TF/agent-home/supervisor-inbox" \
    || { echo 'not ok - the supervisor inbox does not name the preserved path' >&2; exit 1; }
  ! grep -rqF 'AKIAFAKEFIXTURE' "$TF/agent-home/supervisor-inbox" "$TF/supervisor/autopi/scheduler.log" "$TF/tick.out" \
    || { echo 'not ok - stash content reached a log or the inbox' >&2; exit 1; }
}
sched_run_case hold_handoff_scan_refused_clone

sched_case_hold_handoff_preserved_clone() {
  local clone owner base_sha old_sha handoff_sha today i
  new_tick_fixture hold-handoff-preserved-clone
  clone="$TF/clones/wt-issue-779"
  owner="$TF/hand-779"
  mkdir -p "$TF/agent-home/state" "$TF/clones"
  command git init -q -b main "$clone"
  command git -C "$clone" config user.name test
  command git -C "$clone" config user.email test@example.invalid
  command git -C "$clone" commit -q --allow-empty -m base
  base_sha="$(command git -C "$clone" rev-parse HEAD)"
  command git -C "$clone" update-ref refs/remotes/origin/main "$base_sha"
  command git -C "$clone" checkout -q -b agent/issue-779
  printf 'unpublished prior work\n' > "$clone/prior.txt"
  command git -C "$clone" add prior.txt
  command git -C "$clone" commit -q -m 'unpublished prior work'
  old_sha="$(command git -C "$clone" rev-parse HEAD)"
  command git -C "$clone" worktree add -q -b hand/issue-779 "$owner" "$base_sha"
  printf 'new owner work\n' > "$owner/handoff.txt"
  command git -C "$owner" add handoff.txt
  command git -C "$owner" commit -q -m 'new handoff work'
  handoff_sha="$(command git -C "$owner" rev-parse HEAD)"
  touch "$TF/real-clone-git"
  command jq -n --arg path "$owner" --arg sha "$handoff_sha" '{state:"ready-for-agent",scheduler_handoff:{episode:"hold-779",worktree:$path,worktree_sha:$sha,worktree_dirty:false}}' > "$TF/agent-home/state/779.json"
  command jq -n '{number:779,title:"resume held work",body:"finish",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
  command jq '.max_workers=1 | .implement_cap=1 | .issue_intake.enabled=true | .supervisor_arbiter.enabled=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  command jq -n '{units:[{id:"issue-779",issue:779,branch:"agent/issue-779",lane:"pr",stage:"closed",history:[]}]}' > "$TF/supervisor/autopi/units.json"
  mkdir -p "$TF/agent-home/night" "$TF/agent-home/logs"
  today="$(date -u +%Y-%m-%d)"
  command jq -n --arg day "$today" '{date:$day,demoted_classes:["handoff-preserved-clone"]}' > "$TF/agent-home/night/supervisor-alert-policy.json"
  for i in $(seq 1 21); do printf '%sT00:00:00Z\thandoff-preserved-clone\tfixture\n' "$today"; done > "$TF/agent-home/logs/supervisor-wakes.log"
  tick
  command jq -e '.units[0].stage=="closed" and .units[0].hold_handoff_waiting==true and .units[0].hold_handoff_episode==null' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - handoff reused the unit with an unpublished clone' >&2; exit 1; }
  [[ "$(command git -C "$clone" rev-parse HEAD)" == "$old_sha" && "$(command git -C "$clone" show "$old_sha:prior.txt")" == 'unpublished prior work' ]] \
    || { echo 'not ok - terminal cleanup lost the unpublished prior commit' >&2; exit 1; }
  grep -Fq 'handoff-preserved-clone issue=#779' "$TF/agent-home/supervisor-inbox" \
    || { echo 'not ok - preserved clone did not reach the supervisor' >&2; exit 1; }
  ! grep -q 'dispatch mode=.*unit=issue-779' "$TF/supervisor/autopi/scheduler.log" \
    || { echo 'not ok - handoff dispatched before preserving the old clone' >&2; exit 1; }
  tick
  [[ "$(grep -c 'handoff-preserved-clone issue=#779' "$TF/agent-home/supervisor-inbox")" == 1 ]] \
    || { echo 'not ok - preserved clone sent duplicate supervisor events' >&2; exit 1; }
  command jq '.scheduler_handoff.episode="hold-779-second"' "$TF/agent-home/state/779.json" > "$TF/state.tmp"; mv "$TF/state.tmp" "$TF/agent-home/state/779.json"
  tick
  [[ "$(grep -c 'handoff-preserved-clone issue=#779' "$TF/agent-home/supervisor-inbox")" == 2 ]] \
    || { echo 'not ok - a new preserved-clone episode was hidden from the supervisor' >&2; exit 1; }
  command git -C "$clone" update-ref refs/remotes/origin/agent/issue-779 "$old_sha"
  command jq '.implement_cap=0' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  tick
  command jq -e '.units[0].stage=="implement-pending" and .units[0].hold_handoff_episode=="hold-779-second"' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - handoff stayed blocked after the prior commit was preserved' >&2; exit 1; }
}
sched_run_case hold_handoff_preserved_clone

sched_case_hold_handoff_multiple_clones() {
  local id clone base_sha old_sha pr_sha
  new_tick_fixture hold-handoff-multiple-clones
  mkdir -p "$TF/agent-home/state" "$TF/clones"
  for id in issue-779 pr-779; do
    clone="$TF/clones/wt-$id"
    command git init -q -b main "$clone"
    command git -C "$clone" config user.name test
    command git -C "$clone" config user.email test@example.invalid
    command git -C "$clone" commit -q --allow-empty -m base
    base_sha="$(command git -C "$clone" rev-parse HEAD)"
    command git -C "$clone" update-ref refs/remotes/origin/main "$base_sha"
    command git -C "$clone" checkout -q -b "work/$id"
    printf '%s\n' "$id unpublished work" > "$clone/work.txt"
    command git -C "$clone" add work.txt
    command git -C "$clone" commit -q -m "unpublished $id"
  done
  old_sha="$(command git -C "$TF/clones/wt-issue-779" rev-parse HEAD)"
  pr_sha="$(command git -C "$TF/clones/wt-pr-779" rev-parse HEAD)"
  touch "$TF/real-clone-git"
  command jq -n '{state:"ready-for-agent",scheduler_handoff:{episode:"hold-779",open_pr:779,open_branch:"fix/replacement"}}' > "$TF/agent-home/state/779.json"
  command jq -n '{number:779,title:"resume held work",body:"finish",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
  command jq -n '[{number:779,headRefName:"fix/replacement",title:"replacement",body:"Refs #779",labels:[]}]' > "$TF/handoff-lookup.json"
  command jq '.max_workers=0 | .implement_cap=0 | .issue_intake.enabled=true | .supervisor_arbiter.enabled=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  command jq -n '{units:[{id:"issue-779",issue:779,branch:"agent/issue-779",lane:"pr",stage:"closed",history:[]},{id:"pr-779",pr:779,branch:"fix/replacement",lane:"pr",stage:"supervisor-review",history:[]}]}' > "$TF/supervisor/autopi/units.json"
  tick
  command jq -e '.units[0].stage=="closed" and .units[1].stage=="supervisor-review" and all(.units[]; .hold_handoff_waiting==true and .hold_handoff_episode==null)' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - multiple unfinished clones did not hold the handoff' >&2; exit 1; }
  [[ "$(command git -C "$TF/clones/wt-issue-779" rev-parse HEAD)" == "$old_sha" && "$(command git -C "$TF/clones/wt-pr-779" rev-parse HEAD)" == "$pr_sha" ]] \
    || { echo 'not ok - handoff changed an unfinished related clone' >&2; exit 1; }
  grep -Fq 'unit=issue-779 ' "$TF/agent-home/supervisor-inbox" && grep -Fq 'unit=pr-779 ' "$TF/agent-home/supervisor-inbox" \
    || { echo 'not ok - supervisor was not notified about both unfinished clones' >&2; exit 1; }
  tick
  [[ "$(grep -c 'handoff-preserved-clone issue=#779' "$TF/agent-home/supervisor-inbox")" == 2 ]] \
    || { echo 'not ok - related clone events were repeated or collapsed together' >&2; exit 1; }
  command git -C "$TF/clones/wt-pr-779" update-ref refs/remotes/origin/work/pr-779 "$pr_sha"
  tick
  command jq -e '.units[0].stage=="closed" and .units[1].stage=="supervisor-review" and all(.units[]; .hold_handoff_waiting==true)' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - handoff ignored the remaining unfinished clone' >&2; exit 1; }
  command git -C "$TF/clones/wt-issue-779" update-ref refs/remotes/origin/work/issue-779 "$old_sha"
  tick
  command jq -e '.units[0].stage=="parked" and .units[1].stage=="repair-pending" and .units[1].pr==779 and .units[1].hold_handoff_episode=="hold-779"' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - handoff did not resume after both clones were preserved' >&2; exit 1; }
}
sched_run_case hold_handoff_multiple_clones

sched_case_hold_handoff_open_pr() (
  local existing census
  for existing in no yes outside-census stale; do
    new_tick_fixture "hold-handoff-open-pr-$existing"
    mkdir -p "$TF/agent-home/state"
    command jq -n '{state:"ready-for-agent",scheduler_handoff:{episode:"hold-779",open_pr:779,open_branch:"agent/issue-779"}}' > "$TF/agent-home/state/779.json"
    command jq -n '{number:779,title:"handoff with open PR",body:"fix prior finding",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
    if [[ "$existing" == yes ]]; then
      command jq -n '{units:[{id:"pr-779",pr:779,branch:"agent/issue-779",lane:"pr",stage:"supervisor-review",history:[]}]}' > "$TF/supervisor/autopi/units.json"
    elif [[ "$existing" == stale ]]; then
      command jq -n '{units:[{id:"issue-779",issue:779,pr:778,branch:"agent/old",lane:"pr",stage:"ready-to-merge",history:[]}]}' > "$TF/supervisor/autopi/units.json"
    fi
    if [[ "$existing" == outside-census ]]; then
      command jq -n '[]' > "$TF/handoff-lookup.json"
      command jq -n '[{number:779,headRefName:"agent/issue-779",title:"handoff with open PR",body:"Refs #779"}]' \
        > "$TF/handoff-pr-view.json"
      command jq -n '[]' > "$TF/pr-census.json"
      census="$(tick_gh pr list --state open --json number,headRefOid,headRefName,baseRefName,isDraft)"
      command jq -e 'all(.[]; .number != 779)' <<<"$census" >/dev/null \
        || { echo 'not ok - PR #779 entered the outside-census tick before fallback' >&2; exit 1; }
    else
      command jq -n '[{number:779,headRefName:"agent/issue-779",title:"handoff with open PR",body:"Refs #779"}]' \
        > "$TF/handoff-lookup.json"
    fi
    command jq '.max_workers=1 | .implement_cap=0 | .issue_intake.enabled=true | .supervisor_arbiter.enabled=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
    tick
    command jq -e '(.units|length)==1 and .units[0].issue==779 and .units[0].pr==779 and .units[0].branch=="agent/issue-779" and .units[0].stage=="repair-pending" and (.units[0].repair_hint|contains("issue comments"))' \
      "$TF/supervisor/autopi/units.json" >/dev/null || { echo "not ok - open PR handoff ($existing existing unit) was not routed to repair" >&2; exit 1; }
    if [[ "$existing" == outside-census ]]; then
      rm "$TF/handoff-lookup.json" "$TF/handoff-pr-view.json" "$TF/pr-census.json"
    fi
  done
)
sched_run_case hold_handoff_open_pr

sched_case_hold_handoff_saturation_and_ownership() {
  new_tick_fixture hold-handoff-saturation
  mkdir -p "$TF/agent-home/state"
  command jq -n '{state:"ready-for-agent",scheduler_handoff:{episode:"hold-779",open_pr:779,open_branch:"agent/issue-779"}}' > "$TF/agent-home/state/779.json"
  command jq -n '{number:779,title:"handoff with open PR",body:"finish",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
  command jq '.max_workers=1 | .implement_cap=0 | .auto_merge=true | .issue_intake.enabled=true | .issue_intake.max_ready=1 | .supervisor_arbiter.enabled=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  command jq -n '{units:[
    {id:"issue-779",issue:779,pr:778,branch:"agent/old",lane:"pr",stage:"ready-to-merge",approved_sha:"000000000000000000000000000000000000030a",history:[]},
    {id:"pr-779",pr:779,branch:"agent/issue-779",lane:"pr",stage:"review",history:[]}]}' > "$TF/supervisor/autopi/units.json"
  command jq -n '{workers:[{pid:99999998,unit:"pr-779",type:"review",harvested:false}]}' > "$TF/supervisor/autopi/workers.json"
  touch "$TF/worker-alive"
  tick
  command jq -e 'all(.units[]; .hold_handoff_waiting==true) and .units[0].stage=="ready-to-merge" and .units[1].stage=="review"' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - handoff did not wait for the other live unit at saturation' >&2; exit 1; }
  ! grep -q '^merge ' "$TF/actions" || { echo 'not ok - old approval merged before the handoff' >&2; exit 1; }
  rm "$TF/worker-alive"
  command jq '.workers[0].harvested=true' "$TF/supervisor/autopi/workers.json" > "$TF/workers.tmp"; mv "$TF/workers.tmp" "$TF/supervisor/autopi/workers.json"
  command jq '.units[1].stage="ready-to-merge"' "$TF/supervisor/autopi/units.json" > "$TF/units.tmp"; mv "$TF/units.tmp" "$TF/supervisor/autopi/units.json"
  tick
  command jq -e '.units[0].stage=="parked" and .units[1].stage=="repair-pending" and .units[1].pr==779 and .units[1].issue==779' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - handoff did not reconcile the duplicate units' >&2; exit 1; }
  ! grep -q '^merge ' "$TF/actions" || { echo 'not ok - old approval merged at a full ready queue' >&2; exit 1; }

  new_tick_fixture hold-handoff-self-check
  mkdir -p "$TF/agent-home/state"
  command jq -n '{state:"ready-for-agent",scheduler_handoff:{episode:"hold-779",open_pr:779,open_branch:"agent/issue-779"}}' > "$TF/agent-home/state/779.json"
  command jq -n '{number:779,title:"self check",body:"finish",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
  command jq '.max_workers=2 | .implement_cap=0 | .issue_intake.enabled=true | .supervisor_arbiter.enabled=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  command jq -n --argjson pid "$$" --arg out "$TF/self-check" '{units:[{id:"issue-779",issue:779,pr:779,branch:"agent/issue-779",lane:"pr",stage:"review-pending",history:[],self_check_pid:$pid,self_check_output:$out,self_fix_pending:true}]}' > "$TF/supervisor/autopi/units.json"
  tick
  command jq -e '.units[0].hold_handoff_waiting==true and .units[0].stage=="review-pending" and .units[0].self_check_pid!=null' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - handoff raced the running self-check' >&2; exit 1; }
  command jq 'del(.units[0].self_check_pid)' "$TF/supervisor/autopi/units.json" > "$TF/units.tmp"; mv "$TF/units.tmp" "$TF/supervisor/autopi/units.json"
  tick
  command jq -e '.units[0].stage=="repair-pending" and (.units[0].self_fix_pending // false)==false' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - finished self-check did not release the handoff to repair' >&2; exit 1; }

  new_tick_fixture hold-handoff-precheck-disabled
  mkdir -p "$TF/agent-home/state"
  command jq -n '{state:"ready-for-agent",scheduler_handoff:{episode:"hold-779",open_pr:779,open_branch:"agent/issue-779"}}' > "$TF/agent-home/state/779.json"
  command jq -n '{number:779,title:"precheck",body:"finish",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
  command jq '.max_workers=1 | .implement_cap=0 | .precheck=false | .supervisor_arbiter.enabled=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  command jq -n '{units:[{id:"issue-779",issue:779,pr:779,branch:"agent/issue-779",lane:"pr",stage:"ready-to-merge",history:[],precheck_pid:99999998,precheck_head:"000000000000000000000000000000000000030b"}]}' > "$TF/supervisor/autopi/units.json"
  printf 'PRECHECK: PASS\n' > "$TF/supervisor/precheck-issue-779.out"
  tick
  command jq -e '.units[0].precheck_pid==null and .units[0].stage=="repair-pending" and any(.units[0].history[]; .stage=="precheck")' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - disabled precheck stranded a completed handoff' >&2; exit 1; }
}
sched_run_case hold_handoff_saturation_and_ownership

sched_case_hold_handoff_github_changed() {
  local mode
  for mode in closed held; do
    new_tick_fixture "hold-handoff-github-$mode"
    mkdir -p "$TF/agent-home/state"
    command jq -n '{state:"ready-for-agent",scheduler_handoff:{episode:"hold-779",open_pr:779,open_branch:"agent/issue-779"}}' > "$TF/agent-home/state/779.json"
    command jq -n --arg mode "$mode" '{number:779,title:"changed after handoff",body:"finish",state:(if $mode=="closed" then "CLOSED" else "OPEN" end),labels:([{name:"ready-for-agent"}] + (if $mode=="held" then [{name:"on-hold"}] else [] end))}' > "$TF/intake-issue.json"
    command jq '.max_workers=2 | .auto_merge=true | .issue_intake.enabled=true | .supervisor_arbiter.enabled=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
    command jq -n '{units:[{id:"issue-779",issue:779,pr:779,branch:"agent/issue-779",lane:"pr",stage:"ready-to-merge",history:[]}]}' > "$TF/supervisor/autopi/units.json"
    tick
    command jq -e '.units[0].hold_handoff_waiting==true and .units[0].stage=="ready-to-merge"' "$TF/supervisor/autopi/units.json" >/dev/null \
      || { echo "not ok - $mode issue was resumed despite its current GitHub state" >&2; exit 1; }
    ! grep -q '^merge ' "$TF/actions" || { echo "not ok - $mode issue merged an old approval" >&2; exit 1; }
  done
}
sched_run_case hold_handoff_github_changed

sched_case_hold_handoff_pr_lookup_failure() {
  local mode branch
  for mode in standard nonstandard partial unavailable; do
  new_tick_fixture "hold-handoff-pr-lookup-$mode"
  mkdir -p "$TF/agent-home/state"
  command jq -n '{state:"ready-for-agent",scheduler_handoff:{episode:"hold-779"}}' > "$TF/agent-home/state/779.json"
  command jq -n '{number:779,title:"handoff",body:"finish",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
  command jq '.max_workers=1 | .implement_cap=0 | .auto_merge=true | .issue_intake.enabled=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  branch=agent/issue-779; [[ "$mode" == standard ]] || branch=fix/other
  command jq -n --arg branch "$branch" --arg sha "$(printf '%040x' 779)" '{units:[{id:"pr-779",pr:779,branch:$branch,lane:"pr",stage:"ready-to-merge",approved_sha:$sha,history:[]}]}' > "$TF/supervisor/autopi/units.json"
  if [[ "$mode" == partial ]]; then
    command jq '.units += [{id:"pr-901",pr:901,branch:"fix/unreadable",lane:"pr",stage:"ready-to-merge",history:[]},{id:"pr-902",pr:902,stage:"closed",history:[]}]' "$TF/supervisor/autopi/units.json" > "$TF/units.tmp"; mv "$TF/units.tmp" "$TF/supervisor/autopi/units.json"
  fi
  touch "$TF/handoff-lookup-fail"
  if [[ "$mode" == nonstandard || "$mode" == partial ]]; then
    command jq -n '[{number:779,headRefName:"fix/other",title:"existing",body:"Fixes #779"}]' > "$TF/handoff-lookup.json"
  fi
  tick
  command jq -e '.units[0].hold_handoff_waiting==true' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - failed PR lookup left the previous approval runnable' >&2; exit 1; }
  if [[ "$mode" == partial ]]; then
    command jq -e '.units[1].hold_handoff_lookup_pending==true and .units[1].hold_handoff_waiting==true' "$TF/supervisor/autopi/units.json" >/dev/null \
      || { echo 'not ok - unreadable PR was not held during partial lookup' >&2; exit 1; }
    ! grep -Eq 'repos/\{owner\}/\{repo\}/pulls/902( |$)' "$TF/calls" \
      || { echo 'not ok - fallback queried a closed historical PR' >&2; exit 1; }
  fi
  if [[ "$mode" == nonstandard || "$mode" == partial ]]; then
    if [[ "$mode" == partial ]]; then
      command jq -n '[{number:779,headRefName:"fix/other",title:"existing",body:"Fixes #779"},{number:901,headRefName:"fix/unreadable",body:"Fixes #901"}]' > "$TF/handoff-lookup.json"
    fi
    rm "$TF/handoff-lookup-fail"
    tick
    command jq -e '.units[0].issue==779 and .units[0].stage=="repair-pending" and .units[0].approved_sha==null' "$TF/supervisor/autopi/units.json" >/dev/null \
      || { echo "not ok - resolved PR lookup ($mode) did not release the handoff" >&2; command jq -c '.units' "$TF/supervisor/autopi/units.json" >&2; exit 1; }
    if [[ "$mode" == partial ]]; then
      command jq -e '(.units[1].hold_handoff_waiting // false)==false' "$TF/supervisor/autopi/units.json" >/dev/null \
        || { echo 'not ok - resolved PR lookup left an unrelated PR frozen' >&2; exit 1; }
    fi
  fi
  ! grep -q '^merge ' "$TF/actions" || { echo 'not ok - PR lookup failure released a stale merge' >&2; exit 1; }
  done
}
sched_run_case hold_handoff_pr_lookup_failure

sched_case_hold_handoff_hotfix_pr() {
  local mode sha
  sha="$(printf '%040x' 779)"
  for mode in census census-priority recorded recorded-priority recorded-census-large recorded-large unit review priority ready ready-priority unreadable unreadable-priority blocker-hotfix blocker-unreadable blocker-partial; do
    new_tick_fixture "hold-handoff-hotfix-$mode"
    mkdir -p "$TF/agent-home/state"
    command jq -n --arg mode "$mode" '{state:"ready-for-agent",scheduler_handoff:({episode:"hold-779"} + (if ($mode | startswith("recorded")) or ($mode | startswith("unreadable")) or $mode=="blocker-unreadable" then {open_pr:779,open_branch:"agent/issue-779"} else {} end))}' > "$TF/agent-home/state/779.json"
    command jq -n '{number:779,title:"handoff",body:"finish",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
    command jq '.max_workers=2 | .implement_cap=1 | .auto_merge=true | .auto_dispatch_new_prs=true | .issue_intake.enabled=true | .supervisor_arbiter.enabled=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
    command jq -n --arg sha "$sha" '[{number:779,headRefName:"agent/issue-779",headRefOid:$sha,isDraft:false,title:"hotfix",labels:[{name:"hotfix"},{name:"agent/ci-gated"}],statusCheckRollup:[]}]' > "$TF/pr-census.json"
    case "$mode" in
      census|census-priority|blocker-hotfix) command jq -n '[{number:779,headRefName:"agent/issue-779",title:"hotfix",body:"Refs #779",labels:[{name:"hotfix"}]}]' > "$TF/handoff-lookup.json" ;;
      recorded|recorded-priority) echo '[]' > "$TF/handoff-lookup.json"; command jq -n '[{number:779,headRefName:"agent/issue-779",title:"hotfix",body:"",labels:[{name:"hotfix"}]}]' > "$TF/handoff-pr-view.json" ;;
      recorded-census-large) command jq -n '[{number:779,headRefName:"agent/issue-779",title:"hotfix",body:("Refs #779\n" + ("字" * 50000)),labels:[{name:"hotfix"}]}]' > "$TF/handoff-lookup.json" ;;
      recorded-large) echo '[]' > "$TF/handoff-lookup.json"; command jq -n '[{number:779,headRefName:"agent/issue-779",title:"hotfix",body:("Refs #779\n" + ("字" * 50000)),labels:[{name:"hotfix"}]}]' > "$TF/handoff-pr-view.json" ;;
      unit) command jq -n '[{number:779,headRefName:"fix/hotfix",title:"hotfix",body:"",labels:[{name:"hotfix"}]}]' > "$TF/handoff-lookup.json" ;;
      review|priority|ready|ready-priority) command jq -n '[{number:779,headRefName:"agent/issue-779",title:"hotfix",body:"Refs #779",labels:[{name:"hotfix"}]}]' > "$TF/handoff-lookup.json" ;;
      unreadable|unreadable-priority|blocker-unreadable) echo '[]' > "$TF/handoff-lookup.json"; command jq -n '[{number:779,headRefName:"agent/issue-779",title:"hotfix",body:"",labels:null}]' > "$TF/handoff-pr-view.json" ;;
      blocker-partial) touch "$TF/handoff-lookup-fail"; command jq -n '[{number:779,headRefName:"agent/issue-779",title:"hotfix",body:"Refs #779",labels:[{name:"hotfix"}]}]' > "$TF/handoff-pr-view.json" ;;
    esac
    if [[ "$mode" == unit || "$mode" == review || "$mode" == priority || "$mode" == ready || "$mode" == ready-priority || "$mode" == unreadable ]]; then
      local fixture_branch="agent/issue-779"
      [[ "$mode" != unit ]] || fixture_branch="fix/hotfix"
      command jq --arg branch "$fixture_branch" '.[0].headRefName=$branch' "$TF/pr-census.json" > "$TF/census.tmp"; mv "$TF/census.tmp" "$TF/pr-census.json"
      command jq -n --arg branch "$fixture_branch" --arg mode "$mode" --arg sha "$sha" '{units:[{id:"issue-779",issue:779,pr:779,branch:$branch,lane:"pr",stage:(if $mode=="ready" or $mode=="ready-priority" then "ready-to-merge" elif $mode=="review" then "review" elif $mode=="priority" then "review-pending" else "repair-pending" end),approved_sha:$sha,ci_priority:($mode=="ready-priority"),history:[]}]}' > "$TF/supervisor/autopi/units.json"
      if [[ "$mode" == review ]]; then
        touch "$TF/worker-alive"
        command jq -n '{workers:[{pid:99999998,unit:"issue-779",type:"review",harvested:false}]}' > "$TF/supervisor/autopi/workers.json"
      fi
    fi
    command jq -n --arg sha "$sha" --arg branch "${fixture_branch:-agent/issue-779}" '[{databaseId:9902,status:"queued",event:"pull_request",headBranch:$branch,headSha:$sha,workflowName:"CI"}]' > "$TF/queued-pr-runs.json"
    if [[ "$mode" == priority || "$mode" == census-priority || "$mode" == recorded-priority || "$mode" == unreadable-priority ]]; then
      command jq '.units += [{id:"priority",pr:9903,branch:"fix/priority",lane:"pr",stage:"ready-to-merge",hotpatch:true,history:[]}]' "$TF/supervisor/autopi/units.json" > "$TF/units.tmp"; mv "$TF/units.tmp" "$TF/supervisor/autopi/units.json"
      command jq '. += [{databaseId:9903,status:"queued",event:"pull_request",headBranch:"fix/priority",headSha:"0000000000000000000000000000000000000001",workflowName:"CI"}]' "$TF/queued-pr-runs.json" > "$TF/runs.tmp"; mv "$TF/runs.tmp" "$TF/queued-pr-runs.json"
      command jq '.auto_merge=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
    fi
    if [[ "$mode" == blocker-hotfix || "$mode" == blocker-unreadable || "$mode" == blocker-partial ]]; then
      printf '%s\n' '{"blockers":[779]}' > "$TF/supervisor/autopi/release-blockers.json"
    fi
    mkdir -p "$TF/repo/engine/night"
    printf '#!/usr/bin/env bash\nprintf "cancel-run %%s\\n" "$2" >> "$TF/actions"\n' > "$TF/repo/engine/night/main-ci-recovery.sh"
    tick
    if [[ "$mode" == unit || "$mode" == review || "$mode" == priority || "$mode" == ready || "$mode" == ready-priority || "$mode" == unreadable ]]; then
      command jq -e --arg mode "$mode" '.units[0].hold_handoff_waiting==true and .units[0].stage==(if $mode=="ready" or $mode=="ready-priority" then "ready-to-merge" elif $mode=="review" then "review" elif $mode=="priority" then "review-pending" else "repair-pending" end) and .units[0].hold_handoff_episode==null' "$TF/supervisor/autopi/units.json" >/dev/null \
        || { echo "not ok - $mode hotfix handoff was not held" >&2; exit 1; }
    elif [[ "$mode" == *-priority ]]; then
      command jq -e '(.units | length)==1 and .units[0].id=="priority"' "$TF/supervisor/autopi/units.json" >/dev/null \
        || { echo "not ok - $mode hotfix handoff created a unit" >&2; exit 1; }
    else
      command jq -e '(.units | length)==0' "$TF/supervisor/autopi/units.json" >/dev/null \
        || { echo "not ok - $mode hotfix handoff created a unit" >&2; exit 1; }
    fi
    ! grep -Eq '^gh pr (ready|edit|merge|close) |^gh run cancel ' "$TF/calls" \
      || { echo "not ok - $mode hotfix PR was modified" >&2; exit 1; }
    grep -q '^gh api -i .*actions/runs?status=queued&per_page=100' "$TF/calls" \
      || { echo "not ok - $mode did not inspect the queued hotfix run" >&2; exit 1; }
    ! grep -q '^cancel-run ' "$TF/actions" \
      || { echo "not ok - $mode hotfix run was cancelled" >&2; exit 1; }
    ! grep -q 'dispatch mode=.*unit=.*779' "$TF/supervisor/autopi/scheduler.log" \
      || { echo "not ok - $mode hotfix handoff dispatched a worker" >&2; exit 1; }
    if [[ "$mode" == census || "$mode" == blocker-hotfix || "$mode" == recorded-census-large || "$mode" == recorded-large ]]; then
      local lookup_fixture="$TF/handoff-lookup.json"
      [[ "$mode" != recorded-large ]] || lookup_fixture="$TF/handoff-pr-view.json"
      command jq '.[0].labels=[]' "$lookup_fixture" > "$TF/lookup.tmp"; mv "$TF/lookup.tmp" "$lookup_fixture"
      command jq '.[0].labels=[{name:"agent/ci-gated"}]' "$TF/pr-census.json" > "$TF/census.tmp"; mv "$TF/census.tmp" "$TF/pr-census.json"
      command jq '.implement_cap=0' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
      rm -f "$TF/supervisor/autopi/.tick-prs-census.json"
      tick
      command jq -e '.units[0].issue==779 and .units[0].pr==779 and .units[0].stage=="repair-pending" and .units[0].hold_handoff_episode=="hold-779"' "$TF/supervisor/autopi/units.json" >/dev/null \
        || { echo 'not ok - handoff did not resume after the hotfix label was removed' >&2; exit 1; }
    fi
  done
}
sched_run_case hold_handoff_hotfix_pr

sched_case_hold_handoff_orphan_pr_lookup_failure() {
  new_tick_fixture hold-handoff-orphan-pr-lookup
  mkdir -p "$TF/agent-home/state"
  command jq -n '{state:"ready-for-agent",scheduler_handoff:{episode:"hold-779"}}' > "$TF/agent-home/state/779.json"
  command jq -n '{number:779,title:"handoff",body:"finish",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
  command jq '.max_workers=1 | .implement_cap=0 | .issue_intake.enabled=false | .supervisor_arbiter.enabled=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  command jq -n '{units:[{id:"issue-779",issue:779,lane:"pr",stage:"parked",history:[]}]}' > "$TF/supervisor/autopi/units.json"
  touch "$TF/handoff-lookup-fail"
  tick
  command jq -e '.units[0].stage=="parked" and .units[0].hold_handoff_waiting==true' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - incomplete census dispatched a handoff before discovering an orphan PR' >&2; exit 1; }
  command jq -n '[{number:779,headRefName:"fix/orphan",title:"existing",body:"Fixes #779"}]' > "$TF/handoff-lookup.json"
  rm "$TF/handoff-lookup-fail"
  tick
  command jq -e '.units[0].stage=="repair-pending" and .units[0].pr==779 and .units[0].branch=="fix/orphan"' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - recovered census did not select the orphan PR' >&2; exit 1; }
}
sched_run_case hold_handoff_orphan_pr_lookup_failure

sched_case_hold_handoff_pr_appeared() {
  new_tick_fixture hold-handoff-pr-appeared
  mkdir -p "$TF/agent-home/state"
  command jq -n --arg sha "$(printf '%040x' 779)" '{state:"ready-for-agent",scheduler_handoff:{episode:"hold-779",start_ref:"rescued/issue-779-work",start_sha:$sha}}' > "$TF/agent-home/state/779.json"
  command jq -n '{number:779,title:"PR appeared",body:"finish",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
  command jq '.max_workers=2 | .implement_cap=0 | .issue_intake.enabled=true | .supervisor_arbiter.enabled=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  command jq -n '{units:[{id:"issue-779",issue:779,pr:779,branch:"agent/issue-779",lane:"pr",stage:"ready-to-merge",history:[]}]}' > "$TF/supervisor/autopi/units.json"
  tick
  command jq -e '.units[0].stage=="repair-pending" and .units[0].pr==779 and .units[0].handoff_start_ref=="rescued/issue-779-work"' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - PR appearing after the handoff lost the rescued ref' >&2; exit 1; }
}
sched_run_case hold_handoff_pr_appeared

sched_case_hold_handoff_nonstandard_pr() {
  new_tick_fixture hold-handoff-nonstandard-pr
  mkdir -p "$TF/agent-home/state"
  command jq -n '{state:"ready-for-agent",scheduler_handoff:{episode:"hold-779"}}' > "$TF/agent-home/state/779.json"
  command jq -n '{number:779,title:"handoff",body:"finish",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
  command jq -n '[{number:779,headRefName:"fix/existing-work",title:"Existing work",body:"Refs #779"}]' > "$TF/handoff-lookup.json"
  command jq '.max_workers=1 | .implement_cap=0 | .auto_merge=true | .issue_intake.enabled=false | .supervisor_arbiter.enabled=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  command jq -n '{units:[{id:"pr-779",pr:779,branch:"fix/existing-work",lane:"pr",stage:"ready-to-merge",history:[]}]}' > "$TF/supervisor/autopi/units.json"
  tick
  command jq -e '.units[0].issue==779 and .units[0].pr==779 and .units[0].branch=="fix/existing-work" and .units[0].stage=="repair-pending"' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - nonstandard PR was not associated with the handoff' >&2; exit 1; }
  ! grep -q '^merge ' "$TF/actions" || { echo 'not ok - nonstandard PR merged before its handoff' >&2; exit 1; }
}
sched_run_case hold_handoff_nonstandard_pr

sched_case_hold_handoff_after_consumption() {
  new_tick_fixture hold-handoff-after-consumption
  mkdir -p "$TF/agent-home/state"
  command jq -n '{state:"ready-for-agent",scheduler_handoff:{episode:"hold-779"}}' > "$TF/agent-home/state/779.json"
  command jq -n '{number:779,title:"handoff",body:"finish",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
  command jq -n '[{number:779,headRefName:"fix/late-pr",title:"Late PR",body:"Refs #779"}]' > "$TF/handoff-lookup.json"
  command jq -n --arg sha "$(printf '%040x' 779)" '[{number:779,headRefOid:$sha,headRefName:"fix/late-pr",title:"Late PR",isDraft:false,labels:[],statusCheckRollup:[]}]' > "$TF/pr-census.json"
  command jq '.max_workers=2 | .auto_dispatch_new_prs=true | .auto_merge=true | .issue_intake.enabled=true | .supervisor_arbiter.enabled=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  command jq -n '{units:[{id:"issue-779",issue:779,lane:"pr",stage:"implement",hold_handoff_episode:"hold-779",history:[]}]}' > "$TF/supervisor/autopi/units.json"
  command jq -n '{workers:[{pid:99999998,unit:"issue-779",type:"implement",harvested:false}]}' > "$TF/supervisor/autopi/workers.json"
  touch "$TF/worker-alive"
  tick
  command jq -e '(.units|length)==2 and all(.units[]; .hold_handoff_waiting==true) and .units[1].stage=="review-pending"' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - late PR started a second chain after handoff consumption' >&2; exit 1; }
  command jq -e '([.workers[] | select(.harvested!=true)] | length)==1' "$TF/supervisor/autopi/workers.json" >/dev/null \
    || { echo 'not ok - late PR dispatched a second worker' >&2; exit 1; }
}
sched_run_case hold_handoff_after_consumption

sched_case_hold_handoff_pr_ambiguity() {
  local mode
  for mode in unrelated ambiguous explicit multiple-issues; do
    new_tick_fixture "hold-handoff-pr-$mode"
    mkdir -p "$TF/agent-home/state"
    command jq -n '{state:"ready-for-agent",scheduler_handoff:{episode:"hold-779"}}' > "$TF/agent-home/state/779.json"
    if [[ "$mode" == explicit ]]; then
      command jq '.scheduler_handoff += {open_pr:901,open_branch:"agent/issue-779"}' "$TF/agent-home/state/779.json" > "$TF/state.tmp"; mv "$TF/state.tmp" "$TF/agent-home/state/779.json"
    fi
    command jq -n '{number:779,title:"handoff",body:"finish",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
    command jq '.max_workers=2 | .implement_cap=0 | .auto_merge=true | .issue_intake.enabled=false | .supervisor_arbiter.enabled=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
    if [[ "$mode" == unrelated ]]; then
      command jq -n '[{number:901,headRefName:"fix/other",title:"Other issue",body:"Fixes #901\nRefs #779"}]' > "$TF/handoff-lookup.json"
      command jq -n '{units:[{id:"issue-779",issue:779,lane:"pr",stage:"parked",history:[]},{id:"pr-901",pr:901,branch:"fix/other",lane:"pr",stage:"parked",history:[]}]}' > "$TF/supervisor/autopi/units.json"
    elif [[ "$mode" == ambiguous ]]; then
      command jq -n '[{number:901,headRefName:"fix/one",body:"Refs #779"},{number:902,headRefName:"fix/two",body:"Refs #779"}]' > "$TF/handoff-lookup.json"
      command jq -n '{units:[{id:"pr-901",pr:901,branch:"fix/one",lane:"pr",stage:"ready-to-merge",history:[]},{id:"pr-902",pr:902,branch:"fix/two",lane:"pr",stage:"ready-to-merge",history:[]}]}' > "$TF/supervisor/autopi/units.json"
    elif [[ "$mode" == explicit ]]; then
      command jq -n '[{number:901,headRefName:"agent/issue-779",body:"Refs #779"},{number:902,headRefName:"fix/two",body:"This PR fixes #779"}]' > "$TF/handoff-lookup.json"
      command jq -n '{units:[{id:"pr-901",pr:901,branch:"agent/issue-779",lane:"pr",stage:"ready-to-merge",history:[]},{id:"pr-902",pr:902,branch:"fix/two",lane:"pr",stage:"ready-to-merge",history:[]}]}' > "$TF/supervisor/autopi/units.json"
    else
      command jq -n '[{number:901,headRefName:"fix/two-issues",body:"Fixes #779\nFixes #780"}]' > "$TF/handoff-lookup.json"
      command jq -n '{units:[{id:"pr-901",issue:780,pr:901,branch:"fix/two-issues",lane:"pr",stage:"ready-to-merge",history:[]}]}' > "$TF/supervisor/autopi/units.json"
    fi
    tick
    if [[ "$mode" == unrelated ]]; then
      command jq -e '.units[0].issue==779 and .units[0].stage=="implement-pending" and .units[1].issue==null and .units[1].stage=="parked"' "$TF/supervisor/autopi/units.json" >/dev/null \
        || { echo 'not ok - ordinary issue reference was mistaken for PR ownership' >&2; exit 1; }
    else
      command jq -e 'all(.units[]; .hold_handoff_waiting==true)' "$TF/supervisor/autopi/units.json" >/dev/null \
        || { echo 'not ok - ambiguous PR handoffs were not frozen' >&2; exit 1; }
      grep -Fq 'handoff-pr-ambiguous issue=#779' "$TF/agent-home/supervisor-inbox" \
        || { echo 'not ok - ambiguous PR handoff did not notify supervisor' >&2; exit 1; }
      ! grep -q '^merge ' "$TF/actions" || { echo 'not ok - ambiguous handoff merged before resolution' >&2; exit 1; }
      if [[ "$mode" == ambiguous ]]; then
        command jq -n '[{number:901,headRefName:"fix/one",body:"Refs #779"},{number:902,headRefName:"fix/two",body:"Fixes #902"}]' > "$TF/handoff-lookup.json"
        command jq '.auto_merge=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
        rm -f "$TF/supervisor/autopi/.tick-prs-census.json"
        tick
        command jq -e '.units[0].issue==779 and .units[0].stage=="repair-pending" and (.units[0].hold_handoff_waiting // false)==false and (.units[1].hold_handoff_waiting // false)==false' "$TF/supervisor/autopi/units.json" >/dev/null \
          || { echo 'not ok - resolving PR association left an unrelated unit frozen' >&2; exit 1; }
        command jq -n '[{number:903,headRefName:"fix/three",body:"Refs #779"},{number:904,headRefName:"fix/four",body:"Refs #779"}]' > "$TF/handoff-lookup.json"
        command jq -n '{units:[{id:"pr-903",pr:903,branch:"fix/three",lane:"pr",stage:"ready-to-merge",history:[]},{id:"pr-904",pr:904,branch:"fix/four",lane:"pr",stage:"ready-to-merge",history:[]}]}' > "$TF/supervisor/autopi/units.json"
        rm -f "$TF/supervisor/autopi/.tick-prs-census.json"
        tick
        [[ "$(grep -c 'handoff-pr-ambiguous issue=#779' "$TF/agent-home/supervisor-inbox")" == 2 ]] \
          || { echo 'not ok - a later distinct PR ambiguity did not notify supervisor' >&2; exit 1; }
      fi
    fi
  done
}
sched_run_case hold_handoff_pr_ambiguity

sched_case_hold_handoff_orphan_and_aged_pr() {
  local mode sha branch body
  for mode in ambiguous incomplete live-owner live-owner-refs; do
    new_tick_fixture "hold-handoff-pr-lifecycle-$mode"
    mkdir -p "$TF/agent-home/state"
    command jq -n '{state:"ready-for-agent",scheduler_handoff:{episode:"hold-779"}}' > "$TF/agent-home/state/779.json"
    command jq -n '{number:779,title:"handoff",body:"finish",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
    command jq '.max_workers=1 | .implement_cap=0 | .auto_merge=true | .issue_intake.enabled=false | .supervisor_arbiter.enabled=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
    command jq -n '{units:[{id:"pr-901",issue:779,pr:901,branch:"fix/one",lane:"pr",stage:"ready-to-merge",history:[]}]}' > "$TF/supervisor/autopi/units.json"
    command jq -n '[{number:901,headRefName:"fix/one",body:"Refs #779"},{number:902,headRefName:"agent/issue-779",body:"Fixes #779"}]' > "$TF/handoff-lookup.json"
    branch=agent/issue-779
    if [[ "$mode" == live-owner* ]]; then
      branch=agent/legacy-779
      command jq -n '{units:[{id:"issue-779",issue:779,lane:"pr",stage:"implement",history:[]}]}' > "$TF/supervisor/autopi/units.json"
      command jq -n '{workers:[{pid:99999998,unit:"issue-779",type:"implement",harvested:false}]}' > "$TF/supervisor/autopi/workers.json"
      body='Fixes #779'; [[ "$mode" != live-owner-refs ]] || body='Refs #779'
      command jq -n --arg body "$body" '[{number:902,headRefName:"agent/legacy-779",body:$body}]' > "$TF/handoff-lookup.json"
      touch "$TF/worker-alive"
    fi
    sha="$(printf '%040x' 902)"
    command jq -n --arg sha "$sha" --arg branch "$branch" '[{number:902,headRefOid:$sha,headRefName:$branch,title:"orphan",isDraft:false,labels:[],statusCheckRollup:[]}]' > "$TF/pr-census.json"
    command jq -n --arg sha "$sha" --arg branch "$branch" '[{number:902,headRefName:$branch,headRefOid:$sha,createdAt:"2020-01-01T00:00:00Z",baseRefName:"main"}]' > "$TF/aged-prs.json"
    touch "$TF/aged-head-readable"
    [[ "$mode" != incomplete ]] || touch "$TF/handoff-lookup-fail"
    tick
    ! grep -Eq '^(pr close 902|issue close 779)' "$TF/actions" \
      || { echo "not ok - $mode handoff let PR lifecycle close unresolved work" >&2; exit 1; }
    if [[ "$mode" == ambiguous ]]; then
      grep -Fq 'handoff-pr-ambiguous issue=#779' "$TF/agent-home/supervisor-inbox" \
        || { echo 'not ok - orphan ambiguity was not sent to supervisor' >&2; exit 1; }
      grep -Fq 'gh api -i repos/{owner}/{repo}/pulls?state=open&per_page=100' "$TF/calls" \
        || { echo 'not ok - aged PR fixture did not run' >&2; exit 1; }
    elif [[ "$mode" == incomplete ]]; then
      grep -Fq 'aged PR lifecycle deferred: handoff PR census unavailable' "$TF/supervisor/autopi/scheduler.log" \
        || { echo 'not ok - incomplete census did not defer aged PR cleanup' >&2; exit 1; }
    else
      command jq -e '.units[0].hold_handoff_waiting==true' "$TF/supervisor/autopi/units.json" >/dev/null \
        || { echo 'not ok - live owner did not hold the handoff' >&2; exit 1; }
      grep -Fq 'gh api -i repos/{owner}/{repo}/pulls?state=open&per_page=100' "$TF/calls" \
        || { echo 'not ok - aged PR fixture did not run while waiting for the live owner' >&2; exit 1; }
    fi
  done
}
sched_run_case hold_handoff_orphan_and_aged_pr

sched_case_hold_handoff_body_dependency() {
  new_tick_fixture hold-handoff-body-dependency
  mkdir -p "$TF/agent-home/state"
  command jq -n '{state:"ready-for-agent",scheduler_handoff:{episode:"hold-779",open_pr:779,open_branch:"agent/issue-779"}}' > "$TF/agent-home/state/779.json"
  command jq -n '{number:779,title:"handoff",body:"## Blocked by\n- #9901",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
  command jq '.max_workers=1 | .implement_cap=0 | .supervisor_arbiter.enabled=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  command jq -n '{units:[{id:"issue-779",issue:779,pr:779,branch:"agent/issue-779",lane:"pr",stage:"parked",history:[]},{id:"issue-9901",issue:9901,stage:"implement",history:[]}]}' > "$TF/supervisor/autopi/units.json"
  tick
  command jq -e '.units[0].stage=="blocked-external" and .units[0].blocked_on==9901 and .units[0].blocked_resume_stage=="repair-pending"' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - PR handoff bypassed an open issue-body prerequisite' >&2; exit 1; }
  command jq '.units[1].stage="landed"' "$TF/supervisor/autopi/units.json" > "$TF/units.tmp"; mv "$TF/units.tmp" "$TF/supervisor/autopi/units.json"
  tick
  command jq -e '.units[0].stage=="repair-pending" and .units[0].blocked_on==null and .units[0].blocked_resume_stage==null' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - completed prerequisite did not resume handoff repair' >&2; exit 1; }
}
sched_run_case hold_handoff_body_dependency

sched_case_hold_handoff_delivery() {
  local mode
  for mode in no-push delivered; do
    new_tick_fixture "hold-handoff-delivery-$mode"
    command jq '.max_workers=2 | .implement_cap=0 | .supervisor_arbiter.enabled=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
    # #178 cross-family review: a GLM handoff author is reviewed by the codex work
    # role, which this fixture's probed fake codex serves; the sandbox has no
    # zcode/claude runtime, so a codex author would only wait for a reviewer.
    mkdir -p "$TF/agent-home"; touch "$TF/agent-home/codex-probe-passed"
    sha="$(printf '%040x' 779)"; original="$sha"
    [[ "$mode" != delivered ]] || original="$(printf '%040x' 778)"
    command jq -n --arg sha "$sha" --arg original "$original" --arg integrated "$(printf '%040x' 100)" '{units:[{
      id:"issue-779",issue:779,pr:779,branch:"agent/issue-779",lane:"pr",stage:"rereview-pending",history:[],
      implement_identity:"zcode:GLM-5.3:max",
      handoff_worktree_sha:$integrated,handoff_worktree_dirty:true,handoff_worktree_applied:true,
      handoff_integration_sha:$integrated,handoff_original_pr_head:$original,self_check_sha:$sha,self_check_status:"pass",self_check_lane:"pr",self_check_base:"origin/main",self_check_report_hash:"missing"}]}' > "$TF/supervisor/autopi/units.json"
    printf '%s\n' "$sha" > "$TF/fetched-head"
    if [[ "$mode" == delivered ]]; then touch "$TF/allow-dispatch" "$TF/worker-alive"; fi
    tick
    if [[ "$mode" == no-push ]]; then
      command jq -e '.units[0].stage=="supervisor-review" and (.units[0].note | contains("did not deliver"))' "$TF/supervisor/autopi/units.json" >/dev/null \
        || { echo 'not ok - unchanged PR bypassed the preserved dirty work' >&2; exit 1; }
    else
      command jq -e --arg sha "$sha" '.units[0].handoff_delivery_verified_sha==$sha and (.units[0].stage=="review" or .units[0].stage=="rereview")' "$TF/supervisor/autopi/units.json" >/dev/null \
        || { echo 'not ok - delivered handoff did not proceed to review' >&2; command jq -c '.units[0]' "$TF/supervisor/autopi/units.json" >&2; tail -30 "$TF/supervisor/autopi/scheduler.log" >&2; exit 1; }
    fi
  done
}
sched_run_case hold_handoff_delivery

sched_case_hold_handoff_conflict_escalates() {
  new_tick_fixture hold-handoff-conflict
  command jq '.max_workers=2 | .implement_cap=1 | .supervisor_arbiter.enabled=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  command jq -n --arg sha "$(printf '%040x' 779)" '{units:[{
    id:"issue-779",issue:779,pr:779,branch:"agent/issue-779",lane:"pr",stage:"repair-pending",history:[],
    repair_hint:"read issue comments",handoff_worktree:"/preserved/owner",handoff_worktree_sha:$sha,handoff_worktree_dirty:false}]}' > "$TF/supervisor/autopi/units.json"
  : > "$TF/ancestry.tsv"
  touch "$TF/handoff-conflict"
  tick
  command jq -e '.units[0].stage=="supervisor-review" and (.units[0].note | contains("conflicts")) and .units[0].handoff_worktree=="/preserved/owner"' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - conflicting handoff did not reach supervisor with the owner worktree preserved' >&2; exit 1; }
  command jq '.supervisor_arbiter.enabled=true' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"; mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  mkdir -p "$TF/repo/engine/prompts"
  cp "$repo_root/engine/prompts/supervisor-arbiter.md" "$TF/repo/engine/prompts/supervisor-arbiter.md"
  echo approve > "$TF/supervise-action"
  touch "$TF/allow-dispatch"
  for attempt in $(seq 1 8); do
    tick
    [[ "$(command jq -r '.units[0].stage' "$TF/supervisor/autopi/units.json")" == parked ]] && break
  done
  command jq -e '.units[0].stage=="parked" and (.units[0].note | contains("approve refused"))' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - supervisor approved before the preserved handoff was transferred' >&2; exit 1; }
}
sched_run_case hold_handoff_conflict_escalates

sched_case_supervisor_arbiter() {
# #4369：supervisor-review 的整拍链路。拍 1 派 terra 裁决 worker；拍 2 按报告动作迁移（requeue 带 GUIDANCE）；
# 拍 3 的 needs-info 给 issue 发澄清问题并打 needs-info 标签。断言对外动作，不断言内部实现。
new_tick_fixture supervisor-arbiter
command jq '.max_workers=2 | .supervisor_arbiter.enabled=true | .supervisor_arbiter.max_in_flight=1' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
# This tick exercises supervisor label transitions; its issue is already a roadmap leaf.
export ZF_ROADMAP_TREE_CACHE_FILE="$TF/roadmap-tree.json"
command jq -cn '{roots:[{number:503,title:"fixture root",state:"open",labels:[],children:[
  {number:501,title:"fixture issue 501",state:"open",labels:[],children:[]},
  {number:502,title:"fixture issue 502",state:"open",labels:[],children:[]}]}]}' \
  > "$ZF_ROADMAP_TREE_CACHE_FILE"
mkdir -p "$TF/repo/engine/prompts"
cp "$repo_root/engine/prompts/supervisor-arbiter.md" "$TF/repo/engine/prompts/supervisor-arbiter.md"
export ZF_EXECUTION_MODULE_DIR="$TF/repo/engine"
# #188: an arbiter requeue first refreshes and transitions the issue, so the
# fixture must serve that issue view and carry the leaf issue state its
# transition guards verify (recut_children marks a non-parent leaf).
command jq -n '{number:501,title:"arbiter fixture",body:"finish the work",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
mkdir -p "$TF/agent-home/state"
command jq -n '{state:"needs-advisor",recut_children:[],recut_comment_scanned:true}' > "$TF/agent-home/state/501.json"
printf 'VERDICT: REQUEST-CHANGES\nF1 缺回归测试\n' > "$TF/supervisor/review-501.md"
command jq -n '{units:[
  {id:"pr-501",issue:501,pr:501,lane:"pr",branch:"agent/issue-501",stage:"supervisor-review",
   review_report:"review-501.md",
   history:[{stage:"review-request-changes",result:"F1",at:"2026-10-27T00:00:00Z"},
            {stage:"supervisor-escalated",result:"review report has no single VERDICT line",at:"2026-10-27T00:01:00Z"}]}]}' \
  > "$TF/supervisor/autopi/units.json"
touch "$TF/allow-dispatch"
echo requeue > "$TF/supervise-action"
: > "$TF/codex.calls"
tick
command jq -e --arg unit pr-501 'any(.workers[]; .unit == $unit and .type == "supervise" and .model == "profile:terra")' \
  "$TF/supervisor/autopi/workers.json" >/dev/null || { echo 'not ok - scheduler.test.sh: tick 1 did not dispatch the arbitration worker' >&2; exit 1; }
command jq -e --arg unit pr-501 'any(.units[] | select(.id==$unit) | .history[]; .stage == "supervisor-arbiter")' \
  "$TF/supervisor/autopi/units.json" >/dev/null || { echo 'not ok - scheduler.test.sh: arbitration dispatch not recorded in history' >&2; exit 1; }
grep -q -- '-p terra' "$TF/codex.calls" || { echo 'not ok - scheduler.test.sh: arbitration worker did not use the terra profile' >&2; exit 1; }
# 桩 worker 秒回：同拍 refill 就可能回收落地。跨拍轮询到 requeue 的对外结果为止。
stage_of() { command jq -r '.units[] | select(.id=="'"$1"'") | .stage' "$TF/supervisor/autopi/units.json"; }
for attempt in $(seq 1 20); do
  [[ "$(stage_of pr-501)" == repair-pending || "$(stage_of pr-501)" == repair ]] && break
  tick
done
[[ "$(stage_of pr-501)" == repair-pending || "$(stage_of pr-501)" == repair ]] \
  || { echo "not ok - scheduler.test.sh: requeue did not return the unit to repair-pending ($(command jq -c '.units[] | select(.id=="pr-501")' "$TF/supervisor/autopi/units.json"))" >&2; exit 1; }
command jq -e --arg unit pr-501 'any(.units[] | select(.id==$unit) | .history[]; .stage == "supervisor-requeue")' \
  "$TF/supervisor/autopi/units.json" >/dev/null || { echo 'not ok - scheduler.test.sh: requeue not recorded in history' >&2; exit 1; }
command jq -e --arg unit pr-501 '([.units[] | select(.id==$unit) | (.repair_hint // "")] | join("") | test("git merge origin/main"))' \
  "$TF/supervisor/autopi/units.json" >/dev/null || { echo 'not ok - scheduler.test.sh: requeue guidance missing from the unit' >&2; exit 1; }
command jq -e --arg unit pr-501 'any(.units[] | select(.id==$unit) | .history[]; .decision.decision == "Supervisor arbitration: requeue")' \
  "$TF/supervisor/autopi/units.json" >/dev/null || { echo 'not ok - scheduler.test.sh: arbitration decision not recorded in the unit' >&2; exit 1; }

# The scheduler arbitrates one unit per tick, so pr-502 joins only after pr-501's requeue round: otherwise its
# worker starts during that round and reads the requeue action instead of needs-info.
command jq '.units += [{id:"pr-502",issue:502,pr:502,lane:"pr",branch:"agent/issue-502",stage:"supervisor-review",
   history:[{stage:"supervisor-escalated",result:"needs a maintainer business fact",at:"2026-10-27T00:00:00Z"}]}]' \
  "$TF/supervisor/autopi/units.json" > "$TF/units.with-502" && mv "$TF/units.with-502" "$TF/supervisor/autopi/units.json"
echo needs-info > "$TF/supervise-action"
tick
for attempt in $(seq 1 20); do
  [[ "$(stage_of pr-502)" != supervisor-review ]] && break
  tick
done
[[ "$(stage_of pr-502)" == needs-human ]] \
  || { echo "not ok - scheduler.test.sh: needs-info did not move the unit to needs-human ($(stage_of pr-502))" >&2; exit 1; }
grep -Fzq $'issue comment 502 --body > *This was generated by AI during triage.* This comment is posted by the automated the product agent pipeline under the maintainer\x27s GitHub account — it is not the maintainer writing personally. <!-- zf-agent-comment -->\n工厂 supervisor 需要澄清：这批单据要对接哪个外部系统？' "$TF/actions" \
  || { echo "not ok - scheduler.test.sh: needs-info question not posted to the issue: $(cat "$TF/actions")" >&2; exit 1; }
grep -Eq '^issue edit 502 .*--add-label needs-info$' "$TF/actions" \
  || {
    echo "not ok - scheduler.test.sh: needs-info label not applied; actions: $(grep ' 502 ' "$TF/actions" || true); gh calls: $(grep -E 'issue edit 502|label list' "$TF/calls" || true)" >&2
    tail -c 2000 "$TF/tick.out" >&2
    exit 1
  }
}
sched_run_case supervisor_arbiter

cap_triage_fixture_prompt() {
  mkdir -p "$TF/repo/engine/prompts"
  cp "$repo_root/engine/prompts/supervisor-arbiter.md" "$TF/repo/engine/prompts/supervisor-arbiter.md"
  # 引擎契约文件缺失时不在这里崩（main 上复跑本守卫要有可读的失败信息，而不是 cp 报错）。
  [[ -f "$repo_root/engine/prompts/supervisor-cap-triage.md" ]] \
    && cp "$repo_root/engine/prompts/supervisor-cap-triage.md" "$TF/repo/engine/prompts/supervisor-cap-triage.md"
  export ZF_EXECUTION_MODULE_DIR="$TF/repo/engine"
  touch "$TF/allow-dispatch"
}

sched_case_supervisor_cap_triage_legacy_park() {
  new_tick_fixture supervisor-cap-triage-legacy-park
  command jq '.max_workers=1 | .supervisor_arbiter.enabled=true | .supervisor_arbiter.max_in_flight=1
    | .supervisor_arbiter.cap_triage=true | .supervisor_arbiter.cap_triage_per_tick=1' \
    "$TF/supervisor/autopi/config.json" > "$TF/config.tmp" && mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  cap_triage_fixture_prompt
  command jq -n '{units:[{id:"legacy-cap-park",issue:769,stage:"parked",history:[
    {stage:"supervisor-budget-park",result:"third entry into supervisor-review; arbitration cap is 2 (#4369)",at:"2026-10-27T00:02:00Z"}
  ]}]}' > "$TF/supervisor/autopi/units.json"
  printf '%s\n' '{"blockers":[]}' > "$TF/supervisor/autopi/release-blockers.json"
  tick
  command jq -e 'any(.workers[]; .unit=="legacy-cap-park" and .type=="supervise" and .cap_triage==true)' \
    "$TF/supervisor/autopi/workers.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: legacy supervisor budget park was not selected for cap triage' >&2; exit 1; }
  if grep -Fq 'jqf error' "$TF/supervisor/autopi/scheduler.log"; then
    echo 'not ok - scheduler.test.sh: legacy cap triage dispatch logged a jq error' >&2
    exit 1
  fi
}
sched_run_case supervisor_cap_triage_legacy_park

cap_triage_history() {
  command jq -cn '[
    {stage:"supervisor-escalated",result:"first supervisor entry",at:"2026-10-27T00:00:00Z"},
    {stage:"supervisor-escalated",result:"second supervisor entry",at:"2026-10-27T00:01:00Z"},
    {stage:"supervisor-escalated",result:"third supervisor entry",at:"2026-10-27T00:02:00Z"}
  ]'
}

sched_case_supervisor_cap_triage_verdicts() {
  local ZF_EXECUTION_MODULE_DIR="${ZF_EXECUTION_MODULE_DIR:-}" ZF_ROADMAP_TREE_CACHE_FILE="${ZF_ROADMAP_TREE_CACHE_FILE:-}"
  new_tick_fixture supervisor-cap-triage-verdicts
  command jq '.max_workers=4 | .supervisor_arbiter.enabled=true | .supervisor_arbiter.max_in_flight=4
    | .supervisor_arbiter.cap_triage=true | .supervisor_arbiter.cap_triage_per_tick=4' \
    "$TF/supervisor/autopi/config.json" > "$TF/config.tmp" && mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  touch "$TF/size-recut-mode"
  export ZF_ROADMAP_TREE_CACHE_FILE="$TF/roadmap-tree.json"
  command jq -cn '{roots:[761] | map({number:.,title:("fixture issue " + tostring),state:"open",labels:[],children:[]})}' \
    > "$ZF_ROADMAP_TREE_CACHE_FILE"
  cap_triage_fixture_prompt
  printf 'CLOSE\n' > "$TF/cap-verdict-cap-close"
  printf 'RECUT\n' > "$TF/cap-verdict-cap-recut"
  printf 'RULE\n' > "$TF/cap-verdict-cap-rule"
  printf 'FOUNDER\n' > "$TF/cap-verdict-cap-founder"
  command jq -n --argjson h "$(cap_triage_history)" '{units:[
    {id:"cap-close",issue:760,pr:760,lane:"pr",branch:"agent/issue-760",stage:"parked",parked_reason:"supervisor-arbitration-cap",supervisor_cap_return_stage:"repair-pending",history:$h},
    {id:"cap-recut",issue:761,pr:761,lane:"pr",branch:"agent/issue-761",stage:"parked",parked_reason:"supervisor-arbitration-cap",supervisor_cap_return_stage:"repair-pending",history:$h},
    {id:"cap-rule",issue:762,task:"one bounded fixture task",branch:"cap-rule",stage:"parked",parked_reason:"supervisor-arbitration-cap",supervisor_cap_return_stage:"review-pending",history:$h},
    {id:"cap-founder",issue:763,stage:"parked",parked_reason:"supervisor-arbitration-cap",supervisor_cap_return_stage:"implement-pending",history:$h}
  ]}' > "$TF/supervisor/autopi/units.json"
  tick
  # Hold the RULE fixture after its report is dispatched so the test can inspect its returned stage.
  command jq '(.units[] |= (if .id=="cap-rule" then .hold_handoff_waiting=true else . end))' \
    "$TF/supervisor/autopi/units.json" > "$TF/units.tmp" && mv "$TF/units.tmp" "$TF/supervisor/autopi/units.json"
  for attempt in $(seq 1 12); do
    tick
    command jq -e '[.units[] | select(.id=="cap-close")][0].stage=="closed"
      and ([.units[] | select(.id=="cap-recut")][0] | .stage=="blocked-external" and .size_recut_pending==true)
      and any(.units[] | select(.id=="cap-rule") | .history[]; .stage=="supervisor-cap-rule")
      and [.units[] | select(.id=="cap-founder")][0].parked_reason=="supervisor-cap-founder"' \
      "$TF/supervisor/autopi/units.json" >/dev/null && break
  done
  command jq -e '[.units[] | select(.id=="cap-close")][0].stage=="closed"
    and ([.units[] | select(.id=="cap-recut")][0] | .stage=="blocked-external" and .size_recut_pending==true)
    and ([.units[] | select(.id=="cap-rule")][0].stage=="review-pending")
    and ([.units[] | select(.id=="cap-founder")][0] | .stage=="parked" and .parked_reason=="supervisor-cap-founder")' \
    "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: cap triage verdicts did not produce their required unit actions' >&2; exit 1; }
  command jq -e '[.units[] | select(.id=="cap-rule")][0] | (.cto_rulings | length)==1
    and any(.history[]; .stage=="supervisor-arbiter-round")' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: RULE was not recorded or did not reset the supervisor entry round' >&2; exit 1; }
  grep -Fq 'issue close 760 --comment Cap triage closed this unit:' "$TF/actions" \
    && grep -Fq 'pr close 760 --comment Cap triage closed this unit:' "$TF/actions" \
    || { echo 'not ok - scheduler.test.sh: CLOSE did not comment and close the issue and PR' >&2; exit 1; }
  grep -Fq 'pr close 761 --comment Cap triage is sending issue #761 to recut:' "$TF/actions" \
    || { echo 'not ok - scheduler.test.sh: RECUT did not close the PR with the recut issue named' >&2; exit 1; }
  command jq -e '.state=="needs-recut"' "$TF/agent-home/state/761.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: RECUT did not route the issue through the recut state transition' >&2; exit 1; }
  grep -Fq 'question=Which product behavior should this unit follow?' "$TF/agent-home/supervisor-inbox" \
    || { echo 'not ok - scheduler.test.sh: FOUNDER did not post one question to the supervisor inbox' >&2; exit 1; }
  [[ "$(grep -c 'cap-triage-founder' "$TF/agent-home/supervisor-inbox")" == 1 ]] \
    || { echo 'not ok - scheduler.test.sh: FOUNDER question was posted more than once' >&2; exit 1; }
}
sched_run_case supervisor_cap_triage_verdicts

sched_case_supervisor_cap_triage_rule_twice() {
  local ZF_EXECUTION_MODULE_DIR="${ZF_EXECUTION_MODULE_DIR:-}" ZF_ROADMAP_TREE_CACHE_FILE="${ZF_ROADMAP_TREE_CACHE_FILE:-}"
  new_tick_fixture supervisor-cap-triage-rule-twice
  # A third cap is only reachable when unit_cap is set above the default; at 4 the lifetime cap ends arbitration first.
  command jq '.max_workers=1 | .supervisor_arbiter.enabled=true | .supervisor_arbiter.max_in_flight=1
    | .supervisor_arbiter.cap_triage=true | .supervisor_arbiter.cap_triage_per_tick=1 | .supervisor_arbiter.unit_cap=99' \
    "$TF/supervisor/autopi/config.json" > "$TF/config.tmp" && mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  cap_triage_fixture_prompt
  printf 'RULE\n' > "$TF/cap-verdict-cap-rule-repeat"
  command jq -n --argjson h "$(cap_triage_history)" '{units:[{id:"cap-rule-repeat",issue:764,task:"one bounded fixture task",branch:"cap-rule-repeat",
    stage:"supervisor-review",supervisor_cap_return_stage:"repair-pending",history:$h}]}' > "$TF/supervisor/autopi/units.json"
  tick
  command jq '(.units[0].hold_handoff_waiting=true | .units[0].hold_handoff_lookup_pending=true)' "$TF/supervisor/autopi/units.json" > "$TF/units.tmp" && mv "$TF/units.tmp" "$TF/supervisor/autopi/units.json"
  for attempt in $(seq 1 10); do
    tick
    command jq -e 'any(.units[0].history[]; .stage=="supervisor-cap-rule")' "$TF/supervisor/autopi/units.json" >/dev/null && break
  done
  command jq -e '.units[0].stage=="repair-pending" and (.units[0].cto_rulings|length)==1
    and ([.units[0].history[] | select(.stage=="supervisor-arbiter-round")]|length)==1' \
    "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: first cap RULE did not return the unit and record one ruling' >&2; exit 1; }
  command jq --argjson h "$(cap_triage_history)" '(.units[0].history += $h) | .units[0].stage="supervisor-review" | .units[0].hold_handoff_waiting=false' \
    "$TF/supervisor/autopi/units.json" > "$TF/units.tmp" && mv "$TF/units.tmp" "$TF/supervisor/autopi/units.json"
  for attempt in $(seq 1 12); do
    tick
    command jq -e '.units[0].supervisor_cap_retry=="spent"' "$TF/supervisor/autopi/units.json" >/dev/null && break
  done
  command jq -e '.units[0].supervisor_cap_retry=="spent"
    and ([.units[0].history[] | select(.stage=="supervisor-cap-rule")]|length)==2' \
    "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: a second cap RULE did not get its one retry' >&2; exit 1; }
  command jq --argjson h "$(cap_triage_history)" '(.units[0].history += $h) | .units[0].stage="supervisor-review" | .units[0].hold_handoff_waiting=false' \
    "$TF/supervisor/autopi/units.json" > "$TF/units.tmp" && mv "$TF/units.tmp" "$TF/supervisor/autopi/units.json"
  for attempt in $(seq 1 12); do
    # The mark is #504's no-change hold on the run before this cap; a real unit lifts it with a new head or ruling.
    command jq 'del(.units[0].arbiter_left_mark)' "$TF/supervisor/autopi/units.json" > "$TF/units.tmp" && mv "$TF/units.tmp" "$TF/supervisor/autopi/units.json"
    tick
    command jq -e '.units[0].parked_reason=="supervisor-cap-exhausted"' "$TF/supervisor/autopi/units.json" >/dev/null && break
  done
  command jq -e '.units[0].stage=="parked" and .units[0].parked_reason=="supervisor-cap-exhausted"
    and (.units[0].unpark_condition | length > 0) and (.units[0].cap_exhausted_mark != null)
    and ([.units[0].history[] | select(.stage=="supervisor-cap-founder")]|length)==0' \
    "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: a third cap did not end in a terminal park with its unpark condition' >&2; exit 1; }
  [[ "$(grep -c 'cap-exhausted' "$TF/agent-home/supervisor-inbox")" == 1 ]] \
    || { echo 'not ok - scheduler.test.sh: a terminal park did not send head exactly one line' >&2; exit 1; }
  ! grep -q 'cap-triage-founder' "$TF/agent-home/supervisor-inbox" \
    || { echo 'not ok - scheduler.test.sh: repeated caps reached the founder' >&2; exit 1; }
}
sched_run_case supervisor_cap_triage_rule_twice

sched_case_supervisor_cap_triage_sweep_limit() {
  local ZF_EXECUTION_MODULE_DIR="${ZF_EXECUTION_MODULE_DIR:-}" ZF_ROADMAP_TREE_CACHE_FILE="${ZF_ROADMAP_TREE_CACHE_FILE:-}"
  new_tick_fixture supervisor-cap-triage-sweep-limit
  command jq '.max_workers=5 | .supervisor_arbiter.enabled=true | .supervisor_arbiter.max_in_flight=5
    | .supervisor_arbiter.cap_triage=true | .supervisor_arbiter.cap_triage_per_tick=2' \
    "$TF/supervisor/autopi/config.json" > "$TF/config.tmp" && mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  cap_triage_fixture_prompt
  command jq -n --argjson h "$(cap_triage_history)" '{units:[
    {id:"cap-sweep-a",issue:770,stage:"parked",parked_reason:"supervisor-arbitration-cap",history:$h},
    {id:"cap-sweep-b",issue:771,stage:"parked",parked_reason:"supervisor-arbitration-cap",history:$h},
    {id:"cap-sweep-c",issue:772,stage:"parked",parked_reason:"supervisor-arbitration-cap",history:$h},
    {id:"cap-sweep-d",issue:773,stage:"parked",parked_reason:"supervisor-arbitration-cap",history:$h}
  ]}' > "$TF/supervisor/autopi/units.json"
  tick
  command jq -e '[.workers[] | select(.type=="supervise" and .cap_triage==true)] | length==2' \
    "$TF/supervisor/autopi/workers.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: cap sweep exceeded or missed its per-tick limit of two' >&2; exit 1; }
  command jq -e '[.units[] | select(.stage=="parked")] | length==2' "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: cap sweep did not leave the excess parked units for the next tick' >&2; exit 1; }
}
sched_run_case supervisor_cap_triage_sweep_limit

sched_case_supervisor_cap_triage_disabled() {
  local ZF_EXECUTION_MODULE_DIR="${ZF_EXECUTION_MODULE_DIR:-}" ZF_ROADMAP_TREE_CACHE_FILE="${ZF_ROADMAP_TREE_CACHE_FILE:-}"
  new_tick_fixture supervisor-cap-triage-disabled
  command jq '.max_workers=2 | .supervisor_arbiter.enabled=true | .supervisor_arbiter.max_in_flight=2
    | .supervisor_arbiter.cap_triage=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp" && mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  cap_triage_fixture_prompt
  command jq -n --argjson h "$(cap_triage_history)" '{units:[{id:"cap-disabled",issue:780,stage:"supervisor-review",history:$h}]}' \
    > "$TF/supervisor/autopi/units.json"
  tick
  command jq -e '.units[0].stage=="parked" and (.units[0].note | contains("arbitration budget exhausted"))' \
    "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: disabling cap triage did not preserve the existing cap park' >&2; exit 1; }
  command jq -e '[.workers[] | select(.type=="supervise")] | length==0' "$TF/supervisor/autopi/workers.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: arbiter dispatched after cap triage was disabled' >&2; exit 1; }
}
sched_run_case supervisor_cap_triage_disabled

sched_case_supervisor_cap_triage_normal_verb_reask() {
  local ZF_EXECUTION_MODULE_DIR="${ZF_EXECUTION_MODULE_DIR:-}" ZF_ROADMAP_TREE_CACHE_FILE="${ZF_ROADMAP_TREE_CACHE_FILE:-}"
  new_tick_fixture supervisor-cap-triage-normal-verb-reask
  command jq '.max_workers=8 | .supervisor_arbiter.enabled=true | .supervisor_arbiter.max_in_flight=8
    | .supervisor_arbiter.cap_triage=true | .supervisor_arbiter.cap_triage_per_tick=8' \
    "$TF/supervisor/autopi/config.json" > "$TF/config.tmp" && mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  cap_triage_fixture_prompt
  # 六个普通仲裁动词按事件形态（ACTION 行）作答，外加一个 VERDICT 行携带普通动词的漂移形态。
  printf 'ACTION: requeue\nREASON: fixture normal-arbitration verb answered a cap triage\nEVIDENCE: fixture\n' > "$TF/cap-report-verb-requeue"
  printf 'ACTION: approve\nREASON: fixture normal-arbitration verb answered a cap triage\nEVIDENCE: fixture\n' > "$TF/cap-report-verb-approve"
  printf 'ACTION: park\nREASON: fixture normal-arbitration verb answered a cap triage\nEVIDENCE: fixture\n' > "$TF/cap-report-verb-park"
  printf 'ACTION: close\nREASON: fixture normal-arbitration verb answered a cap triage\nEVIDENCE: fixture\n' > "$TF/cap-report-verb-close"
  printf 'ACTION: reroute\nREASON: fixture normal-arbitration verb answered a cap triage\nEVIDENCE: fixture\n' > "$TF/cap-report-verb-reroute"
  printf 'ACTION: needs-info\nREASON: fixture normal-arbitration verb answered a cap triage\nEVIDENCE: fixture\n' > "$TF/cap-report-verb-needs-info"
  printf 'REASON: fixture verdict line carries a normal verb\nEVIDENCE: fixture\nVERDICT: requeue\n' > "$TF/cap-report-verdline"
  # 复问轮答案：verb-requeue 复问改答有效 CLOSE；verb-approve 复问仍无效（换一个动词，验两次点名）。
  printf 'REASON: fixture re-ask returns a valid verdict\nEVIDENCE: unit history records a completed delivery\nVERDICT: CLOSE\n' > "$TF/cap-report-reask-verb-requeue"
  printf 'ACTION: reroute\nREASON: fixture second invalid answer\nEVIDENCE: fixture\n' > "$TF/cap-report-reask-verb-approve"
  command jq -n --argjson h "$(cap_triage_history)" '{units:[
    {id:"verb-requeue",issue:791,stage:"supervisor-review",history:$h},
    {id:"verb-approve",issue:792,stage:"supervisor-review",history:$h},
    {id:"verb-park",issue:793,stage:"supervisor-review",history:$h},
    {id:"verb-close",issue:794,stage:"supervisor-review",history:$h},
    {id:"verb-reroute",issue:795,stage:"supervisor-review",history:$h},
    {id:"verb-needs-info",issue:796,stage:"supervisor-review",history:$h},
    {id:"verdline",issue:797,stage:"supervisor-review",history:$h}
  ]}' > "$TF/supervisor/autopi/units.json"
  # 跑到两类终态：verb-requeue 复问答 CLOSE 关单；verb-approve 两次无效最终 park。
  local attempt
  for attempt in $(seq 1 15); do
    tick
    command jq -e '([.units[] | select(.id=="verb-requeue")][0].stage=="closed")
      and ([.units[] | select(.id=="verb-approve")][0].parked_reason=="supervisor-cap-exhausted")' \
      "$TF/supervisor/autopi/units.json" >/dev/null && break
  done
  # 一次无效答案 = 一次复问，不是 park 收尾，也不是按六动作落地（复问历史先于终态，全程无 invalid-final 之外的 park）。
  command jq -e '[.units[] | select(.id=="verb-requeue")][0]
    | .stage=="closed"
    and any(.history[]?; .stage=="supervisor-cap-triage-reask")
    and any(.history[]?; .stage=="supervisor-cap-close")
    and ([.history[]? | select(.stage=="supervisor-cap-exhausted")] | length)==0
    and ([.history[]? | select(.stage=="supervisor-requeue" or .stage=="supervisor-approve" or .stage=="supervisor-reroute" or .stage=="supervisor-close")] | length)==0' \
    "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: ACTION: requeue from cap triage did not trigger one re-ask instead of a park' >&2; exit 1; }
  # 复问答出有效裁决即落地。
  command jq -e '[.units[] | select(.id=="verb-requeue")][0] | .stage=="closed"
    and (has("supervisor_cap_reask") | not)
    and (has("supervisor_cap_invalid_answers") | not)' \
    "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: a valid verdict on the re-ask was not applied' >&2; exit 1; }
  # 复问 prompt 必须引用四个允许动词，并点出上一次无效答案。
  local q verb
  q="$TF/cap-q-verb-requeue.md"
  grep -Fq '## Re-ask:' "$q" \
    || { echo 'not ok - scheduler.test.sh: the re-ask round did not carry a re-ask notice' >&2; exit 1; }
  for verb in CLOSE RECUT RULE FOUNDER; do
    grep -Fq "VERDICT: $verb" "$q" || { echo "not ok - scheduler.test.sh: re-ask prompt does not quote allowed verdict $verb" >&2; exit 1; }
  done
  grep -Fq 'ACTION: requeue' "$q" \
    || { echo 'not ok - scheduler.test.sh: re-ask prompt does not name the previous invalid answer' >&2; exit 1; }
  # 第二次无效答案才 park，原因点名两次答案；其余单元同样先复问再终局 park。
  command jq -e '[.units[] | select(.id=="verb-approve")][0] | .stage=="parked"
    and .parked_reason=="supervisor-cap-exhausted"
    and (.note | contains("two invalid cap triage answers"))
    and (.note | contains("ACTION: approve"))
    and (.note | contains("ACTION: reroute"))
    and any(.history[]?; .stage=="supervisor-cap-exhausted")' \
    "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: two invalid answers did not park with a reason naming both' >&2; exit 1; }
  command jq -e '(.units | map(select(.id=="verb-park" or .id=="verb-close" or .id=="verb-reroute" or .id=="verb-needs-info" or .id=="verdline"))
    | all(.stage=="parked" and .parked_reason=="supervisor-cap-exhausted"
      and any(.history[]?; .stage=="supervisor-cap-triage-reask")
      and any(.history[]?; .stage=="supervisor-cap-exhausted")))' \
    "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: every normal-arbitration verb must re-ask once before the final park' >&2; exit 1; }
  # park 收尾是终局：后续 tick 不再为该单元派终局裁决 worker。
  local parked_workers
  parked_workers="$(command jq '[.workers[] | select(.unit=="verb-approve" and .type=="supervise")] | length' "$TF/supervisor/autopi/workers.json")"
  tick; tick
  command jq -e --argjson before "$parked_workers" '[.workers[] | select(.unit=="verb-approve" and .type=="supervise")] | length==$before' \
    "$TF/supervisor/autopi/workers.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: the final cap-triage park kept dispatching arbitration workers' >&2; exit 1; }
}
sched_run_case supervisor_cap_triage_normal_verb_reask

# 复发防线：目标配置把 supervisor-arbiter prompt 覆盖成没有终局裁决段的旧版（本次事件的形态），
# 引擎仍必须把四动词契约带进终局裁决 prompt——两个 prompt 之间的动词漂移在这里 fail CI。
sched_case_supervisor_cap_triage_contract_binding() {
  local ZF_EXECUTION_MODULE_DIR="${ZF_EXECUTION_MODULE_DIR:-}" ZF_ROADMAP_TREE_CACHE_FILE="${ZF_ROADMAP_TREE_CACHE_FILE:-}"
  new_tick_fixture supervisor-cap-triage-contract-binding
  command jq '.max_workers=1 | .supervisor_arbiter.enabled=true | .supervisor_arbiter.max_in_flight=1
    | .supervisor_arbiter.cap_triage=true | .supervisor_arbiter.cap_triage_per_tick=1' \
    "$TF/supervisor/autopi/config.json" > "$TF/config.tmp" && mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  cap_triage_fixture_prompt
  mkdir -p "$TF/repo/.zenoforge/prompts"
  cat > "$TF/repo/.zenoforge/prompts/supervisor-arbiter.md" <<'DRIFT'
# 工厂 supervisor 裁决（六动作）

DRIFTED- SIX-ACTION-ONLY 配置覆盖，没有任何终局裁决段。

## 输出格式（严格遵守，第一行必须是 ACTION 行）

ACTION: requeue|approve|park|close|reroute|needs-info
REASON: …
DRIFT
  command git -C "$TF/repo" init -q -b main
  command git -C "$TF/repo" config user.name fixture
  command git -C "$TF/repo" config user.email fixture@example.invalid
  command git -C "$TF/repo" add .zenoforge/prompts/supervisor-arbiter.md
  command git -C "$TF/repo" commit -qm 'pin target prompt fixture'
  printf 'product_sha=%s\n' "$(command git -C "$TF/repo" rev-parse HEAD)" > "$TF/repo/BUILD-INFO"
  touch "$TF/real-prompt-git"
  command jq -n --argjson h "$(cap_triage_history)" \
    '{units:[{id:"bind-check",issue:798,task:"one bounded fixture task",branch:"bind-check",stage:"supervisor-review",history:$h}]}' \
    > "$TF/supervisor/autopi/units.json"
  printf 'RULE\n' > "$TF/cap-verdict-bind-check"
  local attempt
  for attempt in $(seq 1 10); do
    tick
    command jq -e 'any(.units[] | select(.id=="bind-check") | .history[]; .stage=="supervisor-cap-rule")' \
      "$TF/supervisor/autopi/units.json" >/dev/null && break
  done
  command jq -e 'any(.units[] | select(.id=="bind-check") | .history[]; .stage=="supervisor-cap-rule")' \
    "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: drifted prompt fixture never completed its cap triage round' >&2; exit 1; }
  local q verb
  q="$TF/cap-q-bind-check.md"
  [[ -s "$q" ]] || { echo 'not ok - scheduler.test.sh: cap triage prompt capture missing' >&2; exit 1; }
  # 覆盖生效（q 以漂移版开头）且引擎契约仍随后追加：四动词 + VERDICT 行一个都不能少。
  grep -Fq 'DRIFTED- SIX-ACTION-ONLY' "$q" \
    || { echo 'not ok - scheduler.test.sh: target-config override did not win the prompt; fixture is not exercising the drift' >&2; exit 1; }
  grep -Fq 'VERDICT: CLOSE|RECUT|RULE|FOUNDER' "$q" \
    || { echo 'not ok - scheduler.test.sh: engine cap-triage contract missing from the dispatched prompt (verb drift recurrence)' >&2; exit 1; }
  for verb in CLOSE RECUT RULE FOUNDER; do
    grep -Fq "$verb" "$q" || { echo "not ok - scheduler.test.sh: allowed verdict $verb missing from the cap-triage prompt" >&2; exit 1; }
  done
  grep -Fq 'capTriage' "$q" \
    || { echo 'not ok - scheduler.test.sh: cap-triage mode marker missing from the dispatched prompt' >&2; exit 1; }
  # 契约文件与解析器的动词集一致：文件里的 VERDICT 行就是解析器唯一接受的四个动词。
  grep -Fq 'VERDICT: CLOSE|RECUT|RULE|FOUNDER' "$repo_root/engine/prompts/supervisor-cap-triage.md" \
    || { echo 'not ok - scheduler.test.sh: engine contract file and parser verdict set drifted apart' >&2; exit 1; }
  # 解析器契约直测：收下四个允许动词；拒绝全部六个普通动词（ACTION 行形态与 VERDICT 行形态都要拒）。
  (
    export MAC_AUTOPILOT_ROOT="$TF/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$TF/supervisor" MAC_AUTOPILOT_RUNTIME_DIR="$TF/supervisor/autopi" CODEX_SESSIONS_DIR="$TF/sessions"
    export AGENT_HOME="$TF/agent-home" AUTOPILOT_PAUSE_FILE="$TF/pause" AUTOPILOT_POLICY_SCRIPT="$POLICY_FIXTURE"
    export AP_SYSTEM_TMP="$TF/tmp" AP_SYSTEM_TMP_FS=fixture
    export ZF_GH_REAL_CLI="$TF/bin/gh-real" ZF_TEST_EVIDENCE_LEDGER="$TF/supervisor/test-evidence.jsonl"
    export PATH="$repo_root/engine/gh-shim:$TF/bin:$PATH" AUTOPI_VIEWS_INLINE=true
    export ZF_EXECUTION_MODULE_DIR="$TF/repo/engine"
    export AUTOPI_TEST_LIBRARY_ONLY=true
    source "$TF/repo/engine/mac-autopilot/scheduler.sh"
    verb_report() { # lines of a cap report, the verdict line last
      printf 'REASON: r\nEVIDENCE: e\n'
      local line
      for line in "$@"; do printf '%s\n' "$line"; done
    }
    for verb in CLOSE RECUT RULE FOUNDER; do
      if [[ "$verb" == FOUNDER ]]; then
        verb_report 'QUESTION: one owner question?' "VERDICT: $verb" > "$TF/parse-ok.md"
      else
        verb_report "VERDICT: $verb" > "$TF/parse-ok.md"
      fi
      [[ "$(supervisor_cap_verdict_of "$TF/parse-ok.md")" == "$verb" ]] \
        || { echo "not ok - scheduler.test.sh: parser rejected allowed verdict $verb" >&2; exit 1; }
    done
    for verb in requeue approve park close reroute needs-info; do
      verb_report "ACTION: $verb" > "$TF/parse-bad.md"
      if supervisor_cap_verdict_of "$TF/parse-bad.md" >/dev/null 2>&1; then
        echo "not ok - scheduler.test.sh: parser accepted normal-arbitration verb $verb as a cap verdict" >&2
        exit 1
      fi
      verb_report "VERDICT: $verb" > "$TF/parse-bad.md"
      if supervisor_cap_verdict_of "$TF/parse-bad.md" >/dev/null 2>&1; then
        echo "not ok - scheduler.test.sh: parser accepted VERDICT-line verb $verb from normal arbitration" >&2
        exit 1
      fi
    done
  ) || exit 1
}
sched_run_case supervisor_cap_triage_contract_binding

prepare_jev_f12_fixture() {
  # The mock driver imports engine/ts-judge.mjs, which needs @typesafe-ai/sdk; without it every Jev assertion fails misleadingly (#348).
  (cd "$repo_root" && node --input-type=module -e 'await import("@typesafe-ai/sdk")' >/dev/null 2>&1) \
    || { echo 'not ok - scheduler.test.sh: @typesafe-ai/sdk is not installed; run "npm ci" in the repo root first' >&2; exit 1; }
  command jq '.max_workers=2 | .supervisor_arbiter.enabled=true | .supervisor_arbiter.max_in_flight=1' \
    "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
  mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  export ZF_ROADMAP_TREE_CACHE_FILE="$TF/roadmap-tree.json"
  command jq -cn '{roots:[4630] | map({number:.,title:"fixture issue 4630",state:"open",labels:[],children:[]})}' \
    > "$ZF_ROADMAP_TREE_CACHE_FILE"
  mkdir -p "$TF/repo/engine/prompts" "$TF/agent-home/logs"
  cp "$repo_root/engine/prompts/supervisor-arbiter.md" "$TF/repo/engine/prompts/supervisor-arbiter.md"
  [[ -f "$repo_root/engine/prompts/supervisor-cap-triage.md" ]] \
    && cp "$repo_root/engine/prompts/supervisor-cap-triage.md" "$TF/repo/engine/prompts/supervisor-cap-triage.md"
  export ZF_EXECUTION_MODULE_DIR="$TF/repo/engine"
  # The scheduler reaches the judge through ts-judge.sh (548de8056), which execs the real node, so the node() wrapper below never
  # sees it; the fixture copy of the wrapper runs the mock driver instead.
  printf '%s\n' '#!/usr/bin/env bash' 'exec node "$TYPESAFE_TEST_DRIVER" "$@"' > "$TF/repo/engine/ts-judge.sh"
  printf 'VERDICT: REQUEST-CHANGES\nF1 needs a bounded follow-up\n' > "$TF/supervisor/review-4630.md"
  command jq -n '{units:[{id:"pr-4630",issue:4630,pr:4630,lane:"pr",branch:"agent/issue-4630",stage:"supervisor-review",
    review_report:"review-4630.md",history:[{stage:"supervisor-escalated",result:"two review attempts did not converge",at:"2026-10-27T00:00:00Z"}]}]}' \
    > "$TF/supervisor/autopi/units.json"
  cat > "$TF/jev-driver.mjs" <<'JS'
const { judge } = await import(process.env.TYPESAFE_JUDGE_SCRIPT);
let raw = "";
for await (const chunk of process.stdin) raw += chunk;
const state = JSON.parse(raw);
const response = await judge({
  questionSet: "f12",
  state,
  apiKey: process.env.TYPESAFE_API_KEY,
  file: process.env.TYPESAFE_JUDGE_LOG,
  client: {
    async systemOne() {
        return { answers: { action: { choice: process.env.TYPESAFE_TEST_CANDIDATE, confidence: Number(process.env.TYPESAFE_TEST_CONFIDENCE || 0.95) } } };
    },
  },
});
process.stdout.write(`${JSON.stringify(response)}\n`);
JS
  export TYPESAFE_TEST_MOCK=1
  export TYPESAFE_TEST_DRIVER="$TF/jev-driver.mjs"
  export TYPESAFE_JUDGE_SCRIPT="$repo_root/engine/ts-judge.mjs"
  export TYPESAFE_JUDGE_LOG="$TF/agent-home/logs/ts-judge.jsonl"
  export TYPESAFE_API_KEY=mock-only-key
  touch "$TF/allow-dispatch"
  : > "$TF/codex.calls"
}

sched_case_jev_f12_rollout() {
  # While the shadow sample is immature, the existing Terra action still owns the unit;
  # its result is recorded next to the mocked Jev candidate for this real scheduler tick.
  new_tick_fixture jev-f12-shadow
  prepare_jev_f12_fixture
  export TYPESAFE_TEST_CANDIDATE=requeue
  echo park > "$TF/supervise-action"
  tick
  for attempt in $(seq 1 10); do
    [[ -s "$TYPESAFE_JUDGE_LOG" ]] && break
    tick
  done
  command jq -e '.units[0].stage=="parked" and any(.units[0].history[]; .stage=="supervisor-park")' \
    "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: shadow collection replaced the Terra park action' >&2; exit 1; }
  grep -q -- '-p terra' "$TF/codex.calls" \
    || { echo 'not ok - scheduler.test.sh: immature Jev sample skipped the Terra arbiter' >&2; exit 1; }
  command jq -e 'any(.workers[]; .unit=="pr-4630" and .jev.candidate=="requeue" and .jev.confidence==0.95)' \
    "$TF/supervisor/autopi/workers.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: Jev candidate was not retained with the Terra worker record' >&2; exit 1; }
  command jq -e 'select(.question_set=="f12" and .mode=="shadow" and .baseline=="park" and .candidate=="requeue" and .agreement==false)' \
    "$TYPESAFE_JUDGE_LOG" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: the completed Terra decision was not recorded beside the Jev candidate' >&2; exit 1; }
  # After 20 matching shadow records, a confident bounded action can be applied without dispatching Terra.
  new_tick_fixture jev-f12-adoption
  prepare_jev_f12_fixture
  export TYPESAFE_TEST_CANDIDATE=park
  for index in $(seq 1 20); do
    printf '{"mode":"shadow","question_set":"f12","event_id":"fixture-%s","agreement":true}\n' "$index" >> "$TYPESAFE_JUDGE_LOG"
  done
  tick
  command jq -e '.units[0].stage=="parked" and any(.units[0].history[]; .decision.decision=="TypeSafe Jev: park")' \
    "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: mature Jev park decision was not applied to the unit' >&2; exit 1; }
  [[ ! -s "$TF/codex.calls" ]] \
    || { echo 'not ok - scheduler.test.sh: mature confident Jev action still dispatched a Terra worker' >&2; exit 1; }
  command jq -e 'select(.question_set=="f12" and .mode=="active" and .candidate=="park" and .decision=="park")' \
    "$TYPESAFE_JUDGE_LOG" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: adopted Jev action was not recorded in the decision journal' >&2; exit 1; }
  if grep -Fq 'mock-only-key' "$TYPESAFE_JUDGE_LOG"; then
    echo 'not ok - scheduler.test.sh: API key leaked into the decision journal' >&2
    exit 1
  fi

  # Mature history alone is insufficient: low confidence must still dispatch Terra.
  new_tick_fixture jev-f12-low-confidence
  prepare_jev_f12_fixture
  export TYPESAFE_TEST_CANDIDATE=park TYPESAFE_TEST_CONFIDENCE=0.79
  echo park > "$TF/supervise-action"
  for index in $(seq 1 20); do
    printf '{"mode":"shadow","question_set":"f12","event_id":"fixture-%s","agreement":true}\n' "$index" >> "$TYPESAFE_JUDGE_LOG"
  done
  tick
  grep -q -- '-p terra' "$TF/codex.calls" \
    || { echo 'not ok - scheduler.test.sh: low confidence Jev action bypassed the Terra arbiter' >&2; exit 1; }
  command jq -e 'any(.workers[]; .unit=="pr-4630" and .jev.candidate=="park" and .jev.confidence==0.79 and .jev.rollout_ready==true)' \
    "$TF/supervisor/autopi/workers.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: low-confidence Jev answer was not retained for its Terra comparison' >&2; exit 1; }

  # A mature recut recommendation respects the existing no-PR recut guard for this PR-backed unit.
  new_tick_fixture jev-f12-recut-pr
  prepare_jev_f12_fixture
  export TYPESAFE_TEST_CANDIDATE=recut TYPESAFE_TEST_CONFIDENCE=0.95
  for index in $(seq 1 20); do
    printf '{"mode":"shadow","question_set":"f12","event_id":"fixture-%s","agreement":true}\n' "$index" >> "$TYPESAFE_JUDGE_LOG"
  done
  tick
  command jq -e '.units[0].stage=="parked" and (.units[0].note | contains("already has PR #4630"))
    and any(.units[0].history[]; .decision.decision=="TypeSafe Jev: recut")' \
    "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: Jev recut bypassed the existing PR guard or lost its decision record' >&2; exit 1; }
  command jq -e 'select(.question_set=="f12" and .mode=="active" and .candidate=="recut")' \
    "$TYPESAFE_JUDGE_LOG" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: Jev recut adoption was not journaled' >&2; exit 1; }
  [[ ! -s "$TF/codex.calls" ]] \
    || { echo 'not ok - scheduler.test.sh: mature Jev recut dispatched a Terra worker despite the PR guard' >&2; exit 1; }

  # A mature Jev candidate must not replace the required final cap-triage arbiter run.
  new_tick_fixture jev-f12-cap-triage
  prepare_jev_f12_fixture
  export TYPESAFE_TEST_CANDIDATE=park TYPESAFE_TEST_CONFIDENCE=0.99
  command jq --argjson h "$(cap_triage_history)" '.units[0].history=$h' \
    "$TF/supervisor/autopi/units.json" > "$TF/units.tmp" && mv "$TF/units.tmp" "$TF/supervisor/autopi/units.json"
  printf 'CLOSE\n' > "$TF/cap-verdict-pr-4630"
  for index in $(seq 1 20); do
    printf '{"mode":"shadow","question_set":"f12","event_id":"cap-fixture-%s","agreement":true}\n' "$index" >> "$TYPESAFE_JUDGE_LOG"
  done
  for attempt in $(seq 1 10); do
    tick
    command jq -e '.units[0].stage=="closed"' "$TF/supervisor/autopi/units.json" >/dev/null && break
  done
  command jq -e '.units[0].stage=="closed" and any(.units[0].history[]; .stage=="supervisor-cap-close")' \
    "$TF/supervisor/autopi/units.json" >/dev/null \
    || { echo 'not ok - scheduler.test.sh: mature Jev candidate bypassed final cap triage' >&2; exit 1; }
  grep -q -- '-p terra' "$TF/codex.calls" \
    || { echo 'not ok - scheduler.test.sh: cap triage did not dispatch its configured arbiter profile' >&2; exit 1; }
  unset TYPESAFE_TEST_MOCK TYPESAFE_TEST_DRIVER TYPESAFE_JUDGE_SCRIPT TYPESAFE_JUDGE_LOG TYPESAFE_API_KEY TYPESAFE_TEST_CANDIDATE TYPESAFE_TEST_CONFIDENCE
}
sched_run_case jev_f12_rollout

sched_case_tracker_parent_intake() {
# #4279 regression: a no-label predecessor with an open native child is sent
# to triage during a real tick and never becomes an implement unit.
new_tick_fixture tracker-parent-intake
mkdir -p "$TF/issues"
command jq '.max_workers=1 | .release_train.enabled=false | .issue_intake={enabled:true,max_upstream:2,max_ready:30,labels:["pipeline-system"],product_labels:["ready-for-agent"]}' \
  "$tick_template" > "$TF/supervisor/autopi/config.json"
command jq -n '{units:[{id:"issue-4278",issue:4278,lane:"pr",stage:"blocked-external",blocked_on:4279,history:[]}]}' \
  > "$TF/supervisor/autopi/units.json"
command jq -n '{number:4279,title:"Runtime scheduler migration",body:"Migrate the background runtime from polling to Runtime.",state:"OPEN",labels:[{name:"ready-for-agent"}]}' \
  > "$TF/issues/4279.json"
command jq '. + {createdAt:"2026-10-29T00:00:00Z",updatedAt:"2026-10-29T00:00:00Z",author:{login:"fixture"}}' \
  "$TF/issues/4279.json" > "$TF/intake-issues.json"
command jq '. + {blockedBy:{nodes:[]},subIssues:{totalCount:1,nodes:[{number:4280,state:"OPEN"}]},subIssuesSummary:{total:1,completed:0}}' \
  "$TF/issues/4279.json" > "$TF/intake-issue-context.json"
printf '%s\n' '[{"number":4280,"title":"Runtime migration child","state":"open"}]' > "$TF/sub-issues-4279.json"
seed_roadmap_tree 4279
tick
command jq -e 'all(.units[]; .issue != 4279)' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo 'scheduler.test.sh: #4279 was registered as an implement unit' >&2; exit 1; }
grep -Fq 'issue(number: 4279)' "$TF/calls" && grep -Fq 'subIssues(first: 100)' "$TF/calls" \
  || { echo "scheduler.test.sh: #4279 native sub-issues were not checked: $(grep -F 'api graphql' "$TF/calls" || true)" >&2; exit 1; }
grep -Eq '^issue edit 4279 --repo [^ ]+ .*--remove-label ready-for-agent .*--add-label needs-triage$' "$TF/actions" \
  || { echo "scheduler.test.sh: #4279 stage transition did not remove ready-for-agent and apply needs-triage: $(cat "$TF/actions")" >&2; exit 1; }
grep -Fq 'intake issue #4279 -> needs-triage (parent: has GitHub sub-issues)' "$TF/supervisor/autopi/scheduler.log" \
  || { echo 'scheduler.test.sh: parent disposition was not recorded in the tick log' >&2; exit 1; }

# A failed parent label write backs off per issue: one log line per step, growing delay, cleared on success.
new_tick_fixture parent-label-backoff
mkdir -p "$TF/issues"
command jq '.max_workers=1 | .release_train.enabled=false | .issue_intake={enabled:true,max_upstream:2,max_ready:30,labels:["pipeline-system"],product_labels:["ready-for-agent"]}' \
  "$template" > "$TF/supervisor/autopi/config.json"
command jq -n '{units:[{id:"issue-4278",issue:4278,lane:"pr",stage:"blocked-external",blocked_on:4279,history:[]}]}' \
  > "$TF/supervisor/autopi/units.json"
command jq -n '{number:4279,title:"Runtime scheduler migration",body:"Migrate the background runtime from polling to Runtime.",state:"OPEN",labels:[{name:"ready-for-agent"}]}' \
  > "$TF/issues/4279.json"
command jq '. + {createdAt:"2026-10-29T00:00:00Z",updatedAt:"2026-10-29T00:00:00Z",author:{login:"fixture"}}' \
  "$TF/issues/4279.json" > "$TF/intake-issues.json"
command jq '. + {blockedBy:{nodes:[]},subIssues:{totalCount:1,nodes:[{number:4280,state:"OPEN"}]},subIssuesSummary:{total:1,completed:0}}' \
  "$TF/issues/4279.json" > "$TF/intake-issue-context.json"
printf '%s\n' '[{"number":4280,"title":"Runtime migration child","state":"open"}]' > "$TF/sub-issues-4279.json"
seed_roadmap_tree 4279
echo 4279 > "$TF/fail-issue-edit"
parent_held_lines() { grep -c 'intake issue #4279 held: parent detected but needs-triage label update failed' "$TF/supervisor/autopi/scheduler.log" || true; }
tick; tick
[[ "$(parent_held_lines)" == 1 ]] \
  || { echo "scheduler.test.sh: failed parent label write was not logged exactly once across ticks: $(parent_held_lines)" >&2; exit 1; }
grep -Fq 'attempt 1, retry in 300s' "$TF/supervisor/autopi/scheduler.log" \
  || { echo 'scheduler.test.sh: first backoff step was not logged' >&2; exit 1; }
command jq -e '.intake_parent_retry["4279"].fails == 1' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo 'scheduler.test.sh: parent label failure was not recorded in the ledger' >&2; exit 1; }
command jq '.intake_parent_retry["4279"].next_at = 0' "$TF/supervisor/autopi/units.json" > "$TF/units.tmp" && mv "$TF/units.tmp" "$TF/supervisor/autopi/units.json"
tick
grep -Fq 'attempt 2, retry in 600s' "$TF/supervisor/autopi/scheduler.log" \
  || { echo 'scheduler.test.sh: second backoff step did not double the delay' >&2; exit 1; }
command jq '.intake_parent_retry["4279"].next_at = 0' "$TF/supervisor/autopi/units.json" > "$TF/units.tmp" && mv "$TF/units.tmp" "$TF/supervisor/autopi/units.json"
tick
grep -Fq 'attempt 3, retry in 1200s' "$TF/supervisor/autopi/scheduler.log" \
  || { echo 'scheduler.test.sh: third failed parent label write stopped retrying' >&2; exit 1; }
command jq -e '.intake_parent_retry["4279"].escalated == true' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo 'scheduler.test.sh: third failed parent label write was not marked escalated' >&2; exit 1; }
[[ "$(grep -c 'INTAKE-PARENT-LABEL-FAILED issue=#4279 ' "$TF/agent-home/logs/head-watch.alerts")" == 1 ]] \
  || { echo 'scheduler.test.sh: parent label failure did not alert the session once' >&2; exit 1; }
command jq '.intake_parent_retry["4279"].next_at = 0' "$TF/supervisor/autopi/units.json" > "$TF/units.tmp" && mv "$TF/units.tmp" "$TF/supervisor/autopi/units.json"
tick
grep -Fq 'attempt 4, retry in 2400s' "$TF/supervisor/autopi/scheduler.log" \
  || { echo 'scheduler.test.sh: parent label retries stopped after escalation' >&2; exit 1; }
[[ "$(grep -c 'INTAKE-PARENT-LABEL-FAILED issue=#4279 ' "$TF/agent-home/logs/head-watch.alerts")" == 1 ]] \
  || { echo 'scheduler.test.sh: repeated parent label failures duplicated the session alert' >&2; exit 1; }
rm -f "$TF/fail-issue-edit"
command jq '.intake_parent_retry["4279"].next_at = 0' "$TF/supervisor/autopi/units.json" > "$TF/units.tmp" && mv "$TF/units.tmp" "$TF/supervisor/autopi/units.json"
tick
command jq -e '(.intake_parent_retry // {}) | has("4279") | not' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo 'scheduler.test.sh: backoff entry survived a successful parent label write' >&2; exit 1; }
grep -Fq 'intake issue #4279 -> needs-triage (parent: has GitHub sub-issues)' "$TF/supervisor/autopi/scheduler.log" \
  || { echo 'scheduler.test.sh: parent label write did not succeed after the failure cleared' >&2; exit 1; }

# An unverifiable parent check (rc 2: no sub-issue fixture, so the lookup fails) backs off, then parks the issue
# for triage on the third failed check instead of deferring every tick.
new_tick_fixture parent-unverified-cap
mkdir -p "$TF/issues"
command jq '.max_workers=1 | .release_train.enabled=false | .issue_intake={enabled:true,max_upstream:2,max_ready:30,labels:["pipeline-system"],product_labels:["ready-for-agent"]}' \
  "$template" > "$TF/supervisor/autopi/config.json"
command jq -n '{units:[{id:"issue-4278",issue:4278,lane:"pr",stage:"blocked-external",blocked_on:4279,history:[]}]}' \
  > "$TF/supervisor/autopi/units.json"
command jq -n '{number:4279,title:"Runtime scheduler migration",body:"- [ ] #4280",state:"OPEN",labels:[{name:"ready-for-agent"}]}' \
  > "$TF/issues/4279.json"
command jq '. + {createdAt:"2026-10-29T00:00:00Z",updatedAt:"2026-10-29T00:00:00Z",author:{login:"fixture"}}' \
  "$TF/issues/4279.json" > "$TF/intake-issues.json"
seed_roadmap_tree 4279
parent_unverified_lines() { grep -c 'intake issue #4279 deferred: could not verify parent status rc=2 step=' "$TF/supervisor/autopi/scheduler.log" || true; }
tick
[[ "$(parent_unverified_lines)" == 1 ]] \
  || { echo "scheduler.test.sh: rc 2 parent check was not logged with its rc: $(cat "$TF/supervisor/autopi/scheduler.log")" >&2; exit 1; }
command jq -e '.intake_parent_retry["4279"].fails == 1' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo 'scheduler.test.sh: first unverified parent check was not recorded in the ledger' >&2; exit 1; }
command jq '.intake_parent_retry["4279"].next_at = 0' "$TF/supervisor/autopi/units.json" > "$TF/units.tmp" && mv "$TF/units.tmp" "$TF/supervisor/autopi/units.json"
tick
command jq -e '.intake_parent_retry["4279"].fails == 2' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo 'scheduler.test.sh: second unverified parent check was not recorded' >&2; exit 1; }
command jq '.intake_parent_retry["4279"].next_at = 0' "$TF/supervisor/autopi/units.json" > "$TF/units.tmp" && mv "$TF/units.tmp" "$TF/supervisor/autopi/units.json"
tick
grep -Eq '^issue edit 4279 --repo [^ ]+ .*--remove-label ready-for-agent .*--add-label needs-triage$' "$TF/actions" \
  || { echo "scheduler.test.sh: third unverified parent check did not route #4279 to needs-triage: $(cat "$TF/actions")" >&2; exit 1; }
grep -Fq 'intake issue #4279 -> needs-triage (parent status unverified after 3 attempts, rc=2, step=' "$TF/supervisor/autopi/scheduler.log" \
  || { echo 'scheduler.test.sh: capped parent check did not log its needs-triage disposition' >&2; exit 1; }
command jq -e '(.intake_parent_retry // {}) | has("4279") | not' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo 'scheduler.test.sh: capped parent check left its backoff entry behind' >&2; exit 1; }

# A parent check that answers 1 (leaf) clears a backoff entry left by earlier unverified checks.
new_tick_fixture parent-leaf-clears-unverified
mkdir -p "$TF/issues"
command jq '.max_workers=1 | .implement_cap=0 | .release_train.enabled=false | .issue_intake={enabled:true,max_upstream:2,max_ready:30,labels:["pipeline-system"],product_labels:["ready-for-agent"]}' \
  "$template" > "$TF/supervisor/autopi/config.json"
command jq -n '{units:[{id:"issue-4278",issue:4278,lane:"pr",stage:"blocked-external",blocked_on:4279,history:[]}]}' \
  > "$TF/supervisor/autopi/units.json"
command jq -n '{number:4279,title:"Runtime scheduler migration",body:"Migrate the background runtime from polling to Runtime.",state:"OPEN",labels:[{name:"ready-for-agent"}]}' \
  > "$TF/issues/4279.json"
command jq '. + {createdAt:"2026-10-29T00:00:00Z",updatedAt:"2026-10-29T00:00:00Z",author:{login:"fixture"}}' \
  "$TF/issues/4279.json" > "$TF/intake-issues.json"
seed_roadmap_tree 4279
printf '%s\n' '[]' > "$TF/sub-issues-4279.json"
command jq '.intake_parent_retry = {"4279": {fails: 2, next_at: 0}}' "$TF/supervisor/autopi/units.json" > "$TF/units.tmp" && mv "$TF/units.tmp" "$TF/supervisor/autopi/units.json"
tick
command jq -e '(.intake_parent_retry // {}) | has("4279") | not' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo 'scheduler.test.sh: a leaf parent check (rc 1) did not clear the unverified backoff entry' >&2; exit 1; }

# A roadmap container cannot take an active stage; intake records it as a tracker.
new_tick_fixture roadmap-container-parent-intake
mkdir -p "$TF/issues" "$TF/repo/engine"
command jq '.max_workers=1 | .release_train.enabled=false | .issue_intake={enabled:true,max_upstream:2,max_ready:30,labels:["pipeline-system"],product_labels:["ready-for-agent"]}' \
  "$tick_template" > "$TF/supervisor/autopi/config.json"
command jq -n '{units:[{id:"issue-4278",issue:4278,lane:"pr",stage:"blocked-external",blocked_on:4279,history:[]}]}' \
  > "$TF/supervisor/autopi/units.json"
command jq -n '{number:4279,title:"Runtime pilot spec, ADR-1",body:"Prepare the pilot",state:"OPEN",labels:[{name:"ready-for-agent"}]}' \
  > "$TF/issues/4279.json"
command jq '. + {createdAt:"2026-10-29T00:00:00Z",updatedAt:"2026-10-29T00:00:00Z",author:{login:"fixture"}}' \
  "$TF/issues/4279.json" > "$TF/intake-issues.json"
command jq '.switches["roadmap-order"]=true | .roles.advisor.disabled = false' "$repo_root/engine/model-policy.default.json" > "$TF/model-policy.json"
mkdir -p "$TF/agent-home"
export AGENT_HOME="$TF/agent-home" MODEL_POLICY_FILE="$TF/model-policy.json" \
  ZF_EXECUTION_MODULE_DIR="$TF/repo/engine" \
  ZF_ROADMAP_TREE_CACHE_FILE="$TF/roadmap-tree.json"
command jq -cn '{roots:[{number:4279,title:"Runtime parent",state:"open",labels:[],children:[{number:4280,title:"Open child",state:"open",labels:[],children:[]}]}]}' \
  > "$ZF_ROADMAP_TREE_CACHE_FILE"
tick
command jq -e 'all(.units[]; .issue != 4279)' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo 'scheduler.test.sh: roadmap container was registered as an implement unit' >&2; exit 1; }
command jq -e '.state == "tracker" and .tracker_parent == true' "$TF/agent-home/state/4279.json" >/dev/null \
  || { echo 'scheduler.test.sh: roadmap container did not enter tracker state' >&2; exit 1; }
tracker_edit="$(grep -E '^issue edit 4279 --repo ' "$TF/actions" || true)"
[[ "$(grep -Ec '^issue edit 4279 --repo ' "$TF/actions")" == 1 ]] \
  || { echo "scheduler.test.sh: tracker transition did not make exactly one issue edit: $(cat "$TF/actions")" >&2; exit 1; }
[[ "$tracker_edit" == *'--remove-label ready-for-agent'* && "$tracker_edit" == *'--add-label tracker'* && "$tracker_edit" != *'--add-label ready-for-agent'* ]] \
  || { echo "scheduler.test.sh: tracker transition did not replace the lane label with its container marker: $tracker_edit" >&2; exit 1; }
grep -Fq 'intake issue #4279 -> tracker (roadmap container parent: spec/ADR pilot)' "$TF/supervisor/autopi/scheduler.log" \
  || { echo 'scheduler.test.sh: roadmap container tracker disposition was not logged' >&2; exit 1; }
}
sched_run_case tracker_parent_intake

sched_case_m5_intake() {
# M5 生效即验收（#4501）：验收块没有 live-event 项的 pipeline-system 票在收单时退回补写
# （needs-info + 补写说明，不派单元）；验收块合法的票派发时把块存进 unit 记录。
new_tick_fixture m5-intake
mkdir -p "$TF/issues" "$TF/repo/engine/state" "$TF/agent-home"
command jq '.max_workers=1 | .release_train.enabled=false | .supervisor_arbiter.enabled=false | .issue_intake={enabled:true,max_upstream:2,max_ready:30,labels:["pipeline-system"],product_labels:["ready-for-agent"]}' \
  "$tick_template" > "$TF/supervisor/autopi/config.json"
cp "$repo_root/engine/state/mechanism-registry.json" "$TF/repo/engine/state/mechanism-registry.json"
missing_body="$(printf '描述正文。\n\n```json\n%s\n```\n' '{"acceptance":[{"id":"tick","desc":"no live event here"}]}')"
command jq -n --arg body "$missing_body" '{number:4281,title:"pipeline ticket without live-event",body:$body,state:"OPEN",labels:[{name:"pipeline-system"},{name:"ready-for-agent"}]}' \
  > "$TF/issues/4281.json"
cp "$TF/issues/4281.json" "$TF/intake-issue.json"
printf '%s\n' '[]' > "$TF/sub-issues-4281.json"
seed_roadmap_tree 4281
tick
command jq -e 'all(.units[]; .issue != 4281)' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo 'not ok - scheduler.test.sh: M5 intake dispatched a unit for a ticket without live-event' >&2; exit 1; }
grep -Eq '^issue edit 4281 --repo [^ ]+ .*--remove-label ready-for-agent .*--add-label needs-info$' "$TF/actions" \
  || { echo "not ok - scheduler.test.sh: M5 return did not relabel needs-info: $(grep ' 4281 ' "$TF/actions" || true)" >&2
       echo "actions: $(cat "$TF/actions" || true)" >&2
       echo "scheduler.log: $(grep -E 'intake|m5|live-event' "$TF/supervisor/autopi/scheduler.log" || true)" >&2
       tail -c 1500 "$TF/tick.out" >&2
       exit 1; }
grep -Fq 'issue comment 4281 --repo example-maintainer/example-repo' "$TF/actions" \
  && grep -Fq 'M5 生效即验收' "$TF/actions" \
  && grep -Fq '补写该验收项和登记机制后，重新加 ready-for-agent 标签。' "$TF/actions" \
  || { echo 'not ok - scheduler.test.sh: M5 return did not explain the missing live-event item' >&2; exit 1; }
grep -Fq 'intake issue #4281 -> needs-info (M5 live-event missing)' "$TF/supervisor/autopi/scheduler.log" \
  || { echo 'not ok - scheduler.test.sh: M5 return was not logged' >&2; exit 1; }

new_tick_fixture m5-intake-valid
mkdir -p "$TF/issues" "$TF/repo/engine/state" "$TF/agent-home"
command jq '.max_workers=1 | .release_train.enabled=false | .supervisor_arbiter.enabled=false | .issue_intake={enabled:true,max_upstream:2,max_ready:30,labels:["pipeline-system"],product_labels:["ready-for-agent"]}' \
  "$tick_template" > "$TF/supervisor/autopi/config.json"
cp "$repo_root/engine/state/mechanism-registry.json" "$TF/repo/engine/state/mechanism-registry.json"
valid_acc="$(command jq -cn '{acceptance:[
  {id:"tick-close",desc:"tick 测试：落地后，事件没出现时不关票；事件出现后关票，并附上证据",passes:false},
  {id:"tamper",desc:"tick 测试：worker 改了验收块，拒绝关票并转交 supervisor",passes:false},
  {id:"timeout",desc:"tick 测试：超过沉默上限仍未出现事件，转交 supervisor",passes:false},
  {id:"live-event",desc:"生产事件：本 spec 下的其他票，按这个流程由调度器根据生产事件关闭",passes:false}
]}')"
valid_body="$(printf '正文。\n\n```json\n%s\n```\n' "$valid_acc")"
command jq -n --arg body "$valid_body" '{number:4282,title:"pipeline ticket with live-event",body:$body,state:"OPEN",labels:[{name:"pipeline-system"},{name:"ready-for-agent"}]}' \
  > "$TF/issues/4282.json"
cp "$TF/issues/4282.json" "$TF/intake-issue.json"
printf '%s\n' '[]' > "$TF/sub-issues-4282.json"
seed_roadmap_tree 4282
touch "$TF/allow-dispatch" "$TF/worker-alive"
tick
command jq -e --argjson acc "$valid_acc" 'any(.units[]; .issue == 4282 and .acceptance == $acc)' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo "not ok - scheduler.test.sh: acceptance block was not stored on the dispatched unit: $(command jq -c '.units[] | select(.issue==4282)' "$TF/supervisor/autopi/units.json")" >&2; exit 1; }

new_tick_fixture m5-intake-unbound
mkdir -p "$TF/issues" "$TF/repo/engine/state" "$TF/agent-home"
command jq '.max_workers=1 | .release_train.enabled=false | .supervisor_arbiter.enabled=false | .issue_intake={enabled:true,max_upstream:2,max_ready:30,labels:["pipeline-system"],product_labels:["ready-for-agent"]}' \
  "$tick_template" > "$TF/supervisor/autopi/config.json"
cp "$repo_root/engine/state/mechanism-registry.json" "$TF/repo/engine/state/mechanism-registry.json"
unbound_acc="$(command jq -cn '{acceptance:[{id:"live-event",desc:"生产事件",event:"missing-mechanism"}]}')"
unbound_body="$(printf '正文。\n\n```json\n%s\n```\n' "$unbound_acc")"
command jq -n --arg body "$unbound_body" '{number:4283,title:"pipeline ticket with unregistered event",body:$body,state:"OPEN",labels:[{name:"pipeline-system"},{name:"ready-for-agent"}]}' \
  > "$TF/issues/4283.json"
cp "$TF/issues/4283.json" "$TF/intake-issue.json"
printf '%s\n' '[]' > "$TF/sub-issues-4283.json"
seed_roadmap_tree 4283
tick
command jq -e 'all(.units[]; .issue != 4283)' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo 'not ok - scheduler.test.sh: M5 intake dispatched a ticket with an unregistered event' >&2; exit 1; }
grep -Eq '^issue edit 4283 --repo [^ ]+ .*--add-label needs-info$' "$TF/actions" \
  || { echo 'not ok - scheduler.test.sh: unregistered M5 event was not returned to needs-info' >&2; exit 1; }
grep -Fq 'acceptance_item_ids' "$TF/actions" \
  || { echo 'not ok - scheduler.test.sh: unregistered M5 event return omitted repair guidance' >&2; exit 1; }
}
sched_run_case m5_intake

sched_case_m5_live_event_close() {
# M5 生效即验收（#4501）：验收块带 live-event 项的直落单落地后不关票（等待生产事件，
# inbox 显示已落地、待生效）；没有 live-event 项的单保持落地即关；登记事件出现后
# 关票并附证据行。
new_tick_fixture m5-live-event-close
mkdir -p "$TF/issues" "$TF/repo/engine/state" "$TF/agent-home"
command jq '.release_train.enabled=false | .supervisor_arbiter.enabled=false' "$tick_template" > "$TF/supervisor/autopi/config.json"
cp "$repo_root/engine/state/mechanism-registry.json" "$TF/repo/engine/state/mechanism-registry.json"
acc="$(command jq -cn '{acceptance:[
  {id:"tick-close",desc:"tick 测试：落地后，事件没出现时不关票；事件出现后关票，并附上证据",passes:false},
  {id:"tamper",desc:"tick 测试：worker 改了验收块，拒绝关票并转交 supervisor",passes:false},
  {id:"timeout",desc:"tick 测试：超过沉默上限仍未出现事件，转交 supervisor",passes:false},
  {id:"live-event",desc:"生产事件：本 spec 下的其他票，按这个流程由调度器根据生产事件关闭",passes:false}
]}')"
issue_body="$(printf '正文。\n\n```json\n%s\n```\n' "$acc")"
git -C "$TF/repo" init -q
git -C "$TF/repo" config user.name "scheduler test"
git -C "$TF/repo" config user.email "scheduler-test@example.invalid"
git -C "$TF/repo" add .
git -C "$TF/repo" commit -q -m '[skip ci] feat: M5 close evidence #4501 #4505 #4506'
m5_land_sha="$(git -C "$TF/repo" rev-parse HEAD)"
git -C "$TF/repo" update-ref refs/remotes/origin/main "$m5_land_sha"
printf '%s\n' "$m5_land_sha" > "$TF/main-sha"
touch "$TF/real-rule-git" "$TF/aged-head-readable"
MAIN_HEAD="$m5_land_sha"
old_landed_at="$(date -u -d '5 minutes ago' +%Y-%m-%dT%H:%M:%SZ)"
unlinked_land_sha="$m5_land_sha"
plain_land_sha="$(printf '%040x' 778)"
command jq -n --arg acc "$acc" --arg sha "$m5_land_sha" --arg at "$old_landed_at" --arg unlinked "$unlinked_land_sha" '{units:[
  {id:"issue-4501",issue:4501,lane:"direct-main",branch:"agent/auto-issue-4501",stage:"landing",acceptance:($acc|fromjson),history:[]},
  {id:"issue-4496",issue:4496,lane:"direct-main",branch:"agent/auto-issue-4496",stage:"landing",history:[]},
  {id:"issue-4505",issue:4505,lane:"direct-main",branch:"agent/auto-issue-4505",stage:"awaiting-live-event",landed_at:$at,land_sha:$sha,acceptance:($acc|fromjson),history:[]},
  {id:"issue-4504",issue:4504,lane:"direct-main",branch:"agent/auto-issue-4504",stage:"awaiting-live-event",landed_at:$at,land_sha:$unlinked,acceptance:($acc|fromjson),history:[]},
  {id:"issue-4506",issue:4506,lane:"direct-main",branch:"agent/auto-issue-4506",stage:"awaiting-live-event",landed_at:$at,land_sha:$sha,acceptance:($acc|fromjson),history:[]}]}' \
  > "$TF/supervisor/autopi/units.json"
command jq -n --arg body "$issue_body" '{number:4501,title:"M5 ticket",body:$body,state:"OPEN",labels:[]}' > "$TF/issues/4501.json"
command jq -n '{number:4496,title:"plain ticket",body:"no acceptance block",state:"OPEN",labels:[]}' > "$TF/issues/4496.json"
command jq -n --arg body "$issue_body" '{number:4505,title:"M5 already-closed ticket",body:$body,state:"CLOSED",labels:[]}' > "$TF/issues/4505.json"
command jq -n --arg body "$issue_body" '{number:4504,title:"M5 invalid-close-evidence ticket",body:$body,state:"OPEN",labels:[]}' > "$TF/issues/4504.json"
printf 'LANDED %s\n' "$m5_land_sha" > "$TF/supervisor/land-4501.md"
printf 'LANDED %s\n' "$plain_land_sha" > "$TF/supervisor/land-4496.md"
command jq -n '{workers:[
  {pid:999999901,unit:"issue-4501",type:"land",log:"land-4501.worker.log",report:"land-4501.md",started:"2026-10-29T00:00:00Z",harvested:false},
  {pid:999999902,unit:"issue-4496",type:"land",log:"land-4496.worker.log",report:"land-4496.md",started:"2026-10-29T00:00:00Z",harvested:false}]}' \
  > "$TF/supervisor/autopi/workers.json"
tick
command jq -e --arg sha "$m5_land_sha" '.units[] | select(.id=="issue-4501") | .stage=="awaiting-live-event" and (.landed_at|type=="string") and .land_sha==$sha' \
  "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo "not ok - scheduler.test.sh: landed live-event unit did not enter the wait stage: $(command jq -c '.units[] | select(.id=="issue-4501")' "$TF/supervisor/autopi/units.json")" >&2; exit 1; }
grep -Fq "live-event wait unit=issue-4501 issue=4501 sha=$m5_land_sha 已落地、待生效" "$TF/supervisor/autopi/scheduler.log" \
  || { echo 'not ok - scheduler.test.sh: wait transition was not logged' >&2; exit 1; }
grep -Fq 'live-event-wait issue=#4501 status=已落地、待生效' "$TF/agent-home/supervisor-inbox" \
  || { echo 'not ok - scheduler.test.sh: supervisor inbox missing the landed-awaiting-event note' >&2; exit 1; }
if grep -Eq '^issue close 4501 ' "$TF/actions"; then
  echo 'not ok - scheduler.test.sh: ticket closed before the registered event appeared' >&2; exit 1
fi
command jq -e '.units[] | select(.id=="issue-4496") | .stage=="landed"' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo 'not ok - scheduler.test.sh: unit without live-event item did not keep the landed stage' >&2; exit 1; }
grep -Eq '^issue close 4496 ' "$TF/actions" \
  || { echo 'not ok - scheduler.test.sh: unit without live-event item was not closed immediately' >&2; exit 1; }
landed_at="$(command jq -r '.units[] | select(.id=="issue-4501") | .landed_at' "$TF/supervisor/autopi/units.json")"
event_epoch=$(( $(date -u -d "$landed_at" +%s) + 1 ))
event_line="[$(date -u -d "@$event_epoch" +%Y-%m-%dT%H:%M:%SZ)] live-event close issue=99 unit=issue-99 event=factory-m5-live-event-close evidence=fixture-firing"
printf '%s\n' "$event_line" >> "$TF/supervisor/autopi/scheduler.log"
existing_comment="结案：已落地 ${m5_land_sha}（direct-main 车道）并观测到登记的生产事件 factory-m5-live-event-close。证据：$event_line"
command jq -n --arg body "$issue_body" --arg comment "$existing_comment" '{number:4506,title:"M5 evidence comment already attached",body:$body,state:"CLOSED",labels:[],comments:[{body:$comment}]}' \
  > "$TF/issues/4506.json"
tick
command jq -e '.units[] | select(.id=="issue-4501") | .stage=="closed" and .acceptance!=null' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo "not ok - scheduler.test.sh: observed event did not close the ticket: $(command jq -c '.units[] | select(.id=="issue-4501")' "$TF/supervisor/autopi/units.json")" >&2; exit 1; }
command jq -e --argjson acc "$acc" '.units[] | select(.id=="issue-4501") | .acceptance==$acc' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo 'not ok - scheduler.test.sh: unit changed the immutable issue acceptance block' >&2; exit 1; }
grep -Fq 'live-event close issue=4501 unit=issue-4501 event=factory-m5-live-event-close' "$TF/supervisor/autopi/scheduler.log" \
  || { echo 'not ok - scheduler.test.sh: the M5 close event line was not logged' >&2; exit 1; }
m5_close_line="$(grep -E '^issue close 4501 ' "$TF/actions" | head -1)"
[[ "$m5_close_line" == *"结案：已落地 ${m5_land_sha}（direct-main 车道）并观测到登记的生产事件 factory-m5-live-event-close"* ]] \
  || { echo "not ok - scheduler.test.sh: close comment lacks the event evidence: $m5_close_line" >&2; exit 1; }
[[ "$m5_close_line" == *'evidence=fixture-firing'* ]] \
  || { echo "not ok - scheduler.test.sh: close comment lacks the observed evidence line: $m5_close_line" >&2; exit 1; }
command jq -e '.units[] | select(.id=="issue-4505") | .stage=="closed"' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo 'not ok - scheduler.test.sh: already-closed issue did not receive event closure evidence' >&2; exit 1; }
grep -Fq 'issue comment 4505 --repo example-maintainer/example-repo --body 结案：已落地' "$TF/actions" \
  || { echo 'not ok - scheduler.test.sh: already-closed issue is missing its evidence comment' >&2; exit 1; }
command jq -e '.units[] | select(.id=="issue-4504") | .stage=="supervisor-review"' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo 'not ok - scheduler.test.sh: invalid issue-linked SHA did not go to supervisor' >&2; exit 1; }
if grep -Eq '^issue close 4504 ' "$TF/actions"; then
  echo 'not ok - scheduler.test.sh: ticket without issue-linked main SHA was closed' >&2; exit 1
fi
command jq -e '.units[] | select(.id=="issue-4506") | .stage=="closed"' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo 'not ok - scheduler.test.sh: existing event evidence did not make closure retry idempotent' >&2; exit 1; }
if grep -Eq '^issue comment 4506 ' "$TF/actions"; then
  echo 'not ok - scheduler.test.sh: retry duplicated an existing event evidence comment' >&2; exit 1
fi
}
sched_run_case m5_live_event_close

sched_case_m5_live_event_tamper() {
# M5（#4501）：关票前对比当前验收块与存档；worker 改过验收项就拒绝关票并转 supervisor。
new_tick_fixture m5-live-event-tamper
mkdir -p "$TF/issues" "$TF/repo/engine/state" "$TF/agent-home"
command jq '.release_train.enabled=false | .supervisor_arbiter.enabled=false' "$tick_template" > "$TF/supervisor/autopi/config.json"
cp "$repo_root/engine/state/mechanism-registry.json" "$TF/repo/engine/state/mechanism-registry.json"
acc="$(command jq -cn '{acceptance:[{id:"live-event",desc:"生产事件",event:"factory-m5-live-event-close"}]}')"
# 单元存档的是原始验收块；worker 落地后把 issue 正文里的块改宽了（passes 也翻成 true）
tampered_body="$(printf 'worker 改宽验收。\n\n```json\n%s\n```\n' '{"acceptance":[{"id":"live-event","desc":"放宽了的验收","event":"factory-m5-live-event-close","passes":true}]}')"
m5_tamper_sha="$(printf '%040x' 779)"
command jq -n --arg acc "$acc" '{units:[
  {id:"issue-4502",issue:4502,lane:"direct-main",branch:"agent/auto-issue-4502",stage:"awaiting-live-event",landed_at:"'"$(date -u +%Y-%m-%dT%H:%M:%SZ)"'",land_sha:"'"$m5_tamper_sha"'",acceptance:($acc|fromjson),history:[]}]}' \
  > "$TF/supervisor/autopi/units.json"
command jq -n --arg body "$tampered_body" '{number:4502,title:"M5 tamper target",body:$body,state:"OPEN",labels:[]}' > "$TF/issues/4502.json"
printf '[%s] live-event close issue=98 unit=issue-98 event=factory-m5-live-event-close evidence=fixture-firing\n' \
  "$(date -u -d '+1 second' +%Y-%m-%dT%H:%M:%SZ)" > "$TF/supervisor/autopi/scheduler.log"
tick
command jq -e 'any(.units[] | select(.id=="issue-4502") | .history[]?; .stage=="supervisor-escalated" and ((.result // "") | contains("验收块")))' \
  "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo "not ok - scheduler.test.sh: tampered acceptance block did not escalate to the supervisor: $(command jq -c '.units[] | select(.id=="issue-4502")' "$TF/supervisor/autopi/units.json")" >&2; exit 1; }
command jq -e '.units[] | select(.id=="issue-4502") | .stage=="supervisor-review"' "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo 'not ok - scheduler.test.sh: tampered unit is not in supervisor-review' >&2; exit 1; }
if grep -Eq '^issue close 4502 ' "$TF/actions"; then
  echo 'not ok - scheduler.test.sh: ticket with a tampered acceptance block was closed' >&2; exit 1
fi
}
sched_run_case m5_live_event_tamper

sched_case_m5_live_event_timeout() {
# M5（#4501）：超过登记机制的沉默上限仍未出现事件，已落地、待生效的单转 supervisor。
new_tick_fixture m5-live-event-timeout
mkdir -p "$TF/issues" "$TF/repo/engine/state" "$TF/agent-home"
command jq '.release_train.enabled=false | .supervisor_arbiter.enabled=false' "$tick_template" > "$TF/supervisor/autopi/config.json"
cp "$repo_root/engine/state/mechanism-registry.json" "$TF/repo/engine/state/mechanism-registry.json"
acc="$(command jq -cn '{acceptance:[{id:"live-event",desc:"生产事件",event:"factory-m5-live-event-close"}]}')"
stale_landed_at="$(date -u -d '25 hours ago' +%Y-%m-%dT%H:%M:%SZ)"
command jq -n --arg acc "$acc" --arg at "$stale_landed_at" '{units:[
  {id:"issue-4503",issue:4503,lane:"direct-main",branch:"agent/auto-issue-4503",stage:"awaiting-live-event",landed_at:$at,land_sha:"'"$(printf '%040x' 780)"'",acceptance:($acc|fromjson),history:[]}]}' \
  > "$TF/supervisor/autopi/units.json"
command jq -n --arg body "$(printf '正文。\n\n```json\n%s\n```\n' "$acc")" '{number:4503,title:"M5 timeout target",body:$body,state:"OPEN",labels:[]}' > "$TF/issues/4503.json"
# 只有早于落地时间的事件行：不算出现
printf '[%s] live-event close issue=97 unit=issue-97 event=factory-m5-live-event-close evidence=too-old\n' \
  "$(date -u -d '26 hours ago' +%Y-%m-%dT%H:%M:%SZ)" > "$TF/supervisor/autopi/scheduler.log"
tick
command jq -e 'any(.units[] | select(.id=="issue-4503") | .history[]?; .stage=="supervisor-escalated" and ((.result // "") | contains("沉默上限")))' \
  "$TF/supervisor/autopi/units.json" >/dev/null \
  || { echo "not ok - scheduler.test.sh: a silent landed unit was not escalated after the silence bound: $(command jq -c '.units[] | select(.id=="issue-4503")' "$TF/supervisor/autopi/units.json")" >&2; exit 1; }
if grep -Eq '^issue close 4503 ' "$TF/actions"; then
  echo 'not ok - scheduler.test.sh: a ticket past its silence bound was closed without the event' >&2; exit 1
fi
grep -Fq 'live-event close issue=97' "$TF/supervisor/autopi/scheduler.log" \
  || { echo 'not ok - scheduler.test.sh: the pre-landing fixture event line was consumed as new evidence' >&2; exit 1; }
}
sched_run_case m5_live_event_timeout

glm_share_fixture() {
  if ! declare -F model_policy_model_allowed_for_role_original >/dev/null 2>&1; then
    local model_policy_model_allowed_definition
    model_policy_model_allowed_definition="$(declare -f model_policy_model_allowed_for_role)"
    eval "${model_policy_model_allowed_definition/model_policy_model_allowed_for_role ()/model_policy_model_allowed_for_role_original ()}"
    model_policy_model_allowed_for_role() {
      if [[ "${SCHED_ALLOW_GLM_HAND_ZCODE:-0}" == 1 && "$1" == GLM-5.3 && "$2" == hand-zcode ]]; then
        set -- "$1" production
      fi
      model_policy_model_allowed_for_role_original "$@"
    }
  fi
  SCHED_ALLOW_GLM_HAND_ZCODE=1
  CFG="$(command jq '.models.implement_share={zcode:50,codex:50} | .models.hard=["gpt-6.1-terra","high"] | .models.review_fallback=["claude-sonnet-5-5","high"]' "$template")"
  A="$TF/supervisor/autopi"
  SUP="$A"
  UNITS="$A/units.json"
  COOLDOWN="$A/cooldown.json"
  AGENT_HOME="$TF/agent-home"
  CODEX_EXHAUSTED_MARKER_FILE="$AGENT_HOME/codex-exhausted-until"
  ZCODE_EXHAUSTED_MARKER_FILE="$AGENT_HOME/zcode-exhausted-until"
  ZCODE_QUOTA_SNAPSHOT_FILE="$TF/zc-quota.json"
  ZCODE_PROVIDER_CONFIG_FILE="$TF/provider-config.json"
  CODEX_PROBE_MARKER="$AGENT_HOME/codex-probe-passed"
  MODEL_POLICY_FILE="$TF/model-policy.json"
  NOW_EPOCH="$(date +%s)"
  STAMP='2026-11-03T00:00:00Z'
  SCHED_LOCK_HELD=true
  mkdir -p "$AGENT_HOME" "$TF/bin"
  touch "$CODEX_PROBE_MARKER"
  printf '%s\n' '{}' > "$COOLDOWN"
  command jq -n '{config:{defaultModelSelection:{modelId:"GLM-5.3"}}}' > "$ZCODE_PROVIDER_CONFIG_FILE"
  command jq -n --argjson now "$NOW_EPOCH" '{five_h_pct:1,week_pct:1,cap_5h:85,max_age_seconds:900,freshness:"fresh",read_at:$now}' > "$ZCODE_QUOTA_SNAPSHOT_FILE"
  printf '%s\n' '{"allow_roles":{"sonnet":["review_fallback"]}}' > "$MODEL_POLICY_FILE"
  cat > "$TF/bin/codex" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$TF/bin/zcode" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$TF/bin/codex" "$TF/bin/zcode"
  ln -sfn zcode "$TF/bin/claude"
  export PATH="$TF/bin:$PATH" ZCODE_PROVIDER_CONFIG_FILE ZCODE_QUOTA_SNAPSHOT_FILE CODEX_PROBE_MARKER
  SCHED_MODEL_POLICY_JSON="$(command jq '.roles["hand-zcode"].disabled=false | .roles["hand-zcode"].model="GLM-5.3" | .roles.production.model="gpt-6.1-terra" | .roles.production.effort="high"' "$repo_root/engine/model-policy.default.json")"
}

sched_case_glm_share_split_and_repair_stability() {
  new_tick_fixture glm-share-split
  glm_share_fixture
  local issue unit provider expected bucket codex_count=0 zcode_count=0 stored route
  for issue in $(seq 6100 6199); do
    unit="$(command jq -cn --arg id "issue-$issue" --argjson issue "$issue" '{id:$id,issue:$issue,stage:"implement-pending"}')"
    pick implement "$unit" || { echo 'not ok - scheduler.test.sh: share routing found no provider' >&2; exit 1; }
    provider="$PICK_PROVIDER"; route="$PICK_ROUTE_PROVIDER"
    bucket="$(printf '%s' "$issue" | cksum | awk '{print $1 % 100}')"
    expected=codex; (( bucket < 50 )) && expected=zcode
    [[ "$provider" == "$expected" && "$route" == "$expected" ]] \
      || { echo "not ok - scheduler.test.sh: issue #$issue did not follow its share hash ($provider/$route != $expected)" >&2; exit 1; }
    case "$provider" in codex) codex_count=$((codex_count+1)) ;; zcode) zcode_count=$((zcode_count+1)) ;; esac
    stored="$(command jq -cn --arg id "issue-$issue" --argjson issue "$issue" --arg provider "$provider" \
      --arg model "$PICK_MODEL" --arg effort "$PICK_EFFORT" '{id:$id,issue:$issue,stage:"repair-pending",implement_provider:$provider,implement_route_provider:$provider,implement_model:$model,implement_effort:$effort}')"
    if [[ "$provider" == zcode ]]; then
      pick_review_for_unit "$(command jq -c '. + {implement_identity:("zcode:" + .implement_model + ":" + .implement_effort)}' <<<"$stored")" \
        || { echo 'not ok - scheduler.test.sh: zcode implementation has no cross-provider reviewer' >&2; exit 1; }
      [[ "$(provider_of "$PICK_MODEL")" == codex ]] \
        || { echo "not ok - scheduler.test.sh: zcode implementation was not reviewed by Codex ($PICK_MODEL)" >&2; exit 1; }
    fi
    pick implement "$stored" || { echo 'not ok - scheduler.test.sh: repair routing found no provider' >&2; exit 1; }
    [[ "$PICK_PROVIDER" == "$provider" && "$PICK_ROUTE_PROVIDER" == "$provider" ]] \
      || { echo "not ok - scheduler.test.sh: provider changed across repair for issue #$issue ($provider -> $PICK_PROVIDER)" >&2; exit 1; }
  done
  (( codex_count > 0 && zcode_count > 0 )) \
    || { echo "not ok - scheduler.test.sh: 50/50 hash split did not use both providers (codex=$codex_count zcode=$zcode_count)" >&2; exit 1; }

  for issue in $(seq 6190 6200); do
    if (( $(printf '%s' "$issue" | cksum | awk '{print $1 % 100}') < 50 )); then break; fi
  done
  printf '%s\n' "$((NOW_EPOCH + 3600))" > "$ZCODE_EXHAUSTED_MARKER_FILE"
  unit="$(command jq -cn --arg id "issue-$issue" --argjson issue "$issue" '{id:$id,issue:$issue,stage:"implement-pending"}')"
  pick implement "$unit" || { echo 'not ok - scheduler.test.sh: quota fallback had no implementation provider' >&2; exit 1; }
  [[ "$PICK_PROVIDER" == codex && "$PICK_ROUTE_PROVIDER" == zcode ]] \
    || { echo 'not ok - scheduler.test.sh: exhausted ZCode route did not fall back to Codex' >&2; exit 1; }
  stored="$(command jq -cn --arg id "issue-$issue" --argjson issue "$issue" --arg model "$PICK_MODEL" --arg effort "$PICK_EFFORT" \
    '{id:$id,issue:$issue,stage:"repair-pending",implement_provider:"codex",implement_route_provider:"zcode",implement_model:$model,implement_effort:$effort}')"
  rm -f "$ZCODE_EXHAUSTED_MARKER_FILE"
  pick implement "$stored" || { echo 'not ok - scheduler.test.sh: sticky repair after quota recovery had no provider' >&2; exit 1; }
  [[ "$PICK_PROVIDER" == codex && "$PICK_ROUTE_PROVIDER" == zcode && "$PICK_REASON" == sticky-codex ]] \
    || { echo 'not ok - scheduler.test.sh: repair switched from its fallback provider after quota recovery' >&2; exit 1; }
}
sched_run_case glm_share_split_and_repair_stability
SCHED_ALLOW_GLM_HAND_ZCODE=0

sched_case_glm_share_zcode_quota_exhausted() {
  new_tick_fixture glm-share-quota-exhausted
  glm_share_fixture
  local issue unit found_zcode=false
  for issue in $(seq 6200 6299); do
    if (( $(printf '%s' "$issue" | cksum | awk '{print $1 % 100}') < 50 )); then
      unit="$(command jq -cn --arg id "issue-$issue" --argjson issue "$issue" '{id:$id,issue:$issue,stage:"implement-pending"}')"
      pick implement "$unit" || { echo "not ok - scheduler.test.sh: available ZCode route had no provider for issue #$issue" >&2; exit 1; }
      [[ "$PICK_PROVIDER" == zcode ]] \
        || { echo "not ok - scheduler.test.sh: available 50% ZCode share did not route issue #$issue to ZCode" >&2; exit 1; }
      found_zcode=true
      break
    fi
  done
  [[ "$found_zcode" == true ]] || { echo 'not ok - scheduler.test.sh: no ZCode-share unit was checked before quota exhaustion' >&2; exit 1; }
  printf '%s\n' "$((NOW_EPOCH + 3600))" > "$ZCODE_EXHAUSTED_MARKER_FILE"
  for issue in $(seq 6200 6249); do
    unit="$(command jq -cn --arg id "issue-$issue" --argjson issue "$issue" '{id:$id,issue:$issue,stage:"implement-pending"}')"
    pick implement "$unit" || { echo "not ok - scheduler.test.sh: exhausted-quota fallback had no provider for issue #$issue" >&2; exit 1; }
    [[ "$PICK_PROVIDER" == codex ]] \
      || { echo "not ok - scheduler.test.sh: exhausted ZCode quota did not route issue #$issue to Codex" >&2; exit 1; }
  done
}
sched_run_case glm_share_zcode_quota_exhausted
SCHED_ALLOW_GLM_HAND_ZCODE=0

sched_case_glm_share_unknown_quota_fails_to_codex() {
  new_tick_fixture glm-share-unknown-quota
  glm_share_fixture
  rm -f "$ZCODE_QUOTA_SNAPSHOT_FILE"
  local issue unit found_zcode=false
  for issue in $(seq 6251 6350); do
    unit="$(command jq -cn --arg id "issue-$issue" --argjson issue "$issue" '{id:$id,issue:$issue,stage:"implement-pending"}')"
    pick implement "$unit" || { echo "not ok - scheduler.test.sh: unknown quota fallback had no provider for issue #$issue" >&2; exit 1; }
    if (( $(printf '%s' "$issue" | cksum | awk '{print $1 % 100}') < 50 )); then
      [[ "$PICK_PROVIDER" == codex && "$PICK_REASON" == quota-unknown-zcode-to-codex ]] \
        || { echo "not ok - scheduler.test.sh: missing quota snapshot was not treated as unknown for issue #$issue" >&2; exit 1; }
      found_zcode=true
      break
    fi
  done
  [[ "$found_zcode" == true ]] || { echo 'not ok - scheduler.test.sh: no zcode-share unit was checked for unknown quota' >&2; exit 1; }
  command jq -n --argjson now "$((NOW_EPOCH - 901))" '{five_h_pct:1,week_pct:1,cap_5h:85,max_age_seconds:900,freshness:"fresh",read_at:$now}' > "$ZCODE_QUOTA_SNAPSHOT_FILE"
  unit="$(command jq -cn --arg id issue-stale-quota --argjson issue "$issue" '{id:$id,issue:$issue,stage:"implement-pending"}')"
  pick implement "$unit" || { echo 'not ok - scheduler.test.sh: stale quota fallback had no provider' >&2; exit 1; }
  [[ "$PICK_PROVIDER" == codex && "$PICK_REASON" == quota-unknown-zcode-to-codex ]] \
    || { echo 'not ok - scheduler.test.sh: stale quota snapshot was not treated as unknown' >&2; exit 1; }
}
sched_run_case glm_share_unknown_quota_fails_to_codex
SCHED_ALLOW_GLM_HAND_ZCODE=0

sched_case_glm_share_hard_after_two_failed_repairs() {
  new_tick_fixture glm-share-hard-tier
  glm_share_fixture
  local unit u selected MODEL_POLICY_DEFAULT="$TF/allowed-model-policy.json"
  command jq '.forbidden |= map(select(. != "terra")) | del(.allow_roles.terra)' "$repo_root/engine/model-policy.default.json" > "$MODEL_POLICY_DEFAULT" && MODEL_POLICY_DEFAULT_JSON=""
  unit='issue-6351'
  command jq -n --arg id "$unit" '{units:[{id:$id,issue:6351,stage:"repair-pending",history:[
    {stage:"advisor-ruling"},
    {stage:"write-start",work_type:"repair",provider:"codex",hard_escalation:false},
    {stage:"repair-delivered"},{stage:"review-request-changes"},
    {stage:"write-start",work_type:"repair",provider:"codex",hard_escalation:false},
    {stage:"repair-delivered"},{stage:"review-request-changes"}
  ]}]}' > "$UNITS"
  u="$(command jq -c '.units[0] | .history |= map(select(.stage != "advisor-ruling"))' "$UNITS")"
  if repair_cap_admission "$unit" "$u"; then echo 'not ok - scheduler.test.sh: two failed repairs reached the hard tier without a plan' >&2; exit 1; fi
  [[ "$(command jq -r '[.units[0].history[] | select(.stage == "hard-escalation")] | length' "$UNITS")" == 0 ]] \
    || { echo 'not ok - scheduler.test.sh: an unplanned unit was hard-escalated' >&2; exit 1; }
  pick implement '{"id":"issue-6352","issue":6352,"stage":"repair-pending","hard_escalated":true,"history":[{"stage":"supervisor-arbiter"},{"stage":"supervisor-requeue"}]}' \
    || { echo 'not ok - scheduler.test.sh: an arbitrated unit had no implementer' >&2; exit 1; }
  [[ "$PICK_HARD" == false && "$PICK_MODEL" != gpt-6.1-terra ]] \
    || { echo "not ok - scheduler.test.sh: arbitration alone picked the hard identity ($PICK_MODEL)" >&2; exit 1; }
  command jq '.units[0].stage="repair-pending"' "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"
  u="$(command jq -c '.units[0]' "$UNITS")"
  local rest=''
  { repair_cap_admission "$unit" "$u" 2>"$TF/repair-cap.err" \
    || { echo 'not ok - scheduler.test.sh: two failed repairs blocked the hard-tier attempt' >&2; exit 1; }
    IFS= read -r rest || :; } <<<'dispatch-row {"stage": not-json}'
  [[ "$rest" == 'dispatch-row {"stage": not-json}' ]] && ! grep -q 'parse error' "$TF/repair-cap.err" \
    || { echo "not ok - scheduler.test.sh: repair_cap_admission read its caller's stdin ($(cat "$TF/repair-cap.err"))" >&2; exit 1; }
  u="$(command jq -c '.units[0]' "$UNITS")"
  repair_cap_admission "$unit" "$u" </dev/null \
    || { echo 'not ok - scheduler.test.sh: a hard-escalated unit with no hard-tier attempt went to supervisor review' >&2; exit 1; }
  u="$(command jq -c '.units[0]' "$UNITS")"
  pick implement "$u" || { echo 'not ok - scheduler.test.sh: hard-tier identity was unavailable' >&2; exit 1; }
  selected="$(printf '%s:%s:%s:%s' "$PICK_PROVIDER" "$PICK_MODEL" "$PICK_EFFORT" "$PICK_HARD")"
  [[ "$selected" == 'codex:gpt-6.1-terra:high:true' ]] \
    || { echo "not ok - scheduler.test.sh: next repair did not use the hard identity ($selected)" >&2; exit 1; }
}
sched_run_case glm_share_hard_after_two_failed_repairs
SCHED_ALLOW_GLM_HAND_ZCODE=0

sched_case_test_evidence_heartbeat() (
  # mechanism-registry f5（"test evidence"）此前只有失败路径写 scheduler.log：健康运行
  # 一条都不写，24h 后机制被误报沉默。记录成功也必须落到 scheduler.log。
  local fx="$test_env_root/test-evidence-heartbeat" log
  source "$script_dir/scheduler.d/core.sh"
  HERE="$script_dir"; SUP="$fx/sup"; LOG="$fx/scheduler.log"; STAMP=2026-11-04T12:00:00Z
  mkdir -p "$SUP"
  source "$script_dir/scheduler.d/footprint.sh"
  test_evidence_record_pass 0123456789abcdef test:pkg-a self-check
  log="$(cat "$LOG")"
  grep -Fq '[2026-11-04T12:00:00Z] test evidence recorded tree=0123456789abcdef target=test:pkg-a source=self-check' <<<"$log" \
    || { echo "not ok - scheduler.test.sh: recorded evidence did not reach scheduler.log: $log" >&2; exit 1; }
  python3 "$HERE/test-evidence.py" has "$SUP/test-evidence.jsonl" 0123456789abcdef test:pkg-a \
    || { echo 'not ok - scheduler.test.sh: evidence record did not persist' >&2; exit 1; }
  test_evidence_record_pass 0123456789abcdef test:pkg-b self-check
  [[ "$(grep -Fc 'test evidence recorded' "$LOG")" == 2 ]] \
    || { echo "not ok - scheduler.test.sh: each record must log its own heartbeat line: $(cat "$LOG")" >&2; exit 1; }
)
sched_run_case test_evidence_heartbeat

claude_share_fixture() { # $1 = implement_share JSON
  glm_share_fixture
  SCHED_ALLOW_GLM_HAND_ZCODE=0
  CFG="$(command jq --argjson share "$1" '.models.implement_share=$share' <<<"$CFG")"
  CLAUDE_EXHAUSTED_MARKER_FILE="$AGENT_HOME/claude-exhausted-until"
  mkdir -p "$AGENT_HOME/locks"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$TF/bin/claude"; chmod +x "$TF/bin/claude"
}
claude_bucket() { printf '%s' "$1" | cksum | awk '{print $1 % 100}'; }

sched_case_claude_share_split_fallback_and_off_switch() {
  new_tick_fixture claude-share
  claude_share_fixture '{"claude":50,"codex":50,"zcode":0}'
  local issue unit stored claude_count=0 codex_count=0 expected first_claude=""
  for issue in $(seq 6400 6499); do
    unit="$(command jq -cn --arg id "issue-$issue" --argjson issue "$issue" '{id:$id,issue:$issue,stage:"implement-pending"}')"
    pick implement "$unit" || { echo "not ok - scheduler.test.sh: claude share routing found no provider for #$issue" >&2; exit 1; }
    expected=codex; (( $(claude_bucket "$issue") < 50 )) && expected=claude
    [[ "$PICK_PROVIDER" == "$expected" && "$PICK_ROUTE_PROVIDER" == "$expected" && "$PICK_REASON" == "share-$expected" ]] \
      || { echo "not ok - scheduler.test.sh: #$issue did not follow the claude/codex hash ($PICK_PROVIDER/$PICK_REASON != $expected)" >&2; exit 1; }
    if [[ "$expected" == claude ]]; then
      claude_count=$((claude_count+1)); [[ -n "$first_claude" ]] || first_claude="$issue"
      [[ "$PICK_MODEL:$PICK_EFFORT" == claude-haiku-5-5:high ]] \
        || { echo "not ok - scheduler.test.sh: claude implement identity is $PICK_MODEL:$PICK_EFFORT" >&2; exit 1; }
    else codex_count=$((codex_count+1)); fi
  done
  (( claude_count > 0 && codex_count > 0 )) || { echo "not ok - scheduler.test.sh: 50/50 did not use both (claude=$claude_count codex=$codex_count)" >&2; exit 1; }

  # sticky repair keeps Claude; a usage-limit marker or cooldown sends the next pick to Codex without recording a new route
  stored="$(command jq -cn --arg id "issue-$first_claude" --argjson issue "$first_claude" \
    '{id:$id,issue:$issue,stage:"repair-pending",implement_provider:"claude",implement_route_provider:"claude",implement_model:"claude-sonnet-5-5",implement_effort:"high"}')"
  pick implement "$stored" && [[ "$PICK_PROVIDER" == claude && "$PICK_REASON" == sticky-claude ]] \
    || { echo "not ok - scheduler.test.sh: repair did not stay on claude ($PICK_PROVIDER/$PICK_REASON)" >&2; exit 1; }
  provider_quota_write_until claude "$((NOW_EPOCH + 1800))"
  pick implement "$stored" && [[ "$PICK_PROVIDER" == codex && "$PICK_REASON" == quota-fallback-claude-to-codex ]] \
    || { echo "not ok - scheduler.test.sh: held claude did not fall back to codex ($PICK_PROVIDER/$PICK_REASON)" >&2; exit 1; }
  rm -f "$CLAUDE_EXHAUSTED_MARKER_FILE"
  command jq -n --argjson until "$((NOW_EPOCH + 600))" '{claude:$until}' > "$COOLDOWN"
  pick implement "$stored" && [[ "$PICK_PROVIDER" == codex && "$PICK_REASON" == quota-fallback-claude-to-codex ]] \
    || { echo "not ok - scheduler.test.sh: cooling claude did not fall back to codex" >&2; exit 1; }
  printf '{}\n' > "$COOLDOWN"
}
sched_run_case claude_share_split_fallback_and_off_switch

sched_case_claude_share_zero_restores_routing() {
  new_tick_fixture claude-share-off
  local issue unit share want a b
  for share in '{"codex":100}' '{"zcode":50,"codex":50}' '{"zcode":20,"codex":80}'; do
    claude_share_fixture "$share"
    for issue in $(seq 6500 6599); do
      unit="$(command jq -cn --arg id "issue-$issue" --argjson issue "$issue" '{id:$id,issue:$issue,stage:"implement-pending"}')"
      pick implement "$unit" || { echo "not ok - scheduler.test.sh: baseline $share found no provider for #$issue" >&2; exit 1; }
      a="$PICK_PROVIDER/$PICK_ROUTE_PROVIDER/$PICK_REASON/$PICK_MODEL"
      CFG="$(command jq '.models.implement_share.claude=0' <<<"$CFG")"
      pick implement "$unit" || { echo "not ok - scheduler.test.sh: claude=0 $share found no provider for #$issue" >&2; exit 1; }
      b="$PICK_PROVIDER/$PICK_ROUTE_PROVIDER/$PICK_REASON/$PICK_MODEL"
      CFG="$(command jq 'del(.models.implement_share.claude)' <<<"$CFG")"
      [[ "$a" == "$b" ]] || { echo "not ok - scheduler.test.sh: claude=0 changed #$issue routing under $share ($a != $b)" >&2; exit 1; }
      want=codex
      (( $(command jq -r '.models.implement_share.zcode // 0' <<<"$CFG") > $(claude_bucket "$issue") )) && want=zcode
      [[ "$PICK_ROUTE_PROVIDER" == "$want" ]] || { echo "not ok - scheduler.test.sh: #$issue route is $PICK_ROUTE_PROVIDER, the two-way split says $want" >&2; exit 1; }
      [[ "$PICK_PROVIDER" != claude ]] || { echo "not ok - scheduler.test.sh: claude routed with no claude share" >&2; exit 1; }
    done
  done
  # a unit already on claude goes back to codex when the share is switched off
  claude_share_fixture '{"claude":0,"codex":100}'
  unit="$(command jq -cn '{id:"issue-6600",issue:6600,stage:"repair-pending",implement_provider:"claude",implement_route_provider:"claude"}')"
  pick implement "$unit" && [[ "$PICK_PROVIDER" == codex && "$PICK_REASON" == claude-share-off-codex ]] \
    || { echo "not ok - scheduler.test.sh: sticky claude ignored claude=0 ($PICK_PROVIDER/$PICK_REASON)" >&2; exit 1; }
  # the shipped hand-claude role and implement_share add nothing to the forbidden-model warning
  CFG="$(command jq . "$template")"
  : > "$LOG"; rm -f "$A/.models-policy-warned"
  warn_forbidden_model_config
  ! grep -Eq 'implement_share|hand-claude|claude-sonnet-5-5' "$LOG" || { echo "not ok - scheduler.test.sh: warn_forbidden_model_config named the claude implement config: $(cat "$LOG")" >&2; exit 1; }
}
sched_run_case claude_share_zero_restores_routing

sched_case_tick_tail_order() {
# The tail of a full tick: views and the snapshot run before the worktree walk, and the killed-tick marker names each step.
(
  tail_dir="$(mktemp -d)"
  ROOT="$tail_dir" A="$tail_dir" LOG="$tail_dir/log" STAMP=test SCHED_LOCK="$tail_dir/lock"
  UNITS="$tail_dir/units.json" WORKERS="$tail_dir/workers.json" PAUSE_FILE="$tail_dir/PAUSE"
  echo '{"units":[]}' > "$UNITS"; echo '{"workers":[]}' > "$WORKERS"; touch "$PAUSE_FILE"
  printf 'stale:1s/0gh\n' > "$A/.tick-phases"; echo stale > "$A/.tick-phase"
  acquire_scheduler_lock() { return 0; }
  jqf() { command jq "$@"; }
  git() { return 1; }
  say() { :; }
  phase() { :; }
  for stub in rotate_logs update_budget budget_alert_if_needed live_workers; do eval "$stub() { :; }"; done
  for stub in flush_focus_alert publish_pr_run_snapshot launch_views cleanup_tick; do
    eval "$stub() { echo $stub >> '$tail_dir/order'; echo \"\$(command cat '$tail_dir/.tick-phase')\" >> '$tail_dir/marks'; }"
  done
  eval "$(command sed -n '/^main() {/,/^}/p' "$scheduler")"
  main
  [[ "$(command cat "$tail_dir/order")" == $'flush_focus_alert\npublish_pr_run_snapshot\nlaunch_views\ncleanup_tick' ]] \
    || { echo 'tick tail must run views and the snapshot before cleanup_tick' >&2; exit 1; }
  [[ "$(command cat "$tail_dir/marks")" == "$(command cat "$tail_dir/order")" ]] \
    || { echo 'each tail step must name itself in .tick-phase before it runs' >&2; exit 1; }
  [[ ! -s "$A/.tick-phases" ]] || { echo 'the tick start must clear the finished-phase list' >&2; exit 1; }
)
}
sched_run_case tick_tail_order

sched_case_retire_landed_lock_yield() (
  unit_tick="$test_env_root/retire-lock-yield"
  mkdir -p "$unit_tick/repo" "$unit_tick/supervisor/autopi/alerts"
  ROOT="$unit_tick/repo"; SUP="$unit_tick/supervisor"; A="$unit_tick/supervisor/autopi"
  UNITS="$A/units.json"; WORKERS="$A/workers.json"; UNITS_ARCHIVE="$A/units-archive.json"; LOG="$A/scheduler.log"
  SCHED_LOCK="$A/.scheduler.lock"; SCHED_LOCK_HELD=false; PAUSE_FILE="$A/PAUSE"
  CFG='{"max_workers":20,"auto_merge":false,"release_train":{"enabled":false}}'
  STAMP=unit-loop-yield-test; NOW_EPOCH=1793577600; MAX=20; IMPLEMENT_CAP=20
  RETIRE_PR_CHECK_MAX=50; AWAITING_RELEASE_RETRY_MAX=0
  TICK_PRS='[]'; TICK_PHASES=''; TICK_PHASE_DETAILS=''; TICK_LOCK_WAIT=0
  GH_TICK_CALLS_FILE=''; TICK_INTAKE_READS_FILE=''
  TICK_PR_STATE=()
  jq -cn '[range(1;51) as $i | {id:("pr-"+($i|tostring)),pr:$i,stage:"ready-to-merge",history:[]}] | {units:.}' > "$UNITS"
  printf '{"workers":[]}\n' > "$WORKERS"
  unit_batch_size="${SCHEDULER_LOCK_UNIT_BATCH_SIZE:-20}"
  unit_batch_ms=$((unit_batch_size * 50)) # each simulated PR check takes 50ms
  started="$A/retire-started"; queued="$A/refill-queued"; processed="$A/retire-processed"; result="$A/refill-lock-result"
  printf '0\n' > "$processed"
  fail() { echo "scheduler.test.sh: $*" >&2; exit 1; }
  if ! declare -F scheduler_lock_yield_between_units >/dev/null; then
    scheduler_lock_yield_between_units() { :; } # origin/main keeps the old uninterrupted pass so the latency assertion fails
  fi
  tick_prs() { printf '[]\n'; }
  pr_view() {
    [[ -e "$started" ]] || : > "$started"
    until [[ -e "$queued" ]]; do sleep 0.01; done
    sleep 0.05
    local n; n="$(cat "$processed")"
    printf '%s\n' "$((n + 1))" > "$processed"
    printf 'MERGED\n'
  }
  state_schema_ok() { return 0; }
  set_unit() { # keep the replay focused on lock handoff instead of revalidating the same tiny fixture 50 times
    local tmp="$UNITS.replay.tmp"
    command jq -c --arg id "$1" "(.units[] |= (if .id==\$id then ($2) else . end))" "$UNITS" > "$tmp" \
      && mv -f -- "$tmp" "$UNITS"
  }
  tick_gh_calls_begin() { :; }; tick_gh_calls_count() { printf '0\n'; }
  tick_roadmap_cache_begin() { :; }; tick_roadmap_cache_end() { :; }
  harvest_station_fresh() { return 0; }; ci_station_fresh() { return 0; }; merge_station_fresh() { return 0; }
  existing_walk_fresh() { return 0; }; intake_census_prime() { :; }; existing_walked_load() { :; }
  supervisor_marking_deferred() { return 1; }; paused_midrun() { return 1; }
  phase_mark() { :; }; say() { :; }; rotate_logs() { :; }; update_budget() { return 0; }
  budget_meter_scan() { :; }; budget_alert_if_needed() { :; }; git() { return 1; }
  live_workers() { printf '0\n'; }; dispatch_skip_summary() { printf '\n'; }; tick_prs_changed() { :; }
  start_detached_tick_step() { :; }
  phase() { SCHEDULER_LOCK_YIELDED=false; if [[ "$1" == retire_landed_pr_units ]]; then retire_landed_pr_units; else :; fi; }
  for stub in coord_reap_expired coord_reconcile_systemd_workers coord_reconcile_scheduler_workers \
      reconcile_size_recuts self_check_harvest precheck_harvest recover_orphans recover_orphan_landing \
      live_event_watch retire_terminal_units stuck_worker_disposition supersede_resolved_main_red_units \
      mark_supervisor_owned_units release_session_pr_units dispatch_supervisor_arbiters dispatch_prompt_evals \
      migrate_legacy_delivery_lanes register_new_prs reconcile_orphan_prs aged_pr_lifecycle run_release_train stage_slo_watch \
      footprint_hog_alert flush_focus_alert publish_pr_run_snapshot launch_views cleanup_tick tick_prs_prime; do
    eval "$stub() { :; }"
  done

  (
    until [[ -e "$started" ]]; do sleep 0.01; done
    : > "$queued"
    SECONDS=0
    TICK_LOCAL_REFILL=true
    local_started="$(date +%s%N)"
    acquire_scheduler_lock_wait 20 || exit 1
    local_finished="$(date +%s%N)"
    local_seen="$(cat "$processed")"
    printf '%s\t%s\n' "$(((local_finished - local_started) / 1000000))" "$local_seen" > "$result"
    release_scheduler_lock
  ) & refill_probe=$!
  main
  wait "$refill_probe" || fail 'refill could not acquire the ledger lock during 50-unit retirement'
  IFS=$'\t' read -r refill_wait_ms units_seen < "$result"
  (( refill_wait_ms < unit_batch_ms )) \
    || fail "refill waited ${refill_wait_ms}ms after $units_seen landed PR checks, longer than one ${unit_batch_ms}ms unit batch"
  (( units_seen <= unit_batch_size )) \
    || fail "refill waited until after $units_seen landed PRs were inspected (batch bound $unit_batch_size)"
  [[ "$(jq -r '[(.units | length), ([.units[] | select(.stage=="merged")] | length)] | @tsv' "$UNITS")" == $'50\t50' ]] \
    || fail 'full-tick replay did not retire all 50 landed PR units'
  printf 'unit-loop replay: units=50 refill_wait_ms=%s batch_ms=%s inspected_before_lock=%s\n' "$refill_wait_ms" "$unit_batch_ms" "$units_seen"
)
sched_run_case retire_landed_lock_yield

sched_case_tick_unphased_marks() {
# A kill outside a phase names what the tick was doing, not the last phase that finished (or the last tick's).
(
  mk_dir="$(mktemp -d)"
  ROOT="$mk_dir" A="$mk_dir" LOG="$mk_dir/log" STAMP=test SCHED_LOCK="$mk_dir/lock"
  UNITS="$mk_dir/units.json" WORKERS="$mk_dir/workers.json" PAUSE_FILE="$mk_dir/PAUSE"
  echo '{"units":[]}' > "$UNITS"; echo '{"workers":[]}' > "$WORKERS"; touch "$PAUSE_FILE"
  echo stale > "$A/.tick-phase"
  mark() { echo "$1 $(command cat "$mk_dir/.tick-phase")" >> "$mk_dir/marks"; }
  acquire_scheduler_lock() { mark acquire; return 0; }
  jqf() { command jq "$@"; }
  git() { return 1; }
  say() { :; }
  phase() { echo "$1" > "$mk_dir/.tick-phase"; }
  for stub in rotate_logs budget_alert_if_needed live_workers flush_focus_alert publish_pr_run_snapshot launch_views cleanup_tick; do eval "$stub() { :; }"; done
  update_budget() { mark update_budget; }
  for stub in coord_reap_expired coord_reconcile_systemd_workers coord_reconcile_scheduler_workers; do eval "$stub() { mark $stub; }"; done
  eval "$(command sed -n '/^main() {/,/^}/p' "$scheduler")"
  main
  [[ "$(command cat "$mk_dir/marks")" == $'acquire stale\nupdate_budget opening\ncoord_reap_expired coord_sweeps\ncoord_reconcile_systemd_workers coord_sweeps\ncoord_reconcile_scheduler_workers coord_sweeps' ]] \
    || { echo "unphased tick steps must name themselves in .tick-phase: $(command tr '\n' ';' < "$mk_dir/marks")" >&2; exit 1; }
)
}
sched_run_case tick_unphased_marks

sched_case_stop_loss_resume() {
  local units n=779 at
  at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  stop_loss_fixture() { # name unit-extra-json history-json episode → a parked unit with three rounds spent whose stop-loss hold has just expired into a handoff
    new_tick_fixture "$1"
    units="$TF/supervisor/autopi/units.json"
    mkdir -p "$TF/agent-home/state"
    command jq '.max_workers=2 | .implement_cap=1 | .issue_intake.enabled=true | .supervisor_arbiter.enabled=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
    mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
    command jq -n --argjson n "$n" '{number:$n,title:"stopped work",body:"finish the work",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "$TF/hold.calls"\n' > "$TF/repo/engine/hold.sh"; chmod +x "$TF/repo/engine/hold.sh"
    command jq -n --argjson n "$n" --argjson extra "$2" --argjson history "$3" '{units:[{id:"stopped",issue:$n,title:"stopped work",task:"prior work",lane:"pr",branch:"agent/issue-779",stage:"parked",
      parked_reason:"supervisor-cap-founder",unpark_condition:"the maintainer answers the question",history:$history} + $extra]}' > "$units"
    command jq -n --arg episode "$4" '{state:"ready-for-agent",hold:null,scheduler_handoff:{episode:$episode,kind:"stop-loss"}}' > "$TF/agent-home/state/$n.json"
    touch "$TF/allow-dispatch" "$TF/worker-alive"
  }
  local rounds
  rounds="$(command jq -cn --arg at "$at" '[range(3) | {stage:"write-start",work_type:"repair",at:$at}]')"
  stop_loss_fixture stop-loss-resume '{}' "$rounds" hold-779
  tick
  command jq -e '.units[0] | (.parked_reason == null and .unpark_condition == null and .hold_handoff_episode == "hold-779"
    and ([.history[] | select(.stage == "supervisor-requeue")] | length) == 1)' "$units" >/dev/null \
    || { echo 'not ok - an expired stop-loss handoff must clear the park and record one resume' >&2; exit 1; }
  command jq -e '([.workers[] | select(.unit == "stopped" and .type == "implement" and .harvested != true)] | length) == 1' "$TF/supervisor/autopi/workers.json" >/dev/null \
    || { echo 'not ok - the resumed unit did not reach a start: the stop-loss check ran on the old rounds' >&2; exit 1; }
  [[ ! -s "$TF/hold.calls" ]] || { echo 'not ok - the resumed unit was held again' >&2; exit 1; }
  # One lift is one return: a repeated tick adds no second resume and the park sweep does not return the unit again.
  tick
  command jq -e '([.units[0].history[] | select(.stage == "supervisor-requeue" or .stage == "park-sweep-hold-lifted")] | length) == 1' "$units" >/dev/null \
    || { echo 'not ok - one hold lift returned the unit twice' >&2; exit 1; }
  # A second stop-loss after the resume: three more rounds since it and a new expired hold. No second resume; the budget check holds it for the arbiter.
  stop_loss_fixture stop-loss-resume-again "$(command jq -cn --arg at "$at" '{stop_loss_resumed_at:$at,pr:4793}')" \
    "$(command jq -cn --argjson rounds "$rounds" --arg at "$at" '$rounds + [{stage:"supervisor-requeue",at:$at}] + $rounds')" hold-779-again
  tick
  command jq -e '.units[0] | (.hold_handoff_episode == "hold-779-again" and ([.history[] | select(.stage == "supervisor-requeue")] | length) == 1 and .stage == "supervisor-review")' "$units" >/dev/null \
    || { echo 'not ok - a second stop-loss must go to the arbiter, not resume again' >&2; exit 1; }
  grep -Fq -- "--hold $n --holder scheduler-stop-loss" "$TF/hold.calls" || { echo 'not ok - the second stop-loss was not held' >&2; exit 1; }
}
sched_run_case stop_loss_resume

sched_case_guarded_recut_roundtrip() {
  local units n=1171 at rounds
  at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  rounds="$(command jq -cn --arg at "$at" '[range(3) | {stage:"write-start",work_type:"implement",at:$at}]')"
  roundtrip_fixture() { # name unit-extra-json history-json episode → a budget-closed unit whose guarded recut refusal just handed the issue back
    new_tick_fixture "$1"
    units="$TF/supervisor/autopi/units.json"
    mkdir -p "$TF/agent-home/state"
    command jq '.max_workers=2 | .implement_cap=1 | .issue_intake.enabled=true | .supervisor_arbiter.enabled=false' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
    mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
    command jq -n --argjson n "$n" '{number:$n,title:"guarded work",body:"finish the work",labels:[{name:"ready-for-agent"}]}' > "$TF/intake-issue.json"
    command jq -n --argjson n "$n" --argjson extra "$2" --argjson history "$3" '{units:[{id:"issue-1171",issue:$n,title:"guarded work",task:"prior work",lane:"pr",branch:"agent/issue-1171",stage:"closed",
      note:"stop-loss recut",history:$history} + $extra]}' > "$units"
    command jq -n --arg episode "$4" --arg at "$at" '{state:"ready-for-agent",hold:null,guarded:true,recut_refused_at:$at,scheduler_handoff:{episode:$episode}}' > "$TF/agent-home/state/$n.json"
    touch "$TF/allow-dispatch" "$TF/worker-alive"
  }
  roundtrip_fixture roundtrip-first '{}' "$(command jq -cn --argjson rounds "$rounds" --arg at "$at" '$rounds + [{stage:"supervisor-budget-recut",result:"ticket stop-loss budget: rounds 3 of 3",at:$at}]')" hold-1
  tick
  command jq -e '.units[0] | (.stage != "closed" and .stage != "supervisor-review" and .guarded_recut_roundtrips == 1 and .hold_handoff_episode == "hold-1"
    and ([.history[] | select(.stage == "supervisor-requeue")] | length) == 1)' "$units" >/dev/null \
    || { echo 'not ok - the first guarded recut round trip must resume the unit with a refilled budget' >&2; exit 1; }
  command jq -e '([.workers[] | select(.unit == "issue-1171" and .type == "implement" and .harvested != true)] | length) == 1' "$TF/supervisor/autopi/workers.json" >/dev/null \
    || { echo 'not ok - the resumed unit did not start: the stop-loss check ran on the old rounds' >&2; exit 1; }
  grep -Fq 'guarded-recut-roundtrip unit=issue-1171 issue=#1171 count=1 max=1' "$TF/supervisor/autopi/scheduler.log" || { echo 'not ok - the round trip was not logged' >&2; exit 1; }
  # Second pass: three more rounds, closed again by the stop-loss recut, recut refused again with a new episode. The bound ends it.
  roundtrip_fixture roundtrip-bound '{"guarded_recut_roundtrips":1}' \
    "$(command jq -cn --argjson rounds "$rounds" --arg at "$at" '$rounds + [{stage:"supervisor-requeue",at:$at}] + $rounds + [{stage:"supervisor-budget-recut",result:"ticket stop-loss budget: rounds 3 of 3",at:$at}]')" hold-2
  tick
  command jq -e '.units[0] | (.stage == "supervisor-review" and .guarded_recut_roundtrips == 2 and .hold_handoff_episode == "hold-2"
    and ([.history[] | select(.stage == "supervisor-requeue")] | length) == 1 and ([.history[] | select(.stage == "supervisor-escalated")] | length) == 1)' "$units" >/dev/null \
    || { echo 'not ok - the round-trip bound must send the unit to the arbiter, not resume it again' >&2; exit 1; }
  command jq -e '([.workers[] | select(.unit == "issue-1171" and .harvested != true)] | length) == 0' "$TF/supervisor/autopi/workers.json" >/dev/null \
    || { echo 'not ok - the bounded unit was dispatched' >&2; exit 1; }
  grep -Fq 'guarded-recut-loop unit=issue-1171 issue=#1171 count=2 max=1' "$TF/supervisor/autopi/scheduler.log" || { echo 'not ok - the loop stop was not logged' >&2; exit 1; }
  # The episode is consumed: a repeated tick neither counts nor escalates again.
  tick
  command jq -e '.units[0] | (.guarded_recut_roundtrips == 2 and ([.history[] | select(.stage == "supervisor-escalated")] | length) == 1)' "$units" >/dev/null \
    || { echo 'not ok - one handed-back episode was counted twice' >&2; exit 1; }
}
sched_run_case guarded_recut_roundtrip

sched_case_unstubbed_gh() (
  new_tick_fixture unstubbed-gh
  command jq '.max_workers=1 | .implement_cap=1' "$TF/supervisor/autopi/config.json" > "$TF/config.tmp"
  mv "$TF/config.tmp" "$TF/supervisor/autopi/config.json"
  command jq -n '{units:[{id:"issue-8803",issue:8803,lane:"direct-main",branch:"agent/issue-8803",task:"unstubbed gh fixture",stage:"implement-pending",history:[]}]}' \
    > "$TF/supervisor/autopi/units.json"
  mkdir -p "$TF/agent-home/state"
  printf '%s\n' '{"state":"ready-for-agent","hold":null}' > "$TF/agent-home/state/8803.json"
  export SCHED_TEST_UNSTUBBED_GH_CALL='api search/issues'
  local output rc
  if output="$(tick 2>&1)"; then rc=0; else rc=$?; fi
  [[ "$rc" != 0 && "$output" == *'fixture reached real gh: api search/issues '* ]] || {
    printf 'scheduler.test.sh: unstubbed gh tick returned rc=%s output=%s\n' "$rc" "$output" >&2
    exit 1
  }
)
sched_run_case unstubbed_gh

sched_case_unstubbed_gh_redirected_stderr() (
  new_tick_fixture unstubbed-gh-redirected-stderr
  export SCHED_TEST_UNSTUBBED_GH_CALL='issue list'
  local id=issue-8804 branch=agent/issue-8804 title='split followup fixture' sha dead_pid output rc
  mkdir -p "$TF/clones/wt-$id"
  true & dead_pid=$!; wait "$dead_pid"
  sha="$(command cat "$TF/main-sha")"
  printf '%s\n' "$sha" > "$TF/pr-head-8804"
  command jq -n --arg id "$id" --arg branch "$branch" --arg title "$title" \
    '{units:[{id:$id,issue:8804,title:$title,lane:"pr",branch:$branch,stage:"implement",history:[]}]}' \
    > "$TF/supervisor/autopi/units.json"
  command jq -n --arg id "$id" --argjson pid "$dead_pid" \
    '{workers:[{pid:$pid,unit:$id,type:"implement",log:"split-worker.log",report:"split-worker.md",started:"2026-11-28T00:00:00Z",harvested:false}]}' \
    > "$TF/supervisor/autopi/workers.json"
  printf 'SPLIT: remainder after the first slice\n' > "$TF/supervisor/split-worker.md"
  : > "$TF/supervisor/split-worker.log"
  command jq -n --arg sha "$sha" --arg branch "$branch" --arg title "$title" \
    '[{number:8804,headRefOid:$sha,headRefName:$branch,baseRefName:"main",isDraft:false,title:$title,body:"Refs #8804",labels:[],mergeable:"MERGEABLE"}]' \
    > "$TF/pr-census.json"
  : > "$TF/unstubbed-gh"
  if output="$(tick --refill 2>&1)"; then rc=0; else rc=$?; fi
  [[ "$rc" != 0 && "$(cat "$TF/unstubbed-gh")" == *'issue list --state open'* ]] || {
    printf 'scheduler.test.sh: redirected unstubbed gh was not recorded rc=%s calls=%s output=%s\n' "$rc" "$(cat "$TF/unstubbed-gh")" "$output" >&2
    exit 1
  }
)
sched_run_case unstubbed_gh_redirected_stderr

# tools/merge-pr.sh runs only the shared prelude.
[ "${SCHED_TEST_CASE:-}" != prelude ] || exit 0
if [ -n "${SCHED_TEST_CASE:-}" ]; then
  echo "not ok - scheduler.test.sh: no case matches SCHED_TEST_CASE='$SCHED_TEST_CASE'; known:$sched_case_names" >&2
  exit 2
fi
echo 'scheduler.test.sh: PASS'
