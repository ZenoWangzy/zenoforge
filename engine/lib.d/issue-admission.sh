roadmap_issue_bypasses_wip_limit() {
  local title="${1,,}" body_file="$2" label issue_labels_json issue_json
  shift 2
  for label in "$@"; do
    case "${label,,}" in founder-test|hotfix|main-red|main-red-incident|main-ci-red|pipeline-system) return 0 ;; esac
  done
  if declare -F is_hotfix_lane_issue >/dev/null 2>&1; then
    issue_labels_json="$(printf '%s\n' "$@" | jq -Rsc 'split("\n") | map(select(length > 0) | {name:.})')" || return 1
    issue_json="$(jq -cn --arg title "$title" --argjson labels "$issue_labels_json" '{title:$title,labels:$labels}')" || return 1
    is_hotfix_lane_issue "$issue_json" && return 0
  fi
  [[ "$title" =~ ^([[:space:]]*\[(main[-[:space:]]red|main[-[:space:]]ci|hotfix|热修)\]|[[:space:]]*(main[-[:space:]]red|main[-[:space:]]ci[[:space:]]red|red[[:space:]]main|repair[[:space:]]main[-[:space:]]red|hotfix:|热修)) ]] && return 0
  sed -n '1,4p' "$body_file" 2>/dev/null | grep -Eiq '^[[:space:]#>*-]*(main[- ]red|main[- ]ci[[:space:]]red|red main|hotfix|热修)([[:space:]:：]|$)'
}

issue_intake_upstream_predicate() {
  cat <<'JQ'
((.footprint_wait_owner // "") == "")
and ((.supervisor_owned // false) != true)
and (((.history // [] | last // {}) as $last
    | $last.stage == "supervisor-escalated"
      and (($last.result // "") | startswith("size admission:"))) | not)
JQ
}

issue_intake_upstream_filter() {
  printf '| select(%s)\n' "$(issue_intake_upstream_predicate)"
}

issue_intake_upstream_count() {
  local units_file="$1"
  if [[ ! -e "$units_file" && ! -L "$units_file" ]]; then
    printf '0\n'
    return 0
  fi
  [[ -r "$units_file" ]] || return 1
  jq "[.units[] | select(.stage | test(\"^(implement|review|rereview|repair)(-pending)?$\")) $(issue_intake_upstream_filter)] | length" \
    "$units_file"
}

issue_intake_upstream_limit() {
  local config_json="$1" max_workers="$2"
  [[ "$max_workers" =~ ^[0-9]+$ ]] || return 2
  jq -r --argjson max_workers "$max_workers" '
    (.issue_intake.max_upstream // (2 * $max_workers)) as $limit
    | if ($limit | type) == "number" and $limit >= 0 and $limit == ($limit | floor) then $limit
      else error("invalid issue_intake.max_upstream") end
  ' <<< "$config_json"
}

issue_intake_admission_lock_take() {
  local fd_var="$1" wait_seconds="$2" fd status
  [[ "$wait_seconds" =~ ^[0-9]+$ ]] || return 2
  mkdir -p -- "$AGENT_HOME/locks" || return 1
  exec {fd}>"$AGENT_HOME/locks/roadmap-issue-admission.lock" || return 1
  if flock -x -w "$wait_seconds" -E 75 "$fd"; then
    printf -v "$fd_var" '%s' "$fd"
    return 0
  else
    status=$?
  fi
  exec {fd}>&-
  return "$status"
}

issue_intake_admission_lock_release() {
  local fd="$1"
  flock -u "$fd" || return 1
  exec {fd}>&-
}

issue_intake_wip_count() {
  local units_file="$1" ready_issues_json="$2" upstream ready_untracked ready_filter
  jq -e 'type == "array" and all(.[]; (.number | type) == "number" and .number > 0)' \
    <<< "$ready_issues_json" >/dev/null || return 1
  upstream="$(issue_intake_upstream_count "$units_file")" || return 1
  if [[ -e "$units_file" || -L "$units_file" ]]; then
    [[ -r "$units_file" ]] || return 1
    ready_filter="$(cat <<JQ
[\$ready[0][] | .number as \$number
  | select(all(\$units[0].units[]?;
      .issue != \$number
        or (((.stage // "") | test("^(implement|review|rereview|repair)(-pending)?$")) | not)
        or ((($(issue_intake_upstream_predicate)) | not))))]
| length
JQ
)" || return 1
    ready_untracked="$(jq -n --slurpfile units "$units_file" \
      --slurpfile ready <(printf '%s' "$ready_issues_json") "$ready_filter")" || return 1
  else
    ready_untracked="$(jq -r '[.[] | .number] | length' <<< "$ready_issues_json")" || return 1
  fi
  [[ "$upstream" =~ ^[0-9]+$ && "$ready_untracked" =~ ^[0-9]+$ ]] || return 1
  printf '%s\n' "$((upstream + ready_untracked))"
}
