#!/usr/bin/env bash
# Lower, side-effect-free stage seam. No stage wrapper or GitHub operation.
set -euo pipefail
unset GH_TOKEN GITHUB_TOKEN
stage=$1; repo=$2; wt=$3; prompt=$4; artifact=$5; input=$6
export ZF_REPO_DIR="${ZF_REPO_DIR:-$repo}"
export ZF_EVAL_CANDIDATE_ROOT="$wt"
source "$repo/engine/config.sh"
resolved_repo="$(zf_env_get REPO_DIR "$repo")"
agent_sandbox="$resolved_repo/engine/bin/agent-sandbox-run"
export REPO_DIR="$resolved_repo" ZF_REPO_DIR="$resolved_repo" TMPDIR="$artifact/tmp" AGENT_HOME="$artifact/agent-home"
mkdir -p "$TMPDIR" "$AGENT_HOME"
# Seed an isolated persistent policy with the caller's selected pipeline policy.
cp "$EVAL_POLICY_FILE" "$AGENT_HOME/model-policy.json"
# lib.sh normally loads this non-secret host tuning file. Preserve that input
# when isolating state; otherwise a busy WSL silently uses different defaults.
if [[ -r "$HOME/.zenoforge/capacity.env" ]]; then
  cp "$HOME/.zenoforge/capacity.env" "$AGENT_HOME/capacity.env"
fi
source "$repo/engine/lib.sh"
source "$repo/engine/lib.d/codex-mcp.sh"
source "$repo/engine/lib.d/model-not-found-cache.bash"
N=$(jq -r '.issue.number' "$input")
export N
issue_state_dir="$(zf_issue_state_dir)"
mkdir -p "$issue_state_dir"
# Seed the isolated eval state fixture; this is not a runtime state write.
state_tmp="$(mktemp "$issue_state_dir/$N.json.XXXXXX")"
jq '.priorState + {last_failure_reason:.failure, last_failure_tail:.failure}' "$input" > "$state_tmp"
mv -f -- "$state_tmp" "$issue_state_dir/$N.json"
settings="$(zf_config_file prompts/agent-settings.json)"
save_usage() {
  if [[ -f "$artifact/worker.log" ]]; then
    tokens=$(codex_tokens_used "$artifact/worker.log")
    [[ -n "$tokens" ]] || tokens=$(zcode_tokens_used "$artifact/worker.log")
    jq -nc --arg tokens "$tokens" '{tokens:(if $tokens=="" then null else ($tokens|tonumber) end)}' > "$artifact/usage.json"
  fi
}
trap save_usage EXIT
# Record the identity this call actually ran on; run-eval.mjs copies it into results.
record_identity() { printf '%s\n' "$1" > "$artifact/identity.txt"; }
case "$stage" in
  triage|recut)
    identity=$(model_policy dispatch-state-identity "$N" "$stage"); record_identity "$identity"
    run_model_json "$wt" "$identity" 45 \
      "$(zf_config_file "prompts/$stage.schema.json")" "$prompt" "$settings" work
    ;;
  advisor)
    identity=$(model_policy identity advisor); record_identity "$identity"
    if [[ -n "${ZF_EVAL_ADVISOR_STAGE_SCHEMA:-}" ]]; then
      advisor_schema="$ZF_EVAL_ADVISOR_STAGE_SCHEMA"
    else
      advisor_schema="$(zf_config_file prompts/advisor.schema.json)"
    fi
    run_model_json "$wt" "$identity" 45 \
      "$advisor_schema" "$prompt" "$settings" advisor
    ;;
  advisor-batch)
    identity=$(model_policy identity advisor); record_identity "$identity"
    [[ "$identity" == web:* ]] || { echo 'batch advisor requires the policy web role' >&2; exit 64; }
    raw=$(run_web_advisor_provider_ndjson "$prompt")
    web_advisor_provider_normalize_batch_json <<< "$raw" | jq -ce '
      if .kind == "advisor_batch_result" and (.requested_issues|length)==1
        and (.rulings|length)==1 and .rulings[0].issue==.requested_issues[0]
      then {is_error:false, structured_output:(.rulings[0] | del(.kind,.issue,.duplicate_of))}
      else error("invalid frozen batch manifest") end'
    ;;
  implement)
    identity=$(jq -r '.repairIdentity // empty' "$input")
    [[ -n "$identity" ]] || identity=$(implement_model_for_attempt)
    record_identity "$identity"
    session_id=$(jq -r '.sessionId // empty' "$input")
    record_session=$(jq -r '.recordSession // false' "$input")
    if [[ "$identity" == codex:* && ( "$record_session" == true || -n "$session_id" ) ]]; then
      model_policy_require_implementer_identity "$identity"
      IFS=: read -r provider model effort <<< "$identity"
      tier=$(model_policy tier "$identity")
      tier_args=(); [[ -z "$tier" ]] || tier_args=(-c "service_tier=\"$tier\"")
      # The end-to-end implementer must persist its session; the usual text
      # seam is ephemeral. Resume uses the scheduler's exec ... resume ID shape.
      matt_codex_context_prepare "$wt" "$repo"
      codex_args=(exec "${CODEX_PLUGINS_OFF_ARGS[@]}" "${MATT_CODEX_CONTEXT_ARGS[@]}" --sandbox "$CODEX_SANDBOX_MODE")
      if [[ -n "$session_id" ]]; then
        codex_args+=(resume "$session_id")
      fi
      status=0
      (cd "$wt"; codex_mcp_context_mode_sentinel_dir "$artifact/tmp" && pipeline_execution_run timeout 120m "$agent_sandbox" codex edit "$wt" "$artifact/report.md" -- codex "${codex_args[@]}" \
        -m "$model" -c "model_reasoning_effort=$effort" \
        "${tier_args[@]}" -c mcp_servers.gitnexus.enabled=false --json \
        --output-last-message "$artifact/report.md" - < <(matt_codex_prompt_input "$prompt" "$wt" "$MATT_CODEX_CONTEXT_ROOT") > "$artifact/worker.log" 2>&1) || status=$?
      [[ ! -f "$artifact/report.md" ]] || cat "$artifact/report.md"
      exit "$status"
    else
      ZF_AGENT_ACCESS=edit run_model_text "$wt" "$identity" 120 "$prompt" "$artifact/worker.log" "$settings"
    fi
    ;;
  fresh-agent)
    identity=$(implement_model_for_attempt); record_identity "$identity"
    ZF_AGENT_ACCESS=edit run_model_text "$wt" "$identity" 120 "$prompt" "$artifact/worker.log" "$settings"
    ;;
  review)
    # Same resolution as the pipeline: a different-family reviewer or defer
    # status 75. The author's family is never an availability fallback.
    identity=$(review_model_for_implementer "$N" "$(implement_model_for_attempt)")
    model_policy_require_stage_identity review "$identity"
    record_identity "$identity"
    IFS=: read -r provider model effort <<< "$identity"
    case "$provider" in
      codex)
        tier=$(model_policy tier "$identity")
        tier_args=(); [[ -z "$tier" ]] || tier_args=(-c "service_tier=\"$tier\"")
        matt_codex_context_prepare "$wt" "$repo"
        codex_mcp_context_mode_sentinel_dir "$artifact/tmp" && pipeline_execution_run timeout 45m "$agent_sandbox" codex read "$wt" "$artifact/report.md" -- codex exec "${CODEX_PLUGINS_OFF_ARGS[@]}" "${MATT_CODEX_CONTEXT_ARGS[@]}" --sandbox "$CODEX_SANDBOX_MODE" \
          --ephemeral -m "$model" -c "model_reasoning_effort=$effort" \
          "${tier_args[@]}" -c mcp_servers.gitnexus.enabled=false \
          --output-last-message "$artifact/report.md" - < <(matt_codex_prompt_input "$prompt" "$wt" "$MATT_CODEX_CONTEXT_ROOT") > "$artifact/worker.log" 2>&1
        ;;
      zcode)
        # Same invocation as run_zcode_json (prompt via -p, --cwd, yolo mode, proxied egress,
        # GLM CLI through the shared resolver), but a text report: the eval review
        # prompt asks for a verdict line, not JSON.
        mapfile -t zcode_cmd < <(zf_zcode_bin_argv)
        (( ${#zcode_cmd[@]} > 0 )) || { echo "eval review: GLM CLI not found by the engine resolver" >&2; exit 127; }
        NODE_USE_ENV_PROXY=1 pipeline_execution_run timeout 45m "$agent_sandbox" zcode read "$wt" "" -- "${zcode_cmd[@]}" -p "$(cat "$prompt")" \
          --cwd "$wt" --mode yolo > "$artifact/report.md" 2> "$artifact/worker.log"
        ;;
      claude)
        run_claude_text "$wt" "$identity" 45 "$prompt" "$artifact/worker.log" "$settings" > "$artifact/report.md"
        ;;
      *) echo "eval review: unsupported review provider: $provider" >&2; exit 64 ;;
    esac
    cat "$artifact/report.md"
    ;;
  retro)
    identity=$(model_policy identity work); record_identity "$identity"
    schema_file=$(jq -er '.schemaFile | strings' "$input")
    run_model_json "$wt" "$identity" 45 \
      "$schema_file" "$prompt" "$settings" work
    ;;
  supervisor)
    # Keep the configured profile, but honor the shared model-not-found cache just like the scheduler.
    profile="${ZF_SUPERVISOR_PROFILE:-terra}"
    profile_model="$(codex_model_for_profile "$profile" 2>/dev/null || true)"
    attempt_model="$profile_model"; model_args=(); swap_log=""
    if [[ -n "$profile_model" ]] && model_not_found_cache_has "$profile_model"; then
      fallback_tuple="$(model_not_found_fallback_tuple)" || exit 1
      IFS=$'\t' read -r attempt_model fallback_effort <<<"$fallback_tuple"
      model_args=(-m "$attempt_model" -c "model_reasoning_effort=$fallback_effort")
      swap_log="model-not-found cache swap eval-supervisor profile=$profile from=$profile_model to=$attempt_model effort=$fallback_effort"
      record_identity "codex:$attempt_model:$fallback_effort"
    else
      record_identity "codex:profile:$profile"
    fi
    status=0
    matt_codex_context_prepare "$wt" "$repo"
    codex_mcp_context_mode_sentinel_dir "$artifact/tmp" && pipeline_execution_run timeout 45m "$agent_sandbox" codex read "$wt" "$artifact/report.md" -- codex exec -p "$profile" "${CODEX_PLUGINS_OFF_ARGS[@]}" "${model_args[@]}" "${MATT_CODEX_CONTEXT_ARGS[@]}" --sandbox "$CODEX_SANDBOX_MODE" \
      --ephemeral --json \
      --output-last-message "$artifact/report.md" - < <(matt_codex_prompt_input "$prompt" "$wt" "$MATT_CODEX_CONTEXT_ROOT") > "$artifact/worker.log" 2>&1 || status=$?
    [[ -z "$swap_log" ]] || printf '%s\n' "$swap_log" >> "$artifact/worker.log"
    if (( status != 0 )) && [[ -n "$attempt_model" ]]; then model_not_found_cache_observe_log "$attempt_model" "$artifact/worker.log" || true; fi
    (( status == 0 )) || exit "$status"
    cat "$artifact/report.md"
    ;;
esac
