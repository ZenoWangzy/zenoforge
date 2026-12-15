scheduler_config_snapshot() {
  local key value
  declare -gA SCHED_CONFIG=()
  while IFS= read -r -d '' key && IFS= read -r -d '' value; do
    SCHED_CONFIG["$key"]="$value"
  done < <(jqf -j '
    def safe(f): try f catch "";
    [
      ["ISSUE_INTAKE_REMOTE_READ_CAP", safe(.issue_intake.remote_reads_per_tick // 24)],
      ["MAX", safe(.max_workers)],
      ["DISPATCH_PRIORITY_ORDER", safe((.dispatch_priority_order // ["hotfix", "opt", "normal"]) | tojson)],
      ["DISPATCH_FIRST_ISSUES", safe((if (.dispatch_first_issues | type) == "array" then .dispatch_first_issues else [] end) | tojson)],
      ["CAPS", safe([.implement_cap // 99, .repair_dispatch_cap // .implement_cap // 99, .started_wip_limit // 47] | @tsv)],
      ["BUDGET", safe(.daily_token_budget)],
      ["FOCUS_MODE", safe(.focus_mode // "all")],
      ["SHARED_APPEND", safe((.footprint_mutex.shared_append // []) | tojson)],
      ["STALE_BASE_ROUTING", safe(.stale_base_routing // false)],
      ["BUDGET_METER", safe(.budget_meter // "sessions_dir")],
      ["BUDGET_METER_FAIL_THRESHOLD", safe(.budget_meter_fail_threshold // 3)],
      ["WT_ROOT", safe(.worktree_root // "")],
      ["LOOP_BREAKER_ROUNDS", safe(.loop_breaker_rounds // 5)],
      ["LOOP_TOTAL_ROUNDS", safe(.loop_total_rounds // 8)],
      ["SIZE_ADMISSION_LINES", safe(.size_admission_lines // 800)],
      ["TICKET_ROUND_BUDGET", safe(.ticket_round_budget // 3)],
      ["IMPLEMENT_COMMAND_CAP", safe(.implement_command_cap // 230)],
      ["TICKET_WALL_BUDGET_MINUTES", safe(.ticket_wall_budget_minutes // 240)],
      ["TOKEN_PARK_SOFT_TOKENS", safe(.token_park_soft_tokens // 1200000)],
      ["TOKEN_PARK_HARD_TOKENS", safe(.token_park_hard_tokens // 2400000)],
      ["MAX_NO_OUTPUT", safe(.waste.max_no_output // 2)],
      ["WORKER_OUTPUT_CAP_KB", safe(.waste.tool_output_cap_kb // 64)],
      ["SUPERVISOR_ARBITER", safe(if .supervisor_arbiter.enabled == true then "true" else "false" end)],
      ["SUPERVISOR_ARBITER_PROFILE", safe(.supervisor_arbiter.profile // "terra")],
      ["SUPERVISOR_NEEDS_INFO_PER_TICK", safe(.supervisor_arbiter.needs_info_per_tick // 3)],
      ["SUPERVISOR_CAP_TRIAGE", safe(if .supervisor_arbiter.cap_triage == false then "false" else "true" end)],
      ["SUPERVISOR_CAP_TRIAGE_PER_TICK", safe(.supervisor_arbiter.cap_triage_per_tick // 3)],
      ["SUPERVISOR_ARBITER_MAX", safe(.supervisor_arbiter.max_in_flight // 4)],
      ["SUPERVISOR_ARBITER_DAILY_MAX", safe(.supervisor_arbiter.daily_max_per_unit // 6)],
      ["SUPERVISOR_ARBITER_UNIT_CAP", safe(.supervisor_arbiter.unit_cap // 4)],
      ["SUPERVISOR_ARBITER_DURABLE_HOLD_FAILURE_LIMIT", safe(.supervisor_arbiter.durable_hold_failure_limit // 3)],
      ["PARK_EXPIRY_HOURS_JSON", safe((.park_expiry_hours // {}) | tojson)],
      ["CODEX_CREDITS_ROLES", safe((.models.codex_credits.roles // []) | join(" "))],
      ["CODEX_CREDITS_CAP", safe(.models.codex_credits.cap // "")],
      ["CODEX_CREDITS_START_BALANCE", safe(.models.codex_credits.start_balance // "")]
    ] | .[] | .[0], "\u0000", (.[1] | if type == "string" then . else tostring end | gsub("\u0000"; "") | gsub("\\n+$"; "")), "\u0000"
  ' <<<"$CFG")
}
