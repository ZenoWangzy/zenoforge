#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/reviewer-final-fix"
sup="$fixture/supervisor"
mkdir -p "$sup/autopi/alerts" "$fixture/repo"
jq '.auto_merge = false | .precheck = false' "$script_dir/config.template.json" > "$sup/autopi/config.json"
printf '%s\n' '{"units":[]}' > "$sup/autopi/units.json"
printf '%s\n' '{"workers":[]}' > "$sup/autopi/workers.json"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$sup" MAC_AUTOPILOT_RUNTIME_DIR="$sup/autopi"
export REQUIRED_PR_CHECKS_FILE="$fixture/required-pr-checks.json"
printf '%s\n' '{"required":[],"current_regression":"","legacy_regression":[]}' > "$REQUIRED_PR_CHECKS_FILE"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$script_dir/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
SCHED_LOCK_HELD=true
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid

fail() { printf 'reviewer-final-fix.test.sh: %s\n' "$*" >&2; tail -n 15 "$fixture/log" >&2 || :; exit 1; }
field() { jq -r ".units[0] | $1" "$UNITS"; }

fixture_clone="$fixture/wt"
git init -q -b main "$fixture_clone"
echo base > "$fixture_clone/f.txt"; git -C "$fixture_clone" add f.txt; git -C "$fixture_clone" commit -qm base
git -C "$fixture_clone" update-ref refs/remotes/origin/main HEAD
git -C "$fixture_clone" checkout -q -b agent/issue-9
echo one >> "$fixture_clone/f.txt"; git -C "$fixture_clone" commit -qam one; H1="$(git -C "$fixture_clone" rev-parse HEAD)"
echo two >> "$fixture_clone/f.txt"; git -C "$fixture_clone" commit -qam two; H2="$(git -C "$fixture_clone" rev-parse HEAD)"
echo three >> "$fixture_clone/f.txt"; git -C "$fixture_clone" commit -qam three; H3="$(git -C "$fixture_clone" rev-parse HEAD)"

rc='{"stage":"review-request-changes","result":"x"}'
ok='{"stage":"review-approve","result":"x"}'
delivered() { printf '{"stage":"repair-delivered","head_class":"changed","head":"%s"}' "$1"; }
unit() { jq -cn --argjson h "[$1]" --argjson extra "${2:-{\}}" '{history:$h} + $extra'; }

! final_fix_due "$(unit "$rc")" || fail 'the first request-changes must stay with the implementer'
final_fix_due "$(unit "$rc,$(delivered "$H2"),$rc")" || fail 'the second request-changes must go to the reviewer'
final_fix_due "$(unit "$rc,$ok,$rc")" || fail 'the count covers the whole life of the unit'
! final_fix_due "$(unit "$rc,$rc,$rc")" || fail 'a third request-changes must keep the arbiter route'
! final_fix_due "$(unit "$rc,$rc,$ok,{\"stage\":\"ci-red\"}")" || fail 'a CI red after the final approval must use the implementer'
! final_fix_due "$(unit "$rc,$rc" '{"merge_rebase_pending":true}')" || fail 'a rebase repair must keep its own route'
[[ "$(final_fix_delivered_head "$(unit "$rc,$rc,$(delivered "$H2")")")" == "$H2" ]] || fail 'the delivered final fix was not found'
[[ -z "$(final_fix_delivered_head "$(unit "$rc,$(delivered "$H2")")")" ]] || fail 'the first repair must still be reviewed'
[[ -z "$(final_fix_delivered_head "$(unit "$rc,$rc,{\"stage\":\"repair-no-push\"}")")" ]] || fail 'a repair without a push is not a final fix'
[[ "$(final_fix_delivered_head "$(unit "$rc,$rc,$ok,{\"stage\":\"ci-red\"},$(delivered "$H3")")")" == "$H3" ]] || fail 'a CI repair after the final approval must not reopen the review'

dispatched="$fixture/dispatched"
footprint_waiters_revalidate() { :; }
dispatch_live_prime() { :; }
tick_prs_changed() { :; }
tick_prs_prime() { :; }
dispatch_capacity_free() { return 0; }
dispatch_why_load() { :; }
dispatch_why() { :; }
advisor_harvest() { :; }
advisor_dispatch_or_route() { printf 'advisor\n' >> "$dispatched"; }
dispatch_order() { jq -c '.units[]' "$UNITS"; }
paused_midrun() { return 1; }
unit_blocked_run_dep() { return 1; }
token_spend_gate() { return 0; }
ticket_budget_reason() { return 0; }
room_for() { return 0; }
footprint_room() { return 0; }
no_finding_repair_route() { :; }
pr_branch_writer_gate_for_branch() { return 0; }
draft_ci_proof_pending() { return 1; }
pre_dispatch_pr_admission() { printf '%s' "$fixture_clone"; }
human_feedback_block() { :; }
repair_demote() { :; }
tick_pr_head() { printf '%s' "$PR_HEAD"; }
unit_review_target() { printf '%s %s\n' "$PR_HEAD" "$PR_HEAD"; }
verify_handoff_delivery() { return 0; }
review_conflict_to_repair() { return 1; }
ensure_clone() { printf '%s' "$fixture_clone"; }
checkout_pr_head() { return 0; }
post_approved_status() { printf 'status %s\n' "$2" >> "$dispatched"; }
pick() { PICK_MODEL=implementer; PICK_EFFORT=high; PICK_PROVIDER=codex; PICK_HARD=true; PICK_REASON=configured; PICK_ROUTE_PROVIDER=codex; }
pick_review_for_unit() { PICK_MODEL=reviewer; PICK_EFFORT=high; PICK_PROVIDER=claude; }
dispatch_if_room() {
  printf '%s %s %s\n' "$2" "$6" "${17:-}" >> "$dispatched"
  printf '%s' "$8" > "$fixture/prompt"
}

run() {
  jq -n --argjson h "[$2]" --arg stage "$1" --arg head "$H1" --arg report "${4:-impl-9.md}" \
    '{units:[{id:"issue-9",issue:9,pr:9,lane:"pr",branch:"agent/issue-9",stage:$stage,title:"fixture",reviewed_sha:$head,reviewed_pr_head:$head,review_report:"review-9.md",implementation_report:$report,history:$h}]}' > "$UNITS"
  PR_HEAD="$3"
  : > "$dispatched"; : > "$fixture/prompt"
  dispatch_pending false >> "$fixture/log" 2>&1
}
printf '# Review\n\nVERDICT: NOT_READY\n' > "$sup/review-9.md"
cat > "$sup/impl-9.md" <<'REPORT'
## decision-log
Kept the fixture small.
Next lever: none
## how
Changed f.txt.
## why
The ticket #9 asks for it.
REPORT

run repair-pending "$rc" "$H1"
[[ "$(cat "$dispatched")" == 'repair implementer true' || "$(cat "$dispatched")" == 'repair implementer '* ]] || fail "first repair went to: $(cat "$dispatched")"
grep -q '最后一次返修' "$fixture/prompt" && fail 'the first repair prompt must not announce the final fix'

run repair-pending "$rc,$(delivered "$H1"),$rc" "$H1"
[[ "$(cat "$dispatched")" == 'repair reviewer reviewer-final-fix' ]] || fail "final fix went to: $(cat "$dispatched")"
grep -q '最后一次返修' "$fixture/prompt" || fail 'the reviewer was not told that no review follows'

run repair-pending "$rc,$(delivered "$H1"),$rc,$(delivered "$H1"),$rc" "$H1"
[[ "$(cat "$dispatched")" == advisor ]] || fail "a third rejection went to: $(cat "$dispatched")"

run rereview-pending "$rc,$(delivered "$H2")" "$H2"
[[ "$(cat "$dispatched")" == 'rereview reviewer'* ]] || fail "the first repair was not reviewed again: $(cat "$dispatched")"

run rereview-pending "$rc,$rc,$(delivered "$H2")" "$H3"
[[ "$(field .stage)" == ready-to-merge && "$(field .approved_sha)" == "$H3" && "$(field .reviewed_sha)" == "$H3" ]] || fail "the final fix was not approved: $(field '[.stage,.approved_sha] | tojson')"
[[ "$(field '.history[-1].stage')" == review-approve && "$(field '.history[-1].final_fix')" == true ]] || fail 'the approval does not name the final fix'
[[ "$(cat "$dispatched")" == "status $H3" ]] || fail "the final fix was reviewed again: $(cat "$dispatched")"

run rereview-pending "$rc,$rc,$(delivered "$H3")" "$H2"
[[ "$(field .stage)" == rereview-pending && "$(cat "$dispatched")" == 'rereview reviewer'* ]] || fail 'a head that lacks the final fix was approved'

run rereview-pending "$rc,$rc,$(delivered "$H2")" "$H2" missing.md
[[ "$(field .stage)" == rereview-pending && "$(cat "$dispatched")" == 'rereview reviewer'* ]] || fail 'a final fix without an implementation report was approved'

run rereview-pending "$rc,$rc,$(delivered "$H1")" "$H1"
[[ "$(field .stage)" != ready-to-merge ]] || fail 'an unchanged head was approved'

echo 'reviewer-final-fix.test.sh: ok'
