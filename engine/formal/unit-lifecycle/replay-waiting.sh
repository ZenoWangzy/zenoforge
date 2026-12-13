#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../mac-autopilot" && pwd -P)"
python3 - "$script_dir/scheduler.d" "$(dirname -- "${BASH_SOURCE[0]}")/WaitingStates.tla" <<'PY'
import re
import sys
from pathlib import Path

sources = [p for p in Path(sys.argv[1]).glob('*.sh') if not p.name.endswith('.test.sh')]
model = Path(sys.argv[2]).read_text()
def values(name, prefix):
    block = re.search(rf'{name} == \{{(.*?)\n\}}', model, re.S).group(1)
    return {s.removeprefix(prefix) for s in re.findall(r'"([^"]+)"', block)}

held, queue, parked = set(), set(), set()
unstructured_holds = {
    'footprint wait owners could not be revalidated': 'footprint-owners-unreadable',
    'issue state unavailable; dispatch held': 'issue-state-unavailable',
    'issue is held; dispatch held': 'issue-held',
    'merged Refs PR check unavailable; dispatch held': 'merged-refs-pr-unavailable',
    'could not conclude issue #$issue; dispatch held': 'merged-refs-conclusion-failed',
    'could not close after merged Refs PR #$pr_number; dispatch held': 'merged-refs-ledger-close-failed',
    'merged Refs ruling state unavailable; dispatch held': 'merged-refs-ruling-unavailable',
    'merged issue evidence unreadable; dispatch held': 'merged-issue-evidence-unreadable',
    'merged issue has no PR evidence; dispatch held': 'merged-issue-evidence-missing',
    'could not close the merged issue row; dispatch held': 'merged-issue-ledger-close-failed',
}
for path in sources:
    for number, line in enumerate(path.read_text().splitlines(), 1):
        held.update(re.findall(r'dispatch held unit=[^\n]*?reason=([\w-]+)', line))
        held.update(reason for phrase, reason in unstructured_holds.items() if phrase in line)
        if ('dispatch held' in line and 'reason=' not in line
                and not any(phrase in line for phrase in unstructured_holds)
                and 'dispatch held, probe every' not in line):
            raise SystemExit(f'unmodeled dispatch hold at {path.name}:{number}')
        queue.update(re.findall(r'dispatch_skip\s+([\w-]+)', line))
        queue.update(re.findall(r'dispatch_why(?:_reason)?\s+"?\$\w+"?\s+([\w-]+)', line))
        parked.update(re.findall(r'park_fields\s+([a-z][\w-]+)', line))
        parked.update(re.findall(r'\.parked_reason\s*=(?!=)\s*\\?"([\w-]+)\\?"', line))
        if 'reason=placement-$placement' in line:
            held.add('placement-refused')
        if 'echo claim-owned; else echo claim-unknown' in line:
            held.update(('claim-owned', 'claim-unknown'))
held.discard('placement-')
queue.difference_update(('placement', 'count', 'true', 'false'))
parked.discard('supervisor-park')
for name, actual, expected in (
    ('dispatch holds', held, values('DispatchHeld', 'held/')),
    ('queue waits', queue, values('QueueWaits', 'queue/')),
):
    if actual != expected:
        raise SystemExit(f'{name} drift: unmodeled={sorted(actual - expected)} missing={sorted(expected - actual)}')
unmodeled_parks = parked - values('Parked', 'parked/')
if unmodeled_parks:
    raise SystemExit(f'park reasons missing from model: {sorted(unmodeled_parks)}')
print('REPLAY waiting reason inventory: MATCHED')
PY
source "$script_dir/test-scheduler-gates-fixture.sh"
eval "$self_check_before_review_implementation"

sid=11111111-2222-3333-4444-555555555555
branch=agent/issue-2022
out="$sup/self-check.out"
TAG=20261129T000000Z
MAX=4 IMPLEMENT_CAP=2 REPAIR_DISPATCH_CAP=2 FOCUS_MODE=all
LOOP_TOTAL_ROUNDS=4 LOOP_BREAKER_ROUNDS=4 ADVISOR_ROUNDS=4 STARTED_WIP_LIMIT=100
LUNA_PROC_MEMINFO="$fixture/no-meminfo"
LUNA_WORKER_SLICE_DIR="$fixture/no-worker-slice"
host_mem_avail_mb() { printf '32768\n'; }
host_mem_pressure_pct() { printf '0\n'; }
mkdir -p "$fixture/sessions"
printf 'incident report check failed: missing ## root-cause\n' > "$out"
printf '## how\nreplay report\n' > "$sup/impl-2022.md"
SUP="$sup"
report_unit="$(jqf -cn --arg report 'impl-2022.md' '{implementation_report:$report}')"
report_hash="$(self_check_report_fingerprint "$report_unit")"
git -C "$fixture/repo" branch "$branch"

dispatch_order() { printf 'WIP_COUNT=0\n%s\n' "$(jqf -c '.units[]' "$UNITS")"; }
dispatch_live_prime() { :; }
tick_prs_changed() { :; }
dispatch_capacity_free() { return 0; }
tick_prs_prime() { :; }
ready_changes_requested_sweep() { :; }
dispatch_why_load() { :; }
advisor_harvest() { :; }
footprint_waiters_revalidate() { :; }
paused_midrun() { return 1; }
unit_blocked_run_dep() { return 1; }
token_spend_gate() { return 0; }
ticket_budget_reason() { :; }
pick() { PICK_MODEL=replay-model; PICK_EFFORT=max; PICK_PROVIDER=codex; PICK_HARD=false; PICK_REASON=configured; PICK_ROUTE_PROVIDER=codex; }
matt_method_rule() { :; }
footprint_convoy_alert() { :; }
tick_pr_head() { printf '%040d\n' 1; }
tick_pr_base() { printf 'main\n'; }
ensure_clone() { printf '%s' "$fixture/repo"; }
checkout_pr_head() { return 0; }
pr_branch_writer_gate() { return 0; }
start_silent_breaker() { return 0; }
coord_remote_enabled() { return 1; }
coord_new_owner() { printf 'fixture\n'; }
coord_acquire() { return 0; }
coord_assert_owned() { return 0; }
coord_scheduler_live_worker() { return 1; }
coord_renew() { return 0; }
coord_release() { return 0; }
worker_scope_launch() { WORKER_SCOPE_PID=$$; WORKER_SCOPE_PID_START=1; WORKER_SCOPE_MODE=''; }

jq -n --arg sid "$sid" --arg branch "$branch" --arg dir "$fixture/repo" --arg out "$out" --arg sha "$(tick_pr_head 1)" --arg report_hash "$report_hash" \
  '{units:[{id:"issue-2022",issue:2022,pr:1,stage:"review-pending",lane:"pr",branch:$branch,footprint:[],estimated_changed_lines:1,
    self_fix_pending:true,self_fix_active:false,self_check_status:"red",self_check_output:$out,
    self_check_workdir:$dir,self_check_return_stage:"review-pending",self_check_fixes:0,implementation_report:"impl-2022.md",
    self_check_sha:$sha,self_check_lane:"pr",self_check_base:"main",self_check_report_hash:$report_hash,
    implement_model:"replay-model",implement_effort:"max",implement_provider:"codex",
    session_ids:{repair:$sid},sessions:{repair:{id:$sid,provider:"codex",model:"replay-model"}},history:[]}]}' > "$UNITS"
cp "$UNITS" "$fixture/seed.json"
dispatch_pending
if jq -e '.workers | length == 0' "$WORKERS" >/dev/null && jq -e --arg sid "$sid" '.units[0] | .stage=="repair-pending" and .self_fix_pending==false and .self_fix_active==false and ([.history[] | select(.stage=="self-fix-session-missing" and (.result | contains($sid)))] | length)==1' "$UNITS" >/dev/null; then
  echo 'REPLAY missing self-fix session: REPAIRED (#2022)'
else
  dispatch_pending
  if [[ "$(grep -c 'dispatch held unit=issue-2022 reason=worker-command-build-failed' "$LOG" || :)" == 2 ]] \
    && jq -e '.units[0] | .stage=="review-pending" and .self_fix_pending==true and .self_fix_active==false' "$UNITS" >/dev/null; then
    echo 'REPLAY missing self-fix session: STUCK (#2022 regression)' >&2
  else
    echo "REPLAY missing self-fix session changed without reaching repair unit=$(jq -c '.units[0] | {stage,self_check_sha,self_check_lane,self_check_base,self_check_report_hash,self_check_status,self_check_pid}' "$UNITS") log=$(tail -n 8 "$LOG")" >&2
  fi
  exit 1
fi

mkdir -p "$fixture/sessions/2026/01/01"
printf '%s\n' '{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"cached_input_tokens":0,"output_tokens":100}}}}' > "$fixture/sessions/2026/01/01/rollout-$sid.jsonl"
cp "$fixture/seed.json" "$UNITS"
printf '%s\n' '{"workers":[]}' > "$WORKERS"
dispatch_pending
if jq -e --arg sid "$sid" '.workers | length == 1 and .[0].mode == "resume" and .[0].session_id == $sid' "$WORKERS" >/dev/null \
  && jq -e '.units[0] | .stage=="review-pending" and .self_fix_pending==false and .self_fix_active==true and .self_check_fixes==1' "$UNITS" >/dev/null; then
  echo 'REPLAY present self-fix session: RESUMED'
else
  echo 'REPLAY present self-fix session did not resume' >&2
  exit 1
fi

jq 'del(.units[0].sessions.repair)' "$fixture/seed.json" > "$UNITS"
printf '%s\n' '{"workers":[]}' > "$WORKERS"
rm -f "$fixture/sessions/2026/01/01/rollout-$sid.jsonl"
: > "$LOG"
dispatch_pending
if jq -e --arg sid "$sid" '.units[0] | .stage=="repair-pending" and .self_fix_pending==false and .self_fix_active==false and .sessions.repair==null and ([.history[] | select(.stage=="self-fix-session-missing" and (.result | contains($sid)))] | length)==1' "$UNITS" >/dev/null \
  && jq -e '.workers | length == 0' "$WORKERS" >/dev/null; then
  echo 'REPLAY missing self-fix session record: REPAIRED (#2039)'
else
  echo 'REPLAY missing self-fix session record did not reach repair' >&2
  exit 1
fi
