#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
engine_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
jqf() { jq "$@"; }
HAND_PRIORITY_STATE="$test_env_root/hand-priority.json"
printf '%s\n' '{"teammate_pr_authors":["teammate-a","teammate-b"]}' > "$HAND_PRIORITY_STATE"
source "$engine_root/write-guard.sh"
source "$engine_root/lib.d/teammate-claims.sh"
source "$engine_root/lib.d/supervisor-inbox.sh"
DRY_RUN=0
REPO='repo-owner/product'
CLAIM_PR_CALLS="$test_env_root/claim-pr-calls"
gh() {
  if [[ "$1" == pr && "$2" == list ]]; then
    printf '200|pr list|%s\n' "$8" >> "$CLAIM_PR_CALLS"
    [[ "${TRIAGE_CENSUS_FAIL:-0}" != 1 ]] || return 1
    case "$8" in
      repo-owner) printf '%s\n' '[{"number":19,"body":"Fixes #2452","author":{"login":"repo-owner"}}]' ;;
      teammate-a) printf '%s\n' '[{"number":18,"body":"Refs #2452","author":{"login":"teammate-a"}}]' ;;
      teammate-b) printf '%s\n' '[{"number":21,"body":"","author":{"login":"teammate-b"}}]' ;;
      *) printf '%s\n' '[]' ;;
    esac
  elif [[ "$1" == api ]]; then
    local url="$2" cache_key version body
    [[ " $* " != *' --paginate '* ]] || return 64
    [[ "$url" == "repos/$REPO/pulls?state=open&per_page=100" || "$url" == "repos/$REPO/pulls?state=open&per_page=100&page=2" ]] || return 64
    [[ "${TRIAGE_CENSUS_FAIL:-0}" != 1 ]] || return 1
    cache_key="$test_env_root/claim-pr-cache/$(printf '%s' "$url" | sha256sum | cut -d' ' -f1)"
    version=1
    [[ "$url" != *'&page=2' ]] || version="${TRIAGE_PR_VERSION:-1}"
    if [[ -r "$cache_key.version" ]] && [[ "$(<"$cache_key.version")" == "$version" ]]; then
      printf '304|REST|%s\n' "$url" >> "$CLAIM_PR_CALLS"
      cat "$cache_key.body"
      return 0
    fi
    printf '200|REST|%s\n' "$url" >> "$CLAIM_PR_CALLS"
    if [[ "$url" == *'&page=2' ]]; then
      local teammate_body='Refs #2452'
      [[ "$version" == 1 ]] || teammate_body='Refs #2452 amended'
      body="$(jq -cn --arg body "$teammate_body" '[{number:18,body:$body,user:{login:"teammate-a"}},{number:19,body:"Fixes #2452",user:{login:"repo-owner"}},{number:21,body:"",user:{login:"teammate-b"}},{number:22,body:"Refs #2452",user:{login:"factory-bot"}}]')"
    else
      body="$(jq -cn '[range(1001;1101) | {number:.,body:"",user:{login:"factory-bot"}}]')"
    fi
    mkdir -p "${cache_key%/*}"
    printf '%s' "$body" > "$cache_key.body"
    printf '%s' "$version" > "$cache_key.version"
    printf '%s\n' "$body"
  else
    return 64
  fi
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
test_teammate_open_pr_census_uses_304_when_unchanged() {
  local first second first_call_count first_calls second_calls
  first="$(teammate_open_pr_census_fetch "$REPO")"
  [[ "$(jq -c '[.[] | {number, body, author:.author.login}]' <<< "$first")" == '[{"number":18,"body":"Refs #2452","author":"teammate-a"},{"number":19,"body":"Fixes #2452","author":"repo-owner"},{"number":21,"body":"","author":"teammate-b"}]' ]] \
    || { echo 'open PR census did not filter the REST pages into the expected claim shape' >&2; return 1; }
  first_call_count="$(wc -l < "$CLAIM_PR_CALLS")"
  first_calls="$(head -n "$first_call_count" "$CLAIM_PR_CALLS")"
  [[ "$(grep -c '^200|REST|' <<< "$first_calls")" == 2 && "$(grep -c '^200|pr list|' <<< "$first_calls")" == 0 ]] \
    || { echo 'open PR census did not fetch all authors through one paged REST snapshot' >&2; return 1; }
  second="$(teammate_open_pr_census_fetch "$REPO")"
  [[ "$second" == "$first" ]] || { echo 'unchanged open PR census returned different content' >&2; return 1; }
  second_calls="$(tail -n +"$((first_call_count + 1))" "$CLAIM_PR_CALLS")"
  [[ "$(grep -c '^304|REST|' <<< "$second_calls")" == 2 ]] || { echo 'unchanged census repeated full PR body downloads instead of using 304 responses' >&2; return 1; }
  [[ "$(grep -c '^200|REST|' <<< "$second_calls")" == 0 ]] || { echo 'unchanged census downloaded a REST page body again' >&2; return 1; }
}
test_teammate_open_pr_census_uses_304_when_unchanged

test_teammate_open_pr_census_reads_updated_body() {
  local changed call_count calls
  TRIAGE_PR_VERSION=2
  call_count="$(wc -l < "$CLAIM_PR_CALLS")"
  changed="$(teammate_open_pr_census_fetch "$REPO")"
  [[ "$(jq -r '.[] | select(.number == 18) | .body' <<< "$changed")" == 'Refs #2452 amended' ]] || { echo 'changed open PR body was not fetched' >&2; return 1; }
  calls="$(tail -n +"$((call_count + 1))" "$CLAIM_PR_CALLS")"
  grep -Fq '200|REST|repos/repo-owner/product/pulls?state=open&per_page=100&page=2' <<< "$calls" \
    || { echo 'changed census page did not fetch new PR content' >&2; return 1; }
}
test_teammate_open_pr_census_reads_updated_body

census="$(teammate_open_pr_census_fetch "$REPO")"
[[ "$(jq -r '.[].number' <<< "$census")" == $'18\n19\n21' ]] || { echo 'open PR census missed teammate PR' >&2; exit 1; }
claim_numbers="$(teammate_claimed_issue_numbers '{"2452":{"number":2452,"state":"OPEN","assignees":[]}}' "$teammate_pr" "$REPO")"
[[ "$claim_numbers" == 2452 ]] || { echo 'dispatch claim snapshot missed teammate PR' >&2; exit 1; }
claim_numbers="$(teammate_claimed_issue_numbers '{"2452":{"number":2452,"state":"OPEN","assignees":[]}}' '[]' "$REPO")"
[[ -z "$claim_numbers" ]] || { echo 'dispatch claim snapshot retained a released issue' >&2; exit 1; }

rows="$(jq -cn --argjson assigned "$assigned" --argjson unassigned "$unassigned" '[$assigned, ($unassigned + {number:2453})]')"
filtered="$(teammate_claim_filter_issues "$rows" "$teammate_pr" "$REPO" 2>"$test_env_root/claim.log")"
[[ "$(jq -c '[.[].number]' <<< "$filtered")" == '[2453]' ]] || { echo 'claimed issue remained in intake candidates' >&2; exit 1; }
grep -Fq 'teammate claim' "$test_env_root/claim.log" || { echo 'claim skip line was not logged' >&2; exit 1; }

test_needs_triage_snapshot_alerts_after_three_failed_ticks() {
  local issue='[{"number":3794,"state":"OPEN","assignees":[],"labels":[{"name":"needs-triage"}]}]' filtered tick
  local alerts="$AGENT_HOME/supervisor-inbox"
  alert_count() { awk '/needs-triage-snapshot-failed/ { count++ } END { print count + 0 }' "$alerts"; }
  failure_tick() {
    if (TEAMMATE_PR_CENSUS=''; teammate_claim_filter_needs_triage "$issue" "$REPO" >/dev/null 2>&1); then
      echo 'triage snapshot failure unexpectedly succeeded' >&2
      return 1
    fi
  }
  TRIAGE_CENSUS_FAIL=1
  for tick in 1 2; do
    failure_tick || { echo "triage snapshot failure tick $tick unexpectedly succeeded" >&2; exit 1; }
  done
  [[ ! -s "$alerts" ]] || { echo 'triage snapshot alerted before three failed ticks' >&2; exit 1; }
  failure_tick || exit 1
  [[ "$(alert_count)" == 1 ]] || { echo 'triage snapshot did not alert on the third failed tick' >&2; exit 1; }
  grep -Fq 'consecutive=3 threshold=3 episode=1 reason=Three ticks filter transient API blips before alerting a persistent dispatch outage.' "$alerts" \
    || { echo 'triage snapshot alert omitted its threshold or rationale' >&2; exit 1; }
  failure_tick || exit 1
  [[ "$(alert_count)" == 1 ]] || { echo 'triage snapshot repeated the same episode alert' >&2; exit 1; }
  TRIAGE_CENSUS_FAIL=0
  filtered="$(teammate_claim_filter_needs_triage "$issue" "$REPO")"
  [[ "$filtered" == "$issue" ]] || { echo 'successful triage snapshot returned the wrong issues' >&2; exit 1; }
  TRIAGE_CENSUS_FAIL=1
  for tick in 1 2; do
    failure_tick || { echo "recovered triage snapshot failure tick $tick unexpectedly succeeded" >&2; exit 1; }
  done
  [[ "$(alert_count)" == 1 ]] || { echo 'triage recovery did not reset the consecutive failure count' >&2; exit 1; }
  failure_tick || exit 1
  [[ "$(alert_count)" == 2 ]] || { echo 'triage snapshot did not alert on the next failed episode' >&2; exit 1; }
}
test_needs_triage_snapshot_alerts_after_three_failed_ticks

printf '%s\n' 'teammate claim behavior passed'
