#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

source "$MAC_AUTOPILOT_ENV_ROOT/engine/mac-autopilot/supply-cut-runner.sh"

fail() { echo "supply-cut-continuation.test.sh: $*" >&2; exit 1; }
fixture="$test_env_root/supply-cut-continuation"
mkdir -p "$fixture/root"
fixture_repo='example-owner/engine-fixture'
fixture_epic=1521
fixture_parent=100
plan="$fixture/plan.json"
calls="$fixture/calls"
writes="$fixture/writes"
scenario=existing

jq -cn --arg body $'## Why\nAdd acceptance coverage for supply cut filing.\n\n## Acceptance criteria\n- [ ] A proposal is filed.' \
  '{tickets:[{epic:1521,title:"Add supply cut acceptance coverage",body:$body,search_terms:["supply cut acceptance coverage"]}]}' > "$plan"

fixture_epic_body=$'## Why\nPreserve the original roadmap reason.\n\n## Acceptance criteria\n- [ ] Existing work remains visible.'

supply_cut_gh() {
  local arg route=''
  printf '%s\n' "$*" >> "$calls"
  case "$1 $2" in
    'issue view')
      if [[ "$scenario" == direct ]]; then jq -cn '{number:1521,title:"Supply epic",state:"OPEN",labels:[{name:"roadmap-epic"}],subIssuesSummary:{total:99}}'; else jq -cn '{number:1521,title:"Supply epic",state:"OPEN",labels:[{name:"roadmap-epic"}],subIssuesSummary:{total:100}}'; fi
      ;;
    'issue list'|'pr list') printf '%s\n' '[]' ;;
    api*)
      for arg in "$@"; do [[ "$arg" == repos/* ]] && route="$arg"; done
      case "$route" in
        "repos/$fixture_repo/issues/$fixture_epic")
          jq -cn --arg body "$fixture_epic_body" --arg parent_url "https://api.github.com/repos/$fixture_repo/issues/$fixture_parent" \
            '{number:1521,title:"Supply epic",body:$body,parent_issue_url:$parent_url}'
          ;;
        "repos/$fixture_repo/issues/$fixture_parent/sub_issues?per_page=100")
          if [[ "$scenario" == existing ]]; then
            jq -cn --arg body "$fixture_epic_body" '[
              {number:1521,title:"Supply epic",state:"open",body:$body,labels:[{name:"roadmap-epic"}]},
              {number:200,title:"Supply epic (part 1)",state:"open",body:"Continuation of #1521\n\n## Why\nPreserve the original roadmap reason.",labels:[{name:"roadmap-epic"}]}
            ]'
          elif grep -q '^continuation parent=' "$writes"; then
            jq -cn --arg body "$fixture_epic_body" '[
              {number:1521,title:"Supply epic",state:"open",body:$body,labels:[{name:"roadmap-epic"}]},
              {number:205,title:"Supply epic (part 1)",state:"closed",body:"Continuation of #1521\n\n## Why\nPreserve the original roadmap reason.",labels:[{name:"roadmap-epic"}]},
              {number:210,title:"Supply epic (part 2)",state:"open",body:"Continuation of #1521\n\n## Why\nPreserve the original roadmap reason.",labels:[{name:"roadmap-epic"}]}
            ]'
          else
            jq -cn --arg body "$fixture_epic_body" '[
              {number:1521,title:"Supply epic",state:"open",body:$body,labels:[{name:"roadmap-epic"}]},
              {number:205,title:"Supply epic (part 1)",state:"closed",body:"Continuation of #1521\n\n## Why\nPreserve the original roadmap reason.",labels:[{name:"roadmap-epic"}]}
            ]'
          fi
          ;;
        "repos/$fixture_repo/issues/200/sub_issues?per_page=100"|"repos/$fixture_repo/issues/210/sub_issues?per_page=100") printf '%s\n' '[]' ;;
        "repos/$fixture_repo/issues/$fixture_epic/comments?per_page=100")
          if grep -q '^comment-success body=' "$writes"; then
            local comment_text
            comment_text="$(sed -n 's/^comment-success body=//p' "$writes" | tail -n 1)"
            jq -cn --arg body "$comment_text" '[[{body:$body}]]'
          else
            printf '%s\n' '[]'
          fi
          ;;
        *) fail "unexpected API request: $route" ;;
      esac
      ;;
    *) fail "unexpected GitHub read: $*" ;;
  esac
}

guarded_write() {
  [[ "$1" == gh ]] || fail "unexpected guarded write: $*"
  case "$2 $3" in
    'issue create')
      local title='' body='' parent_number='' label=''
      while (($#)); do
        case "$1" in
          --title) title="$2"; shift 2 ;;
          --body) body="$2"; shift 2 ;;
          --parent) parent_number="$2"; shift 2 ;;
          --label) label="$2"; shift 2 ;;
          *) shift ;;
        esac
      done
      if [[ "$parent_number" == "$fixture_parent" ]]; then
        printf 'continuation parent=%s title=%s\n' "$parent_number" "$title" >> "$writes"
        printf 'continuation label=%s\n' "$label" >> "$writes"
        printf '%s\n' "$body" >> "$writes"
        printf '%s\n' 'https://github.com/example-owner/engine-fixture/issues/210'
      else
        printf 'proposal parent=%s\n' "$parent_number" >> "$writes"
        printf '%s\n' "$body" >> "$writes"
        if [[ "$parent_number" == 200 ]]; then printf '%s\n' 'https://github.com/example-owner/engine-fixture/issues/201'; else printf '%s\n' 'https://github.com/example-owner/engine-fixture/issues/211'; fi
      fi
      ;;
    'issue comment')
      [[ "$4" == "$fixture_epic" ]] || fail "continuation link comment targeted issue $4"
      if [[ "$scenario" == create ]] && ! grep -q '^comment-' "$writes"; then
        printf 'comment-failed body=%s\n' "$8" >> "$writes"
        return 1
      fi
      printf 'comment-success body=%s\n' "$8" >> "$writes"
      ;;
    *) fail "unexpected guarded write: $*" ;;
  esac
}

coord_lane_run() {
  shift 2
  "$@"
}

refresh_writes() {
  continuation_creates="$(grep -c '^continuation parent=' "$writes" || true)"
  proposal_creates="$(grep -c '^proposal parent=' "$writes" || true)"
  comment_attempts="$(grep -c '^comment-' "$writes" || true)"
  created_proposal_parent="$(sed -n 's/^proposal parent=//p' "$writes" | tail -n 1)"
  created_continuation_parent="$(sed -n 's/^continuation parent=\([^ ]*\).*/\1/p' "$writes" | head -n 1)"
  created_continuation_title="$(sed -n 's/^continuation parent=[^ ]* title=//p' "$writes" | head -n 1)"
  if grep -q '^comment-success body=' "$writes"; then comment_recorded=1; else comment_recorded=0; fi
}

reset_case() {
  scenario="$1"
  : > "$calls"
  : > "$writes"
}

reset_case existing
supply_cut_apply_plan "$fixture_repo" "$plan" "$fixture/root"
refresh_writes
[[ "$continuation_creates" == 0 ]] || fail 'an eligible continuation was duplicated'
[[ "$created_proposal_parent" == 200 ]] || fail 'the proposal was not filed under the eligible continuation'
[[ "$comment_attempts" == 1 && "$comment_recorded" == 1 ]] || fail 'the full epic did not link the eligible continuation by comment'
grep -Fq 'comment-success body=Supply cut continuation: #200' "$writes" || fail 'the continuation link comment omitted its issue number'
grep -Fq 'Native sub-issue of open roadmap epic #200.' "$writes" || fail 'the proposal body named the wrong parent'

reset_case create
if supply_cut_apply_plan "$fixture_repo" "$plan" "$fixture/root"; then fail 'the partial-write fixture did not stop after continuation creation'; fi
refresh_writes
[[ "$continuation_creates" == 1 && "$created_continuation_parent" == "$fixture_parent" ]] || fail 'the continuation was not created as a sibling under the epic parent'
[[ "$created_continuation_title" == 'Supply epic (part 2)' ]] || fail "unexpected continuation title: $created_continuation_title"
grep -Fq 'continuation label=roadmap-epic' "$writes" || fail 'the continuation was not labeled as a roadmap epic'
[[ "$proposal_creates" == 0 ]] || fail 'the proposal was filed after the simulated partial write'
grep -Fq 'Continuation of #1521' "$writes" && grep -Fq 'Preserve the original roadmap reason.' "$writes" || fail 'the continuation omitted its source epic or Why'
supply_cut_apply_plan "$fixture_repo" "$plan" "$fixture/root"
refresh_writes
[[ "$continuation_creates" == 1 ]] || fail 'retry created a second continuation'
[[ "$created_proposal_parent" == 210 ]] || fail 'retry did not file the proposal under the created continuation'
[[ "$comment_recorded" == 1 ]] || fail 'retry did not link the created continuation from the full epic'
[[ "$comment_attempts" == 2 ]] || fail 'retry did not make one comment attempt after the partial write'

reset_case direct
supply_cut_apply_plan "$fixture_repo" "$plan" "$fixture/root"
refresh_writes
[[ "$created_proposal_parent" == "$fixture_epic" ]] || fail 'an epic below the cap lost direct sub-issue filing'
[[ "$continuation_creates" == 0 && "$comment_attempts" == 0 ]] || fail 'a continuation was created for an epic below the cap'

echo 'supply-cut-continuation: continuation filing and retry behavior wired'
