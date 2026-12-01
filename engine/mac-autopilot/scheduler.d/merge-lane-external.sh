#!/usr/bin/env bash
source "$(dirname -- "${BASH_SOURCE[0]}")/../../lib.d/transport.sh"
merge_lane_external_done() {
  local id="$1" pr="$2" ready="$3" pre_merge_sha="$4" approved="$5" pstate merge_sha
  pstate="$(gh pr view "$pr" --json state --jq .state 2>/dev/null || true)"
  case "$pstate" in
    MERGED)
      merge_sha="$(gh pr view "$pr" --json mergeCommit --jq '.mergeCommit.oid // empty' 2>/dev/null)"; [[ "$merge_sha" =~ $SHA_RE ]] || merge_sha=""
      set_unit "$id" "$(hist merged "merged outside this pass; main CI verifies ${merge_sha:-the merge}") | (.stage=\"merged\") | $(awaiting_release_mark "$pr")"
      risk_tiered_review_record_escape "$ready" "$pre_merge_sha" "$approved" || say "risk-tiered-review: escape invalidation deferred PR#$pr"
      merge_lane_awaiting_release "$ready" "$pr"
      say "unit=$id PR#$pr already merged outside this pass; recorded, no merge attempted" ;;
    CLOSED)
      set_unit "$id" "$(hist pr-closed "outside the merge lane") | .stage=\"closed\""
      say "unit=$id PR#$pr already closed; left the merge lane" ;;
    *) return 1 ;;
  esac
  return 0
}
