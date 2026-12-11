#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

source "$MAC_AUTOPILOT_ENV_ROOT/engine/mac-autopilot/supply-cut-runner.sh"

fail() { echo "supply-cut-runner.test.sh: $*" >&2; exit 1; }
fixture="$test_env_root/supply-cut-runner"
mkdir -p "$fixture"
repo='example-owner/engine-fixture'
plan="$fixture/plan.json"
gh_mode=empty
gh_calls="$fixture/gh-calls"
write_calls="$fixture/write-calls"
write_args="$fixture/write-args"
: > "$gh_calls"
: > "$write_calls"
jq -cn --arg body $'## Why\nRecent scheduler evidence identifies missing acceptance coverage.\n\n## Acceptance criteria\n- [ ] The report file is non-empty.\n  Judge: test -s report.txt\n- [ ] The report reads clearly.' \
  '{tickets:[{epic:1521,title:"Add intake acceptance coverage",body:$body,search_terms:["intake acceptance coverage","missing intake regression"]}]}' > "$plan"

gh() {
  printf '%s\n' "$*" >> "$gh_calls"
  case "$1 $2" in
    'issue view')
      printf '%s\n' '{"number":1521,"state":"OPEN","labels":[{"name":"roadmap-epic"}]}'
      ;;
    'issue list')
      case "$gh_mode" in
        issue-duplicate) printf '%s\n' '[{"number":1777,"title":"Add intake acceptance coverage","state":"OPEN","url":"https://github.com/example-owner/engine-fixture/issues/1777"}]' ;;
        *) printf '%s\n' '[]' ;;
      esac
      ;;
    'pr list')
      case "$gh_mode" in
        pr-duplicate) printf '%s\n' '[{"number":1778,"title":"Add intake acceptance coverage","state":"MERGED","url":"https://github.com/example-owner/engine-fixture/pull/1778"}]' ;;
        *) printf '%s\n' '[]' ;;
      esac
      ;;
    *) fail "unexpected gh call: $*" ;;
  esac
}

supply_cut_gh() { gh "$@"; }
REPO="$repo"

guarded_write() {
  [[ "$1 $2 $3" == 'gh issue create' ]] || fail "write bypassed issue creation guard: $*"
  printf '%s\n' called >> "$write_calls"
  printf '%s\n' "$@" > "$write_args"
  printf '%s\n' 'https://github.com/example-owner/engine-fixture/issues/1779'
}

coord_lane_run() {
  shift 2
  "$@"
}

supply_cut_apply_plan "$repo" "$plan"
[[ "$(wc -l < "$write_calls")" == 1 ]] || fail 'a plan with clear duplicate searches was not filed'
grep -Fxq -- '--parent' "$write_args" && grep -Fxq 1521 "$write_args" || fail 'created issue did not attach to its epic'
grep -Fxq -- '--label' "$write_args" && grep -Fxq ready-for-agent "$write_args" || fail 'created issue was not ready for an agent'
grep -Fq 'Duplicates checked:' "$write_args" || fail 'created body omitted duplicate search receipts'
grep -Fq 'Judge: test -s report.txt' "$write_args" || fail 'created ticket omitted the Judge for its checkable criterion'
grep -Fq 'The report reads clearly.' "$write_args" || fail 'created ticket dropped the criterion with no command check'
[[ "$(grep -Fc 'Judge:' "$write_args" || true)" == 1 ]] || fail 'created ticket added a Judge to a criterion with no command check'
grep -Fq 'issue search "intake acceptance coverage": none' "$write_args" \
  && grep -Fq 'pull-request search "intake acceptance coverage": none' "$write_args" \
  || fail 'duplicate receipt omitted the exact query and result'
grep -q 'issue list' "$gh_calls" && grep -q 'pr list' "$gh_calls" || fail 'both all-state duplicate searches did not run'
grep -q 'intake acceptance coverage' "$gh_calls" && grep -q 'missing intake regression' "$gh_calls" || fail 'duplicate searches omitted a key term'

gh_mode=issue-duplicate
: > "$gh_calls"
: > "$write_calls"
supply_cut_apply_plan "$repo" "$plan"
[[ ! -s "$write_calls" ]] || fail 'an open matching issue was filed again'

gh_mode=pr-duplicate
: > "$gh_calls"
: > "$write_calls"
supply_cut_apply_plan "$repo" "$plan"
[[ ! -s "$write_calls" ]] || fail 'a merged matching pull request was filed again'

proposal_root="$fixture/proposal-root"
mkdir -p "$proposal_root/engine"
printf "cat <<'NOTE'\n# Incident 2026-11-09: fixture history\nNOTE\nprintf '%%s\\n' done\n" \
  > "$proposal_root/engine/heredoc.sh"
heredoc_body=$'## Why\nRemove one source comment from the fixture.\n\n## Comment targets\n- `engine/heredoc.sh:2`\n\n## Acceptance criteria\n- [ ] The named target line is absent.\n  Judge: ! __SEARCH__ -Fq \'# Incident 2026-11-09: fixture history\' engine/heredoc.sh\n- [ ] The diff is comment-only.\n  Judge: node tools/comment-ratchet.mjs --proof origin/main'
search_tool="$(printf '%s%s' r g)"
heredoc_body="${heredoc_body/__SEARCH__/$search_tool}"
normal_body=$'## Why\nAdd reusable intake acceptance coverage.\n\n## Acceptance criteria\n- [ ] The report file is non-empty.\n  Judge: test -s report.txt\n- [ ] The report reads clearly.'
jq -cn --arg heredoc_body "$heredoc_body" --arg normal_body "$normal_body" \
  '{tickets:[
    {epic:1521,title:"Remove heredoc comment proposal",body:$heredoc_body,search_terms:["heredoc comment proposal"]},
    {epic:1521,title:"Add intake acceptance coverage",body:$normal_body,search_terms:["intake acceptance coverage"]}
  ]}' > "$plan"
gh_mode=empty
: > "$gh_calls"
: > "$write_calls"
node() {
  if [[ "${1##*/}" == supply-cut-comment-targets.mjs ]]; then return 23; fi
  command node "$@"
}
if supply_cut_apply_plan "$repo" "$plan" "$proposal_root"; then
  fail 'runner accepted a failed comment target filter'
else
  filter_rc=$?
fi
unset -f node
[[ "$filter_rc" == 2 ]] || fail "filter failure returned $filter_rc instead of 2"
[[ ! -s "$write_calls" ]] || fail 'runner created an issue after the comment target filter failed'
[[ ! -s "$gh_calls" ]] || fail 'runner consulted GitHub after the comment target filter failed'

: > "$gh_calls"
: > "$write_calls"
filter_log="$fixture/filter.log"
supply_cut_log="$fixture/supply-cut.log"
: > "$supply_cut_log"
(
  cd -- "$proposal_root"
  unset ZF_REPO_DIR
  ZF_SUPPLY_CUT_LOG="$supply_cut_log" supply_cut_apply_plan "$repo" "$plan"
) 2> "$filter_log"
[[ "$(wc -l < "$write_calls")" == 1 ]] || fail 'runner did not file exactly one ticket after filtering a heredoc-only proposal'
grep -Fxq 'Add intake acceptance coverage' "$write_args" || fail 'runner filed the heredoc-only ticket instead of the normal ticket'
grep -Fq 'skipped comment proposal "Remove heredoc comment proposal"' "$supply_cut_log" \
  || fail 'runner did not append the dropped heredoc-only ticket to its log'
grep -Fq 'skipped comment proposal "Remove heredoc comment proposal"' "$filter_log" \
  || fail 'runner did not report the dropped heredoc-only ticket on stderr'

echo 'supply-cut-runner: guarded filing and duplicate skips wired'
