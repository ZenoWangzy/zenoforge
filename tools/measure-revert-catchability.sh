#!/usr/bin/env bash
set -uo pipefail

if [[ $# -lt 1 ]]; then
  printf 'Usage: mypc-exec <worktree> -- bash tools/measure-revert-catchability.sh <revert-commit> [--head <candidate-commit> --test <registered-test>]\n' >&2
  exit 64
fi

repo=$(git rev-parse --show-toplevel 2>/dev/null) || { printf 'Run inside a Git worktree.\n' >&2; exit 64; }
base=$(git -C "$repo" rev-parse --verify 'origin/main^{commit}' 2>/dev/null) || { printf 'origin/main is unavailable.\n' >&2; exit 64; }
probe_base=$(git -C "$repo" rev-parse --verify 'HEAD^{commit}' 2>/dev/null) || { printf 'HEAD is unavailable.\n' >&2; exit 64; }
commit=$(git -C "$repo" rev-parse --verify "$1^{commit}" 2>/dev/null) || { printf 'Unknown commit: %s\n' "$1" >&2; exit 64; }
shift
candidate_head=""
escape_test=""
while (($#)); do
  case "$1" in
    --head)
      [[ $# -ge 2 && -n "$2" ]] || { printf '%s\n' '--head requires a commit'; exit 64; }
      candidate_head="$2"
      shift 2
      ;;
    --test)
      [[ $# -ge 2 && -n "$2" ]] || { printf '%s\n' '--test requires a registered test path'; exit 64; }
      escape_test="$2"
      shift 2
      ;;
    *)
      printf 'Unknown argument: %s\n' "$1" >&2
      exit 64
      ;;
  esac
done
if [[ -n "$candidate_head" || -n "$escape_test" ]]; then
  [[ -n "$candidate_head" && -n "$escape_test" ]] || { printf '%s\n' '--head and --test must be supplied together' >&2; exit 64; }
  candidate_head=$(git -C "$repo" rev-parse --verify "$candidate_head^{commit}" 2>/dev/null) || { printf '%s\n' 'Unknown candidate commit.' >&2; exit 64; }
  [[ "$candidate_head" == "$(git -C "$repo" rev-parse HEAD)" ]] || { printf '%s\n' 'Candidate commit must be checked out.' >&2; exit 64; }
fi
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
control="$temp/control"
suite_file="$temp/suites"
worktree_log="$temp/worktree.log"
apply_log="$temp/apply.log"
selection_log="$temp/selection.log"
test_log="$temp/test.log"

cleanup() {
  git -C "$repo" worktree remove --force "$probe" >/dev/null 2>&1 || true
  [[ ! -d "$control" ]] || git -C "$repo" worktree remove --force "$control" >/dev/null 2>&1 || true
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

if [[ -n "$escape_test" ]]; then
  script_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
  runner_module="$script_root/engine/mac-autopilot/scheduler.d/escape-suite-runner.mjs"
  if ! command_json="$(node --input-type=module -e '
import { pathToFileURL } from "node:url";
const [modulePath, repoPath, head, testPath] = process.argv.slice(1);
const { escapeTestCommand } = await import(pathToFileURL(modulePath));
const command = escapeTestCommand(repoPath, head, testPath);
if (!command) process.exit(1);
process.stdout.write(JSON.stringify(command));
' "$runner_module" "$repo" "$candidate_head" "$escape_test" 2>"$selection_log")"; then
    printf 'Escape test is not registered at candidate head: %s\n' "$escape_test" >&2
    exit 64
  fi
  if [[ "$(git -C "$repo" cat-file -t "$candidate_head:$escape_test" 2>/dev/null)" != blob ]]; then
    printf 'Escape test is missing at candidate head: %s\n' "$escape_test" >&2
    exit 64
  fi
  registry_path=.zenoforge/state/escape-suites.json
  if [[ "$(git -C "$repo" cat-file -t "$candidate_head:$registry_path" 2>/dev/null)" != blob ]]; then
    printf 'Escape-test registry is missing at candidate head.\n' >&2
    exit 64
  fi
  if ! git -C "$repo" worktree add --detach "$control" "$base" >"$worktree_log" 2>&1; then
    printf 'Could not create the control worktree.\n' >&2
    exit 125
  fi
  for target in "$control" "$probe"; do
    for overlay in "$registry_path" "$escape_test"; do
      overlay_path="$target"
      IFS=/ read -r -a overlay_parts <<< "$overlay"
      for overlay_part in "${overlay_parts[@]}"; do
        overlay_path+="/$overlay_part"
        [[ ! -L "$overlay_path" ]] || { printf 'Refusing symlink overlay path: %s\n' "$overlay" >&2; exit 125; }
      done
      mkdir -p "$target/$(dirname -- "$overlay")" || { printf 'Could not create escape-test path.\n' >&2; exit 125; }
      git -C "$repo" show "$candidate_head:$overlay" > "$target/$overlay" || { printf 'Could not overlay candidate path: %s\n' "$overlay" >&2; exit 125; }
    done
  done
  test_command=()
  while IFS= read -r -d '' arg; do test_command+=("$arg"); done < <(node --input-type=module -e 'process.stdout.write(JSON.parse(process.argv[1]).map((value) => `${value}\0`).join(""))' "$command_json")
  ((${#test_command[@]} > 0)) || { printf '%s\n' 'Registered escape test has no command.' >&2; exit 64; }
  if (cd "$control" && timeout -k 10 "${ZF_REVERT_TEST_TIMEOUT_S:-900}" "${test_command[@]}") >"$test_log" 2>&1; then
    baseline_rc=0
  else
    baseline_rc=$?
  fi
  if [[ "$baseline_rc" == 124 || "$baseline_rc" == 125 || "$baseline_rc" == 126 || "$baseline_rc" == 127 || "$baseline_rc" == 137 ]]; then
    cat "$test_log" >&2
    printf 'Escape-test command did not produce a baseline result: rc=%s\n' "$baseline_rc" >&2
    exit 125
  fi
  if [[ "$baseline_rc" != 0 ]]; then
    printf 'not caught\n'
    cat "$test_log" >&2
    printf 'Escape test fails on current origin/main: %s rc=%s\n' "$escape_test" "$baseline_rc" >&2
    exit 0
  fi
  if (cd "$probe" && timeout -k 10 "${ZF_REVERT_TEST_TIMEOUT_S:-900}" "${test_command[@]}") >"$test_log" 2>&1; then
    test_rc=0
  else
    test_rc=$?
  fi
  if [[ "$test_rc" == 124 || "$test_rc" == 125 || "$test_rc" == 126 || "$test_rc" == 127 || "$test_rc" == 137 ]]; then
    cat "$test_log" >&2
    printf 'Escape-test command did not produce a test result: rc=%s\n' "$test_rc" >&2
    exit 125
  fi
  if [[ "$test_rc" != 0 ]]; then
    printf 'caught\n'
    printf 'tests went red: %s rc=%s\n' "$escape_test" "$test_rc" >&2
    exit 0
  fi
  printf 'not caught\n'
  exit 0
fi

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
