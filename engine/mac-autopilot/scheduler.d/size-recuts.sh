# A size recut that recut refuses (recut_refused_at) comes back ready-for-agent and is resumed, then admission sends it to recut
# again: #6292 looped that way for hours. Count the round trips on the unit, like intake_guarded_recut_roundtrip; past
# SIZE_RECUT_RESUME_MAX the unit goes to the supervisor instead of another resume.
SIZE_RECUT_RESUME_MAX="${SIZE_RECUT_RESUME_MAX:-1}"
size_recut_sizes() { # unit-json → "lines limit" from the latest size-recut entry, or "unknown unknown"
  jqf -r '[(.history // [])[] | select(.stage == "size-recut") | (.result // "")] | last // ""
    | (capture("(?<x>[0-9]+) lines exceed (?<y>[0-9]+)") // {x: "unknown", y: "unknown"}) | "\(.x) \(.y)"' <<<"$1"
}
size_recut_refusal_alert() {
  local id="$1" issue="$2" reason="$3" key="$4" message
  reason="${reason//$'\n'/ }"; reason="${reason//$'\r'/ }"; reason="${reason//$'\t'/ }"
  message="size-recut refused unit=$id issue=#$issue: $reason"
  if ! (source "$SCHEDULER_AGENT_LIB"; supervisor_inbox_append_once "$key" "$message"); then
    printf '[%s] %s\n' "$STAMP" "$message" >> "$A/alerts/events.md" || :
  fi
  say "$message"
}
reconcile_size_recuts() {
  local u id issue state hold_note reconcile_note k i j n start=0 cursor_index deadline rt refused sizes estimate waived limit extra cap_pid cap_start refusal_reason refusal_at blocked_on blocker_note resume_blocker_cleanup blocker_snapshot_ready=false
  local -a pending=() pending_ids=()
  # The budget is checked between units, so a unit already running may finish past it. A stopped walk resumes at its unit next tick, so no unit starves.
  deadline=$((SECONDS + ${SIZE_RECUT_RECONCILE_SECONDS:-300}))
  mapfile -t pending < <(jqf -c '.units[] | select((.stage=="blocked-external" or .stage=="parked" or .stage=="supervisor-review") and .size_recut_pending==true)' "$UNITS")
  n=${#pending[@]}
  mapfile -t pending_ids < <(printf '%s\n' "${pending[@]}" | jqf -r '.id')
  if [[ -s "$A/.size-recut-cursor" ]]; then
    start="$(printf '%s\n' "${pending_ids[@]}" | jqf -Rsc --slurpfile saved "$A/.size-recut-cursor" '
      split("\n")[:-1] as $ids
      | ($ids | to_entries | map({(.value): .key}) | add // {}) as $index
      | ($saved[0] | if type == "object" then . else {} end) as $cursor
      | ($cursor.advance_ids // [])[1:] as $advance_ids
      | ($cursor.unit_id // "") as $unit_id
      | if $unit_id != "" and ($index | has($unit_id)) then $index[$unit_id]
        else [$advance_ids[] as $id | select($index | has($id)) | $index[$id]][0] // 0
        end')" || start=0
  fi
  for ((k = 0; k < n; k++)); do
    i=$(((start + k) % n))
    u="${pending[i]}"; id="${pending_ids[i]}"
    scheduler_lock_yield_between_units || return 1
    if [[ "${SCHEDULER_LOCK_YIELDED:-false}" == true ]]; then
      u="$(jqf -c --arg id "$id" '.units[] | select(.id==$id and .size_recut_pending==true and (.stage=="blocked-external" or .stage=="parked" or .stage=="supervisor-review"))' "$UNITS")"
      [[ -n "$u" ]] || continue
    fi
    if (( SECONDS >= deadline )); then
      {
        for ((j = 0; j < n; j++)); do
          cursor_index=$(((i + j) % n))
          printf '%s\n' "${pending_ids[cursor_index]}"
        done
      } | jqf -Rsc --arg unit_id "$id" 'split("\n")[:-1] as $advance_ids | {unit_id:$unit_id,advance_ids:$advance_ids}' > "$A/.size-recut-cursor"
      say "size-recut reconcile stopped at ${SECONDS}s: $((n - k)) units left, resumes at unit $id next tick"
      scheduler_lock_yield_between_units || return 1
      return 0
    fi
    issue="$(jqf -r '.issue // empty' <<<"$u")"
    jqf -e 'type == "object" and (.workers | type) == "array"' "$WORKERS" >/dev/null 2>&1 || continue
    if jqf -e --arg id "$id" --arg issue "$issue" 'any(.workers[]; .harvested != true and (.unit == $id or ($issue != "" and ((.issue // "") | tostring) == $issue)))' "$WORKERS" >/dev/null; then
      continue
    fi
    if jqf -e '.command_cap_route != null' <<<"$u" >/dev/null; then
      cap_pid="$(jqf -r '.command_cap_route.pid // empty' <<<"$u")"
      cap_start="$(jqf -r '.command_cap_route.start // empty' <<<"$u")"
      scheduler_reservation_active "$cap_pid" "$cap_start" && continue
      if [[ "$(jqf -r '.stage' <<<"$u")" == supervisor-review ]]; then
        set_unit "$id" 'del(.command_cap_route, .size_recut_pending)' || continue
        continue
      fi
      if [[ -z "$issue" ]]; then
        stuck_supervisor "$id" 'implement-command-cap: split' 'Split the implement unit before dispatching another worker' 'the command-cap recut was interrupted without an issue' 'issue missing' '["Split the implement unit into smaller units before resuming"]' || continue
        set_unit "$id" 'del(.command_cap_route, .size_recut_pending)' || continue
        continue
      fi
      set_unit "$id" 'del(.command_cap_route)' || continue
      u="$(jqf -c --arg id "$id" '.units[] | select(.id==$id)' "$UNITS")"
    fi
    state="$(scheduler_issue_state "$issue")" || continue
    if jqf -e '(.state == "tracker" or (.state == "released" and (has("recut_children") or .tracker_parent == true)))' <<<"$state" >/dev/null \
      && size_recut_has_children "$state"; then
      supervisor_close_recut_parent "$id" "issue #$issue became a tracker or a closed duplicate" \
        "unit $id recut completed; parent is a tracker or closed duplicate" || continue
    elif jqf -e '.state == "concluded" and .run.outcome == "duplicate" and .closed_by_pipeline == true' <<<"$state" >/dev/null; then
      supervisor_close_recut_parent "$id" "issue #$issue became a closed duplicate" \
        "unit $id recut completed; parent is a closed duplicate" || continue
    elif jqf -e '.state == "tracker" or (.state == "released" and (has("recut_children") or .tracker_parent == true))' <<<"$state" >/dev/null; then
      refusal_reason="$(jqf -r '.recut_refused_reason // empty' <<<"$state")"
      [[ -n "$refusal_reason" ]] || refusal_reason="issue is marked as a recut parent but has no child tickets"
      reconcile_note="issue #$issue recut has no child tickets: $refusal_reason"
      if [[ "$(jqf -r '.stage // empty' <<<"$u")" != parked || "$(jqf -r '.note // empty' <<<"$u")" != "$reconcile_note" \
        || "$(jqf -r '.size_recut_pending // false' <<<"$u")" != true ]]; then
        size_recut_refusal_alert "$id" "$issue" "$refusal_reason" "size-recut-empty:$id:$issue"
        set_unit "$id" "$(hist size-recut-refused "$reconcile_note") | .stage=\"parked\" | .size_recut_pending=true | .note=$(js "$reconcile_note") | $(park_fields state-reconcile 'the issue records at least one recut child ticket')" || continue
      fi
    elif [[ "$(jqf -r '.stage // empty' <<<"$u")" == supervisor-review ]]; then
      continue
    elif jqf -e '.state == "on-hold" or .hold != null' <<<"$state" >/dev/null; then
      hold_note="issue #$issue recut is on hold"
      if [[ "$(jqf -r '.note // ""' <<<"$u")" != "$hold_note" ]]; then
        set_unit "$id" "$(hist size-recut-held "$hold_note") | .stage=\"parked\" | .note=$(js "$hold_note") | $(park_fields on-hold 'the on-hold label lifts')"
      fi
    elif [[ "$(jqf -r '.stage // empty' <<<"$u")" == blocked-external ]] && jqf -e '.state == "needs-advisor"' <<<"$state" >/dev/null; then
      set_unit "$id" "$(hist size-recut-advisor-handoff "issue #$issue returned to the advisor") | .stage=\"closed\" | .note=null | del(.size_recut_pending)" || continue
      say "size-recut issue=#$issue action=advisor-handoff unit=$id"
    elif jqf -e '.state == "ready-for-agent"' <<<"$state" >/dev/null; then
      # Refusal, advisor recovery, and release-hold all requeue through the
      # shared issue state machine. Resume the existing unit, not a duplicate.
      blocked_on="$(jqf -r '.blocked_on | select(type == "number") // empty' <<<"$u")"
      resume_blocker_cleanup=""
      if [[ "$blocked_on" =~ ^[0-9]+$ ]]; then
        if [[ "$blocker_snapshot_ready" != true ]]; then
          dep_delivered_snapshot
          blocker_snapshot_ready=true
        fi
        if ! dep_cleared "$u" "$blocked_on"; then
          blocker_note="waiting for predecessor #$blocked_on"
          if [[ "$(jqf -r '.stage // empty' <<<"$u")" != blocked-external || "$(jqf -r '.note // ""' <<<"$u")" != "$blocker_note" ]]; then
            set_unit "$id" "$(hist size-recut-blocked-on "#$blocked_on") | .blocked_on=$blocked_on | .stage=\"blocked-external\" | .note=$(js "$blocker_note") | (if .dep_wait_delivery == .blocked_on then . else del(.unpark_condition) end) | del(.parked_reason)" || continue
            say "size-recut issue=#$issue remains blocked on predecessor #$blocked_on"
          fi
          continue
        fi
        resume_blocker_cleanup=' | (if .dep_wait_delivery != null and .dep_wait_delivery == .blocked_on then del(.dep_wait_delivery, .unpark_condition) else . end) | del(.blocked_on)'
      fi
      rt="$(jqf -r '(.size_recut_roundtrips // 0) + 1' <<<"$u")"
      refused=false; jqf -e 'has("recut_refused_at")' <<<"$state" >/dev/null && refused=true
      if [[ "$refused" == true ]] && ! size_recut_has_children "$state"; then
        refusal_reason="$(jqf -r '.recut_refused_reason // empty' <<<"$state")"
        [[ -n "$refusal_reason" ]] || refusal_reason="recut refused without child tickets"
        refusal_at="$(jqf -r '.recut_refused_at // "unknown"' <<<"$state")"
        size_recut_refusal_alert "$id" "$issue" "$refusal_reason" "size-recut-refused:$id:$issue:$refusal_at"
      fi
      if [[ "$refused" == true ]] && (( rt > SIZE_RECUT_RESUME_MAX )); then
        sizes="$(size_recut_sizes "$u")"
        estimate="${sizes% *}"
        waived="$(jqf -r '.size_waiver.max_lines | select(type == "number") // empty' <<<"$u")"
        if [[ "$estimate" =~ ^[0-9]+$ && "$waived" =~ ^[0-9]+$ ]] && (( estimate <= waived )); then
          set_unit "$id" "$(hist size-recut-resumed "issue #$issue returned to implementation under supervisor size waiver ($estimate <= $waived lines)") | .stage=\"implement-pending\" | .note=null | .size_recut_roundtrips=0 | del(.size_recut_pending)$resume_blocker_cleanup"
          say "size-recut-cap unit=$id issue=#$issue: size waiver $waived covers estimate $estimate; resumed and reset round trips"
          continue
        fi
        limit="$(size_admission_limit_for "$u")"
        set_unit "$id" ".size_recut_roundtrips = $rt"
        to_supervisor "$id" "recut refused $rt times; size estimate $estimate > limit $limit" \
          'Stop size-recut loop' "recut refused $rt times" "$estimate lines over $limit" '["Resume the unit again at the same scope"]'
        say "size-recut-cap unit=$id issue=#$issue round trip $rt of $SIZE_RECUT_RESUME_MAX: sent to supervisor, not resumed"
        continue
      fi
      extra=""; [[ "$refused" == true ]] && extra=" | .size_recut_roundtrips = $rt"
      set_unit "$id" "$(hist size-recut-resumed "issue #$issue returned to implementation") | .stage=\"implement-pending\" | .note=null | del(.size_recut_pending)$resume_blocker_cleanup$extra"
    elif jqf -e '.state == "needs-recut" and (has("recut_children") or has("recut_refused_at"))' <<<"$state" >/dev/null; then
      # A label-write failure can leave a completed marker in the active
      # queue, whose prefilter will never dispatch it again. Park until the
      # issue state and label are reconciled; automated unit requeue alone
      # would allow the parent to race its already-created children.
      reconcile_note="issue #$issue needs state/label reconciliation before this unit can resume"
      if ! scheduler_size_recut_active "$issue" && [[ "$(jqf -r '.note // ""' <<<"$u")" != "$reconcile_note" ]]; then
        if ! size_recut_has_children "$state"; then
          refusal_reason="$(jqf -r '.recut_refused_reason // empty' <<<"$state")"
          [[ -n "$refusal_reason" ]] || refusal_reason="recut marker has no child tickets"
          refusal_at="$(jqf -r '.recut_refused_at // "state-reconcile"' <<<"$state")"
          size_recut_refusal_alert "$id" "$issue" "$refusal_reason" "size-recut-empty:$id:$issue:$refusal_at"
        fi
        set_unit "$id" "$(hist size-recut-reconcile "issue #$issue has a completed marker but remains needs-recut") | .stage=\"parked\" | .note=$(js "$reconcile_note") | $(park_fields state-reconcile 'the issue state and labels agree')"
        echo "[$STAMP] size-recut issue=#$issue action=parked reason=state-label-reconciliation-required" >> "$A/alerts/events.md"
        say "unit $id parked for issue #$issue recut state/label reconciliation"
      fi
    elif [[ "$(jqf -r '.stage // empty' <<<"$u")" == parked && "$(jqf -r '.note // ""' <<<"$u")" == "issue #$issue recut is on hold" ]]; then
      # The hold is gone and no branch above claimed the state: size-recut-held lifts on its own.
      set_unit "$id" "$(hist_blocked size-recut-unheld '' size-recut-unhold "issue #$issue hold lifted") | .stage=\"blocked-external\" | .note=null | del(.parked_reason, .unpark_condition)"
      say "unit $id recut hold lifted; back to waiting for issue #$issue recut"
    fi
  done
  rm -f -- "$A/.size-recut-cursor"
  scheduler_lock_yield_between_units || return 1
}
