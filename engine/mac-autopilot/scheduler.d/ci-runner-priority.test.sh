#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/../.." && pwd -P)"
fixture="$test_env_root/ci-runner-priority"
supervisor="$fixture/supervisor"
mkdir -p "$supervisor/autopi/alerts" "$fixture/repo"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$supervisor" \
  MAC_AUTOPILOT_RUNTIME_DIR="$supervisor/autopi" REQUIRED_PR_CHECKS_FILE="$fixture/required-pr-checks.json" \
  GH_REPO="fixture-org/fixture-repo" HAND_PRIORITY_STATE="$fixture/hand-priority.json"
export ZF_CI_RUNNER_PREFIX=runner-ci ZF_CI_SUITES_LANE=example-suites
printf '%s\n' '{"required":[],"current_regression":"","legacy_regression":[]}' > "$REQUIRED_PR_CHECKS_FILE"
printf '%s\n' '{"teammate_pr_authors":["teammate-a"]}' > "$HAND_PRIORITY_STATE"
jq '.precheck = false | .auto_merge = true' "$engine_dir/mac-autopilot/config.template.json" > "$supervisor/autopi/config.json"
printf '%s\n' '{"units":[]}' > "$supervisor/autopi/units.json"
printf '%s\n' '{"workers":[]}' > "$supervisor/autopi/workers.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

fail() { printf 'ci-runner-priority.test.sh: %s\n' "$*" >&2; exit 1; }
UNITS="$supervisor/autopi/units.json"
A="$supervisor/autopi"
SCHED_LOCK_HELD=true
LOG="$fixture/scheduler.log"
STAMP=ci-runner-priority-test
TICK_PRS='[]'
PRIORITY_RUNS='[]'
declare -A RUN_JOBS=() RUN_STATUS=() RUN_CONCLUSION=() RUN_HEAD=()
declare -a CANCELLED=() RERUNS=()
declare -a READY_PRS=()
ADMISSION_PASSES=0

tick_prs_prime() { :; }
ci_hotfix_branches() { printf '[]\n'; }
ci_ready_hotfix_gated() { :; }
ci_defer_unapproved() { :; }
ci_assign_wip() { ADMISSION_PASSES=$((ADMISSION_PASSES + 1)); }
ci_slot_starve_watch() { :; }
ci_cancel_stale_watch() { :; }
unfinished_runs() { printf '%s' "$PRIORITY_RUNS"; }
ci_jobs_data() { [[ "${JOBS_UNAVAILABLE:-false}" != true ]] || return 1; printf '%s' "${RUN_JOBS[$1]:-[]}"; }
ci_priority_run_detail() { jq -cn --arg status "${RUN_STATUS[$1]:-}" --arg conclusion "${RUN_CONCLUSION[$1]:-}" --arg head "${RUN_HEAD[$1]:-}" '[$status,$conclusion,$head]'; }
approved_status_on() { return 0; }
tick_prs_set_draft() { :; }
ci_cancel_run_once() {
  local run="$1"
  CANCELLED+=("$run")
  RUN_STATUS["$run"]=completed
  RUN_CONCLUSION["$run"]=cancelled
}
gh() {
  if [[ "${1:-} ${2:-}" == 'pr ready' ]]; then READY_PRS+=("$3"); return 0; fi
  [[ "${1:-} ${2:-}" == 'run rerun' ]] || return 91
  local run="$3"
  RERUNS+=("$run")
  RUN_STATUS["$run"]=queued
  RUN_CONCLUSION["$run"]=''
}
gh_commit_check_runs_invalidate() { :; }

prepare() {
  jq -n '{units:[
    {id:"unit-6001",pr:6001,branch:"agent/issue-6001",lane:"pr",stage:"ready-to-merge",approved_sha:"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",history:[]},
    {id:"unit-6002",pr:6002,branch:"agent/issue-6002",lane:"pr",stage:"ready-to-merge",approved_sha:"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",history:[]}
  ]}' > "$UNITS"
  TICK_PRS='[{"number":7001,"headRefName":"hand/teammate","author":{"login":"teammate-a"}},{"number":6001,"headRefName":"agent/issue-6001","author":{"login":"factory"}},{"number":6002,"headRefName":"agent/issue-6002","author":{"login":"factory"}}]'
  PRIORITY_RUNS='[]'
  TICK_UNFINISHED_ALL_OK=true
  RUN_JOBS=(); RUN_STATUS=(); RUN_CONCLUSION=(); RUN_HEAD=()
  CANCELLED=(); RERUNS=(); READY_PRS=()
  ADMISSION_PASSES=0
  : > "$LOG"
}

run_shared_runner_case() {
  prepare
  PRIORITY_RUNS='[
    {"databaseId":900,"status":"queued","event":"pull_request","headBranch":"hand/teammate","actor":"maintainer","pullRequests":[7001]},
    {"databaseId":101,"status":"queued","event":"pull_request","headBranch":"agent/issue-6001","actor":"factory","pullRequests":[6001]},
    {"databaseId":102,"status":"queued","event":"pull_request","headBranch":"agent/issue-6002","actor":"factory","pullRequests":[6002]},
    {"databaseId":103,"status":"in_progress","event":"pull_request","headBranch":"agent/issue-6001","actor":"factory","pullRequests":[6001]}
  ]'
  RUN_JOBS[900]='[{"status":"queued","labels":["self-hosted","runner-ci"]}]'
  RUN_JOBS[101]='[{"status":"queued","labels":["self-hosted","runner-ci"]}]'
  RUN_JOBS[102]='[{"status":"queued","labels":["self-hosted","runner-ci"]}]'
  RUN_JOBS[103]='[{"status":"in_progress","labels":["self-hosted","runner-ci"]}]'
  for run in 900 101 102 103; do RUN_STATUS["$run"]="$(jq -r --argjson id "$run" '.[] | select(.databaseId == $id) | .status' <<<"$PRIORITY_RUNS")"; done
  RUN_HEAD[101]=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  RUN_HEAD[102]=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  ci_admission
  [[ "${CANCELLED[*]}" == '101 102' ]] || fail "yield cancelled ${CANCELLED[*]} instead of both queued factory runs"
  [[ "${RERUNS[*]}" == '' ]] || fail 'factory runs were re-run while the teammate run was still queued'
  [[ "$ADMISSION_PASSES" == 1 ]] || fail 'uncontested factory lanes were held behind the teammate queue'
  grep -Fq 'CI-PRIORITY yield teammate_run=900 factory_run=101' "$LOG" || fail 'the first yield did not log its teammate run id'
  grep -Fq 'CI-PRIORITY yield teammate_run=900 factory_run=102' "$LOG" || fail 'the second yield did not log its teammate run id'
  PRIORITY_RUNS='[{"databaseId":900,"status":"in_progress","event":"pull_request","headBranch":"hand/teammate","actor":"maintainer","pullRequests":[7001]}]'
  RUN_STATUS[900]=in_progress
  RUN_JOBS[900]='[{"status":"in_progress","labels":["self-hosted","runner-ci"]}]'
  ci_admission
  [[ "${RERUNS[*]}" == '101 102' ]] || fail "released runs were not both re-run: ${RERUNS[*]}"
  [[ "$ADMISSION_PASSES" == 2 ]] || fail 'factory CI admission did not continue after the teammate run started'
  grep -Fq 'CI-PRIORITY resume teammate_run=900 factory_run=101' "$LOG" || fail 'the first re-run did not log its teammate run id'
  grep -Fq 'CI-PRIORITY resume teammate_run=900 factory_run=102' "$LOG" || fail 'the second re-run did not log its teammate run id'
  PRIORITY_RUNS='[
    {"databaseId":901,"status":"queued","event":"pull_request","headBranch":"hand/teammate","actor":"maintainer","pullRequests":[7001]},
    {"databaseId":101,"status":"queued","event":"pull_request","headBranch":"agent/issue-6001","actor":"factory","pullRequests":[6001]},
    {"databaseId":102,"status":"queued","event":"pull_request","headBranch":"agent/issue-6002","actor":"factory","pullRequests":[6002]}
  ]'
  RUN_STATUS[901]=queued; RUN_JOBS[901]='[{"status":"queued","labels":["self-hosted","runner-ci"]}]'
  ci_admission
  [[ "${CANCELLED[*]}" == '101 102 101 102' ]] || fail 'a new teammate queue did not yield both resumed factory runs again'
  grep -Fq 'CI-PRIORITY yield teammate_run=901 factory_run=101' "$LOG" || fail 'the second yield did not log its teammate run id'
  PRIORITY_RUNS='[{"databaseId":901,"status":"in_progress","event":"pull_request","headBranch":"hand/teammate","actor":"maintainer","pullRequests":[7001]}]'
  RUN_STATUS[901]=in_progress; RUN_JOBS[901]='[{"status":"in_progress","labels":["self-hosted","runner-ci"]}]'
  ci_admission
  [[ "${RERUNS[*]}" == '101 102 101 102' ]] || fail "re-yielded runs were not re-run: ${RERUNS[*]}"
  [[ "$ADMISSION_PASSES" == 4 ]] || fail 'factory CI admission did not continue after the second teammate run started'
  grep -Fq 'CI-PRIORITY resume teammate_run=901 factory_run=101' "$LOG" || fail 'the re-yielded run did not log its latest teammate run id'
}

run_unrelated_runner_case() {
  prepare
  PRIORITY_RUNS='[
    {"databaseId":900,"status":"queued","event":"pull_request","headBranch":"hand/teammate","actor":"maintainer","pullRequests":[7001]},
    {"databaseId":101,"status":"queued","event":"pull_request","headBranch":"agent/issue-6001","headSha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","actor":"factory","pullRequests":[6001]}
  ]'
  RUN_JOBS[900]='[{"status":"queued","labels":["self-hosted","runner-ci-light"]}]'
  RUN_JOBS[101]='[{"status":"queued","labels":["self-hosted","runner-ci"]}]'
  RUN_STATUS[900]=queued; RUN_STATUS[101]=queued
  ci_admission
  [[ "${CANCELLED[*]}" == '' ]] || fail 'a teammate queue on another self-hosted label cancelled factory CI'
  [[ "$ADMISSION_PASSES" == 1 ]] || fail 'a teammate queue on another configured self-hosted label blocked factory CI admission'
}

run_multi_job_label_case() {
  prepare
  PRIORITY_RUNS='[
    {"databaseId":900,"status":"queued","event":"pull_request","headBranch":"hand/teammate","actor":"maintainer","pullRequests":[7001]},
    {"databaseId":101,"status":"queued","event":"pull_request","headBranch":"agent/issue-6001","actor":"factory","pullRequests":[6001]}
  ]'
  RUN_JOBS[900]='[{"status":"queued","labels":["self-hosted","linux","runner-ci"]},{"status":"queued","labels":["self-hosted","windows","runner-other"]}]'
  RUN_JOBS[101]='[{"status":"queued","labels":["self-hosted","linux","runner-other"]}]'
  RUN_STATUS[900]=queued; RUN_STATUS[101]=queued
  ci_admission
  [[ "${CANCELLED[*]}" == '' ]] || fail 'labels from separate teammate jobs invented a shared runner and cancelled factory CI'
  [[ "$ADMISSION_PASSES" == 1 ]] || fail 'an unrelated queued factory run blocked admission on its own lane'
}

run_hosted_runner_case() {
  prepare
  PRIORITY_RUNS='[
    {"databaseId":900,"status":"queued","event":"pull_request","headBranch":"hand/teammate","actor":"teammate-a","pullRequests":[7001]},
    {"databaseId":101,"status":"queued","event":"pull_request","headBranch":"agent/issue-6001","actor":"factory","pullRequests":[6001]}
  ]'
  RUN_JOBS[900]='[{"status":"queued","labels":["ubuntu-latest"]}]'
  RUN_JOBS[101]='[{"status":"queued","labels":["self-hosted","runner-ci"]}]'
  RUN_STATUS[900]=queued
  RUN_STATUS[101]=queued
  ci_admission
  [[ "${CANCELLED[*]}" == '' ]] || fail 'a GitHub-hosted teammate run changed factory runs'
  [[ "${RERUNS[*]}" == '' ]] || fail 'a GitHub-hosted teammate run caused a factory re-run'
  [[ "$ADMISSION_PASSES" == 1 ]] || fail 'GitHub-hosted teammate run changed factory admission'
}

run_gated_ready_lane_case() {
  prepare
  PRIORITY_RUNS='[
    {"databaseId":900,"status":"queued","event":"pull_request","headBranch":"hand/teammate","actor":"maintainer","pullRequests":[7001]},
    {"databaseId":101,"status":"queued","event":"pull_request","headBranch":"agent/issue-6001","actor":"factory","pullRequests":[6001]}
  ]'
  RUN_JOBS[900]='[{"status":"queued","labels":["self-hosted","runner-ci-light"]}]'
  RUN_JOBS[101]='[{"status":"queued","labels":["self-hosted","runner-ci"]}]'
  RUN_STATUS[900]=queued; RUN_STATUS[101]=queued
  ci_runner_priority_sync
  GATED_OF=(); GATED_SLOT=(); READIED_PRS=()
  GATED_OF[agent/issue-6001]="6001 true aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  CI_HOTFIX_BRANCHES='[]'
  gated_ready unit-6001 agent/issue-6001 aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  [[ "${CANCELLED[*]}" == '' ]] || fail 'a teammate queue on runner-ci-light yielded a factory run on runner-ci'
  [[ "${READY_PRS[*]}" == '' ]] || fail 'a ready event could start work on a configured teammate-contested lane'

  prepare
  PRIORITY_RUNS='[{"databaseId":900,"status":"queued","event":"pull_request","headBranch":"hand/teammate","actor":"maintainer","pullRequests":[7001]}]'
  RUN_JOBS[900]='[{"status":"queued","labels":["self-hosted","runner-ci"]}]'
  RUN_STATUS[900]=queued
  ci_runner_priority_sync
  GATED_OF=(); GATED_SLOT=(); READIED_PRS=()
  GATED_OF[agent/issue-6001]="6001 true aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  gated_ready unit-6001 agent/issue-6001 aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  [[ "${READY_PRS[*]}" == '' ]] || fail 'a new factory workflow was readied on a teammate-contested runner label'
  grep -Fq 'CI-PRIORITY hold teammate_run=900 factory_unit=unit-6001' "$LOG" || fail 'the contested readiness hold did not log its teammate run id'

  prepare
  PRIORITY_RUNS='[{"databaseId":900,"status":"queued","event":"pull_request","headBranch":"hand/teammate","actor":"maintainer","pullRequests":[7001]}]'
  RUN_JOBS[900]='[{"status":"queued","labels":["self-hosted","runner-other"]}]'
  RUN_STATUS[900]=queued
  ci_runner_priority_sync
  GATED_OF=(); GATED_SLOT=(); READIED_PRS=()
  GATED_OF[agent/issue-6001]="6001 true aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  gated_ready unit-6001 agent/issue-6001 aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  [[ "${READY_PRS[*]}" == 6001 ]] || fail 'an unconfigured teammate label blocked readiness on configured factory lanes'
}

run_cancelled_retry_guard_case() {
  prepare
  local rc
  JOBS_UNAVAILABLE=true
  CI_PRIORITY_QUEUE_READY=false
  printf '%s\n' '{"teammate_pr_authors":[]}' > "$HAND_PRIORITY_STATE"
  rc=0; ci_runner_priority_hold_cancelled_run unit-6001 101 || rc=$?
  [[ "$rc" == 1 ]] || fail 'disabled teammate priority held an ordinary cancelled run behind a job-label lookup'

  printf '%s\n' '{"teammate_pr_authors":["teammate-a"]}' > "$HAND_PRIORITY_STATE"
  CI_PRIORITY_AUTHORS='["teammate-a"]'
  CI_PRIORITY_QUEUE_READY=true
  CI_PRIORITY_QUEUE='[]'
  rc=0; ci_runner_priority_hold_cancelled_run unit-6001 101 || rc=$?
  [[ "$rc" == 1 ]] || fail 'an empty teammate queue held an ordinary cancelled run behind a job-label lookup'

  CI_PRIORITY_QUEUE='[{"run_id":"900","labels":[["self-hosted","runner-ci"]]}]'
  rc=0; ci_runner_priority_hold_cancelled_run unit-6001 101 || rc=$?
  [[ "$rc" == 2 ]] || fail 'a queued teammate allowed a retry with unavailable factory job labels'

  ci_priority_record_yield unit-6001 101 900 '[["self-hosted","runner-ci"]]'
  CI_PRIORITY_QUEUE='[]'
  rc=0; ci_runner_priority_hold_cancelled_run unit-6001 101 || rc=$?
  [[ "$rc" == 0 ]] || fail 'an empty teammate queue bypassed a recorded yield before its resume was reconciled'
  JOBS_UNAVAILABLE=false
}

run_shared_runner_case
run_unrelated_runner_case
run_multi_job_label_case
run_hosted_runner_case
run_gated_ready_lane_case
run_cancelled_retry_guard_case
printf '%s\n' 'ci-runner-priority.test.sh: ok'
