dispatch_candidate_runnable() {
  local unit="$1" id="$2"
  case "$3" in
    handoff) [[ "$(jqf -r '.hold_handoff_waiting // false' <<<"$unit")" == false ]] || handoff_wait_stale "$id" ;;
    supervisor) [[ "$(jqf -r '.supervisor_owned // false' <<<"$unit")" != true ]] ;;
    advisor) [[ -z "$(jqf -r '.advisor_pid // empty' <<<"$unit")" ]] ;;
    *) return 2 ;;
  esac
}
dispatch_first_runnable_id() {
  local unit id
  while IFS= read -r unit; do
    id="$(jqf -r '.id // empty' <<<"$unit")"
    dispatch_candidate_runnable "$unit" "$id" handoff || continue
    dispatch_candidate_runnable "$unit" "$id" supervisor || continue
    dispatch_candidate_runnable "$unit" "$id" advisor || continue
    printf '%s\n' "$id"
    return 0
  done < <(dispatch_order)
  return 0
}
