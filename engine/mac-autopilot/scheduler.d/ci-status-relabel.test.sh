#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/../.." && pwd -P)"
fixture="$test_env_root/ci-status-relabel"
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
LOG="$MAC_AUTOPILOT_RUNTIME_DIR/scheduler.log"
A="$MAC_AUTOPILOT_RUNTIME_DIR"
STAMP=2026-11-20T00:00:00Z
fail() { printf 'ci-status-relabel.test.sh: %s\n' "$*" >&2; exit 1; }

declare -A ISSUE_STATES=([801]=ready-for-agent [802]=on-hold [803]=needs-triage)
calls="$fixture/conclude-calls"; : > "$calls"
tick_prs() { printf '[]'; }
pr_view() { printf 'MERGED'; }
scheduler_issue_state() { printf '{"state":"%s"}\n' "${ISSUE_STATES[$1]}"; }
scheduler_conclude_merged_pr() {
  printf '%s %s\n' "$1" "$2" >> "$calls"
  [[ "${ISSUE_STATES[$1]}" == ready-for-agent ]] || return 1
  ISSUE_STATES[$1]=awaiting-release
}
REPO=test/repo
ADOPT_ISSUES='[]'
ADOPT_BLOCKER=0
issue_rest_list() { printf '%s' "$ADOPT_ISSUES"; }
issue_rest_with_context() {
  local rows
  rows="$(cat)"
  jq -c --argjson blocker "$ADOPT_BLOCKER" '[.[] | . + {blockedBy:{nodes:(if .number == $blocker then [{number:999,state:"OPEN"}] else [] end)}}]' <<<"$rows"
}
jq -cn '{units:[
  {id:"issue-801",issue:801,pr:1801,stage:"parked",history:[]},
  {id:"issue-802",issue:802,pr:1802,stage:"parked",history:[]},
  {id:"issue-803",issue:803,pr:1803,stage:"parked",history:[]}
]}' > "$UNITS"

retire_landed_pr_units
[[ "${ISSUE_STATES[801]}" == awaiting-release ]] || fail 'a merged outside-pipeline PR must move a ready-for-agent issue to awaiting-release'
[[ "${ISSUE_STATES[802]}" == on-hold ]] || fail 'an on-hold issue must keep its session-owned state'
[[ "${ISSUE_STATES[803]}" == needs-triage ]] || fail 'a needs-triage issue must keep its session-owned state'
[[ "$(cat "$calls")" == '801 1801' ]] || fail 'only the ready-for-agent issue may use the merged-PR transition'
jq -e 'all(.units[]; .stage == "merged" and .awaiting_release_pending == null and .awaiting_release_ready_only == null)' "$UNITS" >/dev/null \
  || fail 'outside-pipeline merged units must retire and clear their bounded transition marks'

echo 'ci-status-relabel.test.sh: ok'

release_scheduler_lock
acquire_scheduler_lock || fail 'probe could not take the scheduler lock'
# pr_view runs inside a $( ) capture in retire_unit_collect, so the counters must live in a file:
# a shell variable bumped inside the command substitution dies with the subshell (round 2).
probe_counts="$fixture/retire-probe-counts"
probe_write_free=0
eval "pr_view_orig() $(declare -f pr_view | sed '1d')"
eval "set_unit_orig() $(declare -f set_unit | sed '1d')"
pr_view() {
  if [[ "$(cat "$SCHED_LOCK/pid" 2>/dev/null || true)" == "$$" ]]; then echo held >>"$probe_counts"; else echo free >>"$probe_counts"; fi
  printf 'MERGED'
}
set_unit() {
  [[ "$(cat "$SCHED_LOCK/pid" 2>/dev/null || true)" == "$$" ]] || probe_write_free=$((probe_write_free + 1))
  set_unit_orig "$@"
}
jq -cn '{units:[{id:"issue-804",pr:1804,stage:"review-pending",history:[]}]}' > "$UNITS"
: >"$probe_counts"
retire_landed_pr_units
probe_free="$(grep -c '^free$' "$probe_counts" || true)"; probe_held="$(grep -c '^held$' "$probe_counts" || true)"
[[ "$probe_free" -ge 1 && "$probe_held" == 0 ]] || fail "retire's pr_view ran under the ledger lock (free=$probe_free held=$probe_held)"
[[ "$probe_write_free" == 0 ]] || fail "$probe_write_free retire writes ran with the lock released"
jq -e '.units[0].stage == "merged"' "$UNITS" >/dev/null || fail 'the merged outside-pipeline PR did not retire: '"$(jq -c '.units[0]' "$UNITS")"
grep -q 'unit=issue-804 PR#1804 already merged on GitHub; retired before dispatch' "$LOG" || fail 'the retire line is missing'
# the unit changes while the lock is released: the stale decision is not written
: > "$LOG"
jq -cn '{units:[{id:"issue-804",pr:1804,stage:"review-pending",history:[]}]}' > "$UNITS"
pr_view() {
  if [[ "$(cat "$SCHED_LOCK/pid" 2>/dev/null || true)" == "$$" ]]; then echo held >>"$probe_counts"; else echo free >>"$probe_counts"; fi
  # a concurrent writer landed the unit while the ledger lock was released
  jq '(.units[] | select(.id=="issue-804") | .stage) = "landed"' "$UNITS" > "$UNITS.p" && mv "$UNITS.p" "$UNITS"
  printf 'MERGED'
}
retire_landed_pr_units
jq -e '.units[0].stage == "landed" and (.units[0].history | length) == 0' "$UNITS" >/dev/null \
  || fail 'a stale retire decision was written: '"$(jq -c '.units[0]' "$UNITS")"
grep -q 'retire skip unit=issue-804' "$LOG" || fail 'the stale retire skip did not log its one line'
adopt_gh_calls="$fixture/adopt-gh-calls"
intake_gh_read() {
  local issue pr
  case "$1 $2" in
    'api search/issues')
      issue="$(grep -oE 'Refs #[0-9]+' <<<"$*" | tail -n 1 | cut -d# -f2)"
      printf 'search %s\n' "$issue" >> "$adopt_gh_calls"
      [[ "$issue" =~ ^900[1-4]$ ]] || { printf '%s\n' '{"items":[]}'; return 0; }
      pr=$((10000 + issue))
      printf '{"items":[{"number":%s,"body":"Refs #%s"}]}\n' "$pr" "$issue"
      ;;
    'api repos/test/repo/pulls/'*)
      pr="${2##*/}"
      issue=$((pr - 10000))
      printf 'pull %s\n' "$issue" >> "$adopt_gh_calls"
      printf '{"merged":true,"base":{"ref":"main"},"merge_commit_sha":"%040d","merged_at":"2026-01-02T00:00:00Z","body":"Refs #%s"}\n' "$issue" "$issue"
      ;;
    *) return 97 ;;
  esac
}
scheduler_issue_state() { cat "$AGENT_HOME/state/$1.json"; }
jq -n '{units:[]}' > "$UNITS"
mkdir -p "$AGENT_HOME/state"
printf '%s\n' '{"units":[]}' > "$UNITS_ARCHIVE"
release_state() {
  jq -n --argjson n "$1" --argjson pr "$2" --argjson hold "$3" \
    '{state:"awaiting-release",deploy_state:"pending",hold:$hold,run:{outcome:"merged",merged_at:"2026-01-02T00:00:00Z",evidence:{pr_number:$pr,merged_pr:{number:$pr,merge_sha:("0000000000000000000000000000000000000000" + ($n|tostring))[-40:],merged_at:"2026-01-02T00:00:00Z"}}}}' \
    > "$AGENT_HOME/state/$1.json"
}
release_state 9001 19001 null
release_state 9002 19002 null
release_state 9003 19003 '{"holder":"test","kind":"manual"}'
release_state 9004 19004 null
ADOPT_ISSUES='[
  {"number":9001,"title":"session merge","body":"Refs #9001","state":"OPEN","labels":[{"name":"awaiting-release"}]},
  {"number":9002,"title":"blocked session merge","body":"Refs #9002","state":"OPEN","labels":[{"name":"awaiting-release"}]},
  {"number":9003,"title":"held session merge","body":"Refs #9003","state":"OPEN","labels":[{"name":"awaiting-release"}]},
  {"number":9004,"title":"on-hold session merge","body":"Refs #9004","state":"OPEN","labels":[{"name":"awaiting-release"},{"name":"on-hold"}]}
]'
ADOPT_BLOCKER=9002
: > "$adopt_gh_calls"
retire_landed_pr_units
jq -e '.units | length == 1 and .[0].issue == 9001 and .[0].stage == "merged" and .[0].pr == 19001 and .[0].merge_sha == "0000000000000000000000000000000000009001"' "$UNITS" >/dev/null \
  || fail "an untracked merged Refs issue was not adopted: $(jq -c . "$UNITS")"
jq -e '.schema == 1 and .complete == true and ([.issues[].number] | sort) == [9001,9002,9003,9004]' \
  "$A/awaiting-release-census.json" >/dev/null || fail 'the batched open awaiting-release census was not saved for health reporting'
[[ "$(cat "$adopt_gh_calls")" == $'search 9001\npull 9001' ]] \
  || fail "blockers and holds must be checked before PR reads: $(cat "$adopt_gh_calls")"
cp "$UNITS" "$fixture/adopted-units.json"
retire_landed_pr_units
cmp -s "$fixture/adopted-units.json" "$UNITS" || fail 'a repeated adoption pass changed units.json'
[[ "$(wc -l < "$adopt_gh_calls")" == 2 ]] || fail 'a repeated adoption pass re-read the merged PR'
for n in 9002 9003 9004; do
  ! jq -e --argjson n "$n" 'any(.units[]; .issue == $n)' "$UNITS" >/dev/null || fail "issue #$n with a blocker or hold was adopted"
done
release_scheduler_lock
RETIRE_PR_CHECK_MAX=10; AWAITING_RELEASE_RETRY_MAX=0; TICK_PR_STATE=()
fairness_calls="$fixture/retire-fairness-pr-views"; : > "$fairness_calls"
pr_view() {
  printf '%s\n' "$1" >> "$fairness_calls"
  [[ "$1" == 9999 ]] && printf 'MERGED' || printf 'CLOSED'
}
closed_unit_issue_route() { return 1; }
fairness_sha=cccccccccccccccccccccccccccccccccccccccc
gh() { [[ "$1 $2" == 'pr view' && " $* " == *' mergeCommit '* ]] && { printf '%s\n' "$fairness_sha"; return 0; }; return 0; }
jq -cn --arg sha "$fairness_sha" '{units:( [range(9001;9012) as $n | {id:("issue-"+($n|tostring)),issue:$n,pr:$n,stage:"ready-to-merge",approved_sha:$sha,history:[]}] + [{id:"issue-9999",issue:9999,pr:9999,stage:"ready-to-merge",approved_sha:$sha,history:[]}] )}' > "$UNITS"
retire_landed_pr_units
[[ "$(jq -r '.units[-1].stage' "$UNITS")" == ready-to-merge ]] || fail 'the merged row must be beyond the first capped scan'
retire_landed_pr_units
jq -e --arg sha "$fairness_sha" '.units[-1].stage == "merged" and .units[-1].merge_sha == $sha and .units[-1].awaiting_release_pending == 9999' "$UNITS" >/dev/null \
  || fail 'a merged row behind more than RETIRE_PR_CHECK_MAX stuck rows was not retired within two passes: '"$(jq -c '.units[-1]' "$UNITS")"
grep -qx '9999' "$fairness_calls" || fail 'the bounded scan never checked the merged row'
echo 'ci-status-relabel.test.sh: retire lock discipline ok'
