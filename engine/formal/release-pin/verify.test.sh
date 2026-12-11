#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
EXPECTED_REPLAY="rollback-restores-prior: RESTORED
concurrent-promote-rollback: LOST rc=1 events=+1
ack-lost: SETTLED
outcome-unknown: EXIT3-LANDED
stale-rollback: ACCEPTED live=initial newer-promotion-dropped
pin-preflight-fail: REFUSED pin=unchanged
pin-check-fail: REFUSED pin=unchanged
pin-unpublished: REFUSED pin=unchanged
pin-pass: PINNED"
set +e
full="$(bash "$HERE/replay.test.sh" 2>&1)"
rc=$?
set -e
if (( rc != 0 )); then printf '%s\n' "$full"; exit 1; fi
got="$(sed -n 's/^RESULT //p' <<< "$full")"
if [[ "$got" != "$EXPECTED_REPLAY" ]]; then
  echo 'REPLAY real release channel and pin-vecta: CHANGED' >&2
  grep -v '^RESULT ' <<< "$full" >&2 || true
  diff <(echo "$EXPECTED_REPLAY") <(echo "$got") >&2 || true
  exit 1
fi
echo 'REPLAY real release channel and pin-vecta: as expected'
