#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/mac-autopilot/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/../.." && pwd -P)"

fixture="$test_env_root/merge-result-check"
supervisor="$fixture/supervisor"
root="$fixture/root"
source_repo="$fixture/source"
remote="$fixture/origin.git"
mkdir -p "$supervisor/autopi/alerts" "$fixture"
export MAC_AUTOPILOT_ROOT="$root" MAC_AUTOPILOT_SUPERVISOR_DIR="$supervisor" \
  MAC_AUTOPILOT_RUNTIME_DIR="$supervisor/autopi" REQUIRED_PR_CHECKS_FILE="$fixture/required-pr-checks.json"
export GH_REPO=fixture-org/fixture-repo HAND_PRIORITY_STATE="$fixture/hand-priority.json"
printf '%s\n' '{"teammate_pr_authors":["teammate-a"]}' > "$HAND_PRIORITY_STATE"
printf '%s\n' '{"required":[],"current_regression":"","legacy_regression":[]}' > "$REQUIRED_PR_CHECKS_FILE"
jq '.auto_merge = true | .batch_max = 1' "$engine_dir/mac-autopilot/config.template.json" > "$supervisor/autopi/config.json"
echo '{"units":[]}' > "$supervisor/autopi/units.json"
echo '{"workers":[]}' > "$supervisor/autopi/workers.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

fail() { printf 'merge-result-check.test.sh: %s\n' "$*" >&2; exit 1; }
export GIT_AUTHOR_NAME='merge-result fixture' GIT_AUTHOR_EMAIL='merge-result@example.invalid'
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
command git init -q -b main "$source_repo"
command git -C "$source_repo" config user.name "$GIT_AUTHOR_NAME"
command git -C "$source_repo" config user.email "$GIT_AUTHOR_EMAIL"
mkdir -p "$source_repo/scripts" "$source_repo/engine/eval"
cp "$engine_dir/eval/decision-stages.sh" "$source_repo/engine/eval/decision-stages.sh"
cat > "$source_repo/scripts/branch-delivery-preflight.mjs" <<'JS'
export function first() { return 1; }
// spacer one
// spacer two
// spacer three
// spacer four
// spacer five
export function last() { return 2; }
JS
cat > "$source_repo/engine/rule-lane.sh" <<'SH'
#!/usr/bin/env bash
printf 'rule-lane: decision=pass actor=%s touched=0\n' "${ZF_AGENT_NAME:-unit}"
SH
command git -C "$source_repo" add -A
command git -C "$source_repo" commit -qm base
base="$(command git -C "$source_repo" rev-parse HEAD)"
{ printf 'function runMigrationNumberCheck() { return "main"; }\n'; cat "$source_repo/scripts/branch-delivery-preflight.mjs"; } > "$fixture/main.mjs"
cp "$fixture/main.mjs" "$source_repo/scripts/branch-delivery-preflight.mjs"
command git -C "$source_repo" add scripts/branch-delivery-preflight.mjs
command git -C "$source_repo" commit -qm main-addition
main="$(command git -C "$source_repo" rev-parse HEAD)"
command git clone -q --bare "$source_repo" "$remote"
command git -C "$source_repo" checkout -q -b agent/issue-771 "$base"
{ cat "$source_repo/scripts/branch-delivery-preflight.mjs"; printf '\nfunction runMigrationNumberCheck() { return "pr"; }\n'; } > "$fixture/duplicate.mjs"
cp "$fixture/duplicate.mjs" "$source_repo/scripts/branch-delivery-preflight.mjs"
command git -C "$source_repo" add scripts/branch-delivery-preflight.mjs
command git -C "$source_repo" commit -qm pr-duplicate-addition
bad_head="$(command git -C "$source_repo" rev-parse HEAD)"
command git --git-dir="$remote" fetch -q "$source_repo" +refs/heads/agent/issue-771:refs/pull/771/head
command git -C "$source_repo" checkout -q -b agent/issue-772 "$base"
printf '\nfunction runDifferentCheck() { return true; }\n' >> "$source_repo/scripts/branch-delivery-preflight.mjs"
command git -C "$source_repo" add scripts/branch-delivery-preflight.mjs
command git -C "$source_repo" commit -qm pr-valid-addition
good_head="$(command git -C "$source_repo" rev-parse HEAD)"
command git --git-dir="$remote" fetch -q "$source_repo" +refs/heads/agent/issue-772:refs/pull/772/head
command git clone -q "$remote" "$root"

node --check "$fixture/main.mjs" || fail 'main side of the fixture must parse'
node --check "$fixture/duplicate.mjs" || fail 'PR side of the fixture must parse'

MAIN_HEAD="$main"
GH_MERGE_SHA="$main"
GH_HEAD=""
GH_MERGES_FILE="$fixture/merges.log"
GH_PR_STATE=OPEN
: > "$GH_MERGES_FILE"
SCHED_LOCK_HELD=true
gate_eval_sha() { printf '%s\n' "$MAIN_HEAD"; }
suites_run_for() { printf '{"headSha":"%s","status":"completed","conclusion":"success","databaseId":1}\n' "$1"; }
ci_classify_run() { CI_CLASS=pass; CI_REASON='fixture main suites pass'; CI_RUN_ID=1; CI_RUN_ATTEMPT=1; }
gate_note() { :; }
retry_blocked_units() { :; }
tick_prs() { TICK_PRS="$(cat "$fixture/prs.json")"; printf '%s' "$TICK_PRS"; }
gh() {
  if [[ "$1 $2" == 'api -i' ]]; then
    local args=(api) skip_next=0 arg response
    shift 2
    for arg in "$@"; do
      ((skip_next)) && { skip_next=0; continue; }
      case "$arg" in -H) skip_next=1 ;; *) args+=("$arg") ;; esac
    done
    response="$(gh "${args[@]}")" || return $?
    printf 'HTTP/2.0 200 OK\nEtag: "fixture"\n\n%s\n' "$response"
    return 0
  fi
  case "$1 $2" in
    'pr merge') printf '%s\n' "$*" >> "$GH_MERGES_FILE"; GH_PR_STATE=MERGED; return 0 ;;
    'api --paginate')
      case "$3" in
        *"/commits?per_page=100") printf '%s\n' '[{"author":{"login":"factory-bot"},"commit":{"author":{"email":"zenoforge-agent@users.noreply.github.com"}}}]' ;;
        *"/files"*) printf '%s\n' '[{"filename":"scripts/branch-delivery-preflight.mjs","additions":1,"deletions":0,"status":"modified"}]' ;;
        *) return 1 ;;
      esac ;;
    'api repos/{owner}/{repo}/pulls/'*)
      jq -cn --arg author "${GH_PR_AUTHOR:-factory-bot}" --arg owner "${GH_REPO%%/*}" --arg head "$GH_HEAD" \
        --arg state "$GH_PR_STATE" \
        '{user:{login:$author},base:{repo:{owner:{login:$owner}}},head:{sha:$head},state:($state | ascii_downcase),merged_at:null}' ;;
    # checks come per head SHA now: serve the fixture row's rollup as REST check-runs
    'api repos/{owner}/{repo}/commits/'*'/check-runs'*)
      jq -c --arg h "$GH_HEAD" '[.[] | select(.headRefOid == $h)][0].statusCheckRollup // []
        | {total_count: length, check_runs: map({name: (.name // ""), details_url: (.detailsUrl // ""), started_at: (.startedAt // null),
            status: ((.status // "completed") | ascii_downcase), conclusion: (if (.conclusion // null) == null then null else (.conclusion | ascii_downcase) end)})}' "$fixture/prs.json" \
        ;;
    'pr view')
      if [[ "$*" == *'headRefName,headRefOid,files,state,mergeCommit'* ]]; then
        printf 'agent/issue-%s\t%s\tfalse\t%s\t%s\n' "${GH_PR_NUMBER:-0}" "$GH_HEAD" "$GH_PR_STATE" "$GH_MERGE_SHA"
      elif [[ "$*" == *'state,headRefOid,mergeCommit'* ]]; then
        printf '%s\t%s\t%s\n' "$GH_PR_STATE" "$GH_HEAD" "$GH_MERGE_SHA"
      elif [[ "$*" == *'--json state'* ]]; then
        printf '%s\n' "$GH_PR_STATE"
      elif [[ "$*" == *'--json headRefOid'* ]]; then
        printf '%s\n' "$GH_HEAD"
      elif [[ "$*" == *'--json mergeCommit'* ]]; then
        printf '%s\n' "$GH_MERGE_SHA"
      elif [[ "$*" == *'--json mergeable,headRefOid'* ]]; then
        printf 'UNKNOWN %s\n' "$GH_HEAD"
      else
        printf '\n'
      fi ;;
    *) return 1 ;;
  esac
}
set_candidate() {
  local number="$1" head="$2" branch="$3" id="$4"
  GH_HEAD="$head"
  GH_PR_NUMBER="$number"
  GH_PR_STATE=OPEN
  jq -cn --argjson number "$number" --arg head "$head" --arg branch "$branch" \
    '[{number:$number,headRefOid:$head,headRefName:$branch,baseRefName:"main",isDraft:false,title:"fixture",labels:[],body:"",mergeable:"MERGEABLE",statusCheckRollup:[{__typename:"CheckRun",name:"fixture checks",status:"COMPLETED",conclusion:"SUCCESS",startedAt:"2026-10-30T00:00:00Z"}]}]' \
    > "$fixture/prs.json"
  jq -cn --arg id "$id" --argjson pr "$number" --arg branch "$branch" --arg head "$head" \
    '{units:[{id:$id,pr:$pr,branch:$branch,stage:"ready-to-merge",approved_sha:$head,history:[]}]}' > "$UNITS"
  tick_prs_changed
  : > "$GH_MERGES_FILE"
  : > "$LOG"
}

set_candidate 771 "$bad_head" agent/issue-771 merge-result-duplicate
run_merge_lane || :
[[ ! -s "$GH_MERGES_FILE" && "$(unit_field merge-result-duplicate .stage)" == repair-pending ]] \
  || fail 'the scheduler merged a PR whose merge result has a duplicate top-level declaration'
[[ "$(unit_field merge-result-duplicate .repair_hint)" == *'scripts/branch-delivery-preflight.mjs: SyntaxError: Identifier'* ]] \
  || fail 'the merge-result SyntaxError was not included in the repair reason'
grep -Fq 'merge result Node syntax check failed' "$LOG" \
  || fail 'the merge-result syntax refusal was not recorded'

set_candidate 772 "$good_head" agent/issue-772 merge-result-valid
run_merge_lane || :
[[ "$(cat "$GH_MERGES_FILE")" == *'pr merge 772'* && "$(unit_field merge-result-valid .stage)" == merged ]] \
  || fail "a syntactically valid merge result was not allowed through the merge lane; calls=$(cat "$GH_MERGES_FILE"); log=$(tail -n 16 "$LOG")"

GH_PR_AUTHOR=teammate-a
set_candidate 773 "$good_head" agent/issue-773 merge-result-teammate
run_merge_lane || :
[[ ! -s "$GH_MERGES_FILE" ]] || fail 'the merge lane merged a teammate-authored PR'
grep -Fq "teammate-owned PR#773 head=$good_head" "$LOG" || fail 'the merge lane did not log teammate ownership'
unset GH_PR_AUTHOR

original_repo="${REPO:-}"
original_engine_repo="${ZF_ENGINE_REPO:-}"
REPO=example-owner/engine-fixture
ZF_ENGINE_REPO=example-owner/engine-fixture
mkdir -p "$root/tools"
export PIN_LANE_CALLS="$fixture/pin-lane.calls"
printf -v PIN_LANE_EXTRA '%0400d' 0
export PIN_LANE_EXTRA
cat > "$root/tools/zf-pin-pr.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$PIN_LANE_CALLS"
if [[ "${PIN_LANE_STALE:-0}" == 1 ]]; then printf 'pin-dry-update-branch:%s\n' "$2" >&2; exit 73; fi
if [[ "${PIN_LANE_STALE:-0}" == 2 ]]; then printf 'pin-dry-update-branch:%s\n' "$2" >&2; exit 1; fi
printf 'pin-build: candidate artifact built\n' >&2
printf 'zf-pin-dry: selected sha=%s refused: fixture refusal %s\n' "$2" "$PIN_LANE_EXTRA" >&2
exit 1
SH
set_candidate 772 "$good_head" agent/issue-772 merge-result-pin-refused
run_merge_lane || :
[[ ! -s "$GH_MERGES_FILE" ]] || fail 'the merge lane ignored the live lander refusal'
grep -Fq "772 $good_head" "$PIN_LANE_CALLS" || fail 'the merge lane did not check the approved PR head'
grep -Fq "selected sha=$good_head refused: fixture refusal $PIN_LANE_EXTRA" "$LOG" \
  || fail 'the merge lane lost the selected SHA or artifact refusal reason'
ci_update_branch() { printf '%s\n' "$*" >> "$fixture/update.calls"; }
set_candidate 772 "$good_head" agent/issue-772 merge-result-pin-stale
PIN_LANE_STALE=1 run_merge_lane || :
[[ ! -s "$GH_MERGES_FILE" ]] || fail 'the merge lane merged a stale pin check'
grep -Fxq "772 $good_head" "$fixture/update.calls" || fail 'stale pin check did not use branch-update admission'
set_candidate 772 "$good_head" agent/issue-772 merge-result-pin-spoofed
PIN_LANE_STALE=2 run_merge_lane || :
[[ "$(wc -l < "$fixture/update.calls")" == 1 ]] || fail 'unrelated failure output triggered a branch update'
REPO="$original_repo"
ZF_ENGINE_REPO="$original_engine_repo"

export WORKER_SCRATCH_ROOT="$fixture/worker-scratch"
WT_ROOT="$fixture/worktrees"
worker_dir="$WORKER_SCRATCH_ROOT/luna/live-merge-worker"
clone="$WT_ROOT/wt-merge-result-live"
mkdir -p "$worker_dir" "$clone"
lane_worker_pid=""
trap '[[ -z "$lane_worker_pid" ]] || { kill "$lane_worker_pid" 2>/dev/null || :; wait "$lane_worker_pid" 2>/dev/null || :; }; test_env_chain_exit "$test_env_root" "$test_env_prior_exit"' EXIT
sleep 600 &
lane_worker_pid=$!
printf '%s\n' "$clone" > "$worker_dir/cwd"
printf '%s\n' "$lane_worker_pid" > "$worker_dir/wrapper.pid"
set_candidate 772 "$good_head" agent/issue-772 merge-result-live
run_merge_lane || :
[[ ! -s "$GH_MERGES_FILE" && "$(unit_field merge-result-live .stage)" == ready-to-merge ]] \
  || fail 'the merge lane merged a PR while its luna worker still owned the clone'
grep -Fq 'held: worker live-merge-worker still running' "$LOG" \
  || fail 'the live luna worker hold was not recorded'
kill "$lane_worker_pid" 2>/dev/null || :
wait "$lane_worker_pid" 2>/dev/null || :
printf '0\n' > "$worker_dir/rc"
lane_worker_pid=""
set_candidate 772 "$good_head" agent/issue-772 merge-result-ended
run_merge_lane || :
[[ "$(cat "$GH_MERGES_FILE")" == *'pr merge 772'* && "$(unit_field merge-result-ended .stage)" == merged ]] \
  || fail 'the merge lane did not merge on the first pass after its luna worker ended'

printf 'merge-result-check.test.sh: PASS\n'
