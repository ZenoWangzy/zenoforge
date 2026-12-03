batch_state_neutral_band_map() {
  jq -r '
    def state_blocks($body):
      [$body | scan("<!-- zf-batch-state\\s*(\\{.*?\\})\\s*-->") | .[0]] ;
    [ .[] | if type == "array" then .[] else . end
      | select(type == "object" and has("number") and (has("pull_request") | not)) ] as $issues
    | ([$issues[] | select((.body // "") | contains("zf-batch-state"))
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

batch_state_legacy_issues_without_neutral_marker() {
  jq -c '
    def has_neutral_marker: type == "object" and ((.body // "") | contains("zf-batch-state"));
    if type == "array" then
      map(if type == "array" then map(select(has_neutral_marker | not)) else select(has_neutral_marker | not) end)
    else . end
  ' <<< "$1"
}

batch_state_marker_band_map() {
  local neutral_bands legacy_issues legacy_bands
  neutral_bands="$(batch_state_neutral_band_map "$1")" || return 1
  legacy_issues="$(batch_state_legacy_issues_without_neutral_marker "$1")" || return 1
  legacy_bands="$(batch_state_band_map "$legacy_issues")" || return 1
  printf '%s\n%s\n' "$neutral_bands" "$legacy_bands" |
    jq -R -s -r '
      split("\n") | map(select(length > 0)) | unique as $entries
      | ($entries[] | select(startswith("invalid-parent:"))),
        ($entries[] | select(startswith("invalid-parent:") | not))
    '
}
