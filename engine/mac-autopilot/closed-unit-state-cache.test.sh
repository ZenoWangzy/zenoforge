#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

engine_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
SCHEDULER_SCOPE_LIB_DIR="$engine_dir/engine/lib.d"
source "$engine_dir/engine/mac-autopilot/scheduler.d/lib-bridge.sh"
source "$engine_dir/engine/mac-autopilot/scheduler.d/locks-views.sh"
scheduler_scope_lib gh-key-cache
source "$engine_dir/engine/lib.d/guarded-write.sh"
coord_assert_write_scope() { :; }
reject_native_auto_merge() { :; }

fail() { echo "closed-unit-state-cache.test.sh: $*" >&2; exit 1; }
jqf() { jq "$@"; }
unit_field() { printf '7\n'; }
closed_unit_state_read() { printf '%s\n' '{"state":"on-hold","hold":{"holder":"scheduler-stop-loss"}}'; }

REPO=fixture/repo
DRY_RUN=0
GH_KEY_CACHE_REPO="$REPO"
GH_KEY_CACHE_DIR="$test_env_root/issue-state-cache"
GH_CALLS="$test_env_root/issue-state-calls"
FAKE_ISSUE_STATE=open
: > "$GH_CALLS"

gh() {
  if [[ "$*" == "issue reopen 7 --repo $REPO" ]]; then FAKE_ISSUE_STATE=open; return 0; fi
  [[ "$*" == "api repos/$REPO/issues/7 --jq .state" ]] || fail "unexpected gh call: $*"
  printf 'call\n' >> "$GH_CALLS"
  printf '%s\n' "$FAKE_ISSUE_STATE"
}

issue_state_calls() { wc -l < "$GH_CALLS" | tr -d ' '; }

for _ in 1 2 3; do
  closed_unit_stop_loss_open unit apply false || fail 'open stop-loss issue was not accepted'
done
[[ "$(issue_state_calls)" == 1 ]] || fail 'three reads did not share one REST call'
printf 'issue-state-calls=%s\n' "$(issue_state_calls)"

gh_issue_state_invalidate "$REPO" 7
closed_unit_stop_loss_open unit apply false || fail 'invalidated open state was not accepted'
[[ "$(issue_state_calls)" == 2 ]] || fail 'invalidation did not cause a new REST call'
printf 'issue-state-calls=%s\n' "$(issue_state_calls)"

gh_issue_state_invalidate "$REPO" 7
FAKE_ISSUE_STATE=weird
if closed_unit_stop_loss_open unit apply false; then fail 'invalid issue state was accepted'; else rc=$?; fi
[[ "$rc" == 2 && "$(issue_state_calls)" == 3 ]] || fail 'invalid issue state did not return 2 after one REST call'
if closed_unit_stop_loss_open unit apply false; then fail 'invalid issue state was accepted from cache'; else rc=$?; fi
[[ "$rc" == 2 && "$(issue_state_calls)" == 4 ]] || fail 'invalid issue state was cached or did not return 2'

FAKE_ISSUE_STATE=closed
if closed_unit_stop_loss_open unit apply false; then fail 'closed issue was accepted as open'; else rc=$?; fi
[[ "$rc" == 1 && "$(issue_state_calls)" == 5 ]] || fail 'closed issue state was not read'
FAKE_ISSUE_STATE=open
guarded_write gh issue reopen 7 --repo "$REPO"
closed_unit_stop_loss_open unit apply false || fail 'guarded reopen did not invalidate the issue state'
[[ "$(issue_state_calls)" == 6 ]] || fail 'guarded reopen left the closed issue state cached'
