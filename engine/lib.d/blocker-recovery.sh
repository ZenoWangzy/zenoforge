blocker_root_graph_json_valid() {
  jq -e 'type == "array" and all(.[]; type == "object" and (.number | type) == "number")' >/dev/null 2>&1
}

blocker_root_sweep_graph_cache_load() {
  local cursor_file="$1" cache_file="$2" repo="$3" cache_json cache_graph cache_started_at now_epoch probe_since probe_total
  [ ! -e "$cursor_file" ] && [ -r "$cache_file" ] || return 1
  cache_json="$(cat "$cache_file" 2>/dev/null || true)"
  jq -e 'type == "object" and (.sweep_started_at | type == "number" and . == floor and . > 0)
    and (.graph | type == "array")' <<< "$cache_json" >/dev/null 2>&1 || return 1
  cache_started_at="$(jq -r '.sweep_started_at' <<< "$cache_json")"
  [[ "$cache_started_at" =~ ^[0-9]+$ ]] || return 1
  now_epoch="$(date +%s)" || return 1
  (( now_epoch >= cache_started_at && now_epoch - cache_started_at < 3600 )) || return 1
  cache_graph="$(jq -c '.graph' <<< "$cache_json")" || return 1
  blocker_root_graph_json_valid <<< "$cache_graph" || return 1
  probe_since="$(date -u -d "@$((cache_started_at - 120))" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || true)"
  [ -n "$probe_since" ] || return 1
  probe_total="$(gh api search/issues -f q="repo:$repo is:issue updated:>=$probe_since" -F per_page=1 --jq .total_count 2>/dev/null)" \
    || return 1
  [[ "$probe_total" =~ ^0$ ]] || return 1
  OPEN_ISSUE_BLOCKER_GRAPH_JSON="$cache_graph"
  OPEN_ISSUE_BLOCKER_GRAPH_STATUS=available
  BLOCKING_ROOT_GRAPH_CHANGED=0
}

blocker_root_sweep_graph_cache_invalidate() {
  printf '{}\n' > "$1"
}

blocker_root_sweep_graph_cache_store() {
  local cache_file="$1" sweep_started_at="$2"
  jq -c --argjson sweep_started_at "$sweep_started_at" \
    '{sweep_started_at:$sweep_started_at,graph:.}' > "$cache_file"
}

blocker_root_sweep_cache_invalidation_failed() {
  local cursor_file="$1" cursor="$2"
  echo "sweep_blocking_issue_roots: blocker-root graph cache invalidation failed" >&2
  [ -e "$cursor_file" ] && return 0
  if ! printf '%s\n' "$cursor" > "$cursor_file"; then
    echo "sweep_blocking_issue_roots: pending cursor write failed" >&2
    return 1
  fi
}

blocker_root_sweep_cache_finish() {
  local cache_file="$1" cursor_file="$2" sweep_started_at="$3" graph_json="$4" sweep_failed="$5"
  [ "$sweep_failed" = 0 ] || return 0
  if blocker_root_sweep_graph_cache_store "$cache_file" "$sweep_started_at" <<< "$graph_json"; then
    rm -f "$cursor_file"
  else
    echo "sweep_blocking_issue_roots: blocker-root graph cache write failed" >&2
  fi
  return 0
}

blocker_close_not_planned() {
  local n="$1" reason="$2"
  guarded_issue_comment "$n" "$BOT_DISCLAIMER
这项工作已按不计划实施处理。原因：$reason" \
    || { blocker_root_fail "close-not-planned comment failed for #$n"; return 1; }
  guarded_write gh issue close "$n" --repo "$REPO" \
    || { blocker_root_fail "close-not-planned issue close failed for #$n"; return 1; }
  issue_transition "$n" wontfix close-not-planned '.closed_by_pipeline = true | .run.conclusion.owner = "closed"' \
    || { blocker_root_fail "close-not-planned transition failed for #$n"; return 1; }
}

blocker_repeat_escalation() {
  local n="$1" state="$2" episode="$3" dependents_json="$4" grace="$5"
  local inbox="$AGENT_HOME/supervisor-inbox" escalated_episode escalated_at state_changed_at blockers escalated_epoch now_epoch reason reason_json episode_json escalated_at_json changed_at_json children_json latest_state appended=0
  [[ "$grace" =~ ^[0-9]+$ ]] || { blocker_root_fail "invalid concluded escalation grace for #$n"; return 1; }
  grace=$((10#$grace))
  escalated_episode="$(jq -r '.concluded_blocker_recovery.escalated_episode // empty' <<< "$state")"
  escalated_at="$(jq -r '.concluded_blocker_recovery.supervisor_escalated_at // empty' <<< "$state")"
  state_changed_at="$(jq -r '.state_changed_at // empty' <<< "$state")"
  if [ "$escalated_episode" != "$episode" ] || [ -z "$escalated_at" ] \
    || [[ -n "$state_changed_at" && "$state_changed_at" > "$escalated_at" ]]; then
    if [ "$escalated_episode" != "$episode" ] && ! grep -Fq "concluded-blocker-recovery issue=#$n " "$inbox" 2>/dev/null; then
      blockers="$(jq -r 'map(tostring) | join(",")' <<< "$dependents_json")" \
        || { blocker_root_fail "dependents extraction failed for #$n escalation"; return 1; }
      supervisor_inbox_append concluded-blocker-recovery \
        "issue=#$n episode=$episode reason=repeat-after-recut blockers=$blockers" \
        || { blocker_root_fail "repeat-conclusion escalation inbox append failed for #$n"; return 1; }
      appended=1
    fi
    state_merge "$n" ".concluded_blocker_recovery.supervisor_escalated_at = (now | todate) | .concluded_blocker_recovery.escalated_episode = $(jq -cn --arg episode "$episode" '$episode')" \
      || { blocker_root_fail "repeat-conclusion escalation write failed for #$n"; return 1; }
    if (( appended )); then
      echo "issue-pipeline: blocker-root issue=#$n class=repeat action=supervisor-escalation blockers=$blockers" >&2
      BLOCKING_ROOT_GRAPH_CHANGED=1
    fi
    return 0
  fi
  escalated_epoch="$(agent_epoch "$escalated_at" 2>/dev/null)" \
    || { blocker_root_fail "invalid concluded escalation time for #$n"; return 1; }
  now_epoch="$(date +%s)" || { blocker_root_fail "could not read current time for #$n"; return 1; }
  (( now_epoch - escalated_epoch >= grace )) || return 0
  [ "$(jq -r '.state // empty' <<< "$state")" = concluded ] || return 0
  reason="repeated conclusion after recut, no change in $((grace / 3600)) h"
  reason_json="$(jq -cn --rawfile reason <(printf '%s' "$reason") '$reason')" || return 1
  episode_json="$(jq -cn --arg episode "$episode" '$episode')" || return 1
  escalated_at_json="$(jq -cn --arg at "$escalated_at" '$at')" || return 1
  changed_at_json="$(jq -cn --arg at "$state_changed_at" '$at')" || return 1
  children_json="$(jq -c '.recut_children // []' <<< "$state")" || return 1
  state_merge "$n" "if .state == \"concluded\" and (.run.concluded_at // \"unknown\") == $episode_json and .concluded_blocker_recovery.supervisor_escalated_at == $escalated_at_json and (.state_changed_at // \"\") == $changed_at_json and (.recut_children // []) == $children_json then .run.conclusion.route = \"close-not-planned\" | .run.conclusion.reason = $reason_json else . end" \
    || { blocker_root_fail "repeat-conclusion close route write failed for #$n"; return 1; }
  latest_state="$(state_read "$n")" || { blocker_root_fail "repeat-conclusion state read failed for #$n"; return 1; }
  jq -e --arg episode "$episode" --arg at "$escalated_at" --arg changed "$state_changed_at" --rawfile reason <(printf '%s' "$reason") --argjson children "$children_json" '
    .state == "concluded" and (.run.concluded_at // "unknown") == $episode
    and .concluded_blocker_recovery.supervisor_escalated_at == $at and (.state_changed_at // "") == $changed
    and (.recut_children // []) == $children and .run.conclusion.route == "close-not-planned" and .run.conclusion.reason == $reason
  ' <<< "$latest_state" >/dev/null || return 0
  blocker_close_not_planned "$n" "$reason"
}
