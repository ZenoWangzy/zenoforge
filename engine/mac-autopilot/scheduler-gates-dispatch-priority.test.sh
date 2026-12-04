#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
HAND_PRIORITY_STATE="$(mktemp)"; jq '. + {"reporter_label":"reporter:example","teammate_pr_authors":["teammate-a","teammate-b"]}' "$(dirname -- "${BASH_SOURCE[0]}")/../state/hand-priority.json" > "$HAND_PRIORITY_STATE"; export HAND_PRIORITY_STATE

ENGINE_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
source "$ENGINE_ROOT/engine/mac-autopilot/scheduler.d/stop-loss.sh"
source "$ENGINE_ROOT/engine/mac-autopilot/scheduler.d/core.sh"

UNITS="$test_env_root/units.json"
REPO=test/repo
CFG='{"intake_priority":{"teammate_pr_authors":["other"],"reporter_label":"other"}}'
STARTED_WIP_STAGES='[]'
DISPATCH_PRIORITY_ORDER='["hotfix","opt","normal"]'
DISPATCH_FIRST_ISSUES='[]'

(
  legacy_root="$test_env_root/legacy-policy"
  mkdir -p "$legacy_root/engine/state"
  cp "$ENGINE_ROOT/engine/intake-priority-policy.jq" "$legacy_root/engine/"
  printf '{}\n' > "$legacy_root/engine/state/hand-priority.json"
  UNITS="$test_env_root/legacy-units.json" ENGINE_ROOT="$legacy_root" HAND_PRIORITY_STATE="$legacy_root/engine/state/hand-priority.json"
  printf '%s\n' '{"units":[{"id":"a","stage":"repair-pending"},{"id":"b","stage":"review-pending","critical":true},{"id":"c","stage":"review-pending","hotpatch":true,"critical":true},{"id":"d","stage":"implement-pending","main_red":true}]}' > "$UNITS"
  actual="$(dispatch_order | jq -sr '[.[].id] | join(" ")')"
  [[ "$actual" == 'd c b a' ]] || { echo "unconfigured policy changed legacy order: $actual"; exit 1; }
  printf '%s\n' '{"units":[{"id":"a","stage":"implement-pending","labels":["hotfix"]},{"id":"b","stage":"implement-pending"},{"id":"c","stage":"implement-pending"}]}' > "$UNITS"
  actual="$(dispatch_order false 2 c | jq -sr '[.[].id] | join(" ")')"
  [[ "$actual" == 'c a' ]] || { echo "unconfigured policy changed legacy cursor order: $actual"; exit 1; }
  [[ -z "$(dispatch_priority_ids "$(dispatch_order)")" ]] || { echo 'unconfigured policy marked legacy rows urgent'; exit 1; }
)

jq -n '{units:[
  {id:"issue-1",issue:1,stage:"implement-pending",created_at:"2026-11-01T00:00:00Z",labels:["priority:normal"]},
  {id:"issue-2",issue:2,stage:"implement-pending",created_at:"2026-11-02T00:00:00Z",labels:["reporter:example"]},
  {id:"pr-1",pr:1,stage:"review-pending",author:{login:"teammate-a"}},
  {id:"issue-3",issue:3,stage:"implement-pending",labels:["hotfix"]},
  {id:"issue-4",issue:4,stage:"implement-pending",labels:["bug","priority:top"]},
  {id:"issue-5",issue:5,stage:"repair-pending",hotpatch:true}
]}' > "$UNITS"
expected='issue-5,issue-3,pr-1,issue-2,issue-4,issue-1'
actual="$(dispatch_order | jq -sr '[.[].id] | join(",")')"
printf 'expected: %s\nactual:   %s\n' "$expected" "$actual"
[[ "$actual" == "$expected" ]]
[[ "$(dispatch_priority_ids "$(dispatch_order)" | paste -sd, -)" == 'issue-5,issue-3,pr-1,issue-2' ]] || { echo 'batch priority omitted or included a unit'; exit 1; }
actual="$(dispatch_order false 3 issue-1 | jq -sr '[.[].id] | join(",")')"
[[ "$actual" == 'issue-5,issue-3,pr-1,issue-2,issue-1,issue-4' ]] || { echo "cursor bypassed priority or starved ordinary work: $actual"; exit 1; }
source "$ENGINE_ROOT/engine/mac-autopilot/scheduler.d/dispatch-queue.sh"
(
  UNITS="$test_env_root/migrated-priority-units.json"
  printf '%s\n' '{"units":[{"id":"issue-8801","lane":"pr","stage":"implement-pending"},{"id":"issue-8802","lane":"pr","legacy_direct_main":true,"stage":"implement-pending"}]}' > "$UNITS"
  actual="$(dispatch_order | jq -sr '[.[].id] | join(",")')"
  [[ "$actual" == 'issue-8802,issue-8801' ]] || { echo "migration dropped a legacy waiter's dispatch priority: $actual"; exit 1; }
  DISPATCH_PRIORITY_ORDER='["normal","opt","hotfix"]'
  [[ "$(dispatch_order | jq -sr '[.[].id] | join(",")')" == 'issue-8801,issue-8802' ]] || { echo 'migrated priority ignored the configured order'; exit 1; }
  DISPATCH_PRIORITY_ORDER='["hotfix","opt","normal"]'
  jq '.units[1].pr=8802' "$UNITS" > "$UNITS.next" && mv "$UNITS.next" "$UNITS"
  actual="$(dispatch_order | jq -sr '[.[].id] | join(",")')"
  [[ "$actual" == 'issue-8801,issue-8802' ]] || { echo "legacy priority persisted after PR publication: $actual"; exit 1; }
)
(
  ENGINE_ROOT="$test_env_root/legacy-policy" HAND_PRIORITY_STATE="$test_env_root/legacy-policy/engine/state/hand-priority.json"
  DISPATCH_CAP_TRIED=([a]=true)
  actual="$(dispatch_cap_tried_order $'{"id":"a","labels":["hotfix"]}\n{"id":"b"}' | jq -sr '[.[].id] | join(" ")')"
  [[ "$actual" == 'b a' ]] || { echo "unconfigured policy changed legacy retry order: $actual"; exit 1; }
)
DISPATCH_CAP_TRIED=([issue-2]=true [issue-4]=true)
actual="$(dispatch_cap_tried_order "$(dispatch_order)" | jq -sr '[.[].id] | join(",")')"
[[ "$actual" == 'issue-5,issue-3,pr-1,issue-2,issue-1,issue-4' ]] || { echo "refill did not advance past a failed candidate: $actual"; exit 1; }
printf '%s\n' '{"units":[{"id":"issue-1","issue":1,"stage":"implement-pending","labels":[]},{"id":"issue-2","issue":2,"stage":"implement-pending","labels":[]}]}' > "$UNITS"
DISPATCH_ISSUE_STATES='{"2":{"state":"OPEN","labels":["reporter:example"]}}'
actual="$(dispatch_order | jq -sr '[.[].id] | join(",")')"
[[ "$actual" == 'issue-2,issue-1' ]] || { echo "new issue label was ignored: $actual"; exit 1; }
[[ "$(dispatch_order | jq -c 'select(.id == "issue-2")')" == "$(jq -c '.units[] | select(.id == "issue-2")' "$UNITS")" ]] || { echo 'priority ordering altered the checkpoint row'; exit 1; }
printf '%s\n' '{"units":[{"id":"issue-1","issue":1,"stage":"implement-pending","labels":[]},{"id":"issue-2","issue":2,"stage":"implement-pending","labels":["reporter:example"]}]}' > "$UNITS"
DISPATCH_ISSUE_STATES='{"2":{"state":"OPEN","labels":[]}}'
actual="$(dispatch_order | jq -sr '[.[].id] | join(",")')"
[[ "$actual" == 'issue-1,issue-2' ]] || { echo "removed issue label remained active: $actual"; exit 1; }
unset DISPATCH_ISSUE_STATES
printf '%s\n' '{"units":[{"id":"pr-7","pr":7,"stage":"review-pending","author":{"login":"teammate-a","pr":1}},{"id":"issue-2","issue":2,"stage":"implement-pending","labels":["reporter:example"]}]}' > "$UNITS"
actual="$(dispatch_order | jq -sr '[.[].id] | join(",")')"
[[ "$actual" == 'issue-2,pr-7' ]] || { echo "replaced PR inherited its predecessor's author: $actual"; exit 1; }
TICK_PRS='[{"number":7,"author":{"login":"teammate-a"}}]'
actual="$(dispatch_order | jq -sr '[.[].id] | join(",")')"
[[ "$actual" == 'pr-7,issue-2' ]] || { echo "current PR census did not rank an existing teammate PR: $actual"; exit 1; }
printf '%s\n' '{"units":[{"id":"pr-7","pr":7,"stage":"review-pending"},{"id":"issue-2","issue":2,"stage":"implement-pending","labels":["reporter:example"]}]}' > "$UNITS"
TICK_PRS=''
tick_prs_prime() { TICK_PRS='[{"number":7,"author":{"login":"teammate-a"}}]'; }
dispatch_pr_snapshot dispatch_pending
actual="$(dispatch_order | jq -sr '[.[].id] | join(",")')"
[[ "$actual" == 'pr-7,issue-2' ]] || { echo "refill sorted before reading the PR author: $actual"; exit 1; }
printf '%s\n' '{"units":[{"id":"pr-7","pr":7,"stage":"review-pending"},{"id":"issue-3","issue":3,"stage":"implement-pending","labels":["hotfix"]},{"id":"main-red","main_red":true,"stage":"implement-pending"},{"id":"issue-2","issue":2,"stage":"implement-pending","labels":["reporter:example"]}]}' > "$UNITS"
TICK_PRS=''
tick_prs_prime() { :; }
local_refill_prs_primed=false
dispatch_pr_snapshot dispatch_pending
actual="$(dispatch_order | jq -sr '[.[].id] | join(",")')"
[[ "$actual" == 'issue-3,issue-2,main-red,pr-7' ]] || { echo "unavailable PR census blocked dispatch: $actual"; exit 1; }
[[ "$local_refill_prs_primed" == false ]] || { echo 'failed PR census suppressed the refill retry'; exit 1; }
tick_prs_prime() { TICK_PRS='[]'; }
dispatch_pr_snapshot dispatch_pending
[[ "$local_refill_prs_primed" == true ]] || { echo 'successful PR census was not shared with the refill'; exit 1; }
unset local_refill_prs_primed
printf '%s\n' '{"units":[{"id":"pr-7","pr":7,"stage":"review-pending","supervisor_owned":true},{"id":"issue-2","issue":2,"stage":"implement-pending","labels":["reporter:example"]}]}' > "$UNITS"
TICK_PRS=''
dispatch_pr_snapshot dispatch_pending
[[ "$(dispatch_order | jq -sr '.[0].id')" == issue-2 ]] || { echo 'supervisor-owned PR held unrelated issue dispatch'; exit 1; }
printf '%s\n' '{"units":[{"id":"pr-7","pr":7,"stage":"review-pending","self_check_pid":123},{"id":"issue-2","issue":2,"stage":"implement-pending","labels":["reporter:example"]}]}' > "$UNITS"
TICK_PRS=''
dispatch_pr_snapshot dispatch_pending
[[ "$(dispatch_order | jq -sr '.[0].id')" == issue-2 ]] || { echo 'self-checking PR held unrelated issue dispatch'; exit 1; }
printf '%s\n' '{"units":[{"id":"pr-7","pr":7,"stage":"review-pending","hold_handoff_waiting":true},{"id":"issue-2","issue":2,"stage":"implement-pending","labels":["reporter:example"]}]}' > "$UNITS"
tick_prs_prime() { TICK_PRS='[{"number":7,"author":{"login":"teammate-a"}}]'; }
TICK_PRS=''
dispatch_pr_snapshot dispatch_pending
[[ "$(dispatch_order | jq -sr '[.[].id] | join(",")')" == 'pr-7,issue-2' ]] || { echo 'stale handoff hid teammate PR priority'; exit 1; }

source "$ENGINE_ROOT/engine/mac-autopilot/scheduler.d/tick-census.sh"
source "$ENGINE_ROOT/engine/mac-autopilot/scheduler.d/health-release.sh"
gh_tick_cache_get() {
  printf '%s\n' '[{"number":1,"head":{"sha":"abc","ref":"feature"},"base":{"ref":"main"},"user":{"login":"teammate-a"},"draft":false,"title":"teammate","labels":[]}]'
}
A="$test_env_root/census"; mkdir -p "$A"
printf '%s\n%s\n' "$(date +%s)" '[{"number":1}]' > "$A/.tick-prs-census.json"
[[ "$(tick_prs_read | jq -r '.[0].author.login // ""')" == teammate-a ]] || { echo 'old census cache lost author'; exit 1; }
TICK_PRS="$(tick_prs_rest_snapshot)"
[[ "$(jq -r '.[0].author.login // ""' <<<"$TICK_PRS")" == teammate-a ]] || { echo 'PR census lost author'; exit 1; }

tick_prs_prime() { :; }
tick_prs() { printf '%s' "$TICK_PRS"; }
tick_pr_body() { TICK_PR_BODY[$1]=''; }
scheduler_lock_yield_between_units() { :; }
scheduler_jq_arg_file() { local file; file="$(mktemp "$test_env_root/body.XXXXXX")"; printf '%s' "$1" > "$file"; printf '%s' "$file"; }
units_history_doc() { cat "$UNITS"; }
write_state() { local content; content="$(cat)"; printf '%s\n' "$content" > "$1"; }
is_hotfix_pr() { return 1; }
has_critical_label() { return 1; }
ensure_lane() { printf '%s\n' "$1" >> "$test_env_root/lanes"; printf 'pr\n'; }
room_for() { return 1; }
dispatch_capacity_free() { return 0; }
say() { :; }
orphan_issue_states() { if [[ -n "${ISSUE_LABEL_STATES:-}" ]]; then printf '%s\n' "$ISSUE_LABEL_STATES"; else printf '{}\n'; fi; }
dispatch_issue_collect() { DISPATCH_ISSUE_STATES="$(orphan_issue_states "$@")"; }
CFG='{"auto_dispatch_new_prs":true,"intake_priority":{"teammate_pr_authors":["other"],"reporter_label":"other"}}'
FOCUS_MODE=all
printf '%s\n' '{"units":[{"id":"issue-1","issue":1,"stage":"implement-pending","labels":[]},{"id":"issue-2","issue":2,"stage":"implement-pending","labels":["reporter:example"]}]}' > "$UNITS"
register_new_prs
[[ "$(jq -r '.units[] | select(.id == "pr-1") | .author.login // ""' "$UNITS")" == teammate-a ]] || { echo 'PR intake lost author'; exit 1; }
[[ "$(cat "$test_env_root/lanes")" == pr-1 ]] || { echo 'teammate PR did not go before the labeled issue'; exit 1; }

handoff_wait_stale() { return 1; }
printf '%s\n' '{"units":[{"id":"supervisor-hotpatch","stage":"repair-pending","hotpatch":true,"supervisor_owned":true}]}' > "$UNITS"
: > "$test_env_root/lanes"
register_new_prs
[[ "$(cat "$test_env_root/lanes")" == pr-1 ]] || { echo 'supervisor-owned hotpatch blocked runnable teammate PR'; exit 1; }
printf '%s\n' '{"units":[{"id":"held-hotpatch","pr":5,"stage":"repair-pending","hotpatch":true,"hold_handoff_waiting":true,"hold_handoff_lookup_pending":true}]}' > "$UNITS"
: > "$test_env_root/lanes"
register_new_prs
[[ "$(cat "$test_env_root/lanes")" == pr-1 ]] || { echo 'held real PR hotpatch blocked runnable teammate PR'; exit 1; }
printf '%s\n' '{"units":[{"id":"runnable-hotpatch","stage":"repair-pending","hotpatch":true,"advisor_pid":""}]}' > "$UNITS"
: > "$test_env_root/lanes"
register_new_prs
[[ ! -s "$test_env_root/lanes" ]] || { echo 'empty advisor pid hid runnable hotpatch'; exit 1; }


TICK_PRS="$(jq -c '.[0].number=7 | .[0].author.login="teammate-b" | .[0].body=("x" * 70000)' <<<"$TICK_PRS")"
printf '%s\n' '{"units":[{"id":"pr-7","pr":7,"stage":"review-pending"}]}' > "$UNITS"
register_new_prs
[[ "$(jq -r '.units[0].author.login // ""' "$UNITS")" == teammate-b ]] || { echo 'existing PR lost author'; exit 1; }

TICK_PRS="$(jq -c '.[0].number=8 | .[0].author.login="other" | del(.[0].body)' <<<"$TICK_PRS")"
ISSUE_LABEL_STATES='{"2":{"state":"OPEN","labels":["reporter:example"]}}'
printf '%s\n' '{"units":[{"id":"issue-2","issue":2,"stage":"implement-pending","labels":[]}]}' > "$UNITS"
: > "$test_env_root/lanes"
register_new_prs
[[ ! -s "$test_env_root/lanes" ]] || { echo 'new ordinary PR bypassed a higher priority issue'; exit 1; }
CFG='{"auto_dispatch_new_prs":true}'
TICK_PRS='[{"number":9,"headRefOid":"abc","headRefName":"feature","isDraft":false,"title":"ordinary","labels":[],"author":{"login":"other"}}]'
printf '%s\n' '{"units":[{"id":"issue-2","issue":2,"stage":"implement-pending","labels":[]}]}' > "$UNITS"
: > "$test_env_root/lanes"
priority_engine_root="$ENGINE_ROOT"
priority_state="$HAND_PRIORITY_STATE"
unconfigured_root="$test_env_root/unconfigured-policy"
mkdir -p "$unconfigured_root/engine/state"
cp "$ENGINE_ROOT/engine/intake-priority-policy.jq" "$unconfigured_root/engine/"
printf '{}\n' > "$unconfigured_root/engine/state/hand-priority.json"
ENGINE_ROOT="$unconfigured_root"
HAND_PRIORITY_STATE="$unconfigured_root/engine/state/hand-priority.json"; export HAND_PRIORITY_STATE
register_new_prs
[[ "$(cat "$test_env_root/lanes")" == pr-9 ]] || { echo 'unconfigured immediate PR dispatch waited for older pending work'; exit 1; }
ENGINE_ROOT="$priority_engine_root"
HAND_PRIORITY_STATE="$priority_state"; export HAND_PRIORITY_STATE
CFG='{"auto_dispatch_new_prs":true,"intake_priority":{"teammate_pr_authors":["other"],"reporter_label":"other"}}'
unset ISSUE_LABEL_STATES
printf '%s\n' '{"units":[{"id":"issue-2","issue":2,"stage":"implement-pending","labels":[]}]}' > "$UNITS"
dispatch_capacity_free() { return 1; }
: > "$test_env_root/lanes"
register_new_prs
[[ ! -s "$test_env_root/lanes" ]] || { echo 'new PR bypassed label refresh after capacity filled'; exit 1; }
dispatch_capacity_free() { return 0; }

TICK_PRS="$(jq -c '.[0].labels=[{"name":"incident"}]' <<<"$TICK_PRS")"
printf '%s\n' '{"units":[]}' > "$UNITS"
register_new_prs
[[ "$(jq -r '.units[0].labels[0] // ""' "$UNITS")" == incident ]] || { echo 'PR intake lost incident labels'; exit 1; }

TICK_PRS="$(jq -cn '[range(2;22) | {number:.,headRefOid:"abc",headRefName:"feature",isDraft:false,title:"ordinary",labels:[],author:{login:"other"}}] + [{number:1,headRefOid:"abc",headRefName:"feature",isDraft:false,title:"teammate",labels:[],author:{login:"teammate-a"}}]')"
printf '%s\n' '{"units":[]}' > "$UNITS"
MAX_PENDING_REVIEWS=1 register_new_prs
[[ "$(jq -r '.units[0].id // ""' "$UNITS")" == pr-1 ]] || { echo 'older teammate PR was excluded by the intake limit'; exit 1; }
TICK_PRS="$(jq -cn '[range(1;17) | {number:.,headRefOid:"abc",headRefName:"feature",isDraft:(. > 8),title:"teammate",labels:[],author:{login:"teammate-a"}}] + [{number:99,headRefOid:"abc",headRefName:"other",isDraft:false,title:"ordinary",labels:[],author:{login:"other"}}]')"
jq -n '{units:[range(1;9) | {id:("pr-" + tostring),pr:.,stage:"review-pending"}]}' > "$UNITS"
MAX_PENDING_REVIEWS=1 register_new_prs
[[ "$(jq -r '[.units[].id] | index("pr-99") != null' "$UNITS")" == true ]] || { echo 'known and draft teammate PRs exhausted the intake window'; exit 1; }
TICK_PRS="$(jq -cn '[range(2;22) | {number:.,headRefOid:"abc",headRefName:"hotfix/fixture",isDraft:false,title:"hotfix",labels:(if . > 11 then [{name:"hotfix"}] else [] end),author:{login:"other"}}] + [{number:1,headRefOid:"abc",headRefName:"feature",isDraft:false,title:"teammate",labels:[],author:{login:"teammate-a"}}]')"
CFG="$(jq '.hotfix_lane.branch_prefixes=["hotfix/"]' <<<"$CFG")"
is_hotfix_pr() { jqf -e 'any(.labels[]?; .name == "hotfix") or (.headRefName | startswith("hotfix/"))' <<<"$1" >/dev/null; }
hotfix_lane_label() { printf hotfix; }
tick_prs_changed() { :; }
label_calls=0
gh() { [[ "$1 $2" == 'pr edit' ]] || return 1; label_calls=$((label_calls + 1)); }
body_reads=0
tick_pr_body() { body_reads=$((body_reads + 1)); TICK_PR_BODY[$1]=''; }
printf '%s\n' '{"units":[]}' > "$UNITS"
MAX_PENDING_REVIEWS=1 register_new_prs
[[ "$(jq -r '.units[0].id // ""' "$UNITS")" == pr-1 && "$body_reads" == 1 && "$label_calls" == 10 ]] || { echo "hotfix intake failed: unit=$(jq -r '.units[0].id // ""' "$UNITS") body_reads=$body_reads label_calls=$label_calls"; exit 1; }
SCHEDULER_SCOPE_LIB_DIR="$ENGINE_ROOT/engine/lib.d"
scheduler_jq_arg_file_fixture="$(declare -f scheduler_jq_arg_file)"
source "$ENGINE_ROOT/engine/mac-autopilot/scheduler.d/lib-bridge.sh"
eval "$scheduler_jq_arg_file_fixture"
source "$ENGINE_ROOT/engine/mac-autopilot/scheduler.d/dispatch.sh"
dispatch_teammate_pr_collect() { DISPATCH_TEAMMATE_PR_CENSUS='[]'; }
(
  TICK_DISPATCH_PENDING_ACTIVE=true
  dispatch_skip() { :; }
  dispatch_why_reason() { :; }
  unit='{"issue":2}'
  DISPATCH_TEAMMATE_CLAIMS=''
  dispatch_teammate_claim_allows_start issue-2 "$unit" || { echo 'empty claim snapshot held an unclaimed issue'; exit 1; }
  DISPATCH_TEAMMATE_CLAIMS=unknown
  if dispatch_teammate_claim_allows_start issue-2 "$unit"; then echo 'unavailable claim snapshot allowed a new issue'; exit 1; fi
  DISPATCH_TEAMMATE_CLAIMS=2
  if dispatch_teammate_claim_allows_start issue-2 "$unit"; then echo 'claimed issue was allowed to start'; exit 1; fi
)
source "$ENGINE_ROOT/engine/mac-autopilot/scheduler.d/lock-free-calls.sh"
release_scheduler_lock() { SCHED_LOCK_HELD=false; }
reacquire_scheduler_lock_timed() { SCHED_LOCK_HELD=true; }
phase_mark() { :; }
orphan_issue_states() { [[ "$SCHED_LOCK_HELD" == false && "$AUTOPI_GH_TIMEOUT_SECONDS" == 20 ]] || return 1; printf '%s\n' '{"2":{"number":2,"state":"OPEN","assignees":[],"labels":["reporter:example"]}}'; }
printf '%s\n' '{"units":[{"id":"issue-2","issue":2,"stage":"implement-pending","labels":[]}]}' > "$UNITS"
SCHED_LOCK_HELD=true; DISPATCH_ISSUE_STATES='{}'; SCHEDULER_LOCK_YIELDED=false
dispatch_issue_snapshot dispatch_pending
[[ "$SCHED_LOCK_HELD" == true && "$SCHEDULER_LOCK_YIELDED" == true && "$(jq -r '.["2"].labels[0] // ""' <<<"$DISPATCH_ISSUE_STATES")" == reporter:example ]] \
  || { echo 'issue snapshot held the ledger lock or missed the timeout'; exit 1; }
(
  UNITS="$test_env_root/refill-units.json"; local_refill=true; SCHED_LOCK_HELD=false; TICK_PRS=''; unset DISPATCH_PR_CENSUS
  printf '%s\n' '{"units":[{"id":"issue-1","issue":1,"stage":"implement-pending","labels":[]},{"id":"issue-2","issue":2,"stage":"implement-pending","labels":[]}]}' > "$UNITS"
  units_update() { local next="$UNITS.next"; jq "$@" "$UNITS" > "$next" && mv "$next" "$UNITS"; }
  orphan_issue_states() { printf '%s\n' '{"1":{"number":1,"state":"OPEN","assignees":[],"labels":[]},"2":{"number":2,"state":"OPEN","assignees":[],"labels":["reporter:example"]}}'; }
  dispatch_issue_snapshot dispatch_pending
  [[ "$(dispatch_order | jq -sr '.[0].id')" == issue-2 ]] || { echo 'refill missed newly added reporter label'; exit 1; }
  jq -e '.units[] | select(.id == "issue-2") | .labels | index("reporter:example") != null' "$UNITS" >/dev/null || { echo 'refill did not persist added reporter label'; exit 1; }
  orphan_issue_states() { printf '%s\n' '{"1":{"number":1,"state":"OPEN","assignees":[],"labels":[]},"2":{"number":2,"state":"OPEN","assignees":[],"labels":[]}}'; }
  dispatch_issue_snapshot dispatch_pending
  [[ "$(dispatch_order | jq -sr '.[0].id')" == issue-1 ]] || { echo 'refill kept removed reporter label'; exit 1; }
  jq -e '.units[] | select(.id == "issue-2") | .labels | index("reporter:example") == null' "$UNITS" >/dev/null || { echo 'refill did not persist removed reporter label'; exit 1; }
)
(
  unconfigured_root="$test_env_root/unconfigured-policy"
  mkdir -p "$unconfigured_root/engine/state"
  printf '{}\n' > "$unconfigured_root/engine/state/hand-priority.json"
  ENGINE_ROOT="$unconfigured_root"; HAND_PRIORITY_STATE="$unconfigured_root/engine/state/hand-priority.json"; export HAND_PRIORITY_STATE
  UNITS="$test_env_root/unconfigured-units.json"
  CFG='{"intake_priority":{"reporter_label":"reporter:example"}}'; SCHED_LOCK_HELD=false
  printf '%s\n' '{"units":[{"id":"issue-1","issue":1,"stage":"implement-pending","labels":[]}]}' > "$UNITS"
  orphan_issue_states() { : > "$test_env_root/unconfigured-lookup"; printf '%s\n' '{"1":{"number":1,"state":"OPEN","assignees":[],"labels":[]}}'; }
  dispatch_issue_snapshot dispatch_pending
  [[ -e "$test_env_root/unconfigured-lookup" ]] || { echo 'teammate claim census skipped without reporter-label priority'; exit 1; }
)

TICK_PRS='[{"number":1,"headRefOid":"abc","headRefName":"feature","isDraft":false,"title":"teammate","labels":[],"author":{"login":"teammate-a"}}]'
reacquire_scheduler_lock_timed() { jq '.units |= map(if .id == "pr-1" then .supervisor_owned=true else . end)' "$UNITS" > "$test_env_root/units-next"; mv "$test_env_root/units-next" "$UNITS"; SCHED_LOCK_HELD=true; }
SCHEDULER_LOCK_YIELDED=false; : > "$test_env_root/lanes"
register_new_prs
[[ "$(jq -r '.units[] | select(.id == "pr-1") | .supervisor_owned' "$UNITS")" == true && ! -s "$test_env_root/lanes" ]] \
  || { echo 'PR made supervisor-owned during the snapshot was dispatched'; exit 1; }
SCHED_LOCK="$test_env_root/inherited-lock"; mkdir -p "$SCHED_LOCK"; printf '%s\n' "$BASHPID" > "$SCHED_LOCK/pid"
printf '%s\n' '{"units":[{"id":"issue-2","issue":2,"stage":"implement-pending"},{"id":"pr-7","pr":7,"stage":"review-pending"}]}' > "$UNITS"
(
  TICK_PRS=''; DISPATCH_ISSUE_STATES='{}'
  dispatch_issue_snapshot dispatch_pending
  dispatch_pr_snapshot dispatch_pending
  [[ -z "$TICK_PRS" && "$DISPATCH_ISSUE_STATES" == '{}' ]]
) || { echo 'subshell tried to reacquire its parent scheduler lock'; exit 1; }
echo 'dispatch priority regression passed'
