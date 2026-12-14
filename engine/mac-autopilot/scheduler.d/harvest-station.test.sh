#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/../.." && pwd -P)"
fail() { echo "harvest-station.test.sh: $*" >&2; exit 1; }

fixture="$test_env_root/harvest-station"
supervisor="$fixture/supervisor"
mkdir -p "$supervisor/autopi/alerts" "$fixture/repo"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$supervisor" \
  MAC_AUTOPILOT_RUNTIME_DIR="$supervisor/autopi" REQUIRED_PR_CHECKS_FILE="$fixture/required-pr-checks.json"
printf '%s\n' '{"required":[],"current_regression":"","legacy_regression":[]}' > "$REQUIRED_PR_CHECKS_FILE"
cp "$engine_dir/mac-autopilot/config.template.json" "$supervisor/autopi/config.json"
echo '{"units":[]}' > "$supervisor/autopi/units.json"
echo '{"workers":[]}' > "$supervisor/autopi/workers.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
source "$engine_dir/coord.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

td="$fixture/run"; mkdir -p "$td/alerts"
A="$td"; LOG="$td/scheduler.log"; UNITS="$td/units.json"; WORKERS="$td/workers.json"
STAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"; SCHED_LOCK="$td/.scheduler.lock"; SCHED_LOCK_HELD=false
HARVEST_STATION_LOCK="$td/.harvest-station.lock"; PAUSE_FILE="$td/PAUSE"
echo '{"units":[]}' > "$UNITS"
git() { :; }

two_workers() { printf '%s\n' '{"workers":[{"pid":4101,"unit":"pr-1","type":"review"},{"pid":4102,"unit":"pr-2","type":"repair"}]}' > "$WORKERS"; }
calls="$td/calls"
harvest_worker_alive() { return 1; }
harvest_workers() {
  [[ "${SCHED_LOCK_HELD:-false}" != true && ! -e "$SCHED_LOCK" ]] || { echo "harvest_workers ran with the ledger lock" >> "$calls"; return 1; }
  printf 'harvest local_only=%s only=%s\n' "$1" "${2:-}" >> "$calls"
  [[ -n "${2:-}" ]] || return 0
  if declare -F workers_update >/dev/null; then
    workers_update --argjson pid "${2%%:*}" --arg unit "${2#*:}" '(.workers[] | select(.pid == $pid and .unit == $unit)) |= (.harvested = true)'
  else
    jqf --argjson pid "${2%%:*}" --arg unit "${2#*:}" '(.workers[] | select(.pid == $pid and .unit == $unit)) |= (.harvested = true)' "$WORKERS" | write_state "$WORKERS"
  fi
}
coord_reconcile_systemd_real="$(declare -f coord_reconcile_systemd_workers)"
self_check_harvest_real="$(declare -f self_check_harvest)"
reset() { rm -rf "$SCHED_LOCK" "$HARVEST_STATION_LOCK" "$A/.harvest-station-epoch" "$A/.harvest-live-epoch" "$PAUSE_FILE"; : > "$calls"; : > "$LOG"; two_workers; }

reset
harvest_station_tick
[[ "$(grep -c '^harvest ' "$calls")" == 2 ]] || fail "expected one harvest per worker: $(cat "$calls")"
grep -Fxq 'harvest local_only=false only=4101:pr-1' "$calls" && grep -Fxq 'harvest local_only=false only=4102:pr-2' "$calls" \
  || fail "each worker must be harvested on its own: $(cat "$calls")"
! grep -q 'ran with the ledger lock' "$calls" || fail "a slow step ran while the ledger lock was held: $(cat "$calls")"
for step in coord_reap coord_systemd coord_scheduler self_check_harvest precheck_harvest recover_orphans; do
  grep -Fq "harvest-step name=$step " "$LOG" || fail "follow-up step $step did not run"
done
[[ "$(jq '[.workers[] | select(.harvested == true)] | length' "$WORKERS")" == 2 ]] || fail 'workers left unharvested'
[[ ! -e "$SCHED_LOCK" && ! -e "$HARVEST_STATION_LOCK" ]] || fail 'a finished pass left a lock'
line="$(grep 'harvest-station done' "$LOG")"
[[ "$line" =~ secs=[0-9]+\ gh_calls=[0-9]+\ gql=[0-9]+\ rest=[0-9]+\ gh_locked=[0-9]+\ lock_wait=[0-9]+\ lock_hold=[0-9]+\ workers=2\ harvested=2\ deferred=0\ limit=240s\ ended=[0-9:]+Z\ phases=harvest_workers:[0-9]+s/[0-9]+gh/cpu=[0-9]+\.[0-9]{3}s,coord_reap:[0-9]+s/[0-9]+gh/cpu=[0-9]+\.[0-9]{3}s,coord_systemd: ]] \
  || fail "the pass line lacks its measured fields: $line"

reset
printf '%s\n' '{"workers":[{"pid":4101,"unit":"pr-1","type":"review"},{"pid":4102,"unit":"pr-2","type":"repair"},{"pid":4103,"unit":"pr-3","type":"implement"}]}' > "$WORKERS"
AUTOPI_HARVEST_STATION_BATCH_SIZE=1 harvest_station_tick
[[ "$(jq '[.workers[] | select(.harvested == true)] | length' "$WORKERS")" == 1 ]] || fail 'one harvest pass exceeded its worker batch'
grep -Fq 'buffer=workers.json batch_size=1' "$LOG" || fail 'the harvest pass did not report its input buffer and batch size'
rm -rf "$HARVEST_STATION_LOCK"
harvest_station_tick
[[ "$(jq '[.workers[] | select(.harvested == true)] | length' "$WORKERS")" == 3 ]] || fail 'a later harvest batch did not collect the remaining workers'

reset
real_candidates="$(declare -f hs_candidates)"
hs_candidates() { printf '4101:pr-1\n4101:pr-1\n'; }
harvest_station_tick
eval "$real_candidates"
[[ "$(grep -c '^harvest ' "$calls")" == 1 ]] || fail "a worker was harvested twice: $(cat "$calls")"

reset
printf '%s\n' '{"workers":[{"pid":4102,"unit":"pr-2","type":"repair"},{"pid":4103,"unit":"pr-3","type":"implement"},{"pid":4101,"unit":"pr-1","type":"rereview"}]}' > "$WORKERS"
AUTOPI_HARVEST_STATION_BATCH_SIZE=1 harvest_station_tick
grep -Fxq 'harvest local_only=false only=4101:pr-1' "$calls" || fail "a finished review waited behind older repair and implement workers: $(cat "$calls")"

reset
mkdir "$SCHED_LOCK"; printf '%s\n' "$$" > "$SCHED_LOCK/pid"
SECONDS=0
AUTOPI_HARVEST_STATION_LIMIT_SECONDS=10 harvest_station_tick
[[ "$(cat "$SCHED_LOCK/pid")" == "$$" ]] || fail 'the station took or released a lock it did not own'
! grep -q '^harvest ' "$calls" || fail "the station harvested while the tick held the ledger lock: $(cat "$calls")"
grep -Eq 'harvest-station done .*workers=0 harvested=0 deferred=1 ' "$LOG" || fail "busy-lock pass did not defer before reading the worker ledger: $(cat "$LOG")"
grep -Eq 'lock_wait=[1-9]' "$LOG" || fail "the lock wait was not measured: $(cat "$LOG")"
rm -rf "$SCHED_LOCK"

reset
selfcheck_ledger="$td/selfcheck-ledger"; : > "$selfcheck_ledger"
self_check_harvest_stub="$(declare -f self_check_harvest)"
self_check_harvest() { echo "self-check ledger locked=$SCHED_LOCK_HELD" >> "$selfcheck_ledger"; }
harvest_workers_stub="$(declare -f harvest_workers)"
harvest_workers() { echo "harvest-started" >> "$selfcheck_ledger"; HARVEST_STATION_DEADLINE=$SECONDS; mkdir "$SCHED_LOCK"; printf '%s\n' "$$" > "$SCHED_LOCK/pid"; }
harvest_station_tick
eval "$harvest_workers_stub"; eval "$self_check_harvest_stub"
[[ "$(head -n1 "$selfcheck_ledger")" == 'self-check ledger locked=false' ]] || fail "self_check_harvest did not run unlocked before harvest_workers: $(cat "$selfcheck_ledger")"
grep -Fxq 'self-check ledger locked=false' "$selfcheck_ledger" || fail "a finished self-check did not run unlocked when harvest_workers used the whole budget: $(cat "$selfcheck_ledger")"
rm -rf "$SCHED_LOCK"

reset
eval "$self_check_harvest_real"
self_check_output="$td/cas-self-check"; parse_started="$td/cas-parse-started"; parse_release="$td/cas-parse-release"
echo '{"units":[{"id":"pr-1","stage":"implement","self_check_pid":9001,"self_check_output":"'"$self_check_output"'","self_check_start":"1","self_check_sha":"0123456789012345678901234567890123456789"}]}' > "$UNITS"
echo '{"workers":[]}' > "$WORKERS"
echo pass > "$self_check_output.result"
SCHED_LOCK_HELD=false HARVEST_STATION_ACTIVE=true HARVEST_STATION_DEADLINE=$((SECONDS + 600))
HS_LOCK_WAIT=0; HS_LOCK_HOLD=0; HS_HOLD_FROM=0
HARVEST_CAS_ACTIVE=false; HARVEST_CAS_NO_WORKER=false; HARVEST_CAS_UNIT_ONLY=false; HARVEST_CAS_STALE=false; HARVEST_CAS_UNIT=""; HARVEST_CAS_PID=""
cat() {
  if [[ "${1:-}" == "$self_check_output.result" ]]; then
    : > "$parse_started"
    for _ in $(seq 100); do [[ -e "$parse_release" ]] && break; command sleep 0.01; done
  fi
  command cat "$@"
}
(
  for _ in $(seq 100); do [[ -e "$parse_started" ]] && break; command sleep 0.01; done
  [[ -e "$parse_started" ]] || exit 1
  until acquire_scheduler_lock; do command sleep 0.01; done
  jqf --arg output "$self_check_output.next" '.units[0].self_check_pid=9002 | .units[0].self_check_output=$output | .units[0].self_check_start="2"' "$UNITS" | write_state "$UNITS"
  release_scheduler_lock
  : > "$parse_release"
) & self_check_writer=$!
self_check_harvest
wait "$self_check_writer" || fail 'the concurrent self-check writer did not finish'
unset -f cat
eval "$self_check_harvest_stub"
HARVEST_STATION_ACTIVE=false
[[ "$(jqf -r '.units[0].self_check_pid' "$UNITS")" == 9002 ]] || fail 'a stale self-check result cleared the new self-check pid'
[[ "$(jqf -r '.units[0].self_check_output' "$UNITS")" == "$self_check_output.next" ]] || fail 'a stale self-check result replaced the new output path'
[[ "$(jqf -r '.units[0].self_check_status // "missing"' "$UNITS")" == missing ]] || fail 'a stale self-check result committed its verdict'

reset
stale_recovery_output="$td/stale-red-self-check"
echo '{"units":[{"id":"pr-red","stage":"review-pending","self_check_output":"'"$stale_recovery_output"'","self_check_status":"red","self_check_infra_retries":0}]}' > "$UNITS"
echo '{"workers":[]}' > "$WORKERS"
SCHED_LOCK_HELD=false HARVEST_STATION_ACTIVE=true HARVEST_STATION_DEADLINE=$((SECONDS + 600))
HS_LOCK_WAIT=0; HS_LOCK_HOLD=0; HS_HOLD_FROM=0
HARVEST_CAS_ACTIVE=false; HARVEST_CAS_NO_WORKER=false; HARVEST_CAS_UNIT_ONLY=false; HARVEST_CAS_STALE=false; HARVEST_CAS_UNIT=""; HARVEST_CAS_PID=""
harvest_station_cas_begin pr-red
harvest_station_cas_unit_only
acquire_scheduler_lock
printf '%s\n' '{"workers":[{"pid":9003,"unit":"pr-red","harvested":false}]}' > "$WORKERS"
release_scheduler_lock
harvest_unit_cas_check pr-red || fail 'unit-only CAS rejected an active worker row'
acquire_scheduler_lock
jqf --arg output "$stale_recovery_output.next" '.units[0].self_check_pid=9002 | .units[0].self_check_output=$output | .units[0].self_check_start="2"' "$UNITS" | write_state "$UNITS"
release_scheduler_lock
if self_check_before_review_recover_red pr-red "$stale_recovery_output"; then fail 'stale red recovery accepted a replaced self-check row'; fi
harvest_station_cas_end
HARVEST_STATION_ACTIVE=false
[[ "$(jqf -r '.units[0].self_check_pid' "$UNITS")" == 9002 ]] || fail 'stale red recovery cleared the newer self-check pid'
[[ "$(jqf -r '.units[0].self_check_output' "$UNITS")" == "$stale_recovery_output.next" ]] || fail 'stale red recovery replaced the newer output path'

reset
harvest_workers_saved="$(declare -f harvest_workers)"
harvest_workers() {
  printf '%s\n' 'harvest bound spent' >> "$calls"
  printf '%s\n' 'harvest bound spent' >> "$LOG"
  HARVEST_STATION_DEADLINE=$SECONDS
  mkdir "$SCHED_LOCK"
  printf '%s\n' "$$" > "$SCHED_LOCK/pid"
}
harvest_station_tick
eval "$harvest_workers_saved"
grep -Fq 'harvest-step name=precheck_harvest ' "$LOG" || fail "precheck_harvest did not run after the harvest bound: $(cat "$LOG")"
grep -Fq 'harvest-step name=recover_orphans ' "$LOG" || fail "recover_orphans did not run after the harvest bound: $(cat "$LOG")"
! grep -q 'ran with the ledger lock' "$calls" || fail "a slow follow-up ran with the ledger lock: $(cat "$calls")"
[[ "$(awk '/harvest-step name=precheck_harvest / { print NR; exit }' "$LOG")" -lt "$(awk '$0 == "harvest bound spent" { print NR; exit }' "$LOG")" ]] \
  || fail "precheck_harvest ran after the harvest bound: $(cat "$LOG")"
[[ "$(awk '/harvest-step name=recover_orphans / { print NR; exit }' "$LOG")" -lt "$(awk '$0 == "harvest bound spent" { print NR; exit }' "$LOG")" ]] \
  || fail "recover_orphans ran after the harvest bound: $(cat "$LOG")"

reset
harvest_workers_real="$(declare -f harvest_workers)"
touch "$td/hold"
harvest_workers() { : >> "$td/in-pass"; while [[ -e "$td/hold" ]]; do read -t 0.1 <> <(:) || :; done; eval "${harvest_workers_real#harvest_workers ()}"; }
( harvest_station_tick ) & first=$!
for _ in $(seq 100); do [[ -e "$td/in-pass" ]] && break; read -t 0.1 <> <(:) || :; done
[[ -e "$td/in-pass" ]] || fail 'the first pass never reached a harvest'
harvest_station_tick
[[ "$(grep -c 'harvest-station done' "$LOG")" == 0 ]] || fail 'a second pass ran beside the first'
rm -f "$td/hold"; wait "$first"
eval "$harvest_workers_real"
[[ ! -e "$HARVEST_STATION_LOCK" && ! -e "$SCHED_LOCK" ]] || fail 'locks left behind after the first pass'

reset
between="$td/between"; : > "$between"
harvest_workers_inner="$(declare -f harvest_workers)"
harvest_workers() {
  [[ ! -e "$SCHED_LOCK" ]] && echo unlocked >> "$between"
  eval "${harvest_workers_inner#harvest_workers ()}"
}
harvest_station_tick
eval "$harvest_workers_inner"
[[ "$(grep -c '^unlocked$' "$between")" == 2 ]] || fail "both worker harvests must run unlocked: $(cat "$between")"

reset; touch "$PAUSE_FILE"
harvest_station_tick
[[ "$(grep -c '^harvest ' "$calls")" == 2 ]] || fail 'a paused pass did not harvest'
rm -f "$PAUSE_FILE"

reset
printf '%s\n' '{"workers":[{"pid":4101,"unit":"pr-1","type":"review"},{"pid":4102,"unit":"pr-2","type":"repair"}]}' > "$WORKERS"
harvest_worker_alive() { [[ "$(jqf -r .pid <<<"$1")" == 4101 ]]; }
harvest_station_tick
grep -Fxq 'harvest local_only=false only=4101:pr-1' "$calls" || fail 'the first pass skipped the live-worker sweep'
: > "$calls"; printf '%s\n' '{"workers":[{"pid":4101,"unit":"pr-1","type":"review"},{"pid":4103,"unit":"pr-3","type":"repair"}]}' > "$WORKERS"
rm -rf "$HARVEST_STATION_LOCK"
harvest_station_tick
! grep -Fq 'only=4101:pr-1' "$calls" || fail "a live worker was visited again inside the sweep window: $(cat "$calls")"
grep -Fxq 'harvest local_only=false only=4103:pr-3' "$calls" || fail 'a finished worker waited for the live sweep'
harvest_worker_alive() { return 1; }

rm -f "$A/.harvest-station-epoch"
! harvest_station_fresh || fail 'a missing heartbeat counted as fresh'
echo $(( $(date +%s) - 1000 )) > "$A/.harvest-station-epoch"
! harvest_station_fresh || fail 'a stale heartbeat counted as fresh'
echo $(( $(date +%s) - 10 )) > "$A/.harvest-station-epoch"
harvest_station_fresh || fail 'a recent heartbeat did not count as fresh'
main_body="$(sed -n '/^main() {/,/^}/p' "$engine_dir/mac-autopilot/scheduler.sh")"
gate="$(awk '/tick_harvests=true/ { g = 1 } g' <<<"$main_body" | sed -n '1,/^  phase reconcile_size_recuts/p')"
for p in 'phase harvest_workers' 'coord_reap_expired' 'coord_reconcile_systemd_workers' 'coord_reconcile_scheduler_workers'; do
  grep -Fq "$p" <<<"$gate" || fail "the tick's gated block lacks $p"
done
before_gate="$(sed -n '1,/tick_harvests=true/p' <<<"$main_body")"
for p in 'phase harvest_workers' 'phase self_check_harvest' 'phase precheck_harvest' 'phase recover_orphans' 'coord_reap_expired'; do
  ! grep -Fq "$p" <<<"$before_gate" || fail "the tick runs $p before the station gate"
done
after_recut="$(sed -n '/^  phase reconcile_size_recuts/,/phase recover_orphan_landing/p' <<<"$main_body")"
for p in 'phase self_check_harvest' 'phase precheck_harvest' 'phase recover_orphans'; do
  grep -Fq "$p" <<<"$after_recut" || fail "the tick lost its fallback $p"
done
grep -Fq 'if [[ "$tick_harvests" == true ]]; then' <<<"$after_recut" || fail 'the tick self-check phases are not behind the same gate'

printf '%s\n' reconcile_size_recuts > "$A/.tick-phase"
( SCHED_STATION=true; phase_mark harvest_workers )
[[ "$(cat "$A/.tick-phase")" == reconcile_size_recuts ]] || fail "a station phase mark replaced the tick phase: $(cat "$A/.tick-phase")"
( phase_mark dispatch_pending )
[[ "$(cat "$A/.tick-phase")" == dispatch_pending ]] || fail 'the full tick must keep marking its own phase'

hl="$fixture/loop"; mkdir -p "$hl/live" "$hl/state"
cat > "$hl/live/scheduler.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$HL_CALLS"
SH
( AUTOPI_LOOP_LIBRARY_ONLY=true; source "$engine_dir/mac-autopilot/loop.sh"
  A="$hl/state"; LIVE="$hl/live"; export HL_CALLS="$hl/calls"; : > "$HL_CALLS"
  export AUTOPI_HARVEST_STATION_SECONDS=30 AUTOPI_DISPATCH_STATION_SECONDS=2147483647 AUTOPI_REFILL_SECONDS=2147483647 AUTOPI_DASHBOARD_SECONDS=2147483647 AUTOPI_CI_ADMISSION_SECONDS=2147483647
  echo '{"workers":[]}' > "$A/workers.json"
  sleep() { SECONDS=$((SECONDS + 5)); }
  refill_window 25 ) || fail 'refill window failed before the harvest station cadence'
[[ ! -s "$hl/calls" ]] || fail "the harvest station started before its cadence ($(cat "$hl/calls"))"
( AUTOPI_LOOP_LIBRARY_ONLY=true; source "$engine_dir/mac-autopilot/loop.sh"
  A="$hl/state"; LIVE="$hl/live"; export HL_CALLS="$hl/calls"
  export AUTOPI_HARVEST_STATION_SECONDS=30 AUTOPI_DISPATCH_STATION_SECONDS=2147483647 AUTOPI_REFILL_SECONDS=2147483647 AUTOPI_DASHBOARD_SECONDS=2147483647 AUTOPI_CI_ADMISSION_SECONDS=2147483647
  sleep() { SECONDS=$((SECONDS + 5)); }
  refill_window 40 ) || fail 'refill window failed at the harvest station cadence'
for _ in $(seq 50); do [[ -s "$hl/calls" ]] && break; command sleep 0.1; done
[[ "$(cat "$hl/calls")" == '--harvest-station' ]] || fail "the harvest station was not launched once on cadence ($(cat "$hl/calls" 2>/dev/null))"

rf="$hl/refill"; mkdir -p "$rf/live" "$rf/state"
cat > "$rf/live/scheduler.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$HL_CALLS"
SH
chmod +x "$rf/live/scheduler.sh"
(
  AUTOPI_LOOP_LIBRARY_ONLY=true; source "$engine_dir/mac-autopilot/loop.sh"
  A="$rf/state"; LIVE="$rf/live"
  export HL_CALLS="$rf/calls" HL_REFILL_ACTIVE="$rf/refill-active" HL_REFILL_RELEASE="$rf/refill-release" HL_DURING_REFILL="$rf/during-refill" HL_TICKS="$rf/ticks"
  : > "$HL_CALLS"
  echo 0 > "$HL_TICKS"
  export AUTOPI_HARVEST_STATION_SECONDS=60 AUTOPI_DISPATCH_STATION_SECONDS=2147483647 AUTOPI_REFILL_SECONDS=30 \
    AUTOPI_DASHBOARD_SECONDS=2147483647 AUTOPI_CI_ADMISSION_SECONDS=2147483647 AUTOPI_MERGE_STATION_SECONDS=2147483647
  echo '{"workers":[]}' > "$A/workers.json"
  unset REFILL_PID REFILL_ACTIVE_SIGNATURE
  sleep() {
    command sleep 0.005
    local ticks; ticks="$(cat "$HL_TICKS")"
    echo "$((ticks + ${1:-5}))" > "$HL_TICKS"
    SECONDS=$((SECONDS + ${1:-5}))
  }
  setsid() {
    if [[ " $* " == *" --harvest-station "* && -e "$HL_REFILL_ACTIVE" && ! -e "$HL_DURING_REFILL" ]]; then
      cat "$HL_TICKS" > "$HL_DURING_REFILL"
    fi
    command setsid "$@"
  }
  run_refill() {
    echo "$SECONDS" >> "$rf/refill-calls"
    : > "$HL_REFILL_ACTIVE"
    while [[ ! -e "$HL_REFILL_RELEASE" ]]; do command sleep 0.01; done
    rm -f "$HL_REFILL_ACTIVE"
  }
  refill_window 140
  : > "$HL_REFILL_RELEASE"
  [[ -z "${REFILL_PID:-}" ]] || wait "$REFILL_PID"
) || fail 'refill-window setup failed during the slow-refill case'
[[ -e "$rf/during-refill" ]] || fail 'the harvest station launch waited for the 120-second refill to finish'
[[ "$(cat "$rf/during-refill")" -le 120 ]] || fail "the harvest station launched after two 60-second cadences ($(cat "$rf/during-refill")s)"
[[ "$(wc -l < "$rf/refill-calls")" == 1 ]] || fail 'a slow refill was started more than once while it remained in flight'
grep -Fxq -- '--harvest-station' "$rf/calls" || fail 'the harvest station launch was not recorded'

reset
echo '{"units":[{"id":"pr-1","stage":"review","note":"before"}]}' > "$UNITS"
echo '{"workers":[{"pid":4101,"unit":"pr-1","type":"review"}]}' > "$WORKERS"
slow_started="$td/slow-started"; slow_lock="$td/slow-lock"; slow_changed="$td/slow-changed"; changed_during="$td/changed-during"
harvest_workers_saved="$(declare -f harvest_workers)"
harvest_workers() {
  if [[ -e "$SCHED_LOCK" ]]; then echo held > "$slow_lock"; else echo free > "$slow_lock"; fi
  : > "$slow_started"
  while [[ ! -e "$slow_changed" ]]; do kill -0 "$writer" 2>/dev/null || break; command sleep 0.05; done
  if [[ -e "$slow_changed" ]]; then : > "$changed_during"; printf '%s\n' "$(unit_field pr-1 .note)" > "$td/snapshot-note"; fi
  set_unit pr-1 '.stage="supervisor-review"' || :
}
station_pid=$BASHPID
(
  SCHED_LOCK_HELD=false HARVEST_STATION_ACTIVE=false
  unset HARVEST_CAS_ACTIVE HARVEST_CAS_UNIT HARVEST_CAS_EXPECTED HARVEST_CAS_STALE
  while [[ ! -e "$slow_started" ]]; do kill -0 "$station_pid" 2>/dev/null || exit 2; command sleep 0.01; done
  until acquire_scheduler_lock; do command sleep 0.05; done
  jqf --arg id pr-1 '.units |= map(if .id==$id then .stage="ready-to-merge" | .note="concurrent" else . end)' "$UNITS" | write_state "$UNITS"
  release_scheduler_lock
  : > "$slow_changed"
) & writer=$!
harvest_station_tick
wait "$writer" || fail 'the concurrent ledger writer did not finish'
eval "$harvest_workers_saved"
[[ "$(cat "$slow_lock")" == free ]] || fail 'the slow harvest step held the ledger lock'
[[ -e "$changed_during" ]] || fail 'the concurrent ledger change did not finish during the slow step'
[[ "$(cat "$td/snapshot-note")" == before ]] || fail 'harvest read the moved unit row outside its captured snapshot'
[[ "$(jqf -r '.units[0].stage' "$UNITS")" == ready-to-merge ]] || fail 'the delayed harvest write overwrote the concurrent unit stage'
[[ "$(jqf -r '.units[0].note' "$UNITS")" == concurrent ]] || fail 'the delayed harvest write dropped a concurrent unit field'

reset
COORD_DIR="$td/claims"; COORD_LEASE_SECONDS=900
coord_acquire station-systemd owner-systemd systemd-worker ticket fake.service review || fail 'could not create coordinator fixture'
coord_calls="$td/coord-calls"; : > "$coord_calls"
systemctl() {
  [[ "${SCHED_LOCK_HELD:-false}" != true && ! -e "$SCHED_LOCK" ]] || fail 'systemd state read held the ledger lock'
  echo systemd-unlocked >> "$coord_calls"
  printf 'active\n'
}
coord_renew_real="$(declare -f coord_renew)"; eval "${coord_renew_real/coord_renew/coord_renew_real}"
coord_renew() {
  [[ "${SCHED_LOCK_HELD:-false}" == true && -e "$SCHED_LOCK" ]] || fail 'claim renewal did not hold the ledger lock first'
  echo renew-ledger-locked >> "$coord_calls"
  coord_renew_real "$@"
}
eval "$coord_reconcile_systemd_real"
coord_reconcile_systemd_workers || fail 'systemd claim reconciliation failed'
grep -Fxq systemd-unlocked "$coord_calls" || fail 'systemd state was not read'
grep -Fxq renew-ledger-locked "$coord_calls" || fail 'claim renewal was not serialized with the ledger'
[[ ! -e "$SCHED_LOCK" ]] || fail 'coordinator reconciliation left the ledger lock held'

reset
selfcheck_calls="$td/selfcheck-calls"; : > "$selfcheck_calls"
self_check_harvest_skip_saved="$(declare -f self_check_harvest)"
self_check_harvest() { echo called >> "$selfcheck_calls"; }
AUTOPI_HARVEST_STATION_LIMIT_SECONDS=10 harvest_station_tick
eval "$self_check_harvest_skip_saved"
[[ ! -s "$selfcheck_calls" ]] || fail "self-check ran with under a minute of station budget left: $(cat "$selfcheck_calls")"
grep -Fq 'self-check skipped: station budget left' "$LOG" || fail "the skipped self-check left no reason in the pass log"
rm -rf "$SCHED_LOCK"

reset
yield_log="$td/yield-log"; : > "$yield_log"
yield_saved="$(declare -f scheduler_lock_yield_between_units self_check_retake_bounded reacquire_scheduler_lock_timed scheduler_queue_clear release_scheduler_lock acquire_scheduler_lock_wait)"
scheduler_queue_clear() { echo queued >> "$yield_log"; return 1; }
release_scheduler_lock() { echo released >> "$yield_log"; SCHED_LOCK_HELD=false; }
acquire_scheduler_lock_wait() { echo "wait=$1" >> "$yield_log"; return 1; }
reacquire_scheduler_lock_timed() { echo timed >> "$yield_log"; return 1; }
HARVEST_STATION_ACTIVE=true; SCHED_LOCK_HELD=true; HARVEST_STATION_DEADLINE=$(( SECONDS + 100 ))
rc=0; SELF_CHECK_BOUNDED_YIELD=true scheduler_lock_yield_between_units || rc=$?
[[ "$rc" == 1 ]] || fail "a self-check whose lock re-take never succeeded did not give up: rc=$rc"
[[ "$(grep -c '^wait=' "$yield_log")" == 3 ]] || fail "the lock re-take was not capped at 3 tries: $(cat "$yield_log")"
[[ "$(grep -c '^timed$' "$yield_log")" == 0 ]] || fail "the bounded path fell back to the unbounded re-take"
[[ "$(grep -c '^released$' "$yield_log")" == 1 ]] || fail "the yield released the lock more than once: $(cat "$yield_log")"
: > "$yield_log"; HARVEST_STATION_DEADLINE=$SECONDS; SCHED_LOCK_HELD=true
rc=0; SELF_CHECK_BOUNDED_YIELD=true scheduler_lock_yield_between_units || rc=$?
[[ "$rc" == 1 && "$(grep -c '^wait=' "$yield_log")" == 0 ]] || fail "a spent station budget still tried to retake the lock: $(cat "$yield_log")"
eval "$yield_saved"
rm -rf "$SCHED_LOCK"

echo 'harvest-station.test.sh: pass (unlocked harvest, short CAS ledger writes, no double harvest, bounded deferral, one pass at a time, tick gate, loop cadence, ordered coordinator locks)'
