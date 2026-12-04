worker_handoff_retry_fields() {
  local episode reason
  episode="$(unit_field "$1" '.handoff_stale_retry.episode // empty')"; [[ -n "$episode" ]] || return 0
  reason="$(unit_field "$1" '.handoff_stale_retry.reason // empty')"
  printf ' | .history[-1].handoff_episode=%s | .history[-1].retry_attempt=1 | .history[-1].retry_reason=%s | .history[-1].retry_outcome=requeued' "$(js "$episode")" "$(js "$reason")"
}

handle_worker_guard_refusal() { # unit refusal-file head work-type attempt → requeue twice; escalate a third same-head refusal unless delivered
  local unit="$1" refusal_file="$2" head="${3:-}" work_type="${4:-}" attempt="${5:-}" marker signature refusals re pending_stage filter
  re="^non-product-test-guard: refused unit=$unit command=[[:alnum:]_-]+ reason=[[:alnum:]_-]+( path=[^[:space:]]+)? recorded=[01]$"
  marker="$(grep -E "$re" "$refusal_file" 2>/dev/null | tail -n 1 || true)"
  [[ -n "$marker" ]] || return 1
  signature="${marker#* unit=$unit }"; signature="${signature% recorded=*}"
  # A supervisor ruling starts the refusal count over, as it does for stop-loss rounds (stop-loss.sh repair_rounds_since_ruling).
  refusals="$(jqf -r --arg id "$unit" --arg head "$head" '
    [.units[] | select(.id==$id) | (.history // []) as $history
      | ([$history | to_entries[] | select(.value.stage=="repair-delivered" and (.value.head // "")==$head) | .key] | last // -1) as $delivery
      | ([$history | to_entries[] | select(.value.stage | IN("supervisor-arbiter","supervisor-arbiter-round","supervisor-requeue","supervisor-approve","advisor-ruling","review-approve")) | .key] | max // -1) as $ruling
      | [$history | to_entries[] | select(.key > $delivery and .key > $ruling and .value.stage=="worker-guard-refused" and (.value.head // "")==$head)] | length
    ] | first // 0' "$UNITS")"
  filter="$(hist worker-guard-refused "$signature")$(worker_handoff_retry_fields "$unit") | .history[-1].head=$(js "$head")"
  [[ -z "$work_type" ]] || filter+=" | .history[-1].work_type=$(js "$work_type")"
  if [[ -n "$attempt" ]]; then
    filter+=" | .history[-1].attempt=$(js "$attempt") | .history |= map(if .stage == \"write-start\" and .attempt == $(js "$attempt") then . + {worker_guard_refused:true} else . end)"
  fi
  set_unit "$unit" "$filter"
  if (( refusals >= 2 )); then
    to_supervisor "$unit" "test-shim refusal loop after 3 refusals on head ${head:-unknown}: $signature"
  else
    case "$work_type" in
      implement) pending_stage=implement-pending ;;
      repair) pending_stage=repair-pending ;;
      review) pending_stage=review-pending ;;
      rereview) pending_stage=rereview-pending ;;
      *) pending_stage="" ;;
    esac
    [[ -z "$pending_stage" ]] || set_unit "$unit" ".stage=$(js "$pending_stage") | .note=null"
    say "worker-guard-refused unit=$unit $signature${pending_stage:+ requeued=$pending_stage}"
  fi
  return 0
}

handle_worker_rc75() { # unit type log death-json → requeue twice, then stop-loss
  local unit="$1" wtype="$2" lg="$3" death="$4" rc reason streak pending
  rc="$(jqf -r '.rc // empty' <<<"$death")"
  [[ "$rc" == 75 ]] || return 1
  case "$wtype" in
    implement|repair|review|rereview) pending="$wtype-pending" ;;
    *) return 1 ;;
  esac
  reason="$(grep -aE '^(worker: |both backends failed:|no progress for |queued at the capacity gate)' "$lg" 2>/dev/null \
    | tail -1 | sed 's/^worker: //' | tr -d '\r' | cut -c1-200)"
  [[ -n "$reason" ]] || reason="$(jqf -r '.error // empty' <<<"$death")"
  [[ -n "$reason" ]] || reason='no backend could run'
  streak="$(jqf -r --arg id "$unit" '
    [.units[] | select(.id==$id) | (.history // [])] | first // [] | reverse
    | reduce .[] as $event ({n:0,done:false};
        if .done then . elif $event.stage=="worker-rc75" then .n+=1
        elif $event.stage=="write-start" then . else .done=true end) | .n
  ' "$UNITS")"
  streak=$((streak + 1))
  if (( streak >= 3 )); then
    set_unit "$unit" "$(hist worker-rc75 "parked after $streak consecutive rc=75 exits: $reason")$(worker_handoff_retry_fields "$unit") | .worker_death=$death"
    to_supervisor "$unit" "worker rc=75 stop-loss after $streak consecutive exits: $reason"
  else
    set_unit "$unit" "$(hist worker-rc75 "requeue after rc=75 ($streak of 3): $reason")$(worker_handoff_retry_fields "$unit") | .worker_death=$death | .stage=$(js "$pending") | .note=null"
    say "worker rc=75 unit=$unit requeued=$pending reason=$reason"
  fi
  return 0
}

handle_worker_no_output() {
  local w="$1" unit="$2" wtype="$3" lg="$4" pid="$5" head="${6:-}"
  if handle_worker_guard_refusal "$unit" "$lg.guard-refusals" "$head" "$wtype" "${lg##*/}"; then return 0; fi
  handle_worker_rc75 "$unit" "$wtype" "$lg" "$(worker_death_of "$lg")" && return 0
  handle_worker_death "$w" "$unit" "$wtype" "$lg"
}
