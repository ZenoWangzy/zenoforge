#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=./lib.sh
source "$SCRIPT_DIR/lib.sh"

route_unmeasured_issue_to_triage() {
  local n="$1" reason="$2" issue_snapshot skip_reason=""
  ISSUE_VERDICT_GUARD_SKIPPED=0
  if ! issue_snapshot="$(gh issue view "$n" --repo "$REPO" --json state,labels 2>/dev/null)"; then
    skip_reason="could not verify current issue state and labels"
  elif ! issue_verdict_snapshot_guard "$n" "$issue_snapshot"; then
    skip_reason="$ISSUE_VERDICT_GUARD_REASON"
  elif ! jq -e '(.labels | map(.name)) as $names | ($names | index("ready-for-human")) != null and ($names | index("on-hold")) == null' <<< "$issue_snapshot" >/dev/null 2>&1; then
    skip_reason="issue labels no longer qualify for triage"
  fi
  if [ -n "$skip_reason" ]; then
    ISSUE_VERDICT_GUARD_SKIPPED=1
    echo "sweep: #$n -- $skip_reason; skipping stale triage" >&2
    return 0
  fi
  issue_transition "$n" needs-triage ready-for-human-unmeasured || return 1
  guarded_issue_comment "$n" "$BOT_DISCLAIMER
这张票仍带有 ready-for-human，但 $reason。现在转回 needs-triage，让流水线先评估范围，再决定是否确实太大。"
}

sweep_parked_backlog() {
  ensure_state_labels

  local n state_path attempts reason routed=0 triaged=0 left_on_hold=0
  for n in $(gh issue list --repo "$REPO" --limit 1000 --label ready-for-human --state open \
      --json number -q '.[].number'); do
    if is_on_hold "$n"; then
      echo "sweep: #$n -- on-hold, leaving untouched" >&2
      left_on_hold=$((left_on_hold + 1))
      continue
    fi
    state_path="$(state_file "$n")"
    if [ ! -f "$state_path" ]; then
      attempts=0
      reason="没有状态文件，因此尚无已记录的实现尝试"
    else
      attempts="$(state_attempts "$n")"
      if [ "$attempts" -ge 1 ]; then
        echo "sweep: #$n -- attempts=$attempts, routing to needs-advisor" >&2
        coord_with_ticket "issue-$n" -- route_to_advisor "$n" ready-for-human
        [ "$ISSUE_VERDICT_GUARD_SKIPPED" != "1" ] || continue
        coord_with_ticket "issue-$n" -- guarded_issue_comment "$n" "$BOT_DISCLAIMER
这张票已经被实际派发过（attempts=${attempts}），说明它曾经进入流水线。按现有规则转给顾问重新判一次去向。"
        routed=$((routed + 1))
        continue
      fi
      reason="attempts=0，尚无已记录的实现尝试"
    fi
    echo "sweep: #$n -- $reason; routing to needs-triage" >&2
    coord_with_ticket "issue-$n" -- route_unmeasured_issue_to_triage "$n" "$reason"
    [ "$ISSUE_VERDICT_GUARD_SKIPPED" != "1" ] || continue
    triaged=$((triaged + 1))
  done

  echo "sweep: done -- triaged=$triaged, routed=$routed, left(on-hold)=$left_on_hold" >&2
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  sweep_parked_backlog "$@"
fi
