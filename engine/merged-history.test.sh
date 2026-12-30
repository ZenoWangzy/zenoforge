#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/test-env.sh"
engine="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
export ZF_REPO=fixture/project ZF_REPO_DIR="$test_env_root/local" AGENT_DRY_RUN=0
remote="$test_env_root/remote"
git init -qb main "$remote"
git -C "$remote" config user.email fixture@example.invalid
git -C "$remote" config user.name fixture
git -C "$remote" commit -q --allow-empty -m base
git clone -q "$remote" "$ZF_REPO_DIR"
mkdir -p "$AGENT_HOME/state"
source "$engine/lib.sh"
fault=''
advance() {
  git -C "$remote" add .
  git -C "$remote" commit -q --allow-empty -m "$1"
  remote_tip="$(git -C "$remote" rev-parse HEAD)"
  remote_parent="$(git -C "$remote" rev-parse HEAD^1)"
}
gh() {
  local history_tip="${premerge_main:-$remote_parent}"
  if [[ "$*" == 'pr view 42 --repo fixture/project '* ]]; then
    printf 'MERGED\t%s\t%s\n' "$remote_tip" "$remote_tip"
    return
  fi
  [[ "$1" == api ]] || return 1
  case "$2" in
    repos/fixture/project/git/ref/heads/main)
      [[ "$3 $4" == '--jq .object.sha' && -n "${premerge_main:-}" ]] || return 1
      printf '%s\n' "$premerge_main" ;;
    repos/fixture/project/pulls/42)
      jq -nc --arg sha "$remote_tip" '{number:42,merged:true,base:{ref:"main",repo:{full_name:"fixture/project"}},merge_commit_sha:$sha,merged_at:"2026-11-01T00:00:00Z"}' ;;
    "repos/fixture/project/commits/$remote_tip")
      case "$fault" in
        missing) return 1 ;;
        mismatch) jq -nc --arg sha "$remote_parent" '{sha:$sha,parents:[{sha:$sha}]}' ;;
        no-parent) jq -nc --arg sha "$remote_tip" '{sha:$sha,parents:[]}' ;;
        *) jq -nc --arg sha "$remote_tip" --arg parent "$remote_parent" '{sha:$sha,parents:[{sha:$parent}]}' ;;
      esac ;;
    "repos/fixture/project/commits?sha=$history_tip&path=$grant_path&per_page=1")
      case "$fault" in
        unavailable) echo '[]'; return 1 ;;
        malformed) echo '{}' ;;
        duplicate) echo '[] []' ;;
        *) git -C "$remote" log -1 --format=%H "$history_tip" -- "$grant_path" | jq -Rn '[inputs|{sha:.}]' ;;
      esac ;;
    *) return 1 ;;
  esac
}
reject() {
  if merged_pr_main_row 42 "$1" >/dev/null || [[ -e "$(state_file "$1")" ]]; then
    echo "unexpected delivery for $1 ($fault)" >&2
    exit 1
  fi
}
accept() {
  [[ "$(merged_pr_main_row 42 "$1")" == $'42\t'"$remote_tip" ]]
  jq -e --arg sha "$remote_tip" '.run.evidence.merged_pr.merge_sha==$sha' "$(state_file "$1")" >/dev/null
}
advance merged
grant_path=.zenoforge/evidence/guarded-review/41/2/supplement.sha256
for fault in missing mismatch no-parent; do reject 41; done
fault=''
if merge_pr_and_reconcile 42 test /dev/null "$remote_parent" 41 "$remote_parent" ""; then exit 1; fi
if merge_pr_and_reconcile 42 test /dev/null "$remote_tip" 41 "$remote_tip" ""; then exit 1; fi
merge_pr_and_reconcile 42 test /dev/null "$remote_tip" 41 "$remote_parent" ""
[[ "$PR_MERGE_COMMIT" == "$remote_tip" ]]
accept 41
echo 'PASS remote merge with locally known parent'
advance merged-again
grant_path=.zenoforge/evidence/guarded-review/43/2/supplement.sha256
for fault in unavailable malformed duplicate; do reject 43; done
fault=''
accept 43
echo 'PASS remote merge with remotely verified parent history'
grant_path=.zenoforge/evidence/guarded-review/44/2/supplement.sha256
mkdir -p "$remote/$(dirname "$grant_path")"
printf '%064d\n' 1 > "$remote/$grant_path"
advance authorized
advance merged-authorized
reject 44
rm "$remote/$grant_path"
advance withdrawn
advance merged-withdrawn
reject 44
git clone -q --depth=2 "file://$remote" "$test_env_root/shallow"
REPO_DIR="$test_env_root/shallow" reject 44
if merge_pr_and_reconcile 42 test /dev/null "$remote_tip" 44 "$remote_parent" ""; then exit 1; fi
echo 'PASS missing state with active or withdrawn authorization refuses recovery'

premerge() {
  local grant_path=".zenoforge/evidence/guarded-review/$1/2/supplement.sha256"
  guarded_review_effect "$1" 42 "$remote_parent" "$2" "" "" "$(effect_claim_for merge:pr-42)" merge:pr-42 merge -- true
}
reask() {
  local grant_path=".zenoforge/evidence/guarded-review/$1/2/supplement.sha256"
  ordinary_assignment "$1" "$reasked"
}
premerge_main="$remote_tip"
reasked="$(jq -nc '{advisor_episode_seq:2,manual_triage:{request_sha256:("a"*64),result_sha256:("b"*64)}}')"
for checkout in "$remote" "$test_env_root/shallow"; do
  REPO_DIR="$checkout" premerge 45 "$remote_tip"
  REPO_DIR="$checkout" reask 45
  if REPO_DIR="$checkout" premerge 45 "$remote_parent"; then exit 1; fi
  if REPO_DIR="$checkout" premerge 44 "$remote_tip"; then exit 1; fi
  if REPO_DIR="$checkout" reask 44; then exit 1; fi
  echo "PASS ordinary pre-merge and advisor reask with ${checkout##*/} history"
done
if REPO_DIR="$test_env_root/shallow" premerge 45 ""; then exit 1; fi
fault=unavailable
if REPO_DIR="$test_env_root/shallow" premerge 45 "$remote_tip"; then exit 1; fi
if REPO_DIR="$test_env_root/shallow" reask 45; then exit 1; fi
REPO_DIR="$remote" premerge 45 "$remote_tip"
echo 'PASS unavailable history refuses shallow delivery and leaves full local verification working'
