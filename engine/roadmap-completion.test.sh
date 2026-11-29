#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-lib-helpers.sh"
source "$SCRIPT_DIR/lib.d/roadmap-completion.sh"

export REPO=example/repo
writes="$AGENT_HOME/roadmap-writes"
live_completed=4
: > "$writes"
gh() {
  case "$1:$2" in
    api:repos/example/repo/issues\?*)
      printf '%s\n' '[{"number":401,"state":"open","labels":[{"name":"roadmap-epic"}]},{"number":402,"state":"open","labels":[{"name":"roadmap-theme"}]},{"number":403,"state":"open","labels":[{"name":"roadmap-epic"}]},{"number":404,"state":"open","labels":[{"name":"other"}]}]'
      ;;
    api:repos/example/repo/issues/401)
      jq -cn --argjson completed "$live_completed" '{number:401,state:"open",labels:[{name:"roadmap-epic"}],sub_issues_summary:{total:4,completed:$completed}}'
      ;;
    api:repos/example/repo/issues/402)
      printf '%s\n' '{"number":402,"state":"open","labels":[{"name":"roadmap-theme"}],"sub_issues_summary":{"total":4,"completed":3}}'
      ;;
    api:repos/example/repo/issues/403)
      printf '%s\n' '{"number":403,"state":"open","labels":[{"name":"roadmap-epic"}],"sub_issues_summary":{"total":0,"completed":0}}'
      ;;
    issue:close)
      printf 'issue close %s \n' "$3" >> "$writes"
      printf '%s' "${!#}" > "$AGENT_HOME/roadmap-comment"
      ;;
    *) return 1 ;;
  esac
}

roadmap_completion_sweep
assert_eq 'only a fully completed nonempty container closes' 1 "$(wc -l < "$writes" | tr -d ' ')"
assert_contains 'the 4/4 container closes' "$(cat "$writes")" 'issue close 401 '
assert_contains 'the close comment reports the counts' "$(cat "$AGENT_HOME/roadmap-comment")" '4/4'
assert_not_contains 'a 3/4 container remains open' "$(cat "$writes")" 'issue close 402 '
assert_not_contains 'a 0/0 container remains open' "$(cat "$writes")" 'issue close 403 '
assert_not_contains 'a non-roadmap issue remains open' "$(cat "$writes")" 'issue close 404 '

live_completed=3
: > "$writes"
roadmap_completion_sweep
assert_eq 'a reopened child prevents closing a stale candidate' 0 "$(wc -l < "$writes" | tr -d ' ')"

lib_case_exit
