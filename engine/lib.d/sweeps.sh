source "$(dirname -- "${BASH_SOURCE[0]}")/bot-comment-markers.sh"
source "$(dirname -- "${BASH_SOURCE[0]}")/issue-close-policy.sh"

# Batch per-label reads and refresh within the existing GH call timeout. This
# caps staleness at one live-read bound; our own issue edits invalidate cache.
issue_label_cache_invalidate() {
  ISSUE_LABEL_SNAPSHOT_STATE=()
  ISSUE_LABEL_SNAPSHOT_IDS=()
  ISSUE_LABEL_SNAPSHOT_AT=()
  ISSUE_LABEL_VIEW_STATE=()
  ISSUE_LABEL_VIEW_LABELS=()
  ISSUE_LABEL_VIEW_AT=()
  ISSUE_LABEL_VIEW_ERROR=()
}


issue_label_snapshot_load() {
  local label="$1" ids issue count=0 age
  local ttl="${GH_CALL_TIMEOUT_SEC:-60}"
  if [ -n "${ISSUE_LABEL_SNAPSHOT_STATE[$label]:-}" ]; then
    age=$((SECONDS - ${ISSUE_LABEL_SNAPSHOT_AT[$label]:-0}))
    [ "$age" -lt "$ttl" ] && return 0
  fi

  ISSUE_LABEL_BULK_QUERY_COUNT=$((ISSUE_LABEL_BULK_QUERY_COUNT + 1))
  if ! ids="$(gh issue list --repo "$REPO" --state all --label "$label" --limit 1000 --json number -q '.[].number' 2>&1)"; then
    ISSUE_LABEL_SNAPSHOT_STATE[$label]=unavailable
    ISSUE_LABEL_SNAPSHOT_IDS[$label]=""
    ISSUE_LABEL_SNAPSHOT_AT[$label]="$SECONDS"
    return 0
  fi

  ISSUE_LABEL_SNAPSHOT_IDS[$label]=""
  while IFS= read -r issue; do
    [[ "$issue" =~ ^[0-9]+$ ]] || continue
    ISSUE_LABEL_SNAPSHOT_IDS[$label]+="${issue}"$'\n'
    count=$((count + 1))
  done <<< "$ids"
  ISSUE_LABEL_SNAPSHOT_STATE[$label]=complete
  [ "$count" -ge 1000 ] && ISSUE_LABEL_SNAPSHOT_STATE[$label]=truncated
  ISSUE_LABEL_SNAPSHOT_AT[$label]="$SECONDS"
}


issue_label_read_live() {
  local issue="$1" age ttl="${GH_CALL_TIMEOUT_SEC:-60}" labels
  if [ -n "${ISSUE_LABEL_VIEW_STATE[$issue]:-}" ]; then
    age=$((SECONDS - ${ISSUE_LABEL_VIEW_AT[$issue]:-0}))
    if [ "$age" -lt "$ttl" ]; then
      [ "${ISSUE_LABEL_VIEW_STATE[$issue]}" = loaded ]
      return $?
    fi
  fi

  ISSUE_LABEL_POINT_QUERY_COUNT=$((ISSUE_LABEL_POINT_QUERY_COUNT + 1))
  if ! labels="$(gh issue view "$issue" --repo "$REPO" --json labels -q '.labels[].name' 2>&1)"; then
    ISSUE_LABEL_VIEW_STATE[$issue]=failed
    ISSUE_LABEL_VIEW_ERROR[$issue]="$labels"
    ISSUE_LABEL_VIEW_LABELS[$issue]=""
    ISSUE_LABEL_VIEW_AT[$issue]="$SECONDS"
    return 1
  fi
  ISSUE_LABEL_VIEW_STATE[$issue]=loaded
  ISSUE_LABEL_VIEW_ERROR[$issue]=""
  ISSUE_LABEL_VIEW_LABELS[$issue]="$labels"
  ISSUE_LABEL_VIEW_AT[$issue]="$SECONDS"
  return 0
}


outcomes_closed_state_reconciliation_snapshot() { # home repo recent-closed-json cutoff → recent plus older local ready-for-agent closes
  local home="$1" repo="$2" recent_json="$3" cutoff_iso="$4" ready_ids="" ready_ids_json ready_json row issue state_file local_state state_dir
  local OUTCOMES_GH_TIMEOUT_SECONDS=10
  state_dir="$(zf_issue_state_dir "$home/state" "$repo")" || return 1
  jq -e 'type == "array" and all(.[]; (.number | type) == "number" and (.labels | type) == "array")' \
    <<< "$recent_json" >/dev/null 2>&1 || return 1
  ready_json="$(main_gh issue list --repo "$repo" --state closed --label ready-for-agent --limit 1000 \
    --json number,state,stateReason,closedAt,labels)" || return 1
  jq -e 'type == "array" and all(.[];
    (.number | type) == "number" and
    (.labels | type) == "array" and
    ((.closedAt == null) or (.closedAt | type == "string")) and
    ((.stateReason == null) or (.stateReason | type == "string")))' \
    <<< "$ready_json" >/dev/null 2>&1 || return 1
  while IFS= read -r row; do
    issue="$(jq -r '.number' <<< "$row")" || return 1
    state_file="$state_dir/$issue.json"
    [[ -f "$state_file" ]] || continue
    local_state="$(jq -er --arg cutoff "$cutoff_iso" '
      if type != "object" then error("invalid issue state")
      elif .state == "ready-for-agent" and ((.state_changed_at // "") | tostring) <= $cutoff then "ready"
      else "other" end
    ' "$state_file" 2>/dev/null)" || return 1
    [[ "$local_state" == ready ]] && ready_ids+="$issue"$'\n'
  done < <(jq -c '.[]' <<< "$ready_json")
  ready_ids_json="$(jq -Rn '[inputs | select(test("^[1-9][0-9]*$")) | tonumber]' <<< "$ready_ids")" || return 1
  # Row 975: 1000 closed issues as one --argjson passed the kernel's per-argument limit ("Argument list too long").
  jq -cn --slurpfile recent <(printf '%s' "$recent_json") --argjson ids "$ready_ids_json" --slurpfile stale <(printf '%s' "$ready_json") '
    ($recent[0] + [$stale[0][] | select(.number as $n | $ids | index($n))])
    | group_by(.number) | map(last)
  '
}


# GitHub UI and PR auto-closes do not pass through conclude_run. Repair only
# tracked tickets from the closed-issue snapshot, through the shared transition.
outcomes_reconcile_closed_states() {
  local home="$1" closed_json="$2" row issue issue_json state_file dry_run="${OUTCOMES_RECONCILE_DRY_RUN:-0}" failure=0 state_dir
  local mode="${3:-reconcile}" state metadata hold_present held=0
  local -a pending=()
  state_dir="$(zf_issue_state_dir "$home/state")" || return 1
  [[ "$mode" == reconcile || "$mode" == observe ]] || return 1
  [[ "$dry_run" == 0 || "$dry_run" == 1 ]] || return 1
  jq -e 'type == "array" and all(.[];
    (.number | type) == "number" and (.labels | type) == "array" and
    ((.closedAt == null) or (.closedAt | type == "string")) and
    ((.stateReason == null) or (.stateReason | type == "string")))' \
    <<< "$closed_json" >/dev/null 2>&1 || return 1
  [[ "$mode" == observe || "$dry_run" != 1 ]] || return 0
  while IFS= read -r row; do
    issue="$(jq -r '.number' <<< "$row")" || return 1
    [[ "$issue" =~ ^[1-9][0-9]*$ ]] || return 1
    state_file="$state_dir/$issue.json"
    [ -f "$state_file" ] || continue
    if [[ "$mode" == observe ]]; then
      # Preserve the complete local lifecycle/hold record. Report drift rather
      # than publishing a terminal state whose protected hold was not released.
      metadata="$(jq -er 'select(type == "object" and (.state | type == "string" and length > 0))
        | [.state, (.hold != null)] | @tsv' "$state_file")" || return 1
      IFS=$'\t' read -r state hold_present <<< "$metadata"
      if [[ "$hold_present" == true ]]; then held=$((held + 1)); fi
      case "$state" in
        concluded|duplicate|wontfix|released|closed) [[ "$hold_present" == true ]] || continue ;;
      esac
      pending+=("#$issue")
      continue
    fi
    issue_json="$(jq -c '. + {state:"CLOSED"}' <<< "$row")" || return 1
    if ! coord_with_ticket "issue-$issue" -- issue_reconcile_closed_state "$issue" "$issue_json"; then
      echo "outcomes_reconcile_closed_states: could not reconcile closed issue #$issue" >&2
      failure=1
    fi
  done < <(jq -c '.[]' <<< "$closed_json")
  if [[ "$mode" == observe ]]; then
    local issues=none
    if ((${#pending[@]})); then issues="$(IFS=,; printf '%s' "${pending[*]}")"; fi
    printf 'pending=%s issues=%s held=%s' "${#pending[@]}" "$issues" "$held"
  fi
  return "$failure"
}


# cached_issue_has_label <issue> <label> -- 0 present, 1 absent, 2 unknown.
# Exactly-full batches may be truncated, so absent IDs fall back to a point read.
cached_issue_has_label() {
  local issue="$1" label="$2" state ids
  issue_label_snapshot_load "$label"
  state="${ISSUE_LABEL_SNAPSHOT_STATE[$label]}"
  ids="${ISSUE_LABEL_SNAPSHOT_IDS[$label]:-}"
  case $'\n'"$ids" in
    *$'\n'"$issue"$'\n'*) return 0 ;;
  esac
  [ "$state" = complete ] && return 1

  if ! issue_label_read_live "$issue"; then
    return 2
  fi
  grep -Fqx -- "$label" <<< "${ISSUE_LABEL_VIEW_LABELS[$issue]:-}"
}


# issue_label_snapshot_forget <issue> <label> -- drop a stale snapshot hit once a
# live read of the issue showed the label gone.
issue_label_snapshot_forget() {
  local ids=$'\n'"${ISSUE_LABEL_SNAPSHOT_IDS[$2]:-}"
  ids="${ids//$'\n'$1$'\n'/$'\n'}"
  ISSUE_LABEL_SNAPSHOT_IDS[$2]="${ids#$'\n'}"
}


# has_label <n> <label> -- 0 if #n confirmed carries <label>, 1 if gh
# confirmed it does NOT, 2 if the read itself failed and presence could
# not be determined. 2026-09-16 fix (same root cause as is_on_hold()
# above, different shape): the old `gh ... 2>/dev/null | grep -qx` pipe
# collapsed "confirmed absent" and "gh failed" into the identical exit
# code 1. Unlike is_on_hold(), has_label()'s callers use it in BOTH
# directions -- issue-pipeline.sh's `has_label ... && continue` gates want
# presence to BLOCK the action, run-recut.sh's `has_label needs-recut ||`
# wants presence to be REQUIRED to proceed -- so a single boolean cannot
# fail closed for both directions at once. This returns the third state
# explicitly (exit 2) instead of collapsing it into 1; every caller must
# check for it and refuse rather than treat a non-zero exit as "confirmed
# absent" (run-recut.sh's `||` already refuses on ANY non-zero, so it
# needed no call-site change; issue-pipeline.sh's `&&`-style gates did --
# see their own comments).
has_label() {
  local status
  if cached_issue_has_label "$1" "$2"; then
    return 0
  else
    status=$?
  fi
  [ "$status" -eq 1 ] && return 1
  echo "has_label: gh issue view failed for #$1 while checking for label \"$2\" -- cannot confirm, returning unknown (not \"absent\")" >&2
  return 2
}


sweep_unchecked_acceptance_lines() {
  jq -r '
    (.body // "") | split("\n")
    | reduce .[] as $line ({active:false,items:[]};
        if ($line | test("^#{1,6}[[:space:]]+acceptance([[:space:]:-].*)?$"; "i")) then .active = true
        elif ($line | test("^#{1,6}[[:space:]]+")) then .active = false
        elif .active and ($line | test("^[[:space:]]*[-*+][[:space:]]+\\[[[:space:]]\\]")) then .items += [$line]
        else . end)
    | .items[]
  ' <<< "$1"
}

sweep_incomplete_closure_stop() {
  if [[ "$1" == 'GitHub API returned 403/429' ]]; then
    SWEEP_INCOMPLETE_CLOSURE_STOP=1
    if [[ "$SWEEP_INCOMPLETE_CLOSURE_API_STOP" != 1 ]]; then
      SWEEP_INCOMPLETE_CLOSURE_API_STOP=1
      SWEEP_INCOMPLETE_CLOSURE_STOP_REASON="$1"
      echo "sweep_incomplete_closed_issues: $SWEEP_INCOMPLETE_CLOSURE_STOP_REASON; stopping this tick" >&2
    fi
  elif [[ "$SWEEP_INCOMPLETE_CLOSURE_STOP" != 1 ]]; then
    SWEEP_INCOMPLETE_CLOSURE_STOP=1
    SWEEP_INCOMPLETE_CLOSURE_STOP_REASON="$1"
    echo "sweep_incomplete_closed_issues: $SWEEP_INCOMPLETE_CLOSURE_STOP_REASON; stopping this tick" >&2
  fi
}

sweep_incomplete_closure_should_stop() {
  [[ "$SWEEP_INCOMPLETE_CLOSURE_STOP" == 1 ]]
}

sweep_incomplete_closure_list_query() {
  local search="$1" result_limit="$2" output status
  SWEEP_INCOMPLETE_CLOSURE_QUERY_RESULT=''
  if (( SWEEP_INCOMPLETE_CLOSURE_QUERY_COUNT >= SWEEP_INCOMPLETE_CLOSURE_MAX_QUERIES )); then
    sweep_incomplete_closure_stop "query limit $SWEEP_INCOMPLETE_CLOSURE_MAX_QUERIES reached"
    return 0
  fi
  SWEEP_INCOMPLETE_CLOSURE_QUERY_COUNT=$((SWEEP_INCOMPLETE_CLOSURE_QUERY_COUNT + 1))
  if output="$(gh issue list --repo "$REPO" --state closed --search "$search" --limit "$result_limit" --json number,body,comments,closedAt,stateReason 2>&1)"; then
    SWEEP_INCOMPLETE_CLOSURE_QUERY_RESULT="$output"
    return 0
  else
    status=$?
  fi
  if [[ "$output" =~ (^|[^0-9])(403|429)([^0-9]|$) ]] || [[ "${output,,}" == *"rate limit"* ]]; then
    sweep_incomplete_closure_stop 'GitHub API returned 403/429'
    return 0
  fi
  return "$status"
}

sweep_incomplete_closure_cursor_save() {
  local day="$1" level="$2" hour="$3" minute="$4" second="$5" cursor_file="$AGENT_HOME/state/incomplete-closure-window" tmp
  mkdir -p "$AGENT_HOME/state" || return 1
  tmp="$(mktemp "$AGENT_HOME/state/incomplete-closure-window.XXXXXX")" || return 1
  if ! printf '%s %s %s %s %s\n' "$day" "$level" "$hour" "$minute" "$second" > "$tmp"; then
    rm -- "$tmp"
    return 1
  fi
  if ! mv -- "$tmp" "$cursor_file"; then
    rm -- "$tmp"
    return 1
  fi
}

sweep_incomplete_closure_cursor_clear() {
  local cursor_file="$AGENT_HOME/state/incomplete-closure-window"
  [[ -e "$cursor_file" ]] || return 0
  rm -- "$cursor_file"
}

sweep_incomplete_closure_cursor_load() {
  local since="$1" today="$2" cursor_file="$AGENT_HOME/state/incomplete-closure-window" day level hour minute second
  SWEEP_INCOMPLETE_CLOSURE_RESUME_PENDING=0
  SWEEP_INCOMPLETE_CLOSURE_RESUME_DAY="$since"
  SWEEP_INCOMPLETE_CLOSURE_RESUME_LEVEL=day
  SWEEP_INCOMPLETE_CLOSURE_RESUME_HOUR=0
  SWEEP_INCOMPLETE_CLOSURE_RESUME_MINUTE=0
  SWEEP_INCOMPLETE_CLOSURE_RESUME_SECOND=0
  [[ -r "$cursor_file" ]] || return 0
  IFS=' ' read -r day level hour minute second < "$cursor_file" || return 0
  [[ "$day" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || return 0
  [[ "$day" < "$since" || "$day" > "$today" ]] && return 0
  [[ "$hour" =~ ^[0-9]{1,2}$ && "$minute" =~ ^[0-9]{1,2}$ && "$second" =~ ^[0-9]{1,2}$ ]] || return 0
  hour=$((10#$hour))
  minute=$((10#$minute))
  second=$((10#$second))
  (( hour < 24 && minute < 60 && second < 60 )) || return 0
  case "$level" in day|hour|minute|second) ;; *) return 0 ;; esac
  SWEEP_INCOMPLETE_CLOSURE_RESUME_DAY="$day"
  SWEEP_INCOMPLETE_CLOSURE_RESUME_LEVEL="$level"
  SWEEP_INCOMPLETE_CLOSURE_RESUME_HOUR="$hour"
  SWEEP_INCOMPLETE_CLOSURE_RESUME_MINUTE="$minute"
  SWEEP_INCOMPLETE_CLOSURE_RESUME_SECOND="$second"
  SWEEP_INCOMPLETE_CLOSURE_RESUME_PENDING=1
}

sweep_incomplete_closure_cursor_advance() {
  local level="$1" day="$2" hour="$3" minute="$4" second="$5" next_day
  case "$level" in
    day)
      next_day="$(date -u -d "$day + 1 day" +%Y-%m-%d)" || return 1
      sweep_incomplete_closure_cursor_save "$next_day" day 0 0 0
      ;;
    hour)
      if (( hour < 23 )); then
        sweep_incomplete_closure_cursor_save "$day" hour "$((hour + 1))" 0 0
      else
        next_day="$(date -u -d "$day + 1 day" +%Y-%m-%d)" || return 1
        sweep_incomplete_closure_cursor_save "$next_day" day 0 0 0
      fi
      ;;
    minute)
      if (( minute < 59 )); then
        sweep_incomplete_closure_cursor_save "$day" minute "$hour" "$((minute + 1))" 0
      elif (( hour < 23 )); then
        sweep_incomplete_closure_cursor_save "$day" hour "$((hour + 1))" 0 0
      else
        next_day="$(date -u -d "$day + 1 day" +%Y-%m-%d)" || return 1
        sweep_incomplete_closure_cursor_save "$next_day" day 0 0 0
      fi
      ;;
    second)
      if (( second < 59 )); then
        sweep_incomplete_closure_cursor_save "$day" second "$hour" "$minute" "$((second + 1))"
      elif (( minute < 59 )); then
        sweep_incomplete_closure_cursor_save "$day" minute "$hour" "$((minute + 1))" 0
      elif (( hour < 23 )); then
        sweep_incomplete_closure_cursor_save "$day" hour "$((hour + 1))" 0 0
      else
        next_day="$(date -u -d "$day + 1 day" +%Y-%m-%d)" || return 1
        sweep_incomplete_closure_cursor_save "$next_day" day 0 0 0
      fi
      ;;
    *) return 1 ;;
  esac
}

sweep_incomplete_closed_issue_was_reopened() {
  local number="$1" event_dir="$AGENT_HOME/logs/incomplete-closure-reopens" file
  for file in "$event_dir"/*.jsonl; do
    [[ -f "$file" ]] || continue
    if jq -se --argjson number "$number" 'any(.[]; .number == $number)' "$file" >/dev/null 2>&1; then
      return 0
    fi
  done
  return 1
}

sweep_incomplete_closure_decide() {
  local issue_json="$1" n reason closed_at closed_epoch body last_comment marker followup_status
  SWEEP_INCOMPLETE_CLOSURE_NEEDS_REOPEN=0
  SWEEP_INCOMPLETE_CLOSURE_UNCHECKED=''
  SWEEP_INCOMPLETE_CLOSURE_HANDOFF=''
  n="$(jq -r '.number' <<< "$issue_json")" || return 1
  reason="$(jq -r '.stateReason // empty' <<< "$issue_json")" || return 1
  [[ -z "$reason" || "$reason" == COMPLETED ]] || return 0
  closed_at="$(jq -r '.closedAt' <<< "$issue_json")" || return 1
  closed_epoch="$(date -u -d "$closed_at" +%s 2>/dev/null)" || return 1
  (( closed_epoch >= SWEEP_INCOMPLETE_CLOSURE_SINCE && closed_epoch <= SWEEP_INCOMPLETE_CLOSURE_NOW )) || return 0
  marker='<!-- zf-incomplete-closure-sweep -->'
  if jq -e --arg marker "$marker" 'any(.comments[]?; (.body // "") | contains($marker))' \
    <<< "$issue_json" >/dev/null 2>&1 || sweep_incomplete_closed_issue_was_reopened "$n"; then
    return 0
  fi
  body="$(jq -r '.body' <<< "$issue_json")" || return 1
  last_comment="$(jq -r '.comments[-1].body // ""' <<< "$issue_json")" || return 1
  SWEEP_INCOMPLETE_CLOSURE_UNCHECKED="$(sweep_unchecked_acceptance_lines "$issue_json")" || return 1
  SWEEP_INCOMPLETE_CLOSURE_HANDOFF="$(grep -Ei "$ISSUE_CLOSE_HANDOFF_PATTERN" <<< "$body"$'\n'"$last_comment" || true)"
  if [[ -z "$SWEEP_INCOMPLETE_CLOSURE_UNCHECKED" && -z "$SWEEP_INCOMPLETE_CLOSURE_HANDOFF" ]]; then
    return 0
  fi
  if [[ -n "$SWEEP_INCOMPLETE_CLOSURE_HANDOFF" ]]; then
    if issue_close_has_open_followup "$REPO" "$body" "$last_comment"; then
      return 0
    else
      followup_status=$?
    fi
    [[ "$SWEEP_INCOMPLETE_CLOSURE_STOP" == 1 ]] && return 0
    if (( followup_status != 1 )); then
      echo "sweep_incomplete_closed_issues: cannot confirm follow-up issue state for #$n" >&2
      return 1
    fi
  fi
  SWEEP_INCOMPLETE_CLOSURE_NEEDS_REOPEN=1
}

sweep_incomplete_closure_guarded_write() {
  local output status
  if output="$(guarded_write "$@" 2>&1)"; then
    [[ -z "$output" ]] || printf '%s\n' "$output" >&2
    return 0
  else
    status=$?
  fi
  if [[ "$output" =~ (^|[^0-9])(403|429)([^0-9]|$) ]] || [[ "${output,,}" == *"rate limit"* ]]; then
    sweep_incomplete_closure_stop 'GitHub API returned 403/429'
    return 0
  fi
  [[ -z "$output" ]] || printf '%s\n' "$output" >&2
  return "$status"
}

sweep_incomplete_closed_issue() {
  local issue_json="$1" n last_comment marker comment_body event_at event_day event_dir event_file event_line outbox_file=''
  n="$(jq -r '.number' <<< "$issue_json")" || return 1
  sweep_incomplete_closed_issue_was_reopened "$n" && return 0
  last_comment="$(jq -r '.comments[-1].body // ""' <<< "$issue_json")" || return 1
  marker='<!-- zf-incomplete-closure-sweep -->'
  if ! sweep_incomplete_closure_guarded_write gh issue reopen "$n" --repo "$REPO"; then
    return 1
  fi
  [[ "$SWEEP_INCOMPLETE_CLOSURE_API_STOP" == 1 ]] && return 0
  [[ "${AGENT_DRY_RUN:-0}" == 1 ]] && return 0
  SWEEP_INCOMPLETE_CLOSURE_REOPEN_COUNT=$((SWEEP_INCOMPLETE_CLOSURE_REOPEN_COUNT + 1))
  event_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)" || return 1
  event_day="${event_at%%T*}"
  event_dir="$AGENT_HOME/logs/incomplete-closure-reopens"
  event_file="$event_dir/$event_day.jsonl"
  mkdir -p "$event_dir" || return 1
  event_line="$(jq -cn --arg at "$event_at" --argjson number "$n" '{at:$at,number:$number}')" || return 1
  printf '%s\n' "$event_line" >> "$event_file" || return 1
  if ! jq -e --arg marker "$marker" 'any(.comments[]?; (.body // "") | contains($marker))' \
    <<< "$issue_json" >/dev/null 2>&1; then
    comment_body="$BOT_DISCLAIMER
This issue closed with unfinished work and no open follow-up, so the sweep reopened it.

Unchecked acceptance:
${SWEEP_INCOMPLETE_CLOSURE_UNCHECKED:-(none)}

Closing comment follow-up:
${SWEEP_INCOMPLETE_CLOSURE_HANDOFF:-(none)}

To complete this issue, change each finished criterion from \`- [ ]\` to \`- [x]\`, or add \`Follow-up: #<n>\` for an open issue carrying the remaining work.

$marker"
    sweep_incomplete_closure_comment_outbox_save "$n" "$comment_body" || return 1
    outbox_file="$(sweep_incomplete_closure_comment_outbox_path "$n")" || return 1
    sweep_incomplete_closure_send_comment "$n" "$comment_body" || return 1
  fi
  [[ "$SWEEP_INCOMPLETE_CLOSURE_API_STOP" == 1 ]] && return 0
  [[ -z "$outbox_file" || ! -e "$outbox_file" ]] || rm -- "$outbox_file" || return 1
  find "$event_dir" -maxdepth 1 -type f -name '????-??-??.jsonl' -mmin +12960 -delete || return 1
}

sweep_closed_issue_list_is_valid() {
  jq -e '
    type == "array" and all(.[];
      type == "object" and (.number | type == "number" and . > 0 and . == floor)
      and (.body | type == "string") and (.closedAt | type == "string")
      and ((.stateReason // null) == null or .stateReason == "COMPLETED" or .stateReason == "NOT_PLANNED" or .stateReason == "DUPLICATE")
      and (.comments | type == "array")
      and all(.comments[]; type == "object" and (.body | type == "string")))
  ' <<< "$1" >/dev/null 2>&1
}

sweep_incomplete_closure_pending_issues_load() {
  local pending_file="$AGENT_HOME/state/incomplete-closure-pending-issues.json"
  SWEEP_INCOMPLETE_CLOSURE_PENDING_ISSUES='[]'
  [[ -f "$pending_file" ]] || return 0
  SWEEP_INCOMPLETE_CLOSURE_PENDING_ISSUES="$(cat "$pending_file")" || return 1
  sweep_closed_issue_list_is_valid "$SWEEP_INCOMPLETE_CLOSURE_PENDING_ISSUES" || {
    echo 'sweep_incomplete_closed_issues: pending issue list has invalid shape' >&2
    return 1
  }
}

sweep_incomplete_closure_pending_issues_save() {
  local pending_file="$AGENT_HOME/state/incomplete-closure-pending-issues.json" tmp
  sweep_closed_issue_list_is_valid "$1" || return 1
  mkdir -p "$AGENT_HOME/state" || return 1
  tmp="$(mktemp "$pending_file.XXXXXX")" || return 1
  if ! printf '%s\n' "$1" > "$tmp"; then
    rm -- "$tmp"
    return 1
  fi
  if ! mv -- "$tmp" "$pending_file"; then
    rm -- "$tmp"
    return 1
  fi
}

sweep_incomplete_closure_pending_issues_clear() {
  local pending_file="$AGENT_HOME/state/incomplete-closure-pending-issues.json"
  [[ -e "$pending_file" ]] || return 0
  rm -- "$pending_file"
}

sweep_incomplete_closure_comment_outbox_path() {
  printf '%s/state/incomplete-closure-comment-outbox/%s.json\n' "$AGENT_HOME" "$1"
}

sweep_incomplete_closure_comment_outbox_save() {
  local number="$1" body="$2" outbox_dir="$AGENT_HOME/state/incomplete-closure-comment-outbox" outbox_file tmp body_file
  [[ "$number" =~ ^[1-9][0-9]*$ ]] || return 1
  mkdir -p "$outbox_dir" || return 1
  outbox_file="$(sweep_incomplete_closure_comment_outbox_path "$number")" || return 1
  body_file="$(jq_arg_file "$body")" || return 1
  tmp="$(mktemp "$outbox_dir/$number.XXXXXX")" || { rm -- "$body_file"; return 1; }
  if ! jq -cn --argjson number "$number" --rawfile body "$body_file" '{number:$number,body:$body}' > "$tmp"; then
    rm -- "$body_file" "$tmp"
    return 1
  fi
  if ! rm -- "$body_file"; then
    rm -- "$tmp"
    return 1
  fi
  if ! mv -- "$tmp" "$outbox_file"; then
    rm -- "$tmp"
    return 1
  fi
}

sweep_incomplete_closure_send_comment() {
  local number="$1" body="$2"
  sweep_incomplete_closure_guarded_write gh issue comment "$number" --repo "$REPO" --body "$body"
}

sweep_incomplete_closure_retry_pending_comments() {
  local outbox_dir="$AGENT_HOME/state/incomplete-closure-comment-outbox" file number body failure=0
  [[ -d "$outbox_dir" ]] || return 0
  for file in "$outbox_dir"/*.json; do
    [[ -f "$file" ]] || continue
    number="${file##*/}"
    number="${number%.json}"
    [[ "$number" =~ ^[1-9][0-9]*$ ]] || { failure=1; continue; }
    body="$(jq -er --argjson number "$number" 'select(type == "object" and .number == $number and (.body | type == "string")) | .body' "$file")" || {
      failure=1
      continue
    }
    if coord_with_ticket "issue-$number" -- sweep_incomplete_closure_send_comment "$number" "$body"; then
      [[ "$SWEEP_INCOMPLETE_CLOSURE_API_STOP" == 1 ]] && break
      rm -- "$file" || return 1
    else
      failure=1
    fi
    [[ "$SWEEP_INCOMPLETE_CLOSURE_API_STOP" == 1 ]] && break
  done
  return "$failure"
}

sweep_incomplete_closed_issues_impl() {
  local now_epoch since_epoch since_date today_date query_day daily_issues daily_count closed_issues count row n hour hour_start hour_end start_time end_time hourly_issues hourly_count minute minute_start minute_end minute_time minute_end_time minute_issues minute_count second second_start second_end second_time second_end_time second_issues second_count start_hour start_minute start_second failure=0 max_reopens max_queries row_index pending_day
  max_reopens="${ZF_INCOMPLETE_CLOSURE_MAX_REOPENS:-5}"
  max_queries="${ZF_INCOMPLETE_CLOSURE_MAX_QUERIES:-200}"
  [[ "$max_reopens" =~ ^[1-9][0-9]{0,5}$ ]] || { echo 'sweep_incomplete_closed_issues: invalid ZF_INCOMPLETE_CLOSURE_MAX_REOPENS' >&2; return 1; }
  [[ "$max_queries" =~ ^[1-9][0-9]{0,5}$ ]] || { echo 'sweep_incomplete_closed_issues: invalid ZF_INCOMPLETE_CLOSURE_MAX_QUERIES' >&2; return 1; }
  SWEEP_INCOMPLETE_CLOSURE_ACTIVE=1
  SWEEP_INCOMPLETE_CLOSURE_MAX_REOPENS="$max_reopens"
  SWEEP_INCOMPLETE_CLOSURE_MAX_QUERIES="$max_queries"
  SWEEP_INCOMPLETE_CLOSURE_QUERY_COUNT=0
  SWEEP_INCOMPLETE_CLOSURE_REOPEN_COUNT=0
  SWEEP_INCOMPLETE_CLOSURE_STOP=0
  SWEEP_INCOMPLETE_CLOSURE_API_STOP=0
  SWEEP_INCOMPLETE_CLOSURE_STOP_REASON=''
  if [[ -d "$AGENT_HOME/logs/incomplete-closure-reopens" ]]; then
    find "$AGENT_HOME/logs/incomplete-closure-reopens" -maxdepth 1 -type f -name '????-??-??.jsonl' -mmin +12960 -delete || return 1
  fi
  if [[ "${AGENT_DRY_RUN:-0}" != 1 ]] && ! sweep_incomplete_closure_retry_pending_comments; then
    failure=1
  fi
  [[ "$SWEEP_INCOMPLETE_CLOSURE_API_STOP" == 1 ]] && return "$failure"
  now_epoch="$(date +%s)" || return 1
  since_epoch=$((now_epoch - 7 * 24 * 60 * 60))
  since_date="$(date -u -d "@$since_epoch" +%Y-%m-%d)" || return 1
  today_date="$(date -u -d "@$now_epoch" +%Y-%m-%d)" || return 1
  SWEEP_INCOMPLETE_CLOSURE_SINCE="$since_epoch"
  SWEEP_INCOMPLETE_CLOSURE_NOW="$now_epoch"
  sweep_incomplete_closure_cursor_load "$since_date" "$today_date"
  sweep_incomplete_closure_pending_issues_load || return 1
  if [[ "$SWEEP_INCOMPLETE_CLOSURE_RESUME_PENDING" == 1 ]]; then
    closed_issues='[]'
    count=200
  else
    if ! sweep_incomplete_closure_list_query "closed:>=$since_date" 200; then
      echo 'sweep_incomplete_closed_issues: could not list recently closed issues' >&2
      return 1
    fi
    if sweep_incomplete_closure_should_stop; then return "$failure"; fi
    closed_issues="$SWEEP_INCOMPLETE_CLOSURE_QUERY_RESULT"
    sweep_closed_issue_list_is_valid "$closed_issues" || {
      echo 'sweep_incomplete_closed_issues: recently closed issue list has invalid shape' >&2
      return 1
    }
    closed_issues="$(printf '%s\n%s\n' "$SWEEP_INCOMPLETE_CLOSURE_PENDING_ISSUES" "$closed_issues" | jq -sc 'add | unique_by(.number)')" || return 1
    count="$(jq 'length' <<< "$closed_issues")" || return 1
  fi
  if (( count >= 200 )); then
    echo 'sweep_incomplete_closed_issues: splitting a saturated seven-day issue list by UTC close date' >&2
    if [[ "$SWEEP_INCOMPLETE_CLOSURE_RESUME_PENDING" == 1 ]]; then
      daily_issues="$SWEEP_INCOMPLETE_CLOSURE_PENDING_ISSUES"
    else
      daily_issues="$closed_issues"
    fi
    sweep_incomplete_closure_cursor_save \
      "$SWEEP_INCOMPLETE_CLOSURE_RESUME_DAY" "$SWEEP_INCOMPLETE_CLOSURE_RESUME_LEVEL" \
      "$SWEEP_INCOMPLETE_CLOSURE_RESUME_HOUR" "$SWEEP_INCOMPLETE_CLOSURE_RESUME_MINUTE" \
      "$SWEEP_INCOMPLETE_CLOSURE_RESUME_SECOND" || return 1
    query_day="$SWEEP_INCOMPLETE_CLOSURE_RESUME_DAY"
    while [[ "$query_day" < "$today_date" || "$query_day" == "$today_date" ]]; do
      if sweep_incomplete_closure_should_stop; then break; fi
      if [[ "$query_day" == "$SWEEP_INCOMPLETE_CLOSURE_RESUME_DAY" && "$SWEEP_INCOMPLETE_CLOSURE_RESUME_LEVEL" != day ]]; then
        daily_count=1000
      else
        if ! sweep_incomplete_closure_list_query "closed:$query_day" 1000; then
          echo "sweep_incomplete_closed_issues: could not list issues closed on $query_day" >&2
          return 1
        fi
        [[ -n "$SWEEP_INCOMPLETE_CLOSURE_QUERY_RESULT" ]] || continue
        closed_issues="$SWEEP_INCOMPLETE_CLOSURE_QUERY_RESULT"
        sweep_closed_issue_list_is_valid "$closed_issues" || {
          echo "sweep_incomplete_closed_issues: issue list for $query_day has invalid shape" >&2
          return 1
        }
        daily_issues="$(printf '%s\n%s\n' "$daily_issues" "$closed_issues" | jq -sc 'add | unique_by(.number)')" || return 1
        daily_count="$(jq 'length' <<< "$closed_issues")" || return 1
        if (( daily_count >= 1000 )); then
          start_hour=0
          if [[ "$query_day" == "$SWEEP_INCOMPLETE_CLOSURE_RESUME_DAY" && "$SWEEP_INCOMPLETE_CLOSURE_RESUME_LEVEL" != day ]]; then
            start_hour="$SWEEP_INCOMPLETE_CLOSURE_RESUME_HOUR"
          fi
          sweep_incomplete_closure_cursor_save "$query_day" hour "$start_hour" 0 0 || return 1
        else
          sweep_incomplete_closure_cursor_advance day "$query_day" 0 0 0 || return 1
        fi
      fi
      if (( daily_count >= 1000 )); then
        echo "sweep_incomplete_closed_issues: splitting saturated $query_day results by UTC hour" >&2
        start_hour=0
        if [[ "$query_day" == "$SWEEP_INCOMPLETE_CLOSURE_RESUME_DAY" && "$SWEEP_INCOMPLETE_CLOSURE_RESUME_LEVEL" != day ]]; then
          start_hour="$SWEEP_INCOMPLETE_CLOSURE_RESUME_HOUR"
        fi
        for ((hour = start_hour; hour < 24; hour++)); do
          if sweep_incomplete_closure_should_stop; then break; fi
          hour_start="$(date -u -d "$query_day $hour:00:00" +%s)" || return 1
          hour_end=$((hour_start + 3600))
          start_time="$(date -u -d "@$hour_start" +%Y-%m-%dT%H:%M:%SZ)" || return 1
          end_time="$(date -u -d "@$hour_end" +%Y-%m-%dT%H:%M:%SZ)" || return 1
          if [[ "$query_day" == "$SWEEP_INCOMPLETE_CLOSURE_RESUME_DAY" \
            && "$hour" == "$SWEEP_INCOMPLETE_CLOSURE_RESUME_HOUR" \
            && ( "$SWEEP_INCOMPLETE_CLOSURE_RESUME_LEVEL" == minute || "$SWEEP_INCOMPLETE_CLOSURE_RESUME_LEVEL" == second ) ]]; then
            hourly_count=1000
          else
            if ! sweep_incomplete_closure_list_query "closed:>=$start_time closed:<$end_time" 1000; then
              echo "sweep_incomplete_closed_issues: could not list issues closed between $start_time and $end_time" >&2
              return 1
            fi
            [[ -n "$SWEEP_INCOMPLETE_CLOSURE_QUERY_RESULT" ]] || continue
            hourly_issues="$SWEEP_INCOMPLETE_CLOSURE_QUERY_RESULT"
            sweep_closed_issue_list_is_valid "$hourly_issues" || {
              echo "sweep_incomplete_closed_issues: issue list for $start_time has invalid shape" >&2
              return 1
            }
            daily_issues="$(printf '%s\n%s\n' "$daily_issues" "$hourly_issues" | jq -sc 'add | unique_by(.number)')" || return 1
            hourly_count="$(jq 'length' <<< "$hourly_issues")" || return 1
            if (( hourly_count >= 1000 )); then
              start_minute=0
              if [[ "$query_day" == "$SWEEP_INCOMPLETE_CLOSURE_RESUME_DAY" \
                && "$hour" == "$SWEEP_INCOMPLETE_CLOSURE_RESUME_HOUR" \
                && "$SWEEP_INCOMPLETE_CLOSURE_RESUME_LEVEL" == second ]]; then
                start_minute="$SWEEP_INCOMPLETE_CLOSURE_RESUME_MINUTE"
              fi
              sweep_incomplete_closure_cursor_save "$query_day" minute "$hour" "$start_minute" 0 || return 1
            else
              sweep_incomplete_closure_cursor_advance hour "$query_day" "$hour" 0 0 || return 1
            fi
          fi
          if (( hourly_count >= 1000 )); then
            echo "sweep_incomplete_closed_issues: splitting saturated $start_time results by UTC minute" >&2
            start_minute=0
            if [[ "$query_day" == "$SWEEP_INCOMPLETE_CLOSURE_RESUME_DAY" \
              && "$hour" == "$SWEEP_INCOMPLETE_CLOSURE_RESUME_HOUR" \
              && ( "$SWEEP_INCOMPLETE_CLOSURE_RESUME_LEVEL" == minute || "$SWEEP_INCOMPLETE_CLOSURE_RESUME_LEVEL" == second ) ]]; then
              start_minute="$SWEEP_INCOMPLETE_CLOSURE_RESUME_MINUTE"
            fi
            for ((minute = start_minute; minute < 60; minute++)); do
              if sweep_incomplete_closure_should_stop; then break; fi
              minute_start=$((hour_start + minute * 60))
              minute_end=$((minute_start + 60))
              minute_time="$(date -u -d "@$minute_start" +%Y-%m-%dT%H:%M:%SZ)" || return 1
              minute_end_time="$(date -u -d "@$minute_end" +%Y-%m-%dT%H:%M:%SZ)" || return 1
              if [[ "$query_day" == "$SWEEP_INCOMPLETE_CLOSURE_RESUME_DAY" \
                && "$hour" == "$SWEEP_INCOMPLETE_CLOSURE_RESUME_HOUR" \
                && "$minute" == "$SWEEP_INCOMPLETE_CLOSURE_RESUME_MINUTE" \
                && "$SWEEP_INCOMPLETE_CLOSURE_RESUME_LEVEL" == second ]]; then
                minute_count=1000
              else
                if ! sweep_incomplete_closure_list_query "closed:>=$minute_time closed:<$minute_end_time" 1000; then
                  echo "sweep_incomplete_closed_issues: could not list issues closed between $minute_time and $minute_end_time" >&2
                  return 1
                fi
                [[ -n "$SWEEP_INCOMPLETE_CLOSURE_QUERY_RESULT" ]] || continue
                minute_issues="$SWEEP_INCOMPLETE_CLOSURE_QUERY_RESULT"
                sweep_closed_issue_list_is_valid "$minute_issues" || {
                  echo "sweep_incomplete_closed_issues: issue list for $minute_time has invalid shape" >&2
                  return 1
                }
                daily_issues="$(printf '%s\n%s\n' "$daily_issues" "$minute_issues" | jq -sc 'add | unique_by(.number)')" || return 1
                minute_count="$(jq 'length' <<< "$minute_issues")" || return 1
                if (( minute_count >= 1000 )); then
                  start_second=0
                  if [[ "$query_day" == "$SWEEP_INCOMPLETE_CLOSURE_RESUME_DAY" \
                    && "$hour" == "$SWEEP_INCOMPLETE_CLOSURE_RESUME_HOUR" \
                    && "$minute" == "$SWEEP_INCOMPLETE_CLOSURE_RESUME_MINUTE" \
                    && "$SWEEP_INCOMPLETE_CLOSURE_RESUME_LEVEL" == second ]]; then
                    start_second="$SWEEP_INCOMPLETE_CLOSURE_RESUME_SECOND"
                  fi
                  sweep_incomplete_closure_cursor_save "$query_day" second "$hour" "$minute" "$start_second" || return 1
                else
                  sweep_incomplete_closure_cursor_advance minute "$query_day" "$hour" "$minute" 0 || return 1
                fi
              fi
              if (( minute_count >= 1000 )); then
                echo "sweep_incomplete_closed_issues: splitting saturated $minute_time results by UTC second" >&2
                start_second=0
                if [[ "$query_day" == "$SWEEP_INCOMPLETE_CLOSURE_RESUME_DAY" \
                  && "$hour" == "$SWEEP_INCOMPLETE_CLOSURE_RESUME_HOUR" \
                  && "$minute" == "$SWEEP_INCOMPLETE_CLOSURE_RESUME_MINUTE" \
                  && "$SWEEP_INCOMPLETE_CLOSURE_RESUME_LEVEL" == second ]]; then
                  start_second="$SWEEP_INCOMPLETE_CLOSURE_RESUME_SECOND"
                fi
                for ((second = start_second; second < 60; second++)); do
                  if sweep_incomplete_closure_should_stop; then break; fi
                  second_start=$((minute_start + second))
                  second_end=$((second_start + 1))
                  second_time="$(date -u -d "@$second_start" +%Y-%m-%dT%H:%M:%SZ)" || return 1
                  second_end_time="$(date -u -d "@$second_end" +%Y-%m-%dT%H:%M:%SZ)" || return 1
                  if ! sweep_incomplete_closure_list_query "closed:>=$second_time closed:<$second_end_time" 1000; then
                    echo "sweep_incomplete_closed_issues: could not list issues closed between $second_time and $second_end_time" >&2
                    return 1
                  fi
                  [[ -n "$SWEEP_INCOMPLETE_CLOSURE_QUERY_RESULT" ]] || continue
                  second_issues="$SWEEP_INCOMPLETE_CLOSURE_QUERY_RESULT"
                  sweep_closed_issue_list_is_valid "$second_issues" || {
                    echo "sweep_incomplete_closed_issues: issue list for $second_time has invalid shape" >&2
                    return 1
                  }
                  daily_issues="$(printf '%s\n%s\n' "$daily_issues" "$second_issues" | jq -sc 'add | unique_by(.number)')" || return 1
                  second_count="$(jq 'length' <<< "$second_issues")" || return 1
                  if (( second_count >= 1000 )); then
                    echo "sweep_incomplete_closed_issues: issue list for $second_time reached 1000-record cap" >&2
                    failure=1
                  fi
                  sweep_incomplete_closure_cursor_advance second "$query_day" "$hour" "$minute" "$second" || return 1
                done
                continue
              fi
            done
            continue
          fi
        done
        query_day="$(date -u -d "$query_day + 1 day" +%Y-%m-%d)" || return 1
        continue
      fi
      query_day="$(date -u -d "$query_day + 1 day" +%Y-%m-%d)" || return 1
    done
    if [[ "$SWEEP_INCOMPLETE_CLOSURE_STOP" != 1 ]]; then
      sweep_incomplete_closure_cursor_clear || return 1
      sweep_incomplete_closure_pending_issues_clear || return 1
    else
      sweep_incomplete_closure_pending_issues_save "$daily_issues" || return 1
    fi
    closed_issues="$daily_issues"
  else
    sweep_incomplete_closure_pending_issues_clear || return 1
  fi
  if [[ "$SWEEP_INCOMPLETE_CLOSURE_API_STOP" == 1 ]]; then
    sweep_incomplete_closure_pending_issues_save "$daily_issues" || return 1
    return "$failure"
  fi
  row_index=0
  while IFS= read -r row; do
    row_index=$((row_index + 1))
    if [[ "$SWEEP_INCOMPLETE_CLOSURE_API_STOP" == 1 \
      || ( "$SWEEP_INCOMPLETE_CLOSURE_STOP" == 1 && "$SWEEP_INCOMPLETE_CLOSURE_STOP_REASON" != query\ limit* ) ]]; then break; fi
    if (( SWEEP_INCOMPLETE_CLOSURE_REOPEN_COUNT >= SWEEP_INCOMPLETE_CLOSURE_MAX_REOPENS )); then
      pending_day="$(jq -r --argjson index "$((row_index - 1))" '.[$index:] | map(.closedAt[0:10]) | min // empty' <<< "$closed_issues")" || return 1
      if [[ -n "$pending_day" ]]; then
        sweep_incomplete_closure_cursor_save "$pending_day" day 0 0 0 || return 1
      fi
      sweep_incomplete_closure_stop "reopen limit $SWEEP_INCOMPLETE_CLOSURE_MAX_REOPENS reached"
      break
    fi
    if ! sweep_incomplete_closure_decide "$row"; then
      failure=1
      continue
    fi
    if [[ "$SWEEP_INCOMPLETE_CLOSURE_STOP" == 1 \
      && -n "$SWEEP_INCOMPLETE_CLOSURE_HANDOFF" \
      && "$SWEEP_INCOMPLETE_CLOSURE_NEEDS_REOPEN" != 1 ]]; then
      case "$SWEEP_INCOMPLETE_CLOSURE_STOP_REASON" in
        'query limit '*|'GitHub API returned 403/429')
          pending_day="$(jq -r '.closedAt[0:10]' <<< "$row")" || return 1
          sweep_incomplete_closure_cursor_save "$pending_day" day 0 0 0 || return 1
          sweep_incomplete_closure_pending_issues_save "$closed_issues" || return 1
          break
          ;;
      esac
    fi
    [[ "$SWEEP_INCOMPLETE_CLOSURE_NEEDS_REOPEN" == 1 ]] || continue
    n="$(jq -r '.number' <<< "$row")" || { failure=1; continue; }
    if ! coord_with_ticket "issue-$n" -- sweep_incomplete_closed_issue "$row"; then
      echo "sweep_incomplete_closed_issues: could not process #$n" >&2
      failure=1
    fi
    if [[ "$SWEEP_INCOMPLETE_CLOSURE_API_STOP" == 1 ]]; then
      pending_day="$(jq -r --argjson index "$((row_index - 1))" '.[$index:] | map(.closedAt[0:10]) | min // empty' <<< "$closed_issues")" || return 1
      if [[ -n "$pending_day" ]]; then
        sweep_incomplete_closure_cursor_save "$pending_day" day 0 0 0 || return 1
      fi
      sweep_incomplete_closure_pending_issues_save "$closed_issues" || return 1
      break
    fi
  done < <(jq -c '.[]' <<< "$closed_issues")
  SWEEP_INCOMPLETE_CLOSURE_ACTIVE=0
  return "$failure"
}

sweep_incomplete_closed_issues() {
  local status
  local ZF_GH_RETRY_MAX_ATTEMPTS=1
  if sweep_incomplete_closed_issues_impl; then
    status=0
  else
    status=$?
  fi
  SWEEP_INCOMPLETE_CLOSURE_ACTIVE=0
  return "$status"
}

sweep_reopened_issue_probe() {
  local since="$1" raw
  raw="$(gh api search/issues -X GET -f q="repo:$REPO is:issue state:open updated:>=$since" -F per_page=100 --paginate --slurp 2>/dev/null)" || return 1
  jq -e 'def valid_page: type == "object" and (.incomplete_results == false) and (.total_count | type == "number" and . == floor and . >= 0 and . <= 1000) and (.items | type == "array") and all(.items[]; type == "object" and (.number | type == "number" and . > 0 and . == floor)); (if type == "array" then . else [.] end) as $pages | ($pages | length) > 0 and ($pages | all(.[]; valid_page)) and (($pages | map(.total_count) | unique | length) == 1) and (($pages | map(.items | length) | add) == $pages[0].total_count)' <<< "$raw" >/dev/null 2>&1 || return 1
  jq -r 'if type == "array" then .[].items[].number else .items[].number end' <<< "$raw" | sort -n -u
}

sweep_reopened_issues() {
  local cursor_file="$AGENT_HOME/reopened-issue-sweep.cursor" cursor now since_epoch since ids open_ids n current_state state_json
  local -a issue_ids=()
  if cursor="$(cat "$cursor_file" 2>/dev/null)" && [[ "$cursor" =~ ^[1-9][0-9]{0,11}$ ]] && now="$(date +%s)" && (( cursor <= now )); then
    since_epoch=$((cursor - 120)); (( since_epoch < 0 )) && since_epoch=0
    since="$(date -u -d "@$since_epoch" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)" || since=
    if [ -n "$since" ] && ids="$(sweep_reopened_issue_probe "$since")"; then
      if [ -z "$ids" ]; then now="$(date +%s)" || return 1; printf '%s\n' "$now" > "$cursor_file" || return 1; return 0; fi
    else
      ids=
    fi
  else
    ids=
  fi
  if [ -z "$ids" ]; then
    open_ids="$(gh issue list --repo "$REPO" --limit 1000 --state open --json number -q '.[].number')" || {
      echo 'sweep_reopened_issues: could not list open issues' >&2
      return 1
    }
    while IFS= read -r n; do
      [ -n "$n" ] || continue
      [[ "$n" =~ ^[1-9][0-9]*$ ]] || { echo 'sweep_reopened_issues: open issue list has invalid shape' >&2; return 1; }
      issue_ids+=("$n")
    done <<< "$open_ids"
    if ((${#issue_ids[@]} >= 1000)); then
      echo 'sweep_reopened_issues: open issue list reached 1000-record cap' >&2
      return 1
    fi
  else
    while IFS= read -r n; do [ -n "$n" ] && issue_ids+=("$n"); done <<< "$ids"
  fi
  for n in "${issue_ids[@]}"; do
    state_json="$(state_read "$n")" || return 1
    jq -e '.closed_by_pipeline == true' <<< "$state_json" >/dev/null 2>&1 || continue
    is_on_hold "$n" && continue
    current_state="$(gh issue view "$n" --repo "$REPO" --json state -q '.state' 2>/dev/null || echo "")"
    [ "$current_state" = "OPEN" ] || continue
    echo "issue-pipeline: #$n was closed by this pipeline and is open again -- reopened, re-entering as needs-triage" >&2
    issue_transition "$n" needs-triage reopened-by-human \
      'del(.closed_by_pipeline, .released, .deploy_state, .deployed_sha, .run.evidence.real_user_path)' || return 1
    guarded_issue_comment "$n" "$BOT_DISCLAIMER
这张票之前被流水线自动关闭过，现在被重新打开了——按现在的规则，这算是新的一轮，重新排进分诊，不需要人工干预。" || return 1
  done
  now="$(date +%s)" || return 1
  printf '%s\n' "$now" > "$cursor_file" || return 1
}

maintainer_test_issue_candidate() {
  local issue_json="$1" roster="${ZF_AGENT_RECIPIENTS_FILE:-$AGENT_HOME/recipients.json}" founder_login filter
  [ -f "$roster" ] || return 1
  founder_login="$(jq -r '.founder_login // empty' "$roster" 2>/dev/null)" || return 1
  [ -n "$founder_login" ] || return 1
  filter="$(bot_comment_jq "$MAINTAINER_TEST_CANDIDATE_FILTER")" || return 1
  jq -e --arg maintainer "$founder_login" --arg bot_marker_legacy "$BOT_COMMENT_MARKER_LEGACY" \
    --arg bot_marker_neutral "$BOT_COMMENT_MARKER_NEUTRAL" \
    --arg recut_marker "$RECUT_CHILD_MARKER" "$filter" \
    <<< "$issue_json" >/dev/null 2>&1
}


issue_has_maintainer_test_label() {
  jq -e 'any(.labels[]?; .name == "founder-test")' <<< "$1" >/dev/null 2>&1
}


issue_is_maintainer_test() {
  issue_has_maintainer_test_label "$1" || maintainer_test_issue_candidate "$1"
}

ensure_maintainer_test_label() {
  local existing
  [ "$MAINTAINER_TEST_LABEL_READY" = 1 ] && return 0
  existing="$(gh label list --repo "$REPO" --limit 200 --json name -q '.[].name' 2>/dev/null)" || return 1
  if ! grep -qx -- founder-test <<< "$existing"; then
    if ! guarded_write gh label create founder-test --repo "$REPO" --color 5319E7 \
        --description "Maintainer-filed test and demo issue" >/dev/null; then
      existing="$(gh label list --repo "$REPO" --limit 200 --json name -q '.[].name' 2>/dev/null)" || return 1
      grep -qx -- founder-test <<< "$existing" || return 1
    fi
  fi
  MAINTAINER_TEST_LABEL_READY=1
}


label_maintainer_test_issue() {
  local issue_json="$1" n
  issue_has_maintainer_test_label "$issue_json" && return 0
  maintainer_test_issue_candidate "$issue_json" || return 1
  n="$(jq -er '.number | select(type == "number" and . > 0)' <<< "$issue_json")" || return 2
  ensure_maintainer_test_label || return 2
  guarded_write gh issue edit "$n" --repo "$REPO" --add-label founder-test >/dev/null
}


label_maintainer_test_candidates() {
  local issues="$1" live_issue_json n candidates founder_login filter
  local budget_sec reserve_sec now_ms stop_ms read_sec
  local roster="${ZF_AGENT_RECIPIENTS_FILE:-$AGENT_HOME/recipients.json}"
  jq -e 'type == "array" and all(.[]; type == "object" and (.labels | type == "array"))' \
    <<< "$issues" >/dev/null || return 1
  [ -f "$roster" ] || { printf '%s\n' "$issues"; return 0; }
  founder_login="$(jq -r '.founder_login // empty' "$roster" 2>/dev/null)" || return 1
  filter="$(bot_comment_jq "[.[] | select(any(.labels[]?; .name == \"founder-test\") | not) | select($MAINTAINER_TEST_CANDIDATE_FILTER)]")" || return 1
  # Same predicate as point classification; batch the unchanged local gates.
  candidates="$(jq -c --arg maintainer "$founder_login" --arg bot_marker_legacy "$BOT_COMMENT_MARKER_LEGACY" \
    --arg bot_marker_neutral "$BOT_COMMENT_MARKER_NEUTRAL" \
    --arg recut_marker "$RECUT_CHILD_MARKER" \
    "$filter" \
    <<< "$issues" | python3 -c '
import json, pathlib, sys
states = pathlib.Path(sys.argv[1])
for issue in json.load(sys.stdin):
    try:
        checked = json.loads((states / (str(issue["number"]) + ".json")).read_text()).get("founder_test_checked") is True
    except (OSError, ValueError, AttributeError):
        checked = False
    if not checked:
        print(issue["number"])
' "$(zf_issue_state_dir)")" || return 1
  # Labelling is cosmetic: its own time budget (bulkhead) keeps the re-reads
  # from spending the tick deadline dispatch still needs (2026-11-05: 52s of
  # re-reads left 3s, the label write timed out, triage never dispatched).
  budget_sec="${ZF_FOUNDER_TEST_LABEL_BUDGET_SECONDS:-20}"
  [[ "$budget_sec" =~ ^[1-9][0-9]*$ ]] || budget_sec=20
  reserve_sec="${ZF_FOUNDER_TEST_LABEL_RESERVE_SECONDS:-45}"
  [[ "$reserve_sec" =~ ^[1-9][0-9]*$ ]] || reserve_sec=45
  now_ms="$(gh_call_now_ms)" || { printf '%s\n' "$issues"; return 0; }
  stop_ms=$((now_ms + budget_sec * 1000))
  if [[ "${ZF_GH_CALL_DEADLINE_EPOCH_MS:-}" =~ ^[0-9]+$ ]] \
    && (( ZF_GH_CALL_DEADLINE_EPOCH_MS - reserve_sec * 1000 < stop_ms )); then
    stop_ms=$((ZF_GH_CALL_DEADLINE_EPOCH_MS - reserve_sec * 1000))
  fi
  while IFS= read -r n; do
    [[ "$n" =~ ^[1-9][0-9]*$ ]] || continue
    now_ms="$(gh_call_now_ms)" || break
    read_sec=$(( (stop_ms - now_ms) / 1000 ))
    if (( read_sec < 1 )); then
      echo "issue-pipeline: founder-test labelling budget or tick deadline reached; remaining candidates deferred to the next tick" >&2
      break
    fi
    (( read_sec > 30 )) && read_sec=30
    if ! live_issue_json="$(gh_timeout "${read_sec}s" issue view "$n" --repo "$REPO" \
        --json number,title,body,author,comments,labels,state 2>/dev/null)"; then
      # A transient read failure (gateway 504) skips this issue for one tick;
      # failing the whole candidate list aborted the scheduler tick (2026-09-27).
      echo "issue-pipeline: cannot re-read #$n to classify founder-test origin; skipping it this tick" >&2
      continue
    fi
    [ "$(jq -r '.state // empty' <<< "$live_issue_json")" = OPEN ] || continue
    if ! maintainer_test_issue_candidate "$live_issue_json"; then
      state_merge "$n" '.founder_test_checked = true' >/dev/null 2>&1 || true
      continue
    fi
    # The label is cosmetic: a failed write must not drop the candidate list.
    # Rank the issue as founder-test in memory and retry the write next tick
    # (founder_test_checked stays unset).
    if ! label_maintainer_test_issue "$live_issue_json"; then
      echo "issue-pipeline: failed to apply founder-test label to #$n; ranking it as founder-test now, retrying the label next tick" >&2
    fi
    issues="$(jq -c --argjson n "$n" 'map(if .number == $n then .labels += [{name:"founder-test"}] else . end)' <<< "$issues")" || return 1
  done <<< "$candidates"
  printf '%s\n' "$issues"
}

ensure_delay_cost_labels() {
  local existing
  [ "$DELAY_COST_LABEL_READY" = 1 ] && return 0
  existing="$(gh label list --repo "$REPO" --limit 200 --json name -q '.[].name' 2>/dev/null)" || return 1
  if ! grep -qx -- critical-path <<< "$existing"; then
    if ! guarded_write gh label create critical-path --repo "$REPO" --color D93F0B \
        --description "On the current batch STATE critical path; sorts ahead of features" >/dev/null; then
      existing="$(gh label list --repo "$REPO" --limit 200 --json name -q '.[].name' 2>/dev/null)" || return 1
      grep -qx -- critical-path <<< "$existing" || return 1
    fi
  fi
  if ! grep -qx -- legacy <<< "$existing"; then
    if ! guarded_write gh label create legacy --repo "$REPO" --color 8B949E \
        --description "Legacy or backlog cleanup per the batch STATE; sorts after features" >/dev/null; then
      existing="$(gh label list --repo "$REPO" --limit 200 --json name -q '.[].name' 2>/dev/null)" || return 1
      grep -qx -- legacy <<< "$existing" || return 1
    fi
  fi
  DELAY_COST_LABEL_READY=1
}

# batch_state_band_map <issues-json> → 每行 "issue<TAB>critical|legacy|feature"。
# issues-json 是 open issue 数组（含 body/labels）；父票 = 正文含 vecta-batch-state
# 标记的票。STATE 里 critical_path 列表和 delay_cost=critical 都进关键路径；
# 解析失败的父票跳过（stderr 一行），不让一张坏父票停掉整个 sweep。
batch_state_band_map() {
  jq -r '
    def state_blocks($body):
      [$body | scan("<!-- vecta-batch-state\\s*(\\{.*?\\})\\s*-->") | .[0]] ;
    # gh api --paginate --slurp 交付的是页数组；直接喂平铺数组也要能解析。
    [ .[] | if type == "array" then .[] else . end
      | select(type == "object" and has("number") and (has("pull_request") | not)) ] as $issues
    | ([$issues[] | select((.body // "") | contains("vecta-batch-state"))
        | .number as $parent
        | ([state_blocks(.body)[] | try fromjson catch null | select(type == "object")] | last) as $state
        | if $state == null then
            "invalid-parent:\($parent)"
          else
            (($state.delay_cost // {}) | to_entries | map({key: (.key | tostring), value: (.value | tostring)})) as $graded
            | (($state.critical_path // []) | map({key: (. | tostring), value: "critical"})) as $pathed
            | ([$graded, $pathed] | flatten | reduce .[] as $e ({}; .[$e.key] = $e.value)) as $bands
            | ($bands | keys[]) as $n | "\($n)\t\($bands[$n])"
          end ] | unique) as $entries
    | ($entries[] | select(startswith("invalid-parent:"))),
      ($entries[] | select(startswith("invalid-parent:") | not))
  ' <<< "$1" 2>/dev/null
}

source "$(dirname -- "${BASH_SOURCE[0]}")/batch-state-marker.sh"


sweep_batch_state() {
  local issue_pages bands n band names epoch_file="$AGENT_HOME/state/batch-state.epoch" now last
  local scan_complete=1
  [ "${DRY_RUN:-0}" != 1 ] || return 0
  now="$(date +%s)" || return 1
  if [ -r "$epoch_file" ]; then
    IFS= read -r last 2>/dev/null < "$epoch_file" || last=""
    [[ "$last" =~ ^[0-9]+$ ]] || last=0
    [ $(( now - last )) -ge "$BATCH_STATE_SWEEP_SECONDS" ] || return 0
  fi
  if ! issue_pages="$(gh api --paginate --slurp "repos/$REPO/issues?state=open&per_page=100")"; then
    echo "sweep_batch_state: could not list open issues; retrying next tick" >&2
    return 1
  fi
  if ! bands="$(batch_state_marker_band_map "$issue_pages")"; then
    echo "sweep_batch_state: could not derive delay-cost bands; retrying next tick" >&2
    return 1
  fi
  local -A desired=()
  while IFS=$'\t' read -r n band; do
    if [[ "$n" == invalid-parent:* ]]; then
      echo "sweep_batch_state: ${n#invalid-parent:} carries an unparseable batch STATE; skipped" >&2
      continue
    fi
    [[ "$n" =~ ^[1-9][0-9]*$ ]] || continue
    case "$band" in critical|legacy|feature) desired["$n"]="$band" ;; esac
  done <<< "$bands"
  [ "${#desired[@]}" -gt 0 ] || { printf '%s\n' "$now" > "$epoch_file"; return 0; }
  ensure_delay_cost_labels || { echo "sweep_batch_state: delay-cost labels unavailable; retrying next tick" >&2; return 1; }
  while IFS=$'\t' read -r n names_json; do
    band="${desired[$n]:-}"
    [ -n "$band" ] || continue
    names="$(jq -r '.[]' <<< "$names_json" 2>/dev/null)" || { scan_complete=0; continue; }
    local -a edit_args=()
    case "$band" in
      critical)
        grep -qx -- critical-path <<< "$names" || edit_args+=(--add-label critical-path)
        if grep -qx -- legacy <<< "$names"; then edit_args+=(--remove-label legacy); fi ;;
      legacy)
        grep -qx -- legacy <<< "$names" || edit_args+=(--add-label legacy)
        if grep -qx -- critical-path <<< "$names"; then edit_args+=(--remove-label critical-path); fi ;;
      feature)
        if grep -qx -- critical-path <<< "$names"; then edit_args+=(--remove-label critical-path); fi
        if grep -qx -- legacy <<< "$names"; then edit_args+=(--remove-label legacy); fi ;;
    esac
    [ "${#edit_args[@]}" -gt 0 ] || continue
    if ! guarded_write gh issue edit "$n" --repo "$REPO" "${edit_args[@]}" >/dev/null; then
      echo "sweep_batch_state: failed to sync delay-cost labels on #$n; retrying next tick" >&2
      scan_complete=0
    fi
  done < <(jq -r '[.[][] | select(type == "object" and has("number") and (has("pull_request") | not)) | "\(.number)\t\([.labels[]?.name] | tojson)"] | .[]' <<< "$issue_pages" 2>/dev/null)
  issue_label_cache_invalidate
  [ "$scan_complete" = 1 ] || return 1
  printf '%s\n' "$now" > "$epoch_file"
}


# sweep_unlabeled_issues -- rescue open issues that carry no pipeline state.
# Derive the state-label filter from ALL_STATE_LABELS; category labels remain
# untouched. The REST issue list is paginated and includes pull requests, so
# filter those out and re-read each candidate before mutation.
sweep_unlabeled_issues() {
  local candidates issue_pages n issue_json issue_after_write issue_state recut_status state_labels_json lane_match_status maintainer_test founder_login roster intake_since candidate_branch source_issue
  local rescued=0 scan_complete=1 mutation_failed=0 state_label marker="$AGENT_HOME/unlabeled-issue-sweep-alerted"
  local needs_read lane_labels_json read_error
  local inbox="$AGENT_HOME/supervisor-inbox"
  local -a edit_args=()

  state_labels_json="$(printf '%s\n' "${ALL_STATE_LABELS[@]}" | jq -R . | jq -cs .)" || return 1
  roster="${ZF_AGENT_RECIPIENTS_FILE:-$AGENT_HOME/recipients.json}"
  founder_login="$(jq -r '.founder_login // empty' "$roster" 2>/dev/null || true)"
  if ! issue_pages="$(gh api --paginate --slurp "repos/$REPO/issues?state=open&per_page=100")"; then
    echo "sweep_unlabeled_issues: could not list open issues; leaving alert state unchanged" >&2
    return 1
  fi
  # The pipeline files issues under the maintainer account too, so "authored by
  # the maintainer" matched 203 of 210 open issues and every tick re-read each one
  # with comments (17+ min, 2026-09-27). A maintainer test issue is recognised when
  # it is new: only issues created inside the intake window qualify, and one
  # already judged (founder_test_checked in local state) is not re-read.
  intake_since="$(date -u -d "-${ZF_MAINTAINER_TEST_INTAKE_HOURS:-48} hours" +%Y-%m-%dT%H:%M:%SZ)" || return 1
  lane_labels_json="$(pipeline_system_issue_labels_json)" || return 1
  if ! candidates="$(jq -r --argjson states "$state_labels_json" --argjson lanes "$lane_labels_json" --arg maintainer "$founder_login" --arg since "$intake_since" '
    if type != "array" or any(.[]; type != "array") then error("invalid paginated issue response")
    else
      (add // [])[]
      | select(type == "object" and (has("pull_request") | not) and .state == "open")
      | [.labels[]?.name] as $names
      | (($maintainer != "") and ((.user.login // "") | ascii_downcase) == ($maintainer | ascii_downcase)
          and (($names | index("founder-test")) == null) and ((.created_at // "") >= $since)) as $new
      | (if $new or any($names[]; . as $name | ($lanes | index($name)) != null) then "read" else "" end) as $read
      | if all($states[]; . as $state | ($names | index($state)) == null) then "\(.number)\tunlabeled\t\($read)"
        elif $new then "\(.number)\tmaintainer\t\($read)"
        else empty end
    end
  ' <<< "$issue_pages")"; then
    echo "sweep_unlabeled_issues: could not filter paginated issues; leaving alert state unchanged" >&2
    return 1
  fi
  issue_label_cache_invalidate

  read_error="$(mktemp)" || return 1
  while IFS=$'\t' read -r n candidate_branch needs_read; do
    [[ "$n" =~ ^[0-9]+$ ]] || continue
    if ! gh_tick_attempt_timeout_sec >/dev/null; then
      echo "sweep_unlabeled_issues: tick deadline reached at #$n; the rest wait for the next tick" >&2
      scan_complete=0
      break
    fi
    if [ "$candidate_branch" = maintainer ] \
      && state_read "$n" 2>/dev/null | jq -e '.founder_test_checked == true' >/dev/null 2>&1; then
      continue
    fi
    if is_on_hold "$n"; then
      [ "${ISSUE_LABEL_VIEW_STATE[$n]:-}" = failed ] && scan_complete=0
      continue
    fi
    # A tracker leaves this loop unchanged, so 171 of them re-read every tick spent the deadline before anything else ran.
    # Only a new maintainer issue or a pipeline-system issue has work to do before the tracker check below.
    if [ -z "$needs_read" ] && state_read "$n" 2>/dev/null | jq -e '.tracker_parent == true or .state == "tracker"' >/dev/null 2>&1; then
      continue
    fi
    if ! issue_json="$(gh issue view "$n" --repo "$REPO" --json number,state,labels,title,body,author,comments 2>"$read_error")"; then
      echo "sweep_unlabeled_issues: cannot re-read #$n: $(head -n 1 "$read_error"); skipping" >&2
      scan_complete=0
      continue
    fi
    if ! jq -e 'type == "object" and (.state == "OPEN" or .state == "CLOSED") and (.labels | type == "array")' \
      <<< "$issue_json" >/dev/null; then
      echo "sweep_unlabeled_issues: unreadable issue response for #$n; skipping" >&2
      scan_complete=0
      continue
    fi
    [ "$(jq -r '.state' <<< "$issue_json")" = OPEN ] || continue
    if jq -e 'any(.labels[]?; .name == "on-hold")' <<< "$issue_json" >/dev/null; then continue; fi
    maintainer_test=0
    if maintainer_test_issue_candidate "$issue_json" && ! issue_has_maintainer_test_label "$issue_json"; then
      if ! ensure_maintainer_test_label; then
        echo "sweep_unlabeled_issues: cannot ensure founder-test label for #$n; skipping" >&2
        scan_complete=0
        continue
      fi
      maintainer_test=1
    fi
    if jq -e --argjson states "$state_labels_json" \
      '[.labels[]?.name] as $names | any($states[]; . as $state | ($names | index($state)) != null)' \
      <<< "$issue_json" >/dev/null; then
      if [ "$maintainer_test" = 1 ] && ! label_maintainer_test_issue "$issue_json"; then
        echo "sweep_unlabeled_issues: failed to label founder-test issue #$n; skipping" >&2
        scan_complete=0
      elif [ "$candidate_branch" = maintainer ]; then
        state_merge "$n" '.founder_test_checked = true' >/dev/null 2>&1 || true
      fi
      continue
    fi
    lane_match_status=0
    pipeline_system_issue_matches "$issue_json" || lane_match_status=$?
    case "$lane_match_status" in
      0)
        if [ "$(roadmap_switch_value)" = true ] \
          && ! roadmap_place_issue "$ZF_ROADMAP_TREE_CACHE_FILE" "$n" "$issue_json"; then
          echo "sweep_unlabeled_issues: failed to place pipeline-system issue #$n in roadmap" >&2
          mutation_failed=1
          continue
        fi
        if ! prepare_pipeline_system_issue "$n" "$issue_json"; then
          echo "sweep_unlabeled_issues: failed to admit pipeline-system issue #$n; leaving it unlabeled" >&2
          mutation_failed=1
        fi
        continue
        ;;
      1) ;;
      *) echo "sweep_unlabeled_issues: cannot classify #$n; leaving it unlabeled" >&2; scan_complete=0; continue ;;
    esac
    if ! issue_state="$(state_read "$n")"; then
      echo "sweep_unlabeled_issues: unreadable local state for #$n; skipping" >&2
      scan_complete=0
      continue
    fi
    if ! recut_status="$(jq -er '
      if type != "object" then "invalid"
      elif .tracker_parent == true or .state == "tracker" then "tracker"
      elif ((.recut_children // []) | type) != "array" then "invalid"
      elif ((.recut_children // []) | length) > 0 then "umbrella"
      else "ordinary" end
    ' <<< "$issue_state")"; then
      echo "sweep_unlabeled_issues: unreadable local state for #$n; skipping" >&2
      scan_complete=0
      continue
    fi
    case "$recut_status" in
      tracker|umbrella) continue ;;
      invalid) scan_complete=0; continue ;;
    esac

    source_issue="$(roadmap_source_issue "$issue_json")"
    if ! issue_transition "$n" needs-triage unlabeled-rescue . 0 "$issue_json" "$source_issue"; then
      if issue_after_write="$(gh_timeout 30s issue view "$n" --repo "$REPO" \
          --json state,labels 2>/dev/null)" \
        && jq -e '.state == "OPEN" and any(.labels[]?; .name == "needs-triage")' \
          <<< "$issue_after_write" >/dev/null; then
        rescued=$((rescued + 1))
      fi
      echo "sweep_unlabeled_issues: failed to rescue #$n; reporting prior rescues" >&2
      mutation_failed=1
      scan_complete=0
      break
    fi
    if [ "$maintainer_test" = 1 ] && ! label_maintainer_test_issue "$issue_json"; then
      echo "sweep_unlabeled_issues: failed to label founder-test issue #$n; skipping" >&2
      mutation_failed=1
      scan_complete=0
      break
    fi
    rescued=$((rescued + 1))
  done <<< "$candidates"
  rm -f -- "$read_error"

  if [ "${DRY_RUN:-0}" = "1" ]; then
    [ "$rescued" -gt 0 ] && echo "issue-pipeline: unlabeled-issue-sweep would-rescue=$rescued" >&2
    return 0
  fi
  if [ "$rescued" -gt 0 ] && [ ! -f "$marker" ]; then
    supervisor_inbox_append unlabeled-issue-sweep "appear rescued=$rescued" || return 1
    touch "$marker"
  elif [ "$rescued" -eq 0 ] && [ "$scan_complete" -eq 1 ] && [ -f "$marker" ]; then
    supervisor_inbox_append unlabeled-issue-sweep clear || return 1
    rm -f "$marker"
  fi
  [ "$mutation_failed" -eq 0 ] || return 1
}


# intake_admit_unlabeled_issues -- the intake half of unlabeled-issue rescue
# (#349). Triage selection queries only the needs-triage label, and the
# maintenance slice's sweep_unlabeled_issues shares its suffix budget with
# four other steps, so an open issue with no stage label can sit invisible
# to every lane for hours (2026-11-04: 73 such issues, the oldest founder
# blockers 40 minutes). Intake runs every tick: admit an unlabeled open
# issue straight to needs-triage once it is older than a grace bound, so a
# two-step creator (create, then label) never races the admission. Same
# scope and discipline as sweep_unlabeled_issues: only issues with NO stage
# label (ALL_STATE_LABELS) and no hold/tracker/non-product-lane label at
# all; each candidate is re-read before the single label write; issue_transition's
# own hold/tracker guards stay in force. Any failure defers that issue to
# the next tick without failing the tick.
intake_admit_unlabeled_issues() {
  local issues n issue_json state_labels_json lane_labels_json min_age admitted=0 failed=0
  local budget_sec stop_ms reserve_sec transition_status now_ms
  min_age="${ZF_INTAKE_UNLABELED_MIN_AGE_SECONDS:-600}"
  [[ "$min_age" =~ ^[1-9][0-9]*$ ]] || min_age=600
  # Own time budget (bulkhead): the admit loop never spends the tick deadline
  # the needs-triage snapshot and dispatch still need (2026-11-04: 25 of 25
  # ticks lost the snapshot to this loop). It stops at budget_sec, or earlier
  # so reserve_sec of the caller's deadline stays unspent.
  budget_sec="${ZF_INTAKE_ADMIT_BUDGET_SECONDS:-30}"
  [[ "$budget_sec" =~ ^[1-9][0-9]*$ ]] || budget_sec=30
  reserve_sec="${ZF_INTAKE_ADMIT_RESERVE_SECONDS:-45}"
  [[ "$reserve_sec" =~ ^[1-9][0-9]*$ ]] || reserve_sec=45
  now_ms="$(gh_call_now_ms)" || return 1
  stop_ms=$((now_ms + budget_sec * 1000))
  if [[ "${ZF_GH_CALL_DEADLINE_EPOCH_MS:-}" =~ ^[0-9]+$ ]] \
    && (( ZF_GH_CALL_DEADLINE_EPOCH_MS - reserve_sec * 1000 < stop_ms )); then
    stop_ms=$((ZF_GH_CALL_DEADLINE_EPOCH_MS - reserve_sec * 1000))
  fi
  state_labels_json="$(printf '%s\n' "${ALL_STATE_LABELS[@]}" | jq -R . | jq -cs .)" || return 1
  if ! lane_labels_json="$(pipeline_system_issue_labels_json)"; then
    echo "intake_admit_unlabeled_issues: non-product lane labels unavailable; holding unlabeled intake this tick" >&2
    return 1
  fi
  if ! issues="$(gh issue list --repo "$REPO" --limit 1000 --state open --json number,createdAt,labels)"; then
    echo "intake_admit_unlabeled_issues: could not list open issues; leaving unlabeled issues for the next tick" >&2
    return 1
  fi
  if ! jq -e 'type == "array" and all(.[]; (.createdAt // "" | type) == "string")' <<< "$issues" >/dev/null; then
    echo "intake_admit_unlabeled_issues: invalid open-issue snapshot; leaving unlabeled issues for the next tick" >&2
    return 1
  fi
  while IFS= read -r n; do
    [[ "$n" =~ ^[1-9][0-9]*$ ]] || continue
    now_ms="$(gh_call_now_ms)" || break
    if (( now_ms >= stop_ms )) || ! gh_tick_attempt_timeout_sec >/dev/null; then
      echo "intake_admit_unlabeled_issues: intake budget or tick deadline reached; remaining unlabeled issues deferred to the next tick" >&2
      break
    fi
    is_on_hold "$n" && continue
    # A tracker parent is refused by issue_transition on every tick, so skip it
    # from local state before paying a GitHub read (same check as sweep_unlabeled_issues).
    if state_read "$n" 2>/dev/null | jq -e '.tracker_parent == true or .state == "tracker"' >/dev/null 2>&1; then
      continue
    fi
    if ! issue_json="$(gh issue view "$n" --repo "$REPO" --json number,state,labels,title,body 2>/dev/null)"; then
      echo "intake_admit_unlabeled_issues: cannot re-read #$n; skipping it this tick" >&2
      continue
    fi
    # The list snapshot can lag a label or hold applied moments ago; the
    # fresh read is the authority, exactly as in sweep_unlabeled_issues.
    if ! jq -e --argjson states "$state_labels_json" --argjson lane_labels "$lane_labels_json" '
      .state == "OPEN"
      and ([.labels[]?.name] as $names
        | (all($states[]; . as $state | ($names | index($state)) == null)
          and ($names | index("on-hold")) == null
          and ($names | index("tracker")) == null
          and all($lane_labels[]; . as $lane | ($names | index($lane)) == null)))
    ' <<< "$issue_json" >/dev/null 2>&1; then
      continue
    fi
    if issue_transition "$n" needs-triage intake-unlabeled . 0 "$issue_json"; then
      admitted=$((admitted + 1))
    else
      transition_status=$?
      # Status 3 is a confirmed roadmap container: remember it as a tracker so
      # the refusal is not retried every tick (scheduler intake does the same).
      if [ "$transition_status" -eq 3 ] \
        && issue_transition "$n" tracker "intake-parent:roadmap-container:intake-unlabeled" '.tracker_parent = true' 0 "$issue_json"; then
        echo "intake_admit_unlabeled_issues: #$n is a roadmap container; routed to tracker" >&2
      elif state_read "$n" 2>/dev/null | jq -e '.tracker_parent == true or .state == "tracker"' >/dev/null 2>&1; then
        echo "intake_admit_unlabeled_issues: #$n became a tracker during admission; deferring to the next tick" >&2
      else
        echo "intake_admit_unlabeled_issues: could not admit #$n to needs-triage; retrying next tick" >&2
        failed=1
      fi
    fi
  done < <(jq -r --argjson states "$state_labels_json" --argjson lane_labels "$lane_labels_json" --argjson min_age "$min_age" '
    .[]
    | select((((.createdAt // "") | try fromdateiso8601 catch 0) <= (now - $min_age)))
    | [.labels[]?.name] as $names
    | select(all($states[]; . as $state | ($names | index($state)) == null))
    | select(($names | index("on-hold")) == null)
    | select(($names | index("tracker")) == null)
    | select(all($lane_labels[]; . as $lane | ($names | index($lane)) == null))
    | .number
  ' <<< "$issues")
  [ "$admitted" -gt 0 ] && echo "issue-pipeline: intake admitted $admitted unlabeled issue(s) to needs-triage" >&2
  [ "$failed" -eq 0 ] || return 1
}


# Keep quarantined terminal work in an owned parked state, not `concluded`.
conclusion_hold() {
  local n="$1" owner="$2" label
  state_merge "$n" ".run.conclusion.owner = $(jq -cn --arg owner "$owner" '$owner')" || return 1
  local -a hold_args=(--holder "$owner" --release "conclusion blocker is reviewed by $owner" --expires 24h --kind conclusion)
  for label in "${ALL_STATE_LABELS[@]}"; do
    [ "$label" = on-hold ] || hold_args+=(--remove-label "$label")
  done
  hold_issue "$n" "${hold_args[@]}"
}

conclusion_requeue_comment_once() {
  local n="$1" episode marker comments reason comment_status
  episode="$(state_read "$n" | jq -r '.run.concluded_at // "unknown"')"
  marker="<!-- zf-conclusion-requeue issue=$n episode=$episode -->"
  comments="$(gh issue view "$n" --repo "$REPO" --json comments)" || return 1
  jq -e 'type == "object" and (.comments | type == "array")' <<< "$comments" >/dev/null || return 1
  if jq -e --arg marker "$marker" --arg legacy_marker "${marker/zf-/vecta-}" \
    'any(.comments[]?; (.body // "") | (contains($marker) or contains($legacy_marker)))' <<< "$comments" >/dev/null; then
    return 0
  else
    comment_status=$?
    [ "$comment_status" -eq 1 ] || return 1
  fi
  reason="$(state_read "$n" | jq -r '.run.conclusion.reason // .run.conclusion.signature // .run.needs_md // "infrastructure precondition recovered"')"
  guarded_issue_comment "$n" "$BOT_DISCLAIMER
基础设施前置条件已恢复，这张票已自动重新入队。原因：$reason

$marker"
}

source "$(dirname -- "${BASH_SOURCE[0]}")/closed-ready-sweep.sh"
