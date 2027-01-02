#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
source "$MODEL_POLICY_TEST_REPO/tools/merge-pr.sh"
unset GH_KEY_CACHE_DIR
gh_key_cache_root() {
  local digest
  digest="$(printf '%s\0%s\0%s\0%s\0%s\0%s' "${PR_FILES:-}" "${PR_FILE_STATUSES:-}" "${PR_FILES_BY_PR:-}" "${PR_REST_RUNS:-}" "${PR_REST_ACTIONS:-}" "${PR_FILES_API_ERROR:-0}" | sha256sum)" || return 1
  printf '%s/%s\n' "$test_env_root/gh-key-cache" "${digest%% *}"
}
merge_pr_static_scans() { return 0; }
merge_pr_review_family() { return 0; }
merge_pr_pin_dry_ok() { return 0; }
ci_rollup() {
  jq -cn '
    ([{name:"cla",workflowName:"CLA"},{name:"cli",workflowName:"cli-tests"}]
      + [range(0;8) | {name:("suites (" + tostring + ")"),workflowName:"engine-tests",detailsUrl:("https://example.invalid/actions/runs/1234/job/\(1000 + .)")}])
    | map(. + {__typename:"CheckRun",status:"COMPLETED",conclusion:"SUCCESS"})'
}
ci_external_rollup() {
  jq -cn '[{name:"unit tests",workflowName:"checks"},{name:"build",workflowName:"checks"}]
    | map(. + {__typename:"CheckRun",status:"COMPLETED",conclusion:"SUCCESS",startedAt:"2026-11-12T10:00:00Z"})'
}
ci_rest_external_green() {
  PR_REST_RUNS='{"check_runs":[{"name":"unit tests","check_suite":{"id":41},"status":"completed","conclusion":"success","started_at":"2026-11-12T10:00:00Z"},{"name":"build","check_suite":{"id":41},"status":"completed","conclusion":"success","started_at":"2026-11-12T10:00:00Z"}]}'
  PR_REST_ACTIONS='{"workflow_runs":[{"id":41,"check_suite_id":41,"name":"checks","status":"completed"}]}'
}
merge_pr_export_suites() { # the PR head's suites come from $fixture/head, not a fetch
  local path root="${TRAP_FIXTURE_REPO:-$repo}"
  if [[ -n ${PR_FIXTURE_HEAD_SHA:-} ]]; then
    git -C "$root" update-ref "refs/zf-merge-pr/$1" "$PR_FIXTURE_HEAD_SHA"
  fi
  for path in "${@:3}"; do
    [[ -f "$fixture/head/$path" ]] || continue
    mkdir -p "$2/$(dirname "$path")"
    cp "$fixture/head/$path" "$2/$path"
  done
}
merge_pr_root() { printf '%s\n' "${TRAP_FIXTURE_REPO:-$repo}"; }

fixture="$test_env_root/merge-pr"
repo="$fixture/repo"
file_calls="$fixture/file-api-calls"
check_calls="$fixture/check-runs-api-calls"
workflow_run_calls="$fixture/workflow-run-api-calls"
engine_repo_identity=example-owner/engine-fixture
suite_calls="$fixture/check-suites-api-calls"
commit_message_calls="$fixture/commit-message-api-calls"
mkdir -p "$repo" "$fixture"
git init -q -b main "$repo"
git -C "$repo" config user.name 'Merge Helper Test'
git -C "$repo" config user.email merge-helper-test@example.invalid
printf 'fixture\n' > "$repo/source"
git -C "$repo" add source
git -C "$repo" commit -qm 'fixture head'
sha="$(git -C "$repo" rev-parse HEAD)"

fail() { printf 'merge-pr-helper.test.sh: %s\n' "$*" >&2; exit 1; }
trusted_validator_fixture="$fixture/trusted-validator"
trusted_validator_origin="$trusted_validator_fixture/origin.git"
trusted_validator_seed="$trusted_validator_fixture/seed"
trusted_validator_clone="$trusted_validator_fixture/clone"
mkdir -p "$trusted_validator_fixture"
git init --bare -q --initial-branch=main "$trusted_validator_origin"
git init -q -b main "$trusted_validator_seed"
git -C "$trusted_validator_seed" config user.name 'Merge Helper Test'
git -C "$trusted_validator_seed" config user.email merge-helper-test@example.invalid
mkdir -p "$trusted_validator_seed/engine"
printf 'process.stdout.write("trusted-main-validator\\n");\n' > "$trusted_validator_seed/engine/update-branch-reuse.mjs"
git -C "$trusted_validator_seed" add engine/update-branch-reuse.mjs
git -C "$trusted_validator_seed" commit -qm 'trusted main validator'
git -C "$trusted_validator_seed" remote add origin "$trusted_validator_origin"
git -C "$trusted_validator_seed" push -q -u origin main
git -C "$trusted_validator_seed" checkout -q -b agent/untrusted-validator
printf 'process.stdout.write("pull-request-validator\\n");\n' > "$trusted_validator_seed/engine/update-branch-reuse.mjs"
git -C "$trusted_validator_seed" commit -qam 'pull request validator'
git -C "$trusted_validator_seed" checkout -q main
printf 'main change\n' > "$trusted_validator_seed/main.txt"
git -C "$trusted_validator_seed" add main.txt
git -C "$trusted_validator_seed" commit -qm 'main change'
git -C "$trusted_validator_seed" checkout -q agent/untrusted-validator
git -C "$trusted_validator_seed" merge -q --no-ff main -m 'merge main into pull request'
trusted_validator_head=$(git -C "$trusted_validator_seed" rev-parse HEAD)
git -C "$trusted_validator_seed" push -q origin main
git -C "$trusted_validator_seed" push -q origin HEAD:refs/pull/17/head
git clone -q "$trusted_validator_origin" "$trusted_validator_clone"
trusted_validator_result=$(TRAP_FIXTURE_REPO="$trusted_validator_clone" merge_pr_update_branch_reuse 17 "$trusted_validator_head") \
  || fail 'update-branch receipt validator refused a valid trusted-main fixture'
[[ $trusted_validator_result == trusted-main-validator ]] \
  || fail "update-branch receipt used the PR validator instead of origin/main: $trusted_validator_result"
assert_refuses() {
  local expected="$1" output
  if merge_pr_gate 17 "$sha" "$repo" > "$fixture/gate-output" 2>&1; then
    fail "gate unexpectedly accepted $expected"
  fi
  output="$(cat "$fixture/gate-output")"
  [[ "$output" == *"refusing to merge PR #17: $expected"* ]] || fail "wrong refusal for $expected: $output"
}
assert_refusal_class() {
  local reason="$1" class="$2" human_line="$3" fix="${4:-}" rc output
  if merge_pr_refuse 17 "$reason" "$fix" > "$fixture/refusal-output" 2>&1; then
    fail "refusal unexpectedly accepted $reason"
  else
    rc=$?
  fi
  [[ "$rc" == 1 ]] || fail "refusal returned $rc for $reason"
  output="$(cat "$fixture/refusal-output")"
  [[ "$output" == "$human_line"$'\nrefuse:merge-pr:'"$class" ]] || fail "wrong refusal class or human line for $reason: $output"
}

assert_refusal_class 'could not read the PR head' transient \
  'refusing to merge PR #17: could not read the PR head; fix: retry; if it repeats check gh auth status, the network and the checkout path'
assert_refusal_class 'parallel rebase is in progress' contention \
  'refusing to merge PR #17: parallel rebase is in progress'
assert_refusal_class 'PR head changed before the pin dry run' contention \
  'refusing to merge PR #17: PR head changed before the pin dry run'
assert_refusal_class 'merge lock held by another lane' contention \
  'refusing to merge PR #17: merge lock held by another lane'
assert_refusal_class 'another merge is in progress' contention \
  'refusing to merge PR #17: another merge is in progress'
assert_refusal_class 'pending checks: x' pending 'refusing to merge PR #17: pending checks: x'
assert_refusal_class 'engine PR waits for PR CI: missing required checks: cli' pending \
  'refusing to merge PR #17: engine PR waits for PR CI: missing required checks: cli'
assert_refusal_class 'selected sha=0123: live engine artifact is unavailable' transient \
  'refusing to merge PR #17: selected sha=0123: live engine artifact is unavailable; fix: host side: fix the live engine artifact or target configuration on this host; the worker must not change code; retry once the host is fixed'
assert_refusal_class 'PR head changed before the engine artifact preflight' contention \
  'refusing to merge PR #17: PR head changed before the engine artifact preflight'
assert_refusal_class 'missing required checks: x' fix 'refusing to merge PR #17: missing required checks: x'
assert_refusal_class 'failed checks are blocked while another check is in progress' fix \
  'refusing to merge PR #17: failed checks are blocked while another check is in progress'
assert_refusal_class 'failed checks mention another merge is in progress' fix \
  'refusing to merge PR #17: failed checks mention another merge is in progress'
assert_refusal_class 'failed checks: x' fix 'refusing to merge PR #17: failed checks: x'
assert_refusal_class 'pending checks: x; missing required checks: y' fix \
  'refusing to merge PR #17: pending checks: x; missing required checks: y'
assert_refusal_class "PR CI has not completed all required test checks for $sha" fix \
  "refusing to merge PR #17: PR CI has not completed all required test checks for $sha; fix: wait for PR CI to pass on this head, then rerun tools/merge-pr.sh <pr>" \
  'wait for PR CI to pass on this head, then rerun tools/merge-pr.sh <pr>'

: > "$fixture/gh-calls"
PR_HEAD="$sha"
PR_CHECKS='[]'
PR_CI_ROLLUP='[]'
PR_BODY=$'## prior-art\nFollows required status checks: https://docs.github.com/en/repositories/configuring-branches-and-merges-in-your-repository/managing-protected-branches/about-protected-branches\nLive evidence: stacked-parent: applied\n'
PR_FILES='["tools/quick-land.sh"]'
PR_FILE_STATUSES='[]'
PR_META='{"title":"fixture","body":""}'
PR_LIST='[]'
PR_FILES_BY_PR='{}'
PR_HEAD_REF=parent-branch
PR_REPO_NAME=example-maintainer/example-repo
PR_CHILDREN='[]'
PR_CI_VIEW_ERROR=0
PR_CI_VIEW_OUTPUT=''
PR_FILES_API_ERROR=0
PR_CLI_WORKFLOW="$MODEL_POLICY_TEST_REPO/.github/workflows/cli-tests.yml"
PR_GRAPHQL_DOWN=0
PR_REST_RUNS='{"check_runs":[]}'
PR_REST_STATUS='{"statuses":[]}'
PR_REST_ACTIONS='{"workflow_runs":[{"id":7,"check_suite_id":11,"name":"cli-tests","status":"queued"}]}'
PR_REST_SUITES='{"check_suites":[]}'
PR_REPO_API_ERROR=0
PR_HEAD_MESSAGE=''
pr_view_head_sha() {
  local digest
  digest="$(printf '%s\0%s\0%s' "${PR_CI_HEAD:-$PR_HEAD}" "$PR_FILES" "${PR_HEAD_DATE:-}" | sha256sum)" || return 1
  printf '%s\n' "${digest%% *}" | cut -c1-40
}
gh() {
  case "$1 $2" in
    'pr view')
      if [[ "$PR_GRAPHQL_DOWN" == 1 ]]; then
        printf 'GraphQL: API rate limit already exceeded\n' >&2
        return 1
      fi
      if [[ "$*" == *headRefName* ]]; then
        printf '{"headRefName":"%s"}\n' "$PR_HEAD_REF"
        return
      fi
      printf 'view:%s\n' "$*" >> "$fixture/gh-calls"
      if [[ "$*" == *headRefOid,statusCheckRollup* ]]; then
        [[ "$PR_CI_VIEW_ERROR" == 0 ]] || return 1
        if [[ -n "$PR_CI_VIEW_OUTPUT" ]]; then printf '%s\n' "$PR_CI_VIEW_OUTPUT"; return; fi
        printf '{"headRefOid":"%s","statusCheckRollup":%s,"files":%s}\n' "${PR_CI_HEAD:-$PR_HEAD}" "$PR_CI_ROLLUP" "$(jq -cn --argjson files "$PR_FILES" '$files[:100] | map({path:.})')"
      elif [[ "$*" == *body,headRefOid* ]]; then
        [[ "$PR_BODY" != gh-error ]] || return 1
        jq -cn --arg body "$PR_BODY" --arg sha "$(pr_view_head_sha)" '{body:$body,headRefOid:$sha}'
      elif [[ "$*" == *body,files* ]]; then
        [[ "$PR_BODY" != gh-error && "${PR_FILES_VIEW_DOWN:-0}" != 1 ]] || return 1
        jq -cn --arg body "$PR_BODY" --argjson files "$PR_FILES" --arg at "${PR_HEAD_DATE:-}" \
          '{body:$body,files:($files | map({path:.})),commits:(if $at == "" then [] else [{committedDate:$at}] end)}'
      else
        printf '{"headRefOid":"%s"}\n' "$PR_HEAD"
      fi
      ;;
    'pr checks')
      printf 'checks:%s\n' "$*" >> "$fixture/gh-calls"
      local unregistered; unregistered="$(cat "$fixture/no-checks-left" 2>/dev/null || printf 0)"
      if (( unregistered > 0 )); then
        printf '%s\n' "$((unregistered - 1))" > "$fixture/no-checks-left"
        printf "no checks reported on the 'parent-branch' branch\n" >&2
        return 1
      fi
      if [[ "$PR_GRAPHQL_DOWN" == 1 ]]; then
        printf 'GraphQL: API rate limit already exceeded\n' >&2
        return 1
      fi
      if [[ "$PR_CHECKS" == gh-error ]]; then
        printf 'gh pr checks: API error\n' >&2
        return 1
      fi
      printf '%s\n' "$PR_CHECKS"
      if jq -e 'any(.[]; .bucket == "fail" or .bucket == "pending")' <<<"$PR_CHECKS" >/dev/null 2>&1; then
        return 8
      fi
      ;;
    'pr diff')
      printf '%s\n' "${PR_DIFF:-}"
      ;;
    'pr merge')
      [[ "$PR_GRAPHQL_DOWN" != 1 ]] || { printf 'GraphQL: API rate limit already exceeded\n' >&2; return 1; }
      printf 'merge:%s\n' "$*" >> "$fixture/gh-calls"
      ;;
    'pr edit')
      [[ "$PR_GRAPHQL_DOWN" != 1 ]] || { printf 'GraphQL: API rate limit already exceeded\n' >&2; return 1; }
      printf 'edit:%s\n' "$*" >> "$fixture/gh-calls"
      [[ "${PR_EDIT_ERROR:-}" != 1 ]] || return 1
      ;;
    'pr list')
      [[ "$PR_GRAPHQL_DOWN" != 1 ]] || { printf 'GraphQL: API rate limit already exceeded\n' >&2; return 1; }
      printf '%s\n' "$PR_CHILDREN"
      ;;
    'repo view')
      [[ "$PR_GRAPHQL_DOWN" != 1 ]] || { printf 'GraphQL: API rate limit already exceeded\n' >&2; return 1; }
      printf '{"defaultBranchRef":{"name":"main"}}\n'
      ;;
    'run list')
      [[ "$PR_GRAPHQL_DOWN" != 1 ]] || { printf 'GraphQL: API rate limit already exceeded\n' >&2; return 1; }
      printf '[{"databaseId":7,"status":"queued"},{"databaseId":8,"status":"completed"}]\n'
      ;;
    'run cancel')
      printf '%s\n' "$3" >> "$fixture/cancelled"
      ;;
    'api '*)
      case "$*" in
        *'-X PATCH'*) printf 'edit-rest:%s\n' "$*" >> "$fixture/gh-calls"; [[ "${PR_EDIT_ERROR:-}" != 1 ]] || return 1; return ;;
        *'-X PUT'*) printf 'merge:rest %s\n' "$*" >> "$fixture/gh-calls"; [[ "${PR_MERGE_409:-0}" != 1 ]] || { printf 'HTTP 409: Head branch was modified\n' >&2; return 1; }; return ;;
        *'-X DELETE'*) printf 'delete-ref:%s\n' "$*" >> "$fixture/gh-calls"; return ;;
      esac
      if [[ "$*" == *' -q .head.sha' ]]; then
        printf '%s\n' "$PR_HEAD"
        return
      fi
      if [[ "$*" == *' --jq .[].filename'* ]]; then
        [[ "$PR_FILES_API_ERROR" == 0 ]] || return 1
        jq -r '.[]' <<<"$PR_FILES"
        return
      fi
      if [[ "$*" == *' -q .[].filename' ]]; then
        printf 'api:%s\n' "$*" >> "$fixture/gh-calls"
        [[ "$PR_FILES_API_ERROR" == 0 ]] || return 1
        jq -r '.[]' <<<"$PR_FILES"
        return
      fi
      local path="${!#}" num
      case "$path" in
        'repos/{owner}/{repo}/contents/.github/workflows/cli-tests.yml?ref='*)
          [[ "$path" == "repos/{owner}/{repo}/contents/.github/workflows/cli-tests.yml?ref=$PR_HEAD" && "$*" == *'-H Accept: application/vnd.github.raw'* && "${PR_CLI_WORKFLOW_ERROR:-0}" == 0 ]] || return 1
          cat "$PR_CLI_WORKFLOW"
          ;;
        'repos/{owner}/{repo}/pulls/17')
          [[ "${PR_META_ERROR:-}" != 1 && "$PR_BODY" != gh-error ]] || return 1
          if [[ "$PR_GRAPHQL_DOWN" == 1 ]]; then
            jq -cn --arg body "$PR_BODY" --arg ref "$PR_HEAD_REF" --arg sha "$(pr_view_head_sha)" '{title:"fixture", body:$body, head:{ref:$ref,sha:$sha}}'
            return
          fi
          printf '%s\n' "$PR_META"
          ;;
        'repos/{owner}/{repo}/pulls/17/commits?per_page=100')
          if [[ -n "${PR_HEAD_DATE:-}" ]]; then
            jq -cn --arg sha "$PR_HEAD" --arg at "$PR_HEAD_DATE" '[{sha:$sha, commit:{message:"fixture head", committer:{date:$at}}}]'
          else
            printf '[]\n'
          fi
          ;;
        'repos/{owner}/{repo}')
          [[ "$PR_REPO_API_ERROR" != 1 ]] || { printf 'fixture repository lookup failed\n' >&2; return 1; }
          printf '{"full_name":"%s","default_branch":"main"}\n' "$PR_REPO_NAME"
          ;;
        'repos/{owner}/{repo}/pulls?state=open&base='*)
          printf '%s\n' "$PR_CHILDREN"
          ;;
        'repos/{owner}/{repo}/commits/'*'/check-runs?per_page=100')
          printf '%s\n' "$*" >> "$check_calls"
          printf '%s\n' "$PR_REST_RUNS"
          ;;
        'repos/{owner}/{repo}/commits/'*'/status')
          printf '%s\n' "$PR_REST_STATUS"
          ;;
        'repos/{owner}/{repo}/pulls/17/files?per_page=100')
          printf '%s\n' "$*" >> "$file_calls"
          [[ "$PR_FILES_API_ERROR" == 0 ]] || return 1
          if [[ "$PR_FILE_STATUSES" != '[]' ]]; then printf '%s\n' "$PR_FILE_STATUSES"; else jq -c '[.[] | {filename: .}]' <<<"$PR_FILES"; fi
          ;;
        'repos/{owner}/{repo}/actions/runs?head_sha='*)
          printf '%s\n' "$*" >> "$workflow_run_calls"
          printf '%s\n' "$PR_REST_ACTIONS"
          ;;
        'repos/{owner}/{repo}/commits/'*'/check-suites?per_page=100')
          printf '%s\n' "$*" >> "$suite_calls"
          printf '%s\n' "$PR_REST_SUITES"
          ;;
        'repos/{owner}/{repo}/commits/'*)
          printf '%s\n' "$path" >> "$commit_message_calls"
          jq -cn --arg message "$PR_HEAD_MESSAGE" '{commit:{message:$message}}'
          ;;
        'repos/{owner}/{repo}/actions/workflows/engine-tests.yml/runs?head_sha='*)
          if [[ -n "${PR_ENGINE_RUNS:-}" ]]; then printf '%s\n' "$PR_ENGINE_RUNS"; else jq -cn --arg sha "$PR_HEAD" '{workflow_runs:[{id:1234,head_sha:$sha,event:"pull_request",path:".github/workflows/engine-tests.yml",pull_requests:[{number:17}],status:"completed",created_at:"2026-11-29T00:00:00Z"}]}'; fi
          ;;
        'repos/{owner}/{repo}/actions/runs/1234/jobs?per_page=100'*)
          if [[ -n "${PR_ENGINE_JOBS:-}" ]]; then printf '%s\n' "$PR_ENGINE_JOBS"; else jq -cn --arg sha "$PR_HEAD" --arg failed "${PR_JOB_FAILURE:-}" '{total_count:9,jobs:([{id:999,run_id:1234,head_sha:$sha,run_attempt:1,name:"select",status:"completed",conclusion:"success"}] + [range(0;8) | {id:(1000 + .),run_id:1234,head_sha:$sha,run_attempt:1,name:"suites (\(.))",status:"completed",conclusion:"success"} | if .name == $failed then .conclusion="failure" else . end])}'; fi
          ;;
        'repos/{owner}/{repo}/actions/runs/'*)
          [[ -n "${PR_ENGINE_RUN_DETAILS:-}" ]] || return 1
          printf '%s\n' "$PR_ENGINE_RUN_DETAILS"
          ;;
        'repos/{owner}/{repo}/pulls?'*)
          [[ "${PR_LIST_ERROR:-}" != 1 ]] || return 1
          printf '%s\n' "$PR_LIST"
          ;;
        'repos/{owner}/{repo}/pulls/'*'/files?per_page=100')
          num="${path#*pulls/}"
          num="${num%%/*}"
          if [[ "$num" == 17 ]]; then
            printf '%s\n' "$PR_FILE_STATUSES"
          else
            jq -c --arg n "$num" '.[$n] // []' <<<"$PR_FILES_BY_PR"
          fi
          ;;
        *)
          printf '%s\n' "$PR_FILE_STATUSES"
          ;;
      esac
      ;;
    *)
      fail "unexpected gh command: $*"
      ;;
  esac
}
set -a
export fixture test_env_root repo file_calls check_calls workflow_run_calls suite_calls $(compgen -v PR_)
export -f gh pr_view_head_sha gh_key_cache_root
PR_FILES='["tools/pin-fail-triage.sh"]'
: > "$fixture/gh-calls"
PR_CI_HEAD="$sha"
assert_refuses "PR CI has not completed all required test checks for $sha" 'missing PR CI receipt'
[[ "$(cat "$fixture/gh-calls")" != *merge:* ]] || fail 'missing PR CI receipt reached merge'
PR_CI_ROLLUP="$(ci_external_rollup)"
: > "$fixture/gh-calls"
PR_HEAD=ffffffffffffffffffffffffffffffffffffffff
assert_refuses "PR head $PR_HEAD does not match requested SHA $sha" 'stale SHA'
[[ "$(cat "$fixture/gh-calls")" == 'view:pr view 17 --json headRefOid' ]] \
  || fail "stale SHA made unexpected gh calls: $(cat "$fixture/gh-calls")"
PR_HEAD="$sha"
: > "$fixture/gh-calls"
GH_REPO=example-maintainer/example-repo merge_pr_gate 17 "$sha" "$repo" >/dev/null
grep -Fxq "merge:pr merge 17 --squash --delete-branch --match-head-commit $PR_HEAD" "$fixture/gh-calls" \
  || fail "same-head green PR CI did not squash merge: $(cat "$fixture/gh-calls")"
# GraphQL refuses the head and `gh pr checks` (shared-account rate limit): the head, the checks and the squash merge all come from REST.
PR_GRAPHQL_DOWN=1
ci_rest_external_green
PR_REST_STATUS='{"statuses":[{"context":"cla","state":"success"}]}'
: > "$fixture/gh-calls"
merge_pr_gate 17 "$sha" "$repo" >"$fixture/rest-gate-output" 2>&1 || fail "green PR did not merge with GraphQL down: $(cat "$fixture/rest-gate-output")"
[[ "$(cat "$fixture/rest-gate-output")" != *'could not'* ]] || fail "a REST read refused with GraphQL down: $(cat "$fixture/rest-gate-output")"
grep -q "^merge:rest .*repos/{owner}/{repo}/pulls/17/merge.*sha=$sha" "$fixture/gh-calls" || fail "REST-only green PR did not squash merge at its head: $(cat "$fixture/gh-calls")"
grep -q '^delete-ref:.*git/refs/heads/parent-branch' "$fixture/gh-calls" || fail "REST merge did not drop the head branch: $(cat "$fixture/gh-calls")"
! grep -q '^merge:pr merge' "$fixture/gh-calls" || fail 'the GraphQL merge was recorded with GraphQL down'
PR_GRAPHQL_DOWN=0
PR_REST_RUNS='{"check_runs":[]}'
PR_REST_STATUS='{"statuses":[]}'
PR_REST_ACTIONS='{"workflow_runs":[]}'
# The head moved to B after the gate checked A: the pinned squash carries A, GitHub answers 409, and the merge is refused without deleting the branch.
PR_GRAPHQL_DOWN=1
PR_MERGE_409=1
PR_REST_RUNS='{"check_runs":[{"name":"unit","check_suite":{"id":11},"status":"completed","conclusion":"success","started_at":"2026-11-12T10:00:00Z"}]}'
PR_REST_ACTIONS='{"workflow_runs":[{"check_suite_id":11,"name":"checks"}]}'
: > "$fixture/gh-calls"
if merge_pr_gate 17 "$sha" "$repo" >"$fixture/moved-output" 2>&1; then fail 'a PR whose head moved after the gate merged'; fi
[[ "$(cat "$fixture/moved-output")" == *'refusing to merge PR #17: head moved after the gate'* ]] || fail "moved head did not refuse with its reason: $(cat "$fixture/moved-output")"
grep -q "^merge:rest .*sha=$sha" "$fixture/gh-calls" || fail "the pinned squash did not carry the gate SHA: $(cat "$fixture/gh-calls")"
! grep -q '^delete-ref:' "$fixture/gh-calls" || fail 'the head ref was deleted after a 409'
PR_MERGE_409=0
PR_GRAPHQL_DOWN=0
PR_REST_RUNS='{"check_runs":[]}'
# The engine gate needs every shard from its workflow: with GraphQL down the workflow name comes from the Actions run that owns each check suite.
PR_GRAPHQL_DOWN=1
PR_REST_RUNS="$(jq -cn '{check_runs: ([range(0;8) | {name: "suites (\(.))", html_url:("https://example.invalid/actions/runs/1234/job/\(1000 + .)"), check_suite: {id: (100 + .)}, status: "completed", conclusion: "success", started_at: "2026-11-12T10:00:00Z"}] + [{name: "cli", check_suite: {id: 99}, status: "completed", conclusion: "success", started_at: "2026-11-12T10:00:00Z"}])}')"
PR_REST_ACTIONS="$(jq -cn '{workflow_runs: ([range(0;8) | {check_suite_id: (100 + .), name: "engine-tests"}] + [{check_suite_id: 99, name: "cli-tests"}])}')"
if ! count="$(merge_pr_ci_green_check_count 17 "$sha" true 2>"$fixture/ci-count-error")"; then
  fail "REST rollup did not count the engine gate (output: $count; stderr: $(cat "$fixture/ci-count-error"))"
fi
[[ "$count" == 9 ]] || fail "REST engine gate counted $count checks, want 9"
PR_REST_RUNS="$(jq -c '.check_runs[3].conclusion = "failure"' <<<"$PR_REST_RUNS")"
if merge_pr_ci_green_check_count 17 "$sha" true >/dev/null 2>&1; then fail 'a failed shard passed the REST engine gate'; fi
PR_GRAPHQL_DOWN=0
PR_REST_RUNS='{"check_runs":[]}'
PR_REST_ACTIONS='{"workflow_runs":[]}'
# GraphQL refuses `gh pr view --json files` for the test receipt: the same paths come from REST pulls/<n>/files, and an empty list still refuses.
PR_FILES_VIEW_DOWN=1
PR_FILES='["docs/notes.md"]'
merge_pr_test_receipt_ok 17 >"$fixture/receipt-rest-output" 2>&1 || fail "REST file list did not pass the receipt check: $(cat "$fixture/receipt-rest-output")"
PR_FILES='[]'
if merge_pr_test_receipt_ok 17 >"$fixture/receipt-rest-output" 2>&1; then fail 'an empty REST file list passed the receipt check'; fi
[[ "$(cat "$fixture/receipt-rest-output")" == *'could not read the PR file list for the CI receipt'* ]] || fail "empty REST file list gave the wrong refusal: $(cat "$fixture/receipt-rest-output")"
PR_FILES_VIEW_DOWN=0
PR_FILES='["tools/quick-land.sh"]'
# Stacked child: deleting the parent's head branch closes open PRs based on it, so the child is retargeted before the merge.
PR_CHILDREN='[{"number":21}]'
PR_CHECKS='[{"name":"suites (0)","bucket":"pass"}]'
: > "$fixture/gh-calls"
merge_pr_checks_and_merge 17 >"$fixture/check-output" 2>&1 || fail "stacked parent did not merge: $(cat "$fixture/check-output")"
[[ "$(cat "$fixture/gh-calls")" == *$'edit:pr edit 21 --base main\nmerge:pr merge 17 --squash --delete-branch --match-head-commit '"$PR_HEAD"$''* ]] \
  || fail "child PR was not retargeted before the squash merge: $(cat "$fixture/gh-calls")"
[[ "$(cat "$fixture/check-output")" == *'retargeted child PR #21 from parent-branch to main'* ]] \
  || fail "retarget was not logged: $(cat "$fixture/check-output")"
PR_EDIT_ERROR=1
: > "$fixture/gh-calls"
if merge_pr_checks_and_merge 17 >"$fixture/check-output" 2>&1; then fail 'a failed child retarget still merged the parent'; fi
[[ "$(cat "$fixture/check-output")" == *'refusing to merge PR #17: could not retarget child PR #21 to main'* ]] \
  || fail "failed retarget did not refuse with a reason: $(cat "$fixture/check-output")"
! grep -q '^merge:' "$fixture/gh-calls" || fail 'a failed child retarget reached merge'
PR_EDIT_ERROR=
PR_CHILDREN='[]'
PR_FILES='["tools/pin-fail-triage.sh"]'
PR_CHECKS='[{"name":"cla","bucket":"fail"},{"name":"unit","bucket":"fail"},{"name":"CI","bucket":"pending"}]'
: > "$fixture/gh-calls"
if ZF_MERGE_OVERRIDE=cla merge_pr_checks_and_merge 17 >"$fixture/check-output" 2>&1; then
  fail 'override for one failed check also allowed an unnamed failed check'
fi
check_output="$(cat "$fixture/check-output")"
[[ "$check_output" == *'failed checks: cla, unit'* && "$check_output" == *'checks without a matching ZF_MERGE_OVERRIDE: unit'* ]] \
  || fail "failed check names or unmatched override were not reported: $check_output"
[[ "${check_output%%ZF_MERGE_OVERRIDE*}" == *'fix: read each failing check'* ]] || fail "failed-checks refusal does not name the corrective action before the override: $check_output"
if grep -q '^merge:' "$fixture/gh-calls"; then
  fail "an unmatched failed check reached merge: $(cat "$fixture/gh-calls")"
fi
PR_CHECKS='[{"name":"cla","bucket":"fail"},{"name":"CI","bucket":"pending"}]'
: > "$fixture/gh-calls"
check_output="$(ZF_MERGE_OVERRIDE=cla merge_pr_checks_and_merge 17 2>&1)" \
  || fail "named failed-check override did not allow the merge: $check_output"
[[ "$check_output" == *'explicit ZF_MERGE_OVERRIDE allows failed checks: cla'* ]] \
  || fail "merge did not print the failed check covered by its override: $check_output"
[[ "$(cat "$fixture/gh-calls")" == $'view:pr view 17 --json headRefOid\nchecks:pr checks 17 --json bucket,name\nview:pr view 17 --json body,headRefOid\nview:pr view 17 --json body,headRefOid\nview:pr view 17 --json body,headRefOid\nview:pr view 17 --json headRefOid,statusCheckRollup\nview:pr view 17 --json body,headRefOid\nview:pr view 17 --json body,headRefOid\nview:pr view 17 --json body,headRefOid\nview:pr view 17 --json body,headRefOid\nmerge:pr merge 17 --squash --delete-branch --match-head-commit '"$PR_HEAD"$'\nview:pr view 17 --json headRefOid' ]] \
  || fail "pending check or named override did not reach squash merge: $(cat "$fixture/gh-calls")"
PR_CHECKS=gh-error
: > "$fixture/gh-calls"
if merge_pr_checks_and_merge 17 >"$fixture/check-output" 2>&1; then
  fail 'a gh pr checks API error reached merge'
fi
check_output="$(cat "$fixture/check-output")"
[[ "$check_output" == *'could not read PR checks as JSON'* ]] \
  || fail "gh pr checks error was not reported: $check_output"
[[ "$check_output" == *'fix: retry'* ]] || fail "default fix missing: $check_output"
[[ "$(cat "$fixture/gh-calls")" == $'view:pr view 17 --json headRefOid\nchecks:pr checks 17 --json bucket,name\nview:pr view 17 --json headRefOid' ]] \
  || fail "gh pr checks error made unexpected gh calls: $(cat "$fixture/gh-calls")"
! grep -q '^merge:' "$fixture/gh-calls" || fail 'gh pr checks error reached merge'
PR_REST_RUNS='{"check_runs":[]}'
PR_REST_STATUS='{"statuses":[]}'
PR_REST_ACTIONS='{"workflow_runs":[]}'
PR_REST_SUITES='{"check_suites":[]}'
printf '1\n' > "$fixture/no-checks-left"
: > "$check_calls"
: > "$suite_calls"
if ZF_CHECKS_WAIT_SECS=0 merge_pr_checks_and_merge 17 >"$fixture/check-output" 2>&1; then fail 'an empty check-run head with no Actions runs reached merge'; fi
check_output="$(cat "$fixture/check-output")"
[[ "$check_output" == *'could not read PR checks as JSON'* && "$check_output" == *'refuse:merge-pr:transient' ]] \
  || fail "an empty check-run head without runs changed today's refusal: $check_output"
! grep -q '^merge:' "$fixture/gh-calls" || fail 'an empty check-run head reached merge'
PR_REST_ACTIONS="$(jq -cn --arg sha "$PR_HEAD" '{workflow_runs:[{id:7,head_sha:$sha,status:"queued"}]}')"
printf '1\n' > "$fixture/no-checks-left"
: > "$check_calls"
: > "$workflow_run_calls"
: > "$suite_calls"
if ZF_CHECKS_WAIT_SECS=0 merge_pr_checks_and_merge 17 >"$fixture/check-output" 2>&1; then fail 'a queued Actions run without check-runs reached merge'; fi
check_output="$(cat "$fixture/check-output")"
[[ "$check_output" == *"pending checks: Actions run for $PR_HEAD has not reported check-runs"* \
  && "$check_output" == *'refuse:merge-pr:pending' \
  && "$check_output" == *'fix: wait for PR CI to report checks on this head, then rerun tools/merge-pr.sh <pr>'* \
  && "$check_output" != *'skip marker'* \
  && "$check_output" != *'could not read PR checks as JSON'* ]] \
  || fail "a queued Actions run without check-runs did not return pending: $check_output"
grep -Fq "actions/runs?head_sha=$PR_HEAD&per_page=100" "$workflow_run_calls" \
  || fail "the queued check-run head did not read Actions runs for $PR_HEAD"
[[ ! -s "$suite_calls" ]] || fail 'a queued Actions run did not short-circuit the check-suite fallback'
! grep -q '^merge:' "$fixture/gh-calls" || fail 'a queued Actions run without check-runs reached merge'
for marker in '[skip ci]' '[ci skip]' '[no ci]' '[skip actions]' '[actions skip]' 'skip-checks: true'; do
  if [[ "$marker" == 'skip-checks: true' ]]; then
    PR_HEAD_MESSAGE=$'chore: fixture\n\nskip-checks: true'
  else
    PR_HEAD_MESSAGE="chore: fixture quotes $marker"
  fi
  PR_REST_ACTIONS="$(jq -cn --arg sha "$PR_HEAD" '{workflow_runs:[{id:7,head_sha:$sha,status:"queued"}]}')"
  printf '1\n' > "$fixture/no-checks-left"
  : > "$check_calls"
  : > "$workflow_run_calls"
  : > "$suite_calls"
  : > "$commit_message_calls"
  if ZF_CHECKS_WAIT_SECS=0 merge_pr_checks_and_merge 17 >"$fixture/check-output" 2>&1; then
    fail "a head commit with $marker and no check-runs reached merge"
  fi
  check_output="$(cat "$fixture/check-output")"
  [[ "$check_output" == *"head commit $PR_HEAD contains GitHub skip marker $marker"* \
    && "$check_output" == *'fix: push a new commit whose message has no GitHub skip marker, then rerun tools/merge-pr.sh <pr>'* \
    && "$check_output" == *'refuse:merge-pr:pending'* ]] \
    || fail "a head commit with $marker did not name the marker and corrective action: $check_output"
  grep -Fxq "repos/{owner}/{repo}/commits/$PR_HEAD" "$commit_message_calls" \
    || fail "the $marker refusal did not read the pinned head commit message"
  ! grep -q '^merge:' "$fixture/gh-calls" || fail "a head commit with $marker reached merge"
done
PR_HEAD_MESSAGE=''
PR_REST_ACTIONS='{"workflow_runs":[]}'
PR_REST_SUITES="$(jq -cn --arg sha "$PR_HEAD" '{check_suites:[{head_sha:$sha,status:"in_progress"}]}')"
printf '1\n' > "$fixture/no-checks-left"
: > "$check_calls"
: > "$workflow_run_calls"
: > "$suite_calls"
if ZF_CHECKS_WAIT_SECS=0 merge_pr_checks_and_merge 17 >"$fixture/check-output" 2>&1; then fail 'an in-progress check suite without check-runs reached merge'; fi
check_output="$(cat "$fixture/check-output")"
[[ "$check_output" == *"pending checks: Actions run for $PR_HEAD has not reported check-runs"* \
  && "$check_output" == *'refuse:merge-pr:pending' ]] \
  || fail "an in-progress check suite without check-runs did not return pending: $check_output"
grep -Fq "commits/$PR_HEAD/check-suites?per_page=100" "$suite_calls" \
  || fail "the missing-run-list case did not read check suites for $PR_HEAD"
! grep -q '^merge:' "$fixture/gh-calls" || fail 'an in-progress check suite without check-runs reached merge'
PR_REPO_API_ERROR=1
if merge_pr_checks_and_merge 17 >"$fixture/check-output" 2>&1; then fail 'an unreadable merge repository reached check processing'; fi
check_output="$(cat "$fixture/check-output")"
[[ "$check_output" == *'command: gh api "repos/{owner}/{repo}"'* \
  && "$check_output" == *'stderr: fixture repository lookup failed'* \
  && "$check_output" == *'refuse:merge-pr:transient' ]] \
  || fail "repository lookup refusal omitted its command or stderr: $check_output"
PR_REPO_API_ERROR=0
PR_REST_ACTIONS='{"workflow_runs":[]}'
PR_REST_SUITES='{"check_suites":[]}'
# Checks that register late: "no checks reported" twice, then JSON, must proceed to merge.
sleep() { printf 'sleep:%s\n' "$1" >> "$fixture/sleep-calls"; }
PR_CHECKS='[]'
printf '2\n' > "$fixture/no-checks-left"
: > "$fixture/sleep-calls"
: > "$fixture/gh-calls"
merge_pr_checks_and_merge 17 >"$fixture/check-output" 2>&1 || fail "late checks refused: $(cat "$fixture/check-output")"
[[ "$(cat "$fixture/gh-calls")" == *merge:* ]] || fail 'late checks did not reach merge'
[[ "$(grep -c '^checks:' "$fixture/gh-calls")" == 3 ]] || fail "late checks were not retried twice: $(cat "$fixture/gh-calls")"
[[ "$(cat "$fixture/sleep-calls")" == $'sleep:10\nsleep:10' ]] || fail "retry gap was not 10 s: $(cat "$fixture/sleep-calls")"
# Checks that never register: the bound (here 30 s) ends the retries and the merge is refused.
printf '999\n' > "$fixture/no-checks-left"
: > "$fixture/sleep-calls"
: > "$fixture/gh-calls"
if ZF_CHECKS_WAIT_SECS=30 merge_pr_checks_and_merge 17 >"$fixture/check-output" 2>&1; then
  fail 'checks that never registered reached merge'
fi
[[ "$(cat "$fixture/check-output")" == *'could not read PR checks as JSON'* ]] || fail "unregistered checks gave the wrong refusal: $(cat "$fixture/check-output")"
[[ "$(grep -c '^checks:' "$fixture/gh-calls")" == 4 && "$(grep -c '^sleep' "$fixture/sleep-calls")" == 3 ]] \
  || fail "bound was not 30 s of retries: checks=$(cat "$fixture/gh-calls") sleeps=$(cat "$fixture/sleep-calls")"
unset -f sleep
rm -f "$fixture/no-checks-left"
# Prior-art gate: body needs "## prior-art" with a URL or "no external prior art: <reason>".
PR_CHECKS='[]'
expect_prior_art_refusal() {
  local label="$1" expected="$2"
  : > "$fixture/gh-calls"
  if merge_pr_checks_and_merge 17 >"$fixture/check-output" 2>&1; then
    fail "$label reached merge"
  fi
  [[ "$(cat "$fixture/check-output")" == *"$expected"* ]] || fail "$label wrong refusal: $(cat "$fixture/check-output")"
  [[ "$(cat "$fixture/gh-calls")" != *merge:* ]] || fail "$label reached the merge call"
}
expect_prior_art_merge() {
  local label="$1"
  : > "$fixture/gh-calls"
  merge_pr_checks_and_merge 17 >"$fixture/check-output" 2>&1 || fail "$label refused: $(cat "$fixture/check-output")"
  [[ "$(cat "$fixture/gh-calls")" == *merge:* ]] || fail "$label did not merge"
}
PR_HEAD_DATE=2020-01-01T00:00:00Z expect_prior_art_refusal 'stale PR head' 'over 24 hours old'
PR_BODY=$'## summary\nfoo https://example.com/not-in-section\n'
expect_prior_art_refusal 'missing section' 'has no "## prior-art" section'
PR_BODY=$'## prior-art\nI thought hard about it.\n\n## notes\nhttps://example.com/elsewhere\n'
expect_prior_art_refusal 'section without a source' 'needs a source URL'
PR_BODY=$'## prior-art\nno external prior art:\n'
expect_prior_art_refusal 'empty no-prior-art reason' 'needs a source URL'
PR_BODY=gh-error
expect_prior_art_refusal 'unreadable body' 'could not read the PR body and file list as JSON'
PR_BODY=$'## Prior-Art\nSee https://example.com/practice\n## notes\n'
expect_prior_art_merge 'URL in section'
PR_BODY=$'## prior-art\nno external prior art: internal gate wiring only\n'
expect_prior_art_merge 'no-prior-art line'
PR_BODY='no section at all'
PR_FILES='["engine/a.test.sh","engine/tests/fixture.json"]'
expect_prior_art_merge 'test-only PR'
PR_FILES='["engine/a.test.sh","engine/a.sh"]'
expect_prior_art_refusal 'mixed test and source PR' 'has no "## prior-art" section'
PR_FILES='[]'
expect_prior_art_refusal 'empty file list' 'has no "## prior-art" section'
PR_FILES='["tools/quick-land.sh"]'
PR_CHECKS='[{"name":"suites (0)","bucket":"pass"}]'
[[ "$(sort -u "$fixture/cancelled")" == 7 ]] || fail "merged PR's unfinished run was not the one cancelled"
# A red ratchet refuses only the PR that grew the file (#214 reddened main this way).
(
  merge_pr_root() { printf '%s\n' "$repo"; }
  PR_HEAD="$sha"
  PR_BODY=$'## prior-art\nno external prior art: internal gate wiring only\n'
  mkdir -p "$repo/tools"
  printf "echo 'REFUSAL found=\"tools/quick-land.sh grew to 900 lines, baseline 800\" alternative=\"split the file or update its baseline deliberately\" documented_in=docs/enforced-rules.md'; exit 1\n" > "$repo/tools/size-ratchet.sh"
  expect_prior_art_refusal 'PR over its size baseline' 'REFUSAL found='
  PR_FILES='["other.sh"]' expect_prior_art_merge 'main over baseline, PR not'
  PR_FILES='["tools/size-baseline.txt"]' expect_prior_art_merge 'PR edits the baseline file only'
  PR_FILES='["quick-land.sh"]' expect_prior_art_merge 'PR file is a substring of the failing path'
)
rm -f "$repo/tools/size-ratchet.sh" # the fake ratchet must not reach later merges
ZF_MERGE_OVERRIDE=prior-art expect_prior_art_merge 'prior-art override'
[[ "$(cat "$fixture/check-output")" == *'skips the prior-art check for PR #17'* ]] || fail 'override was not logged'
# Test bootstrap: a PR suite without the test-env line is refused before the receipt check, and the refusal names it.
mkdir -p "$repo/engine" "$fixture/head/engine"
cp "$MODEL_POLICY_TEST_REPO/engine/test-bootstrap-check.sh" "$repo/engine/"
printf '#!/usr/bin/env bash\nset -euo pipefail\necho ok\n' > "$fixture/head/engine/x.test.sh"
printf '#!/usr/bin/env bash\nset -euo pipefail\nsource "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"\necho ok\n' > "$fixture/head/engine/y.test.sh"
PR_BODY=$'## prior-art\nno external prior art: test fixture\n'
PR_FILES='["engine/x.test.sh"]'
: > "$fixture/gh-calls"
if merge_pr_checks_and_merge 17 >"$fixture/check-output" 2>&1; then
  fail 'suite without the bootstrap reached merge'
fi
[[ "$(cat "$fixture/check-output")" == *'engine/x.test.sh'*'test-env.sh'* ]] || fail "bootstrap refusal wrong: $(cat "$fixture/check-output")"
[[ "$(cat "$fixture/gh-calls")" != *merge:* ]] || fail 'suite without the bootstrap reached the merge call'
PR_FILES='["engine/y.test.sh"]'
merge_pr_bootstrap_ok 17 >"$fixture/check-output" 2>&1 || fail "suite with the bootstrap refused: $(cat "$fixture/check-output")"
trap_repo="$fixture/trap-repo"
mkdir -p "$trap_repo/engine" "$trap_repo/tools" "$trap_repo/engine/mac-autopilot/scheduler.d"
git init -q -b main "$trap_repo"
git -C "$trap_repo" config user.name 'Exit Trap Fixture'
git -C "$trap_repo" config user.email exit-trap-fixture@example.invalid
cp "$MODEL_POLICY_TEST_REPO/engine/test-exit-trap-check.sh" "$trap_repo/engine/"
cp "$MODEL_POLICY_TEST_REPO/engine/test-bootstrap-check.sh" "$trap_repo/engine/"
cp "$MODEL_POLICY_TEST_REPO/tools/comment-ratchet.mjs" "$trap_repo/tools/"
cp "$MODEL_POLICY_TEST_REPO/tools/source-comments.mjs" "$trap_repo/tools/"
cp "$MODEL_POLICY_TEST_REPO/engine/source-comments.mjs" "$trap_repo/engine/"
{
  printf '%s\n' '#!/usr/bin/env bash' 'set -euo pipefail'
  printf '%s\n' 'source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"'
  printf 'trap %s EXIT\n' "'rm -f x'"
  printf '%s\n' 'echo stable'
} > "$trap_repo/engine/z.test.sh"
printf '%s\n' engine/z.test.sh > "$trap_repo/engine/mac-autopilot/scheduler.d/exit-trap-baseline.txt"
git -C "$trap_repo" add engine/z.test.sh
git -C "$trap_repo" commit -qm 'legacy EXIT trap fixture'
trap_base_sha="$(git -C "$trap_repo" rev-parse HEAD)"
git -C "$trap_repo" update-ref refs/remotes/origin/main "$trap_base_sha"
printf '%s\n' '# comment-only fixture' >> "$trap_repo/engine/z.test.sh"
git -C "$trap_repo" add engine/z.test.sh
git -C "$trap_repo" commit -qm 'comment-only change'
trap_comment_sha="$(git -C "$trap_repo" rev-parse HEAD)"
PR_FIXTURE_HEAD_SHA="$trap_comment_sha"
TRAP_FIXTURE_REPO="$trap_repo"
mkdir -p "$fixture/head/engine"
git -C "$trap_repo" show "$trap_comment_sha:engine/z.test.sh" > "$fixture/head/engine/z.test.sh"
PR_FILES='["engine/z.test.sh"]'
merge_pr_bootstrap_ok 17 >"$fixture/check-output" 2>&1 || fail "comment-only legacy trap was refused: $(cat "$fixture/check-output")"
snapshot="$fixture/push-snapshot/$trap_comment_sha/engine/z.test.sh"
mkdir -p "$(dirname -- "$snapshot")"
cp "$fixture/head/engine/z.test.sh" "$snapshot"
out="$(cd "$trap_repo" && bash engine/test-exit-trap-check.sh "$snapshot" 2>&1)"
[[ -z "$out" ]] || fail "comment-only legacy trap failed the pre-push check: $out"
out="$(cd "$trap_repo" && bash engine/test-exit-trap-check.sh "$snapshot" 2>&1)"
[[ -n "$out" ]] || fail 'comment-only legacy trap was reported as a fixed baseline entry'
sed -i 's/stable/changed/' "$trap_repo/engine/z.test.sh"
git -C "$trap_repo" add engine/z.test.sh
git -C "$trap_repo" commit -qm 'executable change'
trap_exec_sha="$(git -C "$trap_repo" rev-parse HEAD)"
PR_FIXTURE_HEAD_SHA="$trap_exec_sha"
git -C "$trap_repo" show "$trap_exec_sha:engine/z.test.sh" > "$fixture/head/engine/z.test.sh"
if merge_pr_bootstrap_ok 17 >"$fixture/check-output" 2>&1; then
  fail 'executable change with a legacy EXIT trap passed the bootstrap check'
fi
[[ "$(cat "$fixture/check-output")" == *'$test_env_root'*'engine/z.test.sh'* ]] || fail "trap refusal wrong: $(cat "$fixture/check-output")"
snapshot="$fixture/push-snapshot/$trap_exec_sha/engine/z.test.sh"
mkdir -p "$(dirname -- "$snapshot")"
cp "$fixture/head/engine/z.test.sh" "$snapshot"
out="$(cd "$trap_repo" && bash engine/test-exit-trap-check.sh "$snapshot" 2>&1)"
[[ -n "$out" ]] || fail 'executable change with a legacy EXIT trap passed the pre-push check'
unset PR_FIXTURE_HEAD_SHA TRAP_FIXTURE_REPO
PR_FILES='["tools/quick-land.sh"]'
receipt_dir="$repo/.git/zf-test-receipts"
rsha=deadbeefdeadbeefdeadbeefdeadbeefdeadbeef
expect_receipt_refusal() {
  local label="$1" expected="$2"
  : > "$fixture/gh-calls"
  if merge_pr_checks_and_merge 17 >"$fixture/check-output" 2>&1; then
    fail "$label reached merge"
  fi
  [[ "$(cat "$fixture/check-output")" == *"$expected"* ]] || fail "$label wrong refusal: $(cat "$fixture/check-output")"
  [[ "$(cat "$fixture/gh-calls")" != *merge:* ]] || fail "$label reached the merge call"
}
expect_receipt_merge() {
  local label="$1"
  : > "$fixture/gh-calls"
  merge_pr_checks_and_merge 17 >"$fixture/check-output" 2>&1 || fail "$label refused: $(cat "$fixture/check-output")"
  [[ "$(cat "$fixture/gh-calls")" == *merge:* ]] || fail "$label did not merge"
}
PR_CHECKS='[]'
PR_BODY=$'## prior-art\nno external prior art: test fixture\n'
PR_FILES='["tools/quick-land.sh"]'
PR_HEAD="$rsha"
PR_CI_HEAD="$rsha"
rm -rf "$receipt_dir"
PR_CI_ROLLUP="$(ci_rollup)"
ZF_ENGINE_REPO="$engine_repo_identity"
PR_REPO_NAME="$engine_repo_identity"
PR_FILES='["engine/check-gh-flags.sh"]'
PR_DIFF=$'diff --git a/engine/check-gh-flags.sh b/engine/check-gh-flags.sh\nindex 1111111..2222222 100644\n--- a/engine/check-gh-flags.sh\n+++ b/engine/check-gh-flags.sh\n@@ -1 +1 @@\n-# old note\n+# updated note'
PR_CI_ROLLUP='[{"__typename":"CheckRun","name":"select","workflowName":"engine-tests","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-11-27T17:29:10Z"},{"__typename":"CheckRun","name":"guard","workflowName":"public-text","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-11-27T17:29:10Z"}]'
PR_ENGINE_JOBS="$(jq -cn --arg sha "$PR_HEAD" '{total_count:2,jobs:[{id:999,run_id:1234,head_sha:$sha,run_attempt:1,name:"select",status:"completed",conclusion:"success"},{id:1000,run_id:1234,head_sha:$sha,run_attempt:1,name:"suites (0)",status:"in_progress",conclusion:null}]}')"
PR_CHECKS='[{"name":"suites (0)","bucket":"pending"}]'
expect_receipt_refusal 'engine gate PR with pending suite row' 'engine PR waits for PR CI:'
[[ "$(tail -n 1 "$fixture/check-output")" == 'refuse:merge-pr:pending' ]] \
  || fail "engine gate pending row was not retryable: $(cat "$fixture/check-output")"
ZF_MERGE_OVERRIDE=gate-ci expect_receipt_refusal 'engine gate override cannot bypass a pending suite row' 'engine PR waits for PR CI:'
PR_CHECKS='[{"name":"cla","bucket":"pass"}]'
PR_CI_ROLLUP='[{"__typename":"CheckRun","name":"select","workflowName":"engine-tests","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-11-27T17:29:10Z"},{"__typename":"CheckRun","name":"guard","workflowName":"public-text","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-11-27T17:29:10Z"}]'
PR_ENGINE_JOBS="$(jq -cn --arg sha "$PR_HEAD" '{total_count:2,jobs:[{id:999,run_id:1234,head_sha:$sha,run_attempt:1,name:"select",status:"completed",conclusion:"success"},{id:1000,run_id:1234,head_sha:$sha,run_attempt:1,name:"suites (0)",status:"completed",conclusion:"success"}]}')"
expect_receipt_refusal 'engine gate PR with a missing selected suite row' 'engine PR waits for PR CI: missing required checks: suites (0)'
[[ "$(tail -n 1 "$fixture/check-output")" == 'refuse:merge-pr:pending' ]] \
  || fail "engine gate missing suite rows were not retryable: $(cat "$fixture/check-output")"
PR_FILES='["safe/check-gh-flags.sh"]'
PR_FILE_STATUSES='[{"filename":"safe/check-gh-flags.sh","previous_filename":"engine/check-gh-flags.sh"}]'
PR_DIFF=$'diff --git a/engine/check-gh-flags.sh b/safe/check-gh-flags.sh\nrename from engine/check-gh-flags.sh\nrename to safe/check-gh-flags.sh\nindex 1111111..2222222 100644\n--- a/engine/check-gh-flags.sh\n+++ b/safe/check-gh-flags.sh\n@@ -1 +1 @@\n-# old note\n+# updated note'
expect_receipt_refusal 'engine path renamed away still requires its selected suite row' 'pending checks: missing PR CI rows: suites (0)'
[[ "$(tail -n 1 "$fixture/check-output")" == 'refuse:merge-pr:pending' ]] \
  || fail "renamed engine path missing row was not retryable: $(cat "$fixture/check-output")"
PR_FILE_STATUSES='[]'
unset PR_DIFF PR_ENGINE_JOBS
PR_FILES='["tools/merge-pr.sh"]'
PR_CI_ROLLUP="$(ci_rollup)"
PR_CHECKS='[{"name":"suites (0)","bucket":"cancel"}]'
expect_receipt_refusal 'engine gate PR with a cancelled suite row' 'cancelled PR CI checks: suites (0)'
[[ "$(cat "$fixture/check-output")" == *'fix: read the cancelled check details, rerun the cancelled workflow on this head, then rerun tools/merge-pr.sh <pr>'* ]] \
  || fail "engine gate cancellation did not direct the worker: $(cat "$fixture/check-output")"
PR_CHECKS='[{"name":"suites (0)","bucket":"fail"}]'
expect_receipt_refusal 'engine gate PR with a failed suite row' 'failed checks: suites (0)'
[[ "$(cat "$fixture/check-output")" == *'fix the cause, push, then wait for PR CI on the new head'* ]] \
  || fail "engine gate failure did not direct the worker: $(cat "$fixture/check-output")"
PR_CI_ROLLUP="$(ci_rollup | jq -c 'map(if .name == "suites (0)" then .conclusion="FAILURE" else . end)')"
PR_JOB_FAILURE='suites (0)' ZF_MERGE_OVERRIDE='suites (0)' expect_receipt_refusal 'engine-tests failure cannot be overridden by check name' 'failed checks: suites (0)'
[[ "$(cat "$fixture/check-output")" == *'repair failed checks or rerun cancelled workflows'* ]] \
  || fail "engine-tests override refusal did not direct the worker: $(cat "$fixture/check-output")"
PR_CI_ROLLUP="$(ci_rollup)"
PR_CHECKS="$(ci_rollup | jq -c 'map({name,bucket:"pass"})')"
expect_receipt_merge 'engine gate PR with every selected row passed'
PR_FILES='["engine/check-gh-flags.sh"]'
PR_DIFF=$'diff --git a/engine/check-gh-flags.sh b/engine/check-gh-flags.sh\nindex 1111111..2222222 100644\n--- a/engine/check-gh-flags.sh\n+++ b/engine/check-gh-flags.sh\n@@ -1 +1 @@\n-# old note\n+# updated note'
PR_ENGINE_RUNS="$(jq -cn --arg sha "$PR_HEAD" '{workflow_runs:[{id:1234,head_sha:$sha,event:"pull_request",path:".github/workflows/engine-tests.yml",pull_requests:[{number:17}],status:"in_progress",created_at:"2026-11-27T17:29:11Z"}]}')"
PR_CI_ROLLUP="$(jq -cn '[{__typename:"CheckRun",name:"select",workflowName:"engine-tests",status:"COMPLETED",conclusion:"SUCCESS",startedAt:"2026-11-27T17:29:11Z"},{__typename:"CheckRun",name:"guard",workflowName:"public-text",status:"COMPLETED",conclusion:"SUCCESS",startedAt:"2026-11-27T17:29:11Z"}]')"
PR_CHECKS='[{"name":"select","bucket":"pass"},{"name":"guard","bucket":"pass"}]'
expect_receipt_refusal '#1633 same-second engine-tests run' 'engine PR waits for PR CI: pending checks: engine-tests run'
[[ "$(tail -n 1 "$fixture/check-output")" == 'refuse:merge-pr:pending' ]] \
  || fail "same-second engine-tests run was not parked: $(cat "$fixture/check-output")"
unset PR_DIFF PR_ENGINE_RUNS PR_ENGINE_JOBS
PR_FILES='["tools/merge-pr.sh"]'
PR_CI_ROLLUP="$(ci_rollup)"
PR_CHECKS='[{"name":"unit","bucket":"fail"}]'
: > "$fixture/gh-calls"
if merge_pr_checks_and_merge 17 >"$fixture/check-output" 2>&1; then
  fail 'Zenoforge merge let an unmatched failed check through'
fi
[[ "$(cat "$fixture/check-output")" == *'failed checks: unit'* && "$(cat "$fixture/check-output")" == *'checks without a matching ZF_MERGE_OVERRIDE: unit'* ]] \
  || fail "Zenoforge unmatched failed check was not refused: $(cat "$fixture/check-output")"
[[ "$(cat "$fixture/gh-calls")" != *merge:* ]] || fail 'Zenoforge PR with an unmatched failed check reached merge'
check_output="$(ZF_MERGE_OVERRIDE=unit merge_pr_checks_and_merge 17 2>&1)" \
  || fail "exact failed-check override did not allow the Zenoforge merge: $check_output"
[[ "$check_output" == *'explicit ZF_MERGE_OVERRIDE allows failed checks: unit'* ]] \
  || fail "Zenoforge failed-check override was not reported: $check_output"
[[ "$(cat "$fixture/gh-calls")" == *merge:* ]] || fail 'Zenoforge PR with an exact failed-check override did not merge'
PR_BODY=''
PR_CHECKS='[]'
: >"$fixture/gh-calls"
if merge_pr_checks_and_merge 17 >"$fixture/check-output" 2>&1; then
  fail 'Zenoforge PR without prior-art reached merge'
fi
[[ "$(cat "$fixture/check-output")" == *'PR body has no "## prior-art" section'* ]] \
  || fail "Zenoforge missing prior-art was not refused: $(cat "$fixture/check-output")"
[[ "$(cat "$fixture/gh-calls")" != *merge:* ]] || fail 'Zenoforge PR without prior-art reached merge'
merge_pr_scheduler_prelude() { echo scheduler >> "$fixture/local-test-calls"; return 1; }
merge_pr_static_scans() { echo scans >> "$fixture/local-test-calls"; return 1; }
merge_pr_review_family() { echo review-family >> "$fixture/local-test-calls"; return 1; }
: > "$fixture/local-test-calls"
: > "$fixture/gh-calls"
PR_BODY=$'## prior-art\nno external prior art: test fixture\n'
PR_FILES='["engine/mac-autopilot/scheduler.d/x.sh","engine/mac-autopilot/scheduler.d/dispatch-queue.sh"]'
AGENT_HOME="$fixture/no-target" merge_pr_checks_and_merge 17 >"$fixture/check-output" 2>&1 \
  || fail "Zenoforge merge refused a PR with scheduler files: $(cat "$fixture/check-output")"
[[ "$(cat "$fixture/check-output")" != *'could not read the target'* ]] || fail 'Zenoforge merge consulted a target checkout'
[[ ! -s "$fixture/local-test-calls" ]] || fail "Zenoforge merge ran a local test check: $(cat "$fixture/local-test-calls")"
[[ "$(cat "$fixture/check-output")" == *"receipt: ci-green 10 checks at ${rsha:0:12}"* ]] \
  || fail "Zenoforge PR CI was not used as the receipt: $(cat "$fixture/check-output")"
grep -q '^merge:' "$fixture/gh-calls" || fail 'Zenoforge PR with scheduler files did not merge'
PR_REPO_NAME=example-maintainer/example-repo
PR_CI_ROLLUP="$(ci_external_rollup)"
: > "$fixture/local-test-calls"
: > "$fixture/gh-calls"
if merge_pr_checks_and_merge 17 >"$fixture/check-output" 2>&1; then
  fail 'another repository merged past a local test check'
fi
[[ "$(cat "$fixture/local-test-calls")" == scheduler ]] || fail "another repository did not run the local checks: $(cat "$fixture/local-test-calls")"
[[ "$(cat "$fixture/check-output")" == *'refusing to merge PR #17: scheduler.test.sh prelude failed rc=1'* ]] \
  || fail "other-repository refusal lost the prelude reason: $(cat "$fixture/check-output")"
! grep -q '^merge:' "$fixture/gh-calls" || fail 'another repository merged past a failing local check'
rm -f "$receipt_dir/$rsha"
merge_pr_scheduler_prelude() { merge_pr_with_tree "$1" merge_pr_prelude_in; }
merge_pr_static_scans() { return 0; }
merge_pr_review_family() { return 0; }
ZF_ENGINE_REPO="$engine_repo_identity"
PR_REPO_NAME="$engine_repo_identity"
PR_BODY=$'## prior-art\nno external prior art: test fixture\n'
PR_CHECKS='[]'
PR_FILES='["tools/quick-land.sh"]'
PR_CI_ROLLUP='[]'
expect_receipt_refusal 'missing PR CI test checks' 'pending checks: missing PR CI rows: suites (0)'
ci_rollup_with_times() {
  ci_rollup | jq -c 'map(. + {startedAt:"2026-11-10T09:55:10Z",completedAt:"2026-11-10T10:14:00Z"})'
}
ci_set() {
  PR_CI_ROLLUP="$(jq -c --arg name "$1" --arg status "$2" --arg conclusion "$3" '
    map(if .name == $name then .status=$status
      | (if $conclusion == "" then del(.conclusion) else .conclusion=$conclusion end)
      else . end)' <<<"$PR_CI_ROLLUP")"
}
ci_set_workflow() {
  PR_CI_ROLLUP="$(jq -c --arg name "$1" --arg workflow "$2" '
    map(if .name == $name then .workflowName=$workflow else . end)' <<<"$PR_CI_ROLLUP")"
}
PR_CI_ROLLUP="$(ci_rollup)"
expect_receipt_merge 'all-green CI checks at the head'
[[ "$(cat "$fixture/check-output")" == *"receipt: ci-green 10 checks at ${rsha:0:12}"* ]] \
  || fail "Zenoforge green CI receipt path was not logged: $(cat "$fixture/check-output")"
PR_CI_ROLLUP="$(ci_rollup_with_times | jq -c '. + [
  {__typename:"CheckRun",name:"suites (0)",workflowName:"engine-tests",detailsUrl:"https://example.invalid/actions/runs/1234/job/1000",status:"COMPLETED",conclusion:"FAILURE",startedAt:"2026-11-10T09:55:13Z",completedAt:"2026-11-10T10:08:17Z"},
  {__typename:"CheckRun",name:"suites (0)",workflowName:"engine-tests",detailsUrl:"https://example.invalid/actions/runs/1234/job/1000",status:"COMPLETED",conclusion:"SUCCESS",startedAt:"2026-11-10T10:24:56Z",completedAt:"2026-11-10T10:40:50Z"}
]')"
expect_receipt_merge 'stale same-name failure followed by success'
PR_CI_ROLLUP="$(ci_rollup_with_times | jq -c '. + [
  {__typename:"CheckRun",name:"suites (0)",workflowName:"engine-tests",detailsUrl:"https://example.invalid/actions/runs/1234/job/1000",status:"COMPLETED",conclusion:"SUCCESS",startedAt:"2026-11-10T09:55:13Z",completedAt:"2026-11-10T10:08:17Z"},
  {__typename:"CheckRun",name:"suites (0)",workflowName:"engine-tests",detailsUrl:"https://example.invalid/actions/runs/1234/job/1000",status:"COMPLETED",conclusion:"CANCELLED",startedAt:"2026-11-10T10:24:56Z",completedAt:"2026-11-10T10:40:50Z"}
]')"
expect_receipt_refusal 'newest cancelled same-name run' 'failed checks: suites (0)'
PR_FILES='["tools/merge-pr.sh"]'
PR_CI_ROLLUP="$(ci_rollup)"
ci_set_workflow cli engine-tests
expect_receipt_refusal 'cli check from engine-tests workflow' 'pending checks: missing PR CI rows: cli'
PR_CI_ROLLUP="$(ci_rollup)"
ci_set_workflow 'suites (0)' cli-tests
expect_receipt_refusal 'suite check from cli-tests workflow' 'pending checks: missing PR CI rows: suites (0)'
PR_CI_ROLLUP="$(ci_rollup)"
ci_set cla COMPLETED FAILURE
expect_receipt_refusal 'failed non-required check' 'failed checks: cla'
PR_CI_ROLLUP="$(ci_rollup)"
ci_set 'suites (3)' COMPLETED SKIPPED
expect_receipt_refusal 'skipped required suite' 'failed checks: suites (3)'
PR_CI_ROLLUP="$(ci_rollup)"
ci_set cli COMPLETED SKIPPED
expect_receipt_refusal 'skipped required cli' 'failed checks: cli'
(ci_set cli COMPLETED FAILURE; ZF_MERGE_OVERRIDE=cli expect_receipt_refusal 'cli-tests failure cannot be overridden by check name' 'failed checks: cli')
PR_CI_ROLLUP="$(ci_rollup)"
ci_set 'suites (3)' COMPLETED FAILURE
rm -f "$receipt_dir/$rsha"
expect_receipt_refusal 'failed CI suite' 'failed checks: suites (3)'
PR_CI_ROLLUP="$(ci_rollup)"
ci_set 'suites (3)' COMPLETED FAILURE
PR_JOB_FAILURE='suites (3)' PR_CHECKS='[{"name":"suites (3)","bucket":"fail"}]'
: > "$fixture/gh-calls"
if check_output="$(ZF_MERGE_OVERRIDE='suites (3)' merge_pr_checks_and_merge 17 2>&1)"; then
  fail "a failed engine suite named in ZF_MERGE_OVERRIDE merged: $check_output"
fi
[[ "$check_output" == *'refusing to merge PR #17: failed checks: suites (3)'* ]] \
  || fail "a failed engine suite named in ZF_MERGE_OVERRIDE did not refuse at the receipt: $check_output"
! grep -q '^merge:' "$fixture/gh-calls" || fail 'an overridden failed engine suite reached merge'
ci_set 'suites (5)' COMPLETED FAILURE
: > "$fixture/gh-calls"
if check_output="$(ZF_MERGE_OVERRIDE='suites (3)' merge_pr_checks_and_merge 17 2>&1)"; then
  fail 'an override for one failed suite let another failed suite through the receipt'
fi
[[ "$check_output" == *'refusing to merge PR #17: failed checks: suites (5)'* ]] \
  || fail "another failed suite did not refuse at the receipt: $check_output"
! grep -q '^merge:' "$fixture/gh-calls" || fail 'another failed suite reached merge'
PR_CI_ROLLUP="$(ci_rollup | jq -c 'map(select(.name != "suites (5)"))')"
ci_set 'suites (3)' COMPLETED FAILURE
: > "$fixture/gh-calls"
if check_output="$(ZF_MERGE_OVERRIDE='suites (3)' merge_pr_checks_and_merge 17 2>&1)"; then
  fail 'an override for one failed suite let a missing suite through the receipt'
fi
[[ "$check_output" == *'refusing to merge PR #17: pending checks: missing PR CI rows: suites (5)'* ]] \
  || fail "a missing suite did not refuse at the receipt: $check_output"
! grep -q '^merge:' "$fixture/gh-calls" || fail 'a missing suite reached merge'
PR_CHECKS='[]' PR_JOB_FAILURE=''
PR_CI_ROLLUP="$(ci_rollup)"
ci_set 'suites (3)' IN_PROGRESS ''
expect_receipt_refusal 'pending CI suite' 'pending checks: suites (3)'
PR_CI_HEAD=ffffffffffffffffffffffffffffffffffffffff
PR_CI_ROLLUP="$(ci_rollup)"
expect_receipt_refusal 'rollup for another head' "could not read PR CI checks for $rsha"
PR_CI_HEAD="$rsha"
PR_CI_ROLLUP="$(ci_rollup | jq -c 'map(if .name == "cli" then {__typename:"StatusContext",context:"cli",state:"SUCCESS"} else . end)')"
expect_receipt_refusal 'StatusContext cannot satisfy cli' 'pending checks: missing PR CI rows: cli'
PR_CI_ROLLUP="$(ci_rollup | jq -c 'map(if .name == "cli" then del(.workflowName) else . end)')"
expect_receipt_refusal 'required CheckRun without workflow' 'pending checks: missing PR CI rows: cli'
PR_CI_ROLLUP="$(ci_rollup | jq -c 'map(select(.name != "cli"))')"
expect_receipt_refusal 'missing cli' 'pending checks: missing PR CI rows: cli'
PR_FILES='["tools/pin-fail-triage.sh"]'
PR_ENGINE_JOBS="$(jq -cn --arg sha "$PR_HEAD" '{total_count:4,jobs:([{id:999,run_id:1234,head_sha:$sha,run_attempt:1,name:"select",status:"completed",conclusion:"success"}] + [range(0;3) | {id:(1000 + .),run_id:1234,head_sha:$sha,run_attempt:1,name:"suites (\(.))",status:"completed",conclusion:"success"}])}')"
PR_CI_ROLLUP="$(ci_rollup | jq -c '[.[] | select(.name == "cla" or .name == "suites (0)" or .name == "suites (1)" or .name == "suites (2)")]')"
expect_receipt_merge 'selected suites 0-2 without a CLI gate file'
selected_jobs="$PR_ENGINE_JOBS"
selected_rollup="$PR_CI_ROLLUP"
sed '/^    paths:$/a\      - tools/new-gate.sh' "$PR_CLI_WORKFLOW" > "$fixture/head-cli-added.yml"
PR_CLI_WORKFLOW="$fixture/head-cli-added.yml" PR_FILES='["tools/new-gate.sh"]' expect_receipt_refusal 'head workflow adds a gate path without cli' 'pending checks: missing PR CI rows: cli'
PR_CLI_WORKFLOW="$fixture/head-cli-added.yml" PR_FILES='["tools/new-gate.sh"]' PR_CI_ROLLUP="$(jq -c '. + [{__typename:"CheckRun",name:"cli",workflowName:"cli-tests",status:"COMPLETED",conclusion:"SUCCESS"}]' <<<"$selected_rollup")" expect_receipt_merge 'head workflow adds a gate path with cli'
sed '/^      - tools\/merge-pr.sh$/d' "$PR_CLI_WORKFLOW" > "$fixture/head-cli-removed.yml"
PR_CLI_WORKFLOW="$fixture/head-cli-removed.yml" PR_FILES='["tools/merge-pr.sh"]' expect_receipt_refusal 'helper workflow retains a removed gate path' 'pending checks: missing PR CI rows: cli'
PR_CLI_WORKFLOW_ERROR=1 PR_FILES='["tools/merge-pr.sh"]' expect_receipt_refusal 'head workflow read fails' "could not read cli-tests pull_request paths at ${PR_HEAD:0:12}"
printf 'invalid workflow\n' > "$fixture/head-cli-invalid.yml"
PR_CLI_WORKFLOW="$fixture/head-cli-invalid.yml" PR_FILES='["tools/merge-pr.sh"]' expect_receipt_refusal 'head workflow cannot be parsed' "could not read cli-tests pull_request paths at ${PR_HEAD:0:12}"
PR_ENGINE_RUNS="$(jq -cn --arg sha "$PR_HEAD" '{workflow_runs:[{id:1234,head_sha:$sha,event:"pull_request",path:".github/workflows/engine-tests.yml",pull_requests:[],status:"completed"}]}')" expect_receipt_merge 'exact-head fork run without a PR association'
PR_ENGINE_JOBS="$(jq -c '{total_count,jobs:(.jobs[:2])}, {total_count,jobs:(.jobs[2:])}' <<<"$selected_jobs")" expect_receipt_merge 'selected suites across paginated job results'
retry_jobs="$(jq -c '.total_count=5 | .jobs += [(.jobs[] | select(.name == "suites (1)") | .id=2001 | .run_attempt=2)]' <<<"$selected_jobs")"
retry_rollup="$(jq -c 'map(if .name == "suites (1)" then .detailsUrl="https://example.invalid/actions/runs/1234/job/2001" else . end)' <<<"$selected_rollup")"
PR_ENGINE_JOBS="$retry_jobs" PR_CI_ROLLUP="$retry_rollup" expect_receipt_merge 'partial rerun preserves the original suite selection'
PR_ENGINE_JOBS="$retry_jobs" PR_CI_ROLLUP="$(jq -c 'map(select(.name != "suites (2)"))' <<<"$retry_rollup")" expect_receipt_refusal 'partial rerun still requires other selected suites' 'pending checks: missing PR CI rows: suites (2)'
retry_selection="$(jq -c '.total_count=6 | .jobs += [(.jobs[] | select(.name == "select") | .id=1999 | .run_attempt=2), (.jobs[] | select(.name == "suites (1)") | .id=2001 | .run_attempt=2)]' <<<"$selected_jobs")"
PR_ENGINE_JOBS="$retry_selection" PR_CI_ROLLUP="$(jq -c 'map(select(.name == "cla" or .name == "suites (1)"))' <<<"$retry_rollup")" expect_receipt_merge 'a new selection replaces the older matrix'
PR_ENGINE_JOBS="$(jq -c --arg sha "$PR_HEAD" '.total_count=5 | .jobs += [{id:1003,run_id:1234,head_sha:$sha,run_attempt:1,name:"suites (3)",status:"completed",conclusion:"success"}]' <<<"$selected_jobs")" expect_receipt_refusal 'selected suite missing from rollup' 'pending checks: missing PR CI rows: suites (3)'
PR_CI_ROLLUP="$(jq -c 'map(if .name == "suites (1)" then .detailsUrl="https://example.invalid/actions/runs/99/job/9999" else . end)' <<<"$selected_rollup")" expect_receipt_refusal 'same-named check from another run' 'pending checks: missing PR CI rows: suites (1)'
PR_ENGINE_JOBS="$(jq -c '.jobs |= map(if .name == "suites (1)" then .conclusion="failure" else . end)' <<<"$selected_jobs")" expect_receipt_refusal 'failed selected job with a green rollup' 'failed checks: suites (1)'
PR_ENGINE_JOBS="$(jq -c '.jobs |= map(if .name == "suites (1)" then .status="in_progress" | .conclusion=null else . end)' <<<"$selected_jobs")" expect_receipt_refusal 'pending selected job with a green rollup' 'pending checks: suites (1)'
PR_FILES='["tools/merge-pr.sh"]' expect_receipt_refusal 'gate file without cli' 'pending checks: missing PR CI rows: cli'
PR_FILES='["tools/merge-pr.sh"]' PR_CI_ROLLUP="$(jq -c 'map(if .name == "suites (0)" then .status="IN_PROGRESS" | del(.conclusion) else . end)' <<<"$selected_rollup")" expect_receipt_refusal 'missing cli and pending suite' 'pending checks: missing PR CI rows: cli; pending checks: suites (0)'
PR_FILES='["engine/eval/nested/file.sh"]' expect_receipt_refusal 'workflow glob without cli' 'pending checks: missing PR CI rows: cli'
PR_FILES='["safe/new.sh"]' PR_FILE_STATUSES='[{"filename":"safe/new.sh","previous_filename":"tools/merge-pr.sh"}]' expect_receipt_refusal 'renamed gate file without cli' 'pending checks: missing PR CI rows: cli'
PR_ENGINE_RUNS='{"workflow_runs":[]}'
PR_REST_RUNS='{"check_runs":[{"details_url":"https://example.invalid/actions/runs/1234/job/1000"}]}'
PR_ENGINE_RUN_DETAILS="$(jq -cn --arg sha "$PR_HEAD" '{id:1234,head_sha:$sha,event:"pull_request",path:".github/workflows/engine-tests.yml",pull_requests:[{number:17}],status:"completed"}')"
expect_receipt_merge 'check-runs finds the completed engine-tests run'
PR_REST_RUNS='{"check_runs":[]}'
PR_ENGINE_RUN_DETAILS=''
expect_receipt_refusal 'no engine-tests run at the head' 'pending checks: engine-tests run not started'
PR_FILES='["engine/update-branch-reuse.mjs"]'
PR_ENGINE_RUNS="$(jq -cn --arg sha "$PR_HEAD" '{workflow_runs:[{id:1234,head_sha:$sha,event:"pull_request",path:".github/workflows/engine-tests.yml",pull_requests:[{number:17}],status:"completed",conclusion:"success"}]}')"
PR_ENGINE_JOBS="$(jq -cn --arg sha "$PR_HEAD" '{total_count:4,jobs:[{id:999,run_id:1234,head_sha:$sha,run_attempt:1,name:"select",status:"completed",conclusion:"success",steps:[{name:"Set up job",status:"completed",conclusion:"success"},{name:"Run actions/checkout@v4",status:"completed",conclusion:"success"},{name:"Run actions/setup-node@v4",status:"completed",conclusion:"success"},{name:"Check ADR number collisions",status:"completed",conclusion:"success"},{name:"Run full_suite=false",status:"completed",conclusion:"success"},{name:"Confirm update-branch reuse marker",status:"completed",conclusion:"success"},{name:"Run actions/upload-artifact@v4",status:"completed",conclusion:"success"},{name:"Post Run actions/setup-node@v4",status:"completed",conclusion:"success"},{name:"Post Run actions/checkout@v4",status:"completed",conclusion:"success"},{name:"Complete job",status:"completed",conclusion:"success"}]},{id:1000,run_id:1234,head_sha:$sha,run_attempt:1,name:"suites",status:"completed",conclusion:"skipped",steps:[]},{id:1001,run_id:1234,head_sha:$sha,run_attempt:1,name:"tighten-ratchet-baselines",status:"completed",conclusion:"skipped",steps:[]},{id:1002,run_id:1234,head_sha:$sha,run_attempt:1,name:"tighten-ratchet-baselines",status:"completed",conclusion:"skipped",steps:[]}]}')"
PR_CI_ROLLUP='[{"__typename":"CheckRun","name":"cla","workflowName":"CLA","status":"COMPLETED","conclusion":"SUCCESS"},{"__typename":"CheckRun","name":"select","workflowName":"engine-tests","status":"COMPLETED","conclusion":"SUCCESS"},{"__typename":"CheckRun","name":"suites","workflowName":"engine-tests","status":"COMPLETED","conclusion":"SKIPPED"},{"__typename":"CheckRun","name":"tighten-ratchet-baselines","workflowName":"engine-tests","status":"COMPLETED","conclusion":"SKIPPED"},{"__typename":"CheckRun","name":"tighten-ratchet-baselines","workflowName":"engine-tests","status":"COMPLETED","conclusion":"SKIPPED"}]'
merge_pr_update_branch_reuse() {
  [[ ${PR_UPDATE_BRANCH_REUSE_RESULT:-} == success ]] || return 1
  printf '%s\n' '{"previousHead":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","mainSha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","prRunId":101,"mainRunId":202}'
}
PR_UPDATE_BRANCH_REUSE_RESULT=success
merge_pr_test_receipt_ok 17 true "$PR_HEAD" >"$fixture/check-output" 2>&1 \
  || fail "pure update-branch head did not reuse prior green suites without a full suite: $(cat "$fixture/check-output")"
[[ "$(cat "$fixture/check-output")" == *'receipt: update-branch reused PR aaaaaaaaaaaa and main bbbbbbbbbbbb'* ]] \
  || fail "update-branch reuse was not reported: $(cat "$fixture/check-output")"
if ! count="$(merge_pr_ci_green_check_count 17 "$PR_HEAD" true 2>"$fixture/check-output")"; then
  fail "strict receipt rejected the real-shape reuse run: $(cat "$fixture/check-output")"
fi
[[ "$count" == 5 ]] || fail "strict reuse receipt counted $count current checks, want 5"
reuse_rollup=$PR_CI_ROLLUP
PR_CI_ROLLUP="$(jq -c '. + [{__typename:"CheckRun",name:"suites (3)",workflowName:"engine-tests",status:"COMPLETED",conclusion:"SKIPPED"}]' <<<"$PR_CI_ROLLUP")"
if merge_pr_ci_green_check_count 17 "$PR_HEAD" true >"$fixture/check-output" 2>&1; then
  fail 'strict reuse receipt accepted an unrelated skipped suite'
fi
[[ "$(cat "$fixture/check-output")" == *'failed checks: suites (3)'* ]] \
  || fail "strict reuse receipt did not reject an unrelated skipped suite: $(cat "$fixture/check-output")"
PR_CI_ROLLUP=$reuse_rollup
PR_ENGINE_JOBS="$(jq -c '(.jobs[0].steps | map(if .name == "Confirm update-branch reuse marker" then .conclusion="failure" | .status="completed" else . end)) as $steps | .jobs[0].steps=$steps' <<<"$PR_ENGINE_JOBS")"
expect_receipt_refusal 'reuse run without a successful marker' 'could not read engine-tests suite selection'
PR_ENGINE_JOBS="$(jq -c '(.jobs[0].steps | map(if .name == "Confirm update-branch reuse marker" then .conclusion="success" else . end)) as $steps | .jobs[0].steps=$steps' <<<"$PR_ENGINE_JOBS")"
PR_ENGINE_JOBS="$(jq -c '.jobs[0].steps |= map(if .name == "Confirm update-branch reuse marker" then .name = "Confirm empty selection marker" else . end)' <<<"$PR_ENGINE_JOBS")"
if ! count="$(merge_pr_ci_green_check_count 17 "$PR_HEAD" true 2>"$fixture/check-output")"; then
  fail "strict receipt rejected a confirmed empty selection: $(cat "$fixture/check-output")"
fi
PR_ENGINE_JOBS="$(jq -c '.jobs[0].steps |= map(select(.name != "Confirm empty selection marker"))' <<<"$PR_ENGINE_JOBS")"
expect_receipt_refusal 'skipped suites without an empty-selection marker' 'could not read engine-tests suite selection'
PR_ENGINE_JOBS="$(jq -c '.jobs[0].steps += [{name:"Confirm update-branch reuse marker",status:"completed",conclusion:"success"}]' <<<"$PR_ENGINE_JOBS")"
PR_FILES='["engine/update-branch-reuse.mjs","engine/extra.txt"]'
PR_UPDATE_BRANCH_REUSE_RESULT=none
expect_receipt_refusal 'extra file change without CI' 'pending checks: engine-tests run not started'
if merge_pr_ci_green_check_count 17 "$PR_HEAD" true >"$fixture/check-output" 2>&1; then
  fail 'strict receipt accepted an update-branch head with an extra file change'
fi
[[ "$(cat "$fixture/check-output")" == *'pending checks: engine-tests run not started'* ]] \
  || fail "strict receipt did not require CI for the extra file change: $(cat "$fixture/check-output")"
PR_FILES='["tools/pin-fail-triage.sh"]'
unset PR_ENGINE_RUNS
pending_run="$(jq -cn --arg sha "$PR_HEAD" '{workflow_runs:[{id:1234,head_sha:$sha,event:"pull_request",path:".github/workflows/engine-tests.yml",pull_requests:[{number:17}],status:"in_progress"}]}')"
PR_ENGINE_RUNS="$pending_run" expect_receipt_refusal 'unfinished engine-tests run' 'pending checks: engine-tests run'
PR_ENGINE_RUNS="$(jq -c '.workflow_runs[0].status="completed" | .workflow_runs[0].pull_requests[0].number=18' <<<"$pending_run")" expect_receipt_refusal 'another PR run at the same head' 'pending checks: engine-tests run not started'
PR_ENGINE_RUNS="$(jq -c '.workflow_runs[0] |= del(.id)' <<<"$pending_run")" expect_receipt_refusal 'unreadable engine-tests run' 'could not read engine-tests runs'
PR_ENGINE_JOBS='{"total_count":0,"jobs":[]}' expect_receipt_refusal 'empty suite selection' 'could not read engine-tests suite selection'
PR_ENGINE_JOBS="$(jq -c '.total_count=5' <<<"$selected_jobs")" expect_receipt_refusal 'incomplete job pages' 'could not read engine-tests suite selection'
unset PR_ENGINE_JOBS
for conclusion in CANCELLED TIMED_OUT ACTION_REQUIRED; do
  PR_CI_ROLLUP="$(ci_rollup)"
  ci_set 'suites (3)' COMPLETED "$conclusion"
  expect_receipt_refusal "suite $conclusion" 'failed checks: suites (3)'
done
PR_CI_ROLLUP="$(ci_rollup | jq -c 'map(if .name == "cla" then .conclusion="SKIPPED" else . end) + [{__typename:"CheckRun",name:"optional",workflowName:"other.yml",status:"COMPLETED",conclusion:"NEUTRAL"}]')"
expect_receipt_merge 'non-required skipped and neutral checks'
PR_CI_ROLLUP="$(ci_rollup)"
PR_CI_VIEW_ERROR=1
expect_receipt_refusal 'gh pr view fails' 'pending checks: missing PR CI rows: suites (0)'
PR_CI_VIEW_ERROR=0
PR_CI_VIEW_OUTPUT='not JSON'
expect_receipt_refusal 'non-JSON gh output' "could not read PR CI checks for $rsha"
PR_CI_VIEW_OUTPUT=''
PR_CI_ROLLUP=null
expect_receipt_refusal 'null rollup' "could not read PR CI checks for $rsha"
PR_CI_ROLLUP="$(ci_rollup)"
PR_FILES='[".github/workflows/engine-tests.yml"]'
expect_receipt_merge 'workflow-editing PR with green CI'
PR_FILES='[".github/workflows/clean-host-install.yml"]'
PR_ENGINE_RUNS='{"workflow_runs":[]}'
PR_CI_ROLLUP='[
  {"__typename":"CheckRun","name":"cla","workflowName":"CLA","status":"COMPLETED","conclusion":"SUCCESS"},
  {"__typename":"CheckRun","name":"guard","workflowName":"guard","status":"COMPLETED","conclusion":"SUCCESS"},
  {"__typename":"CheckRun","name":"clean-host-install","workflowName":"clean-host-install","status":"COMPLETED","conclusion":"SUCCESS"}
]'
if ! merge_pr_ci_green_check_count 17 "$PR_HEAD" true >/dev/null 2>"$fixture/check-output"; then
  fail "workflow-only clean-host PR without engine-tests was refused: $(cat "$fixture/check-output")"
fi
PR_FILES='[".github/workflows/engine-tests.yml"]'
if merge_pr_ci_green_check_count 17 "$PR_HEAD" true >"$fixture/check-output" 2>&1; then
  fail 'engine-tests workflow PR passed without an engine-tests run'
fi
[[ "$(cat "$fixture/check-output")" == *'pending checks: engine-tests run not started'* ]] \
  || fail "engine-tests workflow PR lost its required-run refusal: $(cat "$fixture/check-output")"
unset PR_ENGINE_RUNS
PR_CI_ROLLUP="$(ci_rollup)"
for path in tools/run-engine-tests.sh .zenoforge/ci.json; do
  PR_FILES="$(jq -cn --arg path "$path" '[$path]')"
  expect_receipt_merge "CI suite-selection file $path with green CI"
done
PR_FILES="$(jq -cn '[range(0;119) | "safe/file-\(.).txt"] + [".github/workflows/x.yml"] + [range(120;150) | "safe/file-\(.).txt"]')"
expect_receipt_merge 'workflow file past the first 100 entries with green CI'
PR_FILES='["tools/quick-land.sh"]'
PR_FILES_API_ERROR=1
if merge_pr_test_receipt_ok 17 >"$fixture/check-output" 2>&1; then fail 'paginated PR file read failure passed the receipt check'; fi
[[ "$(cat "$fixture/check-output")" == *'could not read the PR file list for the CI receipt'* ]] \
  || fail "PR file read failure has the wrong refusal: $(cat "$fixture/check-output")"
PR_FILES_API_ERROR=0
PR_FILES='["tools/quick-land.sh"]'
PR_REPO_NAME=example-maintainer/example-repo
red_result="$repo/.git/zenoforge-merge-pr/$rsha.json"
mkdir -p "$(dirname "$red_result")"
jq -n --arg sha "$rsha" '{sha:$sha,green:false,cli_exit_code:1,engine_shards:[]}' >"$red_result"
PR_CI_ROLLUP="$(ci_external_rollup)"
mkdir -p "$receipt_dir"
printf '1\tbash engine/example.test.sh\n' >"$receipt_dir/$rsha"
if ! merge_pr_test_receipt_ok 17 >"$fixture/check-output" 2>&1; then fail "green PR CI did not satisfy the receipt despite local red evidence: $(cat "$fixture/check-output")"; fi
[[ "$(cat "$fixture/check-output")" == *"receipt: ci-green 2 checks at ${rsha:0:12}"* ]] || fail 'green external PR CI was not used as the receipt'
[[ "$(cat "$fixture/gh-calls")" == *statusCheckRollup* ]] || fail 'CI was not consulted despite local red evidence'
rm -f "$red_result"
jq -n --arg sha "$rsha" '{sha:$sha,green:true,cli_exit_code:0,engine_shards:[range(0;7) as $shard | {shard:$shard,exit_code:0}]}' >"$red_result"
if ! merge_pr_test_receipt_ok 17 >"$fixture/check-output" 2>&1; then fail 'green PR CI did not replace an incomplete local result'; fi
printf '{\n' >"$red_result"
if ! merge_pr_test_receipt_ok 17 >"$fixture/check-output" 2>&1; then fail 'green PR CI did not replace a malformed local result'; fi
rm -f "$red_result"
rm -f "$receipt_dir/$rsha"
printf '1\tbash engine/x.test.sh\nnot-a-receipt-line\n' >"$receipt_dir/$rsha"
if ! merge_pr_test_receipt_ok 17 >"$fixture/check-output" 2>&1; then fail 'green PR CI did not replace a malformed local receipt'; fi
[[ "$(cat "$fixture/check-output")" == *"receipt: ci-green 2 checks at ${rsha:0:12}"* ]] || fail 'merge gate consulted a malformed local receipt'
rm -f "$receipt_dir/$rsha"
PR_FILES='["docs/notes.md","README.md"]'
expect_receipt_merge 'Markdown-only PR with no receipt'
PR_FILES='["tools/quick-land.sh"]'
PR_HEAD="$sha"
PR_CI_HEAD="$sha"
# tools/test-receipt.sh writes <rc><TAB><command> under the current HEAD and exits with the command's code.
if (cd "$repo" && bash "$MODEL_POLICY_TEST_REPO/tools/test-receipt.sh" true); then :; else fail 'test-receipt.sh exited non-zero for a passing command'; fi
if (cd "$repo" && bash "$MODEL_POLICY_TEST_REPO/tools/test-receipt.sh" false); then fail 'test-receipt.sh exited 0 for a failing command'; fi
[[ "$(cat "$receipt_dir/$sha")" == $'0\ttrue\n1\tfalse' ]] || fail "test-receipt.sh wrote: $(cat "$receipt_dir/$sha" 2>/dev/null)"
# Any engine shell change runs the static scans; a red scan refuses, other changes skip them.
merge_pr_static_scans() { echo called >> "$fixture/scan-calls"; echo 'not ok - banned shape'; return 1; }
: > "$fixture/scan-calls"
PR_CHECKS='[]' PR_FILES='["tools/quick-land.sh"]' PR_BODY=$'## prior-art\nno external prior art: test fixture'
merge_pr_static_scans_ok 17 || fail 'a PR with no engine shell was refused by the static scans'
[[ ! -s "$fixture/scan-calls" ]] || fail 'a PR with no engine shell ran the static scans'
PR_FILES='["engine/lib.d/model-units.sh"]'
if merge_pr_static_scans_ok 17 >"$fixture/check-output" 2>&1; then fail 'a red static scan did not refuse the merge'; fi
[[ "$(cat "$fixture/check-output")" == *'static scan failed: not ok - banned shape'* ]] || fail "scan refusal lost its reason: $(cat "$fixture/check-output")"
# #659 reached main through a Python file: a text scan covers more than shell.
PR_FILES='["engine/mac-autopilot/worker_cost.py"]'
if merge_pr_static_scans_ok 17 >"$fixture/check-output" 2>&1; then fail 'a Python engine change skipped the static scans'; fi
PR_FILES='["engine/lib.d/model-units.sh"]'
PR_BODY=gh-error
if merge_pr_static_scans_ok 17 >"$fixture/check-output" 2>&1; then fail 'an unreadable PR skipped the static scans'; fi
PR_BODY=$'## prior-art\nno external prior art: test fixture'
scan_tree="$fixture/static-scans"
mkdir -p "$scan_tree/engine"
cp "$MODEL_POLICY_TEST_REPO/engine/"{test-env.sh,model-policy.default.json,source-extract-ratchet.test.sh,codex-plugins-off-lint.test.sh} "$scan_tree/engine/"
printf '0\tengine/source-extract-ratchet.test.sh\n0\tengine/codex-plugins-off-lint.test.sh\n' > "$scan_tree/engine/source-extract-baseline.txt"
for scan in jq-arg-safety jq-regex-safety scheduler-gh-timeout-safety zcode-launch-set; do printf '#!/usr/bin/env bash\nexit 0\n' > "$scan_tree/engine/$scan.test.sh"; done
printf '%s%s%s%s\n' 'sed -n ' "'" '/^hidden() {/,/^}/p' "' engine/suite.sh" > "$scan_tree/engine/new.test.sh"
git -C "$scan_tree" init -q -b main
git -C "$scan_tree" add engine
merge_pr_static_scans() { merge_pr_static_scans_in "$scan_tree"; }
PR_FILES='["engine/new.test.sh"]'
if merge_pr_static_scans_ok 17 >"$fixture/check-output" 2>&1; then fail 'a source-extract line passed the static scans'; fi
[[ "$(cat "$fixture/check-output")" == *'static scan failed: source-extract-ratchet: REFUSAL found="engine/new.test.sh has 1 source-extract lines, baseline 0"'*'alternative="'*'documented_in=docs/enforced-rules.md'* ]] \
  || fail "source-extract refusal lost its scan name: $(cat "$fixture/check-output")"
merge_pr_static_scans() { return 0; }
# A dispatch-queue change runs review-family.test.sh; a red run refuses, other files skip it.
merge_pr_review_family() { echo called >> "$fixture/review-family-calls"; echo 'not ok - dispatch line'; return 1; }
: > "$fixture/review-family-calls"
PR_CHECKS='[]' PR_FILES='["tools/quick-land.sh"]' PR_BODY=$'## prior-art\nno external prior art: test fixture'
merge_pr_review_family_ok 17 || fail 'a non-dispatch PR was refused by review-family'
[[ ! -s "$fixture/review-family-calls" ]] || fail 'a non-dispatch PR ran review-family'
PR_FILES='["engine/mac-autopilot/scheduler.d/dispatch-queue.sh"]'
if merge_pr_review_family_ok 17 >"$fixture/check-output" 2>&1; then fail 'a red review-family did not refuse a dispatch-queue PR'; fi
[[ "$(cat "$fixture/check-output")" == *'review-family.test.sh failed: not ok - dispatch line'* ]] || fail "review-family refusal lost its reason: $(cat "$fixture/check-output")"
merge_pr_review_family() { return 0; }
# Missing checkouts refuse both the size gate and the scheduler prelude.
(
  mkdir -p "$fixture/no-git"
  cd "$fixture/no-git"
  merge_pr_root() { git rev-parse --show-toplevel 2>/dev/null; }
  failures=0
  if merge_pr_size_ok 17 >"$fixture/no-git-size" 2>&1; then
    printf 'merge-pr-helper.test.sh: size gate passed without a checkout\n' >&2
    failures=$((failures + 1))
  elif [[ "$(cat "$fixture/no-git-size")" != *'refusing to merge PR #17: no git checkout: cannot run size-ratchet'* ]]; then
    printf 'merge-pr-helper.test.sh: size gate lost its no-checkout refusal: %s\n' "$(cat "$fixture/no-git-size")" >&2
    failures=$((failures + 1))
  fi
  PR_FILES='["engine/mac-autopilot/scheduler.d/models.sh"]'
  PR_CI_ROLLUP='[]'
  if merge_pr_scheduler_prelude_ok 17 >"$fixture/no-git-tree" 2>&1; then
    printf 'merge-pr-helper.test.sh: tree gate passed without a checkout\n' >&2
    failures=$((failures + 1))
  elif [[ "$(cat "$fixture/no-git-tree")" != *'refusing to merge PR #17: scheduler.test.sh prelude failed rc=1: no git checkout: cannot run merge_pr_prelude_in on the PR head'* ]]; then
    printf 'merge-pr-helper.test.sh: tree gate lost its no-checkout refusal: %s\n' "$(cat "$fixture/no-git-tree")" >&2
    failures=$((failures + 1))
  fi
  (( failures == 0 ))
) || fail 'a gate passed or lost its refusal without a git checkout'
# A scheduler change runs the scheduler.test.sh prelude; all-green checks at the head skip it.
PRELUDE_RC=1
PRELUDE_OUT='not ok - stale grep'
merge_pr_scheduler_prelude() { echo called >> "$fixture/prelude-calls"; printf '%s\n' "$PRELUDE_OUT"; return "$PRELUDE_RC"; }
: > "$fixture/prelude-calls"
PR_CHECKS='[]' PR_FILES='["tools/quick-land.sh"]' PR_BODY=$'## prior-art\nno external prior art: test fixture'
merge_pr_scheduler_prelude_ok 17 || fail 'a non-scheduler PR was refused by the prelude check'
[[ ! -s "$fixture/prelude-calls" ]] || fail 'a non-scheduler PR ran the prelude'
PR_BODY=gh-error
if merge_pr_scheduler_prelude_ok 17 >"$fixture/check-output" 2>&1; then fail 'an unreadable PR skipped the prelude check'; fi
[[ "$(cat "$fixture/check-output")" == *'could not read PR files'* ]] || fail "unreadable PR refusal lost its reason: $(cat "$fixture/check-output")"
PR_BODY=$'## prior-art\nno external prior art: test fixture'
PR_FILES='["engine/mac-autopilot/scheduler.d/models.sh"]'
PRELUDE_RC=0
PRELUDE_OUT='prelude passed'
PR_CI_ROLLUP="$(ci_rollup)"
: > "$fixture/gh-calls"
if ! merge_pr_checks_and_merge 17 >"$fixture/check-output" 2>&1; then fail "green checks at the head did not proceed to merge: $(cat "$fixture/check-output")"; fi
[[ ! -s "$fixture/prelude-calls" ]] || fail 'all-green head checks still ran the prelude'
[[ "$(cat "$fixture/check-output")" == *"prelude: ci-green 10 checks at ${sha:0:12}"* ]] || fail "green prelude skip was not logged: $(cat "$fixture/check-output")"
grep -q '^merge:' "$fixture/gh-calls" || fail 'all-green head checks did not merge'
# Any failed PR check keeps the local prelude in the merge path.
PR_CI_ROLLUP="$(ci_rollup)"
ci_set 'suites (3)' COMPLETED FAILURE
: > "$fixture/prelude-calls"
merge_pr_scheduler_prelude_ok 17 || fail 'a failed PR check stopped the local prelude'
[[ -s "$fixture/prelude-calls" ]] || fail 'a failed PR check skipped the local prelude'
# A skipped check is green for receipts but does not satisfy the prelude's SUCCESS contract.
PR_CI_ROLLUP="$(ci_rollup)"
ci_set 'suites (3)' COMPLETED SKIPPED
: > "$fixture/prelude-calls"
merge_pr_scheduler_prelude_ok 17 || fail 'a skipped PR check stopped the local prelude'
[[ -s "$fixture/prelude-calls" ]] || fail 'a skipped PR check incorrectly skipped the prelude'
for path in .github/workflows/engine-tests.yml tools/run-engine-tests.sh .zenoforge/ci.json; do
  PR_FILES="$(jq -cn --arg path "$path" '["engine/mac-autopilot/scheduler.d/models.sh",$path]')"
  PR_CI_ROLLUP="$(ci_rollup)"
  : > "$fixture/prelude-calls"
  merge_pr_scheduler_prelude_ok 17 || fail "green CI did not skip the prelude for a PR touching $path"
  [[ ! -s "$fixture/prelude-calls" ]] || fail "CI suite-selection file $path ran the prelude despite green CI"
done
(
  source "$MODEL_POLICY_TEST_REPO/tools/merge-pr.sh"
  merge_pr_root() { printf '%s\n' "$repo"; }
  timeout() { return 124; }
  PR_CI_ROLLUP='[]'
  PR_FILES='["engine/mac-autopilot/scheduler.d/models.sh"]'
  git -C "$repo" remote add origin "$repo"
  git -C "$repo" update-ref refs/pull/17/head "$sha"
  if merge_pr_scheduler_prelude_ok 17 >"$fixture/check-output" 2>&1; then fail 'a timed-out prelude did not refuse the merge'; fi
  [[ "$(cat "$fixture/check-output")" == *'scheduler.test.sh prelude failed rc=124 (timeout 900s):'* ]] || fail "prelude refusal lost its rc or timeout: $(cat "$fixture/check-output")"
  git -C "$repo" remote remove origin
)
# A gate file waits for its suites; other files keep merging on pending checks.
PR_CHECKS='[{"name":"cla","bucket":"pass"},{"name":"suites (0)","bucket":"pending"}]' PR_FILES='["tools/merge-pr.sh"]'
: > "$fixture/gh-calls"
if merge_pr_checks_and_merge 17 >"$fixture/check-output" 2>&1; then fail 'a gate file merged with pending suites'; fi
[[ "$(cat "$fixture/check-output")" == *'gate file tools/merge-pr.sh waits for PR CI: suites (0)'* ]] || fail "gate refusal lost its reason: $(cat "$fixture/check-output")"
PR_CHECKS='[{"name":"cla","bucket":"pass"}]'
if merge_pr_gate_ci_ok 17 "$PR_CHECKS" >"$fixture/check-output" 2>&1; then fail 'a gate file merged before its suites started'; fi
PR_CHECKS='[{"name":"suites (0)","bucket":"cancel"}]'
if merge_pr_gate_ci_ok 17 "$PR_CHECKS" >"$fixture/check-output" 2>&1; then fail 'a gate file merged on cancelled suites'; fi
PR_CHECKS='[{"name":"suites (0)","bucket":"pass"}]'
merge_pr_gate_ci_ok 17 "$PR_CHECKS" || fail 'a gate file with green suites was refused'
PR_CHECKS='[{"name":"suites (0)","bucket":"skipping"}]'
merge_pr_gate_ci_ok 17 "$PR_CHECKS" || fail 'an empty focused selection (skipped suites) was refused'
PR_CHECKS='[{"name":"suites (0)","bucket":"pending"}]' PR_FILES='["tools/pin-fail-triage.sh"]'
merge_pr_gate_ci_ok 17 "$PR_CHECKS" || fail 'a non-gate file waited for pending suites'
for preserved in engine/land-direct-main.sh engine/land-direct-main-policy.sh engine/mac-autopilot/scheduler.d/engine-batch-land.sh \
  tools/merge-pr-pin-dry.sh tools/zf-pin-dry.sh tools/quick-land.sh \
  engine/worktree-lifecycle.sh engine/mac-autopilot/rescued_gc.sh engine/mac-autopilot/scheduler.d/cleanup.sh engine/mac-autopilot/scheduler.d/units.sh; do
  PR_FILES="[\"$preserved\"]"
  if merge_pr_gate_ci_ok 17 "$PR_CHECKS" >"$fixture/check-output" 2>&1; then fail "$preserved merged with pending suites"; fi
done
# Ruling zenoforge-limited-allow-research-first-2026-11-05: a review rule file and a credential loader wait for PR CI too.
for guarded in engine/mac-autopilot/scheduler.d/review-rules.sh engine/night/acceptance-login-probe.mjs; do
  PR_FILES="[\"$guarded\"]"
  if merge_pr_gate_ci_ok 17 '[{"name":"suites (0)","bucket":"pending"}]' >"$fixture/check-output" 2>&1; then fail "$guarded merged with pending suites"; fi
done
PR_FILES='["tools/merge-pr.sh"]'
ZF_MERGE_OVERRIDE=gate-ci merge_pr_gate_ci_ok 17 "$PR_CHECKS" || fail 'the gate-ci override was ignored'
# A PR that deletes or renames away an engine test suite is refused; a pure move, a modify or a non-engine test passes.
expect_suite() {
  local label="$1" statuses="$2" verdict="$3" out
  PR_FILE_STATUSES="$statuses"
  if out="$(merge_pr_suite_delete_ok 17 2>&1)"; then
    [[ "$verdict" == pass ]] || fail "$label was not refused"
  else
    [[ "$verdict" == refuse ]] || fail "$label refused: $out"
    [[ "$out" == *"$4"* ]] || fail "$label refusal lost its file: $out"
  fi
}
expect_suite 'removed suite' '[{"filename":"engine/old.test.sh","status":"removed","changes":9}]' refuse 'engine/old.test.sh'
expect_suite 'renamed suite with edits' '[{"filename":"engine/new.test.sh","previous_filename":"engine/old.test.sh","status":"renamed","changes":2}]' refuse 'engine/old.test.sh'
expect_suite 'renamed suite out of engine' '[{"filename":"tools/new.test.sh","previous_filename":"engine/old.test.sh","status":"renamed","changes":0}]' refuse 'engine/old.test.sh'
expect_suite 'pure suite move' '[{"filename":"engine/new.test.sh","previous_filename":"engine/old.test.sh","status":"renamed","changes":0}]' pass
expect_suite 'modified suite' '[{"filename":"engine/old.test.sh","status":"modified","changes":4}]' pass
expect_suite 'removed non-engine test' '[{"filename":"tools/old.test.sh","status":"removed","changes":3}]' pass
expect_suite 'removed engine script' '[{"filename":"engine/old.sh","status":"removed","changes":3}]' pass
PR_FILE_STATUSES='[]'

# 11-19: #1283 was closed at 04:37:35Z and the lane merged it at 04:38:24Z; the squash step re-reads the state.
: > "$fixture/gh-calls"
if out="$(PR_META='{"title":"fixture","body":"","state":"closed"}' merge_pr_squash 17 "$PR_HEAD" 2>&1)"; then fail "closed PR was squashed: $out"; fi
[[ "$out" == *'closed after the lane read it'* ]] || fail "closed PR refusal lacks its reason: $out"
! grep -q '^merge:' "$fixture/gh-calls" || fail 'closed PR reached the merge call'

# A silent revert: removed lines that a PR merged in the last 24 h added to the same file are refused unless the title or body says revert. A failed read warns and passes.
expect_revert() {
  local label="$1" verdict="$2" must="$3" out
  if out="$(merge_pr_revert_ok 17 "$PR_HEAD" 2>&1)"; then
    [[ "$verdict" == pass ]] || fail "$label was not refused"
  else
    [[ "$verdict" == refuse ]] || fail "$label refused: $out"
  fi
  [[ "$out" == *"$must"* ]] || fail "$label output lacks '$must': $out"
}
rem() { for i in "$@"; do printf -- '-alpha %s\n' "$i"; done; }
add_all() { for i in one two three four five six seven eight nine ten eleven twelve; do printf '+alpha %s\n' "$i"; done; }
recent="$(date -u -d '-2 hours' +%Y-%m-%dT%H:%M:%SZ)"
old="$(date -u -d '-3 days' +%Y-%m-%dT%H:%M:%SZ)"
PR_LIST="$(jq -cn --arg recent "$recent" '[{number:640,head:{sha:"6400000000000000000000000000000000000000"},merged_at:$recent},{number:17,merged_at:null}]')"
PR_FILES_BY_PR="$(jq -cn --arg a "$(add_all)" '{"640":[{filename:"engine/a.sh",status:"modified",patch:$a}]}')"
PR_FILE_STATUSES="$(jq -cn --arg p "$(rem one two three four five six)" '[{filename:"engine/a.sh",status:"modified",patch:$p}]')"
expect_revert 'silent revert of a 24 h merge' refuse 'engine/a.sh'
expect_revert 'silent revert names the merged PR' refuse '#640'
PR_FILE_STATUSES="$(jq -cn --arg p "$(rem one two three four five)" '[{filename:"engine/a.sh",status:"modified",patch:$p}]')"
expect_revert 'five removed lines under half of the merged PR' pass ''
PR_FILE_STATUSES="$(jq -cn --arg p "$(rem one two)" '[{filename:"engine/a.sh",status:"modified",patch:$p}]')"
expect_revert 'normal edit of the same file' pass ''
PR_FILE_STATUSES="$(jq -cn --arg p "$(rem one two three four five six)" '[{filename:"engine/a.sh",status:"modified",patch:$p}]')"
moved="$(for i in one two three four five six; do printf '+  alpha %s\n' "$i"; done)"
PR_FILE_STATUSES="$(jq -cn --arg p "$(rem one two three four five six)" --arg m "$moved" '[{filename:"engine/a.sh",status:"modified",patch:$p},{filename:"engine/lib.sh",status:"modified",patch:$m}]')"
expect_revert 'lines moved to another file are not a revert' pass ''
PR_FILE_STATUSES="$(jq -cn --arg p "$(rem one two three four five six)" '[{filename:"engine/a.sh",status:"modified",patch:$p}]')"
PR_META='{"title":"Revert #640: dashboard mail age","body":""}' expect_revert 'stated revert in the title' pass ''
PR_META='{"title":"fixture","body":"This reverts #640 on purpose."}' expect_revert 'stated revert in the body' pass ''
PR_META='{"title":"fixture","body":""}'
PR_LIST="$(jq -cn --arg old "$old" '[{number:600,merged_at:$old}]')"
expect_revert 'merge older than 24 h' pass ''
PR_LIST="$(jq -cn --arg recent "$recent" '[{number:640,merged_at:$recent}]')"
PR_LIST_ERROR=1 expect_revert 'failed merged-PR list warns and passes' pass 'could not list merged PRs'
PR_LIST_ERROR=''
PR_META_ERROR=1 expect_revert 'failed PR read warns and passes' pass 'could not read PR #17'
PR_META_ERROR=''
PR_FILE_STATUSES='[]' PR_FILES_BY_PR='{}' PR_LIST='[]'

echo 'PASS merge helper requires same-head PR CI test checks, refuses failed or unreadable checks, applies the engine-tests gate to engine PRs, allows pending checks outside applicable gates, and applies exact named overrides, requires a prior-art section unless test-only or overridden, and refuses a silent revert of a recent merge unless it is stated'

# GraphQL refuses `gh pr checks` under a shared-account rate limit: the checks come from REST check runs and statuses for the head.
PR_GRAPHQL_DOWN=1
PR_REST_RUNS='{"check_runs":[{"name":"unit","check_suite":{"id":11},"status":"completed","conclusion":"success","started_at":"2026-11-12T10:00:00Z"},{"name":"suites (0)","check_suite":{"id":11},"status":"completed","conclusion":"success","started_at":"2026-11-12T10:00:00Z"}]}'
PR_REST_ACTIONS='{"workflow_runs":[{"check_suite_id":11,"name":"checks","id":5,"status":"completed"}]}'
PR_REST_STATUS='{"statuses":[{"context":"cla","state":"success"}]}'
: > "$fixture/gh-calls"
check_output="$(merge_pr_checks_and_merge 17 2>&1)" || fail "green REST checks did not merge after the GraphQL refusal: $check_output"
[[ "$check_output" != *'could not read PR checks'* ]] || fail "GraphQL refusal stopped the REST fallback: $check_output"
grep -q '^merge:rest ' "$fixture/gh-calls" || fail "green REST checks did not reach merge: $(cat "$fixture/gh-calls")"
PR_REST_RUNS='{"check_runs":[{"name":"unit","status":"completed","conclusion":"failure","started_at":"2026-11-12T10:00:00Z"}]}'
: > "$fixture/gh-calls"
if check_output="$(merge_pr_checks_and_merge 17 2>&1)"; then fail 'a failed REST check run merged after the GraphQL refusal'; fi
[[ "$check_output" == *'refusing to merge PR #17: failed checks: unit'* ]] || fail "failed REST check run did not refuse with its name: $check_output"
! grep -q '^merge:' "$fixture/gh-calls" || fail 'a failed REST check run reached merge'
unset ZF_MERGE_OVERRIDE
rest_cache_head="$PR_HEAD"
PR_REST_RUNS='{"total_count":1,"check_runs":[{"name":"unit","status":"completed","conclusion":"success"}]}'
PR_REST_ACTIONS='{"workflow_runs":[{"check_suite_id":11,"name":"cli-tests","id":5,"status":"completed"}]}'
GH_KEY_CACHE_DIR="$fixture/check-run-cache"
: > "$check_calls"
: > "$workflow_run_calls"
merge_pr_rollup_rest 17 >/dev/null || fail 'REST rollup read failed before cache assertion'
merge_pr_rollup_rest 17 >/dev/null || fail 'REST rollup cache read failed'
[[ "$(wc -l < "$check_calls" | tr -d ' ')" == 1 ]] || fail 'REST merge reader refetched completed check runs for the same SHA'
[[ "$(wc -l < "$workflow_run_calls" | tr -d ' ')" == 1 ]] || fail 'REST merge reader refetched workflow runs inside their cache TTL'
PR_HEAD=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
merge_pr_rollup_rest 17 >/dev/null || fail 'REST rollup for a new SHA failed'
[[ "$(wc -l < "$check_calls" | tr -d ' ')" == 2 ]] || fail 'REST check-run cache was not keyed by head SHA'
[[ "$(wc -l < "$workflow_run_calls" | tr -d ' ')" == 2 ]] || fail 'REST workflow-run cache was not keyed by head SHA'
unset GH_KEY_CACHE_DIR
PR_HEAD="$rest_cache_head"
PR_GRAPHQL_DOWN=0
PR_REST_RUNS='{"check_runs":[]}'

echo 'PASS merge helper requires same-head PR CI test checks, refuses failed or unreadable checks, applies the engine-tests gate to engine PRs, allows pending checks outside applicable gates, and applies exact named overrides, requires a prior-art section unless test-only or overridden'

repo_context_dir="$fixture/repo-context"
repo_context_checkout="$fixture/repo-context-checkout"
repo_context_gitlab="$fixture/repo-context-gitlab"
set +a
export -nf gh pr_view_head_sha gh_key_cache_root
export -n ZF_ENGINE_REPO
repo_context_bin="$fixture/repo-context-bin"
repo_context_calls="$fixture/repo-context-calls"
repo_context_output="$fixture/repo-context-output"
repo_context_runner="$fixture/repo-context-runner.sh"
repo_context_head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
mkdir -p "$repo_context_dir" "$repo_context_checkout" "$repo_context_gitlab" "$repo_context_bin"
git -C "$repo_context_checkout" init -q
git -C "$repo_context_checkout" remote add origin ssh://git@github.com:22/a/b.git
git -C "$repo_context_gitlab" init -q
git -C "$repo_context_gitlab" remote add origin https://gitlab.com/g/r.git
for origin in \
  https://github.com/a/b.git \
  https://github.com/a/b/ \
  git@github.com:a/b.git \
  github.com:a/b \
  ssh://github.com/a/b \
  ssh://git@github.com:22/a/b.git \
  ssh://github.com:22/a/b/; do
  [[ "$(merge_pr_repo_from_origin "$origin")" == a/b ]] || fail "GitHub origin did not parse: $origin"
done
cat > "$repo_context_bin/gh" <<'GH'
#!/usr/bin/env bash
printf 'GH_REPO=%s %s\n' "${GH_REPO:-<unset>}" "$*" >> "$PR_GH_CALLS"
[[ "${GH_REPO:-}" == "$PR_EXPECTED_GH_REPO" ]] || exit 90
case "$*" in
  'api repos/{owner}/{repo}') printf '{"full_name":"%s"}\n' "$GH_REPO" ;;
  'pr view 17 --json headRefOid') printf '{"headRefOid":"%s"}\n' "$PR_GH_HEAD" ;;
  'pr checks 17 --json bucket,name') printf '[]\n' ;;
  'api repos/{owner}/{repo}/pulls/17') printf '{"state":"open"}\n' ;;
  'pr merge 17 --squash --delete-branch --match-head-commit '*) exit 0 ;;
  *) exit 64 ;;
esac
GH
chmod +x "$repo_context_bin/gh"
cat > "$repo_context_runner" <<'RUNNER'
#!/usr/bin/env bash
set -euo pipefail
source "$MODEL_POLICY_TEST_REPO/tools/merge-pr.sh"
check_repo_context_scope() {
  if [[ -n "${PR_EXPECTED_CALLER_REPO:-}" ]]; then
    [[ "${GH_REPO:-}" == "$PR_EXPECTED_CALLER_REPO" ]] || exit 91
  else
    [[ ${GH_REPO+x} != x ]] || exit 92
  fi
}
check_repo_context_scope
merge_pr_prior_art_ok() { return 0; }
merge_pr_bootstrap_ok() { return 0; }
merge_pr_test_receipt_ok() { return 0; }
merge_pr_size_ok() { return 0; }
merge_pr_gate_ci_ok() { return 0; }
merge_pr_scheduler_prelude_ok() { return 0; }
merge_pr_static_scans_ok() { return 0; }
merge_pr_review_family_ok() { return 0; }
merge_pr_suite_delete_ok() { return 0; }
merge_pr_revert_ok() { return 0; }
merge_pr_retarget_children() { return 0; }
merge_pr_pin_dry_ok() { return 0; }
merge_pr_cancel_ci() { return 0; }
land_pr_prompt_byte_budget_check() { return 0; }
land_merge_lane_assert() { return 0; }
case "${PR_CONTEXT_MODE:-merge}" in
  merge)
    merge_pr_checks_and_merge 17
    ;;
  helpers)
    [[ "$(merge_pr_head_sha 17)" == "$PR_GH_HEAD" ]] || exit 93
    merge_pr_gate 17 "$PR_GH_HEAD"
    ;;
  refuse)
    if merge_pr_checks_and_merge 17; then exit 94; fi
    [[ ! -s "$PR_GH_CALLS" ]] || exit 95
    grep -Fq 'https://gitlab.com/g/r.git' "$PR_CONTEXT_OUTPUT" || exit 96
    grep -Fq 'GH_REPO' "$PR_CONTEXT_OUTPUT" || exit 97
    ;;
esac
check_repo_context_scope
RUNNER
chmod +x "$repo_context_runner"
run_repo_context() {
  local expected="$1" cwd="$2" configured="${3:-}" mode="${4:-merge}" expected_call
  : > "$repo_context_calls"
  if [[ -n "$configured" ]]; then
    (cd "$cwd" && env -u GH_REPO GH_REPO="$configured" PR_EXPECTED_CALLER_REPO="$configured" PR_EXPECTED_GH_REPO="$expected" PR_CONTEXT_MODE="$mode" PR_CONTEXT_OUTPUT="$repo_context_output" PR_GH_CALLS="$repo_context_calls" PR_GH_HEAD="$repo_context_head" PATH="$repo_context_bin:$PATH" bash "$repo_context_runner") > "$repo_context_output" 2>&1 \
      || fail "merge-pr failed with caller repo $configured: $(cat "$repo_context_output")"
  else
    (cd "$cwd" && env -u GH_REPO -u PR_EXPECTED_CALLER_REPO PR_EXPECTED_GH_REPO="$expected" PR_CONTEXT_MODE="$mode" PR_CONTEXT_OUTPUT="$repo_context_output" PR_GH_CALLS="$repo_context_calls" PR_GH_HEAD="$repo_context_head" PATH="$repo_context_bin:$PATH" bash "$repo_context_runner") > "$repo_context_output" 2>&1 \
      || fail "merge-pr failed with repository $expected: $(cat "$repo_context_output")"
  fi
  if [[ "$mode" == refuse ]]; then
    [[ ! -s "$repo_context_calls" ]] || fail "merge-pr called gh for a non-GitHub origin: $(cat "$repo_context_calls")"
    return
  fi
  for expected_call in \
    "GH_REPO=$expected api repos/{owner}/{repo}" \
    "GH_REPO=$expected pr checks 17 --json bucket,name" \
    "GH_REPO=$expected api repos/{owner}/{repo}/pulls/17" \
    "GH_REPO=$expected pr merge 17 --squash --delete-branch --match-head-commit $repo_context_head"; do
    grep -Fxq "$expected_call" "$repo_context_calls" || fail "merge-pr did not use repository $expected for '$expected_call': $(cat "$repo_context_calls")"
  done
  if [[ "$mode" == helpers ]]; then
    [[ "$(grep -Fxc "GH_REPO=$expected pr view 17 --json headRefOid" "$repo_context_calls")" == 2 ]] \
      || fail "head_sha and gate did not both use repository $expected: $(cat "$repo_context_calls")"
  else
    grep -Fxq "GH_REPO=$expected pr view 17 --json headRefOid" "$repo_context_calls" \
      || fail "merge-pr did not use repository $expected for its head lookup: $(cat "$repo_context_calls")"
  fi
  [[ "$(grep -Fxc "merge-pr: using repository $expected" "$repo_context_output")" == 1 ]] \
    || fail "merge-pr did not log repository $expected exactly once: $(cat "$repo_context_output")"
}
run_repo_context ZenoWangzy/zenoforge "$repo_context_dir"
run_repo_context ZenoWangzy/zenoforge "$repo_context_dir" '' helpers
run_repo_context a/b "$repo_context_checkout"
run_repo_context a/b "$repo_context_checkout" '' helpers
run_repo_context g/r "$repo_context_gitlab" '' refuse
run_repo_context explicit-owner/explicit-repo "$repo_context_checkout" explicit-owner/explicit-repo
ext_sha="$(printf 'a%.0s' {1..40})"
ext_log='E: Failed to fetch https://packages.microsoft.com/repos/x/InRelease  403 Forbidden [IP: 1.2.3.4 443]'
(
  gh() {
    case "$*" in
      *check-runs*) printf '%s\n' 'https://github.com/o/r/actions/runs/9/job/77' ;;
      *actions/jobs/77/logs*) printf '%s\n' "$ext_log" 'Process completed with exit code 100.' ;;
      *) return 1 ;;
    esac
  }
  merge_pr_external_source_failure "$ext_sha" 'failed checks: clean-host-install'
) || fail 'clean-host-install failing on an external package source was not classed transient'
ext_log='npm ERR! test failed: assertion mismatch'
if (
  gh() {
    case "$*" in
      *check-runs*) printf '%s\n' 'https://github.com/o/r/actions/runs/9/job/77' ;;
      *actions/jobs/77/logs*) printf '%s\n' "$ext_log" ;;
      *) return 1 ;;
    esac
  }
  merge_pr_external_source_failure "$ext_sha" 'failed checks: clean-host-install'
); then fail 'a clean-host-install test failure was classed as an external source failure'; fi
echo 'PASS merge-pr selects only GitHub origins, scopes the chosen repository to merge helpers, and uses the default when no origin exists'
