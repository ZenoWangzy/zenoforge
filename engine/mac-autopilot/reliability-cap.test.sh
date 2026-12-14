#!/usr/bin/env bash
set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

A="$test_env_root/reliability-breach/autopi"
LOG="$A/scheduler.log"
UNITS="$A/units.json"
WORKERS="$A/workers.json"
STAMP=2026-11-05T00:00:00Z
NOW_EPOCH=1793836800
mkdir -p "$A"
: > "$LOG"
source "$script_dir/scheduler.d/core.sh"
source "$script_dir/scheduler.d/reports.sh"
source "$script_dir/scheduler.d/health-release.sh"

fail() { echo "not ok - $*" >&2; cat "$LOG" >&2; exit 1; }
# scorecard <generated epoch> <revert status> <main-red status>
scorecard() {
  jq -n --arg at "$(date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ)" --arg r "$2" --arg m "$3" \
    '{generated_at:$at,metrics:[{id:"delivery.revert_rate_30d_pct",status:$r},{id:"flow.main_red_hours",status:$m}]}' > "$A/node-health.json"
}
scorecard_merge() {
  jq -n --arg at "$(date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ)" --arg merge_status "$3" --arg acceptance_status "$4" --argjson value "$2" \
    '{generated_at:$at,metrics:[{id:"delivery.merge_revert_rate_30d_pct",value:(if $merge_status == "NO-DATA" then null else $value end),status:$merge_status},{id:"delivery.revert_rate_30d_pct",value:(if $acceptance_status == "NO-DATA" then null else 12 end),status:$acceptance_status},{id:"flow.main_red_hours",status:"OK"}]}' > "$A/node-health.json"
}
# expect <label> <want log lines so far>: one tick of the read, which must leave the cap alone
expect() {
  IMPLEMENT_CAP=8
  log_reliability_breach
  [[ "$IMPLEMENT_CAP" == 8 ]] || fail "$1: cap changed to $IMPLEMENT_CAP"
  [[ "$(grep -c 'reliability breach' "$LOG" || true)" == "$2" ]] || fail "$1: want $2 log lines"
}

scorecard_merge "$NOW_EPOCH" 12 UNHEALTHY NO-DATA; expect 'merge revert breach with acceptance NO-DATA' 1
grep -Fq 'breached=["delivery.merge_revert_rate_30d_pct"]' "$LOG" || fail 'breach line does not name the merge-based metric'
rm -f "$A/reliability-breach.json"; : > "$LOG"
scorecard_merge "$NOW_EPOCH" 4 OK NO-DATA; expect 'healthy merge revert metric logs nothing' 0
rm -f "$A/reliability-breach.json"; : > "$LOG"
scorecard_merge "$NOW_EPOCH" 12 NO-DATA UNHEALTHY; expect 'present NO-DATA merge metric does not fall back' 0
rm -f "$A/reliability-breach.json"; : > "$LOG"
scorecard "$NOW_EPOCH" UNHEALTHY OK; expect 'missing merge metric falls back to acceptance key' 1
grep -Fq 'breached=["delivery.revert_rate_30d_pct"]' "$LOG" || fail 'fallback breach does not name the acceptance-based metric'
rm -f "$A/reliability-breach.json" "$A/node-health.json"; : > "$LOG"

expect 'no scorecard' 0
scorecard "$NOW_EPOCH" OK OK;                     expect 'healthy' 0
scorecard "$NOW_EPOCH" UNHEALTHY OK;              expect 'revert breach' 1
scorecard "$NOW_EPOCH" UNHEALTHY OK;              expect 'breach persists' 1
scorecard "$NOW_EPOCH" WARN OK;                   expect 'warn band holds' 1
scorecard "$NOW_EPOCH" WARN UNHEALTHY;            expect 'second metric joins' 2
scorecard "$NOW_EPOCH" OK WARN;                   expect 'revert recovered, main red held' 3
scorecard "$((NOW_EPOCH - 7201))" OK OK;          expect 'stale scorecard logs nothing' 3
printf '{broken' > "$A/node-health.json";         expect 'unreadable scorecard logs nothing' 3
NOW_EPOCH=$((NOW_EPOCH + 5400))
scorecard "$NOW_EPOCH" OK OK;                     expect 'full recovery' 4
grep -Fq 'breached=[] secs=5400' "$LOG" || fail 'recovery line lacks secs=5400 since the first breach'
grep -Fq '"breached":[]' "$A/reliability-breach.json" || fail 'state not cleared after recovery'
echo 'ok - breach logs once per change, WARN holds it, recovery logs secs, the cap never moves'
