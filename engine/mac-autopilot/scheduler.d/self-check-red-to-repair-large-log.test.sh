#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
fixture="$test_env_root/self-check-red-to-repair-large-log"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor" MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
mkdir -p "$MAC_AUTOPILOT_ROOT" "$MAC_AUTOPILOT_RUNTIME_DIR/alerts"
cp "$script_dir/config.template.json" "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '%s\n' '{"units":[{"id":"issue-3781","stage":"review-pending","self_check_status":"red","history":[]}]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$script_dir/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

fail() { printf 'self-check-red-to-repair-large-log.test.sh: %s\n' "$*" >&2; exit 1; }
field() { jqf -r --arg id "$1" ".units[] | select(.id==\$id) | $2" "$UNITS"; }

red_log="$fixture/red-self-check.log"
printf '%s\n' 'log-start-marker' > "$red_log"
head -c 190000 /dev/zero | tr '\0' x >> "$red_log"
printf '%s\n' 'log-end-marker' >> "$red_log"
log_bytes="$(wc -c < "$red_log" | tr -d '[:space:]')"
(( log_bytes > 131072 )) || fail "fixture log is too small: $log_bytes bytes"

rc=0
self_check_red_to_repair issue-3781 "$red_log" || rc=$?
[[ "$(field issue-3781 '.stage')" == repair-pending ]] || fail "large red log stayed in $(field issue-3781 '.stage') (rc=$rc)"
hint="$(field issue-3781 '.repair_hint')"
hint_bytes="$(LC_ALL=C printf '%s' "$hint" | wc -c | tr -d '[:space:]')"
(( hint_bytes <= 40960 )) || fail "repair hint is too large: $hint_bytes bytes"
grep -Fqx "Output truncated to the last 32768 bytes; original file: $red_log" <<<"$hint" \
  || fail 'repair hint does not explain the truncation and name the original log path on one line'
[[ "$hint" == *log-end-marker* ]] || fail 'repair hint omitted the end of the self-check log'
[[ "$hint" != *log-start-marker* ]] || fail 'repair hint retained the start of the self-check log'

failure_payload='expected jq failure'
jq() { return 9; }
js_failure_probe() { js "$failure_payload"; }
js_rc=0
js_failure_probe >/dev/null || js_rc=$?
[[ "$js_rc" == 9 ]] || fail "js returned rc=$js_rc after jq failed, want 9"
failure_bytes="$(LC_ALL=C printf '%s' "$failure_payload" | wc -c | tr -d '[:space:]')"
grep -F "js error stage=js_failure_probe bytes=$failure_bytes rc=9" "$LOG" >/dev/null \
  || fail 'js jq failure did not log the caller stage, byte count, and return code'

printf '%s\n' 'ok - large self-check red logs route to repair with bounded hints and jq failures are logged'
