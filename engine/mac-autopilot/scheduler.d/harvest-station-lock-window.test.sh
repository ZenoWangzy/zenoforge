#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/../.." && pwd -P)"
fail() { echo "harvest-station-lock-window.test.sh: $*" >&2; exit 1; }

fixture="$test_env_root/harvest-station-lock-window"
supervisor="$fixture/supervisor"
mkdir -p "$supervisor/autopi/alerts" "$fixture/repo"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$supervisor" \
  MAC_AUTOPILOT_RUNTIME_DIR="$supervisor/autopi" REQUIRED_PR_CHECKS_FILE="$fixture/required-pr-checks.json"
export COORD_DIR="$fixture/claims" COORD_RELEASED_RETAIN_SECONDS=3600
printf '%s\n' '{"required":[],"current_regression":"","legacy_regression":[]}' > "$REQUIRED_PR_CHECKS_FILE"
cp "$engine_dir/mac-autopilot/config.template.json" "$supervisor/autopi/config.json"
echo '{"units":[]}' > "$supervisor/autopi/units.json"
echo '{"workers":[]}' > "$supervisor/autopi/workers.json"
git -C "$fixture/repo" init -q
git -C "$fixture/repo" -c user.name=fixture -c user.email=fixture@example.org commit --allow-empty -qm fixture
git -C "$fixture/repo" update-ref refs/remotes/origin/main "$(git -C "$fixture/repo" rev-parse HEAD)"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
source "$engine_dir/coord.sh"
source "$engine_dir/coord-remote.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

td="$fixture/run"
mkdir -p "$td/alerts" "$SUP"
A="$td"; LOG="$td/scheduler.log"; UNITS="$td/units.json"; WORKERS="$td/workers.json"
STAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"; SCHED_LOCK="$td/.scheduler.lock"; SCHED_LOCK_HELD=false
HARVEST_STATION_LOCK="$td/.harvest-station.lock"; PAUSE_FILE="$td/PAUSE"
self_check_output="$SUP/self-check"
step_started="$td/self-check-started"; tick_finished="$td/tick-finished"
lock_probe="$td/refill-lock-probe"
echo '{"units":[{"id":"pr-self-check","stage":"ready-to-merge","self_check_pid":9001,"self_check_output":"'"$self_check_output"'","self_check_start":"1","self_check_sha":"0123456789012345678901234567890123456789"}]}' > "$UNITS"
expired_pid_start=""
command sleep 30 & expired_pid=$!
expired_pid_start="$(coord_process_start_ticks "$expired_pid")"
kill "$expired_pid"; wait "$expired_pid" 2>/dev/null || :
echo '{"workers":[{"pid":'"$$"',"unit":"pr-worker","type":"review","report":"review.md","log":"worker.log","started":"'"$STAMP"'","harvested":false},{"pid":'"$expired_pid"',"pid_start":'"$expired_pid_start"',"unit":"expired-worker","type":"review","provider":"test","claim_key":"issue-9001","claim_owner":"expired-worker-owner","report":"expired.md","log":"expired.log","started":"'"$STAMP"'","harvested":false}]}' > "$WORKERS"
mkdir -p "$COORD_DIR"
jq -cn --argjson pid "$expired_pid" --argjson pid_start "$expired_pid_start" \
  '{version:1,key:"issue-9001",owner:"expired-worker-owner",owner_kind:"scheduler-worker",subject:"9001",unit:"expired-worker",stage:"review",acquired_at:1,renewed_at:1,expires_at:0,pid:$pid,pid_start:$pid_start,intents:{}}' \
  > "$COORD_DIR/issue-9001.json"
echo pass > "$self_check_output.result"
: > "$SUP/review.md"; : > "$SUP/worker.log"
: > "$SUP/expired.md"; : > "$SUP/expired.log"

harvest_station_clock() {
  if [[ "$1" == self_check_harvest && "$2" == end ]]; then
    : > "$step_started"
    while [[ ! -e "$lock_probe" && ! -e "$tick_finished" ]]; do command sleep 0.01; done
    printf '%s\n' "$((SECONDS + 300))"
  else
    printf '%s\n' "$SECONDS"
  fi
}

station_pid=$BASHPID
(
  while [[ ! -e "$step_started" ]]; do
    [[ ! -e "$tick_finished" ]] || exit 1
    kill -0 "$station_pid" 2>/dev/null || exit 1
    command sleep 0.01
  done
  if acquire_scheduler_lock; then
    echo acquired > "$lock_probe"
    release_scheduler_lock
  else
    echo blocked > "$lock_probe"
  fi
) & contender=$!
AUTOPI_HARVEST_STATION_LIMIT_SECONDS=600 AUTOPI_HARVEST_STATION_BATCH_SIZE=1 harvest_station_tick
: > "$tick_finished"
wait "$contender" || fail 'the concurrent refill lock probe did not finish'

step_log="$(grep 'harvest-step name=' "$LOG")"
[[ "$(grep -c 'harvest-step name=' "$LOG")" == 7 ]] || fail "the live fixture tick did not log one line per timed step: $step_log"
grep -Eq 'harvest-step name=[^ ]+ secs=[0-9]+ lock_at_start=(true|false) ledger_lock_us=[0-9]+$' "$LOG" || fail "a timed step lacks seconds or lock state: $step_log"
self_check_step="$(grep -F 'harvest-step name=self_check_harvest ' "$LOG")"
self_check_secs="$(sed -n 's/.*secs=\([0-9][0-9]*\).*/\1/p' <<<"$self_check_step")"
[[ "$self_check_secs" =~ ^[0-9]+$ ]] && (( self_check_secs > 289 )) && [[ "$self_check_step" == *'lock_at_start=false '* ]] || fail "the slow self-check did not exceed the refill wait while unlocked: $step_log"
self_check_lock_us="$(sed -n 's/.*ledger_lock_us=\([0-9][0-9]*\)$/\1/p' <<<"$(grep -F 'harvest-step name=self_check_harvest ' "$LOG")")"
[[ "$self_check_lock_us" =~ ^[0-9]+$ ]] && (( self_check_lock_us < 10000000 )) || fail "the self-check ledger commit consumed at least ten seconds of the simulated slow phase: $step_log"
[[ "$(cat "$lock_probe")" == acquired ]] || fail "the 300-second self-check blocked the ledger lock: $(cat "$lock_probe"); $step_log"
grep -Fq 'harvest-step name=precheck_harvest ' "$LOG" || fail "precheck timing was not logged: $step_log"
grep -Fq 'harvest-step name=recover_orphans ' "$LOG" || fail "orphan recovery timing was not logged: $step_log"
grep -Fq 'harvest-step name=harvest_workers ' "$LOG" || fail "worker harvest timing was not logged: $step_log"
grep -Fq 'harvest-step name=coord_reap ' "$LOG" || fail "claim reap timing was not logged: $step_log"
grep -Eq 'harvest-step name=coord_reap secs=[0-9]+ lock_at_start=false ' "$LOG" || fail "claim reaping ran under the ledger lock: $step_log"
grep -E 'harvest-step name=coord_reap .*ledger_lock_us=[1-9][0-9]*$' "$LOG" || fail "the expiry callback did not acquire the ledger lock for its short write: $step_log"
grep -Fq 'harvest-step name=coord_systemd ' "$LOG" || fail "systemd reconciliation timing was not logged: $step_log"
grep -Fq 'harvest-step name=coord_scheduler ' "$LOG" || fail "scheduler reconciliation timing was not logged: $step_log"
[[ "$(jq -r '[.workers[] | select(.unit=="expired-worker")][0].lease_expired // false' "$WORKERS")" == true ]] || fail 'the expired worker callback did not commit its short ledger update'
[[ "$(jq -r '.owner' "$COORD_DIR/issue-9001.json")" == null ]] || fail 'the expired worker claim was not released'
[[ ! -e "$SCHED_LOCK" && ! -e "$HARVEST_STATION_LOCK" ]] || fail 'the fixture tick left a lock behind'

coord_origin="$fixture/coord-origin.git"
command git init --bare -q "$coord_origin"
command git -C "$fixture/repo" remote add origin "$coord_origin"
REPO_DIR="$fixture/repo"; ZF_COORD=on; ZF_HOST_ID=fixture
coord_init || fail 'remote coordination fixture did not initialize'
coord_git_log="$td/coord-git-locks"; : > "$coord_git_log"
git() {
  local arg
  for arg in "$@"; do
    if [[ "$arg" == ls-remote || "$arg" == fetch || "$arg" == push ]]; then
      printf '%s %s\n' "$SCHED_LOCK_HELD" "$arg" >> "$coord_git_log"
      break
    fi
  done
  command git "$@"
}
ZF_COORD=off
coord_acquire issue-9003 systemd-owner systemd-worker 9003 remote-systemd.service review \
  || fail 'local systemd claim fixture could not be created'
ZF_COORD=on
coord_acquire issue-9003 systemd-owner systemd-worker 9003 remote-systemd.service review \
  || fail 'remote systemd claim fixture could not be created'
command sleep 30 & remote_worker_pid=$!
remote_worker_start="$(coord_process_start_ticks "$remote_worker_pid")"
echo '{"units":[{"id":"remote-worker","issue":9002,"stage":"review"}]}' > "$UNITS"
echo '{"workers":[{"pid":'"$remote_worker_pid"',"pid_start":'"$remote_worker_start"',"unit":"remote-worker","issue":9002,"type":"review","claim_key":"issue-9002","claim_owner":"remote-worker-owner","harvested":false}]}' > "$WORKERS"
coord_acquire issue-9002 remote-worker-owner scheduler-worker 9002 remote-worker review \
  "$remote_worker_pid" "$remote_worker_start" || fail 'remote worker claim fixture could not be created'
HARVEST_STATION_ACTIVE=true HARVEST_STATION_DEADLINE=$((SECONDS + 600))
HS_LOCK_WAIT=0; HS_LOCK_HOLD=0; HS_HOLD_FROM=0; LOCK_HOLD_US=0
[[ "$SCHED_LOCK_HELD" == false ]] || fail 'the station fixture entered remote reconciliation with a held ledger lock'
systemctl() { printf 'active\n'; }
coord_reconcile_systemd_workers || fail 'remote systemd claim reconciliation failed'
[[ "$SCHED_LOCK_HELD" == false && "$LOCK_HOLD_US" == 0 ]] || fail "remote systemd reconciliation took the ledger lock: held=$SCHED_LOCK_HELD lock_us=$LOCK_HOLD_US"
coord_reconcile_scheduler_workers || fail 'remote scheduler claim reconciliation failed'
[[ "$LOCK_HOLD_US" == 0 ]] || fail "remote reconciliation held the ledger lock without a local write: $LOCK_HOLD_US"
kill "$remote_worker_pid"; wait "$remote_worker_pid" 2>/dev/null || :
HARVEST_STATION_ACTIVE=false
unset -f systemctl git
grep -Eq '^false (ls-remote|fetch|push)$' "$coord_git_log" || fail "remote coordinator did not exercise an unlocked Git operation: $(cat "$coord_git_log")"
! grep -Eq '^true (ls-remote|fetch|push)$' "$coord_git_log" || fail "remote coordinator ran Git while the ledger lock was held: $(cat "$coord_git_log")"
[[ ! -e "$SCHED_LOCK" && ! -e "$HARVEST_STATION_LOCK" ]] || fail 'the fixture tick left a lock behind'
grep 'harvest-step name=' "$LOG"
echo 'harvest-station-lock-window.test.sh: pass'
