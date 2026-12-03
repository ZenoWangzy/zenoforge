roadmap_ledger_add() {
  local ledger="$1" number="$2" lock_file="${3:-$1.lock}" lock_fd
  exec {lock_fd}>"$lock_file" || return 1
  flock -x "$lock_fd" || { exec {lock_fd}>&-; return 1; }
  if ! grep -Fqx -- "$number" "$ledger" 2>/dev/null; then
    if ! (umask 077; printf '%s\n' "$number" >> "$ledger"); then
      flock -u "$lock_fd"; exec {lock_fd}>&-; return 1
    fi
  fi
  local rc
  if chmod 600 "$ledger" 2>/dev/null; then rc=0; else rc=$?; fi
  flock -u "$lock_fd"; exec {lock_fd}>&-
  return "$rc"
}

roadmap_placement_record_file() {
  local number="$1" dir="${ZF_ROADMAP_PLACEMENT_DIR:-${AGENT_HOME:-${TMPDIR:-/tmp}}/night}"
  [[ "$number" =~ ^[1-9][0-9]*$ ]] || return 64
  printf '%s/roadmap-placement-%s.json\n' "$dir" "$number"
}

roadmap_placement_record_read() {
  local file
  file="$(roadmap_placement_record_file "$1")" || return 1
  [[ -r "$file" ]] || return 1
  jq -ce 'select((.issue | type) == "number" and .issue > 0)
    | select(.parent.status == "pending" or .parent.status == "complete")
    | select(.milestone.status == "pending" or .milestone.status == "complete")
    | select(.next_step == "parent" or .next_step == "milestone" or .next_step == "")' "$file"
}

roadmap_placement_records_prune() {
  local dir="${ZF_ROADMAP_PLACEMENT_DIR:-${AGENT_HOME:-${TMPDIR:-/tmp}}/night}" file number record now cutoff last prune_file prune_fd lock_fd
  [[ -d "$dir" ]] || return 0
  now="$(date +%s)" || return 1
  prune_file="$dir/.roadmap-placement-prune.lock"
  if ! { exec {prune_fd}>>"$prune_file"; } 2>/dev/null; then return 0; fi
  if ! flock -n "$prune_fd"; then exec {prune_fd}>&-; return 0; fi
  IFS= read -r last < "$prune_file" || last=""
  if [[ "$last" =~ ^[1-9][0-9]*$ ]] && (( now >= last && now - last < 24 * 60 * 60 )); then
    flock -u "$prune_fd" || true
    exec {prune_fd}>&-
    return 0
  fi
  cutoff=$((now - 90 * 24 * 60 * 60))
  for file in "$dir"/roadmap-placement-*.json; do
    [[ -f "$file" && -r "$file" ]] || continue
    number="${file##*/roadmap-placement-}"
    number="${number%.json}"
    [[ "$number" =~ ^[1-9][0-9]*$ ]] || continue
    if ! { exec {lock_fd}>"$file.lock"; } 2>/dev/null; then continue; fi
    if flock -n "$lock_fd"; then
      record="$(roadmap_placement_record_read "$number" 2>/dev/null)" || record=""
      if [[ -n "$record" ]] && jq -e --argjson issue "$number" --argjson cutoff "$cutoff" '
        .issue == $issue
        and .parent.status == "complete"
        and .milestone.status == "complete"
        and (if (.updated_at | type) == "number" then
          .updated_at > 0 and .updated_at == (.updated_at | floor) and .updated_at <= $cutoff
        else false end)
      ' <<< "$record" >/dev/null 2>&1; then
        rm -- "$file" || {
          flock -u "$lock_fd" || true
          exec {lock_fd}>&-
          flock -u "$prune_fd" || true
          exec {prune_fd}>&-
          return 1
        }
      fi
      flock -u "$lock_fd" || {
        exec {lock_fd}>&-
        flock -u "$prune_fd" || true
        exec {prune_fd}>&-
        return 1
      }
    fi
    exec {lock_fd}>&-
  done
  printf '%s\n' "$now" > "$prune_file" || {
    flock -u "$prune_fd" || true
    exec {prune_fd}>&-
    return 1
  }
  flock -u "$prune_fd" || { exec {prune_fd}>&-; return 1; }
  exec {prune_fd}>&-
}

roadmap_placement_record_write() {
  local number="$1" parent="$2" parent_status="$3" milestone="$4" milestone_status="$5" next_step="$6" status="$7"
  local file tmp
  file="$(roadmap_placement_record_file "$number")" || return 1
  mkdir -p -- "${file%/*}" || return 1
  tmp="$(mktemp "$file.XXXXXX")" || return 1
  if ! jq -cn --argjson issue "$number" --arg parent "$parent" --arg parent_status "$parent_status" \
    --arg milestone "$milestone" --arg milestone_status "$milestone_status" --arg next_step "$next_step" --arg status "$status" \
    '{issue:$issue,parent:{epic:($parent|tonumber?),status:$parent_status},milestone:{name:$milestone,status:$milestone_status},next_step:$next_step,status:$status,updated_at:(now|floor)}' > "$tmp" \
    || ! mv -f -- "$tmp" "$file"; then
    [ ! -e "$tmp" ] || rm -- "$tmp"
    return 1
  fi
  if chmod 600 "$file" 2>/dev/null; then return 0; else return $?; fi
}

roadmap_place_issue() (
  local cache_file="$1" number="$2" issue_json="$3" source="${4:-}" explicit_epic="${5:-}" tree flat existing existing_parent="" selected epic milestone placed_file linked_file sub_issue_id link_out placement parent_done=0 milestone_done=0 status placement_file placement_fd
  [[ "$number" =~ ^[1-9][0-9]*$ && -r "$cache_file" ]] || return 64
  [[ -z "$explicit_epic" || "$explicit_epic" =~ ^[1-9][0-9]*$ ]] || return 64
  placement_file="$(roadmap_placement_record_file "$number")" || return 1
  mkdir -p -- "${placement_file%/*}" || return 1
  exec {placement_fd}>"$placement_file.lock" || return 1
  flock -x "$placement_fd" || return 1
  roadmap_placement_records_prune || return 1
  tree="$(cat -- "$cache_file")" || return 1
  roadmap_tree_is_valid "$tree" || return 1
  flat="$(roadmap_flatten "$tree")" || return 1
  if [[ -n "$explicit_epic" ]]; then
    selected="$(jq -ce --argjson epic "$explicit_epic" '
      [.[] | select(.number == $epic and .depth == 2 and ((.state // "") | ascii_downcase) == "open"
        and (.labels | index("roadmap-epic") != null))][0]
      | select(. != null) | {epic:.number,milestone:.theme_milestone}
    ' <<< "$flat")" || { echo "roadmap: selected route #$explicit_epic is not an open epic" >&2; return 1; }
  fi
  if existing="$(jq -ce --argjson number "$number" '[.[] | select(.number == $number)][0] // empty' <<< "$flat")"; then
    if jq -e 'any(.children[]?; ((.state // "OPEN") | ascii_downcase) == "open")
      or any(.labels[]?; . == "roadmap" or . == "roadmap-theme" or . == "roadmap-epic")' <<< "$existing" >/dev/null; then
      echo "roadmap: refusing to place container #$number as a ticket" >&2
      return 1
    fi
    existing_parent="$(jq -r '.parent // empty' <<< "$existing")" || return 1
    if [[ -z "$explicit_epic" ]]; then
      milestone="$(jq -r '.theme_milestone // empty' <<< "$existing")" || return 1
      if [[ -n "$milestone" && "$(jq -r '.milestone // empty' <<< "$existing")" != "$milestone" ]]; then
        roadmap_placement_record_write "$number" "$existing_parent" complete "$milestone" pending milestone retry || return 1
        if guarded_write gh issue edit "$number" --repo "$REPO" --milestone "$milestone"; then
          :
        else
          status=$?
          roadmap_placement_record_write "$number" "$existing_parent" complete "$milestone" pending milestone retry || true
          return "$status"
        fi
      fi
      if [[ "$existing_parent" =~ ^[1-9][0-9]*$ ]]; then
        roadmap_placement_record_write "$number" "$existing_parent" complete "$milestone" complete "" complete || true
      fi
      return 0
    fi
    if [[ "$existing_parent" == "$explicit_epic" ]]; then
      milestone="$(jq -r '.milestone // empty' <<< "$selected")" || return 1
      if [[ -n "$milestone" && "$(jq -r '.milestone // empty' <<< "$existing")" != "$milestone" ]]; then
        roadmap_placement_record_write "$number" "$existing_parent" complete "$milestone" pending milestone retry || return 1
        if guarded_write gh issue edit "$number" --repo "$REPO" --milestone "$milestone"; then
          :
        else
          status=$?
          roadmap_placement_record_write "$number" "$existing_parent" complete "$milestone" pending milestone retry || true
          return "$status"
        fi
      fi
      roadmap_placement_record_write "$number" "$existing_parent" complete "$milestone" complete "" complete || true
      return 0
    fi
  fi
  placed_file="$cache_file.placed"
  if [[ -z "$explicit_epic" ]] && [ -r "$placed_file" ] && grep -Fqx -- "$number" "$placed_file"; then return 0; fi
  linked_file="$cache_file.linked"
  if [[ -z "$explicit_epic" ]]; then
    [[ "$source" =~ ^[1-9][0-9]*$ ]] || source="$(roadmap_source_issue "$issue_json")"
    selected="$(roadmap_choose_epic "$tree" "$issue_json" "$source")" || return 1
  fi
  if ! jq -e '.epic | type == "number" and . > 0' <<< "$selected" >/dev/null 2>&1; then
    echo "roadmap: no title-topic match for #$number; leaving it unparented for intake triage" >&2
    return 0
  fi
  epic="$(jq -er '.epic | select(type == "number" and . > 0)' <<< "$selected")" || { echo "roadmap: no epic number chosen for #$number" >&2; return 1; }
  milestone="$(jq -r '.milestone // empty' <<< "$selected")" || return 1
  placement="$(roadmap_placement_record_read "$number" 2>/dev/null || true)"
  if [[ -n "$placement" ]] && jq -e --argjson epic "$epic" '.parent.status == "complete" and .parent.epic == $epic' <<< "$placement" >/dev/null 2>&1; then parent_done=1; fi
  if [[ -z "$milestone" ]] || { [[ -n "$placement" ]] && jq -e --arg milestone "$milestone" '.milestone.status == "complete" and .milestone.name == $milestone' <<< "$placement" >/dev/null 2>&1; }; then milestone_done=1; fi
  if [[ -z "$explicit_epic" ]] && grep -Fqx -- "$number" "$linked_file" 2>/dev/null; then parent_done=1; fi
  if (( !parent_done )); then
    roadmap_placement_record_write "$number" "$epic" pending "$milestone" pending parent retry || return 1
    if sub_issue_id="$(gh api "repos/$REPO/issues/$number" --jq '.id | select(type == "number" and . > 0)')"; then
      :
    else
      roadmap_placement_record_write "$number" "$epic" pending "$milestone" pending parent retry || true
      echo "roadmap: could not read the id of #$number" >&2
      return 1
    fi
    [[ "$sub_issue_id" =~ ^[1-9][0-9]*$ ]] || { echo "roadmap: invalid id for #$number" >&2; return 1; }
    if link_out="$(guarded_write gh api "repos/$REPO/issues/$epic/sub_issues" --method POST \
      -F "sub_issue_id=$sub_issue_id" -F replace_parent=true 2>&1)"; then
      :
    else
      status=$?
      printf '%s\n' "$link_out" >&2
      if [[ "$link_out" != *"may not contain duplicate sub-issues"* ]]; then
        roadmap_placement_record_write "$number" "$epic" pending "$milestone" pending parent retry || true
        return "$status"
      fi
    fi
    gh_issue_subissues_invalidate "$REPO" "$epic"
    [[ -z "$existing_parent" || "$existing_parent" == "$epic" ]] || gh_issue_subissues_invalidate "$REPO" "$existing_parent"
    roadmap_ledger_add "$linked_file" "$number" "$placed_file.lock" || return 1
    parent_done=1
    roadmap_placement_record_write "$number" "$epic" complete "$milestone" pending milestone retry || return 1
  fi
  if (( !milestone_done )); then
    if guarded_write gh issue edit "$number" --repo "$REPO" --milestone "$milestone"; then
      :
    else
      status=$?
      roadmap_placement_record_write "$number" "$epic" complete "$milestone" pending milestone retry || true
      return "$status"
    fi
  fi
  roadmap_placement_record_write "$number" "$epic" complete "$milestone" complete "" complete || return 1
  roadmap_ledger_add "$placed_file" "$number" "$placed_file.lock"
)
