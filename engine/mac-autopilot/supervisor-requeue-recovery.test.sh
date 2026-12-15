#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/requeue"
sup="$fixture/supervisor"
worker='{"pid":99999999,"unit":"issue-7904","type":"supervise","log":"missing.log","report":"supervise-issue-7904.md","started":"2026-11-29T18:06:25Z","model":"profile:terra"}'
pending_workers='{"workers":[{"pid":99999999,"unit":"issue-7904","type":"supervise","report":"supervise-issue-7904.md","cap_triage":false,"harvested":false}]}'
harvested_workers='{"workers":[{"pid":99999999,"unit":"issue-7904","type":"supervise","report":"supervise-issue-7904.md","cap_triage":false,"harvested":true}]}'
mkdir -p "$sup/autopi/alerts" "$fixture/repo" "$fixture/worker-scratch" "$AGENT_HOME/state"
mkdir -p "$fixture/repo/engine/prompts"
cp "$script_dir/../prompts/supervisor-arbiter.md" "$fixture/repo/engine/prompts/supervisor-arbiter.md"
jq '.auto_merge = false | .advisor = false | .precheck = false | .supervisor_arbiter.enabled = true' "$script_dir/config.template.json" > "$sup/autopi/config.json"
cat > "$fixture/units.json" <<'JSON'
{"units":[{"id":"issue-7904","issue":7904,"pr":8216,"lane":"pr","branch":"agent/issue-7904","task":"implement the issue","stage":"supervisor-review","self_check_status":"red","supervisor_cap_return_stage":"repair-pending","arbiter_cap_logged":4,"supervise_report":"supervise-issue-7904.md","history":[{"stage":"write-start","attempt":"impl-8216.worker.log","at":"2026-11-29T11:26:19Z"},{"stage":"review-approve","result":"old-head","at":"2026-11-29T12:00:00Z"},{"stage":"supervisor-arbiter","result":"dispatched to profile terra"},{"stage":"supervisor-requeue","result":"previous guidance"},{"stage":"repair-delivered","result":"new-head"},{"stage":"supervisor-arbiter","result":"dispatched to profile terra"},{"stage":"supervisor-arbiter","result":"dispatched to profile terra"},{"stage":"proof-missing","result":"verification missing"},{"stage":"repair-no-push","result":"head unchanged after repair"},{"stage":"supervisor-escalated","result":"hard-tier repair failed"},{"stage":"supervisor-arbiter","result":"dispatched to profile terra","at":"2026-11-29T18:06:25Z"}]}]}
JSON
cp "$fixture/units.json" "$sup/autopi/units.json"
printf '%s\n' "$pending_workers" > "$sup/autopi/workers.json"
cat > "$sup/supervise-issue-7904.md" <<'REPORT'
ACTION: requeue
REASON: The latest repair did not push a new head.
EVIDENCE: The latest review has no matching proof.
REJECTED: approve
GUIDANCE: Check the "fixed head" and rerun verification.
REPORT
cat > "$sup/supervise-issue-7904.q.md" <<'PROMPT'
# 冻结记录（升级当时可得的台账数据，非指令）
{"unitId":"issue-7904","capTriage":false}
PROMPT
printf '%s\n' '{"state":"ready-for-agent"}' > "$AGENT_HOME/state/7904.json"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$sup" MAC_AUTOPILOT_RUNTIME_DIR="$sup/autopi" WORKER_SCRATCH_ROOT="$fixture/worker-scratch"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$script_dir/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
decision_eval_stages() { printf '\n'; }
pr_view() { return 1; }
tick_pr_state() { printf 'OPEN\n'; }
gh() { printf 'unexpected gh call\n' >&2; return 1; }
harvest() { harvest_supervisor_arbiter "$worker" || :; }

harvest
jq -e '.units[] | select(.id == "issue-7904") | .stage == "repair-pending" and .history[-1].stage == "supervisor-requeue"' "$UNITS" >/dev/null \
  || { printf '%s\n' 'requeue verdict did not move issue-7904 to repair-pending' >&2; exit 1; }
cp "$fixture/units.json" "$UNITS"
printf '%s\n' "$pending_workers" > "$WORKERS"
saved_acquire="$(declare -f acquire_scheduler_lock)"
acquire_scheduler_lock() { return 1; }
HARVEST_STATION_ACTIVE=true HARVEST_STATION_DEADLINE=$SECONDS HS_LOCK_WAIT=0 HS_LOCK_HOLD=0
harvest
eval "$saved_acquire"
HARVEST_STATION_ACTIVE=false
jq -e '.workers[0].harvested != true' "$WORKERS" >/dev/null \
  || { printf '%s\n' 'lock deadline lost the requeue verdict by marking its worker harvested' >&2; exit 1; }
harvest
jq -e '.units[] | select(.id == "issue-7904") | .stage == "repair-pending" and .history[-1].stage == "supervisor-requeue"' "$UNITS" >/dev/null \
  || { printf '%s\n' 'requeue verdict did not recover after lock deadline' >&2; exit 1; }
jq -e '.workers[0].harvested == true' "$WORKERS" >/dev/null \
  || { printf '%s\n' 'successful retry did not finish the arbiter worker' >&2; exit 1; }

cp "$fixture/units.json" "$UNITS"
printf '%s\n' "$pending_workers" > "$WORKERS"
saved_workers_update="$(declare -f workers_update)"
workers_update() { return 1; }
harvest
eval "$saved_workers_update"
jq -e '.units[0] | .stage == "supervisor-review" and .history[-1].stage == "supervisor-arbiter"' "$UNITS" >/dev/null \
  && jq -e '.workers[0].harvested != true' "$WORKERS" >/dev/null \
  || { printf '%s\n' 'a failed worker claim must leave the report unapplied and pending' >&2; exit 1; }
harvest
jq -e '.units[0] | .stage == "repair-pending" and .history[-1].stage == "supervisor-requeue"' "$UNITS" >/dev/null \
  && jq -e '.workers[0].harvested == true' "$WORKERS" >/dev/null \
  || { printf '%s\n' 'a report must apply after its worker claim succeeds' >&2; exit 1; }
applied_history="$(jq -c '.units[0].history' "$UNITS")"
harvest
[[ "$(jq -c '.units[0].history' "$UNITS")" == "$applied_history" ]] && jq -e '.units[0].stage == "repair-pending"' "$UNITS" >/dev/null && jq -e '.workers[0].harvested == true' "$WORKERS" >/dev/null \
  || { printf '%s\n' 'harvesting an already claimed worker must not replay its verdict' >&2; exit 1; }

cp "$fixture/units.json" "$UNITS"
printf '%s\n' "$pending_workers" > "$WORKERS"
jq '.units[0].tokens=0' "$UNITS" > "$fixture/tokens.json"
cp "$fixture/tokens.json" "$UNITS"
printf '%s\n' '{"type":"thread.started","thread_id":"fixture-session"}' '{"type":"turn.completed","usage":{"input_tokens":100,"cached_input_tokens":80,"output_tokens":10}}' > "$sup/missing.log"
saved_issue_state="$(declare -f scheduler_issue_state)"
scheduler_issue_state() { return 1; }
harvest
eval "$saved_issue_state"
jq -e '.units[0].tokens == 30 and .units[0].stage == "supervisor-review"' "$UNITS" >/dev/null && jq -e '.workers[0].harvested == true' "$WORKERS" >/dev/null \
  || { printf '%s\n' 'a failed requeue must count usage once and retain its report for recovery' >&2; exit 1; }
SUPERVISOR_ARBITER=true SUPERVISOR_ARBITER_MAX=0 dispatch_supervisor_arbiters
jq -e '.units[0].tokens == 30 and .units[0].stage == "repair-pending"' "$UNITS" >/dev/null \
  || { printf '%s\n' 'the next tick must recover the claimed report without double-counting usage' >&2; exit 1; }
rm "$sup/missing.log"

cp "$fixture/units.json" "$UNITS"
printf '%s\n' "$pending_workers" > "$WORKERS"
HARVEST_CAS_ACTIVE=true HARVEST_CAS_STALE=false HARVEST_CAS_NO_WORKER=false HARVEST_CAS_UNIT_ONLY=false HARVEST_CAS_UNIT=issue-7904 HARVEST_CAS_PID=99999999
HARVEST_CAS_WORKER_EXPECTED="$(jq -cS '.workers[0]' "$WORKERS")"
HARVEST_CAS_EXPECTED="$(jq -cS '.units[0]' "$UNITS")"
HARVEST_CAS_UNIT_SNAPSHOT="$HARVEST_CAS_EXPECTED"
jq '.units[0].note = "changed concurrently"' "$UNITS" > "$fixture/concurrent.json"
cp "$fixture/concurrent.json" "$UNITS"
harvest
HARVEST_CAS_ACTIVE=false
jq -e '.workers[0].harvested != true' "$WORKERS" >/dev/null && jq -e '.units[0].stage == "supervisor-review" and .units[0].note == "changed concurrently"' "$UNITS" >/dev/null \
  || { printf '%s\n' 'a stale harvest must preserve the concurrent unit and retry its verdict' >&2; exit 1; }
jq '.units[0].stage = "closed" | .units[0].history += [{"stage":"supervisor-close","result":"a later decision"}]' "$UNITS" > "$fixture/concurrent-close.json"
cp "$fixture/concurrent-close.json" "$UNITS"
harvest
jq -e '.units[0].stage == "closed" and .units[0].history[-1].stage == "supervisor-close"' "$UNITS" >/dev/null && jq -e '.workers[0].harvested == true' "$WORKERS" >/dev/null \
  || { printf '%s\n' 'a stale requeue report must not undo a later supervisor decision' >&2; exit 1; }

jq 'del(.units[0].supervise_report) | .units[0].history += [{"stage":"supervisor-arbiter-round","result":"a later owner ruling"}]' "$fixture/units.json" > "$UNITS"
printf '%s\n' "$pending_workers" > "$WORKERS"
harvest
jq -e '.units[0].stage == "supervisor-review" and .units[0].history[-1].stage == "supervisor-arbiter-round" and (has("arbiter_left_mark") | not)' "$UNITS" >/dev/null && jq -e '.workers[0].harvested == true' "$WORKERS" >/dev/null \
  || { printf '%s\n' 'a report without a recorded dispatch must not override a later arbiter ruling' >&2; exit 1; }

jq 'del(.units[0].supervise_report) | .units[0].history = [{"stage":"supervisor-escalated","result":"a newer escalation","at":"2026-11-29T18:07:00Z"}]' "$fixture/units.json" > "$UNITS"
printf '%s\n' "$pending_workers" > "$WORKERS"
harvest
jq -e '.units[0].stage == "supervisor-review" and .units[0].history[-1].result == "a newer escalation"' "$UNITS" >/dev/null && jq -e '.workers[0].harvested == true' "$WORKERS" >/dev/null \
  || { printf '%s\n' 'a report without a recorded dispatch must not override a newer escalation' >&2; exit 1; }

cp "$fixture/units.json" "$UNITS"
printf '%s\n' "$harvested_workers" > "$WORKERS"
SUPERVISOR_ARBITER=true SUPERVISOR_ARBITER_MAX=0 dispatch_supervisor_arbiters
jq -e '.units[] | select(.id == "issue-7904") | .stage == "repair-pending" and .history[-1].stage == "supervisor-requeue" and .repair_hint == "Check the \"fixed head\" and rerun verification."' "$UNITS" >/dev/null \
  || { printf '%s\n' 'next tick did not recover the harvested requeue report before the arbiter cap' >&2; exit 1; }
cp "$fixture/units.json" "$UNITS"
printf '%s\n' '{"workers":[]}' > "$WORKERS"
SUPERVISOR_ARBITER=true SUPERVISOR_ARBITER_MAX=0 dispatch_supervisor_arbiters
jq -e '.units[0].stage == "repair-pending" and .units[0].history[-1].stage == "supervisor-requeue"' "$UNITS" >/dev/null \
  || { printf '%s\n' 'next tick must recover a saved verdict after the harvested worker was trimmed' >&2; exit 1; }
cp "$fixture/units.json" "$UNITS"
printf '%s\n' '{"workers":[{"pid":99999999,"unit":"issue-7904","type":"supervise","report":"supervise-issue-7904.md","cap_triage":true,"harvested":true}]}' > "$WORKERS"
SUPERVISOR_ARBITER=true SUPERVISOR_ARBITER_MAX=0 SUPERVISOR_ARBITER_UNIT_CAP=99 dispatch_supervisor_arbiters
jq -e '.units[0].stage == "supervisor-review"' "$UNITS" >/dev/null \
  || { printf '%s\n' 'a cap-triage report must not be replayed as a regular requeue' >&2; exit 1; }
cp "$fixture/units.json" "$UNITS"
printf '%s\n' '{"workers":[]}' > "$WORKERS"
sed 's/"capTriage":false/"capTriage":true/' "$sup/supervise-issue-7904.q.md" > "$fixture/cap-prompt.md"
cp "$fixture/cap-prompt.md" "$sup/supervise-issue-7904.q.md"
SUPERVISOR_ARBITER=true SUPERVISOR_ARBITER_MAX=0 SUPERVISOR_ARBITER_UNIT_CAP=99 dispatch_supervisor_arbiters
jq -e '.units[0].stage == "supervisor-review"' "$UNITS" >/dev/null \
  || { printf '%s\n' 'a trimmed cap-triage report must not be replayed as a regular requeue' >&2; exit 1; }
sed 's/"capTriage":true/"capTriage":false/' "$fixture/cap-prompt.md" > "$sup/supervise-issue-7904.q.md"
cp "$fixture/units.json" "$UNITS"
jq '.units[0].history += [{"stage":"supervisor-requeue","result":"recorded guidance","at":"2026-11-29T18:12:17Z","decision":{"decision":"Supervisor arbitration: requeue"}}]' "$UNITS" > "$fixture/recorded.json"
cp "$fixture/recorded.json" "$UNITS"
SUPERVISOR_ARBITER=true SUPERVISOR_ARBITER_MAX=0 dispatch_supervisor_arbiters
jq -e '.units[] | select(.id == "issue-7904") | .stage == "repair-pending" and .repair_hint == "recorded guidance" and .history[-1].at == "2026-11-29T18:12:17Z"' "$UNITS" >/dev/null \
  || { printf '%s\n' 'next tick did not apply the recorded requeue verdict' >&2; exit 1; }
[[ "$(jq -c '.units[0].history' "$UNITS")" == "$(jq -c '.units[0].history' "$fixture/recorded.json")" ]] \
  || { printf '%s\n' 'recovery must preserve the recorded verdict without duplicating it' >&2; exit 1; }

cp "$fixture/recorded.json" "$UNITS"
printf '%s\n' '{"workers":[]}' > "$WORKERS"
printf '%s\n' '{"state":"on-hold","hold":{"holder":"scheduler-stop-loss"}}' > "$AGENT_HOME/state/7904.json"
saved_transition="$(declare -f scheduler_issue_transition)"
saved_issue_view="$(declare -f issue_rest_view)"
issue_rest_view() { printf '%s\n' '{"number":7904,"state":"open","labels":[]}'; }
scheduler_issue_transition() { printf '%s:%s\n' "$2" "$3" > "$fixture/transition"; printf '%s\n' '{"state":"ready-for-agent"}' > "$AGENT_HOME/state/7904.json"; }
SUPERVISOR_ARBITER=true SUPERVISOR_ARBITER_MAX=0 dispatch_supervisor_arbiters
eval "$saved_transition"
eval "$saved_issue_view"
[[ "$(cat "$fixture/transition" 2>/dev/null)" == 'ready-for-agent:hold-requeue' ]] && jq -e '.units[0].stage == "repair-pending"' "$UNITS" >/dev/null \
  || { printf '%s\n' 'a recorded verdict must release a stop-loss hold before applying the requeue' >&2; exit 1; }

cp "$fixture/recorded.json" "$UNITS"
saved_issue_state="$(declare -f scheduler_issue_state)"
saved_lifetime_runs="$(declare -f supervisor_arbiter_lifetime_runs)"
scheduler_issue_state() { return 1; }
supervisor_arbiter_lifetime_runs() { printf 'called\n' >> "$fixture/cap-checks"; printf '99\n'; }
: > "$fixture/cap-checks"
SUPERVISOR_ARBITER=true SUPERVISOR_ARBITER_MAX=99 dispatch_supervisor_arbiters
eval "$saved_issue_state"
eval "$saved_lifetime_runs"
[[ ! -s "$fixture/cap-checks" ]] && jq -e '.units[0].stage == "supervisor-review"' "$UNITS" >/dev/null \
  || { printf '%s\n' 'a retryable requeue must not spend another arbiter run' >&2; exit 1; }

jq '.units[0].history += [{"stage":"supervisor-requeue","result":"supervisor ruling 1234: ask the arbiter"}]' "$fixture/units.json" > "$UNITS"
SUPERVISOR_ARBITER=true SUPERVISOR_ARBITER_MAX=0 dispatch_supervisor_arbiters
jq -e '.units[0].stage == "supervisor-review" and .units[0].history[-1].result == "supervisor ruling 1234: ask the arbiter"' "$UNITS" >/dev/null \
  || { printf '%s\n' 'an owner ruling that grants another arbiter run is not a requeue verdict' >&2; exit 1; }

cp "$fixture/units.json" "$UNITS"
printf '%s\n' "$pending_workers" > "$WORKERS"
SUPERVISOR_ARBITER=true SUPERVISOR_ARBITER_MAX=0 dispatch_supervisor_arbiters
jq -e '.units[0].stage == "supervisor-review" and .units[0].history[-1].stage == "supervisor-arbiter"' "$UNITS" >/dev/null \
  || { printf '%s\n' 'a live arbiter report must not be replayed' >&2; exit 1; }

jq '.units[0].history += [{"stage":"supervisor-escalated","result":"a newer escalation"}]' "$fixture/units.json" > "$UNITS"
printf '%s\n' "$harvested_workers" > "$WORKERS"
SUPERVISOR_ARBITER=true SUPERVISOR_ARBITER_MAX=0 SUPERVISOR_ARBITER_UNIT_CAP=99 dispatch_supervisor_arbiters
jq -e '.units[0].stage == "supervisor-review" and .units[0].history[-1].stage == "supervisor-escalated"' "$UNITS" >/dev/null \
  || { printf '%s\n' 'a report from before the latest escalation must not be replayed' >&2; exit 1; }

cp "$fixture/recorded.json" "$UNITS"
printf '%s\n' '{"workers":[]}' > "$WORKERS"
saved_issue_state="$(declare -f scheduler_issue_state)"
saved_issue_view="$(declare -f issue_rest_view)"
saved_transition="$(declare -f scheduler_issue_transition)"
scheduler_issue_state() { printf '%s\n' '{"state":"needs-advisor"}'; }
issue_rest_view() {
  jq '.units[0].stage="closed" | .units[0].history += [{"stage":"supervisor-close","result":"concurrent ruling"}]' "$UNITS" > "$fixture/ruling.json"
  cp "$fixture/ruling.json" "$UNITS"
  printf '%s\n' '{"number":7904,"state":"open","labels":[]}'
}
scheduler_issue_transition() { : > "$fixture/unexpected-transition"; }
SUPERVISOR_ARBITER=true SUPERVISOR_ARBITER_MAX=0 dispatch_supervisor_arbiters
eval "$saved_issue_state"
eval "$saved_issue_view"
eval "$saved_transition"
[[ ! -e "$fixture/unexpected-transition" ]] && jq -e '.units[0].stage == "closed"' "$UNITS" >/dev/null \
  || { printf '%s\n' 'recovery must revalidate the unit after reading the issue and before transitioning it' >&2; exit 1; }

jq 'del(.units[0].pr, .units[0].task, .units[0].branch)' "$fixture/recorded.json" > "$UNITS"
printf '%s\n' '{"workers":[]}' > "$WORKERS"
mkdir -p "$fixture/fake-engine/prompts"
cp "$script_dir/../prompts/supervisor-arbiter.md" "$fixture/fake-engine/prompts/supervisor-arbiter.md"
printf '%s\n' ': > "$HOLD_TEST_SENTINEL"' > "$fixture/fake-engine/hold.sh"
export HOLD_TEST_SENTINEL="$fixture/unexpected-hold"
saved_issue_state="$(declare -f scheduler_issue_state)"
scheduler_issue_state() {
  jq '.units[0].stage="closed" | .units[0].history += [{"stage":"supervisor-close","result":"concurrent ruling"}]' "$UNITS" > "$fixture/ruling.json"
  cp "$fixture/ruling.json" "$UNITS"
  printf '%s\n' '{"state":"ready-for-agent"}'
}
ZF_ENGINE_DIR="$fixture/fake-engine" SUPERVISOR_ARBITER=true SUPERVISOR_ARBITER_MAX=0 dispatch_supervisor_arbiters
eval "$saved_issue_state"
[[ ! -e "$HOLD_TEST_SENTINEL" ]] && jq -e '.units[0].stage == "closed"' "$UNITS" >/dev/null \
  || { printf '%s\n' 'a changed unit must not receive a stale no-target hold' >&2; exit 1; }

cp "$fixture/recorded.json" "$UNITS"
printf '%s\n' '{"workers":[]}' > "$WORKERS"
printf '0\n' > "$fixture/issue-reads"
saved_issue_state="$(declare -f scheduler_issue_state)"
saved_transition="$(declare -f scheduler_issue_transition)"
scheduler_issue_state() {
  local count; count="$(cat "$fixture/issue-reads")"; printf '%s\n' "$((count + 1))" > "$fixture/issue-reads"
  if (( count == 2 )); then jq '.units[0].stage="closed" | .units[0].history += [{"stage":"supervisor-close","result":"concurrent ruling"}]' "$UNITS" > "$fixture/ruling.json"; cp "$fixture/ruling.json" "$UNITS"; fi
  printf '%s\n' '{"state":"tracker"}'
}
scheduler_issue_transition() { : > "$fixture/unexpected-tracker-transition"; }
SUPERVISOR_ARBITER=true SUPERVISOR_ARBITER_MAX=0 dispatch_supervisor_arbiters
eval "$saved_issue_state"
eval "$saved_transition"
[[ ! -e "$fixture/unexpected-tracker-transition" ]] && jq -e '.units[0].stage == "closed"' "$UNITS" >/dev/null \
  || { printf '%s\n' 'a changed unit must not trigger a stale tracker transition' >&2; exit 1; }
printf '%s\n' 'supervisor requeue recovery: ok'
