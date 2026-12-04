#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
export ZF_REPO=test/repo
source "$SCRIPT_DIR/lib.sh"
source "$SCRIPT_DIR/night/outcomes-audit.sh"

REPO="$ZF_REPO"
roadmap_ensure_issue_parent() { :; }
ensure_state_labels() { :; }
ISSUE_LABEL_SNAPSHOT_STATE[on-hold]=complete
ISSUE_LABEL_SNAPSHOT_IDS[on-hold]=""
GH_WRITES="$AGENT_HOME/gh-writes"
guarded_write() { printf '%s\n' "$*" >> "$GH_WRITES"; }

state_merge 5301 '{"state":"ready-for-agent"}'
issue_reconcile_closed_state 5301 '{"number":5301,"state":"CLOSED","stateReason":"COMPLETED","closedAt":"2026-10-12T12:00:00Z","labels":[{"name":"ready-for-agent"}]}'
[[ "$(state_read 5301 | jq -r .state)" == concluded ]]
grep -Fq -- 'issue edit 5301' "$GH_WRITES"
grep -Fq -- '--remove-label ready-for-agent' "$GH_WRITES"
grep -Fq -- '--add-label concluded' "$GH_WRITES"
echo 'ok - completed close reconciles state and labels through issue_transition'

state_merge 5302 '{"state":"tracker"}'
state_merge 5303 '{"state":"needs-advisor"}'
closed_rows='[
  {"number":5302,"stateReason":"NOT_PLANNED","closedAt":"2026-10-12T12:00:00Z","labels":[{"name":"pipeline-system"}]},
  {"number":5303,"stateReason":"NOT_PLANNED","closedAt":"2026-10-12T12:00:00Z","labels":[{"name":"duplicate"}]}
]'
outcomes_reconcile_closed_states "$AGENT_HOME" "$closed_rows"
[[ "$(state_read 5302 | jq -r .state)" == wontfix ]]
[[ "$(state_read 5303 | jq -r .state)" == duplicate ]]
grep -Fq -- '--add-label wontfix' "$GH_WRITES"
grep -Fq -- '--add-label duplicate' "$GH_WRITES"
echo 'ok - not-planned and duplicate closes reconcile through shared close path'

state_merge 5306 '{"state":"ready-for-agent","released":true}'
issue_reconcile_closed_state 5306 '{"number":5306,"state":"CLOSED","stateReason":"COMPLETED","closedAt":"2026-10-12T12:00:00Z","labels":[{"name":"ready-for-agent"}]}'
[[ "$(state_read 5306 | jq -r .state)" == concluded ]]
GH_WRITES_5306="$(grep -F 'issue edit 5306' "$GH_WRITES")"
grep -Fq -- '--add-label released' <<< "$GH_WRITES_5306"
if grep -Fq -- '--add-label concluded' <<< "$GH_WRITES_5306"; then
  echo 'not ok - released close wrote the concluded stage label' >&2
  exit 1
fi
[[ "$(outcomes_state_label_drift "$AGENT_HOME" '[{"number":5306,"labels":[{"name":"released"}]}]')" == state-label-drift=0 ]]
echo 'ok - released close keeps the released stage label and concluded lifecycle state'

state_merge 5310 '{"state":"ready-for-agent","state_changed_at":"2026-10-01T00:00:00Z"}'
jq '.state_changed_at="2026-10-01T00:00:00Z"' "$(state_file 5310)" > "$(test_state_dir_for "$AGENT_HOME" "$ZF_REPO")/5310.json.tmp"
mv "$(test_state_dir_for "$AGENT_HOME" "$ZF_REPO")/5310.json.tmp" "$(state_file 5310)"
gh_q() {
  [[ "$*" == "issue list --repo $REPO --state closed --label ready-for-agent --limit 1000 --json number,state,stateReason,closedAt,labels" ]] || return 1
  printf '%s\n' '[{"number":5310,"state":"CLOSED","stateReason":"COMPLETED","closedAt":"2026-10-12T12:00:00Z","labels":[{"name":"ready-for-agent"}]}]'
}
closed_state_snapshot="$(outcomes_closed_state_reconciliation_snapshot "$AGENT_HOME" "$REPO" '[]' '2026-11-08T00:00:00Z')"
jq -e 'length == 1 and .[0].number == 5310 and .[0].state == "CLOSED"' <<< "$closed_state_snapshot" >/dev/null
outcomes_reconcile_closed_states "$AGENT_HOME" "$closed_state_snapshot"
[[ "$(state_read 5310 | jq -r .state)" == concluded ]]
echo 'ok - closed ready-for-agent issues reconcile from the closed-label sweep'

# Row 975: a closed-issue list over the kernel's 128 KiB per-argument limit still builds the snapshot.
gh_q() { jq -cn --arg l "$(printf 'x%.0s' {1..600})" '[range(9000; 9300) | {number: ., state: "CLOSED", stateReason: "COMPLETED", closedAt: "2026-10-12T12:00:00Z", labels: [{name: $l}]}]'; }
big_recent="$(gh_q | jq -c '.[0:250]')"
(( ${#big_recent} > 131072 )) || { echo "fixture too small: ${#big_recent}" >&2; exit 1; }
closed_state_snapshot="$(outcomes_closed_state_reconciliation_snapshot "$AGENT_HOME" "$REPO" "$big_recent" '2026-11-08T00:00:00Z')"
jq -e 'length == 250' <<< "$closed_state_snapshot" >/dev/null
echo 'ok - a closed-issue list over 128 KiB builds the snapshot'
unset -f gh_q

state_merge 5307 '{"state":"on-hold","hold":{"kind":"supervisor-inbox","reason":"protected owner decision"}}'
cp "$(state_file 5307)" "$AGENT_HOME/before-observation.json"
cp "$GH_WRITES" "$AGENT_HOME/before-observation-writes"
observed="$(outcomes_reconcile_closed_states "$AGENT_HOME" \
  '[{"number":5307,"stateReason":"COMPLETED","closedAt":"2026-10-12T12:00:00Z","labels":[]}]' observe)"
cmp "$(state_file 5307)" "$AGENT_HOME/before-observation.json" || { echo 'not ok - observation changed lifecycle or protected hold' >&2; exit 1; }
cmp "$GH_WRITES" "$AGENT_HOME/before-observation-writes" || { echo 'not ok - observation wrote GitHub labels' >&2; exit 1; }
[[ "$observed" == 'pending=1 issues=#5307 held=1' ]]
echo 'ok - observational closed evidence retains protected hold/state and reports pending reconciliation without GH writes'

state_merge 5308 '{"state":"concluded","hold":{"kind":"supervisor-inbox","reason":"still protected"}}'
observed="$(outcomes_reconcile_closed_states "$AGENT_HOME" \
  '[{"number":5308,"stateReason":"COMPLETED","closedAt":"2026-10-12T12:00:00Z","labels":[]}]' observe)"
[[ "$observed" == 'pending=1 issues=#5308 held=1' ]]
[[ "$(state_read 5308 | jq -r '.hold.reason')" == 'still protected' ]]
printf '{"state":null}\n' > "$STATE_DIR/5309.json"
if outcomes_reconcile_closed_states "$AGENT_HOME" \
  '[{"number":5309,"stateReason":"COMPLETED","closedAt":"2026-10-12T12:00:00Z","labels":[]}]' observe; then
  echo 'not ok - invalid local lifecycle metadata was treated as observed clean' >&2; exit 1
fi
echo 'ok - observation exposes terminal/hold contradiction and refuses unreadable lifecycle metadata'

state_merge 5305 '{"state":"ready-for-agent"}'
OUTCOMES_RECONCILE_DRY_RUN=1 outcomes_reconcile_closed_states "$AGENT_HOME" \
  '[{"number":5305,"stateReason":"COMPLETED","closedAt":"2026-10-12T12:00:00Z","labels":[{"name":"ready-for-agent"}]}]'
[[ "$(state_read 5305 | jq -r .state)" == ready-for-agent ]]
if grep -Fq 'issue edit 5305' "$GH_WRITES"; then
  echo 'unexpected match' >&2
  exit 1
fi
echo 'ok - closed-state reconciliation honors dry-run'

state_merge 5304 '{"state":"ready-for-agent"}'
if issue_transition 5304 awaiting-release merged-pr '.run.outcome = "merged"'; then
  echo 'not ok - awaiting-release accepted without merged PR identity' >&2
  exit 1
fi
[[ "$(state_read 5304 | jq -r .state)" == ready-for-agent ]]
if grep -Fq 'issue edit 5304' "$GH_WRITES"; then
  echo 'unexpected match' >&2
  exit 1
fi
echo 'ok - shared state writer rejects awaiting-release without PR identity'

# The audit helpers had no production caller: the tick sweep is what closes the gap.
state_merge 5320 '{"state":"ready-for-agent","scheduler_handoff":{"episode":"2026-11-05T10:19:20Z"}}'
state_merge 5321 '{"state":"ready-for-agent"}'
state_merge 5322 '{"state":"parked"}'
gh_q() {
  [[ "$*" == "issue list --repo $REPO --state closed --label ready-for-agent --limit 1000 --json number,state,stateReason,closedAt,labels" ]] || return 1
  printf '%s\n' '[
    {"number":5320,"state":"CLOSED","stateReason":"COMPLETED","closedAt":"2026-11-08T14:52:48Z","labels":[{"name":"ready-for-agent"}]},
    {"number":5321,"state":"CLOSED","stateReason":"NOT_PLANNED","closedAt":"2026-11-08T14:52:48Z","labels":[{"name":"ready-for-agent"}]},
    {"number":5322,"state":"CLOSED","stateReason":"COMPLETED","closedAt":"2026-11-08T14:52:48Z","labels":[{"name":"ready-for-agent"}]},
    {"number":5323,"state":"CLOSED","stateReason":"COMPLETED","closedAt":"2026-11-08T14:52:48Z","labels":[{"name":"ready-for-agent"}]}
  ]'
}
sweep_closed_ready_states
[[ "$(state_read 5320 | jq -r .state)" == concluded ]]
[[ "$(state_read 5321 | jq -r .state)" == wontfix ]]
[[ "$(state_read 5322 | jq -r .state)" == parked ]]
[[ ! -e "$(state_file 5323)" ]]
echo 'ok - tick sweep reconciles closed ready-for-agent state whatever its age and leaves other lifecycle states alone'
unset -f gh_q
