ISSUE_CLOSE_HANDOFF_PATTERN='^[[:space:]]*Follow-up:'
ISSUE_CLOSE_FOLLOWUP_CHECK_LIMIT=20

issue_close_comment_hands_off_work() {
  grep -Eiq "$ISSUE_CLOSE_HANDOFF_PATTERN" <<< "$1"
}

issue_close_followup_numbers() {
  local body="$2" comment="$3" combined match number
  combined="$body"$'\n'"$comment"
  while IFS= read -r match; do
    match="${match,,}"
    [[ "$match" =~ ^[[:space:]]*follow-up:[[:space:]]*#([1-9][0-9]*)[[:space:]]*$ ]] || continue
    number="${BASH_REMATCH[1]}"
    printf '%s\n' "$number"
  done < <(grep -Eio '^[[:space:]]*Follow-up:[[:space:]]*#[1-9][0-9]*[[:space:]]*$' <<< "$combined" || true) | sort -nu
}

issue_close_read_followup_state() {
  local repo="$1" number="$2" output status
  if [[ "${SWEEP_INCOMPLETE_CLOSURE_ACTIVE:-0}" == 1 ]]; then
    if (( SWEEP_INCOMPLETE_CLOSURE_QUERY_COUNT >= SWEEP_INCOMPLETE_CLOSURE_MAX_QUERIES )); then
      SWEEP_INCOMPLETE_CLOSURE_STOP=1
      SWEEP_INCOMPLETE_CLOSURE_STOP_REASON="query limit $SWEEP_INCOMPLETE_CLOSURE_MAX_QUERIES reached"
      return 2
    fi
    SWEEP_INCOMPLETE_CLOSURE_QUERY_COUNT=$((SWEEP_INCOMPLETE_CLOSURE_QUERY_COUNT + 1))
    if output="$(gh issue view "$number" --repo "$repo" --json state -q '.state' 2>&1)"; then
      ISSUE_CLOSE_FOLLOWUP_STATE="$output"
      return 0
    else
      status=$?
    fi
    if [[ "$output" =~ (^|[^0-9])(403|429)([^0-9]|$) ]] || [[ "${output,,}" == *"rate limit"* ]]; then
      SWEEP_INCOMPLETE_CLOSURE_STOP=1
      SWEEP_INCOMPLETE_CLOSURE_STOP_REASON='GitHub API returned 403/429'
    fi
    return "$status"
  fi
  ISSUE_CLOSE_FOLLOWUP_STATE="$(gh issue view "$number" --repo "$repo" --json state -q '.state' 2>/dev/null)" || return 2
}

issue_close_has_open_followup() {
  local repo="$1" body="$2" comment="$3" numbers number state count
  numbers="$(issue_close_followup_numbers "$repo" "$body" "$comment")" || return 2
  if [[ -n "$numbers" ]]; then
    count="$(wc -l <<< "$numbers")" || return 2
    if (( count > ISSUE_CLOSE_FOLLOWUP_CHECK_LIMIT )); then
      echo "issue_close_has_open_followup: more than $ISSUE_CLOSE_FOLLOWUP_CHECK_LIMIT issue references; state is unknown" >&2
      return 2
    fi
  fi
  while IFS= read -r number; do
    [[ "$number" =~ ^[1-9][0-9]*$ ]] || continue
    issue_close_read_followup_state "$repo" "$number" || return 2
    state="$ISSUE_CLOSE_FOLLOWUP_STATE"
    case "$state" in
      OPEN|open) return 0 ;;
      CLOSED|closed) ;;
      *) return 2 ;;
    esac
  done <<< "$numbers"
  return 1
}
