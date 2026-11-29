aged_pr_complete_release_live() (
  local issue="$1" pr="$2" lock_fd issue_json label stage target="" current count=0 held=0
  state_lock_take "$issue" lock_fd || return 1
  issue_json="$(gh issue view "$issue" --repo "$REPO" --json number,state,labels 2>/dev/null)" || return 1
  jq -e --argjson issue "$issue" '.number == $issue and (.state | IN("OPEN","CLOSED")) and (.labels | type == "array")' <<<"$issue_json" >/dev/null || return 1
  [[ "$(jq -r .state <<<"$issue_json")" != CLOSED ]] || return 0
  jq -e 'any(.labels[]?; .name == "on-hold")' <<<"$issue_json" >/dev/null && held=1
  while IFS= read -r label; do
    for stage in tracker "${ALL_STATE_LABELS[@]}"; do
      [[ "$stage" != "$label" ]] || { target="$label"; count=$((count + 1)); }
    done
  done < <(jq -r '.labels[]?.name // empty' <<<"$issue_json")
  if (( held )); then
    (( count == 0 )) || return 0
  else
    if (( count == 2 )) && jq -e '[.labels[]?.name] | (index("concluded") != null and (index("released") != null or index("duplicate") != null))' <<<"$issue_json" >/dev/null; then return 0; fi
    (( count == 1 )) || return 1
    [[ "$target" == ready-for-agent ]] || return 0
  fi
  current="$(state_read "$issue")" || return 1
  current="$(jq -er 'select(type == "object") | .state // "untracked"' <<<"$current")" || return 1
  issue_transition_state_is_valid "$current" || return 1
  if (( held )); then
    [[ "$current" == untracked || "$current" == ready-for-agent ]] || return 0
    issue_transition "$issue" ready-for-agent "bare-hold-release:aged-pr-$pr" . 0 "$issue_json" "" 0 "" __issue_transition_lock_held
  else
    [[ "$current" == untracked ]] || return 0
    issue_transition "$issue" ready-for-agent aged-pr-release-reconcile . 1 "$issue_json" "" 0 "" __issue_transition_lock_held
  fi
)
