#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
EXPECTED_REPLAY="one-owner-held: HELD
expired-takeover: TAKEN
late-owner-renew: REFUSED
renew-expired: REFUSED
renew-expired-claim: FREED
systemd-expiry-stops-unit: STOPPED
scheduler-expiry-stops-worker: STOPPED
launch-failure-drop: RELEASED
keep-lost-claim: UNIT-STOPPED
keep-owned: CLAIM-KEPT
late-launch-keep: UNIT-STOPPED
batch-held-member: DROPPED-AND-CLAIMED
batch-unknown-member: ROLLED-BACK
batch-keep-dropped-member: UNIT-CONTINUES
batch-dropped-member-owner: OTHER-OWNER
prelaunch-reconcile-release: RELEASED
batch-keep-after-release: UNIT-CONTINUES"
full="$("$HERE/replay.sh" 2>&1)" || { echo "$full"; exit 1; }
got="$(sed -n 's/^RESULT //p' <<< "$full")"
if [[ "$got" != "$EXPECTED_REPLAY" ]]; then
  echo 'REPLAY real claim and lease code: CHANGED' >&2
  grep -v '^RESULT ' <<< "$full" >&2 || :
  diff <(echo "$EXPECTED_REPLAY") <(echo "$got")
  exit 1
fi
echo 'REPLAY real claim and lease code: as expected'
