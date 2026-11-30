#!/usr/bin/env bash
set -uo pipefail

if [[ $# -ne 1 ]]; then
  printf 'Usage: mypc-exec <worktree> -- bash tools/measure-revert-catchability.sh <revert-commit>\n' >&2
  exit 64
fi

repo=$(git rev-parse --show-toplevel 2>/dev/null) || { printf 'Run inside a Git worktree.\n' >&2; exit 64; }
base=$(git -C "$repo" rev-parse --verify 'origin/main^{commit}' 2>/dev/null) || { printf 'origin/main is unavailable.\n' >&2; exit 64; }
probe_base=$(git -C "$repo" rev-parse --verify 'HEAD^{commit}' 2>/dev/null) || { printf 'HEAD is unavailable.\n' >&2; exit 64; }
commit=$(git -C "$repo" rev-parse --verify "$1^{commit}" 2>/dev/null) || { printf 'Unknown commit: %s\n' "$1" >&2; exit 64; }
subject=$(git -C "$repo" show -s --format=%s "$commit")
case "$subject" in
  Revert\ *) ;;
  *) printf 'Commit is not titled Revert: %s\n' "$commit" >&2; exit 64 ;;
esac
git -C "$repo" merge-base --is-ancestor "$commit" "$base" >/dev/null 2>&1 || { printf 'Commit is not on origin/main: %s\n' "$commit" >&2; exit 64; }

revert_property_probe_path() {
  case "${1:0:9}" in
    d4183450a|aaa8a9eea) printf 'engine/land-admit.sh\n' ;;
    5f33deb94|c32ddb5ae) printf 'engine/check-gh-flags.sh\n' ;;
    d325c25d9|a62e7b746) printf 'engine/mac-autopilot/scheduler.d/merge-lane.sh\n' ;;
    *) return 1 ;;
  esac
}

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

if ! git -C "$repo" worktree add --detach "$probe" "$probe_base" >"$worktree_log" 2>&1; then
  printf 'Could not create the probe worktree.\n' >&2
  exit 125
fi

property_probe=0
if ! git -C "$probe" revert --no-commit "$commit" >"$apply_log" 2>&1; then
  if property_path="$(revert_property_probe_path "$commit")"; then
    git -C "$probe" revert --abort >/dev/null 2>&1 || { printf 'Could not reset the conflicting property probe.\n' >&2; exit 125; }
    property_probe=1
    if ! (cd "$probe" && printf '%s\n' "$property_path" | node --input-type=module -e '
import { execFileSync } from "node:child_process";
import { focusedTestPaths } from "./engine/focused-test-paths.mjs";
let input = "";
for await (const chunk of process.stdin) input += chunk;
const paths = input.split(/\r?\n/).filter(Boolean);
const tracked = new Set(execFileSync("git", ["ls-files"], { encoding: "utf8" }).trim().split("\n").filter(Boolean));
const selected = focusedTestPaths(paths, tracked, { mappingRef: "HEAD", cwd: process.cwd() });
if (selected.length) process.stdout.write(`${selected.join("\n")}\n`);
') >"$suite_file" 2>"$selection_log"; then
      cat "$selection_log" >&2
      exit 125
    fi
  else
    printf 'does not apply\n'
    detail=$(grep -m1 -E 'CONFLICT|error:' "$apply_log" || true)
    [[ -z "$detail" ]] || printf '%s\n' "$detail" >&2
    exit 0
  fi
else
  if git -C "$probe" diff --cached --quiet && git -C "$probe" diff --quiet; then
    printf 'does not apply\n'
    printf 'Reapplication produced no change.\n' >&2
    exit 0
  fi

  tree=$(git -C "$probe" write-tree 2>"$apply_log") || { printf 'Could not write the probe tree.\n' >&2; exit 125; }
  candidate=$(git -C "$probe" -c user.name='Revert probe' -c user.email='revert-probe@example.invalid' commit-tree "$tree" -p "$probe_base" -m "Reapply $commit for focused test selection" 2>"$apply_log") || { printf 'Could not record the probe tree.\n' >&2; exit 125; }

  (cd "$probe" && node engine/focused-test-paths.mjs --range "$probe_base" "$candidate") >"$suite_file" 2>"$selection_log"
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
fi

suite_count=$(awk 'NF { count++ } END { print count + 0 }' "$suite_file")
if [[ $suite_count -eq 0 ]]; then
  printf 'not caught\n'
  printf 'No focused tests were selected.\n' >&2
  exit 0
fi

if (( property_probe == 1 )); then
  ZF_REVERT_PROBE_COMMIT="$commit" ZF_SUITES_FILE="$suite_file" bash "$probe/tools/run-engine-tests.sh" 0 1 >"$test_log" 2>&1
else
  ZF_SUITES_FILE="$suite_file" bash "$probe/tools/run-engine-tests.sh" 0 1 >"$test_log" 2>&1
fi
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
