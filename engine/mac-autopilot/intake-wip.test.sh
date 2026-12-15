#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
HAND_PRIORITY_STATE="$(mktemp)"; jq '. + {"reporter_label":"reporter:example","teammate_pr_authors":["teammate-a","teammate-b"]}' "$(dirname -- "${BASH_SOURCE[0]}")/../state/hand-priority.json" > "$HAND_PRIORITY_STATE"; export HAND_PRIORITY_STATE
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/intake-wip"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor" MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
mkdir -p "$MAC_AUTOPILOT_ROOT" "$MAC_AUTOPILOT_RUNTIME_DIR/alerts"
cp "$script_dir/config.template.json" "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '%s\n' '{"units":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$script_dir/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
intake_gh_read() { [[ "$1 $2" == 'issue list' ]] && printf '%s\n' '[]'; }
MAX=8
CFG='{"issue_intake":{"enabled":true,"max_upstream":16,"max_ready":30,"ready_buffer":0}}'
HANDOFF_PR_CENSUS='[]' HANDOFF_CENSUS_PARTIAL=0
footprint_waiters_revalidate() { :; }
live_workers() { echo 0; }
hotfix_issue_numbers() { :; }
intake_footprint_snapshot() { echo '[]'; }
scheduler_footprint() { echo '[]'; }
active_footprint_conflict() { :; }
intake_merged_refs_pr_for_issue() { return 1; }
predecessor_candidates() { :; }
intake_candidates() { printf '900\tpr\tfixture\t[]\t%s\n' "$(printf '%s' '{"number":900,"state":"OPEN","subIssuesSummary":{"total":0},"labels":[{"name":"ready-for-agent"}]}' | base64 -w0)"; }
issue_unit_task() { echo '{"task":"fixture","body_blocked_by":[],"labels":[]}'; }
intake_author_gate() { return 0; } # the author gate has its own test (intake-author.test.sh)
fail() { echo "intake-wip.test.sh: $*" >&2; exit 1; }
waiters() { jq -n --argjson n "$1" '{units:[range(0;$n) | {id:("waiter-"+tostring),stage:"implement-pending",footprint_wait_owner:"owner"}]} ' > "$UNITS"; }
load_real_intake_footprints() {
  unset -f footprint_waiters_revalidate scheduler_footprint active_footprint_conflict intake_footprint_snapshot intake_candidates issue_unit_task intake_author_gate intake_author_gate_steps
  source "$script_dir/scheduler.d/lib-bridge.sh"
  source "$script_dir/scheduler.d/footprint.sh"
  source "$script_dir/scheduler.d/intake.sh"
  source "$script_dir/scheduler.d/intake-author.sh"
  intake_gh_read() {
    if [[ "$1 $2" == 'api repos/{owner}/{repo}/issues/'* ]]; then
      printf '%s\n' '{"author_association":"OWNER","user":{"login":"fixture-author"}}'
    elif [[ "$1 $2" == 'issue list' ]]; then
      printf '%s\n' '[]'
    else
      return 1
    fi
  }
}
write_candidate_cache() {
  local rows='' number issue row
  for number in "$@"; do
    issue="$(jq -cn --argjson n "$number" '{number:$n,title:("split child "+($n|tostring)),body:"Split child from parent #899",state:"OPEN",labels:[{name:"ready-for-agent"}],createdAt:"2026-12-14T00:00:00Z",updatedAt:"2026-12-14T00:00:00Z",subIssues:{totalCount:0,nodes:[]},subIssuesSummary:{total:0,completed:0},blockedBy:{nodes:[]}}')"
    printf -v row '%s\tpr\tfixture\t["ready-for-agent"]\t%s\t2026-12-14T00:00:00Z\t0' "$number" "$(printf '%s' "$issue" | base64 -w0)"
    [[ -z "$rows" ]] || rows+=$'\n'
    rows+="$row"
  done
  jq -cn --arg rows "$rows" --argjson created_at "$(date +%s)" '{schema:4,created_at:$created_at,rows:$rows}' > "$A/intake-candidates.json"
}
waiters 16
register_new_issues 0 true
jq -e 'any(.units[]; .id=="issue-900")' "$UNITS" >/dev/null || fail '16 footprint waiters blocked intake'
waiters 32
: > "$LOG"
register_new_issues 0 true
jq -e '(.units | length)==32' "$UNITS" >/dev/null || fail 'total ceiling allowed intake'
grep -Fq 'intake held: 32 total units upstream (ceiling 32)' "$LOG" || fail 'total ceiling did not log its hold'
# Running development stages consume upstream capacity; all three exclusions share the pending predicate.
jq -n '{units: ([range(0;16) | {id:("running-"+tostring),stage:"review"}] +
  [{id:"supervisor",stage:"implement-pending",supervisor_owned:true},
   {id:"size",stage:"repair-pending",history:[{stage:"supervisor-escalated",result:"size admission: too large"}]}])}' > "$UNITS"
: > "$LOG"
register_new_issues 0 true
jq -e '(.units | length)==18' "$UNITS" >/dev/null || fail 'running units did not consume upstream capacity'
grep -Fq 'intake held: 16 units upstream (max_upstream 16)' "$LOG" || fail 'eligible upstream count included excluded units or omitted running units'
# The ceiling also limits predecessor admission when the merge queue is full.
waiters 31
jq '.units += [{id:"merge",stage:"ready-to-merge"},{id:"blocked",stage:"blocked-external",blocked_on:901}]' "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"
CFG='{"issue_intake":{"enabled":true,"max_upstream":16,"max_ready":1,"ready_buffer":0}}'
predecessor_candidates() { intake_candidates; printf '901\tpr\tfixture\t[]\t%s\n' "$(printf '%s' '{"number":901,"state":"OPEN","subIssuesSummary":{"total":0},"labels":[{"name":"ready-for-agent"}]}' | base64 -w0)"; }
register_new_issues 0 true
jq -e '[.units[] | select(.stage=="implement-pending")] | length == 32' "$UNITS" >/dev/null || fail 'ceiling did not limit predecessor batch'
# Resuming an existing handoff from outside upstream cannot bypass the ceiling.
CFG='{"issue_intake":{"enabled":true,"max_upstream":16,"max_ready":30}}'
mkdir -p "$AGENT_HOME/state"
printf '%s\n' '{"state":"ready-for-agent","scheduler_handoff":{"episode":"new"}}' > "$AGENT_HOME/state/902.json"
existing_handoff_candidates() { printf '902\tpr\thandoff\t[]\n'; }
worktree_cleanup_block_reason() { return 1; }
waiters 32
jq '.units += [{id:"issue-902",issue:902,stage:"parked",lane:"pr",history:[]}]' "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"
: > "$LOG"
register_new_issues 1 reuse
jq -e '.units[] | select(.id=="issue-902") | .stage=="parked"' "$UNITS" >/dev/null || fail 'handoff bypassed total ceiling'
grep -Fq 'ceiling 32); handoff issue #902 deferred' "$LOG" || fail 'handoff ceiling hold not logged'
jq 'del(.units[0])' "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"
register_new_issues 1 reuse
jq -e '.units[] | select(.id=="issue-902") | .stage=="implement-pending"' "$UNITS" >/dev/null || fail 'handoff did not resume when ceiling had room'
# Held target: a full pass takes nothing, does no candidate work, and leaves the hold marker the station reads.
walked="$test_env_root/walked"; marker="$A/intake-held-since"
predecessor_candidates() { : > "$walked"; }
intake_candidates() { : > "$walked"; printf '900\tpr\tfixture\t[]\t%s\n' "$(printf '%s' '{"number":900,"state":"OPEN","subIssuesSummary":{"total":0},"labels":[{"name":"ready-for-agent"}]}' | base64 -w0)"; }
intake_footprint_snapshot() { : > "$walked"; echo '[]'; }
CFG='{"issue_intake":{"enabled":true,"max_upstream":16,"max_ready":30,"ready_buffer":0}}'
jq -n '{units: [range(0;8) | {id:("p-"+tostring),stage:"implement-pending"}]}' > "$UNITS"
rm -f "$walked" "$marker"; : > "$LOG"
register_new_issues 0
grep -Fq 'intake held: startable pending 8 meets target 8 (live 0 max 8)' "$LOG" || fail 'held line text changed or missing'
jq -e 'all(.units[]; .id != "issue-900")' "$UNITS" >/dev/null || fail 'a full buffer admitted an ordinary candidate'
[[ -s "$marker" ]] || fail 'a held pass left no marker'
printf '%s\n' 2026-11-07T00:00:00Z > "$marker"
register_new_issues 0
[[ "$(cat "$marker")" == 2026-11-07T00:00:00Z ]] || fail 'a second held pass moved the hold start'
# Handoffs resume known units while held: they are not new intake, and the ceiling still bounds them.
printf '%s\n' '{"state":"ready-for-agent","scheduler_handoff":{"episode":"held"}}' > "$AGENT_HOME/state/903.json"
existing_handoff_candidates() { printf '903\tpr\thandoff\t[]\n'; }
jq '.units += [{id:"issue-903",issue:903,stage:"parked",lane:"pr",history:[]}]' "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"
register_new_issues 1 reuse
jq -e '.units[] | select(.id=="issue-903") | .stage=="implement-pending"' "$UNITS" >/dev/null || fail 'held target blocked a handoff'
[[ -s "$marker" ]] || fail 'a handoff pass cleared the hold'
# Room again: the pass adds a unit and the marker goes.
jq -n '{units: []}' > "$UNITS"
register_new_issues 0
jq -e 'any(.units[]; .id=="issue-900")' "$UNITS" >/dev/null || fail 'intake did not add once the target had room'
[[ ! -e "$marker" ]] || fail 'adding a unit left the hold marker'
# Two ticks with a consumed handoff row: the existing pass must not clear or restart the hold, so the station can see it age past 2 x bound.
printf '%s\n' '{"state":"ready-for-agent","scheduler_handoff":{"episode":"done"}}' > "$AGENT_HOME/state/905.json"
printf '%s\n' '{"state":"ready-for-agent","state_changed_at":"2026-11-06T00:00:00Z"}' > "$AGENT_HOME/state/906.json"
existing_handoff_candidates() { printf '905\tpr\thandoff\t[]\n'; }
jq -n '{units: ([range(0;8) | {id:("p-"+tostring),stage:"implement-pending"}] + [{id:"issue-905",issue:905,stage:"review",lane:"pr",hold_handoff_episode:"done",history:[]}])}' > "$UNITS"
printf '%s\n' 2026-11-07T00:00:00Z > "$marker"
for tick in 1 2; do
  : > "$LOG"
  register_new_issues 1 reuse
  grep -Fq 'consumed=1' "$LOG" || fail "tick $tick: the handoff row was not consumed"
  [[ "$(cat "$marker")" == 2026-11-07T00:00:00Z ]] || fail "tick $tick: the existing pass moved the hold start"
  register_new_issues 0
  grep -Fq 'intake held: startable pending' "$LOG" || fail "tick $tick: full pass was not held"
  [[ "$(cat "$marker")" == 2026-11-07T00:00:00Z ]] || fail "tick $tick: the held pass moved the hold start"
done
station() {
  local now="$1" created_at issue encoded row
  created_at="$(date -u -d "$now" +%s)"
  issue='{"number":906,"title":"held wait","body":"","state":"OPEN","labels":[{"name":"ready-for-agent"}],"subIssuesSummary":{"total":0}}'
  encoded="$(printf '%s' "$issue" | base64 -w0)"
  printf -v row '906\tpr\theld wait\t["ready-for-agent"]\t%s' "$encoded"
  jq -cn --argjson created_at "$created_at" --arg rows "$row" '{schema:4,created_at:$created_at,rows:$rows}' > "$A/intake-candidates.json"
  python3 "$script_dir/health-live-fixture.py" station_health --runtime "$A" --agent-home "$AGENT_HOME" --pause-file "$AGENT_HOME/PAUSE" --now "$now" >/dev/null
  jq -r .stations.intake.status "$A/station-health.json"
}
[[ "$(station 2026-11-07T01:40:00Z)" == HELD ]] || fail 'a hold under 2 x bound must be HELD'
[[ "$(station 2026-11-07T03:10:00Z)" == STALLED ]] || fail 'a hold past 2 x bound must be STALLED'
# units_update: a no-op writes nothing (mtime and inode kept, so the history view cache lives), a change writes, a jq failure keeps the ledger.
jq -n '{units: [{id:"u1",stage:"implement-pending",history:[]}]}' > "$UNITS"
units_update '.'
stat_of() { stat -c '%i %y' "$UNITS"; }
temps() { compgen -G "$UNITS.noop.*" || compgen -G "$UNITS.tmp.*" || true; }
read -t 0.05 <> <(:) || true
before="$(stat_of)"
units_update '.units[0].stage |= .' || fail 'a no-op update returned nonzero'
[[ "$(stat_of)" == "$before" ]] || fail 'a no-op update rewrote the ledger'
read -t 0.05 <> <(:) || true
units_update '.units[0].stage = "review"' || fail 'a real update returned nonzero'
jq -e '.units[0].stage == "review"' "$UNITS" >/dev/null || fail 'a real update did not write'
[[ "$(stat_of)" != "$before" ]] || fail 'a real update kept the old file time and inode'
cp "$UNITS" "$test_env_root/units.keep"; before="$(stat_of)"; rc=0
units_update 'error("boom")' 2>/dev/null || rc=$?
(( rc != 0 )) || fail 'a jq failure returned zero'
[[ "$(stat_of)" == "$before" ]] && cmp -s "$UNITS" "$test_env_root/units.keep" || fail 'a jq failure touched the ledger'
[[ -z "$(temps)" ]] || fail "temp file left behind: $(temps)"
(
  CFG='{"issue_intake":{"enabled":true,"max_upstream":16,"max_ready":30,"ready_buffer":0}}'
  jq -n '{units:[range(1;17) | {id:("issue-"+tostring),issue:.,stage:"implement-pending",labels:[],created_at:"2026-11-01T00:00:00Z"}]}' > "$UNITS"
  intake_candidates() { printf '900\tpr\tpriority\t["reporter:example"]\t%s\n' "$(printf '%s' '{"number":900,"state":"OPEN","subIssuesSummary":{"total":0},"labels":[{"name":"ready-for-agent"},{"name":"reporter:example"}]}' | base64 -w0)"; }
  issue_unit_task() { printf '%s\n' '{"task":"fixture","body_blocked_by":[],"labels":["ready-for-agent","reporter:example"]}'; }
  register_new_issues 0
  jq -e 'any(.units[]; .id=="issue-900") and (.units | length) == 17' "$UNITS" >/dev/null || fail 'a full ordinary buffer excluded the priority issue'
  [[ "$(dispatch_order | jq -sr '.[0].id')" == issue-900 ]] || fail 'new priority issue did not dispatch before older ordinary issues'
)
(
  CFG='{"issue_intake":{"enabled":true,"max_upstream":16,"max_ready":30,"ready_buffer":100}}'
  jq -n '{units:[range(1;32) | {id:("issue-"+tostring),issue:.,stage:"implement-pending",labels:[]}]}' > "$UNITS"
  intake_candidates() { local n; for n in 900 901; do printf '%s\tpr\tpriority\t["reporter:example"]\t%s\n' "$n" "$(jq -cn --argjson n "$n" '{number:$n,state:"OPEN",subIssuesSummary:{total:0},labels:[{name:"ready-for-agent"},{name:"reporter:example"}]}' | base64 -w0)"; done; }
  issue_unit_task() { printf '%s\n' '{"task":"fixture","body_blocked_by":[],"labels":["ready-for-agent","reporter:example"]}'; }
  register_new_issues 0
  jq -e '(.units | length) == 32 and any(.units[]; .id=="issue-900") and all(.units[]; .id != "issue-901")' "$UNITS" >/dev/null || fail 'priority admission exceeded the total upstream ceiling'
)
(
  unset -f footprint_waiters_revalidate
  source "$script_dir/scheduler.d/footprint.sh"
  jq -n '{units:[
    {id:"owner",stage:"implement",footprint:["packages/split"],history:[]},
    {id:"waiter",stage:"implement-pending",footprint:["packages/split/src/child.ts"],footprint_wait_owner:"owner",footprint_wait_since:"2026-12-14T00:00:00Z",history:[]}
  ]}' > "$UNITS"
  printf '%s\n' '{"workers":[]}' > "$WORKERS"
  TICK_DISPATCH_PENDING_ACTIVE=true
  TICK_FOOTPRINT_WAIT_CACHE_VALID=false
  declare -A TICK_FOOTPRINT_WAIT_CACHE=() TICK_FOOTPRINT_WAIT_EPOCH=() TICK_FOOTPRINT_WAIT_STAGE=()
  declare -a TICK_FOOTPRINT_WAIT_IDS=()
  units_update '.units |= map(if .id=="owner" then .stage="repair-pending" else . end)' || fail 'repair_pending_owner_keeps_conflicting_waiter_out_of_upstream: could not move owner'
  footprint_owner_transition owner implement repair-pending || fail 'repair_pending_owner_keeps_conflicting_waiter_out_of_upstream: transition failed'
  footprint_waiters_revalidate || fail 'repair_pending_owner_keeps_conflicting_waiter_out_of_upstream: revalidation failed'
  [[ "$TICK_FOOTPRINT_WAIT_CACHE_VALID" == true ]] \
    || fail 'repair_pending_owner_keeps_conflicting_waiter_out_of_upstream: queued owner bypassed the waiter snapshot cache'
  jqf -e '.units[] | select(.id=="waiter") | .footprint_wait_owner=="owner"' "$UNITS" >/dev/null \
    || fail 'repair_pending_owner_keeps_conflicting_waiter_out_of_upstream: the live overlap lost its owner mark'
  eligible="$(jqf "[.units[] | select(.stage | test(\"^(implement|review|rereview|repair)(-pending)?$\")) $(intake_eligible_filter)] | length" "$UNITS")"
  [[ "$eligible" == 1 ]] \
    || fail "repair_pending_owner_keeps_conflicting_waiter_out_of_upstream: expected 1 eligible unit, got $eligible"
  printf '%s\n' 'repair_pending_owner_keeps_conflicting_waiter_out_of_upstream: pass'
)
(
  load_real_intake_footprints
  ZF_ISSUE_STATE_DIR="$AGENT_HOME/state"
  mkdir -p "$ZF_ISSUE_STATE_DIR" "$ROOT/packages/split/src" "$ROOT/tools"
  : > "$ROOT/tools/comment-baseline.txt"
  for pair in '910:packages/split' '911:packages/split/src' '912:tools/comment-baseline.txt' '913:tools/comment-baseline.txt' '914:packages/split/src/second.ts'; do
    number="${pair%%:*}"
    path="${pair#*:}"
    jq -cn --arg path "$path" '{expected_paths:[$path]}' > "$ZF_ISSUE_STATE_DIR/$number.json"
  done
  TICK_FOOTPRINT_HOT_CONFLICT_PATHS_LOADED=true
  TICK_FOOTPRINT_HOT_CONFLICT_PATHS='[]'
  jq '.teammate_pr_authors=[]' "$HAND_PRIORITY_STATE" > "$test_env_root/intake-priority.json"
  HAND_PRIORITY_STATE="$test_env_root/intake-priority.json"
  export HAND_PRIORITY_STATE
  CFG='{"issue_intake":{"enabled":true,"max_upstream":16,"max_ready":30,"ready_buffer":0,"refill_max":5}}'
  write_candidate_cache 910 911 912 913 914
  jq -n '{units:[]}' > "$UNITS"
  rm -f "$A/intake-full-tick-at"
  register_new_issues 0 true
  jqf -e '.units | length == 5
    and any(.[]; .issue==911 and .footprint_wait_owner=="issue-910")
    and any(.[]; .issue==914 and .footprint_wait_owner=="issue-911")
    and any(.[]; .issue==913 and .footprint_wait_owner=="issue-912")' "$UNITS" >/dev/null \
    || fail 'split_children_overlap_wait_outside_upstream: directory and shared-file conflicts were not held behind earlier candidates'
  eligible="$(jqf "[.units[] | select(.stage | test(\"^(implement|review|rereview|repair)(-pending)?$\")) $(intake_eligible_filter)] | length" "$UNITS")"
  [[ "$eligible" == 2 ]] \
    || fail "split_children_overlap_wait_outside_upstream: expected two startable units, got $eligible"
  units_update '.units |= map(if .id=="issue-910" then .stage="review" else . end)' || fail 'split_children_overlap_wait_outside_upstream: could not release the first split child'
  footprint_owner_transition issue-910 implement-pending review || fail 'split_children_overlap_wait_outside_upstream: first owner release failed'
  footprint_waiters_revalidate || fail 'split_children_overlap_wait_outside_upstream: first release revalidation failed'
  jqf -e '.units[] | select(.id=="issue-914") | .footprint_wait_owner=="issue-911"' "$UNITS" >/dev/null \
    || fail 'split_children_overlap_wait_outside_upstream: third child did not remain behind the second after first release'
  eligible="$(jqf "[.units[] | select(.stage | test(\"^(implement|review|rereview|repair)(-pending)?$\")) $(intake_eligible_filter)] | length" "$UNITS")"
  [[ "$eligible" == 3 ]] \
    || fail "split_children_overlap_wait_outside_upstream: expected 3 startable units after first release, got $eligible"
  units_update '.units |= map(if .id=="issue-911" then .stage="review" else . end)' || fail 'split_children_overlap_wait_outside_upstream: could not release the second split child'
  footprint_owner_transition issue-911 implement-pending review || fail 'split_children_overlap_wait_outside_upstream: second owner release failed'
  jqf -e '.units[] | select(.id=="issue-914") | (has("footprint_wait_owner") | not)' "$UNITS" >/dev/null \
    || fail 'split_children_overlap_wait_outside_upstream: third child remained blocked after second release'
  printf '%s\n' 'split_children_overlap_wait_outside_upstream: pass'
)
(
  load_real_intake_footprints
  ZF_ISSUE_STATE_DIR="$AGENT_HOME/state"
  mkdir -p "$ZF_ISSUE_STATE_DIR" "$ROOT/packages/split/src"
  jq '.teammate_pr_authors=[]' "$HAND_PRIORITY_STATE" > "$test_env_root/intake-priority.json"
  HAND_PRIORITY_STATE="$test_env_root/intake-priority.json"
  export HAND_PRIORITY_STATE
  TICK_FOOTPRINT_HOT_CONFLICT_PATHS_LOADED=true
  TICK_FOOTPRINT_HOT_CONFLICT_PATHS='[]'
  TICK_DISPATCH_PENDING_ACTIVE=false
  CFG='{"issue_intake":{"enabled":true,"max_upstream":3,"max_ready":30,"ready_buffer":0,"refill_max":2}}'
  write_candidate_cache 900
  rm -f "$A/intake-full-tick-at"
  jq -n '{units:[
    {id:"issue-920",issue:920,stage:"repair-pending",task:"fixture task",footprint:["packages/split"],history:[]},
    {id:"issue-921",issue:921,stage:"implement-pending",task:"fixture task",footprint:["packages/split/src/child.ts"],history:[]},
    {id:"issue-922",issue:922,stage:"review",task:"fixture task",history:[]}
  ]}' > "$UNITS"
  printf '%s\n' '{"workers":[]}' > "$WORKERS"
  : > "$LOG"
  register_new_issues 0 true
  jqf -e '.units[] | select(.id=="issue-921") | .footprint_wait_owner=="issue-920"' "$UNITS" >/dev/null \
    || fail 'legacy_unmarked_overlap_restored_before_upstream_cap: the existing overlap was not reconstructed'
  jqf -e 'any(.units[]; .id=="issue-900")' "$UNITS" >/dev/null \
    || fail 'legacy_unmarked_overlap_restored_before_upstream_cap: intake remained held at max_upstream'
  grep -Fq 'intake held: 3 units upstream (max_upstream 3)' "$LOG" \
    && fail 'legacy_unmarked_overlap_restored_before_upstream_cap: the stale overlap still produced an upstream hold'
  printf '%s\n' 'legacy_unmarked_overlap_restored_before_upstream_cap: pass'
)
(
  CFG='{"issue_intake":{"enabled":true,"max_upstream":16,"max_ready":30,"ready_buffer":0}}'
  jq -n '{units:[range(0;16) as $i | {id:("running-"+($i|tostring)),issue:(900+$i),stage:"review",labels:["reporter:example"]}]}' > "$UNITS"
  printf '%s\n' '{"workers":[]}' > "$WORKERS"
  intake_gh_read() {
    [[ "$1 $2" == 'issue list' ]] || return 1
    printf '%s\n' "$*" >> "$A/promotion-api-calls"
    if [[ " $* " == *' --label capacity-candidate '* ]]; then
      printf '%s\n' '[{"number":998,"createdAt":"2026-12-14T00:00:00Z","labels":[{"name":"capacity-candidate"},{"name":"founder-test"}],"title":"bypass candidate"}]'
    else
      printf '%s\n' '[]'
    fi
  }
  TRANSITIONS="$A/promotion-transitions"
  issue_transition() { printf '%s\t%s\t%s\n' "$@" >> "$TRANSITIONS"; }
  rm -f "$A/promotion-api-calls"
  empty_candidate_cache="$A/intake-candidates.json.capacity-empty"
  if [[ -e "$empty_candidate_cache" ]]; then rm -- "$empty_candidate_cache"; fi
  : > "$TRANSITIONS"
  register_new_issues 0
  grep -Fq -- '--label capacity-candidate' "$A/promotion-api-calls" \
    || fail 'priority-only intake did not request bypass-only candidate promotion'
  grep -Fxq $'998\tready-for-agent\tintake-capacity-available' "$TRANSITIONS" \
    || fail 'priority-only intake did not promote bypass candidate #998 to ready-for-agent'
)
(
  load_real_intake_footprints
  REPO=example-maintainer/example-repo
  MAX=8
  CFG='{"issue_intake":{"enabled":true,"max_upstream":16,"max_ready":30,"ready_buffer":0}}'
  HANDOFF_PR_CENSUS='[]'
  HANDOFF_CENSUS_PARTIAL=0
  TICK_HOTFIX_ISSUES_LOADED=true
  TICK_HOTFIX_ISSUES='[]'
  jq -n '{units:[]}' > "$UNITS"
  footprint_waiters_revalidate() { [[ "$FOOTPRINT_FAILURE" != revalidate ]]; }
  intake_footprint_snapshot() {
    case "$FOOTPRINT_FAILURE" in
      snapshot) return 1 ;;
      reverse) printf '%s\n' not-json ;;
      *) printf '%s\n' '[]' ;;
    esac
  }
  intake_footprint_waiters_reconcile() { [[ "$FOOTPRINT_FAILURE" != reconcile ]]; }
  intake_gh_read() {
    [[ "$1 $2" == 'issue list' && " $* " == *' --label capacity-candidate '* ]] || return 1
    printf '%s\n' '[{"number":998,"createdAt":"2026-12-14T00:00:00Z","labels":[{"name":"capacity-candidate"},{"name":"founder-test"}],"title":"bypass candidate"}]'
  }
  issue_intake_admission_lock_take() {
    local fd_var="$1"
    printf -v "$fd_var" '%s' 9
  }
  issue_intake_admission_lock_release() { :; }
  TRANSITIONS="$A/footprint-bypass-transitions"
  issue_transition() { printf '%s\t%s\t%s\n' "$@" >> "$TRANSITIONS"; }
  for FOOTPRINT_FAILURE in revalidate snapshot reconcile reverse; do
    if [[ -e "$A/intake-candidates.json.capacity-empty" ]]; then rm -- "$A/intake-candidates.json.capacity-empty"; fi
    : > "$TRANSITIONS"
    register_new_issues_pass 0 false
    grep -Fxq $'998\tready-for-agent\tintake-capacity-available' "$TRANSITIONS" \
      || fail "footprint $FOOTPRINT_FAILURE refusal did not promote bypass candidate #998"
  done
)
echo 'intake-wip.test.sh: pass'
