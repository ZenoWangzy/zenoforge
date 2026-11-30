gh_fallback_gateway_error() {
  grep -qiE 'HTTP([/][0-9.]+)?[[:space:]]+(502|503|504)([^0-9]|$)' <<< "$1"
}

gh_fallback_graphql_read() {
  local arg query=''
  for arg in "$@"; do [[ "$arg" != query=* ]] || query="${arg#query=}"; done
  query="${query#"${query%%[![:space:]]*}"}"
  case "$query" in query\(*|query\ *|\{*) ;; *) return 1 ;; esac
  [[ "$query" =~ (issue|Issue|pullRequest|PullRequest|search) ]] || return 1
  [[ ! "$query" =~ (^|[^[:alnum:]_])mutation([^[:alnum:]_]|$) ]]
}

gh_fallback_metric() {
  local rows="$1" result="$2" tag="$3" log
  [[ -s "$rows" ]] || return 0
  log="${ZF_GH_MEASURE_FILE:-${AGENT_HOME:-${ZF_HOME:-$HOME/.zenoforge}}/measure/gh-calls.tsv}"
  awk -F '\t' -v OFS='\t' -v result="$result" -v tag="$tag" \
    'NR == 1 { $6=result; if (tag != "") $8=tag; print; exit }' "$rows" >> "$log" 2>/dev/null || :
}

gh_fallback_timeout_fault() {
  local file="$1" detail
  [[ -n "${GH_ENV_FAULT_STAGE:-}" ]] && declare -F record_env_fault >/dev/null || return 0
  detail="$(sed -n 's/ -- treated as an environment fault, not a verdict$//p' "$file" | tail -1)"
  [[ -z "$detail" ]] || record_env_fault env:network-timeout "$GH_ENV_FAULT_STAGE" "${N:-0}" "$detail"
}

gh_fallback_run() (
  local primary="$1" fallback="$2" result=0 stderr attempt=0 gateway=0 delay retry_sleep retry_limit
  local max_attempts="${ZF_GH_RETRY_MAX_ATTEMPTS:-3}" backoff="${ZF_GH_RETRY_BACKOFF_SECONDS:-2}" dir
  shift 2
  if [[ "$max_attempts" =~ ^[0-9]+$ ]]; then
    max_attempts="${max_attempts#"${max_attempts%%[!0]*}"}"
  fi
  if [[ ! "$max_attempts" =~ ^[1-9][0-9]*$ ]]; then
    max_attempts=3
  elif (( ${#max_attempts} > 1 )) || (( max_attempts > 5 )); then
    max_attempts=5
  fi
  [[ "$backoff" =~ ^[0-9]+$ ]] || backoff=2
  backoff="${backoff#"${backoff%%[!0]*}"}"
  [[ -n "$backoff" ]] || backoff=0
  if (( ${#backoff} > 2 )) || (( backoff > 30 )); then backoff=30; fi
  dir="$(mktemp -d)" || return 1
  trap 'rm -rf -- "$dir"' EXIT
  : > "$dir/metrics"
  while :; do
    attempt=$((attempt + 1))
    result=0
    ZF_GH_MEASURE_DEFER_FILE="$dir/metrics" "$primary" "$@" > "$dir/out" 2> "$dir/err" || result=$?
    if (( result == 0 )); then
      gh_fallback_metric "$dir/metrics" 0 ''
      cat "$dir/out"
      cat "$dir/err" >&2
      return 0
    fi
    stderr="$(cat "$dir/err")"
    if gh_fallback_gateway_error "$stderr"; then
      gateway=$((gateway + 1))
      (( gateway < 2 )) || break
    elif (( gateway > 0 || attempt >= max_attempts )) || { (( result != 124 )) && { ! declare -F gh_failure_is_transient >/dev/null || ! gh_failure_is_transient "$stderr"; }; }; then
      gh_fallback_metric "$dir/metrics" "$result" ''
      cat "$dir/out"
      cat "$dir/err" >&2
      if (( result == 124 )) && [[ "$primary" == gh_fallback_cli_attempt ]]; then
        gh_fallback_timeout_fault "$dir/err"
      fi
      return "$result"
    fi
    delay=$((backoff * (1 << (attempt - 1))))
    (( delay <= 30 )) || delay=30
    if declare -F gh_tick_retry_fits >/dev/null && ! gh_tick_retry_fits "$delay"; then
      gh_fallback_metric "$dir/metrics" "$result" ''
      cat "$dir/out"
      cat "$dir/err" >&2
      echo 'gh: skipping read retry because its backoff and bounded attempt would cross the owner-admission deadline' >&2
      return "$result"
    fi
    retry_sleep="$delay"; (( delay == 0 )) || gh_retry_delay_with_jitter "$delay" retry_sleep
    if [[ "$primary" == gh_fallback_cli_attempt ]]; then
      retry_limit="$max_attempts"
      (( retry_limit > attempt )) || retry_limit=$((attempt + 1))
      echo "gh: transient read failed; retrying after ${retry_sleep}s backoff (attempt $((attempt + 1))/$retry_limit): gh $*" >&2
    fi
    sleep "$retry_sleep"
  done
  result=0
  "$fallback" "$@" > "$dir/out" 2> "$dir/fallback-err" || result=$?
  if (( result == 0 )); then
    gh_fallback_metric "$dir/metrics" 0 fallback
    cat "$dir/out"
    cat "$dir/fallback-err" >&2
    return 0
  fi
  gh_fallback_metric "$dir/metrics" "$result" ''
  cat "$dir/err" "$dir/fallback-err" >&2
  return "$result"
)

gh_fallback_cli_attempt() {
  GH_ENV_FAULT_STAGE='' ZF_GH_FALLBACK_ACTIVE=1 ZF_GH_RETRY_MAX_ATTEMPTS=1 ZF_GH_CALLER_OVERRIDE="$ZF_GH_CALLER" gh "$@"
}

gh_fallback_cli_rest() {
  python3 "$(dirname -- "${BASH_SOURCE[0]}")/gh-rest-fallback.py" "$@"
}

gh_fallback_timeout_attempt() {
  local timeout="$1" count="$2"
  shift 2
  local -a options=("${@:1:count}")
  shift "$count"
  ZF_GH_FALLBACK_ACTIVE=1 gh_timeout "${options[@]}" "$timeout" "$@"
}

gh_fallback_timeout_rest() {
  local timeout="$1" count="$2"
  shift 2
  local -a options=("${@:1:count}")
  shift "$count"
  command timeout "${options[@]}" "$timeout" python3 "$(dirname -- "${BASH_SOURCE[0]}")/gh-rest-fallback.py" "$@"
}

gh_fallback_timeout_graphql_rest() {
  local timeout="$1" count="$2"
  shift 2
  local -a options=("${@:1:count}")
  shift "$count"
  command timeout "${options[@]}" "$timeout" python3 "$(dirname -- "${BASH_SOURCE[0]}")/gh-graphql-rest.py" "$@"
}

gh_fallback_external_attempt() {
  local timeout="$1"
  shift
  command timeout "$timeout" gh "$@"
}

gh_fallback_external_rest() {
  local timeout="$1"
  shift
  command timeout "$timeout" python3 "$(dirname -- "${BASH_SOURCE[0]}")/gh-rest-fallback.py" "$@"
}

gh_fallback_external_graphql_rest() {
  local timeout="$1"
  shift
  command timeout "$timeout" python3 "$(dirname -- "${BASH_SOURCE[0]}")/gh-graphql-rest.py" "$@"
}

gh_fallback_graphql_attempt() {
  local fetch="$1"
  shift
  ZF_GH_FALLBACK_ACTIVE=1 ZF_GH_RETRY_MAX_ATTEMPTS=1 ZF_GH_CALLER_OVERRIDE="${ZF_GH_CALLER:-}" "$fetch" "$@"
}

gh_fallback_graphql_rest() {
  shift
  python3 "$(dirname -- "${BASH_SOURCE[0]}")/gh-graphql-rest.py" "$@"
}
