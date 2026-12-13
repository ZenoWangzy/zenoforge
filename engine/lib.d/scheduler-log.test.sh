#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/scheduler-log.sh"
fail() { echo "not ok - $*" >&2; exit 1; }
log="$test_env_root/scheduler.log"
captured() { echo captured-output; scheduler_log_append "$log" nested-say; }
export -f scheduler_log_lock scheduler_log_unlock scheduler_log_append scheduler_log_tee scheduler_log_capture captured
export log
rc=0; timeout -k 2 20 bash -c 'scheduler_log_capture "$log" captured' || rc=$?
[[ "$rc" == 0 ]] || fail "scheduler_log_capture of a command that says did not finish (rc=$rc)"
grep -qx nested-say "$log" && grep -qx captured-output "$log" || fail "captured lines missing: $(cat "$log")"
echo 'ok - a captured command can say while its output is logged'
printf 'a\nb' | scheduler_log_tee "$log" > "$test_env_root/tee.out"
[[ "$(cat "$test_env_root/tee.out")" == $'a\nb' ]] && [[ "$(tail -n 2 "$log")" == $'a\nb' ]] || fail 'scheduler_log_tee lost a line on stdout or in the log'
echo 'ok - scheduler_log_tee passes every line to stdout and the log'
exec {held}>>"$log.lock"; flock -x "$held"
rc=0; ( SCHEDULER_LOG_LOCK_WAIT_SECONDS=1 scheduler_log_append "$log" blocked ) 2> "$test_env_root/wait.err" || rc=$?
flock -u "$held"; exec {held}>&-
[[ "$rc" != 0 ]] && grep -q 'scheduler log lock wait' "$test_env_root/wait.err" || fail "a held log lock did not end the wait with a message (rc=$rc)"
! grep -qx blocked "$log" || fail 'a line was written without the log lock'
echo 'ok - a held log lock ends the wait after SCHEDULER_LOG_LOCK_WAIT_SECONDS'
