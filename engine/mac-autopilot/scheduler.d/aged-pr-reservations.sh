aged_pr_reserved() {
  local pr="${1:-}" issue="${2:-}" file dir="${A:-}/.aged-pr-reservations" value
  [[ -n "${A:-}" && -d "$dir" ]] || return 1
  if [[ "$pr" =~ ^[1-9][0-9]*$ && -e "$dir/pr-$pr.json" ]]; then return 0; fi
  [[ "$issue" =~ ^[1-9][0-9]*$ ]] || return 1
  for file in "$dir"/pr-*.json; do
    [[ -e "$file" ]] || continue
    value="$(jq -r --argjson issue "$issue" '(.issue == $issue or .replacement == $issue) | tostring' "$file" 2>/dev/null)" || return 0
    [[ "$value" != true ]] || return 0
  done
  return 1
}

aged_pr_admission_run() {
  local fd turn_fd rc=0
  if [[ "${AGED_PR_ADMISSION_FD:-}" =~ ^[0-9]+$ ]]; then "$@"; return $?; fi
  [[ -n "${A:-}" && -d "$A" ]] || { "$@"; return $?; }
  exec {turn_fd}>"$A/.aged-pr-admission-turnstile" || return 1
  flock -s -n "$turn_fd" || { exec {turn_fd}>&-; return 1; }
  exec {fd}>"$A/.aged-pr-admission.lock" || { exec {turn_fd}>&-; return 1; }
  flock -s -n "$fd" || { exec {fd}>&-; exec {turn_fd}>&-; return 1; }
  exec {turn_fd}>&-
  local AGED_PR_ADMISSION_FD="$fd"
  "$@" || rc=$?
  exec {fd}>&-
  return "$rc"
}

aged_pr_admission_yield_requested() {
  local fd rc=0
  [[ "${AGED_PR_ADMISSION_FD:-}" =~ ^[0-9]+$ ]] || return 1
  exec {fd}>"$A/.aged-pr-admission-turnstile" || return 0
  flock -s -n "$fd" || rc=$?
  exec {fd}>&-
  [[ "$rc" != 0 ]]
}

aged_pr_wait_for_exclusive() {
  local fd="$1" status=0 limit="${AGED_PR_ADMISSION_WAIT_SECONDS:-}"
  if [[ "$limit" =~ ^[1-9][0-9]*$ ]]; then flock -x -w "$limit" "$fd"; return $?; fi
  until flock -x -w 10 "$fd"; do status=$?; [[ "$status" == 1 ]] || return "$status"; done
}

aged_pr_any_reservation() {
  local file
  for file in "${A:-}/.aged-pr-reservations"/pr-*.json; do [[ ! -f "$file" ]] || return 0; done
  return 1
}

aged_pr_list_reserved() {
  local file pr
  for file in "${A:-}/.aged-pr-reservations"/pr-*.json; do
    [[ -f "$file" ]] || continue
    pr="${file##*/pr-}"; pr="${pr%.json}"
    jqf -e --argjson pr "$pr" 'index($pr) != null' <<<"$1" >/dev/null && return 0
  done
  return 1
}

aged_pr_ci_update() {
  aged_pr_reserved "$1" "" && return 1
  local AGED_PR_CI_GUARDED=true
  ci_update_branch "$@"
}

aged_pr_conflict_resolve() {
  aged_pr_reserved "$2" "" && return 1
  local AGED_PR_CONFLICT_GUARDED=true
  conflict_auto_resolve "$@"
}

aged_pr_admission_child_close() {
  [[ "${AGED_PR_ADMISSION_FD:-}" =~ ^[0-9]+$ ]] || return 0
  eval "exec ${AGED_PR_ADMISSION_FD}>&-"
}

aged_pr_dispatch() {
  local unit="${4:-}" pr issue
  pr="$(unit_field "$unit" '.pr // empty')"
  issue="$(unit_field "$unit" '.issue // empty')"
  if aged_pr_reserved "$pr" "$issue"; then
    say "dispatch held unit=$unit reason=aged-pr-reserved"
    return 1
  fi
  dispatch_start "$@"
}

aged_pr_reservation_files() {
  local file key dir="${A:-}/.aged-pr-reservations"
  [[ -d "$dir" ]] || return 0
  for file in "$dir"/pr-*.json; do
    [[ -f "$file" ]] || continue
    key="${file##*/pr-}"; key="${key%.json}"
    [[ "$key" =~ ^[1-9][0-9]*$ ]] || continue
    printf '%s\t%s\n' "$key" "$file"
  done | LC_ALL=C sort -t $'\t' -k1,1n -k2,2 | cut -f2-
}

aged_pr_recover() {
  local cursor_file="${AGED_PR_RESERVATION_CURSOR_FILE:-${A:-}/.aged-pr-reservations.cursor}" count_file="${AGED_PR_RESERVATION_COUNT_FILE:-${A:-}/aged-pr-reservations.count}"
  local cursor cap file key processed=0 deferred=0 last_key="" failed=false selected=0 record action replacement since oldest_since="" search_needed=false snapshot_failed=false
  local AGED_PR_ISSUE_SEARCH_BATCH=true AGED_PR_ISSUE_SEARCH_READY=false AGED_PR_ISSUE_SEARCH_ROWS=""
  local -a files=()
  [[ -n "${A:-}" ]] || return 0
  cap="${AGED_PR_RESERVATION_BATCH_SIZE:-${AGED_PR_RESERVATION_MAX:-${AGED_PR_MAX:-6}}}"
  [[ "$cap" =~ ^[1-9][0-9]*$ ]] || cap=6
  cursor="$(cat "$cursor_file" 2>/dev/null || true)"
  [[ "$cursor" =~ ^[1-9][0-9]*$ ]] || cursor=""
  while IFS= read -r file; do files+=("$file"); done < <(aged_pr_reservation_files)
  for file in "${files[@]}"; do
    key="${file##*/pr-}"; key="${key%.json}"
    [[ "$key" =~ ^[1-9][0-9]*$ ]] || continue
    [[ -z "$cursor" || "$key" -gt "$cursor" ]] || continue
    (( selected < cap )) || break
    selected=$((selected + 1))
    record="$(jqf -c '{action:(.action // ""),replacement:(.replacement // ""),since:(.since // "")}' "$file" 2>/dev/null)" || break
    action="$(jqf -r .action <<<"$record")"
    replacement="$(jqf -r .replacement <<<"$record")"
    [[ "$action" == reopen ]] || continue
    since="$(jqf -r .since <<<"$record")"
    if [[ ! "$since" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
      if [[ -n "$replacement" ]]; then continue; fi
      break
    fi
    if [[ -z "$oldest_since" || "$since" < "$oldest_since" ]]; then oldest_since="$since"; fi
    if [[ -z "$replacement" ]]; then search_needed=true; fi
  done
  if [[ "$snapshot_failed" != true && "$search_needed" == true ]]; then
    slow_call_yield aged_pr_lifecycle aged_pr_issue_search_snapshot "$oldest_since" || snapshot_failed=true
  fi
  [[ "$snapshot_failed" != true ]] || failed=true
  for file in "${files[@]}"; do
    key="${file##*/pr-}"; key="${key%.json}"
    [[ "$key" =~ ^[1-9][0-9]*$ ]] || continue
    [[ -z "$cursor" || "$key" -gt "$cursor" ]] || continue
    if [[ "$failed" == true ]]; then
      deferred=$((deferred + 1))
      continue
    fi
    if (( processed >= cap )); then
      deferred=$((deferred + 1))
      continue
    fi
    if aged_pr_resume "$file"; then
      processed=$((processed + 1))
      last_key="$key"
    else
      failed=true
      deferred=$((deferred + 1))
      if declare -F say >/dev/null 2>&1; then
        say "aged PR reservation ${file##*/}: retry next tick"
      fi
    fi
  done
  if (( deferred > 0 )) && [[ -n "$last_key" || -n "$cursor" ]]; then
    printf '%s\n' "${last_key:-$cursor}" > "$cursor_file"
  else
    command unlink "$cursor_file" 2>/dev/null || :
  fi
  printf 'processed=%s deferred=%s\n' "$processed" "$deferred" > "$count_file"
  if declare -F say >/dev/null 2>&1; then
    say "aged PR reservations: processed=$processed deferred=$deferred"
  fi
}
