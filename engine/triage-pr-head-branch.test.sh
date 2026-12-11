#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

engine_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$engine_dir/lib.d/triage-pr-census.sh"
REPO=fixture/target
export PR_BRANCH_CALLS="$test_env_root/branch-calls"
now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

gh() {
  case "$*" in
    'api --paginate --slurp repos/fixture/target/pulls?state=open&per_page=100')
      jq -cn --arg now "$now" '[[
        {number:10,state:"open",draft:false,head:{ref:"shared-branch",repo:{full_name:"fork/repo"}},base:{ref:"main"},title:"fork PR",body:"Refs #77",updated_at:$now},
        {number:11,state:"open",draft:false,head:{ref:"target-only",repo:{full_name:"fixture/target"}},base:{ref:"main"},title:"same-repository PR",body:"Refs #77",updated_at:$now},
        {number:12,state:"open",draft:false,head:{ref:"target-only",repo:null},base:{ref:"main"},title:"missing head repository",body:"Refs #77",updated_at:$now}
      ]]' ;;
    'api repos/fixture/target/pulls?state=closed&sort=updated&direction=desc&per_page=100&page=1')
      echo '[]' ;;
    'api repos/fork/repo/branches/shared-branch')
      printf '%s\n' "$*" >> "$PR_BRANCH_CALLS"
      return 1 ;;
    'api repos/fixture/target/branches/shared-branch'|'api repos/fixture/target/branches/target-only')
      printf '%s\n' "$*" >> "$PR_BRANCH_CALLS"
      return 0 ;;
    *) return 1 ;;
  esac
}

triage_pr_census_load "$now" "$REPO" 77
prs="$(triage_pr_census_for_issue 77)"
jq -e '[.[].headRepoFullName] == ["fork/repo", "fixture/target", null]' <<< "$prs" >/dev/null

: > "$PR_BRANCH_CALLS"
branch_exists=()
while IFS= read -r pr; do
  pr_file="$test_env_root/pr-$(( ${#branch_exists[@]} + 1 )).json"
  printf '%s\n' "$pr" > "$pr_file"
  branch_exists+=("$(triage_pr_head_branch_exists "$pr_file" "$REPO")")
done < <(jq -c '.[]' <<< "$prs")

[[ "${branch_exists[*]}" == 'false true false' ]]
expected_calls=$'api repos/fork/repo/branches/shared-branch\napi repos/fixture/target/branches/target-only'
[[ "$(cat "$PR_BRANCH_CALLS")" == "$expected_calls" ]]
printf 'triage-pr-head-branch.test.sh: ok\n'
