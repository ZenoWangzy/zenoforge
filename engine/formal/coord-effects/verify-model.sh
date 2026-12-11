#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
TLA_HOME="${TLA_HOME:-${test_host_home:-$HOME}/.local/opt/tla}"
[[ -x "$TLA_HOME/jre/bin/java" && -r "$TLA_HOME/tla2tools.jar" ]] || { echo 'BLOCKED: TLC not found; see README.md' >&2; exit 2; }
EXPECTED_TLC='real-comment:PASS real-mail:PASS real-idem:PASS real-crash:PASS real-safe:PASS before-comment:Resolved before-cleared:Resolved before-idem:Resolved mut-prune-once:OnceAtMostOnce mut-no-exit-gate:OnceAtMostOnce mut-rerun:OnceAtMostOnce mut-phantom:DoneImpliesWorld mut-foreign:NoForeignWrite mut-order:OrderOK mut-clearany:ClearedOnlyOnce mut-type:TypeOK'
rc=0
RUN="$(mktemp -d)"
trap 'rm -rf "$RUN"' EXIT
cp "$HERE"/*.cfg "$HERE"/*.tla "$RUN/"
for pair in $EXPECTED_TLC; do
  cfg="${pair%%:*}"
  want="${pair##*:}"
  out="$("$TLA_HOME/jre/bin/java" -cp "$TLA_HOME/tla2tools.jar" tlc2.TLC -deadlock -workers 1 -config "$RUN/$cfg.cfg" -metadir "$RUN/$cfg-meta" "$RUN/EffectIntents.tla" 2>&1)" || :
  states="$(grep -oE '[0-9]+ distinct states found' <<< "$out" | tail -1 | cut -d' ' -f1)"
  if grep -q 'No error has been found' <<< "$out"; then got=PASS
  elif [[ "$(grep -oE 'Invariant [A-Za-z]+ is violated' <<< "$out" | head -1)" =~ ^Invariant\ ([A-Za-z]+)\ is\ violated$ ]]; then got="${BASH_REMATCH[1]}"
  elif grep -qE 'Temporal propert(y [A-Za-z]+ was|ies were) violated' <<< "$out"; then got=Resolved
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
exit "$rc"
