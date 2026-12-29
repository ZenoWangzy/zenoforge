#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/." && pwd -P)/test-env.sh"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$SCRIPT_DIR/run-triage.test.sh"

test_triage_handoff_close_guard() {
  export FAKE_TRIAGE_STRUCTURED="$(verdict wontfix P1 L1 | jq '.notes_md = "The remaining switch passes to another owner."')"
  run_once "$RAW_BODY"
  assert_eq "handoff close without a follow-up exits cleanly" 0 "$RUN_STATUS"
  assert_contains "natural-language handoff without Follow-up leaves the close unchanged" "$GH_LOG_CONTENT" "issue close $N"
  assert_not_contains "natural-language handoff does not read a guessed follow-up" "$GH_LOG_CONTENT" "issue view"

  export FAKE_TRIAGE_FOLLOWUP_NUMBER=920001
  export FAKE_TRIAGE_FOLLOWUP_STATE=OPEN
  export FAKE_TRIAGE_STRUCTURED="$(verdict wontfix P1 L1 | jq '.notes_md = "The remaining switch belongs to another owner.\nFollow-up: #920001"')"
  run_once "$RAW_BODY"
  assert_contains "triage permits a handoff to a named open issue" "$GH_LOG_CONTENT" "issue close $N"
  assert_contains "triage checks the named follow-up issue state" "$GH_LOG_CONTENT" "issue view 920001"

  export FAKE_TRIAGE_FOLLOWUP_NUMBER=920002
  export FAKE_TRIAGE_FOLLOWUP_STATE=CLOSED
  export FAKE_TRIAGE_STRUCTURED="$(verdict wontfix P1 L1 | jq '.notes_md = "The remaining switch belongs to another owner.\nFollow-up: #920002"')"
  run_once "$RAW_BODY"
  assert_not_contains "triage refuses a handoff to a closed issue" "$GH_LOG_CONTENT" "issue close $N"
  assert_eq "closed follow-up refusal returns to needs-triage" needs-triage "$(echo "$STATE_CONTENT" | jq -r '.state')"

  unset FAKE_TRIAGE_FOLLOWUP_NUMBER FAKE_TRIAGE_FOLLOWUP_STATE
  export FAKE_TRIAGE_STRUCTURED="$(verdict wontfix P1 L1 | jq '.notes_md = "Done by #456"')"
  run_once "$RAW_BODY"
  assert_contains "ordinary Done by reference does not block a close" "$GH_LOG_CONTENT" "issue close $N"
  assert_not_contains "ordinary Done by reference does not trigger a follow-up read" "$GH_LOG_CONTENT" "issue view 456"

  local many_refs number followup_status
  many_refs=""
  for number in {1..21}; do many_refs+=$'\nFollow-up: #'"$number"; done
  if issue_close_has_open_followup example-maintainer/example-repo "" "$many_refs"; then
    followup_status=0
  else
    followup_status=$?
  fi
  assert_eq "too many references fail closed without unbounded API reads" 2 "$followup_status"
}

test_triage_handoff_close_guard
exit "$FAILED"
