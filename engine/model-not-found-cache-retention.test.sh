#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
source "$MODEL_POLICY_TEST_ENGINE/lib.d/model-not-found-cache.bash"

fail() { printf 'model-not-found-cache-retention.test.sh: %s\n' "$*" >&2; exit 1; }

FROZEN_NOW=2000000000
date() {
  [[ "$*" == +%s ]] || fail "unexpected clock query: $*"
  printf '%s\n' "$FROZEN_NOW"
}

export WORKER_SCRATCH_ROOT="$test_env_root/scratch"
cache="$(model_not_found_cache_file)"
mkdir -p "${cache%/*}"

assert_cache() {
  [[ "$(LC_ALL=C sort "$cache")" == "$1" ]] || fail 'cache rows differ from the expected live models and expiries'
}

printf '%s\n' \
  $'model-a\t2000000300' \
  $'model-a\t2000000600' \
  $'model-a\t2000000450' \
  $'model-b\t2000000900' \
  $'expired-model\t1999999999' \
  $'boundary-model\t2000000000' \
  $'invalid/model\t2000000600' \
  $'missing-expiry' \
  $'invalid-expiry\tnever' \
  $'extra-field\t2000000600\textra' \
  $'\t2000000600' > "$cache"
before="$(cat "$cache")"
exec {snapshot_fd}<"$cache"
model_not_found_cache_record model-c || fail 'record failed while compacting the cache'
assert_cache $'model-a\t2000000600\nmodel-b\t2000000900\nmodel-c\t2000086400'
[[ "$(cat <&"$snapshot_fd")" == "$before" ]] || fail 'compaction changed the old cache inode instead of publishing atomically'
exec {snapshot_fd}<&-
model_not_found_cache_has model-c || fail 'the requested model is not a cache hit after compaction'

FROZEN_NOW=2000000100
printf '%s\n' $'expired-again\t2000000099' $'model-c\t2000086300' >> "$cache"
model_not_found_cache_record model-c || fail 'recording a cache hit failed'
assert_cache $'model-a\t2000000600\nmodel-b\t2000000900\nmodel-c\t2000086400'
model_not_found_cache_has model-c || fail 'recording a live model lost its cache hit'

FROZEN_NOW=2000000600
if model_not_found_cache_has model-a; then fail 'the expired model still requests fallback at its expiry boundary'; fi
model_not_found_cache_has model-b || fail 'one model expiry cleared an independent live fallback decision'
model_not_found_cache_record model-a || fail 'recording at the expiry boundary failed'
assert_cache $'model-a\t2000087000\nmodel-b\t2000000900\nmodel-c\t2000086400'
FROZEN_NOW=2000000700
model_not_found_cache_record model-a || fail 'recording the renewed model failed'
assert_cache $'model-a\t2000087000\nmodel-b\t2000000900\nmodel-c\t2000086400'
FROZEN_NOW=2000000900
if model_not_found_cache_has model-b; then fail 'the peer model still requests fallback at its expiry boundary'; fi
model_not_found_cache_has model-a || fail 'the peer expiry cleared the renewed model fallback decision'

FROZEN_NOW=2000000000
export WORKER_SCRATCH_ROOT="$test_env_root/concurrent scratch"
cache="$(model_not_found_cache_file)"
mkdir -p "${cache%/*}" "$WORKER_SCRATCH_ROOT/tmp"
printf '%s\n' $'existing-model\t2000000600' > "$cache"
exec {worker_lock_fd}>"$WORKER_SCRATCH_ROOT/tmp/model-not-found-cache.lock"
command flock -x "$worker_lock_fd"
lock_observation="$test_env_root/lock-observation"
record_done="$test_env_root/record-done"
(
  exec {worker_lock_fd}>&-
  flock() {
    if command flock -n "$@"; then
      printf 'acquired\n' > "$lock_observation"
    else
      printf 'blocked\n' > "$lock_observation"
      command flock "$@"
    fi
  }
  model_not_found_cache_record library-model || exit 1
  printf 'done\n' > "$record_done"
) &
record_pid=$!

wait_for_file() {
  local attempt
  for ((attempt=0; attempt<300; attempt++)); do
    [[ ! -s "$1" ]] || return 0
    sleep 0.01
  done
  fail "$2"
}

wait_for_file "$lock_observation" 'the library did not attempt to acquire a cache lock'
[[ "$(cat "$lock_observation")" == blocked ]] || fail 'the library acquired a different lock while the worker lock was held'
[[ ! -e "$record_done" ]] || fail 'the library record completed before the worker released its lock'
printf '%s\n' $'existing-model\t2000000600' $'worker-model\t2000000900' > "$cache.worker"
mv -- "$cache.worker" "$cache"
command flock -u "$worker_lock_fd"
exec {worker_lock_fd}>&-
wait_for_file "$record_done" 'the library did not complete after the worker released its lock'
wait "$record_pid" || fail 'the library record failed after the worker released its lock'
assert_cache $'existing-model\t2000000600\nlibrary-model\t2000086400\nworker-model\t2000000900'

export WORKER_SCRATCH_ROOT="$test_env_root/empty-cache"
cache="$(model_not_found_cache_file)"
model_not_found_cache_record first-model || fail 'recording without an existing cache failed'
assert_cache $'first-model\t2000086400'
before="$(cat "$cache")"
model_not_found_cache_record invalid/model || fail 'an invalid model did not remain a no-op'
[[ "$(cat "$cache")" == "$before" ]] || fail 'an invalid requested model changed the cache'

printf 'ok - bounded model-not-found cache preserves outage windows, atomic publication, and worker observations\n'
