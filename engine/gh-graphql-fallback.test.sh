#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/test-env.sh"
engine_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
export REPO=fixture/repo GH_REPO=fixture/repo ZF_GH_RETRY_BACKOFF_SECONDS=0 ZF_GH_NO_CACHE=1
export ZF_GH_REAL="$test_env_bin/real-gh" ZF_GH_MEASURE_FILE="$test_env_root/calls.tsv"
export GH_STUB_LOG="$test_env_root/requests" GH_STUB_STATUS=504
export PATH="$engine_dir/gh-measure/bin:$PATH"
cat > "$ZF_GH_REAL" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$GH_STUB_LOG"
if [[ -n "${GH_STUB_TIMEOUT:-}" && "${1:-} ${2:-}" == 'issue view' ]]; then
  if [[ "$GH_STUB_TIMEOUT" == once && -e "$GH_TIMEOUT_MARKER" ]]; then
    printf '%s\n' '{"number":7,"state":"OPEN"}'
    exit 0
  fi
  : > "$GH_TIMEOUT_MARKER"
  exit 124
fi
if [[ "${GH_GRAPHQL_PARTIAL:-0}" == 1 && "${1:-} ${2:-}" == 'api graphql' ]]; then
  printf '%s\n' '{"data":{"repository":{"i7":{"state":"CLOSED"},"i99":null}},"errors":[{"type":"NOT_FOUND"}]}'
  exit 1
fi
if [[ "${GH_GRAPHQL_FIRST:-0}" == 1 && "${1:-} ${2:-}" == 'api graphql' && ! -e "$GH_FIRST_MARKER" ]]; then
  : > "$GH_FIRST_MARKER"
  printf '%s\n' '{"data":{"search":{"nodes":[{"number":8,"mergedAt":"2026-11-28T00:00:00Z"}],"pageInfo":{"hasNextPage":true,"endCursor":"cursor-one"}}}}'
  exit 0
fi
if [[ "${GH_GRAPHQL_FIRST:-0}" == stage && "${1:-} ${2:-}" == 'api graphql' && ! -e "$GH_FIRST_MARKER" ]]; then
  : > "$GH_FIRST_MARKER"
  printf '%s\n' '{"data":{"repository":{"a0":{"totalCount":2,"nodes":[{"number":7}],"pageInfo":{"hasNextPage":true,"endCursor":"stage-cursor"}}}}}'
  exit 0
fi
if [[ "${GH_GRAPHQL_FIRST:-0}" == stages && "${1:-} ${2:-}" == 'api graphql' ]]; then
  if [[ ! -e "$GH_FIRST_MARKER" ]]; then
    printf 1 > "$GH_FIRST_MARKER"
    printf '%s\n' '{"data":{"repository":{"a0":{"totalCount":3,"nodes":[{"number":7}],"pageInfo":{"hasNextPage":true,"endCursor":"stage-one"}}}}}'
    exit 0
  elif [[ "$(cat "$GH_FIRST_MARKER")" == 1 ]]; then
    printf 2 > "$GH_FIRST_MARKER"
    printf '%s\n' '{"data":{"repository":{"issues":{"totalCount":3,"nodes":[{"number":10}],"pageInfo":{"hasNextPage":true,"endCursor":"stage-two"}}}}}'
    exit 0
  fi
fi
if [[ "${GH_STUB_FAIL_REST:-0}" == 1 && "${1:-}" == api && "${2:-}" != graphql ]]; then
  echo 'gh: HTTP 503: REST unavailable' >&2
  exit 1
fi
case "${1:-} ${2:-}" in
  'api graphql'|'issue view'|'pr list'|'pr view')
    printf 'gh: HTTP %s: gateway error (https://api.github.com/graphql)\n' "$GH_STUB_STATUS" >&2
    exit 1 ;;
  'api repos/fixture/repo/issues/7')
    issue='{"number":7,"title":"Task","body":"body","state":"open","labels":[{"name":"ready-for-agent"}],"user":{"login":"reader"},"created_at":"2026-01-01T00:00:00Z","updated_at":"2026-01-02T00:00:00Z","html_url":"https://github.com/fixture/repo/issues/7","closed_at":null,"state_reason":null}'
    if [[ -n "${GH_ISSUE_NULL:-}" ]]; then
      jq -c --arg field "$GH_ISSUE_NULL" '.[$field] = null' <<< "$issue"
    else
      printf '%s\n' "$issue"
    fi ;;
  'api repos/fixture/repo/issues/7/comments?'*)
    printf '%s\n' '[{"body":"note","created_at":"2026-11-29T00:00:00Z","user":{"login":"reader"}}]' ;;
  'api repos/fixture/repo/pulls?'*)
    printf '%s\n' '[{"number":8,"title":"Fix","state":"open","draft":false,"created_at":"2026-11-01T00:00:00Z","updated_at":"2026-11-02T00:00:00Z","head":{"ref":"fix","sha":"abc","repo":{"name":"repo","owner":{"login":"fixture"}}},"base":{"ref":"main"}}]' ;;
  'api repos/fixture/repo/pulls/8')
    printf '%s\n' '{"number":8,"title":"Fix","state":"open","head":{"ref":"fix","sha":"abc"},"base":{"ref":"main"},"mergeable":true,"mergeable_state":"clean"}' ;;
  'api repos/fixture/repo/pulls/8/files?'*)
    printf '%s\n' '[{"filename":"engine/example.sh","additions":1,"deletions":0}]' ;;
  'api repos/fixture/repo/pulls/9')
    printf '%s\n' '{"number":9,"title":"Merged","state":"closed","merged_at":"2026-11-29T00:00:00Z","merge_commit_sha":"abc","head":{"sha":"def"},"base":{"ref":"main"},"labels":[]}' ;;
  'api search/issues?'*)
    if [[ "$2" == *needs-triage* ]]; then
      if [[ "${GH_STAGE_MISMATCH:-0}" == 1 ]]; then
        printf '%s\n' '{"total_count":2,"incomplete_results":false,"items":[{"number":10,"title":"Second","labels":[]},{"number":11,"title":"Third","labels":[]}]}'
      elif [[ "${GH_GRAPHQL_FIRST:-0}" == stages ]]; then
        printf '%s\n' '{"total_count":3,"incomplete_results":false,"items":[{"number":7,"title":"First","labels":[]},{"number":10,"title":"Second","labels":[]},{"number":11,"title":"Third","labels":[]}]}'
      else
        printf '%s\n' '{"total_count":2,"incomplete_results":false,"items":[{"number":7,"title":"First","labels":[]},{"number":10,"title":"Second","labels":[]}]}'
      fi
    elif [[ "$2" == *is%3Aissue* ]]; then
      stage='{"total_count":1,"incomplete_results":false,"items":[{"number":7,"title":"Task","state":"open","created_at":"2026-01-01T00:00:00Z","updated_at":"2026-01-02T00:00:00Z","labels":[{"name":"ready-for-agent"}]}]}'
      if [[ -n "${GH_STAGE_INCOMPLETE:-}" ]]; then
        jq -c --arg field "$GH_STAGE_INCOMPLETE" 'del(.items[0][$field])' <<< "$stage"
      else
        printf '%s\n' "$stage"
      fi
    elif [[ "$2" == *cursorcase* ]]; then
      printf '%s\n' '{"total_count":2,"incomplete_results":false,"items":[{"number":8,"pull_request":{"merged_at":"2026-11-28T00:00:00Z"}},{"number":9,"pull_request":{"merged_at":"2026-11-29T00:00:00Z"}}]}'
    else
      printf '%s\n' '{"total_count":1,"incomplete_results":false,"items":[{"number":9,"body":"body","pull_request":{"merged_at":"2026-11-29T00:00:00Z"}}]}'
    fi ;;
  'api repos/fixture/repo/commits/abc/check-runs?'*)
    printf '%s\n' '{"total_count":1,"check_runs":[{"name":"ci","status":"completed","conclusion":"success","check_suite":{"id":123},"app":{"slug":"github-actions"}}]}' ;;
  'api repos/fixture/repo/commits/abc/status?'*)
    printf '%s\n' '{"total_count":1,"statuses":[{"context":"lint","state":"success"}]}' ;;
  'api repos/fixture/repo/actions/runs?'*)
    printf '%s\n' '{"total_count":1,"workflow_runs":[{"check_suite_id":123,"name":"CI"}]}' ;;
  'api repos/fixture/repo/issues?'*)
    printf '%s\n' '[{"number":1,"title":"Roadmap","state":"open","labels":[{"name":"roadmap"}],"milestone":null,"sub_issues_summary":{"total":1,"completed":0}},{"number":7,"title":"Task","state":"open","labels":[],"milestone":null,"sub_issues_summary":{"total":0,"completed":0}}]' ;;
  'api repos/fixture/repo/issues/1/sub_issues?'*)
    printf '%s\n' '[{"number":7,"state":"open"}]' ;;
  'api repos/fixture/repo/issues/7/sub_issues?'*|'api repos/fixture/repo/issues/'*'/dependencies/'*)
    printf '%s\n' '[]' ;;
  *) printf 'unexpected gh call: %s\n' "$*" >&2; exit 1 ;;
esac
GH
chmod +x "$ZF_GH_REAL"
source "$engine_dir/lib.d/transport.sh"
source "$engine_dir/roadmap.sh"

declare -A sampled_retry_delays=()
RANDOM=2158
for ((sample = 0; sample < 200; sample++)); do
  retry_delay_with_jitter 8 jittered_delay
  (( jittered_delay >= 4 && jittered_delay <= 8 ))
  sampled_retry_delays["$jittered_delay"]=1
done
(( ${#sampled_retry_delays[@]} > 1 ))
retry_delay_with_jitter 1 one_second_delay
[[ "$one_second_delay" == 1 ]]
retry_delay_with_jitter 64 cap_delay
(( cap_delay >= 15 && cap_delay <= 30 ))

export GH_GRAPHQL_PARTIAL=1
partial_query='query=query { repository(owner:"fixture",name:"repo") { i7:issue(number:7) { state } } }'
expected_partial='{"data":{"repository":{"i7":{"state":"CLOSED"},"i99":null}},"errors":[{"type":"NOT_FOUND"}]}'
for mode in direct cached; do
  rc=0
  if [[ "$mode" == direct ]]; then
    partial="$(gh api graphql -f "$partial_query" 2>/dev/null)" || rc=$?
  else
    partial="$(GH_TICK_CACHE_DIR='' gh_graphql_cached api graphql -f "$partial_query" 2>/dev/null)" || rc=$?
  fi
  [[ "$rc" == 1 && "$partial" == "$expected_partial" ]]
done
[[ "$(grep -c '^api graphql ' "$GH_STUB_LOG")" == 2 ]]
unset GH_GRAPHQL_PARTIAL
: > "$GH_STUB_LOG"

export GH_TIMEOUT_MARKER="$test_env_root/timeout-marker" GH_STUB_TIMEOUT=once
GH_ENV_FAULT_STAGE=triage N=7
record_env_fault() { printf '%s\n' "$*" >> "$test_env_root/timeout-faults"; }
issue="$(gh issue view 7 --repo "$REPO" --json number,state 2> "$test_env_root/timeout.err")"
[[ "$issue" == '{"number":7,"state":"OPEN"}' ]]
[[ "$(grep -c '^issue view ' "$GH_STUB_LOG")" == 2 ]]
grep -Fq 'retrying after 0s backoff (attempt 2/3)' "$test_env_root/timeout.err"
[[ ! -e "$test_env_root/timeout-faults" ]]

: > "$GH_STUB_LOG"
export GH_STUB_TIMEOUT=always
rc=0
gh issue view 7 --repo "$REPO" --json number,state > /dev/null 2> "$test_env_root/timeout.err" || rc=$?
[[ "$rc" == 124 && "$(grep -c '^issue view ' "$GH_STUB_LOG")" == 3 ]]
[[ "$(wc -l < "$test_env_root/timeout-faults" | tr -d ' ')" == 1 ]]
grep -Fq 'env:network-timeout triage 7' "$test_env_root/timeout-faults"
unset GH_STUB_TIMEOUT GH_ENV_FAULT_STAGE N
unset -f record_env_fault
: > "$GH_STUB_LOG"
: > "$ZF_GH_MEASURE_FILE"

issue="$(gh issue view 7 --repo "$REPO" --json number,title,state,labels)"
[[ "$(jq -c . <<< "$issue")" == '{"number":7,"title":"Task","state":"OPEN","labels":[{"name":"ready-for-agent"}]}' ]]
[[ "$(grep -c '^issue view ' "$GH_STUB_LOG")" == 2 ]]
[[ "$(awk -F '\t' '$4 == "issue view" && $6 == 0 && $8 == "fallback" {n++} END {print n+0}' "$ZF_GH_MEASURE_FILE")" == 1 ]]
[[ "$(awk -F '\t' '$4 == "issue view" && $6 != 0 {n++} END {print n+0}' "$ZF_GH_MEASURE_FILE")" == 0 ]]

: > "$GH_STUB_LOG"
issue="$(gh_timeout 10s issue view 7 --repo "$REPO" --json number,state)"
[[ "$(jq -c . <<< "$issue")" == '{"number":7,"state":"OPEN"}' ]]
[[ "$(grep -c '^issue view ' "$GH_STUB_LOG")" == 2 ]]

export GH_STUB_STATUS=502
prs="$(gh pr list --repo "$REPO" --state open --limit 10 --json number,title,state,headRefName,headRefOid,baseRefName)"
[[ "$(jq -c . <<< "$prs")" == '[{"number":8,"title":"Fix","state":"OPEN","headRefName":"fix","headRefOid":"abc","baseRefName":"main"}]' ]]
[[ "$(grep -c '^pr list ' "$GH_STUB_LOG")" == 2 ]]

: > "$GH_STUB_LOG"
checks="$(gh pr view 8 --repo "$REPO" --json state,statusCheckRollup)"
[[ "$(jq -c '[.state, (.statusCheckRollup[] | [.__typename, (.name // .context), (.conclusion // .state)])]' <<< "$checks")" == '["OPEN",["CheckRun","ci","SUCCESS"],["StatusContext","lint","SUCCESS"]]' ]]
[[ "$(jq -r '.statusCheckRollup[0].workflowName' <<< "$checks")" == CI ]]
[[ "$(grep -c '^pr view ' "$GH_STUB_LOG")" == 2 ]]

: > "$GH_STUB_LOG"
prs="$(gh pr list --repo "$REPO" --state all --search finding --head fix --base main --json number)"
[[ "$(jq -r '.[0].number' <<< "$prs")" == 9 ]]
grep -q 'head%3Afix.*base%3Amain' "$GH_STUB_LOG"

export GH_STUB_STATUS=503
roadmap_fetch_tree "$test_env_root/tree.json" "$REPO"
jq -e '.roots | length == 1 and .[0].number == 1 and .[0].children[0].number == 7' "$test_env_root/tree.json" >/dev/null
[[ "$(grep -c '^api graphql ' "$GH_STUB_LOG")" == 2 ]]
[[ "$(awk -F '\t' '$4 == "api" && $5 == "graphql" && $6 == 0 && $8 == "fallback" {n++} END {print n+0}' "$ZF_GH_MEASURE_FILE")" == 1 ]]

export GH_STUB_STATUS=504
: > "$GH_STUB_LOG"
context="$(issue_rest_with_context <<< '[{"number":7}]')"
[[ "$(jq -c '.[0] | {number,blockedBy,subIssues,subIssuesSummary}' <<< "$context")" == '{"number":7,"blockedBy":{"nodes":[]},"subIssues":{"totalCount":0,"nodes":[]},"subIssuesSummary":{"total":0,"completed":0}}' ]]
[[ "$(grep -c '^api graphql ' "$GH_STUB_LOG")" == 2 ]]

: > "$GH_STUB_LOG"
raw="$(gh api graphql -F owner=fixture -F name=repo -f 'query=query($owner:String!,$name:String!){repository(owner:$owner,name:$name){i7:issue(number:7){number state}}}' --jq '.data.repository.i7.state')"
[[ "$raw" == OPEN && "$(grep -c '^api graphql ' "$GH_STUB_LOG")" == 2 ]]

: > "$GH_STUB_LOG"
comments="$(gh api graphql -F owner=fixture -F name=repo -f 'query=query($owner:String!,$name:String!){repository(owner:$owner,name:$name){i7:issue(number:7){comments(last:100){nodes{body createdAt author{login}} pageInfo{hasPreviousPage}}}}}')"
[[ "$(jq -r '.data.repository.i7.comments.nodes[0].body' <<< "$comments")" == note ]]
[[ "$(jq -r '.data.repository.i7.comments.pageInfo.hasPreviousPage' <<< "$comments")" == false ]]
[[ "$(grep -c '^api graphql ' "$GH_STUB_LOG")" == 2 ]]

: > "$GH_STUB_LOG"
paths="$(gh api graphql -f 'query=query { repository(owner:"fixture",name:"repo") { p8:pullRequest(number:8) { files(first:100) { nodes { path } } } } }' --jq '.data.repository.p8.files.nodes[].path')"
[[ "$paths" == engine/example.sh && "$(grep -c '^api graphql ' "$GH_STUB_LOG")" == 2 ]]

export GH_STUB_STATUS=504
: > "$GH_STUB_LOG"
PYTHONPATH="$engine_dir/mac-autopilot" python3 - <<'PY'
import json
import gh_caller

result = gh_caller.run_gh(["gh", "issue", "view", "7", "--repo", "fixture/repo", "--json", "number,state"],
                          capture_output=True, text=True)
assert result.returncode == 0
assert json.loads(result.stdout) == {"number": 7, "state": "OPEN"}
PY
[[ "$(grep -c '^issue view ' "$GH_STUB_LOG")" == 2 ]]

PYTHONPATH="$engine_dir/mac-autopilot" python3 - <<'PY'
import json
import os
import gh_caller

fields = "number,title,body,author,createdAt,updatedAt,url,closedAt,stateReason"
args = ["gh", "issue", "view", "7", "--repo", "fixture/repo", "--json", fields]
result = gh_caller.run_gh(args, capture_output=True, text=True)
issue = json.loads(result.stdout)
assert result.returncode == 0 and issue["author"]["login"] == "reader"
assert issue["closedAt"] is None and issue["stateReason"] is None
for field in ("created_at", "updated_at", "html_url"):
    result = gh_caller.run_gh(args, capture_output=True, text=True, env={**os.environ, "GH_ISSUE_NULL": field})
    assert result.returncode != 0 and not result.stdout, field
PY

: > "$GH_STUB_LOG"
PYTHONPATH="$engine_dir/mac-autopilot" python3 - <<'PY'
import json
import gh_caller

query = 'query($owner:String!,$name:String!,$endCursor:String,$pageSize:Int!){repository(owner:$owner,name:$name){issues(first:$pageSize,after:$endCursor,states:[OPEN,CLOSED]){nodes{number title body state parent{number} labels(first:30){nodes{name} pageInfo{hasNextPage}}} pageInfo{hasNextPage endCursor}}}}'
result = gh_caller.run_gh(["gh", "api", "graphql", "--paginate", "--slurp", "-f", "query=" + query,
                           "-F", "owner=fixture", "-F", "name=repo", "-F", "pageSize=20"],
                          capture_output=True, text=True)
assert result.returncode == 0
connection = json.loads(result.stdout)[0]["data"]["repository"]["issues"]
assert [issue["number"] for issue in connection["nodes"]] == [1, 7]
assert connection["pageInfo"]["hasNextPage"] is False
PY
[[ "$(grep -c '^api graphql ' "$GH_STUB_LOG")" == 2 ]]

: > "$GH_STUB_LOG"
PYTHONPATH="$engine_dir/mac-autopilot" python3 - <<'PY'
import json
import gh_caller

query = 'query($q:String!,$after:String){search(query:$q,type:ISSUE,first:100,after:$after){pageInfo{hasNextPage endCursor} nodes{... on PullRequest{number mergedAt mergeCommit{oid}}}}}'
result = gh_caller.run_gh(["gh", "api", "graphql", "-f", "query=" + query,
                           "-f", "q=repo:fixture/repo is:pr is:merged"], capture_output=True, text=True)
assert result.returncode == 0
search = json.loads(result.stdout)["data"]["search"]
assert search["nodes"] == [{"number": 9, "mergedAt": "2026-11-29T00:00:00Z", "mergeCommit": {"oid": "abc"}}]
assert search["pageInfo"]["hasNextPage"] is False
PY
[[ "$(grep -c '^api graphql ' "$GH_STUB_LOG")" == 2 ]]

: > "$GH_STUB_LOG"
PYTHONPATH="$engine_dir/mac-autopilot" python3 - <<'PY'
import json
import gh_caller

query = 'query($owner:String!,$name:String!){repository(owner:$owner,name:$name){a0:issues(states:OPEN,labels:["ready-for-agent"],first:10,orderBy:{field:UPDATED_AT,direction:ASC}){totalCount nodes{number title createdAt updatedAt labels(first:100){nodes{name}}}}}}'
result = gh_caller.run_gh(["gh", "api", "graphql", "-F", "owner=fixture", "-F", "name=repo", "-f", "query=" + query],
                          capture_output=True, text=True)
assert result.returncode == 0
stage = json.loads(result.stdout)["data"]["repository"]["a0"]
assert stage["totalCount"] == 1 and stage["nodes"][0]["number"] == 7
PY
[[ "$(grep -c '^api graphql ' "$GH_STUB_LOG")" == 2 ]]

PYTHONPATH="$engine_dir/mac-autopilot" python3 - <<'PY'
import os
import gh_caller

query = 'query($owner:String!,$name:String!){repository(owner:$owner,name:$name){a0:issues(states:OPEN,labels:["ready-for-agent"],first:10,orderBy:{field:UPDATED_AT,direction:ASC}){totalCount nodes{number title createdAt updatedAt labels(first:100){nodes{name}}}}}}'
for missing in ("created_at", "updated_at", "labels"):
    for text_mode in (True, False):
        result = gh_caller.run_gh(["gh", "api", "graphql", "-F", "owner=fixture", "-F", "name=repo", "-f", "query=" + query],
                                  capture_output=True, text=text_mode, env={**os.environ, "GH_STAGE_INCOMPLETE": missing})
        error = result.stderr if text_mode else result.stderr.decode()
        assert result.returncode != 0 and not result.stdout
        assert "REST issue search row is incomplete" in error and "HTTP 504" in error
PY

: > "$GH_STUB_LOG"
PYTHONPATH="$engine_dir/mac-autopilot" python3 - <<'PY'
import json
import gh_caller

query = 'query { repository(owner:"fixture",name:"repo") { pullRequests(states:OPEN,first:100,orderBy:{field:CREATED_AT,direction:ASC}) { totalCount nodes { number headRefOid updatedAt headRefName title createdAt isDraft headRepository { name owner { login } } } pageInfo { hasNextPage endCursor } } } }'
result = gh_caller.run_gh(["gh", "api", "graphql", "-f", "query=" + query], capture_output=True, text=True)
assert result.returncode == 0
prs = json.loads(result.stdout)["data"]["repository"]["pullRequests"]
assert prs["totalCount"] == 1 and prs["nodes"][0]["headRefOid"] == "abc"
assert prs["pageInfo"]["hasNextPage"] is False
PY
[[ "$(grep -c '^api graphql ' "$GH_STUB_LOG")" == 2 ]]

: > "$GH_STUB_LOG"
export GH_GRAPHQL_FIRST=1 GH_FIRST_MARKER="$test_env_root/graphql-first"
PYTHONPATH="$engine_dir/mac-autopilot" python3 - <<'PY'
import json
import gh_caller

query = 'query($q:String!,$after:String){search(query:$q,type:ISSUE,first:1,after:$after){pageInfo{hasNextPage endCursor} nodes{... on PullRequest{number mergedAt}}}}'
args = ["gh", "api", "graphql", "-f", "query=" + query, "-f", "q=repo:fixture/repo is:pr is:merged cursorcase"]
first = gh_caller.run_gh(args, capture_output=True, text=True)
assert json.loads(first.stdout)["data"]["search"]["nodes"][0]["number"] == 8
second = gh_caller.run_gh(args + ["-f", "after=cursor-one"], capture_output=True, text=True)
assert second.returncode == 0
search = json.loads(second.stdout)["data"]["search"]
assert [node["number"] for node in search["nodes"]] == [9]
assert search["pageInfo"]["hasNextPage"] is False
PY
unset GH_GRAPHQL_FIRST
[[ "$(grep -c '^api graphql ' "$GH_STUB_LOG")" == 3 ]]

: > "$GH_STUB_LOG"
export GH_GRAPHQL_FIRST=stage GH_FIRST_MARKER="$test_env_root/graphql-stage-first"
PYTHONPATH="$engine_dir/mac-autopilot" python3 - <<'PY'
import json
import gh_caller

first_query = 'query($owner:String!,$name:String!){repository(owner:$owner,name:$name){a0:issues(states:OPEN,labels:["needs-triage"],first:100){totalCount nodes{number} pageInfo{hasNextPage endCursor}}}}'
next_query = 'query($owner:String!,$name:String!,$after:String!){repository(owner:$owner,name:$name){issues(states:OPEN,labels:["needs-triage"],first:100,after:$after,orderBy:{field:UPDATED_AT,direction:ASC}){totalCount nodes{number title} pageInfo{hasNextPage endCursor}}}}'
args = ["gh", "api", "graphql", "-F", "owner=fixture", "-F", "name=repo", "-f"]
first = gh_caller.run_gh(args + ["query=" + first_query], capture_output=True, text=True)
assert json.loads(first.stdout)["data"]["repository"]["a0"]["nodes"][0]["number"] == 7
second = gh_caller.run_gh(args + ["query=" + next_query, "-F", "after=stage-cursor"], capture_output=True, text=True)
assert second.returncode == 0
issues = json.loads(second.stdout)["data"]["repository"]["issues"]
assert issues["totalCount"] == 2 and [node["number"] for node in issues["nodes"]] == [10]
assert issues["pageInfo"]["hasNextPage"] is False
PY
unset GH_GRAPHQL_FIRST
[[ "$(grep -c '^api graphql ' "$GH_STUB_LOG")" == 3 ]]

: > "$GH_STUB_LOG"
export GH_GRAPHQL_FIRST=stages GH_FIRST_MARKER="$test_env_root/graphql-stages-first"
PYTHONPATH="$engine_dir/mac-autopilot" python3 - <<'PY'
import json
import gh_caller

first_query = 'query($owner:String!,$name:String!){repository(owner:$owner,name:$name){a0:issues(states:OPEN,labels:["needs-triage"],first:100){totalCount nodes{number} pageInfo{hasNextPage endCursor}}}}'
next_query = 'query($owner:String!,$name:String!,$after:String!){repository(owner:$owner,name:$name){issues(states:OPEN,labels:["needs-triage"],first:100,after:$after,orderBy:{field:UPDATED_AT,direction:ASC}){totalCount nodes{number title} pageInfo{hasNextPage endCursor}}}}'
args = ["gh", "api", "graphql", "-F", "owner=fixture", "-F", "name=repo", "-f"]
assert gh_caller.run_gh(args + ["query=" + first_query], capture_output=True, text=True).returncode == 0
assert gh_caller.run_gh(args + ["query=" + next_query, "-F", "after=stage-one"], capture_output=True, text=True).returncode == 0
third = gh_caller.run_gh(args + ["query=" + next_query, "-F", "after=stage-two"], capture_output=True, text=True)
assert third.returncode == 0
issues = json.loads(third.stdout)["data"]["repository"]["issues"]
assert issues["totalCount"] == 3 and [node["number"] for node in issues["nodes"]] == [11]
PY
unset GH_GRAPHQL_FIRST
[[ "$(grep -c '^api graphql ' "$GH_STUB_LOG")" == 4 ]]

: > "$GH_STUB_LOG"
export GH_GRAPHQL_FIRST=stage GH_STAGE_MISMATCH=1 GH_FIRST_MARKER="$test_env_root/graphql-stage-mismatch"
PYTHONPATH="$engine_dir/mac-autopilot" python3 - <<'PY'
import gh_caller

first_query = 'query($owner:String!,$name:String!){repository(owner:$owner,name:$name){a0:issues(states:OPEN,labels:["needs-triage"],first:100){totalCount nodes{number} pageInfo{hasNextPage endCursor}}}}'
next_query = 'query($owner:String!,$name:String!,$after:String!){repository(owner:$owner,name:$name){issues(states:OPEN,labels:["needs-triage"],first:100,after:$after){totalCount nodes{number title} pageInfo{hasNextPage endCursor}}}}'
args = ["gh", "api", "graphql", "-F", "owner=fixture", "-F", "name=repo", "-f"]
assert gh_caller.run_gh(args + ["query=" + first_query], capture_output=True, text=True).returncode == 0
second = gh_caller.run_gh(args + ["query=" + next_query, "-F", "after=stage-cursor"], capture_output=True, text=True)
assert second.returncode != 0 and not second.stdout
PY
unset GH_GRAPHQL_FIRST GH_STAGE_MISMATCH
[[ "$(grep -c '^api graphql ' "$GH_STUB_LOG")" == 3 ]]

export GH_STUB_STATUS=403
: > "$GH_STUB_LOG"
if gh issue view 7 --repo "$REPO" --json number > "$test_env_root/out" 2> "$test_env_root/err"; then exit 1; fi
[[ ! -s "$test_env_root/out" && "$(wc -l < "$GH_STUB_LOG" | tr -d ' ')" == 1 ]]

export GH_STUB_STATUS=504 GH_STUB_FAIL_REST=1
: > "$GH_STUB_LOG"
: > "$ZF_GH_MEASURE_FILE"
if gh issue view 7 --repo "$REPO" --json number > "$test_env_root/out" 2> "$test_env_root/err"; then exit 1; fi
[[ ! -s "$test_env_root/out" && "$(grep -c '^issue view ' "$GH_STUB_LOG")" == 2 ]]
[[ "$(awk -F '\t' '$4 == "issue view" && $8 == "fallback" {n++} END {print n+0}' "$ZF_GH_MEASURE_FILE")" == 0 ]]

: > "$GH_STUB_LOG"
if gh api graphql -f 'query=mutation { updateIssue(input:{}) { clientMutationId } }' > "$test_env_root/out" 2> "$test_env_root/err"; then exit 1; fi
[[ ! -s "$test_env_root/out" && "$(grep -c '^api graphql ' "$GH_STUB_LOG")" == 1 ]]
: > "$GH_STUB_LOG"
if gh_graphql_cached_with gh api graphql -f 'query=mutation { updateIssue(input:{}) { clientMutationId } }' > "$test_env_root/out" 2> "$test_env_root/err"; then exit 1; fi
[[ ! -s "$test_env_root/out" && "$(grep -c '^api graphql ' "$GH_STUB_LOG")" == 1 ]]
echo 'gh-graphql-fallback.test.sh: PASS'
