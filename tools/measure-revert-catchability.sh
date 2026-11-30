#!/usr/bin/env bash
set -uo pipefail

if [[ $# -ne 1 ]]; then
  printf 'Usage: mypc-exec <worktree> -- bash tools/measure-revert-catchability.sh <revert-commit>\n' >&2
  exit 64
fi

repo=$(git rev-parse --show-toplevel 2>/dev/null) || { printf 'Run inside a Git worktree.\n' >&2; exit 64; }
base=$(git -C "$repo" rev-parse --verify 'origin/main^{commit}' 2>/dev/null) || { printf 'origin/main is unavailable.\n' >&2; exit 64; }
commit=$(git -C "$repo" rev-parse --verify "$1^{commit}" 2>/dev/null) || { printf 'Unknown commit: %s\n' "$1" >&2; exit 64; }
subject=$(git -C "$repo" show -s --format=%s "$commit")
case "$subject" in
  Revert\ *) ;;
  *) printf 'Commit is not titled Revert: %s\n' "$commit" >&2; exit 64 ;;
esac
git -C "$repo" merge-base --is-ancestor "$commit" "$base" >/dev/null 2>&1 || { printf 'Commit is not on origin/main: %s\n' "$commit" >&2; exit 64; }

temp=$(mktemp -d "${TMPDIR:-/tmp}/zf-revert-catch.XXXXXX") || exit 125
probe="$temp/worktree"
suite_file="$temp/suites"
worktree_log="$temp/worktree.log"
apply_log="$temp/apply.log"
selection_log="$temp/selection.log"
test_log="$temp/test.log"

cleanup() {
  git -C "$repo" worktree remove --force "$probe" >/dev/null 2>&1 || true
  for file in "$suite_file" "$worktree_log" "$apply_log" "$selection_log" "$test_log"; do
    [[ ! -e "$file" ]] || unlink "$file" 2>/dev/null || true
  done
  rmdir "$temp" >/dev/null 2>&1 || true
}
trap cleanup EXIT

if ! git -C "$repo" worktree add --detach "$probe" "$base" >"$worktree_log" 2>&1; then
  printf 'Could not create the probe worktree.\n' >&2
  exit 125
fi

if ! git -C "$probe" revert --no-commit "$commit" >"$apply_log" 2>&1; then
  printf 'does not apply\n'
  detail=$(grep -m1 -E 'CONFLICT|error:' "$apply_log" || true)
  [[ -z "$detail" ]] || printf '%s\n' "$detail" >&2
  exit 0
fi

if git -C "$probe" diff --cached --quiet && git -C "$probe" diff --quiet; then
  printf 'does not apply\n'
  printf 'Reapplication produced no change.\n' >&2
  exit 0
fi

tree=$(git -C "$probe" write-tree 2>"$apply_log") || { printf 'Could not write the probe tree.\n' >&2; exit 125; }
candidate=$(git -C "$probe" -c user.name='Revert probe' -c user.email='revert-probe@example.invalid' commit-tree "$tree" -p "$base" -m "Reapply $commit for focused test selection" 2>"$apply_log") || { printf 'Could not record the probe tree.\n' >&2; exit 125; }

(cd "$probe" && node engine/focused-test-paths.mjs --range "$base" "$candidate") >"$suite_file" 2>"$selection_log"
selection_rc=$?
if [[ $selection_rc -ne 0 ]]; then
  if grep -q 'No focused test exists' "$selection_log"; then
    printf 'not caught\n'
    grep -m1 'No focused test exists' "$selection_log" >&2
    exit 0
  fi
  cat "$selection_log" >&2
  exit 125
fi

suite_count=$(awk 'NF { count++ } END { print count + 0 }' "$suite_file")
if [[ $suite_count -eq 0 ]]; then
  printf 'not caught\n'
  printf 'No focused tests were selected.\n' >&2
  exit 0
fi

ZF_SUITES_FILE="$suite_file" bash "$probe/tools/run-engine-tests.sh" 0 1 >"$test_log" 2>&1
test_rc=$?
failed_tests=$(awk '$1 == "FAIL" { if (count++) printf ", "; printf "%s %s", $2, $3 } END { if (count) printf "\n" }' "$test_log")
if [[ $test_rc -ne 0 ]]; then
  if [[ -n "$failed_tests" ]]; then
    printf 'caught\n'
    printf 'tests went red: %s\n' "$failed_tests" >&2
    exit 0
  fi
  cat "$test_log" >&2
  exit 125
fi

printf 'not caught\n'
quarantined=$(awk '$1 == "QUARANTINED" { if (count++) printf ", "; printf "%s", $2 } END { if (count) printf "\n" }' "$test_log")
[[ -z "$quarantined" ]] || printf 'tests quarantined: %s\n' "$quarantined" >&2
