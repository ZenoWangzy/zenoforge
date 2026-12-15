#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../engine" && pwd -P)/test-env.sh"
repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
tmp="$TMPDIR/zf-auto-pin-unit"
mkdir -p -- "$tmp"
trap 'rm -rf -- "$test_env_root"' EXIT
fail() { printf 'zf-auto-pin-unit.test.sh: %s\n' "$*" >&2; exit 1; }

unit="$repo/tools/zf-auto-pin.service"
unit_section=$(awk '/^\[Unit\]$/ { section = 1; next } /^\[/ { section = 0 } section { print }' "$unit")
grep -Fqx 'StartLimitIntervalSec=5min' <<< "$unit_section" || fail 'unit start limit interval must be five minutes'
grep -Fqx 'StartLimitBurst=5' <<< "$unit_section" || fail 'unit start burst must be five starts'

service_section=$(awk '/^\[Service\]$/ { section = 1; next } /^\[/ { section = 0 } section { print }' "$unit")
grep -Fqx 'ExecStopPost=-/usr/bin/bash %h/.zenoforge/bin/zf-auto-pin --systemd-failure-alert' <<< "$service_section" \
  || fail 'unit must run the auto-pin failure alert hook after each service invocation'

alerts="$tmp/alerts"
SERVICE_RESULT=exit-code EXIT_CODE=exited EXIT_STATUS=17 ZF_ALERTS_FILE="$alerts" AGENT_HOME="$tmp/agent" \
  bash "$repo/tools/auto-pin.sh" --systemd-failure-alert
grep -Fq 'ZF-AUTO-PIN-FAILED unit=zf-auto-pin.service result=exit-code exit_code=exited exit_status=17' "$alerts" \
  || fail 'failure alert must name the unit and last exit status'
alert_count=$(wc -l < "$alerts")
SERVICE_RESULT=success EXIT_CODE=exited EXIT_STATUS=0 ZF_ALERTS_FILE="$alerts" AGENT_HOME="$tmp/agent" \
  bash "$repo/tools/auto-pin.sh" --systemd-failure-alert
[[ $(wc -l < "$alerts") == "$alert_count" ]] || fail 'successful service stop must not emit a failure alert'

printf 'zf-auto-pin-unit.test.sh: PASS\n'
