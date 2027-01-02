advisor_select_max() {
  local config
  config="$(zf_config_file night.json || true)"
  [[ -n "$config" ]] || { echo 12; return; }
  jq -er 'if .advisor.batch.max_tickets == null then 12 elif (.advisor.batch.max_tickets | type == "number" and . > 0 and floor == .) then .advisor.batch.max_tickets else error("invalid advisor batch max_tickets") end' "$config" || {
    echo 'issue-pipeline: invalid advisor batch max_tickets' >&2
    return 1
  }
}

advisor_batch_dispatch_allowed() {
  local identity
  identity="$(model_policy identity advisor)" || return 1
  if [[ "$identity" == codex:* ]]; then
    ! model_config_fault_blocked advisor "$identity" && stage_dispatch_allowed advisor '[]' >/dev/null
  else
    web_advisor_provider_dispatch_allowed >/dev/null
  fi
}

dispatch_advisor_batch() {
  local script="" poll_only="${1:-0}" canary_scopes="${2:-}" n budget_result budget_state budget_calls budget_tokens claim_owner claim_unit claim_status; local -a issue_ids=()
  if ! script="$(zf_advisor_batch_runner)"; then
    echo "issue-pipeline: advisor batch runner is invalid in advisor.json -- not dispatching" >&2
    record_env_fault "env:invalid-advisor-batch-runner" advisor-batch batch "advisor.json batchRunner must name an executable repository-relative script"
    return 0
  fi
  if [ "$poll_only" != "1" ]; then
    for n in $NEEDS_ADVISOR_IDS; do
      advisor_issue_priority_pending "$n" && continue
      if pipeline_advisor_issue_skip_inflight "$n"; then
        continue
      fi
      if hand_agent_issue_is_live_owned "$n"; then
        record_hand_owned_decision advisor "$n"
      else
        budget_result="$(issue_spend_budget_status "$n")" || { echo "issue-pipeline: #$n spend-budget status failed; not dispatching it this tick" >&2; continue; }
        IFS=$'\t' read -r budget_state budget_calls budget_tokens <<< "$budget_result"
        if [ "$budget_state" = over ]; then
          route_issue_spend_budget "$n" "$budget_calls" "$budget_tokens" || echo "issue-pipeline: #$n spend-budget route failed; not dispatching it this tick" >&2
        elif [ "$budget_state" = clear ]; then
          ensure_issue_roadmap_parent_for_dispatch "$n" needs-advisor || continue
          issue_ids+=("$n")
        else
          echo "issue-pipeline: #$n spend ledger unreadable; holding advisor dispatch" >&2
        fi
      fi
    done
    [ "${#issue_ids[@]}" -gt 0 ] || return 0
  fi
  { agent_memory_floor_allows advisor && ! stage_unit_active advisor batch; } || return 0
  if [ ! -x "$script" ]; then
    echo "issue-pipeline: batch advisor leg cannot execute ($script) -- not dispatching" >&2
    record_env_fault "env:leg-not-executable:advisor-batch" advisor-batch batch "$script is not executable (git mode bit)"
    return 0
  fi
  if [ "${#issue_ids[@]}" -gt 0 ]; then
    claim_unit="${UNIT_PREFIX_TRANSIENT}-advisor-batch"
    claim_owner="$(coord_new_owner)"
    if pipeline_batch_claim_acquire "$claim_owner" advisor-batch "$claim_unit" issue_ids; then
      if [ "${#issue_ids[@]}" -eq 0 ]; then
        echo "issue-pipeline: advisor batch has no members left after live-worker drops; nothing dispatched this tick" >&2
        return 0
      fi
    else
      claim_status=$?
      echo "issue-pipeline: advisor batch claim unavailable status=$claim_status; leaving issues queued" >&2
      return 75
    fi
  fi
  if ZF_COORD_SCOPE="ticket:issue-${issue_ids[0]:-}" ZF_COORD_OWNER="${claim_owner:-}" pipeline_batch_launch advisor "${issue_ids[*]}" guarded_write systemd-run --user --unit ${UNIT_PREFIX_TRANSIENT}-advisor-batch --collect --slice="${ZF_BATCH_SLICE:-zf-batch.slice}" \
    "${ZF_ADVISOR_BATCH_UNIT_ENV[@]}" -E "ZF_ENGINE_DIR=$ZF_ENGINE_DIR" -E "ZF_REPO_DIR=$ZF_REPO_DIR" -E "ZF_CONFIG_ROOT=$ZF_CONFIG_ROOT" -E "ZF_QUARANTINE_CANARY_SCOPES=$canary_scopes" \
    -p "RuntimeMaxSec=$ADVISOR_RUNTIME_MAX_SEC" \
    "$script" $([ "$poll_only" = 1 ] && echo --poll-only) --scheduled "${issue_ids[@]}"; then
    if [ "${#issue_ids[@]}" -gt 0 ]; then
      pipeline_batch_claim_keep "$claim_owner" "$claim_unit" "${issue_ids[@]}" || return $?
    fi
    return 0
  else
    local launch_status=$?
    if [ "${#issue_ids[@]}" -gt 0 ]; then
      pipeline_batch_claim_drop "$claim_owner" "${issue_ids[@]}"
    fi
    if [ "$launch_status" -eq 75 ]; then
      echo "issue-pipeline: advisor batch admission deferred; selected jobs remain pending" >&2
      return 0
    fi
    echo "issue-pipeline: systemd-run dispatch failed for ${UNIT_PREFIX_TRANSIENT}-advisor-batch" >&2
    record_env_fault "env:systemd-run-dispatch-failed:advisor-batch" advisor-batch batch "systemd-run --user --unit ${UNIT_PREFIX_TRANSIENT}-advisor-batch failed; see stderr above"
    return 1
  fi
}
