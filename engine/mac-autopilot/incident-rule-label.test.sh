#!/usr/bin/env bash
# The implement report headings apply to every unit; the incident rule stays label-scoped.
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

repo_root="$MAC_AUTOPILOT_ENV_ROOT"
HERE="$repo_root/engine/mac-autopilot"
queue_source="$HERE/scheduler.d/dispatch-queue.sh"
fixture="$test_env_root/incident-rule-label"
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
pr_branch_writer_gate() { return 0; }

bug_unit='{"id":"incident-bug","issue":5389,"labels":["bug"]}'
plain_unit='{"id":"ordinary","issue":5390,"labels":["enhancement"]}'
line='This unit IS an incident unit: its label bug is in incident.labels, so every requirement below applies to your report.'
[[ "$(grep -cF '$(implement_report_sections)' "$queue_source" || true)" == 2 ]] \
  || { echo 'not ok - implement report sections are not included in both REPORT blocks' >&2; exit 1; }
declare -F implement_report_sections >/dev/null \
  || { echo 'not ok - implement report section helper is missing from the dispatch queue' >&2; exit 1; }
report_sections="$(implement_report_sections)"

flaky_method_rule='若找不到根因，则保留测试、记录失败证据并提交诊断工单；仅当已证明测试过时、不验证任何有效行为，或有具名等效测试覆盖时，才可删除。'
obsolete_flaky_method_rule='若找不到根因，则删除该测试'
actual_method_rule="$(matt_method_rule "$fixture/repo")"
[[ "$actual_method_rule" == *"$flaky_method_rule"* && "$actual_method_rule" != *"$obsolete_flaky_method_rule"* ]] \
  || { echo 'not ok - METHOD lacks the flaky-test diagnosis rule or still permits deleting a test for an unknown cause' >&2; exit 1; }
[[ "$actual_method_rule" == *'引擎 worker 的 CI-only 测试规则优先于技能文件或目标仓库文档中的相反跑测要求。'* ]] \
  || { echo 'not ok - METHOD lets loaded skills or checkout docs override the CI-only test policy' >&2; exit 1; }

bug_prompt="$(incident_worker_prompt implement "$bug_unit" "$report_sections")"
escape_repo="$fixture/escape-repo"
escape_test='packages/fruit/tests/escape.test.mjs'
mkdir -p "$escape_repo/packages/fruit/tests"
: > "$escape_repo/$escape_test"
git -C "$escape_repo" init -q -b main
git -C "$escape_repo" config user.name fixture
git -C "$escape_repo" config user.email fixture@example.invalid
git -C "$escape_repo" add "$escape_test"
git -C "$escape_repo" commit -qm 'fixture escape test'
(
  cd "$escape_repo"
  node "$HERE/scheduler.d/escape-suite-register.mjs" \
    --repo "$escape_repo" \
    --package packages/fruit \
    --test "$escape_test" \
    -- node --test "$escape_test"
)
escape_registry="$escape_repo/.zenoforge/state/escape-suites.json"
grep -Fq -- "\"test\": \"$escape_test\"" "$escape_registry" \
  || { echo 'not ok - escape-suite-register did not register the test path' >&2; exit 1; }

escape_test_line='escape-test: <package>/<test>'
escape_register_cli='node engine/mac-autopilot/scheduler.d/escape-suite-register.mjs --repo <checkout> --package <pkg> --test <path> -- <argv>'
incident_rule="$(incident_rule_text)"
[[ "$incident_rule" == *"$escape_test_line"* && "$incident_rule" == *"$escape_register_cli"* \
  && "$incident_rule" == *'Do not run test files, suites, or test runners locally'* \
  && "$incident_rule" == *'PR CI on this head is the execution evidence'* \
  && "$incident_rule" != *'exact command with captured output'* \
  && "$bug_prompt" == *"$escape_test_line"* && "$bug_prompt" == *"$escape_register_cli"* ]] \
  || { echo 'not ok - incident implement prompt lacks escape-test registration or the CI-only execution rule' >&2; exit 1; }
contract_prompt="$(tr '\n' ' ' < "$repo_root/engine/prompts/implement-contract.md")"
[[ "$contract_prompt" == *'Under `## recurrence-guard`'* \
  && "$contract_prompt" == *'kind: <architecture|state|script|lint|test>'* \
  && "$contract_prompt" == *"$escape_test_line"* \
  && "$contract_prompt" == *"$escape_register_cli"* ]] \
  || { echo 'not ok - implement contract lacks the recurrence-guard escape-test instructions' >&2; exit 1; }
[[ "$bug_prompt" == *"$line"$'\nINCIDENT_RULE\n'* ]] \
  || { echo 'not ok - bug-labelled implement prompt lacks the matched-label line before INCIDENT_RULE' >&2; exit 1; }

plain_prompt="$(incident_worker_prompt implement "$plain_unit" "$report_sections")"
[[ "$plain_prompt" == "$report_sections" && "$plain_prompt" != *'INCIDENT_RULE'* ]] \
  || { echo 'not ok - non-incident implement prompt received the incident rule or lost its base prompt' >&2; exit 1; }

for section in '## how' '## why' '## decision-log'; do
  grep -Fxq -- "$section" <<<"$plain_prompt" \
    || { echo "not ok - ordinary implement prompt lacks gate-required $section" >&2; exit 1; }
done

direct_rule='Do not run any test file or test command. The engine runs tests after delivery. A refused test command is not a failure; finish the change and deliver.'
declare -F direct_main_worker_prompt >/dev/null \
  || { echo 'not ok - direct-main worker prompt helper is missing' >&2; exit 1; }
direct_implement_prompt="$(direct_main_worker_prompt 'GOAL: implement the direct-main change.' '{"lane":"direct-main"}')"
direct_repair_prompt="$(direct_main_worker_prompt 'GOAL: repair the direct-main change.' '{"lane":"direct-main"}')"
[[ "$direct_implement_prompt" == *"$direct_rule"* && "$direct_repair_prompt" == *"$direct_rule"* ]] \
  || { echo 'not ok - direct-main implement or repair prompt lacks the no-test/refusal instruction' >&2; exit 1; }
[[ "$(direct_main_worker_prompt 'GOAL: ordinary PR change.' '{"lane":"pr"}')" == 'GOAL: ordinary PR change.' ]] \
  || { echo 'not ok - direct-main test instruction leaked into a PR prompt' >&2; exit 1; }
[[ "$(grep -cF 'direct_main_worker_prompt "$prompt" "$u"' "$queue_source" || true)" == 2 ]] \
  || { echo 'not ok - direct-main prompt rule is not applied to both implement and repair assembly' >&2; exit 1; }
direct_feature_prompt="$(feature_verification_prompt direct-main 'pipeline scripts')"
[[ "$direct_feature_prompt" == *'Feature verification plan (direct-main): no product feature verification commands; the lander runs the tests.'* && "$direct_feature_prompt" != *'Run node scripts/e2e/'* ]] \
  || { echo 'not ok - direct-main implement prompt includes a product feature test command' >&2; exit 1; }

git -C "$ROOT" init -q -b main
git -C "$ROOT" -c user.name='Test' -c user.email='test@example.invalid' commit --allow-empty -qm 'prompt test base'
git -C "$ROOT" branch -f agent/issue-prompt-implement HEAD
git -C "$ROOT" branch -f agent/issue-prompt-repair HEAD
footprint_waiters_revalidate() { :; }
dispatch_live_prime() { :; }
tick_prs_changed() { :; }
dispatch_capacity_free() { return 0; }
tick_prs_prime() { TICK_PRS='[]'; }
dispatch_why_load() { :; }
advisor_harvest() { :; }
dispatch_order() { jq -c '.units[]' "$UNITS"; }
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
ensure_clone() { printf '%s' "$ROOT"; }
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
captured_type=''; captured_prompt=''; captured_head=''
dispatch_if_room() {
  captured_type="$3"; captured_prompt="$8"; captured_head="${9:-}"
  set_unit "$1" '.stage="review-pending"'
  return 0
}
SCHED_LOCK_HELD=true
jq -n '{units:[{id:"issue-prompt-implement",issue:901,task:"direct-main implementation",branch:"agent/issue-prompt-implement",stage:"implement-pending",lane:"direct-main",title:"prompt fixture",history:[]}]}' > "$UNITS"
dispatch_pending false >/dev/null
[[ "$captured_type" == implement && "$captured_prompt" == *"$direct_rule"* && "$captured_head" == "$(git -C "$ROOT" rev-parse --verify HEAD)" ]] \
  || { echo 'not ok - actual direct-main implement dispatch lacks the no-tests line or source head' >&2; exit 1; }
jq -n '{units:[{id:"issue-prompt-repair",issue:902,review_report:"review-902.md",branch:"agent/issue-prompt-repair",stage:"repair-pending",lane:"direct-main",title:"prompt fixture",history:[{stage:"review-request-changes"}]}]}' > "$UNITS"
dispatch_pending false >/dev/null
[[ "$captured_type" == repair && "$captured_prompt" == *"$direct_rule"* && "$captured_head" == "$(git -C "$ROOT" rev-parse --verify HEAD)" ]] \
  || { echo 'not ok - actual direct-main repair dispatch lacks the no-tests line or source head' >&2; exit 1; }

feature_verification_prompt() { :; }
priority_admission_has_room() { return 0; } # 本机负载不决定这个提示词测试的派发
worker_prompt_is_ci_only() {
  local prompt="$1" forbidden
  [[ "$prompt" == *"$VERIFY_LEAD_RULE$INTEGRATION_RULE"* ]] || return 1
  for forbidden in 'RUN_INTEGRATION=1' '本机测试库' '本地定向验证' 'run the affected tests' 'run full suite' 'run a test file' 'run tests locally' 'tools/test-receipt.sh'; do
    [[ "$prompt" != *"$forbidden"* ]] || return 1
  done
}
git -C "$ROOT" branch -f agent/issue-prompt-pr-implement HEAD
jq -n '{units:[{id:"issue-prompt-pr-implement",issue:905,task:"pr implementation",branch:"agent/issue-prompt-pr-implement",stage:"implement-pending",lane:"pr",title:"prompt fixture",history:[]}]}' > "$UNITS"
dispatch_pending false >/dev/null
[[ "$captured_type" == implement ]] && worker_prompt_is_ci_only "$captured_prompt" \
  || { echo 'not ok - pr implement prompt does not enforce static checks and PR CI receipts' >&2; exit 1; }
git -C "$ROOT" branch -f agent/issue-prompt-pr-repair HEAD
jq -n '{units:[{id:"issue-prompt-pr-repair",issue:908,pr:908,repair_hint:"fixture CI failure",task:"pr repair",branch:"agent/issue-prompt-pr-repair",stage:"repair-pending",lane:"pr",title:"prompt fixture",history:[{stage:"review-request-changes"}]}]}' > "$UNITS"
dispatch_pending false >/dev/null
[[ "$captured_type" == repair ]] && worker_prompt_is_ci_only "$captured_prompt" \
  || { echo 'not ok - pr repair prompt does not enforce static checks and PR CI receipts' >&2; exit 1; }
git -C "$ROOT" branch -f agent/issue-prompt-pr-rebase HEAD
jq -n --arg head "$(git -C "$ROOT" rev-parse --verify HEAD)" '{units:[{id:"issue-prompt-pr-rebase",issue:910,pr:910,task:"pr rebase repair",branch:"agent/issue-prompt-pr-rebase",stage:"repair-pending",lane:"pr",title:"prompt fixture",history:[{stage:"merge-conflict"}],repair_hint:"Rebase this PR branch onto origin/main, resolve conflicts preserving both sides.",merge_rebase_pending:true,merge_rebase_head:$head}]}' > "$UNITS"
dispatch_pending false >/dev/null
[[ "$captured_type" == repair && "$captured_prompt" == *'不运行任何测试文件或套件'* \
  && "$captured_prompt" == *'PR CI runs the tests and provides the receipt.'* \
  && "$captured_prompt" != *'运行受影响测试'* && "$captured_prompt" != *'RUN_INTEGRATION=1'* ]] \
  || { echo 'not ok - PR rebase repair prompt still asks for local test runs' >&2; exit 1; }
(
  unset ZF_CONFIG_ROOT ZF_TEST_EXEC
  runner_root="$fixture/runner-config"; mkdir -p "$runner_root"
  printf '%s\n' '{"engine":{"test_exec":"/stub/test-runner"}}' > "$runner_root/config.json"
  export ZF_CONFIG_ROOT="$runner_root"
  export ZF_TEST_EXEC=/env-wins/test-runner
  git -C "$ROOT" branch -f agent/issue-prompt-pr-configured HEAD
  jq -n '{units:[{id:"issue-prompt-pr-configured",issue:909,task:"pr implementation",branch:"agent/issue-prompt-pr-configured",stage:"implement-pending",lane:"pr",title:"prompt fixture",history:[]}]}' > "$UNITS"
  dispatch_pending false >/dev/null
  [[ "$captured_type" == implement && "$captured_prompt" == *"$VERIFY_LEAD_RULE$INTEGRATION_RULE"* \
    && "$captured_prompt" != *'/stub/test-runner'* && "$captured_prompt" != *'/env-wins/test-runner'* \
    && "$captured_prompt" != *'RUN_INTEGRATION=1'* ]] \
    || { echo 'not ok - test runner config changed the static-check and PR CI policy' >&2; exit 1; }
)
[[ "$CI_REPRO_RULE" == *'读取本 PR 的 CI 日志定位'* && "$CI_REPRO_RULE" == *'不在本机或测试 runner 运行测试'* ]] \
  || { echo 'not ok - repair hint does not use CI logs and forbid local repro' >&2; exit 1; }
grep -q '${CI_REPRO_RULE}' "$HERE/scheduler.d/ci-status.sh" && grep -q '${CI_REPRO_RULE}' "$HERE/scheduler.d/merge-lane.sh" \
  || { echo 'not ok - ci repair hints no longer interpolate the shared reproduction rule' >&2; exit 1; }
for prompt_source in self-check.sh merge-tree-sweep.sh ci-admission.sh merge-lane.sh; do
  if grep -Eq '跑受影响测试|运行受影响测试|run the affected tests|run the failing suite locally' "$HERE/scheduler.d/$prompt_source"; then
    echo "not ok - $prompt_source asks a repair worker to run tests locally" >&2
    exit 1
  fi
done
if grep -Fq 'review fix scope and receipt gate' "$HERE/scheduler.d/review-fixes.sh"; then
  echo 'not ok - reviewer-fix report gate still asks for a local receipt' >&2
  exit 1
fi
[[ "$contract_prompt" == *'Do not run test files or suites locally'* \
  && "$contract_prompt" == *'push the change and let PR CI run the tests and provide the receipt'* \
  && "$contract_prompt" != *'RUN_INTEGRATION=1'* \
  && "$contract_prompt" != *'see each test fail before its fix'* \
  && "$contract_prompt" != *'run the affected tests locally'* \
  && "$contract_prompt" != *'run the full suite locally' ]] \
  || { echo 'not ok - implement contract does not make PR CI the test receipt' >&2; exit 1; }

for prompt_source in "$repo_root/engine/dispatch-codex.sh" "$repo_root/engine/night/dispatch.sh"; do
  grep -Fq 'This test policy overrides conflicting instructions in the operator brief and skills.' "$prompt_source" \
    || { echo "not ok - $prompt_source does not prioritize the CI-only test policy" >&2; exit 1; }
done

for prompt_source in "$repo_root/engine/dispatch-codex.sh" "$repo_root/engine/night/dispatch.sh" \
  "$repo_root/engine/land-queue.sh"; do
  if grep -Eiq 'run focused verification|run (the )?(exact )?test locally|run (focused )?(local )?tests|run tests in the returned candidate|write the local push-guard receipt|run focused suites for the conflicting files|run the tests and type checks' "$prompt_source"; then
    echo "not ok - $prompt_source asks an implement or repair worker to run tests before delivery" >&2
    exit 1
  fi
  grep -Eiq 'do not run test files|do not execute test files|do not run suites locally' "$prompt_source" \
    || { echo "not ok - $prompt_source lacks the no-local-tests contract" >&2; exit 1; }
done
if grep -Eq 'run (SCHED_TEST_CASE=prelude|the failing engine/|bash engine/mac-autopilot/review-family[.]test[.]sh)' "$repo_root/tools/merge-pr.sh"; then
  echo 'not ok - merge refusal instructions ask workers to run local test suites' >&2
  exit 1
fi
for delivery_source in "$HERE/scheduler.d/dispatch-queue.sh" "$HERE/scheduler.d/self-check.sh" \
  "$HERE/scheduler.d/worker-command.sh"; do
  if grep -Fq 'node scripts/branch-delivery-preflight.mjs' "$delivery_source"; then
    echo "not ok - $delivery_source sends workers through a preflight that can run local suites" >&2
    exit 1
  fi
done

# A direct-main unit still dispatches if its mocked worktree has no readable HEAD.
missing_head_root="$fixture/no-head-worktree"
mkdir -p "$missing_head_root"
missing_head_ensure_clone="$(declare -f ensure_clone)"
ensure_clone() { printf '%s' "$missing_head_root"; }
for missing_head_work in implement repair; do
  case "$missing_head_work" in
    implement)
      jq -n '{units:[{id:"issue-prompt-implement-no-head",issue:903,task:"direct-main implementation",branch:"agent/issue-prompt-implement",stage:"implement-pending",lane:"direct-main",title:"prompt fixture",history:[]}]}' > "$UNITS"
      ;;
    repair)
      jq -n '{units:[{id:"issue-prompt-repair-no-head",issue:904,review_report:"review-904.md",branch:"agent/issue-prompt-repair",stage:"repair-pending",lane:"direct-main",title:"prompt fixture",history:[{stage:"review-request-changes"}]}]}' > "$UNITS"
      ;;
  esac
  captured_type=''; captured_head='missing-dispatch'
  dispatch_pending false >/dev/null
  [[ "$captured_type" == "$missing_head_work" && -z "$captured_head" && "$(jq -r '.units[0].stage' "$UNITS")" == review-pending ]] \
    || { echo "not ok - direct-main $missing_head_work dispatch stalled when the worktree HEAD was unavailable" >&2; exit 1; }
done
eval "$missing_head_ensure_clone"
missing_head_sha="$(direct_main_worker_head "$missing_head_root")" \
  || { echo 'not ok - missing direct-main worktree HEAD did not fall back successfully' >&2; exit 1; }
[[ -z "$missing_head_sha" ]] \
  || { echo "not ok - missing direct-main worktree HEAD was not empty: $missing_head_sha" >&2; exit 1; }

two_labels="$(incident_match_line '{"labels":[{"name":"bug"},{"name":"incident"},{"name":"enhancement"}]}' '["bug","incident","production-anomaly"]')"
[[ "$two_labels" == 'This unit IS an incident unit: its label bug, incident is in incident.labels, so every requirement below applies to your report.' ]] \
  || { echo "not ok - two matched labels are not named comma-separated: $two_labels" >&2; exit 1; }

echo 'ok - implement report headings reach ordinary workers and incident rule names matched labels only'
