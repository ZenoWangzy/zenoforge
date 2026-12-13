#!/usr/bin/env bash
set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp" "$test_env_root"' EXIT
legacy_bot_comment_marker='<!-- v''ecta-agent-comment -->'
mkdir -p "$tmp/bin"
cat > "$tmp/bin/gh" <<'FAKE_GH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$FAKE_GH_LOG"
assert_coord_issue_lock() {
  [[ -n "${FAKE_COORD_TEST_REMOTE:-}" ]] || return 0
  local oid record
  oid="$(git --git-dir="$FAKE_COORD_TEST_REMOTE" rev-parse "refs/claims/$FAKE_COORD_TEST_KEY" 2>/dev/null)" || {
    echo 'assert_coord_issue_lock: claim ref missing' >&2
    exit 91
  }
  record="$(git --git-dir="$FAKE_COORD_TEST_REMOTE" cat-file blob "$oid:claim.json")" || {
    echo 'assert_coord_issue_lock: claim.json unreadable' >&2
    exit 91
  }
  jq -e --arg key "$FAKE_COORD_TEST_KEY" '.key == $key' <<<"$record" >/dev/null || {
    echo 'assert_coord_issue_lock: claim key mismatch' >&2
    exit 91
  }
  jq -e '.owner != null' <<<"$record" >/dev/null || {
    echo 'assert_coord_issue_lock: claim owner null' >&2
    exit 91
  }
}
case "${1:-}:${2:-}" in
  label:list)
    cat "$FAKE_LABELS"
    ;;
  label:create)
    label="${3:?}"
    grep -qx -- "$label" "$FAKE_LABELS" || printf '%s\n' "$label" >> "$FAKE_LABELS"
    ;;
  api:--method)
    assert_coord_issue_lock
    [[ "${FAKE_GH_LIST_FAIL:-0}" != 1 ]] || exit 42
    jq -c 'if length == 0 then [[]] else [.[0:1], .[1:]] end' "$FAKE_ISSUES"
    ;;
  issue:create)
    assert_coord_issue_lock
    title=""; body_file=""; previous=""; labels=()
    for arg in "$@"; do
      case "$previous" in
        --title) title="$arg" ;;
        --body-file) body_file="$arg" ;;
        --label) labels+=("$arg") ;;
      esac
      previous="$arg"
    done
    [[ -n "$title" && -r "$body_file" ]]
    number="$(cat "$FAKE_NEXT_NUMBER")"
    printf '%s\n' "$((number + 1))" > "$FAKE_NEXT_NUMBER"
    labels_json="$(printf '%s\n' "${labels[@]}" | jq -R . | jq -s 'map({name:.})')"
    jq --argjson number "$number" --arg title "$title" --argjson labels "$labels_json" --rawfile body "$body_file" \
      '. + [{number:$number,title:$title,body:$body,state:"OPEN",labels:$labels}]' \
      "$FAKE_ISSUES" > "$FAKE_ISSUES.tmp"
    mv "$FAKE_ISSUES.tmp" "$FAKE_ISSUES"
    printf 'https://github.com/test/repo/issues/%s\n' "$number"
    ;;
  issue:comment)
    number="${3:-}"; body_file=""; previous=""
    for arg in "$@"; do
      [[ "$previous" != --body-file ]] || body_file="$arg"
      previous="$arg"
    done
    [[ "$number" =~ ^[1-9][0-9]*$ && -r "$body_file" ]]
    jq -cn --argjson number "$number" --rawfile body "$body_file" '{number:$number,body:$body}' \
      >> "$FAKE_COMMENTS"
    ;;
  issue:view)
    jq -ce --argjson number "${3:?}" '[.[] | select(.number == $number)][0]' "$FAKE_ISSUES"
    ;;
  issue:edit)
    echo '{}'
    ;;
  api:repos/*/issues/*/sub_issues)
    echo '{}'
    ;;
  api:repos/*/issues/*)
    echo 501000
    ;;
  *) echo "unexpected fake gh call: $*" >&2; exit 90 ;;
esac
FAKE_GH
chmod +x "$tmp/bin/gh"

export ZF_GH_REAL_CLI="$tmp/bin/gh"
export PATH="$SCRIPT_DIR/gh-shim:$tmp/bin:$PATH"
gh() { command gh "$@"; }
export -f gh
export FAKE_GH_LOG="$tmp/gh.log"
export FAKE_ISSUES="$tmp/issues.json"
export FAKE_COMMENTS="$tmp/comments.jsonl"
export FAKE_NEXT_NUMBER="$tmp/next-number"
export FAKE_LABELS="$tmp/labels"
printf '[{"number":4999,"title":"Unrelated open issue","body":"no class marker","state":"OPEN","labels":[{"name":"pipeline-system"}]}]\n' > "$FAKE_ISSUES"
: > "$FAKE_LABELS"
printf '%s\n' pipeline-system ready-for-agent bug priority:top needs-triage > "$FAKE_LABELS"
: > "$FAKE_GH_LOG"
: > "$FAKE_COMMENTS"
printf '5001\n' > "$FAKE_NEXT_NUMBER"
printf 'first observation\n' > "$tmp/first.md"
printf 'same class, new run evidence\n%s\n' "$legacy_bot_comment_marker" > "$tmp/repeat.md"
printf 'distinct class\n' > "$tmp/distinct.md"
printf 'first product red\n' > "$tmp/product.md"
printf 'repeat product red\n' > "$tmp/product-repeat.md"
printf '%s' 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/R0cAAAAASUVORK5CYII=' | base64 -d > "$tmp/reproduction.png"

run_upsert() {
  ZF_ISSUE_LOCK_DIR="$tmp/locks" ZF_GH_REPO=test/repo \
    bash "$SCRIPT_DIR/pipeline-issue-upsert.sh" "$@"
}
run_zf_upsert() {
  ZF_ISSUE_LOCK_DIR="$tmp/locks-example" ZF_GH_REPO=example-maintainer/example-repo \
    REPO=example-maintainer/example-repo ZF_ROADMAP_TREE_CACHE_FILE="$tmp/roadmap-tree.json" \
    MODEL_POLICY_FILE="$tmp/model-policy.json" \
    bash "$SCRIPT_DIR/pipeline-issue-upsert.sh" "$@"
}

for supplied_marker in '<!-- vecta-incident-class:caller-marker -->' '<!-- zf-incident-class:caller-marker -->'; do
  printf 'caller supplied marker: %s\n' "$supplied_marker" > "$tmp/caller-marker.md"
  if run_upsert --class caller-marker --title 'Caller supplied marker' --body-file "$tmp/caller-marker.md" \
    2>"$tmp/caller-marker.err"; then
    echo 'not ok - caller-supplied class markers must be refused' >&2
    exit 1
  fi
  grep -Fq 'body must not supply its own class marker' "$tmp/caller-marker.err"
  [[ ! -s "$FAKE_GH_LOG" ]]
done

if gh issue create --label 'needs-triage, pipeline-system' --title 'bypass attempt' --body-file "$tmp/first.md" 2>"$tmp/refusal"; then
  echo 'not ok - hand gh shim must reject direct pipeline-system issue creation' >&2
  exit 1
fi
grep -Fq 'pipeline-issue-upsert.sh' "$tmp/refusal"
[[ ! -s "$FAKE_GH_LOG" ]]
gh issue comment 4999 --body-file "$tmp/first.md"
grep -Fq 'issue comment 4999 --body-file' "$FAKE_GH_LOG"
: > "$FAKE_GH_LOG"
: > "$FAKE_COMMENTS"

run_upsert --class merge-health-probe --title 'Merge health probe fails' --body-file "$tmp/first.md" --attach "$tmp/reproduction.png"
jq -e 'length == 1 and any(.[0].labels[]; .name == "pipeline-system") and any(.[0].labels[]; .name == "ready-for-agent")' \
  <(jq '[.[] | select(.number == 5001)]' "$FAKE_ISSUES") >/dev/null
jq -e --arg legacy "$legacy_bot_comment_marker" '[.[] | select(.number == 5001)][0].body | contains("<!-- zf-incident-class:merge-health-probe -->") and contains("<!-- zf-agent-comment -->") and (contains($legacy) | not)' \
  "$FAKE_ISSUES" >/dev/null

run_upsert --class merge-health-probe --title 'Merge health probe fails again' --body-file "$tmp/repeat.md" --attach "$tmp/reproduction.png"
[[ "$(jq 'length' "$FAKE_ISSUES")" == 2 ]]
[[ "$(wc -l < "$FAKE_COMMENTS" | tr -d ' ')" == 1 ]]
jq -se --arg legacy "$legacy_bot_comment_marker" '.[0] as $comment | $comment.number == 5001 and ($comment.body | contains("same class, new run evidence") and contains("<!-- zf-agent-comment -->") and (contains($legacy) | not))' \
  "$FAKE_COMMENTS" >/dev/null
[[ "$(grep -c '^issue create ' "$FAKE_GH_LOG")" == 1 ]]
grep -Fq "issue create --repo test/repo" "$FAKE_GH_LOG"
grep -Fq -- "--attach $tmp/reproduction.png" "$FAKE_GH_LOG"
grep -Fq "issue comment 5001 --repo test/repo" "$FAKE_GH_LOG"
grep -Fq 'api --method GET --paginate --slurp repos/test/repo/issues' "$FAKE_GH_LOG"
echo 'ok - second occurrence of an open class comments on the existing issue'

run_upsert --class dispatch-queue-timeout --title 'Dispatch queue timeout' --body-file "$tmp/distinct.md"
[[ "$(jq 'length' "$FAKE_ISSUES")" == 3 ]]
echo 'ok - distinct class creates its own issue'

cat > "$tmp/roadmap-tree.json" <<'JSON'
{"roots":[{"number":900,"title":"the product roadmap","state":"open","labels":["roadmap"],"children":[{"number":910,"title":"开发流水线与运行稳定","state":"open","milestone":"开发流水线与运行稳定","labels":["roadmap-theme"],"children":[{"number":912,"title":"Automation issue tracking","state":"open","labels":["roadmap-epic"],"children":[]}]},{"number":911,"title":"产品研发","state":"open","milestone":"产品研发","labels":["roadmap-theme"],"children":[{"number":913,"title":"待归类","state":"open","labels":["roadmap-epic"],"children":[]}]}]}]}
JSON
printf '{"switches":{"roadmap-order":false}}\n' > "$tmp/model-policy.json"
printf 'roadmap parent must be attached\n' > "$tmp/roadmap.md"
ZF_ISSUE_LOCK_DIR="$tmp/locks-example" ZF_GH_REPO=example-maintainer/example-repo \
  REPO=example-maintainer/example-repo ZF_ROADMAP_TREE_CACHE_FILE="$tmp/roadmap-tree.json" \
  MODEL_POLICY_FILE="$tmp/model-policy.json" FAKE_NEXT_NUMBER="$tmp/next-number" \
    bash "$SCRIPT_DIR/pipeline-issue-upsert.sh" --class roadmap-parent-regression \
      --title 'Automation issue tracking pipeline regression' --body-file "$tmp/roadmap.md"
grep -Fq 'api repos/example-maintainer/example-repo/issues/912/sub_issues --method POST' "$FAKE_GH_LOG"
echo 'ok - the product pipeline-system issue is attached to the roadmap epic before upsert succeeds'

product_class=ci-example-pack-0123456789abcdef0123456789abcdef01234567
run_zf_upsert --lane product --class "$product_class" --title '主线 CI Example 测试失败' --body-file "$tmp/product.md"
product_issue="$(jq -r --arg marker "<!-- zf-incident-class:$product_class -->" '.[] | select((.body // "") | contains($marker)) | .number' "$FAKE_ISSUES")"
jq -e --argjson number "$product_issue" '.[] | select(.number==$number)
  | ([.labels[].name] | sort) == ["auto-filed","bug","needs-triage","priority:top"]' "$FAKE_ISSUES" >/dev/null
! grep -Fq 'api repos/example-maintainer/example-repo/issues/913/sub_issues --method POST' "$FAKE_GH_LOG"
echo 'ok - unmatched product lane issue stays in triage without a roadmap parent'
[[ "$(jq 'length' "$FAKE_ISSUES")" == 5 ]]
run_zf_upsert --lane product --class "$product_class" --title '主线 CI Example 测试再次失败' --body-file "$tmp/product-repeat.md"
[[ "$(jq 'length' "$FAKE_ISSUES")" == 5 ]]
[[ "$(wc -l < "$FAKE_COMMENTS" | tr -d ' ')" == 2 ]]
jq -se --argjson number "$product_issue" 'any(.[]; .number==$number and (.body | contains("repeat product red")))' \
  "$FAKE_COMMENTS" >/dev/null
jq -se --argjson number "$product_issue" 'any(.[]; .number==$number and (.body | contains("Repeated occurrence for product class")))' \
  "$FAKE_COMMENTS" >/dev/null
last_list_call="$(grep '^api ' "$FAKE_GH_LOG" | tail -n 1)"
[[ "$last_list_call" != *"labels=pipeline-system"* ]]
echo 'ok - product lane upserts bug, priority:top, needs-triage without pipeline-system label'

printf 'incident evidence\n' > "$tmp/incident.md"
run_upsert --class incident-intake-fixture --title 'Bell incident intake fixture' --body-file "$tmp/incident.md" --label incident
jq -e --arg marker '<!-- zf-incident-class:incident-intake-fixture -->' \
  '[.[] | select((.body // "") | contains($marker))][0]
   | ([.labels[].name] | sort) == ["auto-filed","incident","pipeline-system","ready-for-agent"]' "$FAKE_ISSUES" >/dev/null
grep -Fxq incident "$FAKE_LABELS"
grep -Fxq auto-filed "$FAKE_LABELS"
[[ "$(jq 'length' "$FAKE_ISSUES")" == 6 ]]
echo 'ok - custom incident label preserves the pipeline-system lane and creates the missing repository label'

if FAKE_GH_LIST_FAIL=1 run_upsert --class unreadable-list --title 'Do not lose issue' --body-file "$tmp/distinct.md" >/dev/null 2>&1; then
  echo 'not ok - unreadable issue list must refuse creation' >&2
  exit 1
fi
[[ "$(jq 'length' "$FAKE_ISSUES")" == 6 ]]
[[ "$(grep -c '^issue create ' "$FAKE_GH_LOG")" == 5 ]]
echo 'ok - unreadable issue list fails closed without creating a duplicate'

mkdir -p "$tmp/refuse-cfg"
printf '#!/usr/bin/env bash\necho "R1: refused"\nexit 1\n' > "$tmp/refuse-check.sh"
chmod +x "$tmp/refuse-check.sh"
printf '{"roadmap":{"body_check_command":"%s"}}\n' "$tmp/refuse-check.sh" > "$tmp/refuse-cfg/night.json"
refuse_out="$(ZF_CONFIG_ROOT="$tmp/refuse-cfg" run_zf_upsert --class refusing-target-check \
  --title 'Automation issue tracking incident' --body-file "$tmp/incident.md")"
[[ "$refuse_out" == *'for class refusing-target-check'* ]]
echo 'ok - a refusing roadmap.body_check_command does not block a pipeline-system incident'

coord_remote="$tmp/coord-remote.git"
coord_repo="$tmp/coord-repo"
coord_class=coordinated-create
coord_key="lock-issue-create-$coord_class"
git init --bare --quiet "$coord_remote"
git init --quiet "$coord_repo"
git -C "$coord_repo" remote add origin "$coord_remote"
write_coord_ref() {
  local filename="$1" ref="$2" contents="$3" blob tree commit
  blob="$(printf '%s\n' "$contents" | git --git-dir="$coord_remote" hash-object -w --stdin)"
  tree="$(printf '100644 blob %s\t%s\n' "$blob" "$filename" | git --git-dir="$coord_remote" mktree)"
  commit="$(GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.invalid GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.invalid \
    git --git-dir="$coord_remote" commit-tree "$tree" -m fixture)"
  git --git-dir="$coord_remote" update-ref "$ref" "$commit"
}
write_coord_ref claim.json refs/claims/event-fixture \
  '{"proto":1,"version":1,"key":"event-fixture","owner":null,"owner_kind":"event","subject":"fixture","unit":"event-fixture","stage":"alert","expires_at":0}'
write_coord_ref control.json refs/coord/control '{"proto":1,"primary":null,"drain":[],"min_proto":1}'
write_coord_ref worker.json refs/status/test-upsert \
  "$(jq -cn --argjson at "$(date -u +%s)" '{proto:1,host:"test-upsert",instance:"fixture",heartbeat_at:$at,draining:false,caps:{os:"linux",arch:"x86_64",cli:{gh:"ok"}}}')"
printf 'coordination lock fixture\n' > "$tmp/coordinated.md"
issue_count_before="$(jq 'length' "$FAKE_ISSUES")" || {
  echo 'not ok - issue list is valid JSON before coordinated upsert' >&2
  exit 1
}
if ! FAKE_COORD_TEST_REMOTE="$(git -C "$coord_repo" remote get-url origin)" FAKE_COORD_TEST_KEY="$coord_key" \
  ZF_COORD=on REPO_DIR="$coord_repo" ZF_REPO_DIR="$coord_repo" ZF_ENGINE_DIR="$SCRIPT_DIR" ZF_HOST_ID=test-upsert \
  ZF_ISSUE_LOCK_DIR="$tmp/coord-locks" ZF_GH_REPO=test/repo REPO=test/repo \
  bash "$SCRIPT_DIR/pipeline-issue-upsert.sh" --class "$coord_class" \
    --title 'Coordinated issue create' --body-file "$tmp/coordinated.md" >/dev/null; then
  echo 'not ok - coordinated issue upsert completes under a shared claim' >&2
  exit 1
fi
issue_count="$(jq 'length' "$FAKE_ISSUES")" || {
  echo 'not ok - coordinated issue upsert issue list is valid JSON' >&2
  exit 1
}
[[ "$issue_count" == "$((issue_count_before + 1))" ]] || {
  echo 'not ok - coordinated issue upsert creates exactly one issue' >&2
  exit 1
}
coord_oid="$(git --git-dir="$coord_remote" rev-parse "refs/claims/$coord_key")" || {
  echo 'not ok - coordinated issue upsert publishes its shared claim' >&2
  exit 1
}
coord_claim="$(git --git-dir="$coord_remote" cat-file blob "$coord_oid:claim.json")" || {
  echo 'not ok - coordinated issue upsert claim record is readable' >&2
  exit 1
}
jq -e --arg key "$coord_key" '.key == $key and .owner == null and .release_reason == "released"' \
  <<<"$coord_claim" >/dev/null || {
    echo 'not ok - coordinated issue upsert releases its shared claim after creation' >&2
    exit 1
  }
coord_owner="$(jq -er '.last_owner | select(type == "string" and length > 0)' <<<"$coord_claim")" || {
  echo 'not ok - released issue-create claim records its previous owner' >&2
  exit 1
}
if ZF_COORD=on REPO_DIR="$coord_repo" ZF_REPO_DIR="$coord_repo" ZF_ENGINE_DIR="$SCRIPT_DIR" ZF_HOST_ID=test-upsert \
  ZF_COORD_SCOPE="issue-create:$coord_key" ZF_COORD_OWNER="$coord_owner" \
  bash -c 'source "$ZF_ENGINE_DIR/config.sh"; source "$ZF_ENGINE_DIR/lib.d/transport.sh"; coord_source_if_enabled; coord_assert_write_scope issue-create' \
    >/dev/null 2>&1; then
  echo 'not ok - a released issue-create claim must not authorize writes' >&2
  exit 1
fi
echo 'ok - coordinated issue upsert holds a shared claim through list and create, then releases it'

jq '. + [{number:4998,title:"Legacy incident",body:"<!-- vecta-incident-class:legacy-marker-fixture -->",state:"OPEN",labels:[{name:"pipeline-system"}]}]' \
  "$FAKE_ISSUES" > "$tmp/issues-with-legacy.json"
mv "$tmp/issues-with-legacy.json" "$FAKE_ISSUES"
printf 'legacy class follow-up\n' > "$tmp/legacy-repeat.md"
legacy_issue_count="$(jq 'length' "$FAKE_ISSUES")"
run_upsert --class legacy-marker-fixture --title 'Legacy incident repeats' --body-file "$tmp/legacy-repeat.md" >/dev/null
[[ "$(jq 'length' "$FAKE_ISSUES")" == "$legacy_issue_count" ]]
grep -Fq 'issue comment 4998 --repo test/repo' "$FAKE_GH_LOG"
jq -se 'any(.[]; .number == 4998 and (.body | contains("legacy class follow-up")))' "$FAKE_COMMENTS" >/dev/null
echo 'ok - a legacy incident-class marker deduplicates into the existing issue'
if refused="$("$SCRIPT_DIR/gh-shim/gh" pr merge 7 --squash 2>&1)"; then false; else [[ $? == 65 && "$refused" == *tools/merge-pr.sh* ]]; fi
ZF_LAND_MERGE_CONTEXT=1 "$SCRIPT_DIR/gh-shim/gh" pr merge 7 --squash >/dev/null 2>&1 && false || [[ $? == 90 ]]
echo 'ok - the gh shim refuses a bare pr merge and passes one from the land context'
