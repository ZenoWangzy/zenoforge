git_fetch_measure_remote_identity() {
  local remote="${1:-}" scheme authority path identity remainder
  [[ -n "$remote" ]] || { printf '?\n'; return 0; }
  remote="${remote%%$'\n'*}"
  remote="${remote%%$'\r'*}"
  remote="${remote%%\#*}"
  if [[ "$remote" =~ ^[A-Za-z][A-Za-z0-9+.-]*:// ]]; then
    scheme="${remote%%://*}"
    scheme="${scheme,,}"
    remainder="${remote#*://}"
    authority="${remainder%%/*}"
    path=""
    [[ "$remainder" != */* ]] || path="/${remainder#*/}"
    authority="${authority##*@}"
    authority="${authority%%\?*}"
    path="${path%%\?*}"
    if [[ -n "$authority" ]]; then
      identity="${authority,,}${path}"
    else
      identity="${scheme}://${path}"
    fi
  elif [[ "$remote" =~ ^[A-Za-z]:[\\/].* ]]; then
    identity="$remote"
  elif [[ "$remote" =~ ^([^/]+@)?(\[[^]]+\]|[^/:]+):(.+)$ ]]; then
    authority="${BASH_REMATCH[2]}"
    path="${BASH_REMATCH[3]%%\?*}"
    identity="${authority,,}/${path}"
  else
    identity="${remote%%\?*}"
    [[ "$identity" != *"://"* && "$identity" != *@* ]] || identity='?'
  fi
  identity="${identity%/}"
  identity="${identity//$'\t'/ }"
  identity="${identity//$'\n'/ }"
  identity="${identity//$'\r'/ }"
  [[ -n "$identity" ]] || identity='?'
  printf '%s\n' "$identity"
}

git_fetch_measure_start() {
  local file="${1:-}" caller="${2:-?}" remote_url="${3:-}" endpoint now
  shift 3
  ZF_GIT_FETCH_MEASURE_TRACE=""
  ZF_GIT_FETCH_MEASURE_FILE="$file"
  [[ -n "$file" ]] || return 0
  ZF_GIT_FETCH_MEASURE_START="${EPOCHREALTIME/./}"
  [[ "$ZF_GIT_FETCH_MEASURE_START" =~ ^[0-9]+$ ]] || return 0
  ZF_GIT_FETCH_MEASURE_CALLER="${caller//$'\t'/ }"
  ZF_GIT_FETCH_MEASURE_REMOTE="$(git_fetch_measure_remote_identity "$remote_url")"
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
    printf '%s\t%s\t%s\tgit fetch\t%s\t%s\t%s\tother\tmiss\t%s\tfetch\t%s\n' \
      "$(date -u +%FT%TZ)" "${unit:-?}" "${ZF_GIT_FETCH_MEASURE_CALLER:-?}" \
      "${ZF_GIT_FETCH_MEASURE_ENDPOINT:-?}" "$status" "$elapsed" "$bytes" \
      "${ZF_GIT_FETCH_MEASURE_REMOTE:-?}" >> "$ZF_GIT_FETCH_MEASURE_FILE" 2>/dev/null || :
  fi
  [[ -z "$trace" ]] || rm -- "$trace" 2>/dev/null || :
  ZF_GIT_FETCH_MEASURE_TRACE=""
  ZF_GIT_FETCH_MEASURE_START=""
}

git_fetch_measure_attempt() {
  local trace_file="$1" stderr_file="$2" dir="$3" caller="$4" status=0 file remote_url=""
  shift 4
  file="${ZF_GIT_MEASURE_FILE:-${ZF_GH_MEASURE_FILE:-}}"
  if [[ -n "$file" ]]; then
    remote_url="$(git -C "$dir" remote get-url origin 2>/dev/null || :)"
  fi
  git_fetch_measure_start "$file" "$caller" "$remote_url" "$@"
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
