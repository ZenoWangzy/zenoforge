#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
TLA_HOME="${TLA_HOME:-${test_host_home:-$HOME}/.local/opt/tla}"
[[ -x "$TLA_HOME/jre/bin/java" && -r "$TLA_HOME/tla2tools.jar" ]] || { echo 'BLOCKED: TLC not found; see README.md' >&2; exit 2; }
waiting_replay="$(bash "$HERE/replay-waiting.sh")" || { printf '%s\n' "$waiting_replay" >&2; exit 1; }
printf '%s\n' "$waiting_replay"
EXPECTED_TLC='UnitLifecycle:lifecycle:PASS MergeLane:merge-no-lock:FAIL MergeLane:merge-flock:PASS WaitingStates:waiting-missing-session:PASS WaitingStates:waiting-missing-session-bug:FAIL WaitingStates:waiting-missing-session-record:PASS WaitingStates:waiting-recovered-session:PASS WaitingStates:waiting-size-recut-needs-advisor:PASS WaitingStates:waiting-size-recut-needs-advisor-bug:FAIL WaitingStates:waiting-all:FAIL WaitingStates:waiting-adverse:PASS'
EXPECTED_REPLAY="lane-free: RAN
lane-held-refill: SKIPPED
lane-held-station: SKIPPED
lane-held-tick: RAN-AFTER-RELEASE
pass-call-sites: 1
lane-callers: 3
ledger-duplicate-id: REFUSED
ledger-missing-stage: REFUSED"
rc=0
RUN="$(mktemp -d)"
trap 'rm -rf "$RUN"' EXIT
cp "$HERE"/*.cfg "$HERE"/*.tla "$RUN/"
for pair in $EXPECTED_TLC; do
  module="${pair%%:*}"
  rest="${pair#*:}"
  cfg="${rest%%:*}"
  want="${rest##*:}"
  out="$("$TLA_HOME/jre/bin/java" -cp "$TLA_HOME/tla2tools.jar" tlc2.TLC -deadlock -workers 1 -config "$RUN/$cfg.cfg" -metadir "$RUN/$cfg-meta" "$RUN/$module.tla" 2>&1)" || :
  if grep -q 'No error has been found' <<< "$out"; then got=PASS
  elif [[ "$module" == MergeLane ]] && grep -q 'Invariant OnePass is violated' <<< "$out"; then got=FAIL
  elif [[ "$module" == WaitingStates ]] && grep -q 'Invariant BoundedExit is violated' <<< "$out"; then got=FAIL
  else got=ERROR; fi
  if [[ "$cfg" == waiting-missing-session || "$cfg" == waiting-missing-session-bug ]]; then
    echo "TLC $cfg: $got (expected $want; #2022)"
  elif [[ "$cfg" == waiting-missing-session-record ]]; then
    echo "TLC $cfg: $got (expected $want; #2039)"
  elif [[ "$cfg" == waiting-all ]]; then
    echo "TLC $cfg: $got (expected $want; #2025)"
  elif [[ "$cfg" == waiting-size-recut-needs-advisor || "$cfg" == waiting-size-recut-needs-advisor-bug ]]; then
    echo "TLC $cfg: $got (expected $want; #2075)"
  else
    echo "TLC $cfg: $got (expected $want)"
  fi
  [[ "$got" != ERROR ]] || printf '%s\n' "$out" >&2
  [[ "$got" == "$want" ]] || rc=1
  if [[ "$got" == FAIL && -n "${VERIFY_TRACE:-}" ]]; then
    trace="$(sed -n '/Invariant .* is violated/,$p' <<< "$out")"
    [[ -z "$trace" ]] || printf '%s\n' "$trace"
  fi
done
full="$("$HERE/replay.test.sh" 2>&1)" || :
got="$(sed -n 's/^RESULT //p' <<< "$full")"
if [[ "$got" == "$EXPECTED_REPLAY" ]]; then
  echo 'REPLAY real merge lane and unit ledger: as expected'
else
  echo 'REPLAY real merge lane and unit ledger: CHANGED'
  grep -v '^RESULT ' <<< "$full"
  diff <(echo "$EXPECTED_REPLAY") <(echo "$got")
  rc=1
fi
exit "$rc"
