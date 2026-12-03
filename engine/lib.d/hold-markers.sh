hold_marker() {
  printf '<!-- zf-hold-%s %s -->' "$1" "$2"
}


hold_comment_has_marker() {
  local marker="$2" legacy_marker
  case "$marker" in
    '<!-- zf-hold-scheduler-handoff '*) legacy_marker="${marker/<!-- zf-hold-scheduler-handoff/<!-- vecta-scheduler-handoff}" ;;
    '<!-- zf-hold-'*) legacy_marker="${marker/<!-- zf-hold-/<!-- vecta-hold-}" ;;
    *) legacy_marker="$marker" ;;
  esac
  jq -e --arg marker "$marker" --arg legacy "$legacy_marker" \
    'any(.comments[]?; ((.body // "") | contains($marker)) or ((.body // "") | contains($legacy)))' \
    <<< "$1" >/dev/null 2>&1
}


hold_durable_record_encoded_from_issue() {
  local n="$1" issue_json="$2"
  jq -r --arg current "<!-- zf-hold-record-v1 issue=$n record=" \
    --arg legacy "<!-- vecta-hold-record-v1 issue=$n record=" '
    [.comments[]? | (.body // "")
      | (if contains($current) then split($current)[1]
         elif contains($legacy) then split($legacy)[1]
         else empty end)
      | split(" -->")[0]] | last // empty
  ' <<< "$issue_json"
}
