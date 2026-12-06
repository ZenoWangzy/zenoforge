#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/." && pwd -P)/test-env.sh"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GATE="$SCRIPT_DIR/closing-keyword-gate.sh"

FAILED=0
assert_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    echo "ok - $desc"
  else
    echo "not ok - $desc (expected [$expected], got [$actual])"
    FAILED=1
  fi
}

assert_contains() {
  local desc="$1" haystack="$2" needle="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    echo "ok - $desc"
  else
    echo "not ok - $desc (expected to find [$needle])"
    FAILED=1
  fi
}

assert_not_contains() {
  local desc="$1" haystack="$2" needle="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    echo "ok - $desc"
  else
    echo "not ok - $desc (expected not to find [$needle])"
    FAILED=1
  fi
}

TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT
mkdir -p "$TEST_ROOT/bin" "$TEST_ROOT/issues"

write_issue() {
  local number="$1" json="$2"
  printf '%s\n' "$json" > "$TEST_ROOT/issues/$number.json"
}

write_issue 7101 '{"labels":[{"name":"on-hold"},{"name":"evidence-gate"}],"comments":[]}'
write_issue 7102 '{"labels":[{"name":"evidence-gate"}],"comments":[]}'
write_issue 2001 '{"labels":[{"name":"evidence-gate"}],"comments":[{"body":"## Real-user-path acceptance: PASS\n\nURL: https://example.test/records/\nDOM: submit button is visible and enabled\nNetwork: same-run GET /api/records -> 200 application/json"}]}'
write_issue 4001 '{"title":"complete change","labels":[],"comments":[]}'
write_issue 3001 '{"title":"hold residue","labels":[{"name":"on-hold"}],"comments":[]}'
write_issue 3002 '{"title":"evidence residue","labels":[{"name":"evidence-gate"}],"comments":[]}'
write_issue 3003 '{"title":"accepted residue","labels":[{"name":"evidence-gate"}],"comments":[{"body":"## Real-user-path acceptance: PASS\n\nURL: https://example.test/records/\nDOM: submit button is visible\nNetwork: same-run GET /api/records -> 200"}]}'

printf '%s\n' '[{"number":3001}]' > "$TEST_ROOT/issues/closed-on-hold.json"
printf '%s\n' '[{"number":3002},{"number":3003}]' > "$TEST_ROOT/issues/closed-evidence-gate.json"

cat > "$TEST_ROOT/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

case "${1:-} ${2:-}" in
  "issue view")
    number="${3:-}"
    if [ "$number" = "9999" ]; then
      echo "simulated gh read failure" >&2
      exit 1
    fi
    cat "$FAKE_GH_FIXTURES/$number.json"
    ;;
  "issue list")
    label=""
    previous=""
    for arg in "$@"; do
      if [ "$previous" = "--label" ]; then
        label="$arg"
      fi
      previous="$arg"
    done
    case "$label" in
      on-hold) cat "$FAKE_GH_FIXTURES/closed-on-hold.json" ;;
      evidence-gate) cat "$FAKE_GH_FIXTURES/closed-evidence-gate.json" ;;
      *) echo "unexpected label: $label" >&2; exit 2 ;;
    esac
    ;;
  *)
    echo "unexpected gh invocation: $*" >&2
    exit 2
    ;;
esac
EOF
chmod +x "$TEST_ROOT/bin/gh"

export PATH="$TEST_ROOT/bin:$PATH"
export FAKE_GH_FIXTURES="$TEST_ROOT/issues"
export GITHUB_REPOSITORY="test/repo"

run_gate() {
  set +e
  RUN_OUTPUT="$(bash "$GATE" "$@" 2>&1)"
  RUN_STATUS=$?
  set -e
}

PR_8101_BODY="$TEST_ROOT/pr-8101.md"
printf '%s\n' \
  'Fixes #7101' \
  '' \
  '- Keep existing form state when an item is attached.' \
  '- Give the submit control an accessible name.' \
  '- Keep empty-text submission available; unrelated workflows are unchanged.' \
  '' \
  'Validation:' \
  '- shell check passed' \
  '- static check passed' \
  '- fixed-head review: READY' > "$PR_8101_BODY"

run_gate --body-file "$PR_8101_BODY"
assert_eq "synthetic PR body refuses an on-hold issue" "1" "$RUN_STATUS"
assert_contains "synthetic on-hold issue names its hold condition" "$RUN_OUTPUT" \
  '#7101 closing keyword refused: issue is labelled on-hold'
assert_contains "synthetic on-hold issue names its missing acceptance evidence" "$RUN_OUTPUT" \
  '#7101 closing keyword refused: issue is labelled evidence-gate but lacks recorded passing real-user-path acceptance evidence'

PR_8102_BODY="$TEST_ROOT/pr-8102.md"
printf '%s\n' \
  '## Scope: one request path' \
  '' \
  'Fixes #7102; the secondary path and form behavior remain unchanged.' \
  '' \
  '- Remove duplicate request rewriting from the local reference configuration.' \
  '- Add an isolated check that uses a fresh test profile.' \
  '- Define a response-time target for static assets.' \
  '- Guard against duplicate request rewriting.' \
  '' \
  '## Evidence' \
  '' \
  '- The isolated check identified a response-time regression.' \
  '- Shell and static checks pass.' \
  '- Fixed-head review: READY.' \
  '' \
  'The implementation is incomplete; a follow-up change will add the secondary path.' > "$PR_8102_BODY"

run_gate --body-file "$PR_8102_BODY"
assert_eq "synthetic PR body refuses an issue without acceptance evidence" "1" "$RUN_STATUS"
assert_contains "synthetic evidence-gate issue names its missing acceptance evidence" "$RUN_OUTPUT" \
  '#7102 closing keyword refused: issue is labelled evidence-gate but lacks recorded passing real-user-path acceptance evidence'
assert_contains "synthetic PR body names its self-declared incompleteness" "$RUN_OUTPUT" \
  '#7102 closing keyword refused: PR body declares incomplete work'

PASSING_BODY="$TEST_ROOT/passing.md"
printf '%s\n' 'Closes #2001' > "$PASSING_BODY"
run_gate --body-file "$PASSING_BODY"
assert_eq "recorded three-part acceptance evidence permits a legitimate close" "0" "$RUN_STATUS"
assert_contains "legitimate close reports pass" "$RUN_OUTPUT" "closing keyword evidence gate passed"

CHECK_ONLY_BODY="$TEST_ROOT/check-only.md"
COMMIT_MESSAGES="$TEST_ROOT/check-only-commits.md"
printf '%s\n' \
  'This is the only command reported here: restart-when-idle --check-only exited0' > "$CHECK_ONLY_BODY"
printf '%s\n' 'Fixes #4001' > "$COMMIT_MESSAGES"
run_gate --body-file "$CHECK_ONLY_BODY" --commits-file "$COMMIT_MESSAGES"
assert_eq "check-only evidence in body does not block commit closing keyword" "0" "$RUN_STATUS"
assert_contains "body plus commit closing reference reports pass" "$RUN_OUTPUT" "closing keyword evidence gate passed"

ONLY_HALF_BODY="$TEST_ROOT/only-half.md"
printf '%s\n' 'Fixes #4001' 'Only half fixed; follow-up work remains.' > "$ONLY_HALF_BODY"
run_gate --body-file "$ONLY_HALF_BODY"
assert_eq "only half fixed still refuses closing keyword" "1" "$RUN_STATUS"
assert_contains "only half fixed names incomplete work" "$RUN_OUTPUT" \
  '#4001 closing keyword refused: PR body declares incomplete work'

INCOMPLETE_BODY="$TEST_ROOT/incomplete.md"
printf '%s\n' 'Fixes #4001' 'This change remains incomplete.' > "$INCOMPLETE_BODY"
run_gate --body-file "$INCOMPLETE_BODY"
assert_eq "incomplete work still refuses closing keyword" "1" "$RUN_STATUS"

SCOPE_STATEMENT_BODY="$TEST_ROOT/scope-statement.md"
printf '%s\n' 'Fixes #4001' \
  '已记录的配置调整不改变现有设置；只提示缺少记录的项目。' \
  'This covers queued entries and does not change stored settings.' > "$SCOPE_STATEMENT_BODY"
run_gate --body-file "$SCOPE_STATEMENT_BODY"
assert_eq "recorded scope with unchanged settings does not refuse closing keyword" "0" "$RUN_STATUS"
assert_contains "scope statement reports a passing close" "$RUN_OUTPUT" \
  "closing keyword evidence gate passed"

EXPLICIT_INCOMPLETE_BODY="$TEST_ROOT/explicit-incomplete.md"
printf '%s\n' 'Fixes #4001' \
  'This change does not implement the requested validation behavior yet.' \
  '本次仅实现部分配置校验，剩余部分尚未完成。' > "$EXPLICIT_INCOMPLETE_BODY"
run_gate --body-file "$EXPLICIT_INCOMPLETE_BODY"
assert_eq "explicitly unimplemented requested work still refuses closing keyword" "1" "$RUN_STATUS"
assert_contains "explicitly incomplete work explains refusal" "$RUN_OUTPUT" \
  '#4001 closing keyword refused: PR body declares incomplete work'

PARTIAL_WORK_BODY="$TEST_ROOT/partial-work.md"
printf '%s\n' 'Fixes #4001' 'The implementation remains partial.' > "$PARTIAL_WORK_BODY"
run_gate --body-file "$PARTIAL_WORK_BODY"
assert_eq "explicitly partial implementation still refuses closing keyword" "1" "$RUN_STATUS"

FOLLOW_ON_BODY="$TEST_ROOT/follow-on.md"
printf '%s\n' 'Fixes #4001' \
  'Final integration verification follows the merged prerequisite change.' > "$FOLLOW_ON_BODY"
run_gate --body-file "$FOLLOW_ON_BODY"
assert_eq "real follow-on dependency still refuses closing keyword" "1" "$RUN_STATUS"

REFS_BODY="$TEST_ROOT/refs.md"
printf '%s\n' 'Refs #4001' > "$REFS_BODY"
run_gate --body-file "$REFS_BODY"
assert_eq "Refs reference alone does not close issue" "0" "$RUN_STATUS"

QUALIFIED_REPO_BODY="$TEST_ROOT/qualified-repo.md"
printf '%s\n' 'Fixes test/repo#7102' > "$QUALIFIED_REPO_BODY"
run_gate --body-file "$QUALIFIED_REPO_BODY"
assert_eq "qualified repo closing reference refuses synthetic issue" "1" "$RUN_STATUS"
assert_contains "qualified repo reference names missing acceptance evidence" "$RUN_OUTPUT" \
  '#7102 closing keyword refused: issue is labelled evidence-gate but lacks recorded passing real-user-path acceptance evidence'

QUALIFIED_URL_BODY="$TEST_ROOT/qualified-url.md"
printf '%s\n' 'Resolves https://github.com/test/repo/issues/7102' > "$QUALIFIED_URL_BODY"
run_gate --body-file "$QUALIFIED_URL_BODY"
assert_eq "qualified URL closing reference refuses synthetic issue" "1" "$RUN_STATUS"
assert_contains "qualified URL reference names missing acceptance evidence" "$RUN_OUTPUT" \
  '#7102 closing keyword refused: issue is labelled evidence-gate but lacks recorded passing real-user-path acceptance evidence'

COMMIT_CLOSING_BODY="$TEST_ROOT/commit-closing-body.md"
COMMIT_MESSAGES="$TEST_ROOT/commit-messages.md"
printf '%s\n' 'No closing reference in this PR body.' > "$COMMIT_CLOSING_BODY"
printf '%s\n' 'Fixes #7102' > "$COMMIT_MESSAGES"
run_gate --body-file "$COMMIT_CLOSING_BODY" --commits-file "$COMMIT_MESSAGES"
assert_eq "branch commit closing keyword refuses synthetic issue" "1" "$RUN_STATUS"
assert_contains "branch commit names missing acceptance evidence" "$RUN_OUTPUT" \
  '#7102 closing keyword refused: issue is labelled evidence-gate but lacks recorded passing real-user-path acceptance evidence'

READ_FAILURE_BODY="$TEST_ROOT/read-failure.md"
printf '%s\n' 'Resolves #9999' > "$READ_FAILURE_BODY"
run_gate --body-file "$READ_FAILURE_BODY"
assert_eq "unreadable issue fails closed" "1" "$RUN_STATUS"
assert_contains "unreadable issue explains refusal" "$RUN_OUTPUT" \
  '#9999 closing keyword refused: cannot read labels and acceptance evidence'

run_gate --sweep-closed
assert_eq "closed residue sweep is report-only" "0" "$RUN_STATUS"
assert_contains "sweep reports on-hold residue" "$RUN_OUTPUT" "#3001 hold residue"
assert_contains "sweep reports evidence-gate residue" "$RUN_OUTPUT" "#3002 evidence residue"
assert_not_contains "sweep omits accepted issue" "$RUN_OUTPUT" "#3003 accepted residue"

if [ "$FAILED" -ne 0 ]; then
  exit 1
fi

echo "ALL PASS"
