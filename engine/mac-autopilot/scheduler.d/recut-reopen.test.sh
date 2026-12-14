#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/../.." && pwd -P)"
fixture="$test_env_root/recut-reopen"
mkdir -p "$fixture/repo" "$fixture/supervisor/autopi/alerts" "$AGENT_HOME/state"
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

LOG="$MAC_AUTOPILOT_RUNTIME_DIR/scheduler.log"
UNITS="$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
STAMP="2026-01-03T00:00:00Z"
NOW_EPOCH="$(date +%s)"
SCHED_LOCK_HELD=true

fail() { echo "recut-reopen.test.sh: $*" >&2; exit 1; }
SUP_LOG="$fixture/sup-calls"; : > "$SUP_LOG"
printf 'source %q\nsupervisor_inbox_append() { printf " %%s" "$1" >> %q; }\n' "$SCHEDULER_AGENT_LIB" "$SUP_LOG" > "$fixture/agent-lib-stub.sh"
SCHEDULER_AGENT_LIB="$fixture/agent-lib-stub.sh"
REPO=test/repo
intake_gh_read() {
  if [[ "$1 $2" == 'api search/issues' && "$*" == *'is:pr is:merged'* && "$*" == *'Refs #'* ]]; then
    printf '%s\n' '{"items":[]}'
  elif [[ "$1 $2" == 'api graphql' ]]; then
    printf '%s\n' '{"data":{"repository":{}}}'
  else
    return 97
  fi
}
unit_json() { jq -c --arg id "$1" '.units[] | select(.id == $id)' "$UNITS"; }
starts() { jq -n --argjson n "$TICKET_ROUND_BUDGET" '[range($n) | {stage:"write-start",at:"2026-01-01T00:00:00Z",work_type:"implement"}]'; }
# unit id, issue, last history stage, close time; state file: issue, label state, refused time ("" = none)
closed_unit() {
  jq -n --arg id "issue-$1" --argjson n "$1" --arg last "$2" --arg at "$3" --argjson starts "$(starts)" \
    '{id:$id,issue:$n,branch:("agent/issue-"+($n|tostring)),stage:"closed",history:($starts+[{stage:$last,at:$at}])}'
}
state_file() { jq -n --arg s "$2" --arg r "$3" '{state:$s} + (if $r == "" then {} else {recut_refused_at:$r} end)' > "$AGENT_HOME/state/$1.json"; }
CU_ROUTED=""
CU_REFUSE=""
scheduler_issue_transition() {
  CU_ROUTED+=" $1:$2:${3:-}"
  [[ "$1" != "$CU_REFUSE" ]] || return 1
  local state_file="$AGENT_HOME/state/$1.json" tmp="$AGENT_HOME/state/$1.json.tmp"
  jq --arg state "$2" '.state = $state' "$state_file" > "$tmp" && mv -f -- "$tmp" "$state_file"
}
# A closed unit with no restore path and no merged unit is a stopped ticket: send it to triage.
closed_unit 32 supervisor-close 2026-01-02T00:00:00Z | jq -s '{units:.}' > "$UNITS"
state_file 32 ready-for-agent ""
intake_closed_unit_rows 32
[[ "$CU_ROUTED" == " 32:needs-triage:closed-units-no-path" ]] || fail "a supervisor-closed unit must route to needs-triage with closed-units-no-path, got:$CU_ROUTED"
[[ "$(unit_json issue-32 | jq -r '.closed_units_restored_at // "none"')" == "$STAMP" ]] || fail "triage route must be marked on the unit"
[[ "$(jq -r '.state' "$AGENT_HOME/state/32.json")" == needs-triage ]] || fail "a successful route must move the issue out of ready-for-agent"
# If the issue later returns to ready-for-agent with the same terminal unit set, the marker keeps it note-only.
state_file 32 ready-for-agent ""
intake_closed_unit_rows 32
[[ "$CU_ROUTED" == " 32:needs-triage:closed-units-no-path" ]] || fail "a marked unit set must not route a second time, got:$CU_ROUTED"
[[ "$(grep -c 'intake skip issue #32: all units terminal (closed) and no restore path applies' "$LOG")" == 1 ]] || fail "a marked unit set must keep the terminal skip note once"
CU_ROUTED=""

{ closed_unit 11 supervisor-budget-recut 2026-01-02T00:00:00Z
  closed_unit 12 supervisor-budget-recut 2026-01-02T00:00:00Z
  closed_unit 13 supervisor-cap-triage-recut 2026-01-02T00:00:00Z
  closed_unit 14 supervisor-budget-recut 2026-01-02T00:00:00Z
  closed_unit 15 supervisor-budget-recut 2026-01-02T00:00:00Z; } | jq -s '{units:.}' > "$UNITS"
state_file 11 ready-for-agent 2026-01-02T00:10:00Z   # refused after the close: reopen
state_file 12 ready-for-agent ""                      # closed with no refused recut
state_file 13 ready-for-agent 2026-01-02T00:10:00Z   # cap-triage recut also reopens
state_file 14 needs-triage 2026-01-02T00:10:00Z      # issue not ready-for-agent
state_file 15 ready-for-agent 2026-01-01T12:00:00Z   # stale refusal from before the close

set_unit issue-11 '.note = "stale" | .recut_routed = true'
INTAKE_ADDED=0
[[ -n "$(ticket_budget_reason "$(unit_json issue-11)")" ]] || fail "fixture must start at the stop-loss budget"
intake_reopen_refused_recut 11 "$AGENT_HOME/state/11.json" || fail "refused recut on a ready-for-agent issue must reopen"
u="$(unit_json issue-11)"
[[ "$(jq -r '.stage' <<<"$u")" == implement-pending ]] || fail "unit not reopened: $u"
[[ -z "$(ticket_budget_reason "$u")" ]] || fail "budget not refilled"
[[ "$(jq -r '.history[-1].stage' <<<"$u")" == supervisor-requeue ]] || fail "refill must be a supervisor-requeue entry"
[[ "$(jq -r '.note' <<<"$u")" == null ]] || fail "reopen must clear the stale note"
[[ "$(jq -r '.recut_routed' <<<"$u")" == null ]] || fail "reopen must clear the route record, or a later stop-loss closes the PR with nothing routed"
intake_reopen_refused_recut 13 "$AGENT_HOME/state/13.json" || fail "cap-triage recut must reopen"
[[ "$INTAKE_ADDED" == 2 ]] || fail "each reopen must count as an intake admission, got $INTAKE_ADDED"

for n in 12 14 15; do
  ! intake_reopen_refused_recut "$n" "$AGENT_HOME/state/$n.json" || fail "issue $n must stay closed"
  [[ "$(jq -r '.stage' <<<"$(unit_json "issue-$n")")" == closed ]] || fail "issue $n changed"
done
jq --argjson u "$(closed_unit 18 supervisor-budget-recut 2026-01-02T00:00:00Z)" '.units += [$u]' "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"
jq -n '{state:"ready-for-agent",recut_refused_at:"2026-01-02T00:10:00Z",hold:{holder:"supervisor",kind:"production-access",expires_at:"2026-01-02T01:00:00Z"}}' > "$AGENT_HOME/state/18.json"
! intake_reopen_refused_recut 18 "$AGENT_HOME/state/18.json" || fail "a held issue must not reopen its recut-closed unit"
[[ "$(jq -r '.stage' <<<"$(unit_json issue-18)")" == closed ]] || fail "issue 18 reopened under a hold"

# Second stop-loss after the reopen, then a second refused recut: stays closed, one log line.
set_unit issue-11 ".history += $(starts) | .history += [{stage:\"supervisor-budget-recut\",at:\"2026-01-03T01:00:00Z\"}] | .stage = \"closed\""
state_file 11 ready-for-agent 2026-01-03T01:10:00Z
for _ in 1 2; do ! intake_reopen_refused_recut 11 "$AGENT_HOME/state/11.json" || fail "second stop-loss must not reopen"; done
[[ "$(jq -r '.stage' <<<"$(unit_json issue-11)")" == closed ]] || fail "second stop-loss reopened the unit"
[[ "$(grep -c 'issue-11 issue=#11: stop-loss budget already refilled once' "$LOG")" == 1 ]] || fail "expected exactly one log line"
NOW_EPOCH="$(date -u -d '2026-01-03T02:10:00Z' +%s)"
rm -f -- "$UNITS.view"
intake_skip_refused_recut 11 issue-11
[[ "$(jq -r '.stage' <<<"$(unit_json issue-11)")" == supervisor-review ]] || fail "spent refusal did not enter supervisor review"
[[ "$(jq '[.units[] | select(.id == "issue-11") | .history[] | select(.stage == "supervisor-escalated")] | length' "$UNITS")" == 1 ]] || fail "spent refusal requested more than one decision"
intake_skip_refused_recut 11 issue-11
rm -f -- "$UNITS.view"
intake_skip_refused_recut 11 issue-11
[[ "$(jq '[.units[] | select(.id == "issue-11") | .history[] | select(.stage == "supervisor-escalated")] | length' "$UNITS")" == 1 ]] || fail "spent refusal requested a decision again"
grep -Fq 'intake skip issue #11: unit=issue-11 stays closed, recut refused and its reopen is spent; refusal_age=3600s' "$LOG" \
  || fail "spent refusal skip did not name its age"
# A retired closed unit sits in units-archive.json: the reopen must still find it, restore it to the hot ledger, and not
# leave a second issue-16 row behind.
closed_unit 16 supervisor-budget-recut 2026-01-02T00:00:00Z | jq -s '{units:.}' > "$UNITS_ARCHIVE"
state_file 16 ready-for-agent 2026-01-02T00:10:00Z
[[ -z "$(unit_json issue-16)" ]] || fail "fixture: issue-16 must start archived only"
intake_reopen_refused_recut 16 "$AGENT_HOME/state/16.json" || fail "archived closed unit must reopen"
[[ "$(jq -r '.stage' <<<"$(unit_json issue-16)")" == implement-pending ]] || fail "archived unit not reopened"
[[ "$(jq '[.units[] | select(.id == "issue-16")] | length' "$UNITS")" == 1 ]] || fail "reopen duplicated issue-16 in the ledger"
echo "$(jq -c . "$UNITS_ARCHIVE")" | jq -e 'any(.units[]; .id == "issue-16")' >/dev/null || fail "archive row must stay (append-only)"
# The cap default records its decision after the recut event; a refused recut must still reopen that unit.
jq --argjson u "$(closed_unit 17 supervisor-cap-triage-recut 2026-01-02T00:00:00Z | jq -c '.history += [{stage:"supervisor-cap-default",at:"2026-01-02T00:00:00Z"}]')" '.units += [$u]' "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"
state_file 17 ready-for-agent 2026-01-02T00:10:00Z
intake_reopen_refused_recut 17 "$AGENT_HOME/state/17.json" || fail "a cap-default recut must reopen when recut refuses"
ix_sig=''; ix_ok=0
declare -A ix_issue=() ix_branch=() ix_pr=() ix_ref=()
declare -a ix_id=() ix_stage=() ix_prn=() ix_ep=() ix_prnum=() ix_iany=()
closed_unit 7037 supervisor-budget-recut 2026-11-18T16:59:28Z | jq -s '{units:.}' > "$UNITS_ARCHIVE"
state_file 7037 ready-for-agent 2026-11-18T17:16:21Z
rm -f -- "$UNITS.view"
[[ -z "$(unit_json issue-7037)" ]] || fail "fixture: issue-7037 must start archived only"
if intake_recut_refused issue-7037; then fail "the first refused recut must restore the archived unit"; fi
[[ "$(jq -r '.units[] | select(.id == "issue-7037") | .stage' "$UNITS")" == implement-pending ]] \
  || fail "the existing-only recut precheck must restore issue-7037 as a new unit"
[[ "$(jq -r '[.units[] | select(.id == "issue-7037") | .history[] | select(.stage == "supervisor-requeue")] | length' "$UNITS")" == 1 ]] \
  || fail "the recut restore must refill the budget exactly once"
set_unit issue-7037 '.stage = "closed" | .history += [{stage:"supervisor-budget-recut",at:"2026-11-19T04:00:00Z"}]'
state_file 7037 ready-for-agent 2026-11-19T04:10:00Z
intake_recut_refused issue-7037 || fail "a second refused recut must be marked spent"
[[ "$(jq -r '.units[] | select(.id == "issue-7037") | .stage' "$UNITS")" == closed ]] \
  || fail "the second refused recut must keep issue-7037 closed"
[[ "$(jq -r '.units[] | select(.id == "issue-7037") | .recut_reopen_refused' "$UNITS")" == true ]] \
  || fail "the second refused recut must persist the one-time marker"
grep -qF '(( existing_only )) || ! intake_reopen_refused_recut' "$engine_dir/mac-autopilot/scheduler.d/intake.sh" || fail "intake call site missing"
# Closed units under an open issue act by themselves (closed-units-auto). The exclusion is the hold, not a list of issue numbers.
cu_unit() { # issue stage last-history-stage [extra jq]
  jq -n --argjson n "$1" --arg stage "$2" --arg last "$3" '{id:("issue-"+($n|tostring)),issue:$n,branch:("agent/issue-"+($n|tostring)),stage:$stage,history:[{stage:$last,at:"2026-01-02T00:00:00Z"}]}'
}
cu_issue_unit() { # issue id stage last-history-stage
  jq -n --argjson n "$1" --arg id "$2" --arg stage "$3" --arg last "$4" '{id:$id,issue:$n,branch:("agent/issue-"+($n|tostring)),stage:$stage,history:[{stage:$last,at:"2026-01-02T00:00:00Z"}]}'
}
cu_recut_requeue_pr_closed() {
  cu_unit "$1" closed supervisor-cap-triage-recut \
    | jq '.history += [{stage:"supervisor-requeue",at:"2026-01-02T00:01:00Z"},{stage:"pr-closed",at:"2026-01-02T00:02:00Z"}]'
}
cu_state() { jq -n --argjson extra "${3:-{\}}" --arg from "$2" '{state:"ready-for-agent",state_changed_from:$from,state_changed_at:"2026-01-01T00:00:00Z"} + $extra' > "$AGENT_HOME/state/$1.json"; }
cu_episode() { jq -r '.scheduler_handoff.episode // "none"' "$AGENT_HOME/state/$1.json"; }
# A new terminal event after an earlier route is a fresh unit set, not a spent one.
cu_unit 41 closed pr-closed | jq '.closed_units_restored_at = "2026-01-03T00:00:00Z" | .history += [{stage:"pr-closed",at:"2026-01-04T00:00:00Z"}]' | jq -s '{units:.}' > "$UNITS"
cu_state 41 needs-hold
intake_closed_unit_rows 41
[[ "$CU_ROUTED" == " 41:needs-triage:closed-units-no-path" ]] || fail "a terminal event after the prior route must return to triage, got:$CU_ROUTED"
[[ "$(unit_json issue-41 | jq -r '.closed_units_restored_at')" == "$STAMP" ]] || fail "a fresh terminal event must record its new route"
# The same stale marker cannot bypass the hold guard.
cu_unit 42 closed pr-closed | jq '.closed_units_restored_at = "2026-01-03T00:00:00Z" | .history += [{stage:"pr-closed",at:"2026-01-04T00:00:00Z"}]' | jq -s '{units:.}' > "$UNITS"
cu_state 42 needs-hold '{"hold":{"holder":"head"}}'
CU_ROUTED=""
intake_closed_unit_rows 42
[[ -z "$CU_ROUTED" ]] || fail "a held issue must not route even when it has a fresh terminal event: $CU_ROUTED"
[[ "$(unit_json issue-42 | jq -r '.closed_units_restored_at')" == "2026-01-03T00:00:00Z" ]] || fail "a held issue must keep its prior route marker"
{ cu_unit 21 merged merged; cu_unit 22 closed supervisor-cap-triage-recut; cu_unit 23 closed obsolete; cu_unit 24 merged merged
  cu_unit 25 closed supervisor-cap-triage-recut; cu_unit 26 merged merged; cu_unit 27 merged merged; cu_unit 28 merged merged; } | jq -s '{units:.}' > "$UNITS"
cu_state 21 needs-hold                                   # delivered, nobody decided since: nothing acts (no signal says the PR did the whole work)
cu_state 22 needs-hold                                   # closed by a stop-loss recut: restore once
cu_state 23 needs-hold                                   # closed on purpose: stays closed
cu_state 24 needs-triage '{"state_changed_at":"2026-01-03T00:00:00Z"}'  # triage ruled after the merge: restore as the next slice
cu_state 25 needs-hold '{"hold":{"holder":"head"}}'      # held: not touched
cu_state 26 needs-hold '{"external_deliverable":{"required":true}}'
cu_state 27 needs-hold '{"attempts":4}'                  # at CONCLUDE_RUN_ATTEMPT_CAP
cu_state 28 needs-triage '{"state_changed_at":"2026-01-03T00:00:00Z"}'  # ruled after the merge, but still owed its awaiting-release write
set_unit issue-28 '.awaiting_release_pending = 99'
intake_ruling_episodes 21 22 23 24 25 26 27 28
intake_closed_unit_rows 21 22 23 24 25 26 27 28
[[ "$CU_ROUTED" == " 23:needs-triage:closed-units-no-path" ]] || fail "only the unmerged obsolete unit should route to triage, got:$CU_ROUTED"
[[ "$(cu_episode 24)" == ruling-2026-01-03T00:00:00Z ]] || fail "a triage ruling after a merge must restore it as the next slice"
[[ "$(cu_episode 22)" == "ruling-$STAMP" ]] || fail "a recut-closed unit must be restored"
[[ "$(unit_json issue-22 | jq -r .closed_units_restored_at)" == "$STAMP" ]] || fail "restore must be marked on the unit"
for n in 21 23 25 26 27 28; do [[ "$(cu_episode $n)" == none ]] || fail "issue $n must take no episode"; done
# A merged or already-handled terminal row keeps the existing note; a fresh unmerged row has already gone to triage.
intake_closed_unit_rows 21 22 23 24 25 26 27 28
[[ "$(grep -c 'intake skip issue #21: all units terminal (merged) and no restore path' "$LOG")" == 1 ]] || fail "delivered row not named exactly once: $(grep 'intake skip' "$LOG")"
[[ "$(jq -r '.state' "$AGENT_HOME/state/23.json")" == needs-triage ]] || fail "the obsolete unit set should return to automated triage"
for n in 22 24 25 26 27 28; do ! grep -q "intake skip issue #$n:" "$LOG" || fail "issue $n must not get the no-restore line"; done
# One restore per unit: the unit closes again, a later tick leaves it closed and says so once.
set_unit issue-22 '.stage = "closed" | .history += [{stage:"supervisor-cap-triage-recut",at:"2026-01-04T00:00:00Z"}]'
cu_state 22 needs-hold
for _ in 1 2; do intake_closed_unit_rows 22; done
[[ "$(cu_episode 22)" == none ]] || fail "a unit restored once must not be restored again"
[[ "$(grep -c 'issue-22 issue=#22: already restored once' "$LOG")" == 1 ]] || fail "expected exactly one refusal line"
# The hold ends: the same issue acts again.
cu_state 25 needs-hold
intake_closed_unit_rows 25
[[ "$(cu_episode 25)" == "ruling-$STAMP" ]] || fail "an issue whose hold is gone must act again"
grep -qF 'intake_closed_unit_rows "${intake_terminal_rows[@]}"' "$engine_dir/mac-autopilot/scheduler.d/intake.sh" || fail "intake call site missing"
# A recut closes its own PR; a later supervisor-requeue may be followed by the PR-close observation.
{ cu_recut_requeue_pr_closed 29; cu_unit 30 closed pr-closed; } | jq -s '{units:.}' > "$UNITS"
cu_state 29 needs-hold
cu_state 30 needs-hold
intake_closed_unit_rows 29 30
[[ "$(cu_episode 29)" == "ruling-$STAMP" ]] || fail "a recut followed by requeue and pr-closed must restore once"
[[ "$(unit_json issue-29 | jq -r '.closed_units_restored_at // "none"')" == "$STAMP" ]] || fail "recut restore must be recorded"
[[ "$(cu_episode 30)" == none && "$(unit_json issue-30 | jq -r .stage)" == closed ]] || fail "pr-closed without a recut must stay closed"
set_unit issue-29 '.stage = "closed"'
cu_state 29 needs-hold
intake_closed_unit_rows 29
[[ "$(cu_episode 29)" == none && "$(unit_json issue-29 | jq -r '.closed_units_restore_refused // false')" == true ]] || fail "recut restore must not happen twice"
jq --argjson u "$(closed_unit 31 supervisor-budget-recut 2026-01-02T00:00:00Z)" '.units += [$u]' "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"
cu_state 31 tracker '{"state_changed_at":"2026-01-03T00:00:00Z"}'
intake_ruling_episodes 31
[[ "$(cu_episode 31)" == "ruling-2026-01-03T00:00:00Z" ]] || fail "a ready ruling from tracker must record a ruling episode"
intake_ruling_episodes 31
[[ "$(cu_episode 31)" == "ruling-2026-01-03T00:00:00Z" ]] || fail "a repeated tick must not move the ruling episode"
jq --argjson u "$(closed_unit 33 supervisor-budget-recut 2026-01-02T00:00:00Z)" '.units += [$u]' "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"
cu_state 33 ready-for-agent '{"state_changed_from":"needs-info","state_changed_at":"2026-01-03T00:00:00Z"}'
intake_ruling_episodes 33
[[ "$(cu_episode 33)" == "ruling-2026-01-03T00:00:00Z" ]] || fail "a ready ruling from needs-info must reopen the closed unit"
cu_unit 38 closed supervisor-budget-recut | jq '.history = [{stage:"supervisor-budget-park",at:"2026-01-01T23:58:00Z"},{stage:"dead-park-exit",at:"2026-01-01T23:59:00Z"},{stage:"supervisor-budget-recut",at:"2026-01-02T00:00:00Z"}]' > "$UNITS.tmp"
jq -s '{units:.}' "$UNITS.tmp" > "$UNITS"
rm -f "$UNITS.tmp"
cu_state 38 needs-hold
CU_ROUTED=""
intake_closed_unit_rows 38
[[ "$(cu_episode 38)" == "ruling-$STAMP" ]] || fail "a budget-recut after dead-park-exit should use the existing restore path"
[[ "$(unit_json issue-38 | jq -r '.closed_units_restored_at // "none"')" == "$STAMP" ]] || fail "recognized budget recut must be marked restored"
[[ -z "$CU_ROUTED" ]] || fail "recognized budget recut should not route through the no-path fallback: $CU_ROUTED"
cu_unit 39 closed supervisor-recut | jq '.history = [{stage:"supervisor-budget-park",at:"2026-01-01T23:58:00Z"},{stage:"supervisor-cap-default",at:"2026-01-01T23:59:00Z"},{stage:"supervisor-recut",at:"2026-01-02T00:00:00Z"}]' | jq -s '{units:.}' > "$UNITS"
cu_state 39 needs-hold
CU_ROUTED=""
intake_closed_unit_rows 39
[[ "$(cu_episode 39)" == "ruling-$STAMP" ]] || fail "supervisor-recut after budget park must use the closed-by-recut restore path"
[[ -z "$CU_ROUTED" ]] || fail "supervisor-recut must not route through the no-path fallback: $CU_ROUTED"
cu_unit 40 closed pr-closed | jq '.history = [{stage:"supervisor-arbiter",at:"2026-01-01T23:58:00Z"},{stage:"supervisor-cap-triage-park",at:"2026-01-01T23:59:00Z"},{stage:"pr-closed",at:"2026-01-02T00:00:00Z"}]' | jq -s '{units:.}' > "$UNITS"
cu_state 40 needs-hold
CU_ROUTED=""
intake_closed_unit_rows 40
[[ "$CU_ROUTED" == " 40:needs-triage:closed-units-no-path" ]] || fail "park then pr-closed without a recut must route to triage, got:$CU_ROUTED"
[[ "$(unit_json issue-40 | jq -r '.closed_units_restored_at // "none"')" == "$STAMP" ]] || fail "park then pr-closed route must be marked"
# An obsolete unit stays note-only when another unit in the issue already merged.
{ cu_issue_unit 33 issue-33-merged merged merged; cu_issue_unit 33 issue-33-obsolete closed obsolete; } | jq -s '{units:.}' > "$UNITS"
cu_state 33 needs-hold
CU_ROUTED=""
intake_closed_unit_rows 33
[[ -z "$CU_ROUTED" ]] || fail "an issue with a merged unit must not route to triage: $CU_ROUTED"
[[ "$(grep -c 'intake skip issue #33: all units terminal (closed,merged) and no restore path applies' "$LOG")" == 1 ]] || fail "merged plus obsolete must keep the existing note"
[[ "$(unit_json issue-33-obsolete | jq -r '.closed_units_restored_at // "none"')" == none ]] || fail "merged plus obsolete must not record a routing marker"
cu_issue_unit 34 issue-34 closed merged | jq '.history += [{stage:"hold-handoff",at:"2026-01-02T00:01:00Z"},{stage:"obsolete",at:"2026-01-02T00:02:00Z"}]' | jq -s '{units:.}' > "$UNITS"
cu_state 34 needs-hold
CU_ROUTED=""
intake_closed_unit_rows 34
[[ -z "$CU_ROUTED" ]] || fail "a unit whose history merged must not route to triage: $CU_ROUTED"
# Both a durable hold and the on-hold state keep the issue out of this route.
{ cu_unit 34 closed supervisor-close; cu_unit 35 closed supervisor-close; } | jq -s '{units:.}' > "$UNITS"
cu_state 34 needs-hold '{"hold":{"holder":"head"}}'
jq -n '{state:"on-hold"}' > "$AGENT_HOME/state/35.json"
CU_ROUTED=""
intake_closed_unit_rows 34 35
[[ -z "$CU_ROUTED" ]] || fail "held issues must not route to triage: $CU_ROUTED"
# A transition refusal is logged once and does not stop the next candidate in the same tick.
{ cu_unit 36 closed supervisor-close; cu_unit 37 closed supervisor-close; } | jq -s '{units:.}' > "$UNITS"
cu_state 36 needs-hold
cu_state 37 needs-hold
CU_ROUTED=""
CU_REFUSE=36
intake_closed_unit_rows 36 37
CU_REFUSE=""
[[ "$CU_ROUTED" == " 36:needs-triage:closed-units-no-path 37:needs-triage:closed-units-no-path" ]] || fail "a refused transition must not stop later issues: $CU_ROUTED"
[[ "$(grep -c 'intake closed-units issue #36: needs-triage transition refused (closed-units-no-path); retry next tick' "$LOG")" == 1 ]] || fail "a refused transition must log one line"
[[ "$(unit_json issue-36 | jq -r '.closed_units_restored_at // "none"')" == none ]] || fail "a refused transition must leave its marker unset"
[[ "$(unit_json issue-37 | jq -r '.closed_units_restored_at // "none"')" == "$STAMP" ]] || fail "later successful transition must record its marker"
# (a) A merged unit set is noted once per state episode: one marker and one supervisor note, then a repeat pass is silent.
: > "$SUP_LOG"
cu_issue_unit 50 issue-50 closed merged | jq -s '{units:.}' > "$UNITS"
cu_state 50 needs-hold
intake_closed_unit_rows 50
[[ "$(jq -r '.closed_units_noted_at' "$AGENT_HOME/state/50.json")" == 2026-01-01T00:00:00Z ]] || fail "first merged note must write closed_units_noted_at"
[[ "$(cat "$SUP_LOG")" == " closed-units" ]] || fail "first merged note must raise the supervisor once, got:$(cat "$SUP_LOG")"
: > "$SUP_LOG"
intake_closed_unit_rows 50
[[ -z "$(cat "$SUP_LOG")" ]] || fail "a repeat pass in the same state episode must not raise the supervisor again: $(cat "$SUP_LOG")"
# (b) A state change moves state_changed_at, so the same unit set is noted again for the new episode.
jq '.state_changed_at = "2026-01-05T00:00:00Z"' "$AGENT_HOME/state/50.json" > "$AGENT_HOME/state/50.json.tmp" && mv -f -- "$AGENT_HOME/state/50.json.tmp" "$AGENT_HOME/state/50.json"
: > "$SUP_LOG"
intake_closed_unit_rows 50
[[ "$(cat "$SUP_LOG")" == " closed-units" ]] || fail "a new state episode must be noted again, got:$(cat "$SUP_LOG")"
[[ "$(jq -r '.closed_units_noted_at' "$AGENT_HOME/state/50.json")" == 2026-01-05T00:00:00Z ]] || fail "the new episode must move the marker"
# (c) The intake collection leaves a noted row out of intake_terminal_rows; a moved state puts it back.
intake_closed_unit_noted 50 || fail "a row noted for its current episode must be excluded from the collection"
jq '.state_changed_at = "2026-01-06T00:00:00Z"' "$AGENT_HOME/state/50.json" > "$AGENT_HOME/state/50.json.tmp" && mv -f -- "$AGENT_HOME/state/50.json.tmp" "$AGENT_HOME/state/50.json"
intake_closed_unit_noted 50 && fail "a row whose state moved must be live again for the collection"
grep -qF 'intake_closed_unit_noted "$n" || intake_terminal_rows+=("$n")' "$engine_dir/mac-autopilot/scheduler.d/intake.sh" || fail "intake collection does not check the note"
: > "$SUP_LOG"
cu_issue_unit 51 issue-51 closed merged | jq -s '{units:.}' > "$UNITS"
cu_state 51 needs-hold
intake_skip_note() {
  local path="$AGENT_HOME/state/$1.json" tmp="$AGENT_HOME/state/$1.json.tmp"
  jq '.state = "needs-triage" | .state_changed_at = "2026-01-07T00:00:00Z"' "$path" > "$tmp" && mv -f -- "$tmp" "$path"
}
intake_closed_unit_rows 51
[[ "$(jq -r '.state' "$AGENT_HOME/state/51.json")" == needs-triage ]] || fail "fixture did not change the issue after candidate selection"
[[ "$(jq -r '.closed_units_noted_at // "none"' "$AGENT_HOME/state/51.json")" == none ]] || fail "a changed issue must not get the stale note marker"
[[ -z "$(cat "$SUP_LOG")" ]] || fail "a changed issue must not get the stale supervisor note: $(cat "$SUP_LOG")"
echo "recut-reopen.test.sh ok"
