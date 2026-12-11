#!/usr/bin/env bash
# A requeue to repair with no red check and no open P0/P1 finding routes to CI admission (approved head) or review, never to repair.
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/no-finding-repair-route"
sup="$fixture/supervisor"
mkdir -p "$sup/autopi/alerts" "$fixture/repo"
jq '.auto_merge = false | .advisor = false | .precheck = false' \
  "$script_dir/config.template.json" > "$sup/autopi/config.json"
printf '%s\n' '{"units":[]}' > "$sup/autopi/units.json"
printf '%s\n' '{"workers":[]}' > "$sup/autopi/workers.json"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$sup" MAC_AUTOPILOT_RUNTIME_DIR="$sup/autopi"
export REQUIRED_PR_CHECKS_FILE="$fixture/required-pr-checks.json"
printf '%s\n' '{"required":[],"current_regression":"","legacy_regression":[]}' > "$REQUIRED_PR_CHECKS_FILE"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$script_dir/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
SCHED_LOCK_HELD=true

fail() { printf 'no-finding-repair-route.test.sh: %s\n' "$*" >&2; exit 1; }
field() { jq -r --arg id "$1" ".units[] | select(.id==\$id) | $2" "$UNITS"; }
head_now=1111111111111111111111111111111111111111
head_old=2222222222222222222222222222222222222222
ROWS='[]'
# Stubs for the census-backed lookups: the current head, mergeability and the check rows of the PR.
tick_pr_head() { printf '%s' "$head_now"; }
tick_pr_mergeable() { printf '%s' MERGEABLE; }
PR_STATE=OPEN
pr_view() { printf '%s' "$PR_STATE"; }
repair_check_rows() { printf '%s' "$ROWS"; }
pass_row='[{"name":"gate","bucket":"pass","link":""}]'
cancel_row='[{"name":"gate","bucket":"cancel","link":""}]'
red_row='[{"name":"gate","bucket":"fail","link":""}]'
p1_open='[{"id":"F1","severity":"P1","status":"open"}]'
p1_unverified='[{"id":"F2","severity":"P1","status":"unverified"}]'

# One unit per case; each case calls supervisor_requeue_unit (action requeue) once.
jq -n --arg now "$head_now" --arg old "$head_old" --argjson p1 "$p1_open" --argjson unverified "$p1_unverified" '{units:[
  {id:"pr-approved-cancel",pr:7,lane:"pr",branch:"agent/a",stage:"repair-pending",
    history:[{stage:"review-approve",result:$now},{stage:"repair-delivered"}]},
  {id:"pr-stale-approval",pr:8,lane:"pr",branch:"agent/b",stage:"repair-pending",
    history:[{stage:"review-approve",result:$old},{stage:"repair-delivered"}]},
  {id:"pr-no-review-green",pr:9,lane:"pr",branch:"agent/c",stage:"repair-pending",
    history:[{stage:"repair-delivered"}]},
  {id:"pr-red",pr:10,lane:"pr",branch:"agent/d",stage:"repair-pending",
    history:[{stage:"review-approve",result:$now},{stage:"repair-delivered"}]},
  {id:"pr-open-p1",pr:11,lane:"pr",branch:"agent/e",stage:"repair-pending",
    history:[{stage:"review-request-changes",result:$now}],
    reviewed_sha:$now,reviewed_pr_head:$now,
    review_findings:[{round:1,block:"ok",findings:$p1,all_findings:$p1}]},
  {id:"pr-unverified-p1",pr:21,lane:"pr",branch:"agent/o",stage:"repair-pending",
    history:[{stage:"review-request-changes",result:$now}],
    reviewed_sha:$now,reviewed_pr_head:$now,
    review_findings:[{round:1,block:"ok",findings:$unverified,all_findings:$unverified}]},
  {id:"pr-land-failed",pr:12,lane:"pr",branch:"agent/f",stage:"repair-pending",
    history:[{stage:"review-approve",result:$now},{stage:"land-failed",result:"push rejected"}]}
]}' > "$UNITS"
printf '%s\n' '{"workers":[]}' > "$WORKERS"

# 1. Cancelled checks, no open finding, approval on the current head: CI admission, not repair.
ROWS="$cancel_row"; supervisor_requeue_unit pr-approved-cancel requeue 'resume' null
[[ "$(field pr-approved-cancel .stage)" == ready-to-merge ]] \
  || fail "cancelled checks with no finding and the current head approved must go to CI admission, not repair (got: $(field pr-approved-cancel .stage))"
[[ "$(field pr-approved-cancel .approved_sha)" == "$head_now" ]] || fail 'CI admission must carry the approved head'
# The cancelled runs are rerun by the merge lane's ci_cancelled on ready-to-merge units: exactly one rerun call for this head.
reruns="$fixture/reruns"; : > "$reruns"
gh() { if [[ "$1 $2" == "run list" ]]; then printf '%s\n' '[{"databaseId":555,"conclusion":"cancelled"}]'; elif [[ "$1 $2" == "run rerun" ]]; then echo "$3" >> "$reruns"; fi; }
ci_cancelled pr-approved-cancel 7 "$head_now" gate
[[ "$(wc -l < "$reruns")" == 1 && "$(cat "$reruns")" == 555 ]] || fail "a cancelled ready-to-merge head must get exactly one rerun (got: $(cat "$reruns"))"
unset -f gh

# 2. Cancelled checks, approval only on an older head: the current head needs a review first.
ROWS="$cancel_row"; supervisor_requeue_unit pr-stale-approval requeue 'resume' null
[[ "$(field pr-stale-approval .stage)" == review-pending ]] \
  || fail "a stale approval must send the current head to review, not CI admission (got: $(field pr-stale-approval .stage))"

# 3. Green checks, no review at all: review.
ROWS="$pass_row"; supervisor_requeue_unit pr-no-review-green requeue 'resume' null
[[ "$(field pr-no-review-green .stage)" == review-pending ]] \
  || fail "green checks with no current review must go to review (got: $(field pr-no-review-green .stage))"

# 4. A red required check still goes to repair.
ROWS="$red_row"; supervisor_requeue_unit pr-red requeue 'fix the red gate' null
[[ "$(field pr-red .stage)" == repair-pending ]] \
  || fail "a red check must still go to repair (got: $(field pr-red .stage))"

# 5. An open P1 finding still goes to repair, even with cancelled checks.
ROWS="$cancel_row"; supervisor_requeue_unit pr-open-p1 requeue 'repair the finding' null
[[ "$(field pr-open-p1 .stage)" == repair-pending ]] \
  || fail "an open P1 finding must still go to repair (got: $(field pr-open-p1 .stage))"
ROWS="$cancel_row"; supervisor_requeue_unit pr-unverified-p1 requeue 'run the test-only finding through repair' null
[[ "$(field pr-unverified-p1 .stage)" == repair-pending ]] \
  || fail "an unverified P1 finding must still go to repair (got: $(field pr-unverified-p1 .stage))"

# 6. A land failure carries its own repair reason, so it stays in repair even with green checks and an approval.
ROWS="$pass_row"; supervisor_requeue_unit pr-land-failed requeue 'fix the land failure' null
[[ "$(field pr-land-failed .stage)" == repair-pending ]] \
  || fail "a land failure must stay in repair (got: $(field pr-land-failed .stage))"

fix_refusal_unit="$(jq -cn --arg head "$head_now" '{id:"pr-merge-refused-fix",pr:22,lane:"pr",stage:"repair-pending",repair_hint:"fix the merge refusal",review_report:"review-22.md",review_findings:[{round:1,block:"ok",findings:[],all_findings:[]}],history:[{stage:"review-approve",result:$head},{stage:"merge-refused",result:"class=fix"}]}')"
[[ -z "$(no_finding_repair_route "$fix_refusal_unit")" ]] \
  || fail 'a fix-class merge refusal rerouted from repair using its earlier same-head approval'
fix_refusal_retry_unit="$(jq -cn --arg head "$head_now" '{id:"pr-merge-refused-retry",pr:23,lane:"pr",stage:"repair-pending",repair_hint:"fix the merge refusal",review_report:"review-23.md",review_findings:[{round:1,block:"ok",findings:[],all_findings:[]}],history:[{stage:"review-approve",result:$head},{stage:"merge-refused",result:"class=fix"},{stage:"repair-no-push",result:("head " + $head + " unchanged after repair") }]}')"
[[ -z "$(no_finding_repair_route "$fix_refusal_retry_unit")" ]] \
  || fail 'a no-push retry after a fix-class merge refusal rerouted using the earlier same-head approval'

# 7. A handoff not yet integrated stays in repair: the repair worker integrates it first.
jq --arg now "$head_now" '.units += [{id:"pr-handoff",pr:13,lane:"pr",branch:"agent/h",stage:"repair-pending",
  handoff_start_ref:"agent/h",handoff_start_applied:false,
  history:[{stage:"review-approve",result:$now},{stage:"repair-delivered"}]}]' "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"
ROWS="$cancel_row"; supervisor_requeue_unit pr-handoff requeue 'integrate the handoff' null
[[ "$(field pr-handoff .stage)" == repair-pending ]] \
  || fail "an unintegrated handoff must stay in repair (got: $(field pr-handoff .stage))"

# 8. A review report with no findings record cannot prove nothing is open, so it stays in repair.
jq --arg now "$head_now" '.units += [{id:"pr-report-only",pr:14,lane:"pr",branch:"agent/i",stage:"repair-pending",
  review_report:"needs work",review_findings:[],
  history:[{stage:"review-request-changes",result:$now}]}]' "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"
ROWS="$cancel_row"; supervisor_requeue_unit pr-report-only requeue 'repair the report' null
[[ "$(field pr-report-only .stage)" == repair-pending ]] \
  || fail "a findingless review report must stay in repair (got: $(field pr-report-only .stage))"

# 8b. An approval of the open PR's current head goes to CI admission (the land stage), not to repair, even when an earlier
# rejected round left an open P1 record or the approval's review report has no findings record (#1077). No worker starts.
jq --arg now "$head_now" --arg old "$head_old" --argjson p1 "$p1_open" '.units += [
  {id:"pr-reapproved",pr:16,lane:"pr",branch:"agent/j",stage:"supervisor-review",review_report:"review-16.md",
    history:[{stage:"review-request-changes",result:$old},{stage:"repair-delivered"},{stage:"review-approve",result:$now},{stage:"supervisor-escalated"}],
    review_findings:[{round:1,block:"ok",findings:$p1,all_findings:$p1}]},
  {id:"pr-first-round-approve",pr:17,lane:"pr",branch:"agent/k",stage:"supervisor-review",review_report:"review-17.md",
    history:[{stage:"review-approve",result:$now},{stage:"supervisor-escalated"}]},
  {id:"pr-approved-head-moved",pr:18,lane:"pr",branch:"agent/l",stage:"supervisor-review",review_report:"review-18.md",
    history:[{stage:"review-request-changes",result:$old},{stage:"repair-delivered"},{stage:"review-approve",result:$old},{stage:"supervisor-escalated"}],
    review_findings:[{round:1,block:"ok",findings:$p1,all_findings:$p1}]},
  {id:"pr-approved-closed",pr:19,lane:"pr",branch:"agent/m",stage:"supervisor-review",review_report:"review-19.md",
    history:[{stage:"review-request-changes",result:$old},{stage:"repair-delivered"},{stage:"review-approve",result:$now},{stage:"supervisor-escalated"}],
    review_findings:[{round:1,block:"ok",findings:$p1,all_findings:$p1}]},
  {id:"pr-approved-head-gone",pr:20,lane:"pr",branch:"agent/n",stage:"supervisor-review",review_report:"review-20.md",
    history:[{stage:"review-request-changes",result:$old},{stage:"repair-delivered"},{stage:"review-approve",result:$now},{stage:"supervisor-escalated"}],
    review_findings:[{round:1,block:"ok",findings:$p1,all_findings:$p1}]}
]' "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"
ROWS="$pass_row"
for id in pr-reapproved pr-first-round-approve; do
  supervisor_requeue_unit "$id" requeue 'just re-land the approved head' null
  [[ "$(field "$id" .stage)" == ready-to-merge ]] || fail "$id: an approved current head must go to the land stage, not repair (got: $(field "$id" .stage))"
  [[ "$(field "$id" .approved_sha)" == "$head_now" && "$(field "$id" '.repair_hint // "none"')" == none ]] || fail "$id: the land stage must carry the approved head and no repair hint"
done
[[ "$(jq '.workers | length' "$WORKERS")" == 0 ]] || fail 're-landing an approved head launched a worker'
# Approved head differs from the PR head: today's repair route.
supervisor_requeue_unit pr-approved-head-moved requeue 'fix it' null
[[ "$(field pr-approved-head-moved .stage)" == repair-pending ]] || fail "an approval of an older head must keep the repair route (got: $(field pr-approved-head-moved .stage))"
# PR not open: today's repair route.
PR_STATE=CLOSED supervisor_requeue_unit pr-approved-closed requeue 'fix it' null
[[ "$(field pr-approved-closed .stage)" == repair-pending ]] || fail "an approval on a PR that is not open must keep the repair route (got: $(field pr-approved-closed .stage))"
# Approved head gone from GitHub (head lookup fails): today's repair route.
tick_pr_head_ok="$(declare -f tick_pr_head)"; tick_pr_head() { return 1; }
supervisor_requeue_unit pr-approved-head-gone requeue 'fix it' null
eval "$tick_pr_head_ok"
[[ "$(field pr-approved-head-gone .stage)" == repair-pending ]] || fail "an approved head that no longer resolves must keep the repair route (got: $(field pr-approved-head-gone .stage))"

# 9. Dispatch consults the route only after the room gate admits a repair.
dispatch_trace="$fixture/dispatch-route-order"
dispatch_unit='{"units":[{"id":"dispatch-no-finding","pr":15,"lane":"pr","branch":"agent/dispatch-route","stage":"repair-pending","review_report":"review-15.md","review_findings":[{"round":1,"block":"ok","findings":[],"all_findings":[]}],"history":[{"stage":"review-request-changes","result":"2222222222222222222222222222222222222222"}]}]}'
footprint_waiters_revalidate() { :; }
dispatch_live_prime() { :; }
tick_prs_changed() { :; }
tick_prs_prime() { :; }
dispatch_capacity_free() { return 0; }
dispatch_why_load() { :; }
advisor_harvest() { :; }
dispatch_order() { printf '%s\n' "$dispatch_unit" | jq -c '.units[]'; }
paused_midrun() { return 1; }
unit_blocked_run_dep() { return 1; }
token_spend_gate() { return 0; }
ticket_budget_reason() { return 0; }
loop_rounds() { printf '0\n'; }
subject_of() { printf 'fixture repair'; }
dispatch_why() { :; }
pick() { return 1; }
ROOM_ADMISSION=1
room_for() { printf 'room\n' >> "$dispatch_trace"; return "$ROOM_ADMISSION"; }
tick_pr_mergeable() { printf 'lookup\n' >> "$dispatch_trace"; printf '%s' MERGEABLE; }
tick_pr_head() { printf '%s' "$head_now"; }
repair_check_rows() { printf '%s' "$cancel_row"; }

printf '%s\n' "$dispatch_unit" > "$UNITS"
: > "$dispatch_trace"
dispatch_pending false
[[ "$(cat "$dispatch_trace")" == room ]] \
  || fail "a room-blocked repair looked up its reroute before admission (trace: $(tr '\n' ';' < "$dispatch_trace"))"
[[ "$(field dispatch-no-finding .stage)" == repair-pending ]] \
  || fail "a room-blocked repair changed stage before a slot was available"

ROOM_ADMISSION=0
printf '%s\n' "$dispatch_unit" > "$UNITS"
: > "$dispatch_trace"
dispatch_pending false
[[ "$(cat "$dispatch_trace")" == $'room\nlookup' ]] \
  || fail "an admitted repair did not check room before its reroute lookup (trace: $(tr '\n' ';' < "$dispatch_trace"))"
[[ "$(field dispatch-no-finding .stage)" == review-pending ]] \
  || fail "an admitted findingless repair did not reroute to review (got: $(field dispatch-no-finding .stage))"

echo 'no-finding-repair-route.test.sh: ok'
