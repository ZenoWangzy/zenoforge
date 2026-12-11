#!/usr/bin/env bash
# One command: TLC on the quota-hold model + replay on the real quota and spend code. Exit 0 = everything matches the
# expectations below. Exit 1 = a result changed (read it with SKILL.md). Exit 2 = TLC/Java missing (blocked, see README.md).
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
TLA_HOME="${TLA_HOME:-${test_host_home:-$HOME}/.local/opt/tla}"  # test-env.sh moves HOME
[[ -x "$TLA_HOME/jre/bin/java" && -r "$TLA_HOME/tla2tools.jar" ]] || { echo "BLOCKED: TLC not found in $TLA_HOME (install steps: $HERE/README.md)" >&2; exit 2; }
# cfg:expected. PASS, or the exact invariant TLC must report as violated. adopt-gap, adopt-latch-gap and spend-window are the open findings F1 (#3476), F3 (#3486) and F2 (#3477):
# when the code is fixed they flip to PASS, change them here.
EXPECTED_TLC="fixed:PASS adopt-gap:NoStartDuringHold adopt-latch-gap:NoStartDuringHold spend-window:SpendAtMostOnce no-reserve-check:NoDispatchDuringHold no-trap-flag:SpendAtMostOnce latch-no-due:HoldHasExit"
# shellcheck source=/dev/null
source "$HERE/expected-replay.sh"
rc=0
RUN="$(mktemp -d)"; trap 'rm -rf "$RUN"' EXIT; cp "$HERE"/*.cfg "$HERE/QuotaHold.tla" "$RUN/"  # TLC writes TTrace files next to the spec
for pair in $EXPECTED_TLC; do
  cfg="${pair%%:*}" want="${pair##*:}"
  out="$("$TLA_HOME/jre/bin/java" -cp "$TLA_HOME/tla2tools.jar" tlc2.TLC -deadlock -workers 1 -config "$RUN/$cfg.cfg" -metadir "$RUN/meta-$cfg" "$RUN/QuotaHold.tla" 2>&1)" || :
  if grep -q 'No error has been found' <<<"$out"; then got=PASS
  elif grep -q 'Invariant [A-Za-z]* is violated' <<<"$out"; then got="$(sed -n 's/.*Invariant \([A-Za-z]*\) is violated.*/\1/p' <<<"$out" | head -n1)"
  else got=ERROR; fi
  states="$(sed -n 's/.* \([0-9,]*\) distinct states found.*/\1/p' <<<"$out" | tail -n1)"
  echo "TLC $cfg: $got (expected $want; distinct states at the end of the run: ${states:-n/a})"
  [[ "$got" != ERROR ]] || printf '%s\n' "$out" >&2
  [[ "$got" == "$want" ]] || rc=1
  if [[ "$got" != PASS && "$got" != ERROR && -n "${VERIFY_TRACE:-}" ]]; then grep -E '^State [0-9]+:' <<<"$out" | sed 's/ line.*//'; fi
done
full="$("$HERE/replay.test.sh" 2>&1)" || :; got="$(sed -n 's/^RESULT //p' <<<"$full")"
if [[ "$got" == "$EXPECTED_REPLAY" ]]; then echo "REPLAY real quota hold and spend code: as expected"; else
  echo "REPLAY real quota hold and spend code: CHANGED"; grep -v '^RESULT ' <<<"$full" || :; diff <(echo "$EXPECTED_REPLAY") <(echo "$got"); rc=1; fi
exit "$rc"
