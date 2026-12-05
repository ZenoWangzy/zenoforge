#!/usr/bin/env bash
# 2026-11-03 incident: four ready-to-merge hotpatch units (PR#4921/#4938/#4940/#4942 shaped) sat on
# draft PRs with no agent/ci-gated label while 5 PR runners idled. gated_ready returned silently for
# branches outside the gated-label census, and the hotpatch exclusion in the WIP loop meant no other
# path could ever ready them. This suite replays that population end to end through ci_admission.
#
# --plant-old mode (arg 1 = --plant-old) restores the original gated_ready verbatim and expects the
# replay to leave the drafts un-readied (exit 1 with evidence): the planted copy of the real past
# bad code. Without the argument the fixed code must ready every draft in the same pass (exit 0).
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/../.." && pwd -P)"

fixture="$test_env_root/ci-admission-draft-starve"
supervisor="$fixture/supervisor"
mkdir -p "$supervisor/autopi/alerts" "$fixture/repo"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$supervisor" \
  MAC_AUTOPILOT_RUNTIME_DIR="$supervisor/autopi" REQUIRED_PR_CHECKS_FILE="$fixture/required-pr-checks.json"
printf '%s\n' '{"required":[],"current_regression":"","legacy_regression":[]}' > "$REQUIRED_PR_CHECKS_FILE"
jq '.precheck = false | .hotfix_lane = {"label":"hotfix","branch_prefixes":[]}' \
  "$engine_dir/mac-autopilot/config.template.json" > "$supervisor/autopi/config.json"
echo '{"units":[]}' > "$supervisor/autopi/units.json"
echo '{"workers":[]}' > "$supervisor/autopi/workers.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

head1="$(printf '%040x' 4921)"; head2="$(printf '%040x' 4938)"
head3="$(printf '%040x' 4940)"; head4="$(printf '%040x' 4942)"

# The live census shape: four open draft PRs on hotfix/* branches with NO labels (so gated_load
# indexes none of them) and a labeled agent PR that is already ready (census is non-empty, loaded).
starve_census() {
  command jq -cn --arg h1 "$head1" --arg h2 "$head2" --arg h3 "$head3" --arg h4 "$head4" '[
    {number:4921, headRefName:"hotfix/ontology-inventory-perf", headRefOid:$h1, isDraft:true,  labels:[], body:"", baseRefName:"main"},
    {number:4938, headRefName:"hotfix/diag-approve-failed-item", headRefOid:$h2, isDraft:true, labels:[], body:"", baseRefName:"main"},
    {number:4940, headRefName:"hotfix/f6-live-fallback",         headRefOid:$h3, isDraft:true, labels:[], body:"", baseRefName:"main"},
    {number:4942, headRefName:"hotfix/act1-rowbind",             headRefOid:$h4, isDraft:true, labels:[], body:"", baseRefName:"main"}
  ]'
}

starve_fixture() { # name -> $td: live units.json shape + census + shared stubs
  td="$test_env_root/$1"; mkdir -p "$td/alerts"
  A="$td"; LOG="$td/scheduler.log"; : > "$LOG"
  UNITS="$td/units.json"; WORKERS="$td/workers.json"
  STAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"; SCHED_LOCK_HELD=true
  TICK_PRS="$(starve_census)"; TICK_PR_CHECK_CENSUS=''
  TICK_HOTFIX_ISSUES_LOADED=true; TICK_HOTFIX_ISSUES='[]'
  GATED_OF=(); GATED_SLOT=(); READIED_PRS=()
  SLOT_SYNC_CARRIED_HEAD=""; SLOT_SYNC_SPENT=0
  ready_calls=0
  command jq -cn --arg h1 "$head1" --arg h2 "$head2" --arg h3 "$head3" --arg h4 "$head4" '{units:[
    {id:"pr-4921", pr:4921, branch:"hotfix/ontology-inventory-perf", lane:"pr", stage:"ready-to-merge",
     approved_sha:$h1, hotpatch:true, critical:true, product_paths:true, ready_since:1, history:[]},
    {id:"pr-4938", pr:4938, branch:"hotfix/diag-approve-failed-item", lane:"pr", stage:"ready-to-merge",
     approved_sha:$h2, hotpatch:true, critical:true, product_paths:true, ready_since:2, history:[]},
    {id:"pr-4940", pr:4940, branch:"hotfix/f6-live-fallback", lane:"pr", stage:"ready-to-merge",
     approved_sha:$h3, hotpatch:true, critical:true, product_paths:true, ready_since:3, history:[]},
    {id:"pr-4942", pr:4942, branch:"hotfix/act1-rowbind", lane:"pr", stage:"ready-to-merge",
     approved_sha:$h4, hotpatch:true, critical:true, product_paths:true, ready_since:4, history:[]} ]}' > "$UNITS"
  echo '{"workers":[]}' > "$WORKERS"
  ci_pr_free_slots() { printf '5\n'; }
  unfinished_runs() { printf '[]'; }
  ci_jobs_prefetch() { :; }
  approved_status_on() { return 0; }
  gated_status() { :; }
  pr_view() { return 1; }
  gh() {
    case "$*" in
      'pr ready 4921'|'pr ready 4938'|'pr ready 4940'|'pr ready 4942')
        ready_calls=$((ready_calls + 1)); return 0 ;;
      *) echo "ci-admission-draft-starve.test.sh: unexpected gh call: $*" >&2; return 97 ;;
    esac
  }
}

# Exit 0 iff no ready-to-merge unit with an approved head still points at a census draft:
# the invariant whose violation starved the four units for hours.
starve_invariant_ok() {
  jqf -e --argjson prs "$TICK_PRS" '[.units[]
    | select(.stage == "ready-to-merge" and (.pr // null) != null and (.approved_sha // "") != "")
    | . as $u | ($prs[] | select(.number == $u.pr) | select(.isDraft == true))] | length == 0' "$UNITS" >/dev/null
}

if [[ "${1:-}" == "--plant-old" ]]; then
  # Verbatim pre-fix gated_ready (origin/main engine/mac-autopilot/scheduler.d/ci-status.sh): the
  # planted copy of the real past bad code. Unlabeled drafts return silently at the GATED_OF check.
  gated_ready() { # id branch approved_head：批准的 head 占到名额（或属于豁免类）才 ready；head 对不上不翻，已 ready 的退回 draft
    local pr draft ghead ready_sha ready_at
    read -r pr draft ghead <<<"${GATED_OF[$2]:-}"
    [[ -n "$pr" ]] || return 0
    GATED_SLOT["$2"]=1
    if [[ "$draft" == false ]] && jqf -e --arg branch "$2" 'index($branch) != null' <<<"${CI_HOTFIX_BRANCHES:-[]}" >/dev/null 2>&1; then
      return 0
    fi
    if [[ "$ghead" != "$3" ]]; then
      [[ "$draft" == false ]] && gated_demote_pr "$pr" "$2" "ci deferred; approval no longer on the live head" \
        && say "gated unit=$1 PR#$pr demoted: approved ${3:0:9} is not the live head ${ghead:0:9}"
      return 0
    fi
    if [[ "$draft" == false ]]; then
      ready_sha="$(unit_field "$1" '.ci_ready_sha // empty')"
      ready_at="$(unit_field "$1" '.ci_ready_at // empty')"
      [[ "$ready_sha" == "$3" && -n "$ready_at" ]] && return 0
      gated_demote_pr "$pr" "$2" "ci deferred; refreshing ready-event evidence" || return 0
      draft=true
    fi
    approved_status_on "$3" || gated_status "$3" success agent/ci-approved "approved by the reviewer" || return 0
    ready_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    gh pr ready "$pr" >/dev/null 2>&1 || { tick_prs_changed; return 0; }
    tick_prs_set_draft "$pr" false
    GATED_OF["$2"]="$pr false $ghead"
    READIED_PRS["$pr"]=1
    [[ "$(unit_field "$1" '.ci_wip_wait // empty')" == "$3" ]] && gated_status "$3" success agent/ci-waiting "CI slot granted"
    set_unit "$1" "$(hist ci-ready "PR#$pr readied on ${3:0:9}") | .ci_ready_sha=$(js "$3") | .ci_ready_at=$(js "$ready_at") | del(.ci_wip_wait) | del(.ci_cancel_reruns)"
    say "gated unit=$1 PR#$pr readied on ${3:0:9}"
  }
  starve_fixture plant-old
  ci_admission
  if starve_invariant_ok || (( ready_calls > 0 )); then
    echo 'ci-admission-draft-starve.test.sh: planted pre-fix gated_ready unexpectedly readied the unlabeled drafts' >&2
    exit 1
  fi
  echo "ci-admission-draft-starve.test.sh: PLANTED-OLD left $(( $(command jq '.units | length' "$UNITS") )) ready-to-merge drafts un-readied with 5 free slots; guard must fail" >&2
  command jq -e 'all(.units[]; has("ci_slot_wait_since"))' "$UNITS" >/dev/null \
    || { echo 'ci-admission-draft-starve.test.sh: planted run did not start the starvation clock (ci_slot_wait_since)' >&2; exit 1; }
  command jq -e 'all(.units[]; .ci_slot_wait_ticks == 1)' "$UNITS" >/dev/null \
    || { echo 'ci-admission-draft-starve.test.sh: planted run did not count the first free-slot tick' >&2; exit 1; }
  exit 1 # the planted bad code fails the replay by construction
fi

# --- case 1: the incident replay, fixed code. One admission pass, 5 free slots, no queued runs. ---
starve_fixture incident-replay
ci_admission
[[ "$ready_calls" == 4 ]] || { echo "ci-admission-draft-starve.test.sh: expected 4 ready flips, got $ready_calls" >&2; exit 1; }
starve_invariant_ok || { echo 'ci-admission-draft-starve.test.sh: a ready-to-merge draft survived the admission pass' >&2; exit 1; }
command jq -e --arg h1 "$head1" --arg h4 "$head4" '
  ([.units[] | select(.id == "pr-4921")][0].ci_ready_sha == $h1)
  and ([.units[] | select(.id == "pr-4942")][0].ci_ready_sha == $h4)
  and (all(.units[]; .ci_wip_wait == null))
  and (all(.units[]; .ci_slot_wait_since == null))
  and (all(.units[]; .ci_slot_wait_ticks == null))
  and (all(.units[]; .ci_slot_starve_alerted == null))
  and all(.units[]; any(.history[]?; .stage == "ci-ready"))' "$UNITS" >/dev/null \
  || { echo 'ci-admission-draft-starve.test.sh: ledger evidence after the ready flips is wrong' >&2; exit 1; }
grep -Fq 'PR#4921 readied on' "$LOG" || { echo 'ci-admission-draft-starve.test.sh: no readied log line for PR#4921' >&2; exit 1; }
grep -Fq 'ci slot starvation' "$LOG" && { echo 'ci-admission-draft-starve.test.sh: starvation alert fired for units readied this pass' >&2; exit 1; }
grep -Fq 'gated ready 0; deferred 0' "$LOG" || { echo 'ci-admission-draft-starve.test.sh: the ci wip line lacks its deferred count' >&2; exit 1; }

# --- case 2: the recurrence guard. A draft still unready after two free-slot ticks alerts once. ---
starve_fixture starve-watch
CI_SLOT_STARVE_SLOW_TICKS=2
ci_slot_starve_watch
command jq -e '([.units[] | select(.id == "pr-4921")][0].ci_slot_wait_ticks == 1)' "$UNITS" >/dev/null \
  || { echo 'ci-admission-draft-starve.test.sh: first free-slot tick was not counted' >&2; exit 1; }
grep -Fq 'CI-SLOT-STARVE' "$A/alerts/slo.md" 2>/dev/null && { echo 'ci-admission-draft-starve.test.sh: starvation alert fired before two slow ticks' >&2; exit 1; }
ci_slot_starve_watch
grep -Fq 'ci slot starvation unit=pr-4921 PR#4921: still draft with 5 free slot(s) after 2 slow tick(s)' "$LOG" \
  || { echo 'ci-admission-draft-starve.test.sh: starvation watch did not log the wait' >&2; exit 1; }
grep -Fq 'CI-SLOT-STARVE unit=pr-4921 PR#4921 free_slots=5' "$A/alerts/slo.md" \
  || { echo 'ci-admission-draft-starve.test.sh: starvation watch did not write the slo.md alert' >&2; exit 1; }
command jq -e '([.units[] | select(.id == "pr-4921")][0].ci_slot_starve_alerted == true)' "$UNITS" >/dev/null \
  || { echo 'ci-admission-draft-starve.test.sh: starvation alert flag not recorded' >&2; exit 1; }
ci_slot_starve_watch
[[ "$(grep -c 'CI-SLOT-STARVE unit=pr-4921' "$A/alerts/slo.md")" == 1 ]] \
  || { echo 'ci-admission-draft-starve.test.sh: starvation alert duplicated for one episode' >&2; exit 1; }
starve_fixture starve-full-queue # 0 free slots is normal queueing: clock and alert both stay off
ci_pr_free_slots() { printf '0\n'; }
ci_slot_starve_watch
grep -Fq 'CI-SLOT-STARVE' "$A/alerts/slo.md" 2>/dev/null && { echo 'ci-admission-draft-starve.test.sh: alerted with zero free slots' >&2; exit 1; }

# --- case 3: wip_assignment bound. Behind-main slot syncs are capped per pass; the rest defer. ---
starve_fixture sync-budget
s1="$(printf '%040x' 2101)"; s2="$(printf '%040x' 2102)"; s3="$(printf '%040x' 2103)"
command jq -cn --arg s1 "$s1" --arg s2 "$s2" --arg s3 "$s3" '{units:[
    {id:"sync-1", pr:2101, branch:"fix/sync-1", lane:"pr", stage:"ready-to-merge", approved_sha:$s1,
     product_paths:true, ready_since:1, ci_wip_wait:$s1, history:[]},
    {id:"sync-2", pr:2102, branch:"fix/sync-2", lane:"pr", stage:"ready-to-merge", approved_sha:$s2,
     product_paths:true, ready_since:2, ci_wip_wait:$s2, history:[]},
    {id:"sync-3", pr:2103, branch:"fix/sync-3", lane:"pr", stage:"ready-to-merge", approved_sha:$s3,
     product_paths:true, ready_since:3, ci_wip_wait:$s3, history:[]} ]}' > "$UNITS"
update_calls=0
pr_behind_main() { return 0; }
tick_pr_mergeable() { echo MERGEABLE; }
ci_update_branch() { update_calls=$((update_calls + 1)); return 0; }
SLOT_SYNC_MAX=2 ci_assign_wip # an explicit SLOT_SYNC_MAX still overrides the free-slot budget
grep -Fq 'gated ready 0; deferred 1' "$LOG" || { echo 'ci-admission-draft-starve.test.sh: the unit past the sync budget was not counted as deferred' >&2; exit 1; }
[[ "$update_calls" == 2 ]] || { echo "ci-admission-draft-starve.test.sh: slot_sync cap did not bound update-branch chains (calls=$update_calls)" >&2; exit 1; }
command jq -e '([.units[] | select(.id == "sync-3")][0].slot_sync_sha == null)' "$UNITS" >/dev/null \
  || { echo 'ci-admission-draft-starve.test.sh: third behind-main unit synced past the per-pass budget' >&2; exit 1; }

# --- case 4: path classification is one bounded GraphQL batch; missing partial data stays unknown. ---
starve_fixture product-path-budget
command jq -cn '{units:[
  {id:"path-1",pr:3001,stage:"ready-to-merge"},
  {id:"path-2",pr:3002,stage:"ready-to-merge"},
  {id:"path-3",pr:3003,stage:"ready-to-merge"},
  {id:"path-4",pr:3004,stage:"ready-to-merge"}]}' > "$UNITS"
GH_PARALLEL=2 PRODUCT_PATHS_PER_TICK=3 CI_PRODUCT_PATH_LOOKUP_TIMEOUT_SECONDS=7
GH_REPO=fixture-org/fixture-repo
export GH_REPO
QUERY_LOG="$A/query-timeouts"; : > "$QUERY_LOG"
gh() {
  [[ "$1" == api && "$2" == graphql ]] || return 97
  printf '%s\t%s\n' "$2" "${AUTOPI_GH_TIMEOUT_SECONDS:-unset}" >> "$QUERY_LOG"
  cat <<'JSON'
{"data":{"repository":{"pr_3001":{"files":{"nodes":[{"path":"src/app.ts"}]}},"pr_3002":null,"pr_3003":{"files":{"nodes":[{"path":"src/other.ts"}]}}}}}
JSON
}
mark_product_paths
[[ "$(wc -l < "$QUERY_LOG")" == 1 ]] || { echo 'ci-admission-draft-starve.test.sh: path classification was not one GraphQL batch' >&2; exit 1; }
awk -F '\t' 'NF != 2 || $2 != 7 { exit 1 }' "$QUERY_LOG" \
  || { echo 'ci-admission-draft-starve.test.sh: GraphQL product-path timeout was not applied' >&2; exit 1; }
command jq -e '
  ([.units[] | select(.pr == 3001)][0].product_paths == true)
  and ([.units[] | select(.pr == 3002)][0].product_paths == null)
  and ([.units[] | select(.pr == 3003)][0].product_paths == true)
  and ([.units[] | select(.pr == 3004)][0].product_paths == null)' "$UNITS" >/dev/null \
  || { echo 'ci-admission-draft-starve.test.sh: missing GraphQL path data was incorrectly classified' >&2; exit 1; }


# --- case 5: the slot-sync budget is the pass's free slots, and the units it cannot sync show up as deferred. ---
for slots in 3 2; do
  starve_fixture "sync-budget-$slots"
  command jq -cn --arg s1 "$s1" --arg s2 "$s2" --arg s3 "$s3" '{units:[
      {id:"sync-1", pr:2101, branch:"fix/sync-1", lane:"pr", stage:"ready-to-merge", approved_sha:$s1, product_paths:true, ready_since:1, ci_wip_wait:$s1, history:[]},
      {id:"sync-2", pr:2102, branch:"fix/sync-2", lane:"pr", stage:"ready-to-merge", approved_sha:$s2, product_paths:true, ready_since:2, ci_wip_wait:$s2, history:[]},
      {id:"sync-3", pr:2103, branch:"fix/sync-3", lane:"pr", stage:"ready-to-merge", approved_sha:$s3, product_paths:true, ready_since:3, ci_wip_wait:$s3, history:[]} ]}' > "$UNITS"
  update_calls=0
  ci_pr_free_slots() { printf '%s\n' "$slots"; }
  ci_assign_wip
  [[ "$update_calls" == "$slots" ]] || { echo "ci-admission-draft-starve.test.sh: $slots free slots allowed $update_calls slot syncs" >&2; exit 1; }
  grep -Fq "deferred $((3 - slots))" "$LOG" || { echo "ci-admission-draft-starve.test.sh: $slots free slots: deferred count wrong: $(grep 'ci wip:' "$LOG")" >&2; exit 1; }
done

# --- case 6: the station's bound stops the pass before the next unit and counts the rest as deferred. ---
starve_fixture station-bound
command jq -cn --arg s1 "$s1" --arg s2 "$s2" --arg s3 "$s3" '{units:[
    {id:"sync-1", pr:2101, branch:"fix/sync-1", lane:"pr", stage:"ready-to-merge", approved_sha:$s1, product_paths:true, ready_since:1, ci_wip_wait:$s1, history:[]},
    {id:"sync-2", pr:2102, branch:"fix/sync-2", lane:"pr", stage:"ready-to-merge", approved_sha:$s2, product_paths:true, ready_since:2, ci_wip_wait:$s2, history:[]},
    {id:"sync-3", pr:2103, branch:"fix/sync-3", lane:"pr", stage:"ready-to-merge", approved_sha:$s3, product_paths:true, ready_since:3, ci_wip_wait:$s3, history:[]} ]}' > "$UNITS"
update_calls=0
ci_update_branch() { update_calls=$((update_calls + 1)); SECONDS=$((SECONDS + 500)); return 0; } # the first unit's sync spends the whole bound
ci_pr_free_slots() { printf '5\n'; }
PAUSE_FILE="$td/PAUSE"
CI_STATION_DEADLINE=$((SECONDS + 100)); ci_assign_wip; unset CI_STATION_DEADLINE
[[ "$update_calls" == 1 ]] || { echo "ci-admission-draft-starve.test.sh: the pass went on past its bound (syncs=$update_calls)" >&2; exit 1; }
grep -Fq 'ci station: pass bound reached before unit=sync-2' "$LOG" || { echo 'ci-admission-draft-starve.test.sh: the bound stop was not logged at the next unit' >&2; exit 1; }
grep -Fq 'gated ready 0; deferred 2' "$LOG" || { echo 'ci-admission-draft-starve.test.sh: units left by the bound were not counted' >&2; exit 1; }
# Without a station deadline (the full tick) nothing stops the pass.
: > "$LOG"; update_calls=0
command jq 'del(.units[].slot_sync_sha)' "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS" # each head syncs once
ci_update_branch() { update_calls=$((update_calls + 1)); return 0; }
ci_assign_wip
[[ "$update_calls" == 3 ]] || { echo "ci-admission-draft-starve.test.sh: the full tick pass was bounded (syncs=$update_calls)" >&2; exit 1; }

# --- case 7: PAUSE stops a running station pass at the next unit. ---
starve_fixture station-pause
touch "$PAUSE_FILE"
CI_STATION_DEADLINE=$((SECONDS + 1000)); ci_admission; unset CI_STATION_DEADLINE
[[ "$ready_calls" == 0 ]] || { echo "ci-admission-draft-starve.test.sh: a paused station readied $ready_calls PR(s)" >&2; exit 1; }
grep -Fq 'ci station stopped: paused by' "$LOG" || { echo 'ci-admission-draft-starve.test.sh: the pause stop was not logged' >&2; exit 1; }
rm -f "$PAUSE_FILE"

# --- case 8: the station entry takes its own lock, two passes exclude each other, the scheduler lock does not stop it. ---
starve_fixture station-entry
CI_STATION_LOCK="$td/.ci-station.lock"; SCHED_LOCK="$td/.scheduler.lock"; SCHED_LOCK_HELD=false
passes="$td/passes"; : > "$passes"
git() { :; } # the fixture root is not a repository, and the station fetches origin main
ci_admission() { printf 'pass etag=%s in_station=%s\n' "$GH_ETAG_DIR" "$(ci_in_station && echo yes || echo no)" >> "$passes"; while [[ -e "$td/hold" ]]; do read -t 0.1 <> <(:) || :; done; }
sweeps="$td/sweeps"; : > "$sweeps"; merge_tree_sweep() { echo sweep >> "$sweeps"; }
touch "$td/hold"
( ci_station_tick ) & first=$!
for _ in $(seq 100); do [[ -s "$passes" ]] && break; read -t 0.1 <> <(:) || :; done
[[ -s "$passes" ]] || { echo "ci-admission-draft-starve.test.sh: the first station pass never started" >&2; exit 1; }
ci_station_tick # the first pass still runs: this one must return at once without admitting
[[ "$(wc -l < "$passes")" == 1 ]] || { echo 'ci-admission-draft-starve.test.sh: two station passes ran together' >&2; exit 1; }
rm -f "$td/hold"; wait "$first"
[[ "$(wc -l < "$sweeps")" == 1 ]] || { echo 'ci-admission-draft-starve.test.sh: the station pass did not run the merge-tree sweep once' >&2; exit 1; }
[[ ! -e "$CI_STATION_LOCK" ]] || { echo 'ci-admission-draft-starve.test.sh: a finished pass left its lock' >&2; exit 1; }
grep -Fq "etag=$A/.gh-etag-ci in_station=yes" "$passes" || { echo "ci-admission-draft-starve.test.sh: the pass lacked its own ETag cache or station mode: $(cat "$passes")" >&2; exit 1; }
# A scheduler lock held by the full tick (a live pid) does not keep the station out.
mkdir "$SCHED_LOCK"; printf '%s\n' "$$" > "$SCHED_LOCK/pid"
: > "$passes"; ci_station_tick
[[ "$(wc -l < "$passes")" == 1 ]] || { echo 'ci-admission-draft-starve.test.sh: a held scheduler lock stopped the station' >&2; exit 1; }
[[ "$(cat "$SCHED_LOCK/pid")" == "$$" ]] || { echo 'ci-admission-draft-starve.test.sh: the station took the scheduler lock' >&2; exit 1; }
rm -rf "$SCHED_LOCK"
# PAUSE: no admission, but the heartbeat is written so the tick does not start a second admitter.
: > "$passes"; rm -f "$A/.ci-station-epoch"; touch "$PAUSE_FILE"
ci_station_tick
rm -f "$PAUSE_FILE"
[[ ! -s "$passes" ]] || { echo 'ci-admission-draft-starve.test.sh: the station admitted while paused' >&2; exit 1; }
[[ "$(wc -l < "$sweeps")" == 2 ]] || { echo 'ci-admission-draft-starve.test.sh: the station swept while paused, or skipped a live pass' >&2; exit 1; }
ci_station_fresh || { echo 'ci-admission-draft-starve.test.sh: a paused station left no heartbeat' >&2; exit 1; }

source "$engine_dir/mac-autopilot/scheduler.d/ci-admission.sh"
unset -f git
# --- case 9: the tick skips ci_admission only while a station pass is recent. ---
rm -f "$A/.ci-station-epoch"
! ci_station_fresh || { echo 'ci-admission-draft-starve.test.sh: a missing heartbeat counted as fresh' >&2; exit 1; }
echo $(( $(date +%s) - 1000 )) > "$A/.ci-station-epoch"
! ci_station_fresh || { echo 'ci-admission-draft-starve.test.sh: a stale heartbeat counted as fresh' >&2; exit 1; }
echo $(( $(date +%s) - 10 )) > "$A/.ci-station-epoch"
ci_station_fresh || { echo 'ci-admission-draft-starve.test.sh: a recent heartbeat did not count as fresh' >&2; exit 1; }
grep -Fq 'ci_station_fresh || phase_yield_lock ci_admission' "$engine_dir/mac-autopilot/scheduler.sh" \
  || { echo 'ci-admission-draft-starve.test.sh: the tick no longer defers ci_admission to a fresh station' >&2; exit 1; }


# --- case 10: a rerun of a check that admission cancelled is counted by one fixed line; other cancels are not. ---
starve_fixture cancel-rerun
AGENT_HOME="$td"; mkdir -p "$td/logs"
printf '%s\n' \
  '{"when":"T","run_id":"11","reason":"ci wip"}' \
  '{"when":"T","run_id":"12","reason":"repair dispatched; head will change"}' \
  '{"when":"T","run_id":"13","reason":"ci deferred"}' '{"when":"T","run_id":"13","reason":"repair dispatched"}' \
  '{"when":"T","run_id":"14"}' > "$td/logs/actions-run-cancellations.jsonl"
command jq -cn '{units:[{id:"rerun-1", pr:2201, branch:"fix/rerun-1", stage:"ready-to-merge", history:[]}]}' > "$UNITS"
gh() { case "$*" in "run list --commit"*) printf '%s\n' '[{"databaseId":11,"conclusion":"cancelled"},{"databaseId":12,"conclusion":"cancelled"},{"databaseId":13,"conclusion":"cancelled"},{"databaseId":14,"conclusion":"cancelled"}]' ;; "run rerun"*) ;; *) return 97 ;; esac; }
ci_cancelled rerun-1 2201 "$s1" "Pipeline suites"
[[ "$(grep -c 'ci cancel-rerun unit=' "$LOG")" == 1 ]] && grep -Fq "ci cancel-rerun unit=rerun-1 head=$s1 run=11" "$LOG" \
  || { echo "ci-admission-draft-starve.test.sh: only the admission-cancelled rerun should be counted: $(grep 'cancel-rerun' "$LOG")" >&2; exit 1; }

starve_fixture draft-proof-gap
head="$head1"
pr=4921
branch="agent/issue-$pr"
report="$supervisor/review-$pr.md"
printf '%s\n' 'VERDICT: NOT_READY' '' '```review-findings' '{"findings":[],"dispositions":[]}' '```' > "$report"
printf '%s\n' '{"required":["Required CI gates"],"current_regression":"","legacy_regression":[]}' > "$REQUIRED_PR_CHECKS_FILE"
TICK_PRS="$(command jq -cn --arg h "$head" --arg b "$branch" --argjson pr "$pr" \
  '[{number:$pr,headRefName:$b,headRefOid:$h,isDraft:true,labels:[{name:"agent/ci-gated"}],body:"",baseRefName:"main",mergeable:"MERGEABLE"}]')"
GATED_OF=(); GATED_CENSUS_LOADED=false; GATED_SLOT=(); READIED_PRS=()
DRAFT_PROOF_ROWS='[{"name":"Required CI gates","bucket":"skipping"}]'
repair_check_rows() { printf '%s' "$DRAFT_PROOF_ROWS"; }
command jq -cn --arg h "$head" --arg b "$branch" --arg report "$report" --arg pr "$pr" \
  '{units:[{id:"draft-proof",pr:($pr|tonumber),branch:$b,lane:"pr",stage:"repair-pending",review_report:$report,
    reviewed_sha:$h,reviewed_pr_head:$h,review_findings:[{block:"ok",findings:[],all_findings:[]}],
    history:[{stage:"review-request-changes",result:$h},{stage:"repair-delivered"},
      {stage:"repair-no-push",result:("head " + $h + " unchanged after repair")}]}]}' > "$UNITS"
draft_unit="$(command jq -c '.units[0]' "$UNITS")"
draft_ci_proof_pending draft-proof "$draft_unit" \
  || { echo 'ci-admission-draft-starve.test.sh: a draft with only skipped required gates was not held for CI' >&2; exit 1; }
command jq -e --arg h "$head" '.units[0] | .stage == "repair-pending" and .ci_draft_proof_wait_head == $h' "$UNITS" >/dev/null \
  || { echo 'ci-admission-draft-starve.test.sh: the CI proof wait was not recorded on the unchanged head' >&2; exit 1; }
ci_admission
[[ "$ready_calls" == 1 ]] || { echo "ci-admission-draft-starve.test.sh: CI-only proof gap did not ready exactly one draft (calls=$ready_calls)" >&2; exit 1; }
command jq -e --arg h "$head" '.units[0] | .stage == "repair-pending" and .approved_sha == null
  and .ci_draft_proof_started_head == $h and .ci_draft_proof_wait_head == $h' "$UNITS" >/dev/null \
  || { echo 'ci-admission-draft-starve.test.sh: CI admission changed review or merge approval state' >&2; exit 1; }
DRAFT_PROOF_ROWS='[{"name":"Required CI gates","bucket":"pass"}]'
draft_unit="$(command jq -c '.units[0]' "$UNITS")"
draft_ci_proof_pending draft-proof "$draft_unit" \
  || { echo 'ci-admission-draft-starve.test.sh: completed CI proof was not handled before repair dispatch' >&2; exit 1; }
command jq -e '.units[0] | .stage == "review-pending" and .ci_draft_proof_wait_head == null
  and .reviewed_sha == null and .approved_sha == null' "$UNITS" >/dev/null \
  || { echo 'ci-admission-draft-starve.test.sh: completed CI proof did not return the unit to review' >&2; exit 1; }

command jq --arg h "$head" --arg next "$head2" \
  '.units[0] |= (.stage="repair-pending" | .ci_draft_proof_wait_head=$h | .ci_draft_proof_started_head=$h
    | .reviewed_sha=$h | .reviewed_pr_head=$h
    | .history=[{stage:"review-request-changes",result:$h},{stage:"repair-delivered"},
      {stage:"repair-no-push",result:("head " + $h + " unchanged after repair")}])' "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"
TICK_PRS="$(command jq -cn --arg h "$head2" --arg b "$branch" --argjson pr "$pr" \
  '[{number:$pr,headRefName:$b,headRefOid:$h,isDraft:true,labels:[{name:"agent/ci-gated"}],body:"",baseRefName:"main",mergeable:"MERGEABLE"}]')"
draft_unit="$(command jq -c '.units[0]' "$UNITS")"
draft_ci_proof_pending draft-proof "$draft_unit" \
  || { echo 'ci-admission-draft-starve.test.sh: a moved proof head was not handled' >&2; exit 1; }
command jq -e '.units[0] | .stage == "review-pending" and .ci_draft_proof_wait_head == null
  and .reviewed_sha == null and .reviewed_pr_head == null' "$UNITS" >/dev/null \
  || { echo 'ci-admission-draft-starve.test.sh: a moved head was admitted without a fresh review' >&2; exit 1; }

printf '%s\n' 'VERDICT: NOT_READY' '' '```review-findings' \
  '{"findings":[{"id":"F1","severity":"P1","file":"src/app.test.ts","line":1,"rule":"Test proof","status":"unverified","summary":"A test-only finding remains open.","introduced_by":"candidate","base_evidence":"The base lacks this proof.","rerun_command":"bash src/app.test.sh","rerun_output":"Not run"}],"dispositions":[]}' \
  '```' > "$report"
TICK_PRS="$(command jq -cn --arg h "$head" --arg b "$branch" --argjson pr "$pr" \
  '[{number:$pr,headRefName:$b,headRefOid:$h,isDraft:true,labels:[{name:"agent/ci-gated"}],body:"",baseRefName:"main",mergeable:"MERGEABLE"}]')"
command jq --arg h "$head" \
  '.units[0] |= (.ci_draft_proof_wait_head=null | .ci_draft_proof_started_head=null
    | .stage="repair-pending" | .reviewed_sha=$h | .reviewed_pr_head=$h | .approved_sha=null
    | .review_findings=[{block:"ok",findings:[{id:"F1",severity:"P1",file:"src/app.test.ts",line:1,rule:"Test proof",status:"unverified"}],
      all_findings:[{id:"F1",severity:"P1",file:"src/app.test.ts",line:1,rule:"Test proof",status:"unverified"}]}]
    | .history=[{stage:"review-request-changes",result:$h},{stage:"repair-delivered"},
      {stage:"repair-no-push",result:("head " + $h + " unchanged after repair")}])' "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"
TICK_PRS="$(command jq -cn --arg h "$head" --arg b "$branch" --argjson pr "$pr" \
  '[{number:$pr,headRefName:$b,headRefOid:$h,isDraft:true,labels:[{name:"agent/ci-gated"}],body:"",baseRefName:"main",mergeable:"MERGEABLE"}]')"
DRAFT_PROOF_ROWS='[{"name":"Required CI gates","bucket":"skipping"}]'
draft_unit="$(command jq -c '.units[0]' "$UNITS")"
draft_ci_proof_pending draft-proof "$draft_unit" \
  && { echo 'ci-admission-draft-starve.test.sh: an unverified test finding was routed away from repair' >&2; exit 1; }
command jq -e '.units[0] | .stage == "repair-pending" and .ci_draft_proof_wait_head == null' "$UNITS" >/dev/null \
  || { echo 'ci-admission-draft-starve.test.sh: an unverified test finding was not left on the repair path' >&2; exit 1; }

echo 'ci-admission-draft-starve.test.sh: pass (draft starvation, skipped-check CI admission, source/test finding repair, slot bounds and station guards verified)'
