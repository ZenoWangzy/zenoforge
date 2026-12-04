#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
LOG_DIR="$AGENT_HOME/logs"
export LOG_DIR ZF_MAIN_RED_LOG_MAX_BYTES=128
source "$script_dir/lib.d/main-red.sh"

fail() { printf 'main-red-log-retention.test.sh: %s\n' "$*" >&2; exit 1; }
log="$LOG_DIR/main-red.log"

main_red_log 'row-001-old'
main_red_log 'row-002-old'
main_red_log 'row-003-prior'
main_red_log 'row-004-after-rotation'
main_red_log 'row-005-current'

[[ -f "$log.1" ]] || fail 'rotation did not create main-red.log.1'
grep -Fq 'row-001-old' "$log.1" || fail 'the older retained diagnostic is missing from main-red.log.1'
grep -Fq 'row-003-prior' "$log.1" || fail 'the newest pre-rotation diagnostic is missing from main-red.log.1'
grep -Fq 'row-004-after-rotation' "$log" || fail 'the diagnostic after rotation was not appended to main-red.log'
grep -Fq 'row-005-current' "$log" || fail 'the newest diagnostic is not readable from main-red.log'
! grep -Fq 'row-004-after-rotation' "$log.1" || fail 'the current log row was duplicated into main-red.log.1'

for file in "$log" "$log.1"; do
  size_bytes="$(wc -c < "$file")"
  (( size_bytes <= ZF_MAIN_RED_LOG_MAX_BYTES )) || fail "$file exceeds the configured size bound ($size_bytes bytes)"
  while IFS= read -r row; do
    [[ "$row" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\ .+ ]] || fail "$file contains an incomplete timestamped row"
  done < "$file"
done

: > "$log"
mkdir -p "$test_env_root/runtime"
printf '{}\n' > "$test_env_root/runtime/config.json"
python3 - "$script_dir/mac-autopilot" "$script_dir/state/mechanism-registry.json" "$AGENT_HOME" "$test_env_root/runtime" <<'PY'
import datetime
import json
import sys

sys.path.insert(0, sys.argv[1])
import node_health

registry = json.load(open(sys.argv[2], encoding="utf-8"))["mechanisms"]
mechanism = next(row for row in registry if row["id"] == "factory-f1-main-red-bisect")
assert any(event["base"] == "agent_home" and event["file"] == "logs/main-red.log" for event in mechanism["events"]), mechanism
now = node_health.ts(datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))
rows, _ = node_health.mechanism_heartbeat([mechanism], sys.argv[4], sys.argv[3], now)
assert rows[0]["last_event_at"] is not None, "the mechanism registry did not find the retained event in main-red.log.1"
PY

printf 'ok - bounded main-red rotation keeps whole rows, current evidence, and registry visibility\n'
