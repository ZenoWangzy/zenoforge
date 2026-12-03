dispatch_retention_register() {
  local id="$1" dir="$DISPATCH_DIR/.dispatch-retention-candidates"
  [[ "$id" =~ ^[A-Za-z0-9._-]+$ ]] || return 0
  if ! mkdir -p "$dir" 2>/dev/null || ! touch -- "$dir/$id.candidate" 2>/dev/null; then
    rm -f -- "$DISPATCH_DIR/.dispatch-retention-indexed" 2>/dev/null || true
    return 1
  fi
}

dispatch_retention_prune() (
  local now cutoff last_sweep index_ready candidate_dir lock_fd manifest candidate id manifest_id status finished_at log_file orphan_age
  [[ -d "$DISPATCH_DIR" && -d "$LOG_ROOT" ]] || exit 0
  exec {lock_fd}>"$LOG_ROOT/.dispatch-retention-sweep.lock" 2>/dev/null && flock -n "$lock_fd" || exit 0
  now="$(date +%s)"; cutoff=$((now - 30 * 86400))
  candidate_dir="$DISPATCH_DIR/.dispatch-retention-candidates"
  mkdir -p "$candidate_dir" 2>/dev/null || exit 0
  index_ready="$DISPATCH_DIR/.dispatch-retention-indexed"
  if [[ ! -f "$index_ready" ]]; then
    for manifest in "$DISPATCH_DIR"/*.json; do
      [[ -f "$manifest" ]] || continue
      id="${manifest##*/}"; id="${id%.json}"
      dispatch_retention_register "$id" || exit 0
    done
    : > "$index_ready" 2>/dev/null || exit 0
  fi
  last_sweep="$(cat "$LOG_ROOT/.dispatch-retention-sweep" 2>/dev/null || true)"; [[ "${1:-}" == force || ! "$last_sweep" =~ ^[0-9]+$ ]] || (( now - last_sweep >= 86400 )) || exit 0
  while IFS= read -r -d '' candidate; do
    id="${candidate##*/}"; id="${id%.candidate}"
    [[ "$id" =~ ^[A-Za-z0-9._-]+$ ]] || continue
    manifest="$DISPATCH_DIR/$id.json"
    if [[ ! -f "$manifest" ]]; then
      orphan_age="$(stat -c %Y -- "$candidate" 2>/dev/null || true)"
      [[ "$orphan_age" =~ ^[0-9]+$ ]] && (( now - orphan_age >= 86400 )) && rm -f -- "$candidate" || true
      continue
    fi
    IFS=$'\t' read -r manifest_id status finished_at log_file < <(jq -r '[.id // "", .status // "", (try (.finished_at | fromdateiso8601) catch ""), .log_file // ""] | @tsv' "$manifest" 2>/dev/null) || continue
    [[ "$manifest_id" == "$id" ]] || continue
    case "$status" in exited|killed|dispatch-failed) ;; *) continue ;; esac
    [[ "$finished_at" =~ ^[0-9]+$ ]] && (( finished_at < cutoff )) || continue
    rm -f -- "$LOG_ROOT/.dispatch-$id.log" "$LOG_ROOT/.dispatch-$id.prompt" || true
    [[ "$log_file" == "$LOG_ROOT/"* && "${log_file#"$LOG_ROOT/"}" != */* ]] && rm -f -- "$log_file" || true
    rm -f -- "$candidate" || true
  done < <(find "$candidate_dir" -maxdepth 1 -type f -name '*.candidate' -print0 2>/dev/null)
  printf '%s\n' "$now" > "$LOG_ROOT/.dispatch-retention-sweep" 2>/dev/null || true
)
