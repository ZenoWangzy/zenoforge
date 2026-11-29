#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
SWEEP_SRC="$SCRIPT_DIR/sweep-parked-backlog.sh"
source "$SWEEP_SRC"

STATE_DIR="$AGENT_HOME/state"
REPO=test/repo
export REPO
TRANSITIONS="$AGENT_HOME/transitions"
ADVISOR_CALLS="$AGENT_HOME/advisor-calls"
COMMENTS="$AGENT_HOME/comments"
mkdir -p "$STATE_DIR"
touch "$TRANSITIONS" "$ADVISOR_CALLS" "$COMMENTS"
printf '{"attempts":0}\n' > "$(state_file 102)"
printf '{"attempts":1}\n' > "$(state_file 103)"
printf '{"attempts":1}\n' > "$(state_file 104)"

gh() {
  case "$1 ${2:-}" in
    'issue list') printf '%s\n' 101 102 103 104 105 106 107 ;;
    'issue view')
      case "${3:-}" in
        105) printf '%s\n' '{"state":"CLOSED","labels":[{"name":"ready-for-human"}]}' ;;
        106) printf '%s\n' '{"state":"OPEN","labels":[{"name":"ready-for-human"},{"name":"on-hold"}]}' ;;
        107) printf '%s\n' '{"state":"OPEN","labels":[]}' ;;
        *) printf '%s\n' '{"state":"OPEN","labels":[{"name":"ready-for-human"}]}' ;;
      esac ;;
    *) return 1 ;;
  esac
}
ensure_state_labels() { :; }
is_on_hold() { [ "$1" = 104 ]; }
coord_with_ticket() { shift 2; "$@"; }
issue_transition() { printf '%s\t%s\n' "$1" "$2" >> "$TRANSITIONS"; }
route_to_advisor() {
  printf '%s\t%s\n' "$1" "$2" >> "$ADVISOR_CALLS"
  ISSUE_VERDICT_GUARD_SKIPPED=0
  export ISSUE_VERDICT_GUARD_SKIPPED
}
guarded_issue_comment() { printf '%s\t%s\n' "$1" "$2" >> "$COMMENTS"; }

assert_case() {
  local name="$1" condition="$2"
  if [ "$condition" = 1 ]; then
    printf 'ok - %s\n' "$name"
  else
    printf 'not ok - %s\n' "$name"
    FAILED=1
  fi
}

FAILED=0
RUN_OUTPUT="$(sweep_parked_backlog 2>&1)"
assert_case 'no state file routes to needs-triage' \
  "$(grep -Fxq $'101\tneeds-triage' "$TRANSITIONS" && grep -Fq '没有状态文件' "$COMMENTS" && echo 1 || echo 0)"
assert_case 'attempts=0 routes to needs-triage' \
  "$(grep -Fxq $'102\tneeds-triage' "$TRANSITIONS" && grep -Fq 'attempts=0' "$COMMENTS" && echo 1 || echo 0)"
assert_case 'attempts>=1 routes to the advisor' \
  "$(grep -Fxq $'103\tready-for-human' "$ADVISOR_CALLS" && ! grep -Fxq $'103\tneeds-triage' "$TRANSITIONS" && echo 1 || echo 0)"
assert_case 'on-hold ticket is left untouched' \
  "$( ! grep -Fq $'104\t' "$TRANSITIONS" "$ADVISOR_CALLS" "$COMMENTS" && echo 1 || echo 0)"
assert_case 'closed stale candidate is left untouched' \
  "$( ! grep -Fq $'105\t' "$TRANSITIONS" "$ADVISOR_CALLS" "$COMMENTS" && echo 1 || echo 0)"
assert_case 'candidate that gained on-hold is left untouched' \
  "$( ! grep -Fq $'106\t' "$TRANSITIONS" "$ADVISOR_CALLS" "$COMMENTS" && echo 1 || echo 0)"
assert_case 'candidate that lost ready-for-human is left untouched' \
  "$( ! grep -Fq $'107\t' "$TRANSITIONS" "$ADVISOR_CALLS" "$COMMENTS" && echo 1 || echo 0)"

printf '%s\n' "$RUN_OUTPUT" | grep -q 'on-hold' || FAILED=1
exit "$FAILED"
