declare -F hand_priority_state_file >/dev/null 2>&1 || source "$(dirname -- "${BASH_SOURCE[0]}")/../dispatch-load-guard.sh"

teammate_claim_jq() {
  if declare -F jqf >/dev/null 2>&1; then jqf "$@"; else jq "$@"; fi
}

teammate_open_pr_census_fetch() {
  local repo="$1" owner="${1%%/*}" state_file authors authors_json page_json page_count page=1 url pages_json
  local -a pages=()
  [[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 1
  state_file="$(hand_priority_state_file)" || return 1
  authors="$(teammate_claim_jq -er --arg owner "$owner" '(.teammate_pr_authors // []) as $authors | if ($authors | type) != "array" or any($authors[]; type != "string" or . == "") then error("invalid teammate author list") else ([$owner] + $authors | map(ascii_downcase) | unique | .[]) end' "$state_file")" || return 1
  authors_json="$(printf '%s\n' "$authors" | teammate_claim_jq -Rsc 'split("\n") | map(select(length > 0))')" || return 1
  while :; do
    url="repos/$repo/pulls?state=open&per_page=100"
    (( page == 1 )) || url+="&page=$page"
    page_json="$(gh api "$url")" || return 1
    teammate_claim_jq -e 'type == "array" and all(.[]; (.number | type) == "number" and ((.body // "") | type) == "string" and ((.user.login // "") | type) == "string")' <<<"$page_json" >/dev/null || return 1
    pages+=("$page_json")
    page_count="$(teammate_claim_jq -er 'length' <<<"$page_json")" || return 1
    (( page_count < 100 )) && break
    page=$((page + 1))
  done
  pages_json="$(printf '%s\n' "${pages[@]}" | teammate_claim_jq -sc 'add // []')" || return 1
  teammate_claim_jq -ce --argjson authors "$authors_json" '
    map({number, body:(.body // ""), author:{login:(.user.login // "")}})
    | map(select(.author.login | ascii_downcase as $login | $authors | index($login)))
    | unique_by(.number)
  ' <<<"$pages_json"
}

teammate_open_pr_census() {
  local repo="$1" key="${1//\//-}"
  if declare -F gh_tick_cache_get >/dev/null 2>&1; then
    gh_tick_cache_get "teammate-open-prs-$key.json" teammate_open_pr_census_fetch "$repo"
  else
    teammate_open_pr_census_fetch "$repo"
  fi
}

NEEDS_TRIAGE_SNAPSHOT_FAILURE_ALERT_TICKS=3
NEEDS_TRIAGE_SNAPSHOT_FAILURE_ALERT_REASON='Three ticks filter transient API blips before alerting a persistent dispatch outage.'

needs_triage_snapshot_health() {
  (($# == 2)) || return 2
  local repo="$1" failed="$2" agent_home="${AGENT_HOME:?AGENT_HOME is required}" state_file lock_file lock_fd
  local count=0 episode=0 alerted=0 tmp status=0
  [[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ && "$failed" =~ ^[01]$ ]] || return 64
  state_file="$agent_home/state/needs-triage-snapshot-${repo//\//%2F}"
  lock_file="$state_file.lock"
  [[ "$failed" != 0 || -e "$state_file" ]] || return 0
  agent_pipeline_write_guard needs_triage_snapshot_health "$state_file" "$lock_file" || return 1
  mkdir -p -- "${state_file%/*}" || return 1
  exec {lock_fd}>>"$lock_file" || return 1
  flock -x "$lock_fd" || { exec {lock_fd}>&-; return 1; }
  if [[ -r "$state_file" ]]; then
    IFS= read -r count < "$state_file" || count=0
    episode="$(sed -n '2p' "$state_file")"
    alerted="$(sed -n '3p' "$state_file")"
  fi
  [[ "$count" =~ ^[0-9]+$ ]] || count=0
  [[ "$episode" =~ ^[0-9]+$ ]] || episode=0
  [[ "$alerted" =~ ^[01]$ ]] || alerted=0
  if [[ "$failed" == 0 ]]; then
    count=0
    alerted=0
  else
    if (( count == 0 )); then episode=$((episode + 1)); alerted=0; fi
    count=$((count + 1))
    if (( count >= NEEDS_TRIAGE_SNAPSHOT_FAILURE_ALERT_TICKS )) && [[ "$alerted" == 0 ]]; then
      if supervisor_inbox_append_once "needs-triage-snapshot:$repo:$episode" \
        "needs-triage-snapshot-failed repo=$repo consecutive=$count threshold=$NEEDS_TRIAGE_SNAPSHOT_FAILURE_ALERT_TICKS episode=$episode reason=$NEEDS_TRIAGE_SNAPSHOT_FAILURE_ALERT_REASON"; then
        alerted=1
      fi
    fi
  fi
  if ! tmp="$(mktemp "$state_file.XXXXXX")"; then
    flock -u "$lock_fd"; exec {lock_fd}>&-; return 1
  fi
  if ! printf '%s\n%s\n%s\n' "$count" "$episode" "$alerted" > "$tmp" || ! mv -f -- "$tmp" "$state_file"; then
    rm -f -- "$tmp"
    status=1
  fi
  flock -u "$lock_fd"
  exec {lock_fd}>&-
  return "$status"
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

teammate_claim_filter_needs_triage() {
  (($# == 2)) || return 2
  local snapshot status=0
  if snapshot="$(teammate_claim_filter_live "$1" "$2")"; then
    needs_triage_snapshot_health "$2" 0 || echo 'issue-pipeline: could not reset triage snapshot failure state' >&2
    printf '%s\n' "$snapshot"
  else
    status=$?
    needs_triage_snapshot_health "$2" 1 || echo 'issue-pipeline: could not record triage snapshot failure state' >&2
    return "$status"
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
