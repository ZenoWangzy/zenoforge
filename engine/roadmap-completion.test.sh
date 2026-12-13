#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-lib-helpers.sh"
source "$SCRIPT_DIR/lib.d/roadmap-completion.sh"

export REPO=example/repo
writes="$AGENT_HOME/roadmap-writes"
live_completed=4
graphql_failure=0
detail_reads="$AGENT_HOME/roadmap-detail-reads"
graphql_reads="$AGENT_HOME/roadmap-graphql-reads"
: > "$writes"
: > "$detail_reads"
: > "$graphql_reads"
gh() {
  case "$1:$2" in
    api:repos/example/repo/issues\?*)
      printf '%s\n' '[{"number":401,"state":"open","labels":[{"name":"roadmap-epic"}]},{"number":402,"state":"open","labels":[{"name":"roadmap-theme"}]},{"number":403,"state":"open","labels":[{"name":"roadmap-epic"}]},{"number":404,"state":"open","labels":[{"name":"other"}]}]'
      ;;
    api:repos/example/repo/issues/401)
      printf 'issue\n' >> "$detail_reads"
      jq -cn --argjson completed "$live_completed" '{number:401,state:"open",labels:[{name:"roadmap-epic"}],sub_issues_summary:{total:4,completed:$completed}}'
      ;;
    api:repos/example/repo/issues/402)
      printf 'issue\n' >> "$detail_reads"
      printf '%s\n' '{"number":402,"state":"open","labels":[{"name":"roadmap-theme"}],"sub_issues_summary":{"total":4,"completed":3}}'
      ;;
    api:repos/example/repo/issues/403)
      printf 'issue\n' >> "$detail_reads"
      printf '%s\n' '{"number":403,"state":"open","labels":[{"name":"roadmap-epic"}],"sub_issues_summary":{"total":0,"completed":0}}'
      ;;
    api:graphql)
      printf 'query\n' >> "$graphql_reads"
      [[ "$graphql_failure" == 0 ]] || return 1
      query=''
      for arg in "$@"; do case "$arg" in query=*) query="${arg#query=}" ;; esac; done
      python3 - "$query" "$live_completed" <<'PY'
import json
import re
import sys
repository = {}
for _, raw_number in re.findall(r'\bi([1-9][0-9]*):\s*issue\(number:\s*([1-9][0-9]*)\)', sys.argv[1]):
    number = int(raw_number)
    total, completed = {401: (4, int(sys.argv[2])), 402: (4, 3), 403: (0, 0)}.get(number, (0, 0))
    repository[f'i{number}'] = {'number': number, 'blockedBy': {'nodes': []}, 'subIssues': {'totalCount': total, 'nodes': []}, 'subIssuesSummary': {'total': total, 'completed': completed}}
print(json.dumps({'data': {'repository': repository}}, separators=(',', ':')))
PY
      ;;
    issue:close)
      printf 'issue close %s \n' "$3" >> "$writes"
      printf '%s' "${!#}" > "$AGENT_HOME/roadmap-comment"
      ;;
    *) return 1 ;;
  esac
}

roadmap_completion_sweep
assert_eq 'only complete roadmap candidates receive a detail read' 1 "$(wc -l < "$detail_reads" | tr -d ' ')"
assert_eq 'roadmap candidates share one summary query' 1 "$(wc -l < "$graphql_reads" | tr -d ' ')"
assert_eq 'only a fully completed nonempty container closes' 1 "$(wc -l < "$writes" | tr -d ' ')"
assert_contains 'the 4/4 container closes' "$(cat "$writes")" 'issue close 401 '
assert_contains 'the close comment reports the counts' "$(cat "$AGENT_HOME/roadmap-comment")" '4/4'
assert_not_contains 'a 3/4 container remains open' "$(cat "$writes")" 'issue close 402 '
assert_not_contains 'a 0/0 container remains open' "$(cat "$writes")" 'issue close 403 '
assert_not_contains 'a non-roadmap issue remains open' "$(cat "$writes")" 'issue close 404 '

live_completed=3
: > "$writes"
: > "$detail_reads"
: > "$graphql_reads"
roadmap_completion_sweep
assert_eq 'a reopened child prevents closing a stale candidate' 0 "$(wc -l < "$writes" | tr -d ' ')"
assert_eq 'incomplete roadmap candidates need no detail reads' 0 "$(wc -l < "$detail_reads" | tr -d ' ')"
assert_eq 'reopened completion uses one summary query' 1 "$(wc -l < "$graphql_reads" | tr -d ' ')"

graphql_failure=1
: > "$writes"
: > "$detail_reads"
: > "$graphql_reads"
roadmap_completion_sweep
assert_eq 'an unavailable summary query defers detail reads' 0 "$(wc -l < "$detail_reads" | tr -d ' ')"
assert_eq 'an unavailable summary query is attempted once' 1 "$(wc -l < "$graphql_reads" | tr -d ' ')"
assert_eq 'an unavailable summary query does not close roadmaps' 0 "$(wc -l < "$writes" | tr -d ' ')"

lib_case_exit
