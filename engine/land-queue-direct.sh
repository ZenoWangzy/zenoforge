
queue_lander_process_matches() {
  local pid="$1" expected_ticks="$2" current_ticks
  [[ "$pid" =~ ^[1-9][0-9]*$ && "$expected_ticks" =~ ^[0-9]+$ ]] || return 1
  current_ticks="$(pid_start_id "$pid" 2>/dev/null)" || return 1
  [[ "$current_ticks" == "$expected_ticks" ]]
}

queue_recover_direct_pending() {
  local request pid ticks repo base head main ticket errors=0 recovery_fd scan_pid scan_ticks
  local -a requests=("$@")
  for request in "${requests[@]}"; do
    jq -e '.direct_landing == true and .state == "direct-pending-push"' "$request" >/dev/null 2>&1 || continue
    pid="$(jq -r '.lander_pid' "$request")"
    ticks="$(jq -r '.lander_start_ticks' "$request")"
    queue_lander_process_matches "$pid" "$ticks" && continue
    scan_pid="$pid"
    scan_ticks="$ticks"
    repo="$(jq -r '.worktree' "$request")"
    [[ -d "$repo" ]] || repo="$AGENT_HOME/checkout"
    base="$(jq -r '.base_sha' "$request")"
    head="$(jq -r '.head_sha' "$request")"
    ticket="$(jq -r '.ticket' "$request")"
    if [[ ! -d "$repo" ]] || ! queue_fetch_main "$repo"; then
      errors=$((errors + 1))
      continue
    fi
    main="$(git -C "$repo" rev-parse --verify origin/main^{commit} 2>/dev/null || true)"
    exec {recovery_fd}>"$QUEUE_DIR/allocator.lock" || { errors=$((errors + 1)); continue; }
    if ! flock -x "$recovery_fd"; then
      exec {recovery_fd}>&-
      errors=$((errors + 1))
      continue
    fi
    pid="$(jq -r '.lander_pid // 0' "$request")"
    ticks="$(jq -r '.lander_start_ticks // 0' "$request")"
    if [[ "$pid" != "$scan_pid" || "$ticks" != "$scan_ticks" ]] || \
        ! jq -e --arg pid "$scan_pid" --arg ticks "$scan_ticks" \
        '.direct_landing == true and .state == "direct-pending-push" and (.lander_pid|tostring) == $pid and (.lander_start_ticks|tostring) == $ticks' \
        "$request" >/dev/null 2>&1 || queue_lander_process_matches "$pid" "$ticks"; then
      flock -u "$recovery_fd"
      exec {recovery_fd}>&-
      continue
    fi
    if [[ "$main" =~ ^[0-9a-f]{40}$ ]] && git -C "$repo" merge-base --is-ancestor "$head" "$main" 2>/dev/null; then
      queue_direct_landed "$ticket" "$base" "$head" || errors=$((errors + 1))
    else
      queue_direct_cancel "$ticket" 'interrupted before push reached origin/main' || errors=$((errors + 1))
    fi
    flock -u "$recovery_fd"
    exec {recovery_fd}>&-
  done
  printf '%s\n' "$errors"
}

queue_push_possible() { [[ -r "$QUEUE_DIR/results/$(jq -r '.ticket' "$1")/range" ]]; }

queue_recover_direct_sweep() {
  local row cutoff
  local -a rows=()
  cutoff=$(( $(date +%s) - ${ZF_LAND_QUEUE_DIRECT_MIN_AGE:-600} ))
  while IFS= read -r row; do
    jq -e --argjson cutoff "$cutoff" '.updated_epoch <= $cutoff' "$row" >/dev/null 2>&1 && rows+=("$row")
  done < <(grep -lE '"state": *"direct-pending-push"' "$REQUEST_DIR"/*.json 2>/dev/null || :)
  ((${#rows[@]})) || { echo 0; return 0; }
  queue_recover_direct_pending "${rows[@]}"
}
