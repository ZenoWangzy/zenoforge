#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/closed-pr-redo"
mkdir -p "$fixture/repo" "$fixture/sup/autopi/alerts"
cp "$SCRIPT_DIR/mac-autopilot/config.template.json" "$fixture/sup/autopi/config.json"
printf '%s\n' '{"workers":[]}' > "$fixture/sup/autopi/workers.json"
export AUTOPI_TEST_LIBRARY_ONLY=true MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/sup" MAC_AUTOPILOT_RUNTIME_DIR="$fixture/sup/autopi"
source "$SCRIPT_DIR/mac-autopilot/scheduler.sh"
SCHED_LOCK_HELD=true
UNITS="$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
STAMP=2026-12-13T03:09:00Z
state_reads="$fixture/pr-state-reads"
tick_prs() { printf '[]\n'; }
declare -A pr_states=([900]=CLOSED [901]=OPEN [903]=CLOSED [904]=MERGED [905]=CLOSED [906]=CLOSED)
pr_view() { [[ "${2:-}" == state ]] || return 1; printf '%s\n' "$1" >> "$state_reads"; [[ -n "${pr_states[$1]:-}" ]] || return 1; printf '%s\n' "${pr_states[$1]}"; }
gh_calls="$fixture/gh-calls"; recut_calls="$fixture/recut-calls"; completed_recuts="$fixture/completed-recuts"; : > "$gh_calls"; : > "$recut_calls"
mkdir -p "$completed_recuts"
gh() { printf '%s\n' "$*" >> "$gh_calls"; return 0; }
cancel_unit_runs() { :; }
scheduler_route_to_recut() {
  local issue="$1" child
  child="$((issue + 10000))"
  printf '%s\n' "$issue" >> "$recut_calls"
  jq -cn --argjson child "$child" '{state:"released",recut_children:[$child]}' > "$completed_recuts/$issue.json"
}
closed_unit_route() { return 3; }
scheduler_issue_state() {
  if [[ -s "$completed_recuts/$1.json" ]]; then cat "$completed_recuts/$1.json"; else printf '%s\n' '{"state":"ready-for-agent"}'; fi
}
jq -cn --argjson tokens "$((TOKEN_PARK_HARD_TOKENS + 1))" '{units:[
  {id:"issue-900",issue:900,pr:900,lane:"pr",branch:"agent/issue-900",stage:"closed",task:"old task",reviewed_sha:"old",reviewed_pr_head:"old",review_sha:"old",approved_sha:"old",ci_ready_sha:"old",ci_rerun_sha:"old",conflict_update_head:"old",merge_sweep_head:"old",self_check_sha:"old",handoff_worktree_sha:"old",handoff_start_ref:"old",parked_reason:"token-hard-park",unpark_condition:"never: no ruling refills a unit past the hard token line",history:[{stage:"review-request-changes"},{stage:"pr-closed"}]},
  {id:"issue-901",pr:901,lane:"pr",branch:"agent/issue-901",stage:"supervisor-review",task:"open task",history:[{stage:"review-request-changes"}]},
  {id:"issue-904",pr:904,lane:"pr",branch:"agent/issue-904",stage:"supervisor-review",task:"merged task",history:[{stage:"review-request-changes"}]},
  {id:"issue-902",pr:902,lane:"pr",branch:"agent/issue-902",stage:"supervisor-review",task:"retry task",history:[{stage:"review-request-changes"}]},
  {id:"issue-903",pr:903,lane:"pr",branch:"agent/issue-903",stage:"supervisor-review",task:"arbiter task",history:[{stage:"review-request-changes"}]},
  {id:"issue-905",issue:905,pr:905,lane:"pr",branch:"agent/issue-905",stage:"closed",task:"past hard line",spend_runs:[{fresh_tokens:$tokens}],history:[{stage:"token-park",result:"hard: previous park"},{stage:"pr-closed"}]},
  {id:"issue-906",issue:906,pr:906,lane:"pr",branch:"agent/issue-906",stage:"closed",task:"arbiter past hard line",spend_runs:[{fresh_tokens:$tokens}],parked_reason:"token-hard-park",unpark_condition:"never: no ruling refills a unit past the hard token line",history:[{stage:"pr-closed"}]}
]}' > "$UNITS"
rule_entry issue-900 requeue "redo closed PR" "" "" "" "" apply false
jq -e '
  .units[] | select(.id == "issue-900") as $u
  | $u.pr == null and $u.stage == "implement-pending"
    and ($u.branch | startswith("agent/issue-900-fresh-"))
    and ($u.task | contains("PR #900 已关闭未合并，从当前 main 重做"))
    and any($u.history[]; .stage == "supervisor-redo-from-main")
    and (["reviewed_sha","reviewed_pr_head","review_sha","approved_sha","conflict_update_head","merge_sweep_head","self_check_sha"] | all(. as $k | ($u | has($k) | not)))
    and ([($u | keys[]) | select((startswith("ci_") and endswith("_sha")) or startswith("handoff_"))] | length == 0)
    and ($u | has("parked_reason") | not)
    and ($u | has("unpark_condition") | not)
' "$UNITS" >/dev/null || { echo 'FAIL: a closed unmerged PR did not restart from main with stale snapshots cleared' >&2; exit 1; }
rule_entry issue-901 requeue "resume open PR" "" "" "" "" apply false
jq -e '.units[] | select(.id == "issue-901") | .stage == "repair-pending" and .pr == 901' "$UNITS" >/dev/null || { echo 'FAIL: an open PR requeue left its repair route' >&2; exit 1; }
rule_entry issue-904 requeue "resume merged PR" "" "" "" "" apply false
jq -e '.units[] | select(.id == "issue-904") | .stage == "repair-pending" and .pr == 904' "$UNITS" >/dev/null || { echo 'FAIL: a merged PR requeue changed its existing route' >&2; exit 1; }
rule_check_output="$fixture/rule-check-output"
rc=0; rule_entry issue-905 requeue "fixture ruling" "" "" "" "" check false >"$rule_check_output" 2>&1 || rc=$?
[[ "$rc" != 0 ]] || { echo 'FAIL: --rule-check accepted a requeue past the hard token line' >&2; exit 1; }
grep -Fq "hard token line $TOKEN_PARK_HARD_TOKENS" "$rule_check_output" || { echo 'FAIL: --rule-check did not name the hard token line' >&2; exit 1; }
grep -Fq "$((TOKEN_PARK_HARD_TOKENS + 1)) lifetime fresh tokens" "$rule_check_output" || { echo 'FAIL: --rule-check did not name the unit spend' >&2; exit 1; }
grep -Fq 'hold.sh --rule issue-905 --recut --comment <id>' "$rule_check_output" || { echo 'FAIL: --rule-check did not direct the caller to recut' >&2; exit 1; }
rule_apply_output="$fixture/rule-apply-output"
rc=0; rule_entry issue-905 requeue "fixture ruling" "" "" "" "" apply false >"$rule_apply_output" 2>&1 || rc=$?
[[ "$rc" != 0 ]] || { echo 'FAIL: --rule applied a requeue past the hard token line' >&2; exit 1; }
grep -Fq 'hold.sh --rule issue-905 --recut --comment <id>' "$rule_apply_output" || { echo 'FAIL: --rule did not direct the caller to recut' >&2; exit 1; }
jq -e '.units[] | select(.id == "issue-905") | .stage == "closed" and .branch == "agent/issue-905" and .pr == 905' "$UNITS" >/dev/null || { echo 'FAIL: a refused rule changed the over-limit unit' >&2; exit 1; }
report="supervise-issue-903-redo.md"
printf 'ACTION: requeue\nREASON: redo after PR close\nGUIDANCE: use current main\nREJECTED:\n- none\n' > "$MAC_AUTOPILOT_SUPERVISOR_DIR/$report"
set_unit issue-903 "$(hist supervisor-arbiter 'dispatched to profile terra') | .supervise_report=$(js "$report")"
started="$(jqf -r --arg id issue-903 '[.units[] | select(.id==$id)][0].history[-1].at' "$UNITS")"
jq -cn --arg report "$report" --arg started "$started" \
  '{workers:[{pid:99999999,unit:"issue-903",type:"supervise",report:$report,started:$started,model:"profile:terra"}]}' > "$WORKERS"
harvest_supervisor_arbiter "$(jqf -cn --arg unit issue-903 --arg report "$report" --arg started "$started" '{pid:99999999,unit:$unit,type:"supervise",log:"supervise-issue-903.worker.log",report:$report,started:$started,model:"profile:terra"}')"
jq -e '.units[] | select(.id == "issue-903") | .stage == "implement-pending" and .pr == null and (.branch | startswith("agent/issue-903-fresh-")) and any(.history[]; .stage == "supervisor-redo-from-main")' "$UNITS" >/dev/null || { echo 'FAIL: the arbiter consumer did not redo a closed PR from main' >&2; exit 1; }
rc=0; rule_entry issue-902 requeue "retry unreadable PR" "" "" "" "" apply false >/dev/null 2>&1 || rc=$?
: > "$recut_calls"; : > "$gh_calls"
supervisor_requeue_unit issue-906 requeue "resume the closed PR" null || { echo 'FAIL: an over-limit arbiter requeue did not complete its stop-loss disposition' >&2; exit 1; }
[[ "$(cat "$recut_calls")" == 906 ]] || { echo 'FAIL: an over-limit arbiter requeue did not take the hard stop-loss recut path' >&2; exit 1; }
jq -e '.units[] | select(.id == "issue-906") | .stage == "closed" and .branch == "agent/issue-906" and .task == "arbiter past hard line" and .history[-1].stage == "supervisor-budget-recut" and any(.history[]; .stage == "token-park" and (.result | startswith("hard"))) and all(.history[]; .stage != "supervisor-redo-from-main") and (has("parked_reason") | not) and (has("unpark_condition") | not)' "$UNITS" >/dev/null || { echo 'FAIL: hard stop-loss did not recut without redoing or retaining park fields' >&2; exit 1; }
[[ "$rc" != 0 ]] && jq -e '.units[] | select(.id == "issue-902") | .stage == "supervisor-review" and .pr == 902' "$UNITS" >/dev/null || { echo 'FAIL: an unreadable PR state was guessed during requeue' >&2; exit 1; }
: > "$state_reads"
retire_landed_pr_units
! grep -Fxq 900 "$state_reads" || { echo 'FAIL: retire_landed_pr_units selected the closed PR after its redo' >&2; exit 1; }
printf 'ok - hold-rule and arbiter requeue closed PRs from main; open and merged PRs keep their repair route; unreadable state retries; retired selection drops the old PR (rc=0)\n'
