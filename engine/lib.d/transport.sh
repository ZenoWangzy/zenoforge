_git_fetch_measure_source="$(dirname -- "${BASH_SOURCE[0]}")/../git-fetch-measure.sh"
if [ ! -f "$_git_fetch_measure_source" ]; then
  _git_fetch_measure_source="$(git rev-parse --show-toplevel 2>/dev/null)/engine/git-fetch-measure.sh"
fi
if [ -f "$_git_fetch_measure_source" ]; then
  source "$_git_fetch_measure_source"
fi
unset _git_fetch_measure_source

# _bounded_call_timed_out <detail> -- shared by gh()/git_fetch_bounded()
# below. Always logs loudly to stderr, so a timeout lands in the
# dispatched unit's own journal the same way every other failure here
# does. Additionally files a proper environment-fault ledger entry
# (record_env_fault() further down -- same ledger env:gh-api/env:worktree-
# add/env:git-identity already use) when the calling script has opted in
# by setting GH_ENV_FAULT_STAGE (and, where relevant, $N -- the current
# issue number every single-issue wrapper already carries).
#
# Opted in: run-triage.sh, run-implement.sh, run-recut.sh, run-release.sh
# -- each sets GH_ENV_FAULT_STAGE once near its own top. None of the four
# had ANY failure handling on their later mutating `gh` calls before this
# fix (only their first read, `gh issue view`, already checked itself) --
# the exact shape of a defect already found and fixed once, 2026-09-15,
# for run-advisor.sh alone (its apply_gh_write(), Defect 2, zf-
# advisor-1205: "TLS handshake timeout crashed the whole run under `set
# -e` AFTER the paid-for verdict was already computed, discarding it with
# nothing recorded"). This closes the same gap for its three siblings
# without copying apply_gh_write()'s per-script logic three more times.
#
# NOT opted in: issue-pipeline.sh's own multi-issue tick loop (no `$N` in
# scope across it, and the one place it charges an attempt --
# state_bump_attempts() before an implement dispatch -- is followed only
# by a local systemd-run call, never another `gh` call, so nothing there
# needs a refund; an unhandled failure already aborts the whole tick under
# `set -euo pipefail` into run-tick.sh's scheduler-failed refusal, counter
# + maintainer alert, which is what actually needed fixing -- see run-
# tick.sh's own header) and run-advisor.sh (apply_gh_write() already
# covers every one of its mutating calls end to end, correctly, including
# record_env_fault() and the attempt-refund question -- see its own
# comment; setting GH_ENV_FAULT_STAGE there too would only double-log the
# identical event under a second signature). record_env_fault() itself
# only ever refunds the dispatch-time attempts bump for stage=implement
# (lessons/RULES.md V79, a ticket must never be stuck four times);
# triage/recut/release have no such external pre-charge to refund, so for
# them this is ledger visibility (feeding the same systemic/quarantine
# check env:gh-api already feeds), not a refund.
#
# Accepted trade-off: each of the four scripts' OWN pre-existing initial
# `gh issue view` check already records its own env:gh-api entry on
# failure -- a timeout there now also produces this function's
# env:network-timeout entry, two ledger lines for one event. Suppressing
# that would need GH_ENV_FAULT_STAGE unset for one specific early call and
# set for every later one, i.e. exactly the per-call-site plumbing this
# whole mechanism exists to avoid. Two entries under two signatures cost
# nothing -- env_fault_is_systemic() evaluates each signature
# independently, so neither is double-counted against itself -- and are
# strictly more information, not less.
_bounded_call_timed_out() {
  local detail="$1"
  echo "$detail -- treated as an environment fault, not a verdict" >&2
  if [ -n "${GH_ENV_FAULT_STAGE:-}" ] && declare -F record_env_fault >/dev/null 2>&1; then
    record_env_fault env:network-timeout "$GH_ENV_FAULT_STAGE" "${N:-0}" "$detail"
  fi
}

# Retry only idempotent reads. A timed-out write may have landed before its
# response was lost, so replaying it can duplicate comments or mutations.
# An owner-admission caller may set ZF_GH_CALL_DEADLINE_EPOCH_MS as an
# unexported, dynamically scoped variable. It is an absolute cutoff for the
# parent tick's GH work (already reduced by that caller's dispatch reserve),
# not a child-process timeout setting. Each real attempt is independently
# bounded against the current time; ordinary callers leave it unset.
gh_call_now_ms() {
  local realtime="${EPOCHREALTIME/./}"
  [[ "$realtime" =~ ^[0-9]+$ ]] || return 1
  printf '%s\n' "$((realtime / 1000))"
}

gh_tick_attempt_timeout_sec() {
  local deadline="${ZF_GH_CALL_DEADLINE_EPOCH_MS:-}" now remaining_ms allowed_ms timeout_sec default_timeout
  default_timeout="${GH_CALL_TIMEOUT_SEC:-60}"
  [[ "$default_timeout" =~ ^[1-9][0-9]*$ ]] || default_timeout=60
  [ -z "$deadline" ] && { printf '%s\n' "$default_timeout"; return 0; }
  [[ "$deadline" =~ ^[0-9]+$ ]] || return 1
  now="$(gh_call_now_ms)" || return 1
  remaining_ms=$((deadline - now))
  # Keep timeout's 5s kill grace and 1s process-start/scheduling slack inside
  # the caller's absolute deadline. A one-second GH attempt is the minimum.
  allowed_ms=$((remaining_ms - 6000))
  (( allowed_ms >= 1000 )) || return 1
  timeout_sec=$((allowed_ms / 1000))
  (( timeout_sec > default_timeout )) && timeout_sec="$default_timeout"
  (( timeout_sec > 0 )) || return 1
  printf '%s\n' "$timeout_sec"
}

retry_delay_with_jitter() {
  local delay="$1" lower
  delay=$((10#$delay))
  (( delay > 0 )) || return 2
  (( delay > 30 )) && delay=30
  lower=$(((delay + 1) / 2))
  printf -v "$2" '%d' "$((lower + RANDOM % (delay - lower + 1)))"
}

gh_tick_retry_fits() {
  local backoff_seconds="${1:-2}" deadline="${ZF_GH_CALL_DEADLINE_EPOCH_MS:-}" now remaining_ms
  [ -z "$deadline" ] && return 0
  [[ "$deadline" =~ ^[0-9]+$ ]] || return 1
  now="$(gh_call_now_ms)" || return 1
  remaining_ms=$((deadline - now))
  # After backoff, the next attempt needs a one-second timeout, five-second
  # kill grace, and one-second setup slack.
  (( remaining_ms >= backoff_seconds * 1000 + 7000 ))
}

gh_rate_limit_api_class() {
  local arg api_graphql=0 api_search=0 rate_limit_lookup=0
  case "${1:-}" in
    pr|issue|label) printf 'graphql\n' ;;
    search) printf 'search\n' ;;
    api)
      shift
      for arg in "$@"; do
        case "$arg" in
          rate_limit|*/rate_limit|https://*/rate_limit) printf 'none\n'; return 0 ;;
          graphql|*/graphql|https://*/graphql) api_graphql=1 ;;
          search/*|*/search/*|https://*/search/*) api_search=1 ;;
        esac
        [[ "$arg" == *rateLimit* ]] && rate_limit_lookup=1
      done
      if (( api_graphql )); then
        if (( rate_limit_lookup )); then printf 'none\n'; else printf 'graphql\n'; fi
        return 0
      fi
      (( api_search )) && { printf 'search\n'; return 0; }
      printf 'rest\n'
      ;;
    --version|version|help|-h|--help) printf 'none\n' ;;
    *) printf 'rest\n' ;;
  esac
}

gh_rate_limit_header() {
  local response="$1" name="${2,,}" line value=''
  while IFS= read -r line; do
    line="${line%$'\r'}"
    case "${line,,}" in
      "$name:"*)
        value="${line#*:}"
        value="${value#"${value%%[![:space:]]*}"}"
        value="${value%"${value##*[![:space:]]}"}"
        ;;
    esac
  done <<< "$response"
  [[ -n "$value" ]] && printf '%s\n' "$value"
}

gh_rate_limit_marker() {
  [[ -n "${AGENT_HOME:-}" && "$1" =~ ^[A-Za-z][A-Za-z0-9_-]*$ ]] || return 1
  printf '%s/gh-rate-limit-until.%s\n' "${AGENT_HOME%/}" "$1"
}

gh_rate_limit_active() {
  local marker reset_epoch now resource
  local -a resources=("$1")
  [[ "$1" == rest ]] && resources+=(core)
  [[ "$1" =~ ^[A-Za-z][A-Za-z0-9_-]*$ ]] || return 1
  now="$(date +%s)" || return 1
  for resource in "${resources[@]}"; do
    marker="$(gh_rate_limit_marker "$resource")" || continue
    [[ -r "$marker" ]] && IFS= read -r reset_epoch < "$marker" || continue
    [[ "$reset_epoch" =~ ^[0-9]+$ ]] || continue
    if (( reset_epoch > now )); then
      echo "gh: $resource rate-limit backoff active until epoch=$reset_epoch (rc 75)" >&2
      return 0
    fi
  done
  return 1
}

gh_rate_limit_write() {
  local marker tmp
  marker="$(gh_rate_limit_marker "$1")" || return 1
  mkdir -p -- "$AGENT_HOME" 2>/dev/null || return 1
  tmp="$marker.$BASHPID.$RANDOM"
  if ! printf '%s\n' "$2" > "$tmp" || ! mv -f -- "$tmp" "$marker"; then
    rm -f -- "$tmp"
    return 1
  fi
}

# A secondary limit holds the class 60 s, doubling to 600 s while holds repeat. The length is the
# marker's second line; readers take line 1 (the epoch) only.
gh_rate_limit_secondary_hold() {
  local api="$1" remaining="${2:-}" retry_after="${3:-}" now until_epoch hold=60 marker old_until old_hold
  now="$(date +%s)" || return 0
  marker="$(gh_rate_limit_marker "$api")" || marker=""
  old_until="$(sed -n 1p "$marker" 2>/dev/null)"
  old_hold="$(sed -n 2p "$marker" 2>/dev/null)"
  [[ "$old_until" =~ ^[0-9]+$ ]] || old_until=0
  [[ "$old_hold" =~ ^[0-9]+$ ]] || old_hold=0
  (( old_until > now )) && return 0
  if [[ "$retry_after" =~ ^[1-9][0-9]*$ ]]; then
    hold=$((10#$retry_after))
    (( hold > 600 )) && hold=600
  elif (( old_hold > 0 && now - old_until < 600 )); then
    hold=$((old_hold * 2))
    (( hold > 600 )) && hold=600
  fi
  until_epoch=$((now + hold))
  if gh_rate_limit_write "$api" "$until_epoch"$'\n'"$hold"; then
    echo "gh: $api secondary rate limit${remaining:+; remaining=$remaining}${retry_after:+; retry-after=$retry_after}; shared backoff ${hold}s until epoch=$until_epoch" >&2
  else
    echo "gh: could not write $api rate-limit backoff marker under AGENT_HOME" >&2
  fi
  return 0
}

gh_rate_limit_handle_failure() {
  local api="$1" error="$2" response="${3:-}" headers now reset_epoch quota remaining resource retry_after
  [[ "$api" =~ ^[A-Za-z][A-Za-z0-9_-]*$ ]] || return 1
  headers="$response"$'\n'"$error"
  resource="$(gh_rate_limit_header "$headers" x-ratelimit-resource)"
  [[ "$resource" =~ ^[A-Za-z][A-Za-z0-9_-]*$ ]] || resource="$api"
  remaining="$(gh_rate_limit_header "$headers" x-ratelimit-remaining)"
  reset_epoch="$(gh_rate_limit_header "$headers" x-ratelimit-reset)"
  retry_after="$(gh_rate_limit_header "$headers" retry-after)"
  if grep -qi 'secondary rate limit' <<< "$headers" || [[ -n "$retry_after" ]]; then
    gh_rate_limit_secondary_hold "$resource" "$remaining" "$retry_after"
    return 0
  fi
  if ! grep -qiE 'API rate limit (already )?exceeded|primary rate limit|rate limit' <<< "$headers" \
    && [[ "$remaining" != 0 ]]; then
    return 1
  fi
  [[ "$remaining" =~ ^[0-9]+$ && "$reset_epoch" =~ ^[0-9]+$ ]] || {
    quota="$(gh_rate_limit_quota "$resource")" || return 1
    read -r remaining reset_epoch <<< "$quota"
  }
  if [[ "$remaining" =~ ^[0-9]+$ ]] && (( remaining > 0 )); then
    return 0
  fi
  [[ "$remaining" == 0 && "$reset_epoch" =~ ^[0-9]+$ ]] || return 1
  now="$(date +%s)" || return 1
  (( reset_epoch > now )) || return 1
  gh_rate_limit_write "$resource" "$reset_epoch" || {
    echo "gh: could not write $resource rate-limit backoff marker under AGENT_HOME" >&2
    return 0
  }
  echo "gh: $resource primary rate limit exhausted; shared backoff until epoch=$reset_epoch" >&2
  return 0
}

_gh_api_conditional_call() {
  local attempt_timeout="$1" stderr_file="$2" cache_file="$3" cache_key="$4"
  local cached_key="" etag="" response_file response status code body cache_tmp cache_snapshot cache_remainder current_cached_key current_cached_etag cached_body
  shift 4
  response_file="$(mktemp)" || return 1
  if [[ -r "$cache_file" ]]; then
    IFS= read -r cached_key < "$cache_file" || cached_key=""
    [[ "$cached_key" != "$cache_key" ]] || etag="$(sed -n '2p' "$cache_file")"
  fi
  local -a cond=(--include)
  [[ -z "$etag" ]] || cond+=(--header "If-None-Match: $etag")
  if command timeout --kill-after=5s "${attempt_timeout}s" gh "$@" "${cond[@]}" >"$response_file" 2>"$stderr_file"; then status=0; else status=$?; fi
  response="$(cat "$response_file"; rm -f -- "$response_file"; printf '\001')"
  response="${response%$'\001'}"; response="${response//$'\r'/}"
  GH_RATE_LIMIT_RESPONSE="$response"
  code="${response%%$'\n'*}"; code="${code#* }"; code="${code%% *}"
  body="$(printf '%s' "$response" | sed -e '1,/^$/d'; printf '\001')"; body="${body%$'\001'}"
  if [[ "$code" == 304 ]]; then
    if [[ -r "$cache_file" ]]; then
      cache_snapshot="$(cat "$cache_file"; printf '\001')"
      cache_snapshot="${cache_snapshot%$'\001'}"
      current_cached_key="${cache_snapshot%%$'\n'*}"
      cache_remainder="${cache_snapshot#*$'\n'}"
      current_cached_etag="${cache_remainder%%$'\n'*}"
      cached_body="$(printf '%s' "$cache_snapshot" | sed -e '1,3d'; printf '\001')"
      cached_body="${cached_body%$'\001'}"
      if [[ -n "$etag" && "$current_cached_key" == "$cache_key" && "$current_cached_etag" == "$etag" && -n "$cached_body" ]]; then
        printf '%s' "$cached_body"
        : > "$stderr_file"
        return 0
      fi
    fi
    response_file="$(mktemp)" || return 1
    : > "$stderr_file"
    if command timeout --kill-after=5s "${attempt_timeout}s" gh "$@" --include >"$response_file" 2>"$stderr_file"; then status=0; else status=$?; fi
    response="$(cat "$response_file"; rm -f -- "$response_file"; printf '\001')"
    response="${response%$'\001'}"; response="${response//$'\r'/}"
    GH_RATE_LIMIT_RESPONSE="$response"
    code="${response%%$'\n'*}"; code="${code#* }"; code="${code%% *}"
    body="$(printf '%s' "$response" | sed -e '1,/^$/d'; printf '\001')"; body="${body%$'\001'}"
  fi
  etag="$(printf '%s' "$response" | sed -n 's/^[Ee][Tt][Aa][Gg]:[[:space:]]*//p' | head -1)"
  if [[ "$status" == 0 && "$code" == 200 ]]; then
    if [[ -n "$etag" ]]; then
      cache_tmp="$(mktemp "$cache_file.XXXXXX" 2>/dev/null)" || cache_tmp=""
      if [[ -n "$cache_tmp" ]]; then
        { printf '%s\n%s\n\n' "$cache_key" "$etag"; printf '%s' "$body"; } > "$cache_tmp" \
          && mv -f -- "$cache_tmp" "$cache_file" || rm -f -- "$cache_tmp"
      fi
    elif [[ "$cached_key" == "$cache_key" ]]; then
      rm -f -- "$cache_file"
    fi
  fi
  printf '%s' "$body"
  return "$status"
}

_gh_cleanup_temp_files() {
  local file
  for file in "$@"; do
    [[ -z "$file" ]] && continue
    rm -f -- "$file"
  done
}

_gh_bounded_capture() {
  local attempt_timeout="$1" stdout_file="$2" stderr_file="$3"
  shift 3
  command timeout --kill-after=5s "${attempt_timeout}s" gh "$@" >"$stdout_file" 2>"$stderr_file"
}

declare -F gh >/dev/null 2>&1 || gh() {
  local status attempt retry_read=0 api_get=0 api_paginate=0 api_include=0 api_conditional_header=0 api_conditional_get=0
  local api_cache_dir="" api_cache_key="" api_cache_hash="" api_cache_file="" stderr_file stderr response_file="" response="" i api_method="" api_fields=0 arg attempt_timeout
  local max_attempts="${ZF_GH_RETRY_MAX_ATTEMPTS:-3}" base_backoff="${ZF_GH_RETRY_BACKOFF_SECONDS:-2}" retry_delay retry_sleep
  local profile_source="" profile_function="" profile_line=0 profile_started_us="" profile_ended_us
  local api_class args=("$@")
  local caller_index=1 caller_source caller_line ZF_GH_CALLER
  while [[ "${FUNCNAME[$caller_index]:-}" == main_gh || "${FUNCNAME[$caller_index]:-}" == guarded_write ]]; do
    caller_index=$((caller_index + 1))
  done
  caller_source="${BASH_SOURCE[$caller_index]:-unknown}"
  caller_line="${BASH_LINENO[$((caller_index - 1))]:-0}"
  caller_source="${caller_source#./}"
  if [[ -n "${ZF_ENGINE_DIR:-}" && "$caller_source" == "${ZF_ENGINE_DIR%/}/"* ]]; then
    caller_source="engine/${caller_source#"${ZF_ENGINE_DIR%/}/"}"
  elif [[ -n "${ZF_REPO_DIR:-}" && "$caller_source" == "${ZF_REPO_DIR%/}/engine/"* ]]; then
    caller_source="${caller_source#"${ZF_REPO_DIR%/}/"}"
  else
    case "$caller_source" in
      engine/*) ;;
      */engine/*) caller_source="engine/${caller_source#*/engine/}" ;;
      *) caller_source="${caller_source##*/}" ;;
    esac
  fi
  ZF_GH_CALLER="${ZF_GH_CALLER_OVERRIDE:-${caller_source}:${caller_line}}"
  export ZF_GH_CALLER
  [[ "${ZF_AGENT_TEST_MODE:-0}" == 1 ]] || gh_budget_sample || :
  if [ "${ZF_PIPELINE_CALL_PROFILE_ENABLED:-0}" = 1 ]; then
    profile_source="${ZF_GH_PROFILE_SOURCE_OVERRIDE:-${BASH_SOURCE[1]:-}}"
    profile_function="${ZF_GH_PROFILE_FUNCTION_OVERRIDE:-${FUNCNAME[1]:-main}}"
    profile_line="${ZF_GH_PROFILE_LINE_OVERRIDE:-${BASH_LINENO[0]:-0}}"
    if [ "$profile_function" = guarded_write ]; then
      profile_source="${BASH_SOURCE[2]:-}"
      profile_function="${FUNCNAME[2]:-main}"
      profile_line="${BASH_LINENO[1]:-0}"
    fi
    profile_source="${profile_source##*/}"
    profile_started_us="${EPOCHREALTIME/./}"
  fi
  api_class="$(gh_rate_limit_api_class "${args[@]}")"
  if gh_rate_limit_active "$api_class"; then
    if [ -n "$profile_started_us" ]; then
      profile_ended_us="${EPOCHREALTIME/./}"
      _call_profile_record gh "$profile_started_us" "$profile_ended_us" 75 \
        "$profile_source" "$profile_function" "$profile_line" "${args[@]}"
    fi
    return 75
  fi
  if [[ "${ZF_GH_FALLBACK_ACTIVE:-0}" != 1 ]] && [[ "${1:-}:${2:-}" =~ ^(issue|pr):(view|list)$ ]]; then
    ZF_GH_PROFILE_SOURCE_OVERRIDE="$profile_source" ZF_GH_PROFILE_FUNCTION_OVERRIDE="$profile_function" ZF_GH_PROFILE_LINE_OVERRIDE="$profile_line" \
      gh_fallback_run gh_fallback_cli_attempt gh_fallback_cli_rest "$@"
    return $?
  elif [[ "${ZF_GH_FALLBACK_ACTIVE:-0}" != 1 && "${1:-}:${2:-}" == api:graphql ]] && gh_fallback_graphql_read "$@"; then
    ZF_GH_RETRY_MAX_ATTEMPTS=1 ZF_GH_PROFILE_SOURCE_OVERRIDE="$profile_source" ZF_GH_PROFILE_FUNCTION_OVERRIDE="$profile_function" ZF_GH_PROFILE_LINE_OVERRIDE="$profile_line" \
      gh_fallback_run gh_fallback_graphql_attempt gh_fallback_graphql_rest gh "$@"
    return $?
  fi
  case "${1:-}:${2:-}" in
    issue:view|issue:list|pr:view|pr:list|pr:checks|pr:diff|pr:status|run:view|run:list|label:list|repo:view|repo:list|workflow:view|workflow:list|release:view|release:list|variable:get|variable:list|auth:status)
      retry_read=1
      ;;
    api:*)
      for ((i = 1; i < ${#args[@]}; i++)); do
        arg="${args[$i]}"
        case "$arg" in
          --method|-X)
            i=$((i + 1))
            api_method="${args[$i]:-}"
            ;;
          --method=*|-X=*) api_method="${arg#*=}" ;;
          -X?*) api_method="${arg#-X}" ;;
          --paginate) api_paginate=1 ;;
          -i|--include|--verbose) api_include=1 ;;
          -H|--header)
            i=$((i + 1))
            case "${args[$i]:-}" in [Ii][Ff]-[Nn][Oo][Nn][Ee]-[Mm][Aa][Tt][Cc][Hh]:*) api_conditional_header=1 ;; esac
            ;;
          -f|--field|-F|--raw-field|--input)
            api_fields=1
            i=$((i + 1))
            ;;
          --field=*|--raw-field=*|--input=*|-f?*|-F?*) api_fields=1 ;;
        esac
      done
      if [ "${api_method^^}" = GET ] || { [ -z "$api_method" ] && [ "$api_fields" -eq 0 ]; }; then
        retry_read=1
        [[ "${args[1]:-}" == graphql ]] || api_get=1
      fi
      ;;
  esac

  if [[ "$api_get" == 1 && "$api_paginate" == 0 && "$api_include" == 0 && "$api_conditional_header" == 0 && "${ZF_AGENT_TEST_MODE:-0}" != 1 ]]; then
    api_cache_dir="${AGENT_HOME:-${TMPDIR:-/tmp}/zenoforge-agent}/state/gh-api-etag"
    if mkdir -p -- "$api_cache_dir" 2>/dev/null; then
      printf -v api_cache_key '%q ' "${args[@]}"
      api_cache_hash="$(printf '%s' "$api_cache_key" | sha256sum 2>/dev/null)" || api_cache_hash="$(printf '%s' "$api_cache_key" | shasum -a 256 2>/dev/null)" || api_cache_hash=""; api_cache_hash="${api_cache_hash%% *}"
      if [[ "$api_cache_hash" =~ ^[[:xdigit:]]{64}$ ]]; then
        api_cache_file="$api_cache_dir/$api_cache_hash.response"
        api_conditional_get=1
      fi
    fi
  fi

  if [[ "$max_attempts" =~ ^[0-9]+$ ]]; then
    max_attempts="${max_attempts#"${max_attempts%%[!0]*}"}"
  fi
  if [[ ! "$max_attempts" =~ ^[1-9][0-9]*$ ]]; then
    max_attempts=3
  elif (( ${#max_attempts} > 1 )) || (( max_attempts > 5 )); then
    max_attempts=5
  fi
  [[ "$base_backoff" =~ ^[0-9]+$ ]] || base_backoff=2
  # Strip leading zeroes before Bash arithmetic (which otherwise parses octal),
  # and compare length first so oversized values cannot overflow the cap.
  base_backoff="${base_backoff#"${base_backoff%%[!0]*}"}"
  [ -n "$base_backoff" ] || base_backoff=0
  if (( ${#base_backoff} > 2 )) || (( base_backoff > 30 )); then base_backoff=30; fi

  if [ "$retry_read" != 1 ]; then
    attempt_timeout="$(gh_tick_attempt_timeout_sec)" || {
      echo 'gh: refusing call because the owner-admission deadline cannot fit one bounded attempt' >&2
      if [ -n "$profile_started_us" ]; then
        profile_ended_us="${EPOCHREALTIME/./}"
        _call_profile_record gh "$profile_started_us" "$profile_ended_us" 124 \
          "$profile_source" "$profile_function" "$profile_line" "${args[@]}"
      fi
      return 124
    }
    stderr_file="$(mktemp)" || return 1
    [ -z "$profile_started_us" ] || profile_started_us="${EPOCHREALTIME/./}"
    if [ "$api_include" = 1 ]; then
      response_file="$(mktemp)" || { _gh_cleanup_temp_files "$stderr_file"; return 1; }
      if _gh_bounded_capture "$attempt_timeout" "$response_file" "$stderr_file" "$@"; then status=0; else status=$?; fi
      response="$(cat "$response_file")"
    elif command timeout --kill-after=5s "${attempt_timeout}s" gh "$@" 2>"$stderr_file"; then
      status=0
    else
      status=$?
    fi
    if [ "${status:-0}" -eq 0 ]; then
      if [ -n "$profile_started_us" ]; then
        profile_ended_us="${EPOCHREALTIME/./}"
        _call_profile_record gh "$profile_started_us" "$profile_ended_us" 0 \
          "$profile_source" "$profile_function" "$profile_line" "${args[@]}"
      fi
      [ "$api_include" = 0 ] || cat "$response_file"
      cat "$stderr_file" >&2
      _gh_cleanup_temp_files "$stderr_file" "$response_file"
      if declare -F ticket_stage_record_gh_write >/dev/null && ! ticket_stage_record_gh_write "$@"; then
        echo "gh: issue #${3:-?} changed stage but transition could not be recorded" >&2
        return 1
      fi
      return 0
    fi
    if [ -n "$profile_started_us" ]; then
      profile_ended_us="${EPOCHREALTIME/./}"
      _call_profile_record gh "$profile_started_us" "$profile_ended_us" "$status" \
        "$profile_source" "$profile_function" "$profile_line" "${args[@]}"
    fi
    stderr="$(cat "$stderr_file")"
    [ "$api_include" = 1 ] && cat "$response_file"
    if gh_rate_limit_handle_failure "$api_class" "$stderr" "$response"; then
      gh_failure_log "$stderr" >&2
      _gh_cleanup_temp_files "$stderr_file" "$response_file"
      return 75
    fi
    gh_failure_log "$stderr" >&2
    _gh_cleanup_temp_files "$stderr_file" "$response_file"
    [ "$status" -eq 124 ] && _bounded_call_timed_out \
      "gh: call timed out after ${attempt_timeout}s: gh $*"
    return "$status"
  fi

  stderr_file="$(mktemp)" || return 1
  for ((attempt = 1; attempt <= max_attempts; attempt++)); do
    [ -z "$profile_started_us" ] || profile_started_us="${EPOCHREALTIME/./}"
    attempt_timeout="$(gh_tick_attempt_timeout_sec)" || {
      _gh_cleanup_temp_files "$stderr_file" "$response_file"
      echo 'gh: refusing read because the owner-admission deadline cannot fit one bounded attempt' >&2
      if [ -n "$profile_started_us" ]; then
        profile_ended_us="${EPOCHREALTIME/./}"
        _call_profile_record gh "$profile_started_us" "$profile_ended_us" 124 \
          "$profile_source" "$profile_function" "$profile_line" "${args[@]}"
      fi
      return 124
    }
    : > "$stderr_file"
    response_file=""
    response=""
    GH_RATE_LIMIT_RESPONSE=""
    [ -z "$profile_started_us" ] || profile_started_us="${EPOCHREALTIME/./}"
    if [ "$api_conditional_get" = 1 ]; then
      response_file="$(mktemp)" || { _gh_cleanup_temp_files "$stderr_file"; return 1; }
      if _gh_api_conditional_call "$attempt_timeout" "$stderr_file" "$api_cache_file" "$api_cache_key" "${args[@]}" >"$response_file"; then status=0; else status=$?; fi
      response="${GH_RATE_LIMIT_RESPONSE:-}"
    else
      response_file="$(mktemp)" || { _gh_cleanup_temp_files "$stderr_file"; return 1; }
      if _gh_bounded_capture "$attempt_timeout" "$response_file" "$stderr_file" "$@"; then status=0; else status=$?; fi
      if [ "$api_include" = 1 ]; then response="$(cat "$response_file")"; fi
    fi
    if [ "$status" -eq 0 ]; then
      if [ -n "$profile_started_us" ]; then
        profile_ended_us="${EPOCHREALTIME/./}"
        _call_profile_record gh "$profile_started_us" "$profile_ended_us" 0 \
          "$profile_source" "$profile_function" "$profile_line" "${args[@]}"
      fi
      cat "$response_file"
      cat "$stderr_file" >&2
      _gh_cleanup_temp_files "$stderr_file" "$response_file"
      return 0
    fi
    if [ -n "$profile_started_us" ]; then
      profile_ended_us="${EPOCHREALTIME/./}"
      _call_profile_record gh "$profile_started_us" "$profile_ended_us" "$status" \
        "$profile_source" "$profile_function" "$profile_line" "${args[@]}"
    fi
    stderr="$(cat "$stderr_file")"
    if gh_rate_limit_handle_failure "$api_class" "$stderr" "$response"; then
      gh_failure_log "$stderr" >&2
      cat "$response_file"
      _gh_cleanup_temp_files "$stderr_file" "$response_file"
      return 75
    fi
    if [ "$attempt" -lt "$max_attempts" ] && { [ "$status" -eq 124 ] || gh_failure_is_transient "$stderr"; }; then
      retry_delay=$((base_backoff * (1 << (attempt - 1))))
      (( retry_delay > 30 )) && retry_delay=30
      if ! gh_tick_retry_fits "$retry_delay"; then
        gh_failure_log "$stderr" >&2
        cat "$response_file"
        _gh_cleanup_temp_files "$stderr_file" "$response_file"
        echo 'gh: skipping read retry because its backoff and bounded attempt would cross the owner-admission deadline' >&2
        echo "gh: transient read failed after $attempt bounded attempt(s): gh $*" >&2
        return "$status"
      fi
      retry_sleep="$retry_delay"; (( retry_delay == 0 )) || retry_delay_with_jitter "$retry_delay" retry_sleep
      echo "gh: transient read failed; retrying after ${retry_sleep}s backoff (attempt $((attempt + 1))/$max_attempts): gh $*" >&2
      _gh_cleanup_temp_files "$response_file"
      response_file=""
      sleep "$retry_sleep"
      continue
    fi
    if [ "$status" -eq 124 ] || gh_failure_is_transient "$stderr"; then
      echo "gh: transient read failed after $attempt bounded attempt(s): gh $*" >&2
    fi
    gh_failure_log "$stderr" >&2
    cat "$response_file"
    _gh_cleanup_temp_files "$stderr_file" "$response_file"
    [ "$status" -eq 124 ] && _bounded_call_timed_out \
      "gh: read timed out after $attempt attempt(s) at ${attempt_timeout}s per attempt: gh $*"
    return "$status"
  done
}

# Preserve older short read deadlines while letting the optional scheduler
# profiler observe the actual bounded GitHub invocation at its callsite.
gh_timeout() {
  local timeout_value profile_source="" profile_function="" profile_line=0
  local profile_started_us="" profile_ended_us status=0 api_class stderr_file stderr api_include=0 response_file="" response="" arg
  local -a timeout_options=()
  while [[ "${1:-}" == -k || "${1:-}" == --kill-after ]]; do
    [ "$#" -ge 2 ] || return 2
    timeout_options+=("$1" "$2")
    shift 2
  done
  [ "$#" -ge 1 ] || return 2
  timeout_value="$1"
  shift
  for arg in "$@"; do
    case "$arg" in -i|--include|--verbose) api_include=1 ;; esac
  done
  if [ "${ZF_PIPELINE_CALL_PROFILE_ENABLED:-0}" = 1 ]; then
    profile_source="${ZF_GH_PROFILE_SOURCE_OVERRIDE:-${BASH_SOURCE[1]:-}}"
    profile_function="${ZF_GH_PROFILE_FUNCTION_OVERRIDE:-${FUNCNAME[1]:-main}}"
    profile_line="${ZF_GH_PROFILE_LINE_OVERRIDE:-${BASH_LINENO[0]:-0}}"
    profile_source="${profile_source##*/}"
    profile_started_us="${EPOCHREALTIME/./}"
  fi
  if [[ "${ZF_GH_FALLBACK_ACTIVE:-0}" != 1 ]] && [[ "${1:-}:${2:-}" =~ ^(issue|pr):(view|list)$ ]]; then
    ZF_GH_RETRY_MAX_ATTEMPTS=1 ZF_GH_PROFILE_SOURCE_OVERRIDE="$profile_source" ZF_GH_PROFILE_FUNCTION_OVERRIDE="$profile_function" ZF_GH_PROFILE_LINE_OVERRIDE="$profile_line" \
      gh_fallback_run gh_fallback_timeout_attempt gh_fallback_timeout_rest "$timeout_value" "${#timeout_options[@]}" "${timeout_options[@]}" "$@"
    return $?
  elif [[ "${ZF_GH_FALLBACK_ACTIVE:-0}" != 1 && "${1:-}:${2:-}" == api:graphql ]] && gh_fallback_graphql_read "$@"; then
    ZF_GH_RETRY_MAX_ATTEMPTS=1 ZF_GH_PROFILE_SOURCE_OVERRIDE="$profile_source" ZF_GH_PROFILE_FUNCTION_OVERRIDE="$profile_function" ZF_GH_PROFILE_LINE_OVERRIDE="$profile_line" \
      gh_fallback_run gh_fallback_timeout_attempt gh_fallback_timeout_graphql_rest "$timeout_value" "${#timeout_options[@]}" "${timeout_options[@]}" "$@"
    return $?
  fi
  [[ "${ZF_AGENT_TEST_MODE:-0}" == 1 ]] || gh_budget_sample || :
  api_class="$(gh_rate_limit_api_class "$@")"
  if gh_rate_limit_active "$api_class"; then
    status=75
  else
    stderr_file="$(mktemp)" || return 1
    if [ "$api_include" = 1 ]; then
      response_file="$(mktemp)" || { rm -f -- "$stderr_file"; return 1; }
      if command timeout "${timeout_options[@]}" "$timeout_value" gh "$@" >"$response_file" 2>"$stderr_file"; then status=0; else status=$?; fi
      response="$(cat "$response_file")"
      cat "$response_file"
    elif command timeout "${timeout_options[@]}" "$timeout_value" gh "$@" 2>"$stderr_file"; then
      status=0
    else
      status=$?
    fi
    if [ "$status" -ne 0 ] && stderr="$(cat "$stderr_file")" && gh_rate_limit_handle_failure "$api_class" "$stderr" "$response"; then
      gh_failure_log "$stderr" >&2
      status=75
    else
      cat "$stderr_file" >&2
    fi
    rm -f -- "$stderr_file" "$response_file"
  fi
  if [ -n "$profile_started_us" ]; then
    profile_ended_us="${EPOCHREALTIME/./}"
    _call_profile_record gh "$profile_started_us" "$profile_ended_us" "$status" \
      "$profile_source" "$profile_function" "$profile_line" "$@"
  fi
  return "$status"
}

# git_fetch_remove_stale_lock <repo_dir> <git_stderr> -- remove only an old
# lock path named by Git's ref-lock diagnostic inside this repository's git dir.
git_fetch_remove_stale_lock() {
  local dir="$1" stderr_file="$2" repo_dir line pattern lock_path=""
  local git_common_dir lock_parent lock_base lock_mtime lock_stat now age profile_started_us="" profile_ended_us profile_status profile_line=0
  pattern="['\"]([^'\"]+\\.lock)['\"]"
  while IFS= read -r line; do
    [[ "$line" == *"cannot lock ref"* || "$line" == *"Unable to create"* ]] || continue
    if [[ "$line" =~ $pattern ]]; then
      lock_path="${BASH_REMATCH[1]}"
      break
    fi
  done < "$stderr_file"
  [[ "$lock_path" == *.lock ]] || return 1

  repo_dir="$(cd -- "$dir" 2>/dev/null && pwd -P)" || return 1
  if [ "${ZF_PIPELINE_CALL_PROFILE_ENABLED:-0}" = 1 ]; then
    profile_line=$((LINENO + 1))
    profile_started_us="${EPOCHREALTIME/./}"
  fi
  if git_common_dir="$(command git -C "$repo_dir" rev-parse --git-common-dir 2>/dev/null)"; then
    profile_status=0
  else
    profile_status=$?
  fi
  if [ -n "$profile_started_us" ]; then
    profile_ended_us="${EPOCHREALTIME/./}"
    _call_profile_record git "$profile_started_us" "$profile_ended_us" "$profile_status" \
      lib.sh git_fetch_remove_stale_lock "$profile_line" -C "$repo_dir" rev-parse --git-common-dir
  fi
  [ "$profile_status" = 0 ] || return 1
  [[ "$git_common_dir" == /* ]] || git_common_dir="$repo_dir/$git_common_dir"
  git_common_dir="$(cd -- "$git_common_dir" 2>/dev/null && pwd -P)" || return 1
  [[ "$lock_path" == /* ]] || lock_path="$repo_dir/$lock_path"
  lock_parent="$(cd -- "$(dirname -- "$lock_path")" 2>/dev/null && pwd -P)" || return 1
  lock_base="$(basename -- "$lock_path")"
  case "$lock_parent/" in
    "$git_common_dir/"*) ;;
    *) return 1 ;;
  esac
  lock_path="$lock_parent/$lock_base"
  [[ -f "$lock_path" && ! -L "$lock_path" ]] || return 1

  lock_stat="$(stat -c '%d:%i:%Y' -- "$lock_path" 2>/dev/null)" || return 1
  lock_mtime="${lock_stat##*:}"
  [[ "$lock_mtime" =~ ^[0-9]+$ ]] || return 1
  now="$(date +%s)" || return 1
  age=$((now - lock_mtime))
  (( age > 120 )) || return 1
  [[ "$(stat -c '%d:%i:%Y' -- "$lock_path" 2>/dev/null)" == "$lock_stat" ]] || return 1
  now="$(date +%s)" || return 1
  age=$((now - lock_mtime))
  (( age > 120 )) || return 1

  rm -- "$lock_path" || return 1
  supervisor_inbox_append stale-git-lock "path=$lock_path age=$age" || {
    echo "git_fetch_bounded: removed stale lock but could not record it in the supervisor inbox" >&2
    return 1
  }
  return 0
}

# git_fetch_bounded <repo_dir> [ref ...] -- bounded `git -C <repo_dir> fetch
# -q origin [ref ...]`, the one git subcommand in these scripts that
# reaches the network. Call sites pass whatever ref args they already
# passed to the raw `git fetch` this replaces (usually just `main`).
agent_transport_is_transient() {
  grep -qiE 'Authentication failed|Permission denied|response (401|403|407)|returned error: (401|403|407)' <<< "$1" && return 1
  grep -qiE 'Proxy CONNECT aborted|CONNECT tunnel failed|failed to refresh available models.{0,160}(timed out|timeout)|GnuTLS.*(handshake failed|non-properly terminated)|TLS connection.*terminated|response 50[0-9]|HTTP[ /][0-9.]* 50[0-9]|returned error: 50[0-9]|TLS handshake timeout|connection (reset|timed out|refused)|Could not resolve (host|proxy)|Failed to connect|unexpected EOF|Operation timed out|Operation too slow|GnuTLS recv error|No route to host|Network is unreachable' <<< "$1"
}

agent_ref_update_race_is_transient() {
  grep -qiE 'cannot lock ref .*: is at ([0-9a-f]{40}|[0-9a-f]{64}) but expected ([0-9a-f]{40}|[0-9a-f]{64})' <<< "$1"
}

agent_fetch_failure_is_transient() {
  agent_transport_is_transient "$1" ||
    agent_ref_update_race_is_transient "$1" ||
    grep -qiE 'Unable to create .*\.lock.*File exists|Another git process seems to be running' <<< "$1"
}


git_fetch_bounded() {
  local dir="$1" status stderr_file trace_file transient_retries=0 retry_delay=1 retry_sleep stale_lock_retried=0 timeout_retried=0
  local profile_source="" profile_function="" profile_line=0 profile_started_us="" profile_ended_us
  local transient_retry_limit="${ZF_GIT_FETCH_TRANSIENT_RETRIES:-2}"
  if [ "${ZF_PIPELINE_CALL_PROFILE_ENABLED:-0}" = 1 ]; then
    profile_source="${BASH_SOURCE[1]:-}"
    profile_function="${FUNCNAME[1]:-main}"
    profile_line="${BASH_LINENO[0]:-0}"
    profile_source="${profile_source##*/}"
  fi
  [[ "$transient_retry_limit" =~ ^[0-9]+$ ]] || return 2
  shift
  # An omitted ref must never inherit the remote wildcard refspec.
  (($#)) || set -- main
  GIT_FETCH_LAST_TRANSIENT=0
  GIT_FETCH_LAST_STDERR=""
  stderr_file="$(mktemp)" || return 1
  trace_file="$(mktemp)" || { rm -f -- "$stderr_file"; return 1; }
  while :; do
    [ "${ZF_PIPELINE_CALL_PROFILE_ENABLED:-0}" != 1 ] || profile_started_us="${EPOCHREALTIME/./}"
    # A proxy tunnel can stall after CONNECT (2026-10-22: two back-to-back 60s
    # stalls failed the release train). Abort a stalled transfer after 20s so
    # the transient retry below gets a fresh tunnel inside the same budget.
    : > "$trace_file"
    status=0
    git_fetch_measure_attempt "$trace_file" "$stderr_file" "$dir" \
      "${BASH_SOURCE[1]##*/}:${BASH_LINENO[0]:-0}" "$@" || status=$?
    if [ -n "$profile_started_us" ]; then
      profile_ended_us="${EPOCHREALTIME/./}"
      _call_profile_record git "$profile_started_us" "$profile_ended_us" "$status" \
        "$profile_source" "$profile_function" "$profile_line" -C "$dir" fetch --no-tags -q origin "$@"
    fi
    if [ "$status" -ne 0 ] && [ "$stale_lock_retried" -eq 0 ] && git_fetch_remove_stale_lock "$dir" "$stderr_file"; then
      stale_lock_retried=1
      : > "$stderr_file"
      continue
    fi
    if [ "$status" -eq 124 ]; then
      echo "git fetch: last phases before the timeout (elapsed, region, child):" >&2
      awk -F'|' 'NF > 6 && $NF !~ /def_param|cmd_name|ancestry|version/ { print "  " $6 "|" $7 "|" $NF }' "$trace_file" \
        | sed -E 's#(https?://)[^/@[:space:]]+@#\1[redacted]@#g' | tail -n 12 >&2
    fi
    if [ "$status" -eq 124 ] && [ "$timeout_retried" -eq 0 ]; then
      retry_delay_with_jitter "$retry_delay" retry_sleep; echo "git fetch: timed out; retrying once in ${retry_sleep}s" >&2; sleep "$retry_sleep"
      timeout_retried=1
      : > "$stderr_file"
      continue
    fi
    # A short transport flap or concurrent fetch can break a fetch before caller retry policy runs.
    if [ "$status" -ne 0 ] && [ "$status" -ne 124 ] && [ "$transient_retries" -lt "$transient_retry_limit" ] && \
      agent_fetch_failure_is_transient "$(cat "$stderr_file")"; then
      retry_delay_with_jitter "$retry_delay" retry_sleep; echo "git fetch: transient failure; retrying in ${retry_sleep}s" >&2; sleep "$retry_sleep"
      transient_retries=$((transient_retries + 1))
      retry_delay=$((retry_delay >= 15 ? 30 : retry_delay * 2))
      : > "$stderr_file"
      continue
    fi
    break
  done
  if [ "$status" -eq 124 ] || { [ "$status" -ne 0 ] && agent_fetch_failure_is_transient "$(cat "$stderr_file")"; }; then
    GIT_FETCH_LAST_TRANSIENT=1
  fi
  GIT_FETCH_LAST_STDERR="$(head -c 512 "$stderr_file" | tr '\r\n\t' ' ' | sed -E 's#(https?://)[^/@[:space:]]+@#\1[redacted]@#g')"
  cat "$stderr_file" >&2
  rm -f -- "$stderr_file" "$trace_file"
  [ "$status" -eq 124 ] && _bounded_call_timed_out \
    "git fetch: timed out after ${GIT_FETCH_TIMEOUT_SEC:-60}s: git -C $dir fetch origin $*"
  return "$status"
}


# A hand needs current main, its open PR branch and matching rescued work only.
git_fetch_hand_bounded() {
  local dir="$1" issue="$2" branch="${3:-}" remote_refs ref sha stderr_file status
  local -a refs=(main)
  [[ "$issue" =~ ^[1-9][0-9]*$ ]] || return 2
  [[ -z "$branch" ]] || refs+=("+refs/heads/$branch:refs/remotes/origin/$branch")
  stderr_file="$(mktemp)" || return 1
  if remote_refs="$(command timeout -k 10 "${GIT_FETCH_TIMEOUT_SEC:-60}s" git -C "$dir" ls-remote --heads origin "refs/heads/rescued/*issue-$issue*" "refs/heads/rescued/*hand-$issue*" 2>"$stderr_file")"; then
    status=0
  else
    status=$?
  fi
  GIT_FETCH_LAST_STDERR="$(head -c 512 "$stderr_file" | tr '\r\n\t' ' ' | sed -E 's#(https?://)[^/@[:space:]]+@#\1[redacted]@#g')"
  rm -f -- "$stderr_file"
  GIT_FETCH_LAST_TRANSIENT=0
  if [[ "$status" != 0 ]]; then
    if [[ "$status" == 124 || "$status" == 137 ]] || agent_fetch_failure_is_transient "$GIT_FETCH_LAST_STDERR"; then
      GIT_FETCH_LAST_TRANSIENT=1
    fi
    return "$status"
  fi
  while read -r sha ref; do
    [[ -n "$ref" ]] || continue
    [[ "$ref" == refs/heads/rescued/* && "$ref" =~ (issue-|hand-)${issue}([^0-9]|$) ]] || continue
    git check-ref-format "$ref" || return 2
    refs+=("+$ref:refs/remotes/origin/${ref#refs/heads/}")
  done <<< "$remote_refs"
  git_fetch_bounded "$dir" "${refs[@]}"
}


# gh_failure_is_transient <gh_stderr_text> -- true (0) iff the text names a
# network/infra shape (DNS, TLS, a timeout, a connection reset, a 5xx or 429
# from api.github.com) rather than a genuine `gh` refusal (a 404, a
# permissions error, a malformed query/mutation). Built from a live case
# (zf-advisor-1205, 2026-09-15): `Post "https://api.github.com/graphql":
# net/http: TLS handshake timeout` crashed run-advisor.sh's own apply block
# under `set -e` -- unlike the SAME script's initial `gh issue view` call
# (which already routes any failure through record_env_fault(), because at
# that point in the run nothing has been charged to the ticket yet to
# refund), the later `gh issue comment`/`gh issue edit`/`notify_email_
# verbatim` calls that actually apply a verdict had no such handling at all
# and just died. Matches on the error TEXT, not on which `gh` subcommand or
# which stage called it, because the identical subcommand (gh issue
# comment/edit) can fail either way and only the text says which -- a 404 or
# a permissions error must stay a real failure, never get treated as an
# environment fault that quietly drops a verdict a real `model call` already
# paid for. The classifier below leaves deterministic 4xx and GraphQL
# validation failures non-retryable; 429 remains the retryable 4xx exception.
#
# `timed out after [0-9]+s` (2026-09-15, the #1204 incident): gh()'s own
# bounded-timeout message, added alongside it -- a caller like
# apply_gh_write() that captures `gh`'s stdout+stderr and checks this
# function must classify gh()'s own timeout the same way it already
# classifies the network-error text `gh` prints on its own, or the exact
# failure this function exists to catch (a transient network fault killing
# an already-computed verdict) would be misclassified as "a real failure"
# specifically because it was CAUGHT rather than left to hang.
gh_failure_is_transient() {
  gh_failure_is_non_retryable_graphql "$1" && return 1
  # net/http also appears in deterministic HTTP 4xx responses, so reject
  # those before the broad transport matcher. Rate limiting (429) is the
  # retryable 4xx exception.
  grep -qiE 'HTTP (400|401|403|404|409|410|422)([^0-9]|$)|HTTP/1\.[01] (400|401|403|404|409|410|422)([^0-9]|$)' <<< "$1" && return 1
  grep -qiE 'TLS handshake timeout|i/o timeout|connection reset|connection refused|dial tcp|context deadline exceeded|Temporary failure in name resolution|Could not resolve host|net/http: |HTTP 5[0-9][0-9]|HTTP/1\.[01] 5[0-9][0-9]|HTTP 429|HTTP/1\.[01] 429|too many requests|Gateway Timeout|Service Unavailable|Bad Gateway|unexpected EOF|timed out after [0-9]+s' <<< "$1"
}

gh_failure_graphql_error_line() {
  grep -iE -m 1 'Resource limits for this query exceeded|MAX_NODE_LIMIT_EXCEEDED|GraphQL (validation|syntax|parse) error|Unknown (argument|type|directive) .+|Cannot query field .+ on type|Selections can.t be made on scalars|Expected value of type .+|Variable .+(was provided invalid value|is never used|but not used)|Field .+doesn.t (exist|accept)|Field .+ of type .+ must have a selection|Argument .+ (has an )?invalid value|Fragment .+(was defined, but not used|cannot be spread)|Could not resolve to a (Repository|node|Issue|PullRequest)' <<< "$1"
}

gh_failure_is_non_retryable_graphql() {
  gh_failure_graphql_error_line "$1" >/dev/null
}

gh_failure_log() {
  local message="$1" line
  if line="$(gh_failure_graphql_error_line "$message")"; then
    if grep -qiF 'Resource limits for this query exceeded' <<< "$message"; then
      echo 'gh: non-retryable GraphQL error: Resource limits for this query exceeded' >&2
      return 0
    fi
    # Keep the matching line: guarded_write must be able to recognize the
    # deterministic error again when deciding whether REST fallback is safe.
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line#gh: }"
    printf 'gh: non-retryable GraphQL error: %s\n' "${line:-request rejected}" >&2
    return 0
  fi
  printf '%s\n' "$message" >&2
}


main_gh() {
  if declare -F gh_q >/dev/null 2>&1; then gh_q "$@"; else gh "$@"; fi
}

# REST issue reads for hold/requeue/ruling paths; scheduler.sh sources the same file for its own process.
source "$(dirname -- "${BASH_SOURCE[0]}")/issue-rest.sh"
source "$(dirname -- "${BASH_SOURCE[0]}")/gh-budget.sh"
