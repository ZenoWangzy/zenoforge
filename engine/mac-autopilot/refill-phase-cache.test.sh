#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

engine_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
fixture="$test_env_root/refill-phase-cache"
mkdir -p "$fixture/repo" "$fixture/supervisor/autopi/alerts" "$fixture/issue-state" "$fixture/scratch"
export MAC_AUTOPILOT_ROOT="$fixture/repo"
export MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor"
export MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
export REQUIRED_PR_CHECKS_FILE="$engine_dir/mac-autopilot/required-pr-checks.json"
jq '.max_workers=4 | .implement_cap=4 | .issue_intake.enabled=true | .issue_intake.product_labels=["ready-for-agent"]' \
  "$engine_dir/mac-autopilot/config.template.json" > "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '%s\n' '{"units":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
printf '%s\n' '{"units":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units-archive.json"
printf '%s\n' '{"epoch":0,"states":{}}' > "$MAC_AUTOPILOT_RUNTIME_DIR/dep-check.cache.json"
now="$(date +%s)"
jq -cn --argjson now "$now" '{schema:5,created_at:$now,rows:"",skipped:{}}' > "$MAC_AUTOPILOT_RUNTIME_DIR/intake-candidates.json"
export ZF_ISSUE_STATE_DIR="$fixture/issue-state"
export WORKER_SCRATCH_ROOT="$fixture/scratch"
export AGENT_HOME="$fixture/agent"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
export ZF_ISSUE_STATE_DIR="$fixture/issue-state"

fail() { printf 'refill-phase-cache.test.sh: %s\n' "$*" >&2; exit 1; }
phase_cache_state() {
  local phase="$1" fingerprint marker
  fingerprint="$(refill_phase_cache_inputs "$phase" 2>&1)" || fingerprint=unavailable
  marker="$(cat "$A/.refill-phase-$phase.fingerprint" 2>/dev/null || printf missing)"
  printf 'phase-cache-state phase=%s input=%s marker=%s\n' "$phase" "$fingerprint" "$marker" >&2
}

ROOT="$fixture/repo"
git -C "$ROOT" init -q
git -C "$ROOT" config user.email fixture@example.invalid
git -C "$ROOT" config user.name fixture
printf '%s\n' 'runtime fixture' > "$ROOT/README"
git -C "$ROOT" add README
git -C "$ROOT" commit -qm fixture
A="$fixture/supervisor/autopi"
UNITS="$A/units.json"
UNITS_ARCHIVE="$A/units-archive.json"
WORKERS="$A/workers.json"
CFG="$(cat "$A/config.json")"
LOG="$A/scheduler.log"
STAMP=2026-12-13T13:00:00Z
NOW_EPOCH="$now"
MAX=4
IMPLEMENT_CAP=4
MAIN_HEAD=0123456789012345678901234567890123456789
SCHED_LOCK="$A/.scheduler.lock"
SCHED_LOCK_HELD=false
TICK_LOCAL_REFILL=true
TICK_PRS='[]'
GH_TICK_CALLS_FILE="$A/gh-calls.test"
: > "$GH_TICK_CALLS_FILE"
census_reads=0
tick_prs() { census_reads=$((census_reads + 1)); return 1; }
DECISIONS="$fixture/decisions.log"
ALERTS="$AGENT_HOME/logs/head-watch.alerts"
mkdir -p "${ALERTS%/*}"

intake_calls=0
dep_calls=0
intake_pass() {
  REFILL_PHASE_STEP_RESULT=acquired
  intake_calls=$((intake_calls + 1))
  if [[ "$(jq -r '.units | length' "$UNITS")" == 0 ]]; then
    printf '%s\n' '{"units":[{"id":"issue-44","issue":44,"stage":"implement-pending"}]}' > "$UNITS"
    printf '%s\n' 'intake issue #44 -> implement-pending' >> "$DECISIONS"
    printf '%s\n' 'decision intake issue #44 -> implement-pending' >> "$LOG"
    printf '%s\n' 'IDLE-CAPACITY live=0/4 pending=0' >> "$ALERTS"
  fi
}
register_new_issues() {
  case "${1:-}" in
    intake_locked|intake_out_of_room|intake_partial) "$1" ;;
    *) intake_pass ;;
  esac
}
dep_pass() {
  dep_calls=$((dep_calls + 1))
  DEP_DELIVERED_CACHE[44]=1
  DEP_DELIVERED_PR[44]='PR #12 merged at abcdef123456'
}
run_pair() {
  local mode="$1" index detail
  RUN_METRICS=''
  TICK_PHASE_DETAILS=''
  if [[ "$mode" == direct ]]; then
    for ((index = 0; index < 3; index += 1)); do
      rm -f -- "$A/.refill-phase-register_new_issues.fingerprint"
      refill_phase_run register_new_issues phase 0 true
      detail="$(tr ',' '\n' <<<"$TICK_PHASE_DETAILS" | grep '^register_new_issues:' | tail -n1)"
      RUN_METRICS+="${RUN_METRICS:+$'\n'}$detail"
      rm -f -- "$A/.refill-phase-dep_snapshot.fingerprint" "$A/.refill-phase-dep_snapshot.result.json"
      refill_phase_run dep_snapshot step_timed dep_pass
      detail="$(tr ',' '\n' <<<"$TICK_PHASE_DETAILS" | grep '^dep_snapshot:' | tail -n1)"
      RUN_METRICS+="${RUN_METRICS:+$'\n'}$detail"
    done
  else
    refill_phase_run register_new_issues phase 0 true
    detail="$(tr ',' '\n' <<<"$TICK_PHASE_DETAILS" | grep '^register_new_issues:' | tail -n1)"
    RUN_METRICS+="${RUN_METRICS:+$'\n'}$detail"
    refill_phase_run dep_snapshot step_timed dep_pass
    detail="$(tr ',' '\n' <<<"$TICK_PHASE_DETAILS" | grep '^dep_snapshot:' | tail -n1)"
    RUN_METRICS+="${RUN_METRICS:+$'\n'}$detail"
    refill_phase_run register_new_issues phase 0 true
    detail="$(tr ',' '\n' <<<"$TICK_PHASE_DETAILS" | grep '^register_new_issues:' | tail -n1)"
    RUN_METRICS+="${RUN_METRICS:+$'\n'}$detail"
    DEP_DELIVERED_CACHE=() DEP_DELIVERED_PR=() TRACKER_KIDS=() DEP_NATIVE_KIDS=()
    refill_phase_run dep_snapshot step_timed dep_pass
    detail="$(tr ',' '\n' <<<"$TICK_PHASE_DETAILS" | grep '^dep_snapshot:' | tail -n1)"
    RUN_METRICS+="${RUN_METRICS:+$'\n'}$detail"
    refill_phase_run register_new_issues phase 0 true
    detail="$(tr ',' '\n' <<<"$TICK_PHASE_DETAILS" | grep '^register_new_issues:' | tail -n1)"
    RUN_METRICS+="${RUN_METRICS:+$'\n'}$detail"
    DEP_DELIVERED_CACHE=() DEP_DELIVERED_PR=() TRACKER_KIDS=() DEP_NATIVE_KIDS=()
    refill_phase_run dep_snapshot step_timed dep_pass
    detail="$(tr ',' '\n' <<<"$TICK_PHASE_DETAILS" | grep '^dep_snapshot:' | tail -n1)"
    RUN_METRICS+="${RUN_METRICS:+$'\n'}$detail"
  fi
}

direct="$fixture/direct"
cached="$fixture/cached"
for dir in "$direct" "$cached"; do
  mkdir -p "$dir/autopi/alerts" "$dir/issue-state" "$dir/scratch"
  cp "$A/config.json" "$dir/autopi/config.json"
  printf '%s\n' '{"units":[]}' > "$dir/autopi/units.json"
  printf '%s\n' '{"workers":[]}' > "$dir/autopi/workers.json"
  printf '%s\n' '{"units":[]}' > "$dir/autopi/units-archive.json"
  printf '%s\n' '{"epoch":0,"states":{}}' > "$dir/autopi/dep-check.cache.json"
  printf '%s\n' "$NOW_EPOCH" > "$dir/autopi/.supply-cut.last"
  jq -cn --argjson now "$NOW_EPOCH" '{schema:5,created_at:$now,rows:"",skipped:{}}' > "$dir/autopi/intake-candidates.json"
  mkdir -p "$dir/alerts" "$dir/agent/logs"
  : > "$dir/autopi/gh-calls.test"
done

intake_calls=0; dep_calls=0
A="$direct/autopi" UNITS="$direct/autopi/units.json" UNITS_ARCHIVE="$direct/autopi/units-archive.json" \
  WORKERS="$direct/autopi/workers.json" LOG="$direct/autopi/scheduler.log" DECISIONS="$direct/decisions.log" \
  ALERTS="$direct/alerts/head-watch.alerts" GH_TICK_CALLS_FILE="$direct/autopi/gh-calls.test" run_pair direct
[[ "$intake_calls" == 3 && "$dep_calls" == 3 ]] || fail 'direct execution did not run both phases on every refill'
direct_details="$RUN_METRICS"

intake_calls=0; dep_calls=0
DEP_DELIVERED_CACHE=() DEP_DELIVERED_PR=() TRACKER_KIDS=() DEP_NATIVE_KIDS=()
A="$cached/autopi" UNITS="$cached/autopi/units.json" UNITS_ARCHIVE="$cached/autopi/units-archive.json" \
  WORKERS="$cached/autopi/workers.json" LOG="$cached/autopi/scheduler.log" DECISIONS="$cached/decisions.log" \
  ALERTS="$cached/alerts/head-watch.alerts" GH_TICK_CALLS_FILE="$cached/autopi/gh-calls.test" run_pair cached
cached_details="$RUN_METRICS"
A="$cached/autopi"
UNITS="$A/units.json"
UNITS_ARCHIVE="$A/units-archive.json"
WORKERS="$A/workers.json"
LOG="$A/scheduler.log"
DECISIONS="$cached/decisions.log"
ALERTS="$cached/alerts/head-watch.alerts"
GH_TICK_CALLS_FILE="$A/gh-calls.test"
if [[ "$intake_calls" != 2 || "$dep_calls" != 1 ]]; then
  printf 'phase-cache-counts intake=%s dep=%s details=%s\n' "$intake_calls" "$dep_calls" "$(tr '\n' '|' <<<"$cached_details")" >&2
  phase_cache_state register_new_issues
  phase_cache_state dep_snapshot
  trace="$A/.refill-phase-cache-intake.trace"
  ( set -x; refill_phase_cache_intake_inputs ) >/dev/null 2>"$trace" || :
  sed -E 's#(/[^[:space:]]+)#<path>#g' "$trace" | tail -n 80 >&2
  if [[ -r "$A/.refill-phase-dep_snapshot.result.json" ]]; then
    stat -c 'dep-result size=%s inode=%i mtime=%y ctime=%z' "$A/.refill-phase-dep_snapshot.result.json" >&2
    cat "$A/.refill-phase-dep_snapshot.result.json" >&2
  else
    printf 'dep-result missing\n' >&2
  fi
  fail "unchanged refill phases ran again (intake=$intake_calls dep=$dep_calls)"
fi
[[ "$census_reads" == 0 ]] || fail 'phase fingerprinting called tick_prs'
[[ "${DEP_DELIVERED_CACHE[44]:-}" == 1 ]] || fail 'skipped dependency snapshot did not restore its in-memory decision input'
[[ "${DEP_DELIVERED_PR[44]:-}" == 'PR #12 merged at abcdef123456' ]] || fail 'skipped dependency snapshot did not restore its merge detail'
printf 'refill-phase-cpu direct=%s cached=%s\n' "$(tr '\n' '|' <<<"$direct_details")" "$(tr '\n' '|' <<<"$cached_details")"
cmp -s "$direct/autopi/units.json" "$cached/autopi/units.json" || fail 'cached refill changed the unit ledger result'
cmp -s "$direct/alerts/head-watch.alerts" "$cached/alerts/head-watch.alerts" || fail 'cached refill changed alert output'
cmp -s "$direct/decisions.log" "$cached/decisions.log" || fail 'cached refill changed decision output'
grep -F 'decision intake ' "$direct/autopi/scheduler.log" > "$direct/decision-lines"
grep -F 'decision intake ' "$cached/autopi/scheduler.log" > "$cached/decision-lines"
cmp -s "$direct/decision-lines" "$cached/decision-lines" || fail 'cached refill changed scheduler log decisions'
[[ "$TICK_PHASE_DETAILS" == *'register_new_issues:'* ]] || fail 'intake phase entry is missing'
[[ "$TICK_PHASE_DETAILS" == *'dep_snapshot:'* ]] || fail 'dependency phase entry is missing'
[[ "$TICK_PHASE_DETAILS" == *'skipped=unchanged'* ]] || fail 'unchanged phase entry is missing its skip reason'

mkdir -p "$A/.aged-pr-reservations"
printf '%s\n' '{"action":"hold"}' > "$A/.aged-pr-reservations/pr-12.json"
refill_phase_run register_new_issues phase 0 true
[[ "$intake_calls" == 3 ]] || fail 'changed aged PR reservation did not run intake again'

issue_json64="$(printf '%s' '{"number":45,"title":"Changed issue","body":"","state":"OPEN","labels":[{"name":"ready-for-agent"}],"subIssuesSummary":{"total":0},"blockedBy":{"nodes":[]}}' | base64 | tr -d '\n')"
jq -c --arg encoded "$issue_json64" '.rows=("45\tpr\tChanged issue\t[\"ready-for-agent\"]\t" + $encoded + "\t2026-12-13T13:00:00Z\t0")' \
  "$cached/autopi/intake-candidates.json" > "$cached/autopi/intake-candidates.next"
mv "$cached/autopi/intake-candidates.next" "$cached/autopi/intake-candidates.json"
refill_phase_run register_new_issues phase 0 true
[[ "$intake_calls" == 4 ]] || fail 'changed intake input did not run intake again'

printf '%s\n' 'register_new_issues 46' > "$A/.refill-stage-cost"
refill_phase_run register_new_issues phase 0 true
[[ "$intake_calls" == 5 ]] || fail 'changed effective refill cost did not run intake again'

printf '%s\n' '{"epoch":1,"states":{"44":{"state":"MERGED"}}}' > "$cached/autopi/dep-check.cache.json"
refill_phase_run dep_snapshot step_timed dep_pass
[[ "$dep_calls" == 2 ]] || fail 'changed dependency input did not run snapshot again'

intake_locked() { REFILL_PHASE_STEP_RESULT=skipped; }
intake_out_of_room() { REFILL_PHASE_STEP_RESULT=acquired; REFILL_PHASE_OUTCOME=room; }
intake_partial() { REFILL_PHASE_STEP_RESULT=acquired; REFILL_PHASE_OUTCOME=partial; }
intake_marker="$cached/autopi/.refill-phase-register_new_issues.fingerprint"
rm -f "$intake_marker"
A="$cached/autopi" UNITS="$cached/autopi/units.json" UNITS_ARCHIVE="$cached/autopi/units-archive.json" \
  WORKERS="$cached/autopi/workers.json" LOG="$cached/autopi/scheduler.log" GH_TICK_CALLS_FILE="$cached/autopi/gh-calls.test" \
  refill_phase_run register_new_issues phase intake_locked
[[ ! -e "$intake_marker" ]] || fail 'a lock-refused intake pass stored a skip marker'
A="$cached/autopi" UNITS="$cached/autopi/units.json" UNITS_ARCHIVE="$cached/autopi/units-archive.json" \
  WORKERS="$cached/autopi/workers.json" LOG="$cached/autopi/scheduler.log" GH_TICK_CALLS_FILE="$cached/autopi/gh-calls.test" \
  refill_phase_run register_new_issues phase intake_out_of_room
[[ ! -e "$intake_marker" ]] || fail 'an out-of-room intake pass stored a skip marker'
A="$cached/autopi" UNITS="$cached/autopi/units.json" UNITS_ARCHIVE="$cached/autopi/units-archive.json" \
  WORKERS="$cached/autopi/workers.json" LOG="$cached/autopi/scheduler.log" GH_TICK_CALLS_FILE="$cached/autopi/gh-calls.test" \
  refill_phase_run register_new_issues phase intake_partial
[[ ! -e "$intake_marker" ]] || fail 'a partial intake pass stored a skip marker'

printf 'ok - unchanged refill phases skip, changed inputs rerun, and ledger/alerts/decisions match\n'
