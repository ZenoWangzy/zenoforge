CG_CPU_SAMPLE_USEC=unknown
CG_CPU_DELTA=unknown
CG_CPU_DELTA_USEC=""
CG_CPU_STAT_PATH=""
TICK_CGROUP_START_USEC=unknown
TICK_CGROUP_PHASE_USEC=0
TICK_CGROUP_PHASE_UNKNOWN=false
TICK_CGROUP_ACTIVE=false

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

cgroup_cpu_stat_path() {
  CG_CPU_STAT_PATH="${ZF_SCHED_CGROUP_CPU_STAT:-}"
  [[ -n "$CG_CPU_STAT_PATH" ]] && return 0
  [[ -r /proc/self/cgroup ]] || return 1
  local line cg_path
  while IFS= read -r line; do
    [[ "$line" == 0::* ]] || continue
    cg_path="${line#0::}"
    cg_path="${cg_path#/}"
    if [[ -n "$cg_path" ]]; then CG_CPU_STAT_PATH="/sys/fs/cgroup/$cg_path/cpu.stat"; else CG_CPU_STAT_PATH=/sys/fs/cgroup/cpu.stat; fi
    return 0
  done 2>/dev/null < /proc/self/cgroup || return 1
  return 1
}

cgroup_cpu_snapshot() {
  CG_CPU_SAMPLE_USEC=unknown
  local line
  cgroup_cpu_stat_path || return 0
  [[ -r "$CG_CPU_STAT_PATH" ]] || return 0
  while IFS= read -r line; do
    if [[ "$line" =~ ^usage_usec[[:space:]]+([0-9]+)$ ]]; then
      CG_CPU_SAMPLE_USEC="${BASH_REMATCH[1]}"
      return 0
    fi
  done 2>/dev/null < "$CG_CPU_STAT_PATH" || :
  return 0
}

cgroup_cpu_delta() {
  CG_CPU_DELTA=unknown
  CG_CPU_DELTA_USEC=""
  [[ "$1" =~ ^[0-9]+$ && "$2" =~ ^[0-9]+$ ]] || return 0
  local before=$((10#$1)) after=$((10#$2)) usec ms
  (( after >= before )) || return 0
  usec=$((after - before))
  ms=$((usec / 1000))
  CG_CPU_DELTA_USEC=$usec
  printf -v CG_CPU_DELTA '%d.%03d' $((ms / 1000)) $((ms % 1000))
}

tick_cgroup_begin() {
  cgroup_cpu_snapshot
  TICK_CGROUP_START_USEC=$CG_CPU_SAMPLE_USEC
  TICK_CGROUP_PHASE_USEC=0
  TICK_CGROUP_PHASE_UNKNOWN=false
  TICK_CGROUP_ACTIVE=true
}

tick_cgroup_phase_add() {
  [[ "$TICK_CGROUP_ACTIVE" == true ]] || return 0
  if [[ "$CG_CPU_DELTA_USEC" =~ ^[0-9]+$ && "$TICK_CGROUP_PHASE_UNKNOWN" == false ]]; then
    TICK_CGROUP_PHASE_USEC=$((TICK_CGROUP_PHASE_USEC + CG_CPU_DELTA_USEC))
  else
    TICK_CGROUP_PHASE_UNKNOWN=true
  fi
}

tick_cgroup_fields() {
  local start_usec="$1" phase_usec="$2" phase_unknown="$3" tick_usec tick_value unphased
  cgroup_cpu_snapshot
  cgroup_cpu_delta "$start_usec" "$CG_CPU_SAMPLE_USEC"
  tick_usec="$CG_CPU_DELTA_USEC"
  tick_value="$CG_CPU_DELTA"
  if [[ ! "$tick_usec" =~ ^[0-9]+$ ]]; then
    printf 'cg_tick=unknown cg_unphased=unknown'
    return 0
  fi
  if [[ "$phase_unknown" != false || ! "$phase_usec" =~ ^[0-9]+$ ]]; then
    printf 'cg_tick=%ss cg_unphased=unknown' "$tick_value"
    return 0
  fi
  unphased=$((tick_usec - phase_usec))
  if (( unphased < 0 )); then
    printf 'cg_tick=%ss cg_unphased=unknown' "$tick_value"
    return 0
  fi
  cgroup_cpu_delta 0 "$unphased"
  printf 'cg_tick=%ss cg_unphased=%ss' "$tick_value" "$CG_CPU_DELTA"
}
