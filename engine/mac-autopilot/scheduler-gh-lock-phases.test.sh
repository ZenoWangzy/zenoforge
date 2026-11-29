#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/gh-lock-phases"
mkdir -p "$fixture/repo" "$fixture/supervisor/autopi/alerts" "$fixture/worktrees/wt-issue-42"
cp "$script_dir/config.template.json" "$fixture/supervisor/autopi/config.json"
printf '{"units":[]}\n' > "$fixture/supervisor/autopi/units.json"
printf '{"workers":[]}\n' > "$fixture/supervisor/autopi/workers.json"
printf 'implementation delivered\n' > "$fixture/report.md"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$script_dir/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
export FIXTURE_LOCK="$SCHED_LOCK" FIXTURE_UNITS="$UNITS" FIXTURE_CALLS="$fixture/gh-calls"
export FIXTURE_PHASE='' FIXTURE_MODE='normal'
WT_ROOT="$fixture/worktrees"
CFG="$(jq '.factory_prs_only=true' <<<"$CFG")"
IMPLEMENT_COMMAND_CAP=0
cat > "$test_env_bin/gh" <<'SH'
#!/usr/bin/env bash
if [[ -d "$FIXTURE_LOCK" ]]; then state=held; else state=free; fi
printf '%s %s %s %s\n' "$FIXTURE_PHASE" "$state" "${1:-}" "${2:-}" >> "$FIXTURE_CALLS"
if [[ "$FIXTURE_MODE" == census-change && "${1:-} ${2:-}" == 'api -i' ]]; then
  jq '.units[0].stage="closed"' "$FIXTURE_UNITS" > "$FIXTURE_UNITS.tmp"
  mv "$FIXTURE_UNITS.tmp" "$FIXTURE_UNITS"
fi
if [[ "$FIXTURE_MODE" == create-change && "${1:-} ${2:-}" == 'pr create' ]]; then
  jq '.units[0].stage="closed"' "$FIXTURE_UNITS" > "$FIXTURE_UNITS.tmp"
  mv "$FIXTURE_UNITS.tmp" "$FIXTURE_UNITS"
fi
if [[ "${1:-} ${2:-}" == 'issue edit' ]] && jq -e '.units[0].stage == "blocked-external" and .units[0].command_cap_route != null' "$FIXTURE_UNITS" >/dev/null; then
  printf '%s reserved\n' "$FIXTURE_PHASE" >> "$FIXTURE_CALLS"
fi
if [[ "$FIXTURE_MODE" == cap-change && "${1:-} ${2:-}" == 'issue edit' ]]; then
  jq '.units[0].stage="closed"' "$FIXTURE_UNITS" > "$FIXTURE_UNITS.tmp"
  mv "$FIXTURE_UNITS.tmp" "$FIXTURE_UNITS"
fi
case "${1:-} ${2:-}" in
  'api -i')
    if [[ "$FIXTURE_MODE" == census-change ]]; then
      printf 'HTTP/2 200 OK\r\n\r\n[{"number":42,"draft":false,"head":{"sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","ref":"feature/42"},"base":{"ref":"main"},"labels":[]}]\n'
    else
      printf 'HTTP/2 200 OK\r\n\r\n[]\n'
    fi ;;
  'pr create') printf 'https://github.com/example/repo/pull/42\n' ;;
  'issue edit') [[ "$FIXTURE_MODE" != cap-fail ]] ;;
  'issue view') printf '{"state":"needs-recut"}\n' ;;
  'run list') printf '[]\n' ;;
  *) exit 1 ;;
esac
SH
chmod +x "$test_env_bin/gh"
git() {
  case "$*" in
    *'ls-remote origin refs/heads/feature/42'*)
      [[ "$FIXTURE_MODE" != adopt-read-fail || "$2" != "$ROOT" ]] || return 1
      printf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\trefs/heads/feature/42\n' ;;
    *'rev-parse -q --verify refs/heads/feature/42'*) printf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n' ;;
    *) command git "$@" ;;
  esac
}
size_admission_recheck() { return 0; }
fail() { printf 'scheduler-gh-lock-phases: %s\n' "$*" >&2; exit 1; }
: > "$FIXTURE_CALLS"
for name in release_session_pr_units recover_orphans tick_prs_prime recover_orphan_landing stuck_worker_disposition; do
  FIXTURE_PHASE="$name"
  tick_prs_changed
  acquire_scheduler_lock || fail "could not lock for $name"
  phase "$name"
  [[ "${SCHED_LOCK_HELD:-false}" == true ]] || fail "$name did not reacquire the ledger lock"
  release_scheduler_lock
  grep -q "^$name free " "$FIXTURE_CALLS" || fail "$name did not fetch the cold census outside the lock"
done
if grep -q ' held ' "$FIXTURE_CALLS"; then fail "GitHub was called while the ledger lock was held: $(cat "$FIXTURE_CALLS")"; fi

stuck_worker_stop() { :; }
alive() { return 0; }
scheduler_recut_route() { gh issue edit "$1"; }
scheduler_issue_state() { gh issue view "$1"; }
cancel_unit_runs() { gh run list; }
printf '%s\n%s\n' '{"type":"item.completed","item":{"type":"command_execution","command":"one"}}' '{"type":"item.completed","item":{"type":"command_execution","command":"two"}}' > "$fixture/supervisor/cap.log"
IMPLEMENT_COMMAND_CAP=1
for mode in cap-ok cap-fail cap-change; do
  FIXTURE_PHASE="$mode" FIXTURE_MODE="$mode"
  printf '{"units":[{"id":"issue-42","issue":42,"pr":42,"stage":"implement","history":[]}]}\n' > "$UNITS"
  printf '{"workers":[{"pid":99999,"unit":"issue-42","type":"implement","log":"cap.log","harvested":false}]}\n' > "$WORKERS"
  TICK_PRS='[]'
  acquire_scheduler_lock || fail "could not lock for $mode"
  phase stuck_worker_disposition
  release_scheduler_lock
  grep -q "^$mode free issue edit" "$FIXTURE_CALLS" || fail "$mode did not route outside the lock"
  grep -q "^$mode reserved$" "$FIXTURE_CALLS" || fail "$mode left the capped unit runnable during the recut"
  if [[ "$mode" == cap-ok ]]; then
    jq -e '.units[0].stage == "blocked-external"' "$UNITS" >/dev/null || fail 'command cap did not route to recut'
  elif [[ "$mode" == cap-fail ]]; then
    grep -q "^$mode free run list" "$FIXTURE_CALLS" || fail 'command cap cancellation ran under the lock'
    jq -e '.units[0].stage == "supervisor-review"' "$UNITS" >/dev/null || fail 'failed recut did not reach supervisor review'
  else
    jq -e '.units[0].stage == "closed"' "$UNITS" >/dev/null || fail 'command cap overwrote a unit changed during the recut'
  fi
done
IMPLEMENT_COMMAND_CAP=0
printf '{"workers":[]}\n' > "$WORKERS"
if grep -q ' held ' "$FIXTURE_CALLS"; then fail "GitHub was called while the ledger lock was held: $(cat "$FIXTURE_CALLS")"; fi

FIXTURE_PHASE=cap-recovery FIXTURE_MODE=normal
scheduler_issue_state() { printf '{"state":"needs-recut"}\n'; }
active_pid="$BASHPID"
active_start="$(coord_process_start_ticks "$active_pid" 2>/dev/null || :)"
jq -cn --argjson pid "$active_pid" --arg start "$active_start" '{units:[{id:"issue-42",issue:42,stage:"blocked-external",history:[],size_recut_pending:true,command_cap_route:{pid:$pid,start:$start}}]}' > "$UNITS"
acquire_scheduler_lock || fail 'could not lock for active command-cap recut'
reconcile_size_recuts
release_scheduler_lock
jq -e '.units[0].stage == "blocked-external" and .units[0].command_cap_route != null' "$UNITS" >/dev/null || fail 'active command-cap recut was released'
jq -cn '{units:[{id:"issue-42",issue:42,stage:"blocked-external",history:[],size_recut_pending:true,command_cap_route:{pid:99999999,start:"1"}}]}' > "$UNITS"
acquire_scheduler_lock || fail 'could not lock for interrupted command-cap recut'
reconcile_size_recuts
release_scheduler_lock
jq -e '.units[0].stage == "blocked-external" and .units[0].size_recut_pending == true and .units[0].command_cap_route == null' "$UNITS" >/dev/null || fail 'interrupted command-cap recut did not resume reconciliation'
jq -cn '{units:[{id:"issue-42",issue:42,stage:"supervisor-review",history:[],size_recut_pending:true,command_cap_route:{pid:99999999,start:"1"}}]}' > "$UNITS"
acquire_scheduler_lock || fail 'could not lock for interrupted command-cap supervisor routing'
reconcile_size_recuts
release_scheduler_lock
jq -e '.units[0].stage == "supervisor-review" and .units[0].size_recut_pending == null and .units[0].command_cap_route == null' "$UNITS" >/dev/null || fail 'completed supervisor routing retained the interrupted recut reservation'
jq -cn '{units:[{id:"issue-42",stage:"blocked-external",history:[],size_recut_pending:true,command_cap_route:{pid:99999999,start:"1"}}]}' > "$UNITS"
acquire_scheduler_lock || fail 'could not lock for interrupted recut without an issue'
reconcile_size_recuts
release_scheduler_lock
jq -e '.units[0].stage == "supervisor-review" and .units[0].size_recut_pending == null and .units[0].command_cap_route == null' "$UNITS" >/dev/null || fail 'interrupted command-cap recut without an issue did not reach supervisor review'

FIXTURE_PHASE=adoption FIXTURE_MODE=census-change
printf '{"units":[{"id":"issue-42","issue":42,"lane":"pr","branch":"feature/42","stage":"parked","history":[]}]}\n' > "$UNITS"
tick_prs_changed
acquire_scheduler_lock || fail 'could not lock for adoption'
pr_adopt_held_units
release_scheduler_lock
jq -e '.units[0].stage == "closed" and .units[0].pr == null' "$UNITS" >/dev/null || fail 'adoption overwrote a unit changed during the census'

FIXTURE_PHASE=retry-active FIXTURE_MODE=normal
active_pid="$BASHPID"
active_start="$(coord_process_start_ticks "$active_pid" 2>/dev/null || :)"
jq -cn --arg report "$fixture/report.md" --argjson pid "$active_pid" --arg start "$active_start" '{units:[{id:"issue-42",issue:42,lane:"pr",branch:"feature/42",stage:"implement",history:[],pr_open_held:{report:$report,since:"2026-11-29T00:00:00Z",retry_pid:$pid,retry_start:$start}}]}' > "$UNITS"
TICK_PRS='[]'
acquire_scheduler_lock || fail 'could not lock for active retry'
recover_orphans
release_scheduler_lock
if grep -q '^retry-active .* pr create' "$FIXTURE_CALLS"; then fail 'a concurrent retry opened another PR'; fi
jq -e '.units[0].stage == "implement" and .units[0].pr_open_held.retry_pid != null' "$UNITS" >/dev/null || fail 'a concurrent retry changed the reserved unit'

for mode in normal create-change stale adopt-read-fail; do
  FIXTURE_PHASE="retry-$mode" FIXTURE_MODE="$mode"
  jq -cn --arg report "$fixture/report.md" '{units:[{id:"issue-42",issue:42,title:"fixture",lane:"pr",branch:"feature/42",stage:"implement",history:[],pr_open_held:{report:$report,since:"2026-11-29T00:00:00Z"}}]}' > "$UNITS"
  if [[ "$mode" == stale ]]; then jq '.units[0].pr_open_held += {retry_pid:99999999,retry_start:"1"}' "$UNITS" > "$fixture/units.tmp"; mv "$fixture/units.tmp" "$UNITS"; fi
  tick_prs_changed
  if [[ "$mode" == adopt-read-fail ]]; then TICK_PRS='[{"number":42,"headRefName":"feature/42","isDraft":false}]'; fi
  acquire_scheduler_lock || fail "could not lock for $mode"
  recover_orphans
  [[ "${SCHED_LOCK_HELD:-false}" == true ]] || fail "retry $mode did not reacquire the ledger lock"
  release_scheduler_lock
  if [[ "$mode" == adopt-read-fail ]]; then
    ! grep -q "^retry-$mode .* pr create" "$FIXTURE_CALLS" || fail 'retry created a PR that was already in the census'
  else
    grep -q "^retry-$mode free pr create" "$FIXTURE_CALLS" || fail "retry $mode did not open a PR outside the lock"
  fi
  if [[ "$mode" != create-change ]]; then
    jq -e '.units[0].stage == "review-pending" and .units[0].pr == 42' "$UNITS" >/dev/null || fail 'successful retry did not advance the unit'
  else
    jq -e '.units[0].stage == "closed" and .units[0].pr == null' "$UNITS" >/dev/null || fail 'retry overwrote a unit changed while opening the PR'
  fi
done
if grep -q ' held ' "$FIXTURE_CALLS"; then fail "GitHub was called while the ledger lock was held: $(cat "$FIXTURE_CALLS")"; fi
printf 'scheduler-gh-lock-phases.test.sh: PASS\n'
