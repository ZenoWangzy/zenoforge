source "$(dirname -- "${BASH_SOURCE[0]}")/factory-events.sh"

unit_transition_load() {
  [[ "${UNIT_TRANSITION_POLICY_LOADED:-false}" == true ]] && return 0
  UNIT_TRANSITION_POLICY_LOADED=true
  UNIT_TRANSITION_POLICY_READY=false
  local policy rows kind from to
  policy="${UNIT_TRANSITION_POLICY_FILE:-}"
  if [[ -z "$policy" ]]; then
    policy="$(sched_factory_config_file state/scheduling-policy.json 2>/dev/null)" || policy="$HERE/../state/scheduling-policy.json"
  fi
  [[ -f "$policy" && -r "$policy" ]] || { say "factory=${ZF_FACTORY_NAME:-default} unit transition log off: unreadable policy $policy" || :; return 0; }
  [[ -s "$policy" ]] || { say "factory=${ZF_FACTORY_NAME:-default} unit transition log off: empty policy $policy" || :; return 0; }
  rows="$(jq -r '
    .state_machine as $m
    | (($m.transitions // {} | to_entries[] as $entry | $entry.value[] | ["edge", $entry.key, .] | @tsv),
       ($m.escalation_targets[]? | ["escalation", ., ""] | @tsv),
       ($m.states // {} | to_entries[] | select(.value.legacy == true) | ["legacy", .key, ""] | @tsv),
       ($m.initial_states[]? | ["initial", ., ""] | @tsv))' "$policy" 2>/dev/null)" \
    || { say "factory=${ZF_FACTORY_NAME:-default} unit transition log off: invalid policy $policy" || :; return 0; }
  UNIT_TRANSITION_EDGES=$'\n'
  UNIT_TRANSITION_ESCALATIONS=$'\n'
  UNIT_TRANSITION_LEGACY=$'\n'
  UNIT_TRANSITION_INITIAL=$'\n'
  while IFS=$'\t' read -r kind from to; do
    case "$kind" in
      edge) UNIT_TRANSITION_EDGES+="$from>$to"$'\n' ;;
      escalation) UNIT_TRANSITION_ESCALATIONS+="$from"$'\n' ;;
      legacy) UNIT_TRANSITION_LEGACY+="$from"$'\n' ;;
      initial) UNIT_TRANSITION_INITIAL+="$from"$'\n' ;;
    esac
  done <<< "$rows"
  UNIT_TRANSITION_POLICY_READY=true
}

unit_transition_list_has() {
  [[ "$1" == *$'\n'"$2"$'\n'* ]]
}

unit_transition_declared() {
  local from="$1" to="$2"
  [[ "$from" == "$to" ]] && return 0
  if [[ -z "$from" ]]; then
    unit_transition_list_has "$UNIT_TRANSITION_INITIAL" "$to"
    return $?
  fi
  unit_transition_list_has "$UNIT_TRANSITION_EDGES" "$from>$to" && return 0
  unit_transition_list_has "$UNIT_TRANSITION_ESCALATIONS" "$to" \
    && ! unit_transition_list_has "$UNIT_TRANSITION_LEGACY" "$from"
}

unit_transition_log_pair() {
  local id="$1" from="$2" to="$3" caller="$4" mode="${UNIT_TRANSITION_MODE:-log}"
  if [[ "${UNIT_TRANSITION_POLICY_READY:-false}" != true ]]; then
    if [[ "$mode" == enforce ]]; then
      say "factory=${ZF_FACTORY_NAME:-default} unit-transition refused unit=$id from=$from to=$to caller=$caller policy=unavailable" || :
      return 1
    fi
    return 0
  fi
  unit_transition_declared "$from" "$to" && return 0
  if [[ "$mode" == enforce ]]; then
    say "factory=${ZF_FACTORY_NAME:-default} unit-transition refused unit=$id from=$from to=$to caller=$caller" || :
    return 1
  fi
  say "factory=${ZF_FACTORY_NAME:-default} unit transition undeclared unit=$id from=$from to=$to by=$caller" || :
  return 0
}

unit_task_state_write() {
  local from_stage="$2" old_owner="$3" old_history="$4" unit="$5" payload
  payload="$(jq -cn --arg from_stage "$from_stage" --arg old_owner "$old_owner" --argjson old_history "$old_history" --slurpfile unit <(printf '%s' "$unit") '{unit:$unit[0],from_stage:$from_stage,old_owner:$old_owner,old_history:$old_history}')" || return 1
  printf '%s\n' "$payload" | node "${ZF_ENGINE_DIR:-$ENGINE_ROOT/engine}/task-state.mjs" write-unit-transition "$AGENT_HOME/task-state"
}

unit_task_state_rollback() {
  local snapshots="${1:-}" snapshot status=0
  [[ -n "$snapshots" ]] || return 0
  while IFS= read -r snapshot; do
    [[ -n "$snapshot" ]] || continue
    node "${ZF_ENGINE_DIR:-$ENGINE_ROOT/engine}/task-state.mjs" rollback-transition "$AGENT_HOME/task-state" <<< "$snapshot" || status=1
  done <<< "$snapshots"
  return "$status"
}

unit_transition_observe_ledger() {
  local old_file="$1" candidate="$2" caller="$3" unit_filter="${4:-}" from_override="${5:-}" stage_write="${6:-false}" eligible_override="${7:-}"
  local transitions="" id from to owner64 old_history unit64 kind old_owner unit unit_issue snapshot snapshots="" rows="" reason policy_from transition_at eligible_at current_eligible eligibility_updates="[]" eligibility_tmp transition_status=0 payload
  transitions="$(jq -r --slurpfile next "$candidate" --arg id "$unit_filter" --arg from "$from_override" '
    (.units | INDEX(.id)) as $old_by_id
    | ($next[0].units | INDEX(.id)) as $new_by_id
    | ([.units[] as $old
        | $new_by_id[$old.id] as $new
        | select($new != null)
        | select($id == "" or $old.id == $id)
        | (($old.owner_id // $old.worker_id // "") as $owner
           | if ($owner | type) == "string" and ($owner | length) > 0 then $owner else $old.id end) as $old_owner
        | (($new.owner_id // $new.worker_id // "") as $owner
           | if ($owner | type) == "string" and ($owner | length) > 0 then $owner else $new.id end) as $new_owner
        | (($old.history // []) | length) as $old_history
        | (($new.history // []) | length) as $new_history
        | (($new.history // []) | last // {}) as $last
        | select(($old.stage // "") != ($new.stage // "") or $old_owner != $new_owner
          or ($new_history > $old_history and ($last.decision != null
            or (($last.result // "") as $result | ($result | type) == "string" and ($result | test("supervisor ruling"; "i"))))))
        | {kind:"existing",id:$old.id,from:(if $from != "" then $from else ($old.stage // "") end),
           to:($new.stage // ""),owner64:($old_owner | @base64),old_history:($old_history | tostring),unit64:($new | @base64)}]
       + [$next[0].units[] as $new
          | select($old_by_id[$new.id] == null)
          | select($id == "" or $new.id == $id)
          | {kind:"new",id:$new.id,from:"untracked",to:($new.stage // ""),
             owner64:($new.id | @base64),old_history:"0",unit64:($new | @base64)}])
    | .[]
    | [.kind,.id,.from,.to,.owner64,.old_history,.unit64] | @tsv' "$old_file" 2>/dev/null)" || transition_status=1
  if (( transition_status == 0 )); then
    while IFS=$'\t' read -r kind id from to owner64 old_history unit64; do
      [[ -n "$id" ]] || continue
      unit="$(base64 -d <<<"$unit64")" || { say "factory=${ZF_FACTORY_NAME:-default} task-state unit decode failed unit=$id"; transition_status=1; break; }
      unit_issue="$(jq -r '.issue // empty | tostring' <<<"$unit")" || unit_issue=""
      reason=unit-created
      if [[ "$kind" == existing ]]; then
        reason="$(jq -r 'if ((.history // [] | last // {}).result // "") | tostring | length > 0 then ((.history // [] | last).result | tostring) elif (.blocked_on // null) != null then "dependency-blocked-on-\(.blocked_on | tostring)" else empty end' <<<"$unit")" || reason=""
      fi
      [[ -n "$reason" ]] || reason="$caller"
      if [[ "$from" != "$to" ]]; then
        transition_at="$(factory_events_now)" || { transition_status=1; break; }
        eligible_at=""
        if [[ "$to" == *-pending ]]; then
          [[ -z "$eligible_override" ]] || transition_at="$eligible_override"
          if [[ -n "$eligible_override" ]]; then
            eligible_at="$eligible_override"
          elif [[ "$kind" == new && "$to" == implement-pending ]]; then
            eligible_at="$(factory_dispatch_eligible_at "$unit_issue" "$unit")" || { transition_status=1; break; }
            [[ -n "$eligible_at" ]] || eligible_at="$transition_at"
          else
            eligible_at="$transition_at"
          fi
          current_eligible="$(jq -r '.factory_eligible_at // empty' <<<"$unit")" || current_eligible=""
          if [[ "$unit_issue" =~ ^[1-9][0-9]*$ && -n "$eligible_at" && "$eligible_at" != "$current_eligible" ]]; then
            eligibility_updates="$(jq -cn --slurpfile updates <(printf '%s' "$eligibility_updates") --arg unit "$id" --arg at "$eligible_at" '$updates[0] + [{unit:$unit,at:$at}]')" || { transition_status=1; break; }
          fi
        fi
        local stage_rows
        stage_rows="$(factory_stage_transition_row "$unit" "$from" "$to" "$reason" "$caller" "$transition_at" "$eligible_at")" || { say "factory=${ZF_FACTORY_NAME:-default} stage event preparation failed unit=$id"; transition_status=1; break; }
        rows+="$stage_rows"
      fi
      if [[ "$stage_write" == true ]]; then
        if [[ "$from" != "$to" ]]; then
          if [[ "$kind" != new || "$unit_issue" =~ ^[1-9][0-9]*$ ]]; then
            policy_from="$from"
            [[ "$kind" != new ]] || policy_from=""
            unit_transition_log_pair "$id" "$policy_from" "$to" "$caller" || { transition_status=1; break; }
          fi
        fi
        if [[ "$kind" == existing ]]; then
          old_owner="$(base64 -d <<<"$owner64")" || old_owner="$id"
          snapshot="$(unit_task_state_write "$id" "$from" "$old_owner" "$old_history" "$unit")" || { say "factory=${ZF_FACTORY_NAME:-default} task-state write failed unit=$id stage=$to"; transition_status=1; break; }
          snapshots+="$snapshot"$'\n'
        fi
      fi
    done <<<"$transitions"
  fi
  if (( transition_status == 0 )) && [[ "$eligibility_updates" != "[]" ]]; then
    eligibility_tmp="$(mktemp "${candidate}.eligibility.XXXXXX")" || transition_status=1
    if (( transition_status == 0 )); then
      if ! jq --slurpfile updates <(printf '%s' "$eligibility_updates") '($updates[0] | INDEX(.unit)) as $updates_by_unit | .units |= map(. as $unit | ($updates_by_unit[$unit.id]) as $update | if $update == null then $unit else $unit | .factory_eligible_at = $update.at end)' "$candidate" > "$eligibility_tmp" || ! mv "$eligibility_tmp" "$candidate"; then
        rm -f -- "$eligibility_tmp"
        say "factory=${ZF_FACTORY_NAME:-default} eligibility timestamp update failed"
        transition_status=1
      fi
    fi
  fi
  payload="$(jq -cn --rawfile snapshots <(printf '%s' "$snapshots") --rawfile rows <(printf '%s' "$rows") '{snapshots:$snapshots,rows:$rows}')" || payload='{"snapshots":"","rows":""}'
  printf '%s' "$payload"
  return "$transition_status"
}

unit_transition_load
