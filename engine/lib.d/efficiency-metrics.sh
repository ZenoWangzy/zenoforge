efficiency_metrics_append_rows() {
  local rows="${1:-}" first month file lock_fd row status=0 repo="${REPO:-${ZF_REPO:-}}"
  [ -n "$rows" ] || return 0; rows="$(jq -ce --arg repo "$repo" 'if (.repo | type == "string" and length > 0) then . elif $repo != "" then .repo = $repo else error("efficiency event requires repo") end' <<< "$rows")" || return 1
  first="${rows%%$'\n'*}"
  month="$(jq -r '.ts[0:7] // empty' <<< "$first" 2>/dev/null)" || return 1
  [[ "$month" =~ ^[0-9]{4}-[0-9]{2}$ ]] || return 1
  mkdir -p -- "$AGENT_HOME/metrics" || return 1
  chmod 700 -- "$AGENT_HOME/metrics" || return 1
  file="$AGENT_HOME/metrics/efficiency-$month.jsonl"
  exec {lock_fd}>>"$file.lock" || return 1
  flock -x "$lock_fd" || { exec {lock_fd}>&-; return 1; }
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    printf '%s\n' "$row" >> "$file" || { status=1; break; }
  done <<< "$rows"
  [ ! -f "$file" ] || chmod 600 -- "$file" || status=1
  flock -u "$lock_fd" || true
  exec {lock_fd}>&-
  return "$status"
}
