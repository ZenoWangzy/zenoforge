#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$here/scheduler.d/core.sh"
source "$here/scheduler.d/config-snapshot.sh"
LOG="$test_env_root/config.log"
STAMP=config-test
expect() { [[ "${SCHED_CONFIG[$1]-}" == "$2" ]] || { printf 'FAIL: %s expected %s, got %s\n' "$1" "$2" "${SCHED_CONFIG[$1]-}" >&2; exit 1; }; }

CFG='{"max_workers":17,"implement_cap":4,"repair_dispatch_cap":5,"started_wip_limit":9,"daily_token_budget":600,"focus_mode":"release","dispatch_priority_order":["normal","hotfix"],"dispatch_first_issues":[9,2],"footprint_mutex":{"shared_append":["engine/x"]},"stale_base_routing":true,"budget_meter":"sessions_dir","budget_meter_fail_threshold":7,"worktree_root":"worktrees","loop_breaker_rounds":8,"loop_total_rounds":12,"size_admission_lines":700,"ticket_round_budget":2,"implement_command_cap":42,"ticket_wall_budget_minutes":90,"token_park_soft_tokens":12,"token_park_hard_tokens":24,"waste":{"max_no_output":3,"tool_output_cap_kb":128},"supervisor_arbiter":{"enabled":true,"profile":"sample","needs_info_per_tick":4,"cap_triage":false,"cap_triage_per_tick":5,"max_in_flight":6,"daily_max_per_unit":7,"unit_cap":8},"issue_intake":{"remote_reads_per_tick":0},"models":{"codex_credits":{"roles":["implement","review"],"cap":0,"start_balance":23}}}'
scheduler_config_snapshot
expect ISSUE_INTAKE_REMOTE_READ_CAP 0
expect MAX 17
expect DISPATCH_PRIORITY_ORDER '["normal","hotfix"]'
expect DISPATCH_FIRST_ISSUES '[9,2]'
expect CAPS $'4\t5\t9'
expect BUDGET 600
expect FOCUS_MODE release
expect SHARED_APPEND '["engine/x"]'
expect STALE_BASE_ROUTING true
expect BUDGET_METER sessions_dir
expect BUDGET_METER_FAIL_THRESHOLD 7
expect WT_ROOT worktrees
expect LOOP_BREAKER_ROUNDS 8
expect LOOP_TOTAL_ROUNDS 12
expect SIZE_ADMISSION_LINES 700
expect TICKET_ROUND_BUDGET 2
expect IMPLEMENT_COMMAND_CAP 42
expect TICKET_WALL_BUDGET_MINUTES 90
expect TOKEN_PARK_SOFT_TOKENS 12
expect TOKEN_PARK_HARD_TOKENS 24
expect MAX_NO_OUTPUT 3
expect WORKER_OUTPUT_CAP_KB 128
expect SUPERVISOR_ARBITER true
expect SUPERVISOR_ARBITER_PROFILE sample
expect SUPERVISOR_NEEDS_INFO_PER_TICK 4
expect SUPERVISOR_CAP_TRIAGE false
expect SUPERVISOR_CAP_TRIAGE_PER_TICK 5
expect SUPERVISOR_ARBITER_MAX 6
expect SUPERVISOR_ARBITER_DAILY_MAX 7
expect SUPERVISOR_ARBITER_UNIT_CAP 8
expect CODEX_CREDITS_ROLES 'implement review'
expect CODEX_CREDITS_CAP 0
expect CODEX_CREDITS_START_BALANCE 23

CFG='{"focus_mode":"rele\u0000ase","footprint_mutex":{"shared_append":["engine/\u0000file"]},"budget_meter":"sessions_dir","supervisor_arbiter":{"enabled":true}}'
scheduler_config_snapshot
expect FOCUS_MODE release
expect SHARED_APPEND '["engine/\u0000file"]'
expect BUDGET_METER sessions_dir
expect SUPERVISOR_ARBITER true

CFG='{}'
scheduler_config_snapshot
expect ISSUE_INTAKE_REMOTE_READ_CAP 24
expect MAX null
expect CAPS $'99\t99\t47'
expect DISPATCH_PRIORITY_ORDER '["hotfix","opt","normal"]'
expect DISPATCH_FIRST_ISSUES '[]'
expect BUDGET null
expect FOCUS_MODE all
expect STALE_BASE_ROUTING false
expect WT_ROOT ''
expect SUPERVISOR_ARBITER false
expect SUPERVISOR_CAP_TRIAGE true
expect CODEX_CREDITS_ROLES ''
expect CODEX_CREDITS_CAP ''
printf 'PASS: scheduler configuration values and defaults\n'
