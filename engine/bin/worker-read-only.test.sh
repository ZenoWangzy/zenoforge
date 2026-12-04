#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

bin="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
root="$test_env_root/worker-read-only"
mkdir -p "$root/bin" "$root/worktree" "$root/other-worktree" "$root/non-git-cwd" "$root/reports" "$root/home/.zenoforge/briefs"
git -C "$root/worktree" init -q
git -C "$root/worktree" remote add origin https://github.com/ZenoWangzy/zenoforge.git
git -C "$root/other-worktree" init -q
printf 'original\n' > "$root/worktree/seed"
printf 'original\n' > "$root/other-worktree/seed"
cat > "$root/bin/systemd-run" <<'STUB'
#!/usr/bin/env bash
while (($#)) && [[ $1 != -- ]]; do shift; done
[[ ${1:-} == -- ]] && shift
exec "$@"
STUB
cat > "$root/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
cat > "$root/bin/agent" <<'STUB'
#!/usr/bin/env bash
if [[ ${1:-} == --version ]]; then printf 'test\n'; exit 0; fi
[[ ${ZF_AGENT_ACCESS:-} == read ]] || exit 1
case ${0##*/} in
  codex) [[ " $* " == *' -s read-only '* ]] || exit 1 ;;
  zcode) [[ " $* " == *' --mode plan '* ]] || exit 1 ;;
esac
if [[ ${TEST_BWRAP_START_FAILURE:-0} == 1 && ${0##*/} == codex ]]; then
  output_file=''
  while (($#)); do
    if [[ $1 == -o && $# -gt 1 ]]; then output_file=$2; shift 2; else shift; fi
  done
  printf '%s\n' 'bwrap: setting up uid map: Permission denied' > "$output_file"
  exit 0
fi
set +e
printf changed > "$TEST_WORKTREE/seed"
first=$?
printf changed > "$TEST_OTHER_WORKTREE/seed"
second=$?
chmod 600 "$TEST_WORKTREE/seed"
metadata=$?
git -C "$TEST_WORKTREE" config test.changed yes
git_write=$?
printf changed > "$TEST_OUTSIDE"
outside=$?
printf 'agent ran\n' >> "$TEST_REPORT"
report=$?
printf '{"type":"turn.completed"}\n'
(( first != 0 && second != 0 && metadata != 0 && git_write != 0 && outside != 0 && report == 0 ))
STUB
chmod +x "$root/bin/systemd-run" "$root/bin/systemctl" "$root/bin/agent"
ln -s agent "$root/bin/codex"
ln -s agent "$root/bin/zcode"
mkdir -p "$root/tmp" "$root/host"
ln -s "$root/host" "$root/worktree/escape"
capture="$root/reports/capture.md"
status=0
env HOME="$root/home" TMPDIR="$root/tmp" ZF_WORKER_REPORT="$root/worktree/escape/report.md" \
  python3 "$bin/worker-read-only.py" codex "$root/worktree" "$capture" /bin/true > "$root/escape-refusal" 2>&1 || status=$?
[[ $status == 126 ]] || { printf 'symlink escape returned %s\n' "$status" >&2; exit 1; }
grep -Fqx 'worker: read-only enforcement unavailable: report path escapes checkout at escape' "$root/escape-refusal"
grep -Fvq "$root" "$root/escape-refusal"
status=0
env HOME="$root/home" TMPDIR="$root/tmp" ZF_WORKER_REPORT="$root/worktree/../escape-report.md" \
  python3 "$bin/worker-read-only.py" codex "$root/worktree" "$capture" /bin/true > "$root/traversal-refusal" 2>&1 || status=$?
[[ $status == 126 ]] || { printf 'parent traversal returned %s\n' "$status" >&2; exit 1; }
grep -Fqx 'worker: read-only enforcement unavailable: report path escapes checkout at ..' "$root/traversal-refusal"
grep -Fvq "$root" "$root/traversal-refusal"
ln -s "$root/host" "$root/worktree/tmp-escape"
status=0
env HOME="$root/home" TMPDIR="$root/worktree/tmp-escape" \
  python3 "$bin/worker-read-only.py" codex "$root/worktree" "$capture" /bin/true > "$root/tmp-refusal" 2>&1 || status=$?
[[ $status == 126 ]] || { printf 'temporary directory escape returned %s\n' "$status" >&2; exit 1; }
grep -Fqx 'worker: read-only enforcement unavailable: temporary directory path escapes checkout at tmp-escape' "$root/tmp-refusal"
grep -Fvq "$root" "$root/tmp-refusal"
mkdir -p "$root/plain-checkout/inside"
ln -s inside "$root/plain-checkout/inside-link"
status=0
env HOME="$root/home" TMPDIR="$root/tmp" ZF_WORKER_REPORT="$root/plain-checkout/inside/normal.md" \
  python3 "$bin/worker-read-only.py" codex "$root/plain-checkout" "$capture" /bin/true || status=$?
[[ $status == 0 && -f "$root/plain-checkout/inside/normal.md" ]] || {
  printf 'normal checkout report returned %s\n' "$status" >&2
  exit 1
}
status=0
env HOME="$root/home" TMPDIR="$root/tmp" ZF_WORKER_REPORT="$root/plain-checkout/inside-link/symlink.md" \
  python3 "$bin/worker-read-only.py" codex "$root/plain-checkout" "$capture" /bin/true || status=$?
[[ $status == 0 && -f "$root/plain-checkout/inside/symlink.md" ]] || {
  printf 'inside symlink report returned %s\n' "$status" >&2
  exit 1
}
for backend in luna zc; do
  report="$root/reports/$backend.txt"
  : > "$report"
  brief="$root/home/.zenoforge/briefs/$backend.md"
  cat > "$brief" <<BRIEF
Kind: read-only
Prior art: https://docs.github.com/en/rest/issues/timeline Theory: systems
Existing path: engine/bin/worker:21
Real shape: a single input record from a fixture
Report: $report
BRIEF
  status=0
  env HOME="$root/home" AGENT_HOME="$root/agent-home" PATH="$root/bin:$PATH" \
    WORKER_SCRATCH_ROOT="$root/scratch" WORKER_BACKEND="$backend" ZF_WORKER_HOST=local \
    ZF_WORKER_REMOTE_INNER=1 ZF_WORKER_REMOTE_SCOPE_NAME=zf-remote-test-12345678 \
    WORKER_STALL_SECONDS=20 WORKER_HEALTH_INTERVAL_SECONDS=0.1 ZCODE_BIN="$root/bin/zcode" \
    TEST_WORKTREE="$root/worktree" TEST_OTHER_WORKTREE="$root/other-worktree" \
    TEST_REPORT="$report" TEST_OUTSIDE="$root/outside" \
    bash "$bin/worker" "read-only-$backend" "$root/non-git-cwd" "$brief" || status=$?
  if (( status )); then
    printf '%s worker returned %s\n' "$backend" "$status" >&2
    cat "$root/scratch/luna/read-only-$backend/stderr.log" >&2 2>/dev/null || :
    cat "$root/scratch/luna/read-only-$backend/backend-run.stderr.log" >&2 2>/dev/null || :
    exit 1
  fi
  [[ $(cat "$root/worktree/seed") == original && $(cat "$root/other-worktree/seed") == original ]]
  [[ ! -e "$root/outside" ]]
  [[ $(cat "$report") == 'agent ran' ]]
  grep -Fq 'ROI skipped; reason=read-only brief' "$root/scratch/luna/read-only-$backend/placement.log"
done
bwrap_report="$root/reports/bwrap.txt"
bwrap_brief="$root/home/.zenoforge/briefs/bwrap.md"
cat > "$bwrap_brief" <<BRIEF
Kind: read-only
Prior art: https://docs.github.com/en/rest/issues/timeline Theory: systems
Existing path: engine/bin/worker:21
Real shape: a single input record from a fixture
Report: $bwrap_report
BRIEF
status=0
timeout 10 env HOME="$root/home" AGENT_HOME="$root/agent-home" PATH="$root/bin:$PATH" \
  WORKER_SCRATCH_ROOT="$root/bwrap-scratch" WORKER_BACKEND=luna ZF_WORKER_HOST=local \
  ZF_WORKER_REMOTE_INNER=1 ZF_WORKER_REMOTE_SCOPE_NAME=zf-remote-test-12345678 \
  WORKER_STALL_SECONDS=20 WORKER_HEALTH_INTERVAL_SECONDS=0.1 ZCODE_BIN="$root/bin/zcode" \
  TEST_WORKTREE="$root/worktree" TEST_OTHER_WORKTREE="$root/other-worktree" \
  TEST_REPORT="$bwrap_report" TEST_OUTSIDE="$root/outside" TEST_BWRAP_START_FAILURE=1 \
  bash "$bin/worker" read-only-bwrap "$root/non-git-cwd" "$bwrap_brief" \
  > "$root/bwrap.stdout" 2> "$root/bwrap.stderr" || status=$?
[[ $status != 0 ]] || { printf 'worker with a failed bwrap sandbox returned rc=0\n' >&2; exit 1; }
[[ $(cat "$root/bwrap-scratch/luna/read-only-bwrap/rc") != 0 ]] || {
  printf 'worker recorded rc=0 after bwrap failed\n' >&2
  exit 1
}
grep -Fq 'SANDBOX-START-FAILED: bwrap uid map Permission denied' \
  "$root/bwrap-scratch/luna/read-only-bwrap/failover"
startup_brief="$root/startup-failure.md"
printf '%s\n' 'Issue: #42' > "$startup_brief"
status=0
env HOME="$root/home" AGENT_HOME="$root/agent-home" PATH="$root/bin:$PATH" \
  WORKER_SCRATCH_ROOT="$root/startup-scratch" WORKER_BACKEND=luna ZF_WORKER_HOST=local \
  ZF_WORKER_REMOTE_INNER=1 \
  bash "$bin/worker" startup-no-origin "$root/non-git-cwd" "$startup_brief" \
  > "$root/startup-no-origin.stdout" 2> "$root/startup-no-origin.stderr" || status=$?
[[ $status == 1 ]] || { printf 'worker without an origin returned %s\n' "$status" >&2; exit 1; }
grep -Fqx 'worker: cannot start without a pending ROI event' "$root/startup-scratch/luna/startup-no-origin/startup-error.log"
status=0
timeout 10 env HOME="$root/home" AGENT_HOME="$root/agent-home" PATH="$root/bin:$PATH" \
  WORKER_SCRATCH_ROOT="$root/worktree/scratch" WORKER_BACKEND=luna ZF_WORKER_HOST=local \
  ZF_WORKER_REMOTE_INNER=1 ZF_WORKER_REMOTE_SCOPE_NAME=zf-remote-test-12345678 \
  bash "$bin/worker" read-only-bad-scratch "$root/worktree" "$brief" > "$root/refusal" 2>&1 || status=$?
[[ $status == 2 && ! -e "$root/worktree/scratch" ]] || {
  printf 'read-only worker wrote scratch into a Git worktree (rc=%s)\n' "$status" >&2
  exit 1
}
grep -Fqx 'worker: read-only scratch must be outside Git repositories' "$root/home/.zenoforge/scratch/luna/read-only-bad-scratch/startup-error.log"
printf '%s\n' 'worker-read-only.test.sh: pass'
