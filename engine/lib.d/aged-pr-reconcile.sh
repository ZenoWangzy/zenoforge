aged_pr_reconcile_live() (
  local issue="$1" lock_fd issue_json label stage target="" current count=0
  state_lock_take "$issue" lock_fd || return 1
  issue_json="$(gh issue view "$issue" --repo "$REPO" --json number,state,labels 2>/dev/null)" || return 1
  jq -e --argjson issue "$issue" '.number == $issue and (.state | IN("OPEN","CLOSED")) and (.labels | type == "array")' <<<"$issue_json" >/dev/null || return 1
  [[ "$(jq -r .state <<<"$issue_json")" != CLOSED ]] || return 0
  jq -e 'any(.labels[]?; .name == "on-hold")' <<<"$issue_json" >/dev/null && return 1
  while IFS= read -r label; do
    for stage in tracker "${ALL_STATE_LABELS[@]}"; do
      [[ "$stage" != "$label" ]] || { target="$label"; count=$((count + 1)); }
    done
  done < <(jq -r '.labels[]?.name // empty' <<<"$issue_json")
  (( count == 1 )) || return 1
  current="$(state_read "$issue")" || return 1
  current="$(jq -er 'select(type == "object") | .state // "untracked"' <<<"$current")" || return 1
  issue_transition_state_is_valid "$current" || return 1
  [[ "$current" != "$target" ]] || return 0
  issue_transition_allowed "$current" "$target" aged-pr-release-reconcile || return 0
  issue_transition "$issue" "$target" aged-pr-release-reconcile . 1 "$issue_json" "" 0 "" __issue_transition_lock_held
)
