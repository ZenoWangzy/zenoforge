#!/usr/bin/env bash
# A marked unit reaches the arbiter once, only on proof its predecessor can never deliver; any unreadable fact means not dead.
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/.." && pwd -P)"
fail() { printf 'dep-dead-sweep.test.sh: %s\n' "$*" >&2; exit 1; }

fixture="$test_env_root/dep-dead-sweep"
mkdir -p "$fixture/repo" "$fixture/supervisor/autopi/alerts"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor" MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
export REQUIRED_PR_CHECKS_FILE="$engine_dir/mac-autopilot/required-pr-checks.json"
cp "$engine_dir/mac-autopilot/config.template.json" "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
UNITS="$MAC_AUTOPILOT_RUNTIME_DIR/units.json"; LOG="$MAC_AUTOPILOT_RUNTIME_DIR/scheduler.log"; : > "$LOG"
A="$MAC_AUTOPILOT_RUNTIME_DIR"
cancel_unit_runs() { :; }
dep_delivered_snapshot() { :; }
field() { jq -r --arg id "$1" ".units[] | select(.id==\$id) | $2" "$UNITS"; }

dead='{"id":"issue-10","issue":10,"stage":"closed","pr":510,"branch":"agent/issue-10","note":"closed for size","history":[]}'
marked() { printf '{"id":"issue-%s","issue":%s,"stage":"blocked-external","blocked_on":10,"dep_wait_delivery":10,"task":"t","branch":"agent/issue-%s","history":[]}' "$1" "$1" "$1"; }
reset() { # the dead case; each fail-closed case below breaks one fact
  printf '{"units":[%s,%s]}\n' "$dead" "$(marked 20)" > "$UNITS"
  printf '%s\n' '{"workers":[]}' > "$A/workers.json"
  DEP_DELIVERED_CACHE=(); TRACKER_KIDS=(); DEP_NATIVE_KIDS=(); rm -f "$A"/dep-fresh-*
  gh_issue_subissues_invalidate "$(gh_key_cache_repo)" 10
  PRS='[]'; PRS_RC=0; ISSUE='{"state":"tracker"}'; ISSUE_RC=0; SUBS=''; SUBS_RC=0; CHILD='CLOSED'
}
tick_prs() { printf '%s' "$PRS"; return "$PRS_RC"; }
scheduler_issue_state() { printf '%s' "$ISSUE"; return "$ISSUE_RC"; }
dep_states() { echo >> "$A/dep-states.calls"; [[ -z "$CHILD" ]] || printf '%s\t%s\t\n' "$1" "$CHILD"; }
gh() {
  case "$*" in
    *sub_issues*) [[ -z "$SUBS" ]] || jq -cn --arg children "$SUBS" '$children | split("\n") | map(select(length > 0) | tonumber | {number:.,state:"open",closed_at:null,labels:[]})'; return "$SUBS_RC" ;;
    *git/ref/heads/*) printf 'abcdef0123456789\n' ;;
    # 列表不再带 body：正文按 PR 单取，从 PRS 夹具回放
    *'--json body'*) jq -r --argjson n "$3" 'map(select(.number == $n))[0].body // ""' <<<"$PRS" ;;
  esac
}
alive() { dep_dead_sweep; [[ "$(field issue-20 .stage)" == blocked-external ]] || fail "$1: must stay blocked, got $(field issue-20 .stage)"; }

reset; dep_dead_sweep
[[ "$(field issue-20 .stage)" == supervisor-review ]] || fail "a dead predecessor must reach the arbiter: $(field issue-20 .stage)"
[[ "$(field issue-20 .dep_dead_proved)" == 10 && "$(field issue-20 .blocked_on)" == null ]] || fail 'the proof must be recorded and the wait released'
[[ "$(field issue-20 .supervisor_cap_return_stage)" == implement-pending ]] || fail 'a ruling must return the unit to work'
note="$(field issue-20 .note)"
[[ "$note" == *'#10'* && "$note" == *'agent/issue-10@abcdef012345'* && "$note" == *'closed for size'* ]] || fail "the evidence must name predecessor, branch, SHA and why: $note"

# A parked waiter gets the same automatic decision when its predecessor unit is terminal but the issue stays open and ready.
parked_waiter='{"id":"issue-20","issue":20,"stage":"parked","parked_reason":"waiting-predecessor","blocked_on":10,"unpark_condition":"#10 delivered","task":"t","branch":"agent/issue-20","history":[]}'
reset; ISSUE='{"state":"ready-for-agent"}'; printf '{"units":[%s,%s]}\n' "$dead" "$parked_waiter" > "$UNITS"; dep_dead_sweep
jq -e '.units[] | select(.id=="issue-20") | .stage=="supervisor-review" and .dep_dead_proved==10 and .dep_wait_delivery==10 and .blocked_on==null' "$UNITS" >/dev/null \
  || fail "a dead blocker must route a parked waiter to automatic arbitration: $(jq -c '.units[1]' "$UNITS")"

reset; DEP_DELIVERED_CACHE[10]=1; alive 'a delivered predecessor'
reset; jq -c '.units[0].stage="merged"' "$UNITS" > "$UNITS.t"; mv "$UNITS.t" "$UNITS"; alive 'a merged predecessor unit'
reset; jq -c '.units[0].stage="parked"' "$UNITS" > "$UNITS.t"; mv "$UNITS.t" "$UNITS"; alive 'a parked predecessor unit'
reset; printf '{"units":[%s,%s]}\n' "$(jq -c '.stage="parked" | .parked_reason="dep-dead-repeat"' <<<"$dead")" "$(marked 20)" > "$UNITS"; dep_dead_sweep
jq -e '.units[] | select(.id=="issue-20") | .stage=="supervisor-review" and .dep_dead_proved==10 and .dep_wait_delivery==10 and .blocked_on==null' "$UNITS" >/dev/null \
  || fail "a dep-dead-repeat predecessor must route its waiter through the dep-dead path: $(jq -c '.units[1]' "$UNITS")"
norow() { jq -c '.units |= map(select(.id != "issue-10"))' "$UNITS" > "$UNITS.t"; mv "$UNITS.t" "$UNITS"; }
reset; norow; ISSUE='{"state":"ready-for-agent"}'; alive 'no predecessor row on an issue that is no tracker'
reset; norow; SUBS=30; CHILD=OPEN; alive 'an open tracker with a live child'
reset; norow; ISSUE_RC=1; alive 'no predecessor row and an unreadable issue state'
reset; norow; dep_dead_sweep
[[ "$(field issue-20 .stage)" == supervisor-review ]] || fail 'an open tracker with no unit and no live child cannot deliver'
[[ "$(field issue-20 .note)" == *'open tracker with no unit'* ]] || fail "the evidence must say why: $(field issue-20 .note)"
reset; printf '%s\n' '{"workers":[{"unit":"issue-10"}]}' > "$A/workers.json"; alive 'a live worker'
reset; printf 'not json\n' > "$A/workers.json"; alive 'an unreadable worker list'
reset; printf '%s\n' '{"workers":[{"unit":"issue-10","harvested":true}]}' > "$A/workers.json"; dep_dead_sweep
[[ "$(field issue-20 .stage)" == supervisor-review ]] || fail 'a harvested worker is not live'
reset; PRS='[{"number":510,"headRefName":"x","body":""}]'; alive 'its own PR open'
reset; PRS='[{"number":600,"headRefName":"agent/issue-10","body":""}]'; alive 'a PR on its branch'
reset; PRS='[{"number":600,"headRefName":"recovered","body":"Refs #10."}]'; alive 'a PR on another branch naming it'
reset; PRS_RC=1; alive 'an unreadable PR census'
reset; ISSUE_RC=1; alive 'an unreadable issue state'
reset; ISSUE=''; alive 'an empty issue state'
reset; SUBS_RC=1; alive 'unreadable sub-issues'
reset; SUBS=30; CHILD=OPEN; alive 'an open sub-issue'
reset; ISSUE='{"state":"tracker","recut_children":[30]}'; CHILD=OPEN; alive 'an open recut child'
reset; ISSUE='{"state":"tracker","recut_children":[30]}'; CHILD=''; alive 'an unreadable child'
reset; PRS='[{"number":600,"headRefName":"other","body":"Refs #100"}]'; dep_dead_sweep
[[ "$(field issue-20 .stage)" == supervisor-review ]] || fail 'a longer issue number must not read as this predecessor'
reset; SUBS=20; CHILD=OPEN; dep_dead_sweep; release_dependency_blocks
[[ "$(field issue-20 .stage)" == implement-pending ]] || fail 'a tracker parent must release its own child without routing it as dead'
reset; ISSUE='{"state":"tracker","recut_children":[30]}'; CHILD=CLOSED; dep_dead_sweep
[[ "$(field issue-20 .stage)" == supervisor-review ]] || fail 'a closed child is not live'
reset; ISSUE='{"state":"tracker","recut_children":[30]}'; CHILD=OPEN; alive 'a live child'
grep -q 'dep-dead skip waiter=#20 predecessor=#10 live child #30' "$LOG" || fail 'a skip on a live child must name the child'
reset; printf '{"units":[%s,%s,%s]}\n' "$dead" "$(marked 20)" "$(marked 30)" > "$UNITS"; SUBS=$'20\n30'; CHILD=OPEN; dep_dead_sweep
[[ "$(field issue-30 .stage)" == supervisor-review ]] || fail 'a child waiting on the same predecessor is not live'

# One per sweep, newest first, with no state: nothing can wedge the next one.
[[ "$(field issue-20 .stage)" == blocked-external ]] || fail 'only one unit moves'
dep_dead_sweep
[[ "$(field issue-20 .stage)" == supervisor-review ]] || fail 'the next sweep moves the next unit'

# A closed issue that delivered nothing does not end a marker: only the sweep and the arbiter do (#536).
NOW_EPOCH="$(date +%s)"
closed_state() { jq -cn --argjson e "$NOW_EPOCH" --arg s "$1" '{epoch:$e,states:{"10":{state:$s,labels:""}}}' > "$A/dep-check.cache.json"; printf '%s\n' "$NOW_EPOCH" > "$A/dep-check.epoch"; }
reset; closed_state CLOSED; release_dependency_blocks
[[ "$(field issue-20 .stage):$(field issue-20 .blocked_on)" == blocked-external:10 ]] || fail "a closed undelivered predecessor released a marked unit: $(field issue-20 .stage)"
[[ "$(dep_marker_open "$(jq -c '.units[1]' "$UNITS")")" == 10 ]] || fail 'the marker must stay open on a closed undelivered predecessor'
dep_dead_sweep; [[ "$(field issue-20 .stage)" == supervisor-review ]] || fail 'the sweep must take a closed undelivered predecessor to the arbiter'
reset; closed_state CLOSED; printf '{"units":[%s,%s]}\n' "$(jq -c '.stage="implement"' <<<"$dead")" "$(marked 20)" > "$UNITS"; release_dependency_blocks
[[ "$(field issue-20 .stage)" == blocked-external ]] || fail 'a stale closed state must not release a marked unit while the predecessor still has a live unit'
reset; closed_state CLOSED; printf '{"units":[%s,%s]}\n' "$(jq -c '.stage="wontfix"' <<<"$dead")" "$(marked 20)" > "$UNITS"; release_dependency_blocks
[[ "$(field issue-20 .stage)" != blocked-external ]] || fail 'a wontfix predecessor is settled: the sweep can never prove it, so it must release'
reset; closed_state CLOSED; printf '{"units":[%s,%s,%s]}\n' "$dead" "$(jq -c '.stage="done" | .id="pr-10"' <<<"$dead")" "$(marked 20)" > "$UNITS"; release_dependency_blocks
[[ "$(field issue-20 .stage)" != blocked-external ]] || fail 'one settled row among closed rows must release: the sweep needs all rows closed'
reset; closed_state CLOSED; printf '{"units":[%s,%s,%s]}\n' "$dead" "$(jq -c '.stage="parked" | .id="pr-10"' <<<"$dead")" "$(marked 20)" > "$UNITS"; release_dependency_blocks
[[ "$(field issue-20 .stage)" != blocked-external ]] || fail 'a parked row beside a closed one must release: nothing moves it and the sweep needs all rows closed'
reset; closed_state MERGED; release_dependency_blocks
[[ "$(field issue-20 .stage)" != blocked-external ]] || fail 'a merged predecessor must release a marked unit'
reset; closed_state CLOSED; printf '{"units":[%s]}\n' "$(marked 20)" > "$UNITS"; release_dependency_blocks
[[ "$(field issue-20 .stage)" != blocked-external ]] || fail 'a closed predecessor with no unit row was closed by hand and must release'
! dep_marker_open "$(marked 20)" >/dev/null || fail 'a closed predecessor with no unit row must end the marker'
# A stale closed cache with no unit row frees nothing until one fresh read says closed (#536): open or unreadable holds.
nounit() { printf '{"units":[%s]}\n' "$(marked 20)" > "$UNITS"; }
reset; nounit; closed_state CLOSED; CHILD=OPEN
[[ "$(dep_marker_open "$(marked 20)")" == 10 ]] || fail 'a stale closed cache with a fresh OPEN read must hold the marker'
reset; nounit; closed_state CLOSED; CHILD=''
[[ "$(dep_marker_open "$(marked 20)")" == 10 ]] || fail 'a stale closed cache with an unreadable fresh read must hold the marker'
reset; nounit; closed_state CLOSED; CHILD=OPEN; release_dependency_blocks
[[ "$(field issue-20 .stage):$(field issue-20 .blocked_on)" == blocked-external:10 ]] || fail "a fresh OPEN read must keep a marked unit waiting on a stale closed cache: $(field issue-20 .stage)"
reset; nounit; closed_state CLOSED; release_dependency_blocks
[[ "$(field issue-20 .stage)" != blocked-external ]] || fail 'a fresh CLOSED read still releases a marked unit with no unit row'
reset; closed_state CLOSED; printf '{"units":[%s,%s]}\n' "$dead" "$(marked 20 | jq -c 'del(.dep_wait_delivery)')" > "$UNITS"; release_dependency_blocks
[[ "$(field issue-20 .stage)" != blocked-external ]] || fail 'an unmarked unit keeps the old release on a closed predecessor'
reset; closed_state CLOSED; printf '{"units":[%s,%s]}\n' "$dead" "$(marked 20 | jq -c '.stage="parked"')" > "$UNITS"; release_dependency_blocks
[[ "$(field issue-20 .stage)" == parked ]] || fail 'a parked marked unit must not read a closed undelivered predecessor as delivered'
# The parked-waiter loop frees a marked unit on a stale closed cache with no unit row only after a fresh CLOSED read (#536).
parked_marked() { printf '{"units":[%s]}\n' "$(marked 20 | jq -c '.stage="parked" | .parked_reason="waiting-predecessor"')" > "$UNITS"; }
reset; nounit; parked_marked; closed_state CLOSED; CHILD=OPEN; release_dependency_blocks
[[ "$(field issue-20 .stage):$(field issue-20 .dep_wait_delivery)" == parked:10 ]] || fail "a fresh OPEN read must keep a parked marked waiter on a stale closed cache: $(field issue-20 .stage)"
reset; nounit; parked_marked; closed_state CLOSED; release_dependency_blocks
[[ "$(field issue-20 .stage)" == implement-pending ]] || fail "a fresh CLOSED read must release a parked marked waiter with no unit row: $(field issue-20 .stage)"
rm -f "$A/dep-check.cache.json" "$A/dep-check.epoch"

# Proof is the only way past the marker, including a body dependency on the same predecessor.
printf '{"states":{}}\n' > "$A/dep-check.cache.json"
reset; CHILD=OPEN # no cache entry: the fresh read says the predecessor is open, so it is a real blocker
[[ -n "$(dep_marker_open "$(jq -cn '{dep_wait_delivery:10}')")" ]] || fail 'no proof: the marker holds'
ruled='[{"stage":"dep-dead-proved"},{"stage":"supervisor-requeue","decision":{"owner":"supervisor"}}]'
[[ -n "$(dep_marker_open "$(jq -cn --argjson h "$ruled" '{dep_wait_delivery:10,dep_dead_proved:11,history:$h}')")" ]] || fail 'proof of another predecessor: the marker holds'
[[ -n "$(dep_marker_open "$(jq -cn '{dep_wait_delivery:10,dep_dead_proved:10,history:[{stage:"dep-dead-proved"}]}')")" ]] || fail 'proof with no ruling: the marker holds'
[[ -n "$(dep_marker_open "$(jq -cn '{dep_wait_delivery:10,dep_dead_proved:10,history:[{stage:"dep-dead-proved"},{stage:"supervisor-requeue",result:"ownerless hold handoff"}]}')")" ]] || fail 'a handoff requeue is no ruling: the marker holds'
[[ -n "$(dep_marker_open "$(jq -cn '{dep_wait_delivery:10,dep_dead_proved:10,history:[{stage:"supervisor-requeue",decision:{owner:"supervisor"}},{stage:"dep-dead-proved"}]}')")" ]] || fail 'a ruling before the proof: the marker holds'
[[ -z "$(dep_marker_open "$(jq -cn --argjson h "$ruled" '{dep_wait_delivery:10,dep_dead_proved:10,history:$h}')")" ]] || fail 'proof and a ruling: the unit may start'
[[ -z "$(dep_marker_open "$(jq -cn '{dep_wait_delivery:10,dep_dead_proved:10,history:[{stage:"dep-dead-proved"},{stage:"supervisor-requeue",decision:{owner:"typesafe"}}]}')")" ]] || fail 'a TypeSafe requeue is a ruling too'
[[ "$(blocking_body_dependency "$(jq -cn '{body_blocked_by:[10]}')")" == 10 ]] || fail 'no proof: the body dependency blocks'
[[ "$(blocking_body_dependency "$(jq -cn '{body_blocked_by:[10],dep_dead_proved:10,history:[{stage:"dep-dead-proved"}]}')")" == 10 ]] || fail 'no ruling: the body dependency blocks'
[[ -z "$(blocking_body_dependency "$(jq -cn --argjson h "$ruled" '{body_blocked_by:[10],dep_dead_proved:10,history:$h}')")" ]] || fail 'proof and a ruling: the body dependency does not block'

# Blocking on it again after the ruling releases the waiter once, with a note and a history entry naming the blocker.
reset; jq -c '(.units[] | select(.id=="issue-20")).dep_dead_proved=10' "$UNITS" > "$UNITS.t"; mv "$UNITS.t" "$UNITS"; dep_dead_sweep
jq -e '.units[] | select(.id=="issue-20") | .stage=="implement-pending" and .blocked_on == null and .dep_wait_delivery == null and (.task | contains("no longer waits for it")) and (.history[-1].result | startswith("stopped waiting on #10:"))' "$UNITS" >/dev/null \
  || fail "a repeat must release the waiter once: $(jq -c '.units[1]' "$UNITS")"
# Blocking on it yet again does not park the unit (#3483: a parked unit has no exit): its ticket goes to needs-triage once, with a comment naming the predecessor.
triage_calls="$fixture/triage.calls"
repeat_blocked() { reset; jq -c '(.units[] | select(.id=="issue-20")) |= (.dep_dead_proved=10 | .history=[{stage:"unblocked",result:"stopped waiting on #10: x"}])' "$UNITS" > "$UNITS.t"; mv "$UNITS.t" "$UNITS"; : > "$triage_calls"; }
(
  scheduler_issue_transition() { echo "route $1 $2 $3" >> "$triage_calls"; return "${TRIAGE_RC:-0}"; }
  dispatch_issue_path_comment() { echo "comment $1 $3" >> "$triage_calls"; return "${COMMENT_RC:-0}"; }
  repeat_blocked; dep_dead_sweep; dep_dead_sweep
  jq -e '.units[] | select(.id=="issue-20") | .stage=="implement-pending" and .parked_reason==null and .unpark_condition==null and .blocked_on==null and .dep_dead_triaged==10 and (.history[-1].result | contains("needs-triage") and contains("#10"))' "$UNITS" >/dev/null \
    || fail "a repeat must send the ticket to triage and clear the park: $(jq -c '.units[1]' "$UNITS")"
  [[ "$(grep -c '^route 20 needs-triage dep-dead-repeat$' "$triage_calls")" == 1 && "$(grep -c '^comment 20 .*#10' "$triage_calls")" == 1 && "$(wc -l < "$triage_calls")" == 2 ]] \
    || fail "one route and one comment per predecessor: $(cat "$triage_calls")"
  grep -q 'dep-dead unit=issue-20 predecessor=#10 action=triaged' "$A/alerts/events.md" || fail 'a repeat must raise an alert'
  repeat_blocked; TRIAGE_RC=1 dep_dead_sweep
  [[ "$(field issue-20 .stage)" == parked && "$(field issue-20 .parked_reason)" == dep-dead-repeat && "$(grep -c comment "$triage_calls")" == 0 ]] || fail 'a refused route must park and not comment'
  dep_dead_unpark
  [[ "$(field issue-20 .stage)" == implement-pending && "$(field issue-20 .dep_dead_triaged)" == 10 ]] || fail 'the parked unit must reach triage on the next sweep'
  repeat_blocked; jq -c '(.units[] | select(.id=="issue-20")).dep_dead_triaged=10' "$UNITS" > "$UNITS.t"; mv "$UNITS.t" "$UNITS"; dep_dead_sweep
  [[ "$(field issue-20 .stage)" == supervisor-review && ! -s "$triage_calls" ]] || fail "a second block must go to the arbiter without a second route or comment: $(field issue-20 .stage) $(cat "$triage_calls")"
)

bash -c 'source "$1/test-env.sh"; source "$1/lib.sh"; issue_transition_allowed ready-for-agent needs-triage dep-dead-repeat' _ "$engine_dir" >/dev/null 2>&1 || fail 'ISSUE_TRANSITION_TABLE must allow ready-for-agent -> needs-triage for dep-dead-repeat'

# A unit parked dep-dead-repeat before the one release existed is owed it, with a note that says the predecessor delivered nothing.
parked_repeat() { marked 20 | jq -c '.stage="parked" | .parked_reason="dep-dead-repeat" | .unpark_condition="#10 delivered in the ledger or closed on GitHub" | .dep_dead_proved=10 | del(.blocked_on)'; }
reset; printf '{"units":[%s,%s]}\n' "$dead" "$(parked_repeat)" > "$UNITS"; dep_dead_unpark
jq -e '.units[] | select(.id=="issue-20") | .stage=="implement-pending" and .parked_reason == null and .unpark_condition == null and (.task | contains("closed without delivering")) and (.history[-1].result | startswith("stopped waiting on #10:") and (contains("without delivering")))' "$UNITS" >/dev/null \
  || fail "a parked unit that never had its release must get it, told the truth: $(jq -c '.units[1]' "$UNITS")"
grep -q 'dep-dead unit=issue-20 predecessor=#10 action=released' "$A/alerts/events.md" || fail 'the release must raise an alert'
# One that already had it and blocked again does not loop a worker: its ticket goes to triage.
reset; printf '{"units":[%s,%s]}\n' "$dead" "$(parked_repeat | jq -c '.history=[{stage:"unblocked",result:"stopped waiting on #10: x"}]')" > "$UNITS"
(scheduler_issue_transition() { return 0; }; dispatch_issue_path_comment() { return 0; }; dep_dead_unpark)
[[ "$(field issue-20 .stage)" == implement-pending && "$(field issue-20 .dep_dead_triaged)" == 10 ]] || fail 'a unit already released once must go to triage'
# Not proven dead: stays parked.
reset; PRS='[{"number":510,"headRefName":"x","body":""}]'; printf '{"units":[%s,%s]}\n' "$dead" "$(parked_repeat)" > "$UNITS"; dep_dead_unpark
[[ "$(field issue-20 .stage)" == parked ]] || fail 'a predecessor with an open PR is not dead: the unit stays parked'
# A blocker that later delivers clears the repeat park even after the waiter had already received its one dead-blocker release.
reset; printf '{"units":[%s,%s]}\n' "$dead" "$(parked_repeat | jq -c '.history=[{stage:"unblocked",result:"stopped waiting on #10: x"}]')" > "$UNITS"
DEP_DELIVERED_CACHE=([10]=1); dep_dead_unpark
jq -e '.units[] | select(.id=="issue-20") | .stage=="implement-pending" and .parked_reason==null and .unpark_condition==null and .dep_wait_delivery==null' "$UNITS" >/dev/null \
  || fail "a delivered predecessor must release a repeated dead-blocker park: $(field issue-20 .stage)"
# And release_dependency_blocks, which the loop calls, never reads that park as delivered.
reset; printf '{"units":[%s,%s]}\n' "$(jq -c '.stage="implement"' <<<"$dead")" "$(parked_repeat)" > "$UNITS"; closed_state CLOSED; release_dependency_blocks
[[ "$(field issue-20 .stage)" == parked ]] || fail 'a dep-dead-repeat park must not read a closed predecessor as delivered'

# A serial chain (the 2507 shape): a delivered head frees only its direct waiter; each link frees when its own predecessor delivers.
chain() { printf '{"id":"issue-%s","issue":%s,"stage":"blocked-external","blocked_on":%s,"task":"t","branch":"agent/issue-%s","history":[]}' "$1" "$1" "$2" "$1"; }
chain_cache() { jq -cn --argjson e "$NOW_EPOCH" '{epoch:$e,states:{"31":{state:"OPEN",labels:""},"32":{state:"OPEN",labels:""}}}' > "$A/dep-check.cache.json"; printf '%s\n' "$NOW_EPOCH" > "$A/dep-check.epoch"; }
reset; printf '{"units":[%s,%s,%s,%s]}\n' "$(jq -c '.id="issue-30" | .issue=30 | .stage="merged"' <<<"$dead")" "$(chain 31 30)" "$(chain 32 31)" "$(chain 33 32)" > "$UNITS"
DEP_DELIVERED_CACHE=([30]=1); chain_cache; release_dependency_blocks
[[ "$(field issue-31 .stage)" == implement-pending && "$(field issue-32 .stage)" == blocked-external && "$(field issue-33 .stage)" == blocked-external ]] \
  || fail "a delivered head must free its direct waiter only: $(field issue-31 .stage) $(field issue-32 .stage) $(field issue-33 .stage)"
DEP_DELIVERED_CACHE=([30]=1 [31]=1); release_dependency_blocks
[[ "$(field issue-32 .stage)" == implement-pending && "$(field issue-33 .stage)" == blocked-external ]] || fail 'the next link frees when its predecessor delivers'
rm -f "$A/dep-check.cache.json" "$A/dep-check.epoch"

# An issue closed as not_planned closes its open PR once and retires the unit through the terminal path; another close reason leaves it alone.
pr_unit='{"id":"issue-5148","issue":5148,"stage":"blocked-external","pr":5311,"branch":"agent/issue-5148","task":"t","history":[]}'
closed_reason() { jq -cn --argjson e "$NOW_EPOCH" --arg r "$1" '{epoch:$e,states:{"5148":{state:"CLOSED",labels:"",issue_state:"CLOSED",state_reason:$r}}}' > "$A/dep-check.cache.json"; printf '%s\n' "$NOW_EPOCH" > "$A/dep-check.epoch"; }
gh() { [[ "$1 $2" != 'pr close' ]] || printf '%s\n' "$3" >> "$fixture/pr-closes"; return 0; }
: > "$fixture/pr-closes"
reset; PRS='[{"number":5311}]'; printf '{"units":[%s]}\n' "$pr_unit" > "$UNITS"; closed_reason NOT_PLANNED; release_dependency_blocks
[[ "$(field issue-5148 .stage)" == closed && "$(cat "$fixture/pr-closes")" == 5311 ]] || fail "a not_planned close must close PR 5311 and retire the unit: $(field issue-5148 .stage) closes=$(cat "$fixture/pr-closes")"
release_dependency_blocks
[[ "$(wc -l < "$fixture/pr-closes")" == 1 ]] || fail 'the PR must be closed once'
: > "$fixture/pr-closes"
reset; PRS='[{"number":5311}]'; printf '{"units":[%s]}\n' "$pr_unit" > "$UNITS"; closed_reason COMPLETED; release_dependency_blocks
[[ "$(field issue-5148 .stage)" != closed && ! -s "$fixture/pr-closes" ]] || fail "a completed close must neither retire the unit nor close its PR: $(field issue-5148 .stage) $(cat "$fixture/pr-closes")"

# A fresh hold is memoized for DEP_CHECK_SECONDS: one GitHub read per window, not one per unit per pass; CLOSED is never memoized (#536).
calls() { wc -l < "$A/dep-states.calls" 2>/dev/null || echo 0; }
rm -f "$A/dep-states.calls"
reset; nounit; closed_state CLOSED; CHILD=OPEN
dep_marker_open "$(marked 20)" >/dev/null; dep_marker_open "$(marked 20)" >/dev/null
[[ "$(calls)" == 1 ]] || fail "two passes in one window must read GitHub once for a held marker, got $(calls)"
NOW_EPOCH=$((NOW_EPOCH + 600)); closed_state CLOSED; dep_marker_open "$(marked 20)" >/dev/null
[[ "$(calls)" == 2 ]] || fail "the held-marker memo must expire with DEP_CHECK_SECONDS, got $(calls)"
rm -f "$A/dep-states.calls" "$A"/dep-fresh-*
reset; nounit; closed_state CLOSED; CHILD=CLOSED
! dep_marker_open "$(marked 20)" >/dev/null && ! dep_marker_open "$(marked 20)" >/dev/null || fail 'a fresh CLOSED read must end the marker every time'
[[ "$(calls)" == 1 ]] || fail "a CLOSED read is read once per tick (#1286), got $(calls) reads"
STAMP=next-tick; ! dep_marker_open "$(marked 20)" >/dev/null || fail 'a CLOSED read must still end the marker on the next tick'
[[ "$(calls)" == 2 ]] || fail "a CLOSED read must not be kept past its tick, got $(calls) reads"
# A fresh MERGED under a stale CLOSED cache releases as delivered, not as a closed-issue unblock (#536).
reset; nounit; closed_state CLOSED; CHILD=MERGED; release_dependency_blocks
jq -e '.units[] | select(.id=="issue-20") | .stage != "blocked-external" and any(.released_deps[]?; .issue == 10 and .kind == "delivered")' "$UNITS" >/dev/null \
  || fail "a fresh MERGED read must release through the delivered path: $(jq -c '.units[1]' "$UNITS")"

run_end='{stage:"write-start",result:"[\"a\"]"},{stage:"write-end",result:"[]"},{stage:"blocked-on",result:"#2827"}'
req='{stage:"supervisor-requeue",result:"hold.sh --rule requeue"}'
rep() { printf '{stage:"blocker-repointed",result:"#%s closed in ledger after recut; now waits on child #%s"}' "$1" "$2"; }
runjson() { jq -cn "{history:[$run_end,$1],dropped_deps:${2:-[]}}"; }
[[ "$(unit_blocked_run_dep "$(runjson "$(rep 2827 5434),$(rep 5434 5793),$req")")" == 5793 ]] || fail 'a requeue must follow the repoint chain to its end'
[[ "$(unit_blocked_run_dep "$(runjson "$(rep 2827 5434),$req,$(rep 2827 5434),$(rep 5434 5793)")")" == 5793 ]] || fail 'a repoint repeated from the old number must not undo the chain'
[[ "$(unit_blocked_run_dep "$(runjson "$req")")" == 2827 ]] || fail 'a blocker that never moved still holds the unit after a requeue'
[[ -z "$(unit_blocked_run_dep "$(runjson "$(rep 2827 5434),$req" '[5434]')")" ]] || fail 'a blocker dropped by a reroute is no wait'
[[ "$(unit_blocked_run_dep "$(runjson "$(rep 2827 5434),$req" '[2827]')")" == 5434 ]] || fail 'dropping the old number must not drop the repointed blocker, which is a real one'
printf '{"states":{"10":{"state":"CLOSED","state_reason":"NOT_PLANNED"},"11":{"state":"CLOSED","state_reason":"COMPLETED"},"12":{"state":"OPEN"}}}\n' > "$A/dep-check.cache.json"
reset; CHILD=OPEN; printf '{"units":[]}\n' > "$UNITS"; u='{"id":"issue-30","issue":30}'
dep_cleared "$u" 10 && dep_cleared "$u" 11 || fail 'a blocker closed as not planned or completed must not hold'
dep_cleared "$u" 12 && fail 'an open blocker must hold'
dep_cleared "$u" 13 && fail 'a blocker absent from the cache and open on GitHub must hold'
CHILD=CLOSED; rm -f "$A"/dep-fresh-*; dep_cleared "$u" 13 || fail 'a blocker absent from the cache and closed on GitHub must not hold'
CHILD=''; rm -f "$A"/dep-fresh-*; dep_cleared "$u" 13 && fail 'an unreadable blocker must hold'
rm -f "$A/dep-check.cache.json"
# Every transition into blocked-external names the blocker and its source in one event, and a repeat of the same block does not add one.
reset; CHILD=OPEN; printf '{"units":[{"id":"issue-30","issue":30,"stage":"implement-pending","task":"t","history":[]}]}\n' > "$UNITS"
park_blocked issue-30 13 issue-body
jq -e '.units[0] | .stage=="blocked-external" and .blocked_on==13 and (.history | length)==1 and .history[0].stage=="blocked-on" and .history[0].result=="#13" and .history[0].blocked_on==13 and .history[0].source=="issue-body"' "$UNITS" >/dev/null \
  || fail "park_blocked must write one event naming blocker and source: $(jq -c '.units[0].history' "$UNITS")"
printf '{"units":[{"id":"issue-31","issue":31,"stage":"implement-pending","task":"t","history":[]}]}\n' > "$UNITS"
set_unit issue-31 "$(hist_blocked blocker-held 14 last-run '#14: its last run ended blocked on it') | .blocked_on=14 | .stage=\"blocked-external\""
jq -e '.units[0] | (.history | length)==1 and .history[0].stage=="blocker-held" and .history[0].blocked_on==14 and .history[0].source=="last-run" and (.history[0].result | startswith("#14"))' "$UNITS" >/dev/null \
  || fail "a dispatch re-block must write one event naming blocker and source: $(jq -c '.units[0].history' "$UNITS")"

echo 'dep-dead-sweep.test.sh: PASS'
