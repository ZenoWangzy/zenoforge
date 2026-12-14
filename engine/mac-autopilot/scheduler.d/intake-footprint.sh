intake_footprint_snapshot() {
  local tmpdir active active_file owners_file candidates_file fallback_file fallback_input unit index rows
  tmpdir="$(mktemp -d)" || return 1
  active_file="$tmpdir/active-owners.json"
  owners_file="$tmpdir/owners.json"
  candidates_file="$tmpdir/candidates.jsonl"
  fallback_file="$tmpdir/fallback.jsonl"
  fallback_input="$tmpdir/fallback-input"
  active="$(active_footprint_snapshot)" || { rm -rf -- "$tmpdir"; return 1; }
  jqf -c 'map({id,stage,footprint})' <<<"$active" > "$active_file" \
    || { rm -rf -- "$tmpdir"; return 1; }
  jqf -c --argjson queued "$FOOTPRINT_QUEUED_WRITER_STAGES" --slurpfile owners "$active_file" '[.units[]
    | select(.stage as $s | $queued | index($s) != null)
    | select((.supervisor_owned // false) != true)
    | select(.stage != "implement-pending" or (.task // "") != "")
    | select(. as $u | (any($owners[0][]; .id==$u.id) | not))
    | select(((.history // [] | last // {}) as $last
        | $last.stage == "supervisor-escalated"
          and (($last.result // "") | startswith("size admission:"))) | not)
    | select((([.id] | @tsv) | gsub("\u0000"; "")) != "")
    | . as $u
    | (if .footprint_source == "pr-diff" and (.footprint | type) == "array" and (.footprint | length) > 0 then null
       else (try ([.history[]? | select(.stage == "write-end") | .result] | last // null) catch null) end) as $last
    | (if ($last | type) == "string" then try [true, ($last | fromjson)] catch [false, null] else [true, $last] end) as $decoded
    | $decoded[1] as $actual
    | (if $decoded[0] == false then null
       elif .footprint_source == "pr-diff" and (.footprint | type) == "array" and (.footprint | length) > 0 then .footprint
       elif ($actual | type) == "array" and ($actual | length) > 0 then $actual
       elif (try (((.footprint // []) | length) > 0) catch false) then .footprint else null end) as $initial_scope
    | ((.footprint_source == "pr-diff" and (.footprint | type) == "array" and (.footprint | length) > 0)
         or (($actual | type) == "array" and ($actual | length) > 0)) as $preserve
    | (if ($preserve | not) and (if ($initial_scope | type) == "array" then
          any($initial_scope[]; if type == "string" then . == "" or contains("\u0000") else false end)
        else false end) then null else $initial_scope end) as $scope
    | {id: (([.id] | @tsv) | gsub("\u0000"; "")),stage,scope:$scope,
       preserve:$preserve,
       unit:(if $scope == null then $u else null end)}]' "$UNITS" > "$candidates_file" \
    || { rm -rf -- "$tmpdir"; return 1; }
  if jqf -e 'any(.[]; .scope != null and (.preserve | not))' "$candidates_file" >/dev/null; then
    (scheduler_scope_lib selection-scope) || { rm -rf -- "$tmpdir"; return 1; }
  fi
  : > "$fallback_file"
  jqf -c '[to_entries[] | select(.value.scope == null) | {index: .key, unit: .value.unit}]' "$candidates_file" > "$fallback_input" \
    || { rm -rf -- "$tmpdir"; return 1; }
  scheduler_footprint_batch "$fallback_input" > "$fallback_file" \
    || { rm -rf -- "$tmpdir"; return 1; }
  rows="$(jqf -c --slurpfile fallback "$fallback_file" '
    ($fallback | map({key:(.index|tostring),value:.scope}) | from_entries) as $by
    | to_entries | map(.key as $i | .value | if .scope == null then .scope=$by[($i|tostring)] | .preserve=true else . end | del(.unit))' "$candidates_file")" \
    || { rm -rf -- "$tmpdir"; return 1; }
  rows="$(footprint_filter_rows_main "$rows")" || { rm -rf -- "$tmpdir"; return 1; }
  jqf -cn --slurpfile active "$active_file" --slurpfile rows <(printf '%s' "$rows") \
    '$active[0] + [$rows[0][] | {id,stage,footprint:.scope}]' > "$owners_file" \
    || { rm -rf -- "$tmpdir"; return 1; }
  if ! cat "$owners_file"; then rm -rf -- "$tmpdir"; return 1; fi
  rm -rf -- "$tmpdir"
}
intake_footprint_waiters_reconcile() {
  local all="$1" base rows prior='[]' row id stage scope conflict current_owner current_since comparison compare_status
  base="$(jqf -cn --argjson all "$all" --argjson live "$FOOTPRINT_LIVE_WRITER_STAGES" --slurpfile ledger "$UNITS" '
    ($ledger[0].units | map(.id)) as $ids
    | [$all[] as $owner | select(($owner.stage as $s | $live | index($s)) != null or (($ids | index($owner.id)) == null)) | $owner]')" || return 1
  rows="$(jqf -c --argjson queued "$FOOTPRINT_QUEUED_WRITER_STAGES" '[.[] | select(.stage as $s | $queued | index($s) != null)]' <<<"$all")" || return 1
  while IFS= read -r row; do
    [[ -n "$row" ]] || continue
    id="$(jqf -r '.id' <<<"$row")" || return 1
    stage="$(jqf -r '.stage' <<<"$row")" || return 1
    scope="$(jqf -c '.footprint // []' <<<"$row")" || return 1
    if [[ "$stage" == implement-pending || "$stage" == repair-pending ]]; then
      comparison="$(jqf -cn --argjson prior "$prior" --argjson base "$base" '($prior | reverse) + $base')" || return 1
      conflict=''
      if [[ "$comparison" != '[]' && "$scope" != '[]' ]]; then
        if conflict="$(active_footprint_conflict "$scope" "$comparison" "$id")"; then compare_status=0; else compare_status=$?; fi
      else
        compare_status=0
      fi
      current_owner="$(jqf -r --arg id "$id" '[.units[] | select(.id==$id) | .footprint_wait_owner][0] // empty' "$UNITS")" || return 1
      current_since="$(jqf -r --arg id "$id" '[.units[] | select(.id==$id) | .footprint_wait_since][0] // empty' "$UNITS")" || return 1
      if (( compare_status != 0 )); then
        [[ -z "$current_owner" ]] || say "footprint wait retained unit=$id owner=$current_owner compare_error=true"
      elif [[ -n "$conflict" ]]; then
        if [[ "$current_owner" != "$conflict" || ! "$current_since" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T ]]; then
          TICK_FOOTPRINT_WAIT_CACHE_VALID=false
          set_unit "$id" ".footprint_wait_owner=$(js "$conflict") | .footprint_wait_since=$(js "$STAMP")" || return 1
          say "footprint wait restored unit=$id owner=$conflict"
        fi
      elif [[ -n "$current_owner" ]]; then
        TICK_FOOTPRINT_WAIT_CACHE_VALID=false
        set_unit "$id" 'del(.footprint_wait_owner,.footprint_wait_since)' || return 1
        say "footprint wait cleared unit=$id stale_owner=$current_owner no_overlap=true"
      fi
    fi
    prior="$(jqf -cn --argjson prior "$prior" --argjson row "$row" '$prior + [$row]')" || return 1
  done < <(jqf -c '.[]' <<<"$rows")
}
