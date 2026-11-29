#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-lib-helpers.sh"
source "$SCRIPT_DIR/lib.d/hold-comment-review.sh"

export REPO=example/repo
AUTOPILOT_PAUSE_FILE="$AGENT_HOME/target-pause"
export AUTOPILOT_PAUSE_FILE
hold_comments_fixture="$AGENT_HOME/hold-comments.json"
writes="$AGENT_HOME/hold-writes"
inbox="$AGENT_HOME/hold-inbox"
reference_state=open
old="$(date -u -d '2 days ago' +%FT%TZ)"
jq -cn --arg old "$old" '[{id:101,created_at:$old,body:"HOLD: the target factory is paused. Re-run when it resumes."}]' > "$hold_comments_fixture"
: > "$writes"
: > "$inbox"
gh() {
  case "$1:$2" in
    search:issues) printf '%s\n' '[{"number":501}]' ;;
    api:--paginate) jq -c '[.]' "$hold_comments_fixture" ;;
    api:repos/example/repo/issues/501) printf '%s\n' '{"number":501,"state":"open","labels":[]}' ;;
    api:repos/example/repo/issues/777) jq -cn --arg state "$reference_state" '{number:777,state:$state}' ;;
    issue:comment)
      printf '%s\n' "$3" >> "$writes"
      cp "${!#}" "$AGENT_HOME/latest-comment"
      jq --rawfile body "$AGENT_HOME/latest-comment" --arg now "$(date -u +%FT%TZ)" '. + [{id:102,created_at:$now,body:$body}]' "$hold_comments_fixture" > "$hold_comments_fixture.next"
      mv "$hold_comments_fixture.next" "$hold_comments_fixture"
      ;;
    *) return 1 ;;
  esac
}
supervisor_inbox_append_once() { printf '%s\n' "$2" >> "$inbox"; }

touch "$AUTOPILOT_PAUSE_FILE"
hold_comment_review_sweep
assert_eq 'a paused condition is not reported clear' 0 "$(wc -l < "$writes" | tr -d ' ')"
assert_contains 'an old hold without a recheck reaches head-watch' "$(cat "$AGENT_HOME/logs/head-watch.alerts")" 'HOLD-RECHECK-OVERDUE issue=#501'
assert_contains 'an overdue hold is sent for review' "$(cat "$inbox")" 'issue=#501'

unlink "$AUTOPILOT_PAUSE_FILE"
hold_comment_review_sweep
assert_eq 'a cleared hold gets one result comment' 1 "$(wc -l < "$writes" | tr -d ' ')"
assert_eq 'the recheck comments on the held issue' 501 "$(cat "$writes")"
assert_contains 'the result records the date' "$(cat "$AGENT_HOME/latest-comment")" "$(date -u +%F)"
assert_contains 'the result identifies the cleared condition' "$(cat "$AGENT_HOME/latest-comment")" 'factory is no longer paused'
hold_comment_review_sweep
assert_eq 'the same cleared hold is not commented twice' 1 "$(wc -l < "$writes" | tr -d ' ')"

jq -cn --arg old "$old" --arg now "$(date -u +%FT%TZ)" '[{id:201,created_at:$old,body:"Triage: HOLD. Waiting for the approval window."},{id:202,created_at:$now,body:"HOLD-CLEARED: the approval window opened."}]' > "$hold_comments_fixture"
: > "$writes"
: > "$inbox"
hold_comment_review_sweep
assert_eq 'an explicit clearing event rechecks another named condition' 1 "$(wc -l < "$writes" | tr -d ' ')"
assert_contains 'the recheck records the clearing evidence' "$(cat "$AGENT_HOME/latest-comment")" 'approval window opened'
assert_contains 'a reported clearing is distinguished from a verified signal' "$(cat "$inbox")" 'status=reported-comment-202'

jq -cn --arg old "$old" '[{id:301,created_at:$old,body:"HOLD: waiting for the approval window."}]' > "$hold_comments_fixture"
: > "$inbox"
hold_comment_review_sweep
assert_contains 'an overdue unrecognized condition is scheduled for review' "$(cat "$inbox")" 'issue=#501'

jq -cn --arg old "$old" '[{id:401,created_at:$old,body:"HOLD: until #777 is closed"}]' > "$hold_comments_fixture"
: > "$writes"
hold_comment_review_sweep
assert_eq 'an open dependency does not clear a hold' 0 "$(wc -l < "$writes" | tr -d ' ')"
reference_state=closed
hold_comment_review_sweep
assert_eq 'a closed dependency triggers a dated recheck' 1 "$(wc -l < "$writes" | tr -d ' ')"
assert_contains 'the dependency result is recorded' "$(cat "$AGENT_HOME/latest-comment")" '#777 is closed'

recent="$(date -u -d '1 hour ago' +%FT%TZ)"
jq -cn --arg old "$old" --arg recent "$recent" '[{id:501,created_at:$old,body:"HOLD: waiting for the approval window."},{id:502,created_at:$recent,body:"Hold re-check: the approval window is still pending."}]' > "$hold_comments_fixture"
: > "$inbox"
hold_comment_review_sweep
assert_eq 'a recent recheck does not raise another review request' 0 "$(wc -l < "$inbox" | tr -d ' ')"

lib_case_exit
