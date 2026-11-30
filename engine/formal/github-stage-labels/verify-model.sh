#!/usr/bin/env bash
set -euo pipefail
ENGINE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
source "$ENGINE_DIR/test-env.sh"
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
TLA_HOME="${TLA_HOME:-${test_host_home:-$HOME}/.local/opt/tla}"
[[ -x "$TLA_HOME/jre/bin/java" && -r "$TLA_HOME/tla2tools.jar" ]] || { echo 'BLOCKED: TLC not found; see README.md' >&2; exit 2; }
RUN="$(mktemp -d "$test_env_root/github-stage-labels-XXXXXX")"
cp "$HERE"/*.cfg "$HERE"/*.tla "$RUN/"
for pair in 'serialized:PASS:' 'stale-read:FAIL:NoStaleWrite' 'deployed-close:FAIL:OneStageLabel'; do
  cfg="${pair%%:*}"
  rest="${pair#*:}"
  want="${rest%%:*}"
  invariant="${rest#*:}"
  out="$("$TLA_HOME/jre/bin/java" -cp "$TLA_HOME/tla2tools.jar" tlc2.TLC -deadlock -workers 1 -config "$RUN/$cfg.cfg" -metadir "$RUN/$cfg-meta" "$RUN/GitHubStageLabels.tla" 2>&1)" || :
  if grep -q 'No error has been found' <<< "$out"; then
    got=PASS
  elif [[ -n "$invariant" ]] && grep -Fq "Invariant $invariant is violated" <<< "$out"; then
    got=FAIL
  else
    got=ERROR
  fi
  printf 'TLC %s: %s (expected %s)\n' "$cfg" "$got" "$want"
  [[ "$got" == "$want" ]] || { printf '%s\n' "$out" >&2; exit 1; }
done
replay="$(bash "$HERE/replay.test.sh" 2>&1)" || { printf '%s\n' "$replay"; exit 1; }
expected_replay='RESULT transition-table: MATCHED
RESULT unit-loop-writer: SHARED
RESULT stale-unit-target: REFUSED
RESULT deployed-close-labels: concluded,released'
[[ "$replay" == "$expected_replay" ]] || { printf '%s\n' "$replay" >&2; diff <(printf '%s\n' "$expected_replay") <(printf '%s\n' "$replay"); exit 1; }
echo 'REPLAY GitHub stage labels: as expected'
