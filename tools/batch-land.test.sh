#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../engine" && pwd -P)/test-env.sh"
tool=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/batch-land.sh
work=$(mktemp -d "$test_env_root/batch-land.XXXXXX")
bin=$work/bin
mkdir -p "$bin" "$work/state"
export BATCH_TEST_LOG=$work/log STATE=$work/state BATCH_POLL_SECONDS=0
export PATH="$bin:$PATH"
BATCH_MERGE_PR_SCRIPT="$bin/merge-pr.sh"
export BATCH_MERGE_PR_SCRIPT

cat > "$bin/gh" <<'GH'
#!/usr/bin/env bash
echo "gh $*" >> "$BATCH_TEST_LOG"
case "$*" in
  "pr view "*) printf '%040d pr-%s\n' "$3" "$3" ;;
  "pr merge "*|"workflow run "*|"run cancel "*) ;;
  "run list "*"--status queued"*) ;;
  "run list "*) echo 4242 ;;
  "run view "*)
    if [[ -n ${BAD_SHA:-} ]] && grep -qF -- "$BAD_SHA" "$STATE/members"; then echo "completed failure"; else echo "completed ${RUN_CONCLUSION:-success}"; fi ;;
  *) echo "gh stub: unexpected $*" >&2; exit 9 ;;
esac
GH

cat > "$BATCH_MERGE_PR_SCRIPT" <<'MERGE'
#!/usr/bin/env bash
echo "merge-pr-attempt $1 $2 repo=$GH_REPO" >> "$BATCH_TEST_LOG"
if [[ ${GATE_REFUSAL_PR:-} == "$1" ]]; then
  echo "refusing to merge PR #$1: engine PR waits for PR CI: pending checks: suites (0)" >&2
  echo 'refuse:merge-pr:pending' >&2
  exit 1
fi
echo "merge-pr $1 $2 repo=$GH_REPO" >> "$BATCH_TEST_LOG"
MERGE

cat > "$bin/git" <<'GIT'
#!/usr/bin/env bash
echo "git $*" >> "$BATCH_TEST_LOG"
args=("$@")
[[ ${args[0]} == -C ]] && args=("${args[@]:2}")
case ${args[0]} in
  worktree) [[ ${args[1]} == add ]] && : > "$STATE/members" ;;
  merge)
    [[ ${args[1]} == --abort ]] && exit 0
    sha=${args[-1]}
    if [[ -n ${CONFLICT_SHA:-} && $sha == "$CONFLICT_SHA" ]]; then exit 1; fi
    echo "$sha" >> "$STATE/members" ;;
esac
exit 0
GIT
chmod +x "$bin/gh" "$bin/git"

fail=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fail=1; fi; }
merges() { sed -n 's/^merge-pr \([0-9]*\) .*/\1/p' "$BATCH_TEST_LOG" | paste -sd' ' -; }
attempts() { sed -n 's/^merge-pr-attempt \([0-9]*\) .*/\1/p' "$BATCH_TEST_LOG" | paste -sd' ' -; }
sha() { printf '%040d' "$1"; }
reset() { : > "$BATCH_TEST_LOG"; : > "$STATE/members"; unset BAD_SHA CONFLICT_SHA RUN_CONCLUSION GATE_REFUSAL_PR; }

reset
rc=0; out=$("$tool" 11 22 33 2>&1) || rc=$?
check "green: exit 0" '[[ $rc == 0 ]]'
check "green: one batch run, merges in order" '[[ $(grep -c "workflow run" "$BATCH_TEST_LOG") == 1 && $(merges) == "11 22 33" ]]'
check "green: merge pins head sha through the shared gate" 'grep -qF "merge-pr 22 $(sha 22) repo=ZenoWangzy/zenoforge" "$BATCH_TEST_LOG"'

reset; export GATE_REFUSAL_PR=22
rc=0; out=$("$tool" 11 22 33 2>&1) || rc=$?
check "own PR CI refusal: leave that PR open and keep processing" '[[ $rc == 1 && $(merges) == "11 33" && $(attempts) == "11 22 33" && $out == *"engine PR waits for PR CI"* ]]'

reset; export CONFLICT_SHA=$(sha 22)
rc=0; out=$("$tool" 11 22 33 2>&1) || rc=$?
check "conflict: PR 22 skipped, rest land" '[[ $(merges) == "11 33" ]]'
check "conflict: exit 1 and skip named" '[[ $rc == 1 && $out == *"PR #22 conflicts"* ]]'

reset; export BAD_SHA=$(sha 33)
rc=0; out=$("$tool" 11 22 33 44 2>&1) || rc=$?
check "red: bisect lands the good PRs" '[[ $(merges) == "11 22 44" ]]'
check "red: bad PR named, not landed" '[[ $rc == 1 && $out == *"PR #33 fails"* ]]'

reset; export RUN_CONCLUSION=cancelled
rc=0; out=$("$tool" 11 22 2>&1) || rc=$?
check "cancelled run: nothing lands, no PR marked bad" '[[ $rc == 3 && -z $(merges) && $out != *"fails engine-tests"* ]]'

reset
rc=0; out=$("$tool" --dry-run 11 22 2>&1) || rc=$?
check "dry-run: exit 0 and plan prints the shared merge gate" '[[ $rc == 0 && $out == *"DRY-RUN: GH_REPO=ZenoWangzy/zenoforge bash tools/merge-pr.sh 11"* ]]'
check "dry-run: no merge, push, dispatch or worktree" '! grep -qE "^(merge-pr-attempt|merge-pr) |workflow run|push|worktree add" "$BATCH_TEST_LOG"'

echo "batch-land tests: $([[ $fail == 0 ]] && echo PASS || echo FAIL)"
exit "$fail"
