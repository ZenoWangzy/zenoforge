#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/test-env.sh"
engine="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
export REPO=fixture/project REPO_DIR="$test_env_root/project" DRY_RUN=0 AGENT_DRY_RUN=0
export ZF_REPO="$REPO" ZF_REPO_DIR="$REPO_DIR"
git init -q -b main "$REPO_DIR"
source "$engine/lib.sh"
cd "$REPO_DIR"
git config user.name fixture
git config user.email fixture@example.invalid
root=.zenoforge/evidence/guarded-review/41
objects="$AGENT_HOME/delivery-evidence/objects"
mkdir -p "$root/42" "$objects" packages/demo
store() {
  local key
  key="$(sha256sum <"$1" | cut -d' ' -f1)"
  cp "$1" "$objects/$key"
  printf '%s' "$key"
}
state_merge 41 '. + {state:"ready-for-agent", guarded:true, guarded_at:"2026-02-01T12:00:00Z",
  risk_class:"P2", level:"L4", brief_md:"Fix the reader", merge_conditions_md:"Run the reader test",
  expected_packages:["packages/demo"],required_test_paths:["packages/demo/read.test.js"]}'
state_read 41 | jq '{version:1,repo:"fixture/project",issue:41,author_sha256:("a"*64),approver_sha256:("c"*64),
  guarded_at,brief_md,merge_conditions_md,expected_packages,required_test_paths}' >"$test_env_root/scope"
scope="$(store "$test_env_root/scope")"
printf '%s\n' "$scope" >"$root/scope.sha256"
echo old >packages/demo/read.test.js
git add . && git commit -qm assignment
base="$(git rev-parse HEAD)"
git switch -qc topic
echo fixed >packages/demo/read.test.js
git commit -qam fix
export head="$(git rev-parse HEAD)"
git switch -q main
printf -- '- Fixed point: %s\n- Head: %s\nVERDICT: READY\n' "$base" "$head" >"$test_env_root/review"
review="$(store "$test_env_root/review")"
index="$root/42/$head.json"
jq -n --arg base "$base" --arg head "$head" --arg scope "$scope" --arg review "$review" \
  --arg login "$(printf worker | sha256sum | cut -d' ' -f1)" \
  '{version:1,repo:"fixture/project",issue:41,pr:42,$base,$head,expires_at:"2099-01-01T00:00:00Z",
    author_sha256:("a"*64),reviewer_sha256:("b"*64),approver_sha256:("c"*64),
    pr_author_sha256:$login,scope_sha256:$scope,review_sha256:$review}' >"$index"
git add . && git commit -qm approval
cat >"$test_env_bin/gh" <<'SH'
#!/usr/bin/env bash
set -eu
case "$2" in
  repos/fixture/project/pulls/42)
    jq -n --arg head "$head" --arg main "$(git -C "$REPO_DIR" rev-parse main)" \
      '{number:42,state:"open",body:"Refs #41",user:{login:"worker"},base:{sha:$main,ref:"main",repo:{full_name:"fixture/project"}},head:{sha:$head,repo:{full_name:"fixture/project"}}}' ;;
  repos/fixture/project/issues/41) echo '{"state":"open","number":41,"labels":[]}' ;;
  repos/fixture/project/git/ref/heads/main) git -C "$REPO_DIR" rev-parse main ;;
  *) exit 1 ;;
esac
SH
chmod +x "$test_env_bin/gh"
export PATH="$test_env_bin:$PATH"
check() { bash "$engine/guarded-review.sh" "$1" 41 42 "$head"; }
deny() {
  if "$@" >"$test_env_root/out" 2>"$test_env_root/error"; then echo "unexpected acceptance: $*" >&2; exit 1; fi
}
approve() {
  jq "$1" "$test_env_root/index" >"$index"
  git commit -qam approval
}
probe() { guarded_review_check 41 42 "$head" "" ""; }
cp "$index" "$test_env_root/index"
for change in '.reviewer_sha256=.author_sha256' '.expires_at="2020-01-01T00:00:00Z"' '.issue=43' '.pr_author_sha256=("0"*64)'; do
  approve "$change"
  deny probe
done
approve '.'
original_head="$head"
for file in packages/demo/install.sql packages/demo/untested.js; do
  git switch -q --detach "$base"
  if [[ "$file" == *.sql ]]; then echo fixed >packages/demo/read.test.js; fi
  echo changed >"$file"
  git add . && git commit -qm candidate
  head="$(git rev-parse HEAD)"
  git switch -q main
  sed "s/$original_head/$head/" "$test_env_root/review" >"$test_env_root/other"
  jq --arg head "$head" --arg review "$(store "$test_env_root/other")" '.head=$head | .review_sha256=$review' \
    "$index" >"$root/42/$head.json"
  git add . && git commit -qm candidate-approval
  deny probe
  if [[ "$file" == *.sql ]]; then
    grep -q 'migration' "$test_env_root/error"
  else
    grep -q 'missing required test' "$test_env_root/error"
  fi
done
head="$original_head"
state_merge 41 '.run.evidence.review_verdict="NOT_READY"'
deny check admit
state_read 41 | jq -e '.run.evidence=={review_verdict:"NOT_READY"}'
state_merge 41 'del(.run)'
check check | jq -e '.status=="eligible"'
state_read 41 | jq -e '.run==null'
check admit | jq -e '.status=="admitted"'
check admit | jq -e '.status=="unchanged"'
state_read 41 | jq -e --arg head "$head" '.state=="ready-for-agent" and .guarded and
  .run.evidence.review_verdict=="READY" and .run.evidence.reviewed_head_sha==$head and .run.evidence.manual_delivery==null'

gh() {
  if [[ "$1 $2" == 'pr view' ]]; then
    printf 'OPEN\t%s\t\n' "$head"
  elif [[ "$1" == api ]]; then
    command gh "$@"
  else
    touch "$test_env_root/mutated"
    return 1
  fi
}
pinned="$(state_read 41 | jq -r '.run.evidence.guarded_review')"
tested="$(git rev-parse main)"
guarded_review_check 41 42 "$head" "$tested" "$pinned" >/dev/null
echo drift >unrelated
git add unrelated && git commit -qm drift
deny merge_pr_and_reconcile 42 title "$test_env_root/review" "$head" 41 "$tested" "$pinned"
grep -q 'main changed' "$test_env_root/error" || { cat "$test_env_root/error"; exit 1; }
[[ ! -e "$test_env_root/mutated" ]]
live="$(git rev-parse main)"
verify() { guarded_review_check 41 42 "$head" "$live" "$pinned"; }
verify >/dev/null
state_merge 41 '.hold={reason:"pause"}'
deny verify
state_merge 41 'del(.hold) | .expected_packages += ["scripts"]'
deny verify
state_merge 41 '.expected_packages=["packages/demo"] | .required_test_paths=[]'
deny verify
state_merge 41 '.required_test_paths=["packages/demo/read.test.js"]'
verify >/dev/null
echo 'VERDICT: NOT_READY' >>"$objects/$review"
deny verify
cp "$test_env_root/review" "$objects/$review"
verify >/dev/null
git rm -q "$index" && git commit -qm withdraw
live="$(git rev-parse main)"
deny verify
echo 'ok - guarded reviews require matching raw evidence, scope, identities and current main under lock'
