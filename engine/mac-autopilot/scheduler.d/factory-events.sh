factory_events_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

factory_control_action_cli() {
  local operation="$1" script
  shift
  script="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/factory_control_action.py"
  python3 "$script" "$operation" --runtime "${A:-${MAC_AUTOPILOT_RUNTIME_DIR:-}}" \
    --agent-home "$AGENT_HOME" --repo "${REPO:-${SCHEDULER_LIB_REPO:-${ZF_REPO:-}}}" "$@"
}

factory_control_record_action() { factory_control_action_cli record "$@"; }
factory_control_observe_alert() { factory_control_action_cli observe "$@"; }

factory_dispatch_eligible_at() {
  local issue="$1" unit_json="$2" fallback="${3:-}" state_file="$ZF_ISSUE_STATE_DIR/$1.json" eligible=""
  eligible="$fallback"
  [[ -n "$eligible" ]] || eligible="$(jq -r '.factory_eligible_at // empty' <<<"$unit_json" 2>/dev/null)" || eligible=""
  if [[ -z "$eligible" && -r "$state_file" ]]; then
    eligible="$(jq -r 'if .state == "ready-for-agent" then (.state_changed_at // "") else "" end' "$state_file" 2>/dev/null)" || eligible=""
  fi
  if [[ -z "$eligible" ]]; then
    eligible="$(jq -r '[.history[]? | select((.stage // "") | test("^(implement|repair|review|rereview)-pending$")) | .at // empty] | last // empty' <<<"$unit_json" 2>/dev/null)" || eligible=""
  fi
  [[ -n "$eligible" ]] || eligible="$fallback"
  [[ -z "$eligible" ]] || printf '%s' "$eligible"
}

factory_dispatch_decision_row() {
  local issue="$1" unit="$2" eligible_at="$3" decided_at="$4" result="$5" refusal="$6" blocker="$7" worker_id="$8" started_at="$9" repo="${REPO:-${SCHEDULER_LIB_REPO:-${ZF_REPO:-}}}"
  jq -cn --arg repo "$repo" --arg issue "$issue" --arg unit "$unit" --arg eligible "$eligible_at" \
    --arg decided "$decided_at" --arg result "$result" --arg refusal "$refusal" --arg blocker "$blocker" \
    --arg worker "$worker_id" --arg started "$started_at" \
    '{schema_version:1,record_type:"event",event_type:"factory.dispatch.decision",ts:$decided,repo:$repo,
      issue_id:($issue|tonumber),unit_id:$unit,eligible_at:(if $eligible == "" then null else $eligible end),
      decided_at:$decided,result:$result,refusal:(if $refusal == "" then null else $refusal end),
      blocker:(if $blocker == "" then null else $blocker end),worker_id:(if $worker == "" then null else $worker end),
      started_at:(if $started == "" then null else $started end),
      event_id:([$issue,$unit,$decided,$result,$refusal,$blocker,$worker,$started] | join("|"))}'
}

factory_dispatch_record_decision() {
  local unit_json="$1" result="$2" refusal="${3:-}" blocker="${4:-}" worker_id="${5:-}" started_at="${6:-}" decided_at="${7:-}"
  local issue unit eligible_at row
  issue="$(jq -r '.issue // empty | tostring' <<<"$unit_json")" || return 1
  [[ "$issue" =~ ^[1-9][0-9]*$ ]] || return 0
  unit="$(jq -r '.id // empty' <<<"$unit_json")" || return 1
  [[ -n "$unit" ]] || return 0
  [[ -n "$decided_at" ]] || decided_at="$(factory_events_now)" || return 1
  eligible_at="$(factory_dispatch_eligible_at "$issue" "$unit_json")" || return 1
  row="$(factory_dispatch_decision_row "$issue" "$unit" "$eligible_at" "$decided_at" "$result" "$refusal" "$blocker" "$worker_id" "$started_at")" || return 1
  if ! declare -F efficiency_metrics_append_rows >/dev/null; then
    source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/efficiency-metrics-sink.sh" || return 1
  fi
  efficiency_metrics_append_rows "$row"
}

factory_dispatch_record_unit_decision() {
  local unit_id="$1" result="$2" refusal="${3:-}" blocker="${4:-}" worker_id="${5:-}" started_at="${6:-}" decided_at="${7:-}" unit_json
  unit_json="$(jq -c --arg id "$unit_id" '[.units[] | select(.id == $id)][0] // empty' "$UNITS" 2>/dev/null)" || return 1
  [[ -n "$unit_json" ]] || return 0
  factory_dispatch_record_decision "$unit_json" "$result" "$refusal" "$blocker" "$worker_id" "$started_at" "$decided_at"
}

factory_dispatch_record_gate() {
  local unit_id="$1" gate="$2" unit_json result=refused refusal="$2" blocker=""
  unit_json="$(jq -c --arg id "$unit_id" '[.units[] | select(.id == $id)][0] // empty' "$UNITS" 2>/dev/null)" || return 1
  [[ -n "$unit_json" ]] || return 0
  [[ ! "$gate" =~ ^(dep-marker|blocked-run|blocked-external)$ || "$(jq -r '.stage // empty' <<<"$unit_json")" != blocked-external ]] || return 0
  case "$gate" in
    dep-marker|blocked-run|blocked-external)
      result=blocked
      refusal=""
      blocker="$(jq -r '(.blocked_on // .dep_wait_delivery // .stacked_on // empty) | tostring' <<<"$unit_json")" || blocker=""
      ;;
  esac
  factory_dispatch_record_decision "$unit_json" "$result" "$refusal" "$blocker"
}

factory_stage_transition_row() {
  local unit_json="$1" from="$2" to="$3" reason="$4" actor="$5" at="${6:-}" eligible_override="${7:-}" repo="${REPO:-${SCHEDULER_LIB_REPO:-${ZF_REPO:-}}}"
  local issue unit blocker eligible_at stage_row decision_row rows=""
  [[ "$from" != "$to" ]] || return 0
  issue="$(jq -r '.issue // empty | tostring' <<<"$unit_json")" || return 1
  [[ "$issue" =~ ^[1-9][0-9]*$ ]] || return 0
  unit="$(jq -r '.id // empty' <<<"$unit_json")" || return 1
  [[ -n "$unit" ]] || return 0
  [[ -n "$at" ]] || at="$(factory_events_now)" || return 1
  blocker="$(jq -r '(.blocked_on // .dep_wait_delivery // .stacked_on // empty) | tostring' <<<"$unit_json")" || blocker=""
  stage_row="$(jq -cn --arg repo "$repo" --arg issue "$issue" --arg unit "$unit" \
    --arg from "$from" --arg to "$to" --arg at "$at" --rawfile reason <(printf '%s' "$reason") --arg actor "$actor" \
    '{schema_version:1,record_type:"event",event_type:"factory.stage.transition",ts:$at,repo:$repo,
      issue_id:($issue|tonumber),unit_id:$unit,from:$from,to:$to,at:$at,reason:$reason,actor:$actor,
      event_id:([$issue,$unit,$at,$from,$to] | join("|"))}')" || return 1
  rows+="$stage_row"$'\n'
  if [[ "$to" == blocked-external || "$to" == *-pending ]]; then
    eligible_at="$(factory_dispatch_eligible_at "$issue" "$unit_json" "$eligible_override")" || return 1
    if [[ "$to" == blocked-external ]]; then
      decision_row="$(factory_dispatch_decision_row "$issue" "$unit" "$eligible_at" "$at" blocked "" "$blocker" "" "")" || return 1
    else
      decision_row="$(factory_dispatch_decision_row "$issue" "$unit" "$eligible_at" "$at" eligible "" "" "" "")" || return 1
    fi
    rows+="$decision_row"$'\n'
  fi
  printf '%s' "$rows"
}
