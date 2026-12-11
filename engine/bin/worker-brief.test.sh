#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

bin="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
checker="$bin/worker-brief.sh"
[[ -r "$checker" ]] || { printf '%s\n' 'missing shared brief checker' >&2; exit 1; }
source "$checker"
brief="$test_env_root/brief.md"
cat > "$brief" <<'BRIEF'
## Do
This red is yours; measure latency. not ok - expected a record
Prior art: https://docs.github.com/en/rest/issues/timeline Theory: systems
History checked: none
Existing path: engine/bin/worker:21
Merge: lane
Real shape: a single input record from a fixture
Base check: sibling run passed at the same base
BRIEF
zf_worker_brief_check "$brief" zenoforge
for field in 'Prior art' 'History checked' 'Existing path' 'Merge' 'Real shape' 'Base check'; do
  grep -v "^$field:" "$brief" > "$test_env_root/missing.md"
  status=0
  zf_worker_brief_check "$test_env_root/missing.md" zenoforge 2> "$test_env_root/error" || status=$?
  [[ $status == 2 ]] || { printf '%s: missing line returned %s\n' "$field" "$status" >&2; exit 1; }
  grep -Fq "$field:" "$test_env_root/error" || { printf '%s: missing diagnostic\n' "$field" >&2; exit 1; }
done
printf '%s\n' '## Do' 'This red is yours; measure latency. not ok - failed' > "$test_env_root/missing.md"
status=0
zf_worker_brief_check "$test_env_root/missing.md" zenoforge 2> "$test_env_root/error" || status=$?
[[ $status == 2 ]]
for field in 'Prior art' 'History checked' 'Existing path' 'Merge' 'Real shape' 'Base check'; do
  grep -Fq "$field:" "$test_env_root/error" || { printf '%s: missing aggregate diagnostic\n' "$field" >&2; exit 1; }
done
cat > "$test_env_root/read-only.md" <<'BRIEF'
Kind: read-only
Prior art: https://docs.github.com/en/rest/issues/timeline Theory: systems
Existing path: engine/bin/worker:21
Real shape: a single input record from a fixture
BRIEF
zf_worker_brief_check "$test_env_root/read-only.md" zenoforge
sed 's/^Merge: lane$/Merge: review-hold/' "$brief" > "$test_env_root/hold.md"
status=0
zf_worker_brief_check "$test_env_root/hold.md" zenoforge 2> "$test_env_root/error" || status=$?
[[ $status == 2 ]]
grep -Fq 'Known defect:' "$test_env_root/error"
grep -Fq 'Start branch' "$test_env_root/error"
printf '%s\n' 'Known defect: an existing failure remains' 'Start branch `agent/example`' >> "$test_env_root/hold.md"
zf_worker_brief_check "$test_env_root/hold.md" zenoforge
mkdir -p "$test_env_root/bin"
cat > "$test_env_root/bin/zf-issue-transition" <<'TRANSITION'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$ZF_TEST_TRANSITION_LOG"
[[ ${ZF_TEST_TRANSITION_FAIL:-0} != 1 ]] && exit 0
printf '%s\n' "${ZF_TEST_TRANSITION_DIAGNOSTIC:-issue_transition: refused tracker parent #7413 -> active state ready-for-agent}" >&2
exit 1
TRANSITION
chmod +x "$test_env_root/bin/zf-issue-transition"
export ZF_TEST_TRANSITION_LOG="$test_env_root/transition.log"
printf '%s\n' 'Zenoforge ticket zenoforge#7413 "eligible ticket"' > "$test_env_root/eligible.md"
expected_repository=example-owner/engine-fixture
accepted_repo="$test_env_root/repos/$expected_repository"
mkdir -p "$accepted_repo"
git -C "$accepted_repo" init -q
for repo in other missing malformed; do
  mkdir -p "$test_env_root/repos/$repo"
  git -C "$test_env_root/repos/$repo" init -q
done
git -C "$accepted_repo" remote add origin 'https://github.com/example-owner/engine-fixture.git'
git -C "$test_env_root/repos/other" remote add origin 'https://github.com/example-owner/engine-fixture-copy.git'
git -C "$test_env_root/repos/malformed" remote add origin 'not-a-github-remote'
zf_worker_mark_issue_eligible "$test_env_root/eligible.md" "$accepted_repo" "$test_env_root/bin/zf-issue-transition" "$expected_repository"
grep -Fqx '7413 ready-for-agent zf-launch' "$ZF_TEST_TRANSITION_LOG"
zf_worker_mark_issue_eligible "$test_env_root/eligible.md" "$accepted_repo" "$test_env_root/bin/zf-issue-transition"
[[ $(wc -l < "$ZF_TEST_TRANSITION_LOG") == 1 ]]
zf_worker_mark_issue_eligible "$test_env_root/eligible.md" "$test_env_root/repos/other" "$test_env_root/bin/zf-issue-transition" "$expected_repository"
[[ $(wc -l < "$ZF_TEST_TRANSITION_LOG") == 1 ]]
for repo in missing malformed; do
  status=0
  zf_worker_mark_issue_eligible "$test_env_root/eligible.md" "$test_env_root/repos/$repo" "$test_env_root/bin/zf-issue-transition" "$expected_repository" \
    2> "$test_env_root/$repo.error" || status=$?
  [[ $status == 1 ]]
  grep -Fq 'target repository identity' "$test_env_root/$repo.error"
done
[[ $(wc -l < "$ZF_TEST_TRANSITION_LOG") == 1 ]]
export ZF_TEST_TRANSITION_FAIL=1
export ZF_TEST_TRANSITION_DIAGNOSTIC='issue_transition: refused tracker parent #7413 -> active state ready-for-agent'
transition_status=0
zf_worker_mark_issue_eligible "$test_env_root/eligible.md" "$accepted_repo" "$test_env_root/bin/zf-issue-transition" "$expected_repository" \
  2> "$test_env_root/transition.error" || transition_status=$?
[[ $transition_status == 1 ]]
[[ "$ZF_WORKER_ELIGIBILITY_ERROR" == "$ZF_TEST_TRANSITION_DIAGNOSTIC" ]]
[[ ! -s "$test_env_root/transition.error" ]]
mkdir -p "$HOME/.zenoforge/briefs" "$test_env_root/no-origin"
git -C "$test_env_root/no-origin" init -q
grep -v '^Merge:' "$brief" > "$HOME/.zenoforge/briefs/missing-merge.md"
status=0
timeout 10 env WORKER_BACKEND=luna WORKER_SCRATCH_ROOT="$test_env_root/scratch" \
  bash "$bin/worker" test-missing-merge "$test_env_root/no-origin" \
  "$HOME/.zenoforge/briefs/missing-merge.md" 2> "$test_env_root/error" || status=$?
[[ $status == 2 ]] || { printf 'missing merge returned %s instead of 2\n' "$status" >&2; exit 1; }
grep -Fq 'Merge:' "$test_env_root/error"
printf '%s\n' 'worker-brief.test.sh: pass'
