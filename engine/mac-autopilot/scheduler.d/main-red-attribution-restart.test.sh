#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
scheduler_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$scheduler_dir/../test-scheduler-gates-fixture.sh"
source "$(cd -- "$scheduler_dir/../../bin" && pwd -P)/luna-capacity.sh"
scheduler_gate_capacity_fixture

trap 'rm -rf -- "$test_env_root"' EXIT
fail() { echo "main-red-attribution-restart.test.sh: $*" >&2; exit 1; }
wait_for_file() {
  for _ in {1..100}; do
    [[ -s "$1" ]] && return 0
    sleep 0.05
  done
  return 1
}

SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
CULPRIT=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
GREEN=cccccccccccccccccccccccccccccccccccccccc
NOW_EPOCH="$(date +%s)"
STAMP=test
MAIN_RED_DIR="$A/main-red"
ZF_ENGINE_DIR="$ROOT/engine"
mkdir -p "$MAIN_RED_DIR" "$ROOT/engine/night"
export ATTR_STARTED="$fixture/attribution-started" ATTR_RELEASE="$fixture/release"
export FAKE_CULPRIT="$CULPRIT" FAKE_GREEN="$GREEN"
cat > "$ZF_ENGINE_DIR/night/main-ci-recovery.sh" <<'RECOVERY'
set -euo pipefail
printf '%s\n' "$*" >> "$ATTR_STARTED"
while [[ ! -e "$ATTR_RELEASE" ]]; do sleep 0.05; done
printf 'culprit=%s suite=engine/x.test.sh first-red-run=%s green=%s\n' "$FAKE_CULPRIT" "$2" "$FAKE_GREEN"
RECOVERY

source "$scheduler_dir/merge-prep.sh"
CFG="$(jq '.merge_gate.main_workflow="CI"' <<<"$CFG")"
gate_eval_sha() { printf '%s\n' "$SHA"; }
suites_run_for() { printf '%s\n' "$GATE_RUN"; }
ci_classify_run() { CI_CLASS=code; CI_RUN_ID=71; CI_RUN_ATTEMPT=1; CI_REASON='fixture code failure'; }
ci_failure_retry_status() { CI_RETRY_ACTION=hold; CI_RETRY_RECORD=''; }
open_landed_red_unit() { :; }
merge_candidates() { :; }
revert_squash_merge() { REVERTS=$((REVERTS + 1)); }
GATE_RUN="$(jq -cn --arg sha "$SHA" '{headSha:$sha,status:"completed",conclusion:"failure",createdAt:"test",databaseId:71,attempt:1}')"
printf '%s\n' "$(jq -cn --arg sha "$SHA" '{units:[{id:"pr-86",pr:86,stage:"ready-to-merge",lane:"pr",approved_sha:$sha,history:[]}]}')" > "$UNITS"
printf '%s\n' '{"workers":[]}' > "$WORKERS"

REVERTS=0
started="$MAIN_RED_DIR/$SHA.started"
: > "$started"
touch -d "@$((NOW_EPOCH - 421))" "$started"
run_merge_lane || :
[[ "$MAIN_RED_PENDING" == 1 ]] || fail 'retry did not remain pending while its report was absent'
pid="$(cat "$started")"
[[ "$pid" =~ ^[1-9][0-9]*$ ]] || fail 'retry did not record its live process id'
touch -d "@$((NOW_EPOCH - 421))" "$started"
run_merge_lane || :
[[ "$MAIN_RED_PENDING" == 1 ]] || fail 'live attribution stopped being pending after its marker expired'
wait_for_file "$ATTR_STARTED" || fail 'the stale launch did not start'
[[ "$(wc -l < "$ATTR_STARTED")" == 1 ]] || fail 'the stale launch was not retried exactly once'
touch "$ATTR_RELEASE"
wait_for_file "$MAIN_RED_DIR/$SHA.report" || fail 'the live retry did not publish its report'
run_merge_lane || :
wait "$pid" 2>/dev/null || :
[[ "$MAIN_RED_REVERTED" == 1 && "$REVERTS" == 1 && -e "$MAIN_RED_DIR/$SHA.reverted" ]] \
  || fail 'the report was not consumed after it appeared'
[[ "$(wc -l < "$ATTR_STARTED")" == 1 ]] || fail 'report consumption launched a duplicate attribution'
