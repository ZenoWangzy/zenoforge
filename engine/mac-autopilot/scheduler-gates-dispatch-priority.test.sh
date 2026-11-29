#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

ENGINE_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
source "$ENGINE_ROOT/engine/mac-autopilot/scheduler.d/stop-loss.sh"

jqf() { jq "$@"; }
UNITS="$test_env_root/units.json"
CFG='{"intake_priority":{"teammate_pr_authors":["other"],"reporter_label":"other"}}'
STARTED_WIP_STAGES='[]'
DISPATCH_PRIORITY_ORDER='["hotfix","opt","normal"]'
DISPATCH_FIRST_ISSUES='[]'

jq -n '{units:[
  {id:"issue-1",issue:1,stage:"implement-pending",labels:["priority:normal"]},
  {id:"issue-2",issue:2,stage:"implement-pending",labels:["reporter:miuco"]},
  {id:"pr-1",pr:1,stage:"review-pending",author:{login:"shiyao731"}},
  {id:"issue-3",issue:3,stage:"implement-pending",labels:["hotfix"]},
  {id:"issue-4",issue:4,stage:"implement-pending",labels:["bug","priority:top"]}
]}' > "$UNITS"
expected='issue-3,pr-1,issue-2,issue-4,issue-1'
actual="$(dispatch_order | jq -sr '[.[].id] | join(",")')"
printf 'expected: %s\nactual:   %s\n' "$expected" "$actual"
[[ "$actual" == "$expected" ]]
