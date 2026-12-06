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
CROWDED_ALL_RUNS="$(jq -cn --argjson late "$LATE_ENGINE_FAILURE" '[range(0;20) as $i | {databaseId:(100+$i),workflowName:("other-"+($i|tostring)),conclusion:"success",headSha:"dddddddddddddddddddddddddddddddddddddddd",createdAt:"2026-11-05T14:00:00Z"}] + [$late]')"
CROWDED_RUNS="$(jq -c '.[0:20]' <<<"$CROWDED_ALL_RUNS")"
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
    if [[ ($workflow == engine-tests || $workflow == cli-tests) && $status == failure ]]; then
      jq -c --arg wf "$workflow" --argjson limit "$limit" \
        '[.[] | select(.workflowName == $wf and .conclusion == "failure")] | sort_by(.createdAt // "") | reverse | .[:$limit]' <<<"$RUNS"
    elif [[ $workflow == engine-tests || $workflow == cli-tests ]]; then
      echo '[]'
    else
      echo "$RUNS"
    fi
  else
    echo "$LOG"
  fi
}
events=(); add_event() { events+=("$1|$2|$3|$4"); }
NOW=1793887200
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
[[ $(jq 'length' <<<"$CROWDED_RUNS") == 20 && $(jq -r '.[20].workflowName' <<<"$CROWDED_ALL_RUNS") == engine-tests ]] \
  || fail 'crowded fixture must put the late engine failure after 20 newer runs'
RUNS="$CROWDED_ALL_RUNS" STATE_JSON='{"main_ci_runs_seen":{}}' events=()
zf_main_ci_scan
((${#events[@]} == 1)) || fail "want the late engine failure reported after 20 newer runs, got ${#events[@]}: ${events[*]:-none}"
[[ ${events[0]} == 'high|zf-main-red:eeeeeeeeeeee|'* ]] || fail "wrong incident for the late engine failure: ${events[0]}"
jq -e --argjson now "$NOW" '.main_ci_runs_seen["zf:99"] == $now' <<<"$STATE_JSON" >/dev/null \
  || fail 'the late engine run must be recorded as seen'

ENGINE_FAILURES="[$OLD_ENGINE_FAILURE]" STATE_JSON='{"main_ci_runs_seen":{}}' events=()
zf_main_ci_scan
((${#events[@]} == 0)) || fail "an old unseen failure must not emit an incident: ${events[*]}"
jq -e '(.main_ci_runs_seen | has("zf:9")) | not' <<<"$STATE_JSON" >/dev/null \
  || fail 'an old unseen failure must not be recorded as seen'
echo "zf-main-ci.test.sh: ok"
