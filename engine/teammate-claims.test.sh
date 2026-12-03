#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
engine_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
jqf() { jq "$@"; }
HAND_PRIORITY_STATE="$test_env_root/hand-priority.json"
printf '%s\n' '{"teammate_pr_authors":["teammate-a","teammate-b"]}' > "$HAND_PRIORITY_STATE"
source "$engine_root/lib.d/teammate-claims.sh"
REPO='repo-owner/product'
CLAIM_PR_CALLS="$test_env_root/claim-pr-calls"
gh() {
  [[ "$1" == pr && "$2" == list ]] || return 64
  printf '%s\n' "$*" >> "$CLAIM_PR_CALLS"
  local author="$8"
  case "$author" in
    teammate-a) printf '%s\n' '[{"number":18,"body":"Refs #2452","author":{"login":"teammate-a"}}]' ;;
    *) printf '%s\n' '[]' ;;
  esac
}
assigned="$(jq -cn '{number:2452,state:"OPEN",assignees:[{login:"teammate-a"}]}')"
owner_assigned="$(jq -cn '{number:2452,state:"OPEN",assignees:[{login:"repo-owner"}]}')"
unassigned="$(jq -cn '{number:2452,state:"OPEN",assignees:[]}')"
teammate_pr='[{"number":18,"state":"OPEN","author":{"login":"teammate-b"},"body":"Refs #2452"}]'
owner_pr='[{"number":19,"state":"OPEN","author":{"login":"repo-owner"},"body":"Fixes #2452"}]'
other_pr='[{"number":20,"state":"OPEN","author":{"login":"factory-bot"},"body":"Refs #2452"}]'
closed_pr='[{"number":21,"state":"CLOSED","author":{"login":"teammate-a"},"body":"Refs #2452"}]'

assert_status() {
  local label="$1" expected="$2" issue="$3" prs="$4" rc=0 actual
  teammate_issue_claim_status "$issue" "$prs" "$REPO" || rc=$?
  case "$rc" in 0) actual=true ;; 1) actual=false ;; *) actual=unknown ;; esac
  [[ "$actual" == "$expected" ]] || { printf '%s: expected %s, got %s\n' "$label" "$expected" "$actual" >&2; exit 1; }
}

assert_status 'teammate assignee claims open issue' true "$assigned" '[]'
assert_status 'repository owner assignee claims open issue' true "$owner_assigned" '[]'
assert_status 'open teammate PR claims referenced issue' true "$unassigned" "$teammate_pr"
assert_status 'repository owner PR claims referenced issue' true "$unassigned" "$owner_pr"
assert_status 'factory PR does not claim issue' false "$unassigned" "$other_pr"
assert_status 'closed teammate PR releases issue' false "$unassigned" "$closed_pr"
assert_status 'unassignment releases issue' false "$unassigned" '[]'
assert_status 'partial issue reference does not match' false "$unassigned" '[{"author":{"login":"teammate-a"},"body":"Refs #24520"}]'
census="$(teammate_open_pr_census_fetch "$REPO")"
[[ "$(jq -r '.[].number' <<< "$census")" == 18 ]] || { echo 'open PR census missed teammate PR' >&2; exit 1; }
[[ "$(sed -n 's/.*--author \([^ ]*\).*/\1/p' "$CLAIM_PR_CALLS" | paste -sd, -)" == 'repo-owner,teammate-a,teammate-b' ]] || { echo 'open PR census did not query all configured authors' >&2; exit 1; }
claim_numbers="$(teammate_claimed_issue_numbers '{"2452":{"number":2452,"state":"OPEN","assignees":[]}}' "$teammate_pr" "$REPO")"
[[ "$claim_numbers" == 2452 ]] || { echo 'dispatch claim snapshot missed teammate PR' >&2; exit 1; }
claim_numbers="$(teammate_claimed_issue_numbers '{"2452":{"number":2452,"state":"OPEN","assignees":[]}}' '[]' "$REPO")"
[[ -z "$claim_numbers" ]] || { echo 'dispatch claim snapshot retained a released issue' >&2; exit 1; }

rows="$(jq -cn --argjson assigned "$assigned" --argjson unassigned "$unassigned" '[$assigned, ($unassigned + {number:2453})]')"
filtered="$(teammate_claim_filter_issues "$rows" "$teammate_pr" "$REPO" 2>"$test_env_root/claim.log")"
[[ "$(jq -c '[.[].number]' <<< "$filtered")" == '[2453]' ]] || { echo 'claimed issue remained in intake candidates' >&2; exit 1; }
grep -Fq 'teammate claim' "$test_env_root/claim.log" || { echo 'claim skip line was not logged' >&2; exit 1; }

printf '%s\n' 'teammate claim behavior passed'
