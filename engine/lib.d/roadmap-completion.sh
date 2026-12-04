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
  local issues n failed=0
  issues="$(issue_rest_list "$REPO" open '' all)" || return 1
  while IFS= read -r n; do
    [[ "$n" =~ ^[1-9][0-9]*$ ]] || continue
    gh_tick_attempt_timeout_sec >/dev/null 2>&1 || break
    if ! coord_with_ticket "issue-$n" -- roadmap_completion_close "$n"; then
      echo "roadmap_completion_sweep: could not close or inspect #$n; retrying next tick" >&2
      failed=1
    fi
  done < <(jq -r '.[] | select(any(.labels[]?; .name == "roadmap-theme" or .name == "roadmap-epic")) | .number' <<< "$issues" | shuf)
  return "$failed"
}
