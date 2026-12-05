#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
fail() { echo "zf-main-ci.test.sh: $*" >&2; exit 1; }
source "$here/../lib.d/ci-checks.sh"; source "$here/zf-main-ci.sh"

RUNS='[{"databaseId":11,"workflowName":"engine-tests","conclusion":"","headSha":"dddddddddddddddddddddddddddddddddddddddd","createdAt":"2026-11-05T13:40:00Z","updatedAt":"2026-11-05T13:40:00Z"},
 {"databaseId":10,"workflowName":"engine-tests","conclusion":"success","headSha":"cccccccccccccccccccccccccccccccccccccccc","createdAt":"2026-11-05T13:30:00Z","updatedAt":"2026-11-05T13:35:00Z"},
 {"databaseId":8,"workflowName":"engine-tests","conclusion":"failure","headSha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","createdAt":"2026-11-05T13:10:00Z","updatedAt":"2026-11-05T13:41:00Z"},
 {"databaseId":7,"workflowName":"cli-tests","conclusion":"success","headSha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},
 {"databaseId":6,"workflowName":"engine-tests","conclusion":"failure","headSha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","createdAt":"2026-11-05T13:00:00Z","updatedAt":"2026-11-05T13:42:00Z"}]'
LOG=$'suites (2)\tRun\t2026-11-05T13:40:00Z FAIL engine/x.test.sh rc=1\nsuites (2)\tRun\t2026-11-05T13:40:00Z     not ok - secret assertion text\n'
gh_timeout() { if [[ $4 == run && $5 == list ]]; then echo "$RUNS"; else echo "$LOG"; fi; }
events=(); add_event() { events+=("$1|$2|$3|$4"); }
ENGINE_INCIDENT_REPO=o/r now=100 STATE_JSON='{"main_ci_runs_seen":{}}'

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
jq -e '.main_ci_runs_seen["zf:8"] == 100 and .main_ci_runs_seen["zf:6"] == 100' <<<"$STATE_JSON" >/dev/null \
  || fail 'both older red runs must be recorded as seen'

events=(); zf_main_ci_scan; ((${#events[@]} == 0)) || fail 'a reported run must not re-file'
echo "zf-main-ci.test.sh: ok"
