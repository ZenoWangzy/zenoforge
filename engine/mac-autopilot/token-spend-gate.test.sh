#!/usr/bin/env bash
# Token spend gate: per-run fresh tokens recorded as the dashboard counts them, a soft park with one arbiter decision and one refill,
# a hard park no ruling lifts, and the supervisor.token_parks_24h metric.
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/token-spend-gate"
sup="$fixture/supervisor"
mkdir -p "$sup/autopi/alerts" "$fixture/repo/engine/prompts" "$fixture/bin"
jq '.auto_merge = false | .advisor = false | .precheck = false | .supervisor_arbiter.enabled = true | .supervisor_arbiter.cap_triage = false' \
  "$script_dir/config.template.json" > "$sup/autopi/config.json"
echo '{"units":[]}' > "$sup/autopi/units.json"
echo '{"workers":[]}' > "$sup/autopi/workers.json"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$sup" MAC_AUTOPILOT_RUNTIME_DIR="$sup/autopi"
export ZF_CONFIG_ROOT="$fixture/repo/.zenoforge"
mkdir -p "$ZF_CONFIG_ROOT/prompts"
cp "$script_dir/../prompts/supervisor-arbiter.md" "$ZF_CONFIG_ROOT/prompts/supervisor-arbiter.md"
cp "$script_dir/../prompts/review-contract.md" "$ZF_CONFIG_ROOT/prompts/review-contract.md"
export CODEX_SESSIONS_DIR="$fixture/sessions" CLAUDE_PROJECTS_DIR="$fixture/claude-projects" ZCODE_DB="$fixture/none.sqlite"
export REQUIRED_PR_CHECKS_FILE="$fixture/required-pr-checks.json"
printf '%s\n' '{"required":[],"current_regression":"","legacy_regression":[]}' > "$REQUIRED_PR_CHECKS_FILE"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$script_dir/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
SCHED_LOCK_HELD=true

fail() { echo "token-spend-gate.test.sh: $*" >&2; exit 1; }
field() { jq -r --arg id "$1" ".units[] | select(.id==\$id) | $2" "$UNITS"; }
legacy_history_budget_unit() {
  jq -cn --arg sha "$1" --arg at "$2" --argjson legacy "$3" '{stage:"repair",review_findings:[{round:1,block:"ok",findings:[],all_findings:[]}],
    history:([{stage:"review-request-changes",result:$sha,at:$at}] + $legacy + [{stage:"write-start",work_type:"repair",at:$at},{stage:"repair-no-push",result:("head "+$sha+" unchanged after repair"),at:$at}])}'
}
legacy_history_budget_result() {
  NOW_EPOCH="$2" TICKET_WALL_BUDGET_SECONDS=14400 TICKET_ROUND_BUDGET=3 ticket_budget_reason "$1"
}
legacy_history_refill_fixture() {
  jq -cn --arg at "$1" --argjson legacy "$2" '{units:[{id:"legacy-history-refill",stage:"repair-pending",spend_runs:[{fresh_tokens:1200000}],
    history:([{stage:"token-park",result:"soft: x",at:$at}] + $legacy + [{stage:"supervisor-requeue",result:"arbiter requeue",at:$at}])}]}'
}
cancel_unit_runs() { :; }
# The budget-recut path: the route and the PR close are stubbed and logged. ROUTE_RC=1 refuses the route, so the unit falls back to its park.
calls="$fixture/calls"; : > "$calls"; ROUTE_RC=1
scheduler_route_to_recut() { printf 'route:%s\n' "$1" >> "$calls"; [[ "$ROUTE_RC" == 0 ]] || { echo 'refused' >&2; return 1; }; }
tick_prs_changed() { :; }
tick_pr_state() { printf 'OPEN\n'; }
# The PR head and the failed steps of its red run: PR_HEAD empty means no census hit, RED_STEP is the failed step of the one red run.
PR_HEAD=""; RED_STEP="Set up job"; RED_RUN_ID=90000
tick_pr_head() { printf '%s\n' "$PR_HEAD"; }
gh() {
  case "$1 $2" in
    'pr close') printf 'pr-close:%s\n' "$3" >> "$calls" ;;
    'run list') printf '[{"databaseId":%s,"conclusion":"failure"}]\n' "$RED_RUN_ID" ;;
    'api -i')
      local jq_expr="" previous="" arg raw body
      for arg in "$@"; do [[ "$previous" == --jq ]] && jq_expr="$arg"; previous="$arg"; done
      raw="$(jq -cn --arg step "$RED_STEP" '{jobs:[{status:"completed",runner_id:null,conclusion:"failure",steps:[{name:$step,conclusion:"failure"}]}]}')"
      body="$(jq -c "$jq_expr" <<<"$raw")" || return 1
      printf 'HTTP/2.0 200 OK\n\n%s\n' "$body"
      ;;
  esac
  return 0
}
decision_eval_stages() { printf '\n'; }
printf '#!/usr/bin/env bash\nexit 0\n' > "$fixture/bin/codex"; chmod +x "$fixture/bin/codex"; export PATH="$fixture/bin:$PATH"
INBOX="$fixture/inbox"; : > "$INBOX"
SCHEDULER_AGENT_LIB="$fixture/agent-lib.sh"
printf 'supervisor_inbox_append_once() { grep -Fqx "$1" %q.keys 2>/dev/null || { echo "$1" >> %q.keys; echo "$2" >> %q; }; }\n' "$INBOX" "$INBOX" "$INBOX" > "$SCHEDULER_AGENT_LIB"
[[ "$TOKEN_PARK_SOFT_TOKENS:$TOKEN_PARK_HARD_TOKENS" == 1200000:2400000 ]] || fail "config defaults must be 1200000 and 2400000"

legacy_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
legacy_now="$(date +%s)"
legacy_budget_base="$(legacy_history_budget_unit 1111111111111111111111111111111111111111 "$legacy_at" '[]')"
legacy_budget_with_old_history="$(legacy_history_budget_unit 1111111111111111111111111111111111111111 "$legacy_at" "[{\"at\":\"$legacy_at\",\"event\":\"legacy history\",\"result\":\"legacy event\"}]")"
legacy_errors_before="$(grep -c 'jqf error' "$LOG" || true)"
if legacy_budget_base_result="$(legacy_history_budget_result "$legacy_budget_base" "$legacy_now")"; then :; else fail "legacy-history-stop-loss-budget baseline failed"; fi
if legacy_budget_result="$(legacy_history_budget_result "$legacy_budget_with_old_history" "$legacy_now")"; then :; else fail "legacy-history-stop-loss-budget failed on a missing stage: $(grep 'jqf error' "$LOG" | tail -n 1)"; fi
legacy_errors_after="$(grep -c 'jqf error' "$LOG" || true)"
[[ "$legacy_errors_after" == "$legacy_errors_before" ]] || fail "legacy-history-stop-loss-budget emitted a jq error: $(grep 'jqf error' "$LOG" | tail -n 1)"
[[ -z "$legacy_budget_base_result" && "$legacy_budget_result" == "$legacy_budget_base_result" ]] \
  || fail "legacy-history-stop-loss-budget changed the budget result ($legacy_budget_base_result -> $legacy_budget_result)"

legacy_refill_base="$(legacy_history_refill_fixture "$legacy_at" '[]')"
printf '%s\n' "$legacy_refill_base" > "$UNITS"
legacy_errors_before="$(grep -c 'jqf error' "$LOG" || true)"
if token_spend_gate legacy-history-refill "$(jq -c '.units[0]' "$UNITS")"; then :; else fail "legacy-history-stop-loss-refill baseline was blocked"; fi
legacy_refill_base_result="$(field legacy-history-refill '.history[-1].result')"
legacy_refill_with_old_history="$(legacy_history_refill_fixture "$legacy_at" "[{\"at\":\"$legacy_at\",\"event\":\"legacy history\",\"result\":\"legacy event\"}]")"
printf '%s\n' "$legacy_refill_with_old_history" > "$UNITS"
if token_spend_gate legacy-history-refill "$(jq -c '.units[0]' "$UNITS")"; then :; else fail "legacy-history-stop-loss-refill was blocked"; fi
legacy_refill_result="$(field legacy-history-refill '.history[-1].result')"
legacy_errors_after="$(grep -c 'jqf error' "$LOG" || true)"
[[ "$legacy_errors_after" == "$legacy_errors_before" ]] || fail "legacy-history-stop-loss-refill emitted a jq error: $(grep 'jqf error' "$LOG" | tail -n 1)"
[[ "$legacy_refill_base_result" == "$legacy_refill_result" && "$legacy_refill_result" == 'once, after supervisor-requeue;'* ]] \
  || fail "legacy-history-stop-loss-refill changed the ruling result ($legacy_refill_base_result -> $legacy_refill_result)"

# ---- 1. every phase is recorded, and the total equals the dashboard's ----
codex_run() { # file input cached output
  printf '%s\n%s\n' '{"type":"thread.started","thread_id":"aaaaaaaa-0000-0000-0000-000000000001"}' \
    "{\"type\":\"turn.completed\",\"usage\":{\"input_tokens\":$2,\"cached_input_tokens\":$3,\"output_tokens\":$4}}" > "$sup/$1"
}
impl=impl-issue-1-20261105T100000Z.worker.log; rev=review-11-20261105T110000Z.worker.log
fix=impl-issue-1-fix-20261105T120000Z.worker.log; self=impl-issue-1-selfcheck1-fix-20261105T130000Z.worker.log
sv=supervise-issue-1-20261105T140000Z.worker.log; live=impl-issue-1-20261105T150000Z.worker.log
codex_run "$impl" 1000000 600000 50000
printf '%s\n' '{"type":"event"}' '{"type":"result","usage":{"input_tokens":100000,"cache_read_input_tokens":40000,"cache_creation_input_tokens":10000,"output_tokens":5000}}' > "$sup/$rev"
codex_run "$fix" 500000 200000 30000
printf 'codex\ntokens used\n300,000\ndone\n' > "$sup/$self"   # legacy footer: no cache split, so no fresh tokens
codex_run "$sv" 400000 250000 20000
codex_run "$live" 9000000 0 9000000                           # still running: never recorded
for f in "$impl" "$rev" "$fix" "$self" "$sv" "$live"; do touch -d 2026-11-05T16:00:00Z "$sup/$f"; done
jq -n --arg i "$impl" --arg f "$fix" --arg s "$self" --arg v "$sv" --arg l "$live" '{workers:[
 {pid:0,log:$i,unit:"issue-1",type:"implement",model:"gpt-6-luna",mode:"fresh",harvested:true,started:"2026-11-05T10:00:00Z"},
 {pid:0,log:$f,unit:"issue-1",type:"repair",mode:"fresh",harvested:true,started:"2026-11-05T12:00:00Z"},
 {pid:0,log:$s,unit:"issue-1",type:"repair",mode:"fresh",harvested:true,started:"2026-11-05T13:00:00Z"},
 {pid:0,log:$v,unit:"issue-1",type:"supervise",mode:"fresh",harvested:true,started:"2026-11-05T14:00:00Z"},
 {pid:0,log:$l,unit:"issue-1",type:"implement",mode:"fresh",harvested:false,started:"2026-11-05T15:00:00Z"}]}' > "$WORKERS"
jq -cn '{units:[{id:"issue-1",issue:1,pr:11,stage:"implement-pending",history:[{stage:"created",at:"2026-11-05T09:00:00Z"}]}]}' > "$UNITS"
record_run_spend
record_run_spend   # a second sweep adds nothing
[[ "$(field issue-1 '.spend_runs | length')" == 5 ]] || fail "five finished logs must be recorded once each: $(field issue-1 '.spend_runs | map(.log)')"
[[ "$(field issue-1 "[.spend_runs[] | select(.log == \"$impl\")][0].model // empty")" == "gpt-6-luna" ]] \
  || fail "spend ledger did not preserve the dispatched model"
[[ "$(field issue-1 '[.spend_runs[].phase] | sort | join(",")')" == "implement,repair,review,self-fix,supervise" ]] \
  || fail "every phase must be recorded: $(field issue-1 '[.spend_runs[].phase]')"
gate_total="$(unit_fresh_tokens "$(jq -c '.units[0]' "$UNITS")")"
dash_total="$(python3 - "$script_dir" "$sup" "$UNITS" <<'PY'
import json, sys
from datetime import datetime, timezone
sys.path.insert(0, sys.argv[1])
import worker_cost, workorder_cost
units = json.load(open(sys.argv[3]))["units"]
rows = worker_cost.run_rows(sys.argv[2], finished_only=True)
worker_cost.attach_provider_usage(rows, units)
order = workorder_cost.work_orders(units, workorder_cost.unit_spend(rows), datetime(2026, 11, 6, tzinfo=timezone.utc))[0]
print(order["tokens"])
PY
)"
[[ "$gate_total" =~ ^[0-9]+$ && "$gate_total" -gt 900000 ]] || fail "recorded total looks wrong: $gate_total"
[[ "$gate_total" == "$dash_total" ]] || fail "gate total $gate_total != workorders tokens $dash_total"
[[ "$(field issue-1 '[.spend_runs[] | select(.phase == "self-fix")][0].fresh_tokens')" == 0 ]] || fail "a footer-only run adds no fresh tokens, as in unit_spend"

# ---- 2. the class comes from the unit's own history ----
cls() { token_park_class "$1"; }
[[ "$(cls '{"review_findings":[{"report":"incident-gate-a-T.md"},{"report":"engine-override-gate-a-T.md"}]}')" == report-gate-loop ]] || fail "two gate overrides = report-gate-loop"
[[ "$(cls '{"history":[{"stage":"merge-conflict","conflict_files":"engine/a.sh,engine/b.sh count=2"},{"stage":"merge-conflict","conflict_files":"engine/a.sh count=1"}]}')" == hot-file-churn ]] || fail "one file in two conflicts = hot-file-churn"
[[ "$(cls '{"history":[{"stage":"ci-test-red","tests":["engine/x.test.sh"]},{"stage":"merge-conflict","conflict_files":"engine/x.test.sh count=1"}]}')" == hot-file-churn ]] || fail "ci-test-red and merge-conflict on one file = hot-file-churn"
[[ "$(cls '{"history":[{"stage":"merge-conflict","conflict_files":"engine/a.sh count=1"},{"stage":"merge-conflict","conflict_files":"engine/b.sh count=1"}]}')" == unclassified ]] || fail "different files are not churn"
[[ "$(cls '{"history":[{"stage":"supervisor-escalated","result":"size admission: 900 changed lines"}]}')" == undersized ]] || fail "size escalation = undersized"
[[ "$(cls '{}')" == unclassified ]] || fail "no evidence = unclassified"

zero_unit='{"units":[{"id":"measured-zero","issue":12,"pr":12,"lane":"pr","branch":"agent/issue-12","task":"measured zero","stage":"implement-pending","spend_runs":[{"fresh_tokens":0}],"history":[]}]}'
echo "$zero_unit" > "$UNITS"
token_spend_gate measured-zero "$(jq -c '.units[0]' <<<"$zero_unit")" || fail "measured zero remains dispatchable"
echo '{"workers":[]}' > "$WORKERS"
unknown_spend_case() {
  local id="$1" run_json="$2" unit
  unit="$(jq -cn --arg id "$id" --argjson run "$run_json" '{units:[{id:$id,issue:12,pr:12,lane:"pr",branch:"agent/issue-12",task:"unknown worker spend",stage:"implement-pending",spend_runs:[{fresh_tokens:0},$run],history:[]}]}')"
  echo "$unit" > "$UNITS"
  [[ "$(token_spend_verdict "$(jq -c '.units[0]' <<<"$unit")")" == unknown ]] || fail "$id: unknown spend is not distinct from zero"
  token_spend_gate "$id" "$(jq -c '.units[0]' "$UNITS")" check-only && fail "$id: check-only allowed unknown spend" || true
  [[ "$(field "$id" .stage)" == implement-pending ]] || fail "$id: check-only changed the unit"
  token_spend_gate "$id" "$(jq -c '.units[0]' "$UNITS")" && fail "$id: unknown spend was dispatched" || true
  [[ "$(field "$id" .stage)" == supervisor-review ]] || fail "$id: unknown spend did not reach supervisor arbitration"
  [[ "$(field "$id" '[.history[] | select(.stage=="supervisor-escalated" and (.result | startswith("unknown worker spend:")))] | length')" == 1 ]] || fail "$id: unknown spend was not escalated once"
  if [[ "$id" == unknown-missing ]]; then
    dispatch_supervisor_arbiters
    [[ "$(jq '[.workers[] | select(.type=="supervise" and .unit=="unknown-missing")] | length' "$WORKERS")" == 1 ]] || fail "$id: automatic arbitration did not start once"
    set_unit "$id" "$(hist supervisor-requeue 'arbiter requeue') | .stage=\"implement-pending\""
    token_spend_gate "$id" "$(jq -c '.units[0]' "$UNITS")" && fail "$id: requeue dispatched with unknown spend" || true
    [[ "$(field "$id" .stage)" == implement-pending ]] || fail "$id: unresolved spend did not remain pending after arbitration"
    [[ "$(field "$id" '[.history[] | select(.stage=="supervisor-escalated" and (.result | startswith("unknown worker spend:")))] | length')" == 1 ]] || fail "$id: requeue repeated the arbitration"
    set_unit "$id" '.spend_runs[1].fresh_tokens=0'
    token_spend_gate "$id" "$(jq -c '.units[0]' "$UNITS")" || fail "$id: corrected spend did not resume dispatch"
  fi
}
unknown_spend_case unknown-missing '{"log":"missing"}'
unknown_spend_case unknown-null '{"log":"null","fresh_tokens":null}'
unknown_spend_case unknown-invalid '{"log":"invalid","fresh_tokens":"unknown"}'

# ---- 3. soft line: park, exactly one arbiter dispatch with the table and class ----
run() { jq -cn --arg log "$1" --arg start "$2" --arg phase "$3" --argjson fresh "$4" '{log:$log,start:$start,phase:$phase,backend:"codex",minutes:12.5,fresh_tokens:$fresh}'; }
soft_unit() { # id fresh-a fresh-b
  jq -cn --arg id "$1" --argjson a "$(run a.log 2026-11-05T10:00:00Z implement "$2")" --argjson b "$(run b.log 2026-11-05T11:00:00Z repair "$3")" \
    '{id:$id,issue:2,pr:22,lane:"pr",branch:"agent/issue-2",stage:"repair-pending",spend_runs:[$a,$b],
      review_findings:[{round:1,report:"incident-gate-x-T.md",block:"ok"},{round:2,report:"incident-gate-x-U.md",block:"ok"}],
      history:[{stage:"review-request-changes",result:"s1",at:"2026-11-05T10:30:00Z"}]}'
}
echo "{\"units\":[$(soft_unit issue-2 700000 550000)]}" > "$UNITS"; echo '{"workers":[]}' > "$WORKERS"
[[ "$(token_spend_verdict "$(soft_unit issue-2 700000 499999)")" == ok ]] || fail "1199999 is under the soft line"
[[ "$(token_spend_verdict "$(soft_unit issue-2 700000 499999)" 1199999)" == ok ]] || fail "cached 1199999 stays under the soft line"
token_spend_gate issue-2 "$(jq -c '.units[0]' "$UNITS")" '' 1250000 && fail "1.25M must park" || true
[[ "$(field issue-2 .stage)" == supervisor-review ]] || fail "soft park goes to supervisor-review: $(field issue-2 .stage)"
[[ "$(field issue-2 '[.history[] | select(.stage == "token-park")] | length')" == 1 ]] || fail "one token-park event"
[[ "$(field issue-2 .token_park.class)" == report-gate-loop ]] || fail "class stored: $(field issue-2 .token_park.class)"
dispatch_supervisor_arbiters
[[ "$(jq '[.workers[] | select(.type=="supervise" and .unit=="issue-2")] | length' "$WORKERS")" == 1 ]] || fail "exactly one arbiter dispatch"
q_file="$(ls -t "$sup"/supervise-issue-2-*.q.md | head -1)"
grep -q 'Class: report-gate-loop' "$q_file" || fail "prompt names the class"
grep -q '2026-11-05T10:00:00Z.implement.codex.12.5.700000' <(tr '\t' '.' < "$q_file") || fail "prompt carries the implement row of the spend table"
grep -q '2026-11-05T11:00:00Z.repair.codex.12.5.550000' <(tr '\t' '.' < "$q_file") || fail "prompt carries the repair row of the spend table"
dispatch_supervisor_arbiters
[[ "$(jq '[.workers[] | select(.type=="supervise" and .unit=="issue-2")] | length' "$WORKERS")" == 1 ]] || fail "no second arbiter dispatch while one is in flight"
token_spend_gate issue-2 "$(jq -c '.units[0]' "$UNITS")" check-only && fail "check-only holds a parked unit" || true

# ---- 4. one refill: the first return to dispatch after the ruling ----
set_unit issue-2 "$(hist supervisor-requeue 'arbiter: requeue') | .stage=\"repair-pending\""
token_spend_gate issue-2 "$(jq -c '.units[0]' "$UNITS")" || fail "the ruling refills once"
token_spend_gate issue-2 "$(jq -c '.units[0]' "$UNITS")" || fail "past the refill the unit keeps working up to the hard line"
[[ "$(field issue-2 '[.history[] | select(.stage == "token-refill")] | length')" == 1 ]] || fail "exactly one token-refill event"
[[ "$(field issue-2 '[.history[] | select(.stage == "token-park")] | length')" == 1 ]] || fail "no second soft park"
[[ "$(field issue-2 '.history[] | select(.stage == "token-refill") | .result')" == 'once, after supervisor-requeue;'* ]] || fail "the refill records the ruling"
[[ "$(field issue-2 '.token_park')" == null ]] || fail "the park record clears on refill, so a later arbiter prompt carries no stale table"

# ---- 5. hard line: no ruling kind refills, the head hears once ----
: > "$INBOX"; rm -f "$INBOX.keys"
for ruling in supervisor-requeue supervisor-approve supervisor-cap-budget-refill advisor-ruling arbiter-review supervisor-arbiter-round; do
  jq -cn --arg ruling "$ruling" --argjson a "$(run a.log 2026-11-05T10:00:00Z implement 1500000)" --argjson b "$(run b.log 2026-11-05T11:00:00Z repair 1000000)" \
    '{units:[{id:"issue-3",issue:3,pr:33,stage:"implement-pending",spend_runs:[$a,$b],
      history:[{stage:"token-park",result:"soft: x",at:"2026-11-05T12:00:00Z"},{stage:"token-refill",result:"once",at:"2026-11-05T12:10:00Z"},{stage:$ruling,result:"ruling",at:"2026-11-05T12:20:00Z"}]}]}' > "$UNITS"
  token_spend_gate issue-3 "$(jq -c '.units[0]' "$UNITS")" && fail "2.5M after $ruling must stay parked" || true
  [[ "$(field issue-3 .stage)" == parked && "$(field issue-3 .parked_reason)" == token-hard-park ]] || fail "$ruling: hard park expected, got $(field issue-3 .stage)"
  # The head requeues it by hand: the issue hard-parked a moment ago, so the next park goes to the arbiter once and no second recut.
  set_unit issue-3 "$(hist supervisor-requeue 'head requeue') | .stage=\"implement-pending\""
  token_spend_gate issue-3 "$(jq -c '.units[0]' "$UNITS")" && fail "a requeue after $ruling must not lift the hard park" || true
  [[ "$(field issue-3 .stage)" == supervisor-review ]] || fail "$ruling: a repeat hard park goes to the arbiter, got $(field issue-3 .stage)"
  # The arbiter requeues it too: the next dispatch parks it again, silently.
  set_unit issue-3 "$(hist supervisor-requeue 'arbiter requeue') | .stage=\"implement-pending\""
  token_spend_gate issue-3 "$(jq -c '.units[0]' "$UNITS")" && fail "a second requeue after $ruling must not lift the hard park" || true
  [[ "$(field issue-3 .stage)" == parked && "$(field issue-3 .parked_reason)" == token-hard-park ]] || fail "$ruling: a requeue lifted the hard park"
  [[ "$(field issue-3 '[.history[] | select(.stage == "supervisor-escalated")] | length')" == 1 ]] || fail "$ruling: the arbiter hears of a repeat once"
done
[[ "$(field issue-3 '[.history[] | select(.stage == "token-park" and (.result | startswith("hard")))] | length')" == 1 ]] || fail "one hard park event per unit"
[[ "$(wc -l < "$INBOX")" == 1 ]] || fail "the inbox hears of the unit once: $(cat "$INBOX")"
grep -q 'token-hard-park unit=issue-3' "$INBOX" || fail "inbox entry names the unit"
dispatch_supervisor_arbiters
[[ "$(jq '[.workers[] | select(.unit=="issue-3")] | length' "$WORKERS")" == 0 ]] || fail "a hard-parked unit gets no arbiter run"
# Hard line also on a unit that never soft-parked (no refill yet).
jq -cn --argjson a "$(run a.log 2026-11-05T10:00:00Z implement 2400000)" '{units:[{id:"issue-4",stage:"repair-pending",spend_runs:[$a],history:[]}]}' > "$UNITS"
token_spend_gate issue-4 "$(jq -c '.units[0]' "$UNITS")" '' 2400000 && fail "exactly the hard line parks" || true
[[ "$(field issue-4 .parked_reason)" == token-hard-park ]] || fail "straight to the hard park"

hard_unit() { # id issue pr → one unit past the hard line
  jq -cn --arg id "$1" --argjson n "$2" --argjson pr "$3" --argjson a "$(run a.log 2026-11-05T10:00:00Z implement 2500000)" \
    '{id:$id,issue:$n,pr:$pr,stage:"implement-pending",branch:("agent/issue-"+($n|tostring)),spend_runs:[$a],history:[]}'
}
ROUTE_RC=0; : > "$calls"; : > "$INBOX"; rm -f "$INBOX.keys"; rm -rf "$WT_ROOT/wt-issue-5"
echo "{\"units\":[$(hard_unit issue-5 5 55)]}" > "$UNITS"; rm -f "$UNITS_ARCHIVE"
token_spend_gate issue-5 "$(jq -c '.units[0]' "$UNITS")" && fail "past the hard line the unit is held" || true
[[ "$(field issue-5 .stage)" == blocked-external && "$(field issue-5 .size_recut_pending)" == true ]] \
  || fail "a childless hard-park recut must keep the unit pending: $(jq -c '.units[0]' "$UNITS")"
[[ "$(cat "$calls")" == $'route:5\npr-close:55' ]] || fail "the issue routes to needs-recut, then its PR closes: $(cat "$calls")"
[[ "$(field issue-5 '.history | map(.stage) | join(",")')" == token-park,supervisor-budget-recut ]] || fail "token-park stays, the recut follows: $(field issue-5 '[.history[].stage]')"
[[ "$(field issue-5 .parked_reason)" == token-hard-park ]] \
  || fail "a childless recut must retain the token hard-park marker"
grep -q 'token-hard-park unit=issue-5' "$INBOX" || fail "the inbox line stays"
# A second hard park of the same issue within 7 days, from any unit (here one retired to the archive), goes to the arbiter and not to a recut.
: > "$calls"
echo "{\"units\":[$(hard_unit issue-7 7 77)]}" > "$UNITS"
jq -cn --arg at "$(date -u -d '2 days ago' +%Y-%m-%dT%H:%M:%SZ)" '{units:[{id:"issue-7-old",issue:7,stage:"closed",history:[{stage:"token-park",result:"hard: x",at:$at}]}]}' > "$UNITS_ARCHIVE"
token_spend_gate issue-7 "$(jq -c '.units[0]' "$UNITS")" && fail "a repeat hard park holds the unit" || true
[[ "$(field issue-7 .stage)" == supervisor-review ]] || fail "a repeat hard park goes to the arbiter, got $(field issue-7 .stage)"
[[ ! -s "$calls" ]] || fail "a repeat hard park must neither route nor close the PR: $(cat "$calls")"
[[ "$(field issue-7 '[.history[] | select(.stage == "supervisor-escalated") | .result][0]')" == 'token hard park repeat: '* ]] || fail "the arbiter entry records why"
[[ "$(field issue-7 '[.history[] | select(.stage == "token-park")] | length')" == 1 ]] || fail "the repeat is still one token-park event"
# A hard park older than 7 days does not block a recut.
jq -cn --arg at "$(date -u -d '8 days ago' +%Y-%m-%dT%H:%M:%SZ)" '{units:[{id:"issue-7-old",issue:7,stage:"closed",history:[{stage:"token-park",result:"hard: x",at:$at}]}]}' > "$UNITS_ARCHIVE"
echo "{\"units\":[$(hard_unit issue-7 7 77)]}" > "$UNITS"
token_spend_gate issue-7 "$(jq -c '.units[0]' "$UNITS")" && fail "past the hard line the unit is held" || true
[[ "$(field issue-7 .stage)" == blocked-external && "$(field issue-7 .size_recut_pending)" == true \
    && "$(cat "$calls")" == $'route:7\npr-close:77' ]] \
  || fail "a childless hard park 8 days later must keep the unit pending: stage=$(field issue-7 .stage) calls=$(cat "$calls")"
rm -f "$UNITS_ARCHIVE"; ROUTE_RC=1

# Synthetic fixture: a unit approved on its current PR head, whose CI then went red on that head. When the failed step is a runner-environment
# step (Set up job) the red says nothing about the code: no recut and no PR close, the unit stays at the plain hard park.
HEAD_A=1111111111111111111111111111111111111111; HEAD_B=2222222222222222222222222222222222222222
histinfra="[{\"stage\":\"review-approve\",\"result\":\"$HEAD_A\",\"at\":\"2026-11-05T10:00:00Z\"},{\"stage\":\"ci-test-red\",\"result\":\"PR gate\",\"at\":\"2026-11-05T10:30:00Z\"},{\"stage\":\"review-approve\",\"result\":\"$HEAD_B\",\"at\":\"2026-11-05T11:00:00Z\"},{\"stage\":\"ci-ready\",\"result\":\"PR#88 readied\",\"at\":\"2026-11-05T11:01:00Z\"},{\"stage\":\"ci-test-red\",\"result\":\"PR gate\",\"at\":\"2026-11-05T11:30:00Z\"}]"
unit_infra() { # extra-history-json → a unit at the hard line, approved on HEAD_B
  jq -cn --argjson h "$histinfra" --argjson extra "$1" --argjson a "$(run a.log 2026-11-05T10:00:00Z implement 2500000)" --arg sha "$HEAD_B" \
    '{units:[{id:"issue-8",issue:8,pr:88,stage:"implement-pending",branch:"agent/issue-8",spend_runs:[$a],reviewed_sha:$sha,reviewed_pr_head:$sha,history:($h + $extra)}]}'
}
infra_case() { # extra-history-json → gate the unit; calls and the stage tell what happened
  RED_RUN_ID=$((RED_RUN_ID + 1)) # each synthetic completed run has an immutable job snapshot
  : > "$calls"; unit_infra "$1" > "$UNITS"; rm -f "$UNITS_ARCHIVE"
  token_spend_gate issue-8 "$(jq -c '.units[0]' "$UNITS")" && fail "past the hard line the unit is held" || true
}
ROUTE_RC=0; PR_HEAD="$HEAD_B"; RED_STEP="Set up job"
infra_case '[]'
[[ "$(field issue-8 .stage)" == parked && "$(field issue-8 .parked_reason)" == token-hard-park ]] || fail "approved head with infra-only red stays hard-parked, got $(field issue-8 .stage)"
[[ ! -s "$calls" ]] || fail "approved head with infra-only red: no route, no PR close: $(cat "$calls")"
[[ "$(field issue-8 '[.history[] | select(.stage == "token-park" and (.result | startswith("hard")))] | length')" == 1 ]] || fail "the token-park event stays"
# A request-changes on the current head after the approval: not approved, so it recuts.
infra_case "[{\"stage\":\"review-request-changes\",\"result\":\"$HEAD_B\",\"at\":\"2026-11-05T12:00:00Z\"}]"
[[ "$(field issue-8 .stage)" == blocked-external && "$(field issue-8 .size_recut_pending)" == true \
    && "$(cat "$calls")" == $'route:8\npr-close:88' ]] \
  || fail "a childless request-changes recut must keep the unit pending: stage=$(field issue-8 .stage) calls=$(cat "$calls")"
# Approved, but the red is a real test step: recut as before.
RED_STEP="Run package tests"; infra_case '[]'
[[ "$(field issue-8 .stage)" == blocked-external && "$(field issue-8 .size_recut_pending)" == true \
    && "$(cat "$calls")" == $'route:8\npr-close:88' ]] \
  || fail "a childless code-red recut must keep the unit pending: stage=$(field issue-8 .stage) calls=$(cat "$calls")"
# Infra-only red, but the PR head moved past the approved one: not approved on the current head, so it recuts.
RED_STEP="Set up job"; PR_HEAD=3333333333333333333333333333333333333333; infra_case '[]'
[[ "$(field issue-8 .stage)" == blocked-external && "$(field issue-8 .size_recut_pending)" == true \
    && "$(cat "$calls")" == $'route:8\npr-close:88' ]] \
  || fail "a childless moved-head recut must keep the unit pending: stage=$(field issue-8 .stage) calls=$(cat "$calls")"
PR_HEAD=""; ROUTE_RC=1

# ---- 6. the gate sits in dispatch, ahead of the stop-loss budget ----
grep -q 'token_spend_gate "$id" "$u" check-only' "$script_dir/scheduler.d/dispatch-queue.sh" || fail "refill must not dispatch past a token line"
[[ "$(grep -n 'dstep token_gate token_spend_gate "\$id" "\$u"' "$script_dir/scheduler.d/dispatch-queue.sh" | head -1 | cut -d: -f1)" -lt "$(grep -n 'budget="$(ticket_budget_reason' "$script_dir/scheduler.d/dispatch-queue.sh" | cut -d: -f1)" ]] \
  || fail "the token gate runs before the stop-loss budget"

# ---- 7. the metric counts parks in 24 h ----
python3 - "$script_dir" <<'PY' || fail "token_parks_24h wrong"
import datetime as dt, sys
sys.path.insert(0, sys.argv[1])
import node_health as n
now = n.ts("2026-11-07T12:00:00Z")
units = [
    {"id": "a", "history": [{"stage": "token-park", "result": "soft: x", "at": "2026-11-07T11:00:00Z"},
                            {"stage": "token-refill", "at": "2026-11-07T11:30:00Z"},
                            {"stage": "token-park", "result": "hard: y", "at": "2026-11-07T11:45:00Z"}]},
    {"id": "b", "history": [{"stage": "token-park", "result": "soft: x", "at": "2026-11-06T11:59:59Z"}]},
    {"id": "c", "history": [{"stage": "supervisor-park", "at": "2026-11-07T11:00:00Z"}]},
]
metrics = n.ledger_metrics(units, now - dt.timedelta(hours=5), now)
assert metrics["supervisor.token_parks_24h"] == 2, metrics   # refill and other parks do not count; the edge is outside 24 h
assert n.ledger_metrics([], now - dt.timedelta(hours=5), now)["supervisor.token_parks_24h"] == 0
crit = n.CRITERIA["supervisor.token_parks_24h"]
assert [n.status_of(v, crit[2], crit[3], crit[4]) for v in (0, 1, 5)] == ["OK", "UNHEALTHY", "UNHEALTHY"]
assert n.MEANING["supervisor.token_parks_24h"] and n.SOURCE["supervisor.token_parks_24h"]
PY
grep -q 'supervisor.token_parks_24h' "$script_dir/NODE-HEALTH.md" || fail "NODE-HEALTH.md lacks the metric row"

# ---- 8. a resumed run takes its baseline from the previous log: in start order, across sweep batches ----
# The resume log sorts BEFORE its predecessor by file name (fix < selfcheck1), and a batch of one cuts them apart.
first=impl-issue-7-selfcheck1-fix-20261105T100000Z.worker.log; second=impl-issue-7-fix-20261105T110000Z.worker.log
codex_run "$first" 1000000 600000 50000
codex_run "$second" 1500000 900000 80000
for f in "$first" "$second"; do touch -d 2026-11-05T16:00:00Z "$sup/$f"; done
jq -n --arg a "$first" --arg b "$second" '{workers:[
 {pid:0,log:$a,unit:"issue-7",type:"repair",mode:"fresh",harvested:true,started:"2026-11-05T10:00:00Z"},
 {pid:0,log:$b,unit:"issue-7",type:"repair",mode:"resume",harvested:true,started:"2026-11-05T11:00:00Z"}]}' > "$WORKERS"
echo '{"units":[{"id":"issue-7","issue":7,"stage":"repair-pending","history":[]}]}' > "$UNITS"
python3 - "$script_dir" "$sup" "$UNITS" <<'PY' || fail "a resumed run lost its baseline across batches"
import json, sys
sys.path.insert(0, sys.argv[1])
import spend_ledger
units = json.load(open(sys.argv[3]))["units"]
got = {}
for _ in range(2):  # one record per sweep, as a backlog larger than the limit is swept
    runs = spend_ledger.new_runs(sys.argv[2], units, 1)
    assert len(runs) == 1, runs
    got[runs[0][1]["log"]] = runs[0][1]["fresh_tokens"]
    units[0].setdefault("spend_runs", []).append(runs[0][1])
assert got["impl-issue-7-selfcheck1-fix-20261105T100000Z.worker.log"] == 450000, got
assert got["impl-issue-7-fix-20261105T110000Z.worker.log"] == 230000, got  # (500000-300000 uncached) + 30000 output; 0 without the baseline
PY

# ---- 9. the real write path: one ledger write for the sweep, a failed sweep says so, the refill records before it dispatches ----
: > "$fixture/writes"; : > "$LOG"
eval "$(declare -f write_state | sed '1s/^write_state/write_state_real/')"
write_state() { echo w >> "$fixture/writes"; write_state_real "$@"; }
record_run_spend
[[ "$(field issue-7 '.spend_runs | length')" == 2 ]] || fail "both runs recorded by one sweep: $(field issue-7 '.spend_runs | length')"
[[ "$(field issue-7 '[.spend_runs[].fresh_tokens] | add')" == 680000 ]] || fail "recorded total: $(field issue-7 '[.spend_runs[].fresh_tokens] | add')"
[[ "$(wc -l < "$fixture/writes")" == 1 ]] || fail "a sweep is one ledger write, not one per record: $(wc -l < "$fixture/writes")"
grep -q 'spend ledger recorded 2 run' "$LOG" || fail "a recording sweep logs its count"
unset -f write_state; eval "$(declare -f write_state_real | sed '1s/^write_state_real/write_state/')"
bad="$fixture/bad-engine"; mkdir -p "$bad"; printf 'import sys\nsys.exit(3)\n' > "$bad/spend_ledger.py"
: > "$LOG"; (HERE="$bad"; record_run_spend)
grep -q 'spend ledger sweep failed rc=3' "$LOG" || fail "a failed sweep must be logged, not swallowed: $(cat "$LOG")"
trace="$fixture/refill-trace"; : > "$trace"
(phase() { echo "$1" >> "$trace"; }; record_run_spend() { echo record >> "$trace"; }; paused_midrun() { return 1; }
 dep_delivered_snapshot() { :; }; tick_prs_changed() { :; }; INTAKE_ADDED=0; run_refill_intake_dispatch_phases)
[[ "$(head -n 2 "$trace" | tr '\n' ' ')" == "record dispatch_pending " ]] || fail "a refill records spend before it dispatches: $(tr '\n' ' ' < "$trace")"

# ---- 10. liveness: workers ran in the last 6 h and no unit holds a spend_runs record from that window ----
python3 - "$script_dir" <<'PY' || fail "supervisor.spend_ledger_blind wrong"
import sys
sys.path.insert(0, sys.argv[1])
import node_health as n
now = n.ts("2026-11-08T12:00:00Z")
ran = {"id": "a", "history": [{"stage": "pr-opened", "at": "2026-11-08T10:00:00Z"}]}
def blind(*units): return n.ledger_metrics(list(units), now - n.timedelta(hours=5), now)["supervisor.spend_ledger_blind"]
assert blind(ran) == 1, "workers ran and nothing was recorded"
assert blind({"id": "b", "history": [], "spend_runs": [{"log": "x", "start": "2026-11-08T09:00:00Z"}]}, ran) == 0
assert blind({"id": "b", "spend_runs": [{"log": "x", "start": "2026-11-08T05:59:00Z"}]}, ran) == 1, "an old record is not a live input"
assert blind({"id": "c", "history": [{"stage": "pr-opened", "at": "2026-11-08T05:00:00Z"}]}) == 0, "no worker in the window, nothing to record"
assert blind() == 0
crit = n.CRITERIA["supervisor.spend_ledger_blind"]
assert [n.status_of(v, crit[2], crit[3], crit[4]) for v in (0, 1)] == ["OK", "UNHEALTHY"]
assert n.MEANING["supervisor.spend_ledger_blind"] and n.SOURCE["supervisor.spend_ledger_blind"]
PY
grep -q 'supervisor.spend_ledger_blind' "$script_dir/NODE-HEALTH.md" || fail "NODE-HEALTH.md lacks the liveness row"

# ---- 11. an attempt is its write-start: dispatch estimate, model and the run's tokens share the attempt id; a recut names the attempt before it ----
att1=impl-issue-9-20261106T100000Z.worker.log; att2=impl-issue-9-20261106T120000Z.worker.log
codex_run "$att1" 1000000 600000 50000    # fresh 450000, raw 1050000
codex_run "$att2" 1500000 900000 80000    # fresh 680000, raw 1580000
for f in "$att1" "$att2"; do touch -d 2026-11-06T16:00:00Z "$sup/$f"; done
jq -n --arg a "$att1" --arg b "$att2" '{workers:[
 {pid:0,log:$a,unit:"issue-9",type:"implement",mode:"fresh",harvested:true,started:"2026-11-06T10:00:00Z"},
 {pid:0,log:$b,unit:"issue-9",type:"implement",mode:"fresh",harvested:true,started:"2026-11-06T12:00:00Z"}]}' > "$WORKERS"
echo '{"units":[{"id":"issue-9","issue":9,"stage":"implement-pending","history":[]}]}' > "$UNITS"
# The write-start entries carry the shape dispatch_if_room writes (dispatch_attempt_fields), spelled out here.
set_unit issue-9 "$(STAMP=2026-11-06T10:00:00Z hist write-start '[]') | .history[-1].attempt=\"$att1\" | .history[-1].model=\"gpt-6-luna\" | .history[-1].estimate_lines=420 | .history[-1].estimate_band=\"301-480\""
set_unit issue-9 "$(STAMP=2026-11-06T12:00:00Z hist write-start '[]') | .history[-1].attempt=\"$att2\" | .history[-1].model=\"gpt-6-luna\" | .history[-1].estimate_lines=700 | .history[-1].estimate_band=\"641-800\""
record_run_spend
ws='[.history[] | select(.stage == "write-start")]'
[[ "$(field issue-9 "$ws | map(.attempt) | join(\",\")")" == "$att1,$att2" ]] || fail "two attempts, each named by its log: $(field issue-9 "$ws | map(.attempt)")"
[[ "$(field issue-9 "$ws | map(.estimate_lines) | join(\",\")")" == "420,700" ]] || fail "each attempt keeps its dispatch estimate: $(field issue-9 "$ws | map(.estimate_lines)")"
[[ "$(field issue-9 "$ws | map(.fresh_tokens) | join(\",\")")" == "450000,680000" ]] || fail "each attempt carries its own fresh tokens: $(field issue-9 "$ws | map(.fresh_tokens)")"
[[ "$(field issue-9 "$ws | map(.raw_tokens) | join(\",\")")" == "1050000,1580000" ]] || fail "each attempt carries its own raw tokens: $(field issue-9 "$ws | map(.raw_tokens)")"
set_unit issue-9 "$(hist size-recut 'issue #9: 700 lines exceed 640; head=abc') | .stage=\"blocked-external\""
[[ "$(field issue-9 '.history[-1].attempt')" == "$att2" ]] || fail "the recut names the attempt before it: $(field issue-9 '.history[-1].attempt')"
# The helper that writes those fields: band edges, and no estimate is unknown, never zero.
band() { dispatch_attempt_fields x m "{\"estimated_changed_lines\":$1}"; }
[[ "$(band 300)" == *'estimate_band="<=300"'* && "$(band 301)" == *'estimate_band="301-480"'* && "$(band 640)" == *'estimate_band="481-640"'* \
  && "$(band 800)" == *'estimate_band="641-800"'* && "$(band 801)" == *'estimate_band=">800"'* ]] || fail "band edges 300/301/640/800/801"
[[ "$(dispatch_attempt_fields x m '{}')" == *'estimate_band="unknown"'* ]] || fail "no estimate = unknown band, not zero"

echo 'token-spend-gate.test.sh: PASS'
