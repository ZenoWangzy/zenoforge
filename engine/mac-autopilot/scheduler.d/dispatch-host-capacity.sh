DISPATCH_HOST_CAPACITY_FAST_ORDERED=''
DISPATCH_HOST_CAPACITY_FAST_COUNT=0
dispatch_host_capacity_fast_skip() {
  local host_blocked="$1" pause_file="$2" footprint_cap_hit="$3" local_refill="$4" units_file="$5" cfg="$6" first_issues="$7" issue_states="$8" pr_rows="$9" candidate_limit="${10}" selection_limit="${11}" station_active="${12}" station_cursor="${13}" station_cursor_file="${14}"
  local candidates id issue row priority_ids count fresh_tokens blocked_dep rounds budget verdict priority_state reporter_label teammate_count priority_labels top_label high_label low_label selected_count cursor metadata_index next_cursor='' ordered
  local -a metadata=()
  DISPATCH_HOST_CAPACITY_FAST_ORDERED=''; DISPATCH_HOST_CAPACITY_FAST_COUNT=0
  [[ "$host_blocked" == true ]] || return 1
  [[ -z "$pause_file" || ! -e "$pause_file" ]] || return 1
  [[ "$footprint_cap_hit" != true ]] || return 1
  if declare -F aged_pr_admission_yield_requested >/dev/null 2>&1 && aged_pr_admission_yield_requested; then return 1; fi
  if declare -F aged_pr_any_reservation >/dev/null 2>&1 && aged_pr_any_reservation; then return 1; fi
  candidates="$(jqf -cr '.units[] | select((.stage // "") | test("-pending$"))' "$units_file")" || return 1
  [[ -n "$candidates" ]] || return 1
  priority_labels="$(jqf -r '[(.intake_priority.labels.top // "priority:top"),(.intake_priority.labels.high // "priority:high"),(.intake_priority.labels.low // "priority:low")] | @tsv' <<<"$cfg")" || return 1
  IFS=$'\t' read -r top_label high_label low_label <<<"$priority_labels"
  if ! jqf -e --arg top_label "$top_label" --arg high_label "$high_label" --arg low_label "$low_label" --argjson first_issues "$first_issues" 'all(.units[] | select((.stage // "") | test("-pending$"));
      .stage == "implement-pending" and (.id | type) == "string" and (.id // "") != "" and (.task // "") != "" and (.branch // "") != ""
      and (.hotpatch // false) != true and (.lane // "") != "direct-main"
      and ((.legacy_direct_main // false) != true or .pr != null)
      and (.implement_provider // "") != "zcode"
      and (.main_red // false) != true and (.critical // false) != true
      and (([.labels[]? | if type == "string" then . else .name // "" end] | index($top_label)) == null)
      and (([.labels[]? | if type == "string" then . else .name // "" end] | index($high_label)) == null)
      and (([.labels[]? | if type == "string" then . else .name // "" end] | index($low_label)) == null)
      and (((.issue as $issue | any($first_issues[] | numbers; . == $issue)) | not))
      and (.dep_wait_delivery // "") == "" and (.self_fix_pending // false) != true
      and (.hold_handoff_waiting // false) != true and (.supervisor_owned // false) != true
      and (.advisor_pid // "") == "")' "$units_file" >/dev/null; then return 1; fi
  priority_state="$(hand_priority_state_file)" || return 1
  priority_ids="$(dispatch_rank_ids "$candidates" urgent "$issue_states" "$pr_rows" "$cfg" "$priority_state")" || return 1
  [[ -z "$priority_ids" ]] || return 1
  reporter_label="$(jqf -r '.reporter_label // empty' "$priority_state")" || return 1
  teammate_count="$(jqf -r '(.teammate_pr_authors // []) | length' "$priority_state")" || return 1
  if ! jqf -se --arg reporter_label "$reporter_label" --argjson teammate_count "$teammate_count" '
      all(.[]; $reporter_label == "" or (((.issue | tostring) | test("^[1-9][0-9]*$")) | not))
      and all(.[]; $teammate_count == 0 or (((.pr | tostring) | test("^[1-9][0-9]*$")) | not))
    ' <<<"$candidates" >/dev/null; then return 1; fi
  declare -F codex_quota_held >/dev/null 2>&1 || return 1
  if codex_quota_held; then
    jqf -e 'all(.units[] | select((.stage // "") | test("-pending$")); .implement_provider == "claude")' "$units_file" >/dev/null || return 1
  fi
  count="$(grep -c . <<<"$candidates" || true)"
  if [[ "$candidate_limit" =~ ^[1-9][0-9]*$ ]] && (( count > candidate_limit )); then
    [[ "$local_refill" != true ]] || return 1
    [[ "$selection_limit" =~ ^[1-9][0-9]*$ ]] || return 1
    priority_ids="$(dispatch_rank_ids "$candidates" normal-rank "$issue_states" "$pr_rows" "$cfg" "$priority_state")" || return 1
    [[ -z "$priority_ids" ]] || return 1
    cursor="$station_cursor"
    ordered="$(jqf -scr --arg cursor "$cursor" --argjson limit "$selection_limit" '
      sort_by(.id // "") as $rows | ($rows | map(.id // "")) as $ids
      | ($ids | index($cursor)) as $cursor_index
      | (if $cursor_index == null then $rows else $rows[$cursor_index:] + $rows[:$cursor_index] end)
      | .[:$limit] | .[]' <<<"$candidates")" || return 1
    selected_count="$(grep -c . <<<"$ordered" || true)"
    if [[ "$station_active" == true ]] && (( selected_count > candidate_limit )); then
      [[ -n "$station_cursor_file" ]] || return 1
      declare -F dispatch_station_advance_cursor_to >/dev/null 2>&1 || return 1
      next_cursor="$(sed -n "$((candidate_limit + 1))p" <<<"$ordered" | jqf -r '.id // empty')" || return 1
      ordered="$(head -n "$candidate_limit" <<<"$ordered")"
    fi
    candidates="$ordered"
    count="$(grep -c . <<<"$candidates" || true)"
  fi
  mapfile -d '' -t metadata < <(dispatch_order_row_stream "$candidates")
  [[ "${#metadata[@]}" == $((count * 14)) ]] || return 1
  for ((metadata_index=0; metadata_index<${#metadata[@]}; metadata_index+=14)); do
    id="${metadata[metadata_index]}"
    issue="${metadata[metadata_index+2]}"
    fresh_tokens="${metadata[metadata_index+12]}"
    row="${metadata[metadata_index+13]}"
    blocked_dep="$(unit_blocked_run_dep "$row")" || return 1
    if [[ "$blocked_dep" =~ ^[0-9]+$ ]] && ! dep_cleared "$row" "$blocked_dep"; then return 1; fi
    rounds="$(loop_rounds "$row")" || return 1
    [[ "$rounds" =~ ^[0-9]+$ ]] || return 1
    (( rounds < LOOP_BREAKER_ROUNDS )) || return 1
    budget="$(ticket_budget_reason "$row" 2>/dev/null || true)"
    [[ -z "$budget" ]] || return 1
    [[ "$fresh_tokens" =~ ^[0-9]+$ ]] || return 1
    verdict="$(token_spend_verdict "$row" "$fresh_tokens")" || return 1
    [[ "$verdict" == ok ]] || return 1
    if [[ "$issue" =~ ^[1-9][0-9]*$ ]] && dispatch_close_merged_pending_unit "$id" "$issue"; then return 1; fi
  done
  higher_priority_waiting normal && return 1
  [[ "$count" =~ ^[1-9][0-9]*$ ]] || return 1
  if [[ -n "$next_cursor" ]]; then dispatch_station_advance_cursor_to "$next_cursor" "$station_cursor_file" || say 'dispatch station cursor update failed'; fi
  for ((metadata_index=0; metadata_index<${#metadata[@]}; metadata_index+=14)); do
    dispatch_why "${metadata[metadata_index]}" host-capacity
  done
  DISPATCH_HOST_CAPACITY_FAST_ORDERED="$candidates"
  DISPATCH_HOST_CAPACITY_FAST_COUNT="$count"
  return 0
}
