#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/../.." && pwd -P)"

fixture="$test_env_root/ci-merge-admission-batch"
supervisor="$fixture/supervisor"
mkdir -p "$supervisor/autopi/alerts" "$fixture/repo" "$fixture/empty-root"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$supervisor" \
  MAC_AUTOPILOT_RUNTIME_DIR="$supervisor/autopi" REQUIRED_PR_CHECKS_FILE="$fixture/required-pr-checks.json" \
  GH_REPO="fixture-org/fixture-repo" ZF_AGENT_GIT_USER_EMAIL=zenoforge-agent@users.noreply.github.com
printf '%s\n' '{"required":[],"current_regression":"","legacy_regression":[]}' > "$REQUIRED_PR_CHECKS_FILE"
jq '.precheck = false | .auto_merge = true | .batch_max = 1' \
  "$engine_dir/mac-autopilot/config.template.json" > "$supervisor/autopi/config.json"
echo '{"units":[]}' > "$supervisor/autopi/units.json"
echo '{"workers":[]}' > "$supervisor/autopi/workers.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

fail() { printf 'ci-merge-admission-batch.test.sh: %s\n' "$*" >&2; exit 1; }
N=30
SLOTS=2
PRODUCT_PATHS_PER_TICK=30
export PRODUCT_PATHS_PER_TICK
GH_CALLS="$fixture/gh-calls"
CENSUS="$fixture/prs.json"
ROWS="$fixture/prs.tsv"
: > "$ROWS"
for ((i = 1; i <= N; i++)); do
  number=$((6000 + i))
  printf '%s\t%s\n' "$number" "$(printf '%040x' "$number")" >> "$ROWS"
done

make_census() {
  jq -Rn '[inputs | split("\t") | {number:(.[0]|tonumber), headRefName:("agent/issue-"+.[0]),
    headRefOid:.[1], baseRefName:"main", isDraft:false, title:"fixture", labels:[], body:"",
    mergeable:"MERGEABLE", statusCheckRollup:[],
    files:[{path:(if ((.[0]|tonumber) % 3 == 0) then "docs/fixture.md" else "src/fixture.ts" end)}]}]' < "$ROWS" > "$CENSUS"
}
make_units() {
  jq -Rn '{units:[inputs | split("\t") | {id:("unit-"+.[0]), pr:(.[0]|tonumber),
    branch:("agent/issue-"+.[0]), lane:"pr", stage:"ready-to-merge", approved_sha:.[1],
    ci_wip_wait:.[1], ready_since:(.[0]|tonumber), history:[]}]}' < "$ROWS" > "$UNITS"
}
make_census

gh() {
  printf '%s\n' "$*" >> "$GH_CALLS"
  case "${1:-} ${2:-}" in
    'api --paginate')
      [[ "$3" == *"/commits?per_page=100" ]] || return 97
      printf '%s\n' '[{"author":{"login":"factory-bot"},"commit":{"author":{"email":"zenoforge-agent@users.noreply.github.com"}}}]' ;;
    'api repos/{owner}/{repo}/pulls/'*)
      local pr="${2%%\?*}" head; pr="${pr##*/}"
      head="$(jqf -r --argjson n "$pr" '[.[] | select(.number == $n)][0].headRefOid // empty' "$CENSUS")"
      [[ -n "$head" ]] || head="$(jqf -r --argjson n "$pr" '[.units[] | select(.pr == $n)][0].approved_sha // empty' "$UNITS")"
      jq -cn --arg head "$head" --arg author "${PR_AUTHOR:-factory-bot}" --arg owner "${GH_REPO%%/*}" \
        '{user:{login:$author},base:{repo:{owner:{login:$owner}}},head:{sha:$head}}' ;;
    'api -i')
      if [[ "$*" == *'pulls?state=open&per_page=100'* ]]; then
        local census_json
        census_json="$(jq -c 'map({number,state:"open",draft:(.isDraft // false),head:{ref:.headRefName,sha:.headRefOid},base:{ref:(.baseRefName // "main")},title,body,labels,mergeable:true,created_at:"2026-11-01T00:00:00Z",updated_at:"2026-11-01T00:00:00Z"})' "$CENSUS")"
        printf 'HTTP/2.0 200 OK\nEtag: "stub"\n\n%s\n' "$census_json"
      else
        return 97
      fi ;;
    'api repos/{owner}/{repo}/actions/jobs/'*) printf '{"status":"completed","steps":[]}\n' ;;
    'api --allow-escape-sequences')
      [[ "${3:-}" =~ ^repos/\{owner\}/\{repo\}/actions/jobs/[0-9]+/logs$ ]] || return 98
      cat "$GH_JOB_LOG"
      ;;
    'pr list') cat "$CENSUS" ;;
    'pr view') printf 'src/fixture.ts\n' ;;
    'run list') printf '[]\n' ;;
    'api graphql') jq -c '{data:{repository:(map({key:("pr_"+(.number|tostring)),value:{files:{nodes:.files}}})|from_entries)}}' "$CENSUS" ;;
    *) return 97 ;;
  esac
}
ci_pr_free_slots() { printf '%s\n' "$SLOTS"; }
unfinished_runs() { printf '[]'; }
ci_jobs_prefetch() { :; }
pr_behind_main() { return 1; }
hotfix_issue_numbers() { TICK_HOTFIX_ISSUES='[]'; return 0; }

prepare_tick() {
  make_units
  : > "$GH_CALLS"
  tick_prs_changed
  TICK_UNFINISHED=''
  TICK_UNFINISHED_LOADED=false
  TICK_HOTFIX_ISSUES='[]'
  TICK_HOTFIX_ISSUES_LOADED=true
  GATED_OF=(); GATED_SLOT=(); READIED_PRS=()
  SCHED_LOCK_HELD=true
  STAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  LOG="$fixture/scheduler.log"; : > "$LOG"
}
call_count() { awk -v a="$1" -v b="${2:-}" '$1 == a && (b == "" || $2 == b) { n++ } END { print n+0 }' "$GH_CALLS"; }
per_pr_read_count() {
  awk '($1 == "pr" && $2 == "view") || ($1 == "run" && $2 == "list" && $3 == "--commit") { n++ } END { print n+0 }' "$GH_CALLS"
}

run_ci_facts_case() {
  local output facts i
  GH_JOB_LOG="$fixture/no-marker-job.log"
  : > "$GH_JOB_LOG"
  for ((i = 1; i <= 13; i++)); do
    printf '2026-11-11T20:13:58.0919699Z 291 : ┆ [5m29s] |  FAIL  tests/a.test.ts > suite > test-%02d\n' "$i" >> "$GH_JOB_LOG"
  done
  output="$(ci_test_red_checks '[{"bucket":"fail","name":"Touched packages PR gate","link":"https://example.invalid/job/123"}]')"
  [[ "$(head -n 1 <<<"$output")" == 'Touched packages PR gate' ]] || fail "raw Dagger test failures were not recognized ($(head -n 1 <<<"$output"))"
  facts="$(tail -n +2 <<<"$output")"
  jq -e '(.suites | length) == 1
    and .suites[0].file == "tests/a.test.ts"
    and (.suites[0].tests | length) == 12
    and .suites[0].tests[0].name == "suite > test-01"
    and .suites[0].tests[11].name == "suite > test-12"' <<<"$facts" >/dev/null \
    || fail "raw Dagger test facts did not include the stripped file/test paths with a 12-test cap ($facts)"

  GH_JOB_LOG="$fixture/marker-job.log"
  cat > "$GH_JOB_LOG" <<'LOG'
2026-11-11T20:13:58.0919699Z 291 : ┆ [5m29s] |  FAIL  tests/fallback.test.ts > suite > ignored fallback
ZENOFORGE-FAIL-FACTS {"suites":[{"file":"tests/marked.test.ts","tests":[{"name":"marked test"}]}]}
LOG
  output="$(ci_test_red_checks '[{"bucket":"fail","name":"Fruit industry pack PR gate","link":"https://example.invalid/job/124"}]')"
  facts="$(tail -n +2 <<<"$output")"
  [[ "$facts" == '{"suites":[{"file":"tests/marked.test.ts","tests":[{"name":"marked test"}]}]}' ]] \
    || fail "existing ZENOFORGE-FAIL-FACTS marker did not retain precedence ($facts)"
}

run_ci_dagger_engine_loss_case() (
  local head checks mode log_calls job_id
  DAGGER_MERGE_HEAD="$(printf '%040x' 6101)"
  head="$DAGGER_MERGE_HEAD"
  CI_RUN_JOBS_CACHE=()
  ROOT="$fixture/repo"; MAIN_HEAD="$(printf '%040x' 6100)"; SCHED_LOCK_HELD=true
  CFG="$(jq -c . "$supervisor/autopi/config.json")"
  TICK_PR_STATE=(); tick_prs_changed
  TICK_UNFINISHED='[]'; TICK_UNFINISHED_LOADED=true; TICK_UNFINISHED_ALL_OK=true
  TICK_HOTFIX_ISSUES='[]'; TICK_HOTFIX_ISSUES_LOADED=true
  STAMP=2026-11-17T17:21:42Z
  checks='[{"name":"Touched packages PR gate","link":"https://example.invalid/job/6101","bucket":"fail"}]'
  DAGGER_MERGE_READY="$(jq -cn --arg head "$head" --argjson checks "$checks" \
    '{id:"unit-6101",pr:6101,branch:"agent/issue-6101",lane:"pr",stage:"ready-to-merge",approved_sha:$head,
      pr_open_head:$head,pr_open_draft:false,pr_open_mergeable:"MERGEABLE",pr_open_checks:$checks}')"
  merge_candidates() { printf '%s\n' "$DAGGER_MERGE_READY"; }
  merge_gate_suites_active() { MERGE_GATE_SUITES_NOTE=""; return 1; }
  merge_refill_budget_spent() { return 1; }
  merge_census_retry() { :; }
  merge_census_watch() { :; }
  tick_prs_prime() { :; }; pr_branch_writer_gate() { return 0; }
  ci_stuck_unqueued_pending() { return 1; }
  ci_cancelled_upstream() { return 1; }
  pr_behind_main() { return 0; }
  tick_pr_mergeable() { printf 'MERGEABLE\n'; }
  ci_failed_steps() { printf 'Run touched package gates in Dagger\n'; }
  ci_update_branch() { printf 'update-branch %s %s\n' "$1" "$2" >> "$GH_CALLS"; }
  git() {
    case " $* " in
      *" fetch -q origin main "*|*" fetch -q --no-tags origin "*) return 0 ;;
      *" rev-parse -q --verify refs/remotes/origin/main "*) printf '%s\n' "$MAIN_HEAD" ;;
      *" rev-parse --verify refs/autopi/merge-candidates/"*) printf '%s\n' "$DAGGER_MERGE_HEAD" ;;
      *) command git "$@" ;;
    esac
  }
  gh() {
    printf '%s\n' "$*" >> "$GH_CALLS"
    case "$*" in
      'run list --commit '*) printf '[{"databaseId":9901,"attempt":1,"conclusion":"failure"}]\n' ;;
      'run rerun 9901 --failed') return 0 ;;
      'api repos/{owner}/{repo}/actions/jobs/'*) printf '{"status":"completed","steps":[]}\n' ;;
      'api --allow-escape-sequences repos/{owner}/{repo}/actions/jobs/'*'/logs') cat "$GH_JOB_LOG" ;;
      *) return 97 ;;
    esac
  }

  for mode in dagger ordinary; do
    job_id=6101; [[ "$mode" == dagger ]] || job_id=6102
    checks="$(jqf -cn --arg job "$job_id" '[{name:"Touched packages PR gate",link:("https://example.invalid/job/" + $job),bucket:"fail"}]')"
    DAGGER_MERGE_READY="$(jqf -cn --arg head "$head" --argjson checks "$checks" \
      '{id:"unit-6101",pr:6101,branch:"agent/issue-6101",lane:"pr",stage:"ready-to-merge",approved_sha:$head,pr_open_head:$head,pr_open_draft:false,pr_open_mergeable:"MERGEABLE",pr_open_checks:$checks}')"
    prepare_tick
    GH_TICK_CACHE_DIR="$fixture/dagger-tick-$mode"; GH_ETAG_DIR="$fixture/dagger-etag-$mode"
    mkdir -p "$GH_TICK_CACHE_DIR" "$GH_ETAG_DIR"
    command jq -cn --arg head "$head" '{units:[{id:"unit-6101",pr:6101,branch:"agent/issue-6101",lane:"pr",
      stage:"ready-to-merge",approved_sha:$head,history:[]}]}' > "$UNITS"
    : > "$A/alerts/gate.md"
    if [[ "$mode" == dagger ]]; then
      GH_JOB_LOG="$fixture/dagger-engine-loss.log"
      printf '%s\n' 'Post "http://dagger/query": unexpected EOF' > "$GH_JOB_LOG"
    else
      GH_JOB_LOG="$fixture/ordinary-test-failure.log"
      printf '%s\n' 'AssertionError: expected false to be true' > "$GH_JOB_LOG"
    fi
    run_merge_lane_pass
    if [[ "$mode" == dagger ]]; then
      [[ "$(jqf -r '.units[0].approved_sha' "$UNITS")" == "$head" ]] || fail 'Dagger engine loss dropped the approval'
      [[ "$(jqf -r '.units[0].stage' "$UNITS")" == ready-to-merge ]] || fail 'Dagger engine loss went to repair-pending'
      ! grep -q '^update-branch ' "$GH_CALLS" || fail 'Dagger engine loss took the stale-base update-branch hop'
      grep -q "RUNNER-INFRA-RED PR#6101 head=$head steps: Run touched package gates in Dagger" "$A/alerts/gate.md" \
        || fail 'Dagger engine loss was not reported as RUNNER-INFRA-RED'
      [[ "$(call_count run rerun)" == 1 ]] || fail 'Dagger engine loss did not rerun the failed run'
      [[ "$(jqf -r '.units[0].ci_infra_reruns' "$UNITS")" == 1 ]] || fail 'Dagger engine loss did not consume the infra retry budget'
    else
      grep -q '^update-branch 6101 ' "$GH_CALLS" || fail 'ordinary test failure no longer took the stale-base update-branch hop'
      [[ "$(jqf -r '.units[0].stage' "$UNITS")" == ready-to-merge ]] || fail 'ordinary stale-base failure went to repair-pending'
      ! grep -q 'RUNNER-INFRA-RED' "$A/alerts/gate.md" || fail 'ordinary test failure was classified as runner infrastructure'
    fi
    if [[ "$mode" == dagger ]]; then ci_dagger_engine_loss_red unit-6101 "$head" 'Touched packages PR gate' "$checks" || fail 'cached Dagger signature was lost'; else ! ci_dagger_engine_loss_red unit-6101 "$head" 'Touched packages PR gate' "$checks" || fail 'cached ordinary failure was reclassified'; fi
    log_calls="$(call_count api --allow-escape-sequences)"
    [[ "$log_calls" == 1 ]] || fail "$mode failure read $log_calls failed job logs"
  done
)

run_ci_batch_case() {
  prepare_tick
  SLOTS=2
  ci_admission
  [[ "$(awk '$1 == "api" && $2 == "-i" && index($0, "pulls?state=open&per_page=100") { n++ } END { print n+0 }' "$GH_CALLS")" == 1 ]] \
    || fail "30 PRs did not use one open-PR census ($(cat "$GH_CALLS"))"
  [[ "$(call_count api graphql)" == 1 ]] || fail "30 PRs caused $(call_count api graphql) batched path queries"
  [[ "$(call_count pr view)" == 0 ]] || fail "product path classification made $(call_count pr view) per-PR reads"
  [[ "$(call_count run list)" == "$SLOTS" ]] || fail "expected $SLOTS bounded run-list reads, got $(call_count run list)"
  command jq -e 'all(.units[]; if (.pr % 3 == 0) then .product_paths == false else .product_paths == true end)' "$UNITS" >/dev/null \
    || fail 'batched PR file census changed product/non-product classification'
}

run_ci_zero_slot_case() {
  prepare_tick
  SLOTS=0
  ci_admission
  [[ "$(awk '$1 == "api" && $2 == "-i" && index($0, "pulls?state=open&per_page=100") { n++ } END { print n+0 }' "$GH_CALLS")" == 1 ]] \
    || fail "zero-slot pass expected one REST census ($(cat "$GH_CALLS"))"
  [[ "$(call_count api graphql)" == 1 ]] || fail "zero-slot pass expected one batched path query, got $(call_count api graphql)"
  [[ "$(per_pr_read_count)" == 0 ]] || fail "zero-slot pass made per-PR reads: $(cat "$GH_CALLS")"
}

run_merge_empty_case() {
  # With no merge-ready PRs, the lane should not refresh main, query the suites
  # run list, or prime the open-PR census. A blocked-PR retry remains separate.
  echo '{"units":[]}' > "$UNITS"
  ROOT="$fixture/empty-root"
  tick_prs_changed
  : > "$GH_CALLS"
  gate_eval_sha() { printf '%040x\n' 1; }
  run_merge_lane
  [[ ! -s "$GH_CALLS" ]] || fail "empty merge lane made GitHub calls: $(cat "$GH_CALLS")"
}

stuck_setup() {
  STUCK_PR=6001
  STUCK_HEAD="$(printf '%040x' "$STUCK_PR")"
  STUCK_BRANCH="agent/issue-$STUCK_PR"
  STUCK_NEW_HEAD="$(printf '%040x' 7001)"
  STUCK_TREE="$(printf '%040x' 7002)"
  STAMP=2026-11-11T22:00:00Z
  NOW_EPOCH="$(date -u -d "$STAMP" +%s)"
  CI_STUCK_UNQUEUED_SECONDS=1800
  ROOT="$fixture/repo"; MAIN_HEAD="$(printf '%040x' 7003)"
  CFG="$(jq -c . "$supervisor/autopi/config.json")"
  TICK_PR_STATE=(); TICK_PR_CHECK_CENSUS='{}'; TICK_PRS='[]'
  TICK_HOTFIX_ISSUES='[]'; TICK_HOTFIX_ISSUES_LOADED=true
  TICK_UNFINISHED_LOADED=true; TICK_UNFINISHED='[]'; TICK_UNFINISHED_ALL_OK=true
  CI_RUN_JOBS_CACHE=()
  SCHED_LOCK_HELD=true
  GH_CALLS="$fixture/stuck-gh-calls"; : > "$GH_CALLS"
  LOG="$fixture/stuck-scheduler.log"; : > "$LOG"
  command jq -cn --arg head "$STUCK_HEAD" --arg branch "$STUCK_BRANCH" \
    '{units:[{id:"unit-6001",pr:6001,branch:$branch,lane:"pr",stage:"ready-to-merge",approved_sha:$head,history:[]}]}' > "$UNITS"
  STUCK_READY="$(jq -cn --arg head "$STUCK_HEAD" --arg branch "$STUCK_BRANCH" \
    '{id:"unit-6001",pr:6001,branch:$branch,lane:"pr",stage:"ready-to-merge",approved_sha:$head,
      pr_open_head:$head,pr_open_draft:false,pr_open_mergeable:"MERGEABLE",pr_open_checks:[{name:"CI",bucket:"pending"}] }')"
  merge_candidates() { printf '%s\n' "$STUCK_READY"; }
  merge_gate_suites_active() { MERGE_GATE_SUITES_NOTE=""; return 1; }
  ci_classify_run() { :; }
  tick_prs_prime() { :; }; pr_branch_writer_gate() { return 0; }
  merge_census_retry() { :; }
  tick_pr_mergeable() { printf 'MERGEABLE\n'; }
  unfinished_runs() { printf '%s' "$TICK_UNFINISHED"; }
  guarded_write() { "$@"; }
  git() {
    case " $* " in
      *" fetch -q origin main "*) return 0 ;;
      *" fetch -q --no-tags origin "*) return 0 ;;
      *" rev-parse -q --verify refs/remotes/origin/main "*) printf '%s\n' "$MAIN_HEAD" ;;
      *" rev-parse --verify refs/autopi/merge-candidates/"*) printf '%s\n' "$STUCK_HEAD" ;;
      *) command git "$@" ;;
    esac
  }
  gh() {
    printf '%s\n' "$*" >> "$GH_CALLS"
    case "$*" in
      *'--method GET repos/{owner}/{repo}/git/commits/'*) printf '%s\n' "$STUCK_TREE" ;;
      *'--method POST repos/{owner}/{repo}/git/commits'*) printf '%s\n' "$STUCK_NEW_HEAD" ;;
      *'--method PATCH repos/{owner}/{repo}/git/refs/heads/'*) printf '%s\n' "$STUCK_NEW_HEAD" ;;
      *) return 97 ;;
    esac
  }
}

stuck_runs() {
  local first_at="$1" second_at="${2:-$1}"
  TICK_UNFINISHED="$(jq -cn --arg head "$STUCK_HEAD" --arg branch "$STUCK_BRANCH" \
    --arg a "$first_at" --arg b "$second_at" \
    '[{databaseId:7301,event:"pull_request",headSha:$head,headBranch:$branch,status:"queued",createdAt:$a},
      {databaseId:7302,event:"pull_request",headSha:$head,headBranch:$branch,status:"queued",createdAt:$b}]')"
  CI_RUN_JOBS_CACHE[7301]='[]'; CI_RUN_JOBS_CACHE[7302]='[]'
}

stuck_target_run() {
  local completed_at="$1" target_at="$2"
  TICK_UNFINISHED="$(jq -cn --arg head "$STUCK_HEAD" --arg branch "$STUCK_BRANCH" \
    --arg completed_at "$completed_at" --arg target_at "$target_at" \
    '[{databaseId:7303,event:"pull_request",headSha:$head,headBranch:$branch,status:"completed",createdAt:$completed_at},
      {databaseId:7304,event:"pull_request_target",headSha:$head,headBranch:$branch,status:"queued",createdAt:$target_at}]')"
  CI_RUN_JOBS_CACHE=()
  CI_RUN_JOBS_CACHE[7304]='[]'
  unfinished_runs() { command jq -c '[.[] | select(.status != "completed")]' <<<"$TICK_UNFINISHED"; }
}

run_stuck_unqueued_case() {
  stuck_setup
  stuck_runs "$(date -u -d "$STAMP - 45 minutes" +%Y-%m-%dT%H:%M:%SZ)" \
    "$(date -u -d "$STAMP - 40 minutes" +%Y-%m-%dT%H:%M:%SZ)"
  run_merge_lane_pass
  [[ "$(call_count api --method)" == 3 ]] || fail "stale zero-job runs did not make the tree GET, commit POST and ref PATCH: $(cat "$GH_CALLS")"
  grep -Fq 'STUCK-UNQUEUED unit=unit-6001 PR#6001' "$LOG" || fail 'stale zero-job run was not logged with its unit and PR'
  grep -Fq "head=$STUCK_HEAD" "$LOG" && grep -Fq 'run_ids=7301,7302' "$LOG" \
    || fail 'STUCK-UNQUEUED did not name the head and all run ids'
  grep -Fq -- '--method POST repos/{owner}/{repo}/git/commits' "$GH_CALLS" \
    || fail 'retrigger did not create an empty commit through the git API'
  grep -Fq "tree=$STUCK_TREE" "$GH_CALLS" && grep -Fq "parents[]=$STUCK_HEAD" "$GH_CALLS" \
    || fail 'commit POST did not reuse the head tree and parent'
  grep -Fq -- "--method PATCH repos/{owner}/{repo}/git/refs/heads/$STUCK_BRANCH" "$GH_CALLS" \
    && grep -Fq 'force=false' "$GH_CALLS" || fail 'retrigger did not update the branch without force'
  command jq -e --arg head "$STUCK_HEAD" '.units[0].ci_unqueued_retrigger_head == $head
    and any(.units[0].history[]; .stage == "ci-stuck-unqueued")' "$UNITS" >/dev/null \
    || fail 'unit did not record the retriggered head and history'
  : > "$GH_CALLS"; : > "$LOG"
  run_merge_lane_pass
  [[ ! -s "$GH_CALLS" ]] || fail "same head retriggered twice: $(cat "$GH_CALLS")"

  stuck_setup
  stuck_target_run "$(date -u -d "$STAMP - 45 minutes" +%Y-%m-%dT%H:%M:%SZ)" \
    "$(date -u -d "$STAMP - 40 minutes" +%Y-%m-%dT%H:%M:%SZ)"
  run_merge_lane_pass
  grep -Fq 'STUCK-UNQUEUED unit=unit-6001 PR#6001' "$LOG" \
    || fail 'stale pull_request_target run was not retriggered after pull_request completed'
  grep -Fq "run_ids=7304" "$LOG" || fail 'completed pull_request run was included in the retrigger'
  [[ "$(awk '$1 == "api" && $2 == "--method" && $3 == "POST" && $4 == "repos/{owner}/{repo}/git/commits" { n++ } END { print n+0 }' "$GH_CALLS")" == 1 ]] \
    || fail "pull_request_target retrigger did not create exactly one empty commit: $(cat "$GH_CALLS")"
  [[ "$(awk -v endpoint="repos/{owner}/{repo}/git/refs/heads/$STUCK_BRANCH" \
    '$1 == "api" && $2 == "--method" && $3 == "PATCH" && $4 == endpoint && index($0, "force=false") > 0 { n++ } END { print n+0 }' "$GH_CALLS")" == 1 ]] \
    || fail "pull_request_target retrigger did not make exactly one force=false ref update: $(cat "$GH_CALLS")"

  stuck_setup
  stuck_runs "$(date -u -d "$STAMP - 10 minutes" +%Y-%m-%dT%H:%M:%SZ)"
  run_merge_lane_pass
  [[ ! -s "$GH_CALLS" ]] || fail "young queued runs were retriggered: $(cat "$GH_CALLS")"

  stuck_setup
  stuck_runs "$(date -u -d "$STAMP - 45 minutes" +%Y-%m-%dT%H:%M:%SZ)"
  CI_RUN_JOBS_CACHE[7302]='[{"status":"queued"}]'
  run_merge_lane_pass
  [[ ! -s "$GH_CALLS" ]] || fail "a queued run with jobs was retriggered: $(cat "$GH_CALLS")"

  stuck_setup
  STUCK_BRANCH=main
  STUCK_READY="$(jq -c --arg head "$STUCK_HEAD" '.branch="main" | .ci_adopt_head=$head' <<<"$STUCK_READY")"
  command jq --arg head "$STUCK_HEAD" '.units[0].branch="main" | .units[0].ci_adopt_head=$head' "$UNITS" > "$fixture/main-branch-units.json"
  mv "$fixture/main-branch-units.json" "$UNITS"
  stuck_runs "$(date -u -d "$STAMP - 45 minutes" +%Y-%m-%dT%H:%M:%SZ)"
  run_merge_lane_pass
  [[ ! -s "$GH_CALLS" ]] || fail "main branch was retriggered: $(cat "$GH_CALLS")"

  stuck_setup
  STUCK_READY="$(jq -c --arg old "$(printf '%040x' 6999)" '.ci_unqueued_retrigger_head=$old' <<<"$STUCK_READY")"
  command jq --arg old "$(printf '%040x' 6999)" '.units[0].ci_unqueued_retrigger_head=$old' "$UNITS" > "$fixture/old-head-units.json"
  mv "$fixture/old-head-units.json" "$UNITS"
  stuck_runs "$(date -u -d "$STAMP - 45 minutes" +%Y-%m-%dT%H:%M:%SZ)"
  cancel_unit_runs() { :; }
  run_merge_lane_pass
  [[ ! -s "$GH_CALLS" ]] || fail "second stuck head was retriggered instead of escalated: $(cat "$GH_CALLS")"
  command jq -e '.units[0].stage == "supervisor-review"
    and any(.units[0].history[]; .stage == "supervisor-escalated")' "$UNITS" >/dev/null \
    || fail 'second stuck head did not escalate to supervisor-review'
}

case "${1:-all}" in
  ci-batch)
    run_ci_batch_case
    echo 'ci-merge-admission-batch.test.sh ci-batch: pass (30 PRs use one PR census and one GraphQL path batch; slot run reads stay bounded)'
    ;;
  ci-zero-slots)
    run_ci_zero_slot_case
    echo 'ci-merge-admission-batch.test.sh ci-zero-slots: pass (zero free slots make no per-PR reads)'
    ;;
  merge-empty)
    run_merge_empty_case
    echo 'ci-merge-admission-batch.test.sh merge-empty: pass (no merge-ready PRs means no GitHub calls)'
    ;;
  stuck-unqueued)
    run_stuck_unqueued_case
    echo 'ci-merge-admission-batch.test.sh stuck-unqueued: pass (stale empty queued runs retrigger once per head; young/job-bearing runs wait; second stuck head escalates)'
    ;;
  ci-facts)
    run_ci_facts_case
    echo 'ci-merge-admission-batch.test.sh ci-facts: pass (Dagger raw failures become bounded facts; explicit marker remains authoritative)'
    ;;
  ci-dagger-engine-loss)
    run_ci_dagger_engine_loss_case
    echo 'ci-merge-admission-batch.test.sh ci-dagger-engine-loss: pass (Dagger EOF keeps approval and uses the runner-infra route; ordinary failures keep stale-base routing)'
    ;;
  all)
    run_ci_batch_case
    run_ci_zero_slot_case
    run_merge_empty_case
    run_ci_facts_case
    run_ci_dagger_engine_loss_case
    echo 'ci-merge-admission-batch.test.sh: pass (30 PRs use one census; zero-slot admission makes no per-PR reads; empty merge lane makes no GitHub calls; Dagger logs and infra routing stay distinct)'
    run_stuck_unqueued_case
    echo 'ci-merge-admission-batch.test.sh: pass (30 PRs use one census; zero-slot admission makes no per-PR reads; empty merge lane makes no GitHub calls; stuck unqueued CI retriggers once per head)'
    ;;
  *) fail "unknown test mode: $1" ;;
esac
