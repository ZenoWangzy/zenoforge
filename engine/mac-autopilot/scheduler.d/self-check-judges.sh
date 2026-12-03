self_check_judges_run() {
  local commands="$1" ticket="$2" timeout_s="$3" command judge_rc rc=0
  while IFS= read -r -d '' command; do
    printf 'self-check: Judge ticket=#%s command=%s\n' "$ticket" "$command"
    if timeout -k 10 "$timeout_s" bash -c "$command"; then
      printf '\nself-check: Judge passed ticket=#%s command=%s rc=0\n' "$ticket" "$command"
    else
      judge_rc=$?
      rc=1
      printf '\nself-check: Judge red ticket=#%s command=%s rc=%s\n' "$ticket" "$command" "$judge_rc"
      (( judge_rc != 124 )) || printf 'self-check: Judge timed out after %ss ticket=#%s command=%s\n' "$timeout_s" "$ticket" "$command"
    fi
  done < <(jq -j '.[] | ., "\u0000"' <<<"$commands")
  return "$rc"
}
self_check_log_judge_failures() {
  local output="$1" line
  [[ -r "$output" ]] || return 0
  while IFS= read -r line; do
    if [[ "$line" == 'self-check: Judge red ticket='* ]]; then say "$line"; fi
  done < "$output"
  return 0
}
self_check_judges_prepare() {
  local unit_json="$1" fallback="$2"
  SELF_CHECK_JUDGE_TICKET="${fallback:-unknown}"
  SELF_CHECK_JUDGE_COMMANDS='[]'
  if [[ -n "$unit_json" ]]; then
    SELF_CHECK_JUDGE_TICKET="$(jqf -r '.issue // .id // empty' <<<"$unit_json")"
    [[ -n "$SELF_CHECK_JUDGE_TICKET" ]] || SELF_CHECK_JUDGE_TICKET="${fallback:-unknown}"
    SELF_CHECK_JUDGE_COMMANDS="$(python3 "$(dirname -- "${BASH_SOURCE[0]}")/acceptance-criteria-coverage.py" --judge-commands <<<"$(jqf -r '.task // empty' <<<"$unit_json")")" || return 1
  fi
  SELF_CHECK_JUDGE_RUNNER_SOURCE="$(declare -f self_check_judges_run)"
}
