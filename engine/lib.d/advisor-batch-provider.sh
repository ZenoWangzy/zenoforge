advisor_batch_record_provider_fault() {
  local message="$1" log_file="${2:-}"
  if [[ "${ADVISOR_MODEL_USED:-}" == codex:* ]]; then
    if [[ -r "$log_file" ]] && premium_call_is_quota_refused "$(cat "$log_file")" 1; then
      note_provider_quota_exhausted codex "" "$(cat "$log_file")" || true
    fi
    record_env_fault env:codex:advisor-batch advisor-batch batch "$message" || true
  else
    record_web_advisor_provider_fault batch "$message"
  fi
}

advisor_batch_poll_provider_job() {
  local job_id="$1" response status structured
  if [[ "${ADVISOR_MODEL_USED:-}" == codex:* ]]; then
    if [ ! -f "$WEB_ADVISOR_PROVIDER_JOB_DIR/$job_id/done" ]; then return 2; fi
    status="$(cat "$WEB_ADVISOR_PROVIDER_JOB_DIR/$job_id/done")"
    if [ "$status" != 0 ]; then cat "$WEB_ADVISOR_PROVIDER_JOB_DIR/$job_id/answer.err" >&2; return 1; fi
    cat "$WEB_ADVISOR_PROVIDER_JOB_DIR/$job_id/answer.out"
    return 0
  fi
  if response="$(web_advisor_provider_poll_ndjson "$job_id")"; then status=0; else status=$?; fi
  if ! advisor_batch_capture_provider_diagnostics "$response"; then
    echo 'run-advisor-batch: could not persist provider incident diagnostics' >&2
    return 1
  fi
  case "$status" in
    2|75) return "$status" ;;
    0) ;;
    *) printf '%s\n' "$response" >&2; return "$status" ;;
  esac
  if jq -e '.is_error == true' <<< "$response" >/dev/null 2>&1; then
    jq -r '.result // "advisor provider poll failed"' <<< "$response" >&2
    return 1
  fi
  if structured="$(jq -er '.structured_output | select(type == "string")' <<< "$response" 2>/dev/null)"; then
    printf '%s\n' "$structured"
  elif structured="$(jq -ec '.structured_output | select(type == "object" or type == "array")' <<< "$response" 2>/dev/null)"; then
    printf '%s\n' "$structured"
  elif structured="$(jq -er '.result | select(type == "string")' <<< "$response" 2>/dev/null)"; then
    printf '%s\n' "$structured"
  else
    printf '%s\n' "$response"
  fi
}

advisor_batch_model_used() {
  local path="$1"
  if [[ "${ADVISOR_MODEL_USED:-}" == codex:* ]]; then printf '%s\n' "$ADVISOR_MODEL_USED"; return; fi
  if declare -F web_advisor_provider_model_used >/dev/null 2>&1; then
    web_advisor_provider_model_used "$path"
  else
    model_policy identity advisor
  fi
}

advisor_batch_model_fallback() {
  [[ "${ADVISOR_MODEL_USED:-}" != codex:* ]] || return 0
  declare -F web_advisor_provider_model_fallback >/dev/null 2>&1 && web_advisor_provider_model_fallback "$1" || true
}

advisor_batch_codex_dispatch() {
  local job_id="$1" prompt="$2" job_dir="$WEB_ADVISOR_PROVIDER_JOB_DIR/$1" identity
  identity="$(model_policy identity advisor)" || return 1
  codex_start_held && { echo "run-advisor-batch: Codex quota hold" >&2; return 75; }
  [[ "$identity" =~ ^codex:[A-Za-z0-9._-]+:[A-Za-z0-9_-]+$ ]] || return 64
  mkdir -p "$job_dir" || return 1
  cp "$prompt" "$job_dir/question.txt" || return 1
  advisor_batch_job_json > "$job_dir/manifest.json" || return 1
  jq -e '.members | type == "array" and length > 0 and all(.[]; .issue | type == "number" and . > 0 and floor == .)' "$job_dir/manifest.json" >/dev/null || return 1
  codex_budget_reserve work "advisor:$job_id" "" 1 "" "$identity" || return $?
  guarded_write systemd-run --user --collect --unit "${ZF_UNIT_PREFIX:-zf}-advisor-codex-$job_id" \
    --slice="${ZF_BATCH_SLICE:-zf-batch.slice}" -E HOME -E "PATH=$PATH" -E "AGENT_HOME=$AGENT_HOME" \
    -E "ZF_REPO_DIR=$ZF_REPO_DIR" -E "ZF_CONFIG_ROOT=$ZF_CONFIG_ROOT" -E "ZF_ENGINE_DIR=$ZF_ENGINE_DIR" \
    -E ZF_PACK_DIR -E ZF_FACTORY_NAME -E ZF_FACTORY_CONFIG_FILE -E ZF_SHARED_QUOTA_STOP_FILE "${ZF_ADVISOR_BATCH_UNIT_ENV[@]}" \
    -E "MODEL_POLICY_DEFAULT=$MODEL_POLICY_DEFAULT" -E "MODEL_POLICY_FILE=$MODEL_POLICY_FILE" \
    -p "UnsetEnvironment=CODEX_THREAD_ID" -p "RuntimeMaxSec=$WEB_ADVISOR_PROVIDER_JOB_TIMEOUT_SECONDS" -- \
    bash "$SCRIPT_DIR/advisor-codex-job.sh" "$job_dir" "$identity" "$REPO_DIR" "$job_id" || {
      codex_budget_release "advisor:$job_id"
      return 1
    }
}

advisor_batch_reask_dispatch() {
  if [[ "${ADVISOR_MODEL_USED:-}" == codex:* ]]; then
    advisor_batch_codex_dispatch "$1" "$2"
  else
    web_advisor_provider_dispatch_question_async "$1" "$2" single-request-ndjson
  fi
}

advisor_batch_web_dispatch() {
  local job_id="$1" prompt_file="$2"
  if [[ "$(model_policy identity advisor)" == codex:* ]]; then
    advisor_batch_codex_dispatch "$job_id" "$prompt_file"
    return $?
  fi
  run_model_advisor_batch_async "$(model_policy identity advisor)" "$job_id" "$prompt_file"
}
