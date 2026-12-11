#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
TLA_HOME="${TLA_HOME:-${test_host_home:-$HOME}/.local/opt/tla}"
[[ -x "$TLA_HOME/jre/bin/java" && -r "$TLA_HOME/tla2tools.jar" ]] || { echo 'BLOCKED: TLC not found; see README.md' >&2; exit 2; }
EXPECTED_TLC='ReleasePin:real:PASS ReleasePin:real-samehost:PASS ReleasePin:no-lock:FAIL:OneWriterPerHost ReleasePin:no-lease:FAIL:NoLostUpdate ReleasePin:wrong-target:FAIL:RollbackRestoresPrior ReleasePin:no-readback:FAIL:UnknownOutcomeSettles ReleasePin:stale-rollback:FAIL:RollbackIsLive ReleasePin:live-guard:PASS PinPersist:pin-real:PASS PinPersist:no-check-guard:FAIL:PinnedPassedChecks'
EXPECTED_REPLAY="rollback-restores-prior: RESTORED
concurrent-promote-rollback: LOST rc=1 events=+1
ack-lost: SETTLED
outcome-unknown: EXIT3-LANDED
stale-rollback: ACCEPTED live=initial newer-promotion-dropped
pin-preflight-fail: REFUSED pin=unchanged
pin-check-fail: REFUSED pin=unchanged
pin-unpublished: REFUSED pin=unchanged
pin-pass: PINNED"
rc=0
RUN="$(mktemp -d)"
trap 'rm -rf "$RUN"' EXIT
cp "$HERE"/*.cfg "$HERE"/*.tla "$RUN/"
for entry in $EXPECTED_TLC; do
  IFS=: read -r module cfg want invariant <<< "$entry"
  set +e
  out="$("$TLA_HOME/jre/bin/java" -cp "$TLA_HOME/tla2tools.jar" tlc2.TLC -deadlock -workers 1 -config "$RUN/$cfg.cfg" -metadir "$RUN/$cfg-meta" "$RUN/$module.tla" 2>&1)"
  set -e
  if grep -q 'No error has been found' <<< "$out"; then got=PASS
  elif [[ -n "$invariant" ]] && grep -q "Invariant $invariant is violated" <<< "$out"; then got=FAIL
  else got=ERROR; fi
  states="$(sed -n 's/^[0-9]* states generated, \([0-9]*\) distinct states found.*/\1/p' <<< "$out" | tail -n 1)"
  note=''
  [[ "$cfg" != stale-rollback ]] || note='; open finding F1'
  echo "TLC $cfg: $got (expected $want$note) distinct=${states:-0}"
  [[ "$got" != ERROR ]] || printf '%s\n' "$out" >&2
  [[ "$got" == "$want" ]] || rc=1
  if [[ "$got" == FAIL && -n "${VERIFY_TRACE:-}" ]]; then
    grep -E '^State [0-9]+:' <<< "$out" | sed 's/ line.*//'
  fi
done
set +e
full="$(bash "$HERE/replay.test.sh" 2>&1)"
replay_rc=$?
set -e
got="$(sed -n 's/^RESULT //p' <<< "$full")"
if (( replay_rc == 0 )) && [[ "$got" == "$EXPECTED_REPLAY" ]]; then
  echo 'REPLAY real release channel and pin-vecta: as expected'
else
  echo 'REPLAY real release channel and pin-vecta: CHANGED'
  grep -v '^RESULT ' <<< "$full" || true
  diff <(echo "$EXPECTED_REPLAY") <(echo "$got") || true
  rc=1
fi
exit "$rc"
