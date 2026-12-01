#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"
ENGINE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)"
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
[[ -r "$HERE/GitHubStageLabels.tla" ]] || { echo 'model source missing' >&2; exit 1; }
TLA_HOME="${TLA_HOME:-${test_host_home:-$HOME}/.local/opt/tla}"
if [[ ! -x "$TLA_HOME/jre/bin/java" || ! -r "$TLA_HOME/tla2tools.jar" ]]; then
  if [[ "${CI:-}" != true ]]; then
    echo 'BLOCKED: TLC not found; see README.md'
    exit 0
  fi
  TLA_HOME="$test_env_root/tla"
  mkdir -p "$TLA_HOME/jre/bin"
  ln -s "$(command -v java)" "$TLA_HOME/jre/bin/java"
  curl -fsSL --retry 3 https://github.com/tlaplus/tlaplus/releases/download/v1.7.4/tla2tools.jar -o "$TLA_HOME/tla2tools.jar"
  echo '936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88  '"$TLA_HOME/tla2tools.jar" | sha256sum -c -
fi
export TLA_HOME
full="$(bash "$HERE/verify-model.sh" 2>&1)" || { printf '%s\n' "$full"; exit 1; }
expected='TLC serialized: PASS (expected PASS)
TLC stale-read: FAIL (expected FAIL)
TLC deployed-close: FAIL (expected FAIL)
REPLAY GitHub stage labels: as expected'
[[ "$full" == "$expected" ]] || { printf '%s\n' "$full" >&2; diff <(printf '%s\n' "$expected") <(printf '%s\n' "$full"); exit 1; }
printf '%s\n' "$full"
