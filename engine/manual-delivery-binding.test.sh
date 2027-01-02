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
  jq -n --arg head "$head" --arg base "$base" --arg repo "$REPO" --arg expiry "$1" --argjson assignment "${assignment:-null}" \
    '{version:1,issue:41,pr:42,$head,$base,$repo,expires_at:$expiry,expected_packages:["packages/demo"],required_test_paths:[]} + $assignment' >"$index"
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

scope=.zenoforge/evidence/manual-delivery/41/scope.json
file=scripts/check.test.sh
assignment="$(jq -cn --arg repo "$REPO" --arg file "$file" '{
  version:1, $repo, issue:41, author_sha256:("a"*64), approver_sha256:("b"*64),
  scope_sha256:("c"*64), expected_packages:[$file], required_test_paths:[$file]}')"
mkdir -p scripts
echo original >"$file"
register() {
  printf '%s\n' "$1" >"$scope"
  git add "$scope" "$file" && git commit -qm assignment
}
propose() {
  base="$(git rev-parse HEAD)"
  git switch -q --detach
  echo updated >"$file"
  git commit -qam update
  head="$(git rev-parse HEAD)"
  observed="$head"
  git switch -q main
  index=".zenoforge/evidence/manual-delivery/41/42/$head.json"
}
register "$assignment"
propose
write_approval '2099-01-01T00:00:00Z'
manual_delivery_binding 41 42 "$head"
manual_delivery_binding 41 42 "$head" "" "$fixture_parent"
git rm -q "$scope" && git commit -qm withdraw
withdrawn="$(git rev-parse HEAD)"
deny manual_delivery_binding 41 42 "$head"
deny manual_delivery_binding 41 42 "$head" "" "$withdrawn"
pull_state=closed merged_pr_main_row 42 41 >/dev/null
register "$assignment"
fixture_parent="$withdrawn" pull_state=closed deny merged_pr_main_row 42 41
manual_delivery_binding 41 42 "$head"
state_merge 41 ".run.evidence.manual_delivery.main = \"$withdrawn\""
deny manual_delivery_binding 41 42 "$head"
state_merge 41 ".run.evidence.manual_delivery.main = \"$fixture_parent\""
register "$(jq . <<<"$assignment")"
deny manual_delivery_binding 41 42 "$head" "" "$(git rev-parse HEAD)"
git rm -q "$scope" && git commit -qm remove
propose
register "$assignment"
write_approval '2099-01-01T00:00:00Z'
deny manual_delivery_binding 41 42 "$head"
for record in "$(jq -c '.author_sha256 = ("d"*64)' <<<"$assignment")" \
              "$(jq -c '.version = true' <<<"$assignment")" \
              "{\"issue\":99,${assignment#\{}" "$(jq -c '.extra = 1' <<<"$assignment")"; do
  register "$record"
  propose
  write_approval '2099-01-01T00:00:00Z'
  deny manual_delivery_binding 41 42 "$head"
done
register "$assignment"
propose
assignment='{"expected_packages":["packages/demo"]}' write_approval '2099-01-01T00:00:00Z'
deny manual_delivery_binding 41 42 "$head"
write_approval '2099-01-01T00:00:00Z'
manual_delivery_binding 41 42 "$head"
register "$(jq -c '.scope_sha256 = ("e"*64)' <<<"$assignment")"
deny manual_delivery_binding 41 42 "$head"
register "$assignment"
chmod +x "$scope" && git commit -qam executable
propose
write_approval '2099-01-01T00:00:00Z'
deny manual_delivery_binding 41 42 "$head"
echo 'ok - file assignments must agree at review, admission and the tested or merged parent'

installed="$test_env_root/installed"
mkdir -p "$installed/lib.d"
cp "$engine/lib.d/merge-lane.sh" "$installed/lib.d/"
cp "$engine/merge-result-check.sh" "$installed/"
source "$installed/lib.d/merge-lane.sh"
chmod -x "$scope"
register "$assignment"
propose
assignment="$(jq -c '.predecessor = {state_sha256:("d"*64),deployment_id:17}' <<<"$assignment")"
write_approval '2099-01-01T00:00:00Z'
manual_delivery_binding 41 42 "$head"
deny manual_delivery_binding 41 42 "$head" "" "$fixture_parent"
export check_called="$test_env_root/called" check_reply="$test_env_root/reply" delivery_file
delivery_file="$(state_file 41)"
cat >"$installed/manual-delivery-admission.sh" <<'SH'
set -euo pipefail
printf '%s\n' "$*" >>"$check_called"
cat "$check_reply"
case "${check_mode:-}" in
  busy) exit 75 ;;
  slow)
    python3 -c 'import os, signal, sys, time
signal.signal(signal.SIGTERM, signal.SIG_IGN)
with open(sys.argv[1], "w") as pid:
    print(os.getpid(), file=pid)
time.sleep(45)' "$check_called.pid"
    exit 0 ;;
  changed) jq '.hold = "review"' "$delivery_file" >"$delivery_file.new" && mv "$delivery_file.new" "$delivery_file" ;;
esac
SH
response="$(jq -n --arg main "$fixture_parent" --arg head "$head" --arg index_sha256 "$(sha256sum <"$index" | cut -d" " -f1)" \
  '{status:"unchanged",issue:41,pr:42,$head,$main,$index_sha256}')"
printf '%s\n' "$response" >"$check_reply"
manual_delivery_binding 41 42 "$head"
[[ ! -e "$check_called" ]]
manual_delivery_binding 41 42 "$head" "" "$fixture_parent"
[[ "$(cat "$check_called")" == "check 41 42 $head" ]]
for edit in '.status = "eligible"' '.status = "admitted"' '.issue = 7' '.pr = 7' '.head = .main' '.main = .head' \
            '.index_sha256 = ("f"*64)' 'del(.status)' '.,.'; do
  jq "$edit" <<<"$response" >"$check_reply"
  deny manual_delivery_binding 41 42 "$head" "" "$fixture_parent"
done
printf '{"issue":99,%s\n' "${response#\{}" >"$check_reply"
deny manual_delivery_binding 41 42 "$head" "" "$fixture_parent"
printf '%s\n' "$response" >"$check_reply"
check_mode=busy deny manual_delivery_binding 41 42 "$head" "" "$fixture_parent"
check_mode=changed deny manual_delivery_binding 41 42 "$head" "" "$fixture_parent"
state_merge 41 'del(.hold)'
started=$SECONDS
check_mode=slow deny manual_delivery_binding 41 42 "$head" "" "$fixture_parent"
(( SECONDS - started < 36 ))
child="$(cat "$check_called.pid")"
[[ ! -e "/proc/$child/stat" || "$(awk '{print $3}' "/proc/$child/stat")" == Z ]]
rm "$check_called"
pull_state=closed merged_pr_main_row 42 41 >/dev/null
[[ ! -e "$check_called" ]]
echo 'ok - follow-up approvals require an unchanged receipt only on the tested merge parent'
