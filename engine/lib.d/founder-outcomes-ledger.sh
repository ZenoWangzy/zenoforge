founder_outcomes_ledger_contains() {
  local file="$1" issue="$2" sha="$3" line row_issue row_sha row_at extra
  [[ -r "$file" ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    IFS=$' \t' read -r row_issue row_sha row_at extra <<< "$line"
    if [[ "$row_issue" == "$issue" && "$row_sha" == "$sha" ]]; then
      return 0
    fi
  done < "$file"
  return 1
}

founder_outcomes_ledger_contains_recent() {
  local file="$1" issue="$2" sha="$3" now="${4:-$(date -u +%s)}"
  founder_outcomes_ledger_prune "$file" "$now" || return 2
  founder_outcomes_ledger_contains "$file" "$issue" "$sha"
}

founder_outcomes_ledger_prune() (
  local LC_ALL=C file="$1" now="${2:-$(date -u +%s)}" cutoff now_at tmp line issue sha sent_at extra changed=0
  [[ "$now" =~ ^[0-9]+$ ]] || return 1
  [[ -f "$file" ]] || return 0
  [[ -r "$file" ]] || return 1
  cutoff="$(date -u -d "@$((now - 31536000))" '+%Y-%m-%dT%H:%M:%SZ')" || return 1
  now_at="$(date -u -d "@$now" '+%Y-%m-%dT%H:%M:%SZ')" || return 1
  tmp="$(mktemp "${file}.XXXXXX")" || return 1
  trap 'if [[ -n "$tmp" ]]; then rm -- "$tmp"; fi' EXIT
  while IFS= read -r line || [[ -n "$line" ]]; do
    IFS=$' \t' read -r issue sha sent_at extra <<< "$line"
    if [[ "$issue" =~ ^[0-9]+$ && -n "$sha" && -z "$sent_at" && -z "$extra" ]]; then
      printf '%s %s %s\n' "$issue" "$sha" "$now_at" || return 1
      changed=1
    elif [[ "$issue" =~ ^[0-9]+$ && -n "$sha" && "$sent_at" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ && -z "$extra" ]]; then
      if [[ "$sent_at" < "$cutoff" ]]; then
        changed=1
      else
        printf '%s\n' "$line" || return 1
      fi
    else
      printf '%s\n' "$line" || return 1
    fi
  done < "$file" > "$tmp"
  if (( changed )); then
    mv -f -- "$tmp" "$file" || return 1
    tmp=''
  fi
)

founder_outcomes_ledger_record() {
  local file="$1" issue="$2" sha="$3" now="${4:-$(date -u +%s)}" sent_at
  [[ "$now" =~ ^[0-9]+$ ]] || return 1
  sent_at="$(date -u -d "@$now" '+%Y-%m-%dT%H:%M:%SZ')" || return 1
  mkdir -p -- "$(dirname -- "$file")" || return 1
  printf '%s %s %s\n' "$issue" "$sha" "$sent_at" >> "$file"
}

founder_outcomes_ledger_record_items() {
  local file="$1" now item issue sha
  shift
  now="$(date -u +%s)" || return 1
  for item in "$@"; do
    issue="$(jq -r '.issue' <<< "$item")" || return 1
    sha="$(jq -r '.deployed_sha' <<< "$item")" || return 1
    founder_outcomes_ledger_record "$file" "$issue" "$sha" "$now" || return 1
  done
}
