#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

bin="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
root="$test_env_root/worker-read-only"
mkdir -p "$root/bin" "$root/worktree" "$root/other-worktree" "$root/non-git-cwd" "$root/reports" "$root/home/.zenoforge/briefs"
git -C "$root/worktree" init -q
git -C "$root/worktree" remote add origin https://github.com/example-maintainer/example-repo.git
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
cat > "$root/bin/bwrap" <<'STUB'
#!/usr/bin/env bash
[[ " $* " == *' --unshare-user '* && " $* " == *' --ro-bind / / '* ]] || exit 2
if ! printf '0 %s 1\n' "$(id -u)" > /proc/self/uid_map 2>/dev/null; then
  printf '%s\n' 'bwrap: setting up uid map: Permission denied' >&2
  exit 1
fi
exit 0
STUB
cat > "$root/bin/agent" <<'STUB'
#!/usr/bin/env bash
if [[ ${1:-} == --version ]]; then printf 'test\n'; exit 0; fi
[[ ${ZF_AGENT_ACCESS:-} == read ]] || exit 1
case ${0##*/} in
  codex)
    if [[ $CODEX_HOME == "$TMPDIR"/* ]]; then
      printf '%s\n' 'Refusing to create helper binaries under temporary dir' >&2
      exit 1
    fi
    [[ " $* " == *' -s danger-full-access '* ]] || exit 1
    [[ $CODEX_HOME != "$TMPDIR" && $CODEX_HOME != "$TMPDIR"/* ]] || exit 1 ;;
  zcode) [[ " $* " == *' --mode plan '* ]] || exit 1 ;;
esac
if [[ ${TEST_BWRAP_START_FAILURE:-0} == 1 && ${0##*/} == codex ]]; then
  output_file=''
  while (($#)); do
    if [[ $1 == -o && $# -gt 1 ]]; then output_file=$2; shift 2; else shift; fi
  done
  if [[ ${TEST_BWRAP_EVENT_ONLY:-0} == 1 ]]; then
    printf '%s\n' 'The command ended before starting.' > "$output_file"
    printf '%s\n' '{"type":"message","message":"The command environment returned bwrap: setting up uid map: Permission denied while starting."}'
  else
    printf '%s\n' 'The command environment returned bwrap: setting up uid map: Permission denied while starting.' > "$output_file"
  fi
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
chmod +x "$root/bin/bwrap"
ln -s agent "$root/bin/codex"
ln -s agent "$root/bin/zcode"
mkdir -p "$root/tmp" "$root/host"
ln -s "$root/host" "$root/worktree/escape"
capture="$root/reports/capture.md"
status=0
env HOME="$root/home" TMPDIR="$root/tmp/legacy" CODEX_HOME="$root/tmp/legacy/home/.codex" \
  ZF_AGENT_ACCESS=read "$root/bin/codex" exec -s danger-full-access \
  > "$root/codex-home-refusal.stdout" 2> "$root/codex-home-refusal.stderr" || status=$?
[[ $status == 1 ]] || { printf 'Codex helper setup with CODEX_HOME under TMPDIR returned %s\n' "$status" >&2; exit 1; }
grep -Fq 'Refusing to create helper binaries under temporary dir' "$root/codex-home-refusal.stderr"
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
started_marker="$root/reports/read-only-started"
status=0
env HOME="$root/home" TMPDIR="$root/worktree" ZF_WORKER_BRIEF_READ_ONLY=1 ZF_WORKER_STARTED_FILE="$started_marker" \
  "$bin/agent-sandbox-run" codex read "$root/worktree" "$capture" -- /bin/true \
  > "$root/start-failure.stdout" 2> "$root/start-failure.stderr" || status=$?
[[ $status == 126 ]] || { printf 'read-only setup failure returned %s\n' "$status" >&2; exit 1; }
[[ ! -e "$started_marker" ]] || { printf 'read-only setup failure recorded a backend start\n' >&2; exit 1; }
failing_command="$root/bin/no-interpreter"
printf '#!/missing/worker-test-interpreter\n' > "$failing_command"
chmod +x "$failing_command"
started_marker="$root/reports/read-only-exec-failure-started"
status=0
env HOME="$root/home" TMPDIR="$root/tmp" ZF_WORKER_BRIEF_READ_ONLY=1 ZF_WORKER_STARTED_FILE="$started_marker" \
  "$bin/agent-sandbox-run" codex read "$root/worktree" "$capture" -- "$failing_command" \
  > "$root/exec-failure.stdout" 2> "$root/exec-failure.stderr" || status=$?
[[ $status == 126 ]] || { printf 'read-only exec failure returned %s\n' "$status" >&2; exit 1; }
[[ ! -e "$started_marker" ]] || { printf 'read-only exec failure recorded a backend start\n' >&2; exit 1; }
started_marker="$root/reports/write-started"
status=0
env HOME="$root/home" TMPDIR="$root/tmp" ZF_WORKER_STARTED_FILE="$started_marker" \
  "$bin/agent-sandbox-run" codex write "$root/worktree" "$capture" -- /bin/true \
  > "$root/write-start.stdout" 2> "$root/write-start.stderr" || status=$?
[[ $status == 0 && -f "$started_marker" ]] || { printf 'writable command start returned %s without a marker\n' "$status" >&2; exit 1; }
started_marker="$root/reports/write-exec-failure-started"
status=0
env HOME="$root/home" TMPDIR="$root/tmp" ZF_WORKER_STARTED_FILE="$started_marker" \
  "$bin/agent-sandbox-run" codex write "$root/worktree" "$capture" -- "$failing_command" \
  > "$root/write-exec-failure.stdout" 2> "$root/write-exec-failure.stderr" || status=$?
[[ $status == 126 ]] || { printf 'writable exec failure returned %s\n' "$status" >&2; exit 1; }
[[ ! -e "$started_marker" ]] || { printf 'writable exec failure recorded a backend start\n' >&2; exit 1; }
status=0
env HOME="$root/home" TMPDIR="$root/tmp" PATH="$root/bin:$PATH" \
  python3 "$bin/worker-read-only.py" codex "$root/worktree" "$capture" \
  "$root/bin/bwrap" --unshare-user --ro-bind / / true \
  > "$root/bwrap-repro.stdout" 2> "$root/bwrap-repro.stderr" || status=$?
[[ $status == 1 ]] || { printf 'nested bwrap returned %s under the read-only wrapper\n' "$status" >&2; exit 1; }
grep -Fq 'bwrap: setting up uid map: Permission denied' "$root/bwrap-repro.stderr"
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
  [[ -f "$root/scratch/luna/read-only-$backend/started" ]] || { printf '%s worker did not record backend start\n' "$backend" >&2; exit 1; }
  grep -Fq 'ROI skipped; reason=read-only brief' "$root/scratch/luna/read-only-$backend/placement.log"
done
python3 - "$bin/worker-remote.py" "$bin/worker-exec.py" "$bin/worker-read-only.py" <<'PY'
import importlib.util
from pathlib import Path
import sys

remote_path = Path(sys.argv[1]).resolve()
spec = importlib.util.spec_from_file_location("worker_remote", remote_path)
remote = importlib.util.module_from_spec(spec)
spec.loader.exec_module(remote)
required = {"bin/worker-exec.py", "bin/worker-read-only.py"}
assert required <= set(remote.RUNTIME_FILES), "remote runtime bundle omits worker launch helpers"
assert all((remote_path.parent / name.removeprefix("bin/")).is_file() for name in required)
PY
bwrap_report="$root/reports/bwrap.txt"
bwrap_brief="$root/home/.zenoforge/briefs/bwrap.md"
cat > "$bwrap_brief" <<BRIEF
Kind: read-only
Prior art: https://docs.github.com/en/rest/issues/timeline Theory: systems
Existing path: engine/bin/worker:21
Real shape: a single input record from a fixture
Report: $bwrap_report
BRIEF
run_bwrap_case() {
  local key=$1 event_only=$2 scratch="$root/$1-scratch" status=0
  timeout 10 env HOME="$root/home" AGENT_HOME="$root/agent-home" PATH="$root/bin:$PATH" \
    WORKER_SCRATCH_ROOT="$scratch" WORKER_BACKEND=luna ZF_WORKER_HOST=local \
    ZF_WORKER_REMOTE_INNER=1 ZF_WORKER_REMOTE_SCOPE_NAME=zf-remote-test-12345678 \
    WORKER_STALL_SECONDS=20 WORKER_HEALTH_INTERVAL_SECONDS=0.1 ZCODE_BIN="$root/bin/zcode" \
    TEST_WORKTREE="$root/worktree" TEST_OTHER_WORKTREE="$root/other-worktree" \
    TEST_REPORT="$bwrap_report" TEST_OUTSIDE="$root/outside" TEST_BWRAP_START_FAILURE=1 \
    TEST_BWRAP_EVENT_ONLY="$event_only" \
    bash "$bin/worker" "$key" "$root/non-git-cwd" "$bwrap_brief" \
    > "$root/$key.stdout" 2> "$root/$key.stderr" || status=$?
  [[ $status != 0 ]] || { printf 'worker with bwrap failure in %s returned rc=0\n' "$key" >&2; exit 1; }
  [[ $(cat "$scratch/luna/$key/rc") != 0 ]] || {
    printf 'worker recorded rc=0 after bwrap failure in %s\n' "$key" >&2
    exit 1
  }
  grep -Fq 'SANDBOX-START-FAILED: bwrap uid map Permission denied' "$scratch/luna/$key/failover"
}
run_bwrap_case read-only-bwrap 0
run_bwrap_case read-only-bwrap-events 1
roi_skip_brief="$root/roi-skip.md"
printf '%s\n' 'ROI: skip' > "$roi_skip_brief"
status=0
timeout 10 env HOME="$root/home" AGENT_HOME="$root/agent-home" PATH="$root/bin:$PATH" \
  WORKER_SCRATCH_ROOT="$root/roi-skip-scratch" WORKER_BACKEND=luna ZF_WORKER_HOST=local \
  ZF_WORKER_REMOTE_INNER=1 \
  bash "$bin/worker" roi-skip "$root/non-git-cwd" "$roi_skip_brief" \
  > "$root/roi-skip.stdout" 2> "$root/roi-skip.stderr" || status=$?
grep -Fq 'ROI skipped; reason=brief ROI: skip' "$root/roi-skip-scratch/luna/roi-skip/placement.log" || { printf 'ROI: skip brief did not skip ROI\n' >&2; exit 1; }
! grep -Fq 'pending ROI event' "$root/roi-skip-scratch/luna/roi-skip/startup-error.log" 2>/dev/null || { printf 'ROI: skip brief refused on ROI\n' >&2; exit 1; }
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
