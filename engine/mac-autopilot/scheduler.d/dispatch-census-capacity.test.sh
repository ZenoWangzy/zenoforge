#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
HAND_PRIORITY_STATE="$(mktemp)"; jq '. + {"reporter_label":"reporter:example","teammate_pr_authors":["teammate-a","teammate-b"]}' "$(dirname -- "${BASH_SOURCE[0]}")/../../state/hand-priority.json" > "$HAND_PRIORITY_STATE"; export HAND_PRIORITY_STATE

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/../.." && pwd -P)"
fixture="$test_env_root/dispatch-census-capacity"
mkdir -p "$fixture/repo" "$fixture/supervisor/autopi/alerts" "$fixture/agent"
export MAC_AUTOPILOT_ROOT="$fixture/repo"
export MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor"
export MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
export GH_REPO=fixture-org/fixture-repo
export ZF_AGENT_GIT_USER_EMAIL=zenoforge-agent@users.noreply.github.com
export REQUIRED_PR_CHECKS_FILE="$engine_dir/mac-autopilot/required-pr-checks.json"
jq '.max_workers=8 | .implement_cap=8 | .hotfix_lane.supervisor_owned=false' \
  "$engine_dir/mac-autopilot/config.template.json" > "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '%s\n' '{"units":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
dispatch_if_room_definition="$(declare -f dispatch_if_room)"
priority_admission_has_room() { return 0; }
ticket_budget_reason_real="$(declare -f ticket_budget_reason)"

LOG="$MAC_AUTOPILOT_RUNTIME_DIR/scheduler.log"
UNITS="$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
WORKERS="$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
STAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
NOW_EPOCH="$(date +%s)"
SCHED_LOCK_HELD=true
DRY_RUN=0
REPO=test/repo

fail() { echo "dispatch-census-capacity.test.sh: $*" >&2; exit 1; }
write_workers() { # n live implement workers
  jq -n --argjson n "$1" '{workers:[range(1; ($n + 1)) | {pid:(100000 + .),unit:("busy-" + tostring),type:"implement"}]}' > "$WORKERS"
  LIVE_WORKER_CACHE_UNTIL=0
}

GH_CALLS="$fixture/gh-calls"
FIXTURE_PRS="$fixture/prs.json"
sha=2222222222222222222222222222222222222222
DISPATCH_FIXTURE_HEAD="$sha"
jq -n --arg sha "$sha" '[{number:503,headRefOid:$sha,headRefName:"agent/issue-4903",baseRefName:"main",
  isDraft:false,title:"fixture",labels:[],body:"",statusCheckRollup:[],mergeable:"UNKNOWN",createdAt:"2026-11-03T00:00:00Z"}]' > "$FIXTURE_PRS"
: > "$GH_CALLS"
pr_rest_response() {
  local payload
  payload="$(jq -c 'map({number, state:"open", draft:(.isDraft // false), head:{ref:.headRefName,sha:.headRefOid},
    base:{ref:.baseRefName},title,body,labels,mergeable:(if .mergeable == "MERGEABLE" then true elif .mergeable == "CONFLICTING" then false else null end),
    created_at:.createdAt,updated_at:.updatedAt})' "$FIXTURE_PRS")"
  printf 'HTTP/2 200 OK\r\nETag: "open-prs"\r\n\r\n%s\n' "$payload"
}
gh() {
  printf '%s %s\n' "${1:-}" "${2:-}" >> "$GH_CALLS"
  case "${1:-} ${2:-}" in
    'api --paginate')
      [[ "$3" == *"/commits?per_page=100" ]] || return 97
      printf '%s\n' '[{"author":{"login":"factory-bot"},"commit":{"author":{"email":"zenoforge-agent@users.noreply.github.com"}}}]' ;;
    'api repos/{owner}/{repo}/pulls/'*) jq -cn --arg login "${PR_AUTHOR:-factory-bot}" --arg sha "$DISPATCH_FIXTURE_HEAD" '{user:{login:$login},base:{repo:{owner:{login:"fixture-org"}}},head:{sha:$sha}}' ;;
    'api -i') pr_rest_response ;;
    'pr list') cat "$FIXTURE_PRS" ;;
    'pr view') printf 'CONFLICTING %s\n' "$sha" ;; # the one GitHub re-check merge_conflict_to_repair makes
    *) printf 'unexpected gh query during dispatch: %s\n' "$*" >&2; return 97 ;;
  esac
}
dispatch_issue_collect() {
  DISPATCH_ISSUE_STATES="$(printf '%s\n' "$@" | command jq -Rn '[inputs | tonumber as $number | {key:($number | tostring),value:{number:$number,state:"OPEN",assignees:[],labels:[]}}] | from_entries')"
}
dispatch_teammate_pr_collect() { DISPATCH_TEAMMATE_PR_CENSUS='[]'; }
alive() { return 0; }
SCHEDULER_AGENT_LIB="$fixture/supervisor-inbox-test.sh"
printf '%s\n' 'supervisor_inbox_append_once() { :; }' > "$SCHEDULER_AGENT_LIB"

pr_stage_units() { # one unit per dispatch stage, none at stop-loss/advisor/reopen boundaries
  jq -n '{units:[
    {id:"issue-4901",stage:"repair-pending",pr:501,branch:"agent/issue-4901",lane:"pr",title:"fixture repair",
     review_report:"review-501.md",history:[]},
    {id:"issue-4902",stage:"rereview-pending",pr:502,branch:"agent/issue-4902",lane:"pr",title:"fixture rereview",history:[]},
    {id:"issue-4903",stage:"review-pending",pr:503,branch:"agent/issue-4903",lane:"pr",title:"fixture review",history:[]},
    {id:"issue-4904",stage:"implement-pending",task:"fixture task text",branch:"agent/issue-4904",lane:"pr",title:"fixture implement",history:[]}]}' > "$UNITS"
}

# A full factory (live == max_workers) must dispatch nothing and read no PR census: every
# PR-stage candidate dies at room_for's capacity check, so the census fetch is pure waste
# (12h of live logs: 51/387 refills at 8/8 each paid a 9-15s `gh pr list`).
pr_stage_units
write_workers 8
for mode in true false; do
  : > "$GH_CALLS"; : > "$LOG"
  dispatch_pending "$mode"
  [[ -z "$(cat "$GH_CALLS")" ]] || fail "full-capacity dispatch_pending (refill=$mode) made gh calls: $(tr '\n' ';' < "$GH_CALLS")"
  grep -Fq 'capacity 8/8' "$LOG" || fail "full-capacity dispatch_pending (refill=$mode) never reached the capacity skip"
done

# At capacity a refill stops at the first unit. A full tick's pass walks every unit, so parks and holds still run.
walk_stops() { grep -c 'dispatch walk stopped at capacity 8/8' "$LOG" || true; }
walk_skips() { grep -c 'skip dispatch unit=.*capacity 8/8' "$LOG" || true; }
: > "$LOG"; dispatch_pending false
[[ "$(walk_stops)" == 0 && "$(walk_skips)" -ge 2 ]] || fail "the first pass of a full tick did not walk every unit: $(cat "$LOG")"
: > "$LOG"; dispatch_pending true
[[ "$(walk_stops)" == 1 && "$(walk_skips)" == 0 ]] || fail "a refill walked at capacity: $(cat "$LOG")"

# Capacity free: the first PR-stage candidate that passes room_for still gets exactly one
# fresh census, and the review dispatch proceeds on it (no per-PR view fallbacks).
dispatch_calls=0
pick_review_for_unit() { PICK_MODEL=fixture; PICK_EFFORT=high; return 0; }
verify_handoff_delivery() { return 0; }
ensure_clone() { printf '%s\n' "$ROOT"; }
checkout_pr_head() { return 0; }
review_prompt() { :; }
arbiter_rule() { :; }
hotpatch_rule() { :; }
supervisor_rule() { :; }
dispatch_if_room() { dispatch_calls=$((dispatch_calls + 1)); return 0; }
jq -n '{units:[{id:"issue-4903",stage:"review-pending",pr:503,branch:"agent/issue-4903",lane:"pr",title:"fixture review",history:[]}]}' > "$UNITS"
write_workers 7
: > "$GH_CALLS"; : > "$LOG"
tick_prs_changed
dispatch_pending true
[[ "$(cat "$GH_CALLS")" == 'api -i' ]] || fail "expected exactly one REST census read at 7/8, got: $(tr '\n' ';' < "$GH_CALLS")"
[[ "$dispatch_calls" == 1 ]] || fail "admitted review candidate was not dispatched (calls=$dispatch_calls)"
# One steps line per pass: every row step it ran, with seconds and counts, in the shape of `intake detail steps`.
steps_line="$(grep -F 'dispatch detail steps refill=true' "$LOG")" || fail "no dispatch steps line: $(cat "$LOG")"
for step in order row_head room_for review_target reviewer_pick clone checkout prompt dispatch; do
  [[ "$steps_line" =~ \ $step=[0-9]+\.[0-9]{3}s/1/cpu=([0-9]+\.[0-9]{3}|unknown)s(\ |$) ]] || fail "steps line lacks $step/1 with CPU: $steps_line"
done

(
  jq -n '{units:[{id:"issue-4903",issue:4903,stage:"review-pending",pr:503,branch:"agent/issue-4903",lane:"pr",title:"fixture review",history:[]}]}' > "$UNITS"
  slow_call_yield() { shift; "$@"; [[ "$SCHED_LOCK_HELD" != true ]] || LIVE_WORKER_CACHE_UNTIL=0; }
  dispatch_issue_collect() { local old_until="$LIVE_WORKER_CACHE_UNTIL"; write_workers 8; LIVE_WORKER_CACHE_UNTIL="$old_until"; DISPATCH_ISSUE_STATES='{"4903":{"number":4903,"state":"OPEN","assignees":[],"labels":[]}}'; snapshot_calls=$((snapshot_calls + 1)); }
  dispatch_teammate_pr_collect() { DISPATCH_TEAMMATE_PR_CENSUS='[]'; }
  tick_prs_changed() { :; }
  ready_changes_requested_sweep() { :; }
  for snapshot_lock in true false; do
    write_workers 7
    TICK_PRS='[]'; dispatch_calls=0; snapshot_calls=0; : > "$LOG"; SCHED_LOCK="$fixture/snapshot-lock"; SCHED_LOCK_HELD="$snapshot_lock"
    dispatch_pending false
    [[ "$snapshot_calls" == 1 && "$dispatch_calls" == 0 ]] && grep -Fq 'capacity 8/8' "$LOG" || fail "a worker added during the issue snapshot was missed by the capacity check (lock=$snapshot_lock snapshots=$snapshot_calls calls=$dispatch_calls log=$(cat "$LOG"))"
  done
) || exit 1

# A failed pass-level host sample skips normal implement body reads, while review still reaches its PR target.
jq -n '{units:[
  {id:"issue-4910",stage:"implement-pending",task:"fixture task",branch:"agent/issue-4910",lane:"pr",history:[]},
  {id:"issue-4911",stage:"implement-pending",task:"fixture task",branch:"agent/issue-4911",lane:"pr",history:[]},
  {id:"issue-4912",stage:"implement-pending",task:"fixture task",branch:"agent/issue-4912",lane:"pr",history:[]},
  {id:"issue-4903",stage:"review-pending",pr:503,branch:"agent/issue-4903",lane:"pr",title:"fixture review",history:[]}
]}' > "$UNITS"
write_workers 7
host_admission_saved="$(declare -f priority_admission_has_room)"
review_target_saved="$(declare -f unit_review_target)"
review_conflict_saved="$(declare -f review_conflict_to_repair)"
body_saved="$(declare -f park_if_body_blocked)"
gh_saved="$(declare -f gh)"
dispatch_if_room_saved="$(declare -f dispatch_if_room)"
REVIEW_TARGET_CALLS="$fixture/review-target-calls"
REVIEW_FIXTURE_SHA="$sha"
host_admission_calls=0
priority_admission_has_room() {
  host_admission_calls=$((host_admission_calls + 1))
  [[ "${LUNA_CPU_TARGET:-}" == "${AUTOPI_DISPATCH_CPU_TARGET:-101}" ]] || fail "pass host probe changed CPU target to ${LUNA_CPU_TARGET:-unset}"
  [[ "$2" == 0 ]] || fail "pass host probe used waiter age $2 instead of the fresh-waiter age"
  local cache_key="$1:$2:${LUNA_CPU_TARGET:-85}"
  TICK_PRIORITY_ADMISSION_CACHE[$cache_key]='hold|fixture host full'
  BOX_ROOM_WHY='fixture host full'; return 1
}
unit_review_target() { printf '%s\n' "$1" >> "$REVIEW_TARGET_CALLS"; printf '%s %s' "$REVIEW_FIXTURE_SHA" "$REVIEW_FIXTURE_SHA"; }
review_conflict_to_repair() { return 1; }
body_calls=(); park_if_body_blocked() { local body_id; body_id="$(jqf -r .id <<<"$1")"; body_calls+=("$body_id"); gh issue view "$body_id" >/dev/null; return 1; }
gh() {
  printf '%s %s\n' "${1:-}" "${2:-}" >> "$GH_CALLS"
  case "${1:-} ${2:-}" in
    'pr list') cat "$FIXTURE_PRS" ;;
    'issue view') printf '%s\n' '{"state":"OPEN"}' ;;
    *) printf 'unexpected gh query during host-capacity dispatch: %s\n' "$*" >&2; return 97 ;;
  esac
}
: > "$REVIEW_TARGET_CALLS"; dispatch_calls=0; PR_AUTHOR=teammate-a; : > "$GH_CALLS"; : > "$LOG"; : > "$A/.dispatch-why"
tick_prs_changed; dispatch_if_room() { dispatch_calls=$((dispatch_calls + 1)); return 1; }
dispatch_pending true
[[ "${#body_calls[@]}" == 0 ]] || fail "host-blocked implement rows read issue bodies: ${body_calls[*]}"
! grep -q '^issue view issue-491' "$GH_CALLS" || fail "host-blocked implement rows made per-issue GitHub reads: $(tr '\n' ';' < "$GH_CALLS")"
[[ "$(wc -l < "$REVIEW_TARGET_CALLS")" == 1 && "$dispatch_calls" == 1 ]] || fail "review was not evaluated alongside host-blocked implementations (targets=$(wc -l < "$REVIEW_TARGET_CALLS") dispatches=$dispatch_calls)"
[[ "$host_admission_calls" == 1 ]] || fail "dispatch pass sampled host admission $host_admission_calls times"
[[ "$(grep -Fc 'dispatch skip-all reason=host-capacity units=3 why=fixture host full' "$LOG")" == 1 ]] || fail "host-capacity skip-all summary was not emitted once: $(cat "$LOG")"
for unit in issue-4910 issue-4911 issue-4912; do
  grep -Fqx "$unit"$'\thost-capacity' "$A/.dispatch-why" || fail "$unit has no host-capacity dispatch_why record"
done
! grep -Fqx $'issue-4903\thost-capacity' "$A/.dispatch-why" || fail 'the review unit was recorded as host-capacity skipped'
[[ -z "$(dispatch_skip_summary)" ]] || fail "host-capacity skips changed dispatch skip counts: $(dispatch_skip_summary)"

(
  jq -n '{units:[range(0;3) | {id:("issue-492" + tostring),stage:"implement-pending",task:"fixture task",branch:("agent/issue-492" + tostring),lane:"pr",history:[]}]}' > "$UNITS"
  write_workers 7
  higher_priority_waiting() { return 1; }
  codex_quota_held() { return 1; }
  live_workers() { prep_calls+=(live_workers); printf '7\n'; }
  dispatch_live_prime() { prep_calls+=(live_workers); TICK_LIVE_CENSUS_READY=true; TICK_LIVE_CENSUS_SECS=0; }
  tick_prs_prime() { prep_calls+=(census); }
  dispatch_pr_snapshot() { prep_calls+=(census); }
  dispatch_issue_snapshot() { prep_calls+=(census); }
  dispatch_prepare_order() { prep_calls+=(candidate_order); return 0; }
  dmark() { case "$1" in census|row_fields) prep_calls+=("$1");; esac; }
  : > "$A/.dispatch-cap-tried"
  for refill in false true; do
    if [[ "$refill" == true ]]; then printf '%s\n' issue-4921 > "$A/.dispatch-cap-tried"; fi
    host_admission_calls=0; prep_calls=(); : > "$LOG"; : > "$A/.dispatch-why"
    dispatch_pending "$refill"
    [[ "${#prep_calls[@]}" == 0 ]] || fail "blocked normal candidates ran preparation (refill=$refill): ${prep_calls[*]}"
    [[ "$host_admission_calls" == 1 ]] || fail "fast host-capacity skip sampled admission $host_admission_calls times (refill=$refill)"
    [[ "$(grep -Fc 'dispatch skip-all reason=host-capacity units=3 why=fixture host full' "$LOG")" == 1 ]] || fail "fast host-capacity skip lost its three-unit summary (refill=$refill): $(cat "$LOG")"
    for unit in issue-4920 issue-4921 issue-4922; do
      grep -Fqx "$unit"$'\thost-capacity' "$A/.dispatch-why" || fail "$unit has no fast-path host-capacity dispatch_why record (refill=$refill)"
    done
    if [[ "$refill" == true ]]; then
      [[ "$(cat "$A/.dispatch-cap-tried")" == issue-4921 ]] || fail 'a blocked refill cleared persisted cap-tried rotation state'
    fi
  done
  printf '%s\n' 'PASS host_capacity_skips_normal_candidates_before_prep'
) || exit 1

(
  jq -n '{units:[range(4950;4954) | {id:("issue-" + tostring),stage:"implement-pending",task:"fixture task",branch:("agent/issue-" + tostring),lane:"pr",history:[]}]}' > "$UNITS"
  write_workers 7
  DISPATCH_STATION_ACTIVE=true; DISPATCH_STATION_CANDIDATES=0
  DISPATCH_STATION_CURSOR_FILE="$fixture/dispatch-capacity-cursor"
  DISPATCH_STATION_CURSOR=issue-4951
  printf '%s\n' "$DISPATCH_STATION_CURSOR" > "$DISPATCH_STATION_CURSOR_FILE"
  host_admission_calls=0; prep_calls=(); : > "$LOG"; : > "$A/.dispatch-why"
  higher_priority_waiting() { return 1; }
  codex_quota_held() { return 1; }
  live_workers() { prep_calls+=(live_workers); printf '7\n'; }
  dispatch_live_prime() { prep_calls+=(live_workers); TICK_LIVE_CENSUS_READY=true; TICK_LIVE_CENSUS_SECS=0; }
  tick_prs_changed() { :; }
  tick_prs_prime() { prep_calls+=(census); }
  dispatch_pr_snapshot() { prep_calls+=(census); }
  dispatch_issue_snapshot() { prep_calls+=(census); }
  dispatch_prepare_order() { prep_calls+=(candidate_order); return 0; }
  dmark() { case "$1" in census|row_fields) prep_calls+=("$1");; esac; }
  [[ -z "$(dispatch_rank_ids "$(jqf -cr '.units[]' "$UNITS")" normal-rank '{}' '[]' "$CFG" "$(hand_priority_state_file)")" ]] || fail 'plain normal batch fixture received a non-normal intake rank'
  dispatch_pending false 2
  [[ "${#prep_calls[@]}" == 0 ]] || fail "blocked batch candidates ran preparation: ${prep_calls[*]}"
  [[ "$host_admission_calls" == 1 && "$DISPATCH_STATION_CANDIDATES" == 2 ]] || fail "fast batch selection changed (probes=$host_admission_calls candidates=$DISPATCH_STATION_CANDIDATES)"
  [[ "$(cat "$DISPATCH_STATION_CURSOR_FILE")" == issue-4953 ]] || fail "fast batch did not advance the cursor to issue-4953"
  [[ "$(grep -Fc 'dispatch skip-all reason=host-capacity units=2 why=fixture host full' "$LOG")" == 1 ]] || fail "fast batch logged the wrong skipped-unit count: $(cat "$LOG")"
  for unit in issue-4951 issue-4952; do
    grep -Fqx "$unit"$'\thost-capacity' "$A/.dispatch-why" || fail "$unit was omitted from the selected host-capacity batch"
  done
  ! grep -Fqx $'issue-4950\thost-capacity' "$A/.dispatch-why" || fail 'fast batch skipped before the cursor'
  ! grep -Fqx $'issue-4953\thost-capacity' "$A/.dispatch-why" || fail 'fast batch skipped the next cursor candidate'
  printf '%s\n' 'PASS host_capacity_batch_skip_advances_dispatch_cursor'
) || exit 1

(
  write_workers 7
  DISPATCH_STATION_ACTIVE=true; DISPATCH_STATION_CANDIDATES=0; DISPATCH_STATION_CURSOR=""
  host_admission_calls=0; prep_calls=(); : > "$LOG"
  priority_admission_has_room() { host_admission_calls=$((host_admission_calls + 1)); BOX_ROOM_WHY='fixture host full'; return 1; }
  higher_priority_waiting() { return 1; }
  codex_quota_held() { return 1; }
  live_workers() { prep_calls+=(live_workers); printf '7\n'; }
  dispatch_live_prime() { prep_calls+=(live_workers); TICK_LIVE_CENSUS_READY=true; TICK_LIVE_CENSUS_SECS=0; }
  tick_prs_changed() { :; }
  tick_prs_prime() { prep_calls+=(census); }
  dispatch_pr_snapshot() { prep_calls+=(census); }
  dispatch_issue_snapshot() { prep_calls+=(census); }
  dispatch_prepare_order() { prep_calls+=(candidate_order); ordered="$(jqf -cr '.units[]' "$UNITS")"; }
  dmark() { case "$1" in census|row_fields) prep_calls+=("$1");; esac; }
  for priority_case in bug off_market; do
    if [[ "$priority_case" == bug ]]; then
      jq -n '{units:[{id:"issue-4954",stage:"implement-pending",task:"bug",branch:"agent/issue-4954",labels:["bug"],history:[]},{id:"issue-4955",stage:"implement-pending",task:"normal",branch:"agent/issue-4955",history:[]}]}' > "$UNITS"
    else
      jq -n '{units:[{id:"issue-4954",stage:"implement-pending",task:"sports work",branch:"agent/issue-4954",title:"sports",history:[]},{id:"issue-4955",stage:"implement-pending",task:"normal",branch:"agent/issue-4955",history:[]}]}' > "$UNITS"
    fi
    prep_calls=(); : > "$LOG"
    dispatch_pending false 1
    [[ " ${prep_calls[*]} " == *' candidate_order '* && " ${prep_calls[*]} " == *' row_fields '* ]] || fail "$priority_case intake rank bypassed normal batch ordering: ${prep_calls[*]}"
  done
  [[ "$host_admission_calls" == 2 ]] || fail "rank-sensitive batches sampled host admission $host_admission_calls times"
  printf '%s\n' 'PASS host_capacity_falls_back_for_intake_ranked_batches'
) || exit 1

(
  jq -n '{units:[
    {id:"issue-4940",stage:"implement-pending",task:"fixture task",branch:"agent/issue-4940",lane:"pr",history:[]},
    {id:"issue-4941",stage:"implement-pending",task:"fixture hotfix",branch:"agent/issue-4941",lane:"pr",hotpatch:true,history:[]}
  ]}' > "$UNITS"
  write_workers 7
  host_admission_calls=0; prep_calls=(); room_calls=(); : > "$LOG"; : > "$A/.dispatch-why"
  priority_admission_has_room() { host_admission_calls=$((host_admission_calls + 1)); BOX_ROOM_WHY='fixture host full'; return 1; }
  higher_priority_waiting() { return 1; }
  live_workers() { prep_calls+=(live_workers); printf '7\n'; }
  dispatch_live_prime() { prep_calls+=(live_workers); TICK_LIVE_CENSUS_READY=true; TICK_LIVE_CENSUS_SECS=0; }
  tick_prs_changed() { :; }
  tick_prs_prime() { prep_calls+=(census); }
  dispatch_pr_snapshot() { prep_calls+=(census); }
  dispatch_issue_snapshot() { prep_calls+=(census); }
  dispatch_prepare_order() { prep_calls+=(candidate_order); ordered="$(jqf -cr '.units[]' "$UNITS")"; }
  dmark() { case "$1" in census|row_fields) prep_calls+=("$1");; esac; }
  room_for() { room_calls+=("$1"); return 1; }
  dispatch_pending false
  [[ " ${prep_calls[*]} " == *' candidate_order '* && " ${prep_calls[*]} " == *' row_fields '* ]] || fail "urgent candidate bypassed the existing preparation path: ${prep_calls[*]}"
  [[ " ${room_calls[*]} " == *' issue-4941 '* ]] || fail "urgent candidate did not reach room_for: ${room_calls[*]}"
  [[ "$host_admission_calls" == 1 ]] || fail "urgent candidate pass resampled host admission $host_admission_calls times"
  grep -Fq 'dispatch skip-all reason=host-capacity units=1 why=fixture host full' "$LOG" || fail "normal candidate skip count changed beside urgent work: $(cat "$LOG")"
  ! grep -Fqx $'issue-4941\thost-capacity' "$A/.dispatch-why" || fail 'urgent candidate was recorded as host-capacity skipped'
  printf '%s\n' 'PASS host_capacity_keeps_urgent_candidate_path'
) || exit 1

(
  jq -n '{units:[{id:"issue-4942",stage:"implement-pending",task:"fixture task",branch:"agent/issue-4942",lane:"pr",history:[]}]}' > "$UNITS"
  write_workers 7
  host_admission_calls=0; prep_calls=(); room_calls=0; : > "$LOG"; : > "$A/.dispatch-why"
  priority_admission_has_room() { host_admission_calls=$((host_admission_calls + 1)); BOX_ROOM_WHY='fixture host full'; return 1; }
  higher_priority_waiting() { return 0; }
  codex_quota_held() { return 1; }
  live_workers() { prep_calls+=(live_workers); printf '7\n'; }
  dispatch_live_prime() { prep_calls+=(live_workers); TICK_LIVE_CENSUS_READY=true; TICK_LIVE_CENSUS_SECS=0; }
  tick_prs_changed() { :; }
  tick_prs_prime() { prep_calls+=(census); }
  dispatch_pr_snapshot() { prep_calls+=(census); }
  dispatch_issue_snapshot() { prep_calls+=(census); }
  dispatch_prepare_order() { prep_calls+=(candidate_order); ordered="$(jqf -cr '.units[]' "$UNITS")"; }
  dmark() { case "$1" in census|row_fields) prep_calls+=("$1");; esac; }
  room_for() { room_calls=$((room_calls + 1)); return 1; }
  dispatch_pending false
  [[ " ${prep_calls[*]} " == *' candidate_order '* && " ${prep_calls[*]} " == *' row_fields '* && "$room_calls" == 1 ]] || fail "higher-priority waiter did not keep the existing admission path: prep=${prep_calls[*]} room=$room_calls"
  ! grep -q '^dispatch skip-all reason=host-capacity' "$LOG" || fail "higher-priority waiter was converted to host-capacity skip: $(cat "$LOG")"
  ! grep -Fqx $'issue-4942\thost-capacity' "$A/.dispatch-why" || fail 'higher-priority waiter candidate was recorded as host-capacity skipped'
  printf '%s\n' 'PASS host_capacity_keeps_higher_priority_waiter_path'
) || exit 1

(
  write_workers 7
  jq 'del(.reporter_label,.teammate_pr_authors)' "$HAND_PRIORITY_STATE" > "$fixture/hand-priority-no-enrichment.json"
  HAND_PRIORITY_STATE="$fixture/hand-priority-no-enrichment.json"
  host_admission_calls=0; prep_calls=()
  priority_admission_has_room() { host_admission_calls=$((host_admission_calls + 1)); BOX_ROOM_WHY='fixture host full'; return 1; }
  higher_priority_waiting() { return 1; }
  live_workers() { prep_calls+=(live_workers); printf '7\n'; }
  dispatch_live_prime() { prep_calls+=(live_workers); TICK_LIVE_CENSUS_READY=true; TICK_LIVE_CENSUS_SECS=0; }
  tick_prs_changed() { :; }
  tick_prs_prime() { prep_calls+=(census); }
  dispatch_pr_snapshot() { prep_calls+=(census); }
  dispatch_issue_snapshot() { prep_calls+=(census); }
  dispatch_prepare_order() { prep_calls+=(candidate_order); ordered="$(jqf -cr '.units[]' "$UNITS")"; }
  codex_quota_held() { [[ "$priority_case" == quota_held ]]; }
  dmark() { case "$1" in census|row_fields) prep_calls+=("$1");; esac; }
  for priority_case in main_red critical priority_top priority_high first_issue zcode quota_held; do
    DISPATCH_FIRST_ISSUES='[]'
    case "$priority_case" in
      main_red) row_fields='{"main_red":true}';;
      critical) row_fields='{"critical":true}';;
      priority_top) row_fields='{"labels":["priority:top"]}';;
      priority_high) row_fields='{"labels":["priority:high"]}';;
      first_issue) row_fields='{"issue":4944}'; DISPATCH_FIRST_ISSUES='[4944]';;
      zcode) row_fields='{"implement_provider":"zcode"}';;
      quota_held) row_fields='{}';;
    esac
    jq -n --argjson extra "$row_fields" --arg id "issue-4945-$priority_case" '{units:[$extra + {id:$id,stage:"implement-pending",task:"fixture task",branch:("agent/"+$id),lane:"pr",history:[]}]}' > "$UNITS"
    prep_calls=(); : > "$LOG"; : > "$A/.dispatch-why"
    dispatch_pending false
    [[ " ${prep_calls[*]} " == *' candidate_order '* && " ${prep_calls[*]} " == *' row_fields '* ]] || fail "$priority_case bypassed the existing preparation path: ${prep_calls[*]}"
    grep -Fqx "issue-4945-$priority_case"$'\thost-capacity' "$A/.dispatch-why" || fail "$priority_case changed the ordinary per-unit host-capacity result"
  done
  [[ "$host_admission_calls" == 7 ]] || fail "special candidate passes sampled host admission $host_admission_calls times"
  printf '%s\n' 'PASS host_capacity_preserves_special_priority_and_backend_path'
) || exit 1

(
  jq -n '{units:[{id:"issue-4930",stage:"implement-pending",task:"fixture task",branch:"agent/issue-4930",lane:"pr",history:[]}]}' > "$UNITS"
  write_workers 7
  prep_calls=(); room_calls=0; host_admission_calls=0; : > "$LOG"
  priority_admission_has_room() { host_admission_calls=$((host_admission_calls + 1)); BOX_ROOM_WHY=""; return 0; }
  higher_priority_waiting() { return 1; }
  live_workers() { prep_calls+=(live_workers); printf '7\n'; }
  dispatch_live_prime() { prep_calls+=(live_workers); TICK_LIVE_CENSUS_READY=true; TICK_LIVE_CENSUS_SECS=0; }
  tick_prs_changed() { :; }
  tick_prs_prime() { prep_calls+=(census); TICK_PRS='[]'; }
  dispatch_pr_snapshot() { prep_calls+=(census); }
  dispatch_issue_snapshot() { prep_calls+=(census); }
  dispatch_prepare_order() { prep_calls+=(candidate_order); ordered="$(jqf -cr '.units[] | select((.stage // "") | test("-pending$"))' "$UNITS")"; }
  dmark() { case "$1" in census|row_fields) prep_calls+=("$1");; esac; }
  park_if_body_blocked() { return 1; }
  room_for() { room_calls=$((room_calls + 1)); return 0; }
  pick() { PICK_MODEL=fixture; PICK_EFFORT=high; PICK_PROVIDER=fixture; PICK_HARD=false; PICK_REASON=fixture; PICK_ROUTE_PROVIDER=fixture; return 0; }
  footprint_room() { return 1; }
  dispatch_pending false
  [[ "$host_admission_calls" == 1 && "$room_calls" == 1 ]] || fail "available capacity did not reach room_for (probe=$host_admission_calls room=$room_calls)"
  [[ " ${prep_calls[*]} " == *' live_workers '* && " ${prep_calls[*]} " == *' census '* \
    && " ${prep_calls[*]} " == *' candidate_order '* && " ${prep_calls[*]} " == *' row_fields '* ]] \
    || fail "available capacity skipped normal preparation: ${prep_calls[*]}"
  ! grep -q '^dispatch skip-all reason=host-capacity' "$LOG" || fail "available capacity logged a host-capacity skip: $(cat "$LOG")"
  printf '%s\n' 'PASS host_capacity_available_capacity_keeps_normal_dispatch_path'
) || exit 1

unset PR_AUTHOR
eval "$host_admission_saved"; eval "$review_target_saved"; eval "$review_conflict_saved"; eval "$body_saved"; eval "$gh_saved"; eval "$dispatch_if_room_saved"

# A CONFLICTING census row sends a review-pending and a rereview-pending unit to conflict repair, not review: no worker is
# dispatched, and the only extra gh call is the one `pr view` re-check per unit (the clean census above made none).
dispatch_calls=0
jq -n --arg sha "$sha" '[range(503; 505) | {number:.,headRefOid:$sha,headRefName:"agent/issue-49\(. - 500)",baseRefName:"main",
  isDraft:false,title:"fixture",labels:[],body:"",statusCheckRollup:[],mergeable:"CONFLICTING",createdAt:"2026-11-03T00:00:00Z"}]' > "$FIXTURE_PRS"
jq -n '{units:[{id:"issue-4903",stage:"review-pending",pr:503,branch:"agent/issue-4903",lane:"pr",title:"fixture review",history:[]},
  {id:"issue-4904",stage:"rereview-pending",pr:504,branch:"agent/issue-4904",lane:"pr",title:"fixture rereview",history:[]}]}' > "$UNITS"
write_workers 7
: > "$GH_CALLS"; : > "$LOG"
tick_prs_changed
dispatch_pending true
[[ "$dispatch_calls" == 0 ]] || fail "a CONFLICTING PR was dispatched to review (calls=$dispatch_calls)"
[[ "$(tr '\n' ';' < "$GH_CALLS")" == 'api -i;api repos/{owner}/{repo}/pulls/504;api --paginate;api repos/{owner}/{repo}/pulls/504;pr view;api repos/{owner}/{repo}/pulls/503;api --paginate;api repos/{owner}/{repo}/pulls/503;pr view;' ]] \
  || fail "unexpected gh calls for two conflicts: $(tr '\n' ';' < "$GH_CALLS")"
for u in issue-4903 issue-4904; do
  jq -e --arg id "$u" '.units[] | select(.id == $id) | .stage == "repair-pending" and .merge_rebase_pending == true and (.repair_hint | contains("Rebase this PR branch onto origin/main")) and ([.history[].stage] | index("merge-conflict") != null)' "$UNITS" >/dev/null \
    || fail "$u was not routed to conflict repair: $(jq -c --arg id "$u" '.units[] | select(.id == $id)' "$UNITS")"
done

(
  DISPATCH_FIXTURE_SHA="$sha"; jq -n --arg sha "$sha" '[{number:501,headRefOid:$sha,headRefName:"agent/issue-4901",baseRefName:"main",
    isDraft:false,title:"fixture",labels:[],body:"",statusCheckRollup:[],mergeable:"CONFLICTING",createdAt:"2026-11-03T00:00:00Z"}]' > "$FIXTURE_PRS"
  jq -n --arg sha "$sha" '{units:[{id:"issue-4901",issue:4901,stage:"repair-pending",pr:501,branch:"agent/issue-4901",lane:"pr",
    title:"fixture rebase",repair_hint:"Rebase this PR onto origin/main and preserve both sides.",merge_rebase_pending:true,merge_rebase_head:$sha,history:[{stage:"merge-conflict"}]}]}' > "$UNITS"
  printf '%s\n' '# fixture' > "$MAC_AUTOPILOT_SUPERVISOR_DIR/review-501.md"
  room_for() { return 0; }
  footprint_room() { return 0; }
  pick_configured_model() { PICK_MODEL=gpt-6-luna; PICK_EFFORT=max; PICK_PROVIDER=codex; PICK_HARD=false; PICK_REASON=merge-rebase; PICK_ROUTE_PROVIDER=codex; return 0; }
  ensure_clone() { printf '%s\n' "$fixture/repo"; }
  pre_dispatch_pr_admission() { printf '%s\n' "$fixture/repo"; }
  repair_failure_prompt() { printf 'fixture failure'; }
  human_feedback_block() { :; }
  resume_handoff_integration() { return 0; }
  refill_stopped() { return 1; }
  incident_worker_prompt() { printf '%s' "$3"; }
  size_admission_write_start() { return 0; }
  dispatch_attempt_fields() { printf '.history[-1].attempt="fixture"'; }
  tick_pr_head() { printf '%s' "$DISPATCH_FIXTURE_HEAD"; }
  eval "$dispatch_if_room_definition"
  dispatch() { captured_model="$2"; captured_prompt="$7"; dispatch_calls=$((dispatch_calls + 1)); return 0; }
  matt_method_rule() { :; }
  decision_scope() { :; }
  sweep_rule() { :; }
  supervisor_rule() { :; }
  repair_demote() { :; }
  dispatch_calls=0; captured_prompt=''; captured_model=''; SCHED_LOCK_HELD=true; TICK_ACTIVE_FOOTPRINTS_VALID=false
  write_workers 7; tick_prs_changed; : > "$LOG"
  dispatch_pending false
  [[ "$dispatch_calls" == 1 && "$captured_model" == gpt-6-luna ]] || fail "a queued rebase did not start one Luna worker ($dispatch_calls, $captured_model)"
  [[ "$captured_prompt" == *'git rebase origin/main'* && "$captured_prompt" != *'git merge --no-edit origin/main'* \
    && "$captured_prompt" == *'只运行静态检查'* && "$captured_prompt" == *'git push --force-with-lease origin HEAD:'* \
    && "$captured_prompt" != *'--publish-topic'* && "$captured_prompt" != *'运行受影响测试'* ]] \
    || fail 'the rebase worker did not receive a rebase-only brief'
  jqf -e --arg sha "$sha" '.units[0] | .stage == "repair" and .merge_rebase_pending == false and .history[-1].merge_rebase_head == $sha' "$UNITS" >/dev/null \
    || fail 'the rebase start was not recorded on the PR head'
  grep -Fq "merge rebase started PR#501 head=$sha attempt=1" "$LOG" || fail 'the actual rebase start was not logged'
  dispatch_pending false
  [[ "$dispatch_calls" == 1 ]] || fail 'a second dispatch tick started another rebase for the same head'
  PR_AUTHOR=teammate-a
  jq -n --arg sha "$sha" '{units:[{id:"issue-4905",issue:4905,stage:"repair-pending",pr:505,branch:"agent/issue-4905",lane:"pr",
    title:"fixture teammate rebase",repair_hint:"Rebase this PR onto origin/main.",merge_rebase_pending:true,merge_rebase_head:$sha,history:[{stage:"merge-conflict"}]}]}' > "$UNITS"
  printf '%s\n' '# fixture' > "$MAC_AUTOPILOT_SUPERVISOR_DIR/review-505.md"
  dispatch_calls=0; write_workers 7; tick_prs_changed; : > "$LOG"
  dispatch_pending false
  [[ "$dispatch_calls" == 0 ]] || fail 'a teammate-owned rebase was dispatched'
  grep -Fq "teammate-owned PR#505 head=$sha" "$LOG" || fail 'the skipped rebase did not log teammate ownership'
) || exit 1

(
  jq -n --arg sha "$sha" '[{number:504,headRefOid:$sha,headRefName:"agent/issue-4904",baseRefName:"main",
    isDraft:false,title:"fixture",labels:[],body:"",statusCheckRollup:[],mergeable:"CONFLICTING",createdAt:"2026-11-03T00:00:00Z"}]' > "$FIXTURE_PRS"
  jq -n --arg sha "$sha" '{units:[{id:"issue-4904",issue:4904,stage:"repair-pending",pr:504,branch:"agent/issue-4904",lane:"pr",
    title:"fixture rebase",repair_hint:"Rebase this PR onto origin/main and preserve both sides.",merge_rebase_pending:true,merge_rebase_head:$sha,history:[{stage:"merge-conflict"}]}]}' > "$UNITS"
  printf '%s\n' '# fixture' > "$MAC_AUTOPILOT_SUPERVISOR_DIR/review-504.md"
  room_for() { return 0; }
  footprint_room() { return 0; }
  pick_configured_model() { return 1; }
  pick() { PICK_MODEL=routed-fixture; PICK_EFFORT=high; PICK_PROVIDER=claude; PICK_HARD=false; PICK_REASON=routed-primary; return 0; }
  ensure_clone() { printf '%s\n' "$fixture/repo"; }
  pre_dispatch_pr_admission() { printf '%s\n' "$fixture/repo"; }
  repair_failure_prompt() { printf 'fixture failure'; }
  human_feedback_block() { :; }
  resume_handoff_integration() { return 0; }
  refill_stopped() { return 1; }
  incident_worker_prompt() { printf '%s' "$3"; }
  size_admission_write_start() { return 0; }
  dispatch_attempt_fields() { printf '.history[-1].attempt="fixture"'; }
  tick_pr_head() { printf '%s' "$DISPATCH_FIXTURE_HEAD"; }
  eval "$dispatch_if_room_definition"
  dispatch() { captured_model="$2"; dispatch_calls=$((dispatch_calls + 1)); return 0; }
  matt_method_rule() { :; }
  decision_scope() { :; }
  sweep_rule() { :; }
  supervisor_rule() { :; }
  repair_demote() { :; }
  pr_branch_writer_gate() { return 0; }
  dispatch_calls=0; captured_model=''; SCHED_LOCK_HELD=true; TICK_ACTIVE_FOOTPRINTS_VALID=false
  write_workers 7; tick_prs_changed; : > "$LOG"
  dispatch_pending false
  [[ "$dispatch_calls" == 1 && "$captured_model" == routed-fixture ]] || fail "a merge-rebase unit with no configured implement model was not routed ($dispatch_calls, $captured_model)"
) || exit 1

jq -n --arg sha "$sha" '[{number:503,headRefOid:$sha,headRefName:"agent/issue-4903",baseRefName:"main",isDraft:false,title:"fixture",labels:[],body:"",
  statusCheckRollup:[],mergeable:"UNKNOWN",createdAt:"2026-11-03T00:00:00Z"}]' > "$FIXTURE_PRS"
jq -n '{units:[{id:"issue-4903",stage:"review-pending",pr:503,branch:"agent/issue-4903",lane:"pr",title:"fixture review",history:[]}]}' > "$UNITS"

# A refill near its 300s kill stops the walk and leaves the unit for the next refill; a full tick has no such limit.
dispatch_calls=0
: > "$GH_CALLS"; : > "$LOG"
tick_prs_changed
dispatch_with_refill_start() {
  local TICK_REFILL_STARTED="$1"; shift
  dispatch_pending "$@"
}
SECONDS=250
TICK_LOCAL_REFILL=true dispatch_with_refill_start 0 true
[[ "$dispatch_calls" == 0 ]] || fail "a late refill still dispatched (calls=$dispatch_calls)"
grep -Eq 'dispatch deadline after [0-9]+s: units from issue-4903 wait for the next refill' "$LOG" || fail "no deadline line: $(cat "$LOG")"
: > "$LOG"
SECONDS=100
TICK_LOCAL_REFILL=true dispatch_with_refill_start 0 true
[[ "$dispatch_calls" == 1 ]] || fail "a refill before the deadline did not dispatch (calls=$dispatch_calls)"
! grep -Fq 'dispatch deadline' "$LOG" || fail "an early refill stopped: $(cat "$LOG")"
: > "$LOG"
SECONDS=250
dispatch_pending false
[[ "$dispatch_calls" == 2 ]] || fail "a full tick stopped at the refill deadline (calls=$dispatch_calls)"

# The refill clock starts at the call, even when the shared test shell has been running for a long time.
: > "$LOG"; dispatch_calls=0; SECONDS=100000
TICK_LOCAL_REFILL=true dispatch_pending true
[[ "$dispatch_calls" == 1 ]] || fail "a refill in a long-running shell did not dispatch (calls=$dispatch_calls)"
! grep -Fq 'dispatch deadline' "$LOG" || fail "a new refill inherited the shell's age: $(cat "$LOG")"

# A self-fix is a repair round too: at the ticket stop-loss it goes to the supervisor, and below it the fix starts.
jq -n '{units:[{id:"issue-4903",issue:4903,pr:503,stage:"review-pending",self_fix_pending:true,branch:"agent/issue-4903",lane:"pr",title:"fixture self-fix",history:[]}]}' > "$UNITS"
write_workers 7
self_fix_calls=0; stop_loss_calls=0
self_fix_dispatch() { self_fix_calls=$((self_fix_calls + 1)); }
to_supervisor() { stop_loss_calls=$((stop_loss_calls + 1)); }
: > "$fixture/hold.sh"; export ZF_ENGINE_DIR="$fixture"
cp "$engine_dir/task-state.mjs" "$fixture/task-state.mjs"
gh() { return 0; }
ticket_budget_reason() { printf '9 rounds\n'; }
: > "$LOG"; SECONDS=0; dispatch_pending false
[[ "$self_fix_calls" == 0 && "$stop_loss_calls" == 1 ]] || fail "a self-fix passed the stop-loss (fix=$self_fix_calls supervisor=$stop_loss_calls)"
ticket_budget_reason() { :; }
: > "$LOG"; stop_loss_calls=0; dispatch_pending false
[[ "$self_fix_calls" == 1 && "$stop_loss_calls" == 0 ]] || fail "a self-fix under budget did not start (fix=$self_fix_calls supervisor=$stop_loss_calls)"

# A review-pending unit without a PR is dropped by the walk with no log line: the pass names it, and the refill summary carries it.
jq -n '{units:[{id:"issue-4905",stage:"review-pending",lane:"pr",title:"fixture no-pr review",history:[]}]}' > "$UNITS"
write_workers 7
: > "$GH_CALLS"; : > "$LOG"
dispatch_pending true
[[ "$(dispatch_skip_summary)" == 'no-pr:1' ]] || fail "a silent no-PR pass was not counted: $(dispatch_skip_summary)"
[[ "$(refill_dispatch_metrics 0 7)" == *' skips=footprint:0,handoff:0,memory:0,no-pr:1' ]] || fail "refill summary omitted the no-PR skip"

# A full tick past its walk deadline still reaches the stop-loss park, but refuses every start at room_for and counts it.
jq -n '{units:[
  {id:"issue-4904",stage:"implement-pending",task:"fixture task text",branch:"agent/issue-4904",lane:"pr",title:"fixture implement",history:[]},
  {id:"issue-4907",issue:4907,pr:507,stage:"repair-pending",branch:"agent/issue-4907",lane:"pr",title:"fixture repair",review_report:"review-507.md",history:[]}]}' > "$UNITS"
write_workers 3
ticket_budget_reason() { [[ "$1" == *issue-4907* ]] && printf '9 rounds\n' || :; }
dispatch_calls=0; stop_loss_calls=0
: > "$LOG"; SECONDS=0
AUTOPI_TICK_DISPATCH_SECONDS=0 dispatch_pending false
[[ "$(grep -c 'dispatch deadline after .*parks and holds only' "$LOG")" == 1 ]] || fail "no single tick walk deadline line: $(cat "$LOG")"
[[ "$stop_loss_calls" == 1 ]] || fail "a unit past the walk deadline missed its stop-loss park (calls=$stop_loss_calls)"
[[ "$dispatch_calls" == 0 ]] || fail "a start ran past the walk deadline (calls=$dispatch_calls)"
[[ "$(dispatch_skip_summary)" == 'tick-deadline:1' ]] || fail "the refused start was not counted: $(dispatch_skip_summary)"
: > "$LOG"; dispatch_pending false
! grep -Fq 'dispatch deadline' "$LOG" || fail "the default walk deadline fired at once: $(cat "$LOG")"

# A refill stops once the units that reached footprint work pass the cap; cheap skips before it do not count.
(
  jq -n '{units:[
    {id:"issue-4899",stage:"implement-pending",branch:"agent/issue-4899",lane:"pr",title:"fixture implement",history:[]},
    {id:"issue-4900",stage:"implement-pending",task:"fixture task text",branch:"agent/issue-4900",lane:"pr",title:"fixture implement",footprint:"invalid",history:[]},
    {id:"issue-4901",stage:"implement-pending",task:"fixture task text",branch:"agent/issue-4901",lane:"pr",title:"fixture implement",footprint:["src/a"],history:[]},
    {id:"issue-4902",stage:"implement-pending",task:"fixture task text",branch:"agent/issue-4902",lane:"pr",title:"fixture implement",footprint:["src/b"],history:[]},
    {id:"issue-4903",stage:"implement-pending",task:"fixture task text",branch:"agent/issue-4903",lane:"pr",title:"fixture implement",footprint:["src/c"],history:[]}]}' > "$UNITS"
  write_workers 3
  HAND_PRIORITY_STATE="$fixture/no-teammate-prs.json"
  jq -n '{teammate_pr_authors:[]}' > "$HAND_PRIORITY_STATE"
  CFG="$(jq -c '.footprint_mutex.enabled = true | .issue_intake.refill_max_footprint_candidates = 2' <<<"$CFG")"
  TICK_FOOTPRINT_PREFLIGHT_STATUS=ready
  TICK_FOOTPRINT_PREFLIGHT_CONFLICT=()
  priority_admission_has_room() { return 0; }
  dispatch_pr_snapshot() { TICK_PRS='[]'; DISPATCH_PR_CENSUS='[]'; }
  dispatch_issue_snapshot() { DISPATCH_ISSUE_STATES='{}'; }
  tick_prs_prime() { TICK_PRS='[]'; DISPATCH_PR_CENSUS='[]'; }
  pick() { PICK_MODEL=fixture; PICK_EFFORT=high; PICK_PROVIDER=fixture; PICK_HARD=false; PICK_REASON=fixture; PICK_ROUTE_PROVIDER=fixture; return 0; }
  ensure_clone() { return 1; }
  : > "$A/.dispatch-cap-tried"; : > "$A/.dispatch-why"
  : > "$LOG"; SECONDS=0
  dispatch_pending true
  grep -Fq 'dispatch why unit=issue-4900 gate=footprint-error detail=step=footprint_expand_rows' "$LOG" || fail "the real footprint error step was not logged: $(cat "$LOG")"
  grep -Fq 'dispatch why unit=issue-4901 reason=clone-unavailable' "$LOG" || fail "the first later candidate did not reach the clone boundary: $(cat "$LOG")"
  grep -Fq 'dispatch why unit=issue-4902 reason=clone-unavailable' "$LOG" || fail "the second later candidate did not reach the clone boundary: $(cat "$LOG")"
  grep -Fq 'dispatch walk stopped at cap 2 footprint candidates: units from issue-4903 wait for the next refill' "$LOG" || fail "the successful-candidate cap did not remain bounded: $(cat "$LOG")"
)

(
  jq -n '{units:[range(0;4) | {id:("issue-490" + tostring),stage:"implement-pending",task:"fixture task text",branch:("agent/issue-490" + tostring),lane:"pr",title:"fixture implement",footprint:"invalid",history:[]}]}' > "$UNITS"
  write_workers 3
  HAND_PRIORITY_STATE="$fixture/no-teammate-prs.json"
  jq -n '{teammate_pr_authors:[]}' > "$HAND_PRIORITY_STATE"
  CFG="$(jq -c '.footprint_mutex.enabled = true | .issue_intake.refill_max_footprint_candidates = 2' <<<"$CFG")"
  TICK_FOOTPRINT_PREFLIGHT_STATUS=ready
  TICK_FOOTPRINT_PREFLIGHT_CONFLICT=()
  priority_admission_has_room() { return 0; }
  dispatch_pr_snapshot() { TICK_PRS='[]'; DISPATCH_PR_CENSUS='[]'; }
  dispatch_issue_snapshot() { DISPATCH_ISSUE_STATES='{}'; }
  tick_prs_prime() { TICK_PRS='[]'; DISPATCH_PR_CENSUS='[]'; }
  pick() { PICK_MODEL=fixture; PICK_EFFORT=high; PICK_PROVIDER=fixture; PICK_HARD=false; PICK_REASON=fixture; PICK_ROUTE_PROVIDER=fixture; return 0; }
  : > "$A/.dispatch-cap-tried"; : > "$A/.dispatch-why"
  : > "$LOG"; SECONDS=0
  dispatch_pending true
  [[ "$(grep -c 'gate=footprint-error detail=step=footprint_expand_rows' "$LOG")" == 2 ]] || fail "the refill checked more than two errored candidates: $(cat "$LOG")"
  grep -Fq 'dispatch walk stopped at cap 2 footprint errors: units from issue-4901 wait for the next refill' "$LOG" || fail "the separate footprint-error cap did not stop the walk: $(cat "$LOG")"
)

(
  declare -A TICK_FOOTPRINT_WAIT_CACHE=() TICK_FOOTPRINT_PREFLIGHT_CONFLICT=() TICK_FOOTPRINT_CAP_TRIED=()
  TICK_FOOTPRINT_CAP=1; TICK_FOOTPRINT_CAP_SEEN=0; TICK_FOOTPRINT_CAP_ERRORS=0; TICK_FOOTPRINT_CAP_LAST=''; TICK_FOOTPRINT_CAP_HIT=false
  TICK_FOOTPRINT_DEFER=true; TICK_FOOTPRINT_WAIT_CACHE_VALID=true; TICK_FOOTPRINT_PREFLIGHT_STATUS=ready
  TICK_FOOTPRINT_CONFLICT_VALID=true; TICK_FOOTPRINT_CACHE[issue-4900]='[]'; TICK_FOOTPRINT_PREFLIGHT_SECS=0
  TICK_FOOTPRINT_ROOM_USEC=0; TICK_FOOTPRINT_ROOM_CALLS=0
  _footprint_room() { fail 'cached footprint pass unexpectedly rechecked the candidate'; }
  unit='{"id":"issue-4900","stage":"repair-pending"}'
  footprint_room issue-4900 "$unit" false || fail 'cached footprint pass refused the candidate'
  [[ "$TICK_FOOTPRINT_CAP_SEEN" == 1 ]] || fail 'cached footprint pass did not consume its candidate slot'
)

# Failed implement starts rotate behind never-tried candidates on the next refill.
(
  jq -n '{units:[range(0;6) | {id:("issue-490" + tostring),stage:"implement-pending",task:"fixture task text",branch:("agent/issue-490" + tostring),lane:"pr",title:"fixture implement",history:[]}]}' > "$UNITS"
  write_workers 3
  CFG="$(jq -c '.issue_intake.refill_max_footprint_candidates = 4' <<<"$CFG")"
  : > "$A/.dispatch-cap-tried"
  priority_admission_has_room() { return 0; }
  room_for() { return 0; }
  park_if_body_blocked() { return 1; }
  pick() { PICK_MODEL=fixture; PICK_EFFORT=high; PICK_PROVIDER=fixture; PICK_HARD=false; PICK_REASON=fixture; PICK_ROUTE_PROVIDER=fixture; return 0; }
  ensure_clone() { return 1; }
  footprint_checked=()
  _footprint_room() { footprint_checked+=("$1"); return 0; }
  dispatch_calls=0
  : > "$LOG"; SECONDS=0
  dispatch_pending true
  [[ "${footprint_checked[*]}" == 'issue-4900 issue-4901 issue-4902 issue-4903' ]] || fail "the first refill did not spend its four cap slots in priority order: [${footprint_checked[*]}]"
  [[ "$dispatch_calls" == 0 ]] || fail "a clone-unavailable candidate dispatched in the first refill ($dispatch_calls calls)"
  [[ "$(grep -c 'dispatch why unit=issue-490[0-3] reason=clone-unavailable' "$LOG")" == 4 ]] || fail "the failed starts did not each log a reason: $(cat "$LOG")"
  grep -Fq 'dispatch walk stopped at cap 4 footprint candidates: units from issue-4904 wait for the next refill' "$LOG" || fail "the first refill did not stop at the four-candidate cap: $(cat "$LOG")"
  dispatch_pending true
  [[ "${footprint_checked[*]}" == 'issue-4900 issue-4901 issue-4902 issue-4903 issue-4904 issue-4905 issue-4900 issue-4901' ]] \
    || fail "the second refill did not visit units 5 and 6 before retrying 1 and 2: [${footprint_checked[*]}]"
  grep -Fq 'dispatch walk stopped at cap 4 footprint candidates: units from issue-4902 wait for the next refill' "$LOG" || fail "the rotated refill did not stop after four candidates: $(cat "$LOG")"
  [[ ! -s "$A/.dispatch-cap-tried" ]] || fail "the tried list did not reset after every pending unit had a turn: $(cat "$A/.dispatch-cap-tried")"
)

(
  jq -n '{units:[
    {id:"issue-4901",issue:4901,stage:"implement-pending",task:"fixture task",branch:"agent/issue-4901",lane:"pr",labels:["reporter:example"],history:[]},
    {id:"issue-4902",issue:4902,stage:"implement-pending",task:"fixture task",branch:"agent/issue-4902",lane:"pr",history:[]},
    {id:"issue-4903",issue:4903,stage:"implement-pending",task:"fixture task",branch:"agent/issue-4903",lane:"pr",history:[]}]}' > "$UNITS"
  write_workers 3
  : > "$A/.dispatch-cap-tried"
  CFG="$(jq -c '.issue_intake.refill_max_footprint_candidates = 1' <<<"$CFG")"
  priority_admission_has_room() { return 0; }
  room_for() { return 0; }
  park_if_body_blocked() { return 1; }
  pick() { PICK_MODEL=fixture; PICK_EFFORT=high; PICK_PROVIDER=fixture; PICK_HARD=false; PICK_REASON=fixture; PICK_ROUTE_PROVIDER=fixture; }
  ensure_clone() { printf '%s\n' "$fixture/repo"; }
  resume_handoff_integration() { return 0; }
  matt_method_rule() { :; }; decision_scope() { :; }; feature_verification_prompt() { :; }
  verification_plan_for_state() { printf '{}'; }; verification_plan_brief() { :; }
  implement_report_sections() { printf 'fixture'; }; direct_main_worker_prompt() { printf '%s' "$1"; }
  pr_branch_writer_gate_for_branch() { return 0; }
  footprint_checked=(); dispatches=()
  _footprint_room() { footprint_checked+=("$1:$TICK_FOOTPRINT_DEFER"); return 0; }
  dispatch_if_room() { dispatches+=("$1"); return 1; }
  : > "$LOG"; SECONDS=0
  dispatch_pending true
  [[ "${dispatches[0]:-}" == issue-4901 && "${footprint_checked[0]:-}" == issue-4901:false ]] \
    || fail "priority issue was deferred behind normal footprint work: [${dispatches[*]}] [${footprint_checked[*]}]"
  [[ "$(cat "$A/.dispatch-cap-tried")" == $'issue-4901\nissue-4902' ]] || fail 'priority footprint attempt did not consume and record the refill budget'
  dispatch_pending true
  [[ "${dispatches[2]:-}" == issue-4901 && "${dispatches[3]:-}" == issue-4903 ]] || fail 'refill did not retry the priority issue before advancing normal work'
)

# Active footprint waiters do not spend the refill cap ahead of a free unit.
(
  jq -n '{units:[
    {id:"issue-4899",issue:4899,stage:"implement",branch:"agent/issue-4899",lane:"pr",footprint:["src/shared"]},
    {id:"issue-4900",issue:4900,stage:"implement-pending",task:"fixture task",branch:"agent/issue-4900",lane:"pr",footprint_wait_owner:"issue-4899",footprint_wait_since:"2026-11-11T18:00:00Z",history:[]},
    {id:"issue-4901",issue:4901,stage:"implement-pending",task:"fixture task",branch:"agent/issue-4901",lane:"pr",footprint_wait_owner:"issue-4899",footprint_wait_since:"2026-11-11T18:00:00Z",history:[]},
    {id:"issue-4902",issue:4902,stage:"implement-pending",task:"fixture task",branch:"agent/issue-4902",lane:"pr",footprint_wait_owner:"issue-4899",footprint_wait_since:"2026-11-11T18:00:00Z",history:[]},
    {id:"issue-4903",issue:4903,stage:"implement-pending",task:"fixture task",branch:"agent/issue-4903",lane:"pr",history:[]}]}' > "$UNITS"
  jq -n '{workers:[{pid:100001,unit:"issue-4899",type:"implement"},
    {pid:100002,unit:"busy-1",type:"implement"},{pid:100003,unit:"busy-2",type:"implement"},{pid:100004,unit:"busy-3",type:"implement"}]}' > "$WORKERS"
  LIVE_WORKER_CACHE_UNTIL=0; TICK_LOCAL_REFILL=true; tick_prs_changed
  CFG="$(jq -c '.issue_intake.refill_max_footprint_candidates = 2' <<<"$CFG")"
  SIZE_ADMISSION_LINES=100; INTEGRATION_RULE=''; OPT_PREMISE_RULE=''; BLAST_RADIUS_RULE=''
  dispatch_order() { jqf -c '.units[] | select(.stage | test("-pending$"))' "$UNITS"; }
  room_for() { return 0; }
  park_if_body_blocked() { return 1; }
  pick() { PICK_MODEL=fixture; PICK_EFFORT=high; PICK_PROVIDER=fixture; PICK_HARD=false; PICK_REASON=fixture; PICK_ROUTE_PROVIDER=fixture; }
  ensure_clone() { printf '%s\n' "$fixture/repo"; }
  resume_handoff_integration() { return 0; }
  matt_method_rule() { :; }; decision_scope() { :; }; feature_verification_prompt() { :; }
  verification_plan_for_state() { printf '{}'; }; verification_plan_brief() { :; }
  implement_report_sections() { printf 'fixture'; }; direct_main_worker_prompt() { printf '%s' "$1"; }
  footprint_checked=(); dispatches=()
  _footprint_room() { footprint_checked+=("$1"); [[ "$1" == issue-4903 ]]; }
  dispatch_if_room() { dispatches+=("$1"); return 0; }
  dispatch_gate_real="$(declare -f pr_branch_writer_gate_for_branch)"
  pr_branch_writer_gate_for_branch() { return 0; }
  : > "$LOG"; SECONDS=0
  dispatch_pending true
  [[ "${dispatches[*]}" == issue-4903 ]] || fail "the free unit did not dispatch past active waiters: [${dispatches[*]}]"
  [[ "${footprint_checked[*]}" == issue-4903 ]] || fail "active waiters reached _footprint_room: [${footprint_checked[*]}]"
  eval "$dispatch_gate_real"
  jq -n '{units:[{id:"issue-4903",issue:4903,pr:503,stage:"implement-pending",task:"fixture task",branch:"agent/issue-4903",lane:"pr",history:[]}]}' > "$UNITS"
  gh() { case "${1:-} ${2:-}" in 'api repos/{owner}/{repo}/pulls/'*) printf '{"user":{"login":"teammate-a"},"base":{"repo":{"owner":{"login":"fixture-org"}}},"head":{"sha":"%s"}}\n' "$DISPATCH_FIXTURE_HEAD" ;; *) return 0 ;; esac; }
  PR_AUTHOR=teammate-a; tick_pr_head() { printf '%s\n' "$DISPATCH_FIXTURE_HEAD"; }; dispatches=(); : > "$LOG"; rm -rf "$A/.teammate-owned-pr-heads"
  dispatch_pending true
  [[ "${dispatches[*]}" != issue-4903 ]] || fail 'local refill dispatched an implement worker to a teammate-owned PR'
  grep -Fq "teammate-owned PR#503 head=$sha" "$LOG" || fail "local refill did not record the teammate-owned PR head"
)

# A stale owner follows the ordinary footprint path and clears its wait markers after admission.
(
  jq -n '{units:[{id:"released-owner",stage:"rereview"},
    {id:"stale-waiter",stage:"implement-pending",footprint_wait_owner:"released-owner",footprint_wait_since:"2026-11-11T18:00:00Z",history:[]}]}' > "$UNITS"
  printf '%s\n' '{"workers":[]}' > "$WORKERS"
  TICK_FOOTPRINT_CAP=2; TICK_FOOTPRINT_CAP_SEEN=0; TICK_FOOTPRINT_CAP_LAST=''; TICK_FOOTPRINT_CAP_HIT=false
  TICK_FOOTPRINT_DEFER=true; TICK_FOOTPRINT_PREFLIGHT_STATUS=ready; TICK_DISPATCH_SKIPS=()
  footprint_checked=0
  _footprint_room() { footprint_checked=$((footprint_checked + 1)); return 0; }
  unit="$(jqf -c '.units[] | select(.id=="stale-waiter")' "$UNITS")"
  footprint_room stale-waiter "$unit" false || fail 'stale owner should follow the normal footprint path'
  [[ "$footprint_checked" == 1 ]] || fail 'stale owner was not checked by _footprint_room'
  jqf -e '.units[] | select(.id=="stale-waiter") | (has("footprint_wait_owner") or has("footprint_wait_since")) | not' "$UNITS" >/dev/null \
    || fail 'stale owner wait markers were not cleared after admission'
)

scheduler_issue_state() { printf '{"state":"in-progress"}\n'; }
scheduler_route_to_recut() { :; }
tick_pr_state() { printf 'OPEN\n'; }
ticket_budget_reason() { printf 'rounds 3 of 3\n'; }
write_workers 3
red_history() { # first-result second-result [extra-first-event]
  jq -cn --arg a "$1" --arg b "$2" --argjson extra "${3:-[]}" '$extra + [{stage:"self-check-red",result:$a,at:"2026-11-08T10:00:00Z"},{stage:"repair-no-push",at:"2026-11-08T10:30:00Z"},{stage:"self-check-red",result:$b,at:"2026-11-08T11:00:00Z"}]'
}
stop_loss_case() {
  jq -n --arg id "$1" --argjson h "$2" --arg pr "$3" --arg stage "$4" --argjson extra "$5" \
    '{units:[({id:$id,issue:($id | ltrimstr("issue-") | tonumber),stage:$stage,task:"fixture task text",branch:("agent/" + $id),lane:"pr",title:"fixture stop-loss",history:$h} + (if $pr == "" then {} else {pr:($pr | tonumber),review_report:"review-fixture.md"} end) + $extra)]}' > "$UNITS"
  stop_loss_calls=0; : > "$LOG"; SECONDS=0
  dispatch_pending false
}
environment_red_history() {
  local output="$SUP/self-check-$1.log"
  printf '%s\n' "$2" > "$output"
  jq -cn --arg output "$output" --arg reason "$3" '[{stage:"self-check-red",result:$output,reason:$reason,at:"2026-11-08T10:00:00Z"}]'
}
case_stage() { jq -r --arg id "$1" '.units[] | select(.id == $id) | .stage' "$UNITS"; }
case_events() { jq -r --arg id "$1" '[.units[] | select(.id == $id) | .history[].stage] | join(",")' "$UNITS"; }
same_a='self-check failed at 4f9a2c1d: 12 tests, 3 failed (core/budget)'
same_b='self-check failed at 77be0e3a: 15 tests, 3 failed (core/budget)'
head_one=2222222222222222222222222222222222222222
tick_pr_head() { printf '%s\n' "$head_one"; }
stop_loss_case issue-4911 "$(red_history "$same_a" "$same_b")" '' implement-pending '{}'
[[ "$stop_loss_calls" == 0 && "$(case_stage issue-4911)" == blocked-external \
    && "$(jq -r '.units[] | select(.id == "issue-4911") | .size_recut_pending // false' "$UNITS")" == true ]] \
  || fail "a repeated failure recut did not stay open while child tickets are pending (calls=$stop_loss_calls stage=$(case_stage issue-4911))"
[[ "$(case_events issue-4911)" == *supervisor-budget-recut,supervisor-cap-default ]] || fail "recut and cap-default events missing: $(case_events issue-4911)"
[[ "$(case_events issue-4911)" != *supervisor-escalated* && "$(case_events issue-4911)" != *supervisor-review* ]] || fail "a repeated failure reached the arbiter: $(case_events issue-4911)"
jq -e '.units[0].history[-1].result | contains("stop-loss same failure")' "$UNITS" >/dev/null || fail "the cap-default event does not name the stop-loss same failure"
# Same again after a recut was already spent: park (an open PR is never closed by this route).
stop_loss_case issue-4912 "$(red_history "$same_a" "$same_b" '[{"stage":"supervisor-budget-recut","result":"earlier","at":"2026-11-07T10:00:00Z"}]')" '' implement-pending '{}'
[[ "$stop_loss_calls" == 0 && "$(case_stage issue-4912)" == parked && "$(case_events issue-4912)" == *supervisor-budget-park,supervisor-cap-default ]] \
  || fail "a repeat after a spent recut was not parked (calls=$stop_loss_calls stage=$(case_stage issue-4912) events=$(case_events issue-4912))"
stop_loss_case issue-4913 "$(red_history "$same_a" "$same_b")" 513 repair-pending '{}'
[[ "$stop_loss_calls" == 0 && "$(case_stage issue-4913)" == parked ]] || fail "a repeated failure on a PR unit was not parked (calls=$stop_loss_calls stage=$(case_stage issue-4913))"
[[ "$(jq -r '.units[0].parked_reason' "$UNITS")" == "stop-loss same failure: $same_b" && "$(jq -r '.units[0].stop_loss_park_head' "$UNITS")" == "$head_one" ]] \
  || fail "the park reason or the PR head it waits on is wrong: $(jq -c '.units[0] | [.parked_reason, .unpark_condition, .stop_loss_park_head]' "$UNITS")"
# Exit 1: the park holds while the PR head is the one it parked on, and requeues with a refilled budget when it changes.
stop_loss_unpark_sweep
[[ "$(case_stage issue-4913)" == parked ]] || fail "the park lifted with an unchanged PR head"
head_one=3333333333333333333333333333333333333333
tick_pr_head() { printf '%s\n' "$head_one"; }
stop_loss_unpark_sweep
[[ "$(case_stage issue-4913)" == repair-pending && "$(case_events issue-4913)" == *,supervisor-requeue ]] || fail "a changed PR head did not requeue: $(case_stage issue-4913) $(case_events issue-4913)"
jq -e '.units[0] | .parked_reason == null and .stop_loss_park_head == null' "$UNITS" >/dev/null || fail "the park fields survived the requeue"
stop_loss_same_failure "$(jq -c '.units[0]' "$UNITS")" >/dev/null && fail "the requeue did not restart the failure window"
# A check that is red on main belongs to main: the unit waits (main-red park, no cap default, no arbiter) and requeues once that main red is resolved.
main_sha=4444444444444444444444444444444444444444
main_red_failed_checks() { printf '["Pipeline suites"]\n'; }
tick_pr_head() { printf '%s\n' "$head_one"; }
red_check_history() { red_history 'Pipeline suites' 'Pipeline suites'; }
jq -n --argjson h "$(red_check_history | jq -c 'map(if .stage == "self-check-red" then .stage = "ci-test-red" else . end)')" --arg sha "$main_sha" \
  '{units:[{id:"issue-4917",issue:4917,pr:517,stage:"repair-pending",branch:"agent/issue-4917",lane:"pr",title:"fixture stop-loss",review_report:"review-fixture.md",history:$h},
    {id:"main-red-444444444",main_red:true,ci_sha:$sha,stage:"supervisor-review",history:[]}]}' > "$UNITS"
stop_loss_calls=0; : > "$LOG"; SECONDS=0
dispatch_pending false
[[ "$stop_loss_calls" == 0 && "$(case_stage issue-4917)" == parked && "$(jq -r '.units[0].parked_reason' "$UNITS")" == main-red ]] \
  || fail "a failure red on main was not left waiting (calls=$stop_loss_calls $(jq -c '.units[0] | [.stage,.parked_reason]' "$UNITS"))"
[[ "$(case_events issue-4917)" != *supervisor-cap-default* && "$(case_events issue-4917)" != *supervisor-escalated* ]] || fail "a main-red failure got a cap default or reached the arbiter: $(case_events issue-4917)"
[[ "$(jq -r '.units[0].history[-1].result' "$UNITS")" == "stop-loss same failure: Pipeline suites also failed on main $main_sha" ]] || fail "the wait names the wrong reason: $(jq -r '.units[0].history[-1].result' "$UNITS")"
# Exit 2: main green. The main-red unit is still open, so the wait holds; closed with a resolving SHA, it requeues.
stop_loss_unpark_sweep
[[ "$(case_stage issue-4917)" == parked ]] || fail "the wait lifted while main was still red"
jq -c '.units[1] += {stage:"closed",resolved_main_sha:"5555555555555555555555555555555555555555",resolved_main_at:"2026-11-08T12:00:00Z"}' "$UNITS" > "$UNITS.new" && mv "$UNITS.new" "$UNITS"
stop_loss_unpark_sweep
[[ "$(case_stage issue-4917)" == repair-pending && "$(case_events issue-4917)" == *,supervisor-requeue ]] || fail "main green did not requeue: $(case_stage issue-4917) $(case_events issue-4917)"
stop_loss_main_red_sha 'Pipeline suites' >/dev/null && fail "a resolved main red still counted as red"
# A same-failure park with an open PR gets one timed retry: parked 24 h and main advanced -> update the branch and requeue once. Not before 24 h, not with main unchanged.
main_red_failed_checks() { return 1; }
rebases=0; ci_update_branch() { rebases=$((rebases + 1)); rebased_to="$1 $2"; return 0; }
m1=6666666666666666666666666666666666666666 m2=7777777777777777777777777777777777777777 m3=8888888888888888888888888888888888888888
park_now=$(date +%s); NOW_EPOCH=$park_now; MAIN_HEAD=$m1
stop_loss_case issue-4918 "$(red_history "$same_a" "$same_b")" 518 repair-pending '{}'
[[ "$(case_stage issue-4918)" == parked && "$(jq -r '.units[0].stop_loss_park_epoch' "$UNITS")" == "$park_now" && "$(jq -r '.units[0].stop_loss_park_main' "$UNITS")" == "$m1" ]] \
  || fail "the park did not record its time and main: $(jq -c '.units[0] | [.stage,.stop_loss_park_epoch,.stop_loss_park_main]' "$UNITS")"
NOW_EPOCH=$((park_now + 86401)); MAIN_HEAD=$m1; stop_loss_unpark_sweep
[[ "$(case_stage issue-4918)" == parked && "$rebases" == 0 ]] || fail "24 h with main unchanged lifted the park (rebases=$rebases)"
NOW_EPOCH=$((park_now + 3600)); MAIN_HEAD=$m2; stop_loss_unpark_sweep
[[ "$(case_stage issue-4918)" == parked && "$rebases" == 0 ]] || fail "main advanced inside 24 h lifted the park (rebases=$rebases)"
NOW_EPOCH=$((park_now + 86401)); MAIN_HEAD=$m2; stop_loss_unpark_sweep
[[ "$(case_stage issue-4918)" == repair-pending && "$(case_events issue-4918)" == *,supervisor-requeue && "$rebases" == 1 && "$rebased_to" == "518 $head_one" ]] \
  || fail "24 h plus main advanced did not requeue once with a branch update ($(case_stage issue-4918) rebases=$rebases $rebased_to)"
jq -e '.units[0] | .stop_loss_timed_requeue == true and .stop_loss_park_epoch == null' "$UNITS" >/dev/null || fail "the timed requeue left its marks wrong"
# The second same failure parks again, with no timed exit however long it waits or however far main moves.
jq -c --argjson more "$(red_history "$same_a" "$same_b")" '.units[0].history += $more' "$UNITS" > "$UNITS.new" && mv "$UNITS.new" "$UNITS"
stop_loss_calls=0; : > "$LOG"; SECONDS=0; MAIN_HEAD=$m2; dispatch_pending false
[[ "$stop_loss_calls" == 0 && "$(case_stage issue-4918)" == parked && "$(jq -r '.units[0].parked_reason' "$UNITS")" == "stop-loss same failure: $same_b" ]] \
  || fail "the second same failure did not park (calls=$stop_loss_calls $(jq -c '.units[0] | [.stage,.parked_reason]' "$UNITS"))"
jq -e '.units[0] | .stop_loss_park_epoch == null and .stop_loss_park_main == null' "$UNITS" >/dev/null || fail "the second park got a timed exit"
NOW_EPOCH=$((park_now + 10 * 86400)); MAIN_HEAD=$m3; stop_loss_unpark_sweep
[[ "$(case_stage issue-4918)" == parked && "$rebases" == 1 ]] || fail "the second park lifted on a timer (rebases=$rebases)"
NOW_EPOCH=$(date +%s); MAIN_HEAD=""

environment_history="$(environment_red_history issue-4930 'target check failed: target missing' target)"
target_log="$(jq -r '.[0].result' <<<"$environment_history")"
[[ "$(self_check_failure_class "$target_log")" == 'target missing' ]] || fail 'self-check target-missing output was not classified as an environment failure'
stop_loss_case issue-4930 "$environment_history" 530 repair-pending '{}'
[[ "$stop_loss_calls" == 0 && "$(case_stage issue-4930)" == parked ]] \
  || fail "a target-missing self-check red started a fresh repair segment (calls=$stop_loss_calls stage=$(case_stage issue-4930))"
jq -e '.units[0] | .parked_reason == "self-check environment failure: target missing" and .unpark_condition == "self-check environment failure: target missing" and ([.history[] | select(.stage == "supervisor-requeue")] | length == 0)' "$UNITS" >/dev/null \
  || fail "the target-missing park lost its condition or refilled the budget: $(jq -c '.units[0]' "$UNITS")"

target_not_found_history="$(environment_red_history issue-4939 'target check failed: target not found' target)"
target_not_found_log="$(jq -r '.[0].result' <<<"$target_not_found_history")"
[[ "$(self_check_failure_class "$target_not_found_log")" == 'target missing' ]] \
  || fail 'self-check target-not-found output was not classified as an environment failure'
stop_loss_case issue-4939 "$target_not_found_history" 539 repair-pending '{}'
[[ "$stop_loss_calls" == 0 && "$(case_stage issue-4939)" == parked ]] \
  || fail "a target-not-found self-check red started a fresh repair segment (calls=$stop_loss_calls stage=$(case_stage issue-4939))"

code_history="$(jq -cn --argjson old "$environment_history" '$old + [{stage:"self-check-red",result:"Pipeline suites",reason:"test failure",at:"2026-11-08T11:00:00Z"}]')"
stop_loss_case issue-4933 "$code_history" 533 repair-pending '{}'
[[ "$stop_loss_calls" == 0 && "$(case_stage issue-4933)" == repair-pending \
    && "$(jq -r '.units[0].history[-1] | .stage + " " + (.result // "")' "$UNITS")" == 'supervisor-requeue scheduler fresh-signal requeue: self-check-red Pipeline suites' ]] \
  || fail "a code-class latest red did not preserve the fresh requeue after an older environment red (calls=$stop_loss_calls stage=$(case_stage issue-4933))"

recovered_history="$(jq -cn --argjson old "$environment_history" '$old + [{stage:"self-check-pass",result:"self-check passed",at:"2026-11-08T10:30:00Z"},{stage:"ci-test-red",result:"Pipeline suites",at:"2026-11-08T11:00:00Z"}]')"
stop_loss_case issue-4937 "$recovered_history" 537 repair-pending '{}'
[[ "$stop_loss_calls" == 0 && "$(case_stage issue-4937)" == repair-pending \
    && "$(jq -r '.units[0].history[-1] | .stage + " " + (.result // "")' "$UNITS")" == 'supervisor-requeue scheduler fresh-signal requeue: ci-test-red Pipeline suites' ]] \
  || fail "an environment red superseded by a passing self-check blocked a later code red (calls=$stop_loss_calls stage=$(case_stage issue-4937))"

environment_history="$(environment_red_history issue-4931 'proof environment unavailable: browser runner is unavailable' proof)"
stop_loss_case issue-4931 "$environment_history" 531 repair-pending '{}'
[[ "$(case_stage issue-4931)" == parked ]] || fail "a proof-environment red did not park: $(case_stage issue-4931)"
head_one=9999999999999999999999999999999999999999
stop_loss_unpark_sweep
[[ "$(case_stage issue-4931)" == repair-pending && "$(case_events issue-4931)" == *,supervisor-requeue ]] \
  || fail "a changed PR head did not release the proof-environment park: $(case_stage issue-4931) $(case_events issue-4931)"

environment_history="$(environment_red_history issue-4938 'target check failed: target missing' target)"
stop_loss_case issue-4938 "$environment_history" 538 repair-pending '{"self_check_sha":"2222222222222222222222222222222222222222"}'
[[ "$(case_stage issue-4938)" == parked ]] || fail 'a target-missing red with a prior failed head did not park'
stop_loss_unpark_sweep
[[ "$(case_stage issue-4938)" == repair-pending && "$(case_events issue-4938)" == *,supervisor-requeue ]] \
  || fail 'a PR head that changed before parking did not release the target-missing park'

environment_history="$(environment_red_history issue-4932 'incident report check failed: incident implementation report is unavailable' 'incident report')"
park_now=$(date +%s); NOW_EPOCH=$park_now; MAIN_HEAD=$m1
stop_loss_case issue-4932 "$environment_history" 532 repair-pending '{"implementation_report":"report-4932.md","self_check_report_hash":""}'
[[ "$(case_stage issue-4932)" == parked ]] || fail "an unavailable implementation report did not park: $(case_stage issue-4932)"
jq -c --argjson epoch "$park_now" --arg main "$m1" '.units[0].stop_loss_park_epoch=$epoch | .units[0].stop_loss_park_main=$main' "$UNITS" > "$UNITS.new" && mv "$UNITS.new" "$UNITS"
NOW_EPOCH=$((park_now + 86401)); MAIN_HEAD=$m2; rebases=0
stop_loss_unpark_sweep
[[ "$(case_stage issue-4932)" == parked && "$rebases" == 0 ]] \
  || fail "the 24 h main-advance retry released an environment park (stage=$(case_stage issue-4932) rebases=$rebases)"
printf '%s\n' 'restored implementation report' > "$SUP/report-4932.md"
stop_loss_unpark_sweep
[[ "$(case_stage issue-4932)" == repair-pending && "$(case_events issue-4932)" == *,supervisor-requeue ]] \
  || fail "a restored implementation report did not release its park: $(case_stage issue-4932) $(case_events issue-4932)"
NOW_EPOCH=$(date +%s); MAIN_HEAD=""

environment_history="$(environment_red_history issue-4935 'self-check failed: browser unavailable' browser)"
jq -n --arg output "$(jq -r '.[0].result' <<<"$environment_history")" \
  '{units:[{id:"issue-4935",pr:535,stage:"supervisor-review",task:"repair fixture",branch:"agent/issue-4935",history:[
    {stage:"write-start",work_type:"repair",at:"2026-11-08T08:00:00Z"},
    {stage:"self-check-red",result:$output,reason:"browser unavailable",at:"2026-11-08T10:00:00Z"},
    {stage:"supervisor-escalated",result:"repair cap",at:"2026-11-08T11:00:00Z"}]}]}' > "$UNITS"
supervisor_requeue_unit issue-4935 requeue 'resume the repair' '{"decision":"generic requeue"}'
[[ "$(case_stage issue-4935)" == parked ]] \
  || fail "a generic arbiter ruling refilled the repair cap after a browser-environment red (stage=$(case_stage issue-4935))"
jq -e '.units[0] | .parked_reason == "self-check environment failure: browser unavailable" and ([.history[] | select(.stage == "supervisor-requeue")] | length == 0)' "$UNITS" >/dev/null \
  || fail 'the arbiter environment park lost its condition or recorded a requeue'

jq -n --arg output "$(jq -r '.[0].result' <<<"$environment_history")" \
  '{units:[{id:"issue-4936",pr:536,stage:"supervisor-review",task:"repair fixture",branch:"agent/issue-4936",history:[
    {stage:"write-start",work_type:"repair",at:"2026-11-08T08:00:00Z"},
    {stage:"self-check-red",result:$output,reason:"browser unavailable",at:"2026-11-08T10:00:00Z"},
    {stage:"supervisor-escalated",result:"repair cap",at:"2026-11-08T11:00:00Z"}]}]}' > "$UNITS"
supervisor_requeue_unit issue-4936 requeue 'repair the missing browser in the self-check environment' '{"decision":"environment repair"}'
jq -e '.units[0] | .stage == "implement-pending" and .history[-1].stage == "supervisor-requeue" and .history[-1].result == "repair the missing browser in the self-check environment"' "$UNITS" >/dev/null \
  || fail 'an environment-specific arbiter repair ruling did not release the browser-environment park'

# A first-time red is a fresh signal now: the scheduler requeues it once (see below). A ruling between the reds, or a cap default already given: as before.
stop_loss_case issue-4915 "$(red_history "$same_a" "$same_b" '[]' | jq -c '.[0:2] + [{stage:"supervisor-requeue",at:"2026-11-08T10:45:00Z"}] + .[2:]')" 150 repair-pending '{}'
[[ "$stop_loss_calls" == 0 && "$(case_events issue-4915)" == *,supervisor-requeue,self-check-red,supervisor-requeue ]] || fail "a red from before a ruling counted as an earlier round (calls=$stop_loss_calls $(case_events issue-4915))"
stop_loss_case issue-4916 "$(red_history "$same_a" "$same_b" '[{"stage":"supervisor-cap-default","result":"branch=park: earlier","at":"2026-11-07T10:00:00Z"}]')" 160 repair-pending '{}'
[[ "$stop_loss_calls" == 1 && "$(case_stage issue-4916)" == repair-pending ]] || fail "a unit that already had its cap default must still go to the supervisor (calls=$stop_loss_calls)"

fresh_prefix='scheduler fresh-signal requeue: '
fresh_events() { # stages and results of the unit's history, one per line
  jq -r --arg id "$1" '.units[] | select(.id == $id) | .history[] | .stage + " " + (.result // "")' "$UNITS"
}
rework='{"stage":"review-request-changes","result":"2 findings","at":"2026-11-08T10:00:00Z"}'
sched_rework="{\"stage\":\"supervisor-requeue\",\"result\":\"${fresh_prefix}review-request-changes\",\"at\":\"2026-11-08T10:30:00Z\"}"
conflict='{"stage":"merge-conflict","result":"main moved","at":"2026-11-08T11:00:00Z"}'
sched_conflict="{\"stage\":\"supervisor-requeue\",\"result\":\"${fresh_prefix}merge-conflict\",\"at\":\"2026-11-08T11:30:00Z\"}"
rm -f "$MAC_AUTOPILOT_RUNTIME_DIR/node-health.json"
stop_loss_case issue-4921 "[$rework]" 521 repair-pending '{}'
[[ "$stop_loss_calls" == 0 && "$(case_stage issue-4921)" == repair-pending ]] || fail "a fresh signal was not requeued in place (calls=$stop_loss_calls stage=$(case_stage issue-4921))"
[[ "$(fresh_events issue-4921 | tail -1)" == "supervisor-requeue ${fresh_prefix}review-request-changes" ]] || fail "the requeue event does not name the signal: $(fresh_events issue-4921)"
[[ "$(case_events issue-4921)" != *supervisor-review* && "$(case_events issue-4921)" != *supervisor-escalated* && "$(case_events issue-4921)" != *supervisor-arbiter* ]] || fail "a fresh signal reached the arbiter: $(case_events issue-4921)"
# Repeated review requests already in the ruling window are not fresh; they use the existing supervisor stop-loss route.
stop_loss_case issue-4934 "[$rework,$rework,$rework]" 534 repair-pending '{}'
[[ "$stop_loss_calls" == 1 && "$(fresh_events issue-4934 | grep -c "$fresh_prefix")" == 0 ]] \
  || fail "repeated review requests were requeued as fresh (calls=$stop_loss_calls stage=$(case_stage issue-4934) events=$(case_events issue-4934))"
stop_loss_case issue-4922 "$(red_history 'Pipeline suites' 'Pipeline suites' | jq -c '.[0:1]')" '' implement-pending '{}'
[[ "$stop_loss_calls" == 0 && "$(fresh_events issue-4922 | tail -1)" == "supervisor-requeue ${fresh_prefix}self-check-red Pipeline suites" ]] || fail "a first-time red was not requeued with its check named: $(fresh_events issue-4922)"
# Same signal again after the requeue: the same-failure route (park, an open PR is never closed by it), no second requeue and no arbiter.
stop_loss_case issue-4923 "[$rework,$sched_rework,$rework]" 523 repair-pending '{}'
[[ "$stop_loss_calls" == 0 && "$(case_stage issue-4923)" == parked && "$(jq -r '.units[0].parked_reason' "$UNITS")" == 'stop-loss same failure: review-request-changes' ]] \
  || fail "the same signal after a requeue did not take the same-failure route (calls=$stop_loss_calls stage=$(case_stage issue-4923) $(jq -c '.units[0] | [.parked_reason]' "$UNITS"))"
[[ "$(fresh_events issue-4923 | grep -c "$fresh_prefix")" == 1 ]] || fail "a repeated signal was requeued again: $(fresh_events issue-4923)"
stop_loss_case issue-4924 "$(red_history 'Pipeline suites' 'Pipeline suites' | jq -c --argjson s "{\"stage\":\"supervisor-requeue\",\"result\":\"${fresh_prefix}self-check-red Pipeline suites\",\"at\":\"2026-11-08T10:45:00Z\"}" '.[0:2] + [$s] + .[2:]')" 524 repair-pending '{}'
[[ "$stop_loss_calls" == 0 && "$(case_stage issue-4924)" == parked && "$(jq -r '.units[0].parked_reason' "$UNITS")" == 'stop-loss same failure: Pipeline suites' ]] \
  || fail "a red repeating the requeued one did not take the same-failure route (calls=$stop_loss_calls stage=$(case_stage issue-4924))"
# A different fresh signal requeues once more; the third requeue-worthy stop-loss since the ruling goes to the arbiter.
stop_loss_case issue-4925 "[$rework,$sched_rework,$conflict]" 525 repair-pending '{}'
[[ "$stop_loss_calls" == 0 && "$(fresh_events issue-4925 | tail -1)" == "supervisor-requeue ${fresh_prefix}merge-conflict" ]] || fail "a different fresh signal was not requeued: $(fresh_events issue-4925)"
stop_loss_case issue-4926 "[$rework,$sched_rework,$conflict,$sched_conflict,{\"stage\":\"ci-test-red\",\"result\":\"Other suite\",\"at\":\"2026-11-08T12:00:00Z\"}]" 526 repair-pending '{}'
[[ "$stop_loss_calls" == 1 && "$(fresh_events issue-4926 | grep -c "$fresh_prefix")" == 2 ]] || fail "a third stop-loss was not left to the arbiter (calls=$stop_loss_calls $(fresh_events issue-4926))"
# A real ruling in between starts the count over.
stop_loss_case issue-4927 "[$rework,$sched_rework,$conflict,$sched_conflict,{\"stage\":\"supervisor-requeue\",\"result\":\"arbiter\",\"at\":\"2026-11-08T11:45:00Z\"},$rework]" 527 repair-pending '{}'
[[ "$stop_loss_calls" == 0 && "$(fresh_events issue-4927 | tail -1)" == "supervisor-requeue ${fresh_prefix}review-request-changes" ]] || fail "an arbiter ruling did not restart the fresh-requeue count (calls=$stop_loss_calls)"
# A front that is not a fresh signal, and a wall budget, stay with the arbiter.
stop_loss_case issue-4928 '[{"stage":"repair-no-push","result":"head unchanged","at":"2026-11-08T10:00:00Z"}]' 528 repair-pending '{}'
[[ "$stop_loss_calls" == 1 && "$(fresh_events issue-4928 | grep -c "$fresh_prefix")" == 0 ]] || fail "a non-fresh front was requeued by the scheduler (calls=$stop_loss_calls)"
ticket_budget_reason() { printf 'wall 300min of 240min after 3 rounds\n'; }
stop_loss_case issue-4929 "[$rework]" 529 repair-pending '{}'
[[ "$stop_loss_calls" == 1 && "$(fresh_events issue-4929 | grep -c "$fresh_prefix")" == 0 ]] || fail "a wall-budget stop-loss was requeued by the scheduler (calls=$stop_loss_calls)"
ticket_budget_reason() { printf 'rounds 3 of 3\n'; }

# Per-class counts survive scheduler fresh-signal requeues and reset at the next real ruling.
alternating_failure_history() { # first stage, number of alternating failure rounds
  jq -cn --arg first "$1" --arg prefix "$STOP_LOSS_FRESH_PREFIX" --argjson rounds "$2" '
    [range(0; $rounds) as $i
      | (if (($i % 2 == 0) == ($first == "merge-conflict")) then "merge-conflict" else "ci-test-red" end) as $signal
      | (["alpha","beta","gamma","delta","epsilon"][$i]) as $label
      | {stage:"write-start",work_type:"repair"},
        {stage:$signal,result:($signal + " " + $label)},
        (if $i < ($rounds - 1) then {stage:"supervisor-requeue",result:($prefix + $signal)} else empty end)
    ]'
}
ticket_budget_stub="$(declare -f ticket_budget_reason)"
eval "$ticket_budget_reason_real"
TICKET_ROUND_BUDGET=3
history="$(alternating_failure_history merge-conflict 4)"
unit="$(jq -cn --argjson history "$history" '{id:"issue-4951",stage:"repair-pending",history:$history}')"
[[ -z "$(ticket_budget_reason "$unit")" ]] || fail 'two conflicts and two test-red rounds reached the three-round per-type bound'
history="$(alternating_failure_history merge-conflict 5)"
unit="$(jq -cn --argjson history "$history" '{id:"issue-4952",stage:"repair-pending",history:$history}')"
[[ "$(ticket_budget_reason "$unit")" == 'merge-conflict rounds 3 of 3' ]] || fail 'alternating conflict/test-red rounds did not hit the conflict bound'
[[ "$(stop_loss_same_failure "$unit")" == 'merge-conflict rounds 3 of 3' ]] || fail 'the conflict bound did not enter the stop-loss route'
stop_loss_case issue-4952 "$history" '' repair-pending '{}'
[[ "$stop_loss_calls" == 0 && "$(case_stage issue-4952)" == blocked-external \
    && "$(jq -r '.units[] | select(.id == "issue-4952") | .size_recut_pending // false' "$UNITS")" == true \
    && "$(case_events issue-4952)" == *supervisor-budget-recut* ]] \
  || fail "the alternating failure loop did not stop at its bound while keeping its recut unit open (calls=$stop_loss_calls stage=$(case_stage issue-4952))"
history="$(alternating_failure_history ci-test-red 5)"
unit="$(jq -cn --argjson history "$history" '{id:"issue-4953",stage:"repair-pending",history:$history}')"
[[ "$(ticket_budget_reason "$unit")" == 'test-red rounds 3 of 3' ]] || fail 'the test-red bound was not counted separately'
eval "$ticket_budget_stub"

# Delivery rate: under 50% on the scorecard (the last 6 decided outcomes within 7 days; null below 6) sends fresh signals back to the arbiter; 50% or null requeues.
fresh_rate() { printf '{"metrics":[{"id":"supervisor.fresh_requeue_delivery_24h","value":%s}]}\n' "$1" > "$MAC_AUTOPILOT_RUNTIME_DIR/node-health.json"; }
fresh_rate 33.3
stop_loss_case issue-4931 "[$rework]" 531 repair-pending '{}'
[[ "$stop_loss_calls" == 1 && "$(fresh_events issue-4931 | grep -c "$fresh_prefix")" == 0 ]] || fail "a delivery rate of 33.3% still requeued in the scheduler (calls=$stop_loss_calls)"
fresh_rate 16.7   # measured 2026-11-13: 1 of the last 6 decided outcomes delivered; the gate must be closed
stop_loss_case issue-4940 "[$rework]" 540 repair-pending '{}'
[[ "$stop_loss_calls" == 1 && "$(fresh_events issue-4940 | grep -c "$fresh_prefix")" == 0 ]] || fail "a 1-of-6 delivery rate (16.7%) still requeued in the scheduler (calls=$stop_loss_calls)"
fresh_rate 50
stop_loss_case issue-4932 "[$rework]" 532 repair-pending '{}'
[[ "$stop_loss_calls" == 0 && "$(fresh_events issue-4932 | grep -c "$fresh_prefix")" == 1 ]] || fail "a delivery rate of 50% did not requeue (calls=$stop_loss_calls)"
fresh_rate null
stop_loss_case issue-4933 "[$rework]" 533 repair-pending '{}'
[[ "$stop_loss_calls" == 0 && "$(fresh_events issue-4933 | grep -c "$fresh_prefix")" == 1 ]] || fail "no rate (under 6 outcomes) did not requeue (calls=$stop_loss_calls)"
jq -n '[{state:"CHANGES_REQUESTED",submitted_at:"2026-11-11T01:00:00Z",user:{login:"human-reviewer",type:"User"},body:"take approach B instead",html_url:"https://example.test/r1"},
  {state:"COMMENTED",submitted_at:"2026-11-11T02:00:00Z",user:{login:"ci-bot[bot]",type:"Bot"},body:"bot noise",html_url:"https://example.test/r2"},
  {state:"CHANGES_REQUESTED",submitted_at:"2026-10-01T00:00:00Z",user:{login:"old-reviewer",type:"User"},body:"stale",html_url:"https://example.test/r0"}]' > "$fixture/human-reviews.json"
jq -n '[{created_at:"2026-11-11T01:30:00Z",user:{login:"human-reviewer",type:"User"},body:"use B here",path:"engine/x.sh",html_url:"https://example.test/c1"},
  {created_at:"2026-11-11T01:45:00Z",user:{login:"ci-bot[bot]",type:"Bot"},body:"bot line",path:"engine/x.sh",html_url:"https://example.test/c2"},
  {created_at:"2026-11-11T03:00:00Z",user:{login:"zeno",type:"User"},body:"<!-- zf-agent-comment -->\nagent note",path:"engine/x.sh",html_url:"https://example.test/c3"}]' > "$fixture/human-comments.json"
gh() {
  printf '%s %s\n' "${1:-}" "${2:-}" >> "$GH_CALLS"
  case "$*" in
    'pr list'*) cat "$FIXTURE_PRS" ;;
    *'pulls?state=open&per_page=100'*) pr_rest_response ;;
    *'pulls/505/reviews?per_page=100'*)
      printf 'HTTP/2 200 OK\r\nETag: "reviews-505"\r\n\r\n'; cat "$fixture/human-reviews.json" ;;
    'api --paginate repos/{owner}/{repo}/pulls/505/reviews') cat "$fixture/human-reviews.json" ;;
    'api --paginate repos/{owner}/{repo}/pulls/505/comments'*) cat "$fixture/human-comments.json" ;;
    *) printf 'unexpected gh query during human feedback: %s\n' "$*" >&2; return 97 ;;
  esac
}
jq -n --arg sha "$sha" '[{number:505,headRefOid:$sha,headRefName:"agent/issue-4910",baseRefName:"main",isDraft:false,title:"fixture",labels:[],body:"",
  statusCheckRollup:[],mergeable:"MERGEABLE",createdAt:"2026-11-10T00:00:00Z",reviewDecision:"CHANGES_REQUESTED"}]' > "$FIXTURE_PRS"
jq -n '{units:[{id:"issue-4910",stage:"ready-to-merge",pr:505,branch:"agent/issue-4910",lane:"pr",title:"fixture ready",approved_sha:"3333333333333333333333333333333333333333",
  history:[{stage:"write-start",result:"",at:"2026-11-11T00:00:00Z"}]}]}' > "$UNITS"
TICK_PRS="$(cat "$FIXTURE_PRS")"
ready_changes_requested_sweep
jq -e '.units[0] | .stage == "repair-pending" and .approved_sha == null and .history[-1].stage == "review-changes-requested"' "$UNITS" >/dev/null \
  || fail "a human changes-requested review did not move the ready unit to repair: $(cat "$UNITS")"
hint="$(human_feedback_block 505 2026-11-11T00:00:00Z)"
[[ "$hint" == *"take approach B instead"* && "$hint" == *"use B here"* && "$hint" == *"https://example.test/c1"* ]] || fail "repair hint lacks the human feedback: $hint"
[[ "$hint" != *"bot noise"* && "$hint" != *"bot line"* && "$hint" != *"agent note"* && "$hint" != *stale* ]] || fail "repair hint carries bot, engine or pre-dispatch feedback: $hint"
tick_prs_changed
# Fail closed (#119): an unreadable review list skips the repair this tick. Dispatching without the feedback would write a
# write-start that hides it from every later pass. Subshell: the room, pick and footprint stubs stay local to this case.
(
  jq -n --arg sha "$sha" '[{number:501,headRefOid:$sha,headRefName:"agent/issue-4901",baseRefName:"main",isDraft:false,title:"fixture",labels:[],body:"",
    statusCheckRollup:[],mergeable:"MERGEABLE",createdAt:"2026-11-03T00:00:00Z"}]' > "$FIXTURE_PRS"
  gh() {
    printf '%s %s\n' "${1:-}" "${2:-}" >> "$GH_CALLS"
    case "$*" in
      'pr list'*) cat "$FIXTURE_PRS" ;;
      *'pulls?state=open&per_page=100'*) pr_rest_response ;;
      *'pulls/501/reviews?per_page=100'*) return 1 ;;
      'api --paginate repos/{owner}/{repo}/pulls/501/reviews') return 1 ;;
      *) printf 'unexpected gh query during unreadable feedback: %s\n' "$*" >&2; return 97 ;;
    esac
  }
  room_for() { return 0; }
  footprint_room() { return 0; }
  pr_branch_writer_gate() { return 0; }
  pr_branch_writer_gate_for_branch() { return 0; }
  token_spend_gate() { return 0; }
  ticket_budget_reason() { :; }
  loop_rounds() { printf 0; }
  pick() { PICK_MODEL=fixture; PICK_EFFORT=high; return 0; }
  jq -n '{units:[{id:"issue-4901",stage:"repair-pending",pr:501,branch:"agent/issue-4901",lane:"pr",title:"fixture repair",review_report:"review-501.md",history:[]}]}' > "$UNITS"
  printf '%s\n' '# review 501: fixture' > "$MAC_AUTOPILOT_SUPERVISOR_DIR/review-501.md"
  dispatch_calls=0; write_workers 7; : > "$GH_CALLS"; : > "$LOG"
  dispatch_pending false
  [[ "$dispatch_calls" == 0 ]] || fail "a repair dispatched with unreadable human feedback (calls=$dispatch_calls)"
  grep -Fq 'human PR feedback unreadable, retry next tick' "$LOG" || fail "unreadable feedback was not named in the log: $(cat "$LOG")"
  jq -e '.units[] | select(.id == "issue-4901") | .stage == "repair-pending" and ([.history[].stage] | index("write-start") == null)' "$UNITS" >/dev/null \
    || fail "unreadable feedback still wrote a write-start: $(jq -c '.units[] | select(.id == "issue-4901")' "$UNITS")"
) || exit 1
tick_prs_changed
# Fail closed (#119): an unreadable review list leaves a CHANGES_REQUESTED ready unit where it is, approved_sha included, for the next tick.
(
  jq -n --arg sha "$sha" '[{number:506,headRefOid:$sha,headRefName:"agent/issue-4911",baseRefName:"main",isDraft:false,title:"fixture",labels:[],body:"",
    statusCheckRollup:[],mergeable:"MERGEABLE",createdAt:"2026-11-10T00:00:00Z",reviewDecision:"CHANGES_REQUESTED"}]' > "$FIXTURE_PRS"
  gh() {
    printf '%s %s\n' "${1:-}" "${2:-}" >> "$GH_CALLS"
    case "$*" in
      *'pulls?state=open&per_page=100'*) pr_rest_response ;;
      *'pulls/506/reviews?per_page=100'*) return 1 ;;
      *) return 1 ;;
    esac
  }
  jq -n --arg sha "$sha" '{units:[{id:"issue-4911",stage:"ready-to-merge",pr:506,branch:"agent/issue-4911",lane:"pr",title:"fixture ready",approved_sha:$sha,
    history:[{stage:"write-start",result:"",at:"2026-11-11T00:00:00Z"}]}]}' > "$UNITS"
  TICK_PRS="$(cat "$FIXTURE_PRS")"
  ready_changes_requested_sweep
  jq -e --arg sha "$sha" '.units[0] | .stage == "ready-to-merge" and .approved_sha == $sha and ([.history[].stage] | index("review-changes-requested") == null)' "$UNITS" >/dev/null \
    || fail "an unreadable review list moved or cleared a ready unit: $(cat "$UNITS")"
  grep -Fq 'human feedback unreadable, retry next tick' "$LOG" || fail "unreadable sweep feedback was not named in the log: $(cat "$LOG")"
) || exit 1
tick_prs_changed

rm -f "$MAC_AUTOPILOT_RUNTIME_DIR/node-health.json"
unset -f fresh_events fresh_rate
unset -f red_history stop_loss_case case_stage case_events

unset -f red_history stop_loss_case case_stage case_events red_check_history ci_update_branch
echo 'dispatch-census-capacity.test.sh: pass (0 gh calls at 8/8 for refill and full tick; one census at 7/8; CONFLICTING census row repaired not reviewed; refill deadline; silent skip named; human changes-requested moves ready to repair; repair hint carries human feedback only)'
