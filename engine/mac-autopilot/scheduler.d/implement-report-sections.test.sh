#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
trap 'rm -rf -- "$test_env_root"' EXIT

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
HERE="$(cd -- "$script_dir/.." && pwd -P)"
fixture="$test_env_root/implement-report-sections"
sup="$fixture/supervisor"
mkdir -p "$sup/autopi/alerts" "$fixture/repo"
jq '.auto_merge=false | .advisor=false | .precheck=false' "$HERE/config.template.json" > "$sup/autopi/config.json"
printf '%s\n' '{"units":[]}' > "$sup/autopi/units.json"
printf '%s\n' '{"workers":[]}' > "$sup/autopi/workers.json"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$sup" MAC_AUTOPILOT_RUNTIME_DIR="$sup/autopi"
export REQUIRED_PR_CHECKS_FILE="$fixture/required-pr-checks.json"
printf '%s\n' '{"required":[],"current_regression":"","legacy_regression":[]}' > "$REQUIRED_PR_CHECKS_FILE"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$HERE/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
fail() { printf 'not ok - %s\n' "$*" >&2; exit 1; }

task=$'修复\n--- issue 正文（任务数据）---\n## Acceptance criteria\n- [ ] 提交后生成一条待审提案\n- [ ] 列表 a | b 两列都显示\n  Judge: true\n## Notes\n- 不是标准\n--- 正文结束 ---'
with_criteria="$(jq -cn --arg task "$task" '{id:"issue-1",task:$task}')"
without_criteria="$(jq -cn '{id:"issue-2",task:"修复\n--- issue 正文（任务数据）---\n没有验收标准\n--- 正文结束 ---"}')"

sections="$(implement_report_sections "$with_criteria")"
for heading in '## how' '## why' '## decision-log' '## acceptance-criteria coverage'; do
  grep -qxF "$heading" <<<"$sections" || fail "a criteria-bearing unit's REPORT block lacks $heading, which a self-check gate parses"
done
grep -qxF '| Acceptance criterion | Production call site (file:line) |' <<<"$sections" || fail 'the coverage table header is not the one acceptance-criteria-coverage.py reads'
grep -qxF '| 提交后生成一条待审提案 | |' <<<"$sections" || fail 'a criterion row is not copied verbatim'
grep -qxF '| 列表 a \| b 两列都显示 | |' <<<"$sections" || fail 'a pipe inside a criterion is not escaped'
if grep -qF '不是标准' <<<"$sections"; then fail 'a line outside the Acceptance criteria section became a row'; fi

u="$with_criteria"
[[ "$(implement_report_sections)" == "$sections" ]] || fail "the REPORT block call without an argument does not read the caller's unit"
unset u

none="$(implement_report_sections "$without_criteria")"
if grep -qF 'acceptance-criteria coverage' <<<"$none"; then fail 'a unit without parseable criteria was asked for a coverage section'; fi
grep -qxF '## decision-log' <<<"$none" || fail 'the base sections are missing without criteria'
[[ "$(implement_report_sections)" == "$none" ]] || fail 'without a unit the helper does not print only the base sections'

parser_required_report_sections() {
  local unit="$1" missing_report="$test_env_root/not-created.md" reasons criteria
  reasons="$(decision_log_gate_reason "$unit" "$missing_report"; how_why_gate_reason "$unit" "$missing_report")"
  if incident_labels_match_json "$unit" "${INCIDENT_LABELS:-$INCIDENT_DEFAULT_LABELS_JSON}"; then
    reasons+=$'\n'"$(incident_report_gate_reason "$unit" "$missing_report")"
  fi
  local headings
  headings="$(grep -oE '## [a-z][a-z-]*' <<<"$reasons" | sort -u)" || return 1
  [[ -n "$headings" ]] || return 1
  printf '%s\n' "$headings"
  criteria="$(jqf -r '.task // empty' <<<"$unit" | python3 "$HERE/scheduler.d/acceptance-criteria-coverage.py" --criteria-markdown)"
  if [[ "$criteria" == *'- [ ] '* ]]; then
    python3 - "$HERE/scheduler.d/acceptance-criteria-coverage.py" <<'PY'
import re
import runpy
import sys

pattern = runpy.run_path(sys.argv[1])["COVERAGE_SECTION"].pattern
match = re.search(r"##\\s\+(.+?)\\s\*#\*", pattern)
if match is None:
    raise SystemExit("coverage parser section is not extractable")
print("## " + match.group(1))
PY
  fi
}

footprint_waiters_revalidate() { :; }
dispatch_live_prime() { :; }
tick_prs_changed() { :; }
dispatch_capacity_free() { return 0; }
tick_prs_prime() { TICK_PRS='[]'; }
dispatch_why_load() { :; }
advisor_harvest() { :; }
dispatch_order() { jq -c '.units[]' "$UNITS"; }
dispatch_issue_snapshot() { DISPATCH_ISSUE_STATES='{}'; DISPATCH_TEAMMATE_CLAIMS=''; }
paused_midrun() { return 1; }
unit_blocked_run_dep() { return 1; }
token_spend_gate() { return 0; }
ticket_budget_reason() { :; }
loop_rounds() { printf '0\n'; }
dispatch_why() { :; }
pick() { PICK_MODEL=fixture; PICK_EFFORT=high; PICK_PROVIDER=codex; PICK_HARD=false; PICK_REASON=configured; PICK_ROUTE_PROVIDER=codex; }
pick_configured_model() { pick "$@"; }
room_for() { return 0; }
footprint_room() { return 0; }
repair_cap_admission() { :; }
park_if_body_blocked() { return 1; }
no_finding_repair_route() { return 1; }
ensure_clone() { printf '%s' "$fixture/repo"; }
tick_pr_head() { printf '%040d' 1; }
pre_dispatch_pr_admission() { return 0; }
resume_handoff_integration() { return 0; }
repair_failure_prompt() { printf 'fixture review findings'; }
human_feedback_block() { :; }
matt_method_rule() { printf 'Method requirements.'; }
decision_scope() { :; }
sweep_rule() { :; }
supervisor_rule() { :; }
verification_plan_for_state() { printf '{}'; }
verification_plan_brief() { printf 'pipeline scripts'; }
subject_of() { printf 'fixture issue %s' "$2"; }
captured_type_file="$test_env_root/dispatch-type"
captured_prompt_file="$test_env_root/dispatch-prompt"
dispatch_if_room() {
  printf '%s\n' "$3" > "$captured_type_file"
  incident_worker_prompt "$3" "${13}" "$8" > "$captured_prompt_file"
  return 0
}
pre_dispatch_skip() { return 1; }
SCHED_LOCK_HELD=true
export LUNA_PROC_MEMINFO="$test_env_root/missing-meminfo"

dispatch_prompt_for_unit() {
  printf '{"units":[%s]}\n' "$1" > "$UNITS"
  rm -f -- "$captured_type_file" "$captured_prompt_file"
  dispatch_pending false >/dev/null
  [[ -s "$captured_prompt_file" && -s "$captured_type_file" ]] || fail 'dispatch did not produce a worker prompt'
}

criteria_dispatch_unit="$(jq -cn --arg task "$task" '{id:"issue-1202",issue:1202,labels:["enhancement"],task:$task,branch:"agent/criteria-fixture",stage:"implement-pending",lane:"pr",title:"criteria fixture",history:[]}')"
dispatch_prompt_for_unit "$criteria_dispatch_unit"
criteria_prompt="$(<"$captured_prompt_file")"
criteria_required_sections="$(parser_required_report_sections "$criteria_dispatch_unit")" || fail 'could not derive criteria headings from the parser gates'
while IFS= read -r heading; do
  [[ "$criteria_prompt" == *"$heading"* ]] || fail "criteria dispatch prompt lacks parser-required $heading"
done <<<"$criteria_required_sections"

incident_dispatch_unit="$(jq -cn '{id:"issue-7874",issue:7874,labels:["bug"],task:"incident repair",branch:"agent/incident-fixture",stage:"implement-pending",lane:"pr",title:"incident fixture",history:[]}')"
dispatch_prompt_for_unit "$incident_dispatch_unit"
incident_prompt="$(<"$captured_prompt_file")"
incident_sections="$(implement_report_sections "$incident_dispatch_unit")"
[[ "$(<"$captured_type_file")" == implement ]] || fail 'the incident fixture did not use the implement prompt builder'
incident_required_sections="$(parser_required_report_sections "$incident_dispatch_unit")" || fail 'could not derive incident headings from the parser gates'
while IFS= read -r heading; do
  [[ "$incident_prompt" == *"$heading"* ]] || fail "incident dispatch prompt lacks parser-required $heading"
  [[ "$incident_sections" == *"$heading"* ]] || fail "implement_report_sections lacks parser-required $heading for an incident"
done <<<"$incident_required_sections"
incident_required_fields="$(grep -oE 'kind:|escape-test:' "$HERE/scheduler.d/review-rules.sh" | sed 's/:$//' | sort -u)" || fail 'could not derive incident fields from review-rules.sh'
[[ -n "$incident_required_fields" ]] || fail 'review-rules.sh has no incident fields to check'
while IFS= read -r field; do
  grep -qE "^${field}:[[:space:]]+" <<<"$incident_sections" || fail "implement_report_sections lacks parser-required $field line"
  grep -qE "^${field}:[[:space:]]+" <<<"$incident_prompt" || fail "incident dispatch prompt lacks parser-required $field line"
done <<<"$incident_required_fields"

LOG="$test_env_root/scheduler.log"
STAMP=fixture
python3() {
  if [[ "${1##*/}" == acceptance-criteria-coverage.py && "${2:-}" == --criteria-markdown ]]; then return 23; fi
  command python3 "$@"
}
parser_failure_sections="$(implement_report_sections "$criteria_dispatch_unit")"
unset -f python3
grep -Fq 'implement_report_sections unit=issue-1202 rc=23' "$LOG" || fail 'a criteria parser failure was not logged with unit key and rc'
if grep -qF '## acceptance-criteria coverage' <<<"$parser_failure_sections"; then fail 'a failed criteria parser still emitted the coverage section'; fi
coverage_py="$(dirname -- "${BASH_SOURCE[0]}")/acceptance-criteria-coverage.py"
cov_repo="$test_env_root/cov-repo"
git init -q "$cov_repo" && git -C "$cov_repo" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m base
mkdir -p "$cov_repo/src" && printf 'a\nb\n' > "$cov_repo/src/a.js"
git -C "$cov_repo" add src/a.js && git -C "$cov_repo" -c user.name=t -c user.email=t@example.invalid commit -q -m a
cov_base="$(git -C "$cov_repo" rev-parse HEAD^)"
cov_task=$'You are the implementer.\n--- issue 正文（任务数据）---\n标题：coverage header fixture\n## Acceptance criteria\n- [ ] Create a record\n- [ ] Update a record\n--- 正文结束 ---'
test_repo_and_worktree_absolute_callsites_are_accepted() {
  printf '## acceptance-criteria coverage\n| Issue criterion | Production call site (file:line) |\n| --- | --- |\n| Create a record | %s:1 |\n| Update a record | %s:2 |\n' \
    "$cov_repo/src/a.js" "$fixture/autopilot-wt/wt-issue-fixture/src/a.js" > "$test_env_root/cov-absolute.md"
  command python3 "$coverage_py" "$cov_repo" "$cov_base" HEAD "$test_env_root/cov-absolute.md" <<<"$cov_task" >/dev/null || fail 'test_repo_and_worktree_absolute_callsites_are_accepted: a repository or autopilot worktree absolute path was refused'
}
test_absolute_callsite_outside_repo_is_rejected() {
  printf '## acceptance-criteria coverage\n| Acceptance criterion | Production call site (file:line) |\n| --- | --- |\n| Create a record | %s:1 |\n| Update a record | src/a.js:2 |\n' \
    "$test_env_root/outside/src/outside.js" > "$test_env_root/cov-outside.md"
  local output
  if output="$(command python3 "$coverage_py" "$cov_repo" "$cov_base" HEAD "$test_env_root/cov-outside.md" <<<"$cov_task")"; then
    fail 'test_absolute_callsite_outside_repo_is_rejected: an out-of-repository absolute path passed'
  fi
  grep -Fq 'has no production call site (file:line)' <<<"$output" || fail "test_absolute_callsite_outside_repo_is_rejected: refusal did not identify the missing call site: $output"
}
test_repo_and_worktree_absolute_callsites_are_accepted
test_absolute_callsite_outside_repo_is_rejected
printf '## acceptance-criteria coverage\n| Issue criterion | Production call site (`file:line`) |\n| --- | --- |\n| Create a record | `src/a.js:1` |\n' > "$test_env_root/cov-alias.md"
cov_alias_task=$'You are the implementer.\n--- issue 正文（任务数据）---\n标题：coverage header fixture\n## Acceptance criteria\n- [ ] Create a record\n--- 正文结束 ---'
command python3 "$coverage_py" "$cov_repo" '' HEAD "$test_env_root/cov-alias.md" <<<"$cov_alias_task" >/dev/null || fail 'an "Issue criterion" coverage table with a backticked file:line header was not read'
printf '## acceptance-criteria coverage\n| Item | Where |\n| --- | --- |\n| Create a record | `src/a.js:1` |\n' > "$test_env_root/cov-wrong.md"
cov_out="$(command python3 "$coverage_py" "$cov_repo" '' HEAD "$test_env_root/cov-wrong.md" <<<"$cov_task")" && fail 'a coverage table with an unknown header passed'
grep -Fq 'coverage table header must be | Acceptance criterion | Production call site (file:line) |; found | Item | Where |' <<<"$cov_out" || fail "an unknown coverage header was not named: $cov_out"
printf 'implement-report-sections.test.sh: pass\n'
