#!/usr/bin/env bash
# Size admission cuts a ticket at 80% of the limit by estimate, and counts fixture JSON only past 500 lines.
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/size-admission-estimate"
sup="$fixture/supervisor"
mkdir -p "$sup/autopi/alerts" "$fixture/repo"
jq '.auto_merge = false | .advisor = false | .precheck = false' "$script_dir/config.template.json" > "$sup/autopi/config.json"
echo '{"units":[]}' > "$sup/autopi/units.json"
echo '{"workers":[]}' > "$sup/autopi/workers.json"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$sup" MAC_AUTOPILOT_RUNTIME_DIR="$sup/autopi"
export REQUIRED_PR_CHECKS_FILE="$fixture/required-pr-checks.json"
printf '%s\n' '{"required":[],"current_regression":"","legacy_regression":[]}' > "$REQUIRED_PR_CHECKS_FILE"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$script_dir/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

fail() { echo "size-admission-estimate.test.sh: $*" >&2; exit 1; }
tab() { printf '%s\t0\t%s\n' "$1" "$2"; }

# Fixture JSON is free up to 500 lines and counts in full above that; source lines always count.
[[ "$({ tab 100 a/src/x.ts; tab 500 a/tests/fixtures/big.json; } | changed_lines_count)" == 100 ]] || fail 'a 500-line fixture was counted'
[[ "$({ tab 100 a/src/x.ts; tab 300 a/test/fixtures/a.json; tab 201 a/fixtures/b.json; } | changed_lines_count)" == 601 ]] || fail 'fixtures past 500 lines were not counted in full'
[[ "$({ tab 40 a/src/fixtures.ts; } | changed_lines_count)" == 40 ]] || fail 'a non-JSON file named fixtures was dropped'

# A ticket estimated past 80% of the limit is sent to recut at write-start, with the 80% line as the limit; the limit itself stays for diffs and waivers.
SIZE_ADMISSION_LINES=800; TICK_DISPATCH_LOCAL_REFILL=false
rejects=0 rejected_lines='' rejected_limit='' rejected_reason='' rejected_actual=''
test_refused_write_start_preserves_size_recut_pending() {
  printf '%s\n' 'case test_refused_write_start_preserves_size_recut_pending'
  printf '%s\n' '{"units":[{"id":"refused-pending","stage":"implement-pending","size_recut_pending":true,"size_waiver":{"max_lines":1000}}]}' > "$UNITS"
  SCHED_LOCK_HELD=true
  SIZE_ADMISSION_LINES=640; write_status=0
  size_admission_write_start refused-pending "" '{"id":"refused-pending","stage":"implement-pending","size_recut_pending":true,"estimated_changed_lines":1001,"size_waiver":{"max_lines":1000}}' \
    || write_status=$?
  [[ "$write_status" != 0 ]] || fail 'an oversized waived write was admitted'
  jq -e '.units[] | select(.id=="refused-pending") | .size_recut_pending == true' "$UNITS" >/dev/null \
    || fail 'a refused write cleared size_recut_pending'
  SCHED_LOCK_HELD=false
  SIZE_ADMISSION_LINES=800
}
test_refused_write_start_preserves_size_recut_pending
size_admission_reject() { rejects=$((rejects + 1)); rejected_lines="$2"; rejected_limit="$9"; rejected_reason="$4"; rejected_actual="$7"; return 1; }
ws() { rejects=0; size_admission_write_start u "" "{\"id\":\"u\",\"estimated_changed_lines\":$1${2:+,$2}}" || :; }
ws 640; [[ "$rejects" == 0 ]] || fail 'an estimate at 80% of the limit was refused'
ws 641; [[ "$rejects" == 1 && "$rejected_lines" == 641 && "$rejected_limit" == 640 ]] || fail "an estimate of 641 was not refused at the 640 line (rejects=$rejects lines=$rejected_lines limit=$rejected_limit)"
rejects=0; size_admission_write_start u "" '{"id":"u","estimated_changed_lines":null}' || :; [[ "$rejects" == 0 ]] || fail 'a null estimate was refused'
ws 700 '"size_waiver":{"max_lines":1000}'; [[ "$rejects" == 0 ]] || fail 'a waived ticket was cut at 80% of the configured limit'
ws 1001 '"size_waiver":{"max_lines":1000}'; [[ "$rejects" == 1 && "$rejected_limit" == 1000 ]] || fail 'a waived ticket was not refused at its waiver'
test_admitted_size_waiver_clears_size_recut_pending() {
  printf '%s\n' 'case test_admitted_size_waiver_clears_size_recut_pending'
  printf '%s\n' '{"units":[{"id":"waived-pending","stage":"implement-pending","size_recut_pending":true,"size_waiver":{"max_lines":1000}}]}' > "$UNITS"
  SCHED_LOCK_HELD=true
  SIZE_ADMISSION_LINES=640; rejects=0
  size_admission_write_start waived-pending "" '{"id":"waived-pending","size_recut_pending":true,"estimated_changed_lines":700,"size_waiver":{"max_lines":1000}}' \
    || fail 'a write admitted under its size waiver was refused'
  [[ "$rejects" == 0 ]] || fail 'a write admitted under its size waiver was also refused'
  jq -e '.units[] | select(.id=="waived-pending") | (has("size_recut_pending") | not)' "$UNITS" >/dev/null \
    || fail 'an admitted waived write retained size_recut_pending'
  SCHED_LOCK_HELD=false
}
pr_worktree="$fixture/pr-worktree"
mkdir -p "$pr_worktree/src"
command git init -q -b main "$pr_worktree"
command git -C "$pr_worktree" -c user.name=fixture -c user.email=fixture@example.invalid commit -q --allow-empty -m base
pr_base="$(command git -C "$pr_worktree" rev-parse HEAD)"
command git -C "$pr_worktree" update-ref refs/remotes/origin/main "$pr_base"
seq 1 237 | sed 's/^/line-/' > "$pr_worktree/src/change.ts"
command git -C "$pr_worktree" add src/change.ts
command git -C "$pr_worktree" -c user.name=fixture -c user.email=fixture@example.invalid commit -q -m change
test_existing_pr_actual_237_under_limit() {
  printf '%s\n' 'case existing_pr_actual_237_under_limit'
  printf '%s\n' '{"units":[{"id":"pr-small","stage":"implement-pending","size_recut_pending":true}]}' > "$UNITS"
  SCHED_LOCK_HELD=true
  SIZE_ADMISSION_LINES=640; rejects=0; rejected_lines=''; rejected_limit=''
  size_admission_write_start pr-small "$pr_worktree" '{"id":"pr-small","stage":"implement-pending","pr":77,"size_recut_pending":true,"estimated_changed_lines":950}' \
    || fail 'an existing PR with a readable under-limit diff was not admitted'
  [[ "$rejects" == 0 ]] || fail "an existing PR with a readable 237-line diff was refused (lines=$rejected_lines limit=$rejected_limit)"
  jq -e '.units[] | select(.id=="pr-small") | (has("size_recut_pending") | not)' "$UNITS" >/dev/null \
    || fail 'an admitted PR diff retained size_recut_pending'
  SCHED_LOCK_HELD=false
}
test_no_pr_estimate_950_uses_estimate_path() {
  printf '%s\n' 'case no_pr_estimate_950_uses_estimate_path'
  SIZE_ADMISSION_LINES=640; rejects=0; rejected_lines=''; rejected_limit=''; rejected_reason=''
  size_admission_write_start no-pr "$pr_worktree" '{"id":"no-pr","estimated_changed_lines":950}' || :
  [[ "$rejects" == 1 && "$rejected_lines" == 950 && "$rejected_limit" == 512 && "$rejected_reason" == 'write-start (estimate)' ]] \
    || fail "a unit without a PR did not follow the estimate path (rejects=$rejects lines=$rejected_lines limit=$rejected_limit reason=$rejected_reason)"
}
test_no_pr_split_admission_keeps_small_actual_diff() {
  printf '%s\n' 'case no_pr_split_admission_keeps_small_actual_diff'
  printf '%s\n' '{"units":[{"id":"no-pr-split","stage":"implement-pending","size_recut_pending":true,"history":[{"stage":"size-split-admitted","result":"split slice"}]}]}' > "$UNITS"
  SCHED_LOCK_HELD=true
  SIZE_ADMISSION_LINES=640; rejects=0; rejected_lines=''; rejected_limit=''
  size_admission_write_start no-pr-split "$pr_worktree" '{"id":"no-pr-split","stage":"implement-pending","size_recut_pending":true,"estimated_changed_lines":950}' \
    || fail 'a previously admitted split with a readable small diff was refused'
  [[ "$rejects" == 0 ]] || fail "a previously admitted split with a readable small diff was refused (lines=$rejected_lines limit=$rejected_limit)"
  jq -e '.units[] | select(.id=="no-pr-split") | (has("size_recut_pending") | not)' "$UNITS" >/dev/null \
    || fail 'an admitted split retained size_recut_pending'
  SCHED_LOCK_HELD=false
}
test_pr_unreadable_diff_uses_estimate_path() {
  printf '%s\n' 'case pr_unreadable_diff_uses_estimate_path'
  mkdir -p "$fixture/unreadable-pr"
  SIZE_ADMISSION_LINES=640; rejects=0; rejected_lines=''; rejected_limit=''; rejected_reason=''
  size_admission_write_start pr-unreadable "$fixture/unreadable-pr" '{"id":"pr-unreadable","pr":79,"estimated_changed_lines":950}' || :
  [[ "$rejects" == 1 && "$rejected_lines" == 950 && "$rejected_limit" == 512 && "$rejected_reason" == 'write-start (estimate)' ]] \
    || fail "an unreadable PR diff did not follow the estimate path (rejects=$rejects lines=$rejected_lines limit=$rejected_limit reason=$rejected_reason)"
}
test_existing_pr_actual_700_over_limit_is_refused() {
  printf '%s\n' 'case existing_pr_actual_700_over_limit_is_refused'
  seq 1 700 | sed 's/^/line-/' > "$pr_worktree/src/change.ts"
  command git -C "$pr_worktree" add src/change.ts
  command git -C "$pr_worktree" -c user.name=fixture -c user.email=fixture@example.invalid commit -q -m oversized
  SIZE_ADMISSION_LINES=640; rejects=0; rejected_lines=''; rejected_limit=''; rejected_reason=''; rejected_actual=''
  size_admission_write_start pr-large "$pr_worktree" '{"id":"pr-large","pr":78,"estimated_changed_lines":950}' || :
  [[ "$rejects" == 1 && "$rejected_lines" == 700 && "$rejected_limit" == 640 && "$rejected_reason" == 'write-start (diff)' && "$rejected_actual" == 700 ]] \
    || fail "an existing PR with a 700-line diff was not refused by its actual diff (rejects=$rejects lines=$rejected_lines limit=$rejected_limit reason=$rejected_reason actual=$rejected_actual)"
}
test_existing_pr_actual_237_under_limit
test_admitted_size_waiver_clears_size_recut_pending
test_no_pr_estimate_950_uses_estimate_path
test_no_pr_split_admission_keeps_small_actual_diff
test_pr_unreadable_diff_uses_estimate_path
test_existing_pr_actual_700_over_limit_is_refused
# Two rechecks of one unit at one head in one pass: one gh read, at most one fetch, one footprint write (units.json is the stub's state).
calls="$fixture/recheck.calls"; : > "$calls"
echo '{"units":[{"id":"issue-7","pr":77,"stage":"implement-pending"}]}' > "$UNITS"
gh() { echo gh >> "$calls"; printf '[{"filename":"a/src/x.ts"}]\n'; }
git() { if [[ "$3" == fetch ]]; then echo fetch >> "$calls"; return 0; fi; case "$3" in merge-base) echo abc ;; diff) printf '100\t0\ta/src/x.ts\n' ;; esac; }
set_unit() { echo "set $1" >> "$calls"; jq --arg id "$1" "(.units[] |= (if .id==\$id then ($2) else . end))" "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"; }
pass_recheck() { local -A TICK_SIZE_RECHECK_MEMO=(); local TICK_SIZE_RECHECK_PASS=true; size_admission_recheck issue-7 "$fixture/repo" feat ctx 0123456789012345678901234567890123456789 false; size_admission_recheck issue-7 "$fixture/repo" feat ctx 0123456789012345678901234567890123456789 false; }
pass_recheck || fail 'a recheck in a pass failed'
[[ "$(grep -c '^gh$' "$calls")" == 1 ]] || fail "a repeated recheck of one unit and head read gh $(grep -c '^gh$' "$calls") times"
[[ "$(grep -c '^fetch$' "$calls")" -le 1 ]] || fail 'a repeated recheck of one unit and head fetched more than once'
[[ "$(grep -c '^set ' "$calls")" == 1 ]] || fail "an unchanged footprint was written again ($(grep -c '^set ' "$calls") writes)"
unset -f gh git set_unit pass_recheck

# A split leaves its parent in its delivery state (no tracker move): the parent delivers its own first slice, so a split never leaves a childless tracker.
gh() {
  case "$1 $2" in
    "issue list") printf '[]\n' ;;
    *) return 1 ;;
  esac
}
scheduler_auto_filed_issue_create() { echo "https://github.com/o/r/issues/41"; }
unit_field() { echo t; }
hist() { echo '{}'; }
set_unit() { :; }
say() { :; }
transitions='' supervisor_msg=''
scheduler_issue_transition() { transitions="$1|$2|$3|$4"; return "${TRANSITION_RC:-0}"; }
to_supervisor() { supervisor_msg="$1|$2"; }
printf 'slice report\n' > "$fixture/split-report"
split_followup_issue issue-40 40 50 'SPLIT: the rest' "$fixture/split-report"
[[ -z "$transitions" ]] || fail "a split moved the parent to tracker with no children ($transitions)"
echo "size-admission-estimate.test.sh: all assertions passed"
