#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"
set +e
AGENT_DIR="${FORMAL_AGENT_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)}"
T="$(mktemp -d)"
trap 'for p in $(cat "$T"/pids 2>/dev/null); do kill "$p" 2>/dev/null; done; rm -rf "$T"' EXIT
export AGENT_HOME="$T/home"; mkdir -p "$AGENT_HOME" "$T/units" "$T/rt"
export ZF_COORD_CLOCK_FILE="$T/clock" ZF_COORD_LEASE_SECONDS=2 MAC_AUTOPILOT_RUNTIME_DIR="$T/rt"
CLOCK="$ZF_COORD_CLOCK_FILE"; SYSTEMCTL_LOG="$T/systemctl.log"; : > "$SYSTEMCTL_LOG"
echo '{"workers":[]}' > "$T/rt/workers.json"; echo '{"units":[]}' > "$T/rt/units.json"
clock() { echo "$1" > "$CLOCK"; }
clock 1000
systemctl() {
  local verb="$2" unit="${3%.service}"
  case "$verb" in
    show) cat "$T/units/$unit" 2>/dev/null || echo inactive ;;
    stop) echo "stop $unit" >> "$SYSTEMCTL_LOG"; echo inactive > "$T/units/$unit" ;;
  esac
}
unit_active() { echo active > "$T/units/$1"; }
stopped() { grep -qx "stop $1" "$SYSTEMCTL_LOG"; }
source "$AGENT_DIR/coord.sh"
fn() { sed -n "/^$2() {/,/^}/p" "$AGENT_DIR/$1"; }
for name in pipeline_claim_clear pipeline_live_worker_check pipeline_scheduler_unit_inflight pipeline_claim_begin pipeline_claim_drop pipeline_claim_keep \
  pipeline_batch_claim_acquire pipeline_batch_claim_drop pipeline_batch_claim_keep; do source <(fn issue-pipeline.sh "$name"); done
SCHEDULER_UNIT_TERMINAL_STAGES="$(sed -n "s/^SCHEDULER_UNIT_TERMINAL_STAGES='\(.*\)'$/\1/p" "$AGENT_DIR/lib.d/dispatch-gates.sh")"
source <(fn lib.d/dispatch-gates.sh scheduler_issue_unit_inflight)
PIPELINE_CLAIM_KEY=""; PIPELINE_CLAIM_OWNER=""; PIPELINE_CLAIM_UNIT=""; PIPELINE_CLAIM_STAGE=""
result() { echo "RESULT $1: $2"; }
read_owner() { coord_read "$1" 2>/dev/null | jq -r .owner; }
absent() { coord_read "$1" >/dev/null 2>&1; [[ $? == 1 ]]; }
try_rc() { "$@" >/dev/null 2>&1; echo $?; }

coord_acquire issue-7 owner-a systemd-worker 7 zf-implement-7 implement
held="$(try_rc coord_acquire issue-7 owner-b systemd-worker 7 zf-implement-7 implement)"
result one-owner-held "$([[ "$held" == 1 && "$(read_owner issue-7)" == owner-a ]] && echo HELD || echo "OWNED-TWICE rc=$held")"

clock 1003
coord_acquire issue-7 owner-b systemd-worker 7 zf-implement-7 implement
late="$(try_rc coord_renew issue-7 owner-a)"
result expired-takeover "$([[ "$(read_owner issue-7)" == owner-b ]] && echo TAKEN || echo KEPT)"
result late-owner-renew "$([[ "$late" == 1 && "$(read_owner issue-7)" == owner-b ]] && echo REFUSED || echo "RENEWED rc=$late")"

clock 1010
coord_acquire issue-8 owner-c systemd-worker 8 zf-implement-8 implement
clock 1013
revive="$(try_rc coord_renew issue-8 owner-c)"
result renew-expired "$([[ "$revive" == 1 ]] && echo REFUSED || echo "REVIVED rc=$revive")"
result renew-expired-claim "$(absent issue-8 && echo FREED || echo STILL-OWNED)"

clock 1020
coord_acquire issue-9 owner-d systemd-worker 9 zf-implement-9 implement
unit_active zf-implement-9
clock 1023
coord_acquire issue-9 owner-e systemd-worker 9 zf-implement-9 implement
result systemd-expiry-stops-unit "$(stopped zf-implement-9 && [[ "$(read_owner issue-9)" == owner-e ]] && echo STOPPED || echo LEFT-RUNNING)"

say() { echo "$*" >> "$T/say.log"; }
jqf() { jq "$@"; }
unit_field() { echo ""; }
set_unit() { return 0; }
stuck_worker_stop() { kill "$1" 2>/dev/null; wait "$1" 2>/dev/null; }
NOW_EPOCH=1000; WORKERS="$T/workers.json"
workers_update() { local t; t="$(mktemp "$T/w.XXXXXX")"; jq "$@" "$WORKERS" > "$t" && mv "$t" "$WORKERS"; }
source "$AGENT_DIR/mac-autopilot/scheduler.d/harvest-workers.sh"
sleep 300 & wpid=$!; echo "$wpid" >> "$T/pids"
wstart="$(coord_process_start_ticks "$wpid")"
jq -n --argjson pid "$wpid" --argjson start "$wstart" '{workers:[{pid:$pid,pid_start:$start,unit:"issue-10",issue:"10",type:"implement",provider:"codex",claim_key:"issue-10",claim_owner:"owner-f"}]}' > "$WORKERS"
clock 1030
coord_acquire issue-10 owner-f scheduler-worker 10 issue-10 implement
coord_renew issue-10 owner-f "$wpid" "$wstart"
clock 1033
coord_read issue-10 >/dev/null 2>&1
sleep 0.3
result scheduler-expiry-stops-worker "$(kill -0 "$wpid" 2>/dev/null && echo LEFT-RUNNING || echo STOPPED)"

clock 1040
pipeline_claim_begin 11 implement zf-implement-11
pipeline_claim_drop
result launch-failure-drop "$(absent issue-11 && echo RELEASED || echo STILL-OWNED)"

pipeline_claim_begin 12 implement zf-implement-12
clock 1043
unit_active zf-implement-12
: > "$SYSTEMCTL_LOG"
keep_lost="$(try_rc pipeline_claim_keep)"
result keep-lost-claim "$([[ "$keep_lost" == 1 ]] && stopped zf-implement-12 && echo UNIT-STOPPED || echo "UNIT-KEPT rc=$keep_lost")"

clock 1050
pipeline_claim_begin 13 implement zf-implement-13
unit_active zf-implement-13
keep_ok="$(try_rc pipeline_claim_keep)"
result keep-owned "$([[ "$keep_ok" == 0 && -n "$(read_owner issue-13)" ]] && echo CLAIM-KEPT || echo "CLAIM-LOST rc=$keep_ok")"

clock 1060
pipeline_claim_begin 51 implement zf-implement-51
clock 1063
coord_acquire issue-51 owner-g systemd-worker 51 zf-implement-51 implement
unit_active zf-implement-51
: > "$SYSTEMCTL_LOG"
late_keep="$(try_rc pipeline_claim_keep)"
result late-launch-keep "$([[ "$late_keep" == 1 ]] && stopped zf-implement-51 && echo UNIT-STOPPED || echo "UNIT-KEPT rc=$late_keep")"

clock 1070
coord_acquire issue-21 owner-h systemd-worker 21 zf-implement-21 implement
issues=(21 22 23)
pipeline_batch_claim_acquire owner-batch1 advisor-batch zf-advisor-batch issues >/dev/null 2>&1
result batch-held-member "$([[ "${issues[*]}" == '22 23' && "$(read_owner issue-22)" == owner-batch1 && "$(read_owner issue-21)" == owner-h ]] && echo DROPPED-AND-CLAIMED || echo "MEMBERS=${issues[*]}")"

printf 'not json\n' > "$COORD_DIR/issue-32.json"
issues=(31 32)
pipeline_batch_claim_acquire owner-batch2 advisor-batch zf-advisor-batch2 issues >/dev/null 2>&1
batch_rc=$?
result batch-unknown-member "$([[ "$batch_rc" == 3 ]] && absent issue-31 && echo ROLLED-BACK || echo "HELD rc=$batch_rc")"

clock 1100
ACQ_STEP=0
eval "$(declare -f coord_acquire | sed '1s/coord_acquire/coord_acquire_real/')"
coord_acquire() {
  local rc
  coord_acquire_real "$@"; rc=$?
  if (( ACQ_STEP > 0 )); then clock $(( $(cat "$CLOCK") + ACQ_STEP )); ACQ_STEP=0; fi
  return "$rc"
}
ACQ_STEP=1
issues=(41 42)
pipeline_batch_claim_acquire owner-batch3 advisor-batch zf-advisor-batch3 issues >/dev/null 2>&1
clock 1102
coord_acquire issue-41 owner-i systemd-worker 41 zf-implement-41 implement
unit_active zf-advisor-batch3
: > "$SYSTEMCTL_LOG"
keep_err="$(pipeline_batch_claim_keep owner-batch3 zf-advisor-batch3 41 42 2>&1 >/dev/null)"
if stopped zf-advisor-batch3; then drop_result=UNIT-STOPPED
elif [[ "$keep_err" == *'batch claim renewal failed for #41'* && "$keep_err" == *'issues=42'* ]]; then drop_result=UNIT-CONTINUES
else drop_result=KEEP-DID-NOT-RUN; fi
result batch-keep-dropped-member "$drop_result"
result batch-dropped-member-owner "$([[ "$(read_owner issue-41)" == owner-i && "$(read_owner issue-42)" == owner-batch3 ]] && echo OTHER-OWNER || echo "OWNER=$(read_owner issue-41)")"

COORD_LEASE_SECONDS=900
clock 3000
issues=(61 62)
pipeline_batch_claim_acquire owner-batch4 advisor-batch zf-advisor-batch4 issues >/dev/null 2>&1
clock 3121
coord_reconcile_systemd_workers >/dev/null 2>&1
result prelaunch-reconcile-release "$(absent issue-61 && absent issue-62 && echo RELEASED || echo HELD)"
coord_acquire issue-61 owner-j systemd-worker 61 zf-implement-61 implement
unit_active zf-advisor-batch4
: > "$SYSTEMCTL_LOG"
keep_err="$(pipeline_batch_claim_keep owner-batch4 zf-advisor-batch4 61 62 2>&1 >/dev/null)"
if stopped zf-advisor-batch4; then late_result=UNIT-STOPPED
elif [[ "$keep_err" == *'kept no member claims'* && "$(read_owner issue-61)" == owner-j ]]; then late_result=UNIT-CONTINUES
else late_result=KEEP-DID-NOT-RUN; fi
result batch-keep-after-release "$late_result"
