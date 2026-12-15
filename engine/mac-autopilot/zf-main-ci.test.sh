#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
fail() { echo "zf-main-ci.test.sh: $*" >&2; exit 1; }
source "$here/../lib.d/ci-checks.sh"; source "$here/zf-main-ci.sh"

head_sha=dddddddddddddddddddddddddddddddddddddddd
older_sha=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
RUNS="$(jq -cn --arg head "$head_sha" --arg older "$older_sha" '[
  {databaseId:12,workflowName:"engine-tests",conclusion:"failure",headSha:$head,createdAt:"2026-12-06T13:40:00Z"},
  {databaseId:13,workflowName:"cli-tests",conclusion:"failure",headSha:$head,createdAt:"2026-12-06T13:41:00Z"},
  {databaseId:11,workflowName:"engine-tests",conclusion:"success",headSha:$older,createdAt:"2026-12-06T13:35:00Z"},
  {databaseId:8,workflowName:"engine-tests",conclusion:"failure",headSha:$older,createdAt:"2026-12-06T13:10:00Z"}
]')"
LOG=$'suites (2)\tRun\t2026-12-06T13:40:00Z FAIL engine/x.test.sh rc=1\nsuites (2)\tRun\t2026-12-06T13:40:00Z MAIN_RED_RANGE='"$older_sha"'..'"$head_sha"'\nsuites (2)\tRun\t2026-12-06T13:40:00Z     not ok - secret assertion text\n'
API_CALLS="$TMPDIR/zf-main-ci-api-calls"
gh_timeout() {
  if [[ $4 == api && $5 == "repos/$ENGINE_INCIDENT_REPO/git/ref/heads/main" ]]; then
    jq -cn --arg sha "$MAIN_HEAD" '{object:{sha:$sha}}'
  elif [[ $4 == api && $5 == */actions/workflows/*/runs\?* ]]; then
    local workflow requested_sha
    workflow="${5#*actions/workflows/}"; workflow="${workflow%%/runs*}"; workflow="${workflow%.yml}"
    requested_sha="${5#*head_sha=}"; requested_sha="${requested_sha%%&*}"
    printf '%s\n' "$5" >>"$API_CALLS"
    jq -c --arg wf "$workflow" --arg sha "$requested_sha" \
      '{workflow_runs:([.[] | select(.workflowName == $wf and .headSha == $sha and .conclusion == "failure")] | map({id:.databaseId,name:.workflowName,conclusion,head_sha:.headSha,created_at:.createdAt}))}' <<<"$RUNS"
  elif [[ $4 == run && $5 == view ]]; then
    echo "$LOG"
  else
    echo "unexpected gh_timeout call: $*" >&2
    return 2
  fi
}
events=(); add_event() { events+=("$1|$2|$3|$4"); }
now=1796568000
ENGINE_INCIDENT_REPO=o/r MAIN_HEAD=$head_sha STATE_JSON='{"main_ci_runs_seen":{}}'

zf_main_ci_scan
((${#events[@]} == 1)) || fail "want one incident for the current main head, got ${#events[@]}: ${events[*]:-none}"
[[ ${events[0]} == 'high|zf-main-red:dddddddddddd|'* ]] || fail "incident must name the current main head: ${events[0]}"
[[ ${events[0]} == *'engine-tests: engine/x.test.sh'* && ${events[0]} == *'cli-tests: engine/x.test.sh'* ]] \
  || fail "both current-head workflow failures must be summarized: ${events[0]}"
[[ ${events[0]} == *"range=${older_sha}..${head_sha}"* ]] || fail "the full-suite green-to-red range must reach the main-red signal: ${events[0]}"
[[ ${events[0]} != *'secret assertion text'* ]] || fail 'log line leaked'
[[ ${events[0]} == *'engine/mac-autopilot/zf-main-ci.sh'* ]] || fail 'evidence must route to the engine repo'
jq -e --argjson now "$now" '.main_ci_runs_seen["zf:12"] == $now and .main_ci_runs_seen["zf:13"] == $now and (.main_ci_runs_seen | has("zf:8") | not)' <<<"$STATE_JSON" >/dev/null \
  || fail 'only current-head failures must be recorded as seen'
grep -Fq "head_sha=$head_sha" "$API_CALLS" || fail 'run lookup must be scoped to the main head SHA'
if grep -Fq 'page=2' "$API_CALLS"; then fail 'run lookup must stay within one bounded page'; fi

events=(); zf_main_ci_scan
((${#events[@]} == 0)) || fail 'reported head runs must not re-file'

MAIN_HEAD=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee STATE_JSON='{"main_ci_runs_seen":{}}' events=(); : >"$API_CALLS"
zf_main_ci_scan
((${#events[@]} == 0)) || fail "a failure on an older head must not emit an incident: ${events[*]}"
grep -Fq 'head_sha=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee' "$API_CALLS" || fail 'the new main head must be queried directly'
if grep -Fq 'page=2' "$API_CALLS"; then fail 'head-specific run lookup must stay within one page'; fi
echo "zf-main-ci.test.sh: ok"
