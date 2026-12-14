cpu_snapshot_read() {
  local part minutes seconds fraction first second third fourth
  CPU_SAMPLE_MS=""
  LC_ALL=C times > "$1" || return 1
  { read -r first second && read -r third fourth; } < "$1" || return 1
  CPU_SAMPLE_MS=0
  for part in "$first" "$second" "$third" "$fourth"; do
    if [[ ! "$part" =~ ^([0-9]+)m([0-9]+)\.([0-9]+)s$ ]]; then CPU_SAMPLE_MS=""; return 1; fi
    minutes=${BASH_REMATCH[1]} seconds=${BASH_REMATCH[2]} fraction=${BASH_REMATCH[3]}000
    CPU_SAMPLE_MS=$((CPU_SAMPLE_MS + 10#$minutes * 60000 + 10#$seconds * 1000 + 10#${fraction:0:3}))
  done
}

cpu_snapshot_portable() {
  local path="${A:-${TMPDIR:-/tmp}}/.scheduler-cpu.$BASHPID" rc=0
  cpu_snapshot_read "$path" || rc=$?
  unlink -- "$path" 2>/dev/null || rc=1
  return "$rc"
}

cpu_snapshot() {
  local path
  if [[ ! -d "/proc/$BASHPID/fd" ]]; then cpu_snapshot_portable; return $?; fi
  if [[ "${CPU_PROFILE_PID:-}" != "$BASHPID" ]]; then
    path="${A:-${TMPDIR:-/tmp}}/.scheduler-cpu.$BASHPID"
    if ! exec {CPU_PROFILE_FD}<>"$path"; then CPU_SAMPLE_MS=""; return 1; fi
    if ! unlink -- "$path"; then exec {CPU_PROFILE_FD}>&-; CPU_SAMPLE_MS=""; return 1; fi
    CPU_PROFILE_PID=$BASHPID
  fi
  cpu_snapshot_read "/proc/$BASHPID/fd/$CPU_PROFILE_FD"
}

cpu_delta() {
  CPU_DELTA=unknown
  [[ "${1:-}" =~ ^[0-9]+$ && "${2:-}" =~ ^[0-9]+$ ]] && (( $2 >= $1 )) || return 0
  local ms=$(( $2 - $1 ))
  printf -v CPU_DELTA '%d.%03d' $((ms / 1000)) $((ms % 1000))
}

scheduler_station_cpu_mode() {
  if [[ $# == 0 ]]; then printf 'tick'; return 0; fi
  case "$1" in
    --tick-step)
      case "${2:-}" in
        dispatch_pending|register_new_issues|release_dependency_blocks|aged_pr_lifecycle|dispatch_supervisor_arbiters|refill) printf 'detached-step-%s' "$2" ;;
      esac
      ;;
    --tick-guard-skipped) printf 'tick' ;;
    --refill|--ci-admission|--merge|--harvest-station|--existing-walk|--intake-judge|--release-deps|--dispatch-station) printf '%s' "${1#--}" ;;
  esac
}

scheduler_station_cpu_capture() {
  SCHEDULER_STATION_CPU_STARTED_SECONDS=$SECONDS
  cpu_snapshot_portable && SCHEDULER_STATION_CPU_STARTED_MS="$CPU_SAMPLE_MS" || SCHEDULER_STATION_CPU_STARTED_MS=""
}

scheduler_station_cpu_log() {
  local secs cpu=unknown row
  if [[ "$SCHEDULER_STATION_CPU_STARTED_MS" =~ ^[0-9]+$ ]] && cpu_snapshot_portable; then
    cpu_delta "$SCHEDULER_STATION_CPU_STARTED_MS" "$CPU_SAMPLE_MS"
    cpu="$CPU_DELTA"
  fi
  secs=$((SECONDS - SCHEDULER_STATION_CPU_STARTED_SECONDS))
  row="station-cpu mode=$SCHEDULER_STATION_CPU_MODE secs=$secs cpu=$cpu"
  if declare -F say >/dev/null 2>&1; then
    say "$row" || :
  elif [[ -n "${LOG:-}" ]]; then
    printf '[%s] %s\n' "$STAMP" "$row" >> "$LOG" || :
  fi
  SCHEDULER_STATION_CPU_LOGGED=true
  return 0
}

scheduler_station_cpu_finish() {
  local rc=$?
  if [[ "$SCHEDULER_TICK_CANARY_COMPLETE" == true ]]; then
    bash "$HERE/engine-canary.sh" tick-complete || :
  fi
  if [[ "$SCHEDULER_STATION_CPU_LOGGED" != true ]]; then scheduler_station_cpu_log; fi
  return "$rc"
}
