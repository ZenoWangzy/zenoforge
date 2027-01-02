#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd -P)"
test_tmp="$TMPDIR/roadmap-issue-create"
mkdir -p "$test_tmp/bin" "$test_tmp/agent"
trap 'rm -rf -- "$test_tmp" "$test_env_root"' EXIT

assert_eq() {
  local name="$1" expected="$2" actual="$3"
  if [[ "$actual" != "$expected" ]]; then
    printf 'not ok - %s\nexpected: %s\nactual:   %s\n' "$name" "$expected" "$actual" >&2
    exit 1
  fi
}

cat > "$test_tmp/tree.json" <<'JSON'
{"roots":[{"number":900,"title":"the product Roadmap","state":"OPEN","labels":["roadmap"],"children":[{"number":901,"title":"Platform","state":"OPEN","labels":["roadmap-theme"],"children":[{"number":902,"title":"Domain pack","state":"OPEN","labels":["roadmap-epic"],"children":[]},{"number":904,"title":"待归类","state":"OPEN","labels":["roadmap-epic"],"children":[]}]},{"number":910,"title":"开发流水线与运行稳定","state":"OPEN","milestone":"开发流水线与运行稳定","labels":["roadmap-theme"],"children":[{"number":912,"title":"Automated dispatch rule validation","state":"OPEN","labels":["roadmap-epic"],"children":[]}]}]}]}
JSON

cat > "$test_tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
printf '%q ' "$@" >> "$FAKE_GH_LOG"
printf '\n' >> "$FAKE_GH_LOG"
if [[ "${EXPECT_WRAPPER:-0}" == 1 && "${WRAPPER_SENTINEL:-}" != loaded ]]; then
  echo 'credential env did not reach gh' >&2
  exit 42
fi
case "${1:-}:${2:-}:${3:-}" in
  label:list:*) cat "$FAKE_LABELS" ;;
  label:create:*)
    label="${3:?}"
    grep -qx -- "$label" "$FAKE_LABELS" || printf '%s\n' "$label" >> "$FAKE_LABELS"
    ;;
  issue:list:*)
    if [[ " $* " == *' --label capacity-candidate '* ]]; then
      printf '%s\n' "${FAKE_CAPACITY_CANDIDATES:-[]}"
    else
      [[ "${FAKE_READY_ISSUES_FAIL:-0}" != 1 ]] || { echo 'simulated ready issue list failure' >&2; exit 29; }
      printf '%s\n' "${FAKE_READY_ISSUES:-[]}"
    fi
    ;;
  issue:create:*)
    echo "https://github.com/example-maintainer/example-repo/issues/${FAKE_NEXT_ISSUE:?}"
    ;;
  issue:view:*)
    jq -cn --argjson number "$3" --arg title "$FAKE_ISSUE_TITLE" --arg body "$FAKE_ISSUE_BODY" \
      --arg labels "${FAKE_ISSUE_LABELS:-}" \
      '{number:$number,title:$title,body:$body,state:"OPEN",labels:[$labels|split(",")[]|select(length>0)|{name:.}]}'
    ;;
  issue:edit:*)
    [[ "${FAKE_MILESTONE_FAIL:-0}" != 1 ]] || exit 18
    echo '{}'
    ;;
  api:repos/*/issues/*/sub_issues:*)
    if [[ -n "${FAKE_FULL_EPIC:-}" && "${2:-}" == "repos/$REPO/issues/$FAKE_FULL_EPIC/sub_issues" ]]; then
      printf 'simulated 422 for full epic #%s\n' "$FAKE_FULL_EPIC" >> "$FAKE_GH_LOG"
      exit 22
    fi
    [[ "${FAKE_LINK_FAIL:-0}" != 1 ]] || exit 19
    echo '{}'
    ;;
  api:repos/*/issues/*:*)
    echo 99001
    ;;
  api:graphql:*)
    exit 1
    ;;
  *)
    echo "unexpected fake gh call: $*" >&2
    exit 43
    ;;
esac
GH
chmod +x "$test_tmp/bin/gh"
export PATH="$test_tmp/bin:$PATH"
export AGENT_HOME="$test_tmp/agent" ZF_REPO_DIR="$REPO_ROOT"
export ZF_REPO=example-maintainer/example-repo REPO=example-maintainer/example-repo
export MODEL_POLICY_FILE="$test_tmp/model-policy.json"
printf '%s\n' '{"switches":{"roadmap-order":false}}' > "$MODEL_POLICY_FILE"
export ZF_ROADMAP_TREE_CACHE_FILE="$test_tmp/tree.json"
export FAKE_GH_LOG="$test_tmp/gh.log" FAKE_NEXT_ISSUE=99000
export FAKE_LABELS="$test_tmp/labels"
export FAKE_ISSUE_TITLE='Unrelated follow-up'
export FAKE_ISSUE_BODY='Observed evidence with no category keyword.'
export FAKE_MILESTONE_FAIL=0
export MAC_AUTOPILOT_RUNTIME_DIR="$test_tmp/no-admission-runtime"
export FAKE_READY_ISSUES='[]' FAKE_CAPACITY_CANDIDATES='[]'
: > "$FAKE_GH_LOG"
printf '%s\n' needs-triage pipeline-system > "$FAKE_LABELS"

source "$SCRIPT_DIR/lib.sh"

: > "$FAKE_GH_LOG"
if guarded_write gh issue create --repo "$REPO" --title 'Empty body must be refused' --body "" \
  > "$test_tmp/empty-body.stdout" 2> "$test_tmp/empty-body.stderr"; then
  empty_body_rc=0
else
  empty_body_rc=$?
fi
assert_eq 'empty --body is refused with rc 64' 64 "$empty_body_rc"
assert_eq 'empty --body does not call gh issue create' false \
  "$(grep -Eq '^issue create ' "$FAKE_GH_LOG" && echo true || echo false)"

printf ' \t\n\r\n' > "$test_tmp/whitespace-body.md"
: > "$FAKE_GH_LOG"
if guarded_write gh issue create --repo "$REPO" --title 'Whitespace body must be refused' \
  --body-file "$test_tmp/whitespace-body.md" > "$test_tmp/whitespace-body.stdout" \
  2> "$test_tmp/whitespace-body.stderr"; then
  whitespace_body_rc=0
else
  whitespace_body_rc=$?
fi
assert_eq 'whitespace-only --body-file is refused with rc 64' 64 "$whitespace_body_rc"
assert_eq 'whitespace-only --body-file does not call gh issue create' false \
  "$(grep -Eq '^issue create ' "$FAKE_GH_LOG" && echo true || echo false)"

cat > "$test_tmp/topic-tree.json" <<'JSON'
{"roots":[{"number":900,"title":"the product Roadmap","state":"OPEN","labels":["roadmap"],"children":[{"number":901,"title":"Enterprise capability","state":"OPEN","labels":["roadmap-theme"],"children":[{"number":8291,"title":"Enterprise capability map 大企业平台能力","state":"OPEN","labels":["roadmap-epic"],"children":[]},{"number":1938,"title":"模型名称与实际能力一致","state":"OPEN","labels":["roadmap-epic"],"children":[]},{"number":3311,"title":"账号会话恢复流程","state":"OPEN","labels":["roadmap-epic"],"children":[]}]},{"number":910,"title":"Authorization features","state":"OPEN","labels":["roadmap-theme"],"children":[{"number":6709,"title":"确认卡加以后都批准","state":"OPEN","labels":["roadmap-epic"],"children":[]},{"number":3293,"title":"渠道对话记录和账号状态可回查","state":"OPEN","labels":["roadmap-epic"],"children":[]}]},{"number":920,"title":"Other requests","state":"OPEN","labels":["roadmap-theme"],"children":[{"number":9990,"title":"待归类","state":"OPEN","labels":["roadmap-epic"],"children":[]}]}]}]}
JSON
jq '.roots[0].children[0].children[0].children += [{number:99888,title:"Enterprise capability source",state:"OPEN",labels:["needs-triage"],children:[]}]' \
  "$test_tmp/topic-tree.json" > "$test_tmp/topic-tree.next.json"
mv "$test_tmp/topic-tree.next.json" "$test_tmp/topic-tree.json"

assert_topic_route() {
  local name="$1" number="$2" title="$3" body="$4" expected_parent="$5" issue_url actual_parent
  ZF_ROADMAP_TREE_CACHE_FILE="$test_tmp/topic-tree.json"
  FAKE_NEXT_ISSUE="$number" FAKE_ISSUE_TITLE="$title" FAKE_ISSUE_BODY="$body"
  FAKE_ISSUE_LABELS=needs-triage FAKE_LINK_FAIL=0
  export ZF_ROADMAP_TREE_CACHE_FILE FAKE_NEXT_ISSUE FAKE_ISSUE_TITLE FAKE_ISSUE_BODY FAKE_ISSUE_LABELS FAKE_LINK_FAIL
  : > "$FAKE_GH_LOG"
  issue_url="$(guarded_write gh issue create --repo "$REPO" --title "$title" --body "$body")"
  assert_eq "$name is created" "https://github.com/example-maintainer/example-repo/issues/$number" "$issue_url"
  assert_eq "$name keeps the triage label" true "$(grep -Eq '^issue create .*--label needs-triage' "$FAKE_GH_LOG" && echo true || echo false)"
  actual_parent="$(sed -nE 's#^api repos/example-maintainer/example-repo/issues/([0-9]+)/sub_issues .*#\1#p' "$FAKE_GH_LOG")"
  assert_eq "$name parent route" "$expected_parent" "$actual_parent"
}

assert_explicit_parent_route() {
  local name="$1" number="$2" requested_parent="$3" expected_parent="$4" issue_url actual_parent
  ZF_ROADMAP_TREE_CACHE_FILE="$test_tmp/topic-tree.json"
  FAKE_NEXT_ISSUE="$number" FAKE_ISSUE_TITLE='Fresh cleanup request'
  FAKE_ISSUE_BODY='Observed evidence with no category keyword.'
  FAKE_ISSUE_LABELS='ready-for-agent,bug'
  export ZF_ROADMAP_TREE_CACHE_FILE FAKE_NEXT_ISSUE FAKE_ISSUE_TITLE FAKE_ISSUE_BODY FAKE_ISSUE_LABELS
  : > "$FAKE_GH_LOG"
  issue_url="$(guarded_write gh issue create --repo "$REPO" --title "$FAKE_ISSUE_TITLE" \
    --body "$FAKE_ISSUE_BODY" --label ready-for-agent,bug --parent "$requested_parent")"
  assert_eq "$name is created" "https://github.com/example-maintainer/example-repo/issues/$number" "$issue_url"
  assert_eq "$name parent route" "$expected_parent" \
    "$(sed -nE 's#^api repos/example-maintainer/example-repo/issues/([0-9]+)/sub_issues .*#\1#p' "$FAKE_GH_LOG")"
  assert_eq "$name issue create uses the resolved epic as native parent" true \
    "$(grep -Eq "^issue create .*--parent $expected_parent([[:space:]]|$)" "$FAKE_GH_LOG" && echo true || echo false)"
}

assert_explicit_parent_route 'unmatched ready ticket with an epic parent' 99107 8291 8291
assert_explicit_parent_route 'unmatched ready ticket with an epic-child parent' 99108 99888 8291

ZF_ROADMAP_TREE_CACHE_FILE="$test_tmp/topic-tree.json"
FAKE_NEXT_ISSUE=99109 FAKE_ISSUE_TITLE='Fresh cleanup request'
FAKE_ISSUE_BODY='Observed evidence with no category keyword.'
FAKE_ISSUE_LABELS='ready-for-agent,bug'
export ZF_ROADMAP_TREE_CACHE_FILE FAKE_NEXT_ISSUE FAKE_ISSUE_TITLE FAKE_ISSUE_BODY FAKE_ISSUE_LABELS
: > "$FAKE_GH_LOG"
if guarded_write gh issue create --repo "$REPO" --title "$FAKE_ISSUE_TITLE" --body "$FAKE_ISSUE_BODY" \
  --label ready-for-agent,bug --parent 19999 > "$test_tmp/invalid-parent.stdout" 2> "$test_tmp/invalid-parent.stderr"; then
  invalid_parent_rc=0
else
  invalid_parent_rc=$?
fi
assert_eq 'unknown explicit parent is refused before issue creation' 64 "$invalid_parent_rc"
assert_eq 'unknown explicit parent does not call gh issue create' false \
  "$(grep -Eq '^issue create ' "$FAKE_GH_LOG" && echo true || echo false)"
assert_eq 'unknown explicit parent names a valid --parent route' true \
  "$(grep -Fq -- '--parent <N>' "$test_tmp/invalid-parent.stderr" && echo true || echo false)"
assert_eq 'unknown explicit parent names the intake triage route' true \
  "$(grep -Fq 'remove stage labels except needs-triage and let intake triage it' \
    "$test_tmp/invalid-parent.stderr" && echo true || echo false)"

assert_topic_route 'enterprise platform ticket ignores unrelated model text' 99101 '大企业平台能力的先后' '模型名称与实际能力一致' 8291
assert_topic_route 'approval ticket ignores unrelated channel text' 99102 '确认卡加「以后都批准」' '渠道对话记录和账号状态可回查' 6709
assert_topic_route 'map child follows its topic despite account text in the body' 99103 'Map child: 大企业平台能力的先后' '账号会话恢复流程' 8291
assert_topic_route 'model text in the body does not parent a generic ticket' 99104 'Fresh cleanup request' '模型名称与实际能力一致' ''
assert_topic_route 'channel text in the body does not parent a generic ticket' 99105 'New follow-up request' '渠道对话记录和账号状态可回查' ''
assert_topic_route 'source reference cannot override a missing title-topic match' 99106 'Fresh cleanup request' '父票 #99888' ''

ZF_ROADMAP_TREE_CACHE_FILE="$test_tmp/tree.json"
FAKE_NEXT_ISSUE=99000 FAKE_ISSUE_TITLE='Unrelated follow-up'
FAKE_ISSUE_BODY='Observed evidence with no category keyword.' FAKE_ISSUE_LABELS=needs-triage
export ZF_ROADMAP_TREE_CACHE_FILE FAKE_NEXT_ISSUE FAKE_ISSUE_TITLE FAKE_ISSUE_BODY FAKE_ISSUE_LABELS

FAKE_ISSUE_TITLE='Unrelated follow-up'
: > "$FAKE_GH_LOG"
created_url="$(guarded_write gh issue create --repo "$REPO" --title "$FAKE_ISSUE_TITLE" \
  --body "$FAKE_ISSUE_BODY" --label needs-triage)"
assert_eq 'guarded issue creation returns URL after linking' \
  'https://github.com/example-maintainer/example-repo/issues/99000' "$created_url"
assert_eq 'unmatched issue stays unparented for intake triage' '' \
  "$(sed -nE 's#^api repos/example-maintainer/example-repo/issues/([0-9]+)/sub_issues .*#\1#p' "$FAKE_GH_LOG")"
assert_eq 'stage label stays on original create request' true \
  "$(grep -Eq '^issue create .*--label needs-triage' "$FAKE_GH_LOG" && echo true || echo false)"
assert_eq 'automatic issue creation adds the auto-filed label' true \
  "$(grep -Eq '^issue create .*--label auto-filed' "$FAKE_GH_LOG" && echo true || echo false)"
assert_eq 'the auto-filed label is created before issue creation' true \
  "$(grep -qx auto-filed "$FAKE_LABELS" && echo true || echo false)"
assert_eq 'placement does not edit stage labels' false \
  "$(grep -Fq -- '--add-label' "$FAKE_GH_LOG" && echo true || echo false)"

FAKE_NEXT_ISSUE=99001 FAKE_ISSUE_TITLE='Domain pack pipeline dispatch' \
  FAKE_ISSUE_BODY='Pipeline automation follow-up.' \
  FAKE_ISSUE_LABELS='pipeline-system,needs-triage'
export FAKE_NEXT_ISSUE FAKE_ISSUE_TITLE FAKE_ISSUE_BODY FAKE_ISSUE_LABELS
pipeline_url="$(guarded_write gh issue create --repo "$REPO" --title "$FAKE_ISSUE_TITLE" \
  --body "$FAKE_ISSUE_BODY" --label pipeline-system,needs-triage)"
assert_eq 'pipeline issue create returns URL after linking' \
  'https://github.com/example-maintainer/example-repo/issues/99001' "$pipeline_url"
assert_eq 'pipeline-system label selects pipeline roadmap theme' true \
  "$(grep -Fq 'repos/example-maintainer/example-repo/issues/912/sub_issues' "$FAKE_GH_LOG" && echo true || echo false)"

admission_runtime="$test_tmp/admission-runtime"
mkdir -p "$admission_runtime"
jq -n '{max_workers:1,issue_intake:{max_upstream:2}}' > "$admission_runtime/config.json"
jq -n '{units:[{id:"active-1",stage:"implement-pending"},{id:"active-2",stage:"review"}]}' \
  > "$admission_runtime/units.json"
export MAC_AUTOPILOT_RUNTIME_DIR="$admission_runtime"
FAKE_NEXT_ISSUE=99200 FAKE_ISSUE_TITLE='Domain pack capacity candidate' \
  FAKE_ISSUE_BODY='## What to build
Defer this ready issue while the work queue is full.

## Paths
- engine/roadmap.sh

## Acceptance criteria
- [ ] The issue remains in the roadmap tree.' \
  FAKE_ISSUE_LABELS=capacity-candidate,bug
export FAKE_NEXT_ISSUE FAKE_ISSUE_TITLE FAKE_ISSUE_BODY FAKE_ISSUE_LABELS
: > "$FAKE_GH_LOG"
candidate_url="$(guarded_write gh issue create --repo "$REPO" --title "$FAKE_ISSUE_TITLE" \
  --body "$FAKE_ISSUE_BODY" --label ready-for-agent --label bug 2> "$test_tmp/candidate.log")"
assert_eq 'at the WIP limit, issue creation still returns the created URL' \
  'https://github.com/example-maintainer/example-repo/issues/99200' "$candidate_url"
assert_eq 'at the WIP limit, issue creation adds the candidate label' true \
  "$(grep -Eq '^issue create .*--label capacity-candidate' "$FAKE_GH_LOG" && echo true || echo false)"
assert_eq 'at the WIP limit, the created issue is not ready for intake' false \
  "$(grep -Eq '^issue create .*--label ready-for-agent' "$FAKE_GH_LOG" && echo true || echo false)"
assert_eq 'at the WIP limit, other labels are passed with separate label flags' true \
  "$(grep -Eq '^issue create .*--label capacity-candidate --label bug([[:space:]]|$)' "$FAKE_GH_LOG" && echo true || echo false)"
assert_eq 'at the WIP limit, the issue remains in the roadmap tree' true \
  "$(grep -Fq 'repos/example-maintainer/example-repo/issues/902/sub_issues' "$FAKE_GH_LOG" && echo true || echo false)"
assert_eq 'at the WIP limit, the candidate message names the limit' true \
  "$(grep -Fq 'issue #99200 created as candidate: 2 reached' "$test_tmp/candidate.log" && echo true || echo false)"

assert_unknown_wip_candidate() {
  local name="$1" number="$2" failure="$3" expected_reason="$4" url="" status=0
  jq -n '{max_workers:1,issue_intake:{max_upstream:2}}' > "$admission_runtime/config.json"
  jq -n '{units:[{id:"active-1",stage:"implement-pending"}]}' > "$admission_runtime/units.json"
  FAKE_READY_ISSUES='[]' FAKE_READY_ISSUES_FAIL=0
  case "$failure" in
    units) printf '%s\n' '{invalid json' > "$admission_runtime/units.json" ;;
    gh) FAKE_READY_ISSUES_FAIL=1 ;;
    config) jq -n '{max_workers:"invalid",issue_intake:{max_upstream:2}}' > "$admission_runtime/config.json" ;;
  esac
  FAKE_NEXT_ISSUE="$number" FAKE_ISSUE_TITLE="Domain pack WIP unknown $failure" FAKE_ISSUE_LABELS=capacity-candidate,bug
  export FAKE_NEXT_ISSUE FAKE_ISSUE_TITLE FAKE_ISSUE_LABELS FAKE_READY_ISSUES FAKE_READY_ISSUES_FAIL
  : > "$FAKE_GH_LOG"
  if url="$(guarded_write gh issue create --repo "$REPO" --title "$FAKE_ISSUE_TITLE" \
    --body "$FAKE_ISSUE_BODY" --label ready-for-agent --label bug 2> "$test_tmp/$failure-wip.log")"; then
    status=0
  else
    status=$?
  fi
  assert_eq "$name creates the issue after unknown WIP" 0 "$status"
  assert_eq "$name returns the created URL" \
    "https://github.com/example-maintainer/example-repo/issues/$number" "$url"
  assert_eq "$name creates as capacity-candidate" true \
    "$(grep -Eq '^issue create .*--label capacity-candidate' "$FAKE_GH_LOG" && echo true || echo false)"
  assert_eq "$name does not create as ready-for-agent" false \
    "$(grep -Eq '^issue create .*--label ready-for-agent' "$FAKE_GH_LOG" && echo true || echo false)"
  assert_eq "$name preserves the other label" true \
    "$(grep -Eq '^issue create .*--label capacity-candidate --label bug([[:space:]]|$)' "$FAKE_GH_LOG" && echo true || echo false)"
  assert_eq "$name reports the unknown WIP candidate route once" 1 \
    "$(grep -Fc 'WIP 读不到，先进候选池' "$test_tmp/$failure-wip.log" || true)"
  assert_eq "$name reports the reason" true \
    "$(grep -Fq "$expected_reason" "$test_tmp/$failure-wip.log" && echo true || echo false)"
}

assert_unknown_wip_candidate 'unreadable units' 99210 units 'cannot compute in-flight WIP for issue admission'
assert_unknown_wip_candidate 'GH read failure' 99211 gh 'cannot read ready-for-agent issues for WIP admission'
assert_unknown_wip_candidate 'invalid config' 99212 config 'invalid max_workers in intake capacity config'
jq -n '{max_workers:1,issue_intake:{max_upstream:2}}' > "$admission_runtime/config.json"

jq '.units = [{id:"active-1",stage:"implement-pending"}]' "$admission_runtime/units.json" > "$admission_runtime/units.next.json"
mv "$admission_runtime/units.next.json" "$admission_runtime/units.json"
FAKE_NEXT_ISSUE=99201 FAKE_ISSUE_TITLE='Domain pack below capacity' FAKE_ISSUE_LABELS=ready-for-agent
export FAKE_NEXT_ISSUE FAKE_ISSUE_TITLE FAKE_ISSUE_LABELS
: > "$FAKE_GH_LOG"
below_limit_url="$(guarded_write gh issue create --repo "$REPO" --title "$FAKE_ISSUE_TITLE" \
  --body "$FAKE_ISSUE_BODY" --label ready-for-agent)"
assert_eq 'below the WIP limit, issue creation returns the created URL' \
  'https://github.com/example-maintainer/example-repo/issues/99201' "$below_limit_url"
assert_eq 'below the WIP limit, the issue stays ready for intake' true \
  "$(grep -Eq '^issue create .*--label ready-for-agent' "$FAKE_GH_LOG" && echo true || echo false)"
assert_eq 'below the WIP limit, the candidate label is absent' false \
  "$(grep -Eq '^issue create .*--label capacity-candidate' "$FAKE_GH_LOG" && echo true || echo false)"

jq -n '{units:(
  [range(0;14) as $i | {id:("implement-"+($i|tostring)),stage:"implement-pending"}]
  + [range(0;5) as $i | {id:("repair-"+($i|tostring)),stage:"repair-pending"}]
  + [{id:"review-1",stage:"review-pending"},{id:"rereview-1",stage:"rereview-pending"}]
)}' > "$admission_runtime/units.next.json"
mv "$admission_runtime/units.next.json" "$admission_runtime/units.json"
jq -n '{max_workers:99,issue_intake:{max_upstream:16}}' > "$admission_runtime/config.json"
FAKE_READY_ISSUES='[{"number":9301},{"number":9302},{"number":9303},{"number":9304},{"number":9305},{"number":9306}]'
export FAKE_READY_ISSUES
assert_eq 'live admission fixture is above max_upstream' $'27\t16' "$(roadmap_issue_wip_admission "$REPO")"
assert_wip_bypass() {
  local name="$1" number="$2" title="$3" labels="$4" url
  FAKE_NEXT_ISSUE="$number" FAKE_ISSUE_TITLE="$title" FAKE_ISSUE_LABELS="$labels"
  export FAKE_NEXT_ISSUE FAKE_ISSUE_TITLE FAKE_ISSUE_LABELS
  : > "$FAKE_GH_LOG"
  url="$(guarded_write gh issue create --repo "$REPO" --title "$title" --body "$FAKE_ISSUE_BODY" --label "$labels" --parent 902)"
  assert_eq "$name bypass creates the issue" "https://github.com/example-maintainer/example-repo/issues/$number" "$url"
  assert_eq "$name bypass keeps ready label" true \
    "$(grep -Eq '^issue create .*--label ready-for-agent' "$FAKE_GH_LOG" && echo true || echo false)"
  assert_eq "$name bypass does not query WIP" false \
    "$(grep -Eq '^issue list ' "$FAKE_GH_LOG" && echo true || echo false)"
}
assert_wip_bypass 'founder request' 99202 'Domain pack founder request' 'ready-for-agent,founder-test'
assert_wip_bypass 'main-red recovery' 99203 'Main red: restore checks' 'ready-for-agent'
assert_wip_bypass 'hotfix' 99204 '【热修】 restore service' 'ready-for-agent'
assert_wip_bypass 'pipeline-system intake lane' 99205 'Pipeline system: repair worker dispatch' 'ready-for-agent,pipeline-system'
MAC_AUTOPILOT_RUNTIME_DIR="$test_tmp/no-admission-runtime"
export MAC_AUTOPILOT_RUNTIME_DIR

FAKE_NEXT_ISSUE=99213 FAKE_ISSUE_TITLE='Domain pack without factory state' FAKE_ISSUE_LABELS=ready-for-agent
export FAKE_NEXT_ISSUE FAKE_ISSUE_TITLE FAKE_ISSUE_LABELS
: > "$FAKE_GH_LOG"
factory_state_url="$(guarded_write gh issue create --repo "$REPO" --title "$FAKE_ISSUE_TITLE" \
  --body "$FAKE_ISSUE_BODY" --label ready-for-agent 2> "$test_tmp/no-factory-state.log")"
assert_eq 'missing factory state still creates the issue' \
  'https://github.com/example-maintainer/example-repo/issues/99213' "$factory_state_url"
assert_eq 'missing factory state keeps ready-for-agent unchanged' true \
  "$(grep -Eq '^issue create .*--label ready-for-agent' "$FAKE_GH_LOG" && echo true || echo false)"
assert_eq 'missing factory state does not add capacity-candidate' false \
  "$(grep -Eq '^issue create .*--label capacity-candidate' "$FAKE_GH_LOG" && echo true || echo false)"
assert_eq 'missing factory state reports its directory and unapplied WIP limit' true \
  "$(grep -Fq "no factory state at $MAC_AUTOPILOT_RUNTIME_DIR; WIP limit not applied" "$test_tmp/no-factory-state.log" && echo true || echo false)"

cat > "$test_tmp/capacity-tree.json" <<'JSON'
{"roots":[{"number":900,"title":"the product Roadmap","state":"OPEN","labels":["roadmap"],"children":[{"number":3279,"title":"开发流水线与运行稳定","state":"OPEN","milestone":"开发流水线与运行稳定","labels":["roadmap-theme"],"children":[{"number":3304,"title":"生产异常被发现并有人修复","state":"OPEN","labels":["roadmap-epic"],"children_total":100,"children":[]},{"number":3309,"title":"生产日志异常自动诊断","state":"OPEN","labels":["roadmap-epic"],"children_total":15,"children":[]}]}]}]}
JSON
ZF_ROADMAP_TREE_CACHE_FILE="$test_tmp/capacity-tree.json"
FAKE_NEXT_ISSUE=99006 FAKE_ISSUE_TITLE='生产日志异常 new metric' \
  FAKE_ISSUE_BODY='Production log anomaly evidence.' FAKE_ISSUE_LABELS=needs-triage FAKE_FULL_EPIC=3304
export ZF_ROADMAP_TREE_CACHE_FILE FAKE_NEXT_ISSUE FAKE_ISSUE_TITLE FAKE_ISSUE_BODY FAKE_ISSUE_LABELS FAKE_FULL_EPIC
: > "$FAKE_GH_LOG"
capacity_url="$(guarded_write gh issue create --repo "$REPO" --title "$FAKE_ISSUE_TITLE" --body "$FAKE_ISSUE_BODY")"
assert_eq 'full matching epic uses a non-full sibling before issue creation' \
  'https://github.com/example-maintainer/example-repo/issues/99006' "$capacity_url"
assert_eq 'full matching epic was skipped before the sub-issues API 422' false \
  "$(grep -Fq 'simulated 422 for full epic #3304' "$FAKE_GH_LOG" && echo true || echo false)"
assert_eq 'full epic case places the issue in its existing theme sibling' true \
  "$(grep -Fq 'repos/example-maintainer/example-repo/issues/3309/sub_issues' "$FAKE_GH_LOG" && echo true || echo false)"
assert_eq 'creation without an existing stage label starts in triage' true \
  "$(grep -Eq '^issue create .*--label needs-triage' "$FAKE_GH_LOG" && echo true || echo false)"

ZF_ROADMAP_TREE_CACHE_FILE="$test_tmp/tree.json"
FAKE_NEXT_ISSUE=99007 FAKE_ISSUE_TITLE='Domain pack invoice export after 422' \
  FAKE_ISSUE_BODY='Placement will be rejected by the fake sub-issues API.' \
  FAKE_ISSUE_LABELS=needs-triage FAKE_FULL_EPIC=902
export ZF_ROADMAP_TREE_CACHE_FILE FAKE_NEXT_ISSUE FAKE_ISSUE_TITLE FAKE_ISSUE_BODY FAKE_ISSUE_LABELS FAKE_FULL_EPIC
: > "$FAKE_GH_LOG"
if guarded_write gh issue create --repo "$REPO" --title "$FAKE_ISSUE_TITLE" --body "$FAKE_ISSUE_BODY" \
  2> "$test_tmp/placement-422.log"; then
  echo 'expected the simulated sub-issues 422 to report placement failure' >&2
  exit 1
fi
assert_eq 'fake sub-issues API returned a 422 after creating the issue' true \
  "$(grep -Fq 'simulated 422 for full epic #902' "$FAKE_GH_LOG" && echo true || echo false)"
assert_eq 'placement failure leaves a created issue with needs-triage' true \
  "$(grep -Eq '^issue create .*--label needs-triage' "$FAKE_GH_LOG" && echo true || echo false)"

FAKE_NEXT_ISSUE=99008 FAKE_ISSUE_TITLE='Domain pack parent retry' \
  FAKE_ISSUE_BODY='Parent placement may fail once.' FAKE_ISSUE_LABELS=needs-triage \
  FAKE_FULL_EPIC=902 FAKE_LINK_FAIL=1
export FAKE_NEXT_ISSUE FAKE_ISSUE_TITLE FAKE_ISSUE_BODY FAKE_ISSUE_LABELS FAKE_FULL_EPIC FAKE_LINK_FAIL
: > "$FAKE_GH_LOG"
if guarded_write gh issue create --repo "$REPO" --title "$FAKE_ISSUE_TITLE" --body "$FAKE_ISSUE_BODY" \
  2> "$test_tmp/parent-retry.log"; then
  echo 'expected the parent retry fixture to fail after issue creation' >&2
  exit 1
fi
assert_eq 'parent failure records the incomplete parent step' parent \
  "$(jq -r '.next_step' "$AGENT_HOME/night/roadmap-placement-99008.json")"
FAKE_LINK_FAIL=0 FAKE_FULL_EPIC=''
export FAKE_LINK_FAIL FAKE_FULL_EPIC
printf '%s\n' '{"switches":{"roadmap-order":true}}' > "$MODEL_POLICY_FILE"
roadmap_ensure_issue_parent 99008 needs-triage \
  '{"number":99008,"title":"Domain pack parent retry","body":"Parent placement may fail once.","labels":[{"name":"needs-triage"}]}'
assert_eq 'parent retry records completion' complete \
  "$(jq -r '.status' "$AGENT_HOME/night/roadmap-placement-99008.json")"

FAKE_NEXT_ISSUE=99009 FAKE_ISSUE_TITLE='Automated dispatch rule validation retry' \
  FAKE_ISSUE_BODY='Milestone placement may fail once.' FAKE_ISSUE_LABELS='pipeline-system,ready-for-agent' \
  FAKE_FULL_EPIC='' FAKE_LINK_FAIL=0 FAKE_MILESTONE_FAIL=1
export FAKE_NEXT_ISSUE FAKE_ISSUE_TITLE FAKE_ISSUE_BODY FAKE_ISSUE_LABELS FAKE_FULL_EPIC FAKE_LINK_FAIL FAKE_MILESTONE_FAIL
: > "$FAKE_GH_LOG"
if guarded_write gh issue create --repo "$REPO" --title "$FAKE_ISSUE_TITLE" --label ready-for-agent --label pipeline-system --body "$FAKE_ISSUE_BODY" \
  2> "$test_tmp/milestone-retry.log"; then
  echo 'expected the milestone retry fixture to fail after parent placement' >&2
  exit 1
fi
assert_eq 'milestone failure records the incomplete milestone step' milestone \
  "$(jq -r '.next_step' "$AGENT_HOME/night/roadmap-placement-99009.json")"
assert_eq 'milestone failure keeps the original ready label' true \
  "$(grep -Eq '^issue create .*--label ready-for-agent' "$FAKE_GH_LOG" && echo true || echo false)"
FAKE_MILESTONE_FAIL=0
export FAKE_MILESTONE_FAIL
roadmap_ensure_issue_parent 99009 needs-triage \
  '{"number":99009,"title":"Automated dispatch rule validation retry","body":"Milestone placement may fail once.","labels":[{"name":"pipeline-system"},{"name":"needs-triage"}]}'
assert_eq 'milestone retry records full placement' complete \
  "$(jq -r '.status' "$AGENT_HOME/night/roadmap-placement-99009.json")"
assert_eq 'milestone retry does not repost the native parent edge' 1 \
  "$(grep -c 'sub_issues .*sub_issue_id=99001' "$FAKE_GH_LOG")"
roadmap_ensure_issue_parent 99009 needs-triage \
  '{"number":99009,"title":"Automated dispatch rule validation retry","body":"Milestone placement may fail once.","labels":[{"name":"pipeline-system"},{"name":"needs-triage"}]}'
assert_eq 'completed placement retry is idempotent' 1 \
  "$(grep -c 'sub_issues .*sub_issue_id=99001' "$FAKE_GH_LOG")"

FAKE_FULL_EPIC=''
export FAKE_FULL_EPIC FAKE_MILESTONE_FAIL
FAKE_ISSUE_LABELS=''
export FAKE_ISSUE_LABELS

FAKE_NEXT_ISSUE=99005 FAKE_ISSUE_TITLE='Demo wrapper-created follow-up' \
  FAKE_ISSUE_BODY='Body routed before demo-account lookup.'
export FAKE_NEXT_ISSUE FAKE_ISSUE_TITLE FAKE_ISSUE_BODY
FAKE_ISSUE_TITLE='Domain pack' FAKE_ISSUE_BODY='Evidence' FAKE_ISSUE_LABELS=needs-triage
export FAKE_ISSUE_TITLE FAKE_ISSUE_BODY FAKE_ISSUE_LABELS
: > "$FAKE_GH_LOG"

FAKE_NEXT_ISSUE=99003 FAKE_LINK_FAIL=1
export FAKE_NEXT_ISSUE FAKE_LINK_FAIL
: > "$FAKE_GH_LOG"
if guarded_write gh issue create --repo "$REPO" --title 'Domain pack' --body 'Evidence' 2> "$test_tmp/link-failure.log"; then
  echo 'not ok - parent-link failure must fail issue creation' >&2
  exit 1
fi
assert_eq 'link failure names the already-created issue' true \
  "$(grep -Fq 'issue #99003 was created' "$test_tmp/link-failure.log" && echo true || echo false)"
printf '%s\n' '{"switches":{"roadmap-order":true}}' > "$MODEL_POLICY_FILE"
FAKE_LINK_FAIL=0
roadmap_ensure_issue_parent 99003 needs-triage \
  '{"number":99003,"title":"Domain pack","body":"Evidence","state":"OPEN","labels":[{"name":"needs-triage"}]}'
assert_eq 'failed attach recovers through existing issue-parent helper' true \
  "$(grep -Fq 'api repos/example-maintainer/example-repo/issues/902/sub_issues --method POST' "$FAKE_GH_LOG" && echo true || echo false)"
assert_eq 'attach recovery does not create duplicate issue' 1 \
  "$(grep -c '^issue create ' "$FAKE_GH_LOG")"

unset ZF_ROADMAP_TREE_CACHE_FILE
FAKE_LINK_FAIL=0 FAKE_NEXT_ISSUE=99004
export FAKE_LINK_FAIL FAKE_NEXT_ISSUE
: > "$FAKE_GH_LOG"
if guarded_write gh issue create --repo "$REPO" --title 'No tree' --body 'Evidence' 2> "$test_tmp/no-tree.log"; then
  echo 'not ok - missing roadmap tree must refuse issue creation' >&2
  exit 1
fi
assert_eq 'missing tree is reported before issue creation' false \
  "$(grep -Fq 'issue:create' "$FAKE_GH_LOG" && echo true || echo false)"
assert_eq 'missing tree refusal is explicit' true \
  "$(grep -Fq 'refusing to create' "$test_tmp/no-tree.log" && echo true || echo false)"

# roadmap.body_check_command (night.json): a ready-for-agent feature ticket's body must pass the target's check.
body_check_log="$test_tmp/body-check.log" body_cfg="$test_tmp/body-check-config" body_none="$test_tmp/body-check-none"
mkdir -p "$body_cfg" "$body_none"
cat > "$test_tmp/body-check.sh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$1" >> "$body_check_log"
grep -q 'delivery form' "\$1" && exit 0
echo 'R1: missing delivery form'
exit 1
SH
chmod +x "$test_tmp/body-check.sh"
printf '{"roadmap":{"body_check_command":"%s"}}\n' "$test_tmp/body-check.sh" > "$body_cfg/night.json"
cat > "$test_tmp/baseline-bad.md" <<'BODY'
Feature body without roadmap sections.
BODY
cat > "$test_tmp/feature-bad.md" <<'BODY'
Feature body without the target-specific section.

## What to build

Implement the feature.

## Paths

- engine/roadmap-body-check.sh

## Acceptance criteria

- [ ] The feature body is checked.
BODY
cat > "$test_tmp/feature-good.md" <<'BODY'
Feature body.

## What to build

Implement the feature.

## Paths

- engine/roadmap-body-check.sh

## Acceptance criteria

- [ ] The feature body is checked.

delivery form: Agent tool and /chat/ UI block.
BODY
ZF_ROADMAP_TREE_CACHE_FILE="$test_tmp/tree.json"
export ZF_ROADMAP_TREE_CACHE_FILE FAKE_LINK_FAIL=0

: > "$FAKE_GH_LOG"
if ZF_CONFIG_ROOT="$body_none" guarded_write gh issue create --repo "$REPO" --title 'Missing roadmap sections' \
  --body-file "$test_tmp/baseline-bad.md" --label ready-for-agent,enhancement \
  > "$test_tmp/baseline-refused.stdout" 2> "$test_tmp/baseline-refused.stderr"; then
  baseline_refused_rc=0
else
  baseline_refused_rc=$?
fi
assert_eq 'ready-for-agent feature missing baseline sections is refused with rc 64' 64 "$baseline_refused_rc"
assert_eq 'baseline refusal does not call gh issue create' false \
  "$(grep -Eq '^issue create ' "$FAKE_GH_LOG" && echo true || echo false)"
assert_eq 'baseline refusal names the missing section' true \
  "$(grep -Fq 'missing required section: ## What to build' "$test_tmp/baseline-refused.stderr" && echo true || echo false)"

: > "$body_check_log"; : > "$FAKE_GH_LOG"
if ZF_CONFIG_ROOT="$body_cfg" guarded_write gh issue create --repo "$REPO" --title 'Agent feature' \
  --body-file "$test_tmp/feature-bad.md" --label ready-for-agent,enhancement \
  > "$test_tmp/body-check-refused.stdout" 2> "$test_tmp/body-check-refused.stderr"; then
  body_refused_rc=0
else
  body_refused_rc=$?
fi
assert_eq 'ready-for-agent feature whose check exits 1 is refused with rc 64' 64 "$body_refused_rc"
assert_eq 'refused feature ticket does not call gh issue create' false \
  "$(grep -Eq '^issue create ' "$FAKE_GH_LOG" && echo true || echo false)"
assert_eq 'refusal prints the check output' true \
  "$(grep -Fq 'R1: missing delivery form' "$test_tmp/body-check-refused.stderr" && echo true || echo false)"
assert_eq 'check ran on the body file' true \
  "$(grep -Fq "$test_tmp/feature-bad.md" "$body_check_log" && echo true || echo false)"

: > "$body_check_log"; : > "$FAKE_GH_LOG"
FAKE_NEXT_ISSUE=99020 export FAKE_NEXT_ISSUE
body_ok_url="$(ZF_CONFIG_ROOT="$body_cfg" guarded_write gh issue create --repo "$REPO" --title 'Domain pack Agent feature' \
  --body-file "$test_tmp/feature-good.md" --label ready-for-agent,enhancement)"
assert_eq 'ready-for-agent feature whose check exits 0 is created' \
  'https://github.com/example-maintainer/example-repo/issues/99020' "$body_ok_url"

: > "$body_check_log"; : > "$FAKE_GH_LOG"
FAKE_NEXT_ISSUE=99021 export FAKE_NEXT_ISSUE
bug_url="$(ZF_CONFIG_ROOT="$body_cfg" guarded_write gh issue create --repo "$REPO" --title 'Domain pack Agent bug' \
  --body-file "$test_tmp/feature-bad.md" --label ready-for-agent,bug)"
assert_eq 'bug-labelled ticket skips the body check and is created' \
  'https://github.com/example-maintainer/example-repo/issues/99021' "$bug_url"
assert_eq 'bug-labelled ticket does not run the check' 0 "$(wc -l < "$body_check_log")"

: > "$body_check_log"; : > "$FAKE_GH_LOG"
FAKE_NEXT_ISSUE=99022 export FAKE_NEXT_ISSUE
none_url="$(ZF_CONFIG_ROOT="$body_none" guarded_write gh issue create --repo "$REPO" --title 'Domain pack Agent feature' \
  --body-file "$test_tmp/feature-bad.md" --label ready-for-agent,enhancement)"
assert_eq 'without roadmap.body_check_command nothing runs and the ticket is created' \
  'https://github.com/example-maintainer/example-repo/issues/99022' "$none_url"
assert_eq 'without roadmap.body_check_command the check does not run' 0 "$(wc -l < "$body_check_log")"
: > "$body_check_log"; : > "$FAKE_GH_LOG"
FAKE_NEXT_ISSUE=99023 export FAKE_NEXT_ISSUE
incident_url="$(ZF_CONFIG_ROOT="$body_cfg" guarded_write gh issue create --repo "$REPO" --title 'Automated dispatch rule validation incident' \
  --label pipeline-system --label ready-for-agent --body 'Incident body without feature sections.')"
assert_eq 'ci-checks incident shape (pipeline-system, inline body) is created under a refusing check' \
  'https://github.com/example-maintainer/example-repo/issues/99023' "$incident_url"
assert_eq 'pipeline-system ticket does not run the check' 0 "$(wc -l < "$body_check_log")"
unset ZF_ROADMAP_TREE_CACHE_FILE

path_repo="$test_tmp/path-repo"
engine_issue_repo='example-owner/engine-fixture'
mkdir -p "$path_repo/engine/bin"
git init --quiet --initial-branch=main "$path_repo"
printf 'tracked\n' > "$path_repo/engine/existing.sh"
printf 'worker\n' > "$path_repo/engine/bin/worker"
git -C "$path_repo" add engine/existing.sh engine/bin/worker
git -C "$path_repo" -c user.name=Fixture -c user.email=fixture@example.invalid commit --quiet -m fixture
git -C "$path_repo" update-ref refs/remotes/origin/main HEAD
mv "$path_repo/engine/existing.sh" "$path_repo/engine/working-copy-only.sh"
ZF_ROADMAP_TREE_CACHE_FILE="$test_tmp/tree.json"
ZF_ENGINE_REPO="$engine_issue_repo"
FAKE_ISSUE_TITLE='Unrelated follow-up' FAKE_ISSUE_BODY='Evidence' FAKE_ISSUE_LABELS=needs-triage
FAKE_LINK_FAIL=0 FAKE_FULL_EPIC=''
export ZF_ROADMAP_TREE_CACHE_FILE ZF_ENGINE_REPO FAKE_ISSUE_TITLE FAKE_ISSUE_BODY FAKE_ISSUE_LABELS FAKE_LINK_FAIL FAKE_FULL_EPIC

assert_path_create() {
  local name="$1" repo="$2" body="$3" expected="$4" rc
  local title='Unrelated follow-up' body_option=--body-file body_value="$test_tmp/path-body.md"
  shift 4
  if [[ "${1:-}" == --inline-body ]]; then body_option=--body; body_value="$body"; shift; fi
  if [[ "${1:-}" == --title ]]; then title="$2"; shift 2; fi
  : > "$FAKE_GH_LOG"
  printf '%s\n' "$body" > "$test_tmp/path-body.md"
  if FAKE_ISSUE_TITLE="$title" ZF_REPO="$repo" ZF_REPO_DIR="$path_repo" bash "$SCRIPT_DIR/roadmap-issue-create.sh" \
    gh issue create --repo "$repo" --title "$title" "$body_option" "$body_value" "$@" \
    > "$test_tmp/path-create.stdout" 2> "$test_tmp/path-create.stderr"; then
    rc=0
  else
    rc=$?
  fi
  assert_eq "$name exit status" "$expected" "$rc"
  if [[ "$expected" == 0 ]]; then
    assert_eq "$name reaches issue creation" true "$(grep -Eq '^issue create ' "$FAKE_GH_LOG" && echo true || echo false)"
  else
    assert_eq "$name does not create an issue" false "$(grep -Eq '^issue create ' "$FAKE_GH_LOG" && echo true || echo false)"
  fi
}

host_path='~/.sample/supervisor/runner.py'
assert_path_create 'tracked path on origin/main' "$engine_issue_repo" 'Update engine/existing.sh.' 0
assert_path_create 'host path without an engine path' "$engine_issue_repo" "Update \`$host_path\`." 64
assert_eq 'refusal names the missing host path' true "$(grep -Fq "$host_path" "$test_tmp/path-create.stderr" && echo true || echo false)"
assert_eq 'refusal explains where to send the host half' true "$(grep -Fq 'split the host half to its owner' "$test_tmp/path-create.stderr" && echo true || echo false)"
assert_path_create 'inline body lists every missing path' "$engine_issue_repo" "Update $host_path and missing/second.sh." 64 --inline-body
assert_eq 'refusal names the second missing path' true "$(grep -Fq 'missing/second.sh' "$test_tmp/path-create.stderr" && echo true || echo false)"
assert_path_create 'mixed paths' "$engine_issue_repo" "Update $host_path and \`engine/existing.sh\`." 0
assert_path_create 'working copy only is not on origin/main' "$engine_issue_repo" 'Update engine/working-copy-only.sh.' 64
assert_path_create 'a design with no path passes' "$engine_issue_repo" 'Measure the design. See https://example.org/reference/file.md.' 0
assert_path_create 'an empty host owner does not exempt the body' "$engine_issue_repo" "Update $host_path
Host-only: " 64
assert_path_create 'host-only ticket passes' "$engine_issue_repo" "Update $host_path
Host-only: example-owner" 0 --label ready-for-agent
assert_eq 'host-only ticket is assigned to its owner' true "$(grep -Eq '^issue create .*--assignee example-owner' "$FAKE_GH_LOG" && echo true || echo false)"
assert_eq 'host-only ticket is held out of factory dispatch' true "$(grep -Eq '^issue create .*--label on-hold' "$FAKE_GH_LOG" && echo true || echo false)"
assert_path_create 'ready ticket with only an external path is refused' "$engine_issue_repo" \
  $'## Paths\n- .agents/skills/web-advisor-provider/ask.cjs' 64 --label ready-for-agent
assert_eq 'ready ticket refusal names its external path' true \
  "$(grep -Fq '.agents/skills/web-advisor-provider/ask.cjs' "$test_tmp/path-create.stderr" && echo true || echo false)"
assert_path_create 'ready ticket with the extensionless engine worker path is accepted' "$engine_issue_repo" \
  $'## What to build\nValidate the engine worker path.\n\n## Paths\n- engine/bin/worker\n\n## Acceptance criteria\n- [ ] The existing extensionless worker path is accepted.' \
  0 --title 'Domain pack worker path' --label ready-for-agent
assert_path_create 'other repositories retain existing behavior' example-maintainer/example-repo "Update $host_path." 0

nomatch_issue='{"number":99300,"title":"Fresh cleanup request","body":"","labels":[{"name":"needs-info"}]}'
: > "$FAKE_GH_LOG"
nomatch_rc=0
roadmap_place_issue "$test_tmp/topic-tree.json" 99300 "$nomatch_issue" "" "" needs-info >/dev/null 2>"$test_tmp/nomatch.stderr" || nomatch_rc=$?
assert_eq 'no title-topic match outside needs-triage exits 0' 0 "$nomatch_rc"
assert_eq 'no-match warning names the issue' true "$(grep -Fq 'no title-topic match for #99300' "$test_tmp/nomatch.stderr" && echo true || echo false)"
assert_eq 'no-match outside needs-triage adds no sub-issue link' '' \
  "$(sed -nE 's#^api repos/example-maintainer/example-repo/issues/([0-9]+)/sub_issues .*#\1#p' "$FAKE_GH_LOG")"

echo 'roadmap-issue-create.test.sh: PASS'
