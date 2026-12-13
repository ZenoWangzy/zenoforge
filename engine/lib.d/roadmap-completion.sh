roadmap_completion_close() {
  local n="$1" issue counts
  issue="$(gh api "repos/$REPO/issues/$n")" || return 1
  counts="$(jq -er '
    select(.state == "open" and (.pull_request | not))
    | select(any(.labels[]?; .name == "roadmap-theme" or .name == "roadmap-epic"))
    | .sub_issues_summary
    | select((.total | type) == "number" and (.completed | type) == "number")
    | select(.total > 0 and .completed == .total)
    | "\(.completed)/\(.total)"
  ' <<< "$issue")" || return 0
  guarded_write gh issue close "$n" --repo "$REPO" --reason completed \
    --comment "$BOT_DISCLAIMER
All sub-issues are complete: $counts."
}

roadmap_completion_sweep() {
  local issues candidate_rows candidates context n failed=0
  issues="$(issue_rest_list "$REPO" open '' all)" || return 1
  candidate_rows="$(jq -ce '[.[] | select(any(.labels[]?; .name == "roadmap-theme" or .name == "roadmap-epic"))]' <<< "$issues")" || return 1
  jq -e 'length > 0' <<< "$candidate_rows" >/dev/null || return 0
  gh_tick_attempt_timeout_sec >/dev/null 2>&1 || return 0
  if ! context="$(issue_rest_graphql_context "$candidate_rows")"; then
    echo "roadmap_completion_sweep: summary query failed; retrying next tick" >&2
    return 0
  fi
  candidates="$(issue_rest_context_merge "$candidate_rows" "$context")" || return 1
  candidates="$(jq -ce '[.[] | select((.subIssuesSummary.total | type) == "number" and (.subIssuesSummary.completed | type) == "number" and .subIssuesSummary.total > 0 and .subIssuesSummary.completed == .subIssuesSummary.total)]' <<< "$candidates")" || return 1
  while IFS= read -r n; do
    [[ "$n" =~ ^[1-9][0-9]*$ ]] || continue
    gh_tick_attempt_timeout_sec >/dev/null 2>&1 || break
    if ! coord_with_ticket "issue-$n" -- roadmap_completion_close "$n"; then
      echo "roadmap_completion_sweep: could not close or inspect #$n; retrying next tick" >&2
      failed=1
    fi
  done < <(jq -r '.[].number' <<< "$candidates" | shuf)
  return "$failed"
}
