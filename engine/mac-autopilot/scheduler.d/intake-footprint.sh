intake_footprint_snapshot() {
  local tmpdir active active_file owners_file candidates_file fallback_file fallback_input scope_file unit index rows
  tmpdir="$(mktemp -d)" || return 1
  active_file="$tmpdir/active-owners.json"
  owners_file="$tmpdir/owners.json"
  candidates_file="$tmpdir/candidates.jsonl"
  fallback_file="$tmpdir/fallback.jsonl"
  fallback_input="$tmpdir/fallback-input"
  scope_file="$tmpdir/scope.json"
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
  jqf -j 'to_entries[] | select(.value.scope == null) | (.key|tostring),"\u0000",(.value.unit|tojson),"\u0000"' "$candidates_file" > "$fallback_input" \
    || { rm -rf -- "$tmpdir"; return 1; }
  while IFS= read -r -d '' index && IFS= read -r -d '' unit; do
    scheduler_footprint "$unit" > "$scope_file" \
      || { rm -rf -- "$tmpdir"; return 1; }
    jqf -cs --argjson index "$index" '{index:$index,scope:.[0]}' "$scope_file" >> "$fallback_file" \
      || { rm -rf -- "$tmpdir"; return 1; }
  done < "$fallback_input"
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
