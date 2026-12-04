declare -F hand_priority_state_file >/dev/null 2>&1 || source "$(dirname -- "${BASH_SOURCE[0]}")/../dispatch-load-guard.sh"

teammate_claim_jq() {
  if declare -F jqf >/dev/null 2>&1; then jqf "$@"; else jq "$@"; fi
}

teammate_open_pr_census_fetch() {
  local repo="$1" owner="${1%%/*}" state_file authors author found
  [[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 1
  state_file="$(hand_priority_state_file)" || return 1
  authors="$(teammate_claim_jq -er --arg owner "$owner" '(.teammate_pr_authors // []) as $authors | if ($authors | type) != "array" or any($authors[]; type != "string" or . == "") then error("invalid teammate author list") else ([$owner] + $authors | map(ascii_downcase) | unique | .[]) end' "$state_file")" || return 1
  while IFS= read -r author; do
    [[ -n "$author" ]] || continue
    found="$(gh pr list --repo "$repo" --state open --author "$author" --limit 1000 --json number,body,author)" || return 1
    teammate_claim_jq -ce 'if type == "array" and all(.[]; (.number | type) == "number" and ((.body // "") | type) == "string" and ((.author.login // "") | type) == "string") then . else error("invalid open PR census") end' <<<"$found" >/dev/null || return 1
    printf '%s\n' "$found"
  done <<<"$authors" | teammate_claim_jq -sc 'add // [] | unique_by(.number)'
}

teammate_open_pr_census() {
  local repo="$1" key="${1//\//-}"
  if declare -F gh_tick_cache_get >/dev/null 2>&1; then
    gh_tick_cache_get "teammate-open-prs-$key.json" teammate_open_pr_census_fetch "$repo"
  else
    teammate_open_pr_census_fetch "$repo"
  fi
}

teammate_claim_filter_live() {
  local issues_json="$1" repo="$2"
  teammate_claim_jq -e 'type == "array"' <<<"$issues_json" >/dev/null || return 2
  teammate_claim_jq -e 'length > 0' <<<"$issues_json" >/dev/null || { printf '[]\n'; return 0; }
  if [[ -z "${TEAMMATE_PR_CENSUS:-}" ]]; then
    TEAMMATE_PR_CENSUS="$(teammate_open_pr_census "$repo")" || { echo 'issue-pipeline: teammate claim census unavailable; skipping dispatch' >&2; return 2; }
  fi
  teammate_claim_filter_issues "$issues_json" "$TEAMMATE_PR_CENSUS" "$repo"
}

teammate_claim_dispatch_allowed() {
  local stage="$1" issue="$2" repo="$3" issue_json prs_json status
  [[ "$stage" == triage || "$stage" == implement || "$stage" == advisor || "$stage" == recut ]] || return 0
  [[ "$issue" =~ ^[1-9][0-9]*$ ]] || return 1
  issue_json="$(issue_rest_view "$issue" "$repo")" || { echo "issue-pipeline: teammate claim state unavailable issue=#$issue; dispatch held" >&2; return 1; }
  [[ "$(teammate_claim_jq -r '.state // empty' <<<"$issue_json")" == OPEN ]] || { echo "issue-pipeline: teammate claim issue=#$issue is not open; dispatch held" >&2; return 1; }
  prs_json="$(teammate_open_pr_census "$repo")" || { echo "issue-pipeline: teammate claim census unavailable issue=#$issue; dispatch held" >&2; return 1; }
  if teammate_issue_claim_status "$issue_json" "$prs_json" "$repo"; then
    echo "issue-pipeline: teammate claim issue=#$issue; skipping dispatch" >&2
    return 1
  else
    status=$?
    [[ "$status" == 1 ]] || { echo "issue-pipeline: teammate claim state unavailable issue=#$issue; dispatch held" >&2; return 1; }
  fi
}

teammate_issue_claim_status() {
  local issue_json="$1" prs_json="$2" repo="$3" owner="${3%%/*}" state_file result module_dir
  [[ "$repo" == */* && -n "$owner" ]] || return 2
  state_file="$(hand_priority_state_file)" || return 2
  module_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || return 2
  result="$(teammate_claim_jq -L "$module_dir" -r --arg owner "$owner" --slurpfile prs <(printf '%s' "$prs_json") --slurpfile config "$state_file" \
    'import "teammate-claims" as c; c::issue_claim_status(.; $prs[0]; $config[0]; $owner)' <<<"$issue_json")" || return 2
  case "$result" in true) return 0 ;; false) return 1 ;; *) return 2 ;; esac
}

teammate_claim_filter_issues() {
  local issues_json="$1" prs_json="$2" repo="$3" owner="${3%%/*}" state_file module_dir result
  [[ "$repo" == */* && -n "$owner" ]] || return 2
  state_file="$(hand_priority_state_file)" || return 2
  module_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || return 2
  result="$(teammate_claim_jq -L "$module_dir" -c --arg owner "$owner" --slurpfile prs <(printf '%s' "$prs_json") --slurpfile config "$state_file" '
    import "teammate-claims" as c;
    [.[] | {issue:., claimed:c::issue_claim_status(.; $prs[0]; $config[0]; $owner)}] as $rows
    | if any($rows[]; .claimed == null) then error("claim state unavailable")
      else {claimed:[$rows[] | select(.claimed) | .issue.number], available:[$rows[] | select(.claimed | not) | .issue]} end
  ' <<<"$issues_json")" || return 2
  while IFS= read -r number; do
    [[ -n "$number" ]] && echo "issue-pipeline: teammate claim issue=#$number; skipping dispatch" >&2
  done < <(teammate_claim_jq -r '.claimed[]' <<<"$result")
  teammate_claim_jq -c '.available' <<<"$result"
}

teammate_claimed_issue_numbers() {
  local issues_json="$1" prs_json="$2" repo="$3" owner="${3%%/*}" state_file module_dir
  [[ "$repo" == */* && -n "$owner" ]] || return 2
  state_file="$(hand_priority_state_file)" || return 2
  module_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" || return 2
  teammate_claim_jq -L "$module_dir" -r --arg owner "$owner" --slurpfile prs <(printf '%s' "$prs_json") --slurpfile config "$state_file" '
    import "teammate-claims" as c;
    if type != "object" then error("invalid issue census")
    else [. as $issues | to_entries[]
      | c::issue_claim_status(.value; $prs[0]; $config[0]; $owner) as $claimed
      | if $claimed == null then error("claim state unavailable") elif $claimed then .key else empty end] | .[]
    end
  ' <<<"$issues_json"
}
