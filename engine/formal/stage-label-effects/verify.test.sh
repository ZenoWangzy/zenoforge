#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"
TLA_HOME="${TLA_HOME:-${test_host_home:-$HOME}/.local/opt/tla}"
TLA_JAR_URL=https://github.com/tlaplus/tlaplus/releases/download/v1.7.4/tla2tools.jar
TLA_JAR_SHA=936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88
TLA_JAR_CACHE="${test_host_home:-$HOME}/.cache/zenoforge/tla2tools-v1.7.4.jar"
if [[ "${CI:-}" == true ]] && { [[ ! -x "$TLA_HOME/jre/bin/java" ]] || [[ ! -r "$TLA_HOME/tla2tools.jar" ]]; }; then
  TLA_HOME="$test_env_root/tla"
  mkdir -p "$TLA_HOME/jre/bin" "$(dirname "$TLA_JAR_CACHE")"
  ln -s "$(command -v java)" "$TLA_HOME/jre/bin/java"
  if ! echo "$TLA_JAR_SHA  $TLA_JAR_CACHE" | sha256sum -c --status 2>/dev/null; then
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 5 "$TLA_JAR_URL" -o "$TLA_JAR_CACHE.part" \
      || { echo "TLA tools download failed (network): $TLA_JAR_URL" >&2; exit 1; }
    echo "$TLA_JAR_SHA  $TLA_JAR_CACHE.part" | sha256sum -c --status || { echo "TLA tools checksum mismatch: $TLA_JAR_URL" >&2; exit 1; }
    mv "$TLA_JAR_CACHE.part" "$TLA_JAR_CACHE"
  fi
  cp "$TLA_JAR_CACHE" "$TLA_HOME/tla2tools.jar"
  echo "$TLA_JAR_SHA  $TLA_HOME/tla2tools.jar" | sha256sum -c -
fi
export TLA_HOME
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
set +e
full="$(bash "$HERE/verify-model.sh" 2>&1)"
rc=$?
set -e
if [[ "$rc" == 0 ]]; then
  printf '%s\n' "$full"
  for line in 'TLC effects: PASS (expected PASS)' 'TLC break-write-adds-only: FAIL (expected FAIL)' 'TLC break-no-adopt: FAIL (expected FAIL)' \
    'TLC break-terminal-exit-closed: FAIL (expected FAIL)' 'TLC finding-dual-label-refusal: FAIL (expected FAIL; #3496)' \
    'TLC finding-close-state-first: PASS (expected PASS; #3497)' 'TLC finding-close-race: PASS (expected PASS; #3497)' \
    'TLC finding-requeue-keeps-flag: PASS (expected PASS; #3498)' 'TLC finding-unlabeled-rescue: PASS (expected PASS; #3506)' \
    'TLC fixed: PASS (expected PASS)' 'REPLAY stage label effects: as expected'; do
    grep -Fqx "$line" <<< "$full" || { echo "missing result line: $line" >&2; exit 1; }
  done
elif [[ "$rc" == 2 && "$full" == 'BLOCKED: TLC not found; see README.md' ]]; then
  [[ "${CI:-}" != true ]] || exit 1
  printf '%s\n' "$full"
else
  printf '%s\n' "$full" >&2
  exit 1
fi
