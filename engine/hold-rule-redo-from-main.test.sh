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
UNITS="$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
STAMP=2026-12-13T03:09:00Z
state_reads="$fixture/pr-state-reads"
tick_prs() { printf '[]\n'; }
declare -A pr_states=([900]=CLOSED [901]=OPEN [903]=CLOSED [904]=MERGED)
pr_view() { [[ "${2:-}" == state ]] || return 1; printf '%s\n' "$1" >> "$state_reads"; [[ -n "${pr_states[$1]:-}" ]] || return 1; printf '%s\n' "${pr_states[$1]}"; }
closed_unit_route() { return 3; }
scheduler_issue_state() { printf '%s\n' '{"state":"ready-for-agent"}'; }
jq -cn '{units:[
  {id:"issue-900",issue:900,pr:900,lane:"pr",branch:"agent/issue-900",stage:"closed",task:"old task",reviewed_sha:"old",reviewed_pr_head:"old",review_sha:"old",approved_sha:"old",ci_ready_sha:"old",ci_rerun_sha:"old",conflict_update_head:"old",merge_sweep_head:"old",self_check_sha:"old",handoff_worktree_sha:"old",handoff_start_ref:"old",history:[{stage:"review-request-changes"},{stage:"pr-closed"}]},
  {id:"issue-901",pr:901,lane:"pr",branch:"agent/issue-901",stage:"supervisor-review",task:"open task",history:[{stage:"review-request-changes"}]},
  {id:"issue-904",pr:904,lane:"pr",branch:"agent/issue-904",stage:"supervisor-review",task:"merged task",history:[{stage:"review-request-changes"}]},
  {id:"issue-902",pr:902,lane:"pr",branch:"agent/issue-902",stage:"supervisor-review",task:"retry task",history:[{stage:"review-request-changes"}]},
  {id:"issue-903",pr:903,lane:"pr",branch:"agent/issue-903",stage:"supervisor-review",task:"arbiter task",history:[{stage:"review-request-changes"}]}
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
' "$UNITS" >/dev/null || { echo 'FAIL: a closed unmerged PR did not restart from main with stale snapshots cleared' >&2; exit 1; }
rule_entry issue-901 requeue "resume open PR" "" "" "" "" apply false
jq -e '.units[] | select(.id == "issue-901") | .stage == "repair-pending" and .pr == 901' "$UNITS" >/dev/null || { echo 'FAIL: an open PR requeue left its repair route' >&2; exit 1; }
rule_entry issue-904 requeue "resume merged PR" "" "" "" "" apply false
jq -e '.units[] | select(.id == "issue-904") | .stage == "repair-pending" and .pr == 904' "$UNITS" >/dev/null || { echo 'FAIL: a merged PR requeue changed its existing route' >&2; exit 1; }
report="supervise-issue-903-redo.md"
printf 'ACTION: requeue\nREASON: redo after PR close\nGUIDANCE: use current main\nREJECTED:\n- none\n' > "$MAC_AUTOPILOT_SUPERVISOR_DIR/$report"
set_unit issue-903 "$(hist supervisor-arbiter 'dispatched to profile terra') | .supervise_report=$(js "$report")"
started="$(jqf -r --arg id issue-903 '[.units[] | select(.id==$id)][0].history[-1].at' "$UNITS")"
harvest_supervisor_arbiter "$(jqf -cn --arg unit issue-903 --arg report "$report" --arg started "$started" '{pid:99999999,unit:$unit,type:"supervise",log:"supervise-issue-903.worker.log",report:$report,started:$started,model:"profile:terra"}')"
jq -e '.units[] | select(.id == "issue-903") | .stage == "implement-pending" and .pr == null and (.branch | startswith("agent/issue-903-fresh-")) and any(.history[]; .stage == "supervisor-redo-from-main")' "$UNITS" >/dev/null || { echo 'FAIL: the arbiter consumer did not redo a closed PR from main' >&2; exit 1; }
rc=0; rule_entry issue-902 requeue "retry unreadable PR" "" "" "" "" apply false >/dev/null 2>&1 || rc=$?
[[ "$rc" != 0 ]] && jq -e '.units[] | select(.id == "issue-902") | .stage == "supervisor-review" and .pr == 902' "$UNITS" >/dev/null || { echo 'FAIL: an unreadable PR state was guessed during requeue' >&2; exit 1; }
: > "$state_reads"
retire_landed_pr_units
! grep -Fxq 900 "$state_reads" || { echo 'FAIL: retire_landed_pr_units selected the closed PR after its redo' >&2; exit 1; }
printf 'ok - hold-rule and arbiter requeue closed PRs from main; open and merged PRs keep their repair route; unreadable state retries; retired selection drops the old PR (rc=0)\n'
