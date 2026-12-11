#!/usr/bin/env bash
set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
unset AUTOPILOT_LOOP_UNIT
export BELL_LIVE_EVIDENCE_DISABLE=1 BELL_STALE_CI_DISABLE=1

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
bell="$script_dir/bell.sh"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/bell-scheduler-log-retention.XXXXXX")"
autopi="$tmp/autopi"
bin="$tmp/bin"
fixture_root="$tmp/repo"
limit=160
mkdir -p "$autopi/alerts" "$bin" "$fixture_root/engine/mac-autopilot" "$fixture_root/engine/night"
export MAC_AUTOPILOT_ROOT="$fixture_root" BELL_AUTOPI_DIR="$autopi"
export BELL_SUPERVISOR_DIR="$tmp/supervisor" AGENT_HOME="$tmp/agent-home"
export BELL_SCHEDULER_LOG_MAX_BYTES="$limit"
mkdir -p "$BELL_SUPERVISOR_DIR" "$AGENT_HOME"
trap 'rm -rf "$tmp" "$test_env_root"' EXIT

cat > "$autopi/config.json" <<'JSON'
{"bell":{"enabled":true,"dedup_minutes":30},"incident":{"file_min_severity":"off"}}
JSON
printf 'window.DASH={};\n' > "$autopi/dashboard.data.js"
printf '%s\n' '{"units":[]}' > "$autopi/units.json"
printf '%s\n' '{"workers":[]}' > "$autopi/workers.json"

cat > "$bin/timeout" <<'SH'
#!/usr/bin/env bash
[[ "$1" == --foreground ]] && exit 0
shift
exec "$@"
SH
cat > "$bin/git" <<'SH'
#!/usr/bin/env bash
if [[ "$1" == -C ]]; then shift 2; fi
case "$1" in
  ls-remote) printf 'deadbeefdeadbeefdeadbeefdeadbeefdeadbeef\trefs/heads/main\n' ;;
  remote) printf 'https://github.com/example-maintainer/example-repo.git\n' ;;
  *) exit 2 ;;
esac
SH
cat > "$bin/gh" <<'SH'
#!/usr/bin/env bash
exit 1
SH
export BELL_TEST_REAL_TAIL="$(command -v tail)" BELL_TEST_APPEND_MARKER="$tmp/tail-append.marker"
cat > "$bin/tail" <<'SH'
#!/usr/bin/env bash
"$BELL_TEST_REAL_TAIL" "$@"
status=$?
if [[ "$1" == -c && "${BELL_TEST_APPEND_AFTER_TAIL:-}" == true && ! -e "$BELL_TEST_APPEND_MARKER" ]]; then
  : > "$BELL_TEST_APPEND_MARKER"
fi
exit "$status"
SH
chmod +x "$bin/"*
export PATH="$bin:$PATH"

old_tick="$(python3 - <<'PY'
from datetime import datetime, timezone, timedelta
print((datetime.now(timezone.utc) - timedelta(hours=2)).strftime("%Y-%m-%dT%H:%M:%SZ"))
PY
)"
fresh_tick="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
write_scheduler_fixture() {
  local runtime="$1"
  python3 - "$runtime/scheduler.log" "$old_tick" "$fresh_tick" <<'PY'
import sys

path, old_tick, fresh_tick = sys.argv[1:]
with open(path, "w") as log:
    for i in range(250):
        log.write(f"[{old_tick}] scheduler fixture row={i:03d} padding={'x' * 80}\n")
    log.write(f"[{old_tick}] BUDGET-STOP fixture-unconsumed-alert\n")
    log.write(f"[{fresh_tick}] tick done units=0 live=0 secs=1\n")
PY
  jq -n '{monitor_initialized:true,scheduler_lines:250,alert_mtimes:{},merge_events:{},signatures:{},pending:[]}' > "$runtime/bell-state.json"
}
write_scheduler_fixture "$autopi"

run_bell() {
  bash "$bell"
}
assert_retained_log() {
  local size
  size="$(wc -c < "$autopi/scheduler.log" | awk '{print $1}')"
  (( size <= limit )) || { echo 'bell-scheduler-log-retention.test.sh: retained scheduler log exceeds limit' >&2; exit 1; }
  python3 - "$autopi/scheduler.log" <<'PY'
import sys

rows = open(sys.argv[1], "rb").readlines()
assert rows and all(row.startswith(b"[") and row.endswith(b"\n") for row in rows)
assert any(b"BUDGET-STOP fixture-unconsumed-alert" in row for row in rows)
assert any(b"tick done units=0 live=0 secs=1" in row for row in rows)
PY
}

run_bell
assert_retained_log
jq -e '
  [.pending[] | select(.raw_signature == "scheduler:BUDGET-STOP fixture-unconsumed-alert")] as $events
  | ($events | length) == 1
  and (.signatures[$events[0].signature].count == 1)
' "$autopi/bell-state.json" >/dev/null || { jq -c '{scheduler_lines, pending: [.pending[] | .raw_signature], signatures: [.signatures[] | .count]}' "$autopi/bell-state.json" >&2; echo 'bell-scheduler-log-retention.test.sh: unconsumed alert was not recorded once' >&2; exit 1; }
! grep -Fq 'scheduler tick stale' "$autopi/BELL-QUEUE.md" 2>/dev/null || { echo 'bell-scheduler-log-retention.test.sh: retained latest tick was not used for freshness' >&2; exit 1; }

run_bell
assert_retained_log
jq -e '
  [.pending[] | select(.raw_signature == "scheduler:BUDGET-STOP fixture-unconsumed-alert")] as $events
  | ($events | length) == 1
  and (.signatures[$events[0].signature].count == 1)
' "$autopi/bell-state.json" >/dev/null || { echo 'bell-scheduler-log-retention.test.sh: alert was repeated on the second pass' >&2; exit 1; }
! grep -Fq 'scheduler tick stale' "$autopi/BELL-QUEUE.md" 2>/dev/null || { echo 'bell-scheduler-log-retention.test.sh: recent tick was not fresh on the second pass' >&2; exit 1; }

race_autopi="$tmp/race-autopi"
mkdir -p "$race_autopi/alerts"
cp "$autopi/config.json" "$race_autopi/config.json"
printf 'window.DASH={};\n' > "$race_autopi/dashboard.data.js"
printf '%s\n' '{"units":[]}' > "$race_autopi/units.json"
printf '%s\n' '{"workers":[]}' > "$race_autopi/workers.json"
write_scheduler_fixture "$race_autopi"
(
  while [[ ! -e "$BELL_TEST_APPEND_MARKER" ]]; do sleep 0.01; done
  exec 9>>"$race_autopi/scheduler.log.lock"
  flock -x 9
  printf '[%s] BUDGET-STOP fixture-appended-during-retention\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" >> "$race_autopi/scheduler.log"
  flock -u 9
) &
writer_pid=$!
BELL_AUTOPI_DIR="$race_autopi" BELL_TEST_APPEND_AFTER_TAIL=true run_bell
wait "$writer_pid"
BELL_AUTOPI_DIR="$race_autopi" run_bell
size="$(wc -c < "$race_autopi/scheduler.log" | awk '{print $1}')"
(( size <= limit )) || { echo 'bell-scheduler-log-retention.test.sh: raced scheduler log was not retained on the next pass' >&2; exit 1; }
jq -e '
  [.pending[] | select(.raw_signature == "scheduler:BUDGET-STOP fixture-appended-during-retention")] as $events
  | ($events | length) == 1
  and (.signatures[$events[0].signature].count == 1)
' \
  "$race_autopi/bell-state.json" >/dev/null || { echo 'bell-scheduler-log-retention.test.sh: concurrent append was repeated' >&2; exit 1; }

recovery_autopi="$tmp/recovery-autopi"
mkdir -p "$recovery_autopi"
printf '[%s] consumed row\n[%s] retained row\n' "$fresh_tick" "$fresh_tick" > "$recovery_autopi/scheduler.log"
jq -n '{monitor_initialized:true,scheduler_lines:250}' > "$recovery_autopi/bell-state.json"
A="$recovery_autopi" LOG="$recovery_autopi/scheduler.log"
source "$script_dir/scheduler.d/cleanup.sh"
scheduler_log_has_unread_rows || { echo 'bell-scheduler-log-retention.test.sh: stale cursor did not defer scheduler rotation' >&2; exit 1; }

echo 'bell-scheduler-log-retention.test.sh: PASS'
