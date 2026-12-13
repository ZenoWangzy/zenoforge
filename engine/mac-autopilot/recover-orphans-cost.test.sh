#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="${RECOVER_ORPHANS_FIXTURE:-$test_env_root/recover-orphans}"
mode="${1:-initial}"
if [[ "$mode" == failed-census ]]; then fixture="$fixture/failed-census"; fi
mkdir -p "$fixture/repo" "$fixture/supervisor/autopi/alerts"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor"
export AUTOPI_TEST_LIBRARY_ONLY=true
export REQUIRED_PR_CHECKS_FILE="$test_env_root/required-pr-checks.json"
if [[ "$mode" == initial ]]; then
  cp "$script_dir/config.template.json" "$fixture/supervisor/autopi/config.json"
  jq -n --argjson count 512 '{units:[range(0;$count) as $i | {id:("review-"+($i|tostring)),issue:(900000+$i),lane:"direct-main",stage:"review"}]}' > "$fixture/supervisor/autopi/units.json"
  jq -n --argjson count 512 '{workers:[range(0;$count) as $i | {pid:(100000+$i),unit:("review-"+($i|tostring)),harvested:false}]}' > "$fixture/supervisor/autopi/workers.json"
  : > "$fixture/jqf-reads"
  printf '{"required":[],"current_regression":"","legacy_regression":[]}\n' > "$REQUIRED_PR_CHECKS_FILE"
elif [[ "$mode" == failed-census ]]; then
  cp "$script_dir/config.template.json" "$fixture/supervisor/autopi/config.json"
  jq -n '{units:[{id:"census-failure",lane:"pr",branch:"topic/census-failure",stage:"parked"}]}' > "$fixture/supervisor/autopi/units.json"
  printf '{"workers":[]}\n' > "$fixture/supervisor/autopi/workers.json"
  : > "$fixture/jqf-reads"
  printf '{"required":[],"current_regression":"","legacy_regression":[]}\n' > "$REQUIRED_PR_CHECKS_FILE"
fi
source "$script_dir/scheduler.sh"
if [[ "$mode" == failed-census ]]; then TICK_PRS=''; else TICK_PRS='[]'; fi
COUNT_LOG="$fixture/jqf-reads"
RECOVER_ORPHANS_FIXTURE="$fixture"
jqf_definition="$(declare -f jqf)"
eval "${jqf_definition/jqf/jqf_original}"
jqf() {
  local arg
  for arg in "$@"; do
    if [[ "$arg" == "$UNITS" ]]; then printf 'units\n' >> "$COUNT_LOG"; fi
    if [[ "$arg" == "$WORKERS" ]]; then printf 'workers\n' >> "$COUNT_LOG"; fi
  done
  jqf_original "$@"
}
read_count() { awk -v name="$1" '$0 == name {n++} END {print n+0}' "$COUNT_LOG"; }
fail() { printf 'recover-orphans-cost.test.sh: %s\n' "$*" >&2; exit 1; }
if [[ "$mode" == failed-census ]]; then
  printf 'previous-cache\n' > "$A/.recover-orphans-helpers"
  tick_prs_fetch() { return 1; }
  acquire_scheduler_lock || fail 'could not acquire scheduler lock for failed-census control'
  recover_orphans
  release_scheduler_lock
  [[ "$(cat "$A/.recover-orphans-helpers")" == previous-cache ]] || fail 'a failed PR census result was persisted as a stable helper result'
  exit 0
fi
if [[ "$mode" == verify-cache ]]; then
  units_before="${RECOVER_ORPHANS_UNITS_READS_BEFORE:?}"
  workers_before="${RECOVER_ORPHANS_WORKER_READS_BEFORE:?}"
  acquire_scheduler_lock || fail 'could not acquire scheduler lock for cache pass'
  recover_orphans
  release_scheduler_lock
  [[ "$(( $(read_count units) - units_before ))" == 1 ]] || fail 'unchanged inputs reran a recovery helper in a new scheduler process'
  [[ "$(( $(read_count workers) - workers_before ))" == 1 ]] || fail 'cache pass did not load workers.json once'
  exit 0
fi
unset AUTOPI_TEST_LIBRARY_ONLY
acquire_scheduler_lock || fail 'could not acquire scheduler lock for baseline pass'
recover_orphans
release_scheduler_lock
[[ "$(read_count workers)" == 1 ]] || fail "one recovery pass read workers.json $(read_count workers) times for 512 active units"
jq -e '[.units[] | select(.stage != "review")] | length == 0' "$UNITS" >/dev/null || fail 'a unit with a live worker changed stage'
RECOVER_ORPHANS_UNITS_READS_BEFORE="$(read_count units)"
RECOVER_ORPHANS_WORKER_READS_BEFORE="$(read_count workers)"
export RECOVER_ORPHANS_UNITS_READS_BEFORE RECOVER_ORPHANS_WORKER_READS_BEFORE RECOVER_ORPHANS_FIXTURE
bash "$script_dir/recover-orphans-cost.test.sh" verify-cache
RECOVER_ORPHANS_FIXTURE="$fixture" bash "$script_dir/recover-orphans-cost.test.sh" failed-census
jq '.units += [{id:"real-orphan",issue:999999,lane:"direct-main",stage:"review"}]' "$UNITS" > "$UNITS.tmp"
mv "$UNITS.tmp" "$UNITS"
acquire_scheduler_lock || fail 'could not acquire scheduler lock for orphan control'
recover_orphans
release_scheduler_lock
[[ "$(jq -r '.units[] | select(.id=="real-orphan") | .stage' "$UNITS")" == review-pending ]] || fail 'a real orphan did not return to its pending stage'
adoption_sha=0123456789012345678901234567890123456789
jq --arg sha "$adoption_sha" '.units += [
  {id:"adopt-one",lane:"pr",branch:"topic/adopt-one",stage:"parked"},
  {id:"adopt-two",lane:"pr",branch:"topic/adopt-two",stage:"parked"}
]' "$UNITS" > "$UNITS.tmp"
mv "$UNITS.tmp" "$UNITS"
TICK_PRS="$(jq -cn --arg sha "$adoption_sha" '[
  {number:900001,headRefName:"topic/adopt-one",isDraft:false,headRefOid:$sha,labels:[]},
  {number:900002,headRefName:"topic/adopt-two",isDraft:false,headRefOid:$sha,labels:[]}
]')"
helper_cache_before="$(cat "$A/.recover-orphans-helpers")"
pr_adopt_remote_read() { ADOPT_REMOTE="$adoption_sha"; }
: > "$COUNT_LOG"
acquire_scheduler_lock || fail 'could not acquire scheduler lock for adoption control'
recover_orphans
release_scheduler_lock
[[ "$(read_count workers)" == 1 ]] || fail "one recovery pass with two adopted candidates read workers.json $(read_count workers) times"
[[ "$(cat "$A/.recover-orphans-helpers")" == "$helper_cache_before" ]] || fail 'a matched PR branch cached external branch-head input'
jq -e '[.units[] | select(.id=="adopt-one" or .id=="adopt-two") | select(.stage=="review-pending" and .pr != null)] | length == 2' "$UNITS" >/dev/null || fail 'matching held PR candidates were not adopted'
printf 'recover-orphans-cost.test.sh: PASS\n'
