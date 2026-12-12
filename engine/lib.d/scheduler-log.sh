scheduler_log_lock() {
  local file="$1"
  [[ -z "${SCHEDULER_LOG_LOCK_FD:-}" ]] || return 1
  exec {SCHEDULER_LOG_LOCK_FD}>>"$file.lock" || return 1
  flock -x "$SCHEDULER_LOG_LOCK_FD" || { exec {SCHEDULER_LOG_LOCK_FD}>&-; unset SCHEDULER_LOG_LOCK_FD; return 1; }
}
scheduler_log_unlock() {
  [[ "${SCHEDULER_LOG_LOCK_FD:-}" =~ ^[0-9]+$ ]] || return 0
  flock -u "$SCHEDULER_LOG_LOCK_FD" 2>/dev/null || :
  exec {SCHEDULER_LOG_LOCK_FD}>&-
  unset SCHEDULER_LOG_LOCK_FD
}
scheduler_log_append() {
  local file="$1" line="$2" status=0
  scheduler_log_lock "$file" || return 1
  printf '%s\n' "$line" >> "$file" || status=$?
  if [[ "${RULE_COMMAND:-false}" == true && "$file" == "${LOG:-}" \
    && "$line" == *'supervisor arbitration unit='*'; leaving the unit at supervisor-review' ]]; then
    printf '%s\n' "${line#*] }" >&2 || :
  fi
  scheduler_log_unlock
  return "$status"
}
scheduler_log_tee() {
  local file="$1" status=0
  scheduler_log_lock "$file" || return 1
  tee -a "$file" || status=$?
  scheduler_log_unlock
  return "$status"
}
scheduler_log_capture() {
  local file="$1" status=0 fd logger_pid
  shift
  exec {fd}> >(scheduler_log_tee "$file" >/dev/null) || return 1
  logger_pid=$!
  "$@" >&"$fd" 2>&1 || status=$?
  exec {fd}>&-
  wait "$logger_pid" || return 1
  return "$status"
}
