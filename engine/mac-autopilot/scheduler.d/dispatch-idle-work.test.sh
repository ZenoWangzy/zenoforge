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
  printf 'stale' > "$A/.dispatch-order-metadata"
  cpu_snapshot || return 1
  cpu_before="$CPU_SAMPLE_MS"
  COUNT_JQF=true dispatch_pending true
  cpu_snapshot || return 1
  cpu_after="$CPU_SAMPLE_MS"
  [[ ! -s "$GH_CALLS" ]] || { printf 'unexpected GitHub calls: %s\n' "$(cat "$GH_CALLS")" >&2; return 1; }
  [[ ! -e "$A/.dispatch-order-metadata" ]] || { printf 'stale dispatch metadata file remained after dispatch\n' >&2; return 1; }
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
