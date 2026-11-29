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
  local fd rc=0
  if [[ "${AGED_PR_ADMISSION_FD:-}" =~ ^[0-9]+$ ]]; then "$@"; return $?; fi
  [[ -n "${A:-}" && -d "$A" ]] || { "$@"; return $?; }
  exec {fd}>"$A/.aged-pr-admission.lock" || return 1
  flock -s -n "$fd" || { exec {fd}>&-; return 1; }
  local AGED_PR_ADMISSION_FD="$fd"
  "$@" || rc=$?
  exec {fd}>&-
  return "$rc"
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
