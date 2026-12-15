#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf -- "$TMP" "$test_env_root"' EXIT
CALLS="${TRIAGE_EVENT_CALLS:-$TMP/calls}"
[ "${1:-}" = --event-runner-only ] || : > "$CALLS"
export CALLS
unset MAC_AUTOPILOT_RUNTIME_DIR STATE_DIR
MAC_AUTOPILOT_RUNTIME_DIR="$TMP/triage-runtime"
mkdir -p "$MAC_AUTOPILOT_RUNTIME_DIR"
printf '%s\n' '{"units":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
export MAC_AUTOPILOT_RUNTIME_DIR ZF_PIPELINE_ROADMAP_SWITCH=false
source "$SCRIPT_DIR/lib.sh"
source "$SCRIPT_DIR/coord.sh"
source "$SCRIPT_DIR/lib.d/issue-rest.sh"
source "$SCRIPT_DIR/lib.d/teammate-claims.sh"
source "$SCRIPT_DIR/lib.d/triage-filter.sh"
source "$SCRIPT_DIR/lib.d/triage-solo.sh"
export ZF_CONFIG_ROOT='' ZF_ISSUE_STATE_DIR="$AGENT_HOME/state"
export TEAMMATE_PR_CENSUS='[]'
FAILED=0
if [ "${1:-}" != --event-runner-only ]; then
  TRIAGE_QUEUE='[{"number":11,"createdAt":"2026-01-01T00:00:00Z","labels":[{"name":"needs-triage"}]},{"number":12,"createdAt":"2026-01-02T00:00:00Z","labels":[{"name":"needs-triage"},{"name":"founder-test"}]}]'
fi
export TRIAGE_QUEUE
assert_eq() {
  if [ "$2" = "$3" ]; then
    echo "ok - $1"
  else
    echo "not ok - $1 (expected [$2], got [$3])"
    if [ -s "$TMP/err" ]; then sed 's/^/    stderr: /' "$TMP/err"; else echo '    stderr: <empty>'; fi
    FAILED=1
  fi
}

# The real run_intake_dispatch, with every collaborator stubbed.
# run_intake_dispatch holds nested function definitions, so it ends at the line before its caller.
eval "$(sed -n '/^triage_slice_seconds_left() {/,/^}/p' "$SCRIPT_DIR/issue-pipeline.sh")"
eval "$(sed -n '/^run_intake_dispatch() {/,/^if \[\[ "\$PIPELINE_STAGE" == triage/p' "$SCRIPT_DIR/issue-pipeline.sh" | sed '$d')"
gh_call_now_ms() { echo $(( ${EPOCHREALTIME/./} / 1000 )); }
profile_mark() { :; }; profile_finish() { :; }
REPO=test/repo; PIPELINE_STAGE=triage; ROADMAP_ORDER_ENABLED=false; PIPELINE_SYSTEM_LABELS_JSON='[]'; TRIAGE_CAP=5
TRIAGE_BATCH_CONCURRENCY=2
cap_slots_remaining() { echo 5; }; triage_batch_unit_count() { echo 0; }
stage_unit_count() { echo 0; }; stage_unit_active() { return 1; }
hand_agent_issue_is_live_owned() { return 1; }; is_on_hold() { return 1; }
issue_model_failure_backoff_remaining() { echo 0; }; triage_retry_deferred() { return 1; }
pipeline_triage_skip_inflight() { return 1; }; stage_dispatch_allowed() { return 0; }
ensure_issue_roadmap_parent_for_dispatch() { echo "ensure $1" >> "$CALLS"; }
state_read() { echo '{}'; }; triage_unmeasured_issue_ids() { :; }; triage_classification_status() { echo measured; }
dispatch_gitnexus_refresh() { :; }
dispatch_triage_batch() { echo "dispatch $*" >> "$CALLS"; }
maintenance_scheduler_log() { :; }
gh() {
  if [[ "$1" == api && "$2" == repos/*/issues\?* ]]; then
    if [[ "$2" == *'labels=needs-triage'* ]]; then
      jq -c '[.[] | {number,title:"fixture",body:"",state:"open",created_at:.createdAt,updated_at:(.updatedAt // .createdAt),labels,user:{login:"fixture"}}]' <<<"$TRIAGE_QUEUE"
    else
      echo '[]'
    fi
  else
    echo '[]'
  fi
}
# A slow, failing admit loop and label step: they must run after dispatch and cannot block it.
intake_admit_unlabeled_issues() { echo admit >> "$CALLS"; sleep 1; return 1; }
label_maintainer_test_candidates() { echo label >> "$CALLS"; sleep 1; return 1; }

if [ "${1:-}" = --event-runner-only ]; then
  run_intake_dispatch 2> "$TMP/err" || true
  exit 0
fi

run_intake_dispatch 2> "$TMP/err" || true
assert_eq "dispatch runs before admit and founder-test labelling" "dispatch 12 11|admit|label" \
  "$(grep -v '^ensure' "$CALLS" | paste -sd'|')"
assert_eq "founder-test ranking works from labels already on the issue" "dispatch 12 11" "$(grep '^dispatch' "$CALLS")"
grep -q 'dispatched one triage batch for 2 issue' "$TMP/err" && ok=1 || ok=0
assert_eq "dispatch line is logged despite failing admit and label steps" 1 "$ok"

# An expired slice deadline gives a distinct line instead of a silent kill.
: > "$CALLS"
ZF_GH_CALL_DEADLINE_EPOCH_MS=$(( $(gh_call_now_ms) + 5000 ))
run_intake_dispatch 2> "$TMP/err" || true
unset ZF_GH_CALL_DEADLINE_EPOCH_MS
assert_eq "no dispatch when the deadline leaves no time" 0 "$(grep -c '^dispatch' "$CALLS" || true)"
grep -q 'triage batch could not be built within the slice' "$TMP/err" && ok=1 || ok=0
assert_eq "slice-deadline failure logs its own line" 1 "$ok"
assert_eq "no admit or labelling once the slice deadline is gone" 0 "$(grep -cE '^(admit|label)' "$CALLS" || true)"

# Candidates beyond the cap pay no roadmap placement call.
: > "$CALLS"; cap_slots_remaining() { echo 1; }
run_intake_dispatch 2> "$TMP/err" || true
assert_eq "only the selected candidate is placed on the roadmap" 1 "$(grep -c '^ensure' "$CALLS" || true)"

# An empty batch states why, with a count per skip reason.
: > "$CALLS"; cap_slots_remaining() { echo 5; }; is_on_hold() { return 0; }
run_intake_dispatch 2> "$TMP/err" || true
is_on_hold() { return 1; }
assert_eq "empty batch dispatches nothing" 0 "$(grep -c '^dispatch' "$CALLS" || true)"
grep -q 'triage batch empty: needs_triage=2 ordered=2 selectable=2 .*batch_active=0 .*skips=on_hold:2' "$TMP/err" && ok=1 || ok=0
assert_eq "empty batch line counts each skip reason" 1 "$ok"
: > "$CALLS"; TRIAGE_QUEUE='[]'
run_intake_dispatch 2> "$TMP/err" || true
assert_eq "empty needs-triage snapshot dispatches nothing" 0 "$(grep -c '^dispatch' "$CALLS" || true)"

mkdir -p "$AGENT_HOME/state" "$TMP/triage-runtime"
jq -n --argjson until "$(( $(date +%s) + 3600 ))" '{model_failure_backoff:{until_epoch:$until}}' > "$AGENT_HOME/state/1004.json"
jq -n --argjson until "$(( $(date +%s) + 3600 ))" '{triage_retry_after_epoch:$until}' > "$AGENT_HOME/state/1005.json"
jq -n '{units:[{id:"issue-805",issue:805,stage:"implement-pending"}]}' > "$TMP/triage-runtime/units.json"
echo '{"workers":[]}' > "$TMP/triage-runtime/workers.json"
jq '.switches["roadmap-order"] = false' "$SCRIPT_DIR/model-policy.default.json" > "$AGENT_HOME/model-policy.json"
export MODEL_POLICY_FILE="$AGENT_HOME/model-policy.json" MAC_AUTOPILOT_RUNTIME_DIR="$TMP/triage-runtime"
TRIAGE_QUEUE="$(cat "$SCRIPT_DIR/mac-autopilot/triage-fixture.json")"
export TRIAGE_QUEUE
: > "$CALLS"
run_intake_dispatch 2> "$TMP/err" || true
assert_eq "dispatcher uses the shared triage eligibility set" 'dispatch 1000 1006' "$(grep '^dispatch' "$CALLS")"

: > "$CALLS"; TRIAGE_QUEUE='[{"number":11,"createdAt":"2026-01-01T00:00:00Z","labels":[{"name":"needs-triage"}]},{"number":12,"createdAt":"2026-01-02T00:00:00Z","labels":[{"name":"needs-triage"},{"name":"founder-test"}]}]'
: > "$CALLS"; stage_dispatch_allowed() { return 1; }
run_intake_dispatch 2> "$TMP/err" || true
stage_dispatch_allowed() { return 0; }
grep -q 'triage batch empty: .*skips=quarantine:1' "$TMP/err" && ok=1 || ok=0
assert_eq "empty batch line names a quarantine stop" 1 "$ok"

mkdir -p "$TMP/bin"
cat > "$TMP/bin/systemd-run" <<'SH'
#!/usr/bin/env bash
[[ "$*" == *"--stage triage-event"* ]] || exit 2
bash "$TRIAGE_EVENT_FIXTURE" --event-runner-only
SH
chmod +x "$TMP/bin/systemd-run"
PATH="$TMP/bin:$PATH"
TRIAGE_EVENT_FIXTURE="$SCRIPT_DIR/triage-dispatch-first.test.sh"
TRIAGE_EVENT_CALLS="$CALLS"
export PATH TRIAGE_EVENT_FIXTURE TRIAGE_EVENT_CALLS
unset ZF_AGENT_TEST_MODE
TRIAGE_EVENT_OWNER=fixture-triage-event
TRIAGE_EVENT_ISSUE=13
coord_acquire "$(coord_issue_key "$TRIAGE_EVENT_ISSUE")" "$TRIAGE_EVENT_OWNER" systemd-worker \
  "$TRIAGE_EVENT_ISSUE" zf-triage-batch triage-batch || exit 1
: > "$CALLS"
SERVICE_RESULT=success EXIT_CODE=exited EXIT_STATUS=0 \
  "$SCRIPT_DIR/record-unit-result.sh" triage-batch "$TRIAGE_EVENT_OWNER" "$TRIAGE_EVENT_ISSUE"
assert_eq "a completed batch event dispatches remaining triage candidates" 'dispatch 12 11' \
  "$(grep '^dispatch' "$CALLS" | head -n 1)"

TRIAGE_QUEUE='[]'
export TRIAGE_QUEUE
: > "$CALLS"
bash "$TRIAGE_EVENT_FIXTURE" --event-runner-only
assert_eq "an event pass dispatches nothing when no candidates remain" 0 \
  "$(grep -c '^dispatch' "$CALLS" || true)"

[ "$FAILED" -eq 0 ] && echo "ALL PASSED" || { echo FAILURES; exit 1; }
