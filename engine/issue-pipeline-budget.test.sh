#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$SCRIPT_DIR/lib.sh"
ROUTE_FUNCTIONS="$(sed -n '/^pipeline_system_factory_infra_paths_valid() {/,/^}/p; /^pipeline_system_external_pr_check_state() {/,/^}/p; /^pipeline_system_external_pr_to_product() {/,/^}/p; /^pipeline_system_hand_external_pr_conclusion() {/,/^}/p' "$SCRIPT_DIR/issue-pipeline.sh")"
eval "$ROUTE_FUNCTIONS"

TEST_ROOT="$(mktemp -d)"
trap 'rm -rf -- "$TEST_ROOT" "$test_env_root"' EXIT
PR_ORIGIN="$TEST_ROOT/origin.git"
PR_REPO="$TEST_ROOT/repo"
PR_REPORT="$TEST_ROOT/report"
MERGE_LOG="$TEST_ROOT/merges.log"
PR_STATE=OPEN
mkdir -p "$TEST_ROOT"
git init --bare -q "$PR_ORIGIN"
git init -q -b main "$PR_REPO"
git -C "$PR_REPO" config user.name 'Issue Pipeline Test'
git -C "$PR_REPO" config user.email issue-pipeline-test@example.invalid
git -C "$PR_REPO" remote add origin "$PR_ORIGIN"
printf 'x' > "$PR_REPO/CLAUDE.md"
head -c 8191 /dev/zero > "$PR_REPO/AGENTS.md"
git -C "$PR_REPO" add CLAUDE.md AGENTS.md
git -C "$PR_REPO" commit -qm 'fixture: within the always-loaded budget'
git -C "$PR_REPO" push -q origin main
head -c 8192 /dev/zero > "$PR_REPO/AGENTS.md"
git -C "$PR_REPO" add AGENTS.md
git -C "$PR_REPO" commit -qm 'fixture: exceed the always-loaded budget'
git -C "$PR_REPO" push -q origin HEAD:refs/pull/991113/head
PR_HEAD="$(git -C "$PR_REPO" rev-parse HEAD)"

REPO=ZenoWangzy/zenoforge
REPO_DIR="$PR_REPO"
INFRA=ZenoWangzy/zenoforge
GH_KEY_CACHE_DIR="$TEST_ROOT/gh-cache"
export REPO REPO_DIR INFRA GH_KEY_CACHE_DIR
printf 'STATUS: DONE\nUpdated PR: https://github.com/%s/pull/991113\n' "$INFRA" > "$PR_REPORT"

gh() {
  case "$1 $2" in
    'repo view') printf '%s\n' main ;;
    'pr view')
      jq -cn --arg head "$PR_HEAD" --arg state "$PR_STATE" \
        '{number:991113,state:$state,baseRefName:"main",headRefName:"agent/issue-991016",headRefOid:$head,mergeable:"MERGEABLE",mergeStateStatus:"CLEAN",isDraft:false,mergedAt:null,mergeCommit:null,body:"Refs ZenoWangzy/zenoforge#991016",changedFiles:1,files:[{path:"AGENTS.md"}],statusCheckRollup:[{__typename:"CheckRun",status:"COMPLETED",conclusion:"SUCCESS"}]}'
      ;;
    'api --paginate')
      [[ "$3" == *"/pulls/991113/files?per_page=100" ]] || return 1
      printf '%s\n' '[{"filename":"AGENTS.md"}]'
      ;;
    'pr merge') printf '%s\n' "$*" >> "$MERGE_LOG" ;;
    *) return 1 ;;
  esac
}

issue_json='{"number":991016,"title":"External factory work","body":"pipeline-system","comments":[],"labels":[{"name":"pipeline-system"},{"name":"on-hold"}],"state":"OPEN"}'
output="$TEST_ROOT/output"
if (cd "$PR_REPO" && pipeline_system_hand_external_pr_conclusion 991016 "$PR_REPORT" "$issue_json") >"$output" 2>&1; then
  echo 'over-budget AGENTS.md was accepted by issue-pipeline admission' >&2
  exit 1
else
  status=$?
fi
[[ "$status" == 3 ]] || { echo "over-budget AGENTS.md returned status $status, expected 3" >&2; exit 1; }
grep -Fq 'CLAUDE.md + AGENTS.md is 8193 bytes, budget 8192 bytes' "$output" \
  || { echo 'issue-pipeline refusal omitted the shared byte-budget diagnostic' >&2; exit 1; }
grep -Fq 'failed shared budget admission; dispatching hand repair' "$output" \
  || { echo 'issue-pipeline refusal did not enter the hand-repair route' >&2; exit 1; }
[[ ! -s "$MERGE_LOG" ]] || { echo 'over-budget AGENTS.md reached the issue-pipeline merge' >&2; exit 1; }
echo 'ok - over-budget AGENTS.md is refused by issue-pipeline admission'
echo 'ok - over-budget AGENTS.md returns the external PR to hand repair'
echo 'ok - over-budget AGENTS.md never reaches the issue-pipeline merge'

pipeline_system_factory_infra_paths_valid() { return 1; }
pipeline_system_external_pr_to_product() { return 0; }
BUDGET_CALLS=0
land_pr_prompt_byte_budget_check() {
  BUDGET_CALLS=$((BUDGET_CALLS + 1))
  return 1
}
PR_STATE=MERGED
if (cd "$PR_REPO" && pipeline_system_hand_external_pr_conclusion 991016 "$PR_REPORT" "$issue_json") >"$output" 2>&1; then
  :
else
  status=$?
  echo "already-merged AGENTS.md PR returned status $status" >&2
  exit 1
fi
[[ "$BUDGET_CALLS" == 0 ]] \
  || { echo 'already-merged AGENTS.md PR ran prompt budget admission' >&2; exit 1; }
echo 'ok - already-merged AGENTS.md PR skips prompt budget admission'
