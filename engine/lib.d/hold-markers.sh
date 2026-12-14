hold_marker() {
  printf '<!-- zf-hold-%s %s -->' "$1" "$2"
}


hold_legacy_marker() {
  local marker="$1" legacy_namespace='ve''cta' suffix
  case "$marker" in
    '<!-- zf-hold-scheduler-handoff '*)
      suffix="${marker#*scheduler-handoff }"
      printf '<!-- %s-scheduler-handoff %s' "$legacy_namespace" "$suffix"
      ;;
    '<!-- zf-hold-'*)
      suffix="${marker#<!-- zf-hold-}"
      printf '<!-- %s-hold-%s' "$legacy_namespace" "$suffix"
      ;;
    *) printf '%s' "$marker" ;;
  esac
}


hold_comment_has_marker() {
  local marker="$2" legacy_marker
  legacy_marker="$(hold_legacy_marker "$marker")" || return 1
  jq -e --arg marker "$marker" --arg legacy "$legacy_marker" \
    'any(.comments[]?; ((.body // "") | contains($marker)) or ((.body // "") | contains($legacy)))' \
    <<< "$1" >/dev/null 2>&1
}


hold_comment_has_marker_text() {
  local marker="$2" text="$3" legacy_marker
  legacy_marker="$(hold_legacy_marker "$marker")" || return 1
  jq -e --arg marker "$marker" --arg legacy "$legacy_marker" --arg text "$text" \
    'any(.comments[]?; ((((.body // "") | contains($marker)) or ((.body // "") | contains($legacy))) and ((.body // "") | contains($text))))' \
    <<< "$1" >/dev/null 2>&1
}


hold_durable_record_encoded_from_issue() {
  local n="$1" issue_json="$2" current legacy
  current="<!-- zf-hold-record-v1 issue=$n record="
  legacy="$(hold_legacy_marker "$current")" || return 2
  jq -r --arg current "$current" --arg legacy "$legacy" '
    [.comments[]? | (.body // "")
      | (if contains($current) then split($current)[1]
         elif contains($legacy) then split($legacy)[1]
         else empty end)
      | split(" -->")[0]] | last // empty
  ' <<< "$issue_json"
}
