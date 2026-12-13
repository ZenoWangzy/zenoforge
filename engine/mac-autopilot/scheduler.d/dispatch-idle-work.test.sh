#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/../.." && pwd -P)"
fixture="$test_env_root/dispatch-idle-work"
mkdir -p "$fixture/repo" "$fixture/supervisor/autopi/alerts"
export MAC_AUTOPILOT_ROOT="$fixture/repo"
export MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor"
export MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
export REQUIRED_PR_CHECKS_FILE="$engine_dir/mac-autopilot/required-pr-checks.json"
jq '.max_workers=8 | .implement_cap=8 | .hotfix_lane.supervisor_owned=false' \
  "$engine_dir/mac-autopilot/config.template.json" > "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '%s\n' '{"units":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
printf '%s\n' '{}' > "$fixture/priority.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

A="$MAC_AUTOPILOT_RUNTIME_DIR"
UNITS="$A/units.json"
WORKERS="$A/workers.json"
LOG="$A/scheduler.log"
STAMP=dispatch-idle-work-test
NOW_EPOCH="$(date +%s)"
SCHED_LOCK_HELD=false
SCHED_LOCK="$A/.scheduler.lock"
MAX=8
TICK_PRS='[]'
DISPATCH_PR_CENSUS='[]'
DISPATCH_ISSUE_STATES='{}'
AGED_PR_ADMISSION_FD=1
COUNT_FILE="$fixture/jqf-calls"
GH_CALLS="$fixture/gh-calls"
eval "real_jqf() $(declare -f jqf | tail -n +2)"
jqf() {
  [[ "${COUNT_JQF:-false}" != true ]] || printf 'jqf\n' >> "$COUNT_FILE"
  real_jqf "$@"
}
gh() { printf '%s\n' "$*" >> "$GH_CALLS"; return 97; }
say() { printf '%s\n' "$*" >> "$LOG"; }
hand_priority_state_file() { printf '%s\n' "$fixture/priority.json"; }
dispatch_pr_snapshot() { :; }
dispatch_issue_snapshot() { DISPATCH_ISSUE_STATES='{}'; }
dispatch_capacity_free() { return 0; }
dispatch_priority_ids() { :; }
dispatch_walk_full() { return 1; }
dispatch_failure_unpark_sweep() { :; }
footprint_waiters_revalidate() { :; }
dispatch_live_prime() { TICK_LIVE_CENSUS_READY=true; }
refresh_live_worker_cache() { LIVE_WORKER_CACHE_TOTAL=0; LIVE_WORKER_CACHE_UNTIL=$((SECONDS + 100000)); }
tick_prs_changed() { TICK_PRS='[]'; }
footprint_convoy_alert() { :; }
priority_admission_has_room() { return 0; }
dispatch_if_room() { printf 'dispatch attempted\n' >&2; return 98; }
factory_dispatch_record_gate() { :; }

write_units() {
  jq -cn --argjson n "$1" '{units:[range(0;$n) | {id:("idle-"+(.|tostring)),issue:(900000+.),stage:"review-pending",lane:"pr",branch:("agent/issue-"+(900000+.|tostring)),supervisor_owned:(. % 2 == 0),advisor_pid:(if . % 2 == 0 then null else 123 end),history:[]}]}' > "$UNITS"
  printf '%s\n' '{"workers":[]}' > "$WORKERS"
  printf '%s\n' complete > "$A/.direct-main-lanes-migrated"
}

measure_calls() {
  local n="$1" cpu_before cpu_after
  write_units "$n"
  : > "$COUNT_FILE"
  : > "$GH_CALLS"
  : > "$LOG"
  rm -f -- "$A/.dispatch-why"
  printf 'stale' > "$A/.dispatch-order-metadata.$BASHPID"
  cpu_snapshot || return 1
  cpu_before="$CPU_SAMPLE_MS"
  COUNT_JQF=true dispatch_pending true
  cpu_snapshot || return 1
  cpu_after="$CPU_SAMPLE_MS"
  [[ ! -s "$GH_CALLS" ]] || { printf 'unexpected GitHub calls: %s\n' "$(cat "$GH_CALLS")" >&2; return 1; }
  [[ ! -e "$A/.dispatch-order-metadata.$BASHPID" ]] || { printf 'stale dispatch metadata file remained after dispatch\n' >&2; return 1; }
  [[ "$(grep -c '^dispatch why unit=idle-' "$LOG" || true)" == "$n" ]] \
    || { printf 'skip diagnostics missing for %s units\n' "$n" >&2; return 1; }
  grep -Fq 'gate=supervisor-owned' "$LOG" && grep -Fq 'gate=advisor-running' "$LOG" \
    || { printf 'static skip reasons were not preserved\n' >&2; return 1; }
  printf '%s\t%s\n' "$(wc -l < "$COUNT_FILE" | tr -d ' ')" "$((cpu_after - cpu_before))"
}

small_metrics="$(measure_calls 8)"
large_metrics="$(measure_calls 32)"
IFS=$'\t' read -r small_calls small_cpu_ms <<<"$small_metrics"
IFS=$'\t' read -r large_calls large_cpu_ms <<<"$large_metrics"
[[ "$large_calls" -le $((small_calls + 12)) ]] \
  || { printf 'idle jqf calls grew with held units: 8 units=%s/%sms CPU, 32 units=%s/%sms CPU\n' "$small_calls" "$small_cpu_ms" "$large_calls" "$large_cpu_ms" >&2; exit 1; }
grep -Fq 'dispatch detail steps refill=true' "$LOG" \
  || { printf 'dispatch step timing was not recorded\n' >&2; exit 1; }
printf 'dispatch-idle-work.test.sh: 8 units=%s jqf calls/%sms CPU; 32 units=%s jqf calls/%sms CPU; gh calls=0\n' \
  "$small_calls" "$small_cpu_ms" "$large_calls" "$large_cpu_ms"

write_units 8
: > "$LOG"
rm -f -- "$A/.dispatch-why"
concurrent_pass=false
factory_dispatch_record_gate() {
  [[ "$concurrent_pass" == false ]] || return 0
  concurrent_pass=true
  write_units 3
  ( dispatch_pending true ) > /dev/null 2>&1 || :
  write_units 8
}
dispatch_pending true
for n in 3 4 5 6 7; do
  grep -q "^dispatch why unit=idle-$n gate=" "$LOG" || { printf 'a concurrent dispatch pass cut this pass short before idle-%s\n' "$n" >&2; exit 1; }
done
awk '/^dispatch why unit=/ && $3 !~ /^unit=idle-[0-9]+$/ {bad=1} END {exit bad}' "$LOG" \
  || { printf 'a concurrent dispatch pass shifted the row fields\n' >&2; exit 1; }
factory_dispatch_record_gate() { :; }

CALLS_FILE="$fixture/pass-calls"
FRESH_TOKEN_CALLS="$fixture/fresh-token-calls"
DISPATCH_TEST_STEP=setup
BENCH_DISPATCHED=0
eval "real_unit_fresh_tokens() $(declare -f unit_fresh_tokens | tail -n +2)"
unit_fresh_tokens() {
  printf 'called\n' >> "$FRESH_TOKEN_CALLS"
  real_unit_fresh_tokens "$@"
}
jqf() {
  printf '%s\t%s\n' "$DISPATCH_TEST_STEP" "${FUNCNAME[1]:-top}" >> "$CALLS_FILE"
  real_jqf "$@"
}
eval "real_dmark() $(declare -f dmark | tail -n +2)"
dmark() {
  real_dmark "$@"
  case "$1" in
    loop_breaker) DISPATCH_TEST_STEP=row_fields ;;
    row_fields) DISPATCH_TEST_STEP=after_row_fields ;;
  esac
  export DISPATCH_TEST_STEP
}
eval "real_dstep() $(declare -f dstep | tail -n +2)"
dstep() {
  local rc=0
  DISPATCH_TEST_STEP="$1"
  export DISPATCH_TEST_STEP
  real_dstep "$@" || rc=$?
  DISPATCH_TEST_STEP="after_$1"
  export DISPATCH_TEST_STEP
  return "$rc"
}
write_ready_units() {
  jq -cn --argjson n "$1" '{units:[range(0;$n) | {id:("ready-"+(.|tostring)),issue:(910000+.),stage:"implement-pending",lane:"pr",branch:("agent/issue-"+(910000+.|tostring)),title:("fixture-"+(.|tostring)),task:("implement-"+(.|tostring)),footprint_source:"pr-diff",footprint:[("packages/dispatch-pass-"+(.|tostring)+".ts")],spend_runs:[],history:[],supervisor_owned:false,advisor_pid:null,hold_handoff_waiting:false}]}' > "$UNITS"
  printf '%s\n' '{"workers":[]}' > "$WORKERS"
  printf '%s\n' complete > "$A/.direct-main-lanes-migrated"
}
config_file="$A/config.json"
jq '.max_workers=8 | .implement_cap=8 | .issue_intake.refill_max_footprint_candidates=16 | .hotfix_lane.supervisor_owned=false' \
  "$engine_dir/mac-autopilot/config.template.json" > "$config_file"
write_ready_units 8
: > "$CALLS_FILE"
: > "$FRESH_TOKEN_CALLS"
: > "$GH_CALLS"
: > "$LOG"
set_unit() { return 0; }
dispatch_close_merged_pending_unit() { return 1; }
ticket_budget_reason() { :; }
room_for() { return 0; }
pick() { PICK_MODEL=codex; PICK_EFFORT=high; return 0; }
ensure_clone() { printf '%s\n' "$MAC_AUTOPILOT_ROOT"; }
ADDS_FILE="$fixture/active-adds"
: > "$ADDS_FILE"
dispatch_if_room() {
  BENCH_DISPATCHED=$((BENCH_DISPATCHED + 1))
  printf '%s\n' "$1" >> "$ADDS_FILE"
  footprint_active_local_rows_add "$1" "$2" "${13:-null}" "${TICK_FOOTPRINT_CACHE[$1]:-[]}" "${10:-${ROOT:-$MAC_AUTOPILOT_ROOT}}"
}
footprint_scope_for() {
  scope="$(jqf -c '.footprint // []' <<<"$1")" || return 1
  printf -v "$2" %s "$scope"
}
footprint_expand_rows() {
  local id scope head
  while IFS= read -r -d '' id && IFS= read -r -d '' scope && IFS= read -r -d '' head; do
    TICK_CHECK_SCOPE_SOURCE["$id"]="$scope"
    TICK_CHECK_SCOPE["$id"]="$scope"
    TICK_OLD_SCOPE["$id"]="$scope"
    TICK_HOTSPOT_COUNTS["$id"]='{}'
  done < <(jqf -j '.[] | .id,"\u0000",(.scope|tojson),"\u0000",(.head // ""),"\u0000"' <<<"$1")
  FOOTPRINT_CACHE_STATE=hit
}
footprint_shadow_directory_rule() { :; }
footprint_shadow_old_rule() { :; }
coord_remote_enabled() { return 1; }
live_writes_union() { printf '%s\n' "$2"; }
scheduler_scope_lib() { :; }
export COUNT_JQF=false
DISPATCH_TEST_STEP=setup
export ZF_FOOTPRINT_DIRECTORY_PREFIX_MATCHING=0
rc=0
dispatch_pending true || rc=$?
[[ "$rc" == 0 ]] || { printf 'ready dispatch pass exited rc=%s\n' "$rc" >&2; exit 1; }
[[ "$BENCH_DISPATCHED" -gt 0 ]] || { printf 'ready fixture did not dispatch a unit\n' >&2; exit 1; }
[[ "$(wc -l < "$ADDS_FILE" | tr -d ' ')" == "$BENCH_DISPATCHED" ]] \
  || { printf 'dispatch did not add every started writer to the pass cache: starts=%s cache_adds=%s\n' "$BENCH_DISPATCHED" "$(wc -l < "$ADDS_FILE" | tr -d ' ')" >&2; exit 1; }
[[ ! -s "$GH_CALLS" ]] || { printf 'ready fixture made GitHub calls: %s\n' "$(cat "$GH_CALLS")" >&2; exit 1; }
token_gate_jq="$(awk -F '\t' '$1=="token_gate" {n++} END {print n+0}' "$CALLS_FILE")"
row_fields_jq="$(awk -F '\t' '$1=="row_fields" {n++} END {print n+0}' "$CALLS_FILE")"
hot_conflict_jq="$(awk -F '\t' '$2=="footprint_hot_conflict_paths_load" {n++} END {print n+0}' "$CALLS_FILE")"
active_rows_jq="$(awk -F '\t' '$2=="footprint_active_local_rows_read" {n++} END {print n+0}' "$CALLS_FILE")"
footprint_room_jq="$(awk -F '\t' '$1=="footprint_room" {n++} END {print n+0}' "$CALLS_FILE")"
fresh_token_calls="$(wc -l < "$FRESH_TOKEN_CALLS" | tr -d ' ')"
[[ "$token_gate_jq" == 0 && "$fresh_token_calls" == 0 ]] \
  || { printf 'token gate repeated per-row work: jq=%s fresh_token_reads=%s\n' "$token_gate_jq" "$fresh_token_calls" >&2; exit 1; }
[[ "$row_fields_jq" == 0 ]] \
  || { printf 'row_fields ran %s jqf commands for 8 units\n' "$row_fields_jq" >&2; exit 1; }
[[ "$hot_conflict_jq" -le 2 ]] \
  || { printf 'hot-conflict ledger query ran %s jqf commands for one pass\n' "$hot_conflict_jq" >&2; exit 1; }
[[ "$active_rows_jq" -le 1 ]] \
  || { printf 'active-writer ledger query ran %s jqf commands for 8 units\n' "$active_rows_jq" >&2; awk -F '\t' '$2=="footprint_active_rows" || $2=="footprint_active_local_rows_read" {print}' "$CALLS_FILE" >&2; exit 1; }
[[ "$footprint_room_jq" -le 120 ]] \
  || { printf 'footprint_room ran %s jqf commands for 8 units (limit 120)\n' "$footprint_room_jq" >&2; exit 1; }
token_park_class() { printf 'unclassified\n'; }
to_supervisor() { :; }
: > "$FRESH_TOKEN_CALLS"
park_rc=0
token_spend_gate cached-park '{"id":"cached-park","stage":"implement-pending","history":[],"spend_runs":[]}' '' "$TOKEN_PARK_SOFT_TOKENS" || park_rc=$?
[[ "$park_rc" == 1 ]] || { printf 'cached soft token park returned rc=%s\n' "$park_rc" >&2; exit 1; }
[[ ! -s "$FRESH_TOKEN_CALLS" ]] \
  || { printf 'cached token park reparsed spend_runs %s times\n' "$(wc -l < "$FRESH_TOKEN_CALLS" | tr -d ' ')" >&2; exit 1; }
printf 'dispatch-idle-work.test.sh: 8 ready units dispatched=%s token_gate_jq=%s row_fields_jq=%s footprint_room_jq=%s hot_conflict_jq=%s active_rows_jq=%s gh=0\n' \
  "$BENCH_DISPATCHED" "$token_gate_jq" "$row_fields_jq" "$footprint_room_jq" "$hot_conflict_jq" "$active_rows_jq"
