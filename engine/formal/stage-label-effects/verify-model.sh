#!/usr/bin/env bash
set -euo pipefail
ENGINE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
source "$ENGINE_DIR/test-env.sh"
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
TLA_HOME="${TLA_HOME:-${test_host_home:-$HOME}/.local/opt/tla}"
[[ -x "$TLA_HOME/jre/bin/java" && -r "$TLA_HOME/tla2tools.jar" ]] || { echo 'BLOCKED: TLC not found; see README.md' >&2; exit 2; }
RUN="$(mktemp -d "$test_env_root/stage-label-effects-XXXXXX")"
cp "$HERE"/*.cfg "$HERE"/*.tla "$RUN/"
rc=0
for row in effects:PASS:: break-write-adds-only:FAIL:CleanMeansCacheEqualsLabel: break-no-adopt:FAIL:HandEditAdopted: \
  break-terminal-exit-closed:FAIL:ClosedKeepsTerminalRecord: finding-dual-label-refusal:FAIL:NoDualAfterRefusal:3496 \
  finding-close-state-first:FAIL:NoFalseRetriage:3497 finding-close-race:FAIL:NoFalseRetriage:3497 finding-requeue-keeps-flag:FAIL:NoFalseRetriage:3498 \
  finding-unlabeled-rescue:FAIL:ZeroLabelRescuable:3506 fixed:PASS::; do
  IFS=: read -r cfg want invariant issue <<< "$row"
  out="$("$TLA_HOME/jre/bin/java" -cp "$TLA_HOME/tla2tools.jar" tlc2.TLC -deadlock -workers "${TLA_WORKERS:-1}" -config "$RUN/$cfg.cfg" -metadir "$RUN/$cfg-meta" "$RUN/StageLabelEffects.tla" 2>&1)" || : # error-dropped: TLC exits non-zero on an expected violation; the greps below classify $out and an ERROR row prints it on stderr
  if grep -q 'No error has been found' <<< "$out"; then got=PASS
  elif [[ -n "$invariant" ]] && grep -Fq "Invariant $invariant is violated" <<< "$out"; then got=FAIL
  else got=ERROR; fi
  note=""
  [[ -z "$issue" ]] || note="; #$issue"
  printf 'TLC %s: %s (expected %s%s)\n' "$cfg" "$got" "$want" "$note"
  if [[ "$got" == PASS ]]; then
    printf 'STATES %s: %s distinct\n' "$cfg" "$(sed -n 's/.* \([0-9][0-9]*\) distinct states found.*/\1/p' <<< "$out" | tail -1)"
  fi
  [[ "$got" != ERROR ]] || printf '%s\n' "$out" >&2
  [[ "$got" == "$want" ]] || rc=1
  if [[ "$got" == FAIL && -n "${VERIFY_TRACE:-}" ]]; then
    sed -n '/Invariant .* is violated/,$p' <<< "$out"
  fi
done
replay="$(bash "$HERE/replay.test.sh" 2>&1)" || { printf '%s\n' "$replay" >&2; rc=1; }
[[ "$rc" != 0 ]] || echo 'REPLAY stage label effects: as expected'
exit "$rc"
