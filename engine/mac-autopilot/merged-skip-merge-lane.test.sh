#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
source "$(dirname -- "${BASH_SOURCE[0]}")/test-scheduler-gates-fixture.sh"
fail() { echo "merged-skip-merge-lane.test.sh: $*" >&2; exit 1; }
units() { printf '%s\n' "$1" > "$UNITS"; echo '{"workers":[]}' > "$WORKERS"; }
H1=1111111111111111111111111111111111111111
M1=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
M2=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
source "$script_dir/test-scheduler-gates-gh-fixture.sh"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
alive() { return 1; }
ensure_clone() { printf '%s' "$fixture/wt-$1"; }
checkout_pr_head() { :; }
MAIN_HEAD="$M1"
gate_eval_sha() { printf '%s\n' "$M1"; }
git() {
  if [[ " $* " == *" ls-remote "* ]]; then printf '%s\trefs/heads/main\n' "$MAIN_HEAD"
  elif [[ "${1:-}" == -C && "${3:-}" == fetch && ( "${!#}" == refs/pull/*/head || "${!#}" == +refs/pull/*/head:refs/autopi/merge-candidates/* ) ]]; then return 0
  elif [[ "${1:-}" == -C && "${3:-}" == rev-parse && ( "${5:-}" == FETCH_HEAD* || "${5:-}" == refs/autopi/merge-candidates/* ) ]]; then echo "$GH_HEAD"
  else command git "$@"; fi
}
repo="$fixture/body-lane-repo"; rm -rf "$repo"
command git init -q -b main "$repo"
command git -C "$repo" config user.email t@example.invalid; command git -C "$repo" config user.name t
mkdir -p "$repo/engine" "$ROOT/engine"
copy_decision_stage_map "$repo" "$ROOT/engine/eval/decision-stages.sh"
printf '#!/usr/bin/env bash\nprintf "rule-lane: decision=pass actor=%%s touched=0\\n" "${ZF_AGENT_NAME:-unit}"\n' > "$ROOT/engine/rule-lane.sh"
cp -- "$ROOT/engine/rule-lane.sh" "$repo/engine/rule-lane.sh"
echo base > "$repo/base.txt"; command git -C "$repo" add -A; command git -C "$repo" commit -qm base
command git -C "$repo" update-ref refs/remotes/origin/main "$(command git -C "$repo" rev-parse HEAD)"
ROOT="$repo"
GH_RUNS='[]'; GH_HEAD="$H1"; GH_MERGE_SHA="$M2"
GH_CHECKS='[{"name":"Pipeline suites","bucket":"pass"}]'
: > "$A/alerts/gate.md"

GH_LOG="$fixture/body-lane-gh.log"
tick_prs_fetch() { jq -cn --arg sha "$GH_HEAD" --arg m "${GH_MERGEABLE:-MERGEABLE}" --arg body 'a body rendered from the report as it was when the PR opened' '[{number:87,headRefOid:$sha,headRefName:"fix/branch",baseRefName:"main",isDraft:false,title:"body lane",body:$body,labels:[],mergeable:$m}]'; }
pr_view() { [[ "$2" == mergeable ]] && { echo "${GH_MERGEABLE:-MERGEABLE}"; return 0; }; [[ "$2" == state ]] && { [[ -z "${GH_STATE_READS:-}" ]] || printf '%s\n' "$1" >> "$GH_STATE_READS"; echo "${GH_LIVE_STATE:-OPEN}"; return 0; }; tick_pr_rest_field "$1" "$2" 2>/dev/null; }
lane_gh_saved="$(declare -f gh)"
gh() {
  [[ "$1 $2" == 'pr view' && " $* " == *" --json state "* ]] && { if [[ -e "$fixture/merged-elsewhere" ]]; then echo MERGED; else echo "${GH_LIVE_STATE:-OPEN}"; fi; return 0; }
  [[ "$1 $2" == 'pr view' && " $* " == *" --json mergeable"* ]] && { echo "${GH_MERGEABLE:-MERGEABLE}"; return 0; }
  case "$1 $2" in
    'pr edit'|'pr merge') printf '%s %s\n' "$1 $2" "$3" >> "$GH_LOG" ;;
  esac
  [[ "$1 $2" == 'pr merge' && -n "${GH_MERGE_FAIL:-}" ]] && { touch "$fixture/merged-elsewhere"; return 1; }
  [[ "$1 $2" == 'pr merge' && -n "${GH_MERGE_REFUSE:-}" ]] && return 1
  [[ "$1 $2" == 'pr edit' ]] && { cp "$5" "$fixture/body-lane-edited"; return 0; }
  eval "${lane_gh_saved/gh ()/gh_lane ()}"; gh_lane "$@"
}
printf '%s\n' '## root-cause' 'a' '## prior-art' 'https://example.com/x' > "$sup/impl-lane.md"
mk() { jq -cn --arg sha "$H1" --arg h "$1" '{units:[{id:"issue-7001",issue:7001,pr:87,stage:"ready-to-merge",lane:"pr",approved_sha:$sha,implementation_report:"impl-lane.md",pr_body_hash:$h,history:[]}]}'; }
ok_hash="$(pr_body_hash "$(pr_body_source 7001 "$sup/impl-lane.md")")"

units "$(mk "$ok_hash")"
: > "$GH_LOG"; GH_MERGES=(); GH_LIVE_STATE=MERGED
run_merge_lane > "$fixture/merged-out" 2>&1 || :
grep -q '^pr merge' "$GH_LOG" && fail "a PR already MERGED must not reach merge-pr ($(tr '\n' '|' < "$GH_LOG"))"
grep -qi 'refus' "$fixture/merged-out" && fail "a PR already MERGED must not log a refusal ($(cat "$fixture/merged-out"))"
[[ "$(jq -r '.units[0].stage' "$UNITS")" == merged ]] || fail "a MERGED PR must leave the merge lane as merged (stage $(jq -r '.units[0].stage' "$UNITS"))"

(
  units "$(mk "$ok_hash")"
  : > "$GH_LOG"; GH_MERGES=(); GH_LIVE_STATE=MERGED; TICK_PRS=''; TICK_PR_STATE=()
  GH_STATE_READS="$fixture/merged-no-checks-state-reads"; : > "$GH_STATE_READS"
  tick_pr_check_runs() { return 1; }
  run_merge_lane > "$fixture/merged-no-checks-out" 2>&1 || :
  grep -q 'check census unavailable' "$fixture/merged-no-checks-out" && fail 'a null check census must still observe a merged PR'
  [[ "$(wc -l < "$GH_STATE_READS")" -eq 1 ]] || fail "a null check census with no cached PR state must read live state once (reads: $(wc -l < "$GH_STATE_READS"))"
  [[ "$(jq -r '.units[0].stage' "$UNITS")" == merged ]] || fail "a merged PR with null checks must leave the lane in one pass (stage $(jq -r '.units[0].stage' "$UNITS"))"
  jq -e '.units[0].history[-1].stage == "pr-merged" and .units[0].history[-1].result == "PR merged outside the pipeline"' "$UNITS" >/dev/null \
    || fail "a merged PR with null checks must use the shared retirement history: $(jq -c '.units[0]' "$UNITS")"
  [[ "$(jq -r '.units[0].merge_sha' "$UNITS")" == "$M2" ]] || fail "a merged PR with null checks must record merge_sha: $(jq -c '.units[0]' "$UNITS")"
  [[ "$(jq -r '.units[0].awaiting_release_pending' "$UNITS")" == 87 ]] || fail 'a merged PR with null checks must record the awaiting-release mark'
) || exit 1

units "$(mk "$ok_hash")"
: > "$GH_LOG"; GH_MERGES=(); GH_LIVE_STATE=OPEN
run_merge_lane > /dev/null 2>&1 || :
[[ "$(cat "$GH_LOG")" == 'pr merge 87' ]] || fail "an OPEN PR must merge once ($(tr '\n' '|' < "$GH_LOG"))"

units "$(mk "$ok_hash")"
: > "$GH_LOG"; GH_MERGES=(); rm -f "$fixture/merged-elsewhere"; GH_MERGE_FAIL=1
run_merge_lane > "$fixture/race-out" 2>&1 || :
unset GH_MERGE_FAIL
grep -q '^pr merge 87' "$GH_LOG" || fail "the race case must attempt the merge once ($(tr '\n' '|' < "$GH_LOG"))"
grep -q 'already merged outside this pass' "$LOG" || fail "a PR merged by another pass after our read must be recorded as merged outside this pass"
[[ "$(jq -r '.units[0].stage' "$UNITS")" == merged ]] || fail "a PR merged by another pass must leave the merge lane as merged (stage $(jq -r '.units[0].stage' "$UNITS"))"

units "$(mk "$ok_hash")"
: > "$GH_LOG"; GH_MERGES=(); rm -f "$fixture/merged-elsewhere"; GH_LIVE_STATE=CLOSED
run_merge_lane > "$fixture/closed-out" 2>&1 || :
grep -q '^pr merge' "$GH_LOG" && fail "a CLOSED PR must not reach merge-pr"
grep -q 'already closed; left the merge lane' "$LOG" || fail "a CLOSED PR must leave the merge lane with a record"
[[ "$(jq -r '.units[0].stage' "$UNITS")" == closed ]] || fail "a CLOSED PR must leave the merge lane as closed (stage $(jq -r '.units[0].stage' "$UNITS"))"

units "$(mk "$ok_hash")"
: > "$GH_LOG"; GH_MERGES=(); rm -f "$fixture/merged-elsewhere"; GH_LIVE_STATE=OPEN; GH_MERGEABLE=CONFLICTING; GH_MERGE_REFUSE=1
: > "$LOG"; run_merge_lane > "$fixture/conflict-out" 2>&1 || :
unset GH_MERGE_REFUSE GH_MERGEABLE
grep -q '^pr merge 87' "$GH_LOG" || fail "an OPEN conflicting PR must attempt the merge once ($(tr '\n' '|' < "$GH_LOG"))"
[[ "$(jq -r '.units[0].stage' "$UNITS")" == repair-pending ]] || fail "a failed merge on a conflicting PR must go to repair-pending (stage $(jq -r '.units[0].stage' "$UNITS"))"

echo 'merged-skip-merge-lane.test.sh: ok'
