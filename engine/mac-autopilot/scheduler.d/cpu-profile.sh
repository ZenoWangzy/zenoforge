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
