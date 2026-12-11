#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/locks-views-reclaim-race"
rm -rf -- "$fixture"
mkdir -p "$fixture"
fail() { echo "locks-views-reclaim-race.test.sh: $*" >&2; exit 1; }

common="$fixture/common.sh"
cat > "$common" <<'COMMON'
set -euo pipefail
source "$SCHED_DIR/core.sh"
source "$SCHED_DIR/../../coord.sh"
source "$SCHED_DIR/locks-views.sh"
wait_for() { local _; for _ in $(seq 200); do [[ -e "$SYNC/$1" ]] && return 0; command sleep 0.05; done; return 1; }
COMMON

holder="$fixture/holder.sh"
cat > "$holder" <<'HOLDER'
source "$COMMON"
wait_for "$NAME-go"
acquire_scheduler_lock
: > "$SYNC/$NAME-held"
if [[ "${RELEASE:-no}" == yes ]]; then wait_for "$NAME-release"; release_scheduler_lock; : > "$SYNC/$NAME-released"; fi
wait_for done || :
HOLDER

waiter="$fixture/waiter.sh"
cat > "$waiter" <<'WAITER'
source "$COMMON"
rival() {
  [[ ! -e "$SYNC/hook-fired" ]] || return 0
  : > "$SYNC/hook-fired"
  if [[ "$MODE" == a ]]; then : > "$SYNC/p1-release"; wait_for p1-released; fi
  : > "$SYNC/p3-go"; wait_for p3-held
}
if [[ "$MODE" == a ]]; then
  eval "$(declare -f scheduler_lock_pid_reused | sed '1s/.*/real_pid_reused ()/')"
  scheduler_lock_pid_reused() { rival; real_pid_reused "$@"; }
else
  kill() { [[ "$1 $2" == "-0 $GHOST" ]] && rival; builtin kill "$@"; }
fi
rc=0; acquire_scheduler_lock || rc=$?
printf '%s\n' "$rc" > "$SYNC/waiter-rc"
WAITER

run_case() {
  local mode=$1 ghost="" p1=""
  export MODE=$mode SYNC="$fixture/sync-$mode" COMMON="$common" SCHED_DIR="$script_dir" AGENT_HOME="$fixture" STAMP=test
  export SCHED_LOCK="$fixture/$mode.lock" LOG="$fixture/$mode.log"
  mkdir -p "$SYNC"
  if [[ $mode == a ]]; then
    NAME=p1 RELEASE=yes bash "$holder" & p1=$!
    : > "$SYNC/p1-go"; wait_for_file "$SYNC/p1-held" || fail 'case a: p1 did not take the lock'
  else
    command sleep 0 & ghost=$!; wait "$ghost" || :
    mkdir "$SCHED_LOCK"; printf '%s\n' "$ghost" > "$SCHED_LOCK/pid"
    export GHOST=$ghost
  fi
  NAME=p3 bash "$holder" & local p3=$!
  bash "$waiter" & local w=$!
  wait "$w" || fail "case $mode: the waiter script failed"
  [[ -e "$SYNC/hook-fired" ]] || fail "case $mode: the rival never ran, the replay checked nothing"
  [[ -e "$SYNC/p3-held" ]] || fail "case $mode: p3 did not take the lock"
  local rc holder_pid
  rc="$(cat "$SYNC/waiter-rc")"
  holder_pid="$(cat "$SCHED_LOCK/pid" 2>/dev/null || true)"
  : > "$SYNC/done"; wait || :
  [[ "$rc" != 0 ]] || fail "case $mode: the waiter also took the lock while p3 held it (two holders)"
  [[ "$holder_pid" == "$p3" ]] || fail "case $mode: the lock no longer names p3 (pid file: '$holder_pid', p3: $p3)"
}
wait_for_file() { local _; for _ in $(seq 200); do [[ -e "$1" ]] && return 0; command sleep 0.05; done; return 1; }

reused_case() {
  local pid
  export SYNC="$fixture/sync-c" COMMON="$common" SCHED_DIR="$script_dir" AGENT_HOME="$fixture" STAMP=test
  export SCHED_LOCK="$fixture/c.lock" LOG="$fixture/c.log"
  mkdir -p "$SYNC"
  command sleep 30 & pid=$!
  mkdir "$SCHED_LOCK"; printf '%s\n' "$pid" > "$SCHED_LOCK/pid"; printf '1\n' > "$SCHED_LOCK/start"
  bash -c 'source "$COMMON"; acquire_scheduler_lock && printf "%s\n" "$BASHPID" > "$SYNC/c-owner"' || fail 'case c: a lock held by a reused pid was not reclaimed'
  command kill "$pid" 2>/dev/null || :
  [[ -s "$SYNC/c-owner" && "$(cat "$SYNC/c-owner")" != "$pid" ]] || fail 'case c: the reused pid still owns the lock'
  grep -q "reclaimed from pid $pid, its start time does not match" "$LOG" || fail 'case c: the reuse reclaim was not logged'
}

status=0
(run_case a) || status=1
(run_case b) || status=1
(reused_case) || status=1
[[ "$status" == 0 ]] || exit 1
echo 'locks-views-reclaim-race.test.sh: all assertions passed'
