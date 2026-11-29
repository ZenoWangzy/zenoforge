hold_comment_review_issue() {
  local n="$1" issue comments hold hold_id hold_body hold_at last_at now_epoch last_epoch marker result condition ref ref_state clearing pause_file repo_name review_status
  issue="$(gh api "repos/$REPO/issues/$n")" || return 1
  jq -e '.state == "open" and (.pull_request | not)' <<< "$issue" >/dev/null || return 0
  comments="$(gh api --paginate --slurp "repos/$REPO/issues/$n/comments?per_page=100" | jq -ce 'flatten')" || return 1
  hold="$(jq -ce '[.[] | select((.body // "") | test("(?i)(^|\\n)[ \\t]*(hold[ \\t]*:|triage[ \\t]*:[ \\t]*hold([. :]|$))"))] | last // empty' <<< "$comments")" || return 0
  hold_id="$(jq -r '.id // empty' <<< "$hold")"
  hold_at="$(jq -r '.created_at // empty' <<< "$hold")"
  [[ "$hold_id" =~ ^[1-9][0-9]*$ ]] || return 1
  now_epoch="$(date -u +%s)" || return 1
  last_at="$(jq -r --arg since "$hold_at" '
    [.[] | select((.created_at // "") > $since and ((.body // "") | test("(?i)(^|\\n)[ \\t]*hold re-check[ :]") )) | .created_at] | last // $since
  ' <<< "$comments")" || return 1
  last_epoch="$(agent_epoch -u "$last_at" 2>/dev/null)" || return 1
  if (( now_epoch - last_epoch >= 86400 )); then
    mkdir -p "$AGENT_HOME/logs" || return 1
    marker="HOLD-RECHECK-OVERDUE issue=#$n hold=$hold_id"
    if ! grep -Fq "$marker last_recheck=$last_at" "$AGENT_HOME/logs/head-watch.alerts" 2>/dev/null; then
      printf '%s %s last_recheck=%s\n' "$(date -u +%FT%TZ)" "$marker" "$last_at" >> "$AGENT_HOME/logs/head-watch.alerts" || return 1
    fi
    supervisor_inbox_append_once "hold-recheck-overdue:$n:$hold_id" \
      "hold-recheck issue=#$n hold=$hold_id status=overdue: re-check the named condition and post a dated result starting 'Hold re-check:' on the issue" || return 1
  fi
  hold_body="$(jq -r '.body // ""' <<< "$hold")"
  result=""; condition=""
  pause_file="${AUTOPILOT_PAUSE_FILE:-}"
  repo_name="${REPO##*/}"
  if [[ -n "$repo_name" && "${hold_body,,}" == *"${repo_name,,}"* ]]; then pause_file="${PAUSE_FILE:-}"; fi
  if [[ "${hold_body,,}" == *factory* && "${hold_body,,}" =~ (paus|resum) ]] \
    && [[ -n "$pause_file" && -d "${pause_file%/*}" && -r "${pause_file%/*}" && ! -e "$pause_file" && ! -L "$pause_file" ]]; then
    condition=factory-resumed
    result='the factory is no longer paused'
  elif [[ "${hold_body,,}" =~ (until|blocked\ by|waiting\ for|waiting\ on)[[:space:]]+\#([1-9][0-9]*)[[:space:]]+(is[[:space:]]+)?(closed|merged) ]]; then
    ref="${BASH_REMATCH[2]}"; ref_state="${BASH_REMATCH[4]}"
    if [ "$ref_state" = merged ]; then
      issue="$(gh api "repos/$REPO/pulls/$ref")" || return 1
      jq -e '.merged_at != null' <<< "$issue" >/dev/null || return 0
    else
      issue="$(gh api "repos/$REPO/issues/$ref")" || return 1
      jq -e '.state == "closed"' <<< "$issue" >/dev/null || return 0
    fi
    condition="issue-$ref-$ref_state"
    result="#$ref is $ref_state"
  else
    clearing="$(jq -c --arg since "$hold_at" '[.[] | select((.created_at // "") > $since and ((.body // "") | test("(?i)(^|\\n)[ \\t]*hold-cleared:")))] | last // empty' <<< "$comments")" || return 1
    if [ -n "$clearing" ]; then
      condition="comment-$(jq -r '.id' <<< "$clearing")"
      result="a later clearing comment says: $(jq -r '.body | capture("(?i)(^|\\n)[ \\t]*hold-cleared:[ \\t]*(?<text>[^\\n]*)") | .text[0:500]' <<< "$clearing" | tr '\r\n' '  ')"
    fi
  fi
  [ -n "$condition" ] || return 0
  marker="Hold evidence: $hold_id:$condition"
  if jq -e --arg marker "$marker" 'any(.[]; (.body // "") | contains($marker))' <<< "$comments" >/dev/null; then return 0; fi
  review_status=cleared
  [[ "$condition" != comment-* ]] || review_status=reported
  supervisor_inbox_append_once "hold-recheck-cleared:$n:$hold_id:$condition" \
    "hold-recheck issue=#$n hold=$hold_id status=$review_status-$condition: $result; re-check remaining work and post a dated result starting 'Hold re-check:'" || return 1
  guarded_issue_comment "$n" "$BOT_DISCLAIMER
Hold re-check $(date -u +%F): $result. The remaining work needs review.
$marker"
}

hold_comment_review_sweep() {
  local issues n failed=0
  issues="$(gh search issues HOLD --repo "$REPO" --state open --match comments --limit 1000 --json number)" || return 1
  while IFS= read -r n; do
    [[ "$n" =~ ^[1-9][0-9]*$ ]] || continue
    gh_tick_attempt_timeout_sec >/dev/null 2>&1 || break
    if ! coord_with_ticket "issue-$n" -- hold_comment_review_issue "$n"; then
      echo "hold_comment_review_sweep: could not re-check #$n; retrying next tick" >&2
      failed=1
    fi
  done < <(jq -r '.[].number' <<< "$issues" | shuf)
  return "$failed"
}
