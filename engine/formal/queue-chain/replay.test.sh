#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
AGENT_DIR="${FORMAL_AGENT_DIR:-$(cd -- "$HERE/../.." && pwd -P)}"
fixture="$test_env_root/queue-chain"
rm -rf -- "$fixture"
mkdir -p "$fixture/repo" "$fixture/supervisor/autopi/alerts" "$fixture/fakeengine/mac-autopilot"
result() { echo "RESULT $1: $2"; }

hold_rule_case() {
  local mode="$1" allow="$2" action="$3" holder="$4" kind="$5" fail_requeue="$6"
  (
    export STATE_FILE="$fixture/hold-state.json" RULE_LOG="$fixture/rule.log" RULE_MODE="$mode" FAIL_REQUEUE="$fail_requeue" REQUEUES="$fixture/requeues"
    : > "$RULE_LOG"; : > "$REQUEUES"
    jq -cn --arg h "$holder" --arg k "$kind" '{state:"on-hold",hold:{holder:$h,kind:$k,release_condition:"fixture"}}' > "$STATE_FILE"
    printf '#!/usr/bin/env bash\necho "$*" >> "$RULE_LOG"\ncase "$RULE_MODE" in\n  clear) jq -c ".state=\\"ready-for-agent\\" | .hold=null | .ruled=true" "$STATE_FILE" > "$STATE_FILE.n" && mv "$STATE_FILE.n" "$STATE_FILE" ;;\n  keep) jq -c ".ruled=true" "$STATE_FILE" > "$STATE_FILE.n" && mv "$STATE_FILE.n" "$STATE_FILE" ;;\n  *) exit 1 ;;\nesac\n' > "$fixture/fakeengine/mac-autopilot/scheduler.sh"
    export _AGENT_LIB_DIR="$fixture/fakeengine"
    source "$AGENT_DIR/lib.d/hold-rule.sh"
    state_read() { cat "$STATE_FILE"; }
    state_requeue() {
      echo x >> "$REQUEUES"
      [[ "$FAIL_REQUEUE" != 1 ]] || return 1
      jq -c "($4) | .state=\"ready-for-agent\" | .hold=null" "$STATE_FILE" > "$STATE_FILE.n" && mv "$STATE_FILE.n" "$STATE_FILE"
    }
    issue_transition() { return 0; }
    HOLD_RULE_STATE="$(cat "$STATE_FILE")" HOLD_RULE_ALLOW_RELEASE="$allow" HOLD_RULE_COMMENT_ID=777 HOLD_RULE_HTML_URL=u HOLD_RULE_BODY=b HOLD_RULE_AUTHOR=owner
    rc=0
    hold_rule_apply 42 "$action" "" "" >/dev/null 2>&1 || rc=$?
    jq -r --arg rc "$rc" --arg n "$(wc -l < "$REQUEUES" | tr -d ' ')" --arg ran "$(wc -l < "$RULE_LOG" | tr -d ' ')" \
      '"rc=\($rc) on_hold=\(.state == "on-hold") ruled=\(.ruled == true) release_records=\((.hold_release_rulings // []) | length) requeues=\($n) rule_runs=\($ran)"' "$STATE_FILE"
  )
}
result hold-allowlisted-requeue "$(hold_rule_case clear 1 requeue supervisor recut-loop 0)"
result hold-stop-loss-approve-keeps-hold "$(hold_rule_case keep 0 approve scheduler-stop-loss stop-loss 0)"
result hold-pre-release-refused "$(hold_rule_case clear 1 requeue supervisor recut-loop 1)"
result hold-rule-refused-after-release "$(hold_rule_case fail 1 requeue supervisor recut-loop 0)"

recut_case() {
  (
    export STATE_FILE="$fixture/recut-state.json"
    fn() { sed -n "/^$1() {/,/^}/p" "$AGENT_DIR/lib.d/recut.sh"; }
    source <(fn route_to_recut); source <(fn recut_loop_limit_reached); source <(fn recut_loop_hold)
    state_read() { cat "$STATE_FILE"; }
    pipeline_system_route_status() { return 1; }
    is_on_hold() { jq -e '.state == "on-hold"' "$STATE_FILE" >/dev/null; }
    issue_transition() { jq -c "($4) | .state=\"$2\"" "$STATE_FILE" > "$STATE_FILE.n" && mv "$STATE_FILE.n" "$STATE_FILE"; }
    state_merge() { jq -c "$2" "$STATE_FILE" > "$STATE_FILE.n" && mv "$STATE_FILE.n" "$STATE_FILE"; }
    hold_issue() { local kind=""; while (($#)); do [[ "$1" != --kind ]] || kind="$2"; shift; done; jq -c --arg k "$kind" '.state="on-hold" | .hold={kind:$k}' "$STATE_FILE" > "$STATE_FILE.n" && mv "$STATE_FILE.n" "$STATE_FILE"; }
    show() { jq -r '"\(.state) kind=\(.hold.kind // "none") rounds=\(.recut_rounds // 0)"' "$STATE_FILE"; }
    implement_failed() { jq -c '.state="ready-for-agent"' "$STATE_FILE" > "$STATE_FILE.n" && mv "$STATE_FILE.n" "$STATE_FILE"; }
    echo '{"state":"ready-for-agent"}' > "$STATE_FILE"
    route_to_recut 5 >/dev/null 2>&1 || :; echo "round1 $(show)"; implement_failed
    route_to_recut 5 >/dev/null 2>&1 || :; echo "round2 $(show)"; implement_failed
    route_to_recut 5 >/dev/null 2>&1 || :; echo "round3 $(show)"
    implement_failed
    route_to_recut 5 >/dev/null 2>&1 || :; echo "after-hold-expiry $(show)"
  )
}
recut_out="$(recut_case)"
result recut-round-1 "$(sed -n 's/^round1 //p' <<< "$recut_out")"
result recut-round-2 "$(sed -n 's/^round2 //p' <<< "$recut_out")"
result recut-round-3 "$(sed -n 's/^round3 //p' <<< "$recut_out")"
result recut-after-hold-expiry "$(sed -n 's/^after-hold-expiry //p' <<< "$recut_out")"

set +e
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor" MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
export REQUIRED_PR_CHECKS_FILE="$AGENT_DIR/mac-autopilot/required-pr-checks.json"
cp "$AGENT_DIR/mac-autopilot/config.template.json" "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$AGENT_DIR/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
efficiency_metrics_append_rows() { :; }
UNITS="$MAC_AUTOPILOT_RUNTIME_DIR/units.json"; LOG="$MAC_AUTOPILOT_RUNTIME_DIR/scheduler.log"; A="$MAC_AUTOPILOT_RUNTIME_DIR"
STAMP=2026-12-11T00:00:00Z; NOW_EPOCH=1796947200
: > "$LOG"
BATCHES="$fixture/batches"
orig_units_update="$(declare -f units_update)"; eval "orig_$orig_units_update"
units_update() { if [[ "$1" == -f ]]; then echo b >> "$BATCHES"; [[ "${REFUSE_BATCH:-0}" != 1 ]] || return 1; fi; orig_units_update "$@"; }

unit_row() { jq -cn --arg id "$1" --argjson issue "$2" --arg stage "$3" '{id:$id,issue:$issue,stage:$stage,task:"t",history:[]}'; }
ledger() { { for row in "$@"; do echo "$row"; done; } | jq -cs '{units:.}' > "$UNITS"; }

flush_case() {
  local -A intake_step_secs=() intake_step_counts=(); local intake_step_at=0
  ledger "$(unit_row issue-1 1 blocked-external)"
  : > "$BATCHES"
  SET_UNIT_QUEUE=1; DEP_ROWS_PASS=1; DEP_ROWS_BUILT=0; DEP_Q_IDS=(); DEP_Q_EXPRS=(); DEP_ROWS_TOUCHED=()
  set_unit issue-1 '.a = ((.a // 0) + 1)'
  set_unit issue-1 '.stage = "implement-pending" | .b = ((.b // 0) + 1)'
  set_unit issue-1 '.stage = "implement" | .c = ((.c // 0) + 1)'
  dep_q_flush
  dep_q_flush
  SET_UNIT_QUEUE=0
  echo "batches=$(wc -l < "$BATCHES" | tr -d ' ') queue=${#DEP_Q_IDS[@]} $(jq -r '.units[0] | "stage=\(.stage) a=\(.a) b=\(.b) c=\(.c)"' "$UNITS")"
}
REFUSE_BATCH=0; result flush-accepted "$(flush_case)"
REFUSE_BATCH=1; result flush-batch-refused "$(flush_case)"
REFUSE_BATCH=0

cycle_case() {
  local i count=$#; local -a nums=("$@") rows=()
  for ((i = 0; i < count; i++)); do rows+=("$(unit_row "issue-${nums[i]}" "${nums[i]}" blocked-external | jq -c ".blocked_on = ${nums[(i + 1) % count]}")"); done
  ledger "${rows[@]}"
  local out; out="$(dep_cycle_handoffs | cut -f1 | paste -sd, -)"; echo "${out:-none}"
}
result cycle-handoff-3 "$(cycle_case 11 12 13)"
result cycle-handoff-4 "$(cycle_case 21 22 23 24)"
result cycle-handoff-2 "$(cycle_case 31 32)"

repair_case() {
  local starts="$1" prefix="$2" hard_flag="$3" hard_escalated="$4"
  local hist
  hist="$(jq -cn --argjson n "$starts" --argjson pre "$prefix" --argjson hardflag "$hard_flag" '$pre + [range(0; $n) | {stage:"write-start",work_type:"repair"}] + (if $hardflag then [{stage:"write-start",work_type:"repair",hard_escalation:true}] else [] end)')"
  ledger "$(unit_row issue-7 7 repair-pending | jq -c --argjson h "$hist" --argjson e "$hard_escalated" '.history=$h | .hard_escalated=$e')"
  : > "$fixture/supervisor-calls"
  PICK_PROVIDER=codex; PICK_MODEL=replay-model
  hard_implementer_fields() { return 0; }
  provider_runtime_ready() { return 0; }
  to_supervisor() { echo "$2" >> "$fixture/supervisor-calls"; return 0; }
  local rc=0
  repair_cap_admission issue-7 "$(jq -c '.units[0]' "$UNITS")" >/dev/null 2>&1 || rc=$?
  echo "rc=$rc supervisor_calls=$(wc -l < "$fixture/supervisor-calls" | tr -d ' ') hard_escalated=$(jq -r '.units[0].hard_escalated' "$UNITS")"
}
result repair-1-round "$(repair_case 1 '[]' false false)"
result repair-2-rounds-no-plan "$(repair_case 2 '[]' false false)"
result repair-2-rounds-with-plan "$(repair_case 2 '[{"stage":"advisor-ruling"}]' false false)"
result repair-after-hard-tier "$(repair_case 2 '[{"stage":"advisor-ruling"}]' true true)"

self_fix_case() {
  local fixes="$1" sid=11111111-2222-3333-4444-555555555555 out="$fixture/self-check.out"
  printf 'red\n' > "$out.result"
  ledger "$(unit_row issue-8 8 review-pending | jq -c --argjson f "$fixes" --arg out "$out" --arg sid "$sid" '.self_check_output=$out | .self_check_fixes=$f | .implement_model="replay-model" | .session_ids={repair:$sid} | .self_fix_pending=false')"
  jq -c '.units[0].self_check_pid = 99999' "$UNITS" > "$UNITS.n" && mv "$UNITS.n" "$UNITS"
  self_check_log_judge_failure() { :; }
  self_check_harvest >/dev/null 2>&1
  jq -r '.units[0] | "stage=\(.stage) self_fix_pending=\(.self_fix_pending)"' "$UNITS"
}
result self-fix-0-fixes "$(self_fix_case 0)"
result self-fix-1-fix "$(self_fix_case 1)"
result self-fix-2-fixes "$(self_fix_case 2)"

park_case() {
  local pred_state="$1"
  local start='.blocked_on=200 | .dep_dead_proved=200 | .dep_wait_delivery=200'
  [[ "$pred_state" != delivered ]] || start='.stage="parked" | .parked_reason="dep-dead-repeat" | .dep_wait_delivery=200 | .unpark_condition="#200 delivered in the ledger"'
  ledger "$(unit_row issue-300 300 blocked-external | jq -c "$start | .history=[{stage:\"unblocked\",result:\"stopped waiting on #200: dead predecessor blocked it again after arbitration\",at:\"2026-12-10T00:00:00Z\"}]")" \
         "$(unit_row issue-200 200 closed | jq -c '.note="closed undelivered"')"
  DEP_DELIVERED_CACHE=()
  [[ "$pred_state" != delivered ]] || DEP_DELIVERED_CACHE[200]=1
  : > "$fixture/supervisor-calls"; : > "$fixture/triage-routes"; : > "$fixture/triage-comments"
  to_supervisor() { echo "$1" >> "$fixture/supervisor-calls"; return 0; }
  scheduler_issue_transition() { echo "$1:$2:$3" >> "$fixture/triage-routes"; return 0; }
  dispatch_issue_path_comment() { echo "$1" >> "$fixture/triage-comments"; return 0; }
  [[ -f "$A/workers.json" ]] || echo '{"workers":[]}' > "$A/workers.json"
  scheduler_issue_state() { echo '{"state":"ready-for-agent"}'; }
  tick_prs() { echo '[]'; }
  gh_issue_subissues_cached() { echo '[]'; }
  gh_key_cache_repo() { echo fixture/repo; }
  gh() { return 1; }
  local pass
  for pass in 1 2 3; do
    DEP_ROWS_PASS=0
    dep_dead_sweep
    dep_dead_unpark
    dep_hold_parked
    supervisor_parked_unpark_sweeps
  done
  echo "stage=$(jq -r '.units[0].stage' "$UNITS") reason=$(jq -r '.units[0].parked_reason // "none"' "$UNITS") supervisor_calls=$(wc -l < "$fixture/supervisor-calls" | tr -d ' ') triage_routes=$(wc -l < "$fixture/triage-routes" | tr -d ' ') triage_comments=$(wc -l < "$fixture/triage-comments" | tr -d ' ') exit_candidates=$(dead_park_exit_candidates '[]' | wc -l | tr -d ' ')"
}
result dep-dead-repeat-park-dead-predecessor "$(park_case dead)"
result dep-dead-repeat-park-delivered-predecessor "$(park_case delivered)"
