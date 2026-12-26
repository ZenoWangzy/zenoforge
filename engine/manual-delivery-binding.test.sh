#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/test-env.sh"
engine="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
export REPO=fixture/project REPO_DIR="$test_env_root/project" DRY_RUN=0 AGENT_DRY_RUN=0
export ZF_REPO="$REPO" ZF_REPO_DIR="$REPO_DIR"
git init -q -b main "$REPO_DIR"
source "$engine/lib.sh"
cd "$REPO_DIR"
git config user.email fixture@example.invalid
git config user.name fixture
mkdir -p packages/demo
echo original >packages/demo/file
git add . && git commit -qm base
base="$(git rev-parse HEAD)"
git switch -qc topic
echo update >packages/demo/file
git commit -qam update
head="$(git rev-parse HEAD)"
git switch -q main
index=".zenoforge/evidence/manual-delivery/41/42/$head.json"
write_approval() {
  mkdir -p "$(dirname "$index")"
  jq -n --arg head "$head" --arg base "$base" --arg repo "$REPO" --arg expiry "$1" \
    '{version:1,issue:41,pr:42,$head,$base,$repo,expires_at:$expiry,expected_packages:["packages/demo"],required_test_paths:[]}' >"$index"
  git add "$index"
  git commit -qm approval
  fixture_parent="$(git rev-parse HEAD)"
  receipt="$(jq -c --arg main "$fixture_parent" --arg sha "$(sha256sum <"$index" | cut -d" " -f1)" \
    '{expected_packages,required_test_paths,run:{evidence:{pr_number:"42",pr_head_sha:.head,reviewed_head_sha:.head,review_verdict:"READY",manual_delivery:{approval:.,index_sha256:$sha,$main,admitted_at:"2025-01-01T00:00:00Z"}}}}' "$index")"
  state_merge 41 ". + $receipt"
}
observed="$head"
gh() {
  case "$2" in
    repos/*/git/ref/heads/main) git rev-parse HEAD ;;
    repos/*/commits/*) printf '%s\n' "$fixture_parent" ;;
    repos/*/pulls/*) jq -n --argjson id "${2##*/}" --arg head "$observed" --arg main "$(git rev-parse HEAD)" \
      --arg branch "${target:-main}" --arg state "${pull_state:-open}" --arg repo "${target_repo:-$REPO}" \
      --arg snapshot "${fixture_snapshot:-$(git rev-parse HEAD)}" \
      '{number:$id,$state,merged:($state=="closed"),base:{ref:$branch,sha:$snapshot,repo:{full_name:$repo}},head:{sha:$head},merge_commit_sha:$main,merged_at:"2025-02-01T00:00:00Z"}' ;;
    *) return 1 ;;
  esac
}
deny() {
  if "$@" >/dev/null; then echo "unexpected acceptance: $*" >&2; exit 1; fi
}
write_approval '2099-01-01T00:00:00Z'
pull_state=closed deny merged_pr_main_row 18 41
state_read 41 | jq -e '.run.evidence | .pr_number == "42" and .merged_pr == null' >/dev/null
manual_delivery_binding 41 42 "$head"
deny manual_delivery_binding 41 43 "$head"
target=topic deny manual_delivery_binding 41 42 "$head"
deny manual_delivery_binding 41 42 "$base"
observed="$base"
pull_state=closed deny merged_pr_main_row 42 41
observed="$head"
state_merge 41 '.expected_packages += ["packages/other"]'
deny manual_delivery_binding 41 42 "$head"
state_merge 41 '.expected_packages = ["packages/demo"]'
echo safe >unrelated
git add . && git commit -qm unrelated
manual_delivery_binding 41 42 "$head"
tested_main="$(git rev-parse HEAD)"
fixture_snapshot="$base" manual_delivery_binding 41 42 "$head" "" "$tested_main"
fixture_snapshot="$head" deny manual_delivery_binding 41 42 "$head"
fixture_snapshot="$base" target_repo=fixture/other deny manual_delivery_binding 41 42 "$head"
fixture_snapshot="$base" target=elsewhere deny manual_delivery_binding 41 42 "$head"
fixture_snapshot="$base" deny manual_delivery_binding 41 42 "$head" "" "$fixture_parent"
fixture_snapshot="$base" deny manual_delivery_binding 41 42 "$head" "" ""
git rm -q "$index" && git commit -qm withdraw
deny manual_delivery_binding 41 42 "$head"
write_approval '2025-03-01T00:00:00Z'
deny manual_delivery_binding 41 42 "$head"
pull_state=closed merged_pr_main_row 42 41 >/dev/null
state_read 41 | jq -e '.run.evidence | .pr_number == "42" and .merged_pr.number == 42' >/dev/null
write_approval '2099-01-01T00:00:00Z'
echo other >packages/demo/file
git commit -qam overlap
deny manual_delivery_binding 41 42 "$head"
fixture_snapshot="$base" deny manual_delivery_binding 41 42 "$head" "" "$(git rev-parse HEAD)"
manual_delivery_binding 40 18 "$base"
echo 'ok - manual approvals bind the exact delivery, main and merge-time evidence'
