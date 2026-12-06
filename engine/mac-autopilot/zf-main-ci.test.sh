#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
fail() { echo "zf-main-ci.test.sh: $*" >&2; exit 1; }
source "$here/../lib.d/ci-checks.sh"; source "$here/zf-main-ci.sh"

RUNS='[{"databaseId":11,"workflowName":"engine-tests","conclusion":"","headSha":"dddddddddddddddddddddddddddddddddddddddd","createdAt":"2026-11-05T13:40:00Z","updatedAt":"2026-11-05T13:40:00Z"},
 {"databaseId":10,"workflowName":"engine-tests","conclusion":"success","headSha":"cccccccccccccccccccccccccccccccccccccccc","createdAt":"2026-11-05T13:30:00Z","updatedAt":"2026-11-05T13:35:00Z"},
 {"databaseId":8,"workflowName":"engine-tests","conclusion":"failure","headSha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","createdAt":"2026-11-05T13:10:00Z","updatedAt":"2026-11-05T13:41:00Z"},
 {"databaseId":7,"workflowName":"cli-tests","conclusion":"failure","headSha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","createdAt":"2026-11-05T13:15:00Z"},
 {"databaseId":6,"workflowName":"engine-tests","conclusion":"failure","headSha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","createdAt":"2026-11-05T13:00:00Z","updatedAt":"2026-11-05T13:42:00Z"},
 {"databaseId":9,"workflowName":"engine-tests","conclusion":"failure","headSha":"ffffffffffffffffffffffffffffffffffffffff","createdAt":"2026-10-01T00:00:00Z"}]'
LOG=$'suites (2)\tRun\t2026-11-05T13:40:00Z FAIL engine/x.test.sh rc=1\nsuites (2)\tRun\t2026-11-05T13:40:00Z     not ok - secret assertion text\n'
ENGINE_FAILURES="$(jq -c '[.[] | select(.workflowName == "engine-tests" and .conclusion == "failure")]' <<<"$RUNS")"
CLI_FAILURES="$(jq -c '[.[] | select(.workflowName == "cli-tests" and .conclusion == "failure")]' <<<"$RUNS")"
LATE_ENGINE_FAILURE='{"databaseId":99,"workflowName":"engine-tests","conclusion":"failure","headSha":"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee","createdAt":"2026-11-05T12:00:00Z"}'
OLD_ENGINE_FAILURE='{"databaseId":9,"workflowName":"engine-tests","conclusion":"failure","headSha":"ffffffffffffffffffffffffffffffffffffffff","createdAt":"2026-10-01T00:00:00Z"}'
CROWDED_ALL_RUNS="$(jq -cn --argjson late "$LATE_ENGINE_FAILURE" '[range(0;100) as $i | {databaseId:(100+$i),workflowName:"engine-tests",conclusion:"failure",headSha:"dddddddddddddddddddddddddddddddddddddddd",createdAt:(("2026-11-05T14:00:00Z" | fromdateiso8601) + ((99-$i)*60) | gmtime | strftime("%Y-%m-%dT%H:%M:%SZ")),updatedAt:"2026-11-05T16:00:00Z"}] + [$late | .updatedAt="2026-11-05T16:30:00Z"]')"
CROWDED_RUNS="$(jq -c '.[0:100]' <<<"$CROWDED_ALL_RUNS")"
API_CALLS="$TMPDIR/zf-main-ci-api-calls"
gh_timeout() {
  if [[ $4 == run && $5 == list ]]; then
    local workflow='' status='' limit=20
    while (($#)); do
      case "$1" in
        --workflow) workflow=$2; shift 2 ;;
        --status) status=$2; shift 2 ;;
        --limit) limit=$2; shift 2 ;;
        *) shift ;;
      esac
    done
    jq -c --arg wf "$workflow" --arg status "$status" --argjson limit "$limit" \
      '[.[] | select(.workflowName == $wf and .conclusion == $status)] | sort_by(.createdAt // "") | reverse | .[:$limit]' <<<"$RUNS"
  elif [[ $4 == api && $5 == */actions/workflows/*/runs\?* ]]; then
    local workflow page
    workflow="${5#*actions/workflows/}"; workflow="${workflow%%/runs*}"; workflow="${workflow%.yml}"
    page="${5##*page=}"; page="${page%%&*}"
    printf '%s\n' "$5" >>"$API_CALLS"
    jq -c --arg wf "$workflow" --argjson page "$page" \
      '[.[] | select(.workflowName == $wf and .conclusion == "failure")] | sort_by(.createdAt // "") | reverse as $runs | {workflow_runs:($runs[((($page-1)*100)):($page*100)] | map({id:.databaseId,name:.workflowName,conclusion,head_sha:.headSha,created_at:.createdAt,updated_at:.updatedAt}))}' <<<"$RUNS"
  else
    echo "$LOG"
  fi
}
events=(); add_event() { events+=("$1|$2|$3|$4"); }
NOW=1793901600
ENGINE_INCIDENT_REPO=o/r now=$NOW STATE_JSON='{"main_ci_runs_seen":{}}'

zf_main_ci_scan
((${#events[@]} == 2)) || fail "want both older red runs, got ${#events[@]}: ${events[*]:-none}"
seen_b=false seen_a=false
for event in "${events[@]}"; do
  if [[ $event == 'high|zf-main-red:bbbbbbbbbbbb|'* ]]; then
    seen_b=true
    [[ $event == *'engine-tests: engine/x.test.sh'* ]] || fail "test name missing: $event"
    [[ $event != *'secret assertion text'* ]] || fail 'log line leaked'
    [[ $event == *'engine/mac-autopilot/zf-main-ci.sh'* ]] || fail 'evidence must route to the engine repo'
  elif [[ $event == 'high|zf-main-red:aaaaaaaaaaaa|'* ]]; then
    seen_a=true
  fi
done
[[ $seen_b == true && $seen_a == true ]] || fail "missing a red SHA incident: ${events[*]}"
jq -e --argjson now "$NOW" '.main_ci_runs_seen["zf:8"] == $now and .main_ci_runs_seen["zf:6"] == $now and .main_ci_runs_seen["zf:7"] == $now' <<<"$STATE_JSON" >/dev/null \
  || fail 'both older red runs must be recorded as seen'

events=(); zf_main_ci_scan; ((${#events[@]} == 0)) || fail 'a reported run must not re-file'
[[ $(jq 'length' <<<"$CROWDED_RUNS") == 100 && $(jq -r '.[100].databaseId' <<<"$CROWDED_ALL_RUNS") == 99 ]] \
  || fail 'crowded fixture must put the late engine failure after 100 newer failures'
RUNS="$CROWDED_ALL_RUNS" STATE_JSON='{"main_ci_runs_seen":{}}' events=(); : >"$API_CALLS"
zf_main_ci_scan
((${#events[@]} == 2)) || fail "want the late engine failure reported after 100 newer failures, got ${#events[@]}: ${events[*]:-none}"
late_events=0
for event in "${events[@]}"; do
  if [[ $event == 'high|zf-main-red:eeeeeeeeeeee|'* ]]; then ((late_events+=1)); fi
done
((late_events == 1)) || fail "want the late engine failure reported once: ${events[*]}"
grep -Fq 'page=2' "$API_CALLS" || fail 'the scan must fetch the page after 100 newer failures'
jq -e --argjson now "$NOW" '.main_ci_runs_seen["zf:99"] == $now' <<<"$STATE_JSON" >/dev/null \
  || fail 'the late engine run must be recorded as seen'
events=(); : >"$API_CALLS"; zf_main_ci_scan
((${#events[@]} == 0)) || fail 'a late run must not re-file after it is seen'
if grep -Fq 'page=2' "$API_CALLS"; then fail 'the scan must stop when it reaches a seen run'; fi

RUNS="[$OLD_ENGINE_FAILURE]" STATE_JSON='{"main_ci_runs_seen":{}}' events=()
zf_main_ci_scan
((${#events[@]} == 0)) || fail "an old unseen failure must not emit an incident: ${events[*]}"
jq -e '(.main_ci_runs_seen | has("zf:9")) | not' <<<"$STATE_JSON" >/dev/null \
  || fail 'an old unseen failure must not be recorded as seen'
echo "zf-main-ci.test.sh: ok"
