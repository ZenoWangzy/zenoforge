ISSUE_CLOSE_HANDOFF_PATTERN='(^|[^[:alnum:]_])(belongs[[:space:]]+to|owned[[:space:]]+by|handed[[:space:]]+off[[:space:]]+to|hand[[:space:]]+off[[:space:]]+to|handoff[[:space:]]+to|handled[[:space:]]+by|assigned[[:space:]]+to|transferred[[:space:]]+to|responsibility[[:space:]]+of|pass(ed|es|ing)?[[:space:]]+to|goes[[:space:]]+to|remain(s|ed)?[[:space:]]+with|left[[:space:]]+to|done[[:space:]]+by)([^[:alnum:]_]|$)'
ISSUE_CLOSE_FOLLOWUP_CHECK_LIMIT=20

issue_close_comment_hands_off_work() {
  local comment="${1,,}"
  [[ "$comment" =~ $ISSUE_CLOSE_HANDOFF_PATTERN ]]
}

issue_close_followup_numbers() {
  local repo="${1,,}" body="$2" comment="$3" combined remaining match number namespace url path link_repo
  combined="$body"$'\n'"$comment"
  {
    while IFS= read -r match; do
      number="${match##*#}"
      printf '%s\n' "$number"
    done < <(grep -Eio 'follow-up:[[:space:]]*#[1-9][0-9]*' <<< "$combined" || true)
    remaining="$comment"
    while [[ "$remaining" =~ ([[:alnum:]_.-]+/[[:alnum:]_.-]+)?#([1-9][0-9]*) ]]; do
      match="${BASH_REMATCH[0]}"
      namespace="${BASH_REMATCH[1]}"
      number="${BASH_REMATCH[2]}"
      if [[ -z "$namespace" || "${namespace,,}" == "$repo" ]]; then
        printf '%s\n' "$number"
      fi
      remaining="${remaining#*"$match"}"
    done
    while IFS= read -r url; do
      path="${url#*github.com/}"
      link_repo="${path%%/issues/*}"
      [[ "${link_repo,,}" == "$repo" ]] || continue
      printf '%s\n' "${path##*/}"
    done < <(grep -Eo 'https?://github\.com/[[:alnum:]_.-]+/[[:alnum:]_.-]+/issues/[1-9][0-9]*' <<< "$combined" || true)
  } | sort -nu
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
    state="$(gh issue view "$number" --repo "$repo" --json state -q '.state' 2>/dev/null)" || return 2
    case "$state" in
      OPEN|open) return 0 ;;
      CLOSED|closed) ;;
      *) return 2 ;;
    esac
  done <<< "$numbers"
  return 1
}
