#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd -P)/test-env.sh"
TLA_HOME="${TLA_HOME:-${test_host_home:-$HOME}/.local/opt/tla}"
TLA_JAR_URL=https://github.com/tlaplus/tlaplus/releases/download/v1.7.4/tla2tools.jar
TLA_JAR_SHA="${TLA_TEST_JAR_SHA:-936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88}"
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
  [[ "$full" == *'TLC fixed: PASS (expected PASS; 64816 distinct states)'* ]]
  [[ "$full" == *'TLC code-today: Invariant OneLiveOwner is violated (expected OneLiveOwner)'* ]]
  [[ "$full" == *'TLC renew-revives: Invariant ExpiredStaysDead is violated (expected ExpiredStaysDead)'* ]]
  [[ "$full" == *'TLC expiry-keeps-worker: Invariant OneLiveOwner is violated (expected OneLiveOwner)'* ]]
  [[ "$full" == *'TLC no-rollback: Invariant BatchRollsBackWhole is violated (expected BatchRollsBackWhole)'* ]]
  [[ "$full" == *'TLC no-release-on-exit: Invariant ClaimedUnitReachesWorkerOrRelease is violated (expected ClaimedUnitReachesWorkerOrRelease)'* ]]
  [[ "$full" == *'TLC no-expiry: Invariant OrphanClaimBounded is violated (expected OrphanClaimBounded)'* ]]
  [[ "$full" == *'TLC launch-crash: Invariant OneLiveOwner is violated (expected OneLiveOwner)'* ]]
  [[ "$full" == *'REPLAY real claim and lease code: as expected'* ]]
elif [[ "$rc" == 2 && "$full" == 'BLOCKED: TLC not found; see README.md' ]]; then
  [[ "${CI:-}" != true ]] || exit 1
  printf '%s\n' "$full"
else
  printf '%s\n' "$full" >&2
  exit 1
fi
