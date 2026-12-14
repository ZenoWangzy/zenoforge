#!/usr/bin/env bash
# scheduler.sh --merge runs the merge lane alone: a CLEAN ready-to-merge PR is merged with the refill budget spent and without a ledger lock held,
# and nothing is dispatched or launched. The entry must exist in the table, and a pass already in progress is skipped, not doubled.
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
source "$(dirname -- "${BASH_SOURCE[0]}")/test-scheduler-gates-fixture.sh"
fail() { echo "scheduler-gates-merge-entry.test.sh: $*" >&2; exit 1; }
units() { reset_gate_fixture_reads; printf '%s\n' "$1" > "$UNITS"; echo '{"workers":[]}' > "$WORKERS"; }
field() { jq -r --arg id "$1" ".units[] | select(.id==\$id) | $2" "$UNITS"; }
H1=1111111111111111111111111111111111111111
H2=2222222222222222222222222222222222222222
M1=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
M2=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
source "$script_dir/test-scheduler-gates-gh-fixture.sh"
MAIN_HEAD="$M1"
gate_eval_sha() { printf '%s' "$M1"; }
git() {
  if [[ "${3:-}" == rev-parse && "${!#}" == refs/remotes/origin/main ]]; then printf '%s\n' "$M1"
  elif [[ " $* " == *" ls-remote "* ]]; then printf '%s\trefs/heads/main\n' "$MAIN_HEAD"
  elif [[ "${1:-}" == -C && "${3:-}" == fetch && ( "${!#}" == refs/pull/*/head || "${!#}" == +refs/pull/*/head:refs/autopi/merge-candidates/* ) ]]; then return 0
  elif [[ "${1:-}" == -C && "${3:-}" == rev-parse && ( "${5:-}" == FETCH_HEAD* || "${5:-}" == refs/autopi/merge-candidates/* ) ]]; then echo "$GH_HEAD"
  else command git "$@"; fi
}
mkdir -p "$ROOT/engine"
printf '#!/usr/bin/env bash\nprintf "rule-lane: decision=pass actor=unit touched=0\\n"\n' > "$ROOT/engine/rule-lane.sh"
GH_RUNS="[{\"headSha\":\"$M1\",\"conclusion\":\"success\",\"status\":\"completed\",\"createdAt\":\"2026-10-19T00:00:00Z\",\"databaseId\":7}]"
GH_MERGE_SHA="$M2"
# The entry starts no work: any dispatch, intake or launch is a failure.
STARTED=""
for fn in dispatch_pending dispatch_supervisor_arbiters dispatch_prompt_evals register_new_issues launch_land launch_views migrate_legacy_delivery_lanes; do
  eval "$fn() { STARTED+=\" $fn\"; return 0; }"
done
# Ledger-lock state seen by each write: the entry must not hold the lock across the pass.
HELD_AT_MERGE_FILE="$fixture/held-at-merge"
export HELD_AT_MERGE_FILE
: > "$HELD_AT_MERGE_FILE"
gh_before_entry="$(declare -f gh)"; eval "${gh_before_entry/gh ()/gh_inner ()}"
gh() { [[ "$1 $2" != "pr merge" ]] || printf '%s\n' "${SCHED_LOCK_HELD:-false}" > "$HELD_AT_MERGE_FILE"; gh_inner "$@"; }
# A spent refill budget: merge_refill_budget_spent fires only when TICK_LOCAL_REFILL is set, which --merge never sets.
SECONDS=290; AUTOPI_REFILL_LIMIT_SECONDS=300

grep -Eq '^  --merge\) SCHED_STATION=true; merge_entry ;;' "$script_dir/scheduler.sh" || fail 'scheduler.sh has no --merge entry in its table'
grep -Fq '"${1:-}" != --merge' "$script_dir/scheduler.sh" || fail '--merge is not exempt from the full tick config reconcile'

units "$(jq -cn --arg sha "$H1" '{units:[{id:"pr-clean",pr:21,stage:"ready-to-merge",approved_sha:$sha,history:[]}]}')"
TICK_HOTFIX_ISSUES='[]'; TICK_HOTFIX_ISSUES_LOADED=true # no hotfix issues
# One open CLEAN PR with a green check, as the census reads it.
GH_PR_TABLE="$fixture/merge-entry-prs.json"; echo '[]' > "$GH_PR_TABLE"
gh_pr_open 21 "$H1" false MERGEABLE agent/issue-21 '[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"SUCCESS"}]'
jq -c 'map(if .number == 21 then .files = [{path:"src/merge.ts"}] else . end)' "$GH_PR_TABLE" > "$GH_PR_TABLE.tmp" && mv "$GH_PR_TABLE.tmp" "$GH_PR_TABLE"
files="$(gh api --paginate 'repos/{owner}/{repo}/pulls/21/files?per_page=100')"
[[ "$(jq -r '.[].filename' <<<"$files")" == src/merge.ts ]] || fail "file-list stub returned the wrong PR files: $files"
# Control: the same pass inside a refill with this budget stops before it merges.
GH_MERGES=(); : > "$LOG"
TICK_LOCAL_REFILL=true run_merge_lane || :
grep -Fq 'merge pass stopped before' "$LOG" && [[ ${#GH_MERGES[@]} == 0 ]] || fail 'the control refill pass was not starved; the fixture proves nothing'
GH_MERGES=(); : > "$LOG"
merge_entry
[[ "${GH_MERGES[0]:-}" == *"pr merge 21"*"--match-head-commit $H1"* && "$(field pr-clean .stage)" == merged ]] || fail "--merge did not merge the CLEAN PR (${GH_MERGES[*]:-none}; $(tail -n 5 "$LOG"))"
[[ -z "$STARTED" ]] || fail "--merge started work:$STARTED"
held_at_merge="$(cat "$HELD_AT_MERGE_FILE")"
[[ "$held_at_merge" == false ]] || fail "--merge held the ledger lock across the merge ($held_at_merge)"
grep -Fq 'merge pass stopped' "$LOG" && fail 'the refill budget stopped the --merge pass'
grep -Eq 'merge entry done secs=' "$LOG" || fail 'no closing line'

units "$(jq -cn --arg sha "$H1" '{units:[{id:"pr-clean",pr:21,stage:"ready-to-merge",approved_sha:$sha,history:[]}]}')"
: > "$LOG"
real_land_merge_pr="$(declare -f land_merge_pr)"
land_merge_pr() { printf 'GraphQL denied token=fixture_secret_value Bearer abc\nmore detail '; printf '%0350d' 0; return 1; }
merge_entry
eval "$real_land_merge_pr"
error_line="$(grep -F 'merge skipped PR#21 (synchronous squash merge failed' "$LOG")"
[[ "$error_line" == *'GraphQL denied token=[REDACTED] Bearer [REDACTED] more detail '* ]] || fail "merge error was missing or not redacted: $error_line"
[[ "$error_line" != *fixture_secret_value* && "$error_line" != *'Bearer abc'* ]] || fail 'merge error leaked a token'
error_text="${error_line#*synchronous squash merge failed: }"; error_text="${error_text%)}"
error_text="${error_text%; class=*}"
[[ ${#error_text} == 300 ]] || fail "merge error was not limited to 300 characters: ${#error_text}"
[[ "$(field pr-clean .stage)" == ready-to-merge ]] || fail 'failed merge did not remain ready to retry'

units "$(jq -cn --arg sha "$H1" '{units:[{id:"pr-clean",pr:21,stage:"ready-to-merge",approved_sha:$sha,history:[]}]}')"
: > "$LOG"
land_merge_pr() { printf 'refusing to merge PR #21: pending checks: suite\nrefuse:merge-pr:pending\n' >&2; return 1; }
merge_entry
eval "$real_land_merge_pr"
error_line="$(grep -F 'merge skipped PR#21 (synchronous squash merge failed' "$LOG")"
[[ "$error_line" == *'; class=pending)'* ]] || fail "pending refusal class was absent from the lane log: $error_line"
[[ "$(jq -r '[.units[] | select(.id=="pr-clean") | (.history // [])[] | select(.stage=="merge-refused" and .result=="class=pending")] | length' "$UNITS")" == 1 ]] \
  || fail "pending refusal did not write exactly one history event: $(field pr-clean .history)"
[[ "$(field pr-clean .stage)" == ready-to-merge ]] || fail 'pending refusal incorrectly dispatched repair'

units "$(jq -cn --arg sha "$H1" '{units:[{id:"pr-clean",pr:21,stage:"ready-to-merge",approved_sha:$sha,history:[]}]}')"
: > "$LOG"
land_merge_pr() { printf 'refusing to merge PR #21: PR head commit is over 24 hours old: check the branch is yours, then rebase it\nrefuse:merge-pr:fix\n' >&2; return 1; }
merge_entry
eval "$real_land_merge_pr"
error_line="$(grep -F 'merge skipped PR#21 (synchronous squash merge failed' "$LOG")"
[[ "$error_line" == *'; class=fix)'* ]] || fail "fix refusal class was absent from the lane log: $error_line"
jq -e '.units[0] | .stage == "repair-pending" and .approved_sha == null and (.repair_hint | contains("over 24 hours old")) and .history[-1].stage == "merge-refused" and .history[-1].result == "class=fix"' "$UNITS" >/dev/null \
  || fail "fix refusal was not handed to repair with its reason: $(cat "$UNITS")"

units "$(jq -cn --arg sha "$H1" '{units:[{id:"pr-clean",pr:21,stage:"ready-to-merge",approved_sha:$sha,history:[]}]}')"
: > "$LOG"
land_merge_pr() { printf '%s\n' 'merge-pr: warning: PR #21 changes engine runtime code but has no Live evidence line' 'paired evaluation admission: candidate input is unmeasurable; leave it as an observation' 'refuse:merge-pr:fix' >&2; return 1; }
merge_entry
eval "$real_land_merge_pr"
error_line="$(grep -F 'merge skipped PR#21 (synchronous squash merge failed' "$LOG")"
[[ "$error_line" == *'; class=fix)'* ]] || fail "fix refusal class was absent from the lane log: $error_line"
jq -e '.units[0] | .stage == "repair-pending" and .approved_sha == null and (.repair_hint | contains("paired evaluation admission: candidate input is unmeasurable")) and .history[-1].stage == "merge-refused" and .history[-1].result == "class=fix"' "$UNITS" >/dev/null \
  || fail "fix refusal was not handed to repair with its reason: $(cat "$UNITS")"

units "$(jq -cn --arg sha "$H1" '{units:[{id:"pr-clean",pr:21,stage:"ready-to-merge",approved_sha:$sha,history:[]}]}')"
land_merge_pr() {
  printf '%s\n' \
    'merge-pr: receipt: ci-green 5 checks at 081787c006f6' \
    "refusing to merge PR #21: override hotfix/hf-brief-lint.test.sh: three-way merge conflicts (1 hunk(s)) between the pack copy and the PR's engine/hotfix/hf-brief-lint.test.sh; the pin would refuse every pin after this merge, so resolve the pack copy first; fix: make the PR copy and the pack copy three-way merge, then push" \
    'refuse:merge-pr:fix' >&2
  return 1
}
merge_entry
eval "$real_land_merge_pr"
jq -e '.units[0] | .repair_hint | contains("three-way merge conflicts (1 hunk(s))") and contains("fix: make the PR copy and the pack copy three-way merge, then push")' "$UNITS" >/dev/null \
  || fail "repair hint lost the refusal's corrective action: $(field pr-clean .repair_hint)"

[[ "$(merge_lane_refusal_class $'refuse:merge:head-moved:1111111111111111111111111111111111111111')" == transient ]] \
  || fail 'head-moved was not classified as transient'
[[ "$(merge_lane_refusal_class 'refusal text without a token')" == other ]] \
  || fail 'untagged refusal text was not classified as other'

reset_merge_entry_pr() {
  echo '[]' > "$GH_PR_TABLE"
  GH_HEAD="$1"; GH_STATE=OPEN; GH_MERGE_SHA="$M2"
  gh_pr_open 21 "$1" false "$2" agent/issue-21 '[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"SUCCESS"}]'
  jq -c 'map(if .number == 21 then .files = [{path:"src/merge.ts"}] else . end)' "$GH_PR_TABLE" > "$GH_PR_TABLE.tmp" && mv "$GH_PR_TABLE.tmp" "$GH_PR_TABLE"
  reset_gate_fixture_reads
}

units "$(jq -cn --arg sha "$H1" '{units:[{id:"pr-clean",pr:21,stage:"ready-to-merge",approved_sha:$sha,history:[]}]}')"
: > "$LOG"
merge_lane_record_refusal pr-clean 21 "refuse:merge:head-moved:$H1 is no longer the head, not merged" "$H1"
jq -e --arg head "$H1" '.units[0] | .stage == "parked" and .parked_reason == "merge-head-moved" and .parked_from_stage == "rereview-pending" and .approved_sha == null and .stop_loss_park_head == $head and .history[-1].class == "transient" and .history[-1].cause == "head-moved"' "$UNITS" >/dev/null \
  || fail "a head-moved refusal retried without a fresh review: $(cat "$UNITS")"
stop_loss_unpark_sweep || :
[[ "$(field pr-clean .stage)" == parked ]] || fail 'a head-moved refusal was released while its PR head was unchanged'
reset_merge_entry_pr "$H2" MERGEABLE
stop_loss_unpark_sweep || :
[[ "$(field pr-clean .stage)" == rereview-pending ]] || fail 'a head-moved refusal did not wait for review on the new head'

reset_merge_entry_pr "$H1" MERGEABLE
units "$(jq -cn --arg sha "$H1" '{units:[{id:"pr-clean",pr:21,stage:"ready-to-merge",approved_sha:$sha,history:[]}]}')"
: > "$LOG"
TRANSIENT_RETRY_CALLS="$fixture/transient-retry.calls"; : > "$TRANSIENT_RETRY_CALLS"
land_merge_pr() {
  printf '%s\n' "$2" >> "$TRANSIENT_RETRY_CALLS"
  if (( $(wc -l < "$TRANSIENT_RETRY_CALLS") == 1 )); then
    printf 'refusing to merge PR #21: another lane is rebasing this branch\nrefuse:merge-pr:transient\n' >&2
    return 1
  fi
  return 0
}
merge_entry
jq -e --arg head "$H1" '.units[0] | .stage == "ready-to-merge" and .history[-1].stage == "merge-refused" and .history[-1].class == "transient" and .history[-1].head == $head and .history[-1].retry_attempt == 1' "$UNITS" >/dev/null \
  || fail "a parallel-rebase refusal did not schedule a same-head retry: $(cat "$UNITS")"
merge_entry
[[ "$(wc -l < "$TRANSIENT_RETRY_CALLS")" == 2 && "$(cat "$TRANSIENT_RETRY_CALLS")" == "$H1
$H1" && "$GH_HEAD" == "$H1" && "$(field pr-clean .stage)" == merged ]] \
  || fail "a transient refusal did not merge on the next pass at the unchanged head: calls=$(cat "$TRANSIENT_RETRY_CALLS") head=$GH_HEAD stage=$(field pr-clean .stage) log=$(tail -n 12 "$LOG")"

reset_merge_entry_pr "$H1" MERGEABLE
units "$(jq -cn --arg sha "$H1" '{units:[{id:"pr-clean",pr:21,stage:"ready-to-merge",approved_sha:$sha,history:[]}]}')"
: > "$LOG"
TRANSIENT_BOUND_CALLS="$fixture/transient-bound.calls"; : > "$TRANSIENT_BOUND_CALLS"
land_merge_pr() {
  printf '%s\n' "$2" >> "$TRANSIENT_BOUND_CALLS"
  printf 'refusing to merge PR #21: another lane is rebasing this branch\nrefuse:merge-pr:transient\n' >&2
  return 1
}
merge_entry; merge_entry; merge_entry; merge_entry
jq -e --arg head "$H1" '.units[0] | .stage == "parked" and .parked_reason == "merge-transient-exhausted" and .unpark_condition == "the PR head changes" and .parked_from_stage == "ready-to-merge" and .stop_loss_park_head == $head and (.note | contains("another lane is rebasing")) and .history[-1].retry_attempt == 3 and .history[-1].retry_limit == 3' "$UNITS" >/dev/null \
  || fail "transient refusals did not stop at the bound with their reason: $(cat "$UNITS")"
[[ "$(wc -l < "$TRANSIENT_BOUND_CALLS")" == 3 ]] || fail "a parked transient refusal kept retrying: $(wc -l < "$TRANSIENT_BOUND_CALLS") attempts"
stop_loss_unpark_sweep || :
[[ "$(field pr-clean .stage)" == parked ]] || fail 'a same-head transient park was released without a PR head change'
reset_merge_entry_pr "$H2" MERGEABLE
stop_loss_unpark_sweep || :
[[ "$(field pr-clean .stage)" == ready-to-merge && "$(field pr-clean .stop_loss_park_head)" == null ]] \
  || fail "a transient park did not resume after a new PR head: $(cat "$UNITS")"

reset_merge_entry_pr "$H1" MERGEABLE
units "$(jq -cn --arg sha "$H1" '{units:[{id:"pr-clean",pr:21,stage:"ready-to-merge",approved_sha:$sha,history:[]}]}')"
: > "$LOG"
real_pr_view="$(declare -f pr_view)"
TEST_MERGEABLE=MERGEABLE; CONFLICT_CALLS="$fixture/conflict-merge.calls"; : > "$CONFLICT_CALLS"
pr_view() {
  case "$2" in
    mergeable) printf '%s\n' "$TEST_MERGEABLE" ;;
    headRefOid) printf '%s\n' "$GH_HEAD" ;;
    state) printf '%s\n' "$GH_STATE" ;;
    *) return 1 ;;
  esac
}
land_merge_pr() {
  printf '%s\n' "$2" >> "$CONFLICT_CALLS"
  TEST_MERGEABLE=CONFLICTING
  printf 'refusing to merge PR #21: branch has a real conflict\nrefuse:merge-pr:fix\n' >&2
  return 1
}
merge_entry
jq -e --arg head "$H1" '.units[0] | .stage == "repair-pending" and .merge_rebase_pending == true and .merge_rebase_head == $head and any(.history[]; .stage == "merge-conflict")' "$UNITS" >/dev/null \
  || fail "a real conflict did not wait for its existing rebase path: $(cat "$UNITS")"
merge_entry
[[ "$(wc -l < "$CONFLICT_CALLS")" == 1 && "$(cat "$CONFLICT_CALLS")" == "$H1" && "$(field pr-clean .stage)" == repair-pending ]] \
  || fail 'a real conflict was retried while the PR head was unchanged'
reset_merge_entry_pr "$H2" MERGEABLE
units "$(jq -cn --arg sha "$H2" --arg old "$H1" '{units:[{id:"pr-clean",pr:21,stage:"ready-to-merge",approved_sha:$sha,history:[{stage:"merge-conflict",merge_rebase_head:$old}]}]}')"
TEST_MERGEABLE=MERGEABLE
land_merge_pr() { printf '%s\n' "$2" >> "$CONFLICT_CALLS"; return 0; }
merge_entry
eval "$real_pr_view"
[[ "$(wc -l < "$CONFLICT_CALLS")" == 2 && "$(cat "$CONFLICT_CALLS")" == "$H1
$H2" && "$(field pr-clean .stage)" == merged && "$GH_HEAD" == "$H2" ]] \
  || fail "a real conflict did not resume after a new head: calls=$(cat "$CONFLICT_CALLS") head=$GH_HEAD stage=$(field pr-clean .stage)"

partial_lane_dir="$fixture/partial-engine/mac-autopilot/scheduler.d"
mkdir -p "$partial_lane_dir"
cp "$script_dir/scheduler.d/"{merge-lane.sh,merge-lane-external.sh,ci-stuck-unqueued.sh,merge-live-luna-worker.sh,pr-body.sh,lock-free-calls.sh} "$partial_lane_dir/"
mkdir -p "$fixture/partial-engine/lib.d" && cp "$script_dir/../lib.d/"*.sh "$fixture/partial-engine/lib.d/"
reset_merge_entry_pr "$H1" MERGEABLE
units "$(jq -cn --arg sha "$H1" '{units:[{id:"pr-clean",pr:21,stage:"ready-to-merge",approved_sha:$sha,history:[]}]}')"
: > "$LOG"
(
  unset -f redact_secret_text slow_call_yield
  source "$partial_lane_dir/merge-lane.sh"
  land_merge_pr() { printf 'token=fixture_secret_value'; return 1; }
  merge_entry
)
error_line="$(grep -F 'merge skipped PR#21 (synchronous squash merge failed' "$LOG")"
[[ "$error_line" == *'[redaction failed]'* ]] || fail "missing redaction helper was not reported: $error_line"
[[ "$error_line" != *fixture_secret_value* ]] || fail 'merge error leaked a token without the redaction helper'
[[ "$(field pr-clean .stage)" == ready-to-merge ]] || fail 'failed merge without redaction did not remain ready to retry'

# Paused: already-dispatched units still merge. A pass already in progress: skipped, not doubled.
units "$(jq -cn --arg sha "$H1" '{units:[{id:"pr-clean",pr:21,stage:"ready-to-merge",approved_sha:$sha,history:[]}]}')"
GH_MERGES=(); : > "$LOG"; : > "$fixture/PAUSE"
PAUSE_FILE="$fixture/PAUSE" merge_entry
[[ "${GH_MERGES[0]:-}" == *"pr merge 21"* && "$(field pr-clean .stage)" == merged ]] || fail 'a paused --merge did not merge its already-dispatched unit'
rm -f "$fixture/PAUSE"
( exec 8>"$A/.merge-lane.lock"; flock -x 8; merge_entry; [[ ${#GH_MERGES[@]} == 0 ]] ) || fail '--merge ran a pass while another pass held the merge lock'
grep -Fq 'merge lane busy' "$LOG" || fail 'the skipped pass was not logged'
build_state="$fixture/build-state"
old_tmp="$fixture/shared-tmp"
mkdir -p "$old_tmp"
: > "$old_tmp/.merge-lane.lock"
chmod 000 "$old_tmp/.merge-lane.lock"
(
  unset A
  TMPDIR="$old_tmp"
  ZF_STATE_DIR="$build_state"
  MERGE_LANE_WAIT=0
  run_merge_lane_pass() { : > "$fixture/build-self-check-ran"; }
  run_merge_lane_guarded
) || fail 'build self-check could not acquire its lock with A unset and the old shared lock unwritable'
[[ -f "$build_state/.merge-lane.lock" ]] || fail 'build self-check did not lock under its own state dir'
[[ -f "$fixture/build-self-check-ran" ]] || fail 'build self-check did not run after acquiring its lock'
printf 'ok - --merge: merges a CLEAN PR with the budget spent, no lock held, no work started, skips a busy lane\n'
