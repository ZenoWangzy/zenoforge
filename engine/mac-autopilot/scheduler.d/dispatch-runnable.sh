dispatch_candidate_runnable() {
  local unit="$1" id="$2" cached=false cached_value=""
  if (($# > 3)); then cached=true; cached_value="$4"; fi
  case "$3" in
    handoff) if [[ "$cached" == true ]]; then [[ "$cached_value" == false ]] || handoff_wait_stale "$id"; else [[ "$(jqf -r '.hold_handoff_waiting // false' <<<"$unit")" == false ]] || handoff_wait_stale "$id"; fi ;;
    supervisor) if [[ "$cached" == true ]]; then [[ "$cached_value" != true ]]; else [[ "$(jqf -r '.supervisor_owned // false' <<<"$unit")" != true ]]; fi ;;
    advisor) if [[ "$cached" == true ]]; then [[ -z "$cached_value" ]]; else [[ -z "$(jqf -r '.advisor_pid // empty' <<<"$unit")" ]]; fi ;;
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
