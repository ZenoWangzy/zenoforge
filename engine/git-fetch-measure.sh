git_fetch_measure_start() {
  local file="${1:-}" caller="${2:-?}" endpoint now
  shift 2
  ZF_GIT_FETCH_MEASURE_TRACE=""
  ZF_GIT_FETCH_MEASURE_FILE="$file"
  [[ -n "$file" ]] || return 0
  ZF_GIT_FETCH_MEASURE_START="${EPOCHREALTIME/./}"
  [[ "$ZF_GIT_FETCH_MEASURE_START" =~ ^[0-9]+$ ]] || return 0
  ZF_GIT_FETCH_MEASURE_CALLER="${caller//$'\t'/ }"
  printf -v endpoint '%s ' "$@"
  endpoint="${endpoint% }"
  endpoint="${endpoint//$'\t'/ }"
  endpoint="${endpoint//$'\n'/ }"
  ZF_GIT_FETCH_MEASURE_ENDPOINT="$(sed -E 's/[0-9a-f]{40,64}/N/g' <<< "$endpoint")"
  ZF_GIT_FETCH_MEASURE_TRACE="$(mktemp "${TMPDIR:-/tmp}/zf-git-fetch.XXXXXX" 2>/dev/null)" || ZF_GIT_FETCH_MEASURE_TRACE=""
  now="${EPOCHREALTIME/./}"
  [[ "$now" =~ ^[0-9]+$ ]] || ZF_GIT_FETCH_MEASURE_START=""
}

git_fetch_measure_finish() {
  local status="${1:-1}" now bytes=0 elapsed=0 unit trace
  trace="${ZF_GIT_FETCH_MEASURE_TRACE:-}"
  if [[ -n "$trace" && -f "$trace" ]]; then
    bytes="$(wc -c < "$trace" | tr -d '[:space:]')"
  fi
  if [[ -n "${ZF_GIT_FETCH_MEASURE_FILE:-}" && "${ZF_GIT_FETCH_MEASURE_START:-}" =~ ^[0-9]+$ ]]; then
    now="${EPOCHREALTIME/./}"
    if [[ "$now" =~ ^[0-9]+$ ]]; then
      elapsed=$(( (now - ZF_GIT_FETCH_MEASURE_START) / 1000 ))
    fi
    unit="$(sed -n 's#.*/\([^/]*\.\(service\|scope\)\)$#\1#p' /proc/self/cgroup 2>/dev/null | tail -1)"
    printf '%s\t%s\t%s\tgit fetch\t%s\t%s\t%s\tother\tmiss\t%s\tfetch\n' \
      "$(date -u +%FT%TZ)" "${unit:-?}" "${ZF_GIT_FETCH_MEASURE_CALLER:-?}" \
      "${ZF_GIT_FETCH_MEASURE_ENDPOINT:-?}" "$status" "$elapsed" "$bytes" \
      >> "$ZF_GIT_FETCH_MEASURE_FILE" 2>/dev/null || :
  fi
  [[ -z "$trace" ]] || rm -- "$trace" 2>/dev/null || :
  ZF_GIT_FETCH_MEASURE_TRACE=""
  ZF_GIT_FETCH_MEASURE_START=""
}

git_fetch_measure_attempt() {
  local trace_file="$1" stderr_file="$2" dir="$3" caller="$4" status=0
  shift 4
  git_fetch_measure_start "${ZF_GIT_MEASURE_FILE:-${ZF_GH_MEASURE_FILE:-}}" "$caller" "$@"
  if GIT_TRACE_PACKFILE="${ZF_GIT_FETCH_MEASURE_TRACE:-}" GIT_TRACE2_PERF="$trace_file" \
    command timeout -k 10 "${GIT_FETCH_TIMEOUT_SEC:-60}s" git -c http.lowSpeedLimit=1024 -c http.lowSpeedTime=20 \
    -C "$dir" fetch --no-tags -q origin "$@" 2>"$stderr_file"; then
    status=0
  else
    status=$?
  fi
  [ "$status" -eq 137 ] && status=124
  git_fetch_measure_finish "$status"
  return "$status"
}
