#!/usr/bin/env bash
# The first round trip resumes; the second goes to the supervisor with the size numbers and is not resumed.
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/../.." && pwd -P)"
fixture="$test_env_root/size-recut-cap"
mkdir -p "$fixture/repo" "$fixture/supervisor/autopi/alerts" "$AGENT_HOME/state"
export MAC_AUTOPILOT_ROOT="$fixture/repo"
export MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor"
export MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
export REQUIRED_PR_CHECKS_FILE="$engine_dir/mac-autopilot/required-pr-checks.json"
jq '.size_admission_lines = 640' "$engine_dir/mac-autopilot/config.template.json" > "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '%s\n' '{"units":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

LOG="$MAC_AUTOPILOT_RUNTIME_DIR/scheduler.log"
UNITS="$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
STAMP="2026-11-12T00:00:00Z"
SCHED_LOCK_HELD=true

fail() { echo "size-recut-cap.test.sh: $*" >&2; exit 1; }
field() { jq -r --arg id "$1" ".units[] | select(.id==\$id) | $2" "$UNITS"; }
scheduler_issue_state() { cat "$AGENT_HOME/state/$1.json"; }

jq -n '{units:[{id:"issue-2075",issue:2075,branch:"agent/issue-2075",stage:"blocked-external",size_recut_pending:true,
  history:[{stage:"size-recut",result:"issue #2075: 900 lines exceed 800; head=abc123",at:"2026-11-30T00:00:00Z"}]}]}' > "$UNITS"
printf '%s\n' '{"state":"needs-advisor"}' > "$AGENT_HOME/state/2075.json"
jq -n '{workers:[{pid:100001,unit:"issue-2075",issue:"2075",type:"implement"}]}' > "$WORKERS"
reconcile_size_recuts
[[ "$(field issue-2075 .stage)" == blocked-external ]] || fail "an unharvested worker must keep ownership of the size-recut unit: $(jq -c '.units[0]' "$UNITS")"
printf '%s\n' '{"workers":[]}' > "$WORKERS"
reconcile_size_recuts
[[ "$(field issue-2075 .stage)" == closed ]] || fail "a needs-advisor size-recut unit must hand off in one tick: $(jq -c '.units[0]' "$UNITS")"
[[ "$(field issue-2075 '.history[-1].stage')" == size-recut-advisor-handoff && "$(field issue-2075 '.size_recut_pending // false')" == false ]] \
  || fail "advisor handoff must be recorded and clear size-recut ownership: $(jq -c '.units[0]' "$UNITS")"
reconcile_size_recuts
[[ "$(field issue-2075 '[.history[] | select(.stage=="size-recut-advisor-handoff")] | length')" == 1 ]] \
  || fail "advisor handoff must be idempotent: $(jq -c '.units[0]' "$UNITS")"

jq -n '{units:[{id:"issue-6292",issue:6292,branch:"agent/issue-6292",stage:"blocked-external",size_recut_pending:true,
  history:[{stage:"size-recut",result:"issue #6292: 720 lines exceed 640; head=aaa111",at:"2026-11-10T00:00:00Z"}]}]}' > "$UNITS"

# Round trip 1: recut refused, issue back to ready-for-agent. The unit resumes as before.
printf '%s\n' '{"state":"ready-for-agent","recut_refused_at":"2026-11-11T10:00:00Z"}' > "$AGENT_HOME/state/6292.json"
reconcile_size_recuts
[[ "$(field issue-6292 .stage)" == implement-pending ]] || fail "first round trip must resume the unit: $(jq -c '.units' "$UNITS")"
[[ "$(field issue-6292 .size_recut_roundtrips)" == 1 ]] || fail "first round trip must count 1: $(jq -c '.units' "$UNITS")"

# Admission sends the same unit to recut again (the write-start path), then recut refuses it a second time.
set_unit issue-6292 "$(hist size-recut "issue #6292: 720 lines exceed 640; head=bbb222") | .stage=\"blocked-external\" | .size_recut_pending=true"
printf '%s\n' '{"state":"ready-for-agent","recut_refused_at":"2026-11-12T10:00:00Z"}' > "$AGENT_HOME/state/6292.json"
reconcile_size_recuts

# Round trip 2: the unit stops at supervisor-review with the size numbers and is not resumed.
[[ "$(field issue-6292 .stage)" == supervisor-review ]] || fail "second round trip must stop at supervisor-review: $(jq -c '.units' "$UNITS")"
[[ "$(field issue-6292 .note)" == "recut refused 2 times; size estimate 720 > limit 640" ]] \
  || fail "second round trip must name the refusals and sizes: $(field issue-6292 .note)"
[[ "$(field issue-6292 '[.history[] | select(.stage == "size-recut-resumed")] | length')" == 1 ]] \
  || fail "second round trip must not resume the unit: $(field issue-6292 '[.history[].stage]' | tr -d '\n')"
[[ "$(field issue-6292 .size_recut_roundtrips)" == 2 ]] || fail "second round trip must count 2"

# A supervisor waiver that covers the estimate resumes even after the refusal cap, and clears the round-trip count.
SIZE_RECUT_RESUME_MAX=7
jq -n '{units:[{id:"issue-6303",issue:6303,branch:"agent/issue-6303",stage:"blocked-external",size_recut_pending:true,
  size_recut_roundtrips:7,size_waiver:{max_lines:1100},
  history:[{stage:"size-recut",result:"issue #6303: 1100 lines exceed 640; head=ccc333",at:"2026-11-10T00:00:00Z"}]}]}' > "$UNITS"
printf '%s\n' '{"state":"ready-for-agent","recut_refused_at":"2026-11-12T10:00:00Z"}' > "$AGENT_HOME/state/6303.json"
reconcile_size_recuts
[[ "$(field issue-6303 .stage)" == implement-pending && "$(field issue-6303 .size_recut_roundtrips)" == 0 ]] \
  || fail "a waiver covering the estimate must resume and reset the refusal count: $(jq -c '.units[0]' "$UNITS")"

assert_size_recut_resume_keeps_unreleased_blockers() {
  SIZE_RECUT_RESUME_MAX=7
  jq -n '{units:[
    {id:"issue-6306",issue:6306,branch:"agent/issue-6306",stage:"blocked-external",blocked_on:9178,size_recut_pending:true,
      history:[{stage:"size-recut",result:"issue #6306: 700 lines exceed 640; head=fff111",at:"2026-11-12T00:00:00Z"}]},
    {id:"issue-6307",issue:6307,branch:"agent/issue-6307",stage:"blocked-external",blocked_on:9178,size_recut_pending:true,
      size_recut_roundtrips:7,size_waiver:{max_lines:1100},
      history:[{stage:"size-recut",result:"issue #6307: 1100 lines exceed 640; head=fff222",at:"2026-11-12T00:00:00Z"}]},
    {id:"issue-6308",issue:6308,branch:"agent/issue-6308",stage:"blocked-external",size_recut_pending:true,history:[]},
    {id:"issue-6309",issue:6309,branch:"agent/issue-6309",stage:"blocked-external",blocked_on:9179,size_recut_pending:true,history:[]},
    {id:"issue-9179",issue:9179,branch:"agent/issue-9179",stage:"landed",history:[]}
  ]}' > "$UNITS"
  printf '%s\n' '{"states":{"9178":{"state":"OPEN"}}}' > "$A/dep-check.cache.json"
  printf '%s\n' '{"state":"OPEN"}' > "$AGENT_HOME/state/9178.json"
  printf '%s\n' '{"state":"ready-for-agent"}' > "$AGENT_HOME/state/6306.json"
  printf '%s\n' '{"state":"ready-for-agent","recut_refused_at":"2026-11-12T10:00:00Z"}' > "$AGENT_HOME/state/6307.json"
  printf '%s\n' '{"state":"ready-for-agent"}' > "$AGENT_HOME/state/6308.json"
  printf '%s\n' '{"state":"ready-for-agent"}' > "$AGENT_HOME/state/6309.json"
  reconcile_size_recuts
  [[ "$(field issue-6306 .stage)" == blocked-external && "$(field issue-6306 .blocked_on)" == 9178 \
      && "$(field issue-6306 .size_recut_pending)" == true ]] \
    || fail "plain size-recut resume must keep an undelivered predecessor blocked: $(jq -c '.units[] | select(.id=="issue-6306")' "$UNITS")"
  [[ "$(field issue-6307 .stage)" == blocked-external && "$(field issue-6307 .blocked_on)" == 9178 \
      && "$(field issue-6307 .size_recut_pending)" == true && "$(field issue-6307 .size_recut_roundtrips)" == 7 ]] \
    || fail "size-waiver resume must keep an undelivered predecessor blocked: $(jq -c '.units[] | select(.id=="issue-6307")' "$UNITS")"
  [[ "$(field issue-6308 .stage)" == implement-pending && "$(field issue-6308 '.size_recut_pending // false')" == false ]] \
    || fail "a size-recut unit without a predecessor must still resume: $(jq -c '.units[] | select(.id=="issue-6308")' "$UNITS")"
  [[ "$(field issue-6309 .stage)" == implement-pending && "$(field issue-6309 '.blocked_on // empty')" == "" \
      && "$(field issue-6309 '.size_recut_pending // false')" == false ]] \
    || fail "a delivered predecessor must be cleared before the size-recut unit resumes: $(jq -c '.units[] | select(.id=="issue-6309")' "$UNITS")"
}
assert_size_recut_resume_keeps_unreleased_blockers

# Without the waiver, the same 8th refusal still escalates with the configured limit.
jq -n '{units:[{id:"issue-6304",issue:6304,branch:"agent/issue-6304",stage:"blocked-external",size_recut_pending:true,
  size_recut_roundtrips:7,
  history:[{stage:"size-recut",result:"issue #6304: 1100 lines exceed 640; head=ddd444",at:"2026-11-10T00:00:00Z"}]}]}' > "$UNITS"
printf '%s\n' '{"state":"ready-for-agent","recut_refused_at":"2026-11-12T10:00:00Z"}' > "$AGENT_HOME/state/6304.json"
reconcile_size_recuts
[[ "$(field issue-6304 .stage)" == supervisor-review && "$(field issue-6304 .note)" == "recut refused 8 times; size estimate 1100 > limit 640" ]] \
  || fail "an unwaived 8th refusal must escalate with limit 640: $(jq -c '.units[0]' "$UNITS")"

# A waived unit at the supervisor cap is parked for the supervisor instead of taking the default recut.
jq -n '{units:[{id:"issue-6305",issue:6305,branch:"agent/issue-6305",stage:"supervisor-review",size_waiver:{max_lines:1100},
  history:[{stage:"size-recut",result:"issue #6305: 1100 lines exceed 640; head=eee555",at:"2026-11-10T00:00:00Z"}]}]}' > "$UNITS"
printf '%s\n' '{"state":"ready-for-agent"}' > "$AGENT_HOME/state/6305.json"
supervisor_cap_default issue-6305 "" lifetime
cap_event="$(field issue-6305 '[.history[] | select(.stage == "supervisor-cap-default")] | last | .result')"
[[ "$(field issue-6305 .stage)" == parked && "$cap_event" == branch=park:* \
    && "$cap_event" == *"size waiver max_lines=1100; skipped default recut and parked for supervisor" ]] \
  || fail "a waiver must select the supervisor park cap default: stage=$(field issue-6305 .stage) event=$cap_event"

jq -n '{units:[{id:"issue-6300",issue:6300,branch:"agent/issue-6300",stage:"implement-pending",history:[]}]}' > "$UNITS"
printf '%s\n' '{"state":"ready-for-agent","recut_rounds":2}' > "$AGENT_HOME/state/6300.json"
rc=0; rule_entry issue-6300 waiver 6300 "owner: size limit for this round" "" 1000 owner apply false || rc=$?
[[ "$rc" == 0 ]] || fail "waiver alone must be accepted on an implement unit: rc=$rc"
[[ "$(field issue-6300 .stage)" == implement-pending ]] || fail "waiver alone must not change the stage: $(field issue-6300 .stage)"
[[ "$(field issue-6300 .size_waiver.max_lines)" == 1000 ]] || fail "waiver alone must write .size_waiver: $(field issue-6300 .size_waiver)"
[[ "$(field issue-6300 '.history[-1].stage')" == size-waiver ]] || fail "waiver alone must log one size-waiver event: $(field issue-6300 '[.history[].stage]' | tr -d '\n')"
[[ "$(jq -r '.recut_rounds' "$AGENT_HOME/state/6300.json")" == 0 ]] || fail "a waiver must clear the issue recut round count"
[[ "$(size_admission_limit_for "$(jq -c '.units[0]' "$UNITS")")" == 1000 ]] || fail "the next size admission must use the waived limit"
set_unit issue-6300 '.stage="parked"'
rc=0; rule_entry issue-6300 waiver 6300 "owner: size limit" "" 1000 owner apply false >/dev/null 2>&1 || rc=$?
[[ "$rc" != 0 && "$(field issue-6300 .stage)" == parked ]] || fail "waiver alone must refuse a parked unit and leave it parked"
set_unit issue-6300 '.stage="blocked-external" | del(.size_waiver)'
rc=0; rule_entry issue-6300 waiver 6300 "owner: size limit before the blocker lands" "" 1000 owner apply false >/dev/null 2>&1 || rc=$?
[[ "$rc" == 0 && "$(field issue-6300 .stage)" == blocked-external && "$(field issue-6300 .size_waiver.max_lines)" == 1000 ]] || fail "waiver alone must be accepted on a blocked-external unit and keep its stage: rc=$rc stage=$(field issue-6300 .stage)"
ROUTED_WITH_ROUNDS=""
scheduler_route_to_recut() { ROUTED_WITH_ROUNDS="$(jq -r '.recut_rounds // 0' "$AGENT_HOME/state/$1.json")"; }
jq -n '{units:[{id:"issue-6301",issue:6301,branch:"agent/issue-6301",stage:"supervisor-review",history:[]}]}' > "$UNITS"
printf '%s\n' '{"state":"needs-recut","recut_rounds":2}' > "$AGENT_HOME/state/6301.json"
rc=0; rule_entry issue-6301 recut 6301 "head: split into four children" "" "" owner apply false || rc=$?
[[ "$rc" == 0 ]] || fail "explicit recut ruling must be accepted: rc=$rc"
[[ "$ROUTED_WITH_ROUNDS" == 0 ]] || fail "explicit recut ruling must reach the route with the round count cleared, got $ROUTED_WITH_ROUNDS"
[[ "$(jq -r '.recut_rounds' "$AGENT_HOME/state/6301.json")" == 0 ]] || fail "explicit recut ruling must leave the round count at zero"

jq -n '{units:[{id:"issue-6302",issue:6302,branch:"agent/issue-6302",stage:"implement-pending",history:[]}]}' > "$UNITS"
before="$(jq -c '.units' "$UNITS")"
rc=0; rule_entry issue-6302 waiver 6302 "owner: limit" "" "" owner apply false >/dev/null 2>&1 || rc=$?
[[ "$rc" == 64 ]] || fail "waiver without a size waiver must return 64, got $rc"
[[ "$(jq -c '.units' "$UNITS")" == "$before" ]] || fail "waiver without a size waiver must leave the unit unchanged"

eval "_real_$(declare -f set_unit)"
set_unit() {
  _real_set_unit "$@"
  printf '%s\n' "$1" >> "$fixture/size-recut-order"
  if [[ "${size_recut_jump:-0}" == 1 && "$1" == "${size_recut_jump_unit:-issue-9001}" ]]; then
    size_recut_jump=0
    SECONDS=$((SECONDS + 1000))
  fi
}
jq -n '{units:[9001,9002,9003] | map({id:("issue-"+tostring),issue:.,branch:("agent/issue-"+tostring),stage:"blocked-external",size_recut_pending:true,history:[]})}' > "$UNITS"
printf '%s\n' '{"state":"ready-for-agent"}' > "$AGENT_HOME/state/9001.json"
printf '%s\n' '{"state":"on-hold","hold":{"kind":"stop-loss"}}' > "$AGENT_HOME/state/9002.json"
printf '%s\n' '{"state":"ready-for-agent"}' > "$AGENT_HOME/state/9003.json"
printf '%s\n' '{"workers":[]}' > "$WORKERS"
: > "$fixture/size-recut-order"
size_recut_jump=1 SIZE_RECUT_RECONCILE_SECONDS=10 reconcile_size_recuts
[[ "$(cat "$fixture/size-recut-order")" == issue-9001 ]] || fail "the first timed walk must finish only its first unit"
[[ "$(field issue-9001 .stage)" == implement-pending && "$(field issue-9001 '.size_recut_pending // false')" == false ]] \
  || fail "the first unit must leave the pending list after the timeout"
[[ "$(jq -r 'if type == "object" then .unit_id // empty else empty end' "$A/.size-recut-cursor")" == issue-9002 ]] \
  || fail "the cursor must store the next unit identity"
: > "$fixture/size-recut-order"
reconcile_size_recuts
[[ "$(cat "$fixture/size-recut-order")" == $'issue-9002\nissue-9003' ]] \
  || fail "membership changes before the saved unit must resume by identity: $(cat "$fixture/size-recut-order")"
[[ "$(field issue-9002 .stage)" == parked && "$(field issue-9003 .stage)" == implement-pending ]] \
  || fail "the resumed walk must handle each remaining eligible unit"

jq -n '{units:[9011,9012,9013] | map({id:("issue-"+tostring),issue:.,branch:("agent/issue-"+tostring),stage:"blocked-external",size_recut_pending:true,history:[]})}' > "$UNITS"
printf '%s\n' '{"state":"on-hold","hold":{"kind":"stop-loss"}}' > "$AGENT_HOME/state/9011.json"
printf '%s\n' '{"state":"ready-for-agent"}' > "$AGENT_HOME/state/9012.json"
printf '%s\n' '{"state":"ready-for-agent"}' > "$AGENT_HOME/state/9013.json"
: > "$fixture/size-recut-order"
size_recut_jump_unit=issue-9011
size_recut_jump=1 SIZE_RECUT_RECONCILE_SECONDS=10 reconcile_size_recuts
[[ "$(cat "$fixture/size-recut-order")" == issue-9011 ]] || fail "the second timed walk must finish only its first unit"
set_unit issue-9012 '.stage="implement-pending" | del(.size_recut_pending)'
: > "$fixture/size-recut-order"
reconcile_size_recuts
[[ "$(cat "$fixture/size-recut-order")" == issue-9013 && "$(field issue-9011 .stage)" == parked \
    && "$(field issue-9013 .stage)" == implement-pending ]] \
  || fail "a removed cursor unit must advance past an earlier pending unit: $(cat "$fixture/size-recut-order")"
unset size_recut_jump_unit
eval "$(declare -f _real_set_unit | sed '1s/^_real_//')"
unset -f _real_set_unit

EMPTY_RECUT_ALERTS="$fixture/empty-recut-alerts"
SCHEDULER_AGENT_LIB="$fixture/empty-recut-agent-lib.sh"
: > "$EMPTY_RECUT_ALERTS"
cat > "$SCHEDULER_AGENT_LIB" <<'EOF'
supervisor_inbox_append_once() {
  printf '%s\t%s\n' "$1" "$2" >> "$EMPTY_RECUT_ALERTS"
}
EOF
scheduler_route_to_recut() {
  printf '%s\n' '{"state":"needs-recut"}' > "$AGENT_HOME/state/$1.json"
}
EMPTY_RECUT_UNIT=issue-6310
jq -n --arg id "$EMPTY_RECUT_UNIT" '{units:[{id:$id,issue:6310,branch:"agent/issue-6310",stage:"supervisor-review",history:[]}]}' > "$UNITS"
printf '%s\n' '{"workers":[]}' > "$WORKERS"
printf '%s\n' '{"state":"ready-for-agent"}' > "$AGENT_HOME/state/6310.json"
supervisor_budget_recut "$EMPTY_RECUT_UNIT" 'size admission: 801 lines exceed 800'
[[ "$(field "$EMPTY_RECUT_UNIT" .stage)" == blocked-external \
    && "$(field "$EMPTY_RECUT_UNIT" '.size_recut_pending // false')" == true ]] \
  || fail 'a recut route with no child tickets must keep the unit open while recut runs'
printf '%s\n' '{"state":"ready-for-agent","recut_refused_at":"2026-12-12T00:00:00Z","recut_refused_reason":"split plan produced zero child tickets"}' > "$AGENT_HOME/state/6310.json"
reconcile_size_recuts
[[ "$(field "$EMPTY_RECUT_UNIT" .stage)" == implement-pending ]] \
  || fail "a zero-child recut refusal must return the existing unit to implementation: $(field "$EMPTY_RECUT_UNIT" .stage)"
grep -Fq 'unit=issue-6310' "$EMPTY_RECUT_ALERTS" \
  && grep -Fq 'split plan produced zero child tickets' "$EMPTY_RECUT_ALERTS" \
  || fail "a zero-child recut refusal must alert with unit and reason: $(cat "$EMPTY_RECUT_ALERTS")"

tracker_unit=issue-6311
jq -n --arg id "$tracker_unit" '{units:[{id:$id,issue:6311,branch:"agent/issue-6311",stage:"blocked-external",size_recut_pending:true,history:[]}]}' > "$UNITS"
printf '%s\n' '{"state":"tracker","recut_children":[6312]}' > "$AGENT_HOME/state/6311.json"
scheduler_issue_transition() { :; }
reconcile_size_recuts
[[ "$(field "$tracker_unit" .stage)" == closed \
    && "$(field "$tracker_unit" '.size_recut_pending // false')" == false ]] \
  || fail "a tracker with child tickets must close the pending size recut: $(jq -c '.units[0]' "$UNITS")"
echo "size-recut-cap.test.sh: ok"
