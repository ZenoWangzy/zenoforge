#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
TLA_HOME="${TLA_HOME:-${test_host_home:-$HOME}/.local/opt/tla}"
[[ -x "$TLA_HOME/jre/bin/java" && -r "$TLA_HOME/tla2tools.jar" ]] || { echo 'BLOCKED: TLC not found; see README.md' >&2; exit 2; }
EXPECTED_TLC='fixed:PASS code-today:OneLiveOwner renew-revives:ExpiredStaysDead expiry-keeps-worker:OneLiveOwner no-rollback:BatchRollsBackWhole no-release-on-exit:ClaimedUnitReachesWorkerOrRelease no-expiry:OrphanClaimBounded launch-crash:OneLiveOwner'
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
rc=0
RUN="$(mktemp -d)"
trap 'rm -rf "$RUN"' EXIT
cp "$HERE"/*.cfg "$HERE"/*.tla "$RUN/"
for pair in $EXPECTED_TLC; do
  cfg="${pair%%:*}"
  want="${pair##*:}"
  out="$("$TLA_HOME/jre/bin/java" -cp "$TLA_HOME/tla2tools.jar" tlc2.TLC -deadlock -workers 1 -config "$RUN/$cfg.cfg" -metadir "$RUN/$cfg-meta" "$RUN/DispatchLease.tla" 2>&1)" || :
  states="$(grep -oE '[0-9]+ distinct states found' <<< "$out" | tail -1 | cut -d' ' -f1)"
  if grep -q 'No error has been found' <<< "$out"; then got=PASS
  elif [[ "$(grep -oE 'Invariant [A-Za-z]+ is violated' <<< "$out" | head -1)" =~ ^Invariant\ ([A-Za-z]+)\ is\ violated$ ]]; then got="${BASH_REMATCH[1]}"
  else got=ERROR; fi
  if [[ "$got" == PASS ]]; then echo "TLC $cfg: PASS (expected $want; $states distinct states)"
  else echo "TLC $cfg: Invariant $got is violated (expected $want)"; fi
  [[ "$got" != ERROR ]] || printf '%s\n' "$out" >&2
  [[ "$got" == "$want" ]] || rc=1
  if [[ "$got" != PASS && "$got" != ERROR && -n "${VERIFY_TRACE:-}" ]]; then
    trace="$(sed -n '/Invariant .* is violated/,$p' <<< "$out" | grep -E '^State [0-9]+:' | sed 's/ line.*//')"
    [[ -z "$trace" ]] || printf '%s\n' "$trace"
  fi
done
full="$("$HERE/replay.sh" 2>&1)" || :
got="$(sed -n 's/^RESULT //p' <<< "$full")"
if [[ "$got" == "$EXPECTED_REPLAY" ]]; then
  echo 'REPLAY real claim and lease code: as expected'
else
  echo 'REPLAY real claim and lease code: CHANGED'
  grep -v '^RESULT ' <<< "$full" || :
  diff <(echo "$EXPECTED_REPLAY") <(echo "$got")
  rc=1
fi
exit "$rc"
