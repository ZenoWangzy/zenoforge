#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
TLA_HOME="${TLA_HOME:-${test_host_home:-$HOME}/.local/opt/tla}"
[[ -x "$TLA_HOME/jre/bin/java" && -r "$TLA_HOME/tla2tools.jar" ]] || { echo 'BLOCKED: TLC not found; see README.md' >&2; exit 2; }
EXPECTED_TLC='FlushQueue:flush-queue:PASS
FlushQueue:flush-no-flush-first:FAIL:OneStagePerBatch
FlushQueue:flush-commit-then-fail:FAIL:FlushOnce
WaitCycle:wait-cycle:PASS
WaitCycle:wait-no-handoff:FAIL:EveryCycleBroken
WaitCycle:wait-no-pair-break:FAIL:EveryCycleBroken
RetryBound:retry-bound:PASS
RetryBound:retry-no-recut-check:FAIL:RecutBounded
RetryBound:retry-no-fix-check:FAIL:SelfFixBounded
RetryBound:retry-no-repair-cap:FAIL:RepairBounded
HoldRule:hold-rule-allowlisted:PASS
HoldRule:hold-rule-stop-loss:PASS
HoldRule:hold-no-final-release:FAIL:RuleReleasesHold
HoldRule:hold-no-release-record:FAIL:ReleaseRecorded
ParkExit:park-dep-dead:FAIL:ParkedHasExit
ParkExit:park-dep-dead-escalate:PASS'
rc=0
RUN="$(mktemp -d)"
trap 'rm -rf "$RUN"' EXIT
cp "$HERE"/*.cfg "$HERE"/*.tla "$RUN/"
while IFS=: read -r module cfg want inv; do
  out="$("$TLA_HOME/jre/bin/java" -cp "$TLA_HOME/tla2tools.jar" tlc2.TLC -deadlock -workers 1 -config "$RUN/$cfg.cfg" -metadir "$RUN/$cfg-meta" "$RUN/$module.tla" 2>&1)" || :
  if grep -q 'No error has been found' <<< "$out"; then got=PASS
  elif [[ -n "$inv" ]] && grep -q "Invariant $inv is violated" <<< "$out"; then got=FAIL
  else got=ERROR; fi
  states="$(sed -n 's/^[0-9]* states generated, \([0-9]*\) distinct states found.*/\1/p' <<< "$out" | tail -1)"
  note=""; [[ "$cfg" != park-dep-dead ]] || note="; the design before #3483"
  echo "TLC $cfg: $got (expected $want${inv:+, $inv}; ${states:-?} distinct states$note)"
  [[ "$got" != ERROR ]] || printf '%s\n' "$out" >&2
  [[ "$got" == "$want" ]] || rc=1
  if [[ "$got" == FAIL && -n "${VERIFY_TRACE:-}" ]]; then sed -n '/Invariant .* is violated/,$p' <<< "$out"; fi
done <<< "$EXPECTED_TLC"
full="$("$HERE/replay.test.sh" 2>&1)" || :
got="$(sed -n 's/^RESULT //p' <<< "$full")"
if [[ "$got" == "$(cat "$HERE/expected-replay.txt")" ]]; then
  echo 'REPLAY real queue, hold, recut and retry code: as expected'
else
  echo 'REPLAY real queue, hold, recut and retry code: CHANGED'
  grep -v '^RESULT ' <<< "$full" || :
  diff "$HERE/expected-replay.txt" <(echo "$got") || :
  rc=1
fi
exit "$rc"
