#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"
TLA_HOME="${TLA_HOME:-${test_host_home:-$HOME}/.local/opt/tla}"
if [[ "${CI:-}" == true ]] && { [[ ! -x "$TLA_HOME/jre/bin/java" ]] || [[ ! -r "$TLA_HOME/tla2tools.jar" ]]; }; then
  TLA_HOME="$test_env_root/tla"
  mkdir -p "$TLA_HOME/jre/bin"
  ln -s "$(command -v java)" "$TLA_HOME/jre/bin/java"
  curl -fsSL --retry 3 https://github.com/tlaplus/tlaplus/releases/download/v1.7.4/tla2tools.jar -o "$TLA_HOME/tla2tools.jar"
  echo "936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88  $TLA_HOME/tla2tools.jar" | sha256sum -c -
fi
export TLA_HOME
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
set +e
full="$(bash "$HERE/verify-model.sh" 2>&1)"
rc=$?
set -e
if [[ "$rc" == 0 ]]; then
  printf '%s\n' "$full"
  [[ "$full" == *'REPLAY missing self-fix session: REPAIRED (#2022)'* ]]
  [[ "$full" == *'TLC waiting-missing-session: PASS (expected PASS; #2022)'* ]]
  [[ "$full" == *'TLC waiting-missing-session-bug: FAIL (expected FAIL; #2022)'* ]]
  [[ "$full" == *'TLC waiting-missing-session-record: PASS (expected PASS; #2039)'* ]]
  [[ "$full" == *'TLC waiting-recovered-session: PASS (expected PASS)'* ]]
  [[ "$full" == *'TLC waiting-size-recut-needs-advisor: PASS (expected PASS; #2075)'* ]]
  [[ "$full" == *'TLC waiting-size-recut-needs-advisor-bug: FAIL (expected FAIL; #2075)'* ]]
  [[ "$full" == *'TLC waiting-adverse: PASS (expected PASS)'* ]]
  [[ "$full" == *'REPLAY waiting reason inventory: MATCHED'* ]]
  [[ "$full" == *'REPLAY present self-fix session: RESUMED'* ]]
  [[ "$full" == *'REPLAY missing self-fix session record: REPAIRED (#2039)'* ]]
elif [[ "$rc" == 2 && "$full" == 'BLOCKED: TLC not found; see README.md' ]]; then
  [[ "${CI:-}" != true ]] || exit 1
  printf '%s\n' "$full"
else
  printf '%s\n' "$full" >&2
  exit 1
fi
