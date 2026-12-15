#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/../.." && pwd -P)"
fixture="$test_env_root/dead-park-exit"
mkdir -p "$fixture/repo" "$fixture/supervisor/autopi/alerts"
export MAC_AUTOPILOT_ROOT="$fixture/repo"
export MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor"
export MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
export REQUIRED_PR_CHECKS_FILE="$engine_dir/mac-autopilot/required-pr-checks.json"
cp "$engine_dir/mac-autopilot/config.template.json" "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '%s\n' '{"units":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

UNITS="$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
STAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
SCHED_LOCK_HELD=true
DEAD_PARK_EXIT_PER_TICK=20 # the cap gets its own case at the end
fail() { echo "dead-park-exit.test.sh: $*" >&2; exit 1; }
unit_json() { jq -c --arg id "$1" '.units[] | select(.id == $id)' "$UNITS"; }
events() { jq -r --arg id "$1" '[.units[] | select(.id == $id) | .history[].stage] | join(",")' "$UNITS"; }
stage() { jq -r --arg id "$1" '.units[] | select(.id == $id) | .stage' "$UNITS"; }

ROUTES="$fixture/routes"; CLOSES="$fixture/closes"; CREATES="$fixture/creates"; ISSUE_CLOSES="$fixture/issue-closes"; NATIVE_SUBISSUE_LOOKUPS="$fixture/native-subissue-lookups"
OPEN_CHILD_LOOKUPS="$fixture/open-child-lookups"
COMPLETED_RECUT_STATES="$fixture/completed-recuts"
: > "$ROUTES"; : > "$CLOSES"; : > "$CREATES"; : > "$ISSUE_CLOSES"; : > "$NATIVE_SUBISSUE_LOOKUPS"; : > "$OPEN_CHILD_LOOKUPS"
mkdir -p "$COMPLETED_RECUT_STATES"
fixture_route_to_completed_recut() {
  local issue="$1" child
  child="$((issue + 10000))"
  echo "$issue" >> "$ROUTES"
  jq -cn --argjson child "$child" '{state:"released",recut_children:[$child]}' > "$COMPLETED_RECUT_STATES/$issue.json"
}
scheduler_route_to_recut() { fixture_route_to_completed_recut "$1"; }
tick_pr_state() { echo OPEN; }
tick_prs_changed() { :; }
ISSUE_LABELS='{}'; ISSUE_STATES='{}'; export REPO=fixture/repo
scheduler_issue_state() {
  if [[ -s "$COMPLETED_RECUT_STATES/$1.json" ]]; then cat "$COMPLETED_RECUT_STATES/$1.json"; else jq -cn --argjson states "$ISSUE_STATES" --arg number "$1" '$states[$number] // {state:"ready-for-agent"}'; fi
}
gh() {
  if [[ "$1 $2" == 'pr view' ]]; then
    printf '{"title":"orphan PR intent","body":"restore the reviewed implementation","headRefName":"agent/orphan-work"}\n'
    return 0
  fi
  if [[ "$1 $2" == 'label create' ]]; then return 0; fi
  if [[ "$1 $2" == 'issue create' ]]; then
    printf '%s\n' "$*" >> "$CREATES"
    printf 'https://github.com/fixture/repo/issues/9201\n'
    return 0
  fi
  if [[ "$1 $2" == 'pr close' ]]; then echo "$3" >> "$CLOSES"; return 0; fi
  if [[ "$1 $2" == 'issue close' ]]; then printf '%s\n' "$*" >> "$ISSUE_CLOSES"; return 0; fi
  if [[ "$1" == api && "${2:-}" == repos/fixture/repo/issues/*/sub_issues?per_page=100 ]]; then
    local parent="${2#repos/fixture/repo/issues/}"
    parent="${parent%%/*}"
    echo "$parent" >> "$NATIVE_SUBISSUE_LOOKUPS"
    if [[ "$parent" == 9145 ]]; then
      echo 'fixture native child read unavailable' >&2
      return 1
    fi
    printf '[]\n'
    return 0
  fi
  if [[ "${1:-}" == api && "${2:-}" =~ ^repos/fixture/repo/issues/([0-9]+)$ ]]; then
    local child="${BASH_REMATCH[1]}"
    echo "$child" >> "$OPEN_CHILD_LOOKUPS"
    printf '{"number":%s,"state":"open","state_reason":null,"closed_at":null,"labels":[]}\n' "$child"
    return 0
  fi
  if [[ "$1 $2" == 'issue view' ]]; then
    if [[ "${6:-}" == '--json' && "${7:-}" == 'state,stateReason' ]]; then
      jq -cn --argjson labels "$ISSUE_LABELS" --argjson states "$ISSUE_STATES" --arg number "$3" '{state:(if $states[$number].state == "on-hold" then "OPEN" else ($states[$number].state // "OPEN") end),stateReason:($states[$number].stateReason // null),labels:($labels[$number] // [])}'
      return 0
    fi
    if [[ "${6:-}" == '--json' && "${7:-}" == 'state' && "${8:-}" =~ ^(-q|--jq)$ ]]; then
      echo "$3" >> "$OPEN_CHILD_LOOKUPS"; echo OPEN; return 0
    fi
    jq -cn --argjson labels "$ISSUE_LABELS" --arg number "$3" '{labels:($labels[$number] // [])}'; return 0
  fi
  return 97
}
PRS='[{"number":9102,"labels":[{"name":"session-owned"}]},{"number":9109,"labels":[]},
{"number":9161,"labels":[]},{"number":9162,"labels":[]},{"number":9163,"labels":[]},
{"number":9164,"labels":[]},{"number":9165,"labels":[]}]'
tick_prs() { printf '%s' "$PRS"; }

# id issue pr reason park-stage park-result [extra jq fields]
parked() {
  local extra="${7:-}"; [[ -n "$extra" ]] || extra='{}'
  jq -cn --arg id "$1" --argjson n "$2" --argjson pr "$3" --arg reason "$4" --arg st "$5" --arg res "$6" --argjson extra "$extra" \
    '{id:$id,issue:$n,pr:$pr,branch:("agent/"+$id),stage:"parked",parked_reason:$reason,history:[{stage:"implement-start",at:"2026-11-01T00:00:00Z"},{stage:$st,result:$res,at:"2026-11-01T01:00:00Z"}]} + $extra'
}
cap_default() { jq -c '.history += [{stage:"supervisor-cap-default",result:"branch=park: cap",at:"2026-11-01T01:00:01Z"}]'; }

{ parked issue-9101 9101 9101 supervisor-budget supervisor-cap-triage-park 'supervisor cap default: cap' | cap_default
  parked issue-9103 9103 9103 repair-breaker repair-breaker 'head abc: 2 consecutive repair runs'
  parked issue-9104 9104 9104 supervisor-budget supervisor-budget-park 'stop-loss budget'
  # owned or outside the classes: all must stay
  parked issue-9102 9102 9102 supervisor-budget supervisor-budget-park 'stop-loss budget'
  parked issue-9105 9105 9105 supervisor-budget supervisor-budget-park 'stop-loss budget' '{"supervisor_owned":true}'
  parked issue-9106 9106 null on-hold size-recut-held 'issue #9106 recut is on hold'
  parked issue-9107 9107 9107 token-hard-park token-park 'hard: 9 tokens'
  parked issue-9108 9108 9108 recut-refused-unpushed supervisor-recut-refused 'unpushed' | cap_default
  parked issue-9109 null 9109 supervisor-budget supervisor-budget-park 'arbitration budget exhausted for issue-9109 (runs=2 entries=3)' '{"repair_hint":"R1 engine/sample.sh:12 — fix the reviewed finding"}'
  parked issue-9110 9110 9110 supervisor-arbitration-cap supervisor-cap-triage-park 'cap triage pending' | cap_default
  parked issue-9111 9111 9111 'stop-loss same failure: x' supervisor-budget-park 'stop-loss budget' | cap_default
  parked issue-9112 9112 9112 supervisor-budget supervisor-budget-park 'stop-loss budget' '{"hold_handoff_waiting":true}'
  parked issue-9113 9113 9113 supervisor-budget supervisor-park 'handed to a session' | cap_default
  parked issue-9114 9114 null supervisor-budget supervisor-budget-park 'stop-loss budget'
  parked issue-9115 9115 null supervisor-budget supervisor-budget-park 'stop-loss budget'
  parked issue-1135 1135 null supervisor-budget supervisor-budget-park 'stop-loss budget' \
    | jq '.history |= .[:1] + [{stage:"size-recut",result:"issue #1135: 2500 lines exceed 800; head=abc123",at:"2026-12-14T11:50:00Z"}] + .[1:]'
  parked issue-1207 1207 null supervisor-budget supervisor-budget-park 'stop-loss budget'
  parked pr-9161 null 9161 supervisor-budget supervisor-budget-park 'arbitration budget exhausted for pr-9161 (runs=4 entries=4)' '{"title":"orphan PR intent"}' | cap_default
  parked issue-9163 9163 9163 supervisor-budget supervisor-budget-park 'arbitration budget exhausted for issue-9163 (runs=4 entries=4)' | cap_default
  parked issue-9164 9164 9164 supervisor-budget supervisor-budget-park 'arbitration budget exhausted for issue-9164 (runs=4 entries=4)' | cap_default
  parked issue-9165 9165 9165 supervisor-budget supervisor-budget-park 'arbitration budget exhausted for issue-9165 (runs=4 entries=4)' '{"awaiting_release_pending":9165}' | cap_default
  jq -cn '{id:"issue-9162",issue:9162,pr:9162,branch:"agent/issue-9162",stage:"supervisor-review",recut_reopened_at:"2026-11-01T02:00:00Z",repair_hint:"R1 fix the reviewed finding",history:[
    {stage:"supervisor-arbiter",at:"2026-10-30T00:00:00Z"},{stage:"supervisor-arbiter",at:"2026-10-30T01:00:00Z"},
    {stage:"supervisor-arbiter",at:"2026-10-30T02:00:00Z"},{stage:"supervisor-arbiter",at:"2026-10-30T03:00:00Z"},
    {stage:"supervisor-cap-default",result:"branch=recut: arbitration cap reached",at:"2026-10-30T04:00:00Z"},
    {stage:"supervisor-requeue",result:"budget park repair pass: arbitration budget exhausted",at:"2026-10-30T05:00:00Z"},
    {stage:"supervisor-requeue",result:"recut refused at 2026-11-01T01:00:00Z; reopened with a refilled stop-loss budget",at:"2026-11-01T02:00:00Z"}]}'
  } | jq -s '{units:.}' > "$UNITS"
ISSUE_LABELS='{"9114":[{"name":"session-owned"}]}'
ISSUE_STATES='{"9115":{"state":"on-hold","hold":{"holder":"head"}},"9163":{"state":"on-hold","hold":{"holder":"scheduler-stop-loss"}},"9164":{"state":"awaiting-release"},"1135":{"state":"ready-for-agent","recut_refused_at":"2026-12-14T11:55:00Z"},"1207":{"state":"ready-for-agent","guarded":true,"recut_refused_at":"2026-12-14T11:53:00Z"}}'

# Dead park classes recut once; an arbitration-budget PR park gets one repair pass.
dead_park_exit
for id in issue-9101 issue-9103 issue-9104 issue-9107; do
  [[ "$(stage "$id")" == closed && "$(events "$id")" == *dead-park-exit,supervisor-budget-recut ]] || fail "$id did not exit through recut: $(unit_json "$id")"
done
[[ "$(sort "$ROUTES" | tr '\n' ' ')" == '9101 9103 9104 9107 ' ]] || fail "routes were: $(cat "$ROUTES")"
[[ "$(sort "$CLOSES" | tr '\n' ' ')" == '9101 9103 9104 9107 ' ]] || fail "PR closes were: $(cat "$CLOSES")"
for id in issue-1135 issue-1207; do
  [[ "$(stage "$id")" == parked \
    && "$(jq -r --arg id "$id" '.units[] | select(.id == $id) | .parked_reason' "$UNITS")" == supervisor-budget \
    && "$(jq -r --arg id "$id" '.units[] | select(.id == $id) | .unpark_condition' "$UNITS")" == 'a supervisor decision' \
    && "$(jq -r --arg id "$id" '[.units[] | select(.id == $id) | .history[] | select(.stage == "supervisor-budget-park") | .decision.owner] | last // empty' "$UNITS")" == supervisor \
    && "$(jq -r --arg id "$id" '[.units[] | select(.id == $id) | .history[] | select(.stage == "dead-park-exit")] | length' "$UNITS")" == 1 \
    && "$(jq -r --arg id "$id" '[.units[] | select(.id == $id) | .history[] | select(.stage == "supervisor-budget-recut")] | length' "$UNITS")" == 0 ]] \
    || fail "$id did not stay parked for a supervisor ruling: $(unit_json "$id")"
done
[[ "$(jq -r '.units[] | select(.id == "issue-9101") | .history[-2].result' "$UNITS")" == 'cap-default park has no automatic exit; sent to recut' ]] || fail "exit event does not name the class"
[[ "$(stage issue-9109)" == repair-pending && "$(events issue-9109)" == *supervisor-budget-park,supervisor-requeue \
    && "$(jq -r '.units[] | select(.id == "issue-9109") | .repair_hint' "$UNITS")" == 'R1 engine/sample.sh:12 — fix the reviewed finding' \
    && "$(jq -r '[.units[] | select(.id == "issue-9109") | .history[] | select(.stage == "supervisor-requeue" and ((.result // "") | startswith("budget park repair pass:")))] | length' "$UNITS")" == 1 ]] \
  || fail "an arbitration-budget park with an open PR did not get one repair pass: $(unit_json issue-9109)"
[[ "$(stage pr-9161)" == repair-pending && "$(jq -r '.units[] | select(.id == "pr-9161") | .issue' "$UNITS")" == 9201 \
    && "$(events pr-9161)" == *supervisor-cap-default,supervisor-requeue && "$(cat "$CLOSES")" != *9161* ]] \
  || fail "a no-issue cap park did not create a ticket and get one repair pass: $(unit_json pr-9161)"
grep -Fq 'Continue work from PR #9161' "$CREATES" \
  && grep -Fq -- '--label ready-for-agent --label auto-filed' "$CREATES" \
  || fail "the auto-filed ticket did not preserve the PR intent or ready lane: $(cat "$CREATES")"
set_unit pr-9161 '.stage="parked" | .parked_reason="supervisor-budget" | .history += [{stage:"supervisor-budget-park",result:"arbitration budget exhausted again",at:"2026-11-01T02:30:00Z"}]'
dead_park_exit
[[ "$(stage pr-9161)" == closed && "$(tail -1 "$ROUTES")" == 9201 && "$(tail -1 "$CLOSES")" == 9161 ]] \
  || fail "a no-issue unit that did not converge after its repair pass did not recut and close its PR: $(unit_json pr-9161)"
[[ "$(stage issue-9162)" == repair-pending && "$(jq -r '.units[] | select(.id == "issue-9162") | .repair_hint' "$UNITS")" == 'R1 fix the reviewed finding' \
    && "$(jq -r '[.units[] | select(.id == "issue-9162") | .history[] | select(.stage == "supervisor-requeue" and ((.result // "") | startswith("reopened over-cap repair pass:")))] | length' "$UNITS")" == 1 ]] \
  || fail "a reopened over-cap unit did not get one repair pass: $(unit_json issue-9162)"
routes_before="$(wc -l < "$ROUTES")"; closes_before="$(wc -l < "$CLOSES")"
dead_park_exit
[[ "$(stage issue-9109)" == repair-pending && "$(events issue-9109 | tr ',' '\n' | grep -c '^supervisor-requeue$')" == 1 \
    && "$(wc -l < "$ROUTES")" == "$routes_before" && "$(wc -l < "$CLOSES")" == "$closes_before" ]] \
  || fail "the one-shot repair exit looped on a second pass: $(unit_json issue-9109)"
set_unit issue-9109 '.stage = "parked" | .parked_reason = "supervisor-budget" | .history += [{stage:"supervisor-budget-park",result:"arbitration budget exhausted again",at:"2026-11-09T02:00:00Z"}]'
dead_park_exit
[[ "$(stage issue-9109)" == parked && "$(jq -r '[.units[] | select(.id == "issue-9109") | .history[] | select(.stage == "supervisor-requeue" and ((.result // "") | startswith("budget park repair pass:")))] | length' "$UNITS")" == 1 ]] \
  || fail "a later arbitration-budget park repeated the one-shot repair: $(unit_json issue-9109)"

# Owned, other-class and in-flight handoff units are untouched; the three above prove the pass ran.
for id in issue-9102 issue-9105 issue-9106 issue-9108 issue-9110 issue-9111 issue-9112 issue-9113 issue-9114 issue-9115 issue-9163 issue-9164 issue-9165; do
  [[ "$(stage "$id")" == parked && "$(events "$id")" != *dead-park-exit* ]] || fail "$id must stay parked and untouched: $(unit_json "$id")"
done
[[ "$(stage issue-9162)" == repair-pending && "$(jq -r '[.units[] | select(.id == "issue-9162") | .history[] | select(.stage == "supervisor-requeue" and ((.result // "") | startswith("reopened over-cap repair pass:")))] | length' "$UNITS")" == 1 ]] \
  || fail "a reopened over-cap unit got a duplicate repair pass: $(unit_json issue-9162)"
set_unit issue-9162 '.stage="supervisor-review" | .history += [{stage:"review-request-changes",at:"2026-11-01T03:00:00Z"}]'
dead_park_exit
[[ "$(stage issue-9162)" == closed && "$(tail -1 "$ROUTES")" == 9162 && "$(tail -1 "$CLOSES")" == 9162 ]] \
  || fail "a reopened unit that did not converge after its repair pass did not recut and close its PR: $(unit_json issue-9162)"

# A unit that parks again within 24h is not exited again; a day later it gets a recut again, not a requeue.
set_unit issue-9104 '.stage = "parked" | .recut_routed = null | .history += [{stage:"supervisor-budget-park",result:"stop-loss budget",at:"2026-11-09T00:00:00Z"}]'
: > "$ROUTES"; : > "$CLOSES"
dead_park_exit
[[ "$(stage issue-9104)" == parked && ! -s "$ROUTES" && ! -s "$CLOSES" ]] || fail "second exit inside 24h: $(unit_json issue-9104)"
old="$(date -u -d '25 hours ago' +%Y-%m-%dT%H:%M:%SZ)"
set_unit issue-9104 "(.history[] | select(.stage == \"dead-park-exit\") | .at) = \"$old\""
dead_park_exit
[[ "$(stage issue-9104)" == closed && "$(cat "$ROUTES")" == 9104 && "$(cat "$CLOSES")" == 9104 ]] || fail "no recut 25 h after the first exit: $(unit_json issue-9104)"
[[ "$(events issue-9104)" == *supervisor-budget-park,dead-park-exit,supervisor-budget-recut ]] || fail "events: $(events issue-9104)"

# A refused route leaves the unit parked and the PR open; the exit marker still holds it for 24h.
scheduler_route_to_recut() { return 1; }
jq -c --arg id issue-9120 '.units += [{id:$id,issue:9120,pr:9120,branch:"agent/issue-9120",stage:"parked",parked_reason:"repair-breaker",history:[{stage:"repair-breaker",result:"x",at:"2026-11-01T00:00:00Z"}]}]' "$UNITS" | write_state "$UNITS"
: > "$CLOSES"
dead_park_exit
[[ "$(stage issue-9120)" == parked && ! -s "$CLOSES" && "$(events issue-9120)" == repair-breaker,dead-park-exit,supervisor-budget-park ]] || fail "refused route: $(unit_json issue-9120)"
dead_park_exit
[[ "$(events issue-9120)" == repair-breaker,dead-park-exit,supervisor-budget-park ]] || fail "refused route retried inside 24h: $(events issue-9120)"

# At most DEAD_PARK_EXIT_PER_TICK exits per tick.
scheduler_route_to_recut() { fixture_route_to_completed_recut "$1"; }
for n in 9131 9132 9133; do
  jq -c --arg id "issue-$n" --argjson n "$n" '.units += [{id:$id,issue:$n,branch:("agent/"+$id),stage:"parked",parked_reason:"repair-breaker",history:[{stage:"repair-breaker",result:"x",at:"2026-11-01T00:00:00Z"}]}]' "$UNITS" | write_state "$UNITS"
done
: > "$ROUTES"
DEAD_PARK_EXIT_PER_TICK=2 dead_park_exit
[[ "$(wc -l < "$ROUTES")" == 2 ]] || fail "per-tick cap not held: $(cat "$ROUTES")"
set_unit issue-9133 '.supervisor_owned=true' # isolate the one intentionally left queued by the cap case

# Only the dead-park route salvages commits, dirty work and every stash before recutting.
WT_ROOT="$fixture/worktrees"; mkdir -p "$WT_ROOT"
SALVAGE_ORIGIN="$fixture/origin.git"
git init --bare -q "$SALVAGE_ORIGIN"
PUSHES="$fixture/pushes"; SAYS="$fixture/says"; INBOX="$fixture/inbox"
: > "$PUSHES"; : > "$SAYS"; : > "$INBOX"
export INBOX
SCHEDULER_AGENT_LIB="$fixture/agent-lib.sh"
cat > "$SCHEDULER_AGENT_LIB" <<'EOF'
supervisor_inbox_append_once() {
  if [[ -s "$INBOX" ]] && grep -Fq -- "$1"$'\t' "$INBOX"; then return 0; fi
  printf '%s\t%s\n' "$1" "$2" >> "$INBOX"
}
EOF
say() { printf '%s\n' "$*" >> "$SAYS"; }
guarded_write() {
  local destination=""
  for destination in "$@"; do :; done
  printf '%s\n' "${destination#*:}" >> "$PUSHES"
  if [[ "${SALVAGE_FAIL:-false}" == true ]]; then echo 'stubbed salvage push failure' >&2; return 1; fi
}
make_salvage_worktree() {
  local id="$1" wt="$WT_ROOT/wt-issue-$1"
  mkdir -p "$wt"
  git -C "$wt" -c init.defaultBranch=main init -q
  git -C "$wt" config user.name 'Scheduler Test'
  git -C "$wt" config user.email 'scheduler-test@example.invalid'
  printf 'base\n' > "$wt/tracked.txt"
  git -C "$wt" add tracked.txt
  git -C "$wt" -c user.name='Scheduler Test' -c user.email='scheduler-test@example.invalid' commit -qm base
  git -C "$wt" remote add origin "$SALVAGE_ORIGIN"
  git -C "$wt" push -q --force origin HEAD:refs/heads/main
  git -C "$wt" fetch -q origin
  printf 'unpublished head\n' > "$wt/head.txt"
  git -C "$wt" add head.txt
  git -C "$wt" -c user.name='Scheduler Test' -c user.email='scheduler-test@example.invalid' commit -qm unpublished
  git -C "$wt" update-ref refs/remotes/origin/stale HEAD
  printf 'stashed one\n' > "$wt/tracked.txt"
  git -C "$wt" stash push -qm 'saved work one'
  printf 'stashed two\n' > "$wt/tracked.txt"
  git -C "$wt" stash push -qm 'saved work two'
  printf 'untracked dirty work\n' > "$wt/untracked.txt"
  jq -c --arg id "issue-$id" --argjson issue "$id" '.units += [{id:$id,issue:$issue,branch:("agent/"+$id),stage:"parked",parked_reason:"supervisor-budget",history:[{stage:"supervisor-budget-park",result:"stop-loss budget",at:"2026-11-01T01:00:00Z"}]}]' "$UNITS" | write_state "$UNITS"
}
make_salvage_worktree 9116
set_unit issue-9116 '.parked_reason="token-hard-park" | .history[-1].stage="token-park" | .history[-1].result="hard: 2400000 lifetime fresh tokens"'
: > "$ROUTES"; : > "$PUSHES"; : > "$SAYS"; : > "$INBOX"
dead_park_exit
[[ "$(stage issue-9116)" == closed && "$(events issue-9116)" == *dead-park-exit,supervisor-budget-recut ]] || fail "salvaged worktree did not recut: $(unit_json issue-9116)"
[[ "$(cat "$ROUTES")" == 9116 ]] || fail "salvaged unit did not route: $(cat "$ROUTES")"
[[ "$(wc -l < "$PUSHES")" == 4 ]] || fail "expected HEAD, dirty and stash pushes: $(cat "$PUSHES")"
base_ref="$(sed -n '1p' "$PUSHES")"
[[ "$base_ref" =~ ^refs/heads/salvage/issue-9116-[0-9]{8}T[0-9]{6}Z$ ]] || fail "unexpected HEAD salvage ref: $base_ref"
[[ "$(sed -n '2p' "$PUSHES")" == "$base_ref-dirty" && "$(sed -n '3p' "$PUSHES")" == "$base_ref-stash0" && "$(sed -n '4p' "$PUSHES")" == "$base_ref-stash1" ]] || fail "unexpected dirty/stash refs: $(cat "$PUSHES")"
salvage_line="$(grep -F 'dead-park salvage unit=issue-9116 refs=' "$SAYS")"
[[ "$(grep -Fc 'dead-park salvage unit=issue-9116 refs=' "$SAYS")" == 1 && "$salvage_line" == *"$base_ref"* && "$salvage_line" == *"$base_ref-dirty"* && "$salvage_line" == *"$base_ref-stash0"* && "$salvage_line" == *"$base_ref-stash1"* ]] || fail "missing one salvage say line with refs: $(cat "$SAYS")"
inbox_line="$(cat "$INBOX")"
[[ "$(wc -l < "$INBOX")" == 1 && "$inbox_line" == *$'dead-park-salvage:issue-9116\tdead-park-salvage unit=issue-9116 refs='* && "$inbox_line" == *"$base_ref"* && "$inbox_line" == *"$base_ref-dirty"* && "$inbox_line" == *"$base_ref-stash0"* && "$inbox_line" == *"$base_ref-stash1"* ]] || fail "missing salvage inbox line: $inbox_line"

# Non-stale tracker parents stay parked and get one idempotent inbox notice with their slice PR.
tracker_issue=9141; tracker_child=9142; tracker_pr=9143; tracker_unit="issue-$tracker_issue"
jq -c --arg id "$tracker_unit" --argjson issue "$tracker_issue" --argjson pr "$tracker_pr" \
  '.units += [{id:$id,issue:$issue,pr:$pr,branch:("agent/"+$id),stage:"parked",parked_reason:"repair-breaker",history:[{stage:"repair-breaker",result:"repeat repairs",at:"2026-11-01T00:00:00Z"}]}]' "$UNITS" | write_state "$UNITS"
ISSUE_STATES="$(jq -cn --argjson issue "$tracker_issue" --argjson child "$tracker_child" \
  '{($issue|tostring):{state:"ready-for-agent",tracker_parent:true,recut_children:[$child]}}')"
: > "$ROUTES"; : > "$INBOX"
dead_park_exit
tracker_key="dead-park-tracker-parent:$tracker_unit"
tracker_line="$(grep -F -- "$tracker_key"$'\t' "$INBOX" || true)"
[[ "$(cat "$OPEN_CHILD_LOOKUPS")" == "$tracker_child" ]] \
  || fail "tracker fixture did not verify its open child: child=$(cat "$OPEN_CHILD_LOOKUPS")"
[[ "$(stage "$tracker_unit")" == parked && "$(events "$tracker_unit")" == repair-breaker ]] \
  || fail "tracker parent got a dead-park exit: $(unit_json "$tracker_unit")"
if grep -Fxq -- "$tracker_issue" "$ROUTES"; then fail "tracker parent was routed: $(cat "$ROUTES")"; fi
[[ "$(grep -Fc -- "$tracker_key"$'\t' "$INBOX" || true)" == 1 && "$tracker_line" == "$tracker_key"$'\t'* \
    && "$tracker_line" == *"issue=#$tracker_issue"* && "$tracker_line" == *"slice-pr=$tracker_pr"* ]] \
  || fail "tracker parent inbox line missing unit, issue or slice PR: $tracker_line"
dead_park_exit
[[ "$(grep -Fc -- "$tracker_key"$'\t' "$INBOX" || true)" == 1 && "$(events "$tracker_unit")" == repair-breaker ]] \
  || fail "tracker parent notice repeated or unit was routed: $(cat "$INBOX")"
if grep -Fxq -- "$tracker_issue" "$ROUTES"; then fail "tracker parent was routed on a second pass: $(cat "$ROUTES")"; fi
set_unit "$tracker_unit" '.supervisor_owned=true'

# A stale tracker flag that the shared helper proves leaf state must still recut.
stale_tracker_issue=9144; stale_tracker_unit="issue-$stale_tracker_issue"
jq -c --arg id "$stale_tracker_unit" --argjson issue "$stale_tracker_issue" \
  '.units += [{id:$id,issue:$issue,branch:("agent/"+$id),stage:"parked",parked_reason:"repair-breaker",history:[{stage:"repair-breaker",result:"repeat repairs",at:"2026-11-01T00:00:00Z"}]}]' "$UNITS" | write_state "$UNITS"
ISSUE_STATES="$(jq -cn --argjson parent "$tracker_issue" --argjson child "$tracker_child" --argjson issue "$stale_tracker_issue" \
  '{($parent|tostring):{state:"tracker",tracker_parent:true,recut_children:[$child]},($issue|tostring):{state:"ready-for-agent",tracker_parent:true,recut_children:[]}}')"
: > "$ROUTES"; : > "$NATIVE_SUBISSUE_LOOKUPS"
dead_park_exit
[[ "$(stage "$stale_tracker_unit")" == closed && "$(cat "$NATIVE_SUBISSUE_LOOKUPS")" == "$stale_tracker_issue" ]] \
  || fail "stale tracker flag did not pass the helper and recut: $(unit_json "$stale_tracker_unit")"
if ! grep -Fxq -- "$stale_tracker_issue" "$ROUTES"; then fail "stale tracker flag did not recut: $(cat "$ROUTES")"; fi

# If a tracker child-list read is unavailable, keep the tracker parked.
unavailable_tracker_issue=9145; unavailable_tracker_unit="issue-$unavailable_tracker_issue"
jq -c --arg id "$unavailable_tracker_unit" --argjson issue "$unavailable_tracker_issue" \
  '.units += [{id:$id,issue:$issue,branch:("agent/"+$id),stage:"parked",parked_reason:"repair-breaker",history:[{stage:"repair-breaker",result:"repeat repairs",at:"2026-11-01T00:00:00Z"}]}]' "$UNITS" | write_state "$UNITS"
ISSUE_STATES="$(jq -cn --argjson issue "$unavailable_tracker_issue" \
  '{($issue|tostring):{state:"tracker",tracker_parent:true,recut_children:[]}}')"
: > "$ROUTES"; : > "$NATIVE_SUBISSUE_LOOKUPS"
dead_park_exit
[[ "$(stage "$unavailable_tracker_unit")" == parked \
    && "$(cat "$NATIVE_SUBISSUE_LOOKUPS")" == "$unavailable_tracker_issue" \
    && ! -s "$ROUTES" ]] || fail "unavailable tracker child read changed the parked route: $(unit_json "$unavailable_tracker_unit")"
set_unit "$unavailable_tracker_unit" '.supervisor_owned=true'
# A stale tracking ref that still contains an unpushed HEAD is pruned before the selector decides to skip it.
stale_issue="$((BASHPID + 101))"; stale_unit="issue-$stale_issue"; stale_wt="$WT_ROOT/wt-issue-$stale_issue"
mkdir -p "$stale_wt"
git -C "$stale_wt" -c init.defaultBranch=main init -q
git -C "$stale_wt" config user.name 'Scheduler Test'
git -C "$stale_wt" config user.email 'scheduler-test@example.invalid'
printf 'published base\n' > "$stale_wt/tracked.txt"
git -C "$stale_wt" add tracked.txt
git -C "$stale_wt" -c user.name='Scheduler Test' -c user.email='scheduler-test@example.invalid' commit -qm base
git -C "$stale_wt" remote add origin "$SALVAGE_ORIGIN"
git -C "$stale_wt" push -q --force origin HEAD:refs/heads/main
git -C "$stale_wt" fetch -q origin
printf 'unpublished head\n' > "$stale_wt/head.txt"
git -C "$stale_wt" add head.txt
git -C "$stale_wt" -c user.name='Scheduler Test' -c user.email='scheduler-test@example.invalid' commit -qm unpublished
git -C "$stale_wt" update-ref refs/remotes/origin/stale HEAD
[[ -n "$(git -C "$stale_wt" branch -r --contains HEAD)" ]] || fail 'stale-ref fixture does not contain HEAD'
jq -c --arg id "$stale_unit" --argjson issue "$stale_issue" '.units += [{id:$id,issue:$issue,branch:("agent/"+$id),stage:"parked",parked_reason:"supervisor-budget",history:[{stage:"supervisor-budget-park",result:"stop-loss budget",at:"2026-11-01T01:00:00Z"}]}]' "$UNITS" | write_state "$UNITS"
: > "$ROUTES"; : > "$PUSHES"; : > "$SAYS"; : > "$INBOX"
dead_park_exit
stale_ref="$(cat "$PUSHES")"
[[ "$(stage "$stale_unit")" == closed && "$(cat "$ROUTES")" == "$stale_issue" && "$stale_ref" =~ ^refs/heads/salvage/$stale_unit-[0-9]{8}T[0-9]{6}Z$ && "$(wc -l < "$INBOX")" == 1 ]] || fail "stale remote-tracking ref skipped salvage: $(unit_json "$stale_unit") route=$(cat "$ROUTES") expected=$stale_issue inbox_lines=$(wc -l < "$INBOX") pushes=$stale_ref"

# A stale local remote-tracking view that refreshes to show HEAD already on origin needs no salvage ref, then recuts.
recovered_issue="$BASHPID"; recovered_unit="issue-$recovered_issue"; recovered_wt="$WT_ROOT/wt-$recovered_unit"
mkdir -p "$recovered_wt"
git -C "$recovered_wt" -c init.defaultBranch=main init -q
git -C "$recovered_wt" config user.name 'Scheduler Test'
git -C "$recovered_wt" config user.email 'scheduler-test@example.invalid'
printf 'already on origin\n' > "$recovered_wt/tracked.txt"
git -C "$recovered_wt" add tracked.txt
git -C "$recovered_wt" -c user.name='Scheduler Test' -c user.email='scheduler-test@example.invalid' commit -qm published
git -C "$recovered_wt" remote add origin "$SALVAGE_ORIGIN"
git -C "$recovered_wt" push -q --force origin HEAD:refs/heads/main
git -C "$recovered_wt" update-ref -d refs/remotes/origin/main
[[ -z "$(git -C "$recovered_wt" branch -r --contains HEAD)" ]] || fail 'stale-ref fixture unexpectedly has a current remote-tracking ref'
jq -c --arg id "$recovered_unit" --argjson issue "$recovered_issue" '.units += [{id:$id,issue:$issue,branch:("agent/"+$id),stage:"parked",parked_reason:"supervisor-budget",history:[{stage:"supervisor-budget-park",result:"stop-loss budget",at:"2026-11-01T01:00:00Z"}]}]' "$UNITS" | write_state "$UNITS"
: > "$ROUTES"; : > "$PUSHES"; : > "$SAYS"; : > "$INBOX"
dead_park_exit
[[ "$(stage "$recovered_unit")" == closed && "$(cat "$ROUTES")" == "$recovered_issue" && ! -s "$PUSHES" && ! -s "$INBOX" ]] || fail "refreshed remote HEAD did not recut without salvage: $(unit_json "$recovered_unit")"

# A failed salvage push records its error in the park and never routes the issue.
make_salvage_worktree 9117
set_unit issue-9117 '.parked_reason="token-hard-park" | .history[-1].stage="token-park" | .history[-1].result="hard: 2400000 lifetime fresh tokens"'
: > "$ROUTES"; : > "$PUSHES"; : > "$SAYS"; : > "$INBOX"
SALVAGE_FAIL=true dead_park_exit
[[ "$(stage issue-9117)" == parked && "$(jq -r '.units[] | select(.id == "issue-9117") | .parked_reason' "$UNITS")" == token-hard-park && ! -s "$ROUTES" ]] || fail "failed salvage must stay parked: $(unit_json issue-9117)"
[[ "$(jq -r '.units[] | select(.id == "issue-9117") | .note' "$UNITS")" == *'stubbed salvage push failure'* ]] || fail "salvage push error missing from note: $(unit_json issue-9117)"
pushes_before="$(wc -l < "$PUSHES")"
dead_park_exit
[[ "$(stage issue-9117)" == parked && "$(wc -l < "$PUSHES")" == "$pushes_before" \
    && "$(jq -r '[.units[] | select(.id == "issue-9117") | .history[] | select(.stage == "dead-park-exit")] | length' "$UNITS")" == 1 ]] \
  || fail "a token-hard-park salvage failure retried its one exit: $(unit_json issue-9117)"

NOW_EPOCH="$(date -u +%s)"
PARK_EXPIRY_HOURS_JSON='{"session-owned":24,"issue-held":168,"on-hold":168,"ticket-stop-loss":72,"recut-children":168,"dep-dead-repeat":72}'
expiry_parked_unit() {
  local id="$1" issue="$2" reason="$3" age_hours="$4" at park_stage
  at="$(date -u -d "@$((NOW_EPOCH - age_hours * 3600))" +%Y-%m-%dT%H:%M:%SZ)"
  case "$reason" in
    session-owned) park_stage=session-owned-release ;;
    issue-held) park_stage=supervisor-issue-held ;;
    on-hold) park_stage=size-recut-held ;;
    ticket-stop-loss|recut-children) park_stage=supervisor-budget-park ;;
    dep-dead-repeat) park_stage=supervisor-park ;;
    *) park_stage=fixture-park ;;
  esac
  jq -cn --arg id "$id" --argjson issue "$issue" --arg reason "$reason" --arg at "$at" --arg park_stage "$park_stage" \
    '{id:$id,issue:$issue,branch:("agent/"+$id),stage:"parked",parked_reason:$reason,
      unpark_condition:"fixture",history:[{stage:$park_stage,at:$at}]}
      + (if $reason == "session-owned" then {pr:$issue} else {} end)'
}

expiry_categories=(session-owned issue-held on-hold ticket-stop-loss recut-children dep-dead-repeat)
expiry_actions=(arbiter close-not-planned close-not-planned arbiter recut close-not-planned)
expiry_over_ids=(); expiry_fresh_ids=()
printf '%s\n' '{"units":[]}' > "$UNITS"
: > "$ISSUE_CLOSES"; : > "$ROUTES"
for i in "${!expiry_categories[@]}"; do
  reason="${expiry_categories[$i]}"
  limit="$(jq -er --arg reason "$reason" '.[$reason]' <<< "$PARK_EXPIRY_HOURS_JSON")"
  over_id="expiry-over-$reason"; fresh_id="expiry-fresh-$reason"
  expiry_over_ids+=("$over_id"); expiry_fresh_ids+=("$fresh_id")
  over="$(expiry_parked_unit "$over_id" "$((9300 + i * 2))" "$reason" "$((limit + 1))")"
  fresh="$(expiry_parked_unit "$fresh_id" "$((9301 + i * 2))" "$reason" "$((limit - 1))")"
  jq --argjson over "$over" --argjson fresh "$fresh" '.units += [$over,$fresh]' "$UNITS" | write_state "$UNITS"
done
dead_park_candidates="$(dead_park_exit_candidates "$(tick_prs)")"
[[ "$dead_park_candidates" != *expiry-fresh-ticket-stop-loss* ]] || fail "dead-park salvage exited ticket-stop-loss before its configured expiry: $dead_park_candidates"
session_release_census='[{"number":9300,"labels":[{"name":"session-owned"}]}]'
session_release_candidates="$(jqf -r --slurpfile census <(printf '%s' "$session_release_census") \
  --arg gated "$GATED_LABEL" --arg owned "$SESSION_OWNED_LABEL" "$SESSION_RELEASE_IDS_FILTER" "$UNITS")"
[[ "$session_release_candidates" != *expiry-over-session-owned* ]] || fail "session release re-parked an expired unit pending arbiter review: $session_release_candidates"
session_requeued_unit="$(jq -cn --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{id:"expiry-session-requeued",issue:9302,pr:9302,stage:"implement-pending",history:[{stage:"park-expiry-exit",result:"category=session-owned action=arbiter",at:$at}]}')"
jq --argjson unit "$session_requeued_unit" '.units += [$unit]' "$UNITS" | write_state "$UNITS"
session_release_census='[{"number":9300,"labels":[{"name":"session-owned"}]},{"number":9302,"labels":[{"name":"session-owned"}]}]'
session_release_candidates="$(jqf -r --slurpfile census <(printf '%s' "$session_release_census") \
  --arg gated "$GATED_LABEL" --arg owned "$SESSION_OWNED_LABEL" "$SESSION_RELEASE_IDS_FILTER" "$UNITS")"
[[ "$session_release_candidates" != *expiry-session-requeued* ]] || fail "session release re-parked a previously expired arbiter handoff: $session_release_candidates"
ISSUE_STATES='{}'
scheduler_route_to_recut() {
  printf '%s\n' "$1" >> "$ROUTES"
  jq -cn '{state:"needs-recut"}' > "$COMPLETED_RECUT_STATES/$1.json"
}
park_expiry_sweep "$NOW_EPOCH" "$PARK_EXPIRY_HOURS_JSON"
for i in "${!expiry_categories[@]}"; do
  reason="${expiry_categories[$i]}"; over_id="${expiry_over_ids[$i]}"; fresh_id="${expiry_fresh_ids[$i]}"
  expected="${expiry_actions[$i]}"
  [[ "$(stage "$over_id")" != parked ]] || fail "$reason over its limit stayed parked: $(unit_json "$over_id")"
  [[ "$(stage "$fresh_id")" == parked ]] || fail "$reason under its limit exited: $(unit_json "$fresh_id")"
  jq -e --arg reason "$reason" --arg action "$expected" \
    '[.history[] | select(.stage == "park-expiry-exit" and .result == ("category="+$reason+" action="+$action))] | length == 1' \
    <<<"$(unit_json "$over_id")" >/dev/null || fail "$reason exit did not record its category rule: $(unit_json "$over_id")"
done
[[ "$(sort "$ROUTES" | tr '\n' ' ')" == '9308 ' ]] || fail "recut expiry did not route its issue: $(cat "$ROUTES")"
[[ "$(wc -l < "$ISSUE_CLOSES")" == 3 ]] || fail "expected three not-planned issue closes with comments: $(cat "$ISSUE_CLOSES")"
grep -Fq -- '--reason not planned --comment' "$ISSUE_CLOSES" || fail "expiry close did not use the not-planned reason and comment: $(cat "$ISSUE_CLOSES")"

expiry_arbiter_report="$fixture/expiry-arbiter-report.md"
cat > "$expiry_arbiter_report" <<'REPORT'
REASON: The issue needs more information.
REJECTED: none
QUESTION: Please describe the missing acceptance detail.
ACTION: needs-info
REPORT
supervisor_apply_action expiry-over-session-owned needs-info "$expiry_arbiter_report"
[[ "$(stage expiry-over-session-owned)" == closed ]] || fail "arbiter needs-info created a human wait for an expired park: $(unit_json expiry-over-session-owned)"
! grep -Fxq 9300 "$CLOSES" || fail "session-owned arbiter close closed the owner's PR: $(cat "$CLOSES")"
jq -e '(.park_expiry_pending == null) and ([.history[] | select(.stage == "park-expiry-exit" and .result == "category=session-owned action=arbiter")] | length == 1)' \
  <<<"$(unit_json expiry-over-session-owned)" >/dev/null || fail "human-free arbiter fallback lost the recorded expiry exit: $(unit_json expiry-over-session-owned)"
supervisor_apply_action expiry-over-ticket-stop-loss park "$expiry_arbiter_report"
[[ "$(stage expiry-over-ticket-stop-loss)" == closed ]] || fail "arbiter park created another human wait for an expired park: $(unit_json expiry-over-ticket-stop-loss)"
[[ "$(wc -l < "$ISSUE_CLOSES")" == 5 ]] || fail "arbiter human-wait actions did not close not-planned with comments: $(cat "$ISSUE_CLOSES")"
founder_report="$fixture/expiry-cap-founder-report.md"
cat > "$founder_report" <<'REPORT'
REASON: A founder decision would normally be needed.
EVIDENCE: The expiry routed this unit into final cap triage.
QUESTION: Should the issue continue?
REPORT
founder_unit="$(jq -cn --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{id:"expiry-cap-founder",issue:9402,stage:"supervisor-review",history:[{stage:"park-expiry-exit",result:"category=session-owned action=arbiter",at:$at}],park_expiry_pending:{category:"session-owned",hours:24}}')"
jq --argjson unit "$founder_unit" '.units += [$unit]' "$UNITS" | write_state "$UNITS"
supervisor_apply_cap_verdict expiry-cap-founder "$founder_report" FOUNDER
[[ "$(stage expiry-cap-founder)" == closed ]] || fail "cap founder verdict created a human wait for an expired park: $(unit_json expiry-cap-founder)"
[[ "$(wc -l < "$ISSUE_CLOSES")" == 6 ]] || fail "cap founder fallback did not close not-planned with a comment: $(cat "$ISSUE_CLOSES")"
invalid_cap_unit="$(jq -cn --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{id:"expiry-cap-invalid",issue:9403,stage:"supervisor-review",supervisor_cap_reask:1,supervisor_cap_invalid_answers:["invalid first answer"],history:[{stage:"park-expiry-exit",result:"category=session-owned action=arbiter",at:$at}],park_expiry_pending:{category:"session-owned",hours:24}}')"
jq --argjson unit "$invalid_cap_unit" '.units += [$unit]' "$UNITS" | write_state "$UNITS"
supervisor_cap_triage_reask_or_park expiry-cap-invalid "$founder_report"
[[ "$(stage expiry-cap-invalid)" == closed ]] || fail "repeated invalid cap triage created a human wait for an expired park: $(unit_json expiry-cap-invalid)"
[[ "$(wc -l < "$ISSUE_CLOSES")" == 7 ]] || fail "invalid cap triage fallback did not close not-planned with a comment: $(cat "$ISSUE_CLOSES")"
jev_escalate_unit="$(jq -cn --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{id:"expiry-jev-escalate",issue:9404,stage:"supervisor-review",history:[{stage:"park-expiry-exit",result:"category=session-owned action=arbiter",at:$at}],park_expiry_pending:{category:"session-owned",hours:24}}')"
jev_park_unit="$(jq -cn --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '{id:"expiry-jev-park",issue:9405,stage:"supervisor-review",history:[{stage:"park-expiry-exit",result:"category=ticket-stop-loss action=arbiter",at:$at}],park_expiry_pending:{category:"ticket-stop-loss",hours:72}}')"
jq --argjson escalate "$jev_escalate_unit" --argjson park "$jev_park_unit" '.units += [$escalate,$park]' "$UNITS" | write_state "$UNITS"
supervisor_apply_jev_action expiry-jev-escalate escalate 0.99 expiry-event-1
supervisor_apply_jev_action expiry-jev-park park 0.99 expiry-event-2
[[ "$(stage expiry-jev-escalate)" == closed && "$(stage expiry-jev-park)" == closed ]] \
  || fail "Jev human-wait verdicts did not close expired parks: $(unit_json expiry-jev-escalate) $(unit_json expiry-jev-park)"
[[ "$(wc -l < "$ISSUE_CLOSES")" == 9 ]] || fail "Jev human-wait fallbacks did not close not-planned with comments: $(cat "$ISSUE_CLOSES")"

cap_unit="$(expiry_parked_unit expiry-cap 9400 session-owned 25)"
cap_unit="$(jq -c '.history += [{stage:"supervisor-escalated",at:"2026-12-01T00:00:00Z"},{stage:"supervisor-escalated",at:"2026-12-02T00:00:00Z"},{stage:"supervisor-escalated",at:"2026-12-03T00:00:00Z"}]' <<<"$cap_unit")"
jq --argjson unit "$cap_unit" '.units += [$unit]' "$UNITS" | write_state "$UNITS"
SUPERVISOR_ARBITER=true SUPERVISOR_CAP_TRIAGE=false park_expiry_sweep "$NOW_EPOCH" "$PARK_EXPIRY_HOURS_JSON"
[[ "$(stage expiry-cap)" == closed ]] || fail "disabled cap triage left an expired park waiting: $(unit_json expiry-cap)"
jq -e '[.history[] | select(.stage == "park-expiry-exit" and .result == "category=session-owned action=close-not-planned")] | length == 1' \
  <<<"$(unit_json expiry-cap)" >/dev/null || fail "disabled cap triage did not record the automatic close: $(unit_json expiry-cap)"

disabled_arbiter="$(expiry_parked_unit expiry-disabled-arbiter 9401 ticket-stop-loss 73)"
jq --argjson unit "$disabled_arbiter" '.units += [$unit]' "$UNITS" | write_state "$UNITS"
SUPERVISOR_ARBITER=false park_expiry_sweep "$NOW_EPOCH" "$PARK_EXPIRY_HOURS_JSON"
[[ "$(stage expiry-disabled-arbiter)" == closed ]] || fail "disabling the arbiter left an expired park waiting: $(unit_json expiry-disabled-arbiter)"
jq -e '[.history[] | select(.stage == "park-expiry-exit" and .result == "category=ticket-stop-loss action=close-not-planned")] | length == 1' \
  <<<"$(unit_json expiry-disabled-arbiter)" >/dev/null || fail "disabled arbiter fallback did not record an automatic close: $(unit_json expiry-disabled-arbiter)"
[[ "$(wc -l < "$ISSUE_CLOSES")" == 11 ]] || fail "disabled arbiter fallback did not close its issue with a comment: $(cat "$ISSUE_CLOSES")"

jq '.units |= map(.stage="closed" | del(.park_expiry_pending))' "$UNITS" | write_state "$UNITS"
disabled_session="$(expiry_parked_unit expiry-disabled-session 9410 session-owned 25)"
jq --argjson unit "$disabled_session" '.units += [$unit]' "$UNITS" | write_state "$UNITS"
printf '%s\n' '{"workers":[]}' > "$WORKERS"
ISSUE_STATES='{}'
: > "$CLOSES"; : > "$ISSUE_CLOSES"; : > "$ROUTES"
dispatch_status=0
SCHED_LOCK_HELD=false SUPERVISOR_ARBITER=false dispatch_supervisor_arbiters || dispatch_status=$?
[[ "$(stage expiry-disabled-session)" == closed ]] \
  || fail "disabled arbiter left an expired session-owned park in supervisor-review: $(unit_json expiry-disabled-session)"
[[ "$dispatch_status" == 0 ]] || fail "disabled supervisor dispatch returned $dispatch_status"
! grep -Fxq 9410 "$CLOSES" \
  || fail "disabled arbiter closed the session-owned PR: $(cat "$CLOSES")"
grep -Fq 'issue close 9410' "$ISSUE_CLOSES" \
  || fail "disabled arbiter did not close the expired session-owned issue: $(cat "$ISSUE_CLOSES")"

session_close_action="$(jq -cn --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{id:"expiry-session-action-close",issue:9505,pr:9505,stage:"supervisor-review",history:[{stage:"park-expiry-exit",result:"category=session-owned action=arbiter",at:$at}],park_expiry_pending:{category:"session-owned",hours:24}}')"
session_cap_close="$(jq -cn --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{id:"expiry-session-cap-close",issue:9506,pr:9506,stage:"supervisor-review",history:[{stage:"park-expiry-exit",result:"category=session-owned action=arbiter",at:$at}],park_expiry_pending:{category:"session-owned",hours:24}}')"
jq --argjson action "$session_close_action" --argjson cap "$session_cap_close" \
  '.units += [$action,$cap]' "$UNITS" | write_state "$UNITS"
session_close_report="$fixture/expiry-session-close-report.md"
cat > "$session_close_report" <<'REPORT'
REASON: The owning session has finished.
REJECTED: keep the PR open for the owner
ACTION: close
REPORT
supervisor_apply_action expiry-session-action-close close "$session_close_report"
session_cap_report="$fixture/expiry-session-cap-report.md"
cat > "$session_cap_report" <<'REPORT'
REASON: The owning session has finished.
EVIDENCE: The session-owned park reached final cap triage.
VERDICT: CLOSE
REPORT
supervisor_apply_cap_verdict expiry-session-cap-close "$session_cap_report" CLOSE
[[ "$(stage expiry-session-action-close)" == closed && "$(stage expiry-session-cap-close)" == closed \
  ]] \
  || fail "session-owned close verdict closed the PR instead of transferring it: $(cat "$CLOSES")"
! grep -Fxq 9505 "$CLOSES" && ! grep -Fxq 9506 "$CLOSES" \
  || fail "session-owned close verdict closed the PR instead of transferring it: $(cat "$CLOSES")"

NOW_EPOCH="$(date -u +%s)"
live_expiry="$(expiry_parked_unit expiry-session-live 9500 session-owned 25)"
live_expiry="$(jq -c '.session_ids={repair:"aaaaaaaa-0000-0000-0000-000000000001"}' <<<"$live_expiry")"
jq --argjson unit "$live_expiry" '.units = (.units | map(select(.id != $unit.id))) + [$unit]' "$UNITS" | write_state "$UNITS"
jq -cn '{workers:[{unit:"expiry-session-live",pid:9500,harvested:false}]}' > "$WORKERS"
harvest_worker_alive() { jq -e '.unit == "expiry-session-live" and .pid == 9500 and .harvested == false' <<<"$1" >/dev/null; }
: > "$CLOSES"; : > "$ISSUE_CLOSES"; : > "$ROUTES"
SUPERVISOR_ARBITER=false park_expiry_sweep "$NOW_EPOCH" "$PARK_EXPIRY_HOURS_JSON"
live_parked_at="$(jq -r '.units[] | select(.id == "expiry-session-live") | .parked_at // empty' "$UNITS")"
live_exit_count="$(jq -r '[.units[] | select(.id == "expiry-session-live") | .history[] | select(.stage == "park-expiry-exit")] | length' "$UNITS")"
[[ "$(stage expiry-session-live)" == parked \
  && "$live_parked_at" == "$(date -u -d "@$NOW_EPOCH" +%Y-%m-%dT%H:%M:%SZ)" \
  && "$live_exit_count" == 0 \
  && ! -s "$CLOSES" && ! -s "$ISSUE_CLOSES" && ! -s "$ROUTES" ]] \
  || fail "live session owner was closed or handed off instead of getting a fresh park age: parked_at=$live_parked_at exits=$live_exit_count closes=$(cat "$CLOSES") issue-closes=$(cat "$ISSUE_CLOSES") routes=$(cat "$ROUTES") unit=$(unit_json expiry-session-live)"

NOW_EPOCH="$(date -u +%s)"
hold_expires="$(date -u -d "@$((NOW_EPOCH + 86400))" +%Y-%m-%dT%H:%M:%SZ)"
hold_expired="$(date -u -d "@$((NOW_EPOCH - 60))" +%Y-%m-%dT%H:%M:%SZ)"
ALL_STATE_LABELS=(needs-triage needs-info ready-for-agent ready-for-human needs-owner checks-blocked duplicate finish-first wontfix needs-advisor needs-recut awaiting-release awaiting-pipeline-sync awaiting-pipeline-health released concluded)
hold_record() {
  jq -cn --arg expires "$2" --arg holder supervisor \
    '{holder:$holder,release_condition:"external deliverable",expires_at:$expires,stage_before:"ready-for-agent",kind:"external-deliverable",created_at:"2026-12-14T00:00:00Z"}'
}
hold_issue_view() {
  local issue="$1" record="$2" payload encoded marker
  payload="$(jq -c '{holder,release_condition,expires_at,stage_before,kind,created_at}' <<<"$record")"
  encoded="$(jq -rn --argjson record "$payload" '$record | @base64')"
  marker="<!-- zf-hold-record-v1 issue=$issue record=$encoded -->"
  jq -cn --arg marker "$marker" '{state:"open",labels:[{name:"on-hold"}],comments:[{body:$marker}]}'
}
hold_live="$(hold_record 9501 "$hold_expires")"
hold_live_view="$(hold_issue_view 9501 "$hold_live")"
hold_live_other="$(hold_record 9502 "$hold_expires")"
hold_live_other_view="$(hold_issue_view 9502 "$hold_live_other")"
hold_expired_record="$(hold_record 9503 "$hold_expired")"
hold_expired_view="$(hold_issue_view 9503 "$hold_expired_record")"
HOLD_ISSUE_VIEWS="$(jq -cn --argjson one "$hold_live_view" --argjson two "$hold_live_other_view" --argjson three "$hold_expired_view" \
  '{"9501":$one,"9502":$two,"9503":$three}')"
ISSUE_STATES="$(jq -cn --argjson one "$hold_live" --argjson two "$hold_live_other" --argjson three "$hold_expired_record" \
  '{"9501":{state:"on-hold",hold:($one + {durable_record:true})},"9502":{state:"on-hold",hold:($two + {durable_record:true})},"9503":{state:"on-hold",hold:($three + {durable_record:true})}}')"
issue_rest_view() {
  jq -cn --argjson views "$HOLD_ISSUE_VIEWS" --arg issue "$1" '$views[$issue] // empty' | jq -ce 'select(type == "object")'
}
hold_issue_key="$(jq -c '{holder,kind,release_condition,expires_at,created_at}' <<<"$hold_live")"
held_issue_unit="$(expiry_parked_unit expiry-issue-held 9501 issue-held 169 | jq -c --argjson key "$hold_issue_key" '.issue_hold={issue:9501,key:$key}')"
held_label_unit="$(expiry_parked_unit expiry-on-hold 9502 on-hold 169)"
expired_label_unit="$(expiry_parked_unit expiry-hold-expired 9503 on-hold 169)"
jq --argjson first "$held_issue_unit" --argjson second "$held_label_unit" --argjson third "$expired_label_unit" \
  '.units = (.units | map(select(.id != $first.id and .id != $second.id and .id != $third.id))) + [$first,$second,$third]' "$UNITS" | write_state "$UNITS"
: > "$CLOSES"; : > "$ISSUE_CLOSES"; : > "$ROUTES"
SUPERVISOR_ARBITER=false park_expiry_sweep "$NOW_EPOCH" "$PARK_EXPIRY_HOURS_JSON"
for id in expiry-issue-held expiry-on-hold; do
  [[ "$(stage "$id")" == parked ]] || fail "$id closed while holds.sh reported a live durable hold: $(unit_json "$id")"
done
[[ "$(stage expiry-hold-expired)" == closed && "$(grep -Fc '9503' "$ISSUE_CLOSES")" == 1 ]] \
  || fail "hold expiry did not distinguish live and expired holds: $(cat "$ISSUE_CLOSES")"
! grep -Fq 9501 "$ISSUE_CLOSES" && ! grep -Fq 9502 "$ISSUE_CLOSES" \
  || fail "a live hold was closed: $(cat "$ISSUE_CLOSES")"

NOW_EPOCH="$(date -u +%s)"
later_history="$(date -u -d "@$((NOW_EPOCH - 3600))" +%Y-%m-%dT%H:%M:%SZ)"
aged_with_activity="$(expiry_parked_unit expiry-park-age 9504 ticket-stop-loss 73 | jq -c --arg at "$later_history" '.history += [{stage:"post-park-observation",at:$at}]')"
jq --argjson unit "$aged_with_activity" '.units = (.units | map(select(.id != $unit.id))) + [$unit]' "$UNITS" | write_state "$UNITS"
ISSUE_STATES='{}'
: > "$CLOSES"; : > "$ISSUE_CLOSES"; : > "$ROUTES"
SUPERVISOR_ARBITER=false park_expiry_sweep "$NOW_EPOCH" "$PARK_EXPIRY_HOURS_JSON"
[[ "$(stage expiry-park-age)" == closed \
  && "$(jq -r '[.units[0].history[] | select(.stage == "park-expiry-exit")] | length' "$UNITS")" == 1 ]] \
  || fail "a post-park history row reset the park age: $(unit_json expiry-park-age)"

NOW_EPOCH="$(date -u +%s)"
old_park_at="$(date -u -d "@$((NOW_EPOCH - 73 * 3600))" +%Y-%m-%dT%H:%M:%SZ)"
recent_history_at="$(date -u -d "@$((NOW_EPOCH - 3600))" +%Y-%m-%dT%H:%M:%SZ)"
writer_stage_unit="$(jq -cn --arg at "$old_park_at" --arg recent "$recent_history_at" \
  '{id:"expiry-writer-stage",issue:9520,stage:"parked",parked_reason:"ticket-stop-loss",history:[
    {stage:"unit-created",at:$at},{stage:"supervisor-budget-park",at:$at},{stage:"post-park-observation",at:$recent}]}')"
parked_at_fallback="$(jq -cn --arg at "$old_park_at" --arg recent "$recent_history_at" \
  '{id:"expiry-parked-at-fallback",issue:9521,stage:"parked",parked_reason:"ticket-stop-loss",parked_at:$at,
    history:[{stage:"unit-created",at:$recent}]}')"
first_history_fallback="$(jq -cn --arg at "$old_park_at" --arg recent "$recent_history_at" \
  '{id:"expiry-first-history-fallback",issue:9522,stage:"parked",parked_reason:"ticket-stop-loss",history:[
    {stage:"unit-created",at:$at},{stage:"post-park-observation",at:$recent}]}')"
fallback_units="$(jq -cn --argjson writer "$writer_stage_unit" --argjson parked_at "$parked_at_fallback" \
  --argjson first_history "$first_history_fallback" '[$writer,$parked_at,$first_history]')"
jq '.units |= map(.stage="closed" | del(.park_expiry_pending))' "$UNITS" | write_state "$UNITS"
jq --argjson units "$fallback_units" '.units += $units' "$UNITS" | write_state "$UNITS"
ISSUE_STATES='{}'
: > "$CLOSES"; : > "$ISSUE_CLOSES"; : > "$ROUTES"
SUPERVISOR_ARBITER=false park_expiry_sweep "$NOW_EPOCH" "$PARK_EXPIRY_HOURS_JSON"
for id in expiry-writer-stage expiry-parked-at-fallback expiry-first-history-fallback; do
  [[ "$(stage "$id")" == closed ]] || fail "$id did not age out: $(unit_json "$id")"
done

NOW_EPOCH="$(date -u +%s)"
: > "$ROUTES"; : > "$ISSUE_CLOSES"
cap_units='[]'
for i in "${!expiry_categories[@]}"; do
  reason="${expiry_categories[$i]}"
  limit="$(jq -er --arg reason "$reason" '.[$reason]' <<<"$PARK_EXPIRY_HOURS_JSON")"
  unit="$(expiry_parked_unit "expiry-cap-$reason" "$((9510 + i))" "$reason" "$((limit + 1))" \
    | jq -c '.history += [
      {stage:"park-expiry-exit",result:("category=" + .parked_reason + " action=prior"),at:"2026-12-10T00:00:00Z"},
      {stage:"park-expiry-exit",result:("category=" + .parked_reason + " action=prior"),at:"2026-12-11T00:00:00Z"}]')"
  cap_units="$(jq -cn --argjson units "$cap_units" --argjson unit "$unit" '$units + [$unit]')"
done
jq --argjson units "$cap_units" \
  '.units = (.units | map(. as $unit | select(([$units[].id] | index($unit.id)) == null))) + $units' "$UNITS" | write_state "$UNITS"
SUPERVISOR_ARBITER=false park_expiry_sweep "$NOW_EPOCH" "$PARK_EXPIRY_HOURS_JSON"
for reason in "${expiry_categories[@]}"; do
  id="expiry-cap-$reason"
  jq -e --arg id "$id" '[.units[] | select(.id == $id)] as $units
    | ($units | length) == 1 and $units[0].stage == "closed"
      and ([$units[0].history[] | select(.stage == "park-expiry-exit")] | length) == 2
      and $units[0].history[-1].stage == "park-expiry-limit-close"
      and (($units[0].history[-1].result // "") | contains("limit=2"))
      and (($units[0].note // "") | contains("2 park-expiry-exit entries"))' "$UNITS" >/dev/null \
    || fail "$id did not stop after two exits with a not-planned reason: $(unit_json "$id")"
done
[[ ! -s "$ROUTES" ]] || fail "a park with two expiry exits recut again: $(cat "$ROUTES")"

echo "dead-park-exit.test.sh ok"
