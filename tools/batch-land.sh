#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "${BASH_SOURCE[0]}")/../engine/lib.d/transport.sh"

REPO=${BATCH_REPO:-ZenoWangzy/zenoforge}
WORKFLOW=${BATCH_WORKFLOW:-engine-tests}
POLL_SECONDS=${BATCH_POLL_SECONDS:-60}
POLL_MAX=${BATCH_POLL_MAX:-240}
merge_pr_script=${BATCH_MERGE_PR_SCRIPT:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/merge-pr.sh}

dry=0
prs=()
for arg in "$@"; do
  case $arg in
    --dry-run) dry=1 ;;
    ''|*[!0-9]*) echo "batch-land: PR number expected, got '$arg'" >&2; exit 2 ;;
    *) prs+=("$arg") ;;
  esac
done
((${#prs[@]} > 0)) || { echo "usage: tools/batch-land.sh [--dry-run] <pr-number>..." >&2; exit 2; }

declare -A head_of ref_of
for n in "${prs[@]}"; do
  read -r h r < <(gh pr view "$n" -R "$REPO" --json headRefOid,headRefName --jq '.headRefOid + " " + .headRefName')
  head_of[$n]=$h ref_of[$n]=$r
  [[ $h =~ ^[0-9a-f]{40}$ ]] || { echo "batch-land: PR #$n head SHA unreadable" >&2; exit 2; }
done

if ((dry)); then
  batch="batch/<UTC>"
  for n in "${prs[@]}"; do echo "DRY-RUN: git merge ${head_of[$n]}  # PR #$n into $batch"; done
  echo "DRY-RUN: git push origin $batch; gh workflow run $WORKFLOW -R $REPO --ref $batch"
  for n in "${prs[@]}"; do
    echo "DRY-RUN: GH_REPO=$REPO bash tools/merge-pr.sh $n ${head_of[$n]}"
  done
  echo "DRY-RUN: red batches are bisected at run time; the bisection is not simulated"
  exit 0
fi

MERGED=() SKIPPED=() BAD=() KEPT=() seq=0

cleanup() {
  git worktree remove --force "$1" 2>/dev/null || true
  rm -rf -- "$1"
  git branch -D "$2" >/dev/null 2>&1 || true
  git push -q origin --delete "$2" 2>/dev/null || true
}

try_batch() {
  local batch wt n id state i
  batch="batch/$(date -u +%Y%m%dT%H%M%SZ)-$((++seq))"
  wt=$(mktemp -d)
  KEPT=()
  git fetch -q origin main
  git worktree add -q -b "$batch" "$wt" origin/main
  for n in "$@"; do
    git -C "$wt" fetch -q origin "refs/pull/$n/head"
    if git -C "$wt" merge -q --no-ff -m "batch: PR #$n" "${head_of[$n]}"; then
      KEPT+=("$n")
    else
      git -C "$wt" merge --abort 2>/dev/null || true
      echo "batch-land: PR #$n conflicts with the batch, skipped" >&2
      SKIPPED+=("$n")
    fi
  done
  if ((${#KEPT[@]} == 0)); then cleanup "$wt" "$batch"; return 0; fi
  git -C "$wt" push -q origin "$batch"
  gh workflow run "$WORKFLOW" -R "$REPO" --ref "$batch"
  id=
  for ((i = 0; i < 10 && ${#id} == 0; i++)); do
    id=$(gh run list -R "$REPO" --workflow "$WORKFLOW" --branch "$batch" --limit 1 --json databaseId --jq '.[0].databaseId // empty')
    [[ -n $id ]] || sleep "$POLL_SECONDS"
  done
  if [[ -z $id ]]; then cleanup "$wt" "$batch"; echo "batch-land: no run found for $batch" >&2; exit 3; fi
  for ((i = 0; i < POLL_MAX; i++)); do
    state=$(gh run view "$id" -R "$REPO" --json status,conclusion --jq '.status + " " + (.conclusion // "")')
    [[ $state == completed* ]] && break
    sleep "$POLL_SECONDS"
  done
  cleanup "$wt" "$batch"
  if [[ $state != completed* ]]; then echo "batch-land: $batch run $id still '$state'; nothing landed from it" >&2; exit 3; fi
  if [[ $state == "completed success" ]]; then return 0; fi
  if [[ $state == "completed failure" ]]; then return 1; fi
  echo "batch-land: $batch run $id ended '$state'; nothing landed from it" >&2
  exit 3
}

land() {
  local n ids id merge_output
  for n in "$@"; do
    if merge_output="$(GH_REPO="$REPO" bash "$merge_pr_script" "$n" "${head_of[$n]}" 2>&1)"; then
      [[ -z "$merge_output" ]] || printf '%s\n' "$merge_output"
    else
      [[ -z "$merge_output" ]] || printf '%s\n' "$merge_output" >&2
      echo "batch-land: PR #$n was not merged by tools/merge-pr.sh; left open for retry" >&2
      SKIPPED+=("$n")
      continue
    fi
    MERGED+=("$n")
    ids=$(gh run list -R "$REPO" --branch "${ref_of[$n]}" --status queued --json databaseId --jq '.[].databaseId')
    for id in $ids; do gh run cancel "$id" -R "$REPO"; done
  done
}

bisect() {
  (($# == 0)) && return 0
  if try_batch "$@"; then
    land "${KEPT[@]}"
  else
    local -a list=("${KEPT[@]}")
    if ((${#list[@]} == 1)); then
      BAD+=("${list[0]}")
      echo "batch-land: PR #${list[0]} fails $WORKFLOW, not landed" >&2
      return 0
    fi
    local half=$((${#list[@]} / 2))
    bisect "${list[@]:0:half}"
    bisect "${list[@]:half}"
  fi
}

bisect "${prs[@]}"
echo "batch-land: merged ${MERGED[*]:-none}; skipped ${SKIPPED[*]:-none}; bad (red) ${BAD[*]:-none}"
((${#BAD[@]} == 0 && ${#SKIPPED[@]} == 0))
