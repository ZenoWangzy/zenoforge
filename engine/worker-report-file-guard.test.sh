#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
guard="$root/engine/public-text-guard.mjs"
repo="$test_env_root/report-file-guard"
mkdir -p "$repo/tools" "$repo/nested"
git -C "$repo" init -q -b main
git -C "$repo" config user.name 'Worker Report Guard Test'
git -C "$repo" config user.email worker-report-guard@example.test
printf '' > "$repo/tools/public-text-baseline.txt"
printf 'old report\n' > "$repo/REPORT.md"
git -C "$repo" add -A
git -C "$repo" commit -qm base
git -C "$repo" tag base
printf 'changed report\n' > "$repo/REPORT.md"
printf 'new report\n' > "$repo/last.md"
printf 'allowed nested file\n' > "$repo/nested/last.md"
git -C "$repo" add -A
git -C "$repo" commit -qm 'add and modify worker reports'

run_guard() {
  (cd "$repo" && ZF_PUBLIC_TEXT_DENYLIST='' GITHUB_EVENT_PATH='' node "$guard" --base base --head HEAD)
}

if output="$(run_guard 2>&1)"; then
  printf '%s\n' 'not ok - root worker report changes passed the guard' "$output" >&2
  exit 1
fi
grep -Fq 'git rm --cached REPORT.md' <<<"$output"
grep -Fq 'git rm --cached last.md' <<<"$output"
if grep -Fq 'nested/last.md' <<<"$output"; then
  printf '%s\n' 'not ok - nested last.md was treated as a root worker report' "$output" >&2
  exit 1
fi

git -C "$repo" rm -q -- REPORT.md last.md
git -C "$repo" commit -qm 'remove worker reports'
if ! output="$(run_guard 2>&1)"; then
  printf '%s\n' 'not ok - report cleanup deletion failed the guard' "$output" >&2
  exit 1
fi
printf '%s\n' 'ok - root report additions and modifications are blocked; cleanup deletions and nested files pass'
