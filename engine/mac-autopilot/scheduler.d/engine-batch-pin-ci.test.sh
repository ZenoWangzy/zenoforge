#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
engine_dir="$MODEL_POLICY_TEST_ENGINE"
fixture="$test_env_root/engine-batch-pin-ci"
repo="$fixture/source"
mkdir -p "$fixture/clones" "$fixture/supervisor/autopi/alerts" "$repo/tools"
export GIT_AUTHOR_NAME='batch fixture' GIT_AUTHOR_EMAIL='batch@example.invalid'
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
export BATCH_RECORD="$fixture/merged"
export MAC_AUTOPILOT_ROOT="$repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor" MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
export REQUIRED_PR_CHECKS_FILE="$engine_dir/mac-autopilot/required-pr-checks.json"
cp "$engine_dir/mac-autopilot/config.template.json" "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '{"workers":[]}\n' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
printf '{"units":[]}\n' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
A="$MAC_AUTOPILOT_RUNTIME_DIR"; LOG="$A/scheduler.log"; STAMP=T
fail() { printf 'engine-batch-pin-ci.test.sh: %s\n' "$*" >&2; exit 1; }

git init -q -b main "$repo"
cat > "$repo/tools/merge-pr.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
MERGE_PR_GATE_RE='^tools/pin-vecta[.]sh$'
merge_pr_red_receipt_ci_superseded() { [[ "${STRICT_CI_GREEN:-0}" == 1 ]]; }
merge_pr_result_is_green() { jq -e '.green == true' "$1" >/dev/null; }
[[ "${BASH_SOURCE[0]}" == "$0" ]] || return 0
[[ "${2:-}" == "$(git rev-parse HEAD)" ]]
[[ "$(git config --local --get credential.helper)" == 'cache --timeout=10' ]]
[[ "${GH_REPO:-}" == ZenoWangzy/zenoforge ]]
git rev-parse HEAD > "$BATCH_RECORD"
SH
printf 'base\n' > "$repo/data"
git -C "$repo" add .
git -C "$repo" commit -qm base
git clone -q --bare "$repo" "$fixture/origin.git"
git -C "$repo" remote add origin ../origin.git
git -C "$repo" config --local credential.helper 'cache --timeout=10'
git -C "$repo" checkout -qb candidate
printf 'candidate\n' >> "$repo/data"
git -C "$repo" add data
git -C "$repo" commit -qm candidate
head=$(git -C "$repo" rev-parse HEAD)
fixture_head="$head"
git --git-dir="$fixture/origin.git" fetch -q "$repo" "$head"
git --git-dir="$fixture/origin.git" update-ref refs/pull/17/head "$head"
CFG=$(jq -c --arg script "$repo/tools/merge-pr.sh" --arg clones "$fixture/clones" '.engine_batch_land={enabled:true,merge_script:$script,clones_dir:$clones}' "$A/config.json")
CI_HEAD="$head" CI_STATUS=COMPLETED CI_CONCLUSION=SUCCESS CI_WORKFLOW=engine-tests CI_RUN_STATUS=completed CI_RUN_CONCLUSION=success CI_RUN_PR=17 CI_RUN_BASE=main CI_RUN_ASSOC=1 CI_UNIQUE=1 CI_WITH_CLI=0 CI_OLD_FAILURE=0
CI_FILES='[{"filename":"engine/example.sh"}]'
export GH_REPO=other/repo
export GH_KEY_CACHE_DIR="$fixture/cache-initial"
gh_pr_files_cached() { printf '%s\n' '[{"filename":"engine/other-repository.sh"}]'; }
unset -f gh_pr_files_cached_for_repo

gh() {
  case "$1 $2" in
    'pr list') jq -cn --arg head "$fixture_head" '[{number:17,headRefOid:$head,isDraft:false,mergeable:"MERGEABLE"}]' ;;
    'pr view') jq -cn --arg head "$CI_HEAD" --arg status "$CI_STATUS" --arg conclusion "$CI_CONCLUSION" --arg workflow "$CI_WORKFLOW" --argjson cli "$CI_WITH_CLI" --argjson old "$CI_OLD_FAILURE" '{headRefOid:$head,statusCheckRollup:([{__typename:"CheckRun",workflowName:$workflow,name:"select",status:$status,conclusion:$conclusion,startedAt:"2026-11-29T02:00:00Z"},{__typename:"CheckRun",workflowName:$workflow,name:"suites (0)",status:$status,conclusion:$conclusion,startedAt:"2026-11-29T02:00:00Z"}] + (if $cli == 1 then [{__typename:"CheckRun",workflowName:"cli-tests",name:"cli",status:"COMPLETED",conclusion:"SUCCESS"}] else [] end) + (if $old == 1 then [{__typename:"CheckRun",workflowName:$workflow,name:"suites (0)",status:"COMPLETED",conclusion:"FAILURE",startedAt:"2026-11-29T01:00:00Z"}] else [] end))}' ;;
    'api repos/ZenoWangzy/zenoforge/pulls/17') jq -cn --arg head "$CI_HEAD" '{number:17,state:"open",head:{sha:$head,ref:"candidate",repo:{full_name:"ZenoWangzy/zenoforge"}},base:{ref:"main"}}' ;;
    'api --paginate')
      if [[ "$*" == *'repos/ZenoWangzy/zenoforge/pulls/17/files?'* ]]; then
        printf '%s\n' "$CI_FILES"
      elif [[ "$*" == *'/actions/workflows/'* ]]; then
        workflow="$CI_WORKFLOW"
        if [[ "$*" == *'/cli-tests.yml/'* ]]; then [[ "$CI_WITH_CLI" == 1 ]] || { printf '[{"workflow_runs":[]}]\n'; return; }; workflow=cli-tests; fi
        jq -cn --arg head "$CI_HEAD" --arg status "$CI_RUN_STATUS" --arg conclusion "$CI_RUN_CONCLUSION" --arg workflow "$workflow" --argjson pr "$CI_RUN_PR" --arg base "$CI_RUN_BASE" --argjson assoc "$CI_RUN_ASSOC" '[{workflow_runs:[{head_sha:$head,head_branch:"candidate",head_repository:{full_name:"ZenoWangzy/zenoforge"},status:$status,conclusion:$conclusion,name:$workflow,event:"pull_request",run_number:1,run_attempt:1,pull_requests:(if $assoc == 1 then [{number:$pr,base:{ref:$base}}] else [] end)}]}]'
      else
        jq -cn --arg head "$CI_HEAD" --argjson unique "$CI_UNIQUE" '[if $unique == 1 then [{number:17,state:"open",head:{sha:$head},base:{ref:"main"}}] else [{number:17,state:"open",head:{sha:$head},base:{ref:"main"}},{number:18,state:"closed",head:{sha:$head},base:{ref:"other"}}] end]'
      fi ;;
    *) return 1 ;;
  esac
}

engine_batch_land
[[ -s "$BATCH_RECORD" ]] || { cat "$LOG" >&2; fail 'green PR CI did not admit the exact head without a local receipt'; }
[[ "$(cat "$BATCH_RECORD")" == "$head" ]] || fail 'green PR CI did not admit the exact head without a local receipt'
: > "$BATCH_RECORD"
git init -q "$fixture/clones/red"
mkdir -p "$fixture/clones/red/.git/zf-test-receipts"
printf '1\tbash engine/example.test.sh\n' > "$fixture/clones/red/.git/zf-test-receipts/$head"
engine_batch_land
[[ ! -s "$BATCH_RECORD" ]] || fail 'green CI hid a failed local receipt'
STRICT_CI_GREEN=1 engine_batch_land
[[ "$(cat "$BATCH_RECORD")" == "$head" ]] || fail 'strict green CI did not supersede a failed per-command receipt'
: > "$BATCH_RECORD"
: > "$fixture/clones/red/.git/zf-test-receipts/$head"
mkdir -p "$fixture/clones/red/.git/zenoforge-merge-pr"
printf '{"sha":"%s","green":false}\n' "$head" > "$fixture/clones/red/.git/zenoforge-merge-pr/$head.json"
engine_batch_land
[[ ! -s "$BATCH_RECORD" ]] || fail 'green CI hid a failed local full-suite result'
mv "$fixture/clones/red/.git/zenoforge-merge-pr/$head.json" "$fixture/prior-result.json"
CI_HEAD=0000000000000000000000000000000000000000
engine_batch_land
[[ ! -s "$BATCH_RECORD" ]] || fail 'a receipt for another head admitted the PR'
CI_HEAD="$head" CI_STATUS=IN_PROGRESS CI_CONCLUSION=''
engine_batch_land
[[ ! -s "$BATCH_RECORD" ]] || fail 'pending PR CI admitted the PR'
CI_STATUS=COMPLETED CI_CONCLUSION=SUCCESS CI_RUN_STATUS=in_progress CI_RUN_CONCLUSION=''
engine_batch_land
[[ ! -s "$BATCH_RECORD" ]] || fail 'an incomplete workflow admitted the PR'
CI_RUN_STATUS=completed CI_RUN_CONCLUSION=success CI_WORKFLOW=other
engine_batch_land
[[ ! -s "$BATCH_RECORD" ]] || fail 'checks from another workflow admitted the PR'
CI_WORKFLOW=engine-tests CI_RUN_PR=18
engine_batch_land
[[ ! -s "$BATCH_RECORD" ]] || fail 'another PR workflow admitted this head'
CI_RUN_PR=17 CI_RUN_BASE=other
engine_batch_land
[[ ! -s "$BATCH_RECORD" ]] || fail 'a workflow against another base admitted the PR'
CI_RUN_BASE=main
CI_OLD_FAILURE=1
engine_batch_land
[[ "$(cat "$BATCH_RECORD")" == "$head" ]] || fail 'a successful newer rerun was hidden by an older failure'
: > "$BATCH_RECORD"
CI_OLD_FAILURE=0
CI_RUN_ASSOC=0 CI_UNIQUE=1
engine_batch_land
[[ "$(cat "$BATCH_RECORD")" == "$head" ]] || fail 'a unique same-branch run without associations was not accepted'
: > "$BATCH_RECORD"
CI_UNIQUE=0
engine_batch_land
[[ ! -s "$BATCH_RECORD" ]] || fail 'an unassociated run also matching a closed PR admitted the PR'
GH_KEY_CACHE_DIR="$fixture/cache-nongate" CI_RUN_ASSOC=1 CI_UNIQUE=1 CI_FILES='[{"filename":"engine/land-direct-main.sh"},{"filename":"cli/example.mjs"}]'
engine_batch_land
[[ "$(cat "$BATCH_RECORD")" == "$head" ]] || fail 'a non-gate CLI path waited for an untriggered CLI workflow'
: > "$BATCH_RECORD"
GH_KEY_CACHE_DIR="$fixture/cache-gate" CI_RUN_ASSOC=1 CI_UNIQUE=1 CI_FILES='[{"filename":"tools/pin-vecta.sh"}]'
engine_batch_land
[[ ! -s "$BATCH_RECORD" ]] || fail 'a gate-file PR merged without the CLI receipt'
CI_WITH_CLI=1
engine_batch_land
[[ "$(cat "$BATCH_RECORD")" == "$head" ]] || fail 'a gate-file PR with both workflow receipts was refused'
: > "$BATCH_RECORD"
GH_KEY_CACHE_DIR="$fixture/cache-workflow" CI_WORKFLOW=engine-tests CI_FILES='[{"filename":".github/workflows/engine-tests.yml"}]'
engine_batch_land
[[ ! -s "$BATCH_RECORD" ]] || fail 'a PR changing its CI workflow used CI as its own receipt'
GH_KEY_CACHE_DIR="$fixture/cache-renamed" CI_FILES='[{"filename":"archived-workflow.yml","previous_filename":".github/workflows/engine-tests.yml"}]'
engine_batch_land
[[ ! -s "$BATCH_RECORD" ]] || fail 'a renamed CI workflow used CI as its own receipt'

mkdir -p "$fixture/bin"
export BATCH_REAL_GIT="$(command -v git)"
cat > "$fixture/bin/git" <<'SH'
#!/usr/bin/env bash
if [[ "$*" == *'fetch -q --no-tags origin'* ]]; then sleep 10; exit 1; fi
exec "$BATCH_REAL_GIT" "$@"
SH
chmod +x "$fixture/bin/git"
if PATH="$fixture/bin:$PATH" engine_batch_ci_merge 17 "$head" "$repo/tools/merge-pr.sh" 1 ZenoWangzy/zenoforge > "$fixture/timeout.log" 2>&1; then
  fail 'a timed-out fetch reached merge'
fi
[[ ! -s "$BATCH_RECORD" ]] || fail 'the merge helper ran after the fetch timed out'
printf 'ok - engine batch admits an exact-head green PR CI receipt\n'
